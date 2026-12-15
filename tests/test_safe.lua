-- Mod.safe unit tests: B2 lifetime validation, diagnostics, and automatic teardown.
local modenv = require("core.modenv")
local ownership = require("core.ownership")
local fs = require("core.fs")
local test, eq, truthy, falsy, contains = T.test, T.eq, T.truthy, T.falsy, T.contains

local function newMod(id, shared)
    local m = {
        id = id,
        name = id,
        version = "1",
        dir = T.tmpdir(),
        handlers = { config = {}, title = {} },
        dependencies = {},
        enabled = true,
    }
    local _, Mod = modenv.create(m, {
        fs = fs,
        getSetting = function() end,
        setSetting = function() end,
        shared = shared,
    })
    return Mod, m
end

local function makeMockObject(opts)
    opts = opts or {}
    local valid = opts.valid ~= false
    local className = opts.className or "MockClass"
    local fullName = opts.fullName or (className .. " /Game/Test." .. className .. "_0")
    local throwStale = opts.throwStale == true
    local obj = {
        Value = opts.value or 10,
        Nested = { Scale = opts.scale or 1.0 },
    }
    function obj:IsValid()
        if throwStale then error("stale UObject reference") end
        return valid
    end
    function obj:GetFullName()
        if throwStale then error("stale UObject reference") end
        return fullName
    end
    function obj:GetClass()
        if throwStale then error("stale UObject reference") end
        return {
            GetFName = function()
                return { ToString = function() return className end }
            end,
        }
    end
    function obj:_setValid(v) valid = v end
    function obj:_setThrowStale(v) throwStale = v end
    function obj:_setClassName(c) className = c end
    return obj
end

test("safe.weakRef: rejects nil, primitives, and invalid/stale objects", function()
    local Mod = newMod("SafeWeakReject")

    local r1, e1 = Mod.safe.weakRef(nil, "nil-test")
    eq(r1, nil)
    contains(e1, "invalid or stale UObject")
    contains(e1, "nil-test")

    local r2, e2 = Mod.safe.weakRef(42)
    eq(r2, nil)
    contains(e2, "invalid or stale UObject")

    local invalidObj = makeMockObject({ valid = false })
    local r3, e3 = Mod.safe.weakRef(invalidObj)
    eq(r3, nil)
    contains(e3, "invalid or stale UObject")

    local staleObj = makeMockObject({ throwStale = true })
    local r4, e4 = Mod.safe.weakRef(staleObj)
    eq(r4, nil)
    contains(e4, "invalid or stale UObject")
end)

test("safe.weakRef: validates lifetime across read/write/with, class drift, and automatic teardown", function()
    local Mod, m = newMod("SafeWeakLife")
    local obj = makeMockObject({ value = 25, scale = 2.5, className = "BCS_TestActor" })

    local ref, err = Mod.safe.weakRef(obj, "actor")
    eq(err, nil)
    truthy(ref)
    truthy(ref:isValid())

    local got, gerr = ref:get()
    eq(got, obj)
    eq(gerr, nil)

    local v, rerr = ref:read("Nested.Scale")
    eq(v, 2.5)
    eq(rerr, nil)

    local wok, werr = ref:write("Value", 99)
    truthy(wok)
    eq(werr, nil)
    eq(obj.Value, 99)

    local okWith, resWith = ref:with(function(o) return o.Value + 1 end)
    truthy(okWith)
    eq(resWith, 100)

    local info = ref:info()
    truthy(info.valid)
    eq(info.label, "actor")
    eq(info.className, "BCS_TestActor")
    falsy(info.released)

    -- Simulate B2 stale object (class changed or IsValid fails)
    obj:_setClassName("DifferentClass")
    falsy(ref:isValid())
    local g2, ge2 = ref:get()
    eq(g2, nil)
    contains(ge2, "identity changed")

    obj:_setClassName("BCS_TestActor")
    truthy(ref:isValid())

    obj:_setThrowStale(true)
    falsy(ref:isValid())
    local okW2, errW2 = ref:with(function() return 1 end)
    falsy(okW2)
    contains(errW2, "no longer valid")

    -- automatic teardown releases weakRef
    obj:_setThrowStale(false)
    local ref2 = Mod.safe.weakRef(obj, "cleanup-target")
    truthy(ref2:isValid())
    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained)
    eq(derr, nil)
    falsy(ref2:isValid())
    truthy(ref2:info().released)
end)

