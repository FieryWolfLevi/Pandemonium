-- core.fs: every OS-specific operation lives here.
-- Paths are handled with forward slashes internally; on Windows (and Wine/Proton) they are
-- converted to backslashes only when handed to cmd.exe.
local fs = {}

fs.windows = package.config:sub(1, 1) == "\\"
-- Test seam: force the Windows rename-over-existing fallback on disposable POSIX fixtures.
fs.windowsReplace = fs.windows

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

local function errText(err)
    if err == nil then return "unknown error" end
    return tostring(err)
end

local function opError(op, stage, path, err)
    return string.format("%s: %s '%s' failed: %s", op, stage, tostring(path), errText(err))
end

local function openChecked(path, mode, op, stage)
    local ok, f, err = pcall(io.open, path, mode)
    if not ok then return nil, opError(op, stage .. " open", path, f) end
    if not f then return nil, opError(op, stage .. " open", path, err) end
    return f
end

local function writeChecked(f, data, op, stage, path)
    local ok, res, err = pcall(f.write, f, data)
    if not ok then return false, opError(op, stage .. " write", path, res) end
    if not res then return false, opError(op, stage .. " write", path, err) end
    return true
end

local function flushChecked(f, op, stage, path)
    if type(f.flush) ~= "function" then return true end
    local ok, res, err = pcall(f.flush, f)
    if not ok then return false, opError(op, stage .. " flush", path, res) end
    if not res then return false, opError(op, stage .. " flush", path, err) end
    return true
end

local function closeChecked(f, op, stage, path)
    local ok, res, err = pcall(f.close, f)
    if not ok then return false, opError(op, stage .. " close", path, res) end
    if not res then return false, opError(op, stage .. " close", path, err) end
    return true
end

local function closeQuiet(f)
    if f ~= nil and type(f.close) == "function" then pcall(f.close, f) end
end

local function safeRemove(path)
    local ok, res, err = pcall(os.remove, path)
    if not ok then return false, errText(res) end
    if res then return true end
    return false, errText(err)
end

local function renameChecked(from, to, op)
    local ok, res, err = pcall(os.rename, from, to)
    if not ok then return false, opError(op, "rename", to, res) end
    if not res then return false, opError(op, "rename", to, err) end
    return true
end

-- Returns "absent" only when ENOENT proves absence, "file" or "directory" when
-- the path can be classified, and "unknown" when presence/type cannot be proven.
local function probePath(path)
    local target = fs.norm(path)
    if target ~= "/" and not target:match("^%a:/$") then
        target = target:gsub("/+$", "")
    end
    local ok, f, err, code = pcall(io.open, target, "rb")
    if not ok then
        return "unknown", "open threw: " .. tostring(f)
    end
    if f then
        -- Check read(0) before seek("end"): on ext4/Linux, lseek(dir_fd, 0, SEEK_END)
        -- returns a numeric offset (e.g. LLONG_MAX or 4096) instead of failing, and
        -- seeking a directory fd first can make a subsequent read return EINVAL instead of EISDIR.
        local readOk, data, rerr, rcode = pcall(f.read, f, 0)
        if not readOk then
            closeQuiet(f)
            return "unknown", "existing path is unreadable or unclassifiable: " .. errText(data)
        end
        if data == nil and (rcode == 21 or tostring(rerr or ""):lower():find("is a directory", 1, true)) then
            closeQuiet(f)
            return "directory", nil
        end
        if data == nil and (rerr ~= nil or rcode ~= nil) then
            closeQuiet(f)
            return "unknown", "existing path is unreadable or unclassifiable: " .. errText(rerr)
        end
        local seekOk, pos, serr = pcall(f.seek, f, "end")
        closeQuiet(f)
        if seekOk and type(pos) == "number" then
            return "file", nil
        end
        return "unknown", "existing path is unreadable or unclassifiable: " .. errText(serr or (not seekOk and pos))
    end
    if code == 2 then
        return "absent", nil
    end
    if code == nil then
        return "unknown", "presence probe failed without errno: " .. errText(err)
    end
    -- Existing but unreadable (for example write-only) or a directory whose open/read was refused.
    return "unknown", "existing path is unreadable or unclassifiable: " .. errText(err)
end

