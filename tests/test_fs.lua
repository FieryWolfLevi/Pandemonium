local fs = require("core.fs")
local faults = require("fault_fs")
local test, eq = T.test, T.eq

local function lines(list) return table.concat(list, ",") end

local function combineOpen(...)
    local wrappers = { ... }
    return function(original)
        local fn = original
        for i = #wrappers, 1, -1 do fn = wrappers[i](fn) end
        return fn
    end
end

local function combineRename(...)
    local wrappers = { ... }
    return function(original)
        local fn = original
        for i = #wrappers, 1, -1 do fn = wrappers[i](fn) end
        return fn
    end
end

local function withWindowsReplace(fn)
    local previous = fs.windowsReplace
    fs.windowsReplace = true
    local ok, err = pcall(fn)
    fs.windowsReplace = previous
    if not ok then error(err, 0) end
end

-- Simulates Windows rename refusing to replace an existing file, scoped to fixture root.
local function windowsExistingRename(root)
    local probeOpen = io.open
    return function(original)
        return function(from, to)
            if tostring(from):sub(1, #root) == root and tostring(to):sub(1, #root) == root then
                local f = probeOpen(to, "rb")
                if f then
                    f:close()
                    return nil, "Windows rename target exists: " .. tostring(to)
                end
            end
            return original(from, to)
        end
    end
end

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

test("copy: falls back to a direct write for a missing destination when temp cannot be created", function()
    local root = T.tmpdir()
    T.write(root .. "src.bin", "payload")
    os.execute("mkdir -p '" .. root .. "dst.bin.tmp'") -- blocks dst.bin.tmp
    T.write(root .. "dst.bin.tmp/block", "x")
    local ok, err = fs.copy(root .. "src.bin", root .. "dst.bin")
    T.truthy(ok, err)
    eq(fs.read(root .. "dst.bin"), "payload")
    eq(T.read(root .. "dst.bin.tmp/block"), "x")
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

test("write: temporary write, flush and close failures preserve the previous file", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")
    local old, new = string.rep("G", 212), string.rep("N", 400)
    for _, case in ipairs({
        { "write-error", "write" }, { "write-throw", "write" },
        { "flush-error", "flush" }, { "flush-throw", "flush" },
        { "close-error", "close" }, { "close-throw", "close" },
        { "close-partial", "close" },
    }) do
        local behavior, word = case[1], case[2]
        T.write(dst, old)
        local ok, err
        faults.with({ open = faults.open(dst .. ".tmp", "wb", behavior) }, function()
            ok, err = fs.write(dst, new)
        end)
        eq(ok, false, behavior .. " must report failure")
        T.contains(tostring(err), "injected " .. word, behavior .. " error detail")
        eq(T.read(dst), old, behavior .. " must keep the previous bytes")
        eq(T.read(sibling), "unrelated-data", behavior .. " must keep unrelated data")
        T.falsy(fs.exists(dst .. ".tmp"), behavior .. " must discard temporary output")
        -- without the fault the same write succeeds
        local rok, rerr = fs.write(dst, new)
        T.truthy(rok, rerr)
        eq(T.read(dst), new)
    end
end)

test("write: failed replacement preserves both destination and unrelated backup file", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local old = string.rep("G", 212)
    local backup = dst .. ".old"
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")
    T.write(backup, "unrelated-old")
    for _, case in ipairs({
        { "error", "injected replace failure" },
        { "throw", "injected replace exception" },
    }) do
        T.write(dst, old)
        local ok, err
        faults.with({
            rename = faults.rename(dst .. ".tmp", dst, case[1], { message = case[2] }),
        }, function()
            ok, err = fs.write(dst, string.rep("N", 400))
        end)
        eq(ok, false, case[1] .. " replacement must fail")
        T.contains(tostring(err), case[2])
        eq(T.read(dst), old, "replacement failure must keep the destination")
        eq(T.read(backup), "unrelated-old", "replacement failure must not touch .old")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(dst .. ".tmp"), "failed temporary output removed")
        local rok, rerr = fs.write(dst, string.rep("N", 400))
        T.truthy(rok, rerr)
        eq(T.read(dst), string.rep("N", 400))
        eq(T.read(backup), "unrelated-old")
    end
end)

test("write: temporary open failures fall back only when the destination is missing", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local tmp = dst .. ".tmp"
    local old = string.rep("G", 212)
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")

    for _, case in ipairs({
        { "open-error", "injected temp open failure" },
        { "open-throw", "injected temp open exception" },
    }) do
        T.write(dst, old)
        local ok, err
        faults.with({
            open = faults.open(tmp, "wb", case[1], { message = case[2] }),
        }, function()
            ok, err = fs.write(dst, string.rep("N", 400))
        end)
        eq(ok, false, case[1] .. " with an existing destination must fail")
        T.contains(tostring(err), case[2])
        eq(T.read(dst), old, "existing destination preserved")
        eq(T.read(sibling), "unrelated-data")
        local rok, rerr = fs.write(dst, string.rep("N", 400))
        T.truthy(rok, rerr)
        eq(T.read(dst), string.rep("N", 400))
    end

    -- a competing temp directory blocks the temporary path while destination exists
    T.write(dst, old)
    T.write(tmp .. "/block", "x")
    local ok, err = fs.write(dst, string.rep("N", 400))
    eq(ok, false, "blocked temp with existing destination must fail")
    T.contains(tostring(err), "temp")
    eq(T.read(dst), old)
    eq(T.read(tmp .. "/block"), "x")
    eq(T.read(sibling), "unrelated-data")
    os.execute("rm -rf '" .. tmp .. "'")
    local rok, rerr = fs.write(dst, string.rep("N", 400))
    T.truthy(rok, rerr)
    eq(T.read(dst), string.rep("N", 400))

    -- an existing but unreadable destination must still block the direct fallback
    local unreadable = root .. "unreadable.json"
    T.write(unreadable, old)
    T.write(unreadable .. ".tmp/block", "x")
    local uok, uerr
    faults.with({
        open = faults.open(unreadable, "rb", "open-error", { message = "Permission denied", errno = 13 }),
    }, function()
        uok, uerr = fs.write(unreadable, string.rep("N", 400))
    end)
    eq(uok, false, "unreadable existing destination must not be overwritten")
    T.contains(tostring(uerr), "temp")
    eq(T.read(unreadable), old)
    eq(T.read(unreadable .. ".tmp/block"), "x")
    os.execute("rm -rf '" .. unreadable .. ".tmp'")

    -- missing destination: direct fallback is safe and leaves the competing temp alone
    local missing = root .. "missing.json"
    local blocked = missing .. ".tmp"
    T.write(blocked .. "/block", "x")
    local mok, merr = fs.write(missing, "complete-payload")
    T.truthy(mok, merr)
    eq(T.read(missing), "complete-payload")
    eq(T.read(blocked .. "/block"), "x")
    eq(T.read(sibling), "unrelated-data")

    -- missing destination with a temporary open error still uses the safe direct path
    local missing2 = root .. "missing2.json"
    local m2ok, m2err
    faults.with({
        open = faults.open(missing2 .. ".tmp", "wb", "open-error", { message = "injected temp open failure" }),
    }, function()
        m2ok, m2err = fs.write(missing2, "direct-payload")
    end)
    T.truthy(m2ok, m2err)
    eq(T.read(missing2), "direct-payload")

    -- fallback open failure reports the fallback error, not the temporary error
    local missing3 = root .. "missing3.json"
    local m3ok, m3err
    faults.with({
        open = combineOpen(
            faults.open(missing3 .. ".tmp", "wb", "open-error", { message = "injected temp open failure" }),
            faults.open(missing3, "wb", "open-error", { message = "injected fallback open failure" })
        ),
    }, function()
        m3ok, m3err = fs.write(missing3, "direct-payload")
    end)
    eq(m3ok, false)
    T.contains(tostring(m3err), "injected fallback open failure")
    T.falsy(fs.exists(missing3))
    T.truthy(fs.write(missing3, "direct-payload"))
    eq(T.read(missing3), "direct-payload")

    -- fallback open, write and close failures remove a partial new destination
    for _, case in ipairs({
        { "open-throw", "injected fallback open exception" },
        { "write-error", "injected write failure" },
        { "write-throw", "injected write exception" },
        { "close-error", "injected close failure" },
        { "close-throw", "injected close exception" },
        { "close-partial", "injected close failure" },
    }) do
        local path = root .. ("fallback_" .. case[1] .. ".json")
        T.write(path .. ".tmp/block", "x")
        local fok, ferr
        faults.with({
            open = faults.open(path, "wb", case[1], { message = case[2] }),
        }, function()
            fok, ferr = fs.write(path, "fallback-payload")
        end)
        eq(fok, false, case[1] .. " fallback must fail")
        T.contains(tostring(ferr), case[2])
        T.falsy(fs.exists(path), "failed fallback must not leave a partial destination")
        eq(T.read(path .. ".tmp/block"), "x")
        eq(T.read(sibling), "unrelated-data")
        os.execute("rm -rf '" .. path .. ".tmp'")
        local retry, rerr = fs.write(path, "fallback-payload")
        T.truthy(retry, rerr)
        eq(T.read(path), "fallback-payload")
    end
end)

test("write: competing regular temporary files are preserved on success, failure and retry", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local competing = dst .. ".tmp"
    local competing2 = dst .. ".tmp.1"
    local owned = dst .. ".tmp.2"
    local sibling = root .. "unrelated.txt"
    local old = string.rep("G", 212)
    T.write(sibling, "unrelated-data")

    -- success chooses its own unique temporary file and leaves both competing files intact
    T.write(dst, old)
    T.write(competing, "competing-temp")
    T.write(competing2, "competing-temp-2")
    local ok, err = fs.write(dst, string.rep("N", 400))
    T.truthy(ok, err)
    eq(T.read(dst), string.rep("N", 400))
    eq(T.read(competing), "competing-temp", "competing regular .tmp preserved on success")
    eq(T.read(competing2), "competing-temp-2", "competing regular .tmp.1 preserved on success")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(owned), "operation-owned temporary file cleaned on success")

    -- write close failure preserves destination and competing files, then retry succeeds
    T.write(dst, old)
    local fok, ferr
    faults.with({
        open = faults.open(owned, "wb", "close-error", { message = "injected competing-temp close failure" }),
    }, function()
        fok, ferr = fs.write(dst, string.rep("N", 400))
    end)
    eq(fok, false)
    T.contains(tostring(ferr), "injected competing-temp close failure")
    eq(T.read(dst), old)
    eq(T.read(competing), "competing-temp")
    eq(T.read(competing2), "competing-temp-2")
    T.falsy(fs.exists(owned))
    eq(T.read(sibling), "unrelated-data")

    -- replacement failure preserves destination and competing files, then retry succeeds
    T.write(dst, old)
    local rok, rerr
    faults.with({
        rename = faults.rename(owned, dst, "error", { message = "injected competing-temp replace failure" }),
    }, function()
        rok, rerr = fs.write(dst, string.rep("N", 400))
    end)
    eq(rok, false)
    T.contains(tostring(rerr), "injected competing-temp replace failure")
    eq(T.read(dst), old)
    eq(T.read(competing), "competing-temp")
    eq(T.read(competing2), "competing-temp-2")
    T.falsy(fs.exists(owned))
    eq(T.read(sibling), "unrelated-data")

    local retry, retryErr = fs.write(dst, string.rep("N", 400))
    T.truthy(retry, retryErr)
    eq(T.read(dst), string.rep("N", 400))
    eq(T.read(competing), "competing-temp")
    eq(T.read(competing2), "competing-temp-2")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(owned))

    -- a single competing regular temp is enough to choose .tmp.1
    os.remove(competing2)
    T.write(dst, old)
    T.write(competing, "single-competing-temp")
    local ok2, err2 = fs.write(dst, "new-after-single")
    T.truthy(ok2, err2)
    eq(T.read(dst), "new-after-single")
    eq(T.read(competing), "single-competing-temp")
    T.falsy(fs.exists(competing2))
