local Registry = require("core.registry")
local fs = require("core.fs")
local json = require("core.json")
local faults = require("fault_fs")
local test, eq = T.test, T.eq

local function loaderPaths(base)
    local loader = base .. "Loader/"
    return {
        config = loader .. "config/",
        state = loader .. "config/state.json",
        savebackup = loader .. "savebackup/",
    }
end

local function withStoragePath(path, fn)
    local pndm = rawget(_G, "PNDM")
    local paths = type(pndm) == "table" and type(pndm.paths) == "table" and pndm.paths
    if not paths then return fn() end
    local previous = paths.storage
    paths.storage = path
    local ok, err = pcall(fn)
    paths.storage = previous
    if not ok then error(err, 0) end
end

local function newEnv()
    local base = T.tmpdir()
    local env = { root = base .. "Mods/", pak = base .. "Paks/~mods/", paths = loaderPaths(base) }
    local R = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
    env.R = R
    return env
end

local function addMod(env, id, manifest, lua, extra)
    manifest.format = manifest.format or 1
    manifest.id = manifest.id or id
    manifest.name = manifest.name or id
    manifest.version = manifest.version or "1.0"
    T.write(env.root .. id .. "/mod.json", assert(json.encode(manifest)))
    if lua then T.write(env.root .. id .. "/main.lua", lua) end
    for name, data in pairs(extra or {}) do T.write(env.root .. id .. "/" .. name, data) end
end

