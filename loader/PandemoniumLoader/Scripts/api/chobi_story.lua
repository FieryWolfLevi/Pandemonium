-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.chobi_story: screen/CG layers, cut-ins, credits, lip-sync and voice effects.
--
-- Native subsystems wrapped here:
--   BCS_ChobiScreenImageSubsystem / BCS_ChobiScreenEffectSubsystem (Mod.cutscene, Mod.ui)
--   BCS_ChobiScreenFadeSubsystem / BCS_ChobiScreenFlashSubsystem
--   BCS_ChobiFullscreenFlipbookSubsystem / BCS_ChobiStaffRollSubsystem
--   BCS_TrickMovieFadeSubsystem / BCS_ChobiCommand_PlayFamTrickCutIn
--   BCS_FamLipSyncComponent (Mod.dialogue)
--   BCS_VoiceEffectSubsystem (Mod.audio)
--
-- Everything is fail-soft: missing engine classes, unavailable subsystems or invalid
-- options return nil, error instead of raising into the game. Owned overlays, timers,
-- subsystem ActiveWidget slots and voice-effect overrides are restored on explicit
-- stop and automatically when the mod is disabled.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}
M.apiVersion = require("core.version")

local PATHS = {
    subsystemLibrary = "/Script/Engine.Default__SubsystemBlueprintLibrary",
    widgetLibrary = "/Script/UMG.Default__WidgetBlueprintLibrary",
    gameplayStatics = "/Script/Engine.Default__GameplayStatics",
    userWidgetClass = "/Script/UMG.UserWidget",
    widgetTreeClass = "/Script/UMG.WidgetTree",
    canvasClass = "/Script/UMG.CanvasPanel",
    imageClass = "/Script/UMG.Image",
    screenImageSubsystem = "/Script/Bacchus.BCS_ChobiScreenImageSubsystem",
    screenEffectSubsystem = "/Script/Bacchus.BCS_ChobiScreenEffectSubsystem",
    screenFadeSubsystem = "/Script/Bacchus.BCS_ChobiScreenFadeSubsystem",
    screenFlashSubsystem = "/Script/Bacchus.BCS_ChobiScreenFlashSubsystem",
    fullscreenFlipbookSubsystem = "/Script/Bacchus.BCS_ChobiFullscreenFlipbookSubsystem",
    staffRollSubsystem = "/Script/Bacchus.BCS_ChobiStaffRollSubsystem",
    trickMovieFadeSubsystem = "/Script/Bacchus.BCS_TrickMovieFadeSubsystem",
    voiceEffectSubsystem = "/Script/Bacchus.BCS_VoiceEffectSubsystem",
    famLipSyncComponentClass = "/Script/Bacchus.BCS_FamLipSyncComponent",
    staffRollWidgetClass = "/Script/Bacchus.BCS_StaffRollWidget",
    playFamTrickCutInClass = "/Script/Bacchus.BCS_ChobiCommand_PlayFamTrickCutIn",
    scriptAssetClass = "/Script/ChobiScript.CBS_ScriptAsset",
    scriptInstanceClass = "/Script/ChobiScript.CBS_ScriptInstance",
    chobiContextClass = "/Script/Bacchus.BCS_ChobiContext",
    staffRollDataPath = "/Game/Bacchus/EventScript/StaffRoll/DA_StaffRoll.DA_StaffRoll",
}

-- Widget visibility values (ESlateVisibility): Visible = 0, Collapsed = 1, Hidden = 2,
-- HitTestInvisible = 3, SelfHitTestInvisible = 4. Overlays use SelfHitTestInvisible so
-- they never steal clicks from the game or other mod panels.
local VISIBLE_NOHIT = 4
local COLLAPSED = 1
local STEP_MS = 50

local NAMED_COLORS = {
    black = { 0, 0, 0, 1 },
    white = { 1, 1, 1, 1 },
    red = { 1, 0, 0, 1 },
    green = { 0, 1, 0, 1 },
    blue = { 0, 0, 1, 1 },
    yellow = { 1, 1, 0, 1 },
    clear = { 0, 0, 0, 0 },
}

---------------------------------------------------------------------------------------------------
-- pure helpers (unit tested without the game)
---------------------------------------------------------------------------------------------------

local function clamp(value, lo, hi)
    if value < lo then return lo end
    if value > hi then return hi end
    return value
end

local function finite(value, default)
    local n = tonumber(value)
    if not n or n ~= n or n == math.huge or n == -math.huge then return default end
    return n
end

function M.number(value, default, lo, hi)
    local n = finite(value, default)
    if lo ~= nil then n = math.max(lo, n) end
    if hi ~= nil then n = math.min(hi, n) end
    return n
end

function M.seconds(value, default, lo, hi)
    return M.number(value, default or 0.5, lo or 0, hi or 30)
end

-- Returns { r, g, b, a } with components in 0..1. Accepts "#rrggbb", "#rrggbbaa",
-- named colors, and { r/g/b/a } or { R/G/B/A } tables (0..1 or 0..255 components).
function M.normalizeColor(color, default)
    local d = default or NAMED_COLORS.black
    local out = { r = d[1] or 0, g = d[2] or 0, b = d[3] or 0, a = d[4] or 1 }
    if color == nil then return out end
    if type(color) == "string" then
        local named = NAMED_COLORS[color:lower()]
        if named then return { r = named[1], g = named[2], b = named[3], a = named[4] } end
        local hex = color:gsub("^#", "")
        if #hex == 6 or #hex == 8 then
            local r = tonumber(hex:sub(1, 2), 16)
            local g = tonumber(hex:sub(3, 4), 16)
            local b = tonumber(hex:sub(5, 6), 16)
            local a = #hex == 8 and tonumber(hex:sub(7, 8), 16) or 255
            if r and g and b and a then
                return { r = r / 255, g = g / 255, b = b / 255, a = a / 255 }
            end
        end
        return out
    end
    if type(color) ~= "table" then return out end
    local r = finite(color.r ~= nil and color.r or (color.R ~= nil and color.R or color[1]), out.r)
    local g = finite(color.g ~= nil and color.g or (color.G ~= nil and color.G or color[2]), out.g)
    local b = finite(color.b ~= nil and color.b or (color.B ~= nil and color.B or color[3]), out.b)
    local a = finite(color.a ~= nil and color.a or (color.A ~= nil and color.A or color[4]), out.a)
    if r > 1 or g > 1 or b > 1 or a > 1 then
        local bytes = r == math.floor(r) and g == math.floor(g) and b == math.floor(b) and a == math.floor(a)
        if bytes then r, g, b, a = r / 255, g / 255, b / 255, a / 255 end
    end
    return { r = clamp(r, 0, 1), g = clamp(g, 0, 1), b = clamp(b, 0, 1), a = clamp(a, 0, 1) }
end

-- Opacity (0..1) at elapsed seconds for a linear fade from `from` to `to` lasting `seconds`.
function M.opacityAt(elapsed, seconds, from, to)
    local a = clamp(finite(from, 0), 0, 1)
    local b = clamp(finite(to, 1), 0, 1)
    local d = finite(seconds, 0)
    if d <= 0 then return b end
    return a + (b - a) * clamp(finite(elapsed, 0) / d, 0, 1)
end

-- Frame state for a flipbook: returns 1-based frame index, elapsed frame time and done.
-- When loop is true the index wraps; otherwise it stops on the last frame and done is true.
function M.frameAt(elapsed, fps, count, loop)
    local n = math.max(1, math.floor(finite(count, 1)))
    local rate = M.number(fps, 24, 1, 120)
    local t = math.max(0, finite(elapsed, 0))
    local total = n / rate
    local done = (not loop) and t >= total
    local position = loop and (t % total) or math.min(t, total)
    local index = math.floor(position * rate) + 1
    if index > n then index = n end
    if index < 1 then index = 1 end
    return index, (index - 1) / rate, done
end

---------------------------------------------------------------------------------------------------
-- normalization (pure, returns nil, error on bad input)
---------------------------------------------------------------------------------------------------

local function asOptions(value)
    if value == nil then return {} end
    if type(value) == "string" then return { image = value } end
    if type(value) ~= "table" then return nil, "options must be a table or image path" end
    return value
end

local function checkCallback(value, name)
    if value ~= nil and type(value) ~= "function" then
        return nil, name .. " must be a function"
    end
    return true
end

local function normalizePoint(value)
    if type(value) ~= "table" then return { x = 0, y = 0 } end
    return {
        x = finite(value.x ~= nil and value.x or value.X, 0),
        y = finite(value.y ~= nil and value.y or value.Y, 0),
    }
end

function M.normalizeImageOptions(value)
    local o, err = asOptions(value)
    if not o then return nil, err end
    if o.image == nil and o.texture == nil then return nil, "screenImage needs an image path or texture" end
    if o.image ~= nil and type(o.image) ~= "string" and type(o.image) ~= "userdata" and type(o.image) ~= "table" then
        return nil, "image must be a path or texture"
    end
    for _, name in ipairs({ "onComplete", "onInterrupt" }) do
        local ok, cerr = checkCallback(o[name], name)
        if not ok then return nil, cerr end
    end
    return {
        kind = "image",
        image = o.image,
        texture = o.texture,
        opacity = M.number(o.opacity, 1, 0, 1),
        fadeIn = M.number(o.fadeIn, 0, 0, 30),
        fadeOut = M.number(o.fadeOut, 0, 0, 30),
        seconds = M.number(o.seconds ~= nil and o.seconds or o.duration, 0, 0, 300),
        height = M.number(o.height, 1, 0.01, 1),
        angle = finite(o.angle, 0),
        position = normalizePoint(o.position),
        zOrder = math.floor(M.number(o.zOrder ~= nil and o.zOrder or o.z, 10000, -100000, 100000)),
        context = o.context or o.world,
        world = o.world,
        gameInstance = o.gameInstance,
        onComplete = o.onComplete,
        onInterrupt = o.onInterrupt,
    }
