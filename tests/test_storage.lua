local modenv = require("core.modenv")
local ownership = require("core.ownership")
local manifest = require("core.manifest")
local json = require("core.json")
local fs = require("core.fs")
local faults = require("fault_fs")
local test, eq = T.test, T.eq

local function combineOpen(...)
    local wrappers = { ... }
    return function(original)
        local fn = original
        for i = #wrappers, 1, -1 do fn = wrappers[i](fn) end
        return fn
    end
end

local function makeMod(id, saveNamespace, storageRoot, dir, fsOverride)
    local m = {
        id = id,
        name = id,
        version = "1.0.0",
        saveNamespace = saveNamespace,
        dir = dir or T.tmpdir(),
        enabled = true,
        handlers = { config = {}, title = {} },
        cleanups = {},
    }
    local _, Mod = modenv.create(m, {
        fs = fsOverride or fs,
        storageRoot = storageRoot,
        getSetting = function() end,
        setSetting = function() return true end,
    })
    return m, Mod
end

test("storage: open defaults, CRUD, and persistence across reopen", function()
    local root = T.tmpdir()
    local _, Mod = makeMod("StorA", nil, root)
    eq(Mod.storage.namespace(), "StorA")
    eq(#Mod.storage.list(), 0)
    local badDel, badDelErr = Mod.storage.delete("../bad")
    eq(badDel, nil); T.contains(badDelErr, "invalid")
    eq(Mod.storage.delete("missing"), true)

    local s, err = Mod.storage.open({
        name = "career",
        version = 1,
        defaults = { runs = 0, meta = { tag = "init" } },
    })
    T.truthy(s, err)
    eq(s:version(), 1)
    eq(s:namespace(), "StorA")
    eq(s:isOpen(), true)
    eq(s:get("runs"), 0)
    eq(s:get("missing", 42), 42)
    eq(s:has("runs"), true)
    eq(s:has("missing"), false)

    local ok, serr = s:set("runs", 3)
    eq(ok, true, serr)
    s:set("extra", "hello")
    eq(s:delete("extra"), true)
    eq(s:has("extra"), false)
    eq(s:close(), true)
    eq(s:isOpen(), false)

    -- Reopen in a fresh modenv instance pointing at the same storageRoot
    local _, Mod2 = makeMod("StorA", nil, root)
    local s2, err2 = Mod2.storage.open({ name = "career", version = 1 })
    T.truthy(s2, err2)
    eq(s2:get("runs"), 3)
    eq(s2:get("meta").tag, "init")
    eq(s2:has("extra"), false)
end)

test("storage: saveNamespace isolation and sharing", function()
    local root = T.tmpdir()
    local _, ModA = makeMod("ModA", "ns_alpha", root)
    local _, ModB = makeMod("ModB", "ns_beta", root)
    local _, ModA2 = makeMod("ModC", "ns_alpha", root)

    local sA = ModA.storage.open({ name = "slot1", version = 1 })
    local sB = ModB.storage.open({ name = "slot1", version = 1 })
    sA:set("owner", "alpha")
    sB:set("owner", "beta")

    eq(sA:get("owner"), "alpha")
    eq(sB:get("owner"), "beta")

    -- ModC shares saveNamespace "ns_alpha" with ModA
    local sShared = ModA2.storage.open({ name = "slot1", version = 1 })
    eq(sShared:get("owner"), "alpha")

    -- Mismatched explicit namespace is rejected
    local bad, berr = ModA.storage.open({ name = "slot1", namespace = "ns_beta" })
    eq(bad, nil)
    T.contains(berr, "saveNamespace mismatch")
end)

test("storage: schema migrations, failure safety, and downgrade guard", function()
    local root = T.tmpdir()
    local _, Mod1 = makeMod("MigMod", "mig_ns", root)
    local s1 = Mod1.storage.open({ name = "save", version = 1, defaults = { oldScore = 50 } })
    s1:set("oldScore", 120)
    s1:close()

    -- Failing migration must not overwrite v1 data on disk
    local bad, berr = Mod1.storage.open({
        name = "save",
        version = 2,
        migrations = {
            [2] = function() return false, "boom" end,
        },
    })
    eq(bad, nil)
    T.contains(berr, "boom")

    -- v1 -> v2 -> v3 migration
    local s3, err3 = Mod1.storage.open({
        name = "save",
        version = 3,
        migrations = {
            [2] = function(data, fromV)
                eq(fromV, 1)
                data.score = data.oldScore
                data.oldScore = nil
            end,
            [3] = function(data, fromV)
                eq(fromV, 2)
                data.rank = data.score >= 100 and "S" or "A"
            end,
        },
    })
    T.truthy(s3, err3)
    eq(s3:version(), 3)
    eq(s3:get("score"), 120)
    eq(s3:get("oldScore"), nil)
    eq(s3:get("rank"), "S")
    s3:close()

    -- Downgrade fails closed by default
    local down, derr = Mod1.storage.open({ name = "save", version = 2 })
    eq(down, nil)
    T.contains(derr, "newer than requested version")

    -- allowDowngrade = true permits opening
    local downOk = Mod1.storage.open({ name = "save", version = 2, allowDowngrade = true })
    T.truthy(downOk)
    eq(downOk:get("rank"), "S")
end)

test("storage: list, delete, and automatic cleanup flushes autoSave=false", function()
    local root = T.tmpdir()
    local m, Mod = makeMod("CleanMod", nil, root)
    local s = Mod.storage.open({ name = "manual", version = 1, autoSave = false })
    s:set("pending", 99)

    -- Disable mod -> automatic cleanup flushes and closes handle
    m.enabled = false
    ownership.drain(m.cleanups)
    eq(s:isOpen(), false)
    local okSet, errSet = s:set("after", 1)
    eq(okSet, false)
    T.contains(errSet, "closed")

    local _, Mod2 = makeMod("CleanMod", nil, root)
    local list = Mod2.storage.list()
    eq(#list, 1); eq(list[1], "manual")
    local s2 = Mod2.storage.open({ name = "manual", version = 1 })
    eq(s2:get("pending"), 99)
    s2:close()

    eq(Mod2.storage.delete("manual"), true)
    eq(#Mod2.storage.list(), 0)
end)

test("manifest: saveNamespace validation", function()
    local ok, err = manifest.validate({
        format = 1, id = "MyMod", name = "My Mod", version = "1.0.0", saveNamespace = "shared_ns-1.0",
    }, "MyMod")
    T.truthy(ok, err)
    eq(ok.saveNamespace, "shared_ns-1.0")

    local bad1 = manifest.validate({
        format = 1, id = "MyMod", name = "My Mod", version = "1.0.0", saveNamespace = "../escape",
    }, "MyMod")
    eq(bad1, nil)
end)

test("storage: failed auto-save keeps dirty pending value and retries", function()
    local root = T.tmpdir()
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")
    local _, Mod = makeMod("StorFail", "stor_fail_ns", root)
    local s = Mod.storage.open({ name = "slot", version = 1 })
    local path = s:path()
    T.truthy(s:set("old", 1))
    T.truthy(s:set("unrelated", "keep"))
    local before = T.read(path)
    for _, case in ipairs({
        { "write-error", "injected write failure" },
        { "write-throw", "injected write exception" },
        { "flush-error", "injected flush failure" },
        { "flush-throw", "injected flush exception" },
        { "close-error", "injected close failure" },
        { "close-throw", "injected close exception" },
        { "close-partial", "injected close failure" },
    }) do
        T.write(path, before)
        local ok, err
        faults.with({
            open = faults.open(path .. ".tmp", "wb", case[1], { message = case[2] }),
        }, function()
            ok, err = s:set("new", "value")
        end)
        eq(ok, false, case[1] .. " must fail")
        T.contains(tostring(err), case[2])
        eq(T.read(path), before, case[1] .. " preserves previous store file")
        eq(s:get("old"), 1)
        eq(s:get("new"), "value", "pending mutation retained")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(path .. ".tmp"))
        -- retrying the same value after failure persists instead of reporting success early
        local rok, rerr = s:set("new", "value")
        T.truthy(rok, rerr)
        local _, Mod2 = makeMod("StorFail", "stor_fail_ns", root)
        local s2 = Mod2.storage.open({ name = "slot", version = 1 })
        eq(s2:get("new"), "value")
        eq(s2:get("old"), 1)
        eq(s2:get("unrelated"), "keep")
        T.write(path, before)
    end
    s:set("new", "value")
    s:close()
end)

test("storage: failed close stays open for retry and preserves pending data", function()
    local root = T.tmpdir()
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")
    for _, case in ipairs({
        { "close-error", "injected close failure" },
        { "close-throw", "injected close exception" },
        { "flush-error", "injected flush failure" },
        { "write-throw", "injected write exception" },
    }) do
        local _, Mod = makeMod("StorClose", "stor_close_ns", root)
        local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
        local path = s:path()
        T.truthy(s:set("base", 1))
        local sok, serr = s:save()
        T.truthy(sok, serr)
        local before = T.read(path)
        T.truthy(s:set("pending", 7))
        local ok, err
        faults.with({
            open = faults.open(path .. ".tmp", "wb", case[1], { message = case[2] }),
        }, function()
            ok, err = s:close()
        end)
        eq(ok, false, case[1] .. " close must fail")
        T.contains(tostring(err), case[2])
        eq(s:isOpen(), true, "failed close must keep the handle open")
        eq(s:get("pending"), 7)
        eq(T.read(path), before, "failed close preserves previous file")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(path .. ".tmp"))
        local rok, rerr = s:close()
        T.truthy(rok, rerr)
        eq(s:isOpen(), false)
        local _, Mod2 = makeMod("StorClose", "stor_close_ns", root)
        local s2 = Mod2.storage.open({ name = "slot", version = 1 })
        eq(s2:get("pending"), 7)
        eq(s2:get("base"), 1)
        eq(T.read(sibling), "unrelated-data")
        os.remove(path)
    end
end)

test("storage: failed automatic cleanup preserves file and pending data", function()
    local root = T.tmpdir()
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")
    local m, Mod = makeMod("StorAuto", "stor_auto_ns", root)
    local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
    local path = s:path()
    T.truthy(s:set("base", 1))
    local sok, serr = s:save()
    T.truthy(sok, serr)
    local before = T.read(path)
    T.truthy(s:set("pending", 9))
    m.enabled = false
    local drained, derr
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected cleanup close failure" }),
    }, function()
        drained, derr = ownership.drain(m.cleanups)
    end)
    eq(drained, false, "failed automatic cleanup must be reported")
    T.contains(tostring(derr), "injected cleanup close failure")
    eq(T.read(path), before)
    eq(s:get("pending"), 9, "pending mutation retained after cleanup failure")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(path .. ".tmp"))
    local rok, rerr = s:save()
    T.truthy(rok, rerr)
    local _, Mod2 = makeMod("StorAuto", "stor_auto_ns", root)
    local s2 = Mod2.storage.open({ name = "slot", version = 1 })
    eq(s2:get("pending"), 9)
    eq(s2:get("base"), 1)
    eq(T.read(sibling), "unrelated-data")
