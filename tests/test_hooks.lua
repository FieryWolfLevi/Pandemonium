-- Hook contexts, blocking and true removal (loader/PandemoniumLoader/Scripts/api/hooks.lua, keys.lua).
local hooksMod = require("api.hooks")
local keysMod = require("api.keys")
local test, eq = T.test, T.eq

local function logged(sub)
    for _, l in ipairs(T.logs) do if l:find(sub, 1, true) then return true end end
    return false
end

test("hooks: unhook removes the native registration", function()
    local sH, sU = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local regs, removed = {}, {}
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { path = path, pre = pre, post = post }
        return pre and 11 or 0, post and 11 or 0
    end
    UnregisterHook = function(id) removed[#removed + 1] = id; return true end

    local m = { id = "HR", enabled = true }
    local h = hooksMod.forMod(m, function() return m.enabled end)
    local calls = 0
    local handle = h.hook("/Script/A.B:C", function() calls = calls + 1 end)
    eq(handle.path, "/Script/A.B:C")
    eq(handle.id, 11)
    eq(#handle.ids, 1)

    regs[1].pre("self")
    eq(calls, 1)
    eq(handle:isActive(), true)

    eq(handle.unhook(), true)
    eq(#removed, 1); eq(removed[1], 11)
    eq(handle:isActive(), false)
    eq(handle.unhook(), false)
    regs[1].pre("self")
    eq(calls, 1, "unhooked callback must not run")
    eq(type(handle.unhook), "function")

    RegisterHook, UnregisterHook = sH, sU
end)

test("hooks: options form and block", function()
    local sH, sU = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local regs = {}
    local nextId = 20
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { path = path, pre = pre, post = post }
        nextId = nextId + 1
        return pre and nextId or 0, post and nextId or 0
    end
    UnregisterHook = function() return true end
    local m = { id = "HO", enabled = true }
    local h = hooksMod.forMod(m, function() return m.enabled end)

    -- block = true
    local ctx = { skipped = false }
    function ctx:skip() self.skipped = true end
    local blocked = h.hook("/Script/A.B:Block", { block = true })
    eq(blocked.id, 21)
    regs[1].pre("self", ctx)
    eq(ctx.skipped, true, "block=true must call ctx:skip()")

    -- block = function, plus a user pre callback (compatible signature ignores ctx)
    local seen
    local ctx2 = { skipped = false }
    function ctx2:skip() self.skipped = true end
    h.hook("/Script/A.B:Pick", {
        pre = function(self, value) seen = value end,
        block = function(self, value) return value == 3 end,
    })
    regs[2].pre("self", 3, ctx2)
    eq(seen, 3)
    eq(ctx2.skipped, true)

    -- block = function returning false
    local ctx3 = { skipped = false }
    function ctx3:skip() self.skipped = true end
    h.hook("/Script/A.B:Keep", { block = function() return false end })
    regs[3].pre("self", ctx3)
    eq(ctx3.skipped, false)

    -- post-only registration keeps the post id and does not fake a pre id
    local postOnly = h.hook("/Script/A.B:Post", { post = function() end })
    eq(postOnly.id, 24)
    eq(#postOnly.ids, 1)
    eq(regs[4].pre, nil)
    T.truthy(regs[4].post)

    eq(pcall(h.hook, "/x", {}), false, "empty options must error")
    eq(pcall(h.hook, "/x", { block = "yes" }), false, "bad block must error")
    RegisterHook, UnregisterHook = sH, sU
end)

test("hooks: ctx is an extra last argument and errors stay isolated", function()
    local sH, sU = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local regs = {}
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { pre = pre, post = post }
        return pre and 31 or 0, post and 31 or 0
    end
    UnregisterHook = function() return true end
    local m = { id = "HE", enabled = true }
    local h = hooksMod.forMod(m, function() return m.enabled end)

    local got
    h.hook("/Script/A.B:Compat", function(self, amount) got = amount end)
    regs[1].pre("self", "amount", { skip = function() end })
    eq(got, "amount", "an old 2-argument callback still sees its parameter")

    h.hook("/Script/A.B:Bad", function() error("boom") end)
    regs[2].pre("self", { skip = function() end }) -- must not throw
    T.truthy(logged("hook /Script/A.B:Bad (pre) failed"))

    RegisterHook, UnregisterHook = sH, sU
end)

test("hooks: onObject unhook unregisters the listener", function()
    local sN, sU = rawget(_G, "NotifyOnNewObject"), rawget(_G, "UnregisterNotify")
    local reg, gone = nil, nil
    NotifyOnNewObject = function(cls, fn) reg = { cls = cls, fn = fn }; return 41 end
    UnregisterNotify = function(id) gone = id; return true end

    local m = { id = "HN", enabled = true }
    local h = hooksMod.forMod(m, function() return m.enabled end)
    local seen
    local handle = h.onObject("/Game/C", function(o) seen = o end)
    eq(handle.id, 41)
    reg.fn("a"); eq(seen, "a")
    eq(handle:isActive(), true)

    eq(handle.unhook(), true)
    eq(gone, 41)
    reg.fn("b"); eq(seen, "a", "removed listener must not run")
    eq(handle.unhook(), false)

    NotifyOnNewObject, UnregisterNotify = sN, sU
end)

test("hooks: disabling the mod frees hooks and object listeners", function()
    local sH, sU, sN, sUN = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook"),
        rawget(_G, "NotifyOnNewObject"), rawget(_G, "UnregisterNotify")
    local gone = {}
    RegisterHook = function() return 51, 51 end
    UnregisterHook = function(id) gone[#gone + 1] = id; return true end
    NotifyOnNewObject = function() return 53 end
    UnregisterNotify = function(id) gone[#gone + 1] = id; return true end

    local m = { id = "HD", enabled = true, cleanups = {} }
    local h = hooksMod.forMod(m, function() return m.enabled end)
    local hook = h.hook("/Script/A.B:C", function() end, function() end)
    local obj = h.onObject("/Game/C", function() end)
    eq(#m.cleanups, 1, "hook cleanup is registered lazily")

    m.enabled = false
    for _, fn in ipairs(m.cleanups) do fn() end
    eq(hook:isActive(), false)
    eq(obj:isActive(), false)
    table.sort(gone)
    eq(#gone, 2, "duplicate pre/post hook id is unregistered once plus one listener")
    eq(gone[1], 51); eq(gone[2], 53)

    RegisterHook, UnregisterHook, NotifyOnNewObject, UnregisterNotify = sH, sU, sN, sUN
end)

test("keys: unbind removes the native bind and the conflict entry", function()
    local sK, sR, sU, sE = rawget(_G, "Key"), rawget(_G, "RegisterKeyBind"),
        rawget(_G, "UnregisterKeyBind"), rawget(_G, "ExecuteInGameThread")
    local bound, gone
    Key = { F6 = 6 }
    ExecuteInGameThread = function(f) f() end
    RegisterKeyBind = function(key, fn) bound = { key, fn }; return 61 end
    UnregisterKeyBind = function(id) gone = id; return true end

    local shared = keysMod.newShared()
    local m = { id = "KR", enabled = true }
    local k = keysMod.forMod(m, function() return m.enabled end, function() end, shared)
    local hits = 0
    local handle = k.bind("F6", function() hits = hits + 1 end)
    eq(handle.id, 61)
    eq(handle.signature, "F6")
    eq(#shared.binds["F6"], 1)
    bound[2](); eq(hits, 1)

    eq(handle.unbind(), true)
    eq(gone, 61)
    eq(shared.binds["F6"], nil, "unbound key frees the conflict entry")
    bound[2](); eq(hits, 1, "removed bind must not fire")
    eq(handle:isActive(), false)
    eq(handle.unbind(), false)

    Key, RegisterKeyBind, UnregisterKeyBind, ExecuteInGameThread = sK, sR, sU, sE
end)

test("keys: disabling the mod unbinds everything", function()
    local sK, sR, sU = rawget(_G, "Key"), rawget(_G, "RegisterKeyBind"), rawget(_G, "UnregisterKeyBind")
    local gone = {}
    Key = { F7 = 7 }
    RegisterKeyBind = function() return 71 end
    UnregisterKeyBind = function(id) gone[#gone + 1] = id; return true end

    local shared = keysMod.newShared()
    local m = { id = "KD", enabled = true, cleanups = {} }
    local k = keysMod.forMod(m, function() return m.enabled end, function() end, shared)
    local handle = k.bind("F7", function() end)
    eq(#m.cleanups, 1, "key cleanup is registered lazily")

    m.enabled = false
    for _, fn in ipairs(m.cleanups) do fn() end
    eq(handle:isActive(), false)
    eq(gone[1], 71)
    eq(shared.binds["F7"], nil)

    Key, RegisterKeyBind, UnregisterKeyBind = sK, sR, sU
end)

test("hooks: cleanup is reverse ordered and reports thrown native removal failure", function()
    local savedReg, savedUn = RegisterHook, UnregisterHook
    local nextId, removed = 0, {}
    RegisterHook = function() nextId = nextId + 1; return nextId, 0 end
    UnregisterHook = function(id)
        removed[#removed + 1] = id
        if id == 2 then error("native unregister threw") end
        return true
    end
    local m = { id = "order", cleanups = {} }
    local h = hooksMod.forMod(m, function() return true end)
    h.hook("/A", function() end)
    h.hook("/B", function() end)
    h.hook("/C", function() end)
    local ok, perr = m.cleanups[1]()
    T.truthy(require("core.ownership").isRetryable(m.cleanups[1]),
        "hooks cleanup must use the explicit retryable owned contract")
    RegisterHook, UnregisterHook = savedReg, savedUn
    eq(ok, false)
    T.truthy(tostring(perr):find("UnregisterHook failed", 1, true))
    eq(table.concat(removed, ","), "3,2,1")
end)

test("hooks: realistic pre/post, zero and duplicate native IDs are unregistered once", function()
    local savedReg, savedUn = RegisterHook, UnregisterHook
    local removed = {}
    local nextId = 40
    RegisterHook = function(path, pre, post)
        if path == "/Z" then return 0, 0 end
        nextId = nextId + 1
        return pre and nextId or 0, post and nextId or 0
    end
    UnregisterHook = function(id) removed[#removed + 1] = id; return true end
    local m = { id = "HRealIds", enabled = true, cleanups = {} }
    local h = hooksMod.forMod(m, function() return m.enabled end)
    local preOnly = h.hook("/A", function() end)
    local postOnly = h.hook("/B", nil, function() end)
    local both = h.hook("/C", function() end, function() end)
    local zero = h.hook("/Z", function() end, function() end)
    eq(preOnly.id, 41); eq(#preOnly.ids, 1)
    eq(postOnly.id, 42); eq(#postOnly.ids, 1)
    eq(both.id, 43); eq(#both.ids, 1, "same native id for pre and post is deduplicated")
    eq(zero.id, nil); eq(#zero.ids, 0, "zero IDs are ignored")
    eq(preOnly:unhook(), true)
    eq(postOnly:unhook(), true)
    eq(both:unhook(), true)
    eq(zero:unhook(), true)
    eq(table.concat(removed, ","), "41,42,43", "each distinct non-zero native id is unregistered once")
    RegisterHook, UnregisterHook = savedReg, savedUn
end)

test("hooks: native false is already absent while thrown unregistration retains retry ownership", function()
    local savedReg, savedUn = RegisterHook, UnregisterHook
    local removed, shouldThrow = {}, false
    local nextId = 110
    RegisterHook = function(path, pre, post)
        nextId = nextId + 1
        return pre and nextId or 0, post and nextId or 0
    end
    UnregisterHook = function(id)
        removed[#removed + 1] = id
        if shouldThrow then error("unregister exploded") end
        return false -- native id already absent
    end
    local m = { id = "HRetry", enabled = true, cleanups = {} }
    local h = hooksMod.forMod(m, function() return m.enabled end)
    local first = h.hook("/A", function() end, function() end)
    eq(first:unhook(), true, "native false means already absent")
    eq(table.concat(removed, ","), "111")
    eq(first:isActive(), false)
    shouldThrow = true
    removed = {}
    local second = h.hook("/B", function() end, function() end)
    local ok, err = pcall(function() return second:unhook() end)
    eq(ok, false)
    T.truthy(tostring(err):find("UnregisterHook failed", 1, true))
    eq(second:isActive(), true, "thrown unregistration keeps the record retryable")
    eq(table.concat(removed, ","), "112")
    shouldThrow = false
    removed = {}
    local cleaned, cerr = require("core.ownership").drain(m.cleanups)
    T.truthy(cleaned, tostring(cerr))
    eq(table.concat(removed, ","), "112", "cleanup retries the retained hook id")
    eq(second:isActive(), false)
    RegisterHook, UnregisterHook = savedReg, savedUn
end)

test("hooks: onObject native false is absent while thrown unregistration retains retry ownership", function()
    local savedN, savedUN = NotifyOnNewObject, UnregisterNotify
    local removed, shouldThrow = {}, false
    local nextId = 900
    NotifyOnNewObject = function() nextId = nextId + 1; return nextId end
    UnregisterNotify = function(id)
        removed[#removed + 1] = id
        if shouldThrow then error("notify unregister exploded") end
        return false
    end
    local m = { id = "HNRetry", enabled = true, cleanups = {} }
    local h = hooksMod.forMod(m, function() return m.enabled end)
    local first = h.onObject("/Game/A", function() end)
    eq(first:unhook(), true)
    eq(table.concat(removed, ","), "901")
    shouldThrow = true
    removed = {}
    local second = h.onObject("/Game/B", function() end)
    local ok, err = pcall(function() return second:unhook() end)
    eq(ok, false)
    T.truthy(tostring(err):find("UnregisterNotify failed", 1, true))
    eq(second:isActive(), true)
    shouldThrow = false
    removed = {}
    local cleaned, cerr = require("core.ownership").drain(m.cleanups)
    T.truthy(cleaned, tostring(cerr))
    eq(table.concat(removed, ","), "902")
    eq(second:isActive(), false)
    NotifyOnNewObject, UnregisterNotify = savedN, savedUN
end)

test("hooks: pre and post callbacks have independent streaks but one registration quarantine", function()
    local savedReg, savedUn = RegisterHook, UnregisterHook
    local savedReport = require("core.errortoast").report
    local reports = {}
    local regs, removed = {}, {}
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { path = path, pre = pre, post = post }
        return pre and 77 or 0, post and 77 or 0
    end
    UnregisterHook = function(id) removed[#removed + 1] = id; return true end
    require("core.errortoast").report = function(id, message) reports[#reports + 1] = { id = id, message = message } end
    local ok, err = pcall(function()
        local m = { id = "HPrePost", enabled = true, cleanups = {} }
        local h = hooksMod.forMod(m, function() return m.enabled end)
        local preCalls, postCalls = 0, 0
        local preFail, postFail = false, false
        local handle = h.hook("/Script/Test:PrePost",
            function() preCalls = preCalls + 1; if preFail then error("pre boom") end end,
            function() postCalls = postCalls + 1; if postFail then error("post boom") end end)
        -- One registration with both callbacks: two errors from each callback stay below threshold.
        preFail, postFail = true, true
        regs[1].pre("self"); regs[1].post("self")
        regs[1].pre("self"); regs[1].post("self")
        eq(handle:isActive(), true)
        eq(#removed, 0)
        -- Success resets each callback's own consecutive streak.
        preFail, postFail = false, false
        regs[1].pre("self"); regs[1].post("self")
        -- A pre success does not reset the post callback's own consecutive streak.
        preFail, postFail = true, true
        regs[1].pre("self"); regs[1].post("self") -- pre fail 1, post fail 1
        preFail = false
        regs[1].pre("self") -- pre success resets pre only
        eq(handle:isActive(), true)
        regs[1].post("self") -- post fail 2
        eq(handle:isActive(), true)
        regs[1].post("self") -- post fail 3 quarantines the whole registration
        eq(handle:isActive(), false)
        eq(table.concat(removed, ","), "77", "duplicate native id is unregistered once")
        local preBefore, postBefore = preCalls, postCalls
        regs[1].pre("self"); regs[1].post("self")
        eq(preCalls, preBefore, "quarantined pre must not run")
        eq(postCalls, postBefore, "quarantined post must not run")
        -- A healthy hook from the same mod still runs.
        local healthy = 0
        local second = h.hook("/Script/Test:Healthy", function() healthy = healthy + 1 end)
        regs[2].pre("self")
        eq(healthy, 1)
        eq(second:isActive(), true)
    end)
    require("core.errortoast").report = savedReport
    RegisterHook, UnregisterHook = savedReg, savedUn
    if not ok then error(err, 0) end
end)

test("keys: failed registration leaves no conflict entry", function()
    local savedKey, savedReg = Key, RegisterKeyBind
    Key, RegisterKeyBind = { F6 = 6 }, nil
    local shared = keysMod.newShared()
    local k = keysMod.forMod({ id = "missing" }, function() return true end, function() end, shared)
    local handle = k.bind("F6", function() end)
    Key, RegisterKeyBind = savedKey, savedReg
    eq(handle, nil)
    eq(next(shared.binds), nil)
end)

test("hooks: actual Registry.reload retains retryable thrown UnregisterHook cleanup", function()
    local Registry = require("core.registry")
    local json = require("core.json")
    local sH, sU = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local removed, throwUnregister = 0, true
    RegisterHook = function(path, pre, post)
        if type(path) ~= "string" then return end
        return pre and 77 or 0, post and 77 or 0
    end
    UnregisterHook = function(id)
        removed = removed + 1
        if throwUnregister then error("native unregister threw") end
        return true
    end
    local root = T.tmpdir()
    local mods, pak, cfg = root .. "Mods/", root .. "Paks/", root .. "config/"
    os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
    T.write(mods .. "HookRetryMod/mod.json", json.encode({
        format = 1, id = "HookRetryMod", name = "HookRetryMod", version = "1.0.0",
        api = "^1.0", lua = "main.lua" }))
    T.write(mods .. "HookRetryMod/main.lua",
        'Mod.hook("/Script/Test:RetryHook", function() end)\n')
    local reg = Registry.new({
        modsRoot = mods, pakDir = pak, steamManifest = false,
        paths = { mods = mods, pak = pak, config = cfg, state = cfg .. "state.json",
            savebackup = root .. "savebackup/", dump = root .. "dump/" },
    })
    local ok, err = pcall(function()
        reg.boot()
        local m = reg.get("HookRetryMod")
        T.truthy(m)
        local failed = reg.reload()
        eq(failed.ok, false, "thrown native unregistration must fail the actual reload cleanup")
        eq(failed.status, "cleanup_failed")
        eq(failed.restartRequired, true)
        eq(failed.failed[1], "HookRetryMod")
        T.truthy(tostring(failed.reason):find("UnregisterHook failed", 1, true))
        T.truthy(tostring(reg.get("HookRetryMod").error):find("cleanup failed", 1, true),
            "failed actual reload records cleanup ownership")
        throwUnregister = false
        local retried, retryErr = reg.setEnabled("HookRetryMod", false)
        T.truthy(retried, "disable retries the retained owned cleanup")
        T.falsy(retryErr)
        eq(retried.restartRequired, false)
        eq(reg.get("HookRetryMod").error, nil)
        T.truthy(removed >= 2, "thrown unregister is retried once")
    end)
    RegisterHook, UnregisterHook = sH, sU
    if not ok then error(err, 0) end
end)
