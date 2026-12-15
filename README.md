<p align="center">
  <a href="https://fierywolflevi.github.io/Pandemonium/">
    <img src="brand/wordmark.svg" alt="Pandemonium Loader and API" width="560">
  </a>
</p>

<h3 align="center">
  <a href="https://fierywolflevi.github.io/Pandemonium/">fierywolflevi.github.io/Pandemonium</a>
</h3>

<p align="center">
  Mod loader and Lua API for PUKEY GODDESS SHOT TRICK.<br>
  <a href="https://github.com/FieryWolfLevi/Pandemonium/releases/latest">Download</a> ·
  <a href="https://fierywolflevi.github.io/Pandemonium/mods.html">Add mods</a> ·
  <a href="https://fierywolflevi.github.io/Pandemonium/modding.html">Make mods</a> ·
  <a href="https://fierywolflevi.github.io/Pandemonium/reference/index.html">API Reference</a> ·
  <a href="https://github.com/FieryWolfLevi/Pandemonium/discussions">Discussions</a>
</p>

> Unofficial fan project. Not affiliated with or endorsed by the game's developer or publisher. No game files are
> included. **Mods are code:** only install mods from people you trust.

## Quick start

1. Download the installer from the [latest release](https://github.com/FieryWolfLevi/Pandemonium/releases/latest)
   (`PandemoniumInstaller-windows-x86_64.exe` on Windows, `PandemoniumInstaller-linux-x86_64` on Linux / Steam Deck).
2. Close the game, run the installer, and click **Install** (or **Update**).
3. Click **Open Mods folder** to add mods, or **Launch game** to open the **Mods** menu on the title screen.

Full guides live on the website:
- **Playing with mods:** [How to add mods, turn mods off, troubleshoot, and uninstall](https://fierywolflevi.github.io/Pandemonium/mods.html)
- **Making mods:** [One-click workspace, starter mod, examples, and API reference](https://fierywolflevi.github.io/Pandemonium/modding.html)
- **AI coding assistants:** [modders-tools/AGENTS.md](modders-tools/AGENTS.md)
- **Release history:** [CHANGELOG.md](CHANGELOG.md)

<details>
<summary><b>Example mods</b></summary>

Copy any folder from `examples/` into your `Mods/` folder:

| Mod | What it does |
|---|---|
| [NewDrinks](examples/NewDrinks/README.md) | Adds Sinoff Ice (random strength, freezing screen effect, sound) and Sinoff Classic |
| [SkipIntro](examples/SkipIntro) | Skips the startup notice and opening movie; configurable in settings |
| [Ultrawide](examples/Ultrawide) | Removes letterboxing and fits menus/videos on non-16:9 displays |

</details>

<a id="compatibility-and-known-issues"></a>
<details>
<summary><b>Compatibility and known issues</b></summary>

Built for the Steam release of PUKEY GODDESS SHOT TRICK (Windows, plus Linux / Steam Deck via Proton). Reports and
questions are welcome in [Discussions](https://github.com/FieryWolfLevi/Pandemonium/discussions) or
[Issues](https://github.com/FieryWolfLevi/Pandemonium/issues/new/choose) (attach `PandemoniumLoader.log` from
`PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/`).

- Lua mods require a game restart to be switched off (or use `Ctrl+R` hot reload when `"debug": true` is enabled).
- Full reflection dumps of every game asset can crash the game; narrow dumps to the packages you need.

</details>

<details>
<summary><b>Why Lua?</b></summary>

Pandemonium's Rust runtime hosts Lua 5.4 inside the game and exposes standard Unreal scripting globals
(`RegisterHook`, `FindFirstOf`, `ExecuteInGameThread`, `RegisterKeyBind`, ...) alongside the high-level `Mod.*` API,
making [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) tutorials easy to adapt while remaining its own standalone loader.
Mods are plain folders of scripts/data with full LuaLS editor autocomplete, and are not sandboxed (they run with user
permissions).

</details>

<details>
<summary><b>Building from source</b></summary>

[![Tests](https://github.com/FieryWolfLevi/Pandemonium/actions/workflows/test.yml/badge.svg)](https://github.com/FieryWolfLevi/Pandemonium/actions/workflows/test.yml)

See [CONTRIBUTING.md](CONTRIBUTING.md) for dependencies and checks.

```bash
lua5.4 tests/run.lua             # Lua unit tests
cargo test --workspace           # Native Rust runtime tests (from native/)
bash tools/build_native.sh       # dist/native/: version.dll + PandemoniumLoader.dll
bash tools/build_release.sh      # dist/: standalone loader zip, SDK, SHA256SUMS
bash tools/build_site.sh         # _site/: rendered website and API docs
```

</details>

## Licensing

- `native/`, `loader/`, `installer/`, `tools/`, `tests/`, `site/`: LGPL-3.0-or-later ([LICENSE.LGPL-3.0](LICENSE.LGPL-3.0), [LICENSE.GPL-3.0](LICENSE.GPL-3.0))
- `api/`, `examples/`: MIT
- `brand/`: CC BY 4.0 (fonts keep their OFL licences)
- Third-party components: [THIRD-PARTY.md](tools/release/THIRD-PARTY.md) and [THIRD-PARTY-LICENSES.md](tools/release/THIRD-PARTY-LICENSES.md)

Details: [LICENSE](LICENSE). Copyright (c) 2026 FieryWolfLevi.
