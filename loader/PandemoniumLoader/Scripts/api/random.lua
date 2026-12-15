-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.random: Mod.random, deterministic seeded random numbers for mods.
--
-- The generator is SplitMix64 on Lua's 64-bit integers, so the same seed gives the same numbers on every
-- platform and session. A root seed derives independent named streams ("loot", "map", ...): drawing from one
-- stream never changes what another stream returns, so adding a draw in one system does not shift the others.
-- Seed and stream positions can be saved to Mod.data and restored, which makes a run reproducible after a restart.
local M = {}

M.DATA_KEY = "pndm.random"
M.DEFAULT_STREAM = "main"

local GOLDEN = 0x9E3779B97F4A7C15
local MUL1 = 0xBF58476D1CE4E5B9
local MUL2 = 0x94D049BB133111EB
local FNV_OFFSET = 0xCBF29CE484222325
local FNV_PRIME = 0x100000001B3
local INV_2_53 = 1.0 / 9007199254740992.0

local function mix(z)
    z = (z ~ (z >> 30)) * MUL1
    z = (z ~ (z >> 27)) * MUL2
    return z ~ (z >> 31)
end

local function hashString(s)
    local h = FNV_OFFSET
    for i = 1, #s do h = (h ~ s:byte(i)) * FNV_PRIME end
    return mix(h)
end

-- Seeds are integers, integral floats or strings. Returns a 64-bit integer, or nil + error.
function M.normalizeSeed(value)
    local t = type(value)
    if t == "number" then
        if value ~= value or value == math.huge or value == -math.huge then return nil, "seed must be a finite number" end
        if math.type(value) == "integer" then return value end
        if value == math.floor(value) and value >= -2^62 and value <= 2^62 then return math.tointeger(value) end
        return hashString(string.format("%.17g", value))
    elseif t == "string" then
        if value == "" then return nil, "seed must not be an empty string" end
        return hashString(value)
    end
    return nil, "seed must be a number or a string"
end

local function hex(n) return string.format("%016x", n) end
local function parseHex(s)
    if type(s) ~= "string" or not s:match("^%x+$") or #s > 16 then return nil end
    return math.tointeger(tonumber(s, 16)) or (function()
        -- tonumber(s, 16) wraps for 16-digit values on Lua 5.4; keep an explicit fallback
        local n = 0
        for i = 1, #s do n = (n << 4) | tonumber(s:sub(i, i), 16) end
        return n
    end)()
end

