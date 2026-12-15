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

    -- Profiling dashboard: per-mod timing of hooks, timers, key handlers and object listeners (core.profiler).
    -- Timing is off by default; enable it while investigating, then read `dashboard()` or `snapshot()`.
    local profiler = require("core.profiler").shared
    local panel
    debug.profiler = {
        enable = profiler.enable,
        disable = profiler.disable,
        isEnabled = profiler.isEnabled,
        reset = profiler.reset,
        snapshot = profiler.snapshot,
        dashboard = profiler.dashboard,
        -- Records a custom measurement for this mod: measure("label", fn, ...) returns fn's results.
        measure = function(label, fn, ...)
            if type(fn) ~= "function" then error("Mod.debug.profiler.measure: expected a function", 2) end
            return profiler.measure(id, "other", tostring(label), fn, ...)
        end,
        -- Writes profile.txt (dashboard) and profile.json (snapshot) to the loader dump folder. Returns the paths.
        write = function(name)
            local dir = D.dumpDir(m)
            if dir == "" then return nil, "dump folder is not available" end
            local fsMod = require("core.fs")
            local json = require("core.json")
            local cleanDir = dir:gsub("[/\\]+$", "")
            if type(fsMod.mkdirs) == "function" then pcall(fsMod.mkdirs, cleanDir) end
            local base = cleanDir .. "/" .. tostring(name or "profile")
            local okT, errT = fsMod.write(base .. ".txt", profiler.dashboard({ top = 20 }) .. "\n")
            if not okT then return nil, tostring(errT) end
            local text, errJ = json.encode(profiler.snapshot())
            if not text then return nil, tostring(errJ) end
            local okJ, errW = fsMod.write(base .. ".json", text .. "\n")
            if not okJ then return nil, tostring(errW) end
            return { text = base .. ".txt", json = base .. ".json" }
        end,
        -- On-screen dashboard (a Mod.ui.panel). Returns the panel or nil, err. hide() removes it.
        show = function(opts)
            if not (Mod and Mod.ui and type(Mod.ui.panel) == "function") then return nil, "Mod.ui.panel is unavailable" end
            if panel then pcall(function() panel:destroy() end); panel = nil end
            opts = opts or {}
            local okP, p = pcall(Mod.ui.panel, { title = "Pandemonium profiler", x = opts.x or 40, y = opts.y or 40,
                width = opts.width or 640, height = opts.height or 420 })
            if not okP or not p then return nil, tostring(p) end
            panel = p
            profiler.enable()
            for line in (profiler.dashboard({ top = opts.top or 3 }) .. "\n"):gmatch("([^\n]*)\n") do
                pcall(function() p:text(line) end)
            end
            pcall(function() p:button("Refresh", function() debug.profiler.show(opts) end) end)
            pcall(function() p:button("Close", function() debug.profiler.hide() end) end)
            return p
        end,
        hide = function()
            if not panel then return false end
            pcall(function() panel:destroy() end)
            panel = nil
            return true
        end,
    }
    ownership.defer(m, "profiler panel", function() if panel then pcall(function() panel:destroy() end); panel = nil end end)

    -- Conflict inspection shortcuts (see Mod.loader.conflicts for the structured report).
    function debug.conflicts()
        if not (Mod and Mod.loader) then return nil, "Mod.loader is unavailable" end
        return Mod.loader.conflictText()
    end

    -- Live object inspector: find, snapshot, diff, watch, show/hide panel (core.inspector).
    local inspectorMod = require("core.inspector")
    debug.inspector = inspectorMod.forMod(m, _api, Mod, debug)

    debug.modId = id
    return debug
end

return D
