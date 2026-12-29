local ownership = require("core.ownership")
local worldMod = require("api.world")
local test, eq = T.test, T.eq

local function withGlobals(values, fn)
    local saved, touched = {}, {}
    for key, value in pairs(values) do
        saved[key] = rawget(_G, key)
        touched[key] = true
        rawset(_G, key, value)
    end
    local ok, err = xpcall(fn, debug.traceback)
    for key in pairs(touched) do rawset(_G, key, saved[key]) end
    if not ok then error(err, 0) end
end

local nextAddr = 100

local function obj(name, props)
    nextAddr = nextAddr + 1
    local o = { __name = name, __addr = nextAddr }
    for key, value in pairs(props or {}) do o[key] = value end
    o.IsValid = function() return o.__valid ~= false end
    o.GetFullName = function() return name end
    o.GetName = function() return (name:match("([^./]+)$") or name) end
    o.GetAddress = function() return o.__addr end
    return o
end

local function array(items)
    local a = {}
    for i, value in ipairs(items) do a[i] = value end
    a.GetArrayNum = function(self) return #self end
    return a
end

test("world pure: zones, point ids, option normalisation", function()
    eq(worldMod.pure.zoneFromText("CS_Search_DoorToBar"), "bar")
    eq(worldMod.pure.zoneFromText("DA_InteractPoint_DoorToToilet"), "restroom")
    eq(worldMod.pure.zoneFromText("FamRoomDoorInside"), "femmeRoom")
    eq(worldMod.pure.zoneFromText("L_Battle"), "battle")
    eq(worldMod.pure.zoneFromText("L_Unknown"), nil)
    eq(worldMod.pure.zoneFromStrings({ "L_Unknown", "L_Bar" }), "bar")
    eq(worldMod.pure.zoneFromStrings({}), "unknown")

    eq(worldMod.pure.pointIdFromText("/Game/DA_InteractPoint_BackRoomDoor.DA_InteractPoint_BackRoomDoor"), "BackRoomDoor")
    eq(worldMod.pure.pointIdFromText("CS_Search_AcquireSoul"), "AcquireSoul")
    eq(worldMod.pure.pointIdFromText("nonsense"), nil)

    local o = assert(worldMod.pure.normalizePostProcess({ vignette = 99, grain = -1, motionBlur = 0.4 }))
    eq(o.vignette, 10); eq(o.grain, 0); eq(o.motionBlur, 0.4)
    local aliased = assert(worldMod.pure.normalizePostProcess({ filmGrain = 2, flashRim = 70, screenSmoke = 2 }))
    eq(aliased.grain, 2); eq(aliased.bloom, 50)
    eq(aliased.screenSmoke.R, 0.55); eq(aliased.screenSmoke.G, 0.55)
    eq(aliased.screenSmoke.B, 0.55); eq(aliased.screenSmoke.A, 1)
    local _, dup = worldMod.pure.normalizePostProcess({ grain = 1, filmGrain = 2 })
    T.contains(dup, "more than once")
    local _, err = worldMod.pure.normalizePostProcess({ nope = 1 }); T.contains(err, "unknown")
    local _, err2 = worldMod.pure.normalizePostProcess({ bloom = "x" }); T.contains(err2, "number")
    local snap = assert(worldMod.pure.snapshotColor({ R = 0.25, G = 0.5, B = 0.75, A = 1 }))
    eq(snap.R, 0.25); eq(snap.G, 0.5); eq(snap.B, 0.75); eq(snap.A, 1)
    local vec = assert(worldMod.pure.snapshotColor({ X = 1, Y = 2, Z = 3, W = 4 }))
    eq(vec.R, 1); eq(vec.G, 2); eq(vec.B, 3); eq(vec.A, 4)
    eq(worldMod.pure.snapshotColor({}), nil)
    eq(worldMod.pure.normalizeDrunkLevel(false), 0)
    eq(worldMod.pure.normalizeDrunkLevel(4), 4)
    eq(select(2, worldMod.pure.normalizeDrunkLevel(5)) ~= nil, true)
end)

test("world: time scale, walk speed, teleport, location and console", function()
    local world = obj("World")
    local pawn = obj("BP_Player_C")
    local cm = obj("CharacterMovement", { MaxWalkSpeed = 600 })
    pawn.CharacterMovement = cm
    local pc = obj("BCS_PlayerController", { Pawn = pawn })
    local gs = obj("GameplayStatics", { dilation = 1.0 })
    gs.GetGlobalTimeDilation = function(self) return self.dilation end
    gs.SetGlobalTimeDilation = function(self, w, value) self.dilation = value; self.lastWorld = w end
    gs.GetCurrentLevelName = function(self, w, strip) return "L_Bar" end
    local ksl = obj("KismetSystemLibrary")
    ksl.ExecuteConsoleCommand = function(self, ctx, cmd, player) self.cmd = cmd; self.ctx = ctx; self.player = player end
    local moved
    pawn.K2_SetActorLocation = function(self, vec, sweep, hit, teleport) moved = { vec = vec, sweep = sweep, teleport = teleport }; return true end
    pawn.K2_GetActorLocation = function(self) return { X = 1, Y = 2, Z = 3 } end

    withGlobals({
        FindFirstOf = function(cls)
            if cls == "World" then return world end
            if cls == "BCS_PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__GameplayStatics" then return gs end
            if path == "/Script/Engine.Default__KismetSystemLibrary" then return ksl end
            return nil
        end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "WorldTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.world.setTimeScale(0.5), true); eq(gs.dilation, 0.5)
        eq(g.world.setTimeScale(999), true); eq(gs.dilation, 20)
        eq(g.world.setWalkSpeed(900), true); eq(cm.MaxWalkSpeed, 900)
        eq(g.world.teleport(10, 20, 30), true)
        eq(moved.vec.X, 10); eq(moved.vec.Y, 20); eq(moved.vec.Z, 30)
        eq(moved.sweep, false); eq(moved.teleport, true)
        local loc = assert(g.world.location())
        eq(loc.x, 1); eq(loc.y, 2); eq(loc.z, 3)
        eq(g.world.zone(), "bar")
        eq(g.console("stat fps"), true); eq(ksl.cmd, "stat fps"); eq(ksl.player, pc)
        eq(select(2, g.console("")), "console needs a non-empty string")
        T.truthy(ownership.drain(m.cleanups))
        eq(gs.dilation, 1.0); eq(cm.MaxWalkSpeed, 600)
    end)
end)

test("world: explicit light and fog targets restore on cleanup", function()
    local inGameThread, dispatches = false, 0
    local light = obj("PointLightComponent", { Intensity = 4 })
    light.SetIntensity = function(self, value) assert(inGameThread); self.Intensity = value end
    local fog = obj("ExponentialHeightFogComponent", { FogDensity = 0.01, StartDistance = 10 })
    fog.SetFogDensity = function(self, value) assert(inGameThread); self.FogDensity = value end
    fog.SetStartDistance = function(self, value) assert(inGameThread); self.StartDistance = value end
    withGlobals({ FindFirstOf = function() return nil end, FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) dispatches = dispatches + 1; inGameThread = true; fn(); inGameThread = false end }, function()
        local a = { id = "VisualOwnerA", enabled = true, cleanups = {} }
        local ga = worldMod.forMod(a, {}, {})
        eq(ga.world.light(light, { intensity = 20 }), true)
        eq(ga.world.fog(fog, { density = 0.2, startDistance = 100 }), true)
        eq(light.Intensity, 20); eq(fog.FogDensity, 0.2); eq(fog.StartDistance, 100)

        local b = { id = "VisualOwnerB", enabled = true, cleanups = {} }
        local gb = worldMod.forMod(b, {}, {})
        local ok, err = gb.world.light(light, { intensity = 30 })
        eq(ok, false); T.contains(err, "already controlled by mod VisualOwnerA")
        T.truthy(ownership.drain(a.cleanups))
        eq(light.Intensity, 4); eq(fog.FogDensity, 0.01); eq(fog.StartDistance, 10)
        eq(gb.world.light(light, { intensity = 30 }), true)
        eq(light.Intensity, 30)
        T.truthy(ownership.drain(b.cleanups))
        eq(light.Intensity, 4)
        eq(dispatches, 8)
    end)
end)

