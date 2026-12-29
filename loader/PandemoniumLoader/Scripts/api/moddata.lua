-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.moddata: Mod.data, a per-mod persistent key/value store (Mods/<id>/data.json), debounced saves.
-- Separate from config.json (which holds the player's settings). Values must be JSON-encodable.
local json = require("core.json")
local log = require("core.log")

local D = {}
D.DEBOUNCE_MS = 1000

-- opts: fs, path, id, schedule(ms, fn) (default: ExecuteWithDelay, else immediate flush),
-- alive()/inactiveReason() (optional caller-activation liveness captured by modenv).
function D.new(opts)
    local fs, path, id = opts.fs, opts.path, opts.id
    local values, loaded, dirty, scheduled = {}, false, false, false
    local retired, timerToken = false, 0
    local d = {}

    local function inactive()
        if retired then return true end
        if type(opts.alive) == "function" then
            local ok, live = pcall(opts.alive)
            return not ok or live ~= true
        end
        return false
    end

    local function inactiveReason()
        if type(opts.inactiveReason) == "function" then
            local ok, why = pcall(opts.inactiveReason)
            if ok and type(why) == "string" and why ~= "" then return why end
        end
        return "Mod.data is closed"
    end

    local function load()
        if loaded then return end
        loaded = true
        local text = fs.read(path)
        if not text then return end
        local data, err = json.decode(text)
        if type(data) == "table" and getmetatable(data) == nil then values = data
        else log.modError(id, "data.json ignored: %s", tostring(err or "not an object")) end
    end

    local function flushPending()
        if not dirty then return true end
        local encOk, text, err = pcall(json.encode, values)
        if not encOk then
            log.modError(id, "Mod.data: cannot encode: %s", tostring(text))
            return false, "encode failed: " .. tostring(text)
        end
        if type(text) ~= "string" then
            local detail = err ~= nil and tostring(err) or "result is not a string"
            log.modError(id, "Mod.data: cannot encode: %s", detail)
            return false, "encode failed: " .. detail
        end
        if type(fs.write) ~= "function" then
            log.modError(id, "Mod.data: could not write data.json: filesystem write unavailable")
            return false, "write failed: filesystem write unavailable"
        end
        local callOk, ok, werr = pcall(fs.write, path, text .. "\n")
        if not callOk then
            log.modError(id, "Mod.data: could not write data.json: %s", tostring(ok))
            return false, "write failed: " .. tostring(ok)
        end
        if not ok then
            local detail = werr ~= nil and tostring(werr) or "write failed"
            log.modError(id, "Mod.data: could not write data.json: %s", detail)
            return false, detail
        end
        dirty = false
        return true
    end

    function d.flush()
        if not dirty then return true end
        if inactive() then return false, inactiveReason() end
        return flushPending()
    end

    local function touch()
        dirty = true
        if scheduled then return true end
        local schedule = opts.schedule or rawget(_G, "ExecuteWithDelay")
        if type(schedule) ~= "function" then return d.flush() end
        scheduled = true
        timerToken = timerToken + 1
        local token = timerToken
        schedule(D.DEBOUNCE_MS, function()
            if token ~= timerToken or retired then return end
            scheduled = false
            d.flush()
        end)
        return true
    end

    function d.get(key, default)
        load()
        local v = values[key]
        if v == nil then return default end
        return v
    end

    function d.set(key, value)
        if inactive() then return false, inactiveReason() end
        if type(key) ~= "string" or key == "" then error("Mod.data.set: key must be a non-empty string", 2) end
        load()
        if value ~= nil then
            local encOk, ok, err = pcall(json.encode, value)
            if not encOk then return false, "value is not JSON-encodable: " .. tostring(ok) end
            if not ok then return false, "value is not JSON-encodable: " .. tostring(err) end
        end
        if values[key] == value and not dirty then return true end
        values[key] = value
        return touch()
    end

    function d.delete(key) return d.set(key, nil) end
    function d.all() load(); local o = {}; for k, v in pairs(values) do o[k] = v end; return o end
    function d.clear()
        if inactive() then return false, inactiveReason() end
        load(); values = {}; return touch()
    end

    local function retire()
        timerToken = timerToken + 1
        scheduled = false
        -- Retire immediately so a failed pending flush stays stale for external
        -- mutations while the retained cleanup closure can still retry flushPending.
        retired = true
        local ok, err = true, nil
        if dirty then ok, err = flushPending() end
        if not ok then return false, err end
        return true
    end
    return d, retire
end

return D
