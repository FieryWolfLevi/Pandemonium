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
    local nCards, cardsErr = g.tricks.addFromFile("missing.json")
    T.falsy(nCards); T.contains(tostring(cardsErr), "cannot read")
    local savedFindAll = rawget(_G, "FindAllOf")
    _G.FindAllOf = function() return {} end
    local gave, giveErr = g.tricks.give(999999)
    _G.FindAllOf = savedFindAll
    T.falsy(gave); T.contains(tostring(giveErr), "not found")
    local ok, err = g.drinks.add({ id = 2001, name = "dup is fine for same mod" }); T.truthy(ok)
    local g2 = game.forMod({ id = "Other", dir = dir }, { fs = fs })
    local ok2, err2 = g2.drinks.add({ id = 2001, name = "clash" }); T.falsy(ok2); T.contains(err2, "already used")
    local d, derr = g.loadData("missing.json"); eq(d, nil); T.contains(derr, "cannot read")
    local ok3, e3 = g.rules.set("nope", 1); T.falsy(ok3); T.contains(e3, "unknown rule")
    T.truthy(g.rules.set("initialCoins", 500))
    local ok4 = pcall(g.on, "notAnEvent", function() end); T.falsy(ok4)
    eq(g.state().inGame, false)
end)

test("events: coinsChanged, levelChange and lifeLost are accepted by game.on", function()
    local game = require("api.game")
    local g = game.forMod({ id = "EventNames", dir = "/tmp/events/", enabled = true }, { fs = require("core.fs") })
    for _, name in ipairs({ "coinsChanged", "levelChange", "lifeLost" }) do
        local ok, err = pcall(g.on, name, function() end)
        T.truthy(ok, tostring(err))
    end
    local okCoins, errCoins = pcall(function() return g.on("coinsChanged", function() end) end)
    T.truthy(okCoins, tostring(errCoins))
    local okLevel, errLevel = pcall(function() return g.on("levelChange", function() end) end)
    T.truthy(okLevel, tostring(errLevel))
    local okLife, errLife = pcall(function() return g.on("lifeLost", function() end) end)
    T.truthy(okLife, tostring(errLife))
    local okReroll, errReroll = pcall(function() return g.on("reroll", function() end) end)
    T.truthy(okReroll, tostring(errReroll))
    local okTrick, errTrick = pcall(function() return g.on("trickUsed", function() end) end)
    T.truthy(okTrick, tostring(errTrick))
    T.truthy(not pcall(g.on, "notAnEvent", function() end))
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

test("game: mid-session drink and card realization, header fields, onUse, list visibility and cleanup", function()
    local function makeArray(items)
        local a = { _s = items or {} }
        function a:GetArrayNum() return #self._s end
        function a:Add(v) self._s[#self._s + 1] = v end
        function a:RemoveAt(idx)
            if type(idx) ~= "number" or idx < 0 or idx >= #self._s then return false end
            table.remove(self._s, idx + 1)
            return true
        end
        function a:ForEach(fn) for i, v in ipairs(self._s) do fn(i, v) end end
        return setmetatable(a, {
            __index = function(t, k)
                if type(k) == "number" then return rawget(t, "_s")[k] end
            end,
            __newindex = function(t, k, v)
                if type(k) == "number" then rawget(t, "_s")[k] = v else rawset(t, k, v) end
            end,
            __len = function(t) return #rawget(t, "_s") end,
        })
    end
    local function makeMap()
        local m = { _e = {} }
        function m:Find(k)
            for _, e in ipairs(self._e) do if e.k == k then return e.v end end
            return nil
        end
        function m:Add(k, v)
            for _, e in ipairs(self._e) do if e.k == k then e.v = v; return end end
            self._e[#self._e + 1] = { k = k, v = v }
        end
        function m:Remove(k)
            for i, e in ipairs(self._e) do
                if e.k == k then table.remove(self._e, i); return true end
            end
            return false
        end
        function m:ForEach(fn) for _, e in ipairs(self._e) do fn(e.k, e.v) end end
        function m:GetArrayNum() return #self._e end
        return m
    end

    local nextAddr = 0x1000
    local function obj(full, props)
        nextAddr = nextAddr + 1
        local o = props or {}
        o.IsValid = function() return o._alive ~= false end
        o.GetAddress = function() return nextAddr end
        o.GetFullName = function() return full end
        local short = full:match("([^/%.]+)$") or full
        o.GetName = function() return short end
        o.GetFName = function() return { ToString = function() return short end } end
        o.GetOuter = function() return {} end
        return o
    end
    local function textValue(s) return { text = s, ToString = function(self) return self.text end } end
    local function copyArray(a)
        local items = {}
        for i = 1, a:GetArrayNum() do items[i] = a[i] end
        return makeArray(items)
    end
    local function mkRank(desc, effects)
        return { SkillDescriptionMain = textValue(desc), SkillEffects = makeArray(effects or {}) }
    end
    local function mkSkillData(name, rank)
        local sm = makeMap()
        sm:Add({ get = function() return 0 end }, { get = function() return rank end })
        return { SkillName = textValue(name), RankDataMap = sm, bForceMoveToSelectGlass = true, Icons = makeArray({}) }
    end
    local function mkSkillMap(sd)
        local map = makeMap()
        map:Add({ get = function() return 1 end }, { get = function() return sd end })
        return map
    end
    local function firstMapValue(m)
        local out
        m:ForEach(function(_, v) if out == nil then out = v:get() end end)
        return out
    end
    local function copySkillMap(sd)
        local rmap = makeMap()
        sd.RankDataMap:ForEach(function(k, v)
            local r = v:get()
            local effects = {}
            for i = 1, r.SkillEffects:GetArrayNum() do effects[i] = r.SkillEffects[i] end
            rmap:Add(k, { get = function() return mkRank(r.SkillDescriptionMain.text, effects) end })
        end)
        local copy = { SkillName = textValue(sd.SkillName.text), RankDataMap = rmap,
            bForceMoveToSelectGlass = sd.bForceMoveToSelectGlass, Icons = copyArray(sd.Icons) }
        return copy
    end

    local effect1 = obj("/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/BP_SkillEffect_SelectGlass_CheckGlassAlcohol_C", {})
    local effect2 = obj("/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/BP_SkillEffect_Another_C", {})
    local templateRank = mkRank("Template desc", { effect1, effect2 })
    local templateSd = mkSkillData("Template Name", templateRank)
    local templateSkillMap = mkSkillMap(templateSd)
    local trickTemplate = obj(
        "/Game/Bacchus/Gameplay/MainGame/SkillItem/DA_SkillItemV2_0001.DA_SkillItemV2_0001",
        { SkillItemID = 1, ItemName = textValue("Template Name"), bIsEnabled = true, RandomDrawRate = 1,
          RequiredAlcohol = 0, RankRequiredAlcohol = makeArray({ 0, 10, 20, 30 }),
          SkillDataMap = templateSkillMap })

    local drinkTemplate = obj(
        "/Game/Bacchus/Gameplay/MainGame/Drink/DA_Drink_0010.DA_Drink_0010",
        { DrinkID = 10, DrinkName = textValue("Template Drink"), Description = textValue(""), Alcohol = 5,
          DefaultAlcohol = 5, TP = 1, bIsSpecial = false, bIsEnabled = true,
          AdditionalSkills = makeArray({}) })

    local pp = obj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {})
    pp.DrinkCache = makeMap()
    pp.SkillItemCache = makeMap()
    pp.UnlockedDrinks = makeArray({})
    pp.UnlockedSkillItems = makeArray({})
    pp.IsDrinkUnlocked = function(_, d)
        for i = 1, pp.UnlockedDrinks:GetArrayNum() do
            if pp.UnlockedDrinks[i] == d then return true end
        end
        return false
    end
    pp.UnlockDrink = function(_, d)
        if not pp:IsDrinkUnlocked(d) then pp.UnlockedDrinks:Add(d) end
    end

    local drinkClones, trickClones = {}, {}
    local hooks = {}
    local delayed = {}
    local drinkClass = obj("/Script/Bacchus.BCS_DrinkDataAsset", {})
    local trickClass = obj("/Script/Bacchus.BCS_SkillItemDataAsset", {})
    local env = setmetatable({
        FindAllOf = function(cls)
            if cls == "BCS_DrinkDataAsset" then return { drinkTemplate } end
            if cls == "BCS_SkillItemDataAsset" then return { trickTemplate } end
            return {}
        end,
        FindFirstOf = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return pp end
            return nil
        end,
        StaticFindObject = function(path)
            if path == "/Script/Bacchus.BCS_DrinkDataAsset" then return drinkClass end
            if path == "/Script/Bacchus.BCS_SkillItemDataAsset" then return trickClass end
            return nil
        end,
        StaticConstructObject = function(cls, outer, nameF, _, _, _, _, tmpl)
            local name = type(nameF) == "table" and nameF:ToString() or tostring(nameF)
            if cls == drinkClass then
                local clone = obj("/Game/Bacchus/Gameplay/MainGame/Drink/" .. name .. "." .. name, {
                    DrinkID = tmpl.DrinkID, DrinkName = tmpl.DrinkName, Description = tmpl.Description,
                    Alcohol = tmpl.Alcohol, DefaultAlcohol = tmpl.DefaultAlcohol, TP = tmpl.TP,
                    bIsSpecial = tmpl.bIsSpecial, bIsEnabled = true,
                    AdditionalSkills = copyArray(tmpl.AdditionalSkills),
                })
                clone._outer = outer
                drinkClones[#drinkClones + 1] = clone
                return clone
            elseif cls == trickClass then
                local clone = obj("/Game/Bacchus/Gameplay/MainGame/SkillItem/" .. name .. "." .. name, {
                    SkillItemID = tmpl.SkillItemID, ItemName = tmpl.ItemName, bIsEnabled = true,
                    RandomDrawRate = tmpl.RandomDrawRate, RequiredAlcohol = tmpl.RequiredAlcohol,
                    RankRequiredAlcohol = copyArray(tmpl.RankRequiredAlcohol),
                    SkillDataMap = mkSkillMap(copySkillMap(firstMapValue(tmpl.SkillDataMap))),
                })
                clone._outer = outer
                trickClones[#trickClones + 1] = clone
                return clone
            end
            error("unexpected class")
        end,
        FName = function(s) return s end,
        FText = function(s) return textValue(s) end,
        RegisterHook = function(path, pre, post) hooks[path] = { pre = pre, post = post } end,
        ExecuteWithDelay = function(ms, fn) delayed[#delayed + 1] = { ms = ms, fn = fn } end,
        ExecuteInGameThread = function(fn) fn() end,
    }, { __index = _G })
    local game = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/api/game.lua", "t", env))()
    local cards = require("api.game_cards_ext")
    local ownership = require("core.ownership")

    local mod = { id = "SyncMod", dir = "/tmp/sync/", enabled = true, cleanups = {} }
    local g = game.forMod(mod, {})
    local Mod = { game = g, lang = { current = function() return "en" end, t = function(s) return s end } }
    local ext = cards.forMod(mod, {}, Mod)

    local dOk, dErr = g.drinks.add({ id = 2901, name = "Mid Drink", template = 10, alcohol = 7 })
    T.truthy(dOk, tostring(dErr))
    local drinkClone = drinkClones[1]
    T.truthy(drinkClone, "drink realized synchronously")
    T.truthy(pp.DrinkCache:Find(2901) == drinkClone, "drink stored in live DrinkCache")
    local dInfo = g.drinks.get(2901)
    T.truthy(dInfo, "drinks.get sees the new drink immediately")
    eq(dInfo.id, 2901); eq(dInfo.name, "Mid Drink")
    local listed = 0
    for _, d in ipairs(g.drinks.list()) do if d.id == 2901 then listed = listed + 1 end end
    eq(listed, 1, "drinks.list includes the realized drink")
    local unlocked = false
    for i = 1, pp.UnlockedDrinks:GetArrayNum() do if pp.UnlockedDrinks[i] == drinkClone then unlocked = true end end
    eq(unlocked, true, "unlock=true drink is registered as unlocked")

    local d2Ok = g.drinks.add({ id = 2902, name = "Locked Drink", template = 10, unlock = false })
    T.truthy(d2Ok)
    local drink2 = drinkClones[2]
    T.truthy(pp.DrinkCache:Find(2902) == drink2)
    for i = 1, pp.UnlockedDrinks:GetArrayNum() do
        T.falsy(pp.UnlockedDrinks[i] == drink2, "unlock=false must not enter UnlockedDrinks")
    end

    local usedCtx, useCount = nil, 0
    local cOk, cErr = ext.addCard({
        id = 3101, name = "My Card", template = 1, description = "My desc", unlock = false,
        onUse = function(ctx) useCount = useCount + 1; usedCtx = ctx end,
    })
    T.truthy(cOk, tostring(cErr))
    local trickClone = trickClones[1]
    T.truthy(trickClone, "card realized synchronously")
    T.truthy(pp.SkillItemCache:Find(3101) == trickClone, "card stored in live SkillItemCache")
    eq(trickClone.ItemName:ToString(), "My Card", "ItemName/header uses the custom name")
    local cloneSd = firstMapValue(trickClone.SkillDataMap)
    eq(cloneSd.SkillName:ToString(), "My Card", "SkillDataMap SkillName uses the custom name")
    local cloneRank = firstMapValue(cloneSd.RankDataMap)
    eq(cloneRank.SkillEffects:GetArrayNum(), 0, "template effects neutralized")
    eq(templateRank.SkillEffects:GetArrayNum(), 2, "template asset is untouched")
    eq(templateSd.SkillName:ToString(), "Template Name")
    local listedCard = nil
    for _, t in ipairs(g.tricks.list()) do if t.id == 3101 then listedCard = t end end
    T.truthy(listedCard, "tricks.list includes the registered custom card")
    eq(listedCard.name, "My Card"); eq(listedCard.custom, true)
    local notifyHook = hooks["/Script/Bacchus.BCS_MainGameSubsystem:NotifyTrickUsed"]
    T.truthy(notifyHook and notifyHook.pre, "NotifyTrickUsed hook installed for onUse")
    local selectedHook = hooks["/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:OnSelected_Card"]
    T.truthy(selectedHook and selectedHook.pre, "SelectTrickCard OnSelected_Card hook installed for onUse")
    local menuHook = hooks["/Script/Bacchus.BCS_GameMenuWidget:OpenTrickList"]
    T.truthy(menuHook and menuHook.post, "Drunken Deception menu hook installed")
    notifyHook.pre(nil, { get = function() return trickClone end })
    eq(useCount, 1, "onUse fired through the real trickUsed hook path")
    T.truthy(usedCtx and usedCtx.id == 3101)

    local okClean, cleanErr = ownership.drain(mod.cleanups)
    T.truthy(okClean, tostring(cleanErr))
    eq(drinkClone.bIsEnabled, false); eq(drink2.bIsEnabled, false); eq(trickClone.bIsEnabled, false)
    eq(pp.DrinkCache:Find(2901), nil); eq(pp.DrinkCache:Find(2902), nil)
    eq(pp.SkillItemCache:Find(3101), nil)
    eq(pp.UnlockedDrinks:GetArrayNum(), 0, "unlocked drinks restored")
    eq(pp.UnlockedSkillItems:GetArrayNum(), 0, "unlocked cards restored")
    for _, t in ipairs(g.tricks.list()) do T.falsy(t.id == 3101, "disabled custom card hidden from list") end
end)
