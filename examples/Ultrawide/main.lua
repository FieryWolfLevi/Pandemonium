---@diagnostic disable: need-check-nil, cast-local-type, assign-type-mismatch, param-type-mismatch
-- Ultrawide: non-16:9 support (ultrawide, 16:10, portrait-ish windows).
--
-- Cameras: every CameraComponent keeps bConstrainAspectRatio=true, the player camera manager letterboxes to 16:9 and
-- round cameras evaluate a FilmbackCameraNode that constrains again. All of that is switched off.
-- UI: with the 3D view no longer letterboxed, the 16:9-authored widgets (videos, frames, HUD buttons, skill cut-ins) are
-- fixed one by one: new widgets are caught through object notifications and fixed within a frame budget, and a throttled
-- pass (game thread, re-entrancy guarded) keeps them fixed when the game re-lays them out.
--
-- Widget/class/property names come from the game's blueprints. Each fix runs under pcall and fails soft
-- (one log line per distinct error).

local TICK_MS = 80
local tickN = 0
local SWEEP_EVERY = 12              -- camera sweeps run every N ticks (~1 s); widget passes run every tick
local SRC_ASPECT = 16 / 9           -- design aspect of all videos and UI
local ASPECT_TOL = 0.015
local AXIS = { ["Hor+ (wider view)"] = 0, ["Fill (crop top/bottom)"] = 1 } -- EAspectRatioAxisConstraint: 0 MaintainYFOV, 1 MaintainXFOV

-- ESlateVisibility
local VIS_COLLAPSED, VIS_HIDDEN, VIS_HITTEST_INVIS = 1, 2, 3
-- EWidgetClipping
local CLIP_ALWAYS = 3
-- EStretch
local STRETCH_SCALE_TO_FILL = 5
-- EHorizontalAlignment / EVerticalAlignment: Fill = 0
local ALIGN_FILL = 0

---------------------------------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------------------------------
local function isValid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function key(o)
    local ok, a = pcall(function() return o:GetAddress() end)
    return ok and a or nil
end

local function fullNameOf(o)
    local ok, n = pcall(function() return o:GetFullName() end)
    return ok and tostring(n) or ""
end

local function nameOf(o)
    local ok, n = pcall(function() return o:GetFName():ToString() end)
    return ok and tostring(n) or ""
end

local function classNameOf(o)
    local ok, n = pcall(function() return o:GetClass():GetFName():ToString() end)
    return ok and tostring(n) or ""
end

local function setIf(o, field, value)
    if o[field] ~= value then o[field] = value end
end

local function unwrap(p)
    if type(p) ~= "userdata" then return p end
    local ok, v = pcall(function() return p:get() end)
    if ok and v ~= nil then return v end
    return p
end

-- Each distinct error string is logged once.
local seenErrors = {}
local function logOnce(tag, err)
    local msg = tostring(tag) .. ": " .. tostring(err)
    if seenErrors[msg] then return end
    seenErrors[msg] = true
    Mod.log("error (logged once): %s", msg)
end

-- Class default objects and archetypes are templates, not live instances.
-- Decided from the path name only (GetFullName is a cheap built-in). Asking for object flags looked up
-- GetFlags/GetObjectFlags, which do not exist here: every failed lookup decoded the class's whole field list, and with
-- the per-second cache reset that was a ~100 ms hitch once a second. Live objects sit under /Engine/Transient or a map.
local function isTemplate(o)
    local n = fullNameOf(o)
    return n:find("Default__", 1, true) ~= nil or n:find("_GEN_VARIABLE", 1, true) ~= nil
        or n:find("SKEL_", 1, true) ~= nil or n:find("REINST_", 1, true) ~= nil
end

local function isInstance(o)
    return isValid(o) and not isTemplate(o)
end

-- Per-object state keyed by address; resets if the address now holds a different object (full name changed).
local states = {}
local function stateOf(o)
    local k = key(o)
    if k == nil then return {} end
    local st = states[k]
    if st and tickN - st.chk < 12 then return st end   -- full name re-checked about once a second
    local fn = fullNameOf(o)
    if st == nil or st.name ~= fn then
        st = { name = fn, obj = o }
        states[k] = st
    end
    st.chk = tickN
    return st
end

local function pruneStates()
    for k, st in pairs(states) do
        if not isValid(st.obj) then states[k] = nil end
    end
end

-- Instance tracking. FindAllOf walks the whole object array, so instances are collected from NotifyOnNewObject on the
-- known Blueprint class paths; a staggered FindAllOf resync (at most one class per tick) catches widgets that existed
-- before the listener was registered, or classes whose listener could not be registered yet (class not loaded).
local CLASS_PATHS = {
    WB_LetterBox_C = "/Game/Bacchus/Art/UI/Common/WB_LetterBox.WB_LetterBox_C",
    WB_Boot_C = "/Game/Bacchus/Art/UI/Boot/WB_Boot.WB_Boot_C",
    BCS_FullscreenMovieWidget = "/Script/Bacchus.BCS_FullscreenMovieWidget",
    WB_Common_Frame_C = "/Game/Bacchus/Art/UI/Common/WB_Common_Frame.WB_Common_Frame_C",
    WB_Title_C = "/Game/Bacchus/Art/UI/Title/WB_Title.WB_Title_C",
    WB_MainGame_BeforeStart_V2_C = "/Game/Bacchus/Art/UI/MainGame/BeforeStart/WB_MainGame_BeforeStart_V2.WB_MainGame_BeforeStart_V2_C",
    WB_MainGame_BeforeStart_C = "/Game/Bacchus/Art/UI/MainGame/BeforeStart/WB_MainGame_BeforeStart.WB_MainGame_BeforeStart_C",
    WB_Choise_C = "/Game/Bacchus/Art/UI/Choice/WB_Choise.WB_Choise_C",
    WB_MainGame_RunSkill_C = "/Game/Bacchus/Art/UI/MainGame/RunSkill/WB_MainGame_RunSkill.WB_MainGame_RunSkill_C",
    WB_PlayerAnimation_C = "/Game/Bacchus/Art/UI/PlayerAnimation/WB_PlayerAnimation.WB_PlayerAnimation_C",
}
local RESYNC_UNLISTENED = 25 -- ticks between FindAllOf resyncs for a class without a listener (~2 s)

local tracked = {}    -- className -> { [address] = object }
local tmplCache = {}  -- address -> isTemplate result (dropped when the object goes or the address is reused)
local lastSync = {}   -- className -> tick of the last FindAllOf
local listening = {}  -- className -> true once NotifyOnNewObject is registered

local function track(className, o)
    local k = key(o)
    if not k then return end
    local t = tracked[className]
    if not t then t = {}; tracked[className] = t end
    t[k] = o
    tmplCache[k] = nil
end

local function resync(className)
    lastSync[className] = tickN
    local t = {}
    for _, w in ipairs(FindAllOf(className) or {}) do
        local k = key(w)
        if k then t[k] = w end
    end
    tracked[className] = t
end

-- Runs at most one resync per tick: the class that is most overdue.
local function resyncStep(classNames)
    local best, bestLate
    for _, cn in ipairs(classNames) do
        -- with a listener, one scan for widgets that existed before it is enough; notifications do the rest
        local due = listening[cn] and (lastSync[cn] and math.huge or 0) or RESYNC_UNLISTENED
        local late = tickN - (lastSync[cn] or -1e9) - due
        if late >= 0 and (bestLate == nil or late > bestLate) then best, bestLate = cn, late end
    end
    if best then resync(best) return true end
    return false
end

local function eachInstance(className, fn)
    local t = tracked[className]
    if not t then return end
    for k, w in pairs(t) do
        -- an address can be reused by a different object once the widget is freed, so the class is checked every pass
        if not isValid(w) or classNameOf(w) ~= className then
            t[k] = nil
            tmplCache[k] = nil
        else
            local tm = tmplCache[k]
            if tm == nil then
                tm = isTemplate(w) or not fullNameOf(w):find("/Engine/Transient", 1, true)
                tmplCache[k] = tm
            end
            if not tm then
                local ok, err = pcall(fn, w)
                if not ok then logOnce(className, err) end
            end
        end
    end
end

local function firstInstance(className)
    local t = tracked[className]
    if not t then return nil end
    for _, w in pairs(t) do if isValid(w) and classNameOf(w) == className then return w end end
    return nil
end

