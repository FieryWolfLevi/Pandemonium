-- H49 explicit per-mod native plugin metadata, state, panel model and restart semantics.
local manifest = require("core.manifest")
local stateMod = require("core.state")
local fs = require("core.fs")
local json = require("core.json")
local nativePlugins = require("core.native_plugins")
local Registry = require("core.registry")
local test, eq = T.test, T.eq
local truthy, falsy, contains = T.truthy, T.falsy, T.contains

local SHA = string.rep("a", 64)
local function modJson(extra)
    return '{"format":1,"id":"A","name":"A","version":"1"' .. (extra or "") .. '}'
end
local function nativeJson(fields)
    return modJson(',"nativeEntry":' .. fields)
end
local function nativeFields(over)
    local base = { path = "version.dll", sha256 = SHA, architecture = "x64", role = "standalone" }
    for k, v in pairs(over or {}) do
        if v == false then base[k] = nil else base[k] = v end
    end
    return base
end

test("H49 manifest: nativeEntry explicit metadata validates and normalizes", function()
    local m, err = manifest.parse(nativeJson(json.encode(nativeFields({
        settings = { "PukeyFOVMod.ini", "sub\\More.ini" }, gameBuildSha256 = string.upper(SHA),
    }))), "A")
    T.truthy(m, err)
    eq(m.nativeEntry.path, "version.dll")
    eq(m.nativeEntry.sha256, SHA)
    eq(m.nativeEntry.architecture, "x64")
    eq(m.nativeEntry.role, "standalone")
    eq(m.nativeEntry.settings[1], "PukeyFOVMod.ini")
    eq(m.nativeEntry.settings[2], "sub/More.ini")
    eq(m.nativeEntry.gameBuildSha256, SHA)

    -- Explicit proxy role parses; runtime blocks it as unsupported.
    local proxy = assert(manifest.parse(nativeJson(json.encode(nativeFields({ role = "proxy" }))), "A"))
    eq(proxy.nativeEntry.role, "proxy")
    -- Original filename version.dll is allowed only with explicit metadata, not inferred.
    local plain = assert(manifest.parse(modJson(), "A"))
    eq(plain.nativeEntry, nil)

    local function bad(fields, needle)
        local _, e = manifest.parse(nativeJson(json.encode(fields)), "A")
        T.truthy(e, "expected invalid nativeEntry: " .. needle)
        contains(tostring(e), needle)
    end
    bad(nativeFields({ path = "../version.dll" }), "nativeEntry.path")
    bad(nativeFields({ path = "/abs/version.dll" }), "nativeEntry.path")
    bad(nativeFields({ path = "C:/x/version.dll" }), "nativeEntry.path")
    bad(nativeFields({ path = "plugin.exe" }), "nativeEntry.path")
    bad(nativeFields({ sha256 = "xyz" }), "sha256")
    bad(nativeFields({ architecture = "mips" }), "architecture")
    bad(nativeFields({ role = "host" }), "role")
    bad(nativeFields({ settings = { "../x.ini" } }), "settings")
    bad(nativeFields({ settings = { "a.ini", "A.INI" } }), "duplicate")
    bad(nativeFields({ gameBuildSha256 = "short" }), "gameBuildSha256")
    local _, e = manifest.parse(nativeJson('{"path":"version.dll","sha256":"' .. SHA .. '","architecture":"x64","role":"standalone","extra":1}'), "A")
    contains(tostring(e), "unknown 'nativeEntry' field")
    local _, e2 = manifest.parse(nativeJson('"version.dll"'), "A")
    contains(tostring(e2), "nativeEntry")
end)

test("H49 state: native enablement defaults off, persists independently, keeps baseline bytes", function()
    local d = T.tmpdir()
    local s = stateMod.load(fs, d .. "state.json")
    eq(s.isNativeEnabled("Fov"), false)
    s.setEnabled("Fov", true)
    T.truthy(s.save())
    local text = T.read(d .. "state.json")
    falsy(text:find("nativeEnabled", 1, true), "default off must not add nativeEnabled noise")
    local s2 = stateMod.load(fs, d .. "state.json")
    eq(s2.isNativeEnabled("Fov"), false)
    s2.setNativeEnabled("Fov", true)
    T.truthy(s2.save())
    local saved = json.decode(T.read(d .. "state.json"))
    eq(saved.nativeEnabled.Fov, true)
    eq(saved.enabled.Fov, true)
    local s3 = stateMod.load(fs, d .. "state.json")
    eq(s3.isNativeEnabled("Fov"), true)
    eq(s3.isEnabled("Fov"), true)
    s3.setEnabled("Fov", false)
    T.truthy(s3.save())
    local s4 = stateMod.load(fs, d .. "state.json")
    eq(s4.isNativeEnabled("Fov"), true, "native toggle stays independent of Lua/pak enabled state")
    eq(s4.isEnabled("Fov"), false)
end)