end)

test("copy: competing regular temporary files and source at dst.tmp are preserved", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local competing = dst .. ".tmp"
    local competing2 = dst .. ".tmp.1"
    local owned = dst .. ".tmp.2"
    local sibling = root .. "unrelated.txt"
    local old = string.rep("G", 212)
    local payload = string.rep("payload-", 30)
    T.write(sibling, "unrelated-data")

    -- destination..".tmp" is also the copy source: never truncate or delete the source
    T.write(competing, payload)
    T.write(dst, old)
    local ok, err = fs.copy(competing, dst)
    T.truthy(ok, err)
    eq(T.read(dst), payload)
    eq(T.read(competing), payload, "copy source at destination.tmp preserved on success")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(competing2), "operation-owned temporary file cleaned")

    -- missing destination with source at destination.tmp also succeeds safely
    local dst2 = root .. "fresh.json"
    local source2 = dst2 .. ".tmp"
    T.write(source2, "source-at-tmp-payload")
    local ok2, err2 = fs.copy(source2, dst2)
    T.truthy(ok2, err2)
    eq(T.read(dst2), "source-at-tmp-payload")
    eq(T.read(source2), "source-at-tmp-payload")
    T.falsy(fs.exists(dst2 .. ".tmp.1"))

    -- multiple competing regular temps plus close failure preserve all unrelated bytes
    T.write(dst, old)
    T.write(competing, "competing-source")
    T.write(competing2, "competing-temp-2")
    local fok, ferr
    faults.with({
        open = faults.open(owned, "wb", "close-error", { message = "injected copy competing-temp close failure" }),
    }, function()
        fok, ferr = fs.copy(competing, dst)
    end)
    eq(fok, false)
    T.contains(tostring(ferr), "injected copy competing-temp close failure")
    eq(T.read(dst), old)
    eq(T.read(competing), "competing-source")
    eq(T.read(competing2), "competing-temp-2")
    T.falsy(fs.exists(owned))
    eq(T.read(sibling), "unrelated-data")

    -- replacement failure preserves destination and competing files, then retry succeeds
    local rok, rerr
    faults.with({
        rename = faults.rename(owned, dst, "error", { message = "injected copy competing-temp replace failure" }),
    }, function()
        rok, rerr = fs.copy(competing, dst)
    end)
    eq(rok, false)
    T.contains(tostring(rerr), "injected copy competing-temp replace failure")
    eq(T.read(dst), old)
    eq(T.read(competing), "competing-source")
    eq(T.read(competing2), "competing-temp-2")
    T.falsy(fs.exists(owned))

    local retry, retryErr = fs.copy(competing, dst)
    T.truthy(retry, retryErr)
    eq(T.read(dst), "competing-source")
    eq(T.read(competing), "competing-source")
    eq(T.read(competing2), "competing-temp-2")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(owned))
