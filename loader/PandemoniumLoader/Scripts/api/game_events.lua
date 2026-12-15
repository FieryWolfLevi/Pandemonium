-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_events: tiny pcall-protected event bus used by Mod.game.on(). Pure Lua (unit tested).
local eventLogger = require("core.event_logger")
local M = {}

-- opts.onError(ownerId, eventName, err), opts.onFirst(eventName) called when an event gets its first subscriber.
function M.new(opts)
    opts = opts or {}
    local bus = { handlers = {} }

    function bus.on(name, fn, owner)
        if type(name) ~= "string" or name == "" then error("event name must be a string", 2) end
        if type(fn) ~= "function" then error("event handler must be a function", 2) end
        local list = bus.handlers[name]
        if not list then
            list = {}
            bus.handlers[name] = list
        end
        list[#list + 1] = { fn = fn, owner = owner or "?" }
        if #list == 1 and opts.onFirst then pcall(opts.onFirst, name) end
        return function() -- unsubscribe
            for i, h in ipairs(list) do
                if h.fn == fn then table.remove(list, i) return true end
            end
            return false
        end
    end

    function bus.count(name)
        local l = bus.handlers[name]
        return l and #l or 0
    end

    -- Calls every handler; one failing handler never stops the others. Returns the number of handlers run and,
    -- when the first argument is a string and a handler returned a different string, the final replacement
    -- (each handler sees the text as changed by the previous ones).
    function bus.emit(name, ...)
        if eventLogger.isEnabled() then
            eventLogger.record("game", name, ...)
        end
        local list = bus.handlers[name]
        if not list then return 0 end
        local copy = { table.unpack(list) }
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
        for k in pairs(bus.handlers) do out[#out + 1] = k end
        table.sort(out)
        return out
    end

    return bus
end

return M
