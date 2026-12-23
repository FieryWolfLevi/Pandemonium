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

-- UE 5.8 garbage collection keeps a cached GRoots array updated only when MarkRootAsDirty() runs.
-- Adding runtime-imported textures or modified data assets to UGameInstance.ReferencedObjects
-- guarantees UE 5.8 traces them as live roots across level transitions without GC eviction.
local pinnedObjects = {}
local cachedGameInstance = nil

local function pinKey(obj)
    local ok, addr = pcall(function() return obj:GetAddress() end)
    if ok and addr ~= nil and addr ~= 0 then return addr end
    return obj
end

local function findGameInstance()
    if E.valid(cachedGameInstance) then return cachedGameInstance end
    cachedGameInstance = nil
    local world = E.findFirst("World")
    if E.valid(world) then
        local ok, gi = pcall(function() return world.OwningGameInstance end)
        if ok and E.valid(gi) then
            cachedGameInstance = gi
            return gi
        end
    end
    local gi = E.findFirst("GameInstance")
    if E.valid(gi) then
        cachedGameInstance = gi
        return gi
    end
    return nil
end

function E.pinObject(obj)
    if not E.valid(obj) then return false end
    local key = pinKey(obj)
    if pinnedObjects[key] then return true end
    local gi = findGameInstance()
    if not gi then return false end
    local okRefs, refs = pcall(function() return gi.ReferencedObjects end)
    if not okRefs or refs == nil then return false end
    local okAdd = pcall(function() refs:Add(obj) end)
    if okAdd then
        pinnedObjects[key] = true
        return true
    end
    return false
end

function E._resetPins()
    pinnedObjects = {}
    cachedGameInstance = nil
end

return E
