-- Internal runtime backing Mod.assets.overlay and Mod.assets.replaceFromFolder(..., { overlay = true }).
-- Auto-selects the game's native transparency method by file type with no override knobs:
--   video (.mp4) -> #00FF00 green screen keyed by BaseM_ChromaKey (Texture00), fallback MI_Fam_Movie / BaseM_ChromaKeySimple
--   image (.png) -> native RGBA alpha rendered by BaseM_SpriteMaterial (SpriteTexture)
--
-- Pure helpers are exposed on M so tests/test_overlay.lua can verify them without the game.
-- All UE5 calls are pcall-protected and fail soft; GC-sensitive objects are pinned via engine.pinObject().

local log = require("core.log")
local engine = require("api.engine_util")

local M = {}

local PLANE_MESH_PATH = "/Engine/BasicShapes/Plane.Plane"
local MAT_CHROMA_PATH = "/Game/Bacchus/Art/Shared/BaseMaterial/BaseM_ChromaKey.BaseM_ChromaKey"
local MAT_FAM_MOVIE_PATH = "/Game/Bacchus/Art/Character/Fam/MI_Fam_Movie.MI_Fam_Movie"
local MAT_CHROMA_SIMPLE_PATH = "/Game/Bacchus/Art/Shared/BaseMaterial/BaseM_ChromaKeySimple.BaseM_ChromaKeySimple"
local MAT_SPRITE_PATH = "/Game/Bacchus/Art/Shared/BaseMaterial/BaseM_SpriteMaterial.BaseM_SpriteMaterial"

local CLASS_BATTLE_FAM = "/Game/Bacchus/Gameplay/Character/Fam/BP_BT0000.BP_BT0000_C"
local CLASS_SEARCH_FAM = "/Game/Bacchus/Gameplay/Prop/BP_LookPlayerCamera.BP_LookPlayerCamera_C"
local CLASS_SEARCH_SUBSYSTEM = "/Script/Bacchus.BCS_SearchModeSubsystem"
local CLASS_CMD_HIDE_SEARCH = "/Script/Bacchus.BCS_ChobiCommand_HideSearchFam"
local CLASS_CMD_SHOW_SEARCH = "/Script/Bacchus.BCS_ChobiCommand_ShowSearchFam"
local CLASS_MEDIA_HANDLER = "/Script/Bacchus.BCS_MediaPlayerHandler"
local CLASS_MEDIA_PLAYER = "/Script/MediaAssets.MediaPlayer"
local CLASS_MEDIA_TEXTURE = "/Script/MediaAssets.MediaTexture"
local CLASS_STATIC_MESH_ACTOR = "/Script/Engine.StaticMeshActor"

local DEFAULT_SYNC_THRESHOLD_TICKS = 1200000 -- 120 ms (~3 frames at 24 fps)
local INITIAL_SYNC_THRESHOLD_TICKS = 1000000 -- 100 ms initial alignment tolerance
local SEEK_COOLDOWN_SEC = 0.75
local VIDEO_SYNC_INTERVAL_MS = 100
local FLIPBOOK_SYNC_INTERVAL_MS = 50
local SEARCH_SYNC_INTERVAL_MS = 500
local BATTLE_CHECK_INTERVAL_MS = 250
local MAX_Z_ORDER = 1000
local STAND_FALLBACK_KEYS = { "T_FAM_STAND1_I_TYPEA", "T_FAM_STAND2_I_TYPEA" }
local PREWARM_GRACE_MS = 3000
local PREWARM_INTERVAL_MS = 100 -- spread PNG ImportTexture calls across idle/title frames
local TEXTURE_PRIORITY_URGENT = 1
local TEXTURE_PRIORITY_PREWARM = 2

local S = {
    seq = 0,
    entries = {},        -- entry list in insertion order
    videoByStem = {},    -- UPPER_STEM -> { entry, ... }
    imageByStem = {},    -- UPPER_STEM -> { entry, ... }
    imageByPath = {},    -- lower /game/... path -> { entry, ... }
    videoSlots = {},     -- [i] = { actor, comp, mp, mt, mid, midKind, currentPath, needInitialSync, lastSeekAt, attachedParent, zOrder, depthSign, visible }
    flipbookSlots = {},  -- [i] = { actor, comp, mid, currentTex, attachedParent, zOrder, depthSign, visible }
    searchSlots = {},    -- [i] = { actor, comp, mid, currentTex, attachedParent, lastPlaneScale, lastPlaneLoc, zOrder, visible }
    battleActor = nil,
    battleHandler = nil,
    battleLastUrl = nil,
    battleLastFlipbook = nil,
    battleLastFlipbookFrame = nil,
    cachedMediaPlayers = nil,
    cachedPC = nil,
    searchActor = nil,
    inSearchMode = false,
    lastSearchProbeAt = nil,
    searchLoadWorlds = {},
    hooksInstalled = false,
    searchNotifyInstalled = false,
    searchNotifyId = nil,
    searchNotifyClassAddr = nil,
    searchBeginPlayPreId = nil,
    searchBeginPlayPostId = nil,
    battleNotifyInstalled = false,
    searchPrewarmScheduled = false,
    prewarmTimer = nil,
    prewarmDone = false,
    textureQueue = {},       -- pending { entry, priority, seq } texture imports
    textureQueued = {},      -- entry -> queue item (deduplicates sync + prewarm)
    texturePumpTimer = nil,  -- token for the one-at-a-time texture import pump
    textureSeq = 0,
    textureImportCooldown = false, -- true until the next game tick after an ImportTexture call
    textureCooldownToken = nil, -- invalidates stale cooldown release timers across reset
    videoCheckCount = 0,
    videoSyncTimer = nil,
    flipbookSyncTimer = nil,
    searchSyncTimer = nil,
    battleCheckTimer = nil,
    assets = {
        planeMesh = nil,
        matChroma = nil,
        matChromaKind = nil,
        matSprite = nil,
    },
    logged = {},
}

local globalFn, valid, fullName, objectName = engine.globalFn, engine.valid, engine.fullName, engine.objectName
local rawDelay = engine.delay
local delayDepth = 0
-- Track whether a delayed callback is currently running. A delay(0) scheduled from a
-- pre-timer job fires later in this same drain, while one scheduled from a timer callback
-- fires on the next tick; the texture cooldown release uses this distinction.
local function delay(ms, fn)
    return rawDelay(ms, function()
        delayDepth = delayDepth + 1
        local ok, err = pcall(fn)
        delayDepth = delayDepth - 1
        if not ok then error(err, 0) end
    end)
end

local function safeCall(fn, ...)
    local ok, res = pcall(fn, ...)
    if ok then return res end
    return nil
end

local function logInfoOnce(key, fmt, ...)
    if S.logged[key] then return end
    S.logged[key] = true
    log.info("[overlay] " .. fmt, ...)
end

local function logWarnOnce(key, fmt, ...)
    if S.logged[key] then return end
    S.logged[key] = true
    log.warn("[overlay] " .. fmt, ...)
end

local function makeFName(name)
    local fn = globalFn("FName")
    if fn then
        local ok, v = pcall(fn, name)
        if ok and v ~= nil then return v end
    end
    return name
end

local function unwrapParam(p)
    if p == nil then return nil end
    local ok, v = pcall(function() return p:get() end)
    if ok and v ~= nil then return v end
    return p
end

local function isLiveActor(obj)
    if not valid(obj) then return false end
    local fn = fullName(obj) or ""
    if fn:find("Default__", 1, true) then return false end
    return true
end

local function isActorHidden(actor)
    if not valid(actor) then return true end
    return safeCall(function() return actor.bHidden end) == true
end

local function isCompVisible(comp)
    if not valid(comp) then return false end
    if safeCall(function() return comp.bHiddenInGame end) == true then return false end
    local ok, v = pcall(function() return comp:IsVisible() end)
    if ok and type(v) == "boolean" then return v end
    local bv = safeCall(function() return comp.bVisible end)
    return bv == true
end

local function loadAsset(path)
    local load = globalFn("LoadAsset")
    if load then
        local ok, o = pcall(load, path)
        if ok and valid(o) then return o end
    end
    local sf = globalFn("StaticFindObject")
    if sf then
        local ok, o = pcall(sf, path)
        if ok and valid(o) then return o end
    end
    return nil
end

local function nonZeroScale(s)
    if math.abs(s) < 1e-4 then
        return (s < 0) and -1e-4 or 1e-4
    end
    return s
end

---------------------------------------------------------------------------------------------------
-- pure helpers (unit tested without game)
---------------------------------------------------------------------------------------------------

local function stripExtension(s)
    return (tostring(s or ""):gsub("%.[^%./]+$", ""))
end

local function atan2(y, x)
    if math.atan2 then return math.atan2(y, x) end
    return math.atan(y, x)
end

local function dot(a, b) return a.X * b.X + a.Y * b.Y + a.Z * b.Z end
local function cross(a, b)
    return {
        X = a.Y * b.Z - a.Z * b.Y,
        Y = a.Z * b.X - a.X * b.Z,
        Z = a.X * b.Y - a.Y * b.X,
    }
end
local function normalize(v)
    local len = math.sqrt(dot(v, v))
    if len < 1e-8 then return { X = 0.0, Y = 0.0, Z = 1.0 } end
    return { X = v.X / len, Y = v.Y / len, Z = v.Z / len }
end

local function basisToRotator(X, Y, Z)
    local sp = math.max(-1.0, math.min(1.0, X.Z))
    local pitch = math.deg(math.asin(sp))
    local cp = math.cos(math.rad(pitch))
    local yaw, roll = 0.0, 0.0
    if math.abs(cp) > 1e-4 then
        yaw = math.deg(atan2(X.Y, X.X))
        roll = math.deg(atan2(-Y.Z, Z.Z))
    else
        local sign = (X.Z > 0) and 1 or -1
        roll = math.deg(atan2(Y.X, Y.Y)) * sign
    end
    return { Pitch = pitch, Yaw = yaw, Roll = roll }
end

---Extract the uppercase file stem from a movie URL, /Game/... path, or file path.
function M.extractMovieStem(urlOrPath)
    if type(urlOrPath) ~= "string" or urlOrPath == "" then return nil end
    local s = urlOrPath:gsub("\\", "/")
    s = s:gsub("[?#].*$", "")
    s = s:gsub("^%w+://", "")
    local base = s:match("([^/]+)$") or s
    base = stripExtension(base)
    if base == "" then return nil end
    return base:upper()
end

---Normalize an overlay target into `{ stem = "UPPER", path = "/game/..." | nil }`.
function M.normalizeTarget(target, kind)
    if type(target) ~= "string" or target == "" then return nil, "empty overlay target" end
    local norm = target:gsub("\\", "/"):gsub("^/+", "")
    if kind == "video" then
        local stem = M.extractMovieStem(norm)
        if not stem then return nil, "invalid video overlay target: " .. tostring(target) end
        return { stem = stem, path = nil }
    end
    local lower = norm:lower()
    local pkgPath
    if lower:sub(1, 5) == "game/" then
        pkgPath = "/" .. stripExtension(lower)
    elseif lower:find("/content/", 1, true) then
        local _, e = lower:find("/content/", 1, true)
        pkgPath = "/game/" .. stripExtension(lower:sub(e + 1))
    elseif lower:sub(1, 8) == "content/" then
        pkgPath = "/game/" .. stripExtension(lower:sub(9))
    end
    local base = norm:match("([^/]+)$") or norm
    local stem = stripExtension(base):upper()
    if stem == "" then return nil, "invalid image overlay target: " .. tostring(target) end
    return { stem = stem, path = pkgPath }