local function withStatus(files, fn)
    local d = T.tmpdir()
    for rel, content in pairs(files or {}) do T.write(d .. rel, content) end
    local old = rawget(_G, "PNDM")
    local paths = {}
    for k, v in pairs(old and old.paths or {}) do paths[k] = v end
    paths.native = d
    paths.native_status = d .. "status.json"
    _G.PNDM = { version = "test", paths = paths }
    nativePlugins.reset()
    local ok, err = pcall(fn, d)
    if old then _G.PNDM = old else _G.PNDM = nil end
    nativePlugins.reset()
    if not ok then error(err, 0) end
end

local function statusJson(entries, extra)
    local s = { schema = 1, pid = 1, started_at = 1, bypassed = false, entries = entries }
    for k, v in pairs(extra or {}) do s[k] = v end
    return json.encode(s)
end
local function entry(over)
    local base = { id = "Fov", phase = "loaded", reason = "mapped once", path = "version.dll",
        sha256 = SHA, architecture = "x64", role = "standalone", requested = true, settings = {} }
    for k, v in pairs(over or {}) do base[k] = v end
    return base
end

test("H49 native model: last startup result, blocked reason, enablement and restart truth", function()
    local meta = { path = "version.dll", sha256 = SHA, architecture = "x64", role = "standalone", settings = { "Fov.ini" } }
    -- Missing status: no false loaded/blocked claim; enabling needs restart.
    withStatus({}, function()
        local off = nativePlugins.describe("Fov", meta, false, true)
        eq(off.lastPhase, "not_run"); eq(off.enabled, false); eq(off.restartRequired, false)
        eq(off.requested, false); eq(off.blocked, false)
        local on = nativePlugins.describe("Fov", meta, true, true)
        eq(on.lastPhase, "not_run"); eq(on.restartRequired, true)
        eq(on.owner, nativePlugins.OWNER)
        contains(on.trust, "not Lua-isolated or sandboxed")
    end)
    -- Loaded result matching current metadata/enablement needs no restart.
    withStatus({ ["status.json"] = statusJson({ entry({ settings = { "Fov.ini" } }) }) }, function()
        local d = nativePlugins.describe("Fov", meta, true, true)
        eq(d.lastPhase, "loaded"); eq(d.lastReason, "mapped once")
        eq(d.restartRequired, false); eq(d.blocked, false)
        -- Disabling a loaded plugin requires a restart; no live unload.
        eq(nativePlugins.describe("Fov", meta, false, true).restartRequired, true)
        -- Changing metadata identity requires a restart.
        local changed = { path = "version.dll", sha256 = string.rep("b", 64), architecture = "x64", role = "standalone" }
        eq(nativePlugins.describe("Fov", changed, true, true).restartRequired, true)
        -- Safe-boot bypass is truthful and asks for a normal restart to load.
        eq(nativePlugins.describe("Fov", meta, true, true).lastPhase, "loaded")
    end)
    withStatus({ ["status.json"] = statusJson({ entry({ phase = "blocked", reason = "unsupported proxy role: requires proxy ownership", requested = true }) }) }, function()
        local d = nativePlugins.describe("Fov", meta, true, true)
        eq(d.blocked, true); eq(d.lastPhase, "blocked")
        contains(d.blockedReason, "unsupported proxy role")
        eq(d.restartRequired, true)
    end)
    withStatus({ ["status.json"] = statusJson({ entry({ phase = "failed", reason = "LoadLibraryW failed (win32 error 193)" }) }) }, function()
        local d = nativePlugins.describe("Fov", meta, true, true)
        eq(d.blocked, true); contains(d.blockedReason, "193")
    end)
    withStatus({ ["status.json"] = statusJson({ entry({ phase = "bypassed", reason = "safe boot bypass: no-lua", requested = true }) }, { bypassed = true, bypass_reason = "no-lua" }) }, function()
        local d = nativePlugins.describe("Fov", meta, true, true)
        eq(d.lastPhase, "bypassed"); eq(d.bypassed, true); eq(d.bypassReason, "no-lua")
        eq(d.restartRequired, true)
    end)
    -- Malformed status is ignored, never mistaken for loaded.
    withStatus({ ["status.json"] = "{broken" }, function()
        local d = nativePlugins.describe("Fov", meta, false, true)
        eq(d.lastPhase, "not_run"); eq(d.restartRequired, false)
    end)
    withStatus({ ["status.json"] = statusJson({ entry({ phase = "disabled", requested = false, settings = { "Fov.ini" } }) }) }, function()
        local d = nativePlugins.describe("Fov", meta, false, true)
        eq(d.lastPhase, "disabled"); eq(d.restartRequired, false)
    end)
end)

