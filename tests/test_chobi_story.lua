local C = require("api.chobi_story")
local ownership = require("core.ownership")
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

local ENGINE = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "FName",
    "LoadAsset", "ExecuteWithDelay", "ExecuteInGameThread" }

local function obj(fields, methods)
    local o = fields or {}
    o.IsValid = function(self) return self.__valid ~= false end
    if methods then for k, v in pairs(methods) do o[k] = v end end
    return o
end

local function array(items)
    local a = items or {}
    a.GetArrayNum = function(self) return #self end
    a.Add = function(self, value) self[#self + 1] = value end
    return a
end

local function makeEnv()
    local env = {
        calls = { requestFade = {}, collapse = {}, reset = {}, targetMaterial = {}, setVoice = {}, clearVoice = {}, addViewport = {} },
        textures = {}, assets = {}, logs = {},
    }
    local queue = {}
    env.queue = queue
    local function queueCall(ms, fn)
        local h = { cancelled = false, ms = ms }
        function h:cancel() self.cancelled = true end
        queue[#queue + 1] = { ms = ms, fn = fn, handle = h }
        return h
    end
    env.pump = function(n)
        for _ = 1, n or 1 do
            local q = queue
            queue = {}
            env.queue = queue
            for _, item in ipairs(q) do
                if not item.handle.cancelled then item.fn() end
            end
        end
    end

    env.gi = obj({}, {})
    env.world = obj({}, {})
    env.pc = obj({}, {})
    env.gameInstance = env.gi
    env.scripts = {}

    local existingImage = obj({ Name = "existingImage" }, {})
    local existingEffect = obj({ Name = "existingEffect" }, {})
    env.existingImage, env.existingEffect = existingImage, existingEffect
    env.imageSub = obj({ ActiveWidget = existingImage }, {})
    env.effectSub = obj({ ActiveWidget = existingEffect }, {})
    env.fadeSub = obj({}, {})
    env.flashSub = obj({}, {})
    env.flipSub = obj({ ActiveWidget = nil }, {})
    env.staffSub = obj({ ActiveWidget = nil, ActiveSkipButton = nil }, {})
    env.trickSub = obj({}, {
        RequestTrickMovieFadeIn = function(self, ctx, reason)
            env.calls.requestFade[#env.calls.requestFade + 1] = { ctx = ctx, reason = reason }
        end,
        CollapseWidgetWhenBlack = function(self, ctx, widget)
            env.calls.collapse[#env.calls.collapse + 1] = { ctx = ctx, widget = widget }
        end,
    })

    env.mouthA = obj({ Clips = array({ {}, {} }) }, {})
    env.mouthB = obj({ Clips = array({ {}, {}, {} }) }, {})
    local function makeMat(name)
        return obj({ Name = name, scalars = {} }, {
            SetScalarParameterValue = function(self, key, value)
                self.scalars[key] = value
            end,
            K2_GetScalarParameterValue = function(self, key)
                return self.scalars[key] or 0
            end,
        })
    end
    env.matA = makeMat("MovieMat")
    env.matB = makeMat("OtherMat")
    env.plane = obj({}, {
        GetMaterial = function(self, index) env.calls.planeMaterialIndex = index; return env.matA end,
    })
    env.owner = obj({ MovieMaterial = env.matA, PlaneMovie = env.plane, FamLipSync = nil }, {})
    env.component = obj({
        MouthTable = env.mouthA,
        MovieComponentName = "PlaneMovie",
    }, {
        GetOwner = function(self) return env.owner end,
        GetName = function(self) return "BCS_FamLipSyncComponent_1" end,
        ResetLipSync = function(self)
            env.calls.reset[#env.calls.reset + 1] = true
            if env.failReset then error("reset rejected") end
        end,
        SetTargetMaterial = function(self, mat)
            env.calls.targetMaterial[#env.calls.targetMaterial + 1] = mat
            self.targetMaterial = mat
        end,
    })
    env.owner.FamLipSync = env.component

    env.voiceSub = obj({
        LoadedSubmixes = array({}),
        current = nil,
    }, {
        GetVoiceEffect = function(self) return self.current end,
        GetRegisteredVoiceCount = function(self) return 0 end,
        SetVoiceEffect = function(self, profile, fade)
            env.calls.setVoice[#env.calls.setVoice + 1] = { profile = profile, fade = fade }
            if env.failVoiceSet then error("set rejected") end
            if env.acceptProfiles == nil or env.acceptProfiles[profile] then self.current = profile end
        end,
        ClearVoiceEffectOverride = function(self, fade)
            env.calls.clearVoice[#env.calls.clearVoice + 1] = { fade = fade }
            if env.failVoiceClear then error("clear rejected") end
            if not env.ignoreVoiceClear then self.current = nil end
        end,
    })
    env.acceptProfiles = { Abyss = true, Old = true, Other = true, Third = true,
        External = true, NewBase = true }

    env.worldSubs = {
        ["/Script/Bacchus.BCS_ChobiScreenImageSubsystem"] = env.imageSub,
        ["/Script/Bacchus.BCS_ChobiScreenEffectSubsystem"] = env.effectSub,
        ["/Script/Bacchus.BCS_ChobiScreenFadeSubsystem"] = env.fadeSub,
        ["/Script/Bacchus.BCS_ChobiScreenFlashSubsystem"] = env.flashSub,
        ["/Script/Bacchus.BCS_ChobiFullscreenFlipbookSubsystem"] = env.flipSub,
        ["/Script/Bacchus.BCS_ChobiStaffRollSubsystem"] = env.staffSub,
        ["/Script/Bacchus.BCS_TrickMovieFadeSubsystem"] = env.trickSub,
    }
    env.giSubs = {
        ["/Script/Bacchus.BCS_VoiceEffectSubsystem"] = env.voiceSub,
    }
    env.list = {
        BCS_FamLipSyncComponent = { env.component },
        BCS_Drinker_Bartender = { env.owner },
    }
    env.first = {
        GameInstance = env.gi,
        World = env.world,
        PlayerController = env.pc,
        BCS_FamLipSyncComponent = env.component,
    }

    local classes = {}
    local function cls(path, name, construct)
        local c = obj({ path = path, name = name }, {})
        if construct then c.construct = construct end
        classes[path] = c
        return c
    end
    for path in pairs(env.worldSubs) do cls(path, path:match("([^%.]+)$")) end
    for path in pairs(env.giSubs) do cls(path, path:match("([^%.]+)$")) end
    cls("/Script/UMG.UserWidget", "UserWidget")
    cls("/Script/UMG.WidgetTree", "WidgetTree")
    cls("/Script/UMG.CanvasPanel", "CanvasPanel")
    cls("/Script/UMG.Image", "Image")
    cls("/Script/Bacchus.BCS_StaffRollWidget", "BCS_StaffRollWidget")
    cls("/Script/Bacchus.BCS_ChobiCommand_PlayFamTrickCutIn", "BCS_ChobiCommand_PlayFamTrickCutIn", function()
        return obj({ Table = nil }, {})
    end)
    cls("/Script/ChobiScript.CBS_ScriptAsset", "CBS_ScriptAsset", function(_, outer)
        return obj({ Commands = array({}) }, {})
    end)
    cls("/Script/ChobiScript.CBS_ScriptInstance", "CBS_ScriptInstance", function(_, outer)
        return obj({}, {
            Start = function(self, asset, ctx)
                env.calls.scriptStart = { asset = asset, ctx = ctx }
                if env.rejectScriptStart then return false end
                return true
            end,
        })
    end)
    cls("/Script/Bacchus.BCS_ChobiContext", "BCS_ChobiContext", function(_, outer)
        return obj({}, {
            Initialize = function(self, ctx, opt)
                env.calls.contextInit = { ctx = ctx, opt = opt }
                return true
            end,
        })
    end)

    local subsystems = obj({}, {
        GetWorldSubsystem = function(self, ctx, classObj)
            env.calls.lastWorldContext = ctx
            if env.breakSubsystem == classObj.path then return nil end
            return env.worldSubs[classObj.path]
        end,
        GetGameInstanceSubsystem = function(self, gi, classObj)
            env.calls.lastGameInstance = gi
            if env.breakSubsystem == classObj.path then return nil end
            return env.giSubs[classObj.path]
        end,
    })
    local gs = obj({}, {
        GetPlayerController = function(self, gi, index) return env.pc end,
    })
    env.classes = classes
    env.classes["/Script/Engine.Default__SubsystemBlueprintLibrary"] = subsystems
    env.classes["/Script/Engine.Default__GameplayStatics"] = gs

    local function makeHost()
        return obj({
            Visibility = 0,
            RenderOpacity = 1,
            inViewport = false,
        }, {
            GetName = function(self) return self.Name or "PndmOverlay" end,
            GetFullName = function(self) return self.Name or "PndmOverlay" end,
            AddToViewport = function(self, z)
                self.inViewport = true; self.z = z
                env.calls.addViewport[#env.calls.addViewport + 1] = z
            end,
            RemoveFromParent = function(self) self.inViewport = false; self.removed = true end,
            IsInViewport = function(self) return self.inViewport == true end,
            SetVisibility = function(self, v) self.Visibility = v end,
            SetRenderOpacity = function(self, v) self.RenderOpacity = v end,
            SetRenderTranslation = function(self, v) self.translation = v end,
            SetRenderTransformAngle = function(self, v) self.angle = v end,
        })
    end
    local widgetLib = obj({}, {
        Create = function(self, ctx, classObj, pc)
            if classObj.name == "BCS_StaffRollWidget" then
                local w = makeHost()
                w.Name = "BCS_StaffRollWidget"
                w.isStaffWidget = true
                return w
            end
            if env.rejectWidgetCreate then error("widget create rejected") end
            local w = makeHost()
            w.Name = "PndmOverlay"
            return w
        end,
    })
    env.classes["/Script/UMG.Default__WidgetBlueprintLibrary"] = widgetLib
    if env.rejectLogger then end
    env.textures["pic.png"] = obj({ Name = "tex.pic" }, {})
    env.textures["a.png"] = obj({ Name = "tex.a" }, {})
    env.textures["b.png"] = obj({ Name = "tex.b" }, {})
    env.textures["c.png"] = obj({ Name = "tex.c" }, {})
    env.assets["/Game/Bacchus/EventScript/StaffRoll/DA_StaffRoll.DA_StaffRoll"] = obj({ Name = "DA_StaffRoll" }, {})
    env.assets["/Game/Mouth/MouthTable"] = env.mouthB
    env.assets["/Game/Staff/Custom"] = obj({ Name = "CustomRoll" }, {})
    env.assets["/Game/Tex/GameTexture"] = obj({ Name = "GameTex" }, {})

    env.Mod = {
        id = "ChobiTest",
        assets = {
            texture = function(path)
                env.calls.texture = path
                local tex = env.textures[path]
                if tex == nil then return nil, "missing texture " .. tostring(path) end
                return tex
            end,
        },
        timer = { after = queueCall },
        log = {
            warn = function(fmt, ...) env.logs[#env.logs + 1] = string.format(fmt, ...) end,
            error = function(fmt, ...) env.logs[#env.logs + 1] = string.format(fmt, ...) end,
        },
        find = function(cls)
            if cls == "GameInstance" then return env.gi end
            if cls == "BCS_FamLipSyncComponent" then return env.component end
            return nil
        end,
        cutscene = {}, ui = {}, dialogue = {}, audio = {},
    }

    env.install = function()
        StaticFindObject = function(path) return env.classes[path] end
        StaticConstructObject = function(classObj, outer, name)
            if classObj == nil then return nil end
            if classObj.construct then return classObj.construct(classObj, outer, name) end
            if classObj.name == "WidgetTree" then return obj({ Role = "tree" }, {}) end
            if classObj.name == "CanvasPanel" then
                local panel = obj({ Role = "canvas", children = {} }, {})
                panel.AddChildToCanvas = function(self, image)
                    self.children[#self.children + 1] = image
                    return obj({}, {
                        SetAnchors = function(s, v) s.anchors = v end,
                        SetOffsets = function(s, v) s.offsets = v end,
                    })
                end
                return panel
            end
            if classObj.name == "Image" then
                local image = obj({ Role = "image", texture = nil, color = nil }, {})
                image.SetBrushFromTexture = function(self, tex, match)
                    self.texture = tex; self.match = match
                    self.brushCalls = (self.brushCalls or 0) + 1
                end
                image.SetColorAndOpacity = function(self, c) self.color = c end
                return image
            end
            return obj({ Role = classObj.name or "object" }, { GetName = function() return name or "obj" end })
        end
        FindFirstOf = function(cls)
            if env.first[cls] ~= nil then return env.first[cls] end
            return nil
        end
        FindAllOf = function(cls)
            return env.list[cls] or {}
        end
        FName = function(s) return s end
        LoadAsset = function(path)
            if env.assets[path] ~= nil then return env.assets[path] end
            local short = path:match("([^/]+)$")
            if short and env.assets[short] ~= nil then return env.assets[short] end
            return nil
        end
        ExecuteWithDelay = function(ms, fn) return queueCall(ms, fn) end
        ExecuteInGameThread = function(fn) fn() end
    end

    env.makeModRecord = function()
        local m = { id = "ChobiTest", enabled = true, cleanups = {} }
        C.forMod(m, {}, env.Mod)
        return m
    end
    return env
end

local function withEngine(fn)
    local saved = {}
    for _, name in ipairs(ENGINE) do saved[name] = rawget(_G, name) end
    local env = makeEnv()
    env.install()
    local ok, err = xpcall(function()
        local m = env.makeModRecord()
        fn(env, m, env.Mod)
    end, debug.traceback)
    for _, name in ipairs(ENGINE) do rawset(_G, name, saved[name]) end
    if not ok then error(err, 0) end
end

---------------------------------------------------------------------------------------------------
-- pure normalization and timeline helpers
---------------------------------------------------------------------------------------------------

test("chobi: pure color, opacity and frame helpers", function()
    local c = C.normalizeColor("black")
    eq(c.r, 0); eq(c.g, 0); eq(c.b, 0); eq(c.a, 1)
    local hex = C.normalizeColor("#ff8000")
    eq(hex.r, 1); eq(hex.g, 128 / 255); eq(hex.b, 0); eq(hex.a, 1)
    local bytes = C.normalizeColor({ R = 255, G = 0, B = 128, A = 255 })
    eq(bytes.r, 1); eq(bytes.g, 0); eq(bytes.b, 128 / 255); eq(bytes.a, 1)
    local clamped = C.normalizeColor({ r = -2, g = 4, b = 0.5, a = 2 })
    eq(clamped.r, 0); eq(clamped.g, 1); eq(clamped.b, 0.5); eq(clamped.a, 1)
    eq(C.normalizeColor("not-a-color", { 1, 0, 0, 1 }).r, 1)
    eq(C.normalizeColor(nil, { 1, 0, 0, 1 }).r, 1)

    eq(C.opacityAt(0, 2, 0, 1), 0)
    eq(C.opacityAt(1, 2, 0, 1), 0.5)
    eq(C.opacityAt(3, 2, 0, 1), 1)
    eq(C.opacityAt(0, 0, 0, 1), 1)
    eq(C.opacityAt(1, -1, 1, 0), 0)
    eq(C.opacityAt(0.5, 1, 1, 0), 0.5)

    local index, at, done = C.frameAt(0, 10, 3, false)
    eq(index, 1); eq(at, 0); falsy(done)
    local i2 = C.frameAt(0.1, 10, 3, false); eq(i2, 2)
    local i3 = C.frameAt(0.2, 10, 3, false); eq(i3, 3)
    local i4, _, d4 = C.frameAt(5, 10, 3, false); eq(i4, 3); truthy(d4)
    local loop = C.frameAt(0.35, 10, 3, true); eq(loop, 1)
    local one = C.frameAt(1, 24, 1, false); eq(one, 1)
    local clamped = C.frameAt(0, 0, 0, false); eq(clamped, 1)
end)

test("chobi: option normalization validates boundaries and callbacks", function()
    local img, err = C.normalizeImageOptions("art/story.png")
    truthy(img); eq(img.image, "art/story.png"); eq(img.opacity, 1); eq(img.zOrder, 10000)
    img, err = C.normalizeImageOptions({ image = "x.png", opacity = 9, fadeIn = -1, height = 0, zOrder = 0 / 0 })
    eq(img.opacity, 1); eq(img.fadeIn, 0); eq(img.height, 0.01); eq(img.zOrder, 10000)
    eq(C.normalizeImageOptions({}), nil)
    eq(C.normalizeImageOptions({ image = "x.png", onComplete = 3 }), nil)
    local okImg = C.normalizeImageOptions({ texture = "tex.png", seconds = 999 })
    eq(okImg.seconds, 300)

    local f = C.normalizeFadeOptions()
    eq(f.from, 0); eq(f.to, 1); eq(f.hold, true); eq(f.seconds, 0.5); eq(f.color.r, 0)
    local f2 = C.normalizeFadeOptions({ from = 1, to = 0, seconds = -5 })
    eq(f2.from, 1); eq(f2.to, 0); eq(f2.hold, false); eq(f2.seconds, 0)
    eq(C.normalizeFadeOptions(2).seconds, 2)
    eq(C.normalizeFadeOptions("x"), nil)

    local fl = C.normalizeFlashOptions({ color = "red", opacity = 3, seconds = 0 })
    eq(fl.color.r, 1); eq(fl.opacity, 1); eq(fl.seconds, 0.01)
    eq(C.normalizeFlashOptions(1).color.r, 1)

    eq(C.normalizeFlipbookOptions({}), nil)
    eq(C.normalizeFlipbookOptions({ frames = {} }), nil)
    eq(C.normalizeFlipbookOptions({ frames = { "a.png" }, fps = 0, loop = true }).fps, 1)
    eq(C.normalizeFlipbookOptions({ image = "a.png" }).seconds, 1 / 24)
    local loop = C.normalizeFlipbookOptions({ frames = { "a.png", "b.png" }, loop = true })
    eq(loop.seconds, 0); eq(loop.loop, true)
    local cut, cerr = C.normalizeCutInOptions({ image = "a.png", reason = "", collapse = false })
    truthy(cut); eq(cut.reason, "cutin"); eq(cut.collapse, false)
    eq(C.normalizeCutInOptions({ image = "a.png", onComplete = "x" }), nil)
    local sr = C.normalizeStaffRollOptions(nil)
    eq(sr.dataPath, "/Game/Bacchus/EventScript/StaffRoll/DA_StaffRoll.DA_StaffRoll")
    eq(C.normalizeStaffRollOptions(2), nil)
    local ls = C.normalizeLipSyncOptions({ movieName = "Mouth", reset = false })
    eq(ls.movieName, "Mouth"); eq(ls.reset, false)
    eq(C.normalizeLipSyncOptions({ movieName = "" }), nil)
    eq(C.normalizeLipSyncOptions("x"), nil)
end)

---------------------------------------------------------------------------------------------------
-- screen and CG layers
---------------------------------------------------------------------------------------------------

test("chobi: screenImage shows, fades, restores ActiveWidget, and completes once", function()
    withEngine(function(env, m, Mod)
        truthy(type(Mod.cutscene.screenImage) == "function")
        truthy(type(Mod.ui.screenImage) == "function")
        local done, interrupted = {}, {}
        local h = assert(Mod.cutscene.screenImage({
            image = "pic.png", opacity = 0.8, fadeIn = 0.1, fadeOut = 0.1, seconds = 0.3,
            onComplete = function(ok, reason) done[#done + 1] = { ok = ok, reason = reason } end,
            onInterrupt = function(reason) interrupted[#interrupted + 1] = reason end,
        }))
        truthy(h:isActive()); eq(h.kind, "image")
        local w = h.widget
        truthy(w:IsInViewport()); eq(w.Visibility, 4)
        eq(env.imageSub.ActiveWidget, w); eq(env.effectSub.ActiveWidget, w)
        eq(w.RenderOpacity, 0)
        eq(#env.calls.addViewport, 1)
        env.pump(1); truthy(w.RenderOpacity > 0 and w.RenderOpacity <= 0.8)
        env.pump(6)
        falsy(h:isActive()); falsy(w:IsInViewport()); truthy(w.removed)
        eq(env.imageSub.ActiveWidget, env.existingImage)
        eq(env.effectSub.ActiveWidget, env.existingEffect)
        eq(#done, 1); truthy(done[1].ok); eq(done[1].reason, nil)
        eq(#interrupted, 0)
        falsy(h:stop("again")); eq(#done, 1)
    end)
end)

test("chobi: screenImage explicit stop fires interrupt once and preserves a newer owner", function()
    withEngine(function(env, m, Mod)
        local done, interrupted = 0, {}
        local h = assert(Mod.ui.screenImage({ image = "pic.png", seconds = 5,
            onComplete = function() done = done + 1 end,
            onInterrupt = function(reason) interrupted[#interrupted + 1] = reason end }))
        local other = obj({ Name = "otherWidget" }, {})
        env.imageSub.ActiveWidget = other
        env.effectSub.ActiveWidget = other
        truthy(h:stop("manual"))
        eq(env.imageSub.ActiveWidget, other) -- conflicting owner is not overwritten
        eq(env.effectSub.ActiveWidget, other)
        falsy(h.widget:IsInViewport())
        eq(done, 1); eq(interrupted[1], "manual")
        falsy(h:stop("twice")); eq(done, 1); eq(#interrupted, 1)
    end)
end)

test("chobi: screenImage fails soft when the subsystem or texture is unavailable", function()
    withEngine(function(env, m, Mod)
        env.breakSubsystem = "/Script/Bacchus.BCS_ChobiScreenImageSubsystem"
        local h, err = Mod.ui.screenImage({ image = "pic.png" })
        eq(h, nil); truthy(err); eq(#env.calls.addViewport, 0)
        env.breakSubsystem = nil
        local h2, err2 = Mod.ui.screenImage({ image = "missing.png" })
        eq(h2, nil); T.contains(err2, "missing texture")
        local h3 = assert(Mod.ui.screenImage({ image = "/Game/Tex/GameTexture" }))
        truthy(h3.widget)
        truthy(h3:stop())
        m.enabled = false
        local h4, err4 = Mod.ui.screenImage({ image = "pic.png" })
        eq(h4, nil); eq(err4, "mod is disabled")
    end)
end)

test("chobi: fade animates and holds, restores the effect layer, and stops on disable", function()
    withEngine(function(env, m, Mod)
        local h = assert(Mod.ui.fade({ from = 0, to = 1, seconds = 0.1, color = "black" }))
        truthy(h:isActive()); eq(h.widget.RenderOpacity, 0); eq(env.effectSub.ActiveWidget, h.widget)
        env.pump(1); eq(h.widget.RenderOpacity, 0.5)
        env.pump(3); eq(h.widget.RenderOpacity, 1); truthy(h:isActive()) -- hold at black
        eq(h.widget.Visibility, 4); truthy(h.widget:IsInViewport())
        local ok = ownership.drain(m.cleanups)
        truthy(ok); falsy(h:isActive()); falsy(h.widget:IsInViewport())
        eq(env.effectSub.ActiveWidget, env.existingEffect)
        m.enabled = true
        local auto = assert(Mod.ui.fade({ from = 1, to = 0, seconds = 0.1, hold = false }))
        env.pump(4); falsy(auto:isActive()); falsy(auto.widget:IsInViewport())
        env.breakSubsystem = "/Script/Bacchus.BCS_ChobiScreenFadeSubsystem"
        local none, err = Mod.ui.fade({ seconds = 0.1 })
        eq(none, nil); T.contains(err, "BCS_ChobiScreenFadeSubsystem")
    end)
end)

test("chobi: nested overlays restore in either order without leaving a stale ActiveWidget", function()
    withEngine(function(env, m, Mod)
        local fade = assert(Mod.cutscene.fade({ seconds = 1 }))
        local flash = assert(Mod.cutscene.flash({ seconds = 1 }))
        eq(env.effectSub.ActiveWidget, flash.widget)
        truthy(fade:stop("first")) -- older layer stops while newer one is still active
        eq(env.effectSub.ActiveWidget, flash.widget)
        truthy(flash:stop("second"))
        eq(env.effectSub.ActiveWidget, env.existingEffect)

        local fade2 = assert(Mod.cutscene.fade({ seconds = 1 }))
        local flash2 = assert(Mod.cutscene.flash({ seconds = 1 }))
        truthy(flash2:stop("newer"))
        eq(env.effectSub.ActiveWidget, fade2.widget) -- still-active older layer is restored
        truthy(fade2:stop("older"))
        eq(env.effectSub.ActiveWidget, env.existingEffect)

        local img = assert(Mod.cutscene.screenImage({ image = "a.png", seconds = 0.1 }))
        local fade3 = assert(Mod.cutscene.fade({ seconds = 1 }))
        env.pump(3) -- image finishes while the fade is still active
        falsy(img:isActive()); truthy(fade3:isActive())
        eq(env.imageSub.ActiveWidget, env.existingImage)
        eq(env.effectSub.ActiveWidget, fade3.widget)
        truthy(fade3:stop("done"))
        eq(env.effectSub.ActiveWidget, env.existingEffect) -- skips the finished image widget
    end)
end)

test("chobi: flash peaks then auto-dismisses and restores the effect layer", function()
    withEngine(function(env, m, Mod)
        local done = 0
        local h = assert(Mod.ui.flash({ color = "#ffffff", opacity = 0.6, seconds = 0.1,
            onComplete = function(ok) if ok then done = done + 1 end end }))
        eq(h.widget.RenderOpacity, 0.6)
        eq(h.image.color.R, 1); eq(h.image.color.A, 1)
        env.pump(1); truthy(h.widget.RenderOpacity < 0.6)
        env.pump(3); falsy(h:isActive()); eq(done, 1)
        eq(env.effectSub.ActiveWidget, env.existingEffect)
        truthy(h.widget.removed)
        env.breakSubsystem = "/Script/Bacchus.BCS_ChobiScreenFlashSubsystem"
        local none, err = Mod.ui.flash({ seconds = 0.1 })
        eq(none, nil); T.contains(err, "BCS_ChobiScreenFlashSubsystem")
    end)
end)

test("chobi: flipbook handles one, two and three frames, loops, and stops cleanly", function()
    withEngine(function(env, m, Mod)
        local one = assert(Mod.ui.flipbook({ frames = { "a.png" }, fps = 20 }))
        eq(one.image.texture, env.textures["a.png"])
        env.pump(3); falsy(one:isActive()); truthy(one.widget.removed)
        eq(env.flipSub.ActiveWidget, nil)

        local two = assert(Mod.ui.flipbook({ frames = { "a.png", "b.png" }, fps = 20 }))
        eq(two.image.texture, env.textures["a.png"])
        env.pump(1); eq(two.image.texture, env.textures["b.png"])
        env.pump(3); falsy(two:isActive())

        local three = assert(Mod.ui.flipbook({ frames = { "a.png", "b.png", "c.png" }, fps = 20, seconds = 0.1 }))
        env.pump(1); eq(three.image.texture, env.textures["b.png"])
        env.pump(1); eq(three.image.texture, env.textures["c.png"])
        env.pump(2); falsy(three:isActive())
        eq(env.flipSub.ActiveWidget, nil)

        local loop = assert(Mod.ui.flipbook({ frames = { "a.png", "b.png" }, fps = 20, loop = true }))
        env.pump(1); eq(loop.image.texture, env.textures["b.png"])
        env.pump(1); eq(loop.image.texture, env.textures["a.png"])
        truthy(loop:isActive())
        truthy(loop:stop("done")); falsy(loop.widget:IsInViewport())
        eq(env.flipSub.ActiveWidget, nil)

        local aliasOne = assert(Mod.cutscene.flipbook({ frames = { "a.png" }, fps = 20 }))
        eq(aliasOne.image.texture, env.textures["a.png"])
        truthy(aliasOne:stop("alias"))
        falsy(aliasOne:isActive())

        local none, err = Mod.ui.flipbook({ frames = {} })
        eq(none, nil); truthy(err)
        env.breakSubsystem = "/Script/Bacchus.BCS_ChobiFullscreenFlipbookSubsystem"
        local missing, merr = Mod.ui.flipbook({ image = "a.png" })
        eq(missing, nil); T.contains(merr, "BCS_ChobiFullscreenFlipbookSubsystem")
    end)
end)

test("chobi: staffRoll wraps the native credits widget and restores ActiveWidget", function()
    withEngine(function(env, m, Mod)
        env.staffSub.ActiveWidget = env.existingImage
        local h = assert(Mod.ui.staffRoll())
        truthy(h.widget.isStaffWidget); eq(h.widget.RollData, env.assets["/Game/Bacchus/EventScript/StaffRoll/DA_StaffRoll.DA_StaffRoll"])
        truthy(h.widget:IsInViewport()); eq(h.widget.Visibility, 4); eq(env.staffSub.ActiveWidget, h.widget)
        truthy(h:stop("manual")); eq(env.staffSub.ActiveWidget, env.existingImage); falsy(h.widget:IsInViewport())

        local custom = assert(Mod.ui.staffRoll({ data = "/Game/Staff/Custom", seconds = 0.1 }))
        eq(custom.widget.RollData, env.assets["/Game/Staff/Custom"])
        env.pump(2); falsy(custom:isActive()); eq(env.staffSub.ActiveWidget, env.existingImage)
        eq(Mod.ui.staffRoll({ data = "/Game/Missing" }), nil)
        local aliasRoll = assert(Mod.cutscene.staffRoll({ data = "/Game/Staff/Custom", seconds = 0.1 }))
        eq(aliasRoll.widget.RollData, env.assets["/Game/Staff/Custom"])
        truthy(aliasRoll:stop("alias"))
        env.breakSubsystem = "/Script/Bacchus.BCS_ChobiStaffRollSubsystem"
        local none, err = Mod.ui.staffRoll()
        eq(none, nil); T.contains(err, "BCS_ChobiStaffRollSubsystem")
    end)
end)

---------------------------------------------------------------------------------------------------
-- cut-ins
---------------------------------------------------------------------------------------------------

test("chobi: cutIn requests the native fade, plays, collapses and completes once", function()
    withEngine(function(env, m, Mod)
        local done, interrupted = 0, {}
        local h = assert(Mod.cutscene.cutIn({ frames = { "a.png", "b.png" }, fps = 20, seconds = 0.2,
            reason = "h05", onComplete = function(ok) if ok then done = done + 1 end end,
            onInterrupt = function(r) interrupted[#interrupted + 1] = r end }))
        eq(#env.calls.requestFade, 1); eq(env.calls.requestFade[1].ctx, env.pc); eq(env.calls.requestFade[1].reason, "h05")
        truthy(h.widget:IsInViewport()); eq(env.flipSub.ActiveWidget, h.widget)
        env.pump(1); eq(h.image.texture, env.textures["b.png"])
        env.pump(4)
        falsy(h:isActive()); eq(done, 1); eq(#interrupted, 0)
        truthy(h.widget.removed); eq(env.flipSub.ActiveWidget, nil)
        eq(#env.calls.collapse, 1); eq(env.calls.collapse[1].widget, h.widget)
        falsy(h:stop("again")); eq(#env.calls.collapse, 1)
    end)
end)

test("chobi: cutIn stop and disable restore state; conflicting widget owner is preserved", function()
    withEngine(function(env, m, Mod)
        local interrupted = {}
        local h = assert(Mod.cutscene.cutIn({ image = "a.png", seconds = 1, collapse = false,
            onInterrupt = function(r) interrupted[#interrupted + 1] = r end }))
        local other = obj({ Name = "other" }, {})
        env.flipSub.ActiveWidget = other
        truthy(h:stop("stop"))
        eq(#env.calls.collapse, 0) -- collapse=false leaves widget handling to the caller
        eq(env.flipSub.ActiveWidget, other)
        falsy(h.widget:IsInViewport()); eq(interrupted[1], "stop")

        local h2 = assert(Mod.cutscene.playFamTrickCutIn({ image = "a.png", seconds = 2 }))
        m.enabled = false
        truthy(ownership.drain(m.cleanups))
        falsy(h2:isActive()); falsy(h2.widget:IsInViewport()); eq(env.flipSub.ActiveWidget, other)
        m.enabled = true
        env.breakSubsystem = "/Script/Bacchus.BCS_TrickMovieFadeSubsystem"
        local none, err = Mod.cutscene.cutIn({ image = "a.png" })
        eq(none, nil); T.contains(err, "BCS_TrickMovieFadeSubsystem")
    end)
end)

test("chobi: cutIn wraps the native PlayFamTrickCutIn command and fails soft without ChobiScript", function()
    withEngine(function(env, m, Mod)
        local tableValue = { Row = "CutIn" }
        local h = assert(Mod.cutscene.cutIn({ image = "a.png", table = tableValue, seconds = 0.1 }))
        truthy(h.native.command); eq(h.native.command.Table, tableValue)
        truthy(h.native.asset); eq(#h.native.asset.Commands, 1); eq(h.native.asset.Commands[1], h.native.command)
        eq(env.calls.scriptStart.asset, h.native.asset); eq(env.calls.scriptStart.ctx, h.native.context)
        eq(env.calls.contextInit.ctx, env.pc)
        truthy(h:stop())

        env.rejectScriptStart = true
        local none, err = Mod.cutscene.cutIn({ image = "a.png", table = tableValue })
        eq(none, nil); truthy(err)
        env.rejectScriptStart = nil
        env.breakSubsystem = "/Script/Bacchus.BCS_TrickMovieFadeSubsystem"
        env.classes["/Script/ChobiScript.CBS_ScriptAsset"] = nil
        local none2, err2 = Mod.cutscene.cutIn({ image = "a.png", table = tableValue })
        eq(none2, nil); truthy(err2)
    end)
end)

test("chobi: collapseWhenBlack uses the active cut-in widget and fails soft", function()
    withEngine(function(env, m, Mod)
        local h = assert(Mod.cutscene.cutIn({ image = "a.png", seconds = 2 }))
        truthy(Mod.cutscene.collapseWhenBlack())
        eq(#env.calls.collapse, 1); eq(env.calls.collapse[1].widget, h.widget)
        truthy(h:stop("manual"))
        local none, err = Mod.cutscene.collapseWhenBlack()
        eq(none, nil); truthy(err)
        env.breakSubsystem = "/Script/Bacchus.BCS_TrickMovieFadeSubsystem"
        local none2, err2 = Mod.cutscene.collapseWhenBlack(obj({}, {}))
        eq(none2, nil); T.contains(err2, "BCS_TrickMovieFadeSubsystem")
    end)
end)

---------------------------------------------------------------------------------------------------
-- lip-sync
---------------------------------------------------------------------------------------------------

test("chobi: lipSync updates and restores component fields and state", function()
    withEngine(function(env, m, Mod)
        local h = assert(Mod.dialogue.lipSync({ mouthTable = "/Game/Mouth/MouthTable", movieName = "Mouth",
            material = env.matB, reset = true }))
        eq(env.component.MouthTable, env.mouthB)
        eq(env.component.MovieComponentName, "Mouth")
        eq(env.component.targetMaterial, env.matB)
        eq(#env.calls.reset, 1)
        local st = assert(Mod.dialogue.lipSyncState())
        eq(st.movieName, "Mouth"); eq(st.mouthTable, env.mouthB); eq(st.clips, 3); eq(st.material, env.matB)
        eq(env.matB.scalars.MouthVisible, nil) -- idle before driving the mouth
        truthy(h:speak(0.1, 0.85))
        eq(env.matB.scalars.MouthVisible, 0.85)
        truthy(h:speak(0.2, 2)) -- level is clamped to 1
        eq(env.matB.scalars.MouthVisible, 1)
        env.pump(5)
        eq(env.matB.scalars.MouthVisible, 0) -- auto-closes after the requested duration
        truthy(h:setMouth(0.4)); eq(env.matB.scalars.MouthVisible, 0.4)
        truthy(h:setMouth(0)); eq(env.matB.scalars.MouthVisible, 0)
        truthy(h:speak(5, 0.7)); eq(env.matB.scalars.MouthVisible, 0.7)
        truthy(h:reset()); eq(#env.calls.reset, 2); eq(env.matB.scalars.MouthVisible, 0)
        truthy(h:update({ mouthTable = env.mouthA, movieName = "PlaneMovie", material = env.matA }))
        eq(env.component.MouthTable, env.mouthA); eq(env.component.MovieComponentName, "PlaneMovie")
        truthy(h:speak(5, 0.6)); eq(env.matA.scalars.MouthVisible, 0.6)
        truthy(h:stop("manual"))
        eq(env.component.MouthTable, env.mouthA) -- original previous value restored
        eq(env.component.MovieComponentName, "PlaneMovie")
        eq(env.component.targetMaterial, env.matA) -- previous material restored
        eq(env.matA.scalars.MouthVisible, 0) -- stop closes any driven mouth
        falsy(h:isActive()); truthy(h:isActive() == false)
        eq(Mod.dialogue.lipSyncState().clips, 2)
        local dead, derr = h:speak(1)
        falsy(dead); truthy(derr)
    end)
end)

test("chobi: lipSync preserves another owner's field change, supersedes old handles, and cleans up on disable", function()
    withEngine(function(env, m, Mod)
        local first = assert(Mod.dialogue.lipSync({ movieName = "First" }))
        local second = assert(Mod.dialogue.lipSync({ movieName = "Second" }))
        -- starting a new lipSync supersedes the first and restores its previous movie name
        falsy(first:isActive()); truthy(second:isActive())
        eq(env.component.MovieComponentName, "Second")
        local thirdOwner = obj({ Name = "Third" }, {})
        env.component.MouthTable = thirdOwner
        env.component.MovieComponentName = "Third"
        truthy(second:stop("manual"))
        eq(env.component.MouthTable, thirdOwner) -- not ours, preserved
        eq(env.component.MovieComponentName, "Third")

        m.enabled = false
        local ok = ownership.drain(m.cleanups)
        truthy(ok)
        m.enabled = true
        -- a lipSync after the component changes still resets to the captured previous values
        local fresh = assert(Mod.dialogue.lipSync({ movieName = "Fresh", seconds = 0.1 }))
        env.pump(3); falsy(fresh:isActive()); eq(Mod.dialogue.stopLipSync(), false)
    end)
end)

test("chobi: lipSync fails soft for missing component, bad options, and reset failure", function()
    withEngine(function(env, m, Mod)
        env.list.BCS_FamLipSyncComponent = {}
        env.list.BCS_Drinker_Bartender = {}
        env.first.BCS_FamLipSyncComponent = nil
        local none, err = Mod.dialogue.lipSync()
        eq(none, nil); T.contains(err, "BCS_FamLipSyncComponent")
        env.list.BCS_FamLipSyncComponent = { env.component }
        eq(Mod.dialogue.lipSync("x"), nil)
        env.failReset = true
        local h, rerr = Mod.dialogue.lipSync({ movieName = "Mouth", material = env.matB })
        eq(h, nil); T.contains(rerr, "ResetLipSync")
        eq(env.component.MovieComponentName, "PlaneMovie") -- rolled back
        eq(env.component.targetMaterial, env.matA) -- material rolled back
    end)
end)

---------------------------------------------------------------------------------------------------
-- voice effects
---------------------------------------------------------------------------------------------------

local function secondFacade(env, A, id)
    local B = {
        id = id or "ChobiTestB", audio = {}, cutscene = {}, ui = {}, dialogue = {},
        log = A.log, find = A.find, assets = A.assets, timer = A.timer,
    }
    local mB = { id = id or "ChobiTestB", enabled = true, cleanups = {} }
    C.forMod(mB, {}, B)
    return B, mB
end

local function makeVoiceSub(native, address)
    local w = obj({
        LoadedSubmixes = array({}),
    }, {
        GetAddress = function(self) return address end,
        GetVoiceEffect = function(self) return native.current end,
        GetRegisteredVoiceCount = function(self) return 0 end,
        SetVoiceEffect = function(self, profile, fade)
            native.calls = (native.calls or 0) + 1
            if native.failSet then error("set rejected") end
            if native.accept == nil or native.accept[profile] then native.current = profile end
        end,
        ClearVoiceEffectOverride = function(self, fade)
            native.clearCalls = (native.clearCalls or 0) + 1
            if native.failClear then error("clear rejected") end
            if not native.ignoreClear then native.current = nil end
        end,
    })
    return w
end

test("chobi: voiceEffect distinct mods restore out of order and on disable", function()
    withEngine(function(env, mA, A)
        local B, mB = secondFacade(env, A, "voice-B")
        local sub = env.voiceSub
        eq(sub.current, nil)
        local a = assert(A.audio.voiceEffect("Abyss", { fade = 0.2 }))
        local b = assert(B.audio.voiceEffect("Other", { fade = 0.3 }))
        eq(sub.current, "Other")
        truthy(a:restore())
        eq(sub.current, "Other") -- newer owner survives older restore
        truthy(b:isActive()); falsy(a:isActive())
        mB.enabled = false
        truthy(ownership.drain(mB.cleanups))
        eq(sub.current, nil) -- restored A must not come back
        falsy(b:isActive())

        mB.enabled = true
        -- Reverse order: newer stops first restores older, then older restores baseline.
        local a2 = assert(A.audio.voiceEffect("Abyss"))
        local b2 = assert(B.audio.voiceEffect("Other"))
        truthy(b2:stop("manual"))
        eq(sub.current, "Abyss")
        truthy(a2:stop("manual"))
        eq(sub.current, nil)

        -- Reverse disable order across two mods.
        local a3 = assert(A.audio.voiceEffect("Abyss"))
        local b3 = assert(B.audio.voiceEffect("Other"))
        mA.enabled = false
        truthy(ownership.drain(mA.cleanups))
        eq(sub.current, "Other")
        falsy(a3:isActive()); truthy(b3:isActive())
        mB.enabled = false
        truthy(ownership.drain(mB.cleanups))
        eq(sub.current, nil)
    end)
end)

test("chobi: voiceEffect same profile owners and multiple layers", function()
    withEngine(function(env, mA, A)
        local B, mB = secondFacade(env, A, "voice-B")
        local sub = env.voiceSub
        local a = assert(A.audio.voiceEffect("Abyss"))
        local b = assert(B.audio.voiceEffect("Abyss"))
        eq(sub.current, "Abyss")
        truthy(a:stop("manual"))
        eq(sub.current, "Abyss") -- B still owns the identical profile name
        truthy(b:isActive()); falsy(a:isActive())
        truthy(b:stop("manual"))
        eq(sub.current, nil)

        -- Same mod, same profile, two handles.
        local a1 = assert(A.audio.voiceEffect("Abyss"))
        local a2 = assert(A.audio.voiceEffect("Abyss"))
        truthy(a1:stop("manual")); eq(sub.current, "Abyss")
        truthy(a2:stop("manual")); eq(sub.current, nil)

        -- Three layered owners removed middle, top, bottom.
        local h1 = assert(A.audio.voiceEffect("Abyss"))
        local h2 = assert(B.audio.voiceEffect("Other"))
        local h3 = assert(A.audio.voiceEffect("Abyss"))
        eq(sub.current, "Abyss")
        truthy(h2:stop("manual")); eq(sub.current, "Abyss")
        truthy(h3:stop("manual")); eq(sub.current, "Abyss")
        truthy(h1:isActive())
        truthy(h1:stop("manual")); eq(sub.current, nil)

        -- Three owners removed top to bottom.
        local g1 = assert(A.audio.voiceEffect("Abyss"))
        local g2 = assert(B.audio.voiceEffect("Other"))
        local g3 = assert(A.audio.voiceEffect("Third"))
        truthy(g3:stop("manual")); eq(sub.current, "Other")
        truthy(g2:stop("manual")); eq(sub.current, "Abyss")
        truthy(g1:stop("manual")); eq(sub.current, nil)
    end)
end)

test("chobi: voiceEffect baseline profile, external changes, and errors", function()
    withEngine(function(env, mA, A)
        local B, mB = secondFacade(env, A, "voice-B")
        local sub = env.voiceSub
        sub.current = "Old"
        local a = assert(A.audio.voiceEffect("Abyss"))
        eq(sub.current, "Abyss")
        local b = assert(B.audio.voiceEffect("Other"))
        truthy(a:stop("manual")); eq(sub.current, "Other")
        truthy(b:stop("manual"))
        eq(sub.current, "Old") -- baseline profile is restored, not cleared

        -- Same profiles over a baseline profile.
        local c = assert(A.audio.voiceEffect("Abyss"))
        local d = assert(B.audio.voiceEffect("Abyss"))
        truthy(c:stop("manual")); eq(sub.current, "Abyss")
        truthy(d:stop("manual")); eq(sub.current, "Old")

        -- External change is preserved when managed owners stop.
        local e = assert(A.audio.voiceEffect("Abyss"))
        local f = assert(B.audio.voiceEffect("Other"))
        sub.current = "External"
        truthy(f:stop("manual")); eq(sub.current, "External")
        truthy(e:stop("manual")); eq(sub.current, "External")

        -- External change that matches an older profile also survives.
        local g = assert(A.audio.voiceEffect("Abyss"))
        local h = assert(B.audio.voiceEffect("Other"))
        sub.current = "Abyss"
        truthy(h:stop("manual")); eq(sub.current, "Abyss")
        truthy(g:stop("manual")); eq(sub.current, "Abyss")

        -- Acquisition over an external change captures the new baseline.
        sub.current = "Old"
        local i = assert(A.audio.voiceEffect("Abyss"))
        sub.current = "External"
        local j = assert(B.audio.voiceEffect("Other"))
        truthy(j:stop("manual")); eq(sub.current, "External")
        truthy(i:stop("manual")); eq(sub.current, "External")
    end)
end)

test("chobi: voiceEffect subsystem replacement and native wrapper identity", function()
    withEngine(function(env, mA, A)
        local B, mB = secondFacade(env, A, "voice-B")
        local path = "/Script/Bacchus.BCS_VoiceEffectSubsystem"
        local nativeOld = { current = nil }
        local oldSub = makeVoiceSub(nativeOld, "0x100")
        env.giSubs[path] = oldSub
        local a = assert(A.audio.voiceEffect("Abyss"))
        eq(nativeOld.current, "Abyss")

        local nativeNew = { current = "Replacement" }
        local newSub = makeVoiceSub(nativeNew, "0x200")
        env.giSubs[path] = newSub
        local b = assert(B.audio.voiceEffect("Other"))
        eq(nativeNew.current, "Other"); eq(nativeOld.current, "Abyss")
        truthy(a:stop("manual"))
        eq(nativeOld.current, nil); eq(nativeNew.current, "Other") -- replacement untouched
        truthy(b:stop("manual")); eq(nativeNew.current, "Replacement")

        -- Two distinct Lua wrappers with the same native address share ownership.
        local nativeSame = { current = nil }
        local w1 = makeVoiceSub(nativeSame, "0x300")
        local w2 = makeVoiceSub(nativeSame, "0x300")
        env.giSubs[path] = w1
        local c = assert(A.audio.voiceEffect("Abyss"))
        env.giSubs[path] = w2
        local d = assert(B.audio.voiceEffect("Other"))
        eq(nativeSame.current, "Other")
        truthy(c:stop("manual")); eq(nativeSame.current, "Other")
        truthy(d:stop("manual")); eq(nativeSame.current, nil)

        -- Stale invalid wrapper with the same address is never merged with a new object.
        local nativeStale = { current = "StaleBase" }
        local stale = makeVoiceSub(nativeStale, "0x400")
        env.giSubs[path] = stale
        local e = assert(A.audio.voiceEffect("Abyss"))
        stale.__valid = false
        local nativeFresh = { current = "FreshBase" }
        local fresh = makeVoiceSub(nativeFresh, "0x400")
        env.giSubs[path] = fresh
        local f = assert(B.audio.voiceEffect("Other"))
        truthy(e:stop("manual"))
        eq(nativeStale.current, "Abyss"); eq(nativeFresh.current, "Other")
        truthy(f:stop("manual")); eq(nativeFresh.current, "FreshBase")

        -- Replacement remains isolated even with identical profile names.
        local nOld = { current = nil }
        local nNew = { current = nil }
        env.giSubs[path] = makeVoiceSub(nOld, "0x500")
        local g = assert(A.audio.voiceEffect("Abyss"))
        env.giSubs[path] = makeVoiceSub(nNew, "0x600")
        local h = assert(B.audio.voiceEffect("Abyss"))
        truthy(g:stop("manual")); eq(nOld.current, nil); eq(nNew.current, "Abyss")
        truthy(h:stop("manual")); eq(nNew.current, nil)
    end)
end)

test("chobi: voiceEffect errors fail soft and retire uncertain ownership", function()
    withEngine(function(env, mA, A)
        local B, mB = secondFacade(env, A, "voice-B")
        local sub = env.voiceSub
        local originalGet = sub.GetVoiceEffect
        sub.GetVoiceEffect = function(self)
            if env.voiceGetFail then error("get rejected") end
            return originalGet(self)
        end
        local failGet = sub.GetVoiceEffect

        env.voiceGetFail = true
        eq(select("#", A.audio.voiceEffect("Abyss")), 2)
        local none, err = A.audio.voiceEffect("Abyss")
        eq(none, nil); T.contains(err, "before applying")
        eq(#env.calls.setVoice, 0)
        env.voiceGetFail = false

        -- A setter that throws after changing the profile is rolled back.
        local originalSet = sub.SetVoiceEffect
        local count = 0
        sub.SetVoiceEffect = function(self, profile, fade)
            count = count + 1
            if env.mutateThenThrow and count == 1 then
                env.calls.setVoice[#env.calls.setVoice + 1] = { profile = profile, fade = fade }
                self.current = profile
                error("set threw after mutating")
            end
            return originalSet(self, profile, fade)
        end
        env.mutateThenThrow = true
        local h, herr = A.audio.voiceEffect("Abyss")
        eq(h, nil); T.contains(tostring(herr), "SetVoiceEffect failed")
        eq(sub.current, nil)
        env.mutateThenThrow = false

        -- Post-set read failure publishes no handle and leaves no stale baseline.
        local getCount = 0
        sub.GetVoiceEffect = function(self)
            getCount = getCount + 1
            if env.readFailAfterSet and getCount > 1 then error("read rejected") end
            return originalGet(self)
        end
        env.readFailAfterSet = true
        local rh, rerr = A.audio.voiceEffect("Abyss")
        eq(rh, nil); T.contains(tostring(rerr), "could not read")
        env.readFailAfterSet = false
        sub.GetVoiceEffect = failGet
        sub.SetVoiceEffect = originalSet
        eq(sub.current, "Abyss") -- unreadable tentative state is left untouched and retired

        -- A failing lower-owner restoration is reported and does not leave a stale chain.
        sub.current = "Old"
        local a = assert(A.audio.voiceEffect("Abyss"))
        local b = assert(B.audio.voiceEffect("Other"))
        env.acceptProfiles["Abyss"] = false
        local ok, detail = b:stop("manual")
        falsy(ok); T.contains(tostring(detail), "restore did not take effect")
        eq(sub.current, "Other")
        truthy(a:stop("manual"))
        eq(sub.current, "Other") -- uncertain state is not overwritten by the retired chain
        env.acceptProfiles["Abyss"] = true

        -- A read failure during top-owner cleanup reports failure and retires the chain.
        sub.current = nil
        local c = assert(A.audio.voiceEffect("Abyss"))
        env.voiceGetFail = true
        local cok, cdetail = c:stop("manual")
        falsy(cok); T.contains(tostring(cdetail), "could not read")
        env.voiceGetFail = false

        -- A new acquisition after a failed epoch starts from freshly observed baseline.
        sub.current = "NewBase"
        local d = assert(A.audio.voiceEffect("Abyss"))
        truthy(d:stop("manual"))
        eq(sub.current, "NewBase")
    end)
end)

test("chobi: voiceEffect explicit clear is a barrier and a failed clear preserves owners", function()
    withEngine(function(env, mA, A)
        local B, mB = secondFacade(env, A, "voice-B")
        local sub = env.voiceSub
        local a = assert(A.audio.voiceEffect("Abyss"))
        local b = assert(B.audio.voiceEffect("Other"))
        local cleared, state = A.audio.clearVoiceEffect(0.2)
        truthy(cleared); eq(state.before, "Other"); eq(state.current, nil)
        eq(sub.current, nil)
        falsy(a:isActive()); falsy(b:isActive())
        truthy(a:stop("manual")); eq(sub.current, nil)
        truthy(b:stop("manual")); eq(sub.current, nil)

        -- Failed clear leaves the profile unchanged, so existing owners still restore.
        sub.current = nil
        local c = assert(A.audio.voiceEffect("Abyss"))
        local d = assert(B.audio.voiceEffect("Other"))
        env.failVoiceClear = true
        local ok, err = A.audio.clearVoiceEffect(0.2)
        falsy(ok); T.contains(tostring(err), "ClearVoiceEffectOverride failed")
        env.failVoiceClear = false
        eq(sub.current, "Other")
        truthy(d:stop("manual")); eq(sub.current, "Abyss") -- failed clear kept c's ownership
        truthy(c:stop("manual")); eq(sub.current, nil)
    end)
end)

test("chobi: voiceEffect handles reentrant native callbacks during mutation", function()
    withEngine(function(env, mA, A)
        local B, mB = secondFacade(env, A, "voice-B")
        local sub = env.voiceSub
        local b = assert(B.audio.voiceEffect("Other"))
        local originalSet = sub.SetVoiceEffect
        local armed = true
        sub.SetVoiceEffect = function(self, profile, fade)
            local r = originalSet(self, profile, fade)
            if armed and profile == "Abyss" then
                armed = false
                truthy(b:stop("reentrant")) -- covered release is queued during mutation
                local nested, nerr = B.audio.voiceEffect("Nested")
                eq(nested, nil); T.contains(tostring(nerr), "already in progress")
            end
            return r
        end
        local a = assert(A.audio.voiceEffect("Abyss"))
        eq(sub.current, "Abyss")
        truthy(a:stop("manual")); eq(sub.current, nil)
        -- A release queued during mutation settles without resurrecting the covered owner.
        local c = assert(B.audio.voiceEffect("Other"))
        local d = assert(A.audio.voiceEffect("Abyss"))
        truthy(c:stop("manual")); eq(sub.current, "Abyss")
        truthy(d:stop("manual")); eq(sub.current, nil)
        sub.SetVoiceEffect = originalSet
    end)
end)

test("chobi: voiceEffectState observes external takeover and retires stale ownership", function()
    withEngine(function(env, mA, A)
        local h = assert(A.audio.voiceEffect("Abyss"))
        env.voiceSub.current = "Other"
        eq(A.audio.voiceEffectState().current, "Other")
        env.voiceSub.current = "Abyss"
        truthy(h:restore())
        eq(env.voiceSub.current, "Abyss") -- externally restored value survives after observation

        -- A never-observed same-value write cannot be distinguished from ownership.
        local sub = env.voiceSub
        sub.current = nil
        local h2 = assert(A.audio.voiceEffect("Abyss"))
        sub.current = "Abyss"
        truthy(h2:restore())
        eq(sub.current, nil)
        eq(A.audio.voiceEffectState().current, nil)
    end)
end)

test("chobi: voiceEffectState observes takeover through same-address wrappers", function()
    withEngine(function(env, mA, A)
        local path = "/Script/Bacchus.BCS_VoiceEffectSubsystem"
        local native = { current = nil }
        local w1 = makeVoiceSub(native, "0x900")
        local w2 = makeVoiceSub(native, "0x900")
        env.giSubs[path] = w1
        local h = assert(A.audio.voiceEffect("Abyss"))
        env.giSubs[path] = w2
        native.current = "Other"
        eq(A.audio.voiceEffectState().current, "Other")
        native.current = "Abyss"
        truthy(h:restore())
        eq(native.current, "Abyss")

        -- State read during a native mutation must not retire the active chain.
        native.current = nil
        local originalSet = w2.SetVoiceEffect
        local checked = false
        w2.SetVoiceEffect = function(self, profile, fade)
            local r = originalSet(self, profile, fade)
            if not checked and profile == "Abyss" then
                checked = true
                local mid = assert(A.audio.voiceEffectState())
                eq(mid.current, "Abyss")
            end
            return r
        end
        local h2 = assert(A.audio.voiceEffect("Abyss"))
        truthy(h2:restore())
        eq(native.current, nil)
    end)
end)

test("chobi: voiceEffect sets, reports state, restores previous profile, and clears", function()
    withEngine(function(env, m, Mod)
        local st = assert(Mod.audio.voiceEffectState())
        eq(st.current, nil); eq(st.registered, 0); eq(st.loadedSubmixes, 0)
        local h = assert(Mod.audio.voiceEffect("Abyss", 0.2))
        eq(env.voiceSub.current, "Abyss"); truthy(h:isActive())
        eq(Mod.audio.voiceEffectState().current, "Abyss")
        eq(env.calls.setVoice[1].profile, "Abyss"); eq(env.calls.setVoice[1].fade, 0.2)
        truthy(h:restore())
        eq(env.voiceSub.current, nil); falsy(h:isActive()); eq(#env.calls.clearVoice, 1)

        env.voiceSub.current = "Old"
        local h2 = assert(Mod.audio.voiceEffect("Abyss", { fade = 0.05 }))
        truthy(h2:stop("manual"))
        eq(env.voiceSub.current, "Old") -- previous profile is restored, not cleared
        eq(env.calls.setVoice[#env.calls.setVoice].profile, "Old")

        env.voiceSub.current = "Old"
        truthy(Mod.audio.clearVoiceEffect(0.3))
        eq(env.voiceSub.current, nil)

        env.voiceSub.current = "Old"
        local h3 = assert(Mod.audio.voiceEffect("Abyss"))
        m.enabled = false
        truthy(ownership.drain(m.cleanups))
        eq(env.voiceSub.current, "Old"); falsy(h3:isActive())
    end)
end)

test("chobi: voiceEffect preserves a newer owner, rejects missing profiles, and reports cleanup failure", function()
    withEngine(function(env, m, Mod)
        local h = assert(Mod.audio.voiceEffect("Abyss"))
        env.voiceSub.current = "Other"
        truthy(h:stop("manual"))
        eq(env.voiceSub.current, "Other") -- conflicting owner preserved
        eq(#env.calls.clearVoice, 0)

        local none, err = Mod.audio.voiceEffect("Missing")
        eq(none, nil); T.contains(err, "Missing")
        eq(Mod.audio.voiceEffect(""), nil)
        eq(Mod.audio.voiceEffect(42), nil)

        env.voiceSub.current = nil
        local h2 = assert(Mod.audio.voiceEffect("Abyss"))
        env.ignoreVoiceClear = true
        local ok, detail = h2:stop("manual")
        falsy(ok); T.contains(tostring(detail), "did not clear")
        falsy(h2:isActive())

        env.breakSubsystem = "/Script/Bacchus.BCS_VoiceEffectSubsystem"
        local none2, verr = Mod.audio.voiceEffect("Abyss")
        eq(none2, nil); T.contains(verr, "BCS_VoiceEffectSubsystem")
        local state, serr = Mod.audio.voiceEffectState()
        eq(state, nil); T.contains(serr, "BCS_VoiceEffectSubsystem")
    end)
end)

test("chobi: stopAll stops owned layers and cut-ins but leaves lip-sync and voice handles alone", function()
    withEngine(function(env, m, Mod)
        local img = assert(Mod.cutscene.screenImage({ image = "a.png", seconds = 5 }))
        local fade = assert(Mod.cutscene.fade({ seconds = 5 }))
        local cut = assert(Mod.cutscene.cutIn({ image = "a.png", seconds = 5 }))
        local lip = assert(Mod.dialogue.lipSync({ movieName = "Mouth" }))
        local voice = assert(Mod.audio.voiceEffect("Abyss"))
        eq(Mod.cutscene.stopAll("batch"), 3)
        falsy(img:isActive()); falsy(fade:isActive()); falsy(cut:isActive())
        truthy(lip:isActive()); truthy(voice:isActive())
        eq(env.imageSub.ActiveWidget, env.existingImage)
        eq(env.effectSub.ActiveWidget, env.existingEffect)
        truthy(lip:stop("manual")); truthy(voice:stop("manual"))
        eq(Mod.cutscene.stopAll(), 0)
    end)
end)
