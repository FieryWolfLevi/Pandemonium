local fs = require("core.fs")
local test, eq = T.test, T.eq

local function lines(list) return table.concat(list, ",") end

test("fsindex: listDirs/listFiles answer from the native index", function()
    local root = T.tmpdir()
    local mods = root .. "Mods/"
    local pak = root .. "Project/Content/Paks/~mods/"

    T.write(mods .. "A/mod.json", "{}")
    T.write(mods .. "A/paks/X.pak", "pak")
    T.write(mods .. "B/readme.txt", "hi")
    T.write(pak .. "PNDM_A_X_P.pak", "abc")

    T.write(root .. "cache/fsindex.txt", table.concat({
        "D\tMods",
        "D\tMods/A",
        "D\tMods/A/paks",
        "F\tMods/A/mod.json\t2",
        "F\tMods/A/paks/X.pak\t3",
        "D\tMods/B",
        "F\tMods/B/readme.txt\t2",
        "D\tProject/Content/Paks/~mods",
        "F\tProject/Content/Paks/~mods/PNDM_A_X_P.pak\t3",
    }, "\n") .. "\n")

    fs.useIndex(root .. "cache/fsindex.txt", root)
    eq(lines(fs.listDirs(mods)), "A,B")
    eq(lines(fs.listDirs(mods .. "A")), "paks")
    eq(lines(fs.listFiles(mods .. "A/paks")), "X.pak")
    eq(lines(fs.listFiles(pak)), "PNDM_A_X_P.pak")

    -- Writes and mkdirs update the in-memory cache immediately.
    T.truthy(fs.write(mods .. "A/new.txt", "hello"))
    eq(lines(fs.listFiles(mods .. "A")), "mod.json,new.txt")
    T.truthy(fs.mkdirs(mods .. "A/newdir"))
    eq(lines(fs.listDirs(mods .. "A")), "newdir,paks")
    T.truthy(fs.remove(mods .. "A/new.txt"))
    eq(lines(fs.listFiles(mods .. "A")), "mod.json")

    fs.useIndex(nil, nil)
end)

test("fsindex: an absent directory under a covered root is empty, not a popen fallback", function()
    local root = T.tmpdir()
    local mods = root .. "Mods/"
    -- This directory exists on disk but was not in the index snapshot.  The
    -- index is authoritative for Mods/, so listing it must not spawn `dir`.
    T.write(mods .. "HouseRules/paks/Live.pak", "pak")
    T.write(mods .. "A/paks/X.pak", "pak")

    T.write(root .. "cache/fsindex.txt", table.concat({
        "D\tMods",
        "D\tMods/A",
        "D\tMods/A/paks",
        "F\tMods/A/paks/X.pak\t3",
    }, "\n") .. "\n")

    fs.useIndex(root .. "cache/fsindex.txt", root)
    eq(lines(fs.listFiles(mods .. "HouseRules/paks")), "")
    eq(lines(fs.listDirs(mods .. "HouseRules/paks")), "")
    eq(lines(fs.listDirs(mods .. "HouseRules")), "")
    -- Paths outside the covered roots still use the real filesystem fallback.
    local outside = T.tmpdir()
    T.write(outside .. "plain.txt", "x")
    eq(lines(fs.listFiles(outside)), "plain.txt")
    fs.useIndex(nil, nil)
end)

test("fs: missing index still falls back to the real filesystem", function()
    local root = T.tmpdir()
    T.write(root .. "plain.txt", "x")
    T.write(root .. "sub/other.txt", "y")
    fs.useIndex(root .. "does-not-exist.txt", root)
    eq(lines(fs.listFiles(root)), "plain.txt")
    eq(lines(fs.listDirs(root)), "sub")
    fs.useIndex(nil, nil)
end)

test("copy: falls back to a direct write when the temp file cannot be created", function()
    local root = T.tmpdir()
    T.write(root .. "src.bin", "payload")
    T.write(root .. "dst.bin", "old")
    os.execute("mkdir -p '" .. root .. "dst.bin.tmp'") -- blocks dst.bin.tmp
    local ok = fs.copy(root .. "src.bin", root .. "dst.bin")
    T.truthy(ok)
    eq(fs.read(root .. "dst.bin"), "payload")
end)

test("copy: a missing source leaves the existing destination untouched", function()
    local root = T.tmpdir()
    T.write(root .. "dst.bin", "keep")
    local ok = fs.copy(root .. "nope.bin", root .. "dst.bin")
    T.falsy(ok)
    eq(fs.read(root .. "dst.bin"), "keep")
end)

test("paths and unicode: norm, join, and UTF-8 files/dirs", function()
    eq(fs.norm("C:\\Games\\Pandemonium\\Mods\\"), "C:/Games/Pandemonium/Mods/")
    eq(fs.join("C:\\Games\\", "/Mods/", "\\MyMod\\"), "C:/Games/Mods/MyMod/")
    local root = T.tmpdir()
    local udir = root .. "日本語_Mod_éàü/"
    local ufile = udir .. "ファイル_тест.txt"
    T.truthy(fs.mkdirs(udir))
    T.truthy(fs.write(ufile, "unicode-payload-αβγ"))
    T.truthy(fs.exists(ufile))
    eq(fs.read(ufile), "unicode-payload-αβγ")
    eq(lines(fs.listDirs(root)), "日本語_Mod_éàü")
    eq(lines(fs.listFiles(udir)), "ファイル_тест.txt")
end)
