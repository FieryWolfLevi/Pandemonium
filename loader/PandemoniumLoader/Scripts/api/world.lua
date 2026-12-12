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
    playerControllers = { "BCS_PlayerController", "PlayerController" },
    worlds = { "World" },
    cameras = { "CameraComponent" },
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

    zoneObjects = { "BCS_MainGameSubsystem", "BCS_SearchSubsystem", "BCS_PlayerController" },
    zoneProps = { "CurrentInteractPoint", "CurrentInteractPointID", "InteractPoint",
        "CurrentZone", "CurrentArea", "ZoneName" },
    zoneActorClasses = { "BP_InteractPoint_C", "BP_InteractPoint", "BCS_InteractPoint",
        "BCS_InteractPointActor", "InteractPoint" },

    hudPrefixes = { "WB_MainGame", "WB_HUD", "WB_Battle", "WB_Status", "WB_Game" },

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
}

local ZONE_TOKENS = {
    femmeRoom = { "famroom", "fam_room", "femmeroom", "femme_room", "femme" },
    restroom = { "toilet", "restroom", "bathroom", "washroom" },
    battle = { "battle", "duel", "showdown" },
    bar = { "barpainting", "doortobar", "backroomdoor", "bookpile", "stool", "bar" },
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

-- "DA_InteractPoint_BackRoomDoor", "CS_Search_DoorToBar.x" -> "BackRoomDoor" / "DoorToBar".
function P.pointIdFromText(text)
    if type(text) ~= "string" or text == "" then return nil end
    return text:match("DA_InteractPoint_([%w_]+)")
        or text:match("BP_InteractPoint_([%w_]+)")
        or text:match("InteractPoint_([%w_]+)")
        or text:match("CS_Search_([%w_]+)")
end

-- Validates/normalises Mod.fx.postProcess options. Returns a table of field -> number|false.
function P.normalizePostProcess(opts)
    if type(opts) ~= "table" then return nil, "postProcess expects a table" end
    local out = {}
    for key, value in pairs(opts) do
        local spec = FX_SPEC[key]
        if not spec then return nil, "unknown postProcess field '" .. tostring(key) .. "'" end
        if value == false then
            out[key] = false
        elseif type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge then
            local v = value
            if v < spec.min then v = spec.min end
            if v > spec.max then v = spec.max end
            out[key] = v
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
    mods = {},       -- mod id -> per-mod state
    visualOwners = {}, -- component key -> field -> mod id
    bus = nil,       -- interaction event bus
    hookPaths = {},  -- path -> true|false
    interactReady = false,
    interactWarned = false,
    cancelWarned = false,
}

