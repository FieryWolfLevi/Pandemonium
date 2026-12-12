---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.audio` and `Mod.media`.
-- Guide: docs/api/media.md
-- Read by lua-language-server only; never loaded by the game.

-----------------------------------------------------------------------------------------------
-- Mod.audio
-----------------------------------------------------------------------------------------------

---@class Pndm.AudioOptions
---@field volume? number playback volume multiplier (default 1)
---@field pitch? number playback pitch multiplier (default 1)

---@class Pndm.AudioFileOptions
---@field volume? number volume multiplier, clamped to 0..2 (default 1; the game voice volume applies on the "voice" bus)
---@field bus? "voice"|"sfx"|"music"|"ui" mixer bus (default "sfx")
---@field loop? boolean loop the file (default false)

---@class Pndm.AudioReplaceHandle
---@field target string the SoundWave asset path or voice key you passed to replace()
---@field path string resolved SoundWave asset path
---@field file string the mod-relative file you passed to replace()
---@field modId string the mod that installed the replacement
---@field restore fun(self: Pndm.AudioReplaceHandle): boolean stops the replacement and puts the game's sound back
---@field isActive fun(self: Pndm.AudioReplaceHandle): boolean true while this replacement is still installed

---@class Pndm.Audio
---@field apiVersion string same as Mod.apiVersion
---@field play fun(pathOrKey: string, opts?: Pndm.AudioOptions): userdata|nil, string|nil play a `/Game/...` asset path or a voice text key (looked up under `/Game/Bacchus/Audio/Voice/`)
---@field voice fun(key: string, opts?: Pndm.AudioOptions): userdata|nil, string|nil play a voice by its text key
---@field playFile fun(relFile: string, opts?: Pndm.AudioFileOptions): userdata|nil, string|nil play a WAV/OGG/MP3/FLAC file from the mod folder through the native mixer
---@field replace fun(target: string, relFile: string, opts?: Pndm.AudioFileOptions): Pndm.AudioReplaceHandle|nil, string|nil mute a SoundWave and play `relFile` whenever it would play; a voice key or `/Game/Bacchus/Audio/Voice/...` target is driven by the dialogue event, any other sound is mirrored by polling its AudioComponent
---@field restoreAll fun(): integer undo every audio replacement of this mod (also runs when the mod is disabled)
---@field stopAll fun(): integer stop the sounds started through Mod.audio; returns how many were stopped
---@field list fun(prefix?: string): string[] loaded SoundWave asset paths (optionally filtered by a case-insensitive substring)

-----------------------------------------------------------------------------------------------
-- Mod.media
-----------------------------------------------------------------------------------------------

---@class Pndm.MediaEntry
---@field name string texture or media source name, e.g. `T_FAM_DRINK_A_TYPEA_01`
---@field texture? userdata MediaTexture (when the entry came from a media texture)
---@field player? userdata MediaPlayer behind the texture
---@field source? userdata FileMediaSource currently used by the player
---@field file? string the current `FilePath` of the source
---@field replaced boolean true when one of your replacements is active for this entry
---@field replacement? string the relative file name you passed to replace()

---@class Pndm.Media
---@field apiVersion string same as Mod.apiVersion
---@field replace fun(name: string, relFile: string): boolean|nil, integer|string|nil redirect the video behind a media texture or FileMediaSource to `relFile` in the mod folder; returns true and the number of sources redirected now, or nil and an error. Re-applied when sources are recreated.
---@field restore fun(name: string): boolean, integer|string|nil undo replace(name); returns true and the number of sources restored, or false and a reason
---@field list fun(): Pndm.MediaEntry[] loaded media textures and FileMediaSources with their current file
---@field skipIntro fun(enabled?: boolean): boolean, integer shortcut the boot logo movie (calls `WB_Boot_C:OnLogoMovieFinished(true)`); returns true and how many boot widgets were finished now

-----------------------------------------------------------------------------------------------
-- Extend the Mod table declared in pandemonium.lua
-----------------------------------------------------------------------------------------------
