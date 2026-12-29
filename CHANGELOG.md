# PandemoniumLoader changelog

## 1.4.0

### Playing with mods

- **Reload from the Mods menu.** Toggle or reload Lua mods without leaving the title screen. Failed mods are identified individually, and the menu tells you when a restart is required. Pak changes and native plugins still require a restart.
- **See what else is installed.** Search installed mods and inspect external scripts, pak files and native plugins in the Mods menu or installer. External entries are read-only. Finding a file does not establish that it loaded or won a conflict.
- **Recover from failures.** Safe boot, repeated-error handling and startup log rotation make broken mods easier to diagnose. Reload cleans up callbacks, input locks and settings handles from previous activations.
- **Menus and controls.** Improved keyboard and controller focus, overlapping panels, early clicks on the Mods button and returning to the title screen after gameplay.
- **Updates.** Fixed a Windows staging operation that could report “Access is denied” in writable folders. Improved recovery after interrupted updates. If an older loader cannot stage the update, install 1.4.0 manually. The complete in-game update and rollback cycle still needs confirmation on native Windows.

### Creating mods · API 1.5.0

- **Check compatibility at runtime** with `Mod.hasFeature`, `Mod.requireFeature` and `Mod.features`. See the [compatibility guide](docs/api/compatibility.md) for minimum versions.
- **Battle and storytelling tools.** Control battle pacing, inspect glass positions, modify selections and work with hand limits. New examples cover [battle speed](examples/BattleSpeed) and [glass interactions](examples/GlassTools). Expanded dialogue, cutscene and audio controls.
- **Mod authoring.** Create a drink mod from a starter, check a mod and build a shareable ZIP from the workspace. The installer can inspect a folder or archive without running its code.
- **Optional compatibility.** Mods can opt into a documented subset of external 4.0-style Lua APIs. Standalone x64 DLL/ASI plugins require an explicit manifest and user approval. Native code runs inside the game without a sandbox; enable only plugins you trust.
- **Local integrations.** The experimental [local event bridge](docs/api/local_bridge.md) is opt-in.
- **State and lifecycle.** Improved run resets, profile changes and persistence across reloads. Retired mods can no longer overwrite the new activation’s settings or saved state.

## 1.3.3

