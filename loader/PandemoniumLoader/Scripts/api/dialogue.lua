local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.dialogue: Mod.dialogue. Plays the game's own dialogue lines (subtitle in the current language plus the
-- matching voice asset), adds mod lines through Mod.text, replaces/redirects lines, reacts to battle events,
-- picks weighted lines and shows subtitle-only mod messages.
--
-- The display path is the one verified in a real game session: the live WB_MainGame_DialogueText_C instance is
-- asked to show the text (the game's own widget handles font/language), and the voice is a SoundWave loaded from
-- /Game/Bacchus/Audio/Voice/<KEY>. A best-effort native dialogue-request path (AllocateDialogueRequestId +
-- ChangeCurrentDialogueTextForRequest) is attempted first; failures are ignored and the widget path runs anyway.
-- All engine calls are pcall-protected and only run on the game thread; features fail soft (nil, err), never throw.
local log = require("core.log")
local defs = require("api.dialogue_defs")

local M = {}

-- Engine names. The request-path functions and the request struct's key fields are untested (read from the
-- game's symbol names, never driven from Lua in a live session). Everything is looked up lazily and pcall-wrapped.
local PATHS = {
    subsystem = "BCS_MainGameSubsystem",                                  -- tested object
    dialogueWidget = "WB_MainGame_DialogueText_C",                        -- tested (replacement path)
    gameplayStatics = "/Script/Engine.Default__GameplayStatics",
    world = "World",
    voiceDir = "/Game/Bacchus/Audio/Voice/",                              -- tested voice location
    requestHook = "/Script/Bacchus.BCS_MainGameSubsystem:RelayDialogueRequestChanged", -- tested hook
    -- untested: named in the game binaries but not driven from Lua yet.
    allocateRequestId = "AllocateDialogueRequestId",
    changeText = "ChangeCurrentDialogueTextForRequest",
    -- untested field names on the BCS_DialogueRequest parameter. The first readable string wins.
    requestKeyFields = { "TextKey", "DialogueTextKey", "TextID", "TextId", "DialogueId", "Key" },
    barTalkPrefix = "BAR_TALK", -- untested key prefix used by the game's bar-talk lines
    choiceSetChoices = "/Script/Bacchus.BCS_ChoiceListWidget:SetChoices",
    choiceBuilt = "/Script/Bacchus.BCS_ChoiceListWidget:OnChoicesBuilt",
    navButtonClick = "/Script/UINavigation.UINavComponent:OnButtonClicked",
    widgetBlueprintLibrary = "/Script/UMG.Default__WidgetBlueprintLibrary",
    waitChoiceSelected = "/Script/Bacchus.BCS_ChobiCommand_WaitChoice:HandleChoiceSelected",
    menuChoiceResult = "/Script/Bacchus.BCS_MenuRootWidget:HandleChoiceDialogResult",
}

-- Runtime audio files (PndmAudio). A voice given as one of these is a mod file, not a cooked asset.
local AUDIO_FILE_EXT = { wav = true, ogg = true, mp3 = true, flac = true }

local function looksLikeAudioFile(s)
    if type(s) ~= "string" or s == "" then return false end
    local ext = s:match("%.([%w]+)$")
    return ext ~= nil and AUDIO_FILE_EXT[ext:lower()] == true
end

local REACTION_EVENTS = {
    drink = true, trick = true, win = true, lose = true, draw = true,
    ruleChange = true, soul = true, barTalk = true, turnStart = true,
}

local S = {
    lines = {},      -- key -> { text = {lang=...}, voice = path|false, voiceFile = rel, group, modId, Mod }
    lineEdits = {},  -- key -> { text = {lang=...}|nil, voiceFile = rel|nil, replacement = handle|nil, modId, Mod }
    overrides = {},  -- key -> { kind = "text"|"key", value, modId, Mod }
    reactions = {},  -- event -> { { fn, modId, alive, say } }
    queue = {},      -- pending deliveries (one active at a time, across all mods)
    active = nil,
    textGen = 0,
    requestHooked = nil,
    source = {},     -- event -> true once a game source is attached
    warned = {},
    queueLimit = 64,
    voiceHandle = nil, -- PndmAudio handle of the last mod voice file played by this module
    injectedChoices = {},
    choiceSessions = {},
    choiceButtons = {},
    lastChoiceSession = nil,
    choiceHooked = nil,
    nextChoiceSeq = 0,
}

---------------------------------------------------------------------------------------------------
-- small helpers
---------------------------------------------------------------------------------------------------
local function valid(o)
    if o == nil then return false end
    if type(o) ~= "userdata" and type(o) ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function text(ft)
    if ft == nil then return "" end
    if type(ft) == "string" then return ft end
    local ok, s = pcall(function() return ft:ToString() end)
    return ok and type(s) == "string" and s or ""
end

local function makeText(s)
    if type(FText) == "function" then return FText(s) end
    return s
end

local function findClass(name)
    if type(FindFirstOf) ~= "function" then return nil end
    local ok, o = pcall(FindFirstOf, name)
    return ok and valid(o) and o or nil
end

local function static(path)
    if type(StaticFindObject) ~= "function" then return nil end
    local ok, o = pcall(StaticFindObject, path)
    return ok and o or nil
end

local function gameThread(fn)
    if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(fn) else fn() end
end

local function later(ms, fn)
    if type(ExecuteWithDelay) == "function" then
        ExecuteWithDelay(math.max(0, math.floor(ms)), function() gameThread(fn) end)
        return true
    end
    return false
end

local function warnOnce(key, fmt, ...)
    if S.warned[key] then return end
    S.warned[key] = true
    log.warn("[dialogue] " .. fmt, ...)
end

local function param(p)
    if p == nil then return nil end
    local ok, v = pcall(function() return p:get() end)
    return ok and v or p
end

-- Object parameters may arrive as a wrapper that needs a second get().
local function objParam(p)
    local v = param(p)
    if v ~= nil and not valid(v) then pcall(function() v = v:get() end) end
    return v
end

local function currentLang(Mod)
    local okT, lt = pcall(function() return Mod and Mod.text and Mod.text.currentLanguage() end)
    if okT and type(lt) == "string" and lt ~= "" then return lt end
    local ok, l = pcall(function() return Mod and Mod.lang and Mod.lang.current() end)
    if ok and type(l) == "string" and l ~= "" then return l end
    return "en"
end

local function textGet(Mod, key, lang)
    local t = Mod and Mod.text
    if type(t) ~= "table" or type(t.get) ~= "function" then return nil end
    local ok, v = pcall(t.get, key, lang)
    if not ok or v == nil then return nil end
    if type(v) == "string" then return v end
    local ok2, s = pcall(function() return v:ToString() end)
    return ok2 and type(s) == "string" and s or nil
end

-- Text as stored locally (Mod.dialogue.add) or in the game's text tables. No replacement/redirect applied.
local function rawTextFor(Mod, key, lang)
    local line = S.lines[key]
    if line then
        local t = defs.pickText(line.text, lang or currentLang(Mod))
        if t then return t, line end
    end
    local t = textGet(Mod, key, lang)
    if t then return t, line end
    return nil, line
end

-- Resolves replacement/redirect chains. Returns text, voice key, final key.
-- A literal replacement keeps the original key's voice; a redirect uses the new key's text and voice.
local function resolveLine(Mod, key, lang)
    local cur, voiceKey = key, key
    local seen = {}
    for _ = 1, 8 do
        local edit = S.lineEdits[cur]
        if edit and edit.text then
            return defs.pickText(edit.text, lang or currentLang(Mod)), voiceKey, cur
        end
        local ov = S.overrides[cur]
        if not ov or seen[cur] then break end
        seen[cur] = true
        if ov.kind == "text" then
            return ov.value, voiceKey, cur
        end
        cur = ov.value
        voiceKey = cur
    end
    local t = rawTextFor(Mod, cur, lang or currentLang(Mod))
    return t, voiceKey, cur
end

local function voiceFor(Mod, key, opts, line)
    if opts and opts.voice ~= nil then return opts.voice end
    if line then
        if line.voice == false then return nil end
        if line.voice ~= nil then return line.voice end
    end
    return PATHS.voiceDir .. key
end

---------------------------------------------------------------------------------------------------
-- display + sound
---------------------------------------------------------------------------------------------------
local function showWidget(str)
    if type(FindAllOf) ~= "function" then return false end
    local ok, list = pcall(FindAllOf, PATHS.dialogueWidget)
    if not ok or type(list) ~= "table" then return false end
    local shown = false
    for _, w in ipairs(list) do
        if valid(w) then
            pcall(function()
                -- only the live instance has its text blocks bound; templates inside other widgets do not
                if valid(w.TextBlock_1Line) then
                    w:OnChangedCurrentDialogueText_Event(makeText(str))
                    shown = true
                end
            end)
        end
    end
    return shown
end

-- Shows a subtitle now and re-asserts it shortly after, like the verified replacement path (the game may update
-- its widget right after a request hook). A newer line cancels the re-assertion.
local function showText(str)
    local shown = showWidget(str)
    if shown then
        S.textGen = S.textGen + 1
        local gen = S.textGen
        later(150, function()
            if S.textGen == gen then showWidget(str) end
        end)
    end
    return shown
end

local function hideWidget()
    S.textGen = S.textGen + 1
    if type(FindAllOf) ~= "function" then return false end
    local ok, list = pcall(FindAllOf, PATHS.dialogueWidget)
    if not ok or type(list) ~= "table" then return false end
    local hidden = false
    for _, w in ipairs(list) do
        if valid(w) then
            pcall(function()
                if valid(w.TextBlock_1Line) then
                    w:OnChangedCurrentDialogueText_Event(makeText(""))
                    pcall(function() w:Out() end)
                    hidden = true
                end
            end)
        end
    end
    return hidden
end

local function loadSound(voice)
    if voice == nil or voice == false then return nil end
    if type(voice) ~= "string" then return valid(voice) and voice or nil end
    local loader = rawget(_G, "LoadAsset")
    if type(loader) == "function" then
        local ok, s = pcall(loader, voice)
        if ok and valid(s) then return s end
    end
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) == "function" then
        local ok, s = pcall(sf, voice)
        if ok and valid(s) then return s end
    end
    return nil
