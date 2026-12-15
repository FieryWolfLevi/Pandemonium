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
