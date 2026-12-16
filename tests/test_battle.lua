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
        local tok = Mod.battle.addTempCard(2, { turns = 3 })
        truthy(tok ~= nil)
        eq(#hand, 1)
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
