-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.coin_sources: real attribution for the "bunny" and "soul purchase" coin sources.
--
-- The game has no verified "coins from X" field, so this module hooks the interaction that causes
-- the coins (the rabbit search object, soul acquisition) and tags the next AddCoin through
-- api.game_phases.tagNextCoinSource. It also emits Mod.game.on("bunny") and
-- Mod.game.on("soulAcquired", soulName).
--
-- Every engine path below is untested. Hooks are registered under pcall, failures are collected
-- and reported once, and the module never throws into the game. Requiring it in tests is safe.
local log = require("core.log")

local M = {}

M.EVENTS = { "bunny", "soulAcquired" }

local PATHS = {
    -- untested: the rabbit interaction actor. Full Blueprint path, short class name and the
    -- generated class name are all tried; the live class is also discovered through notification.
    rabbitClass = "/Game/Bacchus/Gameplay/Search/Rabbit/BP_InteractObject_Rabbit.BP_InteractObject_Rabbit_C",
    rabbitClasses = {
        "/Game/Bacchus/Gameplay/Search/Rabbit/BP_InteractObject_Rabbit.BP_InteractObject_Rabbit_C",
        "BP_InteractObject_Rabbit_C",
        "BP_InteractObject_Rabbit",
    },
    rabbitScript = "CS_Search_Rabbit",
    -- untested: reward actor that grants the bunny coins (probe only; not hooked broadly).
    rewardClass = "/Game/Bacchus/Gameplay/Search/BP_InteractObjectReward.BP_InteractObjectReward_C",
    rewardShort = "BP_InteractObjectReward_C",
    -- untested: actor interaction functions. ReceiveActorOnClicked is the UE Blueprint entry point;
    -- the others are found by name on the live class through GetObjectFunctions.
    rabbitFunctions = { "ReceiveActorOnClicked", "K2_OnClicked", "OnClicked", "Interact", "InteractRabbit" },
    rabbitPatterns = { "rabbit", "interact", "click" },
    -- untested: soul acquisition. The ChobiScripts are assets; the entry point on the system that
    -- starts them is not known yet, so the generic script hooks below inspect their parameters.
    soulScripts = { "CS_Search_AcquireSoul", "CS_Search_InteractSoul" },
    scriptHooks = {
        "/Script/ChobiScript.CBS_Subsystem:StartScript",
        "/Script/ChobiScript.CBS_Subsystem:PlayScript",
        "/Script/ChobiScript.CBS_Subsystem:StartSubsystemInstance",
        "/Script/ChobiScript.CBS_Subsystem:OnSubsystemInstanceStarted",
        "/Script/Bacchus.BCS_SearchSubsystem:PlayInteractPoint",
        "/Script/Bacchus.BCS_MainGameSubsystem:PlayInteractPoint",
    },
    scriptNameProps = {
        "ScriptName", "Script", "ScriptAsset", "ChobiScript", "SubsystemInstance", "AssetName",
        "Name", "PathName", "InteractPoint", "DataAsset",
    },
    soulClass = "BCS_PlayerProgressSubsystem",
    soulClassPaths = { "/Script/Bacchus.BCS_PlayerProgressSubsystem" },
    mainGameClass = "BCS_MainGameSubsystem",
    mainGameClassPaths = { "/Script/Bacchus.BCS_MainGameSubsystem" },
    soulFunctions = {
        "AcquireSoul", "AddSoul", "UnlockSoul", "BuySoul", "PurchaseSoul", "InteractSoul", "GetSoul",
    },
    soulPatterns = { "acquire", "soul", "purchase" },
    soulNameProps = { "SoulName", "Name", "DisplayName", "SoulID", "SoulId", "ID" },
}
M.PATHS = PATHS

M.COIN_HINT_WINDOW = 3 -- seconds; the reward AddCoin normally follows within the same interaction
M.MAX_TEXT_STRINGS = 64

