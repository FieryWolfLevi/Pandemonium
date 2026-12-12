-- core.gameversion: detecting the game's version. Pure parsers + a tiny holder.
-- Primary source: the title screen's Version TextBlock ("Ver.1.0.0"). Fallback: Steam appmanifest build id.
local semver = require("core.semver")

local M = {}
M.STEAM_MANIFEST = "../../../../../appmanifest_4150720.acf" -- from Binaries/Win64 (the Lua working dir)

-- "Ver.1.0.0" / "Ver 1.0.3" / "v1.2" -> "1.0.0" (normalized to three parts) or nil.
function M.parseTitleText(text)
    if type(text) ~= "string" then return nil end
    local v = text:match("[Vv]er%.?%s*v?(%d+[%.%d]*)") or text:match("^%s*[Vv](%d+[%.%d]*)")
    v = v and semver.parse(v)
    return v and semver.format(v) or nil
end

-- Steam appmanifest (Valve KeyValues text): returns the "buildid" value as a string, or nil.
function M.parseAcf(text)
    if type(text) ~= "string" then return nil end
    return text:match('"buildid"%s+"(%d+)"')
end

-- Reads the Steam build id through fs (an object with .read). Returns string or nil.
function M.readSteamBuild(fs, path)
    local ok, text = pcall(fs.read, path or M.STEAM_MANIFEST)
    if not ok then return nil end
    return M.parseAcf(text)
end

-- Reads WB_Title_C.Version:GetText() from a widget. Returns normalized version or nil. Never throws.
function M.readTitleWidget(widget)
    local ok, text = pcall(function()
        local tb = widget.Version
        local t = tb:GetText()
        return type(t) == "string" and t or t:ToString()
    end)
    if not ok then return nil end
    return M.parseTitleText(text)
end

-- Compares a mod's tested game version to the running one. Returns nil (fine/unknown) or a warning text.
function M.compareWarning(tested, running)
    local t, r = semver.parse(tested), semver.parse(running)
    if not t or not r then return nil end
    local c = semver.compare(r, t)
    if c > 0 then
        return string.format("tested on game %s, you have %s - may break", semver.format(t), semver.format(r))
    elseif c < 0 then
        return string.format("tested on game %s, you have older %s - may not work", semver.format(t), semver.format(r))
    end
    return nil
end

return M
