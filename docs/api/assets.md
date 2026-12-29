# Assets (`Mod.assets`)

Runnable examples: [AssetSwap](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/AssetSwap), [NewDrinks](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/NewDrinks).

`Mod.assets` replaces game assets and imports new ones from files shipped with your mod. One call picks
the right backend from the replacement file's extension:

Targets may use exported paths; see [the asset export guide](../ASSET_EXPORT.md). The full form,
`PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png`,
may include an `assets_export/` prefix, or use the shorter `Content/Bacchus/...` form. Paths are
matched case-insensitively. For image, audio, and video files, `replace(nil, file)` also infers the
target when `file` itself is an exported path inside the mod folder; the file extension determines
the replacement kind.

| File | What happens |
|---|---|
| `.png` `.jpg` `.jpeg` `.bmp` `.tga` | imports a `Texture2D` and repoints every live reference to the target texture |
| `.wav` `.ogg` `.mp3` `.flac` | installs a runtime voice/sound replacement through `Mod.audio.replace` |
| `.mp4` | redirects the video behind a media texture or `FileMediaSource` through `Mod.media.replace` |
| `.json` | queues localized rows through `Mod.text` for map-backed tables |


`Mod.assets.apiVersion` returns the loader's mod API semver, the same string as `Mod.apiVersion`.
Meshes, animations, blueprints and other cooked assets cannot be built from a loose file at runtime. Those
need a content pak (`MyMod/paks/X.pak` + `.utoc` + `.ucas`); `Mod.assets.replace` says so instead of
pretending to support them.

Every call is fail-soft: engine problems are logged as `[assets] ...` and the call returns `nil, err`
(or `false, err`) instead of throwing into your mod. Textures and references can only be touched on the
game thread.

## Live checks

In the game, the loader imported a PNG, changed one transient drink icon reference and restored the original object. A separate check imported a silent WAV, replaced the voice key `BATTLE_WIN_PHASE000_010`, observed zero volume on the loaded SoundWave and restored positive volume. These checks cover import, registration and cleanup. A live FileMediaSource also accepted a loose MP4 path and returned to its exact original path on restore. Audible dialogue substitution and visible playback of the redirected movie have not been tested yet.

## Replacing an existing asset

```lua
-- mod folder: Mods/MyMod/art/drink_hellmouth.png
local h = Mod.assets.replace("PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png", "art/drink_hellmouth.png")

-- later: put the game's original texture back
if h then h:restore() end
```

The target can be a project-relative exported asset path, a legacy `/Game/...` asset path, or a live
`Texture2D` / audio sound object. For images the
returned handle has `kind = "image"`, the imported `object`, the number of references changed (`count`),
and the recorded `changes`. `h:restore()` calls `RestoreReferences(changes)`; if the runtime has no
restore helper it swaps the references back with a second `ReplaceReferences`.

The replacement is also re-applied when the game creates new holders of the old texture (data assets,
material instances, UMG images). That scan is throttled (200 ms by default). Pass
`{ watch = false }` to skip it, or `{ throttleMs = 500 }` to change the delay.

```lua
-- only scan drink data assets; faster when you know where the reference lives
Mod.assets.replace("PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png", "art/drink_hellmouth.png", {
    classFilter = { "BCS_DrinkDataAsset" },
})
```

### Replace a drink icon

Drink assets store their icon in `Icon`; the helper finds the loaded texture by asset path and rewrites
that property on every drink that uses it:

```lua
Mod.assets.replace("PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png", "art/hellmouth_icon.png")
```

If the icon is assigned when the drink card is created, leave the watcher enabled (the default), or
re-run `replace` after opening the drink menu.

### Replace a voice line

Voice assets can be targeted by project-relative exported path or legacy voice key/path. For example,
`PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice/BATTLE_WIN_PHASE000_010.wav`:

```lua
-- replace the exported BATTLE_WIN_PHASE000_010 voice with an OGG file
Mod.assets.replace("PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice/BATTLE_WIN_PHASE000_010.wav", "voice/battle_win_010.ogg")

-- legacy voice keys and /Game/... paths remain accepted too
Mod.assets.replace("BATTLE_WIN_PHASE000_010", "voice/battle_win_010.ogg", {
    volume = 0.9,
})
```

This is a thin dispatcher over `Mod.audio.replace(target, file, opts)`; the handle's `:restore()`
restores the original sound.

### Swap a Femme video

```lua
Mod.assets.replace("PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Movie/Fam/T_FAM_DRINK_A_TYPEA_01.mp4", "videos/fam_drink_custom.mp4")
```

For an exported `.mp4` target, the helper uses the movie filename stem (here,
`T_FAM_DRINK_A_TYPEA_01`) to match the media texture or `FileMediaSource`. You can also pass that
name directly. The existing `Mod.media.replace`
applies the redirect to sources that already exist and re-applies it when the game recreates them.
Use `Mod.assets.restore(handle)` (or `handle:restore()`) to put the original file back.

## Adding text rows

The game uses read-only localization arrays. A successful queue operation does not insert text into those arrays. Use `Mod.lang` for mod-local text. For map-backed tables, a `.json` file queues rows in the following format.

