-- H59: stale persistence facades (config/storage/data) must not mutate a replacement
-- generation or outlive their activation. Uses real Registry and disposable files under
-- an explicit PNDM.paths.storage redirect.
local Registry = require("core.registry")
local ownership = require("core.ownership")
local json = require("core.json")
local fs = require("core.fs")
local faults = require("fault_fs")
local test, eq = T.test, T.eq
local truthy, falsy, contains = T.truthy, T.falsy, T.contains

local function runReload(reg, mode)
    if mode == "sync" then return reg.reload() end
    local job = assert(reg.startReload(), "startReload must return a job")
    local res, done, steps = nil, false, 0
    repeat
        steps = steps + 1
        res, done = job.step()
    until done or steps > 500
    eq(done, true, "sliced reload did not finish")
    eq(reg.isReloading(), false, "reload state must clear after job completion")
    return res
end

local tmpCounter = 0
local function freshRoot()
    local base = os.getenv("PNDM_TEST_TMP") or os.getenv("PGST_TEST_TMP") or "/tmp/pndm_tests"
    tmpCounter = tmpCounter + 1
    return string.format("%s/h59_%d_%d/", base, os.time(), tmpCounter)
end

local function writeFile(path, data)
    local f = assert(io.open(path, "wb"))
    assert(f:write(data))
    f:close()
    return true
end

local function withEnv(fn)
    local root = freshRoot()
    local mods = root .. "Mods/"
    local pak = root .. "Paks/"
    local cfg = root .. "config/"
    local storage = root .. "storage/"
    -- One shell call per fixture: precreate every directory the tests write into so
    -- the full-suite run does not fork once per fixture file.
    os.execute("mkdir -p '" .. mods .. "Peer' '" .. mods .. "Target' '" .. pak .. "' '"
        .. cfg .. "' '" .. storage .. "Target' '" .. storage .. "Peer' '"
        .. storage .. "sharedA' '" .. storage .. "sharedB'")
    local savedStorage = rawget(PNDM.paths, "storage")
    PNDM.paths.storage = storage
    local env = {
        root = root, mods = mods, pak = pak, cfg = cfg, storage = storage,
        paths = {
            mods = mods, pak = pak, config = cfg, storage = storage,
            state = cfg .. "state.json",
            savebackup = root .. "savebackup/",
            dump = root .. "dump/",
        },
    }
    env.reg = Registry.new({
        modsRoot = mods, pakDir = pak, steamManifest = false, paths = env.paths,
    })
    local ok, err = pcall(fn, env)
    PNDM.paths.storage = savedStorage
    _G.__H59 = nil
    if not ok then error(err, 0) end
end

