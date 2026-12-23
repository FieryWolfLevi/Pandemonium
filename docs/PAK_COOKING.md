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
   alongside `.pndmsig` sidecar files holding a full-content `v2` digest of each source file. Incomplete triples (missing any of `.pak`, `.utoc`, or `.ucas`) are skipped with a warning. On the next launch a same-size edit anywhere in a triple member (even with unchanged timestamps) is detected and staged without renaming or toggling the mod, and the staged destination bytes are also verified against the source digest so a same-size damaged or interrupted copy with an intact sidecar is repaired; unchanged verified sets are not re-copied. Unreadable destination copies fail closed and are retried without marking a failed set current. Failed copies and old-format/missing sidecars are handled as described under [content paks](MODDING.md#content-paks).
4. To undo cleanly, disable or remove the mod from `Mods/` and restart the game. On restart, the loader deletes only its own `PNDM_*` (and legacy `PGST_*`) files and sidecars from `Content/Paks/~mods/`, leaving other files untouched.

Do not use save/progression changes as a pak validation technique. Validate against a non-progression target (such as loading the texture path or inspecting it on the title screen).

## Advanced mesh and animation montage cooking (UE 5.8 IoStore)

Loose runtime helpers (`Mod.assets`, `Mod.audio`, `Mod.media`) handle 2D textures, audio, and video without cooking, but **`UStaticMesh`, `USkeletalMesh`, `USkeleton`, `UAnimSequence`, and `UAnimMontage` assets must be cooked by Unreal Engine 5.8** into a matched `.pak`/`.utoc`/`.ucas` IoStore triple.

### When cooking is required

- **Static & skeletal meshes (`UStaticMesh`, `USkeletalMesh`):** Custom 3D props, bottles, cards, or character/avatar meshes require cooked mesh, material, and texture packages.
- **Animation sequences & montages (`UAnimSequence`, `UAnimMontage`):** Custom animations played through `Mod.anim` (or replacing existing game montages) require cooked animation assets bound to a compatible `USkeleton`.
- **Self-contained packages vs. `BCS_*` classes:** Do not reference game-specific `/Script/Bacchus` (`BCS_*`) C++ classes inside cooked assets unless your authoring project has matching class/struct definitions. Keep cooked mesh/montage paks self-contained (mesh, material, textures, skeleton, anim sequence, montage) and wire them at runtime via `Mod.anim`, `Mod.safe`, or `ReplaceReferences`.

### Skeleton, slot, and material compatibility

Before authoring a mesh or montage replacement, inspect the target asset's structure from your own local export (`retoc to-legacy` + `modders-tools/cli.py snapshot` / `index query`) and live reflection (`Mod.debug.dump` / `Mod.debug.inspect`):

1. **Skeletal meshes (`USkeletalMesh`):** Match the target `USkeleton` bone hierarchy, bone names, root scale, pivot/origin, and material slot names/order so existing materials and animations bind without distortion.
2. **Animation montages (`UAnimMontage`):** Match the target `USkeleton` and the exact **AnimSlot** name (e.g. `DefaultSlot` or the slot configured in the target `AnimBlueprint`) so `Mod.anim.play` or montage replacement blends on the expected layer.
3. **Static meshes (`UStaticMesh`):** Match world scale, orientation, and material slot indices if replacing an existing prop via package path override or `ReplaceReferences`.

### Packaging and runtime wiring

1. Author under **UE 5.8** (`Win64`), with **Use Io Store** (`bUseIoStore = true`) and **Oodle** compression enabled, targeting the same IoStore container metadata (`ReplaceIoChunkHashWithIoHash`, `SoftPackageReferencesOffset`, mount point `../../../`).
2. For an **in-place override**, mirror the exact `/Game/...` package path (for example `Content/Bacchus/...`). For a **new additive asset**, cook under a mod-owned path such as `Content/Mods/<YourModId>/...` (`/Game/Mods/<YourModId>/...`) and load/play it at runtime using `LoadAsset` + `Mod.anim` or `Mod.safe.patchProperty` / `ReplaceReferences`.
3. Stage the matched `<Name>.pak`, `<Name>.utoc`, and `<Name>.ucas` triple in `Mods/<YourModId>/paks/`. The loader stages them as `PNDM_<YourModId>_<Name>_P.{pak,utoc,ucas}` and removes them cleanly when the mod is disabled or removed.

## Verification status and external tooling blockers

### Verified in isolated game sessions

- **Loose PNG/WAV/MP4 reversibility:** Verified live in an isolated `-nullrhi` session (`png_import`, `png_add_restore`, `png_swap_restore` on `BCS_DrinkDataAsset.Icon`, `wav_add_restore`, `wav_play_stop` / `wav_voice_restore` failing soft without an audio output device, and `mp4_replace_restore` redirecting and restoring `FileMediaSource.FilePath`).
- **Pak staging and clean removal under `Content/Paks/~mods/`:** Verified live across two isolated `-nullrhi` sessions: startup staged `PNDM_<id>_<stem>_P.{pak,utoc,ucas}` + `.pndmsig` into `Content/Paks/~mods/`, and removing the mod deleted all staged `PNDM_*` files and sidecars on restart.

### External tooling blockers (separate from loose artwork)

- **UE 5.8 cooking toolchain unavailable:** `UnrealEditor` / `UnrealPak` (UE 5.8) are not installed in the verification environment, and `retoc` (`to-zen` supports up to `UE5_7`) does not cook raw PNGs into UE 5.8 `.uasset`/IoStore containers. Freshly cooked UE 5.8 2D `.pak/.utoc/.ucas` asset resolution is therefore unverified in this environment and requires a local UE 5.8 installation.
- **Headless DX11 display server unavailable:** `Xvfb` is not installed in the verification environment (and `-RenderOffscreen -dx11` without an X11 display exits before title), so visible DX11 texture rendering via `Xvfb` could not be executed here.

Related references: [mod folder and pak staging](MODDING.md#content-paks),
[asset export tools and limitations](ASSET_EXPORT.md), [runtime assets API](api/assets.md), [audio and video API](api/media.md).
