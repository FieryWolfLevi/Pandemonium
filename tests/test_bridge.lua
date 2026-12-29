-- tests/test_bridge.lua: unit tests for Mod.bridge (opt-in localhost event bridge).
local fs = require("core.fs")
local modenv = require("core.modenv")
local ownership = require("core.ownership")
local bridgeMod = require("api.bridge")
local json = require("core.json")

local function makeMod(id, extraApi, shared)
    local m = {
        id = id,
        name = id,
        version = "1.0.0",
        dir = "/tmp/pndm-bridge-" .. id .. "/",
        enabled = true,
        dependencies = {},
        cleanups = {},
        handlers = { config = {}, title = {} },
    }
    local api = {
        fs = fs,
        shared = shared,
        getSetting = function() return nil end,
        setSetting = function() return true end,
    }
    if extraApi then
        for k, v in pairs(extraApi) do api[k] = v end
    end
    local env, Mod = modenv.create(m, api)
    return m, Mod, env
end

local function disableMod(m)
    m.enabled = false
    return ownership.drain(m.cleanups)
end

T.test("bridge: fails soft when PndmBridge is absent", function()
    local prev = rawget(_G, "PndmBridge")
    _G.PndmBridge = nil
    local _, Mod = makeMod("OfflineBridgeMod")
    local ok, reason = Mod.bridge.available()
    T.eq(ok, false)
    T.contains(reason, "PndmBridge")
    local st = Mod.bridge.status()
    T.eq(st.available, false)
    T.eq(st.enabled, false)
    T.eq(st.listening, false)
    T.eq(st.subscriptions, 0)
    local okE, errE = Mod.bridge.emit("event", { kind = "one" })
    T.eq(okE, false)
    T.truthy(type(errE) == "string")
    local off = Mod.bridge.onMessage("cmd", function() end)
    T.eq(type(off), "function")
    T.eq(off(), true)
    T.eq(off(), false)
    T.eq(Mod.bridge.poll(), 0)
    T.eq(Mod.bridge.maxFrameBytes, 65536)
    T.eq(Mod.bridge.maxTopicBytes, 128)
    T.eq(Mod.bridge.maxNamespaceBytes, 192)

    -- Argument validation errors are explicit for subscriptions.
    local okBad, errBad = pcall(function() Mod.bridge.onMessage("", function() end) end)
    T.eq(okBad, false)
    T.contains(tostring(errBad), "topic must be non-empty")
    okBad, errBad = pcall(function() Mod.bridge.onMessage("ok", "not a function") end)
    T.eq(okBad, false)
    T.contains(tostring(errBad), "callback must be a function")
    okBad, errBad = pcall(function() Mod.bridge.onMessage("bad\ntopic", function() end) end)
    T.eq(okBad, false)
    T.contains(tostring(errBad), "control characters")
    okBad, errBad = pcall(function()
        Mod.bridge.onMessage(string.rep("t", Mod.bridge.maxTopicBytes + 1), function() end)
    end)
    T.eq(okBad, false)
    T.contains(tostring(errBad), "maximum size")
    _G.PndmBridge = prev
end)