local S = {
    installed = false,
    hooked = {},        -- key -> true|false
    discovered = {},    -- class path .. kind -> true
    failures = {},      -- path -> err
    warned = {},
    lastBunnyAt = nil,
    lastSoulAt = nil,
    lastSoulName = nil,
    bus = nil,
    warn = nil,
    now = nil,
    window = nil,
    registerHook = nil,
    notify = nil,
    find = nil,
    getObjectFunctions = nil,
    tagCoinSource = nil,
}

local function engine(name)
    local v = rawget(_G, name)
    return type(v) == "function" and v or nil
end

local function warnOnce(key, fmt, ...)
    if S.warned[key] then return end
    S.warned[key] = true
    local fn = S.warn
    if type(fn) == "function" then pcall(fn, fmt, ...) else pcall(log.warn, "[coin_sources] " .. fmt, ...) end
end

local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    if ok then return v == true end
    return t == "table" -- plain tables are the mocks used by tests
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
        if okPath and type(value) == "string" and value ~= "" then return value end
    end
    return nil
end

local function unwrap(v)
    if v ~= nil and type(v) ~= "number" and type(v) ~= "string" and type(v) ~= "boolean" then
        local ok, inner = pcall(function() return v:get() end)
        if ok and inner ~= nil then return inner end
    end
    return v
end

local function textOf(v)
    if v == nil then return nil end
    if type(v) == "string" or type(v) == "number" then return tostring(v) end
    for _, method in ipairs({ "ToString", "GetFullName", "GetName", "GetPathName" }) do
        local ok, s = pcall(function() return v[method](v) end)
        if ok and type(s) == "string" and s ~= "" then return s end
    end
    local ok, s = pcall(function() return tostring(v) end)
    return ok and s or nil
end

