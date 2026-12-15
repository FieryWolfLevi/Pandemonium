# PandemoniumLoader changelog

## 1.2.0

- Download the new Windows or Linux installer for a resizable interface with a wordmark that fills during installation and drains during removal.
- After installation, choose **Open Mods folder** to add mods or **Launch game** to start playing.
- Windows now opens the installer without a console window. Proton override details appear only on Linux.
- The installer reports the release version in its command-line output and installation records.
- Updated the audio, Lua and signing dependencies. The mod API remains at 1.4.0.
- Added `Mod.addCard` with 4-rank art (`card_1.png`–`card_4.png` or explicit paths), background/fallback art, localized text, scripted effects, and dynamic rank transitions.
- Added `Mod.addRule` (alias for `Mod.game.famRules.add`) with `rerolls`, `hiddenAbvs`, `excludeFromChaosTrick`, and `challengeMultipliers`, plus `Mod.game.drinks.hideAbv` and `Mod.battle.excludeFromChaosTrick`.
- Added `Mod.game.minigames` (Heaven or Hell speed/outcome controls, coin-flip events, and trick glass-pick AI hooks) and `Mod.battle.setMaxIntox`.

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
