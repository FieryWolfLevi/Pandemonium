local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.run_state: Mod.run, a small per-run key/value store persisted in Mod.data.
-- A new run starts when the game begins at level 1 / round 0 (best effort) or when the mod calls reset().
-- Pure enough to unit-test: the game wiring (gameStart / ending) is optional and injected by forMod.
local log = require("core.log")
local json = require("core.json")

local M = {}

M.DATA_KEY = "_run"   -- Mod.data key holding the current run record
M.MAX_KEY_LEN = 128

local function nowDefault() return os.time() end

local function copy(t)
    local o = {}
    for k, v in pairs(t or {}) do o[k] = v end
    return o
end

local function snapshot(r)
    return {
        id = r.id, seq = r.seq, started = r.started,
        level = r.level, round = r.round,
        values = copy(r.values),
    }
end

local function validKey(key)
    return type(key) == "string" and #key > 0 and #key <= M.MAX_KEY_LEN
end

-- In-memory data shim used when no Mod.data is supplied (tests, early calls).
local function memoryData()
    local values = {}
    return {
        get = function(key) return values[key] end,
        set = function(key, value) values[key] = value; return true end,
    }
end

-- opts: data (Mod.data), now (fn -> number, default os.time), id (mod id, for logs), alive (fn -> boolean)
-- Create the store lazily: nothing is written until the first get/set/reset/gameStart.
function M.create(opts)
    opts = opts or {}
    local data = opts.data or memoryData()
    local now = opts.now or nowDefault
    local modId = opts.id or "?"
    local alive = opts.alive or function() return true end
    local store = { handlers = {} }
    local rec -- current record, loaded lazily
    local loaded = false
    local touched = false

    local function newRecord(reason, previous)
        local seq = ((previous and tonumber(previous.seq)) or 0) + 1
        local stamp = now()
        local r = {
            id = tostring(stamp) .. "#" .. tostring(seq),
            seq = seq,
            started = stamp,
            values = {},
        }
        if reason == "perdition" or reason == "newGame" then
            r.level, r.round = 1, 0
        else
            r.level = previous and previous.level or nil
            r.round = previous and previous.round or nil
        end
        rec = r
        data.set(M.DATA_KEY, snapshot(r))
        return r, previous
    end

    local function load()
        if loaded then return rec end
        loaded = true
        local r = data.get(M.DATA_KEY)
        if type(r) ~= "table" or type(r.values) ~= "table" or r.id == nil then
            if r ~= nil and type(r) == "table" then
                log.modWarn(modId, "Mod.run: ignoring a damaged run record, starting a new run")
            end
            newRecord("init", nil)
        else
            rec = r
        end
        return rec
    end

    local function save()
        if rec then return data.set(M.DATA_KEY, snapshot(rec)) end
        return true
    end

    local function fireReset(previous, current, reason, extra)
        local ctx = { id = current.id, previousId = previous and previous.id, reason = reason, started = current.started }
        if type(extra) == "table" then
            for k, v in pairs(extra) do
                if ctx[k] == nil then ctx[k] = v end
            end
        end
        local handlers = { table.unpack(store.handlers) }
        for _, h in ipairs(handlers) do
            if h.alive() then
                local ok, err = pcall(h.fn, ctx)
                if not ok then
                    h.errors = (h.errors or 0) + 1
                    if h.errors <= 5 then
                        log.modError(modId, "Mod.run.onReset failed: %s", tostring(err))
                    end
                end
            end
        end
    end

    function store.id()
        touched = true
        return load().id
    end

    function store.get(key, default)
        if not validKey(key) then error("Mod.run.get: key must be a non-empty string (max " .. M.MAX_KEY_LEN .. ")", 2) end
        touched = true
        local v = load().values[key]
        if v == nil then return default end
        return v
    end

    function store.set(key, value)
        if not validKey(key) then error("Mod.run.set: key must be a non-empty string (max " .. M.MAX_KEY_LEN .. ")", 2) end
        touched = true
        if value ~= nil then
            local ok, err = json.encode(value)
            if not ok then return false, "value is not JSON-encodable: " .. tostring(err) end
        end
        local r = load()
        if value == nil then
            if r.values[key] == nil then return true end
            r.values[key] = nil
        else
            r.values[key] = value
        end
        local ok, err = save()
        if not ok then return false, tostring(err) end
        return true
    end

    function store.delete(key) return store.set(key, nil) end
    function store.all() touched = true; return copy(load().values) end
    function store.started() touched = true; return load().started end

    -- Starts a new run: new id, empty values, onReset handlers run with {id, previousId, reason, ...}.
    -- extra fields (endingId, ...) are copied into the callback context.
    function store.reset(reason, extra)
        touched = true
        load()
        local previous = rec
        local r = newRecord(reason or "manual", previous)
        fireReset(previous, r, reason or "manual", extra)
        return r.id
    end

    -- Records the current level/round without starting a new run. Used for gameStart tracking when
    -- api/lifecycle owns the actual run boundaries.
    function store.track(state)
        if not alive() then return false end
        if type(state) ~= "table" then return false end
        local level = tonumber(state.level)
        if level == nil then return false end
        if not touched then
            local existing = data.get(M.DATA_KEY)
            if type(existing) ~= "table" or type(existing.values) ~= "table" or existing.id == nil then
                return true -- this mod never used Mod.run: do not create a record for it
            end
        end
        local round = tonumber(state.round) or 0
        local r = load()
        if r.level ~= level or tonumber(r.round) ~= round then
            r.level, r.round = level, round
            save()
        end
        return true
    end

    -- Called from the gameStart event. A level 1 / round 0 start begins a new run when the last known
    -- position was later than that. Returns true when the store was consulted.
    function store.onGameStart(state)
        if not alive() then return false end
        if type(state) ~= "table" then return false end
        local level = tonumber(state.level)
        if level == nil then return false end
        if not touched then
            local existing = data.get(M.DATA_KEY)
            if type(existing) ~= "table" or type(existing.values) ~= "table" or existing.id == nil then
                return true -- this mod never used Mod.run: do not create a record for it
            end
        end
        local round = tonumber(state.round) or 0
        local r = load()
        local newGame = level <= 1 and round <= 0
        -- The first gameStart of this process establishes the run; it is not a reset (a mod may
        -- already have stored per-run values while the title screen was up).
        local seenStart = tonumber(r.level) ~= nil
        if newGame and seenStart and (r.level ~= 1 or (tonumber(r.round) or 0) ~= 0) then
            store.reset("newGame")
            r = rec
        end
        if r.level ~= level or tonumber(r.round) ~= round then
            r.level, r.round = level, round
            save()
        end
        return true
    end

    -- fn(ctx) where ctx = {id, previousId, reason, started}; returns unsubscribe.
    function store.onReset(fn)
        if type(fn) ~= "function" then error("Mod.run.onReset: callback must be a function", 2) end
        touched = true
        local h = { fn = fn, alive = alive }
        store.handlers[#store.handlers + 1] = h
        return function()
            for i, e in ipairs(store.handlers) do
                if e == h then table.remove(store.handlers, i) return true end
            end
            return false
        end
    end

    -- Loads the record now (used by tests and by code that wants a stable id).
    function store.load() touched = true; load(); return rec end
    function store.close() store.handlers = {} end

    return store
end

-- Builds Mod.run for one mod and wires the shared run-lifecycle detector
-- (api/lifecycle: new game, game over with 0 lives, every ending). `opts.lifecycle` lets tests inject
-- a fake detector; `opts.lifecycleAvailable` overrides the auto-detection.
function M.forMod(m, api, Mod, opts)
    opts = opts or {}
    local alive = ownership.aliveFn(m)
    local store = M.create({
        data = Mod.data,
        id = m.id,
        alive = alive,
        now = function() return os.time() end,
    })

    local lifecycle = opts.lifecycle
    if lifecycle == nil then
        local ok, mod = pcall(require, "api.lifecycle")
        if ok then lifecycle = mod end
    end
    local lifecycleLive = opts.lifecycleAvailable
    if lifecycleLive == nil and type(lifecycle) == "table" then
        if type(lifecycle.available) == "function" then
            local ok, live = pcall(lifecycle.available)
            lifecycleLive = ok and live == true
        elseif opts.lifecycle ~= nil then
            lifecycleLive = true
        end
    end
    lifecycleLive = lifecycleLive == true

    local unsubs = {}
    if lifecycleLive and type(lifecycle) == "table" and type(lifecycle.on) == "function" then
        local ok, off = pcall(lifecycle.on, "runReset", function(ctx)
            if not alive() then return end
            ctx = type(ctx) == "table" and ctx or {}
            local reason = tostring(ctx.reason or "runReset")
            local endingId = ctx.id
            if reason == "gameOver" then
                reason = "perdition"
            elseif reason == "ending" and endingId == "END_000" then
                reason = "perdition"
            end
            store.reset(reason, { endingId = endingId, detail = ctx.info })
        end)
        if ok and type(off) == "function" then unsubs[#unsubs + 1] = off end
    end

    if type(Mod.game) == "table" and type(Mod.game.on) == "function" then
        local ok, off = pcall(Mod.game.on, "gameStart", function(state)
            -- With a live lifecycle detector the reset already happened (or is not a run boundary);
            -- gameStart only records the current position. Without one, keep the old verified
            -- level 1 / round 0 heuristic as a fallback.
            if lifecycleLive then
                store.track(state)
            else
                store.onGameStart(state)
            end
        end)
        if ok and type(off) == "function" then unsubs[#unsubs + 1] = off end
        -- Old fallback: a Mod.game "ending" event (if another module ever provides one). The shared
        -- lifecycle detector is the normal path and does not need this duplicate.
        if not lifecycleLive then
            local okE, offE = pcall(Mod.game.on, "ending", function(info)
                if not alive() then return end
                local id = type(info) == "table" and (info.id or info.ending or info.key) or info
                local heading = type(info) == "table" and info.heading or nil
                if id == "END_000" or heading == "BAD" then store.reset("perdition") end
            end)
            if okE and type(offE) == "function" then unsubs[#unsubs + 1] = offE end
        end
    end
    function store.close()
        for _, off in ipairs(unsubs) do pcall(off) end
        unsubs = {}
        store.handlers = {}
    end
    if type(m.cleanups) == "table" then
        m.cleanups[#m.cleanups + 1] = function() store.close() end
    end
    return store
end

return M