end

---Validate opts.zOrder (nil -> 1; finite number in (0, 1000]).
function M.resolveZOrder(opts)
    local z = opts and opts.zOrder
    if z == nil then return 1 end
    if type(z) ~= "number" or z ~= z or z == math.huge or z == -math.huge then
        return nil, "zOrder must be a finite number"
    end
    if z <= 0 or z > MAX_Z_ORDER then
        return nil, "zOrder must be between 0 (exclusive) and " .. tostring(MAX_Z_ORDER)
    end
    return z
end

---Depth offset in cm for a given zOrder layer so overlays sit in front of the base plane without z-fighting.
function M.depthForZOrder(zOrder)
    return 0.5 + (math.max(1, tonumber(zOrder) or 1) - 1) * 0.5
end

---True when base and overlay MediaPlayer timestamps (Timespan.Ticks, 100 ns units) differ past threshold.
function M.shouldSeekSync(baseTicks, overlayTicks, thresholdTicks)
    if type(baseTicks) ~= "number" or type(overlayTicks) ~= "number" then return false end
    local thresh = thresholdTicks or DEFAULT_SYNC_THRESHOLD_TICKS
    return math.abs(overlayTicks - baseTicks) > thresh
end

---True when an overlay plane's +Z normal points away from the active camera.
function M.needsCameraFacingRelayout(slotLoc, slotUp, camLoc)
    if not slotLoc or not slotUp or not camLoc then return false end
    local toCam = { X = camLoc.X - slotLoc.X, Y = camLoc.Y - slotLoc.Y, Z = camLoc.Z - slotLoc.Z }
    return dot(slotUp, toCam) < 0
end

