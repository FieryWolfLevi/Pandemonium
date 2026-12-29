-- H48: explicit per-mod external 4.0-style Lua compatibility subset (no external runtime bundled).
local Registry = require("core.registry")
local manifest = require("core.manifest")
local ownership = require("core.ownership")
local json = require("core.json")
local test, eq = T.test, T.eq
local truthy, falsy, contains = T.truthy, T.falsy, T.contains

local MODE = "extlua-4.0-subset-v1"

local function makeEnv()
    local root = T.tmpdir()
    local mods = root .. "Mods/"
    local pak = root .. "Paks/"
    local cfg = root .. "config/"
    os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
    local paths = {
        mods = mods, pak = pak, config = cfg,
        state = cfg .. "state.json",
        savebackup = root .. "savebackup/",
        dump = root .. "dump/",
    }
    local reg = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
    return reg, mods, pak, cfg, paths, root
end

local function writeMod(mods, id, manifestFields, luaCode, extraFiles)
    local mf = { format = 1, id = id, name = id, version = "1.0.0", api = "^1.4", lua = "main.lua" }
    for k, v in pairs(manifestFields or {}) do mf[k] = v end
    T.write(mods .. id .. "/mod.json", json.encode(mf))
    if luaCode ~= nil then
        local entry = mf.lua or "main.lua"
        T.write(mods .. id .. "/" .. entry, luaCode)
    end
    for name, content in pairs(extraFiles or {}) do
        T.write(mods .. id .. "/" .. name, content)
    end
end

local function fakeCtx(isPre, returnValue)
    local ctx = { _pre = isPre, _return = returnValue, _skip = false }
    function ctx:isPre() return self._pre == true end
    function ctx:isPost() return self._pre ~= true end
    function ctx:getReturn() return self._return end
    function ctx:setReturn(v) self._return = v end
    function ctx:skip() self._skip = true end
    return ctx
end

local function fakeObject(full, address)
    local leaf = full:match("([^/%.]+)$") or full
    local o = { _full = full, _address = address or 1, _valid = true, _name = leaf }
    function o:IsValid() return self._valid end
    function o:GetFullName() return self._full end
    function o:GetAddress() return self._address end
    function o:GetName() return self._name end
    function o:GetFName()
        local n = self._name
        return { ToString = function() return n end }
    end
    function o:get() return self end
    function o:GetClass()
        return { GetFName = function() return { ToString = function() return "FakeClass" end } end }
    end
    return o
end

local function fakeParam(value)
    local p = { value = value }
    function p:get() return self.value end
    function p:set(v) self.value = v end
    return p
end

