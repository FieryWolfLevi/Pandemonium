-- core.modenv: builds the per-mod environment and the `Mod` API table for one mod.
-- The environment only namespaces a mod's globals. It is NOT a security boundary: mods are
-- trusted code and run with the full Lua standard library (io, os, ...) and the user's rights.
local log = require("core.log")
local ownership = require("core.ownership")
local version = require("core.version")
local deprecate = require("api.deprecate")
local util = require("api.util")
local timerMod = require("api.timer")
local keysMod = require("api.keys")
local hooksMod = require("api.hooks")
local objects = require("api.objects")
local dataMod = require("api.moddata")
local eventsMod = require("api.events")
local langMod = require("api.lang")

-- Optional API modules (1.2.0): every module is required and built under pcall, so one broken or
-- unsupported module never breaks the mod environment or the other modules.
-- attach(Mod, m, "api.text", api, function(facade) Mod.text = facade end)
local function attach(Mod, m, name, api, assign)
    local okR, mod = pcall(require, name)
    if not okR or type(mod) ~= "table" or type(mod.forMod) ~= "function" then
        log.modWarn(m.id, "%s unavailable: %s", name, tostring(mod))
        return nil
    end
    local okF, facade = pcall(mod.forMod, m, api, Mod)
    if not okF or facade == nil then
        log.modWarn(m.id, "%s unavailable: %s", name, tostring(facade))
        return nil
    end
    assign(facade)
    return facade
end

local modenv = {}

