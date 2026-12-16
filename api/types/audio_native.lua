---@meta
-- PandemoniumAPI: LuaLS annotations for the native `PndmAudio` global.
-- Guide: docs/api/audio_native.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.AudioBus "voice"|"sfx"|"music"|"ui"

---@class Pndm.AudioPlayOptions
---@field volume? number per-voice gain, clamped to 0..2 (default 1)
---@field bus? Pndm.AudioBus mixer bus (default "sfx")
---@field loop? boolean restart when the file ends (default false)

---Native file playback shared by every mod. Decodes WAV, Ogg/Vorbis, MP3 and FLAC.
---@class Pndm.AudioNative
---@field load fun(path: string): integer|nil, string|nil decode a file (absolute or relative to PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64; prefer Mod.dir .. "audio/..."); returns a cached id or nil, err
---@field play fun(id: integer, opts?: Pndm.AudioPlayOptions): integer|nil, string|nil start a voice; returns a handle or nil, err
---@field stop fun(handle: integer): boolean stop one voice; true when the handle was known
---@field stopAll fun(bus?: Pndm.AudioBus): boolean stop every voice, or every voice on one bus
---@field isPlaying fun(handle: integer): boolean true while the voice is still producing sound
---@field duration fun(id: integer): number|nil length in seconds, or nil for an unknown id
---@field setBusVolume fun(bus: Pndm.AudioBus, volume: number): boolean set a bus volume (clamped to 0..2)
---@field getBusVolume fun(bus: Pndm.AudioBus): number|nil current bus volume
---@field available fun(): boolean, string|nil true when sound can be produced; otherwise false and a reason

---@type Pndm.AudioNative
---@diagnostic disable-next-line: missing-fields
PndmAudio = {}
