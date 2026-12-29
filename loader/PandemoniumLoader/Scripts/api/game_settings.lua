-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_settings: Mod.game.settings, readback and change events for the game's native user settings.
--
-- Reads BCS_UserSettingsSubsystem (sound volumes, language preference) and BCS_GameUserSettings
-- (Special Effects, Search FOV and Search movement speed). Values come from the live native
-- objects on every call; nothing is cached or replaced with a default when a read fails.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}
M.POLL_MS = 500

local CHANGE_ORDER = {
    "specialEffects", "fov", "moveSpeed",
    "volume.master", "volume.bgm", "volume.se", "volume.voice",
    "language.index", "language.needsSelect", "language.defaultCulture", "language.engineCulture",
}

local PATHS = {
    gameUserSettings = "/Script/Bacchus.Default__BCS_GameUserSettings",
    cultureLibrary = "/Script/Engine.Default__KismetInternationalizationLibrary",
}

local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function isDefault(o)
    local okN, n = pcall(function() return o:GetName() end)
    if okN and type(n) == "string" and n:match("^Default__") then return true end
    local okF, f = pcall(function() return o:GetFullName() end)
    return okF and type(f) == "string" and f:find("Default__", 1, true) ~= nil
end

local function findObject(path)
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) ~= "function" then return nil end
    local ok, o = pcall(sf, path)
    if ok and valid(o) then return o end
    return nil
end

local function findAll(className)
    local fao = rawget(_G, "FindAllOf")
    if type(fao) ~= "function" then return {} end
    local ok, list = pcall(fao, className)
    if ok and type(list) == "table" then return list end
    return {}
end

local function findLive(className)
    for _, o in ipairs(findAll(className)) do
        if valid(o) and not isDefault(o) then return o end
    end
    local ffo = rawget(_G, "FindFirstOf")
    if type(ffo) == "function" then
        local ok, o = pcall(ffo, className)
        if ok and valid(o) and not isDefault(o) then return o end
    end
    return nil
end

local function subsystem()
    return findLive("BCS_UserSettingsSubsystem")
end

local function gameUserSettings()
    local live = findLive("BCS_GameUserSettings")
    if live then return live end
    local cdo = findObject(PATHS.gameUserSettings)
    if valid(cdo) then
        local ok, actual = pcall(function() return cdo:GetBacchusUserSettings() end)
        if ok and valid(actual) then return actual end
        return cdo
    end
    for _, o in ipairs(findAll("BCS_GameUserSettings")) do
        if valid(o) then return o end
    end
    return nil
end

local function asNumber(v)
    if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return nil end
    return v
end

local function asInt(v, label)
    local n = asNumber(v)
    if n == nil or n ~= math.floor(n) then return nil, label .. " returned a non-integer value" end
    return math.floor(n)
end

local function callBool(obj, method, label)
    local ok, v = pcall(function() return obj[method](obj) end)
    if not ok then return nil, label .. ": " .. tostring(v) end
    if type(v) ~= "boolean" then return nil, label .. " returned " .. type(v) end
    return v
end

local function callInt(obj, method, label)
    local ok, v = pcall(function() return obj[method](obj) end)
    if not ok then return nil, label .. ": " .. tostring(v) end
    return asInt(v, label)
end

local function readVolumes(sub)
    local ok, volumes = pcall(function() return sub:GetSavedSoundVolumes() end)
    if not ok then return nil, "GetSavedSoundVolumes: " .. tostring(volumes) end
    if volumes == nil then return nil, "GetSavedSoundVolumes returned nil" end
    local function field(name, key)
        local okF, v = pcall(function() return volumes[name] end)
        if not okF then return nil, "GetSavedSoundVolumes." .. name .. ": " .. tostring(v) end
        local n, err = asInt(v, "GetSavedSoundVolumes." .. name)
        if n == nil then return nil, err end
        return n
    end
    local master, err = field("Master", "master"); if master == nil then return nil, err end
    local bgm; bgm, err = field("BGM", "bgm"); if bgm == nil then return nil, err end
    local se; se, err = field("SE", "se"); if se == nil then return nil, err end
    local voice; voice, err = field("Voice", "voice"); if voice == nil then return nil, err end
    return { master = master, bgm = bgm, se = se, voice = voice }
