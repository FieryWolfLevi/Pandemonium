-- H46 external installed-mods read-only model regressions (original inert fixtures).
local external = require("core.external_mods")
local test, eq = T.test, T.eq
local truthy, falsy, contains = T.truthy, T.falsy, T.contains
local RT = "UE" .. "4SS"
local RT_DLL = RT .. ".dll"
local RT_SETTINGS = RT .. "-settings.ini"

local function vfs(files)
    -- Dynamic map path -> string content (directories are inferred live so tests
    -- can add/remove fixture files between refreshes).
    local api = { files = files, writes = 0, reads = 0 }
    function api.list(path)
        path = tostring(path):gsub("/+$", "")
        if path == "" then path = "/" end
        local ds, fs, seenD, seenF = {}, {}, {}, {}
        local prefix = path == "/" and "/" or (path .. "/")
        for filePath in pairs(files) do
            if filePath:sub(1, #prefix) == prefix then
                local rest = filePath:sub(#prefix + 1)
                local seg, after = rest:match("^([^/]+)(.*)$")
                if seg and seg ~= "" then
                    if after == "" then
                        if not seenF[seg] then seenF[seg] = true; fs[#fs + 1] = seg end
                    elseif after:sub(1, 1) == "/" then
                        if not seenD[seg] then seenD[seg] = true; ds[#ds + 1] = seg end
                    end
                end
            end
        end
        if #ds == 0 and #fs == 0 then
            -- existing empty directory: if explicitly present as a key ending '/'
            if files[path .. "/"] ~= nil or files[path] == "" then
                return {}, {}
            end
            return nil, nil, "missing"
        end
        table.sort(ds); table.sort(fs)
        return ds, fs
    end
    function api.read(path)
        api.reads = api.reads + 1
        return files[path]
    end
    return api
end

local function makeModel(f, opts)
    local api = vfs(f)
    local o = {
        game_root = "/game", project = "/game/PUKEY_GODDESS_SHOT_TRICK",
        win64 = "/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64",
        paks = "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks",
        mods_dir = "/game/Mods", loader_dir = "",
        list_dir = api.list, read_file = api.read,
        read_config_roots = false,
    }
    for k, v in pairs(opts or {}) do o[k] = v end
    local model = external.new(o)
    return model, api
end

local VALID = '{"format":1,"id":"%s","name":"%s","version":"1.0.0","api":"^1.4"}'
local function manifestJson(id, extra)
    local body = string.format(VALID, id, id)
    if extra then
        body = body:sub(1, -2) .. "," .. extra .. "}"
    end
    return body
end

local function triple(prefix, ext, data)
    return prefix .. "." .. ext, data or "inert"
end

local function addTriple(f, dir, stem)
    for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
        local p, d = triple(dir .. "/" .. stem, ext)
        f[p] = d
    end
end

local function findRow(model, needle)
    for _, r in ipairs(model:rows()) do
        if tostring(r.name):find(needle, 1, true) or tostring(r.location):find(needle, 1, true)
            or tostring(r.source):find(needle, 1, true) then
            return r
        end
    end
    return nil
end

test("external mods: V1 same-name native and external rows have distinct stable keys", function()
    local f = {}
    f["/game/Mods/SameName/mod.json"] = manifestJson("SameName")
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/SameName/Scripts/main.lua"] = "-- inert\n"
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/SameName/enabled.txt"] = ""
    local model = makeModel(f)
    model:refresh()
    eq(model.managed.native_mods, 1)
    eq(#model:rows(), 1)
    local ext = findRow(model, "SameName")
    truthy(ext)
    truthy(ext.key:sub(1, 9) == "external:")
    falsy(ext.key == "SameName")
    eq(ext.name, "SameName")
    eq(ext.configuration, "enabled")
    eq(ext.runtime, "missing")
    eq(ext.priority, "unknown"); eq(ext.winner, "unknown")
    local toggle
    for _, a in ipairs(ext.allowed_actions) do if a.id == "toggle" then toggle = a end end
    truthy(toggle); falsy(toggle.available)
    -- Combined view keeps native loaded state from Registry and external unconfirmed/missing.
    local combined = external.combinedRows({
        { id = "SameName", name = "SameName", state = "loaded", enabled = true },
    }, model:rows(), "all", "")
    eq(#combined, 2)
    local nativeRow = combined[1]
    local extRow = combined[2]
    eq(nativeRow.row_kind, "native"); eq(nativeRow.runtime, "loaded")
    eq(extRow.row_kind, "external"); eq(extRow.runtime, "missing")
    truthy(nativeRow.key ~= extRow.key)
end)

test("external mods: V2 roots, scope limits, dedupe and explicit root read-only", function()
    local f = {}
    addTriple(f, "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks", "PUKEY_GODDESS_SHOT_TRICK-Windows")
    addTriple(f, "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods", "UserPack_P")
    f["/game/Mods/Extra/mod.json"] = manifestJson("Extra")
    local extraApi = vfs({ ["/outside/Local/Local_P.pak"] = "x", ["/outside/Local/Local_P.utoc"] = "x", ["/outside/Local/Local_P.ucas"] = "x" })
    local model, api = makeModel(f, { explicit_roots = { "/outside/Local" } })
    -- virtual explicit root must exist via list_dir; extend list_dir for /outside/Local
    local baseList, baseRead = api.list, api.read
    model.opts.list_dir = function(path)
        if path == "/outside/Local" then return extraApi.list(path) end
        return baseList(path)
    end
    model.opts.read_file = function(path, n)
        local v = extraApi.read(path); if v ~= nil then return v end
        return baseRead(path, n)
    end
    model:refresh()
    truthy(model.counts.rows >= 2)
    truthy(findRow(model, "UserPack_P"))
    truthy(findRow(model, "Local_P"))
    for _, r in ipairs(model:rows()) do
        falsy(r.kind == "stock_content", "default direct Paks stock must be excluded")
    end
    local explicit = nil
    for _, r in ipairs(model:rows()) do if r.root_kind == "explicit" then explicit = r end end
    truthy(explicit)
    eq(explicit.priority, "unknown")
    local toggle
    for _, a in ipairs(explicit.allowed_actions) do if a.id == "toggle" then toggle = a end end
    truthy(toggle); falsy(toggle.available)
    -- Script-runtime settings are a scope notice; never followed recursively.
    local f2 = {
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/" .. RT_SETTINGS] = "ModsFolder=../../Elsewhere\n",
        ["/game/Elsewhere/Hidden/Scripts/main.lua"] = "-- should not be followed\n",
        ["/game/Elsewhere/Hidden/enabled.txt"] = "",
    }
    local m2 = makeModel(f2)
    m2:refresh()
    local noticed = false
    for _, n in ipairs(m2.notices) do if n:find("scope unresolved", 1, true) then noticed = true end end
    truthy(noticed, "script-runtime settings scope notice missing")
    local hidden = false
    for _, r in ipairs(m2:rows()) do if tostring(r.location):find("Elsewhere", 1, true) then hidden = true end end
    falsy(hidden, "settings-referenced path must not be followed recursively")
    -- Canonical explicit alias is deduplicated with provenance.
    local m3 = makeModel(f, { explicit_roots = { "/game/Mods" } })
    m3:refresh()
    local modsRoots = 0
    for _, r in ipairs(m3:roots()) do if r.location == "/game/Mods" then modsRoots = modsRoots + 1 end end
    eq(modsRoots, 1)
    local aliasNotice = false
    for _, n in ipairs(m3.notices) do if n:find("aliases", 1, true) then aliasNotice = true end end
    truthy(aliasNotice)
end)

test("external mods: V3 cooked names, numeric suffix, #2 sibling and partial set", function()
    local f = {}
    addTriple(f, "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/Dir", "zPack_999_P")
    addTriple(f, "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/Dir", "aPack_999_P")
    addTriple(f, "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/Sets#2", "C_P")
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/Part_P.pak"] = "inert"
    local model = makeModel(f)
    model:refresh()
    local z = findRow(model, "zPack_999_P")
    truthy(z)
    eq(z.name, "zPack_999_P")
    truthy(z.location:find("~mods/Dir/zPack_999_P.pak", 1, true))
    truthy(not z.name:find("PNDM_", 1, true))
    eq(z.priority, "unknown"); eq(z.winner, "unknown")
    eq(z.runtime, "unconfirmed")
    local part = findRow(model, "Part_P")
    truthy(part); eq(part.runtime, "missing"); eq(part.decision, "unsupported")
    local c = findRow(model, "C_P")
    truthy(c); truthy(c.location:find("Sets#2/C_P.pak", 1, true))
end)

test("external mods: V4 duplicate names are not conflicts; same exact target is proven conflict", function()
    local f = {}
    addTriple(f, "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/A", "Pack")
    addTriple(f, "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/B", "Pack")
    local model = makeModel(f)
    model:refresh()
    local packs = {}
    for _, r in ipairs(model:rows()) do if r.name == "Pack" then packs[#packs + 1] = r end end
    eq(#packs, 2)
    for _, r in ipairs(packs) do
        eq(#r.conflicts, 0, "same display name alone is not a conflict")
        truthy(r.decision ~= "collision")
        falsy(r.key:find(":1$"))
    end
    -- Same exact target: an explicit root whose layout names ~mods/Pack and the
    -- installed ~mods/Pack row share the exact replacement target.
    local f2 = {}
    addTriple(f2, "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods", "Pack")
    for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
        f2["/outside/Installer/Other/Content/Paks/~mods/Pack." .. ext] = "inert"
    end
    local extra = vfs({
        ["Other/Content/Paks/~mods/Pack.pak"] = "inert",
        ["Other/Content/Paks/~mods/Pack.utoc"] = "inert",
        ["Other/Content/Paks/~mods/Pack.ucas"] = "inert",
    })
    local m2, api2 = makeModel(f2, { explicit_roots = { "/outside/Installer" } })
    local l, r = api2.list, api2.read
    m2.opts.list_dir = function(path)
        if path:sub(1, #"/outside/Installer") == "/outside/Installer" then
            local rel = path == "/outside/Installer" and "" or path:sub(#"/outside/Installer" + 2)
            local d, files = extra.list("/Dummy")
            -- simple virtual mapping for the explicit root
            if path == "/outside/Installer" then return { "Other" }, {} end
            if path == "/outside/Installer/Other" then return { "Content" }, {} end
            if path == "/outside/Installer/Other/Content" then return { "Paks" }, {} end
            if path == "/outside/Installer/Other/Content/Paks" then return { "~mods" }, {} end
            if path == "/outside/Installer/Other/Content/Paks/~mods" then
                return {}, { "Pack.pak", "Pack.utoc", "Pack.ucas" }
            end
        end
        return l(path)
    end
    m2.opts.read_file = function(path, n)
        if path:find("/outside/Installer", 1, true) then return "inert" end
        return r(path, n)
    end
    m2:refresh()
    local conflicted = {}
    for _, row in ipairs(m2:rows()) do if #row.conflicts > 0 then conflicted[#conflicted + 1] = row end end
    truthy(#conflicted >= 2, "same exact target should mark both rows")
    for _, row in ipairs(conflicted) do
        eq(row.decision, "collision")
        contains(row.next_action, "unverified")
        for _, c in ipairs(row.conflicts) do
            contains(c.detail, "unverified")
            truthy(#c.peers >= 2)
        end
    end
end)

test("external mods: V6 markers and conservative states; never loaded from disk", function()
    local f = {
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Bare/Scripts/main.lua"] = "-- inert\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Enabled/Scripts/main.lua"] = "-- inert\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Enabled/enabled.txt"] = "",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Disabled/Scripts/main.lua"] = "-- inert\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Conflict/Scripts/main.lua"] = "-- inert\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Conflict/enabled.txt"] = "",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/mods.txt"] = "Disabled : 0\nConflict : 0\n",
    }
    local model = makeModel(f)
    model:refresh()
    eq(findRow(model, "Bare").configuration, "unknown")
    eq(findRow(model, "Enabled").configuration, "enabled")
    eq(findRow(model, "Disabled").configuration, "disabled")
    eq(findRow(model, "Conflict").configuration, "conflicting")
    contains(findRow(model, "Conflict").configuration_detail, "unconfirmed")
    for _, r in ipairs(model:rows()) do
        eq(r.runtime, "missing", "no script runtime on disk -> missing, never loaded")
        truthy(r.runtime ~= "loaded")
    end
    -- Version-specific override: unconfirmed, never guessed.
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/mods-1.2.txt"] = "Enabled : 0\n"
    model:refresh()
    eq(findRow(model, "Enabled").configuration, "override_unconfirmed")
    -- Runtime tree present: unconfirmed, still never loaded.
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/" .. RT_DLL] = "MZ"
    model:refresh()
    for _, r in ipairs(model:rows()) do
        eq(r.runtime, "unconfirmed")
        truthy(r.runtime ~= "loaded")
    end
    -- Managed native peer can report loaded only from Registry state.
    local combined = external.combinedRows(
        { { id = "Peer", name = "Peer", state = "loaded", enabled = true } },
        model:rows(), "all", "")
    eq(combined[1].runtime, "loaded")
    for i = 2, #combined do truthy(combined[i].runtime ~= "loaded") end
end)

test("external mods: V7 runtime bundle components, proxy conflicts and qualified managed plugin", function()
    local f = {
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/" .. RT_DLL] = "MZ",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll"] = "MZ",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/AsiLoader.ini"] = "[loader]\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/example.asi"] = "MZ",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/dwmapi.dll"] = "MZ",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Bundle/Scripts/main.lua"] = "-- inert\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Bundle/enabled.txt"] = "",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Bundle/dlls/main.dll"] = "MZ",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Bundle/dwmapi.dll"] = "MZ",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Bundle/" .. RT_DLL] = "MZ",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Bundle/Bundle-settings.ini"] = "[x]\n",
        ["/game/Mods/Managed/mod.json"] = manifestJson("Managed"),
        ["/game/Mods/Managed/Binaries/Win64/version.dll"] = "MZ",
    }
    local model = makeModel(f)
    model:refresh()
    local script = findRow(model, "Bundle/Scripts/main.lua")
    truthy(script); eq(script.kind, "script_runtime_root"); eq(script.configuration, "enabled")
    eq(script.runtime, "unconfirmed")
    local nativeDep = findRow(model, "Bundle/dlls/main.dll")
    truthy(nativeDep); eq(nativeDep.kind, "native_plugin_candidate")
    local bundled = findRow(model, "Bundle")
    truthy(bundled)
    local kinds = {}
    for _, r in ipairs(model:rows()) do kinds[r.kind] = (kinds[r.kind] or 0) + 1 end
    truthy(kinds.asi_host and kinds.asi_plugin, "ASI host and plugin must be distinct")
    truthy(kinds.config and kinds.config >= 1, "config component distinct")
    local managed = nil
    for _, r in ipairs(model:rows()) do if r.kind == "qualified_managed_plugin" then managed = r end end
    truthy(managed, "managed plugin row missing")
    truthy(managed.qualified_managed_plugin)
    contains(managed.startup_owner, "PandemoniumLoader")
    truthy(model.counts.proxy_conflicts >= 2, "Win64 version.dll and bundled managed version.dll are unverified proxy conflicts")
    for _, r in ipairs(model:rows()) do
        if r.kind == "asi_plugin" then
            contains(r.startup_owner, "ASI host")
            local act
            for _, a in ipairs(r.allowed_actions) do if a.id == "toggle" then act = a end end
            falsy(act.available)
        end
    end
end)

test("external mods: V8 exclusions, staged sidecar, local wrapper and user-named backup", function()
    local f = {}
    local root = "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods"
    addTriple(f, root, "PNDM_A_P")
    for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
        f[root .. "/PNDM_A_P." .. ext .. ".pndmsig"] = "v2:1:0"
    end
    addTriple(f, root, "PNDM_Unproven_P")
    f["/game/Mods/backup/mod.json"] = manifestJson("backup")
    f["/game/Mods/Staged/paks/Local_P.pak"] = "local"
    f["/game/Mods/Staged/paks/Local_P.utoc"] = "local"
    f["/game/Mods/Staged/paks/Local_P.ucas"] = "local"
    f["/game/Mods/examples/Sample/Scripts/main.lua"] = "-- inert\n"
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/legacy-backup-1/old.txt"] = "old"
    local model = makeModel(f, { explicit_roots = { "/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader" } })
    model:refresh()
    eq(model.managed.managed_staged_excluded, 1)
    falsy(findRow(model, "PNDM_A_P"), "managed staged group with matching sidecar must be excluded")
    local unproven = findRow(model, "PNDM_Unproven_P")
    truthy(unproven)
    local noted = false
    for _, u in ipairs(unproven.uncertainty) do if u:find("without a matching", 1, true) then noted = true end end
    truthy(noted)
    -- User mod named backup is a managed native peer (not a loader backup).
    eq(model.managed.native_mods, 1)
    eq(model.managed.loader_backups_excluded, 1)
    local localWrapper = findRow(model, "Local_P")
    truthy(localWrapper)
    eq(localWrapper.decision, "possible_local_pak_wrapper")
    eq(#localWrapper.targets, 0, "no invented installed target for local wrapper")
    falsy(findRow(model, "Sample"), "template/example segment excluded")
end)

test("external mods: V9 proven duplicate bundle collapses; distinct same-name bundle stays", function()
    local f = {
        ["/game/Mods/Dup/Scripts/main.lua"] = "print('same')\n",
        ["/game/Mods/Dup/enabled.txt"] = "",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Dup/Scripts/main.lua"] = "print('same')\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Dup/enabled.txt"] = "",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Other/Dup/Scripts/main.lua"] = "print('other')\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Other/Dup/enabled.txt"] = "",
    }
    local model = makeModel(f)
    model:refresh()
    truthy(model.managed.duplicate_bundles_excluded >= 1)
    local dupNotice = false
    for _, n in ipairs(model.notices) do if n:find("proven duplicate bundle", 1, true) then dupNotice = true end end
    truthy(dupNotice)
    truthy(findRow(model, "Other/Dup"), "distinct same-name bundle must stay visible")
    -- Only one of the identical Dup bundles remains.
    local dupRows = 0
    for _, r in ipairs(model:rows()) do
        if r.location:find("/Mods/Dup/", 1, true) then
            dupRows = dupRows + 1
        end
    end
    eq(dupRows, 1)
end)

test("external mods: V10 stable keys, selection preserved and cleared (no ordinal fallback)", function()
    local f = {}
    local root = "/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods"
    addTriple(f, root .. "/Sets", "A_P")
    addTriple(f, root .. "/Sets", "B_P")
    addTriple(f, root .. "/Sets#2", "C_P")
    local scriptRoot = "/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Script"
    f[scriptRoot .. "/Scripts/main.lua"] = "-- inert\n"
    local model = makeModel(f)
    model:refresh()
    local function keyOf(needle)
        local r = findRow(model, needle); truthy(r, needle); return r.key
    end
    local keyA, keyB, keyC = keyOf("A_P"), keyOf("B_P"), keyOf("C_P")
    truthy(model:select(keyC))
    -- Add an earlier-sorting set; keys for existing rows never change and C stays selected.
    addTriple(f, root .. "/Sets", "0_P")
    model:refresh()
    eq(keyOf("A_P"), keyA); eq(keyOf("B_P"), keyB); eq(keyOf("C_P"), keyC)
    eq(model.selected, keyC)
    truthy(model:get(keyC))
    -- Marker change updates details without moving selection.
    f[scriptRoot .. "/enabled.txt"] = ""
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/mods.txt"] = "Script : 0\n"
    model:refresh()
    eq(model.selected, keyC)
    local scriptRow = findRow(model, "Script/Scripts/main.lua")
    truthy(scriptRow)
    eq(scriptRow.configuration, "conflicting")
    -- Remove the selected C row: selection clears, never falls back to row 1.
    for _, ext in ipairs({ "pak", "utoc", "ucas" }) do f[root .. "/Sets#2/C_P." .. ext] = nil end
    model:refresh()
    eq(model.selected, nil)
    truthy(model.stats.selection_cleared)
    local first = model:rows()[1]
    truthy(first and first.key ~= keyC)
    -- Re-add C: identity stable and selectable again.
    addTriple(f, root .. "/Sets#2", "C_P")
    model:refresh()
    eq(keyOf("C_P"), keyC)
    truthy(model:select(keyC)); eq(model.selected, keyC)
end)

test("external mods: V13 invalid manifests stay invalid_manifest/manual; valid controls manage native", function()
    local f = {
        ["/game/Mods/DupDeps/mod.json"] = manifestJson("DupDeps", '"dependencies":["A","A"]'),
        ["/game/Mods/SelfAfter/mod.json"] = manifestJson("SelfAfter", '"loadAfter":["SelfAfter"]'),
        ["/game/Mods/ApiConflict/mod.json"] = manifestJson("ApiConflict", '"apiVersion":"^1.5"'),
        ["/game/Mods/Valid/mod.json"] = '{"format":1,"id":"Valid","name":"Valid","version":"1.0.0","apiVersion":"^1.4","dependencies":["Dep_A"],"loadAfter":["Opt_A"]}',
    }
    for _, id in ipairs({ "DupDeps", "SelfAfter", "ApiConflict", "Valid" }) do
        f["/game/Mods/" .. id .. "/main.lua"] = "-- inert\n"
    end
    local model = makeModel(f)
    model:refresh()
    for _, id in ipairs({ "DupDeps", "SelfAfter", "ApiConflict" }) do
        local r = findRow(model, id)
        truthy(r, id)
        eq(r.kind, "invalid_manifest", id)
        eq(r.decision, "manual", id)
        contains(r.next_action, "invalid_manifest")
        falsy(r.runtime == "loaded")
    end
    eq(model.managed.native_mods, 1, "only the valid control may be managed native")
    eq(#model:rows(), 3)
    for _, r in ipairs(model:rows()) do eq(r.kind, "invalid_manifest") end
    -- Valid control parses with shared core.manifest and is managed native.
    local m2 = makeModel({ ["/game/Mods/Valid/mod.json"] = '{"format":1,"id":"Valid","name":"Valid","version":"1.0.0","apiVersion":"^1.4"}' })
    m2:refresh()
    eq(m2.managed.native_mods, 1)
    eq(#m2:rows(), 0)
end)

test("external mods: V14 combined search/filter fields and read-only details", function()
    local f = {}
    f["/game/Mods/Same/mod.json"] = manifestJson("Same")
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Same/Scripts/main.lua"] = "-- inert\n"
    f["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Same/enabled.txt"] = ""
    local model = makeModel(f)
    model:refresh()
    local natives = { { id = "Same", name = "Same", state = "loaded", enabled = true } }
    local all = external.combinedRows(natives, model:rows(), "all", "")
    eq(#all, 2)
    local externals = external.combinedRows(natives, model:rows(), "external", "")
    eq(#externals, 1); eq(externals[1].row_kind, "external")
    local onlyNative = external.combinedRows(natives, model:rows(), "native", "")
    eq(#onlyNative, 1); eq(onlyNative[1].row_kind, "native")
    -- Search matches documented name/source/owner/state/kind fields only.
    local byState = external.combinedRows(natives, model:rows(), "all", "missing")
    eq(#byState, 1); eq(byState[1].row_kind, "external")
    local byKind = external.combinedRows(natives, model:rows(), "all", "script_runtime_root")
    eq(#byKind, 1); eq(byKind[1].row_kind, "external")
    local byOwner = external.combinedRows(natives, model:rows(), "all", "external")
    truthy(#byOwner >= 1)
    local noMatch = external.combinedRows(natives, model:rows(), "all", "not-in-details-text-xyz")
    eq(#noMatch, 0)
    local row = model:rows()[1]
    falsy(row.next_action:find("enabled.txt marker", 1, true),
        "search fields must not accidentally include arbitrary details text")
end)

test("external mods: V11 deterministic read-only refresh and V12 proxy preview fields", function()
    local f = {
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll"] = "MZ",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/AsiLoader.ini"] = "[loader]\n",
        ["/game/Mods/Canary/Scripts/main.lua"] = "print('canary would write')\n",
        ["/game/Mods/Canary/enabled.txt"] = "",
    }
    local model, api = makeModel(f)
    local before = {}
    for k, v in pairs(f) do before[k] = v end
    local s1 = model:refresh()
    local firstKeys = {}
    for i, r in ipairs(model:rows()) do firstKeys[i] = r.key end
    local s2 = model:refresh()
    eq(#model:rows(), #firstKeys)
    for i, r in ipairs(model:rows()) do eq(r.key, firstKeys[i]) end
    truthy(s1 and s2)
    eq(s1.schema, external.SCHEMA); eq(s1.kind, external.KIND)
    for k, v in pairs(before) do eq(f[k], v, "refresh must not write or alter fixture bytes") end
    for k in pairs(api.files) do truthy(before[k] ~= nil) end
    truthy(model.counts.proxy_conflicts >= 1)
    for _, r in ipairs(model:rows()) do
        eq(r.priority, "unknown"); eq(r.winner, "unknown")
        falsy(r.runtime == "loaded")
        truthy(r.unavailable_reason:find("unavailable in H46", 1, true))
    end
    -- Boundedness: many rows truncate explicitly with reasons.
    local big = {}
    for i = 1, 600 do
        big[string.format("/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/D%d/P_P.%s", i, "pak")] = "x"
        big[string.format("/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/D%d/P_P.utoc", i)] = "x"
        big[string.format("/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/D%d/P_P.ucas", i)] = "x"
    end
    local mBig = makeModel(big)
    mBig:refresh()
    truthy(mBig.truncated)
    truthy(#mBig.truncation_reasons > 0)
    truthy(#mBig:rows() <= 512)
end)

test("external mods: defect1 duplicate proof requires complete equality (300 KiB prefix/tail)", function()
    local prefix = string.rep("A", 300 * 1024)
    local f = {
        ["/game/Mods/Dup/Scripts/main.lua"] = prefix .. "-- tail one\n",
        ["/game/Mods/Dup/enabled.txt"] = "",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Dup/Scripts/main.lua"] = prefix .. "-- tail two (different)\n",
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Dup/enabled.txt"] = "",
    }
    local model = makeModel(f)
    model:refresh()
    eq(model.managed.duplicate_bundles_excluded, 0, "different 300 KiB tails must not be proven duplicates")
    eq(model.truncated, false, "300 KiB files fit the complete duplicate-proof read cap")
    local dupRows = 0
    for _, r in ipairs(model:rows()) do
        if r.location:find("/Mods/Dup/", 1, true) then dupRows = dupRows + 1 end
    end
    eq(dupRows, 2, "both distinct Dup bundles stay visible")
    -- Over the per-file duplicate cap: refuse exclusion and mark truncation.
    local big = string.rep("B", 1024 * 1024 + 64)
    local f2 = {
        ["/game/Mods/Big/Scripts/main.lua"] = big,
        ["/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Big/Scripts/main.lua"] = big,
    }
    local m2 = makeModel(f2)
    m2:refresh()
    eq(m2.managed.duplicate_bundles_excluded, 0)
    truthy(m2.truncated)
    local noted = false
    for _, r in ipairs(m2.truncation_reasons) do if r:find("duplicate%-bundle proof incomplete") then noted = true end end
    truthy(noted, "incomplete duplicate proof must mark truncation")
    eq(#m2:rows(), 2)
end)

test("external mods: defect2 Windows drive/UNC explicit roots normalize before resolution", function()
    local f = {
        ["C:/ExtMods/Pack_P.pak"] = "x",
        ["C:/ExtMods/Pack_P.utoc"] = "x",
        ["C:/ExtMods/Pack_P.ucas"] = "x",
        ["//server/share/Mods/Other_P.pak"] = "x",
        ["//server/share/Mods/Other_P.utoc"] = "x",
        ["//server/share/Mods/Other_P.ucas"] = "x",
    }
    local model = makeModel(f, { explicit_roots = { "C:\\ExtMods\\", "\\\\server\\share\\Mods\\" } })
    model:refresh()
    truthy(findRow(model, "Pack_P"), "drive path must resolve, not join game root")
    truthy(findRow(model, "Other_P"), "UNC path must resolve")
    local badNotice = false
    for _, n in ipairs(model.notices) do if n:find("missing or not a directory", 1, true) then badNotice = true end end
    falsy(badNotice)
    local explicitRoots = 0
    for _, r in ipairs(model:roots()) do if r.kind == "explicit" then explicitRoots = explicitRoots + 1 end end
    eq(explicitRoots, 2)
    -- Lexical '..' alias dedupes against the default Mods root with provenance.
    local m2 = makeModel({ ["/game/Mods/Test/mod.json"] = manifestJson("Test") }, { explicit_roots = { "/game/Mods/../Mods" } })
    m2:refresh()
    local modsRoots = 0
    for _, r in ipairs(m2:roots()) do if r.location == "/game/Mods" then modsRoots = modsRoots + 1 end end
    eq(modsRoots, 1)
    local alias = false
    for _, n in ipairs(m2.notices) do if n:find("aliases", 1, true) then alias = true end end
    truthy(alias)
end)

test("external mods: defect3 mixed explicit root scans top-level paks and children/non-pak content", function()
    local f = {
        ["/outside/Mixed/Pack_P.pak"] = "x",
        ["/outside/Mixed/Pack_P.utoc"] = "x",
        ["/outside/Mixed/Pack_P.ucas"] = "x",
        ["/outside/Mixed/ChildMod/Scripts/main.lua"] = "-- inert\n",
        ["/outside/Mixed/ChildMod/enabled.txt"] = "",
        ["/outside/Mixed/extra.asi"] = "MZ",
        ["/outside/Mixed/readme.ini"] = "[data]\n",
    }
    local model = makeModel(f, { explicit_roots = { "/outside/Mixed" } })
    model:refresh()
    truthy(findRow(model, "Pack_P"), "top-level pak group must be emitted")
    local child = findRow(model, "ChildMod")
    truthy(child, "child folder/mod must not be skipped when top-level paks exist")
    eq(child.kind, "script_runtime_root")
    truthy(findRow(model, "extra.asi"), "top-level ASI content must be emitted")
    truthy(findRow(model, "readme.ini"), "top-level config content must be emitted")
    local packCount = 0
    for _, r in ipairs(model:rows()) do
        if r.name == "Pack_P" then packCount = packCount + 1 end
    end
    eq(packCount, 1, "top-level group must not be duplicated by child scanning")
end)
