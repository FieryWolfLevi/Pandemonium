-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.ui_toast: Mod.ui.toast(text, seconds). A small UMG overlay (top right), added to the viewport with a high
-- Z order. Works on the title screen and in battle. Fails soft: if the overlay cannot be built the text goes to the log.
local log = require("core.log")
local queueLib = require("api.toast_queue")

local M = {}
local Q = queueLib.new(5)
local S = { widget = nil, vbox = nil, tree = nil, font = nil, rows = {}, gen = 0, nextExp = nil, loopActive = false, viewportTried = false }

local VIS_COLLAPSED = 1
local VIS_HITINVIS = 3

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
    pcall(function() w:SetVisibility(VIS_HITINVIS) end) -- HitTestInvisible: never steals clicks
    pcall(function() w:AddToViewport(9999) end)
    S.widget, S.tree, S.vbox, S.rows, S.viewportTried = w, tree, vbox, {}, true
end

local function ensure()
    if valid(S.widget) and valid(S.vbox) then
        local ok, inVp = pcall(function() return S.widget:IsInViewport() end)
        if ok and inVp then return end
        if not S.viewportTried then
            S.viewportTried = true
            pcall(function() S.widget:AddToViewport(9999) end)
        end
        return
    end
    build()
end

local function ensureRow(i)
    local row = S.rows[i]
    if row and valid(row.border) and valid(row.tb) then return row end
    local border = mk("Border", S.tree)
    border:SetBrushColor({ R = 0.02, G = 0.0, B = 0.04, A = 0.85 })
    border:SetPadding({ Left = 22, Top = 10, Right = 22, Bottom = 10 })
    local tb = mk("TextBlock", S.tree)
    applyFont(tb, 26)
    pcall(function() tb:SetColorAndOpacity({ SpecifiedColor = { R = 1, G = 0.55, B = 0.8, A = 1 }, ColorUseRule = 0 }) end)
    pcall(function() tb:SetShadowOffset({ X = 1, Y = 1 }); tb:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.8 }) end)
    border:SetContent(tb)
    local vs = S.vbox:AddChildToVerticalBox(border)
    pcall(function() vs:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 8 }) end)
    row = { border = border, tb = tb }
    S.rows[i] = row
    return row
end

local function render(items)
    ensure()
    local n = #items
    for i = 1, n do
        local row = ensureRow(i)
        row.tb:SetText(FText(items[i].text))
        pcall(function() row.border:SetVisibility(VIS_HITINVIS) end)
    end
    for i = n + 1, #S.rows do
        local row = S.rows[i]
        if row and valid(row.border) then
            pcall(function() row.border:SetVisibility(VIS_COLLAPSED) end)
        end
    end
end

local refresh

local function toastLoopTick()
    if S.nextExp == nil then
        S.loopActive = false
        return true
    end
    if now() >= S.nextExp then
        refresh()
        if S.nextExp == nil then
            S.loopActive = false
            return true
        end
    end
    return false
end

local function useNativeToastLoop()
    local la = rawget(_G, "LoopAsync")
    local pndm = rawget(_G, "PNDM")
    return type(la) == "function" and type(pndm) == "table" and type(pndm.setContext) == "function"
end

refresh = function()
    local items, nextExp = Q.active(now())
    S.nextExp = nextExp
    local ok, err = pcall(render, items)
    if not ok then log.warn("[toast] cannot render: %s", tostring(err):match("[^\n]*")) end
    if nextExp then
        if useNativeToastLoop() then
            if not S.loopActive then
                S.loopActive = true
                local okL = pcall(LoopAsync, 100, toastLoopTick)
                if not okL then S.loopActive = false end
            end
        elseif type(ExecuteWithDelay) == "function" then
            S.gen = S.gen + 1
            local gen = S.gen
            ExecuteWithDelay(math.max(50, math.floor((nextExp - now()) * 1000) + 30), function()
                if gen == S.gen then ExecuteInGameThread(refresh) end
            end)
        end
    end
end

-- Shows text for `seconds` (default 4). Safe to call from any hook/thread. Returns true when queued.
function M.toast(text, seconds)
    local id = Q.push(text, seconds, now())
    if not id then return false end
    if useNativeToastLoop() then
        -- Native Lua callbacks already run on the game thread; rendering inline avoids leaking
        -- one-shot ExecuteInGameThread callbacks on hosts that do not expire dropped keys.
        refresh()
        return true
    end
    if type(ExecuteInGameThread) ~= "function" then return true end
    ExecuteInGameThread(refresh)
    return true
end

return M
