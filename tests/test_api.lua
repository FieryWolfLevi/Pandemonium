local util = require("api.util")
local timerMod = require("api.timer")
local keysMod = require("api.keys")
local hooksMod = require("api.hooks")
local objects = require("api.objects")
local dataMod = require("api.moddata")
local eventsMod = require("api.events")
local langMod = require("api.lang")
local modenv = require("core.modenv")
local fs = require("core.fs")
local json = require("core.json")
local test, eq = T.test, T.eq

local function logged(sub)
    for _, l in ipairs(T.logs) do if l:find(sub, 1, true) then return true end end
    return false
end

test("util: tables, math, strings", function()
    local a = { x = { 1, 2 }, y = 1 }
    local c = util.deepCopy(a); c.x[1] = 9; eq(a.x[1], 1)
    local cyc = {}; cyc.self = cyc; eq(util.deepCopy(cyc).self.self ~= nil, true)
    local m = util.merge({ a = { b = 1, c = 2 }, k = 1 }, { a = { b = 5 }, z = 3 })
    eq(m.a.b, 5); eq(m.a.c, 2); eq(m.k, 1); eq(m.z, 3)
    eq(util.clamp(5, 0, 3), 3); eq(util.clamp(-1, 0, 3), 0); eq(util.clamp(2, 3, 0), 2)
    eq(util.lerp(0, 10, 0.25), 2.5)
    eq(util.round(2.5), 3); eq(util.round(-2.5), -3); eq(util.round(1.2345, 2), 1.23)
    eq(util.trim("  hi \n"), "hi"); eq(util.startsWith("abc", "ab"), true); eq(util.endsWith("abc", "bc"), true)
    local parts = util.split("a,b,,c", ","); eq(#parts, 4); eq(parts[3], "")
    eq(#util.split("a.b", "."), 2)
    eq(#util.keys({ a = 1, b = 2 }), 2); eq(#util.values({ 5, 6 }), 2)
    eq(util.contains({ 1, 2 }, 2), true); eq(util.contains({ 1 }, 3), false)
    eq(util.format("%d items", 3), "3 items"); eq(util.format("%d", "x"), "%d x"); eq(util.format("100%"), "100%")
    eq(util.json.decode(util.json.encode({ a = 1 })).a, 1)
end)

test("util.random is deterministic", function()
    local r1, r2 = util.random(42), util.random(42)
    for _ = 1, 5 do eq(r1:next(), r2:next()) end
    local r = util.random(7)
    for _ = 1, 50 do local n = r:int(3, 5); T.truthy(n >= 3 and n <= 5) end
    eq(util.random(1):pick({}), nil)
    T.truthy(util.random(1):pick({ "a", "b" }))
end)

test("timer: after / every / cancel / nextFrame / disable", function()
    local queue = {}
    local saveD, saveE = rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    ExecuteWithDelay = function(ms, fn) queue[#queue + 1] = fn end
    ExecuteInGameThread = function(fn) fn() end
    local function pump() local q = queue; queue = {}; for _, f in ipairs(q) do f() end end
    local m = { id = "TM", enabled = true }
    local t = timerMod.forMod(m, function() return m.enabled end)
    local n, e = 0, 0
    t.after(10, function() n = n + 1 end)
    local h = t.every(50, function() e = e + 1 end)
    pump(); eq(n, 1); eq(e, 1)
    pump(); eq(n, 1); eq(e, 2)
    h:cancel(); pump(); eq(e, 2)
    local nf = 0; t.nextFrame(function() nf = nf + 1 end); eq(nf, 1)
    t.after(10, function() error("boom") end); pump(); T.truthy(logged("timer callback failed"))
    local h2 = t.every(50, function() e = e + 1 end)
    t.cancelAll(); pump(); eq(e, 2); eq(h2:isActive(), false)
    local ok = pcall(t.after, "x", function() end); eq(ok, false)
    ExecuteWithDelay, ExecuteInGameThread = saveD, saveE
end)

test("keys: signature, bind, conflicts, unbind, gating", function()
    eq(keysMod.signature("F6", { shift = true, ctrl = true }), "CTRL+SHIFT+F6")
    local bound = {}
    local sK, sR, sM, sE = rawget(_G, "Key"), rawget(_G, "RegisterKeyBind"), rawget(_G, "ModifierKey"), rawget(_G, "ExecuteInGameThread")
    Key = { F6 = 6, F7 = 7 }; ModifierKey = { CONTROL = 100, SHIFT = 101, ALT = 102 }
    ExecuteInGameThread = function(f) f() end
    RegisterKeyBind = function(...) local a = { ... }; bound[#bound + 1] = a end
    local shared = keysMod.newShared()
    local ma, mb = { id = "KA", enabled = true }, { id = "KB", enabled = true }
    local settings = { hk = "F7" }
    local get = function(_, k) return settings[k] end
    local ka = keysMod.forMod(ma, function() return ma.enabled end, get, shared)
    local kb = keysMod.forMod(mb, function() return mb.enabled end, get, shared)
    local hits = 0
    local h = ka.bind("F6", function() hits = hits + 1 end, { ctrl = true })
    eq(#bound[1], 3); eq(bound[1][2][1], 100)
    bound[1][3](); eq(hits, 1)
    eq(select(2, ka.bind("Nope", function() end)) ~= nil, true)
    kb.bind("F6", function() end, { ctrl = true })
    T.truthy(logged("key conflict: CTRL+F6 is also bound by mod 'KA'"))
    local hs = kb.bind("hk", function() hits = hits + 10 end) -- via setting
    eq(hs.signature, "F7"); eq(#bound[3], 2)
    bound[3][2](); eq(hits, 11)
    h.unbind(); bound[1][3](); eq(hits, 11)
    mb.enabled = false; bound[3][2](); eq(hits, 11)
    eq(ka.fromSetting("hk"), 7)
    Key, RegisterKeyBind, ModifierKey, ExecuteInGameThread = sK, sR, sM, sE
end)

test("hooks: hook/onObject isolate errors and gate", function()
    local regs = {}
    local sH, sN = rawget(_G, "RegisterHook"), rawget(_G, "NotifyOnNewObject")
    RegisterHook = function(path, pre, post) regs[#regs + 1] = { path, pre, post }; return 1, 2 end
    NotifyOnNewObject = function(cls, fn) regs[#regs + 1] = { cls, fn } end
    local m = { id = "HK", enabled = true }
    local h = hooksMod.forMod(m, function() return m.enabled end)
    local calls = 0
    local handle = h.hook("/Script/X.Y:Z", function() calls = calls + 1; error("bad") end, function() calls = calls + 10 end)
    eq(handle.path, "/Script/X.Y:Z")
    regs[1][2](); regs[1][3](); eq(calls, 11)
    T.truthy(logged("hook /Script/X.Y:Z (pre) failed"))
    handle.unhook(); regs[1][2](); eq(calls, 11)
    local seen
    h.onObject("/Game/C", function(o) seen = o end)
    regs[2][2]("obj"); eq(seen, "obj")
    m.enabled = false; seen = nil; regs[2][2]("x"); eq(seen, nil)
    RegisterHook = function() error("no such function") end
    local nh, err = h.hook("/a", function() end); eq(nh, nil); T.contains(err, "no such function")
    eq(pcall(h.hook, "/a"), false)
    RegisterHook, NotifyOnNewObject = sH, sN
end)

test("objects: IsValid filtering", function()
    local function obj(valid, name) return { IsValid = function() return valid end,
        GetFName = function() return { ToString = function() return name end } end,
        GetFullName = function() return "Class " .. name end } end
    local sF, sA = rawget(_G, "FindFirstOf"), rawget(_G, "FindAllOf")
    local a, b = obj(true, "A"), obj(false, "B")
    FindFirstOf = function(c) return c == "bad" and b or a end
    FindAllOf = function(c) if c == "none" then return nil end return { a, b, obj(true, "C") } end
    eq(objects.find("Foo"), a); eq(objects.find("bad"), nil)
    eq(#objects.findAll("Foo"), 2); eq(#objects.findAll("none"), 0)
    eq(objects.findByName("C", "Foo") ~= nil, true); eq(objects.findByName("B", "Foo"), nil)
    eq(objects.isValid(a), true); eq(objects.isValid(b), false); eq(objects.isValid(nil), false); eq(objects.isValid(5), false)
    FindFirstOf, FindAllOf = sF, sA
end)

test("objects: safe reflection paths", function()
    local value = { A = { B = 7 } }
    eq(objects.reflectGet(value, "A.B"), 7)
    eq(objects.reflectGet(value, "A.Missing"), nil)
    local ok = objects.reflectSet(value, "A.B", 9)
    eq(ok, true); eq(value.A.B, 9)
    eq(select(1, objects.reflectSet(value, "A.Missing.B", 1)), false)
    eq(select(1, objects.reflectSet(value, "A..B", 1)), false)
    local blocked = setmetatable({}, { __index = function() error("blocked") end })
    eq(select(1, objects.reflectGet(blocked, "X")), nil)
end)

test("objects: findWhenReady is bounded and cancellable", function()
    local oldFind, oldTimer = rawget(_G, "StaticFindObject"), rawget(_G, "ExecuteWithDelay")
    local queue, found, calls = {}, nil, 0
    StaticFindObject = function(path)
        calls = calls + 1
        if calls >= 3 and path == "/Game/Ready" then
            return { IsValid = function() return true end }
        end
    end
    ExecuteWithDelay = function(_, fn) queue[#queue + 1] = fn end
    local timer = timerMod.forMod({ id = "FR", cleanups = {} }, function() return true end)
    local h = objects.forMod({ id = "FR" }, timer).findWhenReady("/Game/Ready", function(o) found = o end,
        { attempts = 4, interval = 1 })
    while #queue > 0 do local q = table.remove(queue, 1); q() end
    T.truthy(found); eq(h:isActive(), false); eq(h.attempts, 3)
    calls = 0
    local missing = objects.findWhenReady("/Game/Missing", function() error("unexpected") end,
        { attempts = 2, interval = 1, timer = timer })
    while #queue > 0 do local q = table.remove(queue, 1); q() end
    eq(missing.attempts, 2); eq(missing:isActive(), false)
    StaticFindObject, ExecuteWithDelay = oldFind, oldTimer
end)

test("objects: findWhenReady bounds options and suppresses callbacks after disable", function()
    local nan = 0 / 0
    for _, opts in ipairs({ { attempts = nan }, { attempts = math.huge }, { attempts = 601 },
        { interval = nan }, { interval = math.huge }, { interval = 60001 } }) do
        local ok = pcall(objects.findWhenReady, "/Game/Unused", function() end, opts)
        T.falsy(ok)
    end

    local oldFind, oldTimer = rawget(_G, "StaticFindObject"), rawget(_G, "ExecuteWithDelay")
    local queue = {}
    StaticFindObject = function() return { IsValid = function() return true end } end
    ExecuteWithDelay = function(_, fn) queue[#queue + 1] = fn end
    local oldGameThread = rawget(_G, "ExecuteInGameThread")
    ExecuteInGameThread = function(fn) queue[#queue + 1] = fn end
    local mod = { id = "ReadyDisabled", enabled = true, cleanups = {} }
    local timer = timerMod.forMod(mod, function() return mod.enabled ~= false end)
    local called = false
    local handle = objects.forMod(mod, timer).findWhenReady("/Game/Ready", function() called = true end)
    mod.enabled = false
    while #queue > 0 do local q = table.remove(queue, 1); q() end
    for _, cleanup in ipairs(mod.cleanups) do cleanup() end -- disabling a mod runs its cleanups
    T.falsy(called); T.falsy(handle:isActive())
    StaticFindObject, ExecuteWithDelay, ExecuteInGameThread = oldFind, oldTimer, oldGameThread
end)

test("data: persistence and debounce", function()
    local dir = T.tmpdir()
    local sched = {}
    local d = dataMod.new({ fs = fs, path = dir .. "data.json", id = "D", schedule = function(ms, f) sched[#sched + 1] = f end })
    eq(d.get("a", 5), 5)
    eq(d.set("a", 1), true); d.set("b", { x = 1 }); d.set("a", 2)
    eq(#sched, 1) -- debounced into one write
    eq(T.read(dir .. "data.json"), nil)
    sched[1]()
    eq(json.decode(T.read(dir .. "data.json")).a, 2)
    local d2 = dataMod.new({ fs = fs, path = dir .. "data.json", id = "D", schedule = function() end })
    eq(d2.get("a"), 2); eq(d2.get("b").x, 1)
    d2.delete("a"); d2.flush(); eq(json.decode(T.read(dir .. "data.json")).a, nil)
    d2.clear(); d2.flush(); eq(d2.get("b"), nil); eq(d2.all().a, nil)
    eq(json.decode(T.read(dir .. "data.json")).b, nil)
    local ok, err = d2.set("bad", function() end); eq(ok, false)
    eq(pcall(d2.set, "", 1), false)
    T.write(dir .. "broken.json", "{nope")
    local d3 = dataMod.new({ fs = fs, path = dir .. "broken.json", id = "D3", schedule = function() end })
    eq(d3.get("x", "dflt"), "dflt")
end)

test("events and export/import", function()
    local bus = eventsMod.newBus()
    local ma = { id = "A", enabled = true, dependencies = {} }
    local mb = { id = "B", enabled = true, dependencies = { "A" } }
    local mc = { id = "C", enabled = true, dependencies = {} }
    local evA, exA = eventsMod.forMod(ma, function() return ma.enabled end, bus)
    local evB, exB = eventsMod.forMod(mb, function() return mb.enabled end, bus)
    local _, exC = eventsMod.forMod(mc, function() return true end, bus)
    local got = {}
    local off = evB.on("A:ping", function(x) got[#got + 1] = x end)
    evB.on("A:boom", function() error("handler bug") end)
    eq(evA.emit("ping", 1), 1); eq(got[1], 1)
    eq(evA.emit("A:ping", 2), 1)
    eq(eventsMod.qualify("A", "x", false), "A:x")
    eq(pcall(evA.emit, "B:ping"), false)
    evA.emit("boom"); T.truthy(logged("handler for A:boom failed"))
    mb.enabled = false; evA.emit("ping", 3); eq(#got, 2); mb.enabled = true
    off(); evA.emit("ping", 4); eq(#got, 2)
    exA.export({ hello = function() return "hi" end })
    eq(exB.import("A").hello(), "hi")
    local r, why = exC.import("A"); eq(r, nil); T.contains(why, "dependencies")
    local r2, why2 = exB.import("Zed"); T.contains(why2, "dependencies")
    ma.enabled = false
    local r3, why3 = exB.import("A"); eq(r3, nil); T.contains(why3, "disabled")
end)

test("lang: candidates, interpolation, translations with fallback", function()
    local c = langMod.candidates("ja-JP"); eq(c[1], "ja-jp"); eq(c[2], "ja"); eq(c[3], "en")
    eq(#langMod.candidates("en"), 1)
    eq(langMod.interpolate("Hi {1} and {name} {x}", { "Bob", name = "N" }), "Hi Bob and N {x}")
    local dir = T.tmpdir()
    T.write(dir .. "lang/en.json", '{"hello":"Hello {1}","only_en":"EN"}')
    T.write(dir .. "lang/ja.json", '{"hello":"Konnichiwa {1}"}')
    local l = langMod.forMod({ id = "L", dir = dir }, fs, function() return "ja-JP" end)
    eq(l.current(), "ja-JP"); eq(l.t("hello", { "X" }), "Konnichiwa X"); eq(l.t("only_en"), "EN"); eq(l.t("zzz"), "zzz")
    l.set("de"); eq(l.t("hello", { "Y" }), "Hello Y")
    local none = langMod.forMod({ id = "L2", dir = dir }, fs, function() return nil end)
    eq(none.current(), "en")
end)

test("modenv wires the new API and keeps Mod.log callable", function()
    local m = { id = "Env", name = "Env", version = "1", dir = T.tmpdir(), handlers = { config = {}, title = {} },
        dependencies = {}, enabled = true }
    local depMsgs = {}
    local env, Mod = modenv.create(m, { fs = fs, getSetting = function() end, setSetting = function() end,
        noteDeprecation = function(_, msg) depMsgs[#depMsgs + 1] = msg end })
    eq(Mod.apiVersion, require("core.version"))
    eq(Mod.game.apiVersion, Mod.apiVersion)
    eq(Mod.dir, m.dir); eq(Mod.name, m.name); eq(Mod.loadStage, "ready")
    eq(Mod.anim.apiVersion, Mod.apiVersion); eq(Mod.assets.apiVersion, Mod.apiVersion)
    eq(Mod.audio.apiVersion, Mod.apiVersion); eq(Mod.media.apiVersion, Mod.apiVersion)
    eq(Mod.debug.modId, m.id)
    local marked = Mod.util.json.array({ 1, 2 })
    eq(Mod.util.json.decode(Mod.util.json.encode(marked))[2], 2)
    Mod.log("plain %d", 1); Mod.log.info("info"); Mod.log.warn("w"); Mod.log.error("e")
    T.truthy(logged("[Env] plain 1")); T.truthy(logged("[Env] WARN: w")); T.truthy(logged("[Env] ERROR: e"))
    local before = #T.logs
    Mod.log.debug("hidden"); eq(#T.logs, before)
    require("core.log").debugEnabled = true
    Mod.log.debug("shown"); T.truthy(logged("[Env] DEBUG: shown"))
    require("core.log").debugEnabled = false
    for _, k in ipairs({ "timer", "keys", "events", "util", "lang", "data" }) do eq(type(Mod[k]), "table", k) end
    for _, k in ipairs({ "hook", "onObject", "find", "findAll", "findByName", "isValid", "export", "import", "gameInfo" }) do
        eq(type(Mod[k]), "function", k)
    end
    eq(Mod.gameInfo().version, nil)
    Mod.key("x"); eq(#depMsgs, 1)
    T.truthy(#m.cleanups >= 1, "timer cleanup registered")
    for _, k in ipairs({ "debug", "enum", "text", "dialogue", "audio", "media", "world", "fx", "trophies", "route", "endings", "modes", "run" }) do
        T.truthy(Mod[k] ~= nil, "Mod." .. k)
    end
    eq(type(Mod.console), "function")
    for _, k in ipairs({ "toast", "panel", "subtitle", "message" }) do eq(type(Mod.ui[k]), "function", "Mod.ui." .. k) end
    for _, k in ipairs({ "souls", "player", "keys", "famRules", "fam", "levels" }) do eq(type(Mod.game[k]), "table", "Mod.game." .. k) end
end)

test("events and exports are removed with their owning mod", function()
    local bus = eventsMod.newBus()
    local owner = { id = "Owner", cleanups = {} }
    local other = { id = "Other", dependencies = { "Owner" }, cleanups = {} }
    local ev, exported = eventsMod.forMod(owner, function() return true end, bus)
    local _, imported = eventsMod.forMod(other, function() return true end, bus)
    local calls = 0
    local off = ev.on("signal", function() calls = calls + 1 end)
    exported.export({ version = 1 })
    exported.export({ version = 2 })
    eq(imported.import("Owner").version, 2)
    off() -- Explicit unsubscription and later teardown are both safe.
    ev.on("signal", function() calls = calls + 1 end)
    for i = #owner.cleanups, 1, -1 do owner.cleanups[i]() end
    eq(imported.import("Owner"), nil)
    eq(ev.emit("signal"), 0)
    eq(calls, 0)
    eq(next(bus.handlers), nil)
    eq(next(bus.exports), nil)
end)

test("timer cleanup invalidates already queued next-frame callbacks", function()
    local old = ExecuteInGameThread
    local queued
    ExecuteInGameThread = function(fn) queued = fn end
    local t = timerMod.forMod({ id = "Queued" }, function() return true end)
    local calls = 0
    t.nextFrame(function() calls = calls + 1 end)
    t.cancelAll()
    queued()
    eq(calls, 0)
    ExecuteInGameThread = old
end)

test("scheduling: Mod.gameThread, Mod.delay, Mod.nextTick cancel on reload and battleEnd", function()
    local saveD, saveE = rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    local delayed, ticks = {}, {}
    ExecuteWithDelay = function(ms, fn) delayed[#delayed + 1] = { ms = ms, fn = fn } end
    ExecuteInGameThread = function(fn) ticks[#ticks + 1] = fn end
    local function pumpTicks() local q = ticks; ticks = {}; for _, f in ipairs(q) do f() end end
    local function pumpDelays() local q = delayed; delayed = {}; for _, d in ipairs(q) do d.fn() end; pumpTicks() end

    local gameEvents = require("api.game_events")
    local bus = gameEvents.new()
    local m = { id = "Sched", enabled = true, cleanups = {} }
    local Mod = { id = "Sched", game = { on = function(ev, fn) return bus.on(ev, fn, "Sched") end } }
    local t, sched = timerMod.forMod(m, function() return m.enabled end, Mod)

    local ran = { gt = 0, nt = 0, dl = 0, modDl = 0 }
    local hGt = sched.gameThread(function() ran.gt = ran.gt + 1 end)
    local hNt = sched.nextTick(function() ran.nt = ran.nt + 1 end)
    local hDl = sched.delay(0.25, function() ran.dl = ran.dl + 1 end)
    local hMod = sched.delay(0.5, function() ran.modDl = ran.modDl + 1 end, { scope = "mod" })
    eq(delayed[1].ms, 250); eq(delayed[2].ms, 500)
    T.truthy(hGt:isActive()); T.truthy(hNt:isActive()); T.truthy(hDl:isActive()); T.truthy(hMod:isActive())

    -- battleEnd cancels battle-scoped nextTick & delay, but not mod-scoped delay or gameThread
    bus.emit("battleEnd", "win")
    T.falsy(hNt:isActive()); T.falsy(hDl:isActive()); T.truthy(hMod:isActive()); T.truthy(hGt:isActive())
    pumpDelays()
    eq(ran.gt, 1); eq(ran.nt, 0); eq(ran.dl, 0); eq(ran.modDl, 1)

    -- reload / teardown cancels everything (including gameThread & mod-scoped delay)
    local hGt2 = sched.gameThread(function() ran.gt = ran.gt + 1 end)
    local hMod2 = sched.delay(1.0, function() ran.modDl = ran.modDl + 1 end, { scope = "mod" })
    m.enabled = false
    t.cancelAll()
    T.falsy(hGt2:isActive()); T.falsy(hMod2:isActive())
    pumpDelays()
    eq(ran.gt, 1); eq(ran.modDl, 1)

    ExecuteWithDelay, ExecuteInGameThread = saveD, saveE
end)

test("timer: every stops when callback returns true and LoopAsync wheel cleans up on cancelAll", function()
    local saveD, saveE, saveL = rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread"), rawget(_G, "LoopAsync")
    local queue = {}
    ExecuteWithDelay = function(_, fn) queue[#queue + 1] = fn end
    ExecuteInGameThread = function(fn) fn() end
    local function pump() local q = queue; queue = {}; for _, f in ipairs(q) do f() end end

    local m = { id = "StopTrue", enabled = true, cleanups = {} }
    local t = timerMod.forMod(m, function() return m.enabled end)
    local ticks = 0
    local h = t.every(10, function()
        ticks = ticks + 1
        return ticks >= 2
    end)
    pump(); eq(ticks, 1); eq(h:isActive(), true)
    pump(); eq(ticks, 2); eq(h:isActive(), false)
    pump(); eq(ticks, 2)

    -- Test shared LoopAsync wheel path explicitly
    local loopFn, loopStarts = nil, 0
    _G.LoopAsync = function(_, fn) loopStarts = loopStarts + 1; loopFn = fn; return loopStarts end
    timerMod._forceLoopWheel = true
    timerMod._resetSharedWheel()
    local m2 = { id = "WheelMod", enabled = true, cleanups = {} }
    local t2 = timerMod.forMod(m2, function() return m2.enabled end)
    local ran = 0
    local h2 = t2.after(0, function() ran = ran + 1 end)
    local h3 = t2.every(10, function() ran = ran + 10 end)
    eq(loopStarts, 1)
    T.truthy(type(loopFn) == "function")
    eq(loopFn(), false) -- after(0) fired, every(10) still active
    eq(ran, 1)
    eq(h2:isActive(), false)
    eq(h3:isActive(), true)
    t2.cancelAll()
    eq(h3:isActive(), false)
    eq(loopFn(), true) -- wheel stops and frees single LoopAsync callback when empty

    timerMod._forceLoopWheel = nil
    timerMod._resetSharedWheel()
    ExecuteWithDelay, ExecuteInGameThread, LoopAsync = saveD, saveE, saveL
end)

test("events & ownership: manual unsubscribe removes deferred cleanup entry", function()
    local ownership = require("core.ownership")
    local bus = eventsMod.newBus()
    local m = { id = "SubSoak", enabled = true, cleanups = {} }
    local ev = eventsMod.forMod(m, function() return m.enabled end, bus)
    for _ = 1, 20 do
        local off = ev.on("ping", function() end)
        eq(#m.cleanups, 1)
        off()
        eq(#m.cleanups, 0)
    end
    for _ = 1, 20 do
        local removed = false
        local off = ownership.subscription(m, "test", function() removed = true; return true end)
        eq(#m.cleanups, 1)
        off()
        eq(removed, true)
        eq(#m.cleanups, 0)
    end
end)
