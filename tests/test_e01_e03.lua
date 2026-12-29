-- Unit tests for E01 (custom title, onEnterRoom, injectChoice), E2 (>20 levels/XP/story), E3 (cutscenes)
local modenv = require("core.modenv")
local ownership = require("core.ownership")
local fs = require("core.fs")
local dialogue = require("api.dialogue")
local levelsExt = require("api.game_levels_ext")
local cutsceneMod = require("api.cutscene")
local uiWidgets = require("api.ui_widgets")

local function makeMod(id)
    local m = { id = id or "e01e03", name = "E01-E03 Test", version = "1.0.0", dir = "/tmp/e01e03/", enabled = true, handlers = { config = {}, title = {} }, cleanups = {} }
    local api = { fs = fs, getSetting = function() return nil end, setSetting = function() return true end }
    local _, Mod = modenv.create(m, api)
    return m, Mod
end

local function disableMod(m)
    m.enabled = false
    ownership.drain(m.cleanups)
end

-- E1: Custom title screen
T.test("E1: title.customize applies versionText, hideButtons, onShow and cleans up on disable", function()
    uiWidgets.setTitleAdapter(nil)
    local prevFind = _G.FindFirstOf
    local prevFText = _G.FText
    local verText = "1.0.1"
    local vis = 0
    local fakeTitle = {
        IsValid = function() return true end,
        GetName = function() return "WB_Title_C_0" end,
        Version = {
            IsValid = function() return true end,
            GetText = function() return { ToString = function() return verText end } end,
            SetText = function(_, t) verText = type(t) == "table" and t.v or tostring(t) end,
        },
        Button_Discord = {
            IsValid = function() return true end,
            GetVisibility = function() return vis end,
            SetVisibility = function(_, v) vis = v end,
        },
    }
    _G.FindFirstOf = function(cls) if cls == "WB_Title_C" then return fakeTitle end end
    _G.FText = function(s) return { v = s } end

    local shown, hidden = false, false
    local m, Mod = makeMod("e1_title")
    local ok, handle = Mod.ui.title.customize({
        versionText = "Modded Title",
        hideButtons = { "Button_Discord" },
        onShow = function(w) T.eq(w, fakeTitle); shown = true end,
        onHide = function() hidden = true end,
    })
    T.truthy(ok)
    T.truthy(handle:isActive())
    T.truthy(shown)
    T.eq(verText, "Modded Title")
    T.eq(vis, 2)
    T.eq(Mod.ui.title.getWidget(), fakeTitle)
    local restored, restoredCount = Mod.ui.title.restore()
    T.truthy(restored); T.eq(restoredCount, 1)
    T.falsy(handle:isActive())
    T.eq(verText, "1.0.1")

    disableMod(m)
    T.falsy(handle:isActive())
    T.truthy(hidden)
    T.eq(verText, "1.0.1")
    T.eq(vis, 0)

    _G.FindFirstOf = prevFind
    _G.FText = prevFText
end)

