-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.util: small pure helpers exposed as Mod.util.
local json = require("core.json")

local U = { json = { encode = json.encode, decode = json.decode, array = json.array } }

function U.deepCopy(v, seen)
    if type(v) ~= "table" then return v end
    seen = seen or {}
    if seen[v] then return seen[v] end
    local out = {}
    seen[v] = out
    for k, x in pairs(v) do out[U.deepCopy(k, seen)] = U.deepCopy(x, seen) end
    return setmetatable(out, getmetatable(v))
end

-- Returns a new table: `base` with `over` merged in recursively (plain tables merge, everything else is replaced).
function U.merge(base, over)
    local out = U.deepCopy(base or {})
    for k, v in pairs(over or {}) do
        if type(v) == "table" and type(out[k]) == "table" and getmetatable(v) == nil then
            out[k] = U.merge(out[k], v)
        else
            out[k] = U.deepCopy(v)
        end
    end
    return out
end

function U.clamp(x, lo, hi)
    if lo > hi then lo, hi = hi, lo end
    return x < lo and lo or (x > hi and hi or x)
end
function U.lerp(a, b, t) return a + (b - a) * t end
function U.round(x, decimals)
    local m = 10 ^ (decimals or 0)
    local v = x * m
    v = v >= 0 and math.floor(v + 0.5) or -math.floor(-v + 0.5)
    return v / m
end

function U.trim(s) return (tostring(s):match("^%s*(.-)%s*$")) end
function U.startsWith(s, p) return s:sub(1, #p) == p end
function U.endsWith(s, p) return p == "" or s:sub(-#p) == p end
-- split("a,b,,c", ",") -> {"a","b","","c"}; plain separator (no patterns)
function U.split(s, sep)
    s = tostring(s)
    if sep == nil or sep == "" then return { s } end
    local out, pos = {}, 1
    while true do
        local i, j = s:find(sep, pos, true)
        if not i then out[#out + 1] = s:sub(pos); break end
        out[#out + 1] = s:sub(pos, i - 1)
        pos = j + 1
    end
    return out
end

function U.keys(t) local o = {}; for k in pairs(t) do o[#o + 1] = k end; return o end
function U.values(t) local o = {}; for _, v in pairs(t) do o[#o + 1] = v end; return o end
function U.contains(t, value)
    for _, v in pairs(t) do if v == value then return true end end
    return false
end

-- string.format that never throws: falls back to space-joined tostring of the arguments.
function U.format(fmt, ...)
    if select("#", ...) == 0 then return tostring(fmt) end
    local ok, res = pcall(string.format, tostring(fmt), ...)
    if ok then return res end
    local parts = { tostring(fmt) }
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    return table.concat(parts, " ")
end

-- Seeded generator (own LCG, identical on every platform). r:next() -> [0,1), r:int(a,b), r:pick(list).
function U.random(seed)
    local state = math.tointeger(seed) or math.floor(tonumber(seed) or 1)
    state = state % 2147483648
    if state == 0 then state = 1 end
    local r = {}
    local function step()
        state = (state * 1103515245 + 12345) % 2147483648
        return state
    end
    function r:next() return step() / 2147483648 end
    function r:int(a, b)
        if b == nil then a, b = 1, a end
        if b < a then a, b = b, a end
        return a + math.floor(self:next() * (b - a + 1))
    end
    function r:pick(list)
        if #list == 0 then return nil end
        return list[self:int(1, #list)]
    end
    return r
end

return U
