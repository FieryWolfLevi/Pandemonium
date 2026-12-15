local Registry = require("core.registry")
local json = require("core.json")
local ownership = require("core.ownership")
local test, eq = T.test, T.eq

local function makeEnv()
    local root = T.tmpdir()
    local mods = root .. "Mods/"
    local pak = root .. "Paks/"
    local cfg = root .. "config/"
    os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
    local reg = Registry.new({
        modsRoot = mods,
        pakDir = pak,
        steamManifest = false,
        paths = {
            mods = mods, pak = pak, config = cfg,
            state = cfg .. "state.json",
            savebackup = root .. "savebackup/",
            dump = root .. "dump/",
        },
    })
    return reg, mods, pak, cfg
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
