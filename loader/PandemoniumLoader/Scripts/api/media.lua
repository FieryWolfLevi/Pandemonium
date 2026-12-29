local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.media: Mod.audio (sounds and voices) and Mod.media (videos/cutscenes).
--
-- Audio: the game's voices are plain SoundWaves at /Game/Bacchus/Audio/Voice/<TEXTKEY>; the file name is
-- the text key (see docs/GAME_SYSTEMS.md). Play with GameplayStatics:PlaySound2D on its CDO.
--
-- Video: Femme/player animation and cutscenes are .mp4 files inside the pak, shown through MediaTexture
-- assets (T_*, e.g. T_FAM_DRINK_A_TYPEA_01, T_PRERENDER_OP_EN) backed by a MediaPlayer + FileMediaSource.
-- A replacement only changes FileMediaSource.FilePath, so the original pak stays untouched; it is
-- re-applied whenever a source is recreated (NotifyOnNewObject) or opened (MediaPlayer:OpenSource hook).
--
-- Everything fails soft: engine globals are looked up lazily, every UObject call is pcall-protected and
-- problems are logged once per feature. Pure helpers live on M and are unit tested.
local log = require("core.log")
local engine = require("api.engine_util")

local M = {}
M.apiVersion = require("core.version")

-- Engine names/classes that are not proven in docs/GAME_SYSTEMS.md. Each is used through pcall and a
-- failure only disables the related feature (warned once).
local PATHS = {
    gameplayStaticsCdo = "/Script/Engine.Default__GameplayStatics", -- untested exact CDO path
    fileMediaSource = "/Script/MediaAssets.FileMediaSource",         -- untested module/class name
    mediaPlayer = "/Script/MediaAssets.MediaPlayer",                 -- untested module/class name
    mediaTexture = "/Script/MediaAssets.MediaTexture",               -- untested module/class name
    voiceDir = "/Game/Bacchus/Audio/Voice/",
    soundWaveClasses = { "/Script/Engine.SoundWave", "SoundWave" }, -- untested class path; "SoundWave" is the short class name
    soundClass = "SoundClass",                                     -- class name from docs/GAME_SYSTEMS.md
    voiceSoundClass = "SC_Voice",                                  -- tested sound class name (docs/GAME_SYSTEMS.md)
    gameSettings = {                                               -- untested; only used for the voice volume
        "/Script/Engine.Default__GameUserSettings",
        "/Script/Bacchus.Default__BCS_GameUserSettings",
    },
    gameSettingsVolumeFields = { "VoiceVolume", "VoiceChatVolume", "SoundVolume" }, -- untested
    bootWidget = "WB_Boot_C", -- tested class name (docs/GAME_SYSTEMS.md section 8)
    bootClasses = {           -- untested asset paths, tried in order
        "/Game/Bacchus/Art/UI/Boot/WB_Boot.WB_Boot_C",
        "/Game/Bacchus/Art/UI/WB_Boot.WB_Boot_C",
    },
}

local S = {
    repl = {},       -- lower-case source/texture name -> replacement record (video)
    applyAllPending = false, -- coalesces deferred M.applyAll() passes from replaceCachedOverlay
    savedOwner = {}, -- FileMediaSource address -> owning replacement record (O(1) lookup)
    playing = {},    -- AudioComponents started through this module
    sounds = {},     -- lower-case asset key -> true (sounds started through this module)
    audio = {},      -- lower-case SoundWave name -> audio replacement record
    audioVoice = nil,-- PndmAudio handle of the voice played by the dialogue event
    audioVoiceOff = nil, -- unsubscribe function for the dialogue event
    audioVoiceTried = false,
    audioVoiceShared = false, -- handler is on the loader-owned shared game bus
    audioVoiceReset = false,  -- test _reset is draining replacements
    audioVoiceLastKey = nil,  -- last replacement key started by a voice/dialogue trigger
    audioVoiceLastAt = nil,   -- os.clock() timestamp of the last trigger (for dedup)
    audioVoiceLastSource = nil, -- "sound" or "dialogue" (only dedup across different triggers)
    audioVoiceHooks = nil,    -- list of { path, pre, post } hook handles for direct voice playback hooks
    audioCompObserver = nil,  -- nil = not tried, true/false = result (NotifyOnNewObject AudioComponent)
    audioCompNotifyId = nil,  -- UnregisterNotify id for the AudioComponent observer, when provided
    audioCompPending = nil,   -- coalesced components waiting for their single delayed Sound retry
    audioCompRetryScheduled = false,
    audioCompGeneration = 0,  -- invalidates delayed retries after observer removal/reset
    audioSharedIndex = nil,   -- textApi -> { lang, baseLang, version, index } shared reverse index
    audioVoiceMods = nil,     -- cached list of distinct Mod tables with active voice replacements
    voiceSoundClass = nil,    -- cached SC_Voice SoundClass object to avoid repeated FindAllOf scans
    audioObserver = nil, -- nil = not tried, true/false = result
    audioPoller = false, -- true while the 100 ms mirror poll is armed
    skipIntro = false,
    skippedBoot = {},-- address -> true (OnLogoMovieFinished already called)
    observers = {},  -- name -> handle|true|false
    warned = {},     -- warn-once keys
}

---------------------------------------------------------------------------------------------------
-- small helpers
---------------------------------------------------------------------------------------------------
local globalFn, valid, fullName, objectName = engine.globalFn, engine.valid, engine.fullName, engine.objectName
local gameThread, findAll, findFirst = engine.gameThread, engine.findAll, engine.findFirst

local function address(o)
    if not valid(o) then return nil end
    local ok, a = pcall(function() return o:GetAddress() end)
    return ok and a or nil
end

local function sameObject(a, b)
    if a == b then return true end
    local aa, ba = address(a), address(b)
    return aa ~= nil and aa == ba
end

local function readProp(o, key)
    if o == nil then return nil end
    local ok, v = pcall(function() return o[key] end)
    return ok and v or nil
end

-- Calls a UFunction without ever throwing. Returns its first result (or nil).
local function callMethod(o, name, ...)
    if o == nil then return nil end
    local args = table.pack(...)
    local ok, a = pcall(function() return o[name](o, table.unpack(args, 1, args.n)) end)
    return ok and a or nil
end

local function warnOnce(key, modId, fmt, ...)
    if S.warned[key] then return end
    S.warned[key] = true
    log.modWarn(modId or "media", "[media] " .. fmt, ...)
end

local function delay(ms, fn)
    if not engine.delay(ms, fn) then fn() end
end

local function staticObject(path)
    local f = globalFn("StaticFindObject")
    if not f then return nil end
    local ok, o = pcall(f, path)
    return (ok and valid(o)) and o or nil
end

local function paramValue(p)
    if p == nil then return nil end
    local ok, v = pcall(function() return p:get() end)
    if not ok then return nil end
    if v ~= nil and not valid(v) then
        local ok2, v2 = pcall(function() return v:get() end)
        if ok2 and v2 ~= nil then v = v2 end
    end
    return v
end

---------------------------------------------------------------------------------------------------
-- pure helpers (unit tested)
---------------------------------------------------------------------------------------------------

-- Last path segment without a file extension. "/a/b/T_X.mp4" -> "T_X".
function M.basename(path)
    local s = tostring(path or ""):gsub("\\", "/")
    local base = s:match("([^/]+)$") or s
    base = base:gsub("%s+$", "")
    return (base:gsub("%.[^%.]+$", ""))
end

-- Normalised lookup key for a texture, source, file or media asset name.
function M.nameKey(name)
    return M.basename(name):lower()
end

-- "/Game/..." stays an asset path; a bare key becomes a voice asset path.
function M.soundPath(pathOrKey)
    if type(pathOrKey) ~= "string" or pathOrKey == "" then return nil end
    if pathOrKey:sub(1, 1) == "/" then return pathOrKey end
    return PATHS.voiceDir .. pathOrKey
end

-- Backslash absolute paths on Windows, forward slashes elsewhere.
function M.nativePath(p, windows)
    if type(p) ~= "string" then return p end
    if windows == nil then
        local cfg = (type(package) == "table" and package.config) or "/"
        windows = cfg:sub(1, 1) == "\\"
    end
    p = p:gsub("\\", "/")
    if windows then p = p:gsub("/", "\\") end
    return p
end