local function withScheduledDelay(fn)
    local old = rawget(_G, "ExecuteWithDelay")
    local queue = {}
    _G.ExecuteWithDelay = function(ms, callback) queue[#queue + 1] = callback end
    local ok, err = pcall(fn, queue)
    _G.ExecuteWithDelay = old
    if not ok then error(err, 0) end
end

local function writeMod(env, id, manifest, luaCode)
    local mf = { format = 1, id = id, name = id, version = "1.0.0", api = "^1.4", lua = "main.lua" }
    for k, v in pairs(manifest or {}) do mf[k] = v end
    local dir = env.mods .. id .. "/"
    writeFile(dir .. "mod.json", json.encode(mf))
    if luaCode ~= nil then writeFile(dir .. "main.lua", luaCode) end
end

local PEER_MAIN = [[
local H = __H59
H.peer_loads = (H.peer_loads or 0) + 1
local captures = {}
H.peer_captures = captures
Mod.events.on("Target:facades", function(payload)
    captures[payload.gen] = payload
    H.peer_capture_count = (H.peer_capture_count or 0) + 1
end)
]]

local TARGET_SETTINGS = {
    { key = "speed", type = "number", default = 2, min = 0, max = 10, step = 1 },
    { key = "extra", type = "number", default = 3, min = 0, max = 10, step = 1 },
}

local function targetCode(body)
    return [[
local H = __H59
H.target_loads = (H.target_loads or 0) + 1
local facades = {
    gen = H.target_loads,
    config = Mod.config,
    storage = Mod.storage,
    data = Mod.data,
    onConfigChanged = Mod.onConfigChanged,
}
local function announce() Mod.events.emit("facades", facades) end
local function initConfig(key, value)
    local ok, err = Mod.config.set(key, value)
    H.target_init_ok, H.target_init_err = ok, err
    return ok, err
end
]] .. body
end

local function writeTarget(env, body, opts)
    opts = opts or {}
    local manifest = { settings = TARGET_SETTINGS }
    if opts.saveNamespace then manifest.saveNamespace = opts.saveNamespace end
    writeMod(env, "Target", manifest, targetCode(body))
end

local function recordOf(reg, id)
    for i = 1, 120 do
        local name, value = debug.getupvalue(reg.get, i)
        if not name then break end
        if type(value) == "table" and type(value[id]) == "table" and value[id].id == id then
            return value[id]
        end
    end
    error("registry record for " .. tostring(id) .. " not found")
end

local function cleanupCount(rec)
    return type(rec.cleanups) == "table" and #rec.cleanups or 0
end

local function handlerCount(rec)
    return (type(rec.handlers) == "table" and type(rec.handlers.config) == "table")
        and #rec.handlers.config or 0
end

local function expectStale(ok, err, id, what)
    eq(ok, false, what .. " must fail")
    truthy(type(err) == "string" and err ~= "", what .. " must include a reason")
    contains(err, "mod '" .. id .. "' is not active", what .. " reason")
    return err
end

local function expectStaleNil(value, err, id, what)
    eq(value, nil, what .. " must return nil")
    truthy(type(err) == "string" and err ~= "", what .. " must include a reason")
    contains(err, "mod '" .. id .. "' is not active", what .. " reason")
    return err
end

test("h59: stale config facades reject across sync/sliced reload without side effects", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        withEnv(function(env)
            local H = { target_config_events = 0 }
            _G.__H59 = H
            writeMod(env, "Peer", { loadStage = "early" }, PEER_MAIN)
            writeTarget(env, [[
                initConfig("speed", 4)
                announce()
            ]])
            env.reg.bootEarly()
            env.reg.boot()
            local old = H.peer_captures and H.peer_captures[1]
            truthy(old, mode .. ": peer must capture v1 facades")
            eq(env.reg.getSetting("Target", "speed"), 4)
            eq(H.target_init_ok, true)
            local oldRec = recordOf(env.reg, "Target")
            local oldCleanups = cleanupCount(oldRec)

            local changes = 0
            env.reg.onChange(function() changes = changes + 1 end)

            writeTarget(env, [[
                initConfig("speed", 7)
                announce()
            ]])
            local res = runReload(env.reg, mode)
            eq(res.ok, true, tostring(res.reason))
            eq(res.status, "reloaded")
            eq(H.peer_loads, 1, "early healthy peer stays preserved across reload")
            local cur = H.peer_captures and H.peer_captures[2]
            truthy(cur, mode .. ": peer must capture v2 facades")
            local curRec = recordOf(env.reg, "Target")
            truthy(curRec ~= oldRec, "replacement generation has a distinct record")
            eq(env.reg.getSetting("Target", "speed"), 7)
            truthy(env.reg.setSetting("Target", "extra", 6), mode .. ": current UI write")
            H.target_config_events = 0
            changes = 0
            local cfgPath = env.mods .. "Target/config.json"
            local beforeDisk = T.read(cfgPath)
            local beforeGeneration = curRec.configGeneration
            local beforeOldCleanups = cleanupCount(oldRec)
            local beforeCurCleanups = cleanupCount(curRec)
            local beforeCurHandlers = handlerCount(curRec)

            local ok1, err1 = old.config.set("speed", 9)
            local ok2, err2 = old.config.set("extra", 8)
            local ok3, err3 = old.onConfigChanged(function() H.stale_handler = true end)
            expectStale(ok1, err1, "Target", mode .. ": stale config set speed")
            expectStale(ok2, err2, "Target", mode .. ": stale config set extra")
            eq(err1, err2, "stale config failures use one consistent reason")
            eq(ok3, nil, "stale Mod.onConfigChanged returns nil")
            eq(env.reg.getSetting("Target", "speed"), 7, mode .. ": current speed preserved")
            eq(env.reg.getSetting("Target", "extra"), 6, mode .. ": current extra preserved")
            eq(T.read(cfgPath), beforeDisk, mode .. ": stale config attempts preserve bytes")
            eq(changes, 0, mode .. ": stale config attempts do not notify registry listeners")
            eq(H.target_config_events, 0, mode .. ": stale facade does not fire current handlers")
            eq(curRec.configGeneration, beforeGeneration, mode .. ": configGeneration unchanged")
            falsy(curRec.configDirty, mode .. ": configDirty unchanged")
            eq(cleanupCount(oldRec), beforeOldCleanups, mode .. ": old cleanups unchanged")
            eq(cleanupCount(curRec), beforeCurCleanups, mode .. ": current cleanups unchanged")
            eq(handlerCount(curRec), beforeCurHandlers, mode .. ": current handlers unchanged")
            eq(old.config.get("speed"), 4, mode .. ": stale getter returns its cached value")
            eq(cur.config.get("speed"), 7, mode .. ": current getter sees current value")

            -- Rejected validation leaves the live generation usable and does not dirty it.
            local genBefore = curRec.configGeneration
            local vok, verr = cur.config.set("speed", "fast")
            eq(vok, false, mode .. ": invalid live config value rejected")
            truthy(type(verr) == "string" and not verr:find("not active", 1, true))
            eq(env.reg.getSetting("Target", "speed"), 7)
            eq(T.read(cfgPath), beforeDisk)
            eq(curRec.configGeneration, genBefore)
            falsy(curRec.configDirty)
            local sok, serr = cur.config.set("extra", 8)
            eq(sok, true, tostring(serr))
            eq(env.reg.getSetting("Target", "extra"), 8, mode .. ": live silent config write succeeds")
            eq(H.target_config_events, 0, mode .. ": silent current write does not fire own handler")
            eq(changes, 1, mode .. ": current config write notifies listeners")
            local afterLiveDisk = T.read(cfgPath)
            eq(json.decode(afterLiveDisk).extra, 8)
            -- A stale facade still cannot touch the now-updated generation.
            changes = 0
            local sok2, serr2 = old.config.set("speed", 9)
            expectStale(sok2, serr2, "Target", mode .. ": stale set after live write")
            eq(T.read(cfgPath), afterLiveDisk, mode .. ": stale set preserves live-written bytes")
            eq(env.reg.getSetting("Target", "speed"), 7)
            eq(changes, 0, mode .. ": stale set after live write is silent")
        end)
    end
end)

test("h59: stale config facade rejects across disable/re-enable and preserves UI settings while disabled", function()
    withEnv(function(env)
        local H = { target_config_events = 0 }
        _G.__H59 = H
        writeMod(env, "Peer", { loadStage = "early" }, PEER_MAIN)
        writeTarget(env, [[
            initConfig("speed", 4)
            announce()
        ]])
        env.reg.bootEarly()
        env.reg.boot()
        local oldRec = recordOf(env.reg, "Target")
        local old = assert(H.peer_captures and H.peer_captures[1], "v1 capture")
        local cfgPath = env.mods .. "Target/config.json"
        local changes = 0
        env.reg.onChange(function() changes = changes + 1 end)

        local res = env.reg.setEnabled("Target", false)
        eq(res.restartRequired, false)
        eq(recordOf(env.reg, "Target"), oldRec, "disable keeps the same mod record")
        changes = 0
        local beforeDisk = T.read(cfgPath)
        for _, key in ipairs({ "speed", "extra" }) do
            local ok, err = old.config.set(key, 9)
            expectStale(ok, err, "Target", "disabled stale config " .. key)
        end
        eq(T.read(cfgPath), beforeDisk, "disabled stale attempts preserve bytes")
        eq(changes, 0, "disabled stale attempts do not notify")
        eq(env.reg.getSetting("Target", "speed"), 4)

        -- UI settings while disabled are still allowed and persist.
        local uiOk, uiErr = env.reg.setSetting("Target", "extra", 5)
        truthy(uiOk, tostring(uiErr))
        eq(changes, 1)
        eq(json.decode(T.read(cfgPath)).extra, 5)
        eq(env.reg.getSetting("Target", "extra"), 5)

        writeTarget(env, [[
            initConfig("speed", 7)
            announce()
        ]])
        local en = env.reg.setEnabled("Target", true)
        eq(en.restartRequired, false)
        eq(env.reg.get("Target").state, "loaded")
        eq(recordOf(env.reg, "Target"), oldRec, "re-enable still reuses the same record")
        local fresh = assert(H.peer_captures and H.peer_captures[2], "re-enable capture")
        eq(env.reg.getSetting("Target", "speed"), 7)
        eq(env.reg.getSetting("Target", "extra"), 5, "disabled UI edit carried into re-enabled record")
        beforeDisk = T.read(cfgPath)
        changes = 0
        local ok, err = old.config.set("speed", 9)
        expectStale(ok, err, "Target", "re-enabled stale config")
        eq(T.read(cfgPath), beforeDisk, "re-enabled stale attempt preserves bytes")
        eq(changes, 0, "re-enabled stale attempt does not notify")
        local ok2, err2 = fresh.config.set("speed", 8)
        eq(ok2, true, tostring(err2))
        eq(env.reg.getSetting("Target", "speed"), 8, "fresh generation writes after re-enable")

        -- Same-record failed enable: capture facades before entry failure; old generations stay stale.
        writeTarget(env, [[
            announce()
            error("h59 failed enable boom")
        ]])
        local off = env.reg.setEnabled("Target", false)
        eq(off.restartRequired, false)
        local failEnable = env.reg.setEnabled("Target", true)
        eq(failEnable.restartRequired, false)
        eq(env.reg.get("Target").state, "error")
        contains(env.reg.get("Target").error, "h59 failed enable boom")
        local failed = assert(H.peer_captures and H.peer_captures[3], "failed entry capture")
        beforeDisk = T.read(cfgPath)
        local failRec = recordOf(env.reg, "Target")
        local failCleanups = cleanupCount(failRec)
        changes = 0
        for label, facade in ipairs({ old, fresh, failed }) do
            local fok, ferr = facade.config.set("extra", 9)
            expectStale(fok, ferr, "Target", "same-record failed facade " .. label)
        end
        eq(T.read(cfgPath), beforeDisk, "failed-entry stale attempts preserve bytes")
        eq(changes, 0, "failed-entry stale attempts do not notify")
        eq(cleanupCount(failRec), failCleanups, "failed-entry stale attempts add no cleanup")

        -- Repair the same record and verify only the repaired generation writes.
        eq(env.reg.setEnabled("Target", false).restartRequired, false)
        writeTarget(env, [[
            initConfig("speed", 7)
            announce()
        ]])
        local repair = env.reg.setEnabled("Target", true)
        eq(repair.restartRequired, false)
        eq(env.reg.get("Target").state, "loaded")
        local repaired = assert(H.peer_captures and H.peer_captures[4], "repaired capture")
        local r1, e1 = failed.config.set("speed", 9)
        expectStale(r1, e1, "Target", "failed generation after repair")
        local r2, e2 = old.config.set("speed", 9)
        expectStale(r2, e2, "Target", "v1 generation after repair")
        local r3, e3 = repaired.config.set("extra", 8)
        eq(r3, true, tostring(e3))
        eq(env.reg.getSetting("Target", "extra"), 8, "repaired generation writes")
    end)
end)

test("h59: stale storage facade rejects sync/sliced reload writes, deletes and opens for closed/open replacements", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        for _, replacement in ipairs({ "closed", "open" }) do
            withEnv(function(env)
                local H = {}
                _G.__H59 = H
                writeMod(env, "Peer", { loadStage = "early" }, PEER_MAIN)
                writeTarget(env, [[
                    local handle = assert(Mod.storage.open({ name = "slot", version = 1, defaults = { base = 0 } }))
                    facades.handle = handle
                    facades.path = handle:path()
                    assert(handle:set("base", 1))
                    assert(handle:set("keep", "v1"))
                    assert(handle:save())
                    announce()
                ]])
                env.reg.bootEarly()
                env.reg.boot()
                local old = assert(H.peer_captures and H.peer_captures[1], "v1 capture")
                local oldRec = recordOf(env.reg, "Target")
                local oldPath = old.path
                truthy(oldPath:find(env.storage, 1, true) == 1, "storage path uses explicit redirect")
                eq(json.decode(T.read(oldPath)).data.base, 1)
                local sibling = env.storage .. "Target/sibling.txt"
                writeFile(sibling, "unrelated-storage-bytes")
                local oldHandle = old.handle

                local replacementBody
                if replacement == "closed" then
                    replacementBody = [[
                        local handle = assert(Mod.storage.open({ name = "slot", version = 1 }))
                        local before = handle:get("base")
                        local keep = handle:get("keep")
                        handle:set("base", 2)
                        handle:set("replacement", "v2")
                        local ok, err = handle:save()
                        local closeOk, closeErr = handle:close()
                        H.replacement_saved = { before = before, keep = keep, ok = ok, err = err, closed = closeOk, closeErr = closeErr }
                        announce()
                    ]]
                else
                    replacementBody = [[
                        local handle = assert(Mod.storage.open({ name = "slot", version = 1 }))
                        H.replacement_saved = { before = handle:get("base"), keep = handle:get("keep") }
                        handle:set("base", 2)
                        handle:set("replacement", "v2")
                        local ok, err = handle:save()
                        H.replacement_saved.ok, H.replacement_saved.err = ok, err
                        facades.replacement_handle = handle
                        announce()
                    ]]
                end
                writeTarget(env, replacementBody)
                local res = runReload(env.reg, mode)
                eq(res.ok, true, tostring(res.reason))
                eq(H.peer_loads, 1)
                local cur = assert(H.peer_captures and H.peer_captures[2], "v2 capture")
                eq(H.replacement_saved.ok, true, tostring(H.replacement_saved.err))
                eq(H.replacement_saved.before, 1)
                eq(H.replacement_saved.keep, "v1")
                local curRec = recordOf(env.reg, "Target")
                local oldCleanups = cleanupCount(oldRec)
                local curCleanups = cleanupCount(curRec)
                local beforeDisk = T.read(oldPath)
                local beforeSibling = T.read(sibling)
                local dir = oldPath:match("^(.*)/[^/]*$") .. "/"
                local entriesBefore = #fs.listFiles(dir)

                -- Closed old handle already rejects writes with its closed reason and clean flush is a no-op.
                local wok, werr = oldHandle:set("base", 9)
                eq(wok, false, mode .. "/" .. replacement .. ": closed handle set rejected")
                contains(tostring(werr), "closed")
                eq(oldHandle:get("base", "dflt"), "dflt", "closed handle read returns default")
                eq(oldHandle:has("base"), false)
                eq(oldHandle:all().base, nil)
                local fok, ferr = oldHandle:save()
                eq(fok, true, tostring(ferr))
                eq(oldHandle:flush(), true)
                eq(oldHandle:isOpen(), false)
                eq(T.read(oldPath), beforeDisk, "closed no-op flush leaves bytes untouched")

                -- Stale factory open/delete must fail with the consistent reason and no cleanup registration.
                local staleOpen, staleOpenErr = old.storage.open({
                    name = "stale_store", version = 1, defaults = { x = 1 },
                })
                local errOpen = expectStaleNil(staleOpen, staleOpenErr, "Target", mode .. "/" .. replacement .. ": stale open new")
                local staleSlot, staleSlotErr = old.storage.open({ name = "slot", version = 1 })
                local errSlot = expectStaleNil(staleSlot, staleSlotErr, "Target", mode .. "/" .. replacement .. ": stale open existing")
                local staleMigrate, staleMigrateErr = old.storage.open({
                    name = "slot", version = 2,
                    migrations = { [2] = function(d) d.migrated = true end },
                })
                local errMigrate = expectStaleNil(staleMigrate, staleMigrateErr, "Target",
                    mode .. "/" .. replacement .. ": stale open migration")
                local del, delErr = old.storage.delete("slot")
                local errDel = expectStaleNil(del, delErr, "Target", mode .. "/" .. replacement .. ": stale delete slot")
                local del2, delErr2 = old.storage.delete("missing")
                expectStaleNil(del2, delErr2, "Target", mode .. "/" .. replacement .. ": stale delete missing")
                eq(errOpen, errSlot, "stale storage open reasons are consistent")
                eq(errOpen, errMigrate, "stale storage migration open reasons are consistent")
                eq(errOpen, errDel, "stale storage open/delete reasons are consistent")

                eq(T.read(oldPath), beforeDisk, mode .. "/" .. replacement .. ": stale attempts preserve slot bytes")
                truthy(fs.exists(oldPath), mode .. "/" .. replacement .. ": stale delete must not remove slot")
                falsy(fs.exists(env.storage .. "Target/stale_store.json"), "stale open must not create a new store")
                eq(T.read(sibling), beforeSibling, "unrelated storage sibling preserved")
                eq(#fs.listFiles(dir), entriesBefore, "storage directory entries unchanged")
                eq(cleanupCount(oldRec), oldCleanups, "stale factory/manipulation adds no old-record cleanup")
                eq(cleanupCount(curRec), curCleanups, "stale factory adds no current cleanup")
                eq(old.storage.namespace(), "Target", "stale namespace() returns captured namespace")
                local listed = old.storage.list()
                truthy(#listed >= 1 and listed[1] == "slot", "stale list() remains read-only listing")

                -- Current generation still works; close any open replacement and verify persisted bytes.
                local native, nativeErr = cur.storage.open({ name = "slot", version = 1 })
                truthy(native, tostring(nativeErr))
                eq(native:get("base"), 2)
                eq(native:get("replacement"), "v2")
                eq(native:set("base", 3), true)
                eq(native:close(), true)
                if cur.replacement_handle then
                    eq(cur.replacement_handle:get("base"), 2, "open replacement cached value unchanged by stale attempts")
                    eq(cur.replacement_handle:close(), true)
                end
                eq(json.decode(T.read(oldPath)).data.base, 3, "current storage write persisted")
                eq(T.read(sibling), beforeSibling)
            end)
        end
    end
end)

test("h59: stale storage handle and factory reject pending cleanup failure while registry retry survives", function()
    withEnv(function(env)
        local H = {}
        _G.__H59 = H
        writeMod(env, "Peer", { loadStage = "early" }, PEER_MAIN)
        writeTarget(env, [[
            local handle = assert(Mod.storage.open({ name = "slot", version = 1, autoSave = false }))
            facades.handle = handle
            facades.path = handle:path()
            assert(handle:set("base", 1))
            assert(handle:save())
            assert(handle:set("pending", 2))
            announce()
        ]])
        env.reg.bootEarly()
        env.reg.boot()
        local old = assert(H.peer_captures and H.peer_captures[1], "v1 capture")
        local oldHandle = old.handle
        local path = old.path
        local before = T.read(path)
        local oldRec = recordOf(env.reg, "Target")

        writeTarget(env, [[
            local handle = assert(Mod.storage.open({ name = "slot", version = 1 }))
            H.replacement_opened = true
            handle:set("replacement", "v2")
            handle:save()
            handle:close()
            announce()
        ]])
        local res
        faults.with({
            open = faults.open(path .. ".tmp", "wb", "close-error", {
                message = "injected H59 storage cleanup failure",
            }),
        }, function()
            res = runReload(env.reg, "sliced")
        end)
        eq(res.ok, false)
        eq(res.status, "cleanup_failed")
        eq(res.restartRequired, true)
        contains(tostring(res.reason), "injected H59 storage cleanup failure")
        eq(H.replacement_opened, nil, "failed cleanup blocks replacement activation")
        eq(T.read(path), before, "failed cleanup preserves disk bytes")
        eq(oldHandle:get("pending"), 2, "cached pending value retained")
        local oldCleanups = cleanupCount(recordOf(env.reg, "Target"))
        -- Stale handle still open/dirty must reject every mutation without writing.
        local sok, serr = oldHandle:set("after", 3)
        expectStale(sok, serr, "Target", "pending stale handle set")
        local saveOk, saveErr = oldHandle:save()
        expectStale(saveOk, saveErr, "Target", "pending stale handle save")
        local reloadOk, reloadErr = oldHandle:reload()
        expectStale(reloadOk, reloadErr, "Target", "pending stale handle reload")
        local closeOk, closeErr = oldHandle:close()
        expectStale(closeOk, closeErr, "Target", "pending stale handle close")
        eq(T.read(path), before, "stale handle attempts preserve pending disk bytes")
        local staleOpen, staleOpenErr = old.storage.open({ name = "other", version = 1 })
        expectStaleNil(staleOpen, staleOpenErr, "Target", "pending stale factory open")
        local staleDel, staleDelErr = old.storage.delete("slot")
        expectStaleNil(staleDel, staleDelErr, "Target", "pending stale factory delete")
        eq(T.read(path), before)
        eq(fs.exists(env.storage .. "Target/other.json"), false)
        eq(cleanupCount(recordOf(env.reg, "Target")), oldCleanups, "pending stale attempts add no cleanup")
        eq(recordOf(env.reg, "Target").state, "pending_restart")

        -- Registry retry (same-state disable) still flushes the retained pending mutation.
        local rok, rerr2 = env.reg.setEnabled("Target", false)
        truthy(rok, tostring(rerr2))
        eq(rerr2, nil)
        eq(env.reg.get("Target").state, "disabled")
        local disk = json.decode(T.read(path))
        eq(disk.data.base, 1)
        eq(disk.data.pending, 2, "registry retry flushes pending storage mutation")
        eq(disk.data.after, nil, "stale pending set did not mutate pending data")
        local closedOk, closedErr = oldHandle:set("after", 3)
        eq(closedOk, false)
        contains(tostring(closedErr), "closed")
        local noop = oldHandle:save()
        eq(noop, true, "closed clean save remains a no-op")
        eq(json.decode(T.read(path)).data.pending, 2)
    end)
end)

test("h59: stale facade respects namespace change A to B while healthy peer keeps using A", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        withEnv(function(env)
            local H = { peer_shared_read = nil }
            _G.__H59 = H
            -- Early peer shares namespace A, captures target facades, and exercises intentional
            -- same-namespace sharing while both generations are live.
            local peerExtra = [[
-- Peer itself writes a store in shared namespace A at early boot.
local own = assert(Mod.storage.open({ name = "peer", version = 1 }))
assert(own:set("owner", "peerA"))
assert(own:save())
own:close()
H.peer_storage = Mod.storage
H.peer_config = Mod.config
H.peer_data = Mod.data
]]
            local peerMain = PEER_MAIN .. peerExtra
            -- Split namespace A behavior: peer's capture of gen 1 also opens target's shared store.
            peerMain = peerMain:gsub(
                'captures%[payload%.gen%] = payload',
                [[captures[payload.gen] = payload
    if payload.gen == 1 then
        local shared = assert(Mod.storage.open({ name = "slot", version = 1 }))
        H.peer_shared_read = shared:get("base")
        assert(shared:set("sharedByPeer", "yes"))
        assert(shared:save())
        shared:close()
    end]]
            )
            writeMod(env, "Peer", { loadStage = "early", saveNamespace = "sharedA" }, peerMain)
            writeTarget(env, [[
                local handle = assert(Mod.storage.open({ name = "slot", version = 1 }))
                facades.handle = handle
                facades.path = handle:path()
                assert(handle:set("base", 1))
                assert(handle:save())
                announce()
            ]], { saveNamespace = "sharedA" })
            env.reg.bootEarly()
            env.reg.boot()
            local old = assert(H.peer_captures and H.peer_captures[1], "v1 capture")
            eq(H.peer_shared_read, 1, "healthy peer shared namespace A reads target store")
            local nsA = env.storage .. "sharedA/"
            local nsB = env.storage .. "sharedB/"
            local slotA = nsA .. "slot.json"
            local peerA = nsA .. "peer.json"
            truthy(fs.exists(slotA))
            truthy(fs.exists(peerA))
            local slotADisk = json.decode(T.read(slotA))
            eq(slotADisk.data.sharedByPeer, "yes", "intentional sharing writes shared store")
            eq(slotADisk.data.base, 1)
            local slotABefore = T.read(slotA)
            local peerABefore = T.read(peerA)
            local oldPath = old.path
            eq(oldPath, slotA)
            local oldRec = recordOf(env.reg, "Target")

            -- Target moves to namespace B; healthy early peer remains in A.
            writeTarget(env, [[
                local handle = assert(Mod.storage.open({ name = "slot", version = 1 }))
                facades.handle = handle
                facades.path = handle:path()
                H.nsB_read = handle:get("base")
                assert(handle:set("base", 2))
                assert(handle:set("owner", "targetB"))
                assert(handle:save())
                handle:close()
                announce()
            ]], { saveNamespace = "sharedB" })
            local res = runReload(env.reg, mode)
            eq(res.ok, true, tostring(res.reason))
            eq(H.peer_loads, 1, "peer remains early-preserved")
            local cur = assert(H.peer_captures and H.peer_captures[2], "v2 capture")
            eq(H.nsB_read, nil, "new namespace B starts with a fresh store")
            local slotB = nsB .. "slot.json"
            truthy(fs.exists(slotB))
            eq(cur.storage.namespace(), "sharedB")
            eq(json.decode(T.read(slotB)).data.base, 2)
            eq(T.read(slotA), slotABefore, "old namespace A file stays untouched after reload")
            eq(T.read(peerA), peerABefore, "peer namespace A file stays untouched after reload")
            local slotBBefore = T.read(slotB)
            local curRec = recordOf(env.reg, "Target")
            local curCleanups = cleanupCount(curRec)
            local oldCleanups = cleanupCount(oldRec)

            -- Old stale facade (captured namespace A) must reject all mutations.
            local openNew, openNewErr = old.storage.open({ name = "staleA", version = 1 })
            local e1 = expectStaleNil(openNew, openNewErr, "Target", mode .. ": stale nsA open new")
            local openSlot, openSlotErr = old.storage.open({ name = "slot", version = 1 })
            local e2 = expectStaleNil(openSlot, openSlotErr, "Target", mode .. ": stale nsA open slot")
            local delSlot, delSlotErr = old.storage.delete("slot")
            local e3 = expectStaleNil(delSlot, delSlotErr, "Target", mode .. ": stale nsA delete old slot")
            local delPeer, delPeerErr = old.storage.delete("peer")
            local e4 = expectStaleNil(delPeer, delPeerErr, "Target", mode .. ": stale nsA delete peer store")
            local oldHandle = old.handle
            local setOk, setErr = oldHandle:set("base", 9)
            eq(setOk, false)
            contains(tostring(setErr), "closed")
            eq(e1, e2, "stale namespace open reasons consistent")
            eq(e1, e3, "stale namespace delete reasons consistent")
            eq(e1, e4, "stale namespace peer delete reasons consistent")
            eq(old.storage.namespace(), "sharedA", "stale namespace() reports captured A")
            local staleList = old.storage.list()
            eq(#staleList, 2, "stale list() lists captured namespace files read-only")
            eq(staleList[1], "peer")
            eq(staleList[2], "slot")
            eq(T.read(slotA), slotABefore, "stale facade cannot modify old namespace A slot")
            eq(T.read(peerA), peerABefore, "stale facade cannot delete/modify peer namespace A file")
            eq(T.read(slotB), slotBBefore, "stale facade cannot modify new namespace B slot")
            falsy(fs.exists(nsA .. "staleA.json"), "stale open did not create file in A")
            falsy(fs.exists(nsB .. "staleA.json"), "stale open did not create file in B")
            eq(cleanupCount(oldRec), oldCleanups, "stale nsA attempts add no old cleanup")
            eq(cleanupCount(curRec), curCleanups, "stale nsA attempts add no current cleanup")

            -- Healthy peer still using A keeps working through its own live facade.
            local peerStore = assert(H.peer_storage.open({ name = "peer", version = 1 }))
            eq(peerStore:get("owner"), "peerA")
            truthy(peerStore:set("owner", "peerA2"))
            truthy(peerStore:close())
            eq(json.decode(T.read(peerA)).data.owner, "peerA2")
            eq(T.read(slotA), slotABefore, "peer still sees untouched shared A slot")
            local liveSlot = assert(H.peer_storage.open({ name = "slot", version = 1 }))
            eq(liveSlot:get("base"), 1)
            truthy(liveSlot:close())

            -- Current generation B still works and persists.
            local bcur = assert(cur.storage.open({ name = "slot", version = 1 }))
            eq(bcur:get("base"), 2)
            truthy(bcur:set("base", 3))
            truthy(bcur:close())
            eq(json.decode(T.read(slotB)).data.base, 3)
            eq(T.read(slotA), slotABefore)
        end)
    end
end)

test("h59: stale Mod.data rejects mutations after reload, disable/repair, failed entry and failed flush while reads stay cached", function()
    withEnv(function(env)
        local H = {}
        _G.__H59 = H
        writeMod(env, "Peer", { loadStage = "early" }, PEER_MAIN)
        writeTarget(env, [[
            assert(Mod.data.set("base", 1))
            assert(Mod.data.flush())
            announce()
        ]])
        env.reg.bootEarly()
        env.reg.boot()
        local oldRec = recordOf(env.reg, "Target")
        local old = assert(H.peer_captures and H.peer_captures[1], "v1 capture")
        local oldData = old.data
        local dataPath = env.mods .. "Target/data.json"
        eq(json.decode(T.read(dataPath)).base, 1)
        eq(oldData.get("base"), 1)

        -- Reload to v2 with different data.
        writeTarget(env, [[
            assert(Mod.data.set("base", 2))
            assert(Mod.data.flush())
            announce()
        ]])
        local res = runReload(env.reg, "sync")
        eq(res.ok, true, tostring(res.reason))
        local cur = assert(H.peer_captures and H.peer_captures[2], "v2 capture")
        local curRec = recordOf(env.reg, "Target")
        local beforeDisk = T.read(dataPath)
        local oldCleanups = cleanupCount(curRec)
        local setOk, setErr = oldData.set("base", 9)
        expectStale(setOk, setErr, "Target", "stale Mod.data.set after reload")
        local clearOk, clearErr = oldData.clear()
        expectStale(clearOk, clearErr, "Target", "stale Mod.data.clear after reload")
        local delOk, delErr = oldData.delete("base")
        expectStale(delOk, delErr, "Target", "stale Mod.data.delete after reload")
        eq(setErr, clearErr, "stale Mod.data reasons consistent")
        eq(setErr, delErr, "stale Mod.data delete reason consistent")
        eq(oldData.get("base"), 1, "stale Mod.data getter returns cached v1 value")
        local allOld = oldData.all()
        eq(allOld.base, 1, "stale Mod.data all() cached")
        eq(oldData.flush(), true, "clean retired Mod.data flush is a no-op true")
        eq(T.read(dataPath), beforeDisk, "stale Mod.data attempts preserve bytes")
        eq(cleanupCount(curRec), oldCleanups, "stale Mod.data adds no cleanup")
        eq(cur.data.get("base"), 2, "current Mod.data unaffected")
        local okCur, errCur = cur.data.set("base", 3)
        eq(okCur, true, tostring(errCur))
        eq(cur.data.flush(), true)
        eq(json.decode(T.read(dataPath)).base, 3)

        -- Disable and re-enable same record: old v1 facade remains stale.
        writeTarget(env, [[
            assert(Mod.data.set("base", 4))
            assert(Mod.data.flush())
            announce()
        ]])
        eq(env.reg.setEnabled("Target", false).restartRequired, false)
        beforeDisk = T.read(dataPath)
        local dset, derr = oldData.set("base", 9)
        expectStale(dset, derr, "Target", "stale data while disabled")
        eq(T.read(dataPath), beforeDisk)
        eq(env.reg.setEnabled("Target", true).restartRequired, false)
        local fresh = assert(H.peer_captures and H.peer_captures[3], "re-enable capture")
        beforeDisk = T.read(dataPath)
        dset, derr = oldData.set("base", 9)
        expectStale(dset, derr, "Target", "stale data after re-enable")
        eq(T.read(dataPath), beforeDisk)
        truthy(fresh.data.set("base", 5))
        truthy(fresh.data.flush())
        eq(json.decode(T.read(dataPath)).base, 5)

        -- Failed entry writes data and announces facades before throwing; rollback flushes it,
        -- and the failed facade cannot mutate after failure/repair.
        writeTarget(env, [[
            announce()
            assert(Mod.data.set("base", 6))
            assert(Mod.data.set("failed", true))
            error("h59 data entry boom")
        ]])
        local failRes = runReload(env.reg, "sliced")
        eq(failRes.ok, false)
        eq(failRes.status, "activation_failed")
        local failed = assert(H.peer_captures and H.peer_captures[4], "failed entry capture")
        local failedDisk = T.read(dataPath)
        eq(json.decode(failedDisk).base, 6, "failed entry rollback flushed data")
        local fset, ferr = failed.data.set("base", 9)
        expectStale(fset, ferr, "Target", "failed entry stale data set")
        eq(failed.data.get("base"), 6, "failed facade cached read")
        eq(T.read(dataPath), failedDisk, "failed-entry stale data preserves bytes")
        local oldSet, oldErr = old.data.set("base", 9)
        expectStale(oldSet, oldErr, "Target", "healthy v1 stale data after failed entry")
        eq(T.read(dataPath), failedDisk)

        -- Pending owner recovery: failed data cleanup flush keeps handle dirty but stale
        -- mutation must reject and not overwrite the pending value or disk; retry still works.
        withScheduledDelay(function()
            writeTarget(env, [[
                assert(Mod.data.set("base", 7))
                assert(Mod.data.set("pending", 11))
                announce()
            ]])
            local loadV5 = env.reg.reload()
            eq(loadV5.ok, true, tostring(loadV5.reason))
            local pendingFacade = assert(H.peer_captures and H.peer_captures[5], "pending capture")
            local afterRepairDisk = T.read(dataPath)
            local failedSet, failedErr = failed.data.set("base", 9)
            expectStale(failedSet, failedErr, "Target", "failed entry stale data after repair")
            eq(T.read(dataPath), afterRepairDisk, "failed-entry stale data preserves repaired bytes")
            local oldSet2, oldErr2 = old.data.set("base", 9)
            expectStale(oldSet2, oldErr2, "Target", "v1 stale data after repair")
            eq(T.read(dataPath), afterRepairDisk)
            local pendingHandle = pendingFacade.data
            local pendingDisk = T.read(dataPath)
            eq(json.decode(pendingDisk).base, 6, "debounced v5 write still pending before reload")
            local retryRes
            faults.with({
                open = faults.open(dataPath .. ".tmp", "wb", "close-error", {
                    message = "injected H59 data cleanup flush failure",
                }),
            }, function()
                retryRes = env.reg.reload()
            end)
            eq(retryRes.ok, false)
            eq(retryRes.status, "cleanup_failed")
            eq(retryRes.restartRequired, true)
            contains(tostring(retryRes.reason), "injected H59 data cleanup flush failure")
            local pset, perr = pendingHandle.set("pending", 99)
            expectStale(pset, perr, "Target", "pending stale Mod.data set")
            local pclear, pcerr = pendingHandle.clear()
            expectStale(pclear, pcerr, "Target", "pending stale Mod.data clear")
            local pflush, pferr = pendingHandle.flush()
            expectStale(pflush, pferr, "Target", "pending stale Mod.data flush")
            eq(pendingHandle.get("pending"), 11, "pending stale cached read retained")
            eq(T.read(dataPath), pendingDisk, "pending stale Mod.data preserves disk bytes")
            local retryOk, retryErr = env.reg.setEnabled("Target", false)
            truthy(retryOk, tostring(retryErr))
            eq(retryErr, nil)
            local finalDisk = json.decode(T.read(dataPath))
            eq(finalDisk.base, 7)
            eq(finalDisk.pending, 11, "pending owner retry flushed original value")
            eq(pendingHandle.flush(), true, "retired clean flush stays no-op true")
        end)
    end)
end)

test("h59: preserved early owner persistence facades stay live across reload", function()
    withEnv(function(env)
        local H = {}
        _G.__H59 = H
        writeMod(env, "Peer", {
            loadStage = "early",
            settings = { { key = "peerFlag", type = "number", default = 1, min = 0, max = 9, step = 1 } },
        }, PEER_MAIN .. [[
H.peer_facades = { config = Mod.config, storage = Mod.storage, data = Mod.data, mod = Mod }
if H.peer_loads == 1 then
    assert(Mod.config.set("peerFlag", 2))
    assert(Mod.data.set("peerBase", 1))
    assert(Mod.data.flush())
    local ps = assert(Mod.storage.open({ name = "peerSlot", version = 1 }))
    assert(ps:set("v", 1))
    assert(ps:save())
    ps:close()
end
H.peer_storage = Mod.storage
]])
        writeTarget(env, [[
            initConfig("speed", 4)
            announce()
        ]])
        env.reg.bootEarly()
        env.reg.boot()
        local peerFac = assert(H.peer_facades)
        eq(peerFac.config.get("peerFlag"), 2)
        writeTarget(env, [[
            initConfig("speed", 7)
            announce()
        ]])
        local res = env.reg.reload()
        eq(res.ok, true, tostring(res.reason))
        eq(H.peer_loads, 1, "early peer preserved")
        -- Early owner facade is still the current activation and can mutate its own stores.
        local ok, err = peerFac.config.set("peerFlag", 5)
        eq(ok, true, tostring(err))
        eq(env.reg.getSetting("Peer", "peerFlag"), 5)
        local dok, derr = peerFac.data.set("peerBase", 4)
        eq(dok, true, tostring(derr))
        eq(peerFac.data.flush(), true)
        local so, se = H.peer_storage.open({ name = "peerSlot", version = 1 })
        truthy(so, tostring(se))
        eq(so:get("v"), 1)
        truthy(so:set("v", 3))
        truthy(so:close())
        local fresh = Registry.new({ modsRoot = env.mods, pakDir = env.pak, steamManifest = false, paths = env.paths })
        fresh.bootEarly()
        fresh.boot()
        eq(fresh.getSetting("Peer", "peerFlag"), 5)
        eq(json.decode(T.read(env.mods .. "Peer/data.json")).peerBase, 4)
        eq(json.decode(T.read(env.storage .. "Peer/peerSlot.json")).data.v, 3)
    end)
end)

test("h59: stale storage rejects disable/re-enable, failed-entry repair, validation and replaced-then-disabled targets", function()
    withEnv(function(env)
        local H = {}
        _G.__H59 = H
        writeMod(env, "Peer", { loadStage = "early" }, PEER_MAIN)
        writeTarget(env, [[
            local handle = assert(Mod.storage.open({ name = "slot", version = 1 }))
            facades.handle = handle
            facades.path = handle:path()
            assert(handle:set("base", 1))
            assert(handle:save())
            handle:close()
            announce()
        ]])
        env.reg.bootEarly()
        env.reg.boot()
        local old = assert(H.peer_captures and H.peer_captures[1], "v1 capture")
        local oldRec = recordOf(env.reg, "Target")
        local slotPath = old.path
        eq(json.decode(T.read(slotPath)).data.base, 1)

        -- Disable then re-enable the same record: old facade/handle stay stale.
        eq(env.reg.setEnabled("Target", false).restartRequired, false)
        local before = T.read(slotPath)
        local o1, e1 = old.storage.open({ name = "disabledNew", version = 1 })
        expectStaleNil(o1, e1, "Target", "disabled stale storage open")
        local d1, de1 = old.storage.delete("slot")
        expectStaleNil(d1, de1, "Target", "disabled stale storage delete")
        local hs, hse = old.handle:set("base", 9)
        eq(hs, false); contains(tostring(hse), "closed")
        eq(T.read(slotPath), before)
        falsy(fs.exists(slotPath:match("^(.*)/[^/]*$") .. "/disabledNew.json"))

        writeTarget(env, [[
            local handle = assert(Mod.storage.open({ name = "slot", version = 1 }))
            facades.handle = handle
            facades.path = handle:path()
            assert(handle:set("base", 2))
            assert(handle:save())
            handle:close()
            announce()
        ]])
        eq(env.reg.setEnabled("Target", true).restartRequired, false)
        local fresh = assert(H.peer_captures and H.peer_captures[2], "re-enabled capture")
        eq(json.decode(T.read(slotPath)).data.base, 2)
        before = T.read(slotPath)
        local o2, e2 = old.storage.open({ name = "slot", version = 1 })
        expectStaleNil(o2, e2, "Target", "re-enabled stale storage open")
        local d2, de2 = old.storage.delete("slot")
        expectStaleNil(d2, de2, "Target", "re-enabled stale storage delete")
        eq(T.read(slotPath), before)
        local live2 = assert(fresh.storage.open({ name = "slot", version = 1 }))
        eq(live2:get("base"), 2)
        truthy(live2:set("base", 3))
        truthy(live2:save())
        truthy(live2:close())
        eq(json.decode(T.read(slotPath)).data.base, 3)

        -- Same-record failed enable captured before entry failure adds no authority.
        eq(env.reg.setEnabled("Target", false).restartRequired, false)
        writeTarget(env, [[
            announce()
            error("h59 storage failed enable")
        ]])
        local failedEnable = env.reg.setEnabled("Target", true)
        eq(failedEnable.restartRequired, false)
        eq(env.reg.get("Target").state, "error")
        contains(env.reg.get("Target").error, "h59 storage failed enable")
        local failed = assert(H.peer_captures and H.peer_captures[3], "failed storage capture")
        before = T.read(slotPath)
        local failRec = recordOf(env.reg, "Target")
        local failCleanups = cleanupCount(failRec)
        for label, fac in ipairs({ old, fresh, failed }) do
            local fo, fe = fac.storage.open({ name = "slot", version = 1 })
            expectStaleNil(fo, fe, "Target", "failed-enable facade open " .. label)
            local fd, fde = fac.storage.delete("slot")
            expectStaleNil(fd, fde, "Target", "failed-enable facade delete " .. label)
        end
        eq(T.read(slotPath), before, "failed-entry stale attempts preserve bytes")
        eq(cleanupCount(failRec), failCleanups, "failed-entry stale attempts add no cleanup")

        -- Repair same record; older facades stay stale, live validation works and restart reads.
        eq(env.reg.setEnabled("Target", false).restartRequired, false)
        writeTarget(env, [[
            local handle = assert(Mod.storage.open({ name = "slot", version = 1 }))
            facades.handle = handle
            facades.path = handle:path()
            if H.target_loads == 4 then
                assert(handle:get("base") == 3)
                local bok, berr = handle:set("bad", function() end)
                H.bad_value_ok, H.bad_value_err = bok, berr
                assert(bok == false)
                assert(handle:set("base", 4))
                assert(handle:save())
                handle:close()
            else
                H.restart_storage_read = handle:get("base")
                handle:close()
            end
            announce()
        ]])
        eq(env.reg.setEnabled("Target", true).restartRequired, false)
        local repaired = assert(H.peer_captures and H.peer_captures[4], "repaired capture")
        eq(H.bad_value_ok, false)
        contains(tostring(H.bad_value_err), "JSON-encodable")
        eq(json.decode(T.read(slotPath)).data.base, 4)
        before = T.read(slotPath)
        for label, fac in ipairs({ old, fresh, failed }) do
            local fo, fe = fac.storage.open({ name = "slot", version = 1 })
            expectStaleNil(fo, fe, "Target", "repaired stale facade open " .. label)
            local fd, fde = fac.storage.delete("slot")
            expectStaleNil(fd, fde, "Target", "repaired stale facade delete " .. label)
        end
        eq(T.read(slotPath), before, "repaired generation file unchanged by stale facades")
        local liveRepaired = assert(repaired.storage.open({ name = "slot", version = 1 }))
        eq(liveRepaired:get("base"), 4)
        truthy(liveRepaired:close())

        -- Replaced-then-disabled target: old and current facades reject without touching disk.
        eq(env.reg.setEnabled("Target", false).restartRequired, false)
        before = T.read(slotPath)
        local oldOpen, oldOpenErr = old.storage.open({ name = "slot", version = 1 })
        expectStaleNil(oldOpen, oldOpenErr, "Target", "replaced-then-disabled old open")
        local oldDel, oldDelErr = old.storage.delete("slot")
        expectStaleNil(oldDel, oldDelErr, "Target", "replaced-then-disabled old delete")
        local curOpen, curOpenErr = repaired.storage.open({ name = "slot", version = 1 })
        expectStaleNil(curOpen, curOpenErr, "Target", "replaced-then-disabled current open")
        local curDel, curDelErr = repaired.storage.delete("slot")
        expectStaleNil(curDel, curDelErr, "Target", "replaced-then-disabled current delete")
        eq(T.read(slotPath), before)
        eq(oldOpenErr, curOpenErr, "disabled-replacement stale reason consistent")

        -- Fresh process reads the repaired persisted value only (no stale owner writes).
        local freshReg = Registry.new({ modsRoot = env.mods, pakDir = env.pak, steamManifest = false, paths = env.paths })
        freshReg.bootEarly()
        freshReg.boot()
        eq(freshReg.get("Target").state, "disabled")
        local freshEnable = freshReg.setEnabled("Target", true)
        eq(freshEnable.restartRequired, false)
        eq(H.restart_storage_read, 4)
        eq(json.decode(T.read(slotPath)).data.base, 4)
    end)
end)
