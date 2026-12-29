-- Public facade contract tests: exercise the real Mod wrappers created by modenv.
local modenv = require("core.modenv")
local fs = require("core.fs")
local ownership = require("core.ownership")
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

local function newPublicMod(id, extra)
    local m = { id = id, name = id, version = "1.5.1-test", dir = T.tmpdir(), enabled = true,
        dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} } }
    local api = { fs = fs, getSetting = function() return nil end, setSetting = function() return true end,
        storageRoot = T.tmpdir() }
    for k, v in pairs(extra or {}) do api[k] = v end
    local env, Mod = modenv.create(m, api)
    return Mod, m, env
end

local function withGlobals(values, fn)
    local saved = {}
    for k, v in pairs(values) do saved[k] = rawget(_G, k); rawset(_G, k, v) end
    local ok, err = pcall(fn)
    for k in pairs(values) do rawset(_G, k, saved[k]) end
    if not ok then error(err, 0) end
end

local function soft(fn)
    local ok, a, b = pcall(fn)
    truthy(ok, tostring(a))
    return a, b
end

test("public facade: identity, data, and loader profile wrappers", function()
    local profiles = {
        list = function() return { "one" } end,
        get = function(name) return { id = name } end,
        active = function() return "one" end,
        save = function(name) return { id = name } end,
        diff = function() return { added = {}, removed = {} } end,
        apply = function() return true end,
        delete = function() return true end,
        rename = function(_, to) return to end,
    }
    local registry = {
        list = function()
            return { { id = "P1", name = "P1", version = "1", enabled = true, state = "loaded", warnings = {} } }
        end,
        conflictReport = function() return { claims = 0, kinds = {}, conflicts = {}, mods = {} } end,
        profiles = function() return profiles end,
    }
    local Mod, m = newPublicMod("PublicFacade", { shared = { registry = registry } })
    eq(Mod.id, "PublicFacade")
    eq(Mod.version, "1.5.1-test")
    eq(Mod.data.set("answer", 42), true)
    eq(Mod.data.get("answer"), 42)
    eq(Mod.data.all().answer, 42)
    eq(Mod.data.delete("answer"), true)
    eq(Mod.data.get("answer"), nil)
    Mod.data.set("other", 7)
    eq(Mod.data.flush(), true)
    Mod.data.clear()
    eq(Mod.data.all().other, nil)

    eq(Mod.loader.mods()[1].id, "P1")
    eq(Mod.loader.profiles.list()[1], "one")
    eq(Mod.loader.profiles.get("one").id, "one")
    eq(Mod.loader.profiles.active(), "one")
    eq(Mod.loader.profiles.save("one").id, "one")
    eq(type(Mod.loader.profiles.diff()), "table")
    eq(Mod.loader.profiles.apply(), true)
    eq(Mod.loader.profiles.delete(), true)
    eq(Mod.loader.profiles.rename("one", "two"), "two")
    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained, tostring(derr))
end)

