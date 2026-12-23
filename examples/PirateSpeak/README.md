# Pirate Speak Translation (`PirateSpeak`)

Ahoy, matey! This mod transforms **PUKEY GODDESS SHOT TRICK** (*Drunken Goddess Reflux*) into full Pirate Speak and demonstrates PandemoniumAPI's runtime asset overlay pipeline:

- **Full Text Translation**: All 1,447 game strings across all 17 text groups (`UI`, `Drink`, `Trick`, `FamRule`, `SoulsSkill`, `Bar_Souls`, `Bar_Femme`, `BarTalk`, `Battle`, `Event`, `Help`, `Item`, `Past`, `System`, `Trophy`, `EndingCall`, `DEMO`) registered as a selectable `"Pirate"` (`"Pirate Speak"`) language bundle.
- **Chroma-Key Pirate Hat Overlays**: Ships 50 hand-drawn `#00FF00` green-screen `.mp4` overlay clips under `overlays/Content/Bacchus/Movie/Fam/` and loads them automatically at runtime with `Mod.assets.replaceFromFolder("overlays", { overlay = true })` — compositing the pirate hat on top of Femme's original animations without redistributing any game videos, textures, or `.uasset` files.
- **Optional Pirate-Japanese Voice Dub (`VOICEVOX:春歌ナナ`)**: Includes the complete Pirate-Japanese voice script (`tools/pirate_ja_voices.json`) and a local batch generator (`tools/generate_voices.py`) for **VOICEVOX**. When local original voice WAVs are available, the generator calibrates each line against the original clip for voiced duration, punctuation pauses, leading/trailing silence, median pitch, intonation range, and loudness.

## Installation

1. Copy the `PirateSpeak` folder into `<game>/Mods/PirateSpeak/`.
2. Launch the game and enable or disable **Pirate Speak Translation** in the Mods menu.

## Authoring & Rebuilding Video Overlays

`tools/overlay_frames.py` splits reference `.mp4` clips into deduplicated key frames for drawing in Krita (or another image editor) and reassembles transparent PNGs onto a `#00FF00` chroma-key background matching each clip's exact resolution, frame rate, and frame count:

1. Extract unique frames from your own local reference `.mp4` clips (do not distribute the reference videos):
   ```sh
   python3 tools/overlay_frames.py extract --input <path-to-reference-Movie/Fam> --frames krita_frames
   ```
2. Draw your overlay additions on a transparent layer above each `krita_frames/<clip>/ref_XXXX.png` and export RGBA PNGs as `krita_frames/<clip>/overlay_XXXX.png` (or overwrite `ref_XXXX.png` with transparent RGBA artwork; `build` and `stats` auto-detect both).
3. Check progress and rebuild the `#00FF00` green-screen `.mp4` overlays into `overlays/Content/Bacchus/Movie/Fam/`:
   ```sh
   python3 tools/overlay_frames.py stats
   python3 tools/overlay_frames.py build
   ```
4. Launch or reload the game — `main.lua` loads everything under `overlays/` with `{ overlay = true }`.

## Generating the Pirate-Japanese Voice Dub (Optional)

1. Start a local [VOICEVOX](https://voicevox.hiroshiba.jp/) Engine (default `http://127.0.0.1:50021`) and make sure `ffmpeg` is on your `PATH` (or pass `--format wav`). Install `numpy` (`python3 -m pip install numpy`) to enable per-clip calibration.
2. Run:
   ```sh
   python3 tools/generate_voices.py
   ```
   This renders the Pirate-Japanese lines with **Haruka Nana (春歌ナナ)** into `replace/Content/Bacchus/Audio/Voice/<KEY>.ogg` (skipping non-verbal laughs/groans/puke SFX so the original reactions remain intact).
   - If the original game voice WAVs are found (default: `reference/assets/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice` in the workspace, or pass `--reference-dir PATH`), each line is tuned per clip for duration, pauses, pitch, intonation, and loudness. Pass `--no-calibrate` to use only the fixed mood presets, or `--verbose-calibration` to inspect the per-pass measurements.
3. Place a `.voices_ready` marker file in `replace/` and launch or reload the game — `main.lua` automatically loads any voice files present in `replace/` onto the `"voice"` bus.

## Editing Translations

- Edit `translations/pirate.json` (grouped by the 17 game text categories). Keep `{0}` placeholders intact.

## Credits

- Pirate-Japanese voice synthesis powered by **VOICEVOX:春歌ナナ** (when generated with `tools/generate_voices.py`).
- No copyrighted game textures, videos, audio, or `.uasset` files are redistributed by this mod.
