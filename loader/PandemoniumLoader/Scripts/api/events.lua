-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.events: inter-mod pub/sub (Mod.events) and exported APIs (Mod.export / Mod.import). One bus per registry.
local log = require("core.log")
local eventLogger = require("core.event_logger")
local ownership = require("core.ownership")

local E = {}

function E.newBus() return { handlers = {}, exports = {} } end

local function qualify(id, name, forEmit)
    if type(name) ~= "string" or name == "" then error("event name must be a non-empty string", 3) end
    local owner = name:match("^([%w_]+):.+")
    if not owner then return id .. ":" .. name end
    if forEmit and owner ~= id then
        error("a mod can only emit its own events ('" .. id .. ":...'), not '" .. name .. "'", 3)
    end
    return name
end
E.qualify = qualify

function E.forMod(m, alive, bus)
    local id = m.id
    local ev, api = {}, {}

    local function liveNow()
        if type(alive) ~= "function" then return true end
        local ok, value = pcall(alive)
        return ok and value == true
    end

    local function entryLive(entry)
        local fn = entry and entry.alive
        if type(fn) ~= "function" then return true end
        local ok, value = pcall(fn)
        return ok and value == true
    end

    -- on("Other:event", fn) or on("own", fn) -> off()
    function ev.on(name, fn)
        if not liveNow() then
            return function() return false end
        end
        if type(fn) ~= "function" then error("Mod.events.on: callback must be a function", 2) end
        local full = qualify(id, name, false)
        local list = bus.handlers[full] or {}
        bus.handlers[full] = list
        local entry = { id = id, fn = fn, alive = alive }
        list[#list + 1] = entry
        local function off()
            for i, e in ipairs(list) do if e == entry then table.remove(list, i) break end end
            if #list == 0 and bus.handlers[full] == list then bus.handlers[full] = nil end
            ownership.removeCleanup(m, off)
            return true
        end
        m.cleanups = m.cleanups or {}
        m.cleanups[#m.cleanups + 1] = off
        return off
    end

    -- emit("name", ...) publishes "<ModId>:name" (or a fully qualified own name). Returns the number of handlers run.
    function ev.emit(name, ...)
        if not liveNow() then return 0 end
        local full = qualify(id, name, true)
        if eventLogger.isEnabled() then
            eventLogger.record("mod", full, ...)
        end
        local n = 0
        local snapshot = { table.unpack(bus.handlers[full] or {}) }
        for _, e in ipairs(snapshot) do
            if entryLive(e) then
                n = n + 1
                local ok, err = pcall(e.fn, ...)
                if not ok then log.modError(e.id, "handler for %s failed: %s", full, tostring(err)) end
            end
        end
        return n
    end

    -- export(tbl): publishes this mod's API; other mods get it with import("ThisMod").
    function api.export(tbl)
        if not liveNow() then return nil end
        if type(tbl) ~= "table" then error("Mod.export expects a table", 2) end
        local existing = bus.exports[id]
        if existing ~= nil and existing.alive ~= alive and entryLive(existing) then
            return nil -- another live activation owns this id's export; never overwrite it
        end
        local entry = { api = tbl, alive = alive }
        bus.exports[id] = entry
        ownership.defer(m, "export " .. id, function()
            if bus.exports[id] == entry then bus.exports[id] = nil end
        end)
        return tbl
    end

    -- import("OtherMod") -> its exported table, or nil, reason. OtherMod must be listed in this mod's dependencies.
    function api.import(other)
        if not liveNow() then return nil, "mod '" .. id .. "' is not active" end
        if type(other) ~= "string" then error("Mod.import expects a mod id", 2) end
        local declared = false
        for _, d in ipairs(m.dependencies or {}) do if d == other then declared = true end end
        if not declared then
            return nil, "'" .. other .. "' is not listed in this mod's dependencies"
        end
        local e = bus.exports[other]
        if not e then return nil, "'" .. other .. "' has not exported an API" end
        if not entryLive(e) then return nil, "'" .. other .. "' is disabled" end
        return e.api
    end
    return ev, api
end

return E
