-- PandemoniumLoader: entry point. Boots the registry, then the optional UI module.
local started = os.clock()
local log = require("core.log")
local loaderPaths = require("core.paths")

local MODS_ROOT = loaderPaths.get("mods")
local PAK_DIR = loaderPaths.get("pak")
local TITLE_CLASS = "/Game/Bacchus/Art/UI/Title/WB_Title.WB_Title_C"

log.info("starting")

-- Script errors raised inside callbacks (hooks, timers, notifications) become a rate-limited toast.
if type(PNDM) == "table" then
    PNDM.onScriptError = function(modId, message)
        local ok, toast = pcall(require, "core.errortoast")
        if ok then toast.report(modId, message) end
    end
    -- Safe start, "Cancel", or Shift held at startup: no mods this session.
    if type(PNDM.session) == "table" and (PNDM.session.noMods or PNDM.session.safeMode) then
        if PNDM.session.safeMode then
            log.warn("Safe Mode triggered: starting without Lua mods this session")
        else
            log.warn("safe start: starting without mods this session")
        end
        return
    end
end

local okReg, Registry = pcall(require, "core.registry")
if not okReg then
    log.error("cannot load core.registry: %s", tostring(Registry))
    return
end

Registry.configure({ modsRoot = MODS_ROOT, pakDir = PAK_DIR, paths = loaderPaths.table() })

local configured = os.clock()
if type(Registry.bootEarly) == "function" then
    local okEarly, earlyErr = pcall(Registry.bootEarly)
    if not okEarly then
        log.error("early boot failed: %s", tostring(earlyErr))
    end
end
local okBoot, bootErr = pcall(Registry.boot)
if not okBoot then
    log.error("boot failed: %s", tostring(bootErr))
end

-- Optional UI (written separately). A broken or missing UI must not stop mods from working.
local uiStart = os.clock()
local uiWorks = false
local okUi, ui = pcall(require, "ui.title_menu")
local menuEnabled = true
if type(Registry.featureEnabled) == "function" then
    local okF, enabled = pcall(Registry.featureEnabled, "title_menu")
    menuEnabled = not okF or enabled
end
if not menuEnabled then
    log.warn("Mods menu is disabled (features.title_menu = false in config/state.json)")
elseif okUi and type(ui) == "table" and type(ui.init) == "function" then
    -- The menu runs under its own context id so a crash is blamed on the feature.
    local setContext = type(PNDM) == "table" and PNDM.setContext or nil
    local previous = setContext and setContext("loader:title_menu") or nil
    local okInit, initErr = pcall(ui.init, Registry)
    if setContext then setContext(previous or "") end
    if okInit then
        uiWorks = true
    else
        log.error("ui.init failed: %s", tostring(initErr))
    end
else
    log.error("UI module not available (%s); running without the Mods menu", tostring(okUi and "no init()" or ui))
end

-- Title-screen notification. The UI normally calls Registry.fireTitleScreen itself; this hook is
-- the fallback (short delay when there is no UI, a late safety net when there is one).
-- Registry.fireTitleScreen de-duplicates per widget, so whichever fires first wins.
if type(NotifyOnNewObject) == "function" then
    local delay = uiWorks and 800 or 100
    local okHook, hookErr = pcall(NotifyOnNewObject, TITLE_CLASS, function(widget)
        local function fire()
            local function run()
                local okV, valid = pcall(function() return widget:IsValid() end)
                if okV and valid then
                    local okF, err = pcall(Registry.fireTitleScreen, widget)
                    if not okF then log.error("fireTitleScreen failed: %s", tostring(err)) end
                end
            end
            if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(run) else run() end
        end
        if type(ExecuteWithDelay) == "function" then ExecuteWithDelay(delay, fire) else fire() end
    end)
    if not okHook then log.error("could not hook title screen: %s", tostring(hookErr)) end
end

-- Developer hot reload (Ctrl+R): enabled when state.json has "debug": true and features.hot_reload is not false.
if type(Registry.isDebug) == "function" and Registry.isDebug()
    and (type(Registry.featureEnabled) ~= "function" or Registry.featureEnabled("hot_reload"))
    and type(RegisterKeyBind) == "function" and type(Key) == "table" and Key.R ~= nil
    and type(ModifierKey) == "table" and ModifierKey.CONTROL ~= nil then
    local okBind, bindErr = pcall(RegisterKeyBind, Key.R, { ModifierKey.CONTROL }, function()
        local run = function()
            local okR, rErr = pcall(Registry.reload)
            if not okR then log.error("hot reload failed: %s", tostring(rErr)) end
        end
        if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(run) else run() end
    end)
    if okBind then
        log.info("hot reload: Ctrl+R keybind active")
    else
        log.warn("hot reload: could not bind Ctrl+R: %s", tostring(bindErr))
    end
end

log.info("startup: configure %.1f ms, boot %.1f ms, UI and title hooks %.1f ms",
    (configured - started) * 1000, (uiStart - configured) * 1000, (os.clock() - uiStart) * 1000)
log.info("ready")