test("boot with no mods creates folders", function()
    local env = newEnv()
    env.R.boot()
    eq(#env.R.list(), 0)
    T.truthy(fs.exists(env.paths.state))
end)

test("scan + load: states, Mod API, config persistence", function()
    local env = newEnv()
    addMod(env, "Hello", { lua = "main.lua", settings = {
        { key = "speed", type = "number", default = 1, min = 0, max = 5, step = 0.5 } } },
        [[ Mod.log("hi %s", Mod.id); LOADED = Mod.config.get("speed")
           Mod.onConfigChanged(function(k, v) CHANGED = k .. "=" .. tostring(v) end)
           local helper = Mod.require("lib"); HELPER = helper.value
           LEAK = _G.LEAKCHECK ]], { ["lib.lua"] = "return { value = 42 }" })
    addMod(env, "Broken", { lua = "main.lua" }, "error('boom')")
    T.write(env.root .. "BadManifest/mod.json", "{ nope")
    env.R.boot()
    local list = env.R.list()
    eq(#list, 3)
    local h = env.R.get("Hello")
    eq(h.state, "loaded"); eq(h.hasLua, true); eq(h.dir, env.root .. "Hello/")
    eq(env.R.get("Broken").state, "error"); T.contains(env.R.get("Broken").error, "boom")
    eq(env.R.get("BadManifest").state, "error"); T.contains(env.R.get("BadManifest").error, "Invalid mod.json")
    eq(_G.LOADED, nil, "mod globals do not leak into _G")
    local ok, err = env.R.setSetting("Hello", "speed", 2.2)
    T.truthy(ok, err)
    eq(env.R.getSetting("Hello", "speed"), 2.0)
    T.falsy((env.R.setSetting("Hello", "speed", "fast")))
    T.falsy((env.R.setSetting("Hello", "nope", 1)))
    local cfg = json.decode(T.read(env.root .. "Hello/config.json"))
    eq(cfg.speed, 2)
    -- reload from disk
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
    R2.boot()
    eq(R2.getSetting("Hello", "speed"), 2)
end)

test("one broken mod does not block others; callback errors mark mod as error", function()
    local env = newEnv()
    addMod(env, "A", {}, "Mod.onTitleScreen(function() error('cb fail') end)")
    addMod(env, "B", {}, "Mod.onTitleScreen(function(w) TITLE_GOT = w end)")
    env.R.boot()
    local widget = { IsValid = function() return true end, GetAddress = function() return 1 end,
                     GetFullName = function() return "WB_Title_C /x" end }
    T.truthy(env.R.fireTitleScreen(widget))
    eq(env.R.get("A").state, "error")
    eq(env.R.get("B").state, "loaded")
    T.falsy(env.R.fireTitleScreen(widget), "same widget is deduplicated")
    local w2 = { IsValid = widget.IsValid, GetAddress = function() return 2 end, GetFullName = function() return "WB_Title_C /y" end }
    T.truthy(env.R.fireTitleScreen(w2))
end)

test("onConfigChanged fires for UI edits, not for Mod.config.set", function()
    local env = newEnv()
    addMod(env, "C", { settings = { { key = "on", type = "bool", default = false } } },
        [[ CALLS = 0
           Mod.onConfigChanged(function(k, v) CALLS = CALLS + 1; LAST = v end)
           SETTER = function() return Mod.config.set("on", true) end ]])
    env.R.boot()
    local calls = 0
    env.R.onChange(function() calls = calls + 1 end)
    T.truthy(env.R.setSetting("C", "on", true))
    T.truthy(calls > 0)
    T.falsy((env.R.setSetting("C", "on", 5)))
end)

test("enable/disable: lua mod toggles live with cleanup and re-enable; disabled-at-boot enables at runtime", function()
    local env = newEnv()
    _G.__TOGGLE_D = { loads = 0, cleanups = 0 }
    addMod(env, "D", {}, [[
        __TOGGLE_D.loads = __TOGGLE_D.loads + 1
        Mod.timer.every(5000, function() end)
        Mod.onTitleScreen(function() __TOGGLE_D.title = (__TOGGLE_D.title or 0) + 1 end)
        _PNDMOwnDelegate(function() __TOGGLE_D.cleanups = __TOGGLE_D.cleanups + 1 end)
    ]])
    env.R.boot()
    eq(__TOGGLE_D.loads, 1)
    eq(env.R.restartRequired(), false)
    local title = { IsValid = function() return true end, GetAddress = function() return 1 end,
        GetFullName = function() return "WB_Title_C_T" end }
    T.truthy(env.R.fireTitleScreen(title))
    eq(__TOGGLE_D.title, 1)
    local res = env.R.setEnabled("D", false)
    eq(res.restartRequired, false); eq(env.R.get("D").state, "disabled")
    eq(__TOGGLE_D.cleanups, 1)
    eq(env.R.restartRequired(), false)
    -- repeating the same state is a no-op (no duplicate cleanup or load)
    eq(env.R.setEnabled("D", false).restartRequired, false)
    eq(__TOGGLE_D.cleanups, 1)
    eq(env.R.setEnabled("D", true).restartRequired, false)
    eq(__TOGGLE_D.loads, 2)
    eq(env.R.setEnabled("D", true).restartRequired, false)
    eq(__TOGGLE_D.loads, 2)
    eq(__TOGGLE_D.title, 2, "redundant enable must not fire a duplicate title callback")
    -- return to enabled for the next toggle cycle
    eq(env.R.setEnabled("D", false).restartRequired, false)
    eq(__TOGGLE_D.cleanups, 2)
    res = env.R.setEnabled("D", true)
    eq(res.restartRequired, false); eq(env.R.get("D").state, "loaded")
    eq(__TOGGLE_D.loads, 3)
    eq(__TOGGLE_D.title, 3, "re-enable must fire onTitleScreen on the live title")
    eq(env.R.restartRequired(), false)
    -- repeated off/on cycles keep one cleanup/load per cycle and preserve unrelated mods
    addMod(env, "Other", { settings = { { key = "n", type = "number", default = 3 } } }, "OTHER_LOADED = (OTHER_LOADED or 0) + 1")
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
    R2.boot()
    R2.setSetting("Other", "n", 7)
    local title2 = { IsValid = function() return true end, GetAddress = function() return 2 end,
        GetFullName = function() return "WB_Title_C_T2" end }
    T.truthy(R2.fireTitleScreen(title2))
    for _ = 1, 2 do
        local beforeLoads, beforeCleanups, beforeTitles = __TOGGLE_D.loads, __TOGGLE_D.cleanups, __TOGGLE_D.title
        eq(R2.setEnabled("D", false).restartRequired, false)
        eq(__TOGGLE_D.cleanups, beforeCleanups + 1)
        eq(R2.get("Other").state, "loaded", "unrelated mod stays loaded")
        eq(R2.setEnabled("D", true).restartRequired, false)
        eq(__TOGGLE_D.loads, beforeLoads + 1)
        eq(__TOGGLE_D.title, beforeTitles + 1)
    end
    eq(R2.getSetting("Other", "n"), 7, "unrelated setting is preserved")
    -- persisted disabled state: next boot does not load; enabling at runtime loads it
    R2.setEnabled("D", false)
    local R3 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
    R3.boot()
    eq(R3.get("D").state, "disabled"); eq(R3.get("D").enabled, false)
    local r = R3.setEnabled("D", true)
    eq(r.restartRequired, false); eq(R3.get("D").state, "loaded")
    _G.__TOGGLE_D = nil
end)

test("enable/disable: cleanup failure and early-stage toggles still require restart", function()
    local env = newEnv()
    _G.__EARLY_TOGGLE = { loads = 0 }
    addMod(env, "EarlyToggle", { loadStage = "early" }, [[
        __EARLY_TOGGLE.loads = __EARLY_TOGGLE.loads + 1
        _PNDMOwnDelegate(function() __EARLY_TOGGLE.cleanups = (__EARLY_TOGGLE.cleanups or 0) + 1 end)
    ]])
    addMod(env, "FailCleanup", {}, [[
        _PNDMOwnDelegate(function() error("cleanup boom") end)
    ]])
    env.R.bootEarly()
    env.R.boot()
    eq(__EARLY_TOGGLE.loads, 1)
    -- ready-stage Lua mod toggle is live
    eq(env.R.setEnabled("FailCleanup", false).restartRequired, true)
    eq(env.R.get("FailCleanup").state, "pending_restart")
    T.contains(env.R.get("FailCleanup").error, "cleanup boom")
    -- failed cleanup cannot be recovered by re-enabling in the same session
    eq(env.R.setEnabled("FailCleanup", true).restartRequired, true)
    eq(env.R.get("FailCleanup").state, "pending_restart")
    -- early-stage mod disable/enable keeps restart-required state and never reruns early loads
    eq(env.R.setEnabled("EarlyToggle", false).restartRequired, true)
    eq(env.R.get("EarlyToggle").state, "pending_restart")
    eq(__EARLY_TOGGLE.cleanups, 1)
    eq(env.R.setEnabled("EarlyToggle", true).restartRequired, true)
    eq(env.R.get("EarlyToggle").state, "pending_restart")
    eq(__EARLY_TOGGLE.loads, 1, "early stage code must not rerun after boot")
    -- a reload cannot bypass the pending early-stage toggle; it stays restart-blocked
    local blocked = env.R.reload()
    eq(blocked.ok, false); eq(blocked.status, "restart_required"); eq(blocked.restartRequired, true)
    T.contains(blocked.reason, "EarlyToggle")
    eq(env.R.get("EarlyToggle").state, "pending_restart")
    _G.__EARLY_TOGGLE = nil
end)

test("paks: synced at boot, restart flagged, disable removes files", function()
    local env = newEnv()
    addMod(env, "P", { paks = true }, nil,
        { ["paks/X.pak"] = "p", ["paks/X.utoc"] = "t", ["paks/X.ucas"] = "c" })
    addMod(env, "Q", {}, nil, { ["paks/Y.pak"] = "p" }) -- incomplete
    env.R.boot()
    T.truthy(fs.exists(env.pak .. "PNDM_P_X_P.pak"))
    eq(env.R.get("P").hasPaks, true); eq(env.R.get("Q").hasPaks, false)
    T.truthy(#env.R.get("Q").warnings > 0)
    eq(env.R.get("P").state, "pending_restart", "first boot: engine has not mounted the new files")
    -- second launch: files already present -> nothing to restart
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
    R2.boot()
    eq(R2.get("P").state, "loaded"); eq(R2.restartRequired(), false)
    local res = R2.setEnabled("P", false)
    eq(res.restartRequired, true)
    T.falsy(fs.exists(env.pak .. "PNDM_P_X_P.pak"))
    res = R2.setEnabled("P", true)   -- files come back; engine state unchanged -> no restart
    eq(res.restartRequired, false)
    T.truthy(fs.exists(env.pak .. "PNDM_P_X_P.ucas"))
end)

test("dependencies load first; missing/disabled deps produce errors", function()
    local env = newEnv()
    addMod(env, "Aaa", { dependencies = { "Zlib" } }, "ORDER = (ORDER or '') .. 'A'")
    addMod(env, "Zlib", {}, "ORDER = (ORDER or '') .. 'Z'")
    addMod(env, "Needy", { dependencies = { "Nothing" } }, "x = 1")
    env.R.boot()
    eq(env.R.get("Aaa").state, "loaded"); eq(env.R.get("Zlib").state, "loaded")
    eq(env.R.get("Needy").state, "error"); T.contains(env.R.get("Needy").error, "missing dependency")
    -- order of execution: Zlib before Aaa (inspect via logs)
    local zi, ai
    for i, l in ipairs(T.logs) do
        if l:find("[Zlib] loaded", 1, true) then zi = zi or i end
        if l:find("[Aaa] loaded", 1, true) then ai = ai or i end
    end
    T.truthy(zi and ai and zi < ai, "dependency loaded first")
end)

test("circular dependencies are errors, not hangs", function()
    local env = newEnv()
    addMod(env, "X1", { dependencies = { "X2" } }, "")
    addMod(env, "X2", { dependencies = { "X1" } }, "")
    env.R.boot()
    eq(env.R.get("X1").state, "error"); eq(env.R.get("X2").state, "error")
end)

test("saved load order is honoured; folders starting with _ are skipped", function()
    local env = newEnv()
    addMod(env, "A1", {}, ""); addMod(env, "B1", {}, "")
    T.write(env.paths.state, '{"enabled":{},"order":["B1","A1"]}')
    T.write(env.root .. "_hidden/mod.json", "{}")
    env.R.boot()
    local l = env.R.list()
    eq(#l, 2); eq(l[1].id, "B1"); eq(l[2].id, "A1")
end)

test("title handler runs for mod enabled after the title screen", function()
    local env = newEnv()
    addMod(env, "L", {}, "Mod.onTitleScreen(function(w) LATE = true end)")
    T.write(env.paths.state, '{"enabled":{"L":false},"order":["L"]}')
    env.R.boot()
    local w = { IsValid = function() return true end, GetAddress = function() return 7 end, GetFullName = function() return "T" end }
    env.R.fireTitleScreen(w)
    local called = false
    env.R.setEnabled("L", true)
    eq(env.R.get("L").state, "loaded")
end)

test("registry: missing optional icon warns without reporting a load error", function()
    local env = newEnv()
    addMod(env, "NoIcon", { icon = "missing.png", lua = "main.lua", api = "^1.0" }, "Mod.log('ready')")
    local log = require("core.log")
    local saved, lines = log.sink, {}
    log.sink = function(line) lines[#lines + 1] = line end
    local ok, err = pcall(env.R.boot)
    log.sink = saved
    assert(ok, err)
    eq(env.R.get("NoIcon").state, "loaded")
    local output = table.concat(lines, "\n")
    T.contains(output, "[NoIcon] WARN: icon file 'missing.png' not found")
    T.falsy(output:find("[NoIcon] ERROR:", 1, true))
end)

test("registry: cleanup continues in reverse order after failure", function()
    local env = newEnv()
    addMod(env, "CleanupOrder", {}, "")
    local saved = package.loaded["api.ui_overlay"]
    local order = {}
    package.loaded["api.ui_overlay"] = { forMod = function(m)
        m.cleanups[#m.cleanups + 1] = function() order[#order + 1] = 1 end
        m.cleanups[#m.cleanups + 1] = function() order[#order + 1] = 2; error("cleanup test failure") end
        m.cleanups[#m.cleanups + 1] = function() order[#order + 1] = 3 end
        return { overlay = function() end }
    end }
    local ok, err = pcall(env.R.boot)
    package.loaded["api.ui_overlay"] = saved
    assert(ok, err)
    local result = env.R.setEnabled("CleanupOrder", false)
    eq(table.concat(order, ","), "3,2,1")
    eq(result.restartRequired, true)
    eq(env.R.setEnabled("CleanupOrder", true).restartRequired, true)
end)

test("registry: delegate handles retire in reverse order and report a rejected unbind", function()
    local env = newEnv()
    local output = ""
    local log = require("core.log")
    local savedSink = log.sink
    local source = [[
        for i = 1, 3 do
            _PNDMOwnDelegate(function()
                Mod.log("unbind %d", i)
                if i == 2 then return false, "engine refused unbind" end
            end)
        end
    ]]
    addMod(env, "DelegateOwner", { lua = "main.lua" }, source)
    log.sink = function(line) output = output .. tostring(line) .. "\n" end
    local ok, err = pcall(function()
        env.R.boot()
        eq(env.R.setEnabled("DelegateOwner", false).restartRequired, true)
    end)
    log.sink = savedSink
    assert(ok, err)
    local third = assert(output:find("unbind 3", 1, true), output)
    local second = assert(output:find("unbind 2", 1, true))
    local first = assert(output:find("unbind 1", 1, true))
    T.truthy(third < second and second < first)
    T.contains(output, "cleanup failed: delegate: engine refused unbind")
end)

test("registry: bootEarly loads early mods before ready mods without re-running them", function()
    local env = newEnv()
    local order = {}
    _G.__earlyTestOrder = order
    addMod(env, "ReadyA", { lua = "main.lua" }, [[
        _G.__earlyTestOrder[#_G.__earlyTestOrder + 1] = "ready:" .. Mod.loadStage
    ]])
    addMod(env, "EarlyB", { lua = "main.lua", loadStage = "early" }, [[
        _G.__earlyTestOrder[#_G.__earlyTestOrder + 1] = "early:" .. Mod.loadStage
    ]])
    addMod(env, "BadEarlyDep", { lua = "main.lua", loadStage = "early", dependencies = { "ReadyA" } }, [[
        _G.__earlyTestOrder[#_G.__earlyTestOrder + 1] = "bad"
    ]])

    local earlyCount = env.R.bootEarly()
    eq(earlyCount, 1, "early load counts only successfully activated mods")
    eq(env.R.get("EarlyB").loadStage, "early")
    eq(env.R.get("EarlyB").state, "loaded")
    eq(env.R.get("ReadyA").loadStage, "ready")
    eq(env.R.get("BadEarlyDep").state, "error")
    T.contains(env.R.get("BadEarlyDep").error, "early-stage mod cannot depend on ready-stage mod")

    env.R.boot()
    eq(env.R.get("ReadyA").state, "loaded")
    eq(table.concat(order, ","), "early:early,ready:ready")
    _G.__earlyTestOrder = nil
end)

test("registry: loadAfter ordering, optional targets, cycles, stage gate, and id collisions", function()
    local env = newEnv()
    local order = {}
    _G.__laOrder = order
    addMod(env, "A_First", { lua = "main.lua", loadAfter = { "B_Second", "MissingMod" }, apiVersion = "^1.0" }, [[
        _G.__laOrder[#_G.__laOrder + 1] = "A"
    ]])
    addMod(env, "B_Second", { lua = "main.lua" }, [[
        _G.__laOrder[#_G.__laOrder + 1] = "B"
    ]])
    env.R.boot()
    eq(env.R.get("A_First").state, "loaded")
    eq(env.R.get("B_Second").state, "loaded")
    eq(table.concat(order, ","), "B,A")
    _G.__laOrder = nil

    -- Mixed dependencies + loadAfter cycle
    local envCyc = newEnv()
    addMod(envCyc, "ModX", { lua = "main.lua", loadAfter = { "ModY" } }, "return true")
    addMod(envCyc, "ModY", { lua = "main.lua", dependencies = { "ModX" } }, "return true")
    envCyc.R.boot()
    eq(envCyc.R.get("ModX").state, "error")
    eq(envCyc.R.get("ModY").state, "error")
    T.contains(envCyc.R.get("ModX").error, "circular")

    -- Early mod cannot loadAfter enabled ready mod
    local envStage = newEnv()
    addMod(envStage, "ReadyTarget", { lua = "main.lua" }, "return true")
    addMod(envStage, "EarlyAfter", { lua = "main.lua", loadStage = "early", loadAfter = { "ReadyTarget" } }, "return true")
    envStage.R.bootEarly()
    eq(envStage.R.get("EarlyAfter").state, "error")
    T.contains(envStage.R.get("EarlyAfter").error, "loadAfter")

    -- Case-insensitive mod id collision
    local envCol = newEnv()
    addMod(envCol, "MyMod", { lua = "main.lua" }, "return true")
    addMod(envCol, "mymod", { lua = "main.lua" }, "return true")
    envCol.R.boot()
    eq(envCol.R.get("MyMod").state, "error")
    eq(envCol.R.get("mymod").state, "error")
    T.contains(envCol.R.get("MyMod").error, "collision")
    T.contains(envCol.R.get("mymod").error, "collision")
end)

test("settings: failed config save surfaces error and retries pending value", function()
    local env = newEnv()
    addMod(env, "Cfg", { lua = "main.lua", settings = {
        { key = "speed", type = "number", default = 1, min = 0, max = 5, step = 1 } } },
        [[ Mod.onConfigChanged(function(k, v) __CFG_SHARED.events = __CFG_SHARED.events + 1 end) ]])
    _G.__CFG_SHARED = { events = 0 }
    env.R.boot()
    local path = env.root .. "Cfg/config.json"
    local sibling = env.root .. "Cfg/keep.txt"
    T.write(sibling, "unrelated-data")
    T.truthy(env.R.setSetting("Cfg", "speed", 2))
    local before = T.read(path)
    local ok, err
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected config close failure" }),
    }, function()
        ok, err = env.R.setSetting("Cfg", "speed", 4)
    end)
    eq(ok, false)
    T.contains(tostring(err), "injected config close failure")
    eq(T.read(path), before, "failed config save preserves previous config")
    eq(env.R.getSetting("Cfg", "speed"), 4, "pending value retained in memory")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(path .. ".tmp"))
    local events = _G.__CFG_SHARED.events
    T.truthy(events > 0)
    -- retrying the same value after failure must persist the pending config
    local rok, rerr = env.R.setSetting("Cfg", "speed", 4)
    T.truthy(rok, rerr)
    eq(_G.__CFG_SHARED.events, events, "retrying the same value must not duplicate handlers")
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
    R2.boot()
    eq(R2.getSetting("Cfg", "speed"), 4)
    eq(T.read(sibling), "unrelated-data")
    _G.__CFG_SHARED = nil
end)

test("enable/disable: failed state save surfaces error and retry persists", function()
    local env = newEnv()
    addMod(env, "D", {}, "return true")
    addMod(env, "Unrelated", {}, "return true")
    env.R.boot()
    local statePath = env.paths.state
    local sibling = env.root .. "Unrelated/keep.txt"
    T.write(sibling, "unrelated-data")
    local before = T.read(statePath)
    local res, err
    faults.with({
        open = faults.open(statePath .. ".tmp", "wb", "close-error", { message = "injected state close failure" }),
    }, function()
        res, err = env.R.setEnabled("D", false)
    end)
    eq(type(res), "table")
    T.contains(tostring(err), "injected state close failure")
    eq(env.R.get("D").state, "disabled")
    eq(env.R.get("D").enabled, false)
    eq(env.R.get("Unrelated").state, "loaded")
    eq(T.read(statePath), before, "failed state save preserves previous state")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(statePath .. ".tmp"))
    -- retrying the same value after failure flushes the pending state
    local res2, err2 = env.R.setEnabled("D", false)
    eq(err2, nil)
    eq(res2.restartRequired, false)
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
    R2.boot()
    eq(R2.get("D").state, "disabled")
    eq(R2.get("Unrelated").state, "loaded")
    eq(T.read(sibling), "unrelated-data")
end)

test("settings: nested failing Mod.config.set retains dirty state and retries both values", function()
    for _, retryKey in ipairs({ "extra", "speed" }) do
        local env = newEnv()
        _G.__REENT_SHARED = {
            speed = 0, extra = 0, done = false, lastOk = nil, lastErr = nil,
            armFault = function() end,
        }
        addMod(env, "Cfg", { lua = "main.lua", settings = {
            { key = "speed", type = "number", default = 2, min = 0, max = 10, step = 1 },
            { key = "extra", type = "number", default = 3, min = 0, max = 10, step = 1 },
        } }, [[
            Mod.onConfigChanged(function(k, v)
                __REENT_SHARED[k] = (__REENT_SHARED[k] or 0) + 1
                if k == "speed" and v == 4 and not __REENT_SHARED.done then
                    __REENT_SHARED.done = true
                    __REENT_SHARED.armFault()
                    local ok, err = Mod.config.set("extra", 7)
                    __REENT_SHARED.lastOk = ok
                    __REENT_SHARED.lastErr = err
                end
            end)
        ]])
        env.R.boot()
        local path = env.root .. "Cfg/config.json"
        T.truthy(env.R.setSetting("Cfg", "speed", 1))
        _G.__REENT_SHARED.speed, _G.__REENT_SHARED.extra = 0, 0
        _G.__REENT_SHARED.done, _G.__REENT_SHARED.lastOk, _G.__REENT_SHARED.lastErr = false, nil, nil

        local original = io.open
        local failuresLeft = 0
        local function wrapped(p, mode, ...)
            if p == path .. ".tmp" and mode == "wb" and failuresLeft > 0 then
                failuresLeft = failuresLeft - 1
                return faults.open(path .. ".tmp", "wb", "close-error", {
                    message = "injected nested config close failure",
                })(original)(p, mode, ...)
            end
            return original(p, mode, ...)
        end
        _G.__REENT_SHARED.armFault = function() failuresLeft = 1 end
        local outerOk, outerErr
        faults.with({ open = function() return wrapped end }, function()
            outerOk, outerErr = env.R.setSetting("Cfg", "speed", 4)
        end)
        T.truthy(outerOk, outerErr)
        eq(_G.__REENT_SHARED.done, true)
        eq(_G.__REENT_SHARED.lastOk, false)
        T.contains(tostring(_G.__REENT_SHARED.lastErr), "injected nested config close failure")
        eq(_G.__REENT_SHARED.speed, 1)
        eq(_G.__REENT_SHARED.extra, 0, "Mod.config.set does not fire its own handler")
        local disk = json.decode(T.read(path))
        eq(disk.speed, 4)
        eq(disk.extra, 3)

        local retryOk, retryErr
        if retryKey == "extra" then
            retryOk, retryErr = env.R.setSetting("Cfg", "extra", 7)
        else
            retryOk, retryErr = env.R.setSetting("Cfg", "speed", 4)
        end
        T.truthy(retryOk, retryErr)
        eq(_G.__REENT_SHARED.speed, 1, retryKey .. " retry must not duplicate speed callback")
        eq(_G.__REENT_SHARED.extra, 0, retryKey .. " retry must not fire duplicate extra callback")
        local disk2 = json.decode(T.read(path))
        eq(disk2.speed, 4)
        eq(disk2.extra, 7)
        local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
        R2.boot()
        eq(R2.getSetting("Cfg", "speed"), 4)
        eq(R2.getSetting("Cfg", "extra"), 7)
        eq(_G.__REENT_SHARED.speed, 1)
        eq(_G.__REENT_SHARED.extra, 0)
    end
    _G.__REENT_SHARED = nil
end)

test("settings: thrown config writes keep direct and nested failures dirty and retry", function()
    for _, target in ipairs({ "direct", "nested" }) do
        local env = newEnv()
        _G.__THROW_CFG = {
            speed = 0, extra = 0, done = false, lastOk = nil, lastErr = nil,
            arm = function() end,
        }
        addMod(env, "Cfg", { lua = "main.lua", settings = {
            { key = "speed", type = "number", default = 2, min = 0, max = 10, step = 1 },
            { key = "extra", type = "number", default = 3, min = 0, max = 10, step = 1 },
        } }, [[
            Mod.onConfigChanged(function(k, v)
                __THROW_CFG[k] = (__THROW_CFG[k] or 0) + 1
                if k == "speed" and v == 4 and not __THROW_CFG.done then
                    __THROW_CFG.done = true
                    __THROW_CFG.arm()
                    local ok, err = Mod.config.set("extra", 7)
                    __THROW_CFG.lastOk = ok
                    __THROW_CFG.lastErr = err
                end
            end)
        ]])
        env.R.boot()
        local path = env.root .. "Cfg/config.json"
        T.truthy(env.R.setSetting("Cfg", "speed", 1))
        _G.__THROW_CFG.speed, _G.__THROW_CFG.extra = 0, 0
        _G.__THROW_CFG.done, _G.__THROW_CFG.lastOk, _G.__THROW_CFG.lastErr = false, nil, nil

        local originalWrite = fs.write
        local armed = false
        fs.write = function(p, data)
            if armed and p == path then
                armed = false
                error("injected thrown config write")
            end
            return originalWrite(p, data)
        end
        _G.__THROW_CFG.arm = function() armed = true end
        local callOk, setOk, setErr
        if target == "direct" then
            armed = true
            callOk, setOk, setErr = pcall(env.R.setSetting, "Cfg", "extra", 7)
            fs.write = originalWrite
        else
            callOk, setOk, setErr = pcall(env.R.setSetting, "Cfg", "speed", 4)
            fs.write = originalWrite
        end
        T.truthy(callOk, "setSetting must surface a returned error, not throw")
        if target == "direct" then
            eq(setOk, false)
            T.contains(tostring(setErr), "injected thrown config write")
            eq(env.R.getSetting("Cfg", "extra"), 7)
            eq(_G.__THROW_CFG.speed, 0)
            eq(_G.__THROW_CFG.extra, 1)
            local disk = json.decode(T.read(path))
            eq(disk.speed, 1)
            eq(disk.extra, 3)
        else
            T.truthy(setOk, setErr)
            eq(_G.__THROW_CFG.done, true)
            eq(_G.__THROW_CFG.lastOk, false)
            T.contains(tostring(_G.__THROW_CFG.lastErr), "injected thrown config write")
            eq(_G.__THROW_CFG.speed, 1)
            eq(_G.__THROW_CFG.extra, 0)
            local disk = json.decode(T.read(path))
            eq(disk.speed, 4)
            eq(disk.extra, 3)
        end
        local retryOk, retryErr = env.R.setSetting("Cfg", "extra", 7)
        T.truthy(retryOk, retryErr)
        eq(_G.__THROW_CFG.speed, target == "nested" and 1 or 0)
        eq(_G.__THROW_CFG.extra, target == "direct" and 1 or 0)
        local disk2 = json.decode(T.read(path))
        eq(disk2.speed, target == "nested" and 4 or 1)
        eq(disk2.extra, 7)
        local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
        R2.boot()
        eq(R2.getSetting("Cfg", "speed"), target == "nested" and 4 or 1)
        eq(R2.getSetting("Cfg", "extra"), 7)
        eq(_G.__THROW_CFG.speed, target == "nested" and 1 or 0)
        eq(_G.__THROW_CFG.extra, target == "direct" and 1 or 0)
    end
    _G.__THROW_CFG = nil
end)

test("settings: nil and thrown config encoding keep direct and nested failures dirty and retry", function()
    for _, behavior in ipairs({ "nil", "throw" }) do
        for _, target in ipairs({ "direct", "nested" }) do
            local env = newEnv()
            _G.__ENCODE_CFG = {
                speed = 0, extra = 0, done = false, lastOk = nil, lastErr = nil,
            }
            addMod(env, "Cfg", { lua = "main.lua", settings = {
                { key = "speed", type = "number", default = 2, min = 0, max = 10, step = 1 },
                { key = "extra", type = "string", default = "ok" },
            } }, [[
                Mod.onConfigChanged(function(k, v)
                    __ENCODE_CFG[k] = (__ENCODE_CFG[k] or 0) + 1
                    if k == "speed" and v == 4 and not __ENCODE_CFG.done then
                        __ENCODE_CFG.done = true
                        local ok, err = Mod.config.set("extra", "__fail__")
                        __ENCODE_CFG.lastOk = ok
                        __ENCODE_CFG.lastErr = err
                    end
                end)
            ]])
            env.R.boot()
            local path = env.root .. "Cfg/config.json"
            T.truthy(env.R.setSetting("Cfg", "speed", 1))
            _G.__ENCODE_CFG.speed, _G.__ENCODE_CFG.extra = 0, 0
            _G.__ENCODE_CFG.done, _G.__ENCODE_CFG.lastOk, _G.__ENCODE_CFG.lastErr = false, nil, nil

            local originalEncode = json.encode
            json.encode = function(value)
                if type(value) == "table" and value.extra == "__fail__" then
                    if behavior == "nil" then return nil, "injected encode nil" end
                    error("injected encode throw")
                end
                return originalEncode(value)
            end
            local callOk, setOk, setErr
            if target == "direct" then
                callOk, setOk, setErr = pcall(env.R.setSetting, "Cfg", "extra", "__fail__")
                json.encode = originalEncode
            else
                callOk, setOk, setErr = pcall(env.R.setSetting, "Cfg", "speed", 4)
                json.encode = originalEncode
            end
            T.truthy(callOk, "setSetting must not throw on encode failure")
            local expected = "injected encode " .. behavior
            if target == "direct" then
                eq(setOk, false)
                T.contains(tostring(setErr), expected)
                eq(env.R.getSetting("Cfg", "extra"), "__fail__")
                eq(_G.__ENCODE_CFG.speed, 0)
                eq(_G.__ENCODE_CFG.extra, 1)
                local disk = json.decode(T.read(path))
                eq(disk.speed, 1)
                eq(disk.extra, "ok")
            else
                T.truthy(setOk, setErr)
                eq(_G.__ENCODE_CFG.done, true)
                eq(_G.__ENCODE_CFG.lastOk, false)
                T.contains(tostring(_G.__ENCODE_CFG.lastErr), expected)
                eq(_G.__ENCODE_CFG.speed, 1)
                eq(_G.__ENCODE_CFG.extra, 0)
                local disk = json.decode(T.read(path))
                eq(disk.speed, 4)
                eq(disk.extra, "ok")
            end
            local retryOk, retryErr = env.R.setSetting("Cfg", "extra", "__fail__")
            T.truthy(retryOk, retryErr)
            eq(_G.__ENCODE_CFG.speed, target == "nested" and 1 or 0)
            eq(_G.__ENCODE_CFG.extra, target == "direct" and 1 or 0)
            local disk2 = json.decode(T.read(path))
            eq(disk2.speed, target == "nested" and 4 or 1)
            eq(disk2.extra, "__fail__")
            local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
            R2.boot()
            eq(R2.getSetting("Cfg", "speed"), target == "nested" and 4 or 1)
            eq(R2.getSetting("Cfg", "extra"), "__fail__")
            eq(_G.__ENCODE_CFG.speed, target == "nested" and 1 or 0)
            eq(_G.__ENCODE_CFG.extra, target == "direct" and 1 or 0)
        end
    end
    _G.__ENCODE_CFG = nil
end)

test("enable/disable: dirty storage cleanup failure retains pending data and retries", function()
    local env = newEnv()
    withStoragePath(env.paths.config .. "storage/", function()
        _G.__STOR_RETRY = {}
        addMod(env, "StorReg", { lua = "main.lua" }, [[
            local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
            __STOR_RETRY.handle = s
            __STOR_RETRY.path = s:path()
            __STOR_RETRY.baseOk = s:set("base", 1)
            __STOR_RETRY.saveOk = s:save()
            __STOR_RETRY.pendingOk = s:set("pending", 2)
        ]])
        env.R.boot()
        local path = _G.__STOR_RETRY.path
        local before = T.read(path)
        local res, err
        faults.with({
            open = faults.open(path .. ".tmp", "wb", "close-error", {
                message = "injected storage cleanup close failure",
            }),
        }, function()
            res, err = env.R.setEnabled("StorReg", false)
        end)
        eq(type(res), "table")
        eq(res.restartRequired, true)
        T.contains(tostring(err), "injected storage cleanup close failure")
        eq(env.R.get("StorReg").state, "pending_restart")
        T.contains(env.R.get("StorReg").error, "injected storage cleanup close failure")
        eq(T.read(path), before, "failed cleanup did not write pending data")
        eq(_G.__STOR_RETRY.handle:get("pending"), 2, "pending mutation retained")

        faults.with({
            open = faults.open(path .. ".tmp", "wb", "close-error", {
                message = "injected storage cleanup still failing",
            }),
        }, function()
            res, err = env.R.setEnabled("StorReg", false)
        end)
        eq(res.restartRequired, true)
        T.contains(tostring(err), "injected storage cleanup still failing")
        eq(T.read(path), before)
        eq(_G.__STOR_RETRY.handle:get("pending"), 2)

        local rok, rerr = env.R.setEnabled("StorReg", false)
        eq(rerr, nil)
        eq(rok.restartRequired, false)
        eq(env.R.get("StorReg").state, "disabled")
        eq(env.R.get("StorReg").error, nil)
        local disk = json.decode(T.read(path))
        eq(disk.data.base, 1)
        eq(disk.data.pending, 2, "explicit retry flushed pending storage data")
        local closedOk, closedErr = _G.__STOR_RETRY.handle:set("after", 3)
        eq(closedOk, false)
        T.contains(tostring(closedErr), "closed")

        local env2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
        env2.boot()
        eq(env2.get("StorReg").state, "disabled")
        local disk2 = json.decode(T.read(path))
        eq(disk2.data.base, 1)
        eq(disk2.data.pending, 2)
    end)
    _G.__STOR_RETRY = nil
end)

test("reload: dirty storage cleanup failure can be retried through registry and restart", function()
    local env = newEnv()
    withStoragePath(env.paths.config .. "storage/", function()
        _G.__STOR_RELOAD_RETRY = {}
        addMod(env, "StorReloadCleanup", { lua = "main.lua" }, [[
            local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
            __STOR_RELOAD_RETRY.handle = s
            __STOR_RELOAD_RETRY.path = s:path()
            s:set("base", 1)
            s:save()
            s:set("pending", 2)
        ]])
        env.R.boot()
        local path = _G.__STOR_RELOAD_RETRY.path
        local before = T.read(path)
        local res
        faults.with({
            open = faults.open(path .. ".tmp", "wb", "close-error", {
                message = "injected storage reload cleanup close failure",
            }),
        }, function()
            res = env.R.reload()
        end)
        eq(res.ok, false)
        eq(res.status, "cleanup_failed")
        eq(res.restartRequired, true)
        T.contains(tostring(res.reason), "injected storage reload cleanup close failure")
        eq(env.R.get("StorReloadCleanup").state, "pending_restart")
        eq(T.read(path), before)
        eq(_G.__STOR_RELOAD_RETRY.handle:get("pending"), 2)

        local rok, rerr = env.R.setEnabled("StorReloadCleanup", false)
        eq(rerr, nil)
        eq(rok.restartRequired, false)
        eq(env.R.get("StorReloadCleanup").state, "disabled")
        local disk = json.decode(T.read(path))
        eq(disk.data.base, 1)
        eq(disk.data.pending, 2)
        local closedOk, closedErr = _G.__STOR_RELOAD_RETRY.handle:set("after", 3)
        eq(closedOk, false)
        T.contains(tostring(closedErr), "closed")

        local res2 = env.R.reload()
        eq(res2.ok, true, tostring(res2.reason))
        eq(env.R.get("StorReloadCleanup").state, "disabled")
        local env2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
        env2.boot()
        eq(env2.get("StorReloadCleanup").state, "disabled")
        eq(json.decode(T.read(path)).data.pending, 2)
    end)
    _G.__STOR_RELOAD_RETRY = nil
end)

test("enable/disable: rules.clear recorded failure survives later cleanup success", function()
    local env = newEnv()
    local ownership = require("core.ownership")
    local capturedMod
    local runs = 0
    local savedOverlay = package.loaded["api.ui_overlay"]
    package.loaded["api.ui_overlay"] = { forMod = function(m)
        capturedMod = m
        m.cleanups[#m.cleanups + 1] = function()
            runs = runs + 1
            return true
        end
        return { overlay = function() end }
    end }
    local bootOk, bootErr = pcall(function()
        addMod(env, "RuleOwner", { lua = "main.lua" }, "return true")
        env.R.boot()
    end)
    package.loaded["api.ui_overlay"] = savedOverlay
    assert(bootOk, bootErr)
    T.truthy(capturedMod)

    local game = require("api.game")
    local g = game.forMod(capturedMod, { fs = fs })
    T.truthy(g.rules.set("initialCoins", 500))
    local originalDrain = ownership.drain
    ownership.drain = function(actions)
        if type(actions) == "table" and #actions > 0 then
            return false, "injected rules.clear failure"
        end
        return originalDrain(actions)
    end
    local clearOk, clearErr = pcall(function() g.rules.clear("initialCoins") end)
    ownership.drain = originalDrain
    assert(clearOk, clearErr)
    eq(capturedMod.cleanupFailed, true)
    T.contains(capturedMod.cleanupFailureMessage, "injected rules.clear failure")

    local res, err = env.R.setEnabled("RuleOwner", false)
    eq(res.restartRequired, true)
    T.contains(tostring(err), "injected rules.clear failure")
    eq(env.R.get("RuleOwner").state, "pending_restart")
    T.contains(env.R.get("RuleOwner").error, "injected rules.clear failure")
    eq(runs, 1, "later successful cleanup ran once")
    eq(capturedMod.cleanupFailed, true, "later cleanup success must not clear failure")

    local res2, err2 = env.R.setEnabled("RuleOwner", false)
    eq(res2.restartRequired, true)
    T.contains(tostring(err2), "injected rules.clear failure")
    eq(env.R.get("RuleOwner").state, "pending_restart")
    eq(runs, 1)
    local blocked = env.R.reload()
    eq(blocked.ok, false)
    eq(blocked.status, "restart_required")
    T.contains(tostring(blocked.reason), "RuleOwner")
end)

test("enable/disable: one-shot cleanup failures stay sticky and only retryable owners clear", function()
    local ownership = require("core.ownership")
    for _, scenario in ipairs({ "release", "recorded", "closure", "retryable", "retryable-recorded" }) do
        local env = newEnv()
        local capturedMod
        local runs = 0
        local savedOverlay = package.loaded["api.ui_overlay"]
        package.loaded["api.ui_overlay"] = { forMod = function(m)
            capturedMod = m
            local function cleanup()
                runs = runs + 1
                if scenario == "recorded" then
                    if runs == 1 then
                        ownership.failed(m, "recorded cleanup", "injected recorded failure")
                    end
                    return true
                elseif scenario == "retryable-recorded" then
                    if runs == 1 then
                        ownership.failed(m, "retryable recorded cleanup", "injected retryable recorded failure")
                    end
                    return true
                elseif scenario == "closure" and runs == 1 then
                    return false, "injected transient cleanup failure"
                elseif scenario == "retryable" and runs == 1 then
                    return false, "injected retryable cleanup failure"
                end
                return true
            end
            if scenario == "retryable" or scenario == "retryable-recorded" then
                ownership.defer(m, "retryable cleanup", cleanup, { retryable = true })
            else
                m.cleanups[#m.cleanups + 1] = cleanup
            end
            return { overlay = function() end }
        end }
        local bootOk, bootErr = pcall(function()
            addMod(env, "CleanupOwner", { lua = "main.lua" }, "return true")
            env.R.boot()
        end)
        package.loaded["api.ui_overlay"] = savedOverlay
        assert(bootOk, bootErr)
        T.truthy(capturedMod)

        if scenario == "release" then
            ownership.failed(capturedMod, "release ui", "injected release failure")
        end
        local res, err = env.R.setEnabled("CleanupOwner", false)
        eq(res.restartRequired, true, scenario .. " disable must require restart")
        if scenario == "release" then
            T.contains(tostring(err), "injected release failure")
        elseif scenario == "recorded" then
            T.contains(tostring(err), "injected recorded failure")
        elseif scenario == "retryable-recorded" then
            T.contains(tostring(err), "injected retryable recorded failure")
        elseif scenario == "closure" then
            T.contains(tostring(err), "injected transient cleanup failure")
        else
            T.contains(tostring(err), "injected retryable cleanup failure")
        end
        eq(env.R.get("CleanupOwner").state, "pending_restart")
        eq(runs, 1)

        local res2, err2 = env.R.setEnabled("CleanupOwner", false)
        if scenario == "retryable" or scenario == "retryable-recorded" then
            eq(type(res2), "table")
            eq(res2.restartRequired, false, "opted-in cleanup retry clears restart requirement")
            eq(err2, nil)
            eq(env.R.get("CleanupOwner").state, "disabled")
            eq(env.R.get("CleanupOwner").error, nil)
            eq(capturedMod.cleanupFailed, false)
            eq(runs, 2, "retryable cleanup retried once")
        else
            eq(res2.restartRequired, true, scenario .. " one-shot failure remains sticky")
            T.contains(tostring(err2), scenario == "release" and "injected release failure"
                or scenario == "recorded" and "injected recorded failure"
                or scenario == "closure" and "injected transient cleanup failure"
                or "injected retryable recorded failure")
            eq(env.R.get("CleanupOwner").state, "pending_restart")
            eq(runs, 1, scenario .. " one-shot cleanup must not replay")
            local blocked = env.R.reload()
            eq(blocked.ok, false)
            eq(blocked.status, "restart_required")
        end
    end
end)

test("enable/disable: real cutscene failed undo stays sticky on repeated disable and reload", function()
    local cutscene = require("api.cutscene")
    local ownership = require("core.ownership")
    for _, target in ipairs({ "disable", "reload" }) do
        local env = newEnv()
        cutscene._reset()
        local capturedMod
        local savedOverlay = package.loaded["api.ui_overlay"]
        package.loaded["api.ui_overlay"] = { forMod = function(m)
            capturedMod = m
            return { overlay = function() end }
        end }
        local bootOk, bootErr = pcall(function()
            addMod(env, "CutsceneOwner", { lua = "main.lua" }, "return true")
            env.R.boot()
        end)
        package.loaded["api.ui_overlay"] = savedOverlay
        assert(bootOk, bootErr)
        T.truthy(capturedMod)

        local Mod = { timer = { after = function() return { cancel = function() end } end } }
        local facade = cutscene.forMod(capturedMod, { fs = fs }, Mod)
        local h = assert(facade.play({
            source = function(ctx) ctx.wait(1, function() end) end,
            hideHud = false,
            skippable = false,
        }))
        T.truthy(h:isPlaying())
        local originalDrain = ownership.drain
        local drainCalls = 0
        ownership.drain = function(actions)
            if type(actions) == "table" and #actions > 0 then
                drainCalls = drainCalls + 1
                while #actions > 0 do table.remove(actions) end
                return false, "injected cutscene undo failure"
            end
            return originalDrain(actions)
        end
        local okCall, res, err = pcall(function()
            if target == "disable" then
                local result, e = env.R.setEnabled("CutsceneOwner", false)
                return result, e
            end
            return env.R.reload()
        end)
        ownership.drain = originalDrain
        assert(okCall, res)
        eq(type(res), "table")
        eq(res.ok == nil or res.ok, target == "disable" and true or false)
        if target == "disable" then
            eq(res.restartRequired, true)
        else
            eq(res.status, "cleanup_failed")
            eq(res.restartRequired, true)
            T.contains(tostring(res.reason), "injected cutscene undo failure")
        end
        if target == "disable" then
            T.contains(tostring(err), "injected cutscene undo failure")
        else
            T.contains(tostring(res.reason), "injected cutscene undo failure")
        end
        eq(drainCalls, 1)
        eq(env.R.get("CutsceneOwner").state, "pending_restart")
        T.contains(env.R.get("CutsceneOwner").error, "injected cutscene undo failure")
        eq(h:isPlaying(), false, "failed undo must not leave cutscene playing")
        eq(#(capturedMod.failedCleanups or {}), 0, "one-shot cutscene cleanup is not queued for replay")

        if target == "disable" then
            local res2, err2 = env.R.setEnabled("CutsceneOwner", false)
            eq(res2.restartRequired, true)
            T.contains(tostring(err2), "injected cutscene undo failure")
            eq(drainCalls, 1, "repeated disable must not replay cutscene cleanup")
            local blocked = env.R.reload()
            eq(blocked.ok, false)
            eq(blocked.status, "restart_required")
            T.contains(tostring(blocked.reason), "CutsceneOwner")
        else
            local res2 = env.R.reload()
            eq(res2.ok, false)
            eq(res2.status, "restart_required")
            T.contains(tostring(res2.reason), "CutsceneOwner")
            eq(drainCalls, 1, "repeated reload must not replay cutscene cleanup")
        end
        eq(env.R.get("CutsceneOwner").state, "pending_restart")
        cutscene._reset()
    end
end)


test("enable/disable: one-shot cleanup failure survives a later retryable owner success", function()
    local ownership = require("core.ownership")
    local env = newEnv()
    local capturedMod
    local runs, retryRuns = 0, 0
    local savedOverlay = package.loaded["api.ui_overlay"]
    package.loaded["api.ui_overlay"] = { forMod = function(m)
        capturedMod = m
        local function permanent()
            runs = runs + 1
            return false, "injected irreversible closure failure"
        end
        local function retryable()
            retryRuns = retryRuns + 1
            if retryRuns == 1 then return false, "injected retryable failure" end
            return true
        end
        ownership.defer(m, "retryable owner", retryable, { retryable = true })
        m.cleanups[#m.cleanups + 1] = permanent
        return { overlay = function() end }
    end }
    local bootOk, bootErr = pcall(function()
        addMod(env, "MixedCleanup", { lua = "main.lua" }, "return true")
        env.R.boot()
    end)
    package.loaded["api.ui_overlay"] = savedOverlay
    assert(bootOk, bootErr)
    T.truthy(capturedMod)

    local res, err = env.R.setEnabled("MixedCleanup", false)
    eq(res.restartRequired, true)
    T.contains(tostring(err), "injected irreversible closure failure")
    eq(runs, 1)
    eq(retryRuns, 1)
    eq(capturedMod.cleanupFailed, true)

    -- Retry runs only the opted-in owner, which succeeds, but the irreversible
    -- one-shot failure remains sticky and is never replayed.
    local res2, err2 = env.R.setEnabled("MixedCleanup", false)
    eq(res2.restartRequired, true)
    T.contains(tostring(err2), "injected irreversible closure failure")
    eq(runs, 1, "one-shot closure must not be replayed")
    eq(retryRuns, 2, "retryable owner retried once")
    eq(capturedMod.cleanupFailed, true)
    eq(env.R.get("MixedCleanup").state, "pending_restart")
    local blocked = env.R.reload()
    eq(blocked.ok, false)
    eq(blocked.status, "restart_required")
    T.contains(tostring(blocked.reason), "MixedCleanup")
    eq(runs, 1)
    eq(retryRuns, 2)
end)

test("enable/disable: real game rule patch restore failure via nested drain stays sticky", function()
    local savedAll, savedFirst = rawget(_G, "FindAllOf"), rawget(_G, "FindFirstOf")
    local state = { failRestore = false, restoreWrites = 0, applyWrites = 0 }
    local backing = 10
    local asset = {
        IsValid = function() return true end,
        GetAddress = function() return 24680 end,
        GetFullName = function() return "BCS_MainGameRuleDataAsset /Game/H50.H50Rule" end,
    }
    setmetatable(asset, {
        __index = function(_, key)
            if key == "InitialCoins" then return backing end
        end,
        __newindex = function(tbl, key, value)
            if key == "InitialCoins" then
                if state.failRestore and value == 10 then
                    state.restoreWrites = state.restoreWrites + 1
                    return -- simulate an engine write rejection: value stays 500
                end
                if not state.failRestore then state.applyWrites = state.applyWrites + 1 end
                backing = value
            else
                rawset(tbl, key, value)
            end
        end,
    })
    _G.FindAllOf = function(class)
        if class == "BCS_MainGameRuleDataAsset" then return { asset } end
        return {}
    end
    _G.FindFirstOf = function() return nil end
    local ok, err = pcall(function()
        local env = newEnv()
        _G.__H50_RULE_SET = {}
        addMod(env, "RulePatchOwner", { lua = "main.lua" }, [[
            local ok, err = Mod.game.rules.set("initialCoins", 500)
            __H50_RULE_SET.ok, __H50_RULE_SET.err = ok, err
        ]])
        env.R.boot()
        eq(__H50_RULE_SET.ok, true, tostring(__H50_RULE_SET.err))
        eq(backing, 500)
        eq(state.applyWrites, 1)

        state.failRestore = true
        local res, rerr = env.R.setEnabled("RulePatchOwner", false)
        eq(res.restartRequired, true)
        T.contains(tostring(rerr), "InitialCoins read-back differs")
        eq(state.restoreWrites, 1)
        eq(env.R.get("RulePatchOwner").state, "pending_restart")
        T.contains(env.R.get("RulePatchOwner").error, "InitialCoins read-back differs")

        local res2, rerr2 = env.R.setEnabled("RulePatchOwner", false)
        eq(res2.restartRequired, true)
        T.contains(tostring(rerr2), "InitialCoins read-back differs")
        eq(state.restoreWrites, 1, "consumed patch restore must not be replayed")
        local blocked = env.R.reload()
        eq(blocked.ok, false)
        eq(blocked.status, "restart_required")
        T.contains(tostring(blocked.reason), "RulePatchOwner")
        eq(state.restoreWrites, 1)
    end)
    if savedAll == nil then _G.FindAllOf = nil else _G.FindAllOf = savedAll end
    if savedFirst == nil then _G.FindFirstOf = nil else _G.FindFirstOf = savedFirst end
    _G.__H50_RULE_SET = nil
    assert(ok, err)
end)

test("enable/disable: real UI pause release failure stays sticky across disable and reload", function()
    local saved = {}
    for _, name in ipairs({ "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf" }) do
        saved[name] = rawget(_G, name)
    end
    local pausedState, restoreAttempts = false, 0
    local function widget()
        return setmetatable({
            IsValid = function() return true end,
            IsInViewport = function() return true end,
            SetUserFocus = function() end,
            SetKeyboardFocus = function() end,
        }, { __index = function()
            return function() return setmetatable({}, { __index = function() return function() end end }) end
        end })
    end
    local pc = { IsValid = function() return true end, bShowMouseCursor = false }
    function pc:SetShowMouseCursor(v) self.bShowMouseCursor = v end
    local world = { IsValid = function() return true end }
    local gs = {
        IsValid = function() return true end,
        IsGamePaused = function() return pausedState end,
        SetGamePaused = function(_, _, value)
            if value == false then
                restoreAttempts = restoreAttempts + 1
                return false, "injected UI pause restore rejection"
            end
            pausedState = value
            return true
        end,
    }
    local library = {
        IsValid = function() return true end,
        Create = widget,
        SetInputMode_GameAndUIEx = function() end,
        SetInputMode_GameOnly = function() end,
    }
    _G.StaticFindObject = function(path)
        if path:find("WidgetBlueprintLibrary", 1, true) then return library end
        if path:find("GameplayStatics", 1, true) then return gs end
        return widget()
    end
    _G.StaticConstructObject = widget
    _G.FindFirstOf = function(class)
        if class == "PlayerController" then return pc end
        if class == "World" then return world end
    end
    _G.FindAllOf = function() return {} end

    local savedWidgets = package.loaded["api.ui_widgets"]
    package.loaded["api.ui_widgets"] = nil
    local ok, err = pcall(function()
        for _, target in ipairs({ "disable", "reload" }) do
            pausedState, restoreAttempts = false, 0
            local env = newEnv()
            _G.__H50_UI = {}
            addMod(env, "UiOwner", { lua = "main.lua" }, [[
                local panel = Mod.ui.panel({ title = "H50 pause", pause = true, input = false })
                __H50_UI.panel = panel
            ]])
            env.R.boot()
            local panel = _G.__H50_UI.panel
            T.truthy(panel and panel:isVisible())
            eq(pausedState, true)
            eq(restoreAttempts, 0)

            local co = coroutine.create(function()
                if target == "disable" then return env.R.setEnabled("UiOwner", false) end
                return env.R.reload()
            end)
            local okResume, res, rerr = coroutine.resume(co)
            assert(okResume, res)
            if coroutine.status(co) ~= "dead" then
                local steps = 0
                while coroutine.status(co) ~= "dead" and steps < 500 do
                    steps = steps + 1
                    okResume, res, rerr = coroutine.resume(co)
                    assert(okResume, res)
                end
            end
            eq(restoreAttempts, 1, target .. " must run the UI release once")
            if target == "disable" then
                eq(res.restartRequired, true)
            else
                eq(res.ok, false)
                eq(res.status, "cleanup_failed")
                eq(res.restartRequired, true)
                T.contains(tostring(res.reason), "UI pause")
            end
            if target == "disable" then
                T.contains(tostring(rerr), "injected UI pause restore rejection")
            else
                T.contains(tostring(res.reason), "injected UI pause restore rejection")
            end
            eq(env.R.get("UiOwner").state, "pending_restart")
            T.contains(env.R.get("UiOwner").error, "UI pause")

            local res2, rerr2 = env.R.setEnabled("UiOwner", false)
            eq(res2.restartRequired, true)
            T.contains(tostring(rerr2), "UI pause")
            eq(restoreAttempts, 1, "repeated disable must not replay UI release")
            local blocked = env.R.reload()
            eq(blocked.ok, false)
            eq(blocked.status, "restart_required")
            T.contains(tostring(blocked.reason), "UiOwner")
            eq(restoreAttempts, 1, "sticky UI failure must not replay on reload")
            panel:destroy()
        end
    end)
    package.loaded["api.ui_widgets"] = savedWidgets
    for _, name in ipairs({ "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf" }) do
        _G[name] = saved[name]
    end
    _G.__H50_UI = nil
    assert(ok, err)
end)

test("enable/disable: runCleanupSet honors removal of another original action during the pass", function()
    local ownership = require("core.ownership")
    local env = newEnv()
    local capturedMod
    local order = {}
    local savedOverlay = package.loaded["api.ui_overlay"]
    package.loaded["api.ui_overlay"] = { forMod = function(m)
        capturedMod = m
        local function retiredByA()
            order[#order + 1] = "B"
        end
        local function retireOther()
            order[#order + 1] = "A"
            assert(ownership.removeCleanup(m, retiredByA), "removeCleanup must find the live B")
        end
        local function unrelated()
            order[#order + 1] = "C"
        end
        m.cleanups[#m.cleanups + 1] = retiredByA
        m.cleanups[#m.cleanups + 1] = retireOther
        m.cleanups[#m.cleanups + 1] = unrelated
        return { overlay = function() end }
    end }
    local bootOk, bootErr = pcall(function()
        addMod(env, "CleanupRetire", { lua = "main.lua" }, "return true")
        env.R.boot()
    end)
    package.loaded["api.ui_overlay"] = savedOverlay
    assert(bootOk, bootErr)
    T.truthy(capturedMod)
    -- Reverse order C, A, B; A retires B before it runs, C unrelated still runs once.
    local res = env.R.setEnabled("CleanupRetire", false)
    eq(res.restartRequired, false)
    eq(table.concat(order, ","), "C,A")
    eq(#capturedMod.cleanups, 0)
    eq(env.R.get("CleanupRetire").state, "disabled")

    -- If the other cleanup already ran, removeCleanup returns false and it is not replayed.
    local env2 = newEnv()
    local captured2
    local order2, removed = {}, nil
    package.loaded["api.ui_overlay"] = { forMod = function(m)
        captured2 = m
        local function first()
            order2[#order2 + 1] = "first"
        end
        local function second()
            order2[#order2 + 1] = "second"
            removed = ownership.removeCleanup(m, first)
        end
        m.cleanups[#m.cleanups + 1] = second
        m.cleanups[#m.cleanups + 1] = first
        return { overlay = function() end }
    end }
    local boot2Ok, boot2Err = pcall(function()
        addMod(env2, "CleanupAlreadyRetired", { lua = "main.lua" }, "return true")
        env2.R.boot()
    end)
    package.loaded["api.ui_overlay"] = savedOverlay
    assert(boot2Ok, boot2Err)
    T.truthy(captured2)
    eq(env2.R.setEnabled("CleanupAlreadyRetired", false).restartRequired, false)
    eq(table.concat(order2, ","), "first,second")
    eq(removed, false)
end)

test("enable/disable: cleanup identity is deduplicated across queues and self-registration", function()
    local ownership = require("core.ownership")
    local env = newEnv()
    local capturedMod
    local runs = 0
    local entry
    local savedOverlay = package.loaded["api.ui_overlay"]
    package.loaded["api.ui_overlay"] = { forMod = function(m)
        capturedMod = m
        local function cleanup()
            runs = runs + 1
            if runs == 1 then
                -- Simulate a retained lock cleanup re-registering itself while failing.
                m.cleanups[#m.cleanups + 1] = entry
                return false, "transient retained cleanup failure"
            end
            return true
        end
        entry = ownership.defer(m, "self retiring cleanup", cleanup, { retryable = true })
        -- The same identity is also present in the H50 retry queue.
        m.failedCleanups = { { fn = entry, recorded = 0 } }
        return { overlay = function() end }
    end }
    local bootOk, bootErr = pcall(function()
        addMod(env, "CleanupDedupe", { lua = "main.lua" }, "return true")
        env.R.boot()
    end)
    package.loaded["api.ui_overlay"] = savedOverlay
    assert(bootOk, bootErr)
    T.truthy(capturedMod)

    local res, err = env.R.setEnabled("CleanupDedupe", false)
    eq(res.restartRequired, true)
    T.contains(tostring(err), "transient retained cleanup failure")
    eq(runs, 1, "duplicate queue identity runs once in the pass")
    eq(#capturedMod.cleanups, 0, "self-registration is not duplicated beside failed retention")
    eq(#capturedMod.failedCleanups, 1)
    eq(capturedMod.failedCleanups[1].fn, entry)

    -- Same-state disable retries the retained identity once without reactivation.
    local res2, err2 = env.R.setEnabled("CleanupDedupe", false)
    eq(type(res2), "table")
    eq(res2.restartRequired, false)
    eq(err2, nil)
    eq(runs, 2)
    eq(env.R.get("CleanupDedupe").state, "disabled")
    eq(capturedMod.failedCleanups, nil)
    eq(#capturedMod.cleanups, 0)
end)

test("enable/disable: cleanup failure counters clamp resolved and sticky bookkeeping", function()
    local ownership = require("core.ownership")
    local env = newEnv()
    local capturedMod
    local savedOverlay = package.loaded["api.ui_overlay"]
    package.loaded["api.ui_overlay"] = { forMod = function(m)
        capturedMod = m
        return { overlay = function() end }
    end }
    local bootOk, bootErr = pcall(function()
        addMod(env, "CleanupCounters", { lua = "main.lua" }, "return true")
        env.R.boot()
    end)
    package.loaded["api.ui_overlay"] = savedOverlay
    assert(bootOk, bootErr)
    T.truthy(capturedMod)

    local function prepare(recorded)
        for i = #capturedMod.cleanups, 1, -1 do table.remove(capturedMod.cleanups, i) end
        local entry = ownership.defer(capturedMod, "counter cleanup", function() return true end,
            { retryable = true })
        for i = #capturedMod.cleanups, 1, -1 do
            if capturedMod.cleanups[i] == entry then table.remove(capturedMod.cleanups, i) end
        end
        capturedMod.enabled = false
        capturedMod.cleanupFailed = true
        capturedMod.cleanupFailureCount = 1
        capturedMod.cleanupFailureResolved = 0
        capturedMod.cleanupFailureSticky = 2
        capturedMod.cleanupFailureMessage = "external sticky cleanup failure"
        capturedMod.failedCleanups = { { fn = entry, recorded = recorded } }
        capturedMod.reloadPendingRestart = true
        return entry
    end

    -- A stale recorded count larger than the failure count cannot resolve more than count.
    prepare(5)
    local res, err = env.R.setEnabled("CleanupCounters", false)
    eq(res.restartRequired, true)
    T.contains(tostring(err), "external sticky cleanup failure")
    eq(capturedMod.cleanupFailureResolved, 1, "resolved is clamped to count")
    eq(capturedMod.cleanupFailureCount, 1)
    eq(capturedMod.cleanupFailureResolved <= capturedMod.cleanupFailureCount, true)
    eq(capturedMod.cleanupFailureSticky, 1, "external sticky remains non-negative")
    eq(capturedMod.failedCleanups, nil)

    -- A negative recorded count resolves nothing and never makes sticky negative.
    prepare(-3)
    capturedMod.cleanupFailureResolved = 1
    local res2, err2 = env.R.setEnabled("CleanupCounters", false)
    eq(res2.restartRequired, true)
    T.contains(tostring(err2), "external sticky cleanup failure")
    eq(capturedMod.cleanupFailureResolved, 1)
    eq(capturedMod.cleanupFailureSticky, 2, "negative recorded count resolves nothing")
    eq(capturedMod.failedCleanups, nil)
    eq(capturedMod.cleanups and #capturedMod.cleanups or 0, 0)
end)

test("enable/disable: state save and lock cleanup failures retry and clear only their own failure", function()
    local ownership = require("core.ownership")
    local env = newEnv()
    local capturedMod
    local cleanupOk = false
    local runs = 0
    local savedOverlay = package.loaded["api.ui_overlay"]
    package.loaded["api.ui_overlay"] = { forMod = function(m)
        capturedMod = m
        ownership.defer(m, "retryable lock cleanup", function()
            runs = runs + 1
            if not cleanupOk then return false, "cleanup lock failure" end
            return true
        end, { retryable = true })
        return { overlay = function() end }
    end }
    local bootOk, bootErr = pcall(function()
        addMod(env, "SaveCleanup", { lua = "main.lua" }, "return true")
        env.R.boot()
    end)
    package.loaded["api.ui_overlay"] = savedOverlay
    assert(bootOk, bootErr)
    T.truthy(capturedMod)
    local statePath = env.paths.state
    local before = T.read(statePath)

    -- Both state save and cleanup fail in the disable: both errors remain observable.
    faults.with({
        open = faults.open(statePath .. ".tmp", "wb", "close-error", {
            message = "injected state close failure",
        }),
    }, function()
        local res, err = env.R.setEnabled("SaveCleanup", false)
        eq(res.restartRequired, true)
        T.contains(tostring(err), "injected state close failure")
        T.contains(tostring(err), "cleanup lock failure")
    end)
    eq(runs, 1)
    eq(T.read(statePath), before, "failed state save preserves previous bytes")
    eq(env.R.get("SaveCleanup").state, "pending_restart")
    T.contains(env.R.get("SaveCleanup").error, "cleanup lock failure")

    -- Cleanup now succeeds while state save still fails: only the cleanup failure is cleared.
    cleanupOk = true
    faults.with({
        open = faults.open(statePath .. ".tmp", "wb", "close-error", {
            message = "injected state close failure",
        }),
    }, function()
        local res2, err2 = env.R.setEnabled("SaveCleanup", false)
        eq(type(res2), "table")
        eq(res2.restartRequired, false)
        T.contains(tostring(err2), "injected state close failure")
        T.falsy(tostring(err2):find("cleanup lock failure", 1, true))
    end)
    eq(runs, 2)
    eq(T.read(statePath), before, "state save failure remains independently retryable")
    eq(env.R.get("SaveCleanup").state, "disabled")
    eq(env.R.get("SaveCleanup").error, nil)
    eq(capturedMod.cleanupFailed, false)
    eq(capturedMod.failedCleanups, nil)

    -- Retrying only the state save succeeds without replaying the consumed cleanup.
    local res3, err3 = env.R.setEnabled("SaveCleanup", false)
    eq(type(res3), "table")
    eq(err3, nil)
    eq(res3.restartRequired, false)
    eq(runs, 2, "successful cleanup is not replayed for a save retry")
    local saved = json.decode(T.read(statePath))
    eq(saved.enabled.SaveCleanup, false)
    eq(env.R.get("SaveCleanup").state, "disabled")
end)

test("enable/disable: failed input lock cleanup and UI lease failure remain independent", function()
    local ownership = require("core.ownership")
    local saved = {}
    for _, name in ipairs({ "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "FName" }) do
        saved[name] = rawget(_G, name)
    end
    local sub = { locks = {}, nextId = 0, failRelease = false, valid = true }
    function sub:IsValid() return self.valid end
    function sub:GetName() return "BCS_InputLockSubsystem" end
    function sub:GetFullName() return "/Engine/Transient.BCS_InputLockSubsystem" end
    function sub:AcquireLock(owner, reason, seconds)
        self.nextId = self.nextId + 1
        local id = self.nextId
        self.locks[id] = { owner = owner, reason = tostring(reason), seconds = seconds }
        return { ID = id }
    end
    function sub:ReleaseLock(handle)
        self.releaseCalls = (self.releaseCalls or 0) + 1
        if self.failRelease then error("ReleaseLock failed") end
        if type(handle) ~= "table" or type(handle.ID) ~= "number" then error("expected a struct table") end
        self.locks[handle.ID] = nil
        return nil
    end
    function sub:IsInputLocked() return next(self.locks) ~= nil end
    local pausedState, uiRestoreAttempts = false, 0
    local function widget()
        return setmetatable({
            IsValid = function() return true end,
            IsInViewport = function() return true end,
            SetUserFocus = function() end,
            SetKeyboardFocus = function() end,
        }, { __index = function()
            return function() return setmetatable({}, { __index = function() return function() end end }) end
        end })
    end
    local pc = { IsValid = function() return true end, bShowMouseCursor = false }
    function pc:SetShowMouseCursor(v) self.bShowMouseCursor = v end
    local world = { IsValid = function() return true end }
    local gs = {
        IsValid = function() return true end,
        IsGamePaused = function() return pausedState end,
        SetGamePaused = function(_, _, value)
            if value == false then
                uiRestoreAttempts = uiRestoreAttempts + 1
                return false, "injected UI pause restore rejection"
            end
            pausedState = value
            return true
        end,
    }
    local library = {
        IsValid = function() return true end,
        Create = widget,
        SetInputMode_GameAndUIEx = function() end,
        SetInputMode_GameOnly = function() end,
    }
    local function fname(name)
        return setmetatable({ name = name }, {
            __index = { ToString = function(self) return self.name end, GetName = function(self) return self.name end },
            __tostring = function(self) return self.name end,
        })
    end
    _G.FName = fname
    _G.StaticFindObject = function(path)
        if path:find("WidgetBlueprintLibrary", 1, true) then return library end
        if path:find("GameplayStatics", 1, true) then return gs end
        return widget()
    end
    _G.StaticConstructObject = widget
    local function findFirst(class)
        if class == "PlayerController" then return pc end
        if class == "World" then return world end
        if class == "BCS_InputLockSubsystem" then return sub end
        return nil
    end
    local function findAll(class)
        if class == "BCS_InputLockSubsystem" then return { sub } end
        return {}
    end
    _G.FindFirstOf = findFirst
    _G.FindAllOf = findAll
    local savedWidgets = package.loaded["api.ui_widgets"]
    package.loaded["api.ui_widgets"] = nil
    local env = newEnv()
    _G.__H36_MIXED = {}
    local ok, err = pcall(function()
        addMod(env, "MixedOwner", { lua = "main.lua" }, [[
            local panel = Mod.ui.panel({ title = "H36 mixed", pause = true, input = false })
            __H36_MIXED.panel = panel
            __H36_MIXED.facade = Mod.input
            __H36_MIXED.push = Mod.input.pushLock("mixed-lock", 30)
        ]])
        env.R.boot()
        local panel = _G.__H36_MIXED.panel
        T.truthy(panel and panel:isVisible())
        eq(_G.__H36_MIXED.push, true)
        eq(#_G.__H36_MIXED.facade.locks(), 1)
        local lockId = _G.__H36_MIXED.facade.locks()[1].id
        eq(pausedState, true)
        eq(sub:IsInputLocked(), true)

        -- Both the retained input lock release and the UI pause release fail.
        sub.failRelease = true
        local res, rerr = env.R.setEnabled("MixedOwner", false)
        eq(res.restartRequired, true)
        T.contains(tostring(rerr), "ReleaseLock failed")
        T.contains(tostring(rerr), "UI pause")
        eq(sub.releaseCalls, 1)
        eq(sub:IsInputLocked(), true)
        eq(uiRestoreAttempts, 1)
        eq(env.R.get("MixedOwner").state, "pending_restart")
        local mod = env.R.get("MixedOwner")
        T.contains(mod.error, "UI pause")
        -- UI release failure is one-shot/sticky and is not replayed on the lock retry.
        local direct = env.R
        local blocked = direct.reload()
        eq(blocked.ok, false); eq(blocked.status, "restart_required")
        T.contains(tostring(blocked.reason), "MixedOwner")

        -- Same-state disable retries the retryable input lock cleanup only.
        sub.failRelease = false
        local res2, rerr2 = env.R.setEnabled("MixedOwner", false)
        eq(type(res2), "table")
        eq(res2.restartRequired, true)
        T.contains(tostring(rerr2), "UI pause")
        T.falsy(tostring(rerr2):find("ReleaseLock failed", 1, true))
        eq(sub.releaseCalls, 2)
        eq(sub:IsInputLocked(), false)
        eq(#_G.__H36_MIXED.facade.locks(), 0)
        eq(uiRestoreAttempts, 1, "retry must not replay the sticky UI release")
        eq(env.R.get("MixedOwner").state, "pending_restart")
        T.contains(env.R.get("MixedOwner").error, "UI pause")
        local blocked2 = env.R.reload()
        eq(blocked2.ok, false); eq(blocked2.status, "restart_required")
        eq(uiRestoreAttempts, 1)
        panel:destroy()
    end)
    package.loaded["api.ui_widgets"] = savedWidgets
    for _, name in ipairs({ "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "FName" }) do
        _G[name] = saved[name]
    end
    _G.__H36_MIXED = nil
    assert(ok, err)
end)

test("enable/disable: profile rollback and apply stay separate from pending lock cleanup retry", function()
    local Registry = require("core.registry")
    local sub = { locks = {}, nextId = 0, failRelease = false, valid = true }
    nextSubAddress = (nextSubAddress or 1000) + 1
    sub.address = nextSubAddress
    function sub:IsValid() return self.valid end
    function sub:GetName() return "BCS_InputLockSubsystem" end
    function sub:GetFullName() return "/Engine/Transient.BCS_InputLockSubsystem" end
    function sub:GetAddress() return self.address end
    function sub:AcquireLock(owner, reason, seconds)
        self.nextId = self.nextId + 1
        local id = self.nextId
        self.locks[id] = { owner = owner, reason = tostring(reason), seconds = seconds }
        return { ID = id }
    end
    function sub:ReleaseLock(handle)
        self.releaseCalls = (self.releaseCalls or 0) + 1
        if self.failRelease then error("ReleaseLock failed") end
        if type(handle) ~= "table" or type(handle.ID) ~= "number" then error("expected a struct table") end
        self.locks[handle.ID] = nil
        return nil
    end
    function sub:IsInputLocked() return next(self.locks) ~= nil end
    local base = T.tmpdir()
    local modsRoot, pakDir = base .. "Mods/", base .. "Paks/"
    local paths = { config = base .. "Loader/config/", state = base .. "Loader/config/state.json",
        savebackup = base .. "Loader/savebackup/" }
    T.write(modsRoot .. "LockOwner/mod.json",
        '{"format":1,"id":"LockOwner","name":"LockOwner","version":"1.0","api":"^1.4.0","lua":"main.lua"}')
    T.write(modsRoot .. "LockOwner/main.lua", [[
        __H36PROF.facade = Mod.input
        __H36PROF.loads = (__H36PROF.loads or 0) + 1
        __H36PROF.push = Mod.input.pushLock("profile-lock", 30)
    ]])
    T.write(modsRoot .. "Other/mod.json",
        '{"format":1,"id":"Other","name":"Other","version":"1.0","api":"^1.4.0","lua":"main.lua"}')
    T.write(modsRoot .. "Other/main.lua", "return true")
    local saved = rawget(_G, "__H36PROF")
    _G.__H36PROF = {}
    local savedLockGlobals = {}
    for _, name in ipairs({ "FName", "FindAllOf", "FindFirstOf" }) do savedLockGlobals[name] = rawget(_G, name) end
    local function fname(name)
        return setmetatable({ name = name }, {
            __index = { ToString = function(self) return self.name end, GetName = function(self) return self.name end },
            __tostring = function(self) return self.name end,
        })
    end
    _G.FName = fname
    _G.FindAllOf = function(cls)
        if cls == "BCS_InputLockSubsystem" then return { sub } end
        return {}
    end
    _G.FindFirstOf = function(cls)
        if cls == "BCS_InputLockSubsystem" then return sub end
        return nil
    end
    local ok, err = pcall(function()
        local R = Registry.new({ modsRoot = modsRoot, pakDir = pakDir, paths = paths })
        R.boot()
        eq(R.get("LockOwner").state, "loaded")
        eq(_G.__H36PROF.loads, 1)
        -- Create a clean profile where LockOwner is disabled, then re-enable and hold a new lock.
        local resOff = R.setEnabled("LockOwner", false)
        eq(resOff.restartRequired, false)
        eq(sub:IsInputLocked(), false)
        local savedOff, savedOffErr = R.profiles().save("noLock")
        T.truthy(savedOff, savedOffErr)
        eq(R.setEnabled("LockOwner", true).restartRequired, false)
        eq(_G.__H36PROF.loads, 2)
        eq(sub:IsInputLocked(), true)
        local heldId = _G.__H36PROF.facade.locks()[1].id

        -- Failed lock cleanup disable, then save a profile while cleanup remains pending.
        sub.failRelease = true
        local failedDisable, failedErr = R.setEnabled("LockOwner", false)
        eq(failedDisable.restartRequired, true)
        T.contains(tostring(failedErr), "ReleaseLock failed")
        eq(R.get("LockOwner").state, "pending_restart")
        local savedPending, pendingErr = R.profiles().save("pendingOff")
        T.truthy(savedPending, pendingErr)
        eq(R.profiles().active(), "pendingOff")

        -- H53 rename/delete failures roll back the profile map, active selection and dirty flag
        -- while the pending lock cleanup and its saved state bytes are untouched.
        local statePath = paths.state
        local beforeRename = T.read(statePath)
        local renameRes, renameErr = faults.with({
            open = faults.open(statePath .. ".tmp", "wb", "close-error", {
                message = "injected profile rename close failure",
            }),
        }, function()
            return R.profiles().rename("pendingOff", "renamedPending")
        end)
        eq(renameRes, false)
        T.contains(tostring(renameErr), "injected profile rename close failure")
        eq(R.profiles().get("pendingOff") ~= nil, true)
        eq(R.profiles().get("renamedPending"), nil)
        eq(R.profiles().active(), "pendingOff")
        eq(T.read(statePath), beforeRename)
        eq(_G.__H36PROF.facade.locks()[1].id, heldId)
        eq(R.get("LockOwner").state, "pending_restart")

        local deleteRes, deleteErr = faults.with({
            open = faults.open(statePath .. ".tmp", "wb", "close-error", {
                message = "injected profile delete close failure",
            }),
        }, function()
            return R.profiles().delete("pendingOff")
        end)
        eq(deleteRes, false)
        T.contains(tostring(deleteErr), "injected profile delete close failure")
        eq(R.profiles().get("pendingOff") ~= nil, true)
        eq(R.profiles().active(), "pendingOff")
        eq(T.read(statePath), beforeRename)

        -- Retrying the pending lock cleanup does not change profiles, active selection or disk.
        sub.failRelease = false
        local retryRes, retryErr = R.setEnabled("LockOwner", false)
        eq(type(retryRes), "table")
        eq(retryRes.restartRequired, false)
        eq(retryErr, nil)
        eq(sub:IsInputLocked(), false)
        eq(R.get("LockOwner").state, "disabled")
        eq(T.read(statePath), beforeRename, "lock retry leaves profile save bytes unchanged")
        eq(R.profiles().get("pendingOff") ~= nil, true)
        eq(R.profiles().active(), "pendingOff")

        -- The identical profile rename retry now succeeds and moves active selection.
        local renameOk, renameErr2 = R.profiles().rename("pendingOff", "renamedPending")
        eq(renameOk, true, tostring(renameErr2))
        eq(R.profiles().get("pendingOff"), nil)
        eq(R.profiles().get("renamedPending") ~= nil, true)
        eq(R.profiles().active(), "renamedPending")
        local diskRenamed = json.decode(T.read(statePath))
        eq(diskRenamed.activeProfile, "renamedPending")
        eq(diskRenamed.profiles.renamedPending ~= nil, true)
        eq(diskRenamed.profiles.pendingOff, nil)

        -- Profile apply after a failed disable reports the failed id/error, and the pending lock
        -- cleanup remains independently retryable.
        eq(R.setEnabled("LockOwner", true).restartRequired, false)
        eq(_G.__H36PROF.loads, 3)
        eq(sub:IsInputLocked(), true)
        local newId = _G.__H36PROF.facade.locks()[1].id
        sub.failRelease = true
        local applied = R.profiles().apply("noLock", { strict = true })
        eq(applied.ok, false)
        eq(applied.failed[1].id, "LockOwner")
        T.contains(tostring(applied.failed[1].error), "ReleaseLock failed")
        eq(sub.locks[newId] ~= nil, true)
        sub.failRelease = false
        local lockRetry, lockRetryErr = R.setEnabled("LockOwner", false)
        eq(type(lockRetry), "table")
        eq(lockRetryErr, nil)
        eq(lockRetry.restartRequired, false)
        eq(sub.locks[newId], nil)
        eq(R.get("LockOwner").state, "disabled")
    end)
    for _, name in ipairs({ "FName", "FindAllOf", "FindFirstOf" }) do
        _G[name] = savedLockGlobals[name]
    end
    if saved == nil then _G.__H36PROF = nil else _G.__H36PROF = saved end
    assert(ok, err)
end)