end)

test("storage: missing destination, blocked temp and fallback failures preserve state", function()
    local root = T.tmpdir()
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")

    -- missing destination creates the store normally
    local _, Mod = makeMod("StorNew", "stor_new_ns", root)
    local s = Mod.storage.open({ name = "slot", version = 1 })
    T.truthy(s:set("newkey", "newvalue"))
    local path = s:path()
    local _, Mod2 = makeMod("StorNew", "stor_new_ns", root)
    eq(Mod2.storage.open({ name = "slot", version = 1 }):get("newkey"), "newvalue")

    -- blocked temp with existing store preserves previous file and permits retry
    local before = T.read(path)
    T.truthy(s:set("pending", "keep"))
    s:close()
    local beforeBlocked = T.read(path)
    local m3, Mod3 = makeMod("StorNew", "stor_new_ns", root)
    local s3 = Mod3.storage.open({ name = "slot", version = 1 })
    T.write(path .. ".tmp/block", "x")
    local ok, err = s3:set("after", true)
    eq(ok, false)
    T.contains(tostring(err), "temp")
    eq(T.read(path), beforeBlocked)
    eq(s3:get("pending"), "keep")
    eq(s3:get("after"), true)
    eq(T.read(path .. ".tmp/block"), "x")
    eq(T.read(sibling), "unrelated-data")
    os.execute("rm -rf '" .. path .. ".tmp'")
    local rok, rerr = s3:set("after", true)
    T.truthy(rok, rerr)
    local _, Mod4 = makeMod("StorNew", "stor_new_ns", root)
    local s4 = Mod4.storage.open({ name = "slot", version = 1 })
    eq(s4:get("after"), true)
    eq(s4:get("pending"), "keep")
    eq(T.read(sibling), "unrelated-data")

    -- missing destination with blocked temp uses safe direct fallback
    local root2 = T.tmpdir()
    local _, Mod5 = makeMod("StorFallback", "stor_fallback_ns", root2)
    local s5 = Mod5.storage.open({ name = "slot", version = 1 })
    local path5 = s5:path()
    T.write(path5 .. ".tmp/block", "x")
    local ok5, err5 = s5:set("fallback", true)
    T.truthy(ok5, err5)
    eq(s5:get("fallback"), true)
    local _, Mod6 = makeMod("StorFallback", "stor_fallback_ns", root2)
    eq(Mod6.storage.open({ name = "slot", version = 1 }):get("fallback"), true)
    eq(T.read(path5 .. ".tmp/block"), "x")

    -- missing destination fallback close failure removes partial file and permits retry
    local _, Mod7 = makeMod("StorFallbackFail", "stor_fallback_fail_ns", root2)
    local s7 = Mod7.storage.open({ name = "slot", version = 1 })
    local path7 = s7:path()
    T.write(path7 .. ".tmp/block", "x")
    local ok7, err7
    faults.with({
        open = faults.open(path7, "wb", "close-error", { message = "injected fallback close failure" }),
    }, function()
        ok7, err7 = s7:set("fallback", true)
    end)
    eq(ok7, false)
    T.contains(tostring(err7), "injected fallback close failure")
    eq(s7:get("fallback"), true)
    T.falsy(fs.exists(path7))
    eq(T.read(path7 .. ".tmp/block"), "x")
    os.execute("rm -rf '" .. path7 .. ".tmp'")
    local r7, re7 = s7:set("fallback", true)
    T.truthy(r7, re7)
    local _, Mod8 = makeMod("StorFallbackFail", "stor_fallback_fail_ns", root2)
    eq(Mod8.storage.open({ name = "slot", version = 1 }):get("fallback"), true)

    -- fallback open failure reports the fallback error
    local _, Mod9 = makeMod("StorFallbackOpen", "stor_fallback_open_ns", root2)
    local s9 = Mod9.storage.open({ name = "slot", version = 1 })
    local path9 = s9:path()
    T.write(path9 .. ".tmp/block", "x")
    local ok9, err9
    faults.with({
        open = combineOpen(
            faults.open(path9 .. ".tmp", "wb", "open-error", { message = "injected temp open failure" }),
            faults.open(path9, "wb", "open-error", { message = "injected fallback open failure" })
        ),
    }, function()
        ok9, err9 = s9:set("fallback", true)
    end)
    eq(ok9, false)
    T.contains(tostring(err9), "injected fallback open failure")
    eq(s9:get("fallback"), true)
    T.falsy(fs.exists(path9))
end)

