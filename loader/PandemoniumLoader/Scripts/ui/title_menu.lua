-- PandemoniumLoader: title-screen "Mods" button and Mods panel.
-- Entry point: require("ui.title_menu").init(Registry)
--
-- Everything is created INSIDE the WB_Title_C widget tree (its Root CanvasPanel): nothing is added to the
-- viewport separately, so it disappears with the title and a fresh WB_Title_C gets a fresh button/panel.
--
-- Click detection: every clickable control is a native WB_UINavButton_* (a UINavComponent). Its
-- NavButton.OnClicked delegate is bound to the UFUNCTION UINavComponent:OnButtonClicked, so a single
-- RegisterHook on that function sees every click; the clicked widget is looked up (by full object name)
-- in a handler table. Plain UMG widgets are only used for layout/display.
--
-- Look: the panel reuses the game's own pieces (WB_Common_Frame_C with its "heading plaque", the
-- WB_UINavButton_Text_C grey/pink buttons, the title's NavText font) to match the Settings screen.

local DEV = false -- dev-only keybinds (Ctrl+F8 panel, Ctrl+F9 toggle first mod); set false for release

local inputOwnership = require("core.input_ownership")
local externalMods = require("core.external_mods")
local nativePlugins = require("core.native_plugins")
local M = {}
local LOG = "[Pandemonium:UI] "
local function log(fmt, ...)
    local ok, s = pcall(string.format, fmt, ...)
    print(LOG .. (ok and s or tostring(fmt)) .. "\n")
end

local function logError(fmt, ...)
    local ok, s = pcall(string.format, fmt, ...)
    print(LOG .. "ERROR: " .. (ok and s or tostring(fmt)) .. "\n")
end

local function valid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

-- ESlateVisibility
local VIS_VISIBLE, VIS_COLLAPSED, VIS_HIDDEN, VIS_HITINVIS, VIS_SELFHITINVIS = 0, 1, 2, 3, 4
-- alignment
local HA_FILL, HA_LEFT, HA_CENTER, HA_RIGHT = 0, 1, 2, 3
local VA_FILL, VA_TOP, VA_CENTER, VA_BOTTOM = 0, 1, 2, 3

local PINK = { R = 0.88, G = 0.07, B = 0.37, A = 1.0 }
local WHITE = { R = 1, G = 1, B = 1, A = 1 }
local LIGHT = { R = 0.85, G = 0.85, B = 0.88, A = 1 }
local GREY = { R = 0.68, G = 0.68, B = 0.72, A = 1 }
local DARKTXT = { R = 0.1, G = 0.1, B = 0.1, A = 1 }
local AMBER = { R = 1.0, G = 0.75, B = 0.2, A = 1 }
local RED = { R = 1.0, G = 0.35, B = 0.35, A = 1 }
local GREEN = { R = 0.35, G = 0.95, B = 0.6, A = 1 }
local HEAD_GREEN = { R = 0.2, G = 0.85, B = 0.55, A = 1 }

local Registry
local S = nil            -- state of the currently injected title screen
local static = {}        -- handlers that live as long as the panel (Mods button, Back)
local dyn = {}           -- handlers of rebuilt list/detail widgets
local seenTitles = {}
local pendingTitles = {}
-- A new title after leaving a run can reuse a previous widget's object path.
-- Match the registry's name + address identity when deduplicating notifications.
local function titleKey(title)
    local ok, address = pcall(function() return title:GetAddress() end)
    return title:GetFullName() .. "@" .. tostring(ok and address or "?")
end
local curOwner = nil     -- owner key of the build in progress ("row:<id>" / "detail"), for handler bookkeeping

-- Panel reload state lives outside the title state so a title rebuild while a reload is running
-- keeps the job and its result visible in the fresh panel.
local reloadState = { busy = false, job = nil, result = nil, display = nil, color = nil, stepScheduled = false }
local requestReload

-- H46 external installed-mod inventory: one read-only model outside Registry.
-- It is never registered as a mod, never owns callbacks/settings/profiles and
-- never writes files or markers.  Scans are scheduled off the click/open path.
local externalModel = nil
local externalScanQueued = false
local externalScanCount = 0
local externalScanLastMs = nil
local function ensureExternalModel()
    if not externalModel then
        externalModel = externalMods.new({})
    end
    return externalModel
end
local function rowKey(m)
    if m == nil then return nil end
    if m.key ~= nil then return tostring(m.key) end
    return tostring(m.id)
end
local function isExternalRow(m) return m ~= nil and m.row_kind == "external" end
local function wrapExternal(r)
    return setmetatable({
        row_kind = "external", key = r.key, id = r.key, external = r,
        name = r.name, kind = r.kind, source = r.source, root_kind = r.root_kind,
        owner = r.owner, startup_owner = r.startup_owner,
        configuration = r.configuration, runtime = r.runtime,
        decision = r.decision, state = r.runtime,
    }, { __index = r })
end
local function wrapNative(m)
    return setmetatable({
        row_kind = "native", key = tostring(m.id), id = m.id, mod = m,
        name = m.name, state = m.state,
    }, { __index = m })
end
local function resolveRow(key)
    if key == nil then return nil end
    if externalModel then
        local r = externalModel:get(key)
        if r then return wrapExternal(r) end
    end
    if Registry then
        local m = Registry.get(key)
        if m then return wrapNative(m) end
    end
    return nil
