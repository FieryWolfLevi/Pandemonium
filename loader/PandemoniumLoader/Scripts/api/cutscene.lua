-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.cutscene: Mod.cutscene. On-demand cutscenes (video, LevelSequence, EventScript, scripted steps)
-- with guaranteed single-shot completion callbacks and safe interruption / automatic cleanup.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}
M.apiVersion = require("core.version")

local VIDEO_EXT = { mp4 = true, wmv = true, mov = true, webm = true, mkv = true }

local PATHS = {
    gameplayStatics = "/Script/Engine.Default__GameplayStatics",
    levelSequencePlayer = "/Script/LevelSequence.Default__LevelSequencePlayer",
    eventScriptSubsystem = "BCS_EventScriptSubsystem",
    mediaPlayerClass = "/Script/MediaAssets.MediaPlayer",
    mediaTextureClass = "/Script/MediaAssets.MediaTexture",
    userWidgetClass = "/Script/UMG.UserWidget",
    overlayClass = "/Script/UMG.Overlay",
    imageClass = "/Script/UMG.Image",
    borderClass = "/Script/UMG.Border",
    widgetBlueprintLibrary = "/Script/UMG.Default__WidgetBlueprintLibrary",
}

---------------------------------------------------------------------------------------------------
-- pure helpers
---------------------------------------------------------------------------------------------------
local P = {}

function P.classifySource(source)
    if type(source) == "function" then return "custom" end
    if type(source) == "table" then
        if #source > 0 or type(source.steps) == "table" then return "steps" end
        return nil, "table source must be an array of steps or contain steps"
    end
    if type(source) == "string" and source ~= "" then
        local ext = source:match("%.([%w]+)$")
        if ext and VIDEO_EXT[ext:lower()] then return "video" end
        if source:find("LS_", 1, true) or source:find("LevelSequence", 1, true) then return "sequence" end
        if source:find("ES_", 1, true) or source:find("EventScript", 1, true) then return "script" end
        if source:find("^/Game/") then return "sequence" end
        return nil, "unrecognized cutscene source '" .. source .. "'"
    end
    if type(source) == "userdata" then
        return "object"
    end
    return nil, "cutscene source must be a video path, sequence/script path, steps table, or function"
end

function P.normalizePlayOpts(sourceOrOpts, opts)
    local src = sourceOrOpts
    local o = type(opts) == "table" and opts or {}
    if type(sourceOrOpts) == "table" and sourceOrOpts.source ~= nil then
        src = sourceOrOpts.source
        o = sourceOrOpts
    elseif type(sourceOrOpts) == "table" and type(sourceOrOpts.run) == "function" then
        src = sourceOrOpts.run
        o = sourceOrOpts
    elseif type(sourceOrOpts) == "table" and type(sourceOrOpts.steps) == "table" then
        src = sourceOrOpts.steps
        o = sourceOrOpts
    end

    local kind, err = P.classifySource(src)
    if not kind then return nil, err end

    if o.onComplete ~= nil and type(o.onComplete) ~= "function" then
        return nil, "onComplete must be a function"
    end
    if o.onInterrupt ~= nil and type(o.onInterrupt) ~= "function" then
        return nil, "onInterrupt must be a function"
    end
    local maxSeconds = o.maxSeconds
    if maxSeconds ~= nil then
        maxSeconds = tonumber(maxSeconds)
        if not maxSeconds or maxSeconds <= 0 or maxSeconds ~= maxSeconds then
            return nil, "maxSeconds must be a positive number"
        end
    end
    local volume = o.volume ~= nil and tonumber(o.volume) or 1.0
    if not volume or volume < 0 then volume = 0 elseif volume > 2 then volume = 2 end

    return {
        kind = kind,
        source = src,
        skippable = o.skippable ~= false,
        hideHud = o.hideHud ~= false,
        pause = o.pause == true,
        audio = type(o.audio) == "string" and o.audio or nil,
        volume = volume,
        maxSeconds = maxSeconds,
        onComplete = o.onComplete,
        onInterrupt = o.onInterrupt,
    }
end

M.pure = P

---------------------------------------------------------------------------------------------------
-- shared state
---------------------------------------------------------------------------------------------------
local S = {
    active = nil,
    nextId = 0,
}

