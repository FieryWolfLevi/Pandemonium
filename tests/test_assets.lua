local assets = require("api.assets")
local fs = require("core.fs")
local test, eq = T.test, T.eq

local GLOBALS = {
    "ImportTexture", "ReplaceReferences", "RestoreReferences", "LoadAsset", "StaticFindObject",
    "FindAllOf", "FindFirstOf", "NotifyOnNewObject", "ExecuteWithDelay", "ExecuteInGameThread",
    "PndmAudio",
}

local function makeEnv()
    local env = {
        delayed = {}, notifiers = {}, imported = {}, replaceCalls = {}, restoreCalls = {},
        claims = {}, assets = {}, findAll = {},
    }
    local nextAddress = 0
    local function makeObj(name, cls, path)
        nextAddress = nextAddress + 1
        local o = { __name = name, __cls = cls or "Object", __path = path, __addr = nextAddress }
        function o:IsValid() return self.__valid ~= false end
        function o:GetFName() return { ToString = function() return self.__name end } end
        function o:GetFullName()
            return (self.__cls or "Object") .. " " .. (self.__path or ("/Game/Test/" .. self.__name)) .. "." .. self.__name
        end
        function o:GetAddress() return self.__addr end
        return o
    end
    env.makeObj = makeObj
    env.world = makeObj("World", "World", "/Game/Maps/World")
    env.oldTex = makeObj("T_Drink", "Texture2D", "/Game/Bacchus/Art/UI/T_Drink")
    env.newTex = makeObj("T_ModDrink", "Texture2D", "/Game/Mod/T_ModDrink")
    env.importTex = env.newTex
    env.assets["/Game/Bacchus/Art/UI/T_Drink"] = env.oldTex
    env.assets["/Game/Bacchus/Art/UI/T_Drink.T_Drink"] = env.oldTex
    env.findAll.Texture2D = { env.oldTex }
    env.replaceCount = 1
    env.changes = { { object = env.makeObj("DA_Drink", "BCS_DrinkDataAsset"), property = "Icon", old = env.oldTex } }
    return env
end

