-- core.savebackup: copies the game's save files before a save-touching mod runs for the first time.
--
-- This module is pure Lua around an injected fs (core.fs in the loader). Tests pass a temp directory and a
-- fake environment table, so nothing here touches the real user profile at require time.
--
-- Save location (verified): the game keeps GameData.sav and SystemData.sav in the Windows/Wine profile at
--   %USERPROFILE%\AppData\LocalLow\AllianceArts\PUKEY_GODDESS_SHOT_TRICK\
-- `savebackup.candidates()` tries that first (the native host reports the real LocalLow folder as
-- PNDM.paths.locallow), then the standard UE layout (%LOCALAPPDATA%\PUKEY_GODDESS_SHOT_TRICK\Saved\SaveGames)
-- and honours an explicit PNDM_SAVE_DIR override.

local loaderPaths = require("core.paths")

local savebackup = {}

savebackup.GAME_FOLDER = "PUKEY_GODDESS_SHOT_TRICK"
savebackup.COMPANY_FOLDER = "AllianceArts"
savebackup.SAVE_SUBDIR = "Saved/SaveGames" -- fallback (standard UE layout)
savebackup.SAVE_EXTENSION = ".sav"
-- Supplied by the native host; tests pass an explicit backupRoot.
savebackup.DEFAULT_BACKUP_ROOT = nil

local function stripSlashes(p)
    return (tostring(p):gsub("\\", "/"):gsub("/+$", ""))
end

local function join(a, b)
    a, b = stripSlashes(a), stripSlashes(b)
    if b == "" then return a end
    if a == "" then return b end
    return a .. "/" .. b
end

-- Environment variables used for discovery. Called lazily so the module stays testable.
function savebackup.env()
    local function get(name)
        local ok, v = pcall(os.getenv, name)
        return ok and v or nil
    end
    local locallow
    pcall(function() locallow = PNDM and PNDM.paths and PNDM.paths.locallow end)
    if locallow == "" then locallow = nil end
    return {
        LOCALLOW = locallow,
        LOCALAPPDATA = get("LOCALAPPDATA"),
        USERPROFILE = get("USERPROFILE"),
        HOME = get("HOME"),
        PNDM_SAVE_DIR = get("PNDM_SAVE_DIR"),
    }
end