test("public facade: typed event APIs and minigames wrappers", function()
    local Mod, m = newPublicMod("PublicEvents")
    withGlobals({ RegisterHook = function() return 1 end, UnregisterHook = function() return true end }, function()
        local function expectUnsubscribe(label, ok, off)
            truthy(ok, label .. ": " .. tostring(off))
            truthy(type(off) == "function", label .. " must return an unsubscribe function")
            local removed = off()
            truthy(removed == true, label .. " unsubscribe must return true when it detaches")
            falsy(off(), label .. " repeated unsubscribe must be false")
        end
        local ok, off
        ok, off = pcall(function() return Mod.game.on("drink", function() end) end)
        expectUnsubscribe("game drink", ok, off)
        ok, off = pcall(function() return Mod.game.on("turnStart", function() end) end)
        expectUnsubscribe("game turnStart", ok, off)
        ok, off = pcall(function() return Mod.game.on("ruleChanged", function() end) end)
        expectUnsubscribe("game ruleChanged", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("alcoholChanged", function() end) end)
        expectUnsubscribe("famRules alcoholChanged", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("battleEnd", function() end) end)
        expectUnsubscribe("famRules battleEnd", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("bunny", function() end) end)
        expectUnsubscribe("famRules bunny", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("cardTierChanged", function() end) end)
        expectUnsubscribe("famRules cardTierChanged", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("coinsChanged", function() end) end)
        expectUnsubscribe("famRules coinsChanged", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("coinsChanging", function() end) end)
        expectUnsubscribe("famRules coinsChanging", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("dialogue", function() end) end)
        expectUnsubscribe("famRules dialogue", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("drink", function() end) end)
        expectUnsubscribe("famRules drink", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("gameStart", function() end) end)
        expectUnsubscribe("famRules gameStart", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("levelChange", function() end) end)
        expectUnsubscribe("famRules levelChange", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("lifeLost", function() end) end)
        expectUnsubscribe("famRules lifeLost", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("lineup", function() end) end)
        expectUnsubscribe("famRules lineup", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("phase", function() end) end)
        expectUnsubscribe("famRules phase", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("reroll", function() end) end)
        expectUnsubscribe("famRules reroll", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("roundChange", function() end) end)
        expectUnsubscribe("famRules roundChange", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("ruleChanged", function() end) end)
        expectUnsubscribe("famRules ruleChanged", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("soulAcquired", function() end) end)
        expectUnsubscribe("famRules soulAcquired", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("trickUsed", function() end) end)
        expectUnsubscribe("famRules trickUsed", ok, off)
        ok, off = pcall(function() return Mod.game.famRules.on("turnStart", function() end) end)
        expectUnsubscribe("famRules turnStart", ok, off)
        ok, off = pcall(function() return Mod.effects.on("applied", function() end) end)
        expectUnsubscribe("effects applied", ok, off)
        ok, off = pcall(function() return Mod.effects.on("removed", function() end) end)
        expectUnsubscribe("effects removed", ok, off)
        ok, off = pcall(function() return Mod.effects.on("expired", function() end) end)
        expectUnsubscribe("effects expired", ok, off)
        ok, off = pcall(function() return Mod.world.on("interact", function() end) end)
        expectUnsubscribe("world interact", ok, off)
        ok, off = pcall(function() return Mod.world.on("enterRoom", function() end) end)
        expectUnsubscribe("world enterRoom", ok, off)
        ok, off = pcall(function() return Mod.game.souls.on("swallow", function() end) end)
        expectUnsubscribe("souls swallow", ok, off)
        ok, off = pcall(function() return Mod.dialogue.react("barTalk", function() end) end)
        expectUnsubscribe("dialogue barTalk", ok, off)
        local bad, badErr = pcall(Mod.game.on, "barTalk", function() end)
        falsy(bad); truthy(type(badErr) == "string")
        bad, badErr = pcall(Mod.game.famRules.on, "nope", function() end)
        falsy(bad); truthy(type(badErr) == "string")
        bad, badErr = pcall(Mod.game.famRules.on, "ruleChanged", "nope")
        falsy(bad); truthy(type(badErr) == "string")
        bad, badErr = pcall(Mod.effects.on, "applied", "nope")
        falsy(bad); truthy(type(badErr) == "string")
        bad, badErr = pcall(Mod.world.on, "nope", function() end)
        falsy(bad); truthy(type(badErr) == "string")
        bad, badErr = pcall(Mod.game.souls.on, "nope", function() end)
        falsy(bad); truthy(type(badErr) == "string")
        bad, badErr = pcall(Mod.dialogue.react, "nope", function() end)
        falsy(bad); truthy(type(badErr) == "string")
        bad, badErr = pcall(Mod.dialogue.react, "barTalk", "nope")
        falsy(bad); truthy(type(badErr) == "string")
        local mg = Mod.game.minigames
        local speed = assert(mg.setSpeed(15))
        truthy(speed:clear())
        local outcome = assert(mg.setOutcome("hell"))
        truthy(outcome:clear())
        local offFlip = assert(mg.onCoinFlip(function() end))
        truthy(type(offFlip) == "function")
        if type(offFlip) == "function" then truthy(offFlip() == true); falsy(offFlip()) end
        local offPick = assert(mg.onGlassPick("coinflip", function() end))
        truthy(type(offPick) == "function")
        if type(offPick) == "function" then truthy(offPick() == true); falsy(offPick()) end
    end)
    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained, tostring(derr))
