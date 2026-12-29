-- Tests for api/input.lua locks, api/game_settings.lua, api/ui_focus.lua and api/achievements.lua.
local inputMod = require("api.input")
local settingsMod = require("api.game_settings")
local uiFocusMod = require("api.ui_focus")
local achMod = require("api.achievements")
local ownership = require("core.ownership")
local modenv = require("core.modenv")
local fs = require("core.fs")
local test, eq, truthy, falsy, contains = T.test, T.eq, T.truthy, T.falsy, T.contains

local function withGlobals(vals, fn)
    local saved = {}
    for k in pairs(vals) do saved[k] = rawget(_G, k) end
    for k, v in pairs(vals) do _G[k] = v end
    local ok, err = pcall(fn)
    for k, v in pairs(saved) do _G[k] = v end
    if not ok then error(err, 0) end
end

local function logged(sub)
    for _, l in ipairs(T.logs) do if l:find(sub, 1, true) then return true end end
    return false
end

local function fakeFName(name)
    return setmetatable({ name = name }, {
        __index = { ToString = function(self) return self.name end, GetName = function(self) return self.name end },
        __tostring = function(self) return self.name end,
    })
end

local function newInputMod(id)
    return { id = id, enabled = true, cleanups = {}, handlers = { config = {}, title = {} } }
end

---------------------------------------------------------------------------------------------------
-- Mod.input locks
---------------------------------------------------------------------------------------------------
local nextSubAddress = 1000
local function fakeLockSubsystem()
    nextSubAddress = nextSubAddress + 1
    local sub = { locks = {}, nextId = 0, failRelease = false, failAcquire = false, valid = true,
        address = nextSubAddress, releaseById = {}, releaseFaults = {} }
    function sub:IsValid() return self.valid end
    function sub:GetName() return "BCS_InputLockSubsystem" end
    function sub:GetFullName() return "/Engine/Transient.BCS_InputLockSubsystem" end
    function sub:GetAddress()
        if self.addressThrows then error("GetAddress failed") end
        return self.address
    end
    function sub:AcquireLock(owner, reason, seconds)
        if self.failAcquire then error("AcquireLock failed") end
        self.nextId = self.nextId + 1
        local id = self.nextId
        self.locks[id] = { owner = owner, reason = tostring(reason), seconds = seconds }
        if self.onAcquire then self.onAcquire(self, id, seconds) end
        return { ID = id }
    end
    function sub:ReleaseLock(handle)
        self.releaseCalls = (self.releaseCalls or 0) + 1
        if type(handle) == "table" and type(handle.ID) == "number" then
            self.releaseById[handle.ID] = (self.releaseById[handle.ID] or 0) + 1
            local fault = self.releaseFaults and self.releaseFaults[handle.ID]
            if type(fault) == "string" then
                if fault == "throw" then error("ReleaseLock failed") end
                if fault == "false" then return false end
            elseif type(fault) == "table" then
                if fault.throw then error(fault.throw) end
                return fault.result, fault.detail
            end
        end
        if self.failRelease then error("ReleaseLock failed") end
        if self.failReleaseResult ~= nil then return false, self.failReleaseResult end
        if self.failReleaseBare then return false end
        if self.failReleaseNilDetail ~= nil then return nil, self.failReleaseNilDetail end
        -- BCS_InputLockSubsystem:ReleaseLock is void and idempotent for active, expired and
        -- repeated handles; only a malformed struct argument raises.
        if type(handle) ~= "table" or type(handle.ID) ~= "number" then
            error("expected a struct table")
        end
        self.locks[handle.ID] = nil
        return nil
    end
    function sub:IsInputLocked() return next(self.locks) ~= nil end
    function sub:count()
        local n = 0
        for _ in pairs(self.locks) do n = n + 1 end
        return n
    end
    return sub
end

local function lockGlobals(sub)
    return {
        FName = fakeFName,
        FindAllOf = function(cls)
            if cls == "BCS_InputLockSubsystem" and sub then return { sub } end
            return {}
        end,
        FindFirstOf = function(cls)
            if cls == "BCS_InputLockSubsystem" and sub then return sub end
            return nil
        end,
    }
end

local function withMonotonicClock(fn, clockFn)
    local saved = rawget(PNDM, "monotonicSeconds")
    PNDM.monotonicSeconds = clockFn
    local ok, err = pcall(fn)
    PNDM.monotonicSeconds = saved
    if not ok then error(err, 0) end
end

local function withLockEnv(sub, fn, clockFn)
    withGlobals(lockGlobals(sub), function()
        withMonotonicClock(fn, clockFn)
    end)
end

