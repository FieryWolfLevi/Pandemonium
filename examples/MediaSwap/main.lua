-- MediaSwap: replace a voice line and a Femme video at runtime.
-- F10 restores both early; disabling/reloading the mod also restores them
-- automatically (A5 cleanup). Audio/video playback needs the live game.
local VOICE_KEY = "BATTLE_BOTTLE_PHASE000_450"
local VIDEO_TEXTURE = "T_FAM_DRINK_A_TYPEA_01"

local voice, voiceErr = Mod.audio.replace(VOICE_KEY, "voice/bottle_450.wav")
if not voice then
    Mod.log.warn("voice replacement unavailable: %s", tostring(voiceErr))
end

local okVideo, videoCount = Mod.media.replace(VIDEO_TEXTURE, "videos/fam_drink_custom.mp4")
if not okVideo then
    Mod.log.warn("media replacement unavailable: %s", tostring(videoCount))
end

Mod.keys.bind("F10", function()
    Mod.audio.restoreAll()
    local restored = Mod.media.restore(VIDEO_TEXTURE)
    Mod.log.info("media restored (%d source(s))", tonumber(restored) or 0)
end)