T.test("bridge: mock backend can be disabled and reports a reason", function()
    local mock = bridgeMod.createMockBridge({ enabled = false })
    local _, Mod = makeMod("DisabledMockMod", { bridgeBackend = mock })
    local ok, reason = Mod.bridge.available()
    T.eq(ok, false)
    T.contains(reason, "disabled")
    local st = Mod.bridge.status()
    T.eq(st.available, false)
    T.eq(st.enabled, false)
    T.eq(st.listening, false)
    local okE, errE = Mod.bridge.emit("event", { n = 1 })
    T.eq(okE, false)
    T.truthy(type(errE) == "string")
    T.eq(#mock.emittedEvents, 0)

    -- A backend failure reason is preserved, and re-enabling recovers.
    mock.setFailure("cannot bind 127.0.0.1:17321: in use")
    mock.setEnabled(true)
    local ok2, reason2 = Mod.bridge.available()
    T.eq(ok2, false)
    T.contains(reason2, "cannot bind")
    mock.setFailure(nil)
    T.eq(Mod.bridge.available(), true)
    T.eq(Mod.bridge.emit("event", { n = 1 }), true)
    T.eq(#mock.emittedEvents, 1)
end)

T.test("bridge: emit namespaces per mod with structured JSON and validates input", function()
    local mock = bridgeMod.createMockBridge()
    mock.setClients(2)
    local shared = {}
    local recA, ModA = makeMod("ModA", { bridgeBackend = mock }, shared)
    local _, ModB = makeMod("ModB", { bridgeBackend = mock }, shared)
    T.eq(ModA.bridge.available(), true)
    local stA = ModA.bridge.status()
    T.eq(stA.available, true)
    T.eq(stA.listening, true)
    T.eq(stA.address, "127.0.0.1")
    T.eq(stA.port, 17321)
    T.eq(stA.clients, 2)

    local payload = { z = 1, a = { ok = true, text = "line\nβ" }, list = json.array({ 1, 2, 3 }) }
    T.eq(ModA.bridge.emit("state", payload), true)
    T.eq(ModB.bridge.emit("state", { z = 2, who = "B" }), true)
    T.eq(ModA.bridge.emit("state", nil), true)
    T.eq(#mock.emittedEvents, 3)
    T.eq(mock.emittedEvents[1].topic, "ModA:state")
    T.eq(mock.emittedEvents[2].topic, "ModB:state")
    T.eq(mock.emittedEvents[3].topic, "ModA:state")
    T.eq(mock.emittedEvents[3].dataJson, "null")
    local first = json.decode(mock.emittedEvents[1].dataJson)
    T.eq(first.z, 1)
    T.eq(first.a.ok, true)
    T.eq(first.a.text, "line\nβ")
    T.eq(first.list[1], 1)
    T.eq(first.list[3], 3)
    T.eq(json.decode(mock.emittedEvents[2].dataJson).who, "B")
    T.truthy(mock.emittedEvents[1].frameBytes <= ModA.bridge.maxFrameBytes)
    local st = ModA.bridge.status()
    T.eq(st.eventsEmitted, 3)
    T.eq(st.eventFramesQueued, 6)

    -- Bad topics, bad data and oversized payloads fail soft with no emission.
    local before = #mock.emittedEvents
    local bad = {
        { "", {} }, { "bad\ntopic", {} }, { 42, {} },
        { string.rep("t", ModA.bridge.maxTopicBytes + 1), {} },
        { "event", function() end },
        { "event", { [1] = "mixed", key = "not an array" } },
        { "event", string.rep("x", ModA.bridge.maxFrameBytes + 1) },
    }
    local circular = {}
    circular.self = circular
    bad[#bad + 1] = { "event", circular }
    bad[#bad + 1] = { "event", 0 / 0 }
    for _, item in ipairs(bad) do
        local ok, err = ModA.bridge.emit(item[1], item[2])
        T.eq(ok, false, "accepted invalid emit " .. tostring(item[1]))
        T.truthy(type(err) == "string" and #err > 0)
    end
    T.eq(#mock.emittedEvents, before)

    -- Namespace overflow: the mod-local topic is valid but ModId:topic is too long.
    local longId = string.rep("M", 100)
    local _, LongMod = makeMod(longId, { bridgeBackend = mock }, {})
    local okL, errL = LongMod.bridge.emit(string.rep("t", 100), {})
    T.eq(okL, false)
    T.contains(errL, "namespaced topic")

    -- Disabled mods cannot emit; other mods keep working.
    recA.enabled = false
    local okD, errD = ModA.bridge.emit("state", {})
    T.eq(okD, false)
    T.contains(errD, "disabled")
    T.eq(ModB.bridge.emit("state", { still = true }), true)
    local okOff, errOff = ModB.bridge.emit("", {})
    T.eq(okOff, false)
    T.contains(tostring(errOff), "topic must be non-empty")
end)

T.test("bridge: onMessage routes by owner, delivers meta on game thread, and isolates errors", function()
    local mock = bridgeMod.createMockBridge()
    local shared = {}
    local _, ModA = makeMod("ModA", { bridgeBackend = mock }, shared)
    local _, ModB = makeMod("ModB", { bridgeBackend = mock }, shared)
    local calls = { a1 = 0, a2 = 0, b = 0, other = 0, unknown = 0 }
    local lastData, lastMeta
    local offs = {}
    offs[#offs + 1] = ModA.bridge.onMessage("cmd", function(data, meta)
        calls.a1 = calls.a1 + 1
        lastData, lastMeta = data, meta
    end)
    offs[#offs + 1] = ModA.bridge.onMessage("cmd", function(data, meta)
        calls.a2 = calls.a2 + 1
        T.eq(meta.modId, "ModA")
        T.eq(meta.topic, "cmd")
    end)
    offs[#offs + 1] = ModB.bridge.onMessage("cmd", function(data, meta)
        calls.b = calls.b + 1
        T.eq(meta.modId, "ModB")
        T.eq(meta.namespacedTopic, "ModB:cmd")
    end)
    offs[#offs + 1] = ModA.bridge.onMessage("other", function()
        calls.other = calls.other + 1
    end)
    T.eq(ModA.bridge.status().subscriptions, 3)
    T.eq(ModB.bridge.status().subscriptions, 1)

    mock.pushMessage("ModA:cmd", { kind = "cmd_one", seq = 1 }, 7, 42)
    T.eq(mock.pumpAll(), 2)
    T.eq(calls.a1, 1)
    T.eq(calls.a2, 1)
    T.eq(calls.b, 0)
    T.eq(lastData.kind, "cmd_one")
    T.eq(lastData.seq, 1)
    T.eq(lastMeta.modId, "ModA")
    T.eq(lastMeta.topic, "cmd")
    T.eq(lastMeta.namespacedTopic, "ModA:cmd")
    T.eq(lastMeta.clientId, 7)
    T.eq(lastMeta.frameBytes, 42)

    mock.pushMessage("ModB:cmd", { kind = "cmd_b" }, 8, 19)
    T.eq(mock.pumpAll(), 1)
    T.eq(calls.b, 1)
    T.eq(calls.a1, 1)

    mock.pushMessage("ModA:other", nil, 9, 3)
    mock.pushMessage("ModC:cmd", { kind = "nobody" }, 10, 5)
    mock.pushMessage("ModA", { kind = "no-colon" }, 11, 5)
    T.eq(mock.pumpAll(), 1)
    T.eq(calls.other, 1)
    T.eq(calls.unknown, 0)
    T.eq(calls.a1, 1)
    T.eq(calls.b, 1)

    -- Handler errors are logged and do not stop sibling handlers.
    T.logs = {}
    local ranAfterError = 0
    local _, Iso = makeMod("IsoMod", { bridgeBackend = mock }, {})
    Iso.bridge.onMessage("boom", function() error("bridge handler boom") end)
    Iso.bridge.onMessage("boom", function() ranAfterError = ranAfterError + 1 end)
    mock.pushMessage("IsoMod:boom", { n = 1 }, 12, 6)
    T.eq(mock.pumpAll(), 2)
    T.eq(ranAfterError, 1)
    T.contains(table.concat(T.logs, "\n"), "Mod.bridge message 'boom' handler failed")

    -- Mod.bridge.poll() dispatches immediately and returns the delivered count.
    mock.pushMessage("ModA:cmd", { kind = "polled" }, 13, 8)
    T.eq(ModA.bridge.poll(), 2)
    T.eq(calls.a1, 2)
    T.eq(calls.a2, 2)
    T.eq(ModA.bridge.poll(), 0)
    for _, off in ipairs(offs) do off() end
end)

T.test("bridge: subscriptions snapshot safely and repeated messages are consistent", function()
    local mock = bridgeMod.createMockBridge()
    local _, Mod = makeMod("SnapMod", { bridgeBackend = mock }, {})
    local callsA, callsB, callsAdded = 0, 0, 0
    local offB
    Mod.bridge.onMessage("s", function()
        callsA = callsA + 1
        Mod.bridge.onMessage("s", function() callsAdded = callsAdded + 1 end)
    end)
    offB = Mod.bridge.onMessage("s", function()
        callsB = callsB + 1
        offB()
    end)
    for round = 1, 3 do
        mock.pushMessage("SnapMod:s", { round = round }, round, 10)
        mock.pumpAll()
    end
    -- Round 1: A and B; B unsubscribes itself, A adds one handler for round 2.
    -- Round 2: A and first added; A adds another. Round 3: A and two added.
    T.eq(callsA, 3)
    T.eq(callsB, 1)
    T.eq(callsAdded, 1 + 2)
    T.eq(Mod.bridge.status().subscriptions, 4)
end)

T.test("bridge: explicit removal and automatic disable both stop delivery while preserving siblings", function()
    local mock = bridgeMod.createMockBridge()
    local shared = {}
    local recA, ModA = makeMod("ModA", { bridgeBackend = mock }, shared)
    local recB, ModB = makeMod("ModB", { bridgeBackend = mock }, shared)
    local a1, a2, b1 = 0, 0, 0
    local offA1 = ModA.bridge.onMessage("cmd", function() a1 = a1 + 1 end)
    ModA.bridge.onMessage("cmd", function() a2 = a2 + 1 end)
    ModB.bridge.onMessage("cmd", function() b1 = b1 + 1 end)

    mock.pushMessage("ModA:cmd", {}, 1, 2)
    mock.pushMessage("ModB:cmd", {}, 1, 2)
    T.eq(mock.pumpAll(), 3)
    T.eq(a1, 1); T.eq(a2, 1); T.eq(b1, 1)

    -- Explicit removal: off() is idempotent; the sibling and other mod still receive.
    T.eq(offA1(), true)
    T.eq(offA1(), false)
    T.eq(ModA.bridge.status().subscriptions, 1)
    mock.pushMessage("ModA:cmd", {}, 1, 2)
    mock.pushMessage("ModB:cmd", {}, 1, 2)
    T.eq(mock.pumpAll(), 2)
    T.eq(a1, 1); T.eq(a2, 2); T.eq(b1, 2)

    -- Automatic disable drains ownership cleanups; disabled mod receives nothing
    -- more and sibling mod keeps its subscription.
    T.eq(disableMod(recB), true)
    T.eq(ModB.bridge.status().subscriptions, 0)
    T.eq(ModB.bridge.status().available, true) -- shared backend itself stays up
    mock.pushMessage("ModB:cmd", {}, 1, 2)
    mock.pushMessage("ModA:cmd", {}, 1, 2)
    T.eq(mock.pumpAll(), 1)
    T.eq(b1, 2); T.eq(a1, 1); T.eq(a2, 3)

    -- Repeated automatic drain / explicit off after cleanup are no-ops.
    T.eq(disableMod(recB), true)
    T.eq(disableMod(recA), true)
    T.eq(ModA.bridge.status().subscriptions, 0)
    mock.pushMessage("ModA:cmd", {}, 1, 2)
    T.eq(mock.pumpAll(), 0)
    T.eq(a2, 3)
    T.eq(ModA.bridge.status().available, true)
end)

T.test("bridge: automatic disable during a batch prevents later queued delivery", function()
    local mock = bridgeMod.createMockBridge()
    local rec, Mod = makeMod("QueueMod", { bridgeBackend = mock }, {})
    local calls = 0
    Mod.bridge.onMessage("first", function()
        calls = calls + 1
        -- Automatic disable during the first callback retires the remaining
        -- snapshot entry for the second message.
        disableMod(rec)
    end)
    Mod.bridge.onMessage("second", function() calls = calls + 1 end)
    mock.pushMessage("QueueMod:first", {}, 1, 2)
    mock.pushMessage("QueueMod:second", {}, 1, 2)
    T.eq(mock.pumpAll(), 1)
    T.eq(calls, 1)
end)

T.test("bridge: budget bounds handler fan-out and resumes registration order next tick", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 3 })
    local _, Mod = makeMod("BudgetFanMod", { bridgeBackend = mock }, {})
    local order = {}
    for i = 1, 3 do
        Mod.bridge.onMessage("cmd", function(data)
            order[#order + 1] = tostring(i) .. ":" .. tostring(data.seq)
            if i == 2 then error("expected fan-out handler error") end
        end)
    end
    T.logs = {}
    mock.pushMessage("BudgetFanMod:cmd", { seq = 1 }, 5, 10)
    -- mock.poll spends one unit; the first two handler starts fit, the third is deferred.
    T.eq(mock.pumpAll(), 2)
    T.eq(table.concat(order, ","), "1:1,2:1")
    T.contains(table.concat(T.logs, "\n"), "Mod.bridge message 'cmd' handler failed")
    local st = Mod.bridge.status()
    T.eq(st.callbacksStarted, 2)
    T.eq(st.callbacksDeferred, 1)
    T.eq(st.callbacksFailed, 1)
    T.truthy(st.messagesDelivered >= 1)
    T.eq(st.messagesDropped, 0)

    mock.beginTick(3)
    T.eq(mock.pumpAll(), 1)
    T.eq(table.concat(order, ","), "1:1,2:1,3:1")
    st = Mod.bridge.status()
    T.eq(st.callbacksStarted, 3)
    T.eq(st.callbacksDeferred, 1)
    -- No new message is needed to resume the already queued handler.
    T.eq(mock.pumpAll(), 0)
    T.eq(st.messagesDropped, 0)
end)

T.test("bridge: nested poll appends after the current batch and shares the epoch budget", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 5 })
    local _, Mod = makeMod("NestedPollMod", { bridgeBackend = mock }, {})
    local order = {}
    local nestedReturn
    Mod.bridge.onMessage("m1", function(data)
        order[#order + 1] = tostring(data.n)
        if data.n == 1 then
            mock.pushMessage("NestedPollMod:m3", { n = 3 }, 1, 2)
            nestedReturn = Mod.bridge.poll()
        end
    end)
    Mod.bridge.onMessage("m2", function(data) order[#order + 1] = tostring(data.n) end)
    Mod.bridge.onMessage("m3", function(data) order[#order + 1] = tostring(data.n) end)
    mock.pushMessage("NestedPollMod:m1", { n = 1 }, 1, 2)
    mock.pushMessage("NestedPollMod:m2", { n = 2 }, 1, 2)
    -- poll m1/m2 (2), m1 handler (1), nested poll m3 (1), m2 handler (1) exhausts the epoch;
    -- m3 is already queued after m2 but its handler start must wait for the next tick.
    T.eq(mock.pumpAll(), 2)
    T.eq(nestedReturn, 0)
    T.eq(table.concat(order, ","), "1,2")
    local st = Mod.bridge.status()
    T.eq(st.callbacksStarted, 2)
    T.eq(st.callbacksDeferred, 1)
    T.truthy(st.budgetExhaustions >= 1)

    mock.beginTick(5)
    T.eq(mock.pumpAll(), 1)
    T.eq(table.concat(order, ","), "1,2,3")
    T.eq(#order, 3)
    T.eq(Mod.bridge.status().callbacksStarted, 3)
end)

T.test("bridge: off and disabled/reloaded handlers are permanently retired in snapshots", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 8 })
    local shared = {}
    local _, ModA = makeMod("RetireModA", { bridgeBackend = mock }, shared)
    local _, ModB = makeMod("RetireModB", { bridgeBackend = mock }, shared)
    local order = {}
    local offB
    ModA.bridge.onMessage("cmd", function()
        order[#order + 1] = "A"
        T.eq(offB(), true)
        T.eq(offB(), false)
    end)
    offB = ModA.bridge.onMessage("cmd", function() order[#order + 1] = "B" end)
    ModB.bridge.onMessage("cmd", function() order[#order + 1] = "other" end)
    mock.pushMessage("RetireModA:cmd", {}, 1, 2)
    mock.pushMessage("RetireModB:cmd", {}, 1, 2)
    T.eq(mock.pumpAll(), 2)
    T.eq(table.concat(order, "|"), "A|other")
    local st = ModA.bridge.status()
    T.eq(st.callbacksStarted, 2)
    T.eq(st.callbacksRetiredSkipped, 1)
    T.eq(st.messagesDropped, 0)
end)

T.test("bridge: deferred handlers skip a disabled mod and re-enable does not revive old entries", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 3 })
    local shared = {}
    local recA, ModA = makeMod("DeferredModA", { bridgeBackend = mock }, shared)
    local _, ModB = makeMod("DeferredModB", { bridgeBackend = mock }, shared)
    local order = {}
    local offOld = {}
    offOld[#offOld + 1] = ModA.bridge.onMessage("cmd", function()
        order[#order + 1] = "A1"
    end)
    offOld[#offOld + 1] = ModA.bridge.onMessage("cmd", function()
        order[#order + 1] = "A2"
    end)
    ModB.bridge.onMessage("cmd", function() order[#order + 1] = "B" end)
    mock.pushMessage("DeferredModA:cmd", { n = 1 }, 1, 2)
    mock.pushMessage("DeferredModB:cmd", { n = 2 }, 1, 2)
    -- poll both (2), run A1 (1); A2 is deferred and B still waits in the same FIFO.
    T.eq(mock.pumpAll(), 1)
    T.eq(table.concat(order, ","), "A1")
    local st = ModA.bridge.status()
    T.eq(st.callbacksDeferred, 1)

    -- Disable/release old subscriptions, re-enable the mod and register a new handler.
    T.eq(disableMod(recA), true)
    recA.enabled = true
    local newCalls = 0
    ModA.bridge.onMessage("cmd", function() newCalls = newCalls + 1; order[#order + 1] = "newA" end)
    mock.beginTick(20)
    -- Old snapshot entries are retired (skips), B's sibling message continues, and
    -- the new registration must not receive the old queued message.
    T.eq(mock.pumpAll(), 1)
    T.eq(table.concat(order, ","), "A1,B")
    T.eq(newCalls, 0)
    st = ModA.bridge.status()
    T.eq(st.callbacksRetiredSkipped, 1)
    T.eq(st.messagesDropped, 0)
    T.eq(st.messagesDelivered, 2)

    -- A later message is delivered to the surviving new generation once.
    mock.pushMessage("DeferredModA:cmd", { n = 3 }, 1, 2)
    T.eq(mock.pumpAll(), 1)
    T.eq(newCalls, 1)
    T.eq(table.concat(order, ","), "A1,B,newA")
end)

T.test("bridge: emit at exhaustion is denied before accept and encode is bounded", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 1 })
    local _, Mod = makeMod("EmitBudgetMod", { bridgeBackend = mock }, {})
    mock.beginTick(1)
    local before = #mock.emittedEvents
    local ok, reason = Mod.bridge.emit("state", { n = 1 })
    T.eq(ok, false)
    T.contains(reason, "budget exhausted")
    T.eq(#mock.emittedEvents, before)
    local st = Mod.bridge.status()
    T.truthy(st.budgetDenials >= 1)
    T.eq(st.eventsEmitted, 0)
    T.eq(st.eventFramesQueued, 0)

    -- The same call succeeds on the next tick with a fresh allowance.
    mock.beginTick(1000)
    T.eq(Mod.bridge.emit("state", { n = 2 }), true)
    T.eq(#mock.emittedEvents, before + 1)
    st = Mod.bridge.status()
    T.eq(st.eventsEmitted, 1)
    T.truthy(st.budgetTicks >= 2)
end)

T.test("bridge: empty native poll still resumes deferred handlers in FIFO", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 2 })
    local _, Mod = makeMod("EmptyResumeMod", { bridgeBackend = mock }, {})
    local order = {}
    for i = 1, 3 do
        Mod.bridge.onMessage("cmd", function() order[#order + 1] = i end)
    end
    mock.pushMessage("EmptyResumeMod:cmd", {}, 1, 2)
    -- poll spends one unit for the message and one handler start; handlers 2/3 wait.
    T.eq(mock.pumpAll(), 1)
    T.eq(table.concat(order, ","), "1")
    local st = Mod.bridge.status()
    T.eq(st.callbacksDeferred, 1)
    T.eq(st.messagesDropped, 0)

    -- The next tick has no new native message; the empty batch must still
    -- invoke the pump callback so pending handlers resume in order.
    mock.beginTick(4)
    T.eq(mock.pumpAll(), 2)
    T.eq(table.concat(order, ","), "1,2,3")
    T.eq(#order, 3)
    st = Mod.bridge.status()
    T.eq(st.callbacksStarted, 3)
    T.eq(st.callbacksDeferred, 1)
    T.eq(st.messagesDropped, 0)

    -- A further empty tick must not duplicate any handler.
    mock.beginTick(4)
    T.eq(mock.pumpAll(), 0)
    T.eq(#order, 3)
end)

T.test("bridge: deferred event frame counter is unique across empty polls", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 2, clients = 2 })
    local _, Mod = makeMod("DeferCountMod", { bridgeBackend = mock }, {})
    mock.beginTick(2)
    T.eq(Mod.bridge.emit("state", nil), true)
    local st = Mod.bridge.status()
    T.eq(st.eventsEmitted, 1)
    T.eq(st.eventFramesQueued, 0)
    T.eq(st.eventFramesDeferred, 2)
    T.eq(st.messagesDropped, 0)

    mock.beginTick(1)
    T.eq(Mod.bridge.poll(), 0)
    st = Mod.bridge.status()
    T.eq(st.eventFramesQueued, 1)
    T.eq(st.eventFramesDeferred, 2)

    mock.beginTick(1)
    T.eq(Mod.bridge.poll(), 0)
    st = Mod.bridge.status()
    T.eq(st.eventFramesQueued, 2)
    T.eq(st.eventFramesDeferred, 2)

    mock.beginTick(10)
    T.eq(Mod.bridge.poll(), 0)
    st = Mod.bridge.status()
    T.eq(st.eventFramesQueued, 2)
    T.eq(st.eventFramesDeferred, 2)
end)

T.test("bridge: queued messages keep the old generation snapshot across disable and re-enable", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 3 })
    local rec, Mod = makeMod("ReloadSnapMod", { bridgeBackend = mock }, {})
    local order = {}
    Mod.bridge.onMessage("cmd", function(data)
        order[#order + 1] = "old1:" .. tostring(data.n)
    end)
    Mod.bridge.onMessage("cmd", function(data)
        order[#order + 1] = "old2:" .. tostring(data.n)
    end)
    mock.pushMessage("ReloadSnapMod:cmd", { n = 1 }, 1, 2)
    mock.pushMessage("ReloadSnapMod:cmd", { n = 2 }, 1, 2)
    -- Polling both messages (2) and starting old1 (1) exhausts the epoch before
    -- the second queued message is dispatched.
    T.eq(mock.pumpAll(), 1)
    T.eq(table.concat(order, ","), "old1:1")
    T.eq(Mod.bridge.status().callbacksDeferred, 1)

    -- Disable/release the old generation, re-enable and register a new handler.
    T.eq(disableMod(rec), true)
    rec.enabled = true
    local newCalls = {}
    Mod.bridge.onMessage("cmd", function(data)
        newCalls[#newCalls + 1] = data.n
    end)
    mock.beginTick(20)
    T.eq(mock.pumpAll(), 0)
    T.eq(#newCalls, 0)
    T.eq(table.concat(order, ","), "old1:1")
    local st = Mod.bridge.status()
    T.eq(st.callbacksRetiredSkipped, 3)
    T.eq(st.callbacksStarted, 1)
    T.eq(st.messagesDelivered, 2)
    T.eq(st.messagesDropped, 0)

    -- Only a later message reaches the new generation, exactly once.
    mock.pushMessage("ReloadSnapMod:cmd", { n = 3 }, 1, 2)
    T.eq(mock.pumpAll(), 1)
    T.eq(#newCalls, 1)
    T.eq(newCalls[1], 3)
end)

T.test("bridge: retired snapshot entries are skipped without spending exhausted budget", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 2 })
    local _, Mod = makeMod("RetireZeroMod", { bridgeBackend = mock }, {})
    local order = {}
    local offB
    Mod.bridge.onMessage("cmd", function()
        order[#order + 1] = "A"
        T.eq(offB(), true)
    end)
    offB = Mod.bridge.onMessage("cmd", function()
        order[#order + 1] = "B"
    end)
    mock.pushMessage("RetireZeroMod:cmd", {}, 1, 2)
    -- poll message (1) and start A (1) exhaust the epoch; B is retired before
    -- its turn and must be counted as retired-skipped, not budget-deferred.
    T.eq(mock.pumpAll(), 1)
    T.eq(table.concat(order, ","), "A")
    local st = Mod.bridge.status()
    T.eq(st.callbacksStarted, 1)
    T.eq(st.callbacksRetiredSkipped, 1)
    T.eq(st.callbacksDeferred, 0)
    T.eq(st.messagesDropped, 0)
end)

T.test("bridge: deferred handler continuation is counted once across zero-budget polls", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 1 })
    local _, Mod = makeMod("DeferOnceMod", { bridgeBackend = mock }, {})
    local calls = 0
    for _ = 1, 2 do
        Mod.bridge.onMessage("cmd", function() calls = calls + 1 end)
    end
    mock.pushMessage("DeferOnceMod:cmd", {}, 1, 2)
    T.eq(mock.pumpAll(), 0)
    local st = Mod.bridge.status()
    T.eq(st.callbacksStarted, 0)
    T.eq(st.callbacksDeferred, 1)
    T.eq(st.messagesDelivered, 1)
    T.eq(st.pollDeferred, 0)

    -- Repeated zero-budget polls on an empty inbox do not recount the same
    -- deferred handler start or count a deferred poll for an empty inbox.
    T.eq(Mod.bridge.poll(), 0)
    T.eq(Mod.bridge.poll(), 0)
    st = Mod.bridge.status()
    T.eq(st.callbacksDeferred, 1)
    T.eq(st.pollDeferred, 0)
    T.eq(st.messagesDropped, 0)

    mock.beginTick(100)
    T.eq(mock.pumpAll(), 2)
    T.eq(calls, 2)
    st = Mod.bridge.status()
    T.eq(st.callbacksStarted, 2)
    T.eq(st.callbacksDeferred, 1)
end)

T.test("bridge: mock poll deferred counters are exact and unique across zero-budget polls", function()
    local mock = bridgeMod.createMockBridge({ budgetLimit = 1 })
    local _, Mod = makeMod("ExactPollMod", { bridgeBackend = mock }, {})
    for n = 1, 5 do
        mock.pushMessage("ExactPollMod:cmd", nil, 1, 2)
    end
    T.eq(Mod.bridge.poll(), 0)
    local st = Mod.bridge.status()
    T.eq(st.messagesDelivered, 1)
    T.eq(st.messagesDeferred, 4)
    T.eq(st.pollDeferred, 1)
    T.eq(st.messagesDropped, 0)

    -- A zero-budget poll is one more deferred poll call, but the same four
    -- queued messages are not counted again.
    T.eq(Mod.bridge.poll(), 0)
    st = Mod.bridge.status()
    T.eq(st.messagesDelivered, 1)
    T.eq(st.messagesDeferred, 4)
    T.eq(st.pollDeferred, 2)

    mock.beginTick(1)
    T.eq(Mod.bridge.poll(), 0)
    st = Mod.bridge.status()
    T.eq(st.messagesDelivered, 2)
    T.eq(st.messagesDeferred, 4)
    T.eq(st.pollDeferred, 3)

    mock.beginTick(1000)
    T.eq(Mod.bridge.poll(), 0)
    st = Mod.bridge.status()
    T.eq(st.messagesDelivered, 5)
    T.eq(st.messagesDeferred, 4)
    T.eq(st.pollDeferred, 3)
    T.eq(st.messagesDropped, 0)
    -- Another empty poll at exhaustion leaves all counts unchanged.
    T.eq(Mod.bridge.poll(), 0)
    st = Mod.bridge.status()
    T.eq(st.messagesDeferred, 4)
    T.eq(st.messagesDropped, 0)
end)
