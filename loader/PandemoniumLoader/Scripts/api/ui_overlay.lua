-- Public PandemoniumAPI -- semver + deprecation policy apply.
-- api.ui_overlay: full-picture image overlays with fade in / hold / fade out (Mod.ui.overlay).
--
--   local freeze = Mod.ui.overlay{ image = "art/freeze.png", seconds = 3, fadeIn = 0.5, fadeOut = 1.0 }
--   freeze:show()      -- fades in, holds, fades out; safe to call again while playing (restarts)
--   freeze:hide()      -- hides at once
--   freeze:preload()   -- builds the widget now (importing the texture takes ~0.5 s); show() does it lazily
--
-- The widget is built once and kept in the viewport collapsed, so showing it again costs nothing. The game
-- renders a fixed 16:9 picture centred in the window, so by default (fit = "game") the image covers that
-- area only; fit = "screen" covers the whole window. Relative image paths resolve in the mod's folder.
-- Everything is fail-soft: problems are logged once through the mod's logger and show() returns false.
local M = {}

local STEP_MS = 50
local GAME_ASPECT = 16 / 9

-- Opacity (0..1) `t` seconds into an overlay lasting `total` seconds. Pure; unit tested.
function M.opacityAt(t, total, fadeIn, fadeOut)
    if t >= total then return 0 end
    if fadeIn > 0 and t < fadeIn then return t / fadeIn end
    if fadeOut > 0 and t > total - fadeOut then return math.max(0, (total - t) / fadeOut) end
    return 1
end

-- Canvas anchors (fractions) of the 16:9 game picture inside a window of `aspect` (w/h). Pure; unit tested.
function M.gameAnchors(aspect)
    local minX, maxX, minY, maxY = 0, 1, 0, 1
    if type(aspect) ~= "number" or aspect ~= aspect or aspect <= 0 then return minX, minY, maxX, maxY end
    if aspect > GAME_ASPECT then
        local f = GAME_ASPECT / aspect
        minX, maxX = (1 - f) / 2, (1 + f) / 2
    elseif aspect < GAME_ASPECT then
        local f = aspect / GAME_ASPECT
        minY, maxY = (1 - f) / 2, (1 + f) / 2
    end
    return minX, minY, maxX, maxY
end

local function valid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