-- Candidate save folders, most likely first, without duplicates.
function savebackup.candidates(env)
    env = env or savebackup.env()
    local out, seen = {}, {}
    local function add(p)
        if type(p) ~= "string" or p == "" then return end
        p = stripSlashes(p)
        if p == "" or seen[p] then return end
        seen[p] = true
        out[#out + 1] = p
    end
    -- Explicit override for tests, unusual installs and a future UI setting.
    add(env.PNDM_SAVE_DIR)
    -- The game's real save folder (Unity-style LocalLow profile folder), from SHGetKnownFolderPath.
    if env.LOCALLOW then add(join(env.LOCALLOW, join(savebackup.COMPANY_FOLDER, savebackup.GAME_FOLDER))) end
    if env.USERPROFILE then
        add(join(env.USERPROFILE, join("AppData/LocalLow", join(savebackup.COMPANY_FOLDER, savebackup.GAME_FOLDER))))
    end
    -- UE on Windows uses LOCALAPPDATA. Under Proton this is usually set inside the prefix already.
    if env.LOCALAPPDATA then add(join(env.LOCALAPPDATA, join(savebackup.GAME_FOLDER, savebackup.SAVE_SUBDIR))) end
    -- Fallback when LOCALAPPDATA is not exported to the game process.
    if env.USERPROFILE then
        add(join(env.USERPROFILE, join("AppData/Local", join(savebackup.GAME_FOLDER, savebackup.SAVE_SUBDIR))))
    end
    return out
end

-- First candidate that exists as a directory. Returns dir or nil, err.
function savebackup.findSaveDir(fs, env)
    local tried = {}
    for _, dir in ipairs(savebackup.candidates(env)) do
        tried[#tried + 1] = dir
        local ok = false
        if type(fs.isDir) == "function" then
            ok = fs.isDir(dir)
        elseif type(fs.listFiles) == "function" then
            local files = fs.listFiles(dir)
            ok = files ~= nil
        end
        if ok then return dir end
    end
    if #tried == 0 then return nil, "no save folder candidates (LOCALAPPDATA/USERPROFILE unset)" end
    return nil, "save folder not found (tried " .. table.concat(tried, ", ") .. ")"
end

-- Timestamp folder name (UTC, so tests are timezone-independent).
function savebackup.stamp(now)
    return os.date("!%Y%m%d-%H%M%S", now or os.time())
end

local function isSaveFile(name)
    local lower = tostring(name):lower()
    local ext = savebackup.SAVE_EXTENSION
    return #lower > #ext and lower:sub(-#ext) == ext and not name:find("[/\\]")
end

-- Copies the save files from saveDir into destDir (created on the first copied file).
-- Returns { files = {...}, failed = {{name=, error=}} } or nil, err, failed.
function savebackup.backupFiles(fs, saveDir, destDir, extension)
    local names, lerr = fs.listFiles(saveDir)
    if not names then return nil, "cannot list " .. saveDir .. ": " .. tostring(lerr) end
    local files, failed, created = {}, {}, false
    for _, name in ipairs(names) do
        local match = name
        if extension then
            local lower, ext = tostring(name):lower(), tostring(extension):lower()
            match = (#lower > #ext and lower:sub(-#ext) == ext and not name:find("[/\\]")) and name or nil
        elseif not isSaveFile(name) then
            match = nil
        end
        if match then
            if not created then
                local ok, merr = fs.mkdirs(destDir)
                if not ok then return nil, "cannot create " .. destDir .. ": " .. tostring(merr) end
                created = true
            end
            local ok, cerr = fs.copy(join(saveDir, name), join(destDir, name))
            if ok then
                files[#files + 1] = name
            else
                failed[#failed + 1] = { name = name, error = tostring(cerr) }
            end
        end
    end
    if #files == 0 then
        return nil, "no save files (" .. tostring(extension or savebackup.SAVE_EXTENSION) .. ") in " .. saveDir, failed
    end
    return { files = files, failed = failed }
end

-- Full backup step. opts:
--   backupRoot? string (default PNDM.paths.savebackup)
--   saveDir?    explicit save folder (else discovered)
--   env?        environment table for discovery (default savebackup.env())
--   now?        Unix time for the folder name (default os.time())
--   stamp?      exact folder name (overrides now)
--   extension?  file extension to copy (default .sav)
-- Returns { dir, saveDir, stamp, files, failed } or nil, err, failed.
function savebackup.ensure(fs, opts)
    opts = opts or {}
    local saveDir = opts.saveDir
    if not saveDir then
        local err
        saveDir, err = savebackup.findSaveDir(fs, opts.env)
        if not saveDir then return nil, err end
    end
    local root = opts.backupRoot or loaderPaths.get("savebackup") or savebackup.DEFAULT_BACKUP_ROOT
    if not root then return nil, "no savebackup path from the native host" end
    local stamp = opts.stamp or savebackup.stamp(opts.now)
    local dest = join(root, stamp)
    -- Two mods enabled in the same second must not share/overwrite a backup folder.
    local n = 2
    while type(fs.isDir) == "function" and fs.isDir(dest) do
        if n > 1000 then return nil, "too many backup folders for " .. stamp end
        dest = join(root, stamp .. "-" .. n)
        n = n + 1
    end
    local res, err, failed = savebackup.backupFiles(fs, saveDir, dest, opts.extension)
    if not res then return nil, err, failed end
    return { dir = dest, saveDir = saveDir, stamp = stamp, files = res.files, failed = res.failed }
end

return savebackup
