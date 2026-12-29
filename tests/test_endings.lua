local endings = require("api.endings")
local modenv = require("core.modenv")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local function logged(sub)
    for _, l in ipairs(T.logs) do if l:find(sub, 1, true) then return true end end
    return false
end

local function obj(cls, props, addr)
    local o = {}
    for k, v in pairs(props or {}) do o[k] = v end
    function o:IsValid() return true end
    function o:GetAddress() return addr or 1 end
    function o:GetClass()
        return { GetFName = function() return { ToString = function() return cls end } end }
    end
    return o
end

test("endings: 11 vanilla entries with ids, titles and headings", function()
    local list = endings.list()
    eq(#list, 11)
    local expected = {
        { "END_000", "Perdition", "BAD" },
        { "END_010", "Lussuria", "BAD" },
        { "END_020", "Riveder le Stelle", "TRUE END?" },
        { "END_030", "Cocytus", "BAD" },
        { "END_040", "Darling Died", "BAD" },
        { "END_050", "Self-Pollution", "BAD" },
        { "END_060", "Pandora's Box", "BAD" },
        { "END_070", "Behold, Hell Is Within You", "BAD" },
        { "END_080", "Goddess Regained", "TRUE" },
        { "END_090", "Paradise Lost", "HAPPY" },
        { "END_100", "A Toast to Hell", "HAPPY" },
    }
    for i, want in ipairs(expected) do
        eq(list[i].id, want[1]); eq(list[i].title, want[2]); eq(list[i].heading, want[3])
        eq(list[i].textKey, want[1])
    end
    list[1].title = "changed"
    eq(endings.list()[1].title, "Perdition")
    eq(endings.get("END_040").title, "Darling Died")
    eq(endings.get("end_040").id, "END_040")
    eq(endings.get(90).title, "Paradise Lost")
    eq(endings.get("Darling Died").id, "END_040")
    eq(endings.get("END_999"), nil)
end)

test("endings: definitions are local data and triggers unlock in isolated storage", function()
    local m = { id = "EN", enabled = true }
    local Mod = { onObject = function() return { unhook = function() end } end }
    local e = endings.forMod(m, {}, Mod, { lifecycle = false })
    local ok, err = e.add({ id = "CUSTOM_1", title = "Mine", heading = "TRUE", save = "sandbox" })
    eq(ok, true); eq(err, nil)
    eq(e.get("CUSTOM_1").title, "Mine")
    eq(e.get("CUSTOM_1").save, "sandbox")
    eq(e.list()[12].id, "CUSTOM_1")
    local triggered, res = e.trigger("CUSTOM_1")
    eq(triggered, true); eq(res.unlocked, true); eq(res.isolated, true)
    eq(e.isUnlocked("CUSTOM_1"), true)
    eq(e.clearUnlocked(5), false)
    eq(e.clearUnlocked("CUSTOM_1"), true)
    eq(e.isUnlocked("CUSTOM_1"), false)
end)

test("endings: observer resolves ids and dedupes objects", function()
    local callbacks = {}
    local m = { id = "EN", enabled = true }
    local Mod = {
        onObject = function(path, fn)
            callbacks[path] = fn
            return { unhook = function() end }
        end,
    }
    local e = endings.forMod(m, {}, Mod, { lifecycle = false })
    local seen = {}
    local off = e.on("ending", function(id, info) seen[#seen + 1] = { id = id, info = info } end)

    local ability = callbacks["/Script/GameplayAbilities.GameplayAbility"]
    local widget = callbacks["/Script/UMG.UserWidget"]
    T.truthy(ability ~= nil); T.truthy(widget ~= nil)

    ability(obj("GA_MainGameState_Ending_C", { EndingID = "END_040" }, 1))
    eq(#seen, 1); eq(seen[1].id, "END_040"); eq(seen[1].info.className, "GA_MainGameState_Ending_C")

    -- other state objects are ignored
    ability(obj("GA_MainGameState_BustPlayer_C", {}, 2))
    eq(#seen, 1)

    -- widget title resolution and numeric index
    widget(obj("WB_Ending_Kari_C", { EndingName = "BEHOLD, HELL IS WITHIN YOU" }, 3))
    eq(#seen, 2); eq(seen[2].id, "END_070")

    ability(obj("GA_MainGameState_Ending_C", { EndingIndex = 70 }, 4))
    eq(#seen, 3); eq(seen[3].id, "END_070")

    ability(obj("GA_MainGameState_Ending_C", { EndingID = "END_040" }, 1)) -- same object address
    eq(#seen, 3)

    ability(obj("GA_MainGameState_Ending_C", {}, 5))
    eq(#seen, 4); eq(seen[4].id, nil)
    T.truthy(logged("cannot read an ending id"))

    off()
    ability(obj("GA_MainGameState_Ending_C", { EndingID = "END_080" }, 6))
    eq(#seen, 4)
end)

test("endings: handler errors are isolated and only 'ending' is known", function()
    local callbacks = {}
    local Mod = { onObject = function(path, fn) callbacks[path] = fn return {} end }
    local e = endings.forMod({ id = "EN", enabled = true }, {}, Mod, { lifecycle = false })
    local after = 0
    e.on("ending", function() error("handler bug") end)
    e.on("ending", function() after = after + 1 end)
    callbacks["/Script/GameplayAbilities.GameplayAbility"](obj("GA_MainGameState_Ending_C", { EndingID = "END_000" }, 1))
    eq(after, 1)
    T.truthy(logged("'ending' handler failed"))
    eq(pcall(e.on, "other", function() end), false)
    eq(pcall(e.on, "ending", nil), false)
end)

test("endings: observer defers the id read by one frame", function()
    local callbacks = {}
    local pending = {}
    local Mod = {
        timer = { nextFrame = function(fn) pending[#pending + 1] = fn end },
        onObject = function(path, fn) callbacks[path] = fn return {} end,
    }
    local e = endings.forMod({ id = "EN", enabled = true }, {}, Mod, { lifecycle = false })
    local seen = {}
    e.on("ending", function(id) seen[#seen + 1] = id end)
    callbacks["/Script/GameplayAbilities.GameplayAbility"](obj("GA_MainGameState_Ending_C", { EndingID = "END_020" }, 1))
    eq(#seen, 0)
    eq(#pending, 1)
    pending[1]()
    eq(#seen, 1); eq(seen[1], "END_020")
end)

test("endings: subscribes to the shared lifecycle detector and unsubscribes", function()
    local subscribed, offCalled = nil, false
    local fake = {
        available = function() return true end,
        on = function(event, fn)
            eq(event, "ending")
            subscribed = fn
            return function() offCalled = true end
        end,
    }
    local m = { id = "EN", enabled = true, cleanups = {} }
    local e = endings.forMod(m, {}, {}, { lifecycle = fake })
    local seen = {}
    e.on("ending", function(id, info) seen[#seen + 1] = { id = id, info = info } end)
    T.truthy(subscribed)
    local obj = obj("GA_MainGameState_Ending_C", { EndingID = "END_040" }, 11)
    subscribed("END_040", { id = "END_040", className = "GA_MainGameState_Ending_C", object = obj })
    eq(#seen, 1); eq(seen[1].id, "END_040")
    T.truthy(require("core.ownership").drain(m.cleanups))
    eq(offCalled, true)
end)

test("endings: observer fails soft when engine helpers are missing", function()
    local e = endings.forMod({ id = "EN", enabled = true }, {}, {}, { lifecycle = false })
    local seen = 0
    e.on("ending", function() seen = seen + 1 end)
    eq(seen, 0)
    T.truthy(logged("observer unavailable"))
    eq(#e.list(), 11)
end)

test("endings: Mod facade exposes event, headings, vanilla and unlock", function()
    local m = { id = "ENF", name = "ENF", version = "1", dir = T.tmpdir(),
        handlers = { config = {}, title = {} }, enabled = true, cleanups = {} }
    local _, Mod = modenv.create(m, { fs = fs, getSetting = function() return nil end,
        setSetting = function() return true end })
    eq(Mod.endings.event, "ending")
    eq(#Mod.endings.headings, 4)
    eq(#Mod.endings.vanilla, 11)
    local ok, err = Mod.endings.add({ id = "CUSTOM_FACADE", title = "Facade", heading = "TRUE" })
    eq(ok, true); eq(err, nil)
    local unlocked, ts = Mod.endings.unlock("CUSTOM_FACADE")
    eq(unlocked, true); T.truthy(type(ts) == "number")
    eq(Mod.endings.isUnlocked("CUSTOM_FACADE"), true)
    local missing, missErr = Mod.endings.unlock("CUSTOM_MISSING")
    eq(missing, false); T.contains(missErr, "unknown custom ending")
    local drained, drainErr = require("core.ownership").drain(m.cleanups)
    T.truthy(drained, tostring(drainErr))
end)
