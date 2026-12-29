local modes = require("api.modes")
local modenv = require("core.modenv")
local ownership = require("core.ownership")
local fs = require("core.fs")
local faults = require("fault_fs")
local test, eq = T.test, T.eq

local function makeMod(id, storageRoot)
    local m = {
        id = id or "MD",
        name = "Mode Test",
        version = "1.0.0",
        dir = T.tmpdir(),
        enabled = true,
        handlers = { config = {}, title = {} },
        cleanups = {},
    }
    local _, Mod = modenv.create(m, {
        fs = fs,
        storageRoot = storageRoot or T.tmpdir(),
        getSetting = function() end,
        setSetting = function() return true end,
    })
    return m, Mod
end

test("modes: add defaults, list order, get and copy", function()
    local t = modes.forMod({ id = "MD", enabled = true }, {}, {})
    eq(t.stop(), true)
    eq(t.add({ id = "quick", name = "Quick Run" }), true)
    eq(t.add({ id = 2, name = "Level Three", rounds = 30, level = 3, startCoins = 150 }), true)
    eq(t.add({ id = "rules_a", name = "Rules Array", rules = { "Double", 7 } }), true)
    eq(t.add({ id = "rules_m", name = "Rules Map", rules = { Double = 2, WaterChaser = true } }), true)
    eq(t.add({ id = "sandbox", name = "Sandbox", save = "sandbox" }), true)

    local list = t.list()
    eq(#list, 5)
    eq(list[1].id, "quick"); eq(list[1].rounds, 99); eq(list[1].level, 1); eq(list[1].startCoins, nil)
    eq(list[2].id, "2"); eq(list[2].rounds, 30); eq(list[2].level, 3); eq(list[2].startCoins, 150)
    eq(list[3].rules[1], "Double"); eq(list[3].rules[2], 7)
    eq(list[4].rules.Double, 2); eq(list[4].rules.WaterChaser, true)
    eq(list[5].save, "sandbox")
    eq(list[1].custom, true)

    list[1].name = "changed"
    eq(t.list()[1].name, "Quick Run")
    eq(t.get(2).name, "Level Three")
    eq(t.get("nope"), nil)

    eq(t.moods[1], "Breezy"); eq(t.moods[5], "Challenging")
    eq(t.skipTips[1].rounds, 5); eq(t.skipTips[1].coins, 400)
    eq(t.skipTips[2].rounds, 10); eq(t.skipTips[2].coins, 800)
    eq(t.vanilla[1].id, "99"); eq(t.vanilla[1].rounds, 99)
end)

test("modes: validation", function()
    local t = modes.forMod({ id = "MD", enabled = true }, {}, {})
    T.truthy(t.add({ name = "No id" }) == nil)
    T.truthy(t.add({ id = "x" }) == nil)
    T.truthy(t.add({ id = "x", name = "  " }) == nil)
    T.truthy(t.add({ id = 1.5, name = "X" }) == nil)
    T.truthy(t.add({ id = "a/b", name = "X" }) == nil)
    T.truthy(t.add({ id = "x", name = "X", rounds = 0 }) == nil)
    T.truthy(t.add({ id = "x", name = "X", rounds = 10000 }) == nil)
    T.truthy(t.add({ id = "x", name = "X", rounds = 1.5 }) == nil)
    T.truthy(t.add({ id = "x", name = "X", level = 0 }) == nil)
    T.truthy(t.add({ id = "x", name = "X", level = 6 }) == nil)
    T.truthy(t.add({ id = "x", name = "X", level = 2.5 }) == nil)
    T.truthy(t.add({ id = "x", name = "X", startCoins = -1 }) == nil)
    T.truthy(t.add({ id = "x", name = "X", startCoins = 1.5 }) == nil)
    T.truthy(t.add({ id = "x", name = "X", rules = "Double" }) == nil)
    T.truthy(t.add({ id = "x", name = "X", rules = { true } }) == nil)
    T.truthy(t.add({ id = "x", name = "X", rules = { Double = "yes" } }) == nil)
    T.truthy(t.add({ id = "x", name = "X", save = "vanilla" }) == nil)
    T.truthy(t.add({ id = "x", name = "X", rules = { [1] = "ok", bad = {} } }) == nil)

    eq(t.add({ id = "dup", name = "A" }), true)
    local ok, err = t.add({ id = "dup", name = "B" })
    eq(ok, nil); T.contains(err, "already registered")
end)

test("modes: launch persists isolated progression across restart", function()
    local prevFind = _G.FindFirstOf
    local prevReg = _G.RegisterHook
    local prevUnreg = _G.UnregisterHook
    _G.FindFirstOf = nil
    local persistedHooks, nextPersistedHook = {}, 1
    _G.RegisterHook = function(path, fn)
        local id = nextPersistedHook; nextPersistedHook = nextPersistedHook + 1
        persistedHooks[id] = { path = path, fn = fn }
        return id
    end
    _G.UnregisterHook = function(id) persistedHooks[id] = nil; return true end
    local root = T.tmpdir()
    local _, Mod = makeMod("ModeMod", root)
    eq(Mod.modes.add({ id = "marathon", name = "Marathon", rounds = 30, level = 4, startCoins = 150, save = "sandbox" }), true)

    local ok2, err2 = Mod.modes.launch("nope")
    eq(ok2, nil); T.contains(err2, "unknown mode")
    T.truthy(Mod.modes.launch(1.5) == nil)

    local session, lerr = Mod.modes.launch("marathon")
    T.truthy(session, lerr)
    eq(session:isActive(), true)
    eq(session.isolated, true)
    eq(Mod.modes.active(), session)
    eq(session:state().coins, 150)
    eq(session:state().level, 4)
    eq(session:state().round, 0)

    -- Duplicate launch without replace fails soft
    local dup, derr = Mod.modes.launch("marathon")
    eq(dup, nil); T.contains(derr, "already active")

    session:setState({ round = 7, coins = 320 })
    eq(session:save(), true)
    eq(session:stop(), true)
    eq(session:isActive(), false)
    eq(Mod.modes.active(), nil)

    -- Simulated restart: new modenv with same storageRoot resumes isolated progress
    local _, Mod2 = makeMod("ModeMod", root)
    eq(Mod2.modes.add({ id = "marathon", name = "Marathon", rounds = 30, level = 4, startCoins = 150, save = "sandbox" }), true)
    local session2 = Mod2.modes.start("marathon")
    T.truthy(session2)
    eq(session2:state().round, 7)
    eq(session2:state().coins, 320)
    session2:stop()
    eq(next(persistedHooks), nil)
    _G.FindFirstOf = prevFind
    _G.RegisterHook = prevReg
    _G.UnregisterHook = prevUnreg
end)

test("modes: launch installs save-write guard, snapshots vanilla, and restores on automatic cleanup", function()
    local prevFind = _G.FindFirstOf
    local prevReg = _G.RegisterHook
    local prevUnreg = _G.UnregisterHook

    local coins, level, round, bgm = 999, 2, 5, 4
    local fakePP = {
        IsValid = function() return true end,
        GetCoin = function() return coins end,
        SetCoin = function(_, v) coins = v end,
        GetCurrentGameLevel = function() return level end,
        SetCurrentGameLevel = function(_, v) level = v end,
        GetChallengeBGMGameLevel = function() return bgm end,
        SetChallengeBGMGameLevel = function(_, v) bgm = v end,
        GetCurrentRoundIndex = function() return round end,
        SetCurrentRoundIndex = function(_, v) round = v end,
    }
    local hooks = {}
    local nextHookId = 1
    _G.FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return fakePP end end
    _G.RegisterHook = function(path, fn)
        local id = nextHookId; nextHookId = nextHookId + 1
        hooks[id] = { path = path, fn = fn }
        return id
    end
    _G.UnregisterHook = function(id) hooks[id] = nil; return true end

    local m, Mod = makeMod("LiveModeMod")
    Mod.modes.add({ id = "custom1", name = "Custom 1", rounds = 15, level = 3, startCoins = 50, save = "sandbox" })
    local session, err = Mod.modes.launch("custom1")
    T.truthy(session, err)

    -- Live subsystem now reflects mode state, not vanilla
    eq(coins, 50)
    eq(level, 3)
    eq(bgm, 3)
    eq(round, 0)

    -- Verify AsyncSaveData guard hook skips vanilla save writes
    local asyncHook
    for _, h in pairs(hooks) do
        if h.path == "/Script/Bacchus.BCS_PlayerProgressSubsystem:AsyncSaveData" then asyncHook = h.fn end
    end
    T.truthy(asyncHook, "AsyncSaveData guard hook installed")
    local skipped, ret = false, nil
    asyncHook(fakePP, {
        skip = function() skipped = true end,
        setReturn = function(_, v) ret = v end,
    })
    eq(skipped, true)
    eq(ret, true)

    -- automatic cleanup restores vanilla state and removes hooks
    m.enabled = false
    ownership.drain(m.cleanups)
    eq(session:isActive(), false)
    eq(coins, 999)
    eq(level, 2)
    eq(bgm, 4)
    eq(round, 5)
    eq(next(hooks), nil)

    _G.FindFirstOf = prevFind
    _G.RegisterHook = prevReg
    _G.UnregisterHook = prevUnreg
end)

-- H61 fixtures: real modenv/Mod facades, real disposable storage and a shared
-- disposable progress subsystem with distinct vanilla (V) and mode markers.
local function h61PP(initial)
    initial = initial or {}
    local st = {
        coins = initial.coins or 999,
        level = initial.level or 2,
        round = initial.round or 5,
        bgm = initial.bgm or 4,
        valid = true,
        prepared = 0,
        started = 0,
        calls = {},
    }
    local pp = {}
    local function record(name, value)
        st.calls[name] = (st.calls[name] or 0) + 1
    end
    function pp:GetFName() return "BCS_PlayerProgressSubsystem_0" end
    function pp:IsValid() return st.valid end
    function pp:GetCoin() record("GetCoin") return st.coins end
    function pp:SetCoin(v) record("SetCoin", v); st.coins = v end
    function pp:GetCurrentGameLevel() record("GetCurrentGameLevel") return st.level end
    function pp:SetCurrentGameLevel(v) record("SetCurrentGameLevel", v); st.level = v end
    function pp:GetChallengeBGMGameLevel() record("GetChallengeBGMGameLevel") return st.bgm end
    function pp:SetChallengeBGMGameLevel(v) record("SetChallengeBGMGameLevel", v); st.bgm = v end
    function pp:GetCurrentRoundIndex() record("GetCurrentRoundIndex") return st.round end
    function pp:SetCurrentRoundIndex(v) record("SetCurrentRoundIndex", v); st.round = v end
    function pp:PrepareChallengeNewGameFromTitle() record("PrepareChallengeNewGameFromTitle"); st.prepared = st.prepared + 1 end
    function pp:StartChallengeFromTitle() record("StartChallengeFromTitle"); st.started = st.started + 1 end
    return pp, st
end

local function h61Hooks(fn, initialPP)
    local prev = {
        find = rawget(_G, "FindFirstOf"),
        reg = rawget(_G, "RegisterHook"),
        unreg = rawget(_G, "UnregisterHook"),
    }
    local env = {
        ppHolder = { value = initialPP },
        hooks = {},
        nextId = 1,
        registerCalls = {},
        unregisterCalls = {},
        facades = {},
    }
    _G.FindFirstOf = function(cls)
        if cls == "BCS_PlayerProgressSubsystem" then return env.ppHolder.value end
    end
    _G.RegisterHook = function(path, fn, post)
        if env.onRegister then
            local handled, a, b, c = env.onRegister(env, path, fn, post)
            if handled then return a, b, c end
        end
        local id = env.nextId
        env.nextId = env.nextId + 1
        env.hooks[id] = { path = path, fn = fn, post = post }
        env.registerCalls[#env.registerCalls + 1] = { path = path, id = id }
        return id
    end
    _G.UnregisterHook = function(id)
        env.unregisterCalls[#env.unregisterCalls + 1] = id
        if env.onUnregister then
            local handled, a, b, c = env.onUnregister(env, id)
            if handled then return a, b, c end
        end
        if env.hooks[id] then env.hooks[id] = nil; return true end
        return false
    end
    env.make = function(key, modId, root)
        local actualRoot = root or T.tmpdir()
        local m, Mod = makeMod(modId or ("H61" .. key), actualRoot)
        local entry = { m = m, Mod = Mod, facade = Mod.modes, root = actualRoot }
        env.facades[#env.facades + 1] = entry
        return entry
    end
    local root = T.tmpdir()
    env.root = root
    local ok, err = pcall(fn, env, root)
    -- Best-effort cleanup; tests that intentionally leave pending state finish
    -- their retry before returning.
    for i = #env.facades, 1, -1 do
        local f = env.facades[i]
        local active = f.facade.active()
        if active then pcall(active.stop, active) end
        if type(f.m.cleanups) == "table" then pcall(ownership.drain, f.m.cleanups) end
    end
    _G.FindFirstOf = prev.find
    _G.RegisterHook = prev.reg
    _G.UnregisterHook = prev.unreg
    if not ok then error(err, 0) end
end

local function h61HookCount(env)
    local n = 0
    for _ in pairs(env.hooks) do n = n + 1 end
    return n
end

local function h61GuardPath(env, suffix)
    for _, h in pairs(env.hooks) do
        if h.path and h.path:sub(-#suffix) == suffix then return h end
    end
end

local function h61ReadModeFile(root, modId, modeId)
    local json = require("core.json")
    local text = T.read(root .. modId .. "/mode_" .. modeId .. ".json")
    if not text then return nil end
    local decoded = json.decode(text)
    return decoded and decoded.data or nil
end

test("modes ownership: cross-mod launch/replace rejection mutates nothing", function()
    local pp, st = h61PP({ coins = 100, level = 2, round = 5, bgm = 4 })
    h61Hooks(function(env, root)
        local A = env.make("A", "H61A", T.tmpdir())
        local B = env.make("B", "H61B", T.tmpdir())
        local ruleA, ruleB = {}, {}
        eq(A.facade.add({ id = "shared", name = "Shared A", rounds = 30, level = 3, startCoins = 50, rules = { Double = 2 } }), true)
        eq(B.facade.add({ id = "shared", name = "Shared B", rounds = 20, level = 5, startCoins = 70, rules = { Double = 4 } }), true)
        A.Mod.game.rules.set = function(k, v) ruleA[#ruleA + 1] = { k = k, v = v }; return true end
        B.Mod.game.rules.set = function(k, v) ruleB[#ruleB + 1] = { k = k, v = v }; return true end
        local sa, errA = A.facade.launch("shared")
        T.truthy(sa, errA)
        eq(sa:setState({ round = 9, coins = 210 }), true)
        eq(sa:save(), true)
        local fileA = A.root .. "H61A/mode_shared.json"
        local bytesA = T.read(fileA)
        T.truthy(bytesA, "mode store persisted")
        local hookCount, regCount, liveCoins, liveLevel, liveRound, liveBgm = h61HookCount(env), #env.registerCalls, st.coins, st.level, st.round, st.bgm
        local callsBefore = {}
        for k, v in pairs(st.calls) do callsBefore[k] = v end

        local sb, errB = B.facade.launch("shared", { replace = true, reset = true, transition = true })
        eq(sb, nil)
        T.contains(tostring(errB), "already active")
        eq(h61HookCount(env), hookCount)
        eq(#env.registerCalls, regCount)
        eq(#env.unregisterCalls, 0)
        eq(st.coins, liveCoins); eq(st.level, liveLevel); eq(st.round, liveRound); eq(st.bgm, liveBgm)
        eq(st.prepared, 0); eq(st.started, 0)
        eq(#ruleB, 0, "B rejection must not change B rules")
        eq(#ruleA, 1, "A launch applied its rule once")
        for k, v in pairs(callsBefore) do eq(st.calls[k], v, "B rejection must not call " .. k) end
        eq(T.read(fileA), bytesA)
        T.falsy(fs.exists(B.root .. "H61B/mode_shared.json"), "B must not open/reset its store")
        eq(sa:isActive(), true)
        eq(A.facade.active(), sa)
        eq(B.facade.active(), nil)
        eq(sa:state().round, 9); eq(sa:state().coins, 210)

        -- Another mod's stop is a no-op true and preserves A's session.
        eq(B.facade.stop(), true)
        eq(sa:isActive(), true)
        eq(A.facade.active(), sa)
        eq(st.coins, liveCoins)

        -- Without replace is rejected too; A's stop restores vanilla, then B
        -- may launch the same mode id against its own isolated store.
        local sb2, errB2 = B.facade.launch("shared")
        eq(sb2, nil); T.contains(tostring(errB2), "already active")
        eq(sa:stop(), true)
        eq(st.coins, 100); eq(st.level, 2); eq(st.round, 5); eq(st.bgm, 4)
        eq(h61HookCount(env), 0)
        eq(sa:isActive(), false)
        local sb3, errB3 = B.facade.launch("shared")
        T.truthy(sb3, errB3)
        eq(st.coins, 70); eq(st.level, 5); eq(st.round, 0); eq(st.bgm, 5)
        eq(sb3:setState({ round = 2, coins = 80 }), true)
        eq(sb3:save(), true)
        eq(T.read(fileA), bytesA, "B's store is isolated from A's")
        eq(sb3:stop(), true)
        eq(st.coins, 100); eq(st.level, 2); eq(st.round, 5); eq(st.bgm, 4)
        T.truthy(h61ReadModeFile(B.root, "H61B", "shared"))
        eq(h61ReadModeFile(B.root, "H61B", "shared").round, 2)
        eq(h61ReadModeFile(A.root, "H61A", "shared").round, 9)
    end, pp)
end)

test("modes ownership: failed replace retains old session and retry restores once", function()
    local pp, st = h61PP({ coins = 100, level = 2, round = 5, bgm = 4 })
    h61Hooks(function(env)
        local A = env.make("A", "H61R", T.tmpdir())
        eq(A.facade.add({ id = "one", name = "One", rounds = 30, level = 3, startCoins = 50 }), true)
        eq(A.facade.add({ id = "two", name = "Two", rounds = 20, level = 5, startCoins = 70 }), true)
        local old, oerr = A.facade.launch("one")
        T.truthy(old, oerr)
        eq(old:setState({ round = 4, coins = 90 }), true)
        eq(old:save(), true)

        local origSetRound = pp.SetCurrentRoundIndex
        local failRound = true
        pp.SetCurrentRoundIndex = function(self, v)
            if failRound and v == 5 then error("injected round restore failure") end
            return origSetRound(self, v)
        end
        local beforeLevel, beforeBgm, beforeCoins = st.calls.SetCurrentGameLevel, st.calls.SetChallengeBGMGameLevel, st.calls.SetCoin
        local s2, rerr = A.facade.launch("two", { replace = true })
        eq(s2, nil); T.contains(tostring(rerr), "restore")
        T.contains(tostring(rerr), "injected round restore failure")
        eq(old:isActive(), true)
        eq(A.facade.active(), old)
        eq(st.level, 2); eq(st.bgm, 4); eq(st.coins, 100) -- other fields restored independently
        eq(st.round, 4, "failed field still live mode value")
        eq(h61HookCount(env), 3, "guards stay until restore succeeds")
        eq(st.calls.SetCurrentGameLevel, beforeLevel + 1)
        eq(st.calls.SetChallengeBGMGameLevel, beforeBgm + 1)
        eq(st.calls.SetCoin, beforeCoins + 1)
        -- Same-ID relaunch without replace is rejected while old stop pending.
        local pending, perr = A.facade.launch("one")
        eq(pending, nil); T.contains(tostring(perr), "already active")

        failRound = false
        local beforeLevel2, beforeBgm2, beforeCoins2 = st.calls.SetCurrentGameLevel, st.calls.SetChallengeBGMGameLevel, st.calls.SetCoin
        local newSession, nerr = A.facade.launch("two", { replace = true })
        T.truthy(newSession, nerr)
        -- Retrying old stop restored only the failed round; already restored
        -- fields were not set again before the new launch's own setters.
        eq(st.calls.SetCurrentGameLevel, beforeLevel2 + 1) -- only new launch mode level
        eq(st.calls.SetChallengeBGMGameLevel, beforeBgm2 + 1)
        eq(st.calls.SetCoin, beforeCoins2 + 1)
        eq(old:isActive(), false)
        eq(newSession:isActive(), true)
        eq(A.facade.active(), newSession)
        eq(st.coins, 70); eq(st.level, 5); eq(st.round, 0); eq(st.bgm, 5)
        eq(h61HookCount(env), 3)
        eq(newSession:stop(), true)
        eq(st.coins, 100); eq(st.level, 2); eq(st.round, 5); eq(st.bgm, 4)
        eq(h61HookCount(env), 0)
    end, pp)
end)

test("modes ownership: object identity, fresh discovery and unavailable subsystem", function()
    local ppA, stA = h61PP({ coins = 100, level = 2, round = 5, bgm = 4 })
    local ppB, stB = h61PP({ coins = 400, level = 4, round = 8, bgm = 1 })
    h61Hooks(function(env)
        local A = env.make("A", "H61I", T.tmpdir())
        eq(A.facade.add({ id = "id", name = "Id", rounds = 30, level = 3, startCoins = 50 }), true)
        local s, err = A.facade.launch("id")
        T.truthy(s, err)
        local bytesMode = nil
        eq(s:setState({ round = 6, coins = 88 }), true)
        eq(s:save(), true)
        local path = env.root and nil
        env.ppHolder.value = ppB
        local ok, serr = s:stop()
        eq(ok, false); T.contains(tostring(serr), "subsystem")
        eq(stA.coins, 88); eq(stA.level, 3); eq(stA.round, 6); eq(stA.bgm, 3)
        eq(stB.coins, 400); eq(stB.level, 4); eq(stB.round, 8); eq(stB.bgm, 1)
        eq(h61HookCount(env), 3)
        eq(s:isActive(), true); eq(A.facade.active(), s)
        -- Replacement via replace still fails old stop and retains pending.
        local s2, rerr = A.facade.launch("id", { replace = true })
        eq(s2, nil); T.contains(tostring(rerr), "subsystem")
        eq(s:isActive(), true); eq(A.facade.active(), s)
        eq(stB.coins, 400); eq(stB.level, 4); eq(stB.round, 8); eq(stB.bgm, 1)
        -- Invalid object is unavailable; still pending and no snapshot applied.
        stA.valid = false
        env.ppHolder.value = ppA
        eq(s:stop(), false)
        eq(stA.coins, 88); eq(stA.level, 3)
        eq(s:isActive(), true); eq(h61HookCount(env), 3)
        stA.valid = true
        eq(s:stop(), true)
        eq(stA.coins, 100); eq(stA.level, 2); eq(stA.round, 5); eq(stA.bgm, 4)
        eq(h61HookCount(env), 0)
        eq(A.facade.active(), nil)

        -- Fresh launch discovers the new subsystem and captures its baseline.
        env.ppHolder.value = ppB
        local fresh, ferr = A.facade.launch("id")
        T.truthy(fresh, ferr)
        eq(stB.coins, 88); eq(stB.level, 3); eq(stB.round, 6); eq(stB.bgm, 3)
        eq(fresh:stop(), true)
        eq(stB.coins, 400); eq(stB.level, 4); eq(stB.round, 8); eq(stB.bgm, 1)
        eq(stA.coins, 100); eq(stA.level, 2) -- old ppA untouched
        eq(h61HookCount(env), 0)
    end, ppA)
end)

test("modes ownership: no-subsystem slot is process-wide and isolated", function()
    h61Hooks(function(env)
        local A = env.make("A", "H61N", T.tmpdir())
        local B = env.make("B", "H61N2", T.tmpdir())
        eq(A.facade.add({ id = "nomod", name = "No Game", rounds = 10, level = 2, startCoins = 5 }), true)
        eq(B.facade.add({ id = "nomod", name = "No Game B", rounds = 10, level = 3, startCoins = 9 }), true)
        local sa, err = A.facade.launch("nomod")
        T.truthy(sa, err)
        local sb, berr = B.facade.launch("nomod", { replace = true })
        eq(sb, nil); T.contains(tostring(berr), "already active")
        eq(A.facade.active(), sa)
        eq(sa:setState({ round = 3, coins = 12 }), true)
        eq(h61HookCount(env), 3)
        eq(sa:stop(), true)
        eq(h61HookCount(env), 0)
        eq(sa:isActive(), false)
        local sb2, berr2 = B.facade.launch("nomod")
        T.truthy(sb2, berr2)
        eq(B.facade.active(), sb2)
        eq(sb2:stop(), true)
        eq(h61HookCount(env), 0)
    end, nil)
end)

test("modes apply: setter and read-back faults roll back applied fields and guards", function()
    local fields = {
        { setter = "SetCurrentGameLevel", getter = "GetCurrentGameLevel", modeValue = 3, baseline = 2, st = "level" },
        { setter = "SetChallengeBGMGameLevel", getter = "GetChallengeBGMGameLevel", modeValue = 3, baseline = 4, st = "bgm" },
        { setter = "SetCurrentRoundIndex", getter = "GetCurrentRoundIndex", modeValue = 0, baseline = 5, st = "round" },
        { setter = "SetCoin", getter = "GetCoin", modeValue = 50, baseline = 999, st = "coins" },
    }
    for _, f in ipairs(fields) do
        for _, kind in ipairs({ "throw", "false", "nil+detail" }) do
            local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
            local orig = pp[f.setter]
            pp[f.setter] = function(self, v)
                if v == f.modeValue then
                    if kind == "throw" then error("injected " .. f.setter .. " throw") end
                    if kind == "false" then return false, "injected " .. f.setter .. " false" end
                    return nil, "injected " .. f.setter .. " detail"
                end
                return orig(self, v)
            end
            h61Hooks(function(env)
                local A = env.make("A", "H61F", T.tmpdir())
                eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
                local s, err = A.facade.launch("m")
                eq(s, nil, f.setter .. " " .. kind .. " must fail launch")
                T.contains(tostring(err), "injected " .. f.setter)
                eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
                eq(h61HookCount(env), 0)
                eq(#env.registerCalls, 3); eq(#env.unregisterCalls, 3)
                eq(A.facade.active(), nil)
                T.falsy(fs.exists(A.root .. "H61F/mode_m.json"))
            end, pp)
        end
        -- Getter read-back mismatch after a successful setter also rolls back.
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        local origGet = pp[f.getter]
        pp[f.getter] = function(self)
            local v = origGet(self)
            if v == f.modeValue then return v + 100 end
            return v
        end
        h61Hooks(function(env)
            local A = env.make("A", "H61G", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil)
            T.contains(tostring(err), "read-back mismatch")
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0)
            eq(#env.registerCalls, 3); eq(#env.unregisterCalls, 3)
            eq(A.facade.active(), nil)
            T.falsy(fs.exists(A.root .. "H61G/mode_m.json"))
        end, pp)
    end
end)

test("modes apply: baseline getter, missing method, transition and rule faults change nothing", function()
    local getters = {
        { "GetCoin", "coins", 999 },
        { "GetCurrentGameLevel", "level", 2 },
        { "GetCurrentRoundIndex", "round", 5 },
        { "GetChallengeBGMGameLevel", "bgm", 4 },
    }
    for _, g in ipairs(getters) do
        for _, mode in ipairs({ "throw", "false", "nil", "string" }) do
            local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
            pp[g[1]] = function()
                if mode == "throw" then error("injected baseline " .. g[1]) end
                if mode == "false" then return false end
                if mode == "nil" then return nil end
                return "bad"
            end
            h61Hooks(function(env)
                local A = env.make("A", "H61B", T.tmpdir())
                eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
                local s, err = A.facade.launch("m")
                eq(s, nil); T.contains(tostring(err), "baseline")
                eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
                eq(st.calls.SetCurrentGameLevel or 0, 0); eq(st.calls.SetChallengeBGMGameLevel or 0, 0)
                eq(st.calls.SetCurrentRoundIndex or 0, 0); eq(st.calls.SetCoin or 0, 0)
                eq(h61HookCount(env), 0)
                eq(#env.registerCalls, 0); eq(#env.unregisterCalls, 0)
                eq(A.facade.active(), nil)
                T.falsy(fs.exists(A.root .. "H61B/mode_m.json"))
            end, pp)
        end
    end
    -- Missing required method rejects before any live/store/guard mutation.
    do
        local pp, st = h61PP({})
        pp.GetChallengeBGMGameLevel = nil
        h61Hooks(function(env)
            local A = env.make("A", "H61M", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil); T.contains(tostring(err), "missing required method GetChallengeBGMGameLevel")
            eq(st.calls.SetCurrentGameLevel or 0, 0)
            eq(h61HookCount(env), 0)
            T.falsy(fs.exists(A.root .. "H61M/mode_m.json"))
        end, pp)
    end
    -- Transition failure rolls back applied progress fields.
    for _, which in ipairs({ "Prepare", "Start" }) do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        if which == "Prepare" then
            pp.PrepareChallengeNewGameFromTitle = function() error("injected prepare failure") end
        else
            pp.StartChallengeFromTitle = function() return false, "injected start failure" end
        end
        h61Hooks(function(env)
            local A = env.make("A", "H61T", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m", { transition = true })
            eq(s, nil); T.contains(tostring(err), "injected")
            if which == "Prepare" then eq(st.started, 0, "Start must not run after Prepare failure") end
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0)
            eq(A.facade.active(), nil)
            T.falsy(fs.exists(A.root .. "H61T/mode_m.json"))
        end, pp)
    end
    -- Map rule failure rolls back applied progress fields.
    do
        local pp, st = h61PP({})
        h61Hooks(function(env)
            local A = env.make("A", "H61RU", T.tmpdir())
            A.Mod.game.rules.set = function() error("injected rule failure") end
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50, rules = { Double = 2 } }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil); T.contains(tostring(err), "injected rule failure")
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0)
            eq(A.facade.active(), nil)
            T.falsy(fs.exists(A.root .. "H61RU/mode_m.json"))
        end, pp)
    end
end)

test("modes saved state: validation rejects before mutation, reset bypasses and storage failures retry", function()
    local root = T.tmpdir()
    local function stage(modId, content)
        local json = require("core.json")
        local dir = root .. modId
        os.execute("mkdir -p '" .. dir .. "'")
        T.write(dir .. "/mode_m.json", json.encode({
            schemaVersion = 1, namespace = modId, name = "mode_m", data = content,
        }))
    end
    local invalid = {
        { level = 0 }, { level = 1.5 }, { level = 99 }, { level = "3" }, { level = false },
        { round = -1 }, { round = 31 }, { round = 1.5 }, { round = "2" },
        { coins = -1 }, { coins = 1.5 }, { coins = "5" }, { coins = false },
        { completed = "yes" }, { completed = 1 },
        { modeId = "other" }, { modeId = 7 },
    }
    for i, bad in ipairs(invalid) do
        local content = { modeId = "m", rounds = 30, level = 3, round = 0, coins = 50, completed = false }
        for k, v in pairs(bad) do content[k] = v end
        local modId = "H61Val" .. i
        stage(modId, content)
        local before = T.read(root .. modId .. "/mode_m.json")
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", modId, root)
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil, "invalid saved state must reject: " .. tostring(bad[1] or bad))
            T.contains(tostring(err), "saved")
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(st.calls.SetCurrentGameLevel or 0, 0); eq(st.calls.SetCoin or 0, 0)
            eq(h61HookCount(env), 0); eq(#env.registerCalls, 0)
            eq(T.read(root .. modId .. "/mode_m.json"), before, "corrupt saved bytes preserved")
            eq(A.facade.active(), nil)
            -- reset=true bypasses corrupt saved values and applies defaults/reset state.
            local reset, rerr = A.facade.launch("m", { reset = true })
            T.truthy(reset, rerr)
            eq(st.level, 3); eq(st.bgm, 3); eq(st.round, 0); eq(st.coins, 50)
            eq(reset:state().completed, false)
            eq(reset:stop(), true)
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0)
            local saved = h61ReadModeFile(root, modId, "m")
            T.truthy(saved, "reset persisted stored state")
            eq(saved.level, 3); eq(saved.round, 0); eq(saved.coins, 50); eq(saved.completed, false)
        end, pp)
    end

    -- Valid saved state resumes exactly, persists and survives restart.
    local rootValid = T.tmpdir()
    do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61Resume", rootValid)
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ level = 5, round = 7, coins = 320, completed = true }), true)
            eq(s:save(), true)
            eq(s:stop(), true)
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
        end, pp)
        local pp2, st2 = h61PP({ coins = 111, level = 1, round = 9, bgm = 1 })
        h61Hooks(function(env)
            local A = env.make("A", "H61Resume", rootValid)
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            local state = s:state()
            eq(state.modeId, "m"); eq(state.rounds, 30); eq(state.level, 5)
            eq(state.round, 7); eq(state.coins, 320); eq(state.completed, true)
            eq(st2.level, 5); eq(st2.bgm, 5); eq(st2.round, 7); eq(st2.coins, 320)
            eq(s:stop(), true)
            eq(st2.level, 1); eq(st2.bgm, 1); eq(st2.round, 9); eq(st2.coins, 111)
        end, pp2)
    end

    -- Storage open/reset failures keep live untouched and retry after fixing.
    do
        local rootFail = T.tmpdir()
        local modId = "H61Open"
        local file = rootFail .. modId .. "/mode_m.json"
        local existing = '{"schemaVersion":1,"namespace":"H61Open","name":"mode_m","data":{"modeId":"m","level":4,"round":3,"coins":25,"completed":false}}'
        os.execute("mkdir -p '" .. rootFail .. modId .. "'")
        T.write(file, existing)
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", modId, rootFail)
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local before = T.read(file)
            T.write(file, "{not valid json")
            local s, err = A.facade.launch("m")
            eq(s, nil); T.contains(tostring(err), "cannot open isolated mode storage")
            eq(T.read(file), "{not valid json")
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0); eq(A.facade.active(), nil)
            T.write(file, before)
            local s2, err2 = A.facade.launch("m")
            T.truthy(s2, err2)
            eq(s2:state().level, 4); eq(s2:state().round, 3); eq(s2:state().coins, 25)
            eq(s2:stop(), true)

            -- Reset write failure leaves live unchanged, guards absent, and retry persists reset.
            local beforeReset = T.read(file)
            faults.with({
                open = faults.open(file .. ".tmp", "wb", "write-error", { message = "injected reset write failure" }),
                rename = faults.rename(file .. ".tmp", file, "error", { message = "injected reset rename failure" }),
            }, function()
                local s3, err3 = A.facade.launch("m", { reset = true })
                eq(s3, nil); T.contains(tostring(err3), "reset")
                eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
                eq(h61HookCount(env), 0); eq(A.facade.active(), nil)
                eq(T.read(file), beforeReset, "failed reset preserves previous bytes")
            end)
            local s4, err4 = A.facade.launch("m", { reset = true })
            T.truthy(s4, err4)
            eq(st.level, 3); eq(st.bgm, 3); eq(st.round, 0); eq(st.coins, 50)
            eq(s4:stop(), true)
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0)
            local saved = h61ReadModeFile(rootFail, modId, "m")
            eq(saved.level, 3); eq(saved.round, 0); eq(saved.coins, 50)
        end, pp)
    end
end)

test("modes guards: missing shapes, raw failures, duplicates and foreign hooks stay safe", function()
    -- Neither shape: fail closed before live/store mutation.
    do
        local pp, st = h61PP({})
        h61Hooks(function(env)
            local A = env.make("A", "H61GS", T.tmpdir())
            A.Mod.hook = nil
            _G.RegisterHook = nil; _G.UnregisterHook = nil
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil); T.contains(tostring(err), "cannot install save isolation guard")
            eq(st.calls.SetCurrentGameLevel or 0, 0); eq(st.calls.SetCoin or 0, 0)
            eq(A.facade.active(), nil)
            T.falsy(fs.exists(A.root .. "H61GS/mode_m.json"))
        end, pp)
    end
    -- Missing UnregisterHook: raw registration is not attempted and launch fails.
    do
        local pp, st = h61PP({})
        h61Hooks(function(env)
            local A = env.make("A", "H61GU", T.tmpdir())
            A.Mod.hook = nil
            _G.UnregisterHook = nil
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil); T.contains(tostring(err), "UnregisterHook")
            eq(#env.registerCalls, 0)
            eq(st.calls.SetCurrentGameLevel or 0, 0)
            eq(A.facade.active(), nil)
            T.falsy(fs.exists(A.root .. "H61GU/mode_m.json"))
        end, pp)
    end
    local paths = {
        { suffix = "AsyncSaveData", installed = 0, ret = true },
        { suffix = "DeleteSaveData", installed = 1, ret = false },
        { suffix = "SaveGameToSlot", installed = 2, ret = true },
    }
    for _, p in ipairs(paths) do
        for _, kind in ipairs({ "nil", "false", "zero", "throw" }) do
            local pp, st = h61PP({})
            h61Hooks(function(env)
                local A = env.make("A", "H61GF", T.tmpdir())
                env.hooks[100] = { path = "/Script/Foreign:Hook", fn = function() end }
                env.nextId = 1
                env.onRegister = function(e, path, fn, post)
                    if path:sub(-#p.suffix) ~= p.suffix then return false end
                    if kind == "nil" then return true, nil end
                    if kind == "false" then return true, false end
                    if kind == "zero" then return true, 0 end
                    error("injected guard install throw")
                end
                eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
                local s, err = A.facade.launch("m")
                eq(s, nil, p.suffix .. " " .. kind)
                T.contains(tostring(err), "cannot install save isolation guard")
                eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
                eq(st.calls.SetCurrentGameLevel or 0, 0); eq(st.calls.SetCoin or 0, 0)
                eq(A.facade.active(), nil)
                T.falsy(fs.exists(A.root .. "H61GF/mode_m.json"))
                -- Foreign hook is untouched; own partial guards are cleaned.
                T.truthy(env.hooks[100], "foreign hook preserved on failure")
                for id, h in pairs(env.hooks) do
                    if id ~= 100 then eq(false, true, "own partial guard left installed: " .. tostring(h.path)) end
                end
                eq(#env.unregisterCalls, p.installed)
                env.onRegister = nil
                env.onUnregister = nil
                local ok, okErr = A.facade.launch("m")
                T.truthy(ok, okErr)
                eq(h61HookCount(env), 4, "three guards plus foreign hook")
                eq(ok:stop(), true)
                eq(h61HookCount(env), 1, "only foreign hook remains")
                T.truthy(env.hooks[100])
            end, pp)
        end
    end
    -- Duplicate own ID on the second path is rejected and the shared ID removed once.
    do
        local pp, st = h61PP({})
        h61Hooks(function(env)
            local A = env.make("A", "H61GD", T.tmpdir())
            env.hooks[100] = { path = "/Script/Foreign:Hook", fn = function() end }
            env.onRegister = function(e, path, fn, post)
                if path:sub(-#"DeleteSaveData") == "DeleteSaveData" then return true, 1 end
                return false
            end
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil); T.contains(tostring(err), "duplicate hook id")
            eq(h61HookCount(env), 1, "only foreign hook remains")
            T.truthy(env.hooks[100])
            eq(#env.unregisterCalls, 1)
            eq(env.unregisterCalls[1], 1)
            eq(st.calls.SetCurrentGameLevel or 0, 0)
            eq(A.facade.active(), nil)
        end, pp)
    end
    -- Partial cleanup failure is reported and does not apply live state.
    do
        local pp, st = h61PP({})
        h61Hooks(function(env)
            local A = env.make("A", "H61GP", T.tmpdir())
            env.onRegister = function(e, path)
                if path:sub(-#"DeleteSaveData") == "DeleteSaveData" then return true, nil end
                return false
            end
            env.onUnregister = function(e, id)
                return true, false, "injected unhook failure"
            end
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil)
            T.contains(tostring(err), "cleanup failed")
            T.contains(tostring(err), "injected unhook failure")
            eq(st.calls.SetCurrentGameLevel or 0, 0)
            eq(A.facade.active(), nil)
            T.falsy(fs.exists(A.root .. "H61GP/mode_m.json"))
            eq(h61HookCount(env), 1)
        end, pp)
    end
end)

test("modes guards: Mod.hook handle shape, block return values and removal", function()
    local function setupModHook(env, A, opts)
        opts = opts or {}
        local added = {}
        local specs = {}
        local handles = {}
        A.Mod.hook = function(path, spec, post)
            if opts.throwAt and opts.throwAt == path then error("injected Mod.hook throw") end
            if opts.rejectAt and opts.rejectAt == path then return nil, "injected Mod.hook reject" end
            if opts.invalidAt and opts.invalidAt == path then return true end
            specs[path] = spec
            local handle = { path = path }
            if not (opts.noUnhookAt and opts.noUnhookAt == path) then
                handle.unhook = function(self)
                    opts.unhookCalls = opts.unhookCalls or {}
                    opts.unhookCalls[#opts.unhookCalls + 1] = path
                    if opts.unhookFailAt and opts.unhookFailAt == path then
                        return false, "injected Mod.hook unhook failure"
                    end
                    for i = #env.hooks, 1, -1 do
                        if env.hooks[i].path == path then table.remove(env.hooks, i); break end
                    end
                    return true
                end
            end
            env.hooks[#env.hooks + 1] = { path = path, pre = spec.pre, block = spec.block, handle = handle }
            handles[#handles + 1] = handle
            if opts.addCleanup then
                local entry = function() handle.unhook(handle) end
                added[#added + 1] = entry
                env.facadeOwner.m.cleanups[#env.facadeOwner.m.cleanups + 1] = entry
            end
            return handle
        end
        return specs, handles, added
    end
    local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
    h61Hooks(function(env)
        local A = env.make("A", "H61MH", T.tmpdir())
        env.facadeOwner = A
        _G.RegisterHook = nil; _G.UnregisterHook = nil
        local specs, handles, added = setupModHook(env, A, { addCleanup = true })
        eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
        local s, err = A.facade.launch("m")
        T.truthy(s, err)
        eq(#handles, 3)
        eq(#env.hooks, 3)
        -- Added Mod.hook cleanups are not left to drain by disable; the
        -- session owns guard removal.
        for _, entry in ipairs(added) do
            local found = false
            for _, c in ipairs(A.m.cleanups) do if c == entry then found = true end end
            eq(found, false, "Mod.hook cleanup must not remain in m.cleanups")
        end
        local expected = {
            AsyncSaveData = true, DeleteSaveData = false, SaveGameToSlot = true,
        }
        for path, spec in pairs(specs) do
            local suffix = path:match(":(.+)$")
            eq(spec.block, true, "Mod.hook block must be true for " .. suffix)
            local ret, skipped = nil, false
            local got = false
            spec.pre(pp, {
                setReturn = function(_, v) ret = v; got = true end,
                skip = function() skipped = true end,
            })
            eq(got, true, "guard pre must set return for " .. suffix)
            eq(ret, expected[suffix], "guard return value for " .. suffix)
            T.falsy(skipped, "Mod.hook pre relies on block for " .. suffix)
        end
        eq(s:stop(), true)
        eq(#env.hooks, 0)
        eq(st.coins, 999); eq(st.level, 2); eq(st.round, 5); eq(st.bgm, 4)
        eq(A.facade.active(), nil)
    end, pp)

    -- Handle without unhook, throw, nil rejection and invalid handle fail closed and clean earlier guards.
    for _, case in ipairs({ "noUnhook", "throw", "reject", "invalid" }) do
        local pp2, st2 = h61PP({})
        h61Hooks(function(env)
            local A = env.make("A", "H61MF", T.tmpdir())
            env.facadeOwner = A
            _G.RegisterHook = nil; _G.UnregisterHook = nil
            local opts = { addCleanup = true, unhookCalls = {} }
            if case == "noUnhook" then opts.noUnhookAt = "/Script/Bacchus.BCS_PlayerProgressSubsystem:DeleteSaveData" end
            if case == "throw" then opts.throwAt = "/Script/Bacchus.BCS_PlayerProgressSubsystem:DeleteSaveData" end
            if case == "reject" then opts.rejectAt = "/Script/Bacchus.BCS_PlayerProgressSubsystem:DeleteSaveData" end
            if case == "invalid" then opts.invalidAt = "/Script/Bacchus.BCS_PlayerProgressSubsystem:DeleteSaveData" end
            setupModHook(env, A, opts)
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            eq(s, nil, case)
            T.contains(tostring(err), "cannot install save isolation guard")
            eq(st2.calls.SetCurrentGameLevel or 0, 0)
            eq(A.facade.active(), nil)
            T.falsy(fs.exists(A.root .. "H61MF/mode_m.json"))
            if case == "noUnhook" then
                eq(#opts.unhookCalls, 1, "earlier handle was unhooked")
            end
            if case == "throw" or case == "reject" then
                eq(#opts.unhookCalls, 1, "earlier handle was unhooked on failure")
            end
            if case == "invalid" then
                eq(#opts.unhookCalls, 1)
            end
        end, pp2)
    end
end)

test("modes stop: per-field restore failures retry only failed fields and keep frozen progress", function()
    local fields = {
        { setter = "SetCurrentGameLevel", baseline = 2, mode = 3, key = "level" },
        { setter = "SetChallengeBGMGameLevel", baseline = 4, mode = 3, key = "bgm" },
        { setter = "SetCurrentRoundIndex", baseline = 5, mode = 6, key = "round" },
        { setter = "SetCoin", baseline = 999, mode = 120, key = "coins" },
    }
    for _, f in ipairs(fields) do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61SR", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ round = 6, coins = 120 }), true)
            eq(s:save(), true)
            local orig = pp[f.setter]
            local fail = true
            pp[f.setter] = function(self, v)
                if fail and v == f.baseline then error("injected restore " .. f.setter) end
                return orig(self, v)
            end
            local ok, serr = s:stop()
            eq(ok, false, f.setter .. " restore must fail honestly")
            T.contains(tostring(serr), "restore")
            T.contains(tostring(serr), "injected restore " .. f.setter)
            eq(s:isActive(), true); eq(A.facade.active(), s)
            eq(h61HookCount(env), 3, "guards stay while live restore is partial")
            local expected = { coins = 999, level = 2, round = 5, bgm = 4 }
            for _, other in ipairs(fields) do
                if other.setter == f.setter then expected[other.key] = other.mode end
            end
            for k, v in pairs(expected) do eq(st[k], v, "partial restore " .. k .. " after " .. f.setter) end
            -- Frozen mode progression was persisted before restore and is still visible.
            local saved = h61ReadModeFile(A.root, "H61SR", "m")
            T.truthy(saved); eq(saved.round, 6); eq(saved.coins, 120); eq(saved.level, 3)
            eq(s:state().round, 6); eq(s:state().coins, 120); eq(s:state().level, 3)
            -- Same-ID relaunch/replace retries old stop first and fails while pending.
            local dup, derr = A.facade.launch("m")
            eq(dup, nil); T.contains(tostring(derr), "already active")
            local rep, rerr = A.facade.launch("m", { replace = true })
            eq(rep, nil); T.contains(tostring(rerr), "restore")
            eq(s:isActive(), true); eq(A.facade.active(), s)
            eq(h61HookCount(env), 3)
            -- Retry replays only the unfinished setter; frozen progress is not overwritten.
            local before = {}
            for k, v in pairs(st.calls) do before[k] = v end
            fail = false
            eq(s:stop(), true)
            for _, other in ipairs(fields) do
                local delta = (st.calls[other.setter] or 0) - (before[other.setter] or 0)
                if other.setter == f.setter then
                    eq(delta, 1, "retry must run only failed " .. other.setter)
                else
                    eq(delta, 0, "retry must not replay successful " .. other.setter)
                end
            end
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0); eq(s:isActive(), false); eq(A.facade.active(), nil)
            local final = h61ReadModeFile(A.root, "H61SR", "m")
            eq(final.round, 6); eq(final.coins, 120); eq(final.level, 3)
            local afterStop = {}
            for k, v in pairs(st.calls) do afterStop[k] = v end
            eq(s:stop(), true, "closed repeat stop is a no-op true")
            for k, v in pairs(afterStop) do eq(st.calls[k], v, "closed repeat has no callbacks " .. k) end
        end, pp)
    end
end)

test("modes stop: persist, save and close failures stay active and retry truthfully", function()
    -- Store write failure during persist: no live changes, old bytes and dirty retry retained.
    do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61SP", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ round = 4, coins = 70 }), true)
            eq(s:save(), true)
            local file = A.root .. "H61SP/mode_m.json"
            local oldBytes = T.read(file)
            st.round = 8; st.coins = 90 -- live progress changed after last save
            local beforeSet = {}
            for k, v in pairs(st.calls) do beforeSet[k] = v end
            faults.with({
                open = faults.open(file .. ".tmp", "wb", "write-error", { message = "injected persist write failure" }),
                rename = faults.rename(file .. ".tmp", file, "error", { message = "injected persist rename failure" }),
            }, function()
                local ok, serr = s:stop()
                eq(ok, false); T.contains(tostring(serr), "persist")
                T.contains(tostring(serr), "injected persist")
            end)
            eq(T.read(file), oldBytes, "failed persist preserves previous store bytes")
            eq(st.level, 3); eq(st.bgm, 3); eq(st.round, 8); eq(st.coins, 90)
            eq(h61HookCount(env), 3)
            eq(s:isActive(), true); eq(A.facade.active(), s)
            eq(s:state().round, 8); eq(s:state().coins, 90)
            for _, setter in ipairs({ "SetCurrentGameLevel", "SetChallengeBGMGameLevel", "SetCurrentRoundIndex", "SetCoin" }) do
                eq(st.calls[setter] or 0, beforeSet[setter] or 0, "persist failure must not restore/set " .. setter)
            end
            eq(s:stop(), true)
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0); eq(s:isActive(), false); eq(A.facade.active(), nil)
            local saved = h61ReadModeFile(A.root, "H61SP", "m")
            eq(saved.round, 8); eq(saved.coins, 90); eq(saved.level, 3)
        end, pp)
    end
    -- Store save failure (after auto-saved fields) still keeps live/guards/active and retries.
    do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61SS", T.tmpdir())
            local origOpen = A.Mod.storage.open
            local failSave = nil
            A.Mod.storage.open = function(o)
                local store = origOpen(o)
                local origSave = store.save
                store.save = function(self, ...)
                    if failSave then
                        local msg = failSave; failSave = nil
                        return false, msg
                    end
                    return origSave(self, ...)
                end
                return store
            end
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ round = 4, coins = 70 }), true)
            eq(s:save(), true)
            st.round = 8; st.coins = 90
            failSave = "injected store save failure"
            local ok, serr = s:stop()
            eq(ok, false); T.contains(tostring(serr), "persist")
            T.contains(tostring(serr), "injected store save failure")
            eq(st.level, 3); eq(st.bgm, 3); eq(st.round, 8); eq(st.coins, 90)
            eq(h61HookCount(env), 3); eq(s:isActive(), true); eq(A.facade.active(), s)
            eq(s:stop(), true)
            eq(st.round, 5); eq(st.coins, 999); eq(h61HookCount(env), 0)
            eq(h61ReadModeFile(A.root, "H61SS", "m").round, 8)
        end, pp)
    end
    -- Store close failure after restore/guards: live is vanilla, retry closes without replay.
    do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61SC", T.tmpdir())
            local origOpen = A.Mod.storage.open
            local failClose = false
            A.Mod.storage.open = function(o)
                local store = origOpen(o)
                local origClose = store.close
                store.close = function(self, ...)
                    if failClose then failClose = false; return false, "injected store close failure" end
                    return origClose(self, ...)
                end
                return store
            end
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ round = 4, coins = 70 }), true)
            eq(s:save(), true)
            local before = {}
            for k, v in pairs(st.calls) do before[k] = v end
            failClose = true
            local ok, serr = s:stop()
            eq(ok, false); T.contains(tostring(serr), "close")
            T.contains(tostring(serr), "injected store close failure")
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0, "guards were removed before close stage")
            eq(s:isActive(), true); eq(A.facade.active(), s)
            local afterClose = {}
            for k, v in pairs(st.calls) do afterClose[k] = v end
            local unregAfterClose = #env.unregisterCalls
            eq(s:stop(), true)
            eq(s:isActive(), false); eq(A.facade.active(), nil)
            for k, v in pairs(afterClose) do eq(st.calls[k], v, "close retry must not replay " .. k) end
            eq(#env.unregisterCalls, unregAfterClose)
            eq(#env.unregisterCalls, 3)
            eq(h61ReadModeFile(A.root, "H61SC", "m").round, 4)
        end, pp)
    end
end)

test("modes stop: freeze getter failures change nothing; guard unhook failures retry only failed guards", function()
    -- Freeze getters fail before any store/live/guard change.
    do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61FZ", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ round = 4, coins = 70 }), true)
            eq(s:save(), true)
            local file = A.root .. "H61FZ/mode_m.json"
            local bytes = T.read(file)
            for _, getter in ipairs({ "GetCoin", "GetCurrentGameLevel", "GetCurrentRoundIndex" }) do
                local orig = pp[getter]
                pp[getter] = function() error("injected freeze " .. getter) end
                local before = {}
                for k, v in pairs(st.calls) do before[k] = v end
                local ok, serr = s:stop()
                eq(ok, false); T.contains(tostring(serr), "freeze")
                T.contains(tostring(serr), "injected freeze " .. getter)
                eq(T.read(file), bytes)
                eq(st.level, 3); eq(st.bgm, 3); eq(st.round, 4); eq(st.coins, 70)
                eq(h61HookCount(env), 3); eq(s:isActive(), true); eq(A.facade.active(), s)
                for _, setter in ipairs({ "SetCurrentGameLevel", "SetChallengeBGMGameLevel", "SetCurrentRoundIndex", "SetCoin" }) do
                    eq(st.calls[setter] or 0, before[setter] or 0, "freeze failure changed " .. setter)
                end
                pp[getter] = orig
            end
            eq(s:stop(), true)
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0); eq(s:isActive(), false)
        end, pp)
    end
    -- One failed unhook is retried after restore without replaying restored setters/unhooks.
    do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61UH", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ round = 4, coins = 70 }), true)
            eq(s:save(), true)
            env.onUnregister = function(e, id)
                if id == 2 then return true, false, "injected unhook failure" end
                return false
            end
            local ok, serr = s:stop()
            eq(ok, false); T.contains(tostring(serr), "guards")
            T.contains(tostring(serr), "injected unhook failure")
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            T.truthy(h61GuardPath(env, "DeleteSaveData"))
            eq(h61HookCount(env), 1)
            eq(s:isActive(), true); eq(A.facade.active(), s)
            local unregBefore = #env.unregisterCalls
            local setterBefore = {}
            for k, v in pairs(st.calls) do setterBefore[k] = v end
            env.onUnregister = nil
            eq(s:stop(), true)
            eq(h61HookCount(env), 0)
            eq(#env.unregisterCalls, unregBefore + 1, "only the failed guard id is unregistered on retry")
            eq(env.unregisterCalls[#env.unregisterCalls], 2)
            for k, v in pairs(setterBefore) do eq(st.calls[k], v, "guard retry replays " .. k) end
            eq(s:isActive(), false); eq(A.facade.active(), nil)
        end, pp)
    end
end)

test("modes setState/save: validation, live and store failures roll back without split; retry persists", function()
    local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
    h61Hooks(function(env)
        local A = env.make("A", "H61ST", T.tmpdir())
        eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
        local s, err = A.facade.launch("m")
        T.truthy(s, err)
        eq(s:setState({ round = 2, coins = 60 }), true)
        eq(s:save(), true)
        local file = A.root .. "H61ST/mode_m.json"
        local bytes = T.read(file)

        -- Invalid patches reject without live/state/store changes.
        for _, bad in ipairs({
            { level = 0 }, { level = 6 }, { level = 1.5 }, { level = "3" },
            { round = -1 }, { round = 31 }, { round = 1.5 }, { round = "2" },
            { coins = -1 }, { coins = 1.5 }, { coins = "5" },
            { completed = "yes" }, { completed = 1 },
        }) do
            local ok, perr = s:setState(bad)
            eq(ok, false)
            T.truthy(perr)
        end
        eq(s:state().round, 2); eq(s:state().coins, 60); eq(s:state().level, 3)
        eq(st.round, 2); eq(st.coins, 60); eq(st.level, 3); eq(st.bgm, 3)
        eq(T.read(file), bytes)

        -- Live setter failure rolls back any fields already changed and leaves store/state intact.
        local origRound = pp.SetCurrentRoundIndex
        pp.SetCurrentRoundIndex = function(self, v)
            if v == 9 then error("injected setState round failure") end
            return origRound(self, v)
        end
        local ok, serr = s:setState({ round = 9, coins = 111 })
        eq(ok, false); T.contains(tostring(serr), "setState")
        T.contains(tostring(serr), "injected setState round failure")
        eq(st.round, 2); eq(st.coins, 60); eq(st.level, 3); eq(st.bgm, 3)
        eq(s:state().round, 2); eq(s:state().coins, 60)
        eq(T.read(file), bytes)
        eq(s:isActive(), true); eq(A.facade.active(), s); eq(h61HookCount(env), 3)
        pp.SetCurrentRoundIndex = origRound

        -- BGM failure during a level patch rolls back both level and BGM.
        local origBgm = pp.SetChallengeBGMGameLevel
        pp.SetChallengeBGMGameLevel = function(self, v)
            if v == 5 then return false, "injected setState bgm failure" end
            return origBgm(self, v)
        end
        ok, serr = s:setState({ level = 5 })
        eq(ok, false); T.contains(tostring(serr), "injected setState bgm failure")
        eq(st.level, 3); eq(st.bgm, 3); eq(s:state().level, 3); eq(T.read(file), bytes)
        pp.SetChallengeBGMGameLevel = origBgm

        -- Store write failure rolls back live and store memory, then retry persists.
        faults.with({
            open = faults.open(file .. ".tmp", "wb", "write-error", { message = "injected setState store failure" }),
            rename = faults.rename(file .. ".tmp", file, "error", { message = "injected setState rename failure" }),
        }, function()
            ok, serr = s:setState({ round = 9, coins = 111 })
            eq(ok, false); T.contains(tostring(serr), "setState")
            T.contains(tostring(serr), "injected setState store failure")
        end)
        eq(st.round, 2); eq(st.coins, 60); eq(st.level, 3); eq(st.bgm, 3)
        eq(s:state().round, 2); eq(s:state().coins, 60)
        eq(T.read(file), bytes, "failed setState preserves previous bytes")
        eq(s:isActive(), true); eq(A.facade.active(), s); eq(h61HookCount(env), 3)
        eq(s:setState({ round = 9, coins = 111 }), true)
        eq(st.round, 9); eq(st.coins, 111); eq(s:state().round, 9); eq(s:state().coins, 111)
        eq(s:save(), true)

        -- Save getter failure surfaces without store mutation; store write failure retries.
        local bytes2 = T.read(file)
        local origCoin = pp.GetCoin
        pp.GetCoin = function() error("injected save getter failure") end
        local sok, saveErr = s:save()
        eq(sok, false); T.contains(tostring(saveErr), "save")
        T.contains(tostring(saveErr), "injected save getter failure")
        eq(T.read(file), bytes2); eq(s:isActive(), true)
        pp.GetCoin = origCoin
        st.round = 12; st.coins = 222
        local bytes3 = T.read(file)
        faults.with({
            open = faults.open(file .. ".tmp", "wb", "write-error", { message = "injected save write failure" }),
            rename = faults.rename(file .. ".tmp", file, "error", { message = "injected save rename failure" }),
        }, function()
            sok, saveErr = s:save()
            eq(sok, false); T.contains(tostring(saveErr), "save")
            T.contains(tostring(saveErr), "injected save write failure")
        end)
        eq(T.read(file), bytes3, "failed save preserves previous bytes")
        eq(s:isActive(), true); eq(A.facade.active(), s); eq(h61HookCount(env), 3)
        eq(s:save(), true)
        eq(s:stop(), true)
        eq(st.round, 5); eq(st.coins, 999); eq(h61HookCount(env), 0)
        local saved = h61ReadModeFile(A.root, "H61ST", "m")
        eq(saved.round, 12); eq(saved.coins, 222); eq(saved.level, 3)
    end, pp)
end)

test("modes disable cleanup: failure retains session and retryable cleanup, normal disable restores", function()
    -- Normal automatic disable cleanup restores vanilla, removes guards, closes store and persists.
    do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61DN", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ round = 4, coins = 70 }), true)
            eq(s:save(), true)
            A.m.enabled = false
            eq(s:isActive(), true, "isActive is true until fully closed even when disabled")
            eq(A.facade.active(), s)
            local entry = A.m.cleanups[#A.m.cleanups]
            T.truthy(entry)
            eq(ownership.isRetryable(entry), true)
            local drained, derr = ownership.drain(A.m.cleanups)
            T.truthy(drained, derr)
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0)
            eq(s:isActive(), false); eq(A.facade.active(), nil)
            eq(A.m.enabled, false)
            local saved = h61ReadModeFile(A.root, "H61DN", "m")
            eq(saved.round, 4); eq(saved.coins, 70); eq(saved.level, 3)
        end, pp)
    end
    -- Failed automatic disable cleanup leaves session, live/guards and H50 retryable entry intact.
    do
        local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
        h61Hooks(function(env)
            local A = env.make("A", "H61DF", T.tmpdir())
            eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
            local s, err = A.facade.launch("m")
            T.truthy(s, err)
            eq(s:setState({ round = 4, coins = 70 }), true)
            eq(s:save(), true)
            local origRound = pp.SetCurrentRoundIndex
            local failRound = true
            pp.SetCurrentRoundIndex = function(self, v)
                if failRound and v == 5 then error("injected disable restore failure") end
                return origRound(self, v)
            end
            A.m.enabled = false
            local entry = A.m.cleanups[#A.m.cleanups]
            eq(ownership.isRetryable(entry), true)
            local ok, derr = ownership.run(entry)
            eq(ok, false); T.contains(tostring(derr), "restore")
            T.contains(tostring(derr), "injected disable restore failure")
            eq(s:isActive(), true); eq(A.facade.active(), s)
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 4); eq(st.coins, 999)
            eq(h61HookCount(env), 3, "guards stay after failed automatic cleanup")
            eq(A.m.enabled, false)
            local saved = h61ReadModeFile(A.root, "H61DF", "m")
            eq(saved.round, 4); eq(saved.coins, 70)
            -- Retry via the same retryable cleanup entry; only unfinished work runs.
            local before = {}
            for k, v in pairs(st.calls) do before[k] = v end
            failRound = false
            local ok2, derr2 = ownership.run(entry)
            T.truthy(ok2, derr2)
            eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
            eq(h61HookCount(env), 0)
            eq(s:isActive(), false); eq(A.facade.active(), nil)
            eq(st.calls.SetCurrentRoundIndex, before.SetCurrentRoundIndex + 1)
            eq(st.calls.SetCurrentGameLevel, before.SetCurrentGameLevel)
            eq(st.calls.SetChallengeBGMGameLevel, before.SetChallengeBGMGameLevel)
            eq(st.calls.SetCoin, before.SetCoin)
        end, pp)
    end
end)

test("modes guards: reset is not applied when guard installation fails", function()
    local root = T.tmpdir()
    local modId = "H61GR"
    local file = root .. modId .. "/mode_m.json"
    local json = require("core.json")
    os.execute("mkdir -p '" .. root .. modId .. "'")
    T.write(file, json.encode({
        schemaVersion = 1, namespace = modId, name = "mode_m",
        data = { modeId = "m", rounds = 30, level = 4, round = 6, coins = 75, completed = true },
    }))
    local before = T.read(file)
    local pp, st = h61PP({ coins = 999, level = 2, round = 5, bgm = 4 })
    h61Hooks(function(env)
        local A = env.make("A", modId, root)
        env.onRegister = function(e, path)
            if path:sub(-#"DeleteSaveData") == "DeleteSaveData" then return true, nil end
            return false
        end
        eq(A.facade.add({ id = "m", name = "Mode", rounds = 30, level = 3, startCoins = 50 }), true)
        local s, err = A.facade.launch("m", { reset = true })
        eq(s, nil); T.contains(tostring(err), "cannot install save isolation guard")
        eq(T.read(file), before, "guard fault must not reset or touch storage")
        eq(h61HookCount(env), 0)
        eq(st.calls.SetCurrentGameLevel or 0, 0); eq(st.calls.SetCoin or 0, 0)
        eq(st.level, 2); eq(st.bgm, 4); eq(st.round, 5); eq(st.coins, 999)
        eq(A.facade.active(), nil)
        env.onRegister = nil
        local ok, okErr = A.facade.launch("m", { reset = true })
        T.truthy(ok, okErr)
        eq(st.level, 3); eq(st.bgm, 3); eq(st.round, 0); eq(st.coins, 50)
        eq(ok:stop(), true)
        eq(h61HookCount(env), 0)
    end, pp)
end)
