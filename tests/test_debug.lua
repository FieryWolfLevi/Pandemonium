local debugMod = require("api.debug")
local test, eq = T.test, T.eq

local function withGlobals(values, fn)
    local saved = {}
    for key in pairs(values) do
        saved[key] = rawget(_G, key)
        rawset(_G, key, values[key])
    end
    local ok, err = pcall(fn)
    for key, value in pairs(saved) do rawset(_G, key, value) end
    if not ok then error(err, 0) end
end

local function mod()
    local lines = {}
    return {
        id = "DBG", dir = "Mods/DBG/", enabled = true,
        log = {
            warn = function(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end,
            info = function() end,
        },
    }, lines
end

test("debug: dumpDir and depth helpers", function()
    local dump = PNDM.paths.dump
    eq(debugMod.dumpDir({ dir = "Mods/DBG/" }), dump)
    eq(debugMod.dumpDir({ dir = "Mods\\DBG" }), dump)
    eq(debugMod.dumpDir(nil), dump)
    eq(debugMod.depth(nil), 2)
    eq(debugMod.depth(-5), 0)
    eq(debugMod.depth(3.7), 3)
    eq(debugMod.depth(99), 8)
    eq(debugMod.depth("nope"), 2)
end)

test("debug: dump forwards the output directory and filter", function()
    local calls = {}
    withGlobals({
        DumpReflection = function(outDir, filter)
            calls[#calls + 1] = { outDir, filter }
            return { packages = 1, classes = 2, structs = 3, enums = 4,
                files = { outDir .. "Script_Bacchus.json" }, usmap = outDir .. "reflection.usmap" }
        end,
    }, function()
        local m = mod()
        local d = debugMod.forMod(m, {}, m)
        local summary, err = d.dump("/Script/Bacchus")
        eq(err, nil)
        eq(summary.packages, 1)
        eq(summary.structs, 3)
        eq(#calls, 1)
        eq(calls[1][1], PNDM.paths.dump)
        eq(calls[1][2], "/Script/Bacchus")
        local all = d.dump()
        eq(all.packages, 1)
        eq(calls[2][2], nil)
        local bad, why = d.dump(5)
        eq(bad, nil); T.contains(why, "filter")
    end)
end)

test("debug: dump fails soft when the runtime or backend is missing", function()
    local m, lines = mod()
    local d = debugMod.forMod(m, {}, m)
    local saved = rawget(_G, "DumpReflection")
    rawset(_G, "DumpReflection", nil)
    local summary, err = d.dump()
    eq(summary, nil); T.contains(err, "not available")
    T.truthy(#lines >= 1 and lines[#lines]:find("not available", 1, true) ~= nil)
    rawset(_G, "DumpReflection", function() return nil, "boom" end)
    local summary2, err2 = d.dump()
    eq(summary2, nil); eq(err2, "boom")
    rawset(_G, "DumpReflection", function() error("explode") end)
    local summary3, err3 = d.dump()
    eq(summary3, nil); T.contains(err3, "explode")
    rawset(_G, "DumpReflection", saved)
end)

test("debug: inspect clamps depth and returns text", function()
    local depths = {}
    withGlobals({
        InspectObject = function(obj, depth)
            depths[#depths + 1] = depth
            return "BCS_DrinkDataAsset /Game/Drinks/DA_X.DA_X\n  Alcohol @0x30 = 5"
        end,
    }, function()
        local m = mod()
        local d = debugMod.forMod(m, {}, m)
        local text, err = d.inspect({}, 1)
        eq(err, nil); T.contains(text, "Alcohol")
        d.inspect({}, 99)
        d.inspect({}, -3)
        d.inspect({})
        eq(depths[1], 1); eq(depths[2], 8); eq(depths[3], 0); eq(depths[4], 2)
        eq(select(1, d.inspect(nil)), nil)
    end)
end)

test("debug: classOf and functions", function()
    local class = { GetName = function() return "BCS_DrinkDataAsset" end }
    local object = { GetClass = function() return class end }
    withGlobals({
        GetObjectFunctions = function(obj)
            eq(obj, object)
            return { "GetCoin", "SetCoin" }
        end,
    }, function()
        local m = mod()
        local d = debugMod.forMod(m, {}, m)
        local name, classObject = d.classOf(object)
        eq(name, "BCS_DrinkDataAsset")
        eq(classObject, class)
        eq(select(1, d.classOf(nil)), nil)
        local list, err = d.functions(object)
        eq(err, nil); eq(#list, 2); eq(list[1], "GetCoin")
        local missing, why = d.functions(nil)
        eq(#missing, 0); T.contains(why, "UObject")
    end)
    local m = mod()
    local d = debugMod.forMod(m, {}, m)
    local saved = rawget(_G, "GetObjectFunctions")
    rawset(_G, "GetObjectFunctions", nil)
    local list, why = d.functions({})
    eq(#list, 0); T.contains(why, "not available")
    rawset(_G, "GetObjectFunctions", saved)
end)

test("debug: eventLog is opt-in, bounded, filtered, and never retains userdata", function()
    local eventLogger = require("core.event_logger")
    local gameEvents = require("api.game_events")
    eventLogger.reset()

    eq(eventLogger.isEnabled(), false)
    eq(eventLogger.record("game", "ignored", 1), false)
    eq(#eventLogger.entries(), 0)

    eventLogger.enable({ maxEntries = 3, filter = { "drink", "mod:ping" } })
    eq(eventLogger.isEnabled(), true)

    local bus = gameEvents.new()
    bus.emit("ignoredEvent", 123)
    bus.emit("drink", "Martini", 2)
    bus.emit("drink", "Gin", 3)
    bus.emit("drink", "Sake", 4)
    bus.emit("drink", "Vodka", 5)

    local st = eventLogger.stats()
    eq(st.count, 3)
    eq(st.dropped, 1)
    local entries = eventLogger.entries()
    eq(#entries, 3)
    T.contains(entries[1].summary, "Gin")
    T.contains(entries[3].summary, "Vodka")

    -- onEvent subscription cleans up via ownership
    local m = mod()
    m.cleanups = {}
    local d = debugMod.forMod(m, {}, m)
    local seen = {}
    d.eventLog.onEvent(function(e) seen[#seen + 1] = e.event end)
    eventLogger.record("mod", "ping", "hi")
    eq(#seen, 1)
    require("core.ownership").drain(m.cleanups)
    eventLogger.record("mod", "ping", "after")
    eq(#seen, 1)
    eventLogger.reset()
end)

test("debug: scenario controls run isolated cleanups in reverse order", function()
    local scenario = require("core.scenario")
    scenario.resetState()
    local m = mod()
    local d = debugMod.forMod(m, {}, m)

    local order = {}
    local ok, res, summary = d.scenario.run("smoke_case", function()
        local st = d.scenario.status()
        eq(st.active, true)
        eq(st.name, "smoke_case")
        d.scenario.defer("first", function() order[#order + 1] = "first" end)
        d.scenario.defer("second", function() order[#order + 1] = "second" end)
        return 42
    end)
    eq(ok, true)
    eq(res, 42)
    eq(summary.cleanupOk, true)
    eq(order[1], "second")
    eq(order[2], "first")
    eq(d.scenario.status().active, false)
    scenario.resetState()
end)
