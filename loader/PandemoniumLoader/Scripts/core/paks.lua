-- core.paks: mirrors the .pak/.utoc/.ucas triples of enabled mods into Content/Paks/~mods/.
-- Only files whose name starts with "PNDM_" (or the legacy "PGST_") are ever created, replaced or deleted.
local paks = {}

paks.PREFIX = "PNDM_"
-- Prefixes of files created by earlier releases (the loader used to be called PGST); removed on sync.
paks.LEGACY_PREFIXES = { "PGST_" }
paks.EXTS = { "ucas", "utoc", "pak" }
-- Sidecar written next to each copied file; holds the signature of the source it was copied from.
paks.SIG_EXT = ".pndmsig"

local function sanitize(s)
    return (s:gsub("[^%w_%-]", "_"))
end
paks.sanitize = sanitize

-- Cheap content signature: size plus a hash of the first and last 64 KiB (Lua has no mtime).
local CHUNK = 64 * 1024
function paks.signature(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end") or 0
    local h = 1469598103934665603 -- FNV-1a, 64-bit wraparound
    local function feed(s)
        for i = 1, #s do h = (h ~ s:byte(i)) * 1099511628211 end
    end
    f:seek("set", 0)
    feed(f:read(CHUNK) or "")
    if size > CHUNK then
        f:seek("set", math.max(CHUNK, size - CHUNK))
        feed(f:read(CHUNK) or "")
    end
    f:close()
    return string.format("%d:%016x", size, h)
end

-- Lists the complete triples in <modDir>/paks/.
-- Returns entries (array of {dst, src, size, group}) and warnings (array of strings).
-- modDir must end with '/'.
function paks.expected(fs, modDir, id)
    local dir = modDir .. "paks/"
    if type(fs.dirExists) == "function" and fs.dirExists(dir) == false then
        return {}, {}
    end
    local files = fs.listFiles(dir) or {}
    local groups, order = {}, {}
    for _, f in ipairs(files) do
        local base, ext = f:match("^(.+)%.(%a+)$")
        ext = ext and ext:lower()
        if base and (ext == "pak" or ext == "utoc" or ext == "ucas") then
            if not groups[base] then groups[base] = {}; order[#order + 1] = base end
            groups[base][ext] = f
        end
    end
    table.sort(order)
    local entries, warnings = {}, {}
    local usedGroups = {}
    for _, base in ipairs(order) do
        local g = groups[base]
        local missing = {}
        for _, e in ipairs(paks.EXTS) do
            if not g[e] then missing[#missing + 1] = "." .. e end
        end
        if #missing > 0 then
            warnings[#warnings + 1] = "pak set '" .. base .. "' is incomplete (missing "
                .. table.concat(missing, ", ") .. "); it was skipped"
        else
            local stem = sanitize((base:gsub("_P$", "")))
            local group = paks.PREFIX .. id .. "_" .. stem .. "_P"
            if usedGroups[group] then
                local n = 2
                while usedGroups[paks.PREFIX .. id .. "_" .. stem .. "_" .. n .. "_P"] do n = n + 1 end
                local newGroup = paks.PREFIX .. id .. "_" .. stem .. "_" .. n .. "_P"
                warnings[#warnings + 1] = "pak set '" .. base .. "' maps to the same name as another set ("
                    .. group .. "); mounted as " .. newGroup
                group = newGroup
            end
            usedGroups[group] = true
            for _, e in ipairs(paks.EXTS) do
                local src = dir .. g[e]
                entries[#entries + 1] = {
                    dst = group .. "." .. e, src = src, size = fs.size(src) or 0, group = group,
                    sig = paks.signature(src),
                }
            end
        end
    end
    return entries, warnings
end

-- True if the copy's sidecar signature matches the source's current signature.
function paks.upToDate(fs, pakDir, e)
    local stored = fs.read(pakDir .. e.dst .. paks.SIG_EXT)
    return stored ~= nil and stored == (e.sig or "")
end

-- Which of `entries` currently exist in pakDir with the right size? Returns set {dst=true}.
function paks.present(fs, pakDir, entries)
    local set = {}
    for _, e in ipairs(entries) do
        local sz = fs.size(pakDir .. e.dst)
        if sz and sz == e.size and paks.upToDate(fs, pakDir, e) then set[e.dst] = true end
    end
    return set
end

local function hasPrefix(f, p) return f:sub(1, #p) == p end
local function isOurs(f) return hasPrefix(f, paks.PREFIX) end
local function isLegacy(f)
    for _, p in ipairs(paks.LEGACY_PREFIXES) do if hasPrefix(f, p) then return true end end
    return false
end

-- desired: array of entries for all enabled mods. Returns a report table:
-- { copied = {}, removed = {}, failed = {}, changed = bool }
function paks.sync(fs, pakDir, desired)
    local report = { copied = {}, removed = {}, failed = {}, changed = false }
    local want = {}
    for _, e in ipairs(desired) do want[e.dst] = e end
    local existing = fs.listFiles(pakDir)
    if #desired > 0 or existing then
        local ok, err = fs.mkdirs(pakDir)
        if not ok then
            report.failed[#report.failed + 1] = pakDir .. ": " .. tostring(err)
            return report
        end
        existing = existing or fs.listFiles(pakDir) or {}
    end
    existing = existing or {}
    local have = {}
    for _, f in ipairs(existing) do have[f] = true end

    -- remove stale PNDM_ (and legacy PGST_) files first (frees space, handles disabled/missing mods)
    for _, f in ipairs(existing) do
        local sigOwner = f:sub(-#paks.SIG_EXT) == paks.SIG_EXT and f:sub(1, -#paks.SIG_EXT - 1)
        if (isOurs(f) or isLegacy(f)) and not want[f] and not (sigOwner and want[sigOwner]) then
            local ok, err = fs.remove(pakDir .. f)
            if ok then
                if not sigOwner then -- sidecars are bookkeeping, not reported
                    report.removed[#report.removed + 1] = f
                    report.changed = true
                end
            else
                report.failed[#report.failed + 1] = f .. ": " .. tostring(err)
            end
        end
    end

    -- copy missing/changed files, group by group
    local badGroups = {}
    for _, e in ipairs(desired) do
        if not badGroups[e.group] then
            local sz = have[e.dst] and fs.size(pakDir .. e.dst)
            if sz ~= e.size or not paks.upToDate(fs, pakDir, e) then
                local ok, err = fs.copy(e.src, pakDir .. e.dst)
                if ok then
                    fs.write(pakDir .. e.dst .. paks.SIG_EXT, e.sig or "")
                    report.copied[#report.copied + 1] = e.dst
                    report.changed = true
                else
                    badGroups[e.group] = true
                    report.failed[#report.failed + 1] = e.dst .. ": " .. tostring(err)
                end
            end
        end
    end
    -- never leave a partial triple behind
    for g in pairs(badGroups) do
        for _, ext in ipairs(paks.EXTS) do
            if fs.exists(pakDir .. g .. "." .. ext) then fs.remove(pakDir .. g .. "." .. ext) end
            fs.remove(pakDir .. g .. "." .. ext .. paks.SIG_EXT)
        end
    end
    return report
end

return paks