end)

test("copy: temporary write, flush, close and read failures preserve the destination", function()
    local root = T.tmpdir()
    local src = root .. "src.bin"
    local dst = root .. "dst.bin"
    local sibling = root .. "unrelated.txt"
    local payload = string.rep("payload-", 30)
    T.write(src, payload)
    T.write(sibling, "unrelated-data")
    for _, case in ipairs({
        { "write-error", "write" }, { "write-throw", "write" },
        { "flush-error", "flush" }, { "flush-throw", "flush" },
        { "close-error", "close" }, { "close-throw", "close" },
        { "close-partial", "close" },
    }) do
        local behavior, word = case[1], case[2]
        T.write(dst, "old-destination")
        local ok, err
        faults.with({ open = faults.open(dst .. ".tmp", "wb", behavior) }, function()
            ok, err = fs.copy(src, dst)
        end)
        eq(ok, false, behavior .. " must fail")
        T.contains(tostring(err), "injected " .. word)
        eq(T.read(dst), "old-destination", behavior .. " preserves destination")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(dst .. ".tmp"))
        local rok, rerr = fs.copy(src, dst)
        T.truthy(rok, rerr)
        eq(T.read(dst), payload)
    end

    local big = string.rep("chunk-data-", 200000)
    T.write(src, big)
    for _, case in ipairs({
        { "read-error", "injected read failure" },
        { "read-throw", "injected read exception" },
    }) do
        T.write(dst, "old-destination")
        local ok, err
        faults.with({
            open = faults.read(src, case[1], { after_reads = 1, message = case[2] }),
        }, function()
            ok, err = fs.copy(src, dst)
        end)
        eq(ok, false, case[1] .. " must fail")
        T.contains(tostring(err), case[2])
        eq(T.read(dst), "old-destination", case[1] .. " preserves destination")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(dst .. ".tmp"))
        local rok, rerr = fs.copy(src, dst)
        T.truthy(rok, rerr)
        eq(fs.size(dst), #big)
        eq(T.read(dst), big)
    end
end)

test("copy: failed replacement and blocked temp preserve an existing destination", function()
    local root = T.tmpdir()
    local src = root .. "src.bin"
    local dst = root .. "dst.bin"
    local old = string.rep("old-", 100)
    T.write(src, "new-copy-payload")
    for _, case in ipairs({
        { "error", "injected replace failure" },
        { "throw", "injected replace exception" },
    }) do
        T.write(dst, old)
        local backup = dst .. ".old"
        T.write(backup, "unrelated-old")
        local ok, err
        faults.with({
            rename = faults.rename(dst .. ".tmp", dst, case[1], { message = case[2] }),
        }, function()
            ok, err = fs.copy(src, dst)
        end)
        eq(ok, false)
        T.contains(tostring(err), case[2])
        eq(T.read(dst), old, "failed replacement keeps old destination")
        eq(T.read(backup), "unrelated-old")
        T.falsy(fs.exists(dst .. ".tmp"))
        local rok, rerr = fs.copy(src, dst)
        T.truthy(rok, rerr)
        eq(T.read(dst), "new-copy-payload")
        os.remove(backup)
    end

    T.write(dst, old)
    T.write(dst .. ".tmp/block", "x")
    local ok, err = fs.copy(src, dst)
    eq(ok, false, "blocked temp must not overwrite existing destination")
    T.contains(tostring(err), "temp")
    eq(T.read(dst), old)
    eq(T.read(dst .. ".tmp/block"), "x")
    os.execute("rm -rf '" .. dst .. ".tmp'")
    local rok, rerr = fs.copy(src, dst)
    T.truthy(rok, rerr)
    eq(T.read(dst), "new-copy-payload")
end)

test("copy: fallback errors remove a partial missing destination and keep competing temp", function()
    local root = T.tmpdir()
    local src = root .. "src.bin"
    local sibling = root .. "unrelated.txt"
    T.write(src, "fallback-copy-payload")
    T.write(sibling, "unrelated-data")
    for _, case in ipairs({
        { "open-throw", "injected fallback open exception" },
        { "write-error", "injected write failure" },
        { "write-throw", "injected write exception" },
        { "close-error", "injected close failure" },
        { "close-throw", "injected close exception" },
        { "close-partial", "injected close failure" },
    }) do
        local dst = root .. ("copy_" .. case[1] .. ".bin")
        T.write(dst .. ".tmp/block", "x")
        local ok, err
        faults.with({
            open = faults.open(dst, "wb", case[1], { message = case[2] }),
        }, function()
            ok, err = fs.copy(src, dst)
        end)
        eq(ok, false, case[1] .. " fallback must fail")
        T.contains(tostring(err), case[2])
        T.falsy(fs.exists(dst), "partial fallback destination removed")
        eq(T.read(dst .. ".tmp/block"), "x")
        eq(T.read(sibling), "unrelated-data")
        os.execute("rm -rf '" .. dst .. ".tmp'")
        local retry, rerr = fs.copy(src, dst)
        T.truthy(retry, rerr)
        eq(T.read(dst), "fallback-copy-payload")
    end

    local dst = root .. "copy_fallback_open.bin"
    T.write(dst .. ".tmp/block", "x")
    local ok, err
    faults.with({
        open = combineOpen(
            faults.open(dst .. ".tmp", "wb", "open-error", { message = "injected temp open failure" }),
            faults.open(dst, "wb", "open-error", { message = "injected fallback open failure" })
        ),
    }, function()
        ok, err = fs.copy(src, dst)
    end)
    eq(ok, false)
    T.contains(tostring(err), "injected fallback open failure")
    T.falsy(fs.exists(dst))
    eq(T.read(dst .. ".tmp/block"), "x")
end)

test("write: Windows replacement preserves unrelated .old and competing backup names", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local old, new = string.rep("G", 212), string.rep("N", 400)
    local backup = dst .. ".old"
    local competing = dst .. ".old.1"
    local owned = dst .. ".old.2"
    local sibling = root .. "unrelated.txt"
    T.write(dst, old)
    T.write(backup, "unrelated-old")
    T.write(competing, "competing-backup")
    T.write(sibling, "unrelated-data")
    local ok, err
    withWindowsReplace(function()
        faults.with({ rename = windowsExistingRename(root) }, function()
            ok, err = fs.write(dst, new)
        end)
    end)
    T.truthy(ok, err)
    eq(T.read(dst), new)
    eq(T.read(backup), "unrelated-old", "pre-existing .old preserved on success")
    eq(T.read(competing), "competing-backup", "competing backup preserved on success")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(owned), "owned backup cleaned after success")
    T.falsy(fs.exists(dst .. ".tmp"))

    -- repeated replacement still chooses its own free backup name and cleans it
    withWindowsReplace(function()
        faults.with({ rename = windowsExistingRename(root) }, function()
            ok, err = fs.write(dst, string.rep("R", 300))
        end)
    end)
    T.truthy(ok, err)
    eq(T.read(dst), string.rep("R", 300))
    eq(T.read(backup), "unrelated-old", "pre-existing .old preserved on retry")
    eq(T.read(competing), "competing-backup", "competing backup preserved on retry")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(owned))
