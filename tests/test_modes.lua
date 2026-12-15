local modes = require("api.modes")
local modenv = require("core.modenv")
local ownership = require("core.ownership")
local fs = require("core.fs")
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
    _G.FindFirstOf = nil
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
    _G.FindFirstOf = prevFind
end)

test("modes: launch installs save-write guard, snapshots vanilla, and restores on automatic cleanup", function()
    local prevFind = _G.FindFirstOf
    local prevReg = _G.RegisterHook
    local prevUnreg = _G.UnregisterHook

    local coins, level, round = 999, 2, 5
    local fakePP = {
        IsValid = function() return true end,
        GetCoin = function() return coins end,
        SetCoin = function(_, v) coins = v end,
        GetCurrentGameLevel = function() return level end,
        SetCurrentGameLevel = function(_, v) level = v end,
        SetChallengeBGMGameLevel = function() end,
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
    eq(round, 5)
    eq(next(hooks), nil)

    _G.FindFirstOf = prevFind
    _G.RegisterHook = prevReg
    _G.UnregisterHook = prevUnreg
end)
