# Local cooked asset export

These tools inspect cooked game assets for mod development. They are local analysis utilities: converted images/audio/data are useful for finding source paths and values, but they do not rebuild or install a mod. Game files are not included in this repository; point the tools at your own game install or archive directory.

## Requirements

- Python 3.10 or newer. Run commands from the folder containing `modders-tools/` in the
  [tools ZIP](https://github.com/FieryWolfLevi/Pandemonium/releases/latest/download/PandemoniumModdersTools.zip)
  or a source checkout. On Windows, use `py -3` instead of `python3`.
- `numpy` and Pillow (`PIL`) for `ue_convert.py`: `python3 -m pip install numpy Pillow`. `setup-workspace` offers to install them; if they are absent, texture conversion is skipped with one note and texture assets are kept as raw `.uasset`/`.uexp` files while other conversion continues.
- For `.pak` entries compressed with Oodle, the matching Oodle shared library is required. Public source checkouts do not include it. Put `oo2core_*_win64.dll` (Windows) or `liboo2core*.so*` (Linux) in `modders-tools/oodle/` and `pak_extract.py` finds it automatically; otherwise pass `--oodle /path/to/library` or set `OODLE_LIB`. The script also checks `third_party/retoc/bin/liboo2corelinux64.so.9` if present. About 1,600 of the Pandemonium pak entries use Oodle; without a library they are skipped and the rest still extract.
- For IoStore `.utoc/.ucas` conversion, install/build `retoc`; public source checkouts do not include its binary. The game's main content (including `Text`/localization and most assets) lives in those containers, so `retoc` is required for a complete export. Put `retoc.exe` (Windows) or `retoc` (Linux) in `modders-tools/retoc/` and `pak_extract.py` finds it automatically; otherwise pass `--retoc /path/to/retoc` or set `PANDEMONIUM_RETOC`. Without it, only loose `.pak` entries are extracted.
- Optional audio decoding (required for `.wav` output and `export-voices catalog`): executable `vgmstream-cli`; public source checkouts do not include its binary. Put `vgmstream-cli.exe` (with its `.dll` files on Windows) or `vgmstream-cli` (Linux/macOS) in `modders-tools/vgmstream/` and `ue_convert.py` finds it automatically; otherwise pass `--vgmstream /path/to/vgmstream-cli`, set `PANDEMONIUM_VGMSTREAM`/`VGMSTREAM`, or put it on `PATH`. The script also checks `third_party/vgmstream/` if present. Without it, Bink audio is retained as `.binka`.

`pak_extract.py` uses only Python's standard library for ordinary pak extraction. Extraction supports pak index versions 10 and newer, with no compression, zlib/gzip, or Oodle. Encrypted pak content is skipped; AES keys are not supported.

## Find the asset path for a loose replacement

1. [Extract the archives](#extract-pak-files) from your own install. If you see only package containers, use the IoStore conversion steps below.
2. Search the export by a distinctive fragment. For example, from the checkout root on Linux or macOS run `find assets_export -iname '*hellmouth*.png'`. In PowerShell use `Get-ChildItem assets_export -Recurse -Filter '*hellmouth*.png'`. Preview the matches locally to distinguish a bottle texture from a card icon.
3. Copy the path **after** `assets_export/`, including the project name and `Content/`. Use forward slashes in Lua. This is the target. The second argument is the new file relative to your mod directory.
4. Test when the object using the texture is loaded. A handle with zero changes means no live references were changed in that scan. Check the target and timing before assuming the image is wrong.

For example, place your own PNG in `Mods/MyMod/art/bottle.png`. This diagnostic replaces loaded references once and restores them after five seconds.

```lua
Mod.onTitleScreen(function()
    local target = "PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png"
    local swap, err = Mod.assets.replace(target, "art/bottle.png", { watch = false })
    if not swap then
        Mod.log.warn("Replacement failed: %s", tostring(err))
        return
    end
    Mod.log.info("Changed %d references", swap.count)
    Mod.timer.after(5000, function()
        local ok, reason = swap:restore()
        if not ok then Mod.log.warn("Restore failed: %s", tostring(reason)) end
    end)
end)
```

For dialogue, search the exported `Bacchus/Audio/Voice/` directory for the line key. For example, `BATTLE_WIN_PHASE000_010.wav` corresponds to the key `BATTLE_WIN_PHASE000_010`. See [voice replacement](api/assets.md#replace-a-voice-line) for the call. Keep the original export outside the mod.

## Generate blank card backgrounds (source checkout only)

After exporting card textures, run the following from the repository root. The script requires Pillow.

```sh
python3 tools/extract_card_levels.py assets_export/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Card
```

The tool recursively groups files ending in `_LEVEL1.png` through `_LEVEL4.png`. For each level,
it keeps pixels shared by a strict majority of cards and writes `LEVEL1.png` through `LEVEL4.png`
in the selected directory. Existing outputs are replaced. Levels with no matching cards are skipped.
Keep generated game artwork local unless you have permission to redistribute it.

## Extract pak files

From the folder containing `modders-tools/`, choose a game directory or a single archive:

```sh
python3 modders-tools/cli.py assets pak-extract /path/to/game -o ../assets_export
python3 modders-tools/cli.py assets pak-extract /path/to/game/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/PUKEY_GODDESS_SHOT_TRICK-Windows.pak -o ../assets_export
```

Positional inputs are one or more `.pak` files and/or directories. Directories are searched recursively. Matching pak files are processed by basename order; later archives can overwrite earlier output files. The default destination is `assets_export/` relative to the current working directory (ignored by the repo's `.gitignore`). `-o DIR` or `--out DIR` selects another destination.

The tool strips the pak mount prefix and preserves paths relative to the game root. For example, an exported asset may land at:

```text
assets_export/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png
```

This corresponds to Unreal content path `/Game/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010`.

To use the export in a mod, copy the changed file into `Mods/MyMod/replace/`, preserving the exported relative path. For example:

```text
assets_export/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png
    -> Mods/MyMod/replace/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png
```

Then call the folder helper from the mod's `main.lua`:

```lua
local count, errors = Mod.assets.replaceFromFolder("replace/")
if count == nil then
    Mod.log.warn("asset replacement failed: %s", tostring(errors))
else
    if errors then
        for _, message in ipairs(errors) do Mod.log.warn("%s", message) end
    end
    Mod.log.info("applied %d replacements", count)
end
```

The `replace/` directory mirrors the exported project-relative path, including the project folder and `Content/`. The helper maps that file to the corresponding asset target. See the [bulk replacement reference](api/assets.md#bulk-replacement-from-a-folder) for supported layouts, options, and limits.

### IoStore containers

To extract paks and convert `.utoc/.ucas` containers found under a game directory:

```sh
python3 modders-tools/cli.py assets pak-extract /path/to/game --iostore \
  --retoc /path/to/retoc --oodle /path/to/liboo2corelinux64.so.9 \
  -o assets_export
```

`--iostore` discovers directories containing `.utoc` files (or directories named by `.utoc`/`.ucas` inputs), runs `retoc to-legacy` for each, then passes recovered legacy packages through `ue_convert.py`. `--retoc PATH` selects the executable. `--vgmstream PATH` selects `vgmstream-cli` for `.binka` -> `.wav` decoding. `--keep-raw` retains original Unreal package sidecars alongside converted outputs; otherwise supported packages are replaced by converted files and unsupported packages are kept raw. A nonzero result from `retoc` may still leave recoverable files, which the script processes and reports.

Oodle is only needed for pak entries that use Oodle compression. `--oodle PATH` overrides library discovery. The `--retoc` and `--vgmstream` options are relevant only with `--iostore` (or `--vgmstream PATH` directly on `ue_convert.py`).

## Convert a legacy package tree

`ue_convert.py` can also be run directly on a tree of `.uasset/.uexp/.ubulk` files, such as a staged tree produced by `retoc to-legacy`:

```sh
python3 modders-tools/cli.py assets ue-convert /path/to/legacy -o /path/to/converted
python3 modders-tools/cli.py assets ue-convert /path/to/legacy -o /path/to/converted --keep-raw -j 2
```

`-o/--out` is required. `-j/--workers` sets worker count (default 4; internally capped at four). **Use a disposable staging copy as the source:** whenever source and destination differ, raw package sidecars are moved from source into output, including with `--keep-raw`. With `--keep-raw`, raw packages for converted assets are also retained in output; without it, their raw sidecars are removed after successful conversion. Unsupported or failed packages keep their raw sidecars in output either way. Source and destination may be the same for in-place conversion, but back up important data first.

## What conversion supports

- Texture2D and TextureCube become PNG for supported cooked formats. Only the largest stored mip is exported; cubemaps become a six-face horizontal strip. HDR values are clipped to 8-bit PNG, `G16` stays 16-bit, and no sRGB/gamma conversion is applied.
- SoundWave payloads become WAV/OGG when the package contains those payloads. Bink audio is decoded to WAV when `vgmstream-cli` is available; otherwise its UEBA container and streamed chunks are retained as `.binka`.
- DataTables with recognized player-level and staff-roll row layouts become JSON.
- FileMediaSource and FontFace wrappers are dropped only when the corresponding media/font file is already present.
- Unsupported assets, including meshes and unknown DataTable layouts, are preserved as raw Unreal packages. This utility does not export every asset class, reconstruct an editable Unreal project, cook replacement assets, or verify in-game pak mounting.

For using exported paths to build and verify content mods, see [Content paks in the modding guide](MODDING.md#content-paks) and the [content pak cooking guide](PAK_COOKING.md). The cooking guide describes an author-side workflow and the current toolchain validation limits.
