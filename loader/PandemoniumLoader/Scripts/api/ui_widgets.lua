local ownership = require("core.ownership")
local inputOwnership = require("core.input_ownership")
local json = require("core.json")
local settingsMod = require("core.settings")
-- Public PandemoniumAPI -- semver + deprecation policy apply.
-- api.ui_widgets: simple UMG panels, subtitles and modal messages for mods (Mod.ui.panel/subtitle/message).
--
-- The widgets are built from the engine's own UMG classes through reflection, inside a standalone
-- UserWidget added to the viewport (the same pattern as api/ui_toast.lua). Buttons are the game's native
-- navigation buttons (WB_UINavButton_Text_C), because UMG Button.OnClicked delegates cannot be bound from
-- Lua yet. Clicks are observed with one RegisterHook on UINavComponent:OnButtonClicked (the mechanism the
-- loader's own Mods menu uses) and dispatched by the button's full object name. Handlers run on a later
-- tick so a callback may freely add/remove widgets.
--
-- Everything here is fail-soft: if a class/asset is missing or the engine refuses a call, the error is
-- logged once through the mod's logger and the API keeps returning valid (but inert) panel objects.
local log = require("core.log")

local M = {}
-- The title menu installs this narrow adapter when a title widget is ready. Keeping it
-- optional lets Mod.ui.title registration remain safe when the optional UI module is absent.
local titleAdapter = nil
local titleRegistrations = {}
local titleCustomizations = {}
local currentTitleWidget = nil

local function recordAlive(record)
    if record.alive ~= nil then
        if type(record.alive) == "function" then
            local ok, value = pcall(record.alive)
            return ok and value == true
        end
        return record.alive == true
    end
    return ownership.alive(record.mod)
end

local function activeTitleEntries()
    local entries = {}
    for _, record in ipairs(titleRegistrations) do
        if record.active and recordAlive(record) then entries[#entries + 1] = record.entry end
    end
    local position = {}
    for i, entry in ipairs(entries) do position[entry] = i end
    table.sort(entries, function(x, y)
        if x.order ~= y.order then return x.order < y.order end
        return position[x] < position[y]
    end)
    return entries
end

local function refreshTitleAdapter()
    if not titleAdapter or type(titleAdapter.replace) ~= "function" then return true end
    return ownership.run(function() return titleAdapter.replace(activeTitleEntries()) end)
end

local function removeTitleRecord(record)
    for i = #titleRegistrations, 1, -1 do
        if titleRegistrations[i] == record then table.remove(titleRegistrations, i) end
    end
end

local function applyTitleCustomizations(widget)
    if widget == nil then return end
    for _, rec in ipairs(titleCustomizations) do
        if rec.active and recordAlive(rec) and type(rec.apply) == "function" then
            pcall(rec.apply, widget)
        end
    end
end

function M.setTitleAdapter(adapter)
    titleAdapter = type(adapter) == "table" and adapter or nil
    if adapter == nil then
        currentTitleWidget = nil
    elseif type(adapter) == "table" and adapter.widget ~= nil then
        currentTitleWidget = adapter.widget
        applyTitleCustomizations(currentTitleWidget)
    end
    refreshTitleAdapter()
end

function M.getTitleWidget()
    if currentTitleWidget ~= nil then
        local ok, v = pcall(function() return currentTitleWidget:IsValid() end)
        if ok and v == true then return currentTitleWidget end
    end
    local f = rawget(_G, "FindFirstOf")
    if type(f) == "function" then
        local ok, w = pcall(f, "WB_Title_C")
        if ok and w ~= nil then
            local okV, v = pcall(function() return w:IsValid() end)
            local okN, n = pcall(function() return w:GetName() end)
            if okV and v == true and (not okN or n ~= "Default__WB_Title_C") then
                currentTitleWidget = w
                return w
            end
        end
    end
    return nil
end

function M.normalizeTitleEntry(kind, opts)
    if kind ~= "button" and kind ~= "screen" then return nil, "unsupported title entry" end
    if type(opts) ~= "table" then return nil, "options must be a table" end
    if kind == "button" and type(opts.onClick) ~= "function" then return nil, "onClick must be a function" end
    if kind == "screen" and type(opts.build) ~= "function" then return nil, "build must be a function" end
    local textKey = opts.text or opts.title
    if type(textKey) ~= "string" or textKey == "" then return nil, "text/title must be a non-empty string or localization key" end
    local order = tonumber(opts.order) or 0
    if order ~= order or order == math.huge or order == -math.huge then order = 0 end
    return { kind = kind, text = tostring(textKey), title = tostring(textKey), order = order,
        onClick = opts.onClick, build = opts.build }
end

-- Engine assumptions. The UMG namespace and WidgetBlueprintLibrary path are exercised by api/ui_toast.lua
-- and ui/title_menu.lua; the navigation button asset is the one the loader's Mods menu uses. Input-mode and
-- pause helpers below are best effort (see the report for live probes).
local PATHS = {
    umg = "/Script/UMG.",
    userWidget = "/Script/UMG.UserWidget",
    widgetTree = "/Script/UMG.WidgetTree",
    widgetBlueprintLibrary = "/Script/UMG.Default__WidgetBlueprintLibrary",
    gameplayStatics = "/Script/Engine.Default__GameplayStatics", -- untested
    navButtonAsset = "/Game/Bacchus/Art/UI/UINav/WB_UINavButton_Text",
    navButtonClass = "/Game/Bacchus/Art/UI/UINav/WB_UINavButton_Text.WB_UINavButton_Text_C",
    navClickHook = "/Script/UINavigation.UINavComponent:OnButtonClicked",
}

-- ESlateVisibility
local VIS_VISIBLE, VIS_COLLAPSED, VIS_HITINVIS, VIS_SELFHITINVIS = 0, 1, 3, 4
-- EHorizontalAlignment / EVerticalAlignment
local HA_FILL, HA_CENTER = 0, 2
local VA_FILL, VA_CENTER, VA_BOTTOM = 0, 2, 3

local WHITE = { R = 1, G = 1, B = 1, A = 1 }
local LIGHT = { R = 0.86, G = 0.86, B = 0.9, A = 1 }
local GREY = { R = 0.66, G = 0.66, B = 0.7, A = 1 }
local PINK = { R = 1, G = 0.55, B = 0.8, A = 1 }

local DEFAULTS = { x = 80, y = 100, width = 460, height = 360 }
-- Panel padding is in Slate units (natively scaled by the viewport DPI).
local PANEL_PADDING = { Left = 18, Top = 14, Right = 18, Bottom = 14 }
local MIN_CONTENT_WIDTH, MIN_CONTENT_HEIGHT = 40, 16
-- A separate outside title row (28 pt text plus the 6-unit gap) is reserved in
-- Slate units so outer frames can keep the framed content dimensions.
local TITLE_OUTSIDE_ALLOWANCE = 40
local FRAME_DEFAULTS = {
    width = 2, maxWidth = 64,
    padding = 0, maxPadding = 64,
    color = { R = 0.66, G = 0.66, B = 0.72, A = 1 },
}
local FRAME_OPTION_KEYS = { color = true, width = true, placement = true, padding = true, asset = true }
local TITLE_PLACEMENTS = { inside = true, outside = true }
local TITLE_ALIGNS = { left = true, center = true, right = true }

local CLASS = {}
local HOST_NO = 0

local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function findObject(path)
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) ~= "function" or type(path) ~= "string" then return nil end
    local ok, obj = pcall(sf, path)
    if ok and valid(obj) then return obj end
    return nil
end

local function findClass(name)
    local c = CLASS[name]
    if valid(c) then return c end
    c = findObject(PATHS.umg .. name)
    if valid(c) then CLASS[name] = c end
    return c
end

local function firstOf(className)
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, o = pcall(f, className)
    if ok and valid(o) then return o end
    return nil
end

local function finite(v, fallback)
    v = tonumber(v)
    if v == nil or v ~= v or v == math.huge or v == -math.huge then return fallback end
    return v
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function copyColor(c)
    if type(c) ~= "table" then return nil end
    return { R = c.R, G = c.G, B = c.B, A = c.A }
end

local function srgbToLinear(byte)
    local c = byte / 255
    if c <= 0.04045 then return c / 12.92 end
    return ((c + 0.055) / 1.055) ^ 2.4
end

local function srgbUnitToLinear(c)
    c = clamp(c, 0, 1)
    if c <= 0.04045 then return c / 12.92 end
    return ((c + 0.055) / 1.055) ^ 2.4
end

local function linearToSrgbUnit(c)
    c = clamp(c, 0, 1)
    if c <= 0.0031308 then return c * 12.92 end
    return 1.055 * (c ^ (1 / 2.4)) - 0.055
end

local function colorLuminance(color)
    return 0.2126 * color.R + 0.7152 * color.G + 0.0722 * color.B
end

local function colorContrast(a, b)
    local la, lb = colorLuminance(a), colorLuminance(b)
    local hi, lo = math.max(la, lb), math.min(la, lb)
    return (hi + 0.05) / (lo + 0.05)
end

local function srgbColorDistance(a, b)
    local ar, ag, ab = linearToSrgbUnit(a.R), linearToSrgbUnit(a.G), linearToSrgbUnit(a.B)
    local br, bg, bb = linearToSrgbUnit(b.R), linearToSrgbUnit(b.G), linearToSrgbUnit(b.B)
    return math.max(math.abs(ar - br), math.abs(ag - bg), math.abs(ab - bb))
end

-- Blends a button background towards white (lighter=true) or black in display sRGB,
-- preserving alpha exactly (including explicit alpha zero). LinearColor channels are
-- converted to sRGB for the blend and back to linear afterwards.
local function shadeButtonColor(color, amount, lighter)
    local target = lighter and 1 or 0
    local r = linearToSrgbUnit(color.R)
    local g = linearToSrgbUnit(color.G)
    local b = linearToSrgbUnit(color.B)
    r = r + (target - r) * amount
    g = g + (target - g) * amount
    b = b + (target - b) * amount
    return { R = srgbUnitToLinear(r), G = srgbUnitToLinear(g), B = srgbUnitToLinear(b), A = color.A }
end

-- Derives visibly distinct hover/pressed backgrounds from the requested normal colour.
-- Both directions are scored: prefer candidates that keep readable contrast with the text
-- and have an obvious display-space difference; near-black/near-white backgrounds use the
-- available direction rather than producing an invisible 1-2% shift.
local function buttonStateColors(background, textColor)
    textColor = textColor or WHITE
    local function pick(amount)
        local candidates = {}
        local function consider(c)
            local distance = srgbColorDistance(background, c)
            if distance < 0.001 then return end
            local contrast = colorContrast(c, textColor)
            candidates[#candidates + 1] = {
                color = c,
                distance = distance,
                distinct = distance >= 0.08,
                readable = contrast >= 3.0,
                contrast = contrast,
            }
        end
        consider(shadeButtonColor(background, amount, false))
        consider(shadeButtonColor(background, amount, true))
        table.sort(candidates, function(a, b)
            if a.distinct ~= b.distinct then return a.distinct end
            if a.readable ~= b.readable then return a.readable end
            if math.abs(a.contrast - b.contrast) > 1e-6 then return a.contrast > b.contrast end
            return a.distance > b.distance
        end)
        local best = candidates[1]
        if best then return best.color end
        return { R = background.R, G = background.G, B = background.B, A = background.A }
    end
    return pick(0.16), pick(0.28)
end

local function margin(l, t, r, b)
    return { Left = l or 0, Top = t or 0, Right = r or 0, Bottom = b or 0 }
end

local function setText(tb, s)
    local ok = pcall(function() tb:SetText(FText(tostring(s or ""))) end)
    return ok
end

local function fmtNumber(v)
    if type(v) ~= "number" then return tostring(v) end
    return (string.format("%.6g", v))
end

---------------------------------------------------------------------------------------------------
-- pure state helpers (unit tested without the engine)
---------------------------------------------------------------------------------------------------

local function finiteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

---Parses an optional panel button colour. Accepts strict "#RRGGBB"/"#RRGGBBAA" (case-insensitive
---sRGB hex; alpha defaults to 1 and is not gamma-converted) or a fresh table { R, G, B, A } with
---uppercase finite LinearColor channels in [0,1] (A is optional and defaults to 1). Returns a
---fresh table, or nil and a reason string.
function M.parseColor(value)
    if type(value) == "string" then
        local n = #value
        if n ~= 7 and n ~= 9 then return nil, "expected #RRGGBB or #RRGGBBAA" end
        if value:sub(1, 1) ~= "#" or not value:sub(2):match("^[0-9a-fA-F]+$") then
            return nil, "expected #RRGGBB or #RRGGBBAA with hex digits"
        end
        -- Hex is display sRGB (like CSS/web colours), converted to Slate LinearColor channels.
        local r = srgbToLinear(tonumber(value:sub(2, 3), 16))
        local g = srgbToLinear(tonumber(value:sub(4, 5), 16))
        local b = srgbToLinear(tonumber(value:sub(6, 7), 16))
        local a = 1
        if n == 9 then a = tonumber(value:sub(8, 9), 16) / 255 end
        return { R = r, G = g, B = b, A = a }
    elseif type(value) == "table" then
        local allowed = { R = true, G = true, B = true, A = true }
        for k, v in pairs(value) do
            if type(k) ~= "string" or not allowed[k] then
                return nil, "keys must be uppercase R, G, B and optional A"
            end
            if not finiteNumber(v) then return nil, "channel " .. k .. " must be a finite number" end
            if v < 0 or v > 1 then return nil, "channel " .. k .. " must be in [0, 1]" end
        end
        if type(value.R) ~= "number" or type(value.G) ~= "number" or type(value.B) ~= "number" then
            return nil, "R, G and B are required"
        end
        local a = value.A
        if a == nil then a = 1 end
        return { R = value.R, G = value.G, B = value.B, A = a }
    end
    return nil, "expected a colour string or table"
end

local PANEL_OPTION_KEYS = {
    title = true, x = true, y = true, width = true, height = true, hidden = true,
    visible = true, pause = true, input = true, z = true,
    buttonBackground = true, buttonColor = true, buttonTint = true, buttonHoverTint = true,
    background = true, frame = true, titleColor = true, titlePlacement = true,
    titleAlign = true, titlePadding = true,
}
local BUTTON_OPTION_KEYS = { background = true, color = true, tint = true, hoverTint = true }

local function warning(key, fmt, ...)
    return { key = key, fmt = fmt, args = { ... } }
end

local function copyMargin(m)
    m = type(m) == "table" and m or {}
    return { Left = tonumber(m.Left) or 0, Top = tonumber(m.Top) or 0,
        Right = tonumber(m.Right) or 0, Bottom = tonumber(m.Bottom) or 0 }
end

local function clampMargin(m, limit)
    return { Left = math.min(m.Left, limit), Top = math.min(m.Top, limit),
        Right = math.min(m.Right, limit), Bottom = math.min(m.Bottom, limit) }
end

local function parsePaddingOption(value, field, warnings)
    local fallback = { Left = 0, Top = 0, Right = 0, Bottom = 0 }
    local function bad(why)
        warnings[#warnings + 1] = warning(field,
            "Mod.ui.panel option '%s' is invalid (%s); using no extra padding", field, why)
        return fallback
    end
    if type(value) == "number" then
        if not finiteNumber(value) or value < 0 then
            return bad("expected a finite non-negative number")
        end
        local n = math.min(value, FRAME_DEFAULTS.maxPadding)
        return { Left = n, Top = n, Right = n, Bottom = n }
    elseif type(value) == "table" then
        local allowed = { Left = true, Top = true, Right = true, Bottom = true }
        for k, v in pairs(value) do
            if type(k) ~= "string" or not allowed[k] then
                return bad("keys must be Left, Top, Right and Bottom")
            end
            if not finiteNumber(v) or v < 0 then
                return bad("channels must be finite non-negative numbers")
            end
        end
        return clampMargin({ Left = value.Left or 0, Top = value.Top or 0,
            Right = value.Right or 0, Bottom = value.Bottom or 0 }, FRAME_DEFAULTS.maxPadding)
    end
    return bad("expected a number or { Left, Top, Right, Bottom }")
end

local function normalizeFrame(raw, o, warnings)
    if raw == nil or raw == false then return nil end
    if raw ~= true and type(raw) ~= "table" then
        warnings[#warnings + 1] = warning("panel_frame",
            "Mod.ui.panel option 'frame' must be true, false or a table; using no frame")
        return nil
    end
    local src = type(raw) == "table" and raw or {}
    local unknown = {}
    for name in pairs(src) do
        if not FRAME_OPTION_KEYS[name] then unknown[#unknown + 1] = tostring(name) end
    end
    table.sort(unknown)
    for _, name in ipairs(unknown) do
        warnings[#warnings + 1] = warning("panel_frame_option_" .. name,
            "Mod.ui.panel option 'frame.%s' is unknown; ignored", name)
    end

    local assetRaw = src.asset
    if assetRaw ~= nil and type(assetRaw) ~= "boolean" then
        warnings[#warnings + 1] = warning("panel_frame_asset",
            "Mod.ui.panel option 'frame.asset' is invalid (expected a boolean); using the default")
        assetRaw = nil
    end
    -- A bare `frame = true` (or an empty table) prefers the game's native frame
    -- asset, like the Mods menu. Naming a solid-border field selects the
    -- configurable Slate border unless `asset = true` is explicit. With
    -- `asset = true` the solid color/width/padding fields are accepted but
    -- ignored while the native frame is used; they apply only to the solid
    -- fallback when the native asset is unavailable or cannot be created.
    local solidField = src.color ~= nil or src.width ~= nil or src.padding ~= nil
    local useAsset
    if raw == true then useAsset = true
    elseif assetRaw ~= nil then useAsset = assetRaw
    else useAsset = not solidField end

    local color = copyColor(FRAME_DEFAULTS.color)
    if src.color ~= nil then
        local parsed, why = M.parseColor(src.color)
        if parsed then color = parsed
        else
            warnings[#warnings + 1] = warning("panel_frame_color",
                "Mod.ui.panel option 'frame.color' is invalid (%s); using the default frame colour", why)
        end
    end

    local width = FRAME_DEFAULTS.width
    local widthWarned = false
    if src.width ~= nil then
        local rawWidth = src.width
        if type(rawWidth) ~= "number" or not finiteNumber(rawWidth) then
            warnings[#warnings + 1] = warning("panel_frame_width",
                "Mod.ui.panel option 'frame.width' is invalid (expected a finite non-negative number); using %d",
                FRAME_DEFAULTS.width)
            widthWarned = true
        elseif rawWidth < 0 then
            warnings[#warnings + 1] = warning("panel_frame_width",
                "Mod.ui.panel option 'frame.width' must not be negative; using %d", FRAME_DEFAULTS.width)
            widthWarned = true
        elseif rawWidth > FRAME_DEFAULTS.maxWidth then
            warnings[#warnings + 1] = warning("panel_frame_width",
                "Mod.ui.panel option 'frame.width' is too large; clamped to %d Slate units",
                FRAME_DEFAULTS.maxWidth)
            width, widthWarned = FRAME_DEFAULTS.maxWidth, true
        else
            width = rawWidth
        end
    end

    local placement = "inner"
    if src.placement ~= nil then
        if src.placement == "inner" or src.placement == "outer" then
            placement = src.placement
        else
            warnings[#warnings + 1] = warning("panel_frame_placement",
                "Mod.ui.panel option 'frame.placement' must be 'inner' or 'outer'; using 'inner'")
        end
    end

    local padding = { Left = 0, Top = 0, Right = 0, Bottom = 0 }
    if src.padding ~= nil then
        padding = parsePaddingOption(src.padding, "panel_frame_padding", warnings)
    end

    if placement == "inner" then
        -- Keep the content area usable on narrow/small panels: the frame and
        -- its gap must leave at least the minimum content box on both axes.
        local availableW = o.width - PANEL_PADDING.Left - PANEL_PADDING.Right
            - padding.Left - padding.Right - MIN_CONTENT_WIDTH
        local titleAllowance = 0
        if o.title ~= nil and o.titlePlacement ~= "inside" then
            titleAllowance = TITLE_OUTSIDE_ALLOWANCE + o.titlePadding.Top + o.titlePadding.Bottom
        end
        local availableH = o.height - PANEL_PADDING.Top - PANEL_PADDING.Bottom
            - padding.Top - padding.Bottom - MIN_CONTENT_HEIGHT - titleAllowance
        local fit = math.floor(math.min(availableW, availableH) / 2)
        if fit < 0 then fit = 0 end
        if width > fit then
            if not widthWarned then
                warnings[#warnings + 1] = warning("panel_frame_width",
                    "Mod.ui.panel option 'frame.width' does not fit this panel; clamped to %d Slate units", fit)
            end
            width = fit
        end
    end
    return { enabled = true, asset = useAsset, color = color, width = width,
        placement = placement, padding = padding }
end

---Normalises panel options and collects pure warning descriptors for unknown/invalid fields.
function M.normalizeOptionsDetailed(opts)
    if type(opts) == "string" then opts = { title = opts } end
    if type(opts) ~= "table" then opts = {} end
    local warnings = {}
    local unknown = {}
    for name in pairs(opts) do
        if not PANEL_OPTION_KEYS[name] then unknown[#unknown + 1] = tostring(name) end
    end
    table.sort(unknown)
    for _, name in ipairs(unknown) do
        warnings[#warnings + 1] = warning("panel_option_" .. name,
            "Mod.ui.panel option '%s' is unknown; ignored", name)
    end
    local title = opts.title
    if title ~= nil then title = tostring(title); if title:match("^%s*$") then title = nil end end
    local o = {
        title = title,
        x = finite(opts.x, DEFAULTS.x),
        y = finite(opts.y, DEFAULTS.y),
        width = math.max(80, finite(opts.width, DEFAULTS.width)),
        height = math.max(48, finite(opts.height, DEFAULTS.height)),
        hidden = opts.hidden == true or opts.visible == false,
        pause = opts.pause == true,
        input = opts.input ~= false,
        z = finite(opts.z, 1000),
        titlePlacement = "outside",
        titleAlign = "left",
        titlePadding = { Left = 0, Top = 0, Right = 0, Bottom = 0 },
    }
    for _, field in ipairs({ "buttonBackground", "buttonColor", "buttonTint", "buttonHoverTint" }) do
        local raw = opts[field]
        if raw ~= nil then
            local color, why = M.parseColor(raw)
            if color then
                o[field] = color
            else
                warnings[#warnings + 1] = warning("panel_" .. field,
                    "Mod.ui.panel option '%s' is invalid (%s); using the native default", field, why)
            end
        end
    end
    if opts.background ~= nil then
        local color, why = M.parseColor(opts.background)
        if color then o.background = color
        else
            warnings[#warnings + 1] = warning("panel_background",
                "Mod.ui.panel option 'background' is invalid (%s); using the native panel backdrop", why)
        end
    end
    if opts.titleColor ~= nil then
        local color, why = M.parseColor(opts.titleColor)
        if color then o.titleColor = color
        else
            warnings[#warnings + 1] = warning("panel_titleColor",
                "Mod.ui.panel option 'titleColor' is invalid (%s); using the native title colour", why)
        end
    end
    if opts.titlePlacement ~= nil then
        if opts.titlePlacement == "inside" or opts.titlePlacement == "outside" then
            o.titlePlacement = opts.titlePlacement
        else
            warnings[#warnings + 1] = warning("panel_titlePlacement",
                "Mod.ui.panel option 'titlePlacement' must be 'inside' or 'outside'; using 'outside'")
        end
    end
    if opts.titleAlign ~= nil then
        if TITLE_ALIGNS[opts.titleAlign] then o.titleAlign = opts.titleAlign
        else
            warnings[#warnings + 1] = warning("panel_titleAlign",
                "Mod.ui.panel option 'titleAlign' must be 'left', 'center' or 'right'; using 'left'")
        end
    end
    if opts.titlePadding ~= nil then
        o.titlePadding = parsePaddingOption(opts.titlePadding, "panel_titlePadding", warnings)
    end
    o.frame = normalizeFrame(opts.frame, o, warnings)
    return o, warnings
end

---Normalises panel options. Returns a new table; never throws.
function M.normalizeOptions(opts)
    local o = M.normalizeOptionsDetailed(opts)
    return o
end

---Normalises per-button options. Returns a fresh style table and warning descriptors.
function M.normalizeButtonOptions(opts)
    local style, warnings = {}, {}
    if opts == nil then return style, warnings end
    if type(opts) ~= "table" then
        warnings[1] = warning("button_options",
            "Mod.ui.panel:button options must be a table; ignored")
        return style, warnings
    end
    local unknown = {}
    for name in pairs(opts) do
        if not BUTTON_OPTION_KEYS[name] then unknown[#unknown + 1] = tostring(name) end
    end
    table.sort(unknown)
    for _, name in ipairs(unknown) do
        warnings[#warnings + 1] = warning("button_option_" .. name,
            "Mod.ui.panel:button option '%s' is unknown; ignored", name)
    end
    for _, field in ipairs({ "background", "color", "tint", "hoverTint" }) do
        local raw = opts[field]
        if raw ~= nil then
            local color, why = M.parseColor(raw)
            if color then
                style[field] = color
            else
                warnings[#warnings + 1] = warning("button_" .. field,
                    "Mod.ui.panel:button option '%s' is invalid (%s); using the panel default", field, why)
            end
        end
    end
    return style, warnings
end

---Resolves a button style against panel defaults per field. Returns a fresh table.
function M.resolveButtonStyle(panelOpts, rowStyle)
    panelOpts = type(panelOpts) == "table" and panelOpts or {}
    rowStyle = type(rowStyle) == "table" and rowStyle or {}
    -- Row fill mode overrides the panel mode. A solid background wins a tie.
    local background, tint = rowStyle.background, rowStyle.tint
    if not background and not tint then
        background, tint = panelOpts.buttonBackground, panelOpts.buttonTint
    end
    if background then tint = nil end
    return { background = copyColor(background), tint = copyColor(tint),
        color = copyColor(rowStyle.color or panelOpts.buttonColor),
        hoverTint = copyColor(rowStyle.hoverTint or panelOpts.buttonHoverTint) }
end

---Creates the headless panel state used by the real panel object.
function M.newState(opts)
    local o = M.normalizeOptions(opts)
    return { opts = o, rows = {}, nextId = 1, visible = not o.hidden, destroyed = false }
end

local function addRow(st, row)
    if type(st) ~= "table" or st.destroyed then return nil end
    row.id = st.nextId
    st.nextId = st.nextId + 1
    st.rows[#st.rows + 1] = row
    return row
end

function M.addText(st, text)
    return addRow(st, { kind = "text", text = tostring(text or "") })
end

local function addButtonRow(st, label, fn, opts)
    if type(st) ~= "table" or st.destroyed then return nil, {} end
    local style, warnings = M.normalizeButtonOptions(opts)
    local row = addRow(st, { kind = "button", label = tostring(label or ""), fn = fn, style = style })
    return row, warnings
end

function M.addButton(st, label, fn, opts)
    local row = addButtonRow(st, label, fn, opts)
    return row
end

function M.addCheckbox(st, label, value, fn)
    return addRow(st, { kind = "checkbox", label = tostring(label or ""), value = value == true, fn = fn })
end

---A reasonable increment for a slider range (1, 2 or 5 times a power of ten).
function M.niceStep(min, max)
    local span = math.abs((tonumber(max) or 1) - (tonumber(min) or 0))
    if span <= 0 then return 0 end
    local raw = span / 20
    local mag = 10 ^ math.floor(math.log(raw, 10))
    local n = raw / mag
    local mult = 1
    if n >= 1.5 and n < 3 then mult = 2
    elseif n >= 3 and n < 7 then mult = 5
    elseif n >= 7 then mult = 10 end
    return mult * mag
end

function M.addSlider(st, label, min, max, value, fn, step)
    min = finite(min, 0)
    max = finite(max, min + 1)
    if max < min then min, max = max, min end
    if max == min then max = min + 1 end
    step = finite(step, M.niceStep(min, max))
    if step <= 0 then step = (max - min) / 20 end
    value = clamp(finite(value, min), min, max)
    return addRow(st, { kind = "slider", label = tostring(label or ""), min = min, max = max,
                        step = step, value = value, fn = fn })
end

local function rowById(st, id)
    for _, row in ipairs(st.rows or {}) do
        if row.id == id then return row end
    end
end

local function setCheckboxValue(st, id, value)
    local row = rowById(st, id)
    if not row or row.kind ~= "checkbox" then return nil end
    row.value = value == true
    return row.value
end

---Flips a checkbox row. Returns the new value, or nil when the row is gone/wrong kind.
function M.toggleCheckbox(st, id)
    local row = rowById(st, id)
    if not row or row.kind ~= "checkbox" then return nil end
    return setCheckboxValue(st, id, not row.value)
end

---Sets a slider row, clamped to its range. Returns the stored value or nil.
function M.setSlider(st, id, value)
    local row = rowById(st, id)
    if not row or row.kind ~= "slider" then return nil end
    value = finite(value, row.value)
    row.value = clamp(value, row.min, row.max)
    return row.value
end

---Moves a slider by n steps (usually -1/+1). Returns the stored value or nil.
function M.bumpSlider(st, id, n)
    local row = rowById(st, id)
    if not row or row.kind ~= "slider" then return nil end
    return M.setSlider(st, id, row.value + (tonumber(n) or 0) * row.step)
end

---Clamps a subtitle duration to 0.5..30 seconds.
function M.clampSeconds(seconds, fallback)
    seconds = finite(seconds, fallback or 4)
    return clamp(seconds, 0.5, 30)
end

-- Pure transaction helper used by confirmSpend and its headless tests.
function M.spend(price, readBalance, deduct)
    if type(price) ~= "number" or price ~= price or price == math.huge or price == -math.huge or price ~= math.floor(price) or price < 0 then
        return false, "invalid price"
    end
    if type(readBalance) ~= "function" or type(deduct) ~= "function" then
        return false, "coin API unavailable"
    end
    local ok, balance = pcall(readBalance)
    balance = ok and tonumber(balance) or nil
    if not balance or balance ~= balance or balance == math.huge or balance == -math.huge or balance < 0 then return false, "balance unavailable" end
    if balance < price then return false, "insufficient funds", balance end
    local okDebit, result, err = pcall(deduct, balance - price)
    if not okDebit then return false, tostring(result), balance end
    if result == false or result == nil then return false, err or "coin deduction failed", balance end
    return true, nil, balance - price
end

function M.spendButtons(price, balance)
    if type(balance) == "number" and balance == balance and balance ~= math.huge and balance ~= -math.huge and balance < price then
        return { "Cancel" }
    end
    return { "Cancel", "Buy" }
end

---Normalises the buttons argument of Mod.ui.message (array of strings/tables, or a map).
function M.normalizeButtons(buttons)
    local list = {}
    if type(buttons) == "string" or type(buttons) == "number" then
        list = { buttons }
    elseif type(buttons) == "table" then
        if buttons.label ~= nil or buttons.text ~= nil then
            list = { buttons }
        elseif #buttons > 0 then
            for i = 1, #buttons do list[#list + 1] = buttons[i] end
        else
            local keys = {}
            for k in pairs(buttons) do keys[#keys + 1] = k end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            for _, k in ipairs(keys) do
                list[#list + 1] = { label = tostring(k), value = buttons[k] }
            end
        end
    end
    local out = {}
    for i = 1, #list do
        local e = list[i]
        local label, value
        if type(e) == "table" then
            label = e.label
            if label == nil then label = e.text end
            if label == nil then label = e.value end
            value = e.value
            if value == nil then value = label end
        else
            label = e
            value = e
        end
        if label ~= nil then
            label = tostring(label)
            if label ~= "" then out[#out + 1] = { label = label, value = value } end
        end
        if #out >= 8 then break end
    end
    if #out == 0 then out[1] = { label = "OK", value = "OK" } end
    return out
end

---Parses and validates a JSON settings specification (JSON string, manifest object with .settings, or array of defs).
---Returns { title = string|nil, defs = SettingDef[], values = table }, err.
function M.parseSettingsSpec(raw, initialValues)
    local decoded = raw
    if type(raw) == "string" then
        local ok, res, derr = pcall(json.decode, raw)
        if not ok then return nil, tostring(res) end
        if res == nil then return nil, tostring(derr or "invalid JSON") end
        decoded = res
    end
    if type(decoded) ~= "table" then
        return nil, "settings specification must be a JSON string or table"
    end
    local title = type(decoded.title) == "string" and decoded.title ~= "" and decoded.title or nil
    local list = decoded.settings ~= nil and decoded.settings or decoded
    if type(list) ~= "table" then
        return nil, "settings specification must contain a settings array"
    end
    local defs, seen = {}, {}
    for i, item in ipairs(list) do
        local def, err = settingsMod.validateDef(item)
        if not def then
            return nil, string.format("setting #%d: %s", i, tostring(err))
        end
        if seen[def.key] then
            return nil, "duplicate setting key '" .. def.key .. "'"
        end
        seen[def.key] = true
        defs[#defs + 1] = def
    end
    local values = settingsMod.resolve(defs, type(initialValues) == "table" and initialValues or {})
    return { title = title, defs = defs, values = values }
end

---------------------------------------------------------------------------------------------------
-- engine helpers
---------------------------------------------------------------------------------------------------

local function mk(className, outer, fname)
    local c = findClass(className)
    if not valid(c) then error("class not found: " .. className) end
    local sc = rawget(_G, "StaticConstructObject")
    if type(sc) ~= "function" then error("StaticConstructObject unavailable") end
    local fn = rawget(_G, "FName")
    local ok, w
    if fname and type(fn) == "function" then ok, w = pcall(sc, c, outer, fn(fname))
    else ok, w = pcall(sc, c, outer) end
    if not ok or not valid(w) then error("construct failed: " .. className) end
    return w
end

-- Game font: only the reflected FontObject pointer is ever copied; the
-- FSlateFontInfo struct itself (which has native, refcounted members) is never
-- kept or re-assigned wholesale.
local FONT_ASSET_PATH = "/Game/Bacchus/Gameplay/Font/Composite/Font_Main.Font_Main"
local fontAsset
local function gameFontObject()
    if valid(fontAsset) then return fontAsset end
    local ok, a = pcall(StaticFindObject, FONT_ASSET_PATH)
    if ok and valid(a) then fontAsset = a; return a end
    local f = rawget(_G, "FindAllOf")
    if type(f) == "function" then
        local okl, list = pcall(f, "TextBlock")
        if okl and type(list) == "table" then
            for _, tb in ipairs(list) do
                if valid(tb) then
                    local ok2, o = pcall(function() return tb.Font.FontObject end)
                    if ok2 and valid(o) then fontAsset = o; return o end
                end
            end
        end
    end
    return nil
end

local function applyFont(tb, size, typeface)
    local fo = gameFontObject()
    local okField = pcall(function()
        local f = tb.Font
        if fo ~= nil then f.FontObject = fo end
        f.TypefaceFontName = FName(typeface or "Default")
        f.Size = size
    end)
    local okSet = pcall(function() tb:SetFont(tb.Font) end)
    return okField and okSet
end

local function makeText(tree, text, size, color, opts)
    opts = opts or {}
    local tb = mk("TextBlock", tree)
    applyFont(tb, size or 22)
    setText(tb, text)
    pcall(function() tb:SetColorAndOpacity({ SpecifiedColor = color or WHITE, ColorUseRule = 0 }) end)
    if opts.wrap then pcall(function() tb:SetAutoWrapText(true) end) end
    if opts.center then pcall(function() tb:SetJustification(1) end) end
    if opts.minWidth then pcall(function() tb:SetMinDesiredWidth(opts.minWidth) end) end
    if opts.shadow ~= false then
        pcall(function()
            tb:SetShadowOffset({ X = 1, Y = 1 })
            tb:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.8 })
        end)
    end
    return tb
end

local function addV(box, widget, padB, fill, halign)
    local slot = box:AddChildToVerticalBox(widget)
    if slot then
        slot:SetPadding(margin(0, 0, 0, padB or 0))
        if fill then slot:SetSize({ Value = 1, SizeRule = 1 }) end
        if halign then slot:SetHorizontalAlignment(halign) end
    end
    return slot
end

local function addH(box, widget, padR, fill, valign)
    local slot = box:AddChildToHorizontalBox(widget)
    if slot then
        slot:SetPadding(margin(0, 0, padR or 0, 0))
        if fill then slot:SetSize({ Value = 1, SizeRule = 1 }) end
        slot:SetVerticalAlignment(valign or VA_CENTER)
    end
    return slot
end

local function isBootObject(obj)
    if not valid(obj) then return false end
    local ok, fn = pcall(function() return obj:GetFullName() end)
    return ok and type(fn) == "string" and fn:find("Boot", 1, true) ~= nil
end

local function makeHost(tag, inst)
    local wbl = findObject(PATHS.widgetBlueprintLibrary)
    local cls = findObject(PATHS.userWidget)
    if not (valid(wbl) and valid(cls)) then return nil, nil, nil, "UserWidget/WidgetBlueprintLibrary not found" end
    local world, pc
    if inst then
        if valid(inst._cachedWorld) and not isBootObject(inst._cachedWorld) then
            world = inst._cachedWorld
        else
            world = firstOf("World")
            if valid(world) and not isBootObject(world) then inst._cachedWorld = world end
        end
        if valid(inst._cachedPC) and not isBootObject(inst._cachedPC) then
            pc = inst._cachedPC
        else
            pc = firstOf("PlayerController")
            if valid(pc) and not isBootObject(pc) then inst._cachedPC = pc end
        end
    else
        world = firstOf("World")
        pc = firstOf("PlayerController")
    end
    local ok, w = pcall(function() return wbl:Create(world, cls, pc) end)
    if not ok or not valid(w) then return nil, nil, nil, "WidgetBlueprintLibrary:Create failed" end
    HOST_NO = HOST_NO + 1
    local tree
    ok, tree = pcall(function() return mk("WidgetTree", w, tag .. "_Tree_" .. HOST_NO) end)
    if not ok or not valid(tree) then return nil, nil, nil, "WidgetTree creation failed" end
    pcall(function() w.WidgetTree = tree end)
    local root
    ok, root = pcall(function() return mk("CanvasPanel", tree) end)
    if not ok or not valid(root) then return nil, nil, nil, "root CanvasPanel creation failed" end
    pcall(function() tree.RootWidget = root end)
    return w, tree, root
end

local function addToViewport(host, z)
    if not valid(host) then return false end
    local ok = pcall(function() host:AddToViewport(z) end)
    if not ok then return false end
    local okv, inVp = pcall(function() return host:IsInViewport() end)
    if okv then return inVp == true end
    return true
end

local function navClass()
    local c = findClass("__nav")
    if valid(c) then return c end
    c = findObject(PATHS.navButtonClass)
    if not valid(c) then
        local la = rawget(_G, "LoadAsset")
        if type(la) == "function" then
            pcall(la, PATHS.navButtonAsset)
            c = findObject(PATHS.navButtonClass)
        end
    end
    if valid(c) then CLASS["__nav"] = c end
    return c
end

local function ensureClickHook()
    if rawget(_G, "__PNDM_UI_WIDGET_CLICKHOOK") == true then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false end
    local ok = pcall(reg, PATHS.navClickHook, function(self)
        local oks, name = pcall(function() return self:get():GetFullName() end)
        if not oks or type(name) ~= "string" then return end
        local map = rawget(_G, "__PNDM_UI_WIDGET_BUTTONS")
        local fn = type(map) == "table" and map[name] or nil
        if not fn then return end
        local function run()
            -- the button may have been destroyed/rebuilt during the delay
            if type(map) == "table" and map[name] ~= fn then return end
            local okc, err = pcall(fn)
            if not okc then log.warn("[ui] button handler failed: %s", tostring(err)) end
        end
        local delay = rawget(_G, "ExecuteWithDelay")
        local thread = rawget(_G, "ExecuteInGameThread")
        if type(delay) == "function" then
            delay(150, function() if type(thread) == "function" then thread(run) else run() end end)
        elseif type(thread) == "function" then thread(run)
        else run() end
    end)
    if ok then rawset(_G, "__PNDM_UI_WIDGET_CLICKHOOK", true) end
    return ok
end

local function registerButton(inst, btn, fn)
    local ok, name = pcall(function() return btn:GetFullName() end)
    if not ok or type(name) ~= "string" or name == "" then return nil end
    local map = rawget(_G, "__PNDM_UI_WIDGET_BUTTONS")
    if type(map) ~= "table" then map = {}; rawset(_G, "__PNDM_UI_WIDGET_BUTTONS", map) end
    local function wrapped()
        if type(inst.alive) == "function" and not inst.alive() then return end
        if type(inst.alive) ~= "function" and inst.mod.enabled == false then return end
        local okc, err = pcall(fn)
        if not okc then inst:warn("callback", "UI callback failed: %s", tostring(err)) end
    end
    map[name] = wrapped
    inst.buttons[name] = wrapped
    return name
end

local function unregisterButton(inst, name)
    if not name then return end
    inst.buttons[name] = nil
    local map = rawget(_G, "__PNDM_UI_WIDGET_BUTTONS")
    if type(map) == "table" then map[name] = nil end
end

local function widgetClassName(w)
    local ok, name = pcall(function() return w:GetClass():GetName() end)
    return ok and type(name) == "string" and name or nil
end

local function walkWidgets(root, fn, depth)
    if root == nil or depth > 8 then return false end
    if fn(root) == true then return true end
    local ok, count = pcall(function() return root:GetChildrenCount() end)
    if ok and type(count) == "number" then
        for i = 0, count - 1 do
            local okC, child = pcall(function() return root:GetChildAt(i) end)
            if okC and child and walkWidgets(child, fn, depth + 1) then return true end
        end
    end
    return false
end

local function navWidgetRoot(btn)
    local ok, tree = pcall(function() return btn.WidgetTree end)
    if ok and valid(tree) then
        local okR, root = pcall(function() return tree.RootWidget end)
        if okR and valid(root) then return root end
    end
    local okS, sizeBox = pcall(function() return btn.SizeBox_0 end)
    if okS and valid(sizeBox) then return sizeBox end
    return nil
end

local function findInnerButton(btn)
    local okNB, nativeButton = pcall(function() return btn.NavButton end)
    if okNB and valid(nativeButton) then return nativeButton end
    local root = navWidgetRoot(btn)
    if root then
        local found
        walkWidgets(root, function(w)
            if widgetClassName(w) == "UINavButtonBase" then found = w; return true end
            return false
        end, 0)
        if found ~= nil then return found end
    end
    return nil
end

-- The stock 1.3.2 label placement is retained: native content-slot padding is
-- preserved, alignment/justification is centred, and the existing 20 pt default is kept
-- in 48-unit rows. No new guessed screen-pixel offset or forced native-template font
-- size is applied here.
local function setBrushColor(style, state, color, solid)
    local okBrush, brush = pcall(function() return style[state] end)
    if not okBrush or brush == nil then return false end
    local tint = { SpecifiedColor = { R = color.R, G = color.G, B = color.B, A = color.A }, ColorUseRule = 0 }
    -- Write through the parent struct so the reflected style copy is updated, not a detached brush copy.
    local okTint = pcall(function() style[state].TintColor = tint end)
    if not okTint then
        okTint = pcall(function()
            local tc = brush.TintColor
            tc.SpecifiedColor = { R = color.R, G = color.G, B = color.B, A = color.A }
            tc.ColorUseRule = 0
            brush.TintColor = tc
            style[state] = brush
        end)
    end
    if not solid then return okTint end
    -- A resource-less Image brush draws its TintColor as a solid fill instead of tinting a texture.
    local okRes = pcall(function() style[state].ResourceObject = nil end)
    local okDraw = pcall(function() style[state].DrawAs = 1 end)
    if not (okRes and okDraw) then
        okRes = pcall(function() brush.ResourceObject = nil; brush.DrawAs = 1; style[state] = brush end)
        okDraw = okRes
    end
    return okTint and okRes and okDraw
end

local function setStyleForeground(style, name, color)
    local okRead, value = pcall(function() return style[name] end)
    if not okRead or value == nil then return false end
    local slate = { SpecifiedColor = { R = color.R, G = color.G, B = color.B, A = color.A }, ColorUseRule = 0 }
    local ok = pcall(function() style[name] = slate end)
    if not ok then
        ok = pcall(function()
            value.SpecifiedColor = { R = color.R, G = color.G, B = color.B, A = color.A }
            value.ColorUseRule = 0
            style[name] = value
        end)
    end
    return ok
end

-- Applies colour through a fresh copy of the live reflected ButtonStyle on the inner
-- UButton. The template is never mutated; all fields, brushes, resources, sounds and native
-- padding (NormalPadding/PressedPadding) are preserved. Native press padding is retained so
-- the label keeps vanilla press movement; no zero-padding override is assumed. Normal keeps
-- the requested colour exactly; hovered/pressed use visibly distinct derived variants that
-- preserve readable text contrast (alpha including zero is preserved).
local function applyButtonStyle(buttonWidget, style)
    local okRead, current = pcall(function() return buttonWidget.WidgetStyle end)
    if not okRead or current == nil then return false end
    local okAll = true
    if style.background ~= nil then
        local hovered, pressed = buttonStateColors(style.background, style.color)
        local states = {
            { "Normal", style.background },
            { "Hovered", style.hoverTint or hovered },
            { "Pressed", pressed },
        }
        for _, item in ipairs(states) do
            if not setBrushColor(current, item[1], item[2], true) then
                okAll = false
            end
        end
    elseif style.tint or style.hoverTint then
        for _, name in ipairs({ "Normal", "Hovered", "Pressed" }) do
            local tint = name == "Hovered" and style.hoverTint or style.tint
            if tint and not setBrushColor(current, name, tint, false) then okAll = false end
        end
    end
    if style.color ~= nil then
        for _, name in ipairs({ "NormalForeground", "HoveredForeground", "PressedForeground" }) do
            if not setStyleForeground(current, name, style.color) then
                okAll = false
            end
        end
    end
    local okSet = pcall(function() buttonWidget:SetStyle(current) end)
    if not okSet then return false end
    return okAll
end

local function applyButtonText(outer, label, color)
    local ok = true
    local function attempt(fn)
        if not pcall(fn) then ok = false end
    end
    attempt(function() outer.bUseTextColor = true end)
    attempt(function() outer.TextDefaultColor = { R = color.R, G = color.G, B = color.B, A = color.A } end)
    attempt(function() outer.TextNavigatedColor = { R = color.R, G = color.G, B = color.B, A = color.A } end)
    attempt(function() outer:SwitchTextColorToDefault() end)
    attempt(function()
        label:SetColorAndOpacity({ SpecifiedColor = { R = color.R, G = color.G, B = color.B, A = color.A }, ColorUseRule = 0 })
    end)
    return ok
end

---Applies row colour styling after the button is attached to the panel tree. Warns once
---through the stable nav_style_fill context when the inner button or style setters are unavailable.
function M.applyAttachedButtonStyle(inst, btn, style)
    if not style or not (style.background or style.color or style.tint or style.hoverTint) then return true end
    local target = findInnerButton(btn)
    local ok = target ~= nil and applyButtonStyle(target, style)
    if not ok then
        inst:warn("nav_style_fill", "navigation button colours could not be applied; using the native colours")
    end
    return ok
end

-- Preserve stock 1.3.2 label placement. Prefer native NavText/NavButton, fall back to a
-- verified tree label, require button + content slot + setters, and warn once when style
-- cannot be confirmed. Returns confirmed, reason, button, label.
local function styleNavButton(btn, fontSize, style)
    local label
    local okNT, nativeText = pcall(function() return btn.NavText end)
    if okNT and valid(nativeText) then label = nativeText end
    local buttonWidget = findInnerButton(btn)
    if label == nil and buttonWidget ~= nil then
        walkWidgets(buttonWidget, function(w)
            if widgetClassName(w) == "TextBlock" then label = w; return true end
            return false
        end, 0)
    end
    if buttonWidget == nil then return false, "inner navigation button not found" end
    if label == nil then return false, "navigation label not found" end
    local okCS, slot = pcall(function() return buttonWidget:GetContentSlot() end)
    if not okCS or not valid(slot) then return false, "content slot not found" end
    -- Keep the native content-slot padding; the stock 1.3.2 style previously replaced it
    -- with zero. Padding direction is not assumed: the native template keeps symmetric
    -- 4/2 inset, so alignment/centering is preserved without a guessed offset.
    local okSlot = pcall(function()
        slot:SetVerticalAlignment(VA_CENTER)
        slot:SetHorizontalAlignment(HA_CENTER)
    end)
    if not okSlot then return false, "content slot setters failed" end
    local okLabel = pcall(function() label:SetJustification(1) end)
    if not applyFont(label, fontSize or 20, "Default") then okLabel = false end
    if not okLabel then return false, "label setters failed" end
    return true, nil, buttonWidget, label
end

local function makeNavButton(inst, host, text, w, h, handler, fontSize, style)
    local cls = navClass()
    local wbl = findObject(PATHS.widgetBlueprintLibrary)
    if not (valid(cls) and valid(wbl)) then
        inst:warn("nav", "navigation button asset unavailable; interactive controls are disabled")
        return nil
    end
    ensureClickHook()
    local ok, btn = pcall(function() return wbl:Create(host, cls, nil) end)
    if not ok or not valid(btn) then
        inst:warn("nav_create", "navigation button creation failed")
        return nil
    end
    pcall(function()
        btn["In Width Override"] = w
        btn["In Height Override"] = h
    end)
    pcall(function() btn:PreConstruct(false) end)
    pcall(function() btn:SetText(FText(tostring(text or ""))) end)
    local styled, styleReason, styleButton, styleLabel = styleNavButton(btn, fontSize, style)
    if not styled then
        inst:warn("nav_style", "navigation button style could not be confirmed (%s); using available defaults",
            tostring(styleReason))
    end
    if style ~= nil and style.color ~= nil then
        local okText
        local okLabelText, nativeText = pcall(function() return btn.NavText end)
        local label = okLabelText and valid(nativeText) and nativeText or nil
        if label == nil then
            local okNB, nativeButton = pcall(function() return btn.NavButton end)
            if okNB and valid(nativeButton) then
                walkWidgets(nativeButton, function(w)
                    if widgetClassName(w) == "TextBlock" then label = w; return true end
                    return false
                end, 0)
            end
        end
        if label ~= nil then
            okText = applyButtonText(btn, label, style.color)
        else
            okText = false
        end
        if not okText then
            inst:warn("nav_style_text", "navigation button text colour could not be applied; using the native text colour")
        end
    else
        pcall(function()
            btn.bUseTextColor = true
            btn.TextDefaultColor = WHITE
            btn.TextNavigatedColor = WHITE
        end)
        pcall(function() btn:SwitchTextColorToDefault() end)
    end
    local key = handler and registerButton(inst, btn, handler) or nil
    return btn, key
end

---------------------------------------------------------------------------------------------------
-- input / pause (best effort)
---------------------------------------------------------------------------------------------------

local PAUSE = { count = 0, prev = false, changed = false, world = nil }

local function acquirePause()
    local world = firstOf("World")
    local gs = findObject(PATHS.gameplayStatics)
    if not (valid(world) and valid(gs)) then return false end
    if PAUSE.count == 0 then
        local ok, was = pcall(function() return gs:IsGamePaused(world) end)
        if not ok or type(was) ~= "boolean" then return false end
        PAUSE.prev = was
        local okp = ownership.run(function() return gs:SetGamePaused(world, true) end)
        PAUSE.changed = okp
        PAUSE.world = world
    end
    if not PAUSE.changed then return false end
    PAUSE.count = PAUSE.count + 1
    return true
end

local function releasePause()
    if PAUSE.count <= 0 then return end
    PAUSE.count = PAUSE.count - 1
    if PAUSE.count > 0 or not PAUSE.changed then return end
    local world, gs = PAUSE.world, findObject(PATHS.gameplayStatics)
    PAUSE.changed = false
    PAUSE.world = nil
    if not valid(world) then return true end
    if not valid(gs) then return false, "gameplay statics unavailable" end
    return gs:SetGamePaused(world, PAUSE.prev)
end

local function activateWidget(w)
    if not valid(w) then return false end
    local ok, name = pcall(function() return w:GetFullName() end)
    if not ok or type(name) ~= "string" then return false end
    local map = rawget(_G, "__PNDM_UI_WIDGET_BUTTONS")
    local fn = type(map) == "table" and map[name] or nil
    if type(fn) ~= "function" then return false end
    local okCall, err = pcall(fn)
    if not okCall then return false, err end
    return true
end

local function ownUiState(inst, label, release)
    local active = true
    local function undo()
        if not active then return true end
        active = false
        return ownership.run(release)
    end
    ownership.defer(inst.mod, label, undo)
    return function()
        local ok, err = undo()
        if not ok then ownership.failed(inst.mod, label, err) end
        return ok, err
    end
end

local function holdInput(inst, host, context)
    context = type(context) == "table" and context or {}
    local lease, err = inputOwnership.shared:acquire({
        owner = inst,
        reason = context.reason or ("Mod UI " .. tostring(inst.id)),
        kind = context.kind or "panel",
        host = host,
        getFocusables = context.getFocusables,
        activate = context.activate or activateWidget,
        onBack = context.onBack,
        onLost = context.onLost,
        focusFirst = context.focusFirst == true,
        maxSeconds = context.maxSeconds,
    })
    if not lease then
        if err then inst:warn("input", "modal input unavailable: %s", tostring(err)) end
        return nil, nil
    end
    if context.onBack == nil then lease.onBack = nil end
    local release = ownUiState(inst, context.label or "UI focus", function()
        return inputOwnership.shared:release(lease)
    end)
    return release, lease
end

local function holdPause(inst)
    if not acquirePause() then return nil end
    return ownUiState(inst, "UI pause", releasePause)
end

---------------------------------------------------------------------------------------------------
-- panel rendering
---------------------------------------------------------------------------------------------------

local renderPanel

local TITLE_JUSTIFY = { left = 0, center = 1, right = 2 }
local ASSET_FRAME_AX = 0.085
local ASSET_FRAME_AY = 0.15
local ASSET_FRAME_BY = 0.86
local THEME_FRAME_KEY = "/Game/Bacchus/Art/UI/Common/WB_Common_Frame.WB_Common_Frame_C"

local function marginNonZero(m)
    return m.Left ~= 0 or m.Top ~= 0 or m.Right ~= 0 or m.Bottom ~= 0
end

---Pure panel/frame geometry used by the renderer and the offline tests.
---All numbers are Slate units (the native viewport DPI scales them). For an inner
---frame the panel width/height include the frame; the content area is inset. For
---an outer frame the content area keeps its unstyled dimensions and the host
---grows to the right/bottom of its Canvas anchor (x/y remain the top-left).
function M.panelThemeLayout(o, assetAvailable)
    o = type(o) == "table" and o or {}
    local frame = o.frame
    local baseX = PANEL_PADDING.Left + PANEL_PADDING.Right
    local baseY = PANEL_PADDING.Top + PANEL_PADDING.Bottom
    local width = math.max(80, finite(o.width, DEFAULTS.width))
    local height = math.max(48, finite(o.height, DEFAULTS.height))
    local titlePadding = copyMargin(o.titlePadding)
    local layout = {
        frame = frame, assetFrame = false, hostW = width, hostH = height,
        frameBoxW = width - baseX, frameBoxH = height - baseY,
        inset = { Left = 0, Top = 0, Right = 0, Bottom = 0 },
        contentW = width - baseX, contentH = height - baseY,
        rowWidth = math.max(120, math.floor(width - baseX - 16)),
        titleManaged = false, titleOutside = false,
        titleColor = o.titleColor, titleAlign = o.titleAlign or "left", titlePadding = titlePadding,
        titlePlacement = o.titlePlacement or "outside", background = o.background,
    }
    if not frame then return layout end

    -- The native frame path uses the game's anchored opening and ignores the
    -- solid color/width/padding fields; those are used by the solid fallback.
    layout.assetFrame = frame.asset == true and assetAvailable == true
    if layout.assetFrame then
        local spanX = 1 - 2 * ASSET_FRAME_AX
        local spanY = ASSET_FRAME_BY - ASSET_FRAME_AY
        if frame.placement == "outer" then
            layout.frameBoxW = (width - baseX) / spanX
            layout.frameBoxH = (height - baseY) / spanY
            layout.hostW = layout.frameBoxW + baseX
            layout.hostH = layout.frameBoxH + baseY
        end
        layout.contentW = math.floor(layout.frameBoxW * spanX)
        layout.contentH = math.floor(layout.frameBoxH * spanY)
        layout.rowWidth = math.max(120, layout.contentW - 16)
        layout.titleManaged = o.title ~= nil
        layout.titleOutside = layout.titleManaged
        return layout
    end

    local pad = frame.padding or { Left = 0, Top = 0, Right = 0, Bottom = 0 }
    local thickness = frame.width or FRAME_DEFAULTS.width
    layout.titleManaged = o.title ~= nil and o.titlePlacement ~= "inside"
    layout.titleOutside = layout.titleManaged
    local titleAllowance = 0
    if layout.titleManaged then
        titleAllowance = TITLE_OUTSIDE_ALLOWANCE + titlePadding.Top + titlePadding.Bottom
        if frame.placement == "inner" then
            -- On a panel too small for a separate title row, keep the frame
            -- inside the bounds and fall back to placing the title inside.
            local content = height - baseY - titleAllowance
                - 2 * thickness - pad.Top - pad.Bottom
            if content < MIN_CONTENT_HEIGHT then
                layout.titleManaged, layout.titleOutside = false, false
                titleAllowance = 0
            end
        end
    end
    if frame.placement == "outer" then
        layout.hostW = width + 2 * thickness + pad.Left + pad.Right
        layout.hostH = height + 2 * thickness + pad.Top + pad.Bottom + titleAllowance
        layout.frameBoxW = layout.hostW - baseX
        layout.frameBoxH = layout.hostH - baseY - titleAllowance
    else
        layout.hostW, layout.hostH = width, height
        layout.frameBoxW, layout.frameBoxH = width - baseX, height - baseY - titleAllowance
    end
    layout.inset = { Left = thickness + pad.Left, Top = thickness + pad.Top,
        Right = thickness + pad.Right, Bottom = thickness + pad.Bottom }
    layout.contentW = layout.frameBoxW - layout.inset.Left - layout.inset.Right
    layout.contentH = layout.frameBoxH - layout.inset.Top - layout.inset.Bottom
    layout.rowWidth = math.max(120, math.floor(layout.contentW - 16))
    return layout
end

local function applyTitleJustification(tb, align)
    pcall(function() tb:SetJustification(TITLE_JUSTIFY[align] or 0) end)
end

local function makePanelTitle(p, o)
    local tb = makeText(p._tree, o.title, 28, o.titleColor or WHITE)
    applyTitleJustification(tb, o.titleAlign)
    return tb
end

local function addPanelTitle(box, tb, o, gapBottom)
    local slot = addV(box, tb, 0)
    if slot then
        local tp = o.titlePadding or { Left = 0, Top = 0, Right = 0, Bottom = 0 }
        slot:SetPadding(margin(tp.Left, tp.Top, tp.Right, tp.Bottom + (gapBottom or 0)))
    end
    return slot
end

local function themeFrameClass()
    local title = M.getTitleWidget()
    local found
    if valid(title) then
        walkWidgets(title, function(w)
            if widgetClassName(w) == "WB_Common_Frame_C" then
                local ok, cls = pcall(function() return w:GetClass() end)
                if ok and valid(cls) then found = cls end
                return true
            end
            return false
        end, 0)
    end
    if found ~= nil then return found end
    local cls = findObject(THEME_FRAME_KEY)
    if valid(cls) then return cls end
    return nil
end

local function createThemeFrameWidget(inst, cls)
    local title = M.getTitleWidget()
    local wbl = findObject(PATHS.widgetBlueprintLibrary)
    if not (valid(title) and valid(wbl) and valid(cls)) then return nil end
    local ok, frame = pcall(function() return wbl:Create(title, cls, nil) end)
    if not ok or not valid(frame) then return nil end
    return frame
end

local function addSolidFrameStrips(frameBox, tree, color, thickness)
    if thickness <= 0 then return end
    local function strip(anchors, offsets)
        local b = mk("Border", tree)
        b:SetBrushColor(color)
        pcall(function() b:SetVisibility(VIS_HITINVIS) end)
        local slot = frameBox:AddChildToCanvas(b)
        if slot then
            slot:SetAnchors(anchors)
            slot:SetOffsets(offsets)
        end
    end
    strip({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 0 } }, margin(0, 0, 0, thickness))
    strip({ Minimum = { X = 0, Y = 1 }, Maximum = { X = 1, Y = 1 } }, margin(0, -thickness, 0, thickness))
    strip({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 1 } }, margin(0, 0, thickness, 0))
    strip({ Minimum = { X = 1, Y = 0 }, Maximum = { X = 1, Y = 1 } }, margin(-thickness, 0, thickness, 0))
end

local function buildPanelHost(inst, p)
    local o = p._state.opts
    local host, tree, root, err = makeHost("PNDM_UIPanel", inst)
    if not host then return false, err end
    p._host, p._tree, p._root = host, tree, root

    local nativeFrame
    if o.frame and o.frame.asset then
        local cls = themeFrameClass()
        if cls then
            nativeFrame = createThemeFrameWidget(inst, cls)
            if nativeFrame == nil then
                inst:warn("theme_frame_asset", "native panel frame asset could not be created; using the solid frame")
            end
        else
            inst:warn("theme_frame_asset", "native panel frame asset is unavailable; using the solid frame")
        end
    end
    local layout = M.panelThemeLayout(o, nativeFrame ~= nil)

    local border = mk("Border", tree)
    border:SetBrushColor(o.background or { R = 0.018, G = 0.006, B = 0.028, A = 0.94 })
    border:SetPadding(margin(PANEL_PADDING.Left, PANEL_PADDING.Top, PANEL_PADDING.Right, PANEL_PADDING.Bottom))
    local slot = root:AddChildToCanvas(border)
    slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } })
    slot:SetAlignment({ X = 0, Y = 0 })
    slot:SetPosition({ X = o.x, Y = o.y })
    slot:SetSize({ X = layout.hostW, Y = layout.hostH })
    slot:SetAutoSize(false)

    local content = mk("VerticalBox", tree)
    local scroll = mk("ScrollBox", tree)
    local rows = mk("VerticalBox", tree)
    scroll:AddChild(rows)
    p._layout, p._rowWidth = layout, layout.rowWidth
    p._border, p._content, p._scroll, p._rows = border, content, scroll, rows
    p._themeTitleManaged = false

    if not o.frame then
        border:SetContent(content)
    else
        local layoutRoot = mk("VerticalBox", tree)
        border:SetContent(layoutRoot)
        if layout.titleManaged and not layout.assetFrame and o.title ~= nil then
            local titleTb = makePanelTitle(p, o)
            addPanelTitle(layoutRoot, titleTb, o, 6)
            p._themeTitleManaged = true
            p._themeOuterTitle = titleTb
        end
        local frameBox = mk("CanvasPanel", tree)
        addV(layoutRoot, frameBox, 0, true)
        p._frameBox = frameBox

        if layout.assetFrame and nativeFrame ~= nil then
            local fslot = frameBox:AddChildToCanvas(nativeFrame)
            if fslot then
                fslot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
                fslot:SetOffsets(margin(0, 0, 0, 0))
            end
            pcall(function() nativeFrame:SetVisibility(VIS_HITINVIS) end)
            -- The native plaque owns the title, exactly like the Mods menu.
            nativeFrame:SetHeading(FText(o.title or ""), FText(""))
            p._themeTitleManaged = layout.titleManaged
            p._themeFrame = nativeFrame
        else
            addSolidFrameStrips(frameBox, tree, o.frame.color, o.frame.width or 0)
        end

        local cslot = frameBox:AddChildToCanvas(content)
        if cslot then
            if layout.assetFrame then
                cslot:SetAnchors({ Minimum = { X = ASSET_FRAME_AX, Y = ASSET_FRAME_AY },
                    Maximum = { X = 1 - ASSET_FRAME_AX, Y = ASSET_FRAME_BY } })
                cslot:SetOffsets(margin(0, 0, 0, 0))
            else
                cslot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
                cslot:SetOffsets(margin(layout.inset.Left, layout.inset.Top,
                    layout.inset.Right, layout.inset.Bottom))
            end
        end
    end

    if not addToViewport(host, o.z) then return false, "AddToViewport failed" end
    return true
end

local function clearButtons(p)
    for _, key in ipairs(p._buttonKeys or {}) do unregisterButton(p._inst, key) end
    p._buttonKeys = {}
end

local function widgetDelegate(widget, event)
    local ok, delegate = pcall(function() return widget[event] end)
    if ok and delegate ~= nil then return delegate end
    return nil
end

local function unbindWidgetEvent(widget, event, handle)
    if type(handle) ~= "number" or not widget then return end
    pcall(function()
        if not valid(widget) then return end
        local delegate = widgetDelegate(widget, event)
        if delegate and type(delegate.Remove) == "function" then delegate:Remove(handle) end
    end)
end

local function bindWidgetEvent(widget, event, handler)
    local bind = rawget(_G, "BindDelegate")
    if type(bind) == "function" then
        local ok, handle = pcall(bind, widget, event, handler)
        if ok and type(handle) == "number" then return handle end
    end
    -- Fallback to the delegate property userdata returned by the reflection API.
    local delegate = widgetDelegate(widget, event)
    if delegate and type(delegate.Add) == "function" then
        local ok, handle = pcall(function() return delegate:Add(handler) end)
        if ok and type(handle) == "number" then return handle end
    end
    return nil
end

local function clearSliderBinds(p)
    if p._sliderTimer then
        p._sliderTimer:cancel()
        p._sliderTimer = nil
    end
    for _, binding in ipairs(p._sliderBinds or {}) do
        unbindWidgetEvent(binding.slider, binding.event or "OnValueChanged", binding.handle)
    end
    p._sliderBinds = {}
end

local function clearCheckboxBinds(p)
    for _, binding in ipairs(p._checkboxBinds or {}) do
        unbindWidgetEvent(binding.checkbox, binding.event or "OnCheckStateChanged", binding.handle)
    end
    p._checkboxBinds = {}
end

local function newButton(p, text, w, h, fn, fontSize, style)
    local btn, key = makeNavButton(p._inst, p._host, text, w, h, fn, fontSize, style)
    if key then p._buttonKeys[#p._buttonKeys + 1] = key end
    return btn
end

local function addFocusable(p, w)
    if w ~= nil and valid(w) and type(p._focusables) == "table" then
        p._focusables[#p._focusables + 1] = w
    end
end

local function rowFailure(p, row, err)
    p._inst:warn("row_" .. tostring(row.kind), "could not build %s row: %s", tostring(row.kind), tostring(err))
    local ok, tb = pcall(makeText, p._tree, tostring(row.label or row.text or row.kind), 20, GREY, { wrap = true })
    if ok and valid(tb) then addV(p._rows, tb, 6) end
end

local function buildTextRow(p, row)
    addV(p._rows, makeText(p._tree, row.text, 22, LIGHT, { wrap = true }), 8)
end

local function buildButtonRow(p, row)
    local o = p._state.opts
    local width = p._rowWidth or math.max(120, o.width - 52)
    local style = M.resolveButtonStyle(o, row.style)
    local btn = newButton(p, row.label, width, 48, function()
        if type(row.fn) == "function" then
            local ok, err = pcall(row.fn)
            if not ok then p._inst:warn("callback", "button '%s' handler failed: %s", row.label, tostring(err)) end
        end
        -- Structural changes made by the callback already render themselves.
    end, nil, style)
    if btn then
        addFocusable(p, btn)
        addV(p._rows, btn, 8)
        -- Attaching constructs the Slate element and can reapply the native template style,
        -- so apply the fresh reflected style again after attachment.
        M.applyAttachedButtonStyle(p._inst, btn, style)
    else
        addV(p._rows, makeText(p._tree, "[ " .. row.label .. " ]", 20, LIGHT), 8)
    end
end

local function emitWarnings(inst, warnings, prefix)
    for _, w in ipairs(warnings or {}) do
        local key = prefix and (prefix .. ":" .. tostring(w.key)) or w.key
        inst:warn(key, w.fmt, table.unpack(w.args or {}))
    end
end

local function checkboxCallbackValue(checkbox, param)
    if type(param) == "boolean" then return param end
    if param ~= nil then
        -- Native dynamic multicast delegates pass a param wrapper with :get().
        local okGet, value = pcall(function() return param:get() end)
        if okGet and type(value) == "boolean" then return value end
        if okGet and type(value) == "number" then return value ~= 0 end
    end
    -- Defensive fallback for a callback dispatched without a parameter.
    local okChecked, value = pcall(function() return checkbox:IsChecked() end)
    if okChecked and type(value) == "boolean" then return value end
    return nil
end

local function acceptCheckboxValue(p, ref, value)
    local row = ref.row
    if not p._state.visible or p._state.destroyed or p._rowRefs[row.id] ~= ref
        or p._updatingCheckboxes[row.id] or type(value) ~= "boolean" or row.value == value then return end
    local stored = setCheckboxValue(p._state, row.id, value)
    if stored == nil then return end
    if valid(ref.checkbox) then
        -- Guard the programmatic synchronisation so a game version that
        -- broadcasts OnCheckStateChanged from SetIsChecked cannot run the row
        -- callback a second time.
        p._updatingCheckboxes[row.id] = true
        pcall(function() ref.checkbox:SetIsChecked(stored) end)
        p._updatingCheckboxes[row.id] = nil
    end
    if type(row.fn) == "function" then
        local ok, err = pcall(row.fn, stored)
        if not ok then p._inst:warn("callback", "checkbox '%s' handler failed: %s", row.label, tostring(err)) end
    end
end

local function bindCheckboxValue(p, ref, checkbox)
    local handle = bindWidgetEvent(checkbox, "OnCheckStateChanged", function(param)
        if p._rowRefs[ref.row.id] == ref then
            acceptCheckboxValue(p, ref, checkboxCallbackValue(checkbox, param))
        end
    end)
    if type(handle) == "number" then
        p._checkboxBinds[#p._checkboxBinds + 1] = {
            checkbox = checkbox, handle = handle, event = "OnCheckStateChanged",
        }
    else
        p._inst:warn("checkbox_bind", "native checkbox state change binding unavailable; using pointer activation only")
    end
end

local function buildCheckboxRow(p, row)
    local o = p._state.opts
    local style = M.resolveButtonStyle(o)
    local width = p._rowWidth or math.max(120, o.width - 52)
    local ov = mk("Overlay", p._tree)
    local cb = mk("CheckBox", p._tree)
    local ref = { row = row, kind = "checkbox", checkbox = cb }
    local bg = newButton(p, row.label, width, 48, function()
        acceptCheckboxValue(p, ref, not row.value)
    end, nil, style)
    ref.button = bg
    if bg then
        addFocusable(p, bg)
        local slot = ov:AddChildToOverlay(bg)
        if slot then
            slot:SetHorizontalAlignment(HA_FILL)
            slot:SetVerticalAlignment(VA_FILL)
        end
    end
    local hb = mk("HorizontalBox", p._tree)
    hb:SetVisibility(VIS_HITINVIS)
    pcall(function() cb:SetIsChecked(row.value) end)
    addH(hb, cb, 10)
    if not bg then addH(hb, makeText(p._tree, row.label, 20, LIGHT), 0, true) end
    local cs = ov:AddChildToOverlay(hb)
    if cs then
        cs:SetPadding(margin(14, 0, 10, 0))
        cs:SetHorizontalAlignment(HA_FILL)
        cs:SetVerticalAlignment(VA_CENTER)
    end
    if not bg then ov:SetVisibility(VIS_HITINVIS) end
    addV(p._rows, ov, 8)
    p._rowRefs[row.id] = ref
    bindCheckboxValue(p, ref, cb)
    if bg then M.applyAttachedButtonStyle(p._inst, bg, style) end
end

-- `syncNative=false` is used for user-initiated slider callbacks (thumb drag and
-- keyboard/controller changes): the native Slider has already updated its own value
-- before broadcasting OnValueChanged. Writing the snapped value back with SetValue
-- during a mouse drag resets the thumb under the pointer every frame, which made
-- dragging appear dead even though the stepper buttons worked. Programmatic and
-- stepper updates keep syncing the native widget.
local function updateSliderWidgets(p, row, syncNative)
    local ref = p._rowRefs and p._rowRefs[row.id]
    if not ref or ref.row ~= row then return end
    if valid(ref.valueText) then setText(ref.valueText, fmtNumber(row.value)) end
    if valid(ref.slider) and syncNative ~= false then
        ref.lastNative = row.value
        local previous = p._updatingSliders[row.id] or 0
        p._updatingSliders[row.id] = previous + 1
        pcall(function() ref.slider:SetValue(row.value) end)
        if previous == 0 then p._updatingSliders[row.id] = nil
        else p._updatingSliders[row.id] = previous end
    end
end

local function sliderCallbackValue(slider, param)
    local raw
    if type(param) == "number" then
        raw = param
    elseif param ~= nil then
        -- Normal native delegates pass a RemoteUnrealParam-like userdata with :get().
        local okGet, value = pcall(function() return param:get() end)
        if okGet then raw = value end
    end
    if raw == nil then
        -- Defensive fallback for a delegate dispatched without parameters or with
        -- an unexpected param wrapper: the native slider already holds the new
        -- value when OnValueChanged fires.
        pcall(function() raw = slider:GetValue() end)
    end
    return tonumber(raw)
end

local function acceptSliderValue(p, ref, value)
    local row = ref.row
    if not p._state.visible or p._state.destroyed or p._rowRefs[row.id] ~= ref
        or p._updatingSliders[row.id] or not finiteNumber(value) or value == ref.lastNative then return end
    ref.lastNative = value
    if value > row.min and value < row.max then
        value = row.min + math.floor((value - row.min) / row.step + 0.5) * row.step
        value = tonumber(string.format("%.12g", value)) or value
    end
    value = clamp(value, row.min, row.max)
    if value == row.value then return end
    local stored = M.setSlider(p._state, row.id, value)
    if stored == nil then return end
    updateSliderWidgets(p, row, false)
    if type(row.fn) == "function" then
        local ok, err = pcall(row.fn, stored)
        if not ok then p._inst:warn("callback", "slider '%s' handler failed: %s", row.label, tostring(err)) end
    end
end

local function bindSliderValue(p, row, slider)
    local ref = p._rowRefs[row.id]
    ref.lastNative = sliderCallbackValue(slider, nil) or row.value
    local handle = bindWidgetEvent(slider, "OnValueChanged", function(param)
        if p._rowRefs[row.id] == ref then acceptSliderValue(p, ref, sliderCallbackValue(slider, param)) end
    end)
    if type(handle) == "number" then
        p._sliderBinds[#p._sliderBinds + 1] = { slider = slider, handle = handle, event = "OnValueChanged" }
    else
        p._inst:warn("slider_bind", "slider event binding unavailable; using value readback when available")
    end
    -- Some builds move the UMG thumb without forwarding OnValueChanged to Lua.
    -- Share one readback timer per visible panel; never write into a drag.
    local timer = p._inst.Mod and p._inst.Mod.timer
    if not p._sliderTimer and timer and type(timer.every) == "function" then
        local refs = p._rowRefs
        p._sliderTimer = timer.every(50, function()
            for _, current in pairs(refs) do
                if refs ~= p._rowRefs or not p._state.visible then return true end
                if current.kind == "slider" and valid(current.slider) then
                    acceptSliderValue(p, current, sliderCallbackValue(current.slider, nil))
                end
            end
        end)
    end
end

local function buildSliderRow(p, row)
    local hb = mk("HorizontalBox", p._tree)
    addH(hb, makeText(p._tree, row.label, 20, LIGHT), 10, true)

    local function applyValue(stored)
        if stored == nil then return end
        if type(row.fn) == "function" then
            local ok, err = pcall(row.fn, stored)
            if not ok then p._inst:warn("callback", "slider '%s' handler failed: %s", row.label, tostring(err)) end
        end
        if not p._state.destroyed and p._state.visible then updateSliderWidgets(p, row) end
    end

    local function change(n)
        applyValue(M.bumpSlider(p._state, row.id, n))
    end

    local minus = newButton(p, "<", 50, 44, function() change(-1) end, 18)
    if minus then addFocusable(p, minus) else minus = makeText(p._tree, "<", 18, GREY) end
    addH(hb, minus, 6)
    local sl = mk("Slider", p._tree)
    pcall(function()
        sl:SetMinValue(row.min)
        sl:SetMaxValue(row.max)
        sl:SetValue(row.value)
    end)
    if row.step and row.step > 0 then pcall(function() sl:SetStepSize(row.step) end) end
    pcall(function() sl:SetVisibility(VIS_VISIBLE) end)
    local ss = addH(hb, sl, 8)
    if ss then pcall(function() ss:SetSize({ Value = 1, SizeRule = 1 }) end) end
    local valueText = makeText(p._tree, fmtNumber(row.value), 20, WHITE, { center = true, minWidth = 54 })
    addH(hb, valueText, 6)
    local plus = newButton(p, ">", 50, 44, function() change(1) end, 18)
    if plus then addFocusable(p, plus) else plus = makeText(p._tree, ">", 18, GREY) end
    addH(hb, plus)
    addV(p._rows, hb, 8)
    p._rowRefs[row.id] = { row = row, kind = "slider", hb = hb, slider = sl,
                           valueText = valueText, minus = minus, plus = plus }
    bindSliderValue(p, row, sl)
end

local function renderPanelUnsafe(p)
    local st = p._state
    if st.destroyed then return false end
    if not valid(p._host) then
        local ok, built, err = pcall(buildPanelHost, p._inst, p)
        if not ok then built, err = false, built end
        if not built then
            if valid(p._host) then pcall(function() p._host:RemoveFromViewport() end) end
            p._host, p._tree, p._root = nil, nil, nil
            p._border, p._content, p._scroll, p._rows = nil, nil, nil, nil
            p._inst:warn("build_panel", "Mod.ui.panel could not be built: %s", tostring(err))
            return false
        end
    end
    local okv, inVp = pcall(function() return p._host:IsInViewport() end)
    if okv and not inVp then addToViewport(p._host, st.opts.z) end
    pcall(function() p._host:SetVisibility(st.visible and VIS_SELFHITINVIS or VIS_COLLAPSED) end)
    if not st.visible then return true end

    clearSliderBinds(p)
    clearCheckboxBinds(p)
    clearButtons(p)
    p._rowRefs = {}
    p._focusables = {}
    pcall(function() p._content:ClearChildren() end)
    local o = st.opts
    if o.title and not p._themeTitleManaged then
        local titleTb = makePanelTitle(p, o)
        addPanelTitle(p._content, titleTb, o, 10)
        if not p._themeTitleInside then p._themeTitleInside = titleTb end
    end
    addV(p._content, p._scroll, 0, true)
    pcall(function() p._rows:ClearChildren() end)

    for _, row in ipairs(st.rows) do
        local ok, err
        if row.kind == "text" then ok, err = pcall(buildTextRow, p, row)
        elseif row.kind == "button" then ok, err = pcall(buildButtonRow, p, row)
        elseif row.kind == "checkbox" then ok, err = pcall(buildCheckboxRow, p, row)
        elseif row.kind == "slider" then ok, err = pcall(buildSliderRow, p, row) end
        if ok == false then rowFailure(p, row, err) end
    end
    return true
end

renderPanel = function(p)
    local ok, built, err = pcall(renderPanelUnsafe, p)
    if not ok then
        p._inst:warn("render", "Mod.ui.panel rendering failed: %s", tostring(built))
        return false
    end
    if built and p._lease then inputOwnership.shared:refresh(p._lease) end
    return built, err
end

local function createPanel(inst, opts)
    local o, warnings = M.normalizeOptionsDetailed(opts)
    inst.panelSeq = (inst.panelSeq or 0) + 1
    emitWarnings(inst, warnings, "panel" .. tostring(inst.panelSeq))
    local st = { opts = o, rows = {}, nextId = 1, visible = not o.hidden, destroyed = false }
    local p = { _state = st, _inst = inst, _buttonKeys = {}, _sliderBinds = {}, _checkboxBinds = {},
        _rowRefs = {}, _focusables = {}, _updatingSliders = {}, _updatingCheckboxes = {} }

    function p:text(s)
        if not st.destroyed then
            M.addText(st, s)
            if st.visible then renderPanel(p) end
        end
        return p
    end

    function p:button(label, fn, opts)
        if not st.destroyed then
            local row, rowWarnings = addButtonRow(st, label, fn, opts)
            emitWarnings(inst, rowWarnings, "row" .. tostring(row and row.id or "?"))
            if st.visible then renderPanel(p) end
        end
        return p
    end

    function p:clear(title)
        if st.destroyed then return p end
        st.rows = {}
        p._rowRefs = {}
        clearButtons(p)
        if title ~= nil then st.opts.title = title end
        if st.visible then renderPanel(p) end
        return p
    end

    function p:checkbox(label, value, fn)
        if not st.destroyed then
            M.addCheckbox(st, label, value, fn)
            if st.visible then renderPanel(p) end
        end
        return p
    end

    function p:slider(label, min, max, value, fn, step)
        if not st.destroyed then
            M.addSlider(st, label, min, max, value, fn, step)
            if st.visible then renderPanel(p) end
        end
        return p
    end

    function p:show()
        if st.destroyed then return p end
        local wasVisible = st.visible
        st.visible = true
        local built = renderPanel(p)
        if built and not p._inputHeld and st.opts.input then
            p._inputHeld, p._lease = holdInput(inst, p._host, {
                reason = "Mod UI " .. tostring(st.opts.title or "panel"),
                kind = "panel",
                focusFirst = true,
                getFocusables = function() return p._focusables end,
                activate = activateWidget,
                onBack = function()
                    if not st.destroyed and st.visible then p:hide() end
                end,
                onLost = function()
                    if st.destroyed then return end
                    st.visible = false
                    p._inputHeld, p._lease = nil, nil
                    if p._pauseHeld then p._pauseHeld(); p._pauseHeld = false end
                end,
            })
        end
        if built and st.opts.pause and not p._pauseHeld then
            p._pauseHeld = holdPause(inst)
        end
        if wasVisible and not built then p._inst:warn("show", "panel exists but has no widget") end
        return p
    end

    function p:hide()
        if st.destroyed then return p end
        st.visible = false
        clearSliderBinds(p)
        clearCheckboxBinds(p)
        if p._inputHeld then p._inputHeld(); p._inputHeld = false end
        p._lease = nil
        if p._pauseHeld then p._pauseHeld(); p._pauseHeld = false end
        if valid(p._host) then pcall(function() p._host:SetVisibility(VIS_COLLAPSED) end) end
        return p
    end

    function p:destroy()
        if st.destroyed then return p end
        st.destroyed = true
        st.visible = false
        clearSliderBinds(p)
        clearCheckboxBinds(p)
        clearButtons(p)
        p._rowRefs = {}
        if p._inputHeld then p._inputHeld(); p._inputHeld = false end
        p._lease = nil
        p._focusables = {}
        if p._pauseHeld then p._pauseHeld(); p._pauseHeld = false end
        if valid(p._host) then
            pcall(function() p._host:RemoveFromViewport() end)
            pcall(function() p._host:RemoveFromParent() end)
        end
        p._host, p._tree, p._root, p._border, p._content, p._scroll, p._rows = nil, nil, nil, nil, nil, nil, nil
        p._themeFrame, p._frameBox, p._layout, p._rowWidth, p._themeTitleManaged = nil, nil, nil, nil, false
        p._themeOuterTitle, p._themeTitleInside = nil, nil
        inst.owned[p] = nil
        return p
    end

    function p:isVisible() return st.visible and not st.destroyed end
    function p:isDestroyed() return st.destroyed end

    inst.owned[p] = true
    if st.visible and ((type(inst.alive) == "function" and inst.alive()) or (type(inst.alive) ~= "function" and inst.mod.enabled ~= false)) then p:show() end
    return p
end

---------------------------------------------------------------------------------------------------
-- subtitle (bottom centre; same host pattern as api/ui_toast.lua)
---------------------------------------------------------------------------------------------------

local function buildSubtitle(inst)
    local host, tree, root, err = makeHost("PNDM_UISubtitle", inst)
    if not host then return nil, err end
    local border = mk("Border", tree)
    border:SetBrushColor({ R = 0.02, G = 0.0, B = 0.04, A = 0.78 })
    border:SetPadding(margin(24, 10, 24, 10))
    local tb = makeText(tree, "", 27, WHITE, { center = true })
    border:SetContent(tb)
    local slot = root:AddChildToCanvas(border)
    slot:SetAnchors({ Minimum = { X = 0.5, Y = 1 }, Maximum = { X = 0.5, Y = 1 } })
    slot:SetAlignment({ X = 0.5, Y = 1 })
    slot:SetPosition({ X = 0, Y = -56 })
    slot:SetAutoSize(true)
    pcall(function() host:SetVisibility(VIS_HITINVIS) end)
    if not addToViewport(host, 9998) then
        pcall(function() host:RemoveFromParent() end)
        return nil, "AddToViewport failed"
    end
    inst.sub = { host = host, tree = tree, border = border, label = tb, token = 0 }
    return inst.sub
end

local function destroySubtitle(inst)
    local s = inst.sub
    if not s then return end
    if s.timer and s.timer.cancel then pcall(s.timer.cancel, s.timer) end
    if valid(s.host) then
        pcall(function() s.host:RemoveFromViewport() end)
        pcall(function() s.host:RemoveFromParent() end)
    end
    inst.sub = nil
end

---------------------------------------------------------------------------------------------------
-- banner (top centre; non-blocking notification with title + text)
---------------------------------------------------------------------------------------------------

local BANNER_POOL_MAX = 4

local function destroyBannerEntry(entry)
    if entry and valid(entry.host) then
        pcall(function() entry.host:RemoveFromViewport() end)
        pcall(function() entry.host:RemoveFromParent() end)
    end
end

local function acquireBannerEntry(inst, zOrder)
    local pool = inst._bannerPool
    if type(pool) == "table" then
        while #pool > 0 do
            local entry = table.remove(pool)
            if entry and valid(entry.host) and valid(entry.border) and valid(entry.titleTb) and valid(entry.textTb) then
                return entry, nil
            end
            destroyBannerEntry(entry)
        end
    end
    local host, tree, root, herr = makeHost("PNDM_UIBanner", inst)
    if not host then return nil, herr end
    local border = mk("Border", tree)
    border:SetPadding(margin(28, 14, 28, 14))
    local vb = mk("VerticalBox", tree)
    border:SetContent(vb)
    local titleTb = makeText(tree, "", 28, PINK, { center = true })
    local titleSlot = addV(vb, titleTb, 4, false, HA_CENTER)
    local textTb = makeText(tree, "", 22, WHITE, { center = true, wrap = true, minWidth = 320 })
    addV(vb, textTb, 0, false, HA_CENTER)

    local slot = root:AddChildToCanvas(border)
    slot:SetAnchors({ Minimum = { X = 0.5, Y = 0 }, Maximum = { X = 0.5, Y = 0 } })
    slot:SetAlignment({ X = 0.5, Y = 0 })
    slot:SetAutoSize(true)
    pcall(function() host:SetVisibility(VIS_COLLAPSED) end)
    if not addToViewport(host, zOrder) then
        destroyBannerEntry({ host = host })
        return nil, "AddToViewport failed"
    end
    return {
        host = host,
        tree = tree,
        root = root,
        border = border,
        vb = vb,
        titleTb = titleTb,
        titleSlot = titleSlot,
        textTb = textTb,
        slot = slot,
    }, nil
end

local function createBanner(inst, opts)
    opts = type(opts) == "table" and opts or { text = tostring(opts or "") }
    local title = opts.title ~= nil and tostring(opts.title) or nil
    if title == "" then title = nil end
    local text = tostring(opts.text or "")
    local secs = M.clampSeconds(opts.seconds, 4)
    local zOrder = finite(opts.zOrder or opts.z, 9997)
    local banner = { _inst = inst, _closed = false }

    local function close()
        if banner._closed then return end
        banner._closed = true
        if banner._timer and type(banner._timer.cancel) == "function" then
            pcall(banner._timer.cancel, banner._timer)
        end
        banner._timer = nil
        local entry = banner._entry
        banner._entry = nil
        banner._host, banner._tree, banner._root = nil, nil, nil
        inst.owned[banner] = nil
        if entry then
            inst._bannerPool = inst._bannerPool or {}
            local canPool = valid(entry.host)
                and type(entry.host.SetVisibility) == "function"
                and #inst._bannerPool < BANNER_POOL_MAX
                and pcall(function() entry.host:SetVisibility(VIS_COLLAPSED) end)
            if canPool then
                inst._bannerPool[#inst._bannerPool + 1] = entry
            else
                destroyBannerEntry(entry)
            end
        end
    end

    function banner:close() close() end
    function banner:hide() close() end
    function banner:isOpen() return not banner._closed end
    function banner:isVisible() return not banner._closed end

    local ok, err = pcall(function()
        local entry, herr = acquireBannerEntry(inst, zOrder)
        if not entry then error(herr) end
        banner._entry = entry
        banner._host, banner._tree, banner._root = entry.host, entry.tree, entry.root

        entry.border:SetBrushColor(opts.backgroundColor or { R = 0.03, G = 0.008, B = 0.05, A = 0.90 })
        if title then
            setText(entry.titleTb, title)
            pcall(function() entry.titleTb:SetColorAndOpacity({ SpecifiedColor = opts.titleColor or PINK, ColorUseRule = 0 }) end)
            pcall(function() entry.titleTb:SetVisibility(VIS_HITINVIS) end)
            if entry.titleSlot and type(entry.titleSlot.SetPadding) == "function" then
                pcall(function() entry.titleSlot:SetPadding(margin(0, 0, 0, text ~= "" and 4 or 0)) end)
            end
        else
            pcall(function() entry.titleTb:SetVisibility(VIS_COLLAPSED) end)
        end
        if text ~= "" then
            setText(entry.textTb, text)
            pcall(function() entry.textTb:SetColorAndOpacity({ SpecifiedColor = opts.textColor or WHITE, ColorUseRule = 0 }) end)
            pcall(function() entry.textTb:SetVisibility(VIS_HITINVIS) end)
        else
            pcall(function() entry.textTb:SetVisibility(VIS_COLLAPSED) end)
        end
        entry.slot:SetPosition({ X = 0, Y = finite(opts.y, 44) })
        local okInVp, inVp = pcall(function() return entry.host:IsInViewport() end)
        if not (okInVp and inVp == true) then
            if not addToViewport(entry.host, zOrder) then error("AddToViewport failed") end
        end
        pcall(function() entry.host:SetVisibility(VIS_HITINVIS) end)
    end)
    if not ok then
        inst:warn("build_banner", "Mod.ui.banner could not be built: %s", tostring(err))
        close()
    end

    if not banner._closed then
        local ms = math.max(50, math.floor(secs * 1000))
        local timer = inst.Mod and inst.Mod.timer
        if timer and type(timer.after) == "function" and type(rawget(_G, "ExecuteWithDelay")) == "function" then
            banner._timer = timer.after(ms, close)
        elseif type(rawget(_G, "ExecuteWithDelay")) == "function" then
            ExecuteWithDelay(ms, close)
        end
    end

    if not banner._closed then inst.owned[banner] = true end
    return banner
end

---------------------------------------------------------------------------------------------------
-- modal message
---------------------------------------------------------------------------------------------------

local function createMessage(inst, title, text, buttons, fn, opts)
    opts = type(opts) == "table" and opts or {}
    local msg = { _inst = inst, _closed = false, _chosen = false, _buttonKeys = {}, _focusables = {} }
    local list = M.normalizeButtons(buttons)

    local function close()
        if msg._closed then return end
        msg._closed = true
        for _, key in ipairs(msg._buttonKeys) do unregisterButton(inst, key) end
        msg._buttonKeys = {}
        if msg._inputHeld then msg._inputHeld(); msg._inputHeld = false end
        msg._lease = nil
        msg._focusables = {}
        if msg._pauseHeld then msg._pauseHeld(); msg._pauseHeld = false end
        if valid(msg._host) then
            pcall(function() msg._host:RemoveFromViewport() end)
            pcall(function() msg._host:RemoveFromParent() end)
        end
        msg._host, msg._tree, msg._root = nil, nil, nil
        inst.owned[msg] = nil
    end

    function msg:close() close() end
    function msg:isOpen() return not msg._closed end

    local ok, err = pcall(function()
        local host, tree, root, herr = makeHost("PNDM_UIMessage", inst)
        if not host then error(herr) end
        msg._host, msg._tree, msg._root = host, tree, root

        local dim = mk("Border", tree)
        dim:SetBrushColor({ R = 0.01, G = 0.0, B = 0.02, A = 0.68 })
        local dslot = root:AddChildToCanvas(dim)
        dslot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
        dslot:SetOffsets(margin(0, 0, 0, 0))

        local box = mk("Border", tree)
        box:SetBrushColor({ R = 0.02, G = 0.006, B = 0.03, A = 0.98 })
        box:SetPadding(margin(24, 20, 24, 20))
        local bslot = root:AddChildToCanvas(box)
        bslot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
        bslot:SetAlignment({ X = 0.5, Y = 0.5 })
        bslot:SetPosition({ X = 0, Y = 0 })
        bslot:SetAutoSize(true)

        local vb = mk("VerticalBox", tree)
        box:SetContent(vb)
        if title ~= nil and tostring(title) ~= "" then
            addV(vb, makeText(tree, tostring(title), 30, WHITE), 12)
        end
        if text ~= nil and tostring(text) ~= "" then
            addV(vb, makeText(tree, tostring(text), 23, LIGHT, { wrap = true, minWidth = 360 }), 18)
        end
        local btnBox = mk(opts.vertical and "VerticalBox" or "HorizontalBox", tree)
        local btnW = opts.vertical and 320 or 150
        for i, b in ipairs(list) do
            local function choose()
                if msg._closed or msg._chosen then return end
                msg._chosen = true
                if type(fn) == "function" then
                    local okc, cerr = pcall(fn, b.label, i, b.value)
                    if not okc then inst:warn("message", "message callback failed: %s", tostring(cerr)) end
                end
                close()
            end
            local nb, key = makeNavButton(inst, host, b.label, btnW, 48, choose)
            if key then msg._buttonKeys[#msg._buttonKeys + 1] = key end
            if nb then addFocusable(msg, nb) end
            if opts.vertical then
                if nb then addV(btnBox, nb, 8, false, HA_CENTER) else addV(btnBox, makeText(tree, "[ " .. b.label .. " ]", 21, WHITE), 8, false, HA_CENTER) end
            else
                if nb then addH(btnBox, nb, 10) else addH(btnBox, makeText(tree, "[ " .. b.label .. " ]", 21, WHITE), 10) end
            end
        end
        addV(vb, btnBox, 0, false, HA_CENTER)

        if not addToViewport(host, finite(opts.z, 20000)) then error("AddToViewport failed") end
        pcall(function() host:SetVisibility(VIS_SELFHITINVIS) end)
        if opts.input ~= false then
            msg._inputHeld, msg._lease = holdInput(inst, host, {
                reason = "Mod UI message " .. tostring(title or ""),
                kind = "message",
                getFocusables = function() return msg._focusables end,
                activate = activateWidget,
                onBack = function() close() end,
                onLost = function() close() end,
            })
        end
        if opts.pause ~= false then msg._pauseHeld = holdPause(inst) end
    end)
    if not ok then
        inst:warn("build_message", "Mod.ui.message could not be built: %s", tostring(err))
        close()
    end

    if not msg._closed then inst.owned[msg] = true end
    return msg
end

---------------------------------------------------------------------------------------------------
-- non-title menu injection (Pause Menu: WB_GameMenu_C, Growth Screen: WB_GameOver_C)
---------------------------------------------------------------------------------------------------

local MENU_TARGETS = {
    pause = {
        label = "Pause Menu",
        classes = { "WB_GameMenu_C", "BCS_GameMenuWidget" },
        containerProps = { "ButtonBox", "MenuButtons", "NavBox" },
        buttonProps = { "SettingButton", "TrickListButton", "QuitButton", "Exit", "BackButton" },
    },
    growth = {
        label = "Growth Screen",
        classes = { "WB_GameOver_C", "BCS_GrowthScreenWidget" },
        containerProps = { "VerticalBox_StatusUpRoot", "VerticalBox_67" },
        buttonProps = { "SkipButton" },
    },
}

local menuRegistrations = {}
local menuSequence = 0
local function menuAttachedList(record)
    record.attachments = record.attachments or {}
    return record.attachments
end

local function menuWidgetIdentity(w)
    if not valid(w) then return nil end
    local addr, name = "?", "?"
    pcall(function() addr = tostring(w:GetAddress()) end)
    pcall(function() name = tostring(w:GetFullName()) end)
    return name .. "@" .. addr
end

local function menuClassIdentity(w)
    local names, paths = {}, {}
    pcall(function()
        local c = w:GetClass()
        if valid(c) then
            local ok1, n = pcall(function() return c:GetFName():ToString() end)
            if ok1 and type(n) == "string" then names[#names + 1] = n end
            local ok2, p = pcall(function() return c:GetPathName() end)
            if ok2 and type(p) == "string" then paths[#paths + 1] = p end
        end
    end)
    -- Object name is only a leaf name fallback; never use GetFullName because nested
    -- UserWidget children include their parent screen path there and would false-match.
    pcall(function()
        local n = w:GetName()
        if type(n) == "string" then names[#names + 1] = n end
    end)
    return names, paths
end

local function menuClassMatches(names, paths, kind)
    for _, n in ipairs(names) do
        if kind == "pause" then
            if n == "WB_GameMenu_C" or n == "BCS_GameMenuWidget"
                or n:match("^WB_GameMenu_C_%d+$") or n:match("^Default__WB_GameMenu_C$") then
                return true
            end
        else
            if n == "WB_GameOver_C" or n == "BCS_GrowthScreenWidget"
                or n:match("^WB_GameOver_C_%d+$") or n:match("^Default__WB_GameOver_C$") then
                return true
            end
        end
    end
    for _, p in ipairs(paths) do
        if kind == "pause" then
            if p:match("%.WB_GameMenu_C$") or p:match("%.BCS_GameMenuWidget$")
                or p:find("/Game/Bacchus/Art/UI/GameMenu/WB_GameMenu.", 1, true) then
                return true
            end
        else
            if p:match("%.WB_GameOver_C$") or p:match("%.BCS_GrowthScreenWidget$")
                or p:find("/Game/Bacchus/Art/UI/GameOver/WB_GameOver.", 1, true) then
                return true
            end
        end
    end
    return false
end

local function classifyMenuWidget(w)
    if not valid(w) then return nil end
    local okn, name = pcall(function() return w:GetName() end)
    if okn and (name == "Default__WB_GameMenu_C" or name == "Default__WB_GameOver_C") then return nil end
    local names, paths = menuClassIdentity(w)
    if menuClassMatches(names, paths, "pause") then return "pause" end
    if menuClassMatches(names, paths, "growth") then return "growth" end
    return nil
end

local function isPanel(w)
    if not valid(w) then return false end
    for _, method in ipairs({ "AddChildToCanvas", "AddChildToVerticalBox", "AddChildToHorizontalBox" }) do
        local ok, fn = pcall(function() return w[method] end)
        if ok and type(fn) == "function" then return true end
    end
    return false
end

local function findMenuContainer(widget, menuName)
    local def = MENU_TARGETS[menuName]
    for _, prop in ipairs(def.containerProps or {}) do
        local ok, candidate = pcall(function() return widget[prop] end)
        if ok and isPanel(candidate) then return candidate end
    end
    for _, prop in ipairs(def.buttonProps or {}) do
        local ok, button = pcall(function() return widget[prop] end)
        if ok and valid(button) then
            local okp, parent = pcall(function() return button:GetParent() end)
            if okp and isPanel(parent) then return parent end
        end
    end
    local okT, tree = pcall(function() return widget.WidgetTree end)
    if okT and valid(tree) then
        local okR, root = pcall(function() return tree.RootWidget end)
        if okR and isPanel(root) then return root end
        local found
        walkWidgets(root, function(w)
            if isPanel(w) and widgetClassName(w) ~= "UINavButtonBase" then found = w; return true end
            return false
        end, 0)
        if isPanel(found) then return found end
    end
    return nil
end

local function addInjectedChild(container, child)
    local cls = widgetClassName(container)
    local attempts = {}
    if cls == "CanvasPanel" then attempts[#attempts + 1] = "AddChildToCanvas" end
    if cls == "VerticalBox" then attempts[#attempts + 1] = "AddChildToVerticalBox" end
    if cls == "HorizontalBox" then attempts[#attempts + 1] = "AddChildToHorizontalBox" end
    attempts[#attempts + 1] = "AddChildToVerticalBox"
    attempts[#attempts + 1] = "AddChildToHorizontalBox"
    attempts[#attempts + 1] = "AddChildToCanvas"
    attempts[#attempts + 1] = "AddChild"
    local lastError
    for _, method in ipairs(attempts) do
        local ok, slot = pcall(function() return container[method](container, child) end)
        if ok and slot ~= nil and slot ~= false then
            return slot
        end
        if not ok then lastError = method .. ": " .. tostring(slot) end
    end
    return nil, lastError or "no child-add method succeeded"
end

local function registerMenuButton(inst, targetWidget, label, text, fontSize, handler)
    local btn, key = makeNavButton(inst, targetWidget, text, 280, 44, function()
        if inst.mod.enabled == false then return end
        local ok, err = pcall(handler)
        if not ok then inst:warn("menu_callback", "menu button '%s' handler failed: %s", tostring(label), tostring(err)) end
    end, fontSize or 18)
    return btn, key
end

local function cleanupMenuAttachment(inst, att)
    for _, key in ipairs(att.keys or {}) do
        unregisterButton(inst, key)
    end
    att.keys = {}
    if valid(att.root) then
        local ok, err = pcall(function() att.root:RemoveFromParent() end)
        if not ok then return false, tostring(err) end
    end
    att.removed = true
    return true
end

local function cleanupMenuRecord(record)
    local failure
    local list = menuAttachedList(record)
    for i = #list, 1, -1 do
        local att = list[i]
        local ok, err = cleanupMenuAttachment(record.inst, att)
        if ok then
            table.remove(list, i)
        else
            failure = failure or tostring(err)
        end
    end
    if failure then return false, failure end
    return true
end

local function removeMenuRegistration(record)
    if not record.active and #menuAttachedList(record) == 0 then return true end
    record.pendingRemoval = true
    local ok, err = cleanupMenuRecord(record)
    if not ok then return false, err end
    record.pendingRemoval = false
    record.removed = true
    if record.active then
        record.active = false
        if record.handle then record.handle.active = false end
        for i = #menuRegistrations, 1, -1 do
            if menuRegistrations[i] == record then table.remove(menuRegistrations, i) end
        end
    end
    return true
end

local function menuText(inst, value)
    if value == nil then return nil end
    local lang = inst and inst.Mod and inst.Mod.lang
    if lang and type(lang.t) == "function" then
        local ok, result = pcall(lang.t, value)
        if ok and result ~= nil then return tostring(result) end
    end
    return tostring(value)
end

local function buildMenuControlSpecs(record)
    local entry = record.entry
    local specs = {}
    if entry.kind == "button" then
        specs[#specs + 1] = { label = entry.text, onClick = function()
            local fn = record.entry.onClick
            if type(fn) == "function" then return fn() end
        end }
        return specs
    end
    if type(entry.buttons) == "table" then
        for _, b in ipairs(entry.buttons) do
            specs[#specs + 1] = { label = b.text or b.label, onClick = b.onClick }
        end
    end
    if type(entry.build) == "function" then
        local texts = {}
        local builder = {}
        function builder:button(label, fn)
            specs[#specs + 1] = { label = menuText(record.inst, label), onClick = fn }
            return self
        end
        function builder:text(str)
            texts[#texts + 1] = tostring(str or "")
            return self
        end
        local ok, err = pcall(entry.build, builder)
        if not ok then record.inst:warn("menu_section_build", "menu section '%s' build failed: %s", tostring(entry.title or record.menu), tostring(err)) end
        for _, text in ipairs(texts) do
            specs[#specs + 1] = { text = text }
        end
    end
    return specs
end

local function createMenuAttachment(inst, record, targetWidget)
    local okT, tree = pcall(function() return targetWidget.WidgetTree end)
    if not okT or not valid(tree) then return nil, "widget tree unavailable" end
    local container = findMenuContainer(targetWidget, record.menu)
    if not container then return nil, "no attachable menu container found" end
    local okRoot, root = pcall(function() return mk("Border", tree) end)
    if not okRoot or not valid(root) then return nil, "section root creation failed: " .. tostring(root) end
    pcall(function() root:SetBrushColor({ R = 0.02, G = 0.006, B = 0.03, A = 0.82 }) end)
    pcall(function() root:SetPadding(margin(12, 8, 12, 8)) end)
    local okV, box = pcall(function() return mk("VerticalBox", tree) end)
    if not okV or not valid(box) then return nil, "section box creation failed" end
    pcall(function() root:SetContent(box) end)
    local title = record.entry.title
    if title ~= nil and tostring(title) ~= "" then
        local okText, label = pcall(makeText, tree, tostring(title), 20, PINK)
        if okText and valid(label) then addV(box, label, 4) end
    end
    local attachment = { widget = targetWidget, root = root, keys = {} }
    for _, spec in ipairs(buildMenuControlSpecs(record)) do
        if spec.text ~= nil then
            local okText, label = pcall(makeText, tree, tostring(spec.text), 18, LIGHT, { wrap = true })
            if okText and valid(label) then addV(box, label, 4) end
        elseif spec.label ~= nil and spec.label ~= "" then
            local onClick = spec.onClick
            local function run()
                if inst.mod.enabled == false then return end
                if type(onClick) == "function" then onClick() end
            end
            local btn, key = registerMenuButton(inst, targetWidget, (record.menu or "menu") .. ":" .. spec.label, spec.label, 18, run)
            if btn then
                addV(box, btn, 4)
                if key then attachment.keys[#attachment.keys + 1] = key end
            else
                local okAlt, alt = pcall(makeText, tree, "[ " .. tostring(spec.label) .. " ]", 18, LIGHT)
                if okAlt and valid(alt) then addV(box, alt, 4) end
            end
        end
    end
    local slot, addErr = addInjectedChild(container, root)
    if not slot then
        cleanupMenuAttachment(inst, attachment)
        local cname = widgetClassName(container)
        local okCN, cfull = pcall(function() return container:GetFullName() end)
        return nil, "menu container refused child (" .. tostring(cname) .. " " .. tostring(okCN and cfull or "?") .. "): " .. tostring(addErr)
    end
    if widgetClassName(container) == "CanvasPanel" then
        pcall(function()
            slot:SetAnchors({ Minimum = { X = 1, Y = 1 }, Maximum = { X = 1, Y = 1 } })
            slot:SetAlignment({ X = 1, Y = 1 })
            slot:SetPosition({ X = -24, Y = -24 })
            slot:SetAutoSize(true)
        end)
    end
    return attachment
end

local function injectMenuWidget(targetWidget, menuName)
    if not valid(targetWidget) then return true end
    local active = {}
    local failed = false
    for _, record in ipairs(menuRegistrations) do
        if record.active and not record.pendingRemoval and record.menu == menuName
            and record.mod.enabled ~= false then
            active[#active + 1] = record
        end
    end
    table.sort(active, function(a, b)
        if a.entry.order ~= b.entry.order then return a.entry.order < b.entry.order end
        return a.seq < b.seq
    end)
    local targetIdentity = menuWidgetIdentity(targetWidget)
    local targetContainer = findMenuContainer(targetWidget, menuName)
    if not targetContainer then return false end
    local containerIdentity = menuWidgetIdentity(targetContainer)
    local function removeAttachment(list, att)
        for i = #list, 1, -1 do
            if list[i] == att then table.remove(list, i) end
        end
    end
    for _, record in ipairs(active) do
        local list = menuAttachedList(record)
        local existing
        for _, att in ipairs(list) do
            -- FindAllOf/NotifyOnNewObject can hand back a fresh Lua wrapper for the same
            -- underlying UObject on each scan; compare the stable object identity instead
            -- of the wrapper table so the periodic refresh never injects duplicates.
            local attIdentity = menuWidgetIdentity(att.widget)
            if attIdentity ~= nil and attIdentity == targetIdentity then existing = att; break end
        end
        local attached = false
        if existing and not existing.removed and valid(existing.root) then
            local okp, parent = pcall(function() return existing.root:GetParent() end)
            attached = okp and valid(parent) and containerIdentity ~= nil
                and menuWidgetIdentity(parent) == containerIdentity
        end
        local skipCreate = false
        if existing and not attached then
            local okClean, cleanErr = cleanupMenuAttachment(record.inst, existing)
            if okClean then
                -- Retire the stale attachment entry immediately; otherwise it stays first in
                -- record.attachments and every later refresh retires it again and appends yet
                -- another fresh control.
                removeAttachment(list, existing)
            else
                failed = true
                skipCreate = true
                record.inst:warn("menu_cleanup", "menu cleanup failed for %s: %s", tostring(record.entry and record.entry.title or record.entry.text), tostring(cleanErr))
            end
        end
        if record.pendingReplace and not skipCreate then
            local okClean, cleanErr = cleanupMenuRecord(record)
            if okClean then
                record.pendingReplace = false
            else
                failed = true
                skipCreate = true
                record.inst:warn("menu_cleanup", "menu replacement cleanup failed for %s: %s", tostring(record.entry and record.entry.title or record.entry.text), tostring(cleanErr))
            end
        end
        if not skipCreate and (not existing or existing.removed) then
            local ok, att, err = pcall(createMenuAttachment, record.inst, record, targetWidget)
            if ok and att then
                list[#list + 1] = att
            elseif not ok then
                failed = true
                record.inst:warn("menu_inject", "menu injection failed for %s: %s", tostring(record.entry and record.entry.title or record.entry.text), tostring(att))
            else
                failed = true
                record.inst:warn("menu_inject", "menu injection failed for %s: %s", tostring(record.entry and record.entry.title or record.entry.text), tostring(err))
            end
        end
    end
    return not failed
end

local menuRetryState = setmetatable({}, { __mode = "k" })

local function scheduleMenuRetry(widget, menuName, attempts)
    if not valid(widget) then return end
    local state = menuRetryState[widget]
    if not state then state = {}; menuRetryState[widget] = state end
    if state[menuName] then return end
    local delay = rawget(_G, "ExecuteWithDelay")
    if type(delay) ~= "function" then return end
    local thread = rawget(_G, "ExecuteInGameThread")
    local function schedule(remaining)
        state[menuName] = true
        delay(120, function()
            local function run()
                if not valid(widget) then state[menuName] = nil; return end
                local okV, inVp = pcall(function() return widget:IsInViewport() end)
                if not okV or inVp ~= true then state[menuName] = nil; return end
                local ok = injectMenuWidget(widget, menuName)
                if ok then
                    state[menuName] = nil
                elseif remaining > 1 then
                    state[menuName] = nil
                    schedule(remaining - 1)
                else
                    state[menuName] = nil
                end
            end
            if type(thread) == "function" then thread(run) else run() end
        end)
    end
    schedule(attempts or 40)
end

local function pruneMenuAttachments()
    for i = #menuRegistrations, 1, -1 do
        local record = menuRegistrations[i]
        if record.pendingRemoval then
            local ok = cleanupMenuRecord(record)
            if ok then
                record.pendingRemoval = false
                record.active = false
                if record.handle then record.handle.active = false end
                table.remove(menuRegistrations, i)
            end
        else
            local list = menuAttachedList(record)
            for j = #list, 1, -1 do
                local att = list[j]
                if not valid(att.widget) or not valid(att.root) then
                    local ok = cleanupMenuAttachment(record.inst, att)
                    if ok then table.remove(list, j) end
                end
            end
        end
    end
end

-- Known menu screens are remembered by stable object identity so periodic refreshes only
-- touch live target widgets. The session is scanned on registration and UserWidget
-- notifications announce later screens; it is not rescanned for the whole session.
local menuTargets = setmetatable({}, { __mode = "v" })

local function refreshMenuTargets(scanAll)
    pruneMenuAttachments()
    local seen = {}
    local function consider(w, kind)
        if not valid(w) then return end
        local identity = menuWidgetIdentity(w)
        local key = identity or w
        if seen[key] then return end
        -- Classify by class name before asking whether this instance is in viewport;
        -- unrelated widgets never receive per-widget viewport reflection.
        kind = kind or classifyMenuWidget(w)
        if not kind then return end
        if identity ~= nil then menuTargets[identity] = w end
        seen[key] = true
        -- A widget is classifiable as soon as the object exists, before Construct has built
        -- its tree and before the game adds it to the viewport. Attaching then produces a
        -- control on a hidden/stale instance that Construct may immediately discard, so wait
        -- for the live screen instead. The remembered target is re-checked on later ticks
        -- and is also caught by the UserWidget notification if it appears later.
        local okV, inViewport = pcall(function() return w:IsInViewport() end)
        if not okV or inViewport ~= true then return end
        if not injectMenuWidget(w, kind) then scheduleMenuRetry(w, kind, 40) end
    end
    local stale = {}
    for identity, w in pairs(menuTargets) do
        if valid(w) then
            consider(w)
        else
            stale[#stale + 1] = identity
        end
    end
    for _, identity in ipairs(stale) do menuTargets[identity] = nil end
    if not scanAll then return end
    local find = rawget(_G, "FindAllOf")
    if type(find) == "function" then
        for _, def in pairs(MENU_TARGETS) do
            for _, className in ipairs(def.classes) do
                local ok, list = pcall(find, className)
                if ok and type(list) == "table" then
                    for _, w in ipairs(list) do consider(w) end
                end
            end
        end
    end
end

-- Re-check known live menu screens while at least one registration exists. This re-attaches
-- a control after the game rebuilds a container (e.g. Construct on reopen) and catches a
-- remembered screen once it enters the viewport, without a full-session widget scan.
local menuTickScheduled = false
local menuTickCount = 0
local MENU_DISCOVERY_EVERY = 4
local function scheduleMenuTick()
    if menuTickScheduled then return end
    local delay = rawget(_G, "ExecuteWithDelay")
    if type(delay) ~= "function" then return end
    menuTickScheduled = true
    delay(500, function()
        menuTickScheduled = false
        if #menuRegistrations == 0 then return end
        menuTickCount = menuTickCount + 1
        local discover = menuTickCount % MENU_DISCOVERY_EVERY == 0
        local thread = rawget(_G, "ExecuteInGameThread")
        local function run()
            refreshMenuTargets(discover)
            scheduleMenuTick()
        end
        if type(thread) == "function" then thread(run) else run() end
    end)
end

local function ensureMenuWatcher()
    if rawget(_G, "__PNDM_UI_MENU_WATCH") == true then return true end
    local reg = rawget(_G, "NotifyOnNewObject")
    if type(reg) ~= "function" then return false end
    local ok, id = pcall(reg, "/Script/UMG.UserWidget", function(obj)
        -- Construction announces the object before its tree exists and before the game adds it
        -- to the screen. Classify by class name before asking IsInViewport so unrelated
        -- UserWidgets never receive per-widget viewport reflection. Remember target screens
        -- even while hidden so periodic refreshes inject them once they are live.
        local kind = classifyMenuWidget(obj)
        if not kind then return end
        local identity = menuWidgetIdentity(obj)
        if identity ~= nil then menuTargets[identity] = obj end
        local okV, inViewport = pcall(function() return obj:IsInViewport() end)
        if not okV or inViewport ~= true then return end
        pruneMenuAttachments()
        if not injectMenuWidget(obj, kind) then scheduleMenuRetry(obj, kind, 40) end
    end)
    if ok then rawset(_G, "__PNDM_UI_MENU_WATCH", true) end
    return ok, id
end

function M.normalizeMenuEntry(kind, opts)
    if kind ~= "button" and kind ~= "section" then return nil, "unsupported menu entry" end
    if type(opts) ~= "table" then return nil, "options must be a table" end
    local label = opts.text or opts.title
    if kind == "button" then
        if type(label) ~= "string" or label == "" then return nil, "text/title must be a non-empty string" end
        if type(opts.onClick) ~= "function" then return nil, "onClick must be a function" end
    else
        if label ~= nil and (type(label) ~= "string" or label == "") then return nil, "text/title must be a non-empty string" end
        if opts.buttons ~= nil and type(opts.buttons) ~= "table" then return nil, "buttons must be an array" end
        if opts.build ~= nil and type(opts.build) ~= "function" then return nil, "build must be a function" end
        if label == nil and opts.buttons == nil and opts.build == nil then
            return nil, "section needs a title, buttons or build"
        end
    end
    local order = tonumber(opts.order) or 0
    if order ~= order or order == math.huge or order == -math.huge then order = 0 end
    local entry = { kind = kind, order = order }
    if label ~= nil then entry.text = tostring(label); entry.title = tostring(label) end
    if kind == "button" then
        entry.onClick = opts.onClick
    else
        entry.buttons = opts.buttons
        entry.build = opts.build
    end
    return entry
end

-- @private Test-only teardown for menu injection state (used by tests/test_menu_hooks.lua).
-- It forcibly cleans all registrations and resets module caches; not a public API contract.
function M._resetMenuInjection()
    local failure
    for i = #menuRegistrations, 1, -1 do
        local rec = menuRegistrations[i]
        rec.pendingRemoval = true
        local ok, err = cleanupMenuRecord(rec)
        if ok then
            rec.pendingRemoval = false
            rec.active = false
            if rec.handle then rec.handle.active = false end
            table.remove(menuRegistrations, i)
        else
            failure = failure or tostring(err)
        end
    end
    if #menuRegistrations > 0 then
        return false, failure or "menu cleanup failed"
    end
    menuRegistrations = {}
    menuTargets = setmetatable({}, { __mode = "v" })
    menuRetryState = setmetatable({}, { __mode = "k" })
    menuTickCount = 0
    rawset(_G, "__PNDM_UI_MENU_WATCH", nil)
    return true
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------

function M.forMod(m, api, Mod)
    local inst = { mod = m, id = m.id, api = api, Mod = Mod, alive = ownership.aliveFn(m), warned = {}, buttons = {}, owned = {}, sub = nil }

    function inst:warn(key, fmt, ...)
        if self.warned[key] then return end
        self.warned[key] = true
        local logger = self.Mod and self.Mod.log
        if logger and type(logger.warn) == "function" then
            local ok = pcall(logger.warn, fmt, ...)
            if ok then return end
        end
        local ok, s = pcall(string.format, tostring(fmt), ...)
        log.modWarn(self.id, "%s", ok and s or tostring(fmt))
    end

    local U = {}
    local function enabled() return inst.alive() end

    -- Mod.ui.panel{ title=, x=, y=, width=, height=, hidden=, pause=, input=, z= } -> panel object
    function U.panel(opts)
        local p = createPanel(inst, opts)
        if not enabled() then p:destroy() end
        return p
    end

    -- Title entries are registered through the title menu's injected adapter. The title menu
    -- owns widget construction and dispatch; callbacks are protected at that boundary.
    U.title = {}
    local function addTitleEntry(kind, opts)
        if not enabled() then return false, "mod disabled" end
        local entry, err = M.normalizeTitleEntry(kind, opts)
        if not entry then inst:warn("title_entry", "Mod.ui.title registration rejected: %s", tostring(err)); return false, err end
        entry.modId = inst.id
        local lang = inst.Mod and inst.Mod.lang
        local function localize(value)
            if value == nil then return nil end
            if lang and type(lang.t) == "function" then
                local okText, result = pcall(lang.t, value)
                if okText and result ~= nil then return tostring(result) end
            end
            return tostring(value)
        end
        entry.text, entry.title = localize(entry.text), localize(entry.title)
        if kind == "screen" then
            local build = entry.build
            entry.onClick = function()
                if not enabled() then return end
                local panel = U.panel({ title = entry.title })
                panel:button("Back", function() panel:destroy() end)
                local okBuild, buildErr = pcall(build, panel)
                if not okBuild then
                    inst:warn("title_screen_build", "title screen '%s' failed: %s", entry.title, tostring(buildErr))
                    panel:destroy()
                end
            end
        else
            local callback = entry.onClick
            entry.onClick = function()
                if enabled() then callback() end
            end
        end
        -- onTitleScreen may run again for a replacement title widget. Reuse an existing
        -- registration with the same mod, kind, displayed label and order instead of duplicating it.
        for _, record in ipairs(inst.titleEntries or {}) do
            if record.active and record.entry.kind == entry.kind and record.entry.order == entry.order
                and (record.entry.kind == "screen" and record.entry.title == entry.title
                    or record.entry.kind == "button" and record.entry.text == entry.text) then
                -- keep the registration (and its place in the list) but use the newest callback
                record.entry.onClick = entry.onClick
                refreshTitleAdapter()
                return true, record.handle
            end
        end
        inst.titleEntries = inst.titleEntries or {}
        local record = { entry = entry, mod = inst.mod, alive = inst.alive, active = true }
        local handle = { active = true }
        function handle:off()
            if not self.active then return false end
            self.active, record.active = false, false
            removeTitleRecord(record)
            local ok, err = refreshTitleAdapter()
            if not ok then ownership.failed(inst.mod, "title registration", err); return false, err end
            return true
        end
        function handle:isActive() return self.active end
        record.handle = handle
        inst.titleEntries[#inst.titleEntries + 1] = record
        titleRegistrations[#titleRegistrations + 1] = record
        ownership.defer(m, "title registration", function()
            if not record.active then return end
            record.active, handle.active = false, false
            removeTitleRecord(record)
            return refreshTitleAdapter()
        end)
        refreshTitleAdapter()
        return true, handle
    end
    function U.title.addButton(opts) return addTitleEntry("button", opts) end
    function U.title.addScreen(opts) return addTitleEntry("screen", opts) end
    function U.title.getWidget() return enabled() and M.getTitleWidget() or nil end

    function U.title.customize(opts)
        if not enabled() then return false, "mod disabled" end
        if type(opts) ~= "table" then return false, "customize expects an options table" end
        if opts.overlay ~= nil and type(opts.overlay) ~= "function" then
            return false, "overlay must be a function"
        end
        if opts.onShow ~= nil and type(opts.onShow) ~= "function" then
            return false, "onShow must be a function"
        end
        if opts.onHide ~= nil and type(opts.onHide) ~= "function" then
            return false, "onHide must be a function"
        end
        if opts.hideButtons ~= nil and type(opts.hideButtons) ~= "table" then
            return false, "hideButtons must be an array of button property names"
        end

        local rec = { active = true, mod = m, alive = inst.alive, opts = opts, undo = {} }
        local handle = { active = true }

        local function cleanupCustom()
            local errors = {}
            for i = #rec.undo, 1, -1 do
                local fn = rec.undo[i]
                rec.undo[i] = nil
                local ok, err = ownership.run(fn)
                if not ok then errors[#errors + 1] = err end
            end
            if opts.onHide then pcall(opts.onHide) end
            if #errors > 0 then return false, table.concat(errors, "; ") end
            return true
        end

        function rec.apply(widget)
            if not rec.active or not enabled() or not valid(widget) then return end
            if rec.appliedWidget == widget then return end
            cleanupCustom()
            rec.appliedWidget = widget

            if type(opts.background) == "string" and opts.background ~= "" then
                local bg = opts.background
                local lower = bg:lower()
                local isVideo = lower:match("%.mp4$") or lower:match("%.wmv$") or lower:match("%.mov$")
                    or lower:match("%.webm$") or lower:match("%.mkv$")
                if isVideo and inst.Mod and inst.Mod.media and type(inst.Mod.media.replace) == "function" then
                    local ok, _, err = pcall(inst.Mod.media.replace, "Title", bg)
                    if ok then
                        rec.undo[#rec.undo + 1] = function()
                            pcall(inst.Mod.media.restore, "Title")
                        end
                    else
                        inst:warn("title_custom_bg", "title background video failed: %s", tostring(err))
                    end
                elseif inst.Mod and inst.Mod.assets and type(inst.Mod.assets.texture) == "function" then
                    local tex, terr = inst.Mod.assets.texture(bg)
                    if valid(tex) then
                        local okTree, tree = pcall(function() return widget.WidgetTree end)
                        local okRoot, root = pcall(function() return tree and tree.RootWidget end)
                        if okTree and okRoot and valid(tree) and valid(root) then
                            local imgClass = StaticFindObject and StaticFindObject("/Script/UMG.Image")
                            if imgClass and type(tree.ConstructWidget) == "function" then
                                local okImg, img = pcall(function() return tree:ConstructWidget(imgClass, "PNDM_CustomTitleBG") end)
                                if okImg and valid(img) then
                                    pcall(function() img:SetBrushFromTexture(tex, false) end)
                                    local okSlot, slot = pcall(function() return root:AddChildToCanvas(img) end)
                                    if okSlot and valid(slot) then
                                        pcall(function()
                                            slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
                                            slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
                                            slot:SetZOrder(0)
                                        end)
                                    end
                                    rec.undo[#rec.undo + 1] = function()
                                        if valid(img) then pcall(function() img:RemoveFromParent() end) end
                                    end
                                end
                            end
                        end
                    else
                        inst:warn("title_custom_bg", "title background image failed: %s", tostring(terr))
                    end
                end
            end

            if type(opts.music) == "string" and opts.music ~= ""
                and inst.Mod and inst.Mod.audio and type(inst.Mod.audio.playFile) == "function" then
                local okAud, snd = pcall(inst.Mod.audio.playFile, opts.music, { bus = "music", loop = true })
                if okAud and snd then
                    rec.undo[#rec.undo + 1] = function()
                        if valid(snd) and type(snd.Stop) == "function" then pcall(function() snd:Stop() end) end
                    end
                end
            end

            if type(opts.versionText) == "string" then
                local okVer, verWidget = pcall(function() return widget.Version end)
                if okVer and valid(verWidget) then
                    local okOld, oldText = pcall(function() return verWidget:GetText():ToString() end)
                    local FText = rawget(_G, "FText")
                    local txt = (type(FText) == "function") and FText(opts.versionText) or opts.versionText
                    pcall(function() verWidget:SetText(txt) end)
                    if okOld and type(oldText) == "string" then
                        rec.undo[#rec.undo + 1] = function()
                            if valid(verWidget) then
                                local t = (type(FText) == "function") and FText(oldText) or oldText
                                pcall(function() verWidget:SetText(t) end)
                            end
                        end
                    end
                end
            end

            if type(opts.hideButtons) == "table" then
                for _, propName in ipairs(opts.hideButtons) do
                    if type(propName) == "string" and propName ~= "" then
                        local okBtn, btn = pcall(function() return widget[propName] end)
                        if okBtn and valid(btn) then
                            local okVis, prevVis = pcall(function() return btn:GetVisibility() end)
                            pcall(function() btn:SetVisibility(2) end) -- ESlateVisibility::Collapsed
                            rec.undo[#rec.undo + 1] = function()
                                if valid(btn) then
                                    pcall(function() btn:SetVisibility(okVis and prevVis or 0) end)
                                end
                            end
                        end
                    end
                end
            end

            if opts.overlay then
                local panel = U.panel({ title = opts.title or (inst.mod.name or inst.id), z = opts.z or 55 })
                rec.undo[#rec.undo + 1] = function()
                    if panel and not panel:isDestroyed() then panel:destroy() end
                end
                local okOv, ovErr = pcall(opts.overlay, panel, widget)
                if not okOv then
                    inst:warn("title_custom_overlay", "title overlay failed: %s", tostring(ovErr))
                end
            end

            if opts.onShow then
                local okSh, shErr = pcall(opts.onShow, widget)
                if not okSh then
                    inst:warn("title_custom_onShow", "title onShow failed: %s", tostring(shErr))
                end
            end
        end

        function handle:off()
            if not self.active then return false end
            self.active, rec.active = false, false
            for i = #titleCustomizations, 1, -1 do
                if titleCustomizations[i] == rec then table.remove(titleCustomizations, i) end
            end
            for i = #(inst.titleCustomizations or {}), 1, -1 do
                if inst.titleCustomizations[i] == rec then table.remove(inst.titleCustomizations, i) end
            end
            local ok, err = cleanupCustom()
            if not ok then ownership.failed(inst.mod, "title customization", err); return false, err end
            return true
        end

        function handle:isActive() return self.active end
        rec.handle = handle
        inst.titleCustomizations = inst.titleCustomizations or {}
        inst.titleCustomizations[#inst.titleCustomizations + 1] = rec
        titleCustomizations[#titleCustomizations + 1] = rec

        ownership.defer(m, "title customization", function()
            if handle.active then return handle:off() end
        end)

        local w = M.getTitleWidget()
        if w then rec.apply(w) end
        return true, handle
    end

    function U.title.restore()
        local count = 0
        for i = #(inst.titleCustomizations or {}), 1, -1 do
            local h = inst.titleCustomizations[i].handle
            if h.active and h:off() then count = count + 1 end
        end
        return true, count
    end

    -- Non-title menus: Mod.ui.pause / Mod.ui.growth addButton/addSection.
    -- Registrations are owned by the mod (core.ownership reverse cleanup) and injected into
    -- live WB_GameMenu_C / WB_GameOver_C widget trees through the shared menu watcher.
    local function addMenuEntry(menuName, kind, opts)
        if not enabled() then return false, "mod disabled" end
        local entry, err = M.normalizeMenuEntry(kind, opts)
        if not entry then
            inst:warn("menu_entry:" .. tostring(menuName), "%s %s registration rejected: %s", tostring(menuName), tostring(kind), tostring(err))
            return false, err
        end
        entry.modId = inst.id
        entry.menu = menuName
        if entry.text ~= nil then entry.text = menuText(inst, entry.text) end
        if entry.title ~= nil then entry.title = menuText(inst, entry.title) end
        if kind == "section" and type(entry.buttons) == "table" then
            local list = {}
            for i, b in ipairs(entry.buttons) do
                if type(b) ~= "table" then return false, "buttons[" .. i .. "] must be a table" end
                local label = b.text or b.title
                if type(label) ~= "string" or label == "" then return false, "buttons[" .. i .. "] needs text" end
                if type(b.onClick) ~= "function" then return false, "buttons[" .. i .. "] needs onClick" end
                list[i] = { text = menuText(inst, label), onClick = b.onClick }
            end
            entry.buttons = list
        end
        inst.menuEntries = inst.menuEntries or {}
        for _, record in ipairs(inst.menuEntries) do
            local sameKind = record.entry.kind == entry.kind and record.entry.order == entry.order
            local sameLabel = (kind == "button" and record.entry.text == entry.text)
                or (kind == "section" and record.entry.title == entry.title)
            if record.active and not record.pendingRemoval and record.menu == menuName and sameKind and sameLabel then
                record.entry.onClick = entry.onClick
                if kind == "button" then
                    return true, record.handle
                end
                record.entry.buttons = entry.buttons
                record.entry.build = entry.build
                local okClean, cleanErr = cleanupMenuRecord(record)
                if not okClean then
                    record.pendingReplace = true
                    ownership.failed(m, "menu registration", cleanErr)
                else
                    record.pendingReplace = false
                end
                ensureMenuWatcher()
                refreshMenuTargets(true)
                scheduleMenuTick()
                return true, record.handle
            end
        end
        menuSequence = menuSequence + 1
        local record = {
            active = true, menu = menuName, entry = entry, mod = m, inst = inst,
            seq = menuSequence, attachments = {},
        }
        local handle = { active = true, menu = menuName, kind = kind }
        function handle:off()
            if not self.active then return false end
            local ok, removeErr = removeMenuRegistration(record)
            if not ok then ownership.failed(inst.mod, "menu registration", removeErr); return false, removeErr end
            return true
        end
        function handle:isActive() return self.active end
        record.handle = handle
        inst.menuEntries[#inst.menuEntries + 1] = record
        menuRegistrations[#menuRegistrations + 1] = record
        ownership.defer(m, "menu registration", function()
            if not record.active then return end
            local ok, removeErr = removeMenuRegistration(record)
            if not ok then return false, removeErr end
        end)
        ensureMenuWatcher()
        refreshMenuTargets(true)
        scheduleMenuTick()
        return true, handle
    end

    local function makeMenuNamespace(menuName)
        local ns = {}
        function ns.addButton(opts) return addMenuEntry(menuName, "button", opts) end
        function ns.addSection(opts) return addMenuEntry(menuName, "section", opts) end
        function ns.getWidget()
            if not enabled() then return nil end
            local find = rawget(_G, "FindAllOf")
            if type(find) == "function" then
                for _, className in ipairs(MENU_TARGETS[menuName].classes) do
                    local ok, list = pcall(find, className)
                    if ok and type(list) == "table" then
                        for _, w in ipairs(list) do
                            if classifyMenuWidget(w) == menuName and valid(w) then
                                local okV, inVp = pcall(function() return w:IsInViewport() end)
                                if okV and inVp == true then return w end
                            end
                        end
                    end
                end
            end
            return nil
        end
        return ns
    end
    U.pause = makeMenuNamespace("pause")
    U.growth = makeMenuNamespace("growth")

    -- Mod.ui.subtitle(text, seconds=4): bottom-centre subtitle, replaced by the next call.
    function U.subtitle(text, seconds)
        if not enabled() then return false end
        text = tostring(text or "")
        if text == "" then return false end
        if #text > 500 then text = text:sub(1, 497) .. "..." end
        local secs = M.clampSeconds(seconds, 4)
        local sub = inst.sub
        if sub and not valid(sub.host) then destroySubtitle(inst); sub = nil end
        if sub then
            local okv, inVp = pcall(function() return sub.host:IsInViewport() end)
            if okv and not inVp then addToViewport(sub.host, 9998) end
        end
        if not sub then
            local ok, s, err = pcall(buildSubtitle, inst)
            if not ok then sub, err = nil, s else sub = inst.sub or s end
            if not sub then
                inst:warn("subtitle", "Mod.ui.subtitle unavailable: %s", tostring(err))
                return false
            end
        end
        if sub.timer and sub.timer.cancel then pcall(sub.timer.cancel, sub.timer) end
        setText(sub.label, text)
        pcall(function() sub.border:SetVisibility(VIS_VISIBLE) end)
        pcall(function() if valid(sub.host) then sub.host:SetVisibility(VIS_HITINVIS) end end)
        sub.token = (sub.token or 0) + 1
        local token = sub.token
        local function hide()
            if not inst.sub or inst.sub.token ~= token then return end
            pcall(function() if valid(sub.border) then sub.border:SetVisibility(VIS_COLLAPSED) end end)
        end
        local ms = math.max(50, math.floor(secs * 1000))
        local timer = Mod and Mod.timer
        if timer and type(timer.after) == "function" then
            sub.timer = timer.after(ms, hide)
        else
            local d = rawget(_G, "ExecuteWithDelay")
            if type(d) == "function" then d(ms, hide) end
        end
        return true
    end

    -- Mod.ui.confirmSpend{ cost, title?, text?, onConfirm(cost)?, onCancel(reason)? } (1.4.0): asks "spend N coins?",
    -- re-checks the balance when Confirm is clicked (it may have changed), then deducts the cost and calls
    -- onConfirm.  Returns true, modalHandle when the prompt was shown, otherwise false, err (also reported to onCancel).
    function U.confirmSpend(opts)
        if type(opts) ~= "table" then return false, "confirmSpend expects a table" end
        local cost = opts.cost
        if type(cost) ~= "number" or cost ~= cost or cost < 0 or cost ~= math.floor(cost) then
            return false, "cost must be a whole number >= 0"
        end
        local function cancel(reason) if type(opts.onCancel) == "function" then pcall(opts.onCancel, reason) end end
        local player = inst.Mod and inst.Mod.game and inst.Mod.game.player
        if not (player and player.getCoins and player.addCoins) then return false, "coins API unavailable" end
        local balance = player.getCoins()
        if type(balance) ~= "number" then return false, "coins unavailable (game not ready)" end
        if balance < cost then cancel("not enough coins"); return false, "not enough coins" end
        local title = opts.title or "Confirm"
        local text = opts.text or string.format("Spend %d coins?", cost)
        local confirmLabel = opts.confirmLabel or "Confirm"
        local cancelLabel = opts.cancelLabel or "Cancel"
        local handle = U.message(title, text, { confirmLabel, cancelLabel }, function(_, index)
            if index ~= 1 then cancel("cancelled"); return end
            local now = player.getCoins()
            if type(now) ~= "number" or now < cost then cancel("not enough coins"); return end
            local ok, err = player.addCoins(-cost)
            if not ok then cancel(tostring(err)); return end
            if type(opts.onConfirm) == "function" then pcall(opts.onConfirm, cost) end
        end, { pause = opts.pause ~= false, input = opts.input ~= false, z = opts.z })
        return true, handle
    end

    -- Mod.ui.spendPrompt(opts): alias/enhanced form of confirmSpend returning true, modalHandle or false, err.
    function U.spendPrompt(opts)
        return U.confirmSpend(opts)
    end

    -- Mod.ui.banner(opts_or_text, seconds?): top-centre non-blocking banner with auto-hide.
    function U.banner(opts, seconds)
        if not enabled() then
            local closed = { _closed = true }
            function closed:close() end
            function closed:hide() end
            function closed:isOpen() return false end
            function closed:isVisible() return false end
            return closed
        end
        if type(opts) ~= "table" then
            opts = { text = tostring(opts or ""), seconds = seconds }
        elseif seconds ~= nil and opts.seconds == nil then
            opts = { title = opts.title, text = opts.text, seconds = seconds, zOrder = opts.zOrder, z = opts.z, y = opts.y,
                titleColor = opts.titleColor, textColor = opts.textColor, backgroundColor = opts.backgroundColor }
        end
        return createBanner(inst, opts)
    end

    -- Mod.ui.confirm(opts_or_title, text?, onConfirm?, onCancel?): two-button confirmation modal.
    function U.confirm(optsOrTitle, text, onConfirm, onCancel)
        if not enabled() then
            local closed = { _closed = true }
            function closed:close() end
            function closed:isOpen() return false end
            return closed
        end
        local opts
        if type(optsOrTitle) == "table" then
            opts = optsOrTitle
        else
            opts = { title = optsOrTitle, text = text, onConfirm = onConfirm, onCancel = onCancel }
        end
        local title = opts.title or "Confirm"
        local body = opts.text or ""
        local confirmLabel = opts.confirmLabel or "Confirm"
        local cancelLabel = opts.cancelLabel or "Cancel"
        return createMessage(inst, title, body, { confirmLabel, cancelLabel }, function(_, index)
            if index == 1 then
                if type(opts.onConfirm) == "function" then pcall(opts.onConfirm) end
            else
                if type(opts.onCancel) == "function" then pcall(opts.onCancel, "cancelled") end
            end
        end, { pause = opts.pause ~= false, input = opts.input ~= false, z = opts.z })
    end

    -- Mod.ui.choiceModal(opts): modal dialog with a list of choices (vertical layout).
    function U.choiceModal(opts)
        if not enabled() then
            local closed = { _closed = true }
            function closed:close() end
            function closed:isOpen() return false end
            return closed
        end
        opts = type(opts) == "table" and opts or {}
        local choices = type(opts.choices) == "table" and opts.choices or {}
        local buttons = {}
        for i, c in ipairs(choices) do buttons[i] = c end
        local cancelIdx = nil
        if type(opts.cancelLabel) == "string" and opts.cancelLabel ~= "" then
            buttons[#buttons + 1] = { label = opts.cancelLabel, value = "__cancel__" }
            cancelIdx = #buttons
        elseif opts.cancel == true then
            buttons[#buttons + 1] = { label = "Cancel", value = "__cancel__" }
            cancelIdx = #buttons
        end
        local onSelect = opts.onSelect or opts.onChoice
        return createMessage(inst, opts.title or "Choose", opts.text or "", buttons, function(label, index, value)
            if cancelIdx and index == cancelIdx then
                if type(opts.onCancel) == "function" then pcall(opts.onCancel, "cancelled") end
                return
            end
            if type(onSelect) == "function" then pcall(onSelect, label, index, value) end
        end, { pause = opts.pause ~= false, input = opts.input ~= false, vertical = true, z = opts.z })
    end

    -- Mod.ui.settingsPanel(opts_or_path): builds a panel from a JSON settings spec (mod.json or custom JSON).
    function U.settingsPanel(opts)
        if type(opts) == "string" then opts = { path = opts } end
        opts = type(opts) == "table" and opts or {}

        local rawSpec = opts.json or opts.settings
        if rawSpec == nil then
            local relPath = opts.path or "mod.json"
            if type(relPath) ~= "string" or relPath == "" or relPath:find("%.%.") then
                return nil, "invalid settings path"
            end
            local fs = inst.api and inst.api.fs
            if not (fs and type(fs.read) == "function") then
                return nil, "filesystem unavailable to read " .. relPath
            end
            local fullPath = relPath
            if not relPath:match("^[/\\]") and not relPath:match("^%a:[/\\]") then
                fullPath = (inst.mod.dir or "") .. relPath
            end
            local content, rerr = fs.read(fullPath)
            if not content then return nil, "cannot read " .. relPath .. ": " .. tostring(rerr) end
            rawSpec = content
        end

        local initialValues = {}
        if type(opts.values) == "table" then
            for k, v in pairs(opts.values) do initialValues[k] = v end
        end
        local cfg = inst.Mod and inst.Mod.config
        if opts.useConfig ~= false and cfg and type(cfg.get) == "function" then
            local parsedPreview = M.parseSettingsSpec(rawSpec)
            if parsedPreview then
                for _, def in ipairs(parsedPreview.defs) do
                    if initialValues[def.key] == nil then
                        local okG, v = pcall(cfg.get, def.key)
                        if okG and v ~= nil then initialValues[def.key] = v end
                    end
                end
            end
        end

        local spec, perr = M.parseSettingsSpec(rawSpec, initialValues)
        if not spec then
            inst:warn("settings_panel", "Mod.ui.settingsPanel failed: %s", tostring(perr))
            return nil, perr
        end

        local values = spec.values
        local panel = U.panel({
            title = opts.title or spec.title or ((inst.mod.name or inst.id) .. " Settings"),
            x = opts.x, y = opts.y, width = opts.width, height = opts.height,
            hidden = opts.hidden, visible = opts.visible,
            input = opts.input, pause = opts.pause, z = opts.z,
            buttonBackground = opts.buttonBackground, buttonColor = opts.buttonColor,
            buttonTint = opts.buttonTint, buttonHoverTint = opts.buttonHoverTint,
            background = opts.background, frame = opts.frame,
            titleColor = opts.titleColor, titlePlacement = opts.titlePlacement,
            titleAlign = opts.titleAlign, titlePadding = opts.titlePadding,
        })

        local function applyChange(def, newVal)
            local okC, coerced, cerr = settingsMod.coerce(def, newVal)
            if not okC then return false, cerr end
            values[def.key] = coerced
            if opts.persist ~= false and cfg and type(cfg.set) == "function" then
                pcall(cfg.set, def.key, coerced)
            end
            if type(opts.onChange) == "function" then
                local okCb, cbErr = pcall(opts.onChange, def.key, coerced, values)
                if not okCb then inst:warn("settings_onChange", "settingsPanel onChange failed: %s", tostring(cbErr)) end
            end
            return true, coerced
        end

        local function rebuildRows()
            local st = panel._state
            if st.destroyed then return end
            st.rows = {}
            st.nextId = 1
            for _, def in ipairs(spec.defs) do
                local cur = values[def.key]
                if def.type == "bool" then
                    panel:checkbox(def.label, cur == true, function(v) applyChange(def, v) end)
                elseif def.type == "number" then
                    panel:slider(def.label, def.min or 0, def.max or 100, cur, function(v) applyChange(def, v) end, def.step)
                elseif def.type == "choice" then
                    panel:button(def.label .. ": " .. tostring(cur), function()
                        local idx = 1
                        for i, c in ipairs(def.choices) do
                            if c == values[def.key] then idx = i; break end
                        end
                        local nextChoice = def.choices[(idx % #def.choices) + 1]
                        applyChange(def, nextChoice)
                        rebuildRows()
                    end)
                else
                    panel:text(def.label .. ": " .. tostring(cur))
                end
            end
            if opts.showReset ~= false and #spec.defs > 0 then
                panel:button("Reset Defaults", function()
                    panel:resetDefaults()
                end)
            end
            if opts.showClose ~= false then
                panel:button("Close", function()
                    panel:destroy()
                end)
            end
        end

        function panel:getValues()
            local copy = {}
            for k, v in pairs(values) do copy[k] = v end
            return copy
        end

        function panel:setValue(key, val)
            for _, def in ipairs(spec.defs) do
                if def.key == key then
                    local ok, res = applyChange(def, val)
                    if ok then rebuildRows() end
                    return ok, res
                end
            end
            return false, "unknown setting key: " .. tostring(key)
        end

        function panel:resetDefaults()
            for _, def in ipairs(spec.defs) do
                applyChange(def, def.default)
            end
            if type(opts.onReset) == "function" then
                pcall(opts.onReset, values)
            end
            rebuildRows()
            return true
        end

        rebuildRows()
        return panel
    end

    -- Mod.ui.message(title, text, buttons, fn, opts?): modal message; fn(label, index, value) runs on click.
    -- message(title, text, fn) is accepted as a shortcut for a single OK button.
    function U.message(title, text, buttons, fn, opts)
        if not enabled() then
            local closed = { _closed = true }
            function closed:close() end
            function closed:isOpen() return false end
            return closed
        end
        if type(buttons) == "function" and fn == nil then buttons, fn = nil, buttons end
        return createMessage(inst, title, text, buttons, fn, opts)
    end

    function U.closeAll()
        for i = #(inst.titleEntries or {}), 1, -1 do
            local handle = inst.titleEntries[i].handle
            if handle.active then handle:off() end
        end
        inst.titleEntries = {}
        for i = #(inst.menuEntries or {}), 1, -1 do
            local handle = inst.menuEntries[i].handle
            if handle and handle.active then handle:off() end
        end
        inst.menuEntries = {}
        for obj in pairs(inst.owned) do
            if obj and type(obj.destroy) == "function" then pcall(obj.destroy, obj) end
            if obj and not obj.destroy and type(obj.close) == "function" then pcall(obj.close, obj) end
        end
        inst.owned = {}
        local pool = inst._bannerPool
        inst._bannerPool = {}
        if type(pool) == "table" then
            for i = #pool, 1, -1 do
                destroyBannerEntry(pool[i])
            end
        end
        inst._cachedWorld = nil
        inst._cachedPC = nil
        destroySubtitle(inst)
    end

    m.cleanups = type(m.cleanups) == "table" and m.cleanups or {}
    m.cleanups[#m.cleanups + 1] = U.closeAll

    return U
end

function M.setBrushSolidColor(style, state, color)
    return setBrushColor(style, state, color, true)
end
M.applyButtonStyle = applyButtonStyle
M.applyButtonText = applyButtonText
M.styleNavButton = styleNavButton
M.makeNavButton = makeNavButton

M.PATHS = PATHS
return M
