-- Tests for api/game_souls.lua (souls, player stats, keys, coinsChanging) and api/run_state.lua (Mod.run).
local soulsMod = require("api.game_souls")
local runMod = require("api.run_state")
local dataMod = require("api.moddata")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local function logged(sub)
    for _, l in ipairs(T.logs) do if l:find(sub, 1, true) then return true end end
    return false
end

-- Runs fn with the given globals temporarily installed; always restores them.
local function withGlobals(values, fn)
    local saved = {}
    for k, v in pairs(values) do saved[k] = rawget(_G, k); rawset(_G, k, v) end
    local ok, err = pcall(fn)
    for k in pairs(values) do rawset(_G, k, saved[k]) end
    if not ok then error(err, 0) end
end

local function shortOf(full)
    return (full:match("([^/%.]+)$") or full)
end

local function mkObj(full, fields)
    local o = {
        _full = full,
        IsValid = function() return true end,
        GetFullName = function() return full end,
        GetFName = function() return { ToString = function() return shortOf(full) end } end,
        GetOuter = function() return {} end,
    }
    for k, v in pairs(fields or {}) do o[k] = v end
    return o
end

local function soulAsset(name, fields)
    local full = "/Game/Bacchus/Gameplay/Soul/" .. name .. "." .. name
    return mkObj(full, fields)
end

local function fakeEnum()
    return { WallMirror = 1, ToiletMirror = 2 }
end

local function normalize(s) return soulsMod.normalizeSoulDef(s) end
local function patch(p) return soulsMod.normalizeSoulPatch(p) end

-----------------------------------------------------------------------------------------------
-- pure helpers
-----------------------------------------------------------------------------------------------
test("souls: parse asset names and build text keys", function()
    local p = soulsMod.parseAssetName("/Game/Bacchus/Gameplay/Soul/DA_Soul_Unique_Greed_01.DA_Soul_Unique_Greed_01")
    eq(p.asset, "DA_Soul_Unique_Greed_01")
    eq(p.kind, "Unique"); eq(p.base, "Greed"); eq(p.tier, "01"); eq(p.upperBase, "GREED")
    eq(soulsMod.textKeyFor("DA_Soul_Common_LostSoul_02", "NAME"), "SOULS_COMMON_LOSTSOUL02_NAME")
    eq(soulsMod.textKeyFor("DA_Soul_Special_Silver", "TEXT"), "SOULS_SPECIAL_SILVER_TEXT")
    local id = soulsMod.deriveId("DA_Soul_Unique_Greed_01")
    T.truthy(id >= 100000 and id <= 999999)
    eq(soulsMod.deriveId("DA_Soul_Unique_Greed_01"), id)
end)

test("souls: spawn and duration aliases", function()
    eq(soulsMod.spawnName("bar"), "WallMirror")
    eq(soulsMod.spawnName("restroom"), "ToiletMirror")
    eq(soulsMod.spawnName("wall_mirror"), "WallMirror")
    eq(soulsMod.spawnName(7), 7)
    eq(soulsMod.spawnName(""), nil)
    eq(soulsMod.durationName(nil), "permanent")
    eq(soulsMod.durationName("next_round"), "nextRound")
    eq(soulsMod.durationName("temporary"), "nextRound")
    eq(soulsMod.durationName("nonsense"), nil)
end)

test("souls: definition validation and defaults", function()
    local d = assert(normalize({ id = 2001, name = "Test Soul" }))
    eq(d.price, 50); eq(d.spawn, "ToiletMirror"); eq(d.duration, "permanent"); eq(d.enabled, true)
    local _, e1 = normalize({ id = 50, name = "x" }); T.contains(e1, "out of range")
    local _, e2 = normalize({ id = 2001 }); T.contains(e2, "name")
    local _, e3 = normalize({ id = 2001, name = "x", price = -1 }); T.contains(e3, "price")
    local _, e4 = normalize({ id = 2001, name = "x", duration = "forever" }); T.contains(e4, "duration")
    local _, e5 = normalize({ id = 2001, name = "x", onSwallow = 1 }); T.contains(e5, "onSwallow")
    local _, linkError = normalize({ id = 2001, name = "x", unlocksDrink = math.huge })
    T.contains(linkError, "unlocksDrink")
    local d2 = assert(normalize({ id = 2001, name = "x", spawn = "bar", duration = "nextRound", extra = 1 }))
    eq(d2.spawn, "WallMirror"); eq(d2.extra, nil)
    local p = assert(patch({ price = 10, spawn = "bar", duration = "next_round", junk = 1 }))
    eq(p.price, 10); eq(p.spawn, "WallMirror"); eq(p.duration, "nextRound"); eq(p.junk, nil)
    local _, e6 = patch({ junk = 1 }); T.contains(e6, "no known fields")
    local _, e7 = patch({ spawn = "" }); T.contains(e7, "spawn")
end)

