local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.assets: Mod.assets, one dispatcher for replacing and adding game assets from loose files.
--
-- The dispatcher picks the implementation from the replacement file's extension:
--   images   .png .jpg .jpeg .bmp .tga  -> ImportTexture + ReplaceReferences
--   audio    .wav .ogg .mp3 .flac       -> Mod.audio.replace
--   video    .mp4                       -> Mod.media.replace (api/media.lua)
--   text     .json                      -> rows added through Mod.text
--
-- Meshes, animations and other cooked assets cannot be created from a loose file at runtime; those
-- need a content pak. The module says so instead of pretending to support them.
--
-- Everything fails soft: engine globals are looked up lazily, every UObject/native call is pcall
-- protected, and problems are logged once per feature (or per call for arguments) and returned as
-- nil, err. Pure helpers live on M and are unit tested without the game.
local log = require("core.log")
local coreFs = require("core.fs")
local loaderPaths = require("core.paths")
local textMod = require("api.text")
local engine = require("api.engine_util")
local mediaMod = require("api.media")
local overlayMod = require("api.overlay")

local M = {}
M.apiVersion = require("core.version")

-- Engine names/classes that are not proven in docs/GAME_SYSTEMS.md. Used through pcall; a failure
-- only disables the related feature (warned once).
local PATHS = {
    -- Common objects that hold texture references. Watching them lets a replacement reach objects
    -- created after replace() was called (data assets, material instances, UMG images).
    imageWatchers = {
        "/Script/Bacchus.BCS_DrinkDataAsset",      -- untested class path (cooked asset class)
        "/Script/Bacchus.BCS_SkillItemDataAsset",  -- untested class path (cooked asset class)
        "/Script/Engine.MaterialInstanceDynamic",  -- untested exact reflection name
        "/Script/UMG.Image",                       -- untested exact reflection name
    },
    throttleMs = 200,
    maxDepth = 12,
}

local IMAGE_EXT = { png = true, jpg = true, jpeg = true, bmp = true, tga = true }
local AUDIO_EXT = { wav = true, ogg = true, mp3 = true, flac = true }
local VIDEO_EXT = { mp4 = true }
local EXPORT_PROJECT = "pukey_goddess_shot_trick"

local S = {
    textures = {}, -- absolute path -> Texture2D
    handles = {},  -- active replacement handles, in creation order
    added = {},    -- name -> { kind, value, file, modId, claim }
    owner = {},    -- target -> modId when no shared conflict registry is available
    watch = { installed = false, pending = false, trigger = nil, throttleMs = PATHS.throttleMs },
    warned = {},
    overlayCache = nil, -- nil = unread, false = absent/invalid, table = { dir, videos }
    cachedVideoLogged = false,
}

---------------------------------------------------------------------------------------------------
-- small helpers
---------------------------------------------------------------------------------------------------
local globalFn, valid, fullName, objectName = engine.globalFn, engine.valid, engine.fullName, engine.objectName
local gameThread, delay, findAll, findFirst = engine.gameThread, engine.delay, engine.findAll, engine.findFirst

-- Absolute path for a path relative to the game's working directory. Uses the engine's own path
-- library (the loader runs inside the game process), with PWD as a last resort.
local function absolutePath(p)
    if type(p) ~= "string" or p == "" then return nil end
    if p:sub(1, 1) == "/" or p:match("^%a:[/\\]") then return p end
    local sf = globalFn("StaticFindObject")
    if sf then
        local ok, bpl = pcall(sf, "/Script/Engine.Default__BlueprintPathsLibrary")
        if ok and valid(bpl) then
            local okC, full = pcall(function() return bpl:ConvertRelativePathToFull(p, "") end)
            if okC then
                if type(full) ~= "string" then
                    local okS, s = pcall(function() return full:ToString() end)
                    if okS then full = s end
                end
                if type(full) == "string" and full ~= "" then return full end
            end
        end
    end
    local pwd = os.getenv("PWD")
    if type(pwd) == "string" and pwd ~= "" then
        return pwd:gsub("\\", "/"):gsub("/+$", "") .. "/" .. p:gsub("\\", "/")
    end
    return p
end

local function resolveModFile(fs, dir, rel)
    if type(rel) ~= "string" or rel == "" then return nil, "no file name" end
    local candidate
    if rel:sub(1, 1) == "/" or rel:match("^%a:[/\\]") then candidate = rel
    else candidate = coreFs.join(dir or "", rel) end
    if fs and type(fs.exists) == "function" and not fs.exists(candidate) then
        return nil, "file not found: " .. candidate
    end
    return absolutePath(candidate)
end

---------------------------------------------------------------------------------------------------
-- pure helpers (unit tested)
---------------------------------------------------------------------------------------------------

-- Lower-case extension without the dot, or nil.
function M.extension(path)
    if type(path) ~= "string" then return nil end
    local ext = path:match("%.([%w]+)%s*$")
    return ext and ext:lower() or nil
end

-- "image" | "audio" | "video" | "text" | nil, err
function M.kindOfFile(path)
    local ext = M.extension(path)
    if not ext then return nil, "no file extension: " .. tostring(path) end
    if IMAGE_EXT[ext] then return "image" end
    if AUDIO_EXT[ext] then return "audio" end
    if VIDEO_EXT[ext] then return "video" end
    if ext == "json" then return "text" end
    return nil, string.format(
        "unsupported asset type '.%s': meshes, animations and other cooked assets must be shipped in a pak " ..
        "(put the .pak/.utoc/.ucas files in the mod's paks/ folder and restart)", ext)
end

local function stripExtension(path)
    local p = tostring(path or ""):gsub("\\", "/")
    return (p:gsub("%.[^%./]+$", ""))
end

-- pak_extract preserves the project mount and ue_convert changes the file extension in place.
local function exportContentPath(path)
    if type(path) ~= "string" then return nil end
    local rel = path:gsub("\\", "/"):gsub("^/+", ""):gsub("^%./", "")
    local _, projectEnd = ("/" .. rel:lower()):find("/" .. EXPORT_PROJECT .. "/content/", 1, true)
    if projectEnd then return rel:sub(projectEnd) end
    local _, replaceContentEnd = ("/" .. rel:lower()):find("/replace/content/", 1, true)
    if replaceContentEnd then return rel:sub(replaceContentEnd) end
    if rel:lower():sub(1, 14) == "assets_export/" then rel = rel:sub(15) end
    if rel:lower():sub(1, 8) == "content/" then return rel:sub(9) end
end

