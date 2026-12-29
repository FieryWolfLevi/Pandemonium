-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.lifecycle: one shared run-lifecycle detector for the whole process.
--
-- Run boundaries have several sources: the title screen's New Game button (and the SYS_NEWGAME
-- dialogue flow), the battle start ability at level 1 / round 0, a game over with zero lives and
-- any ending state.  Every module that needs to reset per-run data (Mod.run, Mod.route, Mod.endings)
-- subscribes here, so the engine sees exactly one set of hooks even when twenty mods use the API.
--
-- The pure parts (event names, ending-id resolution, de-duplication) are unit tested. Engine access
-- is lazy: requiring this file in a test without the runtime globals is safe. All engine paths are
-- untested and fail soft (one warning, then the respective detection simply never fires).
local log = require("core.log")

local M = {}

local EVENTS = { newGame = true, gameOver = true, ending = true, runReset = true }
M.EVENTS = { "newGame", "gameOver", "ending", "runReset" }

-- Engine details that still need a live probe. Keep every path here so the integrator can update it
-- in one place.
local PATHS = {
    -- tested: every battle starts through MainGameSubsystem:Start(bool). This is the reliable
    -- fallback for "a run begins at level 1 / round 0" when the title hook cannot be installed.
    start = "/Script/Bacchus.BCS_MainGameSubsystem:Start",
    -- Discover generated click handlers by reflection. Button_NewGame is a widget property.
    titleClass = "/Game/Bacchus/Art/UI/Title/WB_Title.WB_Title_C",
    -- untested: SYS_NEWGAME dialogue line. The line key is read from the request when the struct
    -- exposes a key-ish property; the displayed text is only used as a last resort.
    dialogue = "/Script/Bacchus.BCS_MainGameSubsystem:RelayDialogueRequestChanged",
    newGameKeyPrefix = "SYS_NEWGAME",
    -- untested: the battle state ability class path (same convention as api/game_phases.lua).
    stateClass = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_%s.GA_MainGameState_%s_C",
    activate = { "K2_ActivateAbility", "ActivateAbility" },
    -- tested base classes; the detector filters the class name for the ending prefixes.
    abilityBase = "/Script/GameplayAbilities.GameplayAbility",
    widgetBase = "/Script/UMG.UserWidget",
    -- untested: progress functions/properties. GetLP/GetCurrentGameLevel/GetCurrentRoundIndex are
    -- used by the verified Mod.game.state() code, so they are the first candidates.
    progressClass = "BCS_PlayerProgressSubsystem",
    levelMethods = { "GetCurrentGameLevel" },
    levelProps = { "CurrentGameLevel", "GameLevel" },
    roundMethods = { "GetCurrentRoundIndex" },
    roundProps = { "CurrentRoundIndex", "RoundIndex", "Round" },
    livesMethods = { "GetLP" },
    livesProps = { "LifePoint", "LP", "LifePoints", "Lifepoints" },
}
M.PATHS = PATHS
M.ENDING_PREFIXES = { "GA_MainGameState_Ending", "WB_Ending" }

local function engine(name)
    local v = rawget(_G, name)
    return type(v) == "function" and v or nil
end

local function isValid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    if ok then return v == true end
    -- plain Lua tables are the mocked objects used by the tests
    return type(o) == "table"
end

local function className(obj)
    local ok, name = pcall(function() return obj:GetClass():GetFName():ToString() end)
    if ok and type(name) == "string" then return name end
    ok, name = pcall(function() return obj:GetClass():GetName() end)
    if ok and type(name) == "string" then return name end
    return nil
end

local function classPath(obj)
    local class
    local ok = pcall(function() class = obj:GetClass() end)
    if not ok or class == nil then return nil end
    for _, method in ipairs({ "GetPathName", "GetFullName" }) do
        local okPath, value = pcall(function() return class[method](class) end)
        if okPath and type(value) == "string" and value ~= "" then
            return value:match("^%S+ (/.+)$") or value
        end
    end
    return nil
end

local function address(obj)
    local ok, value = pcall(function() return obj:GetAddress() end)
    if ok then return value end
    return nil
end

local function normalized(s)
    return (tostring(s):lower():gsub("[^%w]", ""))
