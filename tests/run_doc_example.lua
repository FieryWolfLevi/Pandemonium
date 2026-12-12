-- Execute a documentation example in the same mod API environment used by tests.
local root = arg[1]
if not root then error("usage: lua tests/run_doc_example.lua <example.lua>") end
local repo = arg[0]:match("^(.*)/tests/run_doc_example%.lua$") or "."
package.path = repo .. "/loader/PandemoniumLoader/Scripts/?.lua;"
    .. repo .. "/tests/?.lua;" .. package.path

local loader = repo .. "/loader/PandemoniumLoader"
PNDM = { version = "1.1.0", paths = {
    game_root = repo, project = repo, loader = loader .. "/", scripts = loader .. "/Scripts/",
    mods = repo .. "/Mods/", pak = repo .. "/Mods/", config = loader .. "/config/",
    cache = loader .. "/cache/", state = loader .. "/config/state.json",
} }

local modenv = require("core.modenv")
local fs = require("core.fs")
local record = {
    id = "DocExample", name = "Doc example", version = "1", dir = "/tmp/pndm-doc-example/",
    enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
}
local _, Mod = modenv.create(record, {
    fs = fs,
    getSetting = function() return nil end,
    setSetting = function() return true end,
})

local env = setmetatable({ Mod = Mod }, { __index = _G })
local registerTitle = Mod.onTitleScreen
assert(loadfile(root, "t", env))()
assert(Mod.onTitleScreen == registerTitle, "Use Mod.onTitleScreen(fn) to register a callback")
