-- ChobiStory: screen layers, cut-ins, lip-sync and native voice effects.
local card, cutin, lip, voice

local function stopAll()
    if voice then voice:stop(); voice = nil end
    lip = nil
    Mod.dialogue.stopLipSync("example")
    if cutin then cutin:stop("example"); cutin = nil end
    if card then card:stop("example"); card = nil end
    Mod.cutscene.stopAll("example")
end

Mod.keys.bind("showKey", function()
    if card then stopAll(); return end

    -- A screen-layer image with a fade in/out and a 4-second lifetime.
    card, err = Mod.cutscene.screenImage({
        image = "art/story_card.png",
        opacity = 0.9,
        fadeIn = 0.3,
        fadeOut = 0.5,
        seconds = 4,
        onComplete = function(completed, reason)
            Mod.log("story card finished=%s reason=%s", tostring(completed), tostring(reason))
        end,
    })
    if not card then
        Mod.log.warn("Story card unavailable: %s", tostring(err))
    end

    -- Fade to black for a moment, then remove the overlay again.
    local black = Mod.cutscene.fade({ from = 0, to = 1, seconds = 0.4, hold = true })
    if black then
        Mod.timer.after(1200, function()
            if black:isActive() then black:stop("example") end
        end)
    end
    Mod.cutscene.flash({ color = "white", opacity = 0.5, seconds = 0.15 })

    -- Bind the live mouth component to the game's mouth table and idle it.
    lip = Mod.dialogue.lipSync({
        mouthTable = "/Game/Bacchus/Art/Character/Fam/Mouth/DA_FamMouthTable",
        reset = true,
    })
    if not lip then
        Mod.log.warn("Lip-sync component unavailable")
    else
        local state = Mod.dialogue.lipSyncState()
        if state then Mod.log("Mouth clips: %s", tostring(state.clips)) end
        lip:speak(0.9, 0.8)
    end

    -- Switch the native voice filter to Abyss and restore it when stopped.
    voice = Mod.audio.voiceEffect("Abyss", { fade = 0.2 })
    if voice then
        local state = Mod.audio.voiceEffectState()
        if state then Mod.log("Voice filter: %s", tostring(state.current)) end
    end

    -- A 1-second cut-in that also calls CollapseWidgetWhenBlack on completion.
    cutin = Mod.cutscene.cutIn({
        frames = { "art/cutin_01.png", "art/cutin_02.png" },
        fps = 24,
        seconds = 1.0,
        reason = "example_cutin",
        collapse = true,
    })

    -- A credits roll using the default DA_StaffRoll; stop it when the card ends.
    local credits = Mod.cutscene.staffRoll({ seconds = 4 })
    Mod.timer.after(4200, function()
        if credits and credits:isActive() then credits:stop("example") end
        stopAll()
    end)
end)