end)

test("write: Windows replacement install errors preserve destination and unrelated backups", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local tmp = dst .. ".tmp"
    local old = string.rep("G", 212)
    local backup = dst .. ".old"
    local competing = dst .. ".old.1"
    local owned = dst .. ".old.2"
    local sibling = root .. "unrelated.txt"
    for _, case in ipairs({
        { "error", "injected Windows install failure" },
        { "throw", "injected Windows install exception" },
    }) do
        T.write(dst, old)
        T.write(backup, "unrelated-old")
        T.write(competing, "competing-backup")
        T.write(sibling, "unrelated-data")
        local ok, err
        withWindowsReplace(function()
            faults.with({
                rename = combineRename(
                    windowsExistingRename(root),
                    faults.rename(tmp, dst, case[1], { message = case[2] })
                ),
            }, function()
                ok, err = fs.write(dst, string.rep("N", 400))
            end)
        end)
        eq(ok, false, case[1] .. " install must fail")
        T.contains(tostring(err), case[2])
        eq(T.read(dst), old, case[1] .. " install failure keeps destination")
        eq(T.read(backup), "unrelated-old", case[1] .. " preserves .old")
        eq(T.read(competing), "competing-backup", case[1] .. " preserves competing backup")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(owned), case[1] .. " removes own backup after restore")
        T.falsy(fs.exists(tmp), case[1] .. " removes temporary output")

        local rok, rerr
        withWindowsReplace(function()
            faults.with({ rename = windowsExistingRename(root) }, function()
                rok, rerr = fs.write(dst, string.rep("R", 300))
            end)
        end)
        T.truthy(rok, rerr)
        eq(T.read(dst), string.rep("R", 300))
        eq(T.read(backup), "unrelated-old", case[1] .. " retry preserves .old")
        eq(T.read(competing), "competing-backup", case[1] .. " retry preserves competing backup")
        T.falsy(fs.exists(owned))
    end
end)

test("write: Windows parking errors preserve destination and unrelated backups", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local tmp = dst .. ".tmp"
    local old = string.rep("G", 212)
    local backup = dst .. ".old"
    local competing = dst .. ".old.1"
    local owned = dst .. ".old.2"
    local sibling = root .. "unrelated.txt"
    for _, case in ipairs({
        { "error", "injected Windows park failure" },
        { "throw", "injected Windows park exception" },
    }) do
        T.write(dst, old)
        T.write(backup, "unrelated-old")
        T.write(competing, "competing-backup")
        T.write(sibling, "unrelated-data")
        local ok, err
        withWindowsReplace(function()
            faults.with({
                rename = combineRename(
                    windowsExistingRename(root),
                    faults.rename(dst, owned, case[1], { message = case[2] })
                ),
            }, function()
                ok, err = fs.write(dst, string.rep("N", 400))
            end)
        end)
        eq(ok, false, case[1] .. " parking must fail")
        T.contains(tostring(err), case[2])
        eq(T.read(dst), old, case[1] .. " parking failure keeps destination")
        eq(T.read(backup), "unrelated-old", case[1] .. " preserves .old")
        eq(T.read(competing), "competing-backup", case[1] .. " preserves competing backup")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(owned), case[1] .. " does not create an owned backup")
        T.falsy(fs.exists(tmp))

        local rok, rerr
        withWindowsReplace(function()
            faults.with({ rename = windowsExistingRename(root) }, function()
                rok, rerr = fs.write(dst, string.rep("R", 300))
            end)
        end)
        T.truthy(rok, rerr)
        eq(T.read(dst), string.rep("R", 300))
        eq(T.read(backup), "unrelated-old", case[1] .. " retry preserves .old")
        eq(T.read(competing), "competing-backup", case[1] .. " retry preserves competing backup")
    end
end)

test("write: Windows restore errors preserve prior file at owned backup and allow retry", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local tmp = dst .. ".tmp"
    local old = string.rep("G", 212)
    local backup = dst .. ".old"
    local competing = dst .. ".old.1"
    local owned = dst .. ".old.2"
    local sibling = root .. "unrelated.txt"
    for _, case in ipairs({
        { "error", "injected Windows restore failure" },
        { "throw", "injected Windows restore exception" },
    }) do
        T.write(dst, old)
        T.write(backup, "unrelated-old")
        T.write(competing, "competing-backup")
        T.write(sibling, "unrelated-data")
        local ok, err
        withWindowsReplace(function()
            faults.with({
                rename = combineRename(
                    windowsExistingRename(root),
                    faults.rename(tmp, dst, "error", { message = "injected Windows install failure" }),
                    faults.rename(owned, dst, case[1], { message = case[2] })
                ),
            }, function()
                ok, err = fs.write(dst, string.rep("N", 400))
            end)
        end)
        eq(ok, false)
        T.contains(tostring(err), "injected Windows install failure")
        T.contains(tostring(err), case[2])
        T.contains(tostring(err), owned, "error reports preserved backup path")
        T.falsy(fs.exists(dst), "destination was parked and restore failed")
        eq(T.read(owned), old, case[1] .. " restore failure keeps previous bytes in owned backup")
        eq(T.read(backup), "unrelated-old", case[1] .. " preserves unrelated .old")
        eq(T.read(competing), "competing-backup", case[1] .. " preserves competing backup")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(tmp))

        local rok, rerr
        withWindowsReplace(function()
            faults.with({ rename = windowsExistingRename(root) }, function()
                rok, rerr = fs.write(dst, string.rep("R", 300))
            end)
        end)
        T.truthy(rok, rerr)
        eq(T.read(dst), string.rep("R", 300))
        eq(T.read(owned), old, "retry leaves the reported previous backup intact")
        eq(T.read(backup), "unrelated-old")
        eq(T.read(competing), "competing-backup")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(tmp))
        T.truthy(os.remove(owned), "cleanup disposed previous backup before next case")
    end
end)

