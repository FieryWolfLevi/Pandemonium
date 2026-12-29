-- F01 follow-up features: deterministic random, counters, trophy-counter binding, shared effects, profiler,
-- conflict inspection, mod profiles, input/Steam Deck awareness.
local Registry = require("core.registry")
local dataMod = require("api.moddata")
local fs = require("core.fs")
local json = require("core.json")
local random = require("api.random")
local counters = require("api.counters")
local trophies = require("api.trophies")
local effects = require("api.effects")
local inputMod = require("api.input")
local profilerMod = require("core.profiler")
local conflictsMod = require("core.conflicts")
local profilesMod = require("core.profiles")
local stateMod = require("core.state")
local ownership = require("core.ownership")
local faults = require("fault_fs")
local test, eq = T.test, T.eq

local function newMod(dir, id)
    id = id or "F"
    local m = { id = id, dir = dir, enabled = true, cleanups = {} }
    local Mod = { data = dataMod.new({ fs = fs, path = dir .. "data.json", id = id }), ui = { toasts = {} } }
    function Mod.ui.toast(text) Mod.ui.toasts[#Mod.ui.toasts + 1] = text; return true end
    return m, Mod
end

local function disable(m)
    m.enabled = false
    for i = #m.cleanups, 1, -1 do
        local fn = m.cleanups[i]
        m.cleanups[i] = nil
        fn()
    end
end

------------------------------------------------------------------------ Mod.random

test("random: same seed gives the same sequence; golden vector", function()
    local m, Mod = newMod(T.tmpdir())
    local a, b = random.forMod(m, {}, Mod), random.forMod(m, {}, Mod)
    eq(a.seed(42), 42); b.seed(42)
    local sa, sb = {}, {}
    for i = 1, 20 do sa[i], sb[i] = a.int(1, 6), b.int(1, 6) end
    eq(table.concat(sa, ","), table.concat(sb, ","))
    local c = random.forMod(m, {}, Mod); c.seed(42)
    local first = {}
    for i = 1, 5 do first[i] = c.int(1, 6) end
    -- values are fixed by SplitMix64 on 64-bit integers, so they are identical on every platform
    eq(table.concat(first, ","), "5,3,2,1,3")
    c.seed(43)
    local other = {}
    for i = 1, 5 do other[i] = c.int(1, 6) end
    T.truthy(table.concat(other, ",") ~= "5,3,2,1,3")
end)

test("random: streams are independent and seeds accept strings/floats", function()
    local m, Mod = newMod(T.tmpdir())
    local r = random.forMod(m, {}, Mod)
    r.seed("daily-2026-12-15")
    local loot1 = r.stream("loot")
    local x1 = { loot1.next(), loot1.next() }
    r.seed("daily-2026-12-15")
    r.stream("map").int(100) -- a draw on another stream must not shift "loot"
    r.stream("map").int(100)
    local loot2 = r.stream("loot")
    eq(loot2.next(), x1[1]); eq(loot2.next(), x1[2])
    T.truthy(r.stream("loot") == loot2, "stream objects are cached per name")
    T.truthy(r.seed(1.5) ~= nil)
    local seed, err = r.seed({})
    eq(seed, nil); T.contains(err, "number or a string")
    local _, e2 = r.seed("")
    T.contains(e2, "empty")
    eq(r.seed(7.0), 7)
end)

test("random: int bounds, pick, shuffle, weighted, chance", function()
    local m, Mod = newMod(T.tmpdir())
    local r = random.forMod(m, {}, Mod)
    r.seed(1)
    T.truthy(type(r.getSeed()) ~= "nil")
    local rf = r.float(); T.truthy(rf >= 0 and rf < 1)
    local rr = r.range(2, 4); T.truthy(rr >= 2 and rr <= 4)
    T.truthy(not pcall(r.range, 4, 2))
    local seen = {}
    for _ = 1, 400 do
        local v = r.int(-2, 2)
        T.truthy(v >= -2 and v <= 2 and math.type(v) == "integer")
        seen[v] = true
    end
    for v = -2, 2 do T.truthy(seen[v], "value " .. v .. " drawn") end
    eq(r.int(5, 5), 5)
    T.truthy(not pcall(r.int, 3, 1))
    T.truthy(not pcall(r.int, 1.5, 2))
    for _ = 1, 100 do local f = r.next(); T.truthy(f >= 0 and f < 1) end
    local list = { 1, 2, 3, 4, 5, 6, 7, 8 }
    r.seed(9); r.shuffle(list)
    local sorted = { table.unpack(list) }; table.sort(sorted)
    eq(table.concat(sorted, ","), "1,2,3,4,5,6,7,8")
    local again = { 1, 2, 3, 4, 5, 6, 7, 8 }
    r.seed(9); r.shuffle(again)
    eq(table.concat(again, ","), table.concat(list, ","))
    eq(r.pick({}), nil)
    eq(r.chance(0), false); eq(r.chance(1), true)
    local counts = { a = 0, b = 0 }
    for _ = 1, 1000 do local k = r.weighted({ a = 9, b = 1 }); counts[k] = counts[k] + 1 end
    T.truthy(counts.a > counts.b * 4)
    eq(r.weighted({}), nil)
    eq(r.weighted({ x = 0 }), nil)
end)

test("random: save and restore resume mid-stream through Mod.data", function()
    local dir = T.tmpdir()
    local m, Mod = newMod(dir)
    local r = random.forMod(m, {}, Mod)
    r.seed("run-7")
    r.int(1, 100); r.stream("loot").next()
    T.truthy(r.save())
    local expectMain, expectLoot = r.int(1, 100), r.stream("loot").next()
    Mod.data.flush()
    -- a new session: fresh Mod.data reading the file
    local m2, Mod2 = newMod(dir)
    local r2 = random.forMod(m2, {}, Mod2)
    T.truthy(r2.restore())
    eq(r2.seedInput(), "run-7")
    eq(r2.int(1, 100), expectMain)
    eq(r2.stream("loot").next(), expectLoot)
    local m3, Mod3 = newMod(T.tmpdir())
    local ok, why = random.forMod(m3, {}, Mod3).restore()
    eq(ok, false); eq(why, "nothing saved")
    local info = r2.info()
    eq(info.seeded, true); eq(#info.streams, 2)
    Mod2.run = { id = function() return "run-42" end }
    eq(r2.seedFromRun("salt"), r2.seed("run-42|salt"))
    Mod2.run = nil
    local sr, sre = r2.seedFromRun("salt")
    eq(sr, nil); T.contains(sre, "Mod.run")
end)

------------------------------------------------------------------------ Mod.counters

test("counters: define, add, clamp, persist", function()
    local dir = T.tmpdir()
    local m, Mod = newMod(dir)
    local c = counters.forMod(m, {}, Mod)
    T.truthy(c.define("kills"))
    T.truthy(c.define("hp", { min = 0, max = 10, initial = 5 }))
    T.truthy(c.define("kills"), "re-defining with equal options is accepted")
    local _, e = c.define("kills", { scope = "run" })
    T.contains(e, "different options")
    T.truthy(c.define("", {}) == nil)
    T.truthy(c.define("x", { scope = "nope" }) == nil)
    eq(c.get("kills"), 0); eq(c.get("hp"), 5)
    T.truthy(c.has("kills")); T.falsy(c.has("missing"))
    eq(c.add("kills"), 1); eq(c.add("kills", 4), 5)
    eq(c.add("hp", 100), 10); eq(c.add("hp", -100), 0)
    eq(c.max("kills", 3), 5); eq(c.max("kills", 9), 9)
    eq(c.set("hp", 7), 7); eq(c.set("hp", 99), 10); eq(c.set("hp", -1), 0)
    T.truthy(not pcall(c.set, "hp", 0 / 0))
    T.truthy(not pcall(c.get, "unknown"))
    T.truthy(not pcall(c.add, "kills", "x"))
    Mod.data.flush()
    local m2, Mod2 = newMod(dir)
    local c2 = counters.forMod(m2, {}, Mod2)
    c2.define("kills"); c2.define("hp", { min = 0, max = 10, initial = 5 })
    eq(c2.get("kills"), 9); eq(c2.get("hp"), 0)
    local list = c2.list()
    eq(#list, 2); eq(list[1].name, "kills"); eq(list[2].max, 10)
end)

test("counters: thresholds fire once, reset re-arms, run scope resets with Mod.run", function()
    local m, Mod = newMod(T.tmpdir())
    local resetHandlers = {}
    Mod.run = { onReset = function(fn) resetHandlers[#resetHandlers + 1] = fn; return function() end end }
    local c = counters.forMod(m, {}, Mod)
    c.define("wins"); c.define("floor", { scope = "run" })
    local hits = {}
    c.onReach("wins", 3, function(v, name, at) hits[#hits + 1] = name .. ">=" .. at .. "@" .. v end)
    c.add("wins", 2); eq(#hits, 0)
    c.add("wins"); eq(#hits, 1); eq(hits[1], "wins>=3@3")
    c.add("wins", 5); eq(#hits, 1, "fires once")
    c.reset("wins"); eq(c.get("wins"), 0)
    c.add("wins", 3); eq(#hits, 2, "reset re-arms the threshold")
    -- already reached when the watcher is added: runs immediately
    local late = 0
    c.onReach("wins", 1, function() late = late + 1 end)
    eq(late, 1)
    -- change handlers see old and new value
    local seen
    c.onChange(function(name, new, old) seen = name .. ":" .. old .. "->" .. new end)
    c.add("wins"); eq(seen, "wins:3->4")
    c.add("floor", 4)
    eq(#resetHandlers, 1)
    resetHandlers[1]({ reason = "perdition" })
    eq(c.get("floor"), 0); eq(c.get("wins"), 4, "forever counters survive a new run")
    c.add("floor", 3); eq(c.resetRun(), 1); eq(c.get("floor"), 0)
    eq(c.resetRun(), 1) -- resetting again reports the run-scoped counter
    -- handler errors are isolated
    c.onReach("wins", 100, function() error("boom") end)
    T.truthy(pcall(c.add, "wins", 100))
    -- disabling the mod stops watchers
    disable(m)
    local n = #hits
    c.add("wins", 1000)
    eq(#hits, n)
end)

test("trophies: bound to a counter, auto-unlock at the goal", function()
    local dir = T.tmpdir()
    local m, Mod = newMod(dir, "TB")
    Mod.counters = counters.forMod(m, {}, Mod)
    local t = trophies.forMod(m, {}, Mod, { now = function() return 500 end })
    Mod.counters.define("drinks")
    local _, e1 = t.add({ id = "x", name = "X", counter = "nope", goal = 3 })
    T.contains(e1, "not defined")
    T.contains(select(2, t.add({ id = "x", name = "X", counter = "drinks" })), "goal is required")
    T.contains(select(2, t.add({ id = "x", name = "X", goal = 3 })), "goal needs a counter")
    T.contains(select(2, t.add({ id = "x", name = "X", counter = "drinks", goal = 0 })), "greater than 0")
    T.truthy(t.add({ id = "thirsty", name = "Thirsty", counter = "drinks", goal = 3 }))
    local unlocked = {}
    t.onUnlock(function(tr) unlocked[#unlocked + 1] = tr.id end)
    Mod.counters.add("drinks")
    eq(t.get("thirsty").progress.cur, 1); eq(t.isUnlocked("thirsty"), false)
    Mod.counters.add("drinks", 5)
    eq(t.isUnlocked("thirsty"), true)
    eq(t.get("thirsty").progress.cur, 3, "progress is clamped to the goal")
    eq(#Mod.ui.toasts, 1); T.contains(Mod.ui.toasts[1], "Thirsty")
    eq(#unlocked, 1); eq(unlocked[1], "thirsty")
    Mod.counters.add("drinks"); eq(#Mod.ui.toasts, 1, "no second toast")
    local st = t.stats()
    eq(st.total, 1); eq(st.unlocked, 1); eq(st.percent, 100)
    T.truthy(t.reset("thirsty"))
    eq(t.isUnlocked("thirsty"), false); eq(t.get("thirsty").progress, nil)
    T.truthy(t.reset("nope") == nil)
    eq(t.get("thirsty").counter, "drinks"); eq(t.get("thirsty").goal, 3)
end)

test("trophies: a counter that was already past the goal unlocks on add", function()
    local m, Mod = newMod(T.tmpdir(), "TC")
    Mod.counters = counters.forMod(m, {}, Mod)
    local t = trophies.forMod(m, {}, Mod)
    Mod.counters.define("wins"); Mod.counters.add("wins", 10)
    T.truthy(t.add({ id = "veteran", name = "Veteran", counter = "wins", goal = 5 }))
    eq(t.isUnlocked("veteran"), true)
end)

------------------------------------------------------------------------ Mod.effects

local function scheduler()
    local q = { now = 0, items = {} }
    function q.schedule(ms, fn)
        local h = { at = q.now + ms, fn = fn }
        q.items[#q.items + 1] = h
        return h
    end
    function q.advance(ms)
        q.now = q.now + ms
        table.sort(q.items, function(a, b) return a.at < b.at end)
        while q.items[1] and q.items[1].at <= q.now do
            local h = table.remove(q.items, 1)
            h.fn()
        end
    end
    return q
end

test("effects: define/apply/remove with callbacks and targets", function()
    local shared = effects.newShared()
    local api = { shared = shared }
    local m, Mod = newMod(T.tmpdir(), "Fx")
    local E = effects.forMod(m, api, Mod)
    local log = {}
    local id = E.define("burn", {
        apply = function(ctx) log[#log + 1] = "apply:" .. ctx.stacks end,
        remove = function(ctx) log[#log + 1] = "remove:" .. ctx.reason end,
    })
    eq(id, "Fx:burn")
    T.contains(select(2, E.define("burn", { apply = function() end })), "already defined")
    T.contains(select(2, E.define("bad name", { apply = function() end })), "letters")
    T.contains(select(2, E.define("noapply", {})), "apply must be a function")
    local target = {}
    eq(E.describe(target), tostring(target)); eq(E.describe("player"), "player")
    local h = E.apply("burn", target)
    eq(h.id, "Fx:burn"); eq(h.stacks, 1); eq(h.isActive(), true)
    eq(E.has("burn", target), true); eq(E.has("burn", {}), false)
    eq(#E.active(target), 1); eq(E.count(), 1)
    -- refresh (default) does not re-run apply
    E.apply("burn", target)
    eq(table.concat(log, ","), "apply:1")
    eq(h.remove(), true); eq(h.isActive(), false)
    eq(table.concat(log, ","), "apply:1,remove:removed")
    eq(E.has("burn", target), false); eq(E.count(), 0)
    eq(E.remove("burn", target), false)
    local none, err = E.apply("ghost", target)
    eq(none, nil); T.contains(err, "unknown effect")
    T.truthy(E.apply("burn", nil) == nil)
    -- string targets work too
    T.truthy(E.apply("burn", "player"))
    eq(E.has("burn", "player"), true)
    eq(E.clear("player"), 1)
end)

test("effects: stacking policies", function()
    local shared = effects.newShared()
    local m, Mod = newMod(T.tmpdir(), "St")
    local E = effects.forMod(m, { shared = shared }, Mod)
    local applied = 0
    E.define("stack", { stacking = "stack", maxStacks = 3, apply = function() applied = applied + 1 end })
    E.define("once", { stacking = "ignore", apply = function() end })
    E.define("swap", { stacking = "replace", apply = function() end, remove = function() end })
    local t = {}
    E.apply("stack", t); E.apply("stack", t, { stacks = 5 })
    eq(E.stacks("stack", t), 3); eq(applied, 2)
    E.apply("stack", t) -- already at max: no new apply
    eq(applied, 2)
    E.apply("once", t)
    local none, err = E.apply("once", t)
    eq(none, nil); eq(err, "already applied")
    local reasons = {}
    E.on("removed", function(info) reasons[#reasons + 1] = info.id end)
    E.apply("swap", t); E.apply("swap", t)
    eq(#reasons, 1, "replace removes the old instance first")
    eq(#E.active(t), 3)
end)

test("effects: duration expiry uses the owner's scheduler", function()
    local shared = effects.newShared()
    local q = scheduler()
    local m, Mod = newMod(T.tmpdir(), "Du")
    local E = effects.forMod(m, { shared = shared }, Mod, { schedule = q.schedule })
    local removed = {}
    E.define("slow", { duration = 1000, apply = function() end, remove = function(c) removed[#removed + 1] = c.reason end })
    local events = {}
    E.on("*", function(info, ev) events[#events + 1] = ev end)
    local t = {}
    E.apply("slow", t)
    q.advance(900); eq(E.has("slow", t), true)
    E.apply("slow", t) -- refresh restarts the timer
    q.advance(900); eq(E.has("slow", t), true, "refresh extended the effect")
    q.advance(200); eq(E.has("slow", t), false)
    eq(removed[1], "expired"); eq(table.concat(events, ","), "applied,applied,expired")
    T.contains(select(2, E.apply("slow", t, { duration = -1 })), "duration")
    -- a per-apply duration overrides the default
    E.apply("slow", t, { duration = 50 })
    q.advance(60); eq(E.has("slow", t), false)
end)

test("effects: another mod can apply a shared effect; disabling the owner cleans up", function()
    local shared = effects.newShared()
    local mA, ModA = newMod(T.tmpdir(), "Owner")
    local mB, ModB = newMod(T.tmpdir(), "User")
    local A = effects.forMod(mA, { shared = shared }, ModA)
    local B = effects.forMod(mB, { shared = shared }, ModB)
    local state = { on = false }
    A.define("shield", { apply = function() state.on = true end, remove = function() state.on = false end })
    eq(#B.list(), 1); eq(B.list()[1].own, false); eq(A.list()[1].own, true)
    eq(B.exists("Owner:shield"), true); eq(B.exists("shield"), false, "bare names are local to the caller")
    local target = {}
    local h = B.apply("Owner:shield", target)
    T.truthy(h); eq(state.on, true)
    eq(#B.active(target), 1)
    disable(mA)
    eq(state.on, false, "owner's remove callback ran")
    eq(B.has("Owner:shield", target), false)
    eq(#B.list(), 0)
    eq(h.isActive(), false)
    local none, err = B.apply("Owner:shield", target)
    eq(none, nil); T.contains(err, "unknown effect")
end)

test("effects: failing apply callback leaves nothing registered", function()
    local shared = effects.newShared()
    local m, Mod = newMod(T.tmpdir(), "Bad")
    local E = effects.forMod(m, { shared = shared }, Mod)
    E.define("boom", { apply = function() error("nope") end })
    local t = {}
    local h, err = E.apply("boom", t)
    eq(h, nil); T.contains(err, "apply callback failed")
    eq(E.has("boom", t), false); eq(E.count(), 0)
end)

------------------------------------------------------------------------ profiler

test("profiler: records only while enabled, keeps errors and ranks mods", function()
    local now = 0
    local p = profilerMod.new({ clock = function() return now end })
    local calls = 0
    local fn = p.wrap("A", "hook", "Foo:Bar", function(x) calls = calls + 1; now = now + 0.002; return x * 2 end)
    eq(fn(2), 4); eq(calls, 1)
    eq(#p.snapshot().mods, 0, "nothing is recorded while disabled")
    p.enable()
    eq(fn(3), 6)
    local slow = p.wrap("B", "timer", "tick", function() now = now + 0.010 end)
    slow(); slow()
    local bad = p.wrap("A", "key", "F6", function() now = now + 0.001; error("kaput") end)
    local ok, err = pcall(bad)
    eq(ok, false); T.contains(err, "kaput")
    local snap = p.snapshot()
    eq(snap.enabled, true); eq(snap.totalCalls, 4)
    eq(snap.mods[1].mod, "B"); eq(snap.mods[1].calls, 2)
    T.truthy(math.abs(snap.mods[1].totalMs - 20) < 1e-6)
    local a = snap.mods[2]
    eq(a.mod, "A"); eq(a.errors, 1); eq(a.calls, 2)
    eq(a.rows[1].label, "Foo:Bar")
    T.truthy(math.abs(a.rows[1].avgMs - 2) < 1e-6)
    local only = p.snapshot("A")
    eq(#only.mods, 1)
    local text = p.dashboard({ top = 1 })
    T.contains(text, "[ON]"); T.contains(text, "tick"); T.contains(text, "(all)")
    p.disable(); p.reset()
    T.contains(p.dashboard(), "(no samples)")
    eq(p.measure("A", "other", "x", function(a, b) return a + b end, 1, 2), 3)
end)

test("profiler: loader wrappers feed the shared profiler (hooks, timers, keys)", function()
    local shared = profilerMod.shared
    shared.reset(); shared.enable()
    local savedHook, savedDelay = rawget(_G, "RegisterHook"), rawget(_G, "ExecuteWithDelay")
    local pre
    _G.RegisterHook = function(_, a) pre = a; return 1 end
    _G.ExecuteWithDelay = function(_, fn) fn() end
    local hooks = require("api.hooks")
    local timerMod = require("api.timer")
    local m = { id = "ProfMod", cleanups = {}, enabled = true }
    local h = hooks.forMod(m, function() return true end)
    h.hook("/Script/Foo.Bar:Baz", function() end)
    pre({})
    local t = timerMod.forMod(m, function() return true end, {})
    t.after(1, function() end)
    shared.disable()
    local snap = shared.snapshot("ProfMod")
    _G.RegisterHook, _G.ExecuteWithDelay = savedHook, savedDelay
    shared.reset()
    eq(#snap.mods, 1)
    local kinds = {}
    for _, r in ipairs(snap.mods[1].rows) do kinds[r.kind] = true end
    T.truthy(kinds.hook, "hook callback timed"); T.truthy(kinds.timer, "timer callback timed")
end)

------------------------------------------------------------------------ conflicts

test("conflicts: inspect and report", function()
    local C = conflictsMod.new()
    C.claim("drink", 3001, "A"); C.claim("drink", 3001, "B"); C.claim("drink", 3002, "A")
    C.claim("rule", "NoWater", "B"); C.claim("rule", "NoWater", "C"); C.claim("rule", "NoWater", "A")
    local info = C.inspect("drink", 3001)
    eq(info.conflict, true); eq(#info.owners, 2); eq(info.owners[1].mod, "A")
    eq(C.inspect("drink", 3002).conflict, false)
    eq(C.inspect("drink", 999).conflict, false); eq(#C.inspect("drink", 999).owners, 0)
    local active = function(id) return id ~= "B" end
    local only = C.inspect("drink", 3001, active)
    eq(only.conflict, false, "inactive claimants do not count"); eq(#only.activeMods, 1)
    eq(only.owners[2].active, false)
    local r = C.report()
    eq(r.claims, 6); eq(#r.conflicts, 2)
    eq(r.kinds.drink.claims, 3); eq(r.kinds.drink.conflicts, 1); eq(r.kinds.rule.conflicts, 1)
    eq(r.mods.A.claims, 3); eq(r.mods.A.conflicts, 2)
    eq(r.mods.A.with.B, 2); eq(r.mods.A.with.C, 1)
    eq(#C.report(active).conflicts, 1)
    local text = conflictsMod.format(r)
    T.contains(text, "6 claim(s), 2 conflict(s)"); T.contains(text, "CONFLICT drink '3001': A, B")
end)

------------------------------------------------------------------------ profiles

test("profiles: save, diff, apply, strict, rename, delete persist in state.json", function()
    local dir = T.tmpdir()
    local path = dir .. "state.json"
    local s = stateMod.load(fs, path)
    local mods = {
        { id = "A", enabled = true, state = "loaded" },
        { id = "B", enabled = false, state = "disabled" },
        { id = "C", enabled = true, state = "loaded" },
    }
    local setCalls = {}
    local P = profilesMod.new({
        state = function() return s end,
        list = function() return mods end,
        setEnabled = function(id, v)
            setCalls[#setCalls + 1] = (v and "+" or "-") .. id
            for _, mm in ipairs(mods) do if mm.id == id then mm.enabled = v end end
            return { restartRequired = id == "C" }
        end,
        now = function() return 99 end,
    })
    T.truthy(P.save("clean"))
    eq(P.active(), "clean")
    local prof = P.get("clean")
    eq(prof.mods.A, true); eq(prof.mods.B, false); eq(prof.created, 99)
    T.truthy(P.save("hardcore", { only = { "A", "B" } }))
    eq(P.get("hardcore").mods.C, nil)
    T.contains(select(2, P.save("  bad")), "invalid")
    T.contains(select(2, P.save("")), "invalid")
    -- now change the live state and diff
    mods[2].enabled = true; mods[3].enabled = false
    local plan = P.diff("clean")
    eq(table.concat(plan.enable, ","), "C"); eq(table.concat(plan.disable, ","), "B"); eq(plan.unchanged, 1)
    local dry = P.apply("clean", { dryRun = true })
    eq(dry.dryRun, true); eq(#setCalls, 0)
    local res = P.apply("clean")
    eq(res.ok, true); eq(table.concat(setCalls, ","), "-B,+C", "disable runs before enable")
    eq(res.restartRequired, true); eq(table.concat(res.disabled, ","), "B")
    -- strict also switches off enabled mods the profile does not list
    mods[1].enabled = true
    mods[#mods + 1] = { id = "D", enabled = true, state = "loaded" }
    local strict = P.diff("hardcore", { strict = true })
    eq(table.concat(strict.disable, ","), "C,D", "C and D are unlisted enabled mods")
    -- profile naming a mod that is gone
    s.setProfile("old", { A = true, Gone = true }, 1)
    eq(table.concat(P.diff("old").missing, ","), "Gone")
    eq(P.diff("nope"), nil)
    -- persistence: reload state.json
    local s2 = stateMod.load(fs, path)
    eq(s2.profiles.clean.mods.C, true); eq(s2.activeProfile, "clean")
    local list = P.list()
    eq(#list, 3); eq(list[1].name, "clean"); eq(list[1].active, true)
    T.truthy(P.rename("hardcore", "hard"))
    T.contains(select(2, P.rename("hard", "clean")), "already exists")
    T.truthy(P.delete("hard")); eq(P.delete("hard"), false)
    local s3 = stateMod.load(fs, path)
    eq(s3.profiles.hard, nil); eq(s3.profiles.hardcore, nil)
end)

test("profiles: failures from setEnabled are reported per mod", function()
    local s = stateMod.load(fs, T.tmpdir() .. "state.json")
    local P = profilesMod.new({
        state = function() return s end,
        list = function() return { { id = "A", enabled = false, state = "disabled" } } end,
        setEnabled = function() return { restartRequired = false }, "unknown or invalid mod" end,
        now = function() return 1 end,
    })
    s.setProfile("p", { A = true }, 1)
    local res = P.apply("p")
    eq(res.ok, false); eq(res.failed[1].id, "A"); T.contains(res.failed[1].error, "unknown")
end)

test("profiles: failed state save preserves file, reports failure and retries", function()
    local dir = T.tmpdir()
    local path = dir .. "state.json"
    local sibling = dir .. "unrelated.txt"
    T.write(sibling, "unrelated-data")
    local s = stateMod.load(fs, path)
    s.setProfile("Base", { A = true, B = false }, 1)
    s.setProfile("Swap", { A = false, B = true }, 2)
    s.setActiveProfile("Base")
    T.truthy(s.save())
    local before = T.read(path)
    local mods = {
        { id = "A", enabled = true, state = "loaded" },
        { id = "B", enabled = false, state = "disabled" },
    }
    local calls = {}
    local P = profilesMod.new({
        state = function() return s end,
        list = function() return mods end,
        setEnabled = function(id, v)
            calls[#calls + 1] = (v and "+" or "-") .. id
            for _, mm in ipairs(mods) do if mm.id == id then mm.enabled = v end end
            return { restartRequired = false }
        end,
        now = function() return 3 end,
    })

    local res
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected profile close failure" }),
    }, function()
        res = P.apply("Swap")
    end)
    eq(res.ok, false)
    local stateFailure
    for _, failure in ipairs(res.failed) do
        if failure.id == "(state)" then stateFailure = failure end
    end
    T.truthy(stateFailure, "state save failure reported")
    T.contains(stateFailure.error, "injected profile close failure")
    eq(table.concat(calls, ","), "-A,+B")
    eq(T.read(path), before, "failed apply preserves previous state file")
    eq(s.dirty, true)
    eq(s.activeProfile, "Swap", "pending active profile retained")
    eq(s.profiles.Swap.mods.A, false)
    eq(s.profiles.Swap.mods.B, true)
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(path .. ".tmp"))

    -- retry without the fault saves the pending profile/active state
    local retry = P.apply("Swap")
    eq(retry.ok, true)
    eq(s.dirty, false)
    local fresh = stateMod.load(fs, path)
    eq(fresh.activeProfile, "Swap")
    eq(fresh.profiles.Swap.mods.A, false)
    eq(fresh.profiles.Swap.mods.B, true)
    eq(fresh.profiles.Base.mods.A, true)

    -- profile save failure returns nil, error and retries the pending profile
    local beforeSave = T.read(path)
    local saved, serr
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected profile close failure" }),
    }, function()
        saved, serr = P.save("Next")
    end)
    eq(saved, nil)
    T.contains(tostring(serr), "injected profile close failure")
    eq(T.read(path), beforeSave)
    eq(s.dirty, true)
    eq(s.profiles.Next.mods.A, false)
    eq(s.profiles.Next.mods.B, true)
    eq(T.read(sibling), "unrelated-data")
    local saved2, serr2 = P.save("Next")
    T.truthy(saved2, serr2)
    local fresh2 = stateMod.load(fs, path)
    eq(fresh2.activeProfile, "Next")
    eq(fresh2.profiles.Next.mods.A, false)
    eq(fresh2.profiles.Next.mods.B, true)
    eq(fresh2.profiles.Swap.mods.B, true)
end)

test("profiles: failed rename restores profile map, activation, dirty state and pending changes", function()
    local function fixture(onlySolo)
        local dir = T.tmpdir()
        local path = dir .. "state.json"
        local sibling = dir .. "unrelated.txt"
        T.write(sibling, "unrelated-data")
        local s = stateMod.load(fs, path)
        if onlySolo then
            s.setProfile("Base", { A = true }, 1)
        else
            s.setProfile("Base", { A = true, B = false }, 1)
            s.setProfile("Swap", { A = false, B = true }, 2)
        end
        s.setActiveProfile("Base")
        T.truthy(s.save())
        local mods = {
            { id = "A", enabled = true, state = "loaded" },
            { id = "B", enabled = false, state = "disabled" },
        }
        local P = profilesMod.new({
            state = function() return s end,
            list = function() return mods end,
            setEnabled = function(id, v)
                for _, mm in ipairs(mods) do if mm.id == id then mm.enabled = v end end
                return { restartRequired = false }
            end,
            now = function() return 5 end,
        })
        return dir, path, sibling, s, P
    end
    local function profileNames(s)
        local names = {}
        for name in pairs(s.profiles) do names[#names + 1] = name end
        table.sort(names)
        return table.concat(names, ",")
    end
    local function checkCase(c)
        local dir, path, sibling, s, P = fixture(false)
        local activeBefore = s.activeProfile
        local oldProfile = s.profiles[c.old]
        local otherName = c.old == "Swap" and "Base" or "Swap"
        local otherProfile = s.profiles[otherName]
        if c.predirty then
            s.setEnabled("UnrelatedPending", false)
            s.setGame("pending-version", "pending-build")
        end
        T.eq(s.dirty, c.predirty == true, c.name .. ": pre-op dirty state")
        local before = T.read(path)
        local ok, err, callOk = nil, nil, true
        if c.thrown then
            local origSave = s.save
            s.save = function() error(c.message) end
            callOk, ok, err = pcall(P.rename, c.old, c.next)
            s.save = origSave
        else
            faults.with({
                open = faults.open(path .. ".tmp", "wb", "close-error", { message = c.message }),
            }, function()
                ok, err = P.rename(c.old, c.next)
            end)
        end
        T.eq(callOk, true, c.name .. ": thrown save must be returned as failure")
        T.eq(ok, false, c.name .. ": rename must report failure")
        T.contains(tostring(err), c.message, c.name .. ": rename error text")
        T.eq(profileNames(s), "Base,Swap", c.name .. ": profile map restored")
        T.truthy(s.profiles[c.old] == oldProfile, c.name .. ": original profile identity retained")
        T.truthy(s.profiles[otherName] == otherProfile, c.name .. ": other profile identity retained")
        T.eq(s.profiles[c.next], nil, c.name .. ": failed target must not exist")
        T.eq(s.activeProfile, activeBefore, c.name .. ": active selection restored")
        T.eq(s.dirty, c.predirty == true, c.name .. ": dirty state restored")
        T.eq(T.read(path), before, c.name .. ": prior disk bytes retained")
        T.eq(#T.read(path) > 0, true)
        T.eq(T.read(sibling), "unrelated-data", c.name .. ": sibling intact")
        T.falsy(fs.exists(path .. ".tmp"), c.name .. ": failed temp removed")
        if c.predirty then
            T.eq(s.isEnabled("UnrelatedPending"), false, c.name .. ": pending enabled change retained")
            T.eq(s.game.version, "pending-version", c.name .. ": pending game change retained")
        end
        -- An unrelated save between failure and retry must not commit the failed rename.
        s.setEnabled("UnrelatedSave", false)
        s.setGame("saved-version", "saved-build")
        local unrelatedOk, unrelatedErr = s.save()
        T.truthy(unrelatedOk, tostring(unrelatedErr))
        local between = stateMod.load(fs, path)
        T.eq(profileNames(between), "Base,Swap", c.name .. ": unrelated save keeps profiles")
        T.eq(between.profiles[c.old].mods.B, oldProfile.mods.B, c.name .. ": unrelated save keeps old profile")
        T.eq(between.profiles[c.next], nil, c.name .. ": unrelated save must not commit rename")
        T.eq(between.activeProfile, activeBefore, c.name .. ": unrelated save keeps activation")
        T.eq(between.isEnabled("UnrelatedSave"), false, c.name .. ": unrelated pending change saved")
        T.eq(between.game.version, "saved-version", c.name .. ": unrelated game change saved")
        if c.predirty then
            T.eq(between.isEnabled("UnrelatedPending"), false, c.name .. ": earlier pending change saved")
        else
            -- Clean rollback must not invent the unrelated pending change.
            local marker = T.read(path)
            T.truthy(marker)
        end
        -- Retry the identical public operation without the fault.
        local rok, rerr = P.rename(c.old, c.next)
        T.truthy(rok, tostring(rerr))
        T.eq(s.dirty, false, c.name .. ": retry clears dirty")
        T.eq(profileNames(s), c.expectNames, c.name .. ": retry profile names")
        T.eq(s.profiles[c.newName or c.next] ~= nil, true)
        T.eq(s.activeProfile, c.expectActive, c.name .. ": retry activation")
        T.falsy(fs.exists(path .. ".tmp"), c.name .. ": retry temp removed")
        local fresh = stateMod.load(fs, path)
        local restarted = stateMod.load(fs, path)
        for _, check in ipairs({ fresh, restarted }) do
            T.eq(profileNames(check), c.expectNames, c.name .. ": persisted profile names")
            local moved = check.profiles[c.expectNewProfile]
            T.truthy(moved, c.name .. ": persisted renamed profile")
            T.eq(moved.mods.A, oldProfile.mods.A, c.name .. ": moved mod A")
            T.eq(moved.mods.B, oldProfile.mods.B, c.name .. ": moved mod B")
            T.eq(moved.created, oldProfile.created, c.name .. ": moved created")
            T.eq(check.profiles[otherName].mods.A, otherProfile.mods.A, c.name .. ": other profile A")
            T.eq(check.profiles[otherName].mods.B, otherProfile.mods.B, c.name .. ": other profile B")
            T.eq(check.activeProfile, c.expectActive, c.name .. ": persisted activation")
            T.eq(check.isEnabled("UnrelatedSave"), false, c.name .. ": persisted unrelated save flag")
            T.eq(check.isEnabled("UnrelatedPending"), not c.predirty, c.name .. ": persisted pending flag")
            T.eq(check.game.version, "saved-version", c.name .. ": persisted game change")
            T.falsy(fs.exists(path .. ".tmp"), c.name .. ": restarted temp absent")
        end
        T.eq(T.read(sibling), "unrelated-data", c.name .. ": sibling intact after retry")
        T.eq(P.active(), c.expectActive, c.name .. ": public active after retry")
    end

    checkCase({ name = "inactive returned clean", old = "Swap", next = "SwapRenamed", predirty = false, thrown = false,
        message = "injected rename failure 1", expectNames = "Base,SwapRenamed", expectNewProfile = "SwapRenamed", expectActive = "Base" })
    checkCase({ name = "active returned predirty", old = "Base", next = "BaseRenamed", predirty = true, thrown = false,
        message = "injected rename failure 2", expectNames = "BaseRenamed,Swap", expectNewProfile = "BaseRenamed", expectActive = "BaseRenamed" })
    checkCase({ name = "active thrown clean", old = "Base", next = "BaseThrown", predirty = false, thrown = true,
        message = "injected thrown rename failure 3", expectNames = "BaseThrown,Swap", expectNewProfile = "BaseThrown", expectActive = "BaseThrown" })
    checkCase({ name = "inactive thrown predirty", old = "Swap", next = "SwapThrown", predirty = true, thrown = true,
        message = "injected thrown rename failure 4", expectNames = "Base,SwapThrown", expectNewProfile = "SwapThrown", expectActive = "Base" })

    -- A pre-existing unsaved profile in memory is an unrelated pending change and must survive failure.
    local pendingDir, pendingPath, pendingSibling, pendingState, pendingP = fixture(false)
    pendingState.profiles.Unsaved = { mods = { A = true }, created = 9 }
    pendingState.dirty = true
    local pendingBefore = T.read(pendingPath)
    local pfok, pferr
    faults.with({
        open = faults.open(pendingPath .. ".tmp", "wb", "close-error", { message = "injected pending-profile failure" }),
    }, function() pfok, pferr = pendingP.rename("Base", "BasePending") end)
    T.eq(pfok, false); T.contains(tostring(pferr), "injected pending-profile failure")
    T.eq(profileNames(pendingState), "Base,Swap,Unsaved")
    T.truthy(pendingState.profiles.Unsaved.mods.A == true)
    T.eq(pendingState.activeProfile, "Base"); T.eq(pendingState.dirty, true)
    T.eq(pendingState.profiles.BasePending, nil); T.eq(T.read(pendingPath), pendingBefore)
    T.truthy(pendingState.save())
    local pendingReloaded = stateMod.load(fs, pendingPath)
    T.truthy(pendingReloaded.profiles.Unsaved); T.eq(pendingReloaded.profiles.Unsaved.mods.A, true)
    T.truthy(pendingReloaded.profiles.Base); T.eq(pendingReloaded.profiles.BasePending, nil)
    T.eq(pendingReloaded.activeProfile, "Base")
    T.eq(T.read(pendingSibling), "unrelated-data")

    -- Validation, collisions and same-name renames keep their existing behavior.
    local dir, path, sibling, s, P = fixture(false)
    local before = T.read(path)
    local cok, cerr = P.rename("Base", "Swap")
    T.eq(cok, false); T.contains(tostring(cerr), "already exists")
    T.eq(profileNames(s), "Base,Swap"); T.eq(s.activeProfile, "Base"); T.eq(s.dirty, false)
    T.eq(T.read(path), before)
    local iok, ierr = P.rename("Base", "  invalid")
    T.eq(iok, false); T.contains(tostring(ierr), "invalid profile name")
    T.eq(profileNames(s), "Base,Swap"); T.eq(s.dirty, false); T.eq(T.read(path), before)
    local uok, uerr = P.rename("Missing", "New")
    T.eq(uok, false); T.contains(tostring(uerr), "unknown profile")
    T.eq(T.read(path), before)
    T.truthy(P.rename("Base", "Base"))
    T.eq(profileNames(s), "Base,Swap"); T.eq(s.activeProfile, "Base"); T.eq(s.dirty, false)
    T.eq(T.read(path), before, "no-op same-name rename does not rewrite bytes")
    s.setEnabled("Pending", false)
    before = T.read(path)
    local sok, serr
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected same-name failure" }),
    }, function()
        sok, serr = P.rename("Base", "Base")
    end)
    T.eq(sok, false); T.contains(tostring(serr), "injected same-name failure")
    T.eq(profileNames(s), "Base,Swap"); T.eq(s.activeProfile, "Base"); T.eq(s.dirty, true)
    T.eq(s.isEnabled("Pending"), false); T.eq(T.read(path), before)
    T.truthy(P.rename("Base", "Base")); T.eq(s.dirty, false)
    local fresh = stateMod.load(fs, path)
    T.eq(fresh.isEnabled("Pending"), false); T.eq(fresh.profiles.Base.mods.A, true)
end)

test("profiles: failed delete restores profile map, activation, dirty state and pending changes", function()
    local function fixture(solo)
        local dir = T.tmpdir()
        local path = dir .. "state.json"
        local sibling = dir .. "unrelated.txt"
        T.write(sibling, "unrelated-data")
        local s = stateMod.load(fs, path)
        if solo then
            s.setProfile("Solo", { A = true, B = false }, 7)
            s.setActiveProfile("Solo")
        else
            s.setProfile("Base", { A = true, B = false }, 1)
            s.setProfile("Other", { A = false, B = true }, 2)
            s.setProfile("Side", { A = true, C = true }, 3)
            s.setActiveProfile("Base")
        end
        T.truthy(s.save())
        local mods = {
            { id = "A", enabled = true, state = "loaded" },
            { id = "B", enabled = false, state = "disabled" },
        }
        local P = profilesMod.new({
            state = function() return s end,
            list = function() return mods end,
            setEnabled = function(id, v)
                for _, mm in ipairs(mods) do if mm.id == id then mm.enabled = v end end
                return { restartRequired = false }
            end,
            now = function() return 5 end,
        })
        return dir, path, sibling, s, P
    end
    local function profileNames(s)
        local names = {}
        for name in pairs(s.profiles) do names[#names + 1] = name end
        table.sort(names)
        return table.concat(names, ",")
    end
    local function checkCase(c)
        local dir, path, sibling, s, P = fixture(c.solo == true)
        local activeBefore = s.activeProfile or ""
        local victim = s.profiles[c.victim]
        local beforeNames = profileNames(s)
        local otherName = c.other
        local otherProfile = otherName and s.profiles[otherName] or nil
        if c.predirty then
            s.setEnabled("UnrelatedPending", false)
            s.setGame("pending-version", "pending-build")
        end
        T.eq(s.dirty, c.predirty == true, c.name .. ": pre-op dirty state")
        local before = T.read(path)
        local ok, err, callOk = nil, nil, true
        if c.thrown then
            local origSave = s.save
            s.save = function() error(c.message) end
            callOk, ok, err = pcall(P.delete, c.victim)
            s.save = origSave
        else
            faults.with({
                open = faults.open(path .. ".tmp", "wb", "close-error", { message = c.message }),
            }, function()
                ok, err = P.delete(c.victim)
            end)
        end
        T.eq(callOk, true, c.name .. ": thrown save must be returned as failure")
        T.eq(ok, false, c.name .. ": delete must report failure")
        T.contains(tostring(err), c.message, c.name .. ": delete error text")
        T.eq(profileNames(s), beforeNames, c.name .. ": profile map restored")
        T.truthy(s.profiles[c.victim] == victim, c.name .. ": deleted profile identity restored")
        if otherName then
            T.truthy(s.profiles[otherName] == otherProfile, c.name .. ": other profile identity retained")
        end
        T.eq(s.activeProfile, c.activeBefore, c.name .. ": active selection restored")
        T.eq(s.dirty, c.predirty == true, c.name .. ": dirty state restored")
        T.eq(T.read(path), before, c.name .. ": prior disk bytes retained")
        T.eq(T.read(sibling), "unrelated-data", c.name .. ": sibling intact")
        T.falsy(fs.exists(path .. ".tmp"), c.name .. ": failed temp removed")
        if c.predirty then
            T.eq(s.isEnabled("UnrelatedPending"), false, c.name .. ": pending enabled change retained")
            T.eq(s.game.version, "pending-version", c.name .. ": pending game change retained")
        end
        -- An unrelated save between failure and retry must not commit the failed deletion.
        s.setEnabled("UnrelatedSave", false)
        s.setGame("saved-version", "saved-build")
        local unrelatedOk, unrelatedErr = s.save()
        T.truthy(unrelatedOk, tostring(unrelatedErr))
        local between = stateMod.load(fs, path)
        T.eq(profileNames(between), c.expectBeforeNames or beforeNames, c.name .. ": unrelated save keeps profile")
        T.eq(between.profiles[c.victim] ~= nil, true, c.name .. ": unrelated save keeps victim")
        T.eq(between.profiles[c.victim].mods.A, victim.mods.A, c.name .. ": unrelated save keeps victim mods")
        T.eq(between.activeProfile, c.activeBefore, c.name .. ": unrelated save keeps activation")
        T.eq(between.isEnabled("UnrelatedSave"), false, c.name .. ": unrelated pending change saved")
        T.eq(between.game.version, "saved-version", c.name .. ": unrelated game change saved")
        if c.predirty then
            T.eq(between.isEnabled("UnrelatedPending"), false, c.name .. ": earlier pending change saved")
        end
        -- Retry the identical public operation without the fault.
        local rok, rerr = P.delete(c.victim)
        T.eq(rok, true, tostring(rerr))
        T.eq(s.dirty, false, c.name .. ": retry clears dirty")
        T.eq(s.profiles[c.victim], nil, c.name .. ": retry removes victim")
        T.eq(profileNames(s), c.expectNames, c.name .. ": retry profile names")
        T.eq(s.activeProfile or "", c.expectActive, c.name .. ": retry activation")
        T.falsy(fs.exists(path .. ".tmp"), c.name .. ": retry temp removed")
        local fresh = stateMod.load(fs, path)
        local restarted = stateMod.load(fs, path)
        for _, check in ipairs({ fresh, restarted }) do
            T.eq(profileNames(check), c.expectNames, c.name .. ": persisted profile names")
            T.eq(check.profiles[c.victim], nil, c.name .. ": persisted victim absent")
            T.eq(check.activeProfile or "", c.expectActive, c.name .. ": persisted activation")
            if otherName then
                T.eq(check.profiles[otherName].mods.A, otherProfile.mods.A, c.name .. ": other profile A")
                T.eq(check.profiles[otherName].mods.B, otherProfile.mods.B, c.name .. ": other profile B")
            end
            T.eq(check.isEnabled("UnrelatedSave"), false, c.name .. ": persisted unrelated save flag")
            T.eq(check.isEnabled("UnrelatedPending"), not c.predirty, c.name .. ": persisted pending flag")
            T.eq(check.game.version, "saved-version", c.name .. ": persisted game change")
            T.falsy(fs.exists(path .. ".tmp"), c.name .. ": restarted temp absent")
        end
        T.eq(T.read(sibling), "unrelated-data", c.name .. ": sibling intact after retry")
        T.eq(P.active() or "", c.expectActive, c.name .. ": public active after retry")
    end

    checkCase({ name = "inactive returned clean", victim = "Other", other = "Base", predirty = false, thrown = false,
        activeBefore = "Base", expectBeforeNames = "Base,Other,Side", expectNames = "Base,Side", expectActive = "Base",
        message = "injected delete failure 1" })
    checkCase({ name = "active returned predirty", victim = "Base", other = "Other", predirty = true, thrown = false,
        activeBefore = "Base", expectBeforeNames = "Base,Other,Side", expectNames = "Other,Side", expectActive = "",
        message = "injected delete failure 2" })
    checkCase({ name = "inactive thrown clean", victim = "Other", other = "Base", predirty = false, thrown = true,
        activeBefore = "Base", expectBeforeNames = "Base,Other,Side", expectNames = "Base,Side", expectActive = "Base",
        message = "injected thrown delete failure 3" })
    checkCase({ name = "active thrown predirty", victim = "Base", other = "Other", predirty = true, thrown = true,
        activeBefore = "Base", expectBeforeNames = "Base,Other,Side", expectNames = "Other,Side", expectActive = "",
        message = "injected thrown delete failure 4" })
    checkCase({ name = "last profile returned predirty", victim = "Solo", other = nil, predirty = true, thrown = false,
        solo = true, activeBefore = "Solo", expectBeforeNames = "Solo", expectNames = "", expectActive = "",
        message = "injected delete failure 5" })
    checkCase({ name = "last profile thrown clean", victim = "Solo", other = nil, predirty = false, thrown = true,
        solo = true, activeBefore = "Solo", expectBeforeNames = "Solo", expectNames = "", expectActive = "",
        message = "injected thrown delete failure 6" })

    -- Unknown profile deletion keeps its public error shape without touching state.
    local dir, path, sibling, s, P = fixture(false)
    local before = T.read(path)
    local uok, uerr = P.delete("Missing")
    T.eq(uok, false); T.contains(tostring(uerr), "unknown profile")
    T.eq(profileNames(s), "Base,Other,Side"); T.eq(s.activeProfile, "Base"); T.eq(s.dirty, false)
    T.eq(T.read(path), before)
end)

------------------------------------------------------------------------ registry integration

local function loaderPaths(base)
    local loader = base .. "Loader/"
    return { config = loader .. "config/", state = loader .. "config/state.json", savebackup = loader .. "savebackup/" }
end

local function addMod(env, id, lua)
    T.write(env.root .. id .. "/mod.json", assert(json.encode({ format = 1, id = id, name = id, version = "1.0", api = "^1.4.0", lua = "main.lua" })))
    T.write(env.root .. id .. "/main.lua", lua)
end

test("registry: failed profile rename and delete preserve public profiles and retry after restart", function()
    local base = T.tmpdir()
    local env = { root = base .. "Mods/", paths = loaderPaths(base) }
    env.R = Registry.new({ modsRoot = env.root, pakDir = base .. "Paks/~mods/", paths = env.paths })
    addMod(env, "Alpha", "return true")
    addMod(env, "Beta", "return true")
    addMod(env, "Gamma", "return true")
    env.R.boot()
    local P = env.R.profiles()
    local statePath = env.paths.state
    local sibling = env.root .. "Alpha/keep.txt"
    T.write(sibling, "unrelated-data")
    T.truthy(P.save("Base"))
    local saved = env.R.setEnabled("Gamma", false)
    eq(type(saved), "table")
    T.truthy(P.save("Other"))
    local enabledAgain = env.R.setEnabled("Gamma", true)
    eq(type(enabledAgain), "table")

    -- Failed rename reports an error and leaves the public profile and activation untouched.
    local before = T.read(statePath)
    local ok, err
    faults.with({
        open = faults.open(statePath .. ".tmp", "wb", "close-error", { message = "injected registry rename failure" }),
    }, function() ok, err = P.rename("Base", "Renamed") end)
    eq(ok, false); T.contains(tostring(err), "injected registry rename failure")
    T.truthy(P.get("Base")); eq(P.get("Renamed"), nil); eq(P.active(), "Other")
    eq(P.get("Base").mods.Gamma, true)
    eq(env.R.get("Gamma").enabled, true)
    eq(T.read(statePath), before, "failed registry rename preserves disk bytes")

    -- An unrelated public save between failure and retry must not commit the failed rename.
    local res, uerr = env.R.setEnabled("Gamma", false)
    eq(type(res), "table"); eq(uerr, nil)
    local disk = stateMod.load(fs, statePath)
    T.truthy(disk.profiles.Base); eq(disk.profiles.Renamed, nil); eq(disk.activeProfile, "Other")
    eq(disk.isEnabled("Gamma"), false)

    T.truthy(P.rename("Base", "Renamed"))
    eq(P.get("Base"), nil); T.truthy(P.get("Renamed")); eq(P.active(), "Other")
    eq(P.get("Renamed").mods.Gamma, true)

    -- Failed deletion of the active profile leaves it public and active.
    before = T.read(statePath)
    local dok, derr
    faults.with({
        open = faults.open(statePath .. ".tmp", "wb", "close-error", { message = "injected registry delete failure" }),
    }, function() dok, derr = P.delete("Other") end)
    eq(dok, false); T.contains(tostring(derr), "injected registry delete failure")
    T.truthy(P.get("Other")); eq(P.active(), "Other")
    eq(P.get("Other").mods.Gamma, false)
    eq(T.read(statePath), before, "failed registry delete preserves disk bytes")

    -- An unrelated public save between failure and retry must not commit the failed deletion.
    local r2, u2 = env.R.setEnabled("Gamma", true)
    eq(type(r2), "table"); eq(u2, nil)
    local disk2 = stateMod.load(fs, statePath)
    T.truthy(disk2.profiles.Other); eq(disk2.activeProfile, "Other")
    eq(disk2.isEnabled("Gamma"), true)

    T.truthy(P.delete("Other"))
    eq(P.get("Other"), nil); eq(P.active(), nil)
    eq(P.get("Renamed").mods.Gamma, true)

    -- A fresh registry on the same disposable files observes the retried operations.
    local R2 = Registry.new({ modsRoot = env.root, pakDir = base .. "Paks/~mods/", paths = env.paths })
    R2.boot()
    local P2 = R2.profiles()
    eq(P2.active(), nil)
    eq(P2.get("Other"), nil)
    T.truthy(P2.get("Renamed"))
    eq(P2.get("Renamed").mods.Gamma, true)
    eq(P2.get("Renamed").mods.Alpha, true)
    eq(R2.get("Gamma").enabled, true)
    eq(R2.get("Alpha").state, "loaded")
    eq(T.read(sibling), "unrelated-data")
end)

test("registry: Mod.loader sees mods, conflicts and applies profiles; shared effects follow enable state", function()
    local base = T.tmpdir()
    local env = { root = base .. "Mods/", paths = loaderPaths(base) }
    env.R = Registry.new({ modsRoot = env.root, pakDir = base .. "Paks/~mods/", paths = env.paths })
    addMod(env, "Alpha", [[
        Mod.effects.define("glow", { apply = function(c) GLOW = (GLOW or 0) + 1 end, remove = function() GLOW = (GLOW or 0) - 1 end })
        SEEDED = Mod.random.seed("alpha")
        FIRST = Mod.random.int(1, 1000)
        Mod.counters.define("seen")
        Mod.trophies.add({ id = "seen3", name = "Seen 3", counter = "seen", goal = 3 })
        Mod.counters.add("seen", 3)
        UNLOCKED = Mod.trophies.isUnlocked("seen3")
    ]])
    addMod(env, "Beta", [[
        BETA_APPLIED = Mod.effects.apply("Alpha:glow", "hero") ~= nil
        BETA_LOADER = Mod.loader ~= nil
    ]])
    env.R.boot()
    eq(env.R.get("Alpha").state, "loaded", "Alpha: " .. tostring(env.R.get("Alpha").error))
    local L = require("api.loader").forMod({ id = "LoaderTool", enabled = true }, { shared = { registry = env.R } }, {})
    T.truthy(L.get("Alpha")); eq(L.get("Missing"), nil)
    T.truthy(type(L.conflicts()) == "table")
    T.truthy(L.inspectConflict("drink", 3001) ~= nil)
    eq(env.R.get("Beta").state, "loaded", "Beta: " .. tostring(env.R.get("Beta").error))
    -- both mods claim the same drink id through the shared registry
    local c = env.R.conflicts()
    c.claim("drink", 3001, "Alpha"); c.claim("drink", 3001, "Beta")
    local report = env.R.conflictReport()
    eq(#report.conflicts, 1); eq(report.conflicts[1].id, "3001")
    eq(env.R.inspectConflict("drink", 3001).conflict, true)
    T.contains(env.R.get("Alpha").warnings[1], "drink '3001'")
    -- profiles through the registry
    local P = env.R.profiles()
    T.truthy(P.save("both"))
    local res = env.R.setEnabled("Beta", false)
    eq(env.R.inspectConflict("drink", 3001).conflict, false, "disabled mods stop counting")
    eq(env.R.get("Beta").enabled, false)
    local plan = P.diff("both")
    eq(table.concat(plan.enable, ","), "Beta")
    local applied = P.apply("both")
    eq(applied.ok, true); eq(env.R.get("Beta").enabled, true)
    -- the saved profile survives a new registry on the same state.json
    local R2 = Registry.new({ modsRoot = env.root, pakDir = base .. "Paks/~mods/", paths = env.paths })
    R2.boot()
    eq(R2.profiles().active(), "both"); eq(#R2.profiles().list(), 1)
    local _ = res
end)

test("registry: Mod.* new APIs are attached and isolated per mod", function()
    local base = T.tmpdir()
    local env = { root = base .. "Mods/", paths = loaderPaths(base) }
    env.R = Registry.new({ modsRoot = env.root, pakDir = base .. "Paks/~mods/", paths = env.paths })
    addMod(env, "Api", [[
        API = {}
        for _, name in ipairs({ "random", "counters", "effects", "loader", "input", "trophies", "debug" }) do
            API[name] = type(Mod[name]) == "table"
        end
        API.profiler = type(Mod.debug.profiler.dashboard) == "function"
        API.conflictsText = type(Mod.loader.conflictText()) == "string"
        API.mods = #Mod.loader.mods()
        API.dash = Mod.debug.profiler.dashboard()
    ]])
    env.R.boot()
    eq(env.R.get("Api").state, "loaded", tostring(env.R.get("Api").error))
end)

------------------------------------------------------------------------ Mod.input

test("input: type mapping, gamepad name and Steam Deck detection", function()
    eq(inputMod.normalizeType(0), "keyboard"); eq(inputMod.normalizeType(1), "gamepad"); eq(inputMod.normalizeType(2), "touch")
    eq(inputMod.normalizeType("ECommonInputType::Gamepad"), "gamepad")
    eq(inputMod.normalizeType("MouseAndKeyboard"), "keyboard"); eq(inputMod.normalizeType(7), nil)
    local deck, ev = inputMod.detectSteamDeck(function(k) return ({ SteamDeck = "1" })[k] end, nil)
    eq(deck, true); eq(ev[1], "SteamDeck=1")
    eq((inputMod.detectSteamDeck(function() return nil end, "XInput")), false)
    eq((inputMod.detectSteamDeck(function() return nil end, "Steam Deck Controller")), true)

    local kind, padName = 0, "XInput"
    local sub = {
        IsValid = function() return true end, GetName = function() return "CommonInputSubsystem_0" end,
        GetCurrentInputType = function() return kind end,
        GetCurrentGamepadName = function() return padName end,
    }
    local m, Mod = newMod(T.tmpdir(), "In")
    local q = scheduler()
    local binds = {}
    Mod.keys = { bind = function(key, fn)
        binds[#binds + 1] = key
        return { unbind = function() binds[#binds] = nil end }
    end }
    local I = inputMod.forMod(m, {}, Mod, { find = function() return sub end, env = function() return nil end, schedule = q.schedule })
    eq(I.type(), "keyboard"); eq(I.isGamepad(), false); eq(I.gamepadName(), "XInput")
    kind = 1
    eq(I.type(), "gamepad"); eq(I.isGamepad(), true)
    eq(I.isSteamDeck(), false)
    local info = I.info(); eq(info.type, "gamepad"); eq(info.steamDeck, false)
    padName = "None"; eq(I.gamepadName(), nil)
    -- change notifications (polling only while subscribed)
    local changes = {}
    local off = I.onChange(function(new, old) changes[#changes + 1] = tostring(old) .. ">" .. new end)
    kind = 0; q.advance(500)
    kind = 1; q.advance(500)
    eq(table.concat(changes, ","), "gamepad>keyboard,keyboard>gamepad")
    off(); q.advance(500); q.advance(500)
    eq(#changes, 2); eq(#q.items, 0, "poller stops when nobody listens")
    -- actions bind both keys and offer a label per input type
    local h = I.bindAction("menu", { key = "F6", altKey = "F7", label = { keyboard = "F6", gamepad = "Y" } }, function() end)
    eq(table.concat(h.keys, ","), "F6,F7"); eq(#binds, 2)
    kind = 1; eq(I.hint("menu"), "Y")
    kind = 0; eq(I.hint("menu"), "F6")
    T.contains(select(2, I.bindAction("menu", { key = "F8" }, function() end)), "already bound")
    eq(#I.actions(), 1)
    eq(h.unbind(), true); eq(#I.actions(), 0)
    eq(I.hint("menu"), nil)
    -- no subsystem yet (before the title screen)
    local early = inputMod.forMod(m, {}, Mod, { find = function() return nil end })
    local t, err = early.type()
    eq(t, nil); T.contains(err, "not available")
    eq(early.gamepadName(), nil)
end)

test("ownership: unused defers do not report failures", function()
    local m = { id = "O", cleanups = {} }
    ownership.defer(m, "x", function() end)
    eq(m.cleanups[1](), true)
end)

------------------------------------------------------------------------ Mod.debug.inspector

test("inspector: find, snapshot, diff, watch and teardown", function()
    local inspectorMod = require("core.inspector")
    local fakeObj = {
        Score = 10,
        Nested = { Level = 2 },
        IsValid = function() return true end,
        GetName = function() return "BP_Hero_1" end,
        GetFullName = function() return "BP_Hero_C /Game/Maps/Main.Main:BP_Hero_1" end,
        GetClass = function() return { GetName = function() return "BP_Hero_C" end } end,
    }
    local fakeCDO = {
        IsValid = function() return true end,
        GetName = function() return "Default__BP_Hero_C" end,
        GetFullName = function() return "BP_Hero_C /Game/BP_Hero.Default__BP_Hero_C" end,
        GetClass = function() return { GetName = function() return "BP_Hero_C" end } end,
    }
    local fakeDebug = {
        inspect = function(o, depth)
            return "BP_Hero_C /Game/Maps/Main.Main:BP_Hero_1\n  Score (IntProperty @0x10) = " .. tostring(o.Score) .. "\n  Alive (BoolProperty @0x14) = true\n"
        end,
        functions = function() return { "Tick", "AddScore", "Reset" } end,
    }
    local q = scheduler()
    local m, Mod = newMod(T.tmpdir(), "Insp")
    local insp = inspectorMod.forMod(m, {}, Mod, fakeDebug, {
        findAll = function(cls) return cls == "BP_Hero_C" and { fakeCDO, fakeObj } or {} end,
        staticFind = function(p) return p == "/Game/Hero" and fakeObj or nil end,
        schedule = q.schedule,
    })

    local found = insp.find("BP_Hero_C")
    eq(#found, 1, "CDO excluded by default")
    eq(found[1].name, "BP_Hero_1")
    eq(found[1].class, "BP_Hero_C")
    eq(#insp.find("BP_Hero_C", { includeCDO = true }), 2)
    eq(#insp.find("/Game/Hero"), 1)
    eq(#insp.find("BP_Hero_C", { filter = "nomatch" }), 0)

    local snap1 = insp.snapshot(fakeObj, { depth = 1 })
    eq(snap1.valid, true)
    eq(snap1.class, "BP_Hero_C")
    eq(#snap1.properties, 2)
    eq(snap1.properties[1].name, "Score")
    eq(snap1.properties[1].value, "10")
    eq(#snap1.functions, 3)
    eq(snap1.functions[1], "AddScore")

    fakeObj.Score = 25
    local snap2 = insp.snapshot(fakeObj, { depth = 1 })
    local d = insp.diff(snap1, snap2)
    eq(#d.changed, 1)
    eq(d.changed[1].name, "Score")
    eq(d.changed[1].before, "10")
    eq(d.changed[1].after, "25")
    eq(#d.added, 0); eq(#d.removed, 0)

    -- readPath supports dotted paths
    eq(insp.readPath(fakeObj, "Nested.Level"), 2)

    -- watch detects changes on poll / timer ticks and stops on teardown
    local seen = {}
    local w = insp.watch(fakeObj, { "Score", "Nested.Level" }, {
        intervalMs = 200,
        onChange = function(changes) seen[#seen + 1] = changes end,
    })
    T.truthy(w and w.isActive())
    q.advance(200); eq(#seen, 0)
    fakeObj.Score = 30
    fakeObj.Nested.Level = 3
    q.advance(200); eq(#seen, 1); eq(#seen[1], 2)
    disable(m)
    eq(w.isActive(), false, "watch stops on mod disable")
    fakeObj.Score = 99
    q.advance(200); eq(#seen, 1)
end)

test("inspector: show renders native InspectObject property lines, replaces panels, and hides cleanly", function()
    local inspectorMod = require("core.inspector")
    local nativeText = "BP_PlayerController_MainGame_C /Game/Bacchus/Maps/Bar.Bar.PersistentLevel.BP_PlayerController_MainGame_C_1\n"
        .. "  PlayerCameraManager              ObjectProperty     @0x02a8 = Object(class=BP_PlayerCameraManager_C, name=PlayerCameraManager)\n"
        .. "  bShowMouseCursor                 BoolProperty       @0x02bc = true\n"
        .. "  InputYawScale                    FloatProperty      @0x02d0 = 2.5\n"
        .. "  DebugText                        StrProperty        @0x02d8 = Str(\"a=b c\")\n"
    local parsed = inspectorMod.parseInspectText(nativeText)
    eq(#parsed, 4)
    eq(parsed[1].name, "PlayerCameraManager")
    eq(parsed[1].kind, "ObjectProperty")
    T.contains(parsed[1].value, "BP_PlayerCameraManager_C")
    eq(parsed[2].name, "bShowMouseCursor"); eq(parsed[2].value, "true")
    eq(parsed[4].name, "DebugText"); eq(parsed[4].value, "Str(\"a=b c\")")
    local filtered = inspectorMod.parseInspectText(nativeText, "block")
    eq(#filtered, 0)
    eq(#inspectorMod.parseInspectText(nativeText, "mouse"), 1)
    eq(#inspectorMod.parseInspectText(nativeText, "a=b"), 1)
    eq(#inspectorMod.parseInspectText("Header\n  (no properties)\n"), 0)
    local legacy = inspectorMod.parseInspectText("Header\n  Score (IntProperty @0x10) = 10\n  Flag: yes\n")
    eq(#legacy, 2); eq(legacy[1].value, "10"); eq(legacy[2].name, "Flag")

    local fakeObj = {
        IsValid = function() return true end,
        GetName = function() return "BP_PlayerController_MainGame_C" end,
        GetFullName = function() return "BP_PlayerController_MainGame_C /Game/Bacchus/Maps/Bar.Bar.PersistentLevel.BP_PlayerController_MainGame_C_1" end,
        GetClass = function() return { GetName = function() return "BP_PlayerController_MainGame_C" end } end,
    }
    local panels = {}
    local Mod = {
        ui = {
            panel = function(opts)
                local p = { opts = opts, texts = {}, buttons = {}, destroyed = 0 }
                function p:text(s) self.texts[#self.texts + 1] = tostring(s); return self end
                function p:button(label, fn) self.buttons[#self.buttons + 1] = { label = label, fn = fn }; return self end
                function p:destroy() self.destroyed = self.destroyed + 1 end
                panels[#panels + 1] = p
                return p
            end,
        },
    }
    local m = { id = "Insp", dir = "/tmp/", enabled = true, cleanups = {} }
    local inspectCalls = {}
    local debugApi = {
        inspect = function(obj, depth)
            inspectCalls[#inspectCalls + 1] = { obj = obj, depth = depth }
            if obj == fakeObj then return nativeText end
            return "Empty_C /Game/Empty.Empty\n  (no properties)\n"
        end,
        functions = function() return {} end,
    }
    local insp = inspectorMod.forMod(m, {}, Mod, debugApi, {
        findAll = function(cls) return cls == "PlayerController" and { fakeObj } or {} end,
        staticFind = function() return nil end,
        schedule = function() return nil end,
    })
    local p, err = insp.show("PlayerController", { maxRows = 2 })
    T.truthy(p); eq(err, nil)
    eq(#panels, 1)
    eq(p.opts.title, "Inspector: BP_PlayerController_MainGame_C")
    eq(inspectCalls[1].depth, 1)
    T.contains(p.texts[1], "BP_PlayerController_MainGame_C /Game/Bacchus")
    T.contains(p.texts[2], "PlayerCameraManager"); T.contains(p.texts[2], "ObjectProperty")
    T.contains(p.texts[3], "bShowMouseCursor"); T.contains(p.texts[3], "true")
    eq(#p.texts, 3, "maxRows caps property rows")
    for _, line in ipairs(p.texts) do
        T.falsy(line == "(no properties)", "placeholder must not replace real properties")
    end
    T.truthy(#p.buttons >= 2)

    -- repeated show replaces and destroys the previous panel; refresh button reopens
    local p2, err2 = insp.show(fakeObj, { maxRows = 4 })
    T.truthy(p2); eq(err2, nil)
    eq(#panels, 2); eq(panels[1].destroyed, 1)
    eq(#p2.texts, 5)
    T.contains(p2.texts[5], "DebugText")
    local refresh = p2.buttons[1]
    eq(refresh.label, "Refresh")
    refresh.fn()
    eq(#panels, 3); eq(panels[2].destroyed, 1)

    -- zero properties still receives exactly the placeholder, and hide destroys/reports once
    local emptyObj = { IsValid = function() return true end,
        GetName = function() return "Empty" end,
        GetFullName = function() return "Empty /Game/Empty.Empty" end,
        GetClass = function() return { GetName = function() return "Empty_C" end } end }
    local p3 = insp.show(emptyObj)
    T.truthy(p3)
    eq(#panels, 4); eq(panels[3].destroyed, 1)
    local hasPlaceholder = false
    for _, line in ipairs(p3.texts) do if line == "(no properties)" then hasPlaceholder = true end end
    T.truthy(hasPlaceholder)
    T.truthy(insp.hide())
    eq(p3.destroyed, 1)
    eq(insp.hide(), false)
    local missing, missingErr = insp.show("/Does/Not/Exist")
    eq(missing, nil); T.contains(missingErr, "no matching")
    require("core.ownership").drain(m.cleanups)
end)

------------------------------------------------------------------------ H62 profile apply results

local function h62Saves(target, failCalls, message)
    local count = 0
    local fail = faults.open(target, "wb", "close-error", { message = message or "injected state save failure" })
    return function(original)
        local wrapped = fail(original)
        return function(path, mode, ...)
            if path == target and mode == "wb" then
                count = count + 1
                if failCalls == true or (type(failCalls) == "table" and failCalls[count]) then
                    return wrapped(path, mode, ...)
                end
            end
            return original(path, mode, ...)
        end
    end
end

local function h62Boot(ids, stateData, luaMap, manifestMap)
    local base = T.tmpdir()
    local env = { base = base, root = base .. "Mods/", paths = loaderPaths(base) }
    env.statePath = env.paths.state
    env.sibling = base .. "unrelated.txt"
    T.write(env.sibling, "unrelated-data")
    T.write(env.statePath, json.encode(stateData or { enabled = {}, order = {} }))
    env.R = Registry.new({ modsRoot = env.root, pakDir = base .. "Paks/~mods/", paths = env.paths })
    for _, id in ipairs(ids or {}) do
        local lua = (luaMap and luaMap[id]) or "package.loaded.__H62_LOADS=(package.loaded.__H62_LOADS or 0)+1\nreturn true"
        addMod(env, id, lua)
        local extra = manifestMap and manifestMap[id]
        if extra then
            local doc = { format = 1, id = id, name = id, version = "1.0", api = "^1.4.0", lua = "main.lua" }
            for k, v in pairs(extra) do doc[k] = v end
            T.write(env.root .. id .. "/mod.json", assert(json.encode(doc)))
        end
    end
    package.loaded.__H62_LOADS = 0
    env.R.boot()
    env.P = env.R.profiles()
    return env
end

local function h62ById(list, id)
    for _, item in ipairs(list or {}) do if item.id == id then return item end end
end

local function h62Ids(list)
    local out = {}
    for _, item in ipairs(list or {}) do out[#out + 1] = item.id end
    return table.concat(out, ",")
end

local function h62Check(change, action, status, saved, pending, rejected)
    T.truthy(change, "missing change record")
    eq(change.action, action); eq(change.status, status)
    eq(change.saved, saved); eq(change.pending, pending)
    eq(change.rejected, rejected)
    return change
end

test("profiles: H62 F1 per-mod save failure is reconciled by later whole-state save", function()
    local env = h62Boot({ "A", "B" }, {
        enabled = { A = false, B = false }, order = {},
        profiles = {
            Base = { mods = { A = false, B = false }, created = 1 },
            Target = { mods = { A = true, B = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    local calls = 0
    env.R.onChange(function() calls = calls + 1 end)
    local res = faults.with({
        open = h62Saves(env.statePath .. ".tmp", { [1] = true }, "injected first mod save failure"),
    }, function() return env.P.apply("Target") end)
    eq(res.ok, true); eq(res.dryRun, false)
    eq(table.concat(res.enabled, ","), "A,B"); eq(#res.disabled, 0)
    eq(#res.failed, 0); eq(#res.pending, 0)
    eq(res.profile.name, "Target"); eq(res.profile.previous, "Base")
    eq(res.profile.changed, true); eq(res.profile.saved, true)
    eq(res.pendingBefore, false); eq(res.savedPending, false)
    local a = h62Check(h62ById(res.changes, "A"), "enable", "saved", true, false, false)
    local b = h62Check(h62ById(res.changes, "B"), "enable", "saved", true, false, false)
    eq(a.error, nil); eq(b.error, nil)
    eq(env.R.get("A").enabled, true); eq(env.R.get("A").state, "loaded")
    eq(env.R.get("B").enabled, true); eq(env.R.get("B").state, "loaded")
    eq(package.loaded.__H62_LOADS, loads + 2, "each mod loads once")
    local disk = stateMod.load(fs, env.statePath)
    eq(disk.activeProfile, "Target")
    eq(disk.profiles.Target.mods.A, true); eq(disk.profiles.Target.mods.B, true)
    eq(disk.enabled.A, true); eq(disk.enabled.B, true)
    eq(T.read(env.sibling), "unrelated-data")

    local before = T.read(env.statePath)
    local callsBefore = calls
    local retry = env.P.apply("Target")
    eq(retry.ok, true); eq(#retry.failed, 0); eq(#retry.pending, 0)
    eq(retry.plan.unchanged, 2)
    eq(retry.pendingBefore, false); eq(retry.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads + 2, "retry must not reload callbacks")
    eq(calls, callsBefore, "retry must not notify registry listeners")
    eq(T.read(env.statePath), before, "clean retry leaves disk bytes unchanged")
end)

test("profiles: H62 F1b single-mod save failure is promoted by the final save in the same apply", function()
    local env = h62Boot({ "A" }, {
        enabled = { A = false, UnrelatedFlag = true }, order = {},
        profiles = {
            Base = { mods = { A = false }, created = 1 },
            Other = { mods = { A = false }, created = 2 },
            Target = { mods = { A = true }, created = 3 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    -- Calls: A's per-mod save fails, then the final profile/state save succeeds and commits A.
    local res = faults.with({
        open = h62Saves(env.statePath .. ".tmp", { [1] = true }, "injected single mod save failure"),
    }, function() return env.P.apply("Target") end)
    eq(res.ok, true)
    eq(table.concat(res.enabled, ","), "A"); eq(#res.disabled, 0)
    eq(#res.failed, 0); eq(#res.pending, 0)
    h62Check(h62ById(res.changes, "A"), "enable", "saved", true, false, false)
    eq(res.profile.name, "Target"); eq(res.profile.previous, "Base")
    eq(res.profile.changed, true); eq(res.profile.saved, true)
    eq(res.pendingBefore, false); eq(res.savedPending, false)
    eq(env.R.get("A").enabled, true); eq(env.R.get("A").state, "loaded")
    eq(package.loaded.__H62_LOADS, loads + 1)
    local disk = stateMod.load(fs, env.statePath)
    eq(disk.activeProfile, "Target"); eq(disk.enabled.A, true)
    eq(disk.enabled.UnrelatedFlag, true)
    eq(disk.profiles.Other.mods.A, false)
    eq(T.read(env.sibling), "unrelated-data")

    local before = T.read(env.statePath)
    local retry = env.P.apply("Target")
    eq(retry.ok, true); eq(#retry.failed, 0); eq(#retry.pending, 0)
    eq(retry.plan.unchanged, 1)
    eq(retry.pendingBefore, false); eq(retry.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads + 1, "retry must not repeat A's load callback")
    eq(T.read(env.statePath), before, "clean retry leaves unrelated profiles/flags intact")
end)

test("profiles: H62 F2 pending mod and profile saves survive a clean retry", function()
    local env = h62Boot({ "A" }, {
        enabled = { A = false }, order = {},
        profiles = {
            Base = { mods = { A = false }, created = 1 },
            Target = { mods = { A = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    local before = T.read(env.statePath)
    local res = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected all saves failed"),
    }, function() return env.P.apply("Target") end)
    eq(res.ok, false)
    eq(table.concat(res.enabled, ","), ""); eq(#res.disabled, 0)
    eq(h62Ids(res.failed), "A,(state)")
    eq(h62Ids(res.pending), "A,(state)")
    local a = h62Check(h62ById(res.changes, "A"), "enable", "pending", false, true, false)
    T.contains(a.error, "injected all saves failed")
    T.contains(h62ById(res.failed, "A").error, "injected all saves failed")
    T.contains(h62ById(res.pending, "A").error, "injected all saves failed")
    eq(h62ById(res.pending, "A").action, "enable")
    local stateFailure = h62ById(res.pending, "(state)")
    T.contains(stateFailure.error, "injected all saves failed")
    eq(res.profile.changed, true); eq(res.profile.saved, false)
    eq(res.pendingBefore, false); eq(res.savedPending, false)
    eq(env.R.get("A").enabled, true); eq(env.R.get("A").state, "loaded")
    eq(package.loaded.__H62_LOADS, loads + 1)
    eq(T.read(env.statePath), before, "failed saves preserve old disk bytes")
    local disk = stateMod.load(fs, env.statePath)
    eq(disk.activeProfile, "Base"); eq(disk.isEnabled("A"), false)

    local retry = env.P.apply("Target")
    eq(retry.ok, true)
    eq(#retry.failed, 0); eq(#retry.pending, 0)
    eq(retry.plan.unchanged, 1)
    eq(table.concat(retry.enabled, ","), "A")
    local promoted = h62Check(h62ById(retry.changes, "A"), "enable", "saved", true, false, false)
    eq(promoted.error, nil)
    eq(retry.profile.previous, "Target"); eq(retry.profile.changed, false)
    eq(retry.profile.saved, true)
    eq(retry.pendingBefore, true); eq(retry.savedPending, true)
    eq(package.loaded.__H62_LOADS, loads + 1, "retry must not repeat mod load callbacks")
    local fresh = stateMod.load(fs, env.statePath)
    eq(fresh.activeProfile, "Target"); eq(fresh.enabled.A, true)
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.base .. "Paks/~mods/", paths = env.paths })
    R2.boot()
    eq(R2.profiles().active(), "Target")
    eq(R2.get("A").enabled, true); eq(R2.get("A").state, "loaded")
end)

test("profiles: H62 F3 saved mod flags stay durable when the final selection save fails", function()
    local env = h62Boot({ "A", "B" }, {
        enabled = { A = true, B = false }, order = {},
        profiles = {
            Base = { mods = { A = true, B = false }, created = 1 },
            Target = { mods = { A = false, B = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    local res = faults.with({
        open = h62Saves(env.statePath .. ".tmp", { [3] = true }, "injected final selection failure"),
    }, function() return env.P.apply("Target") end)
    eq(res.ok, false)
    eq(h62Ids(res.failed), "(state)"); eq(h62Ids(res.pending), "(state)")
    T.contains(h62ById(res.pending, "(state)").error, "injected final selection failure")
    eq(table.concat(res.enabled, ","), "B"); eq(table.concat(res.disabled, ","), "A")
    h62Check(h62ById(res.changes, "A"), "disable", "saved", true, false, false)
    h62Check(h62ById(res.changes, "B"), "enable", "saved", true, false, false)
    eq(res.profile.name, "Target"); eq(res.profile.previous, "Base")
    eq(res.profile.changed, true); eq(res.profile.saved, false)
    eq(res.pendingBefore, false); eq(res.savedPending, false)
    eq(env.R.get("A").enabled, false); eq(env.R.get("B").enabled, true)
    eq(package.loaded.__H62_LOADS, loads + 1, "only B is loaded when A is disabled")
    local disk = stateMod.load(fs, env.statePath)
    eq(disk.activeProfile, "Base", "old active selection stays on disk")
    eq(disk.enabled.A, false); eq(disk.enabled.B, true)

    local retry = env.P.apply("Target")
    eq(retry.ok, true)
    eq(#retry.failed, 0); eq(#retry.pending, 0)
    eq(#retry.enabled, 0); eq(#retry.disabled, 0)
    eq(retry.plan.unchanged, 2)
    eq(retry.profile.previous, "Target"); eq(retry.profile.changed, false)
    eq(retry.profile.saved, true)
    eq(retry.pendingBefore, true); eq(retry.savedPending, true)
    eq(package.loaded.__H62_LOADS, loads + 1, "retry must not reload callbacks")
    local fresh = stateMod.load(fs, env.statePath)
    eq(fresh.activeProfile, "Target")
    eq(fresh.enabled.A, false); eq(fresh.enabled.B, true)
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.base .. "Paks/~mods/", paths = env.paths })
    R2.boot()
    eq(R2.profiles().active(), "Target")
    eq(R2.get("A").enabled, false); eq(R2.get("B").enabled, true)
end)

test("profiles: H62 F4 empty-diff retry persists unrelated dirty state without profile callbacks", function()
    local env = h62Boot({ "A" }, {
        enabled = { A = true }, order = {},
        profiles = {
            Target = { mods = { A = true }, created = 1 },
        },
        activeProfile = "Target",
    })
    local loads = package.loaded.__H62_LOADS
    -- Leave an unrelated pending state change (the game version) without changing the profile.
    faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected version save failure"),
    }, function()
        eq(env.R.setGameVersion("9.9.9", "title"), true)
    end)
    eq(env.R.gameInfo().version, "9.9.9")
    local before = T.read(env.statePath)
    eq(stateMod.load(fs, env.statePath).game.version, nil)

    local res = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected final save failure"),
    }, function() return env.P.apply("Target") end)
    eq(res.ok, false)
    eq(h62Ids(res.failed), "(state)"); eq(h62Ids(res.pending), "(state)")
    T.contains(h62ById(res.pending, "(state)").error, "injected final save failure")
    eq(res.plan.unchanged, 1)
    h62Check(h62ById(res.changes, "A"), "unchanged", "unchanged", false, false, false)
    eq(#res.enabled, 0); eq(#res.disabled, 0)
    eq(res.profile.name, "Target"); eq(res.profile.previous, "Target")
    eq(res.profile.changed, false); eq(res.profile.saved, false)
    eq(res.pendingBefore, true); eq(res.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads)
    eq(T.read(env.statePath), before, "failed final save preserves old disk bytes including U")

    local retry = env.P.apply("Target")
    eq(retry.ok, true)
    eq(#retry.failed, 0); eq(#retry.pending, 0)
    eq(retry.pendingBefore, true); eq(retry.savedPending, true)
    eq(retry.profile.changed, false); eq(retry.profile.saved, true)
    eq(#retry.enabled, 0); eq(#retry.disabled, 0)
    eq(package.loaded.__H62_LOADS, loads, "no mod callbacks on empty-diff retry")
    local fresh = stateMod.load(fs, env.statePath)
    eq(fresh.game.version, "9.9.9", "unrelated U is persisted by the retry")
    eq(fresh.activeProfile, "Target")
end)

test("profiles: H62 F5 mixed changes, missing profile entry and sticky cleanup failure", function()
    local oldDelay = rawget(_G, "ExecuteWithDelay")
    _G.ExecuteWithDelay = function() end
    local okRun, runErr = pcall(function()
        local env = h62Boot({ "A", "B", "C", "E" }, {
            enabled = { A = false, B = true, C = true, E = true }, order = {},
            profiles = {
                Base = { mods = { A = false, B = true, C = true, E = true }, created = 1 },
                Target = { mods = { A = true, B = true, C = false, M = true }, created = 2 },
            },
            activeProfile = "Base",
        }, { C = 'Mod.data.set("pending", 1)' })
        local loads = package.loaded.__H62_LOADS
        -- E is an unrelated mod whose disabled flag is in memory but not yet on disk.
        faults.with({
            open = h62Saves(env.statePath .. ".tmp", true, "injected unrelated E save failure"),
        }, function()
            local er = env.R.setEnabled("E", false)
            eq(type(er), "table")
        end)
        eq(env.R.get("E").enabled, false)
        eq(stateMod.load(fs, env.statePath).isEnabled("E"), true)
        eq(T.read(env.sibling), "unrelated-data")

        local dataTmp = env.root .. "C/data.json.tmp"
        local res = faults.with({
            open = faults.open(dataTmp, "wb", "close-error", { message = "injected C cleanup failure" }),
        }, function() return env.P.apply("Target") end)
        eq(res.ok, false)
        eq(table.concat(res.enabled, ","), "A"); eq(#res.disabled, 0)
        eq(h62Ids(res.failed), "C"); eq(#res.pending, 0)
        local c = h62Check(h62ById(res.changes, "C"), "disable", "failed", true, false, false)
        T.contains(c.error, "injected C cleanup failure"); eq(c.restartRequired, true)
        T.contains(h62ById(res.failed, "C").error, "injected C cleanup failure")
        local a = h62Check(h62ById(res.changes, "A"), "enable", "saved", true, false, false)
        eq(a.error, nil)
        local b = h62Check(h62ById(res.changes, "B"), "unchanged", "unchanged", false, false, false)
        eq(b.error, nil); eq(b.restartRequired, false)
        local m = h62Check(h62ById(res.changes, "M"), "missing", "missing", false, false, false)
        eq(m.error, nil)
        eq(h62ById(res.changes, "E"), nil, "unrelated E is not a profile transition")
        eq(res.restartRequired, true)
        eq(res.profile.name, "Target"); eq(res.profile.changed, true)
        eq(res.profile.saved, true)
        eq(res.pendingBefore, true); eq(res.savedPending, true)
        eq(res.plan.missing[1], "M")
        eq(package.loaded.__H62_LOADS, loads + 1, "A loads; E and C unload without reload callbacks")
        eq(env.R.get("C").enabled, false)
        eq(env.R.get("C").state, "pending_restart")
        T.contains(env.R.get("C").error, "injected C cleanup failure")
        eq(env.R.get("E").enabled, false)
        local disk = stateMod.load(fs, env.statePath)
        eq(disk.activeProfile, "Target")
        eq(disk.enabled.A, true); eq(disk.enabled.C, false); eq(disk.enabled.E, false)
        eq(disk.profiles.Target.mods.M, true)
        eq(T.read(env.sibling), "unrelated-data")

        -- Empty-diff retry must not claim success while C cleanup failure remains.
        local retry = env.P.apply("Target")
        eq(retry.ok, false)
        eq(h62Ids(retry.failed), "C"); eq(#retry.pending, 0)
        eq(retry.plan.unchanged, 3)
        eq(#retry.enabled, 0); eq(#retry.disabled, 0)
        local rc = h62Check(h62ById(retry.changes, "C"), "unchanged", "failed", true, false, false)
        T.contains(rc.error, "injected C cleanup failure"); eq(rc.restartRequired, true)
        h62Check(h62ById(retry.changes, "B"), "unchanged", "unchanged", false, false, false)
        h62Check(h62ById(retry.changes, "A"), "unchanged", "unchanged", false, false, false)
        h62Check(h62ById(retry.changes, "M"), "missing", "missing", false, false, false)
        eq(retry.profile.changed, false); eq(retry.profile.saved, true)
        eq(retry.pendingBefore, false); eq(retry.savedPending, false)
        eq(package.loaded.__H62_LOADS, loads + 1)

        -- Let the public H50 retry complete cleanup, then apply succeeds with C unchanged.
        local recovered = env.R.setEnabled("C", false)
        eq(type(recovered), "table")
        eq(env.R.get("C").error, nil)
        eq(env.R.get("C").state, "disabled")
        local final = env.P.apply("Target")
        eq(final.ok, true)
        eq(#final.failed, 0); eq(#final.pending, 0)
        h62Check(h62ById(final.changes, "C"), "unchanged", "unchanged", false, false, false)
        eq(final.profile.saved, true)
        eq(T.read(env.sibling), "unrelated-data")
    end)
    _G.ExecuteWithDelay = oldDelay
    if not okRun then error(runErr, 0) end
end)

test("profiles: H62 F6 identical error text is classified by observed state, not strings", function()
    local env = h62Boot({ "A" }, {
        enabled = { A = false }, order = {},
        profiles = {
            Base = { mods = { A = false }, created = 1 },
            Target = { mods = { A = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    -- Hold a real sliced reload at its first yield while A is still disabled.
    local job = env.R.startReload()
    T.truthy(job)
    eq(env.R.isReloading(), true)
    local _, done = job.step()
    eq(done, false); eq(env.R.isReloading(), true)

    local rejected = env.P.apply("Target")
    eq(rejected.ok, false)
    eq(h62Ids(rejected.failed), "A"); eq(#rejected.pending, 0)
    local r = h62Check(h62ById(rejected.changes, "A"), "enable", "rejected", false, false, true)
    T.contains(r.error, "reload in progress")
    T.contains(h62ById(rejected.failed, "A").error, "reload in progress")
    eq(rejected.plan.enable[1], "A")
    eq(env.R.get("A").enabled, false)
    eq(package.loaded.__H62_LOADS, loads, "rejected reload must not load the mod")
    eq(rejected.profile.saved, true, "profile selection still saves")

    local reloadResult, finished = nil, false
    while not finished do reloadResult, finished = job.step() end
    eq(env.R.isReloading(), false)
    eq(type(reloadResult), "table")

    -- The same diagnostic text now comes from a per-mod state save failure after mutation.
    local pending = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "reload in progress"),
    }, function() return env.P.apply("Target") end)
    eq(pending.ok, false)
    eq(h62Ids(pending.failed), "A,(state)")
    eq(h62Ids(pending.pending), "A,(state)")
    local p = h62Check(h62ById(pending.changes, "A"), "enable", "pending", false, true, false)
    T.contains(p.error, "reload in progress")
    eq(p.rejected, false)
    T.contains(h62ById(pending.failed, "A").error, "reload in progress")
    eq(env.R.get("A").enabled, true); eq(env.R.get("A").state, "loaded")
    eq(package.loaded.__H62_LOADS, loads + 1)
    eq(pending.profile.saved, false)

    local clean = env.P.apply("Target")
    eq(clean.ok, true)
    eq(#clean.failed, 0); eq(#clean.pending, 0)
    eq(clean.plan.unchanged, 1)
    h62Check(h62ById(clean.changes, "A"), "enable", "saved", true, false, false)
    eq(clean.profile.saved, true)
    eq(clean.pendingBefore, true); eq(clean.savedPending, true)
    eq(package.loaded.__H62_LOADS, loads + 1, "clean retry must not repeat load callbacks")
    local fresh = stateMod.load(fs, env.statePath)
    eq(fresh.activeProfile, "Target"); eq(fresh.enabled.A, true)
end)

test("profiles: H62 F7 a later mod save commits earlier pending changes and unrelated dirty flags", function()
    local env = h62Boot({ "A", "B", "C", "E" }, {
        enabled = { A = false, B = false, C = true, E = true }, order = {},
        profiles = {
            Base = { mods = { A = false, B = false, C = true }, created = 1 },
            Target = { mods = { A = true, B = true, C = true, M = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected E save failure"),
    }, function()
        local er = env.R.setEnabled("E", false)
        eq(type(er), "table")
    end)
    local pendingBefore = T.read(env.statePath)
    -- Calls: A per-mod save fails, B per-mod save succeeds (committing A/E), final selection save fails.
    local res = faults.with({
        open = h62Saves(env.statePath .. ".tmp", { [1] = true, [3] = true }, "injected F7 save failure"),
    }, function() return env.P.apply("Target") end)
    eq(res.ok, false)
    eq(table.concat(res.enabled, ","), "A,B"); eq(#res.disabled, 0)
    eq(h62Ids(res.failed), "(state)"); eq(h62Ids(res.pending), "(state)")
    h62Check(h62ById(res.changes, "A"), "enable", "saved", true, false, false)
    h62Check(h62ById(res.changes, "B"), "enable", "saved", true, false, false)
    h62Check(h62ById(res.changes, "C"), "unchanged", "unchanged", false, false, false)
    h62Check(h62ById(res.changes, "M"), "missing", "missing", false, false, false)
    eq(h62ById(res.changes, "E"), nil)
    eq(res.profile.name, "Target"); eq(res.profile.changed, true)
    eq(res.profile.saved, false)
    eq(res.pendingBefore, true); eq(res.savedPending, true)
    eq(res.restartRequired, false)
    eq(package.loaded.__H62_LOADS, loads + 2, "A and B each load once")
    eq(env.R.get("A").enabled, true); eq(env.R.get("B").enabled, true)
    eq(env.R.get("E").enabled, false)
    local disk = stateMod.load(fs, env.statePath)
    eq(disk.activeProfile, "Base", "final selection save failed, old disk activation remains")
    eq(disk.enabled.A, true); eq(disk.enabled.B, true); eq(disk.enabled.E, false)
    eq(T.read(env.sibling), "unrelated-data")

    local retry = env.P.apply("Target")
    eq(retry.ok, true)
    eq(#retry.failed, 0); eq(#retry.pending, 0)
    eq(retry.plan.unchanged, 3)
    eq(#retry.enabled, 0); eq(#retry.disabled, 0)
    eq(retry.profile.previous, "Target"); eq(retry.profile.changed, false)
    eq(retry.profile.saved, true)
    eq(retry.pendingBefore, true); eq(retry.savedPending, true)
    eq(package.loaded.__H62_LOADS, loads + 2, "retry must not repeat A/B load callbacks")
    eq(T.read(env.sibling), "unrelated-data")
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.base .. "Paks/~mods/", paths = env.paths })
    R2.boot()
    eq(R2.profiles().active(), "Target")
    eq(R2.get("A").enabled, true); eq(R2.get("B").enabled, true)
    eq(R2.get("C").enabled, true); eq(R2.get("E").enabled, false)
end)

test("profiles: H62 F8 H53 rename/delete rollback preserves pending H62 saves", function()
    local function fixture()
        return h62Boot({ "A", "B" }, {
            enabled = { A = false, B = true }, order = {},
            profiles = {
                Base = { mods = { A = false, B = true }, created = 1 },
                Doomed = { mods = { A = true, B = true }, created = 2 },
                Swap = { mods = { A = true, B = true }, created = 3 },
            },
            activeProfile = "Base",
        })
    end
    local function failedApply(env)
        local before = T.read(env.statePath)
        local res = faults.with({
            open = h62Saves(env.statePath .. ".tmp", true, "injected F8 apply save failure"),
        }, function() return env.P.apply("Swap") end)
        eq(res.ok, false)
        eq(h62Ids(res.failed), "A,(state)"); eq(h62Ids(res.pending), "A,(state)")
        eq(res.profile.changed, true); eq(res.profile.saved, false)
        eq(env.R.get("A").enabled, true)
        eq(env.P.active(), "Swap")
        eq(T.read(env.statePath), before)
        return before
    end

    -- Faulted rename: H53 restores only its map/activation/dirty rollback.
    local env = fixture()
    local loads = package.loaded.__H62_LOADS
    local before = failedApply(env)
    local rok, rerr
    faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected F8 rename failure"),
    }, function() rok, rerr = env.P.rename("Base", "BaseRenamed") end)
    eq(rok, false); T.contains(tostring(rerr), "injected F8 rename failure")
    eq(env.P.get("Base") ~= nil, true); eq(env.P.get("BaseRenamed"), nil)
    eq(env.P.active(), "Swap")
    eq(env.R.get("A").enabled, true)
    eq(T.read(env.statePath), before, "failed rename preserves old H50 flag on disk")
    local afterRename = env.P.apply("Swap")
    eq(afterRename.ok, true); eq(#afterRename.failed, 0); eq(#afterRename.pending, 0)
    eq(afterRename.plan.unchanged, 2)
    h62Check(h62ById(afterRename.changes, "A"), "enable", "saved", true, false, false)
    eq(afterRename.profile.previous, "Swap"); eq(afterRename.profile.saved, true)
    eq(afterRename.pendingBefore, true); eq(afterRename.savedPending, true)
    eq(package.loaded.__H62_LOADS, loads + 1, "pending A is not reloaded by apply retry")
    eq(env.P.get("BaseRenamed"), nil, "failed rename must remain absent")
    local fresh = stateMod.load(fs, env.statePath)
    eq(fresh.activeProfile, "Swap"); eq(fresh.enabled.A, true)
    eq(fresh.profiles.Base ~= nil, true); eq(fresh.profiles.BaseRenamed, nil)

    -- Faulted delete: H53 restores its map/activation/dirty rollback.
    env = fixture()
    loads = package.loaded.__H62_LOADS
    before = failedApply(env)
    local dok, derr
    faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected F8 delete failure"),
    }, function() dok, derr = env.P.delete("Doomed") end)
    eq(dok, false); T.contains(tostring(derr), "injected F8 delete failure")
    eq(env.P.get("Doomed") ~= nil, true)
    eq(env.P.active(), "Swap")
    eq(env.R.get("A").enabled, true)
    eq(T.read(env.statePath), before, "failed delete preserves old H50 flag on disk")
    local afterDelete = env.P.apply("Swap")
    eq(afterDelete.ok, true); eq(#afterDelete.failed, 0); eq(#afterDelete.pending, 0)
    h62Check(h62ById(afterDelete.changes, "A"), "enable", "saved", true, false, false)
    eq(package.loaded.__H62_LOADS, loads + 1)
    eq(env.P.get("Doomed") ~= nil, true, "failed delete must not commit deletion")
    fresh = stateMod.load(fs, env.statePath)
    eq(fresh.activeProfile, "Swap"); eq(fresh.enabled.A, true)
    eq(fresh.profiles.Doomed ~= nil, true)

    -- Successful unrelated H53 save commits H62 pending; a later final-save fault must not
    -- resurrect committed A as pending/failed, and clean apply retry must not roll it back.
    env = fixture()
    loads = package.loaded.__H62_LOADS
    failedApply(env)
    T.truthy(env.P.rename("Base", "Renamed"))
    local committed = stateMod.load(fs, env.statePath)
    eq(committed.enabled.A, true, "unrelated H53 save commits pending H50 flag")
    eq(committed.activeProfile, "Swap")
    eq(committed.profiles.Renamed ~= nil, true); eq(committed.profiles.Base, nil)
    eq(env.P.active(), "Swap")
    local afterCommit = T.read(env.statePath)
    local later = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected post-H53 final failure"),
    }, function() return env.P.apply("Swap") end)
    eq(later.ok, false)
    eq(later.pendingBefore, false)
    eq(h62Ids(later.failed), "(state)"); eq(h62Ids(later.pending), "(state)")
    T.contains(h62ById(later.pending, "(state)").error, "injected post-H53 final failure")
    local committedA = h62Check(h62ById(later.changes, "A"), "unchanged", "unchanged", false, false, false)
    eq(committedA.error, nil)
    eq(later.plan.unchanged, 2)
    eq(later.profile.saved, false); eq(later.savedPending, false)
    eq(T.read(env.statePath), afterCommit, "failed later save preserves committed H53/H50 bytes")
    local clean = env.P.apply("Swap")
    eq(clean.ok, true); eq(#clean.failed, 0); eq(#clean.pending, 0)
    h62Check(h62ById(clean.changes, "A"), "unchanged", "unchanged", false, false, false)
    eq(clean.plan.unchanged, 2)
    eq(clean.profile.saved, true)
    eq(clean.pendingBefore, false); eq(clean.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads + 1, "clean apply retry must not repeat A's load callback")
    local final = stateMod.load(fs, env.statePath)
    eq(final.enabled.A, true); eq(final.activeProfile, "Swap")
    eq(final.profiles.Renamed ~= nil, true); eq(final.profiles.Base, nil)
    eq(T.read(env.sibling), "unrelated-data")
end)

test("profiles: H62 carried pending entry surfaces newly broken error and pending_restart", function()
    -- A newly failing onConfigChanged handler turns a pending save-only record into a durable failure.
    local env = h62Boot({ "A" }, {
        enabled = { A = false }, order = {},
        profiles = {
            Base = { mods = { A = false }, created = 1 },
            Target = { mods = { A = true }, created = 2 },
        },
        activeProfile = "Base",
    }, {
        A = 'package.loaded.__H62_LOADS=(package.loaded.__H62_LOADS or 0)+1\n'
            .. 'Mod.onConfigChanged(function() error("carried callback failure") end)\nreturn true',
    }, {
        A = { settings = { { key = "speed", type = "number", default = 1, min = 0, max = 10, step = 1 } } },
    })
    local loads = package.loaded.__H62_LOADS
    local first = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected carried save failure"),
    }, function() return env.P.apply("Target") end)
    eq(first.ok, false)
    eq(h62Ids(first.pending), "A,(state)")
    local pending = h62Check(h62ById(first.changes, "A"), "enable", "pending", false, true, false)
    eq(pending.restartRequired, false)
    eq(env.R.get("A").state, "loaded")
    local setOk, setErr = env.R.setSetting("A", "speed", 2)
    T.truthy(setOk, setErr)
    eq(env.R.get("A").state, "error")
    T.contains(env.R.get("A").error, "onConfigChanged")
    T.contains(env.R.get("A").error, "carried callback failure")
    eq(package.loaded.__H62_LOADS, loads + 1)

    local retry = env.P.apply("Target")
    eq(retry.ok, false, "newly broken carried pending entry must not clear to ok=true")
    eq(h62Ids(retry.failed), "A"); eq(#retry.pending, 0)
    local failedA = h62Check(h62ById(retry.changes, "A"), "enable", "failed", true, false, false)
    T.contains(failedA.error, "carried callback failure")
    T.contains(h62ById(retry.failed, "A").error, "carried callback failure")
    eq(retry.profile.saved, true); eq(retry.pendingBefore, true)
    eq(package.loaded.__H62_LOADS, loads + 1)
    local disk = stateMod.load(fs, env.statePath)
    eq(disk.activeProfile, "Target"); eq(disk.enabled.A, true)

    -- Newly present pending_restart/restartRequired on a carried pending entry is also surfaced.
    env = h62Boot({ "Early" }, {
        enabled = { Early = false }, order = {},
        profiles = {
            Base = { mods = { Early = false }, created = 1 },
            Target = { mods = { Early = true }, created = 2 },
        },
        activeProfile = "Base",
    }, nil, { Early = { loadStage = "early" } })
    loads = package.loaded.__H62_LOADS
    local early = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected early save failure"),
    }, function() return env.P.apply("Target") end)
    eq(early.ok, false)
    eq(h62Ids(early.pending), "Early,(state)")
    local earlyRec = h62Check(h62ById(early.changes, "Early"), "enable", "pending", false, true, false)
    eq(earlyRec.restartRequired, true)
    eq(env.R.get("Early").state, "pending_restart")
    eq(env.R.get("Early").error, nil)
    local earlyRetry = env.P.apply("Target")
    eq(earlyRetry.ok, false, "carried pending_restart must not clear to ok=true")
    eq(h62Ids(earlyRetry.failed), "Early"); eq(#earlyRetry.pending, 0)
    local earlyFailed = h62Check(h62ById(earlyRetry.changes, "Early"),
        "enable", "failed", true, false, false)
    T.contains(earlyFailed.error, "pending_restart"); eq(earlyFailed.restartRequired, true)
    eq(earlyRetry.restartRequired, true)
    T.contains(h62ById(earlyRetry.failed, "Early").error, "pending_restart")
    eq(earlyRetry.profile.saved, true); eq(earlyRetry.pendingBefore, true)
end)

test("profiles: H62 stale pending clears after external H50/H53 saves without resurrection", function()
    -- F2-style failed apply, then H50 same-value retry commits A and clears dirty state.
    local h50 = h62Boot({ "A" }, {
        enabled = { A = false }, order = {},
        profiles = {
            Base = { mods = { A = false }, created = 1 },
            Target = { mods = { A = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    local first = faults.with({
        open = h62Saves(h50.statePath .. ".tmp", true, "injected H50 pending saves"),
    }, function() return h50.P.apply("Target") end)
    eq(first.ok, false); eq(h62Ids(first.pending), "A,(state)")
    local retryOk, retryErr = h50.R.setEnabled("A", true)
    eq(type(retryOk), "table"); eq(retryErr, nil)
    local committed = stateMod.load(fs, h50.statePath)
    eq(committed.enabled.A, true); eq(committed.activeProfile, "Target")
    eq(package.loaded.__H62_LOADS, loads + 1)

    local beforeLater = T.read(h50.statePath)
    local later = faults.with({
        open = h62Saves(h50.statePath .. ".tmp", true, "injected post-H50 final failure"),
    }, function() return h50.P.apply("Target") end)
    eq(later.ok, false)
    eq(later.pendingBefore, false)
    eq(h62Ids(later.failed), "(state)"); eq(h62Ids(later.pending), "(state)")
    T.contains(h62ById(later.pending, "(state)").error, "injected post-H50 final failure")
    local committedA = h62Check(h62ById(later.changes, "A"), "unchanged", "unchanged", false, false, false)
    eq(committedA.error, nil)
    eq(later.plan.unchanged, 1)
    eq(later.profile.saved, false); eq(later.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads + 1)
    eq(T.read(h50.statePath), beforeLater, "failed later save preserves committed H50 bytes")
    local clean = h50.P.apply("Target")
    eq(clean.ok, true); eq(#clean.failed, 0); eq(#clean.pending, 0)
    h62Check(h62ById(clean.changes, "A"), "unchanged", "unchanged", false, false, false)
    eq(clean.pendingBefore, false); eq(clean.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads + 1, "reconciled retry must not repeat A's load callback")
    local fresh = stateMod.load(fs, h50.statePath)
    eq(fresh.enabled.A, true); eq(fresh.activeProfile, "Target")

    -- F2-style failed apply, then successful H53 rename commits A and clears dirty state.
    local h53 = h62Boot({ "A" }, {
        enabled = { A = false }, order = {},
        profiles = {
            Base = { mods = { A = false }, created = 1 },
            Swap = { mods = { A = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    loads = package.loaded.__H62_LOADS
    local first53 = faults.with({
        open = h62Saves(h53.statePath .. ".tmp", true, "injected H53 pending saves"),
    }, function() return h53.P.apply("Swap") end)
    eq(first53.ok, false); eq(h62Ids(first53.pending), "A,(state)")
    T.truthy(h53.P.rename("Base", "Renamed"))
    local committed53 = stateMod.load(fs, h53.statePath)
    eq(committed53.enabled.A, true); eq(committed53.activeProfile, "Swap")
    eq(committed53.profiles.Renamed ~= nil, true); eq(committed53.profiles.Base, nil)
    eq(package.loaded.__H62_LOADS, loads + 1)

    local before53 = T.read(h53.statePath)
    local later53 = faults.with({
        open = h62Saves(h53.statePath .. ".tmp", true, "injected post-H53 final failure 2"),
    }, function() return h53.P.apply("Swap") end)
    eq(later53.ok, false)
    eq(later53.pendingBefore, false)
    eq(h62Ids(later53.failed), "(state)"); eq(h62Ids(later53.pending), "(state)")
    local committed53A = h62Check(h62ById(later53.changes, "A"), "unchanged", "unchanged", false, false, false)
    eq(committed53A.error, nil)
    eq(later53.plan.unchanged, 1)
    eq(later53.profile.saved, false); eq(later53.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads + 1)
    eq(T.read(h53.statePath), before53, "failed later save preserves committed H53 bytes")
    local clean53 = h53.P.apply("Swap")
    eq(clean53.ok, true); eq(#clean53.failed, 0); eq(#clean53.pending, 0)
    h62Check(h62ById(clean53.changes, "A"), "unchanged", "unchanged", false, false, false)
    eq(clean53.pendingBefore, false); eq(clean53.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads + 1)
    local fresh53 = stateMod.load(fs, h53.statePath)
    eq(fresh53.enabled.A, true); eq(fresh53.activeProfile, "Swap")
    eq(fresh53.profiles.Renamed ~= nil, true); eq(fresh53.profiles.Base, nil)
end)

test("profiles: H62 stale pending clears after external save then unrelated failed save", function()
    local env = h62Boot({ "A", "B" }, {
        enabled = { A = false, B = false }, order = {},
        profiles = {
            Base = { mods = { A = false, B = false }, created = 1 },
            Target = { mods = { A = true, B = false }, created = 2 },
            Target2 = { mods = { A = true, B = true }, created = 3 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    -- Step 1: apply Target; per-mod and final saves fail, leaving A and state pending/dirty.
    local first = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected Target pending saves"),
    }, function() return env.P.apply("Target") end)
    eq(first.ok, false); eq(h62Ids(first.pending), "A,(state)")
    eq(env.R.get("A").enabled, true); eq(env.R.get("A").state, "loaded")
    eq(package.loaded.__H62_LOADS, loads + 1)

    -- Step 2: external H50 same-value retry commits A + active profile and clears dirty.
    local retryOk, retryErr = env.R.setEnabled("A", true)
    eq(type(retryOk), "table"); eq(retryErr, nil)
    local committed = stateMod.load(fs, env.statePath)
    eq(committed.enabled.A, true); eq(committed.activeProfile, "Target")
    eq(package.loaded.__H62_LOADS, loads + 1)

    -- Step 3: unrelated B mutates in memory but its state save fails, leaving dirty=true again.
    local bOk, bErr
    faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected unrelated B save failure"),
    }, function() bOk, bErr = env.R.setEnabled("B", true) end)
    eq(type(bOk), "table"); T.contains(tostring(bErr), "injected unrelated B save failure")
    eq(env.R.get("B").enabled, true)
    local afterB = stateMod.load(fs, env.statePath)
    eq(afterB.enabled.A, true, "A stays committed on disk")
    eq(afterB.activeProfile, "Target", "profile stays committed on disk")
    eq(afterB.isEnabled("B"), false, "failed B save preserves old disk flag")
    local beforeApply = T.read(env.statePath)
    eq(package.loaded.__H62_LOADS, loads + 2)

    -- Step 4: apply Target2 with a final-save fault; committed A must not be resurrected as pending.
    local later = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected post-redirty final failure"),
    }, function() return env.P.apply("Target2") end)
    eq(later.ok, false)
    eq(later.pendingBefore, true, "B's failed save left state dirty")
    eq(h62Ids(later.failed), "(state)"); eq(h62Ids(later.pending), "(state)")
    T.contains(h62ById(later.pending, "(state)").error, "injected post-redirty final failure")
    local committedA = h62Check(h62ById(later.changes, "A"), "unchanged", "unchanged", false, false, false)
    eq(committedA.error, nil)
    h62Check(h62ById(later.changes, "B"), "unchanged", "unchanged", false, false, false)
    eq(later.plan.unchanged, 2)
    eq(later.profile.saved, false); eq(later.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads + 2)
    eq(T.read(env.statePath), beforeApply, "failed later save preserves committed A/profile bytes")

    local clean = env.P.apply("Target2")
    eq(clean.ok, true); eq(#clean.failed, 0); eq(#clean.pending, 0)
    h62Check(h62ById(clean.changes, "A"), "unchanged", "unchanged", false, false, false)
    h62Check(h62ById(clean.changes, "B"), "unchanged", "unchanged", false, false, false)
    eq(clean.profile.saved, true)
    eq(package.loaded.__H62_LOADS, loads + 2, "clean retry must not reload A or B")
    local final = stateMod.load(fs, env.statePath)
    eq(final.enabled.A, true); eq(final.enabled.B, true)
    eq(final.activeProfile, "Target2")
end)

test("profiles: H62 reconciles three or more pending saves and sticky cleanup plus save failure", function()
    -- Four pending mod flags are all promoted by one clean final save.
    local env = h62Boot({ "A", "B", "C", "D" }, {
        enabled = { A = false, B = false, C = false, D = false }, order = {},
        profiles = {
            Base = { mods = { A = false, B = false, C = false, D = false }, created = 1 },
            Target = { mods = { A = true, B = true, C = true, D = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    local res = faults.with({
        open = h62Saves(env.statePath .. ".tmp", true, "injected four pending saves"),
    }, function() return env.P.apply("Target") end)
    eq(res.ok, false)
    eq(h62Ids(res.pending), "A,B,C,D,(state)")
    eq(h62Ids(res.failed), "A,B,C,D,(state)")
    for _, id in ipairs({ "A", "B", "C", "D" }) do
        local c = h62Check(h62ById(res.changes, id), "enable", "pending", false, true, false)
        T.contains(c.error, "injected four pending saves")
        eq(env.R.get(id).enabled, true)
    end
    eq(package.loaded.__H62_LOADS, loads + 4)
    local retry = env.P.apply("Target")
    eq(retry.ok, true); eq(#retry.pending, 0); eq(#retry.failed, 0)
    eq(table.concat(retry.enabled, ","), "A,B,C,D")
    for _, id in ipairs({ "A", "B", "C", "D" }) do
        h62Check(h62ById(retry.changes, id), "enable", "saved", true, false, false)
    end
    eq(retry.pendingBefore, true); eq(retry.savedPending, true)
    eq(package.loaded.__H62_LOADS, loads + 4, "clean retry must not reload any mod")
    local fresh = stateMod.load(fs, env.statePath)
    eq(fresh.activeProfile, "Target")
    for _, id in ipairs({ "A", "B", "C", "D" }) do eq(fresh.enabled[id], true) end

    -- A cleanup failure that also has a pending save stays failed with saved=true after promotion.
    local oldDelay = rawget(_G, "ExecuteWithDelay")
    _G.ExecuteWithDelay = function() end
    local okRun, runErr = pcall(function()
        local env2 = h62Boot({ "A", "C" }, {
            enabled = { A = false, C = true }, order = {},
            profiles = {
                Base = { mods = { A = false, C = true }, created = 1 },
                Target = { mods = { A = true, C = false }, created = 2 },
            },
            activeProfile = "Base",
        }, { C = 'Mod.data.set("pending", 1)' })
        local loads2 = package.loaded.__H62_LOADS
        local dataTmp = env2.root .. "C/data.json.tmp"
        local r2 = faults.with({
            open = h62Saves(env2.statePath .. ".tmp", { [1] = true }, "injected C save failure"),
        }, function()
            return faults.with({
                open = faults.open(dataTmp, "wb", "close-error", { message = "injected C cleanup failure" }),
            }, function() return env2.P.apply("Target") end)
        end)
        eq(r2.ok, false)
        -- C failed per-mod save (pending) and cleanup; later A save promotes the flag but keeps cleanup failure.
        eq(h62Ids(r2.failed), "C"); eq(#r2.pending, 0)
        eq(table.concat(r2.enabled, ","), "A")
        local c = h62Check(h62ById(r2.changes, "C"), "disable", "failed", true, false, false)
        T.contains(c.error, "injected C cleanup failure"); eq(c.restartRequired, true)
        eq(r2.restartRequired, true); eq(r2.profile.saved, true)
        eq(env2.R.get("C").enabled, false)
        eq(env2.R.get("C").state, "pending_restart")
        local disk = stateMod.load(fs, env2.statePath)
        eq(disk.enabled.A, true); eq(disk.enabled.C, false)
        eq(package.loaded.__H62_LOADS, loads2 + 1)

        local again = env2.P.apply("Target")
        eq(again.ok, false); eq(h62Ids(again.failed), "C"); eq(#again.pending, 0)
        T.contains(h62ById(again.changes, "C").error, "injected C cleanup failure")
        eq(again.profile.saved, true)

        local recovered = env2.R.setEnabled("C", false)
        eq(type(recovered), "table")
        eq(env2.R.get("C").error, nil)
        local done = env2.P.apply("Target")
        eq(done.ok, true); eq(#done.failed, 0); eq(#done.pending, 0)
        eq(done.profile.saved, true)
    end)
    _G.ExecuteWithDelay = oldDelay
    if not okRun then error(runErr, 0) end
end)

test("profiles: H62 dryRun is plan-only and does not mutate state or classify pending saves", function()
    local env = h62Boot({ "A", "B" }, {
        enabled = { A = false, B = false }, order = {},
        profiles = {
            Base = { mods = { A = false, B = false }, created = 1 },
            Target = { mods = { A = true, B = true }, created = 2 },
        },
        activeProfile = "Base",
    })
    local loads = package.loaded.__H62_LOADS
    local before = T.read(env.statePath)
    local res = env.P.apply("Target", { dryRun = true })
    eq(res.ok, true); eq(res.dryRun, true)
    eq(table.concat(res.plan.enable, ","), "A,B")
    eq(#res.enabled, 0); eq(#res.disabled, 0)
    eq(#res.failed, 0); eq(#res.pending, 0); eq(#res.changes, 0)
    eq(res.profile.name, "Target"); eq(res.profile.previous, "Base")
    eq(res.profile.changed, true); eq(res.profile.saved, false)
    eq(res.pendingBefore, false); eq(res.savedPending, false)
    eq(package.loaded.__H62_LOADS, loads)
    eq(env.R.get("A").enabled, false); eq(env.R.get("B").enabled, false)
    eq(T.read(env.statePath), before)
    eq(stateMod.load(fs, env.statePath).activeProfile, "Base")
    local missing, err = env.P.apply("Missing", { dryRun = true })
    eq(missing, nil); T.contains(tostring(err), "unknown profile")
end)
