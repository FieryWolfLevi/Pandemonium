local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.world: Mod.world / Mod.fx / Mod.console. World movement, camera, HUD, zones and interaction
-- events, plus post-processing and console commands.
--
-- The engine details below are deliberately fail-soft: every lookup is pcall-protected, missing
-- classes/functions return `nil, err`, and nothing throws into the game. Paths marked untested
-- are best-effort names that still need a live probe (see docs/api/world.md).
local log = require("core.log")

local M = {}
M.apiVersion = require("core.version")

-- Engine names that are not proven in docs/GAME_SYSTEMS.md. Keep them here so a live probe can
-- correct one table instead of hunting through the implementation.
local PATHS = {
    gameplayStatics = "/Script/Engine.Default__GameplayStatics",          -- untested path, class is standard UE
    kismetLibrary = "/Script/Engine.Default__KismetSystemLibrary",        -- untested path, class is standard UE
    playerControllers = { "BCS_PlayerController", "PlayerController",
        "BP_PlayerController_MainGame_C", "BP_PlayerController_Boot_C" },
    cameraModifierClass = "/Script/Engine.CameraModifier",
    cameraModifierPostProcess = "/Script/Engine.CameraModifier:BlueprintModifyPostProcess",
    cameraActorClass = "/Script/Engine.CameraActor",
    worlds = { "World" },
    cameras = { "CameraComponent" },
    postProcessVolumes = { "PostProcessVolume" },
    widgets = { "UserWidget" },

    interactHooks = { -- untested: no interact-point UFunction has been observed live yet
        "/Script/Bacchus.BCS_InteractPointDataAsset:Interact",
        "/Script/Bacchus.BCS_InteractPointDataAsset:OnInteract",
        "/Script/Bacchus.BCS_InteractPointDataAsset:Use",
        "/Script/Bacchus.BCS_MainGameSubsystem:Interact",
        "/Script/Bacchus.BCS_MainGameSubsystem:RequestInteract",
        "/Script/Bacchus.BCS_MainGameSubsystem:PlayInteractPoint",
        "/Script/Bacchus.BCS_MainGameSubsystem:OnInteract",
        "/Script/Bacchus.BCS_SearchSubsystem:Interact",
        "/Script/Bacchus.BCS_SearchSubsystem:PlayInteractPoint",
        "/Script/ChobiScript.CBS_Subsystem:StartScript",
        "/Script/ChobiScript.CBS_Subsystem:PlayScript",
        "/Script/ChobiScript.CBS_Subsystem:StartSubsystemInstance",
        "/Script/ChobiScript.CBS_Subsystem:OnSubsystemInstanceStarted",
    },
    pointIdProps = { "InteractPointID", "InteractPointId", "PointID", "PointId",
        "SearchModeInteractPointID", "InteractPoint", "Id", "ID" },

    zoneObjects = { "BCS_MainGameSubsystem", "BCS_SearchModeSubsystem", "BCS_SearchSubsystem", "BCS_PlayerController" },
    zoneProps = { "CurrentInteractPoint", "CurrentInteractPointID", "InteractPoint",
        "CurrentZone", "CurrentArea", "ZoneName" },
    zoneActorClasses = { "BP_InteractPoint_C", "BP_InteractPoint", "BCS_InteractPoint",
        "BCS_InteractPointActor", "InteractPoint" },

    roomHooks = {
        { path = "/Script/Bacchus.BCS_MainGameSubsystem:Start", room = "battle", source = "mainGame" },
        { path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Start.GA_MainGameState_Start_C:K2_ActivateAbility", room = "battle", source = "battleStart" },
        { path = "/Script/Bacchus.BCS_GamePhaseSubsystem:StartGamePhase", room = "battle", source = "gamePhase" },
        { path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_PlayDrinkToBoard.GA_MainGameState_PlayDrinkToBoard_C:K2_ActivateAbility", room = "battle", source = "gamePhase" },
        { path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_ShuffleDrinksOnBoard.GA_MainGameState_ShuffleDrinksOnBoard_C:K2_ActivateAbility", room = "battle", source = "gamePhase" },
        { path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassPlayer.GA_MainGameState_SelectGlassPlayer_C:K2_ActivateAbility", room = "battle", source = "gamePhase" },
        { path = "/Script/Bacchus.BCS_SearchModeSubsystem:Start", source = "searchMode" },
        { path = "/Script/Bacchus.BCS_SearchModeSubsystem:ResumeFromSave", source = "searchResume" },
        { path = "/Script/Bacchus.BCS_ChobiCommand_StartSearchMode:Execute", source = "chobiSearch" },
        { path = "/Script/Bacchus.BCS_ChobiCommand_ResumeSearchMode:Execute", source = "chobiResume" },
        { path = "/Script/Bacchus.BCS_ChobiCommand_SetPlayerInFamRoom:Execute", room = "femmeRoom", source = "famRoom" },
        { path = "/Script/Bacchus.BCS_ChobiCommand_ShowSubLevel:Execute", source = "subLevel" },
    },

    hudPrefixes = { "WB_MainGame", "WB_HUD", "WB_Battle", "WB_Status", "WB_Game" },
    interactKeyHooks = {
        "/Game/Bacchus/Gameplay/System/BP_PlayerController_MainGame.BP_PlayerController_MainGame_C:InpActEvt_IA_Interact_K2Node_EnhancedInputActionEvent_0",
        "/Game/Bacchus/Gameplay/Search/Player/BP_Player_Search.BP_Player_Search_C:InpActEvt_IA_Interact_K2Node_EnhancedInputActionEvent_0",
    },

    drunkActors = { "BP_DrunkEffectPostProcess_C", "BP_DrunkEffectPostProcess" },
    drunkAbilities = { "GA_MainGame_UpdateDrunkEffect_C", "GA_MainGame_UpdateDrunkEffect" },
    drunkLevelProps = { "DrunkLevel", "DrunkEffectLevel", "CurrentDrunkLevel",
        "DrunkLevelIndex", "EffectLevel" },
    drunkSettingsProps = { "PostProcessSettings", "Settings", "PostProcess",
        "PostProcessComponent" },
    drunkMaterialClasses = { "MaterialInstanceDynamic", "MaterialInstanceConstant" },
    drunkMaterialToken = "PostProcess_Drunk",
    drunkScalarParams = { "DrunkLevel", "Drunk", "Level", "Intensity", "EffectLevel",
        "DrunkAmount", "Blur" },
}

local FX_SPEC = {
    vignette = { prop = "VignetteIntensity", override = "bOverride_VignetteIntensity", min = 0, max = 10 },
    grain = { prop = "FilmGrainIntensity", override = "bOverride_FilmGrainIntensity", min = 0, max = 10 },
    chromaticAberration = { prop = "SceneFringeIntensity", override = "bOverride_SceneFringeIntensity", min = 0, max = 10 },
    motionBlur = { prop = "MotionBlurAmount", override = "bOverride_MotionBlurAmount", min = 0, max = 1 },
    bloom = { prop = "BloomIntensity", override = "bOverride_BloomIntensity", min = 0, max = 50 },
    -- A grey screen tint is the closest reversible camera-only proxy for bar smoke: it never
    -- touches scene lighting or a grading LUT, and the exact FLinearColor baseline is restored.
    screenSmoke = { prop = "SceneColorTint", override = "bOverride_SceneColorTint", kind = "color", min = 0, max = 1 },
}

-- Public aliases. `filmGrain` is the descriptive name for the existing `grain` field and
-- `flashRim` is a bloom pulse; both canonicalise before ownership is claimed so the two
-- spellings cannot fight over the same property.
local FX_ALIASES = {
    filmGrain = "grain",
    flashRim = "bloom",
}

local FX_NAMED = {
    vignette = { key = "vignette", default = 1 },
    filmGrain = { key = "grain", default = 0.3 },
    chromaticAberration = { key = "chromaticAberration", default = 1 },
    motionBlur = { key = "motionBlur", default = 1 },
    screenSmoke = { key = "screenSmoke", default = 1 },
    flashRim = { key = "bloom", default = 3 },
}

local SHAKE_CLASS_PATHS = {
    "/Game/Bacchus/Gameplay/Camera/CameraShake/CameraShake_Common.CameraShake_Common_C",
    "/Game/Bacchus/Gameplay/Camera/CameraShake/CameraShake_CommonSlow.CameraShake_CommonSlow_C",
    "/Game/Bacchus/Gameplay/Camera/CameraShake/CameraShake_Common",
    "/Game/Bacchus/Gameplay/Camera/CameraShake/CameraShake_CommonSlow",
    "/Script/EngineCameras.LegacyCameraShake",
}

-- This game's shake assets are Gameplay Cameras `CameraShakeAsset` objects, which are played with
-- StartCameraShakeAsset rather than the UCameraShakeBase StartCameraShake path.
local SHAKE_ASSET_PATHS = {
    "/Game/Bacchus/Gameplay/Camera/CameraShake/CameraShake_Common",
    "/Game/Bacchus/Gameplay/Camera/CameraShake/CameraShake_CommonSlow",
}

local ZONE_TOKENS = {
    femmeRoom = { "famroom", "fam_room", "femmeroom", "femme_room", "femme" },
    restroom = { "toilet", "restroom", "bathroom", "washroom" },
    battle = { "battle", "duel", "showdown" },
    bar = { "barpainting", "doortobar", "backroomdoor", "bookpile", "stool", "lv_sandbox_maingame", "sandbox_maingame", "bar" },
}

---------------------------------------------------------------------------------------------------
-- pure helpers (no engine globals; unit tested)
---------------------------------------------------------------------------------------------------
local P = {}

-- "bar" | "restroom" | "femmeRoom" | "battle" | "unknown"
function P.zoneFromText(text)
    if type(text) ~= "string" or text == "" then return nil end
    local s = text:lower()
    for _, zone in ipairs({ "femmeRoom", "restroom", "battle", "bar" }) do
        for _, token in ipairs(ZONE_TOKENS[zone]) do
            if s:find(token, 1, true) then return zone end
        end
    end
    return nil
end

-- First known zone in a list of names; "unknown" when nothing matches.
function P.zoneFromStrings(list)
    if type(list) ~= "table" then return "unknown" end
    for _, name in ipairs(list) do
        local zone = P.zoneFromText(name)
        if zone then return zone end
    end
    return "unknown"
end

local function currentLevelName()
    local w, gs = worldContext(), gameplayStatics()
    if gs and w then
        local ok, level = invoke(gs, "GetCurrentLevelName", w, true)
        if ok and type(level) == "string" and level ~= "" then return level end
    end
    if valid(w) then
        local n = fullName(w) or ""
        local short = n:match("([^./:]+)$")
        if short and short ~= "" then return short end
    end
    return nil
end

local function emitRoomChange(source, explicitRoom)
    if not S.bus then return end
    local zone = zoneNow()
    local level = currentLevelName()
    local room = explicitRoom
    if type(room) ~= "string" or room == "" then
        room = (zone ~= "unknown" and zone) or level or "unknown"
    end
    if room == "unknown" then return end
    if S.lastRoom == room then return end
    local prev = S.lastRoom
    S.lastRoom = room
    local info = {
        room = room,
        zone = zone,
        level = level,
        previous = prev,
        source = source or "poll",
    }
    S.bus.emit("enterRoom", room, info)
end

local function ensureRoomHooks()
    local any = false
    local register = G("RegisterHook")
    if type(register) == "function" then
        for _, spec in ipairs(PATHS.roomHooks) do
            if S.hookPaths[spec.path] == nil then
                local ok = pcall(register, spec.path, function(self)
                    local explicit = spec.room
                    if spec.room == "battle" or spec.source == "mainGame" or spec.source == "battleStart" then
                        S.battleActive = true
                    elseif spec.source == "searchMode" or spec.source == "searchResume"
                        or spec.source == "searchWidget" or spec.source == "famRoom" then
                        S.battleActive = false
                    end
                    if not explicit and spec.source == "subLevel" then
                        local lv = read(self and self.get and self:get() or self, "Level")
                        if lv ~= nil then explicit = P.zoneFromText(tostring(lv)) end
                    end

                    emitRoomChange(spec.source, explicit)
                end)
                S.hookPaths[spec.path] = ok and true or false
            end
            if S.hookPaths[spec.path] then any = true end
        end
    end
    local notify = G("NotifyOnNewObject")
    if type(notify) == "function" and not S.roomWorldNotify then
        S.roomWorldNotify = true
        pcall(notify, "/Script/Engine.World", function()
            emitRoomChange("world")
        end)
        pcall(notify, "/Game/Bacchus/Art/UI/SeachMode/WB_SearchMode.WB_SearchMode_C", function()
            emitRoomChange("searchWidget")
        end)
    end
    if not S.roomPolling and type(G("ExecuteWithDelay")) == "function" then
        S.roomPolling = true
        local inTick = false
        local function tick()
            if inTick then return end
            if not S.bus or S.bus.count("enterRoom") == 0 then
                S.roomPolling = false
                return
            end
            inTick = true
            pcall(emitRoomChange, "poll")
            local sched = G("ExecuteWithDelay")
            if type(sched) == "function" then
                sched(500, tick)
            else
                S.roomPolling = false
            end
            inTick = false
        end
        G("ExecuteWithDelay")(500, tick)
    end
    S.roomReady = any or S.roomWorldNotify or S.roomPolling
    return S.roomReady
end

-- "DA_InteractPoint_BackRoomDoor", "CS_Search_DoorToBar.x" -> "BackRoomDoor" / "DoorToBar".
function P.pointIdFromText(text)
    if type(text) ~= "string" or text == "" then return nil end
    return text:match("DA_InteractPoint_([%w_]+)")
        or text:match("BP_InteractPoint_([%w_]+)")
        or text:match("InteractPoint_([%w_]+)")
        or text:match("CS_Search_([%w_]+)")
end

-- Copies a colour struct into a plain table so the undo can write it back through the Lua table
-- bridge.  Writing the original struct userdata back is backend-dependent and can leave a
-- partially updated FLinearColor behind.
function P.snapshotColor(value)
    if value == nil then return nil end
    local function comp(primary, fallback)
        local ok, v = pcall(function() return value[primary] end)
        if ok and v ~= nil then return v end
        ok, v = pcall(function() return value[fallback] end)
        if ok then return v end
        return nil
    end
    local r, g, b, a = comp("R", "X"), comp("G", "Y"), comp("B", "Z"), comp("A", "W")
    if type(r) ~= "number" or type(g) ~= "number" or type(b) ~= "number" then return nil end
    if type(a) ~= "number" then a = 1 end
    return { R = r, G = g, B = b, A = a }
end

-- Grey veil used by Mod.fx.screenSmoke. 0 is neutral white (no smoke) and 1 is a 45% grey.
function P.smokeColor(value)
    local k = 1 - 0.45 * value
    return { R = k, G = k, B = k, A = 1 }
end

-- Validates/normalises Mod.fx.postProcess options. Returns a table of field -> value|false,
-- where canonical fields hold numbers (or an FLinearColor-shaped table for screenSmoke).
function P.normalizePostProcess(opts)
    if type(opts) ~= "table" then return nil, "postProcess expects a table" end
    local out = {}
    for key, value in pairs(opts) do
        local canonical = FX_ALIASES[key] or key
        local spec = FX_SPEC[canonical]
        if not spec then return nil, "unknown postProcess field '" .. tostring(key) .. "'" end
        if out[canonical] ~= nil then
            return nil, "postProcess field '" .. canonical .. "' was supplied more than once"
        end
        if value == false then
            out[canonical] = false
        elseif type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge then
            local v = value
            if v < spec.min then v = spec.min end
            if v > spec.max then v = spec.max end
            out[canonical] = spec.kind == "color" and P.smokeColor(v) or v
        else
            return nil, "postProcess." .. key .. " must be a number or false"
        end
    end
    if next(out) == nil then return nil, "postProcess needs at least one field" end
    return out
end

-- false -> 0, otherwise an integer 0..4 (MI_PostProcess_Drunk_00..04).
function P.normalizeDrunkLevel(value)
    if value == false then return 0 end
    if type(value) ~= "number" or value ~= math.floor(value) then
        return nil, "drunk level must be an integer 0..4 or false"
    end
    if value < 0 or value > 4 then return nil, "drunk level must be 0..4 or false" end
    return value
end

function P.isHudClassName(name)
    if type(name) ~= "string" then return false end
    for _, prefix in ipairs(PATHS.hudPrefixes) do
        if name:sub(1, #prefix) == prefix then return true end
    end
    return false
end

M.pure = P

---------------------------------------------------------------------------------------------------
-- engine helpers
---------------------------------------------------------------------------------------------------
local S = {
    visualOwners = {}, -- component key -> field -> mod id
    bus = nil,       -- interaction event bus
    hookPaths = {},  -- path -> true|false
    interactReady = false,
    interactWarned = false,
    cancelWarned = false,
    ppModifierByAddress = {}, -- camera-modifier address -> mod state
    ppHookReady = nil,
    promptHookReady = nil,
    promptPolling = false,
    battleActive = false,
    missingZoneProps = {}, -- class -> prop -> true (avoid re-probing absent UProperties every poll)
    cachedWorld = nil,
    cachedLevelName = nil,
}

local function G(name) return rawget(_G, name) end

local function finiteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function address(o)
    if o == nil then return nil end
    local ok, a = pcall(function() return o:GetAddress() end)
    return ok and a or nil
end

local function read(o, name)
    if o == nil then return nil end
    local ok, v = pcall(function() return o[name] end)
    if ok then return v end
    return nil
end

local function write(o, name, value)
    if o == nil then return false, "no object" end
    local ok, err = pcall(function() o[name] = value end)
    return ok, ok and nil or tostring(err)
end

-- Calls obj:name(...). Returns ok, result-or-error.
local function invoke(o, name, ...)
    if o == nil then return false, "no object" end
    local ok, fn = pcall(function() return o[name] end)
    if not ok or fn == nil then return false, "missing " .. tostring(name) end
    local called, res = pcall(fn, o, ...)
    if not called then return false, tostring(res) end
    return true, res
end

local function allOf(classNames)
    local out, seen = {}, {}
    local f = G("FindAllOf")
    if type(f) ~= "function" then return out end
    for _, className in ipairs(classNames) do
        local ok, list = pcall(f, className)
        if ok and type(list) == "table" then
            for _, o in ipairs(list) do
                if valid(o) then
                    local key = address(o) or o
                    if not seen[key] then seen[key] = true; out[#out + 1] = o end
                end
            end
        end
    end
    return out
end

local function firstOf(classNames)
    local f = G("FindFirstOf")
    if type(f) ~= "function" then return nil end
    for _, className in ipairs(classNames) do
        local ok, o = pcall(f, className)
        if ok and valid(o) then return o end
    end
    return nil
end

local function defaultObject(path, classNames)
    local f = G("StaticFindObject")
    if type(f) == "function" then
        local ok, o = pcall(f, path)
        if ok and valid(o) then return o end
    end
    return firstOf(classNames or {})
end

local function fullName(o)
    if o == nil then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    if ok and type(n) == "string" then return n end
    return nil
end

local function shortName(o)
    if o == nil then return nil end
    local ok, n = pcall(function() return o:GetName() end)
    if ok and type(n) == "string" then return n end
    local ok2, f = pcall(function() return o:GetFName() end)
    if ok2 and f ~= nil then
        local ok3, s = pcall(function() return f:ToString() end)
        if ok3 and type(s) == "string" then return s end
    end
    return nil
end

local function className(o)
    local ok, c = invoke(o, "GetClass")
    if ok and c ~= nil then return shortName(c) or fullName(c) end
    return nil
end

local function open(x)
    return type(x) == "userdata" or type(x) == "table"
end

local function isArray(x)
    if not open(x) then return false end
    local ok, fn = pcall(function() return x.GetArrayNum end)
    return ok and fn ~= nil
end

local function playerController()
    -- GameplayStatics resolves the live BP_PlayerController_MainGame_C instance; the exact-class
    -- FindFirstOf lookup misses Blueprint subclasses in the live index.
    local gs = defaultObject(PATHS.gameplayStatics, { "GameplayStatics" })
    if gs then
        local ctx = firstOf(PATHS.worlds)
        if not valid(ctx) then ctx = firstOf({ "GameInstance" }) end
        if valid(ctx) then
            local ok, pc = invoke(gs, "GetPlayerController", ctx, 0)
            if ok and valid(pc) then return pc end
        end
    end
    return firstOf(PATHS.playerControllers)
end

local function worldContext()
    local w = firstOf(PATHS.worlds)
    if valid(w) then return w end
    return playerController()
end

local function gameplayStatics()
    return defaultObject(PATHS.gameplayStatics, { "GameplayStatics" })
end

local function kismetLibrary()
    return defaultObject(PATHS.kismetLibrary, { "KismetSystemLibrary" })
end

local function playerPawn()
    local pc = playerController()
    if valid(pc) then
        local p = read(pc, "Pawn")
        if not valid(p) then local ok, r = invoke(pc, "GetPawn"); if ok then p = r end end
        if not valid(p) then local ok, r = invoke(pc, "K2_GetPawn"); if ok then p = r end end
        if valid(p) then return p end
    end
    local gs, w = gameplayStatics(), worldContext()
    if gs and w then
        local ok, p = invoke(gs, "GetPlayerPawn", w, 0)
        if ok and valid(p) then return p end
    end
    return nil
end

local function warn(id, fmt, ...)
    log.modWarn(id, "[world] " .. fmt, ...)
end

local function info(id, fmt, ...)
    log.mod(id, "[world] " .. fmt, ...)
end

local function fail(id, msg) return false, msg end

local function vectorFrom(v)
    if v == nil then return nil end
    local x = read(v, "X"); if x == nil then x = read(v, "x") end
    local y = read(v, "Y"); if y == nil then y = read(v, "y") end
    local z = read(v, "Z"); if z == nil then z = read(v, "z") end
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return nil end
    return { x = x, y = y, z = z }
end

local function unwrapParam(p)
    if p == nil then return nil end
    local ok, v = pcall(function() return p:get() end)
    if not ok then return p end
    if v ~= nil and not valid(v) then
        local ok2, v2 = pcall(function() return v:get() end)
        if ok2 then v = v2 end
    end
    return v
end

local function pointIdFromValue(v)
    if type(v) == "string" then
        local id = P.pointIdFromText(v)
        if id then return id end
        -- Plain point ids are also accepted (a UFunction may pass "DoorToBar"), but do not treat
        -- unrelated script/asset names as interactions.
        if v ~= "" and v ~= "None" and #v < 80 and not v:find("[/\\%s]")
            and not v:match("^CS_") and not v:match("^DA_") and not v:match("^BP_") then
            return v
        end
        return nil
    end
    if valid(v) then
        local id = P.pointIdFromText(fullName(v) or "")
        if id then return id end
        for _, prop in ipairs(PATHS.pointIdProps) do
            local pv = read(v, prop)
            if type(pv) == "string" and pv ~= "" and pv ~= "None" then return P.pointIdFromText(pv) or pv end
            if type(pv) == "number" then return pv end
            if valid(pv) then
                local id2 = P.pointIdFromText(fullName(pv) or "")
                if id2 then return id2 end
            end
        end
    end
    return nil
end

---------------------------------------------------------------------------------------------------
-- interaction event bus
---------------------------------------------------------------------------------------------------
local function makeBus()
    local bus = { handlers = {} }

    function bus.on(name, fn, owner)
        if type(name) ~= "string" or name == "" then error("event name must be a string", 2) end
        if type(fn) ~= "function" then error("event handler must be a function", 2) end
        local list = bus.handlers[name]
        if not list then list = {}; bus.handlers[name] = list end
        list[#list + 1] = { fn = fn, owner = owner or "?" }
        return function()
            for i, h in ipairs(list) do
                if h.fn == fn then table.remove(list, i) return true end
            end
            return false
        end
    end

    -- Returns true when any handler returned false (= cancel requested).
    function bus.emit(name, ...)
        local list = bus.handlers[name]
        if not list then return false end
        local copy = { table.unpack(list) }
        local args = table.pack(...)
        local cancelled = false
        for _, h in ipairs(copy) do
            local ok, res = pcall(h.fn, table.unpack(args, 1, args.n))
            if not ok then
                log.modError(h.owner, "[world] error in '%s' handler: %s", name, tostring(res))
            elseif res == false then
                cancelled = true
            end
        end
        return cancelled
    end

    function bus.count(name)
        local list = bus.handlers[name]
        return list and #list or 0
    end

    return bus
end

local function onInteractHook(self, ...)
    local pointId = pointIdFromValue(self)
    if pointId == nil then
        for i = 1, select("#", ...) do
            pointId = pointIdFromValue(unwrapParam((select(i, ...))))
            if pointId ~= nil then break end
        end
    end
    if pointId == nil then return true end -- not an interact/search call

    local cancelled = S.bus.emit("interact", pointId)
    if cancelled then
        if not S.cancelWarned then
            S.cancelWarned = true
            log.warn("[world] interact cancel requested for %s; this runtime cannot skip a UFunction yet", tostring(pointId))
        end
        return false -- honoured by a future runtime that supports pre-hook return overrides
    end
    return true
end

local function ensureInteractHooks()
    if S.interactReady then return true end
    local register = G("RegisterHook")
    if type(register) ~= "function" then return false end
    local any = false
    for _, path in ipairs(PATHS.interactHooks) do
        if S.hookPaths[path] == nil then
            local ok = pcall(register, path, onInteractHook, nil)
            S.hookPaths[path] = ok and true or false
        end
        if S.hookPaths[path] then any = true end
    end
    S.interactReady = any
    if not any and not S.interactWarned then
        S.interactWarned = true
        log.warn("[world] no interact hook could be registered; Mod.world.on('interact') stays silent until a live probe finds the function")
    end
    return any
end

---------------------------------------------------------------------------------------------------
-- per-mod state and restore
---------------------------------------------------------------------------------------------------
local function newState(mod)
    local id = mod.id
    local st = { id = id, mod = mod, alive = ownership.aliveFn(mod), fxUndo = {}, effectUpdates = {}, visuals = {}, warned = {}, ppValues = {}, ppModifier = nil, ppModifierPcm = nil, ppCleanupDeferred = false }
    return st
end

local function warnOnce(st, key, fmt, ...)
    if st.warned[key] then return end
    st.warned[key] = true
    warn(st.id, fmt, ...)
end

local function readGlobalDilation(gs, w)
    if not gs or not w then return nil end
    local ok, v = invoke(gs, "GetGlobalTimeDilation", w)
    if ok and type(v) == "number" then return v end
    return nil
end

---------------------------------------------------------------------------------------------------
-- camera restore for post processing
---------------------------------------------------------------------------------------------------
local effectSlots = {}

local function applyEffect(st, group, key, readOriginal, setter, value, resetWithFx)
    local updates = st.effectUpdates[group] or {}
    st.effectUpdates[group] = updates
    local current = updates[key]
    if current then
        local ok, err = current(value)
        if ok ~= nil then return ok, err end
    end
    local slots = effectSlots[group] or {}
    effectSlots[group] = slots
    local undo = {}
    local active, update = true, nil
    local function restore()
        if not active then return true end
        active = false
        if updates[key] == update then updates[key] = nil end
        if next(updates) == nil then st.effectUpdates[group] = nil end
        local ok, err = ownership.drain(undo)
        if next(slots) == nil then effectSlots[group] = nil end
        return ok, err
    end
    ownership.defer(st.mod, "effect " .. tostring(key), restore)
    if resetWithFx ~= false then st.fxUndo[#st.fxUndo + 1] = { group = group, key = key, restore = restore } end
    local ok, err
    ok, err, update = ownership.patch(undo, slots, key, readOriginal, setter, value)
    updates[key] = update
    return ok, err
end

local function restoreFx(st, group, key, prefix)
    local undo = {}
    for i = #st.fxUndo, 1, -1 do
        local entry = st.fxUndo[i]
        local groupMatch = group == nil or entry.group == group
        local keyMatch = key == nil or entry.key == key
        local prefixMatch = prefix == nil
            or (type(entry.key) == "string" and entry.key:sub(1, #prefix) == prefix)
        if groupMatch and keyMatch and prefixMatch then
            table.remove(st.fxUndo, i)
            table.insert(undo, 1, entry.restore)
        end
    end
    return ownership.drain(undo)
end

local function callSetter(obj, name, ...)
    local ok, result = invoke(obj, name, ...)
    if not ok then return false, result end
    if result == false then return false, name .. " rejected the write" end
    return true
end

-- Explicit component targets only. These names/signatures are documented UE component APIs;
-- no game actor discovery or zone assumptions are made here.
local VISUAL_FIELDS = {
    light = { intensity = { prop = "Intensity", setter = "SetIntensity" } },
    fog = {
        density = { prop = "FogDensity", setter = "SetFogDensity" },
        startDistance = { prop = "StartDistance", setter = "SetStartDistance" },
    },
}

local function onGameThread(fn, onAsyncFailure)
    local run = rawget(_G, "ExecuteInGameThread")
    if type(run) ~= "function" then return fn() end
    local completed, scheduled, result, detail = false, false, nil, nil
    local ok, err = pcall(run, function()
        local called, a, b = pcall(fn)
        completed = true
        if called then result, detail = a, b else result, detail = false, tostring(a) end
        if scheduled and result == false and onAsyncFailure then onAsyncFailure(detail) end
    end)
    if not ok then return false, tostring(err) end
    if not completed then scheduled = true; return true, "scheduled on game thread" end
    return result, detail
end


local function cleanupOnGameThread(mod, label, undo)
    return onGameThread(undo, function(err) ownership.failed(mod, label, err) end)
end

local function applyVisual(st, kind, component, opts)
    if not valid(component) then return false, "target must be a valid component" end
    if type(opts) ~= "table" or next(opts) == nil then return false, "options must be a non-empty table" end
    local specs = VISUAL_FIELDS[kind]
    local prepared = {}
    for key, value in pairs(opts) do
        local spec = specs[key]
        if not spec then return false, "unknown " .. kind .. " field '" .. tostring(key) .. "'" end
        if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge or value < 0 then
            return false, kind .. "." .. key .. " must be a finite number >= 0"
        end
        local old, setter = read(component, spec.prop), read(component, spec.setter)
        if type(old) ~= "number" or setter == nil then
            return false, "target lacks readable " .. spec.prop .. " or " .. spec.setter
        end
        prepared[#prepared + 1] = { key = key, value = value, old = old, spec = spec }
    end

    local addressKey = address(component) or component
    local entry
    for _, existing in ipairs(st.visuals) do
        if existing.key == addressKey then entry = existing; break end
    end
    local owners = S.visualOwners[addressKey]
    for _, item in ipairs(prepared) do
        local owner = owners and owners[item.key]
        if owner and owner ~= st.id then
            return false, "" .. kind .. "." .. item.key .. " is already controlled by mod " .. tostring(owner)
        end
    end
    if not entry then
        entry = { key = addressKey, component = component, fields = {} }
        st.visuals[#st.visuals + 1] = entry
    end
    owners = owners or {}
    S.visualOwners[addressKey] = owners
    table.sort(prepared, function(a, b) return a.key < b.key end)
    local newlyClaimed = {}
    for _, item in ipairs(prepared) do
        local field = entry.fields[item.key]
        if not field then
            field = { original = item.old, setter = item.spec.setter }
            entry.fields[item.key] = field
            owners[item.key] = st.id
            newlyClaimed[item.key] = true
        end
    end
    for _, item in ipairs(prepared) do
        local key, field = item.key, entry.fields[item.key]
        if newlyClaimed[key] then
            ownership.defer(st.mod, kind .. "." .. key, function()
                return cleanupOnGameThread(st.mod, kind .. "." .. key, function()
                    local ok, err = true, nil
                    if valid(component) then ok, err = callSetter(component, field.setter, field.original) end
                    owners[key], entry.fields[key] = nil, nil
                    if next(owners) == nil then S.visualOwners[addressKey] = nil end
                    return ok, err
                end)
            end)
        end
    end
    for _, item in ipairs(prepared) do
        local ok, err = callSetter(component, item.spec.setter, item.value)
        if not ok then
            for i = #prepared, 1, -1 do
                local prior = prepared[i]
                local restored, detail = callSetter(component, prior.spec.setter, prior.old)
                if not restored then ownership.failed(st.mod, kind .. "." .. prior.key, detail) end
            end
            return false, item.spec.setter .. " failed: " .. tostring(err)
        end
    end
    return true
end


---------------------------------------------------------------------------------------------------
-- world API implementation
---------------------------------------------------------------------------------------------------
local function hudApply(st, visible)
    local widgets = allOf(PATHS.widgets)
    local matches = 0
    if not visible then
        if st.hud and st.hud.hidden then return true end
        local saved = {}
        for _, w in ipairs(widgets) do
            if P.isHudClassName(className(w) or "") then
                local ok, vis = invoke(w, "GetVisibility")
                if not ok or type(vis) ~= "number" then vis = read(w, "Visibility") end
                if type(vis) ~= "number" then vis = 0 end
                local setOk = invoke(w, "SetVisibility", 1)
                if not setOk then write(w, "Visibility", 1) end
                saved[#saved + 1] = { widget = w, visibility = vis }
                matches = matches + 1
            end
        end
        st.hud = { hidden = true, saved = saved }
        if matches == 0 then
            st.hud = nil
            return false, "no HUD widgets found"
        end
        return true
    end

    if not st.hud or not st.hud.hidden then return true end
    local undo = {}
    for _, saved in ipairs(st.hud.saved) do
        undo[#undo + 1] = function()
            if not valid(saved.widget) then return true end
            if callSetter(saved.widget, "SetVisibility", saved.visibility) then return true end
            return write(saved.widget, "Visibility", saved.visibility)
        end
    end
    local ok, err = ownership.drain(undo)
    if ok then st.hud = nil end
    return ok, err
end

local function activePlayerCameraManager()
    local pc = playerController()
    if valid(pc) then
        local pcm = read(pc, "PlayerCameraManager")
        if valid(pcm) then return pcm, pc end
    end
    local gs = gameplayStatics()
    local ctx = worldContext()
    if gs and valid(ctx) then
        local ok, pcm = invoke(gs, "GetPlayerCameraManager", ctx, 0)
        if ok and valid(pcm) then return pcm, pc end
    end
    return firstOf({ "PlayerCameraManager" }), pc
end

local function clearRenderModifier(st)
    local pcm = st.ppModifierPcm
    local modifier = st.ppModifier
    st.ppModifier, st.ppModifierPcm = nil, nil
    if valid(modifier) and modifier ~= nil then
        S.ppModifierByAddress[address(modifier) or modifier] = nil
        if valid(pcm) then pcall(invoke, pcm, "RemoveCameraModifier", modifier) end
    end
    return true
end

local function ensurePpHook()
    if S.ppHookReady ~= nil then return S.ppHookReady end
    local reg = G("RegisterHook")
    if type(reg) ~= "function" then S.ppHookReady = false; return false end
    local function onModifierPostProcess(self, dt, weight, settings)
        local obj = self
        if obj ~= nil and type(obj) ~= "table" and type(obj) ~= "userdata" then obj = nil end
        if obj ~= nil then
            local okGet, inner = pcall(function() return obj:get() end)
            if okGet and inner ~= nil then obj = inner end
        end
        local key = address(obj) or obj
        local st = key ~= nil and S.ppModifierByAddress[key] or nil
        if not st or not st.ppValues or next(st.ppValues) == nil then return end
        if not st.alive() then return end
        local settingsParam = settings
        local writable = settings
        if writable ~= nil and type(writable.get) == "function" then
            local ok, value = pcall(function() return writable:get() end)
            if not ok or not open(value) then return end
            writable = {}
        end
        if not open(writable) then return end
        local changed = false
        for field, value in pairs(st.ppValues) do
            local spec = FX_SPEC[field]
            if spec and value ~= false then
                if spec.kind == "color" then
                    local tint = read(writable, spec.prop)
                    if open(tint) then
                        write(tint, "R", value.R); write(tint, "G", value.G)
                        write(tint, "B", value.B); write(tint, "A", value.A)
                        write(writable, spec.prop, tint)
                    else
                        write(writable, spec.prop, { R = value.R, G = value.G, B = value.B, A = value.A })
                    end
                    write(writable, spec.override, true)
                    changed = true
                else
                    write(writable, spec.prop, value)
                    write(writable, spec.override, true)
                    changed = true
                end
            end
        end
        if not changed then return end
        -- Write only the changed fields: the full PostProcessSettings struct contains array
        -- properties (LensFlareTints) that this bridge cannot serialize, while a partial
        -- struct table updates the requested fields in place on the engine parameter block.
        if settingsParam ~= nil and type(settingsParam.set) == "function" then
            pcall(function() settingsParam:set(writable) end)
        end
        if weight ~= nil and type(weight.set) == "function" then
            pcall(function() weight:set(1.0) end)
        end
    end
    local ok = pcall(reg, PATHS.cameraModifierPostProcess, onModifierPostProcess)
    S.ppHookReady = ok and true or false
    return S.ppHookReady
end

local function ensureRenderModifier(st)
    if valid(st.ppModifier) then return st.ppModifier end
    local pcm = activePlayerCameraManager()
    if not valid(pcm) then return nil end
    local cls = defaultObject(PATHS.cameraModifierClass, { "CameraModifier" })
    if not valid(cls) then return nil end
    ensurePpHook()
    local ok, modifier = invoke(pcm, "AddNewCameraModifier", cls)
    if not ok or not valid(modifier) then return nil end
    st.ppModifier, st.ppModifierPcm = modifier, pcm
    S.ppModifierByAddress[address(modifier) or modifier] = st
    if not st.ppCleanupDeferred then
        st.ppCleanupDeferred = true
        ownership.defer(st.mod, "fx camera modifier", function()
            return clearRenderModifier(st)
        end)
    end
    return modifier
end

local PP_TARGETS_TTL = 2.0

local function postProcessTargets(st)
    local now = os.clock()
    local world = worldContext()
    local cached = st and st.ppTargetsCache or nil
    if cached and cached.world == world and (now - cached.at) < PP_TARGETS_TTL and #cached.targets > 0 then
        local allValid = true
        for _, target in ipairs(cached.targets) do
            if not valid(target.obj) then
                allValid = false
                break
            end
        end
        if allValid then return cached.targets end
    end
    local targets = {}
    local cameras = allOf(PATHS.cameras)
    local active = {}
    for _, cam in ipairs(cameras) do
        local ok, isActive = invoke(cam, "IsActive")
        if not ok then isActive = read(cam, "bIsActive") end
        if isActive == true then active[#active + 1] = cam end
    end
    if #active == 0 and #cameras > 0 then active[1] = cameras[1] end
    for _, cam in ipairs(active) do
        targets[#targets + 1] = { obj = cam, settingsProp = "PostProcessSettings", weightProp = "PostProcessBlendWeight" }
    end
    for _, vol in ipairs(allOf(PATHS.postProcessVolumes)) do
        if read(vol, "bUnbound") == true and read(vol, "bEnabled") == true then
            targets[#targets + 1] = {
                obj = vol,
                settingsProp = "Settings",
                weightProp = "BlendWeight",
                priorityProp = "Priority",
            }
        end
    end
    if st then
        if #targets > 0 then
            st.ppTargetsCache = { at = now, world = world, targets = targets }
        else
            st.ppTargetsCache = nil
        end
    end
    return targets
end

local function applyPostProcess(st, opts)
    local targets = postProcessTargets(st)
    if #targets == 0 then return false, "no camera component found" end

    local actions, seenSettings = {}, false
    local keys = {}
    for key in pairs(opts) do keys[#keys + 1] = key end
    table.sort(keys)
    local anySet = false
    for _, key in ipairs(keys) do
        if opts[key] ~= false then anySet = true; break end
    end
    for _, target in ipairs(targets) do
        local obj, settingsProp, weightProp = target.obj, target.settingsProp, target.weightProp
        local ps = read(obj, settingsProp)
        if open(ps) then
            seenSettings = true
            local group = address(obj) or obj
            if anySet then
                local bw = read(obj, weightProp)
                if type(bw) == "number" and bw < 1 then
                    actions[#actions + 1] = function()
                        return applyEffect(st, group, "postProcessBlendWeight",
                            function() return bw end,
                            function(v) return not valid(obj) or write(obj, weightProp, v) end,
                            1.0)
                    end
                end
                if target.priorityProp then
                    local pr = read(obj, target.priorityProp)
                    if type(pr) == "number" and pr < 100 then
                        actions[#actions + 1] = function()
                            return applyEffect(st, group, "postProcessPriority",
                                function() return pr end,
                                function(v) return not valid(obj) or write(obj, target.priorityProp, v) end,
                                100.0)
                        end
                    end
                end
            end
            for _, key in ipairs(keys) do
                local spec, value = FX_SPEC[key], opts[key]
                actions[#actions + 1] = function()
                    if value == false then
                        local ok, err = restoreFx(st, group, key)
                        if not ok then ownership.failed(st.mod, "effect " .. key, err) end
                        local updates = st.effectUpdates[group]
                        if updates and (updates.postProcessBlendWeight or updates.postProcessPriority) then
                            local other = false
                            for k in pairs(updates) do
                                if k ~= "postProcessBlendWeight" and k ~= "postProcessPriority" then other = true; break end
                            end
                            if not other then
                                if updates.postProcessBlendWeight then restoreFx(st, group, "postProcessBlendWeight") end
                                if updates.postProcessPriority then restoreFx(st, group, "postProcessPriority") end
                            end
                        end
                        return ok, err
                    end
                    local function set(pair)
                        if not valid(obj) then return true end
                        local current = read(obj, settingsProp)
                        if not open(current) then return false, settingsProp .. " is unavailable" end
                        -- Undo attempts both fields even if either setter fails.
                        return ownership.drain({
                            function() return write(current, spec.prop, pair[2]) end,
                            function() return write(current, spec.override, pair[1]) end,
                        })
                    end
                    local original = { read(ps, spec.override), read(ps, spec.prop) }
                    if spec.kind == "color" then original[2] = P.snapshotColor(original[2]) end
                    if original[1] == nil or original[2] == nil then return false, key .. " original value is unavailable" end
                    return applyEffect(st, group, key, function() return original end, set, { true, value })
                end
            end
        end
    end
    if not seenSettings then return false, "could not write PostProcessSettings" end
    local errors = {}
    for _, action in ipairs(actions) do
        local ok, err = ownership.run(action)
        if not ok then errors[#errors + 1] = err end
    end
    if #errors > 0 then return false, table.concat(errors, "; ") end
    for key, value in pairs(opts) do
        if FX_SPEC[key] then
            st.ppValues[key] = (value == false) and nil or value
        end
    end
    if next(st.ppValues) ~= nil then
        ensureRenderModifier(st)
    end
    return true
end

local function drunkBlendableArray(actor)
    local post = read(actor, "PostProcess")
    local settings = post and read(post, "Settings")
    local wb = settings and read(settings, "WeightedBlendables")
    local arr = wb and (read(wb, "Array") or wb)
    if isArray(arr) then return post, arr end
    return post, nil
end

-- The live game drives drunk distortion through BP_DrunkEffectPostProcess_C: its PostProcessComponent
-- holds one WeightedBlendable pointing at MI_PostProcess_Drunk_00..04 and its own ChobiSetDrunkLevel
-- selects the level material (MI_PostProcess_Drunk_0N) at weight 1. Rewriting the weight or scalar
-- names guessed from the old code disabled the effect instead of changing its level.
local function drunkActorSnapshot(actor)
    local post, arr = drunkBlendableArray(actor)
    local level
    if arr then
        local okLen, n = invoke(arr, "GetArrayNum")
        n = okLen and tonumber(n) or 0
        for i = 1, n do
            local entry = arr[i]
            local material = open(entry) and read(entry, "Object")
            local name = fullName(material) or ""
            local idx = name:match("PostProcess_Drunk_(%d+)")
            if idx ~= nil then level = tonumber(idx) end
        end
    end
    if level == nil then
        for _, prop in ipairs(PATHS.drunkLevelProps) do
            local v = read(actor, prop)
            if type(v) == "number" then level = v; break end
        end
    end
    local enabled
    if valid(post) then
        local b = read(post, "bEnabled")
        if type(b) == "boolean" then enabled = b end
    end
    return post, level, enabled
end

local function setDrunkEnabled(actor, post, enabled)
    if invoke(actor, "ChobiSetDrunkEnabled", enabled) then return true end
    if valid(post) then return write(post, "bEnabled", enabled) end
    return false, "no drunk enable target"
end

local function setDrunkLevel(actor, level)
    if invoke(actor, "ChobiSetDrunkLevel", level) then return true end
    if not valid(actor) then return true end
    for _, prop in ipairs(PATHS.drunkLevelProps) do
        if type(read(actor, prop)) == "number" then return write(actor, prop, level) end
    end
    return false, "drunk actor has no level setter"
end

local function applyDrunk(st, level)
    local count = 0
    for _, actor in ipairs(allOf(PATHS.drunkActors)) do
        local post, originalLevel, originalEnabled = drunkActorSnapshot(actor)
        if originalLevel ~= nil then
            local group = address(actor) or actor
            local okLevel = applyEffect(st, group, "drunk:level",
                function() return originalLevel end,
                function(v) return setDrunkLevel(actor, v) end, level)
            if okLevel then count = count + 1 end
        end
        if originalEnabled ~= nil then
            local group = address(actor) or actor
            local okEnabled = applyEffect(st, group, "drunk:enabled",
                function() return originalEnabled end,
                function(v) return setDrunkEnabled(actor, post, v) end, true)
            if okEnabled then count = count + 1 end
        end
    end
    return count
end

local function applyDrunkMaterial(mat, level, st, count)
    if not valid(mat) then return count end
    for _, param in ipairs(PATHS.drunkScalarParams) do
        local ok, old = invoke(mat, "K2_GetScalarParameterValue", param)
        if not ok or type(old) ~= "number" then
            ok, old = invoke(mat, "GetScalarParameterValue", param)
        end
        if ok and type(old) == "number" then
            local setOk = applyEffect(st, address(mat) or mat, "drunk:param:" .. param, function() return old end, function(v)
                if not valid(mat) then return true end
                if callSetter(mat, "SetScalarParameterValue", param, v) then return true end
                return false, "material has no scalar parameter setter"
            end, level)
            if setOk then count = count + 1 end
            return count
        end
    end
    return count
end

local function applyDrunkFallback(st, level)
    local count = 0
    for _, className in ipairs(PATHS.drunkMaterialClasses) do
        for _, mat in ipairs(allOf({ className })) do
            local name = fullName(mat) or ""
            if name:find(PATHS.drunkMaterialToken, 1, true) then
                count = applyDrunkMaterial(mat, level, st, count)
            end
        end
    end
    return count
end

local function playerCameraManager()
    local pc = playerController()
    local pcm = read(pc, "PlayerCameraManager")
    if valid(pcm) then return pcm end
    local gs, ctx = gameplayStatics(), worldContext()
    if gs and valid(ctx) then
        local ok, v = invoke(gs, "GetPlayerCameraManager", ctx, 0)
        if ok and valid(v) then return v end
    end
    return firstOf({ "PlayerCameraManager" })
end

-- GetViewportSize has two CPF_OutParm ints.  A missing, throwing, malformed,
-- nonfinite or non-positive viewport has no usable projection target; fail soft
-- instead of handing callers meaningless bounds or calling native projection.
local function viewportDimensions(pc)
    local gotGetter, viewport = pcall(function() return pc.GetViewportSize end)
    if not gotGetter then
        return nil, "viewport lookup failed (GetViewportSize): " .. tostring(viewport)
    end
    if type(viewport) ~= "function" then
        return nil, "viewport size unavailable (GetViewportSize)"
    end
    local vok, vret, sx, sy = pcall(viewport, pc, 0, 0)
    if not vok then
        return nil, "viewport size failed (GetViewportSize): " .. tostring(vret)
    end
    if not finiteNumber(sx) or not finiteNumber(sy) then
        return nil, "GetViewportSize returned an invalid viewport"
    end
    if sx <= 0 or sy <= 0 then
        return nil, "no active viewport"
    end
    return sx, sy
end

-- Project one world-space point through the live PlayerController.  The native
-- UFunction returns a bool and writes its Vector2D ScreenLocation through a
-- CPF_OutParm; the Lua binding appends out parameters after the return value.
-- `onScreen` stays the native bool; `inViewport` additionally requires native
-- success and a point inside the active viewport's half-open pixel rectangle.
-- Neither field says anything about occlusion.
function M.projectWorldPoint(pc, x, y, z)
    local px, py, pz = tonumber(x), tonumber(y), tonumber(z)
    if not finiteNumber(px) or not finiteNumber(py) or not finiteNumber(pz) then
        return nil, "projectToScreen needs three finite numbers"
    end
    if not valid(pc) then return nil, "no player controller" end

    local width, heightOrErr = viewportDimensions(pc)
    if not width then return nil, heightOrErr end
    local height = heightOrErr

    local gotFn, fn = pcall(function() return pc.ProjectWorldLocationToScreen end)
    if not gotFn then
        return nil, "projection lookup failed (ProjectWorldLocationToScreen): " .. tostring(fn)
    end
    if type(fn) ~= "function" then return nil, "ProjectWorldLocationToScreen unavailable" end
    local called, ret, screen = pcall(fn, pc, { X = px, Y = py, Z = pz }, { X = 0, Y = 0 }, false)
    if not called then return nil, "ProjectWorldLocationToScreen failed: " .. tostring(ret) end
    if type(ret) ~= "boolean" then
        return nil, "ProjectWorldLocationToScreen returned an invalid result"
    end
    if screen == nil then return nil, "ProjectWorldLocationToScreen returned no screen position" end
    local vx, vy = read(screen, "X"), read(screen, "Y")
    if not finiteNumber(vx) or not finiteNumber(vy) then
        return nil, "ProjectWorldLocationToScreen returned an invalid screen position"
    end
    local onScreen = ret == true
    local inViewport = onScreen and vx >= 0 and vx < width and vy >= 0 and vy < height
    return { x = vx, y = vy, onScreen = onScreen, inViewport = inViewport }
end

-- LoadClass resolves the game's cooked camera-shake Blueprint (or the engine legacy class as a
-- last resort). It is only called when the mod first uses Mod.fx.cameraShake.
local function loadShakeClass()
    local load = G("LoadClass")
    if type(load) ~= "function" then return nil end
    for _, path in ipairs(SHAKE_CLASS_PATHS) do
        local ok, cls = pcall(load, path)
        if ok and cls ~= nil then return cls end
    end
    return nil
end

-- Camera shakes come in two engine shapes. This game ships Gameplay Cameras `CameraShakeAsset`
-- objects, played through `PlayerCameraManager:StartCameraShakeAsset`, which returns a small
-- `CameraShakeInstanceID` struct. Other titles ship `UCameraShakeBase` classes, played through
-- `StartCameraShake`, which returns the created instance. Both are supported (asset first), and
-- both are stopped through the matching API so gameplay shakes of other kinds keep playing.
local ROTATION_ZERO = { Pitch = 0, Yaw = 0, Roll = 0 }

local function shakeAsset()
    local load, find = G("LoadAsset"), G("StaticFindObject")
    for _, path in ipairs(SHAKE_ASSET_PATHS) do
        local asset
        if type(load) == "function" then
            local ok, value = pcall(load, path)
            if ok then asset = value end
        end
        if not valid(asset) and type(find) == "function" then
            local ok, value = pcall(find, path)
            if ok then asset = value end
        end
        if valid(asset) and className(asset) == "CameraShakeAsset" then return asset end
    end
    for _, asset in ipairs(allOf({ "CameraShakeAsset" })) do
        if valid(asset) then return asset end
    end
    return nil
end

local function shakeIdValue(id)
    local value = read(id, "Value")
    if type(value) ~= "number" and value ~= nil then
        local ok, unwrapped = pcall(function() return value:get() end)
        if ok and type(unwrapped) == "number" then value = unwrapped end
    end
    return type(value) == "number" and value or nil
end

-- Returns true only when the engine itself says the asset shake is playing, so a recorded active
-- state always means a real, visible shake rather than an accepted-but-ignored call.
local function shakeAssetPlaying(pcm, id)
    local ok, playing = invoke(pcm, "IsCameraShakeAssetPlaying", id)
    return ok and playing == true
end

-- Stops exactly the shake this mod started; gameplay shakes keep playing.
local function stopCameraShake(st, immediate)
    st.cameraShakeGen = (st.cameraShakeGen or 0) + 1
    local state = st.cameraShake
    if not state then return true, "no active camera shake" end
    st.cameraShake = nil
    if not valid(state.pcm) then return true, "no active camera shake" end
    if state.kind ~= "asset" and state.handle == nil and state.class == nil then
        return true, "no active camera shake"
    end
    return onGameThread(function()
        if not valid(state.pcm) then return true, "no active camera shake" end
        if state.kind == "asset" then
            local ok, err = invoke(state.pcm, "StopCameraShakeAsset", state.id, immediate ~= false)
            if not ok then return false, err end
            if shakeAssetPlaying(state.pcm, state.id) then
                return false, "camera shake asset is still playing"
            end
            return true, "stopped camera shake asset"
        end
        if state.handle ~= nil then
            local ok, err = invoke(state.pcm, "StopCameraShake", state.handle, immediate ~= false)
            if not ok then return false, err end
            return true, "stopped"
        end
        local ok, err = invoke(state.pcm, "StopAllInstancesOfCameraShake", state.class, immediate ~= false)
        if not ok then return false, err end
        return true, "stopped class instances"
    end, function(err) ownership.failed(st.mod, "effect cameraShake", err) end)
end

-- One automatic cleanup per mod: any shake that is still owned when the mod is disabled or reloaded is
-- stopped through the same path as fx.cameraShake(false).
local function ensureShakeUndo(st)
    if st.cameraShakeUndo then return end
    st.cameraShakeUndo = true
    ownership.defer(st.mod, "effect cameraShake", function()
        return stopCameraShake(st, true)
    end)
end

local function applyCameraShake(st, scale)
    if scale == false then return stopCameraShake(st) end
    local gen = (st.cameraShakeGen or 0) + 1
    st.cameraShakeGen = gen
    -- StartCameraShake/StopCameraShake are UObject calls on the game thread; calling them from a
    -- non-game-thread Lua callback (such as a title/UI hook) crashes the process.
    return onGameThread(function()
        if st.cameraShakeGen ~= gen then return true, "cancelled" end
        if not st.alive() then return false, "mod is disabled" end
        local pcm = playerCameraManager()
        if not valid(pcm) then return false, "no player camera manager" end
        ensureShakeUndo(st)
        -- Replacing a shake: drop the previous one first so two never stack.
        if st.cameraShake then
            local previous = st.cameraShake
            st.cameraShake = nil
            if valid(previous.pcm) then
                if previous.kind == "asset" then
                    invoke(previous.pcm, "StopCameraShakeAsset", previous.id, true)
                elseif previous.handle ~= nil then
                    invoke(previous.pcm, "StopCameraShake", previous.handle, true)
                elseif previous.class ~= nil then
                    invoke(previous.pcm, "StopAllInstancesOfCameraShake", previous.class, true)
                end
            end
        end

        -- 1. Gameplay Cameras asset shake (this game).
        if not st.cameraShakeAssetTried then
            st.cameraShakeAssetTried = true
            st.cameraShakeAsset = shakeAsset()
        end
        local asset = st.cameraShakeAsset
        if valid(asset) then
            local ok, id = invoke(pcm, "StartCameraShakeAsset", asset, scale, 0, ROTATION_ZERO)
            if ok then
                local state = { kind = "asset", pcm = pcm, asset = asset, id = id,
                    value = shakeIdValue(id), verified = false }
                if shakeAssetPlaying(pcm, id) then
                    state.verified = true
                else
                    -- The shake may not be evaluated on the frame it was queued, so give it one
                    -- more game-thread tick before calling it a no-op.
                    onGameThread(function()
                        if st.cameraShakeGen ~= gen or st.cameraShake ~= state then return true end
                        state.verified = shakeAssetPlaying(state.pcm, state.id)
                        if not state.verified then
                            log.modWarn(st.mod.id,
                                "[fx] camera shake asset is not playing (id=%s)",
                                tostring(state.value))
                        end
                        return true
                    end)
                end
                st.cameraShake = state
                return true
            end
            log.modWarn(st.mod.id, "[fx] StartCameraShakeAsset failed: %s", tostring(id))
        end

        -- 2. Legacy UCameraShakeBase class (engine games and other titles).
        if st.cameraShakeClass == nil then st.cameraShakeClass = loadShakeClass() end
        local cls = st.cameraShakeClass
        if cls ~= nil then
            local ok, handle = invoke(pcm, "StartCameraShake", cls, scale, 0, ROTATION_ZERO)
            if ok and handle ~= nil then
                st.cameraShake = { kind = "instance", pcm = pcm, class = cls, handle = handle }
                return true
            end
            -- The call was accepted but exposed no instance: fall back to a class-based stop so
            -- the shake can never leak.
            if ok then
                log.modWarn(st.mod.id,
                    "[fx] StartCameraShake(%s) accepted but returned no instance", tostring(shortName(cls)))
                st.cameraShake = { kind = "class", pcm = pcm, class = cls }
                return true, "started without an instance handle"
            end
            return false, tostring(handle)
        end
        return false, "no camera shake asset or class found"
    end, function(err) ownership.failed(st.mod, "effect cameraShake", err) end)
end

local function executeConsole(cmd)
    local w = worldContext()
    local pc = playerController()
    local ctx = w or pc
    if ctx == nil then return false, "no world context" end
    local ksl = kismetLibrary()
    if not ksl then return false, "KismetSystemLibrary unavailable" end
    local ok, err = invoke(ksl, "ExecuteConsoleCommand", ctx, cmd, pc)
    if not ok then return false, err end
    return true
end

local function freeCamKeyDown(pc, keyName)
    local fn = G("FName")
    local down = pc and read(pc, "IsInputKeyDown")
    if type(down) ~= "function" or type(fn) ~= "function" then return false end
    local ok, res = pcall(function() return pc:IsInputKeyDown({ KeyName = fn(keyName) }) end)
    return ok and res == true
end

local function destroyFreeCamActor(actor)
    if not valid(actor) then return true end
    local ok = pcall(function() return actor:K2_DestroyActor() end)
    if ok then return true end
    return false
end

local function spawnFreeCamActor(loc, rot, fov)
    local gs = gameplayStatics()
    local world = worldContext()
    local find = G("StaticFindObject")
    local cls
    if type(find) == "function" then
        local ok, value = pcall(find, PATHS.cameraActorClass)
        if ok and valid(value) then cls = value end
    end
    if not (gs and valid(world) and valid(cls)) then return nil, "CameraActor class or world unavailable" end
    local d = math.pi / 360
    local sp, cp = math.sin((rot.pitch or 0) * d), math.cos((rot.pitch or 0) * d)
    local sy, cy = math.sin((rot.yaw or 0) * d), math.cos((rot.yaw or 0) * d)
    local sr, cr = math.sin((rot.roll or 0) * d), math.cos((rot.roll or 0) * d)
    local crcp, srsp = cr * cp, sr * sp
    local xf = {
        Translation = { X = loc.x, Y = loc.y, Z = loc.z },
        Rotation = {
            X = cr * sp * sy - sr * cp * cy,
            Y = -cr * sp * cy - sr * cp * sy,
            Z = crcp * sy - srsp * cy,
            W = crcp * cy + srsp * sy,
        },
        Scale3D = { X = 1, Y = 1, Z = 1 },
    }
    local ok, actor = invoke(gs, "BeginDeferredActorSpawnFromClass", world, cls, xf, 1, nil, 0)
    if not ok or not valid(actor) then return nil, "BeginDeferredActorSpawnFromClass failed: " .. tostring(actor) end
    local fok, finished = invoke(gs, "FinishSpawningActor", actor, xf, 0)
    if not fok or not valid(finished) then
        pcall(destroyFreeCamActor, actor)
        return nil, "FinishSpawningActor failed: " .. tostring(finished)
    end
    pcall(invoke, finished, "K2_SetActorRotation",
        { Pitch = rot.pitch or 0, Yaw = rot.yaw or 0, Roll = rot.roll or 0 }, true)
    local cam = read(finished, "CameraComponent")
    if valid(cam) and type(fov) == "number" and fov > 0 then
        if not invoke(cam, "SetFieldOfView", fov) then write(cam, "FieldOfView", fov) end
    end
    return finished
end

local function scheduleFreeCamTick(st, generation)
    local sched = G("ExecuteWithDelay")
    if type(sched) ~= "function" then return end
    sched(50, function()
        local fc = st.freeCam
        if not fc or not fc.active or fc.gen ~= generation or fc.inTick then return end
        fc.inTick = true
        local pc, actor = fc.controller, fc.cameraActor
        if not valid(actor) or not valid(pc) then fc.inTick = false; return end
        local now = os.clock()
        local dt = now - (fc.lastClock or now)
        fc.lastClock = now
        if dt < 0 then dt = 0 end
        if dt > 0.2 then dt = 0.2 end
        local okL, locObj = invoke(actor, "K2_GetActorLocation")
        local okR, rotObj = invoke(actor, "K2_GetActorRotation")
        local loc, rot = nil, nil
        if okL and locObj ~= nil then
            loc = vectorFrom(locObj)
        end
        if okR and rotObj ~= nil then
            local p, y, r = read(rotObj, "Pitch"), read(rotObj, "Yaw")
            if type(p) == "number" and type(y) == "number" then
                rot = { pitch = p, yaw = y, roll = type(r) == "number" and r or 0 }
            end
        end
        if loc and rot then
            local yaw = math.rad(rot.yaw)
            local pitch = math.rad(rot.pitch)
            local speed = 700
            if freeCamKeyDown(pc, "LeftShift") then speed = speed * 3 end
            local fwd = (freeCamKeyDown(pc, "W") and 1 or 0) - (freeCamKeyDown(pc, "S") and 1 or 0)
            local strafe = (freeCamKeyDown(pc, "D") and 1 or 0) - (freeCamKeyDown(pc, "A") and 1 or 0)
            local vertical = (freeCamKeyDown(pc, "SpaceBar") and 1 or 0) - (freeCamKeyDown(pc, "LeftControl") and 1 or 0)
            local dx = math.cos(pitch) * math.cos(yaw) * fwd + (-math.sin(yaw)) * strafe
            local dy = math.cos(pitch) * math.sin(yaw) * fwd + (math.cos(yaw)) * strafe
            local dz = math.sin(pitch) * fwd + vertical
            local turn = (freeCamKeyDown(pc, "Right") and 1 or 0) - (freeCamKeyDown(pc, "Left") and 1 or 0)
            local look = (freeCamKeyDown(pc, "Up") and 1 or 0) - (freeCamKeyDown(pc, "Down") and 1 or 0)
            local moved = false
            if dx ~= 0 or dy ~= 0 or dz ~= 0 then
                local nx = loc.x + dx * speed * dt
                local ny = loc.y + dy * speed * dt
                local nz = loc.z + dz * speed * dt
                invoke(actor, "K2_SetActorLocation", { X = nx, Y = ny, Z = nz }, false, {}, true)
                moved = true
            end
            if turn ~= 0 or look ~= 0 then
                local nyaw = rot.yaw + turn * 90 * dt
                local npitch = math.max(-89, math.min(89, rot.pitch + look * 90 * dt))
                invoke(actor, "K2_SetActorRotation", { Pitch = npitch, Yaw = nyaw, Roll = 0 }, true)
                moved = true
            end
            if moved then fc.wasMoved = true end
        end
        if fc.active and fc.gen == generation then scheduleFreeCamTick(st, generation) end
        fc.inTick = false
    end)
end

local function freeCamera(st, on)
    if on then
        local pc = playerController()
        if not valid(pc) then return false, "no player controller" end
        if st.freeCam and st.freeCam.active then return true end
        local pawn = playerPawn() or read(pc, "Pawn")
        local gc = valid(pawn) and read(pawn, "GameplayCamera") or nil
        local pcm = activePlayerCameraManager()
        local loc, rot, fov
        if valid(pcm) then
            local okL, L = invoke(pcm, "GetCameraLocation")
            if okL and L ~= nil then loc = vectorFrom(L) end
            local okR, R = invoke(pcm, "GetCameraRotation")
            if okR and R ~= nil then
                local p, y, r = read(R, "Pitch"), read(R, "Yaw"), read(R, "Roll")
                if type(p) == "number" and type(y) == "number" then
                    rot = { pitch = p, yaw = y, roll = type(r) == "number" and r or 0 }
                end
            end
            local okF, F = invoke(pcm, "GetFOVAngle")
            if okF and type(F) == "number" then fov = F end
        end
        if not loc and valid(pawn) then
            local okL, L = invoke(pawn, "K2_GetActorLocation")
            if okL and L ~= nil then loc = vectorFrom(L) end
        end
        if not loc then loc = { x = 0, y = 0, z = 0 } end
        rot = rot or { pitch = 0, yaw = 0, roll = 0 }
        local actor, spawnErr = spawnFreeCamActor(loc, rot, fov)
        if not valid(actor) then return false, spawnErr end
        if valid(gc) then pcall(invoke, gc, "DeactivateCamera", true) end
        local okV = invoke(pc, "SetViewTargetWithBlend", actor, 0, 0, 0, false)
        if not okV then
            pcall(destroyFreeCamActor, actor)
            if valid(gc) then pcall(invoke, gc, "ActivateCameraForPlayerController", pc, true) end
            return false, "view target override failed"
        end
        pcall(invoke, pc, "SetIgnoreMoveInput", true)
        pcall(invoke, pc, "SetIgnoreLookInput", true)
        local generation = (st.freeCamGen or 0) + 1
        st.freeCamGen = generation
        st.freeCam = { active = true, controller = pc, original = pawn, gameplayCamera = gc,
            cameraActor = actor, gen = generation, lastClock = os.clock() }
        scheduleFreeCamTick(st, generation)
        return true
    end

    local fc = st.freeCam
    if not fc then return true end
    fc.active = false
    st.freeCamGen = (st.freeCamGen or 0) + 1
    local pc = fc.controller
    local err
    if valid(pc) then
        local ok1, e1 = invoke(pc, "SetViewTargetWithBlend", fc.original, 0, 0, 0, false)
        if not ok1 then err = e1 end
        if valid(fc.gameplayCamera) then
            local ok2, e2 = invoke(fc.gameplayCamera, "ActivateCameraForPlayerController", pc, true)
            if not ok2 and not err then err = e2 end
        end
        pcall(invoke, pc, "SetIgnoreMoveInput", false)
        pcall(invoke, pc, "SetIgnoreLookInput", false)
    else
        err = "player controller is unavailable"
    end
    if valid(fc.cameraActor) then pcall(destroyFreeCamActor, fc.cameraActor) end
    st.freeCam = nil
    if err then return false, err end
    return true
end

local currentLevelName

local function zoneNow(isPoll)
    local names = {}

    -- Prefer a live "current interact point" property if the subsystem exposes one.
    -- Negative-cache absent properties per class so we never re-probe missing fields each tick.
    for _, class in ipairs(PATHS.zoneObjects) do
        local o = firstOf({ class })
        if valid(o) then
            local missing = S.missingZoneProps[class]
            if not missing then missing = {}; S.missingZoneProps[class] = missing end
            for _, prop in ipairs(PATHS.zoneProps) do
                if not missing[prop] then
                    local v = read(o, prop)
                    if v == nil then
                        missing[prop] = true
                    elseif type(v) == "string" then
                        names[#names + 1] = v
                    elseif valid(v) then
                        names[#names + 1] = fullName(v) or ""
                    end
                end
            end
        end
    end

    local w = worldContext()
    if valid(w) then
        local n = fullName(w) or ""
        if n ~= "" then names[#names + 1] = n end
    end
    local level = currentLevelName(isPoll)
    if type(level) == "string" and level ~= "" then names[#names + 1] = level end

    local found = P.zoneFromStrings(names)
    if found ~= "unknown" then return found end

    -- Poll ticks must never fall back to expensive FindAllOf("Actor") scans.
    if isPoll then return "unknown" end

    -- Fallback: loaded interact-point actors/props in the current area.
    local actors = allOf(PATHS.zoneActorClasses)
    if #actors == 0 then
        local everything = allOf({ "Actor" })
        for i = 1, math.min(#everything, 2000) do
            local n = fullName(everything[i]) or ""
            if n:find("InteractPoint", 1, true) then actors[#actors + 1] = everything[i] end
        end
    end
    for _, a in ipairs(actors) do
        local id = pointIdFromValue(a)
        local z = P.zoneFromText(type(id) == "string" and id or (fullName(a) or ""))
        if z then return z end
    end
    return "unknown"
end

currentLevelName = function(useCache)
    local w = worldContext()
    if useCache and valid(w) and S.cachedWorld == w and S.cachedLevelName ~= nil then
        return S.cachedLevelName
    end
    local gs = gameplayStatics()
    if gs and w then
        local ok, level = invoke(gs, "GetCurrentLevelName", w, true)
        if ok and type(level) == "string" and level ~= "" then
            S.cachedWorld = w
            S.cachedLevelName = level
            return level
        end
    end
    if valid(w) then
        local n = fullName(w) or ""
        local short = n:match("([^./:]+)$")
        if short and short ~= "" then
            S.cachedWorld = w
            S.cachedLevelName = short
            return short
        end
    end
    return nil
end

local function emitRoomChange(source, explicitRoom)
    if not S.bus then return end
    local isPoll = source == "poll"
    if isPoll and S.battleActive and S.lastRoom == "battle" then return end
    local level = currentLevelName(isPoll)
    if level == "Boot" then return end
    local zone = (explicitRoom and S.battleActive) and "unknown" or zoneNow(isPoll)
    local room
    if S.battleActive then
        room = "battle"
    else
        room = explicitRoom
        if type(room) ~= "string" or room == "" then
            room = (zone ~= "unknown" and zone) or level or "unknown"
        end
    end
    if room == "unknown" then return end
    if S.lastRoom == room then return end
    local prev = S.lastRoom
    S.lastRoom = room
    local info = {
        room = room,
        zone = zone,
        level = level,
        previous = prev,
        source = source or "poll",
    }
    S.bus.emit("enterRoom", room, info)
end

local function ensureRoomHooks()
    local any = false
    local register = G("RegisterHook")
    if type(register) == "function" then
        for _, spec in ipairs(PATHS.roomHooks) do
            if S.hookPaths[spec.path] == nil then
                local ok = pcall(register, spec.path, function(self)
                    local explicit = spec.room
                    if spec.room == "battle" or spec.source == "mainGame" or spec.source == "battleStart" then
                        S.battleActive = true
                    elseif spec.source == "searchMode" or spec.source == "searchResume"
                        or spec.source == "searchWidget" or spec.source == "famRoom" then
                        S.battleActive = false
                    end
                    if not explicit and spec.source == "subLevel" then
                        local lv = read(self and self.get and self:get() or self, "Level")
                        if lv ~= nil then explicit = P.zoneFromText(tostring(lv)) end
                    end

                    emitRoomChange(spec.source, explicit)
                end)
                S.hookPaths[spec.path] = ok and true or false
            end
            if S.hookPaths[spec.path] then any = true end
        end
    end
    local notify = G("NotifyOnNewObject")
    if type(notify) == "function" and not S.roomWorldNotify then
        S.roomWorldNotify = true
        pcall(notify, "/Script/Engine.World", function()
            emitRoomChange("world")
        end)
        pcall(notify, "/Game/Bacchus/Art/UI/SeachMode/WB_SearchMode.WB_SearchMode_C", function()
            emitRoomChange("searchWidget")
        end)
    end
    if not S.roomPolling and type(G("ExecuteWithDelay")) == "function" then
        S.roomPolling = true
        local pollMs = (any or S.roomWorldNotify) and 2000 or 500
        local inTick = false
        local function tick()
            if inTick then return end
            if not S.bus or S.bus.count("enterRoom") == 0 then
                S.roomPolling = false
                return
            end
            inTick = true
            pcall(emitRoomChange, "poll")
            local sched = G("ExecuteWithDelay")
            if type(sched) == "function" then
                sched(pollMs, tick)
            else
                S.roomPolling = false
            end
            inTick = false
        end
        G("ExecuteWithDelay")(pollMs, tick)
    end
    S.roomReady = any or S.roomWorldNotify or S.roomPolling
    return S.roomReady
end

local function interactRange2(entry, pos)
    if not pos then return nil end
    local dx = (pos.x or 0) - (entry.location.x or 0)
    local dy = (pos.y or 0) - (entry.location.y or 0)
    local dz = (pos.z or 0) - (entry.location.z or 0)
    return dx * dx + dy * dy + dz * dz
end

local function hideInteractPrompt(entry)
    local h = entry and entry.promptHandle
    if entry then entry.promptHandle = nil end
    if h ~= nil then
        if type(h.close) == "function" then pcall(h.close, h) end
        if type(h.hide) == "function" then pcall(h.hide, h) end
    end
end

local function nearestPromptEntry(includeZone)
    local pawn = playerPawn()
    if not valid(pawn) then return nil end
    local okL, loc = invoke(pawn, "K2_GetActorLocation")
    local pos = okL and vectorFrom(loc) or nil
    if not pos then return nil end
    local currentZone
    if includeZone then currentZone = zoneNow() end
    local best, bestDist
    for _, entry in pairs(S.interactables or {}) do
        if not entry.removed and entry.enabled and entry.alive and entry.alive() then
            local zoneOk = true
            if entry.room ~= nil or entry.zone ~= nil then
                if currentZone == nil then currentZone = zoneNow() end
                if entry.room ~= nil and entry.room ~= currentZone then zoneOk = false end
                if entry.zone ~= nil and entry.zone ~= currentZone then zoneOk = false end
            end
            if zoneOk then
                local dist = interactRange2(entry, pos)
                if dist and dist <= entry.radius * entry.radius then
                    if not bestDist or dist < bestDist then best, bestDist = entry, dist end
                end
            end
        end
    end
    return best
end

local function updateInteractPrompts()
    local best = nearestPromptEntry(true)
    for _, entry in pairs(S.interactables or {}) do
        if entry ~= best then hideInteractPrompt(entry) end
    end
    if best and best.promptHandle == nil then
        local ui = best.Mod and best.Mod.ui
        if type(ui) == "table" and type(ui.banner) == "function" then
            local label = best.label ~= "" and best.label or best.id
            local ok, h = pcall(ui.banner, {
                title = tostring(label),
                text = "Press Interact",
                seconds = 3600,
                zOrder = 9996,
            })
            if ok and h then best.promptHandle = h end
        end
    end
end

local function ensurePromptLoop()
    if S.promptPolling then return end
    local sched = G("ExecuteWithDelay")
    if type(sched) ~= "function" then return end
    S.promptPolling = true
    local inTick = false
    local function tick()
        if inTick or not S.promptPolling then return end
        inTick = true
        local any = false
        for _, e in pairs(S.interactables or {}) do
            if not e.removed then any = true; break end
        end
        if not any then
            for _, e in pairs(S.interactables or {}) do
                if e.promptHandle then hideInteractPrompt(e) end
            end
            S.promptPolling = false
            inTick = false
            return
        end
        pcall(updateInteractPrompts)
        local again = G("ExecuteWithDelay")
        if type(again) == "function" then again(100, tick) else S.promptPolling = false end
        inTick = false
    end
    sched(100, tick)
end

local function triggerPromptInteraction()
    local best = nearestPromptEntry(true)
    if not best then return false end
    if type(best.trigger) == "function" then
        local ok, res = pcall(best.trigger, { id = best.id, room = best.room, zone = best.zone })
        return ok and res or false
    end
    return false
end

local function ensurePromptHooks()
    if S.promptHookReady ~= nil then return S.promptHookReady end
    local reg = G("RegisterHook")
    if type(reg) ~= "function" then S.promptHookReady = false; return false end
    local any = false
    for _, path in ipairs(PATHS.interactKeyHooks) do
        local ok = pcall(reg, path, function()
            pcall(triggerPromptInteraction)
        end)
        if ok then any = true end
    end
    S.promptHookReady = any
    return any
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
-- Returns { world = ..., fx = ..., console = ... }. The integrator assigns the three fields.
function M.forMod(m, api, Mod)
    local id = m.id
    local alive = ownership.aliveFn(m)
    local st = newState(m)
    S.bus = S.bus or makeBus()
    local bus = S.bus

    local function isEarlyStage()
        return type(api) == "table" and type(api.stage) == "function" and api.stage() == "early"
    end

    local function rejectEarly(name, isNil)
        local msg = name .. " is unavailable during early stage (loadStage='early'); defer until ready"
        log.modWarn(id, "[early] %s", msg)
        if isNil then return nil, msg end
        return false, msg
    end

    local world = {}
    local fx = {}

    function world.light(component, opts)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.light") end
        return onGameThread(function()
            if not alive() then return false, "mod is disabled" end
            return applyVisual(st, "light", component, opts)
        end)
    end

    function world.fog(component, opts)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.fog") end
        return onGameThread(function()
            if not alive() then return false, "mod is disabled" end
            return applyVisual(st, "fog", component, opts)
        end)
    end

    function world.setTimeScale(scale)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.setTimeScale") end
        local n = tonumber(scale)
        if type(n) ~= "number" or n ~= n or n <= 0 then return fail(id, "setTimeScale needs a positive number") end
        if n < 0.01 then n = 0.01 elseif n > 20 then n = 20 end
        local w, gs = worldContext(), gameplayStatics()
        if not w then return fail(id, "no world context") end
        if not gs then return fail(id, "GameplayStatics unavailable") end
        local original = readGlobalDilation(gs, w)
        if original == nil then return fail(id, "original time scale unavailable") end
        return applyEffect(st, address(w) or w, "time scale", function() return original end, function(v)
            if not valid(w) then return true end
            return callSetter(gs, "SetGlobalTimeDilation", w, v)
        end, n, false)
    end

    function world.player()
        if not alive() then return nil end
        if isEarlyStage() then return rejectEarly("Mod.world.player", true) end
        return playerPawn()
    end

    function world.setWalkSpeed(speed)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.setWalkSpeed") end
        local n = tonumber(speed)
        if type(n) ~= "number" or n ~= n or n < 0 then return fail(id, "setWalkSpeed needs a number >= 0") end
        local pawn = playerPawn()
        if not valid(pawn) then return fail(id, "no player pawn") end
        local cm = read(pawn, "CharacterMovement")
        if not valid(cm) then local ok, c = invoke(pawn, "GetCharacterMovement"); if ok then cm = c end end
        if not valid(cm) then return fail(id, "pawn has no CharacterMovement") end
        local original = read(cm, "MaxWalkSpeed")
        if type(original) ~= "number" then return fail(id, "original walk speed unavailable") end
        return applyEffect(st, address(cm) or cm, "walk speed", function() return original end, function(v)
            if not valid(cm) then return true end
            return write(cm, "MaxWalkSpeed", v)
        end, n, false)
    end

    function world.teleport(x, y, z)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.teleport") end
        local px, py, pz = tonumber(x), tonumber(y), tonumber(z)
        if type(px) ~= "number" or type(py) ~= "number" or type(pz) ~= "number"
            or px ~= px or py ~= py or pz ~= pz then
            return fail(id, "teleport needs three numbers")
        end
        local pawn = playerPawn()
        if not valid(pawn) then return fail(id, "no player pawn") end
        local vec = { X = px, Y = py, Z = pz }
        local ok, res = invoke(pawn, "K2_SetActorLocation", vec, false, {}, true)
        if not ok then
            ok, res = invoke(pawn, "SetActorLocation", vec, false, {}, 1)
        end
        if not ok then return fail(id, "teleport: " .. tostring(res)) end
        if res == false then return fail(id, "teleport was rejected by the engine") end
        return true
    end

    function world.location()
        if not alive() then return nil end
        if isEarlyStage() then return rejectEarly("Mod.world.location", true) end
        local pawn = playerPawn()
        if not valid(pawn) then return nil end
        local ok, vec = invoke(pawn, "K2_GetActorLocation")
        if not ok then return nil end
        return vectorFrom(vec)
    end

    -- World-space point -> viewport pixels plus the native on-screen flag.
    function world.projectToScreen(x, y, z)
        if not alive() then return nil, "mod is disabled" end
        if isEarlyStage() then return rejectEarly("Mod.world.projectToScreen", true) end
        return M.projectWorldPoint(playerController(), x, y, z)
    end

    function world.freeCamera(on)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.freeCamera") end
        if type(on) ~= "boolean" then return fail(id, "freeCamera needs true or false") end
        local previous = st.freeCam
        local ok, err = freeCamera(st, on)
        local current = st.freeCam
        if ok and on and current ~= previous and current then
            ownership.defer(m, "free camera", function()
                if st.freeCam == current then return freeCamera(st, false) end
            end)
        end
        if not ok then
            warnOnce(st, "freeCamera", "%s (untested path)", tostring(err))
            return false, err
        end
        return true
    end

    function world.hud(visible)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.hud") end
        if type(visible) ~= "boolean" then return fail(id, "hud needs true or false") end
        local previous = st.hud
        local ok, err = hudApply(st, visible)
        local current = st.hud
        if ok and not visible and current ~= previous and current then
            ownership.defer(m, "HUD visibility", function()
                if st.hud == current then return hudApply(st, true) end
            end)
        end
        if not ok then
            warnOnce(st, "hud", "%s (untested widget names)", tostring(err))
            return false, err
        end
        return true
    end

    function world.zone()
        if not alive() then return nil end
        if isEarlyStage() then return rejectEarly("Mod.world.zone", true) end
        return zoneNow()
    end

    -- on("interact", fn(pointId) -> false cancels) | on("enterRoom", fn(room, info)) -> unsubscribe
    function world.on(name, fn)
        if name == "enterRoom" then
            return world.onEnterRoom(fn)
        end
        if name ~= "interact" then
            error("Mod.world.on: unknown event '" .. tostring(name) .. "' (known: interact, enterRoom)", 2)
        end
        local off = bus.on(name, function(pointId)
            if not alive() then return nil end
            return fn(pointId)
        end, id)
        ensureInteractHooks()
        return ownership.subscription(m, "world interact event", off)
    end

    function world.onEnterRoom(fn)
        if type(fn) ~= "function" then
            error("Mod.world.onEnterRoom expects a function", 2)
        end
        if not alive() then return function() return false end end
        if isEarlyStage() then return rejectEarly("Mod.world.onEnterRoom", true) end
        local off = bus.on("enterRoom", function(room, info)
            if not alive() then return nil end
            return fn(room, info)
        end, id)
        ensureRoomHooks()
        return ownership.subscription(m, "world enterRoom event", off)
    end

    local function normalizeVec3(v, fallback)
        if v == nil then return { x = fallback[1], y = fallback[2], z = fallback[3] } end
        if type(v) ~= "table" then return nil, "expected a table with x, y, z" end
        local x = v.x or v.X or v[1] or 0
        local y = v.y or v.Y or v[2] or 0
        local z = v.z or v.Z or v[3] or 0
        if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number"
            or x ~= x or y ~= y or z ~= z or math.abs(x) == math.huge or math.abs(y) == math.huge or math.abs(z) == math.huge then
            return nil, "coordinates must be finite numbers"
        end
        return { x = x, y = y, z = z, X = x, Y = y, Z = z }
    end

    local function normalizeRot(v)
        if v == nil then return { pitch = 0, yaw = 0, roll = 0, Pitch = 0, Yaw = 0, Roll = 0 } end
        if type(v) ~= "table" then return nil, "rotation must be a table with pitch, yaw, roll" end
        local p = v.pitch or v.Pitch or v[1] or 0
        local y = v.yaw or v.Yaw or v[2] or 0
        local r = v.roll or v.Roll or v[3] or 0
        if type(p) ~= "number" or type(y) ~= "number" or type(r) ~= "number"
            or p ~= p or y ~= y or r ~= r or math.abs(p) == math.huge or math.abs(y) == math.huge or math.abs(r) == math.huge then
            return nil, "rotation angles must be finite numbers"
        end
        return { pitch = p, yaw = y, roll = r, Pitch = p, Yaw = y, Roll = r }
    end

    local function resolveClass(classOrPath)
        if type(classOrPath) == "string" then
            if classOrPath == "" or classOrPath:sub(1, 1) ~= "/" then
                return nil, "class path must be a full cooked object path"
            end
            local find = rawget(_G, "StaticFindObject")
            if type(find) ~= "function" then return nil, "StaticFindObject is unavailable" end
            local ok, cls = pcall(find, classOrPath)
            if not ok or not valid(cls) then
                return nil, "class path is not a loaded object: " .. classOrPath
            end
            return cls
        end
        if valid(classOrPath) then return classOrPath end
        return nil, "class must be a valid UClass or full object path"
    end

    -- UE5 does not reflect UWorld:SpawnActor as a UFUNCTION. Actor spawning goes through the
    -- reflected GameplayStatics pair with an explicit FTransform. FRotator -> FQuat matches
    -- FRotator::Quaternion(): half-angle sin/cos with ROLL about X, PITCH about Y, YAW about Z.
    local function makeTransform(loc, rot)
        local d = math.pi / 360 -- degrees to half-radians
        local sp, cp = math.sin(rot.pitch * d), math.cos(rot.pitch * d)
        local sy, cy = math.sin(rot.yaw * d), math.cos(rot.yaw * d)
        local sr, cr = math.sin(rot.roll * d), math.cos(rot.roll * d)
        local crcp, srsp = cr * cp, sr * sp
        return {
            Translation = { X = loc.x, Y = loc.y, Z = loc.z },
            Rotation = {
                X = cr * sp * sy - sr * cp * cy,
                Y = -cr * sp * cy - sr * cp * sy,
                Z = crcp * sy - srsp * cy,
                W = crcp * cy + srsp * sy,
            },
            Scale3D = { X = 1, Y = 1, Z = 1 },
        }
    end

    local function destroyActorObj(actor)
        if not valid(actor) then return true end
        local ok = pcall(function() return actor:K2_DestroyActor() end)
        if ok then return true end
        ok = pcall(function() return actor:Destroy() end)
        return ok
    end

    function world.spawnActor(classOrPath, location, rotation, opts)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.spawnActor") end
        opts = opts or {}
        if type(opts) ~= "table" then return fail(id, "spawnActor: opts must be a table") end
        local cls, clsErr = resolveClass(classOrPath)
        if not cls then return fail(id, "spawnActor: " .. tostring(clsErr)) end
        local loc, locErr = normalizeVec3(location, { 0, 0, 0 })
        if not loc then return fail(id, "spawnActor: " .. tostring(locErr)) end
        local rot, rotErr = normalizeRot(rotation)
        if not rot then return fail(id, "spawnActor: " .. tostring(rotErr)) end
        local w = worldContext()
        if not valid(w) then return fail(id, "spawnActor: no active UWorld") end

        local transform = makeTransform(loc, rot)
        local actor, spawnErr
        local gs = gameplayStatics()
        if gs then
            local ok, spawned = invoke(gs, "BeginDeferredActorSpawnFromClass",
                w, cls, transform, 1, nil, 0) -- AlwaysSpawn, owner=nil, MultiplyScale
            if ok and valid(spawned) then
                local fok, finished = invoke(gs, "FinishSpawningActor", spawned, transform, 0)
                if fok and valid(finished) then
                    actor = finished
                else
                    destroyActorObj(spawned)
                    spawnErr = "GameplayStatics:FinishSpawningActor failed: " .. tostring(finished)
                end
            else
                spawnErr = "GameplayStatics:BeginDeferredActorSpawnFromClass failed: "
                    .. tostring(spawned)
            end
        else
            spawnErr = "GameplayStatics unavailable"
        end

        -- Mocks and older runtimes expose UWorld:SpawnActor directly; keep it as a fallback so
        -- existing tests and any engine build with the reflected helper still work.
        if not valid(actor) then
            local ok, spawned = pcall(function() return w:SpawnActor(cls, loc, rot) end)
            if ok and valid(spawned) then
                actor = spawned
            elseif spawnErr == nil then
                spawnErr = ok and "UWorld:SpawnActor returned invalid actor" or tostring(spawned)
            end
        end
        if not valid(actor) then
            return fail(id, "spawnActor: " .. tostring(spawnErr or "no actor was spawned"))
        end

        local destroyed = false
        local function doDestroy()
            if destroyed then return true end
            destroyed = true
            return destroyActorObj(actor)
        end

        if opts.destroyOnCleanup ~= false then
            ownership.defer(m, "spawned actor", function()
                if not destroyed then return doDestroy() end
            end)
        end

        local handle = {
            actor = actor,
            location = { x = loc.x, y = loc.y, z = loc.z },
            rotation = { pitch = rot.pitch, yaw = rot.yaw, roll = rot.roll },
        }
        function handle.isValid()
            return (not destroyed) and valid(actor)
        end
        function handle.destroy()
            return doDestroy()
        end
        return handle
    end

    S.interactables = S.interactables or {}
    local modInteractables = {}

    function world.addInteractable(def)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.world.addInteractable") end
        if type(def) ~= "table" then return fail(id, "addInteractable: definition table required") end
        local iid = type(def.id) == "string" and def.id or nil
        if not iid or not iid:match("^[%w_%-]+$") or #iid > 64 then
            return fail(id, "addInteractable: id must be 1..64 alphanumeric/underscore/hyphen chars")
        end
        if S.interactables[iid] then
            return fail(id, "addInteractable: interactable '" .. iid .. "' is already registered")
        end
        if type(def.onInteract) ~= "function" then
            return fail(id, "addInteractable: onInteract must be a function")
        end
        if def.when ~= nil and type(def.when) ~= "function" then
            return fail(id, "addInteractable: when must be a function")
        end
        local loc, locErr = normalizeVec3(def.location, { 0, 0, 0 })
        if not loc then return fail(id, "addInteractable: " .. tostring(locErr)) end
        local radius = def.radius == nil and 150 or def.radius
        if type(radius) ~= "number" or radius <= 0 or radius ~= radius or radius == math.huge then
            return fail(id, "addInteractable: radius must be a finite positive number")
        end

        local spawnedHandle = nil
        if def.actorClass ~= nil then
            local sh, serr = world.spawnActor(def.actorClass, loc, def.rotation, { destroyOnCleanup = false })
            if not sh then return fail(id, "addInteractable: " .. tostring(serr)) end
            spawnedHandle = sh
        end

        local entry = {
            id = iid,
            modId = id,
            label = type(def.label) == "string" and def.label ~= "" and def.label or iid,
            room = type(def.room) == "string" and def.room ~= "" and def.room or nil,
            zone = type(def.zone) == "string" and def.zone ~= "" and def.zone or nil,
            location = { x = loc.x, y = loc.y, z = loc.z },
            radius = radius,
            enabled = def.enabled ~= false,
            onInteract = def.onInteract,
            when = def.when,
            actor = spawnedHandle,
            removed = false,
            alive = alive,
            Mod = Mod,
        }
        entry.trigger = function(ctx) return world.triggerInteractable(iid, ctx) end
        S.interactables[iid] = entry
        modInteractables[iid] = entry
        ensurePromptHooks()
        ensurePromptLoop()

        local function removeEntry()
            if entry.removed then return false end
            entry.removed = true
            hideInteractPrompt(entry)
            if S.interactables[iid] == entry then S.interactables[iid] = nil end
            modInteractables[iid] = nil
            if entry.actor then pcall(entry.actor.destroy) end
            return true
        end

        ownership.defer(m, "interactable " .. iid, function()
            removeEntry()
            return true
        end)

        local handle = { id = iid, actor = spawnedHandle }
        function handle.remove()
            return removeEntry()
        end
        function handle.setEnabled(v)
            entry.enabled = v == true
            if not entry.enabled then hideInteractPrompt(entry) end
            if entry.enabled then ensurePromptLoop() end
            return entry.enabled
        end
        function handle.isEnabled()
            return (not entry.removed) and entry.enabled == true
        end
        function handle.trigger(ctx)
            return world.triggerInteractable(iid, ctx)
        end
        return handle
    end

    function world.removeInteractable(iid)
        if not alive() then return false, "mod is disabled" end
        local entry = modInteractables[iid]
        if not entry or entry.removed then return false, "unknown interactable" end
        entry.removed = true
        hideInteractPrompt(entry)
        if S.interactables[iid] == entry then S.interactables[iid] = nil end
        modInteractables[iid] = nil
        if entry.actor then pcall(entry.actor.destroy) end
        return true
    end

    function world.interactables(roomFilter)
        local out = {}
        for _, entry in pairs(S.interactables) do
            if not entry.removed then
                if roomFilter == nil or entry.room == roomFilter or entry.zone == roomFilter then
                    out[#out + 1] = {
                        id = entry.id,
                        label = entry.label,
                        room = entry.room,
                        zone = entry.zone,
                        location = { x = entry.location.x, y = entry.location.y, z = entry.location.z },
                        radius = entry.radius,
                        enabled = entry.enabled,
                        modId = entry.modId,
                    }
                end
            end
        end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end

    function world.triggerInteractable(iid, ctx)
        if not alive() then return false, "mod is disabled" end
        local entry = S.interactables[iid]
        if not entry or entry.removed then return false, "unknown interactable: " .. tostring(iid) end
        if not entry.enabled then return false, "interactable is disabled" end
        if entry.when then
            local ok, allowed = pcall(entry.when, ctx)
            if not ok then return false, "when predicate failed: " .. tostring(allowed) end
            if not allowed then return false, "interactable condition not met" end
        end
        local ok, res = pcall(entry.onInteract, ctx or { id = iid, room = entry.room, zone = entry.zone })
        if not ok then return false, tostring(res) end
        return true, res
    end

    function fx.drunk(level)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.fx.drunk") end
        local n, err = P.normalizeDrunkLevel(level)
        if n == nil then return fail(id, "drunk: " .. tostring(err)) end
        if n == 0 then
            local ok, restoreErr = restoreFx(st, nil, nil, "drunk:")
            if not ok then ownership.failed(m, "effect drunk", restoreErr) end
            return ok, restoreErr
        end
        local count = applyDrunk(st, n)
        if count == 0 then
            count = applyDrunkFallback(st, n)
        end
        if count == 0 then
            warnOnce(st, "drunk", "no drunk-effect actor/material readable (untested names)")
            return false, "no drunk effect target found"
        end
        return true
    end

    -- `drunkDistortion` is the descriptive name from the visual-effects task list.
    function fx.drunkDistortion(level)
        if level == true then level = 1 end
        return fx.drunk(level)
    end

    function fx.postProcess(opts)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.fx.postProcess") end
        local norm, err = P.normalizePostProcess(opts)
        if not norm then return fail(id, "postProcess: " .. tostring(err)) end
        local ok, msg = applyPostProcess(st, norm)
        if not ok then
            warnOnce(st, "postProcess", "%s (untested camera settings)", tostring(msg))
            return false, msg
        end
        return true
    end

    local function namedPost(name, onOrAmount)
        local spec = FX_NAMED[name]
        if onOrAmount == true then onOrAmount = spec.default end
        if onOrAmount == false then return fx.postProcess({ [spec.key] = false }) end
        if type(onOrAmount) ~= "number" then
            return fail(id, name .. " expects true, false, or a number")
        end
        return fx.postProcess({ [spec.key] = onOrAmount })
    end

    -- Named convenience API over the same camera setting and ownership/restore path.
    function fx.vignette(onOrAmount) return namedPost("vignette", onOrAmount) end
    function fx.filmGrain(onOrAmount) return namedPost("filmGrain", onOrAmount) end
    function fx.chromaticAberration(onOrAmount) return namedPost("chromaticAberration", onOrAmount) end
    function fx.screenSmoke(onOrAmount) return namedPost("screenSmoke", onOrAmount) end
    function fx.flashRim(onOrAmount) return namedPost("flashRim", onOrAmount) end

    function fx.motionBlur(onOrAmount)
        if onOrAmount == true then onOrAmount = 1 end
        if onOrAmount ~= false and type(onOrAmount) ~= "number" then
            return fail(id, "motionBlur expects true, false, or an amount from 0 to 1")
        end
        return fx.postProcess({ motionBlur = onOrAmount })
    end

    function fx.cameraShake(onOrScale)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.fx.cameraShake") end
        if onOrScale == true then onOrScale = 1 end
        if onOrScale == false then return applyCameraShake(st, false) end
        if type(onOrScale) ~= "number" or onOrScale ~= onOrScale or onOrScale == math.huge then
            return fail(id, "cameraShake expects true, false, or a positive number")
        end
        if onOrScale <= 0 then return applyCameraShake(st, false) end
        return applyCameraShake(st, math.min(onOrScale, 10))
    end

    -- cameraShakeActive reports whether this mod currently owns a running shake. A start is only
    -- recorded after the engine confirms the shake is playing, so true here means a real shake.
    function fx.cameraShakeActive()
        local state = st.cameraShake
        if state == nil then return false end
        -- "asset" and "instance" are backed by an engine-provided id/handle; "class" means the
        -- engine accepted the call but exposed nothing, so the shake cannot be confirmed.
        if state.kind == "asset" then return true, state.kind, state.verified == true end
        return true, state.kind, state.kind ~= "class"
    end

    function fx.stop(name)
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.fx.stop") end
        if name == nil then return fx.reset() end
        if name == "cameraShake" then
            local ok, err = stopCameraShake(st, true)
            if not ok then ownership.failed(m, "effect cameraShake", err) end
            return ok, err
        end
        if name == "drunk" or name == "drunkDistortion" then
            local ok, err = restoreFx(st, nil, nil, "drunk:")
            if not ok then ownership.failed(m, "effect drunkDistortion", err) end
            return ok, err
        end
        local canonical = FX_ALIASES[name] or name
        if not FX_SPEC[canonical] then
            return fail(id, "stop: unknown effect '" .. tostring(name) .. "'")
        end
        local ok, err = restoreFx(st, nil, canonical)
        if ok then st.ppValues[canonical] = nil end
        if not ok then ownership.failed(m, "effect " .. canonical, err) end
        return ok, err
    end

    function fx.reset()
        if not alive() then return fail(id, "mod is disabled") end
        if isEarlyStage() then return rejectEarly("Mod.fx.reset") end
        local errors = {}
        local ok, err = restoreFx(st)
        if ok then st.ppValues = {} end
        if not ok then errors[#errors + 1] = err end
        local shakeOk, shakeErr = stopCameraShake(st, true)
        if not shakeOk then errors[#errors + 1] = shakeErr end
        if #errors > 0 then
            local joined = table.concat(errors, "; ")
            ownership.failed(m, "effect reset", joined)
            return false, joined
        end
        return true
    end

    local console = function(cmd)
        if not alive() then return fail(id, "mod is disabled") end
        if type(cmd) ~= "string" or cmd == "" then return fail(id, "console needs a non-empty string") end
        if isEarlyStage() then
            S.deferredConsole = S.deferredConsole or {}
            S.deferredConsole[#S.deferredConsole + 1] = { id = id, cmd = cmd, alive = alive }
            log.mod(id, "[early] console command deferred until ready: %s", cmd)
            return true, "deferred"
        end
        local ok, err = executeConsole(cmd)
        if not ok then return fail(id, "console: " .. tostring(err)) end
        info(id, "console command sent (shipping builds may ignore some commands)")
        return true
    end


    return { world = world, fx = fx, console = console }
end

function M.flushDeferred()
    local queue = S.deferredConsole
    if not queue or #queue == 0 then return 0, 0 end
    S.deferredConsole = nil
    local ran, failed = 0, 0
    for _, item in ipairs(queue) do
        if item.alive() then
            local ok, err = executeConsole(item.cmd)
            if ok then
                ran = ran + 1
                log.mod(item.id, "[early] flushed deferred console command: %s", item.cmd)
            else
                failed = failed + 1
                log.modWarn(item.id, "[early] deferred console command failed (%s): %s", item.cmd, tostring(err))
            end
        end
    end
    return ran, failed
end

function M._reset()
    S.hookPaths = {}
    S.roomReady = false
    S.roomWorldNotify = false
    S.roomPolling = false
    S.lastRoom = nil
    S.interactables = {}
    S.battleActive = false
    S.ppModifierByAddress = {}
    S.ppHookReady = nil
    S.promptHookReady = nil
    S.promptPolling = false
    S.missingZoneProps = {}
    S.cachedWorld = nil
    S.cachedLevelName = nil
end

return M
