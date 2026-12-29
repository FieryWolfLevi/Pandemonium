-- Tests for api/lifecycle.lua (the shared run-lifecycle detector), the run/reset wiring in
-- api/run_state.lua and api/route.lua, and the coin-source attribution in api/coin_sources.lua.
local lifecycle = require("api.lifecycle")
local runMod = require("api.run_state")
local routeMod = require("api.route")
local phases = require("api.game_phases")
local coinSources = require("api.coin_sources")
local events = require("api.game_events")
local test, eq = T.test, T.eq

local function obj(cls, props, addr)
    local o = {}
    for k, v in pairs(props or {}) do o[k] = v end
    function o:IsValid() return true end
    function o:GetAddress() return addr or 1 end
    function o:GetClass()
        return {
            GetFName = function() return { ToString = function() return cls end } end,
            GetName = function() return cls end,
            GetFullName = function() return "/Game/Test/" .. cls .. "." .. cls end,
            GetPathName = function() return "/Game/Test/" .. cls .. "." .. cls end,
        }
    end
    function o:GetFullName() return "/Game/Test/" .. cls .. "." .. cls end
    return o
end

local function hookTable()
    return {}
end

local function fakeEngine(opts)
    opts = opts or {}
    local hooks, notifiers = hookTable(), {}
    local clock = opts.clock or 0
    local engine = {
        hooks = hooks,
        notifiers = notifiers,
        registerHook = function(path, pre, post)
            hooks[path] = { path = path, pre = pre, post = post }
            return true
        end,
        notifyOnNewObject = function(path, fn) notifiers[path] = fn; return true end,
        getObjectFunctions = opts.getObjectFunctions or function() return {} end,
        find = opts.find or function() return nil end,
        schedule = function(fn) if opts.defer then opts.defer[#opts.defer + 1] = fn else fn() end end,
        warn = function() end,
        now = function() clock = clock + (opts.step or 1); return clock end,
    }
    return engine
end

local function detach(d)
    d:stop()
    lifecycle.reset()
end

test("lifecycle: pure ending matching and id resolution", function()
    eq(lifecycle.matchesEnding("GA_MainGameState_Ending_C"), true)
    eq(lifecycle.matchesEnding("GA_MainGameState_Ending_True_C"), true)
    eq(lifecycle.matchesEnding("WB_Ending_Kari_C"), true)
    eq(lifecycle.matchesEnding("GA_MainGameState_GameOver_C"), false)
    eq(lifecycle.resolveEndingId(obj("GA_MainGameState_Ending_C", { EndingID = "END_040" })), "END_040")
    eq(lifecycle.resolveEndingId(obj("GA_MainGameState_Ending_C", { EndingIndex = 70 })), "END_070")
    eq(lifecycle.resolveEndingId(obj("GA_MainGameState_Ending_C", {})), nil)
    eq(lifecycle.resolveEndingId({ IsValid = function() return false end }), nil)
end)

test("lifecycle: only reflected title functions are hooked using object paths", function()
    local eng = fakeEngine({ getObjectFunctions = function() return { "OnNewGameClicked" } end })
    local d = lifecycle.new(eng)
    local title = obj("WB_Title_C", {}, 1)
    title.GetClass = function()
        return { GetFullName = function() return "WidgetBlueprintGeneratedClass " .. lifecycle.PATHS.titleClass end }
    end
    d:wireTitle(title)
    T.truthy(eng.hooks[lifecycle.PATHS.titleClass .. ":OnNewGameClicked"])
    eq(eng.hooks[lifecycle.PATHS.titleClass .. ":Button_NewGame"], nil)
    detach(d)
end)

test("lifecycle: title New Game handler is discovered and fired", function()
    local eng = fakeEngine({ getObjectFunctions = function() return { "Button_NewGame", "Button_Quit" } end })
    local d = lifecycle.new(eng)
    local seen = {}
    d:on("newGame", function(info) seen[#seen + 1] = { event = "newGame", source = info.source } end)
    d:on("runReset", function(ctx) seen[#seen + 1] = { event = "runReset", reason = ctx.reason } end)
    d:install()
    T.truthy(eng.notifiers[lifecycle.PATHS.titleClass], "title widget observer missing")
    eng.notifiers[lifecycle.PATHS.titleClass](obj("WB_Title_C", {}, 1))
    local found
    for path, h in pairs(eng.hooks) do
        if path:find(":Button_NewGame", 1, true) then found = h end
    end
    T.truthy(found, "generated New Game click hook missing")
    found.post()
    eq(#seen, 2); eq(seen[1].event, "newGame"); eq(seen[1].source, "title")
    eq(seen[2].event, "runReset"); eq(seen[2].reason, "newGame")
    detach(d)
end)

test("lifecycle: SYS_NEWGAME dialogue starts a new run", function()
    local eng = fakeEngine()
    local d = lifecycle.new(eng)
    local resets, newGames = {}, {}
    d:on("newGame", function(info) newGames[#newGames + 1] = info.source end)
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:install()
    local hook = eng.hooks[lifecycle.PATHS.dialogue]
    T.truthy(hook and hook.pre, "dialogue hook missing")
    local request = { get = function() return { TextKey = "SYS_NEWGAME_000" } end }
    hook.pre(nil, request)
    eq(#newGames, 1); eq(newGames[1], "dialogue")
    eq(#resets, 1); eq(resets[1], "newGame")
    -- an unrelated dialogue line is ignored
    hook.pre(nil, { get = function() return { TextKey = "BAR_001" } end })
    eq(#newGames, 1)
    detach(d)
end)

test("lifecycle: battle start at level 1 round 0 resets after a later position", function()
    local level, round = 4, 2
    local pp = obj("BCS_PlayerProgressSubsystem", {
        GetCurrentGameLevel = function() return level end,
        GetCurrentRoundIndex = function() return round end,
        GetLP = function() return 2 end,
    })
    local eng = fakeEngine({ find = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end })
    local d = lifecycle.new(eng)
    local newGames, resets = {}, {}
    d:on("newGame", function(info) newGames[#newGames + 1] = info.source end)
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:install()
    local start = eng.hooks[lifecycle.PATHS.start]
    T.truthy(start and start.post, "start hook missing")
    start.post()
    eq(#newGames, 0) -- first start of the process establishes the position
    level, round = 1, 0
    start.post()
    eq(#newGames, 1); eq(newGames[1], "start")
    eq(#resets, 1); eq(resets[1], "newGame")
    detach(d)
end)

test("lifecycle: title New Game is not counted twice by the start fallback", function()
    local level, round = 1, 0
    local pp = obj("BCS_PlayerProgressSubsystem", {
        GetCurrentGameLevel = function() return level end,
        GetCurrentRoundIndex = function() return round end,
        GetLP = function() return 2 end,
    })
    local eng = fakeEngine({ find = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end })
    local d = lifecycle.new(eng)
    local n = 0
    d:on("newGame", function() n = n + 1 end)
    d:install()
    d:titleNewGame("title")
    eng.hooks[lifecycle.PATHS.start].post()
    eq(n, 1)
    detach(d)
end)

test("lifecycle: game over resets only when lives reached zero", function()
    local lp = 2
    local pp = obj("BCS_PlayerProgressSubsystem", {
        GetCurrentGameLevel = function() return 2 end,
        GetCurrentRoundIndex = function() return 1 end,
        GetLP = function() return lp end,
    })
    local eng = fakeEngine({ find = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end })
    local d = lifecycle.new(eng)
    local over, resets = {}, {}
    d:on("gameOver", function(info) over[#over + 1] = info.lifePoints end)
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:install()
    local hook = eng.hooks[lifecycle.PATHS.stateClass:format("GameOver", "GameOver") .. ":K2_ActivateAbility"]
    T.truthy(hook and hook.post, "GameOver activation hook missing")
    hook.post()
    eq(#over, 0)
    lp = 0
    hook.post()
    eq(#over, 1); eq(over[1], 0)
    eq(#resets, 1); eq(resets[1], "gameOver")
    detach(d)
end)

test("lifecycle: ending ability and widget fire once, and reshape the following runReset", function()
    local deferred = {}
    local eng = fakeEngine({ defer = deferred })
    local d = lifecycle.new(eng)
    local endings, resets = {}, {}
    d:on("ending", function(id, info) endings[#endings + 1] = { id = id, className = info.className } end)
    d:on("runReset", function(ctx) resets[#resets + 1] = { reason = ctx.reason, id = ctx.id } end)
    d:install()

    local ability = obj("GA_MainGameState_Ending_C", { EndingID = "END_040" }, 41)
    eng.notifiers[lifecycle.PATHS.abilityBase](ability)
    eq(#endings, 0) -- scheduled for the next frame
    eq(#deferred, 1)
    deferred[1]()
    eq(#endings, 1); eq(endings[1].id, "END_040"); eq(endings[1].className, "GA_MainGameState_Ending_C")
    eq(#resets, 1); eq(resets[1].reason, "ending"); eq(resets[1].id, "END_040")

    -- same object again: de-duplicated by address
    eng.notifiers[lifecycle.PATHS.abilityBase](ability)
    eq(#deferred, 1)
    -- widget ending with a different id
    eng.notifiers[lifecycle.PATHS.widgetBase](obj("WB_Ending_Kari_C", { EndingIndex = 70 }, 42))
    deferred[#deferred]()
    eq(#endings, 2); eq(endings[2].id, "END_070")
    eq(#resets, 2)
    detach(d)
end)

test("lifecycle: a GameOver immediately followed by END_000 resets the run once", function()
    local lp = 0
    local pp = obj("BCS_PlayerProgressSubsystem", {
        GetCurrentGameLevel = function() return 1 end,
        GetCurrentRoundIndex = function() return 0 end,
        GetLP = function() return lp end,
    })
    local eng = fakeEngine({ step = 0.1, find = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end })
    local d = lifecycle.new(eng)
    local resets = 0
    d:on("runReset", function() resets = resets + 1 end)
    d:install()
    local hook = eng.hooks[lifecycle.PATHS.stateClass:format("GameOver", "GameOver") .. ":K2_ActivateAbility"]
    hook.post()
    eq(resets, 1)
    d:triggerEnding("END_000", {})
    eq(resets, 1) -- same run boundary, coalesced
    detach(d)
end)

test("lifecycle: shared registry installs one set of hooks for every subscriber", function()
    lifecycle.reset()
    local eng = fakeEngine()
    local shared = lifecycle.configure(eng)
    local before = 0
    for _ in pairs(eng.hooks) do before = before + 1 end
    T.truthy(before > 0)
    local a = lifecycle.on("newGame", function() end)
    local b = lifecycle.on("runReset", function() end)
    local after = 0
    for _ in pairs(eng.hooks) do after = after + 1 end
    eq(after, before)
    eq(lifecycle.getShared(), shared)
    a(); b()
    lifecycle.reset()
end)

test("lifecycle: trigger helper drives the shared detector", function()
    lifecycle.reset()
    local eng = fakeEngine()
    lifecycle.configure(eng)
    local got = {}
    lifecycle.on("newGame", function(info) got[#got + 1] = info.source end)
    lifecycle.trigger("newGame", "probe")
    eq(got[1], "probe")
    local over = {}
    local offOver = lifecycle.on("gameOver", function(info) over[#over + 1] = info.lifePoints end)
    lifecycle.trigger("gameOver", "probe", { lifePoints = 0 })
    eq(#over, 1); eq(over[1], 0)
    offOver()
    lifecycle.reset()
end)

test("run: lifecycle runReset resets the store and gameStart only tracks", function()
    local values = {}
    local data = { get = function(k) return values[k] end, set = function(k, v) values[k] = v; return true end }
    local callbacks, offs = {}, 0
    local fake = {
        available = function() return true end,
        on = function(event, fn) eq(event, "runReset"); callbacks.runReset = fn; return function() offs = offs + 1 end end,
    }
    local subs = {}
    local Mod = { data = data, game = { on = function(name, fn) subs[name] = fn; return function() offs = offs + 1 end end } }
    local m = { id = "R", enabled = true, cleanups = {} }
    local st = runMod.forMod(m, {}, Mod, { lifecycle = fake, lifecycleAvailable = true })
    st.set("x", 1)
    callbacks.runReset({ reason = "newGame" })
    eq(st.get("x"), nil)
    st.set("y", 2)
    subs.gameStart({ level = 1, round = 0 })
    eq(st.get("y"), 2) -- the reset already happened; gameStart only records the position
    callbacks.runReset({ reason = "ending", id = "END_000" })
    eq(st.get("y"), nil)
    eq(#m.cleanups, 1)
    m.cleanups[1]()
    eq(offs, 2)
end)

test("route: shared runReset clears in-memory routes", function()
    local dir = T.tmpdir()
    local fake = { on = function() return function() end end }
    local callbacks = {}
    fake.on = function(event, fn) eq(event, "runReset"); callbacks.runReset = fn; return function() end end
    local m = { id = "RT", dir = dir, enabled = true, cleanups = {} }
    local Mod = { data = require("api.moddata").new({ fs = require("core.fs"), path = dir .. "data.json", id = "RT" }) }
    local r = routeMod.forMod(m, {}, Mod, { now = function() return 1 end, lifecycle = fake })
    local rt = r.new("q", { "a", "b" })
    rt.advance()
    eq(rt.current(), "b")
    callbacks.runReset({ reason = "newGame" })
    eq(rt.current(), "a")
end)

-----------------------------------------------------------------------------------------------
-- coin sources
-----------------------------------------------------------------------------------------------
test("coins: tagged source hint expires after the window", function()
    phases.clearCoinSourceHint()
    local clock = 100
    T.truthy(phases.tagNextCoinSource("bunny", 3, clock))
    eq(phases.pendingCoinSourceHint(), "bunny")
    eq(phases.coinSource(5, { now = clock + 1 }), "bunny")
    eq(phases.pendingCoinSourceHint(), nil)
    T.truthy(phases.tagNextCoinSource("soul purchase", 1, clock))
    eq(phases.coinSource(5, { now = clock + 2 }), "unknown")
    eq(phases.tagNextCoinSource("not a source", 1, clock), false)
    phases.clearCoinSourceHint()
end)

test("coins: phase tracker hint expiry", function()
    local clock = 10
    local inst = phases.new({ bus = events.new({}), registerHook = function() end,
        now = function() clock = clock + 1; return clock end, warn = function() end })
    inst:setCoinHint("bunny", 1)
    eq(inst:coinSource(5), "bunny")
    inst:setCoinHint("bunny", 1)
    clock = clock + 10
    eq(inst:coinSource(5), "unknown")
end)

test("coins: script classification", function()
    eq(coinSources.scriptKind("CS_Search_Rabbit"), "bunny")
    eq(coinSources.scriptKind("/Game/Bacchus/Gameplay/Search/Rabbit/BP_InteractObject_Rabbit.BP_InteractObject_Rabbit_C"), "bunny")
    eq(coinSources.scriptKind("CS_Search_AcquireSoul"), "soul")
    eq(coinSources.scriptKind("CS_Search_InteractSoul"), "soul")
    eq(coinSources.scriptKind("CS_Search_DoorToBar"), nil)
    local p = { get = function() return "CS_Search_Rabbit" end }
    eq(coinSources.kindFromArgs(nil, p), "bunny")
end)

test("coins: rabbit and soul hooks tag the next AddCoin and emit events", function()
    coinSources.reset()
    phases.clearCoinSourceHint()
    local hooks, notifiers, busSeen = {}, {}, {}
    local rabbit = obj("BP_InteractObject_Rabbit_C", {}, 1)
    local soul = obj("BCS_SoulDataAsset", { SoulName = "Greed", SoulID = 101 }, 2)
    local progress = obj("BCS_PlayerProgressSubsystem", {}, 3)
    local find = function(cls)
        if cls == "BP_InteractObject_Rabbit_C" or cls:find("InteractObject_Rabbit", 1, true) then return rabbit end
        if cls == "BCS_PlayerProgressSubsystem" then return progress end
        return nil
    end
    local functions = function(o)
        if o == rabbit then return { "ReceiveActorOnClicked", "InteractRabbit", "GetRabbitId" } end
        if o == progress then return { "AcquireSoul", "GetSoul" } end
        return {}
    end
    local bus = events.new({})
    bus.on("bunny", function(info) busSeen[#busSeen + 1] = "bunny:" .. tostring(info and info.source) end)
    bus.on("soulAcquired", function(name) busSeen[#busSeen + 1] = "soul:" .. tostring(name) end)

    coinSources.install({
        registerHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return true end,
        notifyOnNewObject = function(path, fn) notifiers[path] = fn; return true end,
        find = find,
        getObjectFunctions = functions,
        bus = bus,
        tagCoinSource = phases.tagNextCoinSource,
        warn = function() end,
    })

    local clicked
    for path in pairs(hooks) do if path:find("InteractObject_Rabbit", 1, true) and path:find("ReceiveActorOnClicked", 1, true) then clicked = path end end
    T.truthy(clicked, "rabbit click hook missing")
    hooks[clicked].pre()
    eq(busSeen[1], "bunny:bunny")
    eq(phases.coinSource(50, {}), "bunny")

    local acquire = hooks["/Script/Bacchus.BCS_PlayerProgressSubsystem:AcquireSoul"]
    T.truthy(acquire and acquire.pre, "soul acquisition hook missing")
    acquire.pre(nil, { get = function() return soul end })
    eq(busSeen[2], "soul:Greed")
    eq(phases.coinSource(-50, {}), "soul purchase")

    -- ChobiScript / search entry point also classifies the script parameter
    local scriptHook = hooks[coinSources.PATHS.scriptHooks[1]]
    T.truthy(scriptHook and scriptHook.pre, "script hook missing")
    scriptHook.pre(nil, { get = function() return "CS_Search_AcquireSoul" end })
    eq(busSeen[3], "soul:nil")

    local probe = coinSources.probe()
    T.truthy(type(probe) == "table")
    coinSources.reset()
    phases.clearCoinSourceHint()
end)

test("coins: public event names are added to Mod.game", function()
    local game = require("api.game")
    coinSources.reset()
    local fake = { game = { events = { "gameStart" } }, log = { warn = function() end } }
    coinSources.forMod({ id = "C" }, {}, fake)
    local hasBunny, hasSoul = false, false
    for _, name in ipairs(fake.game.events) do
        if name == "bunny" then hasBunny = true end
        if name == "soulAcquired" then hasSoul = true end
    end
    T.truthy(hasBunny); T.truthy(hasSoul)
    local inGlobal = false
    for _, name in ipairs(game.EVENTS) do if name == "soulAcquired" then inGlobal = true end end
    T.truthy(inGlobal)
    coinSources.reset()
end)

test("lifecycle: stop and reset unregister all hooks and object notifiers", function()
    local nextId = 0
    local activeHooks, activeNotifies = {}, {}
    local eng = fakeEngine()
    eng.registerHook = function(path, pre, post)
        nextId = nextId + 1
        activeHooks[nextId] = path
        eng.hooks[path] = { path = path, pre = pre, post = post }
        return nextId, 0
    end
    eng.unregisterHook = function(id)
        local existed = activeHooks[id] ~= nil
        activeHooks[id] = nil
        return existed
    end
    eng.notifyOnNewObject = function(path, fn)
        nextId = nextId + 1
        activeNotifies[nextId] = path
        eng.notifiers[path] = fn
        return nextId
    end
    eng.unregisterNotify = function(id)
        local existed = activeNotifies[id] ~= nil
        activeNotifies[id] = nil
        return existed
    end
    local function count(tbl)
        local n = 0
        for _ in pairs(tbl) do n = n + 1 end
        return n
    end

    lifecycle.configure(eng)
    T.truthy(count(activeHooks) > 0)
    T.truthy(count(activeNotifies) > 0)

    lifecycle.reset()
    eq(count(activeHooks), 0, "lifecycle.reset() must unregister all native hooks")
    eq(count(activeNotifies), 0, "lifecycle.reset() must unregister all native notifiers")
end)

-----------------------------------------------------------------------------------------------
-- H51: run-boundary identity (actual transitions and consumed signals, never elapsed time)
-----------------------------------------------------------------------------------------------
local function progressEngine(progress, opts)
    opts = opts or {}
    local pp = obj("BCS_PlayerProgressSubsystem", {
        GetCurrentGameLevel = function() return progress.level end,
        GetCurrentRoundIndex = function() return progress.round end,
        GetLP = function() return progress.lp end,
    })
    local eng = fakeEngine(opts)
    eng.find = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end
    return eng
end

local function makeStore(d, values)
    values = values or {}
    local data = {
        get = function(k) return values[k] end,
        set = function(k, v) values[k] = v; return true end,
    }
    local bridge = {
        available = function() return true end,
        on = function(event, fn) return d:on(event, fn) end,
    }
    local m = { id = "RL", enabled = true, cleanups = {} }
    local store = runMod.forMod(m, {}, { data = data }, { lifecycle = bridge, lifecycleAvailable = true })
    return store, values
end

local function gameOverHook(eng)
    return eng.hooks[lifecycle.PATHS.stateClass:format("GameOver", "GameOver") .. ":K2_ActivateAbility"]
end

test("lifecycle: accepted New Game at 0.3 and 0.7 resets the run with a write between boundaries", function()
    for _, at in ipairs({ 0.3, 0.7 }) do
        local clock = 0
        local progress = { level = 1, round = 0, lp = 0 }
        local eng = progressEngine(progress)
        eng.now = function() return clock end
        local d = lifecycle.new(eng)
        local resets, newGames, gameOvers, endings = {}, {}, {}, {}
        d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
        d:on("newGame", function(info) newGames[#newGames + 1] = info.source end)
        d:on("gameOver", function(info) gameOvers[#gameOvers + 1] = info.lifePoints end)
        d:on("ending", function(id) endings[#endings + 1] = id end)
        d:install()
        local store = makeStore(d)
        local hook = gameOverHook(eng)
        T.truthy(hook and hook.post, "GameOver activation hook missing")
        local startHook = eng.hooks[lifecycle.PATHS.start]
        T.truthy(startHook and startHook.post, "start hook missing")

        store.set("x", 7)
        clock = 0; hook.post()
        eq(#gameOvers, 1); eq(#resets, 1); eq(resets[1], "gameOver"); eq(store.get("x"), nil)
        store.set("x", 7)
        clock = 0.1; T.truthy(d:triggerEnding("END_000", {}))
        eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 7)
        clock = at; T.truthy(d:titleNewGame("title"))
        eq(#newGames, 1); eq(#resets, 2); eq(resets[2], "newGame"); eq(store.get("x"), nil)
        clock = at + 0.05; startHook.post()
        eq(#newGames, 1); eq(#resets, 2)
        detach(d)
    end
end)

test("lifecycle: repeated title signals stay one boundary and canceled starts do not swallow later runs", function()
    local clock = 0
    local progress = { level = 1, round = 0, lp = 2 }
    local eng = progressEngine(progress)
    eng.now = function() return clock end
    local d = lifecycle.new(eng)
    local resets, newGames, gameOvers = {}, {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("newGame", function(info) newGames[#newGames + 1] = info.source end)
    d:on("gameOver", function(info) gameOvers[#gameOvers + 1] = info.lifePoints end)
    d:install()
    local startHook = eng.hooks[lifecycle.PATHS.start]
    T.truthy(startHook and startHook.post, "start hook missing")
    local store = makeStore(d)

    T.truthy(d:titleNewGame("title"))
    eq(#newGames, 1); eq(#resets, 1)
    clock = 5
    eq(d:titleNewGame("title"), false)
    eq(#newGames, 1); eq(#resets, 1)
    store.set("x", 4)

    -- canceled start: a real non-new-game start (Continue) clears the pending title acceptance
    progress.level, progress.round = 4, 2
    clock = 5.1; startHook.post()
    eq(#newGames, 1); eq(#resets, 1); eq(store.get("x"), 4)

    -- a later fallback start at level 1 / round 0 must reset instead of being consumed by the old click
    progress.level, progress.round = 1, 0
    clock = 5.2; startHook.post()
    eq(#newGames, 2); eq(newGames[2], "start"); eq(#resets, 2); eq(store.get("x"), nil)

    -- accepted New Game immediately after a consumed start is distinct at the same elapsed time
    store.set("y", 9)
    clock = 5.2; T.truthy(d:titleNewGame("title"))
    eq(#newGames, 3); eq(#resets, 3); eq(store.get("y"), nil)
    clock = 5.3; startHook.post()
    eq(#newGames, 3); eq(#resets, 3)
    detach(d)
end)

test("lifecycle: rapid distinct game overs reset while duplicate signals preserve later writes", function()
    local clock = 0
    local progress = { level = 2, round = 1, lp = 0 }
    local eng = progressEngine(progress)
    eng.now = function() return clock end
    local d = lifecycle.new(eng)
    local resets, gameOvers = {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("gameOver", function(info) gameOvers[#gameOvers + 1] = info.lifePoints end)
    d:install()
    local hook = gameOverHook(eng)
    T.truthy(hook and hook.post, "GameOver hook missing")
    local store = makeStore(d)

    store.set("x", 1)
    clock = 0; hook.post()
    eq(#gameOvers, 1); eq(#resets, 1); eq(store.get("x"), nil)

    -- changed level/round identity inside the old 1 s game-over window is a distinct boundary
    store.set("x", 2)
    progress.level, progress.round = 3, 1
    clock = 0.1; hook.post()
    eq(#gameOvers, 2); eq(#resets, 2); eq(store.get("x"), nil)

    -- a rapid game over after an accepted New Game is distinct even at the same level/round/lives
    store.set("x", 3)
    clock = 0.2; T.truthy(d:titleNewGame("title"))
    eq(#resets, 3); eq(store.get("x"), nil)
    progress.level, progress.round, progress.lp = 1, 0, 0
    clock = 0.3; hook.post()
    eq(#gameOvers, 3); eq(#resets, 4); eq(store.get("x"), nil)

    -- duplicate source delivery for that same boundary at a long delay is suppressed and keeps writes
    store.set("x", 4)
    clock = 20; hook.post()
    eq(#gameOvers, 3); eq(#resets, 4); eq(store.get("x"), 4)

    -- an observed state transition away and back makes the next zero-lives event distinct again
    progress.lp = 2; clock = 20.1
    T.truthy(d:triggerEnding("END_040", {}))
    eq(#resets, 5)
    store.set("x", 5)
    progress.level, progress.round, progress.lp = 1, 0, 0
    clock = 20.2; hook.post()
    eq(#gameOvers, 4); eq(#resets, 6); eq(store.get("x"), nil)
    detach(d)
end)

test("lifecycle: two endings and changed identity with the same ID reset inside the old windows", function()
    local clock = 0
    local progress = { level = 2, round = 1, lp = 2 }
    local eng = progressEngine(progress)
    eng.now = function() return clock end
    local d = lifecycle.new(eng)
    local resets, endings = {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("ending", function(id) endings[#endings + 1] = id end)
    d:install()
    local store = makeStore(d)

    -- two distinct endings inside the old 0.5 s reset window
    store.set("x", 1); clock = 0; T.truthy(d:triggerEnding("END_040", {}))
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), nil)
    store.set("x", 2); clock = 0.1; T.truthy(d:triggerEnding("END_070", {}))
    eq(#endings, 2); eq(#resets, 2); eq(store.get("x"), nil)

    -- same ID with changed level/round identity inside the old 10 s ID window
    store.set("x", 3); progress.level = 3
    clock = 0.2; T.truthy(d:triggerEnding("END_040", {}))
    eq(#endings, 3); eq(#resets, 3); eq(store.get("x"), nil)

    -- same ID after an accepted New Game inside both old windows
    store.set("x", 4); clock = 2.5; T.truthy(d:titleNewGame("title"))
    eq(#resets, 4); eq(store.get("x"), nil)
    store.set("x", 5); clock = 2.6; T.truthy(d:triggerEnding("END_040", {}))
    eq(#endings, 4); eq(#resets, 5); eq(store.get("x"), nil)

    -- duplicate same ID/state/identity at a long delay is suppressed and keeps the write
    store.set("x", 6); clock = 40
    eq(d:triggerEnding("END_040", {}), false)
    eq(#endings, 4); eq(#resets, 5); eq(store.get("x"), 6)
    detach(d)
end)

test("lifecycle: END_000 shares its GameOver boundary even when late, but stale endings cannot reset a new run", function()
    local clock = 0
    local progress = { level = 1, round = 0, lp = 0 }
    local deferred = {}
    local eng = progressEngine(progress, { defer = deferred })
    eng.now = function() return clock end
    local d = lifecycle.new(eng)
    local resets, endings = {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("ending", function(id) endings[#endings + 1] = id end)
    d:install()
    local hook = gameOverHook(eng)
    T.truthy(hook and hook.post, "GameOver hook missing")
    local notifier = eng.notifiers[lifecycle.PATHS.abilityBase]
    T.truthy(notifier, "ending observer missing")
    local store = makeStore(d)

    -- GameOver at 0, END_000 observed at 0.9 and resolved at 1.0 (past the old 0.5 s reset window)
    clock = 0; hook.post()
    eq(#resets, 1)
    store.set("x", 7)
    clock = 0.9; notifier(obj("GA_MainGameState_Ending_C", { EndingID = "END_000" }, 51))
    eq(#deferred, 1)
    clock = 1.0; deferred[1]()
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 7)
    detach(d)

    -- stale ending observed before an accepted New Game resolves after it and must not reset the new run
    clock = 0
    local progress2 = { level = 1, round = 0, lp = 0 }
    local deferred2 = {}
    local eng2 = progressEngine(progress2, { defer = deferred2 })
    eng2.now = function() return clock end
    local d2 = lifecycle.new(eng2)
    local resets2, endings2 = {}, {}
    d2:on("runReset", function(ctx) resets2[#resets2 + 1] = ctx.reason end)
    d2:on("ending", function(id, info) endings2[#endings2 + 1] = { id, info.stale } end)
    d2:install()
    local hook2 = gameOverHook(eng2)
    local notifier2 = eng2.notifiers[lifecycle.PATHS.abilityBase]
    T.truthy(hook2 and hook2.post, "GameOver hook missing"); T.truthy(notifier2, "ending observer missing")
    local store2 = makeStore(d2)

    clock = 0; hook2.post()
    eq(#resets2, 1)
    clock = 0.1; notifier2(obj("GA_MainGameState_Ending_C", { EndingID = "END_000" }, 52))
    eq(#deferred2, 1)
    store2.set("x", 8)
    clock = 0.3; T.truthy(d2:titleNewGame("title"))
    eq(#resets2, 2); eq(store2.get("x"), nil)
    store2.set("x", 9)
    clock = 1.2; deferred2[1]()
    eq(#endings2, 1); eq(endings2[1][1], "END_000"); eq(endings2[1][2], true)
    eq(#resets2, 2); eq(store2.get("x"), 9)
    detach(d2)
end)

test("lifecycle: unavailable clock, missing state and reload fail safely and preserve persistent data", function()
    -- throwing clock does not break accepted boundaries or suppress later distinct ones
    local progress = { level = 1, round = 0, lp = 0 }
    local eng = progressEngine(progress)
    local d = lifecycle.new(eng)
    local resets, gameOvers, newGames = {}, {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("gameOver", function(info) gameOvers[#gameOvers + 1] = info.lifePoints end)
    d:on("newGame", function(info) newGames[#newGames + 1] = info.source end)
    d:install()
    eng.now = function() error("clock unavailable") end
    local store = makeStore(d)
    store.set("x", 1)
    T.truthy(d:triggerGameOver({ lifePoints = 0, level = 1, round = 0 }))
    eq(#gameOvers, 1); eq(#resets, 1); eq(store.get("x"), nil)
    store.set("x", 2)
    T.truthy(d:titleNewGame("title"))
    eq(#newGames, 1); eq(#resets, 2); eq(store.get("x"), nil)
    detach(d)

    -- unreadable lives: GameOver never invents a reset; a readable zero-lives state then resets
    local lpProgress = { level = 1, round = 0, lp = nil }
    local lpEng = progressEngine(lpProgress)
    local lpDetector = lifecycle.new(lpEng)
    local lpResets, lpOvers = {}, {}
    lpDetector:on("runReset", function(ctx) lpResets[#lpResets + 1] = ctx.reason end)
    lpDetector:on("gameOver", function(info) lpOvers[#lpOvers + 1] = info.lifePoints end)
    lpDetector:install()
    eq(lpDetector:onGameOver(), false)
    eq(#lpResets, 0); eq(#lpOvers, 0)
    lpProgress.lp = 0
    T.truthy(lpDetector:onGameOver())
    eq(#lpResets, 1); eq(#lpOvers, 1)
    detach(lpDetector)

    -- missing progress state: game-over/start fail without reset; repeated newGame stays one pending
    local clock = 0
    local missing = fakeEngine()
    missing.now = function() return clock end
    local d2 = lifecycle.new(missing)
    local resets2, newGames2 = {}, {}
    d2:on("runReset", function(ctx) resets2[#resets2 + 1] = ctx.reason end)
    d2:on("newGame", function(info) newGames2[#newGames2 + 1] = info.source end)
    d2:install()
    local values = {}
    local store2 = makeStore(d2, values)
    values["persist"] = "keep"
    store2.set("run", 1)
    eq(d2:onGameOver(), false); eq(d2:onStart(), false)
    eq(#resets2, 0)
    T.truthy(d2:titleNewGame("title"))
    eq(#newGames2, 1); eq(#resets2, 1)
    eq(store2.get("run"), nil); eq(values["persist"], "keep")
    store2.set("run", 2)
    clock = 5
    eq(d2:titleNewGame("title"), false)
    eq(#newGames2, 1); eq(#resets2, 1); eq(store2.get("run"), 2)

    -- reload: stop/install clears stale pending/identity; first boundary is accepted again, persistent data stays
    clock = 5.1
    d2:stop(); d2:install()
    local resets3, newGames3 = {}, {}
    d2:on("runReset", function(ctx) resets3[#resets3 + 1] = ctx.reason end)
    d2:on("newGame", function(info) newGames3[#newGames3 + 1] = info.source end)
    local store3 = makeStore(d2, values)
    eq(values["persist"], "keep"); eq(store3.get("run"), 2)
    T.truthy(d2:titleNewGame("title"))
    eq(#newGames3, 1); eq(#resets3, 1)
    eq(store3.get("run"), nil); eq(values["persist"], "keep")
    -- with state still missing and the accepted signal unconsumed, a repeated signal stays one boundary
    store3.set("run", 3)
    clock = 6
    eq(d2:titleNewGame("title"), false)
    eq(#newGames3, 1); eq(#resets3, 1); eq(store3.get("run"), 3)
    detach(d2)
end)

test("lifecycle: an accepted ending supersedes an unconsumed title acceptance inside old windows", function()
    local clock = 0
    local progress = { level = 2, round = 1, lp = 2 }
    local eng = progressEngine(progress)
    eng.now = function() return clock end
    local d = lifecycle.new(eng)
    local resets, newGames, endings = {}, {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("newGame", function(info) newGames[#newGames + 1] = info.source end)
    d:on("ending", function(id) endings[#endings + 1] = id end)
    d:install()
    local store = makeStore(d)

    T.truthy(d:titleNewGame("title"))
    eq(#newGames, 1); eq(#resets, 1)
    -- ending is an actual run boundary and supersedes the unconsumed title acceptance
    store.set("x", 4)
    clock = 0.1; T.truthy(d:triggerEnding("END_040", {}))
    eq(#endings, 1); eq(#resets, 2); eq(store.get("x"), nil)
    -- a distinct accepted New Game immediately after the ending must reset (old 1 s window)
    store.set("x", 5)
    clock = 0.2; T.truthy(d:titleNewGame("title"))
    eq(#newGames, 2); eq(#resets, 3); eq(store.get("x"), nil)
    detach(d)
end)

test("lifecycle: duplicate GameOver keeps one reset when progress state becomes unreadable after a readable boundary", function()
    local clock = 0
    local progress = { level = 2, round = 1, lp = 0 }
    local pp = obj("BCS_PlayerProgressSubsystem", {
        GetCurrentGameLevel = function() return progress.level end,
        GetCurrentRoundIndex = function() return progress.round end,
        GetLP = function() return progress.lp end,
    })
    local eng = fakeEngine()
    local found = true
    eng.find = function(cls) if cls == "BCS_PlayerProgressSubsystem" and found then return pp end end
    eng.now = function() return clock end
    local d = lifecycle.new(eng)
    local resets, gameOvers = {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("gameOver", function(info) gameOvers[#gameOvers + 1] = info.lifePoints end)
    d:install()
    local hook = gameOverHook(eng)
    T.truthy(hook and hook.post, "GameOver hook missing")
    local store = makeStore(d)

    clock = 0; hook.post()
    eq(#gameOvers, 1); eq(#resets, 1); eq(store.get("x"), nil)
    store.set("x", 6)

    -- level unreadable while lives are still readable zero: same consumed boundary, no extra reset
    progress.level = nil
    clock = 20; hook.post()
    eq(#gameOvers, 1); eq(#resets, 1); eq(store.get("x"), 6)

    -- readable again at the same position: still the same consumed boundary
    progress.level = 2
    clock = 20.1; hook.post()
    eq(#gameOvers, 1); eq(#resets, 1); eq(store.get("x"), 6)

    -- progress subsystem completely unavailable: direct detector call also dedups the consumed boundary
    found = false
    clock = 20.2
    eq(d:triggerGameOver({ lifePoints = 0, level = 2, round = 1 }), false)
    eq(#gameOvers, 1); eq(#resets, 1); eq(store.get("x"), 6)

    -- a readable changed identity is still distinct and clears later writes
    found = true
    progress.level = 3
    clock = 20.3; hook.post()
    eq(#gameOvers, 2); eq(#resets, 2); eq(store.get("x"), nil)
    detach(d)

    -- missing state from the start keeps consumed-signal dedup: first accepts, duplicate keeps the write
    local missing = lifecycle.new(fakeEngine())
    local mResets, mOvers = {}, {}
    missing:on("runReset", function(ctx) mResets[#mResets + 1] = ctx.reason end)
    missing:on("gameOver", function(info) mOvers[#mOvers + 1] = info.lifePoints end)
    missing:install()
    local mStore = makeStore(missing)
    T.truthy(missing:triggerGameOver({ lifePoints = 0 }))
    eq(#mOvers, 1); eq(#mResets, 1); eq(mStore.get("x"), nil)
    mStore.set("x", 7)
    eq(missing:triggerGameOver({ lifePoints = 0 }), false)
    eq(#mOvers, 1); eq(#mResets, 1); eq(mStore.get("x"), 7)
    detach(missing)
end)

test("lifecycle: duplicate ending keeps one reset when progress state becomes unreadable after a readable boundary", function()
    local clock = 0
    local progress = { level = 2, round = 1, lp = 2 }
    local deferred = {}
    local pp = obj("BCS_PlayerProgressSubsystem", {
        GetCurrentGameLevel = function() return progress.level end,
        GetCurrentRoundIndex = function() return progress.round end,
        GetLP = function() return progress.lp end,
    })
    local eng = fakeEngine({ defer = deferred })
    local found = true
    eng.find = function(cls) if cls == "BCS_PlayerProgressSubsystem" and found then return pp end end
    eng.now = function() return clock end
    local d = lifecycle.new(eng)
    local resets, endings = {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("ending", function(id) endings[#endings + 1] = id end)
    d:install()
    local store = makeStore(d)
    local notifier = eng.notifiers[lifecycle.PATHS.abilityBase]
    T.truthy(notifier, "ending observer missing")

    clock = 0; T.truthy(d:triggerEnding("END_040", {}))
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), nil)
    store.set("x", 5)

    -- level unreadable after the readable ending: same consumed ending boundary
    progress.level = nil
    clock = 20
    eq(d:triggerEnding("END_040", {}), false)
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 5)

    -- readable again at the same position: still the same consumed ending boundary
    progress.level = 2
    clock = 20.1
    eq(d:triggerEnding("END_040", {}), false)
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 5)

    -- progress subsystem unavailable: the same ending id/epoch cannot invent a new reset
    found = false
    clock = 20.2
    eq(d:triggerEnding("END_040", {}), false)
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 5)

    -- ending-state object observed while the state is unreadable also dedups the consumed readable boundary
    notifier(obj("GA_MainGameState_Ending_C", { EndingID = "END_040" }, 61))
    eq(#deferred, 1)
    clock = 20.3; deferred[1]()
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 5)

    -- a readable changed position is distinct and clears the later write
    found = true
    progress.level = 3
    clock = 20.4; T.truthy(d:triggerEnding("END_040", {}))
    eq(#endings, 2); eq(#resets, 2); eq(store.get("x"), nil)
    detach(d)

    -- missing state from the start keeps consumed-signal dedup for ending delivery
    local missing = lifecycle.new(fakeEngine())
    local mResets, mEndings = {}, {}
    missing:on("runReset", function(ctx) mResets[#mResets + 1] = ctx.reason end)
    missing:on("ending", function(id) mEndings[#mEndings + 1] = id end)
    missing:install()
    local mStore = makeStore(missing)
    T.truthy(missing:triggerEnding("END_040", {}))
    eq(#mEndings, 1); eq(#mResets, 1); eq(mStore.get("x"), nil)
    mStore.set("x", 8)
    eq(missing:triggerEnding("END_040", {}), false)
    eq(#mEndings, 1); eq(#mResets, 1); eq(mStore.get("x"), 8)
    T.truthy(missing:triggerEnding("END_070", {}))
    eq(#mEndings, 2); eq(#mResets, 2); eq(mStore.get("x"), nil)
    detach(missing)
end)

test("lifecycle: partial unreadable progress fields keep consumed boundaries and failed GameOver dedup", function()
    -- Ending consumed at a readable position must dedup when round or lifePoints becomes unreadable,
    -- and fails safe when both are unreadable; a readable changed state still resets.
    for _, partial in ipairs({ { nilField = "round", restore = 1 },
                               { nilField = "lp", restore = 2 } }) do
        local progress = { level = 2, round = 1, lp = 2 }
        local eng = progressEngine(progress)
        local d = lifecycle.new(eng)
        local resets, endings = {}, {}
        d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
        d:on("ending", function(id) endings[#endings + 1] = id end)
        d:install()
        local store = makeStore(d)
        T.truthy(d:triggerEnding("END_040", {}))
        eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), nil)
        store.set("x", 5)
        progress[partial.nilField] = nil
        eq(d:triggerEnding("END_040", {}), false)
        eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 5)
        progress[partial.nilField] = partial.restore
        eq(d:triggerEnding("END_040", {}), false)
        eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 5)
        progress.round, progress.lp = nil, nil
        eq(d:triggerEnding("END_040", {}), false)
        eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 5)
        progress.round, progress.lp = 1, 2
        progress.level = 3
        T.truthy(d:triggerEnding("END_040", {}))
        eq(#endings, 2); eq(#resets, 2); eq(store.get("x"), nil)
        detach(d)
    end

    -- GameOver with an unreadable round after a consumed readable boundary still dedups; a failed
    -- unreadable-lives call must not poison observedEpoch for a later restored duplicate.
    local gprogress = { level = 2, round = 1, lp = 0 }
    local geng = progressEngine(gprogress)
    local gd = lifecycle.new(geng)
    local gresets, govers = {}, {}
    gd:on("runReset", function(ctx) gresets[#gresets + 1] = ctx.reason end)
    gd:on("gameOver", function(info) govers[#govers + 1] = info.lifePoints end)
    gd:install()
    local ghook = gameOverHook(geng)
    T.truthy(ghook and ghook.post, "GameOver hook missing")
    local gstore = makeStore(gd)
    ghook.post()
    eq(#govers, 1); eq(#gresets, 1); eq(gstore.get("x"), nil)
    gstore.set("x", 6)
    gprogress.round = nil
    ghook.post()
    eq(#govers, 1); eq(#gresets, 1); eq(gstore.get("x"), 6)
    gprogress.round = 1
    ghook.post()
    eq(#govers, 1); eq(#gresets, 1); eq(gstore.get("x"), 6)

    gprogress.lp = nil
    ghook.post()
    eq(#govers, 1); eq(#gresets, 1); eq(gstore.get("x"), 6)
    gprogress.lp = 0
    ghook.post()
    eq(#govers, 1); eq(#gresets, 1); eq(gstore.get("x"), 6)

    gprogress.round, gprogress.lp = nil, nil
    ghook.post()
    eq(#govers, 1); eq(#gresets, 1); eq(gstore.get("x"), 6)
    gprogress.lp = 0
    ghook.post()
    eq(#govers, 1); eq(#gresets, 1); eq(gstore.get("x"), 6)

    gprogress.round, gprogress.level = 1, 3
    ghook.post()
    eq(#govers, 2); eq(#gresets, 2); eq(gstore.get("x"), nil)
    detach(gd)

    -- NewGame accepted at a readable position stays one pending acceptance while a field is
    -- unreadable; readable changed state is still a distinct boundary.
    local nprogress = { level = 2, round = 1, lp = 2 }
    local neng = progressEngine(nprogress)
    local nd = lifecycle.new(neng)
    local nresets, nnew = {}, {}
    nd:on("runReset", function(ctx) nresets[#nresets + 1] = ctx.reason end)
    nd:on("newGame", function(info) nnew[#nnew + 1] = info.source end)
    nd:install()
    local nstore = makeStore(nd)
    T.truthy(nd:titleNewGame("title"))
    eq(#nnew, 1); eq(#nresets, 1); eq(nstore.get("x"), nil)
    nstore.set("x", 7)
    nprogress.round = nil
    eq(nd:titleNewGame("title"), false)
    eq(#nnew, 1); eq(#nresets, 1); eq(nstore.get("x"), 7)
    nprogress.round, nprogress.lp = 1, nil
    eq(nd:titleNewGame("title"), false)
    eq(#nnew, 1); eq(#nresets, 1); eq(nstore.get("x"), 7)
    nprogress.round, nprogress.lp = nil, nil
    eq(nd:titleNewGame("title"), false)
    eq(#nnew, 1); eq(#nresets, 1); eq(nstore.get("x"), 7)
    nprogress.round, nprogress.lp, nprogress.level = 1, 2, 3
    T.truthy(nd:titleNewGame("title"))
    eq(#nnew, 2); eq(#nresets, 2); eq(nstore.get("x"), nil)
    detach(nd)
end)

test("lifecycle: accepted endings clear a pending GameOver terminal for later distinct END_000 boundaries", function()
    -- GameOver X -> END_040 X -> END_000 X resets three times; duplicates still dedup.
    local progress = { level = 2, round = 1, lp = 0 }
    local eng = progressEngine(progress)
    local d = lifecycle.new(eng)
    local resets, endings, overs = {}, {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("ending", function(id) endings[#endings + 1] = id end)
    d:on("gameOver", function(info) overs[#overs + 1] = info.lifePoints end)
    d:install()
    local hook = gameOverHook(eng)
    T.truthy(hook and hook.post, "GameOver hook missing")
    local store = makeStore(d)

    store.set("x", 10)
    hook.post()
    eq(#overs, 1); eq(#resets, 1); eq(store.get("x"), nil)
    store.set("x", 11)
    T.truthy(d:triggerEnding("END_040", {}))
    eq(#endings, 1); eq(#resets, 2); eq(store.get("x"), nil)
    store.set("x", 12)
    eq(d:triggerEnding("END_040", {}), false)
    eq(#endings, 1); eq(#resets, 2); eq(store.get("x"), 12)
    store.set("x", 13)
    T.truthy(d:triggerEnding("END_000", {}))
    eq(#endings, 2); eq(#resets, 3); eq(store.get("x"), nil)
    store.set("x", 14)
    eq(d:triggerEnding("END_000", {}), false)
    eq(#endings, 2); eq(#resets, 3); eq(store.get("x"), 14)
    detach(d)

    -- GameOver X -> END_000 Y -> END_000 X (readable changed position then back) resets each time.
    progress = { level = 2, round = 1, lp = 0 }
    eng = progressEngine(progress)
    d = lifecycle.new(eng)
    resets, endings, overs = {}, {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("ending", function(id) endings[#endings + 1] = id end)
    d:on("gameOver", function(info) overs[#overs + 1] = info.lifePoints end)
    d:install()
    hook = gameOverHook(eng)
    T.truthy(hook and hook.post, "GameOver hook missing")
    store = makeStore(d)

    hook.post()
    eq(#overs, 1); eq(#resets, 1)
    store.set("x", 20)
    progress.level = 3
    T.truthy(d:triggerEnding("END_000", {}))
    eq(#endings, 1); eq(#resets, 2); eq(store.get("x"), nil)
    store.set("x", 21)
    progress.level = 2
    T.truthy(d:triggerEnding("END_000", {}))
    eq(#endings, 2); eq(#resets, 3); eq(store.get("x"), nil)
    store.set("x", 22)
    eq(d:triggerEnding("END_000", {}), false)
    eq(#endings, 2); eq(#resets, 3); eq(store.get("x"), 22)
    detach(d)

    -- Adjacent coalescing case stays intact: GameOver X -> END_000 X shares one reset; a later
    -- changed END_000 Y and restored END_000 X are distinct boundaries.
    progress = { level = 2, round = 1, lp = 0 }
    eng = progressEngine(progress)
    d = lifecycle.new(eng)
    resets, endings, overs = {}, {}, {}
    d:on("runReset", function(ctx) resets[#resets + 1] = ctx.reason end)
    d:on("ending", function(id) endings[#endings + 1] = id end)
    d:on("gameOver", function(info) overs[#overs + 1] = info.lifePoints end)
    d:install()
    hook = gameOverHook(eng)
    T.truthy(hook and hook.post, "GameOver hook missing")
    store = makeStore(d)

    hook.post()
    eq(#overs, 1); eq(#resets, 1)
    store.set("x", 30)
    T.truthy(d:triggerEnding("END_000", {}))
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 30)
    store.set("x", 31)
    eq(d:triggerEnding("END_000", {}), false)
    eq(#endings, 1); eq(#resets, 1); eq(store.get("x"), 31)
    progress.level = 3
    T.truthy(d:triggerEnding("END_000", {}))
    eq(#endings, 2); eq(#resets, 2); eq(store.get("x"), nil)
    progress.level = 2
    store.set("x", 32)
    T.truthy(d:triggerEnding("END_000", {}))
    eq(#endings, 3); eq(#resets, 3); eq(store.get("x"), nil)
    detach(d)
end)