-- E1: Mod.world.onEnterRoom
T.test("E1: world.onEnterRoom fires on room transitions, deduplicates, and cleans up", function()
    require("api.world")._reset()
    local prevReg = _G.RegisterHook
    local hooks = {}
    _G.RegisterHook = function(path, fn) hooks[path] = fn; return 1 end

    local m, Mod = makeMod("e1_room")
    local events = {}
    local off = Mod.world.onEnterRoom(function(room, info)
        events[#events + 1] = { room = room, source = info.source }
    end)

    local famHook = hooks["/Script/Bacchus.BCS_ChobiCommand_SetPlayerInFamRoom:Execute"]
    local mainHook = hooks["/Script/Bacchus.BCS_MainGameSubsystem:Start"]
    T.truthy(famHook)
    T.truthy(mainHook)

    famHook({})
    famHook({}) -- duplicate should not re-emit
    mainHook({})
    T.eq(#events, 2)
    T.eq(events[1].room, "femmeRoom")
    T.eq(events[2].room, "battle")

    off()
    famHook({})
    T.eq(#events, 2)

    disableMod(m)
    _G.RegisterHook = prevReg
end)

-- E1: Mod.dialogue.injectChoice
T.test("E1: dialogue.injectChoice appends choice, handles onPick, and cleans up", function()
    dialogue._reset()
    local prevReg = _G.RegisterHook
    local prevFText = _G.FText
    _G.FText = nil
    local hooks = {}
    _G.RegisterHook = function(path, fn) hooks[path] = fn; return 1 end

    local m, Mod = makeMod("e1_choice")
    local picked = 0
    local h = Mod.dialogue.injectChoice({
        text = "Custom Secret Option",
        when = function(ctx) return ctx.count == 2 end,
        onPick = function(pctx) picked = picked + 1; T.eq(pctx.index, 2) end,
    })
    T.truthy(h and h:isActive())

    local setChoices = hooks["/Script/Bacchus.BCS_ChoiceListWidget:SetChoices"]
    local handleSel = hooks["/Script/Bacchus.BCS_ChobiCommand_WaitChoice:HandleChoiceSelected"]
    T.truthy(setChoices)
    T.truthy(handleSel)

    local removed = false
    local finished = false
    local fakeWidget = {
        IsValid = function() return true end,
        GetAddress = function() return 0x1001 end,
        RemoveFromParent = function() removed = true end,
    }
    local choices = { "Yes", "No" }
    setChoices(fakeWidget, choices)
    T.eq(#choices, 3)
    T.eq(choices[3], "Custom Secret Option")

    local skipped = false
    local fakeWait = { ActiveWidget = fakeWidget, FinishExecute = function() finished = true end }
    handleSel(fakeWait, 2, { skip = function() skipped = true end })
    T.eq(picked, 1)
    T.truthy(skipped)
    T.truthy(removed)
    T.truthy(finished)

    disableMod(m)
    T.falsy(h:isActive())
    dialogue._reset()
    _G.RegisterHook = prevReg
    _G.FText = prevFText
end)

-- E1: ChoiceListWidget OnChoicesBuilt injects a real button and removes it on unregister
T.test("E1: dialogue.injectChoice inserts a live choice button and cleans it up on unregister", function()
    dialogue._reset()
    local prevReg, prevSF, prevFF, prevFT = _G.RegisterHook, _G.StaticFindObject, _G.FindFirstOf, _G.FText
    local prevGS = rawget(_G, "StaticFindObject")
    local hooks = {}
    _G.RegisterHook = function(path, fn) hooks[path] = fn; return 1 end
    local buttons = {}
    local removed = false
    local panel = {
        IsValid = function() return true end,
        AddChild = function(_, child) buttons[#buttons + 1] = child; return true end,
        RemoveChild = function(_, child) for i = #buttons, 1, -1 do if buttons[i] == child then table.remove(buttons, i); end end; return true end,
        GetChildrenCount = function() return #buttons end,
        GetChildAt = function(_, i) return buttons[i + 1] end,
    }
    local fakeBtn = {
        IsValid = function() return true end,
        SetText = function(self, text) self.text = text end,
        GetFullName = function() return "H14FakeButton" end,
        RemoveFromParent = function() removed = true end,
    }
    local widget = {
        IsValid = function() return true end,
        GetAddress = function() return 0xBEEF end,
        RemoveFromParent = function() end,
        PreviewChoices = {
            GetArrayNum = function() return 2 end,
            [1] = { ToString = function() return "Yes" end },
            [2] = { ToString = function() return "No" end },
        },
        ChoicePanel = panel,
        ChoiceButtonClass = { IsValid = function() return true end },
    }
    local wbl = { IsValid = function() return true end, Create = function() return fakeBtn end }
    local world = { IsValid = function() return true end }
    local gi = { IsValid = function() return true end }
    local pc = { IsValid = function() return true end }
    local gs = { IsValid = function() return true end, GetPlayerController = function() return pc end }
    _G.StaticFindObject = function(path)
        if path == "/Script/UMG.Default__WidgetBlueprintLibrary" then return wbl end
        if path == "/Script/Engine.Default__GameplayStatics" then return gs end
        return nil
    end
    _G.FindFirstOf = function(cls)
        if cls == "World" then return world end
        if cls == "GameInstance" then return gi end
        return nil
    end
    _G.FText = function(s) return { text = s } end
    local m, Mod = makeMod("e1_choice_built")
    local picked = 0
    local h = Mod.dialogue.injectChoice({ text = "Inserted", order = 1, onPick = function(ctx) picked = picked + 1; T.eq(ctx.index, 2) end })
    T.truthy(h and h:isActive())
    local built = hooks["/Script/Bacchus.BCS_ChoiceListWidget:OnChoicesBuilt"]
    local click = hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]
    T.truthy(built); T.truthy(click)
    built(widget)
    T.eq(#buttons, 1)
    T.eq(fakeBtn.text.text, "Inserted")
    click({ get = function() return fakeBtn end })
    T.eq(picked, 1)
    T.eq(h:isActive(), true)
    T.truthy(h:off())
    T.eq(h:isActive(), false)
    T.eq(#buttons, 0)
    T.eq(removed, true)
    dialogue._reset()
    _G.RegisterHook, _G.StaticFindObject, _G.FindFirstOf, _G.FText = prevReg, prevSF, prevFF, prevFT
end)

-- E2: Character Level >20, XP cap, Story Level
T.test("E2: levels.extend and extendStory support >20 levels, XP cap, and cleanup", function()
    levelsExt._reset()
    local prevFind = _G.FindFirstOf
    local prevReg = _G.RegisterHook
    local hooks = {}
    _G.RegisterHook = function(path, fn) hooks[path] = fn; return 1 end

    local pp = {
        CurrentPlayerLevel = 20,
        CurrentTotalXP = 10000,
        CurrentGameLevel = 3,
        CurrentMaxLP = 3,
        CurrentAlcoholMax = 100,
        CurrentSoulCapacity = 5,
        IsValid = function() return true end,
        GetPlayerLevel = function(self) return self.CurrentPlayerLevel end,
        SetPlayerLevel = function(self, v) self.CurrentPlayerLevel = math.min(v, 20) end,
        GetMaxPlayerLevel = function() return 20 end,
        GetTotalXP = function(self) return self.CurrentTotalXP end,
        GetCurrentGameLevel = function(self) return self.CurrentGameLevel end,
        SetCurrentGameLevel = function(self, v) self.CurrentGameLevel = math.min(v, 3) end,
        GetMaxGameLevel = function() return 3 end,
        SetAlcoholMax = function(self, v) self.CurrentAlcoholMax = v end,
    }
    _G.FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end

    local m, Mod = makeMod("e2_levels")
    local ok1, h1 = Mod.game.levels.extend({
        maxLevel = 30,
        xpCap = 25000,
        curve = function(lv)
            return { xp = 10000 + (lv - 20) * 1000, alcoholMax = 100 + (lv - 20) * 5 }
        end,
    })
    T.truthy(ok1)
    T.truthy(h1:isActive())
    T.eq(Mod.game.player.getMaxLevel(), 30)

    local okSet = Mod.game.player.setLevel(25)
    T.truthy(okSet)
    T.eq(Mod.game.player.getLevel(), 25)
    T.eq(pp.CurrentAlcoholMax, 125)

    local okXP = Mod.game.player.setXP(99999)
    T.truthy(okXP)
    T.eq(Mod.game.player.getXP(), 25000) -- clamped to xpCap

    local ok2, h2 = Mod.game.levels.extendStory({ maxStoryLevel = 5 })
    T.truthy(ok2)
    T.truthy(h2:isActive())
    T.eq(Mod.game.levels.getMaxStoryLevel(), 5)
    T.truthy(Mod.game.levels.setStoryLevel(4))
    T.eq(Mod.game.levels.getStoryLevel(), 4)
    T.eq(Mod.game.player.getMaxStoryLevel(), 5)
    T.eq(Mod.game.player.getStoryLevel(), 4)
    T.truthy(Mod.game.player.setStoryLevel(3))
    T.eq(Mod.game.player.getStoryLevel(), 3)
    T.eq(Mod.game.player.getXPCap(), 25000)
    T.truthy(Mod.game.levels.getExtended(21) ~= nil)
    T.eq(Mod.game.levels.getExtended(20), nil)
    local okMax, hMax = Mod.game.levels.setMaxLevel(32, function(lv)
        return { xp = 10000 + (lv - 20) * 1000, alcoholMax = 100 + (lv - 20) * 5 }
    end)
    T.truthy(okMax); T.truthy(hMax:isActive())
    T.eq(Mod.game.player.getMaxLevel(), 32)
    local okCap, hCap = Mod.game.levels.setXPCap(30000)
    T.truthy(okCap); T.truthy(hCap:isActive())
    T.eq(Mod.game.player.getXPCap(), 30000)
    T.truthy(Mod.game.player.setLevel(22))
    T.truthy(Mod.game.player.addLevel(1))
    T.eq(Mod.game.player.getLevel(), 23)
    T.truthy(Mod.game.player.setXP(1000))
    T.truthy(Mod.game.player.addXP(500))
    T.eq(Mod.game.player.getXP(), 1500)
    T.falsy(Mod.game.player.addLevel(1.5))
    T.falsy(Mod.game.player.addXP("x"))
    T.truthy(hMax:off()); T.truthy(hCap:off())

    disableMod(m)
    T.falsy(h1:isActive())
    T.falsy(h2:isActive())
    T.eq(Mod.game.player.getMaxLevel(), 20)
    T.eq(Mod.game.levels.getMaxStoryLevel(), 3)

    levelsExt._reset()
    _G.FindFirstOf = prevFind
    _G.RegisterHook = prevReg
end)

-- E3: On-demand cutscenes with completion and safe interruption
T.test("E3: cutscene.play completes once, interrupts safely, and cleans up on disable", function()
    cutsceneMod._reset()
    local m, Mod = makeMod("e3_cutscene")

    -- Natural completion via steps
    local completedCount, lastCompleted, lastReason = 0, nil, nil
    local h1 = Mod.cutscene.play({
        steps = { { subtitle = "Line 1" }, { fn = function() end } },
        hideHud = false,
        onComplete = function(ok, reason)
            completedCount = completedCount + 1
            lastCompleted = ok
            lastReason = reason
        end,
    })
    T.truthy(h1)
    T.eq(completedCount, 1)
    T.eq(lastCompleted, true)
    T.eq(lastReason, nil)
    T.falsy(Mod.cutscene.isPlaying())

    -- Safe interruption via stop()
    local intCount, intReason = 0, nil
    local compCount2, compOk2, compReason2 = 0, nil, nil
    local h2 = Mod.cutscene.play({
        source = function() end, -- stays active until finish() or stop()
        hideHud = false,
        onInterrupt = function(r) intCount = intCount + 1; intReason = r end,
        onComplete = function(ok, r) compCount2 = compCount2 + 1; compOk2 = ok; compReason2 = r end,
    })
    T.truthy(Mod.cutscene.isPlaying())
    T.eq(Mod.cutscene.current(), h2)
    T.truthy(h2:skip())
    T.falsy(h2:skip()) -- idempotent
    T.eq(intCount, 1)
    T.eq(intReason, "skipped")
    T.eq(compCount2, 1)
    T.eq(compOk2, false)
    T.eq(compReason2, "skipped")

    -- explicit Mod.cutscene.stop stops the active cutscene once
    local stopReason = nil
    local h4 = Mod.cutscene.play({
        source = function() end,
        hideHud = false,
        onInterrupt = function(r) stopReason = r end,
    })
    T.truthy(Mod.cutscene.isPlaying())
    T.truthy(Mod.cutscene.stop("manual-stop"))
    T.eq(stopReason, "manual-stop")
    T.falsy(h4:isPlaying())
    T.falsy(Mod.cutscene.stop("again"))

    -- automatic cleanup on mod disable interrupts active cutscene
    local disReason = nil
    local h3 = Mod.cutscene.play({
        source = function() end,
        hideHud = false,
        onInterrupt = function(r) disReason = r end,
    })
    T.truthy(h3:isPlaying())
    disableMod(m)
    T.falsy(h3:isPlaying())
    T.eq(disReason, "modDisabled")
    cutsceneMod._reset()
end)

T.test("E1: injectChoice orders options, picks once, and unregister removes later injections", function()
    dialogue._reset()
    local prevReg = _G.RegisterHook
    local prevFText = _G.FText
    _G.FText = nil
    local hooks = {}
    _G.RegisterHook = function(path, fn) hooks[path] = fn; return 1 end
    local m, Mod = makeMod("e1_choice2")
    local picked = {}
    local h1 = Mod.dialogue.injectChoice({ text = "Late", order = 5, onPick = function() picked[#picked + 1] = "late" end })
    local h2 = Mod.dialogue.injectChoice({ text = "Early", order = 1, onPick = function() picked[#picked + 1] = "early" end })
    local setChoices = hooks["/Script/Bacchus.BCS_ChoiceListWidget:SetChoices"]
    local selectHook = hooks["/Script/Bacchus.BCS_ChobiCommand_WaitChoice:HandleChoiceSelected"]
    T.truthy(setChoices)
    T.truthy(selectHook)
    local widget = {
        IsValid = function() return true end,
        GetAddress = function() return 0x2001 end,
        RemoveFromParent = function() end,
    }
    local choices = { "A", "B" }
    setChoices(widget, choices)
    T.eq(#choices, 4)
    T.eq(choices[3], "Early")
    T.eq(choices[4], "Late")
    h2:off()
    local choices2 = { "A", "B" }
    setChoices(widget, choices2)
    T.eq(#choices2, 3)
    T.eq(choices2[3], "Late")
    local wait = { ActiveWidget = widget, FinishExecute = function() end }
    local ctx = { skip = function() end }
    selectHook(wait, 2, ctx)
    T.eq(#picked, 1)
    T.eq(picked[1], "late")
    selectHook(wait, 2, ctx)
    T.eq(#picked, 1)
    h1:off()
    local choices3 = { "A", "B" }
    setChoices(widget, choices3)
    T.eq(#choices3, 2)
    disableMod(m)
    dialogue._reset()
    _G.RegisterHook = prevReg
    _G.FText = prevFText
end)

T.test("E1: onEnterRoom emits battle from the battle-start hook and stays battle during polls", function()
    require("api.world")._reset()
    local prevReg = _G.RegisterHook
    local hooks = {}
    _G.RegisterHook = function(path, fn) hooks[path] = fn; return 1 end
    local prevDelay = _G.ExecuteWithDelay
    local delays = {}
    _G.ExecuteWithDelay = function(ms, fn) delays[#delays + 1] = fn; return true end
    local prevFetch = _G.FindFirstOf
    local prevStatic = _G.StaticFindObject
    local worldObj = { IsValid = function() return true end, GetFullName = function() return "World" end }
    _G.FindFirstOf = function(cls) if cls == "World" then return worldObj end return nil end
    local gs = {
        IsValid = function() return true end,
        GetFullName = function() return "GameplayStatics" end,
        GetCurrentLevelName = function() return "LV_Sandbox_MainGame" end,
    }
    _G.StaticFindObject = function(path)
        if path == "/Script/Engine.Default__GameplayStatics" then return gs end
        return nil
    end
    local m, Mod = makeMod("e1_room2")
    local events = {}
    local off = Mod.world.onEnterRoom(function(room, info)
        events[#events + 1] = { room = room, source = info.source }
    end)
    local battlePath = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Start.GA_MainGameState_Start_C:K2_ActivateAbility"
    local battleHook = hooks[battlePath]
    T.truthy(battleHook)
    local searchHook = hooks["/Script/Bacchus.BCS_SearchModeSubsystem:Start"]
    T.truthy(searchHook)
    off()
    events = {}
    off = Mod.world.onEnterRoom(function(room, info)
        events[#events + 1] = { room = room, source = info.source }
    end)
    battleHook({})
    battleHook({})
    local poll = delays[#delays]
    T.truthy(poll)
    poll()
    T.eq(#events, 1)
    T.eq(events[1].room, "battle")
    searchHook({})
    searchHook({})
    T.eq(#events, 2)
    T.eq(events[2].room, "bar")
    off()
    disableMod(m)
    require("api.world")._reset()
    _G.RegisterHook = prevReg
    _G.ExecuteWithDelay = prevDelay
    _G.FindFirstOf = prevFetch
    _G.StaticFindObject = prevStatic
end)

T.test("E1: onEnterRoom poll skips FindAllOf(Actor) and caches level name and missing zone props", function()
    require("api.world")._reset()
    local prevReg = _G.RegisterHook
    local prevDelay = _G.ExecuteWithDelay
    local prevFetch = _G.FindFirstOf
    local prevAll = _G.FindAllOf
    local prevStatic = _G.StaticFindObject
    local hooks = {}
    local delays = {}
    local actorScans = 0
    local levelCalls = 0
    local propReads = 0
    _G.RegisterHook = function(path, fn) hooks[path] = fn; return 1 end
    _G.ExecuteWithDelay = function(ms, fn) delays[#delays + 1] = { ms = ms, fn = fn }; return true end
    local worldObj = { IsValid = function() return true end, GetFullName = function() return "World /Temp/Title.Title" end }
    local mgObj = setmetatable({
        IsValid = function() return true end,
        GetFullName = function() return "BCS_MainGameSubsystem" end,
    }, {
        __index = function()
            propReads = propReads + 1
            return nil
        end,
    })
    _G.FindFirstOf = function(cls)
        if cls == "World" then return worldObj end
        if cls == "BCS_MainGameSubsystem" then return mgObj end
        return nil
    end
    _G.FindAllOf = function(cls)
        if cls == "Actor" then actorScans = actorScans + 1 end
        return {}
    end
    local gs = {
        IsValid = function() return true end,
        GetFullName = function() return "GameplayStatics" end,
        GetCurrentLevelName = function()
            levelCalls = levelCalls + 1
            return "LV_Title"
        end,
    }
    _G.StaticFindObject = function(path)
        if path == "/Script/Engine.Default__GameplayStatics" then return gs end
        return nil
    end

    local m, Mod = makeMod("e1_perf")
    local off = Mod.world.onEnterRoom(function() end)
    T.truthy(#delays >= 1)
    T.eq(delays[1].ms, 2000)

    delays[1].fn()
    local readsAfterFirst = propReads
    T.eq(actorScans, 0)
    T.eq(levelCalls, 1)

    -- Second poll reuses cached level name and negative-cached missing zone props.
    delays[#delays].fn()
    T.eq(actorScans, 0)
    T.eq(levelCalls, 1)
    T.eq(propReads, readsAfterFirst)

    -- Once battle starts, the hook checks the level fresh once (2), and the poll short-circuits.
    hooks["/Script/Bacchus.BCS_MainGameSubsystem:Start"]({})
    delays[#delays].fn()
    T.eq(actorScans, 0)
    T.eq(levelCalls, 2)
    T.eq(propReads, readsAfterFirst)

    off()
    disableMod(m)
    require("api.world")._reset()
    _G.RegisterHook = prevReg
    _G.ExecuteWithDelay = prevDelay
    _G.FindFirstOf = prevFetch
    _G.FindAllOf = prevAll
    _G.StaticFindObject = prevStatic
end)
