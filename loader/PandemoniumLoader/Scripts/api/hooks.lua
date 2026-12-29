-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.hooks: Mod.hook and Mod.onObject. Error isolation, logging (rate limited) and gating on mod enable state.
--
-- Hook callbacks keep the historical signature (self, param...).  The runtime appends one extra
-- `ctx` argument at the end: ctx:skip(), ctx:setReturn(value), ctx:getReturn(), ctx:isPre()/isPost().
-- `Mod.hook(path, {pre=, post=, block=})` uses it for blocking the original call.
--
-- Removal is real when the runtime provides UnregisterHook / UnregisterNotify: unhook() frees the
-- dispatch slot.  On an older runtime those functions are absent and unhook() only silences the
-- callbacks.  Disabling a mod unhooks everything it registered (see m.cleanups).
local log = require("core.log")
local breaker = require("core.breaker")
local ownership = require("core.ownership")
local profiler = require("core.profiler").shared

local H = {}

-- Call UnregisterHook for every distinct, non-zero registration id. Native
-- false/nil means the id is already absent and counts as removed; a thrown Lua
-- error is uncertain and propagates so the record keeps its retry ownership.
local function unregister_hook_ids(ids)
    local un = rawget(_G, "UnregisterHook")
    if type(un) ~= "function" then return end
    local seen, failure = {}, nil
    for _, id in ipairs(ids or {}) do
        if id ~= nil and id ~= 0 and not seen[id] then
            seen[id] = true
            local ok, removed = pcall(un, id)
            if not ok then failure = failure or tostring(removed) end
        end
    end
    if failure then error("UnregisterHook failed: " .. failure) end
end

-- Call UnregisterNotify for a NotifyOnNewObject registration id. As with hooks,
-- false/nil is an already-absent native id; only a thrown error is retryable.
local function unregister_notify_id(id)
    local un = rawget(_G, "UnregisterNotify")
    if type(un) == "function" and id ~= nil and id ~= 0 then
        local ok, removed = pcall(un, id)
        if not ok then error("UnregisterNotify failed: " .. tostring(removed)) end
    end
end

-- Wrap a user pre callback (or nil) so `block` can request the skip.
-- The callback receives (self, ...params, ctx); ctx is always the last argument.
local function with_block(pre, block)
    if block == nil or block == false then return pre end
    return function(...)
        if pre then pre(...) end
        local n = select("#", ...)
        local ctx = n > 0 and select(n, ...) or nil
        local skip = block == true
        if type(block) == "function" then skip = block(...) and true or false end
        if skip and (type(ctx) == "userdata" or type(ctx) == "table")
            and type(ctx.skip) == "function" then
            ctx:skip()
        end
    end
end

