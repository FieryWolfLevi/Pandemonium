-- api.debug: reflection dump and object inspector for mod authors.
-- Public PandemoniumAPI - semver + deprecation policy apply.
--
-- Everything here is a debug tool.  Dumps read live engine memory on the game
-- thread, so call them from a timer / key bind / hook (never from a per-frame
-- loop) and keep the filter as narrow as possible.
local loaderPaths = require("core.paths")
local eventLogger = require("core.event_logger")
local scenario = require("core.scenario")
local ownership = require("core.ownership")

local D = {}

local DEFAULT_DEPTH = 2
local MAX_DEPTH = 8

-- Directory used by Mod.debug.dump(): the loader-owned dump folder published
-- by the native host as PNDM.paths.dump.
function D.dumpDir(_m)
    return loaderPaths.get("dump") or ""
end

-- Clamp an optional inspect depth to 0..8 (default 2).
function D.depth(value)
    local depth = tonumber(value)
    if not depth or depth ~= depth then return DEFAULT_DEPTH end
    depth = math.floor(depth)
    if depth < 0 then return 0 end
    if depth > MAX_DEPTH then return MAX_DEPTH end
    return depth
end

local function warn(Mod, message)
    if Mod and Mod.log and type(Mod.log.warn) == "function" then
        Mod.log.warn("%s", message)
    end
end

function D.forMod(m, _api, Mod)
    local debug = {}
    local id = type(m) == "table" and tostring(m.id) or "?"

    -- Writes one readable JSON per package plus dump/reflection.usmap.
    -- filter is an optional package prefix: "/Script/Bacchus" or "/Game/Bacchus".
    -- Returns the native summary table or nil, err.
    function debug.dump(filter)
        if filter ~= nil and type(filter) ~= "string" then
            return nil, "filter must be a package prefix string"
        end
        local native = rawget(_G, "DumpReflection")
        if type(native) ~= "function" then
            warn(Mod, "Mod.debug.dump: reflection dump is not available in this runtime")
            return nil, "reflection dump is not available"
        end
        local outDir = D.dumpDir(m)
        local ok, result, err = pcall(native, outDir, filter)
        if not ok then
            warn(Mod, "Mod.debug.dump failed: " .. tostring(result))
            return nil, tostring(result)
        end
        if type(result) ~= "table" then
            local message = tostring(err or "reflection dump failed")
            warn(Mod, "Mod.debug.dump failed: " .. message)
            return nil, message
        end
        return result
    end

    -- Readable multiline property list, bounded by depth (default 2, max 8).
    function debug.inspect(obj, depth)
        if obj == nil then return nil, "expected a UObject" end
        local native = rawget(_G, "InspectObject")
        if type(native) ~= "function" then
            warn(Mod, "Mod.debug.inspect: object inspection is not available in this runtime")
            return nil, "object inspection is not available"
        end
        local ok, text, err = pcall(native, obj, D.depth(depth))
        if not ok then
            warn(Mod, "Mod.debug.inspect failed: " .. tostring(text))
            return nil, tostring(text)
        end
        if type(text) ~= "string" then return nil, tostring(err or "inspection failed") end
        return text
    end

    -- Returns the class name and (as a second value) the class object.
    function debug.classOf(obj)
        if obj == nil then return nil, "expected a UObject" end
        local ok, class = pcall(function() return obj:GetClass() end)
        if not ok or class == nil then return nil, "object has no class" end
        local name
        local okName, value = pcall(function() return class:GetName() end)
        if okName and type(value) == "string" then name = value end
        return name, class
    end

    -- Array of UFunction names on the object's class and its super chain.
    function debug.functions(obj)
        if obj == nil then return {}, "expected a UObject" end
        local native = rawget(_G, "GetObjectFunctions")
        if type(native) ~= "function" then
            warn(Mod, "Mod.debug.functions: function listing is not available in this runtime")
            return {}, "function listing is not available"
        end
        local ok, list = pcall(native, obj)
        if not ok or type(list) ~= "table" then
            return {}, tostring(list or "function listing failed")
        end
        return list
    end

    debug.eventLog = {
        enable = eventLogger.enable,
        disable = eventLogger.disable,
        isEnabled = eventLogger.isEnabled,
        entries = eventLogger.entries,
        clear = eventLogger.clear,
        record = eventLogger.record,
        stats = eventLogger.stats,
        onEvent = function(fn)
            local off = eventLogger.onEvent(fn)
            return ownership.subscription(m, "eventLog listener", off)
        end,
    }

    debug.scenario = {
        begin = scenario.begin,
        finish = scenario.finish,
        status = scenario.status,
        defer = scenario.defer,
        reload = function() return scenario.reload() end,
        resetState = scenario.resetState,
        run = scenario.run,
    }

    debug.modId = id
    return debug
end

return D
