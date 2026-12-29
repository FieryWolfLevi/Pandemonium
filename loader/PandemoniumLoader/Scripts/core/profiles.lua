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

    -- Pending whole-state saves from earlier apply calls stay here until a later successful
    -- whole-state save promotes them. H50 intentionally keeps its own in-memory flags and cleanup
    -- failures; these records only describe observed save state and never roll anything back.
    local pendingMods = {} -- id -> { action, error, saveError, restartRequired, sticky, epoch }
    local pendingState = nil -- { error, epoch } final profile/state save failure
    -- Counts successful whole-state saves observed on this state object, including external H50/H53
    -- retries. Any such save commits a pending flag even if an unrelated failed save later leaves
    -- state.dirty=true again.
    local saveSeq = 0
    local trackedState = nil
    local function trackStateSave(state)
        if not state or trackedState == state then return end
        local original = state.save
        if type(original) ~= "function" then return end
        trackedState = state
        state.save = function(...)
            local results = table.pack(original(...))
            if results[1] then saveSeq = saveSeq + 1 end
            return table.unpack(results, 1, results.n)
        end
    end

    -- apply(name, opts?) -> result { ok, plan, enabled = {ids}, disabled = {ids}, failed = { {id, error} },
    --   restartRequired, dryRun, changes, pending, profile, pendingBefore, savedPending }
    -- opts.dryRun = true only returns the plan; opts.strict also disables unlisted enabled mods.
    function pr.apply(name, opts)
        opts = opts or {}
        local plan, err = pr.diff(name, opts)
        if not plan then return nil, err end
        local s = st()
        local dryRun = opts.dryRun == true
        local entryDirty = s and s.dirty == true or false
        local previousActive = s and s.activeProfile or nil
        local result = { ok = true, plan = plan, enabled = {}, disabled = {}, failed = {}, restartRequired = false,
            dryRun = dryRun }
        result.changes = {}
        result.pending = {}
        result.pendingBefore = entryDirty
        result.savedPending = false
        result.profile = { name = name, previous = previousActive, changed = previousActive ~= name, saved = false }
        if dryRun then return result end
        trackStateSave(s)

        local changes, changeOrder = {}, {}
        local failed, failedOrder = {}, {}
        local anySaveOk = false

        local function setChange(rec)
            if not changes[rec.id] then changeOrder[#changeOrder + 1] = rec.id end
            changes[rec.id] = rec
        end
        local function addFailed(id, message)
            if not failed[id] then failedOrder[#failedOrder + 1] = id end
            failed[id] = { id = id, error = tostring(message) }
        end
        local function removeFailed(id) failed[id] = nil end
        local function readInfo(id)
            for _, info in ipairs(host.list() or {}) do
                if info.id == id then return info end
            end
            return nil
        end
        -- Actual ModInfo is the source of truth for broken errors and restart requirements.
        local function inspectInfo(info)
            if not info then return "mod is not installed", true, false end
            if info.state == "error" or info.state == "pending_restart" or info.error ~= nil then
                local message = info.error ~= nil and tostring(info.error)
                    or ("mod is in state " .. tostring(info.state))
                return message, true, info.state == "pending_restart"
            end
            return nil, false, false
        end
        local function setPending(id, action, message, restart, sticky, saveError)
            pendingMods[id] = { action = action, error = message, saveError = saveError or message,
                restartRequired = restart == true, sticky = sticky == true, epoch = saveSeq }
        end
        local function refreshPendingRecord(rec, info)
            local message, broken, restart = inspectInfo(info)
            rec.restartRequired = restart == true
            if broken then
                rec.sticky = true
                rec.error = message
            else
                rec.sticky = false
                rec.error = rec.saveError or rec.error
            end
            return rec.error, rec.sticky, rec.restartRequired
        end

        local prof = s and s.profiles[name]

        -- A successful whole-state save observed after a record was marked pending (H50 same-value
        -- retry, H53 rename/delete, or another save) commits that pending flag/profile even if a
        -- later unrelated failed save leaves state.dirty=true again. Clear those stale records
        -- instead of resurrecting them; broken mods stay surfaced through unchanged inspection.
        do
            local stale = {}
            for _, id in ipairs(sortedKeys(pendingMods)) do
                local rec = pendingMods[id]
                local epoch = rec.epoch or saveSeq
                if saveSeq > epoch or not entryDirty then
                    stale[#stale + 1] = { id = id, rec = rec }
                    pendingMods[id] = nil
                end
            end
            if pendingState ~= nil then
                local epoch = pendingState.epoch or saveSeq
                if saveSeq > epoch or not entryDirty then pendingState = nil end
            end
            for _, item in ipairs(stale) do
                local message, broken, restart = inspectInfo(readInfo(item.id))
                if broken and not (prof and prof.mods[item.id] ~= nil) then
                    setChange({ id = item.id, action = item.rec.action, status = "failed", saved = true,
                        pending = false, rejected = false, error = message, restartRequired = restart })
                    addFailed(item.id, message)
                end
            end
        end

        -- A successful whole-state save persists all earlier pending mod flags and the profile
        -- selection. Save-only failures become saved; cleanup/load failures stay failed with
        -- saved=true and their pending-restart evidence. Re-inspect carried ids as a backstop so
        -- errors or pending_restart observed after the original failure are never cleared.
        local function promotePending()
            anySaveOk = true
            for id, rec in pairs(pendingMods) do
                pendingMods[id] = nil
                refreshPendingRecord(rec, readInfo(id))
                local change = changes[id] or { id = id, action = rec.action }
                change.saved = true
                change.pending = false
                change.rejected = false
                change.restartRequired = rec.restartRequired == true
                if rec.sticky then
                    change.status = "failed"
                    change.error = rec.error
                    addFailed(id, rec.error)
                else
                    change.status = "saved"
                    change.error = nil
                    removeFailed(id)
                end
                setChange(change)
            end
            if pendingState ~= nil then
                pendingState = nil
                removeFailed("(state)")
            end
        end

        -- Carry unresolved pending records into this result so an empty-diff retry still reports
        -- what was pending on entry (ordered by id for deterministic changes/enabled output).
        for _, id in ipairs(sortedKeys(pendingMods)) do
            local rec = pendingMods[id]
            setChange({ id = id, action = rec.action, status = "pending", saved = false, pending = true,
                rejected = false, error = rec.error, restartRequired = rec.restartRequired == true })
            addFailed(id, rec.error)
        end
        if pendingState ~= nil then addFailed("(state)", pendingState.error) end

        local processed = {}
        local function applyOne(id, value)
            local action = value and "enable" or "disable"
            processed[id] = true
            pendingMods[id] = nil
            removeFailed(id)
            local callOk, res, e = pcall(host.setEnabled, id, value)
            if not callOk then res, e = nil, tostring(res) end
            local info = readInfo(id)
            local restart = type(res) == "table" and res.restartRequired == true
            if info and info.state == "pending_restart" then restart = true end
            if info == nil then
                local message = e and tostring(e) or "mod is not installed"
                setChange({ id = id, action = action, status = "rejected", saved = false, pending = false,
                    rejected = true, error = message, restartRequired = restart })
                addFailed(id, message)
                return
            end
            local changed = info.enabled == value
            if not changed then
                -- A planned change that did not reach the requested flag is rejected, never pending.
                local message = e and tostring(e) or (info.error and tostring(info.error))
                    or "mod did not reach requested state"
                setChange({ id = id, action = action, status = "rejected", saved = false, pending = false,
                    rejected = true, error = message, restartRequired = restart })
                addFailed(id, message)
                return
            end
            local infoErr = info.error ~= nil and tostring(info.error) or nil
            local infoState = info.state
            local stateDirty = s and s.dirty == true or false
            -- R.setEnabled saves the whole state on every changed toggle; no returned error means
            -- that save succeeded even if callbacks dirty the state again afterwards.
            local wholeSaved = not (e ~= nil and stateDirty)
            if e == nil and infoErr == nil and infoState ~= "error" then
                setChange({ id = id, action = action, status = "saved", saved = true, pending = false,
                    rejected = false, error = nil, restartRequired = restart })
                if wholeSaved then promotePending() end
                return
            end
            if e ~= nil and stateDirty then
                -- The flag changed in memory but the whole-state save failed; retain it for retry.
                local message = infoErr or tostring(e)
                local sticky = infoErr ~= nil or infoState == "error"
                setChange({ id = id, action = action, status = "pending", saved = false, pending = true,
                    rejected = false, error = message, restartRequired = restart })
                setPending(id, action, message, restart, sticky, tostring(e))
                addFailed(id, message)
                return
            end
            -- The flag reached the requested state and is durable, but cleanup/load failed.
            local message = (e ~= nil and tostring(e)) or infoErr
                or ("mod is in state " .. tostring(infoState))
            setChange({ id = id, action = action, status = "failed", saved = true, pending = false,
                rejected = false, error = message, restartRequired = restart })
            addFailed(id, message)
            if wholeSaved then promotePending() end
        end

        -- Disable first so a profile can swap two mods that conflict with each other.
        for _, id in ipairs(plan.disable) do applyOne(id, false) end
        for _, id in ipairs(plan.enable) do applyOne(id, true) end

        for _, id in ipairs(plan.missing or {}) do
            processed[id] = true
            pendingMods[id] = nil
            removeFailed(id)
            setChange({ id = id, action = "missing", status = "missing", saved = false, pending = false,
                rejected = false, error = nil, restartRequired = false })
        end

        -- Re-inspect carried pending entries before any final save/failure so newly observed errors,
        -- pending_restart and restartRequired are reflected in pending/failed/changes truthfully.
        local installed = {}
        for _, info in ipairs(host.list() or {}) do installed[info.id] = info end
        for _, id in ipairs(sortedKeys(pendingMods)) do
            local rec = pendingMods[id]
            local message, sticky, restart = refreshPendingRecord(rec, installed[id])
            local change = changes[id]
            if change then
                change.status = "pending"
                change.saved = false
                change.pending = true
                change.rejected = false
                change.error = message
                change.restartRequired = restart
                addFailed(id, message or rec.error)
            end
            rec.sticky, rec.restartRequired = sticky, restart
        end

        -- Unchanged profile entries are inspected from actual ModInfo: a pre-existing error or
        -- pending-restart state makes apply/retry non-ok (already-broken profiles are not hidden).
        if prof then
            for _, id in ipairs(sortedKeys(prof.mods)) do
                if not processed[id] and not changes[id] and installed[id] then
                    local message, broken, restart = inspectInfo(installed[id])
                    if broken then
                        setChange({ id = id, action = "unchanged", status = "failed", saved = true, pending = false,
                            rejected = false, error = message, restartRequired = restart })
                        addFailed(id, message)
                    else
                        setChange({ id = id, action = "unchanged", status = "unchanged", saved = false,
                            pending = false, rejected = false, error = nil, restartRequired = false })
                    end
                end
            end
        end

        if s and s.setActiveProfile then s.setActiveProfile(name) end
        result.profile.previous = previousActive
        result.profile.changed = previousActive ~= name
        local saveCallOk, saveOk, saveErr = pcall(s.save)
        local finalSaved, finalMessage
        if not saveCallOk then
            finalSaved, finalMessage = false, tostring(saveOk)
        elseif not saveOk then
            finalSaved, finalMessage = false, tostring(saveErr or "state write failed")
        else
            finalSaved = true
        end
        if finalSaved then
            result.profile.saved = true
            promotePending()
        else
            result.profile.saved = false
            pendingState = { error = finalMessage or "state write failed", epoch = saveSeq }
            addFailed("(state)", pendingState.error)
        end

        for _, id in ipairs(changeOrder) do
            local rec = changes[id]
            if rec then
                result.changes[#result.changes + 1] = rec
                if rec.restartRequired then result.restartRequired = true end
                if rec.status == "saved" then
                    if rec.action == "enable" then result.enabled[#result.enabled + 1] = id
                    elseif rec.action == "disable" then result.disabled[#result.disabled + 1] = id end
                end
                if rec.pending then
                    result.pending[#result.pending + 1] = { id = id, action = rec.action, error = rec.error,
                        restartRequired = rec.restartRequired == true }
                end
            end
        end
        if pendingState ~= nil then
            result.pending[#result.pending + 1] = { id = "(state)", action = "state", error = pendingState.error,
                restartRequired = false }
            if not failed["(state)"] then addFailed("(state)", pendingState.error) end
        end
        for _, id in ipairs(failedOrder) do
            local item = failed[id]
            if item then result.failed[#result.failed + 1] = item end
        end
        result.savedPending = entryDirty and anySaveOk
        result.ok = result.profile.saved == true and #result.failed == 0 and #result.pending == 0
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
