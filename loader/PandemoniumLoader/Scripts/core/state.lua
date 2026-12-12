-- core.state: persisted enabled flags + load order (config/state.json).
local json = require("core.json")

local state = {}

-- Loads (or creates in memory) the state stored at `path`. Returns a state object.
function state.load(fs, path, log)
    local s = {
        enabled = {}, order = {}, dirty = false, game = {}, debug = false,
        saveBackup = {}, features = {},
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
            if type(data.game) == "table" then
                if type(data.game.version) == "string" then s.game.version = data.game.version end
                if type(data.game.buildId) == "string" then s.game.buildId = data.game.buildId end
            end
            if data.debug == true then s.debug = true end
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
    function s.save()
        local data = { enabled = s.enabled, order = json.array({ table.unpack(s.order) }) }
        if next(s.game) then data.game = s.game end
        if s.debug then data.debug = true end
        if next(s.saveBackup) then data.saveBackup = s.saveBackup end
        if next(s.features) then data.features = s.features end
        local text = json.encode(data)
        local ok, err = fs.write(path, text .. "\n")
        if ok then s.dirty = false end
        return ok, err
    end
    return s
end

return state