end

function M.normalizeFadeOptions(value)
    local o
    if type(value) == "number" then o = { seconds = value }
    elseif value == nil then o = {}
    elseif type(value) == "table" then o = value
    else return nil, "fade options must be a table or seconds" end
    local to = M.number(o.to, 1, 0, 1)
    local from = M.number(o.from, 0, 0, 1)
    local hold = o.hold
    if hold == nil then hold = to > 0 end
    for _, name in ipairs({ "onComplete", "onInterrupt" }) do
        local ok, cerr = checkCallback(o[name], name)
        if not ok then return nil, cerr end
    end
    return {
        kind = "fade",
        from = from,
        to = to,
        hold = hold == true,
        seconds = M.number(o.seconds ~= nil and o.seconds or o.duration, 0.5, 0, 30),
        color = M.normalizeColor(o.color, NAMED_COLORS.black),
        zOrder = math.floor(M.number(o.zOrder ~= nil and o.zOrder or o.z, 10001, -100000, 100000)),
        context = o.context or o.world,
        world = o.world,
        gameInstance = o.gameInstance,
        onComplete = o.onComplete,
        onInterrupt = o.onInterrupt,
    }
end

function M.normalizeFlashOptions(value)
    local o
    if type(value) == "number" then o = { seconds = value }
    elseif value == nil then o = {}
    elseif type(value) == "table" then o = value
    else return nil, "flash options must be a table or seconds" end
    for _, name in ipairs({ "onComplete", "onInterrupt" }) do
        local ok, cerr = checkCallback(o[name], name)
        if not ok then return nil, cerr end
    end
    return {
        kind = "flash",
        seconds = M.number(o.seconds ~= nil and o.seconds or o.duration, 0.25, 0.01, 30),
        color = M.normalizeColor(o.color ~= nil and o.color or o.colour, NAMED_COLORS.white),
        opacity = M.number(o.opacity, 0.8, 0, 1),
        zOrder = math.floor(M.number(o.zOrder ~= nil and o.zOrder or o.z, 10002, -100000, 100000)),
        context = o.context or o.world,
        world = o.world,
        gameInstance = o.gameInstance,
        onComplete = o.onComplete,
        onInterrupt = o.onInterrupt,
    }
end

local function normalizeFrames(o)
    local frames = o.frames or o.images
    if frames == nil and o.image ~= nil then frames = { o.image } end
    if frames == nil and o.texture ~= nil then frames = { o.texture } end
    if type(frames) == "string" or type(frames) == "userdata" then frames = { frames } end
    if type(frames) ~= "table" or #frames == 0 then
        return nil, "at least one frame image or texture is required"
    end
    local out = {}
    for i, frame in ipairs(frames) do
        local t = type(frame)
        if t ~= "string" and t ~= "userdata" and t ~= "table" then
            return nil, "frame " .. tostring(i) .. " must be an image path or texture"
        end
        out[i] = frame
    end
    return out
end

