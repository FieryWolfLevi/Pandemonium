-- H31: reload outcomes, rollback, title replay, partial cleanup, liveness and stale handles.
local Registry = require("core.registry")
local ownership = require("core.ownership")
local eventsMod = require("api.events")
local gameEvents = require("api.game_events")
local eventLogger = require("core.event_logger")
local json = require("core.json")
local faults = require("fault_fs")
local test, eq = T.test, T.eq
local truthy, falsy, contains = T.truthy, T.falsy, T.contains

local function makeEnv()
    local root = T.tmpdir()
    local mods = root .. "Mods/"
    local pak = root .. "Paks/"
    local cfg = root .. "config/"
    os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
    local paths = {
        mods = mods, pak = pak, config = cfg,
        state = cfg .. "state.json",
        savebackup = root .. "savebackup/",
        dump = root .. "dump/",
    }
    local reg = Registry.new({ modsRoot = mods, pakDir = pak, steamManifest = false, paths = paths })
    return reg, mods, pak, cfg, paths, root
end

local function writeMod(mods, id, manifest, luaCode, extraFiles)
    local mf = { format = 1, id = id, name = id, version = "1.0.0", api = "^1.4", lua = "main.lua" }
    for k, v in pairs(manifest or {}) do mf[k] = v end
    T.write(mods .. id .. "/mod.json", json.encode(mf))
    if luaCode ~= nil then T.write(mods .. id .. "/main.lua", luaCode) end
    for name, content in pairs(extraFiles or {}) do
        T.write(mods .. id .. "/" .. name, content)
    end
end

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

local function titleWidget(addr, name)
    return {
        IsValid = function() return true end,
        GetAddress = function() return addr end,
        GetFullName = function() return name end,
    }
end

local function busFromEvents(ev)
    for i = 1, 30 do
        local key, value = debug.getupvalue(ev.emit, i)
        if not key then break end
        if key == "bus" then return value end
    end
    error("events bus upvalue not found")
end

