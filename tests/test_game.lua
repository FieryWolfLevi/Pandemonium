local defs = require("api.game_defs")
local events = require("api.game_events")
local json = require("core.json")
local test, eq = T.test, T.eq

test("drink: defaults and template choice", function()
    local d = assert(defs.normalizeDrink({ id = 2001, name = "Brew", alcohol = 7 }))
    eq(d.template, 20); eq(d.tp, 1); eq(d.unlock, true); eq(d.description, "")
    local w = assert(defs.normalizeDrink({ id = 2002, name = "Sip", alcohol = 1 }))
    eq(w.template, 10)
end)

test("drink: rejects bad ids, names and fields", function()
    local _, e1 = defs.normalizeDrink({ id = 50, name = "x" }); T.contains(e1, "out of range")
    local _, e2 = defs.normalizeDrink({ id = 2001 }); T.contains(e2, "name")
    local _, e3 = defs.normalizeDrink({ id = 2001, name = "x", alcohol = "9" }); T.contains(e3, "alcohol")
    local _, e4 = defs.normalizeDrink({ id = 2001.5, name = "x" }); T.contains(e4, "integer")
    local _, e5 = defs.normalizeDrink("nope"); T.contains(e5, "object")
    local _, e6 = defs.normalizeDrink({ id = 2001, name = "x", onConsumed = true }); T.contains(e6, "onConsumed")
end)

test("drink: unknown keys are dropped", function()
    local d = assert(defs.normalizeDrink({ id = 2001, name = "x", evil = "rm -rf" }))
    eq(d.evil, nil)
end)

test("drink patch", function()
    local p = assert(defs.normalizeDrinkPatch({ alcohol = 3, junk = 1 }))
    eq(p.alcohol, 3); eq(p.junk, nil)
    local _, e = defs.normalizeDrinkPatch({ junk = 1 }); T.contains(e, "no known fields")
end)

test("trick: normalise and params validation", function()
    local t = assert(defs.normalizeTrick({ id = 3001, name = "Sip", params = { Value = -20 }, rankParams = { ["2"] = { Value = -30 } },
        description = { "a", "b" }, requiredAlcohol = { 1, 2, 3, 4 } }))
    eq(t.template, 3); eq(t.unlock, true)
    local _, e1 = defs.normalizeTrick({ id = 3001, name = "x", params = { Evil = 1 } }); T.contains(e1, "unknown effect parameter")
    local _, e2 = defs.normalizeTrick({ id = 3001, name = "x", rankParams = { ["9"] = { Value = 1 } } }); T.contains(e2, "1..4")
    local _, e3 = defs.normalizeTrick({ id = 3001, name = "x", drawRate = -1 }); T.contains(e3, "drawRate")
    local _, e4 = defs.normalizeTrick({ id = 3001, name = "x", description = {} }); T.contains(e4, "1-4")
end)

test("rank helpers", function()
    eq(defs.descriptionForRank("all", 3), "all")
    eq(defs.descriptionForRank({ "a", "b" }, 1), "a")
    eq(defs.descriptionForRank({ "a", "b" }, 4), "b")
    eq(defs.requiredAlcoholForRank(5, 2), 5)
    eq(defs.requiredAlcoholForRank({ 1, 2 }, 4), 2)
    eq(defs.requiredAlcoholForRank(nil, 1), nil)
end)

