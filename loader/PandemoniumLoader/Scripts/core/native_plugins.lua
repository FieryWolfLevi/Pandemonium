-- core.native_plugins: read-only view of explicit per-mod native entries (H49).
--
-- Qualification, mapping and durable last-startup results belong to the native
-- loader (`pndm_common::native`).  Lua never loads, unloads or hot-swaps a DLL;
-- it only displays metadata/status and stores the user's explicit enablement
-- toggle (default off) in `config/state.json` `nativeEnabled`.
local json = require("core.json")

local M = {}

M.SCHEMA = 1
M.OWNER = "PandemoniumLoader (sole Win64 version.dll proxy owner)"
M.TRUST = "Native DLL code runs in the game process with the same rights as the game; it is not Lua-isolated or sandboxed."
M.MAX_STATUS_BYTES = 512 * 1024

local cache_path, cache_value, cache_present = nil, nil, false

local function paths()
    local pndm = rawget(_G, "PNDM")
    return type(pndm) == "table" and type(pndm.paths) == "table" and pndm.paths or {}
end

local function statusPath()
    local p = paths()
    if type(p.native_status) == "string" and p.native_status ~= "" then return p.native_status end
    if type(p.native) == "string" and p.native ~= "" then return p.native .. "status.json" end
    return nil
end

function M.reset()
    cache_path, cache_value, cache_present = nil, nil, false
end

-- Reads the durable loader status written before Lua starts.  Missing status
-- is ordinary absence (no native startup has run yet), never a loaded claim.
function M.status()
    local path = statusPath()
    if not path then return nil end
    if cache_present and cache_path == path then return cache_value end
    cache_path, cache_value, cache_present = path, nil, true
    local ok, f = pcall(io.open, path, "rb")
    if not ok or not f then return nil end
    local rok, data = pcall(f.read, f, M.MAX_STATUS_BYTES + 1)
    pcall(f.close, f)
    if not rok or type(data) ~= "string" or #data > M.MAX_STATUS_BYTES then return nil end
    local decoded = json.decode(data)
    if type(decoded) ~= "table" or getmetatable(decoded) ~= nil then return nil end
    if decoded.schema ~= M.SCHEMA or type(decoded.entries) ~= "table" then return nil end
    cache_value = decoded
    return decoded
end

local function sameList(a, b)
    a = type(a) == "table" and a or {}
    b = type(b) == "table" and b or {}
    if #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end

local function findEntry(status, id)
    if not status then return nil end
    for _, entry in ipairs(status.entries or {}) do
        if type(entry) == "table" and entry.id == id then return entry end
    end
    return nil
end

-- Describe one mod's native entry for the Mods panel and restart calculations.
-- `nativeEnabled` is the user's persisted toggle (default false).  Returns nil
-- when the mod has no nativeEntry metadata.
function M.describe(id, meta, nativeEnabled, modEnabled)
    if type(meta) ~= "table" or type(meta.path) ~= "string" then return nil end
    local status = M.status()
    local last = findEntry(status, id)
    local requested = nativeEnabled == true and modEnabled ~= false
    local lastPhase = last and tostring(last.phase or "") or "not_run"
    local lastReason = last and tostring(last.reason or "") or "no startup result recorded yet"
    local restartRequired = false
    if last then
        local sameEntry = last.path == meta.path and last.sha256 == meta.sha256
            and last.role == meta.role and last.requested == requested
            and tostring(last.architecture or "") == tostring(meta.architecture or "")
            and sameList(last.settings, meta.settings)
            and tostring(last.game_build_sha256 or "") == tostring(meta.gameBuildSha256 or "")
        if not sameEntry then
            restartRequired = true
        elseif requested and lastPhase ~= "loaded" then
            -- Retrying a blocked/failed/bypassed entry requires a restart.
            restartRequired = true
        elseif not requested and last.requested == true then
            restartRequired = true
        end
    elseif requested then
        restartRequired = true
    end
    local blocked = last and (last.phase == "blocked" or last.phase == "failed") and true or false
    return {
        owner = M.OWNER,
        path = meta.path,
        sha256 = meta.sha256 or "",
        architecture = meta.architecture or "",
        role = meta.role or "",
        settings = meta.settings or {},
        enabled = nativeEnabled == true,
        requested = requested,
        restartRequired = restartRequired,
        lastStartup = status and last or nil,
        lastPhase = lastPhase,
        lastReason = lastReason,
        blocked = blocked,
        blockedReason = blocked and lastReason or nil,
        bypassed = status and status.bypassed == true or false,
        bypassReason = status and status.bypass_reason or nil,
        trust = M.TRUST,
    }
end

return M
