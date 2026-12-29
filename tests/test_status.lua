local statusMod = require("api.status")
local gameEvents = require("api.game_events")
local ownership = require("core.ownership")
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

local function makeMod()
    local bus = gameEvents.new()
    local rec = { id = "StatusTest", enabled = true, cleanups = {} }
    local clock = 100
    local Mod = {
        id = rec.id,
        game = {
            on = function(ev, fn) return bus.on(ev, fn, rec.id) end,
        },
    }
    local st = statusMod.forMod(rec, { now = function() return clock end }, Mod)
    return rec, st, bus, function(dt) clock = clock + dt end
end

test("status: apply stacking policies and maxStacks", function()
    local _, st = makeMod()
    local applied, stacked = 0, 0
    local h1 = st.apply{
        id = "burn", stacks = 2, maxStacks = 5,
        onApply = function() applied = applied + 1 end,
        onStack = function(_, delta, prev) stacked = stacked + delta; eq(prev, 2) end,
    }
    eq(applied, 1); eq(h1:getStacks(), 2); truthy(st.has("burn")); eq(st.stacks("burn"), 2)

    local h2 = st.apply{ id = "burn", stacks = 4 } -- 2 + 4 clamped to 5
    eq(h2, h1); eq(h1:getStacks(), 5); eq(stacked, 3)

    -- refresh keeps max(current, new)
    local r1 = st.apply{ id = "shield", stacks = 3, stacking = "refresh", turns = 2 }
    local r2 = st.apply{ id = "shield", stacks = 1, stacking = "refresh", turns = 4 }
    eq(r1, r2); eq(r1:getStacks(), 3); eq(r1.remainingTurns, 4)

    -- replace overwrites stacks and data
    local p1 = st.apply{ id = "stance", stacks = 2, data = { v = 1 }, stacking = "replace" }
    local p2 = st.apply{ id = "stance", stacks = 1, data = { v = 2 }, stacking = "replace" }
    eq(p1, p2); eq(p1:getStacks(), 1); eq(p1.data.v, 2)

    -- ignore keeps existing untouched
    local ig1 = st.apply{ id = "ward", stacks = 2, stacking = "ignore" }
    local ig2 = st.apply{ id = "ward", stacks = 9, stacking = "ignore" }
    eq(ig1, ig2); eq(ig1:getStacks(), 2)

    -- independent creates separate instances
    local i1 = st.apply{ id = "echo", stacks = 1, stacking = "independent" }
    local i2 = st.apply{ id = "echo", stacks = 2, stacking = "independent" }
    T.truthy(i1 ~= i2)
    eq(#st.list(), 6)
end)

test("status: target normalization and turn/battle/time/teardown expiry", function()
    local rec, st, bus, advance = makeMod()
    local expiredReasons = {}

    local tStatus = st.apply{
        id = "stun", target = "bartender", turns = 2,
        onExpire = function(_, reason) expiredReasons[#expiredReasons + 1] = "stun:" .. reason end,
    }
    eq(tStatus.target, "fam")
    truthy(st.has("stun", "fam")); truthy(st.has("stun", "bartender"))

    bus.emit("turnStart")
    eq(tStatus.remainingTurns, 1); truthy(tStatus:isActive())
    bus.emit("turnStart")
    falsy(tStatus:isActive()); falsy(st.has("stun", "fam"))
    eq(expiredReasons[1], "stun:turns")

    local bStatus = st.apply{
        id = "battle_buff", expires = "battle",
        onExpire = function(_, reason) expiredReasons[#expiredReasons + 1] = "battle:" .. reason end,
    }
    local rStatus = st.apply{ id = "run_blessing", expires = "run" }
    bus.emit("battleEnd", "win")
    falsy(bStatus:isActive()); truthy(rStatus:isActive())
    eq(expiredReasons[2], "battle:battleEnd")

    local timeStatus = st.apply{
        id = "haste", seconds = 2.5,
        onExpire = function(_, reason) expiredReasons[#expiredReasons + 1] = "haste:" .. reason end,
    }
    truthy(st.has("haste"))
    advance(3.0)
    falsy(st.has("haste")); falsy(timeStatus:isActive())
    eq(expiredReasons[3], "haste:seconds")

    -- mod ownership teardown removes remaining statuses cleanly
    rec.enabled = false
    truthy(ownership.drain(rec.cleanups))
    falsy(rStatus:isActive()); eq(#st.list(), 0)
end)

test("status: remove invokes onExpire with the provided/default reason", function()
    local _, st = makeMod()
    local reasons = {}
    st.apply{
        id = "mark", turns = 3,
        onExpire = function(_, reason) reasons[#reasons + 1] = "mark:" .. tostring(reason) end,
    }
    truthy(st.remove("mark", nil, "cancelled"))
    eq(reasons[1], "mark:cancelled")
    falsy(st.has("mark"))

    st.apply{
        id = "bless", turns = 1,
        onExpire = function(_, reason) reasons[#reasons + 1] = "bless:" .. tostring(reason) end,
    }
    truthy(st.remove("bless"))
    eq(reasons[2], "bless:removed")
end)

test("status: validation rejects bad inputs", function()
    local _, st = makeMod()
    local ok, err = st.apply("bad"); eq(ok, nil); truthy(err)
    ok, err = st.apply{ id = "" }; eq(ok, nil); truthy(err)
    ok, err = st.apply{ id = "x", stacks = 0 }; eq(ok, nil); truthy(err)
    ok, err = st.apply{ id = "x", stacking = "nope" }; eq(ok, nil); truthy(err)
    ok, err = st.apply{ id = "x", expires = "forever" }; eq(ok, nil); truthy(err)
end)

test("status: get, clear and tickTurn helpers", function()
    local _, st = makeMod()
    local a = st.apply{ id = "a", target = "player", turns = 2 }
    local b = st.apply{ id = "b", target = "fam", turns = 2 }
    eq(st.get("a", "player"), a); eq(st.get("a", "fam"), nil)
    eq(st.get("missing"), nil)
    eq(st.tickTurn(1), 0); eq(a.remainingTurns, 1)
    eq(st.clear("player", "bye"), 1)
    eq(st:has("a"), false); eq(a:isActive(), false)
    eq(st.tickTurn(1), 1); eq(b:isActive(), false)
    eq(st.clear(), 0)
    eq(st.tickTurn(0), 0)
end)