test("rules: clamp, round and reject", function()
    eq(defs.checkRule("initialCoins", 12.6), 13)
    eq(defs.checkRule("initialCoins", -5), 0)
    eq(defs.checkRule("rabbitAppearChance", 2), 1)
    eq(defs.checkRule("hardXP", 1.5), 1.5)
    local v, e = defs.checkRule("nonsense", 1); eq(v, nil); T.contains(e, "unknown rule")
    local v2, e2 = defs.checkRule("initialCoins", "5"); eq(v2, nil); T.contains(e2, "number")
    T.truthy(#defs.ruleNames() > 20)
end)

test("entriesFromJson accepts object or array", function()
    local a = assert(defs.entriesFromJson(assert(json.decode('{"drinks":[{"id":1}]}')), "drinks"))
    eq(#a, 1)
    local b = assert(defs.entriesFromJson(assert(json.decode('[{"id":1},{"id":2}]')), "drinks"))
    eq(#b, 2)
    local c, e = defs.entriesFromJson(assert(json.decode('{"x":1}')), "drinks"); eq(c, nil); T.contains(e, "drinks")
end)

test("events: order, isolation, unsubscribe, onFirst", function()
    local errs, firsts, seen = {}, {}, {}
    local bus = events.new({ onError = function(o, n, e) errs[#errs + 1] = o .. ":" .. n end, onFirst = function(n) firsts[#firsts + 1] = n end })
    bus.on("drink", function(x) seen[#seen + 1] = "a" .. x end, "modA")
    bus.on("drink", function() error("boom") end, "modB")
    local off = bus.on("drink", function(x) seen[#seen + 1] = "c" .. x end, "modC")
    eq(bus.emit("drink", 1), 3)
    eq(table.concat(seen, ","), "a1,c1"); eq(#errs, 1); eq(errs[1], "modB:drink"); eq(#firsts, 1)
    T.truthy(off()); eq(bus.count("drink"), 2)
    eq(bus.emit("nothing"), 0)
    local ok = pcall(bus.on, "x", "notfn"); T.falsy(ok)
end)

test("game facade loads data files and rejects bad entries without a game", function()
    package.loaded["api.game"] = nil
    local game = require("api.game")
    local dir = T.tmpdir()
    T.write(dir .. "drinks.json", '{"drinks":[{"id":2001,"name":"A"},{"id":5,"name":"bad id"},{"id":2002,"name":"B","alcohol":2}]}')
    local fs = require("core.fs")
    local g = game.forMod({ id = "TestMod", dir = dir }, { fs = fs })
    eq(g.apiVersion, require("core.version"))
    eq(g.drinks.addFromFile("drinks.json"), 2)
    local ok, err = g.drinks.add({ id = 2001, name = "dup is fine for same mod" }); T.truthy(ok)
    local g2 = game.forMod({ id = "Other", dir = dir }, { fs = fs })
    local ok2, err2 = g2.drinks.add({ id = 2001, name = "clash" }); T.falsy(ok2); T.contains(err2, "already used")
    local d, derr = g.loadData("missing.json"); eq(d, nil); T.contains(derr, "cannot read")
    local ok3, e3 = g.rules.set("nope", 1); T.falsy(ok3); T.contains(e3, "unknown rule")
    T.truthy(g.rules.set("initialCoins", 500))
    local ok4 = pcall(g.on, "notAnEvent", function() end); T.falsy(ok4)
    eq(g.state().inGame, false)
end)

local function drinkHookFixture()
    local function object(props)
        props.mockObject = true
        props.IsValid = function() return true end
        return props
    end
    local player = object({ AlcoholCurrent = 2, GetAddress = function() return 1 end })
    local fam = object({ AlcoholCurrent = 10, GetAddress = function() return 2 end })
    local actors = {
        BCS_Drinker_Player = object({ DrinkerStatus = player }),
        BCS_Drinker_Bartender = object({ DrinkerStatus = fam }),
        BCS_PlayerProgressSubsystem = object({ GetCurrentRoundIndex = function() return 3 end }),
    }
    local hook = { registrations = 0 }
    local env = setmetatable({
        type = function(v) return type(v) == "table" and rawget(v, "mockObject") and "userdata" or type(v) end,
        FindFirstOf = function(class) return actors[class] end,
        FindAllOf = function() return {} end,
        RegisterHook = function(path, pre, post)
            if path == "/Script/Bacchus.BCS_DrinkerStatusComponent:Drink" then
                hook.registrations = hook.registrations + 1
                hook.pre, hook.post = pre, post
            end
        end,
    }, { __index = _G })
    local game = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/api/game.lua", "t", env))()
    local mod = { id = "ConsumedTest", enabled = true }
    local g = game.forMod(mod, {})
    local function drink(id, abv) return object({ DrinkID = id, Alcohol = abv, TP = 1 }) end
    return hook, g, mod, player, fam, drink
end

local function wrapped(value) return { get = function() return value end } end


test("toast queue: expiry, cap and clamping", function()
    local q = require("api.toast_queue").new(3)
    eq(q.push("", 1, 0), nil)
    local a = q.push("a", 2, 0); q.push("b", 100, 0); q.push("c", 0, 0)
    eq(#q.items, 3); eq(q.items[2].expires, 30); eq(q.items[3].expires, 0.5)
    q.push("d", 1, 0); eq(#q.items, 3); eq(q.items[1].text, "b")
    local live, nextExp = q.active(0.6)
    eq(#live, 2); eq(nextExp, 1)
    local live2 = q.active(5); eq(#live2, 1); eq(live2[1].text, "b")
    T.truthy(#(q.push("x", 1, 0) and q.items[#q.items].text) == 1)
    local long = string.rep("z", 500); q.push(long, 1, 0); eq(#q.items[#q.items].text, 200)
end)

test("events: string handlers can replace the first argument (dialogue)", function()
    local bus = events.new({})
    bus.on("dialogue", function(t) return t .. "!" end, "a")
    bus.on("dialogue", function(t) return t:upper() end, "b")
    bus.on("dialogue", function() return nil end, "c")
    local n, rep = bus.emit("dialogue", "hi", "None")
    eq(n, 3); eq(rep, "HI!")
    local bus2 = events.new({}); bus2.on("dialogue", function() end, "x")
    local _, none = bus2.emit("dialogue", "same"); eq(none, nil)
end)
