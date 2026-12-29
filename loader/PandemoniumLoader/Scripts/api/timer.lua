-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.timer: Mod.timer. Callbacks run on the game thread, are pcall-protected and stop when the mod is disabled.
-- ExecuteWithDelay / ExecuteInGameThread are looked up at call time so tests can stub them.
local log = require("core.log")
local breaker = require("core.breaker")
local ownership = require("core.ownership")
local profiler = require("core.profiler").shared

local T = {}

-- Shared LoopAsync-driven timer wheel used on the native host so repeated timers and
-- mod hot reloads never churn one-shot ExecuteWithDelay / ExecuteInGameThread handles.
-- Tests that stub ExecuteWithDelay/ExecuteInGameThread without a native PNDM host keep
-- using the direct ExecuteWithDelay/ExecuteInGameThread path (unless T._forceLoopWheel is set).
local sharedWheel = {
    entries = {},
    order = {},
    running = false,
    nextId = 0,
}

local function useLoopWheel()
    if T._forceLoopWheel ~= nil then return T._forceLoopWheel == true end
    local la = rawget(_G, "LoopAsync")
    local pndm = rawget(_G, "PNDM")
    return type(la) == "function" and type(pndm) == "table" and type(pndm.setContext) == "function"
end

local function wheelRemove(id)
    local e = sharedWheel.entries[id]
    if not e then return end
    e.active = false
    e.fn = nil
    e.run = nil
    e.alive = nil
    e.handle = nil
    sharedWheel.entries[id] = nil
end

