-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.effects: Mod.effects, effects that mods define once and any mod can apply.
--
-- An effect is registered under "<modId>:<name>". Its owner supplies apply/remove callbacks; every mod can then
-- apply it to a target (any value: a UObject, a table, a string key), with optional duration, stacking and a
-- source. All mods share one registry, so a mod can reuse "OtherMod:burn" without copying its logic. When the owner
-- is disabled its effects are removed from every target and unregistered.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}

M.STACKING = { refresh = true, stack = true, replace = true, ignore = true }

-- One registry per loader instance (the registry passes it as api.shared.effects).
function M.newShared()
    return {
        defs = {},       -- fullId -> { id, owner, name, ... callbacks, schedule }
        order = {},
        targets = setmetatable({}, { __mode = "k" }), -- target -> { fullId -> instance }
        strTargets = {},                              -- string/number targets
        instances = {},                               -- every live instance, in apply order
        listeners = {},
        seq = 0,
    }
end

local function fullName(ownerId, name) return ownerId .. ":" .. name end

local function validName(name)
    return type(name) == "string" and name:match("^[%w_%.%-]+$") ~= nil and #name <= 96
end

local function targetStore(S, target)
    if type(target) == "string" or type(target) == "number" or type(target) == "boolean" then
        return S.strTargets
    end
    return S.targets
end

local function targetLabel(target)
    if type(target) == "string" then return target end
    local ok, name = pcall(function() return target:GetFullName() end)
    if ok and type(name) == "string" then return name end
    return tostring(target)
end

local function emit(S, event, info)
    for _, l in ipairs({ table.unpack(S.listeners) }) do
        if l.event == event or l.event == "*" then
            local ok, err = pcall(l.fn, info, event)
            if not ok then log.modError(l.mod, "[effects] listener failed: %s", tostring(err)) end
        end
    end
end

local function snapshot(inst)
    return {
        id = inst.effectId, effect = inst.effectId, target = inst.target, stacks = inst.stacks,
        source = inst.source, expiresIn = inst.expiresIn, data = inst.data, applied = inst.seq,
    }
end

-- Removes one instance and runs the remove callback. reason: "removed"|"expired"|"cleared"|"disabled"|"replaced".
local function dropInstance(S, inst, reason)
    if inst.dead then return false end
    inst.dead = true
    inst.token = (inst.token or 0) + 1
    local store = targetStore(S, inst.target)
    local perTarget = store[inst.target]
    if perTarget then
        perTarget[inst.effectId] = nil
        if next(perTarget) == nil then store[inst.target] = nil end
    end
    for i = #S.instances, 1, -1 do
        if S.instances[i] == inst then table.remove(S.instances, i); break end
    end
    local def = inst.def
    if def and def.remove and not def.disabled then
        local ok, err = pcall(def.remove, { effect = inst.effectId, target = inst.target, stacks = inst.stacks,
            source = inst.source, data = inst.data, reason = reason })
        if not ok then log.modError(def.owner, "[effects] remove callback of '%s' failed: %s", inst.effectId, tostring(err)) end
    end
    emit(S, reason == "expired" and "expired" or "removed", snapshot(inst))
    return true
end

