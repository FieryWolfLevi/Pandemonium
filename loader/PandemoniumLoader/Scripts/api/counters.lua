-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.counters: Mod.counters, persistent progression counters with thresholds.
--
-- A counter is a named number kept in Mod.data (key "pndm.counters"), so it survives restarts. Counters can be
-- scoped to the whole save ("forever", the default) or to one run ("run": reset when Mod.run starts a new run).
-- Thresholds fire once per counter lifetime (or once per run for run counters) and feed Mod.trophies via `bind`.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}
M.DATA_KEY = "pndm.counters"
M.MAX_NAME = 128

local function validName(name)
    return type(name) == "string" and name:match("%S") ~= nil and #name <= M.MAX_NAME
end

local function deepCopy(v)
    if type(v) ~= "table" then return v end
    local o = {}
    for k, x in pairs(v) do o[k] = deepCopy(x) end
    return o
end

function M.forMod(m, api, Mod)
    local modId = m.id
    local C = {}
    local defs = {}      -- name -> { scope, min, max, initial }
    local order = {}
    local state, loaded = nil, false -- state = { values = {name=n}, fired = {name = {["5"]=true}} }
    local watchers = {}  -- name -> list of { at, fn, id, off }
    local changeHandlers = {}
    local resetUnsub

    local function load()
        if loaded then return end
        loaded = true
        local v = Mod.data and Mod.data.get(M.DATA_KEY)
        state = { values = {}, fired = {} }
        if type(v) == "table" then
            if type(v.values) == "table" then
                for k, n in pairs(v.values) do if type(k) == "string" and type(n) == "number" then state.values[k] = n end end
            end
            if type(v.fired) == "table" then
                for k, t in pairs(v.fired) do
                    if type(k) == "string" and type(t) == "table" then state.fired[k] = deepCopy(t) end
                end
            end
        end
    end

    local function save()
        if not (Mod.data and type(Mod.data.set) == "function") then return false, "Mod.data is unavailable" end
        local ok, err = Mod.data.set(M.DATA_KEY, deepCopy(state))
        if not ok then return false, tostring(err) end
        return true
    end

    local function def(name)
        local d = defs[name]
        if not d then error("Mod.counters: unknown counter '" .. tostring(name) .. "' (call define first)", 3) end
        return d
    end

    local function clamp(d, v)
        if d.min and v < d.min then v = d.min end
        if d.max and v > d.max then v = d.max end
        return v
    end

    local function thresholdKey(at) return string.format("%.14g", at) end

    local function fireWatchers(name, old, new)
        local list = watchers[name]
        if not list then return end
        local firedSet = state.fired[name]
        if not firedSet then firedSet = {}; state.fired[name] = firedSet end
        local pending = {}
        for _, w in ipairs(list) do
            local key = thresholdKey(w.at)
            if new >= w.at and not firedSet[key] and w.active then pending[#pending + 1] = { w = w, key = key } end
        end
        for _, p in ipairs(pending) do
            firedSet[p.key] = true
            local ok, err = pcall(p.w.fn, new, name, p.w.at)
            if not ok then log.modError(modId, "[counters] threshold handler for '%s' failed: %s", name, tostring(err)) end
        end
        if #pending > 0 then save() end
    end

    local function changed(name, old, new)
        for _, fn in ipairs({ table.unpack(changeHandlers) }) do
            local ok, err = pcall(fn, name, new, old)
            if not ok then log.modError(modId, "[counters] change handler failed: %s", tostring(err)) end
        end
        fireWatchers(name, old, new)
    end

    -- define(name, { scope = "forever"|"run", initial = 0, min = nil, max = nil }) -> true | nil, err
    -- Defining the same name again with the same options is accepted (so main.lua can run on every launch).
    function C.define(name, opts)
        if m.enabled == false then return nil, "mod is disabled" end
        if not validName(name) then return nil, "define: name must be a non-empty string" end
        opts = opts or {}
        if type(opts) ~= "table" then return nil, "define: options must be a table" end
        local scope = opts.scope or "forever"
        if scope ~= "forever" and scope ~= "run" then return nil, "define: scope must be \"forever\" or \"run\"" end
        for _, k in ipairs({ "initial", "min", "max" }) do
            if opts[k] ~= nil and (type(opts[k]) ~= "number" or opts[k] ~= opts[k]) then
                return nil, "define: " .. k .. " must be a number"
            end
        end
        if opts.min and opts.max and opts.min > opts.max then return nil, "define: min is above max" end
        local d = { scope = scope, min = opts.min, max = opts.max, initial = opts.initial or 0 }
        if defs[name] then
            local o = defs[name]
            if o.scope ~= d.scope or o.min ~= d.min or o.max ~= d.max or o.initial ~= d.initial then
                return nil, "define: counter '" .. name .. "' is already defined with different options"
            end
            return true
        end
        load()
        defs[name] = d
        order[#order + 1] = name
        if state.values[name] == nil then state.values[name] = clamp(d, d.initial) end
        if d.scope == "run" and not resetUnsub and type(Mod.run) == "table" and type(Mod.run.onReset) == "function" then
            local ok, off = pcall(Mod.run.onReset, function() C.resetRun() end)
            if ok then resetUnsub = off end
        end
        return true
    end

    function C.get(name)
        load()
        local d = def(name)
        local v = state.values[name]
        if v == nil then return clamp(d, d.initial) end
        return v
    end

    function C.set(name, value)
        if type(value) ~= "number" or value ~= value then error("Mod.counters.set: value must be a number", 2) end
        load()
        local d = def(name)
        local old = C.get(name)
        local new = clamp(d, value)
        if new == old then return new end
        state.values[name] = new
        save()
        changed(name, old, new)
        return new
    end

    function C.add(name, amount)
        if amount == nil then amount = 1 end
        if type(amount) ~= "number" or amount ~= amount then error("Mod.counters.add: amount must be a number", 2) end
        return C.set(name, C.get(name) + amount)
    end

    -- Raises the counter to `value` when it is higher (high-score style).
    function C.max(name, value)
        if type(value) ~= "number" then error("Mod.counters.max: value must be a number", 2) end
        local cur = C.get(name)
        if value > cur then return C.set(name, value) end
        return cur
    end

    -- Back to the initial value and forget fired thresholds, so they can fire again.
    function C.reset(name)
        load()
        local d = def(name)
        local old = C.get(name)
        local new = clamp(d, d.initial)
        state.values[name] = new
        state.fired[name] = nil
        save()
        if new ~= old then
            for _, fn in ipairs({ table.unpack(changeHandlers) }) do pcall(fn, name, new, old) end
        end
        return new
    end

    -- Resets every counter whose scope is "run" (called automatically on a new Mod.run run).
    function C.resetRun()
        local n = 0
        for _, name in ipairs(order) do
            if defs[name].scope == "run" then C.reset(name); n = n + 1 end
        end
        return n
    end

    -- onReach(name, threshold, fn) -> handle { cancel = fn }. fn(value, name, threshold) runs once when the
    -- counter first reaches the threshold (immediately if it already has and was never reported).
    function C.onReach(name, threshold, fn)
        if type(threshold) ~= "number" then error("Mod.counters.onReach: threshold must be a number", 2) end
        if type(fn) ~= "function" then error("Mod.counters.onReach: callback must be a function", 2) end
        load()
        def(name)
        watchers[name] = watchers[name] or {}
        local w = { at = threshold, fn = fn, active = true }
        table.insert(watchers[name], w)
        ownership.defer(m, "counters watcher " .. name, function() w.active = false end)
        fireWatchers(name, nil, C.get(name))
        return { cancel = function() w.active = false end }
    end

    -- onChange(fn(name, new, old)) -> unsubscribe
    function C.onChange(fn)
        if type(fn) ~= "function" then error("Mod.counters.onChange: callback must be a function", 2) end
        changeHandlers[#changeHandlers + 1] = fn
        local off = function()
            for i, f in ipairs(changeHandlers) do if f == fn then table.remove(changeHandlers, i); return true end end
            return false
        end
        ownership.defer(m, "counters change handler", function() off() end)
        return off
    end

    function C.has(name) return defs[name] ~= nil end

    -- [{name, value, scope, min, max}] in definition order.
    function C.list()
        load()
        local out = {}
        for _, name in ipairs(order) do
            local d = defs[name]
            out[#out + 1] = { name = name, value = C.get(name), scope = d.scope, min = d.min, max = d.max }
        end
        return out
    end

    ownership.defer(m, "counters run reset", function()
        if type(resetUnsub) == "function" then pcall(resetUnsub) end
        resetUnsub = nil
        watchers, changeHandlers = {}, {}
    end)

    return C
end

return M
