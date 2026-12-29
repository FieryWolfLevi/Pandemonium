local Registry = require("core.registry")
local json = require("core.json")
local ownership = require("core.ownership")
local fs = require("core.fs")
local faults = require("fault_fs")
local test, eq = T.test, T.eq

local function makeEnv()
    local root = T.tmpdir()
    local mods = root .. "Mods/"
    local pak = root .. "Paks/"
    local cfg = root .. "config/"
    os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
    local paths = {
        mods = mods, pak = pak, config = cfg,
        storage = cfg .. "storage/",
        state = cfg .. "state.json",
        savebackup = root .. "savebackup/",
        dump = root .. "dump/",
    }
    local reg = Registry.new({
        modsRoot = mods,
        pakDir = pak,
        steamManifest = false,
        paths = paths,
    })
    return reg, mods, pak, cfg, paths
end

local function runReload(reg, mode)
    if mode == "sync" then return reg.reload() end
    local job = assert(reg.startReload(), "startReload must return a job")
    local res, done, steps = nil, false, 0
    repeat
        steps = steps + 1
        res, done = job.step()
    until done or steps > 500
    eq(done, true, "sliced reload did not finish")
    eq(reg.isReloading(), false, "reload state must clear after job completion")
    return res
end

local function writeMod(mods, id, manifest, luaCode, extraFiles)
    local mf = { format = 1, id = id, name = id, version = "1.0.0", api = "^1.0", lua = "main.lua" }
    for k, v in pairs(manifest or {}) do mf[k] = v end
    T.write(mods .. id .. "/mod.json", json.encode(mf))
    if luaCode ~= nil then
        T.write(mods .. id .. "/" .. (mf.lua or "main.lua"), luaCode)
    end
    for name, content in pairs(extraFiles or {}) do
        T.write(mods .. id .. "/" .. name, content)
    end
end

local function removeModDir(mods, id)
    os.execute("rm -rf '" .. mods .. id .. "'")
end

local function listHas(reg, id)
    for _, item in ipairs(reg.list() or {}) do
        if item.id == id then return true end
    end
    return false
end