test("safe.find: validates results, supports weak option and diagnostics", function()
    local Mod = newMod("SafeFind")
    local live = makeMockObject({ className = "BCS_Live", fullName = "BCS_Live /Game/Test.Live_0" })
    local dead = makeMockObject({ valid = false, className = "BCS_Dead" })

    local origFirst, origSF = _G.FindFirstOf, _G.StaticFindObject
    _G.FindFirstOf = function(cls)
        if cls == "BCS_Live" then return live end
        if cls == "BCS_Dead" then return dead end
        return nil
    end
    _G.StaticFindObject = function(path)
        if path == "/Game/Test.Live_0" then return live end
        return nil
    end

    local f1, e1 = Mod.safe.find("BCS_Live")
    eq(f1, live)
    eq(e1, nil)

    local fDead, eDead = Mod.safe.find("BCS_Dead")
    eq(fDead, nil)
    contains(eDead, "no valid live object found")

    local ref, eRef = Mod.safe.find("/Game/Test.Live_0", { weak = true, label = "by-path" })
    eq(eRef, nil)
    truthy(ref and ref:isValid())
    eq(ref:get(), live)

    _G.FindFirstOf, _G.StaticFindObject = origFirst, origSF
end)

test("safe.hook: guards invalid self, tracks stats, and tears down via A5", function()
    local Mod, m = newMod("SafeHook")
    local hooks = {}
    local unhooked = {}
    local origReg, origUnreg = _G.RegisterHook, _G.UnregisterHook
    _G.RegisterHook = function(path, pre, post)
        local id = #hooks + 1
        hooks[id] = { path = path, pre = pre, post = post }
        return id, id + 100
    end
    _G.UnregisterHook = function(id)
        unhooked[id] = true
        return true
    end

    local seen = {}
    local h, err = Mod.safe.hook("/Script/Test.Obj:Ping", function(self, arg, ctx)
        seen[#seen + 1] = { self = self, arg = arg }
        if arg == "boom" then error("callback boom") end
    end)
    eq(err, nil)
    truthy(h)
    truthy(h.isActive())

    local validSelf = makeMockObject()
    local invalidSelf = makeMockObject({ valid = false })
    local staleSelf = makeMockObject({ throwStale = true })

    -- Valid self runs
    hooks[1].pre(validSelf, "ok", {})
    eq(#seen, 1)

    -- Invalid and stale self are skipped with diagnostics
    hooks[1].pre(invalidSelf, "skip1", {})
    hooks[1].pre(staleSelf, "skip2", {})
    eq(#seen, 1)

    -- Callback error is isolated and counted
    hooks[1].pre(validSelf, "boom", {})
    local st = h.stats()
    eq(st.calls, 2)
    eq(st.errors, 1)
    eq(st.skippedInvalidSelf, 2)
    contains(st.lastError, "callback boom")

    -- automatic teardown unhooks cleanly
    local drained, derr = ownership.drain(m.cleanups)
    truthy(drained)
    eq(derr, nil)
    falsy(h.isActive())
    truthy(unhooked[1])
    truthy(unhooked[101])

    _G.RegisterHook, _G.UnregisterHook = origReg, origUnreg
end)

test("safe.patchProperty: rejects invalid targets, layers patches, and restores on automatic teardown", function()
    local shared = {}
    local ModA, mA = newMod("SafePatchA", shared)
    local ModB, mB = newMod("SafePatchB", shared)

    -- Reject invalid/stale target
    local bad, badErr = ModA.safe.patchProperty(makeMockObject({ valid = false }), "Value", 50)
    eq(bad, nil)
    contains(badErr, "invalid or stale target")

    local obj = makeMockObject({ value = 10 })
    local pA, errA = ModA.safe.patchProperty(obj, "Value", 20)
    eq(errA, nil)
    truthy(pA and pA:isActive())
    eq(obj.Value, 20)

    local pB, errB = ModB.safe.patchProperty(obj, "Value", 30)
    eq(errB, nil)
    truthy(pB and pB:isActive())
    eq(obj.Value, 30)

    -- ModB tears down -> restores ModA's layered value (20)
    local okB, derrB = ownership.drain(mB.cleanups)
    truthy(okB)
    eq(derrB, nil)
    falsy(pB:isActive())
    eq(obj.Value, 20)

    -- ModA tears down -> restores original value (10)
    local okA, derrA = ownership.drain(mA.cleanups)
    truthy(okA)
    eq(derrA, nil)
    falsy(pA:isActive())
    eq(obj.Value, 10)
end)

test("safe.patchProperty: handles target becoming stale before restore", function()
    local Mod, m = newMod("SafePatchStale")
    local obj = makeMockObject({ value = 5 })
    local p, err = Mod.safe.patchProperty(obj, "Value", 15)
    eq(err, nil)
    truthy(p)

    -- Target is destroyed before mod disable
    obj:_setValid(false)
    local ok, derr = ownership.drain(m.cleanups)
    truthy(ok)
    eq(derr, nil)
    falsy(p:isActive())
end)
