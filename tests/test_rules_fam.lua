-- Tests for api.game_rules_ext (Femme's rules + glass-pick AI). Engine globals are mocked.
local test, eq = T.test, T.eq

local function freshModule()
    package.loaded["api.game_rules_ext"] = nil
    return require("api.game_rules_ext")
end

local function fakeText(s)
    local t = { text = s }
    function t:ToString() return self.text end
    function t:GetText() return fakeText(self.text) end
    return t
end

local function fakeObject(data)
    data = data or {}
    local o = { _data = data }
    return setmetatable(o, {
        __index = function(t, k)
            local d = rawget(t, "_data")
            local v = d[k]
            if v ~= nil then return v end
            if k == "IsValid" then return function() return true end end
            if k == "GetFullName" then return function() return d._full or ("Fake /" .. tostring(d._name or "Obj")) end end
            if k == "GetName" then return function() return d._name or "Obj" end end
            if k == "GetOuter" then return function() return d._outer end end
            if k == "GetClass" then return function() return d._class end end
            if k == "GetAddress" then return function() return t end end
            if k == "GetFName" then return function() return d._name or "Obj" end end
            return nil
        end,
        __newindex = function(t, k, v) rawget(t, "_data")[k] = v end,
        __tostring = function(t) return rawget(t, "_data")._full or "Fake" end,
    })
end

local function fakeArray(items)
    local store = {}
    for i, v in ipairs(items or {}) do store[i] = v end
    return setmetatable({}, {
        __index = function(_, k)
            if type(k) == "number" then return store[k] end
            if k == "GetArrayNum" then return function() return #store end end
            if k == "ForEach" then
                return function(_, fn) for i = 1, #store do fn(i, store[i]) end end
            end
            if k == "Add" then return function(_, v) store[#store + 1] = v end end
            if k == "RemoveAt" then
                return function(_, idx)
                    if type(idx) ~= "number" or idx < 0 or idx >= #store then return false end
                    table.remove(store, idx + 1)
                    return true
                end
            end
            return nil -- Find / Contains are deliberately absent
        end,
        __newindex = function(_, k, v) if type(k) == "number" then store[k] = v end end,
        __len = function() return #store end,
    })
end

local function fakeMap(entries)
    local list = {}
    for _, pair in ipairs(entries) do list[#list + 1] = { key = pair[1], value = pair[2] } end
    return setmetatable({}, {
        __index = function(_, k)
            if k == "Find" then
                return function(_, key)
                    for _, e in ipairs(list) do
                        if e.key == key then return { get = function() return e.value end } end
                    end
                    return nil
                end
            end
            if k == "GetArrayNum" then return function() return #list end end
            if k == "ForEach" then
                return function(_, fn)
                    for _, e in ipairs(list) do fn(e.key, { get = function() return e.value end }) end
                end
            end
            if k == "Add" then
                return function(_, key, value)
                    for _, e in ipairs(list) do if e.key == key then e.value = value; return end end
                    list[#list + 1] = { key = key, value = value }
                end
            end
            return nil
        end,
    })
end

local NAMES = {
    [1] = "Double", [2] = "Triple", [3] = "Water Chaser", [4] = "Hellspirytus",
    [5] = "Inferno Seven", [6] = "Astaquila", [7] = "Chaos Trick", [8] = "Sudden Death",
    [9] = "Brain Fog", [11] = "Armageddon", [12] = "Limit", [13] = "Demon's Decree",
    [14] = "Last Call", [15] = "Hangover", [16] = "Blind Shuffle", [17] = "Femme's Blessing",
    [18] = "Prohibition", [19] = "Trick Tax",
}

local function setup(opts)
    opts = opts or {}
    local ctx = { hooks = {}, notifiers = {}, hookAttempts = {}, getFunctionsCalls = 0, subsystemLookups = 0 }
    local ruleClass = fakeObject({ _name = "BCS_FamSkillItemDataAsset" })
    local subsystemClass = fakeObject({ _name = "BCS_MainGameSubsystem", _class = fakeObject({ _name = "Class" }) })
    ctx.subsystemClass = subsystemClass
    local defaultFunctions = {
        "SuggestChangeRules", "ChangeFamRule", "ApplyFamRule", "SetFamRule", "SelectFamRule", "SetupFamRule",
    }
    ctx.subsystemFunctions = opts.subsystemFunctions or defaultFunctions
    local rules = {}
    for id, name in pairs(NAMES) do
        rules[id] = fakeObject({
            _class = ruleClass,
            _name = "DA_FamSkillItem_" .. string.format("%04d", id),
            _full = "/Game/Bacchus/Gameplay/MainGame/FamSkill/DA_FamSkillItem_" .. string.format("%04d", id)
                .. ".DA_FamSkillItem_" .. string.format("%04d", id),
            FamSkillItemID = id,
            RuleName = fakeText(name),
            RuleDescription = fakeText("description " .. id),
            Category = "base",
        })
    end
    ctx.rules = rules
    local p1 = fakeArray({ rules[1], rules[3], rules[4], rules[5], rules[7] })
    local p2 = fakeArray({ rules[1], rules[3], rules[5], rules[7], rules[8], rules[9], rules[19] })
    local p3 = fakeArray({ rules[2], rules[5], rules[6], rules[7], rules[8], rules[9], rules[11] })
    local p4 = fakeArray({ rules[2], rules[5], rules[6], rules[7], rules[8], rules[9], rules[11], rules[15], rules[16], rules[17] })
    local p5 = opts.mapPool and fakeMap({ { 1, rules[1] }, { 3, rules[3] } }) or p4
    ctx.pools = { p1, p2, p3, p4, p5 }
    local levels = {}
    for level = 1, 5 do
        local prop = (level == 1 and "FamSkillItems") or (level == 2 and "FamRuleItems")
            or (level == 3 and "Rules") or "FamSkillItemList"
        levels[level] = fakeObject({
            _name = "DA_GameLevel_" .. string.format("%02d", level),
            _full = "/Game/Bacchus/Gameplay/MainGame/GameLevel/DA_GameLevel_" .. string.format("%02d", level)
                .. ".DA_GameLevel_" .. string.format("%02d", level),
            [prop] = ctx.pools[level],
        })
    end
    ctx.levels = levels

    local mg = fakeObject({
        _name = "BCS_MainGameSubsystem",
        CurrentTurn = 3,
        FamRuleGauge = 2,
        CurrentFamRules = fakeArray({ rules[1] }),
        AddFamRule = function(self, asset)
            ctx.triggered = asset
            rawget(self, "_data").CurrentFamRules = fakeArray({ asset })
        end,
        SelectGlassBartender = function(_, glass) ctx.pickedGlass = glass end,
    })
    local pp = fakeObject({
        _name = "BCS_PlayerProgressSubsystem",
        GetCurrentGameLevel = function() return 3 end,
        GetCurrentRoundIndex = function() return 2 end,
    })
    local fam = fakeObject({
        _name = "BCS_Drinker_Bartender",
        DrinkerStatus = fakeObject({ AlcoholCurrent = 7, AlcoholMax = 10 }),
    })
    local glasses = {
        fakeObject({ _name = "Glass_A", DrinkID = 10, Alcohol = 5, CanSelect = function() return true end }),
        fakeObject({ _name = "Glass_B", DrinkID = 20, Alcohol = 9, CanSelect = function() return true end }),
    }
    ctx.mg, ctx.pp, ctx.fam, ctx.glasses = mg, pp, fam, glasses

    _G.FText = fakeText
    _G.FName = function(s) return s end
    _G.FindAllOf = function(cls)
        if cls == "BCS_FamSkillItemDataAsset" then
            local out = {}
            for _, id in ipairs({ 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19 }) do
                out[#out + 1] = rules[id]
            end
            return out
        end
        if cls == "BCS_GameLevelDataAsset" then
            return { levels[1], levels[2], levels[3], levels[4], levels[5] }
        end
        if cls == "BP_Glass_C" then return glasses end
        return {}
    end
    _G.FindFirstOf = function(cls)
        if cls == "BCS_MainGameSubsystem" then return mg end
        if cls == "BCS_PlayerProgressSubsystem" then return pp end
        if cls == "BCS_Drinker_Bartender" then return fam end
        return nil
    end
    _G.StaticFindObject = function(path)
        if path == "/Script/Bacchus.BCS_MainGameSubsystem" then
            ctx.subsystemLookups = ctx.subsystemLookups + 1
            if ctx.subsystemClass == false then return nil end
            return subsystemClass
        end
        if path:find("FamSkill", 1, true) then return ruleClass end
        return nil
    end
    _G.GetObjectFunctions = function(obj)
        ctx.getFunctionsCalls = ctx.getFunctionsCalls + 1
        if obj == subsystemClass and ctx.subsystemFunctions ~= false then
            return ctx.subsystemFunctions
        end
        return {}
    end
    _G.StaticConstructObject = function(cls, outer, name, _, _, _, _, tmpl)
        local data = {}
        for k, v in pairs(rawget(tmpl, "_data")) do data[k] = v end
        data._class, data._outer, data._name = cls, outer, tostring(name)
        data._full = "/Game/Test/PNDM/" .. tostring(name) .. "." .. tostring(name)
        ctx.created = fakeObject(data)
        return ctx.created
    end
    _G.LoadAsset = function() return nil end
    _G.RegisterHook = function(path, pre, post)
        ctx.hookAttempts[#ctx.hookAttempts + 1] = path
        ctx.hooks[path] = { pre = pre, post = post }
        return #ctx.hooks, #ctx.hooks
    end
    _G.NotifyOnNewObject = function(cls, fn)
        ctx.notifiers[cls] = fn
        return #ctx.notifiers
    end
    _G.ExecuteInGameThread = function(fn) return fn() end
    _G.ExecuteWithDelay = function(_, fn) return fn() end
    ctx.Mod = { game = nil }
    ctx.modInfo = { id = "RulesMod", dir = "/tmp/rules/", enabled = true }
    return ctx
end

local function apiFor(ctx)
    local mod = freshModule()
    ctx.api = mod.forMod(ctx.modInfo, {}, ctx.Mod)
    return mod, ctx.api
end

local function findRule(list, id)
    for _, r in ipairs(list) do if r.id == id then return r end end
end

test("famRules definitions: name/id/levels/template/callbacks", function()
    local M = freshModule()
    local d = assert(M.normalizeAdd({ id = 1001, name = "My Rule" }))
    eq(d.template, 1)
    eq(table.concat(d.levels, ","), "3,4,5")
    local d2 = assert(M.normalizeAdd({ id = 1002, name = "R", levels = { 5, 3, 3 }, template = 18 }))
    eq(table.concat(d2.levels, ","), "3,5")
    local _, e1 = M.normalizeAdd({ id = 50, name = "x" }); T.contains(e1, "out of range")
    local _, e2 = M.normalizeAdd({ id = 1001 }); T.contains(e2, "name")
    local _, e3 = M.normalizeAdd({ id = 1001, name = "x", levels = { 6 } }); T.contains(e3, "1..5")
    local _, e4 = M.normalizeAdd({ id = 1001, name = "x", onApply = 1 }); T.contains(e4, "onApply")
    local _, e5 = M.normalizeAdd({ id = 1001, name = "x", template = "1" }); T.contains(e5, "template")
    local ok = assert(M.normalizeAdd({ id = 1001, name = "x", onApply = function() end }))
    eq(type(ok.onApply), "function")
end)

test("famRules pool specs: set, add, remove and validation", function()
    local M = freshModule()
    local set = assert(M.normalizePoolSpec({ 1, 3, 3 }))
    eq(table.concat(set.set, ","), "1,3")
    local patch = assert(M.normalizePoolSpec({ add = { 18 }, remove = { 1 } }))
    eq(table.concat(patch.add, ","), "18")
    eq(table.concat(patch.remove, ","), "1")
    eq(table.concat(M.mergeIds({ 1, 3, 4 }, patch), ","), "3,4,18")
    eq(table.concat(M.mergeIds({ 1, 3 }, set), ","), "1,3")
    local _, e1 = M.normalizePoolSpec({ add = { "x" } }); T.contains(e1, "positive integer")
    local _, e2 = M.normalizePoolSpec("nope"); T.contains(e2, "list of ids")
end)

test("famRules works offline with the built-in names", function()
    _G.FindAllOf, _G.FindFirstOf, _G.RegisterHook, _G.LoadAsset = nil, nil, nil, nil
    local M = freshModule()
    local ext = M.forMod({ id = "Offline", dir = "/tmp/offline/", enabled = true }, {}, {})
    local list = ext.famRules.list()
    eq(#list, 18)
    eq(list[1].name, "Double"); eq(list[1].loaded, false); eq(list[1].custom, false)
    local ids, err = ext.famRules.pool(1)
    eq(ids, nil); T.contains(err, "not found")
    local st = assert(ext.fam.state())
    eq(#st.rules, 0)
    T.truthy(#ext.famRules.builtin >= 18)
    eq(ext.famRules.events[1], "ruleChanged")
end)

test("famRules list/get/pool read the mocked assets", function()
    local ctx = setup()
    local _, api = apiFor(ctx)
    local list = api.famRules.list()
    eq(#list, 18)
    eq(list[1].id, 1); eq(list[1].name, "Double"); eq(list[1].custom, false); eq(list[1].loaded, true)
    eq(findRule(list, 11).name, "Armageddon")
    T.falsy(findRule(list, 10))
    eq(api.famRules.get(18).name, "Prohibition")
    local missing, err = api.famRules.get(10)
    eq(missing, nil); T.contains(err, "unknown rule")
    eq(table.concat(api.famRules.pool(1), ","), "1,3,4,5,7")
    eq(table.concat(api.famRules.get(5).levels, ","), "1,2,3,4,5")
    eq(table.concat(api.famRules.get(1).levels, ","), "1,2")
end)

test("famRules pool patch and setPool write the level pool", function()
    local ctx = setup()
    local _, api = apiFor(ctx)
    local ids = assert(api.famRules.pool(1, { add = { 18 }, remove = { 1 } }))
    eq(table.concat(ids, ","), "3,4,5,7,18")
    eq(table.concat(api.famRules.pool(1), ","), "3,4,5,7,18")
    T.truthy(api.famRules.setPool(2, { 2, 3 }))
    eq(table.concat(api.famRules.pool(2), ","), "2,3")
    T.truthy(api.famRules.setPool(1, { 18 }))
    eq(table.concat(api.famRules.pool(1), ","), "18")
    local ok, err = api.famRules.setPool(9, { 1 })
    T.falsy(ok); T.contains(err, "1..5")
end)

test("famRules pool patch works on a map container", function()
    local ctx = setup({ mapPool = true })
    local _, api = apiFor(ctx)
    eq(table.concat(api.famRules.pool(5), ","), "1,3")
    eq(table.concat(api.famRules.pool(5, { add = { 18 } }), ","), "1,3,18")
    eq(table.concat(api.famRules.pool(5, { remove = { 1 } }), ","), "3,18")
    -- pools that store plain integer ids are supported too
    ctx.levels[4]._data.FamSkillItemList = fakeArray({ 1, 3 })
    eq(table.concat(api.famRules.pool(4, { add = { 18 } }), ","), "1,3,18")
end)

test("famRules add clones a template, sets text and joins the pools", function()
    local ctx = setup()
    local mod, api = apiFor(ctx)
    local ok, err = api.famRules.add({
        id = 1001, name = "Custom Rule", description = "desc", category = "mod",
        levels = { 3, 4, 5 }, template = 1,
    })
    T.truthy(ok, tostring(err))
    T.truthy(ctx.created, "clone created")
    eq(ctx.created._data.FamSkillItemID, 1001)
    eq(ctx.created._data.RuleName:ToString(), "Custom Rule")
    eq(ctx.created._data.RuleDescription:ToString(), "desc")
    eq(ctx.created._data.Category, "mod")
    local got = assert(api.famRules.get(1001))
    eq(got.name, "Custom Rule"); eq(got.custom, true); eq(got.loaded, true)
    eq(table.concat(got.levels, ","), "3,4,5")
    local inPool = false
    for _, id in ipairs(api.famRules.pool(3)) do if id == 1001 then inPool = true end end
    T.truthy(inPool, "custom rule in level 3 pool")
    local other = mod.forMod({ id = "Other", dir = "/tmp/other/", enabled = true }, {}, ctx.Mod)
    local bad, berr = other.famRules.add({ id = 1001, name = "Clash" })
    T.falsy(bad); T.contains(berr, "already used")
end)

test("famRules struct pools: add writes struct fields, preserves existing entries, cleanup removes via RemoveAt", function()
    local ctx = setup()
    local structs = {
        { SkillItem = ctx.rules[1], Weight = 5.5, WeightScaling = 2, ChangeCost = 3 },
        { SkillItem = ctx.rules[3], Weight = 7, WeightScaling = 1, ChangeCost = 4 },
    }
    local array = fakeArray(structs)
    ctx.levels[1]._data.FamSkillItems = array
    local _, api = apiFor(ctx)
    eq(table.concat(api.famRules.pool(1), ","), "1,3")
    local ok, err = api.famRules.add({
        id = 1001, name = "Struct Rule", description = "desc", levels = { 1 }, template = 1,
    })
    T.truthy(ok, tostring(err))
    T.truthy(ctx.created)
    eq(table.concat(api.famRules.pool(1), ","), "1,3,1001")
    local store = array._s
    if not store then
        -- fakeArray keeps its backing store private; inspect through indexing
        store = { array[1], array[2], array[3] }
    end
    eq(store[1], structs[1])
    eq(store[2], structs[2])
    eq(store[1].Weight, 5.5); eq(store[2].Weight, 7)
    local added = store[3] or array[3]
    T.truthy(added and type(added) == "table", "appended entry is a struct table")
    eq(added.SkillItem, ctx.created)
    eq(added.Weight, 1); eq(added.WeightScaling, 0); eq(added.ChangeCost, 0)
    local clean, cerr = require("core.ownership").drain(ctx.modInfo.cleanups)
    T.truthy(clean, tostring(cerr))
    eq(table.concat(api.famRules.pool(1), ","), "1,3")
    eq(array:GetArrayNum(), 2)
    eq(array[1], structs[1]); eq(array[2], structs[2])
    eq(ctx.created._data.bIsEnabled, false)
end)

test("famRules callbacks and ruleChanged fire from the Start/turn hooks", function()
    local ctx = setup()
    local _, api = apiFor(ctx)
    local seen = {}
    api.famRules.on("ruleChanged", function(ev) seen[#seen + 1] = ev end)
    local start = ctx.hooks["/Script/Bacchus.BCS_MainGameSubsystem:Start"]
    local turn = ctx.hooks["/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck"]
    T.truthy(start and start.post); T.truthy(turn and turn.post)
    start.post()
    eq(#seen, 1); eq(seen[1].initial, true); eq(table.concat(seen[1].added, ","), "1")
    eq(table.concat(api.fam.state().rules, ","), "1")
    eq(api.fam.state().alcohol, 7); eq(api.fam.state().max, 10)
    eq(api.fam.state().gauge, 2)

    local applied, removed, turns = 0, 0, 0
    T.truthy(api.famRules.add({
        id = 1002, name = "Counter", levels = { 5 }, template = 1,
        onApply = function(c) applied = applied + 1; eq(c.id, 1002) end,
        onTurn = function() turns = turns + 1 end,
        onRemove = function() removed = removed + 1 end,
    }))
    ctx.mg.CurrentFamRules = fakeArray({ ctx.created })
    turn.post()
    eq(#seen, 2); eq(table.concat(seen[2].added, ","), "1002")
    eq(applied, 1)
    eq(turns, 1) -- onApply and onTurn both run on the turn a rule becomes active
    turn.post()
    eq(turns, 2)
    ctx.mg.CurrentFamRules = fakeArray({ ctx.rules[1] })
    turn.post()
    eq(removed, 1)
end)

test("famRules validates cadence intervals and requires a trigger callback", function()
    local M = freshModule()
    local def = { id = 1001, name = "Cadence", onTrigger = function() end }
    for _, field in ipairs({ "everyGlasses", "everyTurns", "everyRounds" }) do
        for _, value in ipairs({ 0, -1, 1.5, math.huge, 0 / 0, "2", false }) do
            def[field] = value
            local _, err = M.normalizeAdd(def)
            T.contains(err, field)
        end
        def[field] = 2
        eq(assert(M.normalizeAdd(def))[field], 2)
        def[field] = nil
    end
    local _, err = M.normalizeAdd(def)
    T.contains(err, "interval")
    def.onTrigger, def.everyTurns = nil, 2
    local _, missingCallback = M.normalizeAdd(def)
    T.contains(missingCallback, "onTrigger")
end)

test("famRules cadence counts Femme Drink calls, distinct turns, and round starts", function()
    local ctx = setup()
    local game = require("api.game_events").new()
    local run = require("api.game_events").new()
    ctx.Mod.game = { on = game.on }
    ctx.Mod.run = { onReset = function(fn) return run.on("reset", fn) end }
    local _, api = apiFor(ctx)
    local hits = {}
    assert(api.famRules.add({
        id = 1001, name = "Cadence", everyGlasses = 2, everyTurns = 2, everyRounds = 2,
        onTrigger = function(c)
            hits[#hits + 1] = { c.trigger, c.count, c.id, c.rules[1] }
        end,
    }))
    ctx.mg.CurrentFamRules = fakeArray({ ctx.created })
    local function expect(index, kind, count)
        eq(table.concat(hits[index], ","), table.concat({ kind, count, 1001, 1001 }, ","))
    end

    game.emit("drink", { who = "fam", drinks = {} }) -- before a round is observed
    game.emit("roundChange", 0)
    game.emit("turnStart", { level = 1, round = 0, turn = 0 })
    game.emit("gameStart", { level = 1, round = 0, turn = 0 }) -- Start post can follow deck setup
    game.emit("turnStart", { level = 1, round = 0, turn = 0 }) -- repeated deck setup
    game.emit("drink", { who = "player", drinks = { {}, {} } })
    game.emit("drink", { who = "fam", drinks = { {}, {} } })
    eq(#hits, 0)
    game.emit("drink", { who = "fam", drinks = {} })
    game.emit("turnStart", { level = 1, round = 0, turn = 1 })
    expect(1, "glasses", 2)
    expect(2, "turns", 2)

    game.emit("drink", { who = "fam" }) -- partial glass interval in round 0
    game.emit("roundChange", 1)
    game.emit("drink", { who = "fam" }) -- between the setter and the new round
    game.emit("gameStart", { level = 1, round = 1 })
    game.emit("roundChange", 1) -- duplicate notification
    game.emit("turnStart", { level = 1, round = 1, turn = 0 })
    game.emit("drink", { who = "fam" })
    expect(3, "rounds", 2)
    eq(#hits, 3)
    game.emit("drink", { who = "fam" })
    expect(4, "glasses", 2)

    ctx.mg.CurrentFamRules = fakeArray({ ctx.rules[1] })
    game.emit("turnStart", { level = 1, round = 1, turn = 1 })
    eq(#hits, 4) -- thresholds require the rule to be active at that moment
    ctx.mg.CurrentFamRules = fakeArray({ ctx.created })
    game.emit("gameStart", { level = 2, round = 1 }) -- same round index, different Story Level
    game.emit("gameStart", { level = 2, round = 2 })
    expect(5, "rounds", 4)

    run.emit("reset", { reason = "newGame" })
    game.emit("gameStart", { level = 1, round = 0 })
    eq(#hits, 5)
    game.emit("gameStart", { level = 1, round = 1 })
    expect(6, "rounds", 2)
end)

test("famRules cadence isolates callback errors and unsubscribes on replacement and cleanup", function()
    local ctx = setup()
    local game = require("api.game_events").new()
    local run = require("api.game_events").new()
    ctx.Mod.game = { on = game.on }
    ctx.Mod.run = { onReset = function(fn) return run.on("reset", fn) end }
    local _, api = apiFor(ctx)
    local calls = 0
    local def = {
        id = 1001, name = "Cadence", everyGlasses = 1,
        onTrigger = function() calls = calls + 1; error("cadence callback failure") end,
    }
    assert(api.famRules.add(def))
    assert(api.famRules.add(def))
    eq(game.count("drink"), 1)
    eq(run.count("reset"), 1)
    ctx.mg.CurrentFamRules = fakeArray({ ctx.created })
    game.emit("gameStart", { level = 1, round = 0 })
    game.emit("drink", { who = "fam" })
    game.emit("drink", { who = "fam" })
    eq(calls, 2)
    ctx.modInfo.enabled = false
    game.emit("drink", { who = "fam" })
    eq(calls, 2)
    for _, clean in ipairs(ctx.modInfo.cleanups) do clean() end
    for _, name in ipairs({ "drink", "turnStart", "gameStart", "roundChange" }) do eq(game.count(name), 0) end
    eq(run.count("reset"), 0)
end)

test("famRules cadence rolls back incomplete subscriptions", function()
    local ctx = setup()
    local game = require("api.game_events").new()
    ctx.Mod.game = { on = game.on }
    ctx.Mod.run = { onReset = function() error("reset event unavailable") end }
    local _, api = apiFor(ctx)
    local ok, err = api.famRules.add({ id = 1001, name = "Cadence", everyTurns = 1, onTrigger = function() end })
    eq(ok, false)
    T.contains(err, "onReset")
    for _, name in ipairs({ "drink", "turnStart", "gameStart", "roundChange" }) do eq(game.count(name), 0) end
    eq(ctx.created, nil)
end)

test("famRules trigger calls the best-effort subsystem function", function()
    local ctx = setup()
    local _, api = apiFor(ctx)
    local ok, err = api.famRules.trigger(1)
    T.truthy(ok, tostring(err))
    eq(ctx.triggered, ctx.rules[1])
end)

test("fam.onPick receives glasses and selects the returned index", function()
    local ctx = setup()
    local _, api = apiFor(ctx)
    local got
    local off = api.fam.onPick(function(glasses)
        got = glasses
        eq(#glasses, 2)
        eq(glasses[1].index, 1); eq(glasses[1].DrinkID, 10)
        eq(glasses[2].selectable, true)
        return 2
    end)
    local path = "/Script/Bacchus.BCS_MainGameSubsystem:GA_MainGameState_SelectGlassBartender"
    T.truthy(ctx.hooks[path], "pick hook registered")
    ctx.hooks[path].post()
    eq(got[2].obj, ctx.glasses[2])
    eq(ctx.pickedGlass, ctx.glasses[2])
    eq(api.fam.state().lastPick.index, 2)
    T.truthy(off())
end)

test("famRules.on passes non-rule events to Mod.game.on", function()
    local ctx = setup()
    local seen = 0
    ctx.Mod.game = { events = { "turnStart" }, on = function(name, fn) T.eq(name, "turnStart"); seen = seen + 1; return fn end }
    local _, api = apiFor(ctx)
    local fn = function() end
    eq(api.famRules.on("turnStart", fn), fn)
    eq(seen, 1)
    local ok = pcall(api.famRules.on, "nope", fn)
    T.falsy(ok)
end)

test("famRules normalizeAdd validates D8 options", function()
    local m = freshModule()
    local d, err = m.normalizeAdd({
        id = 1200,
        name = "D8 Rule",
        rerolls = 2,
        hiddenAbvs = { 1, 2, 1 },
        excludeFromChaosTrick = true,
        challengeMultiplier = 1.5,
    })
    T.truthy(d, tostring(err))
    eq(d.rerolls, 2)
    eq(#d.hiddenAbvs, 2)
    eq(d.excludeFromChaosTrick, true)
    eq(d.challengeMultipliers.coinGain, 1.5)
    eq(d.challengeMultipliers.famCoinGain, 1.5)

    local bad1 = select(2, m.normalizeAdd({ id = 1201, name = "Bad", rerolls = -1 }))
    T.contains(bad1, "rerolls")
    local bad2 = select(2, m.normalizeAdd({ id = 1202, name = "Bad", challengeMultiplier = 2, challengeBonusMul = 3 }))
    T.contains(bad2, "both")
    local bad3 = select(2, m.normalizeAdd({ id = 1203, name = "Bad", challengeMultipliers = { nope = 1 } }))
    T.contains(bad3, "unknown key")
end)

test("famRules D8 effects wire hiddenAbv, chaos exclusion, challenge multipliers, and rerolls", function()
    local ctx = setup()
    local hiddenCalls, chaosCalls, ruleSets, ruleClears = {}, {}, {}, {}
    local isChallenge = true
    local hookRegistry = {}
    ctx.Mod.hook = function(path, cbs)
        hookRegistry[path] = cbs
        return function() hookRegistry[path] = nil end
    end
    ctx.Mod.game = {
        state = function() return { challenge = isChallenge } end,
        drinks = {
            hideAbv = function(target)
                local tok = { target = target, cleared = false }
                function tok:clear() self.cleared = true end
                hiddenCalls[#hiddenCalls + 1] = tok
                return tok
            end,
        },
        rules = {
            set = function(k, v) ruleSets[k] = v end,
            clear = function(k) ruleClears[k] = true; ruleSets[k] = nil end,
        },
    }
    ctx.Mod.battle = {
        excludeFromChaosTrick = function(spec)
            local tok = { spec = spec, cleared = false }
            function tok:clear() self.cleared = true end
            chaosCalls[#chaosCalls + 1] = tok
            return tok
        end,
    }

    local _, api = apiFor(ctx)
    ctx.mg.CurrentFamRules = fakeArray({ 1250 })
    local ok, err = api.famRules.add({
        id = 1250,
        name = "High Stakes",
        rerolls = 2,
        hiddenAbvs = true,
        excludeFromChaosTrick = { 10, 20 },
        challengeMultipliers = { coinGain = 2.0, coinCost = 0.5 },
    })
    T.truthy(ok, tostring(err))
    eq(#hiddenCalls, 1)
    eq(hiddenCalls[1].target, true)
    eq(#chaosCalls, 1)
    eq(ruleSets.coinGainMultiplier, 2.0)
    eq(ruleSets.coinCostMultiplier, 0.5)

    -- Reroll hook returns 0 while RerollCount < 2
    local rerollHook = hookRegistry["/Script/Bacchus.BCS_MainGameSubsystem:GetRerollCost"]
    T.truthy(rerollHook, "reroll hook registered")
    local ret
    rerollHook.post(ctx.mg, 1, { setReturn = function(_, v) ret = v end })
    eq(ret, 0)
    ret = nil
    rerollHook.post(ctx.mg, 2, { setReturn = function(_, v) ret = v end })
    eq(ret, nil)

    -- Deactivating the rule clears tokens and challenge multipliers
    ctx.mg.CurrentFamRules = fakeArray({})
    ctx.hooks["/Script/Bacchus.BCS_MainGameSubsystem:SuggestChangeRules"].post()
    eq(hiddenCalls[1].cleared, true)
    eq(chaosCalls[1].cleared, true)
    eq(ruleClears.coinGainMultiplier, true)
    eq(ruleClears.coinCostMultiplier, true)
end)

local function captureLog(fn)
    local log = require("core.log")
    local saved = log.sink
    local lines = {}
    log.sink = function(line) lines[#lines + 1] = line end
    local ok, err = pcall(fn)
    log.sink = saved
    if not ok then error(err, 0) end
    return lines
end

test("famRules startup probe skips all absent rule-hook candidates quietly and probes once", function()
    local ctx = setup({ subsystemFunctions = {} })
    local mod, api = apiFor(ctx)
    local lines = captureLog(function()
        api.famRules.list()
        api.famRules.list()
    end)
    local probe = mod.lastRuleHookProbe
    T.truthy(probe)
    eq(probe.total, 6); eq(probe.present, 0); eq(probe.registered, 0); eq(probe.discovery, true)
    eq(ctx.subsystemLookups, 1, "class function discovery runs once and is cached")
    eq(ctx.getFunctionsCalls, 1)
    for _, path in ipairs(mod.PATHS.ruleHooks) do
        T.falsy(ctx.hooks[path], "absent candidate must not be hooked: " .. path)
    end
    for _, path in ipairs(ctx.hookAttempts) do
        T.falsy(path:find("SuggestChangeRules", 1, true))
        T.falsy(path:find("FamRule", 1, true))
    end
    eq(#ctx.hookAttempts, 3, "only the real Start/SetupDrinkDeck/SetCurrentGameLevel hooks are attempted")
    local joined = table.concat(lines, "\n")
    T.falsy(joined:find("WARN", 1, true), joined)
    T.falsy(joined:find("cannot hook", 1, true), joined)
    T.contains(joined, "[famRules] rule hook candidates: 0/6 present (0 registered)")
    local infoCount = 0
    for _, line in ipairs(lines) do
        if line:find("[famRules] rule hook candidates:", 1, true) and not line:find("WARN", 1, true) then
            infoCount = infoCount + 1
        end
    end
    eq(infoCount, 1, "repeated calls do not re-log the probe summary")
end)

test("famRules startup registers only present rule-hook candidates for 0/1/2/3+ subsets", function()
    local all = { "SuggestChangeRules", "ChangeFamRule", "ApplyFamRule", "SetFamRule", "SelectFamRule", "SetupFamRule" }
    local subsets = {
        {},
        { all[1] },
        { all[1], all[4] },
        { all[2], all[4], all[6] },
        all,
    }
    for _, subset in ipairs(subsets) do
        local ctx = setup({ subsystemFunctions = subset })
        local mod, api = apiFor(ctx)
        local lines = captureLog(function() api.famRules.list() end)
        local present = {}
        for _, name in ipairs(subset) do present[name] = true end
        local probe = mod.lastRuleHookProbe
        eq(probe.total, 6, "subset size " .. #subset)
        eq(probe.present, #subset, "subset size " .. #subset)
        eq(probe.registered, #subset, "subset size " .. #subset)
        eq(probe.discovery, true)
        for _, path in ipairs(mod.PATHS.ruleHooks) do
            local name = path:match(":([^:]+)$")
            if present[name] then T.truthy(ctx.hooks[path], "registered " .. name)
            else T.falsy(ctx.hooks[path], "skipped " .. name) end
        end
        local joined = table.concat(lines, "\n")
        T.falsy(joined:find("WARN", 1, true), joined)
        T.falsy(joined:find("cannot hook", 1, true), joined)
        T.contains(joined, string.format("[famRules] rule hook candidates: %d/6 present (%d registered)", #subset, #subset))
    end
end)

test("famRules startup discovery fallback is quiet on success and warns once if all fail", function()
    -- discovery unavailable, RegisterHook accepts every path: hooks installed without warnings
    local ctx = setup({})
    ctx.subsystemClass = false
    local mod, api = apiFor(ctx)
    local lines = captureLog(function() api.famRules.list() end)
    eq(mod.lastRuleHookProbe.discovery, false)
    eq(mod.lastRuleHookProbe.present, 0)
    eq(mod.lastRuleHookProbe.registered, 6)
    local warnings = 0
    for _, line in ipairs(lines) do if line:find("WARN", 1, true) then warnings = warnings + 1 end end
    eq(warnings, 0)

    -- discovery unavailable, only candidate paths are rejected: one summary warning, not six
    local ctx2 = setup({})
    ctx2.subsystemClass = false
    local savedRegister = _G.RegisterHook
    _G.RegisterHook = function(path, pre, post)
        ctx2.hookAttempts[#ctx2.hookAttempts + 1] = path
        if path:find("BCS_MainGameSubsystem:", 1, true) and path:match(":([^:]+)$") ~= "Start"
            and path:match(":([^:]+)$") ~= "SetupDrinkDeck" then
            return false, "missing function"
        end
        ctx2.hooks[path] = { pre = pre, post = post }
        return #ctx2.hooks, #ctx2.hooks
    end
    local mod2, api2 = apiFor(ctx2)
    local lines2 = captureLog(function() api2.famRules.list() end)
    _G.RegisterHook = savedRegister
    eq(mod2.lastRuleHookProbe.discovery, false)
    eq(mod2.lastRuleHookProbe.present, 0)
    eq(mod2.lastRuleHookProbe.registered, 0)
    local warnLines = {}
    for _, line in ipairs(lines2) do
        if line:find("WARN", 1, true) then warnLines[#warnLines + 1] = line end
    end
    eq(#warnLines, 1, table.concat(warnLines, "\n"))
    T.contains(warnLines[1], "none of the 6 rule-change hook candidates")
    T.falsy(warnLines[1]:find("cannot hook", 1, true))
end)
