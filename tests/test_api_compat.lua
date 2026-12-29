-- API compatibility: runtime feature checks, older 1.4.0 hosts, release metadata and calling conventions.
local modenv = require("core.modenv")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local function newMod(id, root)
    local m = { id = id, name = id, version = "1", dir = T.tmpdir(), handlers = { config = {}, title = {} },
        dependencies = {}, enabled = true }
    local api = { fs = fs, getSetting = function() return nil end, setSetting = function() return true end,
        storageRoot = root or T.tmpdir() }
    local _, Mod = modenv.create(m, api)
    return Mod, m
end

local function logged(sub)
    for _, line in ipairs(T.logs) do
        if line:find(sub, 1, true) then return true end
    end
    return false
end

test("compat: current host exposes feature checks for older 1.4.0 additions", function()
    local Mod = newMod("CompatFeatures")
    for _, k in ipairs({ "hasFeature", "requireFeature" }) do eq(type(Mod[k]), "function", k) end
    eq(type(Mod.features), "table")
    for _, k in ipairs({ "has", "require", "get", "list" }) do
        eq(type(Mod.features[k]), "function", "Mod.features." .. k)
    end
    -- Known additions that distinguish v1.1.0 and v1.3.0 builds with the same 1.4.0 API string.
    for _, id in ipairs({ "Mod.addSoul", "Mod.addDrink", "Mod.addCard", "Mod.addRule", "Mod.battle.modifyGlass",
        "Mod.storage.open", "Mod.dialogue.replaceLine", "Mod.audio.replace", "Mod.hasFeature", "Mod.requireFeature" }) do
        eq(Mod.hasFeature(id), true, id)
        eq(Mod.features.has(id), true, id)
        eq(Mod.requireFeature(id), true, id)
        eq(Mod.features.require(id), true, id)
    end
    -- Public tables and scalar/value paths resolve too (not just callables).
    for _, id in ipairs({ "Mod.ui", "Mod.ui.focus", "Mod.ui.buttonGuide", "Mod.ui.title", "Mod.game",
        "Mod.game.settings", "Mod.game.drinks", "Mod.features", "Mod.features.has", "Mod.features.get",
        "Mod.apiVersion", "Mod.id", "Mod.name", "Mod.version", "Mod.dir", "Mod.loadStage",
        "Mod.bridge", "Mod.achievements" }) do
        eq(Mod.hasFeature(id), true, id)
        eq(Mod.features.has(id), true, id)
        eq(Mod.requireFeature(id), true, id)
    end
    -- Values and tables keep their public metadata (present since v1.1.0 / v1.3.0 / v1.4.0).
    for id, loader in pairs({ ["Mod.apiVersion"] = "1.1.0", ["Mod.dir"] = "1.1.0", ["Mod.id"] = "1.1.0",
        ["Mod.name"] = "1.1.0", ["Mod.version"] = "1.1.0", ["Mod.loadStage"] = "1.3.0",
        ["Mod.ui"] = "1.1.0", ["Mod.dialogue.replaceLine"] = "1.1.0", ["Mod.audio.replace"] = "1.1.0",
        ["Mod.ui.focus"] = "1.4.0", ["Mod.game.settings"] = "1.4.0",
        ["Mod.features"] = "1.4.0" }) do
        local meta = Mod.features.get(id)
        T.truthy(meta, id); eq(meta.minimumLoader, loader, id); eq(meta.available, true, id)
    end
    -- 0/1/2/3+ invalid or absent names return false instead of throwing; repeated calls stay stable.
    for _, id in ipairs({ "", "Mod.notARealApi", "notMod.path", nil, 42, false }) do
        eq(Mod.hasFeature(id), false, tostring(id))
        local ok, message = Mod.requireFeature(id)
        eq(ok, false, tostring(id)); eq(type(message), "string", tostring(id))
        T.contains(message, "PandemoniumLoader:", tostring(id))
        T.contains(message, "https://github.com/FieryWolfLevi/Pandemonium/releases", tostring(id))
        eq(Mod.requireFeature(id), false, tostring(id))
    end
    local info = Mod.features.get("Mod.addSoul")
    eq(info.id, "Mod.addSoul"); eq(info.minimumLoader, "1.3.0"); eq(info.minimumApi, "1.4.0")
    eq(info.available, true); eq(info.stability, "stable"); T.contains(info.upgrade, "https://")
    eq(Mod.features.get("Mod.notARealApi"), nil); eq(Mod.features.get(""), nil)
    local list = Mod.features.list()
    local seen = {}
    for index, id in ipairs(list) do
        seen[id] = true
        if index > 1 then T.truthy(list[index - 1] < id, "feature list must be sorted") end
    end
    T.truthy(seen["Mod.addSoul"]); T.truthy(seen["Mod.hasFeature"]); eq(seen["Mod.notARealApi"], nil)
    for _, id in ipairs({ "Mod.ui", "Mod.ui.focus", "Mod.game.settings", "Mod.features", "Mod.apiVersion" }) do
        T.truthy(seen[id], "feature list must include " .. id)
    end
end)