end

local function engineCulture()
    local lib = findObject(PATHS.cultureLibrary)
    if not lib then return nil end
    local ok, value = pcall(function() return lib:GetCurrentLanguage() end)
    if not ok or value == nil then return nil end
    if type(value) == "string" then return value end
    local okS, s = pcall(function() return value:ToString() end)
    if okS and type(s) == "string" then return s end
    return nil
end

local function readLanguage(sub)
    local index, err = callInt(sub, "GetCurrentLanguageIndex", "GetCurrentLanguageIndex")
    if index == nil then return nil, err end
    local okN, need = pcall(function() return sub:NeedsFirstLanguageSelect() end)
    if not okN then return nil, "NeedsFirstLanguageSelect: " .. tostring(need) end
    if type(need) ~= "boolean" then
        return nil, "NeedsFirstLanguageSelect returned " .. type(need)
    end
    local okD, def = pcall(function() return sub:GetDefaultCulture() end)
    if not okD then return nil, "GetDefaultCulture: " .. tostring(def) end
    local defaultCulture
    if type(def) == "string" then
        defaultCulture = def
    elseif def == nil then
        defaultCulture = nil
    else
        local okS, s = pcall(function() return def:ToString() end)
        if okS and type(s) == "string" then
            defaultCulture = s
        else
            return nil, "GetDefaultCulture returned " .. type(def)
        end
    end
    return {
        index = index,
        needsSelect = need,
        defaultCulture = defaultCulture,
        engineCulture = engineCulture(),
    }
end

local function snapshot()
    local sub = subsystem()
    if not sub then return nil, "BCS_UserSettingsSubsystem is not available" end
    local gs = gameUserSettings()
    if not gs then return nil, "BCS_GameUserSettings is not available" end
    local special, err = callBool(gs, "IsSpecialScreenEffectEnabled", "IsSpecialScreenEffectEnabled")
    if special == nil then return nil, err end
    local fov; fov, err = callInt(gs, "GetSearchFieldOfView", "GetSearchFieldOfView")
    if fov == nil then return nil, err end
    local move; move, err = callInt(gs, "GetSearchMoveSpeedPercent", "GetSearchMoveSpeedPercent")
    if move == nil then return nil, err end
    local volumes; volumes, err = readVolumes(sub)
    if volumes == nil then return nil, err end
    local language; language, err = readLanguage(sub)
    if language == nil then return nil, err end
    return {
        specialEffects = special,
        fov = fov,
        moveSpeed = move,
        volumes = volumes,
        language = language,
    }
end

local function flatten(snap)
    return {
        specialEffects = snap.specialEffects,
        fov = snap.fov,
        moveSpeed = snap.moveSpeed,
        ["volume.master"] = snap.volumes.master,
        ["volume.bgm"] = snap.volumes.bgm,
        ["volume.se"] = snap.volumes.se,
        ["volume.voice"] = snap.volumes.voice,
        ["language.index"] = snap.language.index,
        ["language.needsSelect"] = snap.language.needsSelect,
        ["language.defaultCulture"] = snap.language.defaultCulture,
        ["language.engineCulture"] = snap.language.engineCulture,
    }
end

