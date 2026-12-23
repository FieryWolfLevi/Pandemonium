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
-- A new title after leaving a run can reuse a previous widget's object path.
-- Match the registry's name + address identity when deduplicating notifications.
local function titleKey(title)
    local ok, address = pcall(function() return title:GetAddress() end)
    return title:GetFullName() .. "@" .. tostring(ok and address or "?")
end
local curOwner = nil     -- owner key of the build in progress ("row:<id>" / "detail"), for handler bookkeeping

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
        if opts.handler then static[nb:GetFullName()] = opts.handler end
        S.staticBtns[#S.staticBtns + 1] = entry
    else
        if opts.handler then dyn[nb:GetFullName()] = { fn = opts.handler, owner = curOwner } end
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

local function fmtNum(v)
    if type(v) ~= "number" then return tostring(v) end
    return string.format("%.6g", v)
end

local function applyEnabled(m, b)
    local ok, r = pcall(Registry.setEnabled, m.id, b)
    if not ok then log("setEnabled failed: %s", tostring(r)) end
    refresh()
end

local function applySetting(m, key, val)
    local ok, a, b = pcall(Registry.setSetting, m.id, key, val)
    if not ok or a == false then log("setSetting %s.%s failed: %s", m.id, key, tostring(ok and b or a)) end
    refresh()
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
        local capturing = capture and capture.mod == m and capture.key == s.key
        control = makeBtn(capturing and "Press a key..." or tostring(cur), 230, 52, { handler = function()
            ensureKeyCaptureBinds()
            capture = { mod = m, key = s.key }
            _G.__PNDM_UI_CAPTURE = capture
            setMenuInput(false)
            refresh()
        end })
    elseif t == "string" then
        local editing = textEdit and textEdit.mod == m and textEdit.key == s.key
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
    local p = { tostring(m.id), tostring(m.name), tostring(m.version), tostring(m.author), tostring(m.state),
        tostring(m.enabled), tostring(m.error), tostring(m.api), tostring(m.gameTested), tostring(m.description),
        tostring(m.hasLua), tostring(m.hasPaks), tostring(m.compat) }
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
-- only collapses/shows them, so the right-hand pane changes instantly.
local function buildDetail(m)
    if not m then return end
    S.detailCache = S.detailCache or {}
    S.detailSigs = S.detailSigs or {}
    local owner = "detail:" .. tostring(m.id)
    dropOwner(owner)
    curOwner = owner
    local box = S.detailCache[m.id]
    if box and valid(box) then
        box:ClearChildren()
    else
        box = mk("VerticalBox", S.tree)
        box:SetVisibility(VIS_COLLAPSED)
        S.detail:AddChildToVerticalBox(box)
        S.detailCache[m.id] = box
    end
    S.detailSigs[m.id] = detailSig(m)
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
    for _, w in ipairs(m.warnings or {}) do
        addV(box, makeText("! " .. tostring(w), 19, AMBER, { wrap = true }), 4)
    end
    local desc = (m.description and m.description ~= "") and m.description or "(No description.)"
    addV(box, makeText(desc, 23, LIGHT, { wrap = true }), 16)

    addV(box, bar("Enabled", toggleBtn(m.enabled == true, function() applyEnabled(m, not m.enabled) end)), 16)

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

-- Show the detail box of `id` (collapsing the others). Returns true when it had to be built first.
local function showDetail(id)
    local m = id and Registry.get(id)
    if not m then return false end
    local built = false
    if not (S.detailCache and S.detailCache[m.id] and valid(S.detailCache[m.id]))
        or S.detailSigs[m.id] ~= detailSig(m) then
        buildDetail(m)
        built = true
    end
    for mid, box in pairs(S.detailCache) do
        if valid(box) then box:SetVisibility(mid == m.id and VIS_VISIBLE or VIS_COLLAPSED) end
    end
    if S.shownDetail ~= m.id then
        S.shownDetail = m.id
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
    local sel = (m.id == S.selected)
    local hb = mk("HorizontalBox", S.tree)

    local ov = mk("Overlay", S.tree)
    local btn = makeBtn("", 470, 112, { pink = sel, handler = function()
        if S.selected == m.id then return end
        S.selected = m.id
        refresh()
    end })
    ov:AddChildToOverlay(btn)
    local content = mk("HorizontalBox", S.tree)
    content:SetVisibility(VIS_HITINVIS)
    addH(content, makeIcon(m, 58), 16)
    local tv = mk("VerticalBox", S.tree)
    local title = tostring(m.name or m.id)
    if m.state == "error" then title = title .. "  (!)" end
    addV(tv, makeText(title, 24, WHITE), 0)
    local meta = "v" .. tostring(m.version or "?")
    if m.author and m.author ~= "" then meta = meta .. "  -  " .. tostring(m.author) end
    addV(tv, makeText(meta, 16, sel and WHITE or LIGHT), 0)
    addH(content, tv, 0, true)
    if m.state ~= "error" and m.compat == "warn" then addH(content, makeText("!", 32, AMBER), 6) end
    local cs = ov:AddChildToOverlay(content)
    cs:SetPadding(margin(44, 17, 18, 29))
    cs:SetHorizontalAlignment(HA_FILL)
    cs:SetVerticalAlignment(VA_CENTER)
    addH(hb, ov, 8, true)

    local on = m.enabled == true
    local tog = m.state == "pending_restart" and (on and "ON*" or "OFF*") or (on and "ON" or "OFF")
    addH(hb, makeBtn(tog, 104, 112, { pink = on, handler = function() applyEnabled(m, not m.enabled) end }), 0)
    return hb
end

local function rowSig(m)
    return table.concat({ tostring(m.id), tostring(m.name), tostring(m.version), tostring(m.author),
        tostring(m.state), tostring(m.enabled), tostring(m.compat), tostring(m.id == S.selected) }, "\1")
end

-- (Re)build the content of one mod's row.  The row's SizeBox wrapper stays in the list, so only this row changes.
local function fillRow(m)
    local wrap = S.rows[m.id]
    if not wrap then return end
    local owner = "row:" .. tostring(m.id)
    dropOwner(owner)
    curOwner = owner
    local ok, e = pcall(function() wrap:SetContent(modRow(m)) end)
    curOwner = nil
    if not ok then logError("row %s failed: %s", tostring(m.id), tostring(e)) end
    S.rowSig[m.id] = rowSig(m)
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
        addV(box, makeText("No mods installed.", 26, GREY), 8)
        addV(box, makeText("Put mod folders into the Mods folder next to the game.", 20, GREY, { wrap = true }), 0)
        curOwner = nil
        return
    end
    for _, m in ipairs(mods) do
        local wrap = mk("SizeBox", S.tree)
        S.rows[m.id] = wrap
        addV(box, wrap, 10)
    end
end

local function updateFooter()
    local need = false
    pcall(function() need = Registry.restartRequired() == true end)
    local n = #(Registry.list() or {})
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
        tostring(S.folderStatus and S.folderStatus.text or ""),
        tostring(noticeBanner and noticeBanner.text or ""),
        tostring(noticeBanner and noticeBanner.state or ""),
        tostring(showInstallBtn),
        tostring(btnVersion or ""),
    }, "\1")
    if sig == S.footerSig then return end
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
    setText(S.count, string.format("%d mod%s   |   PandemoniumLoader v%s \194\183 API %s",
        n, n == 1 and "" or "s", loaderVersion(), apiVersion()))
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
        local mods = Registry.list() or {}
        local found, ids = false, {}
        for _, m in ipairs(mods) do
            ids[#ids + 1] = tostring(m.id)
            if m.id == S.selected then found = true end
        end
        if not found then S.selected = mods[1] and mods[1].id or nil end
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
                if S.rowSig[m.id] ~= rowSig(m) then
                    fillRow(m)
                    budget = budget - 1
                end
            end
            restoreScroll(S.listScroll, lo)
        end
        if all or o.detail then
            local sel = S.selected and Registry.get(S.selected)
            local sig = detailSig(sel)
            if sig ~= S.detailSig or (sel and S.shownDetail ~= sel.id) then
                local off = 0
                if S.detailSig ~= nil and S.shownDetail == (sel and sel.id) then
                    pcall(function() off = S.detailScroll:GetScrollOffset() end)
                end
                if sel then showDetail(sel.id) else buildDetail(nil) end
                S.detailSig = sig
                restoreScroll(S.detailScroll, off)
            end
        end
        if o.detailAhead then
            local m = nextUnbuiltDetail()
            if m then buildDetail(m); if S.shownDetail ~= m.id and S.detailCache[m.id] then S.detailCache[m.id]:SetVisibility(VIS_COLLAPSED) end end
        end
        if all or o.footer then updateFooter() end
        local fresh = S.fresh
        S.fresh = nil
        if S.open then resetButtons(fresh) end
    end)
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
                step()
            else
                state.built = true
                log("panel prebuilt")
            end
        end)
    end
    step()