test("world: postProcess writes overrides and fx.reset restores them", function()
    local cam = obj("CameraComponent", {
        PostProcessSettings = {
            VignetteIntensity = 0.5, bOverride_VignetteIntensity = false,
            FilmGrainIntensity = 0.0, bOverride_FilmGrainIntensity = false,
            SceneFringeIntensity = 0.0, bOverride_SceneFringeIntensity = false,
            MotionBlurAmount = 0.1, bOverride_MotionBlurAmount = true,
            BloomIntensity = 0.0, bOverride_BloomIntensity = false,
        },
    })
    cam.IsActive = function(self) return true end

    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return obj("World") end return nil end,
        FindAllOf = function(cls) if cls == "CameraComponent" then return { cam } end return {} end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "FxTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.postProcess({ vignette = 2, grain = 0.25, chromaticAberration = 1, motionBlur = 0.5, bloom = 3 }), true)
        local ps = cam.PostProcessSettings
        eq(ps.VignetteIntensity, 2); eq(ps.bOverride_VignetteIntensity, true)
        eq(ps.FilmGrainIntensity, 0.25); eq(ps.bOverride_FilmGrainIntensity, true)
        eq(ps.SceneFringeIntensity, 1); eq(ps.bOverride_SceneFringeIntensity, true)
        eq(ps.MotionBlurAmount, 0.5); eq(ps.bOverride_MotionBlurAmount, true)
        eq(ps.BloomIntensity, 3); eq(ps.bOverride_BloomIntensity, true)
        eq(g.fx.reset(), true)
        eq(ps.VignetteIntensity, 0.5); eq(ps.bOverride_VignetteIntensity, false)
        eq(ps.MotionBlurAmount, 0.1); eq(ps.bOverride_MotionBlurAmount, true)
        eq(ps.BloomIntensity, 0.0); eq(ps.bOverride_BloomIntensity, false)

        eq(g.fx.motionBlur(true), true)
        eq(ps.MotionBlurAmount, 1); eq(ps.bOverride_MotionBlurAmount, true)
        eq(g.fx.motionBlur(0.35), true)
        eq(ps.MotionBlurAmount, 0.35)
        eq(g.fx.motionBlur(false), true)
        eq(ps.MotionBlurAmount, 0.1); eq(ps.bOverride_MotionBlurAmount, true)
        eq(select(1, g.fx.motionBlur("high")), false)

        eq(g.fx.postProcess({ vignette = 4 }), true)
        eq(g.fx.postProcess({ vignette = false }), true)
        eq(ps.VignetteIntensity, 0.5); eq(ps.bOverride_VignetteIntensity, false)
        local ok, err = g.fx.postProcess({ nope = true })
        eq(ok, false); T.contains(err, "unknown postProcess field")
    end)
end)

test("world: named screen effects preserve grading and restore exact baselines", function()
    local baseline = {
        VignetteIntensity = 0.5, bOverride_VignetteIntensity = false,
        FilmGrainIntensity = 0.0, bOverride_FilmGrainIntensity = false,
        SceneFringeIntensity = 0.0, bOverride_SceneFringeIntensity = false,
        MotionBlurAmount = 0.1, bOverride_MotionBlurAmount = true,
        BloomIntensity = 2.0, bOverride_BloomIntensity = false,
        SceneColorTint = { R = 1, G = 1, B = 1, A = 1 }, bOverride_SceneColorTint = false,
        ColorSaturation = { R = 1, G = 1, B = 1, A = 1 },
        ColorGain = { R = 1.1, G = 0.9, B = 1.0, A = 1 },
        ColorGamma = { R = 1, G = 1, B = 1, A = 1 },
    }
    local cam = obj("CameraComponent", { PostProcessSettings = baseline })
    cam.IsActive = function(self) return true end

    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return obj("World") end return nil end,
        FindAllOf = function(cls) if cls == "CameraComponent" then return { cam } end return {} end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "ScreenFxTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        local ps = cam.PostProcessSettings

        eq(g.fx.screenSmoke(1), true)
        eq(ps.SceneColorTint.R, 0.55); eq(ps.SceneColorTint.A, 1)
        eq(ps.bOverride_SceneColorTint, true)
        eq(g.fx.screenSmoke(false), true)
        eq(ps.SceneColorTint.R, 1); eq(ps.bOverride_SceneColorTint, false)

        eq(g.fx.vignette(2), true)
        eq(ps.VignetteIntensity, 2); eq(ps.bOverride_VignetteIntensity, true)
        eq(g.fx.filmGrain(true), true)
        eq(ps.FilmGrainIntensity, 0.3); eq(ps.bOverride_FilmGrainIntensity, true)
        eq(g.fx.chromaticAberration(1), true)
        eq(ps.SceneFringeIntensity, 1); eq(ps.bOverride_SceneFringeIntensity, true)
        eq(g.fx.motionBlur(0.5), true)
        eq(ps.MotionBlurAmount, 0.5)
        eq(g.fx.flashRim(4), true)
        eq(ps.BloomIntensity, 4); eq(ps.bOverride_BloomIntensity, true)

        -- Unrelated color grading is untouched while the effects are live.
        eq(ps.ColorSaturation.R, 1); eq(ps.ColorGain.G, 0.9); eq(ps.ColorGamma.B, 1)

        eq(g.fx.postProcess({ filmGrain = 0.2, flashRim = 3 }), true)
        eq(ps.FilmGrainIntensity, 0.2); eq(ps.BloomIntensity, 3)
        local dupOk, dupErr = g.fx.postProcess({ grain = 0.1, filmGrain = 0.2 })
        eq(dupOk, false); T.contains(dupErr, "more than once")

        eq(g.fx.stop("screenSmoke"), true)
        eq(g.fx.stop("vignette"), true)
        eq(g.fx.stop("filmGrain"), true)
        eq(g.fx.stop("chromaticAberration"), true)
        eq(g.fx.stop("motionBlur"), true)
        eq(g.fx.stop("flashRim"), true)
        eq(ps.VignetteIntensity, 0.5); eq(ps.bOverride_VignetteIntensity, false)
        eq(ps.FilmGrainIntensity, 0.0); eq(ps.bOverride_FilmGrainIntensity, false)
        eq(ps.SceneFringeIntensity, 0.0); eq(ps.bOverride_SceneFringeIntensity, false)
        eq(ps.MotionBlurAmount, 0.1); eq(ps.bOverride_MotionBlurAmount, true)
        eq(ps.BloomIntensity, 2.0); eq(ps.bOverride_BloomIntensity, false)
        eq(ps.SceneColorTint.R, 1); eq(ps.bOverride_SceneColorTint, false)
        eq(ps.ColorSaturation.R, 1); eq(ps.ColorGain.G, 0.9)

        -- automatic teardown uses the same per-field undo and leaves the exact baseline.
        eq(g.fx.postProcess({ screenSmoke = 0.4, vignette = 3, filmGrain = 0.5 }), true)
        eq(ps.SceneColorTint.R, 0.82); eq(ps.VignetteIntensity, 3)
        m.enabled = false
        T.truthy(ownership.drain(m.cleanups))
        eq(ps.SceneColorTint.R, 1); eq(ps.bOverride_SceneColorTint, false)
        eq(ps.VignetteIntensity, 0.5); eq(ps.bOverride_VignetteIntensity, false)
        eq(ps.FilmGrainIntensity, 0.0); eq(ps.bOverride_FilmGrainIntensity, false)
        eq(ps.ColorSaturation.R, 1); eq(ps.ColorGain.G, 0.9)
    end)
