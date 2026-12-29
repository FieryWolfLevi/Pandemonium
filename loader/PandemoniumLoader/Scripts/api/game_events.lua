-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_events: tiny pcall-protected event bus used by Mod.game.on(). Pure Lua (unit tested).
local eventLogger = require("core.event_logger")
local M = {}

-- opts.onError(ownerId, eventName, err), opts.onFirst(eventName) called when an event gets its first subscriber.
function M.new(opts)
    opts = opts or {}
    local bus = { handlers = {} }

    local function entryLive(entry)
        if type(entry) ~= "table" then return false end
        local predicate = entry.alive
        if type(predicate) ~= "function" then return true end
        local ok, value = pcall(predicate)
        return ok and value == true
    end

    local function liveList(name)
        local list = bus.handlers[name]
        if not list then return {} end
        local out = {}
        for _, entry in ipairs(list) do
            if entryLive(entry) then out[#out + 1] = entry end
        end
        return out
    end

    -- on(name, fn, owner, alive?) -> off(). Direct callers without an alive predicate stay always-live.
    function bus.on(name, fn, owner, alive)
        if type(name) ~= "string" or name == "" then error("event name must be a string", 2) end
        if type(fn) ~= "function" then error("event handler must be a function", 2) end
        if alive ~= nil and type(alive) ~= "function" then error("event liveness predicate must be a function", 2) end
        if alive ~= nil and not entryLive({ alive = alive }) then
            return function() return false end
        end
        local list = bus.handlers[name]
        if not list then
            list = {}
            bus.handlers[name] = list
        end
        local entry = { fn = fn, owner = owner or "?", alive = alive }
        list[#list + 1] = entry
        if #liveList(name) == 1 and opts.onFirst then pcall(opts.onFirst, name) end
        return function() -- unsubscribe this exact registration
            for i, h in ipairs(list) do
                if h == entry then
                    table.remove(list, i)
                    if #list == 0 and bus.handlers[name] == list then bus.handlers[name] = nil end
                    return true
                end
            end
            return false
        end
    end

    function bus.count(name)
        return #liveList(name)
    end

    -- Calls every live handler; dead entries are skipped and not counted. One failing handler never stops the
    -- others. Returns the number of handlers run and, when the first argument is a string and a handler returned
    -- a different string, the final replacement (each handler sees the text as changed by the previous ones).
    function bus.emit(name, ...)
        if eventLogger.isEnabled() then
            eventLogger.record("game", name, ...)
        end
        local copy = liveList(name)
        if #copy == 0 then return 0 end
        local args = table.pack(...)
        local original = args[1]
        for _, h in ipairs(copy) do
            local ok, res = pcall(h.fn, table.unpack(args, 1, args.n))
            if not ok then
                if opts.onError then pcall(opts.onError, h.owner, name, res) end
            elseif type(original) == "string" and type(res) == "string" then
                args[1] = res
            end
        end
        if type(original) == "string" and args[1] ~= original then return #copy, args[1] end
        return #copy
    end

    function bus.names()
        local out = {}
        for k, list in pairs(bus.handlers) do
            for _, entry in ipairs(list) do
                if entryLive(entry) then out[#out + 1] = k; break end
            end
        end
        table.sort(out)
        return out
    end

    return bus
end

return M