end

-- The title screen has to be quiet before the prebuild creates a single widget: the prebuild starts at least
-- PREBUILD_IDLE_MS after the Mods button injection, on a later game-thread tick than the title's own construction
-- (ExecuteWithDelay, then ExecuteInGameThread), and only once the title's root child count stopped changing.
local PREBUILD_IDLE_MS = 3000
local PREBUILD_RECHECK_MS = 500
local PREBUILD_MAX_RECHECKS = 20

local function schedulePrebuild(state)
    local function rootChildren()
        local ok, n = pcall(function() return state.root:GetChildrenCount() end)
        return ok and n or nil
    end
    local last = rootChildren()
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
            if now ~= last and rechecks < PREBUILD_MAX_RECHECKS then
                rechecks = rechecks + 1
                last = now
                ExecuteWithDelay(PREBUILD_RECHECK_MS, check)
                return
            end
            state.prebuildStarted = true
            log("title screen idle; starting the panel prebuild")
            prebuild(state)
        end)
    end
    ExecuteWithDelay(PREBUILD_IDLE_MS, check)
end

---------------------------------------------------------------------------------------------------
-- string edit polling (only while the panel is open)
---------------------------------------------------------------------------------------------------
local function commitEdits()
    if not S then return end
    for _, ed in ipairs(S.edits or {}) do
        if valid(ed.box) then
            local ok, cur = pcall(function() return ed.box:GetText():ToString() end)
            if ok and cur ~= ed.last then
                ed.last = cur
                pcall(Registry.setSetting, ed.mod.id, ed.key, cur)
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
local function setTitleEnabled(en)
    if not S then return end
    for _, w in ipairs(S.disableList or {}) do
        if valid(w) then pcall(function() w:SetIsEnabled(en) end) end
    end