local function writeMod(mods, id, native, extra)
    local mf = { format = 1, id = id, name = id, version = "1.0.0", api = "^1.0" }
    if native then mf.nativeEntry = native end
    for k, v in pairs(extra or {}) do mf[k] = v end
    T.write(mods .. id .. "/mod.json", json.encode(mf))
end

test("H49 Registry: native toggle persists separately and reload asks restart without unloading", function()
    local root = T.tmpdir()
    local mods, pak, cfg = root .. "Mods/", root .. "Paks/", root .. "config/"
    os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
    local paths = { mods = mods, pak = pak, config = cfg, state = cfg .. "state.json",
        savebackup = root .. "savebackup/", dump = root .. "dump/", native = root .. "native/",
        native_status = root .. "native/status.json" }
    writeMod(mods, "Fov", nativeFields(), { lua = nil })
    writeMod(mods, "Plain", nil)
    local reg = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
    reg.boot()
    local info = reg.get("Fov")
    truthy(info.native); eq(info.native.path, "version.dll"); eq(info.nativeEnabled, false)
    eq(reg.get("Plain").native, nil)
    eq(reg.restartRequired(), false)
    local res, err = reg.setNativeEnabled("Fov", true)
    truthy(res.ok, err); eq(res.saved, true); eq(res.restartRequired, true)
    local saved = json.decode(T.read(paths.state))
    eq(saved.nativeEnabled.Fov, true)
    eq(reg.get("Fov").nativeEnabled, true)
    eq(reg.restartRequired(), true)
    -- Reload validation treats native toggle as restart-required and does not unload anything.
    local reload = reg.reload()
    eq(reload.ok, false); eq(reload.status, "restart_required"); eq(reload.restartRequired, true)
    contains(tostring(reload.reason), "native")
    -- Disabling restores requested false; no live unload call exists.
    local res2 = assert(reg.setNativeEnabled("Fov", false))
    truthy(res2.ok); eq(res2.restartRequired, false)
    eq(reg.get("Fov").nativeEnabled, false)
    local bad, berr = reg.setNativeEnabled("Plain", true)
    eq(bad.ok, false); contains(tostring(berr), "nativeEntry")
    -- Editing nativeEntry metadata also requires a restart in reload validation.
    assert(reg.setNativeEnabled("Fov", true))
    writeMod(mods, "Fov", nativeFields({ sha256 = string.rep("b", 64) }))
    local reload2 = reg.reload()
    eq(reload2.ok, false); eq(reload2.status, "restart_required")
    contains(tostring(reload2.reason), "nativeEntry")
end)

test("H49F: native restart truth compares architecture/settings/build pin fields", function()
    local meta = { path = "version.dll", sha256 = SHA, architecture = "x64", role = "standalone",
        settings = { "Fov.ini" }, gameBuildSha256 = string.rep("b", 64) }
    withStatus({ ["status.json"] = statusJson({ entry({
        architecture = "x64", settings = { "Fov.ini" }, game_build_sha256 = string.rep("b", 64),
    }) }) }, function()
        local base = nativePlugins.describe("Fov", meta, true, true)
        eq(base.restartRequired, false)
        local arch = { path = meta.path, sha256 = meta.sha256, architecture = "x86", role = "standalone",
            settings = meta.settings, gameBuildSha256 = meta.gameBuildSha256 }
        eq(nativePlugins.describe("Fov", arch, true, true).restartRequired, true)
        local settings = { path = meta.path, sha256 = meta.sha256, architecture = "x64", role = "standalone",
            settings = { "Other.ini" }, gameBuildSha256 = meta.gameBuildSha256 }
        eq(nativePlugins.describe("Fov", settings, true, true).restartRequired, true)
        local pin = { path = meta.path, sha256 = meta.sha256, architecture = "x64", role = "standalone",
            settings = meta.settings, gameBuildSha256 = string.rep("c", 64) }
        eq(nativePlugins.describe("Fov", pin, true, true).restartRequired, true)
    end)
end)