local function commonTimedOptions(o, defaults)
    for _, name in ipairs({ "onComplete", "onInterrupt" }) do
        local ok, cerr = checkCallback(o[name], name)
        if not ok then return nil, cerr end
    end
    local fps = M.number(o.fps, 24, 1, 120)
    local loop = o.loop == true
    local seconds = o.seconds ~= nil and o.seconds or o.duration
    if seconds == nil and not loop then seconds = #defaults.frames / fps end
    seconds = M.number(seconds, loop and 0 or (#defaults.frames / fps), 0, 300)
    return {
        frames = defaults.frames,
        fps = fps,
        loop = loop,
        seconds = seconds,
        fadeIn = M.number(o.fadeIn, 0, 0, 30),
        fadeOut = M.number(o.fadeOut, 0, 0, 30),
        opacity = M.number(o.opacity, 1, 0, 1),
        height = M.number(o.height, 1, 0.01, 1),
        zOrder = math.floor(M.number(o.zOrder ~= nil and o.zOrder or o.z, 10003, -100000, 100000)),
        context = o.context or o.world,
        world = o.world,
        gameInstance = o.gameInstance,
        onComplete = o.onComplete,
        onInterrupt = o.onInterrupt,
    }
end

function M.normalizeFlipbookOptions(value)
    local o, err = asOptions(value)
    if not o then return nil, err end
    local frames, ferr = normalizeFrames(o)
    if not frames then return nil, ferr end
    local base, cerr = commonTimedOptions(o, { frames = frames })
    if not base then return nil, cerr end
    base.kind = "flipbook"
    return base
end

function M.normalizeCutInOptions(value)
    local o, err = asOptions(value)
    if not o then return nil, err end
    local frames, ferr = normalizeFrames(o)
    if not frames then return nil, ferr end
    local base, cerr = commonTimedOptions(o, { frames = frames })
    if not base then return nil, cerr end
    base.kind = "cutin"
    base.reason = type(o.reason) == "string" and o.reason ~= "" and o.reason or "cutin"
    base.collapse = o.collapse ~= false
    base.native = o.native
    base.table = o.table
    base.command = o.command
    if base.table ~= nil and type(base.table) ~= "table" and type(base.table) ~= "userdata" then
        return nil, "table must be an InstancedStruct value"
    end
    return base
end

function M.normalizeStaffRollOptions(value)
    local o
    if type(value) == "string" then o = { data = value }
    elseif value == nil then o = {}
    elseif type(value) == "table" then o = value
    else return nil, "staffRoll options must be a table or data asset path" end
    for _, name in ipairs({ "onComplete", "onInterrupt" }) do
        local ok, cerr = checkCallback(o[name], name)
        if not ok then return nil, cerr end
    end
    local data = o.data
    if data ~= nil and type(data) ~= "string" and type(data) ~= "userdata" and type(data) ~= "table" then
        return nil, "data must be a roll data asset or /Game/ path"
    end
    return {
        kind = "staffroll",
        data = data,
        dataPath = type(data) == "string" and data or PATHS.staffRollDataPath,
        seconds = M.number(o.seconds ~= nil and o.seconds or o.duration, 0, 0, 300),
        opacity = M.number(o.opacity, 1, 0, 1),
        zOrder = math.floor(M.number(o.zOrder ~= nil and o.zOrder or o.z, 10004, -100000, 100000)),
        context = o.context or o.world,
        world = o.world,
        gameInstance = o.gameInstance,
        onComplete = o.onComplete,
        onInterrupt = o.onInterrupt,
    }
end

function M.normalizeLipSyncOptions(value)
    if value == nil then value = {} end
    if type(value) ~= "table" then return nil, "lipSync options must be a table" end
    local o = value
    if o.movieName ~= nil and (type(o.movieName) ~= "string" or o.movieName == "") then
        return nil, "movieName must be a non-empty string"
    end
    if o.mouthTable ~= nil and type(o.mouthTable) ~= "string" and type(o.mouthTable) ~= "userdata" and type(o.mouthTable) ~= "table" then
        return nil, "mouthTable must be a data asset path or object"
    end
    if o.material ~= nil and type(o.material) ~= "userdata" and type(o.material) ~= "table" then
        return nil, "material must be a material object"
    end
    return {
        component = o.component,
        mouthTable = o.mouthTable,
        movieName = o.movieName,
        material = o.material,
        reset = o.reset ~= false,
        seconds = M.number(o.seconds, 0, 0, 300),
        context = o.context or o.world,
        world = o.world,
        gameInstance = o.gameInstance,
        onComplete = o.onComplete,
    }
end

---------------------------------------------------------------------------------------------------
-- engine access helpers (all fail-soft)
---------------------------------------------------------------------------------------------------

local function globalFn(name) return rawget(_G, name) end

local function staticFind(path)
    local f = globalFn("StaticFindObject")
    if type(f) ~= "function" then return nil end
    local ok, obj = pcall(f, path)
    return ok and obj or nil
end

local function staticConstruct(cls, outer, name)
    local f = globalFn("StaticConstructObject")
    if type(f) ~= "function" or cls == nil then return nil end
    local ok, obj
    if name ~= nil and type(globalFn("FName")) == "function" then
        local okN, fname = pcall(globalFn("FName"), name)
        ok, obj = pcall(f, cls, outer, okN and fname or name)
    else
        ok, obj = pcall(f, cls, outer)
    end
    return ok and obj or nil
end

local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function read(o, key)
    if o == nil then return nil end
    local ok, v = pcall(function() return o[key] end)
    return ok and v or nil
end

local function readMethod(o, key, ...)
    if o == nil then return false, nil end
    local ok, fn = pcall(function() return o[key] end)
    if not ok or type(fn) ~= "function" then return false, nil end
    local args = { ... }
    local n = select("#", ...)
    local callOk, res = pcall(function() return fn(o, table.unpack(args, 1, n)) end)
    return callOk, res
end

local function write(o, key, value)
    if o == nil then return false end
    local ok = pcall(function() o[key] = value end)
    return ok
end

local function objectKey(o)
    if o == nil then return nil end
    local ok, address = pcall(function() return o:GetAddress() end)
    if ok and address ~= nil then return address end
    return o
end

local function sameObject(a, b)
    if a == b then return true end
    if not (valid(a) and valid(b)) then return false end
    local ok1, a1 = pcall(function() return a:GetAddress() end)
    local ok2, a2 = pcall(function() return b:GetAddress() end)
    return ok1 and ok2 and a1 ~= nil and a1 == a2
end

local function makeName(value)
    if type(globalFn("FName")) == "function" then
        local ok, n = pcall(globalFn("FName"), value)
        if ok then return n end
    end
    return value
end

local function gameInstance(Mod)
    if Mod and type(Mod.find) == "function" then
        local ok, gi = pcall(Mod.find, "GameInstance")
        if ok and gi ~= nil then return gi end
    end
    local f = globalFn("FindFirstOf")
    if type(f) == "function" then
        local ok, gi = pcall(f, "GameInstance")
        if ok and gi ~= nil then return gi end
    end
    return nil
end

local function activeContext(Mod, opts)
    if type(opts) == "table" then
        local explicit = opts.context ~= nil and opts.context or opts.world
        if explicit ~= nil then return explicit end
    end
    local gs = staticFind(PATHS.gameplayStatics)
    local gi = gameInstance(Mod)
    if valid(gs) and valid(gi) then
        local ok, pc = pcall(function() return gs:GetPlayerController(gi, 0) end)
        if ok and valid(pc) then return pc end
    end
    local f = globalFn("FindFirstOf")
    if type(f) == "function" then
        for _, cls in ipairs({ "BP_PlayerController_MainGame_C", "BP_PlayerController_Boot_C", "PlayerController" }) do
            local ok, pc = pcall(f, cls)
            if ok and valid(pc) then return pc end
        end
        local ok, world = pcall(f, "World")
        if ok and valid(world) then return world end
    end
    return nil
end

local function worldSubsystem(clsPath, label, Mod, opts)
    local ctx = activeContext(Mod, opts)
    local lib = staticFind(PATHS.subsystemLibrary)
    local cls = staticFind(clsPath)
    if not valid(ctx) or not valid(lib) or not valid(cls) then
        return nil, label .. " unavailable"
    end
    local ok, sub = pcall(function() return lib:GetWorldSubsystem(ctx, cls) end)
    if ok and valid(sub) then return sub, nil end
    return nil, label .. " unavailable"
end

local function instanceSubsystem(clsPath, label, Mod, opts)
    local lib = staticFind(PATHS.subsystemLibrary)
    local cls = staticFind(clsPath)
    local gi = type(opts) == "table" and opts.gameInstance or nil
    if not valid(gi) then gi = gameInstance(Mod) end
    if not valid(lib) or not valid(cls) or not valid(gi) then
        return nil, label .. " unavailable"
    end
    local ok, sub = pcall(function() return lib:GetGameInstanceSubsystem(gi, cls) end)
    if ok and valid(sub) then return sub, nil end
    return nil, label .. " unavailable"
end

local function loadAsset(path)
    if type(path) ~= "string" then return path end
    local obj = staticFind(path)
    if valid(obj) then return obj end
    local f = globalFn("LoadAsset")
    if type(f) == "function" then
        local ok, loaded = pcall(f, path)
        if ok and loaded ~= nil then return loaded end
    end
    -- Also accept a package path without the object suffix (e.g. "/Game/.../DA_StaffRoll").
    if not path:find("%.") then
        local short = path:match("([^/]+)$")
        if short then
            local candidate = path .. "." .. short
            local found = staticFind(candidate)
            if valid(found) then return found end
            if type(f) == "function" then
                local ok, loaded = pcall(f, candidate)
                if ok and loaded ~= nil then return loaded end
            end
        end
    end
    return nil
end

local function resolveTexture(source, Mod)
    if source == nil then return nil, "no image" end
    if type(source) ~= "string" then return source end
    if source:sub(1, 1) == "/" then
        local asset = loadAsset(source)
        if asset ~= nil then return asset end
        return nil, "texture asset unavailable: " .. source
    end
    if Mod and Mod.assets and type(Mod.assets.texture) == "function" then
        local ok, tex, err = pcall(Mod.assets.texture, source)
        if ok and tex ~= nil then return tex end
        return nil, tostring(err or ("texture unavailable: " .. source))
    end
    return nil, "Mod.assets.texture is unavailable"
end

local function linearColor(c)
    return { R = c.r, G = c.g, B = c.b, A = c.a }
end

-- Builds one owned full-screen UMG overlay. Returns widget, image and error.
local function buildOverlay(Mod, opts, texture, color, initialOpacity)
    local ctx = activeContext(Mod, opts)
    local pc = nil
    local gs = staticFind(PATHS.gameplayStatics)
    local gi = gameInstance(Mod)
    if valid(gs) and valid(gi) then
        local ok, p = pcall(function() return gs:GetPlayerController(gi, 0) end)
        if ok and valid(p) then pc = p end
    end
    local lib = staticFind(PATHS.widgetLibrary)
    local userWidgetClass = staticFind(PATHS.userWidgetClass)
    local treeClass = staticFind(PATHS.widgetTreeClass)
    local canvasClass = staticFind(PATHS.canvasClass)
    local imageClass = staticFind(PATHS.imageClass)
    if not valid(ctx) or not valid(lib) or not valid(userWidgetClass) then
        return nil, nil, "UMG widget creation is unavailable"
    end
    local okH, host = pcall(function() return lib:Create(ctx, userWidgetClass, pc) end)
    if not okH or not valid(host) then return nil, nil, "could not create the screen overlay" end
    local tree = staticConstruct(treeClass, host, "PndmStoryTree")
    local canvas = staticConstruct(canvasClass, tree, "PndmStoryCanvas")
    local image = staticConstruct(imageClass, tree, "PndmStoryImage")
    if not (valid(tree) and valid(canvas) and valid(image)) then
        return nil, nil, "could not build the screen overlay widgets"
    end
    write(host, "WidgetTree", tree)
    write(tree, "RootWidget", canvas)
    if texture ~= nil then
        local okT = pcall(function() image:SetBrushFromTexture(texture, false) end)
        if not okT then return nil, nil, "could not apply the overlay texture" end
    end
    if color ~= nil then
        pcall(function() image:SetColorAndOpacity(linearColor(color)) end)
    end
    local okSlot, slot = pcall(function() return canvas:AddChildToCanvas(image) end)
    if not okSlot then return nil, nil, "could not add the overlay image to its canvas" end
    if valid(slot) then
        pcall(function() slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } }) end)
        pcall(function() slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 }) end)
    end
    pcall(function() host:SetVisibility(VISIBLE_NOHIT) end)
    pcall(function() host:SetRenderOpacity(clamp(initialOpacity or 1, 0, 1)) end)
    local okAdd = pcall(function() host:AddToViewport(opts.zOrder or 10000) end)
    if not okAdd then return nil, nil, "could not add the screen overlay to the viewport" end
    return host, image, nil
end

local function removeWidget(widget)
    if not valid(widget) then return true end
    local ok = pcall(function() widget:RemoveFromParent() end)
    if not ok then pcall(function() widget:SetVisibility(COLLAPSED) end) end
    return ok
end

-- Tracks the ActiveWidget chain of overlays created by this module. Widgets are keyed by
-- their stable UObject address because live property reads can return different Lua wrappers
-- for the same widget. Entries let nested overlays skip already-finished layers when they
-- restore in a different order than they were started.
local widgetHistory = {}

local function historyEntry(widget, sub)
    local key, subKey = objectKey(widget), objectKey(sub)
    if key == nil or subKey == nil then return nil end
    local history = widgetHistory[key]
    return history and history[subKey] or nil
end

local function setActive(sub, widget)
    if not valid(sub) then return nil end
    local previous = read(sub, "ActiveWidget")
    write(sub, "ActiveWidget", widget)
    if widget ~= nil then
        local key, subKey = objectKey(widget), objectKey(sub)
        if key ~= nil and subKey ~= nil then
            local history = widgetHistory[key]
            if history == nil then history = {}; widgetHistory[key] = history end
            history[subKey] = { previous = previous, active = true }
        end
    end
    return previous
end

local function restoreActive(sub, widget, previous)
    if not valid(sub) then return true end
    local current = read(sub, "ActiveWidget")
    if not sameObject(current, widget) then
        -- Another owner changed ActiveWidget while this layer was active; leave it alone.
        return true
    end
    local seen = {}
    while previous ~= nil and not seen[objectKey(previous)] do
        seen[objectKey(previous)] = true
        local entry = historyEntry(previous, sub)
        if entry ~= nil and entry.active == false then
            previous = entry.previous
        else
            break
        end
    end
    return write(sub, "ActiveWidget", previous)
end

local function schedule(Mod, ms, fn)
    if Mod and Mod.timer and type(Mod.timer.after) == "function" then
        local ok, handle = pcall(Mod.timer.after, ms, fn)
        if ok then return handle end
    end
    local delay = globalFn("ExecuteWithDelay")
    if type(delay) == "function" then
        local ok = pcall(delay, ms, fn)
        if ok then return nil end
    end
    return nil
end

local function cancelTimer(handle)
    if handle ~= nil then
        if type(handle) == "table" and type(handle.cancel) == "function" then
            pcall(handle.cancel, handle)
        elseif type(handle) == "function" then
            pcall(handle)
        end
    end
end

local function resetPosition(widget, opts)
    if not valid(widget) then return end
    local pos = opts.position or { x = 0, y = 0 }
    pcall(function() widget:SetRenderTranslation({ X = pos.x, Y = pos.y }) end)
    if opts.angle and opts.angle ~= 0 then
        pcall(function() widget:SetRenderTransformAngle(opts.angle) end)
    end
end

---------------------------------------------------------------------------------------------------
-- shared voice-effect ownership (per native subsystem, not per mod facade)
---------------------------------------------------------------------------------------------------