test("copy: Windows replacement failure preserves unrelated .old and retries", function()
    local root = T.tmpdir()
    local src = root .. "src.bin"
    local dst = root .. "dst.bin"
    local tmp = dst .. ".tmp"
    local old = string.rep("G", 212)
    local backup = dst .. ".old"
    local competing = dst .. ".old.1"
    local owned = dst .. ".old.2"
    local sibling = root .. "unrelated.txt"
    T.write(src, "new-copy-payload")
    T.write(sibling, "unrelated-data")
    for _, case in ipairs({
        { "error", "injected copy install failure" },
        { "throw", "injected copy install exception" },
    }) do
        T.write(dst, old)
        T.write(backup, "unrelated-old")
        T.write(competing, "competing-backup")
        local ok, err
        withWindowsReplace(function()
            faults.with({
                rename = combineRename(
                    windowsExistingRename(root),
                    faults.rename(tmp, dst, case[1], { message = case[2] })
                ),
            }, function()
                ok, err = fs.copy(src, dst)
            end)
        end)
        eq(ok, false)
        T.contains(tostring(err), case[2])
        eq(T.read(dst), old)
        eq(T.read(backup), "unrelated-old")
        eq(T.read(competing), "competing-backup")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(owned))
        T.falsy(fs.exists(tmp))
        local rok, rerr
        withWindowsReplace(function()
            faults.with({ rename = windowsExistingRename(root) }, function()
                rok, rerr = fs.copy(src, dst)
            end)
        end)
        T.truthy(rok, rerr)
        eq(T.read(dst), "new-copy-payload")
        eq(T.read(backup), "unrelated-old")
        eq(T.read(competing), "competing-backup")
        T.falsy(fs.exists(owned))
    end
end)

test("write: Windows missing destination avoids parking and preserves unrelated .old", function()
    local root = T.tmpdir()
    local dst = root .. "new.json"
    local backup = dst .. ".old"
    T.write(backup, "unrelated-old")
    T.write(root .. "unrelated.txt", "unrelated-data")
    local ok, err
    withWindowsReplace(function()
        faults.with({ rename = windowsExistingRename(root) }, function()
            ok, err = fs.write(dst, "new-payload")
        end)
    end)
    T.truthy(ok, err)
    eq(T.read(dst), "new-payload")
    eq(T.read(backup), "unrelated-old")
    eq(T.read(root .. "unrelated.txt"), "unrelated-data")
    T.falsy(fs.exists(dst .. ".tmp"))
end)

test("write: write-only or unreadable existing temp fails closed and retries", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local tmp = dst .. ".tmp"
    local owned = dst .. ".tmp.1"
    local sibling = root .. "unrelated.txt"
    local old = string.rep("G", 212)
    T.write(sibling, "unrelated-data")
    for _, case in ipairs({
        { "open-error", 13, "Permission denied", "write-only/read-refused" },
        { "open-throw", nil, "injected temp presence throw", "thrown presence probe" },
        { "open-error", nil, "injected errno-less temp probe", "errno-less presence probe" },
    }) do
        T.write(dst, old)
        T.write(tmp, "write-only-temp")
        local options = { message = case[3] }
        if case[2] then options.errno = case[2] end
        local ok, err
        faults.with({ open = faults.open(tmp, "rb", case[1], options) }, function()
            ok, err = fs.write(dst, string.rep("N", 400))
        end)
        eq(ok, false, case[4] .. " must fail closed")
        T.contains(tostring(err), case[3])
        T.contains(tostring(err), "temp")
        eq(T.read(dst), old, case[4] .. " preserves destination")
        eq(T.read(tmp), "write-only-temp", case[4] .. " preserves competing temp bytes")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(owned), case[4] .. " must not allocate an unsafe replacement temp")

        local rok, rerr = fs.write(dst, string.rep("N", 400))
        T.truthy(rok, rerr)
        eq(T.read(dst), string.rep("N", 400))
        eq(T.read(tmp), "write-only-temp", case[4] .. " retry preserves temp bytes")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(owned))
        os.remove(tmp)
    end

    -- an unclassifiable competing .tmp.1 candidate also fails closed
    local candidate = tmp .. ".1"
    local candidateOwned = tmp .. ".2"
    T.write(dst, old)
    T.write(tmp, "competing-temp")
    T.write(candidate, "candidate-unreadable")
    local cok, cerr
    faults.with({
        open = faults.open(candidate, "rb", "open-error", { message = "candidate Permission denied", errno = 13 }),
    }, function()
        cok, cerr = fs.write(dst, string.rep("N", 400))
    end)
    eq(cok, false)
    T.contains(tostring(cerr), "candidate Permission denied")
    eq(T.read(dst), old)
    eq(T.read(tmp), "competing-temp")
    eq(T.read(candidate), "candidate-unreadable")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(candidateOwned))
    local rok2, rerr2 = fs.write(dst, string.rep("N", 400))
    T.truthy(rok2, rerr2)
    eq(T.read(dst), string.rep("N", 400))
    eq(T.read(tmp), "competing-temp")
    eq(T.read(candidate), "candidate-unreadable")
    T.falsy(fs.exists(candidateOwned))

    -- missing destination with unreadable temp fails closed instead of direct fallback
    local missing = root .. "missing.json"
    local missingTmp = missing .. ".tmp"
    T.write(missingTmp, "write-only-missing-temp")
    local mok, merr
    faults.with({
        open = faults.open(missingTmp, "rb", "open-error", { message = "missing temp Permission denied", errno = 13 }),
    }, function()
        mok, merr = fs.write(missing, "new-payload")
    end)
    eq(mok, false)
    T.contains(tostring(merr), "missing temp Permission denied")
    T.falsy(fs.exists(missing), "missing destination must not be created when temp is unclassifiable")
    eq(T.read(missingTmp), "write-only-missing-temp")
    eq(T.read(sibling), "unrelated-data")
    local mrok, mrerr = fs.write(missing, "new-payload")
    T.truthy(mrok, mrerr)
    eq(T.read(missing), "new-payload")
    eq(T.read(missingTmp), "write-only-missing-temp")
end)

test("copy: write-only or unreadable existing temp fails closed and retries", function()
    local root = T.tmpdir()
    local src = root .. "src.bin"
    local dst = root .. "dst.bin"
    local tmp = dst .. ".tmp"
    local owned = dst .. ".tmp.1"
    local sibling = root .. "unrelated.txt"
    local old = string.rep("G", 212)
    T.write(src, "new-copy-payload")
    T.write(sibling, "unrelated-data")
    for _, case in ipairs({
        { "open-error", 13, "copy Permission denied", "write-only/read-refused" },
        { "open-throw", nil, "injected copy temp presence throw", "thrown presence probe" },
        { "open-error", nil, "injected errno-less copy temp probe", "errno-less presence probe" },
    }) do
        T.write(dst, old)
        T.write(tmp, "write-only-copy-temp")
        local options = { message = case[3] }
        if case[2] then options.errno = case[2] end
        local ok, err
        faults.with({ open = faults.open(tmp, "rb", case[1], options) }, function()
            ok, err = fs.copy(src, dst)
        end)
        eq(ok, false, case[4] .. " copy must fail closed")
        T.contains(tostring(err), case[3])
        T.contains(tostring(err), "temp")
        eq(T.read(dst), old, case[4] .. " copy preserves destination")
        eq(T.read(tmp), "write-only-copy-temp", case[4] .. " copy preserves temp bytes")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(owned))

        local rok, rerr = fs.copy(src, dst)
        T.truthy(rok, rerr)
        eq(T.read(dst), "new-copy-payload")
        eq(T.read(tmp), "write-only-copy-temp", case[4] .. " copy retry preserves temp bytes")
        eq(T.read(sibling), "unrelated-data")
        T.falsy(fs.exists(owned))
        os.remove(tmp)
    end

    local missing = root .. "missing-copy.bin"
    local missingTmp = missing .. ".tmp"
    T.write(missingTmp, "write-only-missing-copy-temp")
    local mok, merr
    faults.with({
        open = faults.open(missingTmp, "rb", "open-error", { message = "copy missing temp Permission denied", errno = 13 }),
    }, function()
        mok, merr = fs.copy(src, missing)
    end)
    eq(mok, false)
    T.contains(tostring(merr), "copy missing temp Permission denied")
    T.falsy(fs.exists(missing), "copy must not create destination when temp is unclassifiable")
    eq(T.read(missingTmp), "write-only-missing-copy-temp")
    eq(T.read(sibling), "unrelated-data")
    local mrok, mrerr = fs.copy(src, missing)
    T.truthy(mrok, mrerr)
    eq(T.read(missing), "new-copy-payload")
    eq(T.read(missingTmp), "write-only-missing-copy-temp")