end

openPanel = function()
    if not S or not valid(S.panel) or S.open then return end
    -- An early click must not synchronously build every row and import every icon.
    S.folderStatus = nil
    S.installError = nil
    S.footerSig = nil
    local started = os.clock()
    if S.built then
        refresh()
    else
        refresh({ footer = true })
        if not S.prebuildStarted then
            S.prebuildStarted = true
            prebuild(S)
        end
    end
    local refreshed = os.clock()
    S.open = true
    S.panel:SetVisibility(VIS_SELFHITINVIS)
    setTitleEnabled(false)
    startPolling()
    resetButtons(allButtons())
    playWelcome()
    log("panel opened (prebuilt=%s, refresh=%.1f ms, show and welcome=%.1f ms)",
        tostring(S.built == true), (refreshed - started) * 1000, (os.clock() - refreshed) * 1000)
end

closePanel = function()
    if not S or not valid(S.panel) then return end
    commitEdits()
    textEdit = nil
    _G.__PNDM_UI_TEXT = nil
    capture = nil
    _G.__PNDM_UI_CAPTURE = nil
    S.open = false
    stopWelcome()
    subToken = subToken + 1
    if valid(S.sub) then setSubtitle(" ") end
    pollToken = pollToken + 1
    setMenuInput(true)
    S.panel:SetVisibility(VIS_COLLAPSED)
    setTitleEnabled(true)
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
local function startMirror(ref, mine)
    mirrorToken = mirrorToken + 1
    local token = mirrorToken
    local lastO, lastV, lastX
    local function step()
        if token ~= mirrorToken or not S then return true end
        if not valid(S.title) or not valid(ref) or not valid(mine) then return true end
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
        local okV, v = pcall(function() return ref:GetVisibility() end)
        if okO and type(o) == "number" and o ~= lastO then
            lastO = o
            pcall(function() mine:SetRenderOpacity(o) end)
        end
        if okV and v ~= lastV then
            lastV = v
            pcall(function() mine:SetVisibility(v) end)
        end
        -- keep clicks off while mostly transparent
        if okO and type(o) == "number" and o < 0.3 and lastV == VIS_SELFHITINVIS then
            pcall(function() mine:SetVisibility(VIS_HITINVIS) end)
            lastV = nil
        end
        return false
    end
    local loop = rawget(_G, "LoopAsync")
    if type(loop) == "function" then
        loop(60, step)
        return
    end
    local function tick()
        if token ~= mirrorToken then return end
        ExecuteInGameThread(step)
        ExecuteWithDelay(60, tick)
    end
    ExecuteWithDelay(60, tick)
