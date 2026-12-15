# Content pak cooking guide (minimal 2D workflow)

This guide covers two distinct paths for 2D and media assets in Pandemonium:

1. **Loose runtime media (no cooking required):** PNG/JPG/BMP/TGA textures, WAV/OGG/MP3/FLAC audio, and MP4 video shipped directly in a mod folder and managed at runtime via `Mod.assets`, `Mod.audio`, and `Mod.media`.
2. **Cooked IoStore content paks (`.pak`, `.utoc`, `.ucas`):** Unreal Engine 5.8 cooked packages staged by the loader into `Content/Paks/~mods/` for engine startup mounting.

The loader stages complete IoStore triples from a mod's `paks/` folder and removes them when the mod is disabled or deleted; it does not cook `.uasset` files or package `.pak/.utoc/.ucas` containers itself.

## Loose 2D, audio, and video artwork (no cooking needed)

For 2D icons, UI/drink textures, sound effects, voices, and cutscenes, **do not cook a pak**. Ship loose files inside your mod folder and use the runtime APIs:

- **2D images (`.png`, `.jpg`, `.jpeg`, `.bmp`, `.tga`):** `Mod.assets.texture(file)` imports a transient `Texture2D`, `Mod.assets.add(name, file)` registers it by name, and `Mod.assets.replace(target, file, opts)` swaps live `Texture2D` references (e.g. `BCS_DrinkDataAsset.Icon`) with `:restore()` to revert.
- **Audio (`.wav`, `.ogg`, `.mp3`, `.flac`):** `Mod.assets.add(name, file)` decodes and registers audio in memory, `Mod.audio.playFile(file, opts)` plays on `"sfx"` / `"voice"` / `"music"` / `"ui"`, and `Mod.assets.replace(keyOrPath, file)` / `Mod.audio.replace(...)` mutes and substitutes `SoundWave` assets with `:restore()` to revert. (In headless environments without an audio output device, `playFile` and `replace` fail soft while `add`/`restore` still succeed.)
- **Video (`.mp4`):** `Mod.assets.replace(target, file)` / `Mod.media.replace(name, file)` redirects `FileMediaSource.FilePath` to your mod's H.264/AAC `.mp4` and `:restore()` / `Mod.media.restore(name)` restores the exact original path.

```lua
-- Minimal loose 2D texture example (no pak cooking required)
local texture, err = Mod.assets.texture("art/lantern_icon.png")
if not texture then
    Mod.log.warn("could not import synthetic icon: %s", tostring(err))
end
```

## Minimal 2D cooking workflow (UE 5.8 IoStore)

Use this workflow only when you need a cooked `Texture2D` (or other Unreal asset) mounted at engine startup from `Content/Paks/~mods/`.

### 1. Create a matching UE 5.8 authoring project

- Use **Unreal Engine 5.8** targeting **Windows (`Win64`)**.
- Create a disposable blank project (no custom `BCS_*` C++ classes are required for a standalone `Texture2D`).
- Note on game classes: the shipped game uses project-specific `BCS_*` reflected classes. A generic UE 5.8 project cannot cook assets that depend on those classes without matching project/plugin definitions; keep your minimal 2D test self-contained (`Texture2D` only).

### 2. Add a minimal original 2D texture

- For a **new** asset, place an original PNG (for example `T_Sample2D.png`) under a mod-owned folder such as `Content/Mods/Sample2D/T_Sample2D` (package path `/Game/Mods/Sample2D/T_Sample2D`).
- For an **override**, mirror the game's `/Game/...` package path (for example `Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010`). Use [the asset export workflow](ASSET_EXPORT.md) to inspect paths from files you own; exported assets are references for analysis, not a source of copied game content.
- Keep compression/sRGB settings standard for UI/2D (`TextureGroup = UI` or `World`, sRGB enabled).

### 3. Enable IoStore packaging and cook

In **Project Settings > Packaging**:

1. Enable **Use Io Store** (`bUseIoStore = true`) so packaging emits a matched `.pak`, `.utoc`, and `.ucas` triple.
2. Enable **Generate Chunks** if splitting into chunked paks (`*chunk1*` / `*_P`), or package a single non-encrypted chunk.
3. Set target platform to **Windows (`Win64`)** and cook/package the content.
4. Confirm the output directory contains all three matched files: `<Name>.pak`, `<Name>.utoc`, and `<Name>.ucas`.

Container metadata observed on the shipped game's `PUKEY_GODDESS_SHOT_TRICK-Windows.utoc` (via `retoc info`):
- IoStore version: `ReplaceIoChunkHashWithIoHash`
- Container header version: `SoftPackageReferencesOffset`
- Mount point: `../../../`
- Compression: `Oodle`

### 4. Stage, verify, and cleanly remove

1. Copy the matched triple into `Mods/<YourModId>/paks/<Name>.pak`, `<Name>.utoc`, and `<Name>.ucas`.
2. Ensure `mod.json` does not disable paks (`"paks": false` disables staging; default is auto-detect).
3. Launch the game. At startup, the loader copies complete triples to:
   `PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/PNDM_<YourModId>_<Name>_P.{pak,utoc,ucas}`
   alongside `.pndmsig` sidecar files. Incomplete triples (missing any of `.pak`, `.utoc`, or `.ucas`) are skipped with a warning.
4. To undo cleanly, disable or remove the mod from `Mods/` and restart the game. On restart, the loader deletes only its own `PNDM_*` (and legacy `PGST_*`) files and sidecars from `Content/Paks/~mods/`, leaving other files untouched.

Do not use save/progression changes as a pak validation technique. Validate against a non-progression target (such as loading the texture path or inspecting it on the title screen).

## Verification status and external tooling blockers

### Verified in isolated live probes (`--slot 1`)

- **Loose PNG/WAV/MP4 reversibility:** Verified live in an isolated `-nullrhi` session (`png_import`, `png_add_restore`, `png_swap_restore` on `BCS_DrinkDataAsset.Icon`, `wav_add_restore`, `wav_play_stop` / `wav_voice_restore` failing soft without an audio output device, and `mp4_replace_restore` redirecting and restoring `FileMediaSource.FilePath`).
- **Pak staging and clean removal under `Content/Paks/~mods/`:** Verified live across two isolated `-nullrhi` sessions: startup staged `PNDM_<id>_<stem>_P.{pak,utoc,ucas}` + `.pndmsig` into `Content/Paks/~mods/`, and removing the mod deleted all staged `PNDM_*` files and sidecars on restart.

### External tooling blockers (separate from loose artwork)

- **UE 5.8 cooking toolchain unavailable:** `UnrealEditor` / `UnrealPak` (UE 5.8) are not installed in the verification environment, and `retoc` (`to-zen` supports up to `UE5_7`) does not cook raw PNGs into UE 5.8 `.uasset`/IoStore containers. Freshly cooked UE 5.8 2D `.pak/.utoc/.ucas` asset resolution is therefore unverified in this environment and requires a local UE 5.8 installation.
- **Headless DX11 display server unavailable:** `Xvfb` is not installed in the verification environment (and `-RenderOffscreen -dx11` without an X11 display exits before title), so visible DX11 texture rendering via `Xvfb` could not be executed here.

Related references: [mod folder and pak staging](MODDING.md#content-paks),
[asset export tools and limitations](ASSET_EXPORT.md), [runtime assets API](api/assets.md), [audio and video API](api/media.md).
