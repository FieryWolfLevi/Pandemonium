<p align="center">
  <a href="https://fierywolflevi.github.io/Pandemonium/">
    <img src="brand/wordmark.svg" alt="Pandemonium Loader and API" width="560">
  </a>
</p>

<h3 align="center">
  <a href="https://fierywolflevi.github.io/Pandemonium/">fierywolflevi.github.io/Pandemonium</a>
</h3>

<p align="center">
  Mods for PUKEY GODDESS SHOT TRICK: a Mods menu on the title screen, new drinks and rules, and a Lua API to make
  your own.<br>
  <a href="https://github.com/FieryWolfLevi/Pandemonium/releases/latest">Download</a> ·
  <a href="https://fierywolflevi.github.io/Pandemonium/mods.html">How to add mods</a> ·
  <a href="https://github.com/FieryWolfLevi/Pandemonium/discussions">Help</a>
</p>

> Unofficial fan project. Not affiliated with or endorsed by the game's developer or publisher. No game files are
> included. **Mods are code:** only install mods from people you trust.

## Install

1. Download the installer from the [latest release](https://github.com/FieryWolfLevi/Pandemonium/releases/latest):
   `PandemoniumInstaller-windows-x86_64.exe` for Windows, `PandemoniumInstaller-linux-x86_64` for Linux and Steam Deck
   (Desktop Mode).
2. Close the game, run the installer and check the game folder. Click **Install** or **Update**.
3. When installation finishes, click **Open Mods folder** to add mods or **Launch game** to start playing.
   The title screen now has a **Mods** button.

To add a mod, open **Mods → Open Mods folder**, put the mod's folder in there and restart the game. Back up your save
before modding.

[How to add mods](https://fierywolflevi.github.io/Pandemonium/mods.html) on the website covers the details: where the
`Mods` folder is, turning mods off, uninstalling and what to do when the Mods button is missing. Still stuck? Ask in
[Discussions](https://github.com/FieryWolfLevi/Pandemonium/discussions) or
[report a bug](https://github.com/FieryWolfLevi/Pandemonium/issues/new/choose) with `PandemoniumLoader.log` attached
(in `PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/`).

## Example mods

| Mod | What it does |
|---|---|
| [NewDrinks](examples/NewDrinks/README.md) | Adds Sinoff Ice (random strength, freezing screen effect and sound) and Sinoff Classic |
| [SkipIntro](examples/SkipIntro) | Skips the startup notice and opening movie; both can be switched in its settings |
| [Ultrawide](examples/Ultrawide) | Ultrawide and other non-16:9 screens: removes the letterboxing and fits the menus and videos |

Copy a mod's folder into your `Mods` folder to use it.

## Compatibility and known issues

Built for the Steam release of PUKEY GODDESS SHOT TRICK. The Mods menu and the example mods are tested on Linux with
Proton; reports from Windows and Steam Deck are welcome in [Discussions](https://github.com/FieryWolfLevi/Pandemonium/discussions).

- Lua mods need a game restart to be switched off.
- A full reflection dump of game assets can crash the game. Limit development dumps to the packages you need.
- Some native allocations are retained until the game exits. Restart the game if memory use keeps rising.

---

<p align="center">
  <img src="brand/wordmark-api.svg" alt="Pandemonium API" width="360">
</p>

## Make your own mods

A mod is a folder with a `mod.json` and Lua scripts or data files. No compiler needed: edit, restart the game, try again.
[SkipIntro](examples/SkipIntro) is a small starting point with settings.

| I want to... | Go to |
|---|---|
| Write my first mod | [docs/MODDING.md](docs/MODDING.md): mod folders, `mod.json`, settings, the whole `Mod.` API |
| Look up one part of the API | [docs/api/](docs/api/README.md): one page per area (drinks, cards, dialogue, UI, hooks, assets, ...) |
| Get autocomplete in my editor | [api/](api/README.md): LuaLS types and JSON schemas (also in the SDK zip on each release) |
| Know how the game works inside | [docs/GAME_SYSTEMS.md](docs/GAME_SYSTEMS.md) |
| Use hooks and reflection | [docs/LOW_LEVEL_MODDING.md](docs/LOW_LEVEL_MODDING.md): guarded hooks, inspection and reference edits |
| Replace or export game assets | [docs/ASSET_EXPORT.md](docs/ASSET_EXPORT.md): find asset paths, local `.pak` / IoStore extraction |
| Cook Unreal content | [docs/PAK_COOKING.md](docs/PAK_COOKING.md): draft workflow; in-game mounting still needs verification |

The API follows semantic versioning: minor releases only add, and deprecated names keep working for a whole major
version. Changes are listed in the [changelog](CHANGELOG.md).

<details>
<summary><b>Why Lua?</b></summary>

Pandemonium's Rust runtime hosts Lua inside the game. Lua is also what [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS)
mods use, and the standard Unreal scripting globals (`RegisterHook`, `FindFirstOf`, `ExecuteInGameThread`,
`RegisterKeyBind`, ...) work here too, so UE4SS scripts and tutorials are easy to adapt. Pandemonium is its own loader,
though, and does not implement every UE4SS feature.

- **Easy to make and share:** a mod is a folder of scripts and data files.
- **A good fit for mods:** most mods react to events, change values, add content or tweak dialogue, which suits Lua's
  tables and callbacks.
- **Editor support:** autocomplete and `mod.json` validation come from the [Editor SDK](api/README.md).
- **Mistakes show up at runtime:** the loader logs errors and isolates a failing mod callback, but you still have to
  reproduce and debug them.
- **The API sets the limits:** a mod can only do what the loader exposes. New Blueprint effects or cooked assets are
  beyond a script; see [Game systems](docs/GAME_SYSTEMS.md).
- **Engine objects can crash the game:** touching an invalid Unreal object is dangerous, and Lua error handling does
  not catch every engine failure.
- **Not a sandbox:** mods run with your user rights.

</details>

## Building from source

[![Tests](https://github.com/FieryWolfLevi/Pandemonium/actions/workflows/test.yml/badge.svg)](https://github.com/FieryWolfLevi/Pandemonium/actions/workflows/test.yml)

Pandemonium is a Rust runtime (`version.dll` proxy plus `PandemoniumLoader.dll`, which hosts Lua 5.4 inside the game),
Lua scripts and an installer. See [CONTRIBUTING.md](CONTRIBUTING.md) for dependencies and the full list of checks.

```
api/         PandemoniumAPI SDK: LuaLS types and JSON schemas
brand/       logos, wordmark, badges and fonts
docs/        modding guide, API reference and game systems
examples/    example mods (NewDrinks, SkipIntro, Ultrawide)
installer/   Rust GUI/CLI installer, uninstall, status and legacy-loader cleanup
loader/      PandemoniumLoader Lua scripts (the Mods menu and PandemoniumAPI)
native/      Rust workspace: version.dll proxy, loader runtime, reflection, hooks, Lua host
site/        website templates and styles
tests/       Lua tests, schema validation and documentation checks
tools/       build, release and dev-deploy scripts
```

```
lua5.4 tests/run.lua             # Lua unit tests (5.4 is what CI uses)
cargo test --workspace           # native runtime tests (from native/)
bash tools/build_native.sh       # dist/native/: version.dll + PandemoniumLoader.dll
bash tools/build_release.sh      # dist/: standalone loader zip, SDK, SHA256SUMS
bash tools/build_site.sh         # _site/ with rendered guides and API pages
bash tools/deploy.sh             # Linux: copy the runtime and scripts into the game install
```

`tools/deploy.sh` needs `GAME_ROOT` set to the game install folder (the one that contains `PUKEY_GODDESS_SHOT_TRICK/`).

## Licensing

- `native/`, `loader/`, `installer/`, `tools/`, `tests/`, `site/`: LGPL-3.0-or-later
  ([LICENSE.LGPL-3.0](LICENSE.LGPL-3.0), [LICENSE.GPL-3.0](LICENSE.GPL-3.0)).
- `api/`: MIT, so mods and mod platforms can copy it freely.
- `examples/`: MIT, so you can copy the example mods into your own.
- `brand/`: CC BY 4.0 (fonts keep their OFL licences).
- Third-party components: [THIRD-PARTY.md](tools/release/THIRD-PARTY.md) and
  [THIRD-PARTY-LICENSES.md](tools/release/THIRD-PARTY-LICENSES.md).

Details: [LICENSE](LICENSE). Copyright (c) 2026 FieryWolfLevi.