test("H49F: toggling native enablement back to startup value does not stick restart-required", function()
    local d = T.tmpdir()
    local sha = SHA
    local status = statusJson({ entry({ sha256 = sha, requested = true }) })
    local old = rawget(_G, "PNDM")
    local paths = {}
    for k, v in pairs(old and old.paths or {}) do paths[k] = v end
    paths.native = d
    paths.native_status = d .. "status.json"
    _G.PNDM = { version = "test", paths = paths }
    nativePlugins.reset()
    local ok, err = pcall(function()
        T.write(d .. "status.json", status)
        local root = T.tmpdir()
        local mods, pak, cfg = root .. "Mods/", root .. "Paks/", root .. "config/"
        os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
        local regPaths = { mods = mods, pak = pak, config = cfg, state = cfg .. "state.json",
            savebackup = root .. "savebackup/", dump = root .. "dump/", native = d,
            native_status = d .. "status.json" }
        local mf = { format = 1, id = "Fov", name = "Fov", version = "1.0.0", api = "^1.0",
            nativeEntry = nativeFields() }
        T.write(mods .. "Fov/mod.json", json.encode(mf))
        T.write(cfg .. "state.json", json.encode({ enabled = { Fov = true },
            nativeEnabled = { Fov = true }, order = { "Fov" } }))
        local reg = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = regPaths })
        reg.boot()
        eq(reg.restartRequired(), false)
        local off = assert(reg.setNativeEnabled("Fov", false))
        eq(off.restartRequired, true)
        eq(reg.restartRequired(), true)
        local on = assert(reg.setNativeEnabled("Fov", true))
        eq(on.restartRequired, false)
        eq(reg.restartRequired(), false)
        writeMod(mods, "Plain", nil)
        local reload = reg.reload()
        eq(reload.ok, true, tostring(reload.reason))
        eq(reload.restartRequired, false)
    end)
    if old then _G.PNDM = old else _G.PNDM = nil end
    nativePlugins.reset()
    if not ok then error(err, 0) end
end)


test("H49F: invalid mod.json keeps explicit native metadata for panel/result alignment", function()
    local d = T.tmpdir()
    local root = T.tmpdir()
    local mods, pak, cfg = root .. "Mods/", root .. "Paks/", root .. "config/"
    os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
    T.write(mods .. "Bad/mod.json", json.encode({ format = 1, id = "Other", name = "Bad", version = "1",
        nativeEntry = nativeFields() }))
    local reg = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false,
        paths = { mods = mods, pak = pak, config = cfg, state = cfg .. "state.json",
            savebackup = root .. "savebackup/", dump = root .. "dump/" } })
    reg.boot()
    local info = reg.get("Bad")
    truthy(info and info.error, "invalid manifest must stay error")
    truthy(info.native, "explicit native metadata must survive invalid manifest for panel explanation")
    eq(info.native.path, "version.dll")
    eq(info.native.sha256, SHA)
end)


test("H49F: reload detects changed native settings and build pin metadata", function()
    local root = T.tmpdir()
    local mods, pak, cfg = root .. "Mods/", root .. "Paks/", root .. "config/"
    os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
    local paths = { mods = mods, pak = pak, config = cfg, state = cfg .. "state.json",
        savebackup = root .. "savebackup/", dump = root .. "dump/" }
    local baseFields = nativeFields({ settings = { "Fov.ini" }, gameBuildSha256 = string.rep("b", 64) })
    writeMod(mods, "Fov", baseFields, { lua = nil })
    T.write(mods .. "Fov/Fov.ini", "[Pandemonium]\neffect=alpha\n")
    local reg = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
    reg.boot()
    writeMod(mods, "Fov", nativeFields({ settings = { "Other.ini" }, gameBuildSha256 = string.rep("b", 64) }), { lua = nil })
    local changedSettings = reg.reload()
    eq(changedSettings.ok, false); eq(changedSettings.status, "restart_required")
    contains(tostring(changedSettings.reason), "nativeEntry")
    -- Restore and change only the pinned build identity.
    writeMod(mods, "Fov", baseFields, { lua = nil })
    T.write(mods .. "Fov/Fov.ini", "[Pandemonium]\neffect=alpha\n")
    local reg2 = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
    reg2.boot()
    writeMod(mods, "Fov", nativeFields({ settings = { "Fov.ini" }, gameBuildSha256 = string.rep("c", 64) }), { lua = nil })
    local changedPin = reg2.reload()
    eq(changedPin.ok, false); eq(changedPin.status, "restart_required")
    contains(tostring(changedPin.reason), "nativeEntry")
end)