test("storage: explicit delete after a failed close discards pending state and closes the handle", function()
    local root = T.tmpdir()
    local _, Mod = makeMod("StorDelete", "stor_delete_ns", root)
    local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
    local path = s:path()
    T.truthy(s:set("base", 1))
    local sok, serr = s:save()
    T.truthy(sok, serr)
    T.truthy(s:set("pending", 2))
    local cok, cerr
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected delete close failure" }),
    }, function()
        cok, cerr = s:close()
    end)
    eq(cok, false)
    T.contains(tostring(cerr), "injected delete close failure")
    eq(s:isOpen(), true)
    local dok, derr
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected delete close failure" }),
    }, function()
        dok, derr = Mod.storage.delete("slot")
    end)
    T.truthy(dok, derr)
    T.falsy(fs.exists(path))
    eq(s:isOpen(), false)
    local setOk, setErr = s:set("after", 3)
    eq(setOk, false)
    T.contains(tostring(setErr), "closed")
    T.falsy(fs.exists(path), "closed handle must not recreate a deleted store")
end)

test("storage: throwing filesystem operations become caller errors and preserve pending data", function()
    local root = T.tmpdir()
    local custom = {
        read = fs.read, listFiles = fs.listFiles, exists = fs.exists, remove = fs.remove,
        mkdirs = fs.mkdirs,
        write = function() error("injected custom write exception") end,
    }
    local _, Mod = makeMod("StorThrow", "stor_throw_ns", root, nil, custom)
    local s = Mod.storage.open({ name = "slot", version = 1 })
    local path = s:path()
    local ok, err = s:set("pending", 5)
    eq(ok, false)
    T.contains(tostring(err), "injected custom write exception")
    eq(s:get("pending"), 5)
    T.falsy(fs.exists(path))
    custom.write = fs.write
    local rok, rerr = s:set("pending", 5)
    T.truthy(rok, rerr)
    local _, Mod2 = makeMod("StorThrow", "stor_throw_ns", root)
    eq(Mod2.storage.open({ name = "slot", version = 1 }):get("pending"), 5)

    -- mkdirs throw is reported, dirty retained, and retry succeeds
    local custom2 = {
        read = fs.read, listFiles = fs.listFiles, exists = fs.exists, remove = fs.remove,
        mkdirs = function() error("injected custom mkdirs exception") end,
        write = fs.write,
    }
    local _, Mod3 = makeMod("StorMkdirThrow", "stor_mkdir_throw_ns", root, nil, custom2)
    local s3 = Mod3.storage.open({ name = "slot", version = 1 })
    local mok, merr = s3:set("pending", 6)
    eq(mok, false)
    T.contains(tostring(merr), "injected custom mkdirs exception")
    eq(s3:get("pending"), 6)
    custom2.mkdirs = fs.mkdirs
    local mrok, mrerr = s3:set("pending", 6)
    T.truthy(mrok, mrerr)
    local _, Mod4 = makeMod("StorMkdirThrow", "stor_mkdir_throw_ns", root)
    eq(Mod4.storage.open({ name = "slot", version = 1 }):get("pending"), 6)
end)