end)

test("write: thrown or errno-less destination probes fail closed before fallback", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local tmp = dst .. ".tmp"
    local sibling = root .. "unrelated.txt"
    local old = string.rep("G", 212)
    T.write(sibling, "unrelated-data")
    for _, case in ipairs({
        { "open-throw", "injected destination probe throw" },
        { "open-error", "injected errno-less destination probe" },
    }) do
        T.write(dst, old)
        os.execute("rm -rf '" .. tmp .. "'")
        T.write(tmp .. "/block", "x")
        local ok, err
        faults.with({ open = faults.open(dst, "rb", case[1], { message = case[2] }) }, function()
            ok, err = fs.write(dst, string.rep("N", 400))
        end)
        eq(ok, false, case[2] .. " must fail closed")
        T.contains(tostring(err), case[2])
        eq(T.read(dst), old, case[2] .. " preserves destination")
        eq(T.read(tmp .. "/block"), "x", case[2] .. " preserves competing directory")
        eq(T.read(sibling), "unrelated-data")
        os.execute("rm -rf '" .. tmp .. "'")
        local rok, rerr = fs.write(dst, string.rep("N", 400))
        T.truthy(rok, rerr)
        eq(T.read(dst), string.rep("N", 400))
    end

    -- missing destination + blocked temp + unknown destination probe must not direct-write
    local missing = root .. "missing-probe.json"
    local missingTmp = missing .. ".tmp"
    T.write(missingTmp .. "/block", "x")
    local mok, merr
    faults.with({
        open = faults.open(missing, "rb", "open-error", { message = "injected missing destination probe without errno" }),
    }, function()
        mok, merr = fs.write(missing, "new-payload")
    end)
    eq(mok, false)
    T.contains(tostring(merr), "injected missing destination probe without errno")
    T.falsy(fs.exists(missing), "unknown destination presence must not authorize direct fallback")
    eq(T.read(missingTmp .. "/block"), "x")
    eq(T.read(sibling), "unrelated-data")
    local mrok, mrerr = fs.write(missing, "new-payload")
    T.truthy(mrok, mrerr)
    eq(T.read(missing), "new-payload")
end)

test("copy: thrown or errno-less destination probes fail closed before fallback", function()
    local root = T.tmpdir()
    local src = root .. "src.bin"
    local dst = root .. "dst.bin"
    local tmp = dst .. ".tmp"
    local sibling = root .. "unrelated.txt"
    local old = string.rep("G", 212)
    T.write(src, "copy-payload")
    T.write(sibling, "unrelated-data")
    for _, case in ipairs({
        { "open-throw", "injected copy destination probe throw" },
        { "open-error", "injected errno-less copy destination probe" },
    }) do
        T.write(dst, old)
        os.execute("rm -rf '" .. tmp .. "'")
        T.write(tmp .. "/block", "x")
        local ok, err
        faults.with({ open = faults.open(dst, "rb", case[1], { message = case[2] }) }, function()
            ok, err = fs.copy(src, dst)
        end)
        eq(ok, false, case[2] .. " copy must fail closed")
        T.contains(tostring(err), case[2])
        eq(T.read(dst), old, case[2] .. " copy preserves destination")
        eq(T.read(tmp .. "/block"), "x", case[2] .. " copy preserves competing directory")
        eq(T.read(sibling), "unrelated-data")
        os.execute("rm -rf '" .. tmp .. "'")
        local rok, rerr = fs.copy(src, dst)
        T.truthy(rok, rerr)
        eq(T.read(dst), "copy-payload")
    end

    local missing = root .. "missing-copy-probe.bin"
    local missingTmp = missing .. ".tmp"
    T.write(missingTmp .. "/block", "x")
    local mok, merr
    faults.with({
        open = faults.open(missing, "rb", "open-error", { message = "injected missing copy destination probe without errno" }),
    }, function()
        mok, merr = fs.copy(src, missing)
    end)
    eq(mok, false)
    T.contains(tostring(merr), "injected missing copy destination probe without errno")
    T.falsy(fs.exists(missing), "unknown copy destination presence must not authorize direct fallback")
    eq(T.read(missingTmp .. "/block"), "x")
    eq(T.read(sibling), "unrelated-data")
    local mrok, mrerr = fs.copy(src, missing)
    T.truthy(mrok, mrerr)
    eq(T.read(missing), "copy-payload")
end)

test("write: Windows destination probe errors fail closed without parking", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local tmp = dst .. ".tmp"
    local old = string.rep("G", 212)
    local backup = dst .. ".old"
    T.write(dst, old)
    T.write(backup, "unrelated-old")
    local ok, err
    withWindowsReplace(function()
        faults.with({
            rename = windowsExistingRename(root),
            open = faults.open(dst, "rb", "open-throw", { message = "injected Windows destination probe throw" }),
        }, function()
            ok, err = fs.write(dst, string.rep("N", 400))
        end)
    end)
    eq(ok, false)
    T.contains(tostring(err), "injected Windows destination probe throw")
    eq(T.read(dst), old)
    eq(T.read(backup), "unrelated-old")
    T.falsy(fs.exists(dst .. ".old.1"))
    T.falsy(fs.exists(tmp))
end)

test("write: Windows unreadable backup name probe fails closed and retries", function()
    local root = T.tmpdir()
    local dst = root .. "state.json"
    local tmp = dst .. ".tmp"
    local old = string.rep("G", 212)
    local backup = dst .. ".old"
    T.write(dst, old)
    T.write(backup, "unrelated-old")
    local ok, err
    withWindowsReplace(function()
        faults.with({
            rename = windowsExistingRename(root),
            open = faults.open(backup, "rb", "open-error", { message = "injected backup probe without errno" }),
        }, function()
            ok, err = fs.write(dst, string.rep("N", 400))
        end)
    end)
    eq(ok, false)
    T.contains(tostring(err), "injected backup probe without errno")
    eq(T.read(dst), old)
    eq(T.read(backup), "unrelated-old")
    T.falsy(fs.exists(dst .. ".old.1"))
    T.falsy(fs.exists(tmp))
    local rok, rerr
    withWindowsReplace(function()
        faults.with({ rename = windowsExistingRename(root) }, function()
            rok, rerr = fs.write(dst, string.rep("N", 400))
        end)
    end)
    T.truthy(rok, rerr)
    eq(T.read(dst), string.rep("N", 400))
    eq(T.read(backup), "unrelated-old")
    T.falsy(fs.exists(dst .. ".old.1"))
end)

