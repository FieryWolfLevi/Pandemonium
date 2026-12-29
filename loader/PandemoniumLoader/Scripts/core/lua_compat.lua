-- core.lua_compat: explicit per-mod external 4.0 style Lua compatibility subset (H48).
--
-- Only mods whose manifest opts in with "luaCompat": "extlua-4.0-subset-v1" get this
-- environment. Nothing here patches globals: all helpers live in the mod's own env,
-- require/dofile/package are isolated to the mod folder, and every registration is
-- owned by the current H31 activation and removed by its cleanup.
local log = require("core.log")
local C = {
    MODE = "extlua-4.0-subset-v1",
    REFERENCE = { runtime = "external-lua", api_version = "4.0.0" },
    MAP_POLL_MS = 100,
}

local function normPath(p)
    return (tostring(p):gsub("\\", "/"))
end

local function canonicalize(path)
    local raw = normPath(path)
    local prefix = ""
    if raw:match("^%a:/") then
        prefix = raw:sub(1, 3)
        raw = raw:sub(4)
    elseif raw:sub(1, 1) == "/" then
        prefix = "/"
        raw = raw:sub(2)
    end
    local parts = {}
    for seg in raw:gmatch("[^/]+") do
        if seg ~= "." and seg ~= "" then
            if seg == ".." then
                if #parts == 0 then return nil end
                table.remove(parts)
            else
                parts[#parts + 1] = seg
            end
        end
    end
    if prefix == "/" then return "/" .. table.concat(parts, "/") end
    if prefix ~= "" then return prefix .. table.concat(parts, "/") end
    return table.concat(parts, "/")
end

local function isAbsolute(path)
    local raw = normPath(path)
    return raw:sub(1, 1) == "/" or raw:match("^%a:/") ~= nil
end

local function within(root, path)
    local r = normPath(root):gsub("/+$", "")
    local p = normPath(path)
    return p == r or p:sub(1, #r + 1) == r .. "/"
end

local function dirOfFile(path)
    local raw = normPath(path)
    local dir = raw:match("^(.*)/[^/]*$")
    if not dir then return "" end
    return dir .. "/"
end

local function moduleRel(name)
    if type(name) ~= "string" or name == "" then
        return nil, "module name must be non-empty text"
    end
    local n = normPath(name)
    if isAbsolute(n) then return nil, "module name must be relative" end
    if n:find("%z") or n:find('[<>|"?*:]') then return nil, "invalid character in module name" end
    local stripped = n:gsub("%.lua$", "")
    if stripped == "" then return nil, "empty module name" end
    for seg in stripped:gmatch("[^/]+") do
        if seg == "." or seg == ".." then return nil, "module path may not contain '.' or '..' segments" end
    end
    local rel = stripped:gsub("%.", "/")
    if rel:find("^/") or rel:find("/$") or rel:find("//", 1, true) then
        return nil, "invalid module path"
    end
    return rel
end

local function validObject(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function packWithCtx(...)
    local n = select("#", ...)
    local args = table.pack(...)
    if n > 0 then
        local last = args[n]
        if type(last) == "userdata" or type(last) == "table" then
            local ok, pre = pcall(function() return last:isPre() end)
            if ok and type(pre) == "boolean" then
                args[n] = nil
                args.n = n - 1
                return last, args
            end
        end
    end
    args.n = n
    return nil, args
end

local UNSUPPORTED = {
    RegisterCustomProperty = "custom property offsets are outside the verified subset",
    RegisterCustomEvent = "Blueprint custom events are outside the verified subset",
    RegisterLoadMapPreHook = "only RegisterLoadMapPostHook is supported",
    RegisterInitGameStatePreHook = "InitGameState hooks are outside the verified subset",
    RegisterInitGameStatePostHook = "InitGameState hooks are outside the verified subset",
    RegisterBeginPlayPreHook = "BeginPlay hooks are outside the verified subset",
    RegisterBeginPlayPostHook = "BeginPlay hooks are outside the verified subset",
    RegisterProcessConsoleExecPreHook = "console hooks are outside the verified subset",
    RegisterProcessConsoleExecPostHook = "console hooks are outside the verified subset",
    RegisterCallFunctionByNameWithArgumentsPreHook = "CallFunctionByNameWithArguments hooks are outside the verified subset",
    RegisterCallFunctionByNameWithArgumentsPostHook = "CallFunctionByNameWithArguments hooks are outside the verified subset",
    RegisterULocalPlayerExecPreHook = "ULocalPlayerExec hooks are outside the verified subset",
    RegisterULocalPlayerExecPostHook = "ULocalPlayerExec hooks are outside the verified subset",
    RegisterConsoleCommandHandler = "console command handlers are outside the verified subset",
    RegisterConsoleCommandGlobalHandler = "console command handlers are outside the verified subset",
    FindObjects = "use FindAllOf or FindFirstOf",
    ForEachUObject = "GUObjectArray iteration is outside the verified subset",
    ExecuteAsync = "async worker execution is outside the verified subset",
    ExecuteInGameThreadWithDelay = "use LoopInGameThreadWithDelay, ExecuteWithDelay or ExecuteInGameThread",
    RetriggerableExecuteInGameThreadWithDelay = "delayed-action variants are outside the verified subset",
    PauseDelayedAction = "delayed-action state control is outside the verified subset",
    UnpauseDelayedAction = "delayed-action state control is outside the verified subset",
    ResetDelayedActionTimer = "delayed-action state control is outside the verified subset",
    SetDelayedActionTimer = "delayed-action state control is outside the verified subset",
    ClearAllDelayedActions = "delayed-action state control is outside the verified subset",
    IsValidDelayedActionHandle = "delayed-action state control is outside the verified subset",
    IsDelayedActionActive = "delayed-action state control is outside the verified subset",
    IsDelayedActionPaused = "delayed-action state control is outside the verified subset",
    GetDelayedActionRate = "delayed-action queries are outside the verified subset",
    GetDelayedActionTimeRemaining = "delayed-action queries are outside the verified subset",
    GetDelayedActionTimeElapsed = "delayed-action queries are outside the verified subset",
    MakeActionHandle = "delayed-action handles are outside the verified subset",
    DumpAllObjects = "dumper helpers are outside the verified subset",
    GenerateSDK = "generator helpers are outside the verified subset",
    GenerateLuaTypes = "generator helpers are outside the verified subset",
    GenerateUHTCompatibleHeaders = "generator helpers are outside the verified subset",
    DumpStaticMeshes = "dumper helpers are outside the verified subset",
    DumpAllActors = "dumper helpers are outside the verified subset",
    DumpUSMAP = "dumper helpers are outside the verified subset",
    DumpJMAP = "dumper helpers are outside the verified subset",
    RestartCurrentMod = "mod hot restart helpers are outside the verified subset",
    UninstallCurrentMod = "mod uninstall helpers are outside the verified subset",
    RestartMod = "mod hot restart helpers are outside the verified subset",
    UninstallMod = "mod uninstall helpers are outside the verified subset",
    IterateGameDirectories = "directory helper tables are outside the verified subset",
}

local function install(env, m, api, alive)
    local fs = api and api.fs
    if type(fs) ~= "table" or type(fs.read) ~= "function" then
        error("luaCompat: filesystem reader is unavailable", 0)
    end
    local nativeLoad = load
    local nativeLoopAsync = rawget(_G, "LoopAsync")
    local nativeExecuteWithDelay = rawget(_G, "ExecuteWithDelay")
    local nativeExecuteInGameThread = rawget(_G, "ExecuteInGameThread")
    local nativeFindFirst = rawget(_G, "FindFirstOf")
    local modRoot = canonicalize(m.dir or "")
    if not modRoot then error("luaCompat: mod directory '" .. tostring(m.dir) .. "' is not scoped", 0) end
    if modRoot == "" then error("luaCompat: mod directory is empty", 0) end
    local entryPath = normPath((m.dir or "") .. (m.luaFile or "main.lua"))
    local scriptRoot = canonicalize(dirOfFile(entryPath))
    if not scriptRoot or not within(modRoot, scriptRoot) then
        error("luaCompat: entry script is outside the mod folder", 0)
    end
    if scriptRoot:sub(-1) ~= "/" then scriptRoot = scriptRoot .. "/" end

    local compat = {
        m = m, env = env, fs = fs, alive = alive,
        cleanupAdded = {}, hooks = {}, keys = {}, loops = {}, loopHandles = {},
        mapHooks = {}, mapWatcherActive = false, nextHandle = 0,
        logCounts = {},
    }
    local function logError(label, err)
        local key = tostring(label)
        local n = (compat.logCounts[key] or 0) + 1
        compat.logCounts[key] = n
        if n <= 5 then
            log.modError(m.id, "luaCompat %s failed: %s%s", key, tostring(err),
                n == 5 and " (further errors of this callback are not logged)" or "")
        end
    end
    compat.logError = logError

    local function ensureCleanup(category, stopAll)
        if compat.cleanupAdded[category] then return end
        compat.cleanupAdded[category] = true
        local cleanups = m.cleanups
        if type(cleanups) ~= "table" then cleanups = {}; m.cleanups = cleanups end
        cleanups[#cleanups + 1] = function()
            compat.cleanupAdded[category] = false
            local failure = stopAll()
            if failure ~= nil then error(tostring(failure), 0) end
        end
    end

    local function ensureAlive()
        if alive() then return true end
        return false
    end

    ---------------------------------------------------------------- modules
    local envPackage = {
        path = scriptRoot .. "?.lua;" .. scriptRoot .. "?/init.lua",
        loaded = {},
        preload = {},
        cpath = "",
        config = package.config or "/\n;\n?\n!\n-\n",
    }
    local loadingModules = {}

    local function readScoped(candidate)
        local src = fs.read(candidate)
        if src ~= nil then return src, nil end
        return nil, "cannot read " .. candidate
    end

    local function resolvePattern(template, rel)
        local pattern = normPath(template)
        local withName = pattern:gsub("%?", rel)
        local candidate
        if isAbsolute(withName) then
            candidate = canonicalize(withName)
        else
            candidate = canonicalize(scriptRoot .. withName)
        end
        if not candidate then return nil, true end
        if not within(modRoot, candidate) then return nil, true end
        return candidate, false
    end

    local function findModule(rel, runtimePackage)
        if type(runtimePackage.path) ~= "string" then
            return nil, nil, {}, "package.path is not a string"
        end
        local searched, outsideRejected = {}, nil
        for template in runtimePackage.path:gmatch("[^;]+") do
            if template ~= "" then
                local candidate, escaped = resolvePattern(template, rel)
                if escaped then
                    outsideRejected = template
                elseif candidate then
                    searched[#searched + 1] = candidate
                    local src = fs.read(candidate)
                    if src ~= nil then return src, candidate, searched, nil end
                end
            end
        end
        return nil, nil, searched, outsideRejected
    end

    local function missingModuleError(name, searched, outsideRejected)
        local list = #searched > 0 and table.concat(searched, ", ") or "(none)"
        local msg = string.format(
            "luaCompat require: module '%s' not found inside mod folder '%s'; searched: %s",
            tostring(name), modRoot, list)
        if outsideRejected then
            msg = msg .. "; ignored package.path pattern outside mod folder: " .. tostring(outsideRejected)
        end
        return msg
    end

    env.package = envPackage
    local function scopedRequire(name)
        if type(name) ~= "string" or name == "" then
            error("luaCompat require: module name must be non-empty text", 2)
        end
        if envPackage.loaded[name] ~= nil then return envPackage.loaded[name] end
        local preload = envPackage.preload and envPackage.preload[name]
        if preload ~= nil then
            if type(preload) ~= "function" then
                error("luaCompat require: package.preload['" .. name .. "'] is not a function", 2)
            end
            if loadingModules[name] then
                error("luaCompat require: cycle loading module '" .. name .. "'", 2)
            end
            loadingModules[name] = true
            local ok, res = pcall(preload, name)
            loadingModules[name] = nil
            if not ok then envPackage.loaded[name] = nil; error(res, 0) end
            if res == nil then res = true end
            envPackage.loaded[name] = res
            return res
        end
        local rel, relErr = moduleRel(name)
        if not rel then
            error("luaCompat require: invalid module name '" .. name .. "': " .. tostring(relErr), 2)
        end
        if loadingModules[name] then
            error("luaCompat require: cycle loading module '" .. name .. "'", 2)
        end
        local src, path, searched, outsideRejected = findModule(rel, envPackage)
        if not src then error(missingModuleError(name, searched, outsideRejected), 2) end
        local chunk, cerr = nativeLoad(src, "@" .. path, "t", env)
        if not chunk then
            error("luaCompat require: cannot compile " .. path .. ": " .. tostring(cerr), 2)
        end
        loadingModules[name] = true
        local ok, res = pcall(chunk, name, path)
        loadingModules[name] = nil
        if not ok then envPackage.loaded[name] = nil; error(res, 0) end
        if res == nil then res = true end
        envPackage.loaded[name] = res
        return res
    end
    env.require = scopedRequire

    local function scopedPath(path, what)
        if type(path) ~= "string" or path == "" then
            error("luaCompat " .. what .. ": path must be non-empty text", 2)
        end
        local candidate
        if isAbsolute(path) then candidate = canonicalize(path) else candidate = canonicalize(scriptRoot .. path) end
        if not candidate then
            error("luaCompat " .. what .. ": path '" .. tostring(path) .. "' escapes mod folder '" .. modRoot .. "'", 2)
        end
        if not within(modRoot, candidate) then
            error("luaCompat " .. what .. ": path '" .. tostring(path) .. "' is outside mod folder '" .. modRoot .. "'", 2)
        end
        return candidate
    end

    local function scopedDofile(path)
        local candidate = scopedPath(path, "dofile")
        local src, err = readScoped(candidate)
        if not src then error("luaCompat dofile: " .. tostring(err), 2) end
        local chunk, cerr = nativeLoad(src, "@" .. candidate, "t", env)
        if not chunk then error("luaCompat dofile: cannot compile " .. candidate .. ": " .. tostring(cerr), 2) end
        local packed = table.pack(pcall(chunk))
        if not packed[1] then error(packed[2], 0) end
        return table.unpack(packed, 2, packed.n)
    end
    env.dofile = scopedDofile

    env.load = function(chunk, chunkname, mode, target)
        if target == nil then target = env end
        return nativeLoad(chunk, chunkname, mode, target)
    end
    env.loadfile = function(path, mode, target)
        local candidate = scopedPath(path, "loadfile")
        local src, err = readScoped(candidate)
        if not src then return nil, tostring(err) end
        return nativeLoad(src, "@" .. candidate, mode or "t", target or env)
    end

    ---------------------------------------------------------------- loops and timers
    local function stopLoops()
        for _, entry in ipairs(compat.loops) do
            entry.active = false
            entry.cancelled = true
        end
        compat.loopHandles = {}
        compat.loops = {}
        return nil
    end

    local function startLoop(delayMs, callback, stopOnReturn)
        if type(delayMs) ~= "number" or delayMs ~= delayMs or delayMs < 0 or delayMs == math.huge then
            error("luaCompat loop: delay must be a finite number >= 0", 2)
        end
        if type(callback) ~= "function" then
            error("luaCompat loop: callback must be a function", 2)
        end
        if type(nativeLoopAsync) ~= "function" then
            error("luaCompat loop: native LoopAsync is unavailable", 2)
        end
        compat.nextHandle = compat.nextHandle + 1
        local handle = compat.nextHandle
        local entry = { handle = handle, active = true, cancelled = false }
        compat.loops[#compat.loops + 1] = entry
        compat.loopHandles[handle] = entry
        local function run()
            if not entry.active or entry.cancelled or not alive() then
                entry.active = false
                entry.cancelled = true
                compat.loopHandles[handle] = nil
                return true
            end
            local ok, res = pcall(callback)
            if not ok then
                logError(stopOnReturn and "LoopAsync callback" or "LoopInGameThreadWithDelay callback", res)
            end
            if not entry.active or entry.cancelled or not alive() then
                entry.active = false
                compat.loopHandles[handle] = nil
                return true
            end
            if stopOnReturn and res == true then
                entry.active = false
                compat.loopHandles[handle] = nil
                return true
            end
            return false
        end
        local ok, nativeId = pcall(nativeLoopAsync, math.max(0, delayMs), run)
        if not ok then
            entry.active = false
            entry.cancelled = true
            compat.loopHandles[handle] = nil
            error("luaCompat loop: native timer failed: " .. tostring(nativeId), 2)
        end
        entry.nativeId = nativeId
        ensureCleanup("loops", stopLoops)
        if stopOnReturn then return nil end
        return handle
    end

    env.LoopInGameThreadWithDelay = function(delayMs, callback)
        return startLoop(delayMs, callback, false)
    end
    env.LoopAsync = function(delayMs, callback)
        return startLoop(delayMs, callback, true)
    end
    env.CancelDelayedAction = function(handle)
        if type(handle) ~= "number" then return false end
        local entry = compat.loopHandles[handle]
        if not entry or not entry.active or entry.cancelled then return false end
        entry.active = false
        entry.cancelled = true
        compat.loopHandles[handle] = nil
        return true
    end

    env.ExecuteInGameThread = function(fn)
        if type(fn) ~= "function" then error("ExecuteInGameThread: callback must be a function", 2) end
        if type(nativeExecuteInGameThread) ~= "function" then
            error("luaCompat: ExecuteInGameThread is unavailable", 2)
        end
        local function run()
            if not alive() then return end
            local ok, err = pcall(fn)
            if not ok then logError("ExecuteInGameThread callback", err) end
        end
        local ok, id = pcall(nativeExecuteInGameThread, run)
        if not ok then error("luaCompat ExecuteInGameThread: " .. tostring(id), 2) end
        return id
    end

    env.ExecuteWithDelay = function(ms, fn)
        if type(ms) ~= "number" or ms ~= ms or ms < 0 or ms == math.huge then
            error("ExecuteWithDelay: delay must be a finite number >= 0", 2)
        end
        if type(fn) ~= "function" then error("ExecuteWithDelay: callback must be a function", 2) end
        if type(nativeExecuteWithDelay) ~= "function" then
            error("luaCompat: ExecuteWithDelay is unavailable", 2)
        end
        local function run()
            if not alive() then return end
            local ok, err = pcall(fn)
            if not ok then logError("ExecuteWithDelay callback", err) end
        end
        local ok, id = pcall(nativeExecuteWithDelay, ms, run)
        if not ok then error("luaCompat ExecuteWithDelay: " .. tostring(id), 2) end
        return id
    end

    ---------------------------------------------------------------- hooks
    local function unregisterIds(ids, seen)
        local nativeUnreg = rawget(_G, "UnregisterHook")
        local anyRemoved, anyAttempt = false, false
        local failure = nil
        if type(nativeUnreg) ~= "function" then return true, nil end
        for _, id in ipairs(ids or {}) do
            if id ~= 0 and not seen[id] then
                seen[id] = true
                anyAttempt = true
                local ok, removed = pcall(nativeUnreg, id)
                if not ok then
                    failure = failure or tostring(removed)
                elseif removed == false then
                    failure = failure or "UnregisterHook returned false"
                else
                    anyRemoved = true
                end
            end
        end
        if not anyAttempt then return true, nil end
        return anyRemoved, (not anyRemoved) and failure or nil
    end

    local function stopHooks()
        local failures = {}
        local seen = {}
        for _, rec in ipairs(compat.hooks) do
            if rec.active then
                rec.active = false
                local ok, failure = unregisterIds(rec.ids, seen)
                if not ok and failure then failures[#failures + 1] = failure end
            end
        end
        compat.hooks = {}
        if #failures > 0 then return table.concat(failures, "; ") end
        return nil
    end

    local function returnParam(ctx)
        local p = {}
        function p:get() return ctx:getReturn() end
        function p:set(v) ctx:setReturn(v) end
        function p:type() return "RemoteUnrealParam" end
        return setmetatable(p, { __tostring = function() return "RemoteUnrealParam(luaCompat)" end })
    end

    local function wrapHookCallback(record, phase, fn)
        return function(...)
            if not record.active or not alive() then return end
            local ctx, args = packWithCtx(...)
            if phase == "post" and ctx ~= nil and ctx:getReturn() ~= nil then
                args[args.n + 1] = returnParam(ctx)
                args.n = args.n + 1
            end
            local ok, ret = pcall(fn, table.unpack(args, 1, args.n))
            if not ok then
                logError("RegisterHook " .. phase .. " " .. tostring(record.path), ret)
                return
            end
            if ctx ~= nil and ret ~= nil then ctx:setReturn(ret) end
        end
    end

    local function registerHook(path, cb2, cb3)
        if type(path) ~= "string" or path == "" then
            error("RegisterHook: path must be a non-empty string", 2)
        end
        local nativeReg = rawget(_G, "RegisterHook")
        if type(nativeReg) ~= "function" then error("luaCompat: RegisterHook is unavailable", 2) end
        local scriptPath = path:sub(1, 8) == "/Script/"
        local pre, post
        if scriptPath then
            if cb2 ~= nil and type(cb2) ~= "function" then
                error("RegisterHook: pre callback must be a function or nil", 2)
            end
            if cb3 ~= nil and type(cb3) ~= "function" then
                error("RegisterHook: post callback must be a function or nil", 2)
            end
            pre, post = cb2, cb3
        else
            if cb2 ~= nil and type(cb2) ~= "function" then
                error("RegisterHook: post callback must be a function", 2)
            end
            -- external 4.0.0 treats callback 2 as a post callback for non-/Script/
            -- paths and ignores callback 3.
            post = cb2
        end
        if pre == nil and post == nil then error("RegisterHook: give a callback", 2) end
        local record = { active = true, path = path, scriptPath = scriptPath }
        local wrappedPre = pre and wrapHookCallback(record, "pre", pre) or nil
        local wrappedPost = post and wrapHookCallback(record, "post", post) or nil
        local ok, id1, id2 = pcall(nativeReg, path, wrappedPre, wrappedPost)
        if not ok then
            error("luaCompat RegisterHook(" .. path .. "): " .. tostring(id1), 2)
        end
        record.preId = tonumber(id1) or 0
        record.postId = tonumber(id2) or 0
        record.ids = {}
        local seen = {}
        for _, id in ipairs({ record.preId, record.postId }) do
            if id ~= 0 and not seen[id] then
                seen[id] = true
                record.ids[#record.ids + 1] = id
            end
        end
        compat.hooks[#compat.hooks + 1] = record
        ensureCleanup("hooks", stopHooks)
        if not scriptPath then
            local id = record.postId ~= 0 and record.postId or record.preId
            return id, id
        end
        return record.preId, record.postId
    end
    env.RegisterHook = registerHook

    env.UnregisterHook = function(...)
        local n = select("#", ...)
        local nativeUnreg = rawget(_G, "UnregisterHook")
        if type(nativeUnreg) ~= "function" then error("luaCompat: UnregisterHook is unavailable", 2) end
        local path, preId, postId
        if n >= 3 then
            path, preId, postId = ...
        elseif n == 2 then
            path, preId = ...
        elseif n == 1 then
            preId = ...
        else
            error("UnregisterHook: expected (path, preId, postId)", 2)
        end
        local ids, seen = {}, {}
        local function add(id)
            if type(id) == "number" and id ~= 0 and not seen[id] then
                seen[id] = true
                ids[#ids + 1] = id
            end
        end
        if type(path) == "string" then
            for _, rec in ipairs(compat.hooks) do
                if rec.active and rec.path == path then
                    local match = false
                    -- Zero means "no callback id" for one half of a pre/post pair;
                    -- never let its absence match another registration's missing half.
                    if preId ~= nil and preId ~= 0 and (rec.preId == preId or rec.postId == preId) then match = true end
                    if postId ~= nil and postId ~= 0 and (rec.preId == postId or rec.postId == postId) then match = true end
                    if match then
                        rec.active = false
                        for _, id in ipairs(rec.ids or {}) do add(id) end
                    end
                end
            end
        end
        add(preId)
        add(postId)
        local anyAttempt, anyRemoved, lastErr = false, false, nil
        for _, id in ipairs(ids) do
            anyAttempt = true
            local ok, removed = pcall(nativeUnreg, id)
            if not ok then
                lastErr = tostring(removed)
            elseif removed == false then
                lastErr = "UnregisterHook returned false"
            else
                anyRemoved = true
            end
        end
        if anyAttempt and not anyRemoved then
            log.modWarn(m.id, "luaCompat UnregisterHook failed: %s", tostring(lastErr or "unknown"))
        end
        return nil
    end

    ---------------------------------------------------------------- key binds
    local function stopKeys()
        local failures = {}
        local nativeUnreg = rawget(_G, "UnregisterKeyBind")
        local seen = {}
        for _, rec in ipairs(compat.keys) do
            if rec.active then
                rec.active = false
                if rec.id ~= 0 and not seen[rec.id] then
                    seen[rec.id] = true
                    if type(nativeUnreg) == "function" then
                        local ok, removed = pcall(nativeUnreg, rec.id)
                        if not ok then failures[#failures + 1] = tostring(removed)
                        elseif removed == false then failures[#failures + 1] = "UnregisterKeyBind returned false" end
                    end
                end
            end
        end
        compat.keys = {}
        if #failures > 0 then return table.concat(failures, "; ") end
        return nil
    end

    env.RegisterKeyBind = function(key, modsOrFn, maybeFn)
        local mods, fn
        if type(modsOrFn) == "function" then
            fn = modsOrFn
        elseif type(modsOrFn) == "table" and type(maybeFn) == "function" then
            mods, fn = modsOrFn, maybeFn
        else
            error("RegisterKeyBind: callback must be a function", 2)
        end
        local nativeReg = rawget(_G, "RegisterKeyBind")
        if type(nativeReg) ~= "function" then error("luaCompat: RegisterKeyBind is unavailable", 2) end
        local record = { active = true, id = 0 }
        local wrapped = function()
            if not record.active or not alive() then return end
            local ok, err = pcall(fn)
            if not ok then logError("RegisterKeyBind callback", err) end
        end
        local ok, id
        if mods ~= nil then
            ok, id = pcall(nativeReg, key, mods, wrapped)
        else
            ok, id = pcall(nativeReg, key, wrapped)
        end
        if not ok then error("luaCompat RegisterKeyBind: " .. tostring(id), 2) end
        record.id = tonumber(id) or 0
        record.fn = wrapped
        compat.keys[#compat.keys + 1] = record
        ensureCleanup("keys", stopKeys)
        -- external 4.0.0 returns nothing from RegisterKeyBind.
        return nil
    end

    ---------------------------------------------------------------- map hooks
    local function worldIdentity(world)
        local okA, addr = pcall(function() return world:GetAddress() end)
        local okF, full = pcall(function() return world:GetFullName() end)
        return tostring(okA and addr or tostring(world)) .. "|" .. tostring(okF and full or "")
    end

    local function findFirstObject(className)
        if type(nativeFindFirst) ~= "function" then return nil end
        local ok, obj = pcall(nativeFindFirst, className)
        if ok and validObject(obj) then return obj end
        return nil
    end

    local function findEngine()
        return findFirstObject("GameEngine") or findFirstObject("Engine")
    end

    local function stopMapHooks()
        compat.mapWatcherActive = false
        for _, rec in ipairs(compat.mapHooks) do rec.active = false end
        compat.mapHooks = {}
        return nil
    end

    local function runMapWatcher()
        if not compat.mapWatcherActive then return true end
        local world = findFirstObject("World")
        if world then
            local key = worldIdentity(world)
            if key ~= compat.mapWorldKey then
                compat.mapWorldKey = key
                local engine = findEngine()
                local snapshot = {}
                for i = 1, #compat.mapHooks do snapshot[i] = compat.mapHooks[i] end
                for _, rec in ipairs(snapshot) do
                    if rec.active and rec.alive() then
                        -- Reference 4.0.0 passes 5 args; FURL/PendingNetGame are not
                        -- available through existing bindings, so positions 3-4 are nil.
                        local ok, err = pcall(rec.fn, engine, world, nil, nil, "")
                        if not ok then logError("RegisterLoadMapPostHook callback", err) end
                    end
                end
            end
        end
        if not compat.mapWatcherActive then return true end
        return false
    end

    env.RegisterLoadMapPostHook = function(fn)
        if type(fn) ~= "function" then error("RegisterLoadMapPostHook: callback must be a function", 2) end
        if type(nativeFindFirst) ~= "function" then
            error("luaCompat: RegisterLoadMapPostHook requires FindFirstOf", 2)
        end
        local record = { active = true, fn = fn, alive = ensureAlive }
        compat.mapHooks[#compat.mapHooks + 1] = record
        if not compat.mapWatcherActive then
            if type(nativeLoopAsync) ~= "function" then
                compat.mapHooks[#compat.mapHooks] = nil
                error("luaCompat: RegisterLoadMapPostHook requires LoopAsync", 2)
            end
            local baseline = findFirstObject("World")
            compat.mapWorldKey = baseline and worldIdentity(baseline) or nil
            compat.mapWatcherActive = true
            local ok, err = pcall(nativeLoopAsync, C.MAP_POLL_MS, function() return runMapWatcher() end)
            if not ok then
                compat.mapWatcherActive = false
                compat.mapHooks[#compat.mapHooks] = nil
                error("luaCompat: RegisterLoadMapPostHook watcher failed: " .. tostring(err), 2)
            end
            ensureCleanup("mapHooks", stopMapHooks)
        end
        -- external 4.0.0 returns nothing from RegisterLoadMapPostHook.
        return nil
    end

    ---------------------------------------------------------------- engine symbols + diagnostics
    local function copyTable(src)
        if type(src) ~= "table" then return nil end
        local out = {}
        for k, v in pairs(src) do out[k] = v end
        return out
    end
    env.Key = copyTable(rawget(_G, "Key")) or {}
    env.ModifierKey = copyTable(rawget(_G, "ModifierKey"))
        or { SHIFT = 0x10, CONTROL = 0x11, CTRL = 0x11, ALT = 0x12 }
    env["UE" .. "4SS"] = {
        GetVersion = function() return 4, 0, 0 end,
    }
    for name, reason in pairs(UNSUPPORTED) do
        env[name] = function()
            error(string.format("luaCompat %s: %s is unsupported (%s)", C.MODE, name, reason), 2)
        end
    end
    return compat
end

C.install = install
return C