local function errorIds(res)
    local ids = {}
    for _, item in ipairs(res.errors or {}) do
        if type(item) == "table" and item.id ~= nil then ids[#ids + 1] = item.id end
    end
    return ids
end

local function findError(res, id)
    for _, item in ipairs(res.errors or {}) do
        if type(item) == "table" and item.id == id then return item end
    end
    return nil
end

local function withStoragePath(path, fn)
    local pndm = rawget(_G, "PNDM")
    local paths = type(pndm) == "table" and type(pndm.paths) == "table" and pndm.paths
    if not paths then return fn() end
    local previous = paths.storage
    paths.storage = path
    local ok, err = pcall(fn)
    paths.storage = previous
    if not ok then error(err, 0) end
end

local function logged(sub)
    for _, line in ipairs(T.logs) do
        if line:find(sub, 1, true) then return true end
    end
    return false
end

-- Earlier suites can leave a synchronous ExecuteWithDelay mock in the shared test globals;
-- keep registry reload toast scheduling deterministic during H31 tests and restore it afterward.
local savedExecuteWithDelay = rawget(_G, "ExecuteWithDelay")
if savedExecuteWithDelay ~= nil then _G.ExecuteWithDelay = nil end

-- 1) Reload sync + sliced: throwing entry rollback, dependency failure, healthy peer, early owner,
-- repair and repeated healthy reloads.
test("h31: reload sync/sliced excludes failed activation, rolls back partial state, repairs cleanly", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        local reg, mods = makeEnv()
        _G.__H31 = {
            alpha_loads = 0, beta_loads = 0, gamma_loads = 0, early_loads = 0,
            alpha_handler = 0, alpha_title = 0, alpha_cleanup = 0, alpha_config = 0,
            beta_title = 0, gamma_title = 0, early_title = 0, early_ping = 0,
        }
        local S = _G.__H31
        local alphaFail = [[
            local S = __H31
            S.alpha_loads = S.alpha_loads + 1
            Mod.events.on("Gamma:ping", function(n) S.alpha_handler = S.alpha_handler + 1 end)
            Mod.export({ version = "failed-export" })
            Mod.onTitleScreen(function(w) S.alpha_title = S.alpha_title + 1 end)
            Mod.onConfigChanged(function(k, v) S.alpha_config = S.alpha_config + 1 end)
            _PNDMOwnDelegate(function() S.alpha_cleanup = S.alpha_cleanup + 1 end)
            error("alpha entry boom")
        ]]
        local alphaFixed = [[
            local S = __H31
            S.alpha_loads = S.alpha_loads + 1
            Mod.events.on("Gamma:ping", function(n) S.alpha_handler = S.alpha_handler + 1 end)
            Mod.export({ version = "fresh" })
            Mod.onTitleScreen(function(w) S.alpha_title = S.alpha_title + 1 end)
            _PNDMOwnDelegate(function() S.alpha_cleanup = S.alpha_cleanup + 1 end)
        ]]
        writeMod(mods, "Alpha", {}, alphaFail)
        writeMod(mods, "Beta", { dependencies = { "Alpha" } }, [[
            local S = __H31
            S.beta_loads = S.beta_loads + 1
            Mod.onTitleScreen(function(w) S.beta_title = S.beta_title + 1 end)
        ]])
        writeMod(mods, "Gamma", {}, [[
            local S = __H31
            S.gamma_loads = S.gamma_loads + 1
            S.gamma_ev = Mod.events
            S.gamma_emit = function(n) return Mod.events.emit("ping", n) end
            Mod.onTitleScreen(function(w) S.gamma_title = S.gamma_title + 1 end)
        ]])
        writeMod(mods, "Early", { loadStage = "early" }, [[
            local S = __H31
            S.early_loads = S.early_loads + 1
            Mod.onTitleScreen(function(w) S.early_title = S.early_title + 1 end)
            Mod.events.on("Gamma:ping", function(n) S.early_ping = S.early_ping + 1 end)
            Mod.onConfigChanged(function(k, v) S.early_config = (S.early_config or 0) + 1 end)
        ]])

        reg.bootEarly()
        reg.boot()
        eq(S.alpha_loads, 1)
        eq(S.alpha_cleanup, 1, "failed entry rollback must run its new cleanup once")
        eq(S.alpha_title, 0, "failed entry title handler must be rolled back")
        eq(S.beta_loads, 0, "dependent of failed activation must not run")
        eq(S.gamma_loads, 1)
        eq(S.early_loads, 1)
        eq(reg.get("Alpha").state, "error")
        contains(reg.get("Alpha").error, "alpha entry boom")
        eq(reg.get("Beta").state, "error")
        contains(reg.get("Beta").error, "dependency")
        eq(reg.get("Gamma").state, "loaded")
        eq(reg.get("Early").state, "loaded")
        eq(busFromEvents(S.gamma_ev).exports["Alpha"], nil,
            "failed entry export must be rolled back from the bus")

        local w1 = titleWidget(0x1001, "WB_Title_C_H31_A")
        truthy(reg.fireTitleScreen(w1))
        eq(S.gamma_title, 1)
        eq(S.early_title, 1)
        eq(S.alpha_title, 0)
        eq(S.gamma_emit(1), 1, "only the unchanged early owner receives the event")
        eq(S.early_ping, 1)
        eq(S.alpha_handler, 0)

        local pre = {
            alpha_loads = S.alpha_loads, alpha_cleanup = S.alpha_cleanup,
            gamma_loads = S.gamma_loads, gamma_title = S.gamma_title,
            early_title = S.early_title, early_ping = S.early_ping,
        }
        local res = runReload(reg, mode)
        eq(res.ok, false)
        eq(res.status, "activation_failed")
        eq(res.restartRequired, false)
        eq(res.reloaded, 1)
        eq(#(res.mods or {}), 1)
        eq(res.mods[1], "Gamma")
        eq(#(res.errors or {}), 2)
        eq(errorIds(res)[1], "Alpha")
        eq(errorIds(res)[2], "Beta")
        eq(findError(res, "Alpha").kind, "activation")
        contains(findError(res, "Alpha").message, "alpha entry boom")
        eq(findError(res, "Beta").kind, "dependency")
        contains(findError(res, "Beta").message, "Alpha")
        eq(#(res.failed or {}), 0, "failed activations are not cleanup-only failed ids")

        eq(S.alpha_loads, pre.alpha_loads + 1)
        eq(S.alpha_cleanup, pre.alpha_cleanup + 1)
        eq(S.alpha_title, 0, "failed entry title handler must never run on replay or later widgets")
        eq(S.beta_loads, 0)
        eq(S.gamma_loads, pre.gamma_loads + 1)
        eq(S.gamma_title, pre.gamma_title + 1, "healthy peer receives the live title once on replay")
        eq(S.early_title, pre.early_title, "preserved early owner must not receive a duplicate title")
        eq(S.early_loads, 1)
        eq(busFromEvents(S.gamma_ev).exports["Alpha"], nil)
        eq(S.gamma_emit(2), 1)
        eq(S.early_ping, pre.early_ping + 1)
        eq(S.alpha_handler, 0)

        -- Failed rollback cleanup must not be replayed by disabling the failed record.
        local cBefore = S.alpha_cleanup
        reg.setEnabled("Alpha", false)
        eq(S.alpha_cleanup, cBefore, "rollback cleanup is one-shot and not replayed on disable")
        -- Same-record failed enable, then repair and reload.
        reg.setEnabled("Alpha", true)
        eq(S.alpha_cleanup, cBefore + 1, "same-record failed enable rolls its partial cleanup back once")
        eq(reg.get("Alpha").state, "error")

        writeMod(mods, "Alpha", {}, alphaFixed)
        local preRepair = {
            alpha_loads = S.alpha_loads, beta_loads = S.beta_loads, gamma_loads = S.gamma_loads,
            alpha_title = S.alpha_title, beta_title = S.beta_title, gamma_title = S.gamma_title,
            alpha_handler = S.alpha_handler, early_ping = S.early_ping,
        }
        local repaired = runReload(reg, mode)
        eq(repaired.ok, true, tostring(repaired.reason))
        eq(repaired.status, "reloaded")
        eq(repaired.restartRequired, false)
        eq(repaired.reloaded, 3)
        eq(table.concat(repaired.mods or {}, ","), "Alpha,Beta,Gamma")
        eq(#(repaired.errors or {}), 0)
        eq(S.alpha_loads, preRepair.alpha_loads + 1)
        eq(S.beta_loads, preRepair.beta_loads + 1)
        eq(S.gamma_loads, preRepair.gamma_loads + 1)
        eq(S.alpha_title, preRepair.alpha_title + 1, "repaired activation receives the live title once")
        eq(S.beta_title, preRepair.beta_title + 1)
        eq(S.gamma_title, preRepair.gamma_title + 1)
        eq(S.early_loads, 1)
        eq(busFromEvents(S.gamma_ev).exports["Alpha"].api.version, "fresh")
        eq(S.gamma_emit(3), 2, "fresh activation plus unchanged early owner each receive once")
        eq(S.alpha_handler, preRepair.alpha_handler + 1)
        eq(S.early_ping, preRepair.early_ping + 1)

        -- Repeating a healthy reload on the same IDs must not duplicate callbacks or deliveries.
        local preRepeat = {
            alpha_loads = S.alpha_loads, beta_loads = S.beta_loads, gamma_loads = S.gamma_loads,
            alpha_title = S.alpha_title, beta_title = S.beta_title, gamma_title = S.gamma_title,
            alpha_handler = S.alpha_handler, early_ping = S.early_ping,
        }
        local repeated = runReload(reg, mode)
        eq(repeated.ok, true, tostring(repeated.reason))
        eq(repeated.status, "reloaded")
        eq(repeated.reloaded, 3)
        eq(S.alpha_loads, preRepeat.alpha_loads + 1)
        eq(S.beta_loads, preRepeat.beta_loads + 1)
        eq(S.gamma_loads, preRepeat.gamma_loads + 1)
        eq(S.alpha_title, preRepeat.alpha_title + 1)
        eq(S.beta_title, preRepeat.beta_title + 1)
        eq(S.gamma_title, preRepeat.gamma_title + 1)
        eq(S.gamma_emit(4), 2)
        eq(S.alpha_handler, preRepeat.alpha_handler + 1)
        eq(S.early_ping, preRepeat.early_ping + 1)
        _G.__H31 = nil
    end
end)

-- 2) Transitive dependency failures + healthy peer + disabled mod exclusion.
test("h31: reload reports transitive activation/dependency failures in load order only", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        local reg, mods, pak, cfg = makeEnv()
        writeMod(mods, "A", {}, "error('root entry boom')")
        writeMod(mods, "B", { dependencies = { "A" } }, "return true")
        writeMod(mods, "C", { dependencies = { "B" } }, "return true")
        writeMod(mods, "D", {}, "return true")
        writeMod(mods, "Disabled", {}, "error('disabled boom')")
        T.write(cfg .. "state.json", json.encode({
            enabled = { A = true, B = true, C = true, D = true, Disabled = false },
            order = { "A", "B", "C", "D", "Disabled" },
        }))
        reg.boot()
        eq(reg.get("Disabled").enabled, false)
        eq(reg.get("Disabled").error, nil)
        local res = runReload(reg, mode)
        eq(res.ok, false)
        eq(res.status, "activation_failed")
        eq(res.restartRequired, false)
        eq(res.reloaded, 1)
        eq(table.concat(res.mods or {}, ","), "D")
        local ids = errorIds(res)
        eq(table.concat(ids, ","), "A,B,C")
        eq(findError(res, "A").kind, "activation")
        eq(findError(res, "B").kind, "dependency")
        eq(findError(res, "C").kind, "dependency")
        contains(findError(res, "C").message, "B")
        eq(findError(res, "D"), nil)
        eq(findError(res, "Disabled"), nil)
        eq(#(res.failed or {}), 0)
    end
end)

-- 3) Rollback cleanup failure: one-shot sticky vs retryable opt-in cleanup.
test("h31: rollback cleanup failure is cleanup_failed/restart with both errors and sticky one-shot", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        local reg, mods = makeEnv()
        _G.__H31_ONCE = { runs = 0 }
        writeMod(mods, "RollFail", {}, "return true")
        writeMod(mods, "Peer", {}, "return true")
        reg.boot()
        writeMod(mods, "RollFail", {}, [[
            local S = __H31_ONCE
            _PNDMOwnDelegate(function() S.runs = S.runs + 1; error("rollback boom") end)
            error("entry boom")
        ]])
        local res = runReload(reg, mode)
        eq(res.ok, false)
        eq(res.status, "cleanup_failed")
        eq(res.restartRequired, true)
        eq(res.reloaded, 1)
        eq(table.concat(res.mods or {}, ","), "Peer")
        eq(table.concat(res.failed or {}, ","), "RollFail")
        eq(#(res.errors or {}), 2)
        eq(errorIds(res)[1], "RollFail")
        eq(errorIds(res)[2], "RollFail")
        local cleanupErr, activationErr
        for _, item in ipairs(res.errors or {}) do
            if item.kind == "cleanup_failed" then cleanupErr = item end
            if item.kind == "activation" then activationErr = item end
        end
        truthy(cleanupErr, "rollback cleanup error must be reported")
        truthy(activationErr, "activation error must be reported")
        contains(cleanupErr.message, "rollback boom")
        contains(activationErr.message, "entry boom")
        contains(res.reason, "entry boom")
        contains(res.reason, "rollback boom")
        eq(__H31_ONCE.runs, 1)
        eq(reg.get("RollFail").state, "pending_restart")
        contains(reg.get("RollFail").error, "entry boom")
        contains(tostring(reg.restartRequired() and "yes" or ""), "yes")

        -- One-shot failure is sticky and not replayed by later reload or disable.
        local blocked = runReload(reg, mode)
        eq(blocked.status, "restart_required")
        eq(blocked.restartRequired, true)
        eq(__H31_ONCE.runs, 1)
        local dis = reg.setEnabled("RollFail", false)
        eq(dis.restartRequired, true)
        eq(__H31_ONCE.runs, 1, "one-shot rollback cleanup is never replayed")
        eq(__H31_ONCE.runs, 1)
        _G.__H31_ONCE = nil
    end
end)

test("h31: retryable rollback cleanup failure clears only its own failure on retry", function()
    for _, mode in ipairs({ "sync", "sliced" }) do
        local reg, mods, pak, cfg, paths, root = makeEnv()
        withStoragePath(root .. "storage/", function()
            _G.__H31_STOR = { path = nil }
            writeMod(mods, "StorRoll", {}, "return true")
            writeMod(mods, "Peer", {}, "return true")
            reg.boot()
            writeMod(mods, "StorRoll", {}, [[
                local s = Mod.storage.open({ name = "slot", version = 1, autoSave = false })
                s:set("pending", 7)
                __H31_STOR.path = s:path()
                error("storage entry boom")
            ]])
            local path = root .. "storage/StorRoll/slot.json"
            local res
            faults.with({
                open = faults.open(path .. ".tmp", "wb", "close-error", {
                    message = "injected rollback storage close failure",
                }),
            }, function()
                res = runReload(reg, mode)
            end)
            eq(__H31_STOR.path, path)
            eq(res.ok, false)
            eq(res.status, "cleanup_failed")
            eq(res.restartRequired, true)
            eq(table.concat(res.failed or {}, ","), "StorRoll")
            eq(#(res.errors or {}), 2)
            eq(errorIds(res)[1], "StorRoll")
            eq(errorIds(res)[2], "StorRoll")
            local cleanupErr, activationErr
            for _, item in ipairs(res.errors or {}) do
                if item.kind == "cleanup_failed" then cleanupErr = item end
                if item.kind == "activation" then activationErr = item end
            end
            truthy(cleanupErr)
            truthy(activationErr)
            contains(activationErr.message, "storage entry boom")
            contains(cleanupErr.message, "injected rollback storage close failure")
            eq(reg.get("StorRoll").state, "pending_restart")
            contains(reg.get("StorRoll").error, "storage entry boom")
            eq(T.read(path), nil, "failed rollback close leaves previous file absent")

            local dis = reg.setEnabled("StorRoll", false)
            eq(dis.restartRequired, false, tostring(dis.err))
            eq(reg.get("StorRoll").state, "disabled")
            eq(reg.restartRequired(), false)
            eq(json.decode(T.read(path)).data.pending, 7, "retryable rollback cleanup persisted pending data")
            _G.__H31_STOR = nil
        end)
    end
end)

-- 4) Title callbacks: failed entry/title-throwing mod skipped; sliced mid-reload title once.
test("h31: title replay skips failed entry and title-throwing mods on later widgets", function()
    local reg, mods = makeEnv()
    _G.__H31_TITLE = { a = 0, b = 0, c = 0 }
    writeMod(mods, "A", {}, [[
        local S = __H31_TITLE
        Mod.onTitleScreen(function(w) S.a = S.a + 1 end)
        error("a entry boom")
    ]])
    writeMod(mods, "B", {}, [[
        local S = __H31_TITLE
        Mod.onTitleScreen(function(w) S.b = S.b + 1 end)
    ]])
    reg.boot()
    eq(reg.get("A").state, "error")
    local w1 = titleWidget(0x2001, "WB_Title_C_H31_B1")
    truthy(reg.fireTitleScreen(w1))
    eq(__H31_TITLE.b, 1)
    eq(__H31_TITLE.a, 0)
    local res = reg.reload()
    eq(res.ok, false)
    eq(res.status, "activation_failed")
    eq(table.concat(res.mods or {}, ","), "B")
    eq(__H31_TITLE.b, 2, "healthy peer replays the live title once")
    eq(__H31_TITLE.a, 0, "failed entry title callback never replays")
    local w2 = titleWidget(0x2002, "WB_Title_C_H31_B2")
    truthy(reg.fireTitleScreen(w2))
    eq(__H31_TITLE.b, 3)
    eq(__H31_TITLE.a, 0)

    -- Title callback that throws must not run on later widgets.
    local reg2, mods2 = makeEnv()
    _G.__H31_TITLE2 = { c = 0, b = 0 }
    writeMod(mods2, "C", {}, [[
        local S = __H31_TITLE2
        Mod.onTitleScreen(function(w) S.c = S.c + 1; error("title boom") end)
    ]])
    writeMod(mods2, "B", {}, [[
        local S = __H31_TITLE2
        Mod.onTitleScreen(function(w) S.b = S.b + 1 end)
    ]])
    reg2.boot()
    truthy(reg2.fireTitleScreen(titleWidget(0x2011, "WB_Title_C_H31_C1")))
    eq(__H31_TITLE2.c, 1)
    eq(__H31_TITLE2.b, 1)
    eq(reg2.get("C").state, "error")
    truthy(reg2.fireTitleScreen(titleWidget(0x2012, "WB_Title_C_H31_C2")))
    eq(__H31_TITLE2.c, 1, "title-throwing mod is skipped on later title widgets")
    eq(__H31_TITLE2.b, 2)
    _G.__H31_TITLE = nil
    _G.__H31_TITLE2 = nil
end)

test("h31: sliced reload mid-reload title fires once per new activation without replay duplicates", function()
    local reg, mods = makeEnv()
    _G.__H31_MID = { loads = {}, titles = {} }
    for _, id in ipairs({ "Alpha", "Beta", "Gamma" }) do
        writeMod(mods, id, {}, string.format([[
            local S = __H31_MID
            S.loads[%q] = (S.loads[%q] or 0) + 1
            Mod.onTitleScreen(function(w) S.titles[%q] = (S.titles[%q] or 0) + 1 end)
        ]], id, id, id, id))
    end
    reg.boot()
    local w0 = titleWidget(0x3001, "WB_Title_C_H31_M0")
    truthy(reg.fireTitleScreen(w0))
    eq(__H31_MID.titles.Alpha, 1)
    eq(__H31_MID.titles.Beta, 1)
    eq(__H31_MID.titles.Gamma, 1)

    local job = assert(reg.startReload())
    local res, done, steps = nil, false, 0
    local w1 = titleWidget(0x3002, "WB_Title_C_H31_M1")
    local firedMid = false
    while not done and steps < 500 do
        steps = steps + 1
        res, done = job.step()
        if not done and not firedMid and (__H31_MID.loads.Alpha or 0) >= 2 then
            firedMid = true
            truthy(reg.fireTitleScreen(w1), "mid-reload title widget must dispatch to loaded activation")
            eq(__H31_MID.titles.Alpha, 2, "already-loaded activation receives the mid-reload title once")
        end
    end
    eq(done, true)
    eq(firedMid, true, "test must observe a mid-reload title boundary")
    eq(res.ok, true, tostring(res.reason))
    eq(__H31_MID.titles.Alpha, 2, "end replay must not duplicate the mid-reload title for Alpha")
    eq(__H31_MID.titles.Beta, 2, "mods loaded after the mid-reload title receive it once on replay")
    eq(__H31_MID.titles.Gamma, 2)
    _G.__H31_MID = nil
end)

test("h31: sliced reload rollback is synchronous after a mod-initiated entry yield", function()
    local reg, mods = makeEnv()
    _G.__H31_YIELD = { steps = 0, loaded = 0, handlers = 0, titles = 0, cleanups = 0, resumed = false }
    writeMod(mods, "Yielder", {}, "return true")
    writeMod(mods, "ZAfter", {}, "return true")
    reg.boot()
    writeMod(mods, "Yielder", {}, [[
        local S = __H31_YIELD
        S.steps = S.steps + 1
        S.loaded = S.loaded + 1
        Mod.events.on("ZAfter:ping", function() S.handlers = S.handlers + 1 end)
        Mod.onTitleScreen(function() S.titles = S.titles + 1 end)
        _PNDMOwnDelegate(function() S.cleanups = S.cleanups + 1 end)
        local first = (S.yielded ~= true)
        if first then S.yielded = true; coroutine.yield() end
        S.resumed = true
        error("after yield boom")
    ]])
    writeMod(mods, "ZAfter", {}, [[
        Mod.events.emit("ping", 1)
    ]])
    local job = assert(reg.startReload())
    local res, done, steps = nil, false, 0
    local sawYield = false
    while not done and steps < 500 do
        steps = steps + 1
        res, done = job.step()
        if not done and __H31_YIELD.steps == 1 and not sawYield then
            sawYield = true
            eq(__H31_YIELD.loaded, 1, "entry suspended at coroutine yield")
        end
    end
    eq(done, true, "yielding entry reload must finish")
    eq(sawYield, true, "reload must actually yield inside the entry")
    eq(res.ok, false)
    eq(res.status, "activation_failed")
    eq(res.restartRequired, false)
    eq(findError(res, "Yielder").kind, "activation")
    contains(findError(res, "Yielder").message, "after yield boom")
    eq(__H31_YIELD.steps, 1)
    eq(__H31_YIELD.resumed, true, "entry resumed after yielding and then failed")
    eq(__H31_YIELD.handlers, 0, "partial handler must be rolled back before the next slice loads ZAfter")
    eq(__H31_YIELD.cleanups, 1, "failed entry rollback ran its cleanup once")
    truthy(reg.fireTitleScreen(titleWidget(0x3101, "WB_Title_C_H31_Y1")))
    eq(__H31_YIELD.titles, 0, "failed yielding entry title handler stays rolled back")
    _G.__H31_YIELD = nil
end)

-- 5) Same-record disable / failed-enable / repair / re-enable: stale handles stay inert.
test("h31: same-record disable/failed-enable/repair/re-enable keeps stale healthy and failed handles inert", function()
    local reg, mods = makeEnv()
    _G.__H31_SAME = {
        peer_loads = 0, peer_received = 0,
        same_loads = 0, same_ping_v1 = 0, same_ping_v2 = 0, same_ping_v3 = 0,
        same_title_v1 = 0, same_title_v2 = 0, same_title_v3 = 0,
        same_cleanup_v1 = 0, same_cleanup_v2 = 0, same_cleanup_v3 = 0,
    }
    local S = _G.__H31_SAME
    writeMod(mods, "Peer", {}, [[
        local S = __H31_SAME
        S.peer_loads = S.peer_loads + 1
        S.peer_ev = Mod.events
        S.peer_ping = function() return Mod.events.emit("ping", 1) end
        Mod.export({ version = "peer-" .. tostring(S.peer_loads) })
        Mod.events.on("Same:self", function() S.peer_received = S.peer_received + 1 end)
    ]])
    writeMod(mods, "Same", { dependencies = { "Peer" } }, [[
        local S = __H31_SAME
        S.same_loads = S.same_loads + 1
        S.v1 = {}
        S.v1.emit = function(...) return Mod.events.emit("self", ...) end
        S.v1.on = function(name, fn) return Mod.events.on(name, fn) end
        S.v1.export = function(tbl) return Mod.export(tbl) end
        S.v1.import = function(id) return Mod.import(id) end
        S.v1.exported = Mod.export({ version = "same-v1" })
        S.v1.imported = Mod.import("Peer")
        Mod.events.on("Peer:ping", function() S.same_ping_v1 = S.same_ping_v1 + 1 end)
        Mod.onTitleScreen(function() S.same_title_v1 = S.same_title_v1 + 1 end)
        _PNDMOwnDelegate(function() S.same_cleanup_v1 = S.same_cleanup_v1 + 1 end)
    ]])
    reg.boot()
    eq(S.peer_loads, 1)
    eq(S.same_loads, 1)
    eq(S.v1.imported.version, "peer-1")
    truthy(reg.fireTitleScreen(titleWidget(0x4001, "WB_Title_C_H31_S1")))
    eq(S.same_title_v1, 1)

    reg.setEnabled("Same", false)
    eq(reg.get("Same").state, "disabled")
    eq(S.same_cleanup_v1, 1)
    local bus = busFromEvents(S.peer_ev)
    eq(bus.exports["Same"], nil, "healthy export cleanup removed the old export")
    local peerReceived = S.peer_received
    eq(S.v1.emit(1), 0)
    eq(S.peer_received, peerReceived)
    S.v1.on("Peer:ping", function() S.stale_v1_ping = (S.stale_v1_ping or 0) + 1 end)
    S.peer_ping()
    eq(S.same_ping_v1, 0)
    eq(S.stale_v1_ping or 0, 0)
    eq(S.v1.export({ version = "stale-v1" }), nil)
    eq(bus.exports["Same"], nil)
    local imported, why = S.v1.import("Peer")
    eq(imported, nil)
    truthy(type(why) == "string" and why ~= "")

    -- Same-record failed enable preserves stale v1 handles as dead and rolls back its own work.
    writeMod(mods, "Same", { dependencies = { "Peer" } }, [[
        local S = __H31_SAME
        S.same_loads = S.same_loads + 1
        S.v2 = {}
        S.v2.emit = function(...) return Mod.events.emit("self", ...) end
        S.v2.on = function(name, fn) return Mod.events.on(name, fn) end
        S.v2.export = function(tbl) return Mod.export(tbl) end
        S.v2.import = function(id) return Mod.import(id) end
        S.v2.exported = Mod.export({ version = "same-v2-failed" })
        Mod.events.on("Peer:ping", function() S.same_ping_v2 = S.same_ping_v2 + 1 end)
        Mod.onTitleScreen(function() S.same_title_v2 = S.same_title_v2 + 1 end)
        _PNDMOwnDelegate(function() S.same_cleanup_v2 = S.same_cleanup_v2 + 1 end)
        error("same v2 boom")
    ]])
    reg.setEnabled("Same", true)
    eq(reg.get("Same").state, "error")
    contains(reg.get("Same").error, "same v2 boom")
    eq(S.same_cleanup_v2, 1)
    eq(bus.exports["Same"], nil, "failed export rolled back")
    eq(S.v2.emit(1), 0)
    eq(S.v1.emit(1), 0)
    eq(S.peer_received, peerReceived)
    S.v2.on("Peer:ping", function() S.stale_v2_ping = (S.stale_v2_ping or 0) + 1 end)
    S.peer_ping()
    eq(S.same_ping_v1, 0)
    eq(S.same_ping_v2, 0)
    eq(S.stale_v2_ping or 0, 0)
    eq(S.v2.export({ version = "stale-v2" }), nil)
    eq(bus.exports["Same"], nil)
    local imported2, why2 = S.v2.import("Peer")
    eq(imported2, nil)
    truthy(type(why2) == "string" and why2 ~= "")

    reg.setEnabled("Same", false)
    eq(S.same_cleanup_v2, 1, "failed entry rollback cleanup is not replayed on disable")
    eq(reg.get("Same").state, "disabled")

    -- Repair and re-enable the same record with a fresh activation.
    truthy(reg.fireTitleScreen(titleWidget(0x4002, "WB_Title_C_H31_S2")))
    writeMod(mods, "Same", { dependencies = { "Peer" } }, [[
        local S = __H31_SAME
        S.same_loads = S.same_loads + 1
        S.v3 = {}
        S.v3.emit = function(...) return Mod.events.emit("self", ...) end
        S.v3.export = function(tbl) return Mod.export(tbl) end
        S.v3.import = function(id) return Mod.import(id) end
        S.v3.exported = Mod.export({ version = "same-v3" })
        S.v3.imported = Mod.import("Peer")
        Mod.events.on("Peer:ping", function() S.same_ping_v3 = S.same_ping_v3 + 1 end)
        Mod.onTitleScreen(function() S.same_title_v3 = S.same_title_v3 + 1 end)
        _PNDMOwnDelegate(function() S.same_cleanup_v3 = S.same_cleanup_v3 + 1 end)
    ]])
    reg.setEnabled("Same", true)
    eq(reg.get("Same").state, "loaded")
    eq(S.same_loads, 3)
    eq(S.same_title_v3, 1, "repaired same record replays the live title once")
    eq(S.same_title_v1, 1)
    eq(S.same_title_v2, 0)
    eq(S.v3.imported.version, "peer-1")
    eq(bus.exports["Same"].api.version, "same-v3")

    -- Stale v1/failed v2 handles remain inert even while the same record is live again.
    eq(S.v1.emit(1), 0)
    eq(S.v2.emit(1), 0)
    eq(S.peer_received, peerReceived)
    eq(S.v3.emit(1), 1, "fresh publisher delivers exactly once")
    eq(S.peer_received, peerReceived + 1)
    eq(S.v1.export({ version = "stale-v1" }), nil)
    eq(S.v2.export({ version = "stale-v2" }), nil)
    eq(bus.exports["Same"].api.version, "same-v3", "stale exporter cannot overwrite fresh owner")
    S.v1.on("Peer:ping", function() S.stale_v1_ping2 = (S.stale_v1_ping2 or 0) + 1 end)
    S.v2.on("Peer:ping", function() S.stale_v2_ping2 = (S.stale_v2_ping2 or 0) + 1 end)
    S.peer_ping()
    eq(S.same_ping_v3, 1, "fresh subscriber runs once; stale facades install nothing")
    eq(S.same_ping_v1, 0)
    eq(S.same_ping_v2, 0)
    eq(S.stale_v1_ping2 or 0, 0)
    eq(S.stale_v2_ping2 or 0, 0)
    local i1, w1 = S.v1.import("Peer"); eq(i1, nil); truthy(type(w1) == "string" and w1 ~= "")
    local i2, w2 = S.v2.import("Peer"); eq(i2, nil); truthy(type(w2) == "string" and w2 ~= "")
    local ifresh = S.v3.import("Peer"); eq(ifresh.version, "peer-1")
    _G.__H31_SAME = nil
end)

-- 6) Direct events facade with explicit liveness predicate.
test("h31: events facade liveness rejects stale emit/on/export/import and keeps export identity", function()
    local logCount = #T.logs
    eventLogger.reset()
    eventLogger.enable({ maxEntries = 20 })
    local liveOwner, liveSub = true, true
    local bus = eventsMod.newBus()
    local owner = { id = "Owner", cleanups = {} }
    local sub = { id = "Sub", dependencies = { "Owner" }, cleanups = {} }
    local evOwner, exOwner = eventsMod.forMod(owner, function() return liveOwner end, bus)
    local evSub, exSub = eventsMod.forMod(sub, function() return liveSub end, bus)
    local got = 0
    evSub.on("Owner:evt", function(x) got = got + 1 end)
    eq(evOwner.emit("evt", 1), 1)
    eq(got, 1)
    local oldEntry
    exOwner.export({ version = "old" })
    oldEntry = bus.exports["Owner"]
    local oldCleanup = owner.cleanups[#owner.cleanups]
    truthy(type(oldCleanup) == "function")
    eq(exSub.import("Owner").version, "old")

    liveOwner = false
    local entriesBefore = #eventLogger.entries()
    eq(evOwner.emit("evt", 2), 0, "dead emitter publishes nothing")
    eq(got, 1)
    eq(#eventLogger.entries(), entriesBefore, "dead emit must not log to event logger")
    local r, why = exSub.import("Owner")
    eq(r, nil)
    contains(why, "disabled")
    local ri, wi = exOwner.import("Sub")
    eq(ri, nil)
    truthy(type(wi) == "string" and wi ~= "")
    evOwner.on("Owner:dead", function() end)
    eq(bus.handlers["Owner:dead"], nil, "dead facade installs no subscription")
    eq(exOwner.export({ version = "dead" }), nil, "dead exporter rejected")
    eq(bus.exports["Owner"], oldEntry, "rejected stale export leaves prior export untouched")
    eq(#owner.cleanups, 1, "rejected stale export adds no cleanup")

    -- Dead subscriber is skipped and counted out; restoring live delivers once.
    liveOwner = true
    liveSub = false
    local beforeLive = #eventLogger.entries()
    eq(evOwner.emit("evt", 3), 0, "dead subscriber is not counted or called")
    eq(got, 1)
    eq(#eventLogger.entries(), beforeLive + 1, "live emit logs once")
    evSub.on("Owner:fresh", function() got = got + 10 end)
    eq(bus.handlers["Owner:fresh"], nil, "dead subscriber installs no subscription")
    liveSub = true
    eq(evOwner.emit("evt", 4), 1, "restored subscriber is live exactly once")
    eq(got, 2)
    evSub.on("Owner:fresh", function() got = got + 10 end)
    eq(evOwner.emit("fresh", 1), 1, "fresh subscription runs exactly once")
    eq(got, 12)

    exOwner.export({ version = "fresh" })
    eq(bus.exports["Owner"].api.version, "fresh")
    eq(exSub.import("Owner").version, "fresh")
    oldCleanup()
    eq(bus.exports["Owner"].api.version, "fresh", "stale cleanup cannot erase fresh export identity")
    eq(evOwner.emit("fresh", 2), 1)
    eq(got, 22)
    eventLogger.reset()
    eventLogger.disable()
    eventLogger.clear()
    -- No unexpected handler failure was logged by the stale calls.
    for i = logCount + 1, #T.logs do
        falsy(T.logs[i]:find("handler for", 1, true), "stale operations must not log handler failures")
        falsy(T.logs[i]:find("failed:", 1, true), "stale operations must not log errors")
    end
end)

-- 7) Game event bus activation-aware registration/count/off/emit and direct-caller compatibility.
test("h31: game event bus counts live entries only, skips dead, and removes exact subscriptions", function()
    local onFirst = {}
    local errors = {}
    local bus = gameEvents.new({
        onFirst = function(name) onFirst[name] = (onFirst[name] or 0) + 1 end,
        onError = function(owner, name, err) errors[#errors + 1] = { owner, name, err } end,
    })
    local direct = 0
    bus.on("evt", function() direct = direct + 1 end, "direct")
    eq(onFirst.evt, 1)
    eq(bus.count("evt"), 1, "direct caller without predicate is always live")

    local aliveA, aliveB = true, true
    local callsA, callsB = 0, 0
    local function sharedFn() callsA = callsA + 1 end
    local offA = bus.on("plain", sharedFn, "A", function() return aliveA end)
    eq(onFirst.plain, 1)
    eq(bus.count("plain"), 1)
    eq(bus.emit("plain"), 1)
    eq(callsA, 1)
    aliveA = false
    eq(bus.count("plain"), 0, "dead entries are not counted")
    eq(bus.emit("plain"), 0, "dead handlers are skipped")
    eq(callsA, 1)

    local offB = bus.on("plain", sharedFn, "B", function() return aliveB end)
    eq(onFirst.plain, 2, "fresh live subscriber re-triggers onFirst even with dead leftovers")
    eq(bus.count("plain"), 1)
    eq(bus.emit("plain"), 1)
    eq(callsA, 2, "only the live fresh subscriber runs")
    offA()
    aliveB = true
    eq(bus.count("plain"), 1)
    offA()
    eq(bus.count("plain"), 1, "repeated stale off with same fn must not remove fresh subscription")
    eq(bus.emit("plain"), 1)
    eq(callsA, 3)
    offB()
    eq(bus.count("plain"), 0)

    -- Failed handler does not stop other live handlers and reports owner.
    local afterFail = 0
    bus.on("boom", function() error("handler boom") end, "Bad")
    bus.on("boom", function() afterFail = afterFail + 1 end, "Good")
    eq(bus.emit("boom"), 2)
    eq(afterFail, 1)
    eq(#errors, 1)
    eq(errors[1][1], "Bad")

    -- Direct bus.on without predicate still fires with multiple entries and string replacement.
    local d1, d2 = 0, 0
    bus.on("str", function(s) d1 = d1 + 1; return s .. "A" end, "D1")
    bus.on("str", function(s) d2 = d2 + 1; return s .. "B" end, "D2")
    local n, changed = bus.emit("str", "x")
    eq(n, 2)
    eq(changed, "xAB")
    eq(d1, 1); eq(d2, 1)
end)

-- D12: early load count and failed early owner cleanup.
test("h31: early load counts only successful activations and rolls back failed early entries", function()
    local reg, mods = makeEnv()
    _G.__H31_EARLY = { good = 0, bad = 0, bad_title = 0, bad_cleanup = 0 }
    writeMod(mods, "EarlyGood", { loadStage = "early" }, [[
        __H31_EARLY.good = __H31_EARLY.good + 1
    ]])
    writeMod(mods, "EarlyBad", { loadStage = "early" }, [[
        local S = __H31_EARLY
        S.bad = S.bad + 1
        Mod.onTitleScreen(function() S.bad_title = S.bad_title + 1 end)
        _PNDMOwnDelegate(function() S.bad_cleanup = S.bad_cleanup + 1 end)
        error("early entry boom")
    ]])
    local count = reg.bootEarly()
    eq(count, 1, "only successfully activated early mods count as loaded")
    eq(reg.get("EarlyGood").state, "loaded")
    eq(reg.get("EarlyBad").state, "error")
    contains(reg.get("EarlyBad").error, "early entry boom")
    eq(__H31_EARLY.good, 1)
    eq(__H31_EARLY.bad, 1)
    eq(__H31_EARLY.bad_cleanup, 1)
    truthy(reg.fireTitleScreen(titleWidget(0x5001, "WB_Title_C_H31_E1")))
    eq(__H31_EARLY.bad_title, 0, "failed early entry title callback must be rolled back")
    _G.__H31_EARLY = nil
end)

-- 8) Game facade event subscription follows activation liveness and exact unsubscription.
test("h31: game facade event subscription uses activation liveness and count fallback", function()
    local game = require("api.game")
    local savedStart = game.bus.handlers["gameStart"]
    game.bus.handlers["gameStart"] = {}
    local m = { id = "H31Game", dir = T.tmpdir(), enabled = true, cleanups = {},
        handlers = { config = {}, title = {} } }
    local a1 = ownership.activate(m)
    local g1 = game.forMod(m, {})
    local calls = 0
    local off1 = g1.on("gameStart", function() calls = calls + 1 end)
    eq(game.bus.count("gameStart"), 1)
    game.bus.emit("gameStart", {})
    eq(calls, 1)
    ownership.retire(m, a1)
    eq(game.bus.count("gameStart"), 0, "retired game facade subscription is counted out")
    game.bus.emit("gameStart", {})
    eq(calls, 1, "retired game facade handler does not run")
    local okSet, setRes, setErr = pcall(g1.rules.set, "initialCoins", 5)
    eq(okSet, true)
    eq(setRes, false)
    contains(tostring(setErr), "disabled")
    g1.on("gameStart", function() calls = calls + 10 end)
    eq(game.bus.count("gameStart"), 0, "dead game facade installs no subscription")
    off1()
    local a2 = ownership.activate(m)
    local g2 = game.forMod(m, {})
    local calls2 = 0
    local off2 = g2.on("gameStart", function() calls2 = calls2 + 1 end)
    eq(game.bus.count("gameStart"), 1)
    off1()
    eq(game.bus.count("gameStart"), 1, "stale off must not remove the fresh subscription")
    game.bus.emit("gameStart", {})
    eq(calls2, 1, "fresh subscription runs exactly once")
    eq(calls, 1)
    off2()
    eq(game.bus.count("gameStart"), 0)
    ownership.retire(m, a2)
    if savedStart ~= nil then game.bus.handlers["gameStart"] = savedStart else game.bus.handlers["gameStart"] = nil end
end)

test("h31: ownership activation helper distinguishes same-record generations and legacy records", function()
    local m = { id = "Liveness", enabled = true }
    local a1 = ownership.activate(m)
    local alive1 = ownership.aliveFn(m)
    truthy(ownership.isLive(m, a1))
    truthy(alive1())
    truthy(ownership.alive(m))
    ownership.retire(m, a1)
    falsy(ownership.isLive(m, a1))
    falsy(alive1())
    falsy(ownership.alive(m))
    ownership.retire(m, a1) -- idempotent
    falsy(ownership.isLive(m, a1))
    local a2 = ownership.activate(m)
    local alive2 = ownership.aliveFn(m)
    truthy(ownership.isLive(m, a2))
    truthy(alive2())
    falsy(alive1(), "old generation handle stays dead after re-enable")
    falsy(ownership.isLive(m, a1))
    ownership.retire(m, a1) -- stale retire must not kill current generation
    truthy(ownership.isLive(m, a2))
    truthy(alive2())
    m.enabled = false
    falsy(alive2())
    m.enabled = true
    truthy(alive2())
    ownership.retire(m, a2)
    falsy(ownership.isLive(m, a2))
    falsy(alive2())
    local bare = { id = "BareLegacy", enabled = true }
    truthy(ownership.alive(bare))
    truthy(ownership.aliveFn(bare)())
    bare.enabled = false
    falsy(ownership.alive(bare))
    falsy(ownership.aliveFn(bare)())
end)

if savedExecuteWithDelay ~= nil then _G.ExecuteWithDelay = savedExecuteWithDelay end
