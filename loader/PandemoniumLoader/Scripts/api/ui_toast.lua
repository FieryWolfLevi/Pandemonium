-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.ui_toast: Mod.ui.toast(text, seconds). A small UMG overlay (top right), added to the viewport with a high
-- Z order. Works on the title screen and in battle. Fails soft: if the overlay cannot be built the text goes to the log.
local log = require("core.log")
local queueLib = require("api.toast_queue")

local M = {}
local Q = queueLib.new(5)
local S = { widget = nil, vbox = nil, tree = nil, font = nil, gen = 0 }

local function valid(o)
    if o == nil or type(o) ~= "userdata" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function now() return os.clock() end

local function mk(class, outer)
    local c = StaticFindObject("/Script/UMG." .. class)
    if not valid(c) then error("class not found: " .. class) end
    local w = StaticConstructObject(c, outer)
    if not valid(w) then error("construct failed: " .. class) end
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
    for _, tb in ipairs(FindAllOf("TextBlock") or {}) do
        if valid(tb) then
            local ok2, o = pcall(function() return tb.Font.FontObject end)
            if ok2 and valid(o) then fontAsset = o; return o end
        end
    end
    return nil
end

local function applyFont(tb, size, typeface)
    local fo = gameFontObject()
    pcall(function()
        local f = tb.Font
        if fo ~= nil then f.FontObject = fo end
        f.TypefaceFontName = FName(typeface or "Default")
        f.Size = size
    end)
    pcall(function() tb:SetFont(tb.Font) end)
end

local function build()
    local WBL = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local cls = StaticFindObject("/Script/UMG.UserWidget")
    local pc = FindFirstOf("PlayerController")
    local w = WBL:Create(FindFirstOf("World"), cls, pc)
    if not valid(w) then error("widget create failed") end
    local tree = StaticConstructObject(StaticFindObject("/Script/UMG.WidgetTree"), w, FName("PNDM_ToastTree"))
    w.WidgetTree = tree
    local root = mk("CanvasPanel", tree)
    tree.RootWidget = root
    local vbox = mk("VerticalBox", tree)
    local slot = root:AddChildToCanvas(vbox)
    slot:SetAnchors({ Minimum = { X = 1, Y = 0 }, Maximum = { X = 1, Y = 0 } })
    slot:SetAlignment({ X = 1, Y = 0 })
    slot:SetPosition({ X = -40, Y = 40 })
    slot:SetAutoSize(true)
    pcall(function() w:SetVisibility(3) end) -- HitTestInvisible: never steals clicks
    w:AddToViewport(9999)
    S.widget, S.tree, S.vbox = w, tree, vbox
end

local function ensure()
    if valid(S.widget) and valid(S.vbox) then
        local ok, inVp = pcall(function() return S.widget:IsInViewport() end)
        if ok and inVp then return end
        pcall(function() S.widget:AddToViewport(9999) end)
        local ok2, in2 = pcall(function() return S.widget:IsInViewport() end)
        if ok2 and in2 then return end
    end
    build()
end

local function render(items)
    ensure()
    S.vbox:ClearChildren()
    for _, it in ipairs(items) do
        local border = mk("Border", S.tree)
        border:SetBrushColor({ R = 0.02, G = 0.0, B = 0.04, A = 0.85 })
        border:SetPadding({ Left = 22, Top = 10, Right = 22, Bottom = 10 })
        local tb = mk("TextBlock", S.tree)
        applyFont(tb, 26)
        tb:SetText(FText(it.text))
        pcall(function() tb:SetColorAndOpacity({ SpecifiedColor = { R = 1, G = 0.55, B = 0.8, A = 1 }, ColorUseRule = 0 }) end)
        pcall(function() tb:SetShadowOffset({ X = 1, Y = 1 }); tb:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.8 }) end)
        border:SetContent(tb)
        local vs = S.vbox:AddChildToVerticalBox(border)
        pcall(function() vs:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 8 }) end)
    end
end

local function refresh()
    local items, nextExp = Q.active(now())
    local ok, err = pcall(render, items)
    if not ok then log.warn("[toast] cannot render: %s", tostring(err):match("[^\n]*")) end
    if nextExp and type(ExecuteWithDelay) == "function" then
        S.gen = S.gen + 1
        local gen = S.gen
        ExecuteWithDelay(math.max(50, math.floor((nextExp - now()) * 1000) + 30), function()
            if gen == S.gen then ExecuteInGameThread(refresh) end
        end)
    end
end

-- Shows text for `seconds` (default 4). Safe to call from any hook/thread. Returns true when queued.
function M.toast(text, seconds)
    local id = Q.push(text, seconds, now())
    if not id then return false end
    if type(ExecuteInGameThread) ~= "function" then return true end
    ExecuteInGameThread(refresh)
    return true
end

return M
