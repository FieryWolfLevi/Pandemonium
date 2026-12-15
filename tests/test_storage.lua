local modenv = require("core.modenv")
local ownership = require("core.ownership")
local manifest = require("core.manifest")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local function makeMod(id, saveNamespace, storageRoot, dir)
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
        fs = fs,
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
