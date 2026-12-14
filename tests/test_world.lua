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
    local _, err = worldMod.pure.normalizePostProcess({ nope = 1 }); T.contains(err, "unknown")
    local _, err2 = worldMod.pure.normalizePostProcess({ bloom = "x" }); T.contains(err2, "number")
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

test("world: drunk writes an actor level and weighted blendables, reset restores", function()
    local function material(n)
        return obj("MI_PostProcess_Drunk_0" .. n .. ".MI_PostProcess_Drunk_0" .. n)
    end
    local entries = {}
    for i = 0, 4 do entries[#entries + 1] = { Object = material(i), Weight = (i == 0) and 1 or 0 } end
    local settings = { WeightedBlendables = { Array = array(entries) } }
    local actor = obj("BP_DrunkEffectPostProcess_C", { DrunkLevel = 0, PostProcessSettings = settings })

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
        eq(actor.DrunkLevel, 2)
        eq(entries[1].Weight, 0); eq(entries[2].Weight, 0); eq(entries[3].Weight, 1); eq(entries[5].Weight, 0)
        eq(g.fx.drunk(false), true)
        eq(actor.DrunkLevel, 0); eq(entries[1].Weight, 1); eq(entries[3].Weight, 0)
        eq(g.fx.reset(), true)
        eq(actor.DrunkLevel, 0); eq(entries[1].Weight, 1)
        eq(select(2, g.fx.drunk(9)) ~= nil, true)
    end)
end)

test("world: drunk falls back to material scalar parameters", function()
    local mat = obj("MaterialInstanceDynamic", { -- name contains the token below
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

test("world: freeCamera possesses a spectator and restores the pawn", function()
    local pawn = obj("BP_Player_C")
    local spectator = obj("SpectatorPawn")
    local current = pawn
    local pc = obj("BCS_PlayerController", { Pawn = pawn, SpectatorPawn = spectator })
    pc.Possess = function(self, target) current = target; return true end

    withGlobals({
        FindFirstOf = function(cls)
            if cls == "World" then return obj("World") end
            if cls == "BCS_PlayerController" then return pc end
            return nil
        end,
        FindAllOf = function() return {} end,
        StaticFindObject = function() return nil end,
        ExecuteInGameThread = function(fn) fn() end,
    }, function()
        local m = { id = "FreeCamTest", enabled = true, cleanups = {} }
        local g = worldMod.forMod(m, {}, {})
        eq(g.world.freeCamera(true), true); eq(current, spectator)
        eq(g.world.freeCamera(false), true); eq(current, pawn)
        eq(g.world.freeCamera(true), true); eq(current, spectator)
        T.truthy(ownership.drain(m.cleanups)); eq(current, pawn)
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
