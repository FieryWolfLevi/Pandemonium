# Native audio

`PndmAudio` is a native sound engine available to every mod. Unlike `Mod.audio`, which plays the game's
existing `SoundWave` assets through the engine, `PndmAudio` decodes your own WAV, Ogg/Vorbis, MP3 or FLAC files
and mixes them on a dedicated output thread. The game thread never waits for the mixer: commands are queued to
the audio thread, so a long sound or a slow device cannot stall a frame.

It is a global table, not part of `Mod`, and it is shared by all mods. Loading a file once and playing it from
several mods reuses the decoded copy.

```lua
local id, err = PndmAudio.load(Mod.dir .. "audio/ding.wav")
if not id then
    Mod.log.warn("cannot load sound: %s", err)
    return
end

local handle = PndmAudio.play(id, { volume = 0.7, bus = "ui" })

-- later
PndmAudio.stop(handle)
```

## Status and availability

Sound is best effort. A machine with no usable output device, or a Wine/Proton prefix without a working
WASAPI device, still runs the game; every call fails soft and logs nothing to the engine.

```lua
local ok, reason = PndmAudio.available()
if not ok then
    Mod.log.info("audio disabled: %s", reason)
end
```

`available()` probes the default output device without starting playback. `load()` still decodes and caches a
file when no device exists, but `play()` returns `nil, err`.

## Loading and cache

| Call | |
|---|---|
| `PndmAudio.load(path)` | decodes a whole file and returns a numeric id, or `nil, err` |
| `PndmAudio.duration(id)` | length in seconds, or `nil` for an unknown id |

`path` is absolute or relative to the game's working directory, which is the
`PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/` folder — not the game root. A literal
`"Mods/MyMod/audio/ding.wav"` is resolved under `Binaries/Win64/` and fails with
`Path not found`; use `Mod.dir .. "audio/ding.wav"` or an absolute path instead.

The file is decoded completely into 32-bit float PCM and resampled to the output device rate when it is played.
Decoded audio is cached by path *and* modification time, so replacing a file while the game runs is picked up on
the next `load()`. The cache is bounded to 256 MiB and evicts the least recently used files; a single file that
would exceed the cap is rejected instead of breaking the limit. A playing sound keeps its decoded buffer alive
even if the cache evicts the id.

## Playback

| Call | |
|---|---|
| `PndmAudio.play(id, opts?)` | starts a voice and returns a handle, or `nil, err` |
| `PndmAudio.stop(handle)` | stops one voice; returns `true` when the handle was known |
| `PndmAudio.stopAll(bus?)` | stops every voice, or every voice on one bus |
| `PndmAudio.isPlaying(handle)` | `true` while the voice is still producing sound |

`opts` fields:

| Field | Default | Meaning |
|---|---|---|
| `volume` | `1` | per-voice gain, clamped to `0..2` |
| `bus` | `"sfx"` | `"voice"`, `"sfx"`, `"music"` or `"ui"` |
| `loop` | `false` | restart at the beginning when the file ends |

Voices are independent: the same id can be played many times with different volumes and buses. Mono files are
duplicated to every output channel, stereo files keep their channels, and extra source channels are ignored.

## Buses

Each bus has its own volume; the sound you hear is `voice volume * bus volume` (with a hard output clamp, so
several loud voices never clip the device).

```lua
PndmAudio.setBusVolume("music", 0.4)
PndmAudio.setBusVolume("voice", 1.0)

local music = PndmAudio.getBusVolume("music")    -- 0.4
```

Bus volumes are clamped to `0..2`, default to `1`, and are shared by all mods, like the rest of `PndmAudio`.

## Formats and licensing

Decoding uses [Symphonia](https://github.com/pdeljanov/Symphonia) (MPL-2.0) for WAV, Ogg/Vorbis, MP3 and FLAC.
Output uses [cpal](https://github.com/RustAudio/cpal) (Apache-2.0); on Windows it uses WASAPI, which Wine and
Proton provide inside the prefix. Both licences are compatible with the loader's LGPL-3.0-or-later runtime;
the crates are linked, not modified.

Common files work as shipped: 16/24-bit PCM WAV, Ogg Vorbis, MP3 and FLAC. Very high sample rates are
resampled linearly to the device rate; this is fine for voices and effects but it is not a mastering-grade
resampler.

## Notes

- Call the API on the game thread. The first `play()` may open the output device, which can take a moment on a
  cold Wine prefix; later calls only push commands to the mixer.
- Use `Mod.audio` when you want to play an existing game sound or redirect a voice line. Use `PndmAudio` for
  files you ship with your mod.
- `PndmAudio` does not support 3D attenuation, pitch shifting or streaming from disk. Files are fully decoded.
- Handles are process-wide numbers, not `UObject`s. Do not persist them across sessions.