local function diff(old, new)
    local a, b = flatten(old), flatten(new)
    local changes = {}
    for _, key in ipairs(CHANGE_ORDER) do
        if a[key] ~= b[key] then
            changes[#changes + 1] = { key = key, old = a[key], new = b[key] }
        end
    end
    return changes
end

M.snapshot = snapshot
M.diff = diff

-- forMod(m, api, Mod) -> Mod.game.settings
function M.forMod(m, api, Mod)
    local id = m.id
    local alive = ownership.aliveFn(m)
    local t = {}
    local listeners = {}
    local polling = false
    local lastSnap = nil
    local timerHandle = nil

    local function schedule(ms, fn)
        if not (Mod and type(Mod.timer) == "table" and type(Mod.timer.after) == "function") then
            return nil
        end
        local ok, handle = pcall(Mod.timer.after, ms, fn)
        if ok then return handle end
        return nil
    end

    local function cancelTimer()
        if timerHandle and type(timerHandle.cancel) == "function" then
            pcall(timerHandle.cancel, timerHandle)
        end
        timerHandle = nil
    end

    local function poll()
        timerHandle = nil
        if #listeners == 0 then polling = false; return end
        local snap, err = snapshot()
        if snap ~= nil then
            if lastSnap == nil then
                lastSnap = snap
            else
                local changes = diff(lastSnap, snap)
                if #changes > 0 then
                    lastSnap = snap
                    local copy = { table.unpack(listeners) }
                    for _, change in ipairs(changes) do
                        for _, item in ipairs(copy) do
                            if item.alive() then
                                local ok, handlerErr = pcall(item.fn, change.key, change.new, change.old)
                                if not ok then
                                    log.modWarn(id, "[settings] change handler failed: %s", tostring(handlerErr))
                                end
                            end
                        end
                    end
                end
            end
        elseif err and not t._warned then
            t._warned = true
            log.modWarn(id, "[settings] readback unavailable: %s", tostring(err))
        end
        if #listeners > 0 then
            timerHandle = schedule(M.POLL_MS, poll)
            if timerHandle == nil then
                polling = false
                log.modWarn(id, "[settings] change polling stopped: timer is unavailable")
            end
        else
            polling = false
        end
    end

    local function startPolling()
        if polling then return true end
        polling = true
        local snap = snapshot()
        if snap ~= nil then lastSnap = snap else lastSnap = nil end
        timerHandle = schedule(M.POLL_MS, poll)
        if timerHandle == nil then
            polling = false
            return false
        end
        return true
    end

    -- get() -> snapshot table, or nil, err when a native read fails.
    function t.get()
        return snapshot()
    end

    function t.specialEffects()
        local gs = gameUserSettings()
        if not gs then return nil, "BCS_GameUserSettings is not available" end
        return callBool(gs, "IsSpecialScreenEffectEnabled", "IsSpecialScreenEffectEnabled")
    end

    function t.fov()
        local gs = gameUserSettings()
        if not gs then return nil, "BCS_GameUserSettings is not available" end
        return callInt(gs, "GetSearchFieldOfView", "GetSearchFieldOfView")
    end

    function t.moveSpeed()
        local gs = gameUserSettings()
        if not gs then return nil, "BCS_GameUserSettings is not available" end
        return callInt(gs, "GetSearchMoveSpeedPercent", "GetSearchMoveSpeedPercent")
    end

    function t.audio()
        local sub = subsystem()
        if not sub then return nil, "BCS_UserSettingsSubsystem is not available" end
        return readVolumes(sub)
    end

    function t.language()
        local sub = subsystem()
        if not sub then return nil, "BCS_UserSettingsSubsystem is not available" end
        return readLanguage(sub)
    end

    -- onChange(fn(key, newValue, oldValue)) -> unsubscribe. Polls every 500 ms while subscribed.
    function t.onChange(fn)
        if not alive() then return nil, "mod is disabled" end
        if type(fn) ~= "function" then return nil, "Mod.game.settings.onChange: callback must be a function" end
        local entry = { fn = fn, alive = alive }
        listeners[#listeners + 1] = entry
        if not startPolling() then
            for i = #listeners, 1, -1 do
                if listeners[i] == entry then table.remove(listeners, i); break end
            end
            return nil, "settings change timer is unavailable"
        end
        local active = true
        local function off()
            if not active then return true end
            active = false
            for i = #listeners, 1, -1 do
                if listeners[i] == entry then table.remove(listeners, i); break end
            end
            if #listeners == 0 then
                polling = false
                cancelTimer()
            end
            return true
        end
        local cleanup = ownership.defer(m, "settings change handler", off)
        entry.cleanup = cleanup
        return off
    end

    return t
end

return M
