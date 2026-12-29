local phases = require("api.game_phases")
local events = require("api.game_events")
local test, eq = T.test, T.eq

local function obj(props)
    props = props or {}
    props.IsValid = function() return true end
    return props
end


test("phases: names and the full state list", function()
    eq(phases.phaseName("GA_MainGameState_CoinFlip_C"), "CoinFlip")
    eq(phases.phaseName("/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_1stCheers.GA_MainGameState_1stCheers_C"), "1stCheers")
    eq(phases.phaseName("/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Ending_True.GA_MainGameState_Ending_True_C"), "Ending_True")
    eq(phases.phaseName("CoinFlip"), "CoinFlip")
    eq(phases.phaseName(""), nil)
    eq(phases.phaseName(nil), nil)
    T.eq(#phases.PHASES, 20)
    for _, name in ipairs({ "Start", "PlayDrinkToBoard", "CoinFlip", "BustBoth", "GameOver", "Ending" }) do
        T.truthy(phases.BASE[name], "missing phase " .. name)
    end
end)

test("phases: card tiers from RankRequiredAlcohol", function()
    local req = { 2, 14, 26, 38 }
    eq(phases.tierFor(0, req), 0)
    eq(phases.tierFor(2, req), 1)
    eq(phases.tierFor(13, req), 1)
    eq(phases.tierFor(14, req), 2)
    eq(phases.tierFor(38, req), 4)
    eq(phases.tierFor(100, req), 4)
    eq(phases.tierFor(5, nil), 0)
    eq(phases.tierFor("5", req), 0)
    eq(phases.tierFor(0, { 0, 10 }), 1)

    local ch = phases.diffTiers({ [1] = 0, [2] = 2, [3] = 1 }, { [1] = 1, [2] = 2, [3] = 1 })
    eq(#ch, 1); eq(ch[1].cardId, 1); eq(ch[1].oldTier, 0); eq(ch[1].newTier, 1)
    eq(#phases.diffTiers({ [1] = 1 }, { [1] = 1, [2] = 3 }), 0)
end)

test("phases: battle result", function()
    eq(phases.battleResult({ playerAlcohol = 5, playerMax = 20, famAlcohol = 21, famMax = 20, lastBust = "fam", margin = 10 }), "win")
    eq(phases.battleResult({ playerAlcohol = 5, playerMax = 20, famAlcohol = 31, famMax = 20, lastBust = "fam", margin = 10 }), "overkill")
    eq(phases.battleResult({ playerAlcohol = 21, playerMax = 20, famAlcohol = 5, famMax = 20, lastBust = "player", margin = 10 }), "lose")
    eq(phases.battleResult({ playerAlcohol = 31, playerMax = 20, famAlcohol = 5, famMax = 20, lastBust = "player", margin = 10 }), "overkillLose")
    eq(phases.battleResult({ playerAlcohol = 31, playerMax = 20, famAlcohol = 31, famMax = 20, lastBust = "both", margin = 10 }), "draw")
    eq(phases.battleResult({ playerAlcohol = 5, playerMax = 20, famAlcohol = 5, famMax = 20 }), nil)
    eq(phases.battleResult({}), nil)
end)

test("phases: best-effort coin sources", function()
    eq(phases.coinSource(10, { phase = "Cheer" }), "battle bonus")
    eq(phases.coinSource(-20, { phase = "SuggestChangeRules" }), "rule change")
    eq(phases.coinSource(50, { phase = "BustBartender", result = "overkill" }), "overkill")
    eq(phases.coinSource(50, { phase = "BustBartender", result = "win" }), "win")
    eq(phases.coinSource(5, { phase = "SelectTrickCard" }), "discard")
    eq(phases.coinSource(-5, { phase = "SelectTrickCard" }), "unknown")
    eq(phases.coinSource(7, { hint = "bunny" }), "bunny")
    eq(phases.coinSource(-7, { inBattle = false }), "soul purchase")
    eq(phases.coinSource(7, {}), "unknown")
    eq(phases.coinSource(7, { hint = "not a source" }), "unknown")
end)

test("phases: id lists from arrays, maps and sets", function()
    eq(#phases.collectIds({ 3, 1, 2, 1 }), 3)
    local map = { ForEach = function(_, fn) fn(1, obj({ SkillItemID = 10 })); fn(2, obj({ SkillItemID = 20 })) end }
    local ids = phases.collectIds(map)
    eq(#ids, 2)
    eq(table.concat(phases.sortedIds(ids), ","), "1,2")
    T.truthy(phases.sameIds({ 1, 2 }, { 2, 1 }))
    T.falsy(phases.sameIds({ 1, 2 }, { 1, 3 }))
end)

test("phases: game facade exposes phase and the new events", function()
    local game = require("api.game")
    eq(type(game.phase), "function")
    local known = {}
    for _, name in ipairs(game.EVENTS) do known[name] = true end
    for _, name in ipairs({ "phase", "alcoholChanged", "cardTierChanged", "ruleChanged", "battleEnd" }) do
        T.truthy(known[name], "missing event " .. name)
    end
    local g = game.forMod({ id = "PhasesTest", dir = T.tmpdir() }, { fs = require("core.fs") })
    eq(type(g.phase), "function")
    local ok = pcall(g.on, "phase", function() end)
    T.truthy(ok)
end)

test("phases: installer hooks every state ability and dedupes both activation entries", function()
    local hooks = {}
    local bus = events.new({})
    local seen = {}
    bus.on("phase", function(...) seen[#seen + 1] = table.pack(...) end, "test")
    local clock = 0
    local inst = phases.new({
        bus = bus,
        registerHook = function(path, pre, post) hooks[#hooks + 1] = { path = path, pre = pre, post = post } end,
        getState = function() return { coins = 123 } end,
        now = function() clock = clock + 0.01 return clock end,
        find = function() return nil end,
        findAll = function() return {} end,
        warn = function() end,
    })
    inst:install()
    T.truthy(#hooks >= #phases.PHASES * 2)

    local coin
    for _, h in ipairs(hooks) do
        if h.path:find("GA_MainGameState_CoinFlip.", 1, true) and h.path:match(":K2_ActivateAbility$") then coin = h end
    end
    T.truthy(coin, "CoinFlip activation hook missing")
    T.truthy(coin.pre); T.truthy(coin.post)
    coin.pre()
    eq(inst:phase(), "CoinFlip"); eq(#seen, 0)
    coin.post()
    eq(#seen, 1); eq(seen[1][1], "CoinFlip"); eq(seen[1][2].phase, "CoinFlip"); eq(seen[1][2].coins, 123)
    eq(inst:phase(), "CoinFlip")

    -- the fallback function must not emit the same activation twice within the dedupe window
    inst:onPhase("CoinFlip")
    eq(#seen, 1)
    -- a different ability object with the same class is a new activation
    local fake = { GetAddress = function() return 42 end }
    inst:onPhase("CoinFlip", fake)
    eq(#seen, 2)
    inst:onPhase("CoinFlip", fake)
    eq(#seen, 2)
end)

test("phases: alcohol and card-tier polling", function()
    local player = obj({ DrinkerStatus = obj({ AlcoholCurrent = 0, AlcoholMax = 20 }) })
    local fam = obj({ DrinkerStatus = obj({ AlcoholCurrent = 0, AlcoholMax = 18 }) })
    local card = obj({ SkillItemID = 4001, RankRequiredAlcohol = { 2, 14, 26, 38 } })
    local pp = obj({ CurrentSkillItems = { card } })
    local oldFind, oldFindAll = rawget(_G, "FindFirstOf"), rawget(_G, "FindAllOf")
    FindFirstOf = function(cls)
        if cls == "BCS_Drinker_Player" then return player end
        if cls == "BCS_Drinker_Bartender" then return fam end
        if cls == "BCS_PlayerProgressSubsystem" then return pp end
        return nil
    end
    FindAllOf = function() return {} end

    local bus = events.new({})
    local alcohol, tiers = {}, {}
    bus.on("alcoholChanged", function(...) alcohol[#alcohol + 1] = table.pack(...) end, "test")
    bus.on("cardTierChanged", function(...) tiers[#tiers + 1] = table.pack(...) end, "test")
    local inst = phases.new({ bus = bus, registerHook = function() end, warn = function() end })

    inst:poll() -- baseline, no events
    eq(#alcohol, 0); eq(#tiers, 0)
    player.DrinkerStatus.AlcoholCurrent = 3
    fam.DrinkerStatus.AlcoholCurrent = 1
    inst:poll()
    eq(#alcohol, 2)
    local by = {}
    for _, a in ipairs(alcohol) do by[a[1]] = a end
    eq(by.player[2], 0); eq(by.player[3], 3); eq(by.player[4], 20)
    eq(by.fam[2], 0); eq(by.fam[3], 1); eq(by.fam[4], 18)
    eq(#tiers, 1); eq(tiers[1][1], 4001); eq(tiers[1][2], 0); eq(tiers[1][3], 1)

    player.DrinkerStatus.AlcoholCurrent = 14
    inst:poll()
    eq(#tiers, 2); eq(tiers[2][2], 1); eq(tiers[2][3], 2)
    eq(inst:coinSource(5), "unknown")

    FindFirstOf, FindAllOf = oldFind, oldFindAll
end)

test("phases: battleEnd is emitted once per battle", function()
    local player = obj({ DrinkerStatus = obj({ AlcoholCurrent = 0, AlcoholMax = 20 }) })
    local fam = obj({ DrinkerStatus = obj({ AlcoholCurrent = 0, AlcoholMax = 20 }) })
    local oldFind, oldFindAll = rawget(_G, "FindFirstOf"), rawget(_G, "FindAllOf")
    FindFirstOf = function(cls)
        if cls == "BCS_Drinker_Player" then return player end
        if cls == "BCS_Drinker_Bartender" then return fam end
        return nil
    end
    FindAllOf = function(cls)
        if cls == "BCS_MainGameRuleDataAsset" then return { obj({ OverkillAlcoholMargin = 10 }) } end
        return {}
    end

    local bus = events.new({})
    local ends = {}
    bus.on("battleEnd", function(...) ends[#ends + 1] = table.pack(...) end, "test")
    local clock = 0
    local inst = phases.new({ bus = bus, registerHook = function() end, warn = function() end,
        now = function() clock = clock + 10 return clock end })

    inst:onPhase("Start")
    fam.DrinkerStatus.AlcoholCurrent = 25
    inst:onPhase("BustBartender")
    inst:onPhase("GameOver")
    eq(#ends, 1); eq(ends[1][1], "win")
    inst:onPhase("GameOver") -- duplicate phase call must not emit again
    eq(#ends, 1)

    inst:onPhase("Start")
    fam.DrinkerStatus.AlcoholCurrent = 35
    inst:onPhase("BustBartender")
    inst:onPhase("GameOver")
    eq(#ends, 2); eq(ends[2][1], "overkill")

    inst:onPhase("Start")
    fam.DrinkerStatus.AlcoholCurrent = 0
    player.DrinkerStatus.AlcoholCurrent = 35
    inst:onPhase("BustPlayer")
    inst:onPhase("GameOver")
    eq(#ends, 3); eq(ends[3][1], "overkillLose")

    inst:onPhase("Start")
    player.DrinkerStatus.AlcoholCurrent = 35
    fam.DrinkerStatus.AlcoholCurrent = 35
    inst:onPhase("BustBoth")
    inst:onPhase("GameOver")
    eq(#ends, 4); eq(ends[4][1], "draw")

    FindFirstOf, FindAllOf = oldFind, oldFindAll
end)

test("phases: rule list diff", function()
    local mg = obj({ FamSkillItemIDs = { 1, 2 } })
    local oldFind = rawget(_G, "FindFirstOf")
    FindFirstOf = function(cls) if cls == "BCS_MainGameSubsystem" then return mg end return nil end

    local bus = events.new({})
    local changes = {}
    bus.on("ruleChanged", function(...) changes[#changes + 1] = table.pack(...) end, "test")
    local inst = phases.new({ bus = bus, registerHook = function() end, warn = function() end })

    inst:pollRules()
    eq(#changes, 0)
    mg.FamSkillItemIDs = { 2, 1 }
    inst:pollRules()
    eq(#changes, 0)
    mg.FamSkillItemIDs = { 1, 2, 3 }
    inst:pollRules()
    eq(#changes, 1); eq(table.concat(changes[1][1], ","), "1,2,3")
    mg.FamSkillItemIDs = { 3 }
    inst:pollRules()
    eq(#changes, 2); eq(table.concat(changes[2][1], ","), "3")

    FindFirstOf = oldFind
end)

test("phases: gameStart unregisters and re-hooks Blueprint state abilities while keeping native poll hooks", function()
    local nextId = 1
    local hooks = {}
    local active = {}
    local unregistered = {}
    local regCalls = {}
    local bus = events.new({})

    local inst = phases.new({
        bus = bus,
        registerHook = function(path, pre, post)
            local pId, poId = nextId, nextId + 1
            nextId = nextId + 2
            hooks[path] = { pre = pre, post = post, preId = pId, postId = poId }
            active[pId] = path
            active[poId] = path
            regCalls[path] = (regCalls[path] or 0) + 1
            return pId, poId
        end,
        unregisterHook = function(id)
            unregistered[id] = true
            active[id] = nil
            return true
        end,
        find = function() return nil end,
        findAll = function() return {} end,
        warn = function() end,
    })
    inst:install()

    local sgbPath = string.format(phases.PATHS.stateClass, "SelectedGlassBoth", "SelectedGlassBoth") .. ":K2_ActivateAbility"
    local gsPath = phases.PATHS.gameStart
    local drinkPath = phases.PATHS.drink
    local oldSgbPre = hooks[sgbPath].preId
    local oldGsPre = hooks[gsPath].preId
    local oldDrinkPre = hooks[drinkPath].preId
    eq(regCalls[sgbPath], 1)
    eq(regCalls[gsPath], 1)
    eq(regCalls[drinkPath], 1)

    -- Round 2 start triggers rehookPhases(): Blueprint phase hooks are unregistered & re-hooked; native hooks stay intact.
    hooks[gsPath].pre()
    eq(unregistered[oldSgbPre], true, "old SelectedGlassBoth hook must be unregistered")
    eq(regCalls[sgbPath], 2, "SelectedGlassBoth must be re-hooked on Round 2 start")
    T.truthy(hooks[sgbPath].preId ~= oldSgbPre)
    eq(unregistered[oldGsPre], nil, "native gameStart hook must remain intact")
    eq(unregistered[oldDrinkPre], nil, "native drink hook must remain intact")
    eq(regCalls[gsPath], 1)
    eq(regCalls[drinkPath], 1)
end)
