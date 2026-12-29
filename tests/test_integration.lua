-- Integration of the 1.2.0 modules: modenv wiring, isolation of a broken module, conflict claims, drink reactions.
local modenv = require("core.modenv")
local conflicts = require("core.conflicts")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local function newMod(id, shared)
    local m = { id = id, name = id, version = "1", dir = T.tmpdir(), handlers = { config = {}, title = {} },
        dependencies = {}, enabled = true }
    local _, Mod = modenv.create(m, { fs = fs, getSetting = function() end, setSetting = function() end,
        shared = shared })
    return Mod, m
end

test("integration: every 1.2.0 module is attached to Mod", function()
    local Mod = newMod("IntA")
    for _, k in ipairs({ "debug", "enum", "text", "dialogue", "audio", "media", "world", "fx", "trophies", "route",
        "endings", "modes", "storage", "run", "assets", "status", "safe" }) do
        T.truthy(Mod[k] ~= nil, "Mod." .. k)
    end
    for _, k in ipairs({ "gameThread", "delay", "nextTick" }) do
        eq(type(Mod[k]), "function", "Mod." .. k)
    end
    eq(type(Mod.console), "function")
    for _, k in ipairs({ "panel", "subtitle", "message", "toast", "banner", "confirm", "spendPrompt", "choiceModal", "settingsPanel" }) do
        eq(type(Mod.ui[k]), "function", "ui." .. k)
    end
    eq(type(Mod.ui.title), "table")
    eq(type(Mod.ui.title.addButton), "function")
    eq(type(Mod.ui.title.addScreen), "function")
    eq(type(Mod.ui.pause), "table")
    eq(type(Mod.ui.pause.addButton), "function")
    eq(type(Mod.ui.pause.addSection), "function")
    eq(type(Mod.ui.growth), "table")
    eq(type(Mod.ui.growth.addButton), "function")
    eq(type(Mod.ui.growth.addSection), "function")
    for _, k in ipairs({ "drinks", "tricks", "rules", "levels", "famRules", "fam", "souls", "player", "keys" }) do
        eq(type(Mod.game[k]), "table", "game." .. k)
    end
    eq(type(Mod.game.phase), "function")
    eq(type(Mod.game.drinks.lineup), "function")
    eq(type(Mod.addDrink), "function")
    eq(type(Mod.addCard), "function")
    eq(type(Mod.addSoul), "function")
    eq(type(Mod.nextDrinkModifier), "function")
    eq(type(Mod.game.tricks.addToken), "function")
end)

