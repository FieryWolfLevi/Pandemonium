-- API-sweep gap closure for 1.3.3: public runtime functions, events and stable docs/types.
-- Offline mocks only; live engine behavior remains tracked in work/API_SWEEP_MATRIX.md.
local modenv = require("core.modenv")
local ownership = require("core.ownership")
local fs = require("core.fs")
local json = require("core.json")
local dataMod = require("api.moddata")
local animMod = require("api.anim")
local assetsMod = require("api.assets")
local mediaMod = require("api.media")
local debugMod = require("api.debug")
local eventLogger = require("core.event_logger")
local scenario = require("core.scenario")
local profilerMod = require("core.profiler")
local cutsceneMod = require("api.cutscene")
local effectsMod = require("api.effects")
local endingsMod = require("api.endings")
local drinksExt = require("api.game_drinks_ext")
local rulesExt = require("api.game_rules_ext")
local levelsExt = require("api.game_levels_ext")
local soulsMod = require("api.game_souls")
local runMod = require("api.run_state")
local statusMod = require("api.status")
local loaderMod = require("api.loader")
local conflictsMod = require("core.conflicts")
local modesMod = require("api.modes")
local randomMod = require("api.random")
local storageMod = require("api.storage")
local uiWidgets = require("api.ui_widgets")
local utilMod = require("api.util")
local worldMod = require("api.world")
local inputMod = require("api.input")
local cardsMod = require("api.game_cards_ext")
local battleMod = require("api.battle")
local countersMod = require("api.counters")
local netMod = require("api.net")
local coreVersion = require("core.version")
local TEST = T.test

local function newRecord(id, extra)
    local m = {
        id = id or "Sweep", name = id or "Sweep", version = "1.0.0", dir = T.tmpdir(),
        enabled = true, handlers = { config = {}, title = {} }, cleanups = {},
    }
    for k, v in pairs(extra or {}) do m[k] = v end
    return m
end

local function makeEnv(id, opts)
    opts = opts or {}
    local m = newRecord(id, opts.m)
    local api = {
        fs = fs, getSetting = function() return opts.setting end,
        setSetting = function() return true end, shared = opts.shared, storageRoot = opts.storageRoot,
    }
    if opts.api then for k, v in pairs(opts.api) do api[k] = v end end
    local env, Mod = modenv.create(m, api)
    return m, Mod, env
end

local function disable(m)
    m.enabled = false
    return ownership.drain(m.cleanups)
end

local function withGlobals(values, fn)
    local saved = {}
    for k, v in pairs(values) do saved[k] = rawget(_G, k); rawset(_G, k, v) end
    local ok, err = pcall(fn)
    for k in pairs(values) do rawset(_G, k, saved[k]) end
    if not ok then error(err, 0) end
end

