-- Run with: lua tests/run.lua   (from the repo root or anywhere)
local here = (arg and arg[0] or "tests/run.lua"):match("^(.*)[/\\][^/\\]*$") or "."
package.path = here .. "/../loader/PandemoniumLoader/Scripts/?.lua;" .. here .. "/?.lua;" .. package.path

-- The native host publishes PNDM.paths before running main.lua.  Tests use the
-- same table shape with the repository's loader folder as a stand-in.
local repo = here .. "/.."
local loader = repo .. "/loader/PandemoniumLoader"
PNDM = { version = "1.1.0", paths = {
    game_root = repo,
    project = repo .. "/PUKEY_GODDESS_SHOT_TRICK",
    loader = loader .. "/",
    scripts = loader .. "/Scripts/",
    mods = repo .. "/Mods/",
    pak = repo .. "/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/",
    config = loader .. "/config/",
    cache = loader .. "/cache/",
    update = loader .. "/update/",
    crash = loader .. "/crash/",
    dump = loader .. "/dump/",
    savebackup = loader .. "/savebackup/",
    native = loader .. "/native/",
    state = loader .. "/config/state.json",
    native_status = loader .. "/native/status.json",
    native_in_progress = loader .. "/native/in-progress.json",
    offsets = loader .. "/cache/offsets.json",
    fsindex = loader .. "/cache/fsindex.txt",
    log = loader .. "/PandemoniumLoader.log",
    update_settings = loader .. "/update/update.json",
    update_cache = loader .. "/update/update-cache.json",
    update_status = loader .. "/update/update-status.json",
    update_log = loader .. "/update/update.log",
    update_denylist = loader .. "/update/denylist",
    install = loader .. "/install.json",
    perf = loader .. "/perf",
    perf_csv = loader .. "/perf.csv",
    debug = loader .. "/debug",
    no_lua = loader .. "/no-lua",
    no_m3 = loader .. "/no-m3",
    selftest = loader .. "/selftest",
} }

-- Runtime stubs
Key = { F5 = 1, F6 = 2, F7 = 3, A = 4 }

T_ROOT = here .. "/.."
local T = { pass = 0, fail = 0, current = "" }
_G.T = T

function T.test(name, fn)
    T.current = name
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        T.pass = T.pass + 1
        print("  ok   " .. name)
    else
        T.fail = T.fail + 1
        print("  FAIL " .. name .. "\n       " .. tostring(err):gsub("\n", "\n       "))
    end
end

function T.eq(a, b, msg)
    if a ~= b then
        error((msg or "values differ") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2)
    end
end
function T.truthy(v, msg) if not v then error(msg or "expected truthy", 2) end end
function T.falsy(v, msg) if v then error(msg or ("expected falsy, got " .. tostring(v)), 2) end end
function T.contains(s, sub, msg)
    if not tostring(s):find(sub, 1, true) then
        error((msg or "missing substring") .. ": '" .. sub .. "' not in '" .. tostring(s) .. "'", 2)
    end
end

-- temp dir helpers (real files)
local base = os.getenv("PNDM_TEST_TMP") or os.getenv("PGST_TEST_TMP") or "/tmp/pndm_tests"
local counter = 0
function T.tmpdir()
    counter = counter + 1
    local d = string.format("%s/t%d_%d", base, os.time(), counter)
    os.execute("mkdir -p '" .. d .. "'")
    return d .. "/"
end
function T.cleanup() os.execute("rm -rf '" .. base .. "'") end
function T.write(path, data)
    os.execute("mkdir -p '" .. path:match("^(.*)/[^/]*$") .. "'")
    local f = assert(io.open(path, "wb")); f:write(data); f:close()
end
function T.read(path)
    local f = io.open(path, "rb"); if not f then return nil end
    local d = f:read("a"); f:close(); return d
end

local log = require("core.log")
T.logs = {}
log.sink = function(line) T.logs[#T.logs + 1] = line end

local suites = { "test_json", "test_settings", "test_manifest", "test_state", "test_fs", "test_paks", "test_registry", "test_reload", "test_game", "test_compat", "test_api", "test_api_compat", "test_status", "test_debug", "test_hooks", "test_safe", "test_enum", "test_phases", "test_text", "test_dialogue", "test_media", "test_game_drinks_ext", "test_game_cards_ext", "test_rules_fam", "test_game_minigames", "test_souls_economy", "test_world", "test_trophies", "test_route", "test_endings", "test_modes", "test_storage", "test_loader", "test_ui_widgets", "test_input_ownership", "test_main", "test_title_menu", "test_lifecycle", "test_assets", "test_integration", "test_e01_e03", "test_e05_e07", "test_f01", "test_battle", "test_battle_speed", "test_net", "test_bridge", "test_chobi_story", "test_h06", "test_examples", "test_breaker", "test_menu_hooks", "test_external_mods", "test_native_plugins", "test_overlay", "test_api_sweep", "test_public_facades", "test_h31", "test_h59", "test_lua_compat" }
for _, s in ipairs(suites) do
    print(s)
    local ok, err = pcall(require, s)
    if not ok then T.fail = T.fail + 1; print("  FAIL (suite error) " .. tostring(err)) end
end

T.cleanup()
print(string.format("\n%d passed, %d failed", T.pass, T.fail))
os.exit(T.fail == 0 and 0 or 1)
