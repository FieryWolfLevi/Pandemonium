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
        return 11, 12
    end
    UnregisterHook = function(id) removed[#removed + 1] = id; return true end

    local m = { id = "HR", enabled = true }
    local h = hooksMod.forMod(m, function() return m.enabled end)
    local calls = 0
    local handle = h.hook("/Script/A.B:C", function() calls = calls + 1 end)
    eq(handle.path, "/Script/A.B:C")
    eq(handle.id, 11)
    eq(#handle.ids, 2)

    regs[1].pre("self")
    eq(calls, 1)
    eq(handle:isActive(), true)

    eq(handle.unhook(), true)
    eq(removed[1], 11); eq(removed[2], 12)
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
    RegisterHook = function(path, pre, post)
        regs[#regs + 1] = { path = path, pre = pre, post = post }
        return pre and 21 or 0, post and 22 or 0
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
    eq(postOnly.id, 22)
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
        return 31, 32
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
    RegisterHook = function() return 51, 52 end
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
    eq(gone[1], 51); eq(gone[2], 52); eq(gone[3], 53)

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

test("hooks: cleanup is reverse ordered and reports native removal failure", function()
    local savedReg, savedUn = RegisterHook, UnregisterHook
    local nextId, removed = 0, {}
    RegisterHook = function() nextId = nextId + 1; return nextId end
    UnregisterHook = function(id) removed[#removed + 1] = id; return id ~= 2 end
    local m = { id = "order", cleanups = {} }
    local h = hooksMod.forMod(m, function() return true end)
    h.hook("/A", function() end)
    h.hook("/B", function() end)
    h.hook("/C", function() end)
    local ok = pcall(m.cleanups[1])
    RegisterHook, UnregisterHook = savedReg, savedUn
    eq(ok, false)
    eq(table.concat(removed, ","), "3,2,1")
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
