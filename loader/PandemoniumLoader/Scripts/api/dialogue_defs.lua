-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.dialogue_defs: pure helpers for Mod.dialogue (validation, language fallback, weighted pools,
-- subtitle timing). No engine globals are touched here, so the module is unit-testable on its own.
local D = {}

-- "ja-JP" / "ja_JP" / "zh-Hans-CN" -> most specific candidates first, then the base language, then en.
function D.candidates(code)
    local out, seen = {}, {}
    local function add(c)
        if c and c ~= "" and not seen[c] then seen[c] = true; out[#out + 1] = c end
    end
    if type(code) == "string" then
        local norm = code:gsub("_", "-"):lower()
        add(norm)
        add(norm:match("^(%a+)"))
    end
    add("en")
    return out
end

-- Text table member for the requested language, falling back to en and then to any available language.
function D.pickText(map, code)
    if type(map) ~= "table" then return nil end
    for _, c in ipairs(D.candidates(code)) do
        local v = map[c]
        if type(v) == "string" and v ~= "" then return v end
    end
    local keys = {}
    for k, v in pairs(map) do
        if type(k) == "string" and type(v) == "string" and v ~= "" then keys[#keys + 1] = k end
    end
    table.sort(keys)
    return keys[1] and map[keys[1]] or nil
end

-- Normalizes a language -> text table (keys lower case, `_` -> `-`; a plain string means {en=...}).
function D.normalizeLangs(map)
    if type(map) == "string" then map = { en = map } end
    if type(map) ~= "table" then return nil, "text must be a table of language strings (or a string for en)" end
    local out, n = {}, 0
    for k, v in pairs(map) do
        if type(k) ~= "string" or k == "" then return nil, "language code must be a non-empty string" end
        if type(v) ~= "string" then return nil, "text for '" .. k .. "' must be a string" end
        local code = k:gsub("_", "-"):lower()
        if out[code] ~= nil then return nil, "duplicate language '" .. code .. "'" end
        out[code] = v
        n = n + 1
    end
    if n == 0 then return nil, "text is empty" end
    return out
end

-- Text keys are used in asset paths and table lookups: keep them simple and path-safe.
function D.validateKey(key)
    if type(key) ~= "string" or key == "" then return nil, "key must be a non-empty string" end
    if #key > 200 then return nil, "key is too long (maximum 200 characters)" end
    if key:find("%s") then return nil, "key must not contain spaces" end
    if not key:match("^[%w_%-%.]+$") then return nil, "key may only contain letters, digits, '_', '-' and '.'" end
    return key
end

-- True for strings that look like a game text key ("BATTLE_BOTTLE_PHASE000_450").
function D.looksLikeKey(s)
    return type(s) == "string" and s:match("^[A-Z][A-Z0-9_%-%.]*$") ~= nil
end

-- Rough speaking/subtitle time for a line when the voice asset has no readable duration.
function D.estimateSeconds(text)
    local n = type(text) == "string" and #text or 0
    local s = 2.2 + n * 0.045
    if s < 2.5 then s = 2.5 elseif s > 12 then s = 12 end
    return s
end

function D.clampSeconds(seconds)
    local s = tonumber(seconds)
    if not s then return 4 end
    if s < 0.5 then return 0.5 elseif s > 60 then return 60 end
    return s
end

-- Validates and normalizes a weighted pool. A bare string entry means `{ key = "..." }`.
function D.normalizePool(entries)
    if type(entries) ~= "table" then return nil, "pool expects an array of entries" end
    local out = {}
    for i, v in ipairs(entries) do
        local e
        if type(v) == "string" then
            e = { key = v }
        elseif type(v) == "table" then
            e = { key = v.key, weight = v.weight, when = v.when }
        else
            return nil, "entry #" .. i .. " must be a key string or a table"
        end
        local key, err = D.validateKey(e.key)
        if not key then return nil, "entry #" .. i .. ": " .. tostring(err) end
        if e.weight == nil then e.weight = 1 end
        if type(e.weight) ~= "number" or e.weight < 0 then
            return nil, "entry #" .. i .. ": weight must be a number >= 0"
        end
        if e.when ~= nil and type(e.when) ~= "function" then
            return nil, "entry #" .. i .. ": when must be a function"
        end
        e.key = key
        out[#out + 1] = e
    end
    if #out == 0 then return nil, "pool is empty" end
    return out
end

-- Weighted pick honouring `when(ctx)`. `rng` may be a function returning 0..1 or an object with :next().
-- Returns the key (and the chosen entry), or nil when no entry is eligible.
function D.pickWeighted(entries, ctx, rng)
    local total = 0
    local eligible = {}
    for _, e in ipairs(entries or {}) do
        local weight = e.weight == nil and 1 or tonumber(e.weight) or 0
        local ok, allow = true, true
        if type(e.when) == "function" then ok, allow = pcall(e.when, ctx) end
        if ok and allow and weight > 0 then
            eligible[#eligible + 1] = e
            total = total + weight
        end
    end
    if total <= 0 then return nil end

    local r
    if type(rng) == "function" then
        local ok, v = pcall(rng)
        r = ok and v or 0.5
    elseif type(rng) == "table" and type(rng.next) == "function" then
        local ok, v = pcall(function() return rng:next() end)
        r = ok and v or 0.5
    else
        r = math.random()
    end
    if type(r) ~= "number" then r = 0.5 end
    if r < 0 then r = 0 elseif r >= 1 then r = 1 - 1e-9 end

    local x = r * total
    for _, e in ipairs(eligible) do
        local weight = e.weight == nil and 1 or tonumber(e.weight) or 0
        x = x - weight
        if x < 0 then return e.key, e end
    end
    local last = eligible[#eligible]
    return last.key, last
end

return D