function M.forMod(m, api, Mod, opts)
    opts = opts or {}
    local S = (api and api.shared and api.shared.effects) or opts.shared or M.newShared()
    if api and api.shared and not api.shared.effects then api.shared.effects = S end
    local modId = m.id
    local E = {}
    local owned = {}   -- fullIds defined by this mod

    local function schedule(ms, fn)
        if opts.schedule then return opts.schedule(ms, fn) end
        if type(Mod.timer) == "table" and type(Mod.timer.after) == "function" then
            return Mod.timer.after(ms, fn)
        end
        return nil
    end

    local function resolve(effectId)
        if type(effectId) ~= "string" or effectId == "" then return nil, "effect id must be a string" end
        local full = effectId:find(":", 1, true) and effectId or fullName(modId, effectId)
        local def = S.defs[full]
        if not def then return nil, "unknown effect '" .. full .. "'" end
        return def, full
    end

    -- define(name, def) -> fullId | nil, err
    -- def = { name?, apply = fn(ctx), remove? = fn(ctx), stacking? = "refresh"|"stack"|"replace"|"ignore",
    --         maxStacks? = n, duration? = ms }
    function E.define(name, def)
        if m.enabled == false then return nil, "mod is disabled" end
        if not validName(name) then return nil, "define: name may only contain letters, digits, _ . -" end
        if type(def) ~= "table" then return nil, "define: a definition table is required" end
        if type(def.apply) ~= "function" then return nil, "define: apply must be a function" end
        if def.remove ~= nil and type(def.remove) ~= "function" then return nil, "define: remove must be a function" end
        local stacking = def.stacking or "refresh"
        if not M.STACKING[stacking] then return nil, "define: stacking must be refresh, stack, replace or ignore" end
        if def.maxStacks ~= nil and (type(def.maxStacks) ~= "number" or def.maxStacks < 1) then
            return nil, "define: maxStacks must be a number >= 1"
        end
        if def.duration ~= nil and (type(def.duration) ~= "number" or def.duration <= 0) then
            return nil, "define: duration must be a number of milliseconds > 0"
        end
        local full = fullName(modId, name)
        if S.defs[full] then return nil, "define: effect '" .. full .. "' is already defined" end
        S.defs[full] = {
            id = full, owner = modId, name = type(def.name) == "string" and def.name or name,
            apply = def.apply, remove = def.remove, stacking = stacking,
            maxStacks = def.maxStacks and math.floor(def.maxStacks) or (stacking == "stack" and 99 or 1),
            duration = def.duration, schedule = schedule,
        }
        S.order[#S.order + 1] = full
        owned[full] = true
        if api and api.shared and api.shared.conflicts then
            pcall(api.shared.conflicts.claim, "effect", full, modId)
        end
        ownership.defer(m, "effect " .. full, function()
            local d = S.defs[full]
            -- Drop every live instance of this effect (on any target) before unregistering.
            for i = #S.instances, 1, -1 do
                local inst = S.instances[i]
                if inst and inst.effectId == full then dropInstance(S, inst, "disabled") end
            end
            if d then d.disabled = true end
            S.defs[full] = nil
            for i = #S.order, 1, -1 do if S.order[i] == full then table.remove(S.order, i) end end
            owned[full] = nil
            if api and api.shared and api.shared.conflicts then
                pcall(api.shared.conflicts.release, "effect", full, modId)
            end
        end)
        return full
    end

    -- apply(effectId, target, opts?) -> instance | nil, err
    -- opts = { duration = ms, source = any, stacks = n, data = any }. effectId may be "Owner:name" or the bare name
    -- of one of this mod's own effects. Returns { id, stacks, remove = fn, isActive = fn, expiresIn }.
    function E.apply(effectId, target, o)
        if m.enabled == false then return nil, "mod is disabled" end
        local def, full = resolve(effectId)
        if not def then return nil, full end
        if target == nil then return nil, "apply: target is required" end
        o = o or {}
        local store = targetStore(S, target)
        local per = store[target]
        local inst = per and per[full]
        local addStacks = math.max(1, math.floor(tonumber(o.stacks) or 1))
        local duration = o.duration or def.duration
        if duration ~= nil and (type(duration) ~= "number" or duration <= 0) then
            return nil, "apply: duration must be a number of milliseconds > 0"
        end
        local ctxBase = { effect = full, target = target, source = o.source, data = o.data }

        if inst and not inst.dead then
            if def.stacking == "ignore" then return nil, "already applied" end
            if def.stacking == "replace" then
                dropInstance(S, inst, "replaced")
                inst = nil
            end
        end

        local created = false
        if not inst then
            S.seq = S.seq + 1
            inst = { effectId = full, def = def, target = target, stacks = 0, source = o.source, data = o.data, seq = S.seq }
            created = true
        end
        local before = inst.stacks
        if def.stacking == "stack" then
            inst.stacks = math.min(def.maxStacks, inst.stacks + addStacks)
        else
            inst.stacks = 1
        end
        if o.source ~= nil then inst.source = o.source end
        if o.data ~= nil then inst.data = o.data end

        -- Run apply first so a failing apply never leaves a registered instance behind.
        if created or inst.stacks ~= before then
            ctxBase.stacks, ctxBase.previousStacks, ctxBase.refreshed = inst.stacks, before, not created
            local ok, err = pcall(def.apply, ctxBase)
            if not ok then
                log.modError(def.owner, "[effects] apply callback of '%s' failed: %s", full, tostring(err))
                if created then return nil, "apply callback failed: " .. tostring(err) end
                inst.stacks = before
                return nil, "apply callback failed: " .. tostring(err)
            end
        end
        if created then
            store[target] = store[target] or {}
            store[target][full] = inst
            S.instances[#S.instances + 1] = inst
        end

        inst.token = (inst.token or 0) + 1
        inst.expiresIn = duration
        if duration then
            local token = inst.token
            local handle = def.schedule(duration, function()
                if inst.dead or inst.token ~= token then return end
                dropInstance(S, inst, "expired")
            end)
            if handle == nil and not opts.schedule then
                -- No timer available: the effect stays until it is removed explicitly.
                inst.expiresIn = nil
            end
        end

        emit(S, "applied", snapshot(inst))
        return {
            id = full, stacks = inst.stacks, expiresIn = inst.expiresIn,
            remove = function() return dropInstance(S, inst, "removed") end,
            isActive = function() return not inst.dead end,
        }
    end

    function E.remove(effectId, target)
        local def, full = resolve(effectId)
        if not def then return false, full end
        local per = targetStore(S, target)[target]
        local inst = per and per[full]
        if not inst then return false end
        return dropInstance(S, inst, "removed")
    end

    -- Removes every effect from a target. Returns the number removed.
    function E.clear(target)
        local per = targetStore(S, target)[target]
        if not per then return 0 end
        local list = {}
        for _, inst in pairs(per) do list[#list + 1] = inst end
        table.sort(list, function(a, b) return a.seq < b.seq end)
        for _, inst in ipairs(list) do dropInstance(S, inst, "cleared") end
        return #list
    end

    function E.has(effectId, target)
        local def, full = resolve(effectId)
        if not def then return false end
        local per = targetStore(S, target)[target]
        return per ~= nil and per[full] ~= nil
    end

    function E.stacks(effectId, target)
        local def, full = resolve(effectId)
        if not def then return 0 end
        local per = targetStore(S, target)[target]
        local inst = per and per[full]
        return inst and inst.stacks or 0
    end

    -- Effects currently on a target, in apply order.
    function E.active(target)
        local per = targetStore(S, target)[target]
        local out = {}
        for _, inst in pairs(per or {}) do out[#out + 1] = snapshot(inst) end
        table.sort(out, function(a, b) return a.applied < b.applied end)
        return out
    end

    -- Every registered effect from every mod: [{ id, owner, name, stacking, maxStacks, duration, own }].
    function E.list()
        local out = {}
        for _, full in ipairs(S.order) do
            local d = S.defs[full]
            if d then
                out[#out + 1] = { id = d.id, owner = d.owner, name = d.name, stacking = d.stacking,
                    maxStacks = d.maxStacks, duration = d.duration, own = d.owner == modId }
            end
        end
        return out
    end

    function E.exists(effectId) return resolve(effectId) ~= nil end

    -- Number of live instances (all mods), for diagnostics.
    function E.count() return #S.instances end

    -- on("applied"|"removed"|"expired"|"*", fn(info)) -> unsubscribe
    function E.on(event, fn)
        if type(event) ~= "string" then error("Mod.effects.on: event must be a string", 2) end
        if type(fn) ~= "function" then error("Mod.effects.on: callback must be a function", 2) end
        local l = { event = event, fn = fn, mod = modId }
        S.listeners[#S.listeners + 1] = l
        local function off()
            for i, x in ipairs(S.listeners) do
                if x == l then table.remove(S.listeners, i); return true end
            end
            return false
        end
        ownership.defer(m, "effects listener", function() off() end)
        return off
    end

    E.describe = targetLabel
    return E
end

return M
