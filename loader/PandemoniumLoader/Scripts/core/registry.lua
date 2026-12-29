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
local nativePlugins = require("core.native_plugins")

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
    local mods = {}          -- id -> record (currently installed/on-disk mods only)
    local orderIds = {}      -- load order
    -- Process-local retained teardown owners (lower(id) -> record). A failed cleanup keeps
    -- its ownership/error/restart barrier even if the mod directory disappears, a same-ID
    -- install returns, or a case-only replacement appears; it is never persisted as a mod.
    local failedOwners = {}
    local state
    local listeners = {}
    local firedTitles = {}
    local lastTitle
    local booted = false
    local earlyScanned = false
    local currentStage = "ready"
    local initialBootPaks = nil -- captured at first scan so Ctrl+R compares against boot-mounted paks
    local reloading = false
    local reloadBlockConfig = false
    local reloadYieldCo = nil -- coroutine of an in-flight reload, for cooperative step slicing
    local lastReloadResult = nil
    local applySetting

    -- Yield only while the cooperative reload coroutine is the one running. Synchronous callers
    -- (Ctrl+R, tests, direct reloadMod.validate) are never affected.
    local function cooperate()
        if reloadYieldCo ~= nil and coroutine.running() == reloadYieldCo then
            coroutine.yield()
        end
    end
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
        if m.cleanupFailed or m.reloadPendingRestart then return true end
        if m.native then
            local d = nativePlugins.describe(m.id, m.native, state and state.isNativeEnabled(m.id) == true,
                m.enabled and not m.manifestError)
            if d and d.restartRequired then return true end
        end
        if #m.pakEntries > 0 or next(m.bootPaks) then
            return not setsEqual(m.bootPaks, desiredSet(m))
        end
        return false
    end

    local function refresh(m)
        if m.manifestError then m.state = "error"; return end
        if m.cleanupFailed then m.state = "pending_restart"
        elseif m.error then m.state = "error"
        elseif needsRestart(m) then m.state = "pending_restart"
        elseif m.enabled then m.state = "loaded"
        else m.state = "disabled" end
    end

    local function refreshAll()
        for _, m in pairs(mods) do refresh(m) end
    end

    local function isActivated(m)
        return type(m) == "table" and m.enabled == true and m.activated == true
            and not m.manifestError and not m.error and ownership.isLive(m, m.activation)
    end

    local function widgetKey(w)
        local addr, name = "?", "?"
        pcall(function() addr = tostring(w:GetAddress()) end)
        pcall(function() name = tostring(w:GetFullName()) end)
        return name .. "@" .. addr
    end

    -- Delivers one title widget to one live activation at most once. The activation carries
    -- its own delivery set, so a fresh activation still replays the current title while a
    -- mid-reload fireTitleScreen followed by reload-end replay cannot duplicate it.
    local function deliverTitle(m, widget)
        if widget == nil or not isActivated(m) then return false end
        local activation = m.activation
        local delivered = activation.titleDelivered
        if type(delivered) ~= "table" then delivered = {}; activation.titleDelivered = delivered end
        local key = widgetKey(widget)
        if delivered[key] then return false end
        delivered[key] = true
        local snapshot = {}
        local handlers = m.handlers and m.handlers.title or {}
        for i = 1, #handlers do snapshot[i] = handlers[i] end
        for _, fn in ipairs(snapshot) do
            if not m.enabled or not m.activated then break end
            safe(m, "onTitleScreen", fn, widget)
        end
        return true
    end

    local function cleanupFailureUnresolved(m)
        return (m.cleanupFailureCount or 0) > (m.cleanupFailureResolved or 0)
    end

    local function cleanupFailurePending(m)
        return (m.cleanupFailureSticky or 0) > 0 or cleanupFailureUnresolved(m)
            or (type(m.failedCleanups) == "table" and #m.failedCleanups > 0)
    end

    local function cleanupFailureReason(m)
        return m.cleanupFailureMessage or m.error or "cleanup failure remains recorded"
    end

    local function ownerKey(id)
        return tostring(id or ""):lower()
    end

    local function retainFailedOwner(m)
        if type(m) ~= "table" or type(m.id) ~= "string" then return end
        failedOwners[ownerKey(m.id)] = m
    end

    local function forgetFailedOwner(m)
        if type(m) ~= "table" or type(m.id) ~= "string" then return end
        local key = ownerKey(m.id)
        if failedOwners[key] == m then failedOwners[key] = nil end
    end

    local function findFailedOwner(id)
        if type(id) ~= "string" then return nil end
        return failedOwners[ownerKey(id)]
    end

    local function validationOwners()
        local known = {}
        for id, m in pairs(mods) do known[id] = m end
        for _, m in pairs(failedOwners) do
            if not known[m.id] then known[m.id] = m end
        end
        return known
    end

    local function reconcileFailedPresence()
        for id, m in pairs(mods) do
            if m.cleanupFailed then
                retainFailedOwner(m)
                local present
                local okDir, dirValue = pcall(fs.dirExists, modsRoot .. id)
                if okDir and type(dirValue) == "boolean" then
                    present = dirValue
                else
                    local okExists, existsValue = pcall(fs.exists, modsRoot .. id .. "/mod.json")
                    present = okExists and existsValue == true
                end
                if not present then
                    mods[id] = nil
                    for i = #orderIds, 1, -1 do
                        if orderIds[i] == id then table.remove(orderIds, i) end
                    end
                end
            end
        end
    end

    local function clearCleanupFailure(m)
        m.cleanupFailed = false
        m.cleanupFailureCount = nil
        m.cleanupFailureResolved = nil
        m.cleanupFailureSticky = nil
        m.cleanupFailureMessage = nil
        m.failedCleanups = nil
        forgetFailedOwner(m)
    end

    local function cleanupFunction(item)
        if type(item) == "table" then return item.fn end
        return item
    end

    local function cleanupRecorded(item)
        if type(item) == "table" then return item.recorded or 0 end
        return 0
    end

    local function hasCleanupFunction(list, fn)
        if type(list) ~= "table" then return false end
        for i = 1, #list do
            local item = list[i]
            if cleanupFunction(item) == fn then return true end
        end
        return false
    end

    local function removeCleanupFunction(list, fn)
        if type(list) ~= "table" then return false end
        local removed = false
        for i = #list, 1, -1 do
            if cleanupFunction(list[i]) == fn then
                table.remove(list, i)
                removed = true
            end
        end
        return removed
    end

    local function hasPendingCleanups(m)
        return (type(m.cleanups) == "table" and #m.cleanups > 0)
            or (type(m.failedCleanups) == "table" and #m.failedCleanups > 0)
    end

    local function runCleanupSet(m)
        -- Plan the original entries present at pass start: live registrations newest
        -- first, then retained retryable failures. Identity is deduplicated across both
        -- queues so a retained lock is never attempted twice in one pass.
        local plan, planned = {}, {}
        local recordedByFn = {}
        if type(m.failedCleanups) == "table" then
            for _, item in ipairs(m.failedCleanups) do
                local fn = cleanupFunction(item)
                if type(fn) == "function" then
                    local recorded = cleanupRecorded(item)
                    if recorded > (recordedByFn[fn] or 0) then recordedByFn[fn] = recorded end
                end
            end
        end
        if type(m.cleanups) == "table" then
            for i = #m.cleanups, 1, -1 do
                local fn = m.cleanups[i]
                if type(fn) == "function" and not planned[fn] then
                    planned[fn] = true
                    plan[#plan + 1] = { fn = fn, recorded = recordedByFn[fn] or 0 }
                end
            end
        end
        if type(m.failedCleanups) == "table" then
            for _, item in ipairs(m.failedCleanups) do
                local fn = cleanupFunction(item)
                if type(fn) == "function" and not planned[fn] then
                    planned[fn] = true
                    plan[#plan + 1] = { fn = fn, recorded = cleanupRecorded(item) }
                end
            end
        end
        local failed, errors = {}, {}
        for _, item in ipairs(plan) do
            local fn = item.fn
            -- A cleanup earlier in this pass may have retired this action through
            -- ownership.removeCleanup; do not run a retired action.
            if hasCleanupFunction(m.cleanups, fn) or hasCleanupFunction(m.failedCleanups, fn) then
                removeCleanupFunction(m.cleanups, fn)
                removeCleanupFunction(m.failedCleanups, fn)
                local retryable = ownership.isRetryable(fn) == true
                local seqBefore = m.cleanupFailureCount or 0
                local ok, err = ownership.run(fn)
                local seqAfter = m.cleanupFailureCount or 0
                local delta = seqAfter - seqBefore
                if delta < 0 then delta = 0 end
                if not ok or delta > 0 then
                    local message = err or m.cleanupFailureMessage or "cleanup recorded failure"
                    errors[#errors + 1] = message
                    m.cleanupFailed = true
                    if retryable then
                        -- Consolidate explicit self-registration and registry failure
                        -- retention into one retry entry for the next pass.
                        removeCleanupFunction(m.cleanups, fn)
                        removeCleanupFunction(m.failedCleanups, fn)
                        failed[#failed + 1] = {
                            fn = fn,
                            recorded = (item.recorded or 0) + delta,
                        }
                    else
                        -- One-shot cleanups are never replayed: their undo may already be
                        -- consumed and a second call could repeat side effects.
                        if delta == 0 then
                            m.cleanupFailureSticky = (m.cleanupFailureSticky or 0) + 1
                        end
                        if not m.cleanupFailureMessage then
                            m.cleanupFailureMessage = tostring(message)
                        end
                        removeCleanupFunction(m.cleanups, fn)
                        removeCleanupFunction(m.failedCleanups, fn)
                    end
                elseif retryable then
                    -- A successful retry resolves failures owned by this retryable
                    -- closure only; any one-shot or external failure stays sticky.
                    local resolved = item.recorded or 0
                    if resolved < 0 then resolved = 0 end
                    local count = m.cleanupFailureCount or 0
                    local already = m.cleanupFailureResolved or 0
                    if resolved > count - already then resolved = count - already end
                    if resolved < 0 then resolved = 0 end
                    if resolved > 0 then
                        m.cleanupFailureResolved = already + resolved
                        local left = (m.cleanupFailureSticky or 0) - resolved
                        m.cleanupFailureSticky = left > 0 and left or 0
                    end
                    removeCleanupFunction(m.cleanups, fn)
                    removeCleanupFunction(m.failedCleanups, fn)
                else
                    removeCleanupFunction(m.cleanups, fn)
                    removeCleanupFunction(m.failedCleanups, fn)
                end
            end
        end
        if #failed > 0 then
            if type(m.failedCleanups) == "table" then
                for _, item in ipairs(m.failedCleanups) do
                    failed[#failed + 1] = item
                end
            end
            m.failedCleanups = failed
        elseif type(m.failedCleanups) == "table" and #m.failedCleanups == 0 then
            m.failedCleanups = nil
        end
        if #errors > 0 then
            return false, table.concat(errors, "; ")
        end
        return true
    end

    -- Run only cleanup entries acquired by the current load attempt (added after boundary),
    -- preserving any earlier cleanup/failed-cleanup queues and the H50 accounting in
    -- runCleanupSet. Used for synchronous failed-entry rollback.
    local function rollbackNewCleanups(m, boundary, oldFailed)
        boundary = boundary or 0
        if type(m.cleanups) ~= "table" or #m.cleanups <= boundary then
            return true
        end
        local all = m.cleanups
        local old = {}
        for i = 1, boundary do old[i] = all[i] end
        local new = {}
        for i = boundary + 1, #all do new[#new + 1] = all[i] end
        m.cleanups = new
        m.failedCleanups = nil
        local ok, err = runCleanupSet(m)
        local remaining = type(m.cleanups) == "table" and m.cleanups or {}
        local merged = {}
        for _, fn in ipairs(old) do merged[#merged + 1] = fn end
        for _, fn in ipairs(remaining) do merged[#merged + 1] = fn end
        m.cleanups = merged
        if type(oldFailed) == "table" and #oldFailed > 0 then
            local combined = {}
            for _, item in ipairs(oldFailed) do combined[#combined + 1] = item end
            if type(m.failedCleanups) == "table" then
                for _, item in ipairs(m.failedCleanups) do combined[#combined + 1] = item end
            end
            m.failedCleanups = combined
        end
        return ok, err
    end

    local function saveConfig(m)
        local encOk, text, jerr = pcall(json.encode, m.values)
        if not encOk then
            local err = "config encode threw: " .. tostring(text)
            log.modError(m.id, "could not encode config.json: %s", err)
            return false, err
        end
        if type(text) ~= "string" then
            local err = "config encode failed: " .. tostring(jerr or "result is not a string")
            log.modError(m.id, "could not encode config.json: %s", err)
            return false, err
        end
        local callOk, ok, werr = pcall(fs.write, m.dir .. "config.json", text .. "\n")
        if not callOk then
            local err = "config write threw: " .. tostring(ok)
            log.modError(m.id, "could not write config.json: %s", err)
            return false, err
        end
        if not ok then
            local detail = werr ~= nil and tostring(werr) or "config write failed"
            log.modError(m.id, "could not write config.json: %s", detail)
            return false, detail
        end
        return true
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
        i.luaCompat = m.luaCompat
        i.native = m.native
        i.nativeEnabled = state and state.isNativeEnabled(m.id) == true or false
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
        for _, m in pairs(mods) do
            if m.cleanupFailed then retainFailedOwner(m) end
        end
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
            -- Keep explicit native metadata available to the panel even when
            -- another manifest field is invalid; Rust native planning blocks
            -- the entry before execution, so this only explains its result.
            local okJson, data = pcall(json.decode, text)
            if okJson and type(data) == "table" and data.nativeEntry ~= nil then
                local native = manifestMod.validateNativeEntry(data.nativeEntry)
                if native then m.native = native end
            end
            return m
        end
        m.name, m.version, m.author, m.description = mf.name, mf.version, mf.author, mf.description
        m.settings, m.dependencies, m.loadAfter = mf.settings, mf.dependencies, mf.loadAfter or {}
        m.luaFile = mf.lua
        m.loadStage = mf.loadStage or "ready"
        m.native = mf.nativeEntry
        m.saveNamespace = mf.saveNamespace
        m.luaCompat = mf.luaCompat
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
            cooperate()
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
            cooperate()
            if mods[id] and not seen[id] then seen[id] = true; orderIds[#orderIds + 1] = id end
        end
        for _, id in ipairs(ids) do
            cooperate()
            if not seen[id] then seen[id] = true; orderIds[#orderIds + 1] = id end
        end
        -- Reconcile process-local failed teardown owners with the filesystem. Restoring the exact
        -- same-ID record keeps its cleanup ownership/errors (including retryable H36 closures).
        -- An absent directory is retained only in failedOwners, so it is not presented as an
        -- installed mod. A case-only replacement is suppressed until restart while the failed
        -- owner barrier remains, so replacement code cannot run or duplicate ownership.
        for _, owner in pairs(failedOwners) do
            local exact = owner.id
            if mods[exact] then
                mods[exact] = owner
            else
                local low, dup = ownerKey(exact), nil
                for _, id in ipairs(orderIds) do
                    if ownerKey(id) == low then dup = id; break end
                end
                if dup then
                    mods[dup] = nil
                    for i = #orderIds, 1, -1 do
                        if orderIds[i] == dup then table.remove(orderIds, i) end
                    end
                end
            end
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
        local activation
        local api = {
            fs = fs,
            -- Read-only getter keeps returning the captured record's cached values.
            getSetting = function(mm, key) return mm.values[key] end,
            -- Facade writes keep their captured record identity plus activation liveness.
            setSetting = function(mm, key, value, o)
                if reloading and reloadBlockConfig then return false, "reload in progress" end
                if mm ~= m or not ownership.isLive(m, activation) or mods[m.id] ~= mm then
                    local why = ownership.inactiveReason(mm, activation)
                    if why == nil then why = "mod '" .. tostring(m.id) .. "' is not active" end
                    return false, why
                end
                return applySetting(mm, key, value, o)
            end,
            isConfigBlocked = function() return reloading and reloadBlockConfig end,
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
        activation = m.activation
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

    local function rollbackFailedEntry(m, cleanupBoundary, oldFailed, priorActivation)
        local activation = m.activation
        if activation ~= nil and activation ~= priorActivation then
            ownership.retire(m, activation)
        end
        m.activated = false
        m.loadDone = true
        m.handlers = m.handlers or { config = {}, title = {} }
        m.handlers.title = {}
        m.handlers.config = {}
        local rbOk, rbErr = rollbackNewCleanups(m, cleanupBoundary, oldFailed)
        if not rbOk then
            m.cleanupFailed = true
            m.reloadPendingRestart = true
            local detail = tostring(rbErr or m.cleanupFailureMessage or "cleanup failed")
            if not m.cleanupFailureMessage then m.cleanupFailureMessage = detail end
            m.rollbackCleanupError = detail
            log.modError(m.id, "entry rollback cleanup failed (restart required): %s", detail)
        end
        return rbOk
    end

    local function loadMod(m)
        if m.cleanupFailed or m.reloadPendingRestart then
            m.error = m.error or "restart required"
            return false
        end
        if m.loadDone then return m.activated == true and not m.error end
        if m.loading then
            m.error = "circular dependency"
            return false
        end
        cooperate()
        m.error = nil
        m.depFailed = false
        m.activated = false
        m.rollbackCleanupError = nil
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
        local cleanupBoundary = type(m.cleanups) == "table" and #m.cleanups or 0
        local oldFailed
        if type(m.failedCleanups) == "table" then
            oldFailed = {}
            for i = 1, #m.failedCleanups do oldFailed[i] = m.failedCleanups[i] end
        end
        local priorActivation = m.activation
        local ok = true
        if m.touchesSave then ensureSaveBackup(m) end
        if m.hasLua then
            local started = os.clock()
            ok = runLua(m)
            local ms = (os.clock() - started) * 1000
            if ms >= 10 then log.mod(m.id, "startup: Lua environment and entry %.1f ms", ms) end
        else
            ownership.activate(m)
        end
        m.loading = false
        if ok then
            if not ownership.isLive(m, m.activation) then ownership.activate(m) end
            m.loadDone = true
            m.activated = true
            m.error = nil
            log.mod(m.id, "loaded (v%s)", tostring(m.version))
            return true
        end
        rollbackFailedEntry(m, cleanupBoundary, oldFailed, priorActivation)
        return false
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
                if loadMod(m) and m.activated then count = count + 1 end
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
            if m.enabled and not m.manifestError and not m.cleanupFailed and not m.reloadPendingRestart then
                loadMod(m)
            end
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
        reconcileFailedPresence()
        local m = mods[id]
        local retainedOnly = false
        if not m then
            local owner = findFailedOwner(id)
            if owner and (mods[owner.id] == nil or mods[owner.id] == owner) then
                m = owner
                retainedOnly = mods[owner.id] ~= owner
            end
        end
        if not m or m.manifestError then return { restartRequired = false }, "unknown or invalid mod" end
        if reloading then return { restartRequired = needsRestart(m) }, "reload in progress" end
        value = value and true or false
        local failureError
        if m.enabled == value then
            if state and state.dirty then
                local sok, serr = state.save()
                if not sok then
                    failureError = "could not save state.json: " .. tostring(serr or "write failed")
                end
            end
            if value == false and m.cleanupFailed and hasPendingCleanups(m) then
                ownership.retire(m, m.activation)
                m.activated = false
                local retryOk, retryErr = runCleanupSet(m)
                if retryOk and cleanupFailurePending(m) then
                    retryOk = false
                    retryErr = cleanupFailureReason(m)
                end
                if retryOk then
                    clearCleanupFailure(m)
                    m.error = nil
                    m.depFailed = false
                    m.loadDone = false
                    m.luaRan = false
                    if not m.reloadBlocked then m.reloadPendingRestart = false end
                else
                    m.cleanupFailed = true
                    m.reloadPendingRestart = true
                    retainFailedOwner(m)
                    local message = tostring(retryErr or cleanupFailureReason(m))
                    m.error = "cleanup failed: " .. message
                    log.modError(m.id, "cleanup retry failed: %s", message)
                    local detail = "cleanup failed: " .. message
                    failureError = failureError and (failureError .. "; " .. detail) or detail
                end
                syncAllInfo()
                notify()
            elseif value == false and m.cleanupFailed then
                local message = tostring(cleanupFailureReason(m))
                m.reloadPendingRestart = true
                retainFailedOwner(m)
                local detail = "cleanup failed: " .. message
                failureError = failureError and (failureError .. "; " .. detail) or detail
                syncAllInfo()
                notify()
            end
            if failureError then return { restartRequired = needsRestart(m) }, failureError end
            return { restartRequired = needsRestart(m) }
        end
        m.enabled = value
        state.setEnabled(id, value)
        local saved, saveErr = state.save()
        if not saved then failureError = "could not save state.json: " .. tostring(saveErr or "write failed") end
        if not value then
            m.handlers.config = {}
            m.handlers.title = {}
            ownership.retire(m, m.activation)
            m.activated = false
            local cleanupOk, cleanupErr = runCleanupSet(m)
            if cleanupOk and cleanupFailurePending(m) then
                cleanupOk = false
                cleanupErr = cleanupFailureReason(m)
            end
            if not cleanupOk then
                m.cleanupFailed = true
                m.reloadPendingRestart = true
                retainFailedOwner(m)
                local message = tostring(cleanupErr or cleanupFailureReason(m))
                m.error = "cleanup failed: " .. message
                log.modError(m.id, "cleanup failed: %s", message)
                local detail = "cleanup failed: " .. message
                failureError = failureError and (failureError .. "; " .. detail) or detail
            else
                clearCleanupFailure(m)
                m.error = nil
                m.depFailed = false
                m.loadDone = false
                m.luaRan = false
                if (m.loadStage or "ready") == "early" then
                    -- Early hooks cannot be re-applied after the early stage; require a restart.
                    m.reloadPendingRestart = true
                    m.reloadBlocked = "early-stage mod was toggled"
                elseif not m.reloadBlocked then
                    m.reloadPendingRestart = false
                end
            end
        else
            if (m.loadStage or "ready") == "early" then
                -- Enabling an early-stage mod at runtime cannot install early hooks safely.
                m.reloadPendingRestart = true
                m.reloadBlocked = "early-stage mod was toggled"
            end
            if m.depFailed then m.loadDone = false; m.error = nil end
            if not retainedOnly and not m.loadDone and not m.cleanupFailed and not m.reloadPendingRestart then
                local loaded = loadMod(m)
                if loaded and isActivated(m) and lastTitle and widgetValid(lastTitle) then
                    deliverTitle(m, lastTitle)
                end
            end
        end
        if m.hasPaks or next(m.bootPaks) then R.syncPaks() end
        syncAllInfo()
        notify()
        if failureError then return { restartRequired = needsRestart(m) }, failureError end
        return { restartRequired = needsRestart(m) }
    end

    function R.setNativeEnabled(id, value)
        local m = mods[id]
        if not m or m.manifestError then return { ok = false, restartRequired = false }, "unknown or invalid mod" end
        if not m.native then return { ok = false, restartRequired = false }, "mod has no nativeEntry metadata" end
        if reloading then return { ok = false, restartRequired = needsRestart(m) }, "reload in progress" end
        value = value and true or false
        local before = state and state.isNativeEnabled(id) == true or false
        if state then state.setNativeEnabled(id, value) end
        local saved, saveErr = false, nil
        if state then saved, saveErr = state.save() end
        if not saved then
            saveErr = saveErr or "state unavailable"
        end
        local described = nativePlugins.describe(id, m.native, value, m.enabled and not m.manifestError)
        m.nativeRestart = described ~= nil and described.restartRequired == true
        syncAllInfo()
        notify()
        if not saved then
            return { ok = false, saved = false, restartRequired = m.nativeRestart },
                "could not save state.json: " .. tostring(saveErr or "write failed")
        end
        return { ok = true, saved = true, restartRequired = m.nativeRestart }
    end

    function R.nativeInfo(id)
        local m = mods[id]
        if not m or not m.native then return nil end
        return nativePlugins.describe(id, m.native, state and state.isNativeEnabled(id) == true,
            m.enabled and not m.manifestError)
    end

    function R.getSetting(id, key)
        local m = mods[id]
        if not m then return nil end
        return m.values[key]
    end

    -- opts.silent: do not fire the mod's own onConfigChanged handlers (used by Mod.config.set).
    applySetting = function(m, key, value, o)
        local def
        for _, d in ipairs(m.settings) do if d.key == key then def = d break end end
        if not def then return false, "unknown setting '" .. tostring(key) .. "'" end
        local ok, v = settingsMod.coerce(def, value)
        if not ok then return false, v end
        local changed = m.values[key] ~= v
        if not changed and not m.configDirty then return true end
        local generation = (m.configGeneration or 0) + 1
        m.configGeneration = generation
        m.values[key] = v
        local saved, saveErr = saveConfig(m)
        if not saved then m.configDirty = true end
        if changed and not (o and o.silent) then
            for _, fn in ipairs(m.handlers.config) do safe(m, "onConfigChanged", fn, key, v) end
        end
        syncAllInfo()
        notify()
        if not saved then
            return false, "could not save config.json: " .. tostring(saveErr or "write failed")
        end
        if m.configGeneration == generation then m.configDirty = false end
        return true
    end

    -- Direct registry/UI writes keep operating on the current record even while disabled.
    function R.setSetting(id, key, value, o)
        if reloading and reloadBlockConfig then return false, "reload in progress" end
        local m = mods[id]
        if not m or m.manifestError then return false, "unknown mod '" .. tostring(id) .. "'" end
        return applySetting(m, key, value, o)
    end

    function R.restartRequired()
        for _, m in pairs(mods) do
            if needsRestart(m) then return true end
        end
        for _, m in pairs(failedOwners) do
            if needsRestart(m) then return true end
        end
        return false
    end

    function R.onChange(fn)
        if type(fn) == "function" then listeners[#listeners + 1] = fn end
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
            if isActivated(m) then deliverTitle(m, widget) end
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

    local function busyReloadResult()
        return { ok = false, status = "busy", restartRequired = false, reason = "reload already in progress", errors = {} }
    end

    local function reloadCrashResult(res, started)
        log.error("hot reload crashed: %s", tostring(res))
        -- A terminal reload error must not leave stale facades live; preserve healthy unchanged
        -- early owners exactly as normal reload teardown does.
        for _, id in ipairs(orderIds) do
            local m = mods[id]
            if m and m.activation and not m.cleanupFailed then
                local healthyEarly = m.enabled and not m.manifestError and (m.loadStage or "ready") == "early"
                    and m.activated and not m.error
                if not healthyEarly then
                    ownership.retire(m, m.activation)
                    m.activated = false
                end
            end
        end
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

    local function pendingDirtyErrors()
        local pendingErrors = {}
        if state and state.dirty then
            pendingErrors[#pendingErrors + 1] = {
                kind = "state", id = "state.json",
                message = "dirty state.json has unsaved changes",
            }
        end
        local dirtyConfigIds = {}
        for id, mm in pairs(mods) do
            if mm.configDirty then dirtyConfigIds[#dirtyConfigIds + 1] = id end
        end
        table.sort(dirtyConfigIds)
        for _, id in ipairs(dirtyConfigIds) do
            pendingErrors[#pendingErrors + 1] = {
                kind = "config", id = id,
                message = "dirty mod '" .. id .. "' config.json has unsaved changes",
            }
        end
        return pendingErrors
    end

    local function rejectDirtyReload(pendingErrors, started)
        local parts = {}
        for _, item in ipairs(pendingErrors) do parts[#parts + 1] = item.message end
        local reason = "unsaved dirty changes must be saved before reload: " .. table.concat(parts, "; ")
        log.error("hot reload rejected: %s", reason)
        errortoast.report("Pandemonium", "Reload rejected: " .. reason)
        eventLogger.record("loader", "reloadRejected", reason)
        lastReloadResult = {
            ok = false,
            status = "unsaved_changes",
            restartRequired = false,
            reason = reason,
            errors = pendingErrors,
            elapsedMs = (os.clock() - started) * 1000,
        }
        return lastReloadResult
    end

    -- Safe Ctrl+R / Mods panel Lua/data hot reload:
    --   1. Validates manifests, dependencies, Lua syntax, and JSON data before teardown.
    --   2. Guards against irreversible changes (paks, early-stage mods, failed cleanups, marked state).
    --   3. Runs reverse-order cleanup on ready-stage mods, re-scans, and re-activates.
    -- When driven by the panel (R.startReload / job.step) the work yields between mods so the
    -- game thread is never held for the whole reload; R.reload() runs the same steps synchronously.
    local function reloadBody(started)
        local okCall, res = xpcall(function()
            local pendingErrors = pendingDirtyErrors()
            if #pendingErrors > 0 then return rejectDirtyReload(pendingErrors, started) end
            reconcileFailedPresence()
            local latestState = stateMod.load(fs, loaderPaths.state, log)
            local validation = reloadMod.validate({
                fs = fs,
                modsRoot = modsRoot,
                pakDir = pakDir,
                state = latestState,
                currentMods = validationOwners(),
                bootPaks = initialBootPaks or {},
                apiVersion = apiVersion,
                cooperate = cooperate,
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
            pendingErrors = pendingDirtyErrors()
            if #pendingErrors > 0 then return rejectDirtyReload(pendingErrors, started) end

            -- Preserve unchanged early-stage mods; tear down ready-stage mods in reverse load order.
            -- A cleanup failure marks only that mod as needing a restart; the remaining mods are
            -- still re-scanned and reloaded so unrelated mods keep working.
            local preservedEarly = {}
            local preservedFailed = {}
            local cleanupErrors = {}
            local cleanupFailedIds = {}
            for i = #orderIds, 1, -1 do
                cooperate()
                local id = orderIds[i]
                local m = mods[id]
                if m then
                    if m.cleanupFailed then
                        preservedFailed[id] = m
                        retainFailedOwner(m)
                    elseif m.enabled and not m.manifestError and (m.loadStage or "ready") == "early"
                        and isActivated(m) then
                        preservedEarly[id] = m
                    else
                        m.handlers.config = {}
                        m.handlers.title = {}
                        ownership.retire(m, m.activation)
                        m.activated = false
                        if (m.cleanups and #m.cleanups > 0)
                            or (m.failedCleanups and #m.failedCleanups > 0) then
                            local okDrain, drainErr = runCleanupSet(m)
                            if not okDrain then
                                m.cleanupFailed = true
                                m.reloadPendingRestart = true
                                retainFailedOwner(m)
                                m.error = "cleanup failed: " .. tostring(drainErr)
                                log.modError(m.id, "reload cleanup failed (restart required): %s", tostring(drainErr))
                                cleanupErrors[#cleanupErrors + 1] = {
                                    id = m.id,
                                    kind = "cleanup_failed",
                                    message = "mod '" .. m.id .. "': cleanup failed: " .. tostring(drainErr),
                                }
                                cleanupFailedIds[#cleanupFailedIds + 1] = m.id
                                preservedFailed[id] = m
                            end
                        end
                    end
                end
            end

            -- Note: api.lifecycle is a process-wide singleton; ready-stage mods already unsubscribed
            -- their handlers via ownership.drain(m.cleanups) above, while preserved early-stage mods
            -- keep their subscriptions and engine hooks stay registered without churn.

            pendingErrors = pendingDirtyErrors()
            if #pendingErrors > 0 then return rejectDirtyReload(pendingErrors, started) end

            R.scan()
            for id, earlyMod in pairs(preservedEarly) do
                if mods[id] then
                    mods[id] = earlyMod
                end
            end
            for id, failedMod in pairs(preservedFailed) do
                if mods[id] then
                    mods[id] = failedMod
                end
            end
            for id, bp in pairs(initialBootPaks or {}) do
                if mods[id] then
                    local copy = {}
                    for k, v in pairs(bp) do copy[k] = v end
                    mods[id].bootPaks = copy
                end
            end

            -- New mods loaded from disk may legitimately write their own config now.
            reloadBlockConfig = false
            R.loadAll()

            local okW, worldMod = pcall(require, "api.world")
            if okW and type(worldMod) == "table" and type(worldMod.flushDeferred) == "function" then
                pcall(worldMod.flushDeferred)
            end

            local reloadedIds = {}
            local activationErrors = {}
            local rollbackCleanupErrors = {}
            for _, id in ipairs(orderIds) do
                cooperate()
                local m = mods[id]
                if m and not preservedEarly[id] and not preservedFailed[id] then
                    if isActivated(m) then
                        reloadedIds[#reloadedIds + 1] = id
                        if lastTitle and widgetValid(lastTitle) then
                            deliverTitle(m, lastTitle)
                        end
                    elseif m.enabled and not m.manifestError and not m.activated and m.error then
                        local kind = m.depFailed and "dependency" or "activation"
                        activationErrors[#activationErrors + 1] = {
                            id = id,
                            kind = kind,
                            message = "mod '" .. id .. "': " .. tostring(m.error),
                        }
                        if m.rollbackCleanupError then
                            rollbackCleanupErrors[#rollbackCleanupErrors + 1] = {
                                id = id,
                                kind = "cleanup_failed",
                                message = "mod '" .. id .. "': cleanup failed during activation rollback: "
                                    .. tostring(m.rollbackCleanupError),
                            }
                        end
                    end
                end
            end
            for _, item in ipairs(rollbackCleanupErrors) do
                cleanupErrors[#cleanupErrors + 1] = item
                cleanupFailedIds[#cleanupFailedIds + 1] = item.id
            end

            syncAllInfo()
            notify()

            local function combinedErrors()
                local all = {}
                for _, item in ipairs(cleanupErrors) do all[#all + 1] = item end
                for _, item in ipairs(activationErrors) do all[#all + 1] = item end
                return all
            end
            local function reasonOf(errors)
                local msgs = {}
                for _, item in ipairs(errors) do msgs[#msgs + 1] = item.message end
                return table.concat(msgs, "; ")
            end

            if #cleanupErrors > 0 then
                local allErrors = combinedErrors()
                local reason = reasonOf(allErrors)
                log.warn("hot reload cleanup failed; reloaded %d other mod(s): %s", #reloadedIds, reason)
                if #activationErrors > 0 then
                    log.error("hot reload activation failed: %s", reasonOf(activationErrors))
                end
                notifyToast("Reload cleanup failed (restart required): " .. reason, 5)
                eventLogger.record("loader", "reloadCleanupFailed", reason)
                lastReloadResult = {
                    ok = false,
                    status = "cleanup_failed",
                    restartRequired = true,
                    reason = reason,
                    errors = allErrors,
                    reloaded = #reloadedIds,
                    mods = reloadedIds,
                    failed = cleanupFailedIds,
                    elapsedMs = (os.clock() - started) * 1000,
                }
                return lastReloadResult
            end

            if #activationErrors > 0 then
                local reason = reasonOf(activationErrors)
                log.error("hot reload activation failed; reloaded %d healthy mod(s): %s", #reloadedIds, reason)
                notifyToast("Reload failed (activation): " .. reason, 5)
                eventLogger.record("loader", "reloadActivationFailed", reason)
                lastReloadResult = {
                    ok = false,
                    status = "activation_failed",
                    restartRequired = false,
                    reason = reason,
                    errors = activationErrors,
                    reloaded = #reloadedIds,
                    mods = reloadedIds,
                    elapsedMs = (os.clock() - started) * 1000,
                }
                return lastReloadResult
            end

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
        if not okCall then return reloadCrashResult(res, started) end
        return res
    end

    local function makeReloadJob()
        local started = os.clock()
        local job = { done = false, result = nil }
        local co = coroutine.create(function() return reloadBody(started) end)
        reloadYieldCo = co
        if fs.setLiveListing then fs.setLiveListing(true) end
        function job.step()
            if job.done then return job.result, true end
            if coroutine.status(co) == "dead" then
                job.done = true
                return job.result, true
            end
            local okResume, res = coroutine.resume(co)
            if not okResume then
                reloadYieldCo = nil
                if fs.setLiveListing then fs.setLiveListing(false) end
                reloading = false
                reloadBlockConfig = false
                job.done = true
                job.result = reloadCrashResult(res, started)
                return job.result, true
            end
            if coroutine.status(co) == "dead" then
                reloadYieldCo = nil
                if fs.setLiveListing then fs.setLiveListing(false) end
                reloading = false
                reloadBlockConfig = false
                job.done = true
                job.result = res
                return job.result, true
            end
            return nil, false
        end
        return job
    end

    function R.isReloading() return reloading end

    -- Starts a sliced reload: each job.step() resumes until the next mod boundary and returns
    -- result, done. Returns nil, busy-result when a reload is already running.
    function R.startReload()
        if reloading then return nil, busyReloadResult() end
        reloading = true
        reloadBlockConfig = true
        return makeReloadJob()
    end

    -- Synchronous hot reload (Ctrl+R, tests): runs the same steps to completion immediately.
    function R.reload(_opts)
        if reloading then return busyReloadResult() end
        local job, busy = R.startReload()
        if not job then return busy end
        local result, done = job.step()
        while not done do
            result, done = job.step()
        end
        return result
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
