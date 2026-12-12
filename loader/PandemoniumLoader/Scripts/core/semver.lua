-- core.semver: minimal semantic-version parsing, comparison and range matching (pure).
-- Ranges: "^1.2", "~1.2.3", ">=1.1", ">1", "<=2.0", "<2", "1.0.0" (exact), "1.x" / "1.2.x", "*",
-- and several comparators separated by spaces, all of which must hold (">=1.1 <2").
local semver = {}

-- Parses "1", "1.2", "1.2.3" (missing parts are 0). Returns {major, minor, patch, parts=n} or nil.
-- Pre-release / build suffixes ("-beta", "+x") are accepted and ignored.
function semver.parse(s)
    if type(s) ~= "string" then return nil end
    s = s:match("^%s*v?(.-)%s*$"):gsub("[%-+].*$", "")
    local a, b, c = s:match("^(%d+)%.?(%d*)%.?(%d*)$")
    if not a then return nil end
    if s:find("%.%.") or s:find("%.$") then return nil end
    local parts = 1
    if b ~= "" then parts = 2 end
    if c ~= "" then parts = 3 end
    return { tonumber(a), tonumber(b ~= "" and b or 0), tonumber(c ~= "" and c or 0), parts = parts }
end

function semver.compare(a, b)
    for i = 1, 3 do
        if a[i] ~= b[i] then return a[i] < b[i] and -1 or 1 end
    end
    return 0
end

function semver.format(v) return string.format("%d.%d.%d", v[1], v[2], v[3]) end

-- Short form used in messages: "1.1.0" -> "1.1", "2.0.0" -> "2.0", "1.0.3" stays.
function semver.short(s)
    local v = semver.parse(s)
    if not v then return tostring(s) end
    if v[3] == 0 then return v[1] .. "." .. v[2] end
    return semver.format(v)
end

local function cmp(op, v) return { op = op, v = v } end

-- Turns one token into a list of comparators. Returns list or nil, err.
local function parseToken(tok)
    if tok == "*" or tok == "x" or tok == "" then return { cmp(">=", { 0, 0, 0 }) } end
    local op, rest = tok:match("^(>=)(.+)$")
    if not op then op, rest = tok:match("^(<=)(.+)$") end
    if not op then op, rest = tok:match("^([<>^~=])(.+)$") end
    rest = rest or tok
    op = op or "="
    local stripped = rest:gsub("%.[xX*]", ""):gsub("%.[xX*]", "")
    local wild = stripped ~= rest
    local v = semver.parse(stripped)
    if not v then return nil, "invalid version '" .. tok .. "'" end
    if wild and op ~= "=" then return nil, "wildcards are only allowed in exact ranges ('" .. tok .. "')" end
    local maj, min, pat = v[1], v[2], v[3]
    if op == "^" then
        local hi
        if maj > 0 or v.parts == 1 then hi = { maj + 1, 0, 0 }
        elseif min > 0 or v.parts == 2 then hi = { 0, min + 1, 0 }
        else hi = { 0, 0, pat + 1 } end
        return { cmp(">=", v), cmp("<", hi) }
    elseif op == "~" then
        local hi = v.parts == 1 and { maj + 1, 0, 0 } or { maj, min + 1, 0 }
        return { cmp(">=", v), cmp("<", hi) }
    elseif op == "=" then
        if wild or v.parts < 3 then
            local hi = v.parts == 1 and { maj + 1, 0, 0 } or { maj, min + 1, 0 }
            return { cmp(">=", v), cmp("<", hi) }
        end
        return { cmp("=", v) }
    elseif op == ">" and v.parts < 3 then
        -- ">1" means "at or above 2.0.0"; ">1.2" means "at or above 1.3.0"
        local lo = v.parts == 1 and { maj + 1, 0, 0 } or { maj, min + 1, 0 }
        return { cmp(">=", lo) }
    elseif op == "<=" and v.parts < 3 then
        local hi = v.parts == 1 and { maj + 1, 0, 0 } or { maj, min + 1, 0 }
        return { cmp("<", hi) }
    end
    return { cmp(op, v) }
end

-- Parses a range string. Returns a range object (opaque, with .text) or nil, err.
function semver.parseRange(text)
    if type(text) ~= "string" or text:match("^%s*$") then return nil, "empty range" end
    local list = {}
    for tok in text:gmatch("%S+") do
        local cs, err = parseToken(tok)
        if not cs then return nil, err end
        for _, c in ipairs(cs) do list[#list + 1] = c end
    end
    return { text = text:match("^%s*(.-)%s*$"), comparators = list }
end

local ops = {
    ["="] = function(c) return c == 0 end, [">="] = function(c) return c >= 0 end,
    [">"] = function(c) return c > 0 end, ["<="] = function(c) return c <= 0 end,
    ["<"] = function(c) return c < 0 end,
}

-- version: string or parsed table; range: string or parsed range. Returns true/false (false on bad input).
function semver.satisfies(version, range)
    if type(version) == "string" then version = semver.parse(version) end
    if type(range) == "string" then range = semver.parseRange(range) end
    if not version or not range then return false end
    for _, c in ipairs(range.comparators) do
        if not ops[c.op](semver.compare(version, c.v)) then return false end
    end
    return true
end

return semver