end)

test("world: cameraShake plays the game shake asset and stops it", function()
    -- This game ships Gameplay Cameras CameraShakeAsset objects: start/stop go through
    -- StartCameraShakeAsset/StopCameraShakeAsset with a CameraShakeInstanceID (0 = invalid).
    local assetClass = obj("CameraShakeAsset")
    local asset = obj("CameraShake_Common")
    asset.GetClass = function() return assetClass end

    local playing = {}
    local started, stopped = nil, nil
    local pcm = obj("PlayerCameraManager", {})
    pcm.StartCameraShakeAsset = function(_, shake, scale, playSpace, rot)
        started = { shake = shake, scale = scale, playSpace = playSpace, rot = rot }
        local id = { Value = 7 }
        playing[id] = true
        return id
    end
    pcm.IsCameraShakeAssetPlaying = function(_, id) return playing[id] == true end
    pcm.StopCameraShakeAsset = function(_, id, immediate)
        stopped = { id = id, immediate = immediate }
        playing[id] = false
        return true
    end
    local pc = obj("PlayerController", { PlayerCameraManager = pcm })

    withGlobals({
        FindFirstOf = function(name)
            if name == "PlayerController" or name == "BCS_PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
        LoadAsset = function(path)
            if tostring(path):find("CameraShake_Common", 1, true) then return asset end
            return nil
        end,
        ExecuteInGameThread = function(fn) fn() end,
        LoadClass = function() return nil end,
    }, function()
        local m = { id = "ShakeAssetTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.cameraShakeActive(), false)
        eq(g.fx.cameraShake(2), true)
        eq(started.shake, asset); eq(started.scale, 2); eq(started.playSpace, 0)
        eq(started.rot.Pitch, 0); eq(started.rot.Yaw, 0); eq(started.rot.Roll, 0)
        eq(g.fx.cameraShakeActive(), true)
        eq(select(2, g.fx.cameraShakeActive()), "asset")

        local ok, detail = g.fx.cameraShake(false)
        eq(ok, true); eq(detail, "stopped camera shake asset")
        eq(stopped.id.Value, 7); eq(stopped.immediate, true)
        eq(g.fx.cameraShakeActive(), false)

        -- automatic teardown stops a shake that is still owned when the mod goes away.
        eq(g.fx.cameraShake(1), true)
        stopped = nil
        m.enabled = false
        T.truthy(ownership.drain(m.cleanups))
        eq(stopped.id.Value, 7); eq(stopped.immediate, true)
        eq(g.fx.cameraShakeActive(), false)
    end)
end)

test("world: cameraShake falls back to a UCameraShakeBase class", function()
    local cls = obj("Class")
    local instance = obj("CameraShakeInstance")
    local started, stopped = nil, nil
    local pcm = obj("PlayerCameraManager", {})
    pcm.StartCameraShake = function(self, shakeClass, scale, playSpace, rot)
        started = { shakeClass = shakeClass, scale = scale, playSpace = playSpace, rot = rot }
        return instance
    end
    pcm.StopCameraShake = function(self, handle, immediate)
        stopped = { handle = handle, immediate = immediate }
        return true
    end
    local pc = obj("PlayerController", { PlayerCameraManager = pcm })

    withGlobals({
        FindFirstOf = function(name)
            if name == "PlayerController" or name == "BCS_PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
        LoadAsset = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
        LoadClass = function(path)
            if tostring(path):find("CameraShake_Common", 1, true) then return cls end
            return nil
        end,
    }, function()
        local m = { id = "ShakeClassTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.cameraShake(2), true)
        eq(started.shakeClass, cls); eq(started.scale, 2); eq(started.playSpace, 0)
        eq(select(2, g.fx.cameraShakeActive()), "instance")
        eq(g.fx.cameraShake(false), true)
        eq(stopped.handle, instance); eq(stopped.immediate, true)
        eq(g.fx.cameraShakeActive(), false)
    end)
end)

test("world: cameraShake rejects paths it cannot start or stop safely", function()
    local pc = obj("PlayerController", { PlayerCameraManager = obj("PlayerCameraManager", {}) })

    withGlobals({
        FindFirstOf = function(name)
            if name == "PlayerController" or name == "BCS_PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
        LoadAsset = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
        LoadClass = function() return nil end,
    }, function()
        -- No asset and no class: a clear failure, not a silent no-op.
        local noSource = { id = "NoShakeSource", enabled = true, cleanups = {} }
        local g1 = worldMod.forMod(noSource, {}, {})
        local ok, err = g1.fx.cameraShake(1)
        eq(ok, false); T.contains(err, "no camera shake asset or class")
        eq(g1.fx.cameraShakeActive(), false)

        -- An accepted class call that exposes no instance still stops by class, so it cannot leak.
        local classStop = nil
        local cls = obj("Class")
        local pcm = obj("PlayerCameraManager", {})
        pcm.StartCameraShake = function() return nil end
        pcm.StopAllInstancesOfCameraShake = function(_, shakeClass, immediate)
            classStop = { class = shakeClass, immediate = immediate }
            return true
        end
        pc.PlayerCameraManager = pcm
        LoadClass = function() return cls end
        local classMod = { id = "ClassStopShake", enabled = true, cleanups = {} }
        local g2 = worldMod.forMod(classMod, {}, {})
        local ok2, detail = g2.fx.cameraShake(1)
        eq(ok2, true); T.contains(detail, "without an instance handle")
        eq(g2.fx.cameraShake(false), true)
        eq(classStop.class, cls); eq(classStop.immediate, true)
    end)
end)

test("world: cameraShake asset start failure falls through to the class path", function()
    local assetClass = obj("CameraShakeAsset")
    local asset = obj("CameraShake_Common")
    asset.GetClass = function() return assetClass end
    local cls = obj("Class")
    local instance = obj("CameraShakeInstance")
    local seen = {}
    local pcm = obj("PlayerCameraManager", {})
    -- No StartCameraShakeAsset on the manager: the asset path cannot run at all.
    pcm.StartCameraShake = function(_, shakeClass, scale)
        seen.classStart = { class = shakeClass, scale = scale }
        return instance
    end
    pcm.StopCameraShake = function(_, handle) seen.classStop = handle; return true end
    local pc = obj("PlayerController", { PlayerCameraManager = pcm })

    withGlobals({
        FindFirstOf = function(name)
            if name == "PlayerController" or name == "BCS_PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
        LoadAsset = function() return asset end,
        ExecuteInGameThread = function(fn) fn() end,
        LoadClass = function() return cls end,
    }, function()
        local m = { id = "FallbackShake", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.cameraShake(1), true)
        eq(seen.classStart.class, cls)
        eq(select(2, g.fx.cameraShakeActive()), "instance")
        eq(g.fx.cameraShake(false), true)
        eq(seen.classStop, instance)
    end)
end)

test("world: cameraShake asset that never reports playing stays unverified", function()
    local assetClass = obj("CameraShakeAsset")
    local asset = obj("CameraShake_Common")
    asset.GetClass = function() return assetClass end
    local seen = {}
    local pcm = obj("PlayerCameraManager", {})
    pcm.StartCameraShakeAsset = function(_, shake, scale)
        seen.scale = scale
        return { Value = 9 }
    end
    pcm.IsCameraShakeAssetPlaying = function() return false end
    pcm.StopCameraShakeAsset = function(_, id, immediate)
        seen.stop = { id = id, immediate = immediate }
        return true
    end
    local startedClass = false
    pcm.StartCameraShake = function() startedClass = true; return nil end
    local pc = obj("PlayerController", { PlayerCameraManager = pcm })

    withGlobals({
        FindFirstOf = function(name)
            if name == "PlayerController" or name == "BCS_PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
        LoadAsset = function() return asset end,
        ExecuteInGameThread = function(fn) fn() end,
        LoadClass = function() return obj("Class") end,
    }, function()
        local m = { id = "UnverifiedShake", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.cameraShake(2), true)
        eq(seen.scale, 2)
        local active, kind, verified = g.fx.cameraShakeActive()
        eq(active, true); eq(kind, "asset"); eq(verified, false)
        eq(startedClass, false)
        eq(g.fx.cameraShake(false), true)
        eq(seen.stop.id.Value, 9); eq(seen.stop.immediate, true)
        eq(g.fx.cameraShakeActive(), false)
    end)
end)

test("world: drunk drives BP_DrunkEffectPostProcess level/enable and restores", function()
    local function material(n)
        local m = obj("MI_PostProcess_Drunk_0" .. n .. ".MI_PostProcess_Drunk_0" .. n)
        return m
    end
    local entry = { Object = material(0), Weight = 1 }
    local post = obj("PostProcessComponent", {
        bEnabled = true,
        Settings = { WeightedBlendables = { Array = array({ entry }) } },
    })
    local actor = obj("BP_DrunkEffectPostProcess_C", { PostProcess = post, currentLevel = 0 })
    local calls = {}
    actor.ChobiSetDrunkLevel = function(self, level)
        self.currentLevel = level
        entry.Object = material(level)
        calls[#calls + 1] = "level:" .. tostring(level)
        return true
    end
    actor.ChobiSetDrunkEnabled = function(self, enabled)
        post.bEnabled = enabled
        calls[#calls + 1] = "enabled:" .. tostring(enabled)
        return true
    end

    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return obj("World") end return nil end,
        FindAllOf = function(cls)
            if cls == "BP_DrunkEffectPostProcess_C" then return { actor } end
            return {}
        end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "DrunkTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.drunk(2), true)
        eq(actor.currentLevel, 2); eq(entry.Object:GetFullName(), "MI_PostProcess_Drunk_02.MI_PostProcess_Drunk_02")
        eq(entry.Weight, 1); eq(post.bEnabled, true)
        eq(g.fx.drunk(false), true)
        eq(actor.currentLevel, 0); eq(entry.Object:GetFullName(), "MI_PostProcess_Drunk_00.MI_PostProcess_Drunk_00")
        eq(g.fx.reset(), true)

        eq(g.fx.drunkDistortion(3), true)
        eq(actor.currentLevel, 3); eq(entry.Weight, 1)
        eq(g.fx.stop("drunkDistortion"), true)
        eq(actor.currentLevel, 0); eq(entry.Object:GetFullName(), "MI_PostProcess_Drunk_00.MI_PostProcess_Drunk_00")

        eq(g.fx.drunkDistortion(true), true)
        eq(actor.currentLevel, 1)
        m.enabled = false
        T.truthy(ownership.drain(m.cleanups))
        eq(actor.currentLevel, 0); eq(post.bEnabled, true)
        eq(select(2, g.fx.drunk(9)) ~= nil, true)
    end)
end)

test("world: drunk falls back to material scalar parameters", function()
    local mat = obj("MaterialInstanceDynamic", {
        __name = "/Game/MI_PostProcess_Drunk_00.MI_PostProcess_Drunk_00", level = 0,
    })
    mat.GetFullName = function() return mat.__name end
    mat.K2_GetScalarParameterValue = function(self, name) if name == "DrunkLevel" then return self.level end end
    mat.SetScalarParameterValue = function(self, name, value) if name == "DrunkLevel" then self.level = value end end

    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return obj("World") end return nil end,
        FindAllOf = function(cls) if cls == "MaterialInstanceDynamic" then return { mat } end return {} end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "DrunkMatTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.drunk(3), true); eq(mat.level, 3)
        g.fx.reset(); eq(mat.level, 0)
    end)
end)

test("world: hud hides known widgets and cleanup restores visibility", function()
    local klass = obj("WB_MainGame_C")
    local widget = obj("WB_MainGame_C", { Visibility = 0 })
    widget.GetClass = function() return klass end
    widget.GetVisibility = function(self) return self.Visibility end
    widget.SetVisibility = function(self, value) self.Visibility = value end

    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return obj("World") end return nil end,
        FindAllOf = function(cls) if cls == "UserWidget" then return { widget } end return {} end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "HudTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.world.hud(false), true); eq(widget.Visibility, 1)
        eq(g.world.hud(true), true); eq(widget.Visibility, 0)
        eq(g.world.hud(false), true); eq(widget.Visibility, 1)
        T.truthy(ownership.drain(m.cleanups)); eq(widget.Visibility, 0)
    end)
end)

test("world: freeCamera overrides the view target, moves, and restores cleanly", function()
    local world = obj("World")
    local pcm = obj("PlayerCameraManager", {
        GetCameraLocation = function() return { X = 1, Y = 2, Z = 3 } end,
        GetCameraRotation = function() return { Pitch = 0, Yaw = 90, Roll = 0 } end,
        GetFOVAngle = function() return 70 end,
    })
    local viewTarget = nil
    local ignoreMove, ignoreLook = nil, nil
    local pc = obj("BP_PlayerController_MainGame_C", { PlayerCameraManager = pcm })
    pc.SetViewTargetWithBlend = function(self, target, blend, func, exp, lock)
        viewTarget = target
        return true
    end
    pc.SetIgnoreMoveInput = function(self, v) ignoreMove = v; return true end
    pc.SetIgnoreLookInput = function(self, v) ignoreLook = v; return true end
    local deactivated, activated = 0, 0
    local gc = obj("GameplayCameraComponent")
    gc.DeactivateCamera = function() deactivated = deactivated + 1; return true end
    gc.ActivateCameraForPlayerController = function(self, controller, setView) activated = activated + 1; return true end
    local pawn = obj("BP_Drinker_Player_C", { GameplayCamera = gc })
    pc.Pawn = pawn

    local actor = obj("CameraActor", { CameraComponent = obj("CameraComponent") })
    actor.CameraComponent.SetFieldOfView = function(self, fov) self.FOV = fov; return true end
    actor.K2_GetActorLocation = function() return { X = 1, Y = 2, Z = 3 } end
    actor.K2_GetActorRotation = function() return { Pitch = 0, Yaw = 90, Roll = 0 } end
    local movedTo, rotatedTo = nil, nil
    actor.K2_SetActorLocation = function(self, loc) movedTo = loc; return true end
    actor.K2_SetActorRotation = function(self, rot) rotatedTo = rot; return true end
    local destroyed = 0
    actor.K2_DestroyActor = function() destroyed = destroyed + 1; return true end

    local gs = obj("GameplayStatics")
    local spawnOK = true
    gs.GetPlayerController = function() return pc end
    gs.BeginDeferredActorSpawnFromClass = function()
        if not spawnOK then return nil end
        return actor
    end
    gs.FinishSpawningActor = function() return actor end
    local cameraClass = obj("CameraActorClass")

    withGlobals({
        FindFirstOf = function(cls)
            if cls == "World" then return world end
            if cls == "PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__GameplayStatics" then return gs end
            if path == "/Script/Engine.CameraActor" then return cameraClass end
            return nil
        end,
        FName = function(s) return s end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "FreeCamTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.world.freeCamera(true), true)
        eq(viewTarget, actor); eq(deactivated, 1); eq(ignoreMove, true); eq(ignoreLook, true)
        eq(g.world.freeCamera(true), true) -- idempotent
        eq(deactivated, 1)
        eq(g.world.freeCamera(false), true)
        eq(viewTarget, pawn); eq(activated, 1); eq(ignoreMove, false); eq(ignoreLook, false)
        eq(destroyed, 1)
        eq(g.world.freeCamera(false), true)
        eq(g.world.freeCamera(true), true)
        T.truthy(ownership.drain(m.cleanups))
        eq(viewTarget, pawn); eq(destroyed, 2); eq(activated, 2); eq(ignoreMove, false)
        spawnOK = false
        local ok, err = g.world.freeCamera(true)
        eq(ok, false); T.contains(err, "Spawn")
    end)
end)

test("world: interact hook emits point ids and false cancels", function()
    local hooks = {}
    local withGlobalsValues = {
        FindFirstOf = function() return obj("World") end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
        RegisterHook = function(path, pre, post) hooks[#hooks + 1] = { path = path, pre = pre, post = post }; return 1, 2 end,
    }
    withGlobals(withGlobalsValues, function()
        local m = { id = "InteractTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        local seen
        local off = g.world.on("interact", function(pointId) seen = pointId; return false end)
        eq(#hooks > 0, true)
        local pre = hooks[1].pre
        local param = { get = function() return "CS_Search_DoorToBar" end }
        eq(pre(obj("CBS_Subsystem"), param), false)
        eq(seen, "DoorToBar")
        off()
        eq(pre(obj("CBS_Subsystem"), param), true)
        local ok = pcall(g.world.on, "nope", function() end); eq(ok, false)
    end)
end)

test("world: zones come from level names and object properties", function()
    local level = "L_Restroom"
    local world = obj("World")
    local gs = obj("GameplayStatics")
    gs.GetCurrentLevelName = function(self, w, strip) return level end
    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return world end return nil end,
        FindAllOf = function() return {} end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__GameplayStatics" then return gs end
            return nil
        end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "ZoneTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.world.zone(), "restroom")
        level = "L_FamRoom"
        eq(g.world.zone(), "femmeRoom")
        level = "L_Nowhere"
        eq(g.world.zone(), "unknown")
    end)
end)

test("world: reverse effect teardown reports a rejected restore and continues", function()
    local order = {}
    local light = obj("PointLightComponent", { Intensity = 4 })
    local fog = obj("ExponentialHeightFogComponent", { FogDensity = 0.1 })
    light.SetIntensity = function(self, value)
        self.Intensity = value
        order[#order + 1] = "light"
    end
    fog.SetFogDensity = function(self, value)
        order[#order + 1] = "fog"
        if value == 0.1 then return false end
        self.FogDensity = value
    end
    withGlobals({ ExecuteInGameThread = function(fn) fn() end }, function()
        local mod = { id = "FailedEffect", enabled = true, cleanups = {} }
        local api = worldMod.forMod(mod, {}, {})
        T.truthy(api.world.light(light, { intensity = 8 }))
        T.truthy(api.world.fog(fog, { density = 0.5 }))
        mod.enabled = false
        local ok, err = ownership.drain(mod.cleanups)
        eq(ok, false); T.contains(err, "fog.density: SetFogDensity rejected")
        eq(table.concat(order, ","), "light,fog,fog,light")
        eq(light.Intensity, 4)
    end)
end)

test("world: early stage rejects world/fx APIs and defers console commands until ready", function()
    local log = require("core.log")
    local savedSink = log.sink
    local logged = {}
    log.sink = function(line) logged[#logged + 1] = tostring(line) end

    local stage = "early"
    local sent = {}
    local ksl = obj("KismetSystemLibrary", {
        ExecuteConsoleCommand = function(_, _, cmd, _)
            sent[#sent + 1] = cmd
        end,
    })
    local worldObj = obj("World", {})
    local pc = obj("PlayerController", {})
    local ok, err = pcall(withGlobals, {
        FindFirstOf = function(name)
            if name == "World" then return worldObj end
            if name == "PlayerController" then return pc end
            return nil
        end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__KismetSystemLibrary" then return ksl end
            return nil
        end,
    }, function()
        local mod = { id = "EarlyWorldTest", enabled = true, cleanups = {}, loadStage = "early" }
        local facade = worldMod.forMod(mod, { stage = function() return stage end }, {})

        local okW, errW = facade.world.setTimeScale(2)
        eq(okW, false); T.contains(errW, "early stage")
        local p, errP = facade.world.player()
        eq(p, nil); T.contains(errP, "early stage")
        local okF, errF = facade.fx.drunk(1)
        eq(okF, false); T.contains(errF, "early stage")

        local okC, noteC = facade.console("r.VSync 0")
        eq(okC, true); eq(noteC, "deferred")
        eq(#sent, 0)

        stage = "ready"
        local ran, failed = worldMod.flushDeferred()
        eq(ran, 1); eq(failed, 0)
        eq(#sent, 1); eq(sent[1], "r.VSync 0")
    end)
    log.sink = savedSink
    assert(ok, err)
    local joined = table.concat(logged, "\n")
    T.contains(joined, "[EarlyWorldTest]")
    T.contains(joined, "deferred until ready")
end)

test("world: postProcess enables CameraComponent.PostProcessBlendWeight and updates unbound PostProcessVolume", function()
    local cam = obj("CameraComponent", {
        PostProcessBlendWeight = 0,
        PostProcessSettings = {
            VignetteIntensity = 0.4, bOverride_VignetteIntensity = false,
        },
    })
    cam.IsActive = function() return true end

    local vol = obj("PostProcessVolume", {
        bUnbound = true,
        bEnabled = true,
        BlendWeight = 0.5,
        Priority = 0,
        Settings = {
            VignetteIntensity = 0.4, bOverride_VignetteIntensity = false,
        },
    })

    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return obj("World") end return nil end,
        FindAllOf = function(cls)
            if cls == "CameraComponent" then return { cam } end
            if cls == "PostProcessVolume" then return { vol } end
            return {}
        end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "BlendWeightTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.vignette(2.5), true)
        eq(cam.PostProcessBlendWeight, 1.0)
        eq(cam.PostProcessSettings.VignetteIntensity, 2.5)
        eq(cam.PostProcessSettings.bOverride_VignetteIntensity, true)
        eq(vol.BlendWeight, 1.0)
        eq(vol.Settings.VignetteIntensity, 2.5)
        eq(vol.Settings.bOverride_VignetteIntensity, true)

        eq(g.fx.vignette(false), true)
        eq(cam.PostProcessBlendWeight, 0)
        eq(cam.PostProcessSettings.VignetteIntensity, 0.4)
        eq(cam.PostProcessSettings.bOverride_VignetteIntensity, false)
        eq(vol.BlendWeight, 0.5)
        eq(vol.Settings.VignetteIntensity, 0.4)
        eq(vol.Settings.bOverride_VignetteIntensity, false)
    end)
end)

test("world: same-tick cameraShake + reset cancels pending game-thread shake", function()
    local started = 0
    local queued = {}
    local pcm = obj("PlayerCameraManager")
    pcm.StartCameraShakeAsset = function() started = started + 1; return { Value = 1 } end
    pcm.IsCameraShakeAssetPlaying = function() return true end
    local asset = obj("CameraShakeAsset")

    withGlobals({
        FindFirstOf = function(cls)
            if cls == "World" then return obj("World") end
            if cls == "PlayerCameraManager" then return pcm end
            return nil
        end,
        FindAllOf = function(cls)
            if cls == "CameraShakeAsset" then return { asset } end
            return {}
        end,
        LoadAsset = function() return nil end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) queued[#queued + 1] = fn end,
    }, function()
        local m = { id = "ShakeRaceTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.cameraShake(1), true)
        eq(g.fx.reset(), true)
        eq(g.fx.cameraShakeActive(), false)

        for _, fn in ipairs(queued) do fn() end
        eq(started, 0)
        eq(g.fx.cameraShakeActive(), false)
    end)
end)

test("world: zone maps LV_Sandbox_MainGame to bar", function()
    eq(worldMod.pure.zoneFromText("LV_Sandbox_MainGame"), "bar")
    local world = obj("World")
    local gs = obj("GameplayStatics")
    gs.GetCurrentLevelName = function() return "LV_Sandbox_MainGame" end
    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return world end return nil end,
        FindAllOf = function() return {} end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__GameplayStatics" then return gs end
            return nil
        end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "SandboxZoneTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.world.zone(), "bar")
    end)
end)

test("world: spawnActor uses GameplayStatics deferred spawn, FTransform and cleanup", function()
    local world = obj("World")
    local cls = obj("/Script/Engine.StaticMeshActor")
    local actor = obj("StaticMeshActor")
    actor.K2_DestroyActor = function(self) self.destroyed = true end
    actor.K2_GetActorLocation = function() return { X = 7, Y = 8, Z = 9 } end
    local actor2 = obj("StaticMeshActor2")
    actor2.K2_DestroyActor = function(self) self.destroyed = true end
    local gs = obj("GameplayStatics", { queue = { actor, actor2 } })
    gs.BeginDeferredActorSpawnFromClass = function(self, w, c, transform, collision, owner, scale)
        self.begin = { w = w, cls = c, transform = transform, collision = collision,
            owner = owner, scale = scale }
        return table.remove(self.queue, 1)
    end
    gs.FinishSpawningActor = function(self, a, transform, scale)
        self.finish = { actor = a, transform = transform, scale = scale }
        return a
    end

    withGlobals({
        FindFirstOf = function(name) if name == "World" then return world end return nil end,
        FindAllOf = function() return {} end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__GameplayStatics" then return gs end
            if path == "/Script/Engine.StaticMeshActor" then return cls end
            return nil
        end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "SpawnTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        local h = assert(g.world.spawnActor("/Script/Engine.StaticMeshActor",
            { x = 10, y = 20, z = 30 }, { pitch = 0, yaw = 90, roll = 0 }))
        T.truthy(h.isValid())
        eq(h.actor, actor)
        eq(gs.begin.cls, cls); eq(gs.begin.w, world)
        eq(gs.begin.collision, 1); eq(gs.begin.scale, 0)
        eq(gs.begin.owner, nil)
        eq(gs.begin.transform.Translation.X, 10)
        eq(gs.begin.transform.Translation.Y, 20)
        eq(gs.begin.transform.Translation.Z, 30)
        eq(gs.begin.transform.Scale3D.X, 1); eq(gs.begin.transform.Scale3D.Z, 1)
        -- yaw 90deg -> quaternion (0, 0, sin45, cos45)
        T.truthy(math.abs(gs.begin.transform.Rotation.Z - math.sqrt(0.5)) < 1e-6)
        T.truthy(math.abs(gs.begin.transform.Rotation.W - math.sqrt(0.5)) < 1e-6)
        eq(gs.finish.actor, actor); eq(gs.finish.scale, 0)
        local loc = h.actor:K2_GetActorLocation()
        eq(loc.X, 7); eq(loc.Y, 8); eq(loc.Z, 9)

        eq(h.destroy(), true)
        eq(actor.destroyed, true)
        T.falsy(h.isValid())

        -- Automatic cleanup on mod disable destroys a second actor.
        local h2 = assert(g.world.spawnActor("/Script/Engine.StaticMeshActor", { x = 0, y = 0, z = 100 }))
        T.truthy(h2.isValid())
        T.truthy(ownership.drain(m.cleanups))
        eq(actor2.destroyed, true)
        T.falsy(h2.isValid())
    end)
end)

test("world: spawnActor falls back to UWorld:SpawnActor when GameplayStatics is absent", function()
    local world = obj("World")
    local cls = obj("/Script/Engine.Actor")
    local actor = obj("Actor")
    actor.K2_DestroyActor = function(self) self.destroyed = true end
    local spawned
    world.SpawnActor = function(self, c, loc, rot)
        spawned = { cls = c, loc = loc, rot = rot }
        return actor
    end
    withGlobals({
        FindFirstOf = function(name) if name == "World" then return world end return nil end,
        FindAllOf = function() return {} end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Actor" then return cls end
            return nil
        end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "SpawnFallback", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        local h = assert(g.world.spawnActor("/Script/Engine.Actor", { x = 1, y = 2, z = 3 }))
        T.truthy(h.isValid())
        eq(spawned.cls, cls); eq(spawned.loc.x, 1); eq(spawned.loc.z, 3)
        eq(h.destroy(), true)
    end)
end)
test("world: postProcess applies through the active camera modifier and reset stops it", function()
    worldMod._reset()
    local hookPath = "/Script/Engine.CameraModifier:BlueprintModifyPostProcess"
    local hooks = {}
    local pcm = obj("PlayerCameraManager")
    local modifier = obj("CameraModifier")
    local added, removed = 0, 0
    pcm.AddNewCameraModifier = function(self, cls) added = added + 1; return modifier end
    pcm.RemoveCameraModifier = function(self, mod) removed = removed + 1; return true end
    local pc = obj("BP_PlayerController_MainGame_C", { PlayerCameraManager = pcm, Pawn = obj("Pawn") })
    local gs = obj("GameplayStatics")
    gs.GetPlayerController = function() return pc end
    gs.GetCurrentLevelName = function() return "LV_Sandbox_MainGame" end
    local world = obj("World")
    local camSettings = { VignetteIntensity = 0.4, bOverride_VignetteIntensity = false, SceneColorTint = { R = 1, G = 1, B = 1, A = 1 }, bOverride_SceneColorTint = false }
    local cam = obj("CameraComponent", { PostProcessSettings = camSettings, PostProcessBlendWeight = 1 })
    cam.IsActive = function() return true end
    local volSettings = { VignetteIntensity = 0.8, bOverride_VignetteIntensity = false, SceneColorTint = { R = 1, G = 1, B = 1, A = 1 }, bOverride_SceneColorTint = false }
    local vol = obj("PostProcessVolume", {
        bUnbound = true, bEnabled = true, BlendWeight = 1, Priority = 0, Settings = volSettings,
    })
    local modifierClass = obj("CameraModifierClass")

    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return world end return nil end,
        FindAllOf = function(cls)
            if cls == "CameraComponent" then return { cam } end
            if cls == "PostProcessVolume" then return { vol } end
            return {}
        end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__GameplayStatics" then return gs end
            if path == "/Script/Engine.CameraModifier" then return modifierClass end
            return nil
        end,
        RegisterHook = function(path, pre) hooks[path] = pre; return 1 end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "PpModifierTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.fx.vignette(2.5), true)
        eq(added, 1); eq(camSettings.VignetteIntensity, 2.5)
        eq(volSettings.VignetteIntensity, 2.5); eq(vol.Priority, 100)
        T.truthy(hooks[hookPath])
        eq(g.fx.screenSmoke(0.8), true)

        local weight = { value = 0 }
        function weight:get() return self.value end
        function weight:set(v) self.value = v end
        local settings = { value = { VignetteIntensity = 0.4, bOverride_VignetteIntensity = false,
            SceneColorTint = { R = 1, G = 1, B = 1, A = 1 }, bOverride_SceneColorTint = false } }
        function settings:get() return self.value end
        function settings:set(v) self.value = v end
        hooks[hookPath](modifier, 0.016, weight, settings)
        eq(weight.value, 1.0)
        eq(settings.value.VignetteIntensity, 2.5)
        eq(settings.value.bOverride_VignetteIntensity, true)
        local tint = settings.value.SceneColorTint
        T.truthy(math.abs(tint.R - 0.64) < 1e-9)
        T.truthy(math.abs(tint.G - 0.64) < 1e-9)
        T.truthy(math.abs(tint.B - 0.64) < 1e-9)
        eq(settings.value.bOverride_SceneColorTint, true)

        eq(g.fx.reset(), true)
        eq(camSettings.VignetteIntensity, 0.4); eq(vol.Priority, 0)
        local weight0 = { value = 0 }
        function weight0:get() return self.value end
        function weight0:set(v) self.value = v end
        local settings0 = { value = { VignetteIntensity = 0.4, bOverride_VignetteIntensity = false,
            SceneColorTint = { R = 1, G = 1, B = 1, A = 1 }, bOverride_SceneColorTint = false } }
        function settings0:get() return self.value end
        function settings0:set(v) self.value = v end
        hooks[hookPath](modifier, 0.016, weight0, settings0)
        eq(weight0.value, 0)
        eq(settings0.value.VignetteIntensity, 0.4)

        T.truthy(ownership.drain(m.cleanups))
        eq(removed, 1)
    end)
end)
test("world: addInteractable shows a proximity prompt, fires once, and cleans up", function()
    worldMod._reset()
    local hooks, delays = {}, {}
    local banners = {}
    local calls, lastCtx = 0, nil
    local playerPos = { X = 0, Y = 0, Z = 0 }
    local world = obj("World")
    local pawn = obj("BP_Drinker_Player_C")
    pawn.K2_GetActorLocation = function() return playerPos end
    local pc = obj("BP_PlayerController_MainGame_C", { Pawn = pawn })
    local gs = obj("GameplayStatics")
    gs.GetPlayerController = function() return pc end
    gs.GetCurrentLevelName = function() return "LV_Sandbox_MainGame" end

    withGlobals({
        FindFirstOf = function(cls) if cls == "World" then return world end return nil end,
        FindAllOf = function() return {} end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Default__GameplayStatics" then return gs end
            return nil
        end,
        FName = function(s) return s end,
        RegisterHook = function(path, pre) hooks[path] = pre; return 1 end,
        ExecuteWithDelay = function(ms, fn) delays[#delays + 1] = fn; return true end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "PromptTest", enabled = true, cleanups = {}, ui = {
            banner = function(opts)
                local h = { opts = opts, closed = false }
                function h:close() self.closed = true end
                function h:hide() self.closed = true end
                banners[#banners + 1] = h
                return h
            end,
        } }
        local g = worldMod.forMod(m, {}, { ui = m.ui })
        local h = assert(g.world.addInteractable({
            id = "note",
            label = "Read Note",
            room = "bar",
            location = { x = 10, y = 0, z = 0 },
            radius = 100,
            onInteract = function(ctx) calls = calls + 1; lastCtx = ctx; return "ok" end,
        }))
        local interactPath = "/Game/Bacchus/Gameplay/System/BP_PlayerController_MainGame.BP_PlayerController_MainGame_C:InpActEvt_IA_Interact_K2Node_EnhancedInputActionEvent_0"
        T.truthy(hooks[interactPath])
        eq(#banners, 0)
        local tick = table.remove(delays)
        T.truthy(tick)
        tick()
        eq(#banners, 1)
        eq(banners[1].opts.title, "Read Note")
        eq(banners[1].opts.text, "Press Interact")
        eq(banners[1].closed, false)
        hooks[interactPath]()
        eq(calls, 1)
        eq(lastCtx.id, "note")

        playerPos = { X = 500, Y = 0, Z = 0 }
        local tick2 = table.remove(delays)
        T.truthy(tick2)
        tick2()
        eq(banners[1].closed, true)
        hooks[interactPath]()
        eq(calls, 1)

        playerPos = { X = 0, Y = 0, Z = 0 }
        h.setEnabled(false)
        h.setEnabled(true)
        local tick3 = table.remove(delays)
        T.truthy(tick3)
        tick3()
        eq(#banners, 2)
        h.setEnabled(false)
        eq(banners[2].closed, true)
        hooks[interactPath]()
        eq(calls, 1)

        eq(g.world.removeInteractable(h.id), true)
        eq(h.isEnabled(), false)
        eq(g.world.removeInteractable("missing"), false)
        T.truthy(ownership.drain(m.cleanups))
        eq(select(2, g.world.addInteractable({ id = "x" })) ~= nil, true)
    end)
end)

local function withProjector(pc, fn)
    withGlobals({
        FindFirstOf = function(cls)
            if cls == "BCS_PlayerController" or cls == "PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
    }, function()
        local m = { id = "ProjectTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        fn(g, m)
    end)
end

test("world: projectToScreen adds viewport bounds without discarding native coordinates", function()
    local calls = { project = 0, viewport = 0 }
    local viewportW, viewportH = 640, 480
    local lastWorld, lastScreen, lastRelative
    local pc = obj("BP_PlayerController_MainGame_C")
    pc.GetViewportSize = function(self, sx, sy)
        calls.viewport = calls.viewport + 1
        assert(sx == 0 and sy == 0, "viewport out params requested")
        return nil, viewportW, viewportH
    end
    pc.ProjectWorldLocationToScreen = function(self, world, screen, relative)
        calls.project = calls.project + 1
        lastWorld, lastScreen, lastRelative = world, screen, relative
        if world.X == -1 then return false, { X = 320, Y = 240 } end
        if world.X == -2 then return false, { X = -12, Y = 650 } end
        if world.X == -3 then return false, { X = 0, Y = 0 } end
        return true, { X = world.X, Y = world.Y }
    end

    withProjector(pc, function(g)
        local point = assert(g.world.projectToScreen(320, 240, 10))
        eq(point.x, 320); eq(point.y, 240)
        eq(point.onScreen, true); eq(point.inViewport, true)
        eq(lastWorld.X, 320); eq(lastWorld.Y, 240); eq(lastWorld.Z, 10)
        eq(lastScreen.X, 0); eq(lastScreen.Y, 0); eq(lastRelative, false)

        local origin = assert(g.world.projectToScreen(0, 0, 0))
        eq(origin.x, 0); eq(origin.y, 0)
        eq(origin.onScreen, true); eq(origin.inViewport, true)
        local nearEdge = assert(g.world.projectToScreen(639.5, 479.5, 0))
        eq(nearEdge.onScreen, true); eq(nearEdge.inViewport, true)

        local rightEdge = assert(g.world.projectToScreen(640, 100, 0))
        eq(rightEdge.x, 640); eq(rightEdge.y, 100)
        eq(rightEdge.onScreen, true); eq(rightEdge.inViewport, false)
        local bottomEdge = assert(g.world.projectToScreen(100, 480, 0))
        eq(bottomEdge.x, 100); eq(bottomEdge.y, 480)
        eq(bottomEdge.onScreen, true); eq(bottomEdge.inViewport, false)
        local leftOutside = assert(g.world.projectToScreen(-0.5, 10, 0))
        eq(leftOutside.x, -0.5); eq(leftOutside.y, 10)
        eq(leftOutside.onScreen, true); eq(leftOutside.inViewport, false)
        local aboveOutside = assert(g.world.projectToScreen(10, -0.5, 0))
        eq(aboveOutside.x, 10); eq(aboveOutside.y, -0.5)
        eq(aboveOutside.onScreen, true); eq(aboveOutside.inViewport, false)
        local forwardOff = assert(g.world.projectToScreen(900, 250, 0))
        eq(forwardOff.x, 900); eq(forwardOff.y, 250)
        eq(forwardOff.onScreen, true); eq(forwardOff.inViewport, false)

        -- A false native result wins even when the output looks in-bounds.
        local behindInBounds = assert(g.world.projectToScreen(-1, 0, 0))
        eq(behindInBounds.x, 320); eq(behindInBounds.y, 240)
        eq(behindInBounds.onScreen, false); eq(behindInBounds.inViewport, false)
        local behindOffscreen = assert(g.world.projectToScreen(-2, 0, 0))
        eq(behindOffscreen.x, -12); eq(behindOffscreen.y, 650)
        eq(behindOffscreen.onScreen, false); eq(behindOffscreen.inViewport, false)
        local behindOrigin = assert(g.world.projectToScreen(-3, 0, 0))
        eq(behindOrigin.x, 0); eq(behindOrigin.y, 0)
        eq(behindOrigin.onScreen, false); eq(behindOrigin.inViewport, false)

        viewportW, viewportH = 1, 1
        local tinyIn = assert(g.world.projectToScreen(0, 0, 0))
        eq(tinyIn.onScreen, true); eq(tinyIn.inViewport, true)
        local tinyOut = assert(g.world.projectToScreen(1, 0, 0))
        eq(tinyOut.onScreen, true); eq(tinyOut.inViewport, false)

        eq(calls.project, 13); eq(calls.viewport, 13)

        local nilPoint, invalidErr = g.world.projectToScreen(0, 0, nil)
        eq(nilPoint, nil); T.contains(invalidErr, "finite")
        local nanPoint, nanErr = g.world.projectToScreen(0, 0, 0 / 0)
        eq(nanPoint, nil); T.contains(nanErr, "finite")
        local infPoint, infErr = g.world.projectToScreen(0, 1 / 0, 0)
        eq(infPoint, nil); T.contains(infErr, "finite")
        local ninfPoint, ninfErr = g.world.projectToScreen(0, 0, -1 / 0)
        eq(ninfPoint, nil); T.contains(ninfErr, "finite")
        eq(calls.project, 13); eq(calls.viewport, 13)
    end)
end)

test("world: projectToScreen fails soft on invalid viewports and recovers", function()
    local calls = { project = 0, viewport = 0 }
    local pc = obj("BP_PlayerController_MainGame_C")
    pc.ProjectWorldLocationToScreen = function(self, world)
        calls.project = calls.project + 1
        return true, { X = 12, Y = 34 }
    end

    withProjector(pc, function(g, m)
        local function setGetter(getter)
            setmetatable(pc, nil)
            pc.GetViewportSize = getter
        end
        local function reject(setup, expected)
            setup()
            local beforeProject = calls.project
            local point, err = g.world.projectToScreen(0, 0, 0)
            eq(point, nil)
            T.contains(err, "viewport")
            if expected then T.contains(err, expected) end
            eq(calls.project, beforeProject, "invalid viewport must not call native projection")
        end

        reject(function() setGetter(nil) end, "GetViewportSize")
        reject(function() setGetter("640x480") end, "GetViewportSize")
        reject(function()
            pc.GetViewportSize = nil
            setmetatable(pc, { __index = function(_, key)
                if key == "GetViewportSize" then error("viewport getter boom") end
            end })
        end, "lookup failed")
        reject(function()
            setGetter(function()
                calls.viewport = calls.viewport + 1
                error("viewport call boom")
            end)
        end, "viewport call boom")
        reject(function() setGetter(function() return nil end) end, "GetViewportSize")
        reject(function() setGetter(function() return nil, 640 end) end, "GetViewportSize")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return "nope" end)
        end, "GetViewportSize")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, "640", 480 end)
        end, "GetViewportSize")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, {}, 480 end)
        end, "GetViewportSize")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, 0 / 0, 480 end)
        end, "GetViewportSize")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, 640, 1 / 0 end)
        end, "GetViewportSize")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, -1 / 0, 480 end)
        end, "GetViewportSize")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, 0, 480 end)
        end, "no active viewport")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, 640, 0 end)
        end, "no active viewport")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, -640, 480 end)
        end, "no active viewport")
        reject(function()
            setGetter(function() calls.viewport = calls.viewport + 1; return nil, 640, -480 end)
        end, "no active viewport")

        setGetter(function()
            calls.viewport = calls.viewport + 1
            return nil, 640, 480
        end)
        local recovered = assert(g.world.projectToScreen(0, 0, 0))
        eq(recovered.x, 12); eq(recovered.y, 34)
        eq(recovered.onScreen, true); eq(recovered.inViewport, true)
        eq(calls.project, 1)

        m.enabled = false
        local disabled, disabledErr = g.world.projectToScreen(0, 0, 0)
        eq(disabled, nil); T.contains(disabledErr, "disabled")
    end)