test("storage: reload preserves dirty mutations and reads clean external edits", function()
    local root = T.tmpdir()
    local _, Mod = makeMod("StorReload", "stor_reload_ns", root)
    local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
    local path = s:path()
    T.truthy(s:set("base", 1))
    local sok, serr = s:save()
    T.truthy(sok, serr)
    local before = T.read(path)

    -- dirty reload fails without overwriting memory or disk; explicit save retries
    T.truthy(s:set("pending", 2))
    local ok, err = s:reload()
    eq(ok, false)
    T.contains(tostring(err), "unsaved")
    eq(s:get("pending"), 2, "dirty mutation retained on failed reload")
    eq(s:get("base"), 1)
    eq(T.read(path), before, "failed reload did not overwrite disk")
    local rok, rerr = s:save()
    T.truthy(rok, rerr)
    local disk = json.decode(T.read(path))
    eq(disk.data.base, 1)
    eq(disk.data.pending, 2)

    -- clean reload succeeds and reuses unchanged disk data
    local stable = T.read(path)
    local cleanOk, cleanErr = s:reload()
    T.truthy(cleanOk, cleanErr)
    eq(s:get("pending"), 2)
    eq(s:get("base"), 1)
    eq(T.read(path), stable)

    -- clean reload picks up external disk edits and preserves external bytes
    local _, Mod2 = makeMod("StorReload", "stor_reload_ns", root)
    local s2 = Mod2.storage.open({ name = "slot", version = 1 })
    T.truthy(s2:set("external", 9))
    local eok, eerr = s2:save()
    T.truthy(eok, eerr)
    s2:close()
    local externalText = T.read(path)
    local extOk, extErr = s:reload()
    T.truthy(extOk, extErr)
    eq(s:get("external"), 9)
    eq(s:get("pending"), 2)
    eq(T.read(path), externalText, "clean reload must not overwrite external file")
    local reuseOk, reuseErr = s:reload()
    T.truthy(reuseOk, reuseErr)
    eq(s:get("external"), 9)
    eq(T.read(path), externalText)

    -- clean reload of corrupt disk reports failure and retains previous clean data
    T.write(path, "{bad")
    local badOk, badErr = s:reload()
    eq(badOk, false)
    T.contains(tostring(badErr), "corrupt")
    eq(s:get("external"), 9)
    eq(T.read(path), "{bad")
end)

