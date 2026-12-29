# Audio and video

Runnable examples: [MediaSwap](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/MediaSwap), [NewDrinks](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/NewDrinks).

`Mod.audio` plays sounds and voices; `Mod.media` redirects the game's video files to files shipped with your
mod, and can skip the intro movie. Both APIs fail soft: engine problems are logged as `[media] ...` and the call
returns `nil, err` (or `false, err`) instead of raising into the game.

## Audio

The game's voiced dialogue lines are `SoundWave` assets under `/Game/Bacchus/Audio/Voice/<TEXTKEY>`: the asset
name is the dialogue text key. Use the key directly, or pass a full `/Game/...` asset path for any other sound.
Project-relative exported paths are also accepted, for example
`PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice/BATTLE_WIN_PHASE000_010.wav`; see the
[asset export guide](../ASSET_EXPORT.md). Existing voice keys and `/Game/...` paths remain supported.

```lua
-- play a voice line by its text key
Mod.audio.voice("BATTLE_BOTTLE_PHASE000_450")

-- same, with a volume and pitch multiplier
Mod.audio.voice("BATTLE_BOTTLE_PHASE000_450", { volume = 0.8 })

-- play any SoundWave asset
Mod.audio.play("PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice/BATTLE_WIN_PHASE000_010.wav")

-- stop everything this mod started through Mod.audio
Mod.audio.stopAll()

-- discover loaded sounds (case-insensitive substring, optional)
for _, path in ipairs(Mod.audio.list("VOICE/")) do
    Mod.log.debug("loaded voice asset: %s", path)
end
```

| Call | |
|---|---|
| `Mod.audio.play(pathOrKey, opts?)` | plays a 2D sound; `opts.volume` and `opts.pitch` default to `1`. Returns the `UAudioComponent` (or `nil, err`) |
| `Mod.audio.voice(key, opts?)` | `play` on `/Game/Bacchus/Audio/Voice/<key>` |
| `Mod.audio.stopAll()` | stops the sounds started through `Mod.audio`; returns how many were stopped. It does not touch the game's music or ambience |
| `Mod.audio.list(prefix?)` | sorted asset paths of the currently loaded `SoundWave` assets, optionally filtered by a case-insensitive substring |


Both `Mod.audio.apiVersion` and `Mod.media.apiVersion` return the loader's mod API semver,
the same string as `Mod.apiVersion`.
Sounds must already be loaded or loadable. `list()` sees loaded assets only, so a fresh key may not appear there
until the game loaded it; `play()`/`voice()` try to load the asset on demand.

### Playing audio files

`Mod.audio.playFile` decodes a WAV, OGG, MP3 or FLAC file from your mod folder with the native mixer, so you do
not need to cook a `SoundWave`:

```lua
-- mod folder: Mods/MyMod/voice/greeting.ogg
local handle = Mod.audio.playFile("voice/greeting.ogg", { bus = "voice", volume = 0.9 })
```

| Option | |
|---|---|
| `volume` | `0..2`, default `1`. On the `"voice"` bus the game's voice-volume setting is applied on top |
| `bus` | `"voice"`, `"sfx"`, `"music"` or `"ui"`; default `"sfx"` |
| `loop` | repeat until stopped (default `false`) |

`playFile` returns an opaque handle (useful for `PndmAudio.stop(handle)` from a native integration) or `nil, err`
when the file cannot be read/decoded. It works only when the loader provides native audio
(`PndmAudio ~= nil`); on older loaders the call fails soft and the rest of your mod keeps working.

### Replacing a sound or a voice

`Mod.audio.replace` redirects a game `SoundWave` to a file without editing the pak. The original asset is muted
(`Volume = 0`, restored later) and the file is played whenever the original would play:

```lua
-- replace a dialogue voice by its text key (the usual case)
local voice = Mod.audio.replace("BATTLE_BOTTLE_PHASE000_450", "voice/bottle_450.ogg")

-- replace any other SoundWave by its asset path, e.g. a menu sound
local sfx = Mod.audio.replace("/Game/Bacchus/Audio/SE/SE_CONFIRM", "sfx/confirm.ogg", { volume = 0.8 })

-- undo one, or all of this mod's replacements
voice:restore()
Mod.audio.restoreAll()
```

- A bare key or a path under `/Game/Bacchus/Audio/Voice/` is a **voice** replacement. It is triggered by the
  dialogue event when the event carries the key itself, the base/engine-language source line, or the active
  language's text or override. With a custom language such as `"pirate"`, the displayed text may be Pirate while
  the game's dialogue event still carries the base-culture source line; both match, and base-language reads
  are not changed by the custom language. The file plays on the `"voice"` bus while the game's own voice is
  silent. Starting a new line stops the previous mod voice. The shared dialogue handler stays active while
  another mod's voice replacement remains even if the mod that first installed it is disabled. When several
  keys share the same displayed line, the matching base-source line or a bare key distinguishes them; if the
  lines are truly indistinguishable the lexicographically first replacement key is chosen deterministically
  (never Lua table order). If the selected replacement file cannot be played, the next matching key in that
  order is tried.
- Any other `SoundWave` is mirrored by watching the playing `AudioComponent`s every 100 ms; `loop` and stop
  follow the original component. The poll only runs while such replacements exist.
- The same target can only be replaced by one mod at a time. `restoreAll()` is also called automatically when
  your mod is disabled. A reloaded asset instance is muted again automatically.
