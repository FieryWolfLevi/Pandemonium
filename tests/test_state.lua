local state = require("core.state")
local fs = require("core.fs")
local test, eq = T.test, T.eq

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