end)

test("public facade: game drink and turnStart deliveries stay distinct from dialogue reactions", function()
    local gameMod = require("api.game")
    local Mod, m = newPublicMod("PublicGameDelivery")
    withGlobals({ RegisterHook = function() return 1 end, UnregisterHook = function() return true end }, function()
        local gameDrink, gameTurn, coinsSeen = {}, {}, {}
        local dialogueDrink, dialogueTurn, manualTalk = {}, {}, {}
        local offGameDrink = Mod.game.on("drink", function(ev) gameDrink[#gameDrink + 1] = ev end)
        local offDialogueDrink = Mod.dialogue.react("drink", function(ctx) dialogueDrink[#dialogueDrink + 1] = ctx end)
        local offGameTurn = Mod.game.on("turnStart", function(state) gameTurn[#gameTurn + 1] = state end)
        local offDialogueTurn = Mod.dialogue.react("turnStart", function(ctx) dialogueTurn[#dialogueTurn + 1] = ctx end)
        local offCoins = Mod.game.on("coinsChanged", function(delta, total, source)
            coinsSeen[#coinsSeen + 1] = { delta = delta, total = total, source = source }
        end)
        truthy(type(offGameDrink) == "function")
        truthy(type(offDialogueDrink) == "function")
        truthy(type(offGameTurn) == "function")
        truthy(type(offDialogueTurn) == "function")
        truthy(type(offCoins) == "function")

        local payload = { who = "fam", drinks = { { id = 101, name = "Drink A", alcohol = 4 } } }
        gameMod.bus.emit("drink", payload)
        eq(#gameDrink, 1); eq(gameDrink[1], payload)
        eq(gameDrink[1].who, "fam"); eq(gameDrink[1].drinks[1].id, 101); eq(gameDrink[1].drinks[1].alcohol, 4)
        eq(#dialogueDrink, 1); eq(dialogueDrink[1].event, "drink"); eq(dialogueDrink[1].who, "fam")
        eq(dialogueDrink[1].drink.id, 101); eq(dialogueDrink[1].drinks[1].id, 101)
        eq(#gameTurn, 0); eq(#coinsSeen, 0)

        local state = { turn = 4, round = 2, level = 1, coins = 77 }
        gameMod.bus.emit("turnStart", state)
        eq(#gameTurn, 1); eq(gameTurn[1], state); eq(gameTurn[1].turn, 4)
        eq(#dialogueTurn, 1); eq(dialogueTurn[1].event, "turnStart"); eq(dialogueTurn[1].turn, 4)
        eq(dialogueTurn[1].state, state)
        eq(#gameDrink, 1); eq(#coinsSeen, 0)

        gameMod.bus.emit("coinsChanged", 5, 80, "battle bonus")
        eq(#coinsSeen, 1); eq(coinsSeen[1].delta, 5); eq(coinsSeen[1].total, 80)
        eq(coinsSeen[1].source, "battle bonus")
        eq(#gameDrink, 1); eq(#dialogueDrink, 1); eq(#gameTurn, 1)

        local offTalk = Mod.dialogue.react("barTalk", function(ctx) manualTalk[#manualTalk + 1] = ctx end)
        truthy(type(offTalk) == "function")
        Mod.dialogue.emit("barTalk", { key = "BAR_TALK_EVENT", text = "Hello", speaker = "Femme" })
        eq(#manualTalk, 1); eq(manualTalk[1].event, "barTalk"); eq(manualTalk[1].key, "BAR_TALK_EVENT")
        eq(#gameDrink, 1); eq(#gameTurn, 1)

        truthy(offGameDrink() == true); falsy(offGameDrink())
        truthy(offDialogueDrink() == true); falsy(offDialogueDrink())
        truthy(offGameTurn() == true); falsy(offGameTurn())
        truthy(offDialogueTurn() == true); falsy(offDialogueTurn())
        truthy(offCoins() == true); falsy(offCoins())
        truthy(offTalk() == true); falsy(offTalk())
        gameMod.bus.emit("drink", { who = "player", drinks = {} })
        gameMod.bus.emit("turnStart", { turn = 5 })
        gameMod.bus.emit("coinsChanged", 1, 81, "unknown")
        Mod.dialogue.emit("barTalk", { key = "BAR_TALK_AFTER" })
        eq(#gameDrink, 1); eq(#dialogueDrink, 1); eq(#gameTurn, 1)
        eq(#dialogueTurn, 1); eq(#coinsSeen, 1); eq(#manualTalk, 1)
    end)
    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained, tostring(derr))
end)

test("public facade: Mod.effects.on delivers applied/removed/expired and cleanup", function()
    local delays = {}
    withGlobals({
        RegisterHook = function() return 1 end,
        UnregisterHook = function() return true end,
        ExecuteWithDelay = function(ms, fn) delays[#delays + 1] = { ms = ms, fn = fn }; return true end,
        ExecuteInGameThread = function(fn) return fn() end,
    }, function()
        local Mod, m = newPublicMod("PublicEffectsDelivery")
        local applied, removed, expired, all = {}, {}, {}, {}
        local appliedCtx, removedApi = {}, {}
        local full = assert(Mod.effects.define("burn", {
            apply = function(ctx) appliedCtx[#appliedCtx + 1] = ctx end,
            remove = function(ctx) removedApi[#removedApi + 1] = ctx end,
        }))
        eq(full, "PublicEffectsDelivery:burn")
        local offApplied = Mod.effects.on("applied", function(info, ev) applied[#applied + 1] = { info = info, ev = ev } end)
        local offRemoved = Mod.effects.on("removed", function(info, ev) removed[#removed + 1] = { info = info, ev = ev } end)
        local offExpired = Mod.effects.on("expired", function(info, ev) expired[#expired + 1] = { info = info, ev = ev } end)
        local offAll = Mod.effects.on("*", function(info, ev) all[#all + 1] = { info = info, ev = ev } end)
        truthy(type(offApplied) == "function"); truthy(type(offRemoved) == "function")
        truthy(type(offExpired) == "function"); truthy(type(offAll) == "function")

        local target = {}
        local h = assert(Mod.effects.apply("burn", target, { duration = 50, source = "unit", data = { k = 1 } }))
        truthy(h.isActive())
        eq(#applied, 1); eq(applied[1].ev, "applied")
        local info = applied[1].info
        eq(info.id, "PublicEffectsDelivery:burn"); eq(info.effect, "PublicEffectsDelivery:burn")
        eq(info.target, target); eq(info.stacks, 1); eq(info.source, "unit"); eq(info.data.k, 1)
        eq(#all, 1); eq(appliedCtx[1].stacks, 1); eq(appliedCtx[1].target, target)
        truthy(#delays > 0)
        local delay = table.remove(delays)
        delay.fn()
        eq(#expired, 1); eq(expired[1].ev, "expired")
        eq(expired[1].info.id, "PublicEffectsDelivery:burn")
        eq(expired[1].info.target, target); eq(expired[1].info.source, "unit")
        eq(expired[1].info.data.k, 1)
        eq(h.isActive(), false); eq(#applied, 1)
        eq(#removedApi, 1); eq(removedApi[1].reason, "expired"); eq(#all, 2)

        local h2 = assert(Mod.effects.apply("burn", target, { duration = 500 }))
        eq(#applied, 2)
        truthy(offRemoved() == true); falsy(offRemoved())
        eq(h2.remove(), true)
        eq(#removed, 0); eq(#all, 4)
        eq(#removedApi, 2); eq(removedApi[2].reason, "removed")

        -- Applied: detach before a later apply and prove that apply is not delivered.
        local h3 = assert(Mod.effects.apply("burn", target))
        eq(#applied, 3); eq(#all, 5)
        truthy(offApplied() == true); falsy(offApplied())
        local h4 = assert(Mod.effects.apply("burn", target, { duration = 50 }))
        eq(#applied, 3); eq(#all, 6)
        local delay4 = table.remove(delays)
        delay4.fn()
        eq(h4.isActive(), false)
        eq(#expired, 2); eq(#all, 7)
        eq(#removedApi, 3); eq(removedApi[3].reason, "expired")

        -- Expired: detach before a later expiry and prove that expiry is not delivered.
        truthy(offExpired() == true); falsy(offExpired())
        local h5 = assert(Mod.effects.apply("burn", target, { duration = 50 }))
        eq(#applied, 3); eq(#all, 8)
        local delay5 = table.remove(delays)
        delay5.fn()
        eq(h5.isActive(), false)
        eq(#expired, 2); eq(#all, 9)
        eq(#removedApi, 4); eq(removedApi[4].reason, "expired")

        -- Wildcard: detach before a later apply/expiry and prove neither is delivered.
        truthy(offAll() == true); falsy(offAll())
        local h6 = assert(Mod.effects.apply("burn", target, { duration = 50 }))
        eq(#all, 9)
        local delay6 = table.remove(delays)
        delay6.fn()
        eq(h6.isActive(), false)
        eq(#all, 9); eq(#expired, 2); eq(#applied, 3); eq(#removed, 0)
        eq(#removedApi, 5); eq(removedApi[5].reason, "expired")
        -- Pending stale timer callbacks from already-removed effects do not deliver.
        for _, pending in ipairs(delays) do pending.fn() end
        eq(#all, 9); eq(#expired, 2); eq(#applied, 3); eq(#removed, 0)

        local hKeep = assert(Mod.effects.apply("burn", target))
        truthy(hKeep.isActive())
        eq(#all, 9); eq(#expired, 2); eq(#applied, 3)
        local drained, derr = ownership.drain(m.cleanups)
        truthy(drained, tostring(derr))
        eq(h3.isActive(), false); eq(hKeep.isActive(), false)
        eq(Mod.effects.exists("burn"), false)
        eq(#applied, 3); eq(#expired, 2); eq(#removed, 0); eq(#all, 9)
        eq(#removedApi, 6); eq(removedApi[6].reason, "disabled")
        -- A no-op off returning true then false without detaching is rejected by the
        -- later applied/expired/wildcard delivery checks above.
    end)
end)

test("public facade: Mod.endings.on public delivery, errors, unsubscribe and cleanup", function()
    withGlobals({ RegisterHook = function() return 1 end, NotifyOnNewObject = function() return 1 end }, function()
        local Mod, m = newPublicMod("PublicEndingsDelivery")
        local seen = {}
        local off = Mod.endings.on("ending", function(id, info) seen[#seen + 1] = { id = id, info = info } end)
        truthy(type(off) == "function")
        local okBad, errBad = pcall(Mod.endings.on, "newGame", function() end)
        falsy(okBad); truthy(type(errBad) == "string")
        local okHandler, errHandler = pcall(Mod.endings.on, "ending", "nope")
        falsy(okHandler); truthy(type(errHandler) == "string")
        local okAdd, errAdd = Mod.endings.add({ id = "PUBLIC_FACADE_END", title = "Public Facade Ending", heading = "TRUE" })
        eq(okAdd, true, tostring(errAdd))
        local okTrig, res = Mod.endings.trigger("PUBLIC_FACADE_END")
        truthy(okTrig, tostring(res))
        truthy(res.unlocked); truthy(res.isolated); eq(res.id, "PUBLIC_FACADE_END")
        eq(#seen, 1); eq(seen[1].id, "PUBLIC_FACADE_END")
        eq(seen[1].info.custom, true); eq(seen[1].info.title, "Public Facade Ending")
        eq(seen[1].info.heading, "TRUE")
        truthy(off() == true); falsy(off())
        local okAgain = Mod.endings.trigger("PUBLIC_FACADE_END")
        truthy(okAgain); eq(#seen, 1)
        local drained, derr = ownership.drain(m.cleanups)
        truthy(drained, tostring(derr))
        eq(Mod.endings.get("PUBLIC_FACADE_END"), nil)
    end)
end)

test("public facade: Mod.game.famRules ruleChanged delivers its own payload", function()
    package.loaded["api.game_rules_ext"] = nil
    local hooks = {}
    local function fakeArray(items)
        local store = {}
        for i, value in ipairs(items) do store[i] = value end
        return setmetatable({}, {
            __index = function(_, key)
                if type(key) == "number" then return store[key] end
                if key == "GetArrayNum" then return function() return #store end end
                if key == "ForEach" then return function(_, fn) for i = 1, #store do fn(i, store[i]) end end end
                if key == "Find" then return function() return nil end end
                return nil
            end,
            __newindex = function(_, key, value) if type(key) == "number" then store[key] = value end end,
            __len = function() return #store end,
        })
    end
    local mg = { IsValid = function() return true end, GetFullName = function() return "BCS_MainGameSubsystem" end,
        CurrentFamRules = fakeArray({ 1 }), FamRuleGauge = 2 }
    local pp = { IsValid = function() return true end,
        GetCurrentGameLevel = function() return 1 end, GetCurrentRoundIndex = function() return 1 end }
    local fam = { IsValid = function() return true end,
        DrinkerStatus = { AlcoholCurrent = 2, AlcoholMax = 10 } }
    withGlobals({
        RegisterHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1, 2 end,
        NotifyOnNewObject = function() return 1 end,
        FindAllOf = function(cls) if cls == "BCS_MainGameSubsystem" then return { mg } end return {} end,
        FindFirstOf = function(cls)
            if cls == "BCS_MainGameSubsystem" then return mg end
            if cls == "BCS_PlayerProgressSubsystem" then return pp end
            if cls == "BCS_Drinker_Bartender" then return fam end
            return nil
        end,
        StaticFindObject = function() return nil end,
        GetObjectFunctions = function() return {} end,
        FText = function(s) return { ToString = function() return s end } end,
        FName = function(s) return s end,
        ExecuteInGameThread = function(fn) return fn() end,
        ExecuteWithDelay = function() return true end,
    }, function()
        local Mod, m = newPublicMod("PublicFamRulesDelivery")
        local seen = {}
        local off = Mod.game.famRules.on("ruleChanged", function(ev) seen[#seen + 1] = ev end)
        truthy(type(off) == "function")
        local start = hooks["/Script/Bacchus.BCS_MainGameSubsystem:Start"]
        truthy(start and start.post)
        start.post()
        eq(#seen, 1); truthy(seen[1].rules)
        eq(table.concat(seen[1].rules, ","), "1")
        eq(seen[1].initial, true)
        local okBad, errBad = pcall(Mod.game.famRules.on, "nope", function() end)
        falsy(okBad); truthy(type(errBad) == "string")
        truthy(off() == true); falsy(off())
        start.post()
        eq(#seen, 1)
        local drained, derr = ownership.drain(m.cleanups)
        truthy(drained, tostring(derr))
    end)
end)

test("public facade: cutscene, UI, audio, and dialogue wrappers fail soft", function()
    local Mod, m = newPublicMod("PublicStory")
    local image, ierr = Mod.cutscene.screenImage({ image = "a.png" })
    eq(image, nil); truthy(type(ierr) == "string")
    local fade, ferr = Mod.cutscene.fade({ seconds = 1 })
    eq(fade, nil); truthy(type(ferr) == "string")
    local flash, flerr = Mod.cutscene.flash({ seconds = 1 })
    eq(flash, nil); truthy(type(flerr) == "string")
    local flip, pierr = Mod.cutscene.flipbook({ frames = { "a.png" } })
    eq(flip, nil); truthy(type(pierr) == "string")
    local roll, rerr = Mod.cutscene.staffRoll({ data = "/Game/Missing" })
    eq(roll, nil); truthy(type(rerr) == "string")
    local cut, cerr = Mod.cutscene.cutIn({ image = "a.png" })
    eq(cut, nil); truthy(type(cerr) == "string")
    local fam, merr = Mod.cutscene.playFamTrickCutIn({ image = "a.png" })
    eq(fam, nil); truthy(type(merr) == "string")
    local collapse, berr = Mod.cutscene.collapseWhenBlack(nil)
    eq(collapse, nil); truthy(type(berr) == "string")
    eq(Mod.cutscene.stopAll(), 0)

    local uImage, uierr = Mod.ui.screenImage({ image = "a.png" })
    eq(uImage, nil); truthy(type(uierr) == "string")
    local uFade, uferr = Mod.ui.fade({ seconds = 1 })
    eq(uFade, nil); truthy(type(uferr) == "string")
    local uFlash, uflerr = Mod.ui.flash({ seconds = 1 })
    eq(uFlash, nil); truthy(type(uflerr) == "string")
    local uFlip, upierr = Mod.ui.flipbook({ frames = { "a.png" } })
    eq(uFlip, nil); truthy(type(upierr) == "string")
    local uRoll, urerr = Mod.ui.staffRoll({ data = "/Game/Missing" })
    eq(uRoll, nil); truthy(type(urerr) == "string")

    local voice, verr = Mod.audio.voiceEffect("Abyss")
    eq(voice, nil); truthy(type(verr) == "string")
    local state, serr = Mod.audio.voiceEffectState()
    eq(state, nil); truthy(type(serr) == "string")
    local cleared, cerr2 = Mod.audio.clearVoiceEffect(0.1)
    eq(cleared, nil); truthy(type(cerr2) == "string")

    local lip, lerr = Mod.dialogue.lipSync({ movieName = "Mouth" })
    eq(lip, nil); truthy(type(lerr) == "string")
    local lipState, lserr = Mod.dialogue.lipSyncState()
    eq(lipState, nil); truthy(type(lserr) == "string")
    eq(Mod.dialogue.stopLipSync(), false)

    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained, tostring(derr))
end)

test("public facade: battle and game wrappers validate and fail soft", function()
    local Mod, m = newPublicMod("PublicGame")
    withGlobals({
        FindAllOf = function() return {} end,
        FindFirstOf = function() return nil end,
    }, function()
        local glasses = Mod.battle.getGlasses()
        truthy(type(glasses) == "table")
        local positions = Mod.battle.getGlassPositions()
        truthy(type(positions) == "table")
        local modified, modErr = Mod.battle.modifyGlass(1, {})
        eq(modified, false); truthy(type(modErr) == "string")
        local forced, forceErr = Mod.battle.forceGlassPick("player", "left")
        eq(forced, false); truthy(type(forceErr) == "string")
        local famCap, famCapErr = Mod.battle.setFamAlcoholMax(2)
        eq(famCap, nil); truthy(type(famCapErr) == "string")
        local maxIntox = Mod.battle.setMaxIntox(2)
        truthy(type(maxIntox) == "table")
        if type(maxIntox) == "table" and type(maxIntox.clear) == "function" then maxIntox:clear() end
        local skipTurn = soft(function() return Mod.battle.skipTurn("turn") end)
        if type(skipTurn) == "table" and type(skipTurn.clear) == "function" then skipTurn:clear() end
        local skipConsume = soft(function() return Mod.battle.skipConsumption("player") end)
        if type(skipConsume) == "table" and type(skipConsume.clear) == "function" then skipConsume:clear() end
        local broken, breakErr = soft(function() return Mod.battle.breakAllGlasses() end)
        if type(broken) == "table" and type(broken.clear) == "function" then broken:clear() end
        local excluded, excludeErr = soft(function() return Mod.battle.excludeFromChaosTrick(1) end)
        if type(excluded) == "table" and type(excluded.clear) == "function" then excluded:clear() end
    end)

    local okCoins, coinsErr = Mod.game.addCoins(1)
    falsy(okCoins); truthy(type(coinsErr) == "string")
    local okSet, setErr = Mod.game.setCoins(1)
    falsy(okSet); truthy(type(setErr) == "string")
    eq(Mod.game.player.getCoins(), nil)
    local okPAdd, pAddErr = Mod.game.player.addCoins(1)
    falsy(okPAdd); truthy(type(pAddErr) == "string")
    local okPSet, pSetErr = Mod.game.player.setCoins(1)
    falsy(okPSet); truthy(type(pSetErr) == "string")
    truthy(type(Mod.game.ruleNames) == "function")
    truthy(type(Mod.game.ruleNames()) == "table")
    local picked = Mod.game.fam.onPick(function() end)
    truthy(type(picked) == "function")
    if type(picked) == "function" then picked() end
    local rule, ruleErr = Mod.game.famRules.get("missing")
    eq(rule, nil); truthy(type(ruleErr) == "string")
    local poolOk, poolErr = Mod.game.famRules.setPool(1, { add = { 1 } })
    truthy(poolOk == true or type(poolErr) == "string")
    local triggered, triggerErr = Mod.game.famRules.trigger(1)
    truthy(type(triggered) == "boolean" or triggered == nil)
    withGlobals({ FindAllOf = function() return {} end }, function()
        eq(#Mod.game.tricks.list(), 0)
    end)
    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained, tostring(derr))
end)

test("public facade: debug profiler, scenario, and event log wrappers", function()
    local Mod, m = newPublicMod("PublicDebug")
    local snap = Mod.debug.profiler.snapshot()
    truthy(type(snap) == "table")
    local dash = Mod.debug.profiler.dashboard({ top = 1 })
    truthy(type(dash) == "string")
    eq(Mod.debug.scenario.resetState(), true)
    Mod.debug.eventLog.enable({ maxEntries = 4 })
    Mod.debug.eventLog.record("mod", "probe", 1)
    truthy(type(Mod.debug.eventLog.entries()), "table")
    truthy(type(Mod.debug.eventLog.stats()), "table")
    Mod.debug.eventLog.clear()
    Mod.debug.eventLog.disable()
    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained, tostring(derr))
end)

test("public facade: assets wrappers call real Mod.assets", function()
    local texture = { IsValid = function() return true end,
        GetFullName = function() return "Texture2D /Game/Mod/T_ModDriven.T_ModDriven" end,
        GetAddress = function() return 0x5001 end }
    local oldTexture = { IsValid = function() return true end,
        GetFullName = function() return "Texture2D /Game/Test/T_Drink.T_Drink" end,
        GetAddress = function() return 0x5002 end }
    local save = {}
    local names = { "ImportTexture", "ReplaceReferences", "RestoreReferences", "StaticFindObject",
        "FindAllOf", "FindFirstOf", "NotifyOnNewObject", "ExecuteWithDelay", "ExecuteInGameThread", "PndmAudio" }
    for _, name in ipairs(names) do save[name] = rawget(_G, name) end
    ImportTexture = function(path) return texture end
    ReplaceReferences = function(old, new, opts)
        return 1, { changes = { { object = {}, property = "Icon", old = old } } }
    end
    RestoreReferences = function(changes) return #(changes or {}) end
    StaticFindObject = function(path)
        if path == "/Game/Test/T_Drink" or path == "/Game/Test/T_Drink.T_Drink" then return oldTexture end
    end
    FindAllOf = function() return {} end
    FindFirstOf = function(cls)
        if cls == "World" or cls == "PlayerController" or cls == "GameInstance" then
            return { IsValid = function() return true end }
        end
    end
    NotifyOnNewObject = function() return true end
    ExecuteWithDelay = function(_, fn) fn() end
    ExecuteInGameThread = function(fn) fn() end
    PndmAudio = { load = function(path) return texture end }
    local Mod, m = newPublicMod("PublicAssets")
    T.write(m.dir .. "art/icon.png", "png")
    T.write(m.dir .. "replace/readme.txt", "not a replaceable asset")
    local ok, err = pcall(function()
        local imported, ierr = Mod.assets.texture("art/icon.png")
        truthy(imported, tostring(ierr))
        local added, aerr = Mod.assets.add("icon", "art/icon.png")
        truthy(added, tostring(aerr))
        eq(Mod.assets.get("icon"), added)
        local replaced, rerr = Mod.assets.replace("/Game/Test/T_Drink", "art/icon.png")
        truthy(replaced, tostring(rerr))
        local count, errs = Mod.assets.replaceFromFolder("replace/")
        eq(count, 0); truthy(type(errs) == "table")
        local restored, restoreErr = Mod.assets.restoreAll()
        truthy(type(restored) == "number", tostring(restoreErr))
    end)
    for _, name in ipairs(names) do rawset(_G, name, save[name]) end
    if not ok then error(err, 0) end
    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained, tostring(derr))
end)