function fs.exists(path)
    -- Conservative boolean: only proven absence returns false. Thrown or errno-less
    -- probes are treated as existing so callers never authorize overwrite/fallback.
    return probePath(path) ~= "absent"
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
-- `Mods` covers the mod id plus the depth the native walker lists. The native
-- walker records directory markers up to MAX_MOD_DEPTH (3) below each mod, so
-- it has only *listed* directories up to 3 levels below `Mods` (for example
-- `Mods/MyMod/replace/Content`). A directory at depth 4 or deeper may carry a
-- marker but its children were never read; treating it as authoritative would
-- hide deeper files such as `replace/Content/Bacchus/Audio/Voice/KEY.ogg`.
-- `~mods` is flat.
local MODS_ROOT = "Mods"
local MAX_MOD_COVER_DEPTH = 3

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
    -- An index marker at the depth limit may exist without its children being
    -- recorded. Only answer from the index when this path is fully covered;
    -- otherwise fall back to the native/legacy real listing.
    if not covered then return nil end
    if rel == nil then return {} end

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
    local ok, res, err = pcall(os.remove, path)
    if not ok then return false, errText(res) end
    if not res then return false, errText(err) end
    if index.available then
        local rel = indexFileRel(path)
        if rel then index.files[rel] = nil end
    end
    return true
end

local function backupPath(dst)
    local base = dst .. ".old"
    local state, detail = probePath(base)
    if state == "absent" then return base end
    if state == "unknown" then return nil, detail end
    for i = 1, 1000 do
        local candidate = base .. "." .. i
        local cstate, cdetail = probePath(candidate)
        if cstate == "absent" then return candidate end
        if cstate == "unknown" then return nil, cdetail end
    end
    return nil, "all backup names are occupied"
end

-- Moves tmp over dst. On Windows an existing destination blocks os.rename, so it is
-- parked under a fresh operation-owned backup name (never deleting an unrelated
-- dst..".old") and restored if installing tmp fails. On other systems a failed
-- rename is a real replacement error: keep the destination untouched.
local function replaceFile(tmp, dst, op)
    local ok, err = renameChecked(tmp, dst, op)
    if ok then return true end
    local firstErr = err
    if not (fs.windows or fs.windowsReplace) then return false, firstErr end
    local dstState, dstDetail = probePath(dst)
    if dstState == "directory" then
        return false, firstErr .. "; destination is a directory: '" .. dst .. "'"
    end
    if dstState ~= "file" then
        if dstState == "unknown" then
            return false, firstErr .. "; destination presence could not be established: " .. errText(dstDetail)
        end
        return false, firstErr
    end
    local backup, berr = backupPath(dst)
    if not backup then
        return false, firstErr .. "; could not allocate a backup path for '" .. dst .. "': " .. errText(berr)
    end
    local parked, perr = renameChecked(dst, backup, op)
    if not parked then
        return false, firstErr .. "; could not park previous file '" .. dst .. "': " .. perr
    end
    local ok2, err2 = renameChecked(tmp, dst, op)
    if not ok2 then
        local restored, rerr = renameChecked(backup, dst, op)
        if restored then return false, err2 end
        return false, err2 .. "; previous file remains at '" .. backup .. "' but restore failed: " .. rerr
    end
    safeRemove(backup)
    return true
end

-- Chooses a temporary path owned by this operation. Existing regular files and
-- directories at competing temp names are unrelated data and are skipped. A
-- blocking directory at dst..".tmp" retains its legacy open/fallback behavior.
-- Write-only/unclassifiable temps and unknown presence probes fail closed.
local function tempPath(dst)
    local base = dst .. ".tmp"
    local state, detail = probePath(base)
    if state == "absent" or state == "directory" then return base, nil end
    if state == "unknown" then return nil, detail end
    for i = 1, 1000 do
        local candidate = base .. "." .. i
        local cstate, cdetail = probePath(candidate)
        if cstate == "absent" then return candidate, nil end
        if cstate == "unknown" then return nil, cdetail end
    end
    return nil, "all temporary names are occupied"
end