- **Panel controls (#35):** Centre button text with native padding. Set panel or row colours, tint the original artwork, or use solid fills with hover and press feedback. `background` takes precedence over `tint` at the same level; `hoverTint` overrides the hovered tint or solid hover fill, and a tint-only button uses `tint` for its hovered state when `hoverTint` is absent. Checkboxes inherit the panel's button styling, label the full-row pointer target while keeping the native checkbox in sync, and bind native checkbox state changes when available. Ordinary button clicks and checkbox changes no longer rebuild the panel. Failed foreground colour assignments are reported and warn once through `nav_style_fill` while still applying the working fields and styles. Settings panels forward these button defaults, and stock input, font, native padding and scaling paths are unchanged.
- **Panel themes:** Configure backdrop opacity, inner or outer frames, padding and title styling. Native frames use the game's green heading or stay blank when no title is supplied; with `frame.asset = true` (or a bare native frame), supplied solid colour/width/padding are ignored unless the solid fallback is used. See `examples/PanelLab` and the updated Lua annotations.
- **Sliders:** Keep the readout and callbacks in sync with thumb movement even when the game omits the change event. Preserve arrow controls without repositioning the thumb mid-drag.
- **State and profiles:** Check file writes, flushes and closes. Keep unsaved state retryable and restore the profile list and active selection if a rename or deletion cannot be saved.
- **Pak mods:** Detect same-size edits in the middle of files and repair incomplete or modified staged copies.
- **Maintenance:** Update the release action to 3.0.6 (#31), installer `eframe` to 0.38.1 (#32), audio decoding for Symphonia 0.6.1 (#33) and the updater's `base64` test dependency to 0.23.1 (#34). Refresh third-party notices.
- **Translations, live localization & voice fixes:** Use native `ULocalizeTextData` refresh, hook `SetLanguageByIndex`, skip `SYS_VERSION_*` entries during translation overrides, pin imported textures and text assets in `ReferencedObjects` to prevent GC eviction, observe new `AudioComponent` instances plus UI/SE audio hooks so C++-triggered voices (Title Settings and intro cutscene) play replacements, and reduce `onEnterRoom` polling hitches.
- **Asset overlays & pre-load video cache:** Add `Mod.assets.overlay` and `Mod.assets.replaceFromFolder(..., { overlay = true })` to stack transparent PNG and `#00FF00` green-screen `.mp4` overlays without redistributing game files. Add `PandemoniumInstaller pndm overlays build` / `status` (pure-Rust UE5 `.pak` v11/v12 reader + host `ffmpeg` pre-compositor caching under `PandemoniumLoader/cache/overlays/`) for instant zero-drift single-plane video playback, strengthen `MediaPlayer:OpenSourceWithOptions`, `OpenSourceLatent` and `BCS_MediaPlayerHandler:OpenSource` hooks, support `/replace/content/` subfolder paths in `Mod.assets.replaceFromFolder`, and discover `BP_LookPlayerCamera_C` immediately via `GameplayStatics:GetActorOfClass`.
- **Gameplay & performance fixes:** Make `Mod.nextDrinkModifier` / Sinoff Ice activate immediately on the next drink by resetting the per-turn guard in `SelectedGlassBoth`, preferring `GlassPlacementHandler.GlassesOnBoard` with `GetAddress()` and `bIsReverseGlassSelect` matching, and refreshing Round 2+ Blueprint hooks in `api/game_drinks_ext.lua` and `api/game_phases.lua`. Cut startup, drink-time, and idle hitches by switching native `world_context` to `find_all_of` (eliminating 615 ms `ImportTexture` scans), replacing leaking `GetAllActorsOfClass` calls with `GetActorOfClass`, adding a zero-cost 16:9 idle mode to `Ultrawide`, throttling `overlay.lua` search probes during active battle, checking `StaticFindObject` before `LoadAsset` in `media.lua`, pooling banner widget trees in `ui_widgets.lua`, and caching post-process targets in `world.lua`.
- **Examples:** Add [PirateSpeak](examples/PirateSpeak) (Pirate Speak translation, 50 video + 67 PNG pirate-hat overlays, Krita frame tools, a full 890-file categorized audio catalog across `voice_dialogue`, `voice_nonverbal`, `voice_unscripted`, `sfx_vocal`, `sfx`, `bgm`, and `me`, and an optional VOICEVOX dub generator supporting `--include-nonverbal`, `--status`, `--list-category`, `--scaffold-audio-dirs`, and `--sync-reference`). Update the example mod and `LuaConsole` manifests and the starter manifest/docs to target game 1.0.2.
- **API sweep & validation:** Reject invalid durations in `Mod.game.souls.acquire`, add the `tests/test_api_sweep.lua` regression suite, and close LuaLS/reference-doc gaps across `api/types/` and `docs/api/`.

## 1.3.2

- **Crash fix:** `Mod.enum` and `GetEnum` no longer stall or crash the game on lookup. Unknown names return `nil, err`.
- **Gameplay:** Fixed level table reads, temporary card descriptions, hand refresh and cleanup. Removing a status now calls `onExpire` with the removal reason. Forced minigame outcomes and route completion callbacks now reflect the current state. Live level snapshots remain read-only.
- **Translations:** `Mod.text.registerBundle` now updates live localization rows and matching `TextBlock`/`RichTextBlock` widgets, including rebuilt menus, dynamic `SetText` updates and dialogue lines. Restoring a bundle preserves independent text changes. Duplicate source claims, including an unchanged/equal-intent row, are left unchanged instead of overwriting; identical differing targets still translate. Key-first overrides whose key is also a language code are no longer misclassified (including built-in outer codes with a custom/bundle language inside and no game row); explicit custom-language-first and the documented built-in+built-in language-first ambiguity remain. Base languages switch the game culture; custom languages remain selectable through `Mod.text.setLanguage`, outside the game's language picker, and never overwrite base-language rows. Custom-language voice replacements match both the base-culture source line and the custom text; duplicate displayed lines choose deterministically and base-source lines distinguish keys where they differ, with a failed file falling through to the next matching key. `Mod.text.format` returns unknown tokenless strings as literal templates.
- **Assets and voice replacements:** `Mod.assets.replaceFromFolder` accepts direct `voice/`, `Game/...` and `text/` subfolders in addition to project `Content/...` trees. Deep mod folders fall back to the real/native directory listing when the startup filesystem index only covers shallow levels, so deep voice files are found. Zero-file scans log an `[assets]` warning, and hidden dotfiles/markers are ignored by the scan. Voice replacements keep their shared dialogue handler when the mod that first installed it is disabled while another mod still replaces a voice.
- **World and dialogue:** Fixed actor spawning, positioning and cleanup, Battle camera effects, free-camera movement and restoration, room transitions, proximity prompts, subtitle dismissal and interactive dialogue choices.
- **Custom content:** Fixed asset reference restoration, custom card headers, activation and collection entries, rule registration, mid-session drinks and soul discovery.
- **Mod UI:** Improved button and slider layout. Sliders now update in place, the inspector displays object properties, and startup no longer logs warnings for each missing rule hook candidate.
- **Mod author tools:** Added a downloadable starter mod, searchable API reference and project-based guides. Generated workspaces are portable and packaged SDK links now work offline.

## 1.3.1

- **Startup reliability (Windows):** Ignore threads that exit between snapshot and suspension (`ERROR_INVALID_PARAMETER` / non-`STILL_ACTIVE` exit code), log Win32 `GetLastError()` codes for failed threads, and retry detour thread suspension up to 4 times before aborting.
- **Much faster startup:** Replaced full `GUObjectArray` index builds during M2b/M4/M6 startup with early-exit direct path lookups, batched `name_index_limit` scans via `read_slot_snapshots`, reused the calibrated limit across M4, and preloaded the shared Lua modules on a background thread while the engine boots.
- **Lower idle tick cost & smoother Mods panel close:** Throttled the idle rotating reflection sweep when `GUObjectArray` is caught up, tightened per-tick budget checks from every 16 slots to every 4 slots, and initialized/cached `PlayerController` lookup in the Mods menu so closing the panel no longer triggers a ~200 ms `FindFirstOf("PlayerController")` stall.
- **Update indicator & one-click installer in the Mods menu:** Started the background release check (`pndm-update`, 6-hour ETag cache) on boot, added a bottom-left out-of-date / update-ready notice in the title-screen Mods panel, and added an **Install** button backed by `pndm_update::stage_now` / `PNDM.installUpdate()` that downloads, verifies (embedded minisign + per-file SHA-256), and stages verified updates into `update/pending/` with live progress and retryable error reporting.
- **Title & example mod polish:** Mirrored the title-screen Mods button horizontal inset with the left column, updated `SkipIntro` (`1.1.1`) to also check `WB_Boot_C.MediaPlayer`, and updated `Ultrawide` (`1.4.4`) so the ornate frame stays stretched and above edge buttons across title returns.

## 1.3.0

- **Gameplay & content APIs (`1.4.0`):**
  - Added `Mod.addDrink` and `Mod.nextDrinkModifier` for custom drinks, dynamic ABV, reactions, and next-drink modifiers.
  - Added `Mod.addCard` with 4-rank art (`card_1.png`–`card_4.png` or explicit paths), background/fallback art, localized text, scripted effects, and dynamic rank transitions.
  - Added `Mod.addSoul` with slot grants, persistence, and expiration.
  - Added `Mod.addRule` (alias for `Mod.game.famRules.add`) with `rerolls`, `hiddenAbvs`, `excludeFromChaosTrick`, and `challengeMultipliers`, plus `Mod.game.drinks.hideAbv` and `Mod.battle.excludeFromChaosTrick`.
  - Added `Mod.battle` controls (`onPhase`, `everyNTurns`, `everyNGlasses`, `getGlasses`, `modifyGlass`, `forceGlassPick`, `skipTurn`, temp hand tokens, `endsCardPhase`, `setMaxIntox`) and `Mod.game.minigames` (Heaven or Hell speed/outcome controls, coin-flip events, and glass-pick AI hooks).
- **World, UI, VFX, modes & localization:**
  - Added `Mod.ui` primitives (`banner`, `confirm`, `spendPrompt`, `choiceModal`, `settingsPanel`), `Mod.status`, and ownership-aware scheduling (`Mod.delay`, `Mod.nextTick`, `Mod.gameThread`).
  - Added reversible screen/camera effects in `Mod.fx` (`screenSmoke`, `motionBlur`, `drunkDistortion`, `vignette`, `filmGrain`, `chromaticAberration`, `flashRim`, `cameraShake`).
  - Added `Mod.text.registerBundle` for runtime locale switching, shaping, and dub sync.
  - Added custom title screens, `Mod.world.onEnterRoom`, `Mod.dialogue.injectChoice`, >20 level/story extensions, `Mod.cutscene`, `Mod.world.spawnActor` / `addInteractable`, `Mod.anim.chain` / `playAfterMatch`, custom endings & gallery (`Mod.endings`), isolated `Mod.modes.launch`, and versioned `Mod.storage.open`.
- **Steamworks networking & developer tooling:**
  - Added `Mod.net` (experimental) backed by a lazy `steam_api64.dll` Rust bridge (`pndm-net`) for Steam Lobbies and P2P messaging over Valve SDR relay.
  - Added `Ctrl+R` safe hot reload (when `"debug": true`), `Mod.debug.eventLog`, `Mod.debug.scenario`, `Mod.debug.inspector`, `Mod.debug.profiler`, `Mod.safe.*`, `Mod.random`, `Mod.counters`, `Mod.effects`, `Mod.loader.profiles`, `Mod.loader.conflicts`, and `Mod.input` (gamepad / Steam Deck detection).
  - Added `modders-tools/LuaConsole/` developer in-process Lua runner mod and updated `modders-tools/AGENTS.md` for `1.4.0`.
- **Loader performance, manifest gates & stability:**
  - Added opt-in early-stage worker initialization (`loadStage: "early"`) and manifest acceptance gates (`apiVersion`, `loadAfter`, collisions, cycles, stage ordering) while keeping `format: 1` manifests fully compatible.
  - Fixed soak-test Lua heap / RSS retention, hot-reload latency growth, slow-frame watchdogs, and `StaticConstructObject` template cloning.
  - Simplified the website's Make Mods page and GitHub `README.md`.

## 1.2.0

- Download the new Windows or Linux installer for a resizable interface with a wordmark that fills during installation and drains during removal.
- After installation, choose **Open Mods folder** to add mods or **Launch game** to start playing.
- Windows now opens the installer without a console window. Proton override details appear only on Linux.
- The installer reports the release version in its command-line output and installation records.
- Updated the audio, Lua and signing dependencies. The mod API remains at 1.4.0.

## 1.1.0

- Added the title-screen Mods menu with per-mod settings, icons, welcome audio and a shortcut to the Mods folder.
- Opening Mods before the panel is ready now builds rows incrementally. Welcome subtitles use a key-checked lookup with a fallback for changed localization tables.
- Added a delayed search for the title menu when the loader misses its creation notification.
- Moved shared Lua source reads to the loader worker and added startup timing diagnostics.
- Added safe startup and crash reporting. The installer configures the Proton DLL override on Linux.
- Separated loader and API versioning in builds, release metadata and the documentation site.
- Updated the Lua API to 1.4.0 and added the example mods [NewDrinks](examples/NewDrinks/README.md), [SkipIntro](examples/SkipIntro) and [Ultrawide](examples/Ultrawide).
- Added JSON schemas for drink and card definitions and rendered API pages.

See the [compatibility notes](README.md#compatibility-and-known-issues) before testing.
