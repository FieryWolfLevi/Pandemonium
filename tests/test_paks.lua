local paks = require("core.paks")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local function makeMod(root, id, names)
    for _, n in ipairs(names) do T.write(root .. id .. "/paks/" .. n, "data-" .. n) end
end

test("expected: complete triples only, incomplete warned", function()
    local root = T.tmpdir()
    makeMod(root, "M", { "Good.pak", "Good.utoc", "Good.ucas", "Bad.pak", "Bad.utoc", "readme.txt" })
    local entries, warns = paks.expected(fs, root .. "M/", "M")
    eq(#entries, 3); eq(#warns, 1)
    T.contains(warns[1], "Bad"); T.contains(warns[1], ".ucas")
    local names = {}
    for _, e in ipairs(entries) do names[e.dst] = true end
    T.truthy(names["PNDM_M_Good_P.pak"]); T.truthy(names["PNDM_M_Good_P.utoc"]); T.truthy(names["PNDM_M_Good_P.ucas"])
end)

test("expected: trailing _P is not doubled", function()
    local root = T.tmpdir()
    makeMod(root, "M", { "X_P.pak", "X_P.utoc", "X_P.ucas" })
    local entries = paks.expected(fs, root .. "M/", "M")
    eq(entries[1].dst:match("^(.*)%.%a+$"), "PNDM_M_X_P")
end)

test("sync removes legacy PGST_ files and nothing else", function()
    local root, dest = T.tmpdir(), T.tmpdir() .. "~mods/"
    makeMod(root, "M", { "A.pak", "A.utoc", "A.ucas" })
    T.write(dest .. "PGST_M_A_P.pak", "old"); T.write(dest .. "PGST_M_A_P.utoc", "old")
    T.write(dest .. "PGSTX_other_P.pak", "foreign-lookalike")
    T.write(dest .. "keep_me_P.pak", "foreign")
    local r = paks.sync(fs, dest, paks.expected(fs, root .. "M/", "M"))
    eq(#r.removed, 2); eq(#r.copied, 3); eq(#r.failed, 0)
    T.falsy(fs.exists(dest .. "PGST_M_A_P.pak")); T.falsy(fs.exists(dest .. "PGST_M_A_P.utoc"))
    T.truthy(fs.exists(dest .. "PNDM_M_A_P.pak"))
    T.truthy(fs.exists(dest .. "keep_me_P.pak"))
    T.truthy(fs.exists(dest .. "PGSTX_other_P.pak"), "only the exact PGST_ prefix is legacy")
end)

test("sync copies, is idempotent, and removes stale PNDM_ files only", function()
    local root, dest = T.tmpdir(), T.tmpdir() .. "~mods/"
    makeMod(root, "M", { "A.pak", "A.utoc", "A.ucas" })
    T.write(dest .. "keep_me_P.pak", "foreign")
    T.write(dest .. "PNDM_Gone_X_P.pak", "stale")
    T.write(dest .. "PNDM_Gone_X_P.utoc", "stale")
    local entries = paks.expected(fs, root .. "M/", "M")
    local r = paks.sync(fs, dest, entries)
    eq(#r.copied, 3); eq(#r.removed, 2); T.truthy(r.changed); eq(#r.failed, 0)
    eq(T.read(dest .. "PNDM_M_A_P.ucas"), "data-A.ucas")
    eq(T.read(dest .. "keep_me_P.pak"), "foreign")
    T.falsy(fs.exists(dest .. "PNDM_Gone_X_P.pak"))
    local r2 = paks.sync(fs, dest, entries)
    eq(#r2.copied, 0); eq(#r2.removed, 0); T.falsy(r2.changed)
    -- disabling (no desired entries) removes ours, still leaves foreign
    local r3 = paks.sync(fs, dest, {})
    eq(#r3.removed, 3); T.truthy(fs.exists(dest .. "keep_me_P.pak"))
end)

test("sync re-copies when size differs; failed copy leaves no partial triple", function()
    local root, dest = T.tmpdir(), T.tmpdir() .. "~mods/"
    makeMod(root, "M", { "A.pak", "A.utoc", "A.ucas" })
    local entries = paks.expected(fs, root .. "M/", "M")
    paks.sync(fs, dest, entries)
    T.write(root .. "M/paks/A.pak", "much longer replacement content")
    entries = paks.expected(fs, root .. "M/", "M")
    local r = paks.sync(fs, dest, entries)
    eq(#r.copied, 1)
    -- failure: source vanishes after planning
    os.remove(root .. "M/paks/A.utoc")
    os.remove(dest .. "PNDM_M_A_P.utoc")
    local r2 = paks.sync(fs, dest, entries)
    T.truthy(#r2.failed > 0)
    T.falsy(fs.exists(dest .. "PNDM_M_A_P.pak"), "partial triple removed")
    T.falsy(fs.exists(dest .. "PNDM_M_A_P.ucas"), "partial triple removed")
end)

test("present reports only size-matching files", function()
    local root, dest = T.tmpdir(), T.tmpdir() .. "~mods/"
    makeMod(root, "M", { "A.pak", "A.utoc", "A.ucas" })
    local entries = paks.expected(fs, root .. "M/", "M")
    paks.sync(fs, dest, entries)
    T.write(dest .. "PNDM_M_A_P.pak", "x")
    local p = paks.present(fs, dest, entries)
    T.falsy(p["PNDM_M_A_P.pak"]); T.truthy(p["PNDM_M_A_P.utoc"])
end)

test("sync re-copies a pak whose content changed at the same size", function()
    local root, dest = T.tmpdir(), T.tmpdir() .. "~mods/"
    makeMod(root, "M", { "A.pak", "A.utoc", "A.ucas" })
    local r = paks.sync(fs, dest, (paks.expected(fs, root .. "M/", "M")))
    eq(#r.copied, 3)
    r = paks.sync(fs, dest, (paks.expected(fs, root .. "M/", "M")))
    eq(#r.copied, 0, "unchanged content is not copied again")
    eq(#r.removed, 0, "sidecars of wanted files are kept")
    T.write(root .. "M/paks/A.pak", "DATA-A.PAK") -- same length as "data-A.pak"
    r = paks.sync(fs, dest, (paks.expected(fs, root .. "M/", "M")))
    eq(#r.copied, 1)
    eq(fs.read(dest .. "PNDM_M_A_P.pak"), "DATA-A.PAK")
end)

test("expected: colliding group names are disambiguated with a warning", function()
    local root = T.tmpdir()
    makeMod(root, "M", { "a b.pak", "a b.utoc", "a b.ucas", "a_b.pak", "a_b.utoc", "a_b.ucas" })
    local entries, warns = paks.expected(fs, root .. "M/", "M")
    eq(#entries, 6); eq(#warns, 1)
    T.contains(warns[1], "same name")
    local groups = {}
    for _, e in ipairs(entries) do groups[e.group] = true end
    local n = 0
    for _ in pairs(groups) do n = n + 1 end
    eq(n, 2, "two distinct groups")
end)
