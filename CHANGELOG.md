# PandemoniumLoader changelog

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
