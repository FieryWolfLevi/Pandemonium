-- core.profiles: named mod profiles (which mods are enabled), stored in config/state.json.
--
-- A profile records an enabled/disabled flag for mod ids. Applying a profile enables and disables mods through the
-- registry, so cleanup, dependency checks and restart-required reporting behave exactly like toggling in the Mods menu.
-- Mods that are not listed in the profile are left alone (strict = true disables them as well).
--
-- Pure Lua: the registry passes `host` = { state = fn -> state, list = fn -> ModInfo[], setEnabled = fn(id, bool) }.

local P = {}

P.MAX_NAME = 64

function P.validName(name)
    if type(name) ~= "string" then return false end
    if #name < 1 or #name > P.MAX_NAME then return false end
    if name:find("[%c]") or name:match("^%s") or name:match("%s$") then return false end
    return true
end

local function sortedKeys(t)
    local out = {}
    for k in pairs(t) do out[#out + 1] = k end
    table.sort(out)
    return out
end

function P.new(host)
    local pr = {}

    local function st() return host.state() end

    local function copyMods(map)
        local o = {}
        for k, v in pairs(map or {}) do o[k] = v end
        return o
    end

    function pr.available() return host.state() ~= nil end

    function pr.list()
        local s = st()
        local out = {}
        if not s then return out end
        for _, name in ipairs(sortedKeys(s.profiles)) do
            local p = s.profiles[name]
            local n, on = 0, 0
            for _, v in pairs(p.mods) do n = n + 1; if v then on = on + 1 end end
            out[#out + 1] = { name = name, mods = n, enabled = on, active = s.activeProfile == name, created = p.created }
        end
        return out
    end

    function pr.get(name)
        local s = st()
        local p = s and s.profiles[name]
        if not p then return nil end
        return { name = name, mods = copyMods(p.mods), created = p.created, active = s.activeProfile == name }
    end

    function pr.active()
        local s = st()
        return s and s.activeProfile or nil
    end

    -- save(name, opts?) captures the current enabled flags of every valid mod. opts.only = { ids } limits it.
    function pr.save(name, opts)
        local s = st()
        if not s then return nil, "loader state is not ready" end
        if not P.validName(name) then return nil, "invalid profile name" end
        opts = opts or {}
        local only
        if type(opts.only) == "table" then
            only = {}
            for _, id in ipairs(opts.only) do only[id] = true end
        end
        local mods = {}
        for _, info in ipairs(host.list()) do
            if not only or only[info.id] then mods[info.id] = info.enabled == true end
        end
        local old = s.profiles[name]
        s.setProfile(name, mods, old and old.created or host.now())
        s.setActiveProfile(name)
        local ok, err = s.save()
        if not ok then return nil, tostring(err) end
        return pr.get(name)
    end

    -- diff(name, opts?) -> plan { enable = {ids}, disable = {ids}, unchanged = n, missing = {ids not installed} }
    function pr.diff(name, opts)
        local s = st()
        local p = s and s.profiles[name]
        if not p then return nil, "unknown profile '" .. tostring(name) .. "'" end
        opts = opts or {}
        local installed, plan = {}, { enable = {}, disable = {}, unchanged = 0, missing = {}, name = name }
        for _, info in ipairs(host.list()) do installed[info.id] = info end
        for _, id in ipairs(sortedKeys(p.mods)) do
            local info = installed[id]
            if not info then
                plan.missing[#plan.missing + 1] = id
            elseif info.state == "error" and info.error and not info.enabled and p.mods[id] then
                plan.missing[#plan.missing + 1] = id -- cannot be enabled
            elseif (info.enabled == true) == p.mods[id] then
                plan.unchanged = plan.unchanged + 1
            elseif p.mods[id] then
                plan.enable[#plan.enable + 1] = id
            else
                plan.disable[#plan.disable + 1] = id
            end
        end
        if opts.strict then
            for _, id in ipairs(sortedKeys(installed)) do
                if p.mods[id] == nil and installed[id].enabled == true then plan.disable[#plan.disable + 1] = id end
            end
            table.sort(plan.disable)
        end
        return plan
    end

    -- apply(name, opts?) -> result { ok, plan, enabled = {ids}, disabled = {ids}, failed = { {id, error} }, restartRequired }
    -- opts.dryRun = true only returns the plan; opts.strict also disables unlisted enabled mods.
    function pr.apply(name, opts)
        opts = opts or {}
        local plan, err = pr.diff(name, opts)
        if not plan then return nil, err end
        local result = { ok = true, plan = plan, enabled = {}, disabled = {}, failed = {}, restartRequired = false,
            dryRun = opts.dryRun == true }
        if opts.dryRun then return result end
        local function change(id, value, bucket)
            local res, e = host.setEnabled(id, value)
            if e then
                result.failed[#result.failed + 1] = { id = id, error = tostring(e) }
                result.ok = false
            else
                bucket[#bucket + 1] = id
                if type(res) == "table" and res.restartRequired then result.restartRequired = true end
            end
        end
        -- Disable first so a profile can swap two mods that conflict with each other.
        for _, id in ipairs(plan.disable) do change(id, false, result.disabled) end
        for _, id in ipairs(plan.enable) do change(id, true, result.enabled) end
        local s = st()
        s.setActiveProfile(name)
        local ok, serr = s.save()
        if not ok then
            result.ok = false
            result.failed[#result.failed + 1] = { id = "(state)", error = tostring(serr) }
        end
        return result
    end

    -- Rename/delete must not leave their in-memory mutation behind when state.save fails.
    -- Snapshot only the profile map, active selection and dirty flag so unrelated pending
    -- state changes are kept, and restore the pre-operation dirty flag exactly.
    local function snapshotProfileState(s)
        local profiles = {}
        for name, profile in pairs(s.profiles) do profiles[name] = profile end
        return { profiles = profiles, activeProfile = s.activeProfile, dirty = s.dirty }
    end

    local function restoreProfileState(s, snapshot)
        for name in pairs(s.profiles) do s.profiles[name] = nil end
        for name, profile in pairs(snapshot.profiles) do s.profiles[name] = profile end
        s.activeProfile = snapshot.activeProfile
        s.dirty = snapshot.dirty
    end

    local function saveProfileState(s, snapshot)
        local callOk, ok, err = pcall(s.save)
        if not callOk then
            restoreProfileState(s, snapshot)
            return false, tostring(ok)
        end
        if not ok then
            restoreProfileState(s, snapshot)
            return false, tostring(err)
        end
        return true
    end

    function pr.delete(name)
        local s = st()
        if not s or not s.profiles[name] then return false, "unknown profile '" .. tostring(name) .. "'" end
        local snapshot = snapshotProfileState(s)
        s.deleteProfile(name)
        local ok, err = saveProfileState(s, snapshot)
        if not ok then return false, err end
        return true
    end

    function pr.rename(old, new)
        local s = st()
        if not s or not s.profiles[old] then return false, "unknown profile '" .. tostring(old) .. "'" end
        if not P.validName(new) then return false, "invalid profile name" end
        if s.profiles[new] and new ~= old then return false, "profile '" .. new .. "' already exists" end
        local snapshot = snapshotProfileState(s)
        s.renameProfile(old, new)
        local ok, err = saveProfileState(s, snapshot)
        if not ok then return false, err end
        return true
    end

    return pr
end

return P
