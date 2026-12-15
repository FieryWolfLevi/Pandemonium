local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.trophies: Mod.trophies, mod-local achievements. Steam-independent and fully offline.
-- Trophies are registered by the mod on every launch; unlock state and progress are kept in
-- Mod.data (Mods/<id>/data.json) so they survive restarts. Nothing here touches the engine.
local log = require("core.log")

local M = {}
M.DATA_KEY = "pndm.trophies"

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Ids are strings (numbers are accepted for convenience). An id is local to the owning mod.
local function normId(id)
    if type(id) == "number" then
        if id ~= math.floor(id) then return nil end
        id = tostring(id)
    end
    if type(id) ~= "string" then return nil end
    id = trim(id)
    if id == "" or #id > 128 then return nil end
    return id
end

local function copyDef(d)
    return {
        id = d.id,
        name = d.name,
        description = d.description,
        icon = d.icon,
        hidden = d.hidden,
        counter = d.counter,
        goal = d.goal,
    }
end

local function copyProgress(p)
    if type(p) ~= "table" then return nil end
    return { cur = p.cur, max = p.max }
end

-- opts.now() -> epoch seconds (tests inject a clock); defaults to os.time().
function M.forMod(m, api, Mod, opts)
    opts = opts or {}
    local modId = m.id
    local clock = opts.now or os.time

    local defs, order = {}, {}
    local state, loaded = nil, false
    local t = {}

    local function logError(fmt, ...)
        log.modError(modId, "[trophies] " .. fmt, ...)
    end

    local function load()
        if loaded then return end
        loaded = true
        local v = Mod.data and Mod.data.get(M.DATA_KEY)
        if type(v) == "table" then state = v else state = {} end
    end

    local function deepCopy(v)
        if type(v) ~= "table" then return v end
        local o = {}
        for k, x in pairs(v) do o[k] = deepCopy(x) end
        return o
    end

    local function save()
        if not (Mod.data and type(Mod.data.set) == "function") then
            return false, "Mod.data is unavailable"
        end
        -- Mod.data ignores a write when the value is the same table it already holds; we mutate
        -- `state` in place, so pass a fresh copy to make sure the write is scheduled.
        local ok, err = Mod.data.set(M.DATA_KEY, deepCopy(state))
        if not ok then return false, tostring(err or "cannot write Mod.data") end
        return true
    end

    local function timestamp()
        local v = clock()
        if type(v) ~= "number" then v = os.time() end
        return math.floor(v)
    end

    local unlockHandlers = {}
    local function toastUnlocked(def)
        for _, fn in ipairs({ table.unpack(unlockHandlers) }) do
            local okH, errH = pcall(fn, copyDef(def))
            if not okH then logError("unlock handler failed: %s", tostring(errH)) end
        end
        if not (Mod.ui and type(Mod.ui.toast) == "function") then return end
        local ok, err = pcall(Mod.ui.toast, "Trophy unlocked: " .. def.name)
        if not ok then logError("toast failed: %s", tostring(err)) end
    end

    -- Marks an unlock record. Returns true when this call changed it.
    local function markUnlocked(def, rec)
        if rec.at ~= nil then return false end
        rec.at = timestamp()
        -- Kept so a removed definition still has a readable name if the player inspects data.json.
        rec.name = def.name
        return true
    end

    -- Registers a trophy. Definitions are not persisted (the mod calls add again on every launch);
    -- only unlock state and progress are.
    function t.add(def)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(def) ~= "table" then return nil, "add: a definition table is required" end
        local id = normId(def.id)
        if not id then return nil, "add: id must be a non-empty string or an integer" end
        if type(def.name) ~= "string" or not def.name:match("%S") then
            return nil, "add: name must be a non-empty string"
        end
        if def.description ~= nil and type(def.description) ~= "string" then
            return nil, "add: description must be a string"
        end
        if def.icon ~= nil and (type(def.icon) ~= "string" or def.icon == "") then
            return nil, "add: icon must be a non-empty string path"
        end
        if def.hidden ~= nil and type(def.hidden) ~= "boolean" then
            return nil, "add: hidden must be a boolean"
        end
        if def.counter ~= nil and (type(def.counter) ~= "string" or def.counter == "") then
            return nil, "add: counter must be the name of a Mod.counters counter"
        end
        if def.goal ~= nil and (type(def.goal) ~= "number" or def.goal <= 0) then
            return nil, "add: goal must be a number greater than 0"
        end
        if def.counter ~= nil and def.goal == nil then
            return nil, "add: goal is required when counter is set"
        end
        if def.counter == nil and def.goal ~= nil then
            return nil, "add: goal needs a counter"
        end
        if defs[id] then
            return nil, "add: trophy '" .. id .. "' is already registered"
        end
        if def.counter ~= nil then
            local counters = Mod.counters
            if type(counters) ~= "table" or type(counters.has) ~= "function" then
                return nil, "add: Mod.counters is unavailable"
            end
            if not counters.has(def.counter) then
                return nil, "add: counter '" .. def.counter .. "' is not defined (call Mod.counters.define first)"
            end
        end
        local d = {
            id = id,
            name = trim(def.name),
            description = def.description or "",
            icon = def.icon,
            hidden = def.hidden == true,
            counter = def.counter,
            goal = def.goal,
        }
        defs[id] = d
        order[#order + 1] = id
        ownership.defer(m, "trophies registration " .. id, function()
            defs[id] = nil
            for i = #order, 1, -1 do
                if order[i] == id then table.remove(order, i); break end
            end
        end)
        if d.counter then
            -- Progress follows the counter: every change stores cur/goal and unlocks at the goal.
            local function sync(value) t.progress(id, value, d.goal) end
            local off = Mod.counters.onChange(function(name, value)
                if name == d.counter and defs[id] == d then sync(value) end
            end)
            ownership.defer(m, "trophies counter binding " .. id, function() off() end)
            sync(Mod.counters.get(d.counter))
        end
        return true
    end

    -- Unlocks a trophy: stores the unlock time, shows a toast and returns true.
    -- A second unlock returns false, "already unlocked"; unknown ids return nil, err.
    function t.unlock(id)
        local sid = normId(id)
        if not sid then return nil, "unlock: id must be a non-empty string or an integer" end
        local def = defs[sid]
        if not def then return nil, "unlock: unknown trophy '" .. sid .. "'" end
        load()
        local rec = state[sid]
        if type(rec) ~= "table" then
            rec = {}
            state[sid] = rec
        end
        if rec.at ~= nil then return false, "already unlocked" end
        markUnlocked(def, rec)
        local ok, err = save()
        if not ok then
            rec.at = nil
            rec.name = nil
            return nil, err
        end
        toastUnlocked(def)
        return true
    end

    function t.isUnlocked(id)
        local sid = normId(id)
        if not sid then return false end
        load()
        local rec = state[sid]
        return type(rec) == "table" and rec.at ~= nil
    end

    -- Records progress. When cur reaches max the trophy unlocks (with a toast).
    -- Returns true and whether it just unlocked. Calling progress(id) without cur/max
    -- returns the stored {cur, max} or nil.
    function t.progress(id, cur, max)
        local sid = normId(id)
        if not sid then return nil, "progress: id must be a non-empty string or an integer" end
        local def = defs[sid]
        if not def then return nil, "progress: unknown trophy '" .. sid .. "'" end
        load()
        local rec = state[sid]
        if type(rec) ~= "table" then
            rec = {}
            state[sid] = rec
        end
        if cur == nil and max == nil then return copyProgress(rec.progress) end
        if type(cur) ~= "number" or type(max) ~= "number" then
            return nil, "progress: cur and max must be numbers"
        end
        if max <= 0 then return nil, "progress: max must be greater than 0" end
        if cur < 0 then cur = 0 end
        if cur > max then cur = max end
        local old = rec.progress
        local changed = not (type(old) == "table" and old.cur == cur and old.max == max)
        if changed then
            rec.progress = { cur = cur, max = max }
        end
        local unlockedNow = false
        if cur >= max and rec.at == nil then
            markUnlocked(def, rec)
            unlockedNow = true
        end
        if changed or unlockedNow then
            local ok, err = save()
            if not ok then
                if changed then rec.progress = old end
                if unlockedNow then rec.at = nil; rec.name = nil end
                return nil, err
            end
        end
        if unlockedNow then toastUnlocked(def) end
        return true, unlockedNow
    end

    -- All registered trophies in registration order, with their unlock state and progress.
    -- Hidden trophies are included (hide them yourself if you build a viewer).
    function t.list()
        load()
        local out = {}
        for _, sid in ipairs(order) do
            local def = defs[sid]
            local rec = state[sid]
            local e = copyDef(def)
            e.unlocked = type(rec) == "table" and rec.at ~= nil
            e.unlockedAt = e.unlocked and rec.at or nil
            e.progress = copyProgress(type(rec) == "table" and rec.progress or nil)
            out[#out + 1] = e
        end
        return out
    end

    -- onUnlock(fn(trophy)) -> unsubscribe. Runs after a trophy unlocks (not for already unlocked ones).
    function t.onUnlock(fn)
        if type(fn) ~= "function" then error("Mod.trophies.onUnlock: callback must be a function", 2) end
        unlockHandlers[#unlockHandlers + 1] = fn
        local function off()
            for i, f in ipairs(unlockHandlers) do if f == fn then table.remove(unlockHandlers, i); return true end end
            return false
        end
        ownership.defer(m, "trophies unlock handler", function() off() end)
        return off
    end

    -- Forgets the unlock state and progress of a trophy (seasonal resets, debugging). Returns true.
    function t.reset(id)
        local sid = normId(id)
        if not sid then return nil, "reset: id must be a non-empty string or an integer" end
        if not defs[sid] then return nil, "reset: unknown trophy '" .. sid .. "'" end
        load()
        state[sid] = nil
        local ok, err = save()
        if not ok then return nil, err end
        return true
    end

    -- { total, unlocked, percent } over the registered trophies.
    function t.stats()
        local total, unlocked = 0, 0
        for _, e in ipairs(t.list()) do
            total = total + 1
            if e.unlocked then unlocked = unlocked + 1 end
        end
        return { total = total, unlocked = unlocked, percent = total > 0 and (unlocked * 100 / total) or 0 }
    end

    function t.get(id)
        local sid = normId(id)
        if not sid then return nil end
        for _, e in ipairs(t.list()) do
            if e.id == sid then return e end
        end
        return nil
    end

    return t
end

return M
