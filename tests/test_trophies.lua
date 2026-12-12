local dataMod = require("api.moddata")
local trophies = require("api.trophies")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local function make(dir, now)
    local m = { id = "TR", dir = dir, enabled = true }
    local Mod = {
        data = dataMod.new({ fs = fs, path = dir .. "data.json", id = "TR" }),
        ui = { toasts = {} },
    }
    function Mod.ui.toast(text)
        Mod.ui.toasts[#Mod.ui.toasts + 1] = text
        return true
    end
    local t = trophies.forMod(m, {}, Mod, { now = now or function() return 1000 end })
    return t, Mod
end

test("trophies: add/list validation and defaults", function()
    local t = make(T.tmpdir())
    eq(t.add({ id = "first", name = "First Blood" }), true)
    eq(t.add({ id = 7, name = "Lucky Seven", description = "win 7", icon = "icons/7.png", hidden = true }), true)

    local list = t.list()
    eq(#list, 2)
    eq(list[1].id, "first"); eq(list[1].name, "First Blood"); eq(list[1].description, ""); eq(list[1].hidden, false)
    eq(list[2].id, "7"); eq(list[2].icon, "icons/7.png"); eq(list[2].hidden, true)
    eq(list[1].unlocked, false); eq(list[1].unlockedAt, nil); eq(list[1].progress, nil)

    -- the returned entries are copies
    list[1].name = "changed"
    eq(t.list()[1].name, "First Blood")

    local _, e = t.add({ id = "first", name = "Duplicate" })
    T.contains(e, "already registered")
    T.truthy(t.add({ name = "No id" }) == nil)
    T.truthy(t.add({ id = "x" }) == nil)
    T.truthy(t.add({ id = "x", name = "   " }) == nil)
    T.truthy(t.add({ id = "x", name = "X", icon = "" }) == nil)
    T.truthy(t.add({ id = "x", name = "X", hidden = "yes" }) == nil)
    T.truthy(t.add({ id = 1.5, name = "X" }) == nil)
    T.truthy(t.add({ id = "", name = "X" }) == nil)
    eq(t.get("first").name, "First Blood")
    eq(t.get("nope"), nil)
end)

test("trophies: unlock stores time, toasts once, persists", function()
    local dir = T.tmpdir()
    local now = 123456
    local t, Mod = make(dir, function() return now end)
    t.add({ id = "a", name = "Alpha" })

    eq(t.isUnlocked("a"), false)
    eq(t.unlock("a"), true)
    eq(#Mod.ui.toasts, 1); T.contains(Mod.ui.toasts[1], "Alpha")
    eq(t.isUnlocked("a"), true)
    local rec = Mod.data.get(trophies.DATA_KEY).a
    eq(rec.at, now); eq(rec.name, "Alpha")

    eq(t.unlock("a"), false)
    eq(#Mod.ui.toasts, 1)
    local ok, err = t.unlock("missing")
    eq(ok, nil); T.contains(err, "unknown trophy")
    eq(t.isUnlocked("missing"), false)

    local list = t.list()
    eq(list[1].unlocked, true); eq(list[1].unlockedAt, now)

    -- a second facade (new launch) sees the persisted unlock, after the mod re-registers the trophy
    local t2 = make(dir, function() return 999 end)
    t2.add({ id = "a", name = "Alpha" })
    eq(t2.isUnlocked("a"), true)
    eq(t2.list()[1].unlockedAt, now)
end)

test("trophies: progress clamps, auto-unlocks at max, persists", function()
    local dir = T.tmpdir()
    local t, Mod = make(dir)
    t.add({ id = "p", name = "Progress" })

    eq(t.progress("p"), nil)
    eq(t.progress("p", 2, 5), true)
    local p = t.progress("p")
    eq(p.cur, 2); eq(p.max, 5)
    eq(t.isUnlocked("p"), false)
    eq(#Mod.ui.toasts, 0)

    local ok, unlockedNow = t.progress("p", 9, 5) -- clamped to 5 -> unlocks now
    eq(ok, true); eq(unlockedNow, true)
    eq(t.isUnlocked("p"), true)
    eq(#Mod.ui.toasts, 1)
    eq(t.progress("p").cur, 5)
    local ok2, unlockedAgain = t.progress("p", 1, 5) -- progress after unlock does not re-toast
    eq(ok2, true); eq(unlockedAgain, false)
    eq(t.isUnlocked("p"), true)
    eq(#Mod.ui.toasts, 1)

    T.truthy(t.progress("p", 3, 0) == nil)
    T.truthy(t.progress("p", "x", 3) == nil)
    T.truthy(t.progress("nope", 1, 2) == nil)
    T.truthy(t.progress(1.5, 1, 2) == nil)

    local t2 = make(dir)
    t2.add({ id = "p", name = "Progress" })
    eq(t2.isUnlocked("p"), true)
    eq(t2.progress("p").cur, 1)
end)

test("trophies: works without Mod.ui and rejects bad data writes softly", function()
    local dir = T.tmpdir()
    local m = { id = "T2", dir = dir, enabled = true }
    local Mod = { data = dataMod.new({ fs = fs, path = dir .. "data.json", id = "T2" }) }
    local t = trophies.forMod(m, {}, Mod)
    t.add({ id = "x", name = "X" })
    eq(t.unlock("x"), true)
    eq(t.isUnlocked("x"), true)

    local broken = { data = { set = function() return false, "disk full" end,
        get = function() return nil end } }
    local t2 = trophies.forMod({ id = "T3", dir = dir }, {}, broken, { now = function() return 5 end })
    t2.add({ id = "y", name = "Y" })
    local ok, err = t2.unlock("y")
    eq(ok, nil); T.contains(err, "disk full")
    eq(t2.isUnlocked("y"), false)
end)