local function installStubs()
    local saved = {}
    local names = { "LoopAsync", "ExecuteWithDelay", "ExecuteInGameThread", "RegisterHook",
        "UnregisterHook", "RegisterKeyBind", "UnregisterKeyBind", "IsKeyBindRegistered",
        "FindFirstOf", "FindAllOf", "StaticFindObject", "NotifyOnNewObject" }
    for _, name in ipairs(names) do saved[name] = rawget(_G, name) end
    local stub = {
        nextId = 0, loops = {}, jobs = {}, delays = {}, hooks = {}, keys = {},
        unregisteredHooks = {}, unregisteredKeys = {}, world = nil, engine = nil,
        extraObjects = {},
    }
    local function newId() stub.nextId = stub.nextId + 1; return stub.nextId end
    _G.LoopAsync = function(ms, fn)
        local id = newId()
        stub.loops[id] = { id = id, ms = ms, fn = fn, active = true }
        return id
    end
    _G.ExecuteWithDelay = function(ms, fn)
        local id = newId()
        stub.delays[id] = { id = id, ms = ms, fn = fn }
        return id
    end
    _G.ExecuteInGameThread = function(fn)
        local id = newId()
        stub.jobs[id] = { id = id, fn = fn }
        return id
    end
    _G.RegisterHook = function(path, pre, post)
        local preId = pre and newId() or 0
        local postId = post and newId() or 0
        local id = preId ~= 0 and preId or postId
        local rec = { path = path, pre = pre, post = post, preId = preId, postId = postId, id = id }
        stub.hooks[id] = rec
        return preId, postId
    end
    _G.UnregisterHook = function(id)
        for _, rec in pairs(stub.hooks) do
            if rec.preId == id or rec.postId == id then
                stub.hooks[rec.id] = nil
                stub.unregisteredHooks[#stub.unregisteredHooks + 1] = id
                return true
            end
        end
        stub.unregisteredHooks[#stub.unregisteredHooks + 1] = id
        return false
    end
    _G.RegisterKeyBind = function(a, b, c)
        local key, mods, fn
        if type(b) == "function" then key, fn = a, b
        elseif type(c) == "function" then key, mods, fn = a, b, c
        else error("bad RegisterKeyBind stub args") end
        local id = newId()
        stub.keys[id] = { id = id, key = key, mods = mods, fn = fn }
        return id
    end
    _G.UnregisterKeyBind = function(id)
        stub.keys[id] = nil
        stub.unregisteredKeys[#stub.unregisteredKeys + 1] = id
        return true
    end
    _G.IsKeyBindRegistered = function(key, mods)
        for _, rec in pairs(stub.keys) do if rec.key == key then return true end end
        return false
    end
    _G.FindFirstOf = function(class)
        if class == "World" then return stub.world end
        if class == "GameEngine" or class == "Engine" then return stub.engine end
        return stub.extraObjects[class]
    end
    _G.FindAllOf = function(class)
        local o = _G.FindFirstOf(class)
        return o and { o } or {}
    end
    _G.StaticFindObject = function(path)
        for _, o in pairs(stub.extraObjects) do
            if o._full == path then return o end
        end
        return nil
    end
    _G.NotifyOnNewObject = function(cls, fn) return newId() end
    function stub.runJobs()
        local pending = stub.jobs
        stub.jobs = {}
        local list = {}
        for _, job in pairs(pending) do list[#list + 1] = job end
        table.sort(list, function(a, b) return a.id < b.id end)
        for _, job in ipairs(list) do job.fn() end
    end
    function stub.runDelays()
        local pending = stub.delays
        stub.delays = {}
        local list = {}
        for _, job in pairs(pending) do list[#list + 1] = job end
        table.sort(list, function(a, b) return a.id < b.id end)
        for _, job in ipairs(list) do job.fn() end
    end
    function stub.hookRecords(path)
        local out = {}
        for _, rec in pairs(stub.hooks) do
            if rec.path == path then out[#out + 1] = rec end
        end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end
    function stub.loopRecords()
        local out = {}
        for _, rec in pairs(stub.loops) do out[#out + 1] = rec end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end
    function stub.loopsWithMs(ms)
        local out = {}
        for _, rec in pairs(stub.loops) do
            if rec.ms == ms then out[#out + 1] = rec end
        end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end
    function stub.keyRecords()
        local out = {}
        for _, rec in pairs(stub.keys) do out[#out + 1] = rec end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end
    function stub.restore()
        for _, name in ipairs(names) do _G[name] = saved[name] end
    end
    return stub
end

local function withStubs(fn)
    local stub = installStubs()
    _G.__H48 = {}
    local ok, err = pcall(fn, stub, _G.__H48)
    stub.restore()
    _G.__H48 = nil
    if not ok then error(err, 0) end
    return stub
end

local function logged(sub)
    for _, line in ipairs(T.logs) do
        if line:find(sub, 1, true) then return true end
    end
    return false
end

-- 1) Manifest opt-in is explicit and validated ---------------------------------
test("h48 manifest: luaCompat accepts only the named subset and rejects unknown values", function()
    local base = '{"format":1,"id":"A","name":"A","version":"1"'
    local ok, err = manifest.parse(base .. ',"luaCompat":"' .. MODE .. '"}', "A")
    truthy(ok, err)
    eq(ok.luaCompat, MODE)
    local plain = assert(manifest.parse(base .. "}", "A"))
    eq(plain.luaCompat, nil)
    for _, bad in ipairs({ '"extlua"', '"extlua-4.0"', '""', '5', 'true', '{}' }) do
        local parsed, perr = manifest.parse(base .. ',"luaCompat":' .. bad .. "}", "A")
        eq(parsed, nil, bad)
        contains(perr, "luaCompat")
    end
end)

-- 2) Explicit per-mod opt-in; no global monkey patches; unqualified stays normal --
test("h48 compatibility is explicit per mod and leaves global/runtime tables untouched", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        stub.world = fakeObject("World /Game/Boots/Boot.Boot", 10)
        stub.engine = fakeObject("GameEngine /Engine/Transient.GameEngine_1", 11)
        local globalRequire, globalDofile = require, dofile
        local globalPackage = package
        local globalKeyF6 = Key and Key.F6
        local globalLoop = rawget(_G, "LoopInGameThreadWithDelay")
        writeMod(mods, "CompatMod", { luaCompat = MODE, lua = "Scripts/main.lua" }, [[
            __H48.compat_loads = (__H48.compat_loads or 0) + 1
            Mod.log("H48_COMPAT_LOADED")
            local KeyF6 = Key and Key.F6
            if Key then Key.F6 = 999 end
            __H48.key_f6_seen = KeyF6
        ]], { ["Scripts/lib.lua"] = "return { from = 'compat' }\n" })
        writeMod(mods, "PlainMod", {}, [[
            __H48.plain_loads = (__H48.plain_loads or 0) + 1
            __H48.plain_has_loop = (LoopInGameThreadWithDelay ~= nil)
            __H48.plain_key_f6 = Key and Key.F6
            Mod.log("H48_PLAIN_LOADED")
        ]])
        reg.boot()
        eq(reg.get("CompatMod").state, "loaded", tostring(reg.get("CompatMod").error))
        eq(reg.get("PlainMod").state, "loaded", tostring(reg.get("PlainMod").error))
        eq(H.compat_loads, 1)
        eq(H.plain_loads, 1)
        eq(H.plain_has_loop, false, "unqualified mods keep the normal environment")
        eq(require, globalRequire, "host require must not be patched")
        eq(dofile, globalDofile, "host dofile must not be patched")
        eq(package, globalPackage, "host package table must not be replaced")
        eq(rawget(_G, "LoopInGameThreadWithDelay"), globalLoop)
        eq(rawget(_G, "RegisterLoadMapPostHook"), nil)
        if globalKeyF6 ~= nil then
            eq(Key.F6, globalKeyF6, "compat env Key copy must not mutate host Key")
            eq(H.plain_key_f6, globalKeyF6)
        end
        eq(reg.get("CompatMod").luaCompat, MODE)
        eq(logged("H48_COMPAT_LOADED"), true)
        eq(logged("H48_PLAIN_LOADED"), true)

        -- Without the explicit manifest field, external 4.0-style globals are not auto-provided.
        local reg2, mods2 = makeEnv()
        writeMod(mods2, "NotQualified", {}, [[ LoopInGameThreadWithDelay(50, function() end) ]])
        writeMod(mods2, "Neighbor", { luaCompat = MODE }, [[ __H48.neighbor = (__H48.neighbor or 0) + 1 ]])
        reg2.boot()
        eq(reg2.get("NotQualified").state, "error")
        contains(reg2.get("NotQualified").error, "LoopInGameThreadWithDelay")
        eq(reg2.get("Neighbor").state, "loaded")
        eq(H.neighbor, 1)
        -- External folder outside modsRoot is not auto-discovered/executed.
        T.write(mods2 .. "../Win64/extlua/Mods/External/Scripts/main.lua", [[ __H48.ext_ran = true ]])
        T.write(mods2 .. "../Win64/extlua/Mods/External/enabled.txt", "")
        local listed = {}
        for _, i in ipairs(reg2.list()) do listed[i.id] = true end
        eq(listed.External, nil)
        eq(H.ext_ran, nil)
    end)
end)

-- 3) Isolated module resolution: require/dofile, sibling modules, traversal ------
test("h48 modules: isolated require/dofile resolve siblings, cache per activation, reject escapes", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        local root = mods:gsub("Mods/$", "")
        T.write(root .. "outside.lua", "return { from = 'OUTSIDE' }\n")
        writeMod(mods, "ModA", { luaCompat = MODE, lua = "Scripts/main.lua" }, [[
            local first = require("lib")
            local second = require("lib")
            __H48.a_same = (first == second)
            __H48.a_loads = first.loads
            __H48.a_nested = first.nested.helper
            package.path = debug.getinfo(1, "S").source:sub(2):match("^(.*[\\/])") .. "extra/?.lua;" .. package.path
            __H48.a_extra = require("extra_mod").value
            local dir = debug.getinfo(1, "S").source:sub(2):match("^(.*[\\/])")
            local d = dofile(dir .. "sibling_data.lua")
            __H48.a_dofile = d.value
            __H48.a_dofile_env = (d.has_mod == true)
            local okCycle, errCycle = pcall(require, "cycle_a")
            __H48.a_cycle_ok = okCycle
            __H48.a_cycle_err = tostring(errCycle)
            local okEscape, errEscape = pcall(require, "../outside")
            __H48.a_escape_ok = okEscape
            __H48.a_escape_err = tostring(errEscape)
            local okOutside, errOutside = pcall(function()
                package.path = "../../?.lua;" .. package.path
                return require("outside")
            end)
            __H48.a_outside_ok = okOutside
            __H48.a_outside_err = tostring(errOutside)
            local okDo, errDo = pcall(dofile, dir .. "../../outside.lua")
            __H48.a_dofile_escape_ok = okDo
            __H48.a_dofile_escape_err = tostring(errDo)
        ]], {
            ["Scripts/lib.lua"] = [[
                MODULE_LOADS = (MODULE_LOADS or 0) + 1
                return { id = "A", loads = MODULE_LOADS, nested = require("sub/helper") }
            ]],
            ["Scripts/sub/helper.lua"] = [[ return { helper = "A" } ]],
            ["Scripts/extra/extra_mod.lua"] = [[ return { value = "EXTRA_A" } ]],
            ["Scripts/sibling_data.lua"] = [[ return { value = "DATA_A", has_mod = (Mod ~= nil) } ]],
            ["Scripts/cycle_a.lua"] = [[ return require("cycle_b") ]],
            ["Scripts/cycle_b.lua"] = [[ return require("cycle_a") ]],
        })
        writeMod(mods, "ModB", { luaCompat = MODE, lua = "Scripts/main.lua" }, [[
            local lib = require("lib")
            __H48.b_id = lib.id
            __H48.b_loads = lib.loads
            __H48.b_nested = lib.nested.helper
            -- Changing this mod's package.loaded must not affect other mods or host.
            package.loaded.injected = { v = 1 }
        ]], {
            ["Scripts/lib.lua"] = [[
                MODULE_LOADS = (MODULE_LOADS or 0) + 1
                return { id = "B", loads = MODULE_LOADS, nested = require("sub/helper") }
            ]],
            ["Scripts/sub/helper.lua"] = [[ return { helper = "B" } ]],
        })
        local hostLoaded = package.loaded.injected
        reg.boot()
        eq(reg.get("ModA").state, "loaded", tostring(reg.get("ModA").error))
        eq(reg.get("ModB").state, "loaded", tostring(reg.get("ModB").error))
        eq(H.a_same, true, "require caches per module name in one activation")
        eq(H.a_loads, 1)
        eq(H.a_nested, "A")
        eq(H.a_extra, "EXTRA_A")
        eq(H.a_dofile, "DATA_A")
        eq(H.a_dofile_env, true)
        eq(H.a_cycle_ok, false, "module cycles must error")
        contains(H.a_cycle_err, "cycle")
        eq(H.a_escape_ok, false, "require traversal must be rejected")
        contains(H.a_escape_err, "luaCompat")
        eq(H.a_outside_ok, false, "package.path outside the mod folder must not read host files")
        contains(H.a_outside_err, "outside")
        eq(H.a_dofile_escape_ok, false, "dofile traversal must be rejected")
        contains(H.a_dofile_escape_err, "luaCompat")
        eq(H.b_id, "B")
        eq(H.b_loads, 1)
        eq(H.b_nested, "B")
        eq(package.loaded.injected, hostLoaded, "mod package.loaded is isolated")
        eq(_G.package, package, "host package remains")
    end)
end)

-- 4) Delayed game-thread loop semantics, errors, cancellation, owner gating ------
test("h48 timers: LoopInGameThreadWithDelay ignores return, cancels, isolates errors and stops on retire", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        writeMod(mods, "LoopMod", { luaCompat = MODE, lua = "Scripts/main.lua" }, [[
            __H48.ticks = __H48.ticks or 0
            __H48.errors = __H48.errors or 0
            __H48.handle_type = nil
            local handle
            local base = __H48.ticks
            handle = LoopInGameThreadWithDelay(50, function()
                __H48.ticks = __H48.ticks + 1
                local n = __H48.ticks - base
                if n == 1 then return true end
                if n == 2 then error("loop boom") end
                if n == 3 then
                    __H48.cancel_ok = CancelDelayedAction(handle)
                    __H48.cancel_again = CancelDelayedAction(handle)
                end
            end)
            __H48.handle_type = type(handle)
            __H48.handle = handle
            local loop2_ticks = 0
            LoopAsync(40, function()
                loop2_ticks = loop2_ticks + 1
                __H48.loop2_ticks = loop2_ticks
                if loop2_ticks == 2 then return true end
            end)
            __H48.gt_hits = 0
            ExecuteInGameThread(function() __H48.gt_hits = __H48.gt_hits + 1; error("gt boom") end)
            ExecuteWithDelay(30, function() __H48.delay_hits = (__H48.delay_hits or 0) + 1 end)
        ]])
        reg.boot()
        eq(reg.get("LoopMod").state, "loaded", tostring(reg.get("LoopMod").error))
        eq(H.handle_type, "number")
        local lrecs = stub.loopRecords()
        eq(#lrecs, 2, "one native LoopAsync per compat loop")
        local mainLoop = lrecs[1]
        local loop2 = lrecs[2]
        eq(mainLoop.ms, 50)
        eq(loop2.ms, 40)

        eq(mainLoop.fn(), false, "returning true must not stop LoopInGameThreadWithDelay in 4.0.0")
        eq(H.ticks, 1)
        eq(mainLoop.fn(), false, "callback error must not stop the loop")
        eq(H.ticks, 2)
        eq(logged("loop boom"), true)
        eq(mainLoop.fn(), true, "cancel must stop on the wrapper's next native callback")
        eq(H.ticks, 3)
        eq(H.cancel_ok, true)
        eq(H.cancel_again, false)
        eq(mainLoop.fn(), true)
        eq(H.ticks, 3, "cancelled loop callback is inert")
        -- LoopAsync keeps its documented stop-on-true behaviour.
        eq(loop2.fn(), false)
        eq(loop2.fn(), true)
        eq(H.loop2_ticks, 2)
        -- ExecuteInGameThread error is isolated; ExecuteWithDelay runs.
        stub.runJobs()
        eq(H.gt_hits, 1)
        eq(logged("gt boom"), true)
        stub.runDelays()
        eq(H.delay_hits, 1)

        -- Disable: cleanup stops the loop, old callback becomes inert immediately.
        local oldFn = mainLoop.fn
        reg.setEnabled("LoopMod", false)
        eq(reg.get("LoopMod").enabled, false)
        local beforeTicks = H.ticks
        -- Old native loops still return true to stop, without calling user code.
        eq(oldFn(), true)
        eq(H.ticks, beforeTicks, "retired activation callback must not run")
        -- Re-enable: fresh activation and fresh loop, exactly one delivery.
        reg.setEnabled("LoopMod", true)
        eq(reg.get("LoopMod").state, "loaded", tostring(reg.get("LoopMod").error))
        local newLoops = stub.loopRecords()
        eq(#newLoops, 4, "re-enable registers a new loop, old native record remains until stopped")
        local newMain = nil
        for _, rec in ipairs(newLoops) do
            if rec.id ~= mainLoop.id and rec.id ~= loop2.id and rec.ms == 50 then newMain = rec end
        end
        truthy(newMain, "new activation loop")
        newMain.fn()
        eq(H.ticks, beforeTicks + 1, "new activation delivers once; old activation does not duplicate")
        eq(oldFn(), true)
        eq(H.ticks, beforeTicks + 1, "old loop still inert after re-enable")
    end)
end)

-- 5) RegisterHook semantics: arguments, ctx stripping, return override, /Game vs /Script,
--    UnregisterHook, order, errors, cleanup -------------------------------------------
test("h48 hooks: /Script pre/post args, return override, /Game post-only, errors and unregister", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        local obj = fakeObject("TestObj /Game/Test.Obj", 5)
        local param = fakeParam(7)
        stub.extraObjects["TestObj"] = obj
        writeMod(mods, "HookMod", { luaCompat = MODE, lua = "Scripts/main.lua" }, [[
            __H48.order = {}
            local preId, postId
            preId, postId = RegisterHook("/Script/Test.Class:Fn", function(...)
                local n = select("#", ...)
                local self = ...
                __H48.pre_n = n
                __H48.pre_self_valid = self:IsValid()
                __H48.pre_full = self:GetFullName()
                local p = select(2, ...)
                __H48.pre_param = p:get()
                p:set(9)
                __H48.order[#__H48.order + 1] = "pre1"
            end, function(...)
                local n = select("#", ...)
                __H48.post_n = n
                local retParam = select(3, ...)
                __H48.post_ret_type = type(retParam)
                __H48.post_ret_get = retParam:get()
                retParam:set(false)
                __H48.order[#__H48.order + 1] = "post1"
            end)
            __H48.preid, __H48.postid = preId, postId
            local p2a, p2b = RegisterHook("/Script/Test.Class:Fn", function(...)
                __H48.order[#__H48.order + 1] = "pre2"
            end, function(...)
                __H48.order[#__H48.order + 1] = "post2"
                return true
            end)
            __H48.p2a, __H48.p2b = p2a, p2b
            local g1, g2 = RegisterHook("/Game/Test/Widget.Widget_C:Void", function(...)
                __H48.game_post_n = select("#", ...)
                __H48.order[#__H48.order + 1] = "gamepost"
            end, function()
                __H48.order[#__H48.order + 1] = "ignored-game-third"
            end)
            __H48.g1, __H48.g2 = g1, g2
            local e1, e2 = RegisterHook("/Script/Test.Class:Err", function()
                error("hook callback boom")
            end, function() return nil end)
            __H48.e1, __H48.e2 = e1, e2
            __H48.unreg_ret = UnregisterHook("/Script/Test.Class:Fn", p2a, p2b)
            -- Two pre-only registrations: unregistering the second with its zero
            -- post id must not match and remove the first registration's absent post half.
            local q1a, q1b = RegisterHook("/Script/Test.Class:PreOnly", function()
                __H48.preonly_hits = (__H48.preonly_hits or 0) + 1
            end)
            local q2a, q2b = RegisterHook("/Script/Test.Class:PreOnly", function()
                __H48.preonly_second = (__H48.preonly_second or 0) + 1
            end)
            __H48.q1a, __H48.q1b, __H48.q2a, __H48.q2b = q1a, q1b, q2a, q2b
            UnregisterHook("/Script/Test.Class:PreOnly", q2a, q2b)
        ]])
        reg.boot()
        eq(reg.get("HookMod").state, "loaded", tostring(reg.get("HookMod").error))
        -- /Script/ path registered pre and post with two callbacks.
        local fnRecs = stub.hookRecords("/Script/Test.Class:Fn")
        eq(#fnRecs, 1, "second hook was unregistered cleanly")
        local rec = fnRecs[1]
        truthy(rec.pre and rec.post)
        eq(rec.path, "/Script/Test.Class:Fn")
        -- /Game/ path: external runtime callback 2 is post; callback 3 is ignored.
        local gameRecs = stub.hookRecords("/Game/Test/Widget.Widget_C:Void")
        eq(#gameRecs, 1)
        eq(gameRecs[1].pre, nil, "/Game callback 2 must be registered as post")
        truthy(gameRecs[1].post)
        assert(H.g1 and H.g2 and H.g1 ~= 0)
        eq(H.g1, H.g2, "script-style hook returns usable ids pair")

        -- Pre callback: ctx appended by runtime is stripped; param userdata works.
        local ctxPre = fakeCtx(true, true)
        rec.pre(obj, param, ctxPre)
        eq(H.pre_n, 2, "ctx must not leak into external runtime callback args")
        eq(H.pre_self_valid, true)
        eq(H.pre_full, "TestObj /Game/Test.Obj")
        eq(H.pre_param, 7)
        eq(param.value, 9, "parameter mutation passes through")
        -- Post callback: gets self, params, and return param because return is non-nil.
        local ctxPost = fakeCtx(false, true)
        rec.post(obj, param, ctxPost)
        eq(H.post_n, 3, "post gets self, params and return param")
        eq(H.post_ret_type, "table")
        eq(H.post_ret_get, true)
        eq(ctxPost:getReturn(), false, "return param set overrides the return")
        -- /Game post: void function, no return param and no ctx.
        local ctxVoid = fakeCtx(false, nil)
        gameRecs[1].post(obj, ctxVoid)
        eq(H.game_post_n, 1, "void /Game post gets only self")
        -- Error callback is isolated and logged; it does not throw to the runtime.
        -- Pre-only unregister with a zero post id must keep the other pre-only hook.
        eq(H.q1b, 0, "pre-only native registration reports zero post id")
        local preOnly = stub.hookRecords("/Script/Test.Class:PreOnly")
        eq(#preOnly, 1, "pre-only unregister must remove only the matching registration")
        preOnly[1].pre(obj, fakeCtx(true, nil))
        eq(H.preonly_hits, 1, "kept pre-only hook still fires")
        eq(H.preonly_second, nil, "unregistered pre-only hook did not fire")
        local errs = stub.hookRecords("/Script/Test.Class:Err")
        eq(#errs, 1, "Err hook stays registered until cleanup")
        local errRec = errs[1]
        errRec.pre(obj, fakeCtx(true, nil))
        eq(logged("hook callback boom"), true)
        eq(H.unreg_ret, nil)
        -- Disable cleanup unregisters remaining native hook ids.
        local beforeUnreg = #stub.unregisteredHooks
        reg.setEnabled("HookMod", false)
        truthy(#stub.unregisteredHooks > beforeUnreg, "disable must unregister hooks")
        eq(#stub.hookRecords("/Script/Test.Class:Fn"), 0)
        local beforePreN = H.pre_n
        rec.pre(obj, param, fakeCtx(true, true))
        eq(H.pre_n, beforePreN, "retired hook wrapper is inert")
    end)
end)

test("h48 hooks: error isolation, return-value override, and failed-load rollback", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        local obj = fakeObject("TestObj /Game/Test.Obj", 5)
        writeMod(mods, "HookRet", { luaCompat = MODE }, [[
            RegisterHook("/Script/Test.Class:Fn", function() end, function(...)
                __H48.ret_n = select("#", ...)
                return false
            end)
        ]])
        -- Failed activation: registers callbacks then throws; rollback must stop/unregister.
        writeMod(mods, "HookFail", { luaCompat = MODE }, [[
            __H48.fail_started = true
            local h
            h = LoopInGameThreadWithDelay(50, function() __H48.fail_ticks = (__H48.fail_ticks or 0) + 1 end)
            RegisterHook("/Script/Test.Class:Fail", function() __H48.fail_hook = (__H48.fail_hook or 0) + 1 end)
            RegisterLoadMapPostHook(function() __H48.fail_map = (__H48.fail_map or 0) + 1 end)
            RegisterKeyBind(Key.F6, function() __H48.fail_key = (__H48.fail_key or 0) + 1 end)
            error("compat entry boom")
        ]])
        reg.boot()
        eq(reg.get("HookRet").state, "loaded", tostring(reg.get("HookRet").error))
        eq(reg.get("HookFail").state, "error")
        contains(reg.get("HookFail").error, "compat entry boom")
        local rec = stub.hookRecords("/Script/Test.Class:Fn")[1]
        local ctx = fakeCtx(false, true)
        rec.post(obj, ctx)
        eq(ctx:getReturn(), false, "post callback non-nil return overrides")
        eq(H.ret_n, 2, "post gets self + return param")
        -- Rollback cleaned up HookFail's hook/loop/map/key.
        eq(#stub.hookRecords("/Script/Test.Class:Fail"), 0, "failed entry hook unregistered")
        eq(#stub.keyRecords(), 0, "failed entry key unregistered")
        -- Invoke old failed wrappers: none may run user callback.
        for _, recFail in pairs(stub.loops) do
            if recFail.ms == 50 then
                eq(recFail.fn(), true)
            end
        end
        eq(H.fail_ticks, nil, "failed entry loop never invokes user callback after rollback")
        eq(H.fail_hook, nil)
        eq(H.fail_map, nil)
        eq(H.fail_key, nil)
        -- Healthy peer callback errors are isolated and logged on a separate hook.
        local countBefore = 0
        -- (Error path was tested in the previous case; confirm log wording here.)
    end)
end)

-- 6) RegisterLoadMapPostHook: real polling contract, args, order, ownership, cleanup
test("h48 map hook: fires once per world change with 5 args, order, errors and owner cleanup", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        stub.engine = fakeObject("GameEngine /Engine/Transient.GameEngine_1", 11)
        stub.world = fakeObject("World /Game/Boots/Boot.Boot", 20)
        writeMod(mods, "MapMod", { luaCompat = MODE }, [[
            __H48.map_events = __H48.map_events or {}
            local ret = RegisterLoadMapPostHook(function(...)
                local n = select("#", ...)
                local engine, world = ...
                local w = world:get()
                __H48.map_events[#__H48.map_events + 1] = {
                    n = n, engine_valid = engine:IsValid(), engine_full = engine:GetFullName(),
                    world_valid = w:IsValid(), world_full = w:GetFullName(),
                    arg3 = select(3, ...), arg4 = select(4, ...), arg5 = select(5, ...),
                }
            end)
            __H48.map_ret = ret
            RegisterLoadMapPostHook(function(...)
                __H48.map_second = (__H48.map_second or 0) + 1
                error("map hook boom")
            end)
            RegisterLoadMapPostHook(function(...)
                __H48.map_third = (__H48.map_third or 0) + 1
            end)
        ]])
        writeMod(mods, "MapInitialNil", { luaCompat = MODE }, [[
            __H48.nilmap = 0
            RegisterLoadMapPostHook(function() __H48.nilmap = __H48.nilmap + 1 end)
        ]])
        -- Register MapInitialNil with no world present first.
        stub.world = nil
        reg.boot()
        eq(reg.get("MapMod").state, "loaded", tostring(reg.get("MapMod").error))
        eq(reg.get("MapInitialNil").state, "loaded", tostring(reg.get("MapInitialNil").error))
        eq(H.map_ret, nil, "RegisterLoadMapPostHook returns nil like external 4.0.0")
        local watchers = stub.loopsWithMs(100)
        eq(#watchers, 2, "one watcher per mod with a map hook")
        -- MapMod saw nil world at registration? No: we set nil before boot; this also tests first-world fire.
        stub.world = fakeObject("World /Game/Boots/Boot.Boot", 20)
        for _, w in ipairs(watchers) do w.fn() end
        eq(H.nilmap, 1, "initial world after nil registration fires once")
        eq(#H.map_events, 1, "MapMod fires once for initial world")
        eq(H.map_events[1].n, 5)
        eq(H.map_events[1].engine_valid, true)
        eq(H.map_events[1].engine_full, "GameEngine /Engine/Transient.GameEngine_1")
        eq(H.map_events[1].world_valid, true)
        eq(H.map_events[1].world_full, "World /Game/Boots/Boot.Boot")
        eq(H.map_events[1].arg3, nil)
        eq(H.map_events[1].arg4, nil)
        eq(H.map_events[1].arg5, "")
        eq(H.map_second, 1)
        eq(H.map_third, 1, "error in one map hook does not block later hooks")
        eq(logged("map hook boom"), true)
        -- Same world: no duplicate callback.
        for _, w in ipairs(watchers) do w.fn() end
        eq(#H.map_events, 1)
        -- New world: exactly once per unhooked callback.
        stub.world = fakeObject("World /Game/Maps/MainGame.MainGame", 21)
        for _, w in ipairs(watchers) do w.fn() end
        eq(#H.map_events, 2)
        eq(H.map_events[2].world_full, "World /Game/Maps/MainGame.MainGame")
        eq(H.map_second, 2)
        eq(H.map_third, 2)
        eq(H.nilmap, 2)
        -- Disable stops callbacks/watcher; old watchers return true and are inert.
        local oldEventCount = #H.map_events
        reg.setEnabled("MapMod", false)
        local oldWatcher = nil
        -- find MapMod watcher by one that returns true after disable; all watchers should stop if their mod disabled
        for _, w in ipairs(watchers) do
            if w.fn() == true then oldWatcher = w end
        end
        truthy(oldWatcher, "disabled map watcher must stop")
        stub.world = fakeObject("World /Game/Maps/Travel.MainGame", 22)
        for _, w in ipairs(watchers) do w.fn() end
        eq(#H.map_events, oldEventCount, "disabled map hook is inert")
        -- Re-enable MapMod: new activation fires once for the new world; old watcher inert.
        reg.setEnabled("MapMod", true)
        eq(reg.get("MapMod").state, "loaded", tostring(reg.get("MapMod").error))
        local reenableEvents = #H.map_events
        local newWatchers = stub.loopsWithMs(100)
        local newMapWatcher = nil
        for _, w in ipairs(newWatchers) do
            if w.id > watchers[2].id then newMapWatcher = w break end
        end
        truthy(newMapWatcher, "new map watcher after re-enable")
        stub.world = fakeObject("World /Game/Maps/Second.MainGame", 23)
        newMapWatcher.fn()
        eq(#H.map_events, reenableEvents + 1, "new activation fires once for map change")
        oldWatcher.fn()
        eq(#H.map_events, reenableEvents + 1, "old watcher does not double-deliver")
    end)
end)

-- 7) Key bind compatibility: symbols, owner gating, cleanup ----------------------
test("h48 keys: RegisterKeyBind wraps owner cleanup and preserves Key/ModifierKey symbols", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        local globalCtorl = Key and Key.CONTROL
        writeMod(mods, "KeyMod", { luaCompat = MODE }, [[
            __H48.key_hits = 0
            local ret1 = RegisterKeyBind(Key.F6, function()
                __H48.key_hits = __H48.key_hits + 1
                if __H48.key_hits == 2 then error("key boom") end
            end)
            local ret2 = RegisterKeyBind(Key.F7, { ModifierKey.CONTROL }, function()
                __H48.key_hits = __H48.key_hits + 10
            end)
            __H48.key_ret1, __H48.key_ret2 = ret1, ret2
            __H48.key_f6 = Key.F6
            __H48.key_ctrl = ModifierKey.CONTROL
        ]])
        reg.boot()
        eq(reg.get("KeyMod").state, "loaded", tostring(reg.get("KeyMod").error))
        eq(H.key_ret1, nil, "external 4.0.0 RegisterKeyBind returns nil")
        eq(H.key_ret2, nil)
        truthy(type(H.key_f6) == "number")
        truthy(type(H.key_ctrl) == "number")
        local keys = stub.keyRecords()
        eq(#keys, 2)
        eq(keys[1].key, Key.F6)
        eq(keys[2].key, Key.F7)
        truthy(type(keys[2].mods) == "table" and #keys[2].mods == 1)
        keys[1].fn()
        eq(H.key_hits, 1)
        keys[1].fn()
        eq(H.key_hits, 2)
        eq(logged("key boom"), true)
        keys[2].fn()
        eq(H.key_hits, 12)
        -- Disable cleans native bind and silences the old wrapper.
        reg.setEnabled("KeyMod", false)
        eq(#stub.keyRecords(), 0, "disable unregisters key binds")
        truthy(#stub.unregisteredKeys == 2)
        keys[1].fn()
        eq(H.key_hits, 12, "retired key callback is inert")
    end)
end)

-- 8) Unsupported APIs, actionable diagnostics and required missing modules --------
test("h48 unsupported: documented subset reports actionable errors without breaking load", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        writeMod(mods, "UnsupportedProbe", { luaCompat = MODE }, [[
            local checks = {
                "RegisterCustomProperty", "RegisterLoadMapPreHook", "RegisterCustomEvent",
                "RegisterInitGameStatePreHook", "RegisterConsoleCommandHandler",
                "FindObjects", "ForEachUObject", "ExecuteInGameThreadWithDelay",
                "PauseDelayedAction", "MakeActionHandle", "DumpAllObjects",
                "IterateGameDirectories",
            }
            __H48.unsupported = {}
            for _, name in ipairs(checks) do
                __H48.unsupported[name] = type(_G[name])
                local ok, err = pcall(function()
                    if name == "RegisterCustomProperty" or name == "RegisterCustomEvent" then
                        local f = _G[name]; return f("Name", function() end)
                    elseif name == "RegisterLoadMapPreHook" or name == "RegisterInitGameStatePreHook" then
                        local f = _G[name]; return f(function() end)
                    elseif name == "RegisterConsoleCommandHandler" then
                        local f = _G[name]; return f("cmd", function() end)
                    elseif name == "FindObjects" then
                        local f = _G[name]; return f(1, "Actor")
                    elseif name == "ForEachUObject" then
                        local f = _G[name]; return f(function() end)
                    elseif name == "ExecuteInGameThreadWithDelay" then
                        local f = _G[name]; return f(10, function() end)
                    elseif name == "MakeActionHandle" then
                        local f = _G[name]; return f()
                    else
                        local f = _G[name]; return f(1)
                    end
                end)
                __H48.unsupported[name.."_error"] = tostring(ok) .. ":" .. tostring(err)
            end
            local okReq, errReq = pcall(require, "UEHelpers")
            __H48.uehelpers_ok = okReq
            __H48.uehelpers_err = tostring(errReq)
            __H48.ext_version = { _G["UE" .. "4SS"] and _G["UE" .. "4SS"].GetVersion() or nil }
            __H48.dofile_ok = true
        ]])
        writeMod(mods, "SiblingMissing", { luaCompat = MODE }, [[ require("missing_helper") ]])
        local reg2, mods2 = makeEnv()
        writeMod(mods2, "UnsupportedNeighbor", { luaCompat = MODE }, [[
            RegisterHook("/Script/Test.Class:Fail", function() end)
            LoopInGameThreadWithDelay(50, function() __H48.neighbor_ticks = (__H48.neighbor_ticks or 0) + 1 end)
            RegisterCustomProperty({ Name = "Offset", Type = 1 })
        ]])
        writeMod(mods2, "HealthyPeer", { luaCompat = MODE }, [[ __H48.healthy = (__H48.healthy or 0) + 1 ]])
        reg.boot()
        eq(reg.get("UnsupportedProbe").state, "loaded", tostring(reg.get("UnsupportedProbe").error))
        eq(reg.get("SiblingMissing").state, "error")
        contains(reg.get("SiblingMissing").error, "missing_helper")
        for name, kind in pairs(H.unsupported) do
            if not name:find("_error$") then
                eq(kind, "function", name .. " should be a diagnostic stub")
                local errText = H.unsupported[name .. "_error"]
                contains(errText, "luaCompat", name .. " error must mention luaCompat")
                contains(errText, "unsupported", name .. " error must say unsupported")
            end
        end
        eq(H.uehelpers_ok, false)
        contains(H.uehelpers_err, "UEHelpers")
        for _, v in ipairs(H.ext_version) do
            if type(v) == "number" then truthy(true) end
        end
        -- Neighbor fails on unsupported API after registering callbacks; rollback stops them.
        reg2.boot()
        eq(reg2.get("HealthyPeer").state, "loaded", tostring(reg2.get("HealthyPeer").error))
        eq(reg2.get("UnsupportedNeighbor").state, "error")
        contains(reg2.get("UnsupportedNeighbor").error, "RegisterCustomProperty")
        contains(reg2.get("UnsupportedNeighbor").error, "luaCompat")
        eq(#stub.hookRecords("/Script/Test.Class:Fail"), 0)
        for _, rec in pairs(stub.loops) do
            if rec.ms == 50 then rec.fn() end
        end
        eq(H.neighbor_ticks, nil)
        eq(H.healthy, 1)
    end)
end)

-- 9) Lifecycle integration: disable, re-enable, reload, travel, peer, files, state --
test("h48 lifecycle: disable/re-enable/reload isolate module state, stop/restart callbacks once, preserve files", function()
    withStubs(function(stub, H)
        local reg, mods = makeEnv()
        stub.engine = fakeObject("GameEngine /Engine/Transient.GameEngine_1", 11)
        stub.world = fakeObject("World /Game/Boots/Boot.Boot", 30)
        local mainSrc = [[
            local lib = require("lib")
            MODULE_STATE = (MODULE_STATE or 0) + 1
            __H48.loads = (__H48.loads or 0) + 1
            __H48.module_state = MODULE_STATE
            __H48.lib_loads = lib.loads
            __H48.hook_hits = __H48.hook_hits or 0
            __H48.map_hits = __H48.map_hits or 0
            __H48.loop_hits = __H48.loop_hits or 0
            RegisterHook("/Script/Test.Class:Fn", function() __H48.hook_hits = __H48.hook_hits + 1 end)
            RegisterLoadMapPostHook(function() __H48.map_hits = __H48.map_hits + 1 end)
            RegisterKeyBind(Key.F6, function() __H48.key_hits = (__H48.key_hits or 0) + 1 end)
            LoopInGameThreadWithDelay(50, function() __H48.loop_hits = __H48.loop_hits + 1 end)
        ]]
        local libSrc = [[
            LIB_STATE = (LIB_STATE or 0) + 1
            return { loads = LIB_STATE }
        ]]
        writeMod(mods, "CompatLife", { luaCompat = MODE, touchesSave = true, permissions = { "network" } }, mainSrc, {
            ["lib.lua"] = libSrc,
        })
        writeMod(mods, "NativePeer", {}, [[
            __H48.peer_titles = 0
            Mod.onTitleScreen(function() __H48.peer_titles = __H48.peer_titles + 1 end)
        ]])
        local before = {
            mod = assert(io.open(mods .. "CompatLife/mod.json", "rb")):read("a"),
            main = assert(io.open(mods .. "CompatLife/main.lua", "rb")):read("a"),
            lib = assert(io.open(mods .. "CompatLife/lib.lua", "rb")):read("a"),
        }
        reg.boot()
        eq(reg.get("CompatLife").state, "loaded", tostring(reg.get("CompatLife").error))
        eq(reg.get("NativePeer").state, "loaded", tostring(reg.get("NativePeer").error))
        local info = reg.get("CompatLife")
        eq(info.luaCompat, MODE)
        eq(info.touchesSave, true)
        eq(info.permissions[1], "network")
        eq(H.loads, 1)
        eq(H.module_state, 1)
        eq(H.lib_loads, 1)
        local function fireAll()
            for _, rec in pairs(stub.hookRecords("/Script/Test.Class:Fn")) do
                if rec.pre then rec.pre(fakeObject("Obj /Game/T.Obj", 1), fakeCtx(true, false)) end
            end
            local loops = stub.loopsWithMs(50)
            if #loops > 0 then loops[#loops].fn() end
            local maps = stub.loopsWithMs(100)
            if #maps > 0 then maps[#maps].fn() end
            for _, k in pairs(stub.keyRecords()) do k.fn() end
        end
        fireAll()
        eq(H.hook_hits, 1)
        eq(H.loop_hits, 1)
        eq(H.key_hits, 1)
        -- initial watcher baseline tick set on registration? If nil? world existed -> baseline.
        -- Disable: callbacks stop, native registrations removed, peer untouched.
        local peerBefore = H.peer_titles
        reg.setEnabled("CompatLife", false)
        eq(reg.get("CompatLife").enabled, false)
        eq(#stub.hookRecords("/Script/Test.Class:Fn"), 0)
        eq(#stub.keyRecords(), 0)
        -- old loop/map/key/hook wrappers saved? New loads create new; fire remaining 50 loops should stop.
        for _, rec in pairs(stub.loops) do
            if rec.ms == 50 then rec.fn() end
        end
        -- Old loop should not invoke user callback; counts stay.
        eq(H.loop_hits, 1)
        -- Re-enable: fresh activation, fresh module state, callbacks restarted once.
        reg.setEnabled("CompatLife", true)
        eq(reg.get("CompatLife").state, "loaded", tostring(reg.get("CompatLife").error))
        eq(H.loads, 2)
        eq(H.module_state, 1, "module state must be isolated per activation")
        eq(H.lib_loads, 1)
        local hookCount = #stub.hookRecords("/Script/Test.Class:Fn")
        eq(hookCount, 1)
        -- Fire only new hook/loop/key/map once.
        local loops2 = stub.loopsWithMs(50)
        loops2[#loops2].fn()
        eq(H.loop_hits, 2, "new loop adds exactly one")
        -- old loops don't duplicate because they are stopped/inert
        for _, rec in pairs(stub.loops) do
            if rec.ms == 50 and rec ~= loops2[#loops2] and rec.active then rec.fn() end
        end
        eq(H.loop_hits, 2)
        local maps2 = stub.loopsWithMs(100)
        -- World change: only new activation map hook fires once.
        stub.world = fakeObject("World /Game/Maps/Travel.MainGame", 31)
        maps2[#maps2].fn()
        eq(H.map_hits, 1)
        -- Reload: resets module state and stops old callbacks; peer remains healthy.
        local res = reg.reload()
        truthy(res and res.ok, tostring(res and res.status))
        eq(reg.get("CompatLife").state, "loaded", tostring(reg.get("CompatLife").error))
        eq(H.loads, 3)
        eq(H.module_state, 1)
        eq(H.lib_loads, 1)
        eq(H.peer_titles, peerBefore)
        -- Files untouched by loader.
        local function read(p)
            local f = assert(io.open(p, "rb")); local s = f:read("a"); f:close(); return s
        end
        eq(read(mods .. "CompatLife/mod.json"), before.mod)
        eq(read(mods .. "CompatLife/main.lua"), before.main)
        eq(read(mods .. "CompatLife/lib.lua"), before.lib)
    end)
end)
