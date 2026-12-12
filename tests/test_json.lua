local json = require("core.json")
local test, eq = T.test, T.eq

test("encode scalars", function()
    eq(json.encode("a\"b\n", false), '"a\\"b\\n"')
    eq(json.encode(12, false), "12")
    eq(json.encode(0.5, false), "0.5")
    eq(json.encode(true, false), "true")
    eq(json.encode(nil, false), "null")
end)

test("encode sorts keys and pretty prints", function()
    local s = json.encode({ b = 1, a = { 1, 2 } })
    eq(s, '{\n  "a": [\n    1,\n    2\n  ],\n  "b": 1\n}')
end)

test("empty table is object, marked array is array", function()
    eq(json.encode({}, false), "{}")
    eq(json.encode(json.array(), false), "[]")
end)

test("round trip nested", function()
    local v = { name = "x", list = { 1, 2.5, "t", { k = false } }, n = -3e5, s = "tab\tquote\"back\\slash" }
    local out = assert(json.decode(json.encode(v)))
    eq(out.name, "x"); eq(out.list[2], 2.5); eq(out.list[4].k, false)
    eq(out.n, -3e5); eq(out.s, v.s)
end)

test("unicode escapes and surrogate pairs", function()
    eq(json.decode('"\\u00e9"'), "\xc3\xa9")
    eq(json.decode('"\\ud83d\\ude00"'), "\xf0\x9f\x98\x80")
    eq(json.decode('"\\ud83d"'), "\xef\xbf\xbd")
    -- raw UTF-8 survives a round trip
    eq(json.decode(json.encode("日本語")), "日本語")
end)

test("control chars are escaped", function()
    eq(json.encode("\1", false), '"\\u0001"')
    eq(json.decode('"\\u0001"'), "\1")
end)

test("nulls: dropped in objects, sentinel in arrays", function()
    local v = json.decode('{"a":null,"b":[null,1]}')
    eq(v.a, nil); eq(v.b[1], json.null); eq(v.b[2], 1)
end)

test("errors carry position", function()
    local v, err = json.decode('{\n "a": 1,\n "b": }')
    eq(v, nil)
    T.contains(err, "line 3")
    local _, e2 = json.decode("[1, 2")
    T.truthy(e2)
    local _, e3 = json.decode('{"a":1} x')
    T.contains(e3, "trailing")
    local _, e4 = json.decode('"abc')
    T.contains(e4, "unterminated")
end)

test("BOM and whitespace tolerated", function()
    eq(json.decode("\239\187\191  { \"a\" : 1 } \n").a, 1)
end)

test("cannot encode NaN or cycles", function()
    local s, err = json.encode(0 / 0)
    eq(s, nil); T.truthy(err)
    local t = {}; t.self = t
    local s2, err2 = json.encode(t)
    eq(s2, nil); T.contains(err2, "circular")
end)
