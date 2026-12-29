local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.objects: Mod.find / findAll / findByName / isValid. Every returned object passed :IsValid().
local O = {}
local DEFAULT_READY_ATTEMPTS = 60
local DEFAULT_READY_INTERVAL = 250
local MAX_READY_ATTEMPTS = 600
local MAX_READY_INTERVAL = 60000

local function isValid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end
O.isValid = isValid

function O.find(className)
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" or type(className) ~= "string" then return nil end
    local ok, o = pcall(f, className)
    if ok and isValid(o) then return o end
    return nil
end

function O.findAll(className)
    local out = {}
    local f = rawget(_G, "FindAllOf")
    if type(f) ~= "function" or type(className) ~= "string" then return out end
    local ok, list = pcall(f, className)
    if not ok or type(list) ~= "table" then return out end
    for _, o in ipairs(list) do if isValid(o) then out[#out + 1] = o end end
    return out
end

local function nameOf(o)
    local ok, n = pcall(function() return o:GetFName():ToString() end)
    if ok and type(n) == "string" then return n end
    return nil
end
local function fullNameOf(o)
    local ok, n = pcall(function() return o:GetFullName() end)
    if ok and type(n) == "string" then return n end
    return nil
end

-- findByName(name, className?) -> first valid object whose short name (or full name) equals `name`.
-- Without className, tries FindObject / StaticFindObject (needs a full path name in that case).
function O.findByName(name, className)
    if type(name) ~= "string" then return nil end
    if className then
        for _, o in ipairs(O.findAll(className)) do
            if nameOf(o) == name or fullNameOf(o) == name then return o end
        end
        return nil
    end
    local sf, fo = rawget(_G, "StaticFindObject"), rawget(_G, "FindObject")
    if type(sf) == "function" then
        local ok, o = pcall(sf, name)
        if ok and isValid(o) then return o end
    end
    if type(fo) == "function" then
        local ok, o = pcall(fo, nil, name)
        if ok and isValid(o) then return o end
    end
    return nil
end

-- Safe property-path access for reflected UObject fields. Each index is protected because
-- Unreal userdata may throw on a missing or inaccessible property.
local function pathParts(path)
    if type(path) ~= "string" or path == "" or path:sub(1, 1) == "."
        or path:sub(-1) == "." or path:find("..", 1, true) then
        return nil, "path must be a non-empty dotted property path"
    end
    local parts = {}
    for part in path:gmatch("[^%.]+") do parts[#parts + 1] = part end
    return parts
end

function O.reflectGet(obj, path)
    local parts, err = pathParts(path)
    if not parts then return nil, err end
    if obj == nil then return nil, "object is nil" end
    local value = obj
    for _, key in ipairs(parts) do
        local ok, nextValue = pcall(function() return value[key] end)
        if not ok then return nil, "cannot read " .. key .. ": " .. tostring(nextValue) end
        if nextValue == nil then return nil, "property " .. key .. " is nil or unavailable" end
        value = nextValue
    end
    return value
end

function O.reflectSet(obj, path, value)
    local parts, err = pathParts(path)
    if not parts then return false, err end
    if obj == nil then return false, "object is nil" end
    local parent = obj
    for i = 1, #parts - 1 do
        local key = parts[i]
        local ok, nextValue = pcall(function() return parent[key] end)
        if not ok then return false, "cannot read " .. key .. ": " .. tostring(nextValue) end
        if nextValue == nil then return false, "property " .. key .. " is nil or unavailable" end
        parent = nextValue
    end
    local ok, setErr = pcall(function() parent[parts[#parts]] = value end)
    if not ok then return false, "cannot write " .. parts[#parts] .. ": " .. tostring(setErr) end
    return true
end

-- Poll a full object path for a bounded number of attempts. Returns a cancellable
-- handle; timer ownership means it is also cancelled when the mod is disabled.
function O.findWhenReady(path, fn, opts)
    if type(path) ~= "string" or path == "" then error("Mod.findWhenReady: path must be a string", 2) end
    if type(fn) ~= "function" then error("Mod.findWhenReady: callback must be a function", 2) end
    opts = opts or {}
    if type(opts) ~= "table" then error("Mod.findWhenReady: opts must be a table", 2) end
    local attempts = opts.attempts or DEFAULT_READY_ATTEMPTS
    local interval = opts.interval or DEFAULT_READY_INTERVAL
    if type(attempts) ~= "number" or attempts ~= attempts or attempts == math.huge or attempts == -math.huge
        or attempts < 1 or attempts > MAX_READY_ATTEMPTS then
        error("Mod.findWhenReady: attempts must be finite and between 1 and " .. MAX_READY_ATTEMPTS, 2)
    end
    if type(interval) ~= "number" or interval ~= interval or interval == math.huge or interval == -math.huge
        or interval < 0 or interval > MAX_READY_INTERVAL then
        error("Mod.findWhenReady: interval must be finite and between 0 and " .. MAX_READY_INTERVAL, 2)
    end
    attempts = math.floor(attempts)
    local handle = { active = true, attempts = 0 }
    local function finish()
        if not handle.active then return end
        handle.active = false
        if type(opts.onComplete) == "function" then pcall(opts.onComplete, handle) end
    end
    function handle:cancel()
        if not self.active then return false end
        if self.timer and self.timer.cancel then self.timer:cancel() end
        finish()
        return true
    end
    function handle:isActive() return self.active end
    local function poll()
        if not handle.active then return end
        if type(opts.enabled) == "function" and not opts.enabled() then finish(); return end
        handle.attempts = handle.attempts + 1
        local obj = O.findByName(path)
        if obj then
            finish()
            fn(obj)
        elseif handle.attempts >= attempts then
            finish()
        elseif opts.timer and type(opts.timer.after) == "function" then
            handle.timer = opts.timer.after(interval, poll)
            if not handle.timer or (type(handle.timer.isActive) == "function" and not handle.timer:isActive()) then finish() end
        else
            finish()
        end
    end
    if opts.timer and type(opts.timer.after) == "function" then
        handle.timer = opts.timer.after(0, poll)
        if not handle.timer or (type(handle.timer.isActive) == "function" and not handle.timer:isActive()) then finish() end
    else
        poll()
    end
    return handle
end

function O.forMod(m, timer)
    local pending = {}
    local activation = type(m) == "table" and m.activation or nil
    local function enabled()
        if type(m) ~= "table" then return true end
        if m.enabled == false then return false end
        if activation ~= nil then return ownership.isLive(m, activation) end
        return true
    end
    local api = {
        find = O.find, findAll = O.findAll, findByName = O.findByName, isValid = O.isValid,
        reflect = { get = O.reflectGet, set = O.reflectSet },
    }
    function api.findWhenReady(path, fn, opts)
        opts = opts or {}
        local copy = {}
        for k, v in pairs(opts) do copy[k] = v end
        copy.timer = timer
        copy.enabled = enabled
        copy.onComplete = function(handle) pending[handle] = nil end
        local userCallback = fn
        fn = function(obj) if enabled() then userCallback(obj) end end
        local handle = O.findWhenReady(path, fn, copy)
        if handle:isActive() then
            pending[handle] = true
            local cancel = handle.cancel
            function handle:cancel()
                pending[self] = nil
                return cancel(self)
            end
        end
        return handle
    end
    local cleanups = type(m) == "table" and m.cleanups
    if type(cleanups) ~= "table" then cleanups = {}; if type(m) == "table" then m.cleanups = cleanups end end
    cleanups[#cleanups + 1] = function()
        for handle in pairs(pending) do handle:cancel() end
        pending = {}
    end
    return api
end

return O
