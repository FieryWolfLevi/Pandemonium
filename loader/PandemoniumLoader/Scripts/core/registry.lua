local ownership = require("core.ownership")
-- core.registry: the mod registry (scan, state, paks, loading) and the API the UI uses.
-- `require("core.registry")` returns a ready-to-configure singleton. `Registry.new(opts)` makes
-- an independent instance (used by the tests). All public functions are closures: call them with
-- a dot (Registry.list()), not a colon.
local log = require("core.log")
local json = require("core.json")
local manifestMod = require("core.manifest")
local settingsMod = require("core.settings")
local paksMod = require("core.paks")
local stateMod = require("core.state")
local modenv = require("core.modenv")
local defaultFs = require("core.fs")
local semver = require("core.semver")
local apiVersion = require("core.version")
local gameversion = require("core.gameversion")
local eventsMod = require("api.events")
local keysMod = require("api.keys")
local conflictsMod = require("core.conflicts")
local profilesMod = require("core.profiles")
local effectsMod = require("api.effects")
local savebackup = require("core.savebackup")
local loaderPaths = require("core.paths")
local errortoast = require("core.errortoast")
local reloadMod = require("core.reload")
local eventLogger = require("core.event_logger")

local DEFAULT_MODS_ROOT = loaderPaths.get("mods")
local DEFAULT_PAK_DIR = loaderPaths.get("pak")

local function slash(p)
    p = tostring(p):gsub("\\", "/")
    if p:sub(-1) ~= "/" then p = p .. "/" end
    return p
end