end

local function inject(title)
    local tree = title.WidgetTree
    local root = tree and tree.RootWidget
    if not valid(root) then return false, "no root" end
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

    S = { title = title, tree = tree, root = root, tpl = tpl, edits = {}, open = false, menuInput = true,
          selected = nil, disableList = {}, mainStyle = title.Button_NewGame['Button Style'],
          btns = {}, staticBtns = {}, rows = {}, rowSig = {} }
    static = {}
    dyn = {}
    for _, nm in ipairs({ "VerticalBox_0", "VerticalBox_1", "Box_StreamGuide", "Button_DeleteSaveGame" }) do
        local w = childByName(root, nm)
        if w then S.disableList[#S.disableList + 1] = w end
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
    static[modsBtn:GetFullName()] = function() openPanel() end
    if valid(vb) then startMirror(vb, box) end

    -- panel (child of the title's Root canvas, above everything)
    local panel = mk("CanvasPanel", tree, "PNDM_Panel")
    local pslot = root:AddChildToCanvas(panel)
    pslot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
    pslot:SetOffsets(margin(0, 0, 0, 0))
    pslot:SetZOrder(100)
    panel:SetVisibility(VIS_COLLAPSED)
    S.panel = panel

    -- Same backdrop as the Settings screen: blurred title behind the game's own DialogueBox_sub texture.
    pcall(function()
        local blur = mk("BackgroundBlur", tree)
        blur:SetBlurStrength(10)
        canvasFill(panel, blur)
    end)
    local bg = mk("Image", tree)
    bg:SetColorAndOpacity({ R = 0.03, G = 0.015, B = 0.04, A = 1 }) -- stand-in until the texture is applied
    canvasFill(panel, bg)
    S.bg = bg
    applyBackground(S) -- already loaded by the title/settings, so this is instant; retried at prebuild

    -- content area, laid out inside the frame's opening
    local content = mk("VerticalBox", tree)
    local cs = panel:AddChildToCanvas(content)
    cs:SetAnchors({ Minimum = { X = 0.085, Y = 0.15 }, Maximum = { X = 0.915, Y = 0.86 } })
    cs:SetOffsets(margin(0, 0, 0, 0))

    -- like Settings: the voice line's subtitle on top, then the tab, then the description
    S.sub = makeText(" ", 30, WHITE, { center = true, typeface = "Main", shadow = false })
    S.subGhost = makeText(" ", 30, PINK, { center = true, typeface = "Main", shadow = false })
    pcall(function() S.subGhost:SetOpacity(0.45) end)
    local subStack = mk("Overlay", tree)
    local gs = subStack:AddChildToOverlay(S.subGhost)
    pcall(function() gs:SetPadding(margin(3, 3, 0, 0)); gs:SetHorizontalAlignment(HA_CENTER); gs:SetVerticalAlignment(VA_CENTER) end)
    local fs = subStack:AddChildToOverlay(S.sub)
    pcall(function() fs:SetHorizontalAlignment(HA_CENTER); fs:SetVerticalAlignment(VA_CENTER) end)
    local subBox = mk("Border", tree)
    pcall(function() subBox:SetBrushColor({ R = 0, G = 0, B = 0, A = 0 }) end)
    pcall(function() subBox:SetHorizontalAlignment(HA_CENTER); subBox:SetVerticalAlignment(VA_CENTER) end)
    subBox:SetContent(subStack)
    addV(content, sized(subBox, nil, 96), 4, false, HA_CENTER)
    addV(content, makeBtn("Installed Mods", 530, 70, { pink = true, static = true }), 14, false, HA_CENTER)

    local actionHeading = makeText("MOD OPTIONS", 22, PINK, { center = true })
    addV(content, actionHeading, 4, false, HA_CENTER)
    S.titleActionBox = mk("HorizontalBox", tree)
    S.titleEntries = {}
    addV(content, S.titleActionBox, 8, false, HA_CENTER)

    local cols = mk("HorizontalBox", tree)
    addV(content, cols, 12, true)

    S.listScroll = mk("ScrollBox", tree)
    S.list = mk("VerticalBox", tree)
    S.listScroll:AddChild(S.list)
    addH(cols, sized(S.listScroll, 640, nil), 26, false, VA_FILL)

    local right = mk("Border", tree)
    right:SetBrushColor({ R = 0, G = 0, B = 0, A = 0.4 })
    right:SetPadding(margin(22, 18, 22, 18))
    S.detailScroll = mk("ScrollBox", tree)
    S.detail = mk("VerticalBox", tree)
    S.detailScroll:AddChild(S.detail)
    right:SetContent(S.detailScroll)
    addH(cols, right, 0, true, VA_FILL)

    local foot = mk("HorizontalBox", tree)
    addV(content, foot, 0)
    local fl = mk("VerticalBox", tree)
    S.notice = makeText("Restart the game to apply changes", 20, AMBER, { wrap = true })
    S.count = makeText("", 20, GREY)
    S.updateNotice = makeText("", 18, AMBER, { wrap = true })
    S.updateNotice:SetVisibility(VIS_COLLAPSED)
    addV(fl, S.notice, 2)
    addV(fl, S.count, 2)
    addV(fl, S.updateNotice, 0)
    addH(foot, fl, 20, true)
    local installBtn = makeBtn("Install update", 240, 62, {
        pink = true, keepText = true, hoverLook = true, static = true, handler = installUpdate,
    })
    pcall(function() installBtn:SetIsEnabled(false) end)
    installBtn:SetVisibility(VIS_COLLAPSED)
    addH(foot, installBtn, 12)
    S.installUpdateBtn = installBtn
    local openFolder = makeBtn("Open Mods folder", 320, 62, {
        keepText = true, hoverLook = true, static = true, handler = openModsFolder,
    })
    addH(foot, openFolder, 12)
    S.openFolderBtn = openFolder
    local back = makeBtn("Back", 260, 62, { keepText = true, hoverLook = true, static = true, handler = function() closePanel() end })
    addH(foot, back)
    S.back = back

    -- the game's own ornate frame with the heading plaque, drawn above the content like in Settings
    local okF, eF = pcall(function()
        local f = WBL:Create(title, frame:GetClass(), nil)
        f:SetHeading(FText("MODS"), FText(""))
        canvasFill(panel, f)
        S.frame = f
    end)
    if not okF then log("frame create failed: %s", tostring(eF)) end

    -- holds loaded icon textures so they stay referenced
    S.texHolder = mk("VerticalBox", tree)
    S.texHolder:SetVisibility(VIS_COLLAPSED)
    panel:AddChildToCanvas(S.texHolder)

    log("injected Mods button + panel (btn pos %.1f,%.1f rowY %.0f scale %.2f)", posX, posY, rowY, scale.X)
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
    local okAdapter, adapter = pcall(require, "api.ui_widgets")
    if okAdapter and type(adapter.setTitleAdapter) == "function" then
        adapter.setTitleAdapter({ replace = addTitleEntry, widget = title })
    end
    schedulePrebuild(S)
    local ok2, e2 = pcall(Registry.fireTitleScreen, title)
    if not ok2 then logError("fireTitleScreen failed: %s", tostring(e2)) end
end

-- the widget tree of a new WB_Title_C is built after NotifyOnNewObject fires: retry until it is ready
local function whenReady(title, attempts)
    attempts = attempts or 0
    if attempts > 80 then logError("gave up waiting for the title widget tree") return end
    if attempts == 0 then log("title screen seen, waiting for its widget tree") end
    -- Class defaults share WB_Title_C's class name but own the template
    -- WidgetTree, which is never populated as a live title screen.
    local okName, widgetName = pcall(function() return title:GetName() end)
    if okName and widgetName == "Default__WB_Title_C" then return end
    ExecuteWithDelay(400, function()
        ExecuteInGameThread(function()
            if not valid(title) then return end
            if seenTitles[titleKey(title)] then return end
            local ready = false
            pcall(function()
                local r = title.WidgetTree and title.WidgetTree.RootWidget
                ready = valid(r) and r:GetChildrenCount() > 5 and valid(title.Button_Issue)
            end)
            if ready then
                handleTitle(title)
            else
                whenReady(title, attempts + 1)
            end
        end)
    end)
end

---------------------------------------------------------------------------------------------------
-- hooks
---------------------------------------------------------------------------------------------------
_G.__PNDM_UI_DISPATCH = function(name)
    local e = dyn[name]
    local f = static[name] or (e and e.fn)
    if f then
        -- run on the next game-thread tick: never inside the delegate that is currently being broadcast,
        -- and without any fixed delay
        ExecuteInGameThread(function()
            local ok, err = pcall(f)
            if not ok then logError("click handler error: %s", tostring(err)) end
        end)
    end
end

local function installHooks()
    if not _G.__PNDM_UI_CLICKHOOK then
        local ok, e = pcall(RegisterHook, "/Script/UINavigation.UINavComponent:OnButtonClicked", function(self)
            local okc, name = pcall(function() return self:get():GetFullName() end)
            if okc and _G.__PNDM_UI_DISPATCH then _G.__PNDM_UI_DISPATCH(name) end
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
        if S and S.open then closePanel() end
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
        -- Stop polling once injection succeeds. Never treat a class default as a live title.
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
                if remaining < 60 then log("found title during delayed lookup") end
                whenReady(pick, 0)
                return
            end
            if remaining > 0 then
                ExecuteWithDelay(2000, function()
                    ExecuteInGameThread(function() discoverTitle(remaining - 1) end)
                end)
            end
        end
        ExecuteInGameThread(function() discoverTitle(60) end)
    end)
    if not ok then
        logError("init failed: %s", tostring(e))
    else
        log("initialised (click hook %s, widget notify %s)",
            _G.__PNDM_UI_CLICKHOOK and "on" or "OFF", _G.__PNDM_UI_NEWOBJ and "on" or "OFF")
    end
end

return M
