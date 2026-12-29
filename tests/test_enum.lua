-- api/enum.lua: Mod.enum(name) and the name<->value helpers, with a fake
-- native GetEnum global (the real one is installed by pndm-lua).
local enumMod = require("api.enum")
local test, eq = T.test, T.eq

local function fakeEnum(name)
    if name == "EBCS_SearchModeInteractPointID" then
        return {
            WallMirror = 3, [3] = "WallMirror",
            BookPile = 1, [1] = "BookPile",
            None = 0, [0] = "None",
            _MAX = 4, [4] = "_MAX",
        }
    end
    if name == "EBCS_Empty" then return {} end
    if name == "EBCS_CacheProbe" then return { One = 1, [1] = "One" } end
    return nil
end

local previous = rawget(_G, "GetEnum")
local calls = {}
_G.GetEnum = function(name)
    calls[#calls + 1] = name
    return fakeEnum(name)
end

test("enum: callable table returns forward and reverse lookups", function()
    local e = enumMod.forMod({ id = "Test" }, {}, { log = { warn = function() end } })
    local t = e("EBCS_SearchModeInteractPointID")
    eq(type(t), "table")
    eq(t.WallMirror, 3)
    eq(t.BookPile, 1)
    eq(t[3], "WallMirror")
    eq(t[4], "_MAX")
    eq(t.None, 0)
    eq(t[0], "None")
    local raw = e.entries("EBCS_SearchModeInteractPointID")
    eq(type(raw), "table"); eq(raw.WallMirror, 3)
    local missingEntries, entriesErr = e.entries("EBCS_DoesNotExist")
    eq(missingEntries, nil); T.contains(entriesErr, "unknown enum")
    local badEntries, badErr = e.entries("")
    eq(badEntries, nil); T.contains(badErr, "non-empty")
end)

test("enum: name() and value() helpers", function()
    local e = enumMod.forMod({ id = "Test" }, {}, { log = { warn = function() end } })
    eq(e.name("EBCS_SearchModeInteractPointID", 3), "WallMirror")
    eq(e.value("EBCS_SearchModeInteractPointID", "WallMirror"), 3)
    eq(e.name("EBCS_SearchModeInteractPointID", 0), "None")
    local v, err = e.name("EBCS_SearchModeInteractPointID", 99)
    eq(v, nil); T.contains(err, "no value")
    local v2, err2 = e.value("EBCS_SearchModeInteractPointID", "Nope")
    eq(v2, nil); T.contains(err2, "no entry")
    local v3, err3 = e.name("EBCS_SearchModeInteractPointID", "3")
    eq(v3, nil); T.contains(err3, "number")
    local v4, err4 = e.value("EBCS_SearchModeInteractPointID", 3)
    eq(v4, nil); T.contains(err4, "string")
end)

test("enum: unknown or missing GetEnum fails soft", function()
    local e = enumMod.forMod({ id = "Test" }, {}, { log = { warn = function() end } })
    local t, err = e("EBCS_DoesNotExist")
    eq(t, nil); T.contains(err, "unknown enum")
    local t2, err2 = e()
    eq(t2, nil); T.contains(err2, "non-empty string")
    local empty = e("EBCS_Empty")
    eq(type(empty), "table"); eq(empty.WallMirror, nil)
end)

test("enum: warns once and resolves GetEnum lazily", function()
    local warnings = {}
    local e = enumMod.forMod({ id = "Test" }, {}, {
        log = { warn = function(fmt, ...) warnings[#warnings + 1] = string.format(fmt, ...) end },
    })
    local saved = _G.GetEnum
    _G.GetEnum = nil
    local t, err = e("EBCS_NeverCached")
    eq(t, nil); T.contains(err, "GetEnum is unavailable")
    eq(#warnings, 1)
    _G.GetEnum = saved
    -- The module must not have cached the failure.
    eq(e.name("EBCS_SearchModeInteractPointID", 1), "BookPile")
end)

test("enum: entries are cached per name", function()
    local before = #calls
    local e = enumMod.forMod({ id = "Test" }, {}, { log = { warn = function() end } })
    e("EBCS_CacheProbe")
    e("EBCS_CacheProbe")
    e.name("EBCS_CacheProbe", 1)
    eq(#calls, before + 1, "native GetEnum must be called once")
end)

if previous == nil then _G.GetEnum = nil else _G.GetEnum = previous end
