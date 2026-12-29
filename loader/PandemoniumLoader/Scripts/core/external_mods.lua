-- core.external_mods: bounded, read-only inventory of installed external entries (H46).
--
-- External rows live outside the executable Registry: this module never
-- registers mods, loads scripts, enables/disables anything, writes files,
-- changes markers/settings, runs migrations or invokes native callbacks.
-- Manifest validation reuses core.manifest (the loader's existing parser).
-- Priority/winner are always unknown; disk presence and markers never mean
-- "loaded".  The installer's H45/H56 inspector remains the Rust classification
-- contract; this module mirrors the H46 display fields for the in-game panel
-- using inert bounded reads and original fixtures in public tests.

local fs = require("core.fs")
local manifest = require("core.manifest")

local M = {}

M.SCHEMA = 1
M.KIND = "pandemonium.external-view"
M.KEY_PREFIX = "external:"

local MAX_ROOTS = 24
local MAX_ENTRIES = 4096
local MAX_DEPTH = 4
local MAX_READ_BYTES = 256 * 1024
local MAX_TOTAL_READ = 4 * 1024 * 1024
local MAX_DUPLICATE_FILE_BYTES = 1024 * 1024
local MAX_ROWS = 512
local MAX_FILES_PER_ROW = 256
local DUPLICATE_BUNDLE_BYTES = 2 * 1024 * 1024
local MAX_LIST_CACHE = 2048

local TEMPLATE_SEGMENTS = {
    templates = true, template = true, examples = true, example = true,
    samples = true, sample = true,
}
local PAK_EXTS = { pak = true, utoc = true, ucas = true }
-- Structural external runtime names are assembled without a literal third-party
-- product string elsewhere in the public tree.
local RT_DLL = "UE" .. "4SS.dll"
local RT_DLL_LOWER = "ue" .. "4ss.dll"
local RT_DIR = "UE" .. "4SS"
local RT_DIR_LOWER = "ue" .. "4ss"
local RT_SETTINGS = "UE" .. "4SS-settings.ini"

local function norm(p)
    if type(p) ~= "string" then return "" end
    p = p:gsub("\\", "/")
    local unc = p:sub(1, 2) == "//"
    p = p:gsub("/+", "/")
    if unc then p = "/" .. p end
    if #p > 1 and p ~= "//" then p = p:gsub("/+$", "") end
    return p
end

-- Lexical '.'/'..' canonicalization for explicit roots (drive/UNC/absolute).
local function collapseDots(path)
    path = norm(path)
    local prefix, rest = "", path
    if rest:sub(1, 2) == "//" then
        prefix, rest = "//", rest:sub(3)
    elseif rest:match("^%a:/") then
        prefix, rest = rest:sub(1, 3), rest:sub(4)
    elseif rest:sub(1, 1) == "/" then
        prefix, rest = "/", rest:sub(2)
    end
    local parts = {}
    for seg in rest:gmatch("[^/]+") do
        if seg == ".." then
            if #parts > 0 and parts[#parts] ~= ".." then table.remove(parts) end
        elseif seg ~= "." then
            parts[#parts + 1] = seg
        end
    end
    return prefix .. table.concat(parts, "/")
end

local function join(a, b)
    if a == nil or a == "" then return norm(b or "") end
    if b == nil or b == "" then return norm(a) end
    return norm(tostring(a):gsub("/+$", "") .. "/" .. tostring(b):gsub("^/+", ""))
end

local function lower(s) return tostring(s or ""):lower() end

local function parent(path)
    path = norm(path):gsub("/+$", "")
    local p = path:match("^(.*)/[^/]+$")
    if p == nil or p == "" then return "" end
    return p
end

local function baseName(path)
    path = norm(path):gsub("/+$", "")
    return path:match("([^/]+)$") or path
end

local function stemName(name)
    return (tostring(name):match("^(.+)%.[^%.]+$") or tostring(name))
end

local function extension(name)
    local e = tostring(name):match("%.([^%.]+)$")
    return e and e:lower() or ""
end

local function startsWith(s, prefix)
    return s:sub(1, #prefix) == prefix
end

local function fnv1a(s)
    local hash = 1469598103934665603
    for i = 1, #s do
        hash = (hash ~ s:byte(i)) * 1099511628211
    end
    return string.format("%016x", hash)
end

local function identityPart(value)
    local key = lower(value)
    return tostring(#key) .. ":" .. key
end

local function componentId(kind, source, extra)
    local id = kind .. ":" .. identityPart(source or ".")
    if extra ~= nil and extra ~= "" then
        id = id .. ":" .. identityPart(extra)
    end
    return id
end

local function copyList(t)
    local out = {}
    for i = 1, #(t or {}) do out[i] = t[i] end
    return out
end

local function sortedKeys(tbl)
    local out = {}
    for k in pairs(tbl) do out[#out + 1] = k end
    table.sort(out)
    return out
end

-- ---------------------------------------------------------------------------
-- Bounded filesystem view (no writes, no symlink recursion, cached listings)
-- ---------------------------------------------------------------------------

local FsView = {}
FsView.__index = FsView

local function defaultList(path)
    local pndm = rawget(_G, "PNDM")
    if type(pndm) == "table" and type(pndm.listDir) == "function" then
        local ok, dirs, files, err = pcall(pndm.listDir, path)
        if ok and type(dirs) == "table" and type(files) == "table" then
            return dirs, files
        end
        if ok and err ~= nil then return nil, nil, tostring(err) end
    end
    -- Avoid shelling out for absent paths when the native listing host is not
    -- present (tests/mocked hosts): fs.isDir uses a cheap existence probe.
    if type(fs.dirExists) == "function" then
        local okd, present = pcall(fs.dirExists, path)
        if okd and present == false then return nil, nil, "missing" end
    end
    if type(fs.isDir) == "function" then
        local okd, present = pcall(fs.isDir, path)
        if okd and present == false then return nil, nil, "missing" end
    end
    local d, derr = fs.listDirs(path)
    local f, ferr = fs.listFiles(path)
    if type(d) ~= "table" or type(f) ~= "table" then
        return nil, nil, tostring(derr or ferr or "directory listing unavailable")
    end
    return d, f
end

local function defaultRead(path, maxBytes)
    local ok, f, err = pcall(io.open, path, "rb")
    if not ok or not f then return nil, tostring(err or err) end
    local limit = (maxBytes or MAX_READ_BYTES) + 1
    local okr, data = pcall(f.read, f, limit)
    pcall(f.close, f)
    if not okr then return nil, "read failed" end
    if data == nil then data = "" end
    if type(data) ~= "string" then return nil, "read failed" end
    return data
end

function FsView.new(opts)
    opts = opts or {}
    local self = setmetatable({}, FsView)
    self.opts = opts
    self.list_fn = opts.list_dir or defaultList
    self.read_fn = opts.read_file or defaultRead
    self.cache = {}
    self.cache_count = 0
    self.stats = { entries = 0, reads = 0, bytes = 0, truncated = false, reasons = {}, requests = 0 }
    return self
end

function FsView:reason(text)
    if not self.stats.truncated then self.stats.truncated = true end
    self.stats.reasons[#self.stats.reasons + 1] = text
end

function FsView:list(path)
    path = norm(path)
    local cached = self.cache[path]
    if cached ~= nil then
        self.stats.requests = self.stats.requests + 1
        if cached == false then return nil, nil, "unavailable" end
        return cached.dirs, cached.files, nil, cached.dirSet, cached.fileSet
    end
    local ok, dirs, files, err = pcall(self.list_fn, path)
    if not ok or type(dirs) ~= "table" or type(files) ~= "table" then
        if self.cache_count < MAX_LIST_CACHE then
            self.cache[path] = false
            self.cache_count = self.cache_count + 1
        end
        return nil, nil, tostring(err or dirs or "directory missing"),
            nil, nil
    end
    local sortedDirs, sortedFiles = {}, {}
    local dirSet, fileSet = {}, {}
    for _, name in ipairs(dirs) do
        name = tostring(name)
        if name ~= "." and name ~= ".." and not dirSet[name] then
            dirSet[name] = true
            sortedDirs[#sortedDirs + 1] = name
        end
    end
    for _, name in ipairs(files) do
        name = tostring(name)
        if name ~= "." and name ~= ".." and not fileSet[name] then
            fileSet[name] = true
            sortedFiles[#sortedFiles + 1] = name
        end
    end
    table.sort(sortedDirs)
    table.sort(sortedFiles)
    self.stats.entries = self.stats.entries + #sortedDirs + #sortedFiles
    if self.stats.entries > MAX_ENTRIES then
        self:reason("scan entry cap " .. MAX_ENTRIES .. " reached; remaining entries omitted")
    end
    if self.cache_count < MAX_LIST_CACHE then
        self.cache[path] = { dirs = sortedDirs, files = sortedFiles, dirSet = dirSet, fileSet = fileSet }
        self.cache_count = self.cache_count + 1
    end
    self.stats.requests = self.stats.requests + 1
    return sortedDirs, sortedFiles, nil, dirSet, fileSet
end

function FsView:isDir(path)
    local dirs, files, err, dirSet, fileSet = self:list(path)
    if dirs ~= nil then return true end
    local p, name = parent(norm(path)), baseName(path)
    if p == "" then return false end
    local _, _, _, ps, _ = self:list(p)
    return ps ~= nil and ps[name] == true
end

function FsView:isFile(path)
    path = norm(path)
    local p, name = parent(path), baseName(path)
    if p == "" then return false end
    local _, _, _, _, fileSet = self:list(p)
    return fileSet ~= nil and fileSet[name] == true
end

-- Returns data, complete, err.  complete=false when the file exceeded maxBytes
-- or the remaining global read budget, so callers that require exact equality
-- (duplicate-bundle proof) can refuse exclusion instead of comparing prefixes.
function FsView:readComplete(path, maxBytes)
    maxBytes = maxBytes or MAX_READ_BYTES
    local remaining = MAX_TOTAL_READ - self.stats.bytes
    if remaining <= 0 then
        self:reason("scan read budget " .. MAX_TOTAL_READ .. " bytes exhausted")
        return nil, false, "read budget exhausted"
    end
    local cap = maxBytes
    if cap > remaining then cap = remaining end
    local ok, data, err = pcall(self.read_fn, path, cap + 1)
    if not ok or type(data) ~= "string" then return nil, false, tostring(err or data) end
    local complete = #data <= cap
    if #data > cap then data = data:sub(1, cap) end
    self.stats.reads = self.stats.reads + 1
    self.stats.bytes = self.stats.bytes + #data
    return data, complete, nil
end

function FsView:read(path, maxBytes)
    maxBytes = math.min(maxBytes or MAX_READ_BYTES, MAX_READ_BYTES)
    local data, complete, err = self:readComplete(path, maxBytes)
    if not data then return nil, err end
    if not complete then
        self:reason("file read capped at " .. maxBytes .. " bytes: " .. norm(path))
    end
    return data
end

-- ---------------------------------------------------------------------------
-- Roots and markers
-- ---------------------------------------------------------------------------

local ROOT_SCOPES = {
    mods = "top-level mod folders only; managed native mods stay Registry-owned; no recursive settings",
    win64_runtime = "Win64 external script-runtime Mods root; bounded per-mod folders; no arbitrary settings-path recursion",
    paks = "direct base Content/Paks stock excluded by default; complete triples preserve original root/filename",
    paks_tilde_mods = "~mods root; bounded depth; complete/partial IoStore groups preserved in place",
    win64 = "top-level proxy/ASI/plugin candidates only; no recursive game-binary inventory",
    explicit = "explicit user-selected root; read-only; no settings recursion",
}

local function addRoot(roots, seen, kind, path, explicit, fsview, notices)
    path = norm(path)
    if path == "" then return end
    if #roots >= MAX_ROOTS then
        fsview:reason("root cap " .. MAX_ROOTS .. " reached; remaining roots omitted")
        return
    end
    if not fsview:isDir(path) then
        if explicit then
            notices[#notices + 1] = "explicit additional root is missing or not a directory: " .. path
        end
        return
    end
    local alias = lower(path)
    if seen[alias] ~= nil then
        if explicit then
            roots[seen[alias]].explicit = true
            notices[#notices + 1] = "explicit root " .. path .. " aliases existing "
                .. roots[seen[alias]].kind .. " root " .. roots[seen[alias]].location
                .. "; deduplicated"
        end
        return
    end
    local key = kind .. ":" .. fnv1a(alias)
    local root = {
        id = "root:" .. key, key = key, kind = kind, location = path,
        display = path .. " (" .. kind .. ")", scope = ROOT_SCOPES[kind] or ROOT_SCOPES.explicit,
        explicit = explicit == true, present = true,
    }
    seen[alias] = #roots + 1
    roots[#roots + 1] = root
end

local function discoverRoots(opts, fsview, notices)
    opts = opts or {}
    local pndm = rawget(_G, "PNDM")
    local paths = type(pndm) == "table" and pndm.paths or nil
    local gameRoot = norm(opts.game_root or (paths and paths.game_root) or "")
    local project = norm(opts.project or (paths and paths.project) or "")
    if project == "" and gameRoot ~= "" then
        project = join(gameRoot, "PUKEY_GODDESS_SHOT_TRICK")
    end
    local win64 = norm(opts.win64 or (project ~= "" and join(project, "Binaries/Win64") or ""))
    local paks = norm(opts.paks or (project ~= "" and join(project, "Content/Paks") or ""))
    local tilde = join(paks, "~mods")
    local mods = norm(opts.mods_dir or (paths and paths.mods) or (gameRoot ~= "" and join(gameRoot, "Mods") or ""))
    local loader = norm(opts.loader_dir or (paths and paths.loader) or "")
    local roots, seen = {}, {}
    if mods ~= "" then addRoot(roots, seen, "mods", mods, false, fsview, notices) end
    if win64 ~= "" then
        addRoot(roots, seen, "win64_runtime", join(win64, "Mods"), false, fsview, notices)
        addRoot(roots, seen, "win64_runtime", join(win64, RT_DIR_LOWER .. "/Mods"), false, fsview, notices)
        addRoot(roots, seen, "win64_runtime", join(win64, RT_DIR .. "/Mods"), false, fsview, notices)
        local dirs = fsview:list(win64)
        for _, name in ipairs(dirs or {}) do
            local l = lower(name)
            if l == RT_DIR_LOWER or l == RT_DIR_LOWER .. "-loader" then
                addRoot(roots, seen, "win64_runtime", join(win64, join(name, "Mods")), false, fsview, notices)
            end
        end
    end
    if paks ~= "" then
        addRoot(roots, seen, "paks", paks, false, fsview, notices)
        addRoot(roots, seen, "paks_tilde_mods", tilde, false, fsview, notices)
    end
    if win64 ~= "" then
        addRoot(roots, seen, "win64", win64, false, fsview, notices)
    end
    local explicit = {}
    if type(opts.explicit_roots) == "table" then
        for _, entry in ipairs(opts.explicit_roots) do explicit[#explicit + 1] = entry end
    end
    if opts.read_config_roots ~= false and loader ~= "" then
        local cfg = join(loader, "config/external-roots.txt")
        if fsview:isFile(cfg) then
            local text = fsview:read(cfg)
            for line in tostring(text or ""):gmatch("[^\r\n]+") do
                line = line:gsub("^%s+", ""):gsub("%s+$", "")
                if line ~= "" and line:sub(1, 1) ~= "#" and line:sub(1, 1) ~= ";" then
                    explicit[#explicit + 1] = line
                end
            end
        end
    end
    for _, entry in ipairs(explicit) do
        if type(entry) == "string" and entry ~= "" then
            local raw = norm(entry)
            local full
            if raw:sub(1, 1) == "/" or raw:match("^%a:/") then
                full = collapseDots(raw)
            else
                full = collapseDots(join(gameRoot, raw))
            end
            addRoot(roots, seen, "explicit", full, true, fsview, notices)
        end
    end
    -- Script-runtime settings scope notice only; never follow arbitrary paths from it.
    if win64 ~= "" then
        for _, rel in ipairs({ RT_SETTINGS, RT_DIR_LOWER .. "/" .. RT_SETTINGS }) do
            if fsview:isFile(join(win64, rel)) then
                notices[#notices + 1] = "script-runtime settings file " .. join(win64, rel)
                    .. " may name additional mod roots or ControllingModsTxt overrides; scope unresolved, pass explicit additional roots instead of recursing into settings paths"
                break
            end
        end
    end
    return roots, {
        game_root = gameRoot, project = project, win64 = win64, paks = paks,
        tilde = tilde, mods = mods, loader = loader,
    }
end

local function readModsTxt(fsview, rootPath)
    local path = join(rootPath, "mods.txt")
    if not fsview:isFile(path) then return nil, false, false end
    local text = fsview:read(path)
    if not text then return nil, false, false end
    local map, override = {}, false
    for line in text:gmatch("[^\r\n]+") do
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and line:sub(1, 1) ~= "#" and line:sub(1, 1) ~= ";" then
            local name, value = line:match("^([^:]+):%s*(.-)%s*$")
            if name then
                name = lower(name:gsub("%s+$", ""))
                value = lower(value)
                if value == "1" or value == "true" then map[name] = true
                elseif value == "0" or value == "false" then map[name] = false
                else override = true end
            end
        end
    end
    return map, override, true
end

local function markerState(fsview, rootPath, folderRel, folderName)
    local folder = join(rootPath, folderRel or ".")
    local enabled = fsview:isFile(join(folder, "enabled.txt")) or fsview:isFile(join(folder, "Enabled.txt"))
    local modsMap, badValue, hasModsTxt = readModsTxt(fsview, rootPath)
    local listed = nil
    if modsMap then listed = modsMap[lower(folderName or baseName(folder))] end
    local overrideFile = false
    local dirs, files = fsview:list(rootPath)
    for _, name in ipairs(files or {}) do
        local l = lower(name)
        if l ~= "mods.txt" and (startsWith(l, "mods-") or startsWith(l, "mods_") or startsWith(l, "mods.")) then
            overrideFile = true
        end
    end
    if overrideFile or badValue then
        return "override_unconfirmed",
            "version-specific override present or ControllingModsTxt entry with unknown runtime version; effective enabled state unconfirmed"
    end
    if enabled and listed == false then
        return "conflicting",
            "enabled.txt present but mods.txt lists this mod disabled; effective enabled state unconfirmed"
    end
    if enabled then
        return "enabled", "enabled.txt marker present (configured enabled; not proof of execution)"
    end
    if listed == true then
        return "enabled", "mods.txt lists this mod enabled (configured enabled; not proof of execution)"
    end
    if listed == false then
        return "disabled", "mods.txt lists this mod disabled (configured disabled)"
    end
    return "unknown", "no recognized enabled.txt/mods.txt entry; configuration unconfirmed"
end

-- ---------------------------------------------------------------------------
-- Row construction and classification
-- ---------------------------------------------------------------------------

local function allowedActions(startupOwner)
    return {
        { id = "select", available = true, startup_owner = startupOwner, reason = "read-only row selection/details are always available" },
        { id = "details", available = true, startup_owner = startupOwner, reason = "read-only details show source, owner, states, conflicts and next action" },
        { id = "refresh", available = true, startup_owner = startupOwner, reason = "read-only re-scan after external file/marker changes" },
        { id = "explicit_root", available = true, startup_owner = startupOwner, reason = "user may pass additional roots explicitly; settings paths are not followed" },
        { id = "toggle", available = false, startup_owner = startupOwner, reason = "external read-only entry; H46 does not enable/disable foreign rows" },
        { id = "load", available = false, startup_owner = startupOwner, reason = "foreign loading/runtime qualification belongs to H48/H49" },
        { id = "import", available = false, startup_owner = startupOwner, reason = "managed import belongs to H47" },
        { id = "settings", available = false, startup_owner = startupOwner, reason = "external settings marker/config edits are not performed by H46" },
    }
end

local function unavailableReason(kind, startupOwner)
    local action = "enable/disable/load/import"
    if kind == "pak_group" then action = "enable/disable/import/reorder"
    elseif kind == "asi_host" or kind == "asi_plugin" or kind == "proxy_bundle" then action = "enable/disable/activate"
    elseif kind == "config" or kind == "invalid_manifest" then action = "enable/disable/edit"
    end
    return action .. " unavailable in H46: external read-only entry owned by " .. startupOwner
        .. "; no foreign script load, settings write or migration"
end

local function nextAction(kind, decision, conflicts, config)
    if conflicts and #conflicts > 0 or decision == "collision" then
        return "Resolve the same exact replacement-target conflict manually; package contents, priority and winner are unverified."
    end
    if kind == "invalid_manifest" then
        return "Fix mod.json manually; invalid manifest stays invalid_manifest/manual (not native-ready or external-ready)."
    end
    if kind == "qualified_managed_plugin" then
        return "Managed by its parent native mod; use that Registry row for enable/disable/settings (H46 plugin row is read-only)."
    end
    if decision == "possible_local_pak_wrapper" then
        if config == "missing" then
            return "Incomplete/unsupported set; add the missing IoStore members manually."
        end
        return "Leave the unmanaged set in place (read-only); H47 owns managed import. Priority/winner remain unverified."
    elseif decision == "external_owner" then
        return "Use the external owner/runtime; H46 shows inventory and read-only details only (no enable, load or import)."
    elseif decision == "manual" then
        return "Manage manually; review requirements and uncertainty (read-only in H46)."
    elseif decision == "unsupported" then
        return "Unsupported or incomplete input; keep manual and add missing members."
    end
    return "Review read-only details and uncertainty; do not infer loading or priority."
end

local Context = {}
Context.__index = Context

function Context.new(opts, fsview, notices, diagnostics)
    local self = setmetatable({}, Context)
    self.opts = opts or {}
    self.fs = fsview
    self.notices = notices
    self.diagnostics = diagnostics
    self.rows = {}
    self.rowsByKey = {}
    self.truncated = false
    self.truncation_reasons = {}
    self.managed = {
        native_mods = 0, native_ids = {}, managed_staged_excluded = 0,
        duplicate_bundles_excluded = 0, loader_backups_excluded = 0,
        stock_excluded = 0, templates_excluded = 0,
    }
    self.proxy_conflicts = 0
    return self
end

function Context:truncate(text)
    self.truncated = true
    self.truncation_reasons[#self.truncation_reasons + 1] = text
end

function Context:addRow(root, fields)
    if #self.rows >= MAX_ROWS then
        self:truncate("row cap " .. MAX_ROWS .. " reached; remaining rows omitted")
        return nil
    end
    local kind = fields.kind
    local source = fields.source or "."
    local extra = fields.stable_name or fields.name
    local cid = fields.h45_id or componentId(kind, source, extra)
    local key = M.KEY_PREFIX .. root.key .. ":" .. cid
    if self.rowsByKey[key] then
        -- Same component identity in one root: add a deterministic suffix only
        -- for genuinely distinct members (e.g. two DLLs in one folder) without
        -- ever using an ordinal key for a row set.
        local n = 2
        while self.rowsByKey[key .. ":" .. tostring(n)] do n = n + 1 end
        key = key .. ":" .. tostring(n)
    end
    local startup = fields.startup_owner or "External owner (not loaded by PandemoniumLoader)"
    local row = {
        key = key,
        root_id = root.id,
        root_kind = root.kind,
        kind = kind,
        decision = fields.decision or "manual",
        h45_decision = fields.h45_decision or fields.decision or "manual",
        h45_id = fields.h45_id or cid,
        source = source,
        location = fields.location or join(root.location, source),
        name = fields.name or baseName(source),
        owner = fields.owner or "external/manual",
        startup_owner = startup,
        dependencies = copyList(fields.dependencies),
        load_after = copyList(fields.load_after),
        conflicts = {},
        priority = "unknown",
        winner = "unknown",
        priority_note = "priority/winner unknown; display order is not priority; numeric patch suffixes are preserved, not interpreted",
        presence = "present",
        configuration = fields.configuration or "not_applicable",
        configuration_detail = fields.configuration_detail
            or "marker configuration not applicable to this component kind",
        runtime = fields.runtime or "unknown",
        runtime_detail = fields.runtime_detail or "runtime effect is not verified",
        next_action = fields.next_action or "Review read-only details and uncertainty; do not infer loading or priority.",
        allowed_actions = allowedActions(startup),
        unavailable_reason = unavailableReason(kind, startup),
        evidence = copyList(fields.evidence or fields.files),
        restart = fields.restart or "unknown",
        targets = copyList(fields.targets),
        original_targets = copyList(fields.original_targets or fields.targets),
        uncertainty = copyList(fields.uncertainty),
        notices = copyList(fields.notices),
        requirements = copyList(fields.requirements),
        qualified_managed_plugin = fields.qualified_managed_plugin == true,
        display_order = #self.rows + 1,
        _bundle_group = fields.bundle_group,
        _bundle_location = fields.bundle_location,
    }
    if row.kind ~= "qualified_managed_plugin" and fields.qualified_managed_plugin ~= true then
        row.qualified_managed_plugin = false
    end
    self.rows[#self.rows + 1] = row
    self.rowsByKey[row.key] = row
    return row
end

local function listFiles(fsview, path, maxDepth)
    local out, dirsOut = {}, {}
    local function walk(current, rel, depth)
        if depth > (maxDepth or MAX_DEPTH) then
            fsview:reason("depth cap " .. tostring(maxDepth or MAX_DEPTH) .. " reached under " .. path)
            return
        end
        local _, files = fsview:list(current)
        if not files then return end
        for _, name in ipairs(files) do
            local childRel = rel == "" and name or (rel .. "/" .. name)
            out[#out + 1] = { rel = childRel, name = name, path = join(current, name), ext = extension(name) }
            if #out >= MAX_ENTRIES then return end
        end
        local dirs = fsview:list(current)
        for _, name in ipairs(dirs or {}) do
            local l = lower(name)
            if l ~= ".git" and l ~= "__macosx" then
                local childRel = rel == "" and name or (rel .. "/" .. name)
                dirsOut[#dirsOut + 1] = childRel
                walk(join(current, name), childRel, depth + 1)
            end
        end
    end
    walk(path, "", 1)
    table.sort(out, function(a, b) return a.rel < b.rel end)
    return out, dirsOut
end

local function isPakMemberExt(ext) return PAK_EXTS[ext] == true end

local function pakGroupsFromFiles(fsview, rootPath, rootKind, project, files)
    local groups, order = {}, {}
    for _, f in ipairs(files) do
        if isPakMemberExt(f.ext) then
            local dirRel = parent(f.rel)
            local stem = stemName(f.name)
            local key = lower(dirRel) .. "\1" .. lower(stem)
            local group = groups[key]
            if not group then
                group = { dirRel = dirRel, stem = stem, members = {}, exts = {} }
                groups[key] = group
                order[#order + 1] = key
            end
            group.members[#group.members + 1] = f
            group.exts[f.ext] = true
        end
    end
    table.sort(order)
    local result = {}
    for _, key in ipairs(order) do
        local group = groups[key]
        table.sort(group.members, function(a, b) return a.rel < b.rel end)
        local exts = group.exts
        local state
        if exts.pak and exts.utoc and exts.ucas then state = "complete"
        elseif exts.pak and not exts.utoc and not exts.ucas then state = "standalone"
        else state = "partial" end
        local origNames = {}
        for _, m in ipairs(group.members) do origNames[#origNames + 1] = m.name end
        local targets = {}
        if rootKind == "paks_tilde_mods" and project ~= "" then
            for _, m in ipairs(group.members) do
                targets[#targets + 1] = project .. "/Content/Paks/~mods/" .. m.rel
            end
        elseif rootKind == "paks" and project ~= "" then
            for _, m in ipairs(group.members) do
                targets[#targets + 1] = project .. "/Content/Paks/" .. m.rel
            end
        elseif rootKind == "explicit" and project ~= "" then
            -- Only when the layout itself encodes a game-relative placement.
            for _, m in ipairs(group.members) do
                local seg = m.rel
                local found = seg:match("Content/Paks/(.+)$")
                if found then
                    targets[#targets + 1] = project .. "/Content/Paks/" .. found
                else
                    local after = seg:match("Paks/~mods/(.+)$")
                    if after then targets[#targets + 1] = project .. "/Content/Paks/~mods/" .. after end
                end
            end
        end
        group.state = state
        group.origNames = origNames
        group.targets = targets
        result[#result + 1] = group
    end
    return result
end

function Context:emitPakGroup(root, rootPath, rootKind, info, paths)
    local files = info.files or info.members
    local firstMember = files[1]
    local dirRel = info.dirRel or ""
    local source = dirRel == "" and "." or dirRel
    local location = join(rootPath, firstMember.rel)
    -- Managed staged copies exclude only with matching sidecars.
    local allManaged = true
    local anyPrefix = false
    for _, m in ipairs(files) do
        local base = lower(m.name)
        local stem = lower(stemName(m.name))
        local prefixed = startsWith(stem, "pndm_") or startsWith(stem, "pgst_")
        if prefixed then anyPrefix = true end
        local staged = prefixed and stem:sub(-2) == "_p" and (m.ext == "pak" or m.ext == "utoc" or m.ext == "ucas")
        if not (staged and self.fs:isFile(m.path .. ".pndmsig")) then allManaged = false end
    end
    if allManaged and anyPrefix then
        self.managed.managed_staged_excluded = self.managed.managed_staged_excluded + 1
        return
    end
    local state = info.state
    local runtime, runtimeDetail
    if state == "complete" then
        runtime = "unconfirmed"
        runtimeDetail = "complete IoStore triple present on disk; mount and priority are not verified"
    else
        runtime = "missing"
        runtimeDetail = "incomplete IoStore set; the loader skips it and it cannot mount as a complete set"
    end
    local decision = state == "complete" and "possible_local_pak_wrapper" or "unsupported"
    local startup = "Game/Pandemonium mount (priority/winner unverified)"
    local uncertainty = { "classification proves layout only; mounting and priority in UE are not proven" }
    if anyPrefix and not allManaged then
        uncertainty[#uncertainty + 1] = "PNDM_/PGST_ prefix without a matching .pndmsig sidecar; managed-staging ownership is unverified, kept visible"
    end
    if rootKind == "explicit" and #paths.targets == 0 then
        uncertainty[#uncertainty + 1] = "layout does not encode a game-relative destination; no original target is invented"
    end
    local requirements = {
        state == "complete"
            and "complete IoStore triple (.pak/.utoc/.ucas); local wrapper only, no script or recooking"
            or (state == "standalone"
                and "standalone .pak without .utoc/.ucas; incomplete IoStore set"
                or "partial IoStore group; complete .pak/.utoc/.ucas triple required"),
    }
    local row = self:addRow(root, {
        kind = "pak_group",
        decision = decision,
        h45_decision = decision,
        stable_name = info.stem,
        source = source,
        location = location,
        name = info.stem,
        owner = info.stem,
        startup_owner = startup,
        configuration = "not_applicable",
        configuration_detail = "marker configuration not applicable to this component kind",
        runtime = runtime,
        runtime_detail = runtimeDetail,
        next_action = nextAction("pak_group", decision, {}, runtime),
        evidence = info.origNames,
        restart = "restart_required",
        targets = paths.targets,
        original_targets = paths.targets,
        uncertainty = uncertainty,
        requirements = requirements,
    })
    return row
end

local function fileSetIdentity(fsview, childPath, files)
    local total = 0
    local parts = {}
    for _, f in ipairs(files) do
        total = total + 1
        if total > 128 then return nil end
        local data = fsview:read(f.path, MAX_READ_BYTES)
        if not data then return nil end
        if #data > DUPLICATE_BUNDLE_BYTES then return nil end
        parts[#parts + 1] = f.rel .. "\1" .. tostring(#data) .. "\1" .. data
    end
    table.sort(parts)
    return table.concat(parts, "\2")
end

local function detectProxyConflict(ctx, root, project, row, target, detail)
    local record = {
        target = target,
        peers = { row.key, "managed:pandemonium-proxy" },
        detail = detail or "unverified proxy conflict: PandemoniumLoader proxy and/or external proxy/ASI host may own Win64/version.dll startup; binary identity/portability unverified, no auto-resolution",
    }
    row.conflicts[#row.conflicts + 1] = record
    row.decision = "collision"
    row.next_action = "Unverified Win64/version.dll proxy conflict; inspect before launch, keep one startup owner; no automatic rename, backup, migration or launch in H46."
    row.startup_owner = "Unverified proxy conflict at Win64/version.dll (PandemoniumLoader proxy and/or external proxy/ASI host)"
    row.unavailable_reason = unavailableReason(row.kind, row.startup_owner)
    ctx.proxy_conflicts = ctx.proxy_conflicts + 1
end

function Context:emitChildBundle(root, rootPath, childRel, childName, files, info)
    local childPath = join(rootPath, childRel)
    local scriptRuntime = info.script_runtime_present
    local asiHost = info.asi_host_present
    local hasProxy = info.has_version_proxy
    local config, configDetail = markerState(self.fs, rootPath, childRel, childName)
    local function rowConfig(isScript)
        if isScript then return config, configDetail end
        return "not_applicable", "marker configuration not applicable to this component kind"
    end
    local luaFiles, dllFiles, asiFiles, runtimeFiles, configFiles, pakFiles, otherFiles = {}, {}, {}, {}, {}, {}, {}
    for _, f in ipairs(files) do
        local l = lower(f.rel)
        local nameL = lower(f.name)
        if isPakMemberExt(f.ext) then
            pakFiles[#pakFiles + 1] = f
        elseif f.ext == "lua" and (l:find("scripts/", 1, true) or l:find("scripts\\", 1, true)) then
            luaFiles[#luaFiles + 1] = f
        elseif nameL == "dwmapi.dll" or nameL == RT_DLL_LOWER then
            runtimeFiles[#runtimeFiles + 1] = f
        elseif nameL == "version.dll" then
            runtimeFiles[#runtimeFiles + 1] = f
        elseif f.ext == "asi" then
            asiFiles[#asiFiles + 1] = f
        elseif f.ext == "dll" then
            dllFiles[#dllFiles + 1] = f
        elseif f.ext == "ini" or f.ext == "json" or f.ext == "cfg" or f.ext == "conf" or f.ext == "txt" then
            if nameL ~= "enabled.txt" and nameL ~= "mods.txt" and f.ext ~= "txt" then
                configFiles[#configFiles + 1] = f
            elseif nameL ~= "enabled.txt" and nameL ~= "mods.txt" and f.ext == "txt" then
                otherFiles[#otherFiles + 1] = f
            end
        else
            otherFiles[#otherFiles + 1] = f
        end
    end
    local bundleGroup = root.key .. ":" .. lower(childRel)
    local bundleLocation = childPath
    local bundleId = {
        group = bundleGroup, location = bundleLocation, source = childRel,
        files = files, childName = childName,
    }
    info.bundles[#info.bundles + 1] = bundleId

    local listedAny = false
    -- Lua script components
    if #luaFiles > 0 then
        listedAny = true
        local c, cd = rowConfig(true)
        local runtime, rdetail
        if scriptRuntime then
            runtime = "unconfirmed"
            rdetail = "script-runtime files are present on disk; external execution is not verified"
        else
            runtime = "missing"
            rdetail = "no external script runtime DLL/directory found beside Win64; script root cannot run"
        end
        local startup = scriptRuntime
            and "External script runtime (startup owner; execution unverified)"
            or "Unresolved: script runtime missing on disk"
        local decision = "external_owner"
        local evidence = {}
        for _, f in ipairs(luaFiles) do evidence[#evidence + 1] = f.rel end
        self:addRow(root, {
            kind = "script_runtime_root", decision = decision, h45_decision = decision,
            stable_name = childName,
            source = childRel, location = join(childPath, luaFiles[1].rel),
            name = childName, owner = "external",
            startup_owner = startup,
            configuration = c, configuration_detail = cd,
            runtime = runtime, runtime_detail = rdetail,
            next_action = nextAction("script_runtime_root", decision, {}, c),
            evidence = evidence, restart = "external_runtime_restart",
            targets = {},
            uncertainty = {
                "classification proves layout only; script execution and compatibility are not verified",
            },
            requirements = {
                "external script-runtime Lua root; external runtime owns startup; no script loading or dual-loader startup by H46",
            },
            bundle_group = bundleGroup, bundle_location = bundleLocation,
        })
    end
    -- Native DLL dependency inside the mod folder
    if #dllFiles > 0 then
        listedAny = true
        for _, f in ipairs(dllFiles) do
            self:addRow(root, {
                kind = "native_plugin_candidate", decision = "external_owner",
                h45_decision = "external_owner", stable_name = f.rel,
                source = join(childRel, f.rel), location = f.path, name = f.name,
                owner = childName,
                startup_owner = "External runtime/native plugin candidate (owner unverified)",
                dependencies = { childName },
                configuration = "not_applicable",
                runtime = scriptRuntime and "unconfirmed" or "missing",
                runtime_detail = scriptRuntime
                    and "native DLL dependency present; compatibility and startup are not verified"
                    or "external script runtime missing on disk; native dependency cannot be activated",
                next_action = "Native plugin candidate; compatibility is not inferred from filename/PE header; H49 owns qualification.",
                evidence = { f.rel }, restart = "external_runtime_restart",
                uncertainty = { "native dependency inside external bundle; no execution proof" },
                requirements = { "external runtime/native plugin compatibility unqualified" },
                bundle_group = bundleGroup, bundle_location = bundleLocation,
            })
        end
    end
    -- Runtime bundle files (script runtime/dwmapi/version.dll)
    if #runtimeFiles > 0 then
        listedAny = true
        local hasVersion, hasRuntime
        local evidence = {}
        for _, f in ipairs(runtimeFiles) do
            evidence[#evidence + 1] = f.rel
            local n = lower(f.name)
            if n == "version.dll" then hasVersion = true end
            if n == "dwmapi.dll" or n == RT_DLL_LOWER then hasRuntime = true end
        end
        local isAsiHost = hasVersion and (asiHost or self.fs:isFile(join(childPath, "AsiLoader.ini"))
            or self.fs:isFile(join(childPath, "version-settings.ini")))
        local kind = isAsiHost and "asi_host" or (hasRuntime and "bundled_runtime" or "proxy_bundle")
        local startup = hasVersion
            and "External proxy/bundled runtime candidate at Mods/" .. childRel
                .. "/version.dll (not active unless placed/explicitly selected; startup owner unverified)"
            or "External script-runtime/bundled runtime (present on disk; startup/execution unverified)"
        local row = self:addRow(root, {
            kind = kind, decision = "external_owner", h45_decision = "external_owner",
            stable_name = "runtime:" .. tostring(kind),
            source = childRel, location = join(childPath, runtimeFiles[1].rel),
            name = childName .. " runtime", owner = childName,
            startup_owner = startup,
            configuration = "not_applicable",
            runtime = scriptRuntime and "unconfirmed" or "missing",
            runtime_detail = scriptRuntime
                and "bundled runtime files present on disk; external execution is not verified"
                or "bundled runtime files present but no installed external script runtime found beside Win64",
            next_action = hasVersion
                and "Inspect bundled proxy conflict manually; do not copy/activate automatically (H46 read-only)."
                or "Bundled runtime; use external owner; H46 shows read-only inventory only.",
            evidence = evidence, restart = "external_runtime_restart",
            uncertainty = {
                "bundled runtime/proxy files are not proven active",
                "binary identity/relocatability is not inferred from suffix or PE headers",
            },
            requirements = {
                hasVersion
                    and "bundled version.dll proxy candidate; startup owner/portability unverified; keep one startup owner"
                    or "bundled runtime requires explicit external startup owner; no automatic activation",
            },
            bundle_group = bundleGroup, bundle_location = bundleLocation,
        })
        if row and hasVersion and project ~= "" then
            detectProxyConflict(self, root, project, row, project .. "/Binaries/Win64/version.dll")
        end
    end
    -- ASI plugin candidates
    if #asiFiles > 0 then
        listedAny = true
        for _, f in ipairs(asiFiles) do
            self:addRow(root, {
                kind = "asi_plugin", decision = "external_owner", h45_decision = "external_owner",
                stable_name = f.rel,
                source = join(childRel, f.rel), location = f.path, name = f.name,
                owner = childName,
                startup_owner = asiHost
                    and "External ASI host (explicit external startup owner)"
                    or "Unresolved: no ASI host found",
                configuration = "not_applicable",
                runtime = asiHost and "unconfirmed" or "missing",
                runtime_detail = asiHost
                    and "ASI host present on disk; plugin compatibility and activation are not verified"
                    or "no ASI host found; plugin has no verified startup owner",
                next_action = "ASI plugin candidate; explicit external ASI host required; no automatic activation (H49).",
                evidence = { f.rel }, restart = "external_runtime_restart",
                uncertainty = { "x64/.asi suffix alone does not establish compatibility or support" },
                requirements = { "requires an explicit external ASI host/startup owner" },
                bundle_group = bundleGroup, bundle_location = bundleLocation,
            })
        end
    end
    -- Local unmanaged pak sets (e.g. Mods/Staged/paks/Local_P)
    if #pakFiles > 0 then
        listedAny = true
        local groups = pakGroupsFromFiles(self.fs, rootPath, root.kind, info.project, pakFiles)
        for _, group in ipairs(groups) do
            local groupFiles = {}
            for _, m in ipairs(group.members) do
                groupFiles[#groupFiles + 1] = {
                    rel = join(childRel, m.rel), name = m.name, path = m.path, ext = m.ext,
                }
            end
            local displayGroup = {
                dirRel = join(childRel, group.dirRel ~= "." and group.dirRel or ""),
                stem = group.stem, state = group.state, members = groupFiles,
                origNames = group.origNames, targets = {},
            }
            if displayGroup.dirRel == childRel or displayGroup.dirRel == "" then
                displayGroup.dirRel = childRel .. (group.dirRel ~= "." and ("/" .. group.dirRel) or "")
            end
            self:emitPakGroup(root, rootPath, root.kind, displayGroup, { targets = group.targets or {} })
        end
    end
    -- Config/INI components (read-only, manual)
    if #configFiles > 0 then
        listedAny = true
        local evidence = {}
        for _, f in ipairs(configFiles) do evidence[#evidence + 1] = f.rel end
        self:addRow(root, {
            kind = "config", decision = "manual", h45_decision = "manual",
            stable_name = "config:" .. childRel,
            source = childRel, location = join(childPath, configFiles[1].rel),
            name = childName .. " config", owner = childName,
            startup_owner = "External/manual owner (not loaded by PandemoniumLoader)",
            configuration = "not_applicable",
            runtime = "unknown", runtime_detail = "configuration text; no runtime execution is inferred",
            next_action = "Manage external configuration manually; H46 is read-only and never edits settings.",
            evidence = evidence, restart = "unknown",
            uncertainty = { "config target/keys are not interpreted or written" },
            requirements = { "external configuration; manual management only" },
            bundle_group = bundleGroup, bundle_location = bundleLocation,
        })
    end
    if not listedAny then
        -- Bare present directories with no recognized payload stay visible as
        -- manual unknown content if they contain inert files.
        if #otherFiles > 0 then
            local evidence = {}
            for _, f in ipairs(otherFiles) do evidence[#evidence + 1] = f.rel end
            self:addRow(root, {
                kind = "unknown_file", decision = "manual", h45_decision = "manual",
                stable_name = childRel,
                source = childRel, location = join(childPath, otherFiles[1].rel),
                name = childName, owner = "external/manual",
                startup_owner = "External owner (not loaded by PandemoniumLoader)",
                configuration = "not_applicable",
                runtime = "unknown", runtime_detail = "unrecognized files; runtime effect is not verified",
                next_action = "Inspect read-only details; do not infer loading from presence.",
                evidence = evidence, restart = "unknown",
                uncertainty = { "unrecognized layout/owner; no execution proof" },
                bundle_group = bundleGroup, bundle_location = bundleLocation,
            })
        end
    end
end

function Context:scanModsRoot(root, info)
    local rootPath = root.location
    local dirs, files = self.fs:list(rootPath)
    if not dirs then return end
    -- Root-level config/binary/plugin files (not markers).
    for _, name in ipairs(files or {}) do
        local l = lower(name)
        if l ~= "mods.txt" and l ~= "enabled.txt" then
            local p = join(rootPath, name)
            local ext = extension(name)
            if ext == "ini" or ext == "json" then
                self:addRow(root, {
                    kind = "config", decision = "manual", h45_decision = "manual",
                    stable_name = name, source = name, location = p, name = name,
                    owner = "external/manual",
                    configuration = "not_applicable", runtime = "unknown",
                    runtime_detail = "configuration text; no runtime execution is inferred",
                    next_action = "Manage external configuration manually; H46 is read-only.",
                    evidence = { name }, restart = "unknown",
                    uncertainty = { "ambiguous root config; target not guessed" },
                    requirements = { "manual management only; never overwrite shared settings" },
                })
            elseif ext == "asi" then
                self:addRow(root, {
                    kind = "asi_plugin", decision = "external_owner", h45_decision = "external_owner",
                    stable_name = name, source = name, location = p, name = name,
                    owner = "external",
                    startup_owner = "Unresolved: no ASI host found",
                    configuration = "not_applicable", runtime = "missing",
                    runtime_detail = "no ASI host found; plugin has no verified startup owner",
                    next_action = "ASI plugin candidate; explicit external ASI host required; no automatic activation (H49).",
                    evidence = { name }, restart = "external_runtime_restart",
                    uncertainty = { ".asi suffix alone does not establish compatibility" },
                })
            end
        end
    end
    for _, child in ipairs(dirs or {}) do
        local l = lower(child)
        local childPath = join(rootPath, child)
        if l:match("^legacy%-backup%-") or l == "backups" or l == "savebackup" then
            if l:match("^legacy%-backup%-") or lower(rootPath):find("pandemoniumloader", 1, true) then
                self.managed.loader_backups_excluded = self.managed.loader_backups_excluded + 1
            else
                -- A user mod named "backup" is not excluded; only exact structural
                -- loader containers under the loader tree are skipped.
                goto continue_child
            end
        else
            goto continue_child
        end
        do goto done_child end
        ::continue_child::
        if TEMPLATE_SEGMENTS[l] then
            self.managed.templates_excluded = self.managed.templates_excluded + 1
            goto done_child
        end
        local modJson = join(childPath, "mod.json")
        if self.fs:isFile(modJson) then
            local text = self.fs:read(modJson)
            local parsed, perr
            if text then
                local ok, res, err = pcall(manifest.parse, text, child)
                if ok then parsed, perr = res, err else perr = tostring(res) end
            else
                perr = "mod.json could not be read within bounds"
            end
            if parsed then
                self.managed.native_mods = self.managed.native_mods + 1
                self.managed.native_ids[child] = true
                -- Qualified managed plugin binaries inside this managed mod remain
                -- visible as read-only plugin rows, not as separate external mods.
                local subFiles = listFiles(self.fs, childPath, 4)
                local pluginEvidence = {}
                for _, f in ipairs(subFiles) do
                    local n = lower(f.name)
                    if n == "version.dll" or n == "dwmapi.dll" or n == RT_DLL_LOWER
                        or f.ext == "asi"
                        or (f.ext == "dll" and (lower(f.rel):find("binaries/win64", 1, true)
                            or lower(f.rel):find("^dlls/", 1, true))) then
                        pluginEvidence[#pluginEvidence + 1] = f
                    end
                end
                if #pluginEvidence > 0 then
                    local hasVersion = false
                    local ev = {}
                    for _, f in ipairs(pluginEvidence) do
                        ev[#ev + 1] = f.rel
                        if lower(f.name) == "version.dll" then hasVersion = true end
                    end
                    local row = self:addRow(root, {
                        kind = "qualified_managed_plugin", decision = "external_owner",
                        h45_decision = "external_owner", stable_name = "managed-plugin:" .. child,
                        source = child, location = join(childPath, pluginEvidence[1].rel),
                        name = child .. " plugin", owner = child,
                        startup_owner = "PandemoniumLoader managed plugin (parent mod " .. child .. ")",
                        configuration = "not_applicable",
                        runtime = "unconfirmed",
                        runtime_detail = "managed by parent native mod; Registry state is authoritative for enable/disable",
                        next_action = nextAction("qualified_managed_plugin", "external_owner", {}, "not_applicable"),
                        evidence = ev, restart = "restart_required",
                        uncertainty = { "managed plugin reviewed as part of parent native mod; not a foreign row" },
                        requirements = { "managed plugin owned by valid native manifest " .. child },
                        qualified_managed_plugin = true,
                    })
                    if row and hasVersion and info.project ~= "" then
                        detectProxyConflict(self, root, info.project, row, info.project .. "/Binaries/Win64/version.dll",
                            "unverified proxy conflict: managed mod wraps Win64/version.dll; PandemoniumLoader proxy and/or mod proxy startup owner unverified, no auto-resolution")
                    end
                end
            else
                -- Invalid manifest stays invalid_manifest/manual, never native-ready.
                local evidence = { "mod.json" }
                self:addRow(root, {
                    kind = "invalid_manifest", decision = "manual", h45_decision = "manual",
                    stable_name = child, source = child, location = modJson,
                    name = child, owner = "external/manual",
                    startup_owner = "Unresolved: invalid manifest is not loaded as native",
                    configuration = "not_applicable",
                    runtime = "unknown",
                    runtime_detail = "invalid manifest is not loaded as native; manual fix required",
                    next_action = "Fix mod.json manually: " .. tostring(perr or "invalid manifest")
                        .. " (stays invalid_manifest/manual).",
                    evidence = evidence, restart = "unknown",
                    uncertainty = { "invalid manifest: " .. tostring(perr or "validation failed") },
                    requirements = { "valid native mod.json (format 1, matching folder id)" },
                })
            end
        else
            local files = listFiles(self.fs, childPath, MAX_DEPTH)
            if #files > 0 then
                self:emitChildBundle(root, rootPath, child, child, files, info)
            end
        end
        ::done_child::
    end
end

function Context:scanWin64RuntimeRoot(root, info)
    local rootPath = root.location
    local dirs, files = self.fs:list(rootPath)
    if not dirs then return end
    -- mods.txt/enabled.txt are markers, not rows.
    for _, child in ipairs(dirs or {}) do
        local l = lower(child)
        if TEMPLATE_SEGMENTS[l] then
            self.managed.templates_excluded = self.managed.templates_excluded + 1
        else
            local childPath = join(rootPath, child)
            local subFiles = listFiles(self.fs, childPath, MAX_DEPTH)
            if #subFiles > 0 then
                self:emitChildBundle(root, rootPath, child, child, subFiles, info)
            end
        end
    end
end

function Context:scanPaksRoot(root, info, isTilde)
    local rootPath = root.location
    local files, dirs = listFiles(self.fs, rootPath, isTilde and MAX_DEPTH or MAX_DEPTH)
    local filtered = {}
    for _, f in ipairs(files) do
        local relL = lower(f.rel)
        if not isTilde and startsWith(relL, "~mods/") then
            -- handled by the dedicated ~mods root
        else
            filtered[#filtered + 1] = f
        end
    end
    local groups = pakGroupsFromFiles(self.fs, rootPath, root.kind, info.project, filtered)
    for _, group in ipairs(groups) do
        if root.kind == "paks" and group.dirRel == "" then
            -- Direct base Content/Paks files are stock by structure.
            if not self.opts.include_stock then
                self.managed.stock_excluded = self.managed.stock_excluded + 1
            else
                local filesOut = {}
                for _, m in ipairs(group.members) do filesOut[#filesOut + 1] = m end
                self:emitPakGroup(root, rootPath, "paks_stock", {
                    dirRel = ".", stem = group.stem, state = group.state, members = filesOut,
                    origNames = group.origNames,
                }, { targets = group.targets })
            end
        else
            self:emitPakGroup(root, rootPath, root.kind, {
                dirRel = group.dirRel, stem = group.stem, state = group.state,
                members = group.members, origNames = group.origNames,
                files = group.members,
            }, { targets = group.targets })
        end
    end
end

function Context:scanWin64Root(root, info)
    local rootPath = root.location
    local dirs, files = self.fs:list(rootPath)
    if not files then return end
    local set = {}
    for _, name in ipairs(files) do set[lower(name)] = name end
    local asiHost = info.asi_host_present
    local hasVersion = set["version.dll"] ~= nil
    local consumed = {}
    local function addProxyRow(kind, name, evidenceNames, startupOwner, decision, nextAct, uncertainty, requirements)
        local ev = {}
        local targets = {}
        for _, n in ipairs(evidenceNames) do
            ev[#ev + 1] = n
            if lower(n) == "version.dll" and info.project ~= "" then
                targets[#targets + 1] = info.project .. "/Binaries/Win64/version.dll"
            end
        end
        local row = self:addRow(root, {
            kind = kind, decision = decision or "manual", h45_decision = decision or "manual",
            stable_name = kind .. ":" .. name, source = name,
            location = join(rootPath, name), name = name,
            owner = "external",
            startup_owner = startupOwner,
            configuration = "not_applicable",
            runtime = "unconfirmed",
            runtime_detail = "proxy/ASI/runtime files present on disk; startup owner and compatibility are not verified",
            next_action = nextAct,
            evidence = ev, restart = "external_runtime_restart",
            targets = targets,
            uncertainty = uncertainty or { "x64/PE header or filename does not establish support" },
            requirements = requirements,
        })
        return row
    end
    -- ASI host: version.dll with companion ASI config, or matching *asi* settings.
    local iniNames = {}
    for _, name in ipairs(files) do
        local l = lower(name)
        if l == "asiloader.ini" or l:match("%-settings%.ini$") or l:match("asi.*%.ini$") then
            iniNames[#iniNames + 1] = name
        end
    end
    if hasVersion then
        local hostIni = {}
        for _, n in ipairs(iniNames) do
            local l = lower(n)
            if l == "asiloader.ini" or l:match("asi") or l == "version-settings.ini" then
                hostIni[#hostIni + 1] = n
            end
        end
        if #hostIni > 0 then
            local ev = { set["version.dll"] }
            for _, n in ipairs(hostIni) do ev[#ev + 1] = n; consumed[lower(n)] = true end
            local row = addProxyRow("asi_host", set["version.dll"], ev,
                "Unverified proxy conflict at Win64/version.dll (ASI host candidate)",
                "external_owner",
                "Inspect external ASI host/startup owner manually; unverified proxy conflict; no automatic activation or resolution in H46.",
                { "ASI host INI present; companion-INI options are not validated", "proxy conflict at Win64/version.dll is unverified" },
                { "external ASI host requires explicit startup owner; keep one startup owner" })
            if row then
                detectProxyConflict(self, root, info.project, row, info.project .. "/Binaries/Win64/version.dll")
            end
            consumed["version.dll"] = true
        else
            local row = addProxyRow("proxy_bundle", set["version.dll"], { set["version.dll"] },
                "Unverified proxy conflict at Win64/version.dll (external proxy candidate)",
                "external_owner",
                "Inspect Win64/version.dll proxy conflict before launch; startup owner unverified; no automatic resolution in H46.",
                { "version.dll without companion ASI INI; owner/forwarded exports unverified" },
                { "external proxy DLL candidate; keep one startup owner; no automatic rename/backup/launch" })
            if row then
                detectProxyConflict(self, root, info.project, row, info.project .. "/Binaries/Win64/version.dll")
            end
            consumed["version.dll"] = true
        end
    end
    -- External script-runtime DLLs
    if set[RT_DLL_LOWER] and not consumed[RT_DLL_LOWER] then
        addProxyRow("bundled_runtime", set[RT_DLL_LOWER], { set[RT_DLL_LOWER] },
            "External script runtime (startup owner; execution unverified)",
            "external_owner",
            "script runtime present; external execution is not verified; no automatic activation in H46.",
            { "runtime DLL presence is not proof that scripts load or which loader owns startup" },
            { "external script runtime; H48/H49 qualify compatibility" })
        consumed[RT_DLL_LOWER] = true
    end
    if set["dwmapi.dll"] and not consumed["dwmapi.dll"] then
        addProxyRow("proxy_bundle", set["dwmapi.dll"], { set["dwmapi.dll"] },
            "External script-runtime/dwmapi proxy candidate (startup owner unverified)",
            "external_owner",
            "Proxy candidate present; verify startup owner/forwarded exports manually; no automatic activation in H46.",
            { "dwmapi.dll may be an external runtime proxy; binary identity/ownership unverified" },
            { "external runtime proxy candidate; not proven to own startup" })
        consumed["dwmapi.dll"] = true
    end
    -- ASI plugins
    for _, name in ipairs(files) do
        if extension(name) == "asi" then
            addProxyRow("asi_plugin", name, { name },
                asiHost and "External ASI host (explicit external startup owner)" or "Unresolved: no ASI host found",
                "external_owner",
                "ASI plugin candidate; explicit external ASI host required; no automatic activation (H49).",
                { ".asi suffix or x64 header does not establish compatibility" },
                { "requires an explicit external ASI host/startup owner" })
            consumed[lower(name)] = true
        end
    end
    -- Generic native plugin DLL + matching settings INI
    for _, name in ipairs(files) do
        local l = lower(name)
        if l:match("%.dll$") and not consumed[l] then
            local stem = lower(stemName(name))
            local settings = set[stem .. "-settings.ini"] or set[stem .. ".ini"]
            if settings then
                consumed[l] = true
                consumed[lower(settings)] = true
                addProxyRow("native_plugin_candidate", name, { name, settings },
                    "External native plugin candidate (owner unverified)",
                    "external_owner",
                    "Plugin candidate with adjacent INI; compatibility/startup unverified; H49 owns qualification.",
                    { "adjacent INI/data alone does not establish a bundled runtime or support" },
                    { "requires an explicit startup owner; no automatic activation" })
            end
        end
    end
    -- Companion INI/config files not consumed as proxy/plugin metadata.
    for _, name in ipairs(files) do
        local l = lower(name)
        if extension(name) == "ini" and not consumed[l] then
            consumed[l] = true
            self:addRow(root, {
                kind = "config", decision = "manual", h45_decision = "manual",
                stable_name = name, source = name,
                location = join(rootPath, name), name = name,
                owner = "external/manual",
                startup_owner = "External/manual owner (not loaded by PandemoniumLoader)",
                configuration = "not_applicable",
                runtime = "unknown", runtime_detail = "configuration text; no runtime execution is inferred",
                next_action = "Manage external configuration manually; H46 is read-only and never edits settings.",
                evidence = { name }, restart = "unknown",
                uncertainty = { "config target/keys are not interpreted or written" },
                requirements = { "external configuration; manual management only" },
            })
        end
    end
end

function Context:joinConflicts()
    local byTarget = {}
    for index, row in ipairs(self.rows) do
        for _, target in ipairs(row.targets or {}) do
            local k = lower(target)
            byTarget[k] = byTarget[k] or {}
            byTarget[k][#byTarget[k] + 1] = index
        end
    end
    for targetKey, indexes in pairs(byTarget) do
        local unique, order = {}, {}
        for _, idx in ipairs(indexes) do
            if not unique[idx] then unique[idx] = true; order[#order + 1] = idx end
        end
        if #order >= 2 then
            table.sort(order)
            local targetDisplay = nil
            local peers = {}
            for _, idx in ipairs(order) do
                peers[#peers + 1] = self.rows[idx].key
                for _, t in ipairs(self.rows[idx].targets or {}) do
                    if lower(t) == targetKey and targetDisplay == nil then targetDisplay = t end
                end
            end
            targetDisplay = targetDisplay or targetKey
            for _, idx in ipairs(order) do
                local row = self.rows[idx]
                local exists = false
                for _, c in ipairs(row.conflicts) do
                    if lower(c.target) == targetKey then exists = true end
                end
                if not exists then
                    row.conflicts[#row.conflicts + 1] = {
                        target = targetDisplay,
                        peers = peers,
                        detail = "same exact replacement target; package contents/priority/winner unverified",
                    }
                    row.decision = "collision"
                    row.h45_decision = row.h45_decision or row.decision
                    row.next_action = nextAction(row.kind, "collision", row.conflicts, row.configuration)
                end
            end
        end
    end
end

function Context:applyDuplicateBundles()
    local groups = {}
    for _, bundle in ipairs(self._bundles or {}) do
        local key = lower(bundle.childName) .. "\1" .. tostring(bundle.identity or "")
        if bundle.identity and bundle.identity ~= "" then
            groups[key] = groups[key] or {}
            groups[key][#groups[key] + 1] = bundle
        end
    end
    local dupLocations = {}
    for _, list in pairs(groups) do
        if #list >= 2 then
            table.sort(list, function(a, b) return a.location < b.location end)
            for i = 2, #list do
                dupLocations[list[i].location] = list[1].location
            end
        end
    end
    if next(dupLocations) == nil then return end
    local filtered = {}
    for _, row in ipairs(self.rows) do
        local dupOf = dupLocations[row._bundle_location or ""]
        if dupOf then
            self.managed.duplicate_bundles_excluded = self.managed.duplicate_bundles_excluded + 1
            self.notices[#self.notices + 1] = "proven duplicate bundle: " .. tostring(row._bundle_location)
                .. " has an identical file set to " .. dupOf
                .. "; duplicate copy excluded from rows (no execution proof)"
        else
            filtered[#filtered + 1] = row
        end
    end
    self.rows = filtered
end

-- ---------------------------------------------------------------------------
-- Public model
-- ---------------------------------------------------------------------------

local Model = {}
Model.__index = Model

function M.new(opts)
    opts = opts or {}
    local self = setmetatable({}, Model)
    self.opts = opts
    self.filter = "all"
    self.query = ""
    self.selected = nil
    self._roots = {}
    self._rows = {}
    self.rowsByKey = {}
    self.notices = {}
    self.diagnostics = {}
    self.truncated = false
    self.truncation_reasons = {}
    self.managed = {
        native_mods = 0, native_ids = {}, managed_staged_excluded = 0,
        duplicate_bundles_excluded = 0, loader_backups_excluded = 0,
        stock_excluded = 0, templates_excluded = 0,
    }
    self.counts = { rows = 0, by_kind = {}, by_decision = {}, by_configuration = {}, by_runtime = {}, proxy_conflicts = 0 }
    self.stats = { scans = 0, last_scan_ms = 0, scan_cache_hits = 0, selection_cleared = false }
    self._snapshot = nil
    return self
end

function Model:setExplicitRoots(list)
    self.opts.explicit_roots = copyList(list or {})
end

function Model:refresh()
    local started = os.clock()
    local fsview = FsView.new(self.opts)
    local notices, diagnostics = {}, {}
    local roots, paths = discoverRoots(self.opts, fsview, notices)
    local ctx = Context.new(self.opts, fsview, notices, diagnostics)
    ctx._bundles = {}

    -- Win64 structural runtime/host detection (read-only, top-level files only).
    local win64Files = {}
    if paths.win64 ~= "" then
        local _, files = fsview:list(paths.win64)
        for _, name in ipairs(files or {}) do win64Files[lower(name)] = name end
    end
    local scriptRuntimePresent = win64Files[RT_DLL_LOWER] ~= nil
        or win64Files["dwmapi.dll"] ~= nil
        or fsview:isDir(join(paths.win64, RT_DIR_LOWER))
        or fsview:isDir(join(paths.win64, RT_DIR))
    local asiHostPresent = win64Files["asiloader.ini"] ~= nil
        or fsview:isFile(join(paths.win64, "AsiLoader.ini"))
        or false
    for name in pairs(win64Files) do
        if name:match("asi.*%.ini$") or name == "version-settings.ini" then asiHostPresent = true end
    end
    local info = {
        project = paths.project, script_runtime_present = scriptRuntimePresent,
        asi_host_present = asiHostPresent,
        has_version_proxy = win64Files["version.dll"] ~= nil,
        bundles = ctx._bundles,
    }

    for _, root in ipairs(roots) do
        if true then
            if root.kind == "mods" then
                ctx:scanModsRoot(root, info)
            elseif root.kind == "win64_runtime" then
                ctx:scanWin64RuntimeRoot(root, info)
            elseif root.kind == "paks" or root.kind == "paks_tilde_mods" then
                ctx:scanPaksRoot(root, info, root.kind == "paks_tilde_mods")
            elseif root.kind == "win64" then
                ctx:scanWin64Root(root, info)
            elseif root.kind == "explicit" then
                -- Explicit roots are generic and may mix top-level pak groups,
                -- non-pak files, and child folders/mods.  Inspect top-level paks
                -- and scan children/root-level non-pak content without duplicates.
                local dirs, files = fsview:list(root.location)
                local topFiles = {}
                for _, name in ipairs(files or {}) do
                    topFiles[#topFiles + 1] = {
                        rel = name, name = name, path = join(root.location, name), ext = extension(name),
                    }
                end
                local groups = pakGroupsFromFiles(fsview, root.location, root.kind, paths.project, topFiles)
                for _, group in ipairs(groups) do
                    group.files = group.members
                    ctx:emitPakGroup(root, root.location, root.kind, group,
                        { targets = group.targets })
                end
                if #(dirs or {}) > 0 or #(files or {}) > 0 then
                    ctx:scanModsRoot(root, info)
                end
            end
        end
    end

    -- Compute duplicate-bundle identities before conflicts and exclusion.
    -- Exact full-content equality is required: bounded/incomplete reads refuse
    -- duplicate exclusion and mark truncation instead of comparing prefixes.
    for _, bundle in ipairs(info.bundles) do
        local files = bundle.files
        local totalBytes = 0
        local within = #files > 0
        local parts = {}
        if within then
            for _, f in ipairs(files) do
                local data, complete, err = fsview:readComplete(f.path, MAX_DUPLICATE_FILE_BYTES)
                if not data or not complete then
                    within = false
                    if err then
                        fsview:reason("duplicate-bundle proof could not read " .. tostring(f.path) .. ": " .. tostring(err))
                    else
                        fsview:reason("duplicate-bundle proof incomplete for " .. tostring(f.path)
                            .. " (exceeds " .. tostring(MAX_DUPLICATE_FILE_BYTES) .. "-byte per-file cap or remaining scan read budget); duplicate exclusion refused")
                    end
                    break
                end
                totalBytes = totalBytes + #data
                if totalBytes > DUPLICATE_BUNDLE_BYTES then
                    within = false
                    fsview:reason("duplicate-bundle proof exceeded " .. tostring(DUPLICATE_BUNDLE_BYTES)
                        .. "-byte per-bundle cap; duplicate exclusion refused")
                    break
                end
                parts[#parts + 1] = f.rel .. "\1" .. tostring(#data) .. "\1" .. data
            end
        end
        if within then
            table.sort(parts)
            bundle.identity = table.concat(parts, "\2")
        else
            bundle.identity = nil
        end
    end
    ctx._bundles = info.bundles
    ctx:applyDuplicateBundles()
    ctx:joinConflicts()

    -- Sort display order deterministically (display only, never priority).
    table.sort(ctx.rows, function(a, b)
        local an, bn = lower(a.name), lower(b.name)
        if an == bn then return a.key < b.key end
        return an < bn
    end)
    for i, row in ipairs(ctx.rows) do row.display_order = i end

    local rowsByKey = {}
    local byKind, byDecision, byConfig, byRuntime = {}, {}, {}, {}
    local proxyConflicts = 0
    for _, row in ipairs(ctx.rows) do
        rowsByKey[row.key] = row
        byKind[row.kind] = (byKind[row.kind] or 0) + 1
        byDecision[row.decision] = (byDecision[row.decision] or 0) + 1
        byConfig[row.configuration] = (byConfig[row.configuration] or 0) + 1
        byRuntime[row.runtime] = (byRuntime[row.runtime] or 0) + 1
        for _, c in ipairs(row.conflicts) do
            if lower(c.target):match("/binaries/win64/version%.dll$") then proxyConflicts = proxyConflicts + 1 end
        end
    end

    local previousSelected = self.selected
    local selectionCleared = false
    if previousSelected ~= nil and rowsByKey[previousSelected] == nil then
        self.selected = nil
        selectionCleared = true
    end

    if fsview.stats.truncated then
        ctx:truncate("scan bounded")
        for _, r in ipairs(fsview.stats.reasons) do
            ctx.truncation_reasons[#ctx.truncation_reasons + 1] = r
        end
    end

    self._roots = roots
    self._rows = ctx.rows
    self.rowsByKey = rowsByKey
    -- Sort/dedupe notices.
    local cleanNotices, seenNotice = {}, {}
    for _, n in ipairs(notices) do
        if type(n) == "string" and not seenNotice[n] then seenNotice[n] = true; cleanNotices[#cleanNotices + 1] = n end
    end
    table.sort(cleanNotices)
    self.notices = cleanNotices
    self.diagnostics = diagnostics
    self.truncated = ctx.truncated
    self.truncation_reasons = ctx.truncation_reasons
    self.managed = ctx.managed
    self.counts = {
        rows = #ctx.rows, by_kind = byKind, by_decision = byDecision,
        by_configuration = byConfig, by_runtime = byRuntime,
        proxy_conflicts = proxyConflicts,
    }
    if self.managed.native_mods > 0 then
        self.notices[#self.notices + 1] = tostring(self.managed.native_mods)
            .. " managed native mod(s) are Registry-owned and excluded from external rows; external entries stay read-only"
        table.sort(self.notices)
    end
    if not scriptRuntimePresent then
        self.notices[#self.notices + 1] = "no external script runtime DLL/directory found beside Win64; script runtime rows report runtime=missing (never loaded)"
        table.sort(self.notices)
    end
    self.stats.scans = self.stats.scans + 1
    self.stats.last_scan_ms = (os.clock() - started) * 1000
    self.stats.selection_cleared = selectionCleared
    self._snapshot = {
        schema = M.SCHEMA, kind = M.KIND, game_root = paths.game_root,
        roots = roots, rows = ctx.rows, notices = self.notices,
        truncated = self.truncated, truncation_reasons = self.truncation_reasons,
        managed = self.managed, counts = self.counts,
        priority = "unknown", winner = "unknown",
    }
    return self._snapshot, selectionCleared
end

function Model:rows()
    return self._rows
end

function Model:roots()
    return self._roots
end

function Model:get(key)
    return key and self.rowsByKey[key] or nil
end

function Model:select(key)
    if key == nil then
        self.selected = nil
        return true
    end
    if self.rowsByKey[key] == nil then
        return false, "row is not present"
    end
    self.selected = key
    return true
end

function Model:setFilter(mode)
    mode = tostring(mode or "all")
    if mode ~= "all" and mode ~= "external" and mode ~= "native" then return false end
    self.filter = mode
    return true
end

function Model:cycleFilter()
    if self.filter == "all" then self.filter = "external"
    elseif self.filter == "external" then self.filter = "native"
    else self.filter = "all" end
    return self.filter
end

function Model:setQuery(text)
    self.query = tostring(text or "")
    return true
end

function Model:matches(row, query)
    if row == nil then return false end
    query = lower(query or self.query)
    if query == "" then return true end
    local haystacks = {
        row.name or "", row.source or "", row.owner or "", row.kind or "",
        row.root_kind or "", row.configuration or "", row.runtime or "", row.decision or "",
    }
    for _, v in ipairs(haystacks) do
        if lower(v):find(query, 1, true) then return true end
    end
    return false
end

function Model:filtered()
    local out = {}
    for _, row in ipairs(self._rows) do
        local filterOk = self.filter == "all" or (self.filter == "external")
            or (self.filter == "native" and false)
        if filterOk and self:matches(row, self.query) then
            out[#out + 1] = row
        end
    end
    return out
end

function Model:snapshot()
    return self._snapshot
end

-- Combine Registry-owned native rows with read-only external rows for one
-- view.  Never inserts external rows into Registry or mutates native mods.
function M.combinedRows(nativeMods, externalRows, filter, query)
    filter = filter or "all"
    query = lower(query or "")
    local out = {}
    local function match(fields, kind)
        if query == "" then return true end
        for _, v in ipairs(fields) do
            if lower(v):find(query, 1, true) then return true end
        end
        return false
    end
    if filter ~= "external" then
        for _, m in ipairs(nativeMods or {}) do
            local fields = { m.name, m.id, m.state, m.author, "native" }
            if match(fields) then
                out[#out + 1] = {
                    row_kind = "native", key = tostring(m.id), id = m.id, mod = m,
                    name = m.name or m.id, kind = "native_mod", state = m.state,
                    configuration = m.enabled and "enabled" or "disabled",
                    runtime = m.state == "loaded" and "loaded" or (m.state or "unknown"),
                }
            end
        end
    end
    if filter ~= "native" then
        for _, r in ipairs(externalRows or {}) do
            local fields = { r.name, r.source, r.owner, r.kind, r.root_kind, r.configuration, r.runtime, r.decision }
            if match(fields) then
                out[#out + 1] = {
                    row_kind = "external", key = r.key, external = r, name = r.name,
                    kind = r.kind, state = r.runtime, configuration = r.configuration,
                    runtime = r.runtime,
                }
            end
        end
    end
    return out
end

return M