local function install(env)
    env.saved = {}
    for _, name in ipairs(GLOBALS) do env.saved[name] = rawget(_G, name) end

    _G.ImportTexture = function(path)
        env.imported[#env.imported + 1] = path
        if env.importError then return nil, env.importError end
        return env.importTex
    end
    _G.ReplaceReferences = function(old, new, opts)
        env.replaceCalls[#env.replaceCalls + 1] = { old = old, new = new, opts = opts }
        if env.replaceError then return nil, env.replaceError end
        return env.replaceCount, { changes = env.changes }
    end
    _G.RestoreReferences = function(changes)
        env.restoreCalls[#env.restoreCalls + 1] = changes
        return #changes
    end
    _G.LoadAsset = function(path) return env.assets[path] end
    _G.StaticFindObject = function(path)
        if path == "/Game/Bacchus/Art/UI/T_Drink" or path == "/Game/Bacchus/Art/UI/T_Drink.T_Drink" then
            return env.oldTex
        end
        return env.assets[path]
    end
    _G.FindAllOf = function(cls) return env.findAll[cls] or {} end
    _G.FindFirstOf = function(cls)
        if cls == "World" or cls == "PlayerController" or cls == "GameInstance" then return env.world end
        return nil
    end
    _G.NotifyOnNewObject = function(class, fn) env.notifiers[class] = fn; return true end
    _G.ExecuteWithDelay = function(ms, fn) env.delayed[#env.delayed + 1] = { ms = ms, fn = fn } end
    _G.ExecuteInGameThread = function(fn) fn() end
end

local function restore(env)
    for _, name in ipairs(GLOBALS) do rawset(_G, name, env.saved[name]) end
end

local function withEnv(env, fn)
    assets._reset()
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

local function newConflicts()
    local C = { claims = {} }
    function C.claim(kind, id, modId)
        local key = tostring(kind) .. "/" .. tostring(id)
        local owner = C.claims[key]
        if owner then
            if owner == modId then return true end
            return false, string.format("%s '%s' is already used by %s", kind, tostring(id), owner)
        end
        C.claims[key] = modId
        return true
    end
    function C.release(kind, id, modId)
        local key = tostring(kind) .. "/" .. tostring(id)
        if C.claims[key] == modId then C.claims[key] = nil; return true end
        return false
    end
    return C
end

local function audioHandle(env)
    local h = { restored = 0 }
    function h:restore() self.restored = self.restored + 1; return true end
    return h
end

local function newMedia(env)
    return {
        replace = function(name, file)
            env.mediaReplace = env.mediaReplace or {}
            env.mediaReplace[#env.mediaReplace + 1] = { name = name, file = file }
            return true, 2
        end,
        restore = function(name)
            env.mediaRestore = env.mediaRestore or {}
            env.mediaRestore[#env.mediaRestore + 1] = name
            return true, 1
        end,
    }
end

local function newText(env)
    env.textAdds = env.textAdds or {}
    return {
        get = function(key)
            env.textGets = env.textGets or {}
            env.textGets[#env.textGets + 1] = key
            return env.textOriginals and env.textOriginals[key] or nil
        end,
        add = function(group, key, langs)
            env.textAdds = env.textAdds or {}
            env.textAdds[#env.textAdds + 1] = { group = group, key = key, langs = langs }
            return true
        end,
        remove = env.textRemove and function(group, key)
            env.textRemoves = env.textRemoves or {}
            env.textRemoves[#env.textRemoves + 1] = { group = group, key = key }
            return true
        end or nil,
    }
end

local function newMod(env, id, dir, conflicts, opts)
    opts = opts or {}
    local Mod = {
        audio = opts.audio,
        media = opts.media or newMedia(env),
        text = opts.text or newText(env),
        dialogue = opts.dialogue,
    }
    local m = { id = id or "M", dir = dir, cleanups = {} }
    local api = { fs = opts.fs or fs, shared = { conflicts = conflicts } }
    return { assets = assets.forMod(m, api, Mod) }, m
end

----------------------------------------------------------------------------------------------
-- pure helpers
----------------------------------------------------------------------------------------------
test("assets: file kinds dispatch by extension", function()
    eq(assets.kindOfFile("a/b/icon.png"), "image")
    eq(assets.kindOfFile("icon.JPG"), "image")
    eq(assets.kindOfFile("voice/x.ogg"), "audio")
    eq(assets.kindOfFile("voice/x.flac"), "audio")
    eq(assets.kindOfFile("cut/fam.mp4"), "video")
    eq(assets.kindOfFile("rows.json"), "text")
    local kind, err = assets.kindOfFile("mesh.uasset")
    eq(kind, nil)
    T.contains(err, "pak")
    T.contains(err, ".uasset")
    eq(assets.extension("C:\\a\\T_X.PNG"), "png")
end)

test("assets: bulk folder paths map to game paths and voice keys", function()
    local target, kind = assets.targetFromRelative("Game/Bacchus/Art/UI/T_Drink.png")
    eq(target, "/Game/Bacchus/Art/UI/T_Drink")
    eq(kind, "image")
    target, kind = assets.targetFromRelative("voice/BATTLE_WIN000_010.ogg")
    eq(target, "BATTLE_WIN000_010")
    eq(kind, "audio")
    target, kind = assets.targetFromRelative("Game/Bacchus/Movie/Fam/T_FAM.mp4")
    eq(target, "/Game/Bacchus/Movie/Fam/T_FAM")
    eq(kind, "video")
    target, kind = assets.targetFromRelative("text/System.json")
    eq(target, "text/System.json")
    eq(kind, "text")
    eq(assets.groupFromRelative("text/System.json"), "System")
    eq(assets.groupFromRelative("text/custom.json"), nil)
    local bad, _, err = assets.targetFromRelative("voice/not-image.png")
    eq(bad, nil); T.contains(err, "audio")
    local bad2, _, err2 = assets.targetFromRelative("elsewhere/T_X.png")
    eq(bad2, nil); T.contains(err2, "unrecognised")
end)

test("assets: export paths follow the converted project layout", function()
    local cases = {
        { "PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Character/Fam/Mouth/T_FamMouth_STANDBY_A_TYPEA_01_A1.png",
          "/Game/Bacchus/Art/Character/Fam/Mouth/T_FamMouth_STANDBY_A_TYPEA_01_A1", "image" },
        { "Content/Bacchus/Audio/BGM/bgm020-1.wav", "/Game/Bacchus/Audio/BGM/bgm020-1", "audio" },
        { "assets_export\\PUKEY_GODDESS_SHOT_TRICK\\Content\\Bacchus\\Audio\\Voice\\BAR_F_NEXTBATTLE_PHASE000_010.wav",
          "BAR_F_NEXTBATTLE_PHASE000_010", "audio" },
        { "Content/Bacchus/Movie/Logo/T_PRERENDER_OP_EN.mp4", "T_PRERENDER_OP_EN", "video" },
    }
    for _, case in ipairs(cases) do
        local target, kind = assets.targetFromRelative(case[1])
        eq(target, case[2])
        eq(kind, case[3])
    end
end)

test("assets: flat JSON text rows", function()
    local rows = assets.parseTextRows({
        MYMOD_A = { en = "Hello", ja = "こんにちは" },
        MYMOD_B = { text = { en = "Bye" }, group = "System" },
    }, "Event")
    eq(#rows, 2)
    local byKey = {}
    for _, r in ipairs(rows) do byKey[r.key] = r end
    eq(byKey.MYMOD_A.group, "Event")
    eq(byKey.MYMOD_A.langs.en, "Hello")
    eq(byKey.MYMOD_A.langs.ja, "こんにちは")
    eq(byKey.MYMOD_B.group, "System")
    eq(byKey.MYMOD_B.langs.en, "Bye")
    eq(byKey.MYMOD_B.langs.ja, nil)

    local grouped = assets.parseTextRows({ System = { MYMOD_C = { en = "C" } } }, "Event")
    eq(#grouped, 1)
    eq(grouped[1].group, "System"); eq(grouped[1].key, "MYMOD_C")
    local bad, err = assets.parseTextRows({ nope = 1 })
    eq(bad, nil); T.contains(err, "no text rows")
end)

----------------------------------------------------------------------------------------------
-- textures
----------------------------------------------------------------------------------------------
test("assets: texture caches ImportTexture results", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    withEnv(env, function()
        local mod = newMod(env, "M", dir)
        local tex = mod.assets.texture("icon.png")
        eq(tex, env.importTex)
        eq(#env.imported, 1)
        eq(mod.assets.texture("icon.png"), env.importTex)
        eq(#env.imported, 1)
    end)
end)

----------------------------------------------------------------------------------------------
-- image replacement
----------------------------------------------------------------------------------------------
test("assets: image replace dispatches to ImportTexture + ReplaceReferences and restores", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    local conflicts = newConflicts()
    withEnv(env, function()
        local mod = newMod(env, "M", dir, conflicts)
        local h = mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "icon.png")
        T.truthy(h, "replace returns a handle")
        eq(h.kind, "image")
        eq(h.target, "/Game/Bacchus/Art/UI/T_Drink")
        eq(h.object, env.importTex)
        eq(h.count, 1)
        eq(#env.imported, 1)
        eq(env.imported[1], dir .. "icon.png")
        eq(#env.replaceCalls, 1)
        eq(env.replaceCalls[1].old, env.oldTex)
        eq(env.replaceCalls[1].new, env.importTex)
        eq(env.replaceCalls[1].opts.record, true)
        eq(conflicts.claims["asset//Game/Bacchus/Art/UI/T_Drink"], "M")

        local other = newMod(env, "OTHER", dir, conflicts)
        local dup, derr = other.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "icon.png")
        eq(dup, nil); T.contains(derr, "already used by M")

        eq(h:isActive(), true)
        local ok, n = h:restore()
        eq(ok, true); eq(n, 1)
        eq(#env.restoreCalls, 1)
        eq(#env.restoreCalls[1], #env.changes, "restore gets every recorded change")
        eq(env.restoreCalls[1][1], env.changes[1], "restore gets the recorded entries")
        T.truthy(env.restoreCalls[1] ~= env.changes, "handle keeps its own copy, never the native table")
        eq(h:isActive(), false)
        eq(conflicts.claims["asset//Game/Bacchus/Art/UI/T_Drink"], nil)
        local ok2, err2 = h:restore()
        eq(ok2, false); T.contains(err2, "already restored")
        eq(other.assets.restore("/Game/Bacchus/Art/UI/T_Drink"), false)
    end)
end)

test("assets: image replacement is re-applied to new holder objects (throttled)", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        local h = mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "icon.png", { throttleMs = 50 })
        eq(#env.replaceCalls, 1)
        local notify = env.notifiers["/Script/UMG.Image"]
        T.truthy(notify, "UMG Image observer registered")
        notify(env.makeObj("Image", "Image"))
        eq(#env.delayed, 1)
        eq(env.delayed[1].ms, 50)
        pump(env)
        eq(#env.replaceCalls, 2)
        eq(env.replaceCalls[2].old, env.oldTex)
        eq(env.replaceCalls[2].new, env.importTex)
        eq(env.replaceCalls[2].opts.classFilter, "/Script/UMG.Image")
        eq(#h.changes, 2, "re-application changes are recorded for restore")
    end)
end)

test("assets: watch=false does not re-apply", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "icon.png", { watch = false })
        local notify = env.notifiers["/Script/UMG.Image"]
        T.truthy(notify, "observer is installed for other handles")
        notify(env.makeObj("Image", "Image"))
        pump(env)
        eq(#env.replaceCalls, 1)
    end)
end)

test("assets: replacing the same image twice supersedes the previous handle", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "one.png", "png")
    T.write(dir .. "two.png", "png")
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        local h1 = mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "one.png")
        T.truthy(h1)
        local h2 = mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "two.png")
        T.truthy(h2)
        eq(h1:isActive(), false, "the old handle is restored first")
        eq(h2:isActive(), true)
        eq(#env.restoreCalls, 1, "old changes were restored")
        eq(#env.replaceCalls, 2)
        eq(env.replaceCalls[2].old, env.oldTex, "the second scan starts from the game texture again")
        eq(env.replaceCalls[2].new, env.importTex)
        eq(h2:restore(), true)
    end)
end)

test("assets: image restore reports every restored reference, not a hardcoded one", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    local props = { "Icon", "Image", "HoveredImage", "PressedImage", "DisabledImage" }
    env.replaceCount = #props
    env.changes = {}
    for i, prop in ipairs(props) do
        env.changes[i] = { object = env.makeObj("Holder" .. i, "BCS_DrinkDataAsset"), property = prop, old = env.oldTex }
    end
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        local h = mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "icon.png")
        eq(h.count, #props)
        eq(#h.changes, #props)
        local ok, restored = h:restore()
        eq(ok, true)
        eq(restored, #props)
        eq(#env.restoreCalls[1], #props)
        eq(env.restoreCalls[1][1].property, props[#props], "rollback is applied in reverse order")
        eq(h:isActive(), false)
    end)
end)

test("assets: image restore works without RestoreReferences", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    withEnv(env, function()
        _G.RestoreReferences = nil
        local mod = newMod(env, "M", dir, newConflicts())
        local h = mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "icon.png")
        eq(h:restore(), true)
        eq(#env.replaceCalls, 2)
        eq(env.replaceCalls[2].old, env.importTex)
        eq(env.replaceCalls[2].new, env.oldTex)
    end)
end)

----------------------------------------------------------------------------------------------
-- audio / video / text dispatch
----------------------------------------------------------------------------------------------
test("assets: audio replace delegates to Mod.audio.replace", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "voice/x.ogg", "ogg")
    local inner = audioHandle(env)
    local calls = {}
    local audio = {
        replace = function(target, file, opts)
            calls[#calls + 1] = { target = target, file = file, opts = opts }
            return inner
        end,
        playFile = function() end,
    }
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts(), { audio = audio })
        local h = mod.assets.replace("BATTLE_WIN000_010", "voice/x.ogg", { volume = 0.5 })
        eq(h.kind, "audio")
        eq(h.inner, inner)
        eq(#calls, 1)
        eq(calls[1].target, "BATTLE_WIN000_010")
        eq(calls[1].file, dir .. "voice/x.ogg")
        eq(calls[1].opts.volume, 0.5)
        eq(h:restore(), true)
        eq(inner.restored, 1)
        eq(h:isActive(), false)
        eq(mod.assets.restore("BATTLE_WIN000_010"), false)
    end)
end)

test("assets: audio replace fails soft when Mod.audio is missing", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "x.ogg", "ogg")
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts(), { audio = nil })
        local h, err = mod.assets.replace("KEY", "x.ogg")
        eq(h, nil)
        T.contains(err, "Mod.audio.replace")
    end)
end)

test("assets: video replace delegates to Mod.media and restores", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "videos/fam.mp4", "mp4")
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        local h = mod.assets.replace("T_FAM_DRINK_A_TYPEA_01", "videos/fam.mp4")
        eq(h.kind, "video")
        eq(h.count, 2)
        eq(env.mediaReplace[1].name, "T_FAM_DRINK_A_TYPEA_01")
        eq(env.mediaReplace[1].file, dir .. "videos/fam.mp4")
        eq(h:restore(), true)
        eq(env.mediaRestore[1], "T_FAM_DRINK_A_TYPEA_01")
    end)
end)

test("assets: JSON replace adds text rows and restore removes/reverts them", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "rows.json", [[{ "MYMOD_HELLO": { "en": "Hello", "ja": "こんにちは" } }]])
    env.textOriginals = { MYMOD_HELLO = nil }
    env.textRemove = true
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", dir, newConflicts())
        local h = mod.assets.replace(nil, "rows.json", { group = "System" })
        T.truthy(h, "text handle")
        eq(h.kind, "text")
        eq(#env.textAdds, 1)
        eq(env.textAdds[1].group, "System")
        eq(env.textAdds[1].key, "MYMOD_HELLO")
        eq(env.textAdds[1].langs.en, "Hello")
        eq(h:restore(), true)
        eq(#env.textRemoves, 1)
        eq(env.textRemoves[1].key, "MYMOD_HELLO")
    end)
end)

test("assets: JSON restore rewrites the previous English text when it existed", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "rows.json", [[{ "MYMOD_HELLO": { "en": "New" } }]])
    env.textOriginals = { MYMOD_HELLO = "Old" }
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", dir, newConflicts())
        local h = mod.assets.replace(nil, "rows.json", { group = "Event" })
        eq(h:restore(), true)
        eq(#env.textAdds, 2)
        eq(env.textAdds[2].langs.en, "Old")
    end)
end)

test("assets: JSON replace rejects keys without the mod prefix and bad groups", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "rows.json", [[{ "GAME_KEY": { "en": "Nope" } }]])
    T.write(dir .. "ok.json", [[{ "MYMOD_OK": { "en": "Yes" } }]])
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", dir, newConflicts())
        local h, err = mod.assets.replace(nil, "rows.json", { group = "Event" })
        eq(h, nil); T.contains(err, "MYMOD_")
        local h2, err2 = mod.assets.replace(nil, "ok.json", { group = "NotAGroup" })
        eq(h2, nil); T.contains(err2, "unknown text group")
        eq(#env.textAdds, 0)
    end)
end)

test("assets: JSON replace blows up early on an invalid group without adding rows", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "rows.json", [[{ "MYMOD_HELLO": { "en": "Hi" } }]])
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", dir, newConflicts())
        local h, err = mod.assets.replace(nil, "rows.json", { group = "NotAGroup" })
        eq(h, nil); T.contains(err, "unknown text group")
        eq(#env.textAdds, 0)
    end)
end)

test("assets: two mods can add different rows from the same text file", function()
    local env = makeEnv()
    local dirA, dirB = T.tmpdir(), T.tmpdir()
    T.write(dirA .. "rows.json", [[{ "A_ONE": { "en": "One" } }]])
    T.write(dirB .. "rows.json", [[{ "B_TWO": { "en": "Two" } }]])
    local conflicts = newConflicts()
    withEnv(env, function()
        local a = newMod(env, "A", dirA, conflicts)
        local b = newMod(env, "B", dirB, conflicts)
        T.truthy(a.assets.replace(nil, "rows.json", { group = "System" }), "mod A rows")
        T.truthy(b.assets.replace(nil, "rows.json", { group = "System" }), "mod B rows")
        eq(#env.textAdds, 2)
        eq(env.textAdds[1].key, "A_ONE")
        eq(env.textAdds[2].key, "B_TWO")
    end)
end)

----------------------------------------------------------------------------------------------
-- add / get
----------------------------------------------------------------------------------------------
test("assets: add images and audio, get by name", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    T.write(dir .. "voice/x.ogg", "ogg")
    _G.PndmAudio = { load = function(path) env.audioLoaded = path; return "audio-1" end }
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        eq(mod.assets.add("icon", "icon.png"), env.importTex)
        eq(mod.assets.get("icon"), env.importTex)
        eq(mod.assets.add("voice", "voice/x.ogg"), "audio-1")
        eq(mod.assets.get("voice"), "audio-1")
        eq(env.audioLoaded, dir .. "voice/x.ogg")
        eq(mod.assets.get("missing"), nil)
        local dup, err = mod.assets.add("mesh", "mesh.fbx")
        eq(dup, nil); T.contains(err, "pak")
        eq(mod.assets.restore("icon"), true)
        eq(mod.assets.get("icon"), nil)
    end)
end)

test("assets: add names conflict across mods", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    local conflicts = newConflicts()
    withEnv(env, function()
        local a = newMod(env, "A", dir, conflicts)
        local b = newMod(env, "B", dir, conflicts)
        eq(a.assets.add("icon", "icon.png"), env.importTex)
        eq(a.assets.add("icon", "icon.png"), env.importTex, "re-adding keeps the name")
        local value, err = b.assets.add("icon", "icon.png")
        eq(value, nil); T.contains(err, "already used by A")
        eq(b.assets.get("icon"), nil, "get is per mod")
    end)
end)

----------------------------------------------------------------------------------------------
-- bulk + lifecycle
----------------------------------------------------------------------------------------------
test("assets: replaceFromFolder maps the folder tree and keeps restoring handles", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "replace/Game/Bacchus/Art/UI/T_Drink.png", "png")
    T.write(dir .. "replace/voice/HELLO.ogg", "ogg")
    T.write(dir .. "replace/Game/Bacchus/Movie/Fam/T_FAM.mp4", "mp4")
    T.write(dir .. "replace/text/System.json", [[{ "MYMOD_ROW": { "en": "Hi" } }]])
    T.write(dir .. "replace/readme.txt", "not an asset")
    local audioCalls = {}
    local audio = {
        replace = function(target, file)
            audioCalls[#audioCalls + 1] = { target = target, file = file }
            return audioHandle(env)
        end,
    }
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", dir, newConflicts(), { audio = audio })
        local n, errs = mod.assets.replaceFromFolder("replace/")
        eq(n, 4)
        T.truthy(errs, "unsupported files are reported")
        T.contains(table.concat(errs, "\n"), "readme.txt")
        eq(#env.replaceCalls, 1)
        eq(env.replaceCalls[1].old, env.oldTex)
        eq(#audioCalls, 1)
        eq(audioCalls[1].target, "HELLO")
        eq(env.mediaReplace[1].name, "/Game/Bacchus/Movie/Fam/T_FAM")
        eq(#env.textAdds, 1)
        eq(env.textAdds[1].group, "System")
        local restored, detail = mod.assets.restoreAll()
        eq(restored, 3)
        T.contains(detail, "text row(s) could not be restored")
        eq(#env.restoreCalls, 1)
        eq(#env.mediaRestore, 1)
    end)
end)

test("assets: replaceFromFolder walks the exported tree with core.fs", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    local project = "replace/PUKEY_GODDESS_SHOT_TRICK/Content/"
    local voice = "Bacchus/Audio/Voice/BAR_F_NEXTBATTLE_PHASE000_010.wav"
    local tablePath = "Bacchus/Gameplay/MainGame/DT_PlayerLevelStatus.json"
    T.write(dir .. project .. voice, "wav")
    T.write(dir .. project .. tablePath, [[{ "1": [0, 10] }]])
    local calls = {}
    local audio = {
        replace = function(target, file)
            calls[#calls + 1] = { target = target, file = file }
            return audioHandle(env)
        end,
    }
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", dir, newConflicts(), { audio = audio })
        local n, errs = mod.assets.replaceFromFolder("replace/")
        eq(n, 1)
        eq(#errs, 1)
        T.contains(errs[1], "DataTable")
        eq(calls[1].target, "BAR_F_NEXTBATTLE_PHASE000_010")
        eq(fs.read(calls[1].file), "wav")
        eq(mod.assets.restore((project .. voice):upper()), true)

        n, errs = mod.assets.replaceFromFolder(project .. "Bacchus/Audio")
        eq(n, 1)
        eq(errs, nil)
        eq(calls[2].target, calls[1].target)
        eq(mod.assets.restore("Content/" .. voice), true)
        eq(mod.assets.restoreAll(), 0)
    end)
end)

test("assets: bulk replacement joins a relative mod directory only once", function()
    local env = makeEnv()
    local root = "mods/test/replace"
    local file = root .. "/voice/HELLO.ogg"
    local mockFs = {
        listDirs = function(path) return path == root and { "voice" } or {} end,
        listFiles = function(path) return path == root .. "/voice" and { "HELLO.ogg" } or {} end,
        exists = function(path) return path == file end,
    }
    local audio = {
        replace = function(target, path)
            eq(target, "HELLO")
            T.contains(path, file)
            return audioHandle(env)
        end,
    }
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", "mods/test/", newConflicts(), { audio = audio, fs = mockFs })
        local n, errs = mod.assets.replaceFromFolder("replace/")
        eq(errs, nil)
        eq(n, 1)
    end)
end)

test("assets: exported DataTable JSON is rejected even with a text label", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    local exported = "replace/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/EventScript/StaffRoll/DT_StaffRoll.json"
    T.write(dir .. exported, [[{ "MYMOD_ROW": { "en": "Hi" } }]])
    T.write(dir .. "text/System.json", [[{ "MYMOD_ROW": { "en": "Hi" } }]])
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", dir, newConflicts())
        local h, err = mod.assets.replace("text:staff", exported)
        eq(h, nil)
        T.contains(err, "DataTable")
        h, err = mod.assets.replace(exported, "text/System.json")
        eq(h, nil)
        T.contains(err, "DataTable")
        eq(#env.textAdds, 0)
    end)
end)

test("assets: replaceFromFolder distinguishes missing and empty folders", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.truthy(fs.mkdirs(dir .. "empty"))
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        local n, err = mod.assets.replaceFromFolder("nope/")
        eq(n, nil); T.contains(err, "folder not found")
        n, err = mod.assets.replaceFromFolder(dir .. "empty/")
        eq(n, 0)
        eq(err, nil)
    end)
end)

test("assets: successful replacements own a cleanup action", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    T.write(dir .. "videos/fam.mp4", "mp4")
    withEnv(env, function()
        local mod, m = newMod(env, "M", dir, newConflicts())
        mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "icon.png")
        mod.assets.replace("T_FAM", "videos/fam.mp4")
        eq(#m.cleanups, 2)
        T.truthy(require("core.ownership").drain(m.cleanups))
        eq(#env.restoreCalls, 1)
        eq(#env.mediaRestore, 1)
        eq(mod.assets.restoreAll(), 0)
    end)
end)

test("assets: restore(target) matches case-insensitively", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "videos/fam.mp4", "mp4")
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        mod.assets.replace("T_FAM_X", "videos/fam.mp4")
        eq(mod.assets.restore("t_fam_x"), true)
        eq(#env.mediaRestore, 1)
    end)
end)

----------------------------------------------------------------------------------------------
-- fail soft
----------------------------------------------------------------------------------------------
test("assets: every feature fails soft without engine globals", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "icon.png", "png")
    T.write(dir .. "x.ogg", "ogg")
    env.saved = {}
    for _, name in ipairs(GLOBALS) do env.saved[name] = rawget(_G, name); rawset(_G, name, nil) end
    assets._reset()
    local ok, err = pcall(function()
        local mod = newMod(env, "M", dir, nil, { audio = nil })
        local tex, terr = mod.assets.texture("icon.png"); eq(tex, nil); T.contains(terr, "import")
        local h, herr = mod.assets.replace("/Game/X", "icon.png"); eq(h, nil); T.contains(herr, "unavailable")
        local a, aerr = mod.assets.add("voice", "x.ogg"); eq(a, nil); T.contains(aerr, "PndmAudio")
        eq(mod.assets.get("x"), nil)
        eq(mod.assets.restoreAll(), 0)
    end)
    restore(env)
    if not ok then error(err, 0) end
end)

test("assets: partial native restoration reports failure and still restores earlier replacements", function()
    local env, dir = makeEnv(), T.tmpdir()
    T.write(dir .. "icon.png", "png")
    T.write(dir .. "film.mp4", "mp4")
    withEnv(env, function()
        local Mod, mod = newMod(env, "PartialAsset", dir, newConflicts())
        local video = assert(Mod.assets.replace("MS_First", "film.mp4"))
        local image = assert(Mod.assets.replace("/Game/Bacchus/Art/UI/T_Drink", "icon.png"))
        env.changes[2] = { object = env.oldTex, property = "OtherIcon", old = env.oldTex }
        image.changes[2] = env.changes[2]
        local count = 0
        _G.RestoreReferences = function(changes)
            eq(changes[1].property, "OtherIcon")
            count = count + 1
            return 1
        end
        mod.enabled = false
        local ok, err = require("core.ownership").drain(mod.cleanups)
        eq(ok, false); T.contains(err, "restored 1 of 2 texture references")
        eq(count, 1)
        eq(#env.replaceCalls, 1) -- the partial native result did not trigger a broad swap
        eq(image:isActive(), true)
        eq(video:isActive(), false)
    end)
end)

test("assets: replaceFromFolder maps direct voice, Game and text folders", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "replace/voice/VOICE_DIRECT.ogg", "ogg")
    T.write(dir .. "replace/Game/Bacchus/Art/UI/T_Direct.png", "png")
    T.write(dir .. "replace/text/System.json", [[{ "MYMOD_DIRECT": { "en": "Hi" } }]])
    env.assets["/Game/Bacchus/Art/UI/T_Direct"] = env.oldTex
    env.assets["/Game/Bacchus/Art/UI/T_Direct.T_Direct"] = env.oldTex
    env.textRemove = true
    local audioCalls = {}
    local audio = {
        replace = function(target, file)
            audioCalls[#audioCalls + 1] = { target = target, file = file }
            return audioHandle(env)
        end,
    }
    withEnv(env, function()
        local mod = newMod(env, "MYMOD", dir, newConflicts(), { audio = audio })
        local n, errs = mod.assets.replaceFromFolder("replace/voice")
        eq(n, 1); eq(errs, nil)
        eq(audioCalls[1].target, "VOICE_DIRECT")
        T.contains(audioCalls[1].file, "replace/voice/VOICE_DIRECT.ogg")

        n, errs = mod.assets.replaceFromFolder("replace/Game/Bacchus/Art")
        eq(n, 1); eq(errs, nil)
        eq(env.replaceCalls[1].old, env.oldTex)

        n, errs = mod.assets.replaceFromFolder("replace/text")
        eq(n, 1); eq(errs, nil)
        eq(env.textAdds[1].group, "System")
        eq(env.textAdds[1].key, "MYMOD_DIRECT")

        local restored, detail = mod.assets.restoreAll()
        eq(restored, 3, tostring(detail))
        eq(detail, nil)
        eq(mod.assets.restore("VOICE_DIRECT"), false)

        -- A direct folder below a parent directory named Game still finds the replace/ layout.
        T.write(dir .. "Game/Project/replace/voice/ABS_VOICE.ogg", "ogg")
        n, errs = mod.assets.replaceFromFolder(dir .. "Game/Project/replace/voice")
        eq(n, 1); eq(errs, nil)
        eq(audioCalls[#audioCalls].target, "ABS_VOICE")
        eq(mod.assets.restore("ABS_VOICE"), true)
    end)
end)

test("assets: direct replaceFromFolder layouts report negatives and collisions", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "bad/voice/not-audio.png", "png")
    T.write(dir .. "bad/Game/Bacchus/Art/T_Mesh.uasset", "mesh")
    T.write(dir .. "bad/text/System.txt", "txt")
    T.write(dir .. "collide/voice/COLLIDE.ogg", "ogg")
    local audio = {
        replace = function(target, file)
            return audioHandle(env)
        end,
    }
    withEnv(env, function()
        local conflicts = newConflicts()
        local mod = newMod(env, "MYMOD", dir, conflicts, { audio = audio })
        local n, errs = mod.assets.replaceFromFolder("bad/voice")
        eq(n, 0); T.truthy(errs)
        T.contains(table.concat(errs, "\n"), "voice/ only accepts audio files")

        n, errs = mod.assets.replaceFromFolder("bad/Game")
        eq(n, 0); T.truthy(errs)
        T.contains(table.concat(errs, "\n"), "unsupported asset type '.uasset'")

        n, errs = mod.assets.replaceFromFolder("bad/text")
        eq(n, 0); T.truthy(errs)
        T.contains(table.concat(errs, "\n"), "unsupported asset type '.txt'")

        n, errs = mod.assets.replaceFromFolder("collide/voice")
        eq(n, 1); eq(errs, nil)
        local other = newMod(env, "OTHER", dir, conflicts, { audio = audio })
        n, errs = other.assets.replaceFromFolder("collide/voice")
        eq(n, 0); T.truthy(errs)
        T.contains(table.concat(errs, "\n"), "already used by MYMOD")
        mod.assets.restoreAll()
    end)
end)

test("assets: replaceFromFolder finds deep voice layouts despite a shallow fsindex marker", function()
    local env = makeEnv()
    local root = T.tmpdir()
    local modDir = root .. "Mods/MyMod/"
    T.write(modDir .. "replace/Content/Bacchus/Audio/Voice/KEY.ogg", "ogg")
    T.write(root .. "cache/fsindex.txt", table.concat({
        "D\tMods",
        "D\tMods/MyMod",
        "D\tMods/MyMod/replace",
        "D\tMods/MyMod/replace/Content",
        "D\tMods/MyMod/replace/Content/Bacchus",
    }, "\n") .. "\n")
    fs.useIndex(root .. "cache/fsindex.txt", root)
    local calls = {}
    local audio = {
        replace = function(target, file)
            calls[#calls + 1] = { target = target, file = file }
            return audioHandle(env)
        end,
    }
    local ok, err = pcall(function()
        withEnv(env, function()
            local mod = newMod(env, "MyMod", modDir, newConflicts(), { audio = audio })
            local n, errs = mod.assets.replaceFromFolder("replace", { bus = "voice" })
            eq(n, 1); eq(errs, nil)
            eq(calls[1].target, "KEY")
            T.contains(calls[1].file, "replace/Content/Bacchus/Audio/Voice/KEY.ogg")
            mod.assets.restoreAll()
        end)
    end)
    fs.useIndex(nil, nil)
    if not ok then error(err, 0) end
end)

test("assets: replaceFromFolder warns when an existing folder has no files", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.truthy(fs.mkdirs(dir .. "empty"))
    withEnv(env, function()
        local mod = newMod(env, "M", dir, newConflicts())
        local before = #T.logs
        local n, errs = mod.assets.replaceFromFolder("empty")
        eq(n, 0); eq(errs, nil)
        local joined = table.concat(T.logs, "\n", before + 1)
        T.contains(joined, "no replacement files found")
        T.contains(joined, "empty")
    end)
end)

test("assets: texture() pins imported Texture2D in GameInstance.ReferencedObjects once", function()
    local engineUtil = require("api.engine_util")
    engineUtil._resetPins()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "art/hat.png", "png")
    local pinned = {}
    local gi = {
        IsValid = function() return true end,
        ReferencedObjects = {
            Add = function(_, obj) pinned[#pinned + 1] = obj end,
        },
    }
    local world = {
        IsValid = function() return true end,
        OwningGameInstance = gi,
    }
    local fakeTex = {
        IsValid = function() return true end,
        GetAddress = function() return 0xDEADBEEF end,
        GetFullName = function() return "Texture2D Transient.hat" end,
    }
    withEnv(env, function()
        local origImp = _G.ImportTexture
        local origFind = _G.FindFirstOf
        _G.ImportTexture = function() return fakeTex end
        _G.FindFirstOf = function(cls)
            if cls == "World" then return world end
            if cls == "GameInstance" then return gi end
            return origFind and origFind(cls) or nil
        end
        local ok, err = pcall(function()
            local mod = newMod(env, "M", dir, newConflicts())
            local t1 = assert(mod.assets.texture("art/hat.png"))
            local t2 = assert(mod.assets.texture("art/hat.png"))
            eq(t1, fakeTex)
            eq(t2, fakeTex)
            eq(#pinned, 1)
            eq(pinned[1], fakeTex)
        end)
        _G.ImportTexture = origImp
        _G.FindFirstOf = origFind
        engineUtil._resetPins()
        if not ok then error(err, 0) end
    end)
end)

test("assets: replaceFromFolder maps replace/Content/Bacchus/Audio subfolders with per-bus targets", function()
    local env = makeEnv()
    local dir = T.tmpdir()
    T.write(dir .. "replace/Content/Bacchus/Audio/Voice/BAR_F_NEXTBATTLE_PHASE000_000.ogg", "ogg")
    T.write(dir .. "replace/Content/Bacchus/Audio/BGM/bgm010.ogg", "ogg")
    T.write(dir .. "replace/Content/Bacchus/Audio/ME/me001.ogg", "ogg")
    T.write(dir .. "replace/Content/Bacchus/Audio/SE/ClickButton.ogg", "ogg")
    T.write(dir .. "replace/Content/Bacchus/Audio/SE/Footstep/Footstep_Bar_L.ogg", "ogg")
    local calls = {}
    local audio = {
        replace = function(target, file, opts)
            calls[#calls + 1] = { target = target, file = file, bus = opts and opts.bus }
            return audioHandle(env)
        end,
    }
    withEnv(env, function()
        local mod = newMod(env, "AudioBusMod", dir, newConflicts(), { audio = audio })
        local n, errs = mod.assets.replaceFromFolder("replace/Content/Bacchus/Audio/Voice", { bus = "voice" })
        eq(n, 1); eq(errs, nil)
        n, errs = mod.assets.replaceFromFolder("replace/Content/Bacchus/Audio/BGM", { bus = "music" })
        eq(n, 1); eq(errs, nil)
        n, errs = mod.assets.replaceFromFolder("replace/Content/Bacchus/Audio/ME", { bus = "music" })
        eq(n, 1); eq(errs, nil)
        n, errs = mod.assets.replaceFromFolder("replace/Content/Bacchus/Audio/SE", { bus = "sfx" })
        eq(n, 2); eq(errs, nil)

        local byTarget = {}
        for _, c in ipairs(calls) do byTarget[c.target] = c end
        eq(byTarget["BAR_F_NEXTBATTLE_PHASE000_000"].bus, "voice")
        eq(byTarget["/Game/Bacchus/Audio/BGM/bgm010"].bus, "music")
        eq(byTarget["/Game/Bacchus/Audio/ME/me001"].bus, "music")
        eq(byTarget["/Game/Bacchus/Audio/SE/ClickButton"].bus, "sfx")
        eq(byTarget["/Game/Bacchus/Audio/SE/Footstep/Footstep_Bar_L"].bus, "sfx")
        mod.assets.restoreAll()
    end)
end)
