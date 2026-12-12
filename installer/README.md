# PandemoniumInstaller

Installer for **Pandemonium**.
One binary for Windows (`x86_64-pc-windows-gnu`) and Linux
(`x86_64-unknown-linux-gnu`), built with `eframe`/`egui`.
It installs and updates the loader and verifies every download.

This crate is its own Cargo workspace; it does not share anything with
`native/`, `loader/` or `site/`.

## Build and test

```sh
cd installer
cargo test
cargo build --release --target x86_64-unknown-linux-gnu
cargo build --release --target x86_64-pc-windows-gnu
```

Outputs:

- `target/x86_64-unknown-linux-gnu/release/PandemoniumInstaller`
- `target/x86_64-pc-windows-gnu/release/PandemoniumInstaller.exe`

The Linux build expects the usual X11/Wayland and OpenGL runtime libraries.
Fonts from `../brand/fonts/` are embedded with `include_bytes!`, so the binary
is self-contained.

## CLI

```
PandemoniumInstaller                 open the UI
PandemoniumInstaller --status        print game/build/loader/override status
PandemoniumInstaller --install --yes install or update without prompts
PandemoniumInstaller --uninstall     remove the loader folder (prompts; keeps config/)
PandemoniumInstaller --uninstall --keep-config
                                     remove everything except config/ (no prompt)
PandemoniumInstaller --remove-legacy move an old loader to the loader backup folder (prompts)
PandemoniumInstaller --game-dir PATH use a specific game folder
PandemoniumInstaller --from-dir DIR  install from a local release folder
PandemoniumInstaller --allow-unsigned install a GitHub release without a signature check
```

`--game-dir` also accepts the inner `PUKEY_GODDESS_SHOT_TRICK` folder.
Without `--yes`, the CLI asks on the terminal; a non-interactive invocation
must pass `--yes`.

## Discovery

1. Windows: `HKCU\Software\Valve\Steam\SteamPath` (plus the usual
   `Program Files` fallback); Linux: `~/.steam/steam`, `~/.steam/root`,
   `~/.local/share/Steam`, Flatpak and Snap prefixes.
2. `steamapps/libraryfolders.vdf` (small VDF parser in `src/vdf.rs`).
3. `steamapps/appmanifest_4150720.acf` → `installdir`, `buildid`.
4. Validate `PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe`.
5. The UI can always fall back to an `rfd` folder picker.

## Install

Pre-checks: game not running, game and `Binaries/Win64` writable and, on Linux,
`steamapps/compatdata/4150720/pfx/user.reg` present (otherwise the UI says
"start the game once"). Then the latest release is fetched from

```
https://github.com/FieryWolfLevi/Pandemonium/releases/latest/download/release.json
```