function M.forMod(m, api, Mod)
    local warned = {}
    local function warn(key, fmt, ...)
        if warned[key] then return end
        warned[key] = true
        if Mod and Mod.log then pcall(Mod.log, "[ui.overlay] " .. fmt, ...) end
    end

    local function onGame(fn)
        local g = rawget(_G, "ExecuteInGameThread")
        if type(g) == "function" then g(fn) else fn() end
    end
    local function after(ms, fn)
        local d = rawget(_G, "ExecuteWithDelay")
        if type(d) == "function" then d(ms, function() onGame(fn) end) else fn() end
    end

    local facade = {}
    local owned = {}
    local disposed = false
    m.cleanups = m.cleanups or {}
    m.cleanups[#m.cleanups + 1] = function()
        disposed = true
        local failed
        for i = #owned, 1, -1 do
            local ok, err = pcall(owned[i])
            if not ok then failed = err end
        end
        owned = {}
        if failed then return false, failed end
    end

    function facade.overlay(opts)
        opts = type(opts) == "table" and opts or {}
        local o = {
            image = opts.image,
            seconds = tonumber(opts.seconds) or 3,
            fadeIn = tonumber(opts.fadeIn) or 0.5,
            fadeOut = tonumber(opts.fadeOut) or 1.0,
            fit = opts.fit == "screen" and "screen" or "game",
            zOrder = tonumber(opts.zOrder) or 10000,
        }
        local widget, generation = nil, 0
        local handle = {}

        local function build()
            if disposed then return nil end
            if valid(widget) then return widget end
            if type(o.image) ~= "string" or o.image == "" then warn("image", "overlay needs an image path") return nil end
            local assets = Mod and Mod.assets
            if not (assets and assets.texture) then warn("assets", "Mod.assets.texture is unavailable") return nil end
            local texture, terr = assets.texture(o.image)
            if not texture then warn("tex", "could not load %s: %s", o.image, tostring(terr)) return nil end
            local ok, host = pcall(function()
                local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
                local userWidgetClass = StaticFindObject("/Script/UMG.UserWidget")
                local world = FindFirstOf("World")
                local controller = FindFirstOf("PlayerController")
                if not (valid(lib) and valid(userWidgetClass) and valid(world)) then error("UMG widget creation is unavailable") end
                local h = lib:Create(world, userWidgetClass, controller)
                if not valid(h) then error("could not create the overlay widget") end
                local treeClass = StaticFindObject("/Script/UMG.WidgetTree")
                local canvasClass = StaticFindObject("/Script/UMG.CanvasPanel")
                local imageClass = StaticFindObject("/Script/UMG.Image")
                local tree = StaticConstructObject(treeClass, h, FName("PndmOverlayTree"))
                local canvas = StaticConstructObject(canvasClass, tree)
                local image = StaticConstructObject(imageClass, tree)
                if not (valid(tree) and valid(canvas) and valid(image)) then error("could not build the overlay widgets") end
                h.WidgetTree = tree
                tree.RootWidget = canvas
                image:SetBrushFromTexture(texture, false)
                local slot = canvas:AddChildToCanvas(image)
                local minX, minY, maxX, maxY = 0, 0, 1, 1
                if o.fit == "game" then
                    local aspect
                    pcall(function()
                        local layout = StaticFindObject("/Script/UMG.Default__WidgetLayoutLibrary")
                        local size = layout:GetViewportSize(world)
                        if size.X > 0 and size.Y > 0 then aspect = size.X / size.Y end
                    end)
                    minX, minY, maxX, maxY = M.gameAnchors(aspect)
                end
                slot:SetAnchors({ Minimum = { X = minX, Y = minY }, Maximum = { X = maxX, Y = maxY } })
                slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
                h:SetVisibility(1) -- collapsed until shown
                h:SetRenderOpacity(0)
                h:AddToViewport(o.zOrder)
                return h
            end)
            if not ok then warn("build", "could not build the overlay: %s", tostring(host)) return nil end
            widget = host
            return widget
        end

        -- Default (opts.preload ~= false): build the widget as soon as a run is in progress, so the first show()
        -- does not stall the game for the texture import (~0.5 s).  Polls every 3 s, gives up after ~6 min.
        local function autoPreload(attempt)
            if disposed or valid(widget) or attempt > 120 then return end
            after(3000, function()
                if disposed or valid(widget) then return end
                local okRun, inRun = pcall(function() return valid(FindFirstOf("BCS_MainGameSubsystem")) end)
                if attempt % 3 == 0 then
                    local function f(name) local ok, o = pcall(FindFirstOf, name) return tostring(ok and o) .. "/" .. tostring(ok and o ~= nil and valid(o)) end
                    warn("poll" .. attempt, "preload poll #%d: ok=%s inRun=%s main=%s pc=%s world=%s player=%s", attempt, tostring(okRun), tostring(inRun),
                        f("BCS_MainGameSubsystem"), f("PlayerController"), f("World"), f("BCS_Drinker_Player"))
                end
                if okRun and inRun then
                    local t = os.clock()
                    local built = build()
                    warn("built", "preload built=%s in %.0f ms", tostring(built ~= nil), (os.clock() - t) * 1000)
                else
                    autoPreload(attempt + 1)
                end
            end)
        end

        function handle:preload()
            local done = false
            onGame(function() done = build() ~= nil end)
            return done
        end

        function handle:hide()
            generation = generation + 1
            if valid(widget) then pcall(function() widget:SetVisibility(1) end) end
        end

        function handle:show()
            if disposed then return false end
            onGame(function()
                if disposed then return end
                local started = os.clock()
                local w = build()
                if not w then return end
                generation = generation + 1
                local mine = generation
                pcall(function() w:SetRenderOpacity(0); w:SetVisibility(4) end)
                local took = (os.clock() - started) * 1000
                if took > 20 then warn("slow", "show() took %.0f ms", took) end
                local elapsed = 0
                local function step()
                    if disposed or mine ~= generation then return end
                    elapsed = elapsed + STEP_MS / 1000
                    if elapsed >= o.seconds or not valid(w) then
                        if valid(w) then pcall(function() w:SetVisibility(1) end) end
                        return
                    end
                    pcall(function() w:SetRenderOpacity(M.opacityAt(elapsed, o.seconds, o.fadeIn, o.fadeOut)) end)
                    after(STEP_MS, step)
                end
                after(STEP_MS, step)
            end)
            return true
        end

        owned[#owned + 1] = function()
            generation = generation + 1
            if valid(widget) then widget:RemoveFromParent() end
            widget = nil
        end
        if opts.preload ~= false then autoPreload(0) end
        return handle
    end

    return facade
end

return M