-- Child widget by variable name; falls back to the widget tree for names that are not valid property names.
-- Widgets that are not Blueprint variables (e.g. WB_Common_Frame's "Frame" image) cannot be read as properties, and
-- WidgetTree:FindWidget is not callable from Lua, so the tree is walked from RootWidget through the panels' children.
-- Results are cached per widget and name; nested UserWidgets are not entered.
local childCache = {}
local function findInTree(w, name)
    local okR, root = pcall(function() return w.WidgetTree.RootWidget end)
    if not (okR and isValid(root)) then return nil end
    local queue, head, seen = { root }, 1, 0
    while head <= #queue and seen < 400 do
        local c = queue[head]
        head = head + 1
        seen = seen + 1
        if nameOf(c) == name then return c end
        local okN, n = pcall(function() return c:GetChildrenCount() end)
        if okN and type(n) == "number" then
            for i = 0, n - 1 do
                local okC, cc = pcall(function() return c:GetChildAt(i) end)
                if okC and isValid(cc) then queue[#queue + 1] = cc end
            end
        end
    end
    return nil
end

-- A failed property read is expensive in the loader (the class's whole field chain is decoded each time), so which
-- names are real properties is remembered per class.
local isProp = {}  -- "Class:Name" -> true / false
local function child(w, name)
    local pk = classNameOf(w) .. ":" .. name
    local known = isProp[pk]
    if known ~= false then
        local ok, c = pcall(function() return w[name] end)
        if ok and isValid(c) then isProp[pk] = true return c end
        if known == nil then isProp[pk] = false end
    end
    local ck = key(w) .. ":" .. name
    local c = childCache[ck]
    if c ~= nil then
        if c ~= false and isValid(c) then
            local okO, owner = pcall(function() return c:GetOuter():GetOuter() end)
            if okO and isValid(owner) and key(owner) == key(w) then return c end
            childCache[ck] = nil
            c = nil
        end
        if c == false and (childCache[ck .. "#t"] or 0) > tickN then return nil end
    end
    c = findInTree(w, name)
    if c then
        childCache[ck] = c
        return c
    end
    childCache[ck] = false
    childCache[ck .. "#t"] = tickN + 2  -- not built yet: look again shortly
    return nil
end

local function pruneChildCache()
    for k, c in pairs(childCache) do
        if type(c) == "number" then
            if c < tickN then childCache[k] = nil end
        elseif c ~= false and not isValid(c) then
            childCache[k] = nil
        end
    end
end

local function inViewport(w)
    local ok, v = pcall(function() return w:IsInViewport() end)
    return ok and v == true
end

local function visibilityOf(w)
    -- the Visibility property read is cached by the loader; the GetVisibility() method call is not
    local ok, v = pcall(function() return w.Visibility end)
    if ok and type(v) == "number" then return v end
    ok, v = pcall(function() return w:GetVisibility() end)
    return ok and v or nil
end

---------------------------------------------------------------------------------------------------
-- viewport and aspect
---------------------------------------------------------------------------------------------------
-- The controller and library objects are cached: FindFirstOf walks the whole object array (it took 700 ms once).
local cachedPC, cachedLib, cachedGUS
local pcTriedAt = -1e9
local lastVp
local function viewportInfo()
    local vw, vh, dpi
    if not isValid(cachedPC) and tickN - pcTriedAt >= 25 then
        pcTriedAt = tickN
        cachedPC = FindFirstOf("PlayerController")
    end
    if not isValid(cachedLib) then
        local okL, lib = pcall(StaticFindObject, "/Script/UMG.Default__WidgetLayoutLibrary")
        cachedLib = okL and lib or nil
    end
    local pc, lib = cachedPC, cachedLib
    if isValid(lib) and isValid(pc) then
        pcall(function()
            local s = lib:GetViewportSize(pc)
            if s and s.X > 0 and s.Y > 0 then vw, vh = s.X, s.Y end
        end)
        pcall(function()
            local sc = lib:GetViewportScale(pc)
            if type(sc) == "number" and sc > 0 then dpi = sc end
        end)
    end
    if not vw then
        if not isValid(cachedGUS) then cachedGUS = FindFirstOf("GameUserSettings") end
        pcall(function()
            local r = cachedGUS:GetScreenResolution()
            if r.X > 0 and r.Y > 0 then vw, vh = r.X, r.Y end
        end)
    end
    if not vw then return nil end
    return { w = vw, h = vh, aspect = vw / vh, dpi = dpi or 1 }
end

local function wantActive(vp)
    if not Mod.config.get("enabled") then return false end
    return vp ~= nil and math.abs(vp.aspect - SRC_ASPECT) > ASPECT_TOL
end

-- Scale multipliers for a video of aspect `src` drawn stretched into a full-viewport slot of aspect `view`.
-- cover: both >= 1 (crops the overhang); contain: both <= 1 (letterboxes, undistorted).
local function coverScale(view, src)
    return math.max(1, src / view), math.max(1, view / src)
end
local function containScale(view, src)
    return math.min(1, src / view), math.min(1, view / src)
end

local function setRenderScale(w, sx, sy, px, py)
    local st = stateOf(w)
    local sig = string.format("%.4f,%.4f,%.3f,%.3f", sx, sy, px, py)
    if st.scaleSig == sig then return end
    w:SetRenderScale({ X = sx, Y = sy })
    w:SetRenderTransformPivot({ X = px, Y = py })
    st.scaleSig = sig
end

local function resetRenderScale(w)
    local st = stateOf(w)
    if st.scaleSig ~= nil then
        pcall(function()
            w:SetRenderScale({ X = 1, Y = 1 })
            w:SetRenderTransformPivot({ X = 0.5, Y = 0.5 })
        end)
        st.scaleSig = nil
    end
end

-- Live video aspect from a widget's MediaPlayer (falls back to 16:9).
local function mediaAspect(w)
    local ok, r = pcall(function()
        local mp = w.MediaPlayer
        if not isValid(mp) then return nil end
        return mp:GetVideoTrackAspectRatio(-1, -1)
    end)
    if ok and type(r) == "number" and r > 0.1 and r < 10 then return r end
    return SRC_ASPECT
end

---------------------------------------------------------------------------------------------------
-- slot helpers
---------------------------------------------------------------------------------------------------
-- Make a widget fill its parent: full anchors / zero offsets / no auto size on a canvas slot, Fill alignment on
-- overlay, scale box and size box slots.
local function fillSlot(w)
    if not isValid(w) then return end
    local s = w.Slot
    if not isValid(s) then return end
    local st = stateOf(w)
    if st.filledAt and tickN - st.filledAt < 12 then return end -- re-applied about once a second
    st.filledAt = tickN
    local c = classNameOf(s)
    if c == "CanvasPanelSlot" then
        s:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
        s:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
        s:SetAutoSize(false)
    elseif c == "OverlaySlot" or c == "ScaleBoxSlot" or c == "SizeBoxSlot" then
        -- these slots expose setters only (no GetHorizontalAlignment), so just set
        s:SetHorizontalAlignment(ALIGN_FILL)
        s:SetVerticalAlignment(ALIGN_FILL)
    end
end

-- Shift a canvas-slot widget horizontally relative to its original X. `target` is the delta to apply, or nil to restore.
-- The original X is captured once; if something else moved the widget since our last write (more than 0.01), the new
-- position becomes the new original.
local function shiftX(w, name, delta)
    local cw = child(w, name)
    if not cw then return end
    local s = cw.Slot
    if not isValid(s) or classNameOf(s) ~= "CanvasPanelSlot" then return end
    local st = stateOf(w)
    st.shift = st.shift or {}
    local rec = st.shift[name]
    local cur = s:GetPosition().X
    if rec and math.abs(cur - rec.applied) > 0.01 then rec = nil; st.shift[name] = nil end -- game moved it
    if delta == nil then
        if rec then
            s:SetPosition({ X = rec.orig, Y = s:GetPosition().Y })
            st.shift[name] = nil
        end
        return
    end
    local orig = rec and rec.orig or cur
    local want = orig + delta
    if math.abs(cur - want) > 0.01 then
        s:SetPosition({ X = want, Y = s:GetPosition().Y })
    end
    st.shift[name] = { orig = orig, applied = want }
end

---------------------------------------------------------------------------------------------------
-- cameras and letterbox
---------------------------------------------------------------------------------------------------
local saved = {}

local function applyCamera(cam, active)
    if not isValid(cam) then return end
    local k = key(cam)
    if k == nil then return end
    if active then
        if saved[k] == nil then
            saved[k] = { constrain = cam.bConstrainAspectRatio, ovr = cam.bOverrideAspectRatioAxisConstraint,
                         axis = cam.AspectRatioAxisConstraint }
        end
        setIf(cam, "bConstrainAspectRatio", false)
        if cam.bOverrideAspectRatioAxisConstraint then
            -- Hor+ scaling: keep the vertical FOV and let the horizontal one grow
            setIf(cam, "AspectRatioAxisConstraint", AXIS[Mod.config.get("mode")] or 0)
        else
            -- constraint not overridden: force our choice so the project default (often MaintainXFOV) cannot crop
            setIf(cam, "bOverrideAspectRatioAxisConstraint", true)
            setIf(cam, "AspectRatioAxisConstraint", AXIS[Mod.config.get("mode")] or 0)
        end
    elseif saved[k] ~= nil then
        local s = saved[k]
        setIf(cam, "bConstrainAspectRatio", s.constrain)
        setIf(cam, "bOverrideAspectRatioAxisConstraint", s.ovr)
        setIf(cam, "AspectRatioAxisConstraint", s.axis)
        saved[k] = nil
    end
end

local function applyManager(pcm, active)
    if not isValid(pcm) then return end
    local k = key(pcm)
    if k == nil then return end
    if active then
        if saved[k] == nil then
            saved[k] = { constrain = pcm.bDefaultConstrainAspectRatio, letterbox = pcm.bEnableLetterbox }
        end
        setIf(pcm, "bDefaultConstrainAspectRatio", false)
        setIf(pcm, "bEnableLetterbox", false)
    elseif saved[k] ~= nil then
        setIf(pcm, "bDefaultConstrainAspectRatio", saved[k].constrain)
        setIf(pcm, "bEnableLetterbox", saved[k].letterbox)
        saved[k] = nil
    end
end

-- Round cameras evaluate a filmback node after the camera manager and re-impose the aspect constraint.
-- ConstrainAspectRatio is a camera-parameter struct (not a bool): the flag lives in its Value field.
local filmbackBroken = false
local function filmbackValue(node)
    local ok, v = pcall(function() return node.ConstrainAspectRatio.Value end)
    if ok and type(v) == "boolean" then return v end
    return nil
end
local function setFilmback(node, v)
    if filmbackValue(node) == v then return true end
    if pcall(function() node.ConstrainAspectRatio.Value = v end) and filmbackValue(node) == v then return true end
    if pcall(function() node.ConstrainAspectRatio = { Value = v } end) and filmbackValue(node) == v then return true end
    return false
end
local function applyFilmback(node, active)
    if filmbackBroken or not isValid(node) then return end
    local k = key(node)
    if k == nil then return end
    if active then
        if saved[k] == nil then
            local cur = filmbackValue(node)
            if cur == nil then cur = true end
            saved[k] = { constrain = cur }
        end
        if not setFilmback(node, false) then
            filmbackBroken = true -- do not retry (and do not spam) every sweep
            local ok, dump = pcall(function() return Mod.debug.inspect(node, 3) end)
            Mod.log("FilmbackCameraNode.ConstrainAspectRatio could not be changed; disabled. %s",
                ok and tostring(dump) or "(no Mod.debug.inspect)")
        end
    elseif saved[k] ~= nil then
        setFilmback(node, saved[k].constrain)
        saved[k] = nil
    end
end

-- Cameras are tracked like the widgets: NotifyOnNewObject (subclasses included) plus one FindAllOf per class at
-- start for the ones that already existed. The sweep only walks these small sets.
local CAMERA_CLASSES = {
    { name = "CameraComponent", path = "/Script/Engine.CameraComponent" },
    { name = "PlayerCameraManager", path = "/Script/Engine.PlayerCameraManager" },
    { name = "FilmbackCameraNode", path = "/Script/GameplayCameras.FilmbackCameraNode" },
}
local camSets, camListening, camScanned, camTmpl = {}, {}, {}, {}
local function camApply(name, o, active)
    if name == "CameraComponent" then applyCamera(o, active)
    elseif name == "PlayerCameraManager" then applyManager(o, active)
    else applyFilmback(o, active) end
end
local function camTrack(name, o)
    local k = key(o)
    if not k then return end
    local t = camSets[name]
    if not t then t = {}; camSets[name] = t end
    t[k] = o
    camTmpl[k] = nil
end

local function listenCameras()
    for _, c in ipairs(CAMERA_CLASSES) do
        if not camListening[c.name] then
            local name = c.name
            local h = Mod.onObject(c.path, function(o)
                camTrack(name, o)
                -- Blueprint defaults may overwrite the values right after construction: apply now and next frame
                if lastVp then pcall(camApply, name, o, wantActive(lastVp)) end
                Mod.timer.nextFrame(function()
                    if lastVp and isValid(o) then pcall(camApply, name, o, wantActive(lastVp)) end
                end)
            end)
            if h then camListening[name] = true end
        end
    end
end

-- One class per call: the first scan of each, then a rescan every ~2 s only for a class without a listener.
local function scanCameraStep()
    for _, c in ipairs(CAMERA_CLASSES) do
        local due = not camScanned[c.name] or (not camListening[c.name] and tickN - camScanned[c.name] >= 25)
        if due then
            camScanned[c.name] = tickN
            local t = {}
            for _, o in ipairs(FindAllOf(c.name) or {}) do
                local k = key(o)
                if k then t[k] = o end
            end
            camSets[c.name] = t
            return true
        end
    end
    return false
end

local function sweepCameras(active)
    if not active and next(saved) == nil then return end
    for _, c in ipairs(CAMERA_CLASSES) do
        local t = camSets[c.name]
        if t then
            for k, o in pairs(t) do
                local tm = camTmpl[k]
                if not isValid(o) then
                    t[k] = nil
                    camTmpl[k] = nil
                else
                    if tm == nil then tm = isTemplate(o); camTmpl[k] = tm end
                end
                if t[k] and not tm then
                    local ok, err = pcall(camApply, c.name, o, active)
                    if not ok then logOnce(c.name, err) end
                end
            end
        end
    end
end

-- Dialogue mattes: hide the root canvas (not the widget) so the scripted parent transitions still finish.
local function fixLetterBox(w, active)
    local tree = w.WidgetTree
    if not isValid(tree) then return end
    local root = tree.RootWidget
    if not isValid(root) then return end
    local st = stateOf(w)
    local vis = visibilityOf(root)
    if active then
        if vis ~= VIS_HIDDEN then
            st.origVis = vis
            root:SetVisibility(VIS_HIDDEN)
        end
    elseif st.origVis ~= nil then
        root:SetVisibility(st.origVis)
        st.origVis = nil
    end
end

---------------------------------------------------------------------------------------------------
-- videos and fullscreen media
---------------------------------------------------------------------------------------------------
local function fixBoot(w, active, vp)
    if not inViewport(w) then return end
    local logo = child(w, "AA_logo")
    if logo then
        if active then
            local sx, sy = coverScale(vp.aspect, mediaAspect(w))
            setRenderScale(logo, sx, sy, 0.5, 0.5)
        else
            resetRenderScale(logo)
        end
    end
    if active then fillSlot(child(w, "Black")) end
end

local function fixFullscreenMovie(w, active)
    if not active then return end
    local st = stateOf(w)
    if st.movieDone then return end
    local ms = child(w, "MovieScale")
    if ms then ms:SetStretch(STRETCH_SCALE_TO_FILL) end
    w:SetClipping(CLIP_ALWAYS)
    local tree = w.WidgetTree
    if isValid(tree) and isValid(tree.RootWidget) then tree.RootWidget:SetClipping(CLIP_ALWAYS) end
    st.movieDone = true
end

---------------------------------------------------------------------------------------------------
-- UI frames and HUD
---------------------------------------------------------------------------------------------------
local function fixTitle(w, active, vp)
    local st = stateOf(w)
    local movie = child(w, "Movie")
    if active then
        -- Keep the background video behind the ornate border; preserve the frame's own Z-order so it stays
        -- above edge-anchored buttons (including the loader's Mods button) just like vanilla.
        if not st.zDone then
            if movie and isValid(movie.Slot) then movie.Slot:SetZOrder(-2) end
            st.zDone = true
        end
        if movie then
            local sx, sy = coverScale(vp.aspect, mediaAspect(w))
            setRenderScale(movie, sx, sy, 0.5, 0.5)
        end
        local inset = math.max(0, vp.w - vp.h * SRC_ASPECT) * 0.078 / vp.dpi
        if not st.shiftLogged then
            st.shiftLogged = true
            for _, n in ipairs({ "VerticalBox_1", "Box_StreamGuide", "Version" }) do
                pcall(function()
                    local sl = child(w, n).Slot
                    local an, pos, al = sl:GetAnchors(), sl:GetPosition(), sl:GetAlignment()
                    Mod.log("title %s: anchor %.2f-%.2f pos %.1f align %.2f (inset %.1f)", n, an.Minimum.X,
                        an.Maximum.X, pos.X, al.X, inset)
                end)
            end
        end
        for _, n in ipairs({ "VerticalBox_1", "Box_StreamGuide", "Version" }) do shiftX(w, n, inset) end
        for _, n in ipairs({ "Button_DeleteSaveGame", "©Alliance Arts Inc." }) do shiftX(w, n, -inset) end
    else
        if movie then resetRenderScale(movie) end
        for _, n in ipairs({ "VerticalBox_1", "Box_StreamGuide", "Version", "Button_DeleteSaveGame",
                             "©Alliance Arts Inc." }) do shiftX(w, n, nil) end
    end
end

local function frameIsActive(w)
    local v = visibilityOf(w)
    if v == nil or v == VIS_COLLAPSED or v == VIS_HIDDEN then return false end
    local frame = child(w, "WB_Common_Frame")
    if not frame then return false end
    local fv = visibilityOf(frame)
    if fv == nil or fv == VIS_COLLAPSED or fv == VIS_HIDDEN then return false end
    local ok, op = pcall(function() return frame:GetRenderOpacity() end)
    return ok and type(op) == "number" and op > 0
end

local function fixBeforeStart(w, active, vp)
    -- the shifts track the frame artwork; with the frame hidden the buttons keep their own (edge-anchored) positions
    local frameShown = (Mod.config.get("frameStyle") or "Stretch") ~= "Hide"
    if active and frameShown and frameIsActive(w) then
        shiftX(w, "StatusCheckButton", -(vp.w * 0.078 / vp.dpi))
        shiftX(w, "GameMenuOpenButton", math.max(0, vp.w - vp.h * SRC_ASPECT) * 0.0725 / vp.dpi)
    else
        shiftX(w, "StatusCheckButton", nil)
        shiftX(w, "GameMenuOpenButton", nil)
    end
end

-- Pin a horizontally stretched (or centre-anchored) canvas child to the left or right edge of a 1920-wide design canvas,
-- keeping its width and its distance from that edge.
local DESIGN_W = 1920
local function pinEdge(w, name, edge) -- edge: 0 = left, 1 = right
    local cw = child(w, name)
    if not cw then return end
    local s = cw.Slot
    if not isValid(s) or classNameOf(s) ~= "CanvasPanelSlot" then return end
    local a = s:GetAnchors()
    local o = s:GetOffsets()
    local al = s:GetAlignment()
    if a.Minimum.X == edge and a.Maximum.X == edge and al.X == 0 then return end
    local leftPx, widthPx
    if a.Minimum.X ~= a.Maximum.X then
        leftPx = a.Minimum.X * DESIGN_W + o.Left
        widthPx = a.Maximum.X * DESIGN_W - o.Right - leftPx
    else
        widthPx = o.Right
        leftPx = a.Minimum.X * DESIGN_W + o.Left - al.X * widthPx
    end
    s:SetAnchors({ Minimum = { X = edge, Y = a.Minimum.Y }, Maximum = { X = edge, Y = a.Maximum.Y } })
    s:SetAlignment({ X = 0, Y = al.Y })
    s:SetOffsets({ Left = leftPx - edge * DESIGN_W, Top = o.Top, Right = widthPx, Bottom = o.Bottom })
end

-- Runs every pass: pinEdge returns early when a widget is already pinned, and re-pins when the game stretches the hands
-- again (new round, rule change) or the children were not ready yet on an earlier pass.
local PIN_RIGHT = { "Root_Hand_Right", "Hand_R", "Root_Hand_text_Right" }
local PIN_LEFT = { "Root_Hand_Left", "Hand_L", "Root_Hand_Left_text" }
local function fixChoise(w, active)
    if not active then return end
    for _, n in ipairs(PIN_RIGHT) do pinEdge(w, n, 1) end
    for _, n in ipairs(PIN_LEFT) do pinEdge(w, n, 0) end
end

---------------------------------------------------------------------------------------------------
-- transparent animations (contain scaling) and 5-strip framed skill cut-ins
---------------------------------------------------------------------------------------------------
local FRAMED_SKILLS = {
    T_PLAYER_BELL_A = true, T_PLAYER_COINTOSS_A_01 = true, T_PLAYER_DOPING_A = true, T_PLAYER_HAMMER_A = true,
    T_PLAYER_ICEPICK_A = true, T_PLAYER_LIGHTER_A = true, T_PLAYER_PRAY_A = true, T_PLAYER_PRAY_SOUL_A = true,
    T_PLAYER_PUKEYKISS_A = true, T_PLAYER_RESETSHOT_A = true, T_PLAYER_TWOHAND_A = true,
}

local slices = {}      -- widget address -> layout
local sliceSeq = 0

local function textureAspect(tex)
    if not isValid(tex) then return SRC_ASPECT end
    local ok, r = pcall(function()
        local x, y = tex.SizeX, tex.SizeY
        if type(x) == "number" and type(y) == "number" and x > 0 and y > 0 then return x / y end
        x, y = tex:GetSurfaceWidth(), tex:GetSurfaceHeight()
        if type(x) == "number" and type(y) == "number" and x > 0 and y > 0 then return x / y end
    end)
    if ok and type(r) == "number" then return r end
    return SRC_ASPECT
end

local function mediaSourceName(w)
    local ok, n = pcall(function()
        local ms = w["Media Source"]
        if not isValid(ms) then return nil end
        return (nameOf(ms):gsub("_$", ""))
    end)
    return ok and n or nil
end

local function chromaMaterial(img)
    local ok, m = pcall(function() return img.Brush.ResourceObject end)
    if ok and isValid(m) and nameOf(m):find("MID_BaseM_ChromaKeySimple", 1, true) then return m end
    return nil
end

-- Padding and alignment of an overlay slot. OverlaySlot has no getter functions here, so the reflected properties are
-- read; the struct is copied into a plain table so it can be handed back to SetPadding.
local function readSlotLayout(s)
    local rec = {}
    pcall(function()
        local p = s.Padding
        rec.pad = { Left = p.Left, Top = p.Top, Right = p.Right, Bottom = p.Bottom }
    end)
    pcall(function() rec.h = s.HorizontalAlignment end)
    pcall(function() rec.v = s.VerticalAlignment end)
    if rec.pad == nil then pcall(function() rec.pad = s:GetPadding() end) end
    if rec.h == nil then pcall(function() rec.h = s:GetHorizontalAlignment() end) end
    if rec.v == nil then pcall(function() rec.v = s:GetVerticalAlignment() end) end
    return rec
end

-- Replace `old` with `new` in an overlay at the same index. ReplaceChildAt keeps the index; if it is not exposed the
-- tail of the overlay is removed and re-added in order (slot padding/alignment are copied).
local function swapChild(overlay, old, new)
    local n = overlay:GetChildrenCount()
    local idx
    for i = 0, n - 1 do
        local c = overlay:GetChildAt(i)
        if isValid(c) and key(c) == key(old) then idx = i break end
    end
    if idx == nil then return nil end
    local ok, res = pcall(function() return overlay:ReplaceChildAt(idx, new) end)
    if ok and res ~= false then return idx end
    local tail = {}
    for i = idx + 1, n - 1 do
        local c = overlay:GetChildAt(i)
        local rec = { w = c }
        pcall(function()
            local l = readSlotLayout(c.Slot)
            rec.pad, rec.h, rec.v = l.pad, l.h, l.v
        end)
        tail[#tail + 1] = rec
    end
    for i = n - 1, idx, -1 do overlay:RemoveChildAt(i) end
    overlay:AddChildToOverlay(new)
    for _, rec in ipairs(tail) do
        local s = overlay:AddChildToOverlay(rec.w)
        if rec.pad then pcall(function() s:SetPadding(rec.pad) end) end
        if rec.h then pcall(function() s:SetHorizontalAlignment(rec.h) end) end
        if rec.v then pcall(function() s:SetVerticalAlignment(rec.v) end) end
        if rec.h == nil then logOnce("swapChild", "could not read the layout of " .. nameOf(rec.w)) end
    end
    return idx
end

-- Five panes along one axis: two outer strips pinned to the edges at their native scale, one centre strip at native
-- scale, two filler strips stretched between them. `k` is the fraction of the canvas a full-height 16:9 picture covers.
-- Returns rows of {a0, a1, s0, s1}: canvas-fraction range and source-fraction range along the slicing axis.
local function stripGeometry(k, b, c0, c1)
    local cw = (c1 - c0) * k
    local cl, cr = 0.5 - cw / 2, 0.5 + cw / 2
    return {
        { 0,         b * k,     0,      b },
        { b * k,     cl,        b,      c0 },
        { cl,        cr,        c0,     c1 },
        { cr,        1 - b * k, c1,     1 - b },
        { 1 - b * k, 1,         1 - b,  1 },
    }
end

local function sliceGeometry(aspect, L)
    if L and L.frame then -- menu frames use the cut-in frame texture: same border and centre, always horizontal
        return true, stripGeometry(SRC_ASPECT / math.max(aspect, SRC_ASPECT), 0.082, 0.20, 0.80)
    end
    if aspect > SRC_ASPECT then
        return true, stripGeometry(SRC_ASPECT / aspect, 0.082, 0.20, 0.80)
    end
    return false, stripGeometry(aspect / SRC_ASPECT, 0.145, 0.22, 0.78)
end

local function layoutPanes(L, aspect)
    local horizontal, geo = sliceGeometry(aspect, L)
    for i, g in ipairs(geo) do
        local p = L.panes[i]
        local span = g[4] - g[3]
        local pmin, pmax = g[1], g[2]
        local imin, imax = -g[3] / span, (1 - g[3]) / span
        if horizontal then
            p.pane.Slot:SetAnchors({ Minimum = { X = pmin, Y = 0 }, Maximum = { X = pmax, Y = 1 } })
            p.img.Slot:SetAnchors({ Minimum = { X = imin, Y = 0 }, Maximum = { X = imax, Y = 1 } })
        else
            p.pane.Slot:SetAnchors({ Minimum = { X = 0, Y = pmin }, Maximum = { X = 1, Y = pmax } })
            p.img.Slot:SetAnchors({ Minimum = { X = 0, Y = imin }, Maximum = { X = 1, Y = imax } })
        end
        p.pane.Slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
        p.img.Slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
    end
    L.aspect = aspect
end

local function umgClass(n)
    local c = StaticFindObject("/Script/UMG." .. n)
    if not isValid(c) then error("class not found: " .. n) end
    return c
end

local function buildSlices(w, img, overlay, setBrush, aspect, isFrame)
    local tree = w.WidgetTree
    sliceSeq = sliceSeq + 1
    local tag = "PNDM_UW_" .. sliceSeq
    local canvas = StaticConstructObject(umgClass("CanvasPanel"), tree, FName(tag))
    if not isValid(canvas) then error("canvas construct failed") end
    canvas:SetVisibility(VIS_HITTEST_INVIS)
    local L = { canvas = canvas, img = img, overlay = overlay, panes = {}, frame = isFrame }
    for i = 1, 5 do
        local pane = StaticConstructObject(umgClass("CanvasPanel"), tree, FName(tag .. "_P" .. i))
        local im = StaticConstructObject(umgClass("Image"), tree, FName(tag .. "_I" .. i))
        if not (isValid(pane) and isValid(im)) then error("strip construct failed") end
        pane:SetClipping(CLIP_ALWAYS)
        setBrush(im)
        canvas:AddChildToCanvas(pane)
        pane.Slot:SetAutoSize(false)
        pane:AddChildToCanvas(im)
        im.Slot:SetAutoSize(false)
        L.panes[i] = { pane = pane, img = im }
    end
    layoutPanes(L, aspect)
    -- remember the original slot so it can be restored
    pcall(function()
        local s = img.Slot
        L.slot = readSlotLayout(s)
    end)
    local idx = swapChild(overlay, img, canvas)
    if idx == nil then error("original image not found in overlay") end
    -- Keep the original image inside the widget tree, parked at zero size in the strip canvas. Out of the tree only our
    -- Lua reference would hold it, which does not keep it alive: once the game's garbage collector freed it, reading it
    -- (its fade is mirrored onto the strips every pass) crashed the game.
    local okKeep, errKeep = pcall(function()
        canvas:AddChildToCanvas(img)
        local s = img.Slot
        s:SetAutoSize(false)
        s:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } })
        s:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
    end)
    if not okKeep then
        -- cannot keep it alive: undo rather than risk reading a freed object later
        swapChild(overlay, canvas, img)
        error("could not keep the original image in the tree: " .. tostring(errKeep))
    end
    L.parked = true
    pcall(function()
        local s = canvas.Slot
        s:SetHorizontalAlignment(ALIGN_FILL)
        s:SetVerticalAlignment(ALIGN_FILL)
    end)
    return L
end

local function unslice(L)
    if isValid(L.canvas) and isValid(L.img) and isValid(L.overlay) then
        if L.parked then pcall(function() L.img:RemoveFromParent() end) end
        swapChild(L.overlay, L.canvas, L.img)
        local okS, s = pcall(function() return L.img.Slot end)
        if okS and s and L.slot then
            if L.slot.pad then pcall(function() s:SetPadding(L.slot.pad) end) end
            if L.slot.h then pcall(function() s:SetHorizontalAlignment(L.slot.h) end) end
            if L.slot.v then pcall(function() s:SetVerticalAlignment(L.slot.v) end) end
        end
    end
end

-- Does this RunSkill widget currently qualify for slicing? Returns overlay, material or nil.
local function sliceCandidate(w, img)
    local name = mediaSourceName(w)
    if not name or not FRAMED_SKILLS[name] then return nil end
    local mat = chromaMaterial(img)
    if not mat then return nil end
    return mat
end

local function syncSlice(L, img)
    if not isValid(L.canvas) then return end
    local v = visibilityOf(img)
    if v == VIS_COLLAPSED or v == VIS_HIDDEN then
        if visibilityOf(L.canvas) ~= v then L.canvas:SetVisibility(v) end
    elseif visibilityOf(L.canvas) ~= VIS_HITTEST_INVIS then
        L.canvas:SetVisibility(VIS_HITTEST_INVIS)
    end
    -- RenderOpacity is read as a property (cached by the loader) rather than through GetRenderOpacity() calls
    pcall(function()
        local op = img.RenderOpacity
        if type(op) == "number" and math.abs(L.canvas.RenderOpacity - op) > 0.001 then L.canvas:SetRenderOpacity(op) end
    end)
end

local function fixRunSkill(w, active, vp)
    if not inViewport(w) then return end
    local img = child(w, "Image")
    if not img then return end
    local k = key(w)
    local L = slices[k]
    if L and not isValid(L.canvas) then slices[k] = nil; L = nil end -- generated canvas gone: prune

    local slicing = active and Mod.config.get("sliceSkills") and vp.aspect ~= SRC_ASPECT
    if slicing then
        local overlay
        if L then overlay = L.overlay else
            local ok, p = pcall(function() return img:GetParent() end)
            if ok and isValid(p) and classNameOf(p) == "Overlay" then overlay = p end
        end
        local mat = overlay and sliceCandidate(w, img)
        if mat then
            if not L then
                if slicesBuiltThisTick >= 1 then return end
                slicesBuiltThisTick = slicesBuiltThisTick + 1
                L = buildSlices(w, img, overlay, function(im) im:SetBrushFromMaterial(mat) end, vp.aspect, false)
                slices[k] = L
                resetRenderScale(img)
            elseif math.abs(L.aspect - vp.aspect) > 0.001 then
                layoutPanes(L, vp.aspect)
            end
            syncSlice(L, img)
            return
        end
    end
    if L then unslice(L); slices[k] = nil end

    if active then
        local sx, sy = containScale(vp.aspect, mediaAspect(w))
        setRenderScale(img, sx, sy, 0.5, 0.5)
    else
        resetRenderScale(img)
    end
end

-- Absolute-space geometry of a widget: local size plus the absolute left/right edges.
local function geomOf(widget)
    local ok, r = pcall(function()
        local lib = StaticFindObject("/Script/UMG.Default__SlateBlueprintLibrary")
        local g = widget:GetCachedGeometry()
        local sz = lib:GetLocalSize(g)
        local a0 = lib:LocalToAbsolute(g, { X = 0, Y = 0 })
        local a1 = lib:LocalToAbsolute(g, { X = sz.X, Y = sz.Y })
        return { w = sz.X, h = sz.Y, x0 = a0.X, x1 = a1.X }
    end)
    if ok and r and r.w > 0 and r.h > 0 then return r end
    return nil
end

-- Frames that sit 16:9 at the left of a wider screen: the title, the loader's Mods panel and the pick-a-shot screen.
-- The pause menu and Settings keep their centred 16:9 frame and are never touched.
local WIDE_FRAME_OWNERS = { "WB_Title_C", "WB_MainGame_BeforeStart_V2_C", "WB_MainGame_BeforeStart_C",
                            "WB_MainGame_DrawCard_C", "WB_MainGame_HandCheck_C" }
local function frameOwner(w)
    local fn = fullNameOf(w)
    for _, o in ipairs(WIDE_FRAME_OWNERS) do
        if fn:find(o, 1, true) then return o, true end
    end
    -- created on its own (not inside another widget's tree), e.g. the loader's Mods panel frame
    if not fn:find(".WidgetTree", 1, true) then return "standalone " .. nameOf(w), true end
    return fn, false
end


local function fixCommonFrame(w, active, vp)
    local style = Mod.config.get("frameStyle") or "Stretch"
    local st = stateOf(w)
    local k = key(w)
    local L = slices[k]
    if L and not isValid(L.canvas) then slices[k] = nil; L = nil end
    local frame = child(w, "Frame")

    local function restore()
        if L then unslice(L); slices[k] = nil; L = nil end
        if st.frameHidden and frame then
            pcall(function() frame:SetVisibility(st.frameOrigVis or 0) end)
            pcall(function() frame:SetRenderOpacity(1) end)
            st.frameHidden = nil
        end
    end

    if not active and not L and not st.frameHidden then
        return
    end
    if st.frameWide == nil then
        local owner, wide = frameOwner(w)
        st.frameWide = wide
        Mod.log("frame of %s: %s", owner, wide and ("wide, style " .. style) or "centred, left alone")
    end
    if not active or style == "Leave 16:9" or not st.frameWide then
        restore()
        return
    end
    if L and style ~= "Stretch" then restore() end
    if L then
        -- measuring the on-screen size costs three engine calls: every pass while the frame settles after being built
        -- (it widens once its slot fills), then only every ~2 s or when the screen shape changes
        L.checks = (L.checks or 0) + 1
        if L.checks <= 12 or vp.changed or tickN - (L.geoAt or 0) >= 25 then
            L.geoAt = tickN
            pcall(fillSlot, w)
            local pg = geomOf(w)
            if pg and math.abs(pg.w / pg.h - L.aspect) > 0.01 then layoutPanes(L, pg.w / pg.h) end
        end
        syncSlice(L, L.img)
        return
    end
    if not frame then return end

    -- Hide: the game's own animations put the frame back, so this is checked and re-applied every pass
    if style == "Hide" then
        if not st.frameHidden then
            st.frameOrigVis = visibilityOf(frame) or 0
            st.frameHidden = true
            st.frameHiddenAt = tickN
        end
        local v = visibilityOf(frame)
        if v ~= VIS_COLLAPSED then
            pcall(function() frame:SetVisibility(VIS_COLLAPSED) end)
            st.frameReapplied = (st.frameReapplied or 0) + 1
        end
        local okO, o = pcall(function() return frame.RenderOpacity end)
        if not okO or o ~= 0 then pcall(function() frame:SetRenderOpacity(0) end) end
        if not st.frameReported and tickN - st.frameHiddenAt >= 40 then
            st.frameReported = true
            Mod.log("frame hide check %s: visibility %s, opacity %s, re-applied %d times", fullNameOf(frame),
                tostring(visibilityOf(frame)), tostring(okO and o), st.frameReapplied or 0)
        end
        return
    end
    if st.frameFailed then return end
    local ovl
    local okP, par = pcall(function() return frame:GetParent() end)
    if okP and isValid(par) and classNameOf(par) == "Overlay" then ovl = par end
    if not ovl then
        st.frameFailed = true
        Mod.log("frame: parent of Frame is %s, not an Overlay; left alone", okP and classNameOf(par) or "?")
        return
    end

    local vis = visibilityOf(w)
    if vis == VIS_COLLAPSED or vis == VIS_HIDDEN then return end
    local pg = geomOf(w)
    if not pg then return end
    if slicesBuiltThisTick >= 1 then return end

    -- Stretch: replace the Frame image with five strips (native corners and centre, stretched fillers), the same cut as
    -- the framed skill cut-ins, whose frame is the same texture
    local ok, err = pcall(fillSlot, w)
    if not ok then logOnce("WB_Common_Frame(self)", err) end
    local tex
    local okT, t = pcall(function() return frame.Brush.ResourceObject end)
    if okT and isValid(t) then tex = t end
    if not tex then
        st.frameFailed = true
        Mod.log("frame stretch: no texture on the Frame brush")
        return
    end
    slicesBuiltThisTick = slicesBuiltThisTick + 1
    local okB, res = pcall(buildSlices, w, frame, ovl, function(im) im:SetBrushFromTexture(tex, false) end,
        pg.w / pg.h, true)
    if okB then
        slices[k] = res
        Mod.log("frame stretch: strips built (parent aspect %.3f, texture %s)", res.aspect or 0, nameOf(tex))
    else
        -- may simply be too early (built from the Construct hook): retry on the next passes, give up after three
        st.frameFails = (st.frameFails or 0) + 1
        if st.frameFails >= 3 then
            st.frameFailed = true
            Mod.log("frame stretch failed: %s", tostring(res))
        end
    end
end

-- Sets scale and pivot unless the widget already has them. The widget Blueprint writes RenderTransform itself, so a
-- cached "already applied" flag is not enough: read the live values back. If they cannot be read, just set them.
local function applyScaleChecked(img, sx, sy, px, py, tx)
    -- keep a mirror flip the Blueprint may have set (negative scale)
    pcall(function()
        local t = img.RenderTransform
        if t.Scale.X < 0 then sx = -math.abs(sx) end
        if t.Scale.Y < 0 then sy = -math.abs(sy) end
    end)
    local ok, same = pcall(function()
        local t, p = img.RenderTransform, img.RenderTransformPivot
        return math.abs(t.Scale.X - sx) < 1e-3 and math.abs(t.Scale.Y - sy) < 1e-3
            and math.abs(p.X - px) < 1e-3 and math.abs(p.Y - py) < 1e-3
    end)
    if not (ok and same) then
        img:SetRenderScale({ X = sx, Y = sy })
        img:SetRenderTransformPivot({ X = px, Y = py })
    end
    if tx ~= nil then
        local okT, ty = pcall(function()
            local t = img.RenderTransform.Translation
            if math.abs(t.X - tx) < 0.5 then return nil end
            return t.Y
        end)
        if okT and ty ~= nil then img:SetRenderTranslation({ X = tx, Y = ty }) end
    end
end

-- Cheer clips sit against the right edge (the raised glass is drawn there); everything else, drinking included, stays
-- centred so the glass meets the player's mouth in the middle of the screen.
local function animPivot(texName)
    if texName and texName:lower():find("cheer", 1, true) then return 1.0, 0.5 end
    return 0.5, 0.5
end
local seenAnimTex = {}

local ANIM_IMAGES = { "Image", "Image_Reverse" }
local function fixPlayerAnimation(w, active, vp)
    if not inViewport(w) then return end
    local st = stateOf(w)
    if not active then
        if st.animTouched then
            for _, n in ipairs(ANIM_IMAGES) do
                local img = child(w, n)
                if img then pcall(applyScaleChecked, img, 1, 1, 0.5, 0.5) end  -- Blueprint re-sets its offset itself
            end
            st.animTouched = nil
        end
        return
    end
    local tex
    local okT, t = pcall(function() return w.Texture2DArray end)
    if okT and isValid(t) then tex = t end
    local texName = tex and nameOf(tex) or nil
    local px, py = animPivot(texName)
    local tag = texName or "(Texture2DArray unreadable)"
    if not seenAnimTex[tag] then
        seenAnimTex[tag] = true
        Mod.log("player animation %s: pivot %.1f", tag, px)
        Mod.timer.after(500, function()
            if not isValid(w) then return end
            for _, n in ipairs(ANIM_IMAGES) do
                pcall(function()
                    local img = child(w, n)
                    if not img then return end
                    local t, pv = img.RenderTransform, img.RenderTransformPivot
                    local g = geomOf(img)
                    local sl = img.Slot
                    local slotInfo = classNameOf(sl)
                    pcall(function()
                        local a, o = sl:GetAnchors(), sl:GetOffsets()
                        slotInfo = string.format("%s anchors %.2f-%.2f offsets %.0f,%.0f,%.0f,%.0f", slotInfo,
                            a.Minimum.X, a.Maximum.X, o.Left, o.Top, o.Right, o.Bottom)
                    end)
                    Mod.log("  %s %s: vis %s scale %.3f,%.3f pivot %.2f trans %.0f,%.0f box x %.0f-%.0f (w %.0f) slot %s",
                        tag, n, tostring(visibilityOf(img)), t.Scale.X, t.Scale.Y, pv.X, t.Translation.X,
                        t.Translation.Y, g and g.x0 or -1, g and g.x1 or -1, g and g.w or -1, slotInfo)
                end)
            end
        end)
    end
    -- every clip is a 16:9 picture; the Texture2DArray's own size reports a wrong aspect (~4.25), so it is not used
    local sx, sy = containScale(vp.aspect, SRC_ASPECT)
    local img, rev = child(w, "Image"), child(w, "Image_Reverse")
    local function shown(x)
        local v = x and visibilityOf(x)
        return v ~= nil and v ~= VIS_COLLAPSED and v ~= VIS_HIDDEN
    end
    -- Double-Fist shows both: Image is the right hand, Image_Reverse its mirror (the left hand)
    local both = shown(img) and shown(rev)
    local drink = texName and texName:lower():find("drink", 1, true)
    local function offsetX(prop)
        local ok, v = pcall(function() return w[prop].X end)
        return ok and type(v) == "number" and v or nil
    end
    -- The Blueprint shifts the drink clip by its "Image Offset" (350 units). With one hand it is dropped so the glass
    -- meets the mouth; with two hands the offsets (+350 / -350) are what keep the hands apart, so they are kept.
    local txImg, txRev
    if drink and not both then
        txImg, txRev = 0, 0
    elseif drink then
        txImg, txRev = offsetX("Image Offset"), offsetX("Image Reverse Offset")
    end
    -- The mirrored image is flipped (negative X scale), so its pivot is mirrored too: it must cover the mirror image of
    -- the right hand's range. For pivot p and scale s that is (1 - p(1 - s)) / (1 + s): 0.5 stays 0.5, the right edge
    -- (1) becomes s / (1 + s), which puts the flipped picture against the left edge.
    local pxRev = (1 - px * (1 - sx)) / (1 + sx)
    if img then applyScaleChecked(img, sx, sy, px, py, txImg) end
    if rev then applyScaleChecked(rev, sx, sy, pxRev, py, txRev) end
    st.animTouched = true
end

local function uiActiveNow()
    return wantActive(lastVp) and Mod.config.get("uiMode") ~= "Centered 16:9"
end

-- Post-hooks re-apply the scale right after the Blueprint has set a new texture (and its own transform).
local ANIM_FUNCS = { "ChobiSetTextureArray", "ChobiSetTexture", "ChobiChangeImageTexture", "ChobiPlayIn" }
local animHooked, animHookTries = false, 0
local ANIM_EXTRA = { "Change Animation", "Start Timer" }
local extraHooks = {
    -- { class, function, fixer }
    { "WB_Common_Frame_C", "Construct" }, { "WB_Common_Frame_C", "PreConstruct" },
    { "WB_Choise_C", "ChobiPlayIn" }, { "WB_Choise_C", "ChobiSetTextureArray" },
    { "WB_Choise_C", "ChobiChangeImageTexture" }, { "WB_Choise_C", "Construct" },
}
for _, f in ipairs(ANIM_EXTRA) do extraHooks[#extraHooks + 1] = { "WB_PlayerAnimation_C", f } end
local FIXER_BY_CLASS, CLASS_NAMES  -- filled after FIXERS below
local extraDone, extraTries = {}, {}
local function hookExtra()
    for i, h in ipairs(extraHooks) do
        if not extraDone[i] and (extraTries[i] or 0) < 5 then
            local cn, fname = h[1], h[2]
            if firstInstance(cn) then
                extraTries[i] = (extraTries[i] or 0) + 1
                local ok = Mod.hook(CLASS_PATHS[cn] .. ":" .. fname, nil, function(self)
                    pcall(function()
                        local w = unwrap(self)
                        local fn = FIXER_BY_CLASS[cn]
                        if fn and isValid(w) and isInstance(w) and lastVp then
                            local active = wantActive(lastVp)
                            fn(w, lastVp, active, active and Mod.config.get("uiMode") ~= "Centered 16:9")
                        end
                    end)
                end)
                if ok then extraDone[i] = true; Mod.log.debug("hooked %s:%s", cn, fname) end
            end
        end
    end
end

local function hookAnimation()
    hookExtra()
    if animHooked or animHookTries >= 5 or not firstInstance("WB_PlayerAnimation_C") then return end
    animHookTries = animHookTries + 1
    local n, lastErr = 0, nil
    for _, fname in ipairs(ANIM_FUNCS) do
        local h, err = Mod.hook(CLASS_PATHS.WB_PlayerAnimation_C .. ":" .. fname, nil, function(self)
            pcall(function()
                local w = unwrap(self)
                if isInstance(w) and lastVp then fixPlayerAnimation(w, uiActiveNow(), lastVp) end
            end)
        end)
        if h then n = n + 1 else lastErr = err end
    end
    if n > 0 then
        animHooked = true
        Mod.log("animation hooks installed: %d of %d", n, #ANIM_FUNCS)
    elseif animHookTries >= 5 then
        Mod.log("animation hooks not installed: %s", tostring(lastErr))
    end
end

---------------------------------------------------------------------------------------------------
-- "Centered 16:9" UI mode (older behaviour): pin each root widget to a centred 16:9 box once
---------------------------------------------------------------------------------------------------
local paddedWidgets = {}
local function applyCentered(active, vp)
    if not (active and vp and Mod.config.get("uiMode") == "Centered 16:9") then return end
    local sizeY = vp.h / vp.dpi
    local sizeX = sizeY * 16 / 9
    local offX = math.max(0, (vp.w / vp.dpi - sizeX) / 2)
    for _, w in ipairs(FindAllOf("UserWidget") or {}) do
        pcall(function()
            if not isValid(w) or not w:IsInViewport() then return end
            local k = key(w)
            if k == nil or paddedWidgets[k] then return end
            w:SetAnchorsInViewport({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } })
            w:SetDesiredSizeInViewport({ X = sizeX, Y = sizeY })
            w:SetPositionInViewport({ X = offX, Y = 0 }, false)
            paddedWidgets[k] = true
        end)
    end
end

---------------------------------------------------------------------------------------------------
-- main update
---------------------------------------------------------------------------------------------------
-- className -> fixer(w, vp, active, uiActive); the order is the order of the pass.
local FIXERS = {
    { "WB_LetterBox_C", function(w, vp, a, ui) fixLetterBox(w, a) end },
    { "WB_Boot_C", function(w, vp, a, ui) fixBoot(w, ui, vp) end },
    { "BCS_FullscreenMovieWidget", function(w, vp, a, ui) fixFullscreenMovie(w, ui) end },
    { "WB_Common_Frame_C", function(w, vp, a, ui) fixCommonFrame(w, ui, vp) end },
    { "WB_Title_C", function(w, vp, a, ui) fixTitle(w, ui, vp) end },
    { "WB_MainGame_BeforeStart_V2_C", function(w, vp, a, ui) fixBeforeStart(w, ui, vp) end },
    { "WB_MainGame_BeforeStart_C", function(w, vp, a, ui) fixBeforeStart(w, ui, vp) end },
    { "WB_Choise_C", function(w, vp, a, ui) fixChoise(w, ui) end },
    { "WB_MainGame_RunSkill_C", function(w, vp, a, ui) fixRunSkill(w, ui, vp) end },
    { "WB_PlayerAnimation_C", function(w, vp, a, ui) fixPlayerAnimation(w, ui, vp) end },
}
FIXER_BY_CLASS, CLASS_NAMES = {}, {}
for _, f in ipairs(FIXERS) do FIXER_BY_CLASS[f[1]] = f[2]; CLASS_NAMES[#CLASS_NAMES + 1] = f[1] end

-- A new widget is fixed on the next frame (its widget tree exists by then) instead of waiting for the next pass.
local function fixNew(className, o)
    if not (lastVp and isValid(o)) or isTemplate(o) or not fullNameOf(o):find("/Engine/Transient", 1, true) then return end
    local active = wantActive(lastVp)
    local ok, err = pcall(FIXER_BY_CLASS[className], o, lastVp, active, active and uiActiveNow())
    if not ok then logOnce(className, err) end
end

-- New widgets arrive in bursts (a card screen creates a dozen at once). Their fixes are queued and run within a small
-- time budget per frame, so the first-time cost is spread over a few frames instead of one long stall.
local NEW_BUDGET_MS = 3
local newQueue, newHead, newScheduled = {}, 1, false
local clockFn = (os and os.clock) or nil
local function drainNew()
    newScheduled = false
    local t0 = clockFn and clockFn()
    local done = 0
    while newHead <= #newQueue do
        local item = newQueue[newHead]
        newQueue[newHead] = nil
        newHead = newHead + 1
        fixNew(item[1], item[2])
        done = done + 1
        if not t0 or (clockFn() - t0) * 1000 >= NEW_BUDGET_MS then break end
    end
    if newHead > #newQueue then
        newQueue, newHead = {}, 1
    elseif not newScheduled then
        newScheduled = true
        Mod.timer.nextFrame(drainNew)
    end
end
local function queueNew(className, o)
    newQueue[#newQueue + 1] = { className, o }
    if not newScheduled then
        newScheduled = true
        Mod.timer.nextFrame(drainNew)
    end
end

---------------------------------------------------------------------------------------------------
-- other mods: Mod.ui.overlay images (fit = "game") are anchored to the centred 16:9 area; widen them to cover the
-- window. Found by the loader's tree name, so the other mod needs no change.
---------------------------------------------------------------------------------------------------
local overlayTrees = {}  -- address -> WidgetTree
local overlayListening = false

local function coverAnchors(aspect, imgAspect)
    if aspect > imgAspect then
        local f = aspect / imgAspect
        return 0, 0.5 - f / 2, 1, 0.5 + f / 2
    end
    local f = imgAspect / aspect
    return 0.5 - f / 2, 0, 0.5 + f / 2, 1
end

local function fixOverlayTree(tree, vp, active)
    local okI, img = pcall(function() return tree.RootWidget:GetChildAt(0) end)
    if not (okI and isValid(img)) then return end
    local imgAspect = SRC_ASPECT
    pcall(function()
        local sz = img.Brush.ImageSize
        if sz.X > 0 and sz.Y > 0 then imgAspect = sz.X / sz.Y end
    end)
    local x0, y0, x1, y1
    if active and Mod.config.get("fullscreenOverlays") ~= false then
        x0, y0, x1, y1 = coverAnchors(vp.aspect, imgAspect)
    else
        -- the loader's own layout: the 16:9 picture inside the window
        if vp.aspect > SRC_ASPECT then
            local f = SRC_ASPECT / vp.aspect
            x0, y0, x1, y1 = 0.5 - f / 2, 0, 0.5 + f / 2, 1
        else
            local f = vp.aspect / SRC_ASPECT
            x0, y0, x1, y1 = 0, 0.5 - f / 2, 1, 0.5 + f / 2
        end
    end
    local ok, err = pcall(function()
        local sl = img.Slot
        local a = sl:GetAnchors()
        if math.abs(a.Minimum.X - x0) < 0.001 and math.abs(a.Minimum.Y - y0) < 0.001
            and math.abs(a.Maximum.X - x1) < 0.001 and math.abs(a.Maximum.Y - y1) < 0.001 then return end
        sl:SetAnchors({ Minimum = { X = x0, Y = y0 }, Maximum = { X = x1, Y = y1 } })
        sl:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
        Mod.log("mod overlay %s: anchors %.3f,%.3f - %.3f,%.3f", nameOf(tree:GetOuter()), x0, y0, x1, y1)
    end)
    if not ok then logOnce("overlay", err) end
end

local function fixOverlays(vp, active)
    for k, t in pairs(overlayTrees) do
        if isValid(t) then fixOverlayTree(t, vp, active) else overlayTrees[k] = nil end
    end
end

local function listenOverlays()
    if overlayListening then return end
    local h = Mod.onObject("/Script/UMG.WidgetTree", function(o)
        if nameOf(o) ~= "PndmOverlayTree" then return end
        overlayTrees[key(o)] = o
        Mod.timer.nextFrame(function()
            if lastVp and isValid(o) then fixOverlayTree(o, lastVp, wantActive(lastVp)) end
        end)
    end)
    if h then overlayListening = true end
end

local function registerListeners()
    for _, cn in ipairs(CLASS_NAMES) do
        if not listening[cn] then
            local h = Mod.onObject(CLASS_PATHS[cn], function(o)
                track(cn, o)
                queueNew(cn, o)
            end)
            if h then
                listening[cn] = true
                Mod.log.debug("listening for %s", cn)
            end
        end
    end
end

-- per-part timing (max ms within the report window), reported with the perf line
local clock = (os and os.clock) or nil
local secMax, secSum = {}, {}
local function lap(name, t0)
    if not t0 then return nil end
    local t1 = clock()
    local ms = (t1 - t0) * 1000
    if ms > (secMax[name] or 0) then secMax[name] = ms end
    secSum[name] = (secSum[name] or 0) + ms
    return t1
end

local FIX_EVERY = 6
local IDLE_VIEWPORT_EVERY = 12
local lastAspect
local wasActive = false
local forceViewportCheck = true
local slicesBuiltThisTick = 0
local function update()
    tickN = tickN + 1
    slicesBuiltThisTick = 0
    if not wasActive and not forceViewportCheck and (tickN % IDLE_VIEWPORT_EVERY ~= 0) then
        return
    end
    forceViewportCheck = false
    local t = clock and clock()
    local vp = viewportInfo()
    lastVp = vp
    if vp then
        -- a resize or setting change re-checks everything at once
        local sig = string.format("%.3f", vp.aspect)
        vp.changed = sig ~= lastAspect
        lastAspect = sig
    end
    local active = wantActive(vp)
    t = lap("viewport", t)

    if not active and not wasActive then return end

    local deactivating = wasActive and not active
    if deactivating then
        if vp then vp.changed = true end
        sweepCameras(false)
        t = lap("cameras", t)
        if vp then
            applyCentered(false, vp)
            for _, f in ipairs(FIXERS) do
                local fn = f[2]
                eachInstance(f[1], function(w) fn(w, vp, false, false) end)
                t = lap(f[1], t)
            end
            fixOverlays(vp, false)
            t = lap("overlays", t)
        end
        wasActive = false
        return
    end

    wasActive = true
    if tickN % SWEEP_EVERY == 1 then
        sweepCameras(active)
        t = lap("cameras", t)
        pruneStates()
        pruneChildCache()
        t = lap("prune", t)
    end
    if tickN % 25 == 2 then registerListeners(); listenOverlays(); listenCameras(); t = lap("listeners", t) end
    -- at most one full-object scan per tick (widgets first, then cameras)
    if not resyncStep(CLASS_NAMES) then scanCameraStep() end
    t = lap("scan", t)
    if not vp then return end

    applyCentered(active, vp)
    local uiActive = active and Mod.config.get("uiMode") ~= "Centered 16:9"
    for _, f in ipairs(FIXERS) do
        local fn = f[2]
        eachInstance(f[1], function(w)
            -- safety net only: the hooks and new-object notifications apply fixes the moment the game changes
            -- something, so each widget is re-checked about twice a second, spread over the ticks
            local k = key(w) or 0
            if (math.floor(k / 64) + tickN) % FIX_EVERY == 0 or vp.changed then fn(w, vp, active, uiActive) end
        end)
        t = lap(f[1], t)
    end
    if tickN % 25 == 3 then hookAnimation(); t = lap("hooks setup", t) end
    if tickN % SWEEP_EVERY == 4 then fixOverlays(vp, active); t = lap("overlays", t) end
end

-- Polling loop on the game thread. Mod.timer.every schedules the next tick only after the callback returned, so passes
-- can never overlap (the re-entrancy guard); errors are logged once per distinct message.
-- Self-timing: every ~20 s the pass cost is logged, so frame drops can be told apart from other mods.
local perfN, perfSum, perfMax, perfSlow, perfAt = 0, 0, 0, 0, 0
Mod.timer.every(TICK_MS, function()
    local t0 = clock and clock()
    local ok, err = pcall(update)
    if not ok then logOnce("update", err) end
    if t0 then
        local ms = (clock() - t0) * 1000
        if not wasActive and ms <= 4 then return end
        perfN, perfSum = perfN + 1, perfSum + ms
        if ms > perfMax then perfMax = ms end
        if ms > 4 then perfSlow = perfSlow + 1 end
        if perfN >= 250 or (wasActive and tickN - perfAt >= 250) then
            local parts = {}
            for name, mx in pairs(secMax) do parts[#parts + 1] = { name, mx, secSum[name] / perfN } end
            table.sort(parts, function(x, y) return x[2] > y[2] end)
            local txt = {}
            for i = 1, math.min(5, #parts) do
                txt[#txt + 1] = string.format("%s max %.2f avg %.2f", parts[i][1], parts[i][2], parts[i][3])
            end
            Mod.log("perf: %d passes, avg %.2f ms, max %.2f ms, %d over 4 ms | %s", perfN, perfSum / perfN, perfMax,
                perfSlow, table.concat(txt, "; "))
            perfN, perfSum, perfMax, perfSlow, perfAt = 0, 0, 0, 0, tickN
            secMax, secSum = {}, {}
        end
    end
end)

Mod.onConfigChanged(function()
    ExecuteInGameThread(function() lastAspect = nil; forceViewportCheck = true; local ok, err = pcall(update); if not ok then logOnce("config", err) end end)
end)

local vp0 = viewportInfo()
lastVp = vp0
Mod.log("loaded; screen aspect %s, active=%s", vp0 and string.format("%.3f", vp0.aspect) or "unknown",
    tostring(wantActive(vp0)))