test("integration: modenv exposes mod-owned object and reflection helpers", function()
    local Mod, record = newMod("ObjectApiSmoke")
    eq(type(Mod.findWhenReady), "function")
    eq(type(Mod.reflect), "table")
    eq(type(Mod.reflect.get), "function")
    eq(type(Mod.reflect.set), "function")

    local target = { Inner = { Value = 3 } }
    eq(Mod.reflect.get(target, "Inner.Value"), 3)
    local ok = Mod.reflect.set(target, "Inner.Value", 8)
    T.truthy(ok); eq(target.Inner.Value, 8)

    -- With no Unreal lookup globals or delay adapter, this safely performs one lookup and
    -- returns an inactive handle rather than escaping into engine-specific code.
    local handle = Mod.findWhenReady("/Game/NotLoaded.NotLoaded", function() error("unexpected object") end)
    eq(type(handle.cancel), "function")
    eq(type(handle.isActive), "function")
    T.falsy(handle:isActive())
    T.truthy(#record.cleanups > 0)
end)

test("integration: a module that fails to load does not break the others", function()
    local saved = package.loaded["api.world"]
    package.loaded["api.world"] = nil
    package.preload["api.world"] = function() error("boom") end
    local ok, Mod = pcall(newMod, "IntB")
    package.preload["api.world"] = nil
    package.loaded["api.world"] = saved
    T.truthy(ok, "modenv.create must not throw")
    eq(Mod.world, nil)
    eq(Mod.fx, nil)
    T.truthy(Mod.text ~= nil); T.truthy(Mod.trophies ~= nil); T.truthy(Mod.game ~= nil)
end)

test("integration: drink, card and rule registrations are claimed in the conflict store", function()
    local shared = { conflicts = conflicts.new() }
    local A = newMod("ClaimA", shared)
    local B = newMod("ClaimB", shared)
    A.game.drinks.add({ id = 7001, name = "A drink" })
    B.game.drinks.add({ id = 7001, name = "B drink" })
    A.game.tricks.add({ id = 7002, name = "A card", template = 1 })
    B.game.tricks.add({ id = 7002, name = "B card", template = 1 })
    local owners = shared.conflicts.owners("drink", 7001)
    eq(#owners, 2)
    eq(#shared.conflicts.owners("card", 7002), 2)
    T.truthy(#shared.conflicts.warningsFor("ClaimB") >= 2)
end)

test("integration: Mod.game.drinks.add{reaction} speaks one of the keys through Mod.dialogue", function()
    local Mod = newMod("ReactA")
    local reacted
    Mod.dialogue = {
        pool = function(list) return function() return list[1] end end,
        react = function(event, fn) reacted = { event = event, fn = fn }; return function() reacted = nil end end,
    }
    local ok = Mod.game.drinks.add({ id = 7101, name = "React", reaction = { "REACTA_ONE", "REACTA_TWO" } })
    T.truthy(ok)
    T.truthy(reacted and reacted.event == "drink", "reaction registered for the drink event")
    eq(reacted.fn({ drinks = { { id = 7101 } } }), "REACTA_ONE")
    eq(reacted.fn({ drinks = { { id = 9999 } } }), nil)
end)

test("integration: merged game extensions do not recurse into themselves", function()
    local Mod = newMod("MergeA")
    T.truthy(Mod.game.drinks.add({ id = 7201, name = "Plain", alcohol = 4 }))
    T.truthy(Mod.game.drinks.add({ id = 7202, name = "Dyn", alcohol = function() return 3 end, tp = 2 }))
    T.truthy(Mod.game.drinks.modify(7202, { tp = 3 }))
    local ok = Mod.game.tricks.add({ id = 7203, name = "Script", template = 1, onUse = function() end })
    T.truthy(ok)
    local r1 = Mod.game.rules.set("freeChanges", 2)
    T.falsy(r1 == nil)
    T.truthy(Mod.game.rules.set("changeCost", 5) ~= nil)
    T.truthy(#Mod.game.rules.names() >= 2)
    local n, err = Mod.game.levels.count()
    T.truthy(n == nil and type(err) == "string" or type(n) == "number")
end)

test("integration: Mod.game.on accepts every advertised event without engine globals", function()
    local Mod = newMod("EventsA")
    local names = {}
    for _, n in ipairs(Mod.game.events) do names[#names + 1] = n end
    for _, n in ipairs({ "coinsChanging", "lineup", "phase", "battleEnd" }) do
        local seen = false
        for _, e in ipairs(names) do if e == n then seen = true end end
        T.truthy(seen, "events lists " .. n)
    end
    for _, n in ipairs(names) do
        local ok, err = pcall(Mod.game.on, n, function() end)
        T.truthy(ok, "on(" .. n .. "): " .. tostring(err))
    end
end)

-- Assets, voice files and run reset through the real modenv
do
-- Integration through the real modenv: Mod.assets dispatch to mocked natives (ImportTexture,
-- ReplaceReferences, PndmAudio, media sources), Mod.dialogue voice files through PndmAudio and the run reset
-- on a mocked ending.
local modenv = require("core.modenv")
local fs = require("core.fs")
local lifecycle = require("api.lifecycle")
local assetsMod = require("api.assets")
local mediaMod = require("api.media")
local dlgMod = require("api.dialogue")
local test, eq = T.test, T.eq

local GLOBALS = { "ImportTexture", "ReplaceReferences", "RestoreReferences", "LoadAsset", "StaticFindObject",
    "FindAllOf", "FindFirstOf", "NotifyOnNewObject", "RegisterHook", "ExecuteWithDelay", "ExecuteInGameThread",
    "PndmAudio", "FText", "FName" }

local addr = 0
local function obj(name, props)
    addr = addr + 1
    local o = props or {}
    local a = addr
    o.IsValid = function() return true end
    o.GetAddress = function() return a end
    o.GetFName = function() return { ToString = function() return name end } end
    o.GetFullName = function() return "Object /Game/Test/" .. name .. "." .. name end
    return o
end

local function newEnv()
    local env = { delays = {}, imported = {}, replaced = {}, restored = {}, loaded = {}, played = {}, stopped = {},
        notifiers = {}, hooks = {}, widgets = {}, sources = {}, sounds = {} }
    env.oldTex = obj("T_Drink")
    env.newTex = obj("T_ModDrink")
    env.changes = { { object = obj("DA_Drink"), property = "Icon", old = env.oldTex } }
    env.world = obj("World")
    env.gs = obj("Default__GameplayStatics")
    env.gs.PlaySound2D = function() end
    env.mg = obj("BCS_MainGameSubsystem")
    env.mg.AllocateDialogueRequestId = function() return 7 end
    env.mg.ChangeCurrentDialogueTextForRequest = function() end
    env.mg.RelayDialogueRequestChanged = function() end
    return env
end

local function install(env)
    env.saved = {}
    for _, n in ipairs(GLOBALS) do env.saved[n] = rawget(_G, n) end
    _G.ImportTexture = function(p) env.imported[#env.imported + 1] = p; return env.newTex end
    _G.ReplaceReferences = function(old, new, opts)
        env.replaced[#env.replaced + 1] = { old = old, new = new, opts = opts }
        return 1, env.changes
    end
    _G.RestoreReferences = function(changes) env.restored[#env.restored + 1] = changes; return #changes end
    _G.LoadAsset = function(p) return env.sounds[p] or env.assets and env.assets[p] end
    _G.StaticFindObject = function(p)
        if p == "/Script/Engine.Default__GameplayStatics" then return env.gs end
        if p == "/Game/Test/T_Drink" or p == "/Game/Test/T_Drink.T_Drink" then return env.oldTex end
        return env.sounds[p]
    end
    _G.FindAllOf = function(cls)
        if cls == "FileMediaSource" then return env.sources end
        if cls == "WB_MainGame_DialogueText_C" then return env.widgets end
        return {}
    end
    _G.FindFirstOf = function(cls)
        if cls == "World" or cls == "PlayerController" or cls == "GameInstance" then return env.world end
        if cls == "BCS_MainGameSubsystem" then return env.mg end
        return nil
    end
    _G.NotifyOnNewObject = function(cls, fn) env.notifiers[cls] = fn; return true end
    _G.RegisterHook = function(path, pre, post) env.hooks[path] = { pre = pre, post = post }; return 1, 2 end
    _G.ExecuteWithDelay = function(ms, fn) env.delays[#env.delays + 1] = { ms = ms, fn = fn } end
    _G.ExecuteInGameThread = function(fn) fn() end
    _G.FText = function(s) return { ToString = function() return s end } end
    _G.FName = function(s) return s end
    _G.PndmAudio = {
        available = function() return true end,
        load = function(p) env.loaded[#env.loaded + 1] = p; return "audio#" .. #env.loaded end,
        play = function(id, opts) env.played[#env.played + 1] = { id = id, opts = opts }; return "h" .. #env.played end,
        stop = function(h) env.stopped[#env.stopped + 1] = h; return true end,
        isPlaying = function() return true end,
        getBusVolume = function() return 1 end,
        setBusVolume = function() return true end,
        stopAll = function() return true end,
        duration = function() return 1 end,
    }
end

local function withEnv(fn)
    local env = newEnv()
    install(env)
    assetsMod._reset(); mediaMod._reset(); dlgMod._reset(); lifecycle.reset()
    local ok, err = xpcall(fn, debug.traceback, env)
    assetsMod._reset(); mediaMod._reset(); dlgMod._reset(); lifecycle.reset()
    for _, n in ipairs(GLOBALS) do rawset(_G, n, env.saved[n]) end
    if not ok then error(err, 0) end
end

local function newMod(id)
    local m = { id = id, name = id, version = "1", dir = T.tmpdir(), handlers = { config = {}, title = {} },
        dependencies = {}, enabled = true }
    local _, Mod = modenv.create(m, { fs = fs, getSetting = function() end, setSetting = function() end,
        shared = { conflicts = require("core.conflicts") } })
    return Mod, m
end

local function pumpDelays(env)
    local n = 0
    while #env.delays > 0 and n < 200 do
        table.remove(env.delays, 1).fn()
        n = n + 1
    end
end

test("integration assets: Mod.assets is the new module (texture + replace) and game.assets is not exposed", function()
    withEnv(function()
        local Mod = newMod("AsA")
        for _, k in ipairs({ "texture", "replace", "add", "get", "restore", "restoreAll", "replaceFromFolder" }) do
            eq(type(Mod.assets[k]), "function", "Mod.assets." .. k)
        end
        eq(type(Mod.audio.replace), "function")
        eq(type(Mod.audio.playFile), "function")
        eq(type(Mod.dialogue.addLine), "function")
        eq(type(Mod.dialogue.replaceLine), "function")
        eq(type(Mod.dialogue.restoreLine), "function")
    end)
end)

test("integration assets: exported movie paths redirect and restore the source by its original filename", function()
    withEnv(function(env)
        local Mod, m = newMod("AsExport")
        local movie = "Bacchus/Movie/Logo/T_PRERENDER_OP_EN.mp4"
        local target = "PUKEY_GODDESS_SHOT_TRICK/Content/" .. movie
        local src = obj("MS_Opening", { FilePath = "./" .. movie })
        local other = obj("MS_Opening_JP", { FilePath = "./Bacchus/Movie/Logo/T_PRERENDER_OP_JP.mp4" })
        env.sources = { src, other }
        T.write(m.dir .. "videos/custom.mp4", "mp4")
        local h, err = Mod.assets.replace(target, "videos/custom.mp4")
        T.truthy(h, tostring(err))
        eq(h.target, "T_PRERENDER_OP_EN")
        T.contains(src.FilePath, "videos/custom.mp4")
        T.contains(other.FilePath, "T_PRERENDER_OP_JP.mp4")
        eq(Mod.assets.restore("Content/" .. movie), true)
        eq(src.FilePath, "./" .. movie)
        eq(h:isActive(), false)

        T.write(m.dir .. target, "mp4")
        h, err = Mod.assets.replace(nil, target)
        T.truthy(h, tostring(err))
        T.contains(src.FilePath, target)
        eq(Mod.assets.restore(h), true)
        eq(src.FilePath, "./" .. movie)
    end)
end)

test("integration assets: replace png/ogg/mp4/json reach the mocked natives and restoreAll undoes them", function()
    withEnv(function(env)
        local Mod, m = newMod("AsB")
        T.write(m.dir .. "art/icon.png", "png")
        T.write(m.dir .. "sfx/hit.ogg", "ogg")
        T.write(m.dir .. "video/femme.mp4", "mp4")
        T.write(m.dir .. "text/lines.json", '{ "ASB_HELLO": { "en": "Hello from json" } }')

        -- png: ImportTexture + ReplaceReferences(record=true) -> handle.changes
        local h, err = Mod.assets.replace("/Game/Test/T_Drink", "art/icon.png")
        T.truthy(h, tostring(err))
        eq(h.kind, "image")
        eq(#env.imported, 1)
        T.contains(env.imported[1], "art/icon.png")
        eq(#env.replaced, 1)
        eq(env.replaced[1].old, env.oldTex)
        eq(env.replaced[1].new, env.newTex)
        eq(env.replaced[1].opts.record, true)
        eq(#h.changes, 1)

        -- ogg: Mod.audio.replace -> PndmAudio-backed replacement of a SoundWave
        env.sounds["/Game/Test/SFX_Hit"] = obj("SFX_Hit", { Volume = 1 })
        local ha, aerr = Mod.assets.replace("/Game/Test/SFX_Hit", "sfx/hit.ogg", { volume = 0.5 })
        T.truthy(ha, tostring(aerr))
        eq(ha.kind, "audio")
        eq(ha:isActive(), true)

        -- mp4: Mod.media.replace redirects the FileMediaSource
        local src = obj("MS_Femme", { FilePath = "Movies/MS_Femme.mp4" })
        env.sources = { src }
        local hv, verr = Mod.assets.replace("MS_Femme", "video/femme.mp4")
        T.truthy(hv, tostring(verr))
        eq(hv.kind, "video")
        T.contains(src.FilePath, "femme.mp4")

        -- json: rows added through Mod.text
        local ht, terr = Mod.assets.replace(nil, "text/lines.json", { group = "Event" })
        T.truthy(ht, tostring(terr))
        eq(ht.kind, "text")
        eq(#ht.rows, 1)
        eq(ht.rows[1].key, "ASB_HELLO")
        eq(ht.rows[1].group, "Event")

        -- cleanup (what mod disable runs) undoes every kind
        local clean, detail = require("core.ownership").drain(m.cleanups)
        eq(#env.restored, 1)
        eq(h:isActive(), false)
        eq(ha:isActive(), false)
        eq(hv:isActive(), false)
        if not clean then T.contains(detail, "text row") end
        eq(ht:isActive(), not clean)
        T.contains(src.FilePath, "MS_Femme.mp4")
    end)
end)

test("integration assets: main.lua-style marker gate loads voices or warns loudly", function()
    withEnv(function(env)
        local function runGate(modDir, id)
            local m = { id = id, name = id, version = "1", dir = modDir, handlers = { config = {}, title = {} },
                dependencies = {}, enabled = true, cleanups = {} }
            local envMod, Mod = modenv.create(m, { fs = fs, getSetting = function() end,
                setSetting = function() return true end,
                shared = { conflicts = require("core.conflicts") } })
            local src = [[
local marker = Mod.dir and io.open(Mod.dir .. "replace/.voices_ready", "r")
if marker then
    marker:close()
    local count, err = Mod.assets.replaceFromFolder("replace", { bus = "voice" })
    if count and count > 0 then
        Mod.log.info("Loaded %d voice replacement(s).", count)
    elseif err then
        Mod.log.warn("Could not load voice replacements: %s", tostring(err))
    else
        Mod.log.warn("No voice replacements found under replace/.")
    end
else
    Mod.log.warn("Voice marker replace/.voices_ready is missing for %s", tostring(Mod.dir))
end
]]
            local chunk = assert(load(src, "@" .. modDir .. "main.lua", "t", envMod))
            chunk()
            return Mod, m
        end

        local dir = T.tmpdir()
        T.write(dir .. "replace/Content/Bacchus/Audio/Voice/KEY.ogg", "ogg")
        T.write(dir .. "replace/.voices_ready", "ready")
        local before = #T.logs
        local Mod = runGate(dir, "GatePresent")
        local joined = table.concat(T.logs, "\n", before + 1)
        T.contains(joined, "Loaded 1 voice replacement(s).")
        T.truthy(Mod.assets.restoreAll() == 1, "voice replacement was installed and restorable")

        local dir2 = T.tmpdir()
        T.write(dir2 .. "replace/Content/Bacchus/Audio/Voice/KEY.ogg", "ogg")
        before = #T.logs
        local Mod2 = runGate(dir2, "GateMissing")
        joined = table.concat(T.logs, "\n", before + 1)
        T.contains(joined, "Voice marker replace/.voices_ready is missing")
        T.contains(joined, "GateMissing")
        T.falsy(joined:find("Loaded ", 1, true), "no voice load without the marker")
        Mod2.assets.restoreAll()
    end)
end)

test("integration assets: an addLine voice file plays through PndmAudio on the voice bus", function()
    withEnv(function(env)
        local Mod, m = newMod("AsC")
        T.write(m.dir .. "voice/hello.ogg", "ogg")
        local w = obj("W", {})
        w.TextBlock_1Line = obj("T", {})
        w.shown = {}
        function w:OnChangedCurrentDialogueText_Event(t) self.shown[#self.shown + 1] = t:ToString() end
        env.widgets = { w }

        eq(Mod.dialogue.addLine({ key = "AsC_HELLO", text = { en = "Hi" }, voice = "voice/hello.ogg" }), true)
        T.truthy(Mod.dialogue.say("AsC_HELLO"))
        pumpDelays(env)
        eq(w.shown[1], "Hi")
        eq(#env.loaded, 1)
        T.contains(env.loaded[1], "voice/hello.ogg")
        eq(#env.played, 1)
        eq(env.played[1].opts.bus, "voice")

        -- a second line stops the first voice
        T.truthy(Mod.dialogue.say("AsC_HELLO"))
        pumpDelays(env)
        eq(#env.played, 2)
        eq(env.stopped[1], "h1")
    end)
end)

test("integration assets: a mocked ending resets Mod.run and Mod.route, with endingId", function()
    withEnv(function()
        local hooks, notifiers, clock = {}, {}, 0
        lifecycle.configure({
            registerHook = function(path, pre, post) hooks[path] = { pre = pre, post = post }; return true end,
            notifyOnNewObject = function(path, fn) notifiers[path] = fn; return true end,
            getObjectFunctions = function() return {} end,
            find = function() return nil end,
            schedule = function(fn) fn() end,
            warn = function() end,
            now = function() clock = clock + 5; return clock end,
        })
        local Mod = newMod("AsD")
        local contexts = {}
        Mod.run.onReset(function(ctx) contexts[#contexts + 1] = ctx end)
        Mod.run.set("gold", 5)
        local rt = Mod.route.new("q", { "a", "b" })
        rt.advance()
        eq(rt.current(), "b")

        lifecycle.trigger("ending", "END_040", {})
        eq(Mod.run.get("gold"), nil)
        eq(rt.current(), "a")
        eq(#contexts, 1)
        eq(contexts[1].reason, "ending")
        eq(contexts[1].endingId, "END_040")

        Mod.run.set("gold", 7)
        lifecycle.trigger("newGame", "title")
        eq(Mod.run.get("gold"), nil)
        eq(contexts[2].reason, "newGame")
    end)
end)
end
