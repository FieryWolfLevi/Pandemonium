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
        recentEndingIds = {},
        warned = {},
        pendingNewGame = false,
        prevLevel = nil,
        prevRound = nil,
        lastNewGameAt = nil,
        lastGameOverAt = nil,
        lastRunResetAt = nil,
    }

    -- A GameOver ability and the following END_000 ending can fire within a few hundred ms; both
    -- describe the same run boundary, so the second runReset is coalesced (the specific event still
    -- fires for handlers that subscribe to "gameOver"/"ending").
    local RUN_RESET_COALESCE = 0.5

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
        return tonumber(opts.now and opts.now()) or os.clock()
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

    function self:triggerRunReset(reason, info)
        local now = self:now()
        if self.lastRunResetAt and (now - self.lastRunResetAt) < RUN_RESET_COALESCE then
            return nil
        end
        self.lastRunResetAt = now
        local ctx = {
            reason = reason,
            at = now,
            id = type(info) == "table" and info.id or nil,
            info = info,
        }
        self:emit("runReset", ctx)
        return ctx
    end

    function self:triggerNewGame(source)
        local now = self:now()
        if self.lastNewGameAt and (now - self.lastNewGameAt) < 1 then return false end
        self.lastNewGameAt = now
        self.pendingNewGame = false
        local info = { source = source or "state", at = now }
        self:emit("newGame", info)
        self:triggerRunReset("newGame", info)
        return true
    end

    function self:triggerGameOver(info)
        local now = self:now()
        if self.lastGameOverAt and (now - self.lastGameOverAt) < 1 then return false end
        self.lastGameOverAt = now
        info = info or {}
        info.at = now
        self:emit("gameOver", info)
        self:triggerRunReset("gameOver", info)
        return true
    end

    function self:triggerEnding(id, info)
        info = info or {}
        info.id = id or info.id
        info.at = self:now()
        local now = info.at
        if id then
            local seenAt = self.recentEndingIds[id]
            if seenAt and (now - seenAt) < 10 then return false end
            self.recentEndingIds[id] = now
        end
        self:emit("ending", id, info)
        self:triggerRunReset("ending", info)
        return true
    end

    -- Title screen: discover the generated New Game click handler by listing WB_Title_C functions.
    function self:wireTitle(widget)
        if not isValid(widget) then return false end
        local path = classPath(widget) or PATHS.titleClass
        local any = false
        -- Preferred: bind the button's OnClicked delegate directly (native BindDelegate, task 02).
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
        local st = self:readState()
        if not st then return false end
        local level = tonumber(st.level)
        if level == nil then return false end
        local round = tonumber(st.round) or 0
        local isStart = level <= 1 and round <= 0
        if isStart then
            if self.pendingNewGame then
                self.pendingNewGame = false
            elseif self.prevLevel ~= nil and (self.prevLevel ~= 1 or (self.prevRound or 0) ~= 0) then
                self:triggerNewGame("start")
            end
        end
        self.prevLevel, self.prevRound = level, round
        return true
    end

    function self:onGameOver()
        local st = self:readState()
        if not st then return false end
        local lp = tonumber(st.lifePoints)
        if lp == nil then
            warnOnce("gameover-lives", "GameOver fired but the life count could not be read; no reset")
            return false
        end
        if lp > 0 then return false end
        self:triggerGameOver({ lifePoints = lp, level = st.level, round = st.round })
        return true
    end

    function self:onEndingObject(obj)
        if not isValid(obj) then return false end
        local cn = className(obj)
        if not M.matchesEnding(cn) then return false end
        local key = address(obj)
        if key == nil then key = tostring(obj) end
        if self.seenEndings[key] then return false end
        self.seenEndings[key] = true
        -- Ending states are created before their parameters are initialized; read one frame later.
        self:schedule(function()
            local id = M.resolveEndingId(obj)
            self:triggerEnding(id, { id = id, className = cn, object = obj })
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
            self:registerHook("gameover:" .. fnName, path, nil, function() self:onGameOver() end)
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
        self.recentEndingIds = {}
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