- `handle:restore()` returns `true`; `handle:isActive()` tells you whether the replacement is still installed.

## Video and cutscenes

The Femme/player animations and cutscenes are `.mp4` files inside the game's pak, displayed through media
textures (`T_*`, for example `T_FAM_DRINK_A_TYPEA_01` or `T_PRERENDER_OP_EN`). Each texture is backed by a
`MediaPlayer` and a `FileMediaSource` whose `FilePath` points at the movie file. `Mod.media.replace` changes that
path at runtime, so no pak is needed and the original game files stay untouched:

```lua
-- mod folder: Mods/MyMod/videos/fam_drink_custom.mp4
Mod.media.replace("T_FAM_DRINK_A_TYPEA_01", "videos/fam_drink_custom.mp4")

-- later, put the game's file back
Mod.media.restore("T_FAM_DRINK_A_TYPEA_01")
```

`name` may be the media texture name (`T_...`) or a `FileMediaSource` name. The replacement is applied to sources
that exist now and is re-applied automatically when the game recreates a source (for example on a new cutscene
or after a map change), so one call is enough for the whole session. If the game is already playing the video,
the player is reopened, rewound and resumed at the new file.

In the game, a test selected a loaded source from `Mod.media.list()`, redirected its `FilePath` to a one-second H.264 MP4, read it back, and confirmed exact restoration including path separators. The test did not check frame decoding, playback or source recreation. Texture aliases with differently named sources have mock coverage.

`replace` returns `true, count` on registration. A zero count can mean the source is not loaded yet. If a different alias already owns the loaded source, registration returns `nil, reason` and leaves the first redirect in place. Check the source path before assuming the change is visible. `restore` returns the number of sources restored as its second result.

Use `Mod.media.list()` to find names and to check whether a redirect is active:

```lua
for _, entry in ipairs(Mod.media.list()) do
    Mod.log.info("%s -> %s%s", entry.name, tostring(entry.file),
        entry.replaced and (" (replaced by " .. entry.replacement .. ")") or "")
end
```

Each entry has `name`, `file`, `replaced`, `replacement`, and the live `texture` / `player` / `source` objects
when available.

### Skip the intro

```lua
Mod.media.skipIntro(true)
```

This calls `WB_Boot_C:OnLogoMovieFinished(true)` on the splash screen. If the splash screen does not exist yet,
it is watched for and finished as soon as it appears. `Mod.media.skipIntro(false)` turns the behaviour off for
future boot widgets.

## Notes

- All calls must run on the game thread. Calls made from a key bind or another non-game thread should be wrapped
  in `ExecuteInGameThread(function() ... end)`.
- Video files must be MP4 files the engine's player supports (H.264 video with AAC audio is the safe choice).
  Use an absolute path automatically: `relFile` is resolved against your mod folder and converted to a native
  absolute path (backslashes on Windows), which is what `FileMediaSource` expects.
- Only `FileMediaSource` assets can be redirected. Media textures that stream from another source type (for
  example a URL) are listed by `Mod.media.list()` but cannot be replaced.
- Two mods cannot replace the same name; the later call returns `nil, "already replaced by mod ..."`.
- Replacing a video does not change dialogue text or voice. Use `Mod.dialogue.replaceLine` for text plus a voice
  file, or `Mod.audio.replace` for a voice/sound only.
- Audio files are decoded at runtime. Ship a compressed OGG/MP3/FLAC file for longer voices; WAV is simplest for
  short effects but is much larger.

## Voice effect profiles

`Mod.audio.voiceEffect(profile, fadeOrOpts?)` wraps `BCS_VoiceEffectSubsystem:SetVoiceEffect` so custom
dialogue and voice mods can switch the native voice-filter profile (for example `"Abyss"`) and restore
the previous profile later.

```lua
local fx = Mod.audio.voiceEffect("Abyss", { fade = 0.2 })
local state = Mod.audio.voiceEffectState() -- { available, current, registered, loadedSubmixes }
if state then Mod.log("voice filter: %s", tostring(state.current)) end
fx:stop()                                   -- restores the previous profile, or clears the override

Mod.audio.clearVoiceEffect(0.2)             -- ClearVoiceEffectOverride; returns true, { before, current }
```

`voiceEffect` reads `GetVoiceEffect()` back and returns `nil, err` if the profile was not accepted or the
subsystem is unavailable (including an unreadable starting profile). Handles and mods that overlap on the
same native subsystem instance are tracked in order, so stopping an older owner leaves a newer profile in
place, stopping the newest owner restores the nearest surviving earlier owner's profile, and stopping the
last owner restores the original profile (or clears the override when there was none). Owners using the
same profile name are independent; a profile changed outside the API is observed by both handle state and
`voiceEffectState()` and is preserved rather than overwritten, and replacing the subsystem instance does not
redirect old handles to the new one. External-change detection relies on the profile name reported by
`GetVoiceEffect()`: an external write of the same profile name already reported, or a write that changes away
and back to the managed profile between API observations, is observationally indistinguishable and cannot be
detected, so old handles may treat it as their own and restore the baseline. Handles are restored
automatically when the mod is disabled, separately from explicit `stop()`/`restore()`. A failed restoration
is reported and retires the uncertain ownership chain instead of restoring a stale profile later. The handle
state is the native subsystem state; audible voice-filter output still requires an audio device and a playing
voice line.