-- A single generator. Exposed publicly as a "stream".
local function newStream(name, seed)
    local g = { name = name, calls = 0 }
    local initial, state = seed, seed
    local s = {}

    local function nextInt()
        state = state + GOLDEN
        g.calls = g.calls + 1
        return mix(state)
    end

    s.name = name
    function s.next() return (nextInt() >> 11) * INV_2_53 end
    s.float = s.next

    -- Integer in [lo, hi] (inclusive). int(n) is 1..n.
    function s.int(lo, hi)
        if hi == nil then lo, hi = 1, lo end
        if math.type(lo) ~= "integer" or math.type(hi) ~= "integer" then
            if type(lo) == "number" and type(hi) == "number" and lo == math.floor(lo) and hi == math.floor(hi) then
                lo, hi = math.tointeger(lo), math.tointeger(hi)
            end
        end
        if math.type(lo) ~= "integer" or math.type(hi) ~= "integer" then
            error("Mod.random.int: bounds must be integers", 2)
        end
        if hi < lo then error("Mod.random.int: upper bound is below the lower bound", 2) end
        local span = hi - lo + 1
        if span <= 0 then return nextInt() end -- full 64-bit range
        -- rejection sampling on 63-bit draws removes modulo bias
        local rem = (math.maxinteger % span + 1) % span
        local v
        repeat v = nextInt() >> 1 until v <= math.maxinteger - rem
        return lo + v % span
    end

    function s.range(lo, hi)
        if type(lo) ~= "number" or type(hi) ~= "number" or hi < lo then
            error("Mod.random.range: expected lo <= hi", 2)
        end
        return lo + (hi - lo) * s.next()
    end

    function s.chance(p)
        if type(p) ~= "number" then error("Mod.random.chance: probability must be a number", 2) end
        if p <= 0 then return false end
        if p >= 1 then return true end
        return s.next() < p
    end

    function s.pick(list)
        if type(list) ~= "table" then error("Mod.random.pick: expected a list", 2) end
        local n = #list
        if n == 0 then return nil end
        return list[s.int(1, n)]
    end

    -- In-place Fisher-Yates shuffle; returns the list.
    function s.shuffle(list)
        if type(list) ~= "table" then error("Mod.random.shuffle: expected a list", 2) end
        for i = #list, 2, -1 do
            local j = s.int(1, i)
            list[i], list[j] = list[j], list[i]
        end
        return list
    end

    -- weighted({ {item, weight}, ... }) or weighted({ a = 3, b = 1 }) (map keys are sorted for stability).
    function s.weighted(entries)
        if type(entries) ~= "table" then error("Mod.random.weighted: expected a table", 2) end
        local items, total = {}, 0
        if #entries > 0 then
            for _, e in ipairs(entries) do
                local w = type(e) == "table" and tonumber(e[2] or e.weight) or nil
                if w and w > 0 then items[#items + 1] = { e[1] ~= nil and e[1] or e.item, w }; total = total + w end
            end
        else
            local keys = {}
            for k, w in pairs(entries) do if type(w) == "number" and w > 0 then keys[#keys + 1] = k end end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            for _, k in ipairs(keys) do items[#items + 1] = { k, entries[k] }; total = total + entries[k] end
        end
        if total <= 0 then return nil end
        local r = s.next() * total
        for _, it in ipairs(items) do
            r = r - it[2]
            if r < 0 then return it[1] end
        end
        return items[#items][1]
    end

    -- Position in the stream: an opaque hex string that setState accepts.
    function s.state() return hex(state) end
    function s.setState(text)
        local v = parseHex(text)
        if v == nil then return false, "invalid state" end
        state = v
        return true
    end
    function s.reset() state = initial; g.calls = 0 end
    function s.draws() return g.calls end
    return s
end

-- opts.now() -> integer used when seed() is called without a value (tests inject it).
function M.forMod(m, api, Mod, opts)
    opts = opts or {}
    local R = {}
    local rootSeed, rootInput
    local streams = {}
    local nonce = 0

    local function ensureSeed()
        if rootSeed == nil then
            -- Unseeded use stays usable: derive a fresh seed, remember it so it can be logged/persisted.
            R.seed()
        end
    end

    local function streamSeed(name)
        return mix(rootSeed ~ hashString(name))
    end

    -- seed(value?) -> normalized 64-bit seed. Without a value a fresh, non-deterministic seed is drawn.
    -- Reseeding drops every stream so all of them restart from their derived seeds.
    function R.seed(value)
        local normalized
        if value == nil then
            nonce = nonce + 1
            local clock = opts.now and opts.now() or (os.time() * 1000003 + math.floor(os.clock() * 1e6))
            normalized = mix(clock + nonce * GOLDEN)
            rootInput = nil
        else
            local err
            normalized, err = M.normalizeSeed(value)
            if normalized == nil then return nil, err end
            rootInput = value
        end
        rootSeed = normalized
        streams = {}
        return normalized
    end

    function R.getSeed() ensureSeed(); return rootSeed end
    function R.seedInput() return rootInput end

    function R.stream(name)
        if type(name) ~= "string" or name == "" then error("Mod.random.stream: name must be a non-empty string", 2) end
        ensureSeed()
        local s = streams[name]
        if not s then
            s = newStream(name, streamSeed(name))
            streams[name] = s
        end
        return s
    end

    -- The module-level draw functions use the "main" stream.
    for _, fn in ipairs({ "next", "float", "int", "range", "chance", "pick", "shuffle", "weighted" }) do
        R[fn] = function(...) return R.stream(M.DEFAULT_STREAM)[fn](...) end
    end

    -- Seeds from the current run id (Mod.run), so every new run draws a different but reproducible sequence.
    -- salt is optional text mixed in. Returns the seed or nil, err.
    function R.seedFromRun(salt)
        local run = Mod and Mod.run
        if type(run) ~= "table" or type(run.id) ~= "function" then return nil, "Mod.run is unavailable" end
        local ok, id = pcall(run.id)
        if not ok or id == nil then return nil, "no run id" end
        return R.seed(tostring(id) .. "|" .. tostring(salt or ""))
    end

    -- Saves the seed and the position of every stream used so far to Mod.data.
    function R.save(key)
        if not (Mod and Mod.data and Mod.data.set) then return false, "Mod.data is unavailable" end
        ensureSeed()
        local rec = { seed = hex(rootSeed), streams = {} }
        if type(rootInput) == "number" or type(rootInput) == "string" then rec.input = rootInput end
        for name, s in pairs(streams) do rec.streams[name] = s.state() end
        return Mod.data.set(key or M.DATA_KEY, rec)
    end

    -- Restores what save() stored. Returns true, or false + reason when nothing usable was saved.
    function R.restore(key)
        if not (Mod and Mod.data and Mod.data.get) then return false, "Mod.data is unavailable" end
        local rec = Mod.data.get(key or M.DATA_KEY)
        if type(rec) ~= "table" then return false, "nothing saved" end
        local seed = parseHex(rec.seed)
        if seed == nil then return false, "saved seed is invalid" end
        rootSeed, rootInput, streams = seed, rec.input, {}
        for name, st in pairs(type(rec.streams) == "table" and rec.streams or {}) do
            if type(name) == "string" and name ~= "" then
                local s = newStream(name, streamSeed(name))
                if not s.setState(st) then s = newStream(name, streamSeed(name)) end
                streams[name] = s
            end
        end
        return true
    end

    function R.info()
        local list = {}
        for name, s in pairs(streams) do list[#list + 1] = { name = name, draws = s.draws() } end
        table.sort(list, function(a, b) return a.name < b.name end)
        return { seed = rootSeed, seeded = rootSeed ~= nil, input = rootInput, streams = list }
    end

    return R
end

return M