local function pumpSharedWheel()
    local entries = sharedWheel.entries
    local now = os.clock()
    local due = {}
    local aliveCount = 0
    local nextOrder = {}
    for i = 1, #sharedWheel.order do
        local id = sharedWheel.order[i]
        local e = entries[id]
        if e and e.active then
            aliveCount = aliveCount + 1
            nextOrder[#nextOrder + 1] = id
            if e.due ~= nil and e.due <= now then
                due[#due + 1] = e
            end
        end
    end
    sharedWheel.order = nextOrder
    for i = 1, #due do
        local e = due[i]
        if e.active and entries[e.id] == e then
            local h = e.handle
            local runFn = e.run
            local aliveFn = e.alive
            local fn = e.fn
            if e.interval == nil then
                wheelRemove(e.id)
                if h then h:cancel() end
                if aliveFn and aliveFn() and runFn and fn then
                    runFn(fn)
                end
            else
                -- Clear due while running so re-entrant ticks cannot double-fire.
                e.due = nil
                local stopped = false
                if aliveFn and aliveFn() and runFn and fn then
                    local ok, res = runFn(fn)
                    if ok and res == true then stopped = true end
                else
                    stopped = true
                end
                if stopped or not e.active or not (h and h.active) then
                    wheelRemove(e.id)
                    if h then h:cancel() end
                else
                    e.due = os.clock() + e.interval
                end
            end
        end
    end
    if next(entries) == nil then
        sharedWheel.order = {}
        sharedWheel.running = false
        return true -- stop LoopAsync and free its single callback registration
    end
    return false
end

local function ensureSharedWheel()
    if sharedWheel.running then return true end
    local la = rawget(_G, "LoopAsync")
    if type(la) ~= "function" then return false end
    sharedWheel.running = true
    local ok = pcall(la, 10, pumpSharedWheel)
    if not ok then
        sharedWheel.running = false
        return false
    end
    return true
end

local function wheelSchedule(delayMs, intervalMs, handle, alive, run, fn)
    sharedWheel.nextId = sharedWheel.nextId + 1
    local eid = sharedWheel.nextId
    local entry = {
        id = eid,
        active = true,
        due = os.clock() + (delayMs / 1000),
        interval = intervalMs and (intervalMs / 1000) or nil,
        handle = handle,
        alive = alive,
        run = run,
        fn = fn,
    }
    sharedWheel.entries[eid] = entry
    sharedWheel.order[#sharedWheel.order + 1] = eid
    handle._wheelId = eid
    if not ensureSharedWheel() then
        wheelRemove(eid)
        handle._wheelId = nil
        return false
    end
    return true
end

function T._resetSharedWheel()
    for id in pairs(sharedWheel.entries) do wheelRemove(id) end
    sharedWheel.order = {}
    sharedWheel.running = false
end

function T.forMod(m, alive, Mod)
    local id = m.id
    T._instanceGeneration = (T._instanceGeneration or 0) + 1
    local instanceGeneration = T._instanceGeneration
    local t = {}
    local handles = {}
    local battleHandles = {}
    local pendingCallbacks = {}
    local nextToken = 0
    local generation = 0
    local battleGeneration = 0
    local battleHooked = false

    local function gameThread(fn)
        local e = rawget(_G, "ExecuteInGameThread")
        if type(e) == "function" then e(fn) else fn() end
    end
    local function delay(ms, fn)
        local d = rawget(_G, "ExecuteWithDelay")
        if type(d) ~= "function" then return false end
        nextToken = nextToken + 1
        local tok = nextToken
        pendingCallbacks[tok] = fn
        d(ms, function()
            local cb = pendingCallbacks[tok]
            if cb then
                pendingCallbacks[tok] = nil
                cb()
            end
        end)
        return true, tok
    end
    local function run(state, fn)
        if state and state.quarantined then
            state:skip()
            return false, "quarantined"
        end
        local ok, res = pcall(profiler.wrap(id, state and state.kind or "timer",
            state and state.label or "timer callback", fn))
        if not ok then
            if state then state:fail(res) end
            return false, res
        end
        if state then state:success() end
        return true, res
    end
    local function runnerFor(state, fn)
        return function() return run(state, fn) end
    end
    local function stateFor(label, onTrip)
        return breaker.new({
            modId = id,
            kind = "timer",
            label = label or "timer callback",
            onTrip = onTrip,
        })
    end
    local function stateForFunction(fn, kind, label, api)
        return breaker.forFunction(fn, {
            modId = id,
            api = api or kind or "timer",
            kind = kind or "timer",
            label = label or "timer callback",
            generation = instanceGeneration,
        })
    end
    local function check(ms, fn, what)
        if type(fn) ~= "function" then error("Mod.timer." .. what .. ": callback must be a function", 3) end
        if type(ms) ~= "number" or ms < 0 then error("Mod.timer." .. what .. ": ms must be a number >= 0", 3) end
    end
    local function newHandle(cancelOnBattle)
        local h = { active = true }
        function h:cancel()
            self.active = false
            handles[self] = nil
            battleHandles[self] = nil
            if self._wheelId ~= nil then
                wheelRemove(self._wheelId)
                self._wheelId = nil
            end
            if self._token ~= nil then
                pendingCallbacks[self._token] = nil
                self._token = nil
            end
        end
        function h:isActive() return self.active end
        handles[h] = true
        if cancelOnBattle then battleHandles[h] = true end
        return h
    end

    -- Cancels all battle-scoped scheduled callbacks (called on battleEnd / runReset).
    local function cancelBattle()
        battleGeneration = battleGeneration + 1
        local toCancel = {}
        for h in pairs(battleHandles) do toCancel[#toCancel + 1] = h end
        for i = 1, #toCancel do toCancel[i]:cancel() end
        battleHandles = {}
    end

    local function ensureBattleCleanup()
        if battleHooked then return end
        battleHooked = true
        if Mod and Mod.game and type(Mod.game.on) == "function" then
            local ok, off = pcall(Mod.game.on, "battleEnd", function() cancelBattle() end)
            if ok and type(off) == "function" then
                ownership.defer(m, "timer battleEnd", off)
            end
        end
        local okL, lc = pcall(require, "api.lifecycle")
        if okL and type(lc) == "table" and type(lc.on) == "function" then
            local ok, off = pcall(lc.on, "runReset", function() cancelBattle() end)
            if ok and type(off) == "function" then
                ownership.defer(m, "timer runReset", off)
            end
        end
    end

    -- after(ms, fn) -> handle. Runs once on the game thread.
    function t.after(ms, fn)
        check(ms, fn, "after")
        local h = newHandle()
        local state = stateForFunction(fn, "timer", "timer callback", "timer.after")
        if useLoopWheel() then
            if wheelSchedule(ms, nil, h, alive, runnerFor(state, fn), fn) then return h end
        end
        local ok, tok = delay(ms, function()
            h._token = nil
            gameThread(function()
                if not h.active then return end
                h:cancel()
                if alive() then run(state, fn) end
            end)
        end)
        if not ok then h:cancel(); log.modError(id, "Mod.timer.after: ExecuteWithDelay unavailable"); return h end
        h._token = tok
        return h
    end

    -- every(ms, fn) -> handle. Repeats until handle:cancel(), fn() returns true, or the mod is disabled; ms must be >= 10.
    function t.every(ms, fn)
        check(ms, fn, "every")
        if ms < 10 then ms = 10 end
        local h = newHandle()
        local state = stateFor("timer callback", function()
            if h.active then h:cancel() end
        end)
        if useLoopWheel() then
            if wheelSchedule(ms, ms, h, alive, runnerFor(state, fn), fn) then return h end
        end
        local function tick()
            local ok, tok = delay(ms, function()
                h._token = nil
                gameThread(function()
                    if not h.active then return end
                    local stop = false
                    if alive() then
                        local rok, res = run(state, fn)
                        if rok and res == true then stop = true end
                    else
                        stop = true
                    end
                    if stop then
                        h:cancel()
                    elseif h.active then
                        tick()
                    end
                end)
            end)
            if not ok then h:cancel() else h._token = tok end
        end
        tick()
        return h
    end

    -- nextFrame(fn): runs fn on the game thread as soon as possible.
    function t.nextFrame(fn)
        if type(fn) ~= "function" then error("Mod.timer.nextFrame: callback must be a function", 2) end
        local scheduled = generation
        local state = stateForFunction(fn, "frame", "timer callback", "timer.nextFrame")
        gameThread(function() if scheduled == generation and alive() then run(state, fn) end end)
    end

    local sched = {}

    -- Mod.gameThread(fn, opts?): runs fn on the game thread, guarded by mod ownership.
    function sched.gameThread(fn, opts)
        if type(fn) ~= "function" then error("Mod.gameThread: callback must be a function", 2) end
        opts = type(opts) == "table" and opts or {}
        local cancelOnBattle = opts.cancelOnBattleEnd == true or opts.scope == "battle"
        local h = newHandle(cancelOnBattle)
        if not alive() then h:cancel(); return h end
        if cancelOnBattle then ensureBattleCleanup() end
        local gen, bgen = generation, battleGeneration
        local state = stateForFunction(fn, "frame", "timer callback", "gameThread")
        gameThread(function()
            if not h.active or gen ~= generation or (cancelOnBattle and bgen ~= battleGeneration) then return end
            h:cancel()
            if alive() then run(state, fn) end
        end)
        return h
    end

    -- Mod.nextTick(fn, opts?): runs fn on the next game-thread tick; cancels on reload and applicable battle end.
    function sched.nextTick(fn, opts)
        if type(fn) ~= "function" then error("Mod.nextTick: callback must be a function", 2) end
        opts = type(opts) == "table" and opts or {}
        local cancelOnBattle = opts.cancelOnBattleEnd ~= false and opts.scope ~= "mod"
        local h = newHandle(cancelOnBattle)
        if not alive() then h:cancel(); return h end
        if cancelOnBattle then ensureBattleCleanup() end
        local gen, bgen = generation, battleGeneration
        local state = stateForFunction(fn, "frame", "timer callback", "nextTick")
        gameThread(function()
            if not h.active or gen ~= generation or (cancelOnBattle and bgen ~= battleGeneration) then return end
            h:cancel()
            if alive() then run(state, fn) end
        end)
        return h
    end

    -- Mod.delay(seconds, fn, opts?): runs fn on the game thread after `seconds`; cancels on reload and applicable battle end.
    function sched.delay(seconds, fn, opts)
        if type(fn) ~= "function" then error("Mod.delay: callback must be a function", 2) end
        if type(seconds) ~= "number" or seconds ~= seconds or seconds < 0 or seconds == math.huge then
            error("Mod.delay: seconds must be a non-negative finite number", 2)
        end
        opts = type(opts) == "table" and opts or {}
        local cancelOnBattle = opts.cancelOnBattleEnd ~= false and opts.scope ~= "mod"
        local h = newHandle(cancelOnBattle)
        if not alive() then h:cancel(); return h end
        if cancelOnBattle then ensureBattleCleanup() end
        local gen, bgen = generation, battleGeneration
        local state = stateForFunction(fn, "timer", "timer callback", "delay")
        local ms = math.max(0, math.floor(seconds * 1000 + 0.5))
        if useLoopWheel() then
            local wrapped = function()
                if gen ~= generation or (cancelOnBattle and bgen ~= battleGeneration) then return end
                fn()
            end
            if wheelSchedule(ms, nil, h, alive, function() return run(state, wrapped) end, wrapped) then return h end
        end
        local ok, tok = delay(ms, function()
            h._token = nil
            gameThread(function()
                if not h.active or gen ~= generation or (cancelOnBattle and bgen ~= battleGeneration) then return end
                h:cancel()
                if alive() then run(state, fn) end
            end)
        end)
        if not ok then
            h:cancel()
            log.modError(id, "Mod.delay: ExecuteWithDelay unavailable")
        else
            h._token = tok
        end
        return h
    end

    -- Called by the loader when the mod is disabled.
    function t.cancelAll()
        generation = generation + 1
        battleGeneration = battleGeneration + 1
        local toCancel = {}
        for h in pairs(handles) do toCancel[#toCancel + 1] = h end
        for i = 1, #toCancel do toCancel[i]:cancel() end
        handles = {}
        battleHandles = {}
        pendingCallbacks = {}
    end
    return t, sched
end

return T