function H.forMod(m, alive)
    local id = m.id
    local h = {}

    -- Registrations that belong to the current load; used to remove them when
    -- the mod is disabled.  `cleanupAdded` keeps m.cleanups small.
    local records = {}
    local cleanupAdded = false

    local function stop_record(record)
        if record.stopped or not record.stop then return true end
        record.stopped = true
        local ok, err = pcall(record.stop)
        if not ok then record.stopped = false; return false, err end
        return true
    end

    local function suspend(record)
        if not record.active then return end
        -- Stop callbacks immediately, but retain the record and cleanup ownership
        -- when native unregistration throws so a later cleanup can retry it.
        record.active = false
        local ok, err = stop_record(record)
        if not ok then
            log.modError(id, "unhook on quarantine failed: %s", tostring(err))
            return false
        end
        for i = #records, 1, -1 do
            if records[i] == record then table.remove(records, i) end
        end
        return true
    end

    local function forget(record)
        if not record.active then return false end
        local ok, err = stop_record(record)
        if not ok then error(tostring(err), 2) end
        record.active = false
        for i = #records, 1, -1 do
            if records[i] == record then table.remove(records, i) end
        end
        return true
    end

    local function ensure_cleanup()
        if cleanupAdded then return end
        cleanupAdded = true
        local cleanups = m.cleanups
        if type(cleanups) ~= "table" then cleanups = {}; m.cleanups = cleanups end
        -- Explicit owned retry contract: a thrown native unregistration keeps
        -- the cleanup retryable through Registry.reload, while one-shot sticky
        -- failures elsewhere are not blindly replayed. On retry, stopped records
        -- are skipped and the failed unregistration is attempted again.
        ownership.defer(m, "hooks", function()
            -- Copy first: forget() removes entries from the live list.
            local pending = {}
            for i = 1, #records do pending[i] = records[i] end
            -- Retry any previously failed stop first in the same reverse order.
            local failure
            for i = #pending, 1, -1 do
                local record = pending[i]
                record.active = false
                if record.stop and not record.stopped then
                    record.stopped = true
                    local ok, err = pcall(record.stop)
                    if not ok then record.stopped = false; failure = failure or err end
                end
            end
            if failure then error(failure) end
            records = {}
            cleanupAdded = false
        end, { retryable = true })
    end

    local function track(record)
        records[#records + 1] = record
        ensure_cleanup()
    end

    local function guard(label, fn, kind, record)
        fn = profiler.wrap(id, kind or "hook", label, fn)
        local state = breaker.new({
            modId = id,
            kind = kind or "hook",
            label = label,
            onTrip = record and function() suspend(record) end,
        })
        return function(...)
            if not alive() then return end
            if record and not record.active then return end
            if state.quarantined then state:skip(); return end
            local ok, res = pcall(fn, ...)
            if not ok then
                state:fail(res)
                return
            end
            state:success()
            return res
        end
    end

    -- hook(path, pre, post) or hook(path, {pre=, post=, block=true|fn}) -> handle or nil, err.
    -- pre/post receive (self, ...params, ctx); block=true skips the original, block=fn skips
    -- when fn returns true.
    function h.hook(path, pre, post)
        if type(path) ~= "string" or path == "" then error("Mod.hook: path must be a string", 2) end
        local opts
        if type(pre) == "table" then
            opts = pre
            pre, post = opts.pre, opts.post
        end
        if pre ~= nil and type(pre) ~= "function" then error("Mod.hook: pre must be a function or nil", 2) end
        if post ~= nil and type(post) ~= "function" then error("Mod.hook: post must be a function or nil", 2) end
        local block = opts and opts.block
        if block ~= nil and block ~= true and block ~= false and type(block) ~= "function" then
            error("Mod.hook: block must be true, false or a function", 2)
        end
        if not pre and not post and not block then
            error("Mod.hook: give a pre and/or post callback, or block = true", 2)
        end
        local reg = rawget(_G, "RegisterHook")
        if type(reg) ~= "function" then
            local err = "RegisterHook unavailable for " .. path
            log.modWarn(id, "Mod.hook(%s) could not register: %s", path, err)
            return nil, err
        end

        local record = { active = true }
        local gpre = (pre or block) and guard("hook " .. path .. " (pre)", with_block(pre, block), "hook", record)
        local gpost = post and guard("hook " .. path .. " (post)", post, "hook", record)
        local function gate(g) return g and function(...) if record.active then return g(...) end end end
        local ok, a, b = pcall(reg, path, gate(gpre), gate(gpost))
        if not ok then
            log.modWarn(id, "Mod.hook(%s) failed to register (expected function path/signature): %s", path, tostring(a))
            return nil, tostring(a)
        end
        local ids = {}
        if a ~= nil and a ~= 0 then ids[#ids + 1] = a end
        if b ~= nil and b ~= 0 and b ~= a then ids[#ids + 1] = b end
        record.stop = function() unregister_hook_ids(ids) end
        track(record)

        local handle = { path = path, ids = ids, id = ids[1] }
        function handle.unhook() return forget(record) end
        function handle.isActive() return record.active end
        return handle
    end

    -- onObject(classPath, fn(obj)) -> handle or nil, err.  unhook() unregisters the listener.
    function h.onObject(classPath, fn)
        if type(classPath) ~= "string" or classPath == "" then error("Mod.onObject: classPath must be a string", 2) end
        if type(fn) ~= "function" then error("Mod.onObject: callback must be a function", 2) end
        local reg = rawget(_G, "NotifyOnNewObject")
        if type(reg) ~= "function" then
            local err = "NotifyOnNewObject unavailable for " .. classPath
            log.modWarn(id, "Mod.onObject(%s) could not register: %s", classPath, err)
            return nil, err
        end
        local record = { active = true }
        local g = guard("onObject " .. classPath, fn, "event", record)
        local ok, notify_id = pcall(reg, classPath, function(obj)
            if record.active then g(obj) end
        end)
        if not ok then
            log.modWarn(id, "Mod.onObject(%s) failed to register: %s", classPath, tostring(notify_id))
            return nil, tostring(notify_id)
        end
        record.stop = function() unregister_notify_id(notify_id) end
        track(record)
        local handle = { classPath = classPath, id = notify_id }
        function handle.unhook() return forget(record) end
        function handle.isActive() return record.active end
        return handle
    end
    return h
end

return H