```json
{
  "MYMOD_HELLO": { "en": "Welcome back, barkeep.", "ja": "おかえりなさい、バーテンダー。" },
  "MYMOD_BYE":   { "en": "See you tomorrow." }
}
```

```lua
Mod.assets.replace(nil, "text/System.json", { group = "System" })
-- or name the target label yourself:
Mod.assets.replace("text:greeting", "text/System.json", { group = "System" })
```

- Keys must start with your mod id in upper case plus `_` (`MYMOD_...`). The text module enforces this
  so custom keys never clash with the game or another mod.
- `opts.group` is one of the game's 17 text groups (`System`, `Event`, `UI`, ...), case-insensitive.
  Without it, the default is `Event` (or the group named by `replaceFromFolder`, see below).
- `en` is required; omitted languages fall back to English.
- The returned handle has `kind = "text"` and `rows`. `:restore()` removes added rows when the text API can
  remove them and rewrites the previous English text otherwise; if the current runtime cannot delete a
  new row, the warning says a restart is needed.

`Mod.dialogue.addLine` is usually more convenient for a spoken line, because it registers the subtitle
and the voice in one call:

```lua
Mod.dialogue.addLine{
    key = "MYMOD_GREETING",
    group = "Event",
    text = { en = "Evening, barkeep.", ja = "こんばんは、バーテンダー。" },
    voice = "voice/my_greeting.ogg",
}

Mod.dialogue.say("MYMOD_GREETING")   -- subtitle + voice, in the current language
```

## Importing named assets

`Mod.assets.add(name, file)` imports an image or audio file and keeps it under a name for your mod:

```lua
local tex  = Mod.assets.add("new_glass", "art/new_glass.png")  -- Texture2D
local sound = Mod.assets.add("poured", "audio/poured.ogg")     -- PndmAudio id

local same = Mod.assets.get("new_glass")                          -- the Texture2D
Mod.game.drinks.modify(1000, { icon = tex })
Mod.audio.playFile("audio/poured.ogg", { bus = "sfx" })
```

- Images go through `ImportTexture` and are rooted so the garbage collector cannot drop them.
- Audio goes through `PndmAudio.load` and keeps the returned id.
- `get(name)` is per mod: another mod using the same name has its own value. The name itself is claimed
  in the conflict registry, so two mods cannot register the same `name`.
- `Mod.assets.restore(name)` forgets a named asset; it does not destroy an already-imported texture.

Video and text files cannot be added by name; use `replace` for those.

## Bulk replacement from a folder

`Mod.assets.replaceFromFolder("replace/")` walks a folder and maps each file by its relative path:

```
MyMod/replace/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png -> exported project asset target
MyMod/replace/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice/BATTLE_WIN_PHASE000_010.wav -> exported project asset target
MyMod/replace/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Movie/Fam/T_FAM_DRINK_A_TYPEA_01.mp4 -> exported project asset target
MyMod/replace/text/System.json                              -> rows in text group System
```

```lua
local count, errors = Mod.assets.replaceFromFolder("replace/", { throttleMs = 300 })
if count == nil then
    Mod.log.warn("could not scan replacement folder: %s", tostring(errors))
    return
end
if errors then
    for _, message in ipairs(errors) do Mod.log.warn("%s", message) end
end
Mod.log.info("applied %d replacements", count)
```

Project-relative exported paths under `replace/` mirror the project tree and are resolved to their game
targets. The `assets_export/` prefix is optional; `Content/...` paths work as the short form too.
Legacy `Game/` paths lose the file extension and become `/Game/...` asset paths. `voice/` accepts only audio
files directly below it and uses the file name without extension as the dialogue key. `text/` accepts
only `.json`; a base name that is a known text group (`System.json`, `Event.json`, ...) selects that
group. You can also point `replaceFromFolder` directly at one of those layouts—for example
`replaceFromFolder("replace/voice")`, `replaceFromFolder("replace/Game/Bacchus/Art")` or
`replaceFromFolder("replace/text")`; the consumed `voice/`, `Game/` or `text/` prefix is kept when
mapping each file. Files and folder names starting with `.` are hidden and ignored by the scan, so a
mod that gates optional generated files with a directory marker must check that marker itself (with
`io.open(Mod.dir ...)`) and log a clear warning when it is missing. If a scan finds zero files,
`replaceFromFolder` still returns `0` with no error for an empty folder but logs an `[assets]` warning.
Other layouts, unsupported extensions and target collisions are collected in the second return value,
and the remaining files are still applied.

## Overlaying animations and sprites (no base-game pixels shipped)

To add a hat, accessory, or visual tweak without redistributing copyrighted base-game art, ship only
your overlay layers and draw them on top of the game's matching asset at runtime:

```lua
-- Bulk folder overlay (mirrors Content/Bacchus/... 1-to-1)
local count, errs = Mod.assets.replaceFromFolder("overlays", { overlay = true })

-- Single target overlay (optional zOrder stacks multiple mods; default 1)
local h = Mod.assets.overlay(
    "Content/Bacchus/Movie/Fam/T_FAM_DRINK_A_TYPEA_01.mp4",
    "overlays/Content/Bacchus/Movie/Fam/T_FAM_DRINK_A_TYPEA_01.mp4",
    { zOrder = 1 }
)
-- Later:
if h then h:restore() end
```

Transparency is chosen automatically by file type to match what the game natively uses (no manual keying flags):

- **`.mp4` video overlays** (Femme battle animations) use the game's native `#00FF00` green-screen chroma-key material (`BaseM_ChromaKey`, `Texture00`, falling back to `MI_Fam_Movie` / `BaseM_ChromaKeySimple`). Export from Krita at the matching resolution and frame rate (`2560×1440` @ `24 fps`, H.264) over a solid `#00FF00` background.
- **`.png` image overlays** (standing bar Femme `T_FAM_STAND1_I_TYPEA` / `T_FAM_STAND2_I_TYPEA` and flipbook frames) use native RGBA alpha transparency with depth-tested `BaseM_SpriteMaterial` (`SpriteTexture`). Export from Krita with a transparent background (hide the reference layer first).

Overlays attach 1:1 to `BP_BT0000_C.PlaneMovie` (battle movies and flipbooks) and `BP_LookPlayerCamera_C.RootComponent` (standing bar sprite) — no manual coordinate tables or pose math required. Multiple mods can stack overlays on the same target using `zOrder` (higher values render in front).

`Mod.assets.replace(target, file, { overlay = true, zOrder = 1 })` forwards to `Mod.assets.overlay`. Audio and JSON files are rejected in overlay mode (when using `replaceFromFolder`, unsupported entries are reported in `errs` while valid overlays still load).

### Pre-composited video overlay cache (recommended for `.mp4` overlays)

Players can run the native host compositor once after installing or updating video overlay mods:

```sh
PandemoniumInstaller pndm overlays build [--game DIR] [--force]
PandemoniumInstaller pndm overlays status [--game DIR]
```

Using a pure-Rust UE5 `.pak` v11/v12 reader and host `ffmpeg` (without modifying or unpacking the game `.pak`), it composites enabled mods' `#00FF00` `.mp4` overlays onto the matching base clips inside `<game>/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/cache/overlays/` with a SHA-256 `index.json`. When a cached clip matches the active mod, `Mod.assets.overlay` redirects `FileMediaSource` directly to native single-plane playback (instant load, zero drift, works on Pre-Duel and Battle) and falls back automatically to runtime overlays otherwise. See `examples/PirateSpeak` for a complete working example.

## Restoring and mod lifecycle

Every replacement returns a handle with:

| Member | |
|---|---|
| `kind` | `"image"`, `"audio"`, `"video"` or `"text"` |
| `target` | the target path/key you passed (or a label for text files) |
| `file` / `path` | the replacement file you passed / its absolute path |
| `object` | the imported `Texture2D` for images |
| `overlay` | `true` when installed via `overlay()` or `{ overlay = true }` |
| `zOrder` | numeric layer order for overlay handles |
| `count` | number of references/sources changed, when known |
| `:restore()` | undo this replacement; returns `true, count` or `false, err` |
| `:isActive()` | `true` while the replacement is installed |

`Mod.assets.restore(handleOrTarget)` accepts a handle, an asset target, or an added-asset name. Asset
target lookup is case-insensitive and accepts exported paths, including their optional `assets_export/`
prefix or short `Content/...` form:

```lua
Mod.assets.restore(h)
Mod.assets.restore("PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png")
Mod.assets.restoreAll()   -- everything this mod replaced or added
```

`restoreAll` is also registered as a mod cleanup, so disabling a mod restores its asset replacements on
the next load. Removing a mod folder is the same as disabling it for asset purposes.

## Conflict rules

Images, audio and video claim their target in the shared conflict registry (`asset`, target, mod id).
If two mods replace the same target, the later call returns `nil, "asset '...' is already used by ..."`
and the Mods menu shows the clash. Named imports claim `add:<name>`. Text rows are claimed per key by
`Mod.text`, not per file, so two mods may add different prefixed rows to the same text group.

## Notes and limitations

- Image replacement only sees reflected object properties (including structs, `TArray` elements and
  `TMap` values). A pointer copied into a non-reflected native member is invisible; recreate or refresh
  that widget instead.
- `TSet` elements and `TMap` keys are not rewritten by the native reference walk; a texture used only as
  a map key keeps the old value.
- The image watcher class list is best effort and engine-version dependent. If a new holder keeps the
  old texture, call `Mod.assets.replace` again after that screen has loaded, or pass a `classFilter`.
- New textures and audio are runtime-only objects: they are not saved in a package and must be imported
  again after a restart. Keep the replacement calls in `main.lua` (or a title-screen handler).
- DataTable JSON replacement is not supported. `.json` files are interpreted only as localized text rows,
  not as replacement DataTables.
- Switching a `.png` to a `.uasset` does not make a cooked asset; use a pak for models, animations,
  blueprints and anything that is not a texture, sound, video or text row.
