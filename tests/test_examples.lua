-- Offline mock tests for the focused example mods under examples/.
-- Each example is loaded as a real main.lua with a mock Mod facade; API
-- effects that need the live engine are only checked at the call boundary.
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

local function loadExample(name, Mod, globals)
    local env = setmetatable({ Mod = Mod }, { __index = globals or _G })
    local chunk, err = loadfile(T_ROOT .. "/examples/" .. name .. "/main.lua", "t", env)
    truthy(chunk, tostring(err))
    local ok, runErr = xpcall(chunk, debug.traceback)
    if not ok then error(runErr, 0) end
end

local function mockLog()
    local lines = {}
    return setmetatable({
        info = function(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end,
        warn = function(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end,
        debug = function(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end,
        error = function(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end,
    }, { __call = function(_, fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end }), lines
end

test("examples: SoulsAndRules registers a soul and rule and reacts to game events", function()
    local calls, handlers, soul, rule = {}, {}, nil, nil
    local log, lines = mockLog()
    local Mod = {
        log = log,
        addSoul = function(def) soul = def; return true end,
        addRule = function(def) rule = def; return true end,
        game = {
            on = function(ev, fn) handlers[ev] = fn; return function() handlers[ev] = nil end end,
            rules = { set = function(k, v) calls.ruleSet = { k, v }; return true end },
        },
        run = { set = function(k, v) calls.runSet = { k, v } end },
        config = { get = function() return true end },
        ui = { toast = function(t, s) calls.toast = { t, s }; return true end },
    }
    loadExample("SoulsAndRules", Mod)
    eq(soul.id, 7101); eq(soul.duration, "nextRound"); eq(soul.template, "Greed")
    eq(rule.id, 7101); eq(rule.template, 1)
    truthy(handlers.gameStart and handlers.phase and handlers.battleEnd)
    handlers.gameStart(); eq(calls.runSet[1], "lastSoulId"); eq(calls.runSet[2], 7101)
    handlers.phase("SuggestChangeRules")
    eq(calls.ruleSet[1], "hardFamRuleChangeCost"); eq(calls.ruleSet[2], 0)
    handlers.battleEnd("win")
    truthy(calls.toast and calls.toast[1]:find("win", 1, true))
    soul.onSwallow({ name = "Last Call Soul", source = "api" })
    rule.onApply({}); rule.onTurn({ game = { turn = 2 } }); rule.onRemove({})
    truthy(#lines >= 4)
    -- soft-fail path: unavailable registrations log a warning without throwing
    local warned = {}
    local ModFail = {
        log = { warn = function(fmt, ...) warned[#warned + 1] = string.format(fmt, ...) end,
            info = function() end, debug = function() end },
        addSoul = function() return false, "souls unavailable" end,
        addRule = function() return false, "rules unavailable" end,
        game = { on = function() return function() end end, rules = { set = function() return true end } },
        run = {}, config = { get = function() return false end }, ui = { toast = function() return true end },
    }
    loadExample("SoulsAndRules", ModFail)
    eq(#warned, 2)
end)

test("examples: TextPack adds text and dialogue rows and wires reactions and binds", function()
    local calls, handlers, bindings, line = {}, {}, {}, nil
    local rows, reacts = {}, {}
    local log, lines = mockLog()
    local Mod = {
        log = log,
        text = {
            add = function(group, key, texts) rows[key] = { group = group, texts = texts }; return true end,
            get = function(key) return rows[key] and rows[key].texts.en or nil end,
            format = function(key) return rows[key] and rows[key].texts.en or key end,
        },
        dialogue = {
            addLine = function(def)
                line = def
                rows[def.key] = { group = def.group, texts = def.text }
                return true
            end,
            react = function(ev, fn) reacts[ev] = fn; return function() reacts[ev] = nil end end,
            say = function(key) calls.said = key; return true end,
            subtitle = function(text, secs) calls.subtitle = { text, secs }; return { cancel = function() return true end } end,
        },
        keys = { bind = function(key, fn) bindings[key] = fn; return { unbind = function() return true end } end },
        game = { on = function(ev, fn) handlers[ev] = fn; return function() handlers[ev] = nil end end },
    }
    loadExample("TextPack", Mod)
    truthy(rows.TEXTPACK_NOTICE)
    eq(rows.TEXTPACK_NOTICE.group, "UI")
    truthy(line and line.key == "TEXTPACK_GREETING" and line.voice == "voice/greeting.wav")
    eq(reacts.drink({ who = "player" }), "TEXTPACK_GREETING")
    eq(reacts.drink({ who = "fam" }), nil)
    truthy(bindings.F9 and handlers.battleEnd)
    bindings.F9()
    eq(calls.subtitle[1], "Evening, barkeep. What is on the menu tonight?")
    eq(calls.subtitle[2], 3)
    handlers.battleEnd("win")
    eq(calls.said, "TEXTPACK_GREETING")
    truthy(#lines == 0)
    -- soft-fail paths: text row, dialogue line and subtitle failures are logged and isolated
    local warned = {}
    local ModFail = {
        log = { warn = function(fmt, ...) warned[#warned + 1] = string.format(fmt, ...) end },
        text = { add = function() return false, "text unavailable" end, get = function() return nil end,
            format = function(key) return key end },
        dialogue = { addLine = function() return false, "line unavailable" end,
            react = function() return function() end end, say = function() return true end,
            subtitle = function() return nil, "subtitle unavailable" end },
        keys = { bind = function(_, fn) fn(); return { unbind = function() return true end } end },
        game = { on = function() return function() end end },
    }
    loadExample("TextPack", ModFail)
    eq(#warned, 3)
end)

test("examples: MediaSwap replaces voice and video and restores both on F10", function()
    local calls, bindings = {}, {}
    local log, lines = mockLog()
    local Mod = {
        log = log,
        audio = {
            replace = function(target, file) calls.voice = { target, file }; return { restore = function() return true end } end,
            restoreAll = function() calls.audioRestored = true; return 1 end,
        },
        media = {
            replace = function(name, file) calls.video = { name, file }; return true, 1 end,
            restore = function(name) calls.videoRestored = name; return 1 end,
        },
        keys = { bind = function(key, fn) bindings[key] = fn; return { unbind = function() return true end } end },
    }
    loadExample("MediaSwap", Mod)
    eq(calls.voice[1], "BATTLE_BOTTLE_PHASE000_450"); eq(calls.voice[2], "voice/bottle_450.wav")
    eq(calls.video[1], "T_FAM_DRINK_A_TYPEA_01"); truthy(calls.video[2]:find("fam_drink_custom.mp4", 1, true))
    bindings.F10()
    truthy(calls.audioRestored); eq(calls.videoRestored, "T_FAM_DRINK_A_TYPEA_01")
    eq(#lines, 1); truthy(lines[1]:find("media restored", 1, true))
    local warned = {}
    local ModFail = {
        log = { warn = function(fmt, ...) warned[#warned + 1] = string.format(fmt, ...) end, info = function() end },
        audio = { replace = function() return nil, "no audio" end, restoreAll = function() return 0 end },
        media = { replace = function() return nil, "no media" end, restore = function() return 0 end },
        keys = { bind = function() return { unbind = function() return true end } end },
    }
    loadExample("MediaSwap", ModFail)
    eq(#warned, 2)
end)

test("examples: AssetSwap replaces a texture, adds an image and restores both on F11", function()
    local calls, bindings, handlers = {}, {}, {}
    local assets = {}
    local log, lines = mockLog()
    local handle = { active = true }
    function handle:isActive() return self.active end
    function handle:restore() self.active = false; calls.restored = true; return true end
    local Mod = {
        log = log,
        assets = {
            replace = function(target, file) calls.replace = { target, file }; return handle end,
            add = function(name, file) assets[name] = file; calls.added = { name, file }; return { name = name } end,
            get = function(name) return assets[name] end,
            restore = function(name) assets[name] = nil; calls.assetRestored = name; return true end,
        },
        keys = { bind = function(key, fn) bindings[key] = fn; return { unbind = function() return true end } end },
        game = { on = function(ev, fn) handlers[ev] = fn; return function() handlers[ev] = nil end end },
    }
    loadExample("AssetSwap", Mod)
    truthy(calls.replace[1]:find("T_BOTTLE_I_00_Hellmouth_010.png", 1, true))
    eq(calls.replace[2], "art/drink_hellmouth.png")
    eq(calls.added[1], "asset_swap_banner")
    bindings.F11()
    truthy(calls.restored); falsy(handle:isActive()); eq(calls.assetRestored, "asset_swap_banner")
    handlers.gameStart()
    eq(assets.asset_swap_banner, "art/banner.png")
    eq(#lines, 1); truthy(lines[1]:find("restored", 1, true))
    local warned = {}
    local ModFail = {
        log = { warn = function(fmt, ...) warned[#warned + 1] = string.format(fmt, ...) end, info = function() end },
        assets = { replace = function() return nil, "no texture" end, add = function() return false end,
            get = function() return nil end, restore = function() return false end },
        keys = { bind = function() return { unbind = function() return true end } end },
        game = { on = function() return function() end end },
    }
    loadExample("AssetSwap", ModFail)
    eq(#warned, 2)
end)

test("examples: RunTracker persists wins, updates Mod.run and reports run resets", function()
    local calls, handlers = {}, {}
    local counters, reaches, resets = {}, {}, {}
    local storeData = {}
    local store = {
        get = function(_, k, d) local v = storeData[k]; if v == nil then return d end; return v end,
        set = function(_, k, v) storeData[k] = v; return true end,
    }
    local log, lines = mockLog()
    local Mod = {
        log = log,
        counters = {
            define = function(name, opts) counters[name] = opts; return true end,
            add = function(name, n) counters[name].value = (counters[name].value or 0) + (n or 1); return counters[name].value end,
            onReach = function(name, at, fn) reaches[#reaches + 1] = { name = name, at = at, fn = fn }; return { cancel = function() end } end,
        },
        storage = { open = function(spec) calls.open = spec; return store end },
        game = {
            on = function(ev, fn) handlers[ev] = fn; return function() handlers[ev] = nil end end,
            state = function() return { turn = 3, inGame = true } end,
        },
        run = {
            set = function(k, v) calls.runValues = calls.runValues or {}; calls.runValues[k] = v end,
            onReset = function(fn) resets[#resets + 1] = fn; return function() end end,
        },
        ui = { toast = function(t) calls.toast = t; return true end },
    }
    loadExample("RunTracker", Mod)
    eq(counters.runtracker_wins.scope, "forever")
    eq(calls.open.name, "runtracker"); eq(calls.open.version, 1)
    handlers.gameStart({ level = 2 })
    eq(calls.runValues.startedLevel, 2); truthy(calls.runValues.startedAt)
    handlers.levelChange(4); eq(calls.runValues.lastLevel, 4)
    handlers.battleEnd("win")
    eq(counters.runtracker_wins.value, 1); eq(storeData.best, 1)
    eq(calls.runValues.lastResult, "win")
    handlers.battleEnd("win"); handlers.battleEnd("win")
    eq(counters.runtracker_wins.value, 3); eq(storeData.best, 3)
    truthy(reaches[1] and reaches[1].name == "runtracker_wins" and reaches[1].at == 3)
    reaches[1].fn(3); truthy(calls.toast:find("Three wins", 1, true))
    resets[1]({ id = "r1", reason = "newGame" })
    truthy(#lines >= 2)
    -- soft-fail path when storage is unavailable
    local warned = {}
    local ModNoStorage = {
        log = { warn = function(fmt, ...) warned[#warned + 1] = string.format(fmt, ...) end, info = function() end },
        counters = { define = function() return true end, add = function() return 1 end,
            onReach = function() return { cancel = function() end } end },
        storage = { open = function() return nil, "no storage" end },
        game = { on = function() return function() end end, state = function() return {} end },
        run = { set = function() end, onReset = function() return function() end end },
        ui = { toast = function() return true end },
    }
    loadExample("RunTracker", ModNoStorage)
    eq(#warned, 1)
end)

test("examples: LoaderInspector reports loader metadata, conflicts and profiler output", function()
    local calls, bindings, handlers = {}, {}, {}
    local log, lines = mockLog()
    local Mod = {
        log = log,
        loader = {
            mods = function() return { { id = "Alpha", enabled = true }, { id = "Beta", enabled = false } } end,
            get = function(id) calls.get = id; return { id = id } end,
            conflicts = function() return { claims = 7 } end,
            inspectConflict = function(kind, id) calls.inspect = { kind, id }; return { conflict = true } end,
            profiles = { active = function() return "default" end },
        },
        debug = { profiler = {
            enable = function() calls.enabled = true; return true end,
            reset = function() calls.reset = true; return true end,
            disable = function() calls.disabled = true; return true end,
            write = function(name) calls.write = name; return { text = name .. ".txt", json = name .. ".json" } end,
        } },
        keys = { bind = function(key, fn) bindings[key] = fn; return { unbind = function() return true end } end },
        game = { on = function(ev, fn) handlers[ev] = fn; return function() handlers[ev] = nil end end },
        ui = { toast = function(t) calls.toast = t; return true end },
    }
    loadExample("LoaderInspector", Mod)
    truthy(bindings.F12 and handlers.gameStart and handlers.battleEnd)
    bindings.F12()
    eq(calls.toast, "Pandemonium: 2 mod(s), 1 enabled")
    eq(calls.get, "Alpha"); eq(calls.inspect[1], "drink"); eq(calls.inspect[2], 2001)
    handlers.gameStart()
    truthy(calls.enabled and calls.reset)
    handlers.battleEnd("overkill")
    eq(calls.write, "battle_overkill"); truthy(calls.disabled)
    truthy(#lines >= 2)
    -- soft-fail path when the profiler cannot write
    local warned = {}
    local ModFail = {
        log = { warn = function(fmt, ...) warned[#warned + 1] = string.format(fmt, ...) end,
            info = function() end, debug = function() end },
        loader = {
            mods = function() return {} end, get = function() return nil end,
            conflicts = function() return nil, "unavailable" end,
            inspectConflict = function() return nil end,
            profiles = { active = function() return nil end },
        },
        debug = { profiler = {
            enable = function() return true end, reset = function() return true end,
            disable = function() return true end, write = function() return nil, "no dump folder" end,
        } },
        keys = { bind = function(_, fn) fn(); return { unbind = function() return true end } end },
        game = { on = function(ev, fn) handlers[ev] = fn; return function() end end },
        ui = { toast = function() return true end },
    }
    loadExample("LoaderInspector", ModFail)
    handlers.battleEnd("win")
    truthy(warned[#warned]:find("no dump folder", 1, true))
end)