test("fs.exists: thrown and errno-less probes are conservatively present", function()
    local root = T.tmpdir()
    local path = root .. "present.json"
    local missing = root .. "missing.json"
    T.write(path, "data")
    eq(fs.exists(path), true)
    eq(fs.exists(missing), false)
    local thrown
    faults.with({ open = faults.open(path, "rb", "open-throw", { message = "probe throw" }) }, function()
        thrown = fs.exists(path)
    end)
    eq(thrown, true, "thrown probe must not report absence")
    local errnoLess
    faults.with({ open = faults.open(path, "rb", "open-error", { message = "probe without errno" }) }, function()
        errnoLess = fs.exists(path)
    end)
    eq(errnoLess, true, "errno-less probe must not report absence")
end)

test("fs.isDir and mkdirs preserve pre-existing .pndm_probe without transient probes", function()
    local root = T.tmpdir()
    local existing = root .. "existing"
    T.write(existing .. "/.pndm_probe", "keep-actual-probe")
    T.write(existing .. "/keep.txt", "unrelated")
    eq(fs.isDir(existing), true)
    T.truthy(fs.mkdirs(existing))
    eq(T.read(existing .. "/.pndm_probe"), "keep-actual-probe")
    eq(T.read(existing .. "/keep.txt"), "unrelated")
    eq(table.concat(fs.listFiles(existing), ","), ".pndm_probe,keep.txt")

    local created = root .. "created"
    T.truthy(fs.mkdirs(created))
    eq(fs.isDir(created), true)
    T.falsy(fs.exists(created .. "/.pndm_probe"))
    eq(#fs.listFiles(created), 0)
end)

test("fs.isDir and mkdirs preserve probes when directory open is refused without a native listing host", function()
    local root = T.tmpdir()
    local existing = root .. "existing"
    T.write(existing .. "/.pndm_probe", "keep-first-probe")
    T.write(existing .. "/.pndm_probe.1", "keep-second-probe")
    T.write(existing .. "/keep.txt", "unrelated")
    -- No PNDM.listDir/scanReloadFiles host is published in tests. A forced
    -- Windows-style refusal on the directory itself must fall back to an
    -- operation-owned unique probe without touching existing probes.
    faults.with({
        open = faults.open(existing, "rb", "open-error", {
            message = "injected refused directory open", errno = 13,
        }),
    }, function()
        eq(fs.isDir(existing), true)
        eq(fs.isDir(existing), true)
        T.truthy(fs.mkdirs(existing))
    end)
    eq(T.read(existing .. "/.pndm_probe"), "keep-first-probe")
    eq(T.read(existing .. "/.pndm_probe.1"), "keep-second-probe")
    eq(T.read(existing .. "/keep.txt"), "unrelated")
    eq(table.concat(fs.listFiles(existing), ","), ".pndm_probe,.pndm_probe.1,keep.txt")
    T.falsy(fs.exists(existing .. "/.pndm_probe.2"))
end)

test("write and copy: Windows replacement rejects destination directories", function()
    for _, op in ipairs({ "write", "copy" }) do
        for _, nonempty in ipairs({ false, true }) do
            local root = T.tmpdir()
            local dst = root .. "destination"
            local src = root .. "source.bin"
            local backup = dst .. ".old"
            local sibling = root .. "unrelated.txt"
            os.execute("mkdir -p '" .. dst .. "'")
            if nonempty then T.write(dst .. "/child.txt", "keep-child") end
            T.write(src, "copy-content")
            T.write(backup, "unrelated-old")
            T.write(sibling, "unrelated-data")
            local function run()
                if op == "write" then return fs.write(dst, "new-content") end
                return fs.copy(src, dst)
            end
            local ok, err
            withWindowsReplace(function()
                faults.with({ rename = windowsExistingRename(root) }, function()
                    ok, err = run()
                end)
            end)
            eq(ok, false, op .. " must reject a destination directory")
            T.contains(tostring(err), "directory")
            T.truthy(fs.exists(dst), "destination directory must remain")
            if nonempty then eq(T.read(dst .. "/child.txt"), "keep-child") end
            eq(T.read(backup), "unrelated-old")
            eq(T.read(sibling), "unrelated-data")
            T.falsy(fs.exists(dst .. ".old.1"))
            T.falsy(fs.exists(dst .. ".tmp"))
            -- retry still rejects while the directory exists
            withWindowsReplace(function()
                faults.with({ rename = windowsExistingRename(root) }, function()
                    ok, err = run()
                end)
            end)
            eq(ok, false)
            T.contains(tostring(err), "directory")
            if nonempty then eq(T.read(dst .. "/child.txt"), "keep-child") end
            -- removing the directory allows a later retry to replace the path
            if nonempty then os.remove(dst .. "/child.txt") end
            os.remove(dst)
            withWindowsReplace(function()
                faults.with({ rename = windowsExistingRename(root) }, function()
                    ok, err = run()
                end)
            end)
            T.truthy(ok, err)
            eq(T.read(dst), op == "write" and "new-content" or "copy-content")
            eq(T.read(backup), "unrelated-old")
        end
    end
end)

test("write and copy: directory temp probes preserve .pndm_probe and read-only directory entries", function()
    local root = T.tmpdir()
    local src = root .. "source.bin"
    local dst = root .. "destination.json"
    local tmp = dst .. ".tmp"
    local sibling = root .. "unrelated.txt"
    T.write(src, "copy-payload")
    T.write(sibling, "unrelated-data")
    for _, op in ipairs({ "write", "copy" }) do
        T.write(dst, "old-destination")
        os.execute("rm -rf '" .. tmp .. "'")
        T.write(tmp .. "/.pndm_probe", "keep-existing-probe")
        T.write(tmp .. "/block", "keep-block")
        local ok, err
        if op == "write" then ok, err = fs.write(dst, "new-destination") else ok, err = fs.copy(src, dst) end
        eq(ok, false, op .. " should fail on blocked temp directory with existing destination")
        T.contains(tostring(err), "temp")
        eq(T.read(dst), "old-destination")
        eq(T.read(tmp .. "/.pndm_probe"), "keep-existing-probe", op .. " must not mutate pre-existing .pndm_probe")
        eq(T.read(tmp .. "/block"), "keep-block")
        eq(T.read(sibling), "unrelated-data")
        local files = fs.listFiles(tmp)
        eq(table.concat(files, ","), ".pndm_probe,block", op .. " must not add or remove directory entries")

        os.execute("chmod 0500 '" .. tmp .. "'")
        T.write(dst, "old-destination")
        if op == "write" then ok, err = fs.write(dst, "new-destination") else ok, err = fs.copy(src, dst) end
        os.execute("chmod 0700 '" .. tmp .. "'")
        eq(ok, false, op .. " should fail on read-only temp directory")
        eq(T.read(dst), "old-destination")
        eq(T.read(tmp .. "/.pndm_probe"), "keep-existing-probe")
        eq(T.read(tmp .. "/block"), "keep-block")
        eq(table.concat(fs.listFiles(tmp), ","), ".pndm_probe,block")
    end
end)

test("write and copy: simulated Windows directory open/read refusals are fail-closed and non-mutating", function()
    local root = T.tmpdir()
    local src = root .. "source.bin"
    local dst = root .. "destination.json"
    local tmp = dst .. ".tmp"
    local sibling = root .. "unrelated.txt"
    T.write(src, "copy-payload")
    T.write(sibling, "unrelated-data")
    for _, op in ipairs({ "write", "copy" }) do
        local function run()
            if op == "write" then return fs.write(dst, "new-destination") end
            return fs.copy(src, dst)
        end
        T.write(dst, "old-destination")
        os.execute("rm -rf '" .. tmp .. "'")
        T.write(tmp .. "/.pndm_probe", "keep-existing-probe")
        T.write(tmp .. "/block", "keep-block")
        local ok, err
        -- forced Windows open refusal for rb and wb on the directory path
        faults.with({
            open = combineOpen(
                faults.open(tmp, "rb", "open-error", { message = "injected Windows directory open refusal", errno = 13 }),
                faults.open(tmp, "wb", "open-error", { message = "injected Windows directory write refusal", errno = 13 })
            ),
        }, function()
            ok, err = run()
        end)
        eq(ok, false)
        T.contains(tostring(err), "injected Windows directory open refusal")
        eq(T.read(dst), "old-destination")
        eq(T.read(tmp .. "/.pndm_probe"), "keep-existing-probe")
        eq(T.read(tmp .. "/block"), "keep-block")
        eq(table.concat(fs.listFiles(tmp), ","), ".pndm_probe,block")
        T.falsy(fs.exists(tmp .. ".1"))

        -- forced Windows read/write refusal after directory open
        T.write(dst, "old-destination")
        faults.with({
            open = combineOpen(
                faults.read(tmp, "read-error", { message = "injected Windows directory read refusal" }),
                faults.open(tmp, "wb", "open-error", { message = "injected Windows directory write refusal", errno = 13 })
            ),
        }, function()
            ok, err = run()
        end)
        eq(ok, false)
        T.contains(tostring(err), "injected Windows directory read refusal")
        eq(T.read(dst), "old-destination")
        eq(T.read(tmp .. "/.pndm_probe"), "keep-existing-probe")
        eq(T.read(tmp .. "/block"), "keep-block")
        eq(table.concat(fs.listFiles(tmp), ","), ".pndm_probe,block")

        -- missing destination with forced Windows open refusal also fails closed, no direct write
        os.remove(dst)
        faults.with({
            open = combineOpen(
                faults.open(tmp, "rb", "open-error", { message = "injected Windows directory open refusal", errno = 13 }),
                faults.open(tmp, "wb", "open-error", { message = "injected Windows directory write refusal", errno = 13 })
            ),
        }, function()
            ok, err = run()
        end)
        eq(ok, false)
        T.contains(tostring(err), "injected Windows directory open refusal")
        T.falsy(fs.exists(dst))
        eq(T.read(tmp .. "/.pndm_probe"), "keep-existing-probe")
        eq(T.read(tmp .. "/block"), "keep-block")
        eq(table.concat(fs.listFiles(tmp), ","), ".pndm_probe,block")
    end
end)

test("fsindex: deeper mod folders fall back when the index only holds shallow depth", function()
    local root = T.tmpdir()
    local mods = root .. "Mods/"
    T.write(mods .. "A/replace/Content/Bacchus/Audio/Voice/KEY.ogg", "ogg")
    T.write(root .. "cache/fsindex.txt", table.concat({
        "D\tMods",
        "D\tMods/A",
        "D\tMods/A/replace",
        "D\tMods/A/replace/Content",
        "D\tMods/A/replace/Content/Bacchus",
    }, "\n") .. "\n")
    fs.useIndex(root .. "cache/fsindex.txt", root)
    -- The index marker for Bacchus does not list its children; deeper folders must
    -- use the real filesystem fallback instead of reporting the index as empty.
    eq(lines(fs.listDirs(mods .. "A/replace/Content/Bacchus")), "Audio")
    eq(lines(fs.listDirs(mods .. "A/replace/Content/Bacchus/Audio")), "Voice")
    eq(lines(fs.listFiles(mods .. "A/replace/Content/Bacchus/Audio/Voice")), "KEY.ogg")
    -- A listed shallow directory is still authoritative (it has no files).
    eq(lines(fs.listFiles(mods .. "A/replace/Content")), "")
    fs.useIndex(nil, nil)
end)

test("fsindex: deep absolute drive paths use native listDir instead of an incomplete index", function()
    local root = "S:/game"
    local mods = root .. "/Mods/"
    local indexDir = T.tmpdir()
    T.write(indexDir .. "fsindex.txt", table.concat({
        "D\tMods",
        "D\tMods/PirateSpeak",
        "D\tMods/PirateSpeak/replace",
        "D\tMods/PirateSpeak/replace/Content",
        "D\tMods/PirateSpeak/replace/Content/Bacchus",
    }, "\n") .. "\n")
    local pndm = rawget(_G, "PNDM")
    local oldList = pndm.listDir
    local calls = {}
    pndm.listDir = function(path)
        calls[#calls + 1] = path
        local dirs, files = {}, {}
        if path:match("/Bacchus$") then dirs = { "Audio" }
        elseif path:match("/Audio$") then dirs = { "Voice" }
        elseif path:match("/Voice$") then files = { "KEY.ogg" }
        end
        return dirs, files
    end
    local ok, err = pcall(function()
        fs.useIndex(indexDir .. "fsindex.txt", root)
        eq(lines(fs.listDirs(mods .. "PirateSpeak/replace/Content/Bacchus")), "Audio")
        eq(lines(fs.listDirs(mods .. "PirateSpeak/replace/Content/Bacchus/Audio")), "Voice")
        eq(lines(fs.listFiles(mods .. "PirateSpeak/replace/Content/Bacchus/Audio/Voice")), "KEY.ogg")
    end)
    fs.useIndex(nil, nil)
    pndm.listDir = oldList
    if not ok then error(err, 0) end
    T.truthy(#calls >= 3, "deeper directories used native listDir")
end)

test("fs.isDir and mkdirs classify directories even when seek('end') returns a number (ext4/Linux)", function()
    local root = T.tmpdir()
    local dir = (root .. "ext4dir"):gsub("/+$", "")
    T.truthy(fs.mkdirs(dir))
    local seekCalled = false
    local readCalled = false
    faults.with({
        open = function(original)
            return function(path, mode, ...)
                if path ~= dir or mode ~= "rb" then
                    return original(path, mode, ...)
                end
                local f = original(path, mode, ...)
                if not f then return nil, "open failed" end
                return {
                    seek = function(_, ...)
                        seekCalled = true
                        return 9223372036854775807
                    end,
                    read = function(_, n)
                        readCalled = true
                        if seekCalled then
                            return nil, "Invalid argument", 22
                        end
                        return nil, "Is a directory", 21
                    end,
                    close = function() return f:close() end,
                }
            end
        end,
    }, function()
        eq(fs.isDir(dir), true)
        local ok, err = fs.mkdirs(dir)
        eq(ok, true, err)
        eq(readCalled, true)
        eq(seekCalled, false)
    end)
    eq(table.concat(fs.listFiles(dir), ","), "")
end)
