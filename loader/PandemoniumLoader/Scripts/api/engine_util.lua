-- Internal helpers shared by api.assets and api.media (not part of the public API).
-- Everything here is fail-soft: missing engine globals or failing calls never throw.
local objects = require("api.objects")

local E = {}

E.valid = objects.isValid
E.findAll = objects.findAll
E.findFirst = objects.find

function E.globalFn(name)
    local f = rawget(_G, name)
    return type(f) == "function" and f or nil
end

function E.fullName(o)
    if not E.valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    return ok and type(n) == "string" and n or nil
end

function E.objectName(o)
    if not E.valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFName():ToString() end)
    if ok and type(n) == "string" and n ~= "" then return n end
    local full = E.fullName(o)
    return full and full:match("([^%./\\ ]+)%s*$") or nil
end

-- Runs fn on the game thread when ExecuteInGameThread exists, otherwise inline.
function E.gameThread(fn)
    local run = E.globalFn("ExecuteInGameThread")
    if run then
        local ok = pcall(run, fn)
        if ok then return end
    end
    fn()
end

-- Schedules fn on the game thread after `ms`. Returns true when a timer was installed, false when
-- ExecuteWithDelay is unavailable (the caller decides whether to run fn inline).
function E.delay(ms, fn)
    local d = E.globalFn("ExecuteWithDelay")
    if d then
        local ok = pcall(d, math.max(0, math.floor(ms or 0)), function() E.gameThread(fn) end)
        if ok then return true end
    end
    return false
end

return E