-- When replaceFromFolder starts inside a direct documented layout (Game/..., voice/ or
-- text/), return the consumed layout prefix so each relative file still maps to its target.
local function directLayoutPrefix(folder)
    if type(folder) ~= "string" then return nil end
    local norm = folder:gsub("\\", "/"):gsub("^/+", ""):gsub("/+$", "")
    if norm == "" then return nil end
    local padded = "/" .. norm .. "/"
    local lower = padded:lower()
    -- Prefer the layout below a replace/ folder; an absolute path may contain unrelated
    -- parent segments such as a directory named Game.
    local replaceAt = lower:find("/replace/", 1, true)
    local searchFrom = replaceAt and (replaceAt + #"/replace/" - 1) or 1
    local first = nil
    for _, name in ipairs({ "game/", "voice/", "text/" }) do
        local at = lower:find("/" .. name, searchFrom, true)
        if at and (first == nil or at < first) then first = at end
    end
    if not first then return nil end
    return padded:sub(first + 1)
end

local function exportTarget(content, kind)
    if kind == "text" then
        return nil, "exported Content JSON contains DataTable rows; use text/<Group>.json for text replacements"
    end
    local stem = stripExtension(content)
    local name = stem:match("([^/]+)$")
    if not name then return nil, "empty exported asset path" end
    if kind == "video" or (kind == "audio" and stem:lower():match("^bacchus/audio/voice/")) then
        return name
    end
    return "/Game/" .. stem
end

-- Maps a file below the bulk-replacement folder to the game target it replaces.
--   Game/Bacchus/Art/UI/T_Drink.png  -> /Game/Bacchus/Art/UI/T_Drink
--   voice/BATTLE_WIN000_010.ogg      -> BATTLE_WIN000_010 (a voice key)
--   text/System.json                 -> text/System.json (rows; target is only a label)
-- Returns target, kind, err.
function M.targetFromRelative(rel)
    if type(rel) ~= "string" or rel == "" then return nil, nil, "empty path" end
    rel = rel:gsub("\\", "/"):gsub("^/+", "")
    local kind, kerr = M.kindOfFile(rel)
    if not kind then return nil, nil, kerr end
    local content = exportContentPath(rel)
    if content then
        local target, err = exportTarget(content, kind)
        if not target then return nil, nil, err end
        return target, kind
    end
    if rel:match("^[Gg]ame/") then
        local rest = stripExtension(rel:sub(6))
        if rest == "" then return nil, nil, "empty game path: " .. rel end
        return "/Game/" .. rest, kind
    end
    if rel:match("^[Vv]oice/") then
        if kind ~= "audio" then
            return nil, nil, "voice/ only accepts audio files (got " .. rel .. ")"
        end
        local key = stripExtension(rel:sub(7))
        if key == "" or key:find("/", 1, true) then
            return nil, nil, "voice files must be directly under voice/: " .. rel
        end
        return key, kind
    end
    if rel:match("^[Tt]ext/") then
        if kind ~= "text" then
            return nil, nil, "text/ only accepts .json files (got " .. rel .. ")"
        end
        return rel, kind
    end
    return nil, nil, "unrecognised layout '" .. rel ..
        "': use an exported Content path, Game/<asset path>.<ext>, voice/<KEY>.<ext> or text/<Group>.json"
end

-- Group for a text/*.json file whose base name is one of the game's text groups; else nil.
function M.groupFromRelative(rel)
    if type(rel) ~= "string" then return nil end
    local base = rel:match("([^/]+)$") or rel
    return textMod.canonicalGroup(stripExtension(base))
end

-- Parses the .json replacement format:
--   { "KEY": { "en": "...", "ja": "..." }, ... }
-- The text module's richer formats (array rows, group -> key -> langs) are accepted too.
-- Returns a list of {group=, key=, langs=}, or nil, err.
function M.parseTextRows(data, defaultGroup)
    if type(data) ~= "table" then return nil, "text file must be a JSON object or array" end
    defaultGroup = textMod.canonicalGroup(defaultGroup or "") or "Event"

    local rows = {}
    local function addRow(group, key, t)
        if type(key) ~= "string" or key == "" or type(t) ~= "table" then return end
        local g = textMod.canonicalGroup(group or "") or defaultGroup
        local langs = {}
        if type(t.text) == "table" then
            for k, v in pairs(t.text) do langs[k] = v end
        end
        for k, v in pairs(t) do
            if textMod.normalizeLanguage(k) and type(v) == "string" then langs[k] = v end
        end
        if type(langs.en) == "string" and langs.en ~= "" then
            rows[#rows + 1] = { group = g, key = key, langs = langs }
        end
    end

    if #data > 0 then
        for _, entry in ipairs(data) do
            if type(entry) == "table" then
                addRow(entry.group or data.group, entry.key or entry.id, entry)
            end
        end
    else
        -- Flat key -> { language = text } objects are the documented format.
        local flat = 0
        for key, value in pairs(data) do
            if type(key) == "string" and type(value) == "table" then
                local hasLanguage = false
                if type(value.text) == "table" then
                    for lk, lv in pairs(value.text) do
                        if textMod.normalizeLanguage(lk) and type(lv) == "string" then hasLanguage = true end
                    end
                end
                if not hasLanguage then
                    for lk, lv in pairs(value) do
                        if textMod.normalizeLanguage(lk) and type(lv) == "string" then hasLanguage = true end
                    end
                end
                if hasLanguage then
                    flat = flat + 1
                    addRow(value.group or data.group, value.key or key, value)
                end
            end
        end
        if flat == 0 then
            local parsed, err = textMod.rowsFromJson(data)
            if not parsed then return nil, err end
            for _, r in ipairs(parsed) do
                rows[#rows + 1] = { group = r.group, key = r.key, langs = r.langs }
            end
        end
    end

    if #rows == 0 then
        return nil, "no text rows found (need { \"KEY\": { \"en\": \"...\" } })"
    end
    return rows
end

---------------------------------------------------------------------------------------------------
-- texture import
---------------------------------------------------------------------------------------------------
-- Uses the native ImportTexture global when the loader provides it, and the older rendering-library
-- path otherwise (keeps Mod.assets.texture working while the native pieces are rolled out).
local function importTexture(abs, modId)
    local imp = globalFn("ImportTexture")
    local firstErr
    if imp then
        local ok, tex, err = pcall(imp, abs)
        if ok and valid(tex) then
            pcall(engine.pinObject, tex)
            return tex
        end
        firstErr = ok and tostring(err or tex) or tostring(tex)
    end

    local sf = globalFn("StaticFindObject")
    if sf then
        local ok, tex, err = pcall(function()
            local BPL = sf("/Script/Engine.Default__BlueprintPathsLibrary")
            if not valid(BPL) then error("BlueprintPathsLibrary unavailable") end
            local full = BPL:ConvertRelativePathToFull(abs, "")
            if type(full) ~= "string" then full = full:ToString() end
            local KRL = sf("/Script/Engine.Default__KismetRenderingLibrary")
            if not valid(KRL) then error("KismetRenderingLibrary unavailable") end
            local world = findFirst("PlayerController") or findFirst("GameInstance") or findFirst("World")
            if not valid(world) then error("no world context for texture import") end
            local imported = KRL:ImportFileAsTexture2D(world, full)
            if not valid(imported) then error("could not import " .. tostring(full)) end
            return imported
        end)
        if ok and valid(tex) then
            pcall(engine.pinObject, tex)
            return tex
        end
        firstErr = firstErr or (ok and tostring(err) or tostring(tex))
    end
    return nil, firstErr or "ImportTexture is unavailable"
end

local function findTextureTarget(target)
    if valid(target) then
        return target, fullName(target) or objectName(target) or "texture"
    end
    if type(target) ~= "string" or target == "" then
        return nil, nil, "give a /Game/... texture path or a live Texture2D object"
    end

    local candidates = { target }
    if not target:find("%.") then
        local short = target:match("([^/]+)$") or target
        candidates[#candidates + 1] = target .. "." .. short
    end
    local load = globalFn("LoadAsset")
    local sf = globalFn("StaticFindObject")
    if not load and not sf then
        return nil, nil, "asset lookup is unavailable (LoadAsset/StaticFindObject missing); update the loader"
    end
    for _, p in ipairs(candidates) do
        if load then
            local ok, o = pcall(load, p)
            if ok and valid(o) then return o, fullName(o) or target end
        end
        if sf then
            local ok, o = pcall(sf, p)
            if ok and valid(o) then return o, fullName(o) or target end
        end
    end

    -- Last resort for a bare object name: search loaded textures.
    if not target:find("/", 1, true) then
        for _, cls in ipairs({ "Texture2D", "Texture" }) do
            for _, o in ipairs(findAll(cls)) do
                if objectName(o) == target then return o, fullName(o) or target end
            end
        end
    end
    return nil, nil, "texture not found: " .. target
end

---------------------------------------------------------------------------------------------------
-- conflict claims
---------------------------------------------------------------------------------------------------
local function claimTarget(conflicts, target, modId)
    if target == nil or tostring(target) == "" then return true end
    target = tostring(target)
    if conflicts and type(conflicts.claim) == "function" then
        local ok, res, msg = pcall(conflicts.claim, "asset", target, modId)
        if ok and res == false then
            return nil, msg or string.format("asset '%s' is already used by another mod", target)
        end
        return true
    end
    local owner = S.owner[target]
    if owner and owner ~= modId then
        return nil, string.format("asset '%s' is already used by mod %s", target, tostring(owner))
    end
    S.owner[target] = modId
    return true
end

local function anyOtherActive(target, self, modId)
    for _, h in ipairs(S.handles) do
        if h ~= self and h.active and h.modId == modId and h.claim and h.claim.owned
            and h.claim.id == self.claim.id then
            return true
        end
    end
    return false
end

local function releaseClaim(h)
    if not h.claim or not h.claim.owned then return end
    h.claim.owned = false
    if anyOtherActive(h.claim.id, h, h.modId) then return end
    local conflicts = h.conflicts
    if conflicts and type(conflicts.release) == "function" then
        pcall(conflicts.release, "asset", h.claim.id, h.modId)
    elseif S.owner[h.claim.id] == h.modId then
        S.owner[h.claim.id] = nil
    end
end

-- When the same mod replaces the same target again, undo the previous handle first. Otherwise the
-- second image scan would look for references to the original texture (which now point at the first
-- replacement) and silently change nothing.
local function supersede(id, kind, target)
    if type(target) ~= "string" or target == "" then return true end
    for i = #S.handles, 1, -1 do
        local h = S.handles[i]
        if h.active and h.modId == id and h.kind == kind and h.target == target then
            local ok, restoreErr = h.restore(h)
            if not ok then
                return nil, string.format("could not replace %s: the previous replacement could not be restored (%s)",
                    target, tostring(restoreErr))
            end
        end
    end
    return true
end

---------------------------------------------------------------------------------------------------
-- image re-application
---------------------------------------------------------------------------------------------------
local function changesFrom(record)
    if type(record) ~= "table" then return nil end
    if type(record.changes) == "table" then return record.changes end
    if record[1] ~= nil then return record end
    return nil
end

-- Copies change records into a handle-owned list. The native side (or a mock) may return the same
-- table on every call, so never alias it and iterate over a fixed count (never over the target).
local function copyChanges(record)
    local changes = changesFrom(record)
    local out = {}
    if not changes then return out end
    local n = #changes
    for i = 1, n do out[i] = changes[i] end
    return out
end

local function appendChanges(handle, record)
    local changes = copyChanges(record)
    local n = #changes
    if n == 0 then return end
    if type(handle.changes) ~= "table" then handle.changes = {} end
    local dst = handle.changes
    for i = 1, n do dst[#dst + 1] = changes[i] end
end

local function replaceOpts(handle, trigger)
    local base = handle.nativeOpts or {}
    local o = {
        record = true,
        includeDefaults = base.includeDefaults,
        max = base.max,
    }
    if handle.classFilter ~= nil then o.classFilter = handle.classFilter
    elseif trigger ~= nil then o.classFilter = trigger end
    return o
end

local function reapplyImages()
    S.watch.pending = false
    local trigger = S.watch.trigger
    S.watch.trigger = nil
    local replace = globalFn("ReplaceReferences")
    if not replace then return end
    for _, h in ipairs(S.handles) do
        if h.active and h.kind == "image" and h.watch and valid(h.old) and valid(h.object) then
            local ok, count, record = pcall(replace, h.old, h.object, replaceOpts(h, trigger))
            if ok and type(count) == "number" then
                h.count = h.count + count
                appendChanges(h, record)
            end
        end
    end
end

local function scheduleImages(trigger, throttleMs)
    if throttleMs and throttleMs > 0 then S.watch.throttleMs = throttleMs end
    if trigger ~= nil then S.watch.trigger = trigger end
    if S.watch.pending then return end
    S.watch.pending = true
    if not delay(S.watch.throttleMs, reapplyImages) then
        gameThread(reapplyImages)
    end
end

local function installImageWatchers(modId)
    if S.watch.installed then return end
    S.watch.installed = true
    local reg = globalFn("NotifyOnNewObject")
    if not reg then
        log.modWarn(modId or "assets",
            "[assets] NotifyOnNewObject unavailable; texture replacements are not re-applied to new objects")
        return
    end
    for _, cls in ipairs(PATHS.imageWatchers) do
        local ok = pcall(reg, cls, function()
            scheduleImages(cls)
        end)
        if not ok then
            local key = "watch:" .. cls
            if not S.warned[key] then
                S.warned[key] = true
                log.modWarn(modId or "assets", "[assets] cannot observe %s; new references to replaced textures in that class may keep the old texture", cls)
            end
        end
    end
end

---------------------------------------------------------------------------------------------------
-- replacement handles
---------------------------------------------------------------------------------------------------
local function newHandle(fields)
    fields.__pndmAssetsHandle = true
    fields.active = true
    S.handles[#S.handles + 1] = fields
    return fields
end

local function restoreImage(h)
    if not h.active then return false, "already restored" end
    h.watch = false
    local changes = h.changes or {}
    local restore = globalFn("RestoreReferences")
    local expected = math.max(h.count or 0, #changes)
    local restored = 0
    if #changes > 0 then
        local ok, count, err
        if restore then
            local reversed = {}
            for i = #changes, 1, -1 do reversed[#reversed + 1] = changes[i] end
            ok, count, err = pcall(restore, reversed)
        else
            local replace = globalFn("ReplaceReferences")
            if not replace or not valid(h.old) or not valid(h.object) then
                return false, "texture reference restore is unavailable"
            end
            ok, count, err = pcall(replace, h.object, h.old, h.nativeOpts)
        end
        if not ok then return false, tostring(count) end
        if type(count) ~= "number" then return false, tostring(err or "could not restore texture references") end
        restored = count
        if restored ~= expected then
            return false, ("restored %d of %d texture references"):format(restored, expected)
        end
    elseif (h.count or 0) > 0 then
        return false, "texture replacement has no rollback records"
    end

    h.active = false
    h.changes = {}
    releaseClaim(h)
    return true, restored
end

local function restoreAudio(h)
    if not h.active then return false, "already restored" end
    local inner = h.inner
    local fn
    if type(inner) == "table" then fn = inner.restore
    elseif type(inner) == "userdata" then
        local ok, v = pcall(function() return inner.restore end)
        if ok then fn = v end
    end
    if type(fn) ~= "function" then
        return false, "the audio replacement handle cannot be restored"
    end
    local ok, res, rerr = pcall(fn, inner)
    if not ok then return false, tostring(res) end
    if res == false or (res == nil and rerr ~= nil) then
        return false, tostring(rerr or "audio restore failed")
    end
    h.active = false
    releaseClaim(h)
    return true, 1
end

local function restoreVideo(h)
    if not h.active then return false, "already restored" end
    local media = h.mod and h.mod.media
    if not media or type(media.restore) ~= "function" then
        return false, "Mod.media.restore is unavailable"
    end
    local ok, res, err = pcall(media.restore, h.mediaName)
    if not ok then return false, tostring(res) end
    if res == false or (res == nil and err ~= nil) then
        return false, tostring(err or "video restore failed")
    end
    h.active = false
    releaseClaim(h)
    return true, 1
end

local function restoreText(h)
    if not h.active then return false, "already restored" end
    local t = h.mod and h.mod.text
    local restored, skipped = 0, 0
    for i = #h.rows, 1, -1 do
        local row = h.rows[i]
        local done = row.restored == true
        if not done and row.undo then
            local ok, err = ownership.run(row.undo)
            done, row.restoreErr = ok, err
        elseif not done and t then
            if type(t.remove) == "function" then
                local ok, res, rerr = pcall(t.remove, row.group, row.key)
                done = ok and res ~= nil and res ~= false
                if not done and rerr ~= nil then row.restoreErr = tostring(rerr) end
            end
            if not done and row.original and row.original ~= "" then
                local ok, res = pcall(t.add, row.group, row.key, { en = row.original })
                done = ok and res ~= nil and res ~= false
            end
        end
        if done then
            row.restored = true
            restored = restored + 1
        else
            skipped = skipped + 1
        end
    end
    if skipped > 0 then return false, ("%d text row(s) could not be restored"):format(skipped) end
    h.active = false
    releaseClaim(h)
    return true, restored
end

---------------------------------------------------------------------------------------------------
-- per-kind replacements
---------------------------------------------------------------------------------------------------
local function replaceImage(id, dir, fs, Mod, target, file, opts, conflicts)
    local abs, ferr = resolveModFile(fs, dir, file)
    if not abs then return nil, ferr end

    local old, label, terr = findTextureTarget(target)
    if not old then return nil, terr end
    -- Keep the caller's path as the target label (for restore(target) and the conflict report).
    if type(target) == "string" and target ~= "" then label = target end
    label = label or tostring(target)

    local superseded, serr = supersede(id, "image", label)
    if not superseded then return nil, serr end

    local claimed, cerr = claimTarget(conflicts, label, id)
    if not claimed then return nil, cerr end

    local tex = S.textures[abs]
    if not valid(tex) then
        local ierr
        tex, ierr = importTexture(abs, id)
        if not tex then
            releaseClaim({ claim = { id = label, owned = true }, conflicts = conflicts, modId = id })
            return nil, "could not import " .. abs .. ": " .. tostring(ierr)
        end
        S.textures[abs] = tex
    end

    local replace = globalFn("ReplaceReferences")
    if not replace then
        releaseClaim({ claim = { id = label, owned = true }, conflicts = conflicts, modId = id })
        return nil, "ReplaceReferences is unavailable; update the loader to replace textures at runtime"
    end

    local nativeOpts = {
        record = true,
        classFilter = opts.classFilter,
        includeDefaults = opts.includeDefaults,
        max = opts.max,
    }
    local ok, count, record = pcall(replace, old, tex, nativeOpts)
    if not ok then
        releaseClaim({ claim = { id = label, owned = true }, conflicts = conflicts, modId = id })
        return nil, tostring(count)
    end
    if type(count) ~= "number" then
        releaseClaim({ claim = { id = label, owned = true }, conflicts = conflicts, modId = id })
        return nil, tostring(record or "ReplaceReferences failed")
    end

    local h = newHandle({
        kind = "image", target = label, inputTarget = target, file = file, path = abs,
        object = tex, old = old, changes = copyChanges(record), modId = id, mod = Mod,
        nativeOpts = nativeOpts, classFilter = opts.classFilter,
        watch = opts.watch ~= false, conflicts = conflicts,
        claim = { id = label, owned = true }, count = count,
    })
    h.restore = restoreImage
    h.isActive = function(self) return self.active end
    -- Watchers are installed once for every image replacement. Handles with watch=false are skipped
    -- by reapplyImages(), so a later replace(..., { watch = true }) still reaches new objects cheaply.
    installImageWatchers(id)
    if opts.throttleMs then S.watch.throttleMs = opts.throttleMs end
    return h
end

local function replaceAudio(id, dir, fs, Mod, target, file, opts, conflicts)
    if type(target) ~= "string" or target == "" then
        return nil, "audio replace: give a SoundWave asset path or a voice key"
    end
    local audio = Mod and Mod.audio
    if not audio or type(audio.replace) ~= "function" then
        return nil, "Mod.audio.replace is unavailable; the audio module did not load"
    end
    local abs, ferr = resolveModFile(fs, dir, file)
    if not abs then return nil, ferr end

    local superseded, serr = supersede(id, "audio", target)
    if not superseded then return nil, serr end

    local claimed, cerr = claimTarget(conflicts, target, id)
    if not claimed then return nil, cerr end

    local ok, inner, aerr = pcall(audio.replace, target, abs, opts)
    if not ok then
        releaseClaim({ claim = { id = target, owned = true }, conflicts = conflicts, modId = id })
        return nil, tostring(inner)
    end
    if inner == nil then
        releaseClaim({ claim = { id = target, owned = true }, conflicts = conflicts, modId = id })
        return nil, tostring(aerr or "Mod.audio.replace failed")
    end

    local h = newHandle({
        kind = "audio", target = target, file = file, path = abs, inner = inner,
        modId = id, mod = Mod, conflicts = conflicts, claim = { id = target, owned = true },
    })
    h.restore = restoreAudio
    h.isActive = function(self) return self.active end
    return h
end

local function replaceVideo(id, dir, fs, Mod, target, file, opts, conflicts)
    if type(target) ~= "string" or target == "" then
        return nil, "video replace: give a media texture or FileMediaSource name"
    end
    local media = Mod and Mod.media
    if not media or type(media.replace) ~= "function" then
        return nil, "Mod.media.replace is unavailable; the media module did not load"
    end
    local abs, ferr = resolveModFile(fs, dir, file)
    if not abs then return nil, ferr end

    local superseded, serr = supersede(id, "video", target)
    if not superseded then return nil, serr end

    local claimed, cerr = claimTarget(conflicts, target, id)
    if not claimed then return nil, cerr end

    local ok, res, extra = pcall(media.replace, target, abs)
    if not ok then
        releaseClaim({ claim = { id = target, owned = true }, conflicts = conflicts, modId = id })
        return nil, tostring(res)
    end
    if res == nil or res == false then
        releaseClaim({ claim = { id = target, owned = true }, conflicts = conflicts, modId = id })
        return nil, tostring(extra or "Mod.media.replace failed")
    end

    -- media.replace returns true, <number of sources redirected>; some implementations return a
    -- bare number instead, so accept both.
    local count = type(res) == "number" and res or (type(extra) == "number" and extra or nil)
    local h = newHandle({
        kind = "video", target = target, file = file, path = abs, mediaName = target,
        modId = id, mod = Mod, conflicts = conflicts, claim = { id = target, owned = true },
        count = count,
    })
    h.restore = restoreVideo
    h.isActive = function(self) return self.active end
    return h
end

local function replaceTextRows(id, dir, fs, Mod, target, file, opts, conflicts, owner)
    local abs, ferr = resolveModFile(fs, dir, file)
    if not abs then return nil, ferr end
    local src, rerr = fs.read(abs)
    if not src then return nil, "cannot read " .. abs .. " (" .. tostring(rerr) .. ")" end
    local json = require("core.json")
    local data, jerr = json.decode(src)
    if data == nil then return nil, "invalid JSON in " .. file .. ": " .. tostring(jerr) end

    local group = opts.group
    if group ~= nil and not textMod.canonicalGroup(group) then
        return nil, "unknown text group '" .. tostring(group) .. "' (see Mod.text.groups())"
    end
    local rows, perr = M.parseTextRows(data, group or opts.group or "Event")
    if not rows then return nil, perr end

    local text = Mod and Mod.text
    if not text or type(text.add) ~= "function" then
        return nil, "Mod.text is unavailable; .json replacement needs the text module"
    end

    for _, row in ipairs(rows) do
        if not textMod.hasModPrefix(id, row.key) then
            return nil, string.format("text key '%s' must start with '%s' to avoid clashing with game and other mod keys",
                row.key, textMod.prefixFor(id))
        end
    end

    local label = target or ("text:" .. file)
    -- Text rows are namespaced by the mod-id prefix and Mod.text claims each key as kind "text";
    -- claiming the whole JSON file here would block another mod that adds different keys to the same
    -- table.
    local h = newHandle({
        kind = "text", target = label, file = file, path = abs, rows = {},
        modId = id, mod = Mod, conflicts = conflicts,
    })
    h.restore = restoreText
    h.isActive = function(self) return self.active end

    for i, row in ipairs(rows) do
        local original
        if type(text.get) == "function" then
            local ok, value = pcall(text.get, row.key, "en")
            if ok and type(value) == "string" and value ~= "" then original = value end
        end
        local ok, res, aerr, undo = pcall(text.add, row.group, row.key, row.langs)
        if not ok or res == false then
            local restored, err = restoreText(h)
            if not restored then ownership.failed(owner, "rollback text asset " .. file, err) end
            return nil, string.format("%s entry #%d (%s): %s", file, i, row.key,
                tostring(ok and (aerr or res) or res))
        end
        h.rows[#h.rows + 1] = { group = row.group, key = row.key, original = original, undo = undo }
    end
    return h
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
function M.forMod(m, api, Mod)
    local id, dir = m.id, m.dir
    local fs = (api and api.fs) or coreFs
    local conflicts = api and api.shared and api.shared.conflicts or nil
    local assets = { apiVersion = M.apiVersion }

    local function fail(what, fmt, ...)
        local msg = string.format(fmt, ...)
        if Mod and Mod.log and type(Mod.log.warn) == "function" then
            Mod.log.warn("[assets] %s: %s", what, msg)
        else
            log.modWarn(id, "[assets] %s: %s", what, msg)
        end
        return nil, msg
    end

    local function checkOpts(opts)
        if opts ~= nil and type(opts) ~= "table" then return nil, "opts must be a table" end
        return opts or {}
    end

    -- Mod.assets.texture(path): PNG/JPG/BMP/TGA -> Texture2D, cached for the session.
    function assets.texture(path)
        if type(path) ~= "string" or path == "" then return nil, "no path" end
        -- a relative path is looked up in the mod's own folder first, then in the game's working folder
        local abs = resolveModFile(fs, dir, path) or absolutePath(path)
        local cached = abs and S.textures[abs]
        if cached and valid(cached) then return cached end
        if not abs then return nil, "cannot resolve path " .. path end
        local tex, err = importTexture(abs, id)
        if not tex then
            return fail("texture", "could not import %s: %s", path, tostring(err))
        end
        S.textures[abs] = tex
        pcall(engine.pinObject, tex)
        return tex
    end

local function restoreOverlay(h)
    if not h.active then return false, "already restored" end
    local ok, count, err = pcall(overlayMod.unregister, h.inner)
    if not ok then return false, tostring(count) end
    if count == false or (count == nil and err ~= nil) then
        return false, tostring(err or "overlay restore failed")
    end
    h.active = false
    return true, type(count) == "number" and count or 1
end

local function supersedeOverlay(id, kind, target)
    if type(target) ~= "string" or target == "" then return true end
    for i = #S.handles, 1, -1 do
        local h = S.handles[i]
        if h.active and h.overlay and h.modId == id and h.kind == kind
            and type(h.target) == "string" and h.target:lower() == target:lower() then
            local ok, restoreErr = h.restore(h)
            if not ok then
                return nil, string.format("could not replace overlay %s: %s", target, tostring(restoreErr))
            end
        end
    end
    return true
end

local function overlayCacheDir(fs, modDir)
    local cacheRoot = loaderPaths.get("cache")
    if type(cacheRoot) == "string" and cacheRoot ~= "" then
        return fs.join(cacheRoot, "overlays") .. "/"
    end
    if type(modDir) == "string" and modDir ~= "" then
        local norm = modDir:gsub("\\", "/")
        local root = norm:match("^(.*)/[Mm][Oo][Dd][Ss]/")
        if root and root ~= "" then
            return root .. "/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/cache/overlays/"
        end
    end
    return nil
end

local function loadOverlayCache(fs, modDir)
    if S.overlayCache ~= nil then return S.overlayCache end
    if not fs or type(fs.read) ~= "function" then
        S.overlayCache = false
        return false
    end
    local cacheDir = overlayCacheDir(fs, modDir)
    if not cacheDir then
        S.overlayCache = false
        return false
    end
    local jsonMod = require("core.json")
    local raw = fs.read(cacheDir .. "index.json")
    if type(raw) ~= "string" or raw == "" then
        S.overlayCache = false
        return false
    end
    local ok, data = pcall(jsonMod.decode, raw)
    if not ok or type(data) ~= "table" or data.version ~= 1 or type(data.videos) ~= "table" then
        S.overlayCache = false
        return false
    end
    S.overlayCache = { dir = cacheDir, videos = data.videos }
    return S.overlayCache
end

local function cacheEntryHasMod(entry, modId)
    if type(entry) ~= "table" or type(entry.sources) ~= "table" then return false end
    local needle = tostring(modId or ""):lower()
    for _, src in ipairs(entry.sources) do
        if type(src) == "table" and type(src.mod) == "string" and src.mod:lower() == needle then
            return true
        end
    end
    return false
end

local function restoreCachedVideoOverlay(h)
    if not h.active then return false, "already restored" end
    local ok, count, err = mediaMod.restoreCachedOverlay(h.modId, h.stem)
    if not ok then return false, tostring(err or count or "cached video restore failed") end
    h.active = false
    return true, type(count) == "number" and count or 1
end

local function replaceOverlay(m, id, dir, fs, Mod, target, file, opts)
    if type(target) ~= "string" or target == "" then
        return nil, "overlay: give a target path/name or use an exported file path"
    end
    local kind, kerr = M.kindOfFile(file)
    if not kind then return nil, kerr end
    if kind ~= "image" and kind ~= "video" then
        return nil, string.format(
            "overlay only supports image (.png) and video (.mp4) files (got .%s)",
            tostring(M.extension(file) or kind))
    end
    local zOrder, zerr = overlayMod.resolveZOrder(opts)
    if not zOrder then return nil, zerr end

    local abs, ferr = resolveModFile(fs, dir, file)
    if not abs then return nil, ferr end

    local superseded, serr = supersedeOverlay(id, kind, target)
    if not superseded then return nil, serr end

    -- Prefer pre-composited native single-plane cache for video overlays when available.
    if kind == "video" and type(overlayMod.extractMovieStem) == "function" then
        local stem = overlayMod.extractMovieStem(target)
        local cache = stem and loadOverlayCache(fs, dir) or false
        if cache then
            local entry = cache.videos[stem] or cache.videos[stem:upper()]
            if entry and type(entry.file) == "string" and entry.file ~= ""
                and cacheEntryHasMod(entry, id) then
                local cachedAbs = cache.dir .. entry.file
                if not (fs.exists and not fs.exists(cachedAbs)) then
                    local ok, countOrErr = mediaMod.replaceCachedOverlay(m, stem, cachedAbs)
                    if ok then
                        if not S.cachedVideoLogged then
                            S.cachedVideoLogged = true
                            log.info("[assets] pre-composited video overlay cache active (%s)", cache.dir)
                        end
                        local h = newHandle({
                            kind = "video", overlay = true, cached = true, zOrder = zOrder,
                            target = target, stem = stem, file = file, path = cachedAbs,
                            count = countOrErr, modId = id, mod = Mod,
                        })
                        h.restore = restoreCachedVideoOverlay
                        h.isActive = function(self) return self.active end
                        return h
                    end
                end
            end
        end
    end

    local tex, loader
    if kind == "image" then
        tex = S.textures[abs]
        if not valid(tex) then
            tex = nil
            loader = function()
                local cached = S.textures[abs]
                if valid(cached) then return cached end
                local loaded, ierr = importTexture(abs, id)
                if not valid(loaded) then
                    return nil, "could not import " .. abs .. ": " .. tostring(ierr)
                end
                S.textures[abs] = loaded
                pcall(engine.pinObject, loaded)
                return loaded
            end
        end
    end

    local entry, rerr = overlayMod.register({
        modId = id,
        kind = kind,
        target = target,
        path = abs,
        object = tex,
        loader = loader,
        zOrder = zOrder,
    })
    if not entry then return nil, rerr or "could not register overlay" end

    local h = newHandle({
        kind = kind, overlay = true, zOrder = zOrder,
        target = target, file = file, path = abs,
        object = tex, inner = entry, modId = id, mod = Mod,
    })
    h.restore = restoreOverlay
    h.isActive = function(self) return self.active end
    return h
end

    -- Mod.assets.overlay(target, file, opts): stack a transparent PNG or #00FF00 green-screen MP4 on top of a game asset.
    function assets.overlay(target, file, opts)
        local o, oerr = checkOpts(opts)
        if not o then return fail("overlay", "%s", oerr) end
        if type(file) ~= "string" or file == "" then
            return fail("overlay", "give a file name")
        end
        local kind, kerr = M.kindOfFile(file)
        if not kind then return fail("overlay", "%s", tostring(kerr)) end
        if kind ~= "image" and kind ~= "video" then
            return fail("overlay", "overlay only supports image (.png) and video (.mp4) files (got .%s)",
                tostring(M.extension(file) or kind))
        end
        local content = exportContentPath(target)
        local fileContent = exportContentPath(file)
        if not fileContent and type(file) == "string" then
            local norm = file:gsub("\\", "/")
            local _, contentEnd = ("/" .. norm:lower()):find("/content/", 1, true)
            if contentEnd then fileContent = norm:sub(contentEnd) end
        end
        content = content or (target == nil and fileContent)
        if content then
            local sourceKind, sourceErr = M.kindOfFile(content)
            if not sourceKind then return fail("overlay", "%s", sourceErr) end
            local resolved, err = exportTarget(content, sourceKind)
            if not resolved then return fail("overlay", "%s", err) end
            if sourceKind ~= kind then
                return fail("overlay", "exported target requires an overlay of kind %s", sourceKind)
            end
            target = resolved
        end
        if m.enabled == false then return fail("overlay", "mod is disabled") end
        local handle, err = replaceOverlay(m, id, dir, fs, Mod, target, file, o)
        if not handle then return fail("overlay", "%s", tostring(err)) end
        ownership.defer(m, "restore overlay " .. tostring(handle.target), function()
            if handle.active then
                return handle:restore()
            end
        end)
        return handle
    end

    -- Dispatch by replacement file extension. Exported targets also carry a source extension.
    function assets.replace(target, file, opts)
        local o, oerr = checkOpts(opts)
        if not o then return fail("replace", "%s", oerr) end
        if o.overlay == true then
            return assets.overlay(target, file, o)
        end
        if type(file) ~= "string" or file == "" then
            return fail("replace", "give a file name")
        end
        local kind, kerr = M.kindOfFile(file)
        if not kind then return fail("replace", "%s", tostring(kerr)) end
        local content = exportContentPath(target)
        local fileContent = exportContentPath(file)
        if kind == "text" and (content or fileContent) then
            local _, err = exportTarget(content or fileContent, kind)
            return fail("replace", "%s", err)
        end
        content = content or (target == nil and fileContent)
        if content then
            local sourceKind, sourceErr = M.kindOfFile(content)
            if not sourceKind then return fail("replace", "%s", sourceErr) end
            local resolved, err = exportTarget(content, sourceKind)
            if not resolved then return fail("replace", "%s", err) end
            if sourceKind ~= kind then
                return fail("replace", "exported target requires a replacement of kind %s", sourceKind)
            end
            target = resolved
        end
        if m.enabled == false then return fail("replace", "mod is disabled") end
        local replace = ({ image = replaceImage, audio = replaceAudio, video = replaceVideo, text = replaceTextRows })[kind]
        local handle, err = replace(id, dir, fs, Mod, target, file, o, conflicts, m)
        if handle then
            ownership.defer(m, "restore asset " .. tostring(handle.target), function()
                if handle.active then
                    handle.watch = false
                    return handle:restore()
                end
            end)
        end
        return handle, err
    end

    -- Mod.assets.add(name, file): import an asset and keep it under a name for this mod.
    function assets.add(name, file)
        if m.enabled == false then return fail("add", "mod is disabled") end
        if type(name) ~= "string" or name == "" then
            return fail("add", "give a name for the asset")
        end
        if type(file) ~= "string" or file == "" then
            return fail("add", "give a file name")
        end
        local kind, kerr = M.kindOfFile(file)
        if not kind then return fail("add", "%s", tostring(kerr)) end
        if kind ~= "image" and kind ~= "audio" then
            return fail("add", "%s files cannot be added by name; use replace() for videos and text", kind)
        end
        local abs, ferr = resolveModFile(fs, dir, file)
        if not abs then return fail("add", "%s", tostring(ferr)) end

        local claimId = "add:" .. name
        local prev = S.added[name]
        local claimed, cerr = claimTarget(conflicts, claimId, id)
        if not claimed then return fail("add", "%s", tostring(cerr)) end

        -- A failed re-add must keep the previous entry and its claim; only a freshly claimed name is
        -- released again.
        local function dropClaim()
            if not (prev and prev.modId == id) then
                releaseClaim({ claim = { id = claimId, owned = true }, conflicts = conflicts, modId = id })
            end
        end

        local value, err
        if kind == "image" then
            value, err = importTexture(abs, id)
            if not value then
                dropClaim()
                return fail("add", "could not import %s: %s", file, tostring(err))
            end
        else
            local pndm = rawget(_G, "PndmAudio")
            if type(pndm) ~= "table" or type(pndm.load) ~= "function" then
                dropClaim()
                return fail("add", "audio import needs PndmAudio.load (the native audio module did not load)")
            end
            local ok, loaded, lerr = pcall(pndm.load, abs)
            if not ok then
                dropClaim()
                return fail("add", "%s", tostring(loaded))
            end
            if loaded == nil then
                dropClaim()
                return fail("add", "could not load %s: %s", file, tostring(lerr))
            end
            value = loaded
        end

        if prev and prev.modId ~= id then
            -- claimTarget() above already rejected this; kept as a safety net for a registry replaced
            -- between the claim and the assignment.
            dropClaim()
            return fail("add", "asset name '%s' is already used by mod %s", name, tostring(prev.modId))
        end
        -- Re-adding a name from the same mod replaces the value and keeps the existing claim.
        S.added[name] = {
            kind = kind, value = value, file = file, path = abs, modId = id,
            conflicts = conflicts, claim = { id = claimId, owned = true },
        }
        local entry = S.added[name]
        ownership.defer(m, "remove asset " .. name, function()
            if S.added[name] == entry then
                S.added[name] = nil
                releaseClaim(entry)
            end
        end)
        return value
    end

    function assets.get(name)
        if type(name) ~= "string" or name == "" then return nil end
        local e = S.added[name]
        if not e or e.modId ~= id then return nil end
        if e.kind == "image" and not valid(e.value) then
            S.added[name] = nil
            releaseClaim(e)
            return nil
        end
        return e.value
    end

    function assets.restore(handleOrTarget)
        if type(handleOrTarget) == "table" then
            local h = handleOrTarget
            if h.__pndmAssetsHandle and h.modId ~= id then
                return false, "the handle belongs to mod " .. tostring(h.modId)
            end
            if type(h.restore) ~= "function" then return false, "not a replacement handle" end
            local ok, res, err = pcall(h.restore, h)
            if not ok then return false, tostring(res) end
            return res, err
        end
        if type(handleOrTarget) ~= "string" or handleOrTarget == "" then
            return false, "give a replacement handle or a target name"
        end

        -- Prefer replacing handles; add() names come second.
        local wanted = handleOrTarget:lower()
        local exported, exportKind, exportPackage
        local content = exportContentPath(handleOrTarget)
        if content then
            exported, exportKind = M.targetFromRelative(handleOrTarget)
            if exported then
                exported = exported:lower()
                exportPackage = "/game/" .. stripExtension(content):lower()
            end
        end
        local restored, lastErr = 0, nil
        for i = #S.handles, 1, -1 do
            local h = S.handles[i]
            if h.modId == id and h.active and type(h.target) == "string" then
                local target = h.target:lower()
                if target == wanted or (h.kind == exportKind and (target == exported or target == exportPackage)) then
                    local ok, err = ownership.run(function() return h:restore() end)
                    if ok then restored = restored + 1 else lastErr = err end
                end
            end
        end
        local added = S.added[handleOrTarget]
        if added and added.modId == id then
            releaseClaim(added)
            S.added[handleOrTarget] = nil
            restored = restored + 1
        end
        if lastErr then return false, lastErr end
        if restored > 0 then return true, restored end
        return false, "nothing to restore for " .. handleOrTarget
    end

    function assets.restoreAll()
        local n, errors = 0, {}
        for i = #S.handles, 1, -1 do
            local h = S.handles[i]
            if h.modId == id and h.active then
                local ok, err = ownership.run(function() return h:restore() end)
                if ok then n = n + 1 else errors[#errors + 1] = h.target .. ": " .. err end
            end
        end
        for name, e in pairs(S.added) do
            if e.modId == id then
                releaseClaim(e)
                S.added[name] = nil
                n = n + 1
            end
        end
        return n, #errors > 0 and table.concat(errors, "; ") or nil
    end

    -- Bulk replacement: recurse over relFolder under the mod folder and map each file by layout.
    function assets.replaceFromFolder(relFolder, opts)
        local o, oerr = checkOpts(opts)
        if not o then return fail("replaceFromFolder", "%s", oerr) end
        if type(relFolder) ~= "string" or relFolder == "" then
            return fail("replaceFromFolder", "give a folder relative to the mod folder, e.g. \"replace/\"")
        end
        if type(fs.listFiles) ~= "function" or type(fs.listDirs) ~= "function" then
            return fail("replaceFromFolder", "the file system cannot list folders")
        end

        local folder = coreFs.norm(relFolder)
        if folder:match("^/*$") or folder:match("^%a:/+$") then
            folder = coreFs.join(folder, ".")
        else
            folder = folder:gsub("/+$", "")
        end
        local root = folder
        if folder:sub(1, 1) ~= "/" and not folder:match("^%a:/") then
            root = coreFs.join(dir or "", folder)
        end
        local contentPrefix = exportContentPath(folder .. "/")
        local directPrefix = contentPrefix == nil and directLayoutPrefix(folder) or nil

        local files, errs = {}, {}
        local function walk(path, relDir, depth)
            if depth > PATHS.maxDepth then
                errs[#errs + 1] = "folder nesting is too deep at " .. relDir
                return
            end
            local names, fileErr = fs.listFiles(path)
            local dirs, dirErr = fs.listDirs(path)
            if not names or not dirs then
                local err = "cannot list folder " .. relDir .. ": " .. tostring(fileErr or dirErr)
                if depth == 1 then return nil, err end
                errs[#errs + 1] = err
            elseif depth == 1 and #names == 0 and #dirs == 0 then
                -- core.fs can return empty lists for a missing directory. Check its parent because
                -- exists() opens a file and isDir() tests by writing a probe.
                local parent, name = root:match("^(.-)([^/]+)$")
                if name and name ~= "." and name ~= ".." then
                    local found = false
                    for _, sibling in ipairs(fs.listDirs(parent .. ".") or {}) do
                        if sibling == name or (fs.windows and sibling:lower() == name:lower()) then
                            found = true
                            break
                        end
                    end
                    if not found then return nil, "folder not found: " .. relFolder end
                end
            end
            for _, name in ipairs(names or {}) do
                if name:sub(1, 1) ~= "." then
                    files[#files + 1] = relDir .. name
                end
            end
            for _, name in ipairs(dirs or {}) do
                if name:sub(1, 1) ~= "." then
                    walk(coreFs.join(path, name), relDir .. name .. "/", depth + 1)
                end
            end
            return true
        end
        local listed, listErr = walk(root, "", 1)
        if not listed then return fail("replaceFromFolder", "%s", listErr) end

        table.sort(files)
        local count = 0
        for _, rel in ipairs(files) do
            local layoutPath
            if contentPrefix then
                layoutPath = "Content/" .. contentPrefix .. rel
            elseif directPrefix then
                layoutPath = directPrefix .. rel
            else
                layoutPath = rel
            end
            local target, kind, terr = M.targetFromRelative(layoutPath)
            if not target then
                errs[#errs + 1] = rel .. ": " .. tostring(terr)
            else
                local fileOpts = o
                if kind == "text" and not o.group then
                    fileOpts = {}
                    for key, value in pairs(o) do fileOpts[key] = value end
                    fileOpts.group = M.groupFromRelative(rel)
                end
                local h, rerr = assets.replace(target, coreFs.join(folder, rel), fileOpts)
                if h then
                    count = count + 1
                else
                    errs[#errs + 1] = rel .. ": " .. tostring(rerr)
                end
            end
        end
        if count == 0 then
            local msg = string.format(
                "replaceFromFolder: no replacement files found in %s%s", tostring(folder),
                (#errs > 0) and " (only errors were reported)" or " (is the folder empty or hidden by a dotfile/marker?)")
            if Mod and Mod.log and type(Mod.log.warn) == "function" then
                Mod.log.warn("[assets] %s", msg)
            else
                log.modWarn(id, "[assets] %s", msg)
            end
        end
        return count, (#errs > 0) and errs or nil
    end


    return assets
end

-- Test hook: clears module state. Not part of the public API.
function M._reset()
    overlayMod._reset()
    S.textures = {}
    S.handles = {}
    S.added = {}
    S.owner = {}
    S.watch = { installed = false, pending = false, trigger = nil, throttleMs = PATHS.throttleMs }
    S.warned = {}
    S.overlayCache = nil
    S.cachedVideoLogged = false
end

return M
