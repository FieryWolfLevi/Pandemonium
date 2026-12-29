-- H07: per-mod circuit breaker for repeating timers, hooks, object listeners and frame callbacks.
local breaker = require("core.breaker")
local timerMod = require("api.timer")
local hooksMod = require("api.hooks")
local errortoast = require("core.errortoast")
local log = require("core.log")
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

local function findLog(needle)
    for i, line in ipairs(T.logs) do
        if line:find(needle, 1, true) then return i, line end
    end
end

local function countLogs(needle)
    local n = 0
    for _, line in ipairs(T.logs) do
        if line:find(needle, 1, true) then n = n + 1 end
    end
    return n
end

test("breaker: 0/1/2/3+ consecutive failures, reset on success, bounded logs and toasts", function()
    breaker.reset()
    local reports = {}
    local report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    local before = #T.logs
    local timerLogsBefore = countLogs("timer callback failed:")
    local st = breaker.new({ modId = "BreakerA", kind = "timer", label = "timer callback",
        threshold = 3, report = report })
    eq(st.threshold, 3)
    eq(st.quarantined, false)
    eq(st.consecutive, 0)

    -- 0 failures
    eq(st:success(), true)
    eq(st.consecutive, 0)

    -- 1 and 2 failures stay below the threshold
    local status = st:fail("boom one")
    eq(status, "failed")
    eq(st.consecutive, 1)
    eq(st.quarantined, false)
    status = st:fail("boom two")
    eq(status, "failed")
    eq(st.consecutive, 2)
    eq(st.quarantined, false)
    eq(#reports, 2)
    eq(#T.logs - before, 2)

    -- success resets the consecutive count
    eq(st:success(), true)
    eq(st.consecutive, 0)
    eq(st:fail("boom three"), "failed")
    eq(st:fail("boom four"), "failed")
    eq(st.quarantined, false)
    eq(#reports, 4)

    -- third consecutive failure trips the breaker
    status, _ = st:fail("boom five")
    eq(status, "quarantined")
    eq(st.quarantined, true)
    eq(st.consecutive, 3)
    eq(#reports, 5)
    eq(reports[5].id, "BreakerA")
    truthy(reports[5].message:find("quarantined after 3 consecutive errors", 1, true))
    truthy(reports[5].message:find("boom five", 1, true))
    local tripIdx, tripLine = findLog("[BreakerA] ERROR: timer callback quarantined after 3 consecutive errors: boom five")
    truthy(tripIdx, "trip log must name Mod.id and the error summary")
    truthy(tripLine:find("[BreakerA]", 1, true))
    eq(st.logs, 3)
    eq(#T.logs - before, 4) -- at most 3 failure logs plus the quarantine line
    -- After quarantine nothing runs, logs, or notifies; counters stay bounded.
    local logsAtTrip, reportsAtTrip = #T.logs, #reports
    eq(st:fail("boom six"), "ignored")
    eq(st:fail("boom seven"), "ignored")
    eq(#T.logs, logsAtTrip)
    eq(#reports, reportsAtTrip)
    eq(st.quarantined, true)
    eq(breaker.stats("BreakerA").quarantined, 1)
    eq(breaker.stats("BreakerA").callbacks, 1)
    eq(breaker.stats("BreakerA").errors, 5)
    eq(countLogs("timer callback failed:") - timerLogsBefore, 3)

    -- A fresh state is independent (threshold boundary with a configured threshold of 1 too).
    local one = breaker.new({ modId = "BreakerOne", kind = "timer", label = "one", threshold = 1, report = report })
    eq(one:fail("instant"), "quarantined")
    eq(one.quarantined, true)
    eq(one.consecutive, 1)
    -- Invalid thresholds fall back to the default rather than 0/NaN.
    local nan = breaker.new({ modId = "BreakerNaN", threshold = 0 / 0, report = report })
    eq(nan.threshold, breaker.THRESHOLD)
    local zero = breaker.new({ modId = "BreakerZero", threshold = 0, report = report })
    eq(zero.threshold, breaker.THRESHOLD)
end)

test("breaker: timer.every quarantines only the throwing callback and keeps healthy callbacks", function()
    breaker.reset()
    local savedDelay, savedThread = rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    local savedReport = errortoast.report
    local queue, reports = {}, {}
    ExecuteWithDelay = function(ms, fn) queue[#queue + 1] = fn end
    ExecuteInGameThread = function(fn) fn() end
    errortoast.report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    local beforeLogs = #T.logs
    local ok, err = pcall(function()
        local m = { id = "TimerMod", enabled = true, cleanups = {} }
        local t = timerMod.forMod(m, function() return m.enabled end)
        local failCalls, healthyCalls = 0, 0
        local bad = t.every(10, function()
            failCalls = failCalls + 1
            error("timer boom")
        end)
        local good = t.every(10, function() healthyCalls = healthyCalls + 1 end)
        local function pump()
            local pending = queue
            queue = {}
            for _, fn in ipairs(pending) do fn() end
        end
        pump()
        eq(failCalls, 1); eq(healthyCalls, 1); eq(bad:isActive(), true)
        eq(#reports, 1)
        pump()
        eq(failCalls, 2); eq(healthyCalls, 2); eq(bad:isActive(), true)
        eq(#reports, 2)
        pump()
        eq(failCalls, 3); eq(healthyCalls, 3)
        eq(bad:isActive(), false, "third consecutive failure must cancel the repeating timer")
        eq(#reports, 3, "notifications are bounded at the threshold")
        local logCount = #T.logs
        local reportCount = #reports
        for _ = 1, 5 do pump() end
        eq(failCalls, 3, "quarantined timer must not run again")
        eq(healthyCalls, 8, "healthy timer on the same mod must keep ticking")
        eq(#reports, reportCount, "no notifications after quarantine")
        eq(#T.logs, logCount, "no log lines after quarantine")
        truthy(findLog("timer callback quarantined after 3 consecutive errors: tests/test_breaker.lua"))
        T.truthy(findLog("timer boom"))
        local timerFailLines = 0
        for _, line in ipairs(T.logs) do
            if line:find("[TimerMod] ERROR: timer callback failed:", 1, true) then timerFailLines = timerFailLines + 1 end
        end
        eq(timerFailLines, 3)
        eq(breaker.stats("TimerMod").quarantined, 1)
        good:cancel()
    end)
    ExecuteWithDelay, ExecuteInGameThread = savedDelay, savedThread
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
    truthy(#T.logs > beforeLogs)
end)

test("breaker: hooks and object listeners quarantine and unregister, healthy hook continues", function()
    breaker.reset()
    local savedReg, savedUn = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local savedN, savedUN = rawget(_G, "NotifyOnNewObject"), rawget(_G, "UnregisterNotify")
    local savedReport = errortoast.report
    local regs, removed, nremoved, notifies, reports = {}, {}, {}, {}, {}
    errortoast.report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { id = 100 + #regs, path = path, pre = pre, post = post }
        local id = regs[#regs].id
        -- Native RegisterHook returns one distinct non-zero id for this registration,
        -- zero for an absent pre/post, and the same id for both on pending hooks.
        return pre and id or 0, post and id or 0
    end
    UnregisterHook = function(id) removed[#removed + 1] = id; return true end
    NotifyOnNewObject = function(cls, fn)
        notifies[#notifies + 1] = { id = 900 + #notifies, cls = cls, fn = fn }
        return notifies[#notifies].id
    end
    UnregisterNotify = function(id) nremoved[#nremoved + 1] = id; return true end
    local ok, err = pcall(function()
        local m = { id = "HookMod", enabled = true, cleanups = {} }
        local h = hooksMod.forMod(m, function() return m.enabled end)
        local badCalls, goodCalls, notifyCalls = 0, 0, 0
        local bad = h.hook("/Script/Test.Bad:Fire", function()
            badCalls = badCalls + 1
            error("hook boom")
        end)
        local good = h.hook("/Script/Test.Good:Fire", function() goodCalls = goodCalls + 1 end)
        local listener = h.onObject("/Game/Test.BadObject", function()
            notifyCalls = notifyCalls + 1
            error("listener boom")
        end)
        -- two failures stay active
        regs[1].pre("self"); regs[1].pre("self")
        eq(badCalls, 2); eq(bad:isActive(), true); eq(#removed, 0)
        eq(#reports, 2)
        -- third failure quarantines and unregisters both hook ids
        regs[1].pre("self")
        eq(badCalls, 3); eq(bad:isActive(), false)
        eq(#removed, 1, "pre-only hook has one distinct native id")
        eq(removed[1], 100)
        local logAt = #T.logs
        local reportsAt = #reports
        regs[1].pre("self")
        eq(badCalls, 3, "suspended hook pre must not run")
        eq(#removed, 1, "no repeated unregister attempts")
        eq(#T.logs, logAt, "no further logs after quarantine")
        eq(#reports, reportsAt)
        -- healthy hook on the same mod still works
        regs[2].pre("self")
        eq(goodCalls, 1)
        truthy(good:isActive())
        truthy(findLog("hook /Script/Test.Bad:Fire (pre) quarantined after 3 consecutive errors"))
        T.truthy(findLog("hook boom"))
        -- object listener trips independently and unregisters
        notifies[1].fn("obj"); notifies[1].fn("obj")
        eq(listener:isActive(), true); eq(#nremoved, 0)
        notifies[1].fn("obj")
        eq(listener:isActive(), false); eq(nremoved[1], 900)
        local notifyLog = #T.logs
        notifies[1].fn("obj")
        eq(#T.logs, notifyLog, "unregistered listener must not run or log")
        eq(notifyCalls, 3)
        -- disabling cleans remaining hook once; quarantined ones were already removed
        local drained, derr = require("core.ownership").drain(m.cleanups)
        truthy(drained, tostring(derr))
        eq(#removed, 2, "remaining good pre-only hook unregisters its one id exactly once")
        eq(removed[2], 101)
        eq(#nremoved, 1, "already unregistered listener must not be removed twice")
    end)
    RegisterHook, UnregisterHook, NotifyOnNewObject, UnregisterNotify = savedReg, savedUn, savedN, savedUN
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: hook consecutive successes reset, then three consecutive errors quarantine", function()
    breaker.reset()
    local savedReg, savedUn = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local savedReport = errortoast.report
    local regs, removed, reports = {}, {}, {}
    errortoast.report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { id = 200 + #regs, path = path, pre = pre, post = post }
        local id = regs[#regs].id
        return pre and id or 0, post and id or 0
    end
    UnregisterHook = function(id) removed[#removed + 1] = id; return true end
    local ok, err = pcall(function()
        local m = { id = "HookReset", enabled = true, cleanups = {} }
        local h = hooksMod.forMod(m, function() return m.enabled end)
        local shouldFail, calls = true, 0
        local handle = h.hook("/Script/Test.Reset:Fire", function()
            calls = calls + 1
            if shouldFail then error("reset boom") end
        end)
        regs[1].pre("self"); regs[1].pre("self")
        eq(handle:isActive(), true); eq(#removed, 0)
        shouldFail = false
        regs[1].pre("self")
        eq(handle:isActive(), true)
        shouldFail = true
        regs[1].pre("self"); regs[1].pre("self")
        eq(handle:isActive(), true, "success must reset consecutive errors")
        eq(#removed, 0)
        regs[1].pre("self")
        eq(handle:isActive(), false, "third consecutive error after reset quarantines")
        eq(#removed, 1, "pre-only hook unregisters its one distinct native id once")
        eq(calls, 6)
    end)
    RegisterHook, UnregisterHook = savedReg, savedUn
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: frame callbacks quarantine sharing function identity", function()
    breaker.reset()
    local savedThread = rawget(_G, "ExecuteInGameThread")
    local savedReport = errortoast.report
    local reports = {}
    ExecuteInGameThread = function(fn) fn() end
    errortoast.report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    local ok, err = pcall(function()
        local m = { id = "FrameMod", enabled = true, cleanups = {} }
        local timer, sched = timerMod.forMod(m, function() return m.enabled end)
        local frameCalls = 0
        local function badFrame()
            frameCalls = frameCalls + 1
            error("frame boom")
        end
        for _ = 1, 3 do sched.nextTick(badFrame) end
        eq(frameCalls, 3)
        eq(#reports, 3)
        local logAt, reportAt = #T.logs, #reports
        sched.nextTick(badFrame)
        sched.nextTick(badFrame)
        eq(frameCalls, 3, "quarantined frame callback must not run")
        eq(#T.logs, logAt)
        eq(#reports, reportAt)
        local good = 0
        sched.nextTick(function() good = good + 1 end)
        eq(good, 1, "healthy frame callback continues")
        local nfCalls = 0
        local function badNF()
            nfCalls = nfCalls + 1
            error("nextFrame boom")
        end
        for _ = 1, 3 do timer.nextFrame(badNF) end
        eq(nfCalls, 3)
        timer.nextFrame(badNF)
        eq(nfCalls, 3)
    end)
    ExecuteInGameThread = savedThread
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: forFunction generation isolates a reload with the same function and mod id", function()
    breaker.reset()
    local reports = {}
    local report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    local fn = function() error("reload boom") end
    local first = breaker.forFunction(fn, {
        modId = "ReloadSame", kind = "frame", label = "tick", generation = 1, report = report })
    first:fail("reload boom"); first:fail("reload boom")
    falsy(first.quarantined)
    local same = breaker.forFunction(fn, {
        modId = "ReloadSame", kind = "frame", label = "tick", generation = 1, report = report })
    eq(same, first, "same generation keeps one state per function")
    same:fail("reload boom")
    truthy(same.quarantined)
    local reloaded = breaker.forFunction(fn, {
        modId = "ReloadSame", kind = "frame", label = "tick", generation = 2, report = report })
    truthy(reloaded ~= first, "new generation must not reuse the quarantined state")
    falsy(reloaded.quarantined)
    eq(reloaded.consecutive, 0)
    reloaded:success()
    eq(reloaded.consecutive, 0)
end)

test("breaker: reused callback identities retain only the current reload generation", function()
    breaker.reset()
    local fn = function() error("generation boom") end
    local states = {}
    for generation = 1, 100 do
        local state = breaker.forFunction(fn, {
            modId = "ReloadBounded", kind = "frame", label = "tick", generation = generation,
        })
        truthy(not state.quarantined, "every new generation begins unquarantined")
        state:fail("generation boom")
        state:fail("generation boom")
        eq(state.quarantined, false, "one and two errors remain below threshold")
        state:fail("generation boom")
        eq(state.quarantined, true, "third error quarantines this generation")
        eq(breaker._functionStateCount(fn), 1,
            "old generations must be replaced even while the callback function remains strongly referenced")
        states[generation] = state
    end
    local current = breaker.forFunction(fn, {
        modId = "ReloadBounded", kind = "frame", label = "tick", generation = 100,
    })
    eq(current, states[100], "same generation reuses its breaker")
    eq(current.quarantined, true)
    local newGeneration = breaker.forFunction(fn, {
        modId = "ReloadBounded", kind = "frame", label = "tick", generation = 101,
    })
    truthy(newGeneration ~= current)
    eq(newGeneration.quarantined, false)
    eq(breaker._functionStateCount(fn), 1)
end)

test("breaker: reloaded timer gets a fresh breaker for the same callback function", function()
    breaker.reset()
    local savedThread = rawget(_G, "ExecuteInGameThread")
    local savedReport = errortoast.report
    local reports = {}
    ExecuteInGameThread = function(fn) fn() end
    errortoast.report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    local ok, err = pcall(function()
        local function newMod()
            return { id = "ReloadTimer", enabled = true, cleanups = {} }
        end
        local calls = 0
        local function failing()
            calls = calls + 1
            error("reload tick boom")
        end
        local m1 = newMod()
        local _t1, sched1 = timerMod.forMod(m1, function() return m1.enabled end)
        for _ = 1, 3 do sched1.nextTick(failing) end
        eq(calls, 3)
        sched1.nextTick(failing)
        eq(calls, 3, "first instance quarantines the shared function")
        -- Same mod id, same label and the same Lua function in a new mod instance.
        local m2 = newMod()
        local _t2, sched2 = timerMod.forMod(m2, function() return m2.enabled end)
        for _ = 1, 3 do sched2.nextTick(failing) end
        eq(calls, 6, "reloaded instance must run the callback again")
        sched2.nextTick(failing)
        eq(calls, 6, "reloaded instance quarantines independently after three errors")
    end)
    ExecuteInGameThread = savedThread
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: reloaded hook with the same callback function and mod id is active", function()
    breaker.reset()
    local savedReg, savedUn = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local savedReport = errortoast.report
    local regs, removed, reports = {}, {}, {}
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { id = 700 + #regs, path = path, pre = pre, post = post }
        local id = regs[#regs].id
        return pre and id or 0, post and id or 0
    end
    UnregisterHook = function(id) removed[#removed + 1] = id; return true end
    errortoast.report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    local ok, err = pcall(function()
        local calls = 0
        local function failing()
            calls = calls + 1
            error("reload hook boom")
        end
        local m1 = { id = "ReloadHook", enabled = true, cleanups = {} }
        local h1 = hooksMod.forMod(m1, function() return m1.enabled end)
        h1.hook("/Script/Test.ReloadHook:Fire", failing)
        for _ = 1, 3 do regs[1].pre("self") end
        eq(calls, 3)
        eq(#removed, 1, "first pre-only hook registration is removed after quarantine")
        local m2 = { id = "ReloadHook", enabled = true, cleanups = {} }
        local h2 = hooksMod.forMod(m2, function() return m2.enabled end)
        local handle = h2.hook("/Script/Test.ReloadHook:Fire", failing)
        truthy(handle:isActive())
        eq(#regs, 2, "reloaded instance registers its own hook")
        regs[2].pre("self"); regs[2].pre("self")
        eq(handle:isActive(), true)
        eq(calls, 5, "reloaded hook runs the same callback function")
        regs[2].pre("self")
        eq(handle:isActive(), false)
        eq(calls, 6, "reloaded hook trips independently at the threshold")
    end)
    RegisterHook, UnregisterHook = savedReg, savedUn
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: one-shot chains isolate by API while sharing within one self-rescheduled API chain", function()
    breaker.reset()
    local savedDelay, savedThread, savedLoop = rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread"), rawget(_G, "LoopAsync")
    local savedReport, savedWheel = errortoast.report, timerMod._forceLoopWheel
    local reports = {}
    ExecuteWithDelay = function(_, fn) fn() end
    ExecuteInGameThread = function(fn) fn() end
    LoopAsync = nil
    timerMod._forceLoopWheel = nil
    errortoast.report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    local ok, err = pcall(function()
        local m = { id = "ApiChain", enabled = true, cleanups = {} }
        local timer, sched = timerMod.forMod(m, function() return m.enabled end)
        local calls = 0
        local function failing()
            calls = calls + 1
            error("api chain boom")
        end
        local function checkIsolated(name, register)
            local before = calls
            for _ = 1, 3 do register() end
            eq(calls, before + 3, name .. " must run its own three failures")
            register()
            eq(calls, before + 3, name .. " must quarantine its own chain")
        end
        -- Same function, mod and generation, but each scheduling API owns a separate chain.
        checkIsolated("nextTick", function() sched.nextTick(failing) end)
        checkIsolated("gameThread", function() sched.gameThread(failing) end)
        checkIsolated("nextFrame", function() timer.nextFrame(failing) end)
        checkIsolated("timer.after", function() timer.after(0, failing) end)
        checkIsolated("delay", function() sched.delay(0, failing) end)
        local stats = breaker.stats("ApiChain")
        eq(stats.callbacks, 5, "one breaker state per API chain")
        eq(stats.quarantined, 5, "each API chain quarantined independently")
        eq(stats.errors, 15)
        -- A reloaded generation (new mod instance) is isolated from all quarantined chains.
        local m2 = { id = "ApiChain", enabled = true, cleanups = {} }
        local timer2 = timerMod.forMod(m2, function() return m2.enabled end)
        local before = calls
        timer2.after(0, failing)
        eq(calls, before + 1, "reloaded generation must run despite old API-chain quarantine")
        timer2.after(0, failing); timer2.after(0, failing)
        eq(calls, before + 3)
        timer2.after(0, failing)
        eq(calls, before + 3, "reloaded generation quarantines only after its own three errors")
    end)
    ExecuteWithDelay, ExecuteInGameThread, LoopAsync = savedDelay, savedThread, savedLoop
    timerMod._forceLoopWheel = savedWheel
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: wheel cancellation inside a callback skips due timers and stops reentrantly", function()
    breaker.reset()
    local savedLoop, savedDelay, savedThread = rawget(_G, "LoopAsync"), rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    local savedReport, savedWheel = errortoast.report, timerMod._forceLoopWheel
    local loopFn
    LoopAsync = function(_, fn) loopFn = fn; return 1 end
    ExecuteWithDelay = function() error("wheel must not use direct ExecuteWithDelay") end
    ExecuteInGameThread = function(fn) fn() end
    errortoast.report = function() end
    timerMod._forceLoopWheel = true
    timerMod._resetSharedWheel()
    local ok, err = pcall(function()
        local m = { id = "WheelCancel", enabled = true, cleanups = {} }
        local timer = timerMod.forMod(m, function() return m.enabled end)
        local events = {}
        local h2, h1
        h1 = timer.after(0, function() h2:cancel(); events[#events + 1] = "first"; timer.cancelAll() end)
        h2 = timer.after(0, function() events[#events + 1] = "second" end)
        local h3 = timer.after(0, function() events[#events + 1] = "third" end)
        eq(loopFn(), true, "cancelAll inside a callback empties the wheel and stops LoopAsync")
        eq(table.concat(events, ","), "first")
        eq(h1:isActive(), false); eq(h2:isActive(), false); eq(h3:isActive(), false)
        eq(#m.cleanups, 0)
    end)
    timerMod._forceLoopWheel = savedWheel
    timerMod._resetSharedWheel()
    LoopAsync, ExecuteWithDelay, ExecuteInGameThread = savedLoop, savedDelay, savedThread
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: wheel reentrant scheduling runs newly added work on the next pump", function()
    breaker.reset()
    local savedLoop, savedDelay, savedThread = rawget(_G, "LoopAsync"), rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    local savedReport, savedWheel = errortoast.report, timerMod._forceLoopWheel
    local loopFn
    LoopAsync = function(_, fn) loopFn = fn; return 1 end
    ExecuteWithDelay = function() error("wheel must not use direct ExecuteWithDelay") end
    ExecuteInGameThread = function(fn) fn() end
    errortoast.report = function() end
    timerMod._forceLoopWheel = true
    timerMod._resetSharedWheel()
    local ok, err = pcall(function()
        local m = { id = "WheelReentrant", enabled = true, cleanups = {} }
        local timer = timerMod.forMod(m, function() return m.enabled end)
        local events = {}
        local h2, h3
        local h1 = timer.after(0, function()
            events[#events + 1] = "first"
            h2:cancel()
            h3 = timer.after(0, function() events[#events + 1] = "third" end)
        end)
        h2 = timer.after(0, function() events[#events + 1] = "second" end)
        eq(loopFn(), false, "new work keeps the wheel alive after the current due snapshot")
        eq(table.concat(events, ","), "first")
        eq(h1:isActive(), false); eq(h2:isActive(), false); eq(h3:isActive(), true)
        eq(loopFn(), true, "newly scheduled work runs once and the empty wheel stops")
        eq(table.concat(events, ","), "first,third")
        eq(h3:isActive(), false)
    end)
    timerMod._forceLoopWheel = savedWheel
    timerMod._resetSharedWheel()
    LoopAsync, ExecuteWithDelay, ExecuteInGameThread = savedLoop, savedDelay, savedThread
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: wheel one-shot chain resets consecutive errors on success before quarantining", function()
    breaker.reset()
    local savedLoop, savedDelay, savedThread = rawget(_G, "LoopAsync"), rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    local savedReport, savedWheel = errortoast.report, timerMod._forceLoopWheel
    local loopFn
    LoopAsync = function(_, fn) loopFn = fn; return 1 end
    ExecuteWithDelay = function() error("wheel must not use direct ExecuteWithDelay") end
    ExecuteInGameThread = function(fn) fn() end
    local reports = {}
    errortoast.report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    timerMod._forceLoopWheel = true
    timerMod._resetSharedWheel()
    local ok, err = pcall(function()
        local m = { id = "WheelReset", enabled = true, cleanups = {} }
        local timer = timerMod.forMod(m, function() return m.enabled end)
        local runs = 0
        local logsBefore = #T.logs
        local function chain()
            runs = runs + 1
            if runs < 6 then timer.after(0, chain) end
            if runs ~= 3 then error("wheel reset boom " .. tostring(runs)) end
        end
        timer.after(0, chain)
        -- fail 1, fail 2, success 3 resets, fail 4, fail 5: still below threshold
        for _ = 1, 5 do eq(loopFn(), false) end
        eq(runs, 5)
        eq(breaker.stats("WheelReset").quarantined, 0, "success must reset the consecutive wheel chain")
        -- fail 6 is the third consecutive failure after the success, tripping the breaker.
        eq(loopFn(), true)
        eq(runs, 6)
        eq(breaker.stats("WheelReset").quarantined, 1)
        eq(breaker.stats("WheelReset").errors, 5, "two failures before and three after the success")
        truthy(#reports >= 1)
        local quarantineLogs = 0
        for i = logsBefore + 1, #T.logs do
            if T.logs[i]:find("timer callback quarantined after 3 consecutive errors", 1, true) then
                quarantineLogs = quarantineLogs + 1
            end
        end
        eq(quarantineLogs, 1, "quarantine log is written once after the success reset")
    end)
    timerMod._forceLoopWheel = savedWheel
    timerMod._resetSharedWheel()
    LoopAsync, ExecuteWithDelay, ExecuteInGameThread = savedLoop, savedDelay, savedThread
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)

test("breaker: quarantine retains retryable hook ownership when native unregistration throws", function()
    breaker.reset()
    local savedReg, savedUn = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local savedReport = errortoast.report
    local regs = {}
    local removed = 0
    local shouldThrow = true
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { path = path, pre = pre, post = post }
        return pre and 331 or 0, post and 331 or 0
    end
    UnregisterHook = function(id)
        removed = removed + 1
        if shouldThrow then error("native unregister threw") end
        return true
    end
    errortoast.report = function() end
    local ok, err = pcall(function()
        local m = { id = "QuarantineRetry", enabled = true, cleanups = {} }
        local h = hooksMod.forMod(m, function() return m.enabled end)
        local handle = h.hook("/Script/Test:QuarantineRetry", function() error("trip quarantine") end)
        for _ = 1, 3 do regs[1].pre("self") end
        eq(removed, 1, "quarantine attempted native unregistration")
        eq(handle:isActive(), false, "quarantined callback is inactive")
        -- Native unregistration threw, so the record stays in cleanup ownership for retry.
        shouldThrow = false
        local cleaned, cerr = require("core.ownership").drain(m.cleanups)
        truthy(cleaned, tostring(cerr))
        eq(removed, 2, "cleanup retries the retained native unregistration")
        eq(handle:isActive(), false)
        regs[1].pre("self")
    end)
    RegisterHook, UnregisterHook = savedReg, savedUn
    errortoast.report = savedReport
    breaker.reset()
    if not ok then error(err, 0) end
end)
