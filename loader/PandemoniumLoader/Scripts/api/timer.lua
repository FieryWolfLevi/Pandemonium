-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.timer: Mod.timer. Callbacks run on the game thread, are pcall-protected and stop when the mod is disabled.
-- ExecuteWithDelay / ExecuteInGameThread are looked up at call time so tests can stub them.
local log = require("core.log")
local ownership = require("core.ownership")
local profiler = require("core.profiler").shared

local T = {}

function T.forMod(m, alive, Mod)
    local id = m.id
    local t = {}
    local handles = {}
    local battleHandles = {}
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
        d(ms, fn)
        return true
    end
    local function run(fn)
        local ok, err = pcall(profiler.wrap(id, "timer", "timer callback", fn))
        if not ok then log.modError(id, "timer callback failed: %s", tostring(err)) end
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
        end
        function h:isActive() return self.active end
        handles[h] = true
        if cancelOnBattle then battleHandles[h] = true end
        return h
    end

    -- Cancels all battle-scoped scheduled callbacks (called on battleEnd / runReset).
    local function cancelBattle()
        battleGeneration = battleGeneration + 1
        for h in pairs(battleHandles) do
            h.active = false
            handles[h] = nil
        end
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
        local ok = delay(ms, function()
            gameThread(function()
                if not h.active then return end
                h.active = false; handles[h] = nil
                if alive() then run(fn) end
            end)
        end)
        if not ok then h.active = false; handles[h] = nil; log.modError(id, "Mod.timer.after: ExecuteWithDelay unavailable"); return h end
        return h
    end

    -- every(ms, fn) -> handle. Repeats until handle:cancel() (or the mod is disabled); ms must be >= 10.
    function t.every(ms, fn)
        check(ms, fn, "every")
        if ms < 10 then ms = 10 end
        local h = newHandle()
        local function tick()
            local ok = delay(ms, function()
                gameThread(function()
                    if not h.active then return end
                    if alive() then run(fn) end
                    if h.active then tick() end
                end)
            end)
            if not ok then h.active = false; handles[h] = nil end
        end
        tick()
        return h
    end

    -- nextFrame(fn): runs fn on the game thread as soon as possible.
    function t.nextFrame(fn)
        if type(fn) ~= "function" then error("Mod.timer.nextFrame: callback must be a function", 2) end
        local scheduled = generation
        gameThread(function() if scheduled == generation and alive() then run(fn) end end)
    end

    local sched = {}

    -- Mod.gameThread(fn, opts?): runs fn on the game thread, guarded by A5 ownership.
    function sched.gameThread(fn, opts)
        if type(fn) ~= "function" then error("Mod.gameThread: callback must be a function", 2) end
        opts = type(opts) == "table" and opts or {}
        local cancelOnBattle = opts.cancelOnBattleEnd == true or opts.scope == "battle"
        local h = newHandle(cancelOnBattle)
        if not alive() then h:cancel(); return h end
        if cancelOnBattle then ensureBattleCleanup() end
        local gen, bgen = generation, battleGeneration
        gameThread(function()
            if not h.active or gen ~= generation or (cancelOnBattle and bgen ~= battleGeneration) then return end
            h.active = false; handles[h] = nil; battleHandles[h] = nil
            if alive() then run(fn) end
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
        gameThread(function()
            if not h.active or gen ~= generation or (cancelOnBattle and bgen ~= battleGeneration) then return end
            h.active = false; handles[h] = nil; battleHandles[h] = nil
            if alive() then run(fn) end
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
        local ms = math.max(0, math.floor(seconds * 1000 + 0.5))
        local ok = delay(ms, function()
            gameThread(function()
                if not h.active or gen ~= generation or (cancelOnBattle and bgen ~= battleGeneration) then return end
                h.active = false; handles[h] = nil; battleHandles[h] = nil
                if alive() then run(fn) end
            end)
        end)
        if not ok then
            h:cancel()
            log.modError(id, "Mod.delay: ExecuteWithDelay unavailable")
        end
        return h
    end

    -- Called by the loader when the mod is disabled.
    function t.cancelAll()
        generation = generation + 1
        battleGeneration = battleGeneration + 1
        for h in pairs(handles) do h.active = false end
        handles = {}
        battleHandles = {}
    end
    return t, sched
end

return T