-- One group per native BCS_VoiceEffectSubsystem instance. Handles hold tokens on
-- the group's ordered stack so overlapping owners (including identical profile
-- names and multiple handles from one mod) restore out of order correctly.
-- Weak keys avoid keeping stale UObject wrappers alive; handles keep the wrapper
-- they operate on alive for their lifetime.
local voiceGroups = setmetatable({}, { __mode = "k" })

local function readVoiceEffect(sub)
    local ok, value = pcall(function()
        local result = sub:GetVoiceEffect()
        if result == nil then return nil end
        local text = tostring(result)
        if text == "" or text == "None" then return nil end
        return text
    end)
    if not ok then return nil, false end
    return value, true
end

local function writeVoiceEffect(sub, profile, fade)
    local ok, result = pcall(function()
        if profile == nil then
            return sub:ClearVoiceEffectOverride(fade)
        end
        return sub:SetVoiceEffect(profile, fade)
    end)
    -- A void native function returns nil; explicit false is a failure.
    return ok and result ~= false
end

local function voiceTop(group)
    return group.stack[#group.stack]
end

local function retireVoiceGroup(group)
    for i = #group.stack, 1, -1 do
        local token = group.stack[i]
        token.released = true
        token.group = nil
        group.stack[i] = nil
    end
    group.baseline = nil
end

local function forgetVoiceGroup(group)
    retireVoiceGroup(group)
    for key, candidate in pairs(voiceGroups) do
        if candidate == group then voiceGroups[key] = nil end
    end
end

local function lookupVoiceGroup(sub)
    local existing = voiceGroups[sub]
    if existing then
        local known = existing.subsystem
        if valid(known) and sameObject(known, sub) then return existing end
        -- The wrapper key was invalidated or no longer names this live object.
        forgetVoiceGroup(existing)
    end
    -- Some bridges return distinct Lua wrappers for the same live native
    -- object. Match them by live-object identity, never by a name or path.
    for other, candidate in pairs(voiceGroups) do
        if valid(other) and sameObject(other, sub) then
            voiceGroups[sub] = candidate
            return candidate
        end
    end
    return nil
end

local function voiceGroupFor(sub)
    local existing = lookupVoiceGroup(sub)
    if existing then return existing end
    local group = {
        subsystem = sub,
        stack = {},
        baseline = nil,
        busy = false,
    }
    voiceGroups[sub] = group
    return group
end

local function observeVoice(group, sub)
    local current, readable = readVoiceEffect(sub)
    if not readable then return nil, false end
    local top = voiceTop(group)
    if top and current ~= top.profile then
        -- An observable non-managed change starts a new ownership epoch:
        -- old tokens must never regain authority via a later matching value.
        retireVoiceGroup(group)
    end
    return current, true
end

local function unlinkVoiceAt(group, index)
    local token = table.remove(group.stack, index)
    if token then
        token.group = nil
        token.released = true
    end
    return token
end

local function settleVoice(group, sub)
    while true do
        local top = voiceTop(group)
        if not top or not top.released then break end
        if not valid(sub) then
            retireVoiceGroup(group)
            return true
        end
        local current, readable = readVoiceEffect(sub)
        if not readable then
            retireVoiceGroup(group)
            return false, "could not read the active voice effect during cleanup"
        end
        if current ~= top.profile then
            -- External takeover while our owner was installed: preserve it.
            retireVoiceGroup(group)
            return true
        end
        local fade = top.fade
        -- Released owners are never restoration targets; drop consecutive released tops.
        repeat
            unlinkVoiceAt(group, #group.stack)
            top = voiceTop(group)
        until not top or not top.released
        local target = top and top.profile or group.baseline
        if current ~= target then
            if not valid(sub) then
                retireVoiceGroup(group)
                return true
            end
            local written = writeVoiceEffect(sub, target, fade)
            local restored, restoreReadable = readVoiceEffect(sub)
            if not written or not restoreReadable or restored ~= target then
                -- Do not keep a completed owner in the chain or let a lower
                -- owner overwrite an uncertain native state later.
                retireVoiceGroup(group)
                if not restoreReadable then
                    return false, "could not read back the restored voice effect"
                end
                if target == nil then
                    if not written then
                        return false, "could not clear the voice effect override"
                    end
                    return false, "voice effect override did not clear"
                end
                if not written then
                    return false, "could not restore voice effect profile " .. tostring(target)
                end
                return false, "voice effect restore did not take effect"
            end
        end
    end
    -- Releasing a covered owner never touches native state.
    for i = #group.stack, 1, -1 do
        if group.stack[i].released then unlinkVoiceAt(group, i) end
    end
    if #group.stack == 0 then group.baseline = nil end
    return true
end

local function voiceTurn(sub, operation, existingGroup)
    if not valid(sub) then
        if existingGroup then forgetVoiceGroup(existingGroup) end
        return nil, "voice effect subsystem is no longer valid"
    end
    local group = existingGroup or voiceGroupFor(sub)
    if group.busy then
        return nil, "voice effect operation already in progress"
    end
    group.busy = true
    local ok, result, detail = pcall(function()
        local value, message = operation(group)
        local settled, err = settleVoice(group, sub)
        if not settled then
            if not value and message then
                return nil, tostring(message) .. "; " .. tostring(err)
            end
            return nil, err
        end
        return value, message
    end)
    group.busy = false
    if not ok then
        forgetVoiceGroup(group)
        return nil, tostring(result)
    end
    if #group.stack == 0 and not voiceGroups[sub] then
        -- forgotten by an error path; nothing else to clean up
    elseif #group.stack == 0 then
        -- Keep the now-empty group for reuse only while the subsystem is valid.
        if not valid(sub) then forgetVoiceGroup(group) end
    end
    return result, detail
end

local function releaseVoice(sub, token)
    local group = token.group
    if not group then return true end
    token.released = true
    if group.busy then
        -- The outer turn owns native mutation and settles this release on return.
        return true, "voice effect release queued"
    end
    if not valid(sub) then
        forgetVoiceGroup(group)
        return true
    end
    local ok, err = voiceTurn(sub, function(currentGroup)
        if voiceTop(currentGroup) ~= token then
            -- Covered release does not write; still detect an external takeover.
            local _, readable = observeVoice(currentGroup, sub)
            if not readable then
                return nil, "could not read the active voice effect during cleanup"
            end
        end
        return true
    end, group)
    if not ok then return false, err end
    return true
end

local function monitoredVoiceEffect(sub)
    local group = lookupVoiceGroup(sub)
    if group and group.busy then
        -- A native callback may query state during a write; do not classify the
        -- intermediate value as an external takeover.
        return readVoiceEffect(sub)
    end
    local ok, current = voiceTurn(sub, function(currentGroup)
        local value, readable = observeVoice(currentGroup, sub)
        if not readable then
            return nil, "could not read the active voice effect"
        end
        return true, value
    end)
    if not ok then return nil, false end
    return current, true
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------

function M.forMod(m, api, Mod)
    local id = type(m) == "table" and m.id or "?"
    local alive = m == nil and function() return true end or ownership.aliveFn(m)
    local activeHandles = {}
    local activeLip = nil
    local nextId = 0

    local function warn(what, fmt, ...)
        local message = string.format(fmt, ...)
        if Mod and Mod.log and type(Mod.log.warn) == "function" then
            Mod.log.warn("[%s] %s: %s", what, id, message)
        else
            pcall(log.modWarn, id, "[%s] %s", what, message)
        end
        return nil, message
    end

    local function fail(what, message)
        return warn(what, "%s", message)
    end

    local function removeActive(handle)
        for i = #activeHandles, 1, -1 do
            if activeHandles[i] == handle then table.remove(activeHandles, i); break end
        end
    end

    local function makeHandle(kind, fields, finish)
        nextId = nextId + 1
        local handle = {
            id = nextId,
            kind = kind,
            active = true,
            completed = false,
            reason = nil,
            onCompleteList = {},
            onInterruptList = {},
            widget = fields.widget,
            image = fields.image,
            subsystem = fields.subsystem,
            previousActive = fields.previousActive,
            previousMouthTable = fields.previousMouthTable,
            previousMovieName = fields.previousMovieName,
            timer = nil,
        }
        handle._finish = finish
        local function complete(completed, reason)
            if not handle.active and handle.completed then return false end
            if handle.completed then return false end
            handle.completed = true
            handle.active = false
            handle.completedOk = completed == true
            handle.reason = reason
            cancelTimer(handle.timer)
            handle.timer = nil
            if handle.widget ~= nil then
                local history = widgetHistory[objectKey(handle.widget)]
                if history ~= nil then
                    for _, entry in pairs(history) do entry.active = false end
                end
            end
            removeActive(handle)
            if handle.cleanupEntry then
                pcall(ownership.removeCleanup, m, handle.cleanupEntry)
                handle.cleanupEntry = nil
            end
            local ok, r1, r2 = pcall(finish, completed == true, reason)
            local detail = r2
            local cleanupOk = ok and r1 ~= false
            if not ok then
                detail = tostring(r1)
            elseif r1 == false then
                detail = tostring(r2 or "cleanup failed")
            end
            if not cleanupOk then
                if Mod and Mod.log and type(Mod.log.error) == "function" then
                    Mod.log.error("[%s] %s cleanup failed: %s", id, kind, tostring(detail))
                else
                    pcall(log.modError, id, "[%s] %s cleanup failed: %s", id, kind, tostring(detail))
                end
            end
            for _, fn in ipairs(handle.onCompleteList) do
                local cok, cerr = pcall(fn, completed == true, reason)
                if not cok and Mod and Mod.log then pcall(Mod.log.error, "[%s] onComplete error: %s", id, tostring(cerr)) end
            end
            if not completed then
                for _, fn in ipairs(handle.onInterruptList) do
                    local cok, cerr = pcall(fn, reason)
                    if not cok and Mod and Mod.log then pcall(Mod.log.error, "[%s] onInterrupt error: %s", id, tostring(cerr)) end
                end
            end
            if cleanupOk then return true, detail end
            return false, detail
        end
        function handle:isActive() return self.active == true end
        function handle:stop(reason)
            if not self.active then return false end
            return complete(false, reason or "stopped")
        end
        function handle:skip() return self:stop("skipped") end
        function handle:interrupt(reason) return self:stop(reason or "interrupted") end
        function handle:onComplete(fn)
            if type(fn) ~= "function" then return self end
            if self.completed then pcall(fn, self.completedOk == true, self.reason)
            else self.onCompleteList[#self.onCompleteList + 1] = fn end
            return self
        end
        function handle:onInterrupt(fn)
            if type(fn) ~= "function" then return self end
            if self.completed and self.completedOk ~= true then pcall(fn, self.reason)
            elseif not self.completed then self.onInterruptList[#self.onInterruptList + 1] = fn end
            return self
        end
        handle.complete = complete
        activeHandles[#activeHandles + 1] = handle
        handle.cleanupEntry = ownership.defer(m, "chobi " .. kind, function()
            if handle.active then
                local ok, err = handle:stop("modDisabled")
                if not ok then return false, err end
            end
            return true
        end)
        return handle
    end

    local function ticker(handle, opts, update, onDone)
        local elapsed = 0
        local stopped = false
        update(0, 0)
        local function step()
            if not handle.active or stopped then return end
            local dt = STEP_MS / 1000
            elapsed = elapsed + dt
            local done = onDone(elapsed)
            if not handle.active or stopped then return end
            update(elapsed, dt)
            if done then
                if opts.hold then return end
                handle.complete(true, nil)
                return
            end
            handle.timer = schedule(Mod, STEP_MS, step)
        end
        handle.timer = schedule(Mod, STEP_MS, step)
        return function() stopped = true end
    end

    -----------------------------------------------------------------------------------------------
    -- screen layers
    -----------------------------------------------------------------------------------------------

    local function screenImage(value)
        if not alive() then return nil, "mod is disabled" end
        local opts, err = M.normalizeImageOptions(value)
        if not opts then return fail("screenImage", err) end
        local imageSub, ierr = worldSubsystem(PATHS.screenImageSubsystem, "BCS_ChobiScreenImageSubsystem", Mod, opts)
        if not imageSub then return fail("screenImage", ierr) end
        local effectSub = worldSubsystem(PATHS.screenEffectSubsystem, "BCS_ChobiScreenEffectSubsystem", Mod, opts)
        local texture, terr = resolveTexture(opts.texture ~= nil and opts.texture or opts.image, Mod)
        if texture == nil then return fail("screenImage", terr or "texture unavailable") end
        local widget, image, werr = buildOverlay(Mod, opts, texture, nil, opts.fadeIn > 0 and 0 or opts.opacity)
        if not widget then return fail("screenImage", werr) end
        local previous = setActive(imageSub, widget)
        local previousEffect = effectSub and setActive(effectSub, widget) or nil
        resetPosition(widget, opts)

        local handle
        local function cleanup()
            removeWidget(widget)
            restoreActive(imageSub, widget, previous)
            if effectSub then restoreActive(effectSub, widget, previousEffect) end
        end
        handle = makeHandle("image", {
            widget = widget, image = image, subsystem = imageSub, previousActive = previous,
            previousMouthTable = previousEffect,
        }, cleanup)
        handle:onComplete(opts.onComplete)
        handle:onInterrupt(opts.onInterrupt)

        local function update(elapsed)
            local alpha = opts.opacity
            if opts.fadeIn > 0 and elapsed < opts.fadeIn then
                alpha = opts.opacity * M.opacityAt(elapsed, opts.fadeIn, 0, 1)
            elseif opts.fadeOut > 0 and opts.seconds > 0 and elapsed > opts.seconds - opts.fadeOut then
                alpha = opts.opacity * M.opacityAt(elapsed, opts.fadeOut, 1, 0)
            end
            pcall(function() if valid(widget) then widget:SetRenderOpacity(clamp(alpha, 0, 1)) end end)
        end

        if opts.fadeIn > 0 or opts.fadeOut > 0 or opts.seconds > 0 then
            ticker(handle, { hold = opts.seconds <= 0 }, update, function(elapsed)
                return opts.seconds > 0 and elapsed >= opts.seconds
            end)
        else
            pcall(function() widget:SetRenderOpacity(opts.opacity) end)
        end
        return handle
    end

    local function fade(value)
        if not alive() then return nil, "mod is disabled" end
        local opts, err = M.normalizeFadeOptions(value)
        if not opts then return fail("fade", err) end
        local fadeSub, ferr = worldSubsystem(PATHS.screenFadeSubsystem, "BCS_ChobiScreenFadeSubsystem", Mod, opts)
        if not fadeSub then return fail("fade", ferr) end
        local effectSub = worldSubsystem(PATHS.screenEffectSubsystem, "BCS_ChobiScreenEffectSubsystem", Mod, opts)
        local widget, image, werr = buildOverlay(Mod, opts, nil, opts.color, opts.from)
        if not widget then return fail("fade", werr) end
        local previous = effectSub and setActive(effectSub, widget) or nil

        local function cleanup()
            removeWidget(widget)
            if effectSub then restoreActive(effectSub, widget, previous) end
        end
        local handle = makeHandle("fade", {
            widget = widget, image = image, subsystem = fadeSub, previousActive = nil, previousMouthTable = previous,
        }, cleanup)
        handle.effectSubsystem = effectSub
        handle.fadeSubsystem = fadeSub
        handle:onComplete(opts.onComplete)
        handle:onInterrupt(opts.onInterrupt)

        if opts.seconds <= 0 then
            pcall(function() widget:SetRenderOpacity(opts.to) end)
            if not opts.hold then handle.complete(true, nil) end
            return handle
        end
        ticker(handle, { hold = opts.hold }, function(elapsed)
            local alpha = M.opacityAt(elapsed, opts.seconds, opts.from, opts.to)
            pcall(function() if valid(widget) then widget:SetRenderOpacity(alpha) end end)
        end, function(elapsed)
            return elapsed >= opts.seconds
        end)
        return handle
    end

    local function flash(value)
        if not alive() then return nil, "mod is disabled" end
        local opts, err = M.normalizeFlashOptions(value)
        if not opts then return fail("flash", err) end
        local flashSub, ferr = worldSubsystem(PATHS.screenFlashSubsystem, "BCS_ChobiScreenFlashSubsystem", Mod, opts)
        if not flashSub then return fail("flash", ferr) end
        local effectSub = worldSubsystem(PATHS.screenEffectSubsystem, "BCS_ChobiScreenEffectSubsystem", Mod, opts)
        local widget, image, werr = buildOverlay(Mod, opts, nil, opts.color, opts.opacity)
        if not widget then return fail("flash", werr) end
        local previous = effectSub and setActive(effectSub, widget) or nil

        local function cleanup()
            removeWidget(widget)
            if effectSub then restoreActive(effectSub, widget, previous) end
        end
        local handle = makeHandle("flash", {
            widget = widget, image = image, subsystem = flashSub, previousMouthTable = previous,
        }, cleanup)
        handle.effectSubsystem = effectSub
        handle.flashSubsystem = flashSub
        handle:onComplete(opts.onComplete)
        handle:onInterrupt(opts.onInterrupt)
        ticker(handle, { hold = false }, function(elapsed)
            local alpha = M.opacityAt(elapsed, opts.seconds, opts.opacity, 0)
            pcall(function() if valid(widget) then widget:SetRenderOpacity(alpha) end end)
        end, function(elapsed)
            return elapsed >= opts.seconds
        end)
        return handle
    end

    local function flipbook(value)
        if not alive() then return nil, "mod is disabled" end
        local opts, err = M.normalizeFlipbookOptions(value)
        if not opts then return fail("flipbook", err) end
        local flipSub, ferr = worldSubsystem(PATHS.fullscreenFlipbookSubsystem, "BCS_ChobiFullscreenFlipbookSubsystem", Mod, opts)
        if not flipSub then return fail("flipbook", ferr) end
        local textures = {}
        for i, src in ipairs(opts.frames) do
            local tex, terr = resolveTexture(src, Mod)
            if tex == nil then return fail("flipbook", "frame " .. i .. ": " .. tostring(terr or "texture unavailable")) end
            textures[i] = tex
        end
        local widget, image, werr = buildOverlay(Mod, opts, textures[1], nil, opts.fadeIn > 0 and 0 or opts.opacity)
        if not widget then return fail("flipbook", werr) end
        local previous = setActive(flipSub, widget)
        resetPosition(widget, opts)
        local lastIndex = 1
        local handle
        local function cleanup()
            removeWidget(widget)
            restoreActive(flipSub, widget, previous)
        end
        handle = makeHandle("flipbook", { widget = widget, image = image, subsystem = flipSub, previousActive = previous }, cleanup)
        handle:onComplete(opts.onComplete)
        handle:onInterrupt(opts.onInterrupt)
        local total = #textures / opts.fps
        ticker(handle, { hold = opts.loop and opts.seconds <= 0 }, function(elapsed)
            local index, _, finished = M.frameAt(elapsed, opts.fps, #textures, opts.loop)
            if index ~= lastIndex then
                lastIndex = index
                pcall(function() if valid(image) then image:SetBrushFromTexture(textures[index], false) end end)
            end
            local alpha = opts.opacity
            if opts.fadeIn > 0 and elapsed < opts.fadeIn then
                alpha = opts.opacity * M.opacityAt(elapsed, opts.fadeIn, 0, 1)
            elseif opts.fadeOut > 0 and opts.seconds > opts.fadeOut and elapsed > opts.seconds - opts.fadeOut then
                alpha = opts.opacity * M.opacityAt(opts.seconds - elapsed, opts.fadeOut, 1, 0)
            end
            pcall(function() if valid(widget) then widget:SetRenderOpacity(clamp(alpha, 0, 1)) end end)
            return finished
        end, function(elapsed)
            if opts.seconds > 0 then return elapsed >= opts.seconds end
            if opts.loop then return false end
            return elapsed >= total
        end)
        return handle
    end

    local function staffRoll(value)
        if not alive() then return nil, "mod is disabled" end
        local opts, err = M.normalizeStaffRollOptions(value)
        if not opts then return fail("staffRoll", err) end
        local staffSub, serr = worldSubsystem(PATHS.staffRollSubsystem, "BCS_ChobiStaffRollSubsystem", Mod, opts)
        if not staffSub then return fail("staffRoll", serr) end
        local ctx = activeContext(Mod, opts)
        local lib = staticFind(PATHS.widgetLibrary)
        local widgetClass = staticFind(PATHS.staffRollWidgetClass)
        local dataAsset = opts.data
        if type(dataAsset) == "string" then dataAsset = loadAsset(dataAsset) end
        if dataAsset == nil then dataAsset = loadAsset(opts.dataPath) end
        if not valid(ctx) or not valid(lib) or not valid(widgetClass) then
            return fail("staffRoll", "credits widget class is unavailable")
        end
        if dataAsset == nil then return fail("staffRoll", "staff-roll data asset is unavailable") end
        local pc = nil
        local gs = staticFind(PATHS.gameplayStatics)
        local gi = gameInstance(Mod)
        if valid(gs) and valid(gi) then
            local ok, p = pcall(function() return gs:GetPlayerController(gi, 0) end)
            if ok and valid(p) then pc = p end
        end
        local ok, widget = pcall(function() return lib:Create(ctx, widgetClass, pc) end)
        if not ok or not valid(widget) then return fail("staffRoll", "could not create the credits widget") end
        write(widget, "RollData", dataAsset)
        pcall(function() widget:SetVisibility(VISIBLE_NOHIT) end)
        pcall(function() widget:SetRenderOpacity(opts.opacity) end)
        local okAdd = pcall(function() widget:AddToViewport(opts.zOrder) end)
        if not okAdd then return fail("staffRoll", "could not add the credits widget to the viewport") end
        local previous = setActive(staffSub, widget)
        local handle
        local function cleanup()
            removeWidget(widget)
            restoreActive(staffSub, widget, previous)
        end
        handle = makeHandle("staffroll", { widget = widget, subsystem = staffSub, previousActive = previous }, cleanup)
        handle.data = dataAsset
        handle:onComplete(opts.onComplete)
        handle:onInterrupt(opts.onInterrupt)
        if opts.seconds > 0 then
            handle.timer = schedule(Mod, math.floor(opts.seconds * 1000), function()
                if handle.active then handle.complete(true, nil) end
            end)
        end
        return handle
    end

    -----------------------------------------------------------------------------------------------
    -- cut-ins (BCS_TrickMovieFadeSubsystem + BCS_ChobiCommand_PlayFamTrickCutIn)
    -----------------------------------------------------------------------------------------------

    local function collapseWhenBlack(widget, opts)
        local trickSub, err = worldSubsystem(PATHS.trickMovieFadeSubsystem, "BCS_TrickMovieFadeSubsystem", Mod, opts)
        if not trickSub then return fail("collapseWhenBlack", err) end
        local target = widget
        if target == nil then
            for i = #activeHandles, 1, -1 do
                if activeHandles[i].kind == "cutin" and activeHandles[i].widget ~= nil then
                    target = activeHandles[i].widget
                    break
                end
            end
        end
        if target == nil then return fail("collapseWhenBlack", "no widget to collapse") end
        local ctx = activeContext(Mod, opts)
        if not valid(ctx) then return fail("collapseWhenBlack", "no world context") end
        local ok = pcall(function() trickSub:CollapseWidgetWhenBlack(ctx, target) end)
        if not ok then return fail("collapseWhenBlack", "BCS_TrickMovieFadeSubsystem:CollapseWidgetWhenBlack failed") end
        return true
    end

    local function startNativeCutIn(opts)
        if opts.command ~= nil or opts.table ~= nil then
            local outer = gameInstance(Mod) or activeContext(Mod, opts)
            local command = opts.command
            if not valid(command) then
                local cls = staticFind(PATHS.playFamTrickCutInClass)
                if not valid(cls) then return nil, "BCS_ChobiCommand_PlayFamTrickCutIn unavailable" end
                command = staticConstruct(cls, outer, "PndmFamTrickCutIn")
                if not valid(command) then return nil, "could not create the cut-in command" end
            end
            if opts.table ~= nil and not write(command, "Table", opts.table) then
                return nil, "could not set the cut-in table"
            end
            local assetClass = staticFind(PATHS.scriptAssetClass)
            local instanceClass = staticFind(PATHS.scriptInstanceClass)
            local contextClass = staticFind(PATHS.chobiContextClass)
            if not valid(assetClass) or not valid(instanceClass) then
                return nil, "ChobiScript runtime is unavailable"
            end
            local asset = staticConstruct(assetClass, outer, "PndmCutInScript")
            if not valid(asset) then return nil, "could not create the cut-in script asset" end
            local arr = read(asset, "Commands")
            if arr == nil then return nil, "cut-in script commands are unavailable" end
            local okAdd = pcall(function() arr:Add(command) end)
            if not okAdd then return nil, "could not add the cut-in command to the script" end
            local contextObject = nil
            if valid(contextClass) then
                contextObject = staticConstruct(contextClass, outer, "PndmCutInContext")
                if valid(contextObject) then pcall(function() contextObject:Initialize(activeContext(Mod, opts), nil) end) end
            end
            local instance = staticConstruct(instanceClass, outer, "PndmCutInInstance")
            if not valid(instance) then return nil, "could not create the cut-in script instance" end
            local okStart, started = pcall(function() return instance:Start(asset, contextObject) end)
            if not okStart or started == false then return nil, "could not start the native cut-in command" end
            return { command = command, asset = asset, instance = instance, context = contextObject }
        end
        return {}
    end

    local function cutIn(value)
        if not alive() then return nil, "mod is disabled" end
        local opts, err = M.normalizeCutInOptions(value)
        if not opts then return fail("cutIn", err) end
        local trickSub, terr = worldSubsystem(PATHS.trickMovieFadeSubsystem, "BCS_TrickMovieFadeSubsystem", Mod, opts)
        if not trickSub then return fail("cutIn", terr) end
        local flipSub, ferr = worldSubsystem(PATHS.fullscreenFlipbookSubsystem, "BCS_ChobiFullscreenFlipbookSubsystem", Mod, opts)
        if not flipSub then return fail("cutIn", ferr) end

        local textures = {}
        for i, src in ipairs(opts.frames) do
            local tex, xerr = resolveTexture(src, Mod)
            if tex == nil then return fail("cutIn", "frame " .. i .. ": " .. tostring(xerr or "texture unavailable")) end
            textures[i] = tex
        end
        local ctx = activeContext(Mod, opts)
        if not valid(ctx) then return fail("cutIn", "no world context") end
        local widget, image, werr = buildOverlay(Mod, opts, textures[1], nil, opts.fadeIn > 0 and 0 or opts.opacity)
        if not widget then return fail("cutIn", werr) end
        local previous = setActive(flipSub, widget)
        resetPosition(widget, opts)
        local okRequest = pcall(function() trickSub:RequestTrickMovieFadeIn(ctx, opts.reason) end)
        if not okRequest then
            removeWidget(widget)
            restoreActive(flipSub, widget, previous)
            return fail("cutIn", "BCS_TrickMovieFadeSubsystem:RequestTrickMovieFadeIn failed")
        end
        local native, nerr = startNativeCutIn(opts)
        if not native then
            removeWidget(widget)
            restoreActive(flipSub, widget, previous)
            return fail("cutIn", nerr)
        end
        local lastIndex = 1
        local handle
        local function cleanup(completed)
            if opts.collapse and valid(trickSub) and valid(widget) then
                pcall(function() trickSub:CollapseWidgetWhenBlack(ctx, widget) end)
            end
            removeWidget(widget)
            restoreActive(flipSub, widget, previous)
        end
        handle = makeHandle("cutin", {
            widget = widget, image = image, subsystem = trickSub, previousActive = previous,
        }, cleanup)
        handle.flipbookSubsystem = flipSub
        handle.native = native
        handle:onComplete(opts.onComplete)
        handle:onInterrupt(opts.onInterrupt)
        local total = #textures / opts.fps
        ticker(handle, { hold = opts.loop and opts.seconds <= 0 }, function(elapsed)
            local index = M.frameAt(elapsed, opts.fps, #textures, opts.loop)
            if index ~= lastIndex then
                lastIndex = index
                pcall(function() if valid(image) then image:SetBrushFromTexture(textures[index], false) end end)
            end
            local alpha = opts.opacity
            if opts.fadeIn > 0 and elapsed < opts.fadeIn then
                alpha = opts.opacity * M.opacityAt(elapsed, opts.fadeIn, 0, 1)
            elseif opts.fadeOut > 0 and opts.seconds > opts.fadeOut and elapsed > opts.seconds - opts.fadeOut then
                alpha = opts.opacity * M.opacityAt(opts.seconds - elapsed, opts.fadeOut, 1, 0)
            end
            pcall(function() if valid(widget) then widget:SetRenderOpacity(clamp(alpha, 0, 1)) end end)
        end, function(elapsed)
            if opts.seconds > 0 then return elapsed >= opts.seconds end
            if opts.loop then return false end
            return elapsed >= total
        end)
        return handle
    end

    -----------------------------------------------------------------------------------------------
    -- lip-sync (BCS_FamLipSyncComponent)
    -----------------------------------------------------------------------------------------------

    local function findLipSyncComponent(opts)
        if type(opts) == "table" and opts.component ~= nil then
            if valid(opts.component) then return opts.component, nil end
            return nil, "BCS_FamLipSyncComponent is invalid"
        end
        local f = globalFn("FindAllOf")
        if type(f) == "function" then
            local ok, list = pcall(f, "BCS_FamLipSyncComponent")
            if ok and type(list) == "table" then
                for _, c in ipairs(list) do
                    if valid(c) then
                        local name = readMethod(c, "GetName")
                        if name ~= "Default__BCS_FamLipSyncComponent" then return c, nil end
                    end
                end
            end
            local ok2, owners = pcall(f, "BCS_Drinker_Bartender")
            if ok2 and type(owners) == "table" then
                for _, owner in ipairs(owners) do
                    if valid(owner) then
                        local c = read(owner, "FamLipSync")
                        if valid(c) then return c, nil end
                    end
                end
            end
        end
        local first = globalFn("FindFirstOf")
        if type(first) == "function" then
            local ok, c = pcall(first, "BCS_FamLipSyncComponent")
            if ok and valid(c) then return c, nil end
        end
        return nil, "BCS_FamLipSyncComponent unavailable"
    end

    local function ownerOf(component)
        local ok, owner = pcall(function() return component:GetOwner() end)
        return ok and owner or nil
    end

    local function materialOf(component)
        local direct = read(component, "targetMaterial")
        if valid(direct) then return direct end
        local owner = ownerOf(component)
        if not valid(owner) then return nil end
        local mat = read(owner, "MovieMaterial")
        if valid(mat) then return mat end
        local plane = read(owner, "PlaneMovie")
        if valid(plane) then
            local ok, m = pcall(function() return plane:GetMaterial(0) end)
            if ok and valid(m) then return m end
        end
        return nil
    end

    local function lipStateOf(component)
        local mouthTable = read(component, "MouthTable")
        local clips = 0
        local clipsArray = valid(mouthTable) and read(mouthTable, "Clips") or nil
        if clipsArray ~= nil then
            local ok, n = pcall(function() return clipsArray:GetArrayNum() end)
            if ok and type(n) == "number" then clips = n end
        end
        local movieName = read(component, "MovieComponentName")
        if movieName ~= nil then movieName = tostring(movieName) end
        local mat = materialOf(component)
        return {
            available = true,
            component = component,
            owner = ownerOf(component),
            movieName = movieName,
            mouthTable = mouthTable,
            clips = clips,
            material = mat,
        }
    end

    local function lipSync(value)
        if not alive() then return nil, "mod is disabled" end
        local opts, err = M.normalizeLipSyncOptions(value)
        if not opts then return fail("lipSync", err) end
        local component, cerr = findLipSyncComponent(opts)
        if not component then return fail("lipSync", cerr) end
        local previous = {
            mouthTable = read(component, "MouthTable"),
            movieName = read(component, "MovieComponentName"),
        }
        local previousMaterial = materialOf(component)
        local activeMaterial = opts.material ~= nil and opts.material or previousMaterial
        local speakTimer, spoke = nil, false
        local setMouthTable, setMovieName = nil, nil
        local changedMaterial = false
        if opts.mouthTable ~= nil then
            local mt = opts.mouthTable
            if type(mt) == "string" then mt = loadAsset(mt) end
            if not valid(mt) then return fail("lipSync", "mouthTable asset is unavailable") end
            if not write(component, "MouthTable", mt) then return fail("lipSync", "could not set MouthTable") end
            setMouthTable = mt
        end
        if opts.movieName ~= nil then
            local movieName = opts.movieName
            if not write(component, "MovieComponentName", movieName) then
                return fail("lipSync", "could not set MovieComponentName")
            end
            setMovieName = movieName
        end
        local changedField = function() return setMouthTable ~= nil or setMovieName ~= nil end
        if opts.material ~= nil then
            local okMat = pcall(function() component:SetTargetMaterial(opts.material) end)
            if not okMat then
                if setMouthTable ~= nil then write(component, "MouthTable", previous.mouthTable) end
                if setMovieName ~= nil then write(component, "MovieComponentName", previous.movieName) end
                return fail("lipSync", "could not set the lip-sync target material")
            end
            changedMaterial = true
        end
        if opts.reset then
            local okReset = pcall(function() component:ResetLipSync() end)
            if not okReset then
                -- roll back field changes if the component refused the reset
                if setMouthTable ~= nil then write(component, "MouthTable", previous.mouthTable) end
                if setMovieName ~= nil then write(component, "MovieComponentName", previous.movieName) end
                if changedMaterial then pcall(function() component:SetTargetMaterial(previousMaterial) end) end
                return fail("lipSync", "BCS_FamLipSyncComponent:ResetLipSync failed")
            end
        end

        if activeLip and activeLip.active then
            activeLip:stop("superseded")
        end

        local function cleanup(completed, reason)
            cancelTimer(speakTimer)
            speakTimer = nil
            if spoke and valid(activeMaterial) then
                pcall(function() activeMaterial:SetScalarParameterValue("MouthVisible", 0) end)
            end
            if not valid(component) then return true end
            -- Restore only the fields still holding this mod's values; leave another owner's changes alone.
            if setMouthTable ~= nil and sameObject(read(component, "MouthTable"), setMouthTable) then
                write(component, "MouthTable", previous.mouthTable)
            end
            if setMovieName ~= nil then
                local currentName = read(component, "MovieComponentName")
                if currentName ~= nil and tostring(currentName) == tostring(setMovieName) then
                    write(component, "MovieComponentName", previous.movieName)
                end
            end
            if changedMaterial then pcall(function() component:SetTargetMaterial(previousMaterial) end) end
            pcall(function() component:ResetLipSync() end)
            return true
        end
        local handle = makeHandle("lipsync", {
            widget = nil, subsystem = component,
            previousMouthTable = previous.mouthTable,
            previousMovieName = previous.movieName,
        }, cleanup)
        handle.component = component
        handle.previousMaterial = previousMaterial
        handle.material = activeMaterial
        handle.mouthTable = read(component, "MouthTable")
        handle.movieName = read(component, "MovieComponentName")
        handle.changedFields = changedField()
        handle.changedMaterial = changedMaterial
        function handle:reset()
            if not self.active then return false end
            cancelTimer(speakTimer); speakTimer = nil
            if spoke and valid(activeMaterial) then
                pcall(function() activeMaterial:SetScalarParameterValue("MouthVisible", 0) end)
            end
            local ok = pcall(function() component:ResetLipSync() end)
            return ok
        end
        -- Drive the mouth material directly for custom dialogue that does not trigger the game's
        -- voice event: opens MouthVisible to `level` and closes it after `seconds`.
        function handle:speak(seconds, level)
            if not self.active then return false, "lip-sync handle is inactive" end
            if not valid(component) then return false, "BCS_FamLipSyncComponent unavailable" end
            if not valid(activeMaterial) then return false, "no lip-sync target material" end
            local sec = M.number(seconds, 0.5, 0, 30)
            local open = M.number(level, 0.85, 0, 1)
            cancelTimer(speakTimer); speakTimer = nil
            local ok = pcall(function() activeMaterial:SetScalarParameterValue("MouthVisible", open) end)
            if not ok then return false, "could not drive MouthVisible" end
            spoke = true
            handle.mouthOpen = open
            if sec > 0 then
                speakTimer = schedule(Mod, math.floor(sec * 1000), function()
                    speakTimer = nil
                    if handle.active and valid(activeMaterial) then
                        pcall(function() activeMaterial:SetScalarParameterValue("MouthVisible", 0) end)
                    end
                    handle.mouthOpen = 0
                end)
            end
            return true
        end
        function handle:setMouth(level)
            if not self.active then return false, "lip-sync handle is inactive" end
            if not valid(activeMaterial) then return false, "no lip-sync target material" end
            local open = M.number(level, 0, 0, 1)
            cancelTimer(speakTimer); speakTimer = nil
            local ok = pcall(function() activeMaterial:SetScalarParameterValue("MouthVisible", open) end)
            if not ok then return false, "could not drive MouthVisible" end
            if open > 0 then spoke = true end
            handle.mouthOpen = open
            return true
        end
        function handle:update(nextOpts)
            if not self.active then return false end
            local o, oerr = M.normalizeLipSyncOptions(nextOpts)
            if not o then return false, oerr end
            if o.mouthTable ~= nil then
                local mt = o.mouthTable
                if type(mt) == "string" then mt = loadAsset(mt) end
                if not valid(mt) then return false, "mouthTable asset is unavailable" end
                if not write(component, "MouthTable", mt) then return false, "could not set MouthTable" end
                self.mouthTable = mt
                setMouthTable = mt
                self.changedFields = true
            end
            if o.movieName ~= nil then
                local movieName = o.movieName
                if not write(component, "MovieComponentName", movieName) then
                    return false, "could not set MovieComponentName"
                end
                self.movieName = o.movieName
                setMovieName = movieName
                self.changedFields = true
            end
            if o.material ~= nil then
                if spoke and valid(activeMaterial) then
                    pcall(function() activeMaterial:SetScalarParameterValue("MouthVisible", 0) end)
                end
                if not pcall(function() component:SetTargetMaterial(o.material) end) then
                    return false, "could not set the lip-sync target material"
                end
                activeMaterial = o.material
                self.material = o.material
                changedMaterial = true
                self.changedMaterial = true
            end
            if o.reset then pcall(function() component:ResetLipSync() end) end
            return true
        end
        handle:onComplete(opts.onComplete)
        if opts.seconds > 0 then
            handle.timer = schedule(Mod, math.floor(opts.seconds * 1000), function()
                if handle.active then handle.complete(true, nil) end
            end)
        end
        activeLip = handle
        return handle
    end

    local function lipSyncState(opts)
        local component, err = findLipSyncComponent(opts)
        if not component then return nil, err end
        return lipStateOf(component)
    end

    local function stopLipSync(reason)
        if activeLip and activeLip.active then return activeLip:stop(reason or "stopped") end
        return false
    end

    -----------------------------------------------------------------------------------------------
    -- voice effects (BCS_VoiceEffectSubsystem)
    -----------------------------------------------------------------------------------------------

    local function voiceStateOf(sub)
        -- State reads are observations too: an externally changed profile must
        -- retire this ownership epoch so stale handles cannot restore later.
        local current, okCur = monitoredVoiceEffect(sub)
        local okCount, count = pcall(function() return sub:GetRegisteredVoiceCount() end)
        local loaded = read(sub, "LoadedSubmixes")
        local n = 0
        if loaded ~= nil then
            local okN, c = pcall(function() return loaded:GetArrayNum() end)
            if okN and type(c) == "number" then n = c end
        end
        return {
            available = true,
            subsystem = sub,
            current = okCur and current or nil,
            registered = okCount and tonumber(count) or 0,
            loadedSubmixes = n,
        }
    end

    local function voiceEffectState(opts)
        local sub, err = instanceSubsystem(PATHS.voiceEffectSubsystem, "BCS_VoiceEffectSubsystem", Mod, opts)
        if not sub then return fail("voiceEffectState", err) end
        return voiceStateOf(sub)
    end

    local function clearVoiceEffect(fadeOrOpts)
        if not alive() then return nil, "mod is disabled" end
        local opts = type(fadeOrOpts) == "table" and fadeOrOpts or { fade = fadeOrOpts }
        local fade = M.number(opts.fade ~= nil and opts.fade or opts.fadeSeconds, 0.1, 0, 30)
        local sub, err = instanceSubsystem(PATHS.voiceEffectSubsystem, "BCS_VoiceEffectSubsystem", Mod, opts)
        if not sub then return fail("clearVoiceEffect", err) end

        local ok, detail = voiceTurn(sub, function(group)
            local before, readable = observeVoice(group, sub)
            if not readable then
                return nil, "could not read the active voice effect before clear"
            end
            local written = writeVoiceEffect(sub, nil, fade)
            local after, afterReadable = readVoiceEffect(sub)
            if not afterReadable then
                retireVoiceGroup(group)
                return nil, "could not read the voice effect after clear"
            end
            if after == nil then
                -- A verified clear is a barrier: no earlier handle may restore a profile later.
                retireVoiceGroup(group)
            elseif after ~= before then
                retireVoiceGroup(group)
            end
            if not written then
                return nil, "BCS_VoiceEffectSubsystem:ClearVoiceEffectOverride failed"
            end
            if after ~= nil then
                return nil, "voice effect override did not clear"
            end
            return true, { before = before, current = after }
        end)
        if not ok then return fail("clearVoiceEffect", detail) end
        return true, detail
    end

    local function voiceEffect(profile, fadeOrOpts)
        if not alive() then return nil, "mod is disabled" end
        local opts = type(fadeOrOpts) == "table" and fadeOrOpts or { fade = fadeOrOpts }
        local profileName = type(profile) == "string" and profile or opts.profile
        if type(profileName) ~= "string" or profileName == "" then
            return fail("voiceEffect", "profile must be a non-empty string")
        end
        local fade = M.number(opts.fade ~= nil and opts.fade or opts.fadeSeconds, 0.1, 0, 30)
        local sub, err = instanceSubsystem(PATHS.voiceEffectSubsystem, "BCS_VoiceEffectSubsystem", Mod, opts)
        if not sub then return fail("voiceEffect", err) end

        local previous
        local token = {
            profile = profileName,
            fade = fade,
            released = false,
        }

        local acquired, detail = voiceTurn(sub, function(group)
            local before, readable = observeVoice(group, sub)
            if not readable then
                return nil, "could not read the active voice effect before applying " .. profileName
            end
            previous = before
            if not alive() then return nil, "mod is disabled" end

            local written = writeVoiceEffect(sub, profileName, fade)
            local current, currentOk = readVoiceEffect(sub)
            local accepted = written and currentOk and current == profileName
                and alive() and valid(sub)

            local function push(released)
                if #group.stack == 0 then group.baseline = before end
                token.group = group
                token.released = released
                group.stack[#group.stack + 1] = token
            end

            if accepted then
                push(false)
                return true
            end
            -- A setter may have changed the subsystem before throwing, or the first
            -- readback may have failed. A retry only decides whether rollback is safe.
            if not currentOk and valid(sub) then
                current, currentOk = readVoiceEffect(sub)
            end
            if not currentOk or not valid(sub) then
                retireVoiceGroup(group)
                return nil, "could not read the active voice effect after applying " .. profileName
            end
            if current == profileName and current ~= before then
                -- The tentative set is visible; regular release restores the previous owner/baseline.
                push(true)
            elseif current ~= before then
                -- An unexpected value is not ours to overwrite.
                retireVoiceGroup(group)
            end
            if not alive() then return nil, "mod is disabled" end
            if not written then
                return nil, "BCS_VoiceEffectSubsystem:SetVoiceEffect failed for " .. profileName
            end
            if current == profileName then
                return nil, "could not verify the active voice effect " .. profileName
            end
            return nil, "voice effect profile not available: " .. profileName
        end)
        if not acquired then return fail("voiceEffect", detail) end

        local target = sub
        local function cleanup()
            local original = target
            target = nil
            if not original then return true end
            return releaseVoice(original, token)
        end
        local handle = makeHandle("voice", { subsystem = sub }, cleanup)
        handle.profile = profileName
        handle.previous = previous
        handle.subsystem = sub
        function handle:restore()
            return self:stop("restored")
        end
        function handle:isActive()
            if not self.active or not token.group or token.released then return false end
            if not target or not valid(target) then return false end
            local now, readable = monitoredVoiceEffect(target)
            return readable and token.group ~= nil and not token.released and now == profileName
        end
        return handle
    end

    -----------------------------------------------------------------------------------------------
    -- public facade (added to the existing Mod tables)
    -----------------------------------------------------------------------------------------------

    local function stopAll(reason)
        local stopped = 0
        for i = #activeHandles, 1, -1 do
            local handle = activeHandles[i]
            if handle and handle.active and (handle.kind == "image" or handle.kind == "fade"
                or handle.kind == "flash" or handle.kind == "flipbook" or handle.kind == "staffroll"
                or handle.kind == "cutin") then
                if handle:stop(reason or "stopped") then stopped = stopped + 1 end
            end
        end
        return stopped
    end

    local cutscene = type(Mod) == "table" and Mod.cutscene or nil
    local ui = type(Mod) == "table" and Mod.ui or nil
    local dialogue = type(Mod) == "table" and Mod.dialogue or nil
    local audio = type(Mod) == "table" and Mod.audio or nil

    if type(cutscene) == "table" then
        cutscene.screenImage = screenImage
        cutscene.fade = fade
        cutscene.flash = flash
        cutscene.flipbook = flipbook
        cutscene.staffRoll = staffRoll
        cutscene.cutIn = cutIn
        cutscene.playFamTrickCutIn = cutIn
        cutscene.collapseWhenBlack = collapseWhenBlack
        cutscene.stopAll = stopAll
    end
    if type(ui) == "table" then
        ui.screenImage = screenImage
        ui.fade = fade
        ui.flash = flash
        ui.flipbook = flipbook
        ui.staffRoll = staffRoll
    end
    if type(dialogue) == "table" then
        dialogue.lipSync = lipSync
        dialogue.lipSyncState = lipSyncState
        dialogue.stopLipSync = stopLipSync
    end
    if type(audio) == "table" then
        audio.voiceEffect = voiceEffect
        audio.voiceEffectState = voiceEffectState
        audio.clearVoiceEffect = clearVoiceEffect
    end

    return {
        screenImage = screenImage,
        fade = fade,
        flash = flash,
        flipbook = flipbook,
        staffRoll = staffRoll,
        cutIn = cutIn,
        collapseWhenBlack = collapseWhenBlack,
        lipSync = lipSync,
        lipSyncState = lipSyncState,
        voiceEffect = voiceEffect,
        voiceEffectState = voiceEffectState,
        clearVoiceEffect = clearVoiceEffect,
        stopAll = stopAll,
    }
end

-- Forget shared voice ownership at a quiescent test/session boundary. This does
-- not restore native state; normal teardown drains each mod's handles first.
function M._reset()
    for _, group in pairs(voiceGroups) do
        retireVoiceGroup(group)
    end
    voiceGroups = setmetatable({}, { __mode = "k" })
end

return M
