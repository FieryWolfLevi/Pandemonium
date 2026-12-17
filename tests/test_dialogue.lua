local dlg = require("api.dialogue")
local defs = require("api.dialogue_defs")
local test, eq = T.test, T.eq

local function logged(sub)
    for _, l in ipairs(T.logs) do if l:find(sub, 1, true) then return true end end
    return false
end

local ENGINE = { "RegisterHook", "FindFirstOf", "FindAllOf", "StaticFindObject", "LoadAsset", "FText",
    "ExecuteWithDelay", "ExecuteInGameThread", "FName", "PndmAudio" }

local function ftext(s)
    return { __s = s, ToString = function(self) return self.__s end }
end

local function obj(props)
    props = props or {}
    props.IsValid = function() return true end
    return props
end

local function widget()
    local w = obj()
    w.TextBlock_1Line = obj()
    w.shown = {}
    function w:OnChangedCurrentDialogueText_Event(t)
        self.shown[#self.shown + 1] = type(t) == "table" and t:ToString() or tostring(t)
    end
    function w:Out() self.outCalled = true end
    return w
end

local function sound(duration)
    return obj({ Duration = duration })
end

local function pickLang(map, lang)
    lang = (lang or "ja-JP"):lower()
    local base = lang:match("^(%a+)")
    return map[lang] or (base and map[base]) or map.en
end

local function makeEnv()
    local env = {
        delays = {}, hooks = {}, widgets = {}, sounds = {}, texts = {}, gameText = {},
        plays = {}, toasts = {}, messages = {}, gameHandlers = {}, added = nil, changed = nil,
    }
    env.world = obj()
    env.gs = obj()
    env.gs.PlaySound2D = function(_, world, snd, volume, pitch)
        env.plays[#env.plays + 1] = { world = world, sound = snd, volume = volume, pitch = pitch }
    end
    env.mg = obj()
    env.mg.AllocateDialogueRequestId = function() return 7 end
    env.mg.ChangeCurrentDialogueTextForRequest = function(_, id, t)
        env.changed = { id = id, text = t:ToString() }
    end
    env.mg.RelayDialogueRequestChanged = function() end

    env.install = function()
        FText = function(s) return ftext(s) end
        ExecuteInGameThread = function(fn) fn() end
        ExecuteWithDelay = function(ms, fn) env.delays[#env.delays + 1] = { ms = ms, fn = fn } end
        RegisterHook = function(path, pre, post)
            env.hooks[#env.hooks + 1] = { path = path, pre = pre, post = post }
            return 1, 2
        end
        FindAllOf = function(class)
            if class == "WB_MainGame_DialogueText_C" then return env.widgets end
            return {}
        end
        FindFirstOf = function(class)
            if class == "World" then return env.world end
            if class == "BCS_MainGameSubsystem" then return env.mg end
            return nil
        end
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__GameplayStatics" then return env.gs end
            return nil
        end
        LoadAsset = function(path) return env.sounds[path] end
        FName = function(s) return s end
    end
    return env
end

local function withEngine(fn)
    local saved = {}
    for _, n in ipairs(ENGINE) do saved[n] = rawget(_G, n) end
    local env = makeEnv()
    env.install()
    dlg._reset()
    local ok, err = xpcall(fn, debug.traceback, env)
    for _, n in ipairs(ENGINE) do rawset(_G, n, saved[n]) end
    if not ok then error(err, 0) end
end

local function fakeMod(env, id)
    local Mod = {
        id = id or "DM",
        lang = { current = function() return env.lang or "ja-JP" end },
        text = {
            get = function(key, lang)
                local v = env.texts[key]
                if v == nil then v = env.gameText[key] end
                if type(v) == "table" then return pickLang(v, lang) end
                return v
            end,
            add = function(group, key, langs)
                env.added = { group = group, key = key, langs = langs }
                env.texts[key] = langs
                return true
            end,
        },
        game = {
            on = function(name, fn)
                if env.rejectEvents and env.rejectEvents[name] then error("unknown event '" .. name .. "'") end
                env.gameHandlers[name] = env.gameHandlers[name] or {}
                table.insert(env.gameHandlers[name], fn)
                return function()
                    local list = env.gameHandlers[name]
                    for i, f in ipairs(list) do if f == fn then table.remove(list, i); return true end end
                    return false
                end
            end,
            state = function() return { turn = 3, player = { alcohol = 5, max = 20 }, fam = { alcohol = 7 } } end,
        },
        ui = {
            toast = function(text, seconds) env.toasts[#env.toasts + 1] = { text = text, seconds = seconds } end,
            message = function(title, body, buttons, fn)
                local m = { title = title, body = body, buttons = buttons, callback = fn, closed = false }
                function m:close() self.closed = true end
                env.messages[#env.messages + 1] = m
                return m
            end,
        },
    }
    return Mod
end

test("dialogue: standalone choices resolve text and guard callbacks", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true, cleanups = {} }, nil, Mod)
        env.texts.PROMPT = { en = "Pick one" }
        env.texts.OPTION_A = { en = "First" }
        env.lang = "en"
        local picked = 0
        local handle = assert(d.choice { prompt = "PROMPT", options = {
            { text = "No callback" },
            { text = "OPTION_A", onPick = function() picked = picked + 1 end },
            { text = "Hidden", when = function() return false end },
        } })
        eq(env.messages[1].title, "Pick one")
        eq(#env.messages[1].buttons, 2); eq(env.messages[1].buttons[2], "First")
        env.messages[1].callback("bogus", 0)
        env.messages[1].callback("bogus", 3)
        env.messages[1].callback("First", 2)
        env.messages[1].callback("First", 2)
        eq(picked, 1)
        T.truthy(handle)

        assert(d.choice { prompt = "PROMPT", options = { { text = "No callback" },
            { text = "OPTION_A", onPick = function() picked = picked + 1 end } } })
        env.messages[2].callback("No callback", 1)
        eq(picked, 1)

        local rec = { id = "M", enabled = true, cleanups = {} }
        local d2 = dlg.forMod(rec, nil, Mod)
        assert(d2.choice { prompt = "PROMPT", options = { { text = "Go", onPick = function() picked = picked + 1 end } } })
        rec.enabled = false
        env.messages[3].callback("Go", 1)
        eq(picked, 1)
        rec.cleanups[1]()
        eq(env.messages[3].closed, true)
        eq(select(2, d.choice { prompt = "MISSING", options = { { text = "Go" } } }), "no text for prompt 'MISSING'")
    end)
end)

local function runNext(env)
    local d = table.remove(env.delays, 1)
    if d then d.fn() end
    return d
end

local function runAll(env)
    local n = 0
    while #env.delays > 0 and n < 200 do
        runNext(env)
        n = n + 1
    end
    return n
end

test("dialogue defs: language fallback, validation, timing", function()
    eq(defs.pickText({ en = "E", ja = "J" }, "ja-JP"), "J")
    eq(defs.pickText({ fr = "F" }, "en"), "F")
    eq(defs.pickText({ ja = "J" }, "en"), "J")
    eq(defs.pickText(nil, "en"), nil)
    eq(defs.candidates("zh-Hans-CN")[1], "zh-hans-cn")
    eq(defs.candidates("zh-Hans-CN")[2], "zh")

    local langs = assert(defs.normalizeLangs({ EN = "Hello", ja_JP = "Konnichiwa" }))
    eq(langs.en, "Hello"); eq(langs["ja-jp"], "Konnichiwa")
    eq(assert(defs.normalizeLangs("plain")).en, "plain")
    local _, e1 = defs.normalizeLangs({ en = 5 }); T.contains(e1, "string")
    local _, e2 = defs.normalizeLangs({}); T.contains(e2, "empty")

    eq(defs.validateKey("MY_KEY"), "MY_KEY")
    eq(select(2, defs.validateKey("")), "key must be a non-empty string")
    T.contains((select(2, defs.validateKey("bad key"))), "spaces")
    eq(defs.looksLikeKey("BATTLE_BOTTLE_PHASE000_450"), true)
    eq(defs.looksLikeKey("hello there"), false)

    T.truthy(defs.estimateSeconds("short") >= 2.5)
    eq(defs.estimateSeconds(string.rep("x", 1000)), 12)
    eq(defs.clampSeconds(0), 0.5); eq(defs.clampSeconds(1000), 60); eq(defs.clampSeconds(nil), 4)
end)

test("dialogue defs: weighted pool honours weight and when", function()
    local list = assert(defs.normalizePool({
        { key = "A", weight = 1 },
        { key = "B", weight = 3 },
        { key = "C", when = function() return false end },
        "D",
    }))
    eq(#list, 4)
    eq((defs.pickWeighted(list, nil, function() return 0 end)), "A")
    eq((defs.pickWeighted(list, nil, function() return 0.79 end)), "B")
    eq((defs.pickWeighted(list, nil, function() return 0.99 end)), "D")
    eq((defs.pickWeighted(list, nil, function() return 0.5 end)), "B")
    eq(defs.pickWeighted({ { key = "X", weight = 0 } }, nil), nil)
    eq(defs.pickWeighted({ { key = "X", when = function() return false end } }, nil), nil)
    local first = defs.pickWeighted({ { key = "X" }, { key = "Y" } }, nil, function() return 1 end)
    eq(first, "Y")
    local _, e = defs.normalizePool({ { key = "X", weight = -1 } }); T.contains(e, "weight")
    local _, e2 = defs.normalizePool({}); T.contains(e2, "empty")
    -- a when() that throws is skipped, not fatal
    eq((defs.pickWeighted({ { key = "X", when = function() error("boom") end }, { key = "Y" } }, nil, function() return 0.9 end)), "Y")
end)

test("dialogue: add registers text and say plays subtitle + voice in the current language", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        eq(d.add({ key = "MY_HELLO", text = { en = "Hello", ja = "Konnichiwa" } }), true)
        eq(env.added.group, "Event"); eq(env.added.key, "MY_HELLO"); eq(env.added.langs.en, "Hello")

        local w = widget(); env.widgets = { w }
        env.sounds["/Game/Bacchus/Audio/Voice/MY_HELLO"] = sound(2.0)
        local h = d.say("MY_HELLO")
        T.truthy(h)
        eq(w.shown[1], nil) -- deferred one frame
        runNext(env)        -- pump
        eq(w.shown[1], "Konnichiwa")
        eq(#env.plays, 1)
        eq(env.plays[1].sound, env.sounds["/Game/Bacchus/Audio/Voice/MY_HELLO"])
        T.truthy(h:isActive())
        local done = 0
        h:onFinished(function() done = done + 1 end)
        runAll(env)
        eq(done, 1); eq(h:isActive(), false)
    end)
end)

test("dialogue: say uses the explicit language and a missing voice is silent", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        d.add({ key = "LINE", text = { en = "Hello", de = "Hallo" }, voice = false })
        local w = widget(); env.widgets = { w }
        local h = d.say("LINE", { lang = "de" })
        T.truthy(h)
        runAll(env)
        eq(w.shown[1], "Hallo")
        eq(#env.plays, 0)
    end)
end)

test("dialogue: an added line can point at a specific cooked voice asset", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        d.add({ key = "VOICED", text = { en = "Hi" }, voice = "/Game/Mods/Voice/VOICED" })
        env.sounds["/Game/Mods/Voice/VOICED"] = sound(1.0)
        local w = widget(); env.widgets = { w }
        d.say("VOICED")
        runAll(env)
        eq(#env.plays, 1)
        eq(env.plays[1].sound, env.sounds["/Game/Mods/Voice/VOICED"])
    end)
end)

test("dialogue: an added line plays a WAV/OGG file on the voice bus", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local played, stopped = {}, {}
        Mod.audio = {
            playFile = function(file, opts)
                local h = { file = file, opts = opts }
                played[#played + 1] = h
                return h
            end,
        }
        _G.PndmAudio = { stop = function(h) stopped[#stopped + 1] = h; return true end }
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        eq(d.addLine({ key = "MY_VOICE", text = { en = "Hi there" }, voice = "voice/hello.ogg" }), true)
        local w = widget(); env.widgets = { w }
        T.truthy(d.say("MY_VOICE"))
        runAll(env)
        eq(w.shown[1], "Hi there")
        eq(#played, 1)
        eq(played[1].file, "voice/hello.ogg")
        eq(played[1].opts.bus, "voice")

        -- a new line stops the previous mod voice file
        T.truthy(d.say("MY_VOICE"))
        runAll(env)
        eq(#played, 2)
        eq(#stopped, 1)
        eq(stopped[1], played[1])
    end)
end)

test("dialogue: replaceLine changes text and voice and restoreLine undoes both", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local calls, restored = {}, 0
        Mod.audio = {
            replace = function(target, file, opts)
                calls[#calls + 1] = { target = target, file = file, opts = opts }
                return {
                    restore = function() restored = restored + 1; return true end,
                    isActive = function() return true end,
                }
            end,
        }
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.GAME_LINE = "Original line"
        eq(d.replaceLine("GAME_LINE", { text = { en = "Replaced line" }, voice = "voice/new.ogg" }), true)
        eq(#calls, 1)
        eq(calls[1].target, "GAME_LINE")
        eq(calls[1].file, "voice/new.ogg")
        eq(calls[1].opts.bus, "voice")

        local w = widget(); env.widgets = { w }
        env.hooks[1].pre(nil, obj({ Text = ftext("Original line"), TextKey = "GAME_LINE" }))
        eq(w.shown[1], "Replaced line")
        -- a request without a key still matches through the original displayed text
        env.hooks[1].pre(nil, obj({ Text = ftext("Original line") }))
        eq(w.shown[2], "Replaced line")

        eq(d.restoreLine("GAME_LINE"), true)
        eq(restored, 1)
        eq(d.restoreLine("GAME_LINE"), false)
        local before = #w.shown
        env.hooks[1].pre(nil, obj({ Text = ftext("Original line"), TextKey = "GAME_LINE" }))
        eq(#w.shown, before) -- no edit is applied any more
    end)
end)

test("dialogue: replaceLine accepts text only and validates its arguments", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local audioCalls = 0
        Mod.audio = { replace = function() audioCalls = audioCalls + 1; return { restore = function() end } end }
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        eq(d.replaceLine("TEXT_ONLY", { text = { en = "Only text" } }), true)
        eq(audioCalls, 0)
        local a, e = d.replaceLine("K", {}); eq(a, nil); T.contains(e, "text and/or")
        local b, e2 = d.replaceLine("K", { voice = "voice/x.txt" }); eq(b, nil); T.contains(e2, "wav")
        local c, e3 = d.replaceLine("K", { voice = "/Game/Bacchus/Audio/Voice/K" }); eq(c, nil); T.contains(e3, "Mod.audio.replace")
        local f, e4 = d.replaceLine("K", 5); eq(f, nil); T.contains(e4, "replaceLine")
    end)
end)

test("dialogue: a file voice fails soft when Mod.audio is unavailable", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        eq(d.addLine({ key = "NO_AUDIO", text = { en = "Still shown" }, voice = "voice/x.ogg" }), true)
        local w = widget(); env.widgets = { w }
        T.truthy(d.say("NO_AUDIO"))
        runAll(env)
        eq(w.shown[1], "Still shown")
        T.truthy(logged("Mod.audio.playFile is unavailable"))
        -- replaceLine keeps the text replacement even without native audio
        eq(d.replaceLine("NO_AUDIO", { text = { en = "New text" }, voice = "voice/y.ogg" }), true)
    end)
end)

test("dialogue: one mod line at a time, the rest is queued", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.A = "first"
        env.gameText.B = "second"
        env.sounds["/Game/Bacchus/Audio/Voice/A"] = sound(2.0)
        env.sounds["/Game/Bacchus/Audio/Voice/B"] = sound(2.0)
        local w = widget(); env.widgets = { w }
        local h1, h2 = d.say("A"), d.say("B")
        T.truthy(h1); T.truthy(h2)
        runNext(env) -- pump: A
        eq(w.shown[1], "first")
        runNext(env) -- second enqueue's pump is a no-op while A is active
        eq(w.shown[#w.shown], "first")
        runNext(env) -- 150 ms re-assert
        eq(w.shown[#w.shown], "first")
        runNext(env) -- A finished -> B starts
        eq(w.shown[#w.shown], "second")
        eq(#env.plays, 2)
    end)
end)

test("dialogue: replace shows new text through the request hook", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.GAME_LINE = "Original line"
        eq(d.replace("GAME_LINE", "Modded line"), true)
        eq(#env.hooks, 1)
        eq(env.hooks[1].path, "/Script/Bacchus.BCS_MainGameSubsystem:RelayDialogueRequestChanged")

        local w = widget(); env.widgets = { w }
        local req = obj({ Text = ftext("Original line"), TextKey = "GAME_LINE" })
        env.hooks[1].pre(nil, req)
        eq(w.shown[1], "Modded line")
        runAll(env)
        eq(w.shown[#w.shown], "Modded line")
    end)
end)

test("dialogue: redirect uses the new key's text and voice", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.OLD = "Old"
        env.gameText.NEW = "New line"
        env.sounds["/Game/Bacchus/Audio/Voice/NEW"] = sound(1.5)
        eq(d.redirect("OLD", "NEW"), true)

        local w = widget(); env.widgets = { w }
        env.hooks[1].pre(nil, obj({ Text = ftext("Old"), TextKey = "OLD" }))
        eq(w.shown[1], "New line")
        eq(#env.plays, 1)
        eq(env.plays[1].sound, env.sounds["/Game/Bacchus/Audio/Voice/NEW"])
    end)
end)

test("dialogue: replacement can be matched by its displayed text when no key is exposed", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.ONLY_TEXT = "Known body"
        eq(d.replace("ONLY_TEXT", "Replaced body"), true)
        local w = widget(); env.widgets = { w }
        env.hooks[1].pre(nil, obj({ Text = ftext("Known body") }))
        eq(w.shown[1], "Replaced body")
    end)
end)

test("dialogue: react on drink builds a context and says the returned key", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.REACT = "Reaction line"
        local seen
        local off = d.react("drink", function(ctx)
            seen = ctx
            if ctx.drink and ctx.drink.id == 101 then return "REACT" end
        end)
        T.truthy(off)
        eq(#env.gameHandlers.drink, 1)
        env.gameHandlers.drink[1]({ who = "player", drinks = { { id = 101, name = "Hellmouth", alcohol = 1 } } })
        eq(seen.event, "drink"); eq(seen.who, "player"); eq(seen.drink.id, 101); eq(seen.state.turn, 3)
        local w = widget(); env.widgets = { w }
        runAll(env)
        eq(w.shown[1], "Reaction line")
        eq(w.shown[#w.shown], "")
        off()
        seen = nil
        env.gameHandlers.drink[1]({ who = "fam", drinks = { { id = 101 } } })
        eq(seen, nil) -- our handler was unsubscribed
    end)
end)

test("dialogue: react maps win/lose/draw and ruleChange to battle events", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        local got = {}
        d.react("win", function(ctx) got[#got + 1] = "win:" .. tostring(ctx.result) .. ":" .. tostring(ctx.event) end)
        d.react("lose", function(ctx) got[#got + 1] = "lose:" .. tostring(ctx.result) end)
        d.react("draw", function(ctx) got[#got + 1] = "draw:" .. tostring(ctx.result) end)
        d.react("ruleChange", function(ctx) got[#got + 1] = "rule:" .. tostring(ctx.rules[1]) end)
        eq(#env.gameHandlers.battleEnd, 1) -- one shared source
        env.gameHandlers.battleEnd[1]("overkill")
        env.gameHandlers.battleEnd[1]("lose")
        env.gameHandlers.battleEnd[1]("draw")
        env.gameHandlers.ruleChanged[1]({ "R_01" })
        eq(table.concat(got, ","), "win:overkill:win,lose:lose,draw:draw,rule:R_01")
    end)
end)

test("dialogue: react on trick and turnStart", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        local trick, turn
        d.react("trick", function(ctx) trick = ctx end)
        d.react("turnStart", function(ctx) turn = ctx end)
        env.gameHandlers.trickUsed[1]({ id = 3001, name = "Sobering Sip" })
        env.gameHandlers.turnStart[1]({ turn = 9, player = { alcohol = 3 } })
        eq(trick.card.id, 3001); eq(trick.trick.name, "Sobering Sip")
        eq(turn.state.turn, 9); eq(turn.turn, 9)
    end)
end)

test("dialogue: barTalk reacts to BAR_TALK keys in the request hook", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.BAR_TALK_LINE = "Bar line"
        local seen
        d.react("barTalk", function(ctx) seen = ctx; return "BAR_TALK_LINE" end)
        local w = widget(); env.widgets = { w }
        env.hooks[1].pre(nil, obj({ Text = ftext("Tap tap"), TextKey = "BAR_TALK_01", Speaker = ftext("Femme") }))
        runNext(env) -- deferred dispatch (0 ms)
        eq(seen.event, "barTalk"); eq(seen.key, "BAR_TALK_01"); eq(seen.text, "Tap tap"); eq(seen.speaker, "Femme")
        eq(seen.state.turn, 3)
        runAll(env)
        eq(w.shown[1], "Bar line")
        eq(w.shown[#w.shown], "")
    end)
end)

test("dialogue: unsupported event sources warn but emit() still feeds reactions", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        env.rejectEvents = { soul = true, soulGained = true }
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        local seen
        d.react("soul", function(ctx) seen = ctx.soul end)
        T.truthy(logged("reactions for 'soul' are not available"))
        d.emit("soul", { soul = { id = 42 } })
        eq(seen.id, 42)
        eq(d.emit("nonsense", {}), 0)
    end)
end)

test("dialogue: pools pick weighted keys and say the winner", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.A = "Line A"; env.gameText.B = "Line B"
        local p, err = d.pool({
            { key = "A", weight = 0 },
            { key = "B", weight = 1, when = function(ctx) return ctx and ctx.allow end },
        })
        T.truthy(p); eq(err, nil)
        eq(p:pick({ allow = false }), nil)
        eq(p({ allow = true }, function() return 0.5 end), "B")
        local w = widget(); env.widgets = { w }
        local h, key = p:say({ allow = true }, { rng = function() return 0.1 end })
        T.truthy(h); eq(key, "B")
        runAll(env)
        eq(w.shown[1], "Line B")
        eq(w.shown[#w.shown], "")
    end)
end)

test("dialogue: subtitle shows through the widget and falls back to a toast", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        eq(type(Mod.ui.subtitle), "function")
        local w = widget(); env.widgets = { w }
        T.truthy(d.subtitle("Mod message", 2))
        runAll(env)
        eq(w.shown[1], "Mod message")
        eq(#env.plays, 0)

        env.widgets = {}
        T.truthy(d.subtitle("No widget", 3))
        runAll(env)
        eq(env.toasts[1].text, "No widget"); eq(env.toasts[1].seconds, 3)
    end)
end)

test("dialogue: native request path is attempted by default and can be disabled", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        env.gameText.LINE = "Native line"
        local w = widget(); env.widgets = { w }
        d.say("LINE")
        runAll(env)
        eq(env.changed.id, 7); eq(env.changed.text, "Native line")
        eq(w.shown[1], "Native line")
        eq(w.shown[#w.shown], "")

        env.changed = nil
        d.say("LINE", { native = false })
        runAll(env)
        eq(env.changed, nil)
    end)
end)

test("dialogue: add works without Mod.text and duplicate keys are rejected across mods", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        Mod.text = nil
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        eq(d.add({ key = "LOCAL", text = { en = "Local text" } }), true)
        T.truthy(logged("Mod.text is unavailable"))
        local w = widget(); env.widgets = { w }
        T.truthy(d.say("LOCAL"))
        runAll(env)
        eq(w.shown[1], "Local text")
        eq(w.shown[#w.shown], "")

        local Mod2 = fakeMod(env, "Other")
        local d2 = dlg.forMod({ id = "Other", enabled = true }, nil, Mod2)
        local ok, err = d2.add({ key = "LOCAL", text = { en = "Clash" } })
        eq(ok, nil); T.contains(err, "already defined")
    end)
end)

test("dialogue: invalid arguments return errors instead of throwing", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        eq((d.add({})), nil)
        eq((d.say("")), nil)
        eq((d.say("MISSING_KEY")), nil)
        eq((d.replace("K", 5)), nil)
        eq((d.redirect("K", "bad key")), nil)
        eq((d.pool({})), nil)
        eq((d.subtitle("")), nil)
        eq(pcall(d.react, "nope", function() end), false)
        eq(pcall(d.react, "drink", "nope"), false)
        local handle = d.subtitle("ok")
        T.truthy(handle)
        eq(handle:cancel(), true)
        runAll(env)
        eq(handle:isActive(), false)
    end)
end)

test("dialogue: disabled mods do not deliver queued lines", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local rec = { id = "M", enabled = true }
        local d = dlg.forMod(rec, nil, Mod)
        env.gameText.LINE = "Line"
        d.say("LINE")
        rec.enabled = false
        local w = widget(); env.widgets = { w }
        runAll(env)
        eq(#w.shown, 0)
    end)
end)

test("dialogue: subtitle auto-dismisses widget after requested duration", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local d = dlg.forMod({ id = "M", enabled = true }, nil, Mod)
        local w = widget(); env.widgets = { w }
        local h = d.subtitle("Auto dismiss", 1.5)
        T.truthy(h)
        runNext(env) -- 1ms pump -> delivers subtitle
        eq(w.shown[1], "Auto dismiss")
        eq(w.outCalled, nil)
        runAll(env) -- drains 150ms re-assert + 1500ms done()
        eq(w.shown[#w.shown], "")
        eq(w.outCalled, true)
        eq(h:isActive(), false)
    end)
end)

test("dialogue: say falls back to the UI subtitle overlay and auto-dismisses", function()
    withEngine(function(env)
        local Mod = fakeMod(env)
        local seen = {}
        local dismissed = false
        Mod.ui.subtitle = function(text, seconds)
            seen[#seen + 1] = { text = text, seconds = seconds }
            env.delays[#env.delays + 1] = { ms = seconds * 1000, fn = function() dismissed = true end }
            return true
        end
        local played = nil
        Mod.audio = {
            playFile = function(file, opts)
                played = { file = file, opts = opts }
                return { file = file }
            end,
        }
        local d = dlg.forMod({ id = "M", enabled = true, cleanups = {} }, nil, Mod)
        eq(d.addLine({ key = "BAR_LINE", text = { en = "Bar subtitle line" }, voice = "voice/bar.wav" }), true)
        env.widgets = {}
        local h = d.say("BAR_LINE", { seconds = 4 })
        T.truthy(h)
        runNext(env)
        eq(#seen, 1)
        eq(seen[1].text, "Bar subtitle line")
        eq(seen[1].seconds, 4)
        eq(played.file, "voice/bar.wav")
        eq(dismissed, false)

        eq(h:isActive(), true)
        runAll(env)
        eq(dismissed, true)
        eq(h:isActive(), false)
    end)
end)
