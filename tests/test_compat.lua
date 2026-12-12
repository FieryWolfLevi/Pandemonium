local semver = require("core.semver")
local gv = require("core.gameversion")
local manifest = require("core.manifest")
local deprecate = require("api.deprecate")
local Registry = require("core.registry")
local json = require("core.json")
local stateMod = require("core.state")
local fs = require("core.fs")
local test, eq = T.test, T.eq
local APIV = require("core.version")

test("semver parse/compare/short", function()
    eq(semver.format(semver.parse("1.2")), "1.2.0")
    eq(semver.parse("1.2.3.4"), nil); eq(semver.parse("abc"), nil); eq(semver.parse(nil), nil)
    eq(semver.parse("v2.0.1-beta+5")[3], 1)
    eq(semver.compare(semver.parse("1.10.0"), semver.parse("1.9.9")), 1)
    eq(semver.short("1.1.0"), "1.1"); eq(semver.short("1.0.3"), "1.0.3")
end)

test("semver ranges", function()
    local function ok(v, r, want) eq(semver.satisfies(v, r), want, v .. " vs " .. r) end
    ok("1.1.0", "^1.0", true);  ok("1.0.0", "^1.0", true);  ok("2.0.0", "^1.0", false); ok("0.9.9", "^1.0", false)
    ok("0.2.5", "^0.2", true);  ok("0.3.0", "^0.2", false); ok("0.0.3", "^0.0.3", true); ok("0.0.4", "^0.0.3", false)
    ok("1.2.9", "~1.2", true);  ok("1.3.0", "~1.2", false); ok("1.9.0", "~1", true)
    ok("1.1.0", ">=1.1", true); ok("1.0.9", ">=1.1", false)
    ok("1.1.0", "1.1.0", true); ok("1.1.1", "1.1.0", false); ok("1.1.7", "1.1", true); ok("1.2.0", "1.1.x", false)
    ok("2.0.0", ">1", true);    ok("1.9.0", ">1", false);   ok("1.5.0", "<2", true); ok("2.0.0", "<=1", false)
    ok("1.5.0", ">=1.1 <2", true); ok("2.5.0", ">=1.1 <2", false); ok("9.9.9", "*", true)
    ok("garbage", "^1", false)
    eq(select(2, semver.parseRange("^^")) ~= nil, true)
    eq(semver.parseRange(""), nil)
    eq(semver.parseRange("^1.x"), nil)
end)

test("game version parsers", function()
    eq(gv.parseTitleText("Ver.1.0.0"), "1.0.0"); eq(gv.parseTitleText("Ver.1.0.3"), "1.0.3")
    eq(gv.parseTitleText("Ver 2.1"), "2.1.0"); eq(gv.parseTitleText("hello"), nil); eq(gv.parseTitleText(5), nil)
    eq(gv.parseAcf('"AppState"\n{\n\t"appid"\t\t"4150720"\n\t"buildid"\t\t"1234567"\n}'), "1234567")
    eq(gv.parseAcf("nope"), nil)
    eq(gv.readSteamBuild({ read = function() return '"buildid"  "42"' end }), "42")
    eq(gv.readSteamBuild({ read = function() error("x") end }), nil)
    local w = { Version = { GetText = function() return { ToString = function() return "Ver.1.0.1" end } end } }
    eq(gv.readTitleWidget(w), "1.0.1")
    eq(gv.readTitleWidget({}), nil)
    T.contains(gv.compareWarning("1.0.0", "1.0.3"), "you have 1.0.3")
    T.contains(gv.compareWarning("1.0.3", "1.0.0"), "older")
    eq(gv.compareWarning("1.0.0", "1.0.0"), nil); eq(gv.compareWarning("1.0.0", nil), nil)
end)

test("manifest: api and game fields", function()
    local base = { format = 1, id = "A", name = "A", version = "1" }
    local function with(extra) local t = {}; for k, v in pairs(base) do t[k] = v end; for k, v in pairs(extra) do t[k] = v end; return t end
    local m = assert(manifest.validate(with({ api = "^1.0", game = "1.0" })))
    eq(m.api, "^1.0"); eq(m.game, "1.0.0")
    eq(assert(manifest.validate(base)).api, nil)
    local _, e1 = manifest.validate(with({ api = "^^" })); T.contains(e1, "'api'")
    local _, e2 = manifest.validate(with({ api = 1 })); T.contains(e2, "'api'")
    local _, e3 = manifest.validate(with({ game = "new" })); T.contains(e3, "'game'")
end)