test("storage: namespace save preserves pre-existing .pndm_probe and unrelated files", function()
    local root = T.tmpdir()
    local nsDir = root .. "stor_actual_probe_ns"
    T.write(nsDir .. "/.pndm_probe", "keep-namespace-probe")
    T.write(nsDir .. "/keep.txt", "unrelated")
    local _, Mod = makeMod("StorActualProbe", "stor_actual_probe_ns", root)
    local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
    T.truthy(s:set("value", 1))
    local ok, err = s:save()
    T.truthy(ok, err)
    eq(T.read(nsDir .. "/.pndm_probe"), "keep-namespace-probe")
    eq(T.read(nsDir .. "/keep.txt"), "unrelated")
    eq(T.read(s:path()) ~= nil, true)
end)

test("storage: set rejects thrown and nil encoder failures before mutation", function()
    for _, behavior in ipairs({ "nil", "throw" }) do
        local root = T.tmpdir()
        local _, Mod = makeMod("StorSetEnc", "stor_set_enc_ns", root)
        local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
        local path = s:path()
        T.truthy(s:set("base", 1))
        local sok, serr = s:save()
        T.truthy(sok, serr)
        local before = T.read(path)
        local originalEncode = json.encode
        local expected = "injected storage set encode " .. behavior
        json.encode = function(value)
            if type(value) == "table" and value.bad == "__fail__" then
                if behavior == "nil" then return nil, expected end
                error(expected)
            end
            return originalEncode(value)
        end
        local callOk, setOk, setErr = pcall(function()
            return s:set("bad", { bad = "__fail__" })
        end)
        json.encode = originalEncode
        T.truthy(callOk, "storage:set must surface a returned error, not throw")
        eq(setOk, false)
        T.contains(tostring(setErr), expected)
        eq(s:get("bad"), nil, "rejected value must not be stored")
        eq(s:get("base"), 1)
        eq(T.read(path), before, "rejected set must not write the store")
        local good, gerr = s:set("good", { ok = true })
        T.truthy(good, gerr)
        local saved, saveErr = s:save()
        T.truthy(saved, saveErr)
        local _, Mod2 = makeMod("StorSetEnc", "stor_set_enc_ns", root)
        local s2 = Mod2.storage.open({ name = "slot", version = 1, autoSave = false })
        eq(s2:get("base"), 1)
        eq(s2:get("good").ok, true)
        eq(s2:get("bad"), nil)
    end
end)

