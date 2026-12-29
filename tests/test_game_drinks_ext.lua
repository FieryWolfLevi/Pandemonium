local ext = require("api.game_drinks_ext")
local test, eq = T.test, T.eq

-- ---------------------------------------------------------------------------------------------
-- fakes
-- ---------------------------------------------------------------------------------------------
local function resetEngine()
    rawset(_G, "RegisterHook", nil)
    rawset(_G, "FindFirstOf", nil)
    rawset(_G, "FindAllOf", nil)
    rawset(_G, "ExecuteInGameThread", nil)
    ext._reset()
end

local function fakeMap()
    local m = { data = {} }
    function m:Add(k, v) self.data[k] = v end
    function m:Find(k) return self.data[k] end
    return m
end

local function fakeDrink(id, fields)
    local d = { DrinkID = id }
    for k, v in pairs(fields or {}) do d[k] = v end
    function d:GetClass() return "FakeDrink" end
    function d:GetFullName() return "/Game/Bacchus/Gameplay/MainGame/Drink/DA_Drink_" .. tostring(id) end
    return d
end

local function makeBase(opts)
    opts = opts or {}
    local base = { calls = {}, rule = {} }
    function base.loadData(rel) if opts.data then return opts.data end return nil, "cannot read " .. tostring(rel) end
    base.drinks = {}
    function base.drinks.add(def)
        if opts.validate ~= false and not ((type(def.id) == "number") and def.id == math.floor(def.id) and def.id >= 1000) then
            return false, "bad id"
        end
        base.calls[#base.calls + 1] = { kind = "add", def = def }; return opts.addOk ~= false
    end
    function base.drinks.modify(id, patch) base.calls[#base.calls + 1] = { kind = "modify", id = id, patch = patch }; return true end
    function base.drinks.get(id)
        if opts.get then return opts.get(id) end
        return { id = id, name = "base", alcohol = 5, tp = 1 }
    end
    function base.drinks.list() return opts.list or {} end
    function base.drinks.unlock() return true end
    base.rules = {}
    function base.rules.set(name, value) base.rule.set = { name, value }; return true end
    function base.rules.get(name) return base.rule.value end
    function base.rules.names() return { "initialCoins" } end
    function base.rules.clear(name) base.rule.cleared = name end
    return base
end

local function makeMod(base, extra)
    local Mod = { game = base, lang = { current = function() return extra and extra.lang or "en" end } }
    if extra and extra.text then Mod.text = extra.text end
    if extra and extra.timer then Mod.timer = extra.timer end
    return Mod
end

-- ---------------------------------------------------------------------------------------------
-- pure definition helpers
-- ---------------------------------------------------------------------------------------------
test("drinks-ext: localized name/description tables, pool and extras", function()
    local core, extra = assert(ext.splitDrink({
        id = 2001,
        name = { en = "Brew", ja = "ブロウ" },
        description = { en = "A drink", ja = "飲み物" },
        alcohol = function(ctx) return ctx.fam.alcohol end,
        tp = 3,
        pool = "special",
        cards = { [1] = 50, ["3001"] = 5 },
        reaction = { "MYMOD_REACT_A" },
    }, { lang = "ja-JP" }))
    eq(core.id, 2001)
    eq(core.name, "ブロウ")
    eq(core.description, "飲み物")
    eq(core.alcohol, nil)
    eq(core.tp, 3)
    eq(core.special, true)
    eq(core.onlyByTransform, false)
    eq(type(extra.dynamicAlcohol), "function")
    eq(extra.pool, "special")
    eq(extra.cards[1], 50)
    eq(extra.cards[3001], 5)
    eq(extra.reaction[1], "MYMOD_REACT_A")
    eq(extra.nameByLang.en, "Brew")
    eq(extra.descriptionByLang.ja, "飲み物")
end)

test("drinks-ext: pool mapping and explicit flags win", function()
    local core, extra = assert(ext.splitDrink({ id = 2001, name = "x", pool = "rule" }, { lang = "en" }))
    eq(core.onlyByTransform, true)
    eq(core.special, false)
    eq(extra.pool, "rule")
    local c2 = assert(ext.splitDrink({ id = 2001, name = "x", pool = "start", special = true }, { lang = "en" }))
    eq(c2.special, true)
    local c3 = assert(ext.splitDrink({ id = 2001, name = "x", pool = "card" }, { lang = "en" }))
    eq(c3.onlyByTransform, true)
end)

test("drinks-ext: rejects bad pool, cards, reaction and names", function()
    local _, _, e1 = ext.splitDrink({ id = 2001, name = "x", pool = "bogus" }, { lang = "en" })
    T.contains(e1, "pool")
    local _, _, e2 = ext.splitDrink({ id = 2001, name = "x", cards = { [1] = -1 } }, { lang = "en" })
    T.contains(e2, "cards[1]")
    local _, _, e3 = ext.splitDrink({ id = 2001, name = "x", cards = { [0] = 5 } }, { lang = "en" })
    T.contains(e3, "keys")
    local _, _, e4 = ext.splitDrink({ id = 2001, name = "x", reaction = { 5 } }, { lang = "en" })
    T.contains(e4, "reaction entries")
    local _, _, e5 = ext.splitDrink({ id = 2001, name = "x", reaction = { "A", "A" } }, { lang = "en" })
    T.contains(e5, "duplicate")
    local _, _, e6 = ext.splitDrink({ id = 2001, name = {} }, { lang = "en" })
    T.contains(e6, "no non-empty string")
    local _, _, e7 = ext.splitDrink({ id = 2001, name = "x", alcohol = 1.5 }, { lang = "en" })
    T.contains(e7, "alcohol")
end)

test("drinks-ext: unlockedBySoul sets the initial unlock and validates add-only usage", function()
    local core, extra = ext.splitDrink({ id = 2001, name = "x", unlockedBySoul = 3001 })
    eq(core.unlock, false)
    eq(core.unlockedBySoul, nil)
    eq(extra.unlockedBySoul, 3001)
    for _, soulId in ipairs({ 0, 1.5, math.huge, "3001" }) do
        local _, _, err = ext.splitDrink({ id = 2001, name = "x", unlockedBySoul = soulId })
        T.contains(err, "positive integer soul id")
    end
    local _, _, conflict = ext.splitDrink({ id = 2001, name = "x", unlockedBySoul = 3001, unlock = true })
    T.contains(conflict, "unlock to be omitted or false")
    local _, _, patch = ext.splitDrink({ unlockedBySoul = 3001 }, { patch = true })
    T.contains(patch, "only supported by drinks.add")
end)

test("drinks-ext: language fallbacks and text API", function()
    eq(ext.pickLocalized({ en = "E", ja = "J" }, "ja-JP"), "J")
    eq(ext.pickLocalized({ en = "E", ja = "J" }, "de-DE"), "E")
    eq(ext.pickLocalized({ fr = "F" }, "de-DE"), "F")
    eq(ext.pickLocalized({ en = "E" }, "ja", { pick = function(_, lang) if lang == "ja" then return "PICKED" end end }), "PICKED")
    eq(ext.pickLocalized({}, "ja"), nil)
end)

test("drinks-ext: card defaults, context and dynamic ABV", function()
    local cards = ext.resolveCards({ [1] = 40, [3001] = 15 })
    eq(cards[1], 40); eq(cards[2], 20); eq(cards[3], 10); eq(cards[3001], 15)

    local ctx = ext.makeContext({
        player = { alcohol = 5, max = 20 },
        fam = { alcohol = 9, max = 18 },
        level = "4", round = 2, turn = 1,
        rules = { 18, "junk", 7 }, challenge = true,
    })
    eq(ctx.player.alcohol, 5); eq(ctx.player.max, 20)
    eq(ctx.fam.alcohol, 9); eq(ctx.level, 4); eq(ctx.round, 2)
    eq(#ctx.rules, 2); eq(ctx.rules[1], 18); eq(ctx.rules[2], 7)
    eq(ctx.challenge, true)

    eq(ext.evalAlcohol(function(c) return c.fam.alcohol / 2 end, ctx), 5) -- 4.5 rounds to 5
    eq(ext.evalAlcohol(function() return -2.6 end, ctx), -3)
    eq(ext.evalAlcohol(function() return 200 end, ctx), 99)
    eq(ext.evalAlcohol(function() return "9" end, ctx), nil)
    local v, err = ext.evalAlcohol(function() error("boom") end, ctx)
    eq(v, nil); T.contains(err, "boom")
end)

-- ---------------------------------------------------------------------------------------------
-- facade merging
-- ---------------------------------------------------------------------------------------------
test("drinks-ext: onConsumed runs for the matching drink only, with who and the drink info", function()
    resetEngine()
    local base = makeBase()
    local handlers = {}
    base.on = function(name, fn) handlers[name] = handlers[name] or {}; table.insert(handlers[name], fn); return function() end end
    local Mod = makeMod(base)
    local x = ext.forMod({ id = "Test" }, {}, Mod)
    local seen = {}
    assert(x.drinks.add({ id = 2001, name = "Ice", onConsumed = function(ctx) seen[#seen + 1] = ctx end }))
    eq(base.calls[1].def.onConsumed, nil, "onConsumed is not passed to the base layer")
    eq(#handlers.drink, 1)

    handlers.drink[1]({ who = "player", drinks = { { id = 10, name = "other" } } })
    eq(#seen, 0, "other drinks do not trigger it")
    handlers.drink[1]({ who = "player", drinks = { { id = 10 }, { id = 2001, name = "Ice" } } })
    eq(#seen, 1)
    eq(seen[1].id, 2001)
    eq(seen[1].who, "player")
    eq(seen[1].drink.name, "Ice")
    eq(seen[1].drink, seen[1].drinks[2])
    local batch = { { id = 2001, alcohol = 2 }, { id = 2001, alcohol = 4 } }
    handlers.drink[1]({ who = "fam", drinks = batch })
    eq(#seen, 3)
    eq(seen[2].drink.alcohol, 2)
    eq(seen[3].drink.alcohol, 4)
    eq(seen[3].who, "fam")
    eq(seen[3].drinks, batch)

    -- re-adding replaces the subscription instead of stacking a second one
    assert(x.drinks.add({ id = 2001, name = "Ice", onConsumed = function() end }))
    local _, _, e = ext.splitDrink({ id = 2001, name = "x", onConsumed = 5 }, { lang = "en" })
    T.contains(e, "onConsumed")
end)

test("drinks-ext: add stores extras and get exposes them", function()
    resetEngine()
    local base = makeBase()
    local Mod = makeMod(base)
    local x = ext.forMod({ id = "Test" }, {}, Mod)

    local ok = assert(x.drinks.add({
        id = 2001, name = { en = "Brew", ja = "ブロウ" }, alcohol = function() return 3 end,
        tp = 3, pool = "special", cards = { [1] = 50 }, reaction = { "KEY_A", "KEY_B" },
        description = { en = "desc" },
    }))
    eq(ok, true)
    local call = base.calls[1]
    eq(call.kind, "add")
    eq(call.def.name, "Brew")
    eq(call.def.alcohol, nil)
    eq(call.def.tp, 3)
    eq(call.def.special, true)
    eq(call.def.cards, nil)

    local info = assert(x.drinks.get(2001))
    eq(info.id, 2001)
    eq(info.reaction[1], "KEY_A")
    eq(info.reaction[2], "KEY_B")
    eq(info.pool, "special")
    eq(info.cards[1], 50)
    eq(info.alcoholDynamic, true)
    eq(info.nameByLang.ja, "ブロウ")
    eq(info.descriptionByLang.en, "desc")
end)

test("drinks-ext: localized name follows Mod.lang.current", function()
    resetEngine()
    local base = makeBase()
    local x = ext.forMod({ id = "Test" }, {}, makeMod(base, { lang = "ja" }))
    assert(x.drinks.add({ id = 2002, name = { en = "Brew", ja = "ブロウ" } }))
    eq(base.calls[1].def.name, "ブロウ")
end)

test("drinks-ext: addFromFile goes through the extended add", function()
    resetEngine()
    local base = makeBase({ data = { drinks = {
        { id = 2001, name = { en = "A" }, pool = "special", reaction = "R" },
        { id = 5, name = "bad id" },
        { id = 2002, name = "B", cards = { [2] = 30 } },
    } } })
    local x = ext.forMod({ id = "Test" }, {}, makeMod(base))
    eq(x.drinks.addFromFile("drinks.json"), 2)
    eq(#base.calls, 2)
    eq(base.calls[1].def.special, true)
    eq(base.calls[2].def.cards, nil)
    eq(x.drinks.get(2001).reaction[1], "R")
    eq(x.drinks.get(2002).cards[2], 30)
end)

test("drinks-ext: modify with only extra fields skips the base validator", function()
    resetEngine()
    local base = makeBase()
    local x = ext.forMod({ id = "Test" }, {}, makeMod(base))
    eq(x.drinks.modify(2001, { reaction = { "KEY_C" } }), true)
    eq(#base.calls, 0)
    eq(x.drinks.get(2001).reaction[1], "KEY_C")

    eq(x.drinks.modify(2001, { alcohol = 4, cards = { [1] = 10 } }), true)
    eq(#base.calls, 1)
    eq(base.calls[1].kind, "modify")
    eq(base.calls[1].patch.alcohol, 4)
    eq(base.calls[1].patch.cards, nil)

    -- partial card maps merge with earlier overrides; defaults are added when applied
    eq(x.drinks.get(2001).cards[1], 10)
    eq(x.drinks.get(2001).cards[2], 20)
    eq(x.drinks.get(2001).cardOverrides[2], nil)
end)

test("drinks-ext: numeric alcohol patch clears a dynamic function", function()
    resetEngine()
    local base = makeBase()
    local x = ext.forMod({ id = "Test" }, {}, makeMod(base))
    assert(x.drinks.add({ id = 2003, name = "Dyn", alcohol = function() return 3 end }))
    eq(x.drinks.get(2003).alcoholDynamic, true)
    assert(x.drinks.modify(2003, { alcohol = 4 }))
    eq(x.drinks.get(2003).alcoholDynamic, nil)
    eq(base.calls[#base.calls].patch.alcohol, 4)
end)

test("drinks-ext: list merges extras by id", function()
    resetEngine()
    local base = makeBase({ list = { { id = 2001, name = "A" }, { id = 10, name = "Water" } } })
    local x = ext.forMod({ id = "Test" }, {}, makeMod(base))
    assert(x.drinks.add({ id = 2001, name = "A", pool = "start", reaction = "R" }))
    local list = x.drinks.list()
    eq(list[1].pool, "start"); eq(list[1].reaction[1], "R")
    eq(list[2].pool, nil)
end)

-- ---------------------------------------------------------------------------------------------
-- lineup event + dynamic ABV + cards
-- ---------------------------------------------------------------------------------------------
local function lineupWorld(opts)
    opts = opts or {}
    local custom = fakeDrink(1001, { Alcohol = 5, DefaultAlcohol = 5, CardWeights = fakeMap() })
    local d1 = fakeDrink(10, { Alcohol = 1 })
    local d2 = fakeDrink(20, { Alcohol = 5 })
    local d3 = fakeDrink(30, { Alcohol = 1 })
    local mg = {
        DrinkDeck = { d1, d2, d3 },
        CurrentTurn = 2,
        FamRules = { { FamSkillItemID = 18 } },
    }
    local pp = {
        GetCurrentGameLevel = function() return 4 end,
        GetCurrentRoundIndex = function() return 7 end,
        IsInChallengeMode = function() return false end,
        GetDifficulty = function() return 0 end,
    }
    local player = { DrinkerStatus = { AlcoholCurrent = 5, AlcoholMax = 20 } }
    local fam = { DrinkerStatus = { AlcoholCurrent = 9, AlcoholMax = 18 } }
    local hooks = {}
    rawset(_G, "RegisterHook", function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1, 2 end)
    rawset(_G, "FindFirstOf", function(cls)
        if cls == "BCS_MainGameSubsystem" then return mg end
        if cls == "BCS_PlayerProgressSubsystem" then return pp end
        if cls == "BCS_Drinker_Player" then return player end
        if cls == "BCS_Drinker_Bartender" then return fam end
        return nil
    end)
    rawset(_G, "FindAllOf", function(cls)
        if cls == "BCS_DrinkDataAsset" then return { d1, d2, d3, custom } end
        if cls == "BCS_MainGameRuleDataAsset" then return opts.ruleAssets or {} end
        return {}
    end)
    return { mg = mg, custom = custom, hooks = hooks, d1 = d1, d2 = d2, d3 = d3 }
end

test("drinks-ext: lineup handlers edit the three ids and dynamic ABV/cards apply", function()
    resetEngine()
    local w = lineupWorld()
    local base = makeBase()
    local x = ext.forMod({ id = "Test" }, {}, makeMod(base))
    assert(x.drinks.add({
        id = 1001, name = "Dynamic", alcohol = function(ctx) return math.floor(ctx.fam.alcohol / 2) end,
        cards = { [1] = 55 }, pool = "start",
    }))

    local seen
    local game = require("api.game")
    local off = game.bus.on("lineup", function(ids, ctx)
        seen = { ids = { ids[1], ids[2], ids[3] }, ctx = ctx }
        ids[3] = 1001
    end, "TestMod")
    local hook = w.hooks["/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck"]
    T.truthy(hook)
    hook.pre({ get = function() return w.mg end })
    off()

    eq(seen.ids[1], 10); eq(seen.ids[2], 20); eq(seen.ids[3], 30)
    eq(seen.ctx.player.alcohol, 5); eq(seen.ctx.player.max, 20)
    eq(seen.ctx.fam.alcohol, 9); eq(seen.ctx.fam.max, 18)
    eq(seen.ctx.level, 4); eq(seen.ctx.round, 7)
    eq(seen.ctx.rules[1], 18)

    eq(w.mg.DrinkDeck[3], w.custom)
    eq(w.custom.Alcohol, 4)             -- floor(9 / 2)
    eq(w.custom.DefaultAlcohol, 4)
    eq(w.custom.CardWeights.data[1], 55)
    eq(w.custom.CardWeights.data[2], 20) -- default retained
    eq(w.custom.CardWeights.data[3], 10)
    eq(x.drinks.lineup()[1], 10); eq(x.drinks.lineup()[3], 1001)

    local info = x.drinks.get(1001)
    eq(info.alcoholDynamic, true)
    eq(info.alcohol, 4) -- reported from the last computed value
    eq(x.drinks.refresh(1001), true)
    eq(x.drinks.refresh(), true)
    local mh = assert(x.drinks.nextModifier({ target = "player", addAbv = 1 }))
    eq(mh.isActive(), true); eq(mh.cancel(), true)
    eq(select(1, x.drinks.nextModifier("bad")), nil)
end)

test("drinks-ext: lineup writeback rejects unknown ids", function()
    resetEngine()
    local w = lineupWorld()
    local game = require("api.game")
    local x = ext.forMod({ id = "Test" }, {}, makeMod(makeBase()))
    ext._installHook()
    local off = game.bus.on("lineup", function(ids) ids[1] = 999999 end, "TestMod")
    w.hooks["/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck"].pre({ get = function() return w.mg end })
    off()
    eq(w.mg.DrinkDeck[1], w.d1) -- unchanged
    eq(x.drinks.lineup()[1], 10)
end)

test("drinks-ext: numeric lineup arrays are written back as ids", function()
    resetEngine()
    local w = lineupWorld()
    w.mg.DrinkDeck = { 10, 20, 30 }
    local game = require("api.game")
    ext.forMod({ id = "Test" }, {}, makeMod(makeBase()))
    ext._installHook()
    local off = game.bus.on("lineup", function(ids) ids[2] = 1001 end, "TestMod")
    w.hooks["/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck"].pre({ get = function() return w.mg end })
    off()
    eq(w.mg.DrinkDeck[2], 1001)
end)

test("drinks-ext: struct lineup entries are edited through DrinkID", function()
    resetEngine()
    local w = lineupWorld()
    w.mg.DrinkDeck = { { DrinkID = 10 }, { DrinkID = 20 }, { DrinkID = 30 } }
    local game = require("api.game")
    ext.forMod({ id = "Test" }, {}, makeMod(makeBase()))
    ext._installHook()
    local off = game.bus.on("lineup", function(ids) ids[2] = 1001 end, "TestMod")
    w.hooks["/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck"].pre({ get = function() return w.mg end })
    off()
    eq(w.mg.DrinkDeck[1].DrinkID, 10)
    eq(w.mg.DrinkDeck[2].DrinkID, 1001)
    eq(w.mg.DrinkDeck[3].DrinkID, 30)
end)

test("drinks-ext: card weights update array-of-struct entries", function()
    resetEngine()
    local w = lineupWorld()
    local arr = {
        { SkillItemID = 1, Weight = 1 },
        { SkillItemID = 2, Weight = 2 },
    }
    function arr:GetArrayNum() return #self end
    function arr:Add() error("TArray.Add must not be used for weight structs") end
    w.custom.CardWeights = arr
    local x = ext.forMod({ id = "Test" }, {}, makeMod(makeBase()))
    assert(x.drinks.add({ id = 1001, name = "Cards", cards = { [1] = 55 } }))
    eq(arr[1].Weight, 55)
    eq(arr[2].Weight, 20) -- default for card 2
end)

test("drinks-ext: post hook re-applies dynamic ABV when the lineup is already built", function()
    resetEngine()
    local w = lineupWorld()
    local base = makeBase()
    local x = ext.forMod({ id = "Test" }, {}, makeMod(base))
    assert(x.drinks.add({ id = 1001, name = "Dynamic", alcohol = function(ctx) return ctx.fam.alcohol - 3 end }))
    -- put the custom drink in the lineup by hand, then change Fam intoxication
    w.mg.DrinkDeck[3] = w.custom
    rawset(_G, "FindFirstOf", (function(orig)
        return function(cls)
            if cls == "BCS_Drinker_Bartender" then return { DrinkerStatus = { AlcoholCurrent = 12, AlcoholMax = 18 } } end
            return orig(cls)
        end
    end)(_G.FindFirstOf))
    w.hooks["/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck"].post({ get = function() return w.mg end })
    eq(w.custom.Alcohol, 9)
end)

test("drinks-ext: probe reports candidate properties", function()
    resetEngine()
    local w = lineupWorld()
    local x = ext.forMod({ id = "Test" }, {}, makeMod(makeBase()))
    w.custom.CardWeights = fakeMap()
    local info = assert(x.drinks.probe(1001))
    eq(info.id, 1001)
    local all = x.drinks.probe()
    T.truthy(all.lineupProps)
    T.truthy(all.rules)
    local foundLineup = false
    for _, e in ipairs(info.lineupProps) do if e.name == "DrinkDeck" and e.found then foundLineup = true end end
    T.truthy(foundLineup)
    local foundCards = false
    for _, e in ipairs(info.cardProps) do if e.name == "CardWeights" and e.found then foundCards = true end end
    T.truthy(foundCards)
end)

-- ---------------------------------------------------------------------------------------------
-- rules helpers
-- ---------------------------------------------------------------------------------------------
test("drinks-ext: freeChanges/changeCost write discovered rule fields", function()
    resetEngine()
    local rule = { DrinkRerollCost = 10, FreeDrinkChangeCount = 1 }
    rawset(_G, "FindAllOf", function(cls) if cls == "BCS_MainGameRuleDataAsset" then return { rule } end return {} end)
    rawset(_G, "FindFirstOf", function() return nil end)
    local base = makeBase()
    local x = ext.forMod({ id = "Test" }, {}, makeMod(base))
    eq(x.rules.set("changeCost", 25), true)
    eq(rule.DrinkRerollCost, 25)
    eq(x.rules.set("freeChanges", 2), true)
    eq(rule.FreeDrinkChangeCount, 2)
    eq(x.rules.get("changeCost"), 25)
    local probe = x.rules.probe()
    local foundCost = false
    for _, e in ipairs(probe.fields.changeCost) do if e.name == "DrinkRerollCost" and e.found then foundCost = true end end
    T.truthy(foundCost)
    -- other names delegate to the base rules
    eq(x.rules.set("initialCoins", 500), true)
    eq(base.rule.set[1], "initialCoins"); eq(base.rule.set[2], 500)
    x.rules.clear("initialCoins"); eq(base.rule.cleared, "initialCoins")
    local names = x.rules.names()
    local hasCost, hasBase = false, false
    for _, n in ipairs(names) do
        if n == "changeCost" then hasCost = true end
        if n == "initialCoins" then hasBase = true end
    end
    T.truthy(hasCost); T.truthy(hasBase)
end)

test("drinks-ext: unknown freeChanges/changeCost fields fail soft with probe hint", function()
    resetEngine()
    rawset(_G, "FindAllOf", function() return {} end)
    rawset(_G, "FindFirstOf", function() return nil end)
    local x = ext.forMod({ id = "Test" }, {}, makeMod(makeBase()))
    local ok, err = x.rules.set("changeCost", 5)
    eq(ok, false)
    T.contains(err, "field not found")
    local v, gerr = x.rules.get("freeChanges")
    eq(v, nil)
    T.contains(gerr, "field not found")
    eq(#T.logs > 0, true)
end)

-- ---------------------------------------------------------------------------------------------
-- D04: Mod.addDrink aliases, AdditionalSkills weights, nextDrinkModifier & automatic cleanup
-- ---------------------------------------------------------------------------------------------
test("drinks-ext: splitDrink accepts abv, weights, and onConsume aliases and rejects conflicts", function()
    resetEngine()
    local fn = function() end
    local core, extra, err = ext.splitDrink({
        id = 2100,
        name = { en = "Alias Brew", ja = "別名" },
        abv = 6,
        weights = { [1] = 40, [2] = 60 },
        onConsume = fn,
    })
    assert(core, err)
    eq(core.alcohol, 6)
    eq(extra.cards[1], 40); eq(extra.cards[2], 60)
    eq(extra.onConsumed, fn)

    local c1, _, e1 = ext.splitDrink({ id = 2101, name = "X", alcohol = 3, abv = 4 })
    eq(c1, nil); T.contains(e1, "alcohol or abv")
    local c2, _, e2 = ext.splitDrink({ id = 2102, name = "X", cards = { [1] = 10 }, weights = { [1] = 20 } })
    eq(c2, nil); T.contains(e2, "cards or weights")
    local c3, _, e3 = ext.splitDrink({ id = 2103, name = "X", onConsume = fn, onConsumed = fn })
    eq(c3, nil); T.contains(e3, "onConsume or onConsumed")
end)

test("drinks-ext: AdditionalSkills card weights apply and restore on automatic cleanup", function()
    resetEngine()
    local skill1 = { Skill = { SkillItemID = 1 }, Weight = 70 }
    local skill2 = { Skill = { SkillItemID = 2 }, Weight = 20 }
    local asset = {
        DrinkID = 2110,
        AdditionalSkills = {
            skill1,
            skill2,
            GetArrayNum = function(self) return #self end,
        },
        GetFullName = function() return "BCS_DrinkDataAsset /Game/Test/DA_2110.DA_2110" end,
    }
    rawset(_G, "FindAllOf", function(cls)
        if cls == "BCS_DrinkDataAsset" then return { asset } end
        return {}
    end)
    rawset(_G, "FindFirstOf", function() return nil end)

    local ownership = require("core.ownership")
    local modInfo = { id = "TestMod", cleanups = {} }
    local x = ext.forMod(modInfo, {}, makeMod(makeBase()))
    local ok, err = x.addDrink({
        id = 2110,
        name = "Weighted",
        abv = 4,
        weights = { [1] = 10, [2] = 90 },
    })
    eq(ok, true, err)
    eq(skill1.Weight, 10)
    eq(skill2.Weight, 90)

    local drained, derr = ownership.drain(modInfo.cleanups)
    eq(drained, true, derr)
    eq(skill1.Weight, 70)
    eq(skill2.Weight, 20)
end)

test("drinks-ext: nextDrinkModifier validation, evaluation order, stacking, targeting, and expiry", function()
    resetEngine()
    local modInfo = { id = "ModA", cleanups = {} }
    local x = ext.forMod(modInfo, {}, makeMod(makeBase()))

    -- validation
    local h0, e0 = x.nextDrinkModifier("bad")
    eq(h0, nil); T.contains(e0, "table")
    local h1, e1 = x.nextDrinkModifier({ addAbv = 2 })
    eq(h1, nil); T.contains(e1, "target")
    local h2, e2 = x.nextDrinkModifier({ target = "player" })
    eq(h2, nil); T.contains(e2, "at least one")
    local h3, e3 = x.nextDrinkModifier({ target = "player", addAbv = 1, expires = "turn", uses = 2 })
    eq(h3, nil); T.contains(e3, "uses")

    -- evaluation order: addAbv -> multAbv -> capAbv -> round/clamp
    local m1 = assert(x.nextDrinkModifier({ target = "player", addAbv = 2 }))
    local m2 = assert(x.nextDrinkModifier({ target = "both", multAbv = 2, capAbv = 12 }))
    local m3 = assert(x.nextDrinkModifier({ target = "player", capAbv = 9, preventPuke = true }))
    T.truthy(m1.isActive() and m2.isActive() and m3.isActive())

    -- base 3: (3 + 2) * 2 = 10 -> min(10, 12, 9) = 9
    local effP, pukeP = ext.evaluateDrinkModifiers(3, "player")
    eq(effP, 9); eq(pukeP, true)
    -- fam only sees m2: 3 * 2 = 6 -> min(6, 12) = 6, preventPuke=false
    local effF, pukeF = ext.evaluateDrinkModifiers(3, "fam")
    eq(effF, 6); eq(pukeF, false)

    -- consuming player drink expires m1 and m3, keeps m2 for fam
    ext.consumeDrinkModifiers("player")
    eq(m1.isActive(), false)
    eq(m3.isActive(), false)
    eq(m2.isActive(), true)

    local effP2, pukeP2 = ext.evaluateDrinkModifiers(3, "player")
    eq(effP2, 3); eq(pukeP2, false)
    local effF2, _ = ext.evaluateDrinkModifiers(3, "fam")
    eq(effF2, 6)

    -- consuming fam drink expires m2
    ext.consumeDrinkModifiers("fam")
    eq(m2.isActive(), false)

    -- turn / battle expiry + manual cancel
    local mt = assert(x.nextDrinkModifier({ target = "player", addAbv = 5, expires = "turn" }))
    local mb = assert(x.nextDrinkModifier({ target = "fam", addAbv = 4, expires = "battle" }))
    local mc = assert(x.nextDrinkModifier({ target = "player", addAbv = 1, uses = 3 }))
    eq(mc.cancel(), true)
    eq(mc.isActive(), false)
    ext.expireModifiers("turn")
    eq(mt.isActive(), false)
    eq(mb.isActive(), true)
    ext.expireModifiers("battle")
    eq(mb.isActive(), false)
end)

test("drinks-ext: nextDrinkModifier Cheer hooks mutate/restore DrinkData.Alcohol and preventPuke", function()
    resetEngine()
    local hooks = {}
    rawset(_G, "RegisterHook", function(path, pre, post)
        hooks[path] = { pre = pre, post = post }
        return 1, 2
    end)

    local drinkData = { DrinkID = 10, Alcohol = 5 }
    local playerStatus = {
        AlcoholCurrent = 12,
        AlcoholMax = 15,
        bBusted = false,
        SetCurrentAlcohol = function(self, v) self.AlcoholCurrent = v end,
    }
    local playerActor = {
        DrinkerStatus = playerStatus,
        GetFullName = function() return "BP_Drinker_Player_C /Game/Test.Drinker_Player" end,
    }
    local glass = {
        SelectedBy = playerActor,
        DrinkData = drinkData,
    }
    rawset(_G, "FindAllOf", function(cls)
        if cls == "BP_Glass_C" then return { glass } end
        return {}
    end)
    rawset(_G, "FindFirstOf", function(cls)
        if cls == "BCS_Drinker_Player" then return playerActor end
        return nil
    end)

    local ownership = require("core.ownership")
    local modInfo = { id = "CheerMod", cleanups = {} }
    local x = ext.forMod(modInfo, {}, makeMod(makeBase()))
    local h = assert(x.nextDrinkModifier({ target = "player", addAbv = 3, preventPuke = true }))
    local cheer = hooks[ext.PATHS.applyDrinkPlayer]
    T.truthy(cheer)

    -- Pre: base 5 + 3 = 8, safeMax = 15 - 1 = 14, headroom = 14 - 12 = 2 -> clamped to 2
    cheer.pre()
    eq(drinkData.Alcohol, 2)
    playerStatus.AlcoholCurrent = playerStatus.AlcoholCurrent + drinkData.Alcohol
    eq(playerStatus.AlcoholCurrent, 14)
    eq(playerStatus.bBusted, false)

    -- Post: restores DrinkData.Alcohol to 5 and consumes modifier
    cheer.post()
    eq(drinkData.Alcohol, 5)
    eq(h.isActive(), false)

    -- automatic cleanup cancels any remaining modifiers
    local h2 = assert(x.nextDrinkModifier({ target = "fam", multAbv = 2, expires = "battle" }))
    eq(h2.isActive(), true)
    eq(ownership.drain(modInfo.cleanups), true)
    eq(h2.isActive(), false)
end)

test("drinks-ext: hideAbv hides and restores Points and Image_67 on board drink widgets", function()
    resetEngine()
    local function fakeVis(initial)
        local w = { vis = initial or 0 }
        function w:GetVisibility() return self.vis end
        function w:SetVisibility(v) self.vis = v end
        return w
    end
    local img = fakeVis(0)
    local pt1 = fakeVis(0)
    local pt2 = fakeVis(3)
    local widget = {
        Image_67 = img,
        Points = { pt1, pt2 },
        ["Current DrinkData"] = { Id = 12 },
    }
    rawset(_G, "FindAllOf", function(cls)
        if cls == "WB_MainGame_Board_Drink_C" then return { widget } end
        return {}
    end)

    local ownership = require("core.ownership")
    local modInfo = { id = "HideAbvMod", cleanups = {} }
    local x = ext.forMod(modInfo, {}, makeMod(makeBase()))
    local tok = assert(x.drinks.hideAbv({ 12 }))
    eq(tok:active(), true)
    eq(img.vis, 1)
    eq(pt1.vis, 1)
    eq(pt2.vis, 1)

    -- Updating target to a non-matching drink id restores previous visibilities
    eq(tok:set({ 99 }), true)
    eq(img.vis, 0)
    eq(pt1.vis, 0)
    eq(pt2.vis, 3)

    -- Setting back to true hides again, then automatic cleanup restores
    eq(tok:set(true), true)
    eq(img.vis, 1)
    eq(ownership.drain(modInfo.cleanups), true)
    eq(tok:active(), false)
    eq(img.vis, 0)
    eq(pt2.vis, 3)
end)

test("drinks-ext: Sinoff Ice -1 ABV applies via SelectedGlassBoth + drink event, handles consecutive shots, guards post-drink, and re-hooks on Blueprint reload", function()
    resetEngine()
    local hooks = {}
    local unregistered = {}
    local nextHookId = 1
    local gameListeners = {}
    local clsAddrMap = {
        ["/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectedGlassBoth.GA_MainGameState_SelectedGlassBoth_C"] = 1001,
        ["/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C"] = 2001,
    }
    rawset(_G, "StaticFindObject", function(path)
        local addr = clsAddrMap[path]
        if addr then
            return { GetAddress = function() return addr end, IsValid = function() return true end }
        end
        return nil
    end)
    rawset(_G, "RegisterHook", function(path, pre, post)
        local pId, poId = nextHookId, nextHookId + 1
        nextHookId = nextHookId + 2
        hooks[path] = { pre = pre, post = post, preId = pId, postId = poId }
        return pId, poId
    end)
    rawset(_G, "UnregisterHook", function(id)
        unregistered[id] = true
        return true
    end)

    local drinkData = { DrinkID = 2001, Alcohol = 4 }
    local playerStatus = {
        AlcoholCurrent = 0,
        AlcoholMax = 15,
        bBusted = false,
        SetCurrentAlcohol = function(self, v) self.AlcoholCurrent = v end,
    }
    local playerActor = {
        DrinkerStatus = playerStatus,
        GetFullName = function() return "BP_Drinker_Player_C /Game/Test.Drinker_Player" end,
    }
    local glass = {
        SelectedBy = playerActor,
        DrinkData = drinkData,
    }
    rawset(_G, "FindAllOf", function(cls)
        if cls == "BP_Glass_C" then return { glass } end
        return {}
    end)
    rawset(_G, "FindFirstOf", function(cls)
        if cls == "BCS_Drinker_Player" then return playerActor end
        return nil
    end)

    local base = makeBase()
    base.on = function(ev, fn)
        gameListeners[ev] = gameListeners[ev] or {}
        gameListeners[ev][#gameListeners[ev] + 1] = fn
        return function() end
    end
    local modInfo = { id = "SinoffTest", cleanups = {} }
    local modObj = makeMod(base)
    local x = ext.forMod(modInfo, {}, modObj)
    ext._installModifierHooks(modObj)

    local sgb = hooks[ext.PATHS.selectedGlassBothActivate]
    local cheerAct = hooks[ext.PATHS.cheerActivate]
    local cheerEnd = hooks[ext.PATHS.cheerEnd]
    local setupDeck = hooks[ext.PATHS.setupDrinkDeck]
    T.truthy(sgb and cheerAct and cheerEnd and setupDeck)
    T.truthy(hooks[ext.PATHS.applyDrinkPlayer])

    -- Turn 1: Sinoff Ice onConsume runs inside "drink" (Apply Drink Player never fires).
    local h1 = assert(x.nextDrinkModifier({ target = "player", addAbv = -1, preventPuke = true }))
    for _, fn in ipairs(gameListeners.drink or {}) do fn({ who = "player" }) end
    eq(h1.isActive(), true, "modifier queued during Turn 1 drink must survive Turn 1")

    -- Post-drink guard: phase("SelectedGlassBoth") right after Turn 1's drink must NOT re-arm on Turn 1's glass.
    drinkData.Alcohol = 4
    for _, fn in ipairs(gameListeners.phase or {}) do fn("SelectedGlassBoth") end
    eq(drinkData.Alcohol, 4, "phase handler must not re-arm on Turn 1's already-consumed glasses")

    -- Turn 2: a fresh SelectedGlassBoth activation resets turnDrinkApplied even WITHOUT SetupDrinkDeck or Cheer:K2_OnEndAbility.
    sgb.pre()
    eq(drinkData.Alcohol, 3, "Turn 2 must receive -1 ABV via SelectedGlassBoth even without SetupDrinkDeck/CheerEnd")

    -- Turn 2 drink event: consecutive Sinoff Ice queues mod #2 BEFORE game_drinks_ext's drink handler.
    local h2 = assert(x.nextDrinkModifier({ target = "player", addAbv = -1, preventPuke = true }))
    for _, fn in ipairs(gameListeners.drink or {}) do fn({ who = "player" }) end
    eq(drinkData.Alcohol, 4, "Turn 2 drink event must restore Alcohol back to 4")
    eq(h1.isActive(), false, "mod #1 must be consumed on Turn 2")
    eq(h2.isActive(), true, "newly queued mod #2 must NOT be consumed on Turn 2")

    -- Turn 3: Cheer:K2_ActivateAbilityFromEvent applies mod #2 (5 -> 4), drink event restores & consumes.
    cheerEnd.post()
    drinkData.Alcohol = 5
    cheerAct.pre()
    eq(drinkData.Alcohol, 4, "Turn 3 must receive -1 ABV via Cheer:K2_ActivateAbilityFromEvent")
    for _, fn in ipairs(gameListeners.drink or {}) do fn({ who = "player" }) end
    eq(drinkData.Alcohol, 5)
    eq(h2.isActive(), false)

    -- Round 2 Blueprint reload: SetupDrinkDeck detects new class addr, unregisters old hooks, re-hooks.
    local oldSgbPreId = sgb.preId
    clsAddrMap["/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectedGlassBoth.GA_MainGameState_SelectedGlassBoth_C"] = 9001
    setupDeck.pre()
    eq(unregistered[oldSgbPreId], true, "stale SelectedGlassBoth hook must be unregistered on Blueprint reload")
    T.truthy(hooks[ext.PATHS.selectedGlassBothActivate].preId ~= oldSgbPreId, "SelectedGlassBoth must be re-hooked")

    -- Round 2 same-address SerialNumber reload via BCS_MainGameSubsystem:Start: re-hooks Cheer/SelectedGlassBoth/Reroll unconditionally.
    local gs = hooks[ext.PATHS.gameStart]
    T.truthy(gs, "BCS_MainGameSubsystem:Start hook must be installed")
    local sgbBeforeStart = hooks[ext.PATHS.selectedGlassBothActivate].preId
    local cheerBeforeStart = hooks[ext.PATHS.cheerActivate].preId
    local rerollHook = hooks[ext.PATHS.reroll]
    T.truthy(rerollHook, "Reroll hook must be installed")
    local rerollBeforeStart = rerollHook.preId
    gs.pre()
    eq(unregistered[sgbBeforeStart], true, "gameStart must unregister SelectedGlassBoth even with same class addr")
    eq(unregistered[cheerBeforeStart], true, "gameStart must unregister Cheer even with same class addr")
    eq(unregistered[rerollBeforeStart], true, "gameStart must unregister Reroll even with same class addr")
    T.truthy(hooks[ext.PATHS.selectedGlassBothActivate].preId ~= sgbBeforeStart, "SelectedGlassBoth must be re-hooked on gameStart")
    T.truthy(hooks[ext.PATHS.cheerActivate].preId ~= cheerBeforeStart, "Cheer must be re-hooked on gameStart")
    T.truthy(hooks[ext.PATHS.reroll].preId ~= rerollBeforeStart, "Reroll must be re-hooked on gameStart")
end)

test("drinks-ext: Round 2 reload works even when startup StaticFindObject returned nil, and selectedGlassesFor uses GlassesOnBoard + addr + reverse select", function()
    resetEngine()
    local hooks = {}
    local unregistered = {}
    local nextHookId = 1
    local gameListeners = {}
    local clsAddrMap = {} -- intentionally empty at startup
    rawset(_G, "StaticFindObject", function(path)
        local addr = clsAddrMap[path]
        if addr then
            return { GetAddress = function() return addr end, IsValid = function() return true end }
        end
        return nil
    end)
    rawset(_G, "RegisterHook", function(path, pre, post)
        local pId, poId = nextHookId, nextHookId + 1
        nextHookId = nextHookId + 2
        hooks[path] = { pre = pre, post = post, preId = pId, postId = poId }
        return pId, poId
    end)
    rawset(_G, "UnregisterHook", function(id)
        unregistered[id] = true
        return true
    end)

    -- Two distinct wrapper tables representing the SAME player UObject (addr 500) and fam (addr 600).
    local playerDrinkData = { DrinkID = 10, Alcohol = 4 }
    local famDrinkData = { DrinkID = 20, Alcohol = 5 }
    local playerStatus = { AlcoholCurrent = 0, AlcoholMax = 15, bBusted = false }
    local playerActor = {
        DrinkerStatus = playerStatus,
        GetAddress = function() return 500 end,
        GetFullName = function() return "BP_Drinker_Player_C /Game/Test.BP_PL0000_C_0" end,
    }
    local playerSelWrapper = {
        GetAddress = function() return 500 end,
        GetFullName = function() return "Object /Game/Test.OtherWrapperP" end,
    }
    local famActor = {
        DrinkerStatus = { AlcoholCurrent = 0, AlcoholMax = 15, bBusted = false },
        GetAddress = function() return 600 end,
        GetFullName = function() return "BP_BT0000_C /Game/Test.BP_BT0000_C_1" end,
    }
    local famSelWrapper = {
        GetAddress = function() return 600 end,
        GetFullName = function() return "Object /Game/Test.OtherWrapperF" end,
    }
    local boardGlasses = {
        { SelectedBy = playerSelWrapper, DrinkData = playerDrinkData },
        { SelectedBy = famSelWrapper, DrinkData = famDrinkData },
        GetArrayNum = function() return 2 end,
    }
    local mg = {
        Player = playerActor,
        Bartender = famActor,
        bIsReverseGlassSelect = false,
        GlassPlacementHandler = { GlassesOnBoard = boardGlasses },
        GetFullName = function() return "BCS_MainGameSubsystem /Game/Test.Live" end,
    }
    rawset(_G, "FindAllOf", function(cls)
        if cls == "BCS_MainGameSubsystem" then return { mg } end
        if cls == "BP_Glass_C" then return {} end -- must NOT rely on FindAllOf("BP_Glass_C") when GlassesOnBoard exists
        return {}
    end)
    rawset(_G, "FindFirstOf", function() return nil end)

    local base = makeBase()
    base.on = function(ev, fn)
        gameListeners[ev] = gameListeners[ev] or {}
        gameListeners[ev][#gameListeners[ev] + 1] = fn
        return function() end
    end
    local modInfo = { id = "BoardMatchTest", cleanups = {} }
    local modObj = makeMod(base)
    local x = ext.forMod(modInfo, {}, modObj)
    ext._installModifierHooks(modObj)

    local sgb = hooks[ext.PATHS.selectedGlassBothActivate]
    local setupDeck = hooks[ext.PATHS.setupDrinkDeck]
    local gs = hooks[ext.PATHS.gameStart]
    T.truthy(sgb and setupDeck and gs)

    -- Normal select: player gets -1 on playerDrinkData via GlassesOnBoard + GetAddress() match.
    local h1 = assert(x.nextDrinkModifier({ target = "player", addAbv = -1 }))
    -- Populate Blueprint class addrs lazily on first Round 1 activation (startup was nil).
    clsAddrMap["/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectedGlassBoth.GA_MainGameState_SelectedGlassBoth_C"] = 1111
    clsAddrMap["/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C"] = 2222
    sgb.pre()
    eq(playerDrinkData.Alcohol, 3, "must match player glass via GlassesOnBoard + GetAddress()")
    eq(famDrinkData.Alcohol, 5, "must not modify fam glass")
    for _, fn in ipairs(gameListeners.drink or {}) do fn({ who = "player" }) end
    eq(playerDrinkData.Alcohol, 4)
    eq(h1.isActive(), false)

    -- Reverse glass select: player modifier must apply to fam-selected glass (the glass the player actually drinks).
    mg.bIsReverseGlassSelect = true
    local h2 = assert(x.nextDrinkModifier({ target = "player", addAbv = -2 }))
    sgb.pre()
    eq(playerDrinkData.Alcohol, 4, "reverse select must not touch fam's glass")
    eq(famDrinkData.Alcohol, 3, "reverse select must modify the glass player drinks (SelectedBy=fam)")
    for _, fn in ipairs(gameListeners.drink or {}) do fn({ who = "player" }) end
    eq(famDrinkData.Alcohol, 5)
    eq(h2.isActive(), false)

    -- Startup was nil, then Round 1 lazily captured 1111, then Round 2 changed to 3333 -> SetupDrinkDeck detects and re-hooks.
    local oldId = sgb.preId
    clsAddrMap["/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectedGlassBoth.GA_MainGameState_SelectedGlassBoth_C"] = 3333
    setupDeck.pre()
    eq(unregistered[oldId], true, "lazy class addr capture must detect Round 2 Blueprint reload")
    T.truthy(hooks[ext.PATHS.selectedGlassBothActivate].preId ~= oldId, "SelectedGlassBoth must be re-hooked")
end)

resetEngine()