local function fakePanel()
    local p = { destroyed = false, lines = {}, buttons = {} }
    function p:text(line) p.lines[#p.lines + 1] = line end
    function p:button(label, fn) p.buttons[#p.buttons + 1] = { label = label, fn = fn } end
    function p:destroy() p.destroyed = true end
    return p
end

local function fakeData()
    local values = {}
    return {
        values = values,
        get = function(k) return values[k] end,
        set = function(k, v) values[k] = v; return true end,
    }
end

-----------------------------------------------------------------------------------------------
-- Mod.anim
-----------------------------------------------------------------------------------------------
local function newAnim(opts)
    opts = opts or {}
    local state = { active = {}, played = {}, stopped = {}, timers = {}, handlers = {}, dispatched = {} }
    local inst = {
        valid = opts.instanceValid ~= false, isAnim = opts.instanceIsAnim ~= false,
        GetAddress = function() return opts.instanceAddress or 0x1001 end,
    }
    inst.IsValid = function() return inst.valid end
    inst.IsA = function(_, cls) return inst.isAnim and cls == "AnimInstance" end
    inst.Montage_Play = function(self, montage, rate, mode, start, stopAll)
        if opts.playThrows then error("play exploded") end
        if opts.playFails then return 0 end
        state.active[montage] = true
        state.played[#state.played + 1] = montage
        self.lastPlay = { montage = montage, rate = rate, mode = mode, start = start, stopAll = stopAll }
        return opts.duration or 1.5
    end
    inst.Montage_Stop = function(self, blendOut, montage)
        if opts.stopThrows then error("stop exploded") end
        state.stopped[#state.stopped + 1] = { montage = montage, blendOut = blendOut }
        state.active[montage] = false
        return true
    end
    inst.Montage_IsActive = function(_, montage) return state.active[montage] == true end

    local function montage(addr, name, valid, isAnim)
        return {
            IsValid = function() return valid ~= false end,
            IsA = function(_, cls) return (isAnim ~= false) and cls == "AnimMontage" end,
            GetAddress = function() return addr end,
        }
    end
    local m1 = montage(0x2001, "M1")
    local m2 = montage(0x2002, "M2")
    local fakeMod = { game = {}, timer = {} }
    function fakeMod.game.on(ev, fn)
        local list = state.handlers[ev] or {}
        state.handlers[ev] = list
        list[#list + 1] = fn
        return function()
            for i = #list, 1, -1 do
                if list[i] == fn then table.remove(list, i); return true end
            end
            return false
        end
    end
    function fakeMod.timer.after(sec, fn)
        local timer = { sec = sec, fn = fn, cancelled = false }
        state.timers[#state.timers + 1] = timer
        return { cancel = function() timer.cancelled = true end }
    end
    local m = newRecord(opts.id or "AnimSweep", { enabled = opts.enabled ~= false })
    local Mod = { anim = animMod.forMod(m, {}, fakeMod) }
    return Mod, m, inst, m1, m2, state
end

T.test("anim: apiVersion is the loader API semver", function()
    local Mod = newAnim()
    T.eq(Mod.anim.apiVersion, coreVersion)
    T.truthy(tostring(Mod.anim.apiVersion):match("^%d+%.%d+%.%d+$"))
    T.eq(Mod.anim.apiVersion, Mod.anim.apiVersion)
end)

T.test("anim: play validates inputs and starts tracked montage playback", function()
    local Mod, m, inst, m1 = newAnim()
    local handle, err = Mod.anim.play(inst, m1, { rate = 2, blendOut = 0.5 })
    T.truthy(handle, tostring(err))
    T.eq(handle.duration, 1.5)
    T.eq(inst.lastPlay.montage, m1)
    T.eq(inst.lastPlay.rate, 2)
    T.eq(inst.lastPlay.mode, 0)
    T.eq(inst.lastPlay.start, 0)
    T.eq(inst.lastPlay.stopAll, false)
    T.eq(inst.IsValid(), true)

    local badInstance, e1 = Mod.anim.play({ IsValid = function() return false end }, m1)
    T.eq(badInstance, nil); T.contains(e1, "valid AnimInstance")
    local badClass, e2 = Mod.anim.play({ IsValid = function() return true end, IsA = function() return false end }, m1)
    T.eq(badClass, nil); T.contains(e2, "not an AnimInstance")
    local badPath, e3 = Mod.anim.play(inst, "AM_NotCooked")
    T.eq(badPath, nil); T.contains(e3, "full cooked object path")
    local badMontage, e4 = Mod.anim.play(inst, { IsValid = function() return true end, IsA = function() return false end, GetAddress = function() return 9 end })
    T.eq(badMontage, nil); T.contains(e4, "not an AnimMontage")
    local badRate, e5 = Mod.anim.play(inst, m1, { rate = 0 })
    T.eq(badRate, nil); T.contains(e5, "rate")
    local badBlend, e6 = Mod.anim.play(inst, m1, { blendOut = -1 })
    T.eq(badBlend, nil); T.contains(e6, "blendOut")
    local badOpts, e7 = Mod.anim.play(inst, m1, "fast")
    T.eq(badOpts, nil); T.contains(e7, "options must be a table")
    m.enabled = false
    local disabled, e8 = Mod.anim.play(inst, m1)
    T.eq(disabled, nil); T.contains(e8, "mod is disabled")
end)

T.test("anim: stop interrupts a started pair and rejects unknown playback", function()
    local Mod, m, inst, m1, _m2, state = newAnim()
    local notStarted, err = Mod.anim.stop(inst, m1)
    T.eq(notStarted, false); T.contains(err, "has not started")
    local handle = assert(Mod.anim.play(inst, m1))
    T.eq(handle:stop(), true)
    T.eq(#state.stopped, 1)
    T.eq(state.stopped[1].montage, m1)
    T.eq(state.stopped[1].blendOut, 0.2)
    T.eq(handle:stop(), false)
    local ok, serr = Mod.anim.stop(inst, m1, 0.4)
    T.eq(ok, false, tostring(serr))
    local okBlend, berr = Mod.anim.stop(inst, m1, -5)
    T.eq(okBlend, false); T.contains(berr, "blendOut")
    local okInvalid, ierr = Mod.anim.stop({ IsValid = function() return false end }, m1)
    T.eq(okInvalid, false); T.contains(ierr, "valid AnimInstance")
    local h2 = assert(Mod.anim.play(inst, m1))
    m.enabled = false
    local okDisabled, derr = Mod.anim.stop(inst, m1)
    T.eq(okDisabled, false); T.contains(derr, "mod is disabled")
    T.eq(h2.duration, 1.5)
end)

T.test("anim: stopAll stops every active montage and reports the count", function()
    local Mod, m, inst, m1, m2, state = newAnim()
    T.truthy(Mod.anim.play(inst, m1))
    T.truthy(Mod.anim.play(inst, m2))
    local count, err = Mod.anim.stopAll()
    T.eq(count, 2, tostring(err))
    T.eq(#state.stopped, 2)
    T.eq(state.stopped[1].montage, m2)
    T.eq(state.stopped[2].montage, m1)
    local again = Mod.anim.stopAll()
    T.eq(again, 0)
    local h = assert(Mod.anim.play(inst, m1))
    m.enabled = false
    local n, why = Mod.anim.stopAll()
    T.eq(n, 0); T.contains(why, "mod is disabled")
    T.eq(h.duration, 1.5)
end)

T.test("anim: onPostMatch fires once per match, re-arms on the next tick and unsubscribes", function()
    local Mod, m, inst, m1, _m2, state = newAnim()
    local okCall, callErr = pcall(Mod.anim.onPostMatch, "not a function")
    T.eq(okCall, false); T.contains(tostring(callErr), "expects a function")
    local hits = {}
    local off = Mod.anim.onPostMatch(function(info) hits[#hits + 1] = info end)
    T.truthy(type(off) == "function")
    local function fire(info)
        for _, fn in ipairs({ table.unpack(state.handlers.matchEnd or {}) }) do fn(info) end
    end
    fire({ winner = "player" })
    fire({ winner = "fam" })
    T.eq(#hits, 1)
    T.eq(hits[1].winner, "player")
    local reset = state.timers[1]
    T.truthy(reset and reset.sec == 0)
    reset.fn()
    fire({ winner = "fam" })
    T.eq(#hits, 2); T.eq(hits[2].winner, "fam")
    T.eq(off(), true)
    T.eq(off(), false)
    fire({ winner = "player" })
    T.eq(#hits, 2)
    local m2 = newRecord("AnimDisabled", { enabled = false })
    local disabledMod = { anim = animMod.forMod(m2, {}, { game = {}, timer = {} }) }
    local noop = disabledMod.anim.onPostMatch(function() end)
    T.eq(noop(), false)
end)

-----------------------------------------------------------------------------------------------
-- Mod.assets / Mod.audio / Mod.media version fields
-----------------------------------------------------------------------------------------------
T.test("assets: apiVersion matches the loader API and invalid texture paths fail soft", function()
    local m = newRecord("AssetsSweep")
    local Mod = { log = { warn = function() end } }
    Mod.assets = assetsMod.forMod(m, {}, Mod)
    T.eq(Mod.assets.apiVersion, coreVersion)
    T.eq(Mod.assets.apiVersion, assetsMod.apiVersion)
    local tex, err = Mod.assets.texture("")
    T.eq(tex, nil); T.contains(err, "no path")
    local bad, badErr = Mod.assets.replace("target", "unsupported.obj")
    T.eq(bad, nil); T.truthy(badErr)
end)

T.test("media: audio and media apiVersion match the loader API and bad inputs fail soft", function()
    local m = newRecord("MediaSweep")
    local Mod = { log = { warn = function() end } }
    local out = mediaMod.forMod(m, {}, Mod)
    Mod.audio, Mod.media = out.audio, out.media
    T.eq(Mod.audio.apiVersion, coreVersion)
    T.eq(Mod.media.apiVersion, coreVersion)
    T.eq(Mod.audio.apiVersion, Mod.media.apiVersion)
    local played, perr = Mod.audio.play("")
    T.eq(played, nil); T.contains(perr, "asset path or a voice key")
    local restored, rerr = Mod.media.restore("missing")
    T.eq(restored, false); T.truthy(rerr)
end)

-----------------------------------------------------------------------------------------------
-- Mod.debug
-----------------------------------------------------------------------------------------------
T.test("debug: modId is the owning mod's id and isolated per mod", function()
    local m1, Mod1 = makeEnv("DebugSweepOne")
    local m2, Mod2 = makeEnv("DebugSweepTwo")
    T.eq(Mod1.debug.modId, "DebugSweepOne")
    T.eq(Mod2.debug.modId, "DebugSweepTwo")
    T.truthy(type(Mod1.debug.modId) == "string" and #Mod1.debug.modId > 0)
    disable(m1); disable(m2)
end)

T.test("debug: conflicts delegates to the loader conflict text and reports missing loader", function()
    local m = newRecord("DebugConflicts")
    local fakeMod = { loader = { conflictText = function() return "6 claim(s), 2 conflict(s)" end } }
    local Mod = { debug = debugMod.forMod(m, {}, fakeMod) }
    T.eq(Mod.debug.conflicts(), "6 claim(s), 2 conflict(s)")
    fakeMod.loader = nil
    local text, err = Mod.debug.conflicts()
    T.eq(text, nil); T.contains(err, "Mod.loader is unavailable")
end)

T.test("debug: eventLog clear empties the ring buffer and disable stops recording", function()
    eventLogger.reset()
    local m = newRecord("DebugEventLog")
    local Mod = { debug = debugMod.forMod(m, {}, { log = { warn = function() end } }) }
    T.eq(Mod.debug.eventLog.isEnabled(), false)
    T.eq(Mod.debug.eventLog.record("game", "whileOff", 1), false)
    T.eq(Mod.debug.eventLog.enable({ maxEntries = 5 }), true)
    T.eq(Mod.debug.eventLog.record("game", "first", 1), true)
    T.eq(Mod.debug.eventLog.record("game", "second", 2), true)
    local cleared = Mod.debug.eventLog.clear()
    T.eq(cleared, 2)
    T.eq(#Mod.debug.eventLog.entries(), 0)
    T.eq(Mod.debug.eventLog.record("game", "third", 3), true)
    T.eq(#Mod.debug.eventLog.entries(), 1)
    T.eq(Mod.debug.eventLog.disable(), true)
    T.eq(Mod.debug.eventLog.isEnabled(), false)
    T.eq(Mod.debug.eventLog.record("game", "afterDisable", 4), false)
    local entries = Mod.debug.eventLog.entries()
    T.eq(#entries, 1); T.eq(entries[1].event, "third")
    eventLogger.reset()
end)

T.test("debug: profiler show/hide owns a single panel and write emits txt and json", function()
    local shared = require("core.profiler").shared
    shared.disable(); shared.reset()
    local m = newRecord("DebugProfiler")
    local panels = {}
    local fakeMod = {
        log = { warn = function() end },
        ui = { panel = function(opts)
            local p = fakePanel(); p.opts = opts; panels[#panels + 1] = p; return p
        end },
    }
    local Mod = { debug = debugMod.forMod(m, {}, fakeMod) }
    local panel, perr = Mod.debug.profiler.show({ title = "Test", top = 2 })
    T.truthy(panel, tostring(perr))
    T.eq(#panels, 1)
    T.eq(shared.isEnabled(), true)
    T.eq(Mod.debug.profiler.hide(), true)
    T.eq(panel.destroyed, true)
    T.eq(Mod.debug.profiler.hide(), false)

    local dump = PNDM.paths.dump
    local dir = T.tmpdir()
    PNDM.paths.dump = dir
    local paths, werr = Mod.debug.profiler.write("sweep-profile")
    T.truthy(paths, tostring(werr))
    T.contains(assert(T.read(paths.text)), "Pandemonium profiler")
    local snap = json.decode(assert(T.read(paths.json)))
    T.truthy(snap); T.eq(snap.enabled, true)
    PNDM.paths.dump = ""
    local none, nerr = Mod.debug.profiler.write("sweep-profile")
    T.eq(none, nil); T.contains(nerr, "dump folder is not available")
    PNDM.paths.dump = dump
    shared.disable(); shared.reset()
end)

T.test("debug: scenario begin/finish run cleanups and reload reports registry state", function()
    scenario.resetState()
    local m = newRecord("DebugScenario")
    local Mod = { debug = debugMod.forMod(m, {}, { log = { warn = function() end } }) }
    local okBegin, beginErr = pcall(Mod.debug.scenario.begin, "")
    T.eq(okBegin, false); T.contains(tostring(beginErr), "non-empty")
    local st = Mod.debug.scenario.begin("sweep_case")
    T.eq(st.active, true); T.eq(st.name, "sweep_case")
    local order = {}
    T.eq(Mod.debug.scenario.defer("first", function() order[#order + 1] = "first" end), true)
    T.eq(Mod.debug.scenario.defer("second", function() order[#order + 1] = "second" end), true)
    local summary = Mod.debug.scenario.finish()
    T.eq(summary.cleanupOk, true)
    T.eq(table.concat(order, ","), "second,first")
    T.eq(Mod.debug.scenario.status().active, false)

    local saved = package.loaded["core.registry"]
    package.loaded["core.registry"] = { reload = function() return { ok = true, status = "reloaded" } end }
    local reloaded = Mod.debug.scenario.reload()
    T.eq(reloaded.ok, true); T.eq(reloaded.status, "reloaded")
    package.loaded["core.registry"] = {}
    local unavailable = Mod.debug.scenario.reload()
    T.eq(unavailable.ok, false); T.eq(unavailable.status, "unavailable")
    package.loaded["core.registry"] = saved
    scenario.resetState()
end)

-----------------------------------------------------------------------------------------------
-- Mod.counters
-----------------------------------------------------------------------------------------------
T.test("counters: set clamps and persists, has distinguishes defined from missing", function()
    local dir = T.tmpdir()
    local Mod = { data = dataMod.new({ fs = fs, path = dir .. "data.json", id = "CounterSweep" }) }
    local m = newRecord("CounterSweep", { dir = dir })
    Mod.counters = countersMod.forMod(m, {}, Mod)
    T.eq(Mod.counters.has("wins"), false)
    T.truthy(Mod.counters.define("wins", { min = 0, max = 10, initial = 2 }))
    T.eq(Mod.counters.has("wins"), true)
    T.eq(Mod.counters.has("missing"), false)
    T.eq(Mod.counters.get("wins"), 2)
    T.eq(Mod.counters.set("wins", 7), 7)
    T.eq(Mod.counters.set("wins", 99), 10)
    T.eq(Mod.counters.set("wins", -5), 0)
    local ok, verr = pcall(Mod.counters.set, "wins", "bad")
    T.eq(ok, false); T.contains(tostring(verr), "value must be a number")
    local bad, berr = pcall(Mod.counters.set, "missing", 1)
    T.eq(bad, false); T.contains(tostring(berr), "unknown counter")
    T.truthy(Mod.data.flush())
    local data2 = dataMod.new({ fs = fs, path = dir .. "data.json", id = "CounterSweep" })
    local Mod2 = { data = data2, counters = countersMod.forMod(m, {}, { data = data2 }) }
    Mod2.counters.define("wins", { min = 0, max = 10, initial = 2 })
    T.eq(Mod2.counters.get("wins"), 0)
end)

T.test("counters: resetRun resets only run-scoped counters", function()
    local Mod = { data = fakeData() }
    local resets = {}
    Mod.run = { onReset = function(fn) resets[#resets + 1] = fn; return function() end end }
    local m = newRecord("CounterRun")
    Mod.counters = countersMod.forMod(m, {}, Mod)
    Mod.counters.define("wins", { scope = "forever" })
    Mod.counters.define("floor", { scope = "run" })
    Mod.counters.define("streak", { scope = "run", initial = 1 })
    Mod.counters.set("wins", 5)
    Mod.counters.set("floor", 4)
    Mod.counters.set("streak", 7)
    local count = Mod.counters.resetRun()
    T.eq(count, 2)
    T.eq(Mod.counters.get("wins"), 5)
    T.eq(Mod.counters.get("floor"), 0)
    T.eq(Mod.counters.get("streak"), 1)
    T.eq(#resets, 1)
    Mod.counters.set("floor", 3)
    resets[1]({ reason = "perdition" })
    T.eq(Mod.counters.get("floor"), 0)
    T.eq(Mod.counters.get("wins"), 5)
end)

-----------------------------------------------------------------------------------------------
-- Mod.data.clear
-----------------------------------------------------------------------------------------------
T.test("data: clear removes every key and persists an empty object", function()
    local m, Mod = makeEnv("DataSweep")
    T.truthy(Mod.data.set("one", 1))
    T.truthy(Mod.data.set("nested", { a = { b = 2 } }))
    Mod.data.clear()
    T.eq(Mod.data.get("one", "missing"), "missing")
    T.eq(Mod.data.get("nested", "missing"), "missing")
    T.eq(next(Mod.data.all()), nil)
    T.truthy(Mod.data.flush())
    local m2, Mod2 = makeEnv("DataSweep", { m = { dir = m.dir } })
    T.eq(next(Mod2.data.all()), nil)
    local ok, err = pcall(Mod.data.set, "", 1)
    T.eq(ok, false); T.contains(tostring(err), "non-empty string")
    disable(m); disable(m2)
end)

-----------------------------------------------------------------------------------------------
-- Mod.cutscene.stop
-----------------------------------------------------------------------------------------------
T.test("cutscene: stop interrupts an active cutscene once with the given reason", function()
    cutsceneMod._reset()
    local m, Mod = makeEnv("CutsceneStop")
    local interrupted, completed = {}, {}
    local h = assert(Mod.cutscene.play({
        source = function() end, hideHud = false,
        onInterrupt = function(reason) interrupted[#interrupted + 1] = reason end,
        onComplete = function(ok, reason) completed[#completed + 1] = { ok = ok, reason = reason } end,
    }))
    T.eq(Mod.cutscene.isPlaying(), true)
    T.eq(Mod.cutscene.current(), h)
    T.eq(Mod.cutscene.stop("menu"), true)
    T.eq(Mod.cutscene.isPlaying(), false)
    T.eq(#interrupted, 1); T.eq(interrupted[1], "menu")
    T.eq(#completed, 1); T.eq(completed[1].ok, false); T.eq(completed[1].reason, "menu")
    T.eq(h:isPlaying(), false)
    local again = Mod.cutscene.stop()
    T.eq(again, false)
    disable(m)
    cutsceneMod._reset()
end)

-----------------------------------------------------------------------------------------------
-- Mod.effects.describe
-----------------------------------------------------------------------------------------------
T.test("effects: describe formats string and object targets and tolerates bad objects", function()
    local shared = effectsMod.newShared()
    local m = newRecord("EffectDescribe")
    local Mod = { effects = effectsMod.forMod(m, { shared = shared }, {}) }
    T.eq(Mod.effects.describe("player"), "player")
    local target = { GetFullName = function() return "/Game/Bacchus/Drink/DA_X.DA_X" end }
    T.eq(Mod.effects.describe(target), "/Game/Bacchus/Drink/DA_X.DA_X")
    local bad = { GetFullName = function() error("broken") end }
    T.eq(Mod.effects.describe(bad), tostring(bad))
    T.eq(Mod.effects.describe(nil), "nil")
    local id = Mod.effects.define("burn", { apply = function() end })
    local handle = assert(Mod.effects.apply(id, target))
    T.eq(handle.id, "EffectDescribe:burn")
    T.eq(Mod.effects.describe(target), "/Game/Bacchus/Drink/DA_X.DA_X")
end)

-----------------------------------------------------------------------------------------------
-- Mod.endings.clearUnlocked
-----------------------------------------------------------------------------------------------
T.test("endings: clearUnlocked clears one or all custom unlocks and rejects bad input", function()
    local store = {}
    local m = newRecord("EndingsSweep")
    local fakeMod = {
        data = { get = function(k) return store[k] end, set = function(k, v) store[k] = v; return true end },
        run = { reset = function() end }, route = { clearRun = function() end },
    }
    local Mod = { endings = endingsMod.forMod(m, {}, fakeMod, { lifecycle = false }) }
    T.eq(Mod.endings.event, "ending")
    T.eq(#Mod.endings.headings, 4)
    local vanilla = Mod.endings.vanilla
    T.eq(#vanilla, 11); T.eq(vanilla[1].id, "END_000")
    T.truthy(Mod.endings.add({ id = "SWEEP_ONE", title = "One", heading = "HAPPY" }))
    T.truthy(Mod.endings.add({ id = "SWEEP_TWO", title = "Two", heading = "BAD" }))
    T.truthy(Mod.endings.unlock("SWEEP_ONE"))
    T.truthy(Mod.endings.unlock("SWEEP_TWO"))
    T.eq(Mod.endings.isUnlocked("SWEEP_ONE"), true)
    T.eq(Mod.endings.clearUnlocked("SWEEP_ONE"), true)
    T.eq(Mod.endings.isUnlocked("SWEEP_ONE"), false)
    T.eq(Mod.endings.isUnlocked("SWEEP_TWO"), true)
    local okId, idErr = Mod.endings.clearUnlocked(5)
    T.eq(okId, false); T.contains(idErr, "id must be a string")
    T.eq(Mod.endings.clearUnlocked(), true)
    T.eq(Mod.endings.isUnlocked("SWEEP_TWO"), false)
    m.enabled = false
    local disabled, derr = Mod.endings.clearUnlocked()
    T.eq(disabled, false); T.contains(derr, "mod is disabled")
end)

-----------------------------------------------------------------------------------------------
-- Mod.loadStage / Mod.name / Mod.dir
-----------------------------------------------------------------------------------------------
T.test("modenv: metadata fields expose name, dir and loadStage per mod", function()
    local dir1 = T.tmpdir()
    local m1, Mod1 = makeEnv("MetaOne", { m = { name = "Visible One", dir = dir1, loadStage = "early" } })
    local m2, Mod2 = makeEnv("MetaTwo", { m = { name = "Visible Two", dir = T.tmpdir() } })
    T.eq(Mod1.name, "Visible One")
    T.eq(Mod2.name, "Visible Two")
    T.eq(Mod1.dir, dir1)
    T.eq(Mod1.loadStage, "early")
    T.eq(Mod2.loadStage, "ready")
    T.eq(Mod1.id, "MetaOne"); T.eq(Mod2.id, "MetaTwo")
    disable(m1); disable(m2)
end)

-----------------------------------------------------------------------------------------------
-- Mod.loader
-----------------------------------------------------------------------------------------------
T.test("loader: get copies mod info, conflicts reports claims and inspectConflict explains one id", function()
    local C = conflictsMod.new()
    T.eq(C.claim("drink", 3001, "A"), true)
    local okClaim = C.claim("drink", 3001, "B")
    T.eq(okClaim, false)
    local mods = {
        { id = "A", name = "Alpha", version = "1.0.0", enabled = true, state = "loaded", warnings = { "warn A" } },
        { id = "B", name = "Beta", version = "2.0.0", enabled = false, state = "disabled", warnings = {} },
    }
    local R = {
        list = function() return mods end,
        get = function(id) for _, info in ipairs(mods) do if info.id == id then return info end end end,
        conflictReport = function() return C.report() end,
        inspectConflict = function(kind, id) return C.inspect(kind, id) end,
    }
    local m = newRecord("LoaderSweep")
    local Mod = { loader = loaderMod.forMod(m, { shared = { registry = R } }, {}) }
    local info = Mod.loader.get("A")
    T.truthy(info); T.eq(info.name, "Alpha"); T.eq(info.enabled, true)
    T.eq(#info.warnings, 1)
    info.enabled = false; info.warnings[1] = "mutated"
    T.eq(mods[1].enabled, true); T.eq(mods[1].warnings[1], "warn A")
    T.eq(Mod.loader.get("missing"), nil)
    local report = Mod.loader.conflicts()
    T.eq(report.claims, 2)
    T.eq(#report.conflicts, 1); T.eq(report.conflicts[1].id, "3001")
    local one = Mod.loader.inspectConflict("drink", 3001)
    T.eq(one.conflict, true); T.eq(#one.owners, 2)
    local okKind, kindErr = pcall(Mod.loader.inspectConflict, "", 3001)
    T.eq(okKind, false); T.contains(tostring(kindErr), "kind must be text")
    local okMissingId = pcall(Mod.loader.inspectConflict, "drink", nil)
    T.eq(okMissingId, false)
    local missingMod = { loader = loaderMod.forMod(newRecord("LoaderNoRegistry"), {}, {}) }
    local noReport, nerr = missingMod.loader.conflicts()
    T.eq(noReport, nil); T.contains(nerr, "unavailable")
    local noInspect, ierr = missingMod.loader.inspectConflict("drink", 3001)
    T.eq(noInspect, nil); T.contains(ierr, "unavailable")
end)

-----------------------------------------------------------------------------------------------
-- Mod.modes.stop
-----------------------------------------------------------------------------------------------
T.test("modes: stop closes the active isolated session and is idempotent", function()
    local prevFind = rawget(_G, "FindFirstOf")
    local prevReg = rawget(_G, "RegisterHook")
    local prevUnreg = rawget(_G, "UnregisterHook")
    local hooks, nextId = {}, 1
    rawset(_G, "FindFirstOf", nil)
    rawset(_G, "RegisterHook", function(path, fn)
        local id = nextId; nextId = nextId + 1
        hooks[id] = { path = path, fn = fn }
        return id
    end)
    rawset(_G, "UnregisterHook", function(id) hooks[id] = nil; return true end)
    local m, Mod = makeEnv("ModesStop", { storageRoot = T.tmpdir() })
    T.eq(Mod.modes.add({ id = "sprint", name = "Sprint", rounds = 10, level = 2, startCoins = 25, save = "sandbox" }), true)
    local session = assert(Mod.modes.launch("sprint"))
    T.eq(Mod.modes.active(), session)
    T.eq(session:isActive(), true)
    T.eq(Mod.modes.stop(), true)
    T.eq(session:isActive(), false)
    T.eq(Mod.modes.active(), nil)
    T.eq(Mod.modes.stop(), true)
    T.eq(Mod.modes.launch("unknown"), nil)
    T.eq(next(hooks), nil)
    rawset(_G, "FindFirstOf", prevFind)
    rawset(_G, "RegisterHook", prevReg)
    rawset(_G, "UnregisterHook", prevUnreg)
    disable(m)
end)

-----------------------------------------------------------------------------------------------
-- Mod.random
-----------------------------------------------------------------------------------------------
T.test("random: float returns deterministic unit values and getSeed reports the root seed", function()
    local m = newRecord("RandomFloat")
    local Mod = { random = randomMod.forMod(m, { now = function() return 12345 end }, {}) }
    local seed = Mod.random.seed("sweep-seed")
    T.truthy(seed ~= nil)
    T.eq(Mod.random.getSeed(), seed)
    local a = { Mod.random.float(), Mod.random.float(), Mod.random.float() }
    Mod.random.seed("sweep-seed")
    local b = { Mod.random.float(), Mod.random.float(), Mod.random.float() }
    T.eq(table.concat(a, ","), table.concat(b, ","))
    for _, v in ipairs(a) do T.truthy(v >= 0 and v < 1) end
    local bad, err = Mod.random.seed({})
    T.eq(bad, nil); T.contains(err, "number or a string")
    local empty, eerr = Mod.random.seed("")
    T.eq(empty, nil); T.contains(eerr, "empty")
end)

T.test("random: range stays within bounds and rejects inverted ranges", function()
    local m = newRecord("RandomRange")
    local Mod = { random = randomMod.forMod(m, {}, {}) }
    Mod.random.seed(7)
    for _ = 1, 50 do
        local v = Mod.random.range(2.5, 4.5)
        T.truthy(v >= 2.5 and v <= 4.5)
    end
    T.eq(Mod.random.range(3, 3), 3)
    local ok, err = pcall(Mod.random.range, 5, 1)
    T.eq(ok, false); T.contains(tostring(err), "lo <= hi")
    local bad = pcall(Mod.random.range, "1", 2)
    T.eq(bad, false)
end)

T.test("random: seedFromRun derives from Mod.run.id and rejects a missing run", function()
    local m = newRecord("RandomRun")
    local inner = { run = { id = function() return "run-42" end } }
    local Mod = { random = randomMod.forMod(m, {}, inner) }
    local seed = Mod.random.seedFromRun("floor")
    T.truthy(seed ~= nil)
    T.eq(Mod.random.seedInput(), "run-42|floor")
    local direct = randomMod.forMod(m, {}, {})
    T.eq(direct.seed("run-42|floor"), seed)
    inner.run = nil
    local seed2, err = Mod.random.seedFromRun()
    T.eq(seed2, nil); T.contains(err, "Mod.run is unavailable")
    inner.run = { id = function() return nil end }
    local none, nerr = Mod.random.seedFromRun()
    T.eq(none, nil); T.contains(nerr, "no run id")
end)

-----------------------------------------------------------------------------------------------
-- Mod.run
-----------------------------------------------------------------------------------------------
T.test("run: load/started/track/handlers expose the per-run store and close clears handlers", function()
    local data = fakeData()
    local now = 1000
    local m = newRecord("RunSweep")
    local Mod = { run = runMod.create({
        data = data, now = function() return now end, id = "R",
        alive = function() return m.enabled ~= false end,
    }) }
    T.eq(Mod.run.started(), 1000)
    T.eq(Mod.run.set("key", "value"), true)
    local rec = Mod.run.load()
    T.truthy(rec); T.eq(rec.id, "1000#1"); T.eq(rec.values.key, "value")
    local seen = {}
    local off = Mod.run.onReset(function(ctx) seen[#seen + 1] = ctx end)
    T.eq(type(Mod.run.handlers), "table")
    T.eq(#Mod.run.handlers, 1)
    T.eq(Mod.run.track({ level = 3, round = 5 }), true)
    rec = Mod.run.load()
    T.eq(rec.level, 3); T.eq(rec.round, 5)
    T.eq(Mod.run.track({ level = "bad" }), false)
    T.eq(Mod.run.track("bad"), false)
    now = 2000
    local newId = Mod.run.reset("manual")
    T.eq(newId, "2000#2")
    T.eq(Mod.run.started(), 2000)
    T.eq(#seen, 1); T.eq(seen[1].reason, "manual")
    T.eq(seen[1].previousId, "1000#1")
    T.eq(Mod.run.handlers[1] ~= nil, true)
    T.eq(off(), true)
    T.eq(#Mod.run.handlers, 0)
    T.truthy(Mod.run.onReset(function() end))
    T.eq(#Mod.run.handlers, 1)
    Mod.run.close()
    T.eq(#Mod.run.handlers, 0)
    m.enabled = false
    T.eq(Mod.run.track({ level = 4, round = 1 }), false)
end)

-----------------------------------------------------------------------------------------------
-- Mod.status
-----------------------------------------------------------------------------------------------
T.test("status: get and tickTurn read remaining turns and expire exactly once", function()
    local bus = require("api.game_events").new()
    local m = newRecord("StatusSweep")
    local rec = { id = "StatusSweep", enabled = true, cleanups = {} }
    local fakeMod = { game = { on = function(ev, fn) return bus.on(ev, fn, rec.id) end } }
    local Mod = { status = statusMod.forMod(rec, { now = function() return 100 end }, fakeMod) }
    T.eq(Mod.status.get("burn"), nil)
    T.eq(Mod.status.get(""), nil)
    local expired = {}
    local h = assert(Mod.status.apply({
        id = "burn", turns = 2, stacks = 3,
        onExpire = function(_, reason) expired[#expired + 1] = reason end,
    }))
    local got = Mod.status.get("burn")
    T.truthy(got); T.eq(got, h); T.eq(got:getStacks(), 3); T.eq(got.remainingTurns, 2)
    T.eq(Mod.status.tickTurn(1), 0)
    T.eq(h.remainingTurns, 1)
    T.eq(Mod.status.tickTurn(1), 1)
    T.eq(Mod.status.get("burn"), nil)
    T.eq(#expired, 1); T.eq(expired[1], "turns")
    T.eq(Mod.status.tickTurn(0), 0)
    T.eq(Mod.status.tickTurn(99), 0)
    T.eq(rec.enabled, true)
end)

T.test("status: clear removes statuses for one target or all targets and reports the count", function()
    local m = newRecord("StatusClear")
    local rec = { id = "StatusClear", enabled = true, cleanups = {} }
    local Mod = { status = statusMod.forMod(rec, {}, { game = { on = function() return function() end end } }) }
    assert(Mod.status.apply({ id = "burn", target = "player", turns = 2 }))
    assert(Mod.status.apply({ id = "burn", target = "fam", turns = 2 }))
    assert(Mod.status.apply({ id = "slow", target = "player" }))
    T.eq(Mod.status.clear("player"), 2)
    T.eq(Mod.status.get("burn", "player"), nil)
    T.eq(Mod.status.get("slow", "player"), nil)
    T.truthy(Mod.status.get("burn", "fam"))
    T.eq(Mod.status.clear(), 1)
    T.eq(Mod.status.get("burn", "fam"), nil)
    T.eq(Mod.status.clear("player"), 0)
    rec.enabled = false
    T.truthy(ownership.drain(rec.cleanups))
end)

-----------------------------------------------------------------------------------------------
-- Mod.storage
-----------------------------------------------------------------------------------------------
T.test("storage: list and delete operate on one namespace and reject bad names", function()
    local root = T.tmpdir()
    local m, Mod = makeEnv("StorageSweep", { storageRoot = root })
    local a = assert(Mod.storage.open({ name = "alpha", version = 1 }))
    local b = assert(Mod.storage.open({ name = "beta", version = 1 }))
    a:set("k", 1); b:set("k", 2)
    a:close(); b:close()
    T.write(root .. "StorageSweep/not-json.txt", "ignored")
    T.write(root .. "StorageSweep/bad name.json", "{}")
    local list = Mod.storage.list()
    T.eq(table.concat(list, ","), "alpha,beta")
    T.eq(Mod.storage.delete("alpha"), true)
    T.eq(table.concat(Mod.storage.list(), ","), "beta")
    T.eq(Mod.storage.delete("alpha"), true)
    local bad, err = Mod.storage.delete("../escape")
    T.eq(bad, nil); T.contains(err, "invalid store name")
    local m2, Mod2 = makeEnv("StorageSweep", { storageRoot = root })
    local recreated = assert(Mod2.storage.open({ name = "alpha", version = 1 }))
    T.eq(recreated:get("k", "fresh"), "fresh")
    T.eq(table.concat(Mod.storage.list(), ","), "beta")
    m.enabled = false
    local disabled, derr = Mod.storage.delete("beta")
    T.eq(disabled, nil); T.contains(derr, "mod is disabled")
    disable(m); disable(m2)
end)

-----------------------------------------------------------------------------------------------
-- Mod.ui.title.restore
-----------------------------------------------------------------------------------------------
T.test("ui: title.restore turns off every customization and returns the restored count", function()
    uiWidgets.setTitleAdapter(nil)
    withGlobals({ FindFirstOf = nil }, function()
        local m = newRecord("TitleRestore")
        local Mod = { ui = uiWidgets.forMod(m, {}, nil) }
        local hidden = 0
        local ok1, h1 = Mod.ui.title.customize({ onHide = function() hidden = hidden + 1 end })
        local ok2, h2 = Mod.ui.title.customize({ onHide = function() hidden = hidden + 1 end })
        T.truthy(ok1); T.truthy(ok2)
        T.eq(h1:isActive(), true); T.eq(h2:isActive(), true)
        local ok, count = Mod.ui.title.restore()
        T.eq(ok, true); T.eq(count, 2)
        T.eq(h1:isActive(), false); T.eq(h2:isActive(), false)
        T.eq(hidden, 2)
        local okAgain, countAgain = Mod.ui.title.restore()
        T.eq(okAgain, true); T.eq(countAgain, 0)
        m.enabled = false
        local disabled, derr = Mod.ui.title.customize({ onHide = function() end })
        T.eq(disabled, false); T.contains(derr, "mod disabled")
        T.truthy(ownership.drain(m.cleanups))
    end)
    uiWidgets.setTitleAdapter(nil)
end)

-----------------------------------------------------------------------------------------------
-- Mod.util.json.array
-----------------------------------------------------------------------------------------------
T.test("util: json.array marks empty and non-empty tables as JSON arrays", function()
    local Mod = { util = utilMod }
    local empty = Mod.util.json.array()
    T.eq(json.encode(empty, false), "[]")
    local list = Mod.util.json.array({ 1, "two", { 3 } })
    T.eq(json.encode(list, false), '[1,"two",[3]]')
    local decoded = json.decode('[1,2,3]')
    T.eq(#decoded, 3)
    T.eq(json.encode({}, false), "{}")
    local marker = Mod.util.json.array({})
    T.eq(getmetatable(marker) ~= nil, true)
    T.eq(json.encode(Mod.util.json.decode("[]"), false), "[]")
end)

-----------------------------------------------------------------------------------------------
-- Mod.world.removeInteractable
-----------------------------------------------------------------------------------------------
T.test("world: removeInteractable removes one entry, hides it and rejects unknown or disabled calls", function()
    worldMod._reset()
    local m = newRecord("WorldRemove")
    local Mod = { world = worldMod.forMod(m, {}, {}).world }
    local h = assert(Mod.world.addInteractable({
        id = "sweep_note", label = "Sweep Note", room = "bar",
        location = { x = 1, y = 2, z = 3 }, onInteract = function() return "ok" end,
    }))
    T.truthy(h)
    T.eq(#Mod.world.interactables("bar"), 1)
    T.eq(Mod.world.removeInteractable("sweep_note"), true)
    T.eq(#Mod.world.interactables(), 0)
    local again, err = Mod.world.removeInteractable("sweep_note")
    T.eq(again, false); T.contains(err, "unknown interactable")
    local okAdd = assert(Mod.world.addInteractable({ id = "second", onInteract = function() end }))
    T.truthy(okAdd)
    m.enabled = false
    local disabled, derr = Mod.world.removeInteractable("second")
    T.eq(disabled, false); T.contains(derr, "mod is disabled")
    worldMod._reset()
end)

-----------------------------------------------------------------------------------------------
-- Mod.input.isSteamDeck
-----------------------------------------------------------------------------------------------
T.test("input: isSteamDeck reports environment and gamepad evidence honestly", function()
    local function deck(opts)
        local m = newRecord("InputSweep")
        local fakeMod = {}
        local I = inputMod.forMod(m, {}, fakeMod, opts)
        fakeMod.input = I
        return fakeMod, m
    end
    local env = function(values) return function(name) return values[name] end end
    local Mod, m = deck({ env = env({ SteamDeck = "1" }) })
    local deckFlag, evidence = Mod.input.isSteamDeck()
    T.eq(deckFlag, true); T.eq(evidence[1], "SteamDeck=1")

    local Mod2 = deck({ env = env({ SteamGameId = "1", SteamOS = "1" }), find = function() return { IsValid = function() return true end, GetCurrentGamepadName = function() return "XInput" end } end })
    local flag2, ev2 = Mod2.input.isSteamDeck()
    T.eq(flag2, true); T.eq(ev2[1], "SteamOS=1")

    local Mod3 = deck({ env = env({}), find = function() return { IsValid = function() return true end, GetCurrentGamepadName = function() return "Steam Deck Controller" end } end })
    local flag3, ev3 = Mod3.input.isSteamDeck()
    T.eq(flag3, true); T.contains(ev3[1], "gamepad=")

    local Mod4 = deck({ env = env({}), find = function() return { IsValid = function() return true end, GetCurrentGamepadName = function() return "XInput" end } end })
    local flag4, ev4 = Mod4.input.isSteamDeck()
    T.eq(flag4, false); T.eq(#ev4, 0)
end)

-----------------------------------------------------------------------------------------------
-- Mod.battle.removeTempCard
-----------------------------------------------------------------------------------------------
T.test("battle: removeTempCard removes the tracked token and ignores stale or non-token values", function()
    local function uobj(props)
        props.IsValid = function() return true end
        props.GetAddress = function() return tostring(props) end
        props.GetFullName = function() return props._fullName or "Fake" end
        return props
    end
    local hand = {}
    local pp = uobj({
        MakeSkillItemInstance = function(_, base) return uobj({ SkillItemID = base.SkillItemID }) end,
        AddCurrentSkillItemAllowOverLimit = function(_, inst) hand[#hand + 1] = inst end,
        RemoveCurrentSkillItem = function(_, inst)
            for i = #hand, 1, -1 do if hand[i] == inst then table.remove(hand, i); break end end
        end,
        NotifyCurrentSkillItemsRearranged = function() end,
        GetCurrentSkillItems = function()
            local arr = { _s = hand }
            arr.GetArrayNum = function(self) return #self._s end
            setmetatable(arr, { __index = function(t, k) if type(k) == "number" then return rawget(t, "_s")[k] end end })
            return arr
        end,
    })
    local base = uobj({ _fullName = "/Game/DA_SkillItemV2_0002", SkillItemID = 2 })
    local ctrl = battleMod.new({
        game = { on = function() return function() end end, state = function() return { inGame = true } end },
        isValid = function(o) return type(o) == "table" and o.IsValid ~= nil end,
        findAll = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { base } end
            return {}
        end,
        registerHook = function() return 1, 1 end,
    })
    local Mod = { battle = ctrl }
    local tok, err = ctrl.addTempCard(2, { turns = 1 })
    T.truthy(tok, tostring(err))
    T.eq(#hand, 1)
    T.eq(Mod.battle.removeTempCard(tok), true)
    T.eq(tok:isActive(), false)
    T.eq(#hand, 0)
    local again, aerr = Mod.battle.removeTempCard(tok)
    T.eq(again, false); T.contains(aerr, "not active")
    T.eq(Mod.battle.removeTempCard("not a token"), false)
    T.eq(Mod.battle.removeTempCard(nil), false)
end)

-----------------------------------------------------------------------------------------------
-- Mod.game.rules.clear
-----------------------------------------------------------------------------------------------
T.test("game: rules.clear restores the previous rule value for the owning mod", function()
    local asset = { IsValid = function() return true end, GetAddress = function() return 0x5001 end, InitialCoins = 100 }
    local hooks = {}
    withGlobals({
        FindAllOf = function(cls) if cls == "BCS_MainGameRuleDataAsset" then return { asset } end return {} end,
        FindFirstOf = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
        ExecuteWithDelay = function(_, fn) fn() end,
        RegisterHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1 end,
    }, function()
        local game = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/api/game.lua", "t", _G))()
        local info = newRecord("RuleSweep")
        local Mod = { game = game.forMod(info, { fs = fs }) }
        T.truthy(Mod.game.rules.set("initialCoins", 500))
        T.eq(asset.InitialCoins, 500)
        T.eq(Mod.game.rules.get("initialCoins"), 500)
        Mod.game.rules.clear("initialCoins")
        T.eq(asset.InitialCoins, 100)
        Mod.game.rules.clear("initialCoins")
        T.eq(asset.InitialCoins, 100)
        local ok, err = Mod.game.rules.set("nonsense", 1)
        T.eq(ok, false); T.contains(tostring(err), "unknown rule")
        T.truthy(ownership.drain(info.cleanups))
    end)
end)

-----------------------------------------------------------------------------------------------
-- Mod.game.drinks.nextModifier / refresh
-----------------------------------------------------------------------------------------------
local function drinksBase()
    local base = { calls = {}, rules = {}, drinks = {} }
    function base.loadData(rel) return { drinks = { { id = 2001, name = "Ok" } } }, nil end
    function base.drinks.add(def) base.calls[#base.calls + 1] = { kind = "add", def = def }; return true end
    function base.drinks.modify(id, patch) base.calls[#base.calls + 1] = { kind = "modify", id = id, patch = patch }; return true end
    function base.drinks.get(id) return { id = id, name = "base", alcohol = 5, tp = 1 } end
    function base.drinks.list() return {} end
    function base.drinks.unlock() return true end
    function base.rules.set() return true end
    function base.rules.get() end
    function base.rules.names() return { "initialCoins" } end
    return base
end

T.test("game: drinks.nextModifier validates options, evaluates and cancels modifiers", function()
    drinksExt._reset()
    local m = newRecord("DrinkNext")
    local Mod = { game = drinksBase() }
    local ext = drinksExt.forMod(m, {}, Mod)
    Mod.game.drinks, Mod.game.rules = ext.drinks, ext.rules
    local bad, berr = Mod.game.drinks.nextModifier("bad")
    T.eq(bad, nil); T.contains(berr, "table")
    local noTarget, terr = Mod.game.drinks.nextModifier({ addAbv = 2 })
    T.eq(noTarget, nil); T.contains(terr, "target")
    local noOp, oerr = Mod.game.drinks.nextModifier({ target = "player" })
    T.eq(noOp, nil); T.contains(oerr, "at least one")
    local handle = assert(Mod.game.drinks.nextModifier({ target = "player", addAbv = 2 }))
    T.eq(handle.isActive(), true)
    local eff = drinksExt.evaluateDrinkModifiers(3, "player")
    T.eq(eff, 5)
    local cancelOk = handle:cancel()
    T.eq(cancelOk, true); T.eq(handle.isActive(), false)
    T.eq(drinksExt.evaluateDrinkModifiers(3, "player"), 3)
    drinksExt._reset()
end)

T.test("game: drinks.refresh re-applies dynamic ABV after live state changes", function()
    drinksExt._reset()
    local drink = {
        DrinkID = 1001, Alcohol = 5, DefaultAlcohol = 5,
        IsValid = function() return true end, GetAddress = function() return 0x6001 end,
        GetFullName = function() return "/Game/Bacchus/Gameplay/MainGame/Drink/DA_Drink_1001.DA_Drink_1001" end,
    }
    local state = { famAlcohol = 10 }
    local player = { DrinkerStatus = { AlcoholCurrent = 4, AlcoholMax = 20 } }
    local fam = { DrinkerStatus = { AlcoholCurrent = state.famAlcohol, AlcoholMax = 20 } }
    local card = {}
    withGlobals({
        FindAllOf = function(cls)
            if cls == "BCS_DrinkDataAsset" then return { drink } end
            return {}
        end,
        FindFirstOf = function(cls)
            if cls == "BCS_Drinker_Player" then return player end
            if cls == "BCS_Drinker_Bartender" then return fam end
            if cls == "BCS_MainGameRuleDataAsset" then return card end
            return nil
        end,
    }, function()
        local m = newRecord("DrinkRefresh")
        local Mod = { game = drinksBase() }
        local ext = drinksExt.forMod(m, {}, Mod)
        Mod.game.drinks, Mod.game.rules = ext.drinks, ext.rules
        local ok, err = Mod.game.drinks.modify(1001, {
            alcohol = function(ctx) return math.floor((ctx.fam and ctx.fam.alcohol or 0) / 2) end,
        })
        T.truthy(ok, tostring(err))
        T.eq(drink.Alcohol, 5)
        T.eq(drink.DefaultAlcohol, 5)
        state.famAlcohol = 14
        fam.DrinkerStatus.AlcoholCurrent = 14
        T.eq(Mod.game.drinks.refresh(1001), true)
        T.eq(drink.Alcohol, 7)
        T.eq(drink.DefaultAlcohol, 7)
        T.eq(Mod.game.drinks.refresh(4242), true)
        T.eq(Mod.game.drinks.refresh(), true)
        T.eq(drink.Alcohol, 7)
        local unchanged = Mod.game.drinks.refresh("bad")
        T.truthy(unchanged)
    end)
    drinksExt._reset()
end)

-----------------------------------------------------------------------------------------------
-- Mod.game.famRules.builtin / events
-----------------------------------------------------------------------------------------------
T.test("famRules: builtin lists the 18 game rules and events names ruleChanged", function()
    local m = newRecord("FamSweep")
    local ext = rulesExt.forMod(m, {}, {})
    local Mod = { game = { famRules = ext.famRules, fam = ext.fam } }
    local builtin = Mod.game.famRules.builtin
    T.eq(#builtin, 18)
    T.truthy(builtin[1] == 1)
    T.eq(builtin[#builtin], 19)
    local found18 = false
    for _, id in ipairs(builtin) do if id == 18 then found18 = true end end
    T.eq(found18, true)
    local sorted = true
    for i = 2, #builtin do if builtin[i] <= builtin[i - 1] then sorted = false end end
    T.eq(sorted, true)
    local present = {}
    for _, id in ipairs(builtin) do present[id] = true end
    T.eq(present[10], nil)
    T.eq(Mod.game.famRules.events[1], "ruleChanged")
    T.eq(#Mod.game.famRules.events, 1)
    local ok, err = pcall(Mod.game.famRules.on, "notAnEvent", function() end)
    T.eq(ok, false); T.contains(tostring(err), "unknown event")
end)

-----------------------------------------------------------------------------------------------
-- Mod.game.levels / Mod.game.player extension helpers
-----------------------------------------------------------------------------------------------
local function withLevels(opts, fn)
    levelsExt._reset()
    local hooks = {}
    local pp = {
        IsValid = function() return true end,
        CurrentPlayerLevel = opts.level or 20,
        CurrentTotalXP = opts.xp or 10000,
        CurrentGameLevel = opts.story or 3,
        CurrentMaxLP = 3,
        CurrentAlcoholMax = 100,
        CurrentSoulCapacity = 5,
    }
    function pp:GetPlayerLevel() return self.CurrentPlayerLevel end
    function pp:SetPlayerLevel(v) self.CurrentPlayerLevel = v end
    function pp:GetMaxPlayerLevel() return 20 end
    function pp:GetTotalXP() return self.CurrentTotalXP end
    function pp:SetTotalXP(v) self.CurrentTotalXP = v end
    function pp:GetCurrentGameLevel() return self.CurrentGameLevel end
    function pp:SetCurrentGameLevel(v) self.CurrentGameLevel = v end
    function pp:GetMaxGameLevel() return 3 end
    function pp:SetAlcoholMax(v) self.CurrentAlcoholMax = v end
    function pp:GetLP() return self.CurrentMaxLP end
    function pp:SetMaxLP(v) self.CurrentMaxLP = v end
    function pp:SetSoulCapacity(v) self.CurrentSoulCapacity = v end
    local m = newRecord(opts.id or "LevelSweep", { enabled = opts.enabled ~= false })
    local Mod = { game = {} }
    withGlobals({
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end return nil end,
        FindAllOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return { pp } end return {} end,
        RegisterHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1 end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local ext = levelsExt.forMod(m, {}, Mod)
        Mod.game.levels = ext.levels
        Mod.game.player = ext.player
        fn(Mod, m, pp, hooks)
    end)
    levelsExt._reset()
end

T.test("levels: setMaxLevel and getExtended resolve extended rows and validate bounds", function()
    withLevels({}, function(Mod, m)
        T.eq(Mod.game.levels.getExtended(20), nil)
        local ok, h = Mod.game.levels.setMaxLevel(30, function(lv)
            return { xp = 10000 + (lv - 20) * 1000, alcoholMax = 100 + (lv - 20) * 5 }
        end)
        T.truthy(ok); T.eq(h:isActive(), true)
        local row = Mod.game.levels.getExtended(25)
        T.truthy(row); T.eq(row.level, 25); T.eq(row.xp, 15000); T.eq(row.alcoholMax, 125)
        T.eq(Mod.game.levels.getExtended(20), nil)
        T.eq(Mod.game.levels.getExtended(31), nil)
        T.eq(Mod.game.levels.getExtended(21.5), nil)
        local badMax, maxErr = Mod.game.levels.setMaxLevel(19)
        T.eq(badMax, false); T.contains(maxErr, ">= 20")
        T.eq(Mod.game.levels.setMaxLevel(1.5), false)
        T.eq(h:off(), true)
        local okFallback, h2 = Mod.game.levels.setMaxLevel(30, function(lv)
            if lv == 25 then error("curve failed for " .. lv) end
            return { xp = 10000 + (lv - 20) * 1000, alcoholMax = 100 + (lv - 20) * 5 }
        end)
        T.truthy(okFallback)
        local fallbackRow = Mod.game.levels.getExtended(25)
        T.truthy(fallbackRow)
        T.eq(fallbackRow.xp, 20000)
        T.eq(fallbackRow.alcoholMax, 125)
        T.eq(h2:off(), true)
        T.eq(Mod.game.levels.getExtended(25), nil)
        disable(m)
    end)
end)

T.test("levels: setXPCap exposes player.getXPCap and rejects negative or fractional caps", function()
    withLevels({}, function(Mod, m)
        T.eq(Mod.game.player.getXPCap(), nil)
        local ok, h = Mod.game.levels.setXPCap(25000)
        T.truthy(ok)
        T.eq(Mod.game.player.getXPCap(), 25000)
        local bad1, e1 = Mod.game.levels.setXPCap(-1)
        T.eq(bad1, false); T.contains(e1, "non-negative integer")
        local bad2, e2 = Mod.game.levels.setXPCap(1.5)
        T.eq(bad2, false); T.contains(e2, "non-negative integer")
        T.eq(h:off(), true)
        T.eq(Mod.game.player.getXPCap(), nil)
        disable(m)
    end)
end)

T.test("player: addLevel changes extended levels and clamps between one and the max", function()
    withLevels({}, function(Mod, m, pp)
        T.truthy(Mod.game.levels.setMaxLevel(30, function(lv)
            return { xp = 10000 + (lv - 20) * 1000, alcoholMax = 100 + (lv - 20) * 5 }
        end))
        T.eq(Mod.game.player.addLevel(3), true)
        T.eq(Mod.game.player.getLevel(), 23)
        T.eq(pp.CurrentAlcoholMax, 115)
        T.eq(Mod.game.player.addLevel(-100), true)
        T.eq(Mod.game.player.getLevel(), 1)
        T.eq(Mod.game.player.addLevel(100), true)
        T.eq(Mod.game.player.getLevel(), 30)
        local ok, err = Mod.game.player.addLevel(1.5)
        T.eq(ok, false); T.contains(err, "integer")
        local ok2 = Mod.game.player.addLevel("2")
        T.eq(ok2, false)
        disable(m)
        T.eq(Mod.game.player.addLevel(1), false)
    end)
end)

T.test("player: addXP updates total XP and recomputes level with cap and curve", function()
    withLevels({}, function(Mod, m, pp)
        T.truthy(Mod.game.levels.setMaxLevel(30, function(lv)
            return { xp = 10000 + (lv - 20) * 1000, alcoholMax = 100 + (lv - 20) * 5 }
        end))
        T.truthy(Mod.game.levels.setXPCap(25000))
        T.eq(Mod.game.player.getXP(), 10000)
        T.eq(Mod.game.player.getLevel(), 20)
        T.eq(Mod.game.player.addXP(2500), true)
        T.eq(Mod.game.player.getXP(), 12500)
        T.eq(Mod.game.player.getLevel(), 22)
        T.eq(Mod.game.player.addXP(999999), true)
        T.eq(Mod.game.player.getXP(), 25000)
        T.eq(Mod.game.player.getLevel(), 30)
        T.eq(Mod.game.player.addXP(-999999), true)
        T.eq(Mod.game.player.getXP(), 0)
        local ok, err = Mod.game.player.addXP(1.5)
        T.eq(ok, false); T.contains(err, "integer")
        local ok2 = Mod.game.player.addXP("2")
        T.eq(ok2, false)
        disable(m)
        T.eq(Mod.game.player.addXP(1), false)
    end)
end)

T.test("player: story level getters and setters use extendStory bounds and clean up", function()
    withLevels({}, function(Mod, m, pp)
        T.eq(Mod.game.player.getStoryLevel(), 3)
        T.eq(Mod.game.player.getMaxStoryLevel(), 3)
        T.eq(Mod.game.player.setStoryLevel(4), false)
        T.contains(select(2, Mod.game.player.setStoryLevel(4)), "exceeds")
        local ok, h = Mod.game.levels.extendStory({ maxStoryLevel = 5 })
        T.truthy(ok)
        T.eq(Mod.game.player.getMaxStoryLevel(), 5)
        T.eq(Mod.game.player.setStoryLevel(4), true)
        T.eq(Mod.game.player.getStoryLevel(), 4)
        T.eq(pp.CurrentGameLevel, 4)
        local bad, berr = Mod.game.player.setStoryLevel(6)
        T.eq(bad, false); T.contains(berr, "exceeds")
        local zero, zerr = Mod.game.player.setStoryLevel(0)
        T.eq(zero, false); T.contains(zerr, "positive integer")
        T.eq(Mod.game.player.setStoryLevel(1.5), false)
        T.eq(h:off(), true)
        T.eq(Mod.game.player.getMaxStoryLevel(), 3)
        disable(m)
        T.eq(Mod.game.player.setStoryLevel(1), false)
    end)
end)

-----------------------------------------------------------------------------------------------
-- Mod.game.souls.acquire / isActive
-----------------------------------------------------------------------------------------------
local function soulObj(full, fields)
    local o = {
        IsValid = function() return true end,
        GetFullName = function() return full end,
        GetFName = function() return { ToString = function() return (full:match("([^/%.]+)$") or full) end } end,
        GetOuter = function() return {} end,
    }
    for k, v in pairs(fields or {}) do o[k] = v end
    return o
end

local function makeMap()
    local store = {}
    local map = { _store = store }
    function map:Find(k) return store[k] end
    function map:Add(k, v) store[k] = v end
    function map:Remove(k) store[k] = nil; return true end
    function map:ForEach(fn) for k, v in pairs(store) do fn(k, v) end end
    return map
end

T.test("souls: acquire grants permanent and next-round souls and isActive reflects ownership", function()
    soulsMod._clear()
    local classes = {}
    local greed = soulObj("/Game/Bacchus/Gameplay/MainGame/Soul/DA_Soul_Unique_Greed_01.DA_Soul_Unique_Greed_01", {
        SoulID = 101, SoulName = "Greed", RequiredCoin = 50, SpawnPoint = 1, bPermanent = true,
        FixedSpotCandidates = { GetArrayNum = function() return 0 end },
    })
    local counts, pending = makeMap(), { _s = {} }
    pending.GetArrayNum = function(self) return #self._s end
    pending.Add = function(self, v) self._s[#self._s + 1] = v end
    pending.RemoveAt = function(self, i) table.remove(self._s, i + 1); return true end
    function pending:ForEach(fn) for i, v in ipairs(self._s) do fn(v) end end
    local ss = {
        IsValid = function() return true end,
        AcquiredSoulCounts = counts, PendingNextRoundSoulIDs = pending, SoulCache = makeMap(),
        AcquireSoul = function(self, id)
            local key = type(id) == "table" and id.ToString and id:ToString() or tostring(id):gsub("^.*/", "")
            local fname = key
            counts:Add(fname, (counts:Find(fname) or 0) + 1)
            return true
        end,
        GetSoulAcquiredCount = function(self, id)
            local key = type(id) == "table" and id.ToString and id:ToString() or tostring(id)
            return counts:Find(key) or 0
        end,
        IsSoulAcquired = function(self, id)
            local key = type(id) == "table" and id.ToString and id:ToString() or tostring(id)
            return (counts:Find(key) or 0) > 0
        end,
    }
    local m = newRecord("SoulSweep")
    local Mod = { game = {} }
    withGlobals({
        FindAllOf = function(cls) if cls == "BCS_SoulDataAsset" then return { greed } end return {} end,
        FindFirstOf = function(cls) if cls == "BCS_SoulSubsystem" then return ss end return nil end,
        GetEnum = function() return { WallMirror = 1, ToiletMirror = 2 } end,
        FName = function(s) return s end,
        FText = function(s) return { ToString = function() return s end } end,
        ExecuteInGameThread = function(fn) fn() end,
        RegisterHook = function() return 1 end,
    }, function()
        local ext = soulsMod.forMod(m, {}, Mod)
        Mod.game.souls = ext.souls
        T.eq(Mod.game.souls.isActive(101), false)
        T.eq(Mod.game.souls.acquire(101), true)
        T.eq(Mod.game.souls.isActive(101), true)
        T.eq(Mod.game.souls.isOwned(101), true)
        T.eq(Mod.game.souls.acquire("nothing"), false)
        T.eq(Mod.game.souls.acquire(101, { duration = "nextRound" }), true)
        T.eq(Mod.game.souls.isActive(101), true)
        T.eq(soulsMod._expireNextRound(), 1)
        local other = newRecord("SoulOff", { enabled = false })
        local extOff = soulsMod.forMod(other, {}, Mod)
        local disabled, derr = extOff.souls.acquire(101)
        T.eq(disabled, false); T.contains(derr, "mod is disabled")
        T.eq(ownership.drain(m.cleanups), true)
        soulsMod._clear()
        for k in pairs(counts._store) do counts._store[k] = nil end
        pending._s = {}
        T.eq(Mod.game.souls.isActive(101), false)
    end)
    soulsMod._clear()
end)

T.test("souls: acquire rejects invalid opts.duration without mutating ownership", function()
    soulsMod._clear()
    local greed = soulObj("/Game/Bacchus/Gameplay/MainGame/Soul/DA_Soul_Unique_Greed_01.DA_Soul_Unique_Greed_01", {
        SoulID = 101, SoulName = "Greed", RequiredCoin = 50, SpawnPoint = 1, bPermanent = true,
        FixedSpotCandidates = { GetArrayNum = function() return 0 end },
    })
    local acquireCalls, pendingAdds = 0, 0
    local counts = makeMap()
    local pending = { _s = {} }
    pending.GetArrayNum = function(self) return #self._s end
    pending.Add = function(self, v) pendingAdds = pendingAdds + 1; self._s[#self._s + 1] = v end
    pending.RemoveAt = function(self, i) table.remove(self._s, i + 1); return true end
    function pending:ForEach(fn) for i, v in ipairs(self._s) do fn(v) end end
    local ss = {
        IsValid = function() return true end,
        AcquiredSoulCounts = counts, PendingNextRoundSoulIDs = pending, SoulCache = makeMap(),
        AcquireSoul = function(self, id) acquireCalls = acquireCalls + 1; return true end,
        IsSoulAcquired = function() return acquireCalls > 0 end,
        GetSoulAcquiredCount = function() return acquireCalls end,
    }
    local m = newRecord("SoulBadDuration")
    local Mod = { game = {} }
    withGlobals({
        FindAllOf = function(cls) if cls == "BCS_SoulDataAsset" then return { greed } end return {} end,
        FindFirstOf = function(cls) if cls == "BCS_SoulSubsystem" then return ss end return nil end,
        GetEnum = function() return { WallMirror = 1, ToiletMirror = 2 } end,
        FName = function(s) return s end,
        FText = function(s) return { ToString = function() return s end } end,
        ExecuteInGameThread = function(fn) fn() end,
        RegisterHook = function() return 1 end,
    }, function()
        local ext = soulsMod.forMod(m, {}, Mod)
        Mod.game.souls = ext.souls
        local invalid = { "forever", "", "rounds", false, 0, 1.5, {}, function() end }
        for i = 1, #invalid do
            local ok, err = Mod.game.souls.acquire(101, { duration = invalid[i] })
            T.eq(ok, false, "invalid duration[" .. i .. "] was accepted")
            T.contains(tostring(err), "invalid duration")
            T.eq(acquireCalls, 0, "rejected duration must not acquire the soul")
            T.eq(pendingAdds, 0, "rejected duration must not queue a next-round grant")
            T.eq(Mod.game.souls.isActive(101), false)
            T.eq(#Mod.game.souls.getAcquired(), 0)
        end
        -- Valid explicit durations and the soul default are preserved.
        T.eq(Mod.game.souls.acquire(101, { duration = "permanent" }), true)
        T.eq(acquireCalls, 1)
        T.eq(Mod.game.souls.isActive(101), true)
        T.eq(Mod.game.souls.acquire(101, { duration = "next_round" }), true)
        T.eq(pendingAdds, 1)
        T.eq(Mod.game.souls.acquire(101), true)
        T.eq(acquireCalls, 2)
    end)
    soulsMod._clear()
end)

-----------------------------------------------------------------------------------------------
-- Mod.game.tricks.addFromFile / give
-----------------------------------------------------------------------------------------------
T.test("tricks: addFromFile counts valid cards, skips bad rows and reports unreadable files", function()
    local dir = T.tmpdir()
    T.write(dir .. "cards.json", '{"cards":[{"id":3001,"name":"Sip","params":{"Value":-20}},{"id":5,"name":"Bad id"}]}')
    withGlobals({
        FindAllOf = function() return {} end, FindFirstOf = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local game = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/api/game.lua", "t", _G))()
        local info = newRecord("TrickSweep", { dir = dir })
        local Mod = { game = game.forMod(info, { fs = fs }) }
        T.eq(Mod.game.tricks.addFromFile("cards.json"), 1)
        local none, err = Mod.game.tricks.addFromFile("missing.json")
        T.eq(none, false); T.contains(tostring(err), "cannot read")
        T.truthy(ownership.drain(info.cleanups))
    end)
end)

T.test("tricks: give adds a live trick to the current hand and rejects unknown ids", function()
    local added = {}
    local pp = {
        IsValid = function() return true end,
        AddCurrentSkillItem = function(self, item) added[#added + 1] = item; return true end,
    }
    local trick = soulObj("/Game/Bacchus/Gameplay/MainGame/SkillItem/DA_SkillItemV2_3001.DA_SkillItemV2_3001", {
        SkillItemID = 3001, ItemName = { ToString = function() return "Sip" end },
    })
    withGlobals({
        FindAllOf = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return { pp } end
            if cls == "BCS_SkillItemDataAsset" then return { trick } end
            return {}
        end,
        FindFirstOf = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local game = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/api/game.lua", "t", _G))()
        local info = newRecord("TrickGive")
        local Mod = { game = game.forMod(info, { fs = fs }) }
        T.eq(Mod.game.tricks.give(3001), true)
        T.eq(#added, 1); T.eq(added[1], trick)
        local none, err = Mod.game.tricks.give(9999)
        T.eq(none, false); T.contains(tostring(err), "not found / game not ready")
        T.truthy(ownership.drain(info.cleanups))
    end)
end)

-----------------------------------------------------------------------------------------------
-- Mod.game events: coinsChanged / levelChange / lifeLost
-----------------------------------------------------------------------------------------------
local function progressFake(overrides)
    local pp = {
        IsValid = function() return true end,
        GetFullName = function() return "BCS_PlayerProgressSubsystem /Script/Bacchus.BCS_PlayerProgressSubsystem" end,
        GetCoin = function() return 100 end,
        GetCurrentGameLevel = function() return 3 end,
        GetCurrentRoundIndex = function() return 2 end,
        GetLP = function() return 0 end,
        GetAlcoholMax = function() return 100 end,
        GetHandLimit = function() return 5 end,
        GetPlayerLevel = function() return 4 end,
        GetDifficulty = function() return 0 end,
        IsInChallengeMode = function() return false end,
        CurrentSkillItems = { GetArrayNum = function() return 0 end },
    }
    for k, v in pairs(overrides or {}) do pp[k] = v end
    return pp
end

T.test("events: coinsChanged emits delta, total and a source from the AddCoin post hook", function()
    local hooks = {}
    local pp = progressFake()
    withGlobals({
        FindAllOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return { pp } end return {} end,
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end return nil end,
        RegisterHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1 end,
        ExecuteInGameThread = function(fn) fn() end,
        ExecuteWithDelay = nil,
    }, function()
        local game = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/api/game.lua", "t", _G))()
        local info = newRecord("CoinsChangedEvent")
        local Mod = { game = game.forMod(info, { fs = fs }) }
        local seen = {}
        local okUnknown, uerr = pcall(Mod.game.on, "notAnEvent", function() end)
        T.eq(okUnknown, false); T.contains(tostring(uerr), "unknown event")
        local off = Mod.game.on("coinsChanged", function(delta, total, source)
            seen[#seen + 1] = { delta = delta, total = total, source = source }
        end)
        local hook = hooks["/Script/Bacchus.BCS_PlayerProgressSubsystem:AddCoin"]
        T.truthy(hook and hook.post)
        T.eq(#seen, 0)
        hook.post(pp, { get = function() return 25 end })
        T.eq(#seen, 1)
        T.eq(seen[1].delta, 25)
        T.eq(seen[1].total, 100)
        T.eq(type(seen[1].source), "string")
        T.eq(off(), true)
        hook.post(pp, { get = function() return 5 end })
        T.eq(#seen, 1)
        T.truthy(ownership.drain(info.cleanups))
    end)
end)

T.test("events: levelChange emits the new story level from the SetCurrentGameLevel post hook", function()
    local hooks = {}
    local pp = progressFake()
    withGlobals({
        FindAllOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return { pp } end return {} end,
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end return nil end,
        RegisterHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1 end,
        ExecuteInGameThread = function(fn) fn() end,
        ExecuteWithDelay = nil,
    }, function()
        local game = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/api/game.lua", "t", _G))()
        local info = newRecord("LevelChangeEvent")
        local Mod = { game = game.forMod(info, { fs = fs }) }
        local levels = {}
        local okUnknown = pcall(Mod.game.on, "notAnEvent", function() end)
        T.eq(okUnknown, false)
        local off = Mod.game.on("levelChange", function(level) levels[#levels + 1] = level end)
        local hook = hooks["/Script/Bacchus.BCS_PlayerProgressSubsystem:SetCurrentGameLevel"]
        T.truthy(hook and hook.post)
        T.eq(#levels, 0)
        hook.post(pp, { get = function() return 7 end })
        T.eq(#levels, 1); T.eq(levels[1], 7)
        T.eq(off(), true)
        hook.post(pp, { get = function() return 8 end })
        T.eq(#levels, 1)
        T.truthy(ownership.drain(info.cleanups))
    end)
end)

T.test("events: lifeLost emits the gameplay state after DecreaseLP fires", function()
    local hooks = {}
    local pp = progressFake()
    withGlobals({
        FindAllOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return { pp } end return {} end,
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end return nil end,
        RegisterHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return 1 end,
        ExecuteInGameThread = function(fn) fn() end,
        ExecuteWithDelay = nil,
    }, function()
        local game = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/api/game.lua", "t", _G))()
        local info = newRecord("LifeLostEvent")
        local Mod = { game = game.forMod(info, { fs = fs }) }
        local states = {}
        T.eq(pcall(Mod.game.on, "notAnEvent", function() end), false)
        local off = Mod.game.on("lifeLost", function(state) states[#states + 1] = state end)
        local hook = hooks["/Script/Bacchus.BCS_PlayerProgressSubsystem:DecreaseLP"]
        T.truthy(hook and hook.post)
        T.eq(#states, 0)
        hook.post(pp)
        T.eq(#states, 1)
        T.eq(states[1].lifePoints, 0)
        T.eq(states[1].level, 3)
        T.eq(states[1].coins, 100)
        T.eq(off(), true)
        hook.post(pp)
        T.eq(#states, 1)
        T.truthy(ownership.drain(info.cleanups))
    end)
end)

-----------------------------------------------------------------------------------------------
-- event: sessionFailed (Mod.net)
-----------------------------------------------------------------------------------------------
T.test("events: sessionFailed delivers backend session failures and unsubscribes cleanly", function()
    local queue = {}
    local pump = nil
    local backend = {
        available = function() return true, nil end,
        setPumpCallback = function(cb) pump = cb; return true end,
        poll = function()
            local batch = { events = queue, messages = {} }
            queue = {}
            return batch
        end,
    }
    local m = newRecord("NetFailSweep")
    local Mod = { net = netMod.forMod(m, { netBackend = backend }) }
    local seen = {}
    local okUnknown, uerr = pcall(Mod.net.on, "notAnEvent", function() end)
    T.eq(okUnknown, false); T.contains(tostring(uerr), "unknown event")
    local off = Mod.net.on("sessionFailed", function(ev) seen[#seen + 1] = ev end)
    T.truthy(pump ~= nil)
    queue[#queue + 1] = { type = "sessionFailed", peerId = "76561198000000002", reason = "relay lost" }
    T.eq(Mod.net.poll(), 1)
    T.eq(#seen, 1)
    T.eq(seen[1].peerId, "76561198000000002")
    T.eq(seen[1].reason, "relay lost")
    T.eq(off(), true)
    queue[#queue + 1] = { type = "sessionFailed", peerId = "76561198000000002", reason = "after off" }
    T.eq(Mod.net.poll(), 0)
    T.eq(#seen, 1)
    m.enabled = false
    local noop = Mod.net.on("sessionFailed", function() seen[#seen + 1] = "disabled" end)
    T.eq(noop(), false)
    T.truthy(ownership.drain(m.cleanups))
end)