end

local function idFromValue(v)
    if type(v) == "string" then
        local upper = v:upper()
        local key = upper:match("(END_%d%d%d)")
        if key then return key end
        return nil
    end
    if type(v) == "number" and v == math.floor(v) then
        if v >= 0 and v <= 100 and v % 10 == 0 then return string.format("END_%03d", v) end
        if v >= 0 and v <= 10 then return string.format("END_%03d", v * 10) end
        if v >= 1 and v <= 11 then return string.format("END_%03d", (v - 1) * 10) end
        return nil
    end
    local ok, s = pcall(function() return v:ToString() end)
    if ok and type(s) == "string" then return idFromValue(s) end
    return nil
end

-- Generic ending-id resolver. api/endings.lua applies its title map on top of this; the lifecycle
-- only needs a best-effort id for the event payload and de-duplication.
function M.resolveEndingId(obj)
    if not isValid(obj) then return nil end
    for _, key in ipairs({
        "EndingID", "EndingId", "EndingIndex", "EndingNo", "EndingNumber", "EndingType",
        "Ending", "TextKey", "EndingTextKey", "EndingKey", "EndingName", "Title",
    }) do
        local ok, v = pcall(function() return obj[key] end)
        if ok then
            local id = idFromValue(v)
            if id then return id end
        end
    end
    local cn = className(obj)
    if cn then
        local key = cn:upper():match("(END_%d%d%d)")
        if key then return key end
    end
    return nil
end