local function G(name) return rawget(_G, name) end

local function valid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function worldContext()
    local f = G("FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, w = pcall(f, "World")
    return (ok and valid(w)) and w or nil
end

local function staticFind(path)
    local f = G("StaticFindObject")
    if type(f) ~= "function" then return nil end
    local ok, o = pcall(f, path)
    return (ok and valid(o)) and o or nil
end

local function staticLoad(path)
    local f = G("StaticLoadObject")
    if type(f) ~= "function" then return staticFind(path) end
    local ok, o = pcall(f, path)
    return (ok and valid(o)) and o or staticFind(path)
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
function M.forMod(m, api, Mod)
    local id = m.id
    local alive = function() return m.enabled ~= false end

    local cutscene = {}

    function cutscene.isPlaying()
        return S.active ~= nil and S.active.playing == true
    end

    function cutscene.current()
        if not S.active or not S.active.playing then return nil end
        return S.active.handle
    end

    function cutscene.stop(reason)
        if not S.active or not S.active.playing then return false end
        return S.active.handle:stop(reason or "stopped")
    end

    function cutscene.play(sourceOrOpts, opts)
        if not alive() then return nil, "mod is disabled" end
        local cfg, err = P.normalizePlayOpts(sourceOrOpts, opts)
        if not cfg then return nil, err end

        if S.active and S.active.playing then
            pcall(function() S.active.handle:stop("superseded") end)
        end

        S.nextId = S.nextId + 1
        local session = {
            id = S.nextId,
            modId = id,
            playing = true,
            completed = false,
            undo = {},
            onCompleteList = {},
            onInterruptList = {},
        }
        if cfg.onComplete then session.onCompleteList[1] = cfg.onComplete end
        if cfg.onInterrupt then session.onInterruptList[1] = cfg.onInterrupt end

        local handle = { id = session.id, kind = cfg.kind }
        session.handle = handle

        local function finalize(completed, reason)
            if session.completed then return false end
            session.completed = true
            session.playing = false
            if S.active == session then S.active = nil end

            local okDrain, drainErr = ownership.drain(session.undo)
            if not okDrain then
                ownership.failed(m, "cutscene cleanup", drainErr)
            end

            if not completed then
                for _, fn in ipairs(session.onInterruptList) do
                    local ok, ferr = pcall(fn, reason)
                    if not ok then log.modError(id, "[cutscene] onInterrupt error: %s", tostring(ferr)) end
                end
            end
            for _, fn in ipairs(session.onCompleteList) do
                local ok, ferr = pcall(fn, completed == true, reason)
                if not ok then log.modError(id, "[cutscene] onComplete error: %s", tostring(ferr)) end
            end
            return true
        end

        function handle:isPlaying() return session.playing == true end
        function handle:stop(reason) return finalize(false, reason or "stopped") end
        function handle:skip() return finalize(false, "skipped") end
        function handle:interrupt(reason) return finalize(false, reason or "interrupted") end
        function handle:onComplete(fn)
            if type(fn) == "function" then
                if session.completed then
                    pcall(fn, session.won == true, session.reason)
                else
                    session.onCompleteList[#session.onCompleteList + 1] = fn
                end
            end
            return self
        end
        function handle:onInterrupt(fn)
            if type(fn) == "function" then
                session.onInterruptList[#session.onInterruptList + 1] = fn
            end
            return self
        end

        S.active = session

        ownership.defer(m, "cutscene #" .. session.id, function()
            if session.playing then return finalize(false, "modDisabled") end
        end)

        -- HUD hide/restore
        if cfg.hideHud and Mod and Mod.world and type(Mod.world.hud) == "function" then
            local okH = pcall(Mod.world.hud, false)
            if okH then
                session.undo[#session.undo + 1] = function()
                    pcall(Mod.world.hud, true)
                end
            end
        end

        -- Pause/unpause
        if cfg.pause then
            local gs = staticFind(PATHS.gameplayStatics)
            local w = worldContext()
            if gs and w then
                local okP = pcall(function() gs:SetGamePaused(w, true) end)
                if okP then
                    session.undo[#session.undo + 1] = function()
                        if valid(gs) and valid(w) then pcall(function() gs:SetGamePaused(w, false) end) end
                    end
                end
            end
        end

        -- Optional skip keybind
        if cfg.skippable and type(G("RegisterKeyBind")) == "function" and type(G("Key")) == "table" then
            local keyCode = G("Key").ESCAPE
            if keyCode then
                local okK, kid = pcall(G("RegisterKeyBind"), keyCode, function()
                    if session.playing then
                        local exec = G("ExecuteInGameThread")
                        if type(exec) == "function" then
                            exec(function() finalize(false, "skipped") end)
                        else
                            finalize(false, "skipped")
                        end
                    end
                end)
                if okK and kid then
                    session.undo[#session.undo + 1] = function()
                        local unreg = G("UnregisterKeyBind")
                        if type(unreg) == "function" then pcall(unreg, kid) end
                    end
                end
            end
        end

        -- Optional safety timeout
        if cfg.maxSeconds and Mod and Mod.timer and type(Mod.timer.after) == "function" then
            local th = Mod.timer.after(cfg.maxSeconds, function()
                if session.playing then finalize(false, "timeout") end
            end)
            if th and type(th.cancel) == "function" then
                session.undo[#session.undo + 1] = function() pcall(th.cancel, th) end
            end
        end

        -- Optional separate audio track
        if cfg.audio and Mod and Mod.audio and type(Mod.audio.playFile) == "function" then
            local okA, snd = pcall(Mod.audio.playFile, cfg.audio, { bus = "voice", volume = cfg.volume })
            if okA and snd then
                session.undo[#session.undo + 1] = function()
                    if valid(snd) and type(snd.Stop) == "function" then pcall(function() snd:Stop() end) end
                end
            end
        end

        -- Dispatch by source kind
        if cfg.kind == "custom" then
            local ctx = {
                finish = function() session.won = true; finalize(true, nil) end,
                isCancelled = function() return not session.playing or not alive() end,
                wait = function(sec, fn)
                    if not session.playing then return end
                    if Mod and Mod.timer and type(Mod.timer.after) == "function" then
                        local th = Mod.timer.after(sec, function()
                            if session.playing and alive() then pcall(fn) end
                        end)
                        if th and type(th.cancel) == "function" then
                            session.undo[#session.undo + 1] = function() pcall(th.cancel, th) end
                        end
                    else
                        pcall(fn)
                    end
                end,
            }
            local okRun, runErr = pcall(cfg.source, ctx)
            if not okRun then
                log.modError(id, "[cutscene] custom runner error: %s", tostring(runErr))
                finalize(false, "error")
            end
        elseif cfg.kind == "steps" then
            local steps = cfg.source
            local idx = 0
            local function nextStep()
                if not session.playing or not alive() then return end
                idx = idx + 1
                local step = steps[idx]
                if not step then
                    session.won = true
                    finalize(true, nil)
                    return
                end
                if type(step) == "function" then
                    local okS, sErr = pcall(step)
                    if not okS then
                        log.modError(id, "[cutscene] step #%d error: %s", idx, tostring(sErr))
                        finalize(false, "error")
                        return
                    end
                    nextStep()
                elseif type(step) == "table" then
                    if type(step.fn) == "function" then
                        local okS, sErr = pcall(step.fn)
                        if not okS then
                            log.modError(id, "[cutscene] step #%d error: %s", idx, tostring(sErr))
                            finalize(false, "error")
                            return
                        end
                    end
                    if type(step.say) == "string" and Mod and Mod.dialogue and type(Mod.dialogue.say) == "function" then
                        pcall(Mod.dialogue.say, step.say, step.opts)
                    elseif type(step.subtitle) == "string" and Mod and Mod.dialogue and type(Mod.dialogue.subtitle) == "function" then
                        pcall(Mod.dialogue.subtitle, step.subtitle, step.wait)
                    end
                    local delay = tonumber(step.wait) or 0
                    if delay > 0 and Mod and Mod.timer and type(Mod.timer.after) == "function" then
                        local th = Mod.timer.after(delay, nextStep)
                        if th and type(th.cancel) == "function" then
                            session.undo[#session.undo + 1] = function() pcall(th.cancel, th) end
                        end
                    else
                        nextStep()
                    end
                else
                    nextStep()
                end
            end
            nextStep()
        elseif cfg.kind == "video" then
            local w = worldContext()
            local newObj = G("NewObject")
            local mpClass = staticFind(PATHS.mediaPlayerClass)
            if not w or type(newObj) ~= "function" or not mpClass then
                log.modWarn(id, "[cutscene] MediaPlayer unavailable; finishing fail-soft")
                finalize(false, "unavailable")
                return handle
            end
            local absPath = m.dir .. cfg.source
            if api and api.fs and type(api.fs.exists) == "function" and not api.fs.exists(absPath) then
                finalize(false, "fileNotFound")
                return handle
            end
            local okMP, mp = pcall(newObj, mpClass, w)
            if not okMP or not valid(mp) then
                finalize(false, "unavailable")
                return handle
            end
            session.undo[#session.undo + 1] = function()
                if valid(mp) then pcall(function() mp:Close() end) end
            end
            pcall(function()
                if mp.OnEndReached and type(mp.OnEndReached.Add) == "function" then
                    mp.OnEndReached:Add(function()
                        if session.playing then session.won = true; finalize(true, nil) end
                    end)
                end
                if mp.OnMediaOpenFailed and type(mp.OnMediaOpenFailed.Add) == "function" then
                    mp.OnMediaOpenFailed:Add(function()
                        if session.playing then finalize(false, "openFailed") end
                    end)
                end
            end)
            local okOpen = pcall(function() return mp:OpenFile(absPath) end)
            if not okOpen then
                finalize(false, "openFailed")
                return handle
            end
            pcall(function() mp:Play() end)
        elseif cfg.kind == "sequence" then
            local seq = type(cfg.source) == "userdata" and cfg.source or staticLoad(cfg.source)
            local lsp = staticFind(PATHS.levelSequencePlayer)
            local w = worldContext()
            if not valid(seq) or not lsp or not w then
                finalize(false, "unavailable")
                return handle
            end
            local okP, player = pcall(function()
                return lsp:CreateLevelSequencePlayer(w, seq, {}, {})
            end)
            if not okP or not valid(player) then
                finalize(false, "unavailable")
                return handle
            end
            session.undo[#session.undo + 1] = function()
                if valid(player) then pcall(function() player:Stop() end) end
            end
            pcall(function()
                if player.OnFinished and type(player.OnFinished.Add) == "function" then
                    player.OnFinished:Add(function()
                        if session.playing then session.won = true; finalize(true, nil) end
                    end)
                end
                if player.OnStop and type(player.OnStop.Add) == "function" then
                    player.OnStop:Add(function()
                        if session.playing then finalize(false, "stopped") end
                    end)
                end
            end)
            pcall(function() player:Play() end)
        elseif cfg.kind == "script" then
            local f = G("FindFirstOf")
            local sub = type(f) == "function" and select(2, pcall(f, PATHS.eventScriptSubsystem)) or nil
            local asset = type(cfg.source) == "userdata" and cfg.source or staticLoad(cfg.source)
            local w = worldContext()
            if not valid(sub) or not valid(asset) or not w then
                finalize(false, "unavailable")
                return handle
            end
            local okE = pcall(function() sub:ExecuteEventScript(w, asset, nil) end)
            if not okE then
                finalize(false, "error")
                return handle
            end
            if Mod and Mod.timer and type(Mod.timer.every) == "function" then
                local poller
                poller = Mod.timer.every(0.1, function()
                    if not session.playing then
                        if poller and poller.cancel then poller:cancel() end
                        return
                    end
                    local okR, running = pcall(function() return sub:IsAnyScriptRunning() end)
                    if okR and running == false then
                        if poller and poller.cancel then poller:cancel() end
                        session.won = true
                        finalize(true, nil)
                    end
                end)
                if poller and poller.cancel then
                    session.undo[#session.undo + 1] = function() pcall(poller.cancel, poller) end
                end
            end
        end

        return handle
    end

    return cutscene
end

function M._reset()
    if S.active and S.active.playing then
        pcall(function() S.active.handle:stop("reset") end)
    end
    S.active = nil
    S.nextId = 0
end

return M
