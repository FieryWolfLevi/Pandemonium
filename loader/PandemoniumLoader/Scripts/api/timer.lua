-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.timer: Mod.timer. Callbacks run on the game thread, are pcall-protected and stop when the mod is disabled.
-- ExecuteWithDelay / ExecuteInGameThread are looked up at call time so tests can stub them.
local log = require("core.log")

local T = {}

function T.forMod(m, alive)
    local id = m.id
    local t = {}
    local handles = {}
    local generation = 0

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
        local ok, err = pcall(fn)
        if not ok then log.modError(id, "timer callback failed: %s", tostring(err)) end
    end
    local function check(ms, fn, what)
        if type(fn) ~= "function" then error("Mod.timer." .. what .. ": callback must be a function", 3) end
        if type(ms) ~= "number" or ms < 0 then error("Mod.timer." .. what .. ": ms must be a number >= 0", 3) end
    end
    local function newHandle()
        local h = { active = true }
        function h:cancel() self.active = false; handles[self] = nil end
        function h:isActive() return self.active end
        handles[h] = true
        return h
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

    -- Called by the loader when the mod is disabled.
    function t.cancelAll()
        generation = generation + 1
        for h in pairs(handles) do h.active = false end
        handles = {}
    end
    return t
end

return T
