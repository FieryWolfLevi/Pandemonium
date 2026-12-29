local media = require("api.media")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local GLOBALS = {
    "FindAllOf", "FindFirstOf", "StaticFindObject", "LoadAsset",
    "NotifyOnNewObject", "UnregisterNotify", "RegisterHook", "ExecuteWithDelay",
    "ExecuteInGameThread", "PndmAudio",
}

local function makeEnv()
    local env = {
        delayed = {}, hooks = {}, notifiers = {},
        sources = {}, players = {}, textures = {}, waves = {},
        played = {}, sounds = {}, nextAddress = 0,
    }
    local function addr()
        env.nextAddress = env.nextAddress + 1
        return env.nextAddress
    end
    local function makeObj(name, cls, path)
        local o = { __name = name, __cls = cls or "Object", __path = path, __addr = addr() }
        function o:IsValid() return self.__valid ~= false end
        function o:GetFName()
            local name = self.__name
            return { ToString = function() return name end }
        end
        function o:GetFullName()
            if self.__full then return self.__full end
            return self.__cls .. " " .. (self.__path or ("/Game/Test/" .. self.__name)) .. "." .. self.__name
        end
        function o:GetAddress() return self.__addr end
        function o:GetClass() return self.__classObj or env.objectClass end
        return o
    end
    env.makeObj, env.addr = makeObj, addr

    env.world = makeObj("World", "World", "/Game/Maps/World")
    env.objectClass = makeObj("Object", "Class", "/Script/CoreUObject.Object")
    env.bpl = makeObj("BlueprintPathsLibrary", "BlueprintPathsLibrary", "/Script/Engine.Default__BlueprintPathsLibrary")
    function env.bpl:ConvertRelativePathToFull(rel)
        if rel:sub(1, 1) == "/" or rel:match("^%a:[/\\]") then return rel end
        return "/cwd/" .. rel
    end
    env.gs = makeObj("GameplayStatics", "GameplayStatics", "/Script/Engine.Default__GameplayStatics")
    function env.gs:PlaySound2D(world, sound, volume, pitch)
        env.played[#env.played + 1] = { world = world, sound = sound, volume = volume, pitch = pitch }
        local comp = env.makeObj("AudioComponent" .. #env.played, "AudioComponent")
        comp.stopped = 0
        function comp:Stop() self.stopped = self.stopped + 1 end
        return comp
    end

    env.findFirst = { World = env.world, PlayerController = env.world, GameInstance = env.world }
    env.findAll = {
        FileMediaSource = env.sources, MediaPlayer = env.players,
        MediaTexture = env.textures, SoundWave = env.waves,
    }

    return env
end

local function install(env)
    env.saved = {}
    for _, name in ipairs(GLOBALS) do env.saved[name] = rawget(_G, name) end

    _G.FindFirstOf = function(cls) return env.findFirst[cls] end
    _G.FindAllOf = function(cls) return env.findAll[cls] or {} end
    _G.StaticFindObject = function(path)
        if path == "/Script/Engine.Default__BlueprintPathsLibrary" then return env.bpl end
        if path == "/Script/Engine.Default__GameplayStatics" then return env.gs end
        return env.sounds[path]
    end
    _G.LoadAsset = function(path) return env.sounds[path] end
    _G.NotifyOnNewObject = function(class, fn) env.notifiers[class] = fn; return true end
    _G.RegisterHook = function(path, pre) env.hooks[path] = pre; return true end
    _G.ExecuteWithDelay = function(ms, fn) env.delayed[#env.delayed + 1] = { ms = ms, fn = fn } end
    _G.ExecuteInGameThread = function(fn) fn() end
end

local function restore(env)
    for _, name in ipairs(GLOBALS) do rawset(_G, name, env.saved[name]) end
end

local function withEnv(env, fn)
    install(env)
    local ok, err = xpcall(fn, debug.traceback)
    restore(env)
    if not ok then error(err, 0) end
end

local function pump(env)
    local q = env.delayed
    env.delayed = {}
    for _, item in ipairs(q) do item.fn() end
end

local function newSource(env, name, filePath)
    local src = env.makeObj(name, "FileMediaSource", "/Game/Bacchus/Movie/Fam/" .. name)
    src.FilePath = filePath
    env.sources[#env.sources + 1] = src
    return src
end

local function newPlayer(env, src)
    local p = env.makeObj("MediaPlayer", "MediaPlayer", "/Game/Bacchus/Movie/MP")
    p.MediaSource = src
    p.playing = false
    p.opened, p.rewinds = 0, 0
    function p:IsPlaying() return self.playing end
    function p:OpenSource(s) self.MediaSource = s; self.opened = self.opened + 1 end
    function p:Play() self.playing = true end
    function p:Rewind() self.rewinds = self.rewinds + 1 end
    function p:GetUrl()
        local s = self.MediaSource
        return s and s.FilePath or ""
    end
    env.players[#env.players + 1] = p
    return p
end

local function newTexture(env, name, player)
    local t = env.makeObj(name, "MediaTexture", "/Game/Bacchus/Movie/Fam/" .. name)
    t.MediaPlayer = player
    env.textures[#env.textures + 1] = t
    return t
end

local function audioMod(env, id, dir)
    env.sounds["/Game/Bacchus/Audio/Voice/KEY"] = env.makeObj("KEY", "SoundWave", "/Game/Bacchus/Audio/Voice/KEY")
    env.sounds["/Game/Custom/SFX"] = env.makeObj("SFX", "SoundWave", "/Game/Custom/SFX")
    local a = env.makeObj("KEY", "SoundWave", "/Game/Bacchus/Audio/Voice/KEY")
    a.__full = "SoundWave /Game/Bacchus/Audio/Voice/KEY.KEY"
    local b = env.makeObj("MENU", "SoundWave", "/Game/Custom/Menu")
    b.__full = "SoundWave /Game/Custom/Menu.MENU"
    env.waves = { a, b }
    env.findAll.SoundWave = env.waves
    return media.forMod({ id = id or "M", dir = dir or "/cwd/Mods/M/" }, { fs = fs }, nil)
end

-- Minimal native audio mixer mock. `env.mixer.plays` keeps every play() call (handle + opts).
local function mockMixer(env)
    local mx = { loaded = {}, plays = {}, stops = {} }
    function mx.available() return true end
    function mx.load(path)
        local id = { path = path }
        mx.loaded[#mx.loaded + 1] = id
        return id
    end
    function mx.play(id, opts)
        local h = { id = id, opts = opts, playing = true }
        mx.plays[#mx.plays + 1] = h
        return h
    end
    function mx.stop(h)
        if h then h.playing = false end
        mx.stops[#mx.stops + 1] = h
        return true
    end
    function mx.isPlaying(h) return h ~= nil and h.playing == true end
    function mx.setBusVolume() return true end
    function mx.getBusVolume() return 1 end
    env.mixer = mx
    _G.PndmAudio = mx
    return mx
end

-- A Mod table with just what api.media needs: a text snapshot and a dialogue event bus.
local function modWithText(env, entries, id, dir, lang, owner)
    local handlers = env.handlers or {}
    local offs = {}
    local Mod = {
        id = id or "M",
        lang = { current = function() return lang or "en" end },
        text = {
            entries = function() return entries or {} end,
            version = function() return 0 end,
        },
        game = {
            on = function(name, fn)
                if owner and owner.enabled == false then return function() return false end end
                handlers[name] = handlers[name] or {}
                table.insert(handlers[name], fn)
                local off = function()
                    for i, f in ipairs(handlers[name] or {}) do
                        if f == fn then table.remove(handlers[name], i); return true end
                    end
                    return false
                end
                offs[#offs + 1] = off
                if owner then
                    return require("core.ownership").subscription(owner, "game event " .. tostring(name), off)
                end
                return off
            end,
        },
    }
    env.handlers = handlers
    return Mod
end

local function emitDialogue(env, text)
    for _, fn in ipairs((env.handlers and env.handlers.dialogue) or {}) do fn(text, "Femme") end
end

local function pumpAll(env, limit)
    local n = 0
    while #env.delayed > 0 and n < (limit or 50) do
        local q = env.delayed
        env.delayed = {}
        for _, item in ipairs(q) do item.fn() end
        n = n + 1
    end
    return n
end

-----------------------------------------------------------------------------------------------
-- pure helpers
-----------------------------------------------------------------------------------------------
test("media: basename and name keys", function()
    eq(media.basename("/a/b/T_X.mp4"), "T_X")
    eq(media.basename("T_FAM_DRINK_A_TYPEA_01"), "T_FAM_DRINK_A_TYPEA_01")
    eq(media.basename("C:\\Game\\Movie\\T_X.mp4"), "T_X")
    eq(media.nameKey("/Game/Movie/Fam/T_X.mp4"), "t_x")
    eq(media.nameKey(""), "")
    eq(media.basename(nil), "")
end)

test("media: sound paths and voice keys", function()
    eq(media.soundPath("BATTLE_KEY"), "/Game/Bacchus/Audio/Voice/BATTLE_KEY")
    eq(media.soundPath("/Game/Custom/SFX"), "/Game/Custom/SFX")
    eq(media.soundPath(""), nil)
    eq(media.soundPath(nil), nil)
end)

test("media: native paths and path comparison", function()
    eq(media.nativePath("Z:/Game/Mods/M/x.mp4", true), "Z:\\Game\\Mods\\M\\x.mp4")
    eq(media.nativePath("Z:\\Game\\x.mp4", false), "Z:/Game/x.mp4")
    T.truthy(media.samePath("Z:\\A\\B.mp4", "z:/a/b.mp4"))
    T.truthy(media.samePath("file:///Z:/a/b.mp4", "Z:/a/b.mp4"))
    T.falsy(media.samePath("Z:/a/b.mp4", "Z:/a/c.mp4"))
end)

test("media: voice paths, text normalisation and the reverse index", function()
    T.truthy(media.isVoicePath("/Game/Bacchus/Audio/Voice/KEY"))
    T.falsy(media.isVoicePath("/Game/Custom/Menu"))
    eq(media.normalizeText("  a\r\nb \r\n"), "a\nb")
    eq(media.normalizeText("   "), nil)
    local variants = media.textVariants("  one\n two  ")
    eq(variants[1], "one\n two")
    eq(variants[2], "one two")
    local index = media.buildReverseIndex({
        { key = "A", text = "Same line" },
        { key = "B", text = "Same line" },
        { key = "C", text = "" },
        { key = "D", text = "Other" },
    })
    local keys = media.keysForText(index, "  Same   line ")
    eq(table.concat(keys, ","), "A,B")
    eq(#media.keysForText(index, "missing"), 0)
    eq(media.clampVolume(-1), 0)
    eq(media.clampVolume(9), 2)
    eq(media.clampVolume("loud"), 1)
end)

test("media: source matching by name and file", function()
    local env = makeEnv()
    local src = newSource(env, "T_FAM_X", "/Game/Bacchus/Movie/Fam/T_FAM_X.mp4")
    T.truthy(media.sourceMatches(src, "t_fam_x"))
    T.truthy(media.sourceMatches(src, "T_FAM_X"))
    T.falsy(media.sourceMatches(src, "other"))
end)

-----------------------------------------------------------------------------------------------
-- audio
-----------------------------------------------------------------------------------------------
test("audio: play by voice key and asset path", function()
    local env = makeEnv()
    withEnv(env, function()
        media._reset()
        local mod = audioMod(env)
        local comp = mod.audio.play("KEY", { volume = 0.5, pitch = 1.25 })
        T.truthy(comp, "play returns an audio component")
        eq(#env.played, 1)
        eq(env.played[1].world, env.world)
        eq(env.played[1].sound.__name, "KEY")
        eq(env.played[1].volume, 0.5)
        eq(env.played[1].pitch, 1.25)

        T.truthy(mod.audio.play("/Game/Custom/SFX"))
        eq(#env.played, 2)
        eq(env.played[2].volume, 1)
        eq(env.played[2].pitch, 1)

        local comp2 = mod.audio.voice("KEY", { volume = 0.2 })
        T.truthy(comp2)
        eq(env.played[3].sound.__name, "KEY")
        eq(env.played[3].volume, 0.2)
        eq(mod.audio.stopAll(), 3)
        eq(comp.stopped, 1); eq(comp2.stopped, 1)
        eq(mod.audio.stopAll(), 0)
    end)
end)

test("audio: invalid input fails soft", function()
    local env = makeEnv()
    withEnv(env, function()
        media._reset()
        local mod = audioMod(env)
        local a, e = mod.audio.play(nil); eq(a, nil); T.contains(e, "asset path")
        local b, e2 = mod.audio.play("KEY", { volume = "loud" }); eq(b, nil); T.contains(e2, "volume")
        local c, e3 = mod.audio.voice(""); eq(c, nil); T.contains(e3, "no key")
        local d, e4 = mod.audio.play("MISSING"); eq(d, nil); T.contains(e4, "asset not found")
        eq(#env.played, 0)
    end)
end)

test("audio: list enumerates loaded SoundWaves", function()
    local env = makeEnv()
    withEnv(env, function()
        media._reset()
        local mod = audioMod(env)
        local all = mod.audio.list()
        eq(#all, 2)
        eq(all[1], "/Game/Bacchus/Audio/Voice/KEY.KEY")
        eq(all[2], "/Game/Custom/Menu.MENU")
        local voice = mod.audio.list("voice")
        eq(#voice, 1)
        eq(voice[1], "/Game/Bacchus/Audio/Voice/KEY.KEY")
        eq(#mod.audio.list("nope"), 0)
        eq(#mod.audio.list(""), 2)
    end)
end)

test("audio: stopAll also stops re-created components for the same sound", function()
    local env = makeEnv()
    withEnv(env, function()
        media._reset()
        local mod = audioMod(env)
        mod.audio.play("KEY")
        local sound = env.sounds["/Game/Bacchus/Audio/Voice/KEY"]
        local comp = env.makeObj("AudioComponentRecreated", "AudioComponent")
        comp.Sound = sound
        comp.stopped = 0
        function comp:Stop() self.stopped = self.stopped + 1 end
        function comp:IsPlaying() return self.stopped == 0 end
        env.findAll.AudioComponent = { comp }
        eq(mod.audio.stopAll(), 2)
        eq(comp.stopped, 1)
        eq(mod.audio.stopAll(), 0)
    end)
end)

test("audio: playFile loads and plays a mod file on the requested bus", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/hello.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local mx = mockMixer(env)
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)
        local h = mod.audio.playFile("voice/hello.ogg", { volume = 0.5, loop = true })
        T.truthy(h)
        eq(#mx.loaded, 1)
        eq(mx.loaded[1].path, dir .. "voice/hello.ogg")
        eq(#mx.plays, 1)
        eq(mx.plays[1].opts.volume, 0.5)
        eq(mx.plays[1].opts.bus, "sfx")
        eq(mx.plays[1].opts.loop, true)

        local h2 = mod.audio.playFile("voice/hello.ogg", { bus = "voice", ignoreVoiceVolume = true })
        T.truthy(h2)
        eq(mx.plays[2].opts.bus, "voice")

        local a, e = mod.audio.playFile("missing.ogg"); eq(a, nil); T.contains(e, "file not found")
        local b, e2 = mod.audio.playFile(nil); eq(b, nil); T.contains(e2, "audio file")
    end)
end)

test("audio: replace mutes the SoundWave, mirrors the file and restores the volume", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/key.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local mx = mockMixer(env)
        local wave = env.makeObj("KEY", "SoundWave", "/Game/Bacchus/Audio/Voice/KEY")
        wave.__full = "SoundWave /Game/Bacchus/Audio/Voice/KEY.KEY"
        wave.Volume = 0.8
        env.sounds["/Game/Bacchus/Audio/Voice/KEY"] = wave
        local Mod = modWithText(env, { { key = "KEY", text = "Hello line" } })
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, Mod)

        local h = mod.audio.replace("KEY", "voice/key.ogg")
        T.truthy(h)
        T.truthy(h:isActive())
        eq(wave.Volume, 0)

        -- the dialogue event plays the file on the voice bus and remembers the handle
        emitDialogue(env, "Hello line")
        eq(#mx.plays, 1)
        eq(mx.plays[1].id.path, dir .. "voice/key.ogg")
        eq(mx.plays[1].opts.bus, "voice")
        eq(wave.Volume, 0)

        -- a new line stops the previous mod voice
        emitDialogue(env, "something else")
        eq(#mx.stops, 1)
        eq(mx.stops[1], mx.plays[1])

        local restored = h:restore()
        eq(restored, true)
        eq(h:isActive(), false)
        eq(wave.Volume, 0.8)
        eq(#mx.stops, 1) -- the voice from the second line was already stopped

        -- restoring while a replacement voice is playing stops it too
        local h2 = mod.audio.replace("KEY", "voice/key.ogg")
        T.truthy(h2)
        emitDialogue(env, "Hello line")
        eq(#mx.plays, 2)
        h2:restore()
        eq(#mx.stops, 2)
        eq(wave.Volume, 0.8)

        local h3 = mod.audio.replace("KEY", "voice/key.ogg")
        T.truthy(h3)
        local restoredAll, restoreAllErr = mod.audio.restoreAll()
        eq(restoredAll, 1); eq(restoreAllErr, nil)
        eq(h3:isActive(), false)
        eq(wave.Volume, 0.8)
        eq(mod.audio.restoreAll(), 0, "repeated restoreAll is safe")
    end)
end)

test("audio: a reloaded SoundWave stays muted while the replacement is active", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/key.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        mockMixer(env)
        local Mod = modWithText(env, { { key = "KEY", text = "Hello" } })
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, Mod)
        local h = mod.audio.replace("KEY", "voice/key.ogg")
        T.truthy(h)

        local recreated = env.makeObj("KEY", "SoundWave", "/Game/Bacchus/Audio/Voice/KEY")
        recreated.Volume = 1
        local observer = env.notifiers["SoundWave"] or env.notifiers["/Script/Engine.SoundWave"]
        T.truthy(observer, "a SoundWave observer was registered")
        observer(recreated)
        eq(recreated.Volume, 0)

        h:restore()
        eq(recreated.Volume, 1)
    end)
end)

test("audio: voice replacement matches the localized line or a bare key", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/key.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local mx = mockMixer(env)
        env.lang = "ja"
        local Mod = modWithText(env, nil, "M", dir, "ja")
        Mod.text.entries = function(lang)
            if lang == "ja" then return { { key = "KEY", text = "こんにちは" } } end
            return { { key = "KEY", text = "Hello" } }
        end
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, Mod)
        local h = mod.audio.replace("KEY", "voice/key.ogg")
        T.truthy(h)

        emitDialogue(env, "こんにちは")
        eq(#mx.plays, 1)
        h:restore()

        local h2 = mod.audio.replace("KEY", "voice/key.ogg")
        T.truthy(h2)
        emitDialogue(env, "KEY") -- the event may carry the key itself
        eq(#mx.plays, 2)
        eq(env.mixer.plays[2].opts.bus, "voice")
    end)
end)

test("audio: non-voice replacements mirror an AudioComponent and follow its loop/stop", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "sfx/menu.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local mx = mockMixer(env)
        local wave = env.makeObj("MENU", "SoundWave", "/Game/Custom/Menu")
        wave.__full = "SoundWave /Game/Custom/Menu.MENU"
        wave.Volume = 1
        wave.bLooping = true
        env.sounds["/Game/Custom/Menu"] = wave
        local comp = env.makeObj("AudioComponentMenu", "AudioComponent")
        comp.Sound = wave
        comp.playing = true
        function comp:IsPlaying() return self.playing end
        env.findAll.AudioComponent = { comp }

        local Mod = modWithText(env, {})
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, Mod)
        local h = mod.audio.replace("/Game/Custom/Menu", "sfx/menu.ogg")
        T.truthy(h)
        eq(wave.Volume, 0)
        T.truthy(#env.delayed > 0, "a poll timer was armed")
        eq(env.delayed[1].ms, 100)
        pumpAll(env, 1)
        eq(#mx.plays, 1)
        eq(mx.plays[1].opts.bus, "sfx")
        eq(mx.plays[1].opts.loop, true)

        -- still playing: no duplicate start
        pumpAll(env, 1)
        eq(#mx.plays, 1)

        comp.playing = false
        pumpAll(env, 1)
        eq(#mx.stops, 1)
        eq(mx.stops[1], mx.plays[1])

        h:restore()
        eq(wave.Volume, 1)
    end)
end)

test("audio: the voice volume setting scales file playback", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/key.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local mx = mockMixer(env)
        local sc = env.makeObj("SC_Voice", "SoundClass", "/Game/Bacchus/Sound/SC_Voice")
        sc.Properties = { Volume = 0.5 }
        env.findAll.SoundClass = { sc }
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)
        local h = mod.audio.playFile("voice/key.ogg", { bus = "voice", volume = 1 })
        T.truthy(h)
        eq(mx.plays[1].opts.volume, 0.5)
    end)
end)

test("audio: replace fails soft without native audio or a file", function()
    local env = makeEnv()
    withEnv(env, function()
        media._reset()
        local dir = T.tmpdir()
        T.write(dir .. "voice.ogg", "ogg")
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)
        local a, e = mod.audio.replace("KEY", "voice.ogg")
        eq(a, nil); T.contains(e, "native audio")
        _G.PndmAudio = { available = function() return false, "no device" end }
        local b, e2 = mod.audio.replace("KEY", "voice.ogg")
        eq(b, nil); T.contains(e2, "no device")
    end)
end)

-----------------------------------------------------------------------------------------------
-- media replacement
-----------------------------------------------------------------------------------------------
test("media: replace redirects FilePath and reloads a playing player", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "videos/fam.mp4", "mp4")
    withEnv(env, function()
        media._reset()
        local src = newSource(env, "T_FAM_X", "/Game/Bacchus/Movie/Fam/T_FAM_X.mp4")
        local player = newPlayer(env, src)
        player.playing = true
        newTexture(env, "T_FAM_X", player)
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)

        local ok, n = mod.media.replace("T_FAM_X", "videos/fam.mp4")
        eq(ok, true); eq(n, 1)
        eq(src.FilePath, dir .. "videos/fam.mp4")
        eq(player.opened, 1); eq(player.rewinds, 1); eq(player.playing, true)

        local list = mod.media.list()
        eq(#list, 1)
        eq(list[1].name, "T_FAM_X")
        eq(list[1].replaced, true)
        eq(list[1].replacement, "videos/fam.mp4")
        eq(list[1].file, dir .. "videos/fam.mp4")

        local ok2, n2 = mod.media.restore("T_FAM_X")
        eq(ok2, true); eq(n2, 1)
        eq(src.FilePath, "/Game/Bacchus/Movie/Fam/T_FAM_X.mp4")
        eq(player.opened, 2)
        local ok3 = mod.media.restore("T_FAM_X")
        eq(ok3, false)
    end)
end)

test("media: a matching texture can replace its differently named source and restore the exact path", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "videos/alias.mp4", "mp4")
    withEnv(env, function()
        media._reset()
        local original = "C:\\Game\\Content\\Movies\\SourceAsset.mp4"
        local src = newSource(env, "SourceAsset", original)
        local player = newPlayer(env, src)
        newTexture(env, "T_FAM_LOGICAL_NAME", player)
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)

        local ok, n = mod.media.replace("T_FAM_LOGICAL_NAME", "videos/alias.mp4")
        eq(ok, true); eq(n, 1)
        eq(src.FilePath, dir .. "videos/alias.mp4")

        local restored, count = mod.media.restore("T_FAM_LOGICAL_NAME")
        eq(restored, true); eq(count, 1)
        eq(src.FilePath, original, "restore preserves the original backslash path exactly")
    end)
end)

test("media: a source claimed through one texture alias is not redirected through another", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "videos/first.mp4", "first")
    T.write(dir .. "videos/second.mp4", "second")
    withEnv(env, function()
        media._reset()
        local original = "C:\\Game\\Content\\Movies\\SharedSource.mp4"
        local src = newSource(env, "SharedSource", original)
        local player = newPlayer(env, src)
        newTexture(env, "T_FAM_ALIAS_A", player)
        newTexture(env, "T_FAM_ALIAS_B", player)
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)

        eq(mod.media.replace("T_FAM_ALIAS_A", "videos/first.mp4"), true)
        eq(src.FilePath, dir .. "videos/first.mp4")

        local secondOk, secondErr = mod.media.replace("T_FAM_ALIAS_B", "videos/second.mp4")
        eq(secondOk, nil); T.contains(secondErr, "already claimed by replacement T_FAM_ALIAS_A")
        eq(src.FilePath, dir .. "videos/first.mp4", "the existing replacement keeps ownership")

        local secondRestored, secondRestoredErr = mod.media.restore("T_FAM_ALIAS_B")
        eq(secondRestored, false); T.contains(secondRestoredErr, "not replaced")
        eq(src.FilePath, dir .. "videos/first.mp4")

        local firstRestored, firstRestoredCount = mod.media.restore("T_FAM_ALIAS_A")
        eq(firstRestored, true); eq(firstRestoredCount, 1)
        eq(src.FilePath, original, "the owning alias restores the exact original path")
    end)
end)

test("media: replace keeps the original path in the same source", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "a.mp4", "a")
    T.write(dir .. "b.mp4", "b")
    withEnv(env, function()
        media._reset()
        local src = newSource(env, "T_FAM_X", "/Game/Movie/T_FAM_X.mp4")
        newPlayer(env, src)
        newTexture(env, "T_FAM_X", env.players[1])
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)
        eq(mod.media.replace("T_FAM_X", "a.mp4"), true)
        eq(mod.media.replace("T_FAM_X", "b.mp4"), true)
        eq(src.FilePath, dir .. "b.mp4")
        eq(mod.media.restore("T_FAM_X"), true)
        eq(src.FilePath, "/Game/Movie/T_FAM_X.mp4")
    end)
end)

test("media: replace rejects a missing file and other mods' names", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "v.mp4", "v")
    withEnv(env, function()
        media._reset()
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)
        local ok, err = mod.media.replace("T_X", "missing.mp4")
        eq(ok, nil); T.contains(err, "file not found")
        local ok2, err2 = mod.media.replace("", "v.mp4")
        eq(ok2, nil); T.contains(err2, "texture")
        eq(mod.media.replace("T_X", "v.mp4"), true)

        local other = media.forMod({ id = "OTHER", dir = dir }, { fs = fs }, nil)
        local ok3, err3 = other.media.replace("T_X", "v.mp4")
        eq(ok3, nil); T.contains(err3, "already replaced")
        local ok4, err4 = other.media.restore("T_X")
        eq(ok4, false); T.contains(err4, "M")
    end)
end)

test("media: replacement re-applies when a source is recreated", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "v.mp4", "v")
    withEnv(env, function()
        media._reset()
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)
        eq(mod.media.replace("T_X", "v.mp4"), true)
        T.truthy(env.notifiers["/Script/MediaAssets.FileMediaSource"], "FileMediaSource observer registered")

        local src = newSource(env, "T_X", "/Game/Movie/T_X.mp4")
        newPlayer(env, src)
        env.notifiers["/Script/MediaAssets.FileMediaSource"](src)
        pump(env); pump(env)
        eq(src.FilePath, dir .. "v.mp4")
    end)
end)

test("media: replacement applies before MediaPlayer:OpenSource", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "v.mp4", "v")
    withEnv(env, function()
        media._reset()
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)
        eq(mod.media.replace("T_X", "v.mp4"), true)
        local pre = env.hooks["/Script/MediaAssets.MediaPlayer:OpenSource"]
        T.truthy(pre, "OpenSource hook registered")
        local src = newSource(env, "T_X", "/Game/Movie/T_X.mp4")
        pre(nil, { get = function() return src end })
        eq(src.FilePath, dir .. "v.mp4")
    end)
end)

test("media: Windows replacement path uses backslashes", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "v.mp4", "v")
    withEnv(env, function()
        media._reset()
        local src = newSource(env, "T_X", "Z:\\Game\\Movie\\T_X.mp4")
        newPlayer(env, src)
        newTexture(env, "T_X", env.players[1])
        local mod = media.forMod({ id = "M", dir = dir }, { fs = fs }, nil)
        local savedNative = media.nativePath
        media.nativePath = function(p) return (p:gsub("/", "\\")) end
        local ok = mod.media.replace("T_X", "v.mp4")
        media.nativePath = savedNative
        eq(ok, true)
        local base = dir:gsub("/", "\\")
        eq(src.FilePath, base .. "v.mp4")
        T.truthy(src.FilePath:find("\\", 1, true))
    end)
end)

test("media: list includes sources without a texture", function()
    local env = makeEnv()
    withEnv(env, function()
        media._reset()
        newSource(env, "T_LOOSE", "/Game/Movie/T_LOOSE.mp4")
        local mod = media.forMod({ id = "M", dir = T.tmpdir() }, { fs = fs }, nil)
        local list = mod.media.list()
        eq(#list, 1)
        eq(list[1].name, "T_LOOSE")
        eq(list[1].file, "/Game/Movie/T_LOOSE.mp4")
        eq(list[1].replaced, false)
    end)
end)

-----------------------------------------------------------------------------------------------
-- boot / intro
-----------------------------------------------------------------------------------------------
test("media: skipIntro drives the boot widget", function()
    local env = makeEnv()
    withEnv(env, function()
        media._reset()
        local calls = {}
        local boot = env.makeObj("WB_Boot_C", "WB_Boot_C", "/Game/Bacchus/Art/UI/Boot/WB_Boot")
        boot.__classObj = env.makeObj("WB_Boot_C", "Class", "/Game/Bacchus/Art/UI/Boot/WB_Boot")
        boot.__classObj.__full = "Class /Game/Bacchus/Art/UI/Boot/WB_Boot.WB_Boot_C"
        function boot:OnLogoMovieFinished(skip) calls[#calls + 1] = skip end
        env.findFirst.WB_Boot_C = boot
        local mod = media.forMod({ id = "M", dir = T.tmpdir() }, { fs = fs }, nil)
        local ok, n = mod.media.skipIntro(true)
        eq(ok, true); eq(n, 1)
        eq(#calls, 1); eq(calls[1], true)
        local ok2, n2 = mod.media.skipIntro(true)
        eq(ok2, true); eq(n2, 0)
        eq(#calls, 1)
        eq(mod.media.skipIntro(false), true)
    end)
end)

test("media: skipIntro waits for a later boot widget", function()
    local env = makeEnv()
    withEnv(env, function()
        media._reset()
        local mod = media.forMod({ id = "M", dir = T.tmpdir() }, { fs = fs }, nil)
        local ok, n = mod.media.skipIntro()
        eq(ok, true); eq(n, 0)
        T.truthy(env.notifiers["/Game/Bacchus/Art/UI/Boot/WB_Boot.WB_Boot_C"], "boot class observer registered")

        local calls = {}
        local boot = env.makeObj("WB_Boot_C", "WB_Boot_C", "/Game/Bacchus/Art/UI/Boot/WB_Boot")
        function boot:OnLogoMovieFinished(skip) calls[#calls + 1] = skip end
        env.findFirst.WB_Boot_C = boot
        env.notifiers["/Game/Bacchus/Art/UI/Boot/WB_Boot.WB_Boot_C"](boot)
        pump(env)
        eq(#calls, 1); eq(calls[1], true)
    end)
end)

-----------------------------------------------------------------------------------------------
-- fail-soft
-----------------------------------------------------------------------------------------------
test("media: every feature fails soft without engine globals", function()
    local saved = {}
    for _, name in ipairs(GLOBALS) do saved[name] = rawget(_G, name); rawset(_G, name, nil) end
    media._reset()
    local ok, err = pcall(function()
        local mod = media.forMod({ id = "M", dir = "/cwd/Mods/M/" }, { fs = fs }, nil)
        local a, e = mod.audio.play("KEY"); eq(a, nil); T.contains(e, "asset")
        eq(mod.audio.list("x")[1], nil)
        eq(mod.audio.stopAll(), 0)
        local b, e2 = mod.media.replace("T_X", "missing.mp4"); eq(b, nil); T.contains(e2, "file")
        eq(#mod.media.list(), 0)
        eq(mod.media.replace and mod.media.restore("T_X"), false)
        local c = mod.media.skipIntro(true); eq(c, true)
    end)
    for _, name in ipairs(GLOBALS) do rawset(_G, name, saved[name]) end
    if not ok then error(err, 0) end
end)

test("media: repeated replace/restore cycles do not accumulate mod cleanups or re-open closed players", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "probe.mp4", "mp4")
    withEnv(env, function()
        media._reset()
        local origPath = "/Game/Bacchus/Movie/Fam/T_FAM_SOAK.mp4"
        local src = newSource(env, "T_FAM_SOAK", origPath)
        local player = newPlayer(env, src)
        player.closed = true
        player.closes = 0
        function player:IsClosed() return self.closed end
        function player:Close() self.closed = true; self.playing = false; self.closes = self.closes + 1 end
        local origOpen = player.OpenSource
        function player:OpenSource(s) self.closed = false; return origOpen(self, s) end
        newTexture(env, "T_FAM_SOAK", player)

        local m = { id = "SoakDriver", dir = dir, cleanups = {} }
        local mod = media.forMod(m, { fs = fs }, nil)

        for _ = 1, 40 do
            local ok, n = mod.media.replace("T_FAM_SOAK", "probe.mp4")
            eq(ok, true); eq(n, 1)
            eq(src.FilePath, dir .. "probe.mp4")
            -- Closed player must NOT be re-opened by media.replace
            eq(player.opened, 0)
            eq(#m.cleanups, 1)

            -- Simulate caller explicitly opening, playing, and closing the player
            player:OpenSource(src)
            player:Play()
            player:Close()

            local rok, rn = mod.media.restore("T_FAM_SOAK")
            eq(rok, true); eq(rn, 1)
            eq(src.FilePath, origPath)
            -- Closed player must NOT be re-opened by media.restore
            eq(player.closed, true)
            eq(#m.cleanups, 0)
            player.opened = 0
        end

        -- Active (non-closed) player IS closed before OpenSource on replace & restore
        player:OpenSource(src)
        player:Play()
        player.opened = 0
        player.closes = 0
        local ok = mod.media.replace("T_FAM_SOAK", "probe.mp4")
        eq(ok, true)
        eq(player.closes, 1)
        eq(player.opened, 1)
        eq(player.playing, true)

        -- Pre-hook on MediaPlayer:OpenSource updates FilePath without re-entrantly calling OpenSource
        local pre = env.hooks["/Script/MediaAssets.MediaPlayer:OpenSource"]
        src.FilePath = origPath
        pre(nil, { get = function() return src end })
        eq(src.FilePath, dir .. "probe.mp4")
        eq(player.opened, 1)

        local rok = mod.media.restore("T_FAM_SOAK")
        eq(rok, true)
        eq(player.closes, 2)
        eq(player.opened, 2)
        eq(#m.cleanups, 0)
    end)
end)

test("audio: repeated replace/restore cycles do not accumulate mod cleanups", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/key.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        mockMixer(env)
        local wave = env.makeObj("KEY", "SoundWave", "/Game/Bacchus/Audio/Voice/KEY")
        wave.__full = "SoundWave /Game/Bacchus/Audio/Voice/KEY.KEY"
        wave.Volume = 1
        env.sounds["/Game/Bacchus/Audio/Voice/KEY"] = wave
        local Mod = modWithText(env, { { key = "KEY", text = "Hello" } })
        local m = { id = "AudioSoak", dir = dir, cleanups = {} }
        local mod = media.forMod(m, { fs = fs }, Mod)
        for _ = 1, 20 do
            local h = mod.audio.replace("KEY", "voice/key.ogg")
            T.truthy(h)
            eq(#m.cleanups, 1)
            eq(h:restore(), true)
            eq(#m.cleanups, 0)
            eq(wave.Volume, 1)
        end
    end)
end)

test("audio: custom language voice replacement matches base source and custom text", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/key.ogg", "ogg")
    local oldText = package.loaded["api.text"]
    package.loaded["api.text"] = nil
    local textMod = require("api.text")
    local LANGS = textMod.LANGUAGES
    local function mkArray(values)
        local methods = {
            GetArrayNum = function(self) return #self.values end,
            ForEach = function(self, fn) for i, v in ipairs(self.values) do fn(i, v) end end,
        }
        return setmetatable({ values = values }, {
            __index = function(self, k)
                if type(k) == "number" then return self.values[k] end
                return methods[k]
            end,
            __tostring = function(self) return "TArray(" .. #self.values .. ")" end,
        })
    end
    local function mkStruct(fields)
        return setmetatable({ fields = fields }, {
            __index = function(self, k) return self.fields[k] end,
            __tostring = function() return "TStruct" end,
        })
    end
    local function mkRow(key, en, ja)
        local values = {}
        for i, code in ipairs(LANGS) do
            if code == "en" then values[i] = en
            elseif code == "ja" then values[i] = ja or en
            else values[i] = en end
        end
        return mkStruct({ Key = key, Texts = mkArray(values) })
    end
    local run = function()
        withEnv(env, function()
            media._reset()
            local mx = mockMixer(env)
            env.culture = "ja-JP"
            local lib = {
                IsValid = function() return true end,
                GetCurrentLanguage = function() return env.culture end,
                SetCurrentLanguage = function(_, code) env.culture = code; return true end,
            }
            env.sounds["/Script/Engine.Default__KismetInternationalizationLibrary"] = lib
            local asset = {
                Languages = mkArray(LANGS),
                LocalizeTexts = mkArray({ mkRow("KEY", "Base English line", "日本語のセリフ") }),
                IsValid = function() return true end,
                GetName = function() return "DA_LocalizeTextData_UI" end,
                GetFullName = function() return "/Game/Bacchus/Text/DA_LocalizeTextData_UI.DA_LocalizeTextData_UI" end,
            }
            env.sounds["/Game/Bacchus/Text/DA_LocalizeTextData_UI"] = asset

            local m = { id = "M", dir = dir, cleanups = {} }
            local Mod = { id = "M", log = { warn = function() end }, lang = { current = function() return env.culture end } }
            local textFacade = textMod.forMod(m, { fs = fs }, Mod)
            Mod.text = textFacade
            local bus = require("api.game_events").new()
            Mod.game = { bus = bus, on = function(name, fn) return bus.on(name, fn) end }
            local facade = media.forMod(m, { fs = fs, gameBus = bus }, Mod)
            local h = assert(facade.audio.replace("KEY", "voice/key.ogg"))

            local bundle = assert(textFacade.registerBundle({
                language = { code = "pirate", name = "Pirate", fallback = "en" },
                overrides = { KEY = { pirate = "Pirate line for KEY" } },
            }))
            T.truthy(bundle)
            T.truthy(textFacade.setLanguage("pirate"))
            eq(env.culture, "ja-JP", "custom language keeps the base game culture")
            eq(textFacade.get("KEY", "ja"), "日本語のセリフ", "custom override does not poison the base column")
            eq(textFacade.get("KEY", "pirate"), "Pirate line for KEY")

            local function emit(text)
                local before = #mx.plays
                bus.emit("dialogue", text, "Femme")
                return #mx.plays > before, #mx.plays > 0 and mx.plays[#mx.plays].id.path:match("([^/]+)$") or nil
            end

            local played, file = emit("日本語のセリフ")
            T.truthy(played, "original base-culture source text triggers the voice replacement")
            eq(file, "key.ogg")

            played, file = emit("Pirate line for KEY")
            T.truthy(played, "active custom-language display text also triggers")
            eq(file, "key.ogg")

            played, file = emit("KEY")
            T.truthy(played, "a bare key still triggers")
            eq(file, "key.ogg")

            local before = #mx.plays
            emit("Base English line")
            eq(#mx.plays, before, "a different language's line does not trigger")

            -- Built-in ja behaviour is retained: no ja override, the source ja line matches.
            T.truthy(textFacade.setLanguage("ja"))
            eq(env.culture, "ja")
            played, file = emit("日本語のセリフ")
            T.truthy(played, "built-in ja source text triggers the voice replacement")
            eq(file, "key.ogg")

            T.truthy(h:restore())
            T.truthy(bundle:restore())
        end)
    end
    local ok, err = xpcall(run, debug.traceback)
    package.loaded["api.text"] = oldText
    if not ok then error(err, 0) end
end)

test("audio: disabling the first voice mod keeps a later mod's dialogue handler", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/keyA.ogg", "ogg")
    T.write(dir .. "voice/keyB.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local mx = mockMixer(env)
        local mA = { id = "A", dir = dir, cleanups = {}, enabled = true }
        local mB = { id = "B", dir = dir, cleanups = {}, enabled = true }
        local ModA = modWithText(env, { { key = "KEY_A", text = "Line A" } }, "A", dir, "en", mA)
        local ModB = modWithText(env, { { key = "KEY_B", text = "Line B" } }, "B", dir, "en", mB)
        local modA = media.forMod(mA, { fs = fs }, ModA)
        local modB = media.forMod(mB, { fs = fs }, ModB)
        local hA = assert(modA.audio.replace("KEY_A", "voice/keyA.ogg"))
        local hB = assert(modB.audio.replace("KEY_B", "voice/keyB.ogg"))
        emitDialogue(env, "Line B")
        eq(#mx.plays, 1)
        eq(mx.plays[1].id.path, dir .. "voice/keyB.ogg")

        -- Disable A: its game.on subscription is unsubscribed, while B's replacement remains.
        mA.enabled = false
        local ok, err = require("core.ownership").drain(mA.cleanups)
        T.truthy(ok, tostring(err))

        emitDialogue(env, "Line B")
        eq(#mx.plays, 2, "B's voice replacement still has a dialogue handler")
        eq(mx.plays[2].id.path, dir .. "voice/keyB.ogg")

        -- Disabling A must not leave a handler for A's removed replacement.
        local before = #mx.plays
        emitDialogue(env, "Line A")
        eq(#mx.plays, before)

        -- Restoring the last replacement removes the handler cleanly and leaves no cleanup.
        T.truthy(hB:restore())
        eq(#mB.cleanups, 0)
        before = #mx.plays
        emitDialogue(env, "Line B")
        eq(#mx.plays, before)

        -- Replacing again after teardown installs a fresh working handler.
        local hB2 = assert(modB.audio.replace("KEY_B", "voice/keyB.ogg"))
        emitDialogue(env, "Line B")
        eq(#mx.plays, before + 1)
        T.truthy(hB2:restore())
        eq(#mB.cleanups, 0)
        local _ = hA
    end)
end)

test("audio: shared dialogue bus keeps the handler when the first mod disables", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/keyA.ogg", "ogg")
    T.write(dir .. "voice/keyB.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local mx = mockMixer(env)
        local bus = require("api.game_events").new()
        local mA = { id = "A", dir = dir, cleanups = {}, enabled = true }
        local mB = { id = "B", dir = dir, cleanups = {}, enabled = true }
        local ModA = modWithText(env, { { key = "KEY_A", text = "Line A" } }, "A", dir, "en", mA)
        local ModB = modWithText(env, { { key = "KEY_B", text = "Line B" } }, "B", dir, "en", mB)
        local modA = media.forMod(mA, { fs = fs, gameBus = bus }, ModA)
        local modB = media.forMod(mB, { fs = fs, gameBus = bus }, ModB)
        local hA = assert(modA.audio.replace("KEY_A", "voice/keyA.ogg"))
        local hB = assert(modB.audio.replace("KEY_B", "voice/keyB.ogg"))
        bus.emit("dialogue", "Line B", "Femme")
        eq(#mx.plays, 1)

        mA.enabled = false
        local ok, err = require("core.ownership").drain(mA.cleanups)
        T.truthy(ok, tostring(err))
        bus.emit("dialogue", "Line B", "Femme")
        eq(#mx.plays, 2)
        T.truthy(hB:restore())
        local before = #mx.plays
        bus.emit("dialogue", "Line B", "Femme")
        eq(#mx.plays, before)
        local _ = hA
    end)
end)

test("audio: duplicate voice lines choose deterministically and base lines distinguish keys", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/key_a.ogg", "ogg")
    T.write(dir .. "voice/key_b.ogg", "ogg")
    local activeEntries = {
        { key = "KEY_B", text = "Same Pirate line" },
        { key = "KEY_A", text = "Same Pirate line" },
    }
    local baseEntries = {
        { key = "KEY_A", text = "Base A line" },
        { key = "KEY_B", text = "Base B line" },
    }
    local function run(order)
        local winner, baseWinner
        withEnv(env, function()
            media._reset()
            local mx = mockMixer(env)
            local Mod = modWithText(env, activeEntries, "M", dir, "en")
            Mod.text.currentLanguage = function() return "pirate" end
            Mod.text.entries = function(lang)
                if lang == "pirate" then return activeEntries end
                return baseEntries
            end
            local m = { id = "M", dir = dir, cleanups = {} }
            local facade = media.forMod(m, { fs = fs }, Mod)
            for _, key in ipairs(order) do
                assert(facade.audio.replace(key, "voice/" .. key:lower() .. ".ogg"))
            end
            emitDialogue(env, "Same Pirate line")
            winner = mx.plays[1] and mx.plays[1].id.path:match("([^/]+)$") or nil
            mx.plays = {}
            emitDialogue(env, "Base B line")
            baseWinner = mx.plays[1] and mx.plays[1].id.path:match("([^/]+)$") or nil
        end)
        return winner, baseWinner
    end
    local w1, b1 = run({ "KEY_B", "KEY_A" })
    local w2, b2 = run({ "KEY_A", "KEY_B" })
    eq(w1, "key_a.ogg")
    eq(w2, "key_a.ogg")
    eq(b1, "key_b.ogg")
    eq(b2, "key_b.ogg")
end)

test("audio: a failed duplicate voice file falls through to the next matching key", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/key_a.ogg", "bad")
    T.write(dir .. "voice/key_b.ogg", "good")
    withEnv(env, function()
        media._reset()
        local mx = mockMixer(env)
        local originalPlay = mx.play
        mx.play = function(id, opts)
            if tostring(id.path):find("key_a.ogg", 1, true) then
                return nil, "cannot decode file"
            end
            return originalPlay(id, opts)
        end
        local entries = {
            { key = "KEY_A", text = "Shared voice line" },
            { key = "KEY_B", text = "Shared voice line" },
        }
        local Mod = modWithText(env, entries, "M", dir, "en")
        local m = { id = "M", dir = dir, cleanups = {} }
        local facade = media.forMod(m, { fs = fs }, Mod)
        assert(facade.audio.replace("KEY_B", "voice/key_b.ogg"))
        assert(facade.audio.replace("KEY_A", "voice/key_a.ogg"))
        emitDialogue(env, "Shared voice line")
        eq(#mx.plays, 1)
        eq(mx.plays[1].id.path, dir .. "voice/key_b.ogg")
    end)
end)

test("audio: RegisterVoice, SpawnSound2D, PlaySound2D trigger replacements and dedup with dialogue", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/SYS_SETTINGS_030.ogg", "ogg")
    local unregCalls = {}
    withEnv(env, function()
        media._reset()
        local hooks = {}
        local origReg = _G.RegisterHook
        _G.RegisterHook = function(path, pre, post)
            hooks[path] = { pre = pre, post = post }
            if origReg then pcall(origReg, path, pre, post) end
            return 10, 20
        end
        _G.UnregisterHook = function(path, preId, postId)
            unregCalls[#unregCalls + 1] = path
            return true
        end
        local mx = mockMixer(env)
        local entries = { { key = "SYS_SETTINGS_030", text = "Welcome to settings!" } }
        local Mod = modWithText(env, entries, "M", dir, "en")
        local m = { id = "M", dir = dir, cleanups = {}, enabled = true }
        local facade = media.forMod(m, { fs = fs }, Mod)
        local h = assert(facade.audio.replace("SYS_SETTINGS_030", "voice/SYS_SETTINGS_030.ogg"))

        T.truthy(hooks["/Script/Bacchus.BCS_VoiceEffectSubsystem:RegisterVoice"], "RegisterVoice hook installed")
        T.truthy(hooks["/Script/Engine.GameplayStatics:SpawnSound2D"], "SpawnSound2D hook installed")
        T.truthy(hooks["/Script/Engine.GameplayStatics:PlaySound2D"], "PlaySound2D hook installed")
        T.truthy(hooks["/Script/Engine.GameplayStatics:CreateSound2D"], "CreateSound2D hook installed")
        T.truthy(hooks["/Script/Engine.AudioComponent:Play"], "AudioComponent:Play hook installed")
        T.truthy(hooks["/Script/Engine.AudioComponent:SetSound"], "AudioComponent:SetSound hook installed")
        T.truthy(hooks["/Script/Bacchus.BCS_AudioLibrary:PlaySE"], "BCS_AudioLibrary:PlaySE hook installed")
        T.truthy(hooks["/Script/Bacchus.BCS_AudioSubsystem:PlayManagedSE"], "BCS_AudioSubsystem:PlayManagedSE hook installed")
        T.truthy(hooks["/Script/UMG.UserWidget:PlaySound"], "UserWidget:PlaySound hook installed")

        local sound = {
            IsValid = function() return true end,
            GetFullName = function() return "SoundWave /Game/Bacchus/Audio/Voice/SYS_SETTINGS_030.SYS_SETTINGS_030" end,
            GetName = function() return "SYS_SETTINGS_030" end,
        }
        local comp = {
            IsValid = function() return true end,
            Sound = sound,
        }

        local function param(v) return { get = function() return v end } end
        -- RegisterVoice triggers replacement even without MainGame dialogue event.
        hooks["/Script/Bacchus.BCS_VoiceEffectSubsystem:RegisterVoice"].pre(nil, param(comp))
        eq(#mx.plays, 1)

        -- Immediate dialogue event for the same line deduplicates instead of restarting.
        media.onDialogueText("Welcome to settings!")
        eq(#mx.plays, 1)

        -- SpawnSound2D triggers replacement directly by SoundWave.
        media.stopVoice()
        hooks["/Script/Engine.GameplayStatics:SpawnSound2D"].pre(nil, nil, param(sound))
        eq(#mx.plays, 2)

        -- PlaySound2D triggers replacement directly by SoundWave.
        media.stopVoice()
        hooks["/Script/Engine.GameplayStatics:PlaySound2D"].pre(nil, nil, param(sound))
        eq(#mx.plays, 3)

        -- CreateSound2D triggers replacement and deduplicates with AudioComponent:Play + dialogue.
        media.stopVoice()
        hooks["/Script/Engine.GameplayStatics:CreateSound2D"].pre(nil, nil, param(sound))
        eq(#mx.plays, 4)
        hooks["/Script/Engine.AudioComponent:Play"].pre(comp)
        eq(#mx.plays, 4)
        media.onDialogueText("Welcome to settings!")
        eq(#mx.plays, 4)

        -- AudioComponent:Play also triggers directly when it fires first.
        media.stopVoice()
        hooks["/Script/Engine.AudioComponent:Play"].pre(comp)
        eq(#mx.plays, 5)

        -- SetSound / PlaySE / PlayManagedSE / UserWidget:PlaySound trigger directly.
        media.stopVoice()
        hooks["/Script/Engine.AudioComponent:SetSound"].pre(comp, param(sound))
        eq(#mx.plays, 6)
        media.stopVoice()
        hooks["/Script/Bacchus.BCS_AudioLibrary:PlaySE"].pre(nil, nil, param(sound))
        eq(#mx.plays, 7)
        media.stopVoice()
        hooks["/Script/Bacchus.BCS_AudioSubsystem:PlayManagedSE"].pre(nil, param(sound))
        eq(#mx.plays, 8)
        media.stopVoice()
        hooks["/Script/UMG.UserWidget:PlaySound"].pre(nil, param(sound))
        eq(#mx.plays, 9)

        -- Restoring the last replacement unregisters all 9 direct voice hooks.
        T.truthy(h:restore())
        eq(#unregCalls, 9)
    end)
end)

test("media: NotifyOnNewObject AudioComponent catches C++ voice playback with 30ms retry and dedup", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/SYS_SETTINGS_030.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local notified = {}
        local pendingDelays = {}
        _G.NotifyOnNewObject = function(cls, cb)
            notified[cls] = cb
            return true
        end
        _G.ExecuteWithDelay = function(ms, fn)
            pendingDelays[#pendingDelays + 1] = { ms = ms, fn = fn }
            return true
        end
        local mx = mockMixer(env)
        local entries = { { key = "SYS_SETTINGS_030", text = "Welcome to settings!" } }
        local Mod = modWithText(env, entries, "M", dir, "en")
        local m = { id = "M", dir = dir, cleanups = {}, enabled = true }
        local facade = media.forMod(m, { fs = require("core.fs") }, Mod)
        assert(facade.audio.replace("SYS_SETTINGS_030", "voice/SYS_SETTINGS_030.ogg"))

        T.truthy(type(notified["/Script/Engine.AudioComponent"]) == "function", "AudioComponent observer installed")
        local sound = {
            IsValid = function() return true end,
            GetFullName = function() return "SoundWave /Game/Bacchus/Audio/Voice/SYS_SETTINGS_030.SYS_SETTINGS_030" end,
            GetName = function() return "SYS_SETTINGS_030" end,
        }
        -- Immediate Sound present on newly constructed AudioComponent.
        notified["/Script/Engine.AudioComponent"]({ IsValid = function() return true end, Sound = sound })
        eq(#mx.plays, 1)
        -- Immediate dialogue event deduplicates cleanly.
        media.onDialogueText("Welcome to settings!")
        eq(#mx.plays, 1)

        -- Sound assigned shortly after allocation: caught by the 30ms retry.
        media.stopVoice()
        local delayedComp = { IsValid = function() return true end, Sound = nil }
        notified["/Script/Engine.AudioComponent"](delayedComp)
        eq(#mx.plays, 1)
        eq(#pendingDelays, 1)
        eq(pendingDelays[1].ms, 30)
        delayedComp.Sound = sound
        pendingDelays[1].fn()
        eq(#mx.plays, 2)
    end)
end)

test("media: AudioComponent observer coalesces stale retries, ignores SFX, and unregisters with last voice", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/SYS_SETTINGS_030.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local notified = {}
        local pending = {}
        local unregistered = {}
        local observerIds = {}
        local nextId = 200
        _G.NotifyOnNewObject = function(cls, cb)
            notified[cls] = cb
            nextId = nextId + 1
            if cls == "/Script/Engine.AudioComponent" then
                observerIds[#observerIds + 1] = nextId
            end
            return nextId
        end
        _G.UnregisterNotify = function(id)
            unregistered[#unregistered + 1] = id
            return true
        end
        _G.ExecuteWithDelay = function(ms, fn)
            pending[#pending + 1] = { ms = ms, fn = fn }
            return true
        end
        local mx = mockMixer(env)
        local Mod = modWithText(env, { { key = "SYS_SETTINGS_030", text = "Welcome to settings!" } }, "M", dir, "en")
        local m = { id = "M", dir = dir, cleanups = {}, enabled = true }
        local facade = media.forMod(m, { fs = require("core.fs") }, Mod)
        local h = assert(facade.audio.replace("SYS_SETTINGS_030", "voice/SYS_SETTINGS_030.ogg"))
        local observer = notified["/Script/Engine.AudioComponent"]
        eq(type(observer), "function", "dialogue-backed voice replacement installs the observer")
        eq(#observerIds, 1)

        -- Non-voice SFX component is rejected without scheduling a delayed retry.
        local sfxSound = {
            IsValid = function() return true end,
            GetFullName = function() return "SoundWave /Game/Bacchus/Audio/SE/CLICK.CLICK" end,
            GetName = function() return "CLICK" end,
        }
        observer({ IsValid = function() return true end, Sound = sfxSound })
        eq(#pending, 0, "non-voice SFX must not arm a retry timer")

        -- Two transient nil-Sound components share one 30 ms retry timer.
        local staleComp = { IsValid = function() return false end, Sound = nil }
        local delayedComp = { IsValid = function() return true end, Sound = nil }
        observer(staleComp)
        observer(delayedComp)
        eq(#pending, 1, "transient components coalesce into one retry timer")
        eq(pending[1].ms, 30)
        local sound = {
            IsValid = function() return true end,
            GetFullName = function() return "SoundWave /Game/Bacchus/Audio/Voice/SYS_SETTINGS_030.SYS_SETTINGS_030" end,
            GetName = function() return "SYS_SETTINGS_030" end,
        }
        delayedComp.Sound = sound
        local beforePlays = #mx.plays
        local beforePending = #pending
        pending[1].fn()
        eq(#mx.plays, beforePlays + 1, "surviving component plays the voice replacement")
        eq(#pending, beforePending, "stale/destroyed component is skipped without another retry")

        -- Restoring the last voice unregisters the class-wide observer.
        local savedNotify = _G.NotifyOnNewObject
        _G.NotifyOnNewObject = function() return true end
        T.truthy(h:restore())
        _G.NotifyOnNewObject = savedNotify
        eq(#unregistered, 1, "last voice restore unregisters AudioComponent observer")
        eq(unregistered[1], observerIds[1])

        -- Restoring and re-registering installs a fresh observer id.
        local h2 = assert(facade.audio.replace("SYS_SETTINGS_030", "voice/SYS_SETTINGS_030.ogg"))
        eq(#observerIds, 2, "re-registered voice gets a fresh observer id")
        T.truthy(h2:restore())
        eq(#unregistered, 2)
        eq(unregistered[2], observerIds[2])

        -- Poll fallback (no text/dialogue handler) must not register the class-wide observer.
        notified["/Script/Engine.AudioComponent"] = nil
        local pollMod = modWithText(env, nil, "P", dir, "en")
        pollMod.text = nil
        local m2 = { id = "P", dir = dir, cleanups = {}, enabled = true }
        local pollFacade = media.forMod(m2, { fs = require("core.fs") }, pollMod)
        local h3 = assert(pollFacade.audio.replace("SYS_SETTINGS_030", "voice/SYS_SETTINGS_030.ogg"))
        eq(notified["/Script/Engine.AudioComponent"], nil, "poll fallback does not install AudioComponent observer")
        T.truthy(h3:restore())
    end)
end)

test("media: AudioComponent observer unregisters with last voice even while SFX replacement remains", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/SYS_SETTINGS_030.ogg", "ogg")
    T.write(dir .. "voice/sfx.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local notified = {}
        local pending = {}
        local unregistered = {}
        local observerIds = {}
        local nextId = 300
        local savedNotify
        _G.NotifyOnNewObject = function(cls, cb)
            notified[cls] = cb
            nextId = nextId + 1
            if cls == "/Script/Engine.AudioComponent" then
                observerIds[#observerIds + 1] = nextId
            end
            return nextId
        end
        _G.UnregisterNotify = function(id)
            unregistered[#unregistered + 1] = id
            return true
        end
        _G.ExecuteWithDelay = function(ms, fn)
            pending[#pending + 1] = { ms = ms, fn = fn }
            return true
        end
        mockMixer(env)
        local Mod = modWithText(env, { { key = "SYS_SETTINGS_030", text = "Welcome to settings!" } }, "M", dir, "en")
        local m = { id = "M", dir = dir, cleanups = {}, enabled = true }
        local facade = media.forMod(m, { fs = require("core.fs") }, Mod)
        local hv = assert(facade.audio.replace("SYS_SETTINGS_030", "voice/SYS_SETTINGS_030.ogg"))
        local hs = assert(facade.audio.replace("/Game/Custom/SFX", "voice/sfx.ogg"))
        eq(#observerIds, 1, "dialogue-backed voice installs one class-wide observer")
        local observer = notified["/Script/Engine.AudioComponent"]
        T.truthy(type(observer) == "function")
        savedNotify = _G.NotifyOnNewObject
        _G.NotifyOnNewObject = function() return true end
        T.truthy(hv:restore())
        _G.NotifyOnNewObject = savedNotify
        eq(#unregistered, 1, "observer unregisters when last voice is restored while SFX remains")
        eq(unregistered[1], observerIds[1])
        T.truthy(hs:isActive(), "non-voice SFX replacement remains active")
        -- Generation guard: an old observer callback cannot queue retries against the SFX. Before
        -- the fix next(S.audio) is still non-nil, so this would arm a 30 ms retry timer.
        local timersBefore = #pending
        observer({ IsValid = function() return true end, Sound = nil })
        eq(#pending, timersBefore, "stale observer callback must not arm a retry while only SFX remains")
        T.truthy(hs:restore())
        eq(#unregistered, 1, "restoring the remaining SFX does not double-unregister")
    end)
end)

test("media: AudioComponent observer stays for active voice, then unregisters with poll fallback remaining", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/SYS_SETTINGS_030.ogg", "ogg")
    T.write(dir .. "voice/KEY.ogg", "ogg")
    T.write(dir .. "voice/POLL.ogg", "ogg")
    withEnv(env, function()
        media._reset()
        local notified = {}
        local unregistered = {}
        local observerIds = {}
        local nextId = 350
        _G.NotifyOnNewObject = function(cls, cb)
            notified[cls] = cb
            nextId = nextId + 1
            if cls == "/Script/Engine.AudioComponent" then
                observerIds[#observerIds + 1] = nextId
            end
            return nextId
        end
        _G.UnregisterNotify = function(id)
            unregistered[#unregistered + 1] = id
            return true
        end
        _G.ExecuteWithDelay = function(ms, fn) return true end
        mockMixer(env)
        local entries = {
            { key = "SYS_SETTINGS_030", text = "Welcome to settings!" },
            { key = "KEY", text = "Hello" },
        }
        local Mod = modWithText(env, entries, "M", dir, "en")
        local m = { id = "M", dir = dir, cleanups = {}, enabled = true }
        local facade = media.forMod(m, { fs = require("core.fs") }, Mod)
        local h1 = assert(facade.audio.replace("SYS_SETTINGS_030", "voice/SYS_SETTINGS_030.ogg"))
        local h2 = assert(facade.audio.replace("KEY", "voice/KEY.ogg"))
        eq(#observerIds, 1, "shared observer for two dialogue-backed voices")
        T.truthy(h1:restore())
        eq(#unregistered, 0, "observer stays while another dialogue-backed voice remains active")
        notified["/Script/Engine.AudioComponent"] = nil
        local pollMod = modWithText(env, { { key = "POLL", text = "Polled" } }, "P", dir, "en")
        pollMod.text = nil
        local m2 = { id = "P", dir = dir, cleanups = {}, enabled = true }
        local pollFacade = media.forMod(m2, { fs = require("core.fs") }, pollMod)
        local hPoll = assert(pollFacade.audio.replace("POLL", "voice/POLL.ogg"))
        eq(notified["/Script/Engine.AudioComponent"], nil, "poll fallback never installs the observer")
        eq(#observerIds, 1, "poll fallback does not allocate an observer id")
        T.truthy(h2:restore())
        eq(#unregistered, 1, "observer unregisters when last dialogue voice restored while poll voice remains")
        eq(unregistered[1], observerIds[1])
        T.truthy(hPoll:isActive(), "poll-fallback voice remains active")
        T.truthy(hPoll:restore())
        eq(#unregistered, 1, "poll fallback restore does not call UnregisterNotify when no observer is registered")
        -- Poll-only replacements still skip the observer after the earlier unregistration.
        local hPoll2 = assert(pollFacade.audio.replace("POLL", "voice/POLL.ogg"))
        eq(notified["/Script/Engine.AudioComponent"], nil)
        eq(#observerIds, 1)
        T.truthy(hPoll2:restore())
        eq(#unregistered, 1)
    end)
end)

test("media: onDialogueText builds one shared reverse index across 60 voice replacements", function()
    media._reset()
    local env = makeEnv()
    local dir = T.tmpdir()
    local entries = {}
    for i = 1, 60 do
        local key = string.format("SYS_LINE_%03d", i)
        entries[i] = { key = key, text = "Line number " .. i }
        T.write(dir .. "voice/" .. key .. ".ogg", "ogg")
    end
    local fs = require("core.fs")
    withEnv(env, function()
        mockMixer(env)
        local Mod = modWithText(env, entries, "M", dir, "en")
        local entriesCalls = 0
        local origEntries = Mod.text.entries
        Mod.text.entries = function(lang)
            entriesCalls = entriesCalls + 1
            return origEntries(lang)
        end
        local textModule = require("api.text")
        local detectCalls = 0
        local origDetect = textModule.detectGameLanguage
        textModule.detectGameLanguage = function(...)
            detectCalls = detectCalls + 1
            return origDetect(...)
        end
        local ok, err = pcall(function()
            local m = { id = "M", dir = dir, cleanups = {}, enabled = true }
            local facade = media.forMod(m, { fs = fs }, Mod)
            for i = 1, 60 do
                local key = string.format("SYS_LINE_%03d", i)
                assert(facade.audio.replace(key, "voice/" .. key .. ".ogg"))
            end
            eq(media.onDialogueText("Line number 42"), "sys_line_042")
            eq(entriesCalls, 1)
            eq(detectCalls, 1)
            -- Subsequent dialogue lookup reuses the shared index without rebuilding
            -- (detectGameLanguage is checked once per dialogue line against text.lua's cache,
            -- not once per registered voice replacement).
            eq(media.onDialogueText("Line number 17"), "sys_line_017")
            eq(entriesCalls, 1)
            eq(detectCalls, 2)
        end)
        textModule.detectGameLanguage = origDetect
        if not ok then error(err, 0) end
    end)
end)

test("media: voiceVolume caches SC_Voice SoundClass across repeated calls", function()
    media._reset()
    local env = makeEnv()
    local sc = env.makeObj("SC_Voice", "SoundClass", "/Game/Bacchus/Audio/SC_Voice")
    sc.Properties = { Volume = 0.75 }
    local scans = 0
    withEnv(env, function()
        local origFindAll = _G.FindAllOf
        _G.FindAllOf = function(cls)
            if cls == "SoundClass" then
                scans = scans + 1
                return { sc }
            end
            return origFindAll(cls)
        end
        eq(media.voiceVolume(), 0.75)
        eq(media.voiceVolume(), 0.75)
        sc.Properties.Volume = 0.5
        eq(media.voiceVolume(), 0.5)
        eq(scans, 1)
    end)
    media._reset()
end)

test("media: audio.replace uses StaticFindObject only (never LoadAsset)", function()
    media._reset()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/KEY_FAST.ogg", "ogg")
    local loadCalls = 0
    withEnv(env, function()
        mockMixer(env)
        _G.LoadAsset = function(path)
            loadCalls = loadCalls + 1
            return env.sounds[path]
        end
        local m = { id = "FastVoice", dir = dir, cleanups = {}, enabled = true }
        local facade = media.forMod(m, { fs = fs }, { log = { warn = function() end, info = function() end } })
        assert(facade.audio.replace("KEY_FAST", "voice/KEY_FAST.ogg"))
        eq(loadCalls, 0, "audio.replace must not call LoadAsset synchronously")
    end)
    media._reset()
end)

test("media: replaceCachedOverlay coalesces applyAll into one deferred pass", function()
    media._reset()
    local env = makeEnv()
    local applyCalls = 0
    local origApplyAll = media.applyAll
    media.applyAll = function()
        applyCalls = applyCalls + 1
        return origApplyAll()
    end
    local ok, err = pcall(function()
        withEnv(env, function()
            local m = { id = "CacheMod", dir = "", cleanups = {}, enabled = true }
            assert(media.replaceCachedOverlay(m, "T_FAM_ONE", "/cache/one.mp4"))
            assert(media.replaceCachedOverlay(m, "T_FAM_TWO", "/cache/two.mp4"))
            assert(media.replaceCachedOverlay(m, "T_FAM_THREE", "/cache/three.mp4"))
            eq(applyCalls, 0, "expected applyAll to be deferred")
            pump(env)
            eq(applyCalls, 1, "expected 3 replaceCachedOverlay calls to coalesce into 1 applyAll")
        end)
    end)
    media.applyAll = origApplyAll
    media._reset()
    if not ok then error(err, 0) end
end)

test("media: findReplacementForSource invalidates stale savedOwner on address reuse", function()
    media._reset()
    local env = makeEnv()
    local srcA = env.makeObj("T_FAM_A", "FileMediaSource", "/Game/Bacchus/Movie/Fam/T_FAM_A")
    srcA.FilePath = "Content/Bacchus/Movie/Fam/T_FAM_A.mp4"
    srcA.__addr = 0xABCD
    local srcB = env.makeObj("T_FAM_B", "FileMediaSource", "/Game/Bacchus/Movie/Fam/T_FAM_B")
    srcB.FilePath = "Content/Bacchus/Movie/Fam/T_FAM_B.mp4"
    srcB.__addr = 0xABCD
    env.sources[1] = srcA
    withEnv(env, function()
        local m = { id = "OwnerMod", dir = "", cleanups = {}, enabled = true }
        assert(media.replaceCachedOverlay(m, "T_FAM_A", "/cache/T_FAM_A.mp4"))
        pump(env)
        local repA = media.findReplacementForSource(srcA)
        T.truthy(repA and repA.name == "T_FAM_A")
        -- Simulate GC freeing srcA and allocating unrelated srcB at the same address.
        eq(media.findReplacementForSource(srcB), nil, "stale savedOwner must not match unrelated source reusing address")
    end)
    media._reset()
end)

test("media: loadSound prefers StaticFindObject before falling back to LoadAsset", function()
    media._reset()
    local env = makeEnv()
    local loadedObj = env.makeObj("Soul_Gain", "SoundWave", "/Game/Bacchus/Audio/SE/Soul_Gain.Soul_Gain")
    local loadCalls = 0
    local findCalls = 0
    local prevFind = _G.StaticFindObject
    local prevLoad = _G.LoadAsset
    _G.StaticFindObject = function(path)
        findCalls = findCalls + 1
        if path == "/Game/Bacchus/Audio/SE/Soul_Gain.Soul_Gain" then return loadedObj end
        return nil
    end
    _G.LoadAsset = function(path)
        loadCalls = loadCalls + 1
        if path == "/Game/Bacchus/Audio/SE/Uncached" then return loadedObj end
        return nil
    end
    local ok, err = pcall(function()
        eq(media.loadSound("/Game/Bacchus/Audio/SE/Soul_Gain"), loadedObj)
        eq(loadCalls, 0, "must not call LoadAsset when already found via StaticFindObject")
        T.truthy(findCalls >= 1)
        eq(media.loadSound("/Game/Bacchus/Audio/SE/Uncached"), loadedObj)
        eq(loadCalls, 1, "must fall back to LoadAsset when not loaded")
    end)
    _G.StaticFindObject = prevFind
    _G.LoadAsset = prevLoad
    media._reset()
    if not ok then error(err, 0) end
end)