end

local function soundDuration(sound)
    local ok, d = pcall(function() return sound.Duration end)
    if ok and type(d) == "number" and d > 0 then return d end
end

local function playSound(sound, opts)
    if not valid(sound) then return false end
    local gs = static(PATHS.gameplayStatics)
    if not valid(gs) then
        warnOnce("no-gameplay-statics", "GameplayStatics not available; voice disabled")
        return false
    end
    local world = findClass(PATHS.world) or findClass("PlayerController")
    local volume = tonumber(opts and opts.volume) or 1.0
    local pitch = tonumber(opts and opts.pitch) or 1.0
    local ok = pcall(function() gs:PlaySound2D(world, sound, volume, pitch) end)
    if not ok then ok = pcall(function() gs:PlaySound2D(world, sound) end) end
    if not ok then warnOnce("play-sound", "PlaySound2D failed; voice disabled") end
    return ok
end

-- Plays a mod audio file (WAV/OGG/MP3/FLAC) through Mod.audio.playFile. The file is relative to the
-- mod folder. A loader without native audio is a soft failure: the subtitle still shows.
local function stopVoiceHandle()
    local h = S.voiceHandle
    S.voiceHandle = nil
    if h == nil then return false end
    local pa = rawget(_G, "PndmAudio")
    if type(pa) == "table" and type(pa.stop) == "function" then pcall(pa.stop, h) end
    return true
end

local function playAudioFile(Mod, relFile, opts)
    local a = Mod and Mod.audio
    if not (type(a) == "table" and type(a.playFile) == "function") then
        warnOnce("audio-file", "Mod.audio.playFile is unavailable; file voice disabled")
        return nil
    end
    -- One mod voice at a time: a new line stops the previous file voice.
    stopVoiceHandle()
    local playOpts = { volume = opts and opts.volume or nil, bus = "voice", loop = false }
    local ok, handle, err = pcall(a.playFile, relFile, playOpts)
    if not ok then
        warnOnce("audio-file-error:" .. tostring(relFile), "cannot play voice file %s: %s", tostring(relFile), tostring(handle))
        return nil
    end
    if not handle then
        warnOnce("audio-file-error:" .. tostring(relFile), "cannot play voice file %s: %s", tostring(relFile), tostring(err))
        return nil
    end
    S.voiceHandle = handle
    return handle
end

---------------------------------------------------------------------------------------------------
-- native dialogue request path (best effort; untested)
---------------------------------------------------------------------------------------------------
local function method(obj, name, ...)
    if not valid(obj) then return false, "no object" end
    local okf, fn = pcall(function() return obj[name] end)
    if not okf or type(fn) ~= "function" then return false, "no function " .. tostring(name) end
    local ok, res = pcall(fn, obj, ...)
    if not ok then return false, tostring(res) end
    return true, res
end

local function nativeSay(str, opts)
    if opts and opts.native == false then return false end
    local mg = findClass(PATHS.subsystem)
    if not valid(mg) then return false end
    local okA, id = method(mg, PATHS.allocateRequestId)
    if not okA or id == nil then return false end
    local okC = method(mg, PATHS.changeText, id, makeText(str))
    if not okC then
        warnOnce("native-path", "native dialogue request path unavailable; using the subtitle widget")
    end
    return okC
end

---------------------------------------------------------------------------------------------------
-- queue: one mod line at a time
---------------------------------------------------------------------------------------------------
local dispatch -- assigned below (reactions call each other in both directions)
local pump

