-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.safe: Mod.safe.{hook, weakRef, find, patchProperty}
-- Provides lifetime validation, structured diagnostics, and automatic teardown.
-- For deferred/game-thread scheduling from hooks, use the scheduling primitives (Mod.gameThread, Mod.delay, Mod.nextTick).
local log = require("core.log")
local ownership = require("core.ownership")
local objects = require("api.objects")

local S = {}
local MAX_DIAG_LOGS = 5

local function isValidUObject(obj)
    if obj == nil then return false end
    local t = type(obj)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return obj:IsValid() end)
    return ok and v == true
end

local function captureIdentity(obj)
    local fullName, className
    local okFull, fn = pcall(function() return obj:GetFullName() end)
    if okFull and type(fn) == "string" then fullName = fn end
    local okCls, cn = pcall(function()
        local cls = obj:GetClass()
        if cls and type(cls.GetFName) == "function" then
            return cls:GetFName():ToString()
        end
        return nil
    end)
    if okCls and type(cn) == "string" then className = cn end
    return { fullName = fullName, className = className }
end

local function isWeakRef(v)
    return type(v) == "table" and type(v.get) == "function" and type(v.isValid) == "function"
        and type(v.release) == "function"
end

function S.forMod(m, api, Mod)
    local id = m.id
    local function alive() return m.enabled ~= false end
    local localSlots = {}
    local safe = {}

    function safe.weakRef(obj, labelOrOpts)
        local label
        if type(labelOrOpts) == "string" then
            label = labelOrOpts
        elseif type(labelOrOpts) == "table" then
            label = labelOrOpts.label
        elseif labelOrOpts ~= nil then
            error("Mod.safe.weakRef: second argument must be a string label or options table", 2)
        end

        if not isValidUObject(obj) then
            local desc = label and (" (" .. tostring(label) .. ")") or ""
            return nil, "Mod.safe.weakRef: invalid or stale UObject" .. desc
        end

        local target = obj
        local identity = captureIdentity(obj)
        local released = false
        local lastError = nil

        local function validate()
            if released then
                lastError = "reference was released"
                return false, lastError
            end
            if not alive() then
                lastError = "mod is disabled"
                return false, lastError
            end
            if not isValidUObject(target) then
                lastError = string.format("target UObject is no longer valid (%s)",
                    tostring(label or identity.fullName or "unknown"))
                return false, lastError
            end
            if identity.className ~= nil then
                local okCls, cn = pcall(function()
                    local cls = target:GetClass()
                    if cls and type(cls.GetFName) == "function" then
                        return cls:GetFName():ToString()
                    end
                    return nil
                end)
                if not okCls or cn ~= identity.className then
                    lastError = string.format("target UObject identity changed or became unreadable (expected %s, got %s)",
                        tostring(identity.className), tostring(okCls and cn or "error"))
                    return false, lastError
                end
            end
            return true, nil
        end

        local ref = {}

        function ref.isValid(_)
            local ok = validate()
            return ok
        end

        function ref.get(_)
            local ok, err = validate()
            if not ok then return nil, "Mod.safe.weakRef: " .. tostring(err) end
            return target, nil
        end

        function ref.with(_, fn)
            if type(fn) ~= "function" then error("weakRef:with expects a function", 2) end
            local current, err = ref:get()
            if not current then return false, err end
            local ok, res = pcall(fn, current)
            if not ok then
                lastError = tostring(res)
                return false, lastError
            end
            return true, res
        end

        function ref.read(_, propPath)
            local current, err = ref:get()
            if not current then return nil, err end
            local val, rerr = objects.reflectGet(current, propPath)
            if rerr ~= nil then
                lastError = tostring(rerr)
                return nil, lastError
            end
            return val, nil
        end

        function ref.write(_, propPath, value)
            local current, err = ref:get()
            if not current then return false, err end
            local ok, werr = objects.reflectSet(current, propPath, value)
            if not ok then
                lastError = tostring(werr)
                return false, lastError
            end
            return true, nil
        end

        function ref.info(_)
            local ok = validate()
            return {
                valid = ok,
                label = label,
                fullName = identity.fullName,
                className = identity.className,
                released = released,
                lastError = lastError,
            }
        end

        function ref.release(_)
            if released then return false end
            released = true
            target = nil
            return true
        end

        ownership.defer(m, "safe weakRef " .. tostring(label or identity.fullName or "object"), function()
            ref:release()
        end)

        return ref, nil
    end

    function safe.find(target, opts)
        if type(target) ~= "string" or target == "" then
            error("Mod.safe.find: target must be a non-empty string", 2)
        end
        if opts ~= nil and type(opts) ~= "table" then
            error("Mod.safe.find: opts must be a table", 2)
        end
        opts = opts or {}

        local obj
        if opts.byName == true or opts.className ~= nil
            or target:find("/", 1, true) or target:find(":", 1, true) or target:find("%.") then
            obj = objects.findByName(target, opts.className)
        else
            obj = objects.find(target)
        end

        if not isValidUObject(obj) then
            local err = string.format("Mod.safe.find(%s): no valid live object found", target)
            if opts.warn == true then log.modWarn(id, "%s", err) end
            return nil, err
        end

        if opts.weak == true then
            return safe.weakRef(obj, opts.label or target)
        end
        return obj, nil
    end

    function safe.hook(path, preOrOpts, post)
        if type(path) ~= "string" or path == "" then
            error("Mod.safe.hook: path must be a non-empty string", 2)
        end
        local opts, pre
        if type(preOrOpts) == "table" then
            opts = preOrOpts
            pre, post = opts.pre, opts.post
        else
            opts = {}
            pre = preOrOpts
        end
        if pre ~= nil and type(pre) ~= "function" then
            error("Mod.safe.hook: pre must be a function or nil", 2)
        end
        if post ~= nil and type(post) ~= "function" then
            error("Mod.safe.hook: post must be a function or nil", 2)
        end
        local block = opts.block
        if block ~= nil and block ~= true and block ~= false and type(block) ~= "function" then
            error("Mod.safe.hook: block must be true, false or a function", 2)
        end
        if not pre and not post and not block then
            error("Mod.safe.hook: give a pre and/or post callback, or block = true", 2)
        end

        local stats = {
            path = path,
            calls = 0,
            errors = 0,
            skippedInvalidSelf = 0,
            lastError = nil,
        }
        local active = true
        local invalidSelfLogs = 0
        local errorLogs = 0

        local function wrapCallback(phaseLabel, fn)
            if not fn then return nil end
            return function(selfObj, ...)
                if not active or not alive() then return end
                if not opts.allowInvalidSelf and not isValidUObject(selfObj) then
                    stats.skippedInvalidSelf = stats.skippedInvalidSelf + 1
                    stats.lastError = "invalid or stale self UObject in " .. path .. " (" .. phaseLabel .. ")"
                    invalidSelfLogs = invalidSelfLogs + 1
                    if invalidSelfLogs <= MAX_DIAG_LOGS then
                        log.modWarn(id, "Mod.safe.hook(%s) %s: %s", path, phaseLabel, stats.lastError)
                    end
                    return
                end
                stats.calls = stats.calls + 1
                local ok, res = pcall(fn, selfObj, ...)
                if not ok then
                    stats.errors = stats.errors + 1
                    stats.lastError = tostring(res)
                    errorLogs = errorLogs + 1
                    if errorLogs <= MAX_DIAG_LOGS then
                        log.modError(id, "Mod.safe.hook(%s) %s failed: %s", path, phaseLabel, stats.lastError)
                    end
                    return
                end
                return res
            end
        end

        local wrappedBlock = block
        if type(block) == "function" then
            wrappedBlock = function(selfObj, ...)
                if not active or not alive() then return false end
                if not opts.allowInvalidSelf and not isValidUObject(selfObj) then
                    stats.skippedInvalidSelf = stats.skippedInvalidSelf + 1
                    stats.lastError = "invalid or stale self UObject in " .. path .. " (block)"
                    return false
                end
                local ok, res = pcall(block, selfObj, ...)
                if not ok then
                    stats.errors = stats.errors + 1
                    stats.lastError = tostring(res)
                    errorLogs = errorLogs + 1
                    if errorLogs <= MAX_DIAG_LOGS then
                        log.modError(id, "Mod.safe.hook(%s) block failed: %s", path, stats.lastError)
                    end
                    return false
                end
                return res and true or false
            end
        end

        local rawHandle, err = Mod.hook(path, {
            pre = wrapCallback("pre", pre),
            post = wrapCallback("post", post),
            block = wrappedBlock,
        })
        if not rawHandle then
            return nil, "Mod.safe.hook(" .. path .. "): " .. tostring(err)
        end

        local handle = {
            path = rawHandle.path,
            id = rawHandle.id,
            ids = rawHandle.ids,
        }

        function handle.isActive()
            return active and rawHandle.isActive()
        end

        function handle.unhook()
            if not active then return false end
            active = false
            return rawHandle.unhook()
        end

        function handle.stats()
            return {
                path = stats.path,
                active = handle.isActive(),
                calls = stats.calls,
                errors = stats.errors,
                skippedInvalidSelf = stats.skippedInvalidSelf,
                lastError = stats.lastError,
            }
        end

        ownership.defer(m, "safe hook " .. path, function()
            if active then handle.unhook() end
        end)

        return handle, nil
    end

    function safe.patchProperty(target, propPath, value, opts)
        if type(propPath) ~= "string" or propPath == "" then
            error("Mod.safe.patchProperty: propPath must be a non-empty string", 2)
        end
        if opts ~= nil and type(opts) ~= "table" then
            error("Mod.safe.patchProperty: opts must be a table", 2)
        end
        opts = opts or {}

        local obj
        if type(target) == "string" then
            local found, ferr = safe.find(target, { className = opts.className, byName = opts.byName })
            if not found then
                return nil, "Mod.safe.patchProperty(" .. propPath .. "): " .. tostring(ferr)
            end
            obj = found
        elseif isWeakRef(target) then
            local resolved, rerr = target:get()
            if not resolved then
                return nil, "Mod.safe.patchProperty(" .. propPath .. "): " .. tostring(rerr)
            end
            obj = resolved
        else
            obj = target
        end

        if not isValidUObject(obj) then
            return nil, string.format("Mod.safe.patchProperty(%s): invalid or stale target UObject", propPath)
        end

        local identity = captureIdentity(obj)
        local orig, rerr = objects.reflectGet(obj, propPath)
        if rerr ~= nil and not opts.allowNilOriginal then
            return nil, string.format("Mod.safe.patchProperty(%s): cannot read original value: %s",
                propPath, tostring(rerr))
        end

        local slots = (type(api.shared) == "table" and api.shared.safePatches) or localSlots
        if type(api.shared) == "table" and not api.shared.safePatches then
            api.shared.safePatches = slots
        end
        local slotKey = tostring(identity.fullName or obj) .. "::" .. propPath
        local actions = {}
        local lastError = nil
        local restored = false

        local function readFn()
            local v = objects.reflectGet(obj, propPath)
            return v
        end

        local function writeFn(v)
            if not isValidUObject(obj) then
                return false, "target UObject is no longer valid"
            end
            return objects.reflectSet(obj, propPath, v)
        end

        local ok, werr = ownership.patch(actions, slots, slotKey, readFn, writeFn, value)
        if not ok then
            lastError = tostring(werr)
            return nil, string.format("Mod.safe.patchProperty(%s): write failed: %s", propPath, lastError)
        end

        if opts.verify ~= false then
            local _, verr = objects.reflectGet(obj, propPath)
            if verr ~= nil then
                ownership.drain(actions)
                lastError = tostring(verr)
                return nil, string.format("Mod.safe.patchProperty(%s): verification read-back failed: %s",
                    propPath, lastError)
            end
        end

        local function doRestore()
            if restored then return false end
            local wasValid = isValidUObject(obj)
            local dok, derr = ownership.drain(actions)
            if not dok then
                lastError = tostring(derr)
                if not wasValid and not opts.strictRestore then
                    restored = true
                    log.modWarn(id, "Mod.safe.patchProperty(%s): target became invalid before restore (%s)",
                        propPath, lastError)
                    return true
                end
                return false, lastError
            end
            restored = true
            return true
        end

        local subRestore = ownership.subscription(m, "safe patchProperty " .. propPath, doRestore)

        local handle = {}
        function handle.restore()
            return subRestore()
        end
        function handle.isActive()
            return not restored
        end
        function handle.info()
            return {
                property = propPath,
                active = not restored,
                targetName = identity.fullName,
                className = identity.className,
                original = orig,
                value = value,
                restored = restored,
                lastError = lastError,
            }
        end

        return handle, nil
    end

    return safe
end

return S
