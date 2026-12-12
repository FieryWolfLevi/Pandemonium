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