test("deprecate wraps once per mod and reports", function()
    local reported, calls = {}, 0
    local t = {}
    deprecate(t, "old", { since = "1.1.0", removeIn = "2.0.0", replacement = "Mod.new", modId = "M",
        report = function(m) reported[#reported + 1] = m end, fn = function(a) calls = calls + 1; return a * 2 end })
    eq(t.old(2), 4); eq(t.old(3), 6)
    eq(calls, 2); eq(#reported, 1)
    eq(reported[1], "uses deprecated Mod.old (since 1.1, removed in 2.0) - use Mod.new")
    eq(deprecate.message("x", { label = "Mod.a.b" }), "uses deprecated Mod.a.b")
end)

test("state keeps game version and debug flag", function()
    local dir = T.tmpdir()
    local s = stateMod.load(fs, dir .. "state.json")
    s.setGame("1.0.0", "99"); s.debug = true; s.save()
    local s2 = stateMod.load(fs, dir .. "state.json")
    eq(s2.game.version, "1.0.0"); eq(s2.game.buildId, "99"); eq(s2.debug, true)
    local s3 = stateMod.load(fs, dir .. "none.json"); eq(next(s3.game), nil)
end)

local function loaderPaths(base)
    local loader = base .. "Loader/"
    return {
        config = loader .. "config/",
        state = loader .. "config/state.json",
        savebackup = loader .. "savebackup/",
    }
end

local function newReg(stateGame)
    local base = T.tmpdir()
    local root = base .. "Mods/"
    local paths = loaderPaths(base)
    if stateGame then T.write(paths.state, json.encode({ enabled = {}, order = {}, game = stateGame })) end
    return Registry.new({ modsRoot = root, pakDir = base .. "P/", steamManifest = false, paths = paths }), root, paths
end
local function add(root, id, extra, lua)
    local m = { format = 1, id = id, name = id, version = "1" }
    for k, v in pairs(extra or {}) do m[k] = v end
    T.write(root .. id .. "/mod.json", json.encode(m))
    T.write(root .. id .. "/main.lua", lua or "LOADED = true")
end

test("registry: api range gating and ModInfo compat", function()
    local R, root = newReg()
    add(root, "Good", { api = "^1.0" })
    add(root, "TooNew", { api = "^2.0" }, "error('must not run')")
    add(root, "NoApi", {})
    R.boot()
    local g, n, na = R.get("Good"), R.get("TooNew"), R.get("NoApi")
    eq(g.state, "loaded"); eq(g.compat, "ok"); eq(#g.warnings, 0)
    eq(n.state, "error"); eq(n.compat, "incompatible")
    eq(n.error, "needs mod API ^2.0, loader has " .. APIV)
    eq(na.state, "loaded"); eq(na.compat, "warn"); T.contains(na.warnings[1], "no api declared")
    eq(R.modApiVersion, APIV)
end)

test("registry: game version warnings, cache and title detection", function()
    local R, root, paths = newReg({ version = "1.0.3" })
    add(root, "Old", { api = "^1.0", game = "1.0.0" })
    add(root, "Same", { api = "^1.0", game = "1.0.3" })
    add(root, "Future", { api = "^1.0", game = "2.0.0" })
    R.boot()
    eq(R.gameInfo().version, "1.0.3"); eq(R.gameInfo().source, "cache")
    eq(R.get("Old").compat, "warn"); T.contains(R.get("Old").warnings[1], "tested on game 1.0.0, you have 1.0.3")
    eq(R.get("Same").compat, "ok")
    T.contains(R.get("Future").warnings[1], "older")
    eq(R.get("Old").state, "loaded") -- still loads
    -- title screen reports a different version
    local w = { Version = { GetText = function() return "Ver.1.0.0" end } }
    R.fireTitleScreen(w)
    eq(R.gameInfo().version, "1.0.0"); eq(R.gameInfo().source, "title")
    eq(R.get("Old").compat, "ok"); eq(R.get("Same").compat, "warn")
    local st = json.decode(T.read(paths.state))
    eq(st.game.version, "1.0.0")
end)

test("registry: steam build id fallback", function()
    local base = T.tmpdir()
    T.write(base .. "app.acf", '"AppState"\n{\n "buildid"\t"777"\n}')
    local paths = loaderPaths(base)
    local R = Registry.new({ modsRoot = base .. "Mods/", pakDir = base .. "P/", steamManifest = base .. "app.acf", paths = paths })
    R.boot()
    eq(R.gameInfo().build, "777")
    eq(json.decode(T.read(paths.state)).game.buildId, "777")
end)

test("registry: deprecated Mod.key shows up in ModInfo.warnings", function()
    local R, root = newReg()
    add(root, "Old", { api = "^1.0", settings = { { key = "hk", label = "k", type = "key", default = "F6" } } },
        "KEYV = Mod.key('hk'); Mod.key('hk')")
    R.boot()
    local i = R.get("Old")
    eq(i.state, "loaded"); eq(i.compat, "warn")
    eq(#i.warnings, 1); T.contains(i.warnings[1], "deprecated Mod.key (since 1.1, removed in 2.0) - use Mod.keys.fromSetting")
    local n = 0
    for _, l in ipairs(T.logs) do if l:find("uses deprecated Mod.key", 1, true) then n = n + 1 end end
    T.truthy(n >= 1)
end)
