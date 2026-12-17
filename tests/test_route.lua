local dataMod = require("api.moddata")
local routeMod = require("api.route")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local function logged(sub)
    for _, l in ipairs(T.logs) do if l:find(sub, 1, true) then return true end end
    return false
end

local function make(dir, now)
    local m = { id = "RT", dir = dir, enabled = true }
    local Mod = { data = dataMod.new({ fs = fs, path = dir .. "data.json", id = "RT" }) }
    return routeMod.forMod(m, {}, Mod, { now = now or function() return 1000 end }), Mod
end

test("route: new validates arguments, defaults to run and is idempotent", function()
    local r = make(T.tmpdir())
    local rt = r.new("quest", { "one", "two", "three" })
    eq(rt.id, "quest"); eq(rt.persist, "run")
    eq(rt.current(), "one"); eq(rt.is("one"), true); eq(rt.is("two"), false)
    eq(rt.next(), "two"); eq(rt.isComplete(), false)

    eq(r.new("quest", { "other" }), rt) -- same id -> same handle

    local p = r.new(7, { 1, 2 })
    eq(p.steps[1], "1"); eq(p.steps[2], "2")

    T.truthy(pcall(r.new, "", { "a" }) == false)
    T.truthy(pcall(r.new, "x", {}) == false)
    T.truthy(pcall(r.new, "x", { "a", "a" }) == false)
    T.truthy(pcall(r.new, "x", { "a", "" }) == false)
    T.truthy(pcall(r.new, "x", "a") == false)
    T.truthy(pcall(r.new, "x", { "a" }, { persist = "bad" }) == false)
    T.truthy(pcall(r.new, "x", { "a" }, 5) == false)
    eq(r.get("quest"), rt)
    eq(r.get("nope"), nil)

    local colon = r.new("colon", { "a", "b" })
    eq(colon:is("a"), true)
end)

test("route: advance guard/target forms, completion and reset", function()
    local r = make(T.tmpdir())
    local rt = r.new("q", { "one", "two", "three" })
    local done = 0
    local off = rt.onComplete(function() done = done + 1 end)

    local ok1, cur1 = rt.advance("one") -- guard form
    eq(ok1, true); eq(cur1, "two")
    eq(rt.current(), "two")
    local ok2, cur2 = rt.advance("three") -- target form
    eq(ok2, true); eq(cur2, "three")
    eq(rt.current(), "three")
    local ok3, err = rt.advance("one")
    eq(ok3, false); T.contains(err, "expected current step")
    eq(rt.current(), "three")
    local ok4, cur4 = rt.advance()
    eq(ok4, true); eq(cur4, nil)
    eq(rt.isComplete(), true); eq(rt.current(), nil); eq(rt.next(), nil)
    eq(done, 1)
    local again, aerr = rt.advance()
    eq(again, false); T.contains(aerr, "complete")
    eq(done, 1)

    eq(rt.reset(), true)
    eq(rt.current(), "one"); eq(rt.isComplete(), false)
    rt.advance("two"); rt.advance("three"); rt.advance()
    eq(done, 2)
    off(); rt.reset(); rt.advance(); rt.advance(); rt.advance()
    eq(done, 2)

    -- onComplete after completion runs immediately
    local immediate = 0
    rt.onComplete(function() immediate = immediate + 1 end)
    eq(immediate, 1)
end)

test("route: two-step route completes on the final advance and fires onComplete synchronously", function()
    local r = make(T.tmpdir())
    local rt = r.new("two", { "one", "two" })
    local fired = 0
    local unsub = rt:onComplete(function() fired = fired + 1 end)

    local ok, cur = rt:advance()          -- one -> two
    eq(ok, true, tostring(cur)); eq(cur, "two")
    eq(rt:isComplete(), false); eq(fired, 0)

    local done, final = rt:advance()      -- final step -> complete
    eq(done, true); eq(final, nil)
    eq(rt:isComplete(), true); eq(rt.current(), nil)
    eq(fired, 1)                          -- synchronous, before advance returns to the caller
    eq(unsub(), true)
    rt:reset(); rt:advance(); rt:advance()
    eq(fired, 1)
end)

test("route: onComplete errors are isolated", function()
    local r = make(T.tmpdir())
    local rt = r.new("e", { "a", "b" })
    local after = 0
    rt.onComplete(function() error("boom") end)
    rt.onComplete(function() after = after + 1 end)
    rt.advance(); rt.advance()
    eq(after, 1)
    T.truthy(logged("onComplete failed"))
end)

test("route: save persistence survives a new facade and heals bad steps", function()
    local dir = T.tmpdir()
    local r, Mod = make(dir)
    local rt = r.new("s", { "a", "b", "c" }, { persist = "save" })
    eq(rt.persist, "save")
    rt.advance()
    eq(rt.current(), "b")

    local r2, Mod2 = make(dir)
    local rt2 = r2.new("s", { "a", "b", "c" }, { persist = "save" })
    eq(rt2.current(), "b")
    rt2.advance(); rt2.advance()
    eq(rt2.isComplete(), true)

    local r3 = make(dir)
    local rt3 = r3.new("s", { "a", "b", "c" }, "save")
    eq(rt3.isComplete(), true); eq(rt3.current(), nil)

    Mod2.data.set(routeMod.DATA_PREFIX .. "s2", { current = "gone", complete = false })
    local rt4 = r2.new("s2", { "a", "b" }, { persist = "save" })
    eq(rt4.current(), "a")
    T.truthy(logged("no longer in the route"))
end)

test("route: run persistence is per facade and clearRun resets handles", function()
    local dir = T.tmpdir()
    local r = make(dir)
    local rt = r.new("run", { "a", "b" })
    rt.advance()
    eq(rt.current(), "b")

    local r2 = make(dir)
    eq(r2.new("run", { "a", "b" }).current(), "a")

    eq(r.clearRun(), 1)
    eq(rt.current(), "a")

    local saved = r.new("saved", { "x", "y" }, { persist = "save" })
    saved.advance()
    r.clearRun()
    eq(saved.current(), "y") -- save routes are untouched
end)

test("route: progress and next on a completed route", function()
    local r = make(T.tmpdir())
    local rt = r.new("p", { "a", "b", "c" })
    local p = rt.progress()
    eq(p.index, 1); eq(p.total, 3); eq(p.current, "a"); eq(p.complete, false)
    rt.advance(); rt.advance()
    p = rt.progress()
    eq(p.index, 3); eq(p.current, "c"); eq(p.complete, false)
    rt.advance()
    p = rt.progress()
    eq(p.index, nil); eq(p.current, nil); eq(p.complete, true)
end)
