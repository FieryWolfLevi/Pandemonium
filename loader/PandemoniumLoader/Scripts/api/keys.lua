-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.keys: Mod.keys. Key binds with modifiers, conflict warnings between mods and gating on mod enable state.
--
-- unbind() is real when the runtime provides UnregisterKeyBind: it removes the native bind and
-- frees the key in the conflict table.  On an older runtime it only silences the handler.
-- Disabling a mod unbinds everything it registered (see m.cleanups).
local log = require("core.log")
local profiler = require("core.profiler").shared

local K = {}

-- Conflict table shared by all mods of one registry.
function K.newShared() return { binds = {} } end

local MODS = { ctrl = "CONTROL", shift = "SHIFT", alt = "ALT" }

-- Canonical signature such as "CTRL+SHIFT+F6" (pure).
function K.signature(keyName, mods)
    local parts = {}
    if mods and mods.ctrl then parts[#parts + 1] = "CTRL" end
    if mods and mods.shift then parts[#parts + 1] = "SHIFT" end
    if mods and mods.alt then parts[#parts + 1] = "ALT" end
    parts[#parts + 1] = tostring(keyName)
    return table.concat(parts, "+")
end

-- Remove a bind from the native dispatch registry and the shared conflict table.
local function forget(shared, sig, entry, record)
    if not record.active then return false end
    record.active = false
    entry.active = false
    if entry.conflicts then pcall(entry.conflicts.release, "keybind", sig, entry.id) end
    local un = rawget(_G, "UnregisterKeyBind")
    local failure
    if type(un) == "function" and entry.bindId ~= nil and entry.bindId ~= 0 then
        local ok, removed = pcall(un, entry.bindId)
        if not ok or removed == false then failure = tostring(removed) end
    end
    local list = shared.binds[sig]
    if type(list) == "table" then
        for i = #list, 1, -1 do
            if list[i] == entry then table.remove(list, i) end
        end
        if #list == 0 then shared.binds[sig] = nil end
    end
    if failure then error("UnregisterKeyBind failed: " .. failure) end
    return true
end

-- conflicts (optional): the registry's data-conflict store (core.conflicts); key binds are claimed as kind "keybind".
function K.forMod(m, alive, getSetting, shared, conflicts)
    local id = m.id
    local k = {}
    shared = shared or K.newShared()

    -- Binds that belong to the current load; used to remove them when the mod
    -- is disabled.  `cleanupAdded` keeps m.cleanups small.
    local records = {}
    local cleanupAdded = false

    local function ensure_cleanup()
        if cleanupAdded then return end
        cleanupAdded = true
        local cleanups = m.cleanups
        if type(cleanups) ~= "table" then cleanups = {}; m.cleanups = cleanups end
        cleanups[#cleanups + 1] = function()
            local pending = {}
            for i = 1, #records do pending[i] = records[i] end
            local failure
            for i = #pending, 1, -1 do
                local record = pending[i]
                if record.active and record.stop then
                    local ok, err = pcall(record.stop)
                    if not ok then failure = err end
                end
            end
            if failure then error(failure) end
            records = {}
            cleanupAdded = false
        end
    end

    -- Key enum name for a "key" setting of this mod (or nil).
    function k.fromSetting(settingKey)
        local name = getSetting(m, settingKey)
        local E = rawget(_G, "Key")
        if type(name) == "string" and type(E) == "table" then return E[name] end
        return nil
    end

    -- bind(keyNameOrSetting, fn, {ctrl=,shift=,alt=}) -> handle {unbind=fn, signature=} or nil, err
    function k.bind(keyOrSetting, fn, mods)
        if type(fn) ~= "function" then error("Mod.keys.bind: callback must be a function", 2) end
        local E = rawget(_G, "Key")
        local name = keyOrSetting
        if type(name) ~= "string" then return nil, "key must be a key name or the id of a 'key' setting" end
        local fromSetting = getSetting(m, name)
        if type(fromSetting) == "string" then name = fromSetting end
        if type(E) ~= "table" or E[name] == nil then
            log.modError(id, "Mod.keys.bind: unknown key '%s'", tostring(name))
            return nil, "unknown key '" .. tostring(name) .. "'"
        end
        local mk = rawget(_G, "ModifierKey")
        local modList = {}
        if type(mods) == "table" and type(mk) == "table" then
            for flag, enumName in pairs(MODS) do
                if mods[flag] and mk[enumName] ~= nil then modList[#modList + 1] = mk[enumName] end
            end
        end
        local sig = K.signature(name, mods)
        local entry = { id = id, mod = m, active = true }
        for _, other in ipairs(shared.binds[sig] or {}) do
            if other.id ~= id and other.active and other.mod.enabled ~= false then
                log.modWarn(id, "key conflict: %s is also bound by mod '%s'", sig, other.id)
                log.modWarn(other.id, "key conflict: %s is also bound by mod '%s'", sig, id)
            end
        end
        shared.binds[sig] = shared.binds[sig] or {}
        table.insert(shared.binds[sig], entry)

        local function fire()
            local ge = rawget(_G, "ExecuteInGameThread")
            local function call()
                if not entry.active or not alive() then return end
                local ok, err = pcall(profiler.wrap(id, "key", sig, fn))
                if not ok then log.modError(id, "key handler (%s) failed: %s", sig, tostring(err)) end
            end
            if type(ge) == "function" then ge(call) else call() end
        end
        local reg = rawget(_G, "RegisterKeyBind")
        if type(reg) ~= "function" then
            forget(shared, sig, entry, { active = true })
            return nil, "RegisterKeyBind unavailable"
        end
        local ok, bindId
        if #modList > 0 then ok, bindId = pcall(reg, E[name], modList, fire) else ok, bindId = pcall(reg, E[name], fire) end
        if not ok then
            -- Undo the conflict-table entry added above.
            forget(shared, sig, entry, { active = true })
            log.modError(id, "Mod.keys.bind(%s) failed: %s", sig, tostring(bindId))
            return nil, tostring(bindId)
        end
        entry.bindId = bindId
        if conflicts then
            entry.conflicts = conflicts
            pcall(conflicts.claim, "keybind", sig, id)
        end
        local record = { active = true }
        record.stop = function() forget(shared, sig, entry, record) end
        records[#records + 1] = record
        ensure_cleanup()
        local h = { signature = sig, id = bindId }
        function h.unbind() return forget(shared, sig, entry, record) end
        function h.isActive() return record.active end
        return h
    end
    return k
end

return K