-- m:   the registry's internal mod record (id, name, version, dir, handlers ...)
-- api: { fs, getSetting(m,key), setSetting(m,key,value,opts) -> ok, err,
--        shared = { events = bus, keys = conflict table }  (one per registry; optional),
--        noteDeprecation(m, msg), gameInfo() -> { version, build, source } }  (both optional)
function modenv.create(m, api)
    local Mod = {
        id = m.id, name = m.name, version = m.version, dir = m.dir,
        loadStage = m.loadStage or "ready",
    }

    local activation = ownership.activate(m)
    if type(api) == "table" then api.activation = activation end
    local function alive() return m.enabled ~= false and ownership.isLive(m, activation) end
    local function inactiveReason() return ownership.inactiveReason(m, activation) end
    m.cleanups = m.cleanups or {}
    local shared = api.shared or {}
    Mod.apiVersion = version

    -- Mod.log(fmt, ...) stays callable; Mod.log.info/warn/error/debug are the leveled forms.
    Mod.log = setmetatable({
        info = function(fmt, ...) return log.mod(m.id, fmt, ...) end,
        warn = function(fmt, ...) return log.modWarn(m.id, fmt, ...) end,
        error = function(fmt, ...) return log.modError(m.id, fmt, ...) end,
        debug = function(fmt, ...) return log.modDebug(m.id, fmt, ...) end,
    }, { __call = function(_, fmt, ...) return log.mod(m.id, fmt, ...) end })

    Mod.config = {
        -- Read-only: retained facades keep reading their captured record's values.
        get = function(key) return api.getSetting(m, key) end,
        -- Persists the value. Does NOT call this mod's own onConfigChanged handlers.
        set = function(key, value)
            local why = inactiveReason()
            if why and not (type(api.isConfigBlocked) == "function" and api.isConfigBlocked()) then
                return false, why
            end
            return api.setSetting(m, key, value, { silent = true })
        end,
    }

    function Mod.onConfigChanged(fn)
        if type(fn) ~= "function" then error("Mod.onConfigChanged expects a function", 2) end
        if not alive() then return end
        local handlers = m.handlers.config
        handlers[#handlers + 1] = fn
        ownership.defer(m, "config handler", function()
            for i = #handlers, 1, -1 do
                if handlers[i] == fn then table.remove(handlers, i); break end
            end
        end)
    end

    function Mod.onTitleScreen(fn)
        if type(fn) ~= "function" then error("Mod.onTitleScreen expects a function", 2) end
        if not alive() then return end
        local handlers = m.handlers.title
        handlers[#handlers + 1] = fn
        ownership.defer(m, "title handler", function()
            for i = #handlers, 1, -1 do
                if handlers[i] == fn then table.remove(handlers, i); break end
            end
        end)
    end

    -- Mod.timer / Mod.gameThread / Mod.delay / Mod.nextTick / Mod.keys / hooks / find / data / events / util / lang
    local timer, sched = timerMod.forMod(m, alive, Mod)
    m.cleanups[#m.cleanups + 1] = timer.cancelAll
    Mod.timer = timer
    Mod.gameThread = sched.gameThread
    Mod.delay = sched.delay
    Mod.nextTick = sched.nextTick
    Mod.keys = keysMod.forMod(m, alive, api.getSetting, shared.keys, shared.conflicts)
    local hk = hooksMod.forMod(m, alive)
    Mod.hook, Mod.onObject = hk.hook, hk.onObject
    Mod.find, Mod.findAll, Mod.findByName, Mod.isValid =
        objects.find, objects.findAll, objects.findByName, objects.isValid
    local objectApi = objects.forMod(m, timer)
    Mod.findWhenReady, Mod.reflect = objectApi.findWhenReady, objectApi.reflect
    attach(Mod, m, "api.safe", api, function(f) Mod.safe = f end)
    local dataStore, dataRetire = dataMod.new({
        fs = api.fs, path = m.dir .. "data.json", id = m.id,
        alive = alive, inactiveReason = inactiveReason,
    })
    Mod.data = dataStore
    if type(dataRetire) == "function" then
        ownership.defer(m, "Mod.data flush", dataRetire, { retryable = true })
    end
    attach(Mod, m, "api.storage", api, function(f) Mod.storage = f end)
    do
        local ev, ex = eventsMod.forMod(m, alive, shared.events or eventsMod.newBus())
        Mod.events, Mod.export, Mod.import = ev, ex.export, ex.import
    end
    Mod.util = util
    Mod.lang = langMod.forMod(m, api.fs, langMod.detectGameLanguage)
    -- 1.2.0 developer/data modules. Order matters: text uses Mod.debug and Mod.lang.
    attach(Mod, m, "api.debug", api, function(f) Mod.debug = f end)
    attach(Mod, m, "api.enum", api, function(f) Mod.enum = f end)
    attach(Mod, m, "api.text", api, function(f) Mod.text = f end)

    -- Mod.gameInfo() -> { version = "1.0.0"|nil, build = "123"|nil, source = "title"|"steam"|"cache"|nil }
    function Mod.gameInfo()
        local g = api.gameInfo and api.gameInfo() or {}
        return { version = g.version, build = g.build, source = g.source }
    end

    -- Deprecated names (kept working; each use is logged once per mod and shown in the Mods menu).
    local function dep(tbl, name, o)
        o.modId = m.id
        o.report = function(msg) if api.noteDeprecation then api.noteDeprecation(m, msg) end end
        return deprecate(tbl, name, o)
    end
    dep(Mod, "key", { since = "1.1.0", removeIn = "2.0.0", replacement = "Mod.keys.fromSetting",
        label = "Mod.key", fn = Mod.keys.fromSetting })

    -- Mod.game: gameplay API (api.game). Mod.assets comes from api.assets below. Failing to load it must not break mods that do not use it.
    local okGame, game = pcall(require, "api.game")
    if okGame and type(game) == "table" then
        local okF, facade = pcall(game.forMod, m, api)
        if okF then Mod.game = facade; facade.apiVersion = version end
    end

    if Mod.game and type(game) == "table" and game.bus then api.gameBus = game.bus end
    if Mod.game then
        attach(Mod, m, "api.game_settings", api, function(f) Mod.game.settings = f end)
    end

    -- Game API extensions (1.2.0). Each one is optional and merges into Mod.game; they need Mod.game and Mod.text.
    if Mod.game then
        attach(Mod, m, "api.game_drinks_ext", api, function(ext)
            for k, v in pairs(ext.drinks or {}) do Mod.game.drinks[k] = v end
            for k, v in pairs(ext.rules or {}) do Mod.game.rules[k] = v end
            Mod.addDrink = ext.addDrink or Mod.game.drinks.add
            Mod.nextDrinkModifier = ext.nextDrinkModifier
        end)
        attach(Mod, m, "api.game_cards_ext", api, function(ext)
            for k, v in pairs(ext.tricks or {}) do Mod.game.tricks[k] = v end
            Mod.game.levels = Mod.game.levels or {}
            for k, v in pairs(ext.levels or {}) do Mod.game.levels[k] = v end
            Mod.addCard = ext.addCard or Mod.game.tricks.add
        end)
        attach(Mod, m, "api.game_rules_ext", api, function(ext)
            Mod.game.famRules, Mod.game.fam = ext.famRules, ext.fam
            Mod.addRule = ext.famRules and ext.famRules.add
        end)
        attach(Mod, m, "api.game_souls", api, function(ext)
            Mod.game.souls, Mod.game.player, Mod.game.keys = ext.souls, ext.player, ext.keys
            Mod.addSoul = ext.addSoul or (ext.souls and ext.souls.add)
        end)
        -- Bunny / soul-purchase interaction hooks: adds Mod.game.on("bunny" | "soulAcquired") and the coin tags.
        attach(Mod, m, "api.coin_sources", api, function(_ext) end)
        attach(Mod, m, "api.game_levels_ext", api, function(ext)
            Mod.game.levels = Mod.game.levels or {}
            for k, v in pairs(ext.levels or {}) do Mod.game.levels[k] = v end
            Mod.game.player = Mod.game.player or {}
            for k, v in pairs(ext.player or {}) do Mod.game.player[k] = v end
        end)
        attach(Mod, m, "api.game_minigames", api, function(ext)
            Mod.game.minigames = ext
        end)
    end

    -- Mod.ui: toast (api.ui_toast) plus panel/subtitle/message (api.ui_widgets)
    Mod.ui = {
        toast = function(text, seconds)
            local okT, t = pcall(require, "api.ui_toast")
            if not okT then log.mod(m.id, "toast unavailable: %s", tostring(t)); return false end
            local ok, res = pcall(t.toast, text, seconds)
            if not ok then log.mod(m.id, "toast failed: %s", tostring(res)); return false end
            return res
        end,
    }
    attach(Mod, m, "api.ui_widgets", api, function(w)
        Mod.ui.panel, Mod.ui.subtitle, Mod.ui.message, Mod.ui.confirmSpend, Mod.ui.title =
            w.panel, w.subtitle, w.message, w.confirmSpend, w.title
        Mod.ui.banner, Mod.ui.confirm, Mod.ui.spendPrompt, Mod.ui.choiceModal, Mod.ui.settingsPanel =
            w.banner, w.confirm, w.spendPrompt, w.choiceModal, w.settingsPanel
        Mod.ui.pause, Mod.ui.growth = w.pause, w.growth
    end)
    attach(Mod, m, "api.ui_overlay", api, function(o) Mod.ui.overlay = o.overlay end)
    attach(Mod, m, "api.ui_focus", api, function(f)
        Mod.ui.focus, Mod.ui.buttonGuide = f.focus, f.buttonGuide
    end)

    -- Mod.trophies / Mod.route / Mod.endings / Mod.modes / Mod.run (need Mod.data, Mod.ui, Mod.onObject, Mod.timer)
    attach(Mod, m, "api.trophies", api, function(f) Mod.trophies = f end)
    attach(Mod, m, "api.route", api, function(f) Mod.route = f end)
    attach(Mod, m, "api.endings", api, function(f) Mod.endings = f end)
    attach(Mod, m, "api.modes", api, function(f) Mod.modes = f end)
    attach(Mod, m, "api.run_state", api, function(f) Mod.run = f end)
    attach(Mod, m, "api.status", api, function(f) Mod.status = f end)
    -- F01 follow-up modules. counters need Mod.data and Mod.run; trophies bind to counters at call time.
    attach(Mod, m, "api.random", api, function(f) Mod.random = f end)
    attach(Mod, m, "api.counters", api, function(f) Mod.counters = f end)
    attach(Mod, m, "api.effects", api, function(f) Mod.effects = f end)
    attach(Mod, m, "api.loader", api, function(f) Mod.loader = f end)
    attach(Mod, m, "api.input", api, function(f) Mod.input = f end)
    attach(Mod, m, "api.achievements", api, function(f) Mod.achievements = f end)
    -- Mod.dialogue (needs Mod.text, Mod.game; sets Mod.ui.subtitle only when widgets did not), Mod.audio/Mod.media, world/fx/console
    attach(Mod, m, "api.dialogue", api, function(f) Mod.dialogue = f end)
    attach(Mod, m, "api.media", api, function(f) Mod.audio, Mod.media = f.audio, f.media end)
    -- Mod.assets (runtime asset replacement; calls Mod.text/Mod.audio/Mod.media and the native ImportTexture /
    -- ReplaceReferences / RestoreReferences globals at call time, so it attaches after them)
    attach(Mod, m, "api.assets", api, function(f) Mod.assets = f end)
    attach(Mod, m, "api.world", api, function(f) Mod.world, Mod.fx, Mod.console = f.world, f.fx, f.console end)
    attach(Mod, m, "api.cutscene", api, function(f) Mod.cutscene = f end)
    -- Story/CG layers, cut-ins, credits, lip-sync and voice effects extend the modules above.
    attach(Mod, m, "api.chobi_story", api, function(_) end)
    attach(Mod, m, "api.anim", api, function(f) Mod.anim = f end)
    attach(Mod, m, "api.battle", api, function(f) Mod.battle = f end)
    attach(Mod, m, "api.net", api, function(f) Mod.net = f end)
    attach(Mod, m, "api.bridge", api, function(f) Mod.bridge = f end)
    -- Runtime feature checks (1.5.0): attached last so hasFeature sees every public module.
    attach(Mod, m, "api.features", api, function(f)
        Mod.features = f
        Mod.hasFeature = f.has
        Mod.requireFeature = f.require
    end)

    ownership.trackDelegates(m)

    local env = setmetatable({ Mod = Mod }, { __index = _G })
    env._G = env
    local cache = {}

    function Mod.require(name)
        if type(name) ~= "string" or name == "" or name:find("%.%.") or name:find("^[/\\]")
            or name:find('[<>|"?*:]') then
            error("Mod.require: invalid module name '" .. tostring(name) .. "'", 2)
        end
        name = name:gsub("%.lua$", "")
        if cache[name] ~= nil then return cache[name] end
        local path = m.dir .. name .. ".lua"
        local src, err = api.fs.read(path)
        if not src then error("Mod.require: cannot read " .. path .. " (" .. tostring(err) .. ")", 2) end
        local chunk, cerr = load(src, "@" .. path, "t", env)
        if not chunk then error(cerr, 2) end
        cache[name] = false -- guards against require cycles
        local ok, res = pcall(chunk)
        if not ok then cache[name] = nil; error(res, 0) end
        if res == nil then res = true end
        cache[name] = res
        return res
    end

    if m.luaCompat ~= nil then
        require("core.lua_compat").install(env, m, api, alive)
    end

    return env, Mod
end

return modenv
