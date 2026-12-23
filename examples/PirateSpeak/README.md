# Pirate Speak Translation (`PirateSpeak`)

Ahoy, matey! This mod transforms **PUKEY GODDESS SHOT TRICK** (*Drunken Goddess Reflux*) into full Pirate Speak and demonstrates PandemoniumAPI's runtime asset overlay pipeline:

- **Full Text Translation**: All 1,447 game strings across all 17 text groups (`UI`, `Drink`, `Trick`, `FamRule`, `SoulsSkill`, `Bar_Souls`, `Bar_Femme`, `BarTalk`, `Battle`, `Event`, `Help`, `Item`, `Past`, `System`, `Trophy`, `EndingCall`, `DEMO`) registered as a selectable `"Pirate"` (`"Pirate Speak"`) language bundle.
- **Chroma-Key Pirate Hat Overlays**: Ships **50** hand-drawn `#00FF00` green-screen zero-latency `.mp4` overlay clips under `overlays/Content/Bacchus/Movie/Fam/` and **67** transparent RGBA PNG overlays (bar standing sprites + battle flipbooks) under `overlays/Content/Bacchus/Art/Character/Fam/Texture/`, loaded automatically at runtime with `Mod.assets.replaceFromFolder("overlays", { overlay = true })` — compositing the pirate hat on top of Femme's original animations without redistributing any game videos, textures, or `.uasset` files.
- **Pirate-Japanese Voice Dub (`VOICEVOX:春歌ナナ`)**: Includes the complete Pirate-Japanese voice script (`tools/pirate_ja_voices.json`) and a local batch generator (`tools/generate_voices.py`) for **VOICEVOX**. When local original voice WAVs are available, the generator calibrates each line against the original clip for voiced duration, punctuation pauses, leading/trailing silence, median pitch, intonation range, and loudness.

## Installation

1. Copy the `PirateSpeak` folder into `<game>/Mods/PirateSpeak/`.
2. *(Recommended, requires `ffmpeg` on `PATH`)* Pre-composite the video overlays against your local game `.pak` for instant, zero-drift single-plane playback on Pre-Duel and Battle screens:
   ```sh
   PandemoniumInstaller pndm overlays build
   ```
   This writes a local SHA-256 cache under `<game>/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/cache/overlays/` (subsequent runs reuse cached clips in milliseconds) and works on both Windows and Linux/Steam Deck. If skipped, the loader automatically falls back to runtime overlays.
3. Launch the game and enable or disable **Pirate Speak Translation** in the Mods menu.

## Authoring & Rebuilding Overlays

Two one-command scripts wrap `tools/overlay_frames.py` (which also exposes `stats` and `preview`):

1. **Create all reference images** (deduplicated `.mp4` key frames + static/flipbook `PNG_Overlays/` + manifests; do not distribute reference game art):
   ```sh
   python3 tools/extract_overlays.py --input <path-to-Movie/Fam> --png-input <path-to-Fam/Texture>
   ```
2. Draw your overlay additions on a transparent layer in Krita and save RGBA PNGs (either as `krita_frames/<clip>/overlay_XXXX.png` or overwriting `ref_XXXX.png` / `PNG_Overlays/.../*.png` with transparent RGBA artwork; delete any blank frames you do not need).
3. **Build all overlays into `overlays/`** (`#00FF00` green-screen zero-latency `.mp4`s + only edited RGBA PNGs — untouched originals are automatically skipped via SHA-256):
   ```sh
   python3 tools/build_overlays.py
   ```
4. Check progress or preview a clip anytime:
   ```sh
   python3 tools/overlay_frames.py stats
   ```
5. Launch or reload the game — `main.lua` loads everything under `overlays/` with `{ overlay = true }`.

## Generating Voices & Replacing Any Game Audio

`tools/pirate_ja_voices.json` catalogs all **890** audio files in the game, clearly tagged by `category` so modders can swap only spoken lines, dub non-verbal reactions too (e.g., for a male/different character voice), or replace music and SFX:

| Category | Count | Mixer Bus | Mode | Folder |
|---|---:|---|---|---|
| `voice_dialogue` | 665 | `voice` | TTS (default) | `replace/Content/Bacchus/Audio/Voice` |
| `voice_nonverbal` | 33 | `voice` | TTS (opt-in) | `replace/Content/Bacchus/Audio/Voice` |
| `voice_unscripted` | 11 | `voice` | Manual / add text | `replace/Content/Bacchus/Audio/Voice` |
| `sfx_vocal` | 13 | `sfx` | Manual audio | `replace/Content/Bacchus/Audio/SE` |
| `sfx` | 131 | `sfx` | Manual audio | `replace/Content/Bacchus/Audio/SE` |
| `bgm` | 31 | `music` | Manual audio | `replace/Content/Bacchus/Audio/BGM` |
| `me` | 6 | `music` | Manual audio | `replace/Content/Bacchus/Audio/ME` |

1. Start a local [VOICEVOX](https://voicevox.hiroshiba.jp/) Engine (default `http://127.0.0.1:50021`) and make sure `ffmpeg` is on your `PATH` (or pass `--format wav`). Install `numpy` (`python3 -m pip install numpy`) to enable per-clip calibration.
2. Inspect the catalog or scaffold empty replacement folders anytime:
   ```sh
   python3 tools/generate_voices.py --status
   python3 tools/generate_voices.py --list-category voice_nonverbal
   python3 tools/generate_voices.py --list-category sfx_vocal
   python3 tools/generate_voices.py --scaffold-audio-dirs
   ```
   If the game adds new WAVs in an update, run `python3 tools/generate_voices.py --sync-reference <path-to-Content/Bacchus/Audio>` to append them without overwriting your edits.
3. Generate the voice dub:
   ```sh
   python3 tools/generate_voices.py
   ```
   - Default generates the 665 `voice_dialogue` clips with **Haruka Nana (春歌ナナ)** into `replace/Content/Bacchus/Audio/Voice/<KEY>.ogg` (skipping non-verbal laughs/hums/groans/puke SFX so the original reactions remain intact).
   - Pass `--include-nonverbal` (or `--categories voice_dialogue,voice_nonverbal`) to also dub the 33 `voice_nonverbal` reactions using each entry's `recommended_mood` (useful when swapping to a completely different voice/gender).
   - If the original game voice WAVs are found (default: `reference/assets/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice` in the workspace, or pass `--reference-dir PATH`), each line is tuned per clip for duration, pauses, pitch, intonation, and loudness. Pass `--no-calibrate` to use only the fixed mood presets, or `--verbose-calibration` to inspect the per-pass measurements.
4. Enable replacement folders by placing marker files in `replace/` (the generator creates `.voices_ready` automatically):
   - `replace/.voices_ready` → loads `replace/Content/Bacchus/Audio/Voice` on the `"voice"` bus.
   - `replace/.music_ready` → loads `replace/Content/Bacchus/Audio/BGM` and `replace/Content/Bacchus/Audio/ME` on the `"music"` bus.
   - `replace/.sfx_ready` → loads `replace/Content/Bacchus/Audio/SE` (including `Footstep/` and `sfx_vocal` clips) on the `"sfx"` bus.

## Editing Translations

- Edit `translations/pirate.json` (grouped by the 17 game text categories). Keep `{0}` placeholders intact.

## Credits

- Pirate-Japanese voice synthesis powered by **VOICEVOX:春歌ナナ** (when generated with `tools/generate_voices.py`).
- No copyrighted game textures, videos, audio, or `.uasset` files are redistributed by this mod.
