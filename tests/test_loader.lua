-- Tests for the loader infrastructure added in 1.2.0:
-- manifest metadata, data-conflict report and save backup.
local manifest = require("core.manifest")
local conflictsMod = require("core.conflicts")
local savebackup = require("core.savebackup")
local stateMod = require("core.state")
local Registry = require("core.registry")
local fs = require("core.fs")
local json = require("core.json")
local test, eq = T.test, T.eq

local function manifestTable(extra)
    local m = { format = 1, id = "A", name = "A", version = "1.0.0" }
    for k, v in pairs(extra or {}) do m[k] = v end
    return m
end

test("manifest: touchesSave and permissions", function()
    local m, err = manifest.validate(manifestTable())
    T.truthy(m, err)
    eq(m.touchesSave, false); eq(#m.permissions, 0)

    m, err = manifest.validate(manifestTable({
        touchesSave = true, permissions = { "network", "files.read" },
    }))
    T.truthy(m, err)
    eq(m.touchesSave, true)
    eq(#m.permissions, 2); eq(m.permissions[1], "network"); eq(m.permissions[2], "files.read")

    -- Unknown top-level fields stay allowed (forward compatibility); a removed field is just ignored.
    m, err = manifest.validate(manifestTable({ somethingNew = { a = 1 }, affectsBalance = true }))
    T.truthy(m, err)
    eq(m.affectsBalance, nil)

    local _, e = manifest.validate(manifestTable({ touchesSave = "yes" }))
    T.contains(e, "touchesSave")
    _, err = manifest.validate(manifestTable({ permissions = "network" })); T.contains(err, "permissions")
    _, err = manifest.validate(manifestTable({ permissions = { "Network" } })); T.contains(err, "permissions")
    _, err = manifest.validate(manifestTable({ permissions = { "net work" } })); T.contains(err, "permissions")
    _, err = manifest.validate(manifestTable({ permissions = { "" } })); T.contains(err, "permissions")
    _, err = manifest.validate(manifestTable({ permissions = { "network", "network" } })); T.contains(err, "duplicate")
    T.truthy(manifest.PERMISSIONS.network)
end)

test("manifest: update/homepage/issues/license/authors still validate together", function()
    local m, err = manifest.validate(manifestTable({
        update = { github = "owner/repo" },
        homepage = "https://example.com/mod",
        issues = "https://example.com/mod/issues",
        license = "MIT", authors = { "Ada", "Grace" },
        permissions = { "network" },
    }))
    T.truthy(m, err)
    eq(m.update.github, "owner/repo"); eq(m.update.asset, "A-*.zip")
    eq(m.homepage, "https://example.com/mod"); eq(m.license, "MIT")
    eq(#m.authors, 2); eq(m.permissions[1], "network")
end)

test("conflicts: claims, sorted report, warnings, release", function()
    local c = conflictsMod.new()
    eq(c.claim("drink", 3001, "A"), true)
    eq(c.claim("drink", 3001, "A"), true, "the same mod can re-register")
    local ok, err = c.claim("drink", 3001, "B")
    eq(ok, false); T.contains(err, "A")
    T.contains(err, "B")
    local list = c.list()
    eq(#list, 1); eq(list[1].kind, "drink"); eq(list[1].id, "3001")
    eq(list[1].mods[1], "A"); eq(list[1].mods[2], "B")
    local w = c.warningsFor("A")
    eq(#w, 1); T.contains(w[1], "data conflict: drink '3001'"); T.contains(w[1], "B")
    eq(#c.warningsFor("C"), 0)

    -- A different kind or id is not a clash.
    eq(c.claim("card", 3001, "A"), true)
    eq(c.claim("drink", 3002, "B"), true)
    eq(#c.list(), 1)

    -- Only active mods count.
    local onlyA = function(id) return id == "A" end
    eq(#c.list(onlyA), 0)

    eq(#c.claimsFor("B"), 2)
    eq(c.release("drink", 3001, "B"), true)
    eq(#c.list(), 0)
    c.claim("text", "MENU_X", "A"); c.claim("text", "MENU_X", "B")
    eq(c.releaseAll("B"), 2)
    eq(#c.list(), 0)
    eq(c.count(), 3)
end)

test("conflicts: report order is deterministic and listeners fire", function()
    local c = conflictsMod.new()
    local changes = 0
    local off = c.onChange(function() changes = changes + 1 end)
    c.claim("text", "Z_KEY", "M2"); c.claim("text", "Z_KEY", "M1")
    c.claim("drink", "9", "M1"); c.claim("drink", "9", "M2")
    local list = c.list()
    eq(#list, 2)
    eq(list[1].kind, "drink"); eq(list[1].id, "9")
    eq(list[2].kind, "text"); eq(list[2].id, "Z_KEY")
    eq(list[2].mods[1], "M1"); eq(list[2].mods[2], "M2")
    T.truthy(changes > 0)
    off(); local before = changes
    c.claim("rule", "freeChanges", "M3"); eq(changes, before)
end)

test("savebackup: LocalLow AllianceArts folder is tried first", function()
    local d = T.tmpdir()
    local low = d .. "Profile/AppData/LocalLow"
    local save = low .. "/AllianceArts/PUKEY_GODDESS_SHOT_TRICK"
    T.write(save .. "/GameData.sav", "g")
    T.write(save .. "/SystemData.sav", "s")
    local env = { LOCALLOW = low, USERPROFILE = d .. "Profile", LOCALAPPDATA = d .. "Profile/AppData/Local" }
    eq(savebackup.candidates(env)[1], save)
    eq(savebackup.findSaveDir(fs, env), save)
    -- without the shell-provided folder the USERPROFILE fallback finds the same place
    eq(savebackup.findSaveDir(fs, { USERPROFILE = d .. "Profile" }), save)
    local res = assert(savebackup.ensure(fs, { backupRoot = d .. "bk", env = env, now = 1700000000 }))
    eq(#res.files, 2); eq(res.saveDir, save)
end)

test("conflicts: asset replacement claims are documented kinds and reported", function()
    local c = conflictsMod.new()
    T.truthy(conflictsMod.isKnownKind("asset"))
    eq(c.claim("asset", "/Game/Icons/Drink", "A"), true)
    local ok = c.claim("asset", "/Game/Icons/Drink", "B")
    eq(ok, false)
    local report = c.list()
    eq(#report, 1); eq(report[1].kind, "asset")
    eq(report[1].id, "/Game/Icons/Drink")
    eq(report[1].mods[1], "A"); eq(report[1].mods[2], "B")
end)

test("savebackup: discover candidates, copy only .sav, unique folders", function()
    local d = T.tmpdir()
    local localApp = d .. "LocalAppData"
    local save = localApp .. "/PUKEY_GODDESS_SHOT_TRICK/Saved/SaveGames"
    T.write(save .. "/GameData.sav", "save-data")
    T.write(save .. "/Profile.sav", "profile")
    T.write(save .. "/notes.txt", "not a save")
    local env = { LOCALAPPDATA = localApp }
    local cand = savebackup.candidates(env)
    eq(cand[1], save)
    eq(savebackup.findSaveDir(fs, env), save)

    local root = d .. "Loader/savebackup"
    local res, err = savebackup.ensure(fs, { backupRoot = root, env = env, now = 1700000000 })
    T.truthy(res, err)
    eq(res.saveDir, save); eq(res.stamp, savebackup.stamp(1700000000))
    eq(#res.files, 2)
    T.truthy(fs.exists(res.dir .. "/GameData.sav"))
    T.truthy(fs.exists(res.dir .. "/Profile.sav"))
    T.falsy(fs.exists(res.dir .. "/notes.txt"))
    eq(T.read(res.dir .. "/GameData.sav"), "save-data")

    local res2 = assert(savebackup.ensure(fs, { backupRoot = root, env = env, now = 1700000000 }))
    T.truthy(res2.dir ~= res.dir); T.contains(res2.dir, "-2")

    local missing, merr = savebackup.ensure(fs, { backupRoot = root, env = { LOCALAPPDATA = d .. "nope" } })
    eq(missing, nil); T.contains(merr, "not found")
    -- Empty but existing save folder is reported, not silently "backed up".
    local empty = d .. "Empty/Case/Saved/SaveGames"; fs.mkdirs(empty)
    local noFiles, nerr = savebackup.ensure(fs, { backupRoot = root, saveDir = empty, now = 1 })
    eq(noFiles, nil); T.contains(nerr, "no save files")
end)

test("savebackup: preserves pre-existing .pndm_probe and unrelated entries", function()
    local d = T.tmpdir()
    local env = { LOCALAPPDATA = d .. "LocalAppData" }
    local realRoot = savebackup.candidates(env)[1]
    T.write(realRoot .. "/GameData.sav", "save-data")
    T.write(realRoot .. "/.pndm_probe", "keep-real-probe")
    T.write(realRoot .. "/notes.txt", "unrelated-save-note")
    local root = d .. "Loader/savebackup"
    local stamp = savebackup.stamp(1700000000)
    local parked = root .. "/" .. stamp
    T.write(parked .. "/.pndm_probe", "keep-backup-probe")
    T.write(parked .. "/notes.txt", "unrelated-backup-note")
    eq(savebackup.findSaveDir(fs, env), realRoot)
    eq(T.read(realRoot .. "/.pndm_probe"), "keep-real-probe")
    eq(T.read(realRoot .. "/notes.txt"), "unrelated-save-note")
    local res, err = savebackup.ensure(fs, { backupRoot = root, env = env, now = 1700000000 })
    T.truthy(res, err)
    eq(res.dir, parked .. "-2")
    eq(T.read(realRoot .. "/.pndm_probe"), "keep-real-probe")
    eq(T.read(realRoot .. "/notes.txt"), "unrelated-save-note")
    eq(T.read(parked .. "/.pndm_probe"), "keep-backup-probe")
    eq(T.read(parked .. "/notes.txt"), "unrelated-backup-note")
    eq(T.read(res.dir .. "/GameData.sav"), "save-data")
    T.falsy(fs.exists(res.dir .. "/.pndm_probe"))
    T.falsy(fs.exists(res.dir .. "/notes.txt"))
end)

test("state: save backups persist and old achievement keys are ignored", function()
    local d = T.tmpdir()
    T.write(d .. "state.json", '{"blockAchievementsWhenBalanceMods":true}')
    local s = stateMod.load(fs, d .. "state.json")
    eq(s.blockAchievementsWhenBalanceMods, nil); eq(s.hasSaveBackup("A"), false)
    s.markSaveBackup("A", d .. "backup/20240101-000000", 1700000000)
    T.truthy(s.save())
    local s2 = stateMod.load(fs, d .. "state.json")
    T.truthy(s2.hasSaveBackup("A"))
    eq(s2.saveBackup.A.dir, d .. "backup/20240101-000000")
    eq(s2.saveBackup.A.time, 1700000000)
    eq(s2.blockAchievementsWhenBalanceMods, nil)
end)

local function addMod(env, id, manifestData, lua)
    manifestData = manifestData or {}
    manifestData.format = manifestData.format or 1
    manifestData.id = manifestData.id or id
    manifestData.name = manifestData.name or id
    manifestData.version = manifestData.version or "1.0.0"
    T.write(env.root .. id .. "/mod.json", assert(json.encode(manifestData)))
    if lua then T.write(env.root .. id .. "/main.lua", lua) end
end

test("registry: new ModInfo fields, conflict warnings and one save backup", function()
    local d = T.tmpdir()
    local localApp = d .. "LocalAppData"
    local save = localApp .. "/PUKEY_GODDESS_SHOT_TRICK/Saved/SaveGames"
    T.write(save .. "/GameData.sav", "before-mods")
    local loader = d .. "Loader/"
    local env = {
        root = d .. "Mods/", pak = d .. "Paks/~mods/",
        paths = {
            config = loader .. "config/",
            state = loader .. "config/state.json",
            savebackup = loader .. "savebackup/",
        },
        opts = { env = { LOCALAPPDATA = localApp }, now = 1700000000 },
    }
    local function make()
        return Registry.new({ modsRoot = env.root, pakDir = env.pak, saveBackup = env.opts, paths = env.paths })
    end
    addMod(env, "A", {
        touchesSave = true, permissions = { "network" },
        authors = { "Ada" }, homepage = "https://example.com/a",
        update = { github = "owner/a" }, license = "MIT",
    }, "RAN_A = true")
    addMod(env, "B", {}, "RAN_B = true")
    local R = make()
    R.boot()

    local a = R.get("A")
    eq(a.affectsBalance, nil); eq(a.touchesSave, true)
    eq(a.permissions[1], "network"); eq(a.authors[1], "Ada")
    eq(a.homepage, "https://example.com/a"); eq(a.update.github, "owner/a"); eq(a.license, "MIT")
    eq(a.state, "loaded")

    local root = env.paths.savebackup
    local dirs = fs.listDirs(root) or {}
    eq(#dirs, 1)
    local p = root .. "/" .. dirs[1] .. "/GameData.sav"
    T.truthy(fs.exists(p), "save files were copied at " .. p)
    eq(T.read(root .. "/" .. dirs[1] .. "/GameData.sav"), "before-mods")

    local c = R.conflicts()
    T.truthy(c.claim("drink", 3001, "A"))
    T.falsy(c.claim("drink", 3001, "B"))
    eq(#c.list(), 1, "conflict is recorded")
    a = R.get("A")
    local found = false
    for _, w in ipairs(a.warnings) do
        if w:find("data conflict: drink '3001'", 1, true) then found = true; T.contains(w, "B") end
    end
    T.truthy(found, "clash shows up in ModInfo.warnings (" .. table.concat(a.warnings, " | ") .. ")")
    R.setEnabled("B", false)
    a = R.get("A")
    for _, w in ipairs(a.warnings) do
        T.falsy(w:find("data conflict: drink", 1, true), "disabled mod no longer counts")
    end

    eq(R.achievementsBlocked, nil)
    eq(R.blockAchievementsWhenBalanceMods, nil)

    -- A second launch must not copy the same save again.
    local R2 = make()
    R2.boot()
    eq(#(fs.listDirs(root) or {}), 1)
    eq(R2.get("A").touchesSave, true)
end)
