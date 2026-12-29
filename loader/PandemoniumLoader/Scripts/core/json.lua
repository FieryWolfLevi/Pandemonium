-- core.json: minimal JSON encoder/decoder (original implementation).
--  * encode(value [, pretty=true]) -> string. Keys are sorted for stable output.
--    Empty tables encode as {} unless marked with json.array().
--  * decode(str) -> value | nil, errmsg. Nulls inside objects are dropped (key absent),
--    nulls inside arrays become json.null. A top-level null returns json.null.
local json = {}

json.null = setmetatable({}, { __tostring = function() return "null" end })
local ARRAY = {}

-- Marks (and returns) a table so that it always encodes as a JSON array.
function json.array(t)
    t = t or {}
    return setmetatable(t, { __jsonarray = ARRAY })
end

local function isMarkedArray(t)
    local mt = getmetatable(t)
    return mt ~= nil and mt.__jsonarray == ARRAY
end

local escapes = {
    ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
    ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function encodeString(s)
    return '"' .. s:gsub('[%c"\\]', function(c)
        return escapes[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
end

local function encodeNumber(n)
    if n ~= n or n == math.huge or n == -math.huge then
        error("cannot encode NaN or infinity as JSON", 0)
    end
    if math.type(n) == "integer" then return string.format("%d", n) end
    if n == math.floor(n) and math.abs(n) < 2 ^ 53 then return string.format("%d", n) end
    local s = string.format("%.14g", n)
    if tonumber(s) ~= n then s = string.format("%.17g", n) end
    return s
end

local function arrayLength(t)
    if isMarkedArray(t) then return #t end
    local n, count = #t, 0
    for _ in pairs(t) do count = count + 1 end
    if n > 0 and n == count then return n end
    return nil
end

local function encodeValue(v, pretty, indent, depth, seen, charge)
    if charge and not charge(1) then error("work budget exhausted", 0) end
    local tv = type(v)
    if v == json.null or v == nil then return "null" end
    if tv == "boolean" then return v and "true" or "false" end
    if tv == "number" then return encodeNumber(v) end
    if tv == "string" then
        if charge and not charge(#v) then error("work budget exhausted", 0) end
        return encodeString(v)
    end
    if tv ~= "table" then error("cannot encode value of type " .. tv, 0) end
    if depth > 100 then error("nesting too deep", 0) end
    if seen[v] then error("circular reference", 0) end
    seen[v] = true
    local nl = pretty and "\n" or ""
    local pad = pretty and string.rep("  ", depth + 1) or ""
    local padEnd = pretty and string.rep("  ", depth) or ""
    local out
    local n = arrayLength(v)
    if n then
        if n == 0 then
            out = "[]"
        else
            local parts = {}
            for i = 1, n do
                parts[i] = pad .. encodeValue(v[i], pretty, indent, depth + 1, seen, charge)
            end
            out = "[" .. nl .. table.concat(parts, "," .. nl) .. nl .. padEnd .. "]"
        end
    else
        local keys = {}
        for k in pairs(v) do
            if type(k) ~= "string" then error("object keys must be strings", 0) end
        end
        for k, val in pairs(v) do
            if val ~= nil then keys[#keys + 1] = k end
        end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        if #keys == 0 then
            out = "{}"
        else
            local parts = {}
            local sep = pretty and ": " or ":"
            for i, k in ipairs(keys) do
                if charge and not charge(#tostring(k)) then error("work budget exhausted", 0) end
                parts[i] = pad .. encodeString(tostring(k)) .. sep .. encodeValue(v[k], pretty, indent, depth + 1, seen, charge)
            end
            out = "{" .. nl .. table.concat(parts, "," .. nl) .. nl .. padEnd .. "}"
        end
    end
    seen[v] = nil
    return out
end

function json.encode(value, pretty, charge)
    if pretty == nil then pretty = true end
    local ok, res = pcall(encodeValue, value, pretty, "  ", 0, {}, charge)
    if not ok then return nil, res end
    return res
end

---------------------------------------------------------------- decoding

local function lineCol(s, pos)
    local line, last = 1, 0
    for i = 1, pos - 1 do
        if s:byte(i) == 10 then line = line + 1; last = i end
    end
    return line, pos - last
end

local function fail(s, pos, msg)
    local line, col = lineCol(s, pos)
    error({ jsonerr = string.format("%s at line %d, column %d", msg, line, col) }, 0)
end

local function skipWs(s, i)
    return s:find("[^ \t\r\n]", i) or (#s + 1)
end

local parseValue

local function parseString(s, i)
    -- s:sub(i,i) == '"'
    local buf, pos = {}, i + 1
    while true do
        local j = s:find('["\\]', pos)
        if not j then fail(s, i, "unterminated string") end
        buf[#buf + 1] = s:sub(pos, j - 1)
        if s:sub(j, j) == '"' then
            return table.concat(buf), j + 1
        end
        local c = s:sub(j + 1, j + 1)
        if c == "u" then
            local hex = s:match("^%x%x%x%x", j + 2)
            if not hex then fail(s, j, "invalid \\u escape") end
            local cp = tonumber(hex, 16)
            pos = j + 6
            if cp >= 0xD800 and cp <= 0xDBFF then
                local lo = s:match("^\\u(%x%x%x%x)", pos)
                local lcp = lo and tonumber(lo, 16)
                if lcp and lcp >= 0xDC00 and lcp <= 0xDFFF then
                    cp = 0x10000 + (cp - 0xD800) * 0x400 + (lcp - 0xDC00)
                    pos = pos + 6
                else
                    cp = 0xFFFD
                end
            elseif cp >= 0xDC00 and cp <= 0xDFFF then
                cp = 0xFFFD
            end
            buf[#buf + 1] = utf8.char(cp)
        else
            local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
            local r = map[c]
            if not r then fail(s, j, "invalid escape '\\" .. c .. "'") end
            buf[#buf + 1] = r
            pos = j + 2
        end
    end
end

local function parseNumber(s, i)
    local m = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", i)
    if not m or m == "" or m == "-" then fail(s, i, "invalid number") end
    local n = tonumber(m)
    if not n then fail(s, i, "invalid number '" .. m .. "'") end
    return n, i + #m
end

parseValue = function(s, i, depth)
    if depth > 200 then fail(s, i, "nesting too deep") end
    i = skipWs(s, i)
    local c = s:sub(i, i)
    if c == "{" then
        local obj = {}
        i = skipWs(s, i + 1)
        if s:sub(i, i) == "}" then return obj, i + 1 end
        while true do
            i = skipWs(s, i)
            if s:sub(i, i) ~= '"' then fail(s, i, "expected string key") end
            local key
            key, i = parseString(s, i)
            i = skipWs(s, i)
            if s:sub(i, i) ~= ":" then fail(s, i, "expected ':'") end
            local val
            val, i = parseValue(s, i + 1, depth + 1)
            if val ~= json.null then obj[key] = val end
            i = skipWs(s, i)
            local d = s:sub(i, i)
            if d == "," then i = i + 1
            elseif d == "}" then return obj, i + 1
            else fail(s, i, "expected ',' or '}'") end
        end
    elseif c == "[" then
        local arr, n = json.array(), 0
        i = skipWs(s, i + 1)
        if s:sub(i, i) == "]" then return arr, i + 1 end
        while true do
            local val
            val, i = parseValue(s, i, depth + 1)
            n = n + 1
            arr[n] = val
            i = skipWs(s, i)
            local d = s:sub(i, i)
            if d == "," then i = i + 1
            elseif d == "]" then return arr, i + 1
            else fail(s, i, "expected ',' or ']'") end
        end
    elseif c == '"' then
        return parseString(s, i)
    elseif c == "t" and s:sub(i, i + 3) == "true" then return true, i + 4
    elseif c == "f" and s:sub(i, i + 4) == "false" then return false, i + 5
    elseif c == "n" and s:sub(i, i + 3) == "null" then return json.null, i + 4
    elseif c == "" then fail(s, i, "unexpected end of input")
    else
        if c:match("[%-%d]") then return parseNumber(s, i) end
        fail(s, i, "unexpected character '" .. c .. "'")
    end
end

function json.decode(str)
    if type(str) ~= "string" then return nil, "expected a string" end
    if str:sub(1, 3) == "\239\187\191" then str = str:sub(4) end -- UTF-8 BOM
    local ok, val, pos = pcall(parseValue, str, 1, 0)
    if not ok then
        if type(val) == "table" and val.jsonerr then return nil, val.jsonerr end
        return nil, tostring(val)
    end
    pos = skipWs(str, pos)
    if pos <= #str then
        local _, e = pcall(fail, str, pos, "unexpected trailing data")
        return nil, type(e) == "table" and e.jsonerr or "unexpected trailing data"
    end
    return val
end

return json