end)

test("world: projectToScreen rejects malformed or nonfinite projection results and recovers", function()
    local calls = { project = 0, viewport = 0 }
    local pc = obj("BP_PlayerController_MainGame_C")
    pc.GetViewportSize = function()
        calls.viewport = calls.viewport + 1
        return nil, 640, 480
    end

    withProjector(pc, function(g)
        local function setProject(fn)
            setmetatable(pc, nil)
            pc.ProjectWorldLocationToScreen = fn
        end
        local function reject(setup, expected)
            setProject(nil)
            setmetatable(pc, nil)
            setup()
            local point, err = g.world.projectToScreen(0, 0, 0)
            eq(point, nil)
            T.contains(err, expected)
        end

        reject(function() end, "ProjectWorldLocationToScreen")
        reject(function()
            setProject(nil)
            setmetatable(pc, { __index = function(_, key)
                if key == "ProjectWorldLocationToScreen" then
                    error("projection getter boom")
                end
            end })
        end, "lookup failed")
        reject(function()
            setProject(function()
                calls.project = calls.project + 1
                error("projection call boom")
            end)
        end, "projection call boom")
        reject(function()
            setProject(function() calls.project = calls.project + 1; return nil, { X = 10, Y = 20 } end)
        end, "invalid result")
        reject(function()
            setProject(function() calls.project = calls.project + 1; return "yes", { X = 10, Y = 20 } end)
        end, "invalid result")
        reject(function()
            setProject(function() calls.project = calls.project + 1; return true, nil end)
        end, "no screen position")
        reject(function()
            setProject(function() calls.project = calls.project + 1; return false, nil end)
        end, "no screen position")
        reject(function()
            setProject(function() calls.project = calls.project + 1; return true, {} end)
        end, "invalid screen position")
        reject(function()
            setProject(function() calls.project = calls.project + 1; return true, { X = 10 } end)
        end, "invalid screen position")
        reject(function()
            setProject(function()
                calls.project = calls.project + 1; return true, { X = "10", Y = 20 }
            end)
        end, "invalid screen position")
        reject(function()
            setProject(function()
                calls.project = calls.project + 1; return true, { X = 0 / 0, Y = 20 }
            end)
        end, "invalid screen position")
        reject(function()
            setProject(function()
                calls.project = calls.project + 1; return true, { X = 10, Y = 1 / 0 }
            end)
        end, "invalid screen position")
        reject(function()
            setProject(function()
                calls.project = calls.project + 1; return true, { X = -1 / 0, Y = 20 }
            end)
        end, "invalid screen position")
        reject(function()
            setProject(function()
                calls.project = calls.project + 1; return true, { X = 10, Y = 0 / 0 }
            end)
        end, "invalid screen position")
        reject(function()
            setProject(function()
                calls.project = calls.project + 1; return false, { X = 0 / 0, Y = 20 }
            end)
        end, "invalid screen position")
        reject(function()
            setProject(function()
                calls.project = calls.project + 1; return true, "not a vector"
            end)
        end, "invalid screen position")

        setProject(function()
            calls.project = calls.project + 1
            return false, { X = 320, Y = 240 }
        end)
        local nativeFalse = assert(g.world.projectToScreen(0, 0, 0))
        eq(nativeFalse.x, 320); eq(nativeFalse.y, 240)
        eq(nativeFalse.onScreen, false); eq(nativeFalse.inViewport, false)

        setProject(function()
            calls.project = calls.project + 1
            return true, { X = 10, Y = 20 }
        end)
        local recovered = assert(g.world.projectToScreen(0, 0, 0))
        eq(recovered.x, 10); eq(recovered.y, 20)
        eq(recovered.onScreen, true); eq(recovered.inViewport, true)
    end)
end)

test("world: projectToScreen soft-fails without a player controller", function()
    withGlobals({
        FindFirstOf = function() return nil end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
    }, function()
        local m = { id = "NoController", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        local nilPoint, err = g.world.projectToScreen(0, 0, 0)
        eq(nilPoint, nil); T.contains(err, "controller")
    end)
end)
