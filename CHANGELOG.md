# PandemoniumLoader changelog

## 1.1.0 (unreleased)

- Added the title-screen Mods menu with per-mod settings, icons, welcome audio and a shortcut to the Mods folder.
- Opening Mods before the panel is ready now builds rows incrementally. Welcome subtitles use a key-checked lookup with a fallback for changed localization tables.
- Added a delayed search for the title menu when the loader misses its creation notification.
- Moved shared Lua source reads to the loader worker and added startup timing diagnostics.
- Added safe startup and crash reporting. The installer configures the Proton DLL override on Linux.
- Separated loader and API versioning in builds, release metadata and the documentation site.
- Updated the Lua API to 1.4.0 and added the example mods [NewDrinks](examples/NewDrinks/README.md), [SkipIntro](examples/SkipIntro) and [Ultrawide](examples/Ultrawide).
- Added JSON schemas for drink and card definitions and rendered API pages.

See the [compatibility notes](README.md#compatibility-and-known-issues) before testing.