local function G(name) return rawget(_G, name) end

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
local function newState(id)
    local st = { id = id, post = {}, drunk = {}, visuals = {}, hud = nil, freeCam = nil,
        timeScale = nil, walkSpeed = nil, warned = {} }
    S.mods[id] = st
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
local function postEntry(st, cam)
    local addr = address(cam)
    for _, e in ipairs(st.post) do
        if (addr ~= nil and address(e.cam) == addr) or (addr == nil and e.cam == cam) then return e end
    end
    local e = { cam = cam, fields = {} }
    st.post[#st.post + 1] = e
    return e
end

local function restorePost(st)
    for _, e in ipairs(st.post) do
        if valid(e.cam) then
            local ps = read(e.cam, "PostProcessSettings")
            if open(ps) then
                for _, f in pairs(e.fields) do
                    if f.override ~= nil then pcall(function() ps[f.overrideName] = f.override end) end
                    if f.original ~= nil then pcall(function() ps[f.prop] = f.original end) end
                end
            end
        end
    end
    st.post = {}
end

---------------------------------------------------------------------------------------------------
-- drunk-effect restore
---------------------------------------------------------------------------------------------------
local function restoreDrunk(st)
    for _, change in ipairs(st.drunk) do
        if change.kind == "prop" then
            if valid(change.obj) then pcall(function() change.obj[change.name] = change.original end) end
        elseif change.kind == "weight" then
            local target = change.entry
            if open(target) then pcall(function() target.Weight = change.original end) end
        elseif change.kind == "scalar" then
            if valid(change.mat) then
                local ok = invoke(change.mat, "SetScalarParameterValue", change.name, change.original)
                if not ok then invoke(change.mat, "K2_SetScalarParameterValue", change.name, change.original) end
            end
        end
    end
    st.drunk = {}
end

local function restoreFx(st)
    restorePost(st)
    restoreDrunk(st)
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

local function restoreVisuals(st)
    for _, entry in ipairs(st.visuals or {}) do
        local owners = S.visualOwners[entry.key]
        for name, field in pairs(entry.fields) do
            if valid(entry.component) and field.original ~= nil then
                invoke(entry.component, field.setter, field.original)
            end
            if owners and owners[name] == st.id then owners[name] = nil end
        end
        if owners and next(owners) == nil then S.visualOwners[entry.key] = nil end
    end
    st.visuals = {}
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
        local ok, err = invoke(component, item.spec.setter, item.value)
        if not ok then
            -- Roll back values applied by this call; retain earlier ownership snapshots.
            invoke(component, item.spec.setter, item.old)
            for _, prior in ipairs(prepared) do
                if prior == item then break end
                invoke(component, prior.spec.setter, prior.old)
            end
            for key in pairs(newlyClaimed) do
                entry.fields[key] = nil
                if owners[key] == st.id then owners[key] = nil end
            end
            if next(entry.fields) == nil then
                for i, existing in ipairs(st.visuals) do
                    if existing == entry then table.remove(st.visuals, i); break end
                end
            end
            if owners and next(owners) == nil then S.visualOwners[addressKey] = nil end
            return false, item.spec.setter .. " failed: " .. tostring(err)
        end
    end
    return true
end

local function onGameThread(fn)
    local run = rawget(_G, "ExecuteInGameThread")
    if type(run) ~= "function" then return fn() end
    local completed, result, detail = false, nil, nil
    local ok, err = pcall(run, function()
        local called, a, b = pcall(fn)
        completed, result, detail = true, called and a or false, called and b or tostring(a)
    end)
    if not ok then return false, tostring(err) end
    if not completed then return true, "scheduled on game thread" end
    return result, detail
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
    for _, s in ipairs(st.hud.saved) do
        if valid(s.widget) then
            local setOk = invoke(s.widget, "SetVisibility", s.visibility)
            if not setOk then write(s.widget, "Visibility", s.visibility) end
        end
    end
    st.hud = nil
    return true
end

local function applyPostProcess(st, opts)
    local cameras = allOf(PATHS.cameras)
    local active = {}
    for _, cam in ipairs(cameras) do
        local ok, isActive = invoke(cam, "IsActive")
        if not ok then isActive = read(cam, "bIsActive") end
        if isActive == true then active[#active + 1] = cam end
    end
    if #active == 0 and #cameras > 0 then active[1] = cameras[1] end
    if #active == 0 then return false, "no camera component found" end

    local seenSettings = false
    for _, cam in ipairs(active) do
        local ps = read(cam, "PostProcessSettings")
        if open(ps) then
            seenSettings = true
            local entry = postEntry(st, cam)
            for key, value in pairs(opts) do
                local spec = FX_SPEC[key]
                local f = entry.fields[key]
                if value == false then
                    if f then
                        pcall(function() ps[f.overrideName] = f.override end)
                        if f.original ~= nil then pcall(function() ps[f.prop] = f.original end) end
                        entry.fields[key] = nil
                    end
                else
                    local oldOverride = read(ps, spec.override)
                    local oldValue = read(ps, spec.prop)
                    if not f then
                        f = { overrideName = spec.override, prop = spec.prop,
                            override = oldOverride, original = oldValue }
                        entry.fields[key] = f
                    end
                    pcall(function() ps[spec.override] = true end)
                    pcall(function() ps[spec.prop] = value end)
                    f.applied = value
                end
            end
        end
    end
    if not seenSettings then return false, "could not write PostProcessSettings" end
    return true
end

local function addDrunkChange(st, change)
    for _, c in ipairs(st.drunk) do
        if c.kind == change.kind and c.key == change.key and c.name == change.name then return end
    end
    st.drunk[#st.drunk + 1] = change
end

local function applyDrunkWeights(settings, level, st, count)
    local wb = read(settings, "WeightedBlendables")
    if wb == nil then return count end
    local arr = read(wb, "Array")
    if not isArray(arr) then arr = wb end
    if not isArray(arr) then return count end

    local okLen, n = invoke(arr, "GetArrayNum")
    n = okLen and tonumber(n) or 0
    for i = 1, n do
        local entry = arr[i]
        if open(entry) then
            local material = read(entry, "Object") or read(entry, "WeightedBlendable")
            local name = fullName(material) or ""
            if name:find(PATHS.drunkMaterialToken, 1, true) then
                local oldWeight = read(entry, "Weight")
                if type(oldWeight) == "number" then
                    local idx = tonumber(name:match("PostProcess_Drunk_(%d+)"))
                    local weight = 0
                    if idx ~= nil then
                        weight = (idx == level) and 1 or 0
                    elseif level > 0 then
                        weight = 1
                    end
                    addDrunkChange(st, { kind = "weight", key = address(material) or material,
                        entry = entry, original = oldWeight })
                    write(entry, "Weight", weight)
                    count = count + 1
                end
            end
        end
    end
    return count
end

local function applyDrunkSettings(obj, level, st, count, seen, depth)
    if depth > 2 or not open(obj) then return count end
    local key = address(obj) or obj
    if seen[key] then return count end
    seen[key] = true

    for _, prop in ipairs(PATHS.drunkLevelProps) do
        local old = read(obj, prop)
        if type(old) == "number" then
            addDrunkChange(st, { kind = "prop", key = address(obj) or obj,
                obj = obj, name = prop, original = old })
            write(obj, prop, level)
            count = count + 1
        end
    end

    count = applyDrunkWeights(obj, level, st, count)
    for _, prop in ipairs(PATHS.drunkSettingsProps) do
        local child = read(obj, prop)
        if open(child) then count = applyDrunkSettings(child, level, st, count, seen, depth + 1) end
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
            local setOk = invoke(mat, "SetScalarParameterValue", param, level)
            if not setOk then setOk = invoke(mat, "K2_SetScalarParameterValue", param, level) end
            if setOk then
                addDrunkChange(st, { kind = "scalar", key = address(mat) or mat,
                    mat = mat, name = param, original = old })
                count = count + 1
            end
            return count -- first matching parameter per material
        end
    end
    return count
end

local function applyDrunk(st, level)
    local count = 0
    local seen = {}
    for _, actor in ipairs(allOf(PATHS.drunkActors)) do
        count = applyDrunkSettings(actor, level, st, count, seen, 0)
    end
    for _, ability in ipairs(allOf(PATHS.drunkAbilities)) do
        count = applyDrunkSettings(ability, level, st, count, seen, 0)
    end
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

local function freeCamera(st, on)
    local pc = playerController()
    if not valid(pc) then return false, "no player controller" end

    if on then
        if st.freeCam and st.freeCam.active then return true end
        local spectator = read(pc, "SpectatorPawn")
        if not valid(spectator) then spectator = firstOf({ "SpectatorPawn" }) end
        local original = read(pc, "Pawn")
        if valid(spectator) then
            local ok = invoke(pc, "Possess", spectator)
            if ok then
                st.freeCam = { active = true, mode = "spectator", controller = pc,
                    original = original, spectator = spectator }
                return true
            end
        end
        local ok = invoke(pc, "ConsoleCommand", "ToggleDebugCamera", true)
        if not ok then ok = executeConsole("ToggleDebugCamera") end
        if not ok then return false, "free camera unavailable (no spectator pawn / debug camera)" end
        st.freeCam = { active = true, mode = "console", controller = pc }
        return true
    end

    local fc = st.freeCam
    if not fc then return true end
    if fc.mode == "spectator" then
        if valid(fc.controller) and valid(fc.original) then invoke(fc.controller, "Possess", fc.original) end
    elseif fc.mode == "console" then
        local ok = invoke(fc.controller, "ConsoleCommand", "ToggleDebugCamera", true)
        if not ok then executeConsole("ToggleDebugCamera") end
    end
    st.freeCam = nil
    return true
end

local function restoreWorld(st)
    local w = worldContext()
    local gs = gameplayStatics()
    if st.timeScale and gs and w then
        local original = st.timeScale.original
        if type(original) ~= "number" then original = 1.0 end
        pcall(function() gs:SetGlobalTimeDilation(w, original) end)
    end
    if st.walkSpeed and valid(st.walkSpeed.component) and type(st.walkSpeed.original) == "number" then
        pcall(function() st.walkSpeed.component.MaxWalkSpeed = st.walkSpeed.original end)
    end
    if st.freeCam then pcall(freeCamera, st, false) end
    if st.hud and st.hud.hidden then pcall(hudApply, st, true) end
    st.timeScale, st.walkSpeed, st.freeCam, st.hud = nil, nil, nil, nil
end

local function zoneNow()
    local names = {}

    -- Prefer a live "current interact point" property if the subsystem exposes one.
    for _, class in ipairs(PATHS.zoneObjects) do
        local o = firstOf({ class })
        if valid(o) then
            for _, prop in ipairs(PATHS.zoneProps) do
                local v = read(o, prop)
                if type(v) == "string" then names[#names + 1] = v
                elseif valid(v) then names[#names + 1] = fullName(v) or "" end
            end
        end
    end

    local w = worldContext()
    if valid(w) then
        local n = fullName(w) or ""
        names[#names + 1] = n
    end
    local gs = gameplayStatics()
    if gs and w then
        local ok, level = invoke(gs, "GetCurrentLevelName", w, true)
        if ok and type(level) == "string" then names[#names + 1] = level end
    end

    local found = P.zoneFromStrings(names)
    if found ~= "unknown" then return found end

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

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
-- Returns { world = ..., fx = ..., console = ... }. The integrator assigns the three fields.
function M.forMod(m, api, Mod)
    local id = m.id
    local alive = function() return m.enabled ~= false end
    local st = newState(id)
    S.bus = S.bus or makeBus()
    local bus = S.bus

    local world = {}
    local fx = {}

    function world.light(component, opts)
        if not alive() then return fail(id, "mod is disabled") end
        return onGameThread(function() return applyVisual(st, "light", component, opts) end)
    end

    function world.fog(component, opts)
        if not alive() then return fail(id, "mod is disabled") end
        return onGameThread(function() return applyVisual(st, "fog", component, opts) end)
    end

    function world.setTimeScale(scale)
        if not alive() then return fail(id, "mod is disabled") end
        local n = tonumber(scale)
        if type(n) ~= "number" or n ~= n or n <= 0 then return fail(id, "setTimeScale needs a positive number") end
        if n < 0.01 then n = 0.01 elseif n > 20 then n = 20 end
        local w, gs = worldContext(), gameplayStatics()
        if not w then return fail(id, "no world context") end
        if not gs then return fail(id, "GameplayStatics unavailable") end
        local original = readGlobalDilation(gs, w)
        local ok, err = invoke(gs, "SetGlobalTimeDilation", w, n)
        if not ok then return fail(id, "setTimeScale: " .. tostring(err)) end
        if st.timeScale == nil then
            st.timeScale = { original = type(original) == "number" and original or 1.0, applied = n }
        else
            st.timeScale.applied = n
        end
        return true
    end

    function world.player()
        if not alive() then return nil end
        return playerPawn()
    end

    function world.setWalkSpeed(speed)
        if not alive() then return fail(id, "mod is disabled") end
        local n = tonumber(speed)
        if type(n) ~= "number" or n ~= n or n < 0 then return fail(id, "setWalkSpeed needs a number >= 0") end
        local pawn = playerPawn()
        if not valid(pawn) then return fail(id, "no player pawn") end
        local cm = read(pawn, "CharacterMovement")
        if not valid(cm) then local ok, c = invoke(pawn, "GetCharacterMovement"); if ok then cm = c end end
        if not valid(cm) then return fail(id, "pawn has no CharacterMovement") end
        local old = read(cm, "MaxWalkSpeed")
        local ok, err = write(cm, "MaxWalkSpeed", n)
        if not ok then return fail(id, "setWalkSpeed: " .. tostring(err)) end
        if st.walkSpeed == nil and type(old) == "number" then
            st.walkSpeed = { component = cm, original = old, applied = n }
        elseif st.walkSpeed then
            st.walkSpeed.applied = n
        end
        return true
    end

    function world.teleport(x, y, z)
        if not alive() then return fail(id, "mod is disabled") end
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
        local pawn = playerPawn()
        if not valid(pawn) then return nil end
        local ok, vec = invoke(pawn, "K2_GetActorLocation")
        if not ok then return nil end
        return vectorFrom(vec)
    end

    function world.freeCamera(on)
        if not alive() then return fail(id, "mod is disabled") end
        if type(on) ~= "boolean" then return fail(id, "freeCamera needs true or false") end
        local ok, err = freeCamera(st, on)
        if not ok then
            warnOnce(st, "freeCamera", "%s (untested path)", tostring(err))
            return false, err
        end
        return true
    end

    function world.hud(visible)
        if not alive() then return fail(id, "mod is disabled") end
        if type(visible) ~= "boolean" then return fail(id, "hud needs true or false") end
        local ok, err = hudApply(st, visible)
        if not ok then
            warnOnce(st, "hud", "%s (untested widget names)", tostring(err))
            return false, err
        end
        return true
    end

    function world.zone()
        if not alive() then return nil end
        return zoneNow()
    end

    -- on("interact", fn(pointId) -> false cancels) -> unsubscribe
    function world.on(name, fn)
        if name ~= "interact" then
            error("Mod.world.on: unknown event '" .. tostring(name) .. "' (known: interact)", 2)
        end
        local off = bus.on(name, function(pointId)
            if not alive() then return nil end
            return fn(pointId)
        end, id)
        ensureInteractHooks()
        return off
    end

    function fx.drunk(level)
        if not alive() then return fail(id, "mod is disabled") end
        local n, err = P.normalizeDrunkLevel(level)
        if n == nil then return fail(id, "drunk: " .. tostring(err)) end
        local count = applyDrunk(st, n)
        if count == 0 then
            warnOnce(st, "drunk", "no drunk-effect actor/material readable (untested names)")
            return false, "no drunk effect target found"
        end
        return true
    end

    function fx.postProcess(opts)
        if not alive() then return fail(id, "mod is disabled") end
        local norm, err = P.normalizePostProcess(opts)
        if not norm then return fail(id, "postProcess: " .. tostring(err)) end
        local ok, msg = applyPostProcess(st, norm)
        if not ok then
            warnOnce(st, "postProcess", "%s (untested camera settings)", tostring(msg))
            return false, msg
        end
        return true
    end

    -- Named convenience API over the same camera setting and ownership/restore path.
    function fx.motionBlur(onOrAmount)
        if onOrAmount == true then onOrAmount = 1 end
        if onOrAmount ~= false and type(onOrAmount) ~= "number" then
            return fail(id, "motionBlur expects true, false, or an amount from 0 to 1")
        end
        return fx.postProcess({ motionBlur = onOrAmount })
    end

    function fx.reset()
        if not alive() then return fail(id, "mod is disabled") end
        restoreFx(st)
        return true
    end

    local console = function(cmd)
        if not alive() then return fail(id, "mod is disabled") end
        if type(cmd) ~= "string" or cmd == "" then return fail(id, "console needs a non-empty string") end
        local ok, err = executeConsole(cmd)
        if not ok then return fail(id, "console: " .. tostring(err)) end
        info(id, "console command sent (shipping builds may ignore some commands)")
        return true
    end

    -- Restore on disable. Hooks and event subscriptions stay gated by alive().
    m.cleanups = m.cleanups or {}
    local cleanup = function()
        pcall(restoreFx, st)
        pcall(onGameThread, function() restoreVisuals(st) end)
        pcall(restoreWorld, st)
    end
    m.cleanups[#m.cleanups + 1] = cleanup

    return { world = world, fx = fx, console = console }
end

return M