test("reload: valid Lua/data change reloads with reverse-order cleanup and soak safety", function()
    local reg, mods = makeEnv()
    _G.__TEST_RELOAD_LOG = {}
    writeMod(mods, "Alpha", {}, [[
        __TEST_RELOAD_LOG[#__TEST_RELOAD_LOG + 1] = "alpha:load:v1"
        Mod.events.on("Beta:ping", function(x) __TEST_RELOAD_LOG[#__TEST_RELOAD_LOG + 1] = "alpha:v1:" .. tostring(x) end)
        Mod.onTitleScreen(function() __TEST_RELOAD_LOG[#__TEST_RELOAD_LOG + 1] = "alpha:title:v1" end)
    ]], { ["data/items.json"] = '{"ok":true}' })
    writeMod(mods, "Beta", { dependencies = { "Alpha" } }, [[
        __TEST_RELOAD_LOG[#__TEST_RELOAD_LOG + 1] = "beta:load:v1"
        Mod.events.emit("ping", 1)
    ]])

    reg.boot()
    eq(_G.__TEST_RELOAD_LOG[1], "alpha:load:v1")
    eq(_G.__TEST_RELOAD_LOG[2], "beta:load:v1")
    eq(_G.__TEST_RELOAD_LOG[3], "alpha:v1:1")

    -- Simulate title widget
    local fakeTitle = { IsValid = function() return true end, GetAddress = function() return "0x1" end, GetFullName = function() return "WB_Title_C_1" end }
    reg.fireTitleScreen(fakeTitle)
    eq(_G.__TEST_RELOAD_LOG[4], "alpha:title:v1")

    -- Update Alpha to v2 and reload repeatedly (B08 soak check)
    for i = 2, 11 do
        _G.__TEST_RELOAD_LOG = {}
        writeMod(mods, "Alpha", {}, string.format([[
            __TEST_RELOAD_LOG[#__TEST_RELOAD_LOG + 1] = "alpha:load:v%d"
            Mod.events.on("Beta:ping", function(x) __TEST_RELOAD_LOG[#__TEST_RELOAD_LOG + 1] = "alpha:v%d:" .. tostring(x) end)
            Mod.onTitleScreen(function() __TEST_RELOAD_LOG[#__TEST_RELOAD_LOG + 1] = "alpha:title:v%d" end)
        ]], i, i, i), { ["data/items.json"] = '{"ok":true}' })

        local res = reg.reload()
        eq(res.ok, true, tostring(res.reason))
        eq(res.status, "reloaded")
        eq(res.restartRequired, false)
        eq(res.reloaded, 2)
        -- Only the new v_i handler should run (no leaked v_{i-1} handlers)
        eq(_G.__TEST_RELOAD_LOG[1], "alpha:load:v" .. i)
        eq(_G.__TEST_RELOAD_LOG[2], "beta:load:v1")
        eq(_G.__TEST_RELOAD_LOG[3], "alpha:v" .. i .. ":1")
        eq(_G.__TEST_RELOAD_LOG[4], "alpha:title:v" .. i)
        eq(#_G.__TEST_RELOAD_LOG, 4)
    end
    _G.__TEST_RELOAD_LOG = nil
end)

test("reload: invalid Lua syntax or JSON is rejected before teardown leaving running state intact", function()
    local reg, mods = makeEnv()
    _G.__TEST_SYNTAX_STATE = { active = true, count = 0 }
    writeMod(mods, "GoodMod", {}, [[
        __TEST_SYNTAX_STATE.count = __TEST_SYNTAX_STATE.count + 1
        Mod.events.on("tick", function() __TEST_SYNTAX_STATE.ticked = true end)
    ]])
    reg.boot()
    eq(__TEST_SYNTAX_STATE.count, 1)

    -- Write broken Lua syntax
    writeMod(mods, "GoodMod", {}, "local x = (")
    local res = reg.reload()
    eq(res.ok, false)
    eq(res.status, "validation_failed")
    eq(res.restartRequired, false)
    T.contains(res.reason, "syntax error")
    -- Previous handler must still be active and count must not have changed
    eq(__TEST_SYNTAX_STATE.count, 1)

    -- Restore valid Lua, break JSON data file
    writeMod(mods, "GoodMod", {}, [[
        __TEST_SYNTAX_STATE.count = __TEST_SYNTAX_STATE.count + 1
    ]], { ["items.json"] = "{broken json" })
    local res2 = reg.reload()
    eq(res2.ok, false)
    eq(res2.status, "validation_failed")
    eq(res2.restartRequired, false)
    T.contains(res2.reason, "items.json")
    eq(__TEST_SYNTAX_STATE.count, 1)
    _G.__TEST_SYNTAX_STATE = nil
end)

test("reload: irreversible changes (paks, early-stage edits, cleanup failures) require restart", function()
    local reg, mods = makeEnv()
    _G.__TEST_IRREV = { early = 0, ready = 0 }
    writeMod(mods, "EarlyMod", { loadStage = "early" }, "__TEST_IRREV.early = __TEST_IRREV.early + 1")
    writeMod(mods, "ReadyMod", {}, "__TEST_IRREV.ready = __TEST_IRREV.ready + 1")

    reg.bootEarly()
    reg.boot()
    eq(__TEST_IRREV.early, 1)
    eq(__TEST_IRREV.ready, 1)

    -- Unchanged early mod does NOT block reloading ReadyMod
    writeMod(mods, "ReadyMod", {}, "__TEST_IRREV.ready = __TEST_IRREV.ready + 10")
    local okRes = reg.reload()
    eq(okRes.ok, true)
    eq(__TEST_IRREV.early, 1)
    eq(__TEST_IRREV.ready, 11)

    -- Modifying early mod triggers restart_required
    writeMod(mods, "EarlyMod", { loadStage = "early" }, "__TEST_IRREV.early = 999")
    local earlyRes = reg.reload()
    eq(earlyRes.ok, false)
    eq(earlyRes.status, "restart_required")
    eq(earlyRes.restartRequired, true)
    eq(reg.restartRequired(), true)
    T.contains(earlyRes.reason, "early-stage")

    -- Adding a pak set to ReadyMod triggers restart_required
    local reg2, mods2 = makeEnv()
    writeMod(mods2, "PakMod", {}, "return true")
    reg2.boot()
    T.write(mods2 .. "PakMod/paks/test_P.pak", "pak")
    T.write(mods2 .. "PakMod/paks/test_P.utoc", "utoc")
    T.write(mods2 .. "PakMod/paks/test_P.ucas", "ucas")
    local pakRes = reg2.reload()
    eq(pakRes.ok, false)
    eq(pakRes.status, "restart_required")
    eq(pakRes.restartRequired, true)
    T.contains(pakRes.reason, "pak")

    -- Test markIrreversible guard
    local reg4, mods4 = makeEnv()
    writeMod(mods4, "IrrevMod", {}, [[
        local own = require("core.ownership")
        own.markIrreversible({ id = Mod.id }, "test")
    ]])
    reg4.boot()
    local infoList = reg4.list()
    eq(#infoList, 1)
    _G.__TEST_IRREV = nil
end)

test("reload: validates loadAfter cycles, stage ordering, and id collisions", function()
    local reg, mods = makeEnv()
    writeMod(mods, "Alpha", {}, "return true")
    writeMod(mods, "Beta", {}, "return true")
    reg.boot()

    -- Create a loadAfter cycle on disk
    T.write(mods .. "Alpha/mod.json", json.encode({ format = 1, id = "Alpha", name = "Alpha", version = "1.0.0", loadAfter = { "Beta" } }))
    T.write(mods .. "Beta/mod.json", json.encode({ format = 1, id = "Beta", name = "Beta", version = "1.0.0", loadAfter = { "Alpha" } }))
    local resCyc = reg.reload()
    eq(resCyc.ok, false)
    eq(resCyc.status, "validation_failed")
    T.contains(resCyc.reason, "circular")

    -- Case-insensitive collision on disk
    T.write(mods .. "Alpha/mod.json", json.encode({ format = 1, id = "Alpha", name = "Alpha", version = "1.0.0" }))
    T.write(mods .. "Beta/mod.json", json.encode({ format = 1, id = "Beta", name = "Beta", version = "1.0.0" }))
    writeMod(mods, "alpha", {}, "return true")
    local resCol = reg.reload()
    eq(resCol.ok, false, resCol.reason)
    eq(resCol.status, "validation_failed", resCol.reason)
    T.contains(resCol.reason, "collides")
end)

test("reload: main.lua binds Ctrl+R only when state.json has debug=true", function()
    local saved = {}
    local names = { "RegisterHook", "NotifyOnNewObject", "ExecuteInGameThread", "ExecuteWithDelay",
        "FindAllOf", "FindFirstOf", "RegisterKeyBind", "ModifierKey", "Key", "print", "LoopAsync" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end

    local boundKeys = {}
    _G.RegisterHook = function() return 1, 1 end
    _G.NotifyOnNewObject = function() return 1 end
    _G.ExecuteInGameThread = function(f) f() end
    _G.ExecuteWithDelay = function() end
    _G.FindAllOf = function() return {} end
    _G.FindFirstOf = function() return nil end
    _G.RegisterKeyBind = function(k, mods, cb)
        boundKeys[#boundKeys + 1] = { key = k, mods = mods, cb = cb }
        return #boundKeys
    end
    _G.LoopAsync = function() return 1 end
    _G.ModifierKey = { CONTROL = 1, SHIFT = 2, ALT = 3 }
    _G.Key = { F5 = 1, F6 = 2, F7 = 3, A = 4, R = 82, ESCAPE = 27 }
    _G.print = function() end

    local oldP = { mods = PNDM.paths.mods, pak = PNDM.paths.pak, state = PNDM.paths.state }
    local tmp = T.tmpdir()
    PNDM.paths.state = tmp .. "state.json"
    PNDM.paths.mods = tmp .. "Mods/"
    PNDM.paths.pak = tmp .. "Paks/"
    T.write(PNDM.paths.state, '{"debug":true,"enabled":{},"order":[]}')

    local seenG = {}
    for k in pairs(_G) do seenG[k] = true end

    package.loaded["ui.title_menu"] = nil
    package.loaded["core.registry"] = nil
    assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/main.lua"))()

    local foundCtrlR = false
    for _, b in ipairs(boundKeys) do
        if b.key == 82 and type(b.mods) == "table" and b.mods[1] == 1 then
            foundCtrlR = true
            -- Trigger Ctrl+R callback
            b.cb()
        end
    end
    T.truthy(foundCtrlR, "Ctrl+R keybind must be registered when debug=true")

    for _, n in ipairs(names) do _G[n] = saved[n] end
    for k in pairs(_G) do if not seenG[k] then _G[k] = nil end end
    PNDM.paths.mods, PNDM.paths.pak, PNDM.paths.state = oldP.mods, oldP.pak, oldP.state
    for _, m in ipairs({ "ui.title_menu", "core.registry" }) do package.loaded[m] = nil end
end)

test("reload: repeated hot reloads do not leak hooks, notifies, early subscriptions, or Lua heap", function()
    local saved = {}
    local names = { "RegisterHook", "UnregisterHook", "NotifyOnNewObject", "UnregisterNotify",
        "ExecuteInGameThread", "ExecuteWithDelay", "FindAllOf", "FindFirstOf", "StaticFindObject", "GetObjectFunctions" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end

    local nextId = 0
    local hooks, notifies, delays = {}, {}, {}
    _G.RegisterHook = function(path, pre, post)
        nextId = nextId + 1
        hooks[nextId] = { path = path, pre = pre, post = post }
        return nextId, 0
    end
    _G.UnregisterHook = function(id) hooks[id] = nil; return true end
    _G.NotifyOnNewObject = function(cls, fn)
        nextId = nextId + 1
        notifies[nextId] = { cls = cls, fn = fn }
        return nextId
    end
    _G.UnregisterNotify = function(id) notifies[id] = nil; return true end
    _G.ExecuteWithDelay = function(_, fn) delays[#delays + 1] = fn; return #delays end
    _G.ExecuteInGameThread = function(fn) fn() end
    _G.FindAllOf = function() return {} end
    _G.FindFirstOf = function() return nil end
    _G.StaticFindObject = function() return nil end
    _G.GetObjectFunctions = function() return {} end

    local function count(tbl)
        local n = 0
        for _ in pairs(tbl) do n = n + 1 end
        return n
    end

    local ok, err = pcall(function()
        local lifecycle = require("api.lifecycle")
        lifecycle.reset()
        local reg, mods = makeEnv()
        _G.__SOAK_PONGS = {}
        writeMod(mods, "EarlyDriver", { loadStage = "early" }, [[
            Mod.events.on("Target:pong", function(v) __SOAK_PONGS[#__SOAK_PONGS + 1] = v end)
            __SOAK_PONGS.emit = function() Mod.events.emit("ping") end
        ]])
        writeMod(mods, "Target", {}, [[
            Mod.timer.every(5000, function() end)
            Mod.events.on("EarlyDriver:ping", function() Mod.events.emit("pong", 1) end)
        ]])
        reg.bootEarly()
        reg.boot()

        local baseHooks = count(hooks)
        local baseNotifies = count(notifies)

        local kb5
        for i = 1, 30 do
            writeMod(mods, "Target", {}, string.format([[
                Mod.timer.every(5000, function() end)
                Mod.events.on("EarlyDriver:ping", function() Mod.events.emit("pong", %d) end)
            ]], i + 1))
            local res = reg.reload()
            eq(res.ok, true, tostring(res.reason))
            local q = delays
            delays = {}
            for _, fn in ipairs(q) do pcall(fn) end
            for k in ipairs(_G.__SOAK_PONGS) do _G.__SOAK_PONGS[k] = nil end
            _G.__SOAK_PONGS.emit()
            eq(#_G.__SOAK_PONGS, 1)
            eq(_G.__SOAK_PONGS[1], i + 1)
            if i == 5 then
                collectgarbage("collect"); collectgarbage("collect")
                kb5 = collectgarbage("count")
            end
        end

        collectgarbage("collect"); collectgarbage("collect")
        local kb30 = collectgarbage("count")
        eq(count(hooks), baseHooks, "hook registrations must stay constant across reloads")
        eq(count(notifies), baseNotifies, "notify registrations must stay constant across reloads")
        T.truthy((kb30 - kb5) < 64, string.format("Lua heap grew too much across 25 reloads: +%.2f KB", kb30 - kb5))
        lifecycle.reset()
    end)

    _G.__SOAK_PONGS = nil
    _G.__SOAK_DRIVER_EMIT = nil
    for _, n in ipairs(names) do _G[n] = saved[n] end
    if not ok then error(err, 0) end
end)

test("reload: native scanReloadFiles fast-path validates without shelling out to listDirs/listFiles", function()
    local reloadMod = require("core.reload")
    local listCalls = 0
    local files = {
        ["/mods/Good/mod.json"] = '{"format":1,"id":"Good","name":"Good","version":"1.0.0","api":"^1.0","lua":"main.lua"}',
        ["/mods/Good/main.lua"] = "return true",
        ["/mods/Good/nested/items.json"] = '{"ok":true}',
    }
    local cachedDirs
    local fakeFs = {
        exists = function(p) return files[p] ~= nil end,
        read = function(p) return files[p] end,
        size = function(p) return files[p] and #files[p] or nil end,
        listDirs = function() listCalls = listCalls + 1; return {} end,
        listFiles = function() listCalls = listCalls + 1; return {} end,
        dirExists = function(p) return p == "/mods/Good" end,
        cacheLiveDirs = function(_, dirs) cachedDirs = dirs end,
        scanReloadFiles = function(dir)
            if dir == "/mods/" then
                return {
                    ["Good/mod.json"] = "1:0:10",
                    ["Good/main.lua"] = "1:0:11",
                    ["Good/nested/items.json"] = "1:0:11",
                }
            end
            return nil
        end,
    }
    local res = reloadMod.validate({
        fs = fakeFs,
        modsRoot = "/mods/",
        pakDir = "/paks/",
        state = { enabled = { Good = true }, order = { "Good" } },
        currentMods = {},
        bootPaks = {},
        apiVersion = "1.4.0",
    })
    eq(res.ok, true, tostring(res.reason))
    eq(listCalls, 0, "native scanReloadFiles fast-path must not call listDirs/listFiles for non-pak mods")
    eq(#(cachedDirs or {}), 1)
    eq(cachedDirs[1], "Good")

    -- Broken JSON in nested file is still caught via pre-scanned list
    files["/mods/Good/nested/items.json"] = "{broken"
    local bad = reloadMod.validate({
        fs = fakeFs,
        modsRoot = "/mods/",
        pakDir = "/paks/",
        state = { enabled = { Good = true }, order = { "Good" } },
        currentMods = {},
        bootPaks = {},
        apiVersion = "1.4.0",
    })
    eq(bad.ok, false)
    eq(bad.status, "validation_failed")
    T.contains(bad.reason, "nested/items.json")
end)

test("reload: sliced startReload yields across mods, rejects concurrent starts and keeps state on validation failure", function()
    local reg, mods = makeEnv()
    _G.__SLICED_LOG = {}
    writeMod(mods, "Alpha", {}, [[
        __SLICED_LOG[#__SLICED_LOG + 1] = "alpha:v1"
        Mod.onTitleScreen(function() __SLICED_LOG[#__SLICED_LOG + 1] = "alpha:title" end)
    ]])
    writeMod(mods, "Beta", {}, [[
        __SLICED_LOG[#__SLICED_LOG + 1] = "beta:v1"
    ]])
    reg.boot()
    local title = { IsValid = function() return true end, GetAddress = function() return "0xa" end,
        GetFullName = function() return "WB_Title_C_S" end }
    reg.fireTitleScreen(title)
    _G.__SLICED_LOG = {}

    writeMod(mods, "Alpha", {}, [[
        __SLICED_LOG[#__SLICED_LOG + 1] = "alpha:v2"
        Mod.onTitleScreen(function() __SLICED_LOG[#__SLICED_LOG + 1] = "alpha:title:v2" end)
    ]])
    writeMod(mods, "Beta", {}, "__SLICED_LOG[#__SLICED_LOG + 1] = 'beta:v2'")
    local job = assert(reg.startReload(), "startReload must return a job")
    eq(reg.isReloading(), true)
    local job2, busy = reg.startReload()
    eq(job2, nil); eq(busy.status, "busy")
    eq(reg.reload().status, "busy")
    local _, toggleErr = reg.setEnabled("Alpha", false)
    T.contains(toggleErr, "reload in progress")
    eq(reg.get("Alpha").enabled, true)

    local steps, res, done = 0, nil, false
    repeat
        steps = steps + 1
        res, done = job.step()
    until done or steps > 500
    eq(done, true)
    T.truthy(steps > 1, "reload must yield between mods, got " .. steps .. " step(s)")
    eq(res.ok, true, tostring(res.reason))
    eq(res.status, "reloaded")
    eq(reg.isReloading(), false)
    T.contains(table.concat(res.mods or {}, ","), "Alpha")
    T.contains(table.concat(res.mods or {}, ","), "Beta")
    local logged = table.concat(_G.__SLICED_LOG, ",")
    T.contains(logged, "alpha:v2")
    T.contains(logged, "beta:v2")
    T.contains(logged, "alpha:title:v2")
    T.falsy(logged:find("alpha:v1", 1, true), "old handler must not stay active")
    T.falsy(logged:find("beta:v1", 1, true), "old beta handler must not stay active")

    -- A broken edit is rejected before any teardown; the previous handlers keep working.
    local stable = #_G.__SLICED_LOG
    writeMod(mods, "Alpha", {}, "local x = (")
    local badJob = assert(reg.startReload())
    local badRes, badDone
    repeat badRes, badDone = badJob.step() until badDone
    eq(badRes.ok, false); eq(badRes.status, "validation_failed")
    T.contains(badRes.reason, "Alpha")
    T.contains(badRes.reason, "syntax error")
    eq(badRes.errors[1].id, "Alpha")
    eq(#_G.__SLICED_LOG, stable, "rejected reload must not rerun or tear down working mods")
    -- previous Beta handler still active (it writes on reload only, so call a fresh title)
    local title2 = { IsValid = function() return true end, GetAddress = function() return "0xb" end,
        GetFullName = function() return "WB_Title_C_S2" end }
    reg.fireTitleScreen(title2)
    T.contains(table.concat(_G.__SLICED_LOG, ","), "alpha:title:v2", "old Alpha title handler must still work")
    _G.__SLICED_LOG = nil
end)

test("reload: sliced config edits after validation yield or during teardown are rejected before mutation", function()
    local reg, mods, pak, cfg, paths = makeEnv()
    _G.__EDGE = { loads = 0 }
    local function edgeMain()
        return [[
            __EDGE = __EDGE or {}
            __EDGE.loads = (__EDGE.loads or 0) + 1
            __EDGE.set = function(key, value) return Mod.config.set(key, value) end
            _PNDMOwnDelegate(function()
                if __EDGE.attemptTeardown then
                    __EDGE.attemptTeardown = false
                    local ok, err = Mod.config.set("speed", 9)
                    __EDGE.teardownOk, __EDGE.teardownErr = ok, err
                end
            end)
        ]]
    end
    writeMod(mods, "Alpha", { settings = {
        { key = "speed", type = "number", default = 2, min = 0, max = 10, step = 1 },
        { key = "extra", type = "number", default = 1, min = 0, max = 10, step = 1 },
    } }, edgeMain())
    reg.boot()
    eq(__EDGE.loads, 1)
    local alphaConfig = mods .. "Alpha/config.json"

    -- NewCfg is absent at boot; its first load happens in R.loadAll after the
    -- reload has finished old-generation teardown. Its initialization write is
    -- legitimate and must be preserved on disk and in the reloaded instance.
    _G.__NEWCFG = { loads = 0 }
    writeMod(mods, "NewCfg", { settings = {
        { key = "extra", type = "number", default = 1, min = 0, max = 10, step = 1 },
    } }, [[
        __NEWCFG.loads = __NEWCFG.loads + 1
        local ok, err = Mod.config.set("extra", 7)
        __NEWCFG.ok, __NEWCFG.err = ok, err
    ]])

    local job = assert(reg.startReload(), "startReload must return a job")
    local res, done = job.step()
    eq(done, false, "first sliced step must yield before validation finishes")
    -- External and old-instance edits after the first sliced yield are unsafe:
    -- reject before mutating values, dirty state or disk bytes.
    local beforeDisk = T.read(alphaConfig)
    local setOk, setErr = reg.setSetting("Alpha", "speed", 4)
    eq(setOk, false)
    T.contains(tostring(setErr), "reload in progress")
    local oldSetOk, oldSetErr = __EDGE.set("speed", 5)
    eq(oldSetOk, false)
    T.contains(tostring(oldSetErr), "reload in progress")
    eq(reg.getSetting("Alpha", "speed"), 2, "rejected edit must not mutate pending values")
    T.falsy(reg.get("Alpha").configDirty, "rejected edit must not dirty the old instance")
    eq(T.read(alphaConfig), beforeDisk, "rejected edit must not write config.json")

    -- The old instance attempts a config write from its teardown cleanup.
    __EDGE.attemptTeardown = true
    local steps = 0
    while not done and steps < 500 do
        steps = steps + 1
        res, done = job.step()
    end
    eq(done, true, "sliced reload must finish")
    eq(res.ok, true, tostring(res.reason))
    eq(res.status, "reloaded")
    eq(__EDGE.teardownOk, false, "teardown edit must be rejected")
    T.contains(tostring(__EDGE.teardownErr), "reload in progress")
    eq(__NEWCFG.loads, 1, "new mod loads once during R.loadAll")
    eq(__NEWCFG.ok, true, tostring(__NEWCFG.err))
    eq(reg.getSetting("Alpha", "speed"), 2, "old edit must not leak into new Alpha")
    eq(reg.getSetting("Alpha", "extra"), 1)
    eq(reg.getSetting("NewCfg", "extra"), 7, "new-generation init write is preserved")
    local diskNew = json.decode(T.read(mods .. "NewCfg/config.json"))
    eq(diskNew.extra, 7)
    eq(T.read(alphaConfig), beforeDisk, "old-generation writes must not touch Alpha disk config")

    local postOk, postErr = reg.setSetting("Alpha", "speed", 3)
    T.truthy(postOk, postErr)
    eq(reg.getSetting("Alpha", "speed"), 3, "post-reload edits work normally")
    eq(json.decode(T.read(alphaConfig)).speed, 3)
    local reg2 = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
    reg2.boot()
    eq(reg2.getSetting("NewCfg", "extra"), 7)
    eq(reg2.getSetting("Alpha", "speed"), 3)
    _G.__EDGE = nil
    _G.__NEWCFG = nil
end)

test("reload: cleanup failure marks only that mod pending restart while other mods reload and keep working", function()
    local reg, mods = makeEnv()
    _G.__CLFAIL = { loads = 0, titles = 0, cleanups = 0, aLoads = 0 }
    writeMod(mods, "BrokenCleanup", {}, [[
        __CLFAIL.aLoads = __CLFAIL.aLoads + 1
        _PNDMOwnDelegate(function() error("cleanup boom") end)
    ]])
    writeMod(mods, "Healthy", { settings = { { key = "n", type = "number", default = 2 } } }, [[
        __CLFAIL.loads = __CLFAIL.loads + 1
        Mod.onTitleScreen(function() __CLFAIL.titles = __CLFAIL.titles + 1 end)
        _PNDMOwnDelegate(function() __CLFAIL.cleanups = __CLFAIL.cleanups + 1 end)
    ]])
    reg.boot()
    local okSet, setErr = reg.setSetting("Healthy", "n", 5)
    T.truthy(okSet, setErr)
    local title = { IsValid = function() return true end, GetAddress = function() return "0xc" end,
        GetFullName = function() return "WB_Title_C_C" end }
    reg.fireTitleScreen(title)
    eq(__CLFAIL.loads, 1); eq(__CLFAIL.titles, 1); eq(__CLFAIL.aLoads, 1)

    writeMod(mods, "BrokenCleanup", {}, [[
        __CLFAIL.aLoads = __CLFAIL.aLoads + 10
        _PNDMOwnDelegate(function() error("cleanup boom") end)
    ]])
    writeMod(mods, "Healthy", { settings = { { key = "n", type = "number", default = 2 } } }, [[
        __CLFAIL.loads = __CLFAIL.loads + 1
        Mod.onTitleScreen(function() __CLFAIL.titles = __CLFAIL.titles + 1 end)
        _PNDMOwnDelegate(function() __CLFAIL.cleanups = __CLFAIL.cleanups + 1 end)
    ]])
    local job = assert(reg.startReload())
    local res, done, steps = nil, false, 0
    repeat steps = steps + 1; res, done = job.step() until done or steps > 500
    eq(done, true); T.truthy(steps > 1)
    eq(res.ok, false); eq(res.status, "cleanup_failed"); eq(res.restartRequired, true)
    eq(res.errors[1].id, "BrokenCleanup")
    T.contains(res.reason, "BrokenCleanup")
    T.contains(res.reason, "cleanup boom")
    eq(res.reloaded, 1); T.contains(table.concat(res.mods or {}, ","), "Healthy")
    eq(reg.get("BrokenCleanup").state, "pending_restart")
    T.contains(reg.get("BrokenCleanup").error, "cleanup boom")
    eq(reg.get("Healthy").state, "loaded")
    eq(reg.get("Healthy").enabled, true)
    eq(reg.getSetting("Healthy", "n"), 5)
    eq(__CLFAIL.loads, 2, "healthy mod must reload after another mod's cleanup failed")
    eq(__CLFAIL.titles, 2, "healthy mod title callback must fire again")
    eq(__CLFAIL.aLoads, 1, "failed mod must not run its new code")
    eq(__CLFAIL.cleanups, 1, "healthy cleanup ran once during reload")

    -- Later reloads are blocked as restart_required until restart; Healthy keeps working.
    local res2 = reg.reload()
    eq(res2.ok, false); eq(res2.status, "restart_required"); eq(res2.restartRequired, true)
    T.contains(res2.reason, "BrokenCleanup")
    eq(reg.get("Healthy").state, "loaded")
    eq(reg.getSetting("Healthy", "n"), 5)
    local title2 = { IsValid = function() return true end, GetAddress = function() return "0xd" end,
        GetFullName = function() return "WB_Title_C_C2" end }
    reg.fireTitleScreen(title2)
    eq(__CLFAIL.titles, 3, "healthy title callback must stay active after failed reload")
    _G.__CLFAIL = nil
end)

test("reload: multiple cleanup failures keep every other mod working and mark all failed ids", function()
    local reg, mods = makeEnv()
    _G.__MFAIL = { healthyLoads = 0, healthyTitles = 0 }
    writeMod(mods, "FailOne", {}, [[
        _PNDMOwnDelegate(function() error("one boom") end)
    ]])
    writeMod(mods, "FailTwo", {}, [[
        _PNDMOwnDelegate(function() return false, "two boom" end)
    ]])
    writeMod(mods, "Healthy", {}, [[
        __MFAIL.healthyLoads = __MFAIL.healthyLoads + 1
        Mod.onTitleScreen(function() __MFAIL.healthyTitles = __MFAIL.healthyTitles + 1 end)
    ]])
    reg.boot()
    writeMod(mods, "FailOne", {}, [[
        _PNDMOwnDelegate(function() error("one boom") end)
    ]])
    writeMod(mods, "FailTwo", {}, [[
        _PNDMOwnDelegate(function() return false, "two boom" end)
    ]])
    writeMod(mods, "Healthy", {}, [[
        __MFAIL.healthyLoads = __MFAIL.healthyLoads + 1
        Mod.onTitleScreen(function() __MFAIL.healthyTitles = __MFAIL.healthyTitles + 1 end)
    ]])
    local res = reg.reload()
    eq(res.ok, false); eq(res.status, "cleanup_failed"); eq(res.restartRequired, true)
    eq(#res.errors, 2)
    local ids = {}
    for _, e in ipairs(res.errors) do ids[e.id] = true end
    T.truthy(ids.FailOne and ids.FailTwo)
    eq(res.reloaded, 1)
    eq(reg.get("FailOne").state, "pending_restart")
    eq(reg.get("FailTwo").state, "pending_restart")
    eq(reg.get("Healthy").state, "loaded")
    eq(__MFAIL.healthyLoads, 2)
    local title = { IsValid = function() return true end, GetAddress = function() return "0xe" end,
        GetFullName = function() return "WB_Title_C_M" end }
    reg.fireTitleScreen(title)
    eq(__MFAIL.healthyTitles, 1)
    _G.__MFAIL = nil
end)

test("reload: no mods, disabled-only mods and a disabled broken mod never block enabled reloads", function()
    local reg = makeEnv()
    reg.boot()
    local empty = reg.reload()
    eq(empty.ok, true, tostring(empty.reason)); eq(empty.status, "reloaded")
    eq(empty.reloaded, 0); eq(#empty.mods, 0)

    local reg2, mods2, _, cfg2 = makeEnv()
    writeMod(mods2, "Broken", {}, "local x = (")
    T.write(cfg2 .. "state.json", '{"enabled":{"Broken":false},"order":["Broken"]}')
    reg2.boot()
    eq(reg2.get("Broken").state, "disabled")
    local res = reg2.reload()
    eq(res.ok, true, tostring(res.reason)); eq(res.status, "reloaded"); eq(res.reloaded, 0)
    eq(reg2.get("Broken").state, "disabled")

    _G.__GOOD_AFTER_DISABLED = { n = 0 }
    writeMod(mods2, "Good", {}, "__GOOD_AFTER_DISABLED.n = __GOOD_AFTER_DISABLED.n + 1")
    local res2 = reg2.reload()
    eq(res2.ok, true, tostring(res2.reason)); eq(res2.reloaded, 1)
    T.contains(table.concat(res2.mods or {}, ","), "Good")
    eq(_G.__GOOD_AFTER_DISABLED.n, 1)
    eq(reg2.get("Broken").state, "disabled")
    eq(reg2.get("Good").state, "loaded")
    _G.__GOOD_AFTER_DISABLED = nil
end)

test("reload: dirty state from failed disable blocks sync and sliced reload until retry", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        local reg, mods, pak, cfg, paths = makeEnv()
        _G.__REL_DIS = { loads = {}, cleanups = {}, titles = {} }
        writeMod(mods, "Toggle", {}, [[
            table.insert(__REL_DIS.loads, "Toggle")
            Mod.onTitleScreen(function() table.insert(__REL_DIS.titles, "Toggle") end)
            _PNDMOwnDelegate(function() table.insert(__REL_DIS.cleanups, "Toggle") end)
        ]])
        writeMod(mods, "Other", {}, [[
            table.insert(__REL_DIS.loads, "Other")
            Mod.onTitleScreen(function() table.insert(__REL_DIS.titles, "Other") end)
            _PNDMOwnDelegate(function() table.insert(__REL_DIS.cleanups, "Other") end)
        ]])
        reg.boot()
        local title = { IsValid = function() return true end, GetAddress = function() return "0xd1" end,
            GetFullName = function() return "WB_Title_C_RelDis1" end }
        reg.fireTitleScreen(title)
        _G.__REL_DIS.loads, _G.__REL_DIS.cleanups, _G.__REL_DIS.titles = {}, {}, {}

        local statePath = cfg .. "state.json"
        local before = T.read(statePath)
        local setRes, setErr
        faults.with({
            open = faults.open(statePath .. ".tmp", "wb", "close-error", {
                message = "injected reload state close failure",
            }),
        }, function()
            setRes, setErr = reg.setEnabled("Toggle", false)
        end)
        eq(type(setRes), "table")
        T.contains(tostring(setErr), "injected reload state close failure")
        eq(reg.get("Toggle").enabled, false)
        eq(reg.get("Toggle").state, "disabled")
        eq(T.read(statePath), before, "failed disable keeps previous state file")
        eq(#_G.__REL_DIS.loads, 0)
        local cleanupsAfterDisable = #_G.__REL_DIS.cleanups
        eq(cleanupsAfterDisable, 1, "failed disable runs the disabled mod cleanup once")

        local res = runReload(reg, mode)
        eq(res.ok, false)
        eq(res.status, "unsaved_changes")
        T.contains(tostring(res.reason), "state.json")
        eq(reg.get("Toggle").enabled, false)
        eq(reg.get("Toggle").state, "disabled")
        eq(T.read(statePath), before, "blocked reload must not overwrite state file")
        eq(#_G.__REL_DIS.loads, 0, "blocked reload must not reload mods")
        eq(#_G.__REL_DIS.cleanups, cleanupsAfterDisable, "blocked reload must not tear down mods")
        eq(#_G.__REL_DIS.titles, 0)

        local retryRes, retryErr = reg.setEnabled("Toggle", false)
        eq(type(retryRes), "table")
        eq(retryErr, nil)
        local saved = json.decode(T.read(statePath))
        eq(saved.enabled.Toggle, false, "explicit retry persists disabled state")
        local res2 = runReload(reg, mode)
        eq(res2.ok, true, tostring(res2.reason))
        eq(res2.status, "reloaded")
        eq(reg.get("Toggle").enabled, false)
        eq(reg.get("Toggle").state, "disabled")
        eq(reg.get("Other").state, "loaded")
        T.contains(table.concat(_G.__REL_DIS.loads, ","), "Other")
        T.falsy(table.concat(_G.__REL_DIS.loads, ","):find("Toggle", 1, true))

        -- clean externally changed state is read on reload, not overwritten by stale memory
        local external = json.decode(T.read(statePath))
        external.enabled.Other = false
        T.write(statePath, json.encode(external) .. "\n")
        local res3 = runReload(reg, mode)
        eq(res3.ok, true, tostring(res3.reason))
        eq(reg.get("Other").enabled, false)
        eq(reg.get("Other").state, "disabled")
        local disk = json.decode(T.read(statePath))
        eq(disk.enabled.Other, false, "clean external state edit preserved")
        local reg2 = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
        reg2.boot()
        eq(reg2.get("Toggle").enabled, false)
        eq(reg2.get("Other").enabled, false)
    end
    _G.__REL_DIS = nil
end)

test("reload: dirty config from failed setSetting blocks sync and sliced reload until retry", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        local reg, mods, pak, cfg, paths = makeEnv()
        _G.__REL_CFG = { loads = 0, cleanups = 0, titles = 0 }
        writeMod(mods, "Cfg", { settings = {
            { key = "speed", type = "number", default = 2, min = 0, max = 10, step = 1 },
            { key = "extra", type = "number", default = 3, min = 0, max = 10, step = 1 },
        } }, [[
            __REL_CFG.loads = __REL_CFG.loads + 1
            Mod.onTitleScreen(function() __REL_CFG.titles = __REL_CFG.titles + 1 end)
            _PNDMOwnDelegate(function() __REL_CFG.cleanups = __REL_CFG.cleanups + 1 end)
        ]])
        reg.boot()
        T.truthy(reg.setSetting("Cfg", "speed", 4))
        local title = { IsValid = function() return true end, GetAddress = function() return "0xd2" end,
            GetFullName = function() return "WB_Title_C_RelCfg1" end }
        reg.fireTitleScreen(title)
        _G.__REL_CFG.loads, _G.__REL_CFG.cleanups, _G.__REL_CFG.titles = 0, 0, 0
        local configPath = mods .. "Cfg/config.json"
        local before = T.read(configPath)
        local ok, err
        faults.with({
            open = faults.open(configPath .. ".tmp", "wb", "close-error", {
                message = "injected reload config close failure",
            }),
        }, function()
            ok, err = reg.setSetting("Cfg", "extra", 7)
        end)
        eq(ok, false)
        T.contains(tostring(err), "injected reload config close failure")
        eq(reg.getSetting("Cfg", "extra"), 7)
        eq(T.read(configPath), before, "failed config save keeps previous config file")

        local res = runReload(reg, mode)
        eq(res.ok, false)
        eq(res.status, "unsaved_changes")
        T.contains(tostring(res.reason), "config.json")
        eq(reg.getSetting("Cfg", "extra"), 7, "blocked reload must not discard dirty config edit")
        eq(T.read(configPath), before, "blocked reload must not overwrite config file")
        eq(_G.__REL_CFG.loads, 0, "blocked reload must not reload mods")
        eq(_G.__REL_CFG.cleanups, 0, "blocked reload must not tear down mods")
        eq(_G.__REL_CFG.titles, 0)

        local retryOk, retryErr = reg.setSetting("Cfg", "extra", 7)
        T.truthy(retryOk, retryErr)
        local saved = json.decode(T.read(configPath))
        eq(saved.speed, 4)
        eq(saved.extra, 7, "explicit retry persists pending config")
        local res2 = runReload(reg, mode)
        eq(res2.ok, true, tostring(res2.reason))
        eq(res2.status, "reloaded")
        eq(reg.getSetting("Cfg", "speed"), 4)
        eq(reg.getSetting("Cfg", "extra"), 7)

        -- clean externally changed config is read on reload and not overwritten
        local externalText = json.encode({ speed = 9, extra = 8 }) .. "\n"
        T.write(configPath, externalText)
        local res3 = runReload(reg, mode)
        eq(res3.ok, true, tostring(res3.reason))
        eq(reg.getSetting("Cfg", "speed"), 9)
        eq(reg.getSetting("Cfg", "extra"), 8)
        eq(T.read(configPath), externalText, "clean external config file preserved")
        local reg2 = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
        reg2.boot()
        eq(reg2.getSetting("Cfg", "speed"), 9)
        eq(reg2.getSetting("Cfg", "extra"), 8)
        eq(T.read(configPath), externalText)
    end
    _G.__REL_CFG = nil
end)

test("reload: pending debounced Mod.data flushes safely and retires stale callbacks", function()
    local oldDelay = rawget(_G, "ExecuteWithDelay")
    local queue = {}
    ExecuteWithDelay = function(ms, fn) queue[#queue + 1] = fn end
    local okTest, errTest = pcall(function()
        local reg, mods, pak, cfg, paths = makeEnv()
        _G.__DATA_MOD = { loads = 0 }
        writeMod(mods, "DataMod", {}, [[
            __DATA_MOD.loads = __DATA_MOD.loads + 1
            local n = __DATA_MOD.loads
            if n == 1 then
                Mod.data.set("value", 1)
            elseif n == 2 then
                __DATA_MOD.secondRead = Mod.data.get("value")
                Mod.data.set("value", 2)
            else
                __DATA_MOD.reads = __DATA_MOD.reads or {}
                table.insert(__DATA_MOD.reads, Mod.data.get("value"))
            end
        ]])
        local dataPath = mods .. "DataMod/data.json"
        reg.boot()
        eq(__DATA_MOD.loads, 1)
        eq(#queue, 1, "first debounced write scheduled")
        local oldCallback = queue[1]
        eq(T.read(dataPath), nil)

        local res = reg.reload()
        eq(res.ok, true, tostring(res.reason))
        eq(json.decode(T.read(dataPath)).value, 1, "pending debounced write flushed before reload")
        eq(__DATA_MOD.secondRead, 1, "new instance sees flushed pending data")
        eq(#queue, 2, "new instance scheduled its own flush")
        local newCallback = queue[2]
        queue = {}
        newCallback()
        eq(json.decode(T.read(dataPath)).value, 2)
        eq(#queue, 0)

        -- stale old callback must not overwrite a newer instance or external clean edit
        local externalText = '{"value":9}\n'
        T.write(dataPath, externalText)
        oldCallback()
        eq(T.read(dataPath), externalText, "stale callback must not flush old values")

        -- clean reload reads the external edit without overwriting its bytes
        local res2 = reg.reload()
        eq(res2.ok, true, tostring(res2.reason))
        eq(__DATA_MOD.loads, 3)
        eq(__DATA_MOD.reads[1], 9)
        eq(T.read(dataPath), externalText, "clean reload preserves external data bytes")

        local reg2 = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
        reg2.boot()
        eq(reg2.get("DataMod").state, "loaded")
        eq(__DATA_MOD.reads[2], 9, "restart reads external data")
        eq(T.read(dataPath), externalText)
    end)
    ExecuteWithDelay = oldDelay
    if not okTest then error(errTest, 0) end
    _G.__DATA_MOD = nil
end)

test("reload: failed Mod.data debounce flush remains retryable through registry and restart", function()
    local oldDelay = rawget(_G, "ExecuteWithDelay")
    local queue = {}
    ExecuteWithDelay = function(ms, fn) queue[#queue + 1] = fn end
    local okTest, errTest = pcall(function()
        local reg, mods, pak, cfg, paths = makeEnv()
        _G.__DATA_RETRY = { loads = 0 }
        writeMod(mods, "DataRetry", {}, [[
            __DATA_RETRY.loads = __DATA_RETRY.loads + 1
            if __DATA_RETRY.loads == 1 then
                __DATA_RETRY.handle = Mod.data
                Mod.data.set("pending", 5)
            else
                __DATA_RETRY.restartValue = Mod.data.get("pending")
            end
        ]])
        local dataPath = mods .. "DataRetry/data.json"
        reg.boot()
        eq(__DATA_RETRY.loads, 1)
        eq(#queue, 1)
        local oldCallback = queue[1]
        local res
        faults.with({
            open = faults.open(dataPath .. ".tmp", "wb", "close-error", {
                message = "injected Mod.data reload close failure",
            }),
        }, function()
            res = reg.reload()
        end)
        eq(res.ok, false)
        eq(res.status, "cleanup_failed")
        eq(res.restartRequired, true)
        T.contains(tostring(res.reason), "injected Mod.data reload close failure")
        eq(T.read(dataPath), nil, "failed debounced flush did not create partial data")
        eq(reg.get("DataRetry").state, "pending_restart")

        -- The stale callback is invoked while the old store is still dirty, with
        -- no injected fault: it must not write or clear the pending mutation.
        local beforeStale = T.read(dataPath)
        local originalWrite = fs.write
        local staleWrites = 0
        fs.write = function(path, data)
            if path == dataPath then staleWrites = staleWrites + 1 end
            return originalWrite(path, data)
        end
        local staleCallOk, staleCallErr = pcall(oldCallback)
        fs.write = originalWrite
        T.truthy(staleCallOk, staleCallErr)
        eq(staleWrites, 0, "stale Mod.data callback must perform zero writes while still dirty")
        eq(T.read(dataPath), beforeStale)
        eq(__DATA_RETRY.handle.get("pending"), 5, "old Mod.data retains pending mutation")
        eq(reg.get("DataRetry").state, "pending_restart")

        local rok, rerr = reg.setEnabled("DataRetry", false)
        eq(rerr, nil)
        eq(rok.restartRequired, false)
        eq(reg.get("DataRetry").state, "disabled")
        local disk = json.decode(T.read(dataPath))
        eq(disk.pending, 5, "explicit registry retry flushed pending Mod.data")

        -- After the explicit retry retired the old handle, its callback still
        -- must not overwrite the persisted file, even without an injected fault.
        local before = T.read(dataPath)
        local retiredWrites = 0
        fs.write = function(path, data)
            if path == dataPath then retiredWrites = retiredWrites + 1 end
            return originalWrite(path, data)
        end
        local retiredCallOk, retiredCallErr = pcall(oldCallback)
        fs.write = originalWrite
        T.truthy(retiredCallOk, retiredCallErr)
        eq(retiredWrites, 0, "retired Mod.data callback must perform zero writes")
        eq(T.read(dataPath), before)

        local res2 = reg.reload()
        eq(res2.ok, true, tostring(res2.reason))
        eq(reg.get("DataRetry").state, "disabled")
        local reg2 = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
        reg2.boot()
        eq(reg2.get("DataRetry").state, "disabled")
        eq(json.decode(T.read(dataPath)).pending, 5)
    end)
    ExecuteWithDelay = oldDelay
    if not okTest then error(errTest, 0) end
    _G.__DATA_RETRY = nil
end)

test("h55: removed ready mod cleanup failure retains owner, barrier and healthy peer across sync and sliced reloads", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        local reg, mods, pak, cfg, paths = makeEnv()
        _G.__H55 = { loads = 0, cleanups = 0, healthy_loads = 0, healthy_cleanups = 0, healthy_titles = 0, healthy_pings = 0 }
        writeMod(mods, "RemovedFail", {}, [[
            __H55.loads = __H55.loads + 1
            local off = Mod.events.on("HealthyPeer:ping", function() __H55.removed_pings = (__H55.removed_pings or 0) + 1 end)
            Mod.export({ version = "removed-v" .. __H55.loads })
            __H55.removed_handle = {
                emit = function() return Mod.events.emit("self", 1) end,
                on = function(name, fn) return Mod.events.on(name, fn) end,
                off = off,
                export = function(t) return Mod.export(t) end,
                import = function(id) return Mod.import(id) end,
            }
            Mod.onTitleScreen(function() __H55.removed_titles = (__H55.removed_titles or 0) + 1 end)
            _PNDMOwnDelegate(function()
                __H55.cleanups = __H55.cleanups + 1
                error("H55 removed cleanup boom")
            end)
        ]])
        local healthyLua = [[
            __H55.healthy_loads = __H55.healthy_loads + 1
            Mod.events.on("HealthyPeer:ping", function() __H55.healthy_pings = __H55.healthy_pings + 1 end)
            Mod.onTitleScreen(function() __H55.healthy_titles = __H55.healthy_titles + 1 end)
            __H55.healthy_emit = function() return Mod.events.emit("ping", 1) end
            _PNDMOwnDelegate(function() __H55.healthy_cleanups = __H55.healthy_cleanups + 1 end)
        ]]
        writeMod(mods, "HealthyPeer", {}, healthyLua)
        reg.boot()
        local title = { IsValid = function() return true end, GetAddress = function() return "0x55" end,
            GetFullName = function() return "WB_Title_C_H55A" end }
        reg.fireTitleScreen(title)
        eq(__H55.loads, 1); eq(__H55.healthy_loads, 1); eq(__H55.healthy_titles, 1)

        -- Edit the healthy peer and remove the failing ready mod's directory before its first teardown.
        writeMod(mods, "HealthyPeer", {}, healthyLua)
        removeModDir(mods, "RemovedFail")
        local res = runReload(reg, mode)
        eq(res.ok, false)
        eq(res.status, "cleanup_failed")
        eq(res.restartRequired, true)
        T.contains(res.reason, "RemovedFail")
        T.contains(res.reason, "H55 removed cleanup boom")
        eq(#(res.failed or {}), 1)
        eq(res.failed[1], "RemovedFail")
        eq(res.reloaded, 1)
        T.contains(table.concat(res.mods or {}, ","), "HealthyPeer")
        eq(__H55.cleanups, 1, "failed undo runs only once during initial teardown")
        eq(reg.get("RemovedFail"), nil, "absent failed mod must not be presented as installed")
        eq(listHas(reg, "RemovedFail"), false, "absent failed mod must not appear in list()")
        eq(reg.restartRequired(), true, "process-local owner retains restart barrier")
        eq(__H55.healthy_loads, 2, "healthy peer reloads on initial cleanup failure")
        eq(__H55.healthy_titles, 2, "healthy peer title callback replays on initial reload")
        eq(__H55.healthy_cleanups, 1)

        -- Retired H31 handles from the failed removed owner stay inert.
        T.truthy(type(__H55.removed_handle) == "table")
        eq(__H55.removed_handle.emit(), 0)
        __H55.removed_handle.on("HealthyPeer:ping", function() __H55.removed_stale_sub = (__H55.removed_stale_sub or 0) + 1 end)
        eq(__H55.removed_handle.export({ version = "stale" }), nil)

        -- Another reload while absent stays blocked; no duplicate teardown/code and peer callbacks work.
        local res2 = runReload(reg, mode)
        eq(res2.ok, false)
        eq(res2.status, "restart_required")
        eq(res2.restartRequired, true)
        T.contains(res2.reason, "RemovedFail")
        T.contains(res2.reason, "H55 removed cleanup boom")
        eq(reg.restartRequired(), true)
        eq(reg.get("RemovedFail"), nil)
        eq(listHas(reg, "RemovedFail"), false)
        eq(__H55.cleanups, 1, "blocked reload must not replay failed cleanup")
        eq(__H55.healthy_loads, 2, "blocked reload must not tear down healthy peer")
        eq(__H55.healthy_titles, 2)
        local title2 = { IsValid = function() return true end, GetAddress = function() return "0x56" end,
            GetFullName = function() return "WB_Title_C_H55B" end }
        reg.fireTitleScreen(title2)
        eq(__H55.healthy_titles, 3, "healthy title callback remains active after blocked reload")
        eq(__H55.healthy_emit(), 1)
        eq(__H55.healthy_pings, 1)
        eq(__H55.removed_stale_sub or 0, 0)

        -- Fresh process forgets process-local ownership; only installed healthy mod loads.
        local regFresh = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
        regFresh.boot()
        eq(regFresh.restartRequired(), false)
        eq(regFresh.get("RemovedFail"), nil)
        eq(regFresh.get("HealthyPeer").state, "loaded")
        eq(__H55.healthy_loads, 3)
        _G.__H55 = nil
    end
end)

test("h55: restored and case-only replacement are blocked until fresh process then activate once", function()
    local cases = {
        { orig = "RemovedRestore", replacement = "RemovedRestore", label = "same id" },
        { orig = "RemovedCase", replacement = "removedcase", label = "case-only replacement" },
    }
    for _, case in ipairs(cases) do
        for _, mode in ipairs({ "sync", "sliced" }) do
            local reg, mods, pak, cfg, paths = makeEnv()
            _G.__H55_REPL = { old_loads = 0, old_cleanups = 0, loads = 0, titles = 0, cleanups = 0 }
            writeMod(mods, case.orig, {}, [[
                __H55_REPL.old_loads = __H55_REPL.old_loads + 1
                _PNDMOwnDelegate(function()
                    __H55_REPL.old_cleanups = __H55_REPL.old_cleanups + 1
                    error("H55 restore cleanup boom")
                end)
            ]])
            writeMod(mods, "HealthyPeer", {}, [[
                __H55_REPL.healthy_loads = (__H55_REPL.healthy_loads or 0) + 1
            ]])
            reg.boot()
            removeModDir(mods, case.orig)
            local res = runReload(reg, mode)
            eq(res.status, "cleanup_failed", case.label)
            eq(res.restartRequired, true, case.label)
            eq(__H55_REPL.old_cleanups, 1)
            eq(reg.get(case.orig), nil)

            -- Return the same logical ID with marked replacement code.
            writeMod(mods, case.replacement, {}, [[
                __H55_REPL.loads = __H55_REPL.loads + 1
                Mod.onTitleScreen(function() __H55_REPL.titles = __H55_REPL.titles + 1 end)
                _PNDMOwnDelegate(function() __H55_REPL.cleanups = __H55_REPL.cleanups + 1 end)
            ]])
            local blocked = runReload(reg, mode)
            eq(blocked.ok, false, case.label)
            eq(blocked.status, "restart_required", case.label)
            eq(blocked.restartRequired, true, case.label)
            T.contains(blocked.reason, case.orig, case.label)
            T.contains(blocked.reason, "H55 restore cleanup boom", case.label)
            eq(reg.restartRequired(), true, case.label)
            eq(__H55_REPL.loads, 0, case.label .. ": replacement code must not run")
            eq(__H55_REPL.titles, 0, case.label)
            eq(__H55_REPL.cleanups, 0, case.label)
            eq(__H55_REPL.old_cleanups, 1, case.label .. ": no duplicate ownership or teardown")
            eq(reg.get(case.replacement), nil, case.label .. ": blocked replacement not installed")
            eq(listHas(reg, case.replacement), false, case.label)
            T.falsy(reg.get(case.orig), case.label)

            local blocked2 = runReload(reg, mode)
            eq(blocked2.status, "restart_required", case.label)
            eq(__H55_REPL.loads, 0, case.label .. ": repeated blocked reload still runs no replacement")
            eq(__H55_REPL.old_cleanups, 1, case.label)

            -- Fresh process scans repaired/returned install and activates exactly once, enabled.
            local fresh = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
            fresh.boot()
            eq(__H55_REPL.loads, 1, case.label .. ": exactly one activation in fresh process")
            local info = fresh.get(case.replacement)
            T.truthy(info, case.label)
            eq(info.state, "loaded", case.label)
            eq(info.enabled, true, case.label .. ": repaired install not permanently disabled")
            eq(fresh.restartRequired(), false, case.label)
            eq(__H55_REPL.old_cleanups, 1, case.label .. ": stale owner not replayed")
            _G.__H55_REPL = nil
        end
    end
end)

test("h55: multiple removed cleanup failures retain every owner and healthy peer", function()
    local reg, mods, pak, cfg, paths = makeEnv()
    _G.__H55_MULTI = { healthy_loads = 0, healthy_titles = 0, healthy_pings = 0 }
    writeMod(mods, "FailOne", {}, [[
        _PNDMOwnDelegate(function() error("H55 one boom") end)
    ]])
    writeMod(mods, "FailTwo", {}, [[
        _PNDMOwnDelegate(function() return false, "H55 two boom" end)
    ]])
    writeMod(mods, "Healthy", {}, [[
        __H55_MULTI.healthy_loads = __H55_MULTI.healthy_loads + 1
        Mod.events.on("Healthy:ping", function() __H55_MULTI.healthy_pings = __H55_MULTI.healthy_pings + 1 end)
        Mod.onTitleScreen(function() __H55_MULTI.healthy_titles = __H55_MULTI.healthy_titles + 1 end)
        __H55_MULTI.emit = function() return Mod.events.emit("ping", 1) end
    ]])
    reg.boot()
    local title = { IsValid = function() return true end, GetAddress = function() return "0x57" end,
        GetFullName = function() return "WB_Title_C_H55M" end }
    reg.fireTitleScreen(title)
    eq(__H55_MULTI.healthy_titles, 1)
    removeModDir(mods, "FailOne")
    removeModDir(mods, "FailTwo")
    local res = reg.reload()
    eq(res.ok, false); eq(res.status, "cleanup_failed"); eq(res.restartRequired, true)
    eq(#res.errors, 2)
    local ids = {}
    for _, item in ipairs(res.errors) do ids[item.id] = item end
    T.truthy(ids.FailOne and ids.FailTwo)
    T.contains(ids.FailOne.message, "H55 one boom")
    T.contains(ids.FailTwo.message, "H55 two boom")
    eq(res.reloaded, 1)
    eq(res.failed and #res.failed or 0, 2)
    eq(reg.restartRequired(), true)
    eq(reg.get("FailOne"), nil); eq(reg.get("FailTwo"), nil)
    eq(__H55_MULTI.healthy_loads, 2)
    eq(__H55_MULTI.healthy_titles, 2)
    local blocked = reg.reload()
    eq(blocked.status, "restart_required"); eq(blocked.restartRequired, true)
    T.contains(blocked.reason, "FailOne")
    T.contains(blocked.reason, "FailTwo")
    T.contains(blocked.reason, "H55 one boom")
    T.contains(blocked.reason, "H55 two boom")
    eq(reg.restartRequired(), true)
    eq(__H55_MULTI.emit(), 1); eq(__H55_MULTI.healthy_pings, 1)
    local fresh = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
    fresh.boot()
    eq(fresh.restartRequired(), false)
    eq(fresh.get("Healthy").state, "loaded")
    eq(fresh.get("FailOne"), nil); eq(fresh.get("FailTwo"), nil)
    _G.__H55_MULTI = nil
end)

test("h55: successful removed mod cleanup is not retained and fresh process stays clean", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        local reg, mods, pak, cfg, paths = makeEnv()
        _G.__H55_OK = { cleanup = 0, healthy_loads = 0 }
        writeMod(mods, "RemovedOk", {}, [[
            _PNDMOwnDelegate(function() __H55_OK.cleanup = __H55_OK.cleanup + 1 end)
        ]])
        writeMod(mods, "Healthy", {}, [[
            _PNDMOwnDelegate(function() end)
            __H55_OK.healthy_loads = __H55_OK.healthy_loads + 1
        ]])
        reg.boot()
        removeModDir(mods, "RemovedOk")
        local res = runReload(reg, mode)
        eq(res.ok, true, tostring(res.reason))
        eq(res.status, "reloaded")
        eq(res.restartRequired, false)
        eq(res.reloaded, 1)
        T.contains(table.concat(res.mods or {}, ","), "Healthy")
        T.falsy(tostring(table.concat(res.mods or {}, ",")):find("RemovedOk", 1, true))
        eq(__H55_OK.cleanup, 1)
        eq(reg.restartRequired(), false)
        eq(reg.get("RemovedOk"), nil)
        eq(listHas(reg, "RemovedOk"), false)
        eq(__H55_OK.healthy_loads, 2)
        local res2 = runReload(reg, mode)
        eq(res2.ok, true, tostring(res2.reason))
        eq(res2.restartRequired, false)
        eq(__H55_OK.healthy_loads, 3)
        local fresh = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
        fresh.boot()
        eq(fresh.restartRequired(), false)
        eq(fresh.get("RemovedOk"), nil)
        eq(fresh.get("Healthy").state, "loaded")
        eq(__H55_OK.healthy_loads, 4)
        _G.__H55_OK = nil
    end
end)

test("h55: removed retryable H36 cleanup stays retryable without reactivating absent owner", function()
    local reg, mods, pak, cfg, paths = makeEnv()
    local savedStorage = rawget(PNDM.paths, "storage")
    PNDM.paths.storage = cfg .. "storage/"
    _G.__H55_RETRY = {}
    local okTest, errTest = pcall(function()
        writeMod(mods, "StorRemoved", {}, [[
            local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
            __H55_RETRY.handle = s
            __H55_RETRY.path = s:path()
            s:set("base", 1)
            s:save()
            s:set("pending", 2)
        ]])
        writeMod(mods, "Healthy", {}, "return true")
        reg.boot()
        local path = __H55_RETRY.path
        local before = T.read(path)
        removeModDir(mods, "StorRemoved")
        local res
        faults.with({
            open = faults.open(path .. ".tmp", "wb", "close-error", {
                message = "injected H55 retry close failure",
            }),
        }, function()
            res = runReload(reg, "sliced")
        end)
        eq(res.ok, false)
        eq(res.status, "cleanup_failed")
        eq(res.restartRequired, true)
        T.contains(tostring(res.reason), "injected H55 retry close failure")
        eq(reg.get("StorRemoved"), nil)
        eq(reg.restartRequired(), true)
        eq(T.read(path), before)

        -- Blocked reload must not discard the retained retry closure.
        local blocked = reg.reload()
        eq(blocked.status, "restart_required")
        eq(blocked.restartRequired, true)
        T.contains(blocked.reason, "StorRemoved")
        T.contains(blocked.reason, "injected H55 retry close failure")
        eq(reg.get("StorRemoved"), nil)
        eq(T.read(path), before)

        -- Explicit retry through setEnabled works without the mod directory/reactivation.
        local rok, rerr = reg.setEnabled("StorRemoved", false)
        eq(type(rok), "table")
        eq(rerr, nil)
        eq(rok.restartRequired, false)
        eq(reg.restartRequired(), false)
        eq(reg.get("StorRemoved"), nil)
        local disk = json.decode(T.read(path))
        eq(disk.data.base, 1)
        eq(disk.data.pending, 2, "retry persisted retained storage work")
        local closedOk, closedErr = __H55_RETRY.handle:set("after", 3)
        eq(closedOk, false)
        T.contains(tostring(closedErr), "closed")

        local after = reg.reload()
        eq(after.ok, true, tostring(after.reason))
        eq(after.status, "reloaded")
        eq(reg.get("StorRemoved"), nil)
        eq(reg.get("Healthy").state, "loaded")
    end)
    PNDM.paths.storage = savedStorage
    _G.__H55_RETRY = nil
    if not okTest then error(errTest, 0) end
end)

test("h55: failure with directory present then removal stops presenting absent owner but keeps barrier", function()
    local reg, mods, pak, cfg, paths = makeEnv()
    _G.__H55_LATE = { cleanups = 0 }
    writeMod(mods, "LateRemoved", {}, [[
        _PNDMOwnDelegate(function()
            __H55_LATE.cleanups = __H55_LATE.cleanups + 1
            error("H55 late removal boom")
        end)
    ]])
    writeMod(mods, "Healthy", {}, "return true")
    reg.boot()
    local first = reg.reload()
    eq(first.status, "cleanup_failed")
    eq(first.restartRequired, true)
    eq(reg.get("LateRemoved").state, "pending_restart")
    eq(reg.restartRequired(), true)
    -- Remove the failed mod's directory after the first failure; next reload must stop presenting it.
    removeModDir(mods, "LateRemoved")
    local blocked = reg.reload()
    eq(blocked.status, "restart_required")
    eq(blocked.restartRequired, true)
    T.contains(blocked.reason, "LateRemoved")
    T.contains(blocked.reason, "H55 late removal boom")
    eq(reg.get("LateRemoved"), nil)
    eq(listHas(reg, "LateRemoved"), false)
    eq(reg.restartRequired(), true)
    eq(_G.__H55_LATE.cleanups, 1)
    local fresh = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
    fresh.boot()
    eq(fresh.restartRequired(), false)
    eq(fresh.get("LateRemoved"), nil)
    eq(fresh.get("Healthy").state, "loaded")
    _G.__H55_LATE = nil
end)
