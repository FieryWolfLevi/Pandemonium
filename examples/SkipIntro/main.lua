-- SkipIntro. Leave the boot map in charge of creating the title.
local notice = Mod.config.get("skipNotice") == true
local trailer = Mod.config.get("skipTrailer") == true
Mod.log("Skip Notice=%s, Skip Trailer=%s", tostring(notice), tostring(trailer))
if not notice and not trailer then return end

local function valid(obj)
    if not obj then return false end
    local ok, alive = pcall(function() return obj:IsValid() end)
    return ok and alive == true
end

local handle, widget, advanced, finished
local ticks = 0
local function stop()
    if handle then handle:cancel() end
end
Mod.onTitleScreen(function()
    Mod.log("Title ready after %d polls", ticks)
    stop()
end)

local function step()
    if not valid(widget) then
        widget = FindFirstOf("WB_Boot_C")
        if not valid(widget) or widget:GetName() == "Default__WB_Boot_C" then
            widget = nil
            return
        end
        Mod.log("Found %s", widget:GetFullName())
    end
    if not widget:IsInViewport() then return end
    local player = valid(widget.LogoMediaPlayer) and widget.LogoMediaPlayer or widget.MediaPlayer
    local playing = valid(player) and player:IsPlaying()
    if ticks == 1 or ticks % 40 == 0 then
        Mod.log("Boot active, movie=%s, playing=%s, start=%s", tostring(valid(player)), tostring(playing), tostring(valid(widget.Start)))
    end
    if trailer and not finished and (playing or notice) then
        widget:OnLogoMovieFinished(true)
        finished = true
        Mod.log("Requested boot completion (movie playing=%s)", tostring(playing))
        stop()
    elseif notice and not advanced and not playing then
        local animation = widget.Start
        if valid(animation) and widget:IsAnimationPlaying(animation) then
            widget.HoldTime = 0
            widget:SetPlaybackSpeed(animation, 100)
            advanced = true
            Mod.log("Advanced notice animation")
        end
    elseif playing and not trailer then
        Mod.log("Trailer playing normally")
        stop()
    end
end

local last
handle = Mod.timer.every(50, function()
    ticks = ticks + 1
    if ticks > 900 then
        Mod.log.warn("No skippable boot screen within 45 seconds")
        stop()
        return
    end
    local ok, err = pcall(step)
    if not ok and last ~= tostring(err) then
        last = tostring(err)
        Mod.log.warn("Boot check: %s", last)
    end
end)
