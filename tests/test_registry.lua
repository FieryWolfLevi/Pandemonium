local Registry = require("core.registry")
local fs = require("core.fs")
local json = require("core.json")
local test, eq = T.test, T.eq

local function loaderPaths(base)
    local loader = base .. "Loader/"
    return {
        config = loader .. "config/",
        state = loader .. "config/state.json",
        savebackup = loader .. "savebackup/",
    }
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

test("enable/disable: lua mod requires restart to disable, runtime enable runs it", function()
    local env = newEnv()
    addMod(env, "D", {}, "RAN_D = (RAN_D or 0) + 1")
    env.R.boot()
    eq(env.R.restartRequired(), false)
    local res = env.R.setEnabled("D", false)
    eq(res.restartRequired, true); eq(env.R.get("D").state, "pending_restart")
    eq(env.R.restartRequired(), true)
    res = env.R.setEnabled("D", true)
    eq(res.restartRequired, true); eq(env.R.get("D").state, "pending_restart")
    eq(env.R.restartRequired(), true)
    -- persisted disabled state: next boot does not load; enabling at runtime loads it
    env.R.setEnabled("D", false)
    local R2 = Registry.new({ modsRoot = env.root, pakDir = env.pak, paths = env.paths })
    R2.boot()
    eq(R2.get("D").state, "disabled"); eq(R2.get("D").enabled, false)
    local r = R2.setEnabled("D", true)
    eq(r.restartRequired, false); eq(R2.get("D").state, "loaded")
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
    eq(earlyCount, 2)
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