end
local function allViewRows()
    local all = {}
    for _, m in ipairs(Registry.list() or {}) do all[#all + 1] = wrapNative(m) end
    if externalModel then
        for _, r in ipairs(externalModel:rows()) do all[#all + 1] = wrapExternal(r) end
    end
    return all
end
local function filteredViewRows(all)
    local filter = (S and S.filter) or "all"
    local q = ((S and S.query) or ""):lower()
    local out = {}
    for _, m in ipairs(all) do
        local isExt = isExternalRow(m)
        local filterOk = filter == "all"
            or (filter == "external" and isExt)
            or (filter == "native" and not isExt)
        if filterOk then
            if q == "" then
                out[#out + 1] = m
            else
                local fields = { m.name or "", m.id or "", m.author or "", m.state or "", m.source or "",
                    m.owner or "", m.kind or "", m.root_kind or "", m.configuration or "",
                    m.runtime or "", m.decision or "" }
                local hit = false
                for _, v in ipairs(fields) do
                    if tostring(v or ""):lower():find(q, 1, true) then hit = true; break end
                end
                if hit then out[#out + 1] = m end
            end
        end
    end
    return out
end
local updateListControls, cycleFilter, openSearch, requestExternalRefresh, scheduleExternalScan

local function reloadBusy()
    if reloadState.busy then return true end
    if type(Registry.isReloading) == "function" then
        local ok, busy = pcall(Registry.isReloading)
        if ok and busy == true then return true end
    end
    return false
end

-- PNDM.version is the loader release (repo VERSION file); core.version is the mod API version.
local function loaderVersion()
    local v
    pcall(function() v = rawget(_G, "PNDM") and PNDM.version end)
    return (type(v) == "string" and v ~= "") and v or "?"
end
local function apiVersion()
    local ok, v = pcall(require, "core.version")
    return ok and tostring(v) or "?"
end

local function readUpdateBanner()
    local pndm = rawget(_G, "PNDM")
    local loaderDir = type(pndm) == "table" and type(pndm.paths) == "table" and pndm.paths.loader or nil
    if type(loaderDir) ~= "string" or loaderDir == "" then return nil end
    local sep = loaderDir:find("\\", 1, true) and "\\" or "/"
    local base = loaderDir:gsub("[/\\]+$", "")
    local path = base .. sep .. "update" .. sep .. "update-status.json"
    local f = io.open(path, "rb")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    if type(raw) ~= "string" or raw == "" then return nil end
    local okJson, json = pcall(require, "core.json")
    if not okJson or type(json) ~= "table" or type(json.decode) ~= "function" then return nil end
    local okDec, data = pcall(json.decode, raw)
    if not okDec or type(data) ~= "table" then return nil end
    local state = data.state
    local latest = type(data.latest_version) == "string" and data.latest_version or ""
    local canApply = data.can_apply == true
    local err = type(data.error) == "string" and data.error ~= "" and data.error or nil
    local hasInstaller = type(pndm) == "table" and type(pndm.installUpdate) == "function"
    if state == "staged" then
        if latest == "" then return nil end
        return {
            state = state,
            latest_version = latest,
            can_apply = canApply,
            error = err,
            text = string.format("Update v%s ready - restart the game to apply", latest),
            color = AMBER,
        }
    elseif state == "installing" then
        return {
            state = state,
            latest_version = latest ~= "" and latest or nil,
            can_apply = canApply,
            error = err,
            text = latest ~= "" and string.format("Installing update v%s...", latest) or "Installing update...",
            color = AMBER,
        }
    elseif state == "available" and latest ~= "" and latest ~= loaderVersion() then
        return {
            state = state,
            latest_version = latest,
            can_apply = canApply,
            error = err,
            text = (canApply and hasInstaller)
                and string.format("Out of date: v%s available", latest)
                or string.format("Out of date: v%s available (re-run installer)", latest),
            color = AMBER,
        }
    elseif state == "incompatible" and latest ~= "" and latest ~= loaderVersion() then
        return {
            state = state,
            latest_version = latest,
            can_apply = canApply,
            error = err,
            text = string.format("Update v%s requires a newer game version", latest),
            color = GREY,
        }
    elseif state == "error" then
        return {
            state = state,
            latest_version = latest ~= "" and latest or nil,
            can_apply = canApply,
            error = err,
            text = err and ("Update failed: " .. err) or "Update failed",
            color = RED,
        }
    end
    return nil
end

local addTitleEntry

---------------------------------------------------------------------------------------------------
-- widget helpers
---------------------------------------------------------------------------------------------------
local classCache = {}
local function umgClass(name)
    local c = classCache[name]
    if not valid(c) then
        c = StaticFindObject("/Script/UMG." .. name)
        classCache[name] = c
    end
    return c
end

local function mk(className, outer, fname)
    local c = umgClass(className)
    if not valid(c) then error("class not found: " .. className) end
    local w
    if fname then w = StaticConstructObject(c, outer, FName(fname)) else w = StaticConstructObject(c, outer) end
    if not valid(w) then error("construct failed: " .. className) end
    return w
end

local function margin(l, t, r, b) return { Left = l or 0, Top = t or 0, Right = r or 0, Bottom = b or 0 } end
local function setText(tb, s) tb:SetText(FText(tostring(s))) end

-- Game font: only the reflected FontObject pointer is ever copied; the
-- FSlateFontInfo struct itself (which has native, refcounted members) is never
-- kept or re-assigned wholesale.
local FONT_ASSET_PATH = "/Game/Bacchus/Gameplay/Font/Composite/Font_Main.Font_Main"
local fontAsset
local function gameFontObject(tplText)
    if valid(fontAsset) then return fontAsset end
    local ok, a = pcall(StaticFindObject, FONT_ASSET_PATH)
    if ok and valid(a) then fontAsset = a; return a end
    if tplText ~= nil then
        local ok2, o = pcall(function() return tplText.Font.FontObject end)
        if ok2 and valid(o) then fontAsset = o; return o end
    end
    return nil
end

local function applyFont(tb, size, typeface, tplText)
    local fo = gameFontObject(tplText)
    pcall(function()
        local f = tb.Font
        if fo ~= nil then f.FontObject = fo end
        f.TypefaceFontName = FName(typeface or "Default")
        f.Size = size
    end)
    pcall(function() tb:SetFont(tb.Font) end)
end

local function makeText(text, size, color, opts)
    opts = opts or {}
    local tb = mk("TextBlock", S.tree)
    local okn, navText = pcall(function() return S.tpl.NavText end)
    applyFont(tb, size or 24, opts.typeface, okn and navText or nil)
    setText(tb, text)
    pcall(function() tb:SetColorAndOpacity({ SpecifiedColor = color or WHITE, ColorUseRule = 0 }) end)
    if opts.wrap then pcall(function() tb:SetAutoWrapText(true) end) end
    if opts.center then pcall(function() tb:SetJustification(1) end) end
    if opts.shadow ~= false then
        pcall(function()
            tb:SetShadowOffset({ X = 1, Y = 1 })
            tb:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.8 })
        end)
    end
    if opts.minWidth then pcall(function() tb:SetMinDesiredWidth(opts.minWidth) end) end
    return tb
end

local function sized(widget, w, h)
    local sb = mk("SizeBox", S.tree)
    if w then pcall(function() sb:SetWidthOverride(w) end) end
    if h then pcall(function() sb:SetHeightOverride(h) end) end
    sb:SetContent(widget)
    return sb
end

-- The title's own nav button is already loaded and is exactly the class the
-- panel needs.  Never run the blocking asset loader for it: on a cold boot
-- `LoadAsset` takes over a second and, worse, loads a second copy of the
-- widget while the title tree is still being built.
local function textClass()
    return valid(S.tpl) and S.tpl:GetClass() or nil
end

-- Assign a property and never fail silently: a rejected write is logged as an ERROR naming the property.
local function setProp(owner, prop, value, what)
    local ok, e = pcall(function() owner[prop] = value end)
    if not ok then logError("write to %s rejected: %s", what or tostring(prop), tostring(e)) end
    return ok
end

-- Call a game widget function; a failing call is logged once per function name.
local callFailed = {}
local function callWidget(obj, fname, ...)
    local args = { ... }
    local ok, e = pcall(function() return obj[fname](obj, table.unpack(args)) end)
    if not ok and not callFailed[fname] then
        callFailed[fname] = true
        logError("%s failed: %s", fname, tostring(e))
    end
    return ok
end

local styleChecked = false
local function checkStyleOnce(nb)
    if styleChecked then return end
    styleChecked = true
    local ok, e = pcall(function()
        local st = nb['Button Style']
        local ro = st.Normal.ResourceObject
        log("button style check: Normal.ResourceObject=%s DrawAs=%s",
            valid(ro) and ro:GetFullName() or "none", tostring(st.Normal.DrawAs))
    end)
    if not ok then logError("button style check failed: %s", tostring(e)) end
end

-- Native-styled button. opts: pink, color, handler, static, fs
-- The look comes from the game's own button: the title's template button supplies the grey style (a reflected,
-- field-by-field struct copy that keeps nested brushes and their ResourceObject), the selected look reuses the
-- hovered brushes of the main menu button.  Every rejected write is logged.
local function makeBtn(text, w, h, opts)
    opts = opts or {}
    local WBL = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local cls = textClass()
    local nb = WBL:Create(S.title, cls or S.tpl:GetClass(), nil)
    if not valid(nb) then error("button create failed") end
    setProp(nb, 'Button Style', S.tpl['Button Style'], "'Button Style' (copy of the title's grey button style)")
    if cls then
        local st = nb['Button Style']
        if opts.pink then
            local src = S.mainStyle
            setProp(st, 'Normal', src.Hovered, "'Button Style'.Normal")
            setProp(st, 'Hovered', src.Hovered, "'Button Style'.Hovered")
            setProp(st, 'Pressed', src.Pressed, "'Button Style'.Pressed")
        elseif not opts.hoverLook then
            -- UINav keeps the last hovered component highlighted (pink) until another one is hovered; for
            -- state toggles that would look like "on", so grey buttons keep their grey look when hovered
            setProp(st, 'Hovered', st.Normal, "'Button Style'.Hovered")
        end
    else
        setProp(nb, 'FontSize', opts.fs or 26, "FontSize")
    end
    checkStyleOnce(nb)
    nb['In Width Override'] = w
    nb['In Height Override'] = h
    local col = opts.color or (opts.pink and WHITE) or WHITE
    if not opts.keepText then
        pcall(function()
            nb.bUseTextColor = true
            nb.TextDefaultColor = col
            nb.TextNavigatedColor = col
        end)
    end
    pcall(function() nb:PreConstruct(false) end)
    nb:SetText(FText(tostring(text or "")))
    if not opts.keepText then pcall(function() nb:SwitchTextColorToDefault() end) end
    local entry = { nb, opts.keepText == true }
    if opts.static then
        if opts.handler then
            static[nb:GetFullName()] = { fn = opts.handler, state = S, widget = nb }
        end
        S.staticBtns[#S.staticBtns + 1] = entry
    else
        if opts.handler then
            dyn[nb:GetFullName()] = { fn = opts.handler, owner = curOwner, state = S, widget = nb }
        end
        local list = S.btns[curOwner or "?"]
        if not list then list = {}; S.btns[curOwner or "?"] = list end
        list[#list + 1] = entry
        if S.fresh then S.fresh[#S.fresh + 1] = entry end
    end
    return nb
end

local function addV(box, w, padB, fill, halign)
    local slot = box:AddChildToVerticalBox(w)
    if slot then
        slot:SetPadding(margin(0, 0, 0, padB or 0))
        if fill then slot:SetSize({ Value = 1, SizeRule = 1 }) end
        if halign then slot:SetHorizontalAlignment(halign) end
    end
    return slot
end

local function addH(box, w, padR, fill, valign)
    local slot = box:AddChildToHorizontalBox(w)
    if slot then
        slot:SetPadding(margin(0, 0, padR or 0, 0))
        if fill then slot:SetSize({ Value = 1, SizeRule = 1 }) end
        slot:SetVerticalAlignment(valign or VA_CENTER)
    end
    return slot
end

addTitleEntry = function(entries)
    if not S or not S.titleActionBox then return false, "title menu unavailable" end
    S.titleActionBox:ClearChildren()
    for _, oldName in ipairs(S.titleActionNames or {}) do static[oldName] = nil end
    S.titleActionNames = {}
    S.titleEntries = {}
    for _, entry in ipairs(type(entries) == "table" and entries or {}) do
        if type(entry) == "table" and type(entry.onClick) == "function" then S.titleEntries[#S.titleEntries + 1] = entry end
    end
    table.sort(S.titleEntries, function(a, b)
        if a.order == b.order then return tostring(a.modId) < tostring(b.modId) end
        return a.order < b.order
    end)
    for _, item in ipairs(S.titleEntries) do
        local label = item.kind == "screen" and item.title or item.text
        local button = makeBtn(label, 300, 52, { static = true, hoverLook = true, handler = item.onClick })
        S.titleActionNames[#S.titleActionNames + 1] = button:GetFullName()
        addV(S.titleActionBox, button, 5, false, HA_CENTER)
    end
    return true
end

local function canvasFill(canvas, w)
    local s = canvas:AddChildToCanvas(w)
    s:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
    s:SetOffsets(margin(0, 0, 0, 0))
    return s
end

---------------------------------------------------------------------------------------------------
-- icons
---------------------------------------------------------------------------------------------------
local function isFile(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local ok, data = pcall(f.read, f, 1) -- a directory opens but cannot be read
    f:close()
    return ok and data ~= nil
end

-- Absolute, forward-slash path of a mod's icon: mods resolve inside their own folder, the loader's
-- own entry inside PNDM.paths.loader.  Returns nil when there is no usable file.
local function iconPath(m)
    local raw = m.icon
    if type(raw) ~= "string" or raw == "" then return nil end
    local p = raw:gsub("\\", "/")
    if not (p:match("^%a:/") or p:sub(1, 1) == "/") then
        local base = m.dir
        if not base or base == "" then
            local paths = rawget(_G, "PNDM") and PNDM.paths
            base = paths and paths.loader
        end
        if not base then return nil end
        base = tostring(base):gsub("\\", "/")
        if base:sub(-1) ~= "/" then base = base .. "/" end
        p = base .. p
    end
    if p:sub(-1) == "/" then return nil end
    return p
end

local function getTexture(m)
    if not m.icon and type(m.dir) == "string" and m.dir ~= "" then
        -- no "icon" in mod.json: use the conventional icon.png next to it when there is one
        local base = m.dir:gsub("\\", "/")
        if base:sub(-1) ~= "/" then base = base .. "/" end
        if isFile(base .. "icon.png") then m = setmetatable({ icon = "icon.png" }, { __index = m }) end
    end
    if not m.icon then return nil end
    S.tex = S.tex or {}
    local t = S.tex[m.icon]
    if valid(t) then return t end
    local tex
    local full = iconPath(m)
    if not full or not isFile(full) then
        log("icon skipped, file not found: %s", tostring(full or m.icon))
        return nil
    end
    local ok, e = pcall(function()
        local KRL = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
        tex = KRL:ImportFileAsTexture2D(S.title, full)
        if not valid(tex) then log("icon not loaded: %s", tostring(full)) tex = nil
        else log("icon %s -> %s", tostring(full), tostring(tex:GetFullName())) end
    end)
    if not ok then log("icon load failed (%s): %s", tostring(m.icon), tostring(e)) end
    if tex then
        S.tex[m.icon] = tex
        -- keep it referenced from the tree so it is not garbage collected
        pcall(function()
            local holder = mk("Image", S.tree)
            holder:SetBrushFromTexture(tex, false)
            holder:SetVisibility(VIS_COLLAPSED)
            S.texHolder:AddChildToVerticalBox(holder)
        end)
    end
    return tex
end

-- The brand badge (brand/badge.svg, rendered to Scripts/ui/badge.png) is the default icon background.
local function getBadge()
    S.tex = S.tex or {}
    local t = S.tex.__badge
    if valid(t) then return t end
    if S.badgeFailed then return nil end
    S.badgeFailed = true -- one attempt per title screen; a failure keeps the plain rectangle
    local paths = rawget(_G, "PNDM") and PNDM.paths
    local base = paths and paths.loader and tostring(paths.loader):gsub("\\", "/")
    if not base then return nil end
    local full = base .. "/Scripts/ui/badge.png"
    if not isFile(full) then log("badge image missing: %s", full) return nil end
    local tex
    local ok, e = pcall(function()
        local KRL = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
        tex = KRL:ImportFileAsTexture2D(S.title, full)
    end)
    if not ok or not valid(tex) then
        log("badge image not loaded: %s", tostring(e))
        return nil
    end
    S.tex.__badge = tex
    S.badgeFailed = false
    pcall(function()
        local holder = mk("Image", S.tree)
        holder:SetBrushFromTexture(tex, false)
        holder:SetVisibility(VIS_COLLAPSED)
        S.texHolder:AddChildToVerticalBox(holder)
    end)
    log("badge image loaded")
    return tex
end

local function makeIcon(m, size)
    local tex = getTexture(m)
    if tex then
        local img = mk("Image", S.tree)
        img:SetBrushFromTexture(tex, false)
        pcall(function() img:SetDesiredSizeOverride({ X = size, Y = size }) end)
        pcall(function() img:SetBrushSize({ X = size, Y = size }) end)
        return sized(img, size, size)
    end
    local badge = getBadge()
    if badge then
        local ov = mk("Overlay", S.tree)
        local img = mk("Image", S.tree)
        img:SetBrushFromTexture(badge, false)
        -- an Image keeps the brush's 32x32 default size unless told otherwise: stretch it over the whole icon
        pcall(function() img:SetDesiredSizeOverride({ X = size, Y = size }) end)
        pcall(function() img:SetBrushSize({ X = size, Y = size }) end)
        local islot = ov:AddChildToOverlay(img)
        pcall(function() islot:SetHorizontalAlignment(HA_FILL); islot:SetVerticalAlignment(VA_FILL) end)
        local ch = tostring(m.name or m.id or "?"):sub(1, 1):upper()
        -- fill the width and centre the glyphs by justification: independent of the glyph box's own width
        local slot = ov:AddChildToOverlay(makeText(ch, math.floor(size * 0.5), PINK, { shadow = false, center = true }))
        pcall(function()
            slot:SetHorizontalAlignment(HA_FILL)
            slot:SetVerticalAlignment(VA_CENTER)
            slot:SetPadding(margin(0, 0, 0, math.floor(size * 0.05))) -- the glyph box sits low on the badge: lift it
        end)
        return sized(ov, size, size)
    end
    local b = mk("Border", S.tree)
    b:SetBrushColor({ R = 0.22, G = 0.05, B = 0.14, A = 1 })
    b:SetHorizontalAlignment(HA_CENTER)
    b:SetVerticalAlignment(VA_CENTER)
    local ch = tostring(m.name or m.id or "?"):sub(1, 1):upper()
    b:SetPadding(margin(0, 0, 0, math.floor(size * 0.05)))
    b:SetContent(makeText(ch, math.floor(size * 0.55), PINK, { shadow = false }))
    return sized(b, size, size)
end

---------------------------------------------------------------------------------------------------
-- panel contents
---------------------------------------------------------------------------------------------------
local refresh, closePanel, openPanel

local function stateLabel(m)
    if m.state == "loaded" then return "Loaded", GREEN
    elseif m.state == "disabled" then return "Disabled", GREY
    elseif m.state == "error" then return "Error", RED
    elseif m.state == "pending_restart" then return "Restart required", AMBER end
    return tostring(m.state or "?"), GREY
end

local CONFIG_LABELS = {
    enabled = "configured enabled", disabled = "configured disabled",
    conflicting = "conflicting markers (unknown)", override_unconfirmed = "override unconfirmed",
    unknown = "configuration unknown", not_applicable = "not applicable",
}
local RUNTIME_LABELS = {
    missing = "runtime missing", unconfirmed = "runtime unconfirmed",
    unknown = "runtime unknown", loaded = "loaded",
}
local function configLabel(m)
    return CONFIG_LABELS[tostring(m and m.configuration)] or tostring(m and m.configuration or "?")
end
local function runtimeLabel(m)
    return RUNTIME_LABELS[tostring(m and m.runtime)] or tostring(m and m.runtime or "?")
end
local function externalStateLine(m)
    return configLabel(m) .. "  ·  " .. runtimeLabel(m)
end

local function fmtNum(v)
    if type(v) ~= "number" then return tostring(v) end
    return string.format("%.6g", v)
end

local function applyEnabled(m, b)
    if reloadBusy() then
        log("setEnabled %s blocked: reload in progress", tostring(m and m.id))
        return
    end
    local ok, r = pcall(Registry.setEnabled, m.id, b)
    if not ok then log("setEnabled failed: %s", tostring(r)) end
    refresh()
end

local function applyNativeEnabled(m, b)
    if reloadBusy() then
        log("setNativeEnabled %s blocked: reload in progress", tostring(m and m.id))
        return
    end
    local ok, r, err = pcall(Registry.setNativeEnabled, m.id, b)
    if not ok then log("setNativeEnabled failed: %s", tostring(r))
    elseif type(r) == "table" and r.ok == false then log("setNativeEnabled %s failed: %s", tostring(m.id), tostring(err)) end
    refresh()
end

local function nativeDetail(m)
    if not m or isExternalRow(m) or type(m.native) ~= "table" then return nil end
    return nativePlugins.describe(m.id, m.native, m.nativeEnabled == true, m.enabled == true)
end

local function applySetting(m, key, val, skipRefresh)
    if reloadBusy() then
        log("setSetting %s.%s blocked: reload in progress", tostring(m and m.id), tostring(key))
        return false
    end
    local ok, a, b = pcall(Registry.setSetting, m.id, key, val)
    if not ok or a == false then log("setSetting %s.%s failed: %s", m.id, key, tostring(ok and b or a)) end
    if not skipRefresh then refresh() end
    return ok and a ~= false
end

-- key capture -----------------------------------------------------------------------------------
local KEY_NAMES = {}
for c = string.byte("A"), string.byte("Z") do KEY_NAMES[#KEY_NAMES + 1] = string.char(c) end
for i = 1, 12 do KEY_NAMES[#KEY_NAMES + 1] = "F" .. i end
for _, n in ipairs({ "ZERO", "ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX", "SEVEN", "EIGHT", "NINE",
    "SPACE", "TAB", "INS", "DEL", "HOME", "END", "PAGE_UP", "PAGE_DOWN", "UP_ARROW", "DOWN_ARROW", "LEFT_ARROW", "RIGHT_ARROW" }) do
    KEY_NAMES[#KEY_NAMES + 1] = n
end
local capture = nil -- { mod = m, key = k }

local TEXT_EXTRA = { "BACKSPACE", "RETURN", "PERIOD", "COMMA", "MINUS" }
local setMenuInput

local function ensureKeyCaptureBinds()
    if _G.__PNDM_UI_KEYBINDS then return end
    _G.__PNDM_UI_KEYBINDS = true
    local function bind(name, captureToo)
        local kc = Key and Key[name]
        if kc == nil then return end
        pcall(RegisterKeyBind, kc, function()
            if _G.__PNDM_UI_TEXT then
                ExecuteInGameThread(function() if _G.__PNDM_UI_ONTEXT then _G.__PNDM_UI_ONTEXT(name) end end)
                return
            end
            local cap = _G.__PNDM_UI_CAPTURE
            if cap and captureToo then
                _G.__PNDM_UI_CAPTURE = nil
                ExecuteInGameThread(function() if _G.__PNDM_UI_ONKEY then _G.__PNDM_UI_ONKEY(cap, name) end end)
            end
        end)
    end
    for _, name in ipairs(KEY_NAMES) do bind(name, true) end
    for _, name in ipairs(TEXT_EXTRA) do bind(name, false) end
end
_G.__PNDM_UI_ONKEY = function(cap, name)
    capture = nil
    setMenuInput(true)
    applySetting(cap.mod, cap.key, name)
end

-- text entry: typed keys arrive through key binds (the game routes keyboard input around Slate focus)
local DIGITS = { ZERO = "0", ONE = "1", TWO = "2", THREE = "3", FOUR = "4", FIVE = "5", SIX = "6", SEVEN = "7", EIGHT = "8", NINE = "9" }
local textEdit = nil -- { mod, key, def, text, btn }

local function shiftDown()
    local pc = FindFirstOf("PlayerController")
    if not valid(pc) then return false end
    for _, k in ipairs({ "LeftShift", "RightShift" }) do
        local ok, d = pcall(function() return pc:IsInputKeyDown({ KeyName = FName(k) }) end)
        if ok and d then return true end
    end
    return false
end

local function showEdit()
    if textEdit and valid(textEdit.btn) then
        pcall(function() textEdit.btn:SetText(FText(textEdit.text .. "_")) end)
    end
end

local function endEdit(commit)
    local ed = textEdit
    textEdit = nil
    _G.__PNDM_UI_TEXT = nil
    setMenuInput(true)
    if ed and ed.kind == "search" then
        if commit and S then
            S.query = tostring(ed.text or "")
            S.footerSig = nil
        end
        refresh()
        return
    end
    if ed and commit then applySetting(ed.mod, ed.key, ed.text) else refresh() end
end

_G.__PNDM_UI_ONTEXT = function(name)
    local ed = textEdit
    if not ed then return end
    if name == "RETURN" then endEdit(true) return end
    if name == "BACKSPACE" then
        ed.text = ed.text:sub(1, math.max(0, #ed.text - 1))
        showEdit() return
    end
    local ch
    if #name == 1 then ch = shiftDown() and name or name:lower()
    elseif DIGITS[name] then ch = DIGITS[name]
    elseif name == "SPACE" then ch = " "
    elseif name == "PERIOD" then ch = "."
    elseif name == "COMMA" then ch = ","
    elseif name == "MINUS" then ch = shiftDown() and "_" or "-" end
    if not ch then return end
    if #ed.text >= (ed.def.maxLength or 256) then return end
    ed.text = ed.text .. ch
    showEdit()
end

-- rows ------------------------------------------------------------------------------------------
-- black bar like the Settings screen's option rows: label left, controls right
local function bar(labelText, control, labelColor)
    local b = mk("Border", S.tree)
    b:SetBrushColor({ R = 0, G = 0, B = 0, A = 0.92 })
    b:SetPadding(margin(18, 6, 10, 6))
    local hb = mk("HorizontalBox", S.tree)
    addH(hb, makeText(labelText, 24, labelColor or LIGHT), 14, true)
    if control then addH(hb, control, 0, false) end
    b:SetContent(hb)
    return b
end

local function stepper(valueText, onLeft, onRight)
    local hb = mk("HorizontalBox", S.tree)
    addH(hb, makeBtn("<", 60, 52, { handler = onLeft }), 6)
    addH(hb, makeText(valueText, 26, WHITE, { center = true, minWidth = 130 }), 6)
    addH(hb, makeBtn(">", 60, 52, { handler = onRight }))
    return hb
end

local function toggleBtn(on, handler, w)
    return makeBtn(on and "ON" or "OFF", w or 110, 52, { pink = on, handler = handler })
end

local function settingRow(parent, m, s)
    local cur = Registry.getSetting(m.id, s.key)
    if cur == nil then cur = s.default end
    local t = s.type
    local control
    if t == "bool" then
        control = toggleBtn(cur and true or false, function() applySetting(m, s.key, not cur) end)
    elseif t == "number" then
        local step = tonumber(s.step) or 1
        local function bump(d)
            local v = (tonumber(cur) or 0) + d * step
            if s.min ~= nil and v < s.min then v = s.min end
            if s.max ~= nil and v > s.max then v = s.max end
            applySetting(m, s.key, tonumber(string.format("%.6g", v)))
        end
        control = stepper(fmtNum(cur), function() bump(-1) end, function() bump(1) end)
    elseif t == "choice" then
        local list = s.choices or {}
        local function move(d)
            if #list == 0 then return end
            local idx = 1
            for i, c in ipairs(list) do if c == cur then idx = i end end
            applySetting(m, s.key, list[((idx - 1 + d) % #list) + 1])
        end
        control = stepper(tostring(cur), function() move(-1) end, function() move(1) end)
    elseif t == "key" then
        local capturing = capture and capture.mod and capture.mod.id == m.id and capture.key == s.key
        control = makeBtn(capturing and "Press a key..." or tostring(cur), 230, 52, { handler = function()
            ensureKeyCaptureBinds()
            capture = { mod = m, key = s.key }
            _G.__PNDM_UI_CAPTURE = capture
            setMenuInput(false)
            refresh()
        end })
    elseif t == "string" then
        local editing = textEdit and textEdit.mod and textEdit.mod.id == m.id and textEdit.key == s.key
        local shown = editing and (textEdit.text .. "_") or tostring(cur or "")
        local b = makeBtn(shown, 340, 52, { color = WHITE, handler = function()
            if textEdit then return end
            ensureKeyCaptureBinds()
            textEdit = { mod = m, key = s.key, def = s, text = tostring(Registry.getSetting(m.id, s.key) or s.default or "") }
            _G.__PNDM_UI_TEXT = true
            setMenuInput(false)
            refresh()
        end })
        if editing then textEdit.btn = b end
        control = b
    else
        control = makeText(tostring(cur), 24, GREY)
    end
    addV(parent, bar(s.label or s.key, control), 8)
end

local function dropOwner(owner)
    for name, e in pairs(dyn) do
        if e.owner == owner then dyn[name] = nil end
    end
    S.btns[owner] = nil
end

local function detailSig(m)
    if not m then return "none" end
    if isExternalRow(m) then
        local p = { "ext", tostring(m.key), tostring(m.name), tostring(m.kind), tostring(m.root_kind),
            tostring(m.source), tostring(m.location), tostring(m.owner), tostring(m.startup_owner),
            tostring(m.decision), tostring(m.configuration), tostring(m.configuration_detail),
            tostring(m.runtime), tostring(m.runtime_detail), tostring(m.priority), tostring(m.winner),
            tostring(m.priority_note), tostring(m.next_action), tostring(m.unavailable_reason),
            tostring(m.restart), tostring(m.qualified_managed_plugin) }
        for _, v in ipairs(m.dependencies or {}) do p[#p + 1] = "dep:" .. tostring(v) end
        for _, v in ipairs(m.load_after or {}) do p[#p + 1] = "after:" .. tostring(v) end
        for _, c in ipairs(m.conflicts or {}) do
            p[#p + 1] = "conflict:" .. tostring(c.target) .. ":" .. table.concat(c.peers or {}, ",")
        end
        for _, v in ipairs(m.uncertainty or {}) do p[#p + 1] = "u:" .. tostring(v) end
        for _, v in ipairs(m.requirements or {}) do p[#p + 1] = "r:" .. tostring(v) end
        for _, v in ipairs(m.targets or {}) do p[#p + 1] = "t:" .. tostring(v) end
        for _, a in ipairs(m.allowed_actions or {}) do
            p[#p + 1] = "a:" .. tostring(a.id) .. ":" .. tostring(a.available) .. ":" .. tostring(a.reason)
        end
        local model = S and S.externalModel
        if model then
            p[#p + 1] = "trunc:" .. tostring(model.truncated == true)
            for _, n in ipairs(model.notices or {}) do p[#p + 1] = "mn:" .. tostring(n) end
            for _, t in ipairs(model.truncation_reasons or {}) do p[#p + 1] = "mt:" .. tostring(t) end
            for _, rt in ipairs(model:roots()) do
                p[#p + 1] = "root:" .. tostring(rt.id) .. ":" .. tostring(rt.scope) .. ":" .. tostring(rt.explicit)
            end
        end
        return table.concat(p, "\1")
    end
    local p = { tostring(m.id), tostring(m.name), tostring(m.version), tostring(m.author), tostring(m.state),
        tostring(m.enabled), tostring(m.error), tostring(m.api), tostring(m.gameTested), tostring(m.description),
        tostring(m.hasLua), tostring(m.hasPaks), tostring(m.compat), tostring(m.luaCompat) }
    local nd = nativeDetail(m)
    if nd then
        p[#p + 1] = "native:" .. tostring(nd.path) .. ":" .. tostring(nd.sha256) .. ":" .. tostring(nd.enabled)
            .. ":" .. tostring(nd.restartRequired) .. ":" .. tostring(nd.lastPhase) .. ":" .. tostring(nd.lastReason)
            .. ":" .. tostring(nd.path)
    end
    for _, w in ipairs(m.warnings or {}) do p[#p + 1] = "w:" .. tostring(w) end
    for _, st in ipairs(m.settings or {}) do
        local cur = Registry.getSetting(m.id, st.key)
        if cur == nil then cur = st.default end
        p[#p + 1] = tostring(st.key) .. "=" .. tostring(cur)
    end
    if capture and capture.mod and capture.mod.id == m.id then p[#p + 1] = "cap:" .. tostring(capture.key) end
    if textEdit and textEdit.mod and textEdit.mod.id == m.id then p[#p + 1] = "edit:" .. tostring(textEdit.key) end
    return table.concat(p, "\1")
end

-- Every mod gets its own detail box inside S.detail; they are built ahead of time (prebuild) and switching mods
-- only collapses/shows them, so the right-hand pane changes instantly.  External rows get
-- their own read-only detail boxes keyed by the namespaced external key (never a native id).
local function buildExternalDetail(m, box, key)
    local head = mk("HorizontalBox", S.tree)
    addH(head, makeIcon(m, 96), 20)
    local hv = mk("VerticalBox", S.tree)
    addV(hv, makeText(m.name or key, 40, WHITE), 2)
    addV(hv, makeText("External entry  ·  " .. tostring(m.kind) .. "  ·  read-only", 21, GREY), 2)
    addV(hv, makeText(externalStateLine(m), 21, AMBER), 0)
    addH(head, hv, 0, true)
    addV(box, head, 14)
    addV(box, makeText("EXTERNAL (READ-ONLY) — no toggle, settings, callbacks, dependencies or profiles in Registry.", 18, HEAD_GREEN, { wrap = true }), 8)
    addV(box, makeText("Source: " .. tostring(m.root_kind) .. "  ·  " .. tostring(m.location), 20, LIGHT, { wrap = true }), 6)
    addV(box, makeText("Owner: " .. tostring(m.owner) .. "   |   Startup owner: " .. tostring(m.startup_owner), 19, LIGHT, { wrap = true }), 6)
    addV(box, makeText("Configuration: " .. configLabel(m) .. " — " .. tostring(m.configuration_detail or ""), 19, LIGHT, { wrap = true }), 4)
    addV(box, makeText("Runtime: " .. runtimeLabel(m) .. " — " .. tostring(m.runtime_detail or ""), 19, LIGHT, { wrap = true }), 4)
    addV(box, makeText("Priority: unknown   Winner: unknown   (" .. tostring(m.priority_note or "display order is not priority") .. ")", 18, AMBER, { wrap = true }), 6)
    addV(box, makeText("Next action: " .. tostring(m.next_action or ""), 20, WHITE, { wrap = true }), 6)
    addV(box, makeText("Unavailable: " .. tostring(m.unavailable_reason or ""), 18, GREY, { wrap = true }), 6)
    local model = S and S.externalModel
    local rootInfo = nil
    if model then
        for _, rt in ipairs(model:roots()) do if rt.id == m.root_id then rootInfo = rt break end end
    end
    if rootInfo then
        addV(box, makeText("Root scope: " .. tostring(rootInfo.scope) .. " (root=" .. tostring(rootInfo.id)
            .. ", kind=" .. tostring(rootInfo.kind) .. ", explicit=" .. tostring(rootInfo.explicit == true)
            .. ", location=" .. tostring(rootInfo.location) .. ")", 18, LIGHT, { wrap = true }), 6)
    else
        addV(box, makeText("Root scope: root record unavailable; scope limits unconfirmed.", 18, AMBER, { wrap = true }), 6)
    end
    if model then
        local truncText = model.truncated and ("truncated=yes (" .. table.concat(model.truncation_reasons or {}, "; ") .. ")")
            or "truncated=no (bounded scan)"
        addV(box, makeText("External scan: " .. tostring(#(model:roots() or {})) .. " roots, "
            .. tostring(#(model:rows() or {})) .. " rows, " .. truncText, 17, GREY, { wrap = true }), 4)
        for _, n in ipairs(model.notices or {}) do
            addV(box, makeText("Notice: " .. tostring(n), 17, AMBER, { wrap = true }), 3)
        end
        for _, t in ipairs(model.truncation_reasons or {}) do
            addV(box, makeText("Truncated: " .. tostring(t), 17, AMBER, { wrap = true }), 3)
        end
    else
        addV(box, makeText("External scan summary unavailable until the read-only scan completes.", 17, AMBER, { wrap = true }), 4)
    end
    addV(box, makeText("Explicit additional roots: add one path per line to PandemoniumLoader/config/external-roots.txt (or pass explicit roots); settings paths are not followed automatically.", 17, GREY, { wrap = true }), 4)
    for _, a in ipairs(m.allowed_actions or {}) do
        addV(box, makeText(string.format("Action: %s  %s — %s", tostring(a.id),
            a.available and "available" or "unavailable", tostring(a.reason or "")), 17, a.available and LIGHT or GREY, { wrap = true }), 2)
    end
    if #(m.dependencies or {}) > 0 then
        addV(box, makeText("Dependencies: " .. table.concat(m.dependencies, ", "), 18, GREY, { wrap = true }), 4)
    end
    if #(m.load_after or {}) > 0 then
        addV(box, makeText("Load after: " .. table.concat(m.load_after, ", "), 18, GREY, { wrap = true }), 4)
    end
    for _, c in ipairs(m.conflicts or {}) do
        addV(box, makeText("Conflict: " .. tostring(c.target) .. " — " .. tostring(c.detail or ""), 18, AMBER, { wrap = true }), 4)
    end
    for _, note in ipairs(m.uncertainty or {}) do
        addV(box, makeText("! " .. tostring(note), 18, AMBER, { wrap = true }), 3)
    end
    for _, req in ipairs(m.requirements or {}) do
        addV(box, makeText("Requires: " .. tostring(req), 18, GREY, { wrap = true }), 3)
    end
    addV(box, makeText("Restart: " .. tostring(m.restart or "unknown"), 17, GREY, { wrap = true }), 4)
end

local function buildDetail(m)
    if not m then return end
    S.detailCache = S.detailCache or {}
    S.detailSigs = S.detailSigs or {}
    local key = rowKey(m)
    local owner = "detail:" .. tostring(key)
    dropOwner(owner)
    curOwner = owner
    local box = S.detailCache[key]
    if box and valid(box) then
        box:ClearChildren()
    else
        box = mk("VerticalBox", S.tree)
        box:SetVisibility(VIS_COLLAPSED)
        S.detail:AddChildToVerticalBox(box)
        S.detailCache[key] = box
    end
    S.detailSigs[key] = detailSig(m)
    if isExternalRow(m) then
        buildExternalDetail(m, box, key)
        curOwner = nil
        return
    end
    -- header: icon, name, version/author
    local head = mk("HorizontalBox", S.tree)
    addH(head, makeIcon(m, 96), 20)
    local hv = mk("VerticalBox", S.tree)
    addV(hv, makeText(m.name or m.id, 40, WHITE), 2)
    local meta = "v" .. tostring(m.version or "?")
    if m.author and m.author ~= "" then meta = meta .. "   by " .. tostring(m.author) end
    addV(hv, makeText(meta, 21, GREY), 2)
    local sl, sc = stateLabel(m)
    local kinds = {}
    if m.hasLua then kinds[#kinds + 1] = "Lua" end
    if m.hasPaks then kinds[#kinds + 1] = "Paks" end
    if m.native then kinds[#kinds + 1] = "Native" end
    addV(hv, makeText(sl .. (#kinds > 0 and ("   [" .. table.concat(kinds, " + ") .. "]") or ""), 21, sc), 0)
    addH(head, hv, 0, true)
    addV(box, head, 14)

    if m.error and m.error ~= "" then
        addV(box, makeText(tostring(m.error), 20, RED, { wrap = true }), 8)
    end
    local ver = {}
    ver[#ver + 1] = "API " .. tostring(m.api or "not declared")
    if m.gameTested then ver[#ver + 1] = "Game " .. tostring(m.gameTested) end
    addV(box, makeText(table.concat(ver, "   "), 18, GREY), 6)
    if m.luaCompat then
        addV(box, makeText("Lua compatibility: " .. tostring(m.luaCompat)
            .. " (isolated external 4.0-style subset; unsupported APIs report a diagnostic)", 18, LIGHT, { wrap = true }), 4)
    end
    for _, w in ipairs(m.warnings or {}) do
        addV(box, makeText("! " .. tostring(w), 19, AMBER, { wrap = true }), 4)
    end
    local desc = (m.description and m.description ~= "") and m.description or "(No description.)"
    addV(box, makeText(desc, 23, LIGHT, { wrap = true }), 16)

    addV(box, bar("Enabled", toggleBtn(m.enabled == true, function() applyEnabled(m, not m.enabled) end)), 16)

    local nd = nativeDetail(m)
    if nd then
        addV(box, makeText("NATIVE PLUGIN / DLL TRUST BOUNDARY", 26, HEAD_GREEN), 8)
        addV(box, makeText("Owner: " .. tostring(nd.owner), 19, LIGHT, { wrap = true }), 4)
        addV(box, makeText("Entry: " .. tostring(nd.path) .. "  ·  " .. tostring(nd.architecture)
            .. "  ·  role " .. tostring(nd.role) .. "  ·  sha256 " .. tostring(nd.sha256):sub(1, 16) .. "…", 18, LIGHT, { wrap = true }), 4)
        addV(box, makeText("User enablement: " .. (nd.enabled and "ON (explicit)" or "OFF (default; native entries stay inert until enabled)")
            .. "  ·  Restart required: " .. (nd.restartRequired and "yes" or "no"), 19, nd.restartRequired and AMBER or LIGHT, { wrap = true }), 4)
        addV(box, makeText("Last startup result: " .. tostring(nd.lastPhase) .. " — " .. tostring(nd.lastReason), 19,
            nd.blocked and AMBER or LIGHT, { wrap = true }), 4)
        if nd.blocked then
            addV(box, makeText("Blocked: " .. tostring(nd.blockedReason), 19, AMBER, { wrap = true }), 4)
        end
        if #(nd.settings or {}) > 0 then
            addV(box, makeText("Companion settings: " .. table.concat(nd.settings, ", ") .. " (validated adjacent files; loader never rewrites them)", 18, GREY, { wrap = true }), 4)
        end
        if nd.bypassed then
            addV(box, makeText("Safe boot bypass: " .. tostring(nd.bypassReason or "plugins bypassed before activation"), 18, AMBER, { wrap = true }), 4)
        end
        addV(box, makeText(nd.trust, 18, GREY, { wrap = true }), 6)
        addV(box, bar("Native plugin (restart)", toggleBtn(nd.enabled, function() applyNativeEnabled(m, not nd.enabled) end)), 14)
        addV(box, makeText("No live unload, reload or hot swap: enabling/disabling or changing the entry applies after a full game restart.", 17, GREY, { wrap = true }), 4)
    end

    local settings = m.settings or {}
    if #settings > 0 then
        addV(box, makeText("SETTINGS", 28, HEAD_GREEN), 8)
        for _, s in ipairs(settings) do
            local ok, e = pcall(settingRow, box, m, s)
            if not ok then log("settingRow %s failed: %s", tostring(s.key), tostring(e)) end
        end
    else
        addV(box, makeText("This mod has no settings.", 21, GREY), 0)
    end
    curOwner = nil
end

-- Show the detail box of `key` (collapsing the others). Returns true when it had to be built first.
local function showDetail(key)
    if key == nil then
        for _, box in pairs(S.detailCache or {}) do
            if valid(box) then box:SetVisibility(VIS_COLLAPSED) end
        end
        if S.shownDetail ~= nil then S.shownDetail = nil end
        return false
    end
    local m = resolveRow(key)
    if not m then
        for _, box in pairs(S.detailCache or {}) do
            if valid(box) then box:SetVisibility(VIS_COLLAPSED) end
        end
        S.shownDetail = nil
        return false
    end
    key = rowKey(m)
    local built = false
    if not (S.detailCache and S.detailCache[key] and valid(S.detailCache[key]))
        or S.detailSigs[key] ~= detailSig(m) then
        buildDetail(m)
        built = true
    end
    for mid, box in pairs(S.detailCache) do
        if valid(box) then box:SetVisibility(mid == key and VIS_VISIBLE or VIS_COLLAPSED) end
    end
    if S.shownDetail ~= key then
        S.shownDetail = key
        pcall(function() S.detailScroll:ScrollToStart() end)
    end
    return built
end

-- Next mod whose detail box does not exist yet (the prebuild fills these one per tick).
local function nextUnbuiltDetail()
    for _, m in ipairs(Registry.list() or {}) do
        if not (S.detailCache and S.detailCache[m.id] and valid(S.detailCache[m.id])) then return m end
    end
    return nil
end

local function modRow(m)
    local key = rowKey(m)
    local sel = (key == S.selected)
    local hb = mk("HorizontalBox", S.tree)
    local external = isExternalRow(m)

    local ov = mk("Overlay", S.tree)
    local btn = makeBtn("", 470, 112, { pink = sel, handler = function()
        if S.selected == key then return end
        S.selected = key
        refresh()
    end })
    ov:AddChildToOverlay(btn)
    local content = mk("HorizontalBox", S.tree)
    content:SetVisibility(VIS_HITINVIS)
    addH(content, makeIcon(m, 58), 16)
    local tv = mk("VerticalBox", S.tree)
    local title = tostring(m.name or key)
    if not external and m.state == "error" then title = title .. "  (!)" end
    if external then title = title .. "  [External]" end
    addV(tv, makeText(title, 24, WHITE), 0)
    local meta
    if external then
        meta = tostring(m.root_kind) .. "  -  " .. tostring(m.kind)
    else
        meta = "v" .. tostring(m.version or "?")
        if m.author and m.author ~= "" then meta = meta .. "  -  " .. tostring(m.author) end
    end
    addV(tv, makeText(meta, 16, sel and WHITE or LIGHT), 0)
    addH(content, tv, 0, true)
    if not external and m.state ~= "error" and m.compat == "warn" then addH(content, makeText("!", 32, AMBER), 6) end
    local cs = ov:AddChildToOverlay(content)
    cs:SetPadding(margin(44, 17, 18, 29))
    cs:SetHorizontalAlignment(HA_FILL)
    cs:SetVerticalAlignment(VA_CENTER)
    addH(hb, ov, 8, true)

    if external then
        local status = makeText(externalStateLine(m), 15, LIGHT, { center = true, wrap = true })
        addH(hb, sized(status, 180, nil), 0)
    else
        local on = m.enabled == true
        local tog = m.state == "pending_restart" and (on and "ON*" or "OFF*") or (on and "ON" or "OFF")
        addH(hb, makeBtn(tog, 104, 112, { pink = on, handler = function() applyEnabled(m, not m.enabled) end }), 0)
    end
    return hb
end

local function rowSig(m)
    local key = rowKey(m)
    if isExternalRow(m) then
        local c = #(m.conflicts or {})
        return table.concat({ "ext", key, tostring(m.name), tostring(m.kind), tostring(m.root_kind),
            tostring(m.source), tostring(m.owner), tostring(m.configuration), tostring(m.runtime),
            tostring(m.decision), tostring(m.next_action), tostring(c), tostring(key == S.selected) }, "\1")
    end
    return table.concat({ "native", key, tostring(m.name), tostring(m.version), tostring(m.author),
        tostring(m.state), tostring(m.enabled), tostring(m.compat), tostring(key == S.selected) }, "\1")
end

-- (Re)build the content of one mod's row.  The row's SizeBox wrapper stays in the list, so only this row changes.
local function fillRow(m)
    local key = rowKey(m)
    local wrap = S.rows[key]
    if not wrap then return end
    local owner = "row:" .. tostring(key)
    dropOwner(owner)
    curOwner = owner
    local ok, e = pcall(function() wrap:SetContent(modRow(m)) end)
    curOwner = nil
    if not ok then logError("row %s failed: %s", tostring(key), tostring(e)) end
    S.rowSig[key] = rowSig(m)
end

-- Rebuild the list skeleton: one empty SizeBox per mod (rows are filled by fillRow, possibly over several ticks).
local function buildList(mods)
    local box = S.list
    for owner in pairs(S.btns) do
        if tostring(owner):sub(1, 4) == "row:" or owner == "list" then dropOwner(owner) end
    end
    box:ClearChildren()
    S.rows, S.rowSig = {}, {}
    if #mods == 0 then
        curOwner = "list"
        local filtering = (S and S.filter ~= "all") or (S and type(S.query) == "string" and S.query ~= "")
        if filtering then
            local message = S.filter == "external" and "No external entries match."
                or (S.filter == "native" and "No installed mods match."
                    or "No mods match the current search.")
            addV(box, makeText(message, 26, GREY), 8)
            addV(box, makeText("Change the filter or search, or refresh the external read-only list.", 20, GREY, { wrap = true }), 0)
        else
            addV(box, makeText("No mods installed.", 26, GREY), 8)
            addV(box, makeText("Put mod folders into the Mods folder next to the game.", 20, GREY, { wrap = true }), 0)
        end
        curOwner = nil
        return
    end
    for _, m in ipairs(mods) do
        local wrap = mk("SizeBox", S.tree)
        S.rows[rowKey(m)] = wrap
        addV(box, wrap, 10)
    end
end

-- The footer is only usable once every footer widget exists and the title shell has completed.
-- A panel created by shell1 has no notice/count/buttons yet; writing its footer must wait.
local function footerReady(state)
    state = state or S
    if not state or state.shellReady ~= true or not valid(state.panel) then return false end
    for _, key in ipairs({ "notice", "reloadNotice", "count", "updateNotice",
        "installUpdateBtn", "openFolderBtn", "reloadBtn", "back" }) do
        if not valid(state[key]) then return false end
    end
    return true
end

local function updateFooter()
    local need = false
    pcall(function() need = Registry.restartRequired() == true end)
    local n = #(Registry.list() or {})
    local extN = externalModel and #externalModel:rows() or 0
    local upd = readUpdateBanner()
    local pndm = rawget(_G, "PNDM")
    local hasInstaller = type(pndm) == "table" and type(pndm.installUpdate) == "function"

    if upd then
        if upd.state == "staged" then
            S.installing = false
            S.installError = nil
        elseif upd.state == "installing" then
            S.ignoreStaleError = false
        elseif upd.state == "error" then
            if S.ignoreStaleError then
                -- Suppressed for the immediate post-click footer update on retry.
            elseif S.installing then
                S.installing = false
                S.installError = upd.error or "update failed"
            elseif S.installAttempted and not S.installError then
                S.installError = upd.error or "update failed"
            end
        elseif upd.state == "up-to-date" or upd.state == "incompatible" then
            S.installing = false
            S.ignoreStaleError = false
        end
    end

    local noticeBanner = upd
    if S.installing then
        if upd and upd.state == "installing" then
            noticeBanner = upd
        else
            noticeBanner = {
                state = "installing",
                latest_version = (upd and upd.latest_version) or S.installVersion,
                can_apply = true,
                text = "Installing update...",
                color = AMBER,
            }
        end
    elseif S.installError then
        noticeBanner = {
            state = "error",
            latest_version = (upd and upd.latest_version) or S.installVersion,
            can_apply = upd and upd.can_apply or false,
            error = S.installError,
            text = "Update failed: " .. S.installError,
            color = RED,
        }
    elseif upd and upd.state == "error" and not upd.latest_version then
        noticeBanner = nil
    end

    local btnVersion = (upd and upd.latest_version) or S.installVersion
    local showInstallBtn = hasInstaller
        and not S.installing
        and upd ~= nil
        and upd.can_apply == true
        and type(btnVersion) == "string" and btnVersion ~= "" and btnVersion ~= loaderVersion()
        and (upd.state == "available" or (upd.state == "error" and (S.installAttempted or S.installError ~= nil)))

    S.updateState = noticeBanner and noticeBanner.state or (upd and upd.state) or nil

    local sig = table.concat({
        tostring(need),
        tostring(n),
        tostring(extN),
        tostring(S.folderStatus and S.folderStatus.text or ""),
        tostring(noticeBanner and noticeBanner.text or ""),
        tostring(noticeBanner and noticeBanner.state or ""),
        tostring(showInstallBtn),
        tostring(btnVersion or ""),
        tostring(reloadState.busy),
        tostring(reloadState.display or ""),
    }, "\1")
    if sig == S.footerSig then return true end
    -- Never record footerSig for a partial footer: that would suppress the prebuild's later
    -- footer refresh and leave the notice/count/buttons empty.  Retry when the footer exists.
    if not footerReady(S) then return false end
    S.footerSig = sig
    if S.folderStatus then
        setText(S.notice, S.folderStatus.text)
        pcall(function() S.notice:SetColorAndOpacity({ SpecifiedColor = S.folderStatus.color, ColorUseRule = 0 }) end)
        S.notice:SetVisibility(VIS_HITINVIS)
    elseif need then
        setText(S.notice, "Restart the game to apply changes")
        pcall(function() S.notice:SetColorAndOpacity({ SpecifiedColor = AMBER, ColorUseRule = 0 }) end)
        S.notice:SetVisibility(VIS_HITINVIS)
    else
        S.notice:SetVisibility(VIS_COLLAPSED)
    end
    if valid(S.reloadNotice) then
        if type(reloadState.display) == "string" and reloadState.display ~= "" then
            setText(S.reloadNotice, reloadState.display)
            pcall(function()
                S.reloadNotice:SetColorAndOpacity({ SpecifiedColor = reloadState.color or LIGHT, ColorUseRule = 0 })
            end)
            S.reloadNotice:SetVisibility(VIS_HITINVIS)
        else
            S.reloadNotice:SetVisibility(VIS_COLLAPSED)
        end
    end
    if valid(S.reloadBtn) then
        pcall(function() S.reloadBtn:SetText(FText(reloadState.busy and "Reloading..." or "Reload")) end)
        pcall(function() S.reloadBtn:SetIsEnabled(not reloadState.busy) end)
    end
    local extText = extN > 0 and string.format("  ·  %d external", extN) or ""
    setText(S.count, string.format("%d mod%s%s   |   PandemoniumLoader v%s \194\183 API %s",
        n, n == 1 and "" or "s", extText, loaderVersion(), apiVersion()))
    if valid(S.updateNotice) then
        if noticeBanner then
            setText(S.updateNotice, noticeBanner.text)
            pcall(function() S.updateNotice:SetColorAndOpacity({ SpecifiedColor = noticeBanner.color, ColorUseRule = 0 }) end)
            S.updateNotice:SetVisibility(VIS_HITINVIS)
        else
            S.updateNotice:SetVisibility(VIS_COLLAPSED)
        end
    end
    if valid(S.installUpdateBtn) then
        if showInstallBtn then
            pcall(function() S.installUpdateBtn:SetText(FText(string.format("Install v%s", btnVersion))) end)
            pcall(function() S.installUpdateBtn:SetIsEnabled(true) end)
            S.installUpdateBtn:SetVisibility(VIS_VISIBLE)
        else
            pcall(function() S.installUpdateBtn:SetIsEnabled(false) end)
            S.installUpdateBtn:SetVisibility(VIS_COLLAPSED)
        end
    end
    return true
end

local function installUpdate()
    if not S or S.installing then return end
    local upd = readUpdateBanner()
    if upd and upd.latest_version then
        S.installVersion = upd.latest_version
    end
    S.installAttempted = true
    local pndm = rawget(_G, "PNDM")
    local installer = type(pndm) == "table" and pndm.installUpdate or nil
    if type(installer) ~= "function" then
        S.installError = "in-game updater is unavailable"
        S.footerSig = nil
        updateFooter()
        return
    end
    local ok, started, err = pcall(installer)
    if ok and started == true then
        S.installing = true
        S.installError = nil
        S.ignoreStaleError = (upd and upd.state == "error") or false
        S.footerSig = nil
        updateFooter()
        return
    end
    local reason = ok and err or started
    reason = tostring(reason or "unable to start update")
    if reason:lower():find("already", 1, true) then
        S.installing = true
        S.installError = nil
    else
        S.installing = false
        S.installError = reason
    end
    S.footerSig = nil
    updateFooter()
end

local function openModsFolder()
    local pndm = rawget(_G, "PNDM")
    local opener = type(pndm) == "table" and pndm.openModsFolder or nil
    local opened, reason
    if type(opener) == "function" then
        local ok, result, err = pcall(opener)
        if ok and result == true then
            opened = true
        else
            reason = ok and err or result
        end
    else
        reason = "folder opener is unavailable"
    end

    if opened then
        -- Restore the ordinary footer immediately (including any pending-restart notice).
        S.folderStatus = nil
        S.footerSig = nil
        updateFooter()
        return
    else
        reason = tostring(reason or "the operating system declined the request")
        S.folderStatus = { text = "Could not open Mods folder: " .. reason, color = RED }
    end
    setText(S.notice, S.folderStatus.text)
    pcall(function()
        S.notice:SetColorAndOpacity({ SpecifiedColor = S.folderStatus.color, ColorUseRule = 0 })
        S.notice:SetAutoWrapText(true)
    end)
    S.notice:SetVisibility(VIS_HITINVIS)
end

-- Buttons created under a stationary cursor can latch the hovered look (UINav keeps the last hovered component
-- highlighted); reset them on the next tick, once Slate has seen them.
local function resetButtons(entries)
    if #entries == 0 then return end
    ExecuteInGameThread(function()
        for _, e in ipairs(entries) do
            local b = e[1]
            if valid(b) then
                callWidget(b, "OnButtonUnhovered")
                callWidget(b, "SwitchButtonStyle", 0, false)
                if not e[2] then callWidget(b, "SwitchTextColorToDefault") end
            end
        end
    end)
end

local function allButtons()
    local out = {}
    for _, e in ipairs(S.staticBtns) do out[#out + 1] = e end
    for _, list in pairs(S.btns) do
        for _, e in ipairs(list) do out[#out + 1] = e end
    end
    return out
end

local function restoreScroll(scroll, offset)
    if offset <= 0 then return end
    ExecuteInGameThread(function()
        if S and valid(scroll) then pcall(function() scroll:SetScrollOffset(offset) end) end
    end)
end

-- Bring the panel in line with the registry, rebuilding only what changed:
--   * the list skeleton when the set of mods changed,
--   * single rows whose displayed state (or selection) changed,
--   * the detail pane when the selected mod's data/settings/capture state changed,
--   * the footer.
-- `o` limits the work (used to spread the first build over a few ticks): { list=, detail=, footer=, maxRows= }.
refresh = function(o)
    if not S or not valid(S.panel) then return end
    local all = o == nil
    o = o or {}
    local ok, e = pcall(function()
        S.externalModel = externalModel
        local allRows = allViewRows()
        local byKey = {}
        for _, m in ipairs(allRows) do byKey[rowKey(m)] = m end
        local found = S.selected ~= nil and byKey[S.selected] ~= nil
        if S.selected == nil and not S.selectionInitialized and #allRows > 0 then
            -- Initial selection only (native rows are listed first); never a
            -- fallback after a selected component disappears.
            S.selected = rowKey(allRows[1])
            S.selectionInitialized = true
            found = true
        elseif not found then
            S.selected = nil
            S.selectionInitialized = true
        end
        local mods = filteredViewRows(allRows)
        local ids = {}
        for _, m in ipairs(mods) do ids[#ids + 1] = rowKey(m) end
        S.fresh = {}
        if all or o.list then
            local idsSig = table.concat(ids, "\1")
            local lo = 0
            if idsSig ~= S.idsSig then
                if S.idsSig ~= nil then pcall(function() lo = S.listScroll:GetScrollOffset() end) end
                buildList(mods)
                S.idsSig = idsSig
            end
            local budget = o.maxRows or math.huge
            for _, m in ipairs(mods) do
                if budget <= 0 then break end
                local key = rowKey(m)
                if S.rowSig[key] ~= rowSig(m) then
                    fillRow(m)
                    budget = budget - 1
                end
            end
            restoreScroll(S.listScroll, lo)
        end
        if all or o.detail then
            local sel = S.selected and (byKey[S.selected] or resolveRow(S.selected))
            local sig = detailSig(sel)
            if sig ~= S.detailSig or (sel and S.shownDetail ~= rowKey(sel))
                or (not sel and S.shownDetail ~= nil) then
                local off = 0
                if S.detailSig ~= nil and S.shownDetail == (sel and rowKey(sel)) then
                    pcall(function() off = S.detailScroll:GetScrollOffset() end)
                end
                if sel then showDetail(rowKey(sel)) else showDetail(nil) end
                S.detailSig = sig
                restoreScroll(S.detailScroll, off)
            end
        end
        if o.detailAhead then
            local m = nextUnbuiltDetail()
            if m then buildDetail(m); if S.shownDetail ~= m.id and S.detailCache[m.id] then S.detailCache[m.id]:SetVisibility(VIS_COLLAPSED) end end
        end
        if updateListControls then updateListControls() end
        if all or o.footer then updateFooter() end
        local fresh = S.fresh
        S.fresh = nil
        if S.open then resetButtons(fresh) end
    end)
    if S and S.open and S.lease then inputOwnership.shared:refresh(S.lease) end
    if S then S.fresh = nil end
    curOwner = nil
    if not ok then logError("refresh failed: %s", tostring(e)) end
end

local function listPending()
    if S.idsSig == nil then return true end
    for id in pairs(S.rows) do
        if S.rowSig[id] == nil then return true end
    end
    return false
end

-- The widgets the prebuild writes into. Checked before every batch: a title that was torn down (or a widget the
-- garbage collector took) must stop the build, never be used as the target of an engine call.
local PREBUILD_REFS = { "title", "root", "panel", "list", "detail", "listScroll", "detailScroll" }
local function refsValid(state)
    for _, key in ipairs(PREBUILD_REFS) do
        if not valid(state[key]) then return false, key end
    end
    return true
end

-- Build the whole panel hidden, a few rows per tick; opening it then only shows it.
---------------------------------------------------------------------------------------------------
-- Settings backdrop and the welcome voice line
---------------------------------------------------------------------------------------------------
local BG_TEXTURE = "/Game/Bacchus/Art/UI/Setting/Texture/DialogueBox_sub"
local VOICES = {
    "SYS_SETTINGS_030", "SYS_SETTINGS_020", "BAR_F_START010_PHASE000_010", "BAR_TALK_PHASE000_020_000",
    "BAR_TALK_PHASE000_000_000", "BATTLE_B-CANCEL_PHASE000_000", "BATTLE_B-CHOICE_PHASE000_050",
    "BATTLE_B-CONFIRM_PHASE000_010", "BATTLE_B-CONFIRM_PHASE040_020", "BATTLE_BOTTLE_PHASE000_140",
    "BATTLE_BOTTLE_PHASE000_420", "BATTLE_CHEERS_PHASE020_040", "BATTLE_D-TRICK_PHASE020_020",
    "BATTLE_F-TRICK_SPIRYTUS_000", "BATTLE_TRICK_BREAKTHROUGH_010",
}
-- One-based hints from 1.0.1. The reader verifies each live key before
-- extracting a translation. No dialogue strings are stored in the loader.
local VOICE_ROWS = {
    SYS_SETTINGS_030 = { "System", 10 }, SYS_SETTINGS_020 = { "System", 9 },
    BAR_F_START010_PHASE000_010 = { "Bar_Femme", 13 },
    BAR_TALK_PHASE000_020_000 = { "BarTalk", 5 }, BAR_TALK_PHASE000_000_000 = { "BarTalk", 1 },
    ["BATTLE_B-CANCEL_PHASE000_000"] = { "Battle", 47 },
    ["BATTLE_B-CHOICE_PHASE000_050"] = { "Battle", 80 },
    ["BATTLE_B-CONFIRM_PHASE000_010"] = { "Battle", 62 },
    ["BATTLE_B-CONFIRM_PHASE040_020"] = { "Battle", 71 },
    BATTLE_BOTTLE_PHASE000_140 = { "Battle", 10 }, BATTLE_BOTTLE_PHASE000_420 = { "Battle", 18 },
    BATTLE_CHEERS_PHASE020_040 = { "Battle", 90 },
    ["BATTLE_D-TRICK_PHASE020_020"] = { "Battle", 124 },
    ["BATTLE_F-TRICK_SPIRYTUS_000"] = { "Battle", 135 },
    BATTLE_TRICK_BREAKTHROUGH_010 = { "Battle", 200 },
}
local VOICE_DIR = "/Game/Bacchus/Audio/Voice/"
local lastVoice, nextVoice, textFacade

local function applyBackground(state)
    if not valid(state.bg) then return end
    local ok, e = pcall(function()
        local tex = StaticFindObject(BG_TEXTURE .. ".DialogueBox_sub")
        if not valid(tex) and type(LoadAsset) == "function" then tex = LoadAsset(BG_TEXTURE) end
        if not valid(tex) then error("texture not found") end
        state.bg:SetBrushFromTexture(tex, false)
        state.bg:SetColorAndOpacity({ R = 1, G = 1, B = 1, A = 1 })
        state.bgOk = true
    end)
    if not ok then logError("Settings backdrop unavailable, keeping the dark fill: %s", tostring(e)) end
end

-- Pick the next line (never the one just played) and decode it ahead of time so opening stays instant.
local function pickVoice()
    local n = #VOICES
    local pick = VOICES[math.random(n)]
    if n > 1 then while pick == lastVoice do pick = VOICES[math.random(n)] end end
    nextVoice = pick
    pcall(function() require("api.media").loadSound(VOICE_DIR .. pick) end)
end

local function subtitleFor(key)
    local ok, text = pcall(function()
        if not textFacade then
            textFacade = require("api.text").forMod({ id = "loader:ui", dir = "" }, nil, nil)
        end
        local hint, reader = VOICE_ROWS[key], require("api.text").readHint
        if hint and reader then
            local line = reader(hint[1], hint[2], key, textFacade.currentLanguage())
            if line then return line end
        end
        return textFacade.get(key)
    end)
    if ok and type(text) == "string" and text ~= "" then return text end
    -- the game's text tables could not be read: no subtitle (the voice line still plays)
    return nil
end

-- Subtitle reveal, one character at a time like the Settings screen's dialogue text.
local subToken = 0
local voiceComp -- audio component of the welcome line, stopped when the panel closes
local voiceStop -- stop closure when a Mod.audio.replace handle played instead
local function stopWelcome()
    if type(voiceStop) == "function" then pcall(voiceStop) end
    voiceStop = nil
    if voiceComp ~= nil and valid(voiceComp) then pcall(function() voiceComp:Stop() end) end
    voiceComp = nil
end
local function setSubtitle(s)
    if not S then return end
    pcall(function() setText(S.sub, s) end)
    pcall(function() setText(S.subGhost, s) end)
end
local function typeSubtitle(full)
    subToken = subToken + 1
    local token = subToken
    local chars = {}
    for _, c in utf8.codes(full) do chars[#chars + 1] = utf8.char(c) end
    local n = 0
    local function step()
        if token ~= subToken or not S or not S.open then return end
        n = n + 1
        setSubtitle(table.concat(chars, "", 1, n))
        if n < #chars then
            ExecuteWithDelay(32, function() ExecuteInGameThread(step) end)
        end
    end
    setSubtitle(" ")
    ExecuteInGameThread(step)
end

local function playWelcome()
    local key = nextVoice
    if not key then pickVoice(); key = nextVoice end
    lastVoice = key
    local ok, e = pcall(function()
        local media = require("api.media")
        stopWelcome()
        if type(media.playReplacementForKey) == "function" then
            local repHandle = media.playReplacementForKey(VOICE_DIR .. key)
            if repHandle ~= nil then
                voiceStop = function()
                    if type(media.stopAudio) == "function" then
                        media.stopAudio(repHandle)
                    elseif type(media.stopVoice) == "function" then
                        media.stopVoice()
                    end
                end
                log("welcome voice %s played via replacement", key)
                return
            end
        end
        local sound, lerr = media.loadSound(VOICE_DIR .. key)
        if not sound then error("asset not loaded: " .. tostring(lerr)) end
        local dur, cls = "?", "?"
        pcall(function() dur = tostring(sound.Duration) end)
        pcall(function() cls = sound:GetClass():GetName() end)
        log("welcome voice asset %s class=%s duration=%s", sound:GetName(), cls, dur)
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        local comp = gs:SpawnSound2D(S.title, sound, 1.0, 1.0, 0.0, nil, false, true)
        voiceComp = comp
        local playing = "?"
        if valid(comp) then pcall(function() playing = tostring(comp:IsPlaying()) end) end
        log("welcome voice component valid=%s playing=%s", tostring(valid(comp)), playing)
    end)
    if not ok then log("welcome voice %s failed: %s", key, tostring(e)) end
    if ok then log("welcome voice %s started", key) end
    if S and valid(S.sub) then
        local line = subtitleFor(key)
        if line then pcall(typeSubtitle, line) end
    end
    ExecuteInGameThread(pickVoice) -- decode the next line right after this one has started
end

-- Run a callback on a later game-thread tick without blocking the current one.  A deferred job queued
-- while Lua is active runs in the same tick's drain loop, so a real delay is what yields the tick.
local function nextTick(fn)
    ExecuteWithDelay(0, function()
        if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(fn) else fn() end
    end)
end

-- H46 external read-only controls and deferred bounded scan ---------------------
scheduleExternalScan = function()
    if externalScanQueued then return false end
    externalScanQueued = true
    nextTick(function()
        externalScanQueued = false
        local model = ensureExternalModel()
        local started = os.clock()
        local ok, snap, cleared = pcall(function() return model:refresh() end)
        externalScanLastMs = (os.clock() - started) * 1000
        if not ok then
            logError("external scan failed: %s", tostring(snap))
            return
        end
        externalScanCount = externalScanCount + 1
        log("external scan #%d rows=%d roots=%d truncated=%s ms=%.2f cleared=%s",
            externalScanCount, #model:rows(), #model:roots(), tostring(model.truncated == true),
            externalScanLastMs or 0, tostring(cleared == true))
        if S and valid(S.panel) and (S.built or S.open) then refresh() end
    end)
    return true
end

updateListControls = function()
    if not S then return end
    if valid(S.filterBtn) then
        local label = S.filter == "external" and "Filter: External"
            or (S.filter == "native" and "Filter: Installed" or "Filter: All")
        pcall(function() S.filterBtn:SetText(FText(label)) end)
    end
    if valid(S.searchBtn) then
        local label = "Search"
        if textEdit and textEdit.kind == "search" then
            label = "Search: " .. tostring(textEdit.text or "") .. "_"
        elseif S.query and S.query ~= "" then
            label = "Search: " .. tostring(S.query)
        end
        pcall(function() S.searchBtn:SetText(FText(label)) end)
    end
    if valid(S.refreshListBtn) then
        local label = externalScanQueued and "Refreshing external..." or "Refresh list"
        pcall(function() S.refreshListBtn:SetText(FText(label)) end)
    end
    if valid(S.externalSummary) then
        local model = S.externalModel
        local text
        if not model then
            text = "External read-only entries: not scanned yet (open the panel or Refresh list)."
        else
            local parts = {
                string.format("External read-only: %d rows / %d roots", #(model:rows() or {}), #(model:roots() or {})),
                model.truncated and ("truncated: " .. table.concat(model.truncation_reasons or {}, "; "))
                    or "scan bounded, truncated=false",
            }
            if #(model.notices or {}) > 0 then
                parts[#parts + 1] = "Notices: " .. table.concat(model.notices, " | ")
            end
            text = table.concat(parts, "  ·  ")
        end
        pcall(function() S.externalSummary:SetText(FText(text)) end)
    end
end

cycleFilter = function()
    if not S then return end
    S.filter = S.filter == "all" and "native" or (S.filter == "native" and "external" or "all")
    S.footerSig = nil
    log("external filter: %s", S.filter)
    refresh()
end

openSearch = function()
    if not S or textEdit then return end
    ensureKeyCaptureBinds()
    textEdit = { kind = "search", text = tostring(S.query or ""), original = tostring(S.query or ""), def = { maxLength = 64 } }
    _G.__PNDM_UI_TEXT = true
    setMenuInput(false)
    refresh()
end

requestExternalRefresh = function()
    if not S then return end
    scheduleExternalScan()
    log("external refresh requested")
    refresh()
end

-- Reload action ---------------------------------------------------------------------------------
-- The click handler only records the request and schedules the first slice on the next tick.
-- Each slice resumes the registry reload coroutine until the next mod boundary, so the game
-- thread is never held for a whole multi-mod reload and busy state stays visible meanwhile.
local function formatReloadResult(res)
    if type(res) ~= "table" then return "Reload failed: no result.", RED end
    local status = tostring(res.status or "")
    local reason = tostring(res.reason or "")
    local ids, seen = {}, {}
    local function add(id)
        id = tostring(id or "")
        if id ~= "" and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
    end
    for _, e in ipairs(res.errors or {}) do
        if type(e) == "table" and e.id ~= nil then add(e.id) end
    end
    if #ids == 0 then
        for _, id in ipairs(res.mods or {}) do add(id) end
    end
    local idText = #ids > 0 and (" [" .. table.concat(ids, ", ") .. "]") or ""
    if status == "reloaded" and res.ok ~= false then
        local n = tonumber(res.reloaded) or #(res.mods or {})
        if n == 0 then return "Reloaded 0 mods (no enabled mods).", GREY end
        local names = #ids > 0 and (": " .. table.concat(ids, ", ")) or "."
        return string.format("Reloaded %d mod(s)%s", n, names), GREEN
    elseif status == "busy" then
        return "Reload already in progress." .. (reason ~= "" and (" (" .. reason .. ")") or ""), AMBER
    elseif status == "restart_required" then
        return "Reload blocked: Restart required - " .. reason .. idText, AMBER
    elseif status == "validation_failed" then
        return "Reload rejected: " .. reason .. idText, RED
    elseif status == "activation_failed" then
        local msgs, seenMsg = {}, {}
        local function addMsg(msg)
            msg = tostring(msg or "")
            if msg ~= "" and not seenMsg[msg] then seenMsg[msg] = true; msgs[#msgs + 1] = msg end
        end
        for _, e in ipairs(res.errors or {}) do
            if type(e) == "table" then
                add(e.id)
                addMsg(e.message)
            else
                addMsg(e)
            end
        end
        if #msgs == 0 and reason ~= "" then addMsg(reason) end
        local reloadedIds, seenReloaded = {}, {}
        for _, id in ipairs(res.mods or {}) do
            id = tostring(id or "")
            if id ~= "" and not seenReloaded[id] then seenReloaded[id] = true; reloadedIds[#reloadedIds + 1] = id end
        end
        local extra = #reloadedIds > 0 and (" (reloaded " .. table.concat(reloadedIds, ", ") .. ")") or ""
        local restart = res.restartRequired == true and " Restart required." or ""
        local body = #msgs > 0 and table.concat(msgs, "; ") or reason
        return "Reload failed (activation): " .. body .. idText .. extra .. restart, RED
    elseif status == "cleanup_failed" then
        local extra = ""
        local reloadedIds = {}
        for _, id in ipairs(res.mods or {}) do reloadedIds[#reloadedIds + 1] = tostring(id) end
        local n = tonumber(res.reloaded) or #reloadedIds
        if #reloadedIds > 0 then
            extra = " (reloaded " .. table.concat(reloadedIds, ", ") .. ")"
        elseif n and n > 0 then
            extra = string.format(" (reloaded %d other mod%s)", n, n == 1 and "" or "s")
        end
        return "Reload failed (cleanup): Restart required - " .. reason .. extra, RED
    elseif status == "unavailable" then
        return "Reload unavailable: " .. reason, RED
    end
    return "Reload failed" .. (reason ~= "" and (": " .. reason) or "") .. idText, RED
end

local function updateReloadFooter()
    if S and valid(S.reloadNotice) then
        S.footerSig = nil
        updateFooter()
    end
end

local function finishReload(res)
    reloadState.busy = false
    reloadState.job = nil
    reloadState.stepScheduled = false
    reloadState.result = res
    reloadState.display, reloadState.color = formatReloadResult(res)
    if S and valid(S.panel) and valid(S.reloadNotice) then
        S.footerSig = nil
        refresh()
    elseif S then
        S.footerSig = nil
    end
end

local function driveReloadStep()
    local job = reloadState.job
    if not reloadState.busy or not job then return end
    reloadState.stepScheduled = false
    local ok, res, done = pcall(job.step)
    if not ok then
        finishReload({ ok = false, status = "error", restartRequired = true, reason = tostring(res),
            errors = { { kind = "internal", message = tostring(res) } } })
        return
    end
    if done or job.done then
        finishReload(type(res) == "table" and res or type(job.result) == "table" and job.result or
            { ok = false, status = "error", restartRequired = false, reason = "reload produced no result", errors = {} })
        return
    end
    if reloadState.job == job and reloadState.busy then
        reloadState.stepScheduled = true
        nextTick(function()
            if reloadState.job ~= job or not reloadState.busy then return end
            driveReloadStep()
        end)
    end
end

requestReload = function()
    if reloadBusy() then
        if reloadState.busy then
            updateReloadFooter()
        else
            reloadState.display, reloadState.color = "Reload already in progress.", AMBER
            updateReloadFooter()
        end
        log("reload request ignored: reload already in progress")
        return
    end
    if textEdit then endEdit(false) end
    if capture then
        capture = nil
        _G.__PNDM_UI_CAPTURE = nil
        setMenuInput(true)
    end
    reloadState.busy = true
    reloadState.job = nil
    reloadState.result = nil
    reloadState.stepScheduled = false
    reloadState.display, reloadState.color = "Reloading mods...", AMBER
    updateReloadFooter()

    if type(Registry.startReload) == "function" then
        local ok, job, busy = pcall(Registry.startReload)
        if not ok then
            finishReload({ ok = false, status = "error", restartRequired = false, reason = tostring(job),
                errors = { { kind = "internal", message = tostring(job) } } })
            return
        end
        if not job then
            finishReload(type(busy) == "table" and busy or
                { ok = false, status = "busy", restartRequired = false, reason = "reload already in progress", errors = {} })
            return
        end
        reloadState.job = job
        reloadState.stepScheduled = true
        nextTick(function()
            if reloadState.job ~= job or not reloadState.busy then return end
            driveReloadStep()
        end)
        return
    end

    if type(Registry.reload) ~= "function" then
        finishReload({ ok = false, status = "unavailable", restartRequired = false,
            reason = "reload is unavailable", errors = {} })
        return
    end
    -- Older/mocked registries with only the synchronous call still run on a later tick, never in
    -- the click handler.
    nextTick(function()
        if not reloadState.busy or reloadState.job ~= nil then return end
        local ok, res = pcall(Registry.reload)
        if not ok then
            res = { ok = false, status = "error", restartRequired = false, reason = tostring(res),
                errors = { { kind = "internal", message = tostring(res) } } }
        elseif type(res) ~= "table" then
            res = { ok = false, status = "error", restartRequired = false,
                reason = "reload returned no result", errors = {} }
        end
        finishReload(res)
    end)
end

-- Build one row/detail per tick so a large mod list never blocks a frame.  The next step is scheduled
-- for a later tick (never recursively in the same drain), and opening the panel simply shows it while
-- the same prebuild keeps filling it.
local function prebuild(state)
    local attempts = 0
    local function step()
        ExecuteInGameThread(function()
            if S ~= state or state.built or state.prebuildAborted then return end
            local refsOk, badRef = refsValid(state)
            if not refsOk then
                state.prebuildAborted = true
                logError("panel prebuild stopped: widget reference '%s' is no longer valid", tostring(badRef))
                return
            end
            attempts = attempts + 1
            if not state.bgDone then
                state.bgDone = true
                if not state.bgOk then applyBackground(state) end
                if not state.open then pickVoice() end
            end
            if listPending() then
                refresh({ list = true, maxRows = 1 })
            elseif state.detailSig == nil then
                refresh({ detail = true })
            elseif state.footerSig == nil then
                refresh({ footer = true })
            elseif nextUnbuiltDetail() then
                refresh({ detailAhead = true })
            end
            if listPending() or state.detailSig == nil or state.footerSig == nil or nextUnbuiltDetail() then
                if attempts > 400 then
                    logError("panel prebuild did not finish; it will be completed when opened")
                    return
                end
                nextTick(step)
            else
                state.built = true
                log("panel prebuilt")
                if state.open and state.welcomePending then
                    -- Welcome audio loads a sound asset; do not block the opening tick.  The panel
                    -- list/details/footer are already visible, so play it shortly afterwards.
                    ExecuteWithDelay(250, function()
                        ExecuteInGameThread(function()
                            if S ~= state or not state.open or not state.welcomePending then return end
                            state.welcomePending = nil
                            playWelcome()
                        end)
                    end)
                end
            end
        end)
    end
    step()
end

-- The panel widgets are created from the title's own live tree, so the prebuild waits only for the
-- title's root child count to stay unchanged for a couple of short checks (no fixed multi-second idle
-- wait), and never runs before the Mods button is already in place.
local PREBUILD_IDLE_MS = 50
local PREBUILD_RECHECK_MS = 16
local PREBUILD_STABLE_CHECKS = 2
local PREBUILD_MAX_RECHECKS = 400

local function schedulePrebuild(state)
    if state.prebuildScheduled or state.prebuildStarted or state.built or state.prebuildAborted then return end
    state.prebuildScheduled = true
    local function rootChildren()
        local ok, n = pcall(function() return state.root:GetChildrenCount() end)
        return ok and n or nil
    end
    local last = rootChildren()
    local stable = 0
    local rechecks = 0
    local function check()
        ExecuteInGameThread(function()
            if S ~= state or state.built or state.prebuildStarted or state.prebuildAborted then return end
            local refsOk, badRef = refsValid(state)
            if not refsOk then
                state.prebuildAborted = true
                logError("panel prebuild skipped: widget reference '%s' is no longer valid", tostring(badRef))
                return
            end
            local now = rootChildren()
            if now == last then
                stable = stable + 1
            else
                stable = 0
                last = now
            end
            if stable < PREBUILD_STABLE_CHECKS and rechecks < PREBUILD_MAX_RECHECKS then
                rechecks = rechecks + 1
                ExecuteWithDelay(PREBUILD_RECHECK_MS, check)
                return
            end
            state.prebuildStarted = true
            log("title screen idle; starting the panel prebuild")
            nextTick(function() prebuild(state) end)
        end)
    end
    ExecuteWithDelay(PREBUILD_IDLE_MS, check)
end

---------------------------------------------------------------------------------------------------
-- string edit polling (only while the panel is open)
---------------------------------------------------------------------------------------------------
local function commitEdits()
    if not S or reloadBusy() then return end
    for _, ed in ipairs(S.edits or {}) do
        if valid(ed.box) then
            local ok, cur = pcall(function() return ed.box:GetText():ToString() end)
            if ok and cur ~= ed.last then
                ed.last = cur
                applySetting(ed.mod, ed.key, cur, true)
            end
        end
    end
end

local function cachedPlayerController()
    if S and valid(S.gpc) then return S.gpc end
    local gpc = FindFirstOf("PlayerController")
    if S and valid(gpc) then S.gpc = gpc end
    return gpc
end

-- A mouse press on a text box must focus it (the title's UINav layer would otherwise swallow the keys).
setMenuInput = function(allow)
    if not S or S.menuInput == allow then return end
    local pc = S.title and S.title.UINavPC
    if valid(pc) and pcall(function() pc:SetAllowAllMenuInput(allow) end) then
        -- the game also has plain key shortcuts (e.g. a letter that opens its Settings screen); while typing,
        -- the PlayerController must not see keys at all. Native key binds do not depend on it.
        local gpc = cachedPlayerController()
        if valid(gpc) then
            pcall(function() if allow then gpc:EnableInput(gpc) else gpc:DisableInput(gpc) end end)
        end
        S.menuInput = allow
        log("menu navigation input %s", allow and "restored" or "suspended for text entry")
    end
end

local function focusClickedEdit()
    if not S or not S.edits or #S.edits == 0 then return end
    -- while a text box has keyboard focus the title's navigation layer must not react to typed keys
    local typing = false
    for _, ed in ipairs(S.edits) do
        if valid(ed.box) then
            local okf, f = pcall(function() return ed.box:HasKeyboardFocus() end)
            if okf and f then typing = true end
        end
    end
    setMenuInput(not typing)
    local pc = cachedPlayerController()
    if not valid(pc) then return end
    local okd, down = pcall(function() return pc:IsInputKeyDown({ KeyName = FName("LeftMouseButton") }) end)
    if not okd or not down then S.mouseWasDown = false return end
    if S.mouseWasDown then return end
    S.mouseWasDown = true
    for _, ed in ipairs(S.edits) do
        if valid(ed.box) then
            local okh, hov = pcall(function() return ed.box:IsHovered() end)
            if okh and hov then
                pcall(function() ed.box:SetKeyboardFocus() end)
                log("text box focused (%s)", tostring(ed.key))
            end
        end
    end
end

local pollToken = 0
local function startPolling()
    pollToken = pollToken + 1
    local token = pollToken
    local updatePollElapsed = 0
    local function tickUpdatePoll()
        if not (S and S.open) then return end
        if not (S.installing or S.updateState == "installing") then
            updatePollElapsed = 0
            return
        end
        updatePollElapsed = updatePollElapsed + 80
        if updatePollElapsed >= 480 then
            updatePollElapsed = 0
            S.ignoreStaleError = false
            updateFooter()
        end
    end
    local loop = rawget(_G, "LoopAsync")
    if type(loop) == "function" then
        loop(80, function()
            if token ~= pollToken or not S or not S.open then return true end
            focusClickedEdit()
            tickUpdatePoll()
            return false
        end)
        loop(700, function()
            if token ~= pollToken or not S or not S.open then return true end
            commitEdits()
            return false
        end)
        return
    end
    local function fast()
        if token ~= pollToken then return end
        ExecuteInGameThread(function()
            if token ~= pollToken or not S or not S.open then return end
            focusClickedEdit()
            tickUpdatePoll()
        end)
        ExecuteWithDelay(80, fast)
    end
    ExecuteWithDelay(80, fast)
    local function tick()
        if token ~= pollToken then return end
        ExecuteInGameThread(function()
            if token ~= pollToken or not S or not S.open then return end
            commitEdits()
        end)
        ExecuteWithDelay(700, tick)
    end
    ExecuteWithDelay(700, tick)
end

---------------------------------------------------------------------------------------------------
-- open / close
---------------------------------------------------------------------------------------------------
local function suppressTitleControls()
    if not S or S.titleControlsSuppressed then return end
    local states = {}
    for _, w in ipairs(S.disableList or {}) do
        if valid(w) then
            local ok, enabled = pcall(function() return w:GetIsEnabled() end)
            local known = ok and type(enabled) == "boolean"
            local changed = not (known and enabled == false)
            states[#states + 1] = { widget = w, known = known, enabled = enabled, changed = changed }
            if changed then pcall(function() w:SetIsEnabled(false) end) end
        end
    end
    S.titleControlStates = states
    S.titleControlsSuppressed = true
end

local function restoreTitleControls(state)
    state = state or S
    if not state or not state.titleControlsSuppressed then return false end
    state.titleControlsSuppressed = false
    local states = state.titleControlStates or {}
    state.titleControlStates = nil
    for _, item in ipairs(states) do
        if item.changed and valid(item.widget) then
            local value = item.known and item.enabled or true
            pcall(function() item.widget:SetIsEnabled(value == true) end)
        end
    end
    return true
end

local function syncTitleControls(state)
    state = state or S
    if not state then return false end
    if #inputOwnership.shared.leases > 0 then return false end
    return restoreTitleControls(state)
end

local function bindEmptyListener(state)
    if not state then return end
    local mgr = inputOwnership.shared
    if state.emptyListenerManager == mgr then return end
    if state.emptyListenerManager and type(state.emptyListenerManager.removeEmptyListener) == "function" then
        pcall(function() state.emptyListenerManager:removeEmptyListener(state.emptyListener) end)
    end
    state.emptyListenerManager = mgr
    state.emptyListener = mgr:addEmptyListener(function()
        restoreTitleControls(state)
    end)
end

local function panelButtons(root)
    local out, seen = {}, {}
    -- Only actionable buttons belong in the modal focus ring.  A handlerless pseudo-button
    -- (the "Installed Mods" heading) must never become the first focus target.
    local function actionable(w)
        local okF, f = pcall(function() return w:GetFullName() end)
        if not okF or type(f) ~= "string" then return false end
        return static[f] ~= nil or dyn[f] ~= nil
    end
    local function keyOf(w)
        local okA, a = pcall(function() return w:GetAddress() end)
        if okA and type(a) == "number" then return "a:" .. tostring(a) end
        local okF, f = pcall(function() return w:GetFullName() end)
        if okF and type(f) == "string" then return "f:" .. f end
        return nil
    end
    local function add(w)
        if not valid(w) then return end
        local key = keyOf(w)
        if key and seen[key] then return end
        if key then seen[key] = true end
        out[#out + 1] = w
    end
    local function walk(node, depth)
        if not valid(node) or depth > 10 then return end
        local okV, vis = pcall(function() return node:GetVisibility() end)
        if okV and type(vis) == "number" and (vis == 1 or vis == 2) then return end
        local cls = ""
        local okC, c = pcall(function() return node:GetClass():GetFName():ToString() end)
        if okC and type(c) == "string" then cls = c end
        if cls == "WB_UINavButton_Text_C" or cls == "WB_UINavButton_UseImage_C"
            or cls == "WB_UINavButton_NoImage_C" or cls:match("^WB_UINavButton_.+_C$") then
            local okE, en = pcall(function() return node:GetIsEnabled() end)
            if not (okE and en == false) and actionable(node) then add(node) end
        end
        local okN, count = pcall(function() return node:GetChildrenCount() end)
        if okN and type(count) == "number" then
            for i = 0, count - 1 do
                local okG, child = pcall(function() return node:GetChildAt(i) end)
                if okG then walk(child, depth + 1) end
            end
        end
    end
    if valid(root) then walk(root, 0) end
    if #out == 0 and S then
        local function fallback(entry)
            local w = type(entry) == "table" and (entry[1] or entry.nb) or entry
            if not valid(w) then return end
            local okV, vis = pcall(function() return w:GetVisibility() end)
            if okV and type(vis) == "number" and (vis == 1 or vis == 2) then return end
            local okE, en = pcall(function() return w:GetIsEnabled() end)
            if okE and en == false then return end
            if not actionable(w) then return end
            add(w)
        end
        for _, entry in ipairs(S.staticBtns or {}) do fallback(entry) end
        local names = {}
        for owner in pairs(S.btns or {}) do names[#names + 1] = owner end
        table.sort(names, function(a, b) return tostring(a) < tostring(b) end)
        for _, owner in ipairs(names) do
            for _, entry in ipairs(S.btns[owner] or {}) do fallback(entry) end
        end
    end
    return out
end

local function releaseTitleLease(state)
    if not state or not state.lease then return true end
    local lease = state.lease
    state.lease = nil
    local ok, err = inputOwnership.shared:release(lease)
    if not ok then log("Mods panel input restore failed: %s", tostring(err)) end
    return ok, err
end

openPanel = function(origin, generation)
    local state = origin or S
    if not state or S ~= state or state.open then return false end
    -- An aborted shell never becomes usable: an old pending click/queued open must be discarded
    -- explicitly and must not re-pend after the abort.
    if state.shellAborted then
        state.pendingOpen = false
        state.openRetryScheduled = false
        return false
    end
    -- A queued click belongs to one title generation.  closePanel/onLost/inject/abort bump it, so an
    -- old queued click can never open the replacement title or reopen after an explicit cancel.
    if generation ~= nil and state.openGeneration ~= generation then return false end
    -- The button exists first; shell1 creates the panel, shell2 creates the footer/notice.  A click
    -- before the usable footer is remembered and opens the panel as soon as the footer exists.
    if not footerReady(state) then
        state.pendingOpen = true
        return false
    end
    state.pendingOpen = false
    -- An early click must not synchronously build every row and import every icon: the same
    -- per-tick prebuild keeps filling the shown panel.
    state.folderStatus = nil
    state.installError = nil
    state.footerSig = nil
    local started = os.clock()
    if state.built then
        refresh()
    else
        refresh({ footer = true })
        schedulePrebuild(state)
    end
    local refreshed = os.clock()
    state.open = true
    state.panel:SetVisibility(VIS_SELFHITINVIS)
    -- Modal ownership needs real usable controls.  The footer buttons exist by now; if no target
    -- can be collected, do not take a lease that would start with a zero focus index.
    if #panelButtons(state.panel) == 0 then
        state.open = false
        state.pendingOpen = true
        pcall(function() state.panel:SetVisibility(VIS_COLLAPSED) end)
        -- shell2 has already consumed its one retry.  Keep the first click reachable with a
        -- bounded next-tick retry until footer/list controls become usable or it is cancelled.
        if not state.openRetryScheduled then
            state.openRetryScheduled = true
            state.openRetryCount = (state.openRetryCount or 0) + 1
            if state.openRetryCount <= 120 then
                local retryGeneration = state.openGeneration
                nextTick(function()
                    if S ~= state or state.openGeneration ~= retryGeneration or state.shellAborted then return end
                    if not state.openRetryScheduled then return end
                    state.openRetryScheduled = false
                    if state.open or not state.pendingOpen then return end
                    openPanel(state, retryGeneration)
                end)
            else
                state.pendingOpen = false
                state.openRetryScheduled = false
                state.openRetryCount = nil
                logError("panel open stopped: no usable controls")
            end
        end
        return false
    end
    state.openRetryScheduled = false
    state.openRetryCount = nil
    suppressTitleControls()
    startPolling()
    resetButtons(allButtons())
    local lease, leaseErr = inputOwnership.shared:acquire({
        owner = state,
        reason = "Pandemonium Mods panel",
        kind = "mods",
        host = state.panel,
        trackViewport = false,
        isAlive = function()
            return valid(state.title) and valid(state.panel) and valid(state.title.UINavPC)
        end,
        getFocusables = function() return panelButtons(state.panel) end,
        activate = function(w)
            local fn = rawget(_G, "__PNDM_UI_DISPATCH")
            if type(fn) ~= "function" then return end
            local okN, name = pcall(function() return w:GetFullName() end)
            if okN and type(name) == "string" and name ~= "" then fn(name, w) end
        end,
        onBack = function()
            if S == state and state.open then closePanel() end
        end,
        onLost = function()
            if S ~= state then return end
            state.open = false
            state.lease = nil
            state.pendingOpen = false
            state.openGeneration = (state.openGeneration or 0) + 1
            state.openRetryScheduled = false
            state.openRetryCount = nil
            state.welcomePending = nil
            state.menuInput = true
            textEdit = nil
            _G.__PNDM_UI_TEXT = nil
            capture = nil
            _G.__PNDM_UI_CAPTURE = nil
            stopWelcome()
            subToken = subToken + 1
            if valid(state.sub) then setSubtitle(" ") end
            pollToken = pollToken + 1
            if valid(state.panel) then pcall(function() state.panel:SetVisibility(VIS_COLLAPSED) end) end
            syncTitleControls(state)
        end,
        focusFirst = true,
    })
    if lease then
        state.lease = lease
        bindEmptyListener(state)
    elseif leaseErr then
        log("Mods panel input lock unavailable: %s", tostring(leaseErr))
    end
    scheduleExternalScan()
    if state.built then playWelcome() else state.welcomePending = true end
    log("panel opened (prebuilt=%s, refresh=%.1f ms, show and welcome=%.1f ms)",
        tostring(state.built == true), (refreshed - started) * 1000, (os.clock() - refreshed) * 1000)
    return true
end

closePanel = function()
    if not S then return end
    S.openGeneration = (S.openGeneration or 0) + 1
    S.openRetryScheduled = false
    S.openRetryCount = nil
    commitEdits()
    textEdit = nil
    _G.__PNDM_UI_TEXT = nil
    capture = nil
    _G.__PNDM_UI_CAPTURE = nil
    S.open = false
    S.welcomePending = nil
    S.pendingOpen = false
    stopWelcome()
    subToken = subToken + 1
    if valid(S.sub) then setSubtitle(" ") end
    pollToken = pollToken + 1
    setMenuInput(true)
    if valid(S.panel) then pcall(function() S.panel:SetVisibility(VIS_COLLAPSED) end) end
    releaseTitleLease(S)
    syncTitleControls(S)
    if valid(S.modsBtn) then pcall(function() S.modsBtn:OnButtonUnhovered() end) end
    log("panel closed")
end

---------------------------------------------------------------------------------------------------
-- injection into WB_Title_C
---------------------------------------------------------------------------------------------------
local function childByName(root, name)
    local n = root:GetChildrenCount()
    for i = 0, n - 1 do
        local c = root:GetChildAt(i)
        if valid(c) and c:GetFName():ToString() == name then return c, i end
    end
end

-- The left social column fades in/out with the title's animations; copy its opacity/visibility onto the
-- Mods button so it behaves exactly like its siblings.
local mirrorToken = 0
local MIRROR_ACTIVE_MS = 60
local MIRROR_IDLE_MS = 250

-- The title host is the UserWidget WB_Title_C. Its VerticalBox children inherit
-- Widget:IsInViewport too, but a nested child may legitimately report false while
-- the active host is visible, so only the host decides whether the mirror is idle.
local function mirrorHostActive(state)
    if not state or not valid(state.title) then return false end
    local okV, inVp = pcall(function() return state.title:IsInViewport() end)
    if not okV or type(inVp) ~= "boolean" or inVp ~= true then return false end
    local okVis, vis = pcall(function() return state.title:GetVisibility() end)
    if okVis and type(vis) == "number" and (vis == VIS_COLLAPSED or vis == VIS_HIDDEN) then return false end
    return true
end

local function startMirror(ref, mine)
    mirrorToken = mirrorToken + 1
    local token = mirrorToken
    local state = S
    local title = state and state.title
    if not state or not title or not valid(title) then return end
    local lastO, lastV, lastX
    local scheduleRecheck, scheduleFallback

    -- Returns "active", "idle" (same-instance return may resume) or "stop".
    local function step()
        if token ~= mirrorToken or not S or S ~= state then return "stop" end
        if not valid(state.title) or state.title ~= title then
            if token == mirrorToken then mirrorToken = mirrorToken + 1 end
            return "stop"
        end
        -- Inactive title: do not poll or mutate the title-owned children. A
        -- bounded host-only recheck resumes the same instance when it returns.
        if not mirrorHostActive(state) then return "idle" end
        if not valid(ref) or not valid(mine) then
            if token == mirrorToken then mirrorToken = mirrorToken + 1 end
            return "stop"
        end
        -- Mirror horizontal inset if another mod (e.g. Ultrawide) shifts the left column inward.
        local okX, refX = pcall(function() return ref.Slot:GetPosition().X end)
        if okX and type(refX) == "number" and (lastX == nil or math.abs(refX - lastX) > 0.01) then
            lastX = refX
            pcall(function()
                local pos = mine.Slot:GetPosition()
                mine.Slot:SetPosition({ X = -refX, Y = pos.Y })
            end)
        end
        -- the title animates the social buttons themselves (children of the column), not the column
        local okO, o = pcall(function()
            local v = ref.RenderOpacity
            local c = ref:GetChildAt(0)
            if valid(c) then v = math.min(v, c.RenderOpacity) end
            return v
        end)
        local oKnown = okO and type(o) == "number"
        if oKnown and (lastO == nil or o ~= lastO) then
            lastO = o
            pcall(function() mine:SetRenderOpacity(o) end)
        end
        local okV, v = pcall(function() return ref:GetVisibility() end)
        if okV and type(v) == "number" then
            local desired = v
            -- keep clicks off while mostly transparent, then restore the mirrored value
            if oKnown and o < 0.3 and desired == VIS_SELFHITINVIS then desired = VIS_HITINVIS end
            if lastV == nil or desired ~= lastV then
                lastV = desired
                pcall(function() mine:SetVisibility(desired) end)
            end
        end
        return "active"
    end

    local function runActiveLoop()
        local loop = rawget(_G, "LoopAsync")
        if type(loop) ~= "function" then return false end
        local ok, err = pcall(loop, MIRROR_ACTIVE_MS, function()
            local status = step()
            if status == "idle" then scheduleRecheck() end
            return status ~= "active"
        end)
        if not ok then
            log("title mirror active loop registration failed: %s", tostring(err))
            return false
        end
        return true
    end

    scheduleRecheck = function()
        if token ~= mirrorToken then return end
        local delay = rawget(_G, "ExecuteWithDelay")
        if type(delay) ~= "function" then return end
        local thread = rawget(_G, "ExecuteInGameThread")
        local function wake()
            if token ~= mirrorToken then return end
            local function check()
                if token ~= mirrorToken then return end
                local status = step()
                if status == "active" then
                    if not runActiveLoop() then scheduleFallback() end
                elseif status == "idle" then
                    scheduleRecheck()
                end
            end
            if type(thread) == "function" then thread(check) else check() end
        end
        delay(MIRROR_IDLE_MS, wake)
    end

    scheduleFallback = function()
        if token ~= mirrorToken then return end
        local delay = rawget(_G, "ExecuteWithDelay")
        if type(delay) ~= "function" then return end
        local thread = rawget(_G, "ExecuteInGameThread")
        local function tick()
            if token ~= mirrorToken then return end
            local function run()
                if token ~= mirrorToken then return end
                local status = step()
                if status == "stop" then return end
                delay(status == "idle" and MIRROR_IDLE_MS or MIRROR_ACTIVE_MS, tick)
            end
            if type(thread) == "function" then thread(run) else run() end
        end
        delay(MIRROR_ACTIVE_MS, tick)
    end

    if not runActiveLoop() then scheduleFallback() end
end

-- A shell that cannot finish (invalid title/root/panel, failed construction or teardown) stays
-- aborted.  Clear pending opens and bump the generation so queued clicks cannot re-pend/open it.
local function abortShell(state)
    if not state then return end
    state.shellAborted = true
    state.pendingOpen = false
    state.openGeneration = (state.openGeneration or 0) + 1
    state.openRetryScheduled = false
    state.openRetryCount = nil
    state.welcomePending = nil
    if state.open then
        state.open = false
        state.lease = nil
    end
    if valid(state.panel) then pcall(function() state.panel:SetVisibility(VIS_COLLAPSED) end) end
    restoreTitleControls(state)
end

-- Create the Mods panel shell on later game-thread ticks after the button is already visible.
-- Step 1 builds the panel frame/background and the list/detail columns; step 2 adds the footer,
-- the game's ornate frame and starts the same per-tick prebuild that fills the hidden panel.
local function buildShell(state)
    local shell2
    local function shell1()
        ExecuteInGameThread(function()
            if S ~= state or state.shellAborted or state.shellReady then return end
            if not valid(state.title) or not valid(state.root) then abortShell(state); return end
            local ok, e = pcall(function()
                local tree, title, root = state.tree, state.title, state.root
                -- panel (child of the title's Root canvas, above everything)
                local panel = mk("CanvasPanel", tree, "PNDM_Panel")
                local pslot = root:AddChildToCanvas(panel)
                pslot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
                pslot:SetOffsets(margin(0, 0, 0, 0))
                pslot:SetZOrder(100)
                panel:SetVisibility(VIS_COLLAPSED)
                state.panel = panel

                -- Same backdrop as the Settings screen: blurred title behind the game's own DialogueBox_sub texture.
                pcall(function()
                    local blur = mk("BackgroundBlur", tree)
                    blur:SetBlurStrength(10)
                    canvasFill(panel, blur)
                end)
                local bg = mk("Image", tree)
                bg:SetColorAndOpacity({ R = 0.03, G = 0.015, B = 0.04, A = 1 }) -- stand-in until the texture is applied
                canvasFill(panel, bg)
                state.bg = bg
                applyBackground(state) -- already loaded by the title/settings, so this is instant; retried at prebuild

                -- content area, laid out inside the frame's opening
                local content = mk("VerticalBox", tree)
                local cs = panel:AddChildToCanvas(content)
                cs:SetAnchors({ Minimum = { X = 0.085, Y = 0.15 }, Maximum = { X = 0.915, Y = 0.86 } })
                cs:SetOffsets(margin(0, 0, 0, 0))
                state.content = content

                -- like Settings: the voice line's subtitle on top, then the tab, then the description
                state.sub = makeText(" ", 30, WHITE, { center = true, typeface = "Main", shadow = false })
                state.subGhost = makeText(" ", 30, PINK, { center = true, typeface = "Main", shadow = false })
                pcall(function() state.subGhost:SetOpacity(0.45) end)
                local subStack = mk("Overlay", tree)
                local gs = subStack:AddChildToOverlay(state.subGhost)
                pcall(function() gs:SetPadding(margin(3, 3, 0, 0)); gs:SetHorizontalAlignment(HA_CENTER); gs:SetVerticalAlignment(VA_CENTER) end)
                local fs = subStack:AddChildToOverlay(state.sub)
                pcall(function() fs:SetHorizontalAlignment(HA_CENTER); fs:SetVerticalAlignment(VA_CENTER) end)
                local subBox = mk("Border", tree)
                pcall(function() subBox:SetBrushColor({ R = 0, G = 0, B = 0, A = 0 }) end)
                pcall(function() subBox:SetHorizontalAlignment(HA_CENTER); subBox:SetVerticalAlignment(VA_CENTER) end)
                subBox:SetContent(subStack)
                addV(content, sized(subBox, nil, 96), 4, false, HA_CENTER)
                addV(content, makeBtn("Installed Mods", 530, 70, { pink = true, static = true }), 14, false, HA_CENTER)

                local actionHeading = makeText("MOD OPTIONS", 22, PINK, { center = true })
                addV(content, actionHeading, 4, false, HA_CENTER)
                state.titleActionBox = mk("HorizontalBox", tree)
                state.titleEntries = {}
                addV(content, state.titleActionBox, 8, false, HA_CENTER)

                local cols = mk("HorizontalBox", tree)
                addV(content, cols, 12, true)

                state.listScroll = mk("ScrollBox", tree)
                state.list = mk("VerticalBox", tree)
                state.listScroll:AddChild(state.list)
                addH(cols, sized(state.listScroll, 640, nil), 26, false, VA_FILL)

                local right = mk("Border", tree)
                right:SetBrushColor({ R = 0, G = 0, B = 0, A = 0.4 })
                right:SetPadding(margin(22, 18, 22, 18))
                state.detailScroll = mk("ScrollBox", tree)
                state.detail = mk("VerticalBox", tree)
                state.detailScroll:AddChild(state.detail)
                right:SetContent(state.detailScroll)
                addH(cols, right, 0, true, VA_FILL)
            end)
            if not ok then abortShell(state); logError("panel shell failed: %s", tostring(e)); return end
            nextTick(function() shell2() end)
        end)
    end

    shell2 = function()
        ExecuteInGameThread(function()
            if S ~= state or state.shellAborted or state.shellReady then return end
            if not valid(state.title) or not valid(state.root) or not valid(state.panel) then abortShell(state); return end
            local ok, e = pcall(function()
                local tree, title, panel = state.tree, state.title, state.panel
                local content = state.content
                local WBL = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
                local foot = mk("HorizontalBox", tree)
                addV(content, foot, 0)
                local fl = mk("VerticalBox", tree)
                state.notice = makeText("Restart the game to apply changes", 20, AMBER, { wrap = true })
                state.reloadNotice = makeText("", 19, AMBER, { wrap = true })
                state.reloadNotice:SetVisibility(VIS_COLLAPSED)
                state.count = makeText("", 20, GREY)
                state.updateNotice = makeText("", 18, AMBER, { wrap = true })
                state.updateNotice:SetVisibility(VIS_COLLAPSED)
                addV(fl, state.notice, 2)
                addV(fl, state.reloadNotice, 2)
                addV(fl, state.count, 2)
                addV(fl, state.updateNotice, 0)
                addH(foot, fl, 20, true)
                local installBtn = makeBtn("Install update", 240, 62, {
                    pink = true, keepText = true, hoverLook = true, static = true, handler = installUpdate,
                })
                pcall(function() installBtn:SetIsEnabled(false) end)
                installBtn:SetVisibility(VIS_COLLAPSED)
                addH(foot, installBtn, 12)
                state.installUpdateBtn = installBtn
                local openFolder = makeBtn("Open Mods folder", 320, 62, {
                    keepText = true, hoverLook = true, static = true, handler = openModsFolder,
                })
                addH(foot, openFolder, 12)
                state.openFolderBtn = openFolder
                local reloadBtn = makeBtn("Reload", 200, 62, {
                    keepText = true, hoverLook = true, static = true, handler = function() requestReload() end,
                })
                addH(foot, reloadBtn, 12)
                state.reloadBtn = reloadBtn
                local back = makeBtn("Back", 260, 62, { keepText = true, hoverLook = true, static = true, handler = function() closePanel() end })
                addH(foot, back)
                state.back = back

                -- H46 filter/search/external-refresh controls live on a second
                -- footer row so existing focus order and footer actions stay intact.
                local footExtra = mk("HorizontalBox", tree)
                addV(content, footExtra, 8, false, HA_CENTER)
                local filterBtn = makeBtn("Filter: All", 260, 54, {
                    keepText = true, hoverLook = true, static = true, handler = function() cycleFilter() end,
                })
                addH(footExtra, filterBtn, 10)
                state.filterBtn = filterBtn
                local searchBtn = makeBtn("Search", 320, 54, {
                    keepText = true, hoverLook = true, static = true, handler = function() openSearch() end,
                })
                addH(footExtra, searchBtn, 10)
                state.searchBtn = searchBtn
                local refreshListBtn = makeBtn("Refresh list", 260, 54, {
                    keepText = true, hoverLook = true, static = true, handler = function() requestExternalRefresh() end,
                })
                addH(footExtra, refreshListBtn, 10)
                state.refreshListBtn = refreshListBtn
                local extSummary = makeText("", 15, GREY, { wrap = true, center = true })
                addV(content, extSummary, 4, false, HA_CENTER)
                state.externalSummary = extSummary

                -- the game's own ornate frame with the heading plaque, drawn above the content like in Settings
                local frameSource = state.frameSource
                if valid(frameSource) then
                    local okF, eF = pcall(function()
                        local f = WBL:Create(title, frameSource:GetClass(), nil)
                        f:SetHeading(FText("MODS"), FText(""))
                        canvasFill(panel, f)
                        state.frame = f
                    end)
                    if not okF then log("frame create failed: %s", tostring(eF)) end
                end

                -- holds loaded icon textures so they stay referenced
                state.texHolder = mk("VerticalBox", tree)
                state.texHolder:SetVisibility(VIS_COLLAPSED)
                panel:AddChildToCanvas(state.texHolder)
            end)
            if not ok then abortShell(state); logError("panel shell failed: %s", tostring(e)); return end
            state.shellReady = true
            local m = state.metrics or {}
            log("injected Mods button + panel (btn pos %.1f,%.1f rowY %.0f scale %.2f)", m.posX or 0, m.posY or 0, m.rowY or 0, m.scaleX or 1)
            local t0 = os.clock()
            if state.pendingOpen then
                state.pendingOpen = false
                if S == state then openPanel(state, state.openGeneration) end
            end
            local t1 = os.clock()
            local okAdapter, adapter = pcall(require, "api.ui_widgets")
            if okAdapter and type(adapter.setTitleAdapter) == "function" then
                adapter.setTitleAdapter({ replace = addTitleEntry, widget = state.title })
            end
            local t2 = os.clock()
            schedulePrebuild(state)
            local t3 = os.clock()
            local ok2, e2 = pcall(Registry.fireTitleScreen, state.title)
            log("panel shell ready (open %.1f ms, adapter %.1f ms, prebuild schedule %.1f ms, title callbacks %.1f ms, ok=%s)",
                (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, (os.clock() - t3) * 1000,
                tostring(ok2))
            if not ok2 then logError("fireTitleScreen failed: %s", tostring(e2)) end
        end)
    end
    shell1()
end

-- Replace/teardown of a title state: preserve valid panel edits, then clear active edit,
-- capture, welcome audio/subtitle token, polling, modal lease, title controls and visibility.
local function teardownState(old)
    if not old then return end
    if old.edits and #old.edits > 0 then pcall(commitEdits) end
    -- Preserve the active typed value (valid user work) before dropping the old edit state.
    local activeEdit = textEdit
    if activeEdit and activeEdit.mod and activeEdit.key then
        -- Route through the guarded/logged setting commit: a running reload blocks the write
        -- (logged, no bypass) and a normal replacement preserves the valid typed value.
        pcall(applySetting, activeEdit.mod, activeEdit.key, activeEdit.text, true)
    end
    textEdit = nil
    _G.__PNDM_UI_TEXT = nil
    capture = nil
    _G.__PNDM_UI_CAPTURE = nil
    stopWelcome()
    subToken = subToken + 1
    if valid(old.sub) then pcall(function() setSubtitle(" ") end) end
    pollToken = pollToken + 1
    if old.menuInput == false and S == old then pcall(function() setMenuInput(true) end) end
    old.openGeneration = (old.openGeneration or 0) + 1
    old.pendingOpen = false
    old.openRetryScheduled = false
    old.openRetryCount = nil
    old.welcomePending = nil
    old.open = false
    if valid(old.panel) then pcall(function() old.panel:SetVisibility(VIS_COLLAPSED) end) end
    if old.emptyListenerManager and type(old.emptyListenerManager.removeEmptyListener) == "function" then
        pcall(function() old.emptyListenerManager:removeEmptyListener(old.emptyListener) end)
    end
    old.emptyListenerManager, old.emptyListener = nil, nil
    releaseTitleLease(old)
    restoreTitleControls(old)
    old.lease = nil
    if valid(old.modsBtn) then pcall(function() old.modsBtn:OnButtonUnhovered() end) end
end

local function inject(title)
    local tree = title.WidgetTree
    local root = tree and tree.RootWidget
    if not valid(root) then return false, "no root" end
    if S then teardownState(S) end
    local tpl = title.Button_Issue
    if not valid(tpl) then return false, "no Button_Issue" end
    -- Handlers hold widget/mod closures. Drop every stale closure before rebuilding a title.
    static, dyn = {}, {}
    -- leftovers of a previous Lua state (hot reload): remove them and inject afresh, never duplicate
    for _, nm in ipairs({ "PNDM_Panel", "PNDM_ModsBox" }) do
        local old = childByName(root, nm)
        if old then pcall(function() old:RemoveFromParent() end) end
    end

    local vb
    local frame, frameIdx = childByName(root, "WB_Common_Frame")
    for i = 0, root:GetChildrenCount() - 1 do
        local c = root:GetChildAt(i)
        if valid(c) and c:GetFName():ToString() == "VerticalBox_1" then vb = c end
    end

    S = { title = title, tree = tree, root = root, tpl = tpl, frameSource = frame,
          edits = {}, open = false, menuInput = true, shellReady = false, pendingOpen = false,
          openGeneration = 0, shellAborted = false, openRetryScheduled = false, openRetryCount = nil,
          selected = nil, disableList = {}, mainStyle = title.Button_NewGame['Button Style'],
          btns = {}, staticBtns = {}, rows = {}, rowSig = {},
          titleControlsSuppressed = false, titleControlStates = nil,
          emptyListener = nil, emptyListenerManager = nil,
          filter = "all", query = "", selectionInitialized = false }
    static = {}
    dyn = {}
    for _, nm in ipairs({ "VerticalBox_0", "VerticalBox_1", "Box_StreamGuide", "Button_DeleteSaveGame" }) do
        local w = childByName(root, nm)
        if w then S.disableList[#S.disableList + 1] = w end
    end
    if #inputOwnership.shared.leases > 0 then
        suppressTitleControls()
        bindEmptyListener(S)
    end

    -- keep the frame (and everything that was drawn after it) above the new button: bump their Z
    if frameIdx then
        for i = frameIdx, root:GetChildrenCount() - 1 do
            local c = root:GetChildAt(i)
            if valid(c) and valid(c.Slot) then pcall(function() c.Slot:SetZOrder(c.Slot:GetZOrder() + 1) end) end
        end
    end

    -- Mods button: mirror of "Report a Bug" (row 2 of VerticalBox_1) onto the right side. The left column is a
    -- VerticalBox with a render scale; replicate it (same slot size/scale/row offset) so both sides line up.
    local box = mk("VerticalBox", tree, "PNDM_ModsBox")
    local bslot = root:AddChildToCanvas(box)
    local posX, posY, sizeX, sizeY, alignY, rowY = -70, -540, 362.5, 420, 0, 0
    local scale, pivot = { X = 1, Y = 1 }, { X = 0.5, Y = 0.5 }
    if valid(vb) then
        for i = 0, vb:GetChildrenCount() - 1 do
            local c = vb:GetChildAt(i)
            if c:GetFName():ToString() == "Overlay_Issue" then break end
            local ds = c:GetDesiredSize()
            local pad = c.Slot.Padding
            rowY = rowY + ds.Y + pad.Top + pad.Bottom
        end
        local o = vb.Slot:GetOffsets()
        posX, posY, sizeX, sizeY = -o.Left, o.Top, o.Right, o.Bottom
        local okd, dsz = pcall(function() return vb:GetDesiredSize() end)
        if okd and dsz and dsz.Y and dsz.Y > 0 and dsz.Y < sizeY then posY = posY - (sizeY - dsz.Y) end
        alignY = vb.Slot:GetAlignment().Y
        scale = { X = vb.RenderTransform.Scale.X, Y = vb.RenderTransform.Scale.Y }
        pivot = { X = vb.RenderTransformPivot.X, Y = vb.RenderTransformPivot.Y }
    else
        rowY = 192
    end
    bslot:SetAnchors({ Minimum = { X = 1, Y = 1 }, Maximum = { X = 1, Y = 1 } })
    bslot:SetAlignment({ X = 1, Y = alignY })
    bslot:SetPosition({ X = posX, Y = posY })
    bslot:SetSize({ X = sizeX, Y = sizeY })
    bslot:SetAutoSize(false)
    pcall(function() box:SetRenderScale(scale); box:SetRenderTransformPivot(pivot) end)
    local spacer = mk("Spacer", tree)
    spacer:SetSize({ X = 1, Y = rowY })
    box:AddChildToVerticalBox(spacer)

    local WBL = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local modsBtn = WBL:Create(title, tpl:GetClass(), nil)
    setProp(modsBtn, 'Button Style', tpl['Button Style'], "Mods button 'Button Style'")
    modsBtn.bUseTextColor = tpl.bUseTextColor
    modsBtn.TextDefaultColor = tpl.TextDefaultColor
    modsBtn.TextNavigatedColor = tpl.TextNavigatedColor
    modsBtn['In Width Override'] = tpl['In Width Override']
    modsBtn['In Height Override'] = tpl['In Height Override']
    modsBtn.FontSize = tpl.FontSize
    pcall(function() modsBtn:PreConstruct(false) end)
    modsBtn:SetText(FText("Mods"))
    pcall(function() modsBtn:SwitchTextColorToDefault() end)
    local mslot = box:AddChildToVerticalBox(modsBtn)
    mslot:SetHorizontalAlignment(HA_FILL)
    mslot:SetVerticalAlignment(VA_CENTER)
    S.modsBtn = modsBtn
    S.modsBox = box
    S.metrics = { posX = posX, posY = posY, rowY = rowY, scaleX = scale.X }
    local state = S
    -- Bind the click to this title state and button identity: a rebuilt title resets the maps,
    -- and a queued click from the previous title must not open or pend this one.
    static[modsBtn:GetFullName()] = {
        fn = function() openPanel(state) end, state = state, widget = modsBtn, opens = true,
    }
    if valid(vb) then startMirror(vb, box) end

    log("injected Mods button (btn pos %.1f,%.1f rowY %.0f scale %.2f)", posX, posY, rowY, scale.X)
    nextTick(function() buildShell(state) end)
    return true
end

local function handleTitle(title)
    if not valid(title) then return end
    local name = titleKey(title)
    if seenTitles[name] then return end
    local ok, res, why = pcall(inject, title)
    if not ok then logError("inject failed: %s", tostring(res)) return end
    if res == false then log("title screen not ready for injection (%s)", tostring(why)) return end
    seenTitles[name] = true
    -- The Mods button is in the live tree now.  The panel shell, the mod title
    -- callbacks and the panel prebuild are built on the following ticks.
end

-- The widget tree of a new WB_Title_C is built after NotifyOnNewObject fires (or may be
-- discovered later when a notification was missed).  Inject on the first game-thread check
-- where the live tree is valid: never wait a fixed polling interval on the critical path.
local TITLE_READY_TIMEOUT_SECONDS = 60
local function titleTreeReady(title)
    -- Class defaults share WB_Title_C's class name but own the template
    -- WidgetTree, which is never populated as a live title screen.
    local okName, widgetName = pcall(function() return title:GetName() end)
    if not okName or widgetName == "Default__WB_Title_C" then return false end
    local ready = false
    pcall(function()
        local r = title.WidgetTree and title.WidgetTree.RootWidget
        ready = valid(r) and r:GetChildrenCount() > 5 and valid(title.Button_Issue)
    end)
    return ready
end

local function whenReady(title, _attempt)
    if not valid(title) then return end
    local name = titleKey(title)
    if seenTitles[name] or pendingTitles[name] then return end
    local okName, widgetName = pcall(function() return title:GetName() end)
    if not okName or widgetName == "Default__WB_Title_C" then return end
    pendingTitles[name] = true
    local started = os.time()
    local checks = 0
    log("title screen seen, waiting for its widget tree")
    local function attempt()
        if not valid(title) then pendingTitles[name] = nil; return end
        if seenTitles[name] then pendingTitles[name] = nil; return end
        if titleTreeReady(title) then
            pendingTitles[name] = nil
            handleTitle(title)
            return
        end
        checks = checks + 1
        if os.time() - started >= TITLE_READY_TIMEOUT_SECONDS or checks >= 10000 then
            pendingTitles[name] = nil
            logError("gave up waiting for the title widget tree")
            return
        end
        nextTick(attempt)
    end
    ExecuteInGameThread(attempt)
end

---------------------------------------------------------------------------------------------------
-- hooks
---------------------------------------------------------------------------------------------------
local function sameWidget(a, b)
    if a == b then return true end
    if not valid(a) or not valid(b) then return false end
    local okA, aa = pcall(function() return a:GetAddress() end)
    local okB, ab = pcall(function() return b:GetAddress() end)
    if okA and okB and type(aa) == "number" and type(ab) == "number" then return aa == ab end
    local okF, af = pcall(function() return a:GetFullName() end)
    local okG, bf = pcall(function() return b:GetFullName() end)
    return okF and okG and type(af) == "string" and af ~= "" and af == bf
end

_G.__PNDM_UI_DISPATCH = function(name, widget)
    local entry = static[name]
    if entry == nil then entry = dyn[name] end
    if type(entry) ~= "table" or type(entry.fn) ~= "function" then return end
    local state = entry.state
    if state ~= nil and S ~= state then return end
    if state ~= nil and state.shellAborted then return end
    if widget ~= nil and entry.widget ~= nil and not sameWidget(widget, entry.widget) then return end
    local f = entry.fn
    local generation = state and state.openGeneration
    if entry.opens then
        if not state or state.open then return end
        -- run on the next game-thread tick: never inside the delegate that is currently being broadcast,
        -- and without any fixed delay.  Repeated clicks coalesce when the panel/lease is opened.
        ExecuteInGameThread(function()
            if S ~= state or state.openGeneration ~= generation or state.shellAborted then return end
            if entry.widget ~= nil and not valid(entry.widget) then return end
            local ok, err = pcall(f)
            if not ok then logError("click handler error: %s", tostring(err)) end
        end)
        return
    end
    -- Non-open handlers (Back, Reload, settings, title actions) are bound to their title,
    -- generation and clicked widget: an old or destroyed widget queued before replacement/cancel
    -- must not close or act on a new panel.
    ExecuteInGameThread(function()
        if state ~= nil and (S ~= state or state.openGeneration ~= generation or state.shellAborted) then return end
        if entry.widget ~= nil and not valid(entry.widget) then return end
        local ok, err = pcall(f)
        if not ok then logError("click handler error: %s", tostring(err)) end
    end)
end

local function installHooks()
    if not _G.__PNDM_UI_CLICKHOOK then
        local ok, e = pcall(RegisterHook, "/Script/UINavigation.UINavComponent:OnButtonClicked", function(self)
            local okc, name, widget = pcall(function()
                local w = self:get()
                return w:GetFullName(), w
            end)
            if okc and _G.__PNDM_UI_DISPATCH then _G.__PNDM_UI_DISPATCH(name, widget) end
        end)
        if ok then _G.__PNDM_UI_CLICKHOOK = true else logError("click hook failed: %s", tostring(e)) end
    end
    if not _G.__PNDM_UI_ESC then
        local ok = pcall(RegisterKeyBind, Key.ESCAPE, function()
            ExecuteInGameThread(function()
                if _G.__PNDM_UI_ESCFN then _G.__PNDM_UI_ESCFN() end
            end)
        end)
        if ok then _G.__PNDM_UI_ESC = true end
    end
    _G.__PNDM_UI_ESCFN = function()
        if textEdit then endEdit(false) return end
        if _G.__PNDM_UI_CAPTURE then
            _G.__PNDM_UI_CAPTURE = nil; capture = nil; setMenuInput(true); refresh(); return
        end
        if inputOwnership.shared:top() then
            inputOwnership.shared:backFromKey("Escape")
            return
        end
        if S and S.open then closePanel()
        elseif S then
            -- Explicit cancel also discards a queued/pending open while the panel is still closed.
            S.pendingOpen = false
            S.openGeneration = (S.openGeneration or 0) + 1
            S.openRetryScheduled = false
            S.openRetryCount = nil
        end
    end
    if not _G.__PNDM_UI_NEWOBJ then
        local ok, e = pcall(NotifyOnNewObject, "/Script/UMG.UserWidget", function(obj)
            local okc, cn = pcall(function() return obj:GetClass():GetFName():ToString() end)
            -- A class default (`Default__WB_Title_C`) has the same class but
            -- its WidgetTree is the template tree and never becomes ready.
            local okn, nn = pcall(function() return obj:GetName() end)
            if okc and okn and cn == "WB_Title_C" and nn ~= "Default__WB_Title_C"
                and _G.__PNDM_UI_ONTITLE then
                _G.__PNDM_UI_ONTITLE(obj)
            end
        end)
        if ok then _G.__PNDM_UI_NEWOBJ = true else logError("NotifyOnNewObject failed: %s", tostring(e)) end
    end
    _G.__PNDM_UI_ONTITLE = function(obj) whenReady(obj, 0) end
end

function M.init(registry)
    Registry = registry
    local ok, e = pcall(function()
        installHooks()
        if Registry.onChange then
            local function refreshBuilt()
                if S and S.built then refresh() end
            end
            Registry.onChange(function()
                -- cheap when nothing visible changed; keeps the prebuilt (hidden) panel current too
                if S and S.built then
                    local pndm = rawget(_G, "PNDM")
                    if type(pndm) == "table" and type(pndm.setContext) == "function" then
                        refreshBuilt()
                    else
                        ExecuteInGameThread(refreshBuilt)
                    end
                end
            end)
        end
        if DEV then
            pcall(RegisterKeyBind, Key.F8, { ModifierKey.CONTROL }, function()
                ExecuteInGameThread(function()
                    if S and S.open then closePanel() else openPanel() end
                end)
            end)
            pcall(RegisterKeyBind, Key.F9, { ModifierKey.CONTROL }, function()
                ExecuteInGameThread(function()
                    local m = Registry.list()[1]
                    if m then applyEnabled(m, not m.enabled) end
                end)
            end)
        end
        -- Object notification can be missed while the boot map is being replaced.
        -- Keep a short delayed fallback lookup; stop once injection succeeds.
        -- Never treat a class default as a live title.
        local DISCOVERY_FALLBACK_MS = 100
        local DISCOVERY_ATTEMPTS = 600 -- 60 s, no fixed multi-second gaps
        local function discoverTitle(remaining)
            if S and valid(S.title) and valid(S.modsBtn) and seenTitles[titleKey(S.title)] then return end
            local function candidate(t)
                if not valid(t) then return false end
                local okName, name = pcall(function() return t:GetName() end)
                return okName and name ~= "Default__WB_Title_C"
            end
            local pick
            if FindAllOf then
                local listed, titles = pcall(FindAllOf, "WB_Title_C")
                for _, t in ipairs(listed and titles or {}) do
                    if candidate(t) then pick = t; break end
                end
            end
            if not pick and FindFirstOf then
                local found, t = pcall(FindFirstOf, "WB_Title_C")
                if found and candidate(t) then pick = t end
            end
            if pick then
                if remaining < DISCOVERY_ATTEMPTS then log("found title during delayed lookup") end
                whenReady(pick, 0)
                return
            end
            if remaining > 0 then
                ExecuteWithDelay(DISCOVERY_FALLBACK_MS, function()
                    ExecuteInGameThread(function() discoverTitle(remaining - 1) end)
                end)
            end
        end
        ExecuteInGameThread(function() discoverTitle(DISCOVERY_ATTEMPTS) end)
    end)
    if not ok then
        logError("init failed: %s", tostring(e))
    else
        log("initialised (click hook %s, widget notify %s)",
            _G.__PNDM_UI_CLICKHOOK and "on" or "OFF", _G.__PNDM_UI_NEWOBJ and "on" or "OFF")
    end
end

return M