test("compat: an older 1.4.0 host accepts the old call and refuses the later addition with an upgrade message", function()
    local messages = {}
    local function oldLog(fmt, ...)
        messages[#messages + 1] = select("#", ...) > 0 and string.format(fmt, ...) or tostring(fmt)
    end
    local modified
    local function oldHost()
        return {
            apiVersion = "1.4.0",
            log = { error = oldLog, warn = oldLog, info = oldLog },
            game = { drinks = { modify = function(id, patch) modified = { id, patch }; return true end } },
        }
    end
    local function hasFeature(Mod, id, fallback)
        if type(Mod.hasFeature) == "function" then return Mod.hasFeature(id) end
        return fallback()
    end
    local function requireLater(Mod, id, minimum, fallback)
        if type(Mod.requireFeature) == "function" then
            local ok, message = Mod.requireFeature(id)
            if ok then return true end
            if type(Mod.log) == "table" and type(Mod.log.error) == "function" then Mod.log.error("%s", message) end
            return false
        end
        if fallback() then return true end
        local loader = type(PNDM) == "table" and PNDM.version or "older than " .. minimum
        local message = string.format(
            "%s needs PandemoniumLoader %s or newer (Mod API ^1.4); this loader is %s. "
            .. "Update PandemoniumLoader: https://github.com/FieryWolfLevi/Pandemonium/releases",
            id, minimum, tostring(loader))
        if type(Mod.log) == "table" and type(Mod.log.error) == "function" then Mod.log.error("%s", message) end
        return false
    end
    -- Old mod using an older call still works on the old 1.4.0 host.
    local oldMod = oldHost()
    eq(oldMod.game.drinks.modify(20, { alcohol = 8 }), true)
    eq(modified[1], 20); eq(modified[2].alcohol, 8)
    eq(hasFeature(oldMod, "Mod.addSoul", function() return type(oldMod.addSoul) == "function" end), false)

    -- Newer mod requiring addSoul explains what to do and does not call the absent function.
    messages = {}
    local ran = false
    local newerMod = oldHost()
    if requireLater(newerMod, "Mod.addSoul", "1.3.0",
        function() return type(newerMod.addSoul) == "function" end) then
        ran = true
    end
    eq(ran, false)
    T.truthy(#messages >= 1)
    local text = messages[#messages]
    T.contains(text, "Mod.addSoul needs PandemoniumLoader 1.3.0 or newer")
    T.contains(text, "Update PandemoniumLoader: https://github.com/FieryWolfLevi/Pandemonium/releases")

    -- The same newer mod runs on a current host that provides the feature.
    local current = newMod("CompatNewer")
    local currentRan = false
    if requireLater(current, "Mod.addSoul", "1.3.0", function() return type(current.addSoul) == "function" end) then
        currentRan = true
    end
    eq(currentRan, true)
end)

test("compat: prefer colon handle calls and keep older dot spellings working", function()
    local sH, sU = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    local removed = {}
    RegisterHook = function() return 71, 72 end
    UnregisterHook = function(id) removed[#removed + 1] = id; return true end
    local Mod = newMod("CompatColon")
    local handle = Mod.hook("/Script/A.B:Colon", function() end)
    eq(handle:isActive(), true)
    eq(handle:unhook(), true); eq(removed[1], 71); eq(removed[2], 72)
    eq(handle:isActive(), false); eq(handle.unhook(), false)
    RegisterHook, UnregisterHook = sH, sU

    -- Storage is a versioned handle with colon methods; repeated save/close is safe.
    local store = assert(Mod.storage.open({ name = "colon", version = 2, defaults = { count = 0 } }))
    eq(store:set("count", 3), true); eq(store:get("count"), 3)
    eq(store:save(), true); eq(store:version(), 2); eq(store:isOpen(), true)
    eq(store:close(), true); eq(store:isOpen(), false)
    eq(store:close(), true)
end)

test("compat: timer uses milliseconds while Mod.delay uses seconds, with colon cancel handles", function()
    local sD, sE = rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    local delays = {}
    ExecuteWithDelay = function(ms, fn) delays[#delays + 1] = { ms = ms, fn = fn } end
    ExecuteInGameThread = function(fn) fn() end
    local ok, err = pcall(function()
        local Mod = newMod("CompatTiming")
        local th = Mod.timer.after(250, function() end)
        eq(#delays, 1); eq(delays[1].ms, 250)
        local dh = Mod.delay(0.5, function() end)
        eq(#delays, 2); eq(delays[2].ms, 500)
        local dh2 = Mod.delay(2, function() end)
        eq(#delays, 3); eq(delays[3].ms, 2000)
        local eh = Mod.timer.every(1, function() end)
        eq(#delays, 4); eq(delays[4].ms, 10, "Mod.timer.every clamps to 10 ms")
        eq(th:isActive(), true); eq(th:cancel(), nil); eq(th:isActive(), false)
        eq(dh:cancel(), nil); eq(dh:isActive(), false)
        eq(dh2:cancel(), nil); eq(dh2:isActive(), false)
        eq(eh:cancel(), nil); eq(eh:isActive(), false)
        eq(th:cancel(), nil, "repeated cancel is safe")
    end)
    ExecuteWithDelay, ExecuteInGameThread = sD, sE
    assert(ok, err)
end)

test("compat: representative colon unbind and restore handles work and keep active state", function()
    local sK, sR, sU, sE = rawget(_G, "Key"), rawget(_G, "RegisterKeyBind"),
        rawget(_G, "UnregisterKeyBind"), rawget(_G, "ExecuteInGameThread")
    local removed
    Key = { F6 = 6 }
    ExecuteInGameThread = function(fn) fn() end
    RegisterKeyBind = function() return 81 end
    UnregisterKeyBind = function(id) removed = id; return true end
    local ok, err = pcall(function()
        local Mod = newMod("CompatColonHandles")
        local key, kerr = Mod.keys.bind("F6", function() end)
        T.truthy(key, tostring(kerr)); eq(key:isActive(), true)
        eq(key:unbind(), true); eq(removed, 81); eq(key:isActive(), false)
        eq(key:unbind(), false, "repeated unbind is safe")

        local obj = { Value = 10, Nested = { Scale = 2 } }
        function obj:IsValid() return true end
        function obj:GetFullName() return "Mock /Game/Test.Obj" end
        function obj:GetClass()
            return { GetFName = function() return { ToString = function() return "MockClass" end } end }
        end
        local patch, perr = Mod.safe.patchProperty(obj, "Value", 25)
        T.truthy(patch, tostring(perr)); eq(obj.Value, 25); eq(patch:isActive(), true)
        eq(patch:restore(), true); eq(obj.Value, 10); eq(patch:isActive(), false)
        eq(patch:restore(), false, "repeated restore is safe")
    end)
    Key, RegisterKeyBind, UnregisterKeyBind, ExecuteInGameThread = sK, sR, sU, sE
    assert(ok, err)
end)

test("compat: Mod.data and Mod.storage stay distinct and Mod.apiVersion matches the release", function()
    local Mod = newMod("CompatDistinct")
    eq(Mod.apiVersion, require("core.version"))
    eq(require("core.version"), "1.5.0")
    eq(Mod.data.set("plain", 1), true)
    local store = assert(Mod.storage.open({ name = "versioned", version = 1, defaults = { plain = 0 } }))
    eq(store:get("plain"), 0)
    store:set("plain", 2)
    eq(Mod.data.get("plain"), 1, "Mod.data and Mod.storage must not alias each other")
    eq(store:get("plain"), 2)
    store:close()
end)

test("compat: facade config, require, callbacks, toast and loader conflict text", function()
    local modenv = require("core.modenv")
    local conflictsMod = require("core.conflicts")
    local settings = { speed = 1 }
    local m = { id = "CompatFacade", name = "CompatFacade", version = "1", dir = T.tmpdir(),
        handlers = { config = {}, title = {} }, dependencies = {}, enabled = true, cleanups = {} }
    local api = {
        fs = fs,
        getSetting = function(_, key) return settings[key] end,
        setSetting = function(_, key, value) settings[key] = value; return true end,
        storageRoot = T.tmpdir(),
    }
    local _, Mod = modenv.create(m, api)
    eq(Mod.config.get("speed"), 1)
    eq(Mod.config.set("speed", 2), true)
    eq(Mod.config.get("speed"), 2)
    local changed = 0
    Mod.onConfigChanged(function(key, value) changed = changed + 1 end)
    eq(Mod.config.set("speed", 3), true)
    eq(changed, 0, "config.set must not call this mod's onConfigChanged")
    m.handlers.config[1]("speed", 3)
    eq(changed, 1)
    local titled = nil
    Mod.onTitleScreen(function(widget) titled = widget end)
    m.handlers.title[1]("WB_Title")
    eq(titled, "WB_Title")
    T.write(m.dir .. "lib.lua", "return { value = 42 }")
    eq(Mod.require("lib").value, 42)
    local okReq, errReq = pcall(Mod.require, "../bad")
    T.falsy(okReq); T.contains(tostring(errReq), "invalid module name")

    eq(#Mod.game.keys.list(), 3)
    local gameEvents = require("api.game")
    local gameSouls = require("api.game_souls")
    local coinHookPre
    local function deliverEvent(name)
        if name == "coinsChanging" then
            T.truthy(type(coinHookPre) == "function", "coinsChanging hook must be installed")
            local value = 1
            coinHookPre(nil, { get = function() return value end,
                set = function(v) value = v end })
        else
            gameEvents.bus.emit(name, 1, "compat")
        end
    end
    local savedRegisterHook, savedUnregisterHook = rawget(_G, "RegisterHook"), rawget(_G, "UnregisterHook")
    _G.RegisterHook = function(path, pre)
        if path == gameSouls.PATHS.addCoinHook then coinHookPre = pre end
        return 1, 2
    end
    _G.UnregisterHook = function() return true end
    local function counterHandler(counter)
        return function() counter.n = counter.n + 1 end
    end
    local function expectEventOff(name, eventOk, eventOff, counter)
        T.truthy(eventOk, name .. ": " .. tostring(eventOff))
        T.truthy(type(eventOff) == "function", name .. " must return an unsubscribe function")
        deliverEvent(name)
        T.eq(counter.n, 1, name .. " handler must receive a delivery before unsubscribing")
        local removed = eventOff()
        T.truthy(removed == true, name .. " unsubscribe must return true when it detaches")
        T.falsy(eventOff(), name .. " repeated unsubscribe must be false")
        deliverEvent(name)
        T.eq(counter.n, 1, name .. " delivery must stop after unsubscribing")
    end
    local c1, c2, c3, c4, c5 = { n = 0 }, { n = 0 }, { n = 0 }, { n = 0 }, { n = 0 }
    local c6, c7, c8, c9, c10 = { n = 0 }, { n = 0 }, { n = 0 }, { n = 0 }, { n = 0 }
    local eventOk, eventOff
    eventOk, eventOff = pcall(function() return Mod.game.on("coinsChanging", counterHandler(c1)) end)
    expectEventOff("coinsChanging", eventOk, eventOff, c1)
    eventOk, eventOff = pcall(function() return Mod.game.on("alcoholChanged", counterHandler(c2)) end)
    expectEventOff("alcoholChanged", eventOk, eventOff, c2)
    eventOk, eventOff = pcall(function() return Mod.game.on("battleEnd", counterHandler(c3)) end)
    expectEventOff("battleEnd", eventOk, eventOff, c3)
    eventOk, eventOff = pcall(function() return Mod.game.on("bunny", counterHandler(c4)) end)
    expectEventOff("bunny", eventOk, eventOff, c4)
    eventOk, eventOff = pcall(function() return Mod.game.on("cardTierChanged", counterHandler(c5)) end)
    expectEventOff("cardTierChanged", eventOk, eventOff, c5)
    eventOk, eventOff = pcall(function() return Mod.game.on("dialogue", counterHandler(c6)) end)
    expectEventOff("dialogue", eventOk, eventOff, c6)
    eventOk, eventOff = pcall(function() return Mod.game.on("gameStart", counterHandler(c7)) end)
    expectEventOff("gameStart", eventOk, eventOff, c7)
    eventOk, eventOff = pcall(function() return Mod.game.on("lineup", counterHandler(c8)) end)
    expectEventOff("lineup", eventOk, eventOff, c8)
    eventOk, eventOff = pcall(function() return Mod.game.on("roundChange", counterHandler(c9)) end)
    expectEventOff("roundChange", eventOk, eventOff, c9)
    eventOk, eventOff = pcall(function() return Mod.game.on("soulAcquired", counterHandler(c10)) end)
    expectEventOff("soulAcquired", eventOk, eventOff, c10)
    T.falsy(pcall(Mod.game.on, "notAnEvent", function() end))
    T.falsy(pcall(Mod.game.on, "coinsChanging", "nope"))
    rawset(_G, "RegisterHook", savedRegisterHook)
    rawset(_G, "UnregisterHook", savedUnregisterHook)
    local savedFindAll = rawget(_G, "FindAllOf")
    _G.FindAllOf = function() return {} end
    local okDrink, errDrink = Mod.game.drinks.unlock(999999)
    _G.FindAllOf = savedFindAll
    eq(okDrink, false); T.truthy(type(errDrink) == "string")
    local okMod, errMod = Mod.game.tricks.modify(999999, { nonsense = 1 })
    eq(okMod, false); T.contains(errMod, "no known fields")
    eq(Mod.ui.toast("h38 facade toast", 0.1), true)

    local run = Mod.run
    T.truthy(run)
    eq(type(run.id()), "string")
    eq(run.set("gold", 5), true)
    eq(run.get("gold"), 5)
    eq(run.all().gold, 5)
    eq(run.delete("gold"), true)
    eq(run.get("gold"), nil)
    local resets = 0
    local offReset = run.onReset(function(ctx) resets = resets + 1 end)
    T.truthy(run.reset("manual"))
    eq(resets, 1)
    T.truthy(offReset() == true); T.falsy(offReset())
    eq(run.onGameStart({ level = 3, round = 2 }), true)
    eq(run.onGameStart({}), false)
    run.close()
    eq(#run.handlers, 0)

    local text, lerr = Mod.loader.conflictText()
    eq(text, nil); T.contains(lerr, "loader registry is unavailable")
    local c = conflictsMod.new()
    eq(c.claim("drink", 9999, "A"), true)
    eq(c.claim("drink", 9999, "B"), false)
    local m2 = { id = "CompatConflicts", name = "CompatConflicts", version = "1", dir = T.tmpdir(),
        handlers = { config = {}, title = {} }, dependencies = {}, enabled = true, cleanups = {} }
    local api2 = {
        fs = fs, getSetting = function() return nil end, setSetting = function() return true end,
        shared = { registry = { conflictReport = function() return c.report() end } },
    }
    local _, Mod2 = modenv.create(m2, api2)
    local report = Mod2.loader.conflictText()
    T.contains(report, "CONFLICT drink '9999': A, B")
    T.contains(report, "1 conflict(s)")

    local drained, drainErr = require("core.ownership").drain(m.cleanups)
    T.truthy(drained, tostring(drainErr))
    local drained2, drainErr2 = require("core.ownership").drain(m2.cleanups)
    T.truthy(drained2, tostring(drainErr2))
end)

test("compat: Mod.gameThread and Mod.nextTick cancel before queued callbacks run", function()
    local sD, sE = rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    local queued = {}
    ExecuteWithDelay = function(ms, fn) queued[#queued + 1] = fn end
    ExecuteInGameThread = function(fn) queued[#queued + 1] = fn end
    local ok, err = pcall(function()
        local Mod = newMod("CompatScheduling")
        local ran = 0
        local gh = Mod.gameThread(function() ran = ran + 1 end)
        eq(gh:isActive(), true); gh:cancel(); eq(gh:isActive(), false)
        local nh = Mod.nextTick(function() ran = ran + 1 end)
        eq(nh:isActive(), true); nh:cancel(); eq(nh:isActive(), false)
        local gh2 = Mod.gameThread(function() ran = ran + 10 end)
        local nh2 = Mod.nextTick(function() ran = ran + 100 end)
        local q = queued; queued = {}
        for _, fn in ipairs(q) do fn() end
        eq(ran, 110)
        eq(gh2:isActive(), false); eq(nh2:isActive(), false)
        local badOk = pcall(Mod.gameThread, "x")
        eq(badOk, false)
    end)
    ExecuteWithDelay, ExecuteInGameThread = sD, sE
    assert(ok, err)
end)