test("storage: thrown and nil encoder failures preserve pending data and retry", function()
    for _, behavior in ipairs({ "nil", "throw" }) do
        local root = T.tmpdir()
        local _, Mod = makeMod("StorEnc", "stor_enc_ns", root)
        local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
        local path = s:path()
        T.truthy(s:set("base", 1))
        local sok, serr = s:save()
        T.truthy(sok, serr)
        local before = T.read(path)
        T.truthy(s:set("enc_marker", "__fail__"))
        local originalEncode = json.encode
        local expected = "injected storage encode " .. behavior
        json.encode = function(value)
            if type(value) == "table" and type(value.data) == "table" and value.data.enc_marker == "__fail__" then
                if behavior == "nil" then return nil, expected end
                error(expected)
            end
            return originalEncode(value)
        end
        local ok, err = s:save()
        json.encode = originalEncode
        eq(ok, false)
        T.contains(tostring(err), expected)
        eq(T.read(path), before)
        eq(s:get("enc_marker"), "__fail__")
        local rok, rerr = s:save()
        T.truthy(rok, rerr)
        local disk = json.decode(T.read(path))
        eq(disk.data.base, 1)
        eq(disk.data.enc_marker, "__fail__")
    end
end)

test("storage: retired facade rejects mutations while cleanup flush and closed read semantics stay intact", function()
    local root = T.tmpdir()
    local m, Mod = makeMod("StaleStor", "stale_ns", root)
    local s = assert(Mod.storage.open({ name = "slot", version = 1, autoSave = false }))
    local path = s:path()
    local truthy = T.truthy
    local contains = T.contains
    truthy(s:set("base", 1))
    truthy(s:save())
    truthy(s:set("pending", 2))
    local before = T.read(path)
    ownership.retire(m, m.activation)

    -- An open handle retained past activation retirement rejects mutations but keeps cached reads.
    local ok, err = s:set("after", 3)
    eq(ok, false); contains(tostring(err), "mod 'StaleStor' is not active")
    local cok, cerr = s:clear()
    eq(cok, false); contains(tostring(cerr), "mod 'StaleStor' is not active")
    eq(s:get("pending"), 2, "stale open handle cached read")
    eq(s:all().pending, 2, "stale open handle all() cached")
    eq(s:has("pending"), true)
    local sok, serr = s:save()
    eq(sok, false); contains(tostring(serr), "mod 'StaleStor' is not active")
    local rok, rerr = s:reload()
    eq(rok, false); contains(tostring(rerr), "mod 'StaleStor' is not active")
    local clok, clerr = s:close()
    eq(clok, false); contains(tostring(clerr), "mod 'StaleStor' is not active")
    eq(s:isOpen(), false)
    eq(T.read(path), before, "stale handle mutations preserve disk bytes")

    -- The retained factory rejects open/delete without creating files or cleanup entries.
    local openNew, openNewErr = Mod.storage.open({ name = "other", version = 1 })
    eq(openNew, nil); contains(tostring(openNewErr), "mod 'StaleStor' is not active")
    local openSlot, openSlotErr = Mod.storage.open({ name = "slot", version = 1 })
    eq(openSlot, nil); contains(tostring(openSlotErr), "mod 'StaleStor' is not active")
    local del, delErr = Mod.storage.delete("slot")
    eq(del, nil); contains(tostring(delErr), "mod 'StaleStor' is not active")
    eq(T.read(path), before)
    eq(fs.exists(root .. "stale_ns/other.json"), false)
    eq(Mod.storage.namespace(), "stale_ns")
    local listed = Mod.storage.list()
    eq(#listed, 1); eq(listed[1], "slot")

    -- Legitimate cleanup still flushes pending data and closes the handle.
    eq(ownership.drain(m.cleanups), true)
    eq(s:isOpen(), false)
    eq(json.decode(T.read(path)).data.pending, 2)
    local closedOk, closedErr = s:set("after", 3)
    eq(closedOk, false); contains(tostring(closedErr), "closed")
    eq(s:save(), true, "closed clean save remains a no-op true")
    eq(s:get("pending", "dflt"), "dflt", "closed handle get returns default")
    eq(s:all().pending, nil)
end)

test("storage: bare disabled record keeps historical mod is disabled rejection", function()
    local root = T.tmpdir()
    local m, Mod = makeMod("DisabledStor", nil, root)
    m.enabled = false
    local opened, err = Mod.storage.open({ name = "slot", version = 1 })
    eq(opened, nil); T.contains(tostring(err), "mod is disabled")
    local deleted, derr = Mod.storage.delete("slot")
    eq(deleted, nil); T.contains(tostring(derr), "mod is disabled")
end)