local function newHandle(item)
    local h = { key = item.key }
    function h:cancel()
        if item.done then return false end
        item.canceled = true
        for i, q in ipairs(S.queue) do
            if q == item then table.remove(S.queue, i); break end
        end
        if S.active == item then
            S.active = nil
            if #S.queue == 0 then hideWidget() end
            if not later(1, function() pump() end) then gameThread(pump) end
        end
        return true
    end
    function h:isActive() return not item.done and not item.canceled end
    function h:onFinished(fn)
        if type(fn) ~= "function" then error("handle:onFinished expects a function", 2) end
        if item.done then return false end
        item.callbacks[#item.callbacks + 1] = fn
        return true
    end
    return h
end

local function newItem(Mod, alive, kind, fields)
    return {
        Mod = Mod, alive = alive, kind = kind, modId = fields.modId,
        key = fields.key, text = fields.text, opts = fields.opts or {},
        seconds = fields.seconds, overlay = fields.overlay,
        callbacks = {}, canceled = false, done = false,
    }
end

local function presentSubtitle(item, str, seconds)
    -- The loader's HUD subtitle overlay is the path that works in every scene, including the Bar where
    -- the game's dialogue widget can exist off-screen. Prefer it when available; fall back to the
    -- game dialogue widget and finally to a toast.
    local overlay = item.overlay
    if type(overlay) == "function" then
        local ok, res = pcall(overlay, str, math.max(0.2, tonumber(seconds) or 4))
        if ok and res ~= false and res ~= nil then return "overlay" end
    end
    local shown = showText(str)
    if shown then return "widget" end
    local ui = item.Mod and item.Mod.ui
    if type(ui) == "table" and type(ui.toast) == "function" then
        pcall(ui.toast, str, seconds)
        return "toast"
    end
    return nil
end

local function deliver(item)
    if item.canceled or not item.alive() then return false, "cancelled" end

    if item.kind == "say" then
        local opts = item.opts
        -- A new line starts: do not leave the previous mod voice file playing under it.
        stopVoiceHandle()
        local lang = opts.lang or currentLang(item.Mod)
        local str, voiceKey, finalKey = resolveLine(item.Mod, item.key, lang)
        if not str then
            warnOnce("notext:" .. tostring(item.modId) .. ":" .. tostring(item.key),
                "no text for key '%s' (add it with Mod.dialogue.add or check Mod.text)", tostring(item.key))
            item.seconds = 0.5
            item.failed = true
            return false, "no text"
        end
        item.text = str
        if opts.native ~= false then pcall(nativeSay, str, opts) end
        local line = S.lines[finalKey]
        local edit = S.lineEdits[finalKey]
        local fileVoice = (edit and edit.voiceFile) or (line and line.voiceFile)
        if opts.voice ~= nil then
            -- explicit voice: an asset path, or false for no voice
            local voice = opts.voice == false and nil or opts.voice
            local sound = loadSound(voice)
            if sound then
                playSound(sound, opts)
                item.seconds = tonumber(opts.seconds) or soundDuration(sound) or defs.estimateSeconds(str)
            else
                item.seconds = tonumber(opts.seconds) or defs.estimateSeconds(str)
            end
        elseif fileVoice then
            playAudioFile(item.Mod, fileVoice, opts)
            item.seconds = tonumber(opts.seconds) or defs.estimateSeconds(str)
        else
            local voice = voiceFor(item.Mod, voiceKey, opts, line)
            local sound = loadSound(voice)
            if sound then
                playSound(sound, opts)
                item.seconds = tonumber(opts.seconds) or soundDuration(sound) or defs.estimateSeconds(str)
            else
                item.seconds = tonumber(opts.seconds) or defs.estimateSeconds(str)
            end
        end
        local surface = presentSubtitle(item, str, item.seconds)
        if not surface or surface == "toast" then
            log.modDebug(item.modId, "[dialogue] no live dialogue widget for '%s'", tostring(item.key))
        end
        return true
    end

    -- subtitle-only mod message
    item.seconds = defs.clampSeconds(item.opts and item.opts.seconds)
    presentSubtitle(item, item.text, item.seconds)
    return true
end

pump = function()
    if S.active then return end
    local item
    while #S.queue > 0 do
        local candidate = table.remove(S.queue, 1)
        if not candidate.canceled and candidate.alive() then item = candidate; break end
    end
    if not item then return end
    S.active = item
    local ok, err = pcall(deliver, item)
    if not ok then
        log.modWarn(item.modId, "[dialogue] line failed: %s", tostring(err))
        item.seconds = 0.5
        item.failed = true
    elseif err == "no text" then
        item.seconds = 0.5
        item.failed = true
    end
    local secs = tonumber(item.seconds) or 2.5
    if secs < 0.2 then secs = 0.2 end
    local function done()
        if S.active == item then S.active = nil end
        item.done = true
        if not item.canceled and not item.failed then
            local callbacks = item.callbacks
            item.callbacks = {}
            for _, fn in ipairs(callbacks) do pcall(fn) end
        end
        pump()
        if S.active == nil then hideWidget() end
    end
    if not later(secs * 1000, done) then done() end
end

local function enqueue(item)
    if #S.queue >= S.queueLimit then
        warnOnce("queue-full", "too many queued lines (%d); dropping '%s'", S.queueLimit, tostring(item.key or item.text))
        return nil, "dialogue queue is full"
    end
    S.queue[#S.queue + 1] = item
    -- Defer one frame so calls made inside a game hook never re-enter the subsystem synchronously.
    if not later(1, pump) then gameThread(pump) end
    return newHandle(item)
end

---------------------------------------------------------------------------------------------------
-- dialogue request hook: replace/redirect lines + bar-talk reactions
---------------------------------------------------------------------------------------------------
local function requestKey(req)
    if req == nil then return nil end
    for _, field in ipairs(PATHS.requestKeyFields) do
        local ok, v = pcall(function() return req[field] end)
        if ok and v ~= nil then
            local s = v
            if type(s) ~= "string" then
                local ok2, t = pcall(function() return v:ToString() end)
                s = ok2 and t or nil
            end
            if type(s) == "string" and s ~= "" and #s <= 200 then return s end
        end
    end
    return nil
end

local function overrideKeyForBody(body)
    if body == "" then return nil end
    for key, ov in pairs(S.overrides) do
        local t = rawTextFor(ov.Mod, key, currentLang(ov.Mod))
        if t and t == body then return key end
    end
    for key, edit in pairs(S.lineEdits) do
        if edit.text then
            local t = defs.pickText(edit.text, currentLang(edit.Mod))
            if t and t == body then return key end
            -- A request without a key exposes only the text it is about to show, i.e. the original.
            local orig = rawTextFor(edit.Mod, key, currentLang(edit.Mod))
            if orig and orig == body then return key end
        end
    end
    return nil
end

local function handleRequest(req)
    local key = requestKey(req)
    local body = text(req and req.Text)
    local speaker = text(req and req.Speaker)

    local match = key
    if not (match and S.overrides[match]) then
        match = overrideKeyForBody(body) or match
    end
    local ov = match and S.overrides[match]
    local edit = match and S.lineEdits[match]
    if ov or edit then
        local owner = ov or edit
        local str, voiceKey, finalKey = resolveLine(owner.Mod, match, currentLang(owner.Mod))
        if str then
            showText(str)
            -- The game will play the original key's voice; only a redirect adds a different one.
            if ov and finalKey ~= match and voiceKey then
                local sound = loadSound(voiceFor(ov.Mod, voiceKey, {}, S.lines[voiceKey]))
                if sound then playSound(sound, {}) end
            end
        end
    end

    if key and key:upper():find("^" .. PATHS.barTalkPrefix) and S.reactions.barTalk then
        local function fire()
            dispatch("barTalk", { event = "barTalk", key = key, text = body, speaker = speaker })
        end
        if not later(0, fire) then gameThread(fire) end
    end
end

local function ensureRequestHook()
    if S.requestHooked ~= nil then return S.requestHooked end
    if type(RegisterHook) ~= "function" then S.requestHooked = false; return false end
    local ok, err = pcall(RegisterHook, PATHS.requestHook, function(_, req)
        local ok2, e = pcall(handleRequest, objParam(req))
        if not ok2 then warnOnce("request-error", "dialogue request hook failed: %s", tostring(e)) end
    end)
    S.requestHooked = ok and true or false
    if not ok then warnOnce("request-hook", "cannot hook %s: %s", PATHS.requestHook, tostring(err)) end
    return S.requestHooked
end

---------------------------------------------------------------------------------------------------
-- reactions
---------------------------------------------------------------------------------------------------
dispatch = function(event, ctx)
    local list = S.reactions[event]
    if not list or #list == 0 then return 0 end
    local n = 0
    local copy = { table.unpack(list) }
    for _, h in ipairs(copy) do
        if h.alive() then
            if ctx.state == nil and h.Mod and h.Mod.game and type(h.Mod.game.state) == "function" then
                local okS, st = pcall(h.Mod.game.state)
                if okS and type(st) == "table" then ctx.state = st end
            end
            local ok, key = pcall(h.fn, ctx)
            if ok then
                n = n + 1
                if type(key) == "string" and key ~= "" then
                    local ok2, err = pcall(h.say, key, { reaction = event })
                    if not ok2 then
                        log.modWarn(h.modId, "[dialogue] reaction '%s' could not say '%s': %s", event, key, tostring(err))
                    end
                end
            else
                log.modError(h.modId, "[dialogue] reaction '%s' failed: %s", event, tostring(key))
            end
        end
    end
    return n
end

local function stateOf(Mod)
    local ok, st = pcall(function() return Mod.game.state() end)
    return ok and type(st) == "table" and st or nil
end

local function ctxBase(Mod, event)
    return { event = event, state = stateOf(Mod) }
end

local function ctxDrink(Mod, ev)
    local c = ctxBase(Mod, "drink")
    if type(ev) == "table" then
        c.who = ev.who
        c.drinks = ev.drinks
        c.drink = ev.drinks and ev.drinks[1] or nil
    end
    if c.state then c.player, c.fam = c.state.player, c.state.fam end
    return c
end

local function ctxTrick(Mod, ev)
    local c = ctxBase(Mod, "trick")
    if type(ev) == "table" then c.trick, c.card = ev, ev end
    return c
end

local function ctxTurn(Mod, ev)
    local c = ctxBase(Mod, "turnStart")
    if type(ev) == "table" then c.state = ev end
    if c.state then c.turn = c.state.turn end
    return c
end

local function ctxBattle(Mod, result, payload)
    local c = ctxBase(Mod, "battleEnd")
    c.result = result
    c.raw = payload
    return c
end

local function ctxBattleFamily(Mod, family, result, payload)
    local c = ctxBattle(Mod, result, payload)
    c.event = family
    return c
end

local function ctxRule(Mod, ev)
    local c = ctxBase(Mod, "ruleChange")
    c.rules, c.ruleIds = ev, ev
    return c
end

local function ctxSoul(Mod, ev)
    local c = ctxBase(Mod, "soul")
    c.soul = ev
    if type(ev) == "table" then
        for k, v in pairs(ev) do if c[k] == nil then c[k] = v end end
    end
    return c
end

local function resultFamily(result)
    if result == "win" or result == "overkill" then return "win" end
    if result == "lose" or result == "overkillLose" then return "lose" end
    if result == "draw" then return "draw" end
    return nil
end

local function onGame(Mod, name, fn, bus)
    if not (Mod and Mod.game and type(Mod.game.on) == "function") then return false, "Mod.game.on unavailable" end
    local ok, off = pcall(bus and bus.on or Mod.game.on, name, fn)
    if not ok then return false, tostring(off) end
    return true
end

local function ensureBattleEnd(Mod, bus)
    if S.source.battleEnd then return true end
    local function handler(payload)
        local result = type(payload) == "table" and payload.result or payload
        local family = resultFamily(result)
        if family then dispatch(family, ctxBattleFamily(Mod, family, result, payload)) end
    end
    if onGame(Mod, "battleEnd", handler, bus) then S.source.battleEnd = true; return true end
    return false
end

local function ensureSource(event, Mod, bus)
    if event == "barTalk" then
        if ensureRequestHook() then S.source.barTalk = true; return true end
        return false
    end
    if S.source[event] then return true end

    local ok = false
    if event == "drink" then
        ok = onGame(Mod, "drink", function(ev) dispatch("drink", ctxDrink(Mod, ev)) end, bus)
    elseif event == "trick" then
        ok = onGame(Mod, "trickUsed", function(ev) dispatch("trick", ctxTrick(Mod, ev)) end, bus)
    elseif event == "turnStart" then
        ok = onGame(Mod, "turnStart", function(ev) dispatch("turnStart", ctxTurn(Mod, ev)) end, bus)
    elseif event == "win" or event == "lose" or event == "draw" then
        ok = ensureBattleEnd(Mod, bus)
    elseif event == "ruleChange" then
        local handler = function(ev) dispatch("ruleChange", ctxRule(Mod, ev)) end
        ok = onGame(Mod, "ruleChanged", handler, bus) or onGame(Mod, "ruleChange", handler, bus)
    elseif event == "soul" then
        local handler = function(ev) dispatch("soul", ctxSoul(Mod, ev)) end
        ok = onGame(Mod, "soul", handler, bus) or onGame(Mod, "soulGained", handler, bus)
    end

    if ok then S.source[event] = true; return true end
    local warnKey = (event == "win" or event == "lose" or event == "draw") and "source:battleEnd" or ("source:" .. event)
    warnOnce(warnKey,
        "reactions for '%s' are not available in this game build; use Mod.dialogue.emit to feed them", event)
    return false
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
function M.forMod(modInfo, api, Mod)
    Mod = Mod or {}
    local id = modInfo.id
    local function alive() return modInfo.enabled ~= false end
    local function register(records, key, value, undo)
        records[key] = value
        ownership.defer(modInfo, "dialogue registration " .. key, function()
            if records[key] == value then
                records[key] = nil
                if undo then return undo(value) end
            end
        end)
    end
    local function restoreVoice(edit)
        if edit.replacement then return edit.replacement:restore() end
        return true
    end
    local d = {}
    local overlaySubtitle = type(Mod.ui) == "table" and type(Mod.ui.subtitle) == "function"
        and Mod.ui.subtitle or nil

    -- add{ key, text = { en = "...", ja = "..." }, voice = "/Game/...", group = "Event" }
    function d.add(def)
        if not alive() then return nil, "mod is disabled" end
        if type(def) ~= "table" then return nil, "add expects a table" end
        local key, err = defs.validateKey(def.key)
        if not key then return nil, tostring(err) end
        local langs, lerr = defs.normalizeLangs(def.text)
        if not langs then return nil, tostring(lerr) end
        local group = def.group or "Event"
        if type(group) ~= "string" or group == "" then return nil, "group must be a non-empty string" end

        local existing = S.lines[key]
        if existing and existing.modId ~= id then
            return nil, "line '" .. key .. "' is already defined by mod " .. tostring(existing.modId)
        end

        local voice, voiceFile = def.voice, nil
        if voice ~= nil and voice ~= false then
            if type(voice) ~= "string" then return nil, "voice must be an asset path, an audio file, false or nil" end
            if not voice:find("^/Game/") and not voice:find("^/Script/") then
                if looksLikeAudioFile(voice) then
                    voiceFile = voice
                    voice = nil
                else
                    log.modWarn(id, "[dialogue] add '%s': voice '%s' is not a cooked asset path or " ..
                        "a WAV/OGG/MP3/FLAC file; the line will be silent", key, voice)
                    voice = nil
                end
            end
        end

        if not existing and rawTextFor(Mod, key) then
            log.modWarn(id, "[dialogue] add '%s': this text key already exists; the line overrides it", key)
        end

        local textApi = Mod and Mod.text
        if textApi and type(textApi.add) == "function" then
            local ok, res, aerr = pcall(textApi.add, group, key, langs)
            if not ok then
                log.modWarn(id, "[dialogue] add '%s': text table not updated: %s", key, tostring(res))
            elseif res == false then
                log.modWarn(id, "[dialogue] add '%s': text table not updated: %s", key, tostring(aerr or "rejected"))
            elseif res == nil and aerr ~= nil then
                log.modWarn(id, "[dialogue] add '%s': text table not updated: %s", key, tostring(aerr))
            end
        else
            log.modWarn(id, "[dialogue] add '%s': Mod.text is unavailable; the line only works as a literal subtitle", key)
        end

        register(S.lines, key, { text = langs, voice = voice, voiceFile = voiceFile, group = group, modId = id, Mod = Mod })
        return true
    end

    -- addLine(def): Mod.dialogue.add with a file voice. Same fields; `voice` may be a WAV/OGG/MP3/FLAC
    -- file in the mod folder ("voice/hello.ogg") or a cooked SoundWave asset path.
    function d.addLine(def)
        return d.add(def)
    end

    -- say(key, opts): opts = voice (path|false), lang, seconds, volume, pitch, native
    function d.say(key, opts)
        if not alive() then return nil, "mod is disabled" end
        local k, err = defs.validateKey(key)
        if not k then return nil, tostring(err) end
        opts = type(opts) == "table" and opts or {}
        local str = resolveLine(Mod, k, opts.lang)
        if not str then return nil, "no text for key '" .. k .. "'" end
        local item = newItem(Mod, alive, "say", { modId = id, key = k, opts = opts, overlay = overlaySubtitle })
        local h, err = enqueue(item)
        if h then
            if type(opts.onFinished) == "function" then h:onFinished(opts.onFinished) end
            ownership.defer(modInfo, "dialogue queue " .. k, function()
                if h:isActive() then return h:cancel() end
            end)
        end
        return h, err
    end

    -- replace(key, "new text") or replace(key, "NEW_KEY") or replace(key, { text = "..." } / { key = "..." })
    function d.replace(key, newKeyOrText)
        if not alive() then return nil, "mod is disabled" end
        local k, err = defs.validateKey(key)
        if not k then return nil, tostring(err) end
        local kind, value
        if type(newKeyOrText) == "table" then
            if type(newKeyOrText.key) == "string" then
                kind, value = "key", newKeyOrText.key
            elseif type(newKeyOrText.text) == "string" then
                kind, value = "text", newKeyOrText.text
            else
                return nil, "replace expects a string or { key = ... } / { text = ... }"
            end
        elseif type(newKeyOrText) == "string" then
            value = newKeyOrText
            if S.lines[value] or rawTextFor(Mod, value) or defs.looksLikeKey(value) then
                kind = "key"
            else
                kind = "text"
            end
        else
            return nil, "replace expects a string or a table"
        end
        if kind == "key" then
            local nk, kerr = defs.validateKey(value)
            if not nk then return nil, tostring(kerr) end
            value = nk
        end
        local old = S.overrides[k]
        if old and old.modId ~= id then
            log.modWarn(id, "[dialogue] replace '%s' overrides mod '%s'", k, tostring(old.modId))
        end
        if not ensureRequestHook() then
            return nil, "cannot hook the dialogue request path"
        end
        register(S.overrides, k, { kind = kind, value = value, modId = id, Mod = Mod })
        return true
    end

    -- replaceLine(key, { text = {en=...} | nil, voice = "voice/x.ogg" | nil })
    -- Text is shown through the dialogue widget/request path; a voice file replaces the game's SoundWave
    -- through Mod.audio.replace (muted original + the file played on the "voice" bus when the line shows).
    function d.replaceLine(key, edit)
        if not alive() then return nil, "mod is disabled" end
        local k, err = defs.validateKey(key)
        if not k then return nil, tostring(err) end
        if type(edit) ~= "table" then
            return nil, "replaceLine expects { text = <languages>, voice = <audio file> }"
        end
        if edit.text == nil and edit.voice == nil then
            return nil, "replaceLine needs text and/or voice"
        end
        local out = { modId = id, Mod = Mod }
        if edit.text ~= nil then
            local langs, lerr = defs.normalizeLangs(edit.text)
            if not langs then return nil, tostring(lerr) end
            out.text = langs
            if not ensureRequestHook() then
                return nil, "cannot hook the dialogue request path"
            end
        end
        local voiceFile
        if edit.voice ~= nil then
            if type(edit.voice) ~= "string" or edit.voice == "" then
                return nil, "voice must be an audio file path"
            end
            if edit.voice:find("^/Game/") or edit.voice:find("^/Script/") then
                return nil, "voice must be a WAV/OGG/MP3/FLAC file; use Mod.audio.replace for cooked SoundWaves"
            end
            if not looksLikeAudioFile(edit.voice) then
                return nil, "voice file must end in .wav, .ogg, .mp3 or .flac"
            end
            voiceFile = edit.voice
        end

        local old = S.lineEdits[k]
        if old and old.modId ~= id then
            log.modWarn(id, "[dialogue] replaceLine '%s' overrides mod '%s'", k, tostring(old.modId))
        end
        if old then
            local ok, err = ownership.run(function() return restoreVoice(old) end)
            if not ok then return false, err end
        end

        if voiceFile then
            out.voiceFile = voiceFile
            local audio = Mod and Mod.audio
            if type(audio) == "table" and type(audio.replace) == "function" then
                local ok, handle, aerr = pcall(audio.replace, k, voiceFile, { bus = "voice" })
                if ok and handle then
                    out.replacement = handle
                    -- The game's own line is played by the replacement's dialogue event; say() also
                    -- uses out.voiceFile so a mod-initiated line has the custom voice.
                else
                    log.modWarn(id, "[dialogue] replaceLine '%s': voice replacement unavailable (%s); " ..
                        "the file is used by say() only", k, tostring(ok and aerr or handle))
                end
            end
        end
        register(S.lineEdits, k, out, restoreVoice)
        return true
    end

    -- restoreLine(key): remove a replaceLine() edit and restore the original voice.
    function d.restoreLine(key)
        local k, err = defs.validateKey(key)
        if not k then return nil, tostring(err) end
        local edit = S.lineEdits[k]
        if not edit then return false, "line is not replaced" end
        if edit.modId ~= id then return false, "replaced by mod " .. tostring(edit.modId) end
        local ok, detail = ownership.run(function() return restoreVoice(edit) end)
        if not ok then return false, detail end
        S.lineEdits[k] = nil
        return true
    end

    -- redirect(oldKey, newKey): the request's line is replaced by the new key's text and voice.
    function d.redirect(oldKey, newKey)
        if not alive() then return nil, "mod is disabled" end
        local a, err = defs.validateKey(oldKey)
        if not a then return nil, tostring(err) end
        local b, err2 = defs.validateKey(newKey)
        if not b then return nil, tostring(err2) end
        local old = S.overrides[a]
        if old and old.modId ~= id then
            log.modWarn(id, "[dialogue] redirect '%s' overrides mod '%s'", a, tostring(old.modId))
        end
        if not ensureRequestHook() then
            return nil, "cannot hook the dialogue request path"
        end
        register(S.overrides, a, { kind = "key", value = b, modId = id, Mod = Mod })
        return true
    end

    -- react(event, fn(ctx) -> key|nil); events: drink, trick, win, lose, draw, ruleChange, soul, barTalk, turnStart
    function d.react(event, fn)
        if not REACTION_EVENTS[event] then
            local names = {}
            for k in pairs(REACTION_EVENTS) do names[#names + 1] = k end
            table.sort(names)
            error("Mod.dialogue.react: unknown event '" .. tostring(event) .. "' (known: " .. table.concat(names, ", ") .. ")", 2)
        end
        if type(fn) ~= "function" then error("Mod.dialogue.react expects a function", 2) end
        local h = {
            fn = fn, modId = id, alive = alive, Mod = Mod,
            say = function(k, o) return d.say(k, o) end,
        }
        local list = S.reactions[event]
        if not list then list = {}; S.reactions[event] = list end
        list[#list + 1] = h
        ensureSource(event, Mod, api and api.gameBus)
        return ownership.subscription(modInfo, "dialogue reaction " .. event, function()
            for i, v in ipairs(list) do
                if v == h then table.remove(list, i); return true end
            end
            return false
        end)
    end

    -- pool{ { key="A", weight=2, when=function(ctx) ... end }, ... } -> picker
    function d.pool(entries, opts)
        local list, err = defs.normalizePool(entries)
        if not list then return nil, tostring(err) end
        opts = type(opts) == "table" and opts or {}
        local rng
        if opts.seed ~= nil and Mod and Mod.util and type(Mod.util.random) == "function" then
            local ok, r = pcall(Mod.util.random, opts.seed)
            if ok then rng = r end
        end
        local picker = { entries = list }
        function picker:pick(ctx, r)
            return defs.pickWeighted(self.entries, ctx, r or rng)
        end
        function picker:say(ctx, sayOpts)
            sayOpts = type(sayOpts) == "table" and sayOpts or {}
            local key = self:pick(ctx, sayOpts.rng)
            if not key then return nil, "no eligible pool entry" end
            local handle, serr = d.say(key, sayOpts)
            if not handle then return nil, serr end
            return handle, key
        end
        return setmetatable(picker, {
            __call = function(self, ctx, r) return self:pick(ctx, r) end,
        })
    end

    -- subtitle(text, seconds): a mod message through the game's dialogue widget (no voice, no Femme line).
    function d.subtitle(str, seconds)
        if type(str) ~= "string" or str == "" then return nil, "subtitle expects a non-empty string" end
        local item = newItem(Mod, alive, "subtitle", {
            modId = id, text = str, opts = { seconds = defs.clampSeconds(seconds) },
            overlay = overlaySubtitle,
        })
        return enqueue(item)
    end

    -- choice{prompt=key, options={{text=..., when=fn, onPick=fn}}}: a standalone mod-owned modal.
    -- This deliberately does not hook or mutate choices owned by a game script.
    function d.choice(def)
        if type(def) ~= "table" then return nil, "choice expects a table" end
        if type(def.prompt) ~= "string" or def.prompt == "" then return nil, "choice.prompt must be a text key" end
        if type(def.options) ~= "table" then return nil, "choice.options must be a table" end
        local ui = Mod.ui
        if type(ui) ~= "table" or type(ui.message) ~= "function" then return nil, "Mod.ui.message is unavailable" end
        if not alive() then return nil, "mod is disabled" end
        local prompt = resolveLine(Mod, def.prompt, currentLang(Mod))
        if type(prompt) ~= "string" or prompt == "" then return nil, "no text for prompt '" .. def.prompt .. "'" end

        local buttons, picks = {}, {}
        for _, option in ipairs(def.options) do
            if type(option) ~= "table" or type(option.text) ~= "string" or option.text == "" then
                return nil, "each choice option needs non-empty text"
            end
            if option.when ~= nil and type(option.when) ~= "function" then
                return nil, "choice option when must be a function"
            end
            if option.onPick ~= nil and type(option.onPick) ~= "function" then
                return nil, "choice option onPick must be a function"
            end
            local include = true
            if option.when then
                local ok, result = pcall(option.when)
                include = ok and result == true
                if not ok then log.modWarn(id, "[dialogue] choice condition failed: %s", tostring(result)) end
            end
            if include then
                local label = textGet(Mod, option.text, currentLang(Mod)) or option.text
                buttons[#buttons + 1] = label
                picks[#buttons] = option.onPick or false
            end
        end
        if #buttons == 0 then return nil, "choice has no eligible options" end

        local selected = false
        local ok, handle = pcall(ui.message, prompt, "", buttons, function(_, index)
            if selected or not alive() then return end
            index = tonumber(index)
            if not index or index ~= math.floor(index) or index < 1 or index > #picks then return end
            selected = true
            local callback = picks[index]
            if callback then
                local cbok, err = pcall(callback)
                if not cbok then log.modError(id, "[dialogue] choice callback failed: %s", tostring(err)) end
            end
        end)
        if not ok or handle == nil then return nil, ok and "choice UI unavailable" or tostring(handle) end
        if type(handle.close) == "function" then
            ownership.defer(modInfo, "dialogue choice", function()
                if not handle.isOpen or handle:isOpen() then return handle:close() end
            end)
        end
        return handle
    end

    -- emit(event, ctx): feed a reaction from a custom game integration or another mod (advanced).
    function d.emit(event, ctx)
        if not REACTION_EVENTS[event] then return 0 end
        if type(ctx) ~= "table" then ctx = {} end
        ctx.event = ctx.event or event
        return dispatch(event, ctx)
    end

    local function choiceSessionKey(w)
        if w == nil then return nil end
        local ok, addr = pcall(function() return w:GetAddress() end)
        return (ok and addr) or w
    end

    local function readChoiceText(v)
        if type(v) == "string" then return v end
        if v == nil then return "" end
        local ok, s = pcall(function() return v:ToString() end)
        return ok and type(s) == "string" and s or tostring(v)
    end

    local function makeFText(str)
        local ft = rawget(_G, "FText")
        if type(ft) == "function" then
            local ok, res = pcall(ft, str)
            if ok and res ~= nil then return res end
        end
        return str
    end

    local function ensureChoiceHooks()
        if S.choiceHooked ~= nil then return S.choiceHooked end
        local reg = rawget(_G, "RegisterHook")
        if type(reg) ~= "function" then
            S.choiceHooked = false
            return false
        end
        local okSet = pcall(reg, PATHS.choiceSetChoices, function(self, choicesParam)
            local widget = (type(self) == "userdata" or type(self) == "table") and self.get and self:get() or self
            local arr = (type(choicesParam) == "userdata" or type(choicesParam) == "table") and choicesParam.get and choicesParam:get() or choicesParam
            if not arr then return end
            local origTexts = {}
            local origCount = 0
            pcall(function()
                if type(arr.GetArrayNum) == "function" then
                    origCount = arr:GetArrayNum()
                    for i = 1, origCount do
                        origTexts[i] = readChoiceText(arr[i])
                    end
                elseif type(arr) == "table" then
                    origCount = #arr
                    for i = 1, origCount do
                        origTexts[i] = readChoiceText(arr[i])
                    end
                end
            end)

            local ctx = { choices = origTexts, count = origCount, widget = widget }
            local active = {}
            for _, rec in ipairs(S.injectedChoices) do
                if rec.active and rec.alive() then
                    local okWhen = true
                    if rec.when then
                        local okW, resW = pcall(rec.when, ctx)
                        okWhen = okW and resW == true
                    end
                    if okWhen then active[#active + 1] = rec end
                end
            end
            if #active == 0 then return end
            table.sort(active, function(a, b)
                if a.order ~= b.order then return a.order < b.order end
                return a.seq < b.seq
            end)

            local mapped = {}
            for i, rec in ipairs(active) do
                local idx0 = origCount + i - 1
                local label = textGet(rec.Mod, rec.text, currentLang(rec.Mod)) or rec.text
                local ftxt = makeFText(label)
                local appended = pcall(function()
                    if type(arr.Set) == "function" then
                        -- Native TArray 1-based indexing or Add
                        if type(arr.Add) == "function" then
                            arr:Add(ftxt)
                        else
                            arr[origCount + i] = ftxt
                        end
                    else
                        arr[#arr + 1] = ftxt
                    end
                end)
                if appended then
                    mapped[idx0] = rec
                end
            end
            if #active > 0 and type(choicesParam) == "userdata" then
                local okS, setFn = pcall(function() return choicesParam.set end)
                if okS and type(setFn) == "function" then
                    pcall(function() choicesParam:set(arr) end)
                end
            end
            local session = { baseCount = origCount, entries = mapped, widget = widget }
            local key = choiceSessionKey(widget)
            if key then S.choiceSessions[key] = session end
            S.lastChoiceSession = session
        end)

        local function onChoiceIndex(self, indexParam, hookCtx)
            local host = (type(self) == "userdata" or type(self) == "table") and self.get and self:get() or self
            local idx = (type(indexParam) == "userdata" or type(indexParam) == "table") and indexParam.get and indexParam:get() or indexParam
            idx = tonumber(idx)
            if not idx then return end
            local activeWidget = nil
            pcall(function() activeWidget = host and host.ActiveWidget end)
            local key = choiceSessionKey(activeWidget) or choiceSessionKey(host)
            local session = (key and S.choiceSessions[key]) or S.lastChoiceSession
            if not session or idx < session.baseCount then return end
            local rec = session.entries[idx]
            if not rec or not rec.active or not rec.alive() then return end

            local okPick, fwd = pcall(rec.onPick, {
                index = idx,
                baseCount = session.baseCount,
                widget = session.widget,
                host = host,
            })
            if not okPick then
                log.modError(rec.modId, "[dialogue] injectChoice onPick failed: %s", tostring(fwd))
            end
            local targetIdx = tonumber(fwd) or rec.forwardIndex
            if targetIdx and targetIdx >= 0 and targetIdx < session.baseCount
                and (type(indexParam) == "userdata" or type(indexParam) == "table")
                and type(indexParam.set) == "function" then
                pcall(function() indexParam:set(math.floor(targetIdx)) end)
            else
                if (type(hookCtx) == "userdata" or type(hookCtx) == "table") and type(hookCtx.skip) == "function" then
                    pcall(function() hookCtx:skip() end)
                end
                if session.widget then
                    pcall(function() session.widget:RemoveFromParent() end)
                end
                if host and type(host.FinishExecute) == "function" then
                    pcall(function() host:FinishExecute() end)
                end
            end
            if key then S.choiceSessions[key] = nil end
            if S.lastChoiceSession == session then S.lastChoiceSession = nil end
        end

        pcall(reg, PATHS.waitChoiceSelected, onChoiceIndex)
        pcall(reg, PATHS.menuChoiceResult, onChoiceIndex)

        local function normalizeObject(value)
            if value == nil then return nil end
            local ok, inner = pcall(function() return value.get and value:get() end)
            if ok and inner ~= nil then return inner end
            return value
        end

        local function cleanupRecord(rec)
            for _, entry in ipairs(rec.liveButtons or {}) do
                if entry.name then S.choiceButtons[entry.name] = nil end
                if valid(entry.button) then
                    pcall(function() entry.button:RemoveFromParent() end)
                    if valid(entry.panel) then pcall(function() entry.panel:RemoveChild(entry.button) end) end
                end
            end
            rec.liveButtons = nil
        end

        local function collectActive(widget, origCount, origTexts)
            local ctx = { choices = origTexts, count = origCount, widget = widget }
            local active = {}
            for _, rec in ipairs(S.injectedChoices) do
                if rec.active and rec.alive() then
                    local okWhen = true
                    if rec.when then
                        local okW, resW = pcall(rec.when, ctx)
                        okWhen = okW and resW == true
                    end
                    if okWhen then active[#active + 1] = rec end
                end
            end
            table.sort(active, function(a, b)
                if a.order ~= b.order then return a.order < b.order end
                return a.seq < b.seq
            end)
            return active
        end

        local okBuilt = pcall(reg, PATHS.choiceBuilt, function(self)
            local widget = normalizeObject(self)
            if not valid(widget) then return end
            local preview = nil
            pcall(function() preview = widget.PreviewChoices end)
            local origCount, origTexts = 0, {}
            if preview ~= nil then
                local okn, n = pcall(function() return preview:GetArrayNum() end)
                if okn and type(n) == "number" then
                    origCount = n
                    for i = 1, n do
                        local okv, v = pcall(function() return preview[i] end)
                        origTexts[i] = readChoiceText(okv and v or nil)
                    end
                end
            end
            if origCount == 0 then
                local okn, n = pcall(function() return widget:GetChoiceCount() end)
                if okn and type(n) == "number" then origCount = n end
            end
            local active = collectActive(widget, origCount, origTexts)
            if #active == 0 then return end
            local panel = nil
            local btnClass = nil
            pcall(function() panel = widget.ChoicePanel; btnClass = widget.ChoiceButtonClass end)
            local wbl = static(PATHS.widgetBlueprintLibrary)
            local world = findClass("World")
            local pc = nil
            local gs = static("/Script/Engine.Default__GameplayStatics")
            local gi = findClass("GameInstance")
            if gs and gi then pcall(function() pc = gs:GetPlayerController(gi, 0) end) end
            if not valid(panel) or not valid(btnClass) or not valid(wbl) or not valid(world) or not valid(pc) then
                warnOnce("choice-hook-unavailable", "choice widget injection unavailable")
                return
            end
            for i, rec in ipairs(active) do
                if rec.liveButtons ~= nil then cleanupRecord(rec) end
                local label = textGet(rec.Mod, rec.text, currentLang(rec.Mod)) or rec.text
                local okCreate, btn = pcall(function() return wbl:Create(world, btnClass, pc) end)
                if okCreate and valid(btn) then
                    pcall(function() btn:SetText(makeFText(label)) end)
                    local okAdd = pcall(function() return panel:AddChild(btn) end)
                    if not okAdd then pcall(function() btn:AddToViewport(10) end) end

                    local okName, bname = pcall(function() return btn:GetFullName() end)
                    if okName and type(bname) == "string" then
                        local entry = { rec = rec, index = origCount + i - 1, baseCount = origCount, widget = widget, button = btn, panel = panel, name = bname }
                        S.choiceButtons[bname] = entry
                        rec.liveButtons = rec.liveButtons or {}
                        rec.liveButtons[#rec.liveButtons + 1] = entry
                        rec.cleanup = cleanupRecord
                    end
                end
            end
        end)

        local okClick = pcall(reg, PATHS.navButtonClick, function(self)
            local obj = normalizeObject(self)
            local okName, name = pcall(function() return obj:GetFullName() end)
            if not okName or type(name) ~= "string" then return end
            local entry = S.choiceButtons[name]
            if not entry then return end
            local rec = entry.rec
            if not rec or not rec.active or not rec.alive() then return end
            local okPick, fwd = pcall(rec.onPick, {
                index = entry.index,
                baseCount = entry.baseCount,
                widget = entry.widget,
                host = entry.widget,
            })
            if not okPick then log.modError(rec.modId, "[dialogue] injectChoice onPick failed: %s", tostring(fwd)) end
            entry.picked = true
        end)

        S.choiceHooked = okSet == true or okBuilt == true or okClick == true
        return S.choiceHooked
    end

    -- injectChoice{ text, when?, onPick, order?, forwardIndex? } -> handle | nil, err
    function d.injectChoice(def)
        if not alive() then return nil, "mod is disabled" end
        if type(def) ~= "table" then return nil, "injectChoice expects a table" end
        if type(def.text) ~= "string" or def.text == "" then
            return nil, "injectChoice.text must be a non-empty string or text key"
        end
        if def.when ~= nil and type(def.when) ~= "function" then
            return nil, "injectChoice.when must be a function"
        end
        if type(def.onPick) ~= "function" then
            return nil, "injectChoice.onPick must be a function"
        end
        local order = tonumber(def.order) or 0
        if order ~= order or order == math.huge or order == -math.huge then order = 0 end
        local fwd = def.forwardIndex ~= nil and tonumber(def.forwardIndex) or nil

        S.nextChoiceSeq = S.nextChoiceSeq + 1
        local rec = {
            seq = S.nextChoiceSeq,
            text = def.text,
            when = def.when,
            onPick = def.onPick,
            order = order,
            forwardIndex = fwd,
            modId = id,
            Mod = Mod,
            alive = alive,
            active = true,
        }
        S.injectedChoices[#S.injectedChoices + 1] = rec
        ensureChoiceHooks()

        local handle = { active = true }
        function handle:off()
            if not self.active then return false end
            self.active, rec.active = false, false
            for i = #S.injectedChoices, 1, -1 do
                if S.injectedChoices[i] == rec then table.remove(S.injectedChoices, i); break end
            end
            if type(rec.cleanup) == "function" then pcall(rec.cleanup, rec) end
            return true
        end
        function handle:isActive() return self.active end

        ownership.defer(modInfo, "dialogue injected choice", function()
            if handle.active then return handle:off() end
        end)
        return handle
    end

    -- Convenience alias requested for mod messages: Mod.ui.subtitle(text, seconds).
    if type(Mod.ui) == "table" and Mod.ui.subtitle == nil then Mod.ui.subtitle = d.subtitle end

    return d
end

-- Test/helper hook: clears all module state. Not part of the public mod API.
function M._reset()
    stopVoiceHandle()
    for _, edit in pairs(S.lineEdits) do
        if edit.replacement then pcall(edit.replacement.restore, edit.replacement) end
    end
    S.lines, S.lineEdits, S.overrides, S.reactions, S.queue = {}, {}, {}, {}, {}
    S.active, S.textGen, S.requestHooked = nil, 0, nil
    S.source, S.warned = {}, {}
    S.injectedChoices, S.choiceSessions, S.choiceButtons, S.lastChoiceSession, S.choiceHooked = {}, {}, {}, nil, nil
end

return M