local function new(opts)
    local R = { apiVersion = 1, modApiVersion = apiVersion }
    local fs = defaultFs
    local modsRoot, pakDir = DEFAULT_MODS_ROOT, DEFAULT_PAK_DIR
    local mods = {}          -- id -> record
    local orderIds = {}      -- load order
    local state
    local listeners = {}
    local firedTitles = {}
    local lastTitle
    local booted = false
    local earlyScanned = false
    local currentStage = "ready"
    local initialBootPaks = nil -- captured at first scan so Ctrl+R compares against boot-mounted paks
    local reloading = false
    local lastReloadResult = nil
    local steamManifest = gameversion.STEAM_MANIFEST
    local game = {}          -- { version, build, source } of the running game
    local saveBackupOpts = {}
    local conflicts = conflictsMod.new({
        onError = function(err) log.error("conflict listener failed: %s", tostring(err)) end,
    })
    local shared = { events = eventsMod.newBus(), keys = keysMod.newShared(), conflicts = conflicts,
        effects = effectsMod.newShared() }

    function R.configure(o)
        o = o or {}
        if o.fs then fs = o.fs end
        if o.modsRoot then modsRoot = slash(o.modsRoot) end
        if o.pakDir then pakDir = slash(o.pakDir) end
        if type(o.paths) == "table" then loaderPaths = o.paths end
        if o.steamManifest ~= nil then steamManifest = o.steamManifest end
        if type(o.saveBackup) == "table" then saveBackupOpts = o.saveBackup end
        R.fs = fs
    end
    R.fs = fs
    if opts then R.configure(opts) end

    function R.modsRoot() return modsRoot end
    function R.pakDir() return pakDir end

    ---------------------------------------------------------------- helpers

    local function notify()
        for _, fn in ipairs(listeners) do
            local ok, err = pcall(fn)
            if not ok then log.error("onChange listener failed: %s", tostring(err)) end
        end
    end

    -- Runs fn(...) for mod m; failures are logged and put the mod into the error state.
    local function safe(m, what, fn, ...)
        -- Tell the native crash popup which mod is running (restored afterwards).
        local setContext = type(PNDM) == "table" and PNDM.setContext or nil
        local previous = setContext and setContext(m.id) or nil
        local ok, err = xpcall(fn, function(e)
            if type(e) == "string" and debug and debug.traceback then return debug.traceback(e, 2) end
            return e
        end, ...)
        if setContext then setContext(previous or "") end
        if not ok then
            local msg = tostring(err)
            log.modError(m.id, "%s failed: %s", what, msg)
            m.error = what .. ": " .. (msg:match("^[^\n]*") or msg)
            errortoast.report(m.id, msg)
            return false, msg
        end
        return true
    end

    local function widgetValid(w)
        if w == nil then return false end
        local ok, v = pcall(function() return w:IsValid() end)
        return ok and v == true
    end

    -- pak helpers --------------------------------------------------------
    local function desiredSet(m)
        local set = {}
        if m.enabled and not m.manifestError then
            for _, e in ipairs(m.pakEntries) do set[e.dst] = true end
        end
        return set
    end

    local function setsEqual(a, b)
        for k in pairs(a) do if not b[k] then return false end end
        for k in pairs(b) do if not a[k] then return false end end
        return true
    end

    local function needsRestart(m)
        if m.manifestError then return false end
        if m.cleanupFailed or m.cleanedLua or m.reloadPendingRestart then return true end
        if m.hasLua and m.luaRan and not m.enabled then return true end
        if #m.pakEntries > 0 or next(m.bootPaks) then
            return not setsEqual(m.bootPaks, desiredSet(m))
        end
        return false
    end

    local function refresh(m)
        if m.manifestError then m.state = "error"; return end
        if m.error then m.state = "error"
        elseif needsRestart(m) then m.state = "pending_restart"
        elseif m.enabled then m.state = "loaded"
        else m.state = "disabled" end
    end

    local function refreshAll()
        for _, m in pairs(mods) do refresh(m) end
    end

    local function saveConfig(m)
        local text = json.encode(m.values)
        local ok, err = fs.write(m.dir .. "config.json", text .. "\n")
        if not ok then
            log.modError(m.id, "could not write config.json: %s", tostring(err))
        end
        return ok, err
    end

    -- ModInfo (public view) -----------------------------------------------
    local function info(m)
        return m.info
    end

    -- Recomputes the ModInfo warning lines from the shared conflict registry. Only enabled mods count, so
    -- disabling a clashing mod makes its warning disappear without a restart.
    local function updateConflictWarnings()
        local active = {}
        for _, id in ipairs(orderIds) do
            local mm = mods[id]
            if mm and mm.enabled and not mm.manifestError then active[id] = true end
        end
        for _, mm in pairs(mods) do mm.conflictWarnings = {} end
        for _, c in ipairs(conflicts.list()) do
            local ids = {}
            for _, id in ipairs(c.mods) do
                if active[id] then ids[#ids + 1] = id end
            end
            if #ids > 1 then
                for _, id in ipairs(ids) do
                    local others = {}
                    for _, other in ipairs(ids) do
                        if other ~= id then others[#others + 1] = other end
                    end
                    local list = mods[id].conflictWarnings
                    list[#list + 1] = string.format("data conflict: %s '%s' is also used by %s",
                        c.kind, c.id, table.concat(others, ", "))
                end
            end
        end
    end

    local function syncInfo(m)
        local i = m.info
        i.id, i.name, i.version, i.author, i.description = m.id, m.name, m.version, m.author, m.description
        i.enabled = m.enabled
        i.state = m.state
        i.error = m.error
        i.hasLua = m.hasLua
        i.hasPaks = m.hasPaks
        i.settings = m.settings
        i.dir = m.dir
        i.icon = m.icon
        i.dependencies = m.dependencies
        i.loadAfter = m.loadAfter
        i.homepage, i.issues, i.license, i.update = m.homepage, m.issues, m.license, m.update
        i.authors = m.authors or {}
        i.touchesSave = m.touchesSave == true
        i.permissions = m.permissions or {}
        local w = {}
        for _, list in ipairs({ m.warnings, m.compatWarnings or {}, m.deprecations, m.conflictWarnings or {} }) do
            for _, x in ipairs(list) do w[#w + 1] = x end
        end
        i.warnings = w
        i.compat = m.compat or "ok"
        i.api, i.apiVersion, i.gameTested = m.api, m.apiVersion, m.gameTested
        i.loadStage = m.loadStage or "ready"
    end

    -- Version compatibility: sets m.apiError (mod must not load), m.compatWarnings and m.compat.
    local function computeCompat(m)
        m.apiError, m.compatWarnings, m.compat = nil, {}, "ok"
        if m.manifestError then return end
        local range = m.api
        if not range then
            m.compatWarnings[#m.compatWarnings + 1] = "no api declared (add \"api\": \"^1.0\" to mod.json); assuming ^1.0"
            range = "^1.0"
        end
        if not semver.satisfies(apiVersion, range) then
            m.apiError = string.format("needs mod API %s, loader has %s", range, apiVersion)
            m.compat = "incompatible"
            return
        end
        if m.gameTested and game.version then
            local w = gameversion.compareWarning(m.gameTested, game.version)
            if w then m.compatWarnings[#m.compatWarnings + 1] = w end
        end
        if #m.compatWarnings > 0 then m.compat = "warn" end
    end

    local function syncAllInfo()
        refreshAll()
        for _, m in pairs(mods) do computeCompat(m) end
        updateConflictWarnings()
        for _, m in pairs(mods) do
            if m.compat == "ok" and #m.deprecations > 0 then m.compat = "warn" end
            syncInfo(m)
        end
    end

    ---------------------------------------------------------------- scanning

    local function newRecord(id, dir)
        local m = {
            id = id, name = id, version = "", author = "", description = "", dir = dir,
            enabled = false, state = "disabled", hasLua = false, hasPaks = false,
            loadStage = "ready",
            settings = {}, dependencies = {}, loadAfter = {}, warnings = {}, compatWarnings = {}, deprecations = {}, cleanups = {}, compat = "ok", handlers = { config = {}, title = {} },
            pakEntries = {}, bootPaks = {}, values = {}, info = {},
            authors = {}, permissions = {}, touchesSave = false,
            conflictWarnings = {}, saveBackedUp = false,
        }
        return m
    end

    local function scanOne(id)
        local dir = modsRoot .. id .. "/"
        local m = newRecord(id, dir)
        local text, rerr = fs.read(dir .. "mod.json")
        if not text then
            m.manifestError = "mod.json not found"
            m.error = m.manifestError
            return m
        end
        m.manifestText = text
        local mf, err = manifestMod.parse(text, id)
        if not mf then
            m.manifestError = err
            m.error = "Invalid mod.json: " .. err
            return m
        end
        m.name, m.version, m.author, m.description = mf.name, mf.version, mf.author, mf.description
        m.settings, m.dependencies, m.loadAfter = mf.settings, mf.dependencies, mf.loadAfter or {}
        m.luaFile = mf.lua
        m.loadStage = mf.loadStage or "ready"
        m.saveNamespace = mf.saveNamespace
        m.api, m.apiVersion, m.gameTested = mf.api, mf.apiVersion, mf.game
        m.homepage, m.issues, m.license, m.update = mf.homepage, mf.issues, mf.license, mf.update
        m.authors, m.permissions = mf.authors or {}, mf.permissions or {}
        m.touchesSave = mf.touchesSave == true
        if mf.icon then
            if fs.exists(dir .. mf.icon) then m.icon = dir .. mf.icon
            else m.warnings[#m.warnings + 1] = "icon file '" .. mf.icon .. "' not found" end
        elseif fs.exists(dir .. "icon.png") then m.icon = dir .. "icon.png" end
        if not m.luaFile and fs.exists(dir .. "main.lua") then m.luaFile = "main.lua" end
        if m.luaFile and not fs.exists(dir .. m.luaFile) then
            m.warnings[#m.warnings + 1] = "lua file '" .. m.luaFile .. "' not found"
            m.luaFile = nil
        end
        m.hasLua = m.luaFile ~= nil
        if mf.paks ~= false then
            local entries, warns = paksMod.expected(fs, dir, id)
            m.pakEntries = entries
            for _, w in ipairs(warns) do m.warnings[#m.warnings + 1] = w end
            m.bootPaks = paksMod.present(fs, pakDir, entries)
            if mf.paks == true and #entries == 0 then
                m.warnings[#m.warnings + 1] = "manifest says paks=true but no complete pak set was found"
            end
        end
        m.hasPaks = #m.pakEntries > 0
        local cfgText = fs.read(dir .. "config.json")
        local stored
        if cfgText then
            local data, cerr = json.decode(cfgText)
            if type(data) == "table" and getmetatable(data) == nil then stored = data
            else m.warnings[#m.warnings + 1] = "config.json ignored: " .. tostring(cerr or "not an object") end
        end
        local problems
        m.values, problems = settingsMod.resolve(m.settings, stored)
        for _, p in ipairs(problems) do m.warnings[#m.warnings + 1] = p end
        return m
    end

    function R.scan()
        mods, orderIds = {}, {}
        state = stateMod.load(fs, loaderPaths.state, log)
        errortoast.nameOf = function(id) local m = mods[id]; return m and m.name or id end
        conflicts.clear() -- a rescan starts with no claims; feature modules claim again when they load
        log.debugEnabled = state.debug
        game = { version = state.game.version, build = state.game.buildId, source = state.game.version and "cache" or nil }
        if steamManifest then
            local build = gameversion.readSteamBuild(fs, steamManifest)
            if build then game.build = build; state.setGame(nil, build) end
        end
        local dirs, derr = fs.listDirs(modsRoot)
        local ids = {}
        if dirs then
            for _, d in ipairs(dirs) do
                if d:sub(1, 1) ~= "_" and d:sub(1, 1) ~= "." then ids[#ids + 1] = d end
            end
        else
            log.warn("cannot list %s (%s); falling back to known mods from state.json", modsRoot, tostring(derr))
            for _, id in ipairs(state.order) do
                if fs.exists(modsRoot .. id .. "/mod.json") then ids[#ids + 1] = id end
            end
        end
        table.sort(ids)
        local byLower = {}
        for _, id in ipairs(ids) do
            local m = scanOne(id)
            m.saveBackedUp = state.hasSaveBackup(id)
            mods[id] = m
            local low = id:lower()
            local firstId = byLower[low]
            if firstId then
                local msg = string.format("mod id collision with '%s' (case-insensitive)", firstId)
                m.manifestError = msg
                m.error = msg
                m.enabled = false
                local first = mods[firstId]
                if first and not first.manifestError then
                    local msgFirst = string.format("mod id collision with '%s' (case-insensitive)", id)
                    first.manifestError = msgFirst
                    first.error = msgFirst
                    first.enabled = false
                end
            else
                byLower[low] = id
            end
            if not m.manifestError then
                if state.enabled[id] == nil then state.setEnabled(id, true) end
                m.enabled = state.isEnabled(id)
            end
            for _, w in ipairs(m.warnings) do log.modWarn(id, "%s", w) end
            if m.manifestError then log.error("mod '%s' rejected: %s", id, m.error) end
        end
        -- order: saved order (existing mods only), then new mods alphabetically
        local seen = {}
        for _, id in ipairs(state.order) do
            if mods[id] and not seen[id] then seen[id] = true; orderIds[#orderIds + 1] = id end
        end
        for _, id in ipairs(ids) do
            if not seen[id] then seen[id] = true; orderIds[#orderIds + 1] = id end
        end
        state.setOrder({ table.unpack(orderIds) })
        local ok, err = state.save()
        if not ok then log.warn("could not save state.json: %s", tostring(err)) end
        syncAllInfo()
        for _, id in ipairs(orderIds) do
            for _, w in ipairs(mods[id].compatWarnings) do log.modWarn(id, "compat: %s", w) end
        end
        log.info("found %d mod(s) in %s", #orderIds, modsRoot)
        if not initialBootPaks then
            initialBootPaks = {}
            for _, id in ipairs(orderIds) do
                local m = mods[id]
                local copy = {}
                for k, v in pairs(m.bootPaks or {}) do copy[k] = v end
                -- Also record expected pak sizes at boot
                for _, e in ipairs(m.pakEntries or {}) do
                    if m.enabled and not m.manifestError and copy[e.dst] then
                        copy[e.dst] = e.size or true
                    end
                end
                initialBootPaks[id] = copy
            end
        end
        return #orderIds
    end

    ---------------------------------------------------------------- paks

    function R.syncPaks()
        local desired = {}
        for _, id in ipairs(orderIds) do
            local m = mods[id]
            if m.enabled and not m.manifestError then
                for _, e in ipairs(m.pakEntries) do desired[#desired + 1] = e end
            end
        end
        local report = paksMod.sync(fs, pakDir, desired)
        for _, f in ipairs(report.copied) do log.info("pak copied: %s", f) end
        for _, f in ipairs(report.removed) do log.info("pak removed: %s", f) end
        for _, f in ipairs(report.failed) do log.error("pak sync problem: %s", f) end
        syncAllInfo()
        return report
    end

    ---------------------------------------------------------------- loading

    local function runLua(m)
        m.luaRan = true
        local path = m.dir .. m.luaFile
        local src, err = fs.read(path)
        if not src then
            m.error = "cannot read " .. path .. ": " .. tostring(err)
            log.modError(m.id, "%s", m.error)
            return false
        end
        m.luaText = src
        local api = {
            fs = fs,
            getSetting = function(mm, key) return mm.values[key] end,
            setSetting = function(mm, key, value, o) return R.setSetting(mm.id, key, value, o) end,
            shared = shared,
            noteDeprecation = function(mm, msg)
                for _, x in ipairs(mm.deprecations) do if x == msg then return end end
                mm.deprecations[#mm.deprecations + 1] = msg
                syncAllInfo()
                notify()
            end,
            gameInfo = function() return game end,
            stage = function() return currentStage end,
        }
        local env = modenv.create(m, api)
        local chunk, cerr = load(src, "@" .. path, "t", env)
        if not chunk then
            m.error = "syntax error: " .. tostring(cerr)
            log.modError(m.id, "%s", m.error)
            return false
        end
        local ok = safe(m, "main.lua", chunk)
        return ok
    end

    -- Copies the game's save files before a save-touching mod runs for the first time. Failure is soft:
    -- the mod still loads, but a warning is shown/logged.
    local function ensureSaveBackup(m)
        if not m.touchesSave or m.saveBackedUp then return end
        local opts = {
            modId = m.id,
            backupRoot = loaderPaths.savebackup,
            now = os.time(),
        }
        for k, v in pairs(saveBackupOpts) do opts[k] = v end -- tests / unusual installs
        local res, err = savebackup.ensure(fs, opts)
        if res then
            m.saveBackedUp = true
            if state then
                state.markSaveBackup(m.id, res.dir, os.time())
                state.save()
            end
            log.mod(m.id, "save backup: %d file(s) -> %s", #res.files, res.dir)
            for _, f in ipairs(res.failed or {}) do
                log.modWarn(m.id, "save backup: could not copy %s (%s)", f.name, f.error)
            end
        elseif err then
            log.modWarn(m.id, "save backup skipped: %s", err)
        end
    end

    local function loadMod(m)
        if m.loadDone then return not m.error end
        if m.loading then
            m.error = "circular dependency"
            return false
        end
        m.error = nil
        m.depFailed = false
        computeCompat(m)
        if m.apiError then
            m.error = m.apiError
            log.modError(m.id, "not loaded: %s", m.error)
            return false
        end
        m.loading = true
        for _, depId in ipairs(m.dependencies) do
            local d = mods[depId]
            local why
            if not d then why = "missing dependency '" .. depId .. "'"
            elseif d.manifestError then why = "dependency '" .. depId .. "' has an invalid mod.json"
            elseif not d.enabled then why = "dependency '" .. depId .. "' is disabled"
            elseif m.loadStage == "early" and (d.loadStage or "ready") ~= "early" then
                why = "early-stage mod cannot depend on ready-stage mod '" .. depId .. "'"
            else
                loadMod(d)
                if m.error == "circular dependency" or d.error == "circular dependency" then
                    why = "circular dependency"
                elseif d.error then
                    why = "dependency '" .. depId .. "' failed to load"
                end
            end
            if why then
                m.loading = false
                m.error = why
                m.depFailed = true
                log.modError(m.id, "not loaded: %s", why)
                return false
            end
        end
        for _, afterId in ipairs(m.loadAfter or {}) do
            local d = mods[afterId]
            if d and not d.manifestError and d.enabled then
                local why
                if m.loadStage == "early" and (d.loadStage or "ready") ~= "early" then
                    why = "early-stage mod cannot loadAfter ready-stage mod '" .. afterId .. "'"
                else
                    loadMod(d)
                    if m.error == "circular dependency" or d.error == "circular dependency" then
                        why = "circular dependency"
                    end
                end
                if why then
                    m.loading = false
                    m.error = why
                    m.depFailed = true
                    log.modError(m.id, "not loaded: %s", why)
                    return false
                end
            end
        end
        local ok = true
        if m.touchesSave then ensureSaveBackup(m) end
        if m.hasLua then
            local started = os.clock()
            ok = runLua(m)
            local ms = (os.clock() - started) * 1000
            if ms >= 10 then log.mod(m.id, "startup: Lua environment and entry %.1f ms", ms) end
        end
        m.loading = false
        m.loadDone = true
        if ok then
            log.mod(m.id, "loaded (v%s)", tostring(m.version))
        end
        return ok
    end

    function R.stage() return currentStage end
    function R.setStage(stage)
        if stage == "early" or stage == "ready" then currentStage = stage end
        return currentStage
    end

    function R.hasEarlyMods()
        for _, id in ipairs(orderIds) do
            local m = mods[id]
            if m and m.enabled and not m.manifestError and m.loadStage == "early" then
                return true
            end
        end
        return false
    end

    function R.loadEarly()
        currentStage = "early"
        local count = 0
        for _, id in ipairs(orderIds) do
            local m = mods[id]
            if m.enabled and not m.manifestError and m.loadStage == "early" then
                count = count + 1
                loadMod(m)
            end
        end
        syncAllInfo()
        return count
    end

    function R.bootEarly()
        local ok, err = fs.mkdirs(modsRoot)
        if not ok then log.error("cannot create %s: %s", modsRoot, tostring(err)) end
        if loaderPaths.config then fs.mkdirs(loaderPaths.config) end
        local start = os.clock()
        R.scan()
        local scanned = os.clock()
        R.syncPaks()
        local synced = os.clock()
        earlyScanned = true
        local loaded = 0
        if R.hasEarlyMods() then
            loaded = R.loadEarly()
            log.info("early: scan %.1f ms, pak sync %.1f ms, load %d early mod(s) %.1f ms",
                (scanned - start) * 1000, (synced - scanned) * 1000, loaded, (os.clock() - synced) * 1000)
        end
        return loaded
    end

    function R.loadAll()
        currentStage = "ready"
        for _, id in ipairs(orderIds) do
            local m = mods[id]
            if m.enabled and not m.manifestError then loadMod(m) end
        end
        syncAllInfo()
        booted = true
    end

    -- Full startup sequence (used by main.lua).
    function R.boot()
        currentStage = "ready"
        local start = os.clock()
        local scanned, synced
        if earlyScanned then
            earlyScanned = false
            scanned, synced = start, start
        else
            local ok, err = fs.mkdirs(modsRoot)
            if not ok then log.error("cannot create %s: %s", modsRoot, tostring(err)) end
            if loaderPaths.config then fs.mkdirs(loaderPaths.config) end
            R.scan()
            scanned = os.clock()
            R.syncPaks()
            synced = os.clock()
        end
        R.loadAll()
        local okW, worldMod = pcall(require, "api.world")
        if okW and type(worldMod) == "table" and type(worldMod.flushDeferred) == "function" then
            pcall(worldMod.flushDeferred)
        end
        log.info("startup: scan %.1f ms, pak sync %.1f ms, load mods %.1f ms",
            (scanned - start) * 1000, (synced - scanned) * 1000, (os.clock() - synced) * 1000)
    end

    ---------------------------------------------------------------- public API

    -- Built-in features can be switched off in state.json ("features": {"title_menu": false}), also
    -- automatically after two crashes in a row. Unknown/missing means enabled.
    function R.featureEnabled(name)
        return not state or state.featureEnabled(name)
    end

    function R.list()
        local out = {}
        for _, id in ipairs(orderIds) do out[#out + 1] = info(mods[id]) end
        return out
    end

    function R.get(id)
        local m = mods[id]
        return m and info(m) or nil
    end

    function R.setEnabled(id, value)
        local m = mods[id]
        if not m or m.manifestError then return { restartRequired = false }, "unknown or invalid mod" end
        value = value and true or false
        m.enabled = value
        state.setEnabled(id, value)
        state.save()
        if not value then
            if m.hasLua and m.luaRan then m.cleanedLua = true end
            while #m.cleanups > 0 do
                local fn = table.remove(m.cleanups)
                if fn ~= nil then
                    local ok, err = ownership.run(fn)
                    if not ok then
                        m.cleanupFailed = true
                        log.modError(m.id, "cleanup failed: %s", err)
                    end
                end
            end
        end
        if value then
            if m.depFailed then m.loadDone = false; m.error = nil end
            if not m.loadDone then
                loadMod(m)
                if lastTitle and #m.handlers.title > 0 and widgetValid(lastTitle) then
                    for _, fn in ipairs(m.handlers.title) do safe(m, "onTitleScreen", fn, lastTitle) end
                end
            end
        end
        if m.hasPaks or next(m.bootPaks) then R.syncPaks() end
        syncAllInfo()
        notify()
        return { restartRequired = needsRestart(m) }
    end

    function R.getSetting(id, key)
        local m = mods[id]
        if not m then return nil end
        return m.values[key]
    end

    -- opts.silent: do not fire the mod's own onConfigChanged handlers (used by Mod.config.set).
    function R.setSetting(id, key, value, o)
        local m = mods[id]
        if not m or m.manifestError then return false, "unknown mod '" .. tostring(id) .. "'" end
        local def
        for _, d in ipairs(m.settings) do if d.key == key then def = d break end end
        if not def then return false, "unknown setting '" .. tostring(key) .. "'" end
        local ok, v = settingsMod.coerce(def, value)
        if not ok then return false, v end
        if m.values[key] == v then return true end
        m.values[key] = v
        saveConfig(m)
        if not (o and o.silent) then
            for _, fn in ipairs(m.handlers.config) do safe(m, "onConfigChanged", fn, key, v) end
        end
        syncAllInfo()
        notify()
        return true
    end

    function R.restartRequired()
        for _, m in pairs(mods) do
            if needsRestart(m) then return true end
        end
        return false
    end

    function R.onChange(fn)
        if type(fn) == "function" then listeners[#listeners + 1] = fn end
    end

    local function widgetKey(w)
        local addr, name = "?", "?"
        pcall(function() addr = tostring(w:GetAddress()) end)
        pcall(function() name = tostring(w:GetFullName()) end)
        return name .. "@" .. addr
    end

    -- Returns true if handlers were run (false when this widget was already handled).
    function R.fireTitleScreen(widget)
        if widget == nil then return false end
        local key = widgetKey(widget)
        if firedTitles[key] then return false end
        firedTitles[key] = true
        lastTitle = widget
        local gv = gameversion.readTitleWidget(widget)
        if gv then R.setGameVersion(gv, "title") end
        for _, id in ipairs(orderIds) do
            local m = mods[id]
            if m.enabled and m.loadDone and not m.manifestError then
                for _, fn in ipairs(m.handlers.title) do safe(m, "onTitleScreen", fn, widget) end
            end
        end
        syncAllInfo()
        return true
    end

    -- Game version (string "1.0.0") and Steam build id, as far as known.
    function R.gameInfo() return { version = game.version, build = game.build, source = game.source } end

    -- Records the detected game version (persisted in state.json) and re-evaluates mod compatibility.
    function R.setGameVersion(v, source)
        local p = semver.parse(v)
        if not p then return false end
        v = semver.format(p)
        if game.version == v and game.source == (source or game.source) then return true end
        game.version, game.source = v, source or "title"
        if state then
            state.setGame(v, nil)
            if state.dirty then state.save() end
        end
        syncAllInfo()
        notify()
        return true
    end

    -- Number of times the registry finished booting; mostly for diagnostics.
    function R.isBooted() return booted end

    function R.isDebug() return state ~= nil and state.debug == true end

    function R.lastReload() return lastReloadResult end

    local function notifyToast(message, seconds)
        local okT, toast = pcall(require, "api.ui_toast")
        if okT and type(toast) == "table" and type(toast.toast) == "function" then
            pcall(toast.toast, message, seconds or 4)
        end
    end

    -- Safe Ctrl+R Lua/data hot reload:
    --   1. Validates manifests, dependencies, Lua syntax, and JSON data before teardown.
    --   2. Guards against irreversible changes (paks, early-stage mods, failed cleanups, marked state).
    --   3. Runs reverse-order cleanup on ready-stage mods, re-scans, and re-activates.
    function R.reload(_opts)
        if reloading then
            return { ok = false, status = "busy", restartRequired = false, reason = "reload already in progress", errors = {} }
        end
        reloading = true
        local started = os.clock()
        if fs.setLiveListing then fs.setLiveListing(true) end
        local okCall, res = xpcall(function()
            local latestState = stateMod.load(fs, loaderPaths.state, log)
            local validation = reloadMod.validate({
                fs = fs,
                modsRoot = modsRoot,
                pakDir = pakDir,
                state = latestState,
                currentMods = mods,
                bootPaks = initialBootPaks or {},
                apiVersion = apiVersion,
            })
            if not validation.ok then
                if validation.restartRequired then
                    for _, item in ipairs(validation.errors or {}) do
                        if item.id and mods[item.id] then
                            mods[item.id].reloadPendingRestart = true
                        end
                    end
                    syncAllInfo()
                    notify()
                    log.warn("hot reload requires restart: %s", tostring(validation.reason))
                    notifyToast("Reload requires restart: " .. tostring(validation.reason), 5)
                    eventLogger.record("loader", "reloadBlocked", validation.reason)
                else
                    log.error("hot reload rejected: %s", tostring(validation.reason))
                    errortoast.report("Pandemonium", "Reload rejected: " .. tostring(validation.reason))
                    eventLogger.record("loader", "reloadRejected", validation.reason)
                end
                lastReloadResult = {
                    ok = false,
                    status = validation.status,
                    restartRequired = validation.restartRequired,
                    reason = validation.reason,
                    errors = validation.errors,
                    elapsedMs = (os.clock() - started) * 1000,
                }
                return lastReloadResult
            end

            -- Preserve unchanged early-stage mods; tear down ready-stage mods in reverse load order.
            local preservedEarly = {}
            local cleanupErrors = {}
            for i = #orderIds, 1, -1 do
                local id = orderIds[i]
                local m = mods[id]
                if m then
                    if m.enabled and not m.manifestError and (m.loadStage or "ready") == "early" and m.loadDone then
                        preservedEarly[id] = m
                    else
                        m.handlers.config = {}
                        m.handlers.title = {}
                        if m.cleanups and #m.cleanups > 0 then
                            local okDrain, drainErr = ownership.drain(m.cleanups)
                            if not okDrain then
                                m.cleanupFailed = true
                                m.reloadPendingRestart = true
                                log.modError(m.id, "reload cleanup failed (restart required): %s", tostring(drainErr))
                                cleanupErrors[#cleanupErrors + 1] = {
                                    id = m.id,
                                    kind = "cleanup_failed",
                                    message = m.id .. ": " .. tostring(drainErr),
                                }
                            end
                        end
                    end
                end
            end

            if #cleanupErrors > 0 then
                local msgs = {}
                for _, item in ipairs(cleanupErrors) do msgs[#msgs + 1] = item.message end
                local reason = table.concat(msgs, "; ")
                syncAllInfo()
                notify()
                notifyToast("Reload cleanup failed (restart required): " .. reason, 5)
                eventLogger.record("loader", "reloadCleanupFailed", reason)
                lastReloadResult = {
                    ok = false,
                    status = "cleanup_failed",
                    restartRequired = true,
                    reason = reason,
                    errors = cleanupErrors,
                    elapsedMs = (os.clock() - started) * 1000,
                }
                return lastReloadResult
            end

            -- Note: api.lifecycle is a process-wide singleton; ready-stage mods already unsubscribed
            -- their handlers via ownership.drain(m.cleanups) above, while preserved early-stage mods
            -- keep their subscriptions and engine hooks stay registered without churn.

            R.scan()
            for id, earlyMod in pairs(preservedEarly) do
                if mods[id] then
                    mods[id] = earlyMod
                end
            end
            for id, bp in pairs(initialBootPaks or {}) do
                if mods[id] then
                    local copy = {}
                    for k, v in pairs(bp) do copy[k] = v end
                    mods[id].bootPaks = copy
                end
            end

            R.loadAll()

            local okW, worldMod = pcall(require, "api.world")
            if okW and type(worldMod) == "table" and type(worldMod.flushDeferred) == "function" then
                pcall(worldMod.flushDeferred)
            end

            local reloadedIds = {}
            for _, id in ipairs(orderIds) do
                local m = mods[id]
                if m and m.enabled and m.loadDone and not m.manifestError and not preservedEarly[id] then
                    reloadedIds[#reloadedIds + 1] = id
                    if lastTitle and #m.handlers.title > 0 and widgetValid(lastTitle) then
                        for _, fn in ipairs(m.handlers.title) do safe(m, "onTitleScreen", fn, lastTitle) end
                    end
                end
            end

            syncAllInfo()
            notify()

            local elapsedMs = (os.clock() - started) * 1000
            log.info("hot reload: reloaded %d mod(s) in %.1f ms", #reloadedIds, elapsedMs)
            notifyToast(string.format("Reloaded %d mod(s) in %.0f ms", #reloadedIds, elapsedMs), 3)
            eventLogger.record("loader", "reloadComplete", #reloadedIds, elapsedMs)

            lastReloadResult = {
                ok = true,
                status = "reloaded",
                restartRequired = false,
                reloaded = #reloadedIds,
                mods = reloadedIds,
                errors = {},
                elapsedMs = elapsedMs,
            }
            return lastReloadResult
        end, debug.traceback)
        if fs.setLiveListing then fs.setLiveListing(false) end
        reloading = false
        if not okCall then
            log.error("hot reload crashed: %s", tostring(res))
            lastReloadResult = {
                ok = false,
                status = "error",
                restartRequired = true,
                reason = tostring(res),
                errors = { { kind = "internal", message = tostring(res) } },
                elapsedMs = (os.clock() - started) * 1000,
            }
            return lastReloadResult
        end
        return res
    end

    -- Shared data-conflict registry (also handed to mods as api.shared.conflicts).
    function R.conflicts() return conflicts end

    -- Enabled, valid mods only (the claims that count as conflicts).
    local function activePredicate()
        local active = {}
        for _, id in ipairs(orderIds) do
            local mm = mods[id]
            if mm and mm.enabled and not mm.manifestError then active[id] = true end
        end
        return function(id) return active[id] == true end
    end

    -- Structured conflict report for enabled mods (see core.conflicts report()).
    function R.conflictReport() return conflicts.report(activePredicate()) end
    function R.inspectConflict(kind, id) return conflicts.inspect(kind, id, activePredicate()) end

    -- Named mod profiles stored in state.json (see core.profiles).
    local profiles = profilesMod.new({
        state = function() return state end,
        list = function() return R.list() end,
        setEnabled = function(id, value) return R.setEnabled(id, value) end,
        now = function() return os.time() end,
    })
    function R.profiles() return profiles end
    shared.registry = R

    -- Keep ModInfo.warnings up to date when a feature module registers data after load (e.g. at game start).
    conflicts.onChange(function()
        if not state then return end
        syncAllInfo()
        notify()
    end)

    return R
end

local singleton = new()
singleton.new = new
return singleton
