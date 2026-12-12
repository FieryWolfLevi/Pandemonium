local settings = require("core.settings")
local test, eq = T.test, T.eq

local function def(t) local d, err = settings.validateDef(t); assert(d, err); return d end

test("bool", function()
    local d = def({ key = "a", type = "bool", default = true })
    local ok, v = settings.coerce(d, false); T.truthy(ok); eq(v, false)
    ok = settings.coerce(d, "yes"); T.falsy(ok)
end)

test("number clamps and snaps to step", function()
    local d = def({ key = "s", type = "number", default = 1, min = 0.1, max = 5, step = 0.1 })
    local _, v = settings.coerce(d, 99); eq(v, 5)
    _, v = settings.coerce(d, -4); eq(v, 0.1)
    _, v = settings.coerce(d, 1.234); eq(v, 1.2)
    local ok = settings.coerce(d, "3"); T.falsy(ok)
    ok = settings.coerce(d, 0 / 0); T.falsy(ok)
end)

test("number integer step with offset min", function()
    local d = def({ key = "n", type = "number", default = 3, min = 1, max = 10, step = 3 })
    local _, v = settings.coerce(d, 6); eq(v, 7)  -- 1,4,7,10
    _, v = settings.coerce(d, 100); eq(v, 10)
end)

test("choice", function()
    local d = def({ key = "m", type = "choice", default = "b", choices = { "a", "b" } })
    local ok = settings.coerce(d, "c"); T.falsy(ok)
    ok = settings.coerce(d, "a"); T.truthy(ok)
    local bad, err = settings.validateDef({ key = "m", type = "choice", default = "z", choices = { "a" } })
    eq(bad, nil); T.contains(err, "default")
    bad, err = settings.validateDef({ key = "m", type = "choice", choices = {} })
    eq(bad, nil); T.contains(err, "choices")
end)

test("key validated against Key table", function()
    local d = def({ key = "k", type = "key", default = "F6" })
    T.truthy(settings.coerce(d, "F7"))
    T.falsy(settings.coerce(d, "NotAKey"))
    T.falsy(settings.coerce(d, 5))
    local bad, err = settings.validateDef({ key = "k", type = "key", default = "Nope" })
    eq(bad, nil); T.contains(err, "Nope")
end)

test("string", function()
    local d = def({ key = "s", type = "string", default = "hi", maxLength = 5 })
    T.truthy(settings.coerce(d, "12345"))
    T.falsy(settings.coerce(d, "123456"))
    T.falsy(settings.coerce(d, 5))
end)

test("definition errors", function()
    local _, e = settings.validateDef({ key = "bad key", type = "bool" }); T.contains(e, "key")
    _, e = settings.validateDef({ key = "a", type = "slider" }); T.contains(e, "type")
    _, e = settings.validateDef({ key = "a", type = "number", min = 5, max = 1 }); T.contains(e, "min")
    _, e = settings.validateDef({ key = "a", type = "number", step = 0 }); T.contains(e, "step")
end)

test("resolve falls back to defaults on bad stored values", function()
    local defs = { def({ key = "a", type = "bool", default = true }),
                   def({ key = "b", type = "number", default = 2, min = 0, max = 3 }) }
    local values, problems = settings.resolve(defs, { a = "nope", b = 50 })
    eq(values.a, true); eq(values.b, 3); eq(#problems, 1)
end)