test("h06 input: nested locks, LIFO per reason and separate reasons", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local m = newInputMod("LockA")
        local I = inputMod.forMod(m, {}, {})
        eq(I.isLocked(), false)
        truthy(I.pushLock("modal"))
        truthy(I.pushLock("modal"))
        truthy(I.pushLock("menu"))
        eq(sub:count(), 3)
        eq(I.isLocked(), true)
        local list = I.locks()
        eq(#list, 3); eq(list[1].reason, "modal"); eq(list[3].reason, "menu")
        eq(list[1].id, 1); eq(list[3].id, 3)
        -- pop the newest "modal" lock; the older one and "menu" remain
        truthy(I.popLock("modal"))
        eq(sub:count(), 2)
        eq(sub.locks[1] ~= nil, true); eq(sub.locks[2], nil); eq(sub.locks[3] ~= nil, true)
        -- pop "modal" again removes the older one, out of order relative to "menu"
        truthy(I.popLock("modal"))
        eq(sub:count(), 1); eq(sub.locks[3] ~= nil, true)
        local missing, err = I.popLock("modal")
        eq(missing, nil); contains(err, "no outstanding lock")
        truthy(I.popLock("menu"))
        eq(sub:count(), 0); eq(I.isLocked(), false); eq(#I.locks(), 0)
        -- native failure keeps the entry and cleanup available for a retry
        truthy(I.pushLock("retry"))
        sub.failRelease = true
        local failed, ferr = I.popLock("retry")
        eq(failed, nil); contains(ferr, "ReleaseLock failed")
        eq(#I.locks(), 1); eq(#m.cleanups, 1)
        sub.failRelease = false
        truthy(I.popLock("retry"))
        eq(#I.locks(), 0); eq(#m.cleanups, 0)
    end)
end)

test("h06 input: owners are independent and automatic disable releases only its own locks", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local a, b, c = newInputMod("LockA"), newInputMod("LockB"), newInputMod("LockC")
        local A, B, C = inputMod.forMod(a, {}, {}), inputMod.forMod(b, {}, {}), inputMod.forMod(c, {}, {})
        truthy(A.pushLock("shared"))
        truthy(B.pushLock("shared"))
        truthy(C.pushLock("other"))
        eq(sub:count(), 3)
        truthy(A.popLock("shared"))
        eq(sub:count(), 2); eq(#B.locks(), 1); eq(#C.locks(), 1)
        -- disabling B must not remove C's unrelated lock
        b.enabled = false
        truthy(ownership.drain(b.cleanups))
        eq(sub:count(), 1); eq(#B.locks(), 0); eq(#C.locks(), 1)
        eq(C.isLocked(), true)
        -- disabled mod cannot push new locks
        local bad, err = B.pushLock("nope")
        eq(bad, nil); contains(err, "mod is disabled")
        -- disabling C with an outstanding lock releases the last lock
        c.enabled = false
        truthy(ownership.drain(c.cleanups))
        eq(sub:count(), 0); eq(C.isLocked(), false)
    end)
end)

test("h06 input: validation, missing subsystem and acquire failure", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local m = newInputMod("LockV")
        local I = inputMod.forMod(m, {}, {})
        local v, err = I.pushLock("   ")
        eq(v, nil); contains(err, "reason")
        v, err = I.pushLock(5)
        eq(v, nil); contains(err, "reason")
        v, err = I.pushLock("ok", -1)
        eq(v, nil); contains(err, "maxSeconds")
        v, err = I.pushLock("ok", 0 / 0)
        eq(v, nil); contains(err, "maxSeconds")
        eq(sub:count(), 0)
        sub.failAcquire = true
        v, err = I.pushLock("boom")
        eq(v, nil); contains(err, "AcquireLock failed")
        eq(#I.locks(), 0); eq(#m.cleanups, 0)
        sub.failAcquire = false
        truthy(I.pushLock("finite", 60))
        eq(sub.locks[1].seconds, 60)
    end)
    withGlobals({ FindAllOf = function() return {} end, FindFirstOf = function() return nil end,
        FName = fakeFName }, function()
        local m = newInputMod("LockMissing")
        local I = inputMod.forMod(m, {}, {})
        local v, err = I.pushLock("x")
        eq(v, nil); contains(err, "not available")
        v, err = I.isLocked()
        eq(v, nil); contains(err, "not available")
    end)
end)

test("h36 input: timed expiry reconciles expired handle and preserves other owners", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local clock = 0
        withMonotonicClock(function()
            local a, b = newInputMod("LockExpA"), newInputMod("LockExpB")
            local A, B = inputMod.forMod(a, {}, {}), inputMod.forMod(b, {}, {})
            truthy(A.pushLock("shared", 5))
            truthy(B.pushLock("shared"))
            local expired = A.locks()[1].id
            local live = B.locks()[1].id
            eq(expired, 1); eq(live, 2)
            eq(sub.locks[expired].seconds, 5); eq(sub.locks[live].seconds, 86400)
            eq(#a.cleanups, 1); eq(#b.cleanups, 1)

            -- Before the measured native deadline the entry stays outstanding.
            clock = 4.9
            eq(#A.locks(), 1)

            -- Simulate native expiry at the measured wall-clock deadline while B's lock stays live.
            clock = 5.1
            sub.locks[expired] = nil
            eq(sub:count(), 1)
            eq(A.isLocked(), true)
            local list = A.locks()
            eq(type(list), "table"); eq(#list, 0); eq(#a.cleanups, 0)
            eq(#B.locks(), 1); eq(#b.cleanups, 1)
            eq(#A.locks(), 0)
            eq(sub.releaseCalls, 1)

            -- B's unrelated lock survives A's disable cleanup.
            a.enabled = false
            truthy(ownership.drain(a.cleanups))
            eq(#B.locks(), 1); truthy(sub.locks[live])
            a.enabled = true
            truthy(ownership.drain(b.cleanups))
            eq(sub:count(), 0); eq(#B.locks(), 0)
        end, function() return clock end)
    end)
end)

test("h36 input: expiry cleanup succeeds while genuine failures remain observable", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local clock = 0
        withMonotonicClock(function()
            local a = newInputMod("LockCleanExp")
            local A = inputMod.forMod(a, {}, {})
            truthy(A.pushLock("shared", 5))
            local id = A.locks()[1].id
            clock = 5.1
            sub.locks[id] = nil

            -- Disabling directly (without locks() reconciliation) retires the expired entry.
            a.enabled = false
            truthy(ownership.drain(a.cleanups))
            eq(#A.locks(), 0); eq(#a.cleanups, 0); eq(sub:count(), 0)

            -- A thrown release failure while the handle is live stays observable and keeps the
            -- managed cleanup registered for retry.
            local c = newInputMod("LockCleanFail")
            local C = inputMod.forMod(c, {}, {})
            truthy(C.pushLock("shared", 5))
            local held = C.locks()[1].id
            sub.failRelease = true
            c.enabled = false
            local drained, errorText = ownership.drain(c.cleanups)
            eq(drained, false)
            contains(errorText, "input lock shared")
            contains(errorText, "ReleaseLock failed")
            eq(#C.locks(), 1); eq(#c.cleanups, 1); truthy(sub.locks[held])
            sub.failRelease = false
            truthy(ownership.drain(c.cleanups))
            eq(#C.locks(), 0); eq(#c.cleanups, 0); eq(sub.locks[held], nil)

            -- A false-with-detail return is a genuine failure even after the deadline.
            local d = newInputMod("LockCleanDetail")
            local D = inputMod.forMod(d, {}, {})
            truthy(D.pushLock("shared", 5))
            local heldD = D.locks()[1].id
            clock = clock + 5.1
            sub.locks[heldD] = nil
            sub.failReleaseResult = "ReleaseLock failed"
            d.enabled = false
            local drained2, errorText2 = ownership.drain(d.cleanups)
            eq(drained2, false); contains(errorText2, "ReleaseLock failed")
            eq(#d.cleanups, 1)
            local blocked, locksErr = D.locks()
            eq(blocked, nil); contains(locksErr, "ReleaseLock failed")
            eq(#d.cleanups, 1)
            sub.failReleaseResult = nil
            truthy(ownership.drain(d.cleanups))
            eq(#D.locks(), 0); eq(#d.cleanups, 0); eq(sub.locks[heldD], nil)
        end, function() return clock end)
    end)
end)

test("h36 input: bare false and nil-with-detail release failures are observable and retried once", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local clock = 0
        withMonotonicClock(function()
            local m = newInputMod("LockBareFalse")
            local I = inputMod.forMod(m, {}, {})
            truthy(I.pushLock("bare", 5))
            local id = I.locks()[1].id
            clock = 5.1
            sub.locks[id] = nil
            sub.failReleaseBare = true
            local list, err = I.locks()
            eq(list, nil); contains(err, "ReleaseLock failed")
            eq(#m.cleanups, 1)
            -- popLock prunes once, reports the failure and does not submit the same handle twice.
            sub.releaseCalls = 0
            local popped, popErr = I.popLock("bare")
            eq(popped, nil); contains(popErr, "ReleaseLock failed")
            eq(sub.releaseCalls, 1)
            eq(#m.cleanups, 1)
            sub.failReleaseBare = false
            local ok = I.locks()
            eq(type(ok), "table"); eq(#ok, 0); eq(#m.cleanups, 0)

            local m2 = newInputMod("LockNilDetail")
            local J = inputMod.forMod(m2, {}, {})
            truthy(J.pushLock("detail", 5))
            local id2 = J.locks()[1].id
            clock = clock + 5.1
            sub.locks[id2] = nil
            sub.failReleaseNilDetail = "native refused release"
            sub.releaseCalls = 0
            local popped2, popErr2 = J.popLock("detail")
            eq(popped2, nil); contains(popErr2, "native refused release")
            eq(sub.releaseCalls, 1)
            eq(#m2.cleanups, 1)
            sub.failReleaseNilDetail = nil
            local list2 = J.locks()
            eq(type(list2), "table"); eq(#list2, 0); eq(#m2.cleanups, 0)
        end, function() return clock end)
    end)
end)

test("h36 input: native wall clock guards acquisition latency, pause/dilation and missing clocks", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local wall = 0
        withMonotonicClock(function()
            local savedClock = os.clock
            local gameClock = 0
            os.clock = function() return gameClock end
            local ok, err = pcall(function()
                local okG, gameHandle = pcall(function()
                    return sub:AcquireLock("gameOwner", "game modal", 60)
                end)
                truthy(okG and gameHandle ~= nil)
                local gameId = gameHandle.ID
                sub.onAcquire = function() wall = wall + 0.4 end
                local a = newInputMod("LockClock")
                local A = inputMod.forMod(a, {}, {})
                truthy(A.pushLock("wall", 5))
                local id = A.locks()[1].id
                eq(sub.locks[id] ~= nil, true)

                -- A game-thread/CPU clock far ahead and a before-acquire timestamp would
                -- release this still-live handle at local deadline 5.0.
                gameClock = 1000
                wall = 5.1
                eq(#A.locks(), 1)
                eq(sub.releaseCalls, nil)
                truthy(sub.locks[id])

                -- The native handle expires at post-return deadline 5.4 (+grace) even while
                -- the unrelated game lock keeps IsInputLocked() true.
                wall = 5.5
                sub.locks[id] = nil
                eq(#A.locks(), 0)
                eq(#a.cleanups, 0)
                eq(sub.releaseCalls, 1)
                truthy(sub.locks[gameId])
                sub.onAcquire = nil

                -- Without the native wall clock, os.clock/game time must not release a live
                -- handle while native ownership is still globally locked.
                local b = newInputMod("LockNoClock")
                local B = inputMod.forMod(b, {}, {})
                PNDM.monotonicSeconds = nil
                truthy(B.pushLock("nod", 5))
                local idB = B.locks()[1].id
                sub.locks[idB] = nil
                gameClock = 100000
                local held, heldErr = B.locks()
                eq(type(held), "table"); eq(#held, 1); eq(heldErr, nil)
                eq(sub.releaseCalls, 1)
                -- Confirmed aggregate absence is safe without any local clock.
                sub.locks[gameId] = nil
                local cleared = B.locks()
                eq(type(cleared), "table"); eq(#cleared, 0); eq(#b.cleanups, 0)
                eq(sub.releaseCalls, 2)

                -- Invalid clock returns are treated as unavailable too.
                local c = newInputMod("LockBadClock")
                local C = inputMod.forMod(c, {}, {})
                PNDM.monotonicSeconds = function() return 0 / 0 end
                truthy(C.pushLock("bad", 5))
                local idC = C.locks()[1].id
                local okBad, game2 = pcall(function()
                    return sub:AcquireLock("gameOwner", "game modal", 60)
                end)
                truthy(okBad and game2 ~= nil)
                gameClock = 0 / 0
                eq(C.locks()[1] ~= nil, true)
                truthy(sub.locks[idC])
                sub.locks[idC] = nil; sub.locks[game2.ID] = nil
                eq(#C.locks(), 0); eq(#c.cleanups, 0)
            end)
            os.clock = savedClock
            if not ok then error(err, 0) end
        end, function() return wall end)
    end)
end)

test("h36 input: nested same-reason expiry and manual pop skip stale entries", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local clock = 0
        withMonotonicClock(function()
            local m = newInputMod("LockNestedExp")
            local I = inputMod.forMod(m, {}, {})
            truthy(I.pushLock("modal", 30))
            truthy(I.pushLock("modal", 5))
            eq(#I.locks(), 2); eq(#m.cleanups, 2)
            clock = 5.1
            sub.locks[2] = nil
            -- popLock skips the expired newer lock, releases the active older lock.
            truthy(I.popLock("modal"))
            eq(sub.locks[1], nil); eq(sub:count(), 0)
            eq(#I.locks(), 0); eq(#m.cleanups, 0)

            -- With both expired, manual pop prunes them without stale entries.
            truthy(I.pushLock("again", 5))
            truthy(I.pushLock("again", 5))
            clock = clock + 5.1
            sub.locks[3] = nil; sub.locks[4] = nil
            local ok, err = I.popLock("again")
            eq(ok, nil); contains(err, "no outstanding lock")
            eq(#I.locks(), 0); eq(#m.cleanups, 0); eq(sub:count(), 0)

            -- Active manual pop still follows LIFO per reason.
            truthy(I.pushLock("active", 30))
            truthy(I.pushLock("active", 30))
            truthy(I.popLock("active"))
            eq(sub:count(), 1); eq(#I.locks(), 1)
            truthy(I.popLock("active"))
            eq(sub:count(), 0); eq(#I.locks(), 0); eq(#m.cleanups, 0)
        end, function() return clock end)
    end)
end)

test("h36 input: omitted and zero durations use 86400 and expiry preserves unrelated native locks", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local clock = 0
        withMonotonicClock(function()
            local a = newInputMod("LockDefaults")
            local A = inputMod.forMod(a, {}, {})
            truthy(A.pushLock("long"))
            eq(A.locks()[1].maxSeconds, 86400); eq(sub.locks[1].seconds, 86400)
            truthy(A.pushLock("zero", 0))
            eq(A.locks()[2].maxSeconds, 86400); eq(sub.locks[2].seconds, 86400)
            clock = 1
            eq(#A.locks(), 2)

            local okH, gameHandle = pcall(function() return sub:AcquireLock("gameOwner", "game modal", 60) end)
            truthy(okH and gameHandle ~= nil)
            local gameId = gameHandle.ID
            truthy(A.pushLock("short", 5))
            local shortId = A.locks()[3].id
            clock = 6.1
            sub.locks[shortId] = nil
            eq(A.isLocked(), true)
            eq(#A.locks(), 2)
            eq(sub.locks[shortId], nil)
            truthy(sub.locks[gameId])
            a.enabled = false
            truthy(ownership.drain(a.cleanups))
            eq(sub:count(), 1); truthy(sub.locks[gameId])
            sub:ReleaseLock(gameHandle)
            eq(sub:count(), 0)
        end, function() return clock end)
    end)
end)

test("h36 input: subsystem replacement and unavailable retain handles without foreign release", function()
    local sub1, sub2 = fakeLockSubsystem(), fakeLockSubsystem()
    local current = sub1
    local replacementCalls = 0
    local originalRelease = sub2.ReleaseLock
    function sub2:ReleaseLock(handle)
        replacementCalls = replacementCalls + 1
        return originalRelease(self, handle)
    end
    withGlobals({
        FName = fakeFName,
        FindAllOf = function(cls)
            if cls == "BCS_InputLockSubsystem" and current then return { current } end
            return {}
        end,
        FindFirstOf = function(cls)
            if cls == "BCS_InputLockSubsystem" then return current end
            return nil
        end,
    }, function()
        local clock = 0
        withMonotonicClock(function()
            local m = newInputMod("LockReplace")
            local I = inputMod.forMod(m, {}, {})
            truthy(I.pushLock("replace", 5))
            local id = I.locks()[1].id
            clock = 5.1
            sub1.locks[id] = nil
            current = sub2
            -- Discovery must observe sub2 even though sub1 is still valid; a cached subsystem
            -- would release the expired handle on the old instance and hide replacement.
            eq(#I.locks(), 1); eq(#m.cleanups, 1)
            eq(sub1.releaseCalls, nil); eq(replacementCalls, 0)
            local popped, popErr = I.popLock("replace")
            eq(popped, nil); contains(popErr, "replaced")
            eq(replacementCalls, 0); eq(sub1.releaseCalls, nil)
            eq(#I.locks(), 1); eq(#m.cleanups, 1)
            m.enabled = false
            local drained, drainErr = ownership.drain(m.cleanups)
            eq(drained, false); contains(drainErr, "replaced")
            eq(#I.locks(), 1); eq(#m.cleanups, 1)
            eq(sub2:count(), 0); eq(replacementCalls, 0); eq(sub1.releaseCalls, nil)

            -- Returning to the origin subsystem reconciles the expired handle on the origin.
            current = sub1
            eq(#I.locks(), 0); eq(#m.cleanups, 0)
            eq(sub1.releaseCalls, 1); eq(sub1:count(), 0)

            local m2 = newInputMod("LockUnavailable")
            local J = inputMod.forMod(m2, {}, {})
            truthy(J.pushLock("missing", 5))
            local id2 = J.locks()[1].id
            clock = clock + 5.1
            sub1.locks[id2] = nil
            current = nil
            eq(#J.locks(), 1); eq(#m2.cleanups, 1)
            local jp, jerr = J.popLock("missing")
            eq(jp, nil); contains(jerr, "not available")
            eq(#J.locks(), 1); eq(#m2.cleanups, 1)
            local drainedJ, drainJErr = ownership.drain(m2.cleanups)
            eq(drainedJ, false); contains(drainJErr, "not available")
            eq(#m2.cleanups, 1)
            current = sub1
            eq(#J.locks(), 0); eq(#m2.cleanups, 0)
            eq(sub1:count(), 0)
        end, function() return clock end)
    end)
end)

test("h36 input: registry disable cleanup retains failed release registration for retry", function()
    local Registry = require("core.registry")
    local sub = fakeLockSubsystem()
    local base = T.tmpdir()
    local modsRoot, pakDir = base .. "Mods/", base .. "Paks/"
    local paths = { config = base .. "Loader/config/", state = base .. "Loader/config/state.json",
        savebackup = base .. "Loader/savebackup/" }
    T.write(modsRoot .. "LockDisable/mod.json",
        '{"format":1,"id":"LockDisable","name":"LockDisable","version":"1.0","api":"^1.4.0","lua":"main.lua"}')
    T.write(modsRoot .. "LockDisable/main.lua",
        '__H36REG.facade = Mod.input\n')
    local saved = rawget(_G, "__H36REG")
    _G.__H36REG = {}
    withGlobals(lockGlobals(sub), function()
        local wall = 0
        withMonotonicClock(function()
            local ok, err = pcall(function()
                local R = Registry.new({ modsRoot = modsRoot, pakDir = pakDir, paths = paths })
                R.boot()
                eq(R.get("LockDisable").state, "loaded")
                local I = _G.__H36REG.facade
                truthy(I and I.pushLock and I.pushLock("registry", 5))
                local id = I.locks()[1].id
                sub.failRelease = true
                local disabled = R.setEnabled("LockDisable", false)
                eq(disabled.restartRequired, true)
                eq(R.get("LockDisable").state, "pending_restart")
                contains(R.get("LockDisable").error, "ReleaseLock failed")
                eq(#I.locks(), 1); truthy(sub.locks[id])
                sub.failRelease = false
                -- Same-state disable retries the retained lock release without reactivation.
                local retried = R.setEnabled("LockDisable", false)
                eq(retried.restartRequired, false)
                eq(R.get("LockDisable").state, "disabled")
                eq(#I.locks(), 0); eq(sub.locks[id], nil)
                eq(sub.releaseById[id], 2)
            end)
            if not ok then error(err, 0) end
        end, function() return wall end)
    end)
    _G.__H36REG = saved
end)

test("h36 input: failed expired release keeps unrelated live pop and single-attempt LIFO semantics", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local clock = 0
        withMonotonicClock(function()
            local m = newInputMod("LockPruneIndependence")
            local I = inputMod.forMod(m, {}, {})
            truthy(I.pushLock("A", 5))
            truthy(I.pushLock("B", 30))
            local list = I.locks()
            local idA, idB = list[1].id, list[2].id
            clock = 5.1
            sub.locks[idA] = nil
            sub.releaseFaults = { [idA] = "throw" }

            -- Pruning A fails once, but B is still released once and the failure is observable.
            local popped, popErr = I.popLock("B")
            eq(popped, nil); contains(popErr, "ReleaseLock failed")
            eq(sub.releaseById[idA], 1)
            eq(sub.releaseById[idB], 1)
            eq(sub.locks[idB], nil)
            eq(#m.cleanups, 1, "failed A cleanup remains registered for retry")

            -- A second pop of B does not release B again; A is attempted once in that call.
            local again, againErr = I.popLock("B")
            eq(again, nil); contains(againErr, "ReleaseLock failed")
            eq(sub.releaseById[idA], 2)
            eq(sub.releaseById[idB], 1)
            eq(#m.cleanups, 1)

            -- With the fault cleared, only A's retained cleanup is released once.
            sub.releaseFaults = nil
            local cleared = I.locks()
            eq(type(cleared), "table"); eq(#cleared, 0)
            eq(sub.releaseById[idA], 3)
            eq(#m.cleanups, 0)
            eq(sub:count(), 0)

            -- Same-reason LIFO with a failed expired newer lock: pop releases the active older
            -- lock once and never retries the newer handle twice in the same call.
            truthy(I.pushLock("same", 30))
            truthy(I.pushLock("same", 5))
            local list2 = I.locks()
            local oldId = list2[1].id
            local newId = list2[2].id
            clock = clock + 5.1
            sub.locks[newId] = nil
            sub.releaseFaults = { [newId] = "throw" }
            local ok3, err3 = I.popLock("same")
            eq(ok3, nil); contains(err3, "ReleaseLock failed")
            eq(sub.releaseById[newId], 1, "newer expired lock attempted once in this pop")
            eq(sub.releaseById[oldId], 1, "older active same-reason lock released once")
            eq(sub.locks[oldId], nil)
            eq(#m.cleanups, 1)
            -- Persistent failure never releases the older lock twice or hides it behind retries.
            local ok4, err4 = I.popLock("same")
            eq(ok4, nil); contains(err4, "ReleaseLock failed")
            eq(sub.releaseById[newId], 2)
            eq(sub.releaseById[oldId], 1)
            eq(#m.cleanups, 1)
            -- Clearing the failure reconciles the retained expired lock exactly once.
            sub.releaseFaults = nil
            local done, doneErr = I.popLock("same")
            eq(done, nil); contains(doneErr, "no outstanding lock")
            eq(sub.releaseById[newId], 3)
            eq(#m.cleanups, 0)
            eq(#I.locks(), 0)

            -- Healthy expired entries are all released once and reported as no outstanding lock.
            truthy(I.pushLock("healthy", 5))
            truthy(I.pushLock("healthy", 5))
            local ids = I.locks()
            clock = clock + 5.1
            sub.locks[ids[1].id] = nil; sub.locks[ids[2].id] = nil
            local none, noneErr = I.popLock("healthy")
            eq(none, nil); contains(noneErr, "no outstanding lock")
            eq(sub.releaseById[ids[1].id], 1)
            eq(sub.releaseById[ids[2].id], 1)
            eq(#m.cleanups, 0); eq(sub:count(), 0)
        end, function() return clock end)
    end)
end)

test("h36 input: wrapper identity uses address and refuses stale or same-name replacements", function()
    local base = fakeLockSubsystem()
    local current
    local function wrapper(opts)
        opts = opts or {}
        local w = {}
        function w:IsValid()
            if opts.isValidThrows then error("IsValid failed") end
            if opts.valid == false then return false end
            return true
        end
        function w:GetName() return opts.name or "BCS_InputLockSubsystem" end
        function w:GetFullName() return opts.fullName or "/Engine/Transient.BCS_InputLockSubsystem" end
        function w:GetAddress()
            if opts.addressThrows then error("GetAddress failed") end
            return opts.address
        end
        function w:AcquireLock(owner, reason, seconds) return base:AcquireLock(owner, reason, seconds) end
        function w:ReleaseLock(handle) return base:ReleaseLock(handle) end
        function w:IsInputLocked() return base:IsInputLocked() end
        return w
    end
    withGlobals({
        FName = fakeFName,
        FindAllOf = function(cls)
            if cls == "BCS_InputLockSubsystem" and current then return { current } end
            return {}
        end,
        FindFirstOf = function(cls)
            if cls == "BCS_InputLockSubsystem" then return current end
            return nil
        end,
    }, function()
        local clock = 0
        withMonotonicClock(function()
            -- Distinct wrappers for the same valid address are the same subsystem.
            local sameA = wrapper({ address = 5001, name = "BCS_InputLockSubsystem" })
            local sameB = wrapper({ address = 5001, name = "BCS_InputLockSubsystem" })
            current = sameA
            local m = newInputMod("LockIdentitySame")
            local I = inputMod.forMod(m, {}, {})
            truthy(I.pushLock("same", 5))
            local id = I.locks()[1].id
            clock = 5.1
            base.locks[id] = nil
            current = sameB
            local list = I.locks()
            eq(type(list), "table"); eq(#list, 0)
            eq(base.releaseById[id], 1)
            eq(#m.cleanups, 0)

            -- A different address with an identical full name is a replacement.
            local origin = wrapper({ address = 6001, fullName = "/Engine/Transient.SameName" })
            local foreign = wrapper({ address = 6002, fullName = "/Engine/Transient.SameName" })
            current = origin
            local m2 = newInputMod("LockIdentityName")
            local J = inputMod.forMod(m2, {}, {})
            truthy(J.pushLock("same-name", 5))
            local id2 = J.locks()[1].id
            clock = clock + 5.1
            base.locks[id2] = nil
            current = foreign
            eq(#J.locks(), 1, "same-name replacement must not expire the old origin")
            eq(base.releaseById[id2], nil, "no foreign release on same-name replacement")
            eq(#m2.cleanups, 1)
            -- Returning to the original address releases the expired old handle once.
            current = origin
            local back = J.locks()
            eq(type(back), "table"); eq(#back, 0)
            eq(base.releaseById[id2], 1)
            eq(#m2.cleanups, 0)

            -- Stale origin whose IsValid/GetAddress throws is distinct from the replacement.
            local optsStale = { address = 7001, fullName = "/Engine/Transient.Stale" }
            local stale = wrapper(optsStale)
            local fresh = wrapper({ address = 7002, fullName = "/Engine/Transient.Stale" })
            current = stale
            local m3 = newInputMod("LockIdentityStale")
            local K = inputMod.forMod(m3, {}, {})
            truthy(K.pushLock("stale", 5))
            local id3 = K.locks()[1].id
            clock = clock + 5.1
            base.locks[id3] = nil
            optsStale.isValidThrows = true
            current = fresh
            eq(#K.locks(), 1)
            eq(base.releaseById[id3], nil)
            eq(#m3.cleanups, 1)
            -- A stale GetAddress throw still refuses to guess identity by name.
            optsStale.isValidThrows = false
            optsStale.addressThrows = true
            local refreshed = wrapper({ address = 7001, fullName = "/Engine/Transient.Stale" })
            current = refreshed
            eq(#K.locks(), 1)
            eq(base.releaseById[id3], nil, "stale GetAddress throw must not release on an unproven wrapper")
            eq(#m3.cleanups, 1)
            -- Restoring a readable origin identity releases the expired old handle once.
            optsStale.addressThrows = false
            local final = K.locks()
            eq(type(final), "table"); eq(#final, 0)
            eq(base.releaseById[id3], 1)
            eq(#m3.cleanups, 0)
        end, function() return clock end)
    end)
end)

test("h36 input: invalid wall clocks are unavailable and release failures preserve retry", function()
    local sub = fakeLockSubsystem()
    withGlobals(lockGlobals(sub), function()
        local clock = 0
        withMonotonicClock(function()
            local m = newInputMod("LockClockInvalid")
            local I = inputMod.forMod(m, {}, {})
            local okG, gameHandle = pcall(function() return sub:AcquireLock("gameOwner", "game modal", 60) end)
            truthy(okG and gameHandle ~= nil)
            local gameId = gameHandle.ID
            local invalidValues = { -1, math.huge, -math.huge, 0 / 0, "later", true }
            for _, bad in ipairs(invalidValues) do
                PNDM.monotonicSeconds = function() return bad end
                truthy(I.pushLock("bad-clock", 5))
                local id = I.locks()[1].id
                sub.locks[id] = nil
                -- Missing/invalid clock must not infer individual expiry while aggregate is locked.
                local held, heldErr = I.locks()
                eq(type(held), "table"); eq(#held, 1); eq(heldErr, nil)
                eq(sub.releaseById[id], nil)
                -- Confirmed aggregate native absence retires it without any deadline guess.
                local savedGame = sub.locks[gameId]
                sub.locks[gameId] = nil
                local cleared = I.locks()
                eq(type(cleared), "table"); eq(#cleared, 0)
                eq(sub.releaseById[id], 1)
                eq(#m.cleanups, 0)
                sub.locks[gameId] = savedGame
            end

            -- A throwing clock getter is treated as unavailable too.
            PNDM.monotonicSeconds = function() error("clock unavailable") end
            truthy(I.pushLock("throw-clock", 5))
            local throwId = I.locks()[1].id
            sub.locks[throwId] = nil
            local heldThrow = I.locks()
            eq(type(heldThrow), "table"); eq(#heldThrow, 1)
            local savedGame2 = sub.locks[gameId]
            sub.locks[gameId] = nil
            local clearedThrow = I.locks()
            eq(type(clearedThrow), "table"); eq(#clearedThrow, 0)
            eq(sub.releaseById[throwId], 1)
            sub.locks[gameId] = savedGame2

            -- A normal increasing native clock still reconciles at the post-acquire deadline.
            local validClock = 0
            PNDM.monotonicSeconds = function() return validClock end
            truthy(I.pushLock("valid", 5))
            local validId = I.locks()[1].id
            validClock = 5.1
            sub.locks[validId] = nil
            local validList = I.locks()
            eq(type(validList), "table"); eq(#validList, 0)
            eq(sub.releaseById[validId], 1)
            eq(#m.cleanups, 0)

            -- false+detail, nil+detail and bare false are failures and retain one retryable cleanup;
            -- true without detail is compatibility success; void nil succeeds once.
            local variants = {
                { fault = { result = false, detail = "false release detail" }, text = "false release detail" },
                { fault = { result = nil, detail = "nil release detail" }, text = "nil release detail" },
                { fault = "false", text = "ReleaseLock failed" },
                { fault = { throw = "thrown release failure" }, text = "thrown release failure" },
            }
            local nextClock = validClock
            for _, variant in ipairs(variants) do
                nextClock = nextClock + 5.1
                validClock = nextClock
                truthy(I.pushLock("variant", 5))
                local vId = I.locks()[1].id
                validClock = nextClock + 5.1
                sub.locks[vId] = nil
                sub.releaseFaults = { [vId] = variant.fault }
                local failed, ferr = I.popLock("variant")
                eq(failed, nil); contains(ferr, variant.text)
                eq(sub.releaseById[vId], 1)
                eq(#m.cleanups, 1)
                sub.releaseFaults = nil
                local ok = I.locks()
                eq(type(ok), "table"); eq(#ok, 0)
                eq(sub.releaseById[vId], 2)
                eq(#m.cleanups, 0)
                nextClock = validClock
            end
            -- Compatibility success true without detail and native void nil each release once.
            validClock = validClock + 5.1
            truthy(I.pushLock("compat-true", 5))
            local trueId = I.locks()[1].id
            validClock = validClock + 5.1
            sub.locks[trueId] = nil
            sub.releaseFaults = { [trueId] = { result = true } }
            local trueOk = I.locks()
            eq(type(trueOk), "table"); eq(#trueOk, 0)
            eq(sub.releaseById[trueId], 1)
            eq(#m.cleanups, 0)
        end, function() return clock end)
    end)
end)

test("h36 input: actual Registry.reload releases nested expired and active subject locks and keeps a peer", function()
    local Registry = require("core.registry")
    local sub = fakeLockSubsystem()
    local base = T.tmpdir()
    local modsRoot, pakDir = base .. "Mods/", base .. "Paks/"
    local paths = { config = base .. "Loader/config/", state = base .. "Loader/config/state.json",
        savebackup = base .. "Loader/savebackup/" }
    T.write(modsRoot .. "Subject/mod.json",
        '{"format":1,"id":"Subject","name":"Subject","version":"1.0","api":"^1.4.0","lua":"main.lua"}')
    T.write(modsRoot .. "Subject/main.lua", [[
        __H36RELOAD.loads = (__H36RELOAD.loads or 0) + 1
        __H36RELOAD.facade = Mod.input
        if __H36RELOAD.loads == 1 then
            __H36RELOAD.pushLong = Mod.input.pushLock("subject-long", 30)
            __H36RELOAD.pushShort = Mod.input.pushLock("subject-short", 1)
        end
    ]])
    T.write(modsRoot .. "Peer/mod.json",
        '{"format":1,"id":"Peer","name":"Peer","version":"1.0","api":"^1.4.0","loadStage":"early","lua":"main.lua"}')
    T.write(modsRoot .. "Peer/main.lua", [[
        __H36RELOAD.peerFacade = Mod.input
        __H36RELOAD.peerPush = Mod.input.pushLock("peer-long", 30)
    ]])
    local saved = rawget(_G, "__H36RELOAD")
    _G.__H36RELOAD = {}
    withGlobals(lockGlobals(sub), function()
        local wall = 0
        withMonotonicClock(function()
            local ok, err = pcall(function()
                local R = Registry.new({ modsRoot = modsRoot, pakDir = pakDir, paths = paths })
                R.bootEarly()
                R.boot()
                eq(R.get("Peer").state, "loaded")
                eq(R.get("Subject").state, "loaded")
                eq(_G.__H36RELOAD.loads, 1)
                eq(_G.__H36RELOAD.pushLong, true)
                eq(_G.__H36RELOAD.pushShort, true)
                eq(_G.__H36RELOAD.peerPush, true)
                local locks = _G.__H36RELOAD.facade.locks()
                eq(type(locks), "table"); eq(#locks, 2)
                local longId, shortId = locks[1].id, locks[2].id
                eq(#_G.__H36RELOAD.peerFacade.locks(), 1)
                local peerId = _G.__H36RELOAD.peerFacade.locks()[1].id

                -- Expire the nested short lock natively while the long subject lock and peer survive.
                wall = 1.2
                sub.locks[shortId] = nil
                eq(sub:count(), 2)

                local res = R.reload()
                eq(res.ok, true, tostring(res.reason))
                eq(res.status, "reloaded")
                eq(res.restartRequired, false)
                eq(res.reloaded, 1)
                eq(res.mods[1], "Subject")
                -- Old short expired and old active long each released once; peer untouched.
                eq(sub.releaseById[shortId], 1)
                eq(sub.releaseById[longId], 1)
                eq(sub.locks[longId], nil)
                eq(sub.locks[peerId], peerId and sub.locks[peerId] or nil)
                eq(sub.locks[peerId] ~= nil, true)
                -- New activation of the reloaded subject has no locked entries of its own.
                eq(_G.__H36RELOAD.loads, 2)
                local afterLocks = _G.__H36RELOAD.facade.locks()
                eq(type(afterLocks), "table"); eq(#afterLocks, 0)
                eq(sub.releaseById[longId], 1)
                -- Release the peer before the old 30s timeout; an old long leak would stay locked.
                truthy(_G.__H36RELOAD.peerFacade.popLock("peer-long"))
                eq(sub.releaseById[peerId], 1)
                local finalLocks = _G.__H36RELOAD.facade.locks()
                eq(type(finalLocks), "table"); eq(#finalLocks, 0)
                local locked, lockedErr = _G.__H36RELOAD.facade.isLocked()
                eq(locked, false); eq(lockedErr, nil)
                eq(sub:count(), 0)
                eq(wall < 30, true)
            end)
            if not ok then error(err, 0) end
        end, function() return wall end)
    end)
    if saved == nil then _G.__H36RELOAD = nil else _G.__H36RELOAD = saved end
end)

---------------------------------------------------------------------------------------------------
-- Mod.game.settings
---------------------------------------------------------------------------------------------------
local function enumTable(map)
    local t = {}
    for name, value in pairs(map) do t[name] = value; t[value] = name end
    return t
end

local function fakeSettingsEngine()
    local eng = {
        special = true, fov = 80, move = 100,
        volumes = { Master = 100, BGM = 90, SE = 80, Voice = 70 },
        langIndex = 0, needsSelect = false, defaultCulture = "en", culture = "en",
        failSpecial = false, failCulture = false,
    }
    local sub = {}
    function sub:IsValid() return true end
    function sub:GetName() return "BCS_UserSettingsSubsystem" end
    function sub:GetFullName() return "/Engine/Transient.BCS_UserSettingsSubsystem" end
    function sub:GetSavedSoundVolumes()
        local v = eng.volumes
        return { Master = v.Master, BGM = v.BGM, SE = v.SE, Voice = v.Voice }
    end
    function sub:GetCurrentLanguageIndex() return eng.langIndex end
    function sub:NeedsFirstLanguageSelect() return eng.needsSelect end
    function sub:GetDefaultCulture() return eng.defaultCulture end
    local gs = {}
    function gs:IsValid() return true end
    function gs:GetName() return "BCS_GameUserSettings" end
    function gs:GetFullName() return "/Engine/Transient.BCS_GameUserSettings" end
    function gs:IsSpecialScreenEffectEnabled()
        if eng.failSpecial then error("special read failed") end
        return eng.special
    end
    function gs:GetSearchFieldOfView() return eng.fov end
    function gs:GetSearchMoveSpeedPercent() return eng.move end
    local lib = {}
    function lib:IsValid() return true end
    function lib:GetName() return "KismetInternationalizationLibrary" end
    function lib:GetCurrentLanguage()
        if eng.failCulture then error("culture read failed") end
        return eng.culture
    end
    eng.sub, eng.gs, eng.lib = sub, gs, lib
    eng.globals = {
        FindAllOf = function(cls)
            if cls == "BCS_UserSettingsSubsystem" then return { sub } end
            if cls == "BCS_GameUserSettings" then return { gs } end
            return {}
        end,
        FindFirstOf = function(cls)
            if cls == "BCS_UserSettingsSubsystem" then return sub end
            if cls == "BCS_GameUserSettings" then return gs end
            return nil
        end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__KismetInternationalizationLibrary" then return lib end
            if path == "/Script/Bacchus.Default__BCS_GameUserSettings" then return gs end
            return nil
        end,
    }
    local timer = { queue = {}, seq = 0 }
    function timer.after(ms, fn)
        timer.seq = timer.seq + 1
        local handle = { ms = ms, fn = fn, active = true, id = timer.seq }
        function handle:cancel() self.active = false end
        timer.queue[#timer.queue + 1] = handle
        return handle
    end
    function timer.pump()
        local q = timer.queue
        timer.queue = {}
        for _, h in ipairs(q) do if h.active then h.fn() end end
    end
    eng.timer = timer
    eng.Mod = { timer = timer }
    return eng
end

test("h06 settings: native readback and convenience getters", function()
    local eng = fakeSettingsEngine()
    local m = newInputMod("SetA")
    withGlobals(eng.globals, function()
        local S = settingsMod.forMod(m, {}, eng.Mod)
        local snap, err = S.get()
        truthy(snap, tostring(err))
        eq(snap.specialEffects, true); eq(snap.fov, 80); eq(snap.moveSpeed, 100)
        eq(snap.volumes.master, 100); eq(snap.volumes.bgm, 90)
        eq(snap.volumes.se, 80); eq(snap.volumes.voice, 70)
        eq(snap.language.index, 0); eq(snap.language.needsSelect, false)
        eq(snap.language.defaultCulture, "en"); eq(snap.language.engineCulture, "en")
        eq(S.specialEffects(), true); eq(S.fov(), 80); eq(S.moveSpeed(), 100)
        local audio = S.audio(); eq(audio.master, 100); eq(audio.voice, 70)
        local lang = S.language(); eq(lang.index, 0); eq(lang.engineCulture, "en")
        -- readback follows the live values instead of caching
        eng.special = false; eng.fov = 95; eng.move = 115; eng.volumes.BGM = 55
        eq(S.specialEffects(), false); eq(S.fov(), 95); eq(S.moveSpeed(), 115)
        eq(S.audio().bgm, 55)
    end)
end)

test("h06 settings: change events, multiple listeners, errors and teardown", function()
    local eng = fakeSettingsEngine()
    local m = newInputMod("SetB")
    withGlobals(eng.globals, function()
        local S = settingsMod.forMod(m, {}, eng.Mod)
        local events, errors = {}, 0
        local off1 = assert(S.onChange(function(key, new, old)
            events[#events + 1] = { key = key, new = new, old = old }
        end))
        local off2 = assert(S.onChange(function() errors = errors + 1; error("handler boom") end))
        eq(#eng.timer.queue, 1)
        eng.timer.pump() -- baseline snapshot
        eq(#events, 0); eq(errors, 0)
        eng.special = false; eng.fov = 85; eng.move = 110
        eng.volumes.Master = 75; eng.langIndex = 2; eng.culture = "fr"
        eng.timer.pump()
        eq(#events, 6); eq(errors, 6)
        eq(events[1].key, "specialEffects"); eq(events[1].old, true); eq(events[1].new, false)
        eq(events[2].key, "fov"); eq(events[2].new, 85)
        eq(events[3].key, "moveSpeed"); eq(events[3].new, 110)
        eq(events[4].key, "volume.master"); eq(events[4].new, 75)
        eq(events[5].key, "language.index"); eq(events[5].new, 2)
        eq(events[6].key, "language.engineCulture"); eq(events[6].new, "fr")
        truthy(logged("change handler failed"))
        -- no changes means no events, but polling continues
        eng.timer.pump(); eq(#events, 6)
        truthy(off1()); truthy(off1())
        -- removing the first listener keeps polling for the second
        eng.special = true; eng.timer.pump()
        eq(errors, 7); eq(#events, 6)
        -- removing the last listener cancels the pending timer and stops polling
        truthy(off2())
        eq(eng.timer.queue[1].active, false)
        eng.timer.pump()
        events = {}; errors = 0
        eng.fov = 70; eng.special = false
        eq(#events, 0); eq(errors, 0)
        -- automatic cleanup removes a live listener and its timer
        local off3 = assert(S.onChange(function(key, new) events[#events + 1] = key end))
        eng.timer.pump()
        m.enabled = false
        truthy(ownership.drain(m.cleanups))
        truthy(eng.timer.queue[1] ~= nil and eng.timer.queue[1].active == false)
        eng.fov = 90
        eq(#events, 0)
        truthy(off3())
        -- disabled mod cannot subscribe
        local bad, err = S.onChange(function() end)
        eq(bad, nil); contains(err, "mod is disabled")
    end)
end)

test("h06 settings: missing subsystem or getter errors never fall back to defaults", function()
    local eng = fakeSettingsEngine()
    local m = newInputMod("SetErr")
    withGlobals(eng.globals, function()
        local S = settingsMod.forMod(m, {}, eng.Mod)
        eng.failSpecial = true
        local snap, err = S.get()
        eq(snap, nil); contains(err, "IsSpecialScreenEffectEnabled")
        eq(S.specialEffects(), nil)
        eng.failSpecial = false
        eng.fov = 80.5
        snap, err = S.get()
        eq(snap, nil); contains(err, "non-integer")
        eng.fov = 80
        eng.volumes.SE = nil
        snap, err = S.audio()
        eq(snap, nil); contains(err, "GetSavedSoundVolumes")
        eng.volumes.SE = 80
        eng.failCulture = true
        local lang = S.language()
        eq(lang.engineCulture, nil); eq(lang.index, 0)
        eng.failCulture = false
    end)
    withGlobals({ FindAllOf = function() return {} end, FindFirstOf = function() return nil end,
        StaticFindObject = function() return nil end }, function()
        local m2 = newInputMod("SetMissing")
        local S = settingsMod.forMod(m2, {}, { timer = { after = function()
            return { cancel = function() end }
        end } })
        local snap, err = S.get()
        eq(snap, nil); contains(err, "BCS_UserSettingsSubsystem")
        snap, err = S.fov()
        eq(snap, nil); contains(err, "BCS_GameUserSettings")
        local off, oerr = S.onChange(function() end)
        truthy(off, tostring(oerr))
    end)
end)

---------------------------------------------------------------------------------------------------
-- Mod.ui.focus and Mod.ui.buttonGuide
---------------------------------------------------------------------------------------------------
local function fakeFocusWorld()
    local world = { focused = nil, events = {} }
    local function mkWidget(name, opts)
        opts = opts or {}
        local w = { name = name, valid = opts.valid ~= false, address = opts.address or (100 + #world.events) }
        function w:IsValid() return self.valid end
        function w:GetName() return self.name end
        function w:GetFullName() return "/Engine/Transient." .. self.name end
        function w:GetAddress() return self.address end
        function w:HasKeyboardFocus() return world.focused == self end
        function w:HasAnyUserFocus() return world.focused == self end
        if not opts.noMethods then
            function w:SetUserFocus(pc)
                if opts.failFocus then error("SetUserFocus denied") end
                if self.valid then world.focused = self end
            end
            function w:SetKeyboardFocus()
                if opts.failFocus then error("SetKeyboardFocus denied") end
                if self.valid then world.focused = self end
            end
            function w:SetFocus()
                if opts.failFocus then error("SetFocus denied") end
                if self.valid then world.focused = self end
            end
        end
        return w
    end
    local pc = { IsValid = function() return true end, GetName = function() return "PlayerController" end,
        GetFullName = function() return "/Game/Map.BP_PlayerController_C_1" end,
        GetAddress = function() return 50 end }
    local initial = mkWidget("Button_NewGame", { address = 101 })
    local target = mkWidget("Button_Options", { address = 102 })
    local target2 = mkWidget("Button_Credits", { address = 103 })
    world.focused = initial
    local activeWidget = { name = "WB_Title_C", valid = true, address = 200,
        IsValid = function(self) return self.valid end, GetName = function(self) return self.name end,
        GetFullName = function(self) return "/Engine/Transient." .. self.name end,
        GetAddress = function(self) return self.address end }
    setmetatable(activeWidget, { __index = function(_, key)
        if key == "CurrentComponent" then return world.focused end
        return nil
    end })
    local nav = { IsValid = function() return true end, GetName = function() return "UINavPCComponent" end,
        GetFullName = function() return "/Game/Map.BP_PlayerController_C_1.UINavPC" end,
        GetAddress = function() return 60 end, activeWidget = activeWidget, pc = pc,
        IsWidgetActive = function(_, w) return w == activeWidget end,
        GetPC = function() return pc end, PC = pc }
    function nav:GetActiveWidget() return self.activeWidget end
    function nav:GetActiveSubWidget() return self.activeWidget end
    function nav:NavigateInDirection(direction, index)
        world.events[#world.events + 1] = { kind = "navigate", direction = direction, index = index }
    end
    function nav:SimulateSelect() world.events[#world.events + 1] = { kind = "select" } end
    function nav:SimulateReturn() world.events[#world.events + 1] = { kind = "back" } end
    local wbl = { IsValid = function() return true end, GetName = function() return "WidgetBlueprintLibrary" end }
    function wbl:SetFocusToGameViewport()
        world.focused = nil
        world.events[#world.events + 1] = { kind = "viewport" }
    end
    local lib = { IsValid = function() return true end, GetName = function() return "BCS_ButtonGuideLibrary" end,
        lastText = nil, lastFamilyText = nil }
    function lib:GetButtonGuideText(ctx, action)
        self.lastText = { ctx = ctx, action = action }
        local texts = { [0] = "menu", [1] = "confirm", [2] = "select", [3] = "interact", [4] = "WASD", [5] = "back" }
        return { ToString = function() return texts[action] or "" end }
    end
    function lib:GetButtonGuideTextForFamily(action, family)
        self.lastFamilyText = { action = action, family = family }
        return "family:" .. tostring(family) .. ":" .. tostring(action)
    end
    function lib:GetCurrentDeviceFamily(ctx) self.lastFamilyCtx = ctx; return 0 end
    function lib:MakeMoveKeysGlyph(preset) self.lastPreset = preset; return "WASD" end
    local glyph = { IsValid = function() return true end, GetName = function() return "BCS_ButtonGuideGlyph" end,
        action = nil, refreshed = 0, failRefresh = false }
    function glyph:SetAction(v) self.action = v end
    function glyph:RefreshGlyph()
        if self.failRefresh then error("refresh failed") end
        self.refreshed = self.refreshed + 1
    end
    world.nav, world.pc, world.activeWidget, world.initial, world.target, world.target2 =
        nav, pc, activeWidget, initial, target, target2
    world.wbl, world.lib, world.glyph = wbl, lib, glyph
    world.mkWidget = mkWidget
    world.enums = {
        EUINavigation = enumTable({ Left = 0, Right = 1, Up = 2, Down = 3, Next = 4, Previous = 5 }),
        EBCS_ButtonGuideAction = enumTable({ Menu = 0, Confirm = 1, Select = 2, Interact = 3, Move = 4, Back = 5 }),
        EBCS_ButtonGuideDeviceFamily = enumTable({ Keyboard = 0, Xbox = 1, PlayStation = 2, Switch = 3 }),
    }
    world.globals = {
        FName = fakeFName,
        GetEnum = function(name)
            if world.enums[name] then return world.enums[name] end
            return nil, "unknown enum '" .. tostring(name) .. "'"
        end,
        FindAllOf = function(cls)
            if cls == "UINavPCComponent" and world.nav then return { world.nav } end
            if cls == "UINavWidget" and world.activeWidget then return { world.activeWidget } end
            if cls == "PlayerController" and world.pc then return { world.pc } end
            if cls == "UserWidget" then return {} end
            return {}
        end,
        FindFirstOf = function(cls)
            if cls == "UINavPCComponent" then return world.nav end
            if cls == "UINavWidget" then return world.activeWidget end
            if cls == "PlayerController" then return world.pc end
            return nil
        end,
        StaticFindObject = function(path)
            if path == "/Script/UMG.Default__WidgetBlueprintLibrary" then return world.wbl end
            if path == "/Script/Bacchus.Default__BCS_ButtonGuideLibrary" then return world.lib end
            return nil
        end,
    }
    return world
end

test("h06 focus: get, push, explicit restore, nesting and automatic disable", function()
    local world = fakeFocusWorld()
    local m = newInputMod("FocusA")
    withGlobals(world.globals, function()
        local ui = uiFocusMod.forMod(m, {}, {})
        local F = ui.focus
        eq(F.get(), world.initial)
        local h1, err = F.push(world.target)
        truthy(h1, tostring(err))
        eq(F.get(), world.target); eq(h1.widget, world.target); eq(h1.previous, world.initial)
        eq(h1:isActive(), true)
        local h2 = assert(F.push(world.target2))
        eq(F.get(), world.target2); eq(h2.previous, world.target)
        -- restoring the older push while the newer one is active does not steal focus
        truthy(h1:restore()); eq(F.get(), world.target2); eq(h1:isActive(), false)
        truthy(h1:restore())
        truthy(h2:restore()); eq(F.get(), world.initial); eq(h2:isActive(), false)
        eq(#m.cleanups, 0)
        -- automatic cleanup restores the prior focus of the outstanding push
        local h3 = assert(F.push(world.target))
        eq(#m.cleanups, 1)
        m.enabled = false
        truthy(ownership.drain(m.cleanups))
        eq(F.get(), world.initial); eq(h3:isActive(), false)
        truthy(h3:restore())
        -- nested auto-cleanup unwinds newest first: target2 -> target -> initial
        m.enabled = true
        local h4 = assert(F.push(world.target))
        local h5 = assert(F.push(world.target2))
        m.enabled = false
        truthy(ownership.drain(m.cleanups))
        eq(F.get(), world.initial); eq(h4:isActive(), false); eq(h5:isActive(), false)
    end)
end)

test("h06 focus: invalid widgets, failed focus, destroyed prior and viewport fallback", function()
    local world = fakeFocusWorld()
    local m = newInputMod("FocusErr")
    withGlobals(world.globals, function()
        local F = uiFocusMod.forMod(m, {}, {}).focus
        local v, err = F.push(nil); eq(v, nil); contains(err, "valid UObject")
        local dead = world.mkWidget("Dead", { valid = false, address = 150 })
        v, err = F.push(dead); eq(v, nil); contains(err, "valid UObject")
        local stubborn = world.mkWidget("Stubborn", { failFocus = true, address = 151 })
        v, err = F.push(stubborn)
        eq(v, nil); contains(err, "SetUserFocus")
        eq(F.get(), world.initial); eq(#m.cleanups, 0)
        m.enabled = false
        v, err = F.push(world.target); eq(v, nil); contains(err, "mod is disabled")
        m.enabled = true
        -- destroyed previous widget returns focus to the game viewport instead
        local h = assert(F.push(world.target))
        world.initial.valid = false
        truthy(h:restore())
        eq(world.focused, nil); eq(F.get(), world.activeWidget)
        -- without the viewport library an invalid previous target reports failure
        world.initial.valid = true
        world.focused = world.initial
        local h2 = assert(F.push(world.target))
        world.initial.valid = false
        world.wbl = nil
        local restored, rerr = h2:restore()
        eq(restored, false); contains(rerr, "WidgetBlueprintLibrary")
    end)
end)

test("h06 focus: custom panel host is made focusable and pushed", function()
    local world = fakeFocusWorld()
    local m = newInputMod("FocusHost")
    withGlobals(world.globals, function()
        local host = world.mkWidget("PNDM_UIPanel", { address = 160 })
        host.bIsFocusable = false
        function host:SetUserFocus(pc)
            if self.bIsFocusable ~= true then return end
            world.focused = self
        end
        function host:SetKeyboardFocus()
            if self.bIsFocusable ~= true then return end
            world.focused = self
        end
        function host:SetFocus()
            if self.bIsFocusable ~= true then return end
            world.focused = self
        end
        local F = uiFocusMod.forMod(m, {}, {}).focus
        local h = assert(F.push(host))
        eq(host.bIsFocusable, true)
        eq(F.get(), host)
        truthy(h:restore())
        eq(F.get(), world.initial)
    end)
end)

test("h06 focus: navigation helpers and two owners", function()
    local world = fakeFocusWorld()
    local a, b = newInputMod("FocusNavA"), newInputMod("FocusNavB")
    withGlobals(world.globals, function()
        local FA = uiFocusMod.forMod(a, {}, {}).focus
        local FB = uiFocusMod.forMod(b, {}, {}).focus
        truthy(FA.navigate("Down"))
        truthy(FA.navigate("left")) -- case-insensitive enum entry
        truthy(FA.navigate(1))
        eq(world.events[1].direction, 3); eq(world.events[2].direction, 0); eq(world.events[3].direction, 1)
        truthy(FA.select()); truthy(FA.back())
        eq(world.events[4].kind, "select"); eq(world.events[5].kind, "back")
        local v, err = FA.navigate("Sideways"); eq(v, nil); contains(err, "unknown EUINavigation")
        truthy(FA.navigate(999)) -- numeric enum values are passed through
        -- two mods pushing focus: disabling the older owner does not steal focus from the newer
        local hA = assert(FA.push(world.target))
        local hB = assert(FB.push(world.target2))
        eq(FA.get(), world.target2)
        a.enabled = false
        truthy(ownership.drain(a.cleanups))
        eq(FA.get(), world.target2); eq(hA:isActive(), false); eq(hB:isActive(), true)
        b.enabled = false
        truthy(ownership.drain(b.cleanups))
        eq(FA.get(), world.initial); eq(hB:isActive(), false)
    end)
    withGlobals({ FindAllOf = function() return {} end, FindFirstOf = function() return nil end,
        StaticFindObject = function() return nil end, GetEnum = world.globals.GetEnum }, function()
        local F = uiFocusMod.forMod(newInputMod("FocusMissing"), {}, {}).focus
        local v, err = F.navigate("Down"); eq(v, nil); contains(err, "UINavPCComponent")
        v, err = F.select(); eq(v, nil); contains(err, "UINavPCComponent")
        v, err = F.back(); eq(v, nil); contains(err, "UINavPCComponent")
        eq(F.get(), nil)
    end)
end)

test("h06 buttonGuide: text, family, moveKeys and glyph setAction", function()
    local world = fakeFocusWorld()
    local m = newInputMod("GuideA")
    withGlobals(world.globals, function()
        local B = uiFocusMod.forMod(m, {}, {}).buttonGuide
        eq(B.text("Select"), "select")
        eq(world.lib.lastText.action, 2); eq(world.lib.lastText.ctx, world.pc)
        eq(B.text(4), "WASD")
        eq(B.text("Confirm", "Xbox"), "family:1:1")
        eq(world.lib.lastFamilyText.family, 1)
        local v, err = B.text("Nope"); eq(v, nil); contains(err, "unknown EBCS_ButtonGuideAction")
        v, err = B.text("Select", "Atari"); eq(v, nil); contains(err, "unknown EBCS_ButtonGuideDeviceFamily")
        local fam = assert(B.family())
        eq(fam.name, "Keyboard"); eq(fam.value, 0); eq(world.lib.lastFamilyCtx, world.pc)
        eq(B.moveKeys("Default"), "WASD"); eq(tostring(world.lib.lastPreset), "Default")
        v, err = B.moveKeys("  "); eq(v, nil); contains(err, "presetId")
        truthy(B.setAction(world.glyph, "Confirm"))
        eq(world.glyph.action, 1); eq(world.glyph.refreshed, 1)
        v, err = B.setAction(nil, "Confirm"); eq(v, nil); contains(err, "valid UObject")
        v, err = B.setAction(world.glyph, "Nope"); eq(v, nil); contains(err, "unknown EBCS_ButtonGuideAction")
        world.glyph.failRefresh = true
        v, err = B.setAction(world.glyph, "Select"); eq(v, nil); contains(err, "refresh failed")
    end)
    withGlobals({ FindAllOf = function() return {} end, FindFirstOf = function() return nil end,
        StaticFindObject = function() return nil end, GetEnum = world.globals.GetEnum, FName = fakeFName }, function()
        local B = uiFocusMod.forMod(newInputMod("GuideMissing"), {}, {}).buttonGuide
        local v, err = B.text("Select"); eq(v, nil); contains(err, "BCS_ButtonGuideLibrary")
        v, err = B.family(); eq(v, nil); contains(err, "BCS_ButtonGuideLibrary")
        v, err = B.moveKeys("Default"); eq(v, nil); contains(err, "BCS_ButtonGuideLibrary")
    end)
end)

---------------------------------------------------------------------------------------------------
-- Mod.achievements
---------------------------------------------------------------------------------------------------
local function fakeHookEngine()
    local eng = { nextId = 0, hooks = {}, originals = {}, failPath = nil, failUnregister = false }
    function eng.register(path, pre, post)
        if eng.failPath == path then error("hook registration rejected") end
        eng.nextId = eng.nextId + 1
        local id = eng.nextId
        eng.hooks[id] = { path = path, pre = pre, post = post, active = true }
        return id, 0
    end
    function eng.unregister(id)
        if eng.failUnregister then return false end
        local h = eng.hooks[id]
        if not h or not h.active then return false end
        h.active = false
        return true
    end
    function eng.fire(path, ...)
        local args = table.pack(...)
        local skipped = false
        -- snapshot ids so a hook can unregister during dispatch
        local ids = {}
        for id in pairs(eng.hooks) do ids[#ids + 1] = id end
        for _, id in ipairs(ids) do
            local h = eng.hooks[id]
            if h.active and h.path == path and h.pre then
                local ctx = { skipped = false }
                function ctx:skip() self.skipped = true end
                h.pre(nil, table.unpack(args, 1, args.n), ctx)
                if ctx.skipped then skipped = true end
            end
        end
        if not skipped then eng.originals[path] = (eng.originals[path] or 0) + 1 end
        return skipped
    end
    function eng.active()
        local n = 0
        for _, h in pairs(eng.hooks) do if h.active then n = n + 1 end end
        return n
    end
    eng.globals = { RegisterHook = eng.register, UnregisterHook = eng.unregister }
    return eng
end

local ACH_PATHS = {
    Unlock = "/Script/Bacchus.BCS_AchievementSubsystem:Unlock",
    AddStat = "/Script/Bacchus.BCS_AchievementSubsystem:AddStat",
    SetStatMax = "/Script/Bacchus.BCS_AchievementSubsystem:SetStatMax",
}

test("h06 achievements: suppression blocks native boundary and explicit restore uninstalls", function()
    local eng = fakeHookEngine()
    local m = newInputMod("AchA")
    withGlobals(eng.globals, function()
        local A = achMod.forMod(m, {}, {})
        eq(A.isSuppressed(), false); eq(A.status().hooks, 0)
        -- unguarded calls pass through
        eq(eng.fire(ACH_PATHS.Unlock, "FAKE"), false); eq(eng.originals[ACH_PATHS.Unlock], 1)
        eq(A.status().seen, 0); eq(A.status().blocked, 0)
        truthy(A.suppress("sandbox"))
        eq(A.isSuppressed(), true); eq(eng.active(), 3); eq(A.status().hooks, 3)
        eq(eng.fire(ACH_PATHS.Unlock, "FAKE"), true)
        eq(eng.fire(ACH_PATHS.AddStat, "FAKE", 5), true)
        eq(eng.fire(ACH_PATHS.SetStatMax, "FAKE", 10), true)
        eq(eng.originals[ACH_PATHS.Unlock], 1)
        eq(eng.originals[ACH_PATHS.AddStat], nil)
        eq(eng.originals[ACH_PATHS.SetStatMax], nil)
        eq(A.status().seen, 3); eq(A.status().blocked, 3)
        local list = A.suppressions(); eq(#list, 1); eq(list[1].mod, "AchA"); eq(list[1].reason, "sandbox")
        truthy(A.restore("sandbox"))
        eq(A.isSuppressed(), false); eq(eng.active(), 0); eq(A.status().hooks, 0)
        eq(eng.fire(ACH_PATHS.Unlock, "FAKE"), false)
        eq(eng.originals[ACH_PATHS.Unlock], 2)
        eq(A.status().seen, 3); eq(A.status().blocked, 3)
        local v, err = A.restore("sandbox"); eq(v, nil); contains(err, "no active suppression")
        eq(#m.cleanups, 0)
    end)
end)

test("h06 achievements: owners, nested suppressions, reasons and automatic disable", function()
    local eng = fakeHookEngine()
    withGlobals(eng.globals, function()
        local a, b = newInputMod("AchOwnerA"), newInputMod("AchOwnerB")
        local A, B = achMod.forMod(a, {}, {}), achMod.forMod(b, {}, {})
        truthy(A.suppress("one")); truthy(A.suppress("one"))
        truthy(A.suppress("two")); truthy(B.suppress("one"))
        eq(#A.suppressions(), 4); eq(eng.active(), 3)
        -- restore A's most recent suppression regardless of reason: its "two"
        truthy(A.restore())
        eq(#A.suppressions(), 3); eq(A.suppressions()[2].mod, "AchOwnerA")
        eq(A.suppressions()[2].reason, "one"); eq(A.suppressions()[3].mod, "AchOwnerB")
        local n, nerr = A.restore("two"); eq(n, nil); contains(nerr, "no active suppression with reason 'two'")
        -- restoring by reason pops one nested "one"; A's older "one" and B's "one" remain
        truthy(A.restore("one"))
        eq(#A.suppressions(), 2); eq(A.isSuppressed(), true)
        -- A pops its last "one"; B's same-reason suppression stays active and blocks
        truthy(A.restore("one"))
        eq(#A.suppressions(), 1); eq(A.suppressions()[1].mod, "AchOwnerB")
        eq(A.suppressions()[1].reason, "one")
        local none, noneErr = A.restore("one"); eq(none, nil); contains(noneErr, "no active suppression")
        eq(eng.fire(ACH_PATHS.Unlock, "FAKE"), true)
        -- both suppress again; disabling the newer owner (B) leaves A active and hooked
        truthy(A.suppress("keep")); truthy(B.suppress("drop"))
        eq(eng.active(), 3)
        b.enabled = false
        truthy(ownership.drain(b.cleanups))
        eq(#B.suppressions(), 1); eq(A.isSuppressed(), true); eq(eng.active(), 3)
        eq(eng.fire(ACH_PATHS.AddStat, "FAKE", 1), true)
        -- disabled mod cannot suppress
        local v, err = B.suppress(); eq(v, nil); contains(err, "mod is disabled")
        b.enabled = true
        local again, againErr = B.restore(); eq(again, nil); contains(againErr, "no active suppression")
        -- disabling A removes the last suppression and uninstalls the guard hooks
        a.enabled = false
        truthy(ownership.drain(a.cleanups))
        eq(A.isSuppressed(), false); eq(eng.active(), 0)
        eq(eng.fire(ACH_PATHS.Unlock, "FAKE"), false)
        eq(eng.originals[ACH_PATHS.Unlock], 1)
    end)
end)

test("h06 achievements: validation, hook failure rollback and unregister failure", function()
    local eng = fakeHookEngine()
    local m = newInputMod("AchErr")
    withGlobals(eng.globals, function()
        local A = achMod.forMod(m, {}, {})
        local v, err = A.suppress(5); eq(v, nil); contains(err, "reason")
        v, err = A.suppress(string.rep("x", 129)); eq(v, nil); contains(err, "128")
        eq(eng.active(), 0)
        -- failure on the second path rolls back the first registration
        eng.failPath = ACH_PATHS.AddStat
        v, err = A.suppress("sandbox"); eq(v, nil); contains(err, "AddStat")
        eq(eng.active(), 0); eq(#A.suppressions(), 0); eq(A.isSuppressed(), false)
        eng.failPath = nil
        truthy(A.suppress("sandbox")); eq(eng.active(), 3)
        -- unregister failure is reported, and the last suppression removal fails honestly
        eng.failUnregister = true
        v, err = A.restore("sandbox"); eq(v, nil); contains(err, "restore")
        eq(A.isSuppressed(), false); eq(#A.suppressions(), 0)
        -- hooks still installed, but with no suppressions they pass calls through
        eq(eng.fire(ACH_PATHS.Unlock, "FAKE"), false)
        eq(eng.originals[ACH_PATHS.Unlock], 1)
        eng.failUnregister = false
        truthy(A.suppress("again"))
        truthy(A.restore("again")); eq(eng.active(), 0)
    end)
end)

---------------------------------------------------------------------------------------------------
-- modenv wiring
---------------------------------------------------------------------------------------------------
test("h06 integration: modenv attaches input locks, settings, focus/guide and achievements", function()
    local record = {
        id = "H06Wire", name = "H06 Wire", version = "1", dir = T.tmpdir(), enabled = true,
        dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
    }
    local _, Mod = modenv.create(record, {
        fs = fs, getSetting = function() end, setSetting = function() return true end,
    })
    eq(type(Mod.input.pushLock), "function"); eq(type(Mod.input.popLock), "function")
    eq(type(Mod.input.isLocked), "function"); eq(type(Mod.input.locks), "function")
    truthy(Mod.game and Mod.game.settings ~= nil)
    for _, name in ipairs({ "get", "specialEffects", "fov", "moveSpeed", "audio", "language", "onChange" }) do
        eq(type(Mod.game.settings[name]), "function", "settings." .. name)
    end
    truthy(Mod.ui and Mod.ui.focus ~= nil and Mod.ui.buttonGuide ~= nil)
    for _, name in ipairs({ "get", "push", "navigate", "select", "back" }) do
        eq(type(Mod.ui.focus[name]), "function", "focus." .. name)
    end
    for _, name in ipairs({ "text", "family", "moveKeys", "setAction" }) do
        eq(type(Mod.ui.buttonGuide[name]), "function", "buttonGuide." .. name)
    end
    truthy(Mod.achievements ~= nil)
    for _, name in ipairs({ "suppress", "restore", "isSuppressed", "suppressions", "status" }) do
        eq(type(Mod.achievements[name]), "function", "achievements." .. name)
    end
end)