---Resolve the active PaperSprite/BakedSourceTexture uppercase stem from a PaperFlipbook KeyFrames array
---and a 0-based frame index. Accepts plain Lua arrays or UE TArray-like tables.
function M.spriteStemFromKeyFrames(keyFrames, frameIndex)
    if type(keyFrames) ~= "table" and type(keyFrames) ~= "userdata" then return nil end
    local idx = math.max(0, math.floor(tonumber(frameIndex) or 0))
    local count = 0
    local okLen, len = pcall(function() return #keyFrames end)
    if okLen and type(len) == "number" then
        count = len
    end
    if count <= 0 then
        local okNum, num = pcall(function() return keyFrames:GetArrayNum() end)
        if okNum and type(num) == "number" then
            count = num
        end
    end
    if count <= 0 then return nil end

    local acc = 0
    for i = 1, count do
        local kf = safeCall(function() return keyFrames[i] end)
        if kf ~= nil then
            local run = tonumber(safeCall(function() return kf.FrameRun end)) or 1
            if run < 1 then run = 1 end
            acc = acc + run
            if idx < acc or i == count then
                local sprite = safeCall(function() return kf.Sprite end)
                if valid(sprite) or type(sprite) == "table" then
                    local baked = safeCall(function() return sprite.BakedSourceTexture end)
                    local bakedName = (valid(baked) or type(baked) == "table") and objectName(baked) or nil
                    if type(bakedName) == "string" and bakedName ~= "" then
                        return stripExtension(bakedName):upper()
                    end
                    local sprName = objectName(sprite)
                    if type(sprName) == "string" and sprName ~= "" then
                        sprName = stripExtension(sprName):gsub("_[Ss]prite$", "")
                        if sprName ~= "" then
                            return sprName:upper()
                        end
                    end
                end
                return nil
            end
        end
    end
    return nil
end

---Resolve the currently displayed frame stem from a live PaperFlipbookComponent.
function M.resolveFlipbookFrameKey(fbComp)
    if not valid(fbComp) then return nil, nil end
    local fb = safeCall(function() return fbComp:GetFlipbook() end)
    if not valid(fb) then
        fb = safeCall(function() return fbComp.SourceFlipbook end)
    end
    if not valid(fb) then return nil, nil end
    local frameIdx = tonumber(safeCall(function() return fbComp.CachedFrameIndex end)) or 0
    local kfs = safeCall(function() return fb.KeyFrames end)
    local stem = M.spriteStemFromKeyFrames(kfs, frameIdx)
    return stem, frameIdx
end

local function isBootName(s)
    if type(s) ~= "string" then return false end
    local l = s:lower():gsub("\\", "/")
    if l == "boot" then return true end
    local padded = "/" .. l .. "/"
    return padded:find("/boot/", 1, true) ~= nil
        or padded:find("/boot.", 1, true) ~= nil
        or padded:find("/boot_", 1, true) ~= nil
end

---True when two actor world descriptors refer to the same persistent UWorld
---(streaming sublevels such as LV_Sandbox_MainGame and LV_Sandbox_SearchMode_Fam match).
function M.sameWorldKey(aKey, aSrc, bKey, bSrc)
    if not aKey or not bKey then return true end
    if aSrc == "world_ptr" and bSrc == "world_ptr" then return aKey == bKey end
    if aSrc == "level" and bSrc == "level" then return aKey == bKey end
    if aSrc == "world" and bSrc == "world" then return aKey == bKey end
    return isBootName(aKey) == isBootName(bKey)
end

---Compute a full-frame 1:1 overlay plane transform in parentBasis local space.
---Used for BP_LookPlayerCamera_C where Plane.scZ is ~0.0005..0.001 so attaching directly
---to RootComponent (scale ~1,1,1) avoids dividing depthOffset by 0.0005 while keeping native rotation.
function M.computeFullFrameRelativeTransform(planeBasis, parentBasis, depthOffset)
    local dOff = depthOffset or 0.5
    local worldLoc = {
        X = planeBasis.center.X + planeBasis.normalVec.X * dOff,
        Y = planeBasis.center.Y + planeBasis.normalVec.Y * dOff,
        Z = planeBasis.center.Z + planeBasis.normalVec.Z * dOff,
    }
    local d = {
        X = worldLoc.X - parentBasis.center.X,
        Y = worldLoc.Y - parentBasis.center.Y,
        Z = worldLoc.Z - parentBasis.center.Z,
    }
    local pSX = nonZeroScale(parentBasis.scX)
    local pSY = nonZeroScale(parentBasis.scY)
    local pSZ = nonZeroScale(parentBasis.scZ)
    local relLoc = {
        X = dot(d, parentBasis.ax) / pSX,
        Y = dot(d, parentBasis.ay) / pSY,
        Z = dot(d, parentBasis.az) / pSZ,
    }
    local function toParent(v)
        return normalize({ X = dot(v, parentBasis.ax), Y = dot(v, parentBasis.ay), Z = dot(v, parentBasis.az) })
    end
    local pRight = toParent(planeBasis.rightVec)
    local pNegVert = toParent({ X = -planeBasis.vertVec.X, Y = -planeBasis.vertVec.Y, Z = -planeBasis.vertVec.Z })
    local pNorm = toParent(planeBasis.normalVec)
    local relRot = basisToRotator(pRight, pNegVert, pNorm)

    local absSX, absSY, absSZ = math.abs(pSX), math.abs(pSY), math.abs(pSZ)
    local projX = math.abs(pRight.X) * absSX + math.abs(pRight.Y) * absSY + math.abs(pRight.Z) * absSZ
    local projY = math.abs(pNegVert.X) * absSX + math.abs(pNegVert.Y) * absSY + math.abs(pNegVert.Z) * absSZ
    local projZ = math.abs(pNorm.X) * absSX + math.abs(pNorm.Y) * absSY + math.abs(pNorm.Z) * absSZ

    local relScale = {
        X = (planeBasis.horizLen / 100.0) / nonZeroScale(projX),
        Y = (planeBasis.vertLen / 100.0) / nonZeroScale(projY),
        Z = 1.0 / nonZeroScale(projZ),
    }
    return relLoc, relRot, relScale
end

local function sortEntries(list)
    table.sort(list, function(a, b)
        if a.zOrder ~= b.zOrder then return a.zOrder < b.zOrder end
        return a.seq < b.seq
    end)
    return list
end

---Return active video overlay entries matching a movie stem, sorted by (zOrder, seq).
function M.selectActiveVideoOverlays(stem)
    if type(stem) ~= "string" or stem == "" then return {} end
    local bucket = S.videoByStem[stem:upper()]
    if not bucket then return {} end
    local out = {}
    for _, e in ipairs(bucket) do
        if e.active then out[#out + 1] = e end
    end
    return sortEntries(out)
end

---Return active image overlay entries matching any of the given stem keys, deduplicated & sorted.
function M.selectActiveImageOverlays(keys)
    local out, seen = {}, {}
    for _, k in ipairs(keys or {}) do
        if type(k) == "string" and k ~= "" then
            local bucket = S.imageByStem[k:upper()] or S.imageByPath[k:lower()]
            if bucket then
                for _, e in ipairs(bucket) do
                    if e.active and not seen[e] then
                        seen[e] = true
                        out[#out + 1] = e
                    end
                end
            end
        end
    end
    return sortEntries(out)
end

local function hasActiveVideoOverlays()
    for _, e in ipairs(S.entries) do
        if e.active and e.kind == "video" then return true end
    end
    return false
end

local function hasActiveImageOverlays()
    for _, e in ipairs(S.entries) do
        if e.active and e.kind == "image" then return true end
    end
    return false
end

---------------------------------------------------------------------------------------------------
-- world & basis helpers
---------------------------------------------------------------------------------------------------

local function objAddr(obj)
    if not valid(obj) then return nil end
    local addr = safeCall(function() return obj:GetAddress() end)
    if addr ~= nil and addr ~= 0 then
        return tostring(addr)
    end
    return nil
end

local function outerWorldObject(actor)
    if not valid(actor) then return nil end
    local cur = actor
    for _ = 1, 6 do
        local outer = safeCall(function() return cur:GetOuter() end)
        if not valid(outer) then break end
        local fn = fullName(outer) or ""
        if fn:sub(1, 6) == "World " then
            return outer
        end
        cur = outer
    end
    local w = safeCall(function() return actor:GetWorld() end)
    if valid(w) then return w end
    return nil
end

local function worldKey(actor)
    if not valid(actor) then return nil, nil end
    local w = outerWorldObject(actor)
    if valid(w) then
        local addr = objAddr(w)
        if addr then
            return addr, "world_ptr"
        end
    end
    local gs = safeCall(globalFn("StaticFindObject"), "/Script/Engine.Default__GameplayStatics")
    if gs then
        local lvl = safeCall(function() return gs:GetCurrentLevelName(actor, false) end)
        if lvl ~= nil then
            local s = type(lvl) == "string" and lvl or safeCall(function() return lvl:ToString() end)
            if type(s) == "string" and s ~= "" then return s, "level" end
        end
    end
    if valid(w) then
        local wf = fullName(w)
        if type(wf) == "string" and wf ~= "" then return wf, "world" end
    end
    local fn = fullName(actor)
    if type(fn) == "string" and fn ~= "" then
        return (fn:match("(/Game/[^%.]+)") or fn:match("([^%s]+%.[^%.]+)")), "full"
    end
    return nil, nil
end

local function sameWorldActors(a, b)
    local aKey, aSrc = worldKey(a)
    local bKey, bSrc = worldKey(b)
    return M.sameWorldKey(aKey, aSrc, bKey, bSrc), aKey, bKey
end

local function buildPlaneBasis(targetPlane, faceCameraActor)
    local center = safeCall(function() return targetPlane:K2_GetComponentLocation() end)
    local axRaw = safeCall(function() return targetPlane:GetForwardVector() end)
    local ayRaw = safeCall(function() return targetPlane:GetRightVector() end)
    local azRaw = safeCall(function() return targetPlane:GetUpVector() end)
    local sc = safeCall(function() return targetPlane:K2_GetComponentScale() end)
    if not center or not axRaw or not ayRaw or not azRaw or not sc then return nil end

    local ax, ay, az = normalize(axRaw), normalize(ayRaw), normalize(azRaw)
    local vertVec, vertLen, horizLen
    if math.abs(ay.Z) >= math.abs(ax.Z) then
        vertVec = normalize((ay.Z >= 0) and ay or { X = -ay.X, Y = -ay.Y, Z = -ay.Z })
        vertLen = 100.0 * math.abs(sc.Y)
        horizLen = 100.0 * math.abs(sc.X)
    else
        vertVec = normalize((ax.Z >= 0) and ax or { X = -ax.X, Y = -ax.Y, Z = -ax.Z })
        vertLen = 100.0 * math.abs(sc.X)
        horizLen = 100.0 * math.abs(sc.Y)
    end
    if horizLen < 1.0 or vertLen < 1.0 then return nil end

    local normalVec = az
    if faceCameraActor and valid(faceCameraActor) then
        local gs = safeCall(globalFn("StaticFindObject"), "/Script/Engine.Default__GameplayStatics")
        local cm = gs and safeCall(function() return gs:GetPlayerCameraManager(faceCameraActor, 0) end) or nil
        local camLoc = valid(cm) and safeCall(function() return cm:GetCameraLocation() end) or nil
        if camLoc then
            local toCam = { X = camLoc.X - center.X, Y = camLoc.Y - center.Y, Z = camLoc.Z - center.Z }
            if dot(normalVec, toCam) < 0 then
                normalVec = { X = -normalVec.X, Y = -normalVec.Y, Z = -normalVec.Z }
            end
        end
    end

    local rightVec = normalize(cross(normalVec, vertVec))
    vertVec = normalize(cross(rightVec, normalVec))
    return {
        center = center, ax = ax, ay = ay, az = az,
        rightVec = rightVec, vertVec = vertVec, normalVec = normalVec,
        horizLen = horizLen, vertLen = vertLen,
        scX = nonZeroScale(sc.X), scY = nonZeroScale(sc.Y), scZ = nonZeroScale(sc.Z),
    }
end

local function planeScaleChanged(plane, last)
    if not last then return true end
    local sc = safeCall(function() return plane:K2_GetComponentScale() end)
    if not sc then return false end
    return math.abs(sc.X - last.X) >= 0.01 * math.max(1.0, math.abs(last.X))
        or math.abs(sc.Y - last.Y) >= 0.01 * math.max(1.0, math.abs(last.Y))
        or math.abs(sc.Z - last.Z) >= 0.01 * math.max(1.0, math.abs(last.Z))
end

local function planeLocChanged(plane, last)
    if not last then return true end
    local loc = safeCall(function() return plane:K2_GetComponentLocation() end)
    if not loc then return false end
    return math.abs(loc.X - last.X) >= 1.0 or math.abs(loc.Y - last.Y) >= 1.0 or math.abs(loc.Z - last.Z) >= 1.0
end

local function planeRotChanged(plane, lastUp)
    if not lastUp then return true end
    local up = safeCall(function() return plane:GetUpVector() end)
    if not up then return false end
    return dot(normalize(up), lastUp) < 0.999
end

local function ensureSharedAssets()
    if not valid(S.assets.planeMesh) then
        S.assets.planeMesh = loadAsset(PLANE_MESH_PATH)
    end
    if not valid(S.assets.matChroma) then
        local m = loadAsset(MAT_CHROMA_PATH)
        if valid(m) then
            S.assets.matChroma, S.assets.matChromaKind = m, "full"
        else
            m = loadAsset(MAT_FAM_MOVIE_PATH)
            if valid(m) then
                S.assets.matChroma, S.assets.matChromaKind = m, "full"
            else
                m = loadAsset(MAT_CHROMA_SIMPLE_PATH)
                if valid(m) then
                    S.assets.matChroma, S.assets.matChromaKind = m, "simple"
                end
            end
        end
    end
    if not valid(S.assets.matSprite) then
        S.assets.matSprite = loadAsset(MAT_SPRITE_PATH)
    end
end

local function constructObject(classPath, outer)
    local sco = globalFn("StaticConstructObject")
    local sf = globalFn("StaticFindObject")
    local cls = sf and safeCall(sf, classPath) or nil
    if not valid(cls) then return nil end
    if sco then
        local obj = safeCall(sco, cls, outer)
        if valid(obj) then return obj end
    end
    local gs = sf and safeCall(sf, "/Script/Engine.Default__GameplayStatics") or nil
    if valid(gs) then
        local obj = safeCall(function() return gs:SpawnObject(cls, outer) end)
        if valid(obj) then return obj end
    end
    return nil
end

local function findOuter(refActor)
    local w = safeCall(function() return refActor:GetWorld() end)
    if valid(w) then
        local gi = safeCall(function() return w.OwningGameInstance end)
        if valid(gi) then return gi end
    end
    local gi = engine.findFirst("GameInstance")
    if valid(gi) then return gi end
    return refActor
end

local function spawnPlaneActor(refActor, spawnLoc)
    local sf = globalFn("StaticFindObject")
    if not sf then return nil, nil end
    local gs = safeCall(sf, "/Script/Engine.Default__GameplayStatics")
    local cls = safeCall(sf, CLASS_STATIC_MESH_ACTOR)
    if not valid(gs) or not valid(cls) then return nil, nil end
    ensureSharedAssets()
    if not valid(S.assets.planeMesh) then return nil, nil end

    local worldCtx = safeCall(function() return refActor:GetWorld() end)
    if not valid(worldCtx) then worldCtx = refActor end
    local tf = {
        Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
        Translation = spawnLoc and { X = spawnLoc.X, Y = spawnLoc.Y, Z = spawnLoc.Z } or { X = 0.0, Y = 0.0, Z = 250.0 },
        Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 },
    }
    local actor = safeCall(function()
        return gs:BeginDeferredActorSpawnFromClass(worldCtx, cls, tf, 1, nil, 0)
    end)
    if not valid(actor) then return nil, nil end
    local finished = safeCall(function() return gs:FinishSpawningActor(actor, tf, 0) end)
    if valid(finished) then actor = finished end

    local comp = safeCall(function() return actor.StaticMeshComponent end)
    if not valid(comp) then
        safeCall(function() actor:K2_DestroyActor() end)
        return nil, nil
    end
    safeCall(function() comp:SetMobility(2) end)
    safeCall(function() comp:SetCollisionEnabled(0) end)
    safeCall(function() actor:SetActorEnableCollision(false) end)
    safeCall(function() comp:SetCastShadow(false) end)
    safeCall(function() comp:SetStaticMesh(S.assets.planeMesh) end)
    return actor, comp
end

local function showSlot(slot)
    if not slot or not valid(slot.actor) or not valid(slot.comp) then return end
    safeCall(function() slot.actor:SetActorHiddenInGame(false) end)
    safeCall(function() slot.comp:SetVisibility(true, true) end)
    safeCall(function() slot.comp:SetHiddenInGame(false, true) end)
    slot.visible = true
end

local function hideSlot(slot, closeMedia)
    if not slot then return end
    slot.visible = false
    if valid(slot.actor) then
        safeCall(function() slot.actor:SetActorHiddenInGame(true) end)
    end
    if closeMedia and valid(slot.mp) and slot.currentPath ~= nil then
        safeCall(function() slot.mp:Close() end)
        slot.currentPath = nil
        slot.needsMediaRebind = true
    elseif not closeMedia and valid(slot.mp) and slot.currentPath ~= nil then
        safeCall(function() slot.mp:Pause() end)
    end
end

local function destroySlot(slot)
    if not slot then return end
    hideSlot(slot, true)
    if valid(slot.mp) then
        safeCall(function() slot.mp:Close() end)
    end
    if valid(slot.actor) then
        safeCall(function() slot.actor:K2_DestroyActor() end)
    end
    slot.actor = nil
    slot.comp = nil
    slot.mp = nil
    slot.mt = nil
    slot.mid = nil
    slot.midKind = nil
    slot.midFresh = nil
    slot.currentPath = nil
    slot.needsMediaRebind = nil
    slot.currentTex = nil
    slot.attachedParent = nil
    slot.lastPlaneScale = nil
    slot.lastPlaneLoc = nil
    slot.lastPlaneUp = nil
    slot.awaitingCamera = nil
    slot.zOrder = nil
    slot.depthSign = nil
    slot.ownerActorAddr = nil
end

local function findLiveInstance(classShort)
    for _, obj in ipairs(engine.findAll(classShort)) do
        if isLiveActor(obj) then return obj end
    end
    return nil
end

local function isBootWorld(world)
    local fn = fullName(world) or ""
    return fn:find("Boot", 1, true) ~= nil
end

local function isBackupWorld(world)
    local fn = fullName(world) or ""
    return fn:find("_Backup", 1, true) ~= nil
end

local function isGameplayWorld(world)
    if isBackupWorld(world) then return false end
    local fn = fullName(world) or ""
    -- Match only the persistent MainGame world or SearchMode world, not Boot-preloaded
    -- sublevels such as LV_Sandbox_MainGame_GamePlay.
    return fn:find("LV_Sandbox_MainGame.LV_Sandbox_MainGame", 1, true) ~= nil
        or fn:find("SearchMode", 1, true) ~= nil
end

local function unregisterNotifyId(id)
    if id == nil or id == 0 then return end
    local un = globalFn("UnregisterNotify")
    if un then pcall(un, id) end
end

local function unregisterHookIds(preId, postId)
    local un = globalFn("UnregisterHook")
    if not un then return end
    if preId ~= nil and preId ~= 0 then pcall(un, preId) end
    if postId ~= nil and postId ~= 0 and postId ~= preId then pcall(un, postId) end
end

local function getCachedPC()
    if valid(S.cachedPC) and not isBootWorld(S.cachedPC) then
        return S.cachedPC
    end
    local pc = engine.findFirst("PlayerController")
    if valid(pc) and not isBootWorld(pc) then
        S.cachedPC = pc
        return pc
    end
    S.cachedPC = nil
    return nil
end

local scheduleSearchBurst
local function ensureSearchClassHooks(cls)
    if not valid(cls) then return end
    local addr = objAddr(cls)
    if addr == nil or S.searchNotifyClassAddr == addr then return end
    unregisterNotifyId(S.searchNotifyId)
    S.searchNotifyId = nil
    unregisterHookIds(S.searchBeginPlayPreId, S.searchBeginPlayPostId)
    S.searchBeginPlayPreId, S.searchBeginPlayPostId = nil, nil
    S.searchNotifyClassAddr = addr
    local notify = globalFn("NotifyOnNewObject")
    if notify then
        local ok, nid = pcall(notify, CLASS_SEARCH_FAM, function(obj)
            if isLiveActor(obj) then
                S.searchActor = obj
                scheduleSearchBurst(true)
            end
        end)
        S.searchNotifyInstalled = ok
        if ok and nid ~= nil then S.searchNotifyId = nid end
    end
    local reg = globalFn("RegisterHook")
    if reg then
        local ok, preId, postId = pcall(reg, CLASS_SEARCH_FAM .. ":ReceiveBeginPlay", function(self)
            local actor = unwrapParam(self)
            if isLiveActor(actor) then S.searchActor = actor end
            scheduleSearchBurst(true)
        end)
        if ok then
            S.searchBeginPlayPreId = preId
            S.searchBeginPlayPostId = postId
        end
    end
end

local function tryGetActor(gs, worldCtx, cls)
    if not valid(gs) or not valid(worldCtx) or not valid(cls) then return nil end
    -- ReturnValue is an ObjectProperty (no TArray out-param leak like GetAllActorsOfClass).
    local ok, actor = pcall(function() return gs:GetActorOfClass(worldCtx, cls) end)
    if ok and isLiveActor(actor) then
        logInfoOnce("search_src:getactor",
            "search actor found via GetActorOfClass (%s)",
            tostring(fullName(worldCtx) or "?"))
        return actor
    end
    return nil
end

local function findSearchActorFast()
    if isLiveActor(S.searchActor) then return S.searchActor end
    local sf = globalFn("StaticFindObject")
    local gs = sf and safeCall(sf, "/Script/Engine.Default__GameplayStatics") or nil
    local cls = sf and safeCall(sf, CLASS_SEARCH_FAM) or nil
    if valid(cls) then
        ensureSearchClassHooks(cls)
    end

    local fastContexts, seenCtx = {}, {}
    local function addCtx(list, ctx)
        if not valid(ctx) then return end
        local key = objAddr(ctx) or ctx
        if not seenCtx[key] then
            seenCtx[key] = true
            list[#list + 1] = ctx
        end
    end
    if isLiveActor(S.battleActor) then addCtx(fastContexts, S.battleActor) end
    addCtx(fastContexts, engine.findFirst("BCS_SearchModeSubsystem"))
    local pc = getCachedPC()
    if valid(pc) then addCtx(fastContexts, pc) end

    if valid(cls) and valid(gs) then
        for _, worldCtx in ipairs(fastContexts) do
            local found = tryGetActor(gs, worldCtx, cls)
            if found then return found end
        end
    end

    local gameplayWorlds, liveWorlds = {}, {}
    for _, w in ipairs(engine.findAll("World")) do
        if valid(w) and not isBootWorld(w) and not isBackupWorld(w) then
            if isGameplayWorld(w) then
                gameplayWorlds[#gameplayWorlds + 1] = w
            else
                liveWorlds[#liveWorlds + 1] = w
            end
        end
    end

    if not valid(cls) then
        local shouldLoad = S.inSearchMode
        if not shouldLoad and #gameplayWorlds > 0 then
            for _, w in ipairs(gameplayWorlds) do
                local key = objAddr(w) or w
                if not S.searchLoadWorlds[key] then
                    S.searchLoadWorlds[key] = true
                    shouldLoad = true
                    break
                end
            end
        end
        if shouldLoad then
            local load = globalFn("LoadAsset")
            if load then
                cls = safeCall(load, CLASS_SEARCH_FAM)
                if valid(cls) then
                    ensureSearchClassHooks(cls)
                end
            end
        end
    end

    if valid(cls) and valid(gs) then
        for _, w in ipairs(gameplayWorlds) do
            local found = tryGetActor(gs, w, cls)
            if found then return found end
        end
        for _, w in ipairs(liveWorlds) do
            local found = tryGetActor(gs, w, cls)
            if found then return found end
        end
        for _, worldCtx in ipairs(fastContexts) do
            local found = tryGetActor(gs, worldCtx, cls)
            if found then return found end
        end
    end

    if S.inSearchMode or valid(cls) or #gameplayWorlds > 0 then
        local fallback = findLiveInstance("BP_LookPlayerCamera_C")
        if fallback then
            logInfoOnce("search_src:findall", "search actor found via FindAllOf fallback")
        end
        return fallback
    end
    return nil
end

-- Test seam: expose fast search actor discovery for unit tests.
M._findSearchActorFast = findSearchActorFast

---------------------------------------------------------------------------------------------------
-- video slot management (battle PlaneMovie, #00FF00 chroma key via BaseM_ChromaKey)
---------------------------------------------------------------------------------------------------

local function ensureVideoSlot(idx, refActor, planeMovie)
    local slot = S.videoSlots[idx]
    local refAddr = objAddr(refActor)
    if slot and valid(slot.actor) and valid(slot.comp) then
        if slot.ownerActorAddr ~= nil and refAddr ~= nil and slot.ownerActorAddr ~= refAddr then
            destroySlot(slot)
        else
            local match = sameWorldActors(slot.actor, refActor)
            if not match then
                destroySlot(slot)
            end
        end
    end
    ensureSharedAssets()
    if not valid(S.assets.matChroma) then
        logWarnOnce("no_chroma", "chroma-key material unavailable (%s)", MAT_CHROMA_PATH)
        return nil
    end

    slot = slot or {}
    S.videoSlots[idx] = slot
    if not valid(slot.actor) or not valid(slot.comp) then
        if valid(slot.mp) then
            safeCall(function() slot.mp:Close() end)
        end
        slot.mp = nil
        slot.mt = nil
        slot.mid = nil
        slot.midKind = nil
        slot.currentPath = nil
        slot.needsMediaRebind = nil
        slot.zOrder = nil
        slot.depthSign = nil
        local pLoc = safeCall(function() return planeMovie:K2_GetComponentLocation() end)
        local actor, comp = spawnPlaneActor(refActor, pLoc)
        if not actor then
            logWarnOnce("spawn_video", "could not spawn video overlay plane actor")
            return nil
        end
        slot.actor, slot.comp = actor, comp
        slot.attachedParent = nil
        slot.ownerActorAddr = refAddr
    end

    local outer = (not valid(slot.mp) or not valid(slot.mt)) and findOuter(refActor) or nil
    if not valid(slot.mp) then
        local mp = constructObject(CLASS_MEDIA_PLAYER, outer)
        if not valid(mp) then
            logWarnOnce("no_mp", "could not construct %s", CLASS_MEDIA_PLAYER)
            return nil
        end
        safeCall(function() mp.PlayOnOpen = true end)
        pcall(engine.pinObject, mp)
        slot.mp = mp
    end

    if not valid(slot.mt) then
        local mt = constructObject(CLASS_MEDIA_TEXTURE, outer)
        if not valid(mt) then
            logWarnOnce("no_mt", "could not construct %s", CLASS_MEDIA_TEXTURE)
            return nil
        end
        safeCall(function() mt.NewStyleOutput = true end)
        safeCall(function() mt.AutoClear = true end)
        safeCall(function() mt.ClearColor = { R = 0.0, G = 1.0, B = 0.0, A = 1.0 } end)
        safeCall(function() mt:SetMediaPlayer(slot.mp) end)
        safeCall(function() mt:UpdateResource() end)
        pcall(engine.pinObject, mt)
        slot.mt = mt
    end

    if not valid(slot.mid) then
        local mid = safeCall(function()
            return slot.comp:CreateDynamicMaterialInstance(0, S.assets.matChroma, makeFName("None"))
        end)
        if not valid(mid) then
            logWarnOnce("no_chroma_mid", "could not create MID from chroma-key material")
            return nil
        end
        if S.assets.matChromaKind == "simple" then
            safeCall(function() mid:SetTextureParameterValue(makeFName("Texture"), slot.mt) end)
        else
            safeCall(function() mid:SetTextureParameterValue(makeFName("Texture00"), slot.mt) end)
            safeCall(function() mid:SetScalarParameterValue(makeFName("UseTexture01"), 0.0) end)
            safeCall(function() mid:SetScalarParameterValue(makeFName("UseMouthOverlay"), 0.0) end)
            safeCall(function() mid:SetScalarParameterValue(makeFName("MouthVisible"), 0.0) end)
        end
        safeCall(function() slot.comp:SetMaterial(0, mid) end)
        pcall(engine.pinObject, mid)
        slot.mid = mid
        slot.midKind = S.assets.matChromaKind
    end

    return slot
end

local function attachVideoSlot(slot, planeMovie, zOrder)
    local sc = safeCall(function() return planeMovie:K2_GetComponentScale() end)
    local scZ = nonZeroScale(sc and sc.Z or 1.0)
    local depth = M.depthForZOrder(zOrder)
    local depthSign = 1.0
    local pmLoc = safeCall(function() return planeMovie:K2_GetComponentLocation() end)
    local pmUp = safeCall(function() return planeMovie:GetUpVector() end)
    if pmLoc and pmUp then
        local gs = safeCall(globalFn("StaticFindObject"), "/Script/Engine.Default__GameplayStatics")
        local cm = gs and safeCall(function() return gs:GetPlayerCameraManager(planeMovie, 0) end) or nil
        local camLoc = valid(cm) and safeCall(function() return cm:GetCameraLocation() end) or nil
        if camLoc then
            local toCam = { X = camLoc.X - pmLoc.X, Y = camLoc.Y - pmLoc.Y, Z = camLoc.Z - pmLoc.Z }
            if dot(pmUp, toCam) < 0 then
                depthSign = -1.0
            end
        end
    end
    local signedDepth = depth * depthSign
    if slot.attachedParent ~= planeMovie then
        safeCall(function()
            slot.actor:K2_AttachToComponent(planeMovie, makeFName("None"), 1, 1, 1, false)
        end)
        slot.attachedParent = planeMovie
        slot.zOrder = nil
        slot.depthSign = nil
    end
    if slot.zOrder ~= zOrder or slot.depthSign ~= depthSign then
        safeCall(function()
            slot.comp:K2_SetRelativeLocationAndRotation(
                { X = 0.0, Y = 0.0, Z = signedDepth / scZ },
                { Pitch = 0.0, Yaw = 0.0, Roll = 0.0 },
                false, {}, true
            )
            slot.comp:SetRelativeScale3D({ X = 1.0, Y = 1.0, Z = 1.0 })
            slot.comp:SetTranslucentSortPriority(10 + math.floor(zOrder))
        end)
        slot.zOrder = zOrder
        slot.depthSign = depthSign
    end
end

local function baseMoviePlayer()
    local handler = S.battleHandler
    if valid(handler) then
        local mp = safeCall(function() return handler.Player end)
        if valid(mp) then return mp end
    end
    for _, mpName in ipairs({ "MP_MainGame_Fam_00", "MP_MainGame_Fam_01" }) do
        local sf = globalFn("StaticFindObject")
        local mp = sf and safeCall(sf, "/Game/Bacchus/Gameplay/Character/Fam/" .. mpName .. "." .. mpName) or nil
        if valid(mp) and safeCall(function() return mp:IsPlaying() end) then return mp end
    end
    if type(S.cachedMediaPlayers) ~= "table" or #S.cachedMediaPlayers == 0 then
        S.cachedMediaPlayers = engine.findAll("MediaPlayer")
    end
    local anyValid = false
    for _, mp in ipairs(S.cachedMediaPlayers) do
        if valid(mp) then
            anyValid = true
            local isOverlay = false
            for _, slot in pairs(S.videoSlots) do
                if slot.mp == mp then isOverlay = true; break end
            end
            if not isOverlay and safeCall(function() return mp:IsPlaying() end) then
                return mp
            end
        end
    end
    if not anyValid then S.cachedMediaPlayers = nil end
    return nil
end

local function readBaseMovieUrl(allowQuery)
    if not allowQuery and S.battleLastUrl ~= nil then
        return S.battleLastUrl
    end
    local handler = S.battleHandler
    if valid(handler) then
        local mp = safeCall(function() return handler.Player end)
        if valid(mp) then
            local url = safeCall(function() return mp:GetUrl() end)
            if type(url) == "string" and url ~= "" then
                S.battleLastUrl = url
                return url
            end
        end
        local src = safeCall(function() return handler.CurrentMediaSource end)
        if valid(src) then
            local fp = safeCall(function() return src.FilePath end)
            if type(fp) == "string" and fp ~= "" then
                S.battleLastUrl = fp
                return fp
            end
        end
    end
    local mp = baseMoviePlayer()
    if valid(mp) then
        local url = safeCall(function() return mp:GetUrl() end)
        if type(url) == "string" and url ~= "" then
            S.battleLastUrl = url
            return url
        end
    end
    return ""
end

local function readTicks(mp)
    local ts = safeCall(function() return mp:GetTime() end)
    if ts == nil then return nil end
    local ticks = safeCall(function() return ts.Ticks end)
    if type(ticks) == "number" then return ticks end
    return nil
end

local function stopVideoSyncTimer()
    if S.videoSyncTimer then
        S.videoSyncTimer.cancelled = true
        S.videoSyncTimer = nil
    end
end

local function tickVideoSync()
    if not S.videoSyncTimer or S.videoSyncTimer.cancelled then return end
    local baseMp = baseMoviePlayer()
    local baseTicks = valid(baseMp) and readTicks(baseMp) or nil
    local basePaused = valid(baseMp) and (safeCall(function() return baseMp:IsPaused() end) == true) or false
    local baseRate = valid(baseMp) and safeCall(function() return baseMp:GetRate() end) or nil
    local now = os.clock()
    local anyVisible = false

    for _, slot in pairs(S.videoSlots) do
        if slot.visible and valid(slot.mp) and slot.currentPath then
            anyVisible = true
            if valid(baseMp) then
                if basePaused then
                    if not safeCall(function() return slot.mp:IsPaused() end) then
                        safeCall(function() slot.mp:Pause() end)
                    end
                elseif safeCall(function() return slot.mp:IsPaused() end) then
                    safeCall(function() slot.mp:Play() end)
                end
                if type(baseRate) == "number" then
                    local curRate = safeCall(function() return slot.mp:GetRate() end)
                    if type(curRate) == "number" and math.abs(curRate - baseRate) > 0.01 then
                        safeCall(function() slot.mp:SetRate(baseRate) end)
                    end
                end
                local ready = safeCall(function() return slot.mp:IsReady() end) == true
                local playing = safeCall(function() return slot.mp:IsPlaying() end) == true
                local overTicks = readTicks(slot.mp)
                if ready and playing and type(baseTicks) == "number" then
                    if slot.needInitialSync then
                        slot.needInitialSync = false
                        if baseTicks > INITIAL_SYNC_THRESHOLD_TICKS
                            and (overTicks == nil or math.abs(overTicks - baseTicks) > INITIAL_SYNC_THRESHOLD_TICKS) then
                            safeCall(function() slot.mp:Seek({ Ticks = baseTicks }) end)
                            slot.lastSeekAt = now
                        end
                    elseif M.shouldSeekSync(baseTicks, overTicks) and (now - (slot.lastSeekAt or 0)) >= SEEK_COOLDOWN_SEC then
                        safeCall(function() slot.mp:Seek({ Ticks = baseTicks }) end)
                        slot.lastSeekAt = now
                    end
                end
            end
        end
    end

    if anyVisible then
        delay(VIDEO_SYNC_INTERVAL_MS, tickVideoSync)
    else
        stopVideoSyncTimer()
    end
end

local function startVideoSyncTimer()
    if S.videoSyncTimer and not S.videoSyncTimer.cancelled then return end
    local token = { cancelled = false }
    S.videoSyncTimer = token
    delay(VIDEO_SYNC_INTERVAL_MS, tickVideoSync)
end

local function stopFlipbookSyncTimer()
    if S.flipbookSyncTimer then
        S.flipbookSyncTimer.cancelled = true
        S.flipbookSyncTimer = nil
    end
end

---------------------------------------------------------------------------------------------------
-- sprite slot management (standing bar + flipbook overlays, RGBA PNG via BaseM_SpriteMaterial)
---------------------------------------------------------------------------------------------------

local function ensureSpriteSlot(pool, idx, refActor, spawnLoc)
    local slot = pool[idx]
    local refAddr = objAddr(refActor)
    if slot and valid(slot.actor) and valid(slot.comp) then
        if slot.ownerActorAddr ~= nil and refAddr ~= nil then
            if slot.ownerActorAddr ~= refAddr then
                destroySlot(slot)
            end
        else
            local match = sameWorldActors(slot.actor, refActor)
            if not match then
                destroySlot(slot)
            end
        end
    end
    ensureSharedAssets()
    if not valid(S.assets.matSprite) then
        logWarnOnce("no_sprite", "sprite material unavailable (%s)", MAT_SPRITE_PATH)
        return nil
    end

    slot = slot or {}
    pool[idx] = slot
    if not valid(slot.actor) or not valid(slot.comp) then
        local actor, comp = spawnPlaneActor(refActor, spawnLoc)
        if not actor then
            logWarnOnce("spawn_sprite", "could not spawn sprite overlay plane actor")
            return nil
        end
        slot.actor, slot.comp = actor, comp
        slot.ownerActorAddr = refAddr
        slot.attachedParent = nil
        slot.mid = nil
        slot.currentTex = nil
        slot.lastPlaneScale = nil
        slot.lastPlaneLoc = nil
        slot.lastPlaneUp = nil
        slot.awaitingCamera = nil
    end

    if not valid(slot.mid) then
        local mid = safeCall(function()
            return slot.comp:CreateDynamicMaterialInstance(0, S.assets.matSprite, makeFName("None"))
        end)
        if not valid(mid) then
            logWarnOnce("no_sprite_mid", "could not create MID from BaseM_SpriteMaterial")
            return nil
        end
        safeCall(function() slot.comp:SetMaterial(0, mid) end)
        pcall(engine.pinObject, mid)
        slot.mid = mid
        slot.midFresh = true
    end

    return slot
end

local function resolveEntryTexture(entry)
    if not entry then return nil end
    if valid(entry.object) then return entry.object end
    if entry.loadFailed then return nil end
    if type(entry.loader) ~= "function" then return nil end
    local ok, tex, lerr = pcall(entry.loader)
    if ok and valid(tex) then
        entry.object = tex
        return tex
    end
    entry.loadFailed = true
    logWarnOnce("img_load:" .. tostring(entry.target) .. ":" .. tostring(entry.modId),
        "could not load image overlay %s: %s", tostring(entry.path), tostring(ok and lerr or tex))
    return nil
end

-- PNG ImportTexture costs ~12-16 ms on the game thread. All lazy loads (visible sync and the
-- background pre-warm) go through one queue so at most one import is ever issued per game tick.
local pumpTextureQueue
local function scheduleTexturePump(ms)
    ms = math.max(0, math.floor(tonumber(ms) or 0))
    local current = S.texturePumpTimer
    if current and not current.cancelled and (current.ms or 0) <= ms then return end
    if current and not current.cancelled then current.cancelled = true end
    local token = { cancelled = false, ms = ms }
    S.texturePumpTimer = token
    delay(ms, function()
        if token.cancelled or S.texturePumpTimer ~= token then return end
        S.texturePumpTimer = nil
        pumpTextureQueue()
    end)
end

local function enqueueTexture(entry, priority)
    if not entry or entry.loadFailed or valid(entry.object) or type(entry.loader) ~= "function" then
        return false
    end
    priority = priority or TEXTURE_PRIORITY_PREWARM
    local existing = S.textureQueued[entry]
    if existing then
        if priority < (existing.priority or TEXTURE_PRIORITY_PREWARM) then
            existing.priority = priority
            scheduleTexturePump(priority == TEXTURE_PRIORITY_URGENT and 0 or PREWARM_INTERVAL_MS)
        end
        return false
    end
    S.textureSeq = (S.textureSeq or 0) + 1
    local item = { entry = entry, priority = priority, seq = S.textureSeq }
    S.textureQueued[entry] = item
    S.textureQueue[#S.textureQueue + 1] = item
    scheduleTexturePump(priority == TEXTURE_PRIORITY_URGENT and 0 or PREWARM_INTERVAL_MS)
    return true
end

local function dropQueuedTexture(entry)
    local item = entry and S.textureQueued[entry]
    if not item then return end
    S.textureQueued[entry] = nil
    for i = #S.textureQueue, 1, -1 do
        if S.textureQueue[i] == item then table.remove(S.textureQueue, i) end
    end
end

local function armTextureImportCooldown()
    -- Prevent a second sync/prewarm/pump pass in the same game tick from issuing another
    -- ImportTexture; the release runs on the next tick after the current drain.
    local token = {}
    S.textureCooldownToken = token
    S.textureImportCooldown = true
    local function release()
        if S.textureCooldownToken ~= token then return end
        S.textureCooldownToken = nil
        S.textureImportCooldown = false
    end
    if delayDepth > 0 then
        -- Scheduled from a timer callback: delay(0) already runs on the next tick.
        if delay(0, release) == false then release() end
        return
    end
    -- Scheduled from a queue job/hook before timers::pump: a plain delay(0) would fire
    -- later in this same drain (and clear the guard before the urgent pump). Take one
    -- extra delayed hop so the release runs on the next tick.
    local function deferRelease()
        if delay(0, release) == false then release() end
    end
    if delay(0, deferRelease) == false then release() end
end

local function importEntryTextureNow(entry)
    armTextureImportCooldown()
    return resolveEntryTexture(entry)
end

local function resolveEntryTextureBudget(entry, budget)
    if not entry then return nil end
    if valid(entry.object) then return entry.object end
    if entry.loadFailed or type(entry.loader) ~= "function" then return nil end
    if budget then
        local remaining = budget.remaining or 0
        if remaining > 0 and not S.textureImportCooldown and not S.texturePumpTimer
            and #S.textureQueue == 0 and not S.textureQueued[entry] then
            budget.remaining = remaining - 1
            return importEntryTextureNow(entry)
        end
        enqueueTexture(entry, TEXTURE_PRIORITY_URGENT)
        return nil
    end
    return importEntryTextureNow(entry)
end

pumpTextureQueue = function()
    local queue = S.textureQueue
    if #queue == 0 then
        if S.searchPrewarmScheduled and not S.prewarmTimer then S.prewarmDone = true end
        return
    end
    if S.textureImportCooldown then
        -- An earlier direct visible sync already spent this tick's single import budget.
        -- Keep the queue intact and retry on the next tick so urgent entries are not dropped.
        scheduleTexturePump(0)
        return
    end
    local bestIdx, best = 1, queue[1]
    for i = 2, #queue do
        local item = queue[i]
        local ip = item.priority or TEXTURE_PRIORITY_PREWARM
        local bp = best.priority or TEXTURE_PRIORITY_PREWARM
        if ip < bp or (ip == bp and item.seq < best.seq) then
            bestIdx, best = i, item
        end
    end
    table.remove(queue, bestIdx)
    S.textureQueued[best.entry] = nil
    local entry = best.entry
    if entry.active and not valid(entry.object) and not entry.loadFailed then
        importEntryTextureNow(entry)
    end
    if #queue > 0 then
        local nextPriority = queue[1].priority or TEXTURE_PRIORITY_PREWARM
        for i = 2, #queue do
            local p = queue[i].priority or TEXTURE_PRIORITY_PREWARM
            if p < nextPriority then nextPriority = p end
        end
        scheduleTexturePump(nextPriority == TEXTURE_PRIORITY_URGENT and 0 or PREWARM_INTERVAL_MS)
    elseif S.searchPrewarmScheduled and not S.prewarmTimer then
        S.prewarmDone = true
    end
end

local function applySpriteTexture(slot, tex, zOrder)
    if not slot or not valid(slot.mid) or not valid(tex) then return false end
    if slot.currentTex ~= tex or slot.midFresh then
        safeCall(function() slot.mid:SetTextureParameterValue(makeFName("SpriteTexture"), tex) end)
        safeCall(function() slot.comp:SetMaterial(0, slot.mid) end)
        slot.currentTex = tex
        if slot.midFresh then
            slot.midFresh = false
            delay(0, function()
                if slot.currentTex == tex and valid(slot.mid) and valid(slot.comp) then
                    safeCall(function() slot.mid:SetTextureParameterValue(makeFName("SpriteTexture"), tex) end)
                    safeCall(function() slot.comp:SetMaterial(0, slot.mid) end)
                end
            end)
        end
    end
    safeCall(function() slot.comp:SetTranslucentSortPriority(10 + math.floor(zOrder)) end)
    return true
end

---------------------------------------------------------------------------------------------------
-- battle & search sync
---------------------------------------------------------------------------------------------------

local function hideAllBattleSlots(closeMedia)
    for _, slot in pairs(S.videoSlots) do hideSlot(slot, closeMedia) end
    for _, slot in pairs(S.flipbookSlots) do hideSlot(slot, false) end
    stopVideoSyncTimer()
    stopFlipbookSyncTimer()
    S.battleLastFlipbookFrame = nil
end

local function hideAllSearchSlots()
    for _, slot in pairs(S.searchSlots) do hideSlot(slot, false) end
end

local syncBattleOverlays

local function tickFlipbookSync()
    if not S.flipbookSyncTimer or S.flipbookSyncTimer.cancelled then return end
    local actor = S.battleActor
    if not isLiveActor(actor) or isActorHidden(actor) then
        stopFlipbookSyncTimer()
        return
    end
    local pf = safeCall(function() return actor.PaperFlipbook_Front end)
    local pb = safeCall(function() return actor.PaperFlipbook_Back end)
    local pfVis = isCompVisible(pf)
    local pbVis = isCompVisible(pb)
    if not pfVis and not pbVis then
        stopFlipbookSyncTimer()
        return
    end
    local fIdx = pfVis and (tonumber(safeCall(function() return pf.CachedFrameIndex end)) or -1) or -1
    local bIdx = pbVis and (tonumber(safeCall(function() return pb.CachedFrameIndex end)) or -1) or -1
    local frameSig = tostring(bIdx) .. ":" .. tostring(fIdx)
    if S.battleLastFlipbookFrame ~= frameSig then
        S.battleLastFlipbookFrame = frameSig
        syncBattleOverlays(false)
    end
    if S.flipbookSyncTimer and not S.flipbookSyncTimer.cancelled then
        delay(FLIPBOOK_SYNC_INTERVAL_MS, tickFlipbookSync)
    end
end

local function startFlipbookSyncTimer()
    if S.flipbookSyncTimer and not S.flipbookSyncTimer.cancelled then return end
    local token = { cancelled = false }
    S.flipbookSyncTimer = token
    delay(FLIPBOOK_SYNC_INTERVAL_MS, tickFlipbookSync)
end

syncBattleOverlays = function(force)
    if not hasActiveVideoOverlays() and not hasActiveImageOverlays() then
        hideAllBattleSlots(true)
        return
    end
    local actor = S.battleActor
    if not isLiveActor(actor) then
        actor = findLiveInstance("BP_BT0000_C")
        S.battleActor = actor
    end
    if not isLiveActor(actor) or isActorHidden(actor) then
        hideAllBattleSlots(false)
        return
    end

    local root = safeCall(function() return actor.RootComponent end)
    local pm = safeCall(function() return actor.PlaneMovie end)
    local pf = safeCall(function() return actor.PaperFlipbook_Front end)
    local pb = safeCall(function() return actor.PaperFlipbook_Back end)
    local pmVis = isCompVisible(pm)
    local pfVis = isCompVisible(pf)
    local pbVis = isCompVisible(pb)

    if not valid(root) or not valid(pm) or (not pmVis and not pfVis and not pbVis) then
        hideAllBattleSlots(false)
        return
    end

    if pfVis or pbVis then
        for _, slot in pairs(S.videoSlots) do hideSlot(slot, false) end
        stopVideoSyncTimer()
        local frameKeys = {}
        local fbKeys = {}
        if pbVis then
            local sk = M.resolveFlipbookFrameKey(pb)
            if sk then frameKeys[#frameKeys + 1] = sk end
            local nm = objectName(safeCall(function() return pb:GetFlipbook() end))
            if nm then fbKeys[#fbKeys + 1] = nm end
        end
        if pfVis then
            local sk = M.resolveFlipbookFrameKey(pf)
            if sk then frameKeys[#frameKeys + 1] = sk end
            local nm = objectName(safeCall(function() return pf:GetFlipbook() end))
            if nm then fbKeys[#fbKeys + 1] = nm end
        end
        local overlays = M.selectActiveImageOverlays(frameKeys)
        if #overlays == 0 then
            if #fbKeys == 0 and S.battleLastFlipbook then fbKeys[1] = S.battleLastFlipbook end
            overlays = M.selectActiveImageOverlays(fbKeys)
        end
        local texBudget = { remaining = 1 }
        for i, entry in ipairs(overlays) do
            local tex = resolveEntryTextureBudget(entry, texBudget)
            if valid(tex) then
                local slot = ensureSpriteSlot(S.flipbookSlots, i, actor, safeCall(function() return pm:K2_GetComponentLocation() end))
                if slot and applySpriteTexture(slot, tex, entry.zOrder) then
                    attachVideoSlot(slot, pm, entry.zOrder)
                    showSlot(slot)
                end
            end
        end
        for i = #overlays + 1, #S.flipbookSlots do
            hideSlot(S.flipbookSlots[i], false)
        end
        local fIdx = pfVis and (tonumber(safeCall(function() return pf.CachedFrameIndex end)) or -1) or -1
        local bIdx = pbVis and (tonumber(safeCall(function() return pb.CachedFrameIndex end)) or -1) or -1
        S.battleLastFlipbookFrame = tostring(bIdx) .. ":" .. tostring(fIdx)
        startFlipbookSyncTimer()
        return
    end

    -- Movie mode: hide flipbook slots and sync green-screen .mp4 overlays on PlaneMovie.
    stopFlipbookSyncTimer()
    S.battleLastFlipbookFrame = nil
    for _, slot in pairs(S.flipbookSlots) do hideSlot(slot, false) end
    local url = readBaseMovieUrl(force == true or S.battleLastUrl == nil)
    local stem = M.extractMovieStem(url)
    local overlays = M.selectActiveVideoOverlays(stem)
    if #overlays == 0 then
        for _, slot in pairs(S.videoSlots) do hideSlot(slot, false) end
        stopVideoSyncTimer()
        return
    end

    local baseMp = baseMoviePlayer()
    local baseLoop = valid(baseMp) and (safeCall(function() return baseMp:IsLooping() end) == true) or true
    local baseRate = valid(baseMp) and safeCall(function() return baseMp:GetRate() end) or 1.0
    local anyShown = false

    for i, entry in ipairs(overlays) do
        local slot = ensureVideoSlot(i, actor, pm)
        if slot then
            attachVideoSlot(slot, pm, entry.zOrder)
            if slot.currentPath ~= entry.path then
                if slot.needsMediaRebind then
                    slot.needsMediaRebind = false
                    safeCall(function() slot.mp.PlayOnOpen = true end)
                    if valid(slot.mt) then
                        safeCall(function() slot.mt.NewStyleOutput = true end)
                        safeCall(function() slot.mt:SetMediaPlayer(slot.mp) end)
                        safeCall(function() slot.mt:UpdateResource() end)
                    end
                    if valid(slot.mid) and valid(slot.mt) then
                        if slot.midKind == "simple" then
                            safeCall(function() slot.mid:SetTextureParameterValue(makeFName("Texture"), slot.mt) end)
                        else
                            safeCall(function() slot.mid:SetTextureParameterValue(makeFName("Texture00"), slot.mt) end)
                        end
                        safeCall(function() slot.comp:SetMaterial(0, slot.mid) end)
                    end
                end
                local okOpen = safeCall(function() return slot.mp:OpenFile(entry.path) end)
                if okOpen == false then
                    safeCall(function() slot.mp:OpenUrl("file://" .. entry.path:gsub("\\", "/")) end)
                end
                slot.currentPath = entry.path
                slot.needInitialSync = true
                slot.lastSeekAt = 0
                logInfoOnce("open:" .. entry.target .. ":" .. tostring(entry.modId),
                    "video overlay opened t=%.2fs stem=%s z=%s path=%s", os.clock(), tostring(stem), tostring(entry.zOrder), tostring(entry.path))
                local wKey = select(1, worldKey(actor)) or "world"
                local checkKey = "video_check:" .. tostring(wKey) .. ":" .. tostring(stem)
                if not S.logged[checkKey] and (S.videoCheckCount or 0) < 4 then
                    S.videoCheckCount = (S.videoCheckCount or 0) + 1
                    local openSlot, openStem, openPm, openWorld = slot, stem, pm, tostring(wKey)
                    delay(450, function()
                        if valid(openSlot.mp) and valid(openSlot.mt) then
                            local r = safeCall(function() return openSlot.mp:IsReady() end)
                            local p = safeCall(function() return openSlot.mp:IsPlaying() end)
                            local mtW = safeCall(function() return openSlot.mt:GetWidth() end)
                            local mtH = safeCall(function() return openSlot.mt:GetHeight() end)
                            local ticks = readTicks(openSlot.mp)
                            local slotWorld = valid(openSlot.actor) and (select(1, worldKey(openSlot.actor)) or "nil") or "nil"
                            local pmLoc = valid(openPm) and safeCall(function() return openPm:K2_GetComponentLocation() end) or { X = 0, Y = 0, Z = 0 }
                            local sLoc = valid(openSlot.comp) and safeCall(function() return openSlot.comp:K2_GetComponentLocation() end) or { X = 0, Y = 0, Z = 0 }
                            local sSc = valid(openSlot.comp) and safeCall(function() return openSlot.comp:K2_GetComponentScale() end) or { X = 0, Y = 0, Z = 0 }
                            local actHid = valid(openSlot.actor) and tostring(isActorHidden(openSlot.actor)) or "nil"
                            local compVis = valid(openSlot.comp) and tostring(isCompVisible(openSlot.comp)) or "nil"
                            logInfoOnce(checkKey,
                                "video check t=%.2fs world=%s slotWorld=%s ownerAddr=%s stem=%s ready=%s playing=%s ticks=%s mt=%sx%s pmLoc=(%.1f,%.1f,%.1f) slotLoc=(%.1f,%.1f,%.1f) slotSc=(%.3f,%.3f,%.3f) depthSign=%s vis=%s compVis=%s actHid=%s",
                                os.clock(), openWorld, tostring(slotWorld), tostring(openSlot.ownerActorAddr), tostring(openStem),
                                tostring(r), tostring(p), tostring(ticks),
                                tostring(mtW), tostring(mtH),
                                pmLoc.X, pmLoc.Y, pmLoc.Z,
                                sLoc.X, sLoc.Y, sLoc.Z,
                                sSc.X, sSc.Y, sSc.Z,
                                tostring(openSlot.depthSign), tostring(openSlot.visible), compVis, actHid)
                        end
                    end)
                end
            elseif safeCall(function() return slot.mp:IsPaused() end) then
                safeCall(function() slot.mp:Play() end)
            end
            safeCall(function() slot.mp:SetLooping(baseLoop) end)
            if type(baseRate) == "number" then
                safeCall(function() slot.mp:SetRate(baseRate) end)
            end
            showSlot(slot)
            anyShown = true
        end
    end

    for i = #overlays + 1, #S.videoSlots do
        hideSlot(S.videoSlots[i], false)
    end
    if anyShown then
        startVideoSyncTimer()
    else
        stopVideoSyncTimer()
    end
end

local function searchTextureKeys()
    local keys = {}
    for _, k in ipairs(STAND_FALLBACK_KEYS) do keys[#keys + 1] = k end
    return keys
end

local function syncSearchOverlays(force)
    if not hasActiveImageOverlays() then
        hideAllSearchSlots()
        return
    end
    local actor = S.searchActor
    if not isLiveActor(actor) then
        if S.inSearchMode then
            actor = findSearchActorFast()
            S.searchActor = actor
        end
    end
    if not isLiveActor(actor) or isActorHidden(actor) then
        hideAllSearchSlots()
        return
    end
    local plane = safeCall(function() return actor.Plane end)
    local root = safeCall(function() return actor.RootComponent end)
    if not valid(plane) or not valid(root) or not isCompVisible(plane) then
        hideAllSearchSlots()
        return
    end

    local rawOverlays = M.selectActiveImageOverlays(searchTextureKeys())
    local overlays, seenMod = {}, {}
    for _, entry in ipairs(rawOverlays) do
        local key = tostring(entry.modId or entry.seq)
        if not seenMod[key] then
            seenMod[key] = true
            overlays[#overlays + 1] = entry
        end
    end
    if #overlays == 0 then
        hideAllSearchSlots()
        return
    end

    local texBudget = { remaining = 1 }
    for i, entry in ipairs(overlays) do
        local tex = resolveEntryTextureBudget(entry, texBudget)
        if valid(tex) then
            local pLoc = safeCall(function() return plane:K2_GetComponentLocation() end)
            local slot = ensureSpriteSlot(S.searchSlots, i, actor, pLoc)
            if slot and applySpriteTexture(slot, tex, entry.zOrder) then
                local gs = safeCall(globalFn("StaticFindObject"), "/Script/Engine.Default__GameplayStatics")
                local cm = gs and safeCall(function() return gs:GetPlayerCameraManager(actor, 0) end) or nil
                local camLoc = valid(cm) and safeCall(function() return cm:GetCameraLocation() end) or nil
                local facingWrong = false
                if slot.attachedParent == root and camLoc then
                    local sLoc = safeCall(function() return slot.comp:K2_GetComponentLocation() end)
                    local sUp = safeCall(function() return slot.comp:GetUpVector() end)
                    facingWrong = M.needsCameraFacingRelayout(sLoc, sUp, camLoc)
                end
                local needLayout = force
                    or slot.attachedParent ~= root
                    or slot.zOrder ~= entry.zOrder
                    or (slot.awaitingCamera and camLoc ~= nil)
                    or planeScaleChanged(plane, slot.lastPlaneScale)
                    or planeLocChanged(plane, slot.lastPlaneLoc)
                    or planeRotChanged(plane, slot.lastPlaneUp)
                    or facingWrong
                if needLayout then
                    local planeBasis = buildPlaneBasis(plane, actor)
                    local parentBasis = buildPlaneBasis(root, nil)
                    if planeBasis and parentBasis then
                        local searchDepth = math.max(2.0, M.depthForZOrder(entry.zOrder) + 1.5)
                        local rLoc, rRot, rScale = M.computeFullFrameRelativeTransform(
                            planeBasis, parentBasis, searchDepth)
                        if slot.attachedParent ~= root then
                            safeCall(function() slot.actor:K2_AttachToComponent(root, makeFName("None"), 1, 1, 1, false) end)
                            slot.attachedParent = root
                        end
                        local worldScale = { X = planeBasis.horizLen / 100.0, Y = planeBasis.vertLen / 100.0, Z = 1.0 }
                        safeCall(function()
                            slot.comp:K2_SetRelativeLocationAndRotation(rLoc, rRot, false, {}, true)
                            local okWS = pcall(function() slot.comp:SetWorldScale3D(worldScale) end)
                            if not okWS then
                                slot.comp:SetRelativeScale3D(rScale)
                            end
                        end)
                        slot.lastPlaneScale = { X = planeBasis.scX, Y = planeBasis.scY, Z = planeBasis.scZ }
                        slot.lastPlaneLoc = { X = planeBasis.center.X, Y = planeBasis.center.Y, Z = planeBasis.center.Z }
                        slot.lastPlaneUp = planeBasis.az
                        slot.awaitingCamera = (camLoc == nil)
                        slot.zOrder = entry.zOrder
                        local slotLoc = safeCall(function() return slot.comp:K2_GetComponentLocation() end) or { X = 0, Y = 0, Z = 0 }
                        local slotSc = safeCall(function() return slot.comp:K2_GetComponentScale() end) or { X = 0, Y = 0, Z = 0 }
                        local camDesc = camLoc and string.format("(%.1f,%.1f,%.1f)", camLoc.X, camLoc.Y, camLoc.Z) or "nil"
                        logInfoOnce("search:" .. entry.target .. ":" .. tostring(objAddr(actor) or "?"),
                            "search overlay attached t=%.2fs target=%s z=%s depth=%.1f planeLoc=(%.1f,%.1f,%.1f) slotLoc=(%.1f,%.1f,%.1f) slotSc=(%.3f,%.3f,%.3f) cam=%s",
                            os.clock(), tostring(entry.target), tostring(entry.zOrder), searchDepth,
                            planeBasis.center.X, planeBasis.center.Y, planeBasis.center.Z,
                            slotLoc.X, slotLoc.Y, slotLoc.Z,
                            slotSc.X, slotSc.Y, slotSc.Z,
                            camDesc)
                    end
                end
                showSlot(slot)
            end
        end
    end
    for i = #overlays + 1, #S.searchSlots do
        hideSlot(S.searchSlots[i], false)
    end
end

local function stopSearchSyncTimer()
    if S.searchSyncTimer then
        S.searchSyncTimer.cancelled = true
        S.searchSyncTimer = nil
    end
end

local function tickSearchSync()
    if not S.searchSyncTimer or S.searchSyncTimer.cancelled then return end
    if S.inSearchMode and hasActiveImageOverlays() then
        syncSearchOverlays(false)
        delay(SEARCH_SYNC_INTERVAL_MS, tickSearchSync)
    else
        stopSearchSyncTimer()
    end
end

local function startSearchSyncTimer()
    if not hasActiveImageOverlays() then return end
    if S.searchSyncTimer and not S.searchSyncTimer.cancelled then return end
    local token = { cancelled = false }
    S.searchSyncTimer = token
    delay(SEARCH_SYNC_INTERVAL_MS, tickSearchSync)
end

local function stopBattleCheckTimer()
    if S.battleCheckTimer then
        S.battleCheckTimer.cancelled = true
        S.battleCheckTimer = nil
    end
end

local function scheduleSearchPrewarm()
    if S.searchPrewarmScheduled then return end
    S.searchPrewarmScheduled = true
    local token = { cancelled = false }
    S.prewarmTimer = token

    -- Keep PNG imports off startup/loading frames, then trickle every active image overlay
    -- (Bar sprites first, then battle/flipbook frames) one per PREWARM_INTERVAL_MS. The old
    -- 750 ms trickle paused during flipbook playback, so a 67-frame mod entered its first
    -- battle with most textures cold and paid ImportTexture on battle frames.
    delay(PREWARM_GRACE_MS, function()
        if not S.prewarmTimer or S.prewarmTimer ~= token or token.cancelled then return end
        if not hasActiveImageOverlays() then
            S.prewarmTimer = nil
            S.searchPrewarmScheduled = false
            return
        end
        local raw = M.selectActiveImageOverlays(searchTextureKeys())
        local seenMod = {}
        local budget = { remaining = 1 }
        for _, entry in ipairs(raw) do
            local key = tostring(entry.modId or entry.seq)
            if not seenMod[key] then
                seenMod[key] = true
                if not valid(entry.object) and not entry.loadFailed then
                    resolveEntryTextureBudget(entry, budget)
                end
            end
        end
        for _, entry in ipairs(S.entries) do
            if entry.active and entry.kind == "image"
                and not valid(entry.object) and not entry.loadFailed then
                enqueueTexture(entry, TEXTURE_PRIORITY_PREWARM)
            end
        end
        S.prewarmTimer = nil
        if #S.textureQueue == 0 and not S.texturePumpTimer and not S.textureImportCooldown then
            S.prewarmDone = true
        end
    end)
end

local function tickBattleCheck()
    if not S.battleCheckTimer or S.battleCheckTimer.cancelled then return end
    if hasActiveVideoOverlays() or hasActiveImageOverlays() then
        syncBattleOverlays(false)
        if hasActiveImageOverlays() then
            if isLiveActor(S.searchActor) then
                syncSearchOverlays(false)
            elseif S.inSearchMode then
                local found = findSearchActorFast()
                if found then
                    S.searchActor = found
                    syncSearchOverlays(true)
                end
            elseif not (isLiveActor(S.battleActor) and not isActorHidden(S.battleActor)) then
                local now = os.clock()
                if S.lastSearchProbeAt == nil or (now - S.lastSearchProbeAt) >= 1.0 then
                    S.lastSearchProbeAt = now
                    local found = findSearchActorFast()
                    if found then
                        S.searchActor = found
                        syncSearchOverlays(true)
                    end
                end
            end
        end
        delay(BATTLE_CHECK_INTERVAL_MS, tickBattleCheck)
    else
        stopBattleCheckTimer()
    end
end

local function startBattleCheckTimer()
    if S.battleCheckTimer and not S.battleCheckTimer.cancelled then return end
    local token = { cancelled = false }
    S.battleCheckTimer = token
    delay(BATTLE_CHECK_INTERVAL_MS, tickBattleCheck)
end

local function scheduleBattleBurst(force)
    syncBattleOverlays(force)
    delay(0, function() syncBattleOverlays(force) end)
    delay(100, function() syncBattleOverlays(force) end)
    delay(250, function() syncBattleOverlays(force) end)
    delay(450, function() syncBattleOverlays(force) end)
end

scheduleSearchBurst = function(force)
    syncSearchOverlays(force)
    delay(0, function() syncSearchOverlays(force) end)
    delay(250, function() syncSearchOverlays(force) end)
    delay(600, function() syncSearchOverlays(force) end)
end

---------------------------------------------------------------------------------------------------
-- hooks & object observers (installed lazily on first overlay registration)
---------------------------------------------------------------------------------------------------

local function tryHook(path, post)
    local reg = globalFn("RegisterHook")
    if not reg then return false end
    local ok = pcall(reg, path, post)
    return ok
end

local function installHooks()
    if S.hooksInstalled then return end
    local reg = globalFn("RegisterHook")
    if not reg then return end
    S.hooksInstalled = true

    tryHook(CLASS_BATTLE_FAM .. ":OnPlayNewMovie", function(self, p1)
        local actor = unwrapParam(self)
        if isLiveActor(actor) then S.battleActor = actor end
        local handler = unwrapParam(p1)
        if valid(handler) then S.battleHandler = handler end
        S.battleLastUrl = nil
        S.battleLastFlipbook = nil
        scheduleBattleBurst(true)
    end)

    tryHook(CLASS_BATTLE_FAM .. ":PlayFlipbooks", function(self, p1, p2)
        local actor = unwrapParam(self)
        if isLiveActor(actor) then S.battleActor = actor end
        local fb1 = unwrapParam(p1)
        local fb2 = unwrapParam(p2)
        S.battleLastFlipbook = objectName(fb2) or objectName(fb1)
        scheduleBattleBurst(true)
    end)

    tryHook(CLASS_BATTLE_FAM .. ":StopFlipbooks", function(self)
        local actor = unwrapParam(self)
        if isLiveActor(actor) then S.battleActor = actor end
        S.battleLastFlipbook = nil
        S.battleLastUrl = nil
        scheduleBattleBurst(true)
    end)

    tryHook(CLASS_BATTLE_FAM .. ":OnStartSearchMode", function(self)
        local actor = unwrapParam(self)
        if isLiveActor(actor) then S.battleActor = actor end
        S.inSearchMode = true
        startSearchSyncTimer()
        scheduleSearchBurst(true)
        syncBattleOverlays(false)
    end)

    tryHook(CLASS_BATTLE_FAM .. ":OnEndSearchMode", function(self)
        local actor = unwrapParam(self)
        if isLiveActor(actor) then S.battleActor = actor end
        S.inSearchMode = false
        stopSearchSyncTimer()
        hideAllSearchSlots()
        scheduleBattleBurst(true)
    end)

    if S.searchBeginPlayPreId == nil and S.searchBeginPlayPostId == nil then
        local ok, preId, postId = pcall(reg, CLASS_SEARCH_FAM .. ":ReceiveBeginPlay", function(self)
            local actor = unwrapParam(self)
            if isLiveActor(actor) then S.searchActor = actor end
            scheduleSearchBurst(true)
        end)
        if ok then
            S.searchBeginPlayPreId = preId
            S.searchBeginPlayPostId = postId
        end
    end

    for _, fnName in ipairs({ "Start", "ResumeFromSave" }) do
        tryHook(CLASS_SEARCH_SUBSYSTEM .. ":" .. fnName, function()
            S.inSearchMode = true
            startSearchSyncTimer()
            scheduleSearchBurst(true)
        end)
    end

    for _, fnName in ipairs({ "Play", "OnMediaPlayerOpenFinished" }) do
        tryHook(CLASS_MEDIA_HANDLER .. ":" .. fnName, function(self)
            local handler = unwrapParam(self)
            if not valid(handler) or not isLiveActor(S.battleActor) then return end
            local isFam = (handler == S.battleHandler)
            if not isFam then
                local pName = objectName(safeCall(function() return handler.Player end)) or ""
                if pName:sub(1, 15) == "MP_MainGame_Fam" then
                    isFam = true
                end
            end
            if not isFam then return end
            S.battleHandler = handler
            S.battleLastUrl = nil
            syncBattleOverlays(true)
            delay(60, function() syncBattleOverlays(false) end)
        end)
    end

    for _, cls in ipairs({ CLASS_CMD_HIDE_SEARCH, CLASS_CMD_SHOW_SEARCH }) do
        tryHook(cls .. ":Execute", function()
            delay(0, function() syncSearchOverlays(true); syncBattleOverlays(true) end)
            delay(150, function() syncSearchOverlays(true); syncBattleOverlays(true) end)
        end)
    end

    local notify = globalFn("NotifyOnNewObject")
    if notify then
        if not S.battleNotifyInstalled then
            S.battleNotifyInstalled = pcall(notify, CLASS_BATTLE_FAM, function(obj)
                if isLiveActor(obj) then
                    S.battleActor = obj
                    scheduleBattleBurst(true)
                end
            end)
        end
        if not S.searchNotifyInstalled then
            local ok, nid = pcall(notify, CLASS_SEARCH_FAM, function(obj)
                if isLiveActor(obj) then
                    S.searchActor = obj
                    scheduleSearchBurst(true)
                end
            end)
            S.searchNotifyInstalled = ok
            if ok and nid ~= nil then S.searchNotifyId = nid end
        end
    end
end

---------------------------------------------------------------------------------------------------
-- public registration / removal used by api/assets.lua
---------------------------------------------------------------------------------------------------

local function removeFromBucket(map, key, entry)
    if not key or not map[key] then return end
    local bucket = map[key]
    for i = #bucket, 1, -1 do
        if bucket[i] == entry then table.remove(bucket, i) end
    end
    if #bucket == 0 then map[key] = nil end
end

function M.register(info)
    local norm, nerr = M.normalizeTarget(info.target, info.kind)
    if not norm then return nil, nerr end

    S.seq = S.seq + 1
    local entry = {
        seq = S.seq,
        modId = info.modId,
        kind = info.kind,
        target = info.target,
        stem = norm.stem,
        pkgPath = norm.path,
        path = info.path,
        object = info.object,
        loader = info.loader,
        loadFailed = false,
        zOrder = info.zOrder or 1,
        active = true,
    }
    S.entries[#S.entries + 1] = entry
    if entry.kind == "video" then
        local b = S.videoByStem[entry.stem] or {}
        b[#b + 1] = entry
        S.videoByStem[entry.stem] = b
    else
        local b = S.imageByStem[entry.stem] or {}
        b[#b + 1] = entry
        S.imageByStem[entry.stem] = b
        if entry.pkgPath then
            local p = S.imageByPath[entry.pkgPath] or {}
            p[#p + 1] = entry
            S.imageByPath[entry.pkgPath] = p
        end
    end

    installHooks()
    startBattleCheckTimer()
    if entry.kind == "image" then
        scheduleSearchPrewarm()
        if S.inSearchMode then
            startSearchSyncTimer()
        end
    end
    if entry.kind == "video" then
        syncBattleOverlays(false)
    else
        syncSearchOverlays(false)
        syncBattleOverlays(false)
    end
    return entry
end

function M.unregister(entry)
    if not entry or not entry.active then return false, "already restored" end
    entry.active = false
    dropQueuedTexture(entry)
    for i = #S.entries, 1, -1 do
        if S.entries[i] == entry then table.remove(S.entries, i) end
    end
    if entry.kind == "video" then
        removeFromBucket(S.videoByStem, entry.stem, entry)
    else
        removeFromBucket(S.imageByStem, entry.stem, entry)
        removeFromBucket(S.imageByPath, entry.pkgPath, entry)
    end

    if not hasActiveVideoOverlays() then
        for _, slot in pairs(S.videoSlots) do hideSlot(slot, true) end
        stopVideoSyncTimer()
    else
        syncBattleOverlays(false)
    end
    if not hasActiveImageOverlays() then
        hideAllSearchSlots()
        for _, slot in pairs(S.flipbookSlots) do hideSlot(slot, false) end
        stopSearchSyncTimer()
    else
        syncSearchOverlays(false)
        syncBattleOverlays(false)
    end
    if not hasActiveVideoOverlays() and not hasActiveImageOverlays() then
        stopBattleCheckTimer()
    end
    return true, 1
end

function M._reset()
    stopVideoSyncTimer()
    stopFlipbookSyncTimer()
    stopSearchSyncTimer()
    stopBattleCheckTimer()
    S.seq = 0
    S.entries = {}
    S.videoByStem = {}
    S.imageByStem = {}
    S.imageByPath = {}
    S.videoSlots = {}
    S.flipbookSlots = {}
    S.searchSlots = {}
    S.battleActor = nil
    S.battleHandler = nil
    S.battleLastUrl = nil
    S.battleLastFlipbook = nil
    S.battleLastFlipbookFrame = nil
    S.cachedMediaPlayers = nil
    S.cachedPC = nil
    S.searchActor = nil
    S.inSearchMode = false
    S.lastSearchProbeAt = nil
    S.searchLoadWorlds = {}
    S.hooksInstalled = false
    if S.prewarmTimer then
        S.prewarmTimer.cancelled = true
        S.prewarmTimer = nil
    end
    if S.texturePumpTimer then
        S.texturePumpTimer.cancelled = true
        S.texturePumpTimer = nil
    end
    S.textureQueue = {}
    S.textureQueued = {}
    S.textureSeq = 0
    S.textureImportCooldown = false
    S.textureCooldownToken = nil
    S.searchNotifyInstalled = false
    S.searchNotifyId = nil
    S.searchNotifyClassAddr = nil
    S.searchBeginPlayPreId = nil
    S.searchBeginPlayPostId = nil
    S.battleNotifyInstalled = false
    S.searchPrewarmScheduled = false
    S.prewarmDone = false
    S.videoCheckCount = 0
    S.assets = { planeMesh = nil, matChroma = nil, matChromaKind = nil, matSprite = nil }
    S.logged = {}
end

return M