-- Writes data to path via a temporary file. A write, flush, close or replacement
-- failure preserves the previous destination; direct writing is only safe when the
-- destination is proven absent (for example when a competing temp path blocks).
function fs.write(path, data)
    local tmp, tdetail = tempPath(path)
    if not tmp then
        return false, "fs.write: cannot verify temporary path for '" .. tostring(path) .. "': " .. errText(tdetail)
    end
    local f, oerr = openChecked(tmp, "wb", "fs.write", "temporary")
    if not f then
        local dstState, dstDetail = probePath(path)
        if dstState ~= "absent" then
            local why = oerr .. " (existing destination preserved)"
            if dstState == "unknown" then
                why = oerr .. " (destination presence could not be established: " .. errText(dstDetail) .. ")"
            end
            return false, why
        end
        local g, derr = openChecked(path, "wb", "fs.write", "fallback")
        if not g then return false, derr end
        local ok, err = writeChecked(g, data, "fs.write", "fallback", path)
        if ok then ok, err = flushChecked(g, "fs.write", "fallback", path) end
        if ok then ok, err = closeChecked(g, "fs.write", "fallback", path) else closeQuiet(g) end
        if not ok then
            safeRemove(path)
            return false, err
        end
        indexAddFile(path, #data)
        return true
    end
    local ok, err = writeChecked(f, data, "fs.write", "temporary", tmp)
    if ok then
        ok, err = flushChecked(f, "fs.write", "temporary", tmp)
    end
    if ok then
        ok, err = closeChecked(f, "fs.write", "temporary", tmp)
    else
        closeQuiet(f)
    end
    if not ok then
        safeRemove(tmp)
        return false, err
    end
    local rok, rerr = replaceFile(tmp, path, "fs.write")
    if not rok then
        safeRemove(tmp)
        return false, rerr
    end
    indexAddFile(path, #data)
    return true
end

local function pump(inp, out, op, srcPath, outPath, stage)
    while true do
        local rok, chunk, rerr = pcall(inp.read, inp, 1024 * 1024)
        if not rok then return false, opError(op, stage .. " read", srcPath, chunk) end
        if not chunk then
            if rerr then return false, opError(op, stage .. " read", srcPath, rerr) end
            return true
        end
        local wok, res, werr = pcall(out.write, out, chunk)
        if not wok then return false, opError(op, stage .. " write", outPath, res) end
        if not res then return false, opError(op, stage .. " write", outPath, werr) end
    end
end

-- Chunked binary copy through a temp file. Any read, write, flush, close or
-- replacement failure preserves an existing destination. A direct fallback is used
-- only when the temp file cannot be created and the destination is missing.
function fs.copy(src, dst)
    local inp, oerr = openChecked(src, "rb", "fs.copy", "source")
    if not inp then return false, oerr end
    local tmp, tdetail = tempPath(dst)
    if not tmp then
        closeQuiet(inp)
        return false, "fs.copy: cannot verify temporary path for '" .. tostring(dst) .. "': " .. errText(tdetail)
    end
    local out, terr = openChecked(tmp, "wb", "fs.copy", "temporary")
    if out then
        local ok, err = pump(inp, out, "fs.copy", src, tmp, "temporary")
        if ok then ok, err = flushChecked(out, "fs.copy", "temporary", tmp) end
        if ok then ok, err = closeChecked(out, "fs.copy", "temporary", tmp) else closeQuiet(out) end
        if ok then
            local rok, rerr = replaceFile(tmp, dst, "fs.copy")
            if rok then
                closeQuiet(inp)
                indexAddFile(dst, fs.size(dst) or 0)
                return true
            end
            ok, err = false, rerr
        end
        safeRemove(tmp)
        closeQuiet(inp)
        return false, err
    end
    closeQuiet(inp)
    local dstState, dstDetail = probePath(dst)
    if dstState ~= "absent" then
        if dstState == "unknown" then
            return false, terr .. " (destination presence could not be established: " .. errText(dstDetail) .. ")"
        end
        return false, terr .. " (existing destination preserved)"
    end
    local src2, serr = openChecked(src, "rb", "fs.copy", "source")
    if not src2 then return false, serr end
    local out2, derr = openChecked(dst, "wb", "fs.copy", "fallback")
    if not out2 then
        closeQuiet(src2)
        return false, derr
    end
    local ok, err = pump(src2, out2, "fs.copy", src, dst, "fallback")
    if ok then ok, err = flushChecked(out2, "fs.copy", "fallback", dst) end
    if ok then ok, err = closeChecked(out2, "fs.copy", "fallback", dst) else closeQuiet(out2) end
    closeQuiet(src2)
    if not ok then
        safeRemove(dst)
        return false, err
    end
    indexAddFile(dst, fs.size(dst) or 0)
    return true
end

-- True if the path is a directory. Read-only classification is tried first, so
-- POSIX operations do not create any probe. On Windows where reading a directory
-- open is refused, use the native listing host when available; otherwise use an
-- operation-owned unique writable marker and never touch an existing .pndm_probe.
function fs.isDir(path)
    local state = probePath(path)
    if state == "directory" then return true end
    if state == "file" or state == "absent" then return false end
    if type(fs.dirExists) == "function" then
        local ok, res = pcall(fs.dirExists, path)
        if ok and res == true then return true end
    end
    local base = fs.join(path, ".pndm_probe")
    local baseState = probePath(base)
    local probe = nil
    if baseState == "absent" then
        probe = base
    else
        for i = 1, 1000 do
            local candidate = base .. "." .. i
            local cstate = probePath(candidate)
            if cstate == "absent" then probe = candidate; break end
            if cstate == "unknown" then break end
        end
    end
    if not probe then return false end
    local ok, f = pcall(io.open, probe, "wb")
    if not ok or not f then return false end
    local closed = pcall(f.close, f)
    pcall(os.remove, probe)
    return closed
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