function M.samePath(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    local function norm(s)
        s = s:gsub("\\", "/"):gsub("^file://", ""):gsub("^/+([%a]:)", "%1"):lower()
        return (s:gsub("/+$", ""))
    end
    return norm(a) == norm(b)
end

-- True when `path` is one of the game's dialogue voice assets.
function M.isVoicePath(path)
    if type(path) ~= "string" then return false end
    return path:lower():sub(1, #PATHS.voiceDir) == PATHS.voiceDir:lower()
end

-- Displayed text as used by the reverse index: line endings normalized, outer whitespace trimmed.
function M.normalizeText(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    return s
end

-- The two spellings a line may have in the widget: exact and with runs of whitespace collapsed.
function M.textVariants(s)
    local exact = M.normalizeText(s)
    if not exact then return {} end
    local collapsed = exact:gsub("%s+", " ")
    if collapsed == exact then return { exact } end
    return { exact, collapsed }
end

-- Reverse text index: normalized text -> { key, ... }. Several keys may share one line.
function M.buildReverseIndex(entries)
    local index, seen = {}, {}
    for _, entry in ipairs(type(entries) == "table" and entries or {}) do
        local key = type(entry) == "table" and entry.key or nil
        local value = type(entry) == "table" and entry.text or nil
        if type(key) == "string" and type(value) == "string" and value ~= "" then
            for _, version in ipairs(M.textVariants(value)) do
                local list = index[version]
                if not list then list = {}; index[version] = list end
                local tag = version .. "\0" .. key
                if not seen[tag] then
                    seen[tag] = true
                    list[#list + 1] = key
                end
            end
        end
    end
    return index
end

-- Text keys whose displayed line is `text` (deduplicated, stable order).
function M.keysForText(index, text)
    local out, seen = {}, {}
    if type(index) ~= "table" then return out end
    for _, version in ipairs(M.textVariants(text)) do
        for _, key in ipairs(index[version] or {}) do
            if not seen[key] then seen[key] = true; out[#out + 1] = key end
        end
    end
    return out
end

-- Clamp a volume to the range PndmAudio accepts (0..2).
function M.clampVolume(v)
    v = tonumber(v) or 1
    if v < 0 then return 0 elseif v > 2 then return 2 end
    return v
end

-- The game's voice volume (0..2), or 1 when no setting can be found. untested property names;
-- every lookup is optional and a miss just means "full volume".
function M.voiceVolume()
    if not valid(S.voiceSoundClass) then
        S.voiceSoundClass = nil
        for _, sc in ipairs(findAll(PATHS.soundClass)) do
            local name = objectName(sc) or ""
            local full = (fullName(sc) or ""):lower()
            if name:lower() == PATHS.voiceSoundClass:lower()
                or full:find("/" .. PATHS.voiceSoundClass:lower() .. ".", 1, true) then
                S.voiceSoundClass = sc
                break
            end
        end
    end
    if valid(S.voiceSoundClass) then
        local sc = S.voiceSoundClass
        local props = readProp(sc, "Properties")
        local v = props ~= nil and readProp(props, "Volume") or readProp(sc, "Volume")
        if type(v) == "number" then return M.clampVolume(v) end
    end
    for _, path in ipairs(PATHS.gameSettings) do
        local settings = staticObject(path)
        if valid(settings) then
            for _, field in ipairs(PATHS.gameSettingsVolumeFields) do
                local v = readProp(settings, field)
                if type(v) == "number" then return M.clampVolume(v) end
            end
            local v = callMethod(settings, "GetVoiceVolume")
            if type(v) == "number" then return M.clampVolume(v) end
        end
    end
    return 1
end

-- True when a FileMediaSource belongs to replacement key `key`.
-- Matches the object name, the current file name and (loosely) the path. The saved-original bookkeeping
-- in applyReplacement covers sources that were already redirected by us (their file name is gone).
function M.sourceMatches(src, key)
    key = M.nameKey(key)
    if key == "" then return false end
    local name = objectName(src)
    if name and M.nameKey(name) == key then return true end
    local path = M.sourcePath(src)
    if type(path) == "string" and path ~= "" then
        if M.nameKey(path) == key then return true end
        local normalized = path:gsub("\\", "/"):lower()
        if normalized:find("/" .. key .. ".", 1, true) then return true end
    end
    return false
end

---------------------------------------------------------------------------------------------------
-- UObject details (all soft)
---------------------------------------------------------------------------------------------------
function M.sourcePath(src)
    local v = readProp(src, "FilePath")
    if type(v) == "string" then return v end
    local r = callMethod(src, "GetFilePath")
    if type(r) == "string" then return r end
    return nil
end

function M.setSourcePath(src, path)
    local ok, err = pcall(function() src.FilePath = path end)
    if ok then return true end
    local ok2, err2 = pcall(function() src:SetFilePath(path) end)
    if ok2 then return true end
    return false, tostring(err2 or err)
end

function M.playerOfTexture(tex)
    local p = readProp(tex, "MediaPlayer")
    if valid(p) then return p end
    p = readProp(tex, "Player")
    if valid(p) then return p end
    p = callMethod(tex, "GetMediaPlayer")
    if valid(p) then return p end
    return nil
end

function M.playerSource(player)
    local src = readProp(player, "MediaSource")
    if valid(src) then return src end
    src = readProp(player, "Source")
    if valid(src) then return src end
    src = callMethod(player, "GetMediaSource")
    if valid(src) then return src end
    local playlist = readProp(player, "Playlist")
    if valid(playlist) then
        local index = readProp(player, "PlaylistIndex")
        if type(index) == "number" then
            local entry
            local okI, e = pcall(function() return playlist[index + 1] end)
            if okI then entry = e end
            if not valid(entry) then entry = callMethod(playlist, "Get", index) end
            if valid(entry) then return entry end
        end
        local n = 0
        local ok, num = pcall(function() return playlist:GetArrayNum() end)
        if ok and type(num) == "number" then n = num end
        for i = 1, n do
            local entry
            local okE, e = pcall(function() return playlist[i] end)
            if okE then entry = e end
            if not valid(entry) then entry = callMethod(playlist, "Get", i - 1) end
            if valid(entry) then return entry end
        end
    end
    return nil
end

function M.isPlaying(player)
    local ok, v = pcall(function() return player:IsPlaying() end)
    return ok and v == true
end

function M.isClosed(player)
    if not valid(player) then return true end
    local ok, closed = pcall(function() return player:IsClosed() end)
    return ok and closed == true
end

function M.playerUses(player, src)
    local cur = M.playerSource(player)
    if valid(cur) and sameObject(cur, src) then return true end
    local url = callMethod(player, "GetUrl")
    if type(url) == "string" and url ~= "" then
        local target = M.sourcePath(src)
        if type(target) == "string" and M.samePath(url, target) then return true end
        if type(target) == "string" and M.nameKey(url) == M.nameKey(target) then return true end
    end
    return false
end

function M.reloadPlayer(player, src)
    if M.isClosed(player) then return true end
    local wasPlaying = M.isPlaying(player)
    pcall(function() player:Close() end)
    local ok, err = ownership.run(function() return player:OpenSource(src) end)
    if not ok then return false, err end
    if wasPlaying then
        return ownership.drain({
            function() return player:Play() end,
            function() return player:Rewind() end,
        })
    end
    return true
end

-- Players currently using `src`: through the media textures' players and through all known players.
function M.referencingPlayers(src)
    local out, seen = {}, {}
    local function add(p)
        if valid(p) and not seen[p] then seen[p] = true; out[#out + 1] = p end
    end
    for _, tex in ipairs(findAll("MediaTexture")) do
        local p = M.playerOfTexture(tex)
        if valid(p) and M.playerUses(p, src) then add(p) end
    end
    for _, p in ipairs(findAll("MediaPlayer")) do
        if M.playerUses(p, src) then add(p) end
    end
    return out
end

---------------------------------------------------------------------------------------------------
-- files / paths
---------------------------------------------------------------------------------------------------
-- Absolute path for a path relative to the game's working directory. Uses the engine's own path
-- library (the loader runs inside the game process), with PWD as a last resort.
function M.absolutePath(p)
    if type(p) ~= "string" or p == "" then return nil end
    if p:sub(1, 1) == "/" or p:match("^%a:[/\\]") then return p end
    local sf = globalFn("StaticFindObject")
    if sf then
        local ok, bpl = pcall(sf, "/Script/Engine.Default__BlueprintPathsLibrary")
        if ok and valid(bpl) then
            local okC, full = pcall(function() return bpl:ConvertRelativePathToFull(p, "") end)
            if okC then
                if type(full) ~= "string" then full = callMethod(full, "ToString") end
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

function M.resolveModFile(fs, dir, rel)
    if type(rel) ~= "string" or rel == "" then return nil, "no file name" end
    local candidate
    if rel:sub(1, 1) == "/" or rel:match("^%a:[/\\]") then candidate = rel
    else candidate = (dir or "") .. rel end
    if fs and type(fs.exists) == "function" and not fs.exists(candidate) then
        return nil, "file not found: " .. candidate
    end
    return M.absolutePath(candidate)
end

---------------------------------------------------------------------------------------------------
-- audio
---------------------------------------------------------------------------------------------------
function M.findLoadedSound(path)
    if type(path) ~= "string" or path == "" then return nil, "no asset path" end
    local sf = globalFn("StaticFindObject")
    if not sf then return nil, "asset not found: " .. path end
    local name = path:match("([^/%.]+)$")
    local candidates = { path }
    if name and not path:find("%.") then candidates[#candidates + 1] = path .. "." .. name end
    for _, p in ipairs(candidates) do
        local ok, o = pcall(sf, p)
        if ok and valid(o) then return o end
    end
    return nil, "asset not found: " .. path
end

function M.loadSound(path)
    if type(path) ~= "string" or path == "" then return nil, "no asset path" end
    local found = M.findLoadedSound(path)
    if found then return found end
    local load = globalFn("LoadAsset")
    local sf = globalFn("StaticFindObject")
    local name = path:match("([^/%.]+)$")
    local candidates = { path }
    if name and not path:find("%.") then candidates[#candidates + 1] = path .. "." .. name end
    for _, p in ipairs(candidates) do
        if load then
            local ok, o = pcall(load, p)
            if ok and valid(o) then return o end
        end
        if sf then
            local ok, o = pcall(sf, p)
            if ok and valid(o) then return o end
        end
    end
    return nil, "asset not found: " .. path
end

local function worldContext()
    local candidates = { "PlayerController", "GameInstance", "World", "BCS_MainGameSubsystem", "BCS_Drinker_Player" }
    for _, cls in ipairs(candidates) do
        local o = findFirst(cls)
        if valid(o) then return o end
    end
    return nil
end

function M.playSound(path, opts)
    if type(opts) ~= "table" then opts = {} end
    local volume = opts.volume == nil and 1 or opts.volume
    local pitch = opts.pitch == nil and 1 or opts.pitch
    if type(volume) ~= "number" then return nil, "volume must be a number" end
    if type(pitch) ~= "number" then return nil, "pitch must be a number" end
    local sound, err = M.loadSound(path)
    if not sound then return nil, err end
    local sf = globalFn("StaticFindObject")
    local cdo
    if sf then
        local ok, o = pcall(sf, PATHS.gameplayStaticsCdo)
        if ok and valid(o) then cdo = o end
    end
    if not cdo then return nil, "GameplayStatics not available" end
    local world = worldContext()
    if not world then return nil, "no world context object" end
    local ok, comp = pcall(function() return cdo:PlaySound2D(world, sound, volume, pitch, 0.0, nil, nil, opts.ui == true) end)
    if not ok then return nil, tostring(comp) end
    if valid(comp) then
        S.playing[#S.playing + 1] = { comp = comp, path = path }
        S.sounds[M.nameKey(path)] = true
        return comp
    end
    S.sounds[M.nameKey(path)] = true
    return true -- some backends return nothing after playing the sound
end

function M.stopTracked()
    local stopped, n = {}, 0
    for i = #S.playing, 1, -1 do
        local e = S.playing[i]
        if valid(e.comp) then
            local key = address(e.comp) or e.comp
            if not stopped[key] then
                stopped[key] = true
                if pcall(function() e.comp:Stop() end) then n = n + 1 end
            end
        end
        table.remove(S.playing, i)
    end
    -- The game may recreate an audio component for the same asset (dialogue lines); stop those too.
    for _, comp in ipairs(findAll("AudioComponent")) do
        local key = address(comp) or comp
        local playing = true
        local okP, v = pcall(function() return comp:IsPlaying() end)
        if okP then playing = v == true end
        if not stopped[key] and playing then
            local sound = readProp(comp, "Sound") or readProp(comp, "SoundBase")
            local name = objectName(sound)
            if name and S.sounds[M.nameKey(name)] then
                stopped[key] = true
                if pcall(function() comp:Stop() end) then n = n + 1 end
            end
        end
    end
    return n
end

function M.listSoundWaves(prefix)
    local needle = type(prefix) == "string" and prefix:lower() or nil
    local out, seen = {}, {}
    for _, s in ipairs(findAll("SoundWave")) do
        local full = fullName(s) or ""
        local path = full:match("(/Game/[^%s]+)") or full:match("(/Script/[^%s]+)") or ""
        if path ~= "" and not seen[path] then
            if not needle or path:lower():find(needle, 1, true) then
                seen[path] = true
                out[#out + 1] = path
            end
        end
    end
    table.sort(out)
    return out
end

---------------------------------------------------------------------------------------------------
-- native audio files
---------------------------------------------------------------------------------------------------
-- The native runtime exposes this global table. It may be absent in an older loader or in tests;
-- every use is guarded so a missing/broken native audio module only disables the new helpers.
function M.nativeAudio()
    local pa = rawget(_G, "PndmAudio")
    if type(pa) ~= "table" then return nil, "native audio (PndmAudio) is not available" end
    if type(pa.available) == "function" then
        local ok, avail, why = pcall(pa.available)
        if ok and avail == false then
            return nil, tostring(why or "native audio is not available")
        end
    end
    if type(pa.load) ~= "function" or type(pa.play) ~= "function" then
        return nil, "native audio API is incomplete (load/play missing)"
    end
    return pa
end

function M.stopAudio(handle)
    if handle == nil then return false end
    local pa = rawget(_G, "PndmAudio")
    if type(pa) ~= "table" or type(pa.stop) ~= "function" then return false, "native audio stop unavailable" end
    if type(pa.isPlaying) == "function" and not M.audioPlaying(handle) then return true end
    return ownership.run(function() return pa.stop(handle) end)
end

function M.audioPlaying(handle)
    if handle == nil then return false end
    local pa = rawget(_G, "PndmAudio")
    if type(pa) == "table" and type(pa.isPlaying) == "function" then
        local ok, v = pcall(pa.isPlaying, handle)
        if ok then return v == true end
        return false
    end
    return true -- no way to ask: assume the native handle is still alive
end

-- Loads and plays an audio file (absolute path) on a PndmAudio bus. Voice playback is scaled by the
-- game's voice volume setting. Returns the native handle, or nil, err.
function M.playFile(path, opts)
    if type(path) ~= "string" or path == "" then return nil, "no file path" end
    opts = type(opts) == "table" and opts or {}
    local pa, err = M.nativeAudio()
    if not pa then return nil, err end
    local okL, audio, lerr = pcall(pa.load, path)
    if not okL then return nil, tostring(audio) end
    if audio == nil then return nil, tostring(lerr or "could not load audio file") end
    local bus = opts.bus or "sfx"
    local volume = tonumber(opts.volume) or 1
    if bus == "voice" and opts.ignoreVoiceVolume ~= true then
        volume = volume * M.voiceVolume()
    end
    local playOpts = { volume = M.clampVolume(volume), bus = bus, loop = opts.loop == true }
    local okP, handle, perr = pcall(pa.play, audio, playOpts)
    if not okP then return nil, tostring(handle) end
    if handle == nil then return nil, tostring(perr or "could not play audio file") end
    return handle
end

---------------------------------------------------------------------------------------------------
-- SoundWave muting + playback mirroring (Mod.audio.replace)
---------------------------------------------------------------------------------------------------
-- Asset path of a UObject without the trailing ".Name" (e.g. "/Game/Bacchus/Audio/Voice/KEY").
function M.assetPathOf(obj)
    local full = fullName(obj)
    if not full then return nil end
    local path = full:match("(/Game/[^%s]+)") or full:match("(/Script/[^%s]+)")
    if not path then return nil end
    return (path:gsub("%.[^%./]+$", ""))
end

function M.soundMatches(sound, rep)
    if rep == nil or not valid(sound) then return false end
    local path = M.assetPathOf(sound)
    if path then
        if type(rep.target) == "string" and path:lower() == rep.target:lower() then return true end
        return M.nameKey(path) == rep.key
    end
    local name = objectName(sound)
    return name ~= nil and M.nameKey(name) == rep.key
end

function M.componentSound(comp)
    local sound = readProp(comp, "Sound")
    if valid(sound) then return sound end
    sound = readProp(comp, "SoundBase")
    if valid(sound) then return sound end
    sound = callMethod(comp, "GetSound")
    if valid(sound) then return sound end
    return nil
end

-- Sets Volume = 0 on one SoundWave instance and remembers the original value per object address.
function M.muteSound(rep, sound)
    if rep == nil or not valid(sound) then return false end
    local a = address(sound)
    if a == nil then return false end
    rep.muted = rep.muted or {}
    if rep.muted[a] then return false end
    local original = readProp(sound, "Volume")
    if type(original) ~= "number" then
        warnOnce("audioVolume:" .. rep.key, rep.modId,
            "SoundWave %s has no readable Volume property; cannot mute it", tostring(rep.target))
        return false
    end
    if not pcall(function() sound.Volume = 0 end) then return false end
    rep.muted[a] = { obj = sound, volume = original }
    rep.muteOrder = rep.muteOrder or {}
    rep.muteOrder[#rep.muteOrder + 1] = a
    return true
end

function M.restoreMutes(rep)
    if not rep then return 0 end
    local n, errors = 0, {}
    for i = #(rep.muteOrder or {}), 1, -1 do
        local key = rep.muteOrder[i]
        local saved = rep.muted[key]
        local ok, err = ownership.run(function()
            if valid(saved.obj) then
                saved.obj.Volume = saved.volume
                if readProp(saved.obj, "Volume") ~= saved.volume then return false, "volume read-back differs" end
                n = n + 1
            end
        end)
        if ok then
            rep.muted[key] = nil
            table.remove(rep.muteOrder, i)
        else
            errors[#errors + 1] = err
        end
    end
    return n, #errors > 0 and table.concat(errors, "; ") or nil
end

function M.soundLooping(sound)
    for _, field in ipairs({ "bLooping", "Looping", "bIsLooping" }) do
        local v = readProp(sound, field)
        if type(v) == "boolean" then return v end
    end
    return nil
end

function M.playbackOptions(rep, comp)
    local opts = (rep and rep.opts) or {}
    local loop = opts.loop
    if loop == nil then
        loop = M.soundLooping(rep.loadedSound)
        if loop == nil then loop = M.soundLooping(M.componentSound(comp)) end
    end
    return {
        volume = opts.volume == nil and 1 or opts.volume,
        bus = opts.bus or (rep.voice and "voice" or "sfx"),
        loop = loop == true,
    }
end

function M.startMirror(rep, comp)
    if rep == nil then return false end
    local opts = M.playbackOptions(rep, comp)
    if rep.mirror then
        if M.audioPlaying(rep.mirror) then return false end
        -- A finished one-shot replacement is not restarted while the original is still playing.
        if not opts.loop then return false end
    end
    local handle, err = M.playFile(rep.abs, opts)
    if not handle then
        warnOnce("audioMirror:" .. rep.key, rep.modId,
            "cannot play replacement for %s: %s", tostring(rep.target), tostring(err))
        return false
    end
    rep.mirror = handle
    return true
end

function M.stopMirror(rep)
    if rep == nil or rep.mirror == nil then return false end
    local ok, err = M.stopAudio(rep.mirror)
    if ok then rep.mirror = nil end
    return ok, err
end

-- Voice replacements are driven by the dialogue event (the game's C++ dialogue code does not go
-- through a Lua-visible ProcessEvent path); other sounds are mirrored by polling their AudioComponent.
function M.polls(rep)
    if rep == nil then return false end
    if rep.poll ~= nil then return rep.poll == true end
    return not rep.voice
end

-- True while at least one replacement has to be mirrored by the poll timer (voice lines driven by
-- the dialogue event do not need it).
function M.anyPoll()
    for _, rep in pairs(S.audio) do
        if M.polls(rep) then return true end
    end
    return false
end

-- One poll step: start the replacement for every target that is playing, stop it when the target stops.
-- Returns the number of start/stop transitions.
function M.pollReplacements()
    local n = 0
    local comps = findAll("AudioComponent")
    for _, rep in pairs(S.audio) do
        if M.polls(rep) then
            local playing
            for _, comp in ipairs(comps) do
                if M.soundMatches(M.componentSound(comp), rep) then
                    local ok, v = pcall(function() return comp:IsPlaying() end)
                    if ok and v == true then playing = comp; break end
                end
            end
            if playing then
                if M.startMirror(rep, playing) then n = n + 1 end
            elseif M.stopMirror(rep) then
                n = n + 1
            end
        end
    end
    return n
end

function M.ensureAudioPoller()
    if S.audioPoller then return false end
    local d = globalFn("ExecuteWithDelay")
    if not d then
        warnOnce("audioPoll", nil, "ExecuteWithDelay unavailable; replaced sounds cannot mirror playback")
        return false
    end
    S.audioPoller = true
    -- Guards against a backend that runs the callback inline: never re-arm from inside the call.
    local inline = true
    local function tick()
        S.audioPoller = false
        local ok = pcall(M.pollReplacements)
        if inline then return end
        if ok and M.anyPoll() then M.ensureAudioPoller() end
    end
    local ok = pcall(d, 100, tick)
    inline = false
    if not ok then S.audioPoller = false end
    return ok
end

-- New SoundWave instances of a replaced asset (e.g. a reloaded asset) get muted again.
function M.installSoundObserver(modId)
    if S.audioObserver ~= nil then return S.audioObserver end
    local reg = globalFn("NotifyOnNewObject")
    if not reg then
        S.audioObserver = false
        warnOnce("audioObserver", modId, "NotifyOnNewObject unavailable; only loaded sounds are muted")
        return false
    end
    local any = false
    for _, cls in ipairs(PATHS.soundWaveClasses) do
        local ok = pcall(reg, cls, function(obj)
            if not valid(obj) then return end
            local path = M.assetPathOf(obj)
            local key = path and M.nameKey(path) or M.nameKey(objectName(obj) or "")
            local rep = key ~= "" and S.audio[key] or nil
            if rep then pcall(M.muteSound, rep, obj) end
        end)
        if ok then any = true end
    end
    S.audioObserver = any
    if not any then
        warnOnce("audioObserver", modId, "cannot observe new SoundWaves; reloaded assets may not be muted")
    end
    return any
end

---------------------------------------------------------------------------------------------------
-- voice replacement via the dialogue event
---------------------------------------------------------------------------------------------------
local VOICE_DEDUP_SECONDS = 0.35

local function clockNow()
    local ok, t = pcall(os.clock)
    return (ok and type(t) == "number") and t or 0
end

local function isRecentVoiceKey(key, source)
    if not key or S.audioVoiceLastKey ~= key or S.audioVoiceLastAt == nil then return false end
    -- Only deduplicate across different trigger sources (e.g., SpawnSound2D + onDialogueText,
    -- or RegisterVoice + SpawnSound2D). Two consecutive dialogue events for the same line always play.
    if source and S.audioVoiceLastSource == source then return false end
    local delta = clockNow() - S.audioVoiceLastAt
    return delta >= 0 and delta < VOICE_DEDUP_SECONDS
end

function M.stopVoice()
    if S.audioVoice == nil then return false end
    local ok, err = M.stopAudio(S.audioVoice)
    if ok then
        S.audioVoice, S.audioVoiceOwner = nil, nil
        S.audioVoiceLastKey, S.audioVoiceLastAt, S.audioVoiceLastSource = nil, nil, nil
    end
    return ok, err
end

-- Look up an active voice replacement for a USoundWave or UAudioComponent.
function M.findVoiceReplacementBySound(soundOrComp)
    if not soundOrComp then return nil end
    local sound = soundOrComp
    local compSound = M.componentSound(soundOrComp)
    if compSound then sound = compSound end
    local path = M.assetPathOf(sound)
    local key = path and M.nameKey(path) or M.nameKey(objectName(sound) or "")
    if key == "" then return nil end
    local rep = S.audio[key]
    if rep and rep.voice then return rep end
    return nil
end

-- Play the active replacement for a voice key or asset path (used by direct playback hooks
-- and the Mods panel welcome voice). Returns handle, rep or nil, err.
function M.playReplacementForKey(keyOrPath, source)
    if type(keyOrPath) ~= "string" or keyOrPath == "" then return nil, "voice key required" end
    local key = M.nameKey(keyOrPath)
    local rep = key ~= "" and S.audio[key] or nil
    if not rep then return nil, nil end
    M.stopVoice()
    local handle, err = M.playFile(rep.abs, M.playbackOptions(rep, nil))
    if handle then
        S.audioVoice, S.audioVoiceOwner = handle, rep
        S.audioVoiceLastKey, S.audioVoiceLastAt = rep.key, clockNow()
        S.audioVoiceLastSource = source or "sound"
        return handle, rep
    end
    warnOnce("audioVoice:" .. rep.key, rep.modId,
        "cannot play voice replacement for %s: %s", tostring(rep.target), tostring(err))
    return nil, err
end

-- Direct voice playback trigger (RegisterVoice, SpawnSound2D, PlaySound2D, CreateSound2D, AudioComponent:Play).
function M.onVoiceSound(soundOrComp, source)
    if next(S.audio) == nil then return nil end
    local rep = M.findVoiceReplacementBySound(soundOrComp)
    if not rep then return nil end
    local tag = source or "sound"
    if isRecentVoiceKey(rep.key, tag) then return rep.key end
    local handle = M.playReplacementForKey(rep.key, tag)
    return handle and rep.key or nil
end

local function unregisterVoiceHooks()
    local hooks = S.audioVoiceHooks
    S.audioVoiceHooks = nil
    if type(hooks) ~= "table" then return end
    local unreg = globalFn("UnregisterHook")
    if not unreg then return end
    for _, h in ipairs(hooks) do
        if type(h) == "table" and h.path then
            pcall(unreg, h.path, h.pre, h.post)
        end
    end
end

-- Observe newly constructed UAudioComponent instances so C++-spawned voice components
-- (e.g. BCS_ChobiCommand_Dialogue in Title Settings and intro cutscenes) trigger replacements
-- without polling.
function M.installAudioComponentObserver(modId)
    if S.audioCompObserver ~= nil then return S.audioCompObserver end
    local reg = globalFn("NotifyOnNewObject")
    if not reg then
        S.audioCompObserver = false
        return false
    end
    local generation = S.audioCompGeneration
    local function checkComp(comp)
        if next(S.audio) == nil or not valid(comp) then return false end
        local sound = M.componentSound(comp)
        if sound then
            pcall(M.onVoiceSound, sound, "audioComponent")
            return true
        end
        return false
    end
    -- One shared 30 ms retry timer for components whose Sound is assigned just after construction.
    -- Transient battle SFX/UI components normally have nil Sound and are destroyed before this
    -- runs; coalescing keeps hundreds of short-lived components from scheduling hundreds of Lua
    -- timers, and invalid entries are dropped without another retry.
    local function scheduleRetry(comp)
        local pending = S.audioCompPending
        if not pending then
            pending = {}
            S.audioCompPending = pending
        end
        for i = 1, #pending do
            if pending[i] == comp then return end
        end
        pending[#pending + 1] = comp
        if S.audioCompRetryScheduled then return end
        S.audioCompRetryScheduled = true
        delay(30, function()
            if S.audioCompGeneration ~= generation then return end
            S.audioCompRetryScheduled = false
            local list = S.audioCompPending
            S.audioCompPending = nil
            if type(list) ~= "table" or next(S.audio) == nil then return end
            for i = 1, #list do
                if S.audioCompGeneration ~= generation then return end
                checkComp(list[i])
            end
        end)
    end
    local ok, nid = pcall(reg, "/Script/Engine.AudioComponent", function(obj)
        if S.audioCompGeneration ~= generation then return end
        if next(S.audio) == nil or not valid(obj) then return end
        if checkComp(obj) then return end
        scheduleRetry(obj)
    end)
    S.audioCompObserver = ok == true
    if S.audioCompObserver then
        if type(nid) == "number" and nid ~= 0 then S.audioCompNotifyId = nid end
    else
        warnOnce("audioCompObserver", modId, "cannot observe new AudioComponents; C++ dialogue voices may rely on hooks")
    end
    return S.audioCompObserver
end

-- Remove the AudioComponent creation observer when the last voice replacement is restored.
-- Leaving it registered makes the native StaticConstructObject hook queue every transient SFX/UI
-- AudioComponent even when no mod can use the callback.
local function unregisterAudioComponentObserver()
    S.audioCompGeneration = S.audioCompGeneration + 1
    S.audioCompObserver = nil
    S.audioCompPending = nil
    S.audioCompRetryScheduled = false
    local id = S.audioCompNotifyId
    S.audioCompNotifyId = nil
    if id ~= nil then
        local un = globalFn("UnregisterNotify")
        if un then pcall(un, id) end
    end
end

-- Install direct playback hooks so voice replacements also trigger outside MainGame
-- (Title screen, Settings menu, Mods panel). Safe when RegisterHook is absent.
function M.installVoiceHooks()
    if S.audioVoiceHooks ~= nil then return #S.audioVoiceHooks > 0 end
    local reg = globalFn("RegisterHook")
    if not reg then return false end
    local installed = {}
    local function add(path, pre)
        local ok, preId, postId = pcall(reg, path, pre)
        if ok then
            installed[#installed + 1] = { path = path, pre = preId, post = postId }
        end
    end
    add("/Script/Bacchus.BCS_VoiceEffectSubsystem:RegisterVoice", function(_, voiceParam)
        if next(S.audio) == nil then return end
        local voice = paramValue(voiceParam)
        pcall(M.onVoiceSound, voice, "registerVoice")
    end)
    add("/Script/Engine.GameplayStatics:SpawnSound2D", function(_, _, soundParam)
        if next(S.audio) == nil then return end
        local sound = paramValue(soundParam)
        pcall(M.onVoiceSound, sound, "spawnSound")
    end)
    add("/Script/Engine.GameplayStatics:PlaySound2D", function(_, _, soundParam)
        if next(S.audio) == nil then return end
        local sound = paramValue(soundParam)
        pcall(M.onVoiceSound, sound, "playSound")
    end)
    add("/Script/Engine.GameplayStatics:CreateSound2D", function(_, _, soundParam)
        if next(S.audio) == nil then return end
        local sound = paramValue(soundParam)
        pcall(M.onVoiceSound, sound, "createSound")
    end)
    add("/Script/Engine.AudioComponent:Play", function(self)
        if next(S.audio) == nil then return end
        pcall(M.onVoiceSound, self, "audioPlay")
    end)
    add("/Script/Engine.AudioComponent:SetSound", function(_, soundParam)
        if next(S.audio) == nil then return end
        local sound = paramValue(soundParam)
        pcall(M.onVoiceSound, sound, "setSound")
    end)
    add("/Script/Bacchus.BCS_AudioLibrary:PlaySE", function(_, _, soundParam)
        if next(S.audio) == nil then return end
        local sound = paramValue(soundParam)
        pcall(M.onVoiceSound, sound, "playSE")
    end)
    add("/Script/Bacchus.BCS_AudioSubsystem:PlayManagedSE", function(_, soundParam)
        if next(S.audio) == nil then return end
        local sound = paramValue(soundParam)
        pcall(M.onVoiceSound, sound, "playManagedSE")
    end)
    add("/Script/UMG.UserWidget:PlaySound", function(_, soundParam)
        if next(S.audio) == nil then return end
        local sound = paramValue(soundParam)
        pcall(M.onVoiceSound, sound, "widgetPlaySound")
    end)
    S.audioVoiceHooks = installed
    return #installed > 0
end

-- Shared reverse index for a Mod's text table, cached per textApi until language or table version
-- changes. Sharing one index avoids calling detectGameLanguage() and copying the full text table
-- once per registered voice replacement (which caused 5+ second freezes with 600+ replacements).
-- The dialogue event carries the base/engine-culture source text (for example English or Japanese)
-- while a custom language such as "pirate" changes only the displayed text, so the index covers
-- both the active language and the base game language.
function M.sharedTextIndex(Mod)
    local textApi = Mod and Mod.text
    if type(textApi) ~= "table" then return {} end
    local lang = "en"
    pcall(function()
        if textApi and type(textApi.currentLanguage) == "function" then
            local tl = textApi.currentLanguage()
            if type(tl) == "string" and tl ~= "" then lang = tl; return end
        end
        if Mod.lang and type(Mod.lang.current) == "function" then lang = Mod.lang.current() or "en" end
    end)
    local textModule
    local okMod, loaded = pcall(require, "api.text")
    if okMod and type(loaded) == "table" then textModule = loaded end
    local baseLang = nil
    if textModule then
        local detected
        if type(textModule.detectGameLanguage) == "function" then
            local okD, value = pcall(textModule.detectGameLanguage)
            if okD then detected = value end
        end
        if type(textModule.normalizeLanguage) == "function" then
            if type(detected) == "string" and detected ~= "" then
                baseLang = textModule.normalizeLanguage(detected)
            end
            if not baseLang then baseLang = textModule.normalizeLanguage(lang) end
        end
    end
    if not baseLang then
        baseLang = "en"
        if type(lang) == "string" and lang ~= "" and textModule
            and type(textModule.normalizeLanguage) == "function" then
            baseLang = textModule.normalizeLanguage(lang) or "en"
        end
    end
    local version = 0
    if type(textApi.version) == "function" then
        local ok, v = pcall(textApi.version)
        if ok and type(v) == "number" then version = v end
    end
    S.audioSharedIndex = S.audioSharedIndex or {}
    local cached = S.audioSharedIndex[textApi]
    if cached and cached.lang == lang and cached.baseLang == baseLang and cached.version == version then
        return cached.index
    end
    local entries = {}
    local function addEntries(code)
        if type(code) ~= "string" or code == "" or type(textApi.entries) ~= "function" then return end
        local ok, v = pcall(textApi.entries, code)
        if ok and type(v) == "table" then
            for i = 1, #v do entries[#entries + 1] = v[i] end
        end
    end
    addEntries(lang)
    if baseLang ~= lang then addEntries(baseLang) end
    if #entries == 0 and type(textApi.find) == "function" then
        local ok, v = pcall(textApi.find, "")
        if ok and type(v) == "table" then
            for i = 1, #v do entries[#entries + 1] = v[i] end
        end
    end
    local index = M.buildReverseIndex(entries)
    S.audioSharedIndex[textApi] = { lang = lang, baseLang = baseLang, version = version, index = index }
    return index
end

function M.replacementIndex(rep)
    return M.sharedTextIndex(rep and rep.Mod)
end

-- True when the displayed line belongs to the replacement target. A bare key in the event is accepted too.
function M.textMatchesReplacement(rep, text)
    if type(text) ~= "string" or text == "" then return false end
    if M.nameKey(text) == rep.key then return true end
    for _, key in ipairs(M.keysForText(M.replacementIndex(rep), text)) do
        if M.nameKey(key) == rep.key then return true end
    end
    return false
end

local function activeVoiceMods()
    if S.audioVoiceMods ~= nil then return S.audioVoiceMods end
    local list, seen = {}, {}
    for _, rep in pairs(S.audio) do
        if rep.voice and rep.useDialogue and rep.Mod and not seen[rep.Mod] then
            seen[rep.Mod] = true
            list[#list + 1] = rep.Mod
        end
    end
    S.audioVoiceMods = list
    return list
end

-- Dialogue event handler: a new line always stops the previous mod voice; if the line is a replaced
-- voice, its file starts on the "voice" bus. Selection is deterministic: exact key matches win,
-- then sorted replacement keys. Duplicate displayed/base lines that name different keys remain
-- distinguishable only by their base source text or a bare key; same-line duplicates pick the
-- lexicographically first key.
function M.onDialogueText(text, speaker)
    if next(S.audio) == nil then
        M.stopVoice()
        return nil
    end
    if type(text) ~= "string" or text == "" then
        M.stopVoice()
        return nil
    end
    local eventKey = M.nameKey(text)
    local matches, seenKeys = {}, {}
    local function addMatch(rep)
        if rep and rep.voice and rep.useDialogue and not seenKeys[rep.key] then
            seenKeys[rep.key] = true
            matches[#matches + 1] = rep
        end
    end
    if eventKey ~= "" then
        addMatch(S.audio[eventKey])
    end
    for _, Mod in ipairs(activeVoiceMods()) do
        local keys = M.keysForText(M.sharedTextIndex(Mod), text)
        for _, key in ipairs(keys) do
            local k = M.nameKey(key)
            if k ~= "" then addMatch(S.audio[k]) end
        end
    end
    table.sort(matches, function(a, b)
        local aExact = eventKey ~= "" and a.key == eventKey
        local bExact = eventKey ~= "" and b.key == eventKey
        if aExact ~= bExact then return aExact end
        return a.key < b.key
    end)
    if matches[1] and isRecentVoiceKey(matches[1].key, "dialogue") then
        return matches[1].key
    end
    M.stopVoice()
    for _, rep in ipairs(matches) do
        local handle, err = M.playFile(rep.abs, M.playbackOptions(rep, nil))
        if handle then
            S.audioVoice, S.audioVoiceOwner = handle, rep
            S.audioVoiceLastKey, S.audioVoiceLastAt = rep.key, clockNow()
            S.audioVoiceLastSource = "dialogue"
            return rep.key
        end
        warnOnce("audioVoice:" .. rep.key, rep.modId,
            "cannot play voice replacement for %s: %s", tostring(rep.target), tostring(err))
    end
    return nil
end

function M.installAudioDialogueHandler(Mod, bus)
    if S.audioVoiceOff ~= nil then return true end
    if S.audioVoiceTried then return false end
    if not (Mod and Mod.game and type(Mod.game.on) == "function") then return false end
    S.audioVoiceTried = true
    local shared = type(bus) == "table" and type(bus.on) == "function"
    local ok, off = pcall(shared and bus.on or Mod.game.on, "dialogue", function(text)
        pcall(M.onDialogueText, text)
    end)
    if not ok then
        S.audioVoiceTried = false
        warnOnce("audioDialogue", nil, "cannot listen for dialogue lines: %s", tostring(off))
        return false
    end
    S.audioVoiceOff = off or true
    S.audioVoiceShared = shared and type(off) == "function"
    return true
end

-- Re-subscribe when the mod that happened to install the shared dialogue handler disables
-- while another mod's voice replacement is still active. The loader-owned bus handler never
-- needs this; the per-mod Mod.game.on fallback gets a fresh subscription owned by a live mod.
local function rebindAudioDialogueHandler()
    if S.audioVoiceReset then return false end
    if S.audioVoiceShared then return true end
    local chosen
    for _, rep in pairs(S.audio) do
        if rep.voice and rep.useDialogue and rep.Mod then
            local owner = rep.ownerMod
            if owner == nil or owner.enabled ~= false then chosen = rep; break end
        end
    end
    if not chosen then
        for _, rep in pairs(S.audio) do
            if rep.voice and rep.Mod then
                local owner = rep.ownerMod
                if owner == nil or owner.enabled ~= false then chosen = rep; break end
            end
        end
    end
    if not chosen then return false end
    local off = S.audioVoiceOff
    S.audioVoiceOff, S.audioVoiceTried, S.audioVoiceShared = nil, false, false
    if type(off) == "function" then pcall(off) end
    return M.installAudioDialogueHandler(chosen.Mod, chosen.bus)
end

function M.restoreAudioReplacement(rep)
    if not rep then return false, "audio replacement is unavailable" end
    if S.audio[rep.key] == rep then S.audio[rep.key] = nil end
    S.audioVoiceMods = nil
    local undo = {
        function()
            local _, err = M.restoreMutes(rep)
            if err then return false, err end
        end,
        function() if rep.mirror then return M.stopMirror(rep) end end,
        function() if S.audioVoiceOwner == rep then return M.stopVoice() end end,
    }
    local observerNeeded = false
    for _, other in pairs(S.audio) do
        if other ~= rep and other.voice and other.useDialogue then
            observerNeeded = true
            break
        end
    end
    local last = next(S.audio) == nil
    if last then
        local off = S.audioVoiceOff
        S.audioVoiceOff, S.audioVoiceTried, S.audioVoiceShared = nil, false, false
        if type(off) == "function" then undo[#undo + 1] = off end
        undo[#undo + 1] = function() unregisterVoiceHooks() end
    end
    -- Only dialogue-backed voice replacements use the class-wide AudioComponent observer.
    -- SFX replacements and poll-fallback voices do not need it, so remove the native
    -- notification hook as soon as no remaining replacement can consume its callback.
    if not observerNeeded then
        undo[#undo + 1] = function() unregisterAudioComponentObserver() end
    end
    local ok, err = ownership.drain(undo)
    rep.restoreError = err
    if ok then
        ownership.removeCleanup(rep.ownerMod, rep.cleanupEntry)
        rep.cleanupEntry = nil
        rep.ownerMod = nil
        rep.index = nil
        rep.loadedSound = nil
        rep.Mod = nil
        rep.bus = nil
        if not last and not S.audioVoiceReset and S.audioVoiceOff ~= nil then
            pcall(rebindAudioDialogueHandler)
        end
    end
    return ok, err
end

function M.restoreAllAudio(modId)
    local reps = {}
    for _, rep in pairs(S.audio) do
        if modId == nil or rep.modId == modId then reps[#reps + 1] = rep end
    end
    table.sort(reps, function(a, b) return a.sequence > b.sequence end)
    local n, errors = 0, {}
    for _, rep in ipairs(reps) do
        local ok, err = M.restoreAudioReplacement(rep)
        if ok then n = n + 1 else errors[#errors + 1] = err end
    end
    return n, #errors > 0 and table.concat(errors, "; ") or nil
end

---------------------------------------------------------------------------------------------------
-- video / media
---------------------------------------------------------------------------------------------------
local function nativeReplacementPath(rep)
    return M.nativePath(rep.abs)
end

-- Applies one replacement record to one FileMediaSource. Returns true if the file path was changed.
local function claimedByOtherReplacement(rep, src)
    local a = address(src) or src
    for _, owner in pairs(S.repl) do
        if owner ~= rep and owner.saved and owner.saved[a] then return owner end
    end
    return nil
end

function M.applyReplacement(rep, src, textureAlias, skipReload)
    if rep == nil or not valid(src) then return false end
    local a = address(src) or src
    if rep.restoring then return false end
    local known = rep.saved[a] ~= nil
    if not known and not textureAlias and not M.sourceMatches(src, rep.key) then return false end
    local owner = claimedByOtherReplacement(rep, src)
    if owner then
        return false, "FileMediaSource is already claimed by replacement " .. tostring(owner.name)
    end
    local current = M.sourcePath(src)
    if type(current) ~= "string" or current == "" then return false end
    if not rep.saved[a] then
        rep.saved[a] = { obj = src, path = current }
        rep.savedOrder = rep.savedOrder or {}
        rep.savedOrder[#rep.savedOrder + 1] = a
        S.savedOwner[a] = rep
    end
    local wanted = nativeReplacementPath(rep)
    if M.samePath(current, wanted) then return false end
    local ok, err = M.setSourcePath(src, wanted)
    if not ok then return false, err end
    if not skipReload then
        for _, player in ipairs(M.referencingPlayers(src)) do
            M.reloadPlayer(player, src)
        end
    end
    return true
end

local function findRepForSourceFast(src)
    if not valid(src) or next(S.repl) == nil then return nil end
    local a = address(src) or src
    local owned = S.savedOwner[a]
    if owned and S.repl[owned.key] == owned then
        local cur = M.sourcePath(src)
        if M.sourceMatches(src, owned.key) or (type(cur) == "string" and M.samePath(cur, nativeReplacementPath(owned))) then
            return owned
        end
        S.savedOwner[a] = nil
    end
    local name = objectName(src)
    if name then
        local byName = S.repl[M.nameKey(name)]
        if byName then return byName end
    end
    local path = M.sourcePath(src)
    if type(path) == "string" and path ~= "" then
        local byPath = S.repl[M.nameKey(path)]
        if byPath then return byPath end
    end
    for key, rep in pairs(S.repl) do
        if M.sourceMatches(src, key) then return rep end
    end
    return nil
end

-- Patches all currently loaded FileMediaSource objects in O(N) time.
function M.applyAllSources(skipReload)
    if next(S.repl) == nil then return 0 end
    local n = 0
    for _, src in ipairs(findAll("FileMediaSource")) do
        local rep = findRepForSourceFast(src)
        if rep then
            local ok = M.applyReplacement(rep, src, nil, skipReload)
            if ok then n = n + 1 end
        end
    end
    return n
end

local function scheduleApplyAll()
    if globalFn("ExecuteWithDelay") then
        if S.applyAllPending then return 0 end
        S.applyAllPending = true
        delay(0, function()
            S.applyAllPending = false
            pcall(M.applyAll)
        end)
        return 0
    end
    local ok, count = pcall(M.applyAll)
    return ok and count or 0
end

-- Applies all replacements to all sources and to the source of each matching media texture.
function M.applyAll()
    local n = M.applyAllSources(false)
    for _, tex in ipairs(findAll("MediaTexture")) do
        local key = M.nameKey(objectName(tex) or "")
        local rep = S.repl[key]
        if rep then
            local player = M.playerOfTexture(tex)
            local src = player and M.playerSource(player)
            if valid(src) then
                -- A MediaTexture name identifies the logical target even when its FileMediaSource
                -- has an unrelated asset name and original file path.
                if M.applyReplacement(rep, src, true) then n = n + 1 end
            end
        end
    end
    return n
end

function M.findReplacementForSource(src)
    return findRepForSourceFast(src)
end

local function patchSourceForOpen(srcParam)
    local src = paramValue(srcParam)
    if not valid(src) then return end
    local rep = findRepForSourceFast(src)
    if rep then
        pcall(M.applyReplacement, rep, src, nil, true)
    end
end

local function installHooks(modId)
    local reg = globalFn("RegisterHook")
    if S.observers.openSource == nil then
        if reg then
            local ok = pcall(reg, PATHS.mediaPlayer .. ":OpenSource", function(_, srcParam)
                patchSourceForOpen(srcParam)
            end, nil)
            S.observers.openSource = ok or false
            if not ok then warnOnce("hookOpenSource", modId, "cannot hook MediaPlayer:OpenSource; replacements apply on creation only") end
        else
            S.observers.openSource = false
        end
    end
    if S.observers.openSourceWithOptions == nil then
        if reg then
            local ok = pcall(reg, PATHS.mediaPlayer .. ":OpenSourceWithOptions", function(_, srcParam)
                patchSourceForOpen(srcParam)
            end, nil)
            S.observers.openSourceWithOptions = ok or false
        else
            S.observers.openSourceWithOptions = false
        end
    end
    if S.observers.openSourceLatent == nil then
        if reg then
            local ok = pcall(reg, PATHS.mediaPlayer .. ":OpenSourceLatent", function(_, _, _, srcParam)
                patchSourceForOpen(srcParam)
            end, nil)
            S.observers.openSourceLatent = ok or false
        else
            S.observers.openSourceLatent = false
        end
    end
    if S.observers.bcsHandlerOpenSource == nil then
        if reg then
            local ok = pcall(reg, "/Script/Bacchus.BCS_MediaPlayerHandler:OpenSource", function(selfParam)
                local handler = paramValue(selfParam)
                if valid(handler) then
                    local cur = readProp(handler, "CurrentMediaSource")
                    if valid(cur) then
                        local rep = findRepForSourceFast(cur)
                        if rep then pcall(M.applyReplacement, rep, cur, nil, true) end
                    end
                end
            end, nil)
            S.observers.bcsHandlerOpenSource = ok or false
        else
            S.observers.bcsHandlerOpenSource = false
        end
    end
    if S.observers.source == nil then
        local notify = globalFn("NotifyOnNewObject")
        if notify then
            local ok = pcall(notify, PATHS.fileMediaSource, function(obj)
                if valid(obj) then
                    local rep = findRepForSourceFast(obj)
                    if rep then pcall(M.applyReplacement, rep, obj, nil, true) end
                end
                delay(0, function() pcall(M.applyAll) end)
                delay(100, function() pcall(M.applyAll) end)
            end)
            S.observers.source = ok or false
        else
            S.observers.source = false
        end
    end
    if S.observers.texture == nil then
        local notify = globalFn("NotifyOnNewObject")
        if notify then
            local ok = pcall(notify, PATHS.mediaTexture, function()
                delay(0, function() pcall(M.applyAll) end)
            end)
            S.observers.texture = ok or false
        else
            S.observers.texture = false
        end
    end
end

local function restoreVideoRep(rep)
    rep.restoring = true
    local n, errors = 0, {}
    for i = #rep.savedOrder, 1, -1 do
        local addr = rep.savedOrder[i]
        local saved = rep.saved[addr]
        local ok, err = ownership.run(function()
            if not valid(saved.obj) then return true end
            local current = M.sourcePath(saved.obj)
            if current == nil then return false, "current media path unavailable" end
            if M.samePath(current, nativeReplacementPath(rep)) then
                saved.players = saved.players or M.referencingPlayers(saved.obj)
                local changed, detail = M.setSourcePath(saved.obj, saved.path)
                if not changed then return false, detail end
                if M.sourcePath(saved.obj) ~= saved.path then return false, "media path read-back differs" end
                n = n + 1
            end
            local undo = {}
            for _, player in ipairs(saved.players or {}) do
                undo[#undo + 1] = function()
                    if valid(player) then return M.reloadPlayer(player, saved.obj) end
                end
            end
            return ownership.drain(undo)
        end)
        if ok then
            table.remove(rep.savedOrder, i)
            rep.saved[addr] = nil
            if S.savedOwner[addr] == rep then S.savedOwner[addr] = nil end
        else
            errors[#errors + 1] = err
        end
    end
    if #errors > 0 then return false, table.concat(errors, "; ") end
    ownership.removeCleanup(rep.ownerMod, rep.cleanupEntry)
    rep.cleanupEntry = nil
    rep.ownerMod = nil
    rep.saved = {}
    rep.savedOrder = {}
    S.repl[rep.key] = nil
    return true, n
end

-- Internal helper for api/assets.lua: redirects a game FileMediaSource to a trusted
-- pre-composited video inside PandemoniumLoader/cache/overlays/. Refcounted across mods
-- sharing the same cached output file.
function M.replaceCachedOverlay(m, name, absPath)
    if type(m) ~= "table" or m.enabled == false then return nil, "mod is disabled" end
    if type(name) ~= "string" or name == "" then return nil, "invalid video name" end
    if type(absPath) ~= "string" or absPath == "" then return nil, "invalid cached video path" end
    local key = M.nameKey(name)
    if key == "" then return nil, "invalid video name" end
    local prev = S.repl[key]
    if prev then
        if prev.restoring then return nil, name .. " still needs restoration" end
        if prev.sharedCache and M.samePath(prev.abs, absPath) then
            prev.sharedMods = prev.sharedMods or {}
            prev.sharedMods[m.id] = m
            installHooks(m.id)
            return true, 0
        end
        if prev.modId ~= m.id then
            return nil, name .. " is already replaced by mod " .. tostring(prev.modId)
        end
    end
    S.repl[key] = {
        key = key, name = name, abs = absPath, rel = absPath,
        modId = m.id, ownerMod = m,
        sharedCache = true, sharedMods = { [m.id] = m },
        saved = prev and prev.saved or {}, savedOrder = prev and prev.savedOrder or {},
    }
    installHooks(m.id)
    local n = scheduleApplyAll()
    return true, n
end

function M.restoreCachedOverlay(modId, name)
    if type(name) ~= "string" or name == "" then return false, "invalid video name" end
    local key = M.nameKey(name)
    local rep = S.repl[key]
    if not rep then return false, "not replaced" end
    if not rep.sharedCache then
        if rep.modId ~= modId then return false, "replaced by mod " .. tostring(rep.modId) end
        return restoreVideoRep(rep)
    end
    if not rep.sharedMods or not rep.sharedMods[modId] then
        return false, "not owned by mod " .. tostring(modId)
    end
    rep.sharedMods[modId] = nil
    local nextId, nextMod = next(rep.sharedMods)
    if nextId ~= nil then
        rep.modId = nextId
        rep.ownerMod = nextMod
        return true, 0
    end
    return restoreVideoRep(rep)
end

---------------------------------------------------------------------------------------------------
-- boot / intro
---------------------------------------------------------------------------------------------------
local function classPathOf(obj)
    local cls = callMethod(obj, "GetClass")
    local full = fullName(cls)
    if not full then return nil end
    return full:match("^%a+%s+(.+)$") or full
end

local function skipBootWidget(widget)
    local a = address(widget) or widget
    if S.skippedBoot[a] then return false end
    local ok = pcall(function() widget:OnLogoMovieFinished(true) end)
    if ok then S.skippedBoot[a] = true; return true end
    return false
end

function M.finishBoot()
    local widgets, seen = {}, {}
    local one = findFirst(PATHS.bootWidget)
    if valid(one) then widgets[1] = one; seen[one] = true end
    for _, w in ipairs(findAll(PATHS.bootWidget)) do
        if not seen[w] then seen[w] = true; widgets[#widgets + 1] = w end
    end
    local done = false
    for _, w in ipairs(widgets) do
        if skipBootWidget(w) then done = true end
    end
    return done, #widgets
end

local function pollBoot(modId, attempts)
    if not S.skipIntro or attempts <= 0 then return end
    local done = M.finishBoot()
    if done then return end
    -- Event-driven observers do the real work; this is only a slow safety net
    -- for a widget that never raises a notification.  Do not poll per tick.
    delay(1000, function() pollBoot(modId, attempts - 1) end)
end

local function installBootObserver(modId)
    if S.observers.boot ~= nil then return end
    local reg = globalFn("NotifyOnNewObject")
    if not reg then S.observers.boot = false; return end
    local classes, seen = {}, {}
    local existing = findFirst(PATHS.bootWidget)
    if valid(existing) then
        local cp = classPathOf(existing)
        if cp then classes[#classes + 1] = cp; seen[cp] = true end
    end
    for _, cp in ipairs(PATHS.bootClasses) do
        if not seen[cp] then seen[cp] = true; classes[#classes + 1] = cp end
    end
    local any = false
    for _, cp in ipairs(classes) do
        local ok = pcall(reg, cp, function(obj)
            if not S.skipIntro then return end
            if objectName(obj) ~= PATHS.bootWidget and (fullName(obj) or ""):find(PATHS.bootWidget, 1, true) == nil then return end
            delay(0, function() skipBootWidget(obj) end)
        end)
        if ok then any = true end
    end
    S.observers.boot = any
    if not any then warnOnce("bootObserver", modId, "cannot observe %s; skipIntro works only if the splash screen already exists", PATHS.bootWidget) end
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
function M.forMod(m, api, Mod)
    local id, dir = m.id, m.dir
    local fs = (api and api.fs) or require("core.fs")
    local modLog = (Mod and Mod.log) or log

    local function fail(what, fmt, ...)
        local msg = string.format(fmt, ...)
        modLog.warn("[media] %s: %s", what, msg)
        return nil, msg
    end

    local out = { apiVersion = M.apiVersion }

    ---------------- audio
    local audio = { apiVersion = M.apiVersion }

    local function ownComponent(comp)
        if valid(comp) then
            ownership.defer(m, "audio component", function()
                if valid(comp) then return comp:Stop() end
            end)
        end
        return comp
    end

    function audio.play(pathOrKey, opts)
        if m.enabled == false then return nil, "mod is disabled" end
        local path = M.soundPath(pathOrKey)
        if not path then return nil, "audio.play: give a /Game asset path or a voice key" end
        local comp, err = M.playSound(path, type(opts) == "table" and opts or {})
        if not comp then return fail("audio.play", "%s", tostring(err)) end
        return ownComponent(comp)
    end

    function audio.voice(key, opts)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(key) ~= "string" or key == "" then return nil, "audio.voice: no key" end
        local path = PATHS.voiceDir .. key
        local comp, err = M.playSound(path, type(opts) == "table" and opts or {})
        if not comp then return fail("audio.voice", "%s (%s)", tostring(err), path) end
        return ownComponent(comp)
    end

    function audio.stopAll()
        local n = M.stopTracked()
        return n
    end

    function audio.list(prefix)
        return M.listSoundWaves(prefix)
    end

    -- Play a WAV/OGG/MP3/FLAC file from the mod folder through the native audio mixer.
    -- opts: volume (0..2, default 1), bus ("voice"|"sfx"|"music"|"ui", default "sfx"), loop.
    function audio.playFile(relFile, opts)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(relFile) ~= "string" or relFile == "" then
            return fail("audio.playFile", "give an audio file in your mod folder")
        end
        local abs, err = M.resolveModFile(fs, dir, relFile)
        if not abs then return fail("audio.playFile", "%s", tostring(err)) end
        local handle, perr = M.playFile(abs, type(opts) == "table" and opts or {})
        if not handle then return fail("audio.playFile", "%s", tostring(perr)) end
        ownership.defer(m, "audio file " .. relFile, function() return M.stopAudio(handle) end)
        return handle
    end

    -- Replace a game SoundWave: mute it (Volume = 0) and play `relFile` whenever it would play.
    -- A voice target (a text key or an asset under /Game/Bacchus/Audio/Voice/) is triggered by the
    -- dialogue event; any other sound is mirrored from the playing AudioComponents every 100 ms.
    -- Returns a handle with :restore() and :isActive().
    function audio.replace(target, relFile, opts)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(target) ~= "string" or target == "" then
            return fail("audio.replace", "give a SoundWave asset path or a voice text key")
        end
        local path = M.soundPath(target)
        if not path then return fail("audio.replace", "invalid target %q", tostring(target)) end
        local abs, err = M.resolveModFile(fs, dir, relFile)
        if not abs then return fail("audio.replace", "%s", tostring(err)) end
        local pa, perr = M.nativeAudio()
        if not pa then return fail("audio.replace", "%s", tostring(perr)) end
        local key = M.nameKey(path)
        if key == "" then return fail("audio.replace", "invalid target %q", tostring(target)) end
        local prev = S.audio[key]
        if prev and prev.modId ~= id then
            return fail("audio.replace", "%s is already replaced by mod %s", tostring(target), tostring(prev.modId))
        end
        if prev then
            local ok, err = M.restoreAudioReplacement(prev)
            if not ok then return fail("audio.replace", "%s", tostring(err)) end
        end
        S.audioSequence = (S.audioSequence or 0) + 1

        local rep = {
            key = key, name = M.basename(path), target = path, abs = abs, rel = relFile,
            modId = id, ownerMod = m, Mod = Mod, bus = api and api.gameBus,
            opts = type(opts) == "table" and opts or {},
            voice = M.isVoicePath(path), muted = {}, sequence = S.audioSequence,
        }
        S.audio[key] = rep
        S.audioVoiceMods = nil
        rep.cleanupEntry = ownership.defer(m, "audio replacement " .. tostring(target), function()
            if S.audio[key] == rep or rep.restoreError then return M.restoreAudioReplacement(rep) end
        end)
        M.installSoundObserver(id)
        if rep.voice then
            M.installVoiceHooks()
        end
        if rep.voice and M.installAudioDialogueHandler(Mod, api and api.gameBus) and type(Mod and Mod.text) == "table" then
            -- The dialogue event maps the displayed text back through Mod.text.
            rep.useDialogue = true
            S.audioVoiceMods = nil
            -- Only dialogue-backed voice replacements need the class-wide AudioComponent
            -- creation observer for C++-spawned voice components (Title Settings, intro
            -- cutscenes). The poll fallback below already mirrors every AudioComponent, so
            -- registering this observer there would only add transient-object notification work.
            M.installAudioComponentObserver(id)
        elseif rep.voice then
            -- No event source or no text index: fall back to the AudioComponent poll.
            rep.poll = true
        end
        if M.polls(rep) then M.ensureAudioPoller() end
        local sound = M.findLoadedSound(path)
        if sound then
            rep.loadedSound = sound
            M.muteSound(rep, sound)
        end
        local handle = { target = target, path = path, file = relFile, modId = id }
        function handle:restore() return M.restoreAudioReplacement(rep) end
        function handle:isActive() return S.audio[rep.key] == rep end
        rep.handle = handle
        return handle
    end

    -- Undo every audio replacement installed by this mod. Called on mod disable too.
    function audio.restoreAll()
        return M.restoreAllAudio(id)
    end


    out.audio = audio

    ---------------- video / media
    local media = { apiVersion = M.apiVersion }

    local function resolve(what, rel)
        local abs, err = M.resolveModFile(fs, dir, rel)
        if not abs then
            return fail(what, "%s", tostring(err))
        end
        return abs
    end

    function media.replace(name, relFile)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(name) ~= "string" or name == "" then
            return fail("media.replace", "give a media texture or FileMediaSource name")
        end
        local key = M.nameKey(name)
        if key == "" then return fail("media.replace", "invalid name %q", name) end
        local abs, err = resolve("media.replace", relFile)
        if not abs then return nil, err end
        local prev = S.repl[key]
        if prev and prev.restoring then return fail("media.replace", "%s still needs restoration", name) end
        if prev and prev.modId ~= id then
            return fail("media.replace", "%s is already replaced by mod %s", name, tostring(prev.modId))
        end
        local claimRecord = prev or { key = key, name = name, modId = id }
        local function claimedSourceOwner(src)
            local owner = claimedByOtherReplacement(claimRecord, src)
            return owner
        end
        for _, src in ipairs(findAll("FileMediaSource")) do
            if M.sourceMatches(src, key) then
                local owner = claimedSourceOwner(src)
                if owner then
                    return fail("media.replace", "FileMediaSource is already claimed by replacement %s from mod %s",
                        tostring(owner.name), tostring(owner.modId))
                end
            end
        end
        for _, tex in ipairs(findAll("MediaTexture")) do
            if M.nameKey(objectName(tex) or "") == key then
                local player = M.playerOfTexture(tex)
                local src = player and M.playerSource(player)
                if valid(src) then
                    local owner = claimedSourceOwner(src)
                    if owner then
                        return fail("media.replace", "FileMediaSource is already claimed by replacement %s from mod %s",
                            tostring(owner.name), tostring(owner.modId))
                    end
                end
            end
        end
        if prev and prev.cleanupEntry then
            ownership.removeCleanup(m, prev.cleanupEntry)
            prev.cleanupEntry = nil
        end
        S.repl[key] = {
            key = key, name = name, abs = abs, rel = relFile, modId = id, ownerMod = m,
            saved = prev and prev.saved or {}, savedOrder = prev and prev.savedOrder or {},
        }
        local rep = S.repl[key]
        rep.cleanupEntry = ownership.defer(m, "media replacement " .. name, function()
            if S.repl[key] == rep then return media.restore(name) end
        end)
        installHooks(id)
        local n = 0
        local ok, count = pcall(M.applyAll)
        if ok then n = count end
        return true, n
    end

    function media.restore(name)
        if type(name) ~= "string" or name == "" then return fail("media.restore", "give a media texture or FileMediaSource name") end
        local key = M.nameKey(name)
        local rep = S.repl[key]
        if not rep then return false, "not replaced" end
        if rep.modId ~= id then return false, "replaced by mod " .. tostring(rep.modId) end
        return restoreVideoRep(rep)
    end

    function media.list()
        local outList, seen = {}, {}
        local function add(entry)
            local key = (entry.name or ""):lower()
            if key ~= "" and not seen[key] then seen[key] = true; outList[#outList + 1] = entry end
        end
        for _, tex in ipairs(findAll("MediaTexture")) do
            local name = objectName(tex) or ""
            local player = M.playerOfTexture(tex)
            local src = player and M.playerSource(player)
            local rep = S.repl[M.nameKey(name)] or (valid(src) and M.findReplacementForSource(src)) or nil
            add({
                name = name, texture = tex, player = player, source = src,
                file = valid(src) and M.sourcePath(src) or nil,
                replaced = rep ~= nil, replacement = rep and rep.rel or nil,
            })
        end
        for _, src in ipairs(findAll("FileMediaSource")) do
            local name = objectName(src) or ""
            local rep = M.findReplacementForSource(src)
            add({
                name = name, source = src,
                file = M.sourcePath(src),
                replaced = rep ~= nil, replacement = rep and rep.rel or nil,
            })
        end
        table.sort(outList, function(a, b) return (a.name or "") < (b.name or "") end)
        return outList
    end

    function media.skipIntro(enabled)
        if enabled == false then
            S.skipIntro = false
            return true, 0
        end
        S.skipIntro = true
        installBootObserver(id)
        local ok, done = pcall(M.finishBoot)
        local n = (ok and done) and 1 or 0
        pollBoot(id, 60)
        return true, n
    end

    out.media = media
    return out
end

-- Test hook: clears module state. Not part of the public API.
function M._reset()
    S.audioVoiceReset = true
    for _, rep in pairs(S.audio) do pcall(M.restoreAudioReplacement, rep) end
    S.audioVoiceReset = false
    S.audio = {}
    S.audioSharedIndex = nil
    S.audioVoiceMods = nil
    S.audioVoice, S.audioVoiceOwner = nil, nil
    S.audioVoiceOff = nil
    S.audioVoiceTried = false
    S.audioVoiceShared = false
    S.audioVoiceLastKey, S.audioVoiceLastAt, S.audioVoiceLastSource = nil, nil, nil
    unregisterVoiceHooks()
    unregisterAudioComponentObserver()
    S.voiceSoundClass = nil
    S.audioObserver = nil
    S.audioPoller = false
    S.repl = {}
    S.applyAllPending = false
    S.savedOwner = {}
    S.playing = {}
    S.sounds = {}
    S.skipIntro = false
    S.skippedBoot = {}
    S.observers = {}
    S.warned = {}
end

return M
