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

## Play with mods

1. Download the installer from the [latest release](https://github.com/FieryWolfLevi/Pandemonium/releases/latest)
   (`PandemoniumInstaller-windows-x86_64.exe` on Windows, `PandemoniumInstaller-linux-x86_64` on Linux / Steam Deck).
2. Close the game, run the installer, and click **Install** (or **Update**).
3. Click **Open Mods folder** to add mods, or **Launch game** to open the **Mods** menu on the title screen.

See [adding mods and troubleshooting](https://fierywolflevi.github.io/Pandemonium/mods.html) or the [release history](CHANGELOG.md).

## Make your first mod

1. [Download the starter ZIP](https://fierywolflevi.github.io/Pandemonium/MyMod.zip) or copy [examples/MyMod](examples/MyMod) from a checkout.
2. Put the **MyMod** folder in the game's **Mods** folder. Check for `Mods/MyMod/mod.json` and `Mods/MyMod/main.lua`.
3. Start the game, check **My Mod** is enabled, close the menu and press **F6**. You should see **Cheers!**
4. Change the message in `main.lua`, save and restart. You only need a text editor.

[Step-by-step tutorial](docs/MODDING.md#your-first-mod) · [Editor & wizard](modders-tools/README.md) · [Guide index](docs/README.md) · [API search](https://fierywolflevi.github.io/Pandemonium/reference/index.html) · [AI assistant guide](modders-tools/AGENTS.md)

<details>
<summary><b>Example mods</b></summary>

Copy any folder from `examples/` into your `Mods/` folder:

| Mod | What it does |
|---|---|
| [MyMod](examples/MyMod) | Shows a greeting with a configurable hotkey |
| [NewDrinks](examples/NewDrinks/README.md) | Adds Sinoff Ice (random strength, freezing screen effect, sound) and Sinoff Classic |
| [PanelLab](examples/PanelLab) | Shows panel backgrounds, title colours and inner/outer frames |
| [PirateSpeak](examples/PirateSpeak) | Pirate Speak translation, 50 video + 67 PNG pirate-hat overlays (`overlay = true`) and optional VOICEVOX dub tools |
| [SkipIntro](examples/SkipIntro) | Skips the startup notice and opening movie; configurable in settings |
| [Ultrawide](examples/Ultrawide) | Removes letterboxing and fits menus/videos on non-16:9 displays |

</details>

## Repository map

| If you want to… | Start here |
|---|---|
| Write a mod | [docs/](docs/README.md) for tutorials, [examples/](examples/) for runnable mods |
| Get autocomplete or validate a manifest | [api/](api/README.md) for editor types and JSON schemas |
| Create a workspace or export local references | [modders-tools/](modders-tools/README.md) |
| Understand the loader | [Lua scripts](loader/PandemoniumLoader/Scripts/) and [Rust runtime](native/README.md) |
| Contribute | [CONTRIBUTING.md](CONTRIBUTING.md), [installer/](installer/README.md), [tests/](tests/), [build tools](tools/), [website](site/) and [branding](brand/README.md) |

<a id="compatibility-and-known-issues"></a>
<details>
<summary><b>Compatibility and known issues</b></summary>

Built for the Steam release of PUKEY GODDESS SHOT TRICK (Windows, plus Linux / Steam Deck via Proton). Reports and
questions are welcome in [Discussions](https://github.com/FieryWolfLevi/Pandemonium/discussions) or
[Issues](https://github.com/FieryWolfLevi/Pandemonium/issues/new/choose). The loader keeps the current session in
`PandemoniumLoader.log` and the previous two sessions as `PandemoniumLoader.log.1` and
`PandemoniumLoader.log.2`, in `PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/`. Before a restart (or
right after a crash), share `PandemoniumLoader.log`; after a restart, the crashed session is
`PandemoniumLoader.log.1` (and the session before it is `PandemoniumLoader.log.2`), while
`PandemoniumLoader.log` is the new startup run. The `log` field in `crash/last.json` names the file for the last
crash, or is empty when that startup could not open a session log (for example an owner failure path starts with
logging disabled, or a competing non-owner writes its diagnostics to the isolated
`crash/nonowner-last.<pid>.json` instead of shared `crash/last.json`). Redact private information before attaching a log: remove user names, local file paths, account or Steam
details, and any personal mod settings.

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
cargo test --manifest-path native/Cargo.toml --workspace --locked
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

## AI Disclosure

- Art/Visuals: Minor
- Code/Logic: Major
- Audio: None
- Concept/Planning/Design: Minor
