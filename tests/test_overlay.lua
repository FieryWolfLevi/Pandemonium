-- Tests for api.overlay (pure helpers + mock UE5 runtime) and Mod.assets.overlay integration.
local overlay = require("api.overlay")
local assets = require("api.assets")
local fs = require("core.fs")
local eq, test = T.eq, T.test

local function vec(x, y, z) return { X = x, Y = y, Z = z } end
local function close(a, b, eps)
    eps = eps or 1e-4
    if math.abs(a - b) > eps then
        error(string.format("expected %g ≈ %g (diff %g > %g)", a, b, math.abs(a - b), eps), 2)
    end
end

test("overlay: extractMovieStem handles urls, paths, extensions and query strings", function()
    eq(overlay.extractMovieStem("T_FAM_DRINK_A_TYPEA_01"), "T_FAM_DRINK_A_TYPEA_01")
    eq(overlay.extractMovieStem("file://Z:/game/Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEC_07.mp4"), "T_FAM_STANDBY_A_TYPEC_07")
    eq(overlay.extractMovieStem("/Game/Bacchus/Movie/Fam/t_fam_cheers_a_typea.mp4?loop=1"), "T_FAM_CHEERS_A_TYPEA")
    eq(overlay.extractMovieStem(""), nil)
    eq(overlay.extractMovieStem(nil), nil)
end)

test("overlay: normalizeTarget handles video stems and image package paths", function()
    local v = assert(overlay.normalizeTarget("Content/Bacchus/Movie/Fam/T_FAM_DRINK_A_TYPEA_01.mp4", "video"))
    eq(v.stem, "T_FAM_DRINK_A_TYPEA_01")
    eq(v.path, nil)

    local img = assert(overlay.normalizeTarget("Content/Bacchus/Art/Character/Fam/Texture/T_FAM_STAND/T_FAM_STAND1_I_TYPEA.png", "image"))
    eq(img.stem, "T_FAM_STAND1_I_TYPEA")
    eq(img.path, "/game/bacchus/art/character/fam/texture/t_fam_stand/t_fam_stand1_i_typea")

    local bare = assert(overlay.normalizeTarget("T_FAM_STAND2_I_TYPEA", "image"))
    eq(bare.stem, "T_FAM_STAND2_I_TYPEA")
    eq(bare.path, nil)

    local bad, err = overlay.normalizeTarget("", "video")
    eq(bad, nil); T.contains(err, "empty")
end)

test("overlay: resolveZOrder validates bounds and defaults to 1", function()
    eq(overlay.resolveZOrder(nil), 1)
    eq(overlay.resolveZOrder({}), 1)
    eq(overlay.resolveZOrder({ zOrder = 5 }), 5)
    local z, err = overlay.resolveZOrder({ zOrder = 0 })
    eq(z, nil); T.contains(err, "between 0")
    z, err = overlay.resolveZOrder({ zOrder = -1 })
    eq(z, nil); T.contains(err, "between 0")
    z, err = overlay.resolveZOrder({ zOrder = 1001 })
    eq(z, nil); T.contains(err, "between 0")
    z, err = overlay.resolveZOrder({ zOrder = "high" })
    eq(z, nil); T.contains(err, "finite")
    z, err = overlay.resolveZOrder({ zOrder = math.huge })
    eq(z, nil); T.contains(err, "finite")
end)

test("overlay: depthForZOrder separates stacked layers monotonically", function()
    close(overlay.depthForZOrder(1), 0.5)
    close(overlay.depthForZOrder(2), 1.0)
    close(overlay.depthForZOrder(3), 1.5)
end)

test("overlay: shouldSeekSync triggers only beyond threshold", function()
    eq(overlay.shouldSeekSync(10000000, 10500000), false)
    eq(overlay.shouldSeekSync(10000000, 11200000), false)
    eq(overlay.shouldSeekSync(10000000, 11200001), true)
    eq(overlay.shouldSeekSync(10000000, 8799999), true)
    eq(overlay.shouldSeekSync(nil, 10000000), false)
    eq(overlay.shouldSeekSync(10000000, nil), false)
end)

test("overlay: needsCameraFacingRelayout detects planes facing away from camera", function()
    eq(overlay.needsCameraFacingRelayout(vec(0, -244, 170), vec(0, 1, 0), vec(0, 0, 170)), false)
    eq(overlay.needsCameraFacingRelayout(vec(0, -244, 170), vec(0, -1, 0), vec(0, 0, 170)), true)
    eq(overlay.needsCameraFacingRelayout(nil, vec(0, -1, 0), vec(0, 0, 170)), false)
    eq(overlay.needsCameraFacingRelayout(vec(0, -244, 170), nil, vec(0, 0, 170)), false)
    eq(overlay.needsCameraFacingRelayout(vec(0, -244, 170), vec(0, -1, 0), nil), false)
end)

test("overlay: spriteStemFromKeyFrames resolves per-frame sprite names and strips _Sprite", function()
    local function mockNamed(name)
        return {
            IsValid = function() return true end,
            GetFName = function() return { ToString = function() return name end } end,
            GetFullName = function() return "PaperSprite /Game/" .. name .. "." .. name end,
        }
    end
    local spr2 = mockNamed("IgnoredSprite")
    spr2.BakedSourceTexture = mockNamed("T_FAM_RESULT_A_TYPEA_01_BACK_0010")
    local kfs = {
        { FrameRun = 2, Sprite = mockNamed("T_FAM_RESULT_A_TYPEA_01_BACK_0001_Sprite") },
        { FrameRun = 3, Sprite = spr2 },
    }
    eq(overlay.spriteStemFromKeyFrames(kfs, 0), "T_FAM_RESULT_A_TYPEA_01_BACK_0001")
    eq(overlay.spriteStemFromKeyFrames(kfs, 1), "T_FAM_RESULT_A_TYPEA_01_BACK_0001")
    eq(overlay.spriteStemFromKeyFrames(kfs, 2), "T_FAM_RESULT_A_TYPEA_01_BACK_0010")
    eq(overlay.spriteStemFromKeyFrames(kfs, 4), "T_FAM_RESULT_A_TYPEA_01_BACK_0010")
    eq(overlay.spriteStemFromKeyFrames(kfs, 99), "T_FAM_RESULT_A_TYPEA_01_BACK_0010")
    eq(overlay.spriteStemFromKeyFrames({}, 0), nil)
end)

test("overlay: sameWorldKey matches streaming sublevels and rejects Boot vs MainGame", function()
    eq(overlay.sameWorldKey("0x1000", "world_ptr", "0x1000", "world_ptr"), true)
    eq(overlay.sameWorldKey("0x1000", "world_ptr", "0x2000", "world_ptr"), false)
    eq(overlay.sameWorldKey("/Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame", "full",
        "/Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_SearchMode_Fam", "full"), true)
    eq(overlay.sameWorldKey("LV_Sandbox_MainGame", "level", "LV_Sandbox_MainGame", "level"), true)
    eq(overlay.sameWorldKey("Boot", "level", "LV_Sandbox_MainGame", "level"), false)
    eq(overlay.sameWorldKey("/Game/Bacchus/Maps/Boot", "full",
        "/Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_SearchMode_Fam", "full"), false)
    eq(overlay.sameWorldKey(nil, nil, "LV_Sandbox_MainGame", "level"), true)
end)

test("overlay: computeFullFrameRelativeTransform avoids scZ=0.0005 singularity", function()
    local planeBasis = {
        center = vec(0, -244, 106.8),
        ax = vec(0, 1, 0), ay = vec(0, 0, 1), az = vec(1, 0, 0),
        rightVec = vec(0, 1, 0), vertVec = vec(0, 0, 1), normalVec = vec(1, 0, 0),
        horizLen = 111.0, vertLen = 215.6,
        scX = 1.11, scY = 2.156, scZ = 0.0005,
    }
    local parentBasis = {
        center = vec(0, -244, 0),
        ax = vec(1, 0, 0), ay = vec(0, 1, 0), az = vec(0, 0, 1),
        rightVec = vec(0, 1, 0), vertVec = vec(0, 0, 1), normalVec = vec(1, 0, 0),
        horizLen = 100, vertLen = 100,
        scX = 1, scY = 1, scZ = 1,
    }
    local rLoc, _, rScale = overlay.computeFullFrameRelativeTransform(planeBasis, parentBasis, 0.5)
    close(rLoc.X, 0.5)
    close(rLoc.Y, 0.0)
    close(rLoc.Z, 106.8)
    close(rScale.X, 1.11)
    close(rScale.Y, 2.156)
    close(rScale.Z, 1.0)
end)

