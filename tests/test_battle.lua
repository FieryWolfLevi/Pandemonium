local T = _G.T
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

local battleMod = require("api.battle")
local gameMod = require("api.game")
local phasesMod = require("api.game_phases")
local modenv = require("core.modenv")
local ownership = require("core.ownership")

local function uobj(fields)
    local t = fields or {}
    t.IsValid = t.IsValid or function() return true end
    t.GetAddress = t.GetAddress or function(self) return tostring(self) end
    t.GetFullName = t.GetFullName or function(self) return self._fullName or "/Game/Test/Obj" end
    return t
end

local function makeArr(items)
    local a = {}
    for i, v in ipairs(items or {}) do a[i] = v end
    function a:GetArrayNum() return #self end
    function a:Empty()
        for i = #self, 1, -1 do self[i] = nil end
    end
    return a
end

local function makeMockBus()
    local listeners = {}
    return {
        on = function(ev, fn)
            listeners[ev] = listeners[ev] or {}
            local list = listeners[ev]
            list[#list + 1] = fn
            return function()
                for i = #list, 1, -1 do
                    if list[i] == fn then table.remove(list, i); break end
                end
            end
        end,
        emit = function(ev, ...)
            for _, fn in ipairs(listeners[ev] or {}) do fn(...) end
        end,
    }
end

test("game.state() regression: skips CDOs and resolves live battle subsystem and drinkers", function()
    local savedFirst, savedAll = _G.FindFirstOf, _G.FindAllOf
    local cdoMg = uobj({ _fullName = "/Script/Bacchus.Default__BCS_MainGameSubsystem", CurrentTurn = 0 })
    local cdoPl = uobj({ _fullName = "/Script/Bacchus.Default__BCS_Drinker_Player" })
    local cdoFam = uobj({ _fullName = "/Script/Bacchus.Default__BCS_Drinker_Bartender" })

    local livePl = uobj({
        _fullName = "/Game/LV_Sandbox_MainGame.LV_Sandbox_MainGame:PersistentLevel.BP_Player_C_0",
        DrinkerStatus = uobj({ AlcoholCurrent = 4, AlcoholMax = 15 }),
    })
    local liveFam = uobj({
        _fullName = "/Game/LV_Sandbox_MainGame.LV_Sandbox_MainGame:PersistentLevel.BP_BT0000_C_0",
        DrinkerStatus = uobj({ AlcoholCurrent = 2, AlcoholMax = 6 }),
    })
    local liveMg = uobj({
        _fullName = "/Game/LV_Sandbox_MainGame.LV_Sandbox_MainGame:BCS_MainGameSubsystem",
        MainGameRule = uobj({}),
        CurrentTurn = 3,
        Player = livePl,
        Bartender = liveFam,
    })
    local livePp = uobj({
        _fullName = "/Game/Transient.GameInstance:BCS_PlayerProgressSubsystem",
        GetCoin = function() return 100 end,
        GetCurrentGameLevel = function() return 1 end,
        GetCurrentRoundIndex = function() return 1 end,
        GetLP = function() return 3 end,
        GetAlcoholMax = function() return 15 end,
        GetHandLimit = function() return 4 end,
        GetPlayerLevel = function() return 1 end,
        GetDifficulty = function() return 0 end,
        IsInChallengeMode = function() return false end,
        CurrentSkillItems = makeArr({}),
    })

    _G.FindFirstOf = function(cls)
        if cls == "BCS_MainGameSubsystem" then return cdoMg end
        if cls == "BCS_Drinker_Player" then return cdoPl end
        if cls == "BCS_Drinker_Bartender" then return cdoFam end
        if cls == "BCS_PlayerProgressSubsystem" then return livePp end
        return nil
    end
    _G.FindAllOf = function(cls)
        if cls == "BCS_MainGameSubsystem" then return { cdoMg, liveMg } end
        if cls == "BCS_Drinker_Player" then return { cdoPl, livePl } end
        if cls == "BCS_Drinker_Bartender" then return { cdoFam, liveFam } end
        if cls == "BCS_PlayerProgressSubsystem" then return { livePp } end
        return {}
    end

    local ok, err = pcall(function()
        local st = gameMod.state()
        eq(st.inGame, true)
        eq(st.turn, 3)
        truthy(st.player ~= nil, "player table present")
        eq(st.player.alcohol, 4)
        eq(st.player.max, 15)
        truthy(st.fam ~= nil, "fam table present")
        eq(st.fam.alcohol, 2)
        eq(st.fam.max, 6)

        local tracker = phasesMod.new({ isValid = function(o) return o ~= nil and o:IsValid() end })
        local snap = tracker:snapshot()
        eq(snap.player.alcohol, 4)
        eq(snap.fam.alcohol, 2)
    end)

    _G.FindFirstOf, _G.FindAllOf = savedFirst, savedAll
    if not ok then error(err) end
end)

test("battle: onPhase, everyNTurns, and everyNGlasses cadence hooks", function()
    local bus = makeMockBus()
    local turnNow = 0
    local ctrl = battleMod.new({
        game = {
            on = bus.on,
            state = function() return { inGame = true, turn = turnNow } end,
        },
        isValid = function(o) return type(o) == "table" and o._valid ~= false end,
    })

    local allPhases, filteredPhases, oncePhases = {}, {}, {}
    local u1 = ctrl.onPhase(function(p) allPhases[#allPhases + 1] = p end)
    local u2 = ctrl.onPhase("SelectGlassPlayer", function(p) filteredPhases[#filteredPhases + 1] = p end)
    ctrl.onPhase({ phase = { "Cheer", "DrawCard" }, once = true }, function(p) oncePhases[#oncePhases + 1] = p end)

    bus.emit("phase", "PlayDrinkToBoard", { phase = "PlayDrinkToBoard" })
    bus.emit("phase", "SelectGlassPlayer", { phase = "SelectGlassPlayer" })
    bus.emit("phase", "Cheer", { phase = "Cheer" })
    bus.emit("phase", "DrawCard", { phase = "DrawCard" })
    u1(); u2()
    bus.emit("phase", "SelectGlassPlayer", { phase = "SelectGlassPlayer" })

    eq(#allPhases, 4)
    eq(#filteredPhases, 1)
    eq(#oncePhases, 1)
    eq(oncePhases[1], "Cheer")

    local turnsFired = {}
    local uTurn = ctrl.everyNTurns(2, function(t) turnsFired[#turnsFired + 1] = t end)
    for i = 1, 5 do
        turnNow = i
        bus.emit("turnStart", { inGame = true, turn = i })
    end
    eq(#turnsFired, 2)
    eq(turnsFired[1], 2)
    eq(turnsFired[2], 4)
    bus.emit("gameStart")
    turnNow = 1
    bus.emit("turnStart", { inGame = true, turn = 1 })
    eq(#turnsFired, 2)
    uTurn()

    local glassesFired = {}
    local uGlass = ctrl.everyNGlasses(2, { who = "player" }, function(c, w, d)
        glassesFired[#glassesFired + 1] = { c, w, d.id }
    end)
    bus.emit("drink", "fam", { id = 10 })
    bus.emit("drink", "player", { id = 10 })
    bus.emit("drink", "player", { id = 20 })
    eq(#glassesFired, 1)
    eq(glassesFired[1][1], 2)
    eq(glassesFired[1][2], "player")
    eq(glassesFired[1][3], 20)
    uGlass()
end)

test("battle: getGlasses, modifyGlass, and forceGlassPick", function()
    local bus = makeMockBus()
    local pl = uobj({ _fullName = "/Game/Player" })
    local fam = uobj({ _fullName = "/Game/Fam" })
    local water = uobj({ DrinkID = 30, DrinkName = "Water", Alcohol = -3, DefaultAlcohol = -3, TP = 0, bIsSpecial = false })
    local beer = uobj({ DrinkID = 10, DrinkName = "Beer", Alcohol = 1, DefaultAlcohol = 1, TP = 1, bIsSpecial = false })

    local g1 = uobj({
        DrinkData = beer,
        EffectToDrink = { Multiplier = 1 },
        bIsOpenedToPlayer = false,
        bIsKnownToPlayer = false,
        bIsKnownToBartender = false,
        PlacedBy = fam,
        GlassLabel = "L",
        OpenToPlayer = function(self) self.bIsOpenedToPlayer = true end,
        CloseFromPlayer = function(self) self.bIsOpenedToPlayer = false end,
        SetGlassLabel = function(self, lbl) self.GlassLabel = lbl end,
        Select = function(self, who) self.SelectedBy = who end,
    })
    local g2 = uobj({
        DrinkData = water,
        EffectToDrink = { Multiplier = 1 },
        bIsOpenedToPlayer = true,
        PlacedBy = pl,
        GlassLabel = "R",
        Select = function(self, who) self.SelectedBy = who end,
    })

    local handler = uobj({
        GlassesOnBoard = makeArr({ g1, g2 }),
        GetGlassLeft = function() return g1 end,
        GetGlassRight = function() return g2 end,
    })
    local mg = uobj({
        MainGameRule = uobj({}),
        Player = pl,
        Bartender = fam,
        GlassPlacementHandler = handler,
        MakeDuplicatedDrinkDataAsset = function(_, orig)
            return uobj({
                DrinkID = orig.DrinkID,
                DrinkName = orig.DrinkName,
                Alcohol = orig.Alcohol,
                DefaultAlcohol = orig.DefaultAlcohol,
                TP = orig.TP,
                bIsSpecial = orig.bIsSpecial,
            })
        end,
    })

    local ctrl = battleMod.new({
        game = { on = bus.on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_MainGameSubsystem" then return { mg } end
            if cls == "BCS_DrinkDataAsset" then return { beer, water } end
            return {}
        end,
    })

    local glasses = ctrl.getGlasses()
    eq(#glasses, 2)
    eq(glasses[1].drinkId, 10)
    eq(glasses[1].alcohol, 1)
    eq(glasses[1].placedBy, "fam")
    eq(glasses[2].drinkId, 30)
    eq(glasses[2].opened, true)

    local okMod, errMod = ctrl.modifyGlass("left", {
        alcohol = 9,
        multiplier = 2,
        opened = true,
        knownToPlayer = true,
        label = "Boosted",
    })
    eq(okMod, true, tostring(errMod))
    eq(beer.Alcohol, 1, "original asset should not be mutated")
    eq(g1.DrinkData.Alcohol, 9)
    eq(g1.EffectToDrink.Multiplier, 2)
    eq(g1.bIsOpenedToPlayer, true)
    eq(g1.bIsKnownToPlayer, true)
    eq(type(g1.GlassLabel) == "table" and g1.GlassLabel:ToString() or g1.GlassLabel, "Boosted")

    local okPick, errPick = ctrl.forceGlassPick("player", "left")
    eq(okPick, true, tostring(errPick))
    eq(g1.SelectedBy, pl)

    local okFamPick = ctrl.forceGlassPick("fam", 2)
    eq(okFamPick, true)
    eq(g2.SelectedBy, fam)
end)

test("battle: skipTurn distinguishes skip selection, skip consumption, and skip turn", function()
    local bus = makeMockBus()
    local hooks = {}
    local endedCount = 0
    local pl = uobj({ _fullName = "/Game/Player" })
    local fam = uobj({ _fullName = "/Game/Fam" })
    local mg = uobj({ MainGameRule = uobj({}), Player = pl, Bartender = fam })
    local ps = uobj({ EndGamePhase = function() endedCount = endedCount + 1; return true end })

    local ctrl = battleMod.new({
        game = { on = bus.on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_MainGameSubsystem" then return { mg } end
            if cls == "BCS_GamePhaseSubsystem" then return { ps } end
            return {}
        end,
        registerHook = function(path, pre, post)
            hooks[path] = { pre = pre, post = post }
        end,
    })

    -- 1. Skip selection only: ends SelectGlassPlayer, leaves Drink intact.
    ctrl.skipSelection("player")
    hooks[battleMod.PATHS.selectGlassPlayer].post(uobj({}))
    eq(endedCount, 1)
    local d1 = makeArr({ uobj({ DrinkID = 10 }) })
    hooks[battleMod.PATHS.drink].pre(uobj({ OwnerDrinker = pl }), d1)
    eq(d1:GetArrayNum(), 1, "skipSelection must not skip consumption")

    -- 2. Skip consumption only: does not end SelectGlassBartender, empties DrinkData for fam.
    ctrl.skipConsumption("fam")
    hooks[battleMod.PATHS.selectGlassBartender].post(uobj({}))
    eq(endedCount, 1, "skipConsumption must not skip selection")
    local d2 = makeArr({ uobj({ DrinkID = 20 }) })
    hooks[battleMod.PATHS.drink].pre(uobj({ OwnerDrinker = fam }), d2)
    eq(d2:GetArrayNum(), 0, "skipConsumption must empty DrinkData")

    -- 3. Skip turn: skips both selection and consumption.
    ctrl.skipTurn({ mode = "turn", who = "player", count = 2 })
    hooks[battleMod.PATHS.selectGlassPlayer].post(uobj({}))
    eq(endedCount, 2)
    local d3 = makeArr({ uobj({ DrinkID = 10 }) })
    hooks[battleMod.PATHS.drink].pre(uobj({ OwnerDrinker = pl }), d3)
    eq(d3:GetArrayNum(), 0)
end)

test("battle: temp hand tokens and endsCardPhase guards for named cards", function()
    local bus = makeMockBus()
    local hooks = {}
    local hand = {}
    local pp = uobj({
        MakeSkillItemInstance = function(_, base)
            return uobj({ SkillItemID = base.SkillItemID })
        end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function(_, inst)
            for i = #hand, 1, -1 do
                if hand[i] == inst then table.remove(hand, i); break end
            end
        end,
        NotifyCurrentSkillItemsRearranged = function() end,
        GetCurrentSkillItems = function() return makeArr(hand) end,
    })
    local synced
    local handWidget = uobj({
        SyncHandCards = function(_, items) synced = items end,
    })
    local doubleFist = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local bell = uobj({ _fullName = "/Game/DA_SkillItemV2_0006", SkillItemID = 6 })
    local pukeyKiss = uobj({ _fullName = "/Game/DA_SkillItemV2_0007", SkillItemID = 7 })
    local breakthrough = uobj({ _fullName = "/Game/DA_SkillItemV2_0008", SkillItemID = 8 })
    local selectTrickAb = uobj({ ["Forve Move To Select Glass"] = true })

    local ctrl = battleMod.new({
        game = { on = bus.on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_HandCardsWidget" then return { handWidget } end
            if cls == "BCS_SkillItemDataAsset" then return { doubleFist, bell, pukeyKiss, breakthrough } end
            if cls == "GA_MainGameState_SelectTrickCard_C" then return { selectTrickAb } end
            return {}
        end,
        registerHook = function(path, pre, post)
            hooks[path] = { pre = pre, post = post }
        end,
    })

    local tok, err = ctrl.addTempCard(8, { turns = 2 })
    truthy(tok ~= nil, tostring(err))
    eq(tok:isActive(), true)
    eq(tok:turnsRemaining(), 2)
    eq(#hand, 1)
    eq(hand[1].bAutoRemove, true)
    eq(hand[1].AutoRemoveRemainTurn, 2)
    eq(hand[1].SkillItemData, breakthrough, "temp card keeps its source SkillItemData (description)")
    truthy(synced ~= nil, "active hand widget is refreshed immediately")

    bus.emit("turnStart")
    eq(tok:isActive(), true)
    eq(tok:turnsRemaining(), 1)
    bus.emit("turnStart")
    eq(tok:isActive(), false)
    eq(#hand, 0)

    -- Guard tests for Double-Fist (2), Bell of Confusion (6), Pukey Kiss (7), Breakthrough (8)
    local uDouble = ctrl.endsCardPhase(2, false)
    local uOther = ctrl.endsCardPhase(function(ctx)
        if ctx.cardId == 6 or ctx.cardId == 7 or ctx.cardId == 8 then return true end
        return nil
    end)

    hooks[battleMod.PATHS.runSkillItemV2].post(selectTrickAb, doubleFist)
    eq(selectTrickAb["Forve Move To Select Glass"], false)

    for _, card in ipairs({ bell, pukeyKiss, breakthrough }) do
        selectTrickAb["Forve Move To Select Glass"] = false
        hooks[battleMod.PATHS.runSkillItemV2].post(selectTrickAb, card)
        eq(selectTrickAb["Forve Move To Select Glass"], true)
    end
    uDouble(); uOther()
end)

test("battle: temp card removal fails closed when the engine keeps the item", function()
    local hand = {}
    local pp = uobj({
        MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function() end, -- engine silently keeps it
        GetCurrentSkillItems = function() return makeArr(hand) end,
    })
    local base = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { base } end
            return {}
        end,
    })
    local tok, err = ctrl.addTempCard(2, { turns = 1 })
    truthy(tok ~= nil, tostring(err))
    local ok, remErr = tok:remove()
    eq(ok, false)
    T.contains(remErr, "still in the hand")
    eq(tok:isActive(), true, "failed removal must not mark the token inactive")
    eq(#hand, 1)
end)

test("battle: temp card removal restores a non-empty original hand", function()
    local original = uobj({ _fullName = "/Game/DA_SkillItemV2_0001", SkillItemID = 1 })
    local hand = { original }
    local pp = uobj({
        MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function() hand = {} end, -- engine clears the whole hand
        GetCurrentSkillItems = function() return makeArr(hand) end,
    })
    local base = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { original, base } end
            return {}
        end,
    })
    local tok, err = ctrl.addTempCard(2, { turns = 1 })
    truthy(tok ~= nil, tostring(err))
    eq(#hand, 2)
    local ok, remErr = tok:remove()
    eq(ok, true, tostring(remErr))
    eq(tok:isActive(), false)
    eq(#hand, 1)
    eq(hand[1], original)
    eq(hand[1].SkillItemID, 1)
end)

test("battle: temp card removal preserves independently consumed and acquired cards", function()
    local consumed = uobj({ _fullName = "/Game/DA_SkillItemV2_0001", SkillItemID = 1 })
    local acquired = uobj({ _fullName = "/Game/DA_SkillItemV2_0003", SkillItemID = 3 })
    local hand = { consumed }
    local pp = uobj({
        MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function(_, inst)
            for i = #hand, 1, -1 do
                if hand[i] == inst then table.remove(hand, i); break end
            end
        end,
        GetCurrentSkillItems = function() return makeArr(hand) end,
    })
    local base = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { consumed, base, acquired } end
            return {}
        end,
    })
    local tok = assert(ctrl.addTempCard(2, { turns = 1 }))
    eq(#hand, 2)
    table.remove(hand, 1) -- player consumes card 1
    hand[#hand + 1] = acquired -- player acquires card 3
    local ok, err = tok:remove()
    eq(ok, true, tostring(err))
    eq(tok:isActive(), false)
    eq(#hand, 1)
    eq(hand[1], acquired, "consumed card must not be resurrected")
end)

test("battle: multiple temporary tokens remove out of order", function()
    local original = uobj({ _fullName = "/Game/DA_SkillItemV2_0001", SkillItemID = 1 })
    local base2 = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local base3 = uobj({ _fullName = "/Game/DA_SkillItemV2_0003", SkillItemID = 3 })
    local hand = { original }
    local pp = uobj({
        MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function(_, inst)
            for i = #hand, 1, -1 do
                if hand[i] == inst then table.remove(hand, i); break end
            end
        end,
        GetCurrentSkillItems = function() return makeArr(hand) end,
    })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { original, base2, base3 } end
            return {}
        end,
    })
    local a = assert(ctrl.addTempCard(2, { turns = 1 }))
    local b = assert(ctrl.addTempCard(3, { turns = 1 }))
    eq(#hand, 3)
    local okB, errB = b:remove()
    eq(okB, true, tostring(errB)); eq(b:isActive(), false); eq(a:isActive(), true)
    eq(#hand, 2); eq(hand[1], original); eq(hand[2], a:asset())
    local okA, errA = a:remove()
    eq(okA, true, tostring(errA)); eq(a:isActive(), false)
    eq(#hand, 1); eq(hand[1], original)
end)

test("battle: duplicate card IDs with distinct instances remove only the owned token", function()
    local original = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local base = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local hand = { original }
    local pp = uobj({
        MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function(_, inst)
            for i = #hand, 1, -1 do
                if hand[i] == inst then table.remove(hand, i); break end
            end
        end,
        GetCurrentSkillItems = function() return makeArr(hand) end,
    })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { base } end
            return {}
        end,
    })
    local a = assert(ctrl.addTempCard(2, { turns = 1 }))
    local b = assert(ctrl.addTempCard(2, { turns = 1 }))
    eq(#hand, 3)
    T.truthy(a:asset() ~= b:asset(), "tokens must own distinct instances")
    T.truthy(a:asset() ~= original)
    local okB, errB = b:remove()
    eq(okB, true, tostring(errB)); eq(b:isActive(), false); eq(a:isActive(), true)
    eq(#hand, 2); eq(hand[1], original); eq(hand[2], a:asset())
    local okA, errA = a:remove()
    eq(okA, true, tostring(errA)); eq(a:isActive(), false)
    eq(#hand, 1); eq(hand[1], original)
end)

test("battle: temporary card already consumed by gameplay is a successful no-op cleanup", function()
    local old = uobj({ _fullName = "/Game/DA_SkillItemV2_0001", SkillItemID = 1 })
    local acquired = uobj({ _fullName = "/Game/DA_SkillItemV2_0004", SkillItemID = 4 })
    local base = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local hand = { old }
    local pp = uobj({
        MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function(_, inst)
            for i = #hand, 1, -1 do
                if hand[i] == inst then table.remove(hand, i); break end
            end
        end,
        GetCurrentSkillItems = function() return makeArr(hand) end,
    })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { old, base, acquired } end
            return {}
        end,
    })
    local tok = assert(ctrl.addTempCard(2, { turns = 1 }))
    hand = { acquired } -- gameplay consumed both the old card and the temp card
    local ok, err = tok:remove()
    eq(ok, true, tostring(err))
    eq(tok:isActive(), false)
    eq(#hand, 1); eq(hand[1], acquired)
end)

test("battle: engine clearing/recreating the hand during removal keeps surviving tokens tracked", function()
    local original = uobj({ _fullName = "/Game/DA_SkillItemV2_0001", SkillItemID = 1 })
    local base2 = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local base3 = uobj({ _fullName = "/Game/DA_SkillItemV2_0003", SkillItemID = 3 })
    local hand = { original }
    local pp = uobj({
        MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function(_, target)
            local targetAddress = target:GetAddress()
            local nextHand = {}
            for _, item in ipairs(hand) do
                if item:GetAddress() ~= targetAddress then
                    nextHand[#nextHand + 1] = uobj({ SkillItemID = item.SkillItemID })
                end
            end
            hand = nextHand
        end,
        GetCurrentSkillItems = function() return makeArr(hand) end,
    })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { original, base2, base3 } end
            return {}
        end,
    })
    local a = assert(ctrl.addTempCard(2, { turns = 1 }))
    local b = assert(ctrl.addTempCard(3, { turns = 1 }))
    local oldA = a:asset()
    local okB, errB = b:remove()
    eq(okB, true, tostring(errB)); eq(b:isActive(), false); eq(a:isActive(), true)
    eq(#hand, 2)
    T.truthy(a:asset() ~= oldA, "token follows the recreated instance")
    local foundA = false
    for _, item in ipairs(hand) do
        if item == a:asset() then foundA = true end
    end
    T.truthy(foundA, "surviving token points at the recreated hand instance")
    local okA, errA = a:remove()
    eq(okA, true, tostring(errA)); eq(a:isActive(), false)
    eq(#hand, 1); eq(hand[1].SkillItemID, 1)
end)

test("battle: automatic cleanup removes temp cards and unsubscribes hooks on mod disable", function()
    local hand = {}
    local savedAll = _G.FindAllOf
    _G.FindAllOf = function(cls)
        if cls == "BCS_PlayerProgressSubsystem" then
            return {
                uobj({
                    MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
                    AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
                    RemoveCurrentSkillItem = function(_, inst)
                        for i = #hand, 1, -1 do
                            if hand[i] == inst then table.remove(hand, i); break end
                        end
                    end,
                    GetCurrentSkillItems = function() return makeArr(hand) end,
                }),
            }
        end
        if cls == "BCS_SkillItemDataAsset" then
            return { uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 }) }
        end
        return {}
    end

    battleMod._reset()
    local m = { id = "battle_a5", name = "Battle A5", version = "1.0.0", dir = "/", handlers = { config = {}, title = {} }, enabled = true }
    local _, Mod = modenv.create(m, {
        fs = { read = function() return nil end, write = function() return true end },
        getSetting = function() return nil end,
        setSetting = function() return true end,
    })

    local ok, err = pcall(function()
        truthy(type(Mod.battle) == "table", "Mod.battle attached")
        local first = Mod.battle.addTempCard(2, { turns = 3 })
        truthy(first ~= nil)
        eq(#hand, 1)
        truthy(Mod.battle.removeTempCard(first)); eq(first:isActive(), false); eq(#hand, 0)
        eq(Mod.battle.removeTempCard(nil), false)
        local tok = Mod.battle.addTempCard(2, { turns = 3 })
        truthy(tok ~= nil); eq(#hand, 1)
        Mod.battle.onPhase("SelectGlassPlayer", function() end)
        Mod.battle.everyNTurns(2, function() end)
        Mod.battle.everyNGlasses(2, function() end)
        Mod.battle.skipSelection("player")
        Mod.battle.endsCardPhase(2, false)

        m.enabled = false
        ownership.drain(m.cleanups)
        eq(tok:isActive(), false)
        eq(#hand, 0)
    end)

    battleMod._reset()
    _G.FindAllOf = savedAll
    if not ok then error(err) end
end)

test("battle: excludeFromChaosTrick preserves excluded cards across Chaos Trick", function()
    local hooks = {}
    local hand = {
        uobj({ SkillItemID = 1001, name = "CustomA" }),
        uobj({ SkillItemID = 2, name = "VanillaB" }),
    }
    local savedA = hand[1]
    local pp = uobj({
        GetCurrentSkillItems = function() return hand end,
        RemoveCurrentSkillItem = function(_, item)
            for i = #hand, 1, -1 do
                if hand[i] == item then table.remove(hand, i); break end
            end
        end,
        AddCurrentSkillItemAllowOverLimit = function(_, item)
            hand[#hand + 1] = item
        end,
    })

    local ctrl = battleMod.new({
        registerHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1, 2 end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            return {}
        end,
        game = {
            tricks = {
                list = function()
                    return { { id = 1001, custom = true }, { id = 2, custom = false } }
                end,
            },
        },
    })

    local tok = ctrl.excludeFromChaosTrick(true)
    truthy(tok ~= nil and tok:active())
    local hk = hooks[battleMod.PATHS.changeAllRandom]
    truthy(hk ~= nil, "chaos hook registered")

    hk.pre(pp, false)
    -- Simulate Chaos Trick replacing both cards with random ones:
    hand = { uobj({ SkillItemID = 5 }), uobj({ SkillItemID = 6 }) }
    hk.post(pp, false)

    -- CustomA (1001) should be restored in hand; SkillItemID 5 at index 1 was replaced.
    local foundSaved = false
    for _, it in ipairs(hand) do
        if it == savedA then foundSaved = true end
    end
    truthy(foundSaved, "excluded custom card survived Chaos Trick")
    eq(tok:clear(), true)
    eq(tok:active(), false)
end)

test("battle: setMaxIntox supports dynamic/round/battle modes and restores on clear", function()
    local bus = {}
    local game = {
        on = function(ev, fn)
            bus[ev] = bus[ev] or {}
            bus[ev][#bus[ev] + 1] = fn
            return function() end
        end,
        state = function() return { inGame = true, round = 2 } end,
    }
    local function emit(ev)
        for _, fn in ipairs(bus[ev] or {}) do fn() end
    end

    local pp = uobj({
        CurrentAlcoholMax = 100,
        refreshed = 0,
        SetAlcoholMax = function(self, v) self.CurrentAlcoholMax = v end,
        RefreshEffectiveAlcoholMax = function(self) self.refreshed = self.refreshed + 1 end,
    })
    local famStatus = uobj({
        AlcoholMax = 100,
        SetAlcoholMax = function(self, v) self.AlcoholMax = v end,
    })
    local famDrinker = uobj({ DrinkerStatus = famStatus })

    local ctrl = battleMod.new({
        game = game,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_Drinker_Bartender" then return { famDrinker } end
            return {}
        end,
    })

    local tok = ctrl.setMaxIntox(60, { who = "both", mode = "round" })
    truthy(tok ~= nil)
    eq(tok:value(), 60)
    eq(pp.CurrentAlcoholMax, 60)
    eq(famStatus.AlcoholMax, 60)
    eq(pp.refreshed, 0)

    tok:set(75)
    eq(pp.CurrentAlcoholMax, 75)
    eq(famStatus.AlcoholMax, 75)

    -- Round change expires mode="round" and restores original 100
    emit("roundChange")
    eq(tok:value(), nil)
    eq(pp.CurrentAlcoholMax, 100)
    eq(famStatus.AlcoholMax, 100)
end)

test("battle: setMaxIntox snapshots live DrinkerStatus.AlcoholMax (99) even when pp differs (30)", function()
    local game = {
        on = function() return function() end end,
        state = function() return { inGame = true, round = 1 } end,
    }
    local pp = uobj({
        CurrentAlcoholMax = 30,
        refreshed = 0,
        SetAlcoholMax = function(self, v) self.CurrentAlcoholMax = v end,
        RefreshEffectiveAlcoholMax = function(self) self.refreshed = self.refreshed + 1 end,
    })
    local pStatus = uobj({
        AlcoholMax = 99,
        SetAlcoholMax = function(self, v) self.AlcoholMax = v end,
    })
    local pDrinker = uobj({ DrinkerStatus = pStatus })

    local ctrl = battleMod.new({
        game = game,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_Drinker_Player" then return { pDrinker } end
            return {}
        end,
    })

    local tok = ctrl.setMaxIntox(60, { who = "player", mode = "dynamic" })
    truthy(tok ~= nil)
    eq(pp.CurrentAlcoholMax, 60)
    eq(pStatus.AlcoholMax, 60)

    eq(tok:clear(), true)
    eq(pp.CurrentAlcoholMax, 30)
    eq(pStatus.AlcoholMax, 99)
end)

---------------------------------------------------------------------------------------------------
-- H02: opponent Trick AI decision hooks
---------------------------------------------------------------------------------------------------

local function famCard(fields)
    local card = uobj(fields)
    if not card._fullName or not card._fullName:find("FamSkillItem", 1, true) then
        card._fullName = "/Game/FamSkillItem/" .. tostring(card._fullName or "Card")
    end
    card.HasUsableTrick = card.HasUsableTrick or function() return true end
    return card
end

local function trickRig(handCards, glasses)
    local bus = makeMockBus()
    local hooks = {}
    local mg = uobj({
        _fullName = "/Game/Transient.BCS_MainGameSubsystem",
        CurrentFamSkills = makeArr(handCards or {}),
        MainGameRule = uobj({ FamSkillItemDataAssets = makeArr({}) }),
        GlassPlacementHandler = uobj({ GlassesOnBoard = makeArr(glasses or {}) }),
    })
    local ctrl = battleMod.new({
        game = { on = bus.on, state = function() return { inGame = true, turn = 3 } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_MainGameSubsystem" then return { mg } end
            if cls == "BCS_FamSkillItemDataAsset" then return handCards or {} end
            return {}
        end,
        registerHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1 end,
    })
    return ctrl, hooks, mg
end

local function trickParam(card)
    local param = { value = card, setCalls = 0 }
    function param:get() return self.value end
    function param:set(v) self.value = v; self.setCalls = self.setCalls + 1; return true end
    return param
end

local function trickCtx()
    local ctx = { skipped = false, returns = {} }
    function ctx:skip() self.skipped = true end
    function ctx:setReturn(v) self.returns[#self.returns + 1] = v end
    return ctx
end

test("battle: onOpponentTrickSelect exposes hand, glasses and candidate and overrides the played card", function()
    local a = famCard({ _fullName = "/Game/DA_FamSkillItem_0001", SkillItemID = 1, ItemName = "Double" })
    local b = famCard({ _fullName = "/Game/DA_FamSkillItem_0002", SkillItemID = 2, ItemName = "Triple" })
    local g1 = uobj({ bIsOpenedToPlayer = false, DrinkData = uobj({ DrinkID = 10 }) })
    local ctrl, hooks, mg = trickRig({ a, b }, { g1 })
    local seen
    local off = ctrl.onOpponentTrickSelect(function(ctx)
        seen = ctx
        return ctx.hand[2].id
    end)
    truthy(hooks[battleMod.PATHS.applyFamSkill] ~= nil, "ApplyFamSkill hook registered")

    local param, ctx = trickParam(a), trickCtx()
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, param, ctx)

    truthy(seen ~= nil, "handler ran")
    eq(#seen.hand, 2)
    eq(seen.hand[1].id, 1)
    eq(seen.hand[2].id, 2)
    eq(#seen.glasses, 1)
    eq(seen.candidate.id, 1)
    eq(seen.candidate.name, "Double")
    eq(param.value, b, "override replaces the applied card")
    eq(ctx.skipped, false)
    eq(off(), true)
    off() -- idempotent unsubscribe
end)

test("battle: opponent Trick handlers use last valid result, isolate errors and support skip", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local c = famCard({ _fullName = "/Game/C", SkillItemID = 3 })
    local ctrl, hooks, mg = trickRig({ a, b, c })
    local offs = {}
    offs[1] = ctrl.onOpponentTrickSelect(function() return 1 end)
    offs[2] = ctrl.onOpponentTrickSelect(function() error("boom") end)
    offs[3] = ctrl.onOpponentTrickSelect(function() return 999 end) -- invalid, must not mask 1
    offs[4] = ctrl.onOpponentTrickSelect(function() return nil end)
    offs[5] = ctrl.onOpponentTrickSelect(function() return 3 end)

    local param = trickParam(a)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, param, trickCtx())
    eq(param.value, c, "last valid handler wins")

    offs[5]()
    param = trickParam(a)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, param, trickCtx())
    eq(param.value, a, "removing the latest handler falls back to the previous valid one? no: 1 wins")
    -- 1 is still registered; the invalid 999 and error handler do not clear it.
    eq(param.value, a)
    for _, off in ipairs(offs) do pcall(off) end

    local skipCtx = trickCtx()
    ctrl.onOpponentTrickSelect(function() return false end)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, trickParam(a), skipCtx)
    eq(skipCtx.skipped, true, "false skips the native apply")

    local skipCtx2 = trickCtx()
    ctrl.onOpponentTrickSelect(function() return "skip" end)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, trickParam(a), skipCtx2)
    eq(skipCtx2.skipped, true, "'skip' defers the native apply")
end)

test("battle: opponent Trick override by index handles duplicate ids and out-of-order removal", function()
    local first = famCard({ _fullName = "/Game/First", SkillItemID = 2 })
    local second = famCard({ _fullName = "/Game/Second", SkillItemID = 2 })
    local third = famCard({ _fullName = "/Game/Third", SkillItemID = 4 })
    local ctrl, hooks, mg = trickRig({ first, second, third })
    local offA = ctrl.onOpponentTrickSelect(function() return { index = 2 } end)
    local offB = ctrl.onOpponentTrickSelect(function() return { index = 3 } end)

    local param = trickParam(first)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, param, trickCtx())
    eq(param.value, third, "last index override wins")

    offB()
    param = trickParam(first)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, param, trickCtx())
    eq(param.value, second, "index 2 selects the duplicate instance, not the first id match")
    offA()

    -- Zero listeners: vanilla card is left untouched.
    local vanilla = trickParam(first)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, vanilla, trickCtx())
    eq(vanilla.value, first)
    eq(vanilla.setCalls, 0)
end)

test("battle: game-driven SuggestChangeRules activation overrides Fam Skill Data and Accept skip is checked", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local ctrl, hooks, mg = trickRig({ a, b })
    local ability = uobj({ ["Fam Skill Data"] = a })
    local off = ctrl.onOpponentTrickSelect(function() return 2 end)
    hooks[battleMod.PATHS.suggestActivate].post(ability, trickCtx())
    eq(ability["Fam Skill Data"], b, "game-driven activation redirects the selected FamSkill")
    eq(mg.LastSuggestedFamSkill, b)
    local acceptCtx = trickCtx()
    hooks[battleMod.PATHS.suggestAccept].pre(ability, acceptCtx)
    eq(acceptCtx.skipped, false, "override is applied by the vanilla Accept")
    off()

    battleMod._reset()
    local ctrl2, hooks2, _mg2 = trickRig({ a, b })
    ctrl2.onOpponentTrickSelect(function() return "skip" end)
    local ability2 = uobj({ ["Fam Skill Data"] = a })
    hooks2[battleMod.PATHS.suggestActivate].post(ability2, trickCtx())
    local skipCtx = trickCtx()
    hooks2[battleMod.PATHS.suggestAccept].pre(ability2, skipCtx)
    eq(skipCtx.skipped, true, "skip prevents the game's Accept from applying the Trick")
end)

test("battle: opponent Trick rejects invalid assets and out-of-range indices without changing the card", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local drink = uobj({ _fullName = "/Game/Bacchus/Drink/DA_Drink_0001", DrinkID = 10 })
    local ctrl, hooks, mg = trickRig({ a, b })
    local off1 = ctrl.onOpponentTrickSelect(function() return drink end)
    local off2 = ctrl.onOpponentTrickSelect(function() return { index = 99 } end)
    local param = trickParam(a)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, param, trickCtx())
    eq(param.value, a, "invalid overrides must not replace the card")
    eq(param.setCalls, 0)
    off1(); off2()
end)

test("battle: opponent Trick combo hook can override primary/partner or skip the pair", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local c = famCard({ _fullName = "/Game/C", SkillItemID = 3 })
    local d = famCard({ _fullName = "/Game/D", SkillItemID = 4 })
    local ctrl, hooks, mg = trickRig({ a, b, c, d })
    local seenCombo
    ctrl.onOpponentTrickSelect(function(ctx) seenCombo = ctx; return { card = c, partner = d } end)

    local p1, p2 = trickParam(a), trickParam(b)
    hooks[battleMod.PATHS.applyFamSkillCombo].pre(mg, p1, p2, trickCtx())
    eq(seenCombo.combo, true)
    eq(seenCombo.candidate.id, 1)
    eq(seenCombo.partner.id, 2)
    eq(p1.value, c)
    eq(p2.value, d)

    local skipCtx = trickCtx()
    battleMod._reset()
    local ctrl2, hooks2, mg2 = trickRig({ a, b, c, d })
    ctrl2.onOpponentTrickSelect(function() return "skip" end)
    hooks2[battleMod.PATHS.applyFamSkillCombo].pre(mg2, trickParam(a), trickParam(b), skipCtx)
    eq(skipCtx.skipped, true)
end)

test("battle: game-driven decision calls the handler exactly once across activation and apply", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local ctrl, hooks, mg = trickRig({ a, b })
    local count = 0
    ctrl.onOpponentTrickSelect(function() count = count + 1; return 2 end)
    local ability = uobj({ ["Fam Skill Data"] = a })
    hooks[battleMod.PATHS.suggestActivate].post(ability, trickCtx())
    eq(count, 1, "activation runs the handler once")
    eq(ability["Fam Skill Data"], b)
    local acceptCtx = trickCtx()
    hooks[battleMod.PATHS.suggestAccept].pre(ability, acceptCtx)
    eq(acceptCtx.skipped, false)
    local param = trickParam(b)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, param, trickCtx())
    eq(count, 1, "ApplyFamSkill reuses the activation decision")
    eq(param.setCalls, 0, "the already-written override is not rewritten")
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, trickParam(a), trickCtx())
    eq(count, 2, "a later unrelated apply is a new decision")

    battleMod._reset()
    local ctrlNil, hooksNil, mgNil = trickRig({ a, b })
    local nilCount = 0
    ctrlNil.onOpponentTrickSelect(function() nilCount = nilCount + 1; return nil end)
    local abilityNil = uobj({ ["Fam Skill Data"] = a })
    hooksNil[battleMod.PATHS.suggestActivate].post(abilityNil, trickCtx())
    hooksNil[battleMod.PATHS.suggestAccept].pre(abilityNil, trickCtx())
    hooksNil[battleMod.PATHS.applyFamSkill].pre(mgNil, trickParam(a), trickCtx())
    eq(nilCount, 1, "vanilla activation decision is not re-run at apply time")
    eq(abilityNil["Fam Skill Data"], a)

    battleMod._reset()
    local ctrlLua, hooksLua, mgLua = trickRig({ a, b })
    local luaCount = 0
    ctrlLua.onOpponentTrickSelect(function() luaCount = luaCount + 1; return 2 end)
    local abilityLua = uobj({ ["Fam Skill Data"] = a })
    hooksLua[battleMod.PATHS.suggestActivate].post(abilityLua, trickCtx())
    hooksLua[battleMod.PATHS.applyFamSkill].pre(mgLua, trickParam(b), trickCtx())
    eq(luaCount, 1, "Lua-driven Accept deferral does not re-run the activation handler")
end)

test("battle: removing or disabling a decision before Accept restores vanilla data and skip", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local ctrl, hooks, mg = trickRig({ a, b })
    mg.LastSuggestedFamSkill = a
    local count = 0
    local off = ctrl.onOpponentTrickSelect(function() count = count + 1; return 2 end)
    local ability = uobj({ ["Fam Skill Data"] = a })
    hooks[battleMod.PATHS.suggestActivate].post(ability, trickCtx())
    eq(ability["Fam Skill Data"], b)
    eq(mg.LastSuggestedFamSkill, b)
    eq(off(), true)
    eq(count, 1)
    eq(ability["Fam Skill Data"], a, "unsubscribe before Accept restores the proposed card")
    eq(mg.LastSuggestedFamSkill, a)
    local acceptCtx = trickCtx()
    hooks[battleMod.PATHS.suggestAccept].pre(ability, acceptCtx)
    eq(acceptCtx.skipped, false, "stale skip cannot fire after removal")
    local param = trickParam(a)
    hooks[battleMod.PATHS.applyFamSkill].pre(mg, param, trickCtx())
    eq(param.setCalls, 0, "no listener means no apply-time override")

    battleMod._reset()
    local ctrlSkip, hooksSkip, mgSkip = trickRig({ a, b })
    mgSkip.LastSuggestedFamSkill = a
    local offSkip = ctrlSkip.onOpponentTrickSelect(function() return "skip" end)
    local abilitySkip = uobj({ ["Fam Skill Data"] = a })
    hooksSkip[battleMod.PATHS.suggestActivate].post(abilitySkip, trickCtx())
    offSkip()
    local skipCtx = trickCtx()
    hooksSkip[battleMod.PATHS.suggestAccept].pre(abilitySkip, skipCtx)
    eq(skipCtx.skipped, false, "removed skip handler cannot cancel the Accept")
    eq(abilitySkip["Fam Skill Data"], a)

    battleMod._reset()
    local ctrlReset, hooksReset, mgReset = trickRig({ a, b })
    mgReset.LastSuggestedFamSkill = a
    ctrlReset.onOpponentTrickSelect(function() return 2 end)
    local abilityReset = uobj({ ["Fam Skill Data"] = a })
    hooksReset[battleMod.PATHS.suggestActivate].post(abilityReset, trickCtx())
    ctrlReset.reset()
    eq(abilityReset["Fam Skill Data"], a, "reset restores the in-flight decision")
    eq(mgReset.LastSuggestedFamSkill, a)
    local afterReset = trickParam(a)
    hooksReset[battleMod.PATHS.applyFamSkill].pre(mgReset, afterReset, trickCtx())
    eq(afterReset.setCalls, 0, "reset removed the listener")
end)

test("battle: reused abilities start a fresh decision and invalid abilities are isolated", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local ctrl, hooks, _mg = trickRig({ a, b })
    local count = 0
    ctrl.onOpponentTrickSelect(function() count = count + 1; return 2 end)
    local ability = uobj({ ["Fam Skill Data"] = a })
    hooks[battleMod.PATHS.suggestActivate].post(ability, trickCtx())
    eq(count, 1)
    eq(ability["Fam Skill Data"], b)
    ability["Fam Skill Data"] = a -- game reuses the same ability object for a new proposal
    hooks[battleMod.PATHS.suggestActivate].post(ability, trickCtx())
    eq(count, 2, "reused ability does not serve the previous decision")
    eq(ability["Fam Skill Data"], b)

    local before = 0
    for _ in pairs(ctrl._state.opponentAbilityDecisions) do before = before + 1 end
    local invalid = uobj({})
    hooks[battleMod.PATHS.suggestActivate].post(invalid, trickCtx())
    local after = 0
    for _ in pairs(ctrl._state.opponentAbilityDecisions) do after = after + 1 end
    eq(after, before, "invalid ability does not store a decision")
end)

test("battle: removing one AI owner falls back without overwriting passive owners or external fields", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local c = famCard({ _fullName = "/Game/C", SkillItemID = 3 })
    local ctrl, hooks, mg = trickRig({ a, b, c })
    mg.LastSuggestedFamSkill = a
    local x = uobj({ ["Fam Skill Data"] = a })
    local passiveCalls = 0
    local passive = ctrl.onOpponentTrickSelect(function() passiveCalls = passiveCalls + 1 end)
    local off = ctrl.onOpponentTrickSelect(function() return 2 end)
    hooks[battleMod.PATHS.suggestActivate].post(x, trickCtx())
    eq(x["Fam Skill Data"], b)
    eq(mg.LastSuggestedFamSkill, b)
    eq(off(), true)
    eq(x["Fam Skill Data"], a, "override owner removal restores the proposed card while passive owner remains")
    eq(mg.LastSuggestedFamSkill, a)
    eq(passiveCalls, 1, "removal does not re-run surviving callbacks")

    -- Independent external changes are not overwritten by the remaining cleanup.
    x["Fam Skill Data"] = c
    mg.LastSuggestedFamSkill = c
    eq(passive(), true)
    eq(x["Fam Skill Data"], c, "external ability value survives")
    eq(mg.LastSuggestedFamSkill, c, "external last-suggested value survives")

    -- External nil is also an external value and must not be overwritten.
    local ctrl2, hooks2, mg2 = trickRig({ a, b, c })
    mg2.LastSuggestedFamSkill = a
    local x2 = uobj({ ["Fam Skill Data"] = a })
    local off2 = ctrl2.onOpponentTrickSelect(function() return 2 end)
    hooks2[battleMod.PATHS.suggestActivate].post(x2, trickCtx())
    eq(x2["Fam Skill Data"], b)
    x2["Fam Skill Data"] = nil
    mg2.LastSuggestedFamSkill = nil
    off2()
    eq(x2["Fam Skill Data"], nil, "external nil ability survives")
    eq(mg2.LastSuggestedFamSkill, nil, "external nil last-suggested survives")

    -- Guards are independent per field.
    local ctrl3, hooks3, mg3 = trickRig({ a, b, c })
    mg3.LastSuggestedFamSkill = a
    local x3 = uobj({ ["Fam Skill Data"] = a })
    local off3 = ctrl3.onOpponentTrickSelect(function() return 2 end)
    hooks3[battleMod.PATHS.suggestActivate].post(x3, trickCtx())
    x3["Fam Skill Data"] = c -- only ability changed externally
    off3()
    eq(x3["Fam Skill Data"], c, "externally changed ability is left alone")
    eq(mg3.LastSuggestedFamSkill, a, "still-owned last-suggested field restores independently")
end)

test("battle: three AI owners, same-ID cards and out-of-order removal fall back to exact surviving actions", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b1 = famCard({ _fullName = "/Game/B1", SkillItemID = 2 })
    local b2 = famCard({ _fullName = "/Game/B2", SkillItemID = 2 })
    local c = famCard({ _fullName = "/Game/C", SkillItemID = 3 })
    local ctrl, hooks, mg = trickRig({ a, b1, b2, c })
    mg.LastSuggestedFamSkill = a
    local x = uobj({ ["Fam Skill Data"] = a })
    local calls = { first = 0, second = 0, third = 0 }
    local first = ctrl.onOpponentTrickSelect(function() calls.first = calls.first + 1; return 2 end)
    local second = ctrl.onOpponentTrickSelect(function() calls.second = calls.second + 1; return 3 end)
    local third = ctrl.onOpponentTrickSelect(function() calls.third = calls.third + 1; return { index = 3 } end)
    hooks[battleMod.PATHS.suggestActivate].post(x, trickCtx())
    eq(x["Fam Skill Data"], b2, "last owner selects the exact duplicate instance")
    eq(calls.first, 1)
    eq(calls.second, 1)
    eq(calls.third, 1)

    first()
    eq(x["Fam Skill Data"], b2, "removing the first owner leaves the latest active action")
    eq(calls.first, 1, "no callback replay on first removal")
    third()
    eq(x["Fam Skill Data"], c, "removing latest owner falls back to the surviving middle owner")
    eq(mg.LastSuggestedFamSkill, c)
    eq(calls.second, 1)
    eq(calls.third, 1, "no callback replay on fallback")
    second()
    eq(x["Fam Skill Data"], a, "removing the last owner restores the proposal")
    eq(mg.LastSuggestedFamSkill, a)
end)

test("battle: skip owners fall back to cards and card owners fall back to skip without replaying callbacks", function()
    local a = famCard({ _fullName = "/Game/A", SkillItemID = 1 })
    local b = famCard({ _fullName = "/Game/B", SkillItemID = 2 })
    local c = famCard({ _fullName = "/Game/C", SkillItemID = 3 })
    local ctrl, hooks, mg = trickRig({ a, b, c })
    mg.LastSuggestedFamSkill = a
    local x = uobj({ ["Fam Skill Data"] = a })
    local skipCalls, cardCalls = 0, 0
    local skipOff = ctrl.onOpponentTrickSelect(function() skipCalls = skipCalls + 1; return "skip" end)
    local cardOff = ctrl.onOpponentTrickSelect(function() cardCalls = cardCalls + 1; return 2 end)
    hooks[battleMod.PATHS.suggestActivate].post(x, trickCtx())
    eq(x["Fam Skill Data"], b, "later card override wins over earlier skip")
    cardOff()
    eq(x["Fam Skill Data"], a, "removing card owner exposes the surviving skip (no card override)")
    eq(skipCalls, 1)
    eq(cardCalls, 1)
    local acceptCtx = trickCtx()
    hooks[battleMod.PATHS.suggestAccept].pre(x, acceptCtx)
    eq(acceptCtx.skipped, true, "surviving skip still fires on Accept")
    skipOff()
    eq(x["Fam Skill Data"], a)

    battleMod._reset()
    local ctrl2, hooks2, mg2 = trickRig({ a, b, c })
    mg2.LastSuggestedFamSkill = a
    local y = uobj({ ["Fam Skill Data"] = a })
    local s2, c2 = 0, 0
    local skip2 = ctrl2.onOpponentTrickSelect(function() s2 = s2 + 1; return "skip" end)
    local card2 = ctrl2.onOpponentTrickSelect(function() c2 = c2 + 1; return 2 end)
    hooks2[battleMod.PATHS.suggestActivate].post(y, trickCtx())
    card2()
    eq(y["Fam Skill Data"], a)
    skip2()
    eq(y["Fam Skill Data"], a)

    -- A card owner under a skip owner becomes effective when the skip owner is removed.
    battleMod._reset()
    local ctrl3, hooks3, mg3 = trickRig({ a, b, c })
    mg3.LastSuggestedFamSkill = a
    local z = uobj({ ["Fam Skill Data"] = a })
    local skip3 = ctrl3.onOpponentTrickSelect(function() return "skip" end)
    local card3 = ctrl3.onOpponentTrickSelect(function() return 2 end)
    hooks3[battleMod.PATHS.suggestActivate].post(z, trickCtx())
    eq(z["Fam Skill Data"], b)
    skip3()
    eq(z["Fam Skill Data"], b, "removing earlier skip leaves later card owner")
    card3()
    eq(z["Fam Skill Data"], a)
end)

---------------------------------------------------------------------------------------------------
-- H02: hand limit and overflow UI fallback
---------------------------------------------------------------------------------------------------

local function handLimitRig(initialItems, reachableCount, opts)
    opts = opts or {}
    local items = {}
    for i, v in ipairs(initialItems or {}) do items[i] = v end
    local hooks = {}
    local pp = opts.pp or uobj({
        BaseHandLimit = 2,
        CurrentSkillItems = makeArr(items),
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
    })
    local panels = { created = 0, destroyed = 0, cleared = 0, live = nil, texts = {}, buttons = {} }
    local widget = uobj({
        ActivatableSkillDatas = makeArr({ table.unpack(items or {}, 1, math.min(reachableCount or #items, #items)) }),
        IsInViewport = function() return true end,
    })
    local ui = {
        panel = function(panelOpts)
            panels.created = panels.created + 1
            local p = { opts = panelOpts, lines = {}, buttons = {}, destroyed = false }
            function p:text(t)
                self.lines[#self.lines + 1] = t
                panels.texts[#panels.texts + 1] = t
            end
            function p:button(label, fn)
                local row = { label = label, fn = fn, panel = self }
                self.buttons[#self.buttons + 1] = row
                panels.buttons[#panels.buttons + 1] = row
            end
            function p:show() self.visible = true end
            function p:hide() self.visible = false end
            function p:clear(title)
                panels.cleared = panels.cleared + 1
                self.lines = {}
                self.buttons = {}
                if title ~= nil then self.opts.title = title end
            end
            function p:destroy()
                self.destroyed = true
                panels.destroyed = panels.destroyed + 1
                if panels.live == self then panels.live = nil end
            end
            panels.live = p
            return p
        end,
    }
    local mg = opts.mg or uobj({
        MainGameRule = uobj({}), Player = uobj({}), Bartender = uobj({}),
        CanUseTrick = function() return opts.canUse ~= false end,
    })
    local ability = opts.ability or uobj({
        OnSelected_Card = function(self, card)
            if type(opts.onSelect) == "function" then return opts.onSelect(card) end
        end,
    })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then
                return { opts.getPP and opts.getPP() or pp }
            end
            if cls == "BCS_HandCardsWidget" then return { widget } end
            if cls == "GA_MainGameState_SelectTrickCard_C" then return { ability } end
            if cls == "BCS_MainGameSubsystem" then return { mg } end
            return {}
        end,
        registerHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1 end,
    })
    return ctrl, hooks, pp, ui, panels, widget
end

local function probeHandHooks(hooks, pp)
    local out = {}
    for _, key in ipairs({ "getHandLimit", "getBaseHandLimit", "getRemainingHandCapacity", "getHandOverflowCount" }) do
        local ctx = trickCtx()
        local hook = hooks[battleMod.PATHS[key]]
        if hook and hook.pre then hook.pre(pp or uobj({}), ctx) end
        out[key] = ctx.returns
    end
    return out
end

test("battle: setHandLimit overrides native limits for 0, 1, 2, 3+ and restores on clear", function()
    for _, value in ipairs({ 0, 1, 2, 3, 7 }) do
        local ctrl, hooks, pp = handLimitRig({})
        local tok = assert(ctrl.setHandLimit(value))
        eq(pp.BaseHandLimit, value, "backing property is the value the game reads")
        local ctx = trickCtx()
        hooks[battleMod.PATHS.getHandLimit].pre(uobj({}), ctx)
        eq(ctx.returns[#ctx.returns], value)
        local ctxBase = trickCtx()
        hooks[battleMod.PATHS.getBaseHandLimit].pre(uobj({}), ctxBase)
        eq(ctxBase.returns[#ctxBase.returns], value)
        eq(tok:value(), value)
        eq(tok:active(), true)
        eq(tok:clear(), true)
        eq(pp.BaseHandLimit, 2, "clear restores the vanilla backing property")
        local after = trickCtx()
        hooks[battleMod.PATHS.getHandLimit].pre(uobj({}), after)
        eq(#after.returns, 0, "clear restores the vanilla getter")
    end
end)

test("battle: setHandLimit nil is unlimited and token:set changes the active limit", function()
    local ctrl, hooks, pp = handLimitRig({})
    local tok = assert(ctrl.setHandLimit(nil))
    eq(pp.BaseHandLimit, 9999)
    eq(tok:unlimited(), true)
    eq(tok:value(), nil)
    local ctx = trickCtx()
    hooks[battleMod.PATHS.getHandLimit].pre(uobj({}), ctx)
    eq(ctx.returns[#ctx.returns], 9999)
    eq(tok:set(4), true)
    eq(tok:value(), 4)
    eq(pp.BaseHandLimit, 4)
    eq(tok:unlimited(), false)
    local ctx2 = trickCtx()
    hooks[battleMod.PATHS.getHandLimit].pre(uobj({}), ctx2)
    eq(ctx2.returns[#ctx2.returns], 4)
    eq(tok:set(-1), false)
    eq(tok:value(), 4, "rejected set leaves the active value")
    eq(ctrl.setHandLimit(-1), nil)
    eq(ctrl.setHandLimit(1.5), nil)
    eq(ctrl.setHandLimit("3"), nil)
end)

test("battle: hand limit owners are layered and out-of-order clear keeps the latest active value", function()
    local ctrl, hooks, pp = handLimitRig({})
    local a = assert(ctrl.setHandLimit(3))
    local b = assert(ctrl.setHandLimit(5))
    local function current()
        local ctx = trickCtx(); hooks[battleMod.PATHS.getHandLimit].pre(uobj({}), ctx)
        return ctx.returns[#ctx.returns]
    end
    eq(current(), 5)
    eq(pp.BaseHandLimit, 5)
    eq(a:clear(), true)
    eq(current(), 5, "clearing the older owner leaves the latest")
    eq(pp.BaseHandLimit, 5)
    eq(b:clear(), true)
    eq(pp.BaseHandLimit, 2)
    local none = trickCtx(); hooks[battleMod.PATHS.getHandLimit].pre(uobj({}), none)
    eq(#none.returns, 0)
end)

test("battle: hand limit clear preserves an independent BaseHandLimit change", function()
    local ctrl, _hooks, pp = handLimitRig({})
    local tok = assert(ctrl.setHandLimit(5))
    eq(pp.BaseHandLimit, 5)
    pp.BaseHandLimit = 9 -- another owner changed the property after this token applied
    eq(tok:clear(), true)
    eq(pp.BaseHandLimit, 9, "cleanup must not overwrite an independent change")
end)

test("battle: overflow UI lists cards the native hand cannot reach as selectable buttons and cleans up", function()
    local cards = {}
    for i = 1, 5 do cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i }) end
    local selected
    local ctrl, _hooks, pp, ui, panels = handLimitRig(cards, 2, {
        onSelect = function(card) selected = card end,
    })
    local tok = assert(ctrl.setHandLimit(5, { ui = ui }))
    truthy(panels.live ~= nil, "overflow panel created")
    local labels = {}
    for _, row in ipairs(panels.live.buttons) do labels[#labels + 1] = row.label end
    local joined = table.concat(labels, "\n")
    eq(#labels, 3, "three cards beyond the two native slots")
    T.contains(joined, "Use ID 3 Card 3")
    T.contains(joined, "Use ID 5 Card 5")
    local use3
    for _, row in ipairs(panels.live.buttons) do
        if row.label:find("Use ID 3", 1, true) then use3 = row end
    end
    truthy(use3 ~= nil)
    use3.fn()
    eq(selected, cards[3], "button invokes the real card-selection consumer with the exact card")
    eq(tok:clear(), true)
    truthy(panels.live == nil, "panel destroyed on clear")
    eq(panels.destroyed, 1)
    eq(#pp.CurrentSkillItems, 5, "clearing the limit never drops cards")
end)

test("battle: overflow UI refresh is idempotent and bounded across repeated hand changes", function()
    local cards = {}
    for i = 1, 6 do cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i }) end
    local ctrl, hooks, pp, ui, panels, widget = handLimitRig(cards, 2)
    local tok = assert(ctrl.setHandLimit(6, { ui = ui }))
    eq(panels.created, 1)
    hooks[battleMod.PATHS.addCurrentSkillItem].post(uobj({}))
    hooks[battleMod.PATHS.addCurrentSkillItem].post(uobj({}))
    eq(panels.created, 1, "unchanged hand does not rebuild the panel")

    table.remove(pp.CurrentSkillItems)
    widget.ActivatableSkillDatas = makeArr({ pp.CurrentSkillItems[1], pp.CurrentSkillItems[2] })
    hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    eq(panels.created, 1, "changed hand reuses the panel")
    eq(panels.cleared, 1, "changed hand rebuilds rows through panel:clear")
    eq(panels.destroyed, 0, "the panel itself is retained")
    truthy(panels.live ~= nil)
    eq(tok:clear(), true)
    eq(panels.live, nil)
end)

test("battle: overflow UI pages beyond the viewport, selects exact duplicate identity, and handles failures and changes", function()
    local cards = {}
    for i = 1, 9 do cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i }) end
    cards[8].SkillItemID = 7
    cards[9].SkillItemID = 7
    local hand = {}
    for i = 1, #cards do hand[i] = cards[i] end
    local selected, removed = {}, {}
    local state = { canUse = true, throwErr = false }
    local ppRef
    local ability = uobj({
        OnSelected_Card = function(_, card)
            if state.throwErr then error("native select failed") end
            selected[#selected + 1] = card
            for i = #hand, 1, -1 do
                if hand[i] == card then table.remove(hand, i); removed[#removed + 1] = card; break end
            end
            if ppRef then
                for i = #ppRef.CurrentSkillItems, 1, -1 do
                    if ppRef.CurrentSkillItems[i] == card then table.remove(ppRef.CurrentSkillItems, i); break end
                end
            end
        end,
    })
    local mg = uobj({
        MainGameRule = uobj({}), Player = uobj({}), Bartender = uobj({}),
        CanUseTrick = function() return state.canUse end,
    })
    local ctrl, hooks, pp, ui, panels, widget = handLimitRig(hand, 2, { mg = mg, ability = ability })
    ppRef = pp
    local tok = assert(ctrl.setHandLimit(10, { ui = ui }))
    eq(panels.live.buttons[#panels.live.buttons].label, "Overflow next")
    eq(#panels.live.buttons, 6, "five selectable cards plus next-page control")
    local page1 = panels.live
    local nextRow
    for _, row in ipairs(page1.buttons) do if row.label == "Overflow next" then nextRow = row end end
    truthy(nextRow ~= nil)
    nextRow.fn()
    eq(panels.live, page1, "page changes reuse the panel")
    eq(panels.cleared, 1, "page change rebuilds rows through panel:clear")
    truthy(panels.live ~= nil)
    eq(#panels.live.buttons, 3, "two selectable cards plus previous-page control")
    local page2 = panels.live
    local dupLabel
    for _, row in ipairs(page2.buttons) do
        if row.label:find("Use ID 7", 1, true) then dupLabel = row end
    end
    truthy(dupLabel ~= nil)
    dupLabel.fn()
    eq(#selected, 1, "selecting a card invokes the consumer")
    eq(#removed, 1)
    eq(removed[1], cards[9], "the page button keeps the exact duplicate instance")
    for i = 1, #cards do
        if i ~= 9 then
            local found = false
            for _, item in ipairs(hand) do if item == cards[i] then found = true end end
            eq(found, true, "unrelated card survives")
        end
    end
    -- independent removal changes the page contents
    local beforeIndependent = panels.live
    local clearedBefore = panels.cleared
    table.remove(hand, 1)
    table.remove(pp.CurrentSkillItems, 1)
    hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    eq(panels.live, beforeIndependent, "independent hand change reuses the panel")
    truthy(panels.cleared > clearedBefore, "independent hand change refreshes the panel rows")
    local stale = false
    for _, row in ipairs(panels.live.buttons) do if row.label:find("Use ID 1", 1, true) then stale = true end end
    eq(stale, false, "removed card is no longer offered")
    -- native usability rejection keeps the card and panel
    state.canUse = false
    local beforeCount = #hand
    local useRow
    for _, row in ipairs(panels.live.buttons) do
        if row.label:find("Use ID", 1, true) then useRow = row; break end
    end
    truthy(useRow ~= nil)
    useRow.fn()
    eq(#hand, beforeCount)
    truthy(panels.live ~= nil, "panel remains after rejected selection")
    truthy(ctrl._state.lastOverflowSelect ~= nil and ctrl._state.lastOverflowSelect.ok == false)
    -- native call failure is contained
    state.canUse = true
    state.throwErr = true
    local panel2 = panels.live
    local useRow2
    for _, row in ipairs(panel2.buttons) do
        if row.label:find("Use ID", 1, true) then useRow2 = row; break end
    end
    truthy(useRow2 ~= nil)
    useRow2.fn()
    eq(#hand, beforeCount)
    truthy(panels.live ~= nil)
    eq(ctrl._state.lastOverflowSelect.ok, false)
    eq(tok:clear(), true)
    truthy(panels.live == nil)
    eq(panels.created, panels.destroyed + 0, "all overflow panels released by the time limit is cleared")
end)

test("battle: hand limit rejects non-finite and out-of-range native values", function()
    local ctrl, _hooks, pp = handLimitRig({})
    eq(ctrl.setHandLimit(math.huge), nil)
    eq(ctrl.setHandLimit(-math.huge), nil)
    eq(ctrl.setHandLimit(0 / 0), nil)
    eq(ctrl.setHandLimit(2147483648), nil)
    local tok = assert(ctrl.setHandLimit(2147483647))
    eq(pp.BaseHandLimit, 2147483647)
    eq(tok:set(math.huge), false)
    eq(tok:set(2147483648), false)
    eq(tok:value(), 2147483647, "rejected set keeps the previous value")
    eq(tok:clear(), true)
    eq(pp.BaseHandLimit, 2)
end)

test("battle: hand limit rebases an external BaseHandLimit change and restores it in either clear order", function()
    local ctrl, _hooks, pp = handLimitRig({})
    local a = assert(ctrl.setHandLimit(4))
    pp.BaseHandLimit = 7
    local b = assert(ctrl.setHandLimit(6))
    eq(pp.BaseHandLimit, 6)
    eq(b:clear(), true)
    eq(pp.BaseHandLimit, 4, "remaining owner still applies its limit")
    eq(a:clear(), true)
    eq(pp.BaseHandLimit, 7, "out-of-order cleanup restores the independent change")

    ctrl, _hooks, pp = handLimitRig({})
    a = assert(ctrl.setHandLimit(4))
    pp.BaseHandLimit = 8
    b = assert(ctrl.setHandLimit(6))
    eq(a:clear(), true)
    eq(pp.BaseHandLimit, 6)
    eq(b:clear(), true)
    eq(pp.BaseHandLimit, 8, "latest owner clear restores the independent change")
end)

test("battle: hand limit recaptures the baseline when the progress object changes", function()
    local function makePP(value)
        local pp = uobj({
            CurrentSkillItems = makeArr({}),
            GetHandLimit = function(self) return self.BaseHandLimit end,
            GetBaseHandLimit = function(self) return self.BaseHandLimit end,
        })
        pp.BaseHandLimit = nil
        local backing = value
        setmetatable(pp, {
            __index = function(_, key) if key == "BaseHandLimit" then return backing end end,
            __newindex = function(t, key, v)
                if key == "BaseHandLimit" then backing = v else rawset(t, key, v) end
            end,
        })
        return pp
    end
    local pp1, pp2 = makePP(2), makePP(11)
    local current = pp1
    local ctrl, _hooks, _pp = handLimitRig({}, 0, { pp = pp1, getPP = function() return current end })
    local tok = assert(ctrl.setHandLimit(5))
    eq(pp1.BaseHandLimit, 5)
    current = pp2
    eq(tok:clear(), true)
    eq(pp1.BaseHandLimit, 5, "old scene is left alone")
    eq(pp2.BaseHandLimit, 11, "new scene keeps its independent baseline")
    local tok2 = assert(ctrl.setHandLimit(3))
    eq(pp2.BaseHandLimit, 3)
    eq(tok2:clear(), true)
    eq(pp2.BaseHandLimit, 11)
end)

test("battle: hand limit write and restore failures are reported instead of swallowed", function()
    local pp = uobj({
        CurrentSkillItems = makeArr({}),
        GetHandLimit = function(self) return self.BaseHandLimit end,
        GetBaseHandLimit = function(self) return self.BaseHandLimit end,
    })
    pp.BaseHandLimit = nil
    local backing, fail = 2, false
    setmetatable(pp, {
        __index = function(_, key) if key == "BaseHandLimit" then return backing end end,
        __newindex = function(t, key, v)
            if key == "BaseHandLimit" then
                if fail then error("native property write denied") end
                backing = v
            else
                rawset(t, key, v)
            end
        end,
    })
    local ctrl, _hooks, _pp = handLimitRig({}, 0, { pp = pp })
    fail = true
    local tok, err = ctrl.setHandLimit(5)
    eq(tok, nil, "failed create returns no token")
    T.contains(tostring(err), "BaseHandLimit")
    eq(backing, 2, "failed create leaves the property untouched")
    eq(#ctrl._state.handLimitRules, 0, "failed create leaves no active rule")

    fail = false
    tok = assert(ctrl.setHandLimit(5))
    fail = true
    local setOk, setErr = tok:set(6)
    eq(setOk, false)
    T.contains(tostring(setErr), "BaseHandLimit")
    eq(tok:value(), 5, "failed set keeps the previous value")
    local clearOk, clearErr = tok:clear()
    eq(clearOk, false)
    T.contains(tostring(clearErr), "BaseHandLimit")
    eq(tok:active(), true, "failed clear keeps the token active")
    fail = false
    eq(tok:clear(), true)
    eq(pp.BaseHandLimit, 2)
end)

test("battle: overflow selection rejects missing, throwing or malformed CanUseTrick", function()
    local cards = {}
    for i = 1, 4 do cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i }) end
    local cases = {
        { name = "missing", fn = nil },
        { name = "throwing", fn = function() error("native usability failed") end },
        { name = "malformed", fn = function() return "yes" end },
    }
    for _, case in ipairs(cases) do
        local selected = 0
        local mg = uobj({ MainGameRule = uobj({}), Player = uobj({}), Bartender = uobj({}) })
        if case.fn ~= nil then mg.CanUseTrick = case.fn end
        local ctrl, _hooks, _pp, ui, panels = handLimitRig(cards, 2, {
            mg = mg, onSelect = function() selected = selected + 1 end,
        })
        local tok = assert(ctrl.setHandLimit(5, { ui = ui }))
        local row
        for _, r in ipairs(panels.live.buttons) do
            if r.label:find("Use ID", 1, true) then row = r; break end
        end
        truthy(row ~= nil, case.name .. ": overflow button exists")
        row.fn()
        eq(selected, 0, case.name .. ": card must not be selected")
        truthy(ctrl._state.lastOverflowSelect ~= nil)
        eq(ctrl._state.lastOverflowSelect.ok, false)
        eq(tok:clear(), true)
    end
end)

test("battle: hand limit cleanup preserves temporary cards and duplicate card identities", function()
    local original = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local duplicate = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local hand = { original, duplicate }
    local hooks = {}
    local pp = uobj({
        BaseHandLimit = 2,
        CurrentSkillItems = makeArr(hand),
        GetCurrentSkillItems = function() return makeArr(hand) end,
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
        MakeSkillItemInstance = function(_, b) return uobj({ SkillItemID = b.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function(_, inst)
            for i = #hand, 1, -1 do
                if hand[i] == inst then table.remove(hand, i); break end
            end
        end,
    })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { original, duplicate } end
            return {}
        end,
        registerHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1 end,
    })
    local temp = assert(ctrl.addTempCard(2, { turns = 0 }))
    eq(#hand, 3)
    local limit = assert(ctrl.setHandLimit(1))
    eq(#hand, 3, "setting a lower limit does not drop cards")
    eq(limit:clear(), true)
    eq(#hand, 3)
    local ok, err = temp:remove()
    eq(ok, true, tostring(err))
    eq(#hand, 2)
    eq(hand[1], original)
    eq(hand[2], duplicate)
end)

test("battle: automatic mod cleanup restores setHandLimit and removes onOpponentTrickSelect", function()
    local hooks = {}
    local pp = uobj({
        BaseHandLimit = 2,
        CurrentSkillItems = makeArr({}),
        GetCurrentSkillItems = function() return makeArr({}) end,
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
    })
    local savedAll, savedReg = _G.FindAllOf, _G.RegisterHook
    _G.FindAllOf = function(cls)
        if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
        return {}
    end
    _G.RegisterHook = function(path, pre, post)
        hooks[path] = { pre = pre, post = post }
        return 1, 2
    end

    battleMod._reset()
    local m = { id = "battle_h02_a5", name = "Battle H02 A5", version = "1.0.0", dir = "/",
        handlers = { config = {}, title = {} }, enabled = true }
    local _, Mod = modenv.create(m, {
        fs = { read = function() return nil end, write = function() return true end },
        getSetting = function() return nil end,
        setSetting = function() return true end,
    })
    -- Ensure real RegisterHook path is used through the facade's shared controller.
    local oldReg = rawget(_G, "RegisterHook")
    _G.RegisterHook = savedReg
    local ok, err = pcall(function()
        local tok = Mod.battle.setHandLimit(5)
        truthy(tok ~= nil)
        eq(pp.BaseHandLimit, 5)
        local listenerCalled = 0
        local off = Mod.battle.onOpponentTrickSelect(function() listenerCalled = listenerCalled + 1; return nil end)
        truthy(type(off) == "function")
        m.enabled = false
        ownership.drain(m.cleanups)
        eq(tok:active(), false)
        eq(pp.BaseHandLimit, 2, "automatic cleanup restores the backing property")
        eq(Mod.battle.setHandLimit(3), nil, "disabled owner cannot apply a new limit")
        eq(Mod.battle.onOpponentTrickSelect(function() end), nil, "disabled owner cannot register a listener")
        listenerCalled = 0
    end)
    _G.RegisterHook = oldReg
    _G.FindAllOf, _G.RegisterHook = savedAll, savedReg
    battleMod._reset()
    if not ok then error(err) end
end)

test("battle: no token and finite large limits 9998/9999/10000/INT32_MAX are not unlimited", function()
    local cards = {
        uobj({ _fullName = "/Game/Card1", SkillItemID = 1 }),
        uobj({ _fullName = "/Game/Card2", SkillItemID = 2 }),
    }
    local ctrl, hooks, pp = handLimitRig(cards, 2)
    local native = probeHandHooks(hooks, pp)
    eq(pp.BaseHandLimit, 2, "no token leaves the native backing property")
    for _, key in ipairs({ "getHandLimit", "getBaseHandLimit", "getRemainingHandCapacity", "getHandOverflowCount" }) do
        eq(#native[key], 0, "no token preserves the native " .. key .. " result")
    end
    for _, value in ipairs({ 9998, 9999, 10000, 2147483647 }) do
        local tok = assert(ctrl.setHandLimit(value))
        eq(pp.BaseHandLimit, value, "finite backing property for " .. value)
        eq(tok:active(), true)
        eq(tok:unlimited(), false, "finite " .. value .. " is not unlimited")
        eq(tok:value(), value)
        local got = probeHandHooks(hooks, pp)
        eq(#got.getHandLimit, 1, "GetHandLimit hook returns for " .. value)
        eq(got.getHandLimit[1], value, "GetHandLimit for " .. value)
        eq(#got.getBaseHandLimit, 1, "GetBaseHandLimit hook returns for " .. value)
        eq(got.getBaseHandLimit[1], value, "GetBaseHandLimit for " .. value)
        eq(#got.getRemainingHandCapacity, 1, "remaining hook returns for " .. value)
        eq(got.getRemainingHandCapacity[1], value - 2, "remaining for " .. value)
        eq(#got.getHandOverflowCount, 1, "overflow hook returns for " .. value)
        eq(got.getHandOverflowCount[1], 0, "overflow for " .. value)
        eq(tok:clear(), true)
        eq(pp.BaseHandLimit, 2, "clear restores backing after " .. value)
        local restored = probeHandHooks(hooks, pp)
        for _, key in ipairs({ "getHandLimit", "getBaseHandLimit", "getRemainingHandCapacity", "getHandOverflowCount" }) do
            eq(#restored[key], 0, "clear restores native " .. key .. " after " .. value)
        end
    end
end)

test("battle: explicit unlimited stays unlimited when the backing value equals finite 9999", function()
    local cards = {
        uobj({ _fullName = "/Game/Card1", SkillItemID = 1 }),
        uobj({ _fullName = "/Game/Card2", SkillItemID = 2 }),
    }
    local ctrl, hooks, pp = handLimitRig(cards, 2)
    local tok = assert(ctrl.setHandLimit(nil))
    eq(pp.BaseHandLimit, 9999)
    eq(tok:unlimited(), true)
    eq(tok:value(), nil)
    eq(tok:active(), true)
    local got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 9999)
    eq(got.getBaseHandLimit[1], 9999)
    eq(got.getRemainingHandCapacity[1], 9999)
    eq(got.getHandOverflowCount[1], 0)
    eq(tok:set(9999), true)
    eq(pp.BaseHandLimit, 9999, "the backing property is unchanged")
    eq(tok:unlimited(), false)
    eq(tok:value(), 9999)
    got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 9999)
    eq(got.getBaseHandLimit[1], 9999)
    eq(got.getRemainingHandCapacity[1], 9997, "finite 9999 subtracts the two cards")
    eq(got.getHandOverflowCount[1], 0)
    eq(tok:set(nil), true)
    eq(pp.BaseHandLimit, 9999, "the backing property is still unchanged")
    eq(tok:unlimited(), true)
    eq(tok:value(), nil)
    got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 9999)
    eq(got.getBaseHandLimit[1], 9999)
    eq(got.getRemainingHandCapacity[1], 9999)
    eq(got.getHandOverflowCount[1], 0)
    eq(tok:clear(), true)
    eq(pp.BaseHandLimit, 2)
    tok = assert(ctrl.setHandLimit(9999))
    got = probeHandHooks(hooks, pp)
    eq(got.getRemainingHandCapacity[1], 9997)
    eq(tok:set(nil), true)
    got = probeHandHooks(hooks, pp)
    eq(got.getRemainingHandCapacity[1], 9999, "switching to unlimited keeps the same backing value")
    eq(got.getHandOverflowCount[1], 0)
    eq(tok:clear(), true)
    eq(pp.BaseHandLimit, 2)
end)

test("battle: finite small caps below the hand size clamp remaining and report overflow", function()
    local cards = {
        uobj({ _fullName = "/Game/Card1", SkillItemID = 1 }),
        uobj({ _fullName = "/Game/Card2", SkillItemID = 2 }),
    }
    local cases = {
        { limit = 0, remaining = 0, overflow = 2 },
        { limit = 1, remaining = 0, overflow = 1 },
        { limit = 2, remaining = 0, overflow = 0 },
        { limit = 3, remaining = 1, overflow = 0 },
        { limit = 5, remaining = 3, overflow = 0 },
    }
    for _, case in ipairs(cases) do
        local ctrl, hooks, pp = handLimitRig(cards, 2)
        local tok = assert(ctrl.setHandLimit(case.limit))
        eq(pp.BaseHandLimit, case.limit)
        eq(tok:active(), true)
        eq(tok:unlimited(), false)
        eq(tok:value(), case.limit)
        local got = probeHandHooks(hooks, pp)
        eq(got.getHandLimit[1], case.limit, "GetHandLimit for " .. case.limit)
        eq(got.getBaseHandLimit[1], case.limit, "GetBaseHandLimit for " .. case.limit)
        eq(got.getRemainingHandCapacity[1], case.remaining, "remaining for " .. case.limit)
        eq(got.getHandOverflowCount[1], case.overflow, "overflow for " .. case.limit)
        eq(tok:clear(), true)
        eq(pp.BaseHandLimit, 2)
    end
end)

test("battle: finite large limits layer and clear in both owner orders", function()
    local cards = {
        uobj({ _fullName = "/Game/Card1", SkillItemID = 1 }),
        uobj({ _fullName = "/Game/Card2", SkillItemID = 2 }),
    }
    local ctrl, hooks, pp = handLimitRig(cards, 2)
    local a = assert(ctrl.setHandLimit(9999))
    local b = assert(ctrl.setHandLimit(10000))
    local got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 10000)
    eq(got.getRemainingHandCapacity[1], 9998)
    eq(got.getHandOverflowCount[1], 0)
    eq(a:clear(), true)
    got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 10000, "older clear leaves the latest owner")
    eq(got.getRemainingHandCapacity[1], 9998)
    eq(pp.BaseHandLimit, 10000)
    eq(b:clear(), true)
    eq(pp.BaseHandLimit, 2)
    got = probeHandHooks(hooks, pp)
    eq(#got.getHandLimit, 0)
    eq(#got.getRemainingHandCapacity, 0)

    ctrl, hooks, pp = handLimitRig(cards, 2)
    a = assert(ctrl.setHandLimit(9999))
    b = assert(ctrl.setHandLimit(10000))
    eq(b:clear(), true)
    got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 9999, "latest clear falls back to the older owner")
    eq(got.getRemainingHandCapacity[1], 9997)
    eq(pp.BaseHandLimit, 9999)
    eq(a:clear(), true)
    eq(pp.BaseHandLimit, 2)

    ctrl, hooks, pp = handLimitRig(cards, 2)
    a = assert(ctrl.setHandLimit(9999))
    b = assert(ctrl.setHandLimit(nil))
    got = probeHandHooks(hooks, pp)
    eq(got.getRemainingHandCapacity[1], 9999)
    eq(got.getHandOverflowCount[1], 0)
    eq(a:clear(), true)
    got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 9999, "unlimited owner still wins")
    eq(got.getRemainingHandCapacity[1], 9999)
    eq(b:clear(), true)
    eq(pp.BaseHandLimit, 2)
end)

test("battle: mod disable restores finite 9999 hand limit and native hook state", function()
    local hooks = {}
    local cards = {
        uobj({ _fullName = "/Game/Card1", SkillItemID = 1 }),
        uobj({ _fullName = "/Game/Card2", SkillItemID = 2 }),
    }
    local pp = uobj({
        BaseHandLimit = 2,
        CurrentSkillItems = makeArr(cards),
        GetCurrentSkillItems = function() return makeArr(cards) end,
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
    })
    local savedAll, savedReg = _G.FindAllOf, _G.RegisterHook
    _G.FindAllOf = function(cls)
        if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
        return {}
    end
    _G.RegisterHook = function(path, pre, post)
        hooks[path] = { pre = pre, post = post }
        return 1, 2
    end
    battleMod._reset()
    local m = { id = "battle_h60_a1", name = "Battle H60 A1", version = "1.0.0", dir = "/",
        handlers = { config = {}, title = {} }, enabled = true }
    local _, Mod = modenv.create(m, {
        fs = { read = function() return nil end, write = function() return true end },
        getSetting = function() return nil end,
        setSetting = function() return true end,
    })
    local ok, err = pcall(function()
        local tok = Mod.battle.setHandLimit(9999)
        truthy(tok ~= nil)
        eq(pp.BaseHandLimit, 9999)
        local got = probeHandHooks(hooks, pp)
        eq(got.getHandLimit[1], 9999)
        eq(got.getBaseHandLimit[1], 9999)
        eq(got.getRemainingHandCapacity[1], 9997)
        eq(got.getHandOverflowCount[1], 0)
        m.enabled = false
        ownership.drain(m.cleanups)
        eq(tok:active(), false)
        eq(pp.BaseHandLimit, 2, "automatic cleanup restores the native cap")
        got = probeHandHooks(hooks, pp)
        for _, key in ipairs({ "getHandLimit", "getBaseHandLimit", "getRemainingHandCapacity", "getHandOverflowCount" }) do
            eq(#got[key], 0, "disabled owner restores native " .. key)
        end
    end)
    _G.FindAllOf, _G.RegisterHook = savedAll, savedReg
    battleMod._reset()
    if not ok then error(err) end
end)

test("battle: hand capacity hooks do not treat a missing hand count as an empty hand", function()
    local ctrl, hooks, pp = handLimitRig({}, 0)
    local tok = assert(ctrl.setHandLimit(9999))
    local got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 9999)
    eq(got.getBaseHandLimit[1], 9999)
    eq(got.getRemainingHandCapacity[1], 9999, "an empty hand leaves the full finite remaining")
    eq(got.getHandOverflowCount[1], 0)
    eq(tok:clear(), true)

    local missing = uobj({
        BaseHandLimit = 2,
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
    })
    ctrl, hooks, pp = handLimitRig({}, 0, { pp = missing })
    tok = assert(ctrl.setHandLimit(9999))
    eq(pp.BaseHandLimit, 9999)
    got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 9999)
    eq(got.getBaseHandLimit[1], 9999)
    eq(#got.getRemainingHandCapacity, 0, "missing count leaves remaining to the native getter")
    eq(#got.getHandOverflowCount, 0, "missing count leaves overflow to the native getter")
    eq(tok:clear(), true)

    local failingArr = { GetArrayNum = function() error("native array count failed") end }
    local failing = uobj({
        BaseHandLimit = 2,
        CurrentSkillItems = failingArr,
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
    })
    ctrl, hooks, pp = handLimitRig({}, 0, { pp = failing })
    tok = assert(ctrl.setHandLimit(9999))
    got = probeHandHooks(hooks, pp)
    eq(got.getHandLimit[1], 9999)
    eq(got.getBaseHandLimit[1], 9999)
    eq(#got.getRemainingHandCapacity, 0, "failed array count leaves remaining to the native getter")
    eq(#got.getHandOverflowCount, 0, "failed array count leaves overflow to the native getter")
    eq(tok:clear(), true)
end)

test("battle: finite 9999 overflow UI lists only unreachable cards and selects them", function()
    local cards = {}
    for i = 1, 5 do
        cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i })
    end
    local selected = {}
    local ctrl, hooks, pp, ui, panels, widget = handLimitRig(cards, 2, {
        onSelect = function(card) selected[#selected + 1] = card end,
    })
    local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
    eq(pp.BaseHandLimit, 9999)
    local got = probeHandHooks(hooks, pp)
    eq(got.getRemainingHandCapacity[1], 9994)
    eq(got.getHandOverflowCount[1], 0)
    truthy(panels.live ~= nil, "unreachable cards open the fallback panel for finite 9999")
    eq(#panels.live.buttons, 3, "only the three cards the native widget cannot reach are offered")
    local labels = {}
    for _, row in ipairs(panels.live.buttons) do labels[#labels + 1] = row.label end
    local joined = table.concat(labels, "\n")
    T.contains(joined, "Use ID 3 Card 3")
    T.contains(joined, "Use ID 5 Card 5")
    truthy(not joined:find("Use ID 1", 1, true), "reachable card 1 is not offered")
    local row = panels.live.buttons[1]
    row.fn()
    eq(#selected, 1)
    eq(selected[1], cards[3])
    eq(ctrl._state.lastOverflowSelect.ok, true)

    widget.ActivatableSkillDatas = makeArr(cards)
    hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    eq(panels.live, nil, "all-reachable cards need no fallback panel")
    eq(panels.created, panels.destroyed, "fallback panels are released")
    eq(tok:clear(), true)
    eq(panels.created, panels.destroyed)

    local two = { cards[1], cards[2] }
    local ctrl2, _hooks2, _pp2, ui2, panels2 = handLimitRig(two, 2)
    local tok2 = assert(ctrl2.setHandLimit(9999, { ui = ui2 }))
    eq(panels2.live, nil, "a two-card hand under finite 9999 needs no overflow entries")
    eq(#panels2.buttons, 0)
    eq(tok2:clear(), true)

    local ctrl3, hooks3, _pp3, ui3, panels3, widget3 = handLimitRig(cards, 2)
    local tok3 = assert(ctrl3.setHandLimit(9999, { ui = ui3 }))
    truthy(panels3.live ~= nil)
    widget3.ActivatableSkillDatas = nil
    hooks3[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    eq(panels3.live, nil, "failed widget read must not list every card as unreachable")
    eq(tok3:clear(), true)
end)

test("battle: failed native hand item and address reads leave capacity hooks untouched", function()
    local function item(i)
        return uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i })
    end
    local function makePp(arr)
        return uobj({
            BaseHandLimit = 2,
            CurrentSkillItems = arr,
            GetHandLimit = function() return 2 end,
            GetBaseHandLimit = function() return 2 end,
        })
    end
    local cases = {}
    cases[#cases + 1] = {
        name = "element reads throw",
        arr = setmetatable({ GetArrayNum = function() return 2 end }, {
            __index = function() error("native element read failed") end,
        }),
    }
    cases[#cases + 1] = {
        name = "second element read throws",
        arr = setmetatable({ GetArrayNum = function() return 2 end, [1] = item(1) }, {
            __index = function(_, key) error("native element read failed: " .. tostring(key)) end,
        }),
    }
    cases[#cases + 1] = {
        name = "second element read is nil",
        arr = { GetArrayNum = function() return 2 end, [1] = item(1) },
    }
    cases[#cases + 1] = {
        name = "address reads throw",
        arr = makeArr({
            uobj({ _fullName = "/Game/A1", SkillItemID = 1,
                GetAddress = function() error("address read failed") end }),
            uobj({ _fullName = "/Game/A2", SkillItemID = 2,
                GetAddress = function() error("address read failed") end }),
        }),
    }
    cases[#cases + 1] = {
        name = "second address read throws",
        arr = makeArr({
            item(1),
            uobj({ _fullName = "/Game/A2", SkillItemID = 2,
                GetAddress = function() error("address read failed") end }),
        }),
    }
    cases[#cases + 1] = {
        name = "second address read is nil",
        arr = makeArr({
            item(1),
            uobj({ _fullName = "/Game/A2", SkillItemID = 2,
                GetAddress = function() return nil end }),
        }),
    }
    for _, case in ipairs(cases) do
        local pp = makePp(case.arr)
        local ctrl, hooks = handLimitRig({}, 0, { pp = pp })
        local tok = assert(ctrl.setHandLimit(9999))
        eq(pp.BaseHandLimit, 9999, case.name .. ": backing property still applied")
        local got = probeHandHooks(hooks, pp)
        eq(got.getHandLimit[1], 9999, case.name .. ": finite getter")
        eq(got.getBaseHandLimit[1], 9999, case.name .. ": finite base getter")
        eq(#got.getRemainingHandCapacity, 0, case.name .. ": remaining pre-hook untouched")
        eq(#got.getHandOverflowCount, 0, case.name .. ": overflow pre-hook untouched")
        eq(tok:clear(), true, case.name .. ": clear succeeds")
        eq(pp.BaseHandLimit, 2, case.name .. ": clear restores backing")
    end

    local empty = makePp(makeArr({}))
    local ctrl, hooks = handLimitRig({}, 0, { pp = empty })
    local tok = assert(ctrl.setHandLimit(9999))
    local got = probeHandHooks(hooks, empty)
    eq(got.getHandLimit[1], 9999)
    eq(got.getBaseHandLimit[1], 9999)
    eq(got.getRemainingHandCapacity[1], 9999, "zero-count empty hand is legitimate")
    eq(got.getHandOverflowCount[1], 0, "zero-count empty hand has no overflow")
    eq(tok:clear(), true)
end)

test("battle: currentItems accepts raw native meta arrays and fails closed before synthesized counts", function()
    local card = uobj({ _fullName = "/Game/Card1", SkillItemID = 1 })
    local rawArr = setmetatable({ GetArrayNum = function() return 1 end }, {
        __index = function(_, key) if key == 1 then return card end end,
    })
    local pp = uobj({
        BaseHandLimit = 2,
        CurrentSkillItems = rawArr,
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
    })
    local ctrl, hooks = handLimitRig({}, 0, { pp = pp })
    local tok = assert(ctrl.setHandLimit(9999))
    local got = probeHandHooks(hooks, pp)
    eq(got.getRemainingHandCapacity[1], 9998, "raw GetArrayNum meta array keeps native-array compatibility")
    eq(got.getHandOverflowCount[1], 0)
    eq(tok:clear(), true)

    local lookups = 0
    local synthArr = setmetatable({}, {
        __index = function(_, key)
            lookups = lookups + 1
            if key == "GetArrayNum" then return function() return 1 end end
            if key == 1 then return card end
        end,
    })
    local synthPp = uobj({
        BaseHandLimit = 2,
        CurrentSkillItems = synthArr,
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
    })
    local ctrl2, hooks2 = handLimitRig({}, 0, { pp = synthPp })
    local tok2 = assert(ctrl2.setHandLimit(9999))
    local got2 = probeHandHooks(hooks2, synthPp)
    eq(got2.getHandLimit[1], 9999)
    eq(got2.getBaseHandLimit[1], 9999)
    eq(#got2.getRemainingHandCapacity, 0, "synthesized count fails closed without manufacturing zero")
    eq(#got2.getHandOverflowCount, 0)
    eq(lookups, 0, "__index is never consulted for a synthesized GetArrayNum")
    eq(tok2:clear(), true)
    eq(synthPp.BaseHandLimit, 2)
end)

test("battle: unreadable native widget hand arrays do not open an all-card overflow panel", function()
    local function cards5()
        local cards = {}
        for i = 1, 5 do
            cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i })
        end
        return cards
    end
    local unreadable = {}
    unreadable[#unreadable + 1] = {
        name = "widget count throws",
        corrupt = function(widget)
            widget.ActivatableSkillDatas = { GetArrayNum = function() error("widget count failed") end }
        end,
    }
    unreadable[#unreadable + 1] = {
        name = "widget elements throw",
        corrupt = function(widget)
            widget.ActivatableSkillDatas = setmetatable({ GetArrayNum = function() return 5 end }, {
                __index = function() error("widget element read failed") end,
            })
        end,
    }
    unreadable[#unreadable + 1] = {
        name = "widget address throws",
        corrupt = function(widget, cards)
            local bad = uobj({ _fullName = "/Game/Bad", SkillItemID = 9,
                GetAddress = function() error("widget address read failed") end })
            widget.ActivatableSkillDatas = makeArr({ cards[1], bad })
        end,
    }
    unreadable[#unreadable + 1] = {
        name = "widget address is nil",
        corrupt = function(widget, cards)
            local bad = uobj({ _fullName = "/Game/Bad", SkillItemID = 9,
                GetAddress = function() return nil end })
            widget.ActivatableSkillDatas = makeArr({ cards[1], bad })
        end,
    }
    unreadable[#unreadable + 1] = {
        name = "widget ForEach and count throw",
        corrupt = function(widget)
            widget.ActivatableSkillDatas = {
                ForEach = function() error("widget foreach failed") end,
                GetArrayNum = function() error("widget count failed") end,
            }
        end,
    }
    for _, case in ipairs(unreadable) do
        local cards = cards5()
        local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2)
        local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
        truthy(panels.live ~= nil, case.name .. ": baseline overflow panel exists")
        case.corrupt(widget, cards)
        hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
        eq(panels.live, nil, case.name .. ": unreadable widget array must not open fallback cards")
        eq(tok:clear(), true, case.name .. ": clear succeeds")
    end

    local cards = cards5()
    local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2)
    local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
    widget.ActivatableSkillDatas = makeArr({ cards[1], cards[3], cards[5] })
    hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    truthy(panels.live ~= nil, "filtered native array keeps the fallback route")
    eq(#panels.live.buttons, 2, "only the two cards the filtered native array cannot reach")
    local labels = {}
    for _, row in ipairs(panels.live.buttons) do labels[#labels + 1] = row.label end
    local joined = table.concat(labels, "\n")
    T.contains(joined, "Use ID 2 Card 2")
    T.contains(joined, "Use ID 4 Card 4")
    truthy(not joined:find("Use ID 1", 1, true), "reachable card 1 is not offered")
    truthy(not joined:find("Use ID 3", 1, true), "reachable card 3 is not offered")
    truthy(not joined:find("Use ID 5", 1, true), "reachable card 5 is not offered")
    eq(tok:clear(), true)

    local emptyCards = cards5()
    local ctrl2, hooks2, _pp2, ui2, panels2, widget2 = handLimitRig(emptyCards, 2)
    local tok2 = assert(ctrl2.setHandLimit(9999, { ui = ui2 }))
    widget2.ActivatableSkillDatas = makeArr({})
    hooks2[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    truthy(panels2.live ~= nil, "a genuinely empty native array is a successful read")
    eq(#panels2.live.buttons, 5, "all five hand cards are unreachable when the native array is empty")
    eq(tok2:clear(), true)
end)

test("battle: plain Lua hand tables require a complete raw numeric sequence", function()
    local function cards5()
        local cards = {}
        for i = 1, 5 do
            cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i })
        end
        return cards
    end
    local holes = {
        { name = "interior nil hole before card 3", build = function(cards)
            return { cards[1], nil, cards[3] }
        end },
        { name = "leading hole at index 1", build = function(cards)
            return { [2] = cards[2], [3] = cards[3], [4] = cards[4], [5] = cards[5] }
        end },
        { name = "middle hole removed after construction", build = function(cards)
            local list = { cards[1], cards[3], cards[4], cards[5] }
            list[2] = nil
            return list
        end },
        { name = "trailing nil after a hole", build = function(cards)
            local list = { cards[1], cards[3], cards[4], cards[5] }
            list[2] = nil
            list[5] = nil
            return list
        end },
        { name = "sparse high key past the prefix", build = function(cards)
            return { [1] = cards[1], [2] = cards[2], [4] = cards[4], [5] = cards[5] }
        end },
        { name = "fractional numeric key", build = function(cards)
            return { [1] = cards[1], [2] = cards[2], [3.5] = cards[3] }
        end },
    }
    for _, case in ipairs(holes) do
        local cards = cards5()
        local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2)
        local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
        truthy(panels.live ~= nil, case.name .. ": baseline overflow panel exists")
        local rowsBefore = #panels.buttons
        widget.ActivatableSkillDatas = case.build(cards)
        hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
        eq(panels.live, nil, case.name .. ": nil hole must not open an all-card panel")
        eq(panels.created, 1, case.name .. ": no replacement fallback panel is built")
        eq(#panels.buttons, rowsBefore, case.name .. ": no fallback card rows are built")
        eq(tok:clear(), true, case.name .. ": clear succeeds")
    end

    local cards = cards5()
    local selected
    local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2, {
        onSelect = function(card) selected = card end,
    })
    local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
    widget.ActivatableSkillDatas = { cards[1], cards[3] }
    hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    truthy(panels.live ~= nil, "a complete plain Lua table keeps the fallback route")
    eq(#panels.live.buttons, 3, "unreachable plain-table cards are listed")
    local labels = {}
    for _, row in ipairs(panels.live.buttons) do labels[#labels + 1] = row.label end
    local joined = table.concat(labels, "\n")
    T.contains(joined, "Use ID 2 Card 2")
    T.contains(joined, "Use ID 4 Card 4")
    T.contains(joined, "Use ID 5 Card 5")
    truthy(not joined:find("Use ID 1", 1, true), "reachable card 1 is not offered")
    truthy(not joined:find("Use ID 3", 1, true), "reachable card 3 is not offered")
    panels.live.buttons[1].fn()
    eq(selected, cards[2], "a plain-table fallback button selects the exact unreachable card")
    eq(tok:clear(), true)

    local cards2 = cards5()
    local ctrl2, hooks2, _pp2, ui2, panels2, widget2 = handLimitRig(cards2, 2)
    local tok2 = assert(ctrl2.setHandLimit(9999, { ui = ui2 }))
    widget2.ActivatableSkillDatas = { cards2[1], cards2[2], cards2[3], cards2[4], cards2[5] }
    hooks2[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    eq(panels2.live, nil, "all plain-table cards reachable need no fallback panel")
    eq(panels2.created, panels2.destroyed, "the baseline plain-table panel is released")

    local cards3 = cards5()
    local ctrl3, hooks3, _pp3, ui3, panels3, widget3 = handLimitRig(cards3, 2)
    local tok3 = assert(ctrl3.setHandLimit(9999, { ui = ui3 }))
    widget3.ActivatableSkillDatas = { cards3[1], cards3[2], label = "plain hand" }
    hooks3[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    truthy(panels3.live ~= nil, "non-numeric metadata does not make a complete plain list malformed")
    eq(#panels3.live.buttons, 3, "metadata keys do not hide the three unreachable cards")
    eq(tok3:clear(), true)

    local malformed = {
        { name = "metadata-only table with n", build = function() return { n = 5 } end },
        { name = "metadata-only label table", build = function() return { label = "plain hand" } end },
        { name = "string numeric-like keys", build = function(cards)
            return { ["1"] = cards[1], ["2"] = cards[2] }
        end },
        { name = "metadata and string numeric-like keys", build = function(cards)
            return { n = 5, ["1"] = cards[1] }
        end },
        { name = "complete numeric prefix and gap", build = function(cards)
            return { cards[1], cards[2], [4] = cards[4] }
        end },
        { name = "complete numeric prefix and fractional key", build = function(cards)
            return { cards[1], cards[2], [3.5] = cards[3] }
        end },
        { name = "complete numeric prefix and zero key", build = function(cards)
            return { cards[1], cards[2], [0] = cards[3] }
        end },
        { name = "complete numeric prefix and negative key", build = function(cards)
            return { cards[1], cards[2], [-1] = cards[3] }
        end },
        { name = "complete numeric prefix and huge key", build = function(cards)
            return { cards[1], cards[2], [math.huge] = cards[3] }
        end },
        { name = "complete numeric prefix and huge finite key", build = function(cards)
            return { cards[1], cards[2], [2147483648] = cards[3] }
        end },
        { name = "numeric keys plus metadata and nil hole", build = function(cards)
            return { cards[1], nil, cards[3], n = 5, label = "plain hand" }
        end },
        { name = "string-key-only mixed with numeric tail", build = function(cards)
            return { ["1"] = cards[1], [2] = cards[2] }
        end },
    }
    for _, case in ipairs(malformed) do
        local cards = cards5()
        local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2)
        local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
        truthy(panels.live ~= nil, case.name .. ": baseline overflow panel exists")
        local rowsBefore = #panels.buttons
        widget.ActivatableSkillDatas = case.build(cards)
        hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
        eq(panels.live, nil, case.name .. ": incomplete plain table must not open an all-card panel")
        eq(panels.created, 1, case.name .. ": no replacement fallback panel is built")
        eq(#panels.buttons, rowsBefore, case.name .. ": no fallback card rows are built")
        eq(tok:clear(), true, case.name .. ": clear succeeds")
    end

    local emptyCards = cards5()
    local ctrlEmpty, hooksEmpty, _ppEmpty, uiEmpty, panelsEmpty, widgetEmpty =
        handLimitRig(emptyCards, 2)
    local tokEmpty = assert(ctrlEmpty.setHandLimit(9999, { ui = uiEmpty }))
    truthy(panelsEmpty.live ~= nil, "empty table: baseline overflow panel exists")
    local rowsEmptyBefore = #panelsEmpty.buttons
    widgetEmpty.ActivatableSkillDatas = {}
    hooksEmpty[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    truthy(panelsEmpty.live ~= nil, "an empty plain table is a complete zero-card hand")
    eq(panelsEmpty.created, 1, "no replacement fallback panel is built for an empty hand")
    eq(#panelsEmpty.buttons, rowsEmptyBefore + 5,
        "zero reachable cards lists all five unreachable hand cards")
    for _, row in ipairs(panelsEmpty.live.buttons) do
        truthy(row.label ~= nil and row.label ~= "", "empty-hand fallback rows have labels")
    end
    eq(tokEmpty:clear(), true, "empty plain table clear succeeds")
end)

local function runPlainMetatableCase(name, build, boundedCalls)
    local cards = {}
    for i = 1, 5 do
        cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i })
    end
    local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2)
    local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
    truthy(panels.live ~= nil, name .. ": baseline overflow panel exists")
    local rowsBefore = #panels.buttons
    local before = boundedCalls()
    widget.ActivatableSkillDatas = build(cards)
    hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    eq(boundedCalls(), before, name .. ": __index is never invoked")
    eq(panels.live, nil, name .. ": metatable plain table must fail closed")
    eq(panels.created, 1, name .. ": no replacement fallback panel is built")
    eq(#panels.buttons, rowsBefore, name .. ": no fallback card rows are built")
    eq(tok:clear(), true, name .. ": clear succeeds")
end

test("battle: plain hand table with finite __index fails closed without fallback", function()
    runPlainMetatableCase("finite metatable __index", function(cards)
        return setmetatable({ cards[1] }, {
            __index = function(_, key)
                if key == 2 then return cards[3] end
            end,
        })
    end, function() return 0 end)
end)

test("battle: plain hand table with bounded always-non-nil __index fails closed without looping", function()
    local calls = 0
    runPlainMetatableCase("bounded always-non-nil metatable __index", function(cards)
        return setmetatable({ cards[1] }, {
            __index = function(_, key)
                if type(key) ~= "number" then return nil end
                calls = calls + 1
                if calls > 64 then error("bounded __index exceeded") end
                return cards[1]
            end,
        })
    end, function() return calls end)
end)

local function metatableCards5()
    local cards = {}
    for i = 1, 5 do
        cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i })
    end
    return cards
end

test("battle: plain hand table finite __index is never consulted for method lookups", function()
    local lookups = 0
    runPlainMetatableCase("finite metatable __index method lookup tracking", function(cards)
        return setmetatable({ cards[1] }, {
            __index = function(_, key)
                lookups = lookups + 1
                if key == 2 then return cards[3] end
            end,
        })
    end, function() return lookups end)
end)

test("battle: plain hand table hostile __index fails closed without raising or stale rows", function()
    local cards = metatableCards5()
    local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2)
    local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
    truthy(panels.live ~= nil, "baseline overflow panel exists")
    local rowsBefore, destroyedBefore = #panels.buttons, panels.destroyed
    local lookups = 0
    widget.ActivatableSkillDatas = setmetatable({ cards[1] }, {
        __index = function(_, key)
            lookups = lookups + 1
            error("hostile __index lookup: " .. tostring(key))
        end,
    })
    local ok, err = pcall(function()
        hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    end)
    eq(ok, true, "hostile __index must not raise out of the hook: " .. tostring(err))
    eq(lookups, 0, "__index is never invoked before rejection")
    eq(panels.live, nil, "stale baseline panel is destroyed")
    eq(panels.created, 1, "no replacement fallback panel is built")
    eq(panels.destroyed, destroyedBefore + 1, "failed closed panel is destroyed")
    eq(#panels.buttons, rowsBefore, "no stale or fallback card rows are added")
    eq(tok:clear(), true, "clear succeeds")
end)

test("battle: plain hand table metatable cannot synthesize GetArrayNum before rejection", function()
    local cards = metatableCards5()
    local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2)
    local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
    truthy(panels.live ~= nil, "baseline overflow panel exists")
    local rowsBefore, destroyedBefore = #panels.buttons, panels.destroyed
    local lookups, countCalls, elementCalls = 0, 0, 0
    widget.ActivatableSkillDatas = setmetatable({}, {
        __index = function(_, key)
            lookups = lookups + 1
            if key == "GetArrayNum" then
                return function()
                    countCalls = countCalls + 1
                    return 5
                end
            end
            if type(key) == "number" then
                elementCalls = elementCalls + 1
                return cards[1]
            end
        end,
    })
    local ok, err = pcall(function()
        hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    end)
    eq(ok, true, "synthesized methods must not raise out of the hook: " .. tostring(err))
    eq(lookups, 0, "_index is never consulted for synthesized methods")
    eq(countCalls, 0, "synthesized GetArrayNum is never called")
    eq(elementCalls, 0, "numeric __index is never honored")
    eq(panels.live, nil, "stale baseline panel is destroyed")
    eq(panels.created, 1, "no replacement fallback panel is built")
    eq(panels.destroyed, destroyedBefore + 1, "failed closed panel is destroyed")
    eq(#panels.buttons, rowsBefore, "no wrong fallback card rows are added")
    eq(tok:clear(), true, "clear succeeds")
end)

test("battle: plain hand table metatable cannot synthesize ForEach before rejection", function()
    local cards = metatableCards5()
    local ctrl, hooks, _pp, ui, panels, widget = handLimitRig(cards, 2)
    local tok = assert(ctrl.setHandLimit(9999, { ui = ui }))
    truthy(panels.live ~= nil, "baseline overflow panel exists")
    local rowsBefore, destroyedBefore = #panels.buttons, panels.destroyed
    local lookups, eachCalls = 0, 0
    widget.ActivatableSkillDatas = setmetatable({}, {
        __index = function(_, key)
            lookups = lookups + 1
            if key == "ForEach" then
                return function(_, fn)
                    eachCalls = eachCalls + 1
                    for i = 1, 5 do fn(nil, cards[i]) end
                end
            end
        end,
    })
    local ok, err = pcall(function()
        hooks[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    end)
    eq(ok, true, "synthesized ForEach must not raise out of the hook: " .. tostring(err))
    eq(lookups, 0, "__index is never consulted for synthesized ForEach")
    eq(eachCalls, 0, "synthesized ForEach is never called")
    eq(panels.live, nil, "stale baseline panel is destroyed")
    eq(panels.created, 1, "no replacement fallback panel is built")
    eq(panels.destroyed, destroyedBefore + 1, "failed closed panel is destroyed")
    eq(#panels.buttons, rowsBefore, "no fallback card rows are added")
    eq(tok:clear(), true, "clear succeeds")
end)

test("battle: plain Lua hand tables accept raw numeric sequences and metadata", function()
    local function cards5()
        local cards = {}
        for i = 1, 5 do
            cards[i] = uobj({ _fullName = "/Game/Card" .. i, SkillItemID = i, ItemName = "Card " .. i })
        end
        return cards
    end
    local cards = cards5()
    local numericOne = cards5()
    local ctrlSingle, hooksSingle, _ppSingle, uiSingle, panelsSingle, widgetSingle =
        handLimitRig(numericOne, 2)
    local tokSingle = assert(ctrlSingle.setHandLimit(9999, { ui = uiSingle }))
    widgetSingle.ActivatableSkillDatas = { [1] = numericOne[1] }
    hooksSingle[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    truthy(panelsSingle.live ~= nil, "numeric [1] is a valid raw sequence and keeps the fallback route")
    eq(#panelsSingle.live.buttons, 4, "numeric [1] lists the four unreachable cards")
    local labelsSingle = {}
    for _, row in ipairs(panelsSingle.live.buttons) do labelsSingle[#labelsSingle + 1] = row.label end
    local joinedSingle = table.concat(labelsSingle, "\n")
    truthy(not joinedSingle:find("Use ID 1", 1, true), "reachable card 1 is not offered for numeric [1]")
    for _, id in ipairs({ 2, 3, 4, 5 }) do
        T.contains(joinedSingle, "Use ID " .. id)
    end
    eq(tokSingle:clear(), true)

    local cardsMeta = cards5()
    local ctrlMeta, hooksMeta, _ppMeta, uiMeta, panelsMeta, widgetMeta = handLimitRig(cardsMeta, 2)
    local tokMeta = assert(ctrlMeta.setHandLimit(9999, { ui = uiMeta }))
    widgetMeta.ActivatableSkillDatas = {
        cardsMeta[1], cardsMeta[2], label = "plain hand", n = 2, ["1"] = "string metadata",
    }
    hooksMeta[battleMod.PATHS.removeCurrentSkillItem].post(uobj({}))
    truthy(panelsMeta.live ~= nil, "metadata beside a complete numeric sequence keeps the fallback route")
    eq(#panelsMeta.live.buttons, 3, "metadata does not hide the three unreachable cards")
    local labelsMeta = {}
    for _, row in ipairs(panelsMeta.live.buttons) do labelsMeta[#labelsMeta + 1] = row.label end
    local joinedMeta = table.concat(labelsMeta, "\n")
    for _, id in ipairs({ 3, 4, 5 }) do
        T.contains(joinedMeta, "Use ID " .. id)
    end
    truthy(not joinedMeta:find("Use ID 1", 1, true), "reachable card 1 is not offered with metadata")
    truthy(not joinedMeta:find("Use ID 2", 1, true), "reachable card 2 is not offered with metadata")
    eq(tokMeta:clear(), true)

    local plainPp = uobj({
        BaseHandLimit = 2,
        CurrentSkillItems = { cards[1], nil, cards[3] },
        GetHandLimit = function() return 2 end,
        GetBaseHandLimit = function() return 2 end,
    })
    local ctrl5, hooks5 = handLimitRig({}, 0, { pp = plainPp })
    local tok5 = assert(ctrl5.setHandLimit(9999))
    eq(plainPp.BaseHandLimit, 9999)
    local got = probeHandHooks(hooks5, plainPp)
    eq(got.getHandLimit[1], 9999)
    eq(got.getBaseHandLimit[1], 9999)
    eq(#got.getRemainingHandCapacity, 0, "a plain-table hand count without GetArrayNum is unavailable")
    eq(#got.getHandOverflowCount, 0, "a plain-table hand count is not treated as zero or partial")
    eq(tok5:clear(), true)
end)

---------------------------------------------------------------------------------------------------
-- H03: glass positions, reversible native glass commands and Femme cap
---------------------------------------------------------------------------------------------------

local function glassCommandRig()
    local pl = uobj({ _fullName = "/Game/Player" })
    local fam = uobj({ _fullName = "/Game/Fam" })
    local pStatus = uobj({
        AlcoholCurrent = 0, AlcoholMax = 15,
        SetAlcoholMax = function(self, value) self.AlcoholMax = value end,
    })
    local fStatus = uobj({
        AlcoholCurrent = 1, AlcoholMax = 6,
        SetAlcoholMax = function(self, value) self.AlcoholMax = value end,
        AddAlcoholMax = function(self, value) self.AlcoholMax = self.AlcoholMax + value end,
    })
    pl.DrinkerStatus, fam.DrinkerStatus = pStatus, fStatus
    local drinks = {
        [10] = uobj({ DrinkID = 10, DrinkName = "Hellmouth", Alcohol = 1 }),
        [20] = uobj({ DrinkID = 20, DrinkName = "Hellquila", Alcohol = 5 }),
        [30] = uobj({ DrinkID = 30, DrinkName = "Water", Alcohol = -3 }),
    }
    local glasses = {}
    local registered = {}
    local registeredActors = {
        Find = function(_, actor)
            local value = registered[actor]
            if value == nil then return nil end
            return { get = function() return value end }
        end,
        Remove = function(_, actor) registered[actor] = nil end,
        Add = function(_, actor, entry) registered[actor] = entry end,
        ForEach = function(_, fn)
            for actor, entry in pairs(registered) do fn(actor, { get = function() return entry end }) end
        end,
    }
    local selectionSubsystem = uobj({ RegisteredActors = registeredActors,
        SelectedActor = nil, SubsystemHoveredActor = nil, CurrentInputMode = 1,
        UnregisterSelectableActor = function(_, actor) registeredActors:Remove(actor) end,
        RegisterSelectableActor = function(_, actor, neighbors, isDefault)
            registeredActors:Add(actor, { Neighbors = neighbors, bIsDefault = isDefault })
        end,
        IsSelectionEnabled = function() return true end,
        -- Model the measured live selection consumer: the subsystem's cursor
        -- handler only selects actors present in RegisteredActors.
        HandleActorBeginCursorOver = function(self, actor)
            if registered[actor] ~= nil then self.SelectedActor = actor end
        end,
        HandleActorEndCursorOver = function(self, actor)
            if self.SelectedActor == actor then self.SelectedActor = nil end
        end,
        GetSelectedActor = function(self) return self.SelectedActor end,
    })
    local function addGlassActor(drinkId, label, x)
        local actor = uobj({
            _fullName = "/Game/BP_Glass_C_" .. tostring(#glasses + 1),
            DrinkData = drinks[drinkId], EffectToDrink = { Multiplier = 1 },
            GlassLabel = label or "", bHidden = false,
            bSelectableByScript = true,
            _loc = { x, -140, 141 },
            K2_GetActorLocation = function(self)
                return { X = self._loc[1], Y = self._loc[2], Z = self._loc[3] }
            end,
            K2_GetActorRotation = function() return { Pitch = 0, Yaw = 0, Roll = 0 } end,
            K2_SetActorLocation = function(self, value) self._loc = { value.X, value.Y, value.Z }; return true end,
            K2_SetActorRotation = function() return true end,
            SetActorHiddenInGame = function(self, hidden) self.bHidden = hidden end,
            SetGlassLabel = function(self, value)
                self.GlassLabel = type(value) == "table" and value:ToString() or value
            end,
            -- Measured live: BP_Glass:CanSelect is a phase/tag predicate
            -- (Bacchus.MainGame.State.PlayerSelectGlass) and does not read
            -- per-actor selection registration.
            CanSelect = function() return true end,
            Select = function(self, who) self.SelectedBy = who end,
        })
        glasses[#glasses + 1] = actor
        registered[actor] = {
            Neighbors = { Left = glasses[#glasses - 1], Right = nil, Up = nil, Down = nil },
            bIsDefault = false,
        }
        return actor
    end
    addGlassActor(20, "", 0)
    addGlassActor(10, "", 26)
    glasses.GetArrayNum = function(self) return #self end
    local handler = uobj({ GlassesOnBoard = glasses })
    handler.ArrangeGlassesSymmetric = function(self, scale)
        for i, glass in ipairs(glasses) do glass._loc = { (i - 1) * 39 * scale, -140, 141 } end
        return true
    end
    handler.RemoveGlassFromBoard = function(self, glass)
        for i = #glasses, 1, -1 do
            if glasses[i] == glass then
                table.remove(glasses, i)
                glass.__valid = false
                return true
            end
        end
        return false
    end
    local selectionCommands = {}
    local mg = uobj({
        _fullName = "/Game/Transient.BCS_MainGameSubsystem",
        MainGameRule = uobj({}), Player = pl, Bartender = fam,
        GlassPlacementHandler = handler,
        AddGlassToBoard = function(self, drink, placer)
            local actor = addGlassActor(drink.DrinkID, "", 52)
            actor.PlacedBy = placer
            return actor
        end,
        MakeDuplicatedDrinkDataAsset = function(_, original)
            return uobj({ DrinkID = original.DrinkID, DrinkName = original.DrinkName,
                Alcohol = original.Alcohol, DefaultAlcohol = original.DefaultAlcohol })
        end,
    })
    local pc = uobj({
        GetViewportSize = function() return nil, 800, 600 end,
        ProjectWorldLocationToScreen = function(_, world)
            return true, { X = world.X + 100, Y = world.Y + 300 }
        end,
    })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true, round = 1 } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_MainGameSubsystem" then return { mg } end
            if cls == "BCS_ActorSelectionSubsystem" then return { selectionSubsystem } end
            if cls == "BCS_ChobiCommand_WaitSelectGlass" then return selectionCommands end
            if cls == "BCS_DrinkDataAsset" then
                return { drinks[10], drinks[20], drinks[30] }
            end
            return {}
        end,
        playerController = function() return pc end,
        worldSubsystem = function(cls, context)
            selectionSubsystem.__calls = selectionSubsystem.__calls or {}
            selectionSubsystem.__calls[#selectionSubsystem.__calls + 1] = { cls = cls, context = context }
            if cls == "/Script/Bacchus.BCS_ActorSelectionSubsystem" and selectionSubsystem then
                return selectionSubsystem
            end
            return nil
        end,
    })
    local function addresses()
        local out = {}
        for _, glass in ipairs(glasses) do out[#out + 1] = tostring(glass) end
        return out
    end
    return ctrl, mg, glasses, pStatus, fStatus, addresses, selectionCommands, selectionSubsystem, registered, pc
end

test("battle: getGlassPositions maps indices to live actors, world points and viewport points", function()
    local ctrl, _mg, glasses = glassCommandRig()
    local positions = ctrl.getGlassPositions()
    eq(#positions, 2)
    for i, entry in ipairs(positions) do
        eq(entry.index, i)
        eq(entry.glass, glasses[i])
        truthy(entry.address ~= nil)
        eq(entry.worldPos.x, glasses[i]._loc[1])
        eq(entry.worldPos.y, -140)
        eq(entry.screenPos.x, glasses[i]._loc[1] + 100)
        eq(entry.screenPos.y, 160)
        eq(entry.screenPos.onScreen, true)
        eq(entry.screenPos.inViewport, true)
    end
    local glassesInfo = ctrl.getGlasses()
    eq(glassesInfo[1].worldPos.x, glasses[1]._loc[1])
    eq(glassesInfo[1].screenPos.x, glasses[1]._loc[1] + 100)
    eq(glassesInfo[1].screenPos.inViewport, true)
end)

test("battle: glass screen positions preserve native false and off-viewport coordinates", function()
    local ctrl, _mg, _glasses, _p, _f, _a, _sc, _ss, _reg, pc = glassCommandRig()
    pc.ProjectWorldLocationToScreen = function()
        return false, { X = 320, Y = 240 }
    end
    local positions = ctrl.getGlassPositions()
    eq(#positions, 2)
    for i, entry in ipairs(positions) do
        eq(entry.screenPos.x, 320)
        eq(entry.screenPos.y, 240)
        eq(entry.screenPos.onScreen, false)
        eq(entry.screenPos.inViewport, false)
    end
    pc.ProjectWorldLocationToScreen = function()
        return true, { X = 900, Y = 250 }
    end
    local glassesInfo = ctrl.getGlasses()
    eq(#glassesInfo, 2)
    for i = 1, 2 do
        eq(glassesInfo[i].screenPos.x, 900)
        eq(glassesInfo[i].screenPos.y, 250)
        eq(glassesInfo[i].screenPos.onScreen, true)
        eq(glassesInfo[i].screenPos.inViewport, false)
    end
end)

test("battle: native glass commands change labels/count/positions and explicit clear restores identity", function()
    local ctrl, _mg, glasses, pStatus, fStatus, addresses = glassCommandRig()
    local original = addresses()
    local originalPositions = ctrl.getGlassPositions()

    local label = assert(ctrl.setGlassLabel("left", "Spicy"))
    eq(tostring(glasses[1].GlassLabel), "Spicy")
    eq(label:clear(), true)
    eq(tostring(glasses[1].GlassLabel), "")

    local added = assert(ctrl.addGlass(20))
    eq(#glasses, 3)
    eq(tostring(glasses[3]), tostring(added.target))
    eq(added:clear(), true)
    eq(#glasses, 2)
    eq(table.concat(addresses(), ","), table.concat(original, ","))

    local victim = glasses[1]
    local removed = assert(ctrl.removeRandomGlass({ index = 1 }))
    eq(#glasses, 1)
    eq(removed.target, victim, "the exact removed actor was kept alive")
    eq(removed.target.bHidden, true)
    eq(removed:clear(), true)
    eq(#glasses, 2)
    eq(table.concat(addresses(), ","), table.concat(original, ","), "exact actors and order restored")
    eq(removed.target.bHidden, false)

    local arranged = assert(ctrl.arrangeGlassesSymmetric(1.0))
    eq(glasses[1]._loc[1], 0)
    eq(glasses[2]._loc[1], 39)
    eq(arranged:clear(), true)
    for i, glass in ipairs(glasses) do
        eq(glass._loc[1], originalPositions[i].worldPos.x)
        eq(glass._loc[2], originalPositions[i].worldPos.y)
        eq(glass._loc[3], originalPositions[i].worldPos.z)
    end

    local broken = assert(ctrl.breakAllGlasses())
    eq(#glasses, 0, "reversible break removes every glass from gameplay board")
    eq(_mg.GlassPlacementHandler.GlassesOnBoard[1], nil)
    eq(broken:clear(), true)
    eq(#glasses, 2)
    eq(table.concat(addresses(), ","), table.concat(original, ","))
    eq(glasses[1].bHidden, false)
    eq(glasses[2].bHidden, false)
    eq(pStatus.AlcoholMax, 15)
    eq(fStatus.AlcoholMax, 6)
end)

test("battle: glass command layers keep conflicting owners, out-of-order clear and external edits", function()
    local ctrl, _mg, glasses = glassCommandRig()
    local a = assert(ctrl.setGlassLabel(1, "A"))
    local b = assert(ctrl.setGlassLabel(1, "B"))
    eq(tostring(glasses[1].GlassLabel), "B")
    eq(a:clear(), true)
    eq(tostring(glasses[1].GlassLabel), "B", "removing the older owner leaves the newer value")
    eq(b:clear(), true)
    eq(tostring(glasses[1].GlassLabel), "")

    local c = assert(ctrl.setGlassLabel(1, "C"))
    glasses[1].GlassLabel = "external"
    eq(c:clear(), true)
    eq(tostring(glasses[1].GlassLabel), "external", "cleanup never overwrites an independent label change")

    local arrange = assert(ctrl.arrangeGlassesSymmetric(2.0))
    glasses[1]._loc = { 999, -140, 141 }
    eq(arrange:clear(), true)
    eq(glasses[1]._loc[1], 999, "externally moved glass keeps its new position")
    eq(glasses[2]._loc[1], 26, "the other arranged glass returns to its exact old position")

    local capA = assert(ctrl.setFamAlcoholMax(20))
    local capB = assert(ctrl.countUpFamAlcoholMax(3))
    eq(ctrl._rt.famDrinker().DrinkerStatus.AlcoholMax, 23)
    eq(capA:clear(), true)
    eq(ctrl._rt.famDrinker().DrinkerStatus.AlcoholMax, 23)
    eq(capB:clear(), true)
    eq(ctrl._rt.famDrinker().DrinkerStatus.AlcoholMax, 6)

    local capC = assert(ctrl.setFamAlcoholMax(20))
    ctrl._rt.famDrinker().DrinkerStatus.AlcoholMax = 30
    eq(capC:clear(), true)
    eq(ctrl._rt.famDrinker().DrinkerStatus.AlcoholMax, 30, "independent cap change survives cleanup")
    eq(capC:clear(), true, "repeated clear is an idempotent no-op")
end)

test("battle: overlapping glass commands preserve external edits made between owners", function()
    local ctrl, _mg, glasses, _pStatus, fStatus = glassCommandRig()
    local labelA = assert(ctrl.setGlassLabel(1, "A"))
    glasses[1].GlassLabel = "external-label"
    local labelB = assert(ctrl.setGlassLabel(1, "B"))
    eq(tostring(glasses[1].GlassLabel), "B")
    eq(labelB:clear(), true)
    eq(tostring(glasses[1].GlassLabel), "external-label")
    eq(labelA:clear(), true)
    eq(tostring(glasses[1].GlassLabel), "external-label", "clearing the superseded owner leaves the external edit")

    local arrangeA = assert(ctrl.arrangeGlassesSymmetric(1.0))
    eq(glasses[2]._loc[1], 39)
    glasses[2]._loc[1] = 999
    local arrangeB = assert(ctrl.arrangeGlassesSymmetric(2.0))
    eq(glasses[2]._loc[1], 78)
    eq(arrangeB:clear(), true)
    eq(glasses[2]._loc[1], 999)
    eq(arrangeA:clear(), true)
    eq(glasses[2]._loc[1], 999, "clearing the superseded arrange keeps the external move")

    local capA = assert(ctrl.setFamAlcoholMax(20))
    fStatus.AlcoholMax = 30
    local capB = assert(ctrl.setFamAlcoholMax(25))
    eq(fStatus.AlcoholMax, 25)
    eq(capB:clear(), true)
    eq(fStatus.AlcoholMax, 30)
    eq(capA:clear(), true)
    eq(fStatus.AlcoholMax, 30, "clearing the superseded cap keeps the independent change")

    local hideA = assert(ctrl.breakAllGlasses())
    -- Board removal, not a hidden flag, is the break-all observable effect.
    eq(#glasses, 0)
    eq(hideA:clear(), true)
    eq(#glasses, 2)
    eq(glasses[1].bHidden, false, "clear preserves independent visibility changes")
end)

test("battle: glass commands handle empty, one and 3+ entries plus invalid inputs", function()
    local ctrl, _mg, glasses = glassCommandRig()
    eq(#glasses, 2)
    eq(ctrl.removeRandomGlass({ index = 3 }), nil)
    eq(ctrl.removeRandomGlass({ index = 0 }), nil)
    eq(ctrl.addGlass(999), nil)
    eq(ctrl.setGlassLabel(9, "missing"), nil)

    local empty = assert(ctrl.breakAllGlasses())
    eq(empty:active(), true)
    eq(empty:clear(), true)

    local oneBreak = assert(ctrl.breakAllGlasses())
    eq(#glasses, 0)
    eq(oneBreak:clear(), true)
    eq(#glasses, 2)
    local threeGlass = assert(ctrl.addGlass(10))
    local fourGlass = assert(ctrl.addGlass(20))
    local allBreak = assert(ctrl.breakAllGlasses())
    eq(#glasses, 0, "3+ actors are removed from active board"); eq(allBreak.actors, 4)
    eq(allBreak:clear(), true)
    eq(#glasses, 4)
    eq(threeGlass:clear(), true); eq(fourGlass:clear(), true)

    local one = assert(ctrl.removeRandomGlass({ index = 1 }))
    eq(#glasses, 1)
    local oneMore = assert(ctrl.removeRandomGlass({ index = 1 }))
    eq(#glasses, 0)
    eq(oneMore:clear(), true)
    eq(#glasses, 1)
    eq(one:clear(), true)
    eq(#glasses, 2)

    local added = assert(ctrl.addGlass(30))
    local added2 = assert(ctrl.addGlass(30))
    eq(#glasses, 4)
    eq(added:clear(), true)
    eq(#glasses, 3)
    eq(added2:clear(), true)
    eq(#glasses, 2)
    local arrangedEmpty = assert(ctrl.arrangeGlassesSymmetric(0.5))
    eq(arrangedEmpty:active(), true)
    eq(arrangedEmpty:clear(), true)
end)

test("battle: reversible glass removal updates active WaitSelectGlass candidates and restores identity", function()
    local ctrl, _mg, glasses, _pStatus, _fStatus, _addresses, commands, selection, registered = glassCommandRig()
    local candidateArray = { glasses[1], glasses[2] }
    candidateArray.GetArrayNum = function(self) return #self end
    candidateArray.RemoveAt = function(self, index) table.remove(self, index + 1) end
    local command = uobj({ CandidateGlasses = candidateArray })
    commands[#commands + 1] = command
    local secondCandidates = { glasses[1], glasses[1], glasses[2] }
    secondCandidates.GetArrayNum = function(self) return #self end
    secondCandidates.RemoveAt = function(self, index) table.remove(self, index + 1) end
    local secondCommand = uobj({ CandidateGlasses = secondCandidates })
    commands[#commands + 1] = secondCommand

    local victim = glasses[1]
    eq(victim:CanSelect(), true, "phase-level CanSelect is true in SelectGlassPlayer")
    selection:HandleActorBeginCursorOver(victim)
    eq(selection:GetSelectedActor(), victim, "selection subsystem selects a registered actor")
    selection:HandleActorEndCursorOver(victim)
    eq(selection:GetSelectedActor(), nil)
    local removed = assert(ctrl.removeRandomGlass({ index = 1 }))
    eq(#glasses, 1)
    eq(registered[victim], nil, "selection subsystem no longer registers the removed actor")
    selection:HandleActorBeginCursorOver(victim)
    eq(selection:GetSelectedActor(), nil, "selection subsystem ignores the removed actor")
    eq(victim:CanSelect(), true, "phase-level CanSelect does not read per-actor registration")
    local survivor = glasses[1]
    eq(#candidateArray, 1)
    eq(candidateArray[1], survivor, "selection consumer keeps the remaining board actor")
    eq(candidateArray[1] == victim, false, "selection consumer no longer offers the removed actor")
    eq(#secondCandidates, 1, "all duplicate candidate entries are removed")
    eq(victim.bSelectableByScript, true, "this reflected render flag is unrelated to actual selection eligibility")
    eq(removed:clear(), true)
    eq(#glasses, 2)
    eq(glasses[1], victim)
    eq(#candidateArray, 2)
    eq(candidateArray[1], victim, "candidate identity and order restored")
    eq(candidateArray[2], glasses[2])
    eq(#secondCandidates, 3)
    eq(secondCandidates[1], victim)
    eq(secondCandidates[2], victim)
    eq(secondCandidates[3], glasses[2])
    eq(victim.bSelectableByScript, true)
    eq(victim:CanSelect(), true, "phase-level CanSelect is unchanged after restore")
    selection:HandleActorBeginCursorOver(victim)
    eq(selection:GetSelectedActor(), victim, "selection subsystem selects the restored actor")
    selection:HandleActorEndCursorOver(victim)
    eq(selection:GetSelectedActor(), nil)
    truthy(registered[victim])
    eq(removed:clear(), true, "repeated clear is a no-op after successful restore")
    local again = assert(ctrl.removeRandomGlass({ target = { glass = victim } }))
    eq(candidateArray[1] == victim, false)
    eq(again:clear(), true)
    eq(candidateArray[1], victim)
end)

test("battle: selection subsystem resolves through GetWorldSubsystem even when class lookup is empty", function()
    local ctrl, _mg, glasses, _p, _f, _addresses, _commands, selection = glassCommandRig()
    local savedFindAll = ctrl._rt.findAll
    ctrl._rt.findAll = function(cls)
        if cls == "BCS_ActorSelectionSubsystem" then return {} end
        return savedFindAll(cls)
    end
    ctrl._rt.findFirst = function() return nil end
    local victim = glasses[1]
    local removed = assert(ctrl.removeRandomGlass({ index = 1 }))
    truthy(selection.__calls and #selection.__calls > 0, "GetWorldSubsystem path was used")
    local last = selection.__calls[#selection.__calls]
    eq(last.cls, "/Script/Bacchus.BCS_ActorSelectionSubsystem")
    truthy(last.context ~= nil, "a live context actor was forwarded")
    eq(removed:clear(), true)
    eq(glasses[1], victim)
    ctrl._rt.findAll = savedFindAll
end)

test("battle: reversible removal unregisters the actual selection subsystem and restores exact neighbors", function()
    local ctrl, _mg, glasses, _p, _f, _addresses, _commands, _selection, registered = glassCommandRig()
    local victim = glasses[1]
    local originalEntry = registered[victim]
    truthy(originalEntry, "glass begins in the actual selection registration map")
    local removed = assert(ctrl.removeRandomGlass({ index = 1 }))
    eq(registered[victim], nil, "registered actor is no longer consumed by selection subsystem")
    eq(#glasses, 1)
    eq(removed:clear(), true)
    truthy(registered[victim], "actor registration is restored")
    for _, field in ipairs({ "Up", "Down", "Left", "Right" }) do
        eq(registered[victim].Neighbors[field], originalEntry.Neighbors[field],
            "restored neighbour object identity: " .. field)
    end
    eq(registered[victim].bIsDefault, originalEntry.bIsDefault)
    eq(glasses[1], victim)

    local second = assert(ctrl.removeRandomGlass({ target = { glass = victim } }))
    local independent = { Neighbors = {}, bIsDefault = false }
    registered[victim] = independent -- independent owner re-registers while removed
    eq(second:clear(), true)
    eq(registered[victim], independent,
        "restoration does not overwrite an independent live registration")
    eq(glasses[1], victim)
end)

test("battle: selection registration absence and malformed map fail closed", function()
    local ctrl, _mg, glasses = glassCommandRig()
    local victim = glasses[1]
    ctrl._rt.actorSelectionSubsystem = function() return nil end
    local token, err = ctrl.removeRandomGlass({ index = 1 })
    eq(token, nil); T.contains(err, "actor selection subsystem is unavailable")
    eq(#glasses, 2); eq(glasses[1], victim); eq(victim.bHidden, false)

    local selection = uobj({ RegisteredActors = {} })
    ctrl._rt.actorSelectionSubsystem = function() return selection end
    token, err = ctrl.removeRandomGlass({ index = 1 })
    eq(token, nil); T.contains(err, "cannot inspect actor selection registration")
    eq(#glasses, 2); eq(glasses[1], victim)
end)

test("battle: selection unregister failure rolls back without changing the board", function()
    local ctrl, _mg, glasses, _p, _f, _addresses, _commands, selection = glassCommandRig()
    local victim = glasses[1]
    local original = selection.UnregisterSelectableActor
    selection.UnregisterSelectableActor = function() error("selection unregistration rejected") end
    local removed, err = ctrl.removeRandomGlass({ index = 1 })
    eq(removed, nil)
    T.contains(err, "selection unregistration rejected")
    eq(#glasses, 2)
    eq(victim.bHidden, false)
    eq(victim.bSelectableByScript, true)
    selection.UnregisterSelectableActor = original
end)

test("battle: glass removal rolls back candidate changes if board removal fails", function()
    local ctrl, _mg, glasses, _pStatus, _fStatus, _addresses, commands = glassCommandRig()
    local candidateArray = { glasses[1], glasses[2] }
    candidateArray.GetArrayNum = function(self) return #self end
    candidateArray.RemoveAt = function(self, index) table.remove(self, index + 1) end
    commands[#commands + 1] = uobj({ CandidateGlasses = candidateArray })
    local brokenCandidates = setmetatable({ length = 2 }, {
        __index = function(self, key)
            if key == "GetArrayNum" then return function() return self.length end end
            if key == "RemoveAt" then return function() error("candidate array mutation rejected") end end
            if key == 1 then return glasses[1] end
            if key == 2 then return glasses[2] end
        end,
    })
    commands[#commands + 1] = uobj({ CandidateGlasses = brokenCandidates })
    local removed = ctrl.removeRandomGlass({ index = 1 })
    eq(removed, nil)
    eq(#glasses, 2)
    eq(glasses[1].bSelectableByScript, true)
    eq(#candidateArray, 2)
    eq(candidateArray[1], glasses[1])
    eq(candidateArray[2], glasses[2])
    eq(glasses[1].bHidden, false)
end)

test("battle: breakAllGlasses reports partial apply and rollback failures without hiding them", function()
    local ctrl, _mg, glasses, _p, _f, _addresses, _commands, _selection, registered = glassCommandRig()
    local first, second = glasses[1], glasses[2]
    -- Inject one failure after the rightmost glass was safely removed. The
    -- batch operation must restore that prior removal and report any error.
    local handler = ctrl._rt.mainGame().GlassPlacementHandler
    local originalRemoveAt = handler.GlassesOnBoard.RemoveAt
    handler.GlassesOnBoard.RemoveAt = function(self, index)
        if self[index + 1] == first then return true end -- silently ignored native-style mutation
        table.remove(self, index + 1)
    end
    local secondOriginal = registered[second]
    local token, err = ctrl.breakAllGlasses()
    eq(token, nil)
    T.contains(err, "cannot reversibly remove all glasses")
    eq(#glasses, 2)
    eq(glasses[1], first); eq(glasses[2], second)
    eq(first.bSelectableByScript, true, "silent board mutation failure does not strand the actor as unavailable")
    eq(registered[first] ~= nil, true)
    truthy(registered[second])
    for _, field in ipairs({ "Up", "Down", "Left", "Right" }) do
        eq(registered[second].Neighbors[field], secondOriginal.Neighbors[field],
            "rollback keeps neighbour object identity: " .. field)
    end
    eq(registered[second].bIsDefault, secondOriginal.bIsDefault)
    handler.GlassesOnBoard.RemoveAt = originalRemoveAt
end)

test("battle: selection subsystem absence fails closed before changing a glass", function()
    local ctrl, _mg, glasses = glassCommandRig()
    ctrl._rt.actorSelectionSubsystem = function() return nil end
    local victim = glasses[1]
    local token, err = ctrl.removeRandomGlass({ index = 1 })
    eq(token, nil)
    T.contains(err, "actor selection subsystem is unavailable")
    eq(#glasses, 2)
    eq(glasses[1], victim)
    eq(victim.bHidden, false)
end)

test("battle: breakAllGlasses preserves external board additions made while active", function()
    local ctrl, _mg, glasses = glassCommandRig()
    local before = { glasses[1], glasses[2] }
    local broken = assert(ctrl.breakAllGlasses())
    eq(#glasses, 0)
    local external = uobj({ _fullName = "/Game/BP_Glass_C_external", bSelectableByScript = true,
        bHidden = false, SetActorHiddenInGame = function(self, value) self.bHidden = value end,
        GetAddress = function(self) return tostring(self) end })
    glasses[#glasses + 1] = external
    eq(broken:clear(), true)
    eq(#glasses, 3)
    eq(glasses[1], before[1]); eq(glasses[2], before[2]); eq(glasses[3], external)
end)

test("battle: breakAllGlasses composes restoreable tokens across multiple owners and clear orders", function()
    local ctrl, _mg, glasses = glassCommandRig()
    local ownerA = assert(ctrl.breakAllGlasses())
    local ownerB = assert(ctrl.breakAllGlasses())
    eq(#glasses, 0)
    eq(ownerA:clear(), true)
    eq(#glasses, 2, "older owner can clear while newer owner remains active")
    eq(ownerB:clear(), true)
    eq(#glasses, 2)

    local ownerC = assert(ctrl.breakAllGlasses())
    local ownerD = assert(ctrl.breakAllGlasses())
    eq(ownerD:clear(), true)
    eq(#glasses, 0, "newer owner clear keeps earlier removal owner in effect")
    eq(ownerC:clear(), true)
    eq(#glasses, 2)
end)

test("battle: setFamAlcoholMax/countUpFamAlcoholMax are independent of the player cap and validate", function()
    local ctrl, _mg, _glasses, pStatus, fStatus = glassCommandRig()
    local cap = assert(ctrl.setFamAlcoholMax(20))
    eq(fStatus.AlcoholMax, 20)
    eq(pStatus.AlcoholMax, 15, "player cap is untouched")
    local up = assert(ctrl.countUpFamAlcoholMax())
    eq(fStatus.AlcoholMax, 21)
    eq(pStatus.AlcoholMax, 15)
    eq(up.delta, 1)
    eq(up:clear(), true)
    eq(fStatus.AlcoholMax, 20)
    eq(cap:clear(), true)
    eq(fStatus.AlcoholMax, 6)

    eq(ctrl.setFamAlcoholMax(0), nil)
    eq(ctrl.setFamAlcoholMax(1.5), nil)
    eq(ctrl.setFamAlcoholMax(0 / 0), nil)
    eq(ctrl.countUpFamAlcoholMax(0), nil)
    eq(ctrl.arrangeGlassesSymmetric(0), nil)
    eq(ctrl.setGlassLabel(1, 12), nil)
end)

test("battle: facade glass and Femme-cap tokens clean up explicitly and on owner disable", function()
    local ctrl, _mg, glasses, pStatus, fStatus, addresses = glassCommandRig()
    battleMod._reset()
    local savedNew = battleMod.new
    battleMod.new = function() return ctrl end
    local ok, err = pcall(function()
        local m = { id = "glass_owner", name = "Glass owner", version = "1.0.0", dir = "/",
            handlers = { config = {}, title = {} }, enabled = true }
        local _, Mod = modenv.create(m, {
            fs = { read = function() return nil end, write = function() return true end },
            getSetting = function() return nil end,
            setSetting = function() return true end,
        })
        local original = addresses()
        local label = Mod.battle.setGlassLabel(1, "Owner")
        local added = Mod.battle.addGlass(20)
        local removed = Mod.battle.removeRandomGlass({ index = 2 })
        local arranged = Mod.battle.arrangeGlassesSymmetric(1.5)
        local cap = Mod.battle.countUpFamAlcoholMax(2)
        truthy(label and added and removed and arranged and cap)
        eq(fStatus.AlcoholMax, 8)
        local explicit = Mod.battle.setGlassLabel(2, "Explicit")
        eq(explicit:clear(), true)
        m.enabled = false
        T.truthy(ownership.drain(m.cleanups))
        eq(table.concat(addresses(), ","), table.concat(original, ","), "owner disable restored the board actors")
        eq(tostring(glasses[1].GlassLabel), "")
        eq(fStatus.AlcoholMax, 6)
        eq(pStatus.AlcoholMax, 15)
        eq(label:active(), false); eq(added:active(), false)
        eq(removed:active(), false); eq(arranged:active(), false); eq(cap:active(), false)
        eq(Mod.battle.setGlassLabel(1, "disabled"), nil, "disabled owner cannot apply a new command")
    end)
    battleMod.new = savedNew
    battleMod._reset()
    if not ok then error(err) end
end)

test("battle: glass command write/restore failures fail soft and keep retryable ownership", function()
    local ctrl, _mg, glasses = glassCommandRig()
    local original = glasses[1].SetGlassLabel
    glasses[1].SetGlassLabel = function() error("native label write failed") end
    local failed, err = ctrl.setGlassLabel(1, "Never")
    eq(failed, nil); T.contains(err, "failed")
    eq(tostring(glasses[1].GlassLabel), "")

    glasses[1].SetGlassLabel = original
    local tok = assert(ctrl.setGlassLabel(2, "Retry"))
    local failRestore = true
    local g = glasses[2]
    local origSet = g.SetGlassLabel
    g.SetGlassLabel = function(self, value)
        if failRestore and (type(value) == "string" and value == "" or type(value) == "table" and value:ToString() == "") then
            error("temporary restore rejection")
        end
        return origSet(self, value)
    end
    local ok, restoreErr = tok:clear()
    eq(ok, false); T.contains(restoreErr, "temporary restore rejection")
    eq(tok:active(), true, "failed restore keeps the token retryable")
    failRestore = false
    eq(tok:clear(), true)
    eq(tok:active(), false)
    eq(tostring(g.GlassLabel), "")

    local baseStatus = ctrl._rt.famDrinker().DrinkerStatus
    local failCapRestore = true
    local status = setmetatable({
        IsValid = function() return true end,
        SetAlcoholMax = function(_, value)
            if failCapRestore and value == 6 then error("cap restore rejected") end
            baseStatus.AlcoholMax = value
        end,
    }, {
        __index = function(_, key)
            if key == "AlcoholMax" then return baseStatus.AlcoholMax end
            return nil
        end,
        __newindex = function(_, key, value)
            if failCapRestore and value == 6 then error("property restore rejected") end
            baseStatus[key] = value
        end,
    })
    ctrl._rt.famDrinker().DrinkerStatus = status
    local cap = assert(ctrl.setFamAlcoholMax(20))
    local capOk, capErr = cap:clear()
    eq(capOk, false); T.contains(capErr, "restore rejected")
    eq(cap:active(), true); eq(baseStatus.AlcoholMax, 20)
    failCapRestore = false
    eq(cap:clear(), true); eq(baseStatus.AlcoholMax, 6)
end)

test("battle: glass commands fall back to the live placement handler when mainGame lookup is empty", function()
    local g1 = uobj({
        _fullName = "/Game/LV/BP_Glass_C_1", DrinkData = uobj({ DrinkID = 10, Alcohol = 1 }),
        EffectToDrink = { Multiplier = 1 }, GlassLabel = "",
        K2_GetActorLocation = function() return { X = 1, Y = 2, Z = 3 } end,
        K2_GetActorRotation = function() return { Pitch = 0, Yaw = 0, Roll = 0 } end,
        SetGlassLabel = function(self, v) self.GlassLabel = type(v) == "table" and v:ToString() or v end,
    })
    local sequence = uobj({
        _fullName = "/Game/Art/LevelSequence/LS_GlassShuffle.MovieScene_0.BP_Glass_0",
        DrinkData = nil,
        K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 0 } end,
    })
    local glasses = { g1 }
    glasses.GetArrayNum = function(self) return #self end
    local handler = uobj({
        _fullName = "/Game/BP_GrassPlacementHandler_C_0",
        GlassesOnBoard = glasses,
        AddGlassToBoard = function(self, drink, placer)
            local g = uobj({
                _fullName = "/Game/LV/BP_Glass_C_added", DrinkData = drink,
                EffectToDrink = { Multiplier = 1 }, GlassLabel = "",
                K2_GetActorLocation = function() return { X = 10, Y = 2, Z = 3 } end,
                K2_GetActorRotation = function() return { Pitch = 0, Yaw = 0, Roll = 0 } end,
            })
            glasses[#glasses + 1] = g
            return g
        end,
        RemoveGlassFromBoard = function(self, target)
            for i = #glasses, 1, -1 do
                if glasses[i] == target then table.remove(glasses, i); target.__valid = false; return true end
            end
            return false
        end,
    })
    local drink = uobj({ _fullName = "/Game/DA_Drink_0010", DrinkID = 10, Alcohol = 1 })
    local fam = uobj({ DrinkerStatus = uobj({ AlcoholMax = 6, SetAlcoholMax = function(self, v) self.AlcoholMax = v end }) })
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_GlassPlacementHandler" then return { handler } end
            if cls == "BP_Glass_C" then return { sequence, g1 } end
            if cls == "BCS_DrinkDataAsset" then return { drink } end
            if cls == "BCS_Drinker_Bartender" then return { fam } end
            return {}
        end,
        findFirst = function(cls)
            if cls == "BCS_GlassPlacementHandler" then return handler end
            return nil
        end,
        playerController = function() return nil end,
    })
    local info = ctrl.getGlassPositions()
    eq(#info, 1, "uses handler board and excludes unrelated sequence actors")
    eq(info[1].glass, g1)
    eq(info[1].worldPos.x, 1)
    local tok = assert(ctrl.addGlass(10))
    eq(#glasses, 2)
    local label = assert(ctrl.setGlassLabel(1, "Fallback"))
    eq(tostring(g1.GlassLabel), "Fallback")
    eq(label:clear(), true)
    eq(tok:clear(), true)
    eq(#glasses, 1)
end)

---------------------------------------------------------------------------------------------------
-- H60 follow-up: toArray fail-closed ForEach/GetArrayNum fallback semantics
---------------------------------------------------------------------------------------------------

test("battle: toArray discards partial ForEach prefix before count fallback", function()
    local ctrl = battleMod.new({
        game = { on = makeMockBus().on, state = function() return { inGame = true } end },
    })
    local toArray = ctrl._rt.toArray

    -- ForEach delivers one element and then throws, while GetArrayNum is a
    -- valid complete fallback.  The count path must start from a fresh list:
    -- exact count, no duplicate of the partial prefix, complete=true.
    local foreachCalls = 0
    local partialThenCount = {
        ForEach = function(_, fn)
            foreachCalls = foreachCalls + 1
            fn(1, "a")
            error("ForEach failed after partial delivery")
        end,
        GetArrayNum = function() return 2 end,
        [1] = "a",
        [2] = "b",
    }
    local got, complete = toArray(partialThenCount)
    eq(foreachCalls, 1)
    eq(complete, true, "successful count fallback after partial ForEach is complete")
    eq(#got, 2, "count fallback must not duplicate the partial ForEach prefix")
    eq(got[1], "a")
    eq(got[2], "b")

    -- Partial ForEach with no count method and no fallback must fail closed:
    -- an empty array plus complete=false, never the partial prefix.
    local partialNoCount = {
        ForEach = function(_, fn)
            fn(1, "a")
            error("ForEach failed without count fallback")
        end,
    }
    got, complete = toArray(partialNoCount)
    eq(complete, false, "partial ForEach without count is incomplete")
    eq(#got, 0, "partial ForEach without count must not leak partial elements")
    eq(next(got), nil)

    -- Partial ForEach with a throwing count also fails closed with no prefix.
    local partialBadCount = {
        ForEach = function(_, fn)
            fn(1, "a")
            error("ForEach failed and count throws")
        end,
        GetArrayNum = function() error("GetArrayNum failed") end,
    }
    got, complete = toArray(partialBadCount)
    eq(complete, false, "partial ForEach with failed count is incomplete")
    eq(#got, 0, "failed count fallback must not leak partial ForEach elements")

    -- A failed element in the count path likewise returns no prefix.
    local shortCount = {
        GetArrayNum = function() return 3 end,
        [1] = "a",
        -- [2] is missing (nil), so the count read is incomplete
        [3] = "c",
    }
    got, complete = toArray(shortCount)
    eq(complete, false, "missing count-path element is incomplete")
    eq(#got, 0, "failed count-path element read must not leak partial elements")

    -- Adjacent success/complete cases remain successful and exact.
    local okEach = {
        ForEach = function(_, fn)
            fn(1, "x")
            fn(2, "y")
        end,
        GetArrayNum = function() error("count should not be needed after complete ForEach") end,
    }
    got, complete = toArray(okEach)
    eq(complete, true, "successful ForEach is complete")
    eq(#got, 2, "successful ForEach returns exact elements")
    eq(got[1], "x"); eq(got[2], "y")

    local okEmptyEach = {
        ForEach = function() end,
    }
    got, complete = toArray(okEmptyEach)
    eq(complete, true, "successful empty ForEach without count is complete empty")
    eq(#got, 0)

    local okCountOnly = {
        GetArrayNum = function() return 2 end,
        [1] = "m",
        [2] = "n",
    }
    got, complete = toArray(okCountOnly)
    eq(complete, true, "count fallback without ForEach is complete")
    eq(#got, 2); eq(got[1], "m"); eq(got[2], "n")

    local okEmptyCount = { GetArrayNum = function() return 0 end }
    got, complete = toArray(okEmptyCount)
    eq(complete, true, "zero count is a complete empty read")
    eq(#got, 0)

    -- Non-array inputs fail closed.
    got, complete = toArray(42)
    eq(complete, false); eq(#got, 0)
end)

test("battle: callers ignoring toArray completeness do not observe partial or duplicate entries", function()
    local ctrl, mg, glasses = glassCommandRig()
    local partial = {
        ForEach = function(_, fn)
            fn(1, glasses[1])
            error("partial board ForEach")
        end,
        GetArrayNum = function() return 2 end,
        [1] = glasses[1],
        [2] = glasses[2],
    }
    mg.GlassPlacementHandler.GlassesOnBoard = partial
    local infos = ctrl.getGlasses()
    eq(#infos, 2, "count fallback after partial ForEach yields no duplicate glass entries")
    eq(infos[1].glass, glasses[1])
    eq(infos[2].glass, glasses[2])

    mg.GlassPlacementHandler.GlassesOnBoard = {
        ForEach = function(_, fn)
            fn(1, glasses[1])
            error("partial board ForEach without count")
        end,
    }
    local failed = ctrl.getGlasses()
    eq(#failed, 0, "failed partial board read fails closed for callers ignoring completeness")
end)
