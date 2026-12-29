local ownership = require("core.ownership")
local worldMod = require("api.world")
local routeMod = require("api.route")
local animMod = require("api.anim")
local endingsMod = require("api.endings")

local function makeMod(id)
    return { id = id or "test_e05_e07", enabled = true, cleanups = {} }
end

local function makeAnimInstance()
    local active = {}
    local inst = {
        played = {},
        stopped = {},
        IsValid = function() return true end,
        IsA = function(_, c) return c == "AnimInstance" end,
        GetAddress = function() return 0x1001 end,
        Montage_Play = function(self, m, rate)
            active[m] = true
            self.played[#self.played + 1] = { montage = m, rate = rate }
            return 1.0
        end,
        Montage_Stop = function(self, blendOut, m)
            active[m] = false
            self.stopped[#self.stopped + 1] = { montage = m, blendOut = blendOut }
            return true
        end,
        Montage_IsActive = function(_, m) return active[m] == true end,
    }
    return inst
end

local function makeMontage(addr, name)
    return {
        name = name,
        IsValid = function() return true end,
        IsA = function(_, c) return c == "AnimMontage" end,
        GetAddress = function() return addr end,
    }
end

T.test("E5: world.spawnActor spawns, validates, and cleans up via A5", function()
    worldMod._reset()
    local destroyed = 0
    local fakeActor = {
        IsValid = function() return destroyed == 0 end,
        K2_DestroyActor = function() destroyed = destroyed + 1; return true end,
    }
    local fakeClass = { IsValid = function() return true end }
    local fakeWorld = {
        IsValid = function() return true end,
        SpawnActor = function(_, cls, loc, rot)
            T.eq(cls, fakeClass)
            T.eq(loc.x, 10)
            T.eq(rot.yaw, 90)
            return fakeActor
        end,
    }
    local origFindFirst, origStaticFind = _G.FindFirstOf, _G.StaticFindObject
    _G.FindFirstOf = function(name) return name == "World" and fakeWorld or nil end
    _G.StaticFindObject = function(path) return path == "/Game/BP_Prop.BP_Prop_C" and fakeClass or nil end

    local m = makeMod("e5_spawn")
    local w = worldMod.forMod(m, {}, {}).world
    local h, err = w.spawnActor("/Game/BP_Prop.BP_Prop_C", { x = 10, y = 20, z = 30 }, { yaw = 90 })
    T.truthy(h ~= nil, tostring(err))
    T.eq(h.isValid(), true)
    T.eq(destroyed, 0)

    ownership.drain(m.cleanups)
    T.eq(destroyed, 1)
    T.eq(h.isValid(), false)

    _G.FindFirstOf, _G.StaticFindObject = origFindFirst, origStaticFind
end)

T.test("E5: world.addInteractable, filtering, triggering, and automatic cleanup", function()
    worldMod._reset()
    local m = makeMod("e5_interact")
    local w = worldMod.forMod(m, {}, {}).world
    local calls = 0
    local allow = false
    local h, err = w.addInteractable({
        id = "secret_note",
        label = "Secret Note",
        room = "bar",
        location = { x = 1, y = 2, z = 3 },
        when = function() return allow end,
        onInteract = function(ctx) calls = calls + 1; return ctx and ctx.tag or "ok" end,
    })
    T.truthy(h ~= nil, tostring(err))
    T.eq(#w.interactables("bar"), 1)
    T.eq(#w.interactables("restroom"), 0)

    local ok1, msg1 = w.triggerInteractable("secret_note")
    T.eq(ok1, false)
    T.truthy(tostring(msg1):find("condition", 1, true) ~= nil)

    allow = true
    local ok2, res2 = h.trigger({ tag = "picked" })
    T.eq(ok2, true)
    T.eq(res2, "picked")
    T.eq(calls, 1)

    h.setEnabled(false)
    local ok3 = w.triggerInteractable("secret_note")
    T.eq(ok3, false)

    ownership.drain(m.cleanups)
    T.eq(#w.interactables(), 0)
end)

T.test("E5: multi-room route metadata and bindWorld", function()
    local m = makeMod("e5_route")
    local entered = {}
    local roomHandler = nil
    local fakeWorld = {
        onEnterRoom = function(fn)
            roomHandler = fn
            return function() roomHandler = nil; return true end
        end,
    }
    local rt = routeMod.forMod(m, {}, { world = fakeWorld }, { lifecycle = false })
    local r = rt.new("multi_room", {
        { name = "bar_step", room = "bar", interactable = "note_1", onEnter = function(room) entered[#entered + 1] = room end },
        { name = "restroom_step", room = "restroom", interactable = "mirror_1", onEnter = function(room) entered[#entered + 1] = room end },
    })
    T.eq(r.room(), "bar")
    T.eq(r.stepInfo().interactable, "note_1")
    local off = r.bindWorld()
    T.truthy(type(off) == "function")

    roomHandler("restroom", { zone = "restroom" })
    T.eq(#entered, 0)
    roomHandler("bar", { zone = "bar" })
    T.eq(#entered, 1)
    T.eq(entered[1], "bar")

    r.advance("bar_step")
    T.eq(r.room(), "restroom")
    roomHandler("restroom", { zone = "restroom" })
    T.eq(#entered, 2)
    T.eq(entered[2], "restroom")
    off()
end)

T.test("E6: anim.chain completes in order and interrupts safely", function()
    local timers = {}
    local fakeMod = {
        timer = {
            after = function(sec, fn)
                local entry = { sec = sec, fn = fn, cancelled = false }
                timers[#timers + 1] = entry
                return function() entry.cancelled = true end
            end,
        },
    }
    local m = makeMod("e6_chain")
    local anim = animMod.forMod(m, {}, fakeMod)
    local inst = makeAnimInstance()
    local m1, m2, m3 = makeMontage(0x2001, "M1"), makeMontage(0x2002, "M2"), makeMontage(0x2003, "M3")

    local completed, interrupted = 0, 0
    local ch, err = anim.chain(inst, { m1, m2 }, {
        onComplete = function() completed = completed + 1 end,
        onInterrupt = function() interrupted = interrupted + 1 end,
    })
    T.truthy(ch ~= nil, tostring(err))
    T.eq(ch:isPlaying(), true)
    T.eq(ch:currentIndex(), 1)
    T.eq(#inst.played, 1)

    -- Advance step 1 -> step 2 -> complete
    timers[1].fn()
    T.eq(ch:currentIndex(), 2)
    T.eq(#inst.played, 2)
    timers[2].fn()
    T.eq(ch:isPlaying(), false)
    T.eq(completed, 1)
    T.eq(interrupted, 0)

    -- Interrupt mid-chain with m3
    timers = {}
    local completed2, interrupted2 = 0, 0
    local ch2 = anim.chain(inst, { m1, m2 }, {
        onComplete = function() completed2 = completed2 + 1 end,
        onInterrupt = function() interrupted2 = interrupted2 + 1 end,
    })
    T.eq(ch2:isPlaying(), true)
    local nextHandle = ch2:interrupt(m3)
    T.truthy(nextHandle ~= nil)
    T.eq(ch2:isPlaying(), false)
    T.eq(interrupted2, 1)
    T.eq(completed2, 0)
    T.eq(timers[1].cancelled, true)

    ownership.drain(m.cleanups)
end)

T.test("E6: anim.playAfterMatch fires on post-match event and cleans up", function()
    local matchHandlers = {}
    local fakeMod = {
        game = {
            on = function(ev, fn)
                if ev == "matchEnd" then
                    matchHandlers[#matchHandlers + 1] = fn
                    return function() matchHandlers = {} end
                end
            end,
        },
    }
    local m = makeMod("e6_postmatch")
    local anim = animMod.forMod(m, {}, fakeMod)
    local inst = makeAnimInstance()
    local m1 = makeMontage(0x3001, "PostMatch")
    local transitioned = 0
    local off = anim.playAfterMatch(inst, m1, {
        onTransition = function() transitioned = transitioned + 1 end,
    })
    T.truthy(type(off) == "function")
    T.eq(#matchHandlers, 1)
    matchHandlers[1]({ winner = "player" })
    T.eq(#inst.played, 1)
    T.eq(transitioned, 1)
    ownership.drain(m.cleanups)
end)

T.test("E6: anim.onPostMatch validates callbacks and anim.stopAll stops owned montages", function()
    local handlers = {}
    local fakeMod = {
        game = {
            on = function(ev, fn)
                if ev == "matchEnd" then
                    handlers[#handlers + 1] = fn
                    return function() handlers = {} end
                end
            end,
        },
    }
    local m = makeMod("e6_cover")
    local anim = animMod.forMod(m, {}, fakeMod)
    local seen = {}
    local off = anim.onPostMatch(function(info) seen[#seen + 1] = info end)
    T.truthy(type(off) == "function")
    T.eq(#handlers, 1)
    handlers[1]({ event = "matchEnd" })
    T.eq(#seen, 1)
    T.eq(select(1, pcall(anim.onPostMatch, "bad")), false)
    ownership.drain(m.cleanups)

    local m2 = makeMod("e6_stopall")
    local anim2 = animMod.forMod(m2, {}, {})
    local inst = makeAnimInstance()
    local m1, m2Montage = makeMontage(0x4001, "S1"), makeMontage(0x4002, "S2")
    T.truthy(anim2.play(inst, m1))
    T.truthy(anim2.play(inst, m2Montage))
    local count, err = anim2.stopAll()
    T.eq(err, nil)
    T.eq(count, 2)
    T.eq(inst.Montage_IsActive(inst, m1), false)
    T.eq(inst.Montage_IsActive(inst, m2Montage), false)
    T.eq(anim2.stopAll(), 0)
    ownership.drain(m2.cleanups)
end)

T.test("E7: custom endings trigger, isolated reset, gallery, and automatic cleanup", function()
    local dataStore = {}
    local runResets, routeClears = 0, 0
    local fakeMod = {
        data = {
            get = function(k) return dataStore[k] end,
            set = function(k, v) dataStore[k] = v; return true end,
        },
        run = { reset = function() runResets = runResets + 1 end },
        route = { clearRun = function() routeClears = routeClears + 1 end },
    }
    local m = makeMod("e7_endings")
    local endings = endingsMod.forMod(m, {}, fakeMod, { lifecycle = false })

    local okAdd, errAdd = endings.add({
        id = "CUSTOM_TEST_END",
        title = "Custom Test Ending",
        heading = "HAPPY",
        description = "Unlocked in isolated storage.",
        reset = true,
        save = "sandbox",
    })
    T.eq(okAdd, true, tostring(errAdd))
    T.eq(endings.isUnlocked("CUSTOM_TEST_END"), false)

    local events = {}
    endings.on("ending", function(id, info)
        events[#events + 1] = { id = id, info = info }
    end)

    local okTrig, res = endings.trigger("CUSTOM_TEST_END")
    T.eq(okTrig, true)
    T.eq(res.unlocked, true)
    T.eq(res.reset, true)
    T.eq(res.isolated, true)
    T.eq(runResets, 1)
    T.eq(routeClears, 1)
    T.eq(endings.isUnlocked("CUSTOM_TEST_END"), true)
    T.eq(#events, 1)
    T.eq(events[1].id, "CUSTOM_TEST_END")
    T.eq(events[1].info.custom, true)

    local gal = endings.gallery()
    local found = nil
    for _, entry in ipairs(gal) do
        if entry.id == "CUSTOM_TEST_END" then found = entry break end
    end
    T.truthy(found ~= nil)
    T.eq(found.custom, true)
    T.eq(found.unlocked, true)

    ownership.drain(m.cleanups)
    T.eq(endings.get("CUSTOM_TEST_END"), nil)
end)
