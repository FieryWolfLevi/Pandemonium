-- Inspect the real per-mod facade without calling game-dependent functions.
-- Output is tab-separated path/kind records; warnings go to stderr.
local repo = arg[1] or "."
package.path = repo .. "/loader/PandemoniumLoader/Scripts/?.lua;" .. package.path
local loader = repo .. "/loader/PandemoniumLoader"
PNDM = { version = "1.1.0", paths = {
    game_root = repo, project = repo, loader = loader .. "/", scripts = loader .. "/Scripts/",
    mods = repo .. "/Mods/", pak = repo .. "/Mods/", config = loader .. "/config/",
    cache = loader .. "/cache/", state = loader .. "/config/state.json",
} }
local log = require("core.log")
local warnings = {}
log.sink = function(line)
    if line:find(" unavailable: ", 1, true) then warnings[#warnings + 1] = line end
end
local fs = require("core.fs")
local record = {
    id = "SurfaceAudit", name = "Surface audit", version = "1", dir = "/tmp/pndm-surface-audit/",
    enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
}
local _, Mod = require("core.modenv").create(record, {
    fs = fs, getSetting = function() return nil end, setSetting = function() return true end,
})
if #warnings > 0 then
    for _, warning in ipairs(warnings) do io.stderr:write(warning, "\n") end
    error("API module initialization produced warnings")
end
assert(type(Mod.game) == "table", "api.game did not initialize")
local function assert_data_only(value, path, seen)
    if type(value) == "function" then error("callable behind a non-string key at " .. path) end
    if type(value) ~= "table" or seen[value] then return end
    local mt = getmetatable(value)
    if type(mt) == "table" and type(mt.__call) == "function" then
        error("callable table behind a non-string key at " .. path)
    end
    seen[value] = true
    for key, child in pairs(value) do
        assert_data_only(child, path .. "[" .. tostring(key) .. "]", seen)
    end
end
local function walk(value, path, ancestors)
    local kind = type(value)
    local mt = kind == "table" and getmetatable(value)
    if kind == "function" or (type(mt) == "table" and type(mt.__call) == "function") then
        io.write(path, "\tcallable\n")
    elseif path ~= "Mod" then
        io.write(path, "\t", kind, "\n")
    end
    if kind ~= "table" then return end
    if ancestors[value] then error("cycle in API at " .. path) end
    ancestors[value] = true
    for key, child in pairs(value) do
        if type(key) == "string" and key:match("^[%a][%w_]*$") then
            walk(child, path .. "." .. key, ancestors)
        else
            assert_data_only(child, path .. "[" .. tostring(key) .. "]", {})
        end
    end
    ancestors[value] = nil
end
walk(Mod, "Mod", {})
