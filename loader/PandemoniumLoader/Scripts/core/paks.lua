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

-- Full-content digest: every complete 8-byte little-endian word is mixed, then the
-- remaining tail bytes, using FNV-style arithmetic. Matches early.rs pak_signature.
local HASH_OFFSET = 1469598103934665603
local HASH_PRIME = 1099511628211
local READ_CHUNK = 1024 * 1024
local unpack, byte = string.unpack, string.byte
function paks.signature(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local h = HASH_OFFSET
    local size = 0
    local carry = ""
    while true do
        local s, rerr = f:read(READ_CHUNK)
        if not s then
            if rerr then f:close(); return nil, rerr end
            break
        end
        size = size + #s
        if #carry > 0 then s = carry .. s; carry = "" end
        local n = #s
        local i = 1
        while i + 7 <= n do
            local w = unpack("<i8", s, i)
            h = (h ~ w) * HASH_PRIME
            i = i + 8
        end
        if i <= n then carry = s:sub(i) end
    end
    f:close()
    for i = 1, #carry do h = (h ~ byte(carry, i)) * HASH_PRIME end
    return string.format("v2:%d:%016x", size, h)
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

-- True if the source signature is readable, its sidecar matches it, and the
-- staged copy still hashes to the same full-content signature. Checking only
-- destination size and the sidecar would trust a same-size damaged copy (or an
-- interrupted A->B copy with the source reverted to A); an unreadable or missing
-- destination returns nil from paks.signature and is never current.
function paks.upToDate(fs, pakDir, e)
    if e.sig == nil then return false end
    local stored = fs.read(pakDir .. e.dst .. paks.SIG_EXT)
    if stored ~= e.sig then return false end
    return paks.signature(pakDir .. e.dst) == e.sig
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

    local groups, groupOrder = {}, {}
    for _, e in ipairs(desired) do
        local g = e.group
        if not groups[g] then
            groups[g] = {}
            groupOrder[#groupOrder + 1] = g
        end
        groups[g][#groups[g] + 1] = e
    end

    local function failGroup(g, reason)
        report.failed[#report.failed + 1] = g .. ": " .. tostring(reason)
        -- never leave a partial or mixed triple marked current
        for _, ext in ipairs(paks.EXTS) do
            local p = pakDir .. g .. "." .. ext
            local sig = p .. paks.SIG_EXT
            fs.remove(p)
            fs.remove(sig)
            fs.remove(p .. ".tmp")
            fs.remove(sig .. ".tmp")
        end
    end

    for _, g in ipairs(groupOrder) do
        local entries = groups[g]
        local needed, blocked = {}, false
        for _, e in ipairs(entries) do
            local sz = have[e.dst] and fs.size(pakDir .. e.dst)
            local current = sz ~= nil and sz == e.size and paks.upToDate(fs, pakDir, e)
            if not current then
                if e.sig == nil then
                    blocked = true
                    break
                end
                needed[#needed + 1] = e
            end
        end
        if blocked then
            failGroup(g, "cannot read source signature")
        elseif #needed > 0 then
            local okGroup, failure = true, nil
            for _, e in ipairs(needed) do
                local ok, err = fs.copy(e.src, pakDir .. e.dst)
                if not ok then
                    okGroup, failure = false, err or "copy failed"
                    break
                end
                -- the copy may have raced a source edit: verify what actually landed
                if paks.signature(pakDir .. e.dst) ~= e.sig then
                    okGroup, failure = false, "copied content signature mismatch"
                    break
                end
            end
            if okGroup then
                for _, e in ipairs(needed) do
                    local wok, werr = fs.write(pakDir .. e.dst .. paks.SIG_EXT, e.sig)
                    if not wok then
                        okGroup, failure = false, werr or "sidecar write failed"
                        break
                    end
                end
            end
            if okGroup then
                for _, e in ipairs(needed) do
                    report.copied[#report.copied + 1] = e.dst
                    report.changed = true
                end
            else
                failGroup(g, failure)
            end
        end
    end
    return report
end

return paks