function M.matchesEnding(classNameOrObject)
    local cn = type(classNameOrObject) == "string" and classNameOrObject or className(classNameOrObject)
    if not cn then return false end
    for _, prefix in ipairs(M.ENDING_PREFIXES) do
        if cn:sub(1, #prefix) == prefix then return true end
    end
    return false
end

local function readNumber(obj, methods, props)
    for _, name in ipairs(methods or {}) do
        local ok, v = pcall(function() return obj[name](obj) end)
        if ok and tonumber(v) ~= nil then return tonumber(v) end
    end
    for _, name in ipairs(props or {}) do
        local ok, v = pcall(function() return obj[name] end)
        if ok and tonumber(v) ~= nil then return tonumber(v) end
    end
    return nil
end

local function stateKeyOf(st)
    if type(st) ~= "table" then return nil end
    local level = tonumber(st.level)
    local round = tonumber(st.round)
    local lp = tonumber(st.lifePoints)
    -- A partial snapshot (one unreadable field) cannot prove a distinct position: do not
    -- fabricate defaults for missing round/lives, return no key so identity stays unchanged.
    if level == nil or round == nil or lp == nil then return nil end
    return tostring(level) .. ":" .. tostring(round) .. ":" .. tostring(lp)
end

local function objectIdentity(obj)
    if obj == nil then return nil end
    local key = address(obj)
    if key ~= nil then return tostring(key) end
    local ok, value = pcall(tostring, obj)
    if ok and type(value) == "string" then return value end
    return nil
end

-- opts (all optional):
--   registerHook, notifyOnNewObject, find, getObjectFunctions, schedule, warn, now
--   startPath, stateClass, titleClass, abilityBase, widgetBase (overrides for tests/probes)
function M.new(opts)
    opts = opts or {}
    local self = {
        opts = opts,
        handlers = {},
        installed = false,
        installedTitle = false,
        hooked = {},
        hookIds = {},
        notifyIds = {},
        delegateCleanups = {},
        titleHooked = {},
        seenEndings = {},
        endingLast = {},
        warned = {},
        pendingNewGame = false,
        prevLevel = nil,
        prevRound = nil,
        -- Run-boundary identity. This is deliberately independent of elapsed time:
        --   epoch          increments when a new run begins (accepted New Game or GameOver)
        --   runSeq         increments on every emitted runReset (context metadata only)
        --   observedEpoch  increments whenever a readable progress snapshot actually changes
        --   acceptedNewGame / lastGameOver / terminal hold consumed-signal identities
        epoch = 0,
        runSeq = 0,
        observedEpoch = 0,
        observedKey = nil,
        acceptedNewGame = nil,
        lastGameOver = nil,
        terminal = nil,
    }

    local function pathFor(key, fallback)
        return opts[key] or fallback
    end

    local function warnOnce(key, fmt, ...)
        if self.warned[key] then return end
        self.warned[key] = true
        local fn = opts.warn
        if type(fn) == "function" then
            pcall(fn, fmt, ...)
        else
            pcall(log.warn, "[lifecycle] " .. fmt, ...)
        end
    end

    function self:now()
        if opts.now ~= nil then
            local ok, value = pcall(opts.now)
            if ok then
                value = tonumber(value)
                if value ~= nil then return value end
            end
        end
        local ok, value = pcall(os.clock)
        if ok then
            value = tonumber(value)
            if value ~= nil then return value end
        end
        return nil
    end

    function self:find(cls)
        if type(opts.find) == "function" then
            local ok, v = pcall(opts.find, cls)
            return ok and v or nil
        end
        local find = engine("FindFirstOf")
        if not find then return nil end
        local ok, v = pcall(find, cls)
        return ok and v or nil
    end

    function self:schedule(fn)
        if type(opts.schedule) == "function" then
            local ok, err = pcall(opts.schedule, fn)
            if not ok then warnOnce("schedule", "schedule failed: %s", tostring(err)) end
            return
        end
        local delay = engine("ExecuteWithDelay")
        if delay then
            local ok, err = pcall(delay, 0, fn)
            if not ok then warnOnce("schedule", "ExecuteWithDelay failed: %s", tostring(err)) end
        else
            fn()
        end
    end

    function self:registerHook(key, path, pre, post)
        if self.hooked[key] ~= nil then return self.hooked[key] end
        local register = opts.registerHook or engine("RegisterHook")
        if not register then
            self.hooked[key] = false
            return false
        end
        local ok, a, b = pcall(register, path, pre or function() end, post)
        self.hooked[key] = ok and true or false
        if ok then
            if type(a) == "number" and a ~= 0 then self.hookIds[#self.hookIds + 1] = a end
            if type(b) == "number" and b ~= 0 and b ~= a then self.hookIds[#self.hookIds + 1] = b end
        else
            warnOnce("hook:" .. key, "cannot hook %s: %s", path, tostring(a))
        end
        return ok
    end

    function self:notify(path, fn)
        local notify = opts.notifyOnNewObject or engine("NotifyOnNewObject")
        if not notify then return false end
        local ok, id = pcall(notify, path, fn)
        if ok then
            if type(id) == "number" and id ~= 0 then self.notifyIds[#self.notifyIds + 1] = id end
        else
            warnOnce("notify:" .. path, "cannot observe %s: %s", path, tostring(id))
        end
        return ok
    end

    function self:listFunctions(obj)
        local fn = opts.getObjectFunctions or engine("GetObjectFunctions")
        if not fn then return {} end
        local ok, list = pcall(fn, obj)
        if ok and type(list) == "table" then return list end
        return {}
    end

    function self:emit(event, ...)
        local list = self.handlers[event]
        if not list then return 0 end
        local copy = { table.unpack(list) }
        for _, h in ipairs(copy) do
            if h.alive == nil or h.alive() then
                local ok, err = pcall(h.fn, ...)
                if not ok then
                    warnOnce("handler:" .. event, "'%s' handler failed: %s", event, tostring(err))
                end
            end
        end
        return #copy
    end

    function self:on(event, fn)
        if not EVENTS[event] then
            error("api.lifecycle.on: unknown event '" .. tostring(event) ..
                "' (known: " .. table.concat(M.EVENTS, ", ") .. ")", 2)
        end
        if type(fn) ~= "function" then error("api.lifecycle.on: handler must be a function", 2) end
        local list = self.handlers[event]
        if not list then list = {}; self.handlers[event] = list end
        local h = { fn = fn, alive = opts.alive }
        list[#list + 1] = h
        self:install()
        return function()
            for i, e in ipairs(list) do
                if e == h then table.remove(list, i) return true end
            end
            return false
        end
    end

    function self:readState()
        local pp = self:find(pathFor("progressClass", PATHS.progressClass))
        if not isValid(pp) then return nil end
        return {
            level = readNumber(pp, pathFor("levelMethods", PATHS.levelMethods), pathFor("levelProps", PATHS.levelProps)),
            round = readNumber(pp, pathFor("roundMethods", PATHS.roundMethods), pathFor("roundProps", PATHS.roundProps)),
            lifePoints = readNumber(pp, pathFor("livesMethods", PATHS.livesMethods), pathFor("livesProps", PATHS.livesProps)),
        }
    end

    -- Reads the current position and records real state transitions. A missing subsystem or any
    -- unreadable field yields no key and leaves the last observed identity alone; it never invents
    -- a transition, so a partial snapshot cannot poison consumed-boundary dedup.
    function self:readStateTracked()
        local st = self:readState()
        local key = stateKeyOf(st)
        if key ~= nil then
            if self.observedKey ~= nil and key ~= self.observedKey then
                self.observedEpoch = self.observedEpoch + 1
            end
            self.observedKey = key
        end
        return st, key
    end

    -- Emits one runReset. Duplicate suppression happens before this call using the consumed
    -- signal/state identity; no elapsed-time comparison is involved.
    function self:triggerRunReset(reason, info)
        self.runSeq = self.runSeq + 1
        local ctx = {
            reason = reason,
            at = self:now(),
            id = type(info) == "table" and info.id or nil,
            info = info,
            seq = self.runSeq,
        }
        self:emit("runReset", ctx)
        return ctx
    end

    -- New Game identity is the accepted signal plus the position it was accepted at. Repeated
    -- delivery for the same unconsumed acceptance (same epoch and same readable state) is a
    -- duplicate; a changed state or an acceptance already consumed by an actual start is a new
    -- boundary even at the same clock. Missing state cannot prove a change, so it stays pending
    -- until an accepted start consumes it.
    function self:triggerNewGame(source)
        local _, key = self:readStateTracked()
        local accepted = self.acceptedNewGame
        if accepted and not accepted.consumed and accepted.epoch == self.epoch then
            -- Only two readable, different positions prove a distinct transition. A missing
            -- side stays on the consumed signal so it cannot cause a duplicate reset.
            local changed = key ~= nil and accepted.stateKey ~= nil and key ~= accepted.stateKey
            if not changed then return false end
        end
        self.epoch = self.epoch + 1
        local info = { source = source or "state", at = self:now() }
        self.acceptedNewGame = { epoch = self.epoch, stateKey = key, source = source, consumed = false }
        self.pendingNewGame = false
        self.terminal = nil
        self:emit("newGame", info)
        self:triggerRunReset("newGame", info)
        return true
    end

    -- GameOver identity is the run epoch plus the readable position and the activation source.
    -- A duplicate activation for that same boundary is rejected even much later; a changed
    -- level/round/lives snapshot, a new run epoch or a different activation object is distinct
    -- even at the same clock. Once a readable boundary is consumed, later missing or unreadable
    -- state (one side nil) cannot prove a distinct transition, so it keeps the consumed-signal
    -- dedup instead of inventing an extra reset; missing state from the start keeps the same
    -- consumed-signal dedup.
    function self:triggerGameOver(info, activationKey)
        info = info or {}
        local _, key = self:readStateTracked()
        local last = self.lastGameOver
        local sameState = last ~= nil and (key == nil or last.stateKey == nil or key == last.stateKey)
        if last and last.epoch == self.epoch and sameState
           and last.observedEpoch == self.observedEpoch then
            local sameActivation = activationKey == nil or last.activationKey == nil
                or activationKey == last.activationKey
            if sameActivation then return false end
        end
        self.epoch = self.epoch + 1
        self.pendingNewGame = false
        self.acceptedNewGame = nil
        info.at = self:now()
        self.lastGameOver = {
            epoch = self.epoch, stateKey = key, activationKey = activationKey,
            observedEpoch = self.observedEpoch,
        }
        -- The terminal boundary may be completed by END_000 for this same run epoch. Keep it
        -- pending until that ending (or a newer run) consumes it, regardless of elapsed time.
        self.terminal = { epoch = self.epoch, stateKey = key, pendingEnding = true }
        self:emit("gameOver", info)
        self:triggerRunReset("gameOver", info)
        return true
    end

    -- Ending identity is the resolved id, the run epoch it was observed in and the readable
    -- position. Same id/epoch/state is a duplicate (even across distinct ending objects);
    -- changed level/round, a new run epoch or an accepted New Game is a distinct boundary.
    -- For one id/epoch, once a position is consumed, later missing/unreadable state (one side
    -- nil) cannot prove a distinct transition, so it dedups instead of inventing an extra reset;
    -- missing state from the start also keeps consumed-signal dedup. An ending observed before
    -- a newer run epoch is stale: its specific event is still delivered, but it cannot reset
    -- the newer run.
    function self:triggerEnding(id, info, origin)
        info = info or {}
        info.id = id or info.id
        id = info.id
        local _, key = self:readStateTracked()
        if type(origin) ~= "table" then
            origin = { epoch = self.epoch, stateKey = key }
        end
        if origin.epoch == nil then origin.epoch = self.epoch end
        local endingBase = tostring(id or "") .. "|" .. tostring(origin.epoch)
        local endingState = origin.stateKey or "?"
        local lastState = self.endingLast[endingBase]
        if lastState ~= nil and (lastState == "?" or endingState == "?" or lastState == endingState) then
            return false
        end
        self.endingLast[endingBase] = endingState
        info.at = self:now()
        local stale = origin.epoch ~= self.epoch
        if stale then info.stale = true end
        self:emit("ending", id, info)
        if stale then return true end
        -- An accepted ending is an actual run boundary; it supersedes an earlier
        -- unconsumed title acceptance even when that start never happened.
        self.pendingNewGame = false
        self.acceptedNewGame = nil
        local term = self.terminal
        if id == "END_000" and term and term.pendingEnding and term.epoch == origin.epoch then
            local sameState = term.stateKey == nil or origin.stateKey == nil
                or term.stateKey == origin.stateKey
            if sameState then
                -- END_000 completed the pending GameOver boundary; consume the terminal so a
                -- later accepted ending can still be its own boundary.
                self.terminal = nil
                return true
            end
        end
        -- Any other accepted ending (different id, or END_000 at a changed position) supersedes
        -- the pending GameOver terminal, so a later END_000 cannot coalesce with the old GameOver.
        self.terminal = nil
        self:triggerRunReset("ending", info)
        return true
    end

    -- Title screen: discover the generated New Game click handler by listing WB_Title_C functions.
    function self:wireTitle(widget)
        if not isValid(widget) then return false end
        local path = classPath(widget) or PATHS.titleClass
        local any = false
        -- Preferred: bind the button's OnClicked delegate directly (native BindDelegate).
        local bind = engine("BindDelegate")
        if bind and not self.titleDelegateBound then
            local okBtn, button = pcall(function() return widget.Button_NewGame end)
            if okBtn and button ~= nil then
                local okBind, handle = pcall(bind, button, "OnClicked", function() self:titleNewGame("title") end)
                if okBind then
                    self.titleDelegateBound = true
                    if type(handle) == "number" and handle ~= 0 then
                        self.delegateCleanups[#self.delegateCleanups + 1] = function()
                            if isValid(button) then
                                pcall(function() button.OnClicked:Remove(handle) end)
                            end
                        end
                    end
                    any = true
                end
            end
        end
        for _, name in ipairs(self:listFunctions(widget)) do
            local lower = tostring(name):lower()
            if lower:find("newgame", 1, true) or lower:find("new_game", 1, true) then
                local key = path .. ":" .. name
                if not self.titleHooked[key] then
                    self.titleHooked[key] = true
                    if self:registerHook(key, key, nil, function()
                        self:titleNewGame("title")
                    end) then any = true end
                end
            end
        end
        if not any then warnOnce("title-functions", "no New Game handler found on %s; probing with reflection", tostring(path)) end
        return any
    end

    function self:installTitle()
        if self.installedTitle then return end
        self.installedTitle = true
        local titleClass = opts.titleClass or PATHS.titleClass
        self:notify(titleClass, function(widget) self:wireTitle(widget) end)
        local existing = self:find(titleClass)
        if existing ~= nil then self:wireTitle(existing) end
    end

    -- The SYS_NEWGAME dialogue line is spoken when the title chooses New Game. The key is normally
    -- on the request struct; reading the displayed text is only a fallback.
    function self:inspectDialogue(request)
        local param = request
        if param ~= nil and type(param) ~= "string" and type(param) ~= "number" then
            local ok, inner = pcall(function() return param:get() end)
            if ok and inner ~= nil then param = inner end
        end
        if param == nil then return false end
        local function matches(v)
            if type(v) ~= "string" then
                local ok, s = pcall(function() return v:ToString() end)
                if ok then v = s end
            end
            return type(v) == "string" and v:upper():find(PATHS.newGameKeyPrefix, 1, true) ~= nil
        end
        for _, prop in ipairs({ "TextKey", "Key", "DialogueKey", "DialogueTextKey", "Id", "ID", "Text" }) do
            local ok, value = pcall(function() return param[prop] end)
            if ok and matches(value) then return true end
        end
        local ok, s = pcall(function() return tostring(param) end)
        if ok and matches(s) then return true end
        return false
    end

    function self:titleNewGame(source)
        if self:triggerNewGame(source or "title") then
            self.pendingNewGame = true
            return true
        end
        return false
    end

    function self:onStart()
        local st = self:readStateTracked()
        if not st then return false end
        local level = tonumber(st.level)
        if level == nil then return false end
        local round = tonumber(st.round) or 0
        local isStart = level <= 1 and round <= 0
        local accepted = self.acceptedNewGame
        if isStart then
            if self.pendingNewGame
               or (accepted and not accepted.consumed and accepted.epoch == self.epoch) then
                -- The accepted New Game signal is consumed by this actual start; its reset
                -- already happened and must not be emitted twice.
                self.pendingNewGame = false
                if accepted then accepted.consumed = true end
            elseif self.prevLevel ~= nil and (self.prevLevel ~= 1 or (self.prevRound or 0) ~= 0) then
                -- Fallback new-game detection through an actual level 1 / round 0 transition.
                if self:triggerNewGame("start") and self.acceptedNewGame then
                    self.acceptedNewGame.consumed = true
                    self.pendingNewGame = false
                end
            end
        elseif self.pendingNewGame or (accepted and not accepted.consumed) then
            -- A different real start (for example Continue at a later position) means a pending
            -- title click was canceled; clear it so a later fallback start is not swallowed.
            self.pendingNewGame = false
            if accepted then accepted.consumed = true end
        end
        self.prevLevel, self.prevRound = level, round
        return true
    end

    function self:onGameOver(obj)
        local st = self:readStateTracked()
        if not st then return false end
        local lp = tonumber(st.lifePoints)
        if lp == nil then
            warnOnce("gameover-lives", "GameOver fired but the life count could not be read; no reset")
            return false
        end
        if lp > 0 then return false end
        return self:triggerGameOver({ lifePoints = lp, level = st.level, round = st.round }, objectIdentity(obj))
    end

    function self:onEndingObject(obj)
        if not isValid(obj) then return false end
        local cn = className(obj)
        if not M.matchesEnding(cn) then return false end
        local key = address(obj)
        if key == nil then key = tostring(obj) end
        if self.seenEndings[key] then return false end
        self.seenEndings[key] = true
        local _, observedKey = self:readStateTracked()
        local origin = { epoch = self.epoch, stateKey = observedKey }
        -- Ending states are created before their parameters are initialized; read one frame later.
        self:schedule(function()
            local id = M.resolveEndingId(obj)
            self:triggerEnding(id, { id = id, className = cn, object = obj }, origin)
        end)
        return true
    end

    function self:install()
        if self.installed then return self end
        self.installed = true

        -- New game fallback: every battle start at level 1 / round 0.
        self:registerHook("start", pathFor("startPath", PATHS.start), nil, function()
            self:onStart()
        end)

        -- SYS_NEWGAME dialogue flow (untested key location).
        self:registerHook("dialogue", pathFor("dialoguePath", PATHS.dialogue), function(_, request)
            if self:inspectDialogue(request) then self:titleNewGame("dialogue") end
        end, nil)

        -- Game over with zero lives.
        local stateClass = pathFor("stateClass", PATHS.stateClass)
        for _, fnName in ipairs(pathFor("activate", PATHS.activate)) do
            local path = string.format(stateClass, "GameOver", "GameOver") .. ":" .. fnName
            self:registerHook("gameover:" .. fnName, path, nil, function(obj) self:onGameOver(obj) end)
        end

        -- Ending states: one observer per base class for the whole process.
        local abilityBase = pathFor("abilityBase", PATHS.abilityBase)
        local widgetBase = pathFor("widgetBase", PATHS.widgetBase)
        if not self:notify(abilityBase, function(obj) self:onEndingObject(obj) end) then
            warnOnce("ending-ability", "ending ability observer unavailable (%s)", abilityBase)
        end
        if not self:notify(widgetBase, function(obj) self:onEndingObject(obj) end) then
            warnOnce("ending-widget", "ending widget observer unavailable (%s)", widgetBase)
        end

        self:installTitle()
        return self
    end

    function self:stop()
        local unhook = opts.unregisterHook or engine("UnregisterHook")
        if type(unhook) == "function" then
            for i = #self.hookIds, 1, -1 do
                pcall(unhook, self.hookIds[i])
            end
        end
        local unnotify = opts.unregisterNotify or engine("UnregisterNotify")
        if type(unnotify) == "function" then
            for i = #self.notifyIds, 1, -1 do
                pcall(unnotify, self.notifyIds[i])
            end
        end
        for i = #self.delegateCleanups, 1, -1 do
            pcall(self.delegateCleanups[i])
        end
        self.hookIds = {}
        self.notifyIds = {}
        self.delegateCleanups = {}
        self.titleDelegateBound = false
        self.handlers = {}
        self.installed = false
        self.installedTitle = false
        self.hooked = {}
        self.titleHooked = {}
        self.seenEndings = {}
        -- A stopped/reloaded detector starts with fresh consumed-signal identity. Stale
        -- pending/terminal state must not suppress the first boundary after reload.
        self.endingLast = {}
        self.pendingNewGame = false
        self.prevLevel = nil
        self.prevRound = nil
        self.epoch = 0
        self.runSeq = 0
        self.observedEpoch = 0
        self.observedKey = nil
        self.acceptedNewGame = nil
        self.lastGameOver = nil
        self.terminal = nil
    end

    return self
end

---------------------------------------------------------------------------------------------------
-- module-level shared registry: one detector / one set of hooks per process
---------------------------------------------------------------------------------------------------
local shared = nil

function M.configure(opts)
    shared = M.new(opts)
    shared:install()
    return shared
end

function M.shared(opts)
    if shared then return shared end
    return M.configure(opts)
end

-- Subscribe to the process-wide detector. Returns an unsubscribe function.
function M.on(event, fn)
    return M.shared():on(event, fn)
end

function M.setShared(detector)
    shared = detector
    return shared
end

function M.getShared()
    return shared
end

-- Probe/test helper: drive the shared detector as if the engine hook had fired.
--   M.trigger("newGame"|"gameOver"|"ending"|"runReset", arg)
-- "ending" accepts an id and an optional info table; "runReset" accepts a reason.
function M.trigger(event, arg, info)
    local d = M.shared()
    if event == "newGame" then return d:triggerNewGame(arg or "manual") end
    if event == "gameOver" then return d:triggerGameOver(info or { source = arg or "manual" }) end
    if event == "ending" then return d:triggerEnding(arg, info) end
    if event == "runReset" then return d:triggerRunReset(arg or "manual", info) end
    error("api.lifecycle.trigger: unknown event '" .. tostring(event) .. "'", 2)
end

-- Tests / scenario reset: tear down and forget the shared detector, unregistering its hooks/notifiers.
function M.reset()
    if shared ~= nil and type(shared.stop) == "function" then
        pcall(shared.stop, shared)
    end
    shared = nil
end

-- True when the runtime can install observers/hooks. FindFirstOf alone cannot detect boundaries.
function M.available()
    return engine("RegisterHook") ~= nil or engine("NotifyOnNewObject") ~= nil
end

return M
