-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.moddata: Mod.data, a per-mod persistent key/value store (Mods/<id>/data.json), debounced saves.
-- Separate from config.json (which holds the player's settings). Values must be JSON-encodable.
local json = require("core.json")
local log = require("core.log")

local D = {}
D.DEBOUNCE_MS = 1000

-- opts: fs, path, id, schedule(ms, fn) (default: ExecuteWithDelay, else immediate flush)
function D.new(opts)
    local fs, path, id = opts.fs, opts.path, opts.id
    local values, loaded, dirty, scheduled = {}, false, false, false
    local d = {}

    local function load()
        if loaded then return end
        loaded = true
        local text = fs.read(path)
        if not text then return end
        local data, err = json.decode(text)
        if type(data) == "table" and getmetatable(data) == nil then values = data
        else log.modError(id, "data.json ignored: %s", tostring(err or "not an object")) end
    end

    function d.flush()
        if not dirty then return true end
        local text, err = json.encode(values)
        if not text then log.modError(id, "Mod.data: cannot encode: %s", tostring(err)); return false, err end
        local ok, werr = fs.write(path, text .. "\n")
        if not ok then log.modError(id, "Mod.data: could not write data.json: %s", tostring(werr)); return false, werr end
        dirty = false
        return true
    end

    local function touch()
        dirty = true
        if scheduled then return end
        local schedule = opts.schedule or rawget(_G, "ExecuteWithDelay")
        if type(schedule) ~= "function" then d.flush(); return end
        scheduled = true
        schedule(D.DEBOUNCE_MS, function()
            scheduled = false
            d.flush()
        end)
    end

    function d.get(key, default)
        load()
        local v = values[key]
        if v == nil then return default end
        return v
    end

    function d.set(key, value)
        if type(key) ~= "string" or key == "" then error("Mod.data.set: key must be a non-empty string", 2) end
        load()
        if value ~= nil then
            local ok, err = json.encode(value)
            if not ok then return false, "value is not JSON-encodable: " .. tostring(err) end
        end
        if values[key] == value then return true end
        values[key] = value
        touch()
        return true
    end

    function d.delete(key) return d.set(key, nil) end
    function d.all() load(); local o = {}; for k, v in pairs(values) do o[k] = v end; return o end
    function d.clear() load(); values = {}; touch() end
    return d
end

return D