-- Collects a bounded set of strings from a hook argument (plain value, struct, or UObject).
-- depth is capped so a deeply nested object graph cannot make this expensive.
local function collectText(v, out, depth, seen, maxDepth)
    if #out >= M.MAX_TEXT_STRINGS then return end
    v = unwrap(v)
    if v == nil then return end
    local t = type(v)
    if t == "string" or t == "number" then
        out[#out + 1] = tostring(v)
        return
    end
    if t ~= "table" and t ~= "userdata" then return end
    if seen[v] then return end
    seen[v] = true
    local s = textOf(v)
    if s then out[#out + 1] = s end
    if depth >= maxDepth then return end
    for _, prop in ipairs(PATHS.scriptNameProps) do
        local ok, value = pcall(function() return v[prop] end)
        if ok and value ~= nil and value ~= v then
            collectText(value, out, depth + 1, seen, maxDepth)
        end
    end
end

-- Pure: "bunny" / "soul" / nil from a class, script or object name.
function M.scriptKind(text)
    if type(text) ~= "string" or text == "" then return nil end
    local s = text:lower()
    if s:find("cs_search_rabbit", 1, true) or s:find("interactobject_rabbit", 1, true)
        or s:find("search/rabbit", 1, true) then
        return "bunny"
    end
    if s:find("cs_search_acquiresoul", 1, true) or s:find("cs_search_interactsoul", 1, true) then
        return "soul"
    end
    return nil
end

-- Pure: first known kind among all hook arguments, plus the matching text.
function M.kindFromArgs(...)
    local n = select("#", ...)
    for i = 1, n do
        local strings, seen = {}, {}
        collectText(select(i, ...), strings, 0, seen, 2)
        for _, text in ipairs(strings) do
            local kind = M.scriptKind(text)
            if kind then return kind, text end
        end
    end
    return nil
end

local function now()
    return S.now and S.now() or os.clock()
end

local function emit(name, ...)
    local bus = S.bus
    if bus and type(bus.emit) == "function" then pcall(bus.emit, name, ...) end
end

local function tag(label)
    local tagFn = S.tagCoinSource
    if type(tagFn) ~= "function" then
        local ok, phases = pcall(require, "api.game_phases")
        if ok and type(phases.tagNextCoinSource) == "function" then tagFn = phases.tagNextCoinSource end
    end
    if type(tagFn) == "function" then pcall(tagFn, label, S.window or M.COIN_HINT_WINDOW) end
end

local function tryHook(key, path, pre, post)
    if S.hooked[key] ~= nil then return S.hooked[key] end
    local register = S.registerHook or engine("RegisterHook")
    if not register then S.hooked[key] = false return false end
    local ok, err = pcall(register, path, pre or function() end, post)
    S.hooked[key] = ok and true or false
    if not ok then S.failures[path] = tostring(err) end
    return ok
end

local function fireBunny(info)
    local t = now()
    if S.lastBunnyAt and (t - S.lastBunnyAt) < 0.25 then return false end
    S.lastBunnyAt = t
    tag("bunny")
    emit("bunny", info or { source = "bunny" })
    return true
end

-- Best-effort soul name from the parameter object/struct.
function M.soulNameFrom(v)
    v = unwrap(v)
    if v == nil then return nil end
    if type(v) == "string" then return v end
    if type(v) == "number" then return tostring(v) end
    local cn = className(v)
    if cn and not cn:lower():find("soul", 1, true) then
        -- Not a soul object (maybe the function received a player/controller); do not invent a name.
        return nil
    end
    for _, prop in ipairs(PATHS.soulNameProps) do
        local ok, value = pcall(function() return v[prop] end)
        if ok then
            local s = textOf(value)
            if s and s ~= "" and s ~= "None" then return s end
        end
    end
    local ok, full = pcall(function() return v:GetFullName() end)
    if ok and type(full) == "string" then
        local short = full:match("([^%.]+)$") or full
        return short
    end
    return nil
end

local function fireSoul(name, info)
    local t = now()
    if S.lastSoulAt and (t - S.lastSoulAt) < 0.25 and S.lastSoulName == name then return false end
    S.lastSoulAt, S.lastSoulName = t, name
    tag("soul purchase")
    emit("soulAcquired", name, info or { name = name, source = "soul purchase" })
    return true
end

local function onScript(...)
    local kind, text = M.kindFromArgs(...)
    if kind == "bunny" then
        fireBunny({ source = "bunny", script = text })
        return
    end
    if kind == "soul" then
        local n = select("#", ...)
        local name
        for i = 1, n do
            local v = unwrap(select(i, ...))
            -- A script name is not a soul name; only take names from actual soul objects/structs.
            if not (type(v) == "string" and M.scriptKind(v)) then
                name = M.soulNameFrom(v) or name
            end
        end
        fireSoul(name, { source = "soul purchase", script = text })
    end
end

local function discoverClass(obj, kind)
    if not valid(obj) then return false end
    local path = classPath(obj)
    if not path or S.discovered[path .. "|" .. kind] then return false end
    S.discovered[path .. "|" .. kind] = true
    local listFn = S.getObjectFunctions or engine("GetObjectFunctions")
    local names = {}
    if listFn then
        local ok, list = pcall(listFn, obj)
        if ok and type(list) == "table" then names = list end
    end
    local any = false
    local patterns = kind == "rabbit" and PATHS.rabbitPatterns or PATHS.soulPatterns
    for _, name in ipairs(names) do
        local lower = tostring(name):lower()
        for _, pattern in ipairs(patterns) do
            if lower:find(pattern, 1, true) then
                local hookPath = path .. ":" .. name
                local key = kind .. "|" .. hookPath
                if tryHook(key, hookPath, function(...)
                    if kind == "rabbit" then
                        fireBunny({ source = "bunny", functionName = name, object = obj })
                    else
                        local _, param = ...
                        fireSoul(M.soulNameFrom(param), { source = "soul purchase", functionName = name, object = obj })
                    end
                end) then any = true end
                break
            end
        end
    end
    return any
end

-- Probe helper for a live session. Returns the candidate objects and their function names.
function M.probe()
    local out = { rabbit = {}, rabbitFunctions = {}, rabbitClasses = {}, reward = {},
        soulProgress = {}, soulProgressFunctions = {}, mainGame = {}, mainGameFunctions = {},
        scripts = {}, hooks = {} }
    local find = S.find or engine("FindFirstOf")
    if find then
        for _, cls in ipairs(PATHS.rabbitClasses) do
            local ok, obj = pcall(find, cls)
            if ok and valid(obj) then
                out.rabbit[#out.rabbit + 1] = obj
                out.rabbitClasses[#out.rabbitClasses + 1] = classPath(obj) or cls
            end
        end
        for _, cls in ipairs({ PATHS.rewardClass, PATHS.rewardShort }) do
            local ok, obj = pcall(find, cls)
            if ok and valid(obj) then out.reward[#out.reward + 1] = obj end
        end
        for _, cls in ipairs({ PATHS.soulClass, PATHS.mainGameClass }) do
            local ok, obj = pcall(find, cls)
            if ok and valid(obj) then
                local bucket = cls == PATHS.soulClass and "soulProgress" or "mainGame"
                out[bucket][#out[bucket] + 1] = obj
            end
        end
    end
    local listFn = S.getObjectFunctions or engine("GetObjectFunctions")
    if listFn then
        local function functionsOf(list, into)
            for _, obj in ipairs(list) do
                local ok, names = pcall(listFn, obj)
                if ok and type(names) == "table" then
                    for _, n in ipairs(names) do into[#into + 1] = n end
                end
            end
        end
        functionsOf(out.rabbit, out.rabbitFunctions)
        functionsOf(out.soulProgress, out.soulProgressFunctions)
        functionsOf(out.mainGame, out.mainGameFunctions)
    end
    for _, name in ipairs(PATHS.soulScripts) do out.scripts[#out.scripts + 1] = name end
    for key, ok in pairs(S.hooked) do out.hooks[#out.hooks + 1] = key .. "=" .. tostring(ok) end
    table.sort(out.hooks)
    return out
end

-- opts:
--   registerHook, notifyOnNewObject, find, getObjectFunctions, bus, tagCoinSource, warn, now,
--   window (seconds)
-- Installs one set of hooks for the process. Safe to call many times.
function M.install(opts)
    opts = opts or {}
    if S.installed then return S end
    S.installed = true
    S.registerHook = opts.registerHook
    S.notify = opts.notifyOnNewObject
    S.find = opts.find
    S.getObjectFunctions = opts.getObjectFunctions
    S.bus = opts.bus
    S.tagCoinSource = opts.tagCoinSource
    S.warn = opts.warn
    S.now = opts.now
    S.window = tonumber(opts.window) or M.COIN_HINT_WINDOW
    S.warned = {}

    -- Rabbit actor: fixed UE entry points plus every matching function on the live class.
    for _, cls in ipairs(PATHS.rabbitClasses) do
        for _, fnName in ipairs(PATHS.rabbitFunctions) do
            local path = cls .. ":" .. fnName
            tryHook("rabbit|" .. path, path, function(...)
                fireBunny({ source = "bunny", functionName = fnName })
            end)
        end
    end
    local notify = S.notify or engine("NotifyOnNewObject")
    if type(notify) == "function" then
        for _, cls in ipairs(PATHS.rabbitClasses) do
            pcall(notify, cls, function(obj) discoverClass(obj, "rabbit") end)
        end
    end
    local find = S.find or engine("FindFirstOf")
    if type(find) == "function" then
        for _, cls in ipairs(PATHS.rabbitClasses) do
            local ok, obj = pcall(find, cls)
            if ok and valid(obj) then discoverClass(obj, "rabbit") end
        end
    end

    -- ChobiScript / search entry points: classify the script/asset named in the parameters.
    for _, path in ipairs(PATHS.scriptHooks) do
        tryHook("script|" .. path, path, function(...) onScript(...) end)
    end

    -- Soul acquisition: fixed candidates on both subsystems plus discovered *Soul* functions.
    local classes = {
        { name = PATHS.soulClass, paths = PATHS.soulClassPaths },
        { name = PATHS.mainGameClass, paths = PATHS.mainGameClassPaths },
    }
    for _, c in ipairs(classes) do
        local paths = { "/Script/Bacchus." .. c.name }
        for _, p in ipairs(c.paths) do paths[#paths + 1] = p end
        for _, classPathName in ipairs(paths) do
            for _, fnName in ipairs(PATHS.soulFunctions) do
                local path = classPathName .. ":" .. fnName
                tryHook("soul|" .. path, path, function(_, param)
                    fireSoul(M.soulNameFrom(param), { source = "soul purchase", functionName = fnName })
                end)
            end
        end
        if type(find) == "function" then
            local ok, obj = pcall(find, c.name)
            if ok and valid(obj) then discoverClass(obj, "soul") end
        end
    end

    local rabbitOk, soulOk = false, false
    for key, ok in pairs(S.hooked) do
        if ok and key:sub(1, 6) == "rabbit" then rabbitOk = true end
        if ok and key:sub(1, 4) == "soul" then soulOk = true end
    end
    if not rabbitOk then
        warnOnce("rabbit-hooks", "no rabbit interaction hook could be registered; bunny coins stay unknown")
    end
    if not soulOk then
        warnOnce("soul-hooks", "no soul acquisition hook could be registered; soul-purchase coins stay unknown")
    end
    return S
end

function M.reset()
    S = {
        installed = false, hooked = {}, discovered = {}, failures = {}, warned = {},
        lastBunnyAt = nil, lastSoulAt = nil, lastSoulName = nil, bus = nil, warn = nil,
        now = nil, window = nil, registerHook = nil, notify = nil, find = nil,
        getObjectFunctions = nil, tagCoinSource = nil,
    }
end

-- Called by api/game.lua's AddCoin hook path when a hint is needed without a phase tracker. Returns
-- the pending label (also available as api.game_phases.takeCoinSourceHint()).
function M.hint()
    local ok, phases = pcall(require, "api.game_phases")
    if ok and type(phases.takeCoinSourceHint) == "function" then return phases.takeCoinSourceHint() end
    return nil
end

-- Adds the two public event names to a Mod.game facade (idempotent). The base Mod.game.on validates
-- against this same list, so appending to game.EVENTS is enough.
function M.registerEvents(Mod)
    if type(Mod) ~= "table" or type(Mod.game) ~= "table" then return false end
    local events = Mod.game.events
    if type(events) ~= "table" then return false end
    for _, name in ipairs(M.EVENTS) do
        local found = false
        for _, existing in ipairs(events) do if existing == name then found = true break end end
        if not found then events[#events + 1] = name end
    end
    return true
end

function M.forMod(m, api, Mod)
    if type(Mod) == "table" and type(Mod.game) == "table" then
        local ok, game = pcall(require, "api.game")
        if ok and type(game) == "table" and type(game.EVENTS) == "table" then
            for _, name in ipairs(M.EVENTS) do
                local found = false
                for _, existing in ipairs(game.EVENTS) do if existing == name then found = true break end end
                if not found then game.EVENTS[#game.EVENTS + 1] = name end
            end
        end
        M.registerEvents(Mod)
    end
    M.install({
        bus = (function()
            local ok, game = pcall(require, "api.game")
            return ok and type(game) == "table" and game.bus or nil
        end)(),
        warn = function(fmt, ...)
            if Mod and Mod.log and type(Mod.log.warn) == "function" then
                pcall(Mod.log.warn, "[coin_sources] " .. fmt, ...)
            end
        end,
    })
    return { events = M.EVENTS, probe = M.probe }
end

return M
