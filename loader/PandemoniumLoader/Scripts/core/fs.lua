-- core.fs: every OS-specific operation lives here.
-- Paths are handled with forward slashes internally; on Windows (and Wine/Proton) they are
-- converted to backslashes only when handed to cmd.exe.
local fs = {}

fs.windows = package.config:sub(1, 1) == "\\"

function fs.norm(p)
    return (tostring(p):gsub("\\", "/"))
end

function fs.native(p)
    p = fs.norm(p)
    if fs.windows then p = p:gsub("/", "\\") end
    return p
end

-- Joins path segments with exactly one '/' between them.
function fs.join(...)
    local out = ""
    for i = 1, select("#", ...) do
        local seg = fs.norm(select(i, ...))
        if out == "" then
            out = seg
        elseif seg ~= "" then
            out = out:gsub("/+$", "") .. "/" .. seg:gsub("^/+", "")
        end
    end
    return out
end

function fs.exists(path)
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

function fs.read(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local data = f:read("a")
    f:close()
    return data
end

function fs.size(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local n = f:seek("end")
    f:close()
    return n
end

-- ---------------------------------------------------------------------------
-- Native fsindex (written by PandemoniumLoader.dll at startup)
--
-- Under Proton every io.popen/os.execute opens a console window.  The DLL
-- writes cache/fsindex.txt in the loader folder with one "D<TAB>rel" or
-- "F<TAB>rel<TAB>size" line per entry (paths relative to GAME_ROOT, forward
-- slashes).  We parse it once and answer directory listings from it.  Paths
-- that are not covered keep using the legacy popen fallback.
-- ---------------------------------------------------------------------------

local loaderPaths = require("core.paths")

local index = {
    loaded = false, available = false,
    path = nil, root = nil,
    dirs = nil, files = nil, roots = nil,
}

-- Override the index location (tests, or a future native Lua host).
-- Call with no arguments (or nil) to return to the default lazy lookup.
function fs.useIndex(indexPath, rootPath)
    index.path = indexPath
    index.root = rootPath
    index.loaded = false
    index.available = false
    index.dirs = nil
    index.files = nil
    index.roots = nil
end

local function splitPath(p)
    local out = {}
    for seg in p:gmatch("[^/]+") do
        if seg ~= "." and seg ~= "" then out[#out + 1] = seg end
    end
    return out
end

local function isAbsolute(p)
    return p:sub(1, 1) == "/" or p:match("^%a:/") ~= nil
end

local function joinComps(comps)
    return table.concat(comps, "/")
end

-- Root as seen from cwd: either an absolute path, or a relative path whose
-- leading ".." components tell us how far below GAME_ROOT cwd is.
local function rootInfo(root)
    local p = fs.norm(root or ""):gsub("/+$", "")
    if isAbsolute(p) then
        return { kind = "abs", path = p }
    end
    local comps = splitPath(p)
    local up = 0
    local i = 1
    while i <= #comps and comps[i] == ".." do
        up = up + 1
        i = i + 1
    end
    local down = {}
    for j = i, #comps do down[#down + 1] = comps[j] end
    return { kind = "up", up = up, down = down }
end

-- Returns:
--   string                        exact GAME_ROOT-relative path
--   { unknown = n, comps = {...} } relative path with n unknown leading
--                                 components (cwd ancestors between root and cwd)
--   nil                           outside GAME_ROOT / not mappable
local function indexRelative(path)
    if not index.root then return nil end
    local q = fs.norm(path):gsub("/+$", "")
    local root = fs.norm(index.root)
    local rootIsAbs = isAbsolute(root)
    root = root:gsub("/+$", "")

    if isAbsolute(q) then
        if not rootIsAbs then return nil end
        if q == root then return "" end
        if q:sub(1, #root + 1) == root .. "/" then
            return q:sub(#root + 2)
        end
        return nil
    end
    if rootIsAbs then return nil end

    local info = rootInfo(root)
    local stack = {}
    for _ = 1, info.up do stack[#stack + 1] = false end -- unknown cwd ancestors
    for _, seg in ipairs(info.down) do stack[#stack + 1] = seg end

    for _, seg in ipairs(splitPath(q)) do
        if seg == ".." then
            if #stack == 0 then return nil end -- escaped above GAME_ROOT
            stack[#stack] = nil
        else
            stack[#stack + 1] = seg
        end
    end

    local unknown = 0
    while unknown < #stack and stack[unknown + 1] == false do
        unknown = unknown + 1
    end
    local comps = {}
    for i = unknown + 1, #stack do comps[#comps + 1] = stack[i] end
    return { unknown = unknown, comps = comps }
end

local function loadIndex()
    if index.loaded then return index.available end
    index.loaded = true
    index.path = index.path or loaderPaths.get("fsindex")
    index.root = index.root or loaderPaths.get("game_root")

    local f = io.open(index.path, "rb")
    if not f then return false end
    local data = f:read("a") or ""
    f:close()

    local dirs, files = {}, {}
    local function addParents(rel)
        local pos = 1
        while true do
            local slash = rel:find("/", pos, true)
            if not slash then break end
            dirs[rel:sub(1, slash - 1)] = true
            pos = slash + 1
        end
    end
    for line in data:gmatch("[^\r\n]+") do
        local kind, rest = line:match("^(%a)\t(.*)$")
        if kind == "D" and rest ~= "" then
            dirs[rest] = true
            addParents(rest)
        elseif kind == "F" and rest ~= "" then
            local rel, size = rest:match("^(.-)\t(%d+)$")
            rel = rel or rest
            files[rel] = tonumber(size) or 0
            addParents(rel)
        end
    end
    index.dirs, index.files = dirs, files
    index.roots = nil
    index.available = true
    return true
end

-- Find the exact indexed directory for a requested path.  When cwd ancestors
-- are still part of the path (e.g. "../../Content/Paks/~mods" keeps the project
-- folder unknown), match the known suffix against indexed directories.
local function resolveIndexDir(path)
    local rel = indexRelative(path)
    if type(rel) == "string" then return rel end
    if type(rel) ~= "table" then return nil end
    if rel.unknown == 0 then return joinComps(rel.comps) end
    if not index.dirs then return nil end

    local found
    for dir in pairs(index.dirs) do
        local parts = splitPath(dir)
        if #parts == rel.unknown + #rel.comps then
            local match = true
            for i = 1, #rel.comps do
                if parts[rel.unknown + i] ~= rel.comps[i] then match = false; break end
            end
            if match then
                if found and found ~= dir then return nil end -- ambiguous
                found = dir
            end
        end
    end
    return found
end

local function childName(entry, prefix)
    if prefix == "" then return entry end
    if entry:sub(1, #prefix) ~= prefix then return nil end
    return entry:sub(#prefix + 1)
end

-- Roots whose complete contents the native index is authoritative for.
-- `Mods` covers the mod id plus the depth the native walker records
-- (`MAX_MOD_DEPTH` = 3 folders below each mod); `~mods` is flat.
local MODS_ROOT = "Mods"
local MAX_MOD_COVER_DEPTH = 4

local function coveredRoots()
    if not index.dirs then return nil end
    if index.roots then return index.roots end
    local roots = {}
    for dir in pairs(index.dirs) do
        local parts = splitPath(dir)
        if #parts == 1 and parts[1] == MODS_ROOT then
            roots[#roots + 1] = parts
        elseif parts[#parts] == "~mods" then
            roots[#roots + 1] = parts
        end
    end
    index.roots = roots
    return roots
end

local function relTable(rel)
    if type(rel) == "string" then
        return { unknown = 0, comps = splitPath(rel) }
    elseif type(rel) == "table" then
        return rel
    end
    return nil
end

local function underRoot(info, rootParts)
    local unknown = info.unknown or 0
    local comps = info.comps or {}
    local rootLen = #rootParts
    -- The first `unknown` components are cwd ancestors we cannot see; the
    -- rest of the root must line up with the known suffix.
    if rootLen <= unknown or rootLen > unknown + #comps then
        return false
    end
    for i = 1, rootLen - unknown do
        if rootParts[unknown + i] ~= comps[i] then return false end
    end
    if rootParts[1] == MODS_ROOT then
        local depth = unknown + #comps - rootLen
        if depth > MAX_MOD_COVER_DEPTH then return false end
    end
    return true
end

-- True when the native index is authoritative for `path`, even if the
-- directory is absent from it.  Paths below a covered root must be answered
-- from the index (empty when absent) instead of spawning `cmd.exe`.
local function indexCovers(path)
    local info = relTable(indexRelative(path))
    if not info then return false end
    local roots = coveredRoots()
    if not roots then return false end
    for _, root in ipairs(roots) do
        if underRoot(info, root) then return true end
    end
    return false
end

local function indexList(path, wantDirs)
    if not loadIndex() then return nil end
    local rel = resolveIndexDir(path)
    local covered = indexCovers(path)
    if rel == nil then
        return covered and {} or nil
    end

    local prefix = rel == "" and "" or rel .. "/"
    if rel ~= "" and not index.dirs[rel] then
        -- Older indexes may not carry the directory marker itself.
        local hasChildren = false
        for dir in pairs(index.dirs) do
            if dir:sub(1, #prefix) == prefix then hasChildren = true; break end
        end
        if not hasChildren then
            for file in pairs(index.files) do
                if file:sub(1, #prefix) == prefix then hasChildren = true; break end
            end
        end
        if not hasChildren then
            return covered and {} or nil
        end
    end

    local names = {}
    local source = wantDirs and index.dirs or index.files
    for entry in pairs(source) do
        local name = childName(entry, prefix)
        if name and name ~= "" and not name:find("/", 1, true) then
            names[#names + 1] = name
        end
    end
    table.sort(names)
    return names
end

local function indexFileRel(path)
    local rel = indexRelative(path)
    if type(rel) == "string" then return rel end
    if type(rel) == "table" and rel.unknown == 0 then return joinComps(rel.comps) end
    return nil
end

local function indexAddParents(rel)
    local pos = 1
    while true do
        local slash = rel:find("/", pos, true)
        if not slash then break end
        index.dirs[rel:sub(1, slash - 1)] = true
        pos = slash + 1
    end
end

local function indexAddFile(path, size)
    if not index.available then return end
    local rel = indexFileRel(path)
    if not rel or rel == "" then return end
    index.files[rel] = size or 0
    indexAddParents(rel)
    index.roots = nil
end

local function indexAddDir(path)
    if not index.available then return end
    local rel = indexRelative(path)
    if type(rel) ~= "string" or rel == "" then return end
    index.dirs[rel] = true
    indexAddParents(rel)
    index.roots = nil
end

-- ---------------------------------------------------------------------------
-- Legacy process-based operations (fallback when the index is unavailable).
-- ---------------------------------------------------------------------------

function fs.remove(path)
    local ok, err = os.remove(path)
    if ok and index.available then
        local rel = indexFileRel(path)
        if rel then index.files[rel] = nil end
    end
    return ok, err
end

-- Moves tmp over dst. Windows refuses to rename over an existing file, so the old dst is
-- parked as dst..".old" first and put back if the second rename fails: dst is never lost.
local function replaceFile(tmp, dst)
    if os.rename(tmp, dst) then return true end
    local old = dst .. ".old"
    os.remove(old)
    local parked = os.rename(dst, old)
    local ok, err = os.rename(tmp, dst)
    if not ok then
        if parked then os.rename(old, dst) end
        return false, err
    end
    if parked then os.remove(old) end
    return true
end

-- Writes data to path (via a temp file so a crash cannot leave half a file behind).
function fs.write(path, data)
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then
        -- maybe the temp name is the problem; try writing directly
        f, err = io.open(path, "wb")
        if not f then return false, err end
        f:write(data)
        f:close()
        indexAddFile(path, #data)
        return true
    end
    local ok, werr = f:write(data)
    f:close()
    if not ok then os.remove(tmp); return false, werr end
    local rok, rerr = replaceFile(tmp, path)
    if not rok then
        os.remove(tmp)
        local g = io.open(path, "wb")
        if not g then return false, rerr end
        g:write(data)
        g:close()
    end
    indexAddFile(path, #data)
    return true
end

local function pump(inp, out)
    while true do
        local chunk = inp:read(1024 * 1024)
        if not chunk then return true end
        local wok, werr = out:write(chunk)
        if not wok then return false, werr end
    end
end

-- Chunked binary copy through a temp file (falls back to writing dst directly, like fs.write,
-- when the temp file cannot be created or moved into place). Returns true or false, err.
function fs.copy(src, dst)
    local inp, err = io.open(src, "rb")
    if not inp then return false, err end
    local tmp = dst .. ".tmp"
    local out = io.open(tmp, "wb")
    local ok, cerr, viaTmp = true, nil, false
    if out then
        ok, cerr = pump(inp, out)
        out:close()
        if ok then
            local rok = replaceFile(tmp, dst)
            if rok then viaTmp = true else os.remove(tmp) end
        else
            os.remove(tmp)
        end
    end
    if not viaTmp and ok then
        -- direct write fallback; re-read the source from the start
        inp:seek("set", 0)
        local d, derr = io.open(dst, "wb")
        if not d then inp:close(); return false, derr end
        ok, cerr = pump(inp, d)
        d:close()
        if not ok then os.remove(dst) end
    end
    inp:close()
    if not ok then return false, cerr end
    indexAddFile(dst, fs.size(dst) or 0)
    return true
end

-- True if the directory exists and is writable (probed by creating a file).
function fs.isDir(path)
    local probe = fs.join(path, ".pndm_probe")
    local f = io.open(probe, "wb")
    if not f then return false end
    f:close()
    os.remove(probe)
    return true
end

local function safePath(path)
    return not tostring(path):find('["\r\n%%]')
end

function fs.mkdirs(path)
    if fs.isDir(path) then
        indexAddDir(path)
        return true
    end
    if not safePath(path) then return false, "unsafe path" end
    local p = fs.native((fs.norm(path):gsub("/+$", "")))
    local cmd
    if fs.windows then
        cmd = 'mkdir "' .. p .. '" >nul 2>nul'
    else
        cmd = "mkdir -p '" .. p:gsub("'", "'\\''") .. "' 2>/dev/null"
    end
    pcall(os.execute, cmd)
    if fs.isDir(path) then
        indexAddDir(path)
        return true
    end
    return false, "could not create directory " .. path
end

local function popenLines(cmd)
    local ok, h = pcall(io.popen, cmd, "r")
    if not ok or not h then return nil, "io.popen unavailable" end
    local out = h:read("a") or ""
    pcall(h.close, h)
    local names = {}
    for line in out:gmatch("[^\r\n]+") do
        if line ~= "." and line ~= ".." then names[#names + 1] = line end
    end
    table.sort(names)
    return names
end

local function nativeListDir(path)
    local pndm = rawget(_G, "PNDM")
    if type(pndm) ~= "table" or type(pndm.listDir) ~= "function" then return nil end
    local ok, dirs, files = pcall(pndm.listDir, path)
    if not ok or type(dirs) ~= "table" or type(files) ~= "table" then return nil end
    return dirs, files
end

local function list(path, wantDirs)
    if not safePath(path) then return nil, "unsafe path" end
    local dirs, files = nativeListDir(path)
    if dirs ~= nil then
        return wantDirs and dirs or files
    end
    local p = fs.native((fs.norm(path):gsub("/+$", "")))
    local cmd
    if fs.windows then
        cmd = 'dir /b /a:' .. (wantDirs and "d" or "-d") .. ' "' .. p .. '" 2>nul'
    else
        local q = p:gsub("'", "'\\''")
        cmd = "find '" .. q .. "' -mindepth 1 -maxdepth 1 -type " .. (wantDirs and "d" or "f")
            .. " -printf '%f\\n' 2>/dev/null"
    end
    return popenLines(cmd)
end

local liveListing = false
local liveCache = nil

local function cacheKey(path)
    return (fs.norm(path):gsub("/+$", ""))
end

function fs.setLiveListing(v)
    liveListing = v == true
    liveCache = liveListing and { dirs = {}, files = {} } or nil
end

function fs.cacheLiveDirs(path, dirs)
    if not liveCache or type(dirs) ~= "table" then return end
    local copy = {}
    for i = 1, #dirs do copy[i] = dirs[i] end
    liveCache.dirs[cacheKey(path)] = copy
end

-- Fast native scan for reload validation when the host exposes PNDM.scanReloadFiles.
function fs.scanReloadFiles(dir, script)
    local pndm = rawget(_G, "PNDM")
    if type(pndm) ~= "table" or type(pndm.scanReloadFiles) ~= "function" then return nil end
    local ok, res = pcall(pndm.scanReloadFiles, dir, script or "")
    if ok and type(res) == "table" then return res end
    return nil
end

-- Fast native directory existence check (returns true, false, or nil if unknown without shelling out).
function fs.dirExists(path)
    local pndm = rawget(_G, "PNDM")
    if type(pndm) ~= "table" then return nil end
    if type(pndm.listDir) == "function" then
        local ok, dirs = pcall(pndm.listDir, path)
        return ok and type(dirs) == "table"
    end
    if type(pndm.scanReloadFiles) == "function" then
        local ok, res = pcall(pndm.scanReloadFiles, path, "")
        return ok and type(res) == "table"
    end
    return nil
end

local function listIndexed(path, wantDirs)
    if not liveListing then
        local names = indexList(path, wantDirs)
        if names then return names end
    elseif liveCache then
        local bucket = wantDirs and liveCache.dirs or liveCache.files
        local key = cacheKey(path)
        local cached = bucket[key]
        if cached ~= nil then
            local copy = {}
            for i = 1, #cached do copy[i] = cached[i] end
            return copy
        end
        local res, err = list(path, wantDirs)
        if type(res) == "table" then
            local copy = {}
            for i = 1, #res do copy[i] = res[i] end
            bucket[key] = copy
        end
        return res, err
    end
    return list(path, wantDirs)
end

-- Names of sub-directories, or nil, err when listing is impossible.
function fs.listDirs(path) return listIndexed(path, true) end
-- Names of regular files, or nil, err.
function fs.listFiles(path) return listIndexed(path, false) end

return fs
