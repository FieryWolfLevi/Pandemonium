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

-- H27: full-content verification (256 KiB fixtures, middle byte at offset 128 KiB).
local BIG_SIZE = 256 * 1024
local MID_OFFSET = 128 * 1024
local BIG_TAG = { pak = "p", utoc = "t", ucas = "c" }

local function makeBigMod(root, id)
    for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
        T.write(root .. id .. "/paks/A." .. ext, string.rep(BIG_TAG[ext], BIG_SIZE))
    end
end

local function fileMtime(path)
    local p = io.popen("stat -c %Y '" .. path .. "' 2>/dev/null")
    if not p then return nil end
    local s = p:read("*l")
    p:close()
    return s
end

local function editMiddle(path, newByte)
    local data = T.read(path)
    eq(#data, BIG_SIZE)
    local pos = MID_OFFSET + 1
    eq(data:sub(pos, pos), data:sub(1, 1))
    local updated = data:sub(1, MID_OFFSET) .. newByte .. data:sub(pos + 1)
    eq(#updated, BIG_SIZE)
    local before = fileMtime(path)
    local tmp = path .. ".sametime"
    T.write(tmp, updated)
    os.execute("touch -r '" .. path .. "' '" .. tmp .. "' 2>/dev/null")
    T.truthy(os.rename(tmp, path), "replace edited fixture")
    local after = fileMtime(path)
    if before and after then eq(after, before, "fixture mtime preserved") end
end

test("H27 signature: full-content digest detects a same-size middle edit", function()
    local root = T.tmpdir()
    T.write(root .. "empty.bin", "")
    eq(paks.signature(root .. "empty.bin"), "v2:0:14650fb0739d0383")
    T.write(root .. "hello.bin", "hello")
    eq(paks.signature(root .. "hello.bin"), "v2:5:005a0d15131ec7a1")
    T.write(root .. "eight.bin", "abcdefgh")
    eq(paks.signature(root .. "eight.bin"), "v2:8:b67bb717c5405306")
    T.write(root .. "nine.bin", "abcdefghi")
    eq(paks.signature(root .. "nine.bin"), "v2:9:548b8c642c4dc59d")

    local big = string.rep("A", BIG_SIZE)
    T.write(root .. "256k.bin", big)
    local before = paks.signature(root .. "256k.bin")
    eq(before, "v2:262144:038e7872a3958383")
    eq(paks.signature(root .. "256k.bin"), before, "repeated calls are stable")
    editMiddle(root .. "256k.bin", "B")
    eq(paks.signature(root .. "256k.bin"), "v2:262144:88bb84b51e2f8380")
    T.truthy(paks.signature(root .. "256k.bin") ~= before, "middle byte changes the digest")
    -- unreadable sources return nil instead of a partial digest
    local missingSig = paks.signature(root .. "missing.bin")
    eq(missingSig, nil)
    local dirSig, dirErr = paks.signature(T.tmpdir())
    eq(dirSig, nil); T.truthy(dirErr, "read failure reports an error")
end)

test("H27 sync: same-size middle edit in each triple member is staged without renaming", function()
    for _, member in ipairs({ "pak", "utoc", "ucas" }) do
        local root, dest = T.tmpdir(), T.tmpdir() .. "~mods/"
        makeBigMod(root, "M")
        local other = root .. "Other/paks/"
        for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
            T.write(other .. "B." .. ext, string.rep("o" .. ext:sub(1, 1), 4096))
        end
        T.write(dest .. "keep_me_P.pak", "foreign")
        local function desired()
            local entries = paks.expected(fs, root .. "M/", "M")
            local more = paks.expected(fs, root .. "Other/", "Other")
            for _, e in ipairs(more) do entries[#entries + 1] = e end
            return entries
        end
        local r = paks.sync(fs, dest, desired())
        eq(#r.copied, 6); eq(#r.failed, 0); eq(#r.removed, 0)
        for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
            eq(T.read(dest .. "PNDM_M_A_P." .. ext), T.read(root .. "M/paks/A." .. ext))
        end
        -- unchanged second launch: nothing recopied, destination untouched, all current
        local beforeMtime = fileMtime(dest .. "PNDM_M_A_P.pak")
        local entries2 = desired()
        local r2 = paks.sync(fs, dest, entries2)
        eq(#r2.copied, 0, "unchanged files are not recopied")
        eq(#r2.failed, 0); eq(#r2.removed, 0)
        if beforeMtime then eq(fileMtime(dest .. "PNDM_M_A_P.pak"), beforeMtime, "unchanged destination not rewritten") end
        local p2 = paks.present(fs, dest, entries2)
        for _, e in ipairs(entries2) do T.truthy(p2[e.dst], e.dst .. " current") end
        -- change one byte at offset 128 KiB in one member, same length and timestamp
        local src = root .. "M/paks/A." .. member
        local beforeSig = paks.signature(src)
        editMiddle(src, "Z")
        T.truthy(paks.signature(src) ~= beforeSig, member .. " signature changed")
        local entries3 = desired()
        local r3 = paks.sync(fs, dest, entries3)
        eq(#r3.copied, 1, member .. " recopied"); eq(r3.copied[1], "PNDM_M_A_P." .. member)
        eq(#r3.failed, 0); eq(#r3.removed, 0)
        for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
            eq(T.read(dest .. "PNDM_M_A_P." .. ext), T.read(root .. "M/paks/A." .. ext), ext .. " destination bytes")
        end
        eq(T.read(dest .. "PNDM_M_A_P." .. member .. paks.SIG_EXT), paks.signature(src))
        local p3 = paks.present(fs, dest, entries3)
        for _, e in ipairs(entries3) do T.truthy(p3[e.dst], e.dst .. " current after edit") end
        -- unrelated mod and foreign file preserved
        for _, e in ipairs(paks.expected(fs, root .. "Other/", "Other")) do
            eq(T.read(dest .. e.dst), T.read(e.src), "unrelated mod preserved")
        end
        eq(T.read(dest .. "keep_me_P.pak"), "foreign", "foreign pak preserved")
        -- third unchanged launch skips again
        local r4 = paks.sync(fs, dest, desired())
        eq(#r4.copied, 0); eq(#r4.failed, 0); eq(#r4.removed, 0)
    end
end)

test("H27 sync: missing and legacy sidecars are recopied, never treated as current", function()
    local root, dest = T.tmpdir(), T.tmpdir() .. "~mods/"
    makeBigMod(root, "M")
    local function entries() return paks.expected(fs, root .. "M/", "M") end
    local r = paks.sync(fs, dest, entries())
    eq(#r.copied, 3); eq(#r.failed, 0)
    local dst = "PNDM_M_A_P.pak"
    local src = root .. "M/paks/A.pak"
    local sigPath = dest .. dst .. paks.SIG_EXT
    -- missing sidecar
    os.remove(sigPath)
    local p = paks.present(fs, dest, entries())
    T.falsy(p[dst], "missing sidecar is not current")
    T.truthy(p["PNDM_M_A_P.utoc"], "other sidecars still current")
    r = paks.sync(fs, dest, entries())
    eq(#r.copied, 1); eq(r.copied[1], dst); eq(#r.failed, 0)
    eq(T.read(sigPath), paks.signature(src))
    T.truthy(paks.present(fs, dest, entries())[dst])
    -- legacy size:sampled-hash sidecar for the old copied content
    local old = T.read(src)
    local h = 1469598103934665603
    local function feed(s)
        for i = 1, #s do h = (h ~ s:byte(i)) * 1099511628211 end
    end
    feed(old:sub(1, 64 * 1024)); feed(old:sub(-64 * 1024))
    local legacy = string.format("%d:%016x", #old, h)
    T.write(sigPath, legacy)
    p = paks.present(fs, dest, entries())
    T.falsy(p[dst], "legacy sampled sidecar is not current")
    r = paks.sync(fs, dest, entries())
    eq(#r.copied, 1); eq(r.copied[1], dst); eq(#r.failed, 0)
    eq(T.read(sigPath), paks.signature(src), "sidecar upgraded to v2 digest")
    -- empty sidecar is not current either
    T.write(sigPath, "")
    T.falsy(paks.present(fs, dest, entries())[dst])
    r = paks.sync(fs, dest, entries())
    eq(#r.copied, 1); eq(#r.failed, 0)
end)

test("H27 sync: read, copy and sidecar failures never mark current and clean the group", function()
    local root, dest = T.tmpdir(), T.tmpdir() .. "~mods/"
    makeBigMod(root, "M")
    for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
        T.write(root .. "Other/paks/B." .. ext, "other-" .. ext)
    end
    T.write(dest .. "keep_me_P.pak", "foreign")
    local function otherEntries() return paks.expected(fs, root .. "Other/", "Other") end
    local function entries()
        local out = paks.expected(fs, root .. "M/", "M")
        for _, e in ipairs(otherEntries()) do out[#out + 1] = e end
        return out
    end
    local function otherCurrent()
        local p = paks.present(fs, dest, otherEntries())
        for _, e in ipairs(otherEntries()) do
            T.truthy(p[e.dst], e.dst .. " unrelated mod preserved")
            eq(T.read(dest .. e.dst), T.read(e.src), "unrelated mod bytes preserved")
        end
        eq(T.read(dest .. "keep_me_P.pak"), "foreign", "foreign pak preserved")
    end
    local function current(p)
        for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
            T.falsy(p["PNDM_M_A_P." .. ext], ext .. " must not be current")
        end
    end
    local function noGroup()
        for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
            T.falsy(fs.exists(dest .. "PNDM_M_A_P." .. ext), ext .. " failed copy removed")
            T.falsy(fs.read(dest .. "PNDM_M_A_P." .. ext .. paks.SIG_EXT), ext .. " sidecar not current")
        end
    end
    local r = paks.sync(fs, dest, entries())
    eq(#r.copied, 6); eq(#r.failed, 0); eq(#r.removed, 0)
    otherCurrent()

    -- source read failure: plan after edit, then remove the changed member before sync
    editMiddle(root .. "M/paks/A.pak", "Z")
    local planned = entries()
    os.remove(root .. "M/paks/A.pak")
    local r2 = paks.sync(fs, dest, planned)
    T.truthy(#r2.failed > 0, "missing source reported")
    eq(#r2.copied, 0, "failed group is not reported copied")
    current(paks.present(fs, dest, planned))
    noGroup()
    otherCurrent()

    -- restore and stage the triple again
    T.write(root .. "M/paks/A.pak", string.rep("p", BIG_SIZE))
    local r3 = paks.sync(fs, dest, entries())
    eq(#r3.copied, 3); eq(#r3.failed, 0)
    local p3 = paks.present(fs, dest, entries())
    for _, e in ipairs(entries()) do T.truthy(p3[e.dst]) end
    otherCurrent()

    -- sidecar write failure: block sidecar path and its .old fallback with non-empty dirs
    local sigPath = dest .. "PNDM_M_A_P.pak" .. paks.SIG_EXT
    os.remove(sigPath)
    T.write(sigPath .. "/block", "x")
    T.write(sigPath .. ".old/block", "x")
    editMiddle(root .. "M/paks/A.pak", "Y")
    local planned5 = entries()
    local r5 = paks.sync(fs, dest, planned5)
    T.truthy(#r5.failed > 0, "sidecar write failure reported")
    eq(#r5.copied, 0, "failed sidecar group is not marked copied")
    current(paks.present(fs, dest, planned5))
    noGroup()
    otherCurrent()

    -- interrupted copy leftovers: stale .tmp/.old are cleaned, partial destination recopied
    os.execute("rm -rf '" .. sigPath .. "' '" .. sigPath .. ".old'")
    T.write(root .. "M/paks/A.pak", string.rep("p", BIG_SIZE))
    local r6 = paks.sync(fs, dest, entries())
    eq(#r6.copied, 3); eq(#r6.failed, 0)
    T.write(dest .. "PNDM_M_A_P.pak.tmp", "partial")
    T.write(dest .. "PNDM_M_A_P.pak" .. paks.SIG_EXT .. ".tmp", "partial")
    T.write(dest .. "PNDM_M_A_P.pak.old", "old")
    T.write(dest .. "PNDM_M_A_P.pak", string.rep("p", 100)) -- truncated destination
    editMiddle(root .. "M/paks/A.pak", "Q")
    local r7 = paks.sync(fs, dest, entries())
    T.truthy(#r7.failed == 0)
    T.truthy(#r7.copied >= 1)
    T.falsy(fs.exists(dest .. "PNDM_M_A_P.pak.tmp"), "stale tmp cleaned")
    T.falsy(fs.exists(dest .. "PNDM_M_A_P.pak" .. paks.SIG_EXT .. ".tmp"), "stale sidecar tmp cleaned")
    T.falsy(fs.exists(dest .. "PNDM_M_A_P.pak.old"), "stale old cleaned")
    eq(T.read(dest .. "PNDM_M_A_P.pak"), T.read(root .. "M/paks/A.pak"), "partial destination replaced")
    local p7 = paks.present(fs, dest, entries())
    for _, e in ipairs(entries()) do T.truthy(p7[e.dst]) end
    local r8 = paks.sync(fs, dest, entries())
    eq(#r8.copied, 0); eq(#r8.failed, 0); eq(#r8.removed, 0)
    otherCurrent()
    -- disabling desired entries removes our staged triples, never the foreign pak
    local r9 = paks.sync(fs, dest, {})
    eq(#r9.removed, 6); eq(#r9.failed, 0)
    eq(T.read(dest .. "keep_me_P.pak"), "foreign")
end)
