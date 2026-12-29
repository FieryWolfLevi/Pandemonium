-- core.state: persisted enabled flags + load order (config/state.json).
local json = require("core.json")

local state = {}

-- Copies a JSON-decoded config value without changing primitive types, so an
-- invalid localBridge setting (for example a string port) stays invalid when
-- state.json is saved again instead of becoming a default-enabled bridge.
local function copyConfigValue(value, depth)
    if depth > 6 then return nil end
    local kind = type(value)
    if kind == "boolean" or kind == "number" or kind == "string" then return value end
    if kind ~= "table" or getmetatable(value) ~= nil then return nil end
    local copy = {}
    for k, v in pairs(value) do
        local key = nil
        if type(k) == "string" then key = k
        elseif type(k) == "number" and k == k and k ~= math.huge and k ~= -math.huge then key = k end
        if key ~= nil then
            local item = copyConfigValue(v, depth + 1)
            if item ~= nil then copy[key] = item end
        end
    end
    return copy
end

-- Loads (or creates in memory) the state stored at `path`. Returns a state object.
function state.load(fs, path, log)
    local s = {
        enabled = {}, nativeEnabled = {}, order = {}, dirty = false, game = {}, debug = false,
        saveBackup = {}, features = {}, profiles = {}, activeProfile = nil,
        localBridge = nil,
    }
    local text = fs.read(path)
    if text then
        local data, err = json.decode(text)
        if type(data) == "table" and getmetatable(data) == nil then
            if type(data.enabled) == "table" then
                for k, v in pairs(data.enabled) do
                    if type(k) == "string" and type(v) == "boolean" then s.enabled[k] = v end
                end
            end
            if type(data.nativeEnabled) == "table" then
                for k, v in pairs(data.nativeEnabled) do
                    if type(k) == "string" and type(v) == "boolean" then s.nativeEnabled[k] = v end
                end
            end
            if type(data.game) == "table" then
                if type(data.game.version) == "string" then s.game.version = data.game.version end
                if type(data.game.buildId) == "string" then s.game.buildId = data.game.buildId end
            end
            if data.debug == true then s.debug = true end
            if type(data.localBridge) == "table" and getmetatable(data.localBridge) == nil then
                local bridge = copyConfigValue(data.localBridge, 0)
                if type(bridge) == "table" then s.localBridge = bridge end
            end
            if type(data.profiles) == "table" and getmetatable(data.profiles) == nil then
                for name, p in pairs(data.profiles) do
                    if type(name) == "string" and type(p) == "table" and type(p.mods) == "table" then
                        local mods = {}
                        for id, v in pairs(p.mods) do
                            if type(id) == "string" and type(v) == "boolean" then mods[id] = v end
                        end
                        s.profiles[name] = { mods = mods, created = type(p.created) == "number" and p.created or nil }
                    end
                end
            end
            if type(data.activeProfile) == "string" and s.profiles[data.activeProfile] then
                s.activeProfile = data.activeProfile
            end
            if type(data.features) == "table" and getmetatable(data.features) == nil then
                for k, v in pairs(data.features) do
                    if type(k) == "string" and type(v) == "boolean" then s.features[k] = v end
                end
            end
            if type(data.saveBackup) == "table" and getmetatable(data.saveBackup) == nil then
                for id, v in pairs(data.saveBackup) do
                    if type(id) == "string" and type(v) == "table" and type(v.dir) == "string" then
                        s.saveBackup[id] = {
                            dir = v.dir,
                            time = type(v.time) == "number" and v.time or nil,
                        }
                    end
                end
            end
            if type(data.order) == "table" then
                local seen = {}
                for _, id in ipairs(data.order) do
                    if type(id) == "string" and not seen[id] then seen[id] = true; s.order[#s.order + 1] = id end
                end
            end
        elseif log then
            log.warn("state.json is unreadable (%s); starting fresh", tostring(err or "not an object"))
        end
    end

    function s.isEnabled(id)
        local v = s.enabled[id]
        if v == nil then return true end -- new mods default to enabled
        return v
    end
    function s.setEnabled(id, v)
        if s.enabled[id] ~= v then s.enabled[id] = v; s.dirty = true end
    end
    -- Explicit per-mod native entries default to disabled.  This is separate
    -- from the ordinary Lua/pak enabled flag.
    function s.isNativeEnabled(id)
        return s.nativeEnabled[id] == true
    end
    function s.setNativeEnabled(id, v)
        v = v == true
        if s.nativeEnabled[id] ~= v then s.nativeEnabled[id] = v; s.dirty = true end
    end
    -- Built-in features (e.g. "title_menu") can be switched off, by hand or after repeated crashes.
    function s.featureEnabled(name)
        local v = s.features[name]
        if v == nil then return true end
        return v
    end
    function s.setOrder(list)
        s.order = list
        s.dirty = true
    end
    -- Remembers the last seen game version / Steam build id (known before the title screen appears next run).
    function s.setGame(version, buildId)
        if version and s.game.version ~= version then s.game.version = version; s.dirty = true end
        if buildId and s.game.buildId ~= buildId then s.game.buildId = buildId; s.dirty = true end
    end
    -- Remembers that this mod's first save backup was taken (so it is not repeated every launch).
    function s.markSaveBackup(id, dir, time)
        if type(id) ~= "string" then return false end
        s.saveBackup[id] = { dir = tostring(dir or ""), time = tonumber(time) }
        s.dirty = true
        return true
    end
    function s.hasSaveBackup(id) return s.saveBackup[id] ~= nil end
    -- Mod profiles (see core.profiles): name -> { mods = { id = enabled }, created = epoch seconds }.
    function s.setProfile(name, mods, created)
        s.profiles[name] = { mods = mods, created = created }
        s.dirty = true
    end
    function s.deleteProfile(name)
        s.profiles[name] = nil
        if s.activeProfile == name then s.activeProfile = nil end
        s.dirty = true
    end
    function s.renameProfile(old, new)
        if old == new then return end
        s.profiles[new], s.profiles[old] = s.profiles[old], nil
        if s.activeProfile == old then s.activeProfile = new end
        s.dirty = true
    end
    function s.setActiveProfile(name)
        if s.activeProfile ~= name then s.activeProfile = name; s.dirty = true end
    end
    function s.save()
        local data = { enabled = s.enabled, order = json.array({ table.unpack(s.order) }) }
        if next(s.nativeEnabled) then data.nativeEnabled = s.nativeEnabled end
        if next(s.game) then data.game = s.game end
        if s.debug then data.debug = true end
        if next(s.saveBackup) then data.saveBackup = s.saveBackup end
        if next(s.features) then data.features = s.features end
        if type(s.localBridge) == "table" then data.localBridge = s.localBridge end
        if next(s.profiles) then
            local profiles = {}
            for name, p in pairs(s.profiles) do profiles[name] = { mods = p.mods, created = p.created } end
            data.profiles = profiles
            data.activeProfile = s.activeProfile
        end
        local encOk, text, jerr = pcall(json.encode, data)
        if not encOk then return false, "state encode failed: " .. tostring(text) end
        if not text then return false, "state encode failed: " .. tostring(jerr) end
        local callOk, ok, err = pcall(fs.write, path, text .. "\n")
        if not callOk then return false, tostring(ok) end
        if ok then
            s.dirty = false
            return true
        end
        if err == nil then err = "state write failed" end
        return false, tostring(err)
    end
    return s
end

return state