test("overlay: register stacks multiple mods by zOrder and unregister cleans up cleanly", function()
    overlay._reset()
    local e1 = assert(overlay.register({ modId = "A", kind = "video", target = "T_FAM_DRINK_A_TYPEA_01", path = "/a.mp4", zOrder = 2 }))
    local e2 = assert(overlay.register({ modId = "B", kind = "video", target = "T_FAM_DRINK_A_TYPEA_01", path = "/b.mp4", zOrder = 1 }))
    local e3 = assert(overlay.register({ modId = "C", kind = "video", target = "T_FAM_DRINK_A_TYPEA_01", path = "/c.mp4", zOrder = 2 }))

    local active = overlay.selectActiveVideoOverlays("T_FAM_DRINK_A_TYPEA_01")
    eq(#active, 3)
    eq(active[1].modId, "B")
    eq(active[2].modId, "A")
    eq(active[3].modId, "C")

    eq(overlay.unregister(e1), true)
    eq(overlay.unregister(e1), false)
    active = overlay.selectActiveVideoOverlays("T_FAM_DRINK_A_TYPEA_01")
    eq(#active, 2)
    eq(active[1].modId, "B")
    eq(active[2].modId, "C")

    overlay._reset()
    eq(#overlay.selectActiveVideoOverlays("T_FAM_DRINK_A_TYPEA_01"), 0)
end)

----------------------------------------------------------------------------------------------
-- Mod.assets.overlay + replaceFromFolder({ overlay = true }) integration tests
----------------------------------------------------------------------------------------------
local function makeMockEnv()
    local env = { imported = {}, hooks = {}, spawned = {}, constructed = {}, midParams = {}, opened = {} }
    local saved = {}
    local names = {
        "ImportTexture", "StaticFindObject", "LoadAsset", "StaticConstructObject",
        "RegisterHook", "NotifyOnNewObject", "FindAllOf", "FindFirstOf",
        "ExecuteWithDelay", "ExecuteInGameThread", "FName",
    }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    env.restore = function()
        for _, n in ipairs(names) do rawset(_G, n, saved[n]) end
    end

    local function makeObj(cls, full)
        local o = { _cls = cls, _full = full, bHidden = false, bHiddenInGame = false, bVisible = true }
        function o:IsValid() return true end
        function o:GetFullName() return full end
        function o:GetFName() return { ToString = function() return full:match("([^%.]+)$") or full end } end
        function o:GetWorld() return env.world end
        function o:GetAddress() return tostring(o) end
        return o
    end

    env.world = makeObj("World", "World /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.LV_Sandbox_MainGame")
    env.gi = makeObj("GameInstance", "GameInstance /Game/Bacchus/BP_GI")
    env.gi.ReferencedObjects = { Add = function() end }
    env.world.OwningGameInstance = env.gi

    local gs = makeObj("GameplayStatics", "/Script/Engine.Default__GameplayStatics")
    function gs:GetCurrentLevelName() return "LV_Sandbox_MainGame" end
    function gs:GetPlayerCameraManager()
        return { GetCameraLocation = function() return vec(200, 0, 150) end }
    end
    function gs:BeginDeferredActorSpawnFromClass()
        local a = makeObj("StaticMeshActor", "/Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.StaticMeshActor_" .. (#env.spawned + 1))
        local comp = makeObj("StaticMeshComponent", a._full .. ".StaticMeshComponent0")
        function comp:SetMobility() end
        function comp:SetCollisionEnabled() end
        function comp:SetCastShadow() end
        function comp:SetStaticMesh() end
        function comp:SetVisibility() end
        function comp:SetHiddenInGame() end
        function comp:SetTranslucentSortPriority(p) comp.sortPriority = p end
        function comp:SetRelativeScale3D(s) comp.relScale = s end
        function comp:K2_SetRelativeLocationAndRotation(l, r) comp.relLoc, comp.relRot = l, r end
        function comp:CreateDynamicMaterialInstance(_, mat)
            local mid = makeObj("MaterialInstanceDynamic", "MID_" .. tostring(mat._full))
            function mid:SetTextureParameterValue(k, v)
                env.midParams[#env.midParams + 1] = { mat = mat._full, key = tostring(k), val = v }
            end
            function mid:SetScalarParameterValue(k, v)
                env.midParams[#env.midParams + 1] = { mat = mat._full, key = tostring(k), val = v }
            end
            return mid
        end
        function comp:SetMaterial(_, m) comp.mat = m end
        a.StaticMeshComponent = comp
        function a:SetActorEnableCollision() end
        function a:SetActorHiddenInGame(h) a.bHidden = h end
        function a:K2_AttachToComponent(parent) a.attachedTo = parent end
        function a:K2_DestroyActor() a.destroyed = true end
        env.spawned[#env.spawned + 1] = a
        return a
    end
    function gs:FinishSpawningActor(a) return a end

    local planeMesh = makeObj("StaticMesh", "/Engine/BasicShapes/Plane.Plane")
    local matChroma = makeObj("Material", "/Game/Bacchus/Art/Shared/BaseMaterial/BaseM_ChromaKey.BaseM_ChromaKey")
    local matSprite = makeObj("Material", "/Game/Bacchus/Art/Shared/BaseMaterial/BaseM_SpriteMaterial.BaseM_SpriteMaterial")
    local clsMP = makeObj("Class", "/Script/MediaAssets.MediaPlayer")
    local clsMT = makeObj("Class", "/Script/MediaAssets.MediaTexture")
    local clsSMA = makeObj("Class", "/Script/Engine.StaticMeshActor")
    local objs = {
        ["/Script/Engine.Default__GameplayStatics"] = gs,
        ["/Script/Engine.StaticMeshActor"] = clsSMA,
        ["/Script/MediaAssets.MediaPlayer"] = clsMP,
        ["/Script/MediaAssets.MediaTexture"] = clsMT,
        ["/Engine/BasicShapes/Plane.Plane"] = planeMesh,
        ["/Game/Bacchus/Art/Shared/BaseMaterial/BaseM_ChromaKey.BaseM_ChromaKey"] = matChroma,
        ["/Game/Bacchus/Art/Shared/BaseMaterial/BaseM_SpriteMaterial.BaseM_SpriteMaterial"] = matSprite,
    }

    local baseMp = makeObj("MediaPlayer", "/Game/Bacchus/Gameplay/Character/Fam/MP_MainGame_Fam_00.MP_MainGame_Fam_00")
    function baseMp:IsPlaying() return true end
    function baseMp:IsPaused() return false end
    function baseMp:IsLooping() return true end
    function baseMp:GetRate() return 1.0 end
    function baseMp:GetUrl() return "file://game/Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEC_07.mp4" end
    function baseMp:GetTime() return { Ticks = 5000000 } end
    objs["/Game/Bacchus/Gameplay/Character/Fam/MP_MainGame_Fam_00.MP_MainGame_Fam_00"] = baseMp

    local battle = makeObj("BP_BT0000_C", "/Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.BP_BT0000_C_1")
    local pm = makeObj("StaticMeshComponent", battle._full .. ".PlaneMovie")
    function pm:IsVisible() return true end
    function pm:K2_GetComponentLocation() return vec(0, -200, 170) end
    function pm:K2_GetComponentScale() return vec(1, 1, 1) end
    function pm:GetForwardVector() return vec(1, 0, 0) end
    function pm:GetRightVector() return vec(0, 1, 0) end
    function pm:GetUpVector() return vec(0, 0, 1) end
    battle.RootComponent = pm
    battle.PlaneMovie = pm
    env.battle = battle

    rawset(_G, "FName", function(s) return s end)
    rawset(_G, "ImportTexture", function(path)
        local tex = makeObj("Texture2D", "ImportedTex:" .. path)
        env.imported[#env.imported + 1] = tex
        return tex
    end)
    rawset(_G, "StaticFindObject", function(p) return objs[p] end)
    rawset(_G, "LoadAsset", function(p) return objs[p] end)
    rawset(_G, "StaticConstructObject", function(cls)
        local o = makeObj(cls._full, cls._full .. "_" .. (#env.constructed + 1))
        if cls == clsMP then
            function o:OpenFile(p) env.opened[#env.opened + 1] = p; return true end
            function o:OpenUrl(p) env.opened[#env.opened + 1] = p; return true end
            function o:Close() end
            function o:Play() end
            function o:Pause() end
            function o:Seek() end
            function o:IsPaused() return false end
            function o:GetRate() return 1.0 end
            function o:SetRate() end
            function o:SetLooping() end
            function o:GetTime() return { Ticks = 5000000 } end
        elseif cls == clsMT then
            function o:SetMediaPlayer(mp) o.mp = mp end
            function o:UpdateResource() end
        end
        env.constructed[#env.constructed + 1] = o
        return o
    end)
    rawset(_G, "RegisterHook", function(path, fn) env.hooks[path] = fn end)
    rawset(_G, "NotifyOnNewObject", function() end)
    rawset(_G, "FindAllOf", function(cls)
        if cls == "BP_BT0000_C" then return { battle } end
        return {}
    end)
    rawset(_G, "FindFirstOf", function(cls)
        if cls == "World" then return env.world end
        if cls == "GameInstance" then return env.gi end
        return nil
    end)
    rawset(_G, "ExecuteWithDelay", function() return true end)
    rawset(_G, "ExecuteInGameThread", function(fn) fn() end)
    return env
end

test("assets: overlay() opens #00FF00 video with BaseM_ChromaKey and restores cleanly", function()
    local env = makeMockEnv()
    local dir = T.tmpdir()
    local rel = "overlays/Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEC_07.mp4"
    T.write(dir .. rel, "mp4")
    assets._reset()
    local ok, err = pcall(function()
        local m = { id = "OverlayMod", dir = dir, enabled = true, cleanups = {} }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)

        local h, herr = Mod.assets.overlay(nil, rel, { zOrder = 2 })
        eq(herr, nil)
        T.truthy(h)
        eq(h.kind, "video")
        eq(h.overlay, true)
        eq(h.zOrder, 2)
        eq(h.target, "T_FAM_STANDBY_A_TYPEC_07")
        eq(#env.opened, 1)
        T.contains(env.opened[1], "T_FAM_STANDBY_A_TYPEC_07.mp4")

        local foundMT, mtNewStyle = false, nil
        for _, obj in ipairs(env.constructed) do
            if obj._full and obj._full:find("MediaTexture", 1, true) then
                foundMT = true
                mtNewStyle = obj.NewStyleOutput
            end
        end
        T.truthy(foundMT, "expected MediaTexture construction")
        eq(mtNewStyle, true, "expected NewStyleOutput=true for Shipping builds")

        -- Repeated OnPlayNewMovie burst for the same clip must NOT restart OpenFile().
        local onPlay = env.hooks["/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C:OnPlayNewMovie"]
        T.truthy(onPlay, "expected OnPlayNewMovie hook")
        onPlay(env.battle, nil)
        onPlay(env.battle, nil)
        eq(#env.opened, 1)

        local foundChroma = false
        for _, p in ipairs(env.midParams) do
            if p.mat:find("BaseM_ChromaKey", 1, true) and p.key == "Texture00" then
                foundChroma = true
            end
        end
        T.truthy(foundChroma, "expected BaseM_ChromaKey Texture00 parameter binding")

        eq(h:restore(), true)
        eq(h:isActive(), false)
        eq(#env.spawned, 1)
        eq(env.spawned[1].bHidden, true)
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("assets: replaceFromFolder({ overlay = true }) accepts png/mp4, rejects audio/json", function()
    local env = makeMockEnv()
    local dir = T.tmpdir()
    T.write(dir .. "overlays/Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEC_07.mp4", "mp4")
    T.write(dir .. "overlays/Content/Bacchus/Art/Character/Fam/Texture/T_FAM_STAND/T_FAM_STAND1_I_TYPEA.png", "png")
    T.write(dir .. "overlays/voice/HELLO.ogg", "ogg")
    assets._reset()
    local ok, err = pcall(function()
        local m1 = { id = "ModA", dir = dir, enabled = true, cleanups = {} }
        local ModA = { log = { warn = function() end, info = function() end } }
        ModA.assets = assets.forMod(m1, { fs = fs }, ModA)

        local count, errs = ModA.assets.replaceFromFolder("overlays", { overlay = true, zOrder = 1 })
        eq(count, 2)
        T.truthy(type(errs) == "table" and #errs == 1)
        T.contains(errs[1], "only supports image")

        -- Second mod can stack on the same target without conflict!
        local m2 = { id = "ModB", dir = dir, enabled = true, cleanups = {} }
        local ModB = { log = { warn = function() end, info = function() end } }
        ModB.assets = assets.forMod(m2, { fs = fs }, ModB)
        local h2, h2err = ModB.assets.replace(nil, "overlays/Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEC_07.mp4", { overlay = true, zOrder = 3 })
        eq(h2err, nil)
        T.truthy(h2)
        eq(h2.overlay, true)
        eq(h2.zOrder, 3)

        -- Disabling ModA cleans up only ModA's overlays
        m1.enabled = false
        T.truthy(require("core.ownership").drain(m1.cleanups))
        eq(h2:isActive(), true)
        eq(ModB.assets.restoreAll(), 1)
        eq(h2:isActive(), false)
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("assets: replaceFromFolder({ overlay = true }) lazily imports PNGs on demand", function()
    local env = makeMockEnv()
    local delayed = {}
    rawset(_G, "ExecuteWithDelay", function(_, fn)
        delayed[#delayed + 1] = fn
        return true
    end)
    local dir = T.tmpdir()
    T.write(dir .. "overlays/Content/Bacchus/Art/Character/Fam/Texture/T_FAM_STAND/T_FAM_STAND1_I_TYPEA.png", "png")
    assets._reset()
    local ok, err = pcall(function()
        local m = { id = "LazyMod", dir = dir, enabled = true, cleanups = {} }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)

        local count, errs = Mod.assets.replaceFromFolder("overlays", { overlay = true })
        eq(count, 1)
        eq(errs, nil)
        eq(#env.imported, 0, "expected 0 eager ImportTexture calls at registration time")

        -- Register a live BP_LookPlayerCamera_C and trigger OnStartSearchMode to display the PNG.
        local search = {
            bHidden = false,
            IsValid = function() return true end,
            GetFullName = function() return "/Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_SearchMode_Fam.BP_LookPlayerCamera_C_1" end,
            GetFName = function() return { ToString = function() return "BP_LookPlayerCamera_C_1" end } end,
            GetWorld = function() return env.world end,
            GetAddress = function() return "search_1" end,
        }
        local plane = {
            bHiddenInGame = false, bVisible = true,
            IsValid = function() return true end,
            IsVisible = function() return true end,
            K2_GetComponentLocation = function() return vec(0, -244, 106.8) end,
            K2_GetComponentScale = function() return vec(1.11, 2.156, 0.0005) end,
            GetForwardVector = function() return vec(0, 1, 0) end,
            GetRightVector = function() return vec(0, 0, 1) end,
            GetUpVector = function() return vec(1, 0, 0) end,
        }
        local root = {
            bHiddenInGame = false, bVisible = true,
            IsValid = function() return true end,
            IsVisible = function() return true end,
            K2_GetComponentLocation = function() return vec(0, -244, 0) end,
            K2_GetComponentScale = function() return vec(1, 1, 1) end,
            GetForwardVector = function() return vec(1, 0, 0) end,
            GetRightVector = function() return vec(0, 1, 0) end,
            GetUpVector = function() return vec(0, 0, 1) end,
        }
        search.Plane = plane
        search.RootComponent = root
        local origFindAll = rawget(_G, "FindAllOf")
        rawset(_G, "FindAllOf", function(cls)
            if cls == "BP_LookPlayerCamera_C" then return { search } end
            return origFindAll(cls)
        end)
        local onStartSearch = env.hooks["/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C:OnStartSearchMode"]
        T.truthy(onStartSearch, "expected OnStartSearchMode hook")
        onStartSearch(env.battle)
        eq(#env.imported, 1, "expected PNG to import lazily on first display")
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("overlay: tickVideoSync does not Seek while MediaPlayer IsReady() is false", function()
    local env = makeMockEnv()
    local delayed, seeks = {}, 0
    rawset(_G, "ExecuteWithDelay", function(_, fn)
        delayed[#delayed + 1] = fn
        return true
    end)
    local origConstruct = rawget(_G, "StaticConstructObject")
    rawset(_G, "StaticConstructObject", function(cls)
        local o = origConstruct(cls)
        if cls._full:find("MediaPlayer", 1, true) then
            function o:IsReady() return false end
            function o:IsPlaying() return true end
            function o:Seek() seeks = seeks + 1 end
            function o:GetTime() return { Ticks = 0 } end
        end
        return o
    end)
    local dir = T.tmpdir()
    local rel = "overlays/Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEC_07.mp4"
    T.write(dir .. rel, "mp4")
    assets._reset()
    local ok, err = pcall(function()
        local m = { id = "SyncGuardMod", dir = dir, enabled = true, cleanups = {} }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)
        local h = assert(Mod.assets.overlay(nil, rel))
        eq(h.kind, "video")
        local pending = delayed
        delayed = {}
        for _, fn in ipairs(pending) do fn() end
        eq(seeks, 0, "must not call Seek when IsReady() is false")
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("overlay: world transition recreates MediaPlayer and MediaTexture (live and GC'd old actor)", function()
    local env = makeMockEnv()
    local worldA = {
        IsValid = function() return true end,
        GetFullName = function() return "World /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.LV_Sandbox_MainGame" end,
        GetAddress = function() return 0x1000 end,
        OwningGameInstance = env.gi,
    }
    local levelA = {
        IsValid = function() return true end,
        GetFullName = function() return "Level /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.LV_Sandbox_MainGame:PersistentLevel" end,
        GetOuter = function() return worldA end,
    }
    local worldB = {
        IsValid = function() return true end,
        GetFullName = function() return "World /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.LV_Sandbox_MainGame" end,
        GetAddress = function() return 0x2000 end,
        OwningGameInstance = env.gi,
    }
    local levelB = {
        IsValid = function() return true end,
        GetFullName = function() return "Level /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.LV_Sandbox_MainGame:PersistentLevel" end,
        GetOuter = function() return worldB end,
    }
    local curLevelObj = levelA
    env.world = worldA
    -- Simulate UE5 Shipping: AActor::GetWorld() is NOT reflected (returns nil); GetOuter() chain gives UWorld.
    function env.battle:GetWorld() return nil end
    function env.battle:GetOuter() return curLevelObj end
    function env.battle:GetAddress() return 0xAA01 end

    local closedCount = 0
    local origSF = rawget(_G, "StaticFindObject")
    local gs = origSF("/Script/Engine.Default__GameplayStatics")
    local origBegin = gs.BeginDeferredActorSpawnFromClass
    function gs:BeginDeferredActorSpawnFromClass(...)
        local a = origBegin(self, ...)
        local spawnLevel = curLevelObj
        function a:GetWorld() return nil end
        function a:GetOuter() return spawnLevel end
        return a
    end
    function gs:GetCurrentLevelName()
        return "LV_Sandbox_MainGame"
    end

    local mpList, mtList = {}, {}
    local origConstruct = rawget(_G, "StaticConstructObject")
    rawset(_G, "StaticConstructObject", function(cls)
        local o = origConstruct(cls)
        if cls._full:find("MediaPlayer", 1, true) then
            function o:Close() closedCount = closedCount + 1 end
            mpList[#mpList + 1] = o
        elseif cls._full:find("MediaTexture", 1, true) then
            o.boundMp = nil
            function o:SetMediaPlayer(mp) o.boundMp = mp end
            mtList[#mtList + 1] = o
        end
        return o
    end)

    local dir = T.tmpdir()
    local rel = "overlays/Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEC_07.mp4"
    T.write(dir .. rel, "mp4")
    assets._reset()
    local ok, err = pcall(function()
        local m = { id = "WorldMod", dir = dir, enabled = true, cleanups = {} }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)
        assert(Mod.assets.overlay(nil, rel))
        eq(#mpList, 1)
        eq(#mtList, 1)
        eq(mtList[1].NewStyleOutput, true)
        eq(mtList[1].boundMp, mpList[1])

        -- 1. Live old actor same-name level reload (LV_Sandbox_MainGame levelA/worldA -> levelB/worldB + new battle actor addr)
        curLevelObj = levelB
        env.world = worldB
        function env.battle:GetAddress() return 0xBB02 end
        local onPlay = env.hooks["/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C:OnPlayNewMovie"]
        T.truthy(onPlay)
        onPlay(env.battle, nil)
        eq(#mpList, 2, "expected new MediaPlayer after world change")
        eq(#mtList, 2, "expected new MediaTexture after world change")
        eq(mtList[2].NewStyleOutput, true)
        eq(mtList[2].boundMp, mpList[2])
        T.truthy(closedCount >= 1, "expected old MediaPlayer to be closed on destroySlot")

        -- 2. GC'd / invalidated old actor (OpenLevel destroyed actor before sameWorldActors ran)
        local lastSpawned = env.spawned[#env.spawned]
        function lastSpawned:IsValid() return false end
        local prevClosed = closedCount
        onPlay(env.battle, nil)
        eq(#mpList, 3, "expected new MediaPlayer when old slot actor was GC'd")
        eq(#mtList, 3, "expected new MediaTexture when old slot actor was GC'd")
        eq(mtList[3].NewStyleOutput, true)
        eq(mtList[3].boundMp, mpList[3])
        T.truthy(closedCount > prevClosed, "expected previous MediaPlayer to be closed on respawn")
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("overlay: temporary hide pauses without Close(), and reopen after Close() rebinds MT and MID", function()
    local env = makeMockEnv()
    local events, paused = {}, false
    local origConstruct = rawget(_G, "StaticConstructObject")
    rawset(_G, "StaticConstructObject", function(cls)
        local o = origConstruct(cls)
        if cls._full:find("MediaPlayer", 1, true) then
            function o:OpenFile(p) paused = false; events[#events + 1] = "open:" .. p; return true end
            function o:Close() paused = false; events[#events + 1] = "close" end
            function o:Pause() paused = true; events[#events + 1] = "pause" end
            function o:Play() paused = false; events[#events + 1] = "play" end
            function o:IsPaused() return paused end
        elseif cls._full:find("MediaTexture", 1, true) then
            function o:SetMediaPlayer(mp) o.mp = mp; events[#events + 1] = "bind" end
            function o:UpdateResource() events[#events + 1] = "update" end
        end
        return o
    end)

    local dir = T.tmpdir()
    local rel = "overlays/Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEC_07.mp4"
    T.write(dir .. rel, "mp4")
    assets._reset()
    local ok, err = pcall(function()
        local m = { id = "RebindMod", dir = dir, enabled = true, cleanups = {} }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)
        local h = assert(Mod.assets.overlay(nil, rel))

        -- 1. Temporary hide must Pause (NOT Close), and showing again must Play without reopening.
        events = {}
        env.battle.bHidden = true
        local onPlay = env.hooks["/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C:OnPlayNewMovie"]
        onPlay(env.battle, nil)
        local sawPause, sawClose = false, false
        for _, ev in ipairs(events) do
            if ev == "pause" then sawPause = true end
            if ev == "close" then sawClose = true end
        end
        eq(sawPause, true, "expected temporary hide to Pause MediaPlayer")
        eq(sawClose, false, "expected temporary hide NOT to Close MediaPlayer")

        events = {}
        env.battle.bHidden = false
        onPlay(env.battle, nil)
        local sawPlay, sawOpen = false, false
        for _, ev in ipairs(events) do
            if ev == "play" then sawPlay = true end
            if ev:sub(1, 5) == "open:" then sawOpen = true end
        end
        eq(sawPlay, true, "expected show to Play paused MediaPlayer")
        eq(sawOpen, false, "expected show NOT to reopen already-loaded clip")

        -- 2. Explicit restore (unregister) closes MediaPlayer; re-registering must rebind MT + MID before OpenFile().
        eq(h:restore(), true)
        events = {}
        env.midParams = {}
        assert(Mod.assets.overlay(nil, rel))
        local bindIdx, updateIdx, openIdx
        for i, ev in ipairs(events) do
            if ev == "bind" and not bindIdx then bindIdx = i end
            if ev == "update" and not updateIdx then updateIdx = i end
            if ev:sub(1, 5) == "open:" and not openIdx then openIdx = i end
        end
        T.truthy(bindIdx, "expected SetMediaPlayer rebind after Close()")
        T.truthy(updateIdx, "expected UpdateResource after Close()")
        T.truthy(openIdx, "expected OpenFile on reopen")
        T.truthy(bindIdx < openIdx and updateIdx < openIdx, "expected rebind & update before OpenFile()")
        local reboundMid = false
        for _, p in ipairs(env.midParams) do
            if p.key == "Texture00" or p.key == "Texture" then reboundMid = true end
        end
        eq(reboundMid, true, "expected MID texture parameter rebind after Close()")
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("overlay: tickBattleCheck auto-discovers streamed BP_LookPlayerCamera_C without OnStartSearchMode", function()
    local env = makeMockEnv()
    local timers = {}
    rawset(_G, "ExecuteWithDelay", function(ms, fn)
        timers[#timers + 1] = { ms = ms, fn = fn }
        return true
    end)

    local dir = T.tmpdir()
    T.write(dir .. "overlays/Content/Bacchus/Art/Character/Fam/Texture/T_FAM_STAND/T_FAM_STAND1_I_TYPEA.png", "png")
    assets._reset()
    local ok, err = pcall(function()
        local m = { id = "AutoBarMod", dir = dir, enabled = true, cleanups = {} }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)

        local count, errs = Mod.assets.replaceFromFolder("overlays", { overlay = true })
        eq(count, 1)
        eq(errs, nil)
        eq(#env.imported, 0, "expected 0 eager ImportTexture calls at registration time")

        -- Now simulate LV_Sandbox_SearchMode_Fam streaming in with BP_LookPlayerCamera_C.
        env.battle.bHidden = true
        local searchCls = {
            IsValid = function() return true end,
            GetFullName = function() return "BlueprintGeneratedClass /Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C" end,
            GetFName = function() return { ToString = function() return "BP_LookPlayerCamera_C" end } end,
        }
        local search = {
            bHidden = false,
            IsValid = function() return true end,
            GetFullName = function() return "/Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_SearchMode_Fam.BP_LookPlayerCamera_C_1" end,
            GetFName = function() return { ToString = function() return "BP_LookPlayerCamera_C_1" end } end,
            GetWorld = function() return env.world end,
            GetAddress = function() return 0x5555 end,
        }
        search.Plane = {
            bHiddenInGame = false, bVisible = true,
            IsValid = function() return true end,
            IsVisible = function() return true end,
            K2_GetComponentLocation = function() return vec(0, -244, 106.8) end,
            K2_GetComponentScale = function() return vec(1.11, 2.156, 0.0005) end,
            GetForwardVector = function() return vec(0, 1, 0) end,
            GetRightVector = function() return vec(0, 0, 1) end,
            GetUpVector = function() return vec(1, 0, 0) end,
        }
        search.RootComponent = {
            bHiddenInGame = false, bVisible = true,
            IsValid = function() return true end,
            IsVisible = function() return true end,
            K2_GetComponentLocation = function() return vec(0, -244, 0) end,
            K2_GetComponentScale = function() return vec(1, 1, 1) end,
            GetForwardVector = function() return vec(1, 0, 0) end,
            GetRightVector = function() return vec(0, 1, 0) end,
            GetUpVector = function() return vec(0, 0, 1) end,
        }
        local origSF = rawget(_G, "StaticFindObject")
        rawset(_G, "StaticFindObject", function(p)
            if p == "/Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C" then return searchCls end
            return origSF(p)
        end)
        local origFindAll = rawget(_G, "FindAllOf")
        rawset(_G, "FindAllOf", function(cls)
            if cls == "BP_LookPlayerCamera_C" then return { search } end
            return origFindAll(cls)
        end)

        -- Run ONLY the 250ms tickBattleCheck callback (not the 3000ms prewarm).
        local ranCheck = false
        for _, t in ipairs(timers) do
            if t.ms == 250 then
                ranCheck = true
                t.fn()
                break
            end
        end
        T.truthy(ranCheck, "expected 250ms tickBattleCheck timer to be scheduled")
        eq(#env.imported, 1, "expected tickBattleCheck to discover BP_LookPlayerCamera_C and load PNG")
        eq(#env.spawned, 1, "expected search overlay slot actor to spawn")

        -- Streaming sublevel stability: subsequent ticks for the same BP_LookPlayerCamera_C address
        -- must NOT respawn the slot actor even when slot actor outer is LV_Sandbox_MainGame.
        local spawnedWorld = {
            IsValid = function() return true end,
            GetFullName = function() return "World /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.LV_Sandbox_MainGame" end,
            GetAddress = function() return 0x1000 end,
        }
        local spawnedLevel = {
            IsValid = function() return true end,
            GetFullName = function() return "Level /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.PersistentLevel" end,
            GetOuter = function() return spawnedWorld end,
        }
        local s1 = env.spawned[1]
        function s1:GetWorld() return nil end
        function s1:GetOuter() return spawnedLevel end
        function search:GetWorld() return nil end
        local nextCheck = timers[#timers]
        nextCheck.fn()
        eq(#env.spawned, 1, "expected search slot NOT to respawn on streaming sublevel")
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("examples/PirateSpeak: registers pirate bundle, switches language, and loads overlays with overlay=true", function()
    local bundleArgs, setLang, folderCalls = nil, nil, {}
    local env = setmetatable({
        Mod = {
            dir = T_ROOT .. "/examples/PirateSpeak/",
            log = { info = function() end, warn = function() end, error = function() end },
            ui = { toast = function() end },
            text = {
                registerBundle = function(args)
                    bundleArgs = args
                    return { stats = function() return { overrides = 1447 } end }
                end,
                setLanguage = function(code)
                    setLang = code
                    return true
                end,
            },
            assets = {
                replaceFromFolder = function(folder, opts)
                    folderCalls[#folderCalls + 1] = { folder = folder, opts = opts }
                    return 50, nil
                end,
            },
        },
    }, { __index = _G })
    local chunk, lerr = loadfile(T_ROOT .. "/examples/PirateSpeak/main.lua", "t", env)
    T.truthy(chunk, lerr)
    chunk()
    T.truthy(bundleArgs, "expected registerBundle call")
    eq(bundleArgs.language.code, "pirate")
    eq(bundleArgs.files.pirate, "translations/pirate.json")
    eq(setLang, "pirate")
    eq(#folderCalls, 1)
    eq(folderCalls[1].folder, "overlays")
    eq(folderCalls[1].opts.overlay, true)
end)

---------------------------------------------------------------------------------------------------
-- pre-composited video overlay cache, strengthened media hooks, and fast search actor discovery
---------------------------------------------------------------------------------------------------

test("overlay cache: hit routes through media.replaceCachedOverlay without spawning 3D planes", function()
    local media = require("api.media")
    assets._reset()
    media._reset()
    overlay._reset()

    local tmp = T.tmpdir()
    local cacheDir = tmp .. "/cache/overlays/"
    local modDir = tmp .. "/Mods/PirateSpeak/"
    fs.mkdirs(cacheDir)
    fs.mkdirs(modDir .. "overlays")
    local relVideo = "overlays/T_FAM_STANDBY_A_TYPEA_03.mp4"
    local cachedName = "T_FAM_STANDBY_A_TYPEA_03_abcdef123456.mp4"
    local cachedAbs = cacheDir .. cachedName
    fs.write(modDir .. relVideo, "overlay-mp4")
    fs.write(cachedAbs, "composited-mp4")
    fs.write(cacheDir .. "index.json", require("core.json").encode({
        version = 1,
        videos = {
            T_FAM_STANDBY_A_TYPEA_03 = {
                file = cachedName,
                sha256 = "abcdef123456",
                sources = { { mod = "PirateSpeak", rel = relVideo, sha256 = "111" } },
            },
        },
    }))

    local origPath = "./Movies/T_FAM_STANDBY_A_TYPEA_03.mp4"
    local fakeSource = {
        FilePath = origPath,
        IsValid = function() return true end,
        GetFName = function() return { ToString = function() return "T_FAM_STANDBY_A_TYPEA_03" end } end,
        GetFullName = function() return "FileMediaSource /Game/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEA_03.T_FAM_STANDBY_A_TYPEA_03" end,
        GetAddress = function() return 0xBEEF01 end,
    }
    local savedPndm = rawget(_G, "PNDM")
    local savedFindAll = rawget(_G, "FindAllOf")
    local savedReg = rawget(_G, "RegisterHook")
    local hooks = {}
    _G.PNDM = { paths = { cache = tmp .. "/cache/" } }
    _G.FindAllOf = function(cls)
        if cls == "FileMediaSource" then return { fakeSource } end
        return {}
    end
    _G.RegisterHook = function(path, fn)
        hooks[path] = fn
        return true
    end

    local ok, err = pcall(function()
        local modRec = { id = "PirateSpeak", dir = modDir, enabled = true }
        local modLog = { info = function() end, warn = function() end, error = function() end }
        local facade = assets.forMod(modRec, { fs = fs }, { log = modLog })
        local h, herr = facade.overlay("Content/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEA_03.mp4", relVideo)
        T.truthy(h, herr)
        eq(h.cached, true)
        eq(h.overlay, true)
        eq(h.kind, "video")
        eq(fakeSource.FilePath, cachedAbs)
        -- No runtime 3D video overlay plane should be registered in api.overlay.
        eq(#overlay.selectActiveVideoOverlays("T_FAM_STANDBY_A_TYPEA_03"), 0)
        -- Strengthened hooks must be registered.
        T.truthy(hooks["/Script/MediaAssets.MediaPlayer:OpenSourceWithOptions"], "expected OpenSourceWithOptions hook")
        T.truthy(hooks["/Script/Bacchus.BCS_MediaPlayerHandler:OpenSource"], "expected BCS_MediaPlayerHandler:OpenSource hook")

        -- Hook redirects a freshly seen source even when invoked via OpenSourceWithOptions.
        local lateSource = {
            FilePath = origPath,
            IsValid = function() return true end,
            GetFName = function() return { ToString = function() return "T_FAM_STANDBY_A_TYPEA_03" end } end,
            GetFullName = function() return "FileMediaSource /Game/Bacchus/Movie/Fam/T_FAM_STANDBY_A_TYPEA_03.T_FAM_STANDBY_A_TYPEA_03" end,
            GetAddress = function() return 0xBEEF02 end,
        }
        hooks["/Script/MediaAssets.MediaPlayer:OpenSourceWithOptions"](nil, { get = function() return lateSource end })
        eq(lateSource.FilePath, cachedAbs)

        -- Restoring reverts both patched FileMediaSources.
        local rok, rerr = h:restore()
        T.truthy(rok, rerr)
        eq(fakeSource.FilePath, origPath)
        eq(lateSource.FilePath, origPath)
    end)

    _G.PNDM = savedPndm
    _G.FindAllOf = savedFindAll
    _G.RegisterHook = savedReg
    assets._reset()
    media._reset()
    overlay._reset()
    os.execute('rm -rf "' .. tmp .. '"')
    if not ok then error(err, 0) end
end)

test("overlay cache: refcounts shared cached video across two mods", function()
    local media = require("api.media")
    assets._reset()
    media._reset()
    overlay._reset()

    local tmp = T.tmpdir()
    local cacheDir = tmp .. "/cache/overlays/"
    local dirA = tmp .. "/Mods/ModA/"
    local dirB = tmp .. "/Mods/ModB/"
    fs.mkdirs(cacheDir)
    fs.mkdirs(dirA .. "overlays")
    fs.mkdirs(dirB .. "overlays")
    local rel = "overlays/T_FAM_SHARED.mp4"
    local cachedName = "T_FAM_SHARED_999999999999.mp4"
    local cachedAbs = cacheDir .. cachedName
    fs.write(dirA .. rel, "a")
    fs.write(dirB .. rel, "b")
    fs.write(cachedAbs, "composited")
    fs.write(cacheDir .. "index.json", require("core.json").encode({
        version = 1,
        videos = {
            T_FAM_SHARED = {
                file = cachedName,
                sha256 = "999999999999",
                sources = {
                    { mod = "ModA", rel = rel, sha256 = "aaa" },
                    { mod = "ModB", rel = rel, sha256 = "bbb" },
                },
            },
        },
    }))

    local origPath = "./Movies/T_FAM_SHARED.mp4"
    local fakeSource = {
        FilePath = origPath,
        IsValid = function() return true end,
        GetFName = function() return { ToString = function() return "T_FAM_SHARED" end } end,
        GetFullName = function() return "FileMediaSource /Game/Bacchus/Movie/Fam/T_FAM_SHARED.T_FAM_SHARED" end,
        GetAddress = function() return 0xCAFE01 end,
    }
    local savedPndm = rawget(_G, "PNDM")
    local savedFindAll = rawget(_G, "FindAllOf")
    _G.PNDM = { paths = { cache = tmp .. "/cache/" } }
    _G.FindAllOf = function(cls) return cls == "FileMediaSource" and { fakeSource } or {} end

    local ok, err = pcall(function()
        local logStub = { info = function() end, warn = function() end, error = function() end }
        local fA = assets.forMod({ id = "ModA", dir = dirA, enabled = true }, { fs = fs }, { log = logStub })
        local fB = assets.forMod({ id = "ModB", dir = dirB, enabled = true }, { fs = fs }, { log = logStub })
        local hA = assert(fA.overlay("T_FAM_SHARED", rel))
        local hB = assert(fB.overlay("T_FAM_SHARED", rel))
        eq(hA.cached, true)
        eq(hB.cached, true)
        eq(fakeSource.FilePath, cachedAbs)

        assert(hA:restore())
        eq(fakeSource.FilePath, cachedAbs, "ModB still active; source must stay patched")

        assert(hB:restore())
        eq(fakeSource.FilePath, origPath, "all mods restored; source must revert")
    end)

    _G.PNDM = savedPndm
    _G.FindAllOf = savedFindAll
    assets._reset()
    media._reset()
    overlay._reset()
    os.execute('rm -rf "' .. tmp .. '"')
    if not ok then error(err, 0) end
end)

test("overlay cache: miss falls back to runtime api.overlay registration", function()
    local media = require("api.media")
    assets._reset()
    media._reset()
    overlay._reset()

    local tmp = T.tmpdir()
    local modDir = tmp .. "/Mods/SoloMod/"
    fs.mkdirs(modDir .. "overlays")
    local rel = "overlays/T_FAM_MISS.mp4"
    fs.write(modDir .. rel, "overlay")

    local savedPndm = rawget(_G, "PNDM")
    _G.PNDM = { paths = { cache = tmp .. "/nonexistent_cache/" } }

    local ok, err = pcall(function()
        local logStub = { info = function() end, warn = function() end, error = function() end }
        local f = assets.forMod({ id = "SoloMod", dir = modDir, enabled = true }, { fs = fs }, { log = logStub })
        local h = assert(f.overlay("T_FAM_MISS", rel))
        eq(h.cached, nil)
        eq(h.overlay, true)
        eq(#overlay.selectActiveVideoOverlays("T_FAM_MISS"), 1)
        assert(h:restore())
    end)

    _G.PNDM = savedPndm
    assets._reset()
    media._reset()
    overlay._reset()
    os.execute('rm -rf "' .. tmp .. '"')
    if not ok then error(err, 0) end
end)

test("overlay: findSearchActorFast uses GameplayStatics:GetActorOfClass", function()
    overlay._reset()
    local searchActor = {
        IsValid = function() return true end,
        GetAddress = function() return 0x5EA8C1 end,
        bIsEditorOnlyActor = false,
    }
    local fakeClass = { IsValid = function() return true end, GetAddress = function() return 0xC1A551 end }
    local fakePc = { IsValid = function() return true end, GetFullName = function() return "BP_PlayerController_MainGame_C /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.BP_PlayerController_MainGame_C_1" end }
    local fakeGs = {
        IsValid = function() return true end,
        GetActorOfClass = function(_, ctx, cls)
            if ctx == fakePc and cls == fakeClass then
                return searchActor
            end
            return nil
        end,
    }

    local savedSf = rawget(_G, "StaticFindObject")
    local savedFindFirst = rawget(_G, "FindFirstOf")
    local savedFindAll = rawget(_G, "FindAllOf")
    _G.StaticFindObject = function(path)
        if path == "/Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C" then
            return fakeClass
        end
        if path == "/Script/Engine.Default__GameplayStatics" then
            return fakeGs
        end
        return nil
    end
    _G.FindFirstOf = function(cls)
        if cls == "PlayerController" then return fakePc end
        return nil
    end
    _G.FindAllOf = function(cls)
        if cls == "PlayerController" then return { fakePc } end
        return {} -- Simulate GUObjectArray sweep not having reached BP_LookPlayerCamera_C yet.
    end

    local ok, err = pcall(function()
        local found = overlay._findSearchActorFast()
        eq(found, searchActor)
    end)

    _G.StaticFindObject = savedSf
    _G.FindFirstOf = savedFindFirst
    _G.FindAllOf = savedFindAll
    overlay._reset()
    if not ok then error(err, 0) end
end)

test("overlay: findSearchActorFast skips stale Boot and _Backup worlds and queries live MainGame world", function()
    overlay._reset()
    local searchActor = {
        IsValid = function() return true end,
        GetAddress = function() return 0x5EA8C2 end,
        GetFullName = function() return "BP_LookPlayerCamera_C /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.BP_LookPlayerCamera_C_1" end,
    }
    local bootWorld = {
        IsValid = function() return true end,
        GetAddress = function() return 0xB00701 end,
        GetFullName = function() return "World /Game/Bacchus/Maps/Boot.Boot" end,
    }
    local backupWorld = {
        IsValid = function() return true end,
        GetAddress = function() return 0xBACC01 end,
        GetFullName = function() return "World /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame_Light_Search_Backup.LV_Sandbox_MainGame_Light_Search_Backup" end,
    }
    local mainWorld = {
        IsValid = function() return true end,
        GetAddress = function() return 0x6A3E01 end,
        GetFullName = function() return "World /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.LV_Sandbox_MainGame" end,
    }
    local bootPc = {
        IsValid = function() return true end,
        GetAddress = function() return 0xB00702 end,
        GetFullName = function() return "BP_PlayerController_Boot_C /Game/Bacchus/Maps/Boot.Boot.PersistentLevel.BP_PlayerController_Boot_C_0" end,
    }
    local fakeClass = { IsValid = function() return true end, GetAddress = function() return 0xC1A552 end }
    local queried = {}
    local loadCalls = 0
    local fakeGs = {
        IsValid = function() return true end,
        GetActorOfClass = function(_, ctx, cls)
            queried[#queried + 1] = ctx
            if ctx == mainWorld and cls == fakeClass then
                return searchActor
            end
            return nil
        end,
    }

    local savedSf = rawget(_G, "StaticFindObject")
    local savedLoad = rawget(_G, "LoadAsset")
    local savedFindFirst = rawget(_G, "FindFirstOf")
    local savedFindAll = rawget(_G, "FindAllOf")
    local worlds = { bootWorld, backupWorld }
    _G.StaticFindObject = function(path)
        if path == "/Script/Engine.Default__GameplayStatics" then return fakeGs end
        return nil
    end
    _G.LoadAsset = function(path)
        if path == "/Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C" then
            loadCalls = loadCalls + 1
            return fakeClass
        end
        return nil
    end
    _G.FindFirstOf = function(cls)
        if cls == "PlayerController" then return bootPc end
        return nil
    end
    _G.FindAllOf = function(cls)
        if cls == "World" then return worlds end
        return {}
    end

    local ok, err = pcall(function()
        -- Boot + _Backup only: must NOT call LoadAsset prematurely.
        eq(overlay._findSearchActorFast(), nil)
        eq(loadCalls, 0, "expected _Backup world not to trigger LoadAsset")

        -- Once live MainGame world is present: load class and query MainGame first.
        worlds = { bootWorld, backupWorld, mainWorld }
        local found = overlay._findSearchActorFast()
        eq(found, searchActor)
        eq(loadCalls, 1)
        eq(queried[1], mainWorld, "expected live MainGame world to be queried before Boot/_Backup/PC")
    end)

    _G.StaticFindObject = savedSf
    _G.LoadAsset = savedLoad
    _G.FindFirstOf = savedFindFirst
    _G.FindAllOf = savedFindAll
    overlay._reset()
    if not ok then error(err, 0) end
end)

test("overlay: syncSearchOverlays re-layouts when camera appears or plane rotates and trickle-prewarms", function()
    local env = makeMockEnv()
    local delayed = {}
    rawset(_G, "ExecuteWithDelay", function(_, fn)
        delayed[#delayed + 1] = fn
        return true
    end)
    local dir = T.tmpdir()
    local standRel = "overlays/Content/Bacchus/Art/Character/Fam/Texture/T_FAM_STAND/T_FAM_STAND1_I_TYPEA.png"
    local flipRel = "overlays/Content/Bacchus/Art/Character/Fam/Texture/T_FAM_RESULT_A_TYPEB_01/BACK/T_FAM_RESULT_A_TYPEB_01_BACK_0001.png"
    T.write(dir .. standRel, "png1")
    T.write(dir .. flipRel, "png2")
    assets._reset()
    overlay._reset()

    local upVec = vec(1, 0, 0)
    local camLoc = nil
    local layoutCalls = 0
    local search = {
        bHidden = false,
        IsValid = function() return true end,
        GetFullName = function() return "/Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_SearchMode_Fam.BP_LookPlayerCamera_C_1" end,
        GetWorld = function() return env.world end,
        GetAddress = function() return 0x5EA8C3 end,
    }
    local plane = {
        bHiddenInGame = false, bVisible = true,
        IsValid = function() return true end,
        IsVisible = function() return true end,
        K2_GetComponentLocation = function() return vec(0, -244, 106.8) end,
        K2_GetComponentScale = function() return vec(1.11, 2.156, 0.0005) end,
        GetForwardVector = function() return vec(0, 1, 0) end,
        GetRightVector = function() return vec(0, 0, 1) end,
        GetUpVector = function() return upVec end,
    }
    local root = {
        bHiddenInGame = false, bVisible = true,
        IsValid = function() return true end,
        IsVisible = function() return true end,
        K2_GetComponentLocation = function() return vec(0, -244, 0) end,
        K2_GetComponentScale = function() return vec(1, 1, 1) end,
        GetForwardVector = function() return vec(1, 0, 0) end,
        GetRightVector = function() return vec(0, 1, 0) end,
        GetUpVector = function() return vec(0, 0, 1) end,
    }
    search.Plane = plane
    search.RootComponent = root

    local origSF = rawget(_G, "StaticFindObject")
    local gs = origSF("/Script/Engine.Default__GameplayStatics")
    gs.GetPlayerCameraManager = function()
        if not camLoc then return nil end
        return { IsValid = function() return true end, GetCameraLocation = function() return camLoc end }
    end
    local origBegin = gs.BeginDeferredActorSpawnFromClass
    function gs:BeginDeferredActorSpawnFromClass(...)
        local a = origBegin(self, ...)
        local origSet = a.StaticMeshComponent.K2_SetRelativeLocationAndRotation
        function a.StaticMeshComponent:K2_SetRelativeLocationAndRotation(...)
            layoutCalls = layoutCalls + 1
            return origSet(self, ...)
        end
        return a
    end
    local origFindAll = rawget(_G, "FindAllOf")
    rawset(_G, "FindAllOf", function(cls)
        if cls == "BP_LookPlayerCamera_C" then return { search } end
        return origFindAll(cls)
    end)

    local ok, err = pcall(function()
        local m = { id = "PrewarmMod", dir = dir, enabled = true, cleanups = {} }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)
        eq((Mod.assets.replaceFromFolder("overlays", { overlay = true })), 2)

        -- Attach while camera is nil (awaitingCamera = true)
        local onStartSearch = env.hooks["/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C:OnStartSearchMode"]
        onStartSearch(env.battle)
        eq(layoutCalls, 1)

        -- Repeat with camera still nil -> no extra relayout
        local beforeCam = layoutCalls
        onStartSearch = env.hooks["/Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C:ReceiveBeginPlay"]
        -- Trigger battle tick check via delayed callbacks to test awaitingCamera + trickle prewarm
        local function drainOneBatch()
            local batch = delayed
            delayed = {}
            for _, fn in ipairs(batch) do fn() end
        end
        -- First batch runs initial burst & prewarm step 1 (loads standing sprite already loaded, schedules flipbook)
        drainOneBatch()
        local afterFirst = layoutCalls
        -- Camera appears -> next tick must relayout
        camLoc = vec(0, -100, 120)
        drainOneBatch()
        T.truthy(layoutCalls > afterFirst, "expected relayout when camera became available")

        -- Rotate Plane up vector -> next tick must relayout
        local afterCam = layoutCalls
        upVec = vec(0, 1, 0)
        drainOneBatch()
        T.truthy(layoutCalls > afterCam, "expected relayout when Plane rotated")

        -- Trickle prewarm loads the flipbook PNG too
        for _ = 1, 4 do
            if #env.imported >= 2 then break end
            drainOneBatch()
        end
        eq(#env.imported, 2, "expected trickle prewarm to import remaining flipbook PNG")
        T.truthy(beforeCam >= 1)
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("overlay: caches PlayerController, skips search probe during active battle, and unregisters replaced search hooks", function()
    local env = makeMockEnv()
    assets._reset()
    overlay._reset()
    local ok, err = pcall(function()
        local pcFindCount = 0
        local unregNotify, unregHook = {}, {}
        local nextNotifyId, nextHookId = 10, 100
        local clsAddr = 0x1111
        local searchCls = {
            IsValid = function() return true end,
            GetAddress = function() return clsAddr end,
            GetFullName = function() return "BlueprintGeneratedClass /Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C" end,
        }
        local gamePC = {
            IsValid = function() return true end,
            GetAddress = function() return 0x2222 end,
            GetFullName = function() return "BP_PlayerController_MainGame_C /Game/Bacchus/Maps/Sandbox/MainGame/LV_Sandbox_MainGame.LV_Sandbox_MainGame.PC" end,
        }
        local origFindFirst = _G.FindFirstOf
        local origFindAll = _G.FindAllOf
        local origStaticFind = _G.StaticFindObject
        local origNotify = _G.NotifyOnNewObject
        local origReg = _G.RegisterHook
        local delayed = {}
        _G.ExecuteWithDelay = function(_, fn) delayed[#delayed + 1] = fn end
        _G.FindFirstOf = function(cls)
            if cls == "PlayerController" then
                pcFindCount = pcFindCount + 1
                return gamePC
            end
            return origFindFirst(cls)
        end
        _G.FindAllOf = function(cls)
            if cls == "BP_LookPlayerCamera_C" then return {} end
            return origFindAll(cls)
        end
        _G.StaticFindObject = function(path)
            if path == "/Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C" then
                return searchCls
            end
            return origStaticFind(path)
        end
        _G.NotifyOnNewObject = function(path, cb)
            local nid = nextNotifyId
            nextNotifyId = nextNotifyId + 1
            origNotify(path, cb)
            return nid
        end
        _G.RegisterHook = function(path, pre, post)
            local pId, poId = nextHookId, nextHookId + 1
            nextHookId = nextHookId + 2
            origReg(path, pre, post)
            return pId, poId
        end
        _G.UnregisterNotify = function(id) unregNotify[id] = true; return true end
        _G.UnregisterHook = function(id) unregHook[id] = true; return true end

        local dir = T.tmpdir()
        T.write(dir .. "overlays/Content/Bacchus/Art/Character/Fam/Texture/T_FAM_STAND/T_FAM_STAND1_I_TYPEA.png", "png1")
        local m = { id = "PerfMod", dir = dir, cleanups = {}, enabled = true }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)
        eq((Mod.assets.replaceFromFolder("overlays", { overlay = true })), 1)

        -- PlayerController is cached across repeated findSearchActorFast calls.
        overlay._findSearchActorFast()
        overlay._findSearchActorFast()
        eq(pcFindCount, 1, "PlayerController must be cached across findSearchActorFast calls")

        -- Changing BP_LookPlayerCamera_C address unregisters old notify and hook IDs.
        local prevNotifyId = 10
        local prevPreId = 100
        -- Note: installHooks may register search notify/hook before findSearchActorFast; capture whichever ran first.
        for k in pairs(unregNotify) do prevNotifyId = k end
        clsAddr = 0x3333
        overlay._findSearchActorFast()
        local anyUnregNotify = next(unregNotify) ~= nil
        local anyUnregHook = next(unregHook) ~= nil
        T.truthy(anyUnregNotify, "old NotifyOnNewObject id must be unregistered on class addr change")
        T.truthy(anyUnregHook, "old ReceiveBeginPlay hook id must be unregistered on class addr change")
        T.truthy(prevNotifyId and prevPreId)

        -- Active visible battle skips findSearchActorFast during tickBattleCheck.
        env.battle.bHidden = false
        local pcBefore = pcFindCount
        local searchCalls = 0
        local origSF = _G.StaticFindObject
        _G.StaticFindObject = function(path)
            if path == "/Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C" then
                searchCalls = searchCalls + 1
            end
            return origSF(path)
        end
        local onMovie = env.hooks["/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C:OnPlayNewMovie"]
        onMovie(env.battle)
        local batch = delayed
        delayed = {}
        for _, fn in ipairs(batch) do fn() end
        eq(searchCalls, 0, "tickBattleCheck must skip findSearchActorFast while battle actor is live and visible")
        eq(pcFindCount, pcBefore)
    end)
    env.restore()
    _G.UnregisterNotify = nil
    _G.UnregisterHook = nil
    if not ok then error(err, 0) end
end)

test("overlay: PNG prewarm waits for grace, then imports one texture per scheduled step", function()
    local env = makeMockEnv()
    local timers = {}
    rawset(_G, "ExecuteWithDelay", function(ms, fn)
        timers[#timers + 1] = { ms = ms, fn = fn }
        return true
    end)
    local dir = T.tmpdir()
    for i = 1, 5 do
        T.write(dir .. string.format(
            "overlays/Content/Bacchus/Art/Character/Fam/Texture/T_FAM_RESULT_A_TYPEB_01/BACK/T_FAM_RESULT_A_TYPEB_01_BACK_%04d.png", i), "png" .. i)
    end
    assets._reset()
    overlay._reset()
    local ok, err = pcall(function()
        local m = { id = "WarmMod", dir = dir, enabled = true, cleanups = {} }
        local Mod = { log = { warn = function() end, info = function() end } }
        Mod.assets = assets.forMod(m, { fs = fs }, Mod)
        eq((Mod.assets.replaceFromFolder("overlays", { overlay = true })), 5)
        eq(#env.imported, 0, "registration must not import synchronously")

        local grace
        for _, t in ipairs(timers) do
            if t.ms == 3000 then grace = t; break end
        end
        T.truthy(grace, "expected delayed 3s prewarm grace timer")
        grace.fn()
        eq(#env.imported, 0, "grace callback queues prewarm instead of importing a burst")

        local imports = 0
        for _ = 1, 12 do
            local pump
            for i, t in ipairs(timers) do
                if t.ms == 100 then pump = table.remove(timers, i); break end
            end
            if not pump then break end
            local before = #env.imported
            pump.fn()
            local delta = #env.imported - before
            T.truthy(delta <= 1, "at most one ImportTexture per prewarm step")
            imports = imports + delta
            -- Run the per-tick cooldown guard after each import step.
            for i = #timers, 1, -1 do
                if timers[i].ms == 0 then
                    local t = table.remove(timers, i)
                    t.fn()
                end
            end
            if #env.imported >= 5 then break end
        end
        eq(#env.imported, 5, "all registered PNG overlays are prewarmed")
        eq(imports, 5)
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("overlay: first battle flipbook entry budgets imports and still shows every overlay", function()
    local env = makeMockEnv()
    local timers = {}
    rawset(_G, "ExecuteWithDelay", function(ms, fn)
        timers[#timers + 1] = { ms = ms, fn = fn }
        return true
    end)
    local function named(name)
        return {
            IsValid = function() return true end,
            GetFullName = function() return "Texture2D /Game/" .. name .. "." .. name end,
            GetFName = function() return { ToString = function() return name end } end,
        }
    end
    local frameStem = "T_FAM_RESULT_A_TYPEB_01_BACK_0001"
    local sprite = named(frameStem .. "_Sprite")
    sprite.BakedSourceTexture = named(frameStem)
    local fb = named("FB_Test")
    fb.KeyFrames = { { FrameRun = 1, Sprite = sprite } }

    assets._reset()
    overlay._reset()
    local ok, err = pcall(function()
        local imports = {}
        local e1 = assert(overlay.register({
            modId = "A", kind = "image", target = frameStem, path = "/a.png", zOrder = 1,
            loader = function() imports[#imports + 1] = "a"; return named("ImportedA") end,
        }))
        local e2 = assert(overlay.register({
            modId = "B", kind = "image", target = frameStem, path = "/b.png", zOrder = 2,
            loader = function() imports[#imports + 1] = "b"; return named("ImportedB") end,
        }))
        T.truthy(e1 and e2)
        eq(#imports, 0, "no eager import before battle flipbook display")
        timers = {}
        env.battle.PaperFlipbook_Front = {
            bHiddenInGame = false, bVisible = true,
            IsValid = function() return true end,
            IsVisible = function() return true end,
            CachedFrameIndex = 0,
            GetFlipbook = function() return fb end,
        }

        local onPlay = env.hooks["/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C:OnPlayNewMovie"]
        T.truthy(onPlay, "expected OnPlayNewMovie hook")
        onPlay(env.battle, nil)
        eq(#imports, 1, "first battle sync imports only one PNG")
        eq(#env.spawned, 1, "first overlay shown immediately")
        -- A second burst in the same tick must not issue another import or duplicate queue work.
        onPlay(env.battle, nil)
        eq(#imports, 1, "same-tick repeat sync stays inside the import budget")

        -- Same-drain 0 ms timers must not spend a second import: the cooldown release is
        -- deferred and the urgent pump keeps the second overlay queued.
        local function runZeroTimers()
            local zero, rest = {}, {}
            for _, t in ipairs(timers) do
                if t.ms == 0 then zero[#zero + 1] = t else rest[#rest + 1] = t end
            end
            timers = rest
            for _, t in ipairs(zero) do t.fn() end
        end
        runZeroTimers()
        eq(#imports, 1, "same-tick timer drain keeps one import")
        eq(#env.spawned, 1, "second overlay waits for the next tick")

        -- Next tick: cooldown releases, urgent pump imports the second PNG, then the
        -- scheduled 100 ms burst sync displays it without dropping either overlay.
        runZeroTimers()
        eq(#imports, 2, "queued PNG imported on the next tick")
        local sync100
        for i, t in ipairs(timers) do
            if t.ms == 100 then sync100 = table.remove(timers, i); break end
        end
        T.truthy(sync100, "expected delayed battle burst sync")
        sync100.fn()
        eq(#env.spawned, 2, "second overlay spawned after its queued import")
        eq(env.spawned[1].bHidden, false, "first overlay remains visible")
        eq(env.spawned[2].bHidden, false, "second overlay remains visible (not dropped)")
        eq(imports[1], "a")
        eq(imports[2], "b")
    end)
    env.restore()
    if not ok then error(err, 0) end
end)

test("overlay: pre-timer job direct import and same-drain clear/pump keep one import per tick", function()
    local env = makeMockEnv()
    local timers = {}
    rawset(_G, "ExecuteWithDelay", function(ms, fn)
        timers[#timers + 1] = { ms = ms, fn = fn }
        return true
    end)
    local function take(ms)
        local batch, rest = {}, {}
        for _, t in ipairs(timers) do
            if t.ms == ms then batch[#batch + 1] = t else rest[#rest + 1] = t end
        end
        timers = rest
        return batch
    end
    local function run(batch)
        for _, t in ipairs(batch) do t.fn() end
    end
    local function named(name)
        return {
            IsValid = function() return true end,
            GetFullName = function() return "Texture2D /Game/" .. name .. "." .. name end,
            GetFName = function() return { ToString = function() return name end } end,
        }
    end
    local frameStem = "T_FAM_RESULT_A_TYPEB_01_BACK_0009"
    local sprite = named(frameStem .. "_Sprite")
    sprite.BakedSourceTexture = named(frameStem)
    local fb = named("FB_RaceTest")
    fb.KeyFrames = { { FrameRun = 1, Sprite = sprite } }
    env.battle.PaperFlipbook_Front = {
        bHiddenInGame = false, bVisible = true,
        IsValid = function() return true end,
        IsVisible = function() return true end,
        CachedFrameIndex = 0,
        GetFlipbook = function() return fb end,
    }
    assets._reset()
    overlay._reset()
    local imports = {}
    local battleNotify
    local origNotify = rawget(_G, "NotifyOnNewObject")
    rawset(_G, "NotifyOnNewObject", function(cls, cb)
        if cls == "/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C" then battleNotify = cb end
        return origNotify(cls, cb)
    end)
    local ok, err = pcall(function()
        for i = 1, 3 do
            local idx = i
            T.truthy(overlay.register({
                modId = "Race" .. idx, kind = "image", target = frameStem,
                path = "/race" .. idx .. ".png", zOrder = idx,
                loader = function() imports[#imports + 1] = "race" .. idx; return named("RaceTex" .. idx) end,
            }))
        end
        T.truthy(type(battleNotify) == "function", "captured battle notification callback")
        local onPlay = env.hooks["/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C:OnPlayNewMovie"]
        T.truthy(onPlay, "expected OnPlayNewMovie hook")

        -- Native queue::drain jobs phase: notification callback syncs and imports PNG #1.
        battleNotify(env.battle)
        eq(#imports, 1, "pre-timer job direct sync imports one PNG")
        eq(#env.spawned, 1, "first overlay visible immediately")

        -- Same game tick timers::pump: 0 ms cooldown-clear + urgent pump run in this drain.
        run(take(0))
        eq(#imports, 1, "same-drain cooldown-clear + pump must not import a second PNG")
        eq(#env.spawned, 1, "second overlay waits for the next tick")

        -- Next tick: visible sync job, then that tick's timers clear cooldown and pump one PNG.
        onPlay(env.battle, nil)
        run(take(0))
        eq(#imports, 2, "queued urgent PNG imports on the next tick")
        eq(#env.spawned, 2, "urgent queued overlay becomes visible next tick")

        -- Drain remaining ticks: one import per tick, no overlay dropped.
        for _ = 1, 4 do
            local before = #imports
            run(take(0))
            T.truthy(#imports - before <= 1, "at most one ImportTexture per tick")
            if #imports >= 3 then break end
        end
        eq(#imports, 3, "all queued overlays imported")
        run(take(100))
        eq(#env.spawned, 3, "all overlays spawned without dropping any")
        for _, a in ipairs(env.spawned) do eq(a.bHidden, false) end
    end)
    env.restore()
    overlay._reset()
    assets._reset()
    if not ok then error(err, 0) end
end)
