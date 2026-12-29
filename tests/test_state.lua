local state = require("core.state")
local fs = require("core.fs")
local json = require("core.json")
local dataMod = require("api.moddata")
local faults = require("fault_fs")
local test, eq = T.test, T.eq

local function combineOpen(...)
    local wrappers = { ... }
    return function(original)
        local fn = original
        for i = #wrappers, 1, -1 do fn = wrappers[i](fn) end
        return fn
    end
end

test("defaults to enabled, persists and reloads", function()
    local d = T.tmpdir()
    local s = state.load(fs, d .. "state.json")
    eq(s.isEnabled("Any"), true)
    s.setEnabled("A", false); s.setEnabled("B", true)
    s.setOrder({ "B", "A" })
    T.truthy(s.save())
    local s2 = state.load(fs, d .. "state.json")
    eq(s2.isEnabled("A"), false); eq(s2.isEnabled("B"), true)
    eq(s2.order[1], "B"); eq(s2.order[2], "A")
end)

test("corrupt state file is ignored", function()
    local d = T.tmpdir()
    T.write(d .. "state.json", "{{{{")
    local s = state.load(fs, d .. "state.json", require("core.log"))
    eq(s.isEnabled("X"), true); eq(#s.order, 0)
end)

test("fs.write replaces atomically and fs.copy is binary exact", function()
    local d = T.tmpdir()
    T.truthy(fs.write(d .. "a.txt", "one")); T.truthy(fs.write(d .. "a.txt", "two"))
    eq(T.read(d .. "a.txt"), "two")
    local blob = {}
    for i = 0, 255 do blob[#blob + 1] = string.char(i) end
    local data = string.rep(table.concat(blob), 9000) -- > 2 MB, exercises chunking
    T.write(d .. "src.bin", data)
    T.truthy(fs.copy(d .. "src.bin", d .. "dst.bin"))
    T.truthy(T.read(d .. "dst.bin") == data)
    eq(fs.size(d .. "dst.bin"), #data)
    T.falsy(fs.exists(d .. "dst.bin.tmp"))
end)

test("fs.mkdirs and listing", function()
    local d = T.tmpdir()
    T.truthy(fs.mkdirs(d .. "x/y/z/"))
    T.write(d .. "x/f.txt", "1")
    local dirs = fs.listDirs(d .. "x")
    eq(#dirs, 1); eq(dirs[1], "y")
    local files = fs.listFiles(d .. "x/")
    eq(#files, 1); eq(files[1], "f.txt")
end)

test("features default to enabled, can be switched off and survive a save", function()
    local d = T.tmpdir()
    T.write(d .. "state.json", '{"enabled":{},"order":[],"features":{"title_menu":false}}')
    local s = state.load(fs, d .. "state.json")
    eq(s.featureEnabled("title_menu"), false)
    eq(s.featureEnabled("other"), true)
    s.setEnabled("A", true)
    T.truthy(s.save())
    local s2 = state.load(fs, d .. "state.json")
    eq(s2.featureEnabled("title_menu"), false)
end)

test("localBridge opt-in config survives state load/save unchanged", function()
    local d = T.tmpdir()
    T.write(d .. "state.json", '{"enabled":{},"order":[],"localBridge":{"enabled":true,"port":17321}}')
    local s = state.load(fs, d .. "state.json")
    eq(type(s.localBridge), "table")
    eq(s.localBridge.enabled, true)
    eq(s.localBridge.port, 17321)
    s.setEnabled("A", false)
    T.truthy(s.save())
    local saved = json.decode(T.read(d .. "state.json"))
    eq(saved.localBridge.enabled, true)
    eq(saved.localBridge.port, 17321)
    local s2 = state.load(fs, d .. "state.json")
    eq(s2.localBridge.enabled, true)
    eq(s2.localBridge.port, 17321)

    -- Invalid values keep their types so a string port cannot silently become
    -- the default port after save.
    local d2 = T.tmpdir()
    T.write(d2 .. "state.json", '{"localBridge":{"enabled":true,"port":"17321"}}')
    local bad = state.load(fs, d2 .. "state.json")
    eq(bad.localBridge.enabled, true)
    eq(bad.localBridge.port, "17321")
    T.truthy(bad.save())
    local saved2 = json.decode(T.read(d2 .. "state.json"))
    eq(saved2.localBridge.port, "17321")

    -- Missing or scalar localBridge stays absent without breaking state.json.
    local d3 = T.tmpdir()
    T.write(d3 .. "state.json", '{"localBridge":true}')
    local none = state.load(fs, d3 .. "state.json")
    eq(none.localBridge, nil)
    T.truthy(none.save())
    local saved3 = json.decode(T.read(d3 .. "state.json"))
    eq(saved3.localBridge, nil)
end)

test("errortoast: rate limit, naming and message trimming", function()
    local et = require("core.errortoast")
    et.reset()
    eq(et.allow("A", 100), true)
    eq(et.allow("B", 105), false)   -- global gap
    eq(et.allow("B", 111), true)
    eq(et.allow("A", 125), false)   -- same mod gap
    eq(et.allow("A", 175), true)
    et.nameOf = function(id) return id == "M" and "My Mod" or id end
    eq(et.format("M", "boom\nstack"), "My Mod: script error - boom")
    eq(et.format("", "x"), "PandemoniumLoader: script error - x")
    eq(et.format("loader:title_menu", "x"), "PandemoniumLoader (title_menu): script error - x")
    T.truthy(#et.format("M", string.rep("z", 500)) < 160)
    et.nameOf = function(id) return id end
end)

test("state: failed temporary close preserves the previous 212-byte state and retries", function()
    local root = T.tmpdir()
    local path = root .. "state.json"
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-state")
    local s = state.load(fs, path)
    local modA, modB = "H50ModAlpha", "H50ModB2"
    s.setProfile("H50Stable", { [modA] = true, [modB] = false }, 1)
    s.setActiveProfile("H50Stable")
    T.truthy(s.save())
    local before = T.read(path)
    eq(#before, 212, "baseline state fixture is 212 bytes")
    T.write(sibling, "unrelated-state")
    s.setEnabled(modA, true)
    s.setEnabled(modB, false)
    local called, closed = false, false
    local ok, err
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-partial", { bytes = 1, message = "injected flush failure" }),
    }, function()
        ok, err = s.save()
        called = true
        closed = true
    end)
    T.truthy(called); T.truthy(closed)
    eq(ok, false)
    T.contains(tostring(err), "injected flush failure")
    eq(s.dirty, true, "dirty state must be retained")
    eq(T.read(path), before, "previous state file must be byte-identical")
    eq(#T.read(path), 212)
    eq(T.read(sibling), "unrelated-state")
    T.falsy(fs.exists(path .. ".tmp"), "failed temporary file must be discarded")
    -- retry without the fault persists the complete pending state
    local rok, rerr = s.save()
    T.truthy(rok, rerr)
    eq(s.dirty, false)
    local fresh = state.load(fs, path)
    eq(fresh.isEnabled(modA), true)
    eq(fresh.isEnabled(modB), false)
    eq(fresh.activeProfile, "H50Stable")
    eq(fresh.profiles.H50Stable.mods[modA], true)
    eq(fresh.profiles.H50Stable.mods[modB], false)
    eq(T.read(sibling), "unrelated-state")
end)

test("state: write, flush, close and replacement errors preserve bytes and dirty state", function()
    local root = T.tmpdir()
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-state")
    local cases = {
        { "write", "write-error", "injected write failure" },
        { "write", "write-throw", "injected write exception" },
        { "open", "flush-error", "injected flush failure" },
        { "open", "flush-throw", "injected flush exception" },
        { "open", "close-error", "injected close failure" },
        { "open", "close-throw", "injected close exception" },
        { "open", "close-partial", "injected close failure" },
        { "rename", "error", "injected replace failure" },
        { "rename", "throw", "injected replace exception" },
    }
    for i, case in ipairs(cases) do
        local path = root .. ("case_" .. i .. ".json")
        local s = state.load(fs, path)
        s.setProfile("Base", { A = true, B = false }, 1)
        s.setProfile("Changed", { A = false, B = true }, 2)
        s.setActiveProfile("Base")
        T.truthy(s.save())
        local before = T.read(path)
        local backup = path .. ".old"
        T.write(backup, "unrelated-old")
        s.setEnabled("A", false); s.setEnabled("B", true)
        s.setActiveProfile("Changed")
        local ok, err
        local behavior = case[2]
        local overrides
        if case[1] == "write" then
            overrides = { open = faults.open(path .. ".tmp", "wb", behavior, { message = case[3] }) }
        elseif case[1] == "open" then
            overrides = { open = faults.open(path .. ".tmp", "wb", behavior, { message = case[3] }) }
        else
            overrides = { rename = faults.rename(path .. ".tmp", path, behavior, { message = case[3] }) }
        end
        faults.with(overrides, function()
            ok, err = s.save()
        end)
        eq(ok, false, case[2] .. " must fail")
        T.contains(tostring(err), case[3])
        eq(s.dirty, true, case[2] .. " keeps dirty state")
        eq(T.read(path), before, case[2] .. " preserves previous bytes")
        eq(T.read(backup), "unrelated-old", case[2] .. " preserves unrelated .old")
        eq(T.read(sibling), "unrelated-state")
        T.falsy(fs.exists(path .. ".tmp"))
        local rok, rerr = s.save()
        T.truthy(rok, rerr)
        eq(s.dirty, false)
        local fresh = state.load(fs, path)
        eq(fresh.isEnabled("A"), false)
        eq(fresh.isEnabled("B"), true)
        eq(fresh.activeProfile, "Changed")
    end
end)

test("state: missing destination, blocked temp and fallback errors preserve state", function()
    local root = T.tmpdir()
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-state")

    -- missing destination writes normally
    local missing = root .. "missing.json"
    local m = state.load(fs, missing)
    m.setEnabled("X", false)
    local mok, merr = m.save()
    T.truthy(mok, merr)
    eq(state.load(fs, missing).isEnabled("X"), false)
    eq(T.read(sibling), "unrelated-state")

    -- competing temp directory with an existing destination: fail and preserve both
    local path = root .. "blocked.json"
    local s = state.load(fs, path)
    s.setProfile("Base", { A = true }, 1)
    s.setProfile("Blocked", { A = false }, 2)
    s.setActiveProfile("Base")
    T.truthy(s.save())
    local before = T.read(path)
    T.write(path .. ".tmp/block", "x")
    s.setEnabled("A", false)
    s.setActiveProfile("Blocked")
    local ok, err = s.save()
    eq(ok, false)
    T.contains(tostring(err), "temp")
    eq(s.dirty, true)
    eq(T.read(path), before)
    eq(T.read(path .. ".tmp/block"), "x")
    eq(T.read(sibling), "unrelated-state")
    os.execute("rm -rf '" .. path .. ".tmp'")
    local rok, rerr = s.save()
    T.truthy(rok, rerr)
    local fresh = state.load(fs, path)
    eq(fresh.isEnabled("A"), false)
    eq(fresh.activeProfile, "Blocked")

    -- blocked temp with a missing destination: safe direct fallback
    local path2 = root .. "fallback.json"
    T.write(path2 .. ".tmp/block", "x")
    local s2 = state.load(fs, path2)
    s2.setEnabled("Only", false)
    local ok2, err2 = s2.save()
    T.truthy(ok2, err2)
    eq(state.load(fs, path2).isEnabled("Only"), false)
    eq(T.read(path2 .. ".tmp/block"), "x")
    eq(T.read(sibling), "unrelated-state")

    -- blocked temp + missing destination + fallback close failure removes partial output
    local path3 = root .. "fallback_close.json"
    T.write(path3 .. ".tmp/block", "x")
    local s3 = state.load(fs, path3)
    s3.setEnabled("Only", false)
    local ok3, err3
    faults.with({
        open = faults.open(path3, "wb", "close-error", { message = "injected fallback close failure" }),
    }, function()
        ok3, err3 = s3.save()
    end)
    eq(ok3, false)
    T.contains(tostring(err3), "injected fallback close failure")
    eq(s3.dirty, true)
    T.falsy(fs.exists(path3))
    eq(T.read(path3 .. ".tmp/block"), "x")
    eq(T.read(sibling), "unrelated-state")
    os.execute("rm -rf '" .. path3 .. ".tmp'")
    local r3, re3 = s3.save()
    T.truthy(r3, re3)
    eq(state.load(fs, path3).isEnabled("Only"), false)

    -- blocked temp + missing destination + fallback open failure reports the fallback error
    local path4 = root .. "fallback_open.json"
    T.write(path4 .. ".tmp/block", "x")
    local s4 = state.load(fs, path4)
    s4.setEnabled("Only", false)
    local ok4, err4
    faults.with({
        open = combineOpen(
            faults.open(path4 .. ".tmp", "wb", "open-error", { message = "injected temp open failure" }),
            faults.open(path4, "wb", "open-error", { message = "injected fallback open failure" })
        ),
    }, function()
        ok4, err4 = s4.save()
    end)
    eq(ok4, false)
    T.contains(tostring(err4), "injected fallback open failure")
    eq(s4.dirty, true)
    T.falsy(fs.exists(path4))
    eq(T.read(path4 .. ".tmp/block"), "x")
    os.execute("rm -rf '" .. path4 .. ".tmp'")
    local r4, re4 = s4.save()
    T.truthy(r4, re4)
    eq(state.load(fs, path4).isEnabled("Only"), false)
end)

test("Mod.data: failed immediate flush preserves prior data and retries same and different values", function()
    local root = T.tmpdir()
    local path = root .. "data.json"
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")
    local data = dataMod.new({ fs = fs, path = path, id = "M" })
    T.truthy(data.set("old", 1))
    local before = T.read(path)
    local ok, err
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected close failure" }),
    }, function()
        ok, err = data.set("new", 2)
    end)
    eq(ok, false)
    T.contains(tostring(err), "injected close failure")
    eq(T.read(path), before, "failed immediate flush keeps prior data.json")
    eq(data.get("old"), 1)
    eq(data.get("new"), 2, "pending mutation retained in memory")
    eq(T.read(sibling), "unrelated-data")
    T.falsy(fs.exists(path .. ".tmp"))
    -- retrying the same value after failure must flush instead of short-circuiting
    local rok, rerr = data.set("new", 2)
    T.truthy(rok, rerr)
    local fresh = dataMod.new({ fs = fs, path = path, id = "M" })
    eq(fresh.get("new"), 2)
    eq(fresh.get("old"), 1)
    eq(T.read(sibling), "unrelated-data")

    -- clear failure keeps old bytes and pending empty state; retry flush clears the file
    local beforeClear = T.read(path)
    local cok, cerr
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected close failure" }),
    }, function()
        cok, cerr = data.clear()
    end)
    eq(cok, false)
    T.contains(tostring(cerr), "injected close failure")
    eq(T.read(path), beforeClear)
    eq(data.get("new"), nil)
    local fok, ferr = data.flush()
    T.truthy(fok, ferr)
    local cleared = dataMod.new({ fs = fs, path = path, id = "M" })
    eq(cleared.get("new"), nil)
    eq(cleared.get("old"), nil)
    eq(T.read(sibling), "unrelated-data")
end)

test("state: competing regular temporary file is preserved on save, failure and retry", function()
    local root = T.tmpdir()
    local path = root .. "state.json"
    local competing = path .. ".tmp"
    local owned = path .. ".tmp.1"
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-state")
    local s = state.load(fs, path)
    s.setProfile("Base", { A = true }, 1)
    s.setActiveProfile("Base")
    T.truthy(s.save())
    local before = T.read(path)
    T.write(competing, "competing-state-temp")
    s.setActiveProfile("Changed")
    s.setProfile("Changed", { A = false }, 2)
    local ok, err = s.save()
    T.truthy(ok, err)
    eq(T.read(competing), "competing-state-temp", "competing temp preserved on success")
    eq(T.read(sibling), "unrelated-state")
    T.falsy(fs.exists(owned), "operation-owned temp cleaned on success")
    eq(state.load(fs, path).activeProfile, "Changed")

    local afterSuccess = T.read(path)
    T.write(competing, "competing-state-temp")
    s.setActiveProfile("Base")
    local fok, ferr
    faults.with({
        open = faults.open(owned, "wb", "close-error", { message = "injected competing state close failure" }),
    }, function()
        fok, ferr = s.save()
    end)
    eq(fok, false)
    T.contains(tostring(ferr), "injected competing state close failure")
    eq(s.dirty, true)
    eq(T.read(path), afterSuccess)
    eq(T.read(competing), "competing-state-temp")
    eq(T.read(sibling), "unrelated-state")
    T.falsy(fs.exists(owned))

    local rok, rerr = s.save()
    T.truthy(rok, rerr)
    eq(s.dirty, false)
    eq(T.read(competing), "competing-state-temp")
    eq(T.read(sibling), "unrelated-state")
    T.falsy(fs.exists(owned))
    eq(state.load(fs, path).activeProfile, "Base")
end)

test("Mod.data: set rejects thrown and nil encoder failures before mutation", function()
    for _, behavior in ipairs({ "nil", "throw" }) do
        local root = T.tmpdir()
        local path = root .. "data.json"
        local data = dataMod.new({ fs = fs, path = path, id = "SetEncFail" })
        T.truthy(data.set("old", 1))
        local before = T.read(path)
        local originalEncode = json.encode
        local expected = "injected Mod.data set encode " .. behavior
        json.encode = function(value)
            if type(value) == "table" and value.bad == "__fail__" then
                if behavior == "nil" then return nil, expected end
                error(expected)
            end
            return originalEncode(value)
        end
        local callOk, setOk, setErr = pcall(function()
            return data.set("bad", { bad = "__fail__" })
        end)
        json.encode = originalEncode
        T.truthy(callOk, "Mod.data.set must surface a returned error, not throw")
        eq(setOk, false)
        T.contains(tostring(setErr), expected)
        eq(data.get("bad"), nil, "rejected value must not be stored")
        eq(data.get("old"), 1)
        eq(T.read(path), before, "rejected set must not write data.json")
        local rok, rerr = data.set("good", { ok = true })
        T.truthy(rok, rerr)
        local fresh = dataMod.new({ fs = fs, path = path, id = "SetEncFail" })
        eq(fresh.get("old"), 1)
        eq(fresh.get("good").ok, true)
        eq(fresh.get("bad"), nil)
    end
end)

test("Mod.data: thrown and nil encoder failures preserve pending data and retry", function()
    for _, behavior in ipairs({ "nil", "throw" }) do
        local root = T.tmpdir()
        local path = root .. "data.json"
        local data = dataMod.new({ fs = fs, path = path, id = "EncFail" })
        T.truthy(data.set("old", 1))
        local before = T.read(path)
        local originalEncode = json.encode
        local expected = "injected Mod.data encode " .. behavior
        json.encode = function(value)
            if type(value) == "table" and value.old == 1 and value.marker == "__fail__" then
                if behavior == "nil" then return nil, expected end
                error(expected)
            end
            return originalEncode(value)
        end
        local ok, err = data.set("marker", "__fail__")
        json.encode = originalEncode
        eq(ok, false)
        T.contains(tostring(err), expected)
        eq(T.read(path), before)
        eq(data.get("marker"), "__fail__")
        eq(data.get("old"), 1)
        local rok, rerr = data.set("marker", "__fail__")
        T.truthy(rok, rerr)
        local fresh = dataMod.new({ fs = fs, path = path, id = "EncFail" })
        eq(fresh.get("marker"), "__fail__")
        eq(fresh.get("old"), 1)
    end
end)

test("Mod.data: failed retire keeps handle stale, rejects writes/flush, and retry preserves pending data", function()
    local root = T.tmpdir()
    local path = root .. "data.json"
    local sibling = root .. "unrelated.txt"
    T.write(sibling, "unrelated-data")
    local queue = {}
    local data, retire = dataMod.new({
        fs = fs, path = path, id = "StaleData",
        schedule = function(ms, fn) queue[#queue + 1] = fn end,
    })
    T.truthy(data.set("old", 1))
    T.truthy(data.flush())
    T.truthy(data.set("pending", 2))
    local before = T.read(path)
    local ok, err
    faults.with({
        open = faults.open(path .. ".tmp", "wb", "close-error", { message = "injected retire flush failure" }),
    }, function()
        ok, err = retire()
    end)
    eq(ok, false); T.contains(tostring(err), "injected retire flush failure")
    local setOk, setErr = data.set("pending", 9)
    eq(setOk, false); T.truthy(type(setErr) == "string" and setErr ~= "")
    local clearOk, clearErr = data.clear()
    eq(clearOk, false); T.truthy(type(clearErr) == "string" and clearErr ~= "")
    local flushOk, flushErr = data.flush()
    eq(flushOk, false); T.truthy(type(flushErr) == "string" and flushErr ~= "")
    eq(data.get("pending"), 2, "cached pending value retained after failed retire")
    eq(data.all().old, 1)
    eq(T.read(path), before, "stale mutations/flush preserve pending disk bytes")
    eq(T.read(sibling), "unrelated-data")
    -- Retry the retire closure flushes the original pending mutation exactly once.
    local retryOk, retryErr = retire()
    T.truthy(retryOk, retryErr)
    eq(json.decode(T.read(path)).pending, 2)
    eq(data.flush(), true, "retired clean flush no-op true")
    local afterSet, afterErr = data.set("after", 3)
    eq(afterSet, false); T.truthy(type(afterErr) == "string" and afterErr ~= "")
    eq(T.read(sibling), "unrelated-data")
end)

test("Mod.data: liveness predicate rejects mutations while cached reads and current writes work", function()
    local root = T.tmpdir()
    local path = root .. "live.json"
    local live = true
    local data = dataMod.new({
        fs = fs, path = path, id = "LiveData",
        schedule = function() end,
        alive = function() return live end,
        inactiveReason = function() return "mod 'LiveData' is not active" end,
    })
    T.truthy(data.set("x", 1))
    live = false
    local setOk, setErr = data.set("x", 2)
    eq(setOk, false); eq(setErr, "mod 'LiveData' is not active")
    local clearOk, clearErr = data.clear()
    eq(clearOk, false); eq(clearErr, "mod 'LiveData' is not active")
    local flushOk, flushErr = data.flush()
    eq(flushOk, false); eq(flushErr, "mod 'LiveData' is not active")
    eq(data.get("x"), 1)
    eq(data.all().x, 1)
    live = true
    T.truthy(data.set("x", 2))
    T.truthy(data.flush())
    eq(json.decode(T.read(path)).x, 2)
end)