-----------------------------------------------------------------------------------------------
-- souls: list/get/modify
-----------------------------------------------------------------------------------------------
test("souls: list and get by id, name and path", function()
    soulsMod._clear()
    local greed = soulAsset("DA_Soul_Unique_Greed_01", {
        SoulID = 101, SoulName = "Greed", Price = 50, SpawnPoint = 2, bPermanent = true,
        SoulDescription = "Avarice incarnate",
    })
    local silver = soulAsset("DA_Soul_Special_Silver", {
        SoulID = 201, SoulName = "Silver Soul", Price = 0, SpawnPoint = 1, bPermanent = true,
    })
    withGlobals({
        FindAllOf = function(cls) if cls == "BCS_SoulDataAsset" then return { greed, silver } end end,
        GetEnum = function() return fakeEnum() end,
        FText = function(s) return { ToString = function() return s end } end,
    }, function()
        local g = soulsMod.forMod({ id = "M", dir = "Mods/M/", enabled = true }, {}, {})
        local list = g.souls.list()
        eq(#list, 2); eq(list[1].id, 101); eq(list[2].id, 201)
        eq(list[1].name, "Greed"); eq(list[1].price, 50); eq(list[1].spawn, "ToiletMirror")
        eq(list[1].duration, "permanent"); eq(list[2].spawn, "WallMirror")
        eq(g.souls.get(101).name, "Greed")
        eq(g.souls.get("Greed").id, 101)
        eq(g.souls.get("DA_Soul_Special_Silver").id, 201)
        eq(g.souls.get("Silver Soul").id, 201)
        local missing, err = g.souls.get("nothing")
        eq(missing, nil); T.contains(err, "not found")
    end)
end)

test("souls: modify writes price/spawn/duration and rejects bad patches", function()
    soulsMod._clear()
    local greed = soulAsset("DA_Soul_Unique_Greed_01", {
        SoulID = 101, SoulName = "Greed", Price = 50, SpawnPoint = 2,
        bPermanent = true, bNextRoundOnly = false,
    })
    local hooks = {}
    withGlobals({
        FindAllOf = function() return { greed } end,
        GetEnum = function() return fakeEnum() end,
        FText = function(s) return { ToString = function() return s end } end,
        ExecuteInGameThread = function(fn) fn() end,
        RegisterHook = function(path, pre, post)
            local entry = hooks[path]
            if not entry then
                entry = { pres = {}, posts = {} }
                entry.pre = function(...) for _, f in ipairs(entry.pres) do f(...) end end
                entry.post = function(...) for _, f in ipairs(entry.posts) do f(...) end end
                hooks[path] = entry
            end
            if type(pre) == "function" then entry.pres[#entry.pres + 1] = pre end
            if type(post) == "function" then entry.posts[#entry.posts + 1] = post end
        end,
    }, function()
        local g = soulsMod.forMod({ id = "M", dir = "Mods/M/", enabled = true }, {}, {})
        T.truthy(g.souls.modify("Greed", { price = 99, spawn = "bar", duration = "nextRound" }))
        eq(greed.Price, 99); eq(greed.SpawnPoint, 1); eq(greed.bPermanent, false); eq(greed.bNextRoundOnly, true)
        -- the patch is re-applied when a battle starts
        greed.Price = 50
        local start = hooks["/Script/Bacchus.BCS_MainGameSubsystem:Start"]
        T.truthy(start, "start hook was not registered")
        start.post(); eq(greed.Price, 99)
        local ok, err = g.souls.modify("Greed", { spawn = "Nowhere" })
        eq(ok, false); T.contains(err, "spawn")
        greed.SpawnPoint = 7
        start.post(); eq(greed.SpawnPoint, 7) -- the failed patch was not kept
        local ok2, err2 = g.souls.modify("Greed", { nonsense = 1 })
        eq(ok2, false); T.contains(err2, "no known fields")
        local ok3 = g.souls.modify("Missing", { price = 1 })
        eq(ok3, false)
    end)
end)

-----------------------------------------------------------------------------------------------
-- souls: add / clone / register
-----------------------------------------------------------------------------------------------
test("souls: add clones a template and registers it", function()
    soulsMod._clear()
    local assets = {}
    local greed = soulAsset("DA_Soul_Unique_Greed_01", {
        SoulID = 101, SoulName = "Greed", Price = 50, SpawnPoint = 2, bPermanent = true,
    })
    assets[1] = greed
    local class = mkObj("/Script/Bacchus.BCS_SoulDataAsset", {})
    local added
    local cache = {
        Find = function(_, k) return nil end,
        Add = function(_, k, v) added = { k, v } end,
    }
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", { SoulCache = cache })
    withGlobals({
        FindAllOf = function() return assets end,
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end,
        StaticFindObject = function(path) if path == "/Script/Bacchus.BCS_SoulDataAsset" then return class end end,
        StaticConstructObject = function(_, _, _, _, _, _, _, tmpl)
            local o = mkObj("/Game/Bacchus/Gameplay/Soul/PNDM_Soul_2001.PNDM_Soul_2001", {})
            for k, v in pairs(tmpl) do
                if type(v) ~= "function" and k ~= "_full" then o[k] = v end
            end
            assets[#assets + 1] = o
            return o
        end,
        GetEnum = function() return fakeEnum() end,
        FText = function(s) return { ToString = function() return s end } end,
        FName = function(s) return { ToString = function() return s end } end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local g = soulsMod.forMod({ id = "M", dir = "Mods/M/", enabled = true }, {}, {})
        local ok, err = g.souls.add({ id = 2001, name = "Made Up", description = "test", price = 25,
            spawn = "bar", duration = "nextRound", template = "Greed" })
        eq(ok, true, tostring(err))
        T.truthy(added, "soul was not added to the progress cache")
        eq(added[1], 2001)
        local clone = added[2]
        eq(clone.SoulID, 2001)
        eq(clone.SoulName:ToString(), "Made Up")
        eq(clone.Price, 25); eq(clone.SpawnPoint, 1); eq(clone.bPermanent, false)
        local info = g.souls.get(2001)
        eq(info.custom, true); eq(info.loaded, true); eq(info.name, "Made Up")
        eq(#g.souls.list(), 2)
        -- same mod may replace, another mod may not take the id
        T.truthy(g.souls.add({ id = 2001, name = "Made Up v2" }))
        local other = soulsMod.forMod({ id = "Other", dir = "Mods/O/", enabled = true }, {}, {})
        local ok2, err2 = other.souls.add({ id = 2001, name = "Clash" })
        eq(ok2, false); T.contains(err2, "already used")
    end)
end)

test("souls: custom clone without an id field keeps the requested id", function()
    soulsMod._clear()
    local assets = {}
    local template = soulAsset("DA_Soul_Common_Test_01", { SoulName = "Template", Price = 50, bPermanent = true })
    assets[1] = template
    local class = mkObj("/Script/Bacchus.BCS_SoulDataAsset", {})
    local cache = { Find = function() return nil end, Add = function() end }
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", { SoulCache = cache })
    withGlobals({
        FindAllOf = function() return assets end,
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end,
        StaticFindObject = function(path) if path == "/Script/Bacchus.BCS_SoulDataAsset" then return class end end,
        StaticConstructObject = function(_, _, _, _, _, _, _, tmpl)
            -- deliberately no SoulID/ID field on the clone
            local o = mkObj("/Game/Bacchus/Gameplay/Soul/PNDM_Soul_2002.PNDM_Soul_2002", { SoulName = tmpl.SoulName })
            assets[#assets + 1] = o
            return o
        end,
        FText = function(s) return { ToString = function() return s end } end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local g = soulsMod.forMod({ id = "M", dir = "Mods/M/", enabled = true }, {}, {})
        T.truthy(g.souls.add({ id = 2002, name = "No Id", template = "Template" }))
        local info = g.souls.get(2002)
        eq(info.id, 2002); eq(info.path:find("PNDM_Soul_2002") ~= nil, true)
        local list = g.souls.list()
        local found = 0
        for _, e in ipairs(list) do if e.id == 2002 then found = found + 1 end end
        eq(found, 1)
    end)
end)

test("souls: modify before realization updates the definition", function()
    soulsMod._clear()
    withGlobals({
        RegisterHook = function() end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local g = soulsMod.forMod({ id = "M", dir = "Mods/M/", enabled = true }, {}, {})
        T.truthy(g.souls.add({ id = 2003, name = "Later", price = 50 }))
        local info = g.souls.get(2003)
        eq(info.loaded, false)
        T.truthy(g.souls.modify(2003, { price = 5, duration = "nextRound" }))
        eq(g.souls.get(2003).price, 5)
        eq(g.souls.get(2003).duration, "nextRound")
    end)
end)

-----------------------------------------------------------------------------------------------
-- souls: onSwallow hook and polling
-----------------------------------------------------------------------------------------------
test("souls: onSwallow hook context and error isolation", function()
    soulsMod._clear()
    local assets = {}
    local greed = soulAsset("DA_Soul_Unique_Greed_01", { SoulID = 101, SoulName = "Greed", Price = 50, bPermanent = true })
    assets[1] = greed
    local class = mkObj("/Script/Bacchus.BCS_SoulDataAsset", {})
    local cache = { Find = function() return nil end, Add = function() end }
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", { SoulCache = cache })
    local hooks = {}
    local seen = {}
    withGlobals({
        FindAllOf = function() return assets end,
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end,
        StaticFindObject = function(path) if path == "/Script/Bacchus.BCS_SoulDataAsset" then return class end end,
        StaticConstructObject = function(_, _, _, _, _, _, _, tmpl)
            local o = mkObj("/Game/Bacchus/Gameplay/Soul/PNDM_Soul_2001.PNDM_Soul_2001", {})
            for k, v in pairs(tmpl) do if type(v) ~= "function" and k ~= "_full" then o[k] = v end end
            assets[#assets + 1] = o
            return o
        end,
        RegisterHook = function(path, pre, post)
            local entry = hooks[path]
            if not entry then
                entry = { pres = {}, posts = {} }
                entry.pre = function(...) for _, f in ipairs(entry.pres) do f(...) end end
                entry.post = function(...) for _, f in ipairs(entry.posts) do f(...) end end
                hooks[path] = entry
            end
            if type(pre) == "function" then entry.pres[#entry.pres + 1] = pre end
            if type(post) == "function" then entry.posts[#entry.posts + 1] = post end
        end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local g = soulsMod.forMod({ id = "M", dir = "Mods/M/", enabled = true }, {}, {})
        T.truthy(g.souls.add({ id = 2001, name = "Soul A", onSwallow = function(ctx)
            seen[#seen + 1] = { id = ctx.id, source = ctx.source, name = ctx.soul.name }
        end }))
        g.souls.on("swallow", function() error("listener boom") end)
        local hook = hooks["/Script/Bacchus.BCS_PlayerProgressSubsystem:AcquireSoul"]
        T.truthy(hook, "acquisition hook was not registered")
        local clone = assets[2]
        hook.pre(nil, { get = function() return clone end })
        eq(#seen, 1); eq(seen[1].id, 2001); eq(seen[1].source, "hook"); eq(seen[1].name, "Soul A")
        T.truthy(logged("onSwallow"))
        local ok = pcall(hook.pre, nil, { get = function() return clone end })
        eq(ok, true)
    end)
end)

test("souls: polling finds custom souls in a progress container", function()
    soulsMod._clear()
    local assets = {}
    local greed = soulAsset("DA_Soul_Unique_Greed_01", { SoulID = 101, SoulName = "Greed", Price = 50, bPermanent = true })
    assets[1] = greed
    local class = mkObj("/Script/Bacchus.BCS_SoulDataAsset", {})
    local owned = {}
    local cache = { Find = function() return nil end, Add = function() end }
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", { SoulCache = cache, OwnedSouls = owned })
    local hooks = {}
    local fired = 0
    withGlobals({
        FindAllOf = function() return assets end,
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end,
        StaticFindObject = function(path) if path == "/Script/Bacchus.BCS_SoulDataAsset" then return class end end,
        StaticConstructObject = function(_, _, _, _, _, _, _, tmpl)
            local o = mkObj("/Game/Bacchus/Gameplay/Soul/PNDM_Soul_2001.PNDM_Soul_2001", {})
            for k, v in pairs(tmpl) do if type(v) ~= "function" and k ~= "_full" then o[k] = v end end
            assets[#assets + 1] = o
            return o
        end,
        RegisterHook = function(path, pre, post)
            local entry = hooks[path]
            if not entry then
                entry = { pres = {}, posts = {} }
                entry.pre = function(...) for _, f in ipairs(entry.pres) do f(...) end end
                entry.post = function(...) for _, f in ipairs(entry.posts) do f(...) end end
                hooks[path] = entry
            end
            if type(pre) == "function" then entry.pres[#entry.pres + 1] = pre end
            if type(post) == "function" then entry.posts[#entry.posts + 1] = post end
        end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local g = soulsMod.forMod({ id = "M", dir = "Mods/M/", enabled = true }, {}, {})
        g.souls.add({ id = 2001, name = "Polled", onSwallow = function() fired = fired + 1 end })
        local clone = assets[2]
        owned.GetArrayNum = function() return 1 end
        owned[1] = clone
        soulsMod._pollSwallowed("poll")
        eq(fired, 1)
        soulsMod._pollSwallowed("poll")
        eq(fired, 1) -- de-duplicated
        owned[1] = nil
        soulsMod._pollSwallowed("poll")
        owned[1] = clone
        soulsMod._pollSwallowed("poll")
        eq(fired, 2) -- fires again after the soul disappeared (new run / reset)
    end)
end)

local function withDrinkBindings(fn)
    local drinksExt = require("api.game_drinks_ext")
    local lifecycle = require("api.lifecycle")
    soulsMod._clear()
    drinksExt._reset()
    local hooks, assets, drinks, unlocks = {}, {}, {}, {}
    local template = soulAsset("DA_Soul_Unique_Greed_01", { SoulID = 101, bPermanent = true })
    assets[1] = template
    local reset
    local previous = lifecycle.setShared({
        on = function(_, event, handler)
            eq(event, "runReset")
            reset = handler
            return function() reset = nil end
        end,
    })
    local function swallow(soul, result)
        local hook = hooks[soulsMod.PATHS.swallowHooks[2]]
        hook.pre(nil, { get = function() return soul end })
        hook.post(nil, { getReturn = function() return result end })
    end
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", { AddSoul = function(_, soul)
        swallow(soul) -- the fallback registration method also has an acquisition hook
    end })
    local function facade(id)
        local mod = { id = id, enabled = true, cleanups = {} }
        local Mod = { game = { drinks = {} } }
        function Mod.game.drinks.add(def)
            drinks[def.id] = { id = def.id, unlocked = def.unlock ~= false }
            return true
        end
        function Mod.game.drinks.get(id) return drinks[id] end
        function Mod.game.drinks.unlock(id)
            unlocks[#unlocks + 1] = id
            if not drinks[id] then return false, "drink not ready" end
            drinks[id].unlocked = true
            return true
        end
        local d = drinksExt.forMod(mod, {}, Mod).drinks
        for k, v in pairs(d) do Mod.game.drinks[k] = v end
        soulsMod.forMod(mod, {}, Mod)
        return Mod.game, mod
    end
    local ok, err = pcall(withGlobals, {
        FindAllOf = function(cls) if cls == "BCS_SoulDataAsset" then return assets end end,
        FindFirstOf = function(cls) if cls == "BCS_PlayerProgressSubsystem" then return pp end end,
        StaticFindObject = function() return template end,
        StaticConstructObject = function(_, _, name)
            local o = soulAsset(name, { SoulID = 101, bPermanent = true })
            assets[#assets + 1] = o
            return o
        end,
        FName = function(name) return name end,
        RegisterHook = function(path, pre, post)
            local entry = hooks[path]
            if not entry then
                entry = { pres = {}, posts = {} }
                entry.pre = function(...) for _, f in ipairs(entry.pres) do f(...) end end
                entry.post = function(...) for _, f in ipairs(entry.posts) do f(...) end end
                hooks[path] = entry
            end
            if type(pre) == "function" then entry.pres[#entry.pres + 1] = pre end
            if type(post) == "function" then entry.posts[#entry.posts + 1] = post end
        end,
        ExecuteInGameThread = function(f) f() end,
    }, function()
        fn(facade, swallow, unlocks, drinks, function() reset() end, function()
            hooks[soulsMod.PATHS.startHook].post()
        end, template)
    end)
    soulsMod._clear()
    drinksExt._reset()
    lifecycle.setShared(previous)
    if not ok then error(err, 0) end
end

test("souls: forward bindings honor explicit initial lock in either mod order", function()
    withDrinkBindings(function(facade, swallow, unlocks, drinks, _, start)
        local soul, drink = facade("SoulMod"), facade("DrinkMod")
        assert(drink.drinks.add({ id = 3010, name = "Drink first", unlock = false }))
        assert(drink.drinks.add({ id = 3011, name = "Already unlocked" }))
        assert(soul.souls.add({ id = 2010, name = "Soul A", unlocksDrink = 3010 }))
        assert(soul.souls.add({ id = 2011, name = "Soul B", unlocksDrink = 3011 }))
        assert(soul.souls.add({ id = 2012, name = "Missing drink", unlocksDrink = 3012 }))
        start()
        start()
        local warnings = 0
        for _, line in ipairs(T.logs) do
            if line:find("soul 2012 links to missing drink 3012", 1, true) then warnings = warnings + 1 end
        end
        eq(warnings, 1)
        eq(#unlocks, 0) -- registration and start are not acquisitions
        eq(drinks[3010].unlocked, false)
        eq(drinks[3011].unlocked, true)
        swallow(soul.souls.get(2010).object, false)
        eq(#unlocks, 0)
        swallow(soul.souls.get(2010).object)
        eq(unlocks[1], 3010)
        eq(drinks[3010].unlocked, true)
        swallow(soul.souls.get(2012).object)
        eq(#unlocks, 2) -- missing target, pending a retry
        assert(drink.drinks.add({ id = 3012, name = "Late drink", unlock = false }))
        eq(unlocks[3], 3012)
        eq(drinks[3012].unlocked, true)
    end)
end)

test("souls: duplicate bindings deduplicate attempts and pending work expires on run reset", function()
    withDrinkBindings(function(facade, swallow, unlocks, drinks, reset, start)
        local soul = facade("SoulMod")
        local drink, drinkMod = facade("DrinkMod")
        -- The reverse declaration is valid before its soul exists.
        assert(drink.drinks.add({ id = 3020, name = "Both sides", unlockedBySoul = 2020 }))
        start()
        T.truthy(logged("drink 3020 links to missing soul 2020"))
        assert(soul.souls.add({ id = 2020, name = "Both sides", unlocksDrink = 3020 }))
        local obj = soul.souls.get(2020).object
        eq(drinks[3020].unlocked, false)
        swallow(obj)
        eq(#unlocks, 1)
        reset()
        start()
        eq(#unlocks, 1)
        drinks[3020].unlocked = false -- a fresh locked pool in the mock
        swallow(obj)
        eq(#unlocks, 2)
        eq(drinks[3020].unlocked, true)

        -- Replacing the drink drops its declaration; the soul-side declaration is independent.
        assert(drink.drinks.add({ id = 3020, name = "Soul side only", unlock = false }))
        swallow(obj)
        eq(#unlocks, 3)
        drinkMod.enabled = false
        for _, off in ipairs(drinkMod.cleanups) do off() end
        swallow(obj)
        eq(#unlocks, 3)

        assert(soul.souls.add({ id = 2021, name = "Pending", unlocksDrink = 3021 }))
        swallow(soul.souls.get(2021).object)
        eq(#unlocks, 4)
        reset()
        local late = facade("LateMod")
        assert(late.drinks.add({ id = 3021, name = "After reset", unlock = false }))
        eq(drinks[3021].unlocked, false)
        eq(#unlocks, 4)
    end)
end)

test("souls: reverse binding unlocks independently and skips temporary or unknown durations", function()
    withDrinkBindings(function(facade, swallow, unlocks, drinks, _, _, template)
        local drink, mod = facade("DrinkMod")
        assert(drink.drinks.add({ id = 3030, name = "Reverse only", unlockedBySoul = 101 }))
        assert(drink.drinks.add({ id = 3031, name = "Temporary", unlockedBySoul = 103 }))
        assert(drink.drinks.add({ id = 3032, name = "Unknown", unlockedBySoul = 104 }))
        swallow(soulAsset("DA_Soul_Common_Test_03", { SoulID = 103, bPermanent = false }))
        swallow(soulAsset("DA_Soul_Common_Test_04", { SoulID = 104 }))
        eq(#unlocks, 0)
        eq(drinks[3031].unlocked, false)
        eq(drinks[3032].unlocked, false)
        swallow(template)
        eq(unlocks[1], 3030)
        eq(drinks[3030].unlocked, true)
        for _, off in ipairs(mod.cleanups) do off() end
        swallow(template)
        eq(#unlocks, 1)
    end)
end)

-----------------------------------------------------------------------------------------------
-- player stats
-----------------------------------------------------------------------------------------------
test("player: read and write alcohol, max and lives", function()
    soulsMod._clear()
    local status = { AlcoholCurrent = 5, AlcoholMax = 15 }
    local drinker = mkObj("/Script/Bacchus.BCS_Drinker_Player", { DrinkerStatus = status })
    local pp
    pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
        lp = 2,
        GetMaxLP = function() return 5 end,
        GetLP = function(self) return self.lp end,
        SetLP = function(_, n) pp.lp = n end,
        GetAlcoholMax = function() return 15 end,
        SetAlcoholMax = function(_, n) pp.max = n end,
        GetCoin = function() return 100 end,
        GetPlayerLevel = function() return 4 end,
        GetCurrentGameLevel = function() return 2 end,
        GetCurrentRoundIndex = function() return 3 end,
    })
    withGlobals({
        FindFirstOf = function(cls)
            if cls == "BCS_PlayerProgressSubsystem" then return pp end
            if cls == "BCS_Drinker_Player" then return drinker end
        end,
    }, function()
        local g = soulsMod.forMod({ id = "P", dir = "Mods/P/", enabled = true }, {}, {})
        local st = g.player.get()
        eq(st.alcohol, 5); eq(st.alcoholMax, 15); eq(st.lives, 2); eq(st.coins, 100); eq(st.level, 2); eq(st.round, 3)
        T.truthy(g.player.setAlcohol(99)); eq(status.AlcoholCurrent, 15)
        T.truthy(g.player.setAlcohol(-4)); eq(status.AlcoholCurrent, 0)
        T.truthy(g.player.setAlcoholMax(20)); eq(pp.max, 20)
        T.truthy(g.player.addLives(1)); eq(pp.lp, 3)
        T.truthy(g.player.setLives(0)); eq(pp.lp, 0)
    end)
end)

test("player: lives fallback uses zero-argument DecreaseLP and verifies read-back", function()
    soulsMod._clear()
    local calls = 0
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
        lp = 3,
        GetMaxLP = function() return 5 end,
        GetLP = function(self) return self.lp end,
        DecreaseLP = function(self, ...)
            eq(select("#", ...), 0, "native DecreaseLP takes no arguments")
            calls = calls + 1
            self.lp = self.lp - 1
        end,
    })
    local bare = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
        lp = 2,
        GetMaxLP = function() return 5 end,
        GetLP = function(self) return self.lp end,
    })
    local current = pp
    withGlobals({ FindFirstOf = function() return current end }, function()
        local g = soulsMod.forMod({ id = "P", dir = "Mods/P/", enabled = true }, {}, {})
        T.truthy(g.player.setLives(1)); eq(pp.lp, 1); eq(calls, 2)
        T.truthy(g.player.setLives(0)); eq(pp.lp, 0); eq(calls, 3)
        T.truthy(g.player.setLives(0)); eq(pp.lp, 0); eq(calls, 3) -- same target: no call
        current = bare
        local g2 = soulsMod.forMod({ id = "P2", dir = "Mods/P2/", enabled = true }, {}, {})
        local ok, err = g2.player.setLives(0); eq(ok, false); T.contains(err, "lives")
        local ok2, err2 = g2.player.setAlcohol(3); eq(ok2, false); T.contains(err2, "alcohol")
    end)
end)

test("player: lives fallback never claims full success on one-step or unchanged adapters", function()
    soulsMod._clear()
    -- Permissive adapter accepts surplus arguments, ignores them and steps by one.
    -- Old fallback called DecreaseLP(-diff) once and returned true with actual 2 (target 0).
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
        lp = 3,
        GetMaxLP = function() return 5 end,
        GetLP = function(self) return self.lp end,
        DecreaseLP = function(self, ...)
            local n = select("#", ...)
            self.calls = (self.calls or 0) + 1
            self.last_argc = n
            self.lp = math.max(0, self.lp - 1)
        end,
    })
    local current = pp
    withGlobals({ FindFirstOf = function() return current end }, function()
        local g = soulsMod.forMod({ id = "P", dir = "Mods/P/", enabled = true }, {}, {})
        T.truthy(g.player.setLives(0)); eq(pp.lp, 0); eq(pp.calls, 3); eq(pp.last_argc, 0)
        pp.lp, pp.calls = 5, 0
        T.truthy(g.player.addLives(-3)); eq(pp.lp, 2); eq(pp.calls, 3); eq(pp.last_argc, 0)
        -- Unchanged read-back must be a truthful failure, not success.
        local stuck = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
            lp = 3,
            GetMaxLP = function() return 5 end,
            GetLP = function(self) return self.lp end,
            DecreaseLP = function(self) self.calls = (self.calls or 0) + 1 end,
        })
        current = stuck
        local g3 = soulsMod.forMod({ id = "P3", dir = "Mods/P3/", enabled = true }, {}, {})
        local ok, err = g3.player.setLives(0)
        eq(ok, false); T.contains(err, "read-back mismatch"); eq(stuck.lp, 3); eq(stuck.calls, 1)
        -- A throwing call is an invocation failure with no side effect.
        local bad = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
            lp = 3,
            GetMaxLP = function() return 5 end,
            GetLP = function(self) return self.lp end,
            DecreaseLP = function() error("boom") end,
        })
        current = bad
        local g4 = soulsMod.forMod({ id = "P4", dir = "Mods/P4/", enabled = true }, {}, {})
        local ok2, err2 = g4.player.setLives(0)
        eq(ok2, false); T.contains(err2, "lives"); eq(bad.lp, 3)
        -- Partial progress reported by a false return is truthful failure, not clamp/success.
        local partial = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
            lp = 3,
            GetMaxLP = function() return 5 end,
            GetLP = function(self) return self.lp end,
            DecreaseLP = function(self)
                self.calls = (self.calls or 0) + 1
                self.lp = self.lp - 1
                return false
            end,
        })
        current = partial
        local g5 = soulsMod.forMod({ id = "P5", dir = "Mods/P5/", enabled = true }, {}, {})
        local ok3, err3 = g5.player.setLives(0)
        eq(ok3, false); T.contains(err3, "read-back mismatch"); eq(partial.lp, 2)
        -- DecreaseLP is not used to increase lives; zero diff makes no call.
        pp.lp, pp.calls = 3, 0
        current = pp
        local g6 = soulsMod.forMod({ id = "P6", dir = "Mods/P6/", enabled = true }, {}, {})
        local ok4 = g6.player.setLives(5)
        eq(ok4, false); eq(pp.lp, 3); eq(pp.calls, 0)
        T.truthy(g6.player.setLives(3)); eq(pp.calls, 0)
    end)
end)

test("player: lives set/add prefer SetLP/AddLP and verify read-back", function()
    soulsMod._clear()
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
        lp = 2,
        GetMaxLP = function() return 5 end,
        GetLP = function(self) return self.lp end,
        SetLP = function(self, n) self.calls = (self.calls or 0) + 1; self.lp = math.max(0, math.min(n, 5)) end,
    })
    local current = pp
    withGlobals({ FindFirstOf = function() return current end }, function()
        local g = soulsMod.forMod({ id = "P", dir = "Mods/P/", enabled = true }, {}, {})
        T.truthy(g.player.setLives(6)); eq(pp.lp, 5) -- intentional max clamp
        T.truthy(g.player.setLives(-3)); eq(pp.lp, 0)
        T.truthy(g.player.addLives(-2)); eq(pp.lp, 0) -- clamped at lower bound
        pp.lp = 4
        T.truthy(g.player.addLives(-3)); eq(pp.lp, 1)
        -- An accepted setter that leaves the readable field wrong is not full success.
        local lying = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
            lp = 4,
            GetMaxLP = function() return 5 end,
            GetLP = function(self) return self.lp end,
            SetLP = function() end,
        })
        current = lying
        local g2 = soulsMod.forMod({ id = "P2", dir = "Mods/P2/", enabled = true }, {}, {})
        local ok, err = g2.player.setLives(1)
        eq(ok, false); T.contains(err, "read-back mismatch"); eq(lying.lp, 4)
        -- AddLP route also verifies read-back.
        local lyingAdd = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
            lp = 4,
            GetMaxLP = function() return 5 end,
            GetLP = function(self) return self.lp end,
            AddLP = function(self, d) self.calls = (self.calls or 0) + 1; self.lp = self.lp + d end,
        })
        current = lyingAdd
        local g3 = soulsMod.forMod({ id = "P3", dir = "Mods/P3/", enabled = true }, {}, {})
        T.truthy(g3.player.setLives(2)); eq(lyingAdd.lp, 2); eq(lyingAdd.calls, 1)
        local stuckAdd = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
            lp = 4,
            GetMaxLP = function() return 5 end,
            GetLP = function(self) return self.lp end,
            AddLP = function() end,
        })
        current = stuckAdd
        local g4 = soulsMod.forMod({ id = "P4", dir = "Mods/P4/", enabled = true }, {}, {})
        local ok2, err2 = g4.player.setLives(2)
        eq(ok2, false); T.contains(err2, "read-back mismatch")
    end)
end)

-----------------------------------------------------------------------------------------------
-- keys / inventory flags
-----------------------------------------------------------------------------------------------
test("keys: progress flags, soul fallback and mod-defined flags", function()
    soulsMod._clear()
    local silver = soulAsset("DA_Soul_Special_Silver", { SoulID = 201, SoulName = "Silver", Price = 0 })
    local owned = { GetArrayNum = function() return 1 end, [1] = silver }
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {
        bHasSilverKey = true,
        bHasGoldKey = false,
        OwnedSouls = owned,
    })
    local Mod = { run = { get = function(key)
        if key == "key:MyFlag" then return true end
        if key == "key:OffFlag" then return false end
    end } }
    withGlobals({ FindFirstOf = function() return pp end }, function()
        local g = soulsMod.forMod({ id = "K", dir = "Mods/K/", enabled = true }, {}, Mod)
        eq(g.keys.has("Silver"), true)
        eq(g.keys.has("Gold"), false)
        eq(g.keys.has("MyFlag"), true)
        eq(g.keys.has("OffFlag"), false)
        eq(g.keys.has("Unknown"), false)
        local v, err = g.keys.has(""); eq(v, nil); T.contains(err, "name")
        T.truthy(logged("no readable flag"))
    end)
end)

test("keys: Silver is detected from an owned key soul", function()
    soulsMod._clear()
    local silver = soulAsset("DA_Soul_Special_Silver", { SoulID = 201, SoulName = "Silver", Price = 0 })
    local owned = { GetArrayNum = function() return 1 end, [1] = silver }
    local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", { OwnedSouls = owned })
    withGlobals({ FindFirstOf = function() return pp end }, function()
        local g = soulsMod.forMod({ id = "K", dir = "Mods/K/", enabled = true }, {}, {})
        eq(g.keys.has("Silver"), true)
        eq(g.keys.has("Gold"), false)
    end)
end)

-----------------------------------------------------------------------------------------------
-- coinsChanging
-----------------------------------------------------------------------------------------------
test("coins: pre-hook chains deltas and isolates errors", function()
    soulsMod._clear()
    local hooks = {}
    local Mod = { game = {
        events = { "gameStart" },
        on = function(name)
            if name ~= "coinsChanging" then error("unknown event " .. tostring(name)) end
        end,
    } }
    withGlobals({
        RegisterHook = function(path, pre, post)
            local entry = hooks[path]
            if not entry then
                entry = { pres = {}, posts = {} }
                entry.pre = function(...) for _, f in ipairs(entry.pres) do f(...) end end
                entry.post = function(...) for _, f in ipairs(entry.posts) do f(...) end end
                hooks[path] = entry
            end
            if type(pre) == "function" then entry.pres[#entry.pres + 1] = pre end
            if type(post) == "function" then entry.posts[#entry.posts + 1] = post end
        end,
        FText = function(s) return s end,
    }, function()
        local g = soulsMod.forMod({ id = "C", dir = "Mods/C/", enabled = true }, {}, Mod)
        local saw = {}
        local off1 = Mod.game.on("coinsChanging", function(delta, source)
            saw[#saw + 1] = source; return delta * 2
        end)
        Mod.game.on("coinsChanging", function(delta) return delta + 5 end)
        Mod.game.on("coinsChanging", function() error("bad handler") end)
        local param = { value = 10, get = function(self) return self.value end, set = function(self, v) self.value = v end }
        local hook = hooks["/Script/Bacchus.BCS_PlayerProgressSubsystem:AddCoin"]
        T.truthy(hook, "AddCoin hook was not registered")
        hook.pre(nil, param)
        eq(param.value, 25); eq(saw[1], "AddCoin")
        T.truthy(logged("coinsChanging handler failed"))
        T.truthy(off1())
        param.value = 10
        hook.pre(nil, param); eq(param.value, 15)
        local ev, has = Mod.game.events, false
        for _, n in ipairs(ev) do if n == "coinsChanging" then has = true end end
        T.truthy(has)
    end)
end)

-----------------------------------------------------------------------------------------------
-- Mod.run
-----------------------------------------------------------------------------------------------
local function fakeData()
    local values = {}
    return {
        values = values,
        get = function(k) return values[k] end,
        set = function(k, v) values[k] = v; return true end,
    }
end

test("run: persists through the real Mod.data debounce", function()
    local dir = T.tmpdir()
    local function open()
        return dataMod.new({ fs = fs, path = dir .. "data.json", id = "RunReal", schedule = function() end })
    end
    local data = open()
    local st = runMod.create({ data = data, now = function() return 7 end, id = "R" })
    st.set("a", 1)
    data.flush()
    local data2 = open()
    local st2 = runMod.create({ data = data2, now = function() return 7 end, id = "R" })
    eq(st2.get("a"), 1)
    st2.set("b", { x = 2 })
    data2.flush()
    local st3 = runMod.create({ data = open(), now = function() return 7 end, id = "R" })
    eq(st3.get("a"), 1); eq(st3.get("b").x, 2)
end)

test("run: get/set/persist and JSON validation", function()
    local data = fakeData()
    local now = 1000
    local st = runMod.create({ data = data, now = function() return now end, id = "R" })
    eq(st.id(), "1000#1")
    eq(st.get("a", 5), 5)
    eq(st.set("a", 1), true)
    st.set("b", { x = 1 })
    eq(st.get("a"), 1); eq(st.get("b").x, 1)
    local ok, err = st.set("bad", function() end)
    eq(ok, false); T.contains(err, "JSON")
    eq(pcall(st.set, "", 1), false)
    local again = runMod.create({ data = data, now = function() return now end, id = "R" })
    eq(again.id(), "1000#1"); eq(again.get("a"), 1); eq(again.get("b").x, 1)
    eq(st.all().a, 1)
    st.delete("a"); eq(st.get("a", "gone"), "gone")
    eq(type(st.started()), "number")
    T.truthy(type(st.handlers) == "table")
    local rec = st.load(); eq(rec.id, st.id())
    eq(st.track({ level = 2, round = 3 }), true)
    eq(st.track("bad"), false)
    st.close(); eq(#st.handlers, 0)
end)

test("run: manual reset starts a new id and notifies", function()
    local data = fakeData()
    local now = 1000
    local st = runMod.create({ data = data, now = function() return now end, id = "R" })
    st.set("x", 1)
    local events = {}
    local off = st.onReset(function(ctx) events[#events + 1] = ctx end)
    now = 2000
    local id = st.reset("manual")
    eq(id, "2000#2"); eq(st.id(), "2000#2"); eq(st.get("x"), nil)
    eq(events[1].reason, "manual"); eq(events[1].previousId, "1000#1"); eq(events[1].id, "2000#2")
    T.truthy(off())
    st.reset("manual"); eq(#events, 1)
end)

test("run: gameStart adopts the first position and resets on a later level 1 round 0", function()
    local st = runMod.create({ data = fakeData(), now = function() return 1 end, id = "R" })
    local resets = {}
    st.onReset(function(ctx) resets[#resets + 1] = ctx.reason end)
    T.truthy(st.onGameStart({ level = 1, round = 0 }))
    eq(#resets, 0) -- first gameStart of the process: establishes the run
    st.set("keep", "yes")
    st.onGameStart({ level = 3, round = 5 })
    eq(st.get("keep"), "yes"); eq(#resets, 0)
    st.onGameStart({ level = 3, round = 6 })
    eq(st.get("keep"), "yes"); eq(#resets, 0)
    st.onGameStart({ level = 1, round = 0 })
    eq(st.get("keep"), nil); eq(#resets, 1); eq(resets[1], "newGame")
    local id = st.id()
    st.onGameStart({ level = 1, round = 0 })
    eq(st.id(), id); eq(#resets, 1) -- repeated start at the same position is not a new run
    eq(st.onGameStart({}), false)
end)

test("run: an unused store does not write a record on gameStart", function()
    local data = fakeData()
    local st = runMod.create({ data = data, now = function() return 1 end, id = "R" })
    eq(st.onGameStart({ level = 1, round = 0 }), true)
    eq(next(data.values), nil)
    eq(st.get("x"), nil) -- first use creates the record
    T.truthy(data.values["_run"] ~= nil)
end)

test("run: disabled mods do not reset or receive callbacks", function()
    local m = { id = "R", enabled = true }
    local st = runMod.create({ data = fakeData(), now = function() return 1 end, id = "R",
        alive = function() return m.enabled ~= false end })
    local n = 0
    st.onReset(function() n = n + 1 end)
    st.reset()
    eq(n, 1)
    m.enabled = false
    st.reset(); eq(n, 1)
    eq(st.onGameStart({ level = 1, round = 0 }), false)
end)

test("run: forMod wires gameStart/ending and cleanup", function()
    local data = fakeData()
    local subs, offs = {}, 0
    local Mod = { data = data, game = { on = function(name, fn)
        subs[name] = fn
        return function() offs = offs + 1 end
    end } }
    local m = { id = "R", enabled = true, cleanups = {} }
    local st = runMod.forMod(m, {}, Mod, { lifecycle = false })
    T.truthy(subs.gameStart and subs.ending)
    T.truthy(type(st.handlers) == "table")
    T.truthy(st.load())
    eq(st.started(), st.load().started)
    eq(st.track({ level = 2, round = 1 }), true)
    st.set("x", 1)
    subs.ending({ id = "END_000" })
    eq(st.get("x"), nil)
    -- Perdition already started a new run at level 1 / round 0; the next gameStart adopts it.
    st.set("y", 2)
    subs.gameStart({ level = 1, round = 0 })
    eq(st.get("y"), 2)
    -- A normal new game after a later position clears the run.
    subs.gameStart({ level = 4, round = 2 })
    subs.gameStart({ level = 1, round = 0 })
    eq(st.get("y"), nil)
    eq(#m.cleanups, 1)
    m.cleanups[1]()
    eq(offs, 2)
end)

-- Player coins and confirmSpend
do
local widgets = require("api.ui_widgets")
local test, eq = T.test, T.eq

-- fake progress subsystem and a Mod with a coin API built from it
local function fakeEngine(coins)
    local pp = { coins = coins }
    pp.IsValid = function() return true end
    pp.GetCoin = function(self) return self.coins end
    pp.AddCoin = function(self, n) self.coins = self.coins + n end
    pp.SetCoin = function(self, n) self.coins = n end
    return pp
end

local function withEngine(pp, fn)
    local saved = rawget(_G, "FindFirstOf")
    rawset(_G, "FindFirstOf", function(name) if name == "BCS_PlayerProgressSubsystem" then return pp end end)
    local ok, err = xpcall(fn, debug.traceback)
    rawset(_G, "FindFirstOf", saved)
    if not ok then error(err, 0) end
end

local function makeUi(pp)
    local souls = require("api.game_souls")
    local m = { id = "t", dir = "Mods/t/" }
    local ext = souls.forMod(m, {}, { game = {}, log = function() end })
    local Mod = { game = { player = ext.player }, log = function() end }
    local ui = widgets.forMod(m, {}, Mod)
    local shown
    ui.message = function(title, text, buttons, fn)
        local msg = { closed = false }
        function msg:close() self.closed = true end
        function msg:isOpen() return not self.closed end
        local function choose(label, index, value)
            if msg.closed then return end
            if type(fn) == "function" then fn(label, index, value) end
            msg:close()
        end
        shown = { title = title, text = text, buttons = buttons, fn = choose, handle = msg }
        return msg
    end
    return ui, ext.player, function() return shown end
end

test("coins: getCoins/addCoins/setCoins wrap the progress subsystem and validate input", function()
    local pp = fakeEngine(40)
    withEngine(pp, function()
        local _, player = makeUi(pp)
        eq(player.getCoins(), 40)
        local ok = player.addCoins(10); eq(ok, true); eq(pp.coins, 50)
        ok = player.addCoins(-20); eq(ok, true); eq(pp.coins, 30)
        ok = player.setCoins(7); eq(ok, true); eq(pp.coins, 7)
        local bad, err = player.addCoins("x"); eq(bad, false); T.truthy(err)
        bad = player.setCoins(-1); eq(bad, false)
    end)
end)

test("coins: confirmSpend deducts after Confirm and re-checks the balance", function()
    local pp = fakeEngine(50)
    withEngine(pp, function()
        local ui, _, shown = makeUi(pp)
        local confirmed, cancelled
        eq((ui.confirmSpend{ cost = 30, onConfirm = function(c) confirmed = c end, onCancel = function(r) cancelled = r end }), true)
        eq(shown().buttons[1], "Confirm")
        pp.coins = 10 -- balance dropped while the prompt was open
        shown().fn("Confirm", 1)
        eq(confirmed, nil); eq(cancelled, "not enough coins"); eq(pp.coins, 10)
        pp.coins = 50; cancelled = nil
        ui.confirmSpend{ cost = 30, onConfirm = function(c) confirmed = c end, onCancel = function(r) cancelled = r end }
        shown().fn("Confirm", 1)
        eq(confirmed, 30); eq(pp.coins, 20)
        ui.confirmSpend{ cost = 5, onCancel = function(r) cancelled = r end }
        shown().fn("Cancel", 2)
        eq(cancelled, "cancelled"); eq(pp.coins, 20)
    end)
end)

test("coins: confirmSpend rejects bad cost and short balance up front", function()
    local pp = fakeEngine(5)
    withEngine(pp, function()
        local ui = makeUi(pp)
        local ok, err = ui.confirmSpend{ cost = -1 }; eq(ok, false); T.truthy(err); eq(type(err), "string")
        ok, err = ui.confirmSpend{ cost = 1.5 }; eq(ok, false); eq(type(err), "string")
        ok, err = ui.confirmSpend{ cost = "x" }; eq(ok, false); eq(type(err), "string")
        ok, err = ui.confirmSpend(nil); eq(ok, false); eq(type(err), "string")
        local reason
        ok, err = ui.confirmSpend{ cost = 99, onCancel = function(r) reason = r end }
        eq(ok, false); eq(reason, "not enough coins"); eq(type(err), "string")
        ok, err = ui.spendPrompt{ cost = 99 }; eq(ok, false); eq(type(err), "string")
    end)
end)

test("coins: confirmSpend and spendPrompt return the modal handle when shown, and fail soft otherwise", function()
    local pp = fakeEngine(50)
    withEngine(pp, function()
        local ui, _, shown = makeUi(pp)
        local ok, handle = ui.confirmSpend{ cost = 30 }
        eq(ok, true); eq(type(handle), "table"); eq(type(handle.close), "function"); eq(type(handle.isOpen), "function")
        T.truthy(handle:isOpen()); handle:close(); T.falsy(handle:isOpen())
        local ok2, handle2 = ui.spendPrompt{ cost = 20 }
        eq(ok2, true); eq(type(handle2), "table"); T.truthy(handle2:isOpen())
        shown().fn("Cancel", 2); T.falsy(handle2:isOpen()); eq(pp.coins, 50)
        local ok3, err3 = ui.spendPrompt("bad")
        eq(ok3, false); eq(type(err3), "string")
    end)
end)
end

-----------------------------------------------------------------------------------------------
-- D06 & D07: BCS_SoulSubsystem, slots, permanent/nextRound grants, persistence, expiration, A5
-----------------------------------------------------------------------------------------------
do
    local ownership = require("core.ownership")
    local function makeMap()
        local store = {}
        local m = {}
        function m:Add(k, v)
            local ks = type(k) == "table" and k.ToString and k:ToString() or k
            store[ks] = v
        end
        function m:Find(k)
            local ks = type(k) == "table" and k.ToString and k:ToString() or k
            return store[ks]
        end
        function m:Remove(k)
            local ks = type(k) == "table" and k.ToString and k:ToString() or k
            store[ks] = nil
        end
        function m:ForEach(fn)
            for k, v in pairs(store) do fn(k, v) end
        end
        m._store = store
        return m
    end

    local function makeArray()
        local arr = {}
        function arr:GetArrayNum() return #arr end
        function arr:Add(v) arr[#arr + 1] = v end
        function arr:Empty() for i = #arr, 1, -1 do arr[i] = nil end end
        function arr:RemoveAt(idx0) table.remove(arr, idx0 + 1) end
        return arr
    end

    test("d06-d07: slots, passiveEffect/nextRoundEffect normalization and BCS_SoulSubsystem realization", function()
        soulsMod._clear()
        local _, errBoth = normalize({ id = 2101, name = "X", spawn = "bar", slots = { "restroom" } })
        T.contains(errBoth, "not both")
        local d = assert(normalize({
            id = 2101, name = "Slot Soul", slots = { "bar", "restroom" },
            passiveEffect = { alcoholMaxBonus = 2 },
            nextRoundEffect = { coinGainedMultiplier = 1.5 },
        }))
        eq(d.spawn, "WallMirror")
        eq(#d.slots, 2); eq(d.slots[1], "WallMirror"); eq(d.slots[2], "ToiletMirror")
        eq(d.passiveEffect.alcoholMaxBonus, 2)
        eq(d.nextRoundEffect.coinGainedMultiplier, 1.5)

        local assets = {}
        local template = soulAsset("DA_Soul_Common_Blessed01", {
            SoulID = { ToString = function() return "SOULS_COMMON_BLESSED01" end },
            SoulName = "Blessed Soul",
            RequiredCoin = 50,
            FixedSpotCandidates = makeArray(),
            PassiveEffect = { AlcoholMaxBonus = 0, FreeChangeCountBonus = 0, HandLimitBonus = 0 },
            NextRoundEffect = { AlcoholMaxBonus = 0, CoinGainedMultiplier = 1, FreeChangeCountBonus = 0, RequiredAlcoholOffset = 0 },
            bIsEnabled = true,
        })
        assets[1] = template
        local soulCache = makeMap()
        local searchAssignments = makeMap()
        local acquiredCounts = makeMap()
        local pendingNext = makeArray()
        local ss = mkObj("/Script/Bacchus.BCS_SoulSubsystem", {
            SoulCache = soulCache,
            SearchAssignments = searchAssignments,
            AcquiredSoulCounts = acquiredCounts,
            PendingNextRoundSoulIDs = pendingNext,
            FindSoulByID = function(_, sid)
                local key = type(sid) == "table" and sid.ToString and sid:ToString() or sid
                return soulCache._store[key]
            end,
            GetAssignedSoul = function(_, spotVal)
                local sid = searchAssignments._store[spotVal]
                return sid and soulCache._store[type(sid) == "table" and sid.ToString and sid:ToString() or sid] or nil
            end,
        })
        local class = mkObj("/Script/Bacchus.BCS_SoulDataAsset", {})
        withGlobals({
            FindAllOf = function(cls) if cls == "BCS_SoulDataAsset" then return assets end end,
            FindFirstOf = function(cls) if cls == "BCS_SoulSubsystem" then return ss end end,
            StaticFindObject = function(path) if path == "/Script/Bacchus.BCS_SoulDataAsset" then return class end end,
            StaticConstructObject = function(_, _, _, _, _, _, _, tmpl)
                local o = mkObj("/Game/Bacchus/Gameplay/MainGame/Soul/PNDM_Soul_2101.PNDM_Soul_2101", {
                    SoulID = tmpl.SoulID,
                    SoulName = tmpl.SoulName,
                    RequiredCoin = tmpl.RequiredCoin,
                    FixedSpotCandidates = makeArray(),
                    PassiveEffect = { AlcoholMaxBonus = 0 },
                    NextRoundEffect = { CoinGainedMultiplier = 1 },
                    bIsEnabled = true,
                })
                assets[#assets + 1] = o
                return o
            end,
            GetEnum = function() return fakeEnum() end,
            FText = function(s) return { ToString = function() return s end } end,
            FName = function(s) return { ToString = function() return s end } end,
            ExecuteInGameThread = function(fn) fn() end,
        }, function()
            local m = { id = "D06Mod", dir = "Mods/D06Mod/", enabled = true, cleanups = {} }
            local ext = soulsMod.forMod(m, {}, {})
            eq(type(ext.addSoul), "function")
            T.truthy(ext.addSoul({
                id = 2101, name = "Slot Soul", slots = { "bar", "restroom" },
                passiveEffect = { alcoholMaxBonus = 2 },
                nextRoundEffect = { coinGainedMultiplier = 1.5 },
            }))
            local obj = soulCache._store["PNDM_Soul_2101"]
            T.truthy(obj, "registered in BCS_SoulSubsystem.SoulCache")
            eq(obj.FixedSpotCandidates:GetArrayNum(), 2)
            eq(obj.FixedSpotCandidates[1], 1)
            eq(obj.FixedSpotCandidates[2], 2)
            eq(obj.PassiveEffect.AlcoholMaxBonus, 2)
            eq(obj.NextRoundEffect.CoinGainedMultiplier, 1.5)

            -- assignSlot / getAssigned + automatic cleanup
            T.truthy(ext.souls.assignSlot("bar", 2101))
            local assigned = ext.souls.getAssigned("bar")
            T.truthy(assigned); eq(assigned.id, 2101)

            m.enabled = false
            ownership.drain(m.cleanups)
            eq(soulCache._store["PNDM_Soul_2101"], nil)
            eq(searchAssignments._store[1], nil)
            eq(obj.bIsEnabled, false)
        end)
    end)

    test("d06-d07: soul realized before the subsystem retries SoulCache registration and cleans it on disable", function()
        soulsMod._clear()
        local assets = {}
        local template = soulAsset("DA_Soul_Common_Late_01", {
            SoulID = { ToString = function() return "SOULS_COMMON_LATE01" end },
            SoulName = "Late",
            RequiredCoin = 50,
            FixedSpotCandidates = makeArray(),
            bIsEnabled = true,
        })
        assets[1] = template
        local soulCache = makeMap()
        local acquiredCounts = makeMap()
        local state = { ss = nil }
        local pp = mkObj("/Script/Bacchus.BCS_PlayerProgressSubsystem", {})
        local hooks = {}
        local class = mkObj("/Script/Bacchus.BCS_SoulDataAsset", {})
        withGlobals({
            FindAllOf = function(cls) if cls == "BCS_SoulDataAsset" then return assets end end,
            FindFirstOf = function(cls)
                if cls == "BCS_SoulSubsystem" and state.ss then return state.ss end
                if cls == "BCS_PlayerProgressSubsystem" then return pp end
                return nil
            end,
            StaticFindObject = function(path) if path == "/Script/Bacchus.BCS_SoulDataAsset" then return class end end,
            StaticConstructObject = function(_, _, nameF)
                local sname = type(nameF) == "table" and nameF.ToString and nameF:ToString() or tostring(nameF)
                local o = mkObj("/Game/Bacchus/Gameplay/MainGame/Soul/" .. sname .. "." .. sname, {
                    SoulID = { ToString = function() return sname end },
                    SoulName = "Late",
                    RequiredCoin = 50,
                    FixedSpotCandidates = makeArray(),
                    bIsEnabled = true,
                })
                assets[#assets + 1] = o
                return o
            end,
            RegisterHook = function(path, pre, post)
            local entry = hooks[path]
            if not entry then
                entry = { pres = {}, posts = {} }
                entry.pre = function(...) for _, f in ipairs(entry.pres) do f(...) end end
                entry.post = function(...) for _, f in ipairs(entry.posts) do f(...) end end
                hooks[path] = entry
            end
            if type(pre) == "function" then entry.pres[#entry.pres + 1] = pre end
            if type(post) == "function" then entry.posts[#entry.posts + 1] = post end
        end,
            GetEnum = function() return fakeEnum() end,
            FText = function(s) return { ToString = function() return s end } end,
            FName = function(s) return { ToString = function() return s end } end,
            ExecuteInGameThread = function(fn) fn() end,
        }, function()
            local m = { id = "D08Mod", dir = "Mods/D08Mod/", enabled = true, cleanups = {} }
            local ext = soulsMod.forMod(m, {}, {})
            local beforeWarns = #T.logs
            T.truthy(ext.addSoul({ id = 2104, name = "Late Soul" }))
            local clone = assets[2]
            T.truthy(clone)
            eq(clone.bIsEnabled, true)
            eq(ext.souls.get(2104).loaded, true)
            eq(soulCache._store["PNDM_Soul_2104"], nil, "not cached before the subsystem exists")
            for i = beforeWarns + 1, #T.logs do
                T.falsy(T.logs[i]:find("no soul cache", 1, true))
            end
            -- subsystem appears later; the start hook retries realization registration
            state.ss = mkObj("/Script/Bacchus.BCS_SoulSubsystem", {
                SoulCache = soulCache,
                AcquiredSoulCounts = acquiredCounts,
                FindSoulByID = function(_, sid)
                    local key = type(sid) == "table" and sid.ToString and sid:ToString() or sid
                    return soulCache._store[key]
                end,
            })
            local start = hooks["/Script/Bacchus.BCS_MainGameSubsystem:Start"]
            T.truthy(start and start.post, "start hook registered for delayed registration")
            start.post()
            eq(soulCache._store["PNDM_Soul_2104"], clone, "registered in SoulCache after retry")
            acquiredCounts:Add({ ToString = function() return "PNDM_Soul_2104" end }, 1)
            local clean, cerr = ownership.drain(m.cleanups)
            T.truthy(clean, tostring(cerr))
            eq(soulCache._store["PNDM_Soul_2104"], nil, "SoulCache entry removed on disable")
            eq(acquiredCounts._store["PNDM_Soul_2104"], nil, "AcquiredSoulCounts entry removed on disable")
            eq(clone.bIsEnabled, false)
        end)
    end)

    test("d06-d07: acquisition, permanent vs nextRound grants, save persistence, expiration, and drink unlock", function()
        soulsMod._clear()
        local drinksExt = require("api.game_drinks_ext")
        drinksExt._reset()
        local hooks, assets, unlocks = {}, {}, {}
        local template = soulAsset("DA_Soul_Unique_Greed_01", {
            SoulID = { ToString = function() return "SOULS_UNIQUE_GREED01" end },
            SoulName = "Greed",
            RequiredCoin = 50,
            FixedSpotCandidates = makeArray(),
            bIsEnabled = true,
        })
        assets[1] = template
        local soulCache = makeMap()
        local acquiredCounts = makeMap()
        local pendingNext = makeArray()
        local ss = mkObj("/Script/Bacchus.BCS_SoulSubsystem", {
            SoulCache = soulCache,
            AcquiredSoulCounts = acquiredCounts,
            PendingNextRoundSoulIDs = pendingNext,
            AcquireSoul = function(_, sid)
                local key = type(sid) == "table" and sid.ToString and sid:ToString() or sid
                acquiredCounts._store[key] = (acquiredCounts._store[key] or 0) + 1
                return true
            end,
            IsSoulAcquired = function(_, sid)
                local key = type(sid) == "table" and sid.ToString and sid:ToString() or sid
                return (acquiredCounts._store[key] or 0) > 0
            end,
            GetSoulAcquiredCount = function(_, sid)
                local key = type(sid) == "table" and sid.ToString and sid:ToString() or sid
                return acquiredCounts._store[key] or 0
            end,
            DebugSetSoulAcquiredCount = function(_, sid, cnt)
                local key = type(sid) == "table" and sid.ToString and sid:ToString() or sid
                acquiredCounts._store[key] = cnt
            end,
            FindSoulByID = function(_, sid)
                local key = type(sid) == "table" and sid.ToString and sid:ToString() or sid
                return soulCache._store[key]
            end,
        })
        local class = mkObj("/Script/Bacchus.BCS_SoulDataAsset", {})
        local modStore = {}
        local Mod = {
            data = {
                get = function(k) return modStore[k] end,
                set = function(k, v) modStore[k] = v; return true end,
            },
            game = {
                drinks = {
                    get = function(id) return id == 3101 and { id = 3101, name = "SoulBrew" } or nil end,
                    unlock = function(id) unlocks[#unlocks + 1] = id; return true end,
                },
            },
        }
        local swallowed = {}
        withGlobals({
            FindAllOf = function(cls) if cls == "BCS_SoulDataAsset" then return assets end end,
            FindFirstOf = function(cls) if cls == "BCS_SoulSubsystem" then return ss end end,
            StaticFindObject = function(path) if path == "/Script/Bacchus.BCS_SoulDataAsset" then return class end end,
            StaticConstructObject = function(_, _, nameF)
                local sname = type(nameF) == "table" and nameF.ToString and nameF:ToString() or tostring(nameF)
                local o = mkObj("/Game/Bacchus/Gameplay/MainGame/Soul/" .. sname .. "." .. sname, {
                    SoulID = { ToString = function() return sname end },
                    SoulName = sname,
                    RequiredCoin = 25,
                    FixedSpotCandidates = makeArray(),
                    bIsEnabled = true,
                })
                assets[#assets + 1] = o
                return o
            end,
            RegisterHook = function(path, pre, post)
            local entry = hooks[path]
            if not entry then
                entry = { pres = {}, posts = {} }
                entry.pre = function(...) for _, f in ipairs(entry.pres) do f(...) end end
                entry.post = function(...) for _, f in ipairs(entry.posts) do f(...) end end
                hooks[path] = entry
            end
            if type(pre) == "function" then entry.pres[#entry.pres + 1] = pre end
            if type(post) == "function" then entry.posts[#entry.posts + 1] = post end
        end,
            GetEnum = function() return fakeEnum() end,
            FText = function(s) return { ToString = function() return s end } end,
            FName = function(s) return { ToString = function() return s end } end,
            ExecuteInGameThread = function(fn) fn() end,
        }, function()
            local m = { id = "D07Mod", dir = "Mods/D07Mod/", enabled = true, cleanups = {} }
            local ext = soulsMod.forMod(m, {}, Mod)
            T.truthy(ext.addSoul({
                id = 2102, name = "PermSoul", duration = "permanent", unlocksDrink = 3101,
                onSwallow = function(ctx) swallowed[#swallowed + 1] = ctx.id end,
            }))
            T.truthy(ext.addSoul({ id = 2103, name = "TempSoul", duration = "nextRound" }))

            -- Acquire permanent soul via AcquireSoul hook
            local acqHook = hooks["/Script/Bacchus.BCS_SoulSubsystem:AcquireSoul"]
            T.truthy(acqHook, "AcquireSoul hook registered")
            acqHook.pre(ss, { get = function() return { ToString = function() return "PNDM_Soul_2102" end } end })
            acqHook.post(ss, { getReturn = function() return true end })
            eq(#swallowed, 1); eq(swallowed[1], 2102)
            eq(#unlocks, 1); eq(unlocks[1], 3101)
            eq(ext.souls.isOwned(2102), true)
            eq(ext.souls.isActive(2102), true)

            -- Grant temporary nextRound soul
            T.truthy(ext.souls.grant(2103, "nextRound"))
            eq(ext.souls.isOwned(2103), true)
            eq(pendingNext:GetArrayNum(), 1)
            eq(#ext.souls.getAcquired(), 2)

            -- Simulate save & reload (wipe subsystem tables, then fire ReadFromSaveData)
            acquiredCounts._store = {}
            pendingNext:Empty()
            local readHook = hooks["/Script/Bacchus.BCS_SoulSubsystem:ReadFromSaveData"]
            T.truthy(readHook, "ReadFromSaveData hook registered")
            readHook.pre(ss)
            readHook.post(ss)
            eq(acquiredCounts._store["PNDM_Soul_2102"], 1)
            eq(pendingNext:GetArrayNum(), 1)

            -- Next-round expiration clears 2103 while keeping permanent 2102
            local expiredCount = soulsMod._expireNextRound()
            eq(expiredCount, 1)
            eq(ext.souls.isOwned(2103), false)
            eq(ext.souls.isOwned(2102), true)
            eq(pendingNext:GetArrayNum(), 0)

            -- Run reset clears all grants
            local resetHook = hooks["/Script/Bacchus.BCS_SoulSubsystem:ResetRunState"]
            T.truthy(resetHook)
            acquiredCounts._store = {}
            resetHook.post(ss)
            eq(ext.souls.isOwned(2102), false)
            T.truthy(ext.souls.acquire(2102, { duration = "permanent" }))
            eq(ext.souls.isActive(2102), true)
            local okBad, errBad = ext.souls.acquire("Missing")
            eq(okBad, false); T.contains(errBad, "not found")
        end)
    end)
end
