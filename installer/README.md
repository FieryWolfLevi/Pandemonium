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

The installer embeds the 1200 px export of `brand/wordmark-installer.svg`. The liquid
fill uses the title band at rows 192–449. Check those bounds if the artwork
changes. Windows GNU builds require MinGW windres for the executable icon.

Windows GUI launches do not open a console. CLI commands attach to the
calling console. In interactive cmd.exe, use `start /wait "" PandemoniumInstaller.exe --status`
to wait for the GUI-subsystem executable before returning to the prompt.

X11 gets the icon directly from the window. On Wayland the GUI also creates
a hidden `applications/PandemoniumInstaller.desktop` entry and
`icons/hicolor/256x256/apps/PandemoniumInstaller.png` beneath
`$XDG_DATA_HOME` (default `~/.local/share`) for shell icon lookup.
Existing files are preserved. If the executable moves, remove the generated
desktop entry and launch again to refresh its path.

## CLI

```
PandemoniumInstaller                 open the UI
PandemoniumInstaller --status        show game and loader status, plus the Proton override on Linux
PandemoniumInstaller --install --yes install or update without prompts
PandemoniumInstaller --uninstall     remove the loader folder (prompts; keeps config/)
PandemoniumInstaller --uninstall --keep-config
                                     remove everything except config/ (no prompt)
PandemoniumInstaller --remove-legacy move an old loader to the loader backup folder (prompts)
PandemoniumInstaller --inspect PATH  read-only preview of folders or ZIPs (no installs)
PandemoniumInstaller --inspect-json PATH
                                     read-only versioned inspection report JSON
PandemoniumInstaller --game-dir PATH use a specific game folder
PandemoniumInstaller --install --from-dir DIR
                                     install from a local release folder
PandemoniumInstaller --install --allow-unsigned
                                     install a GitHub release without a signature check
PandemoniumInstaller pndm validate <dir>
                                     check mod.json against the mod schema and loader rules
PandemoniumInstaller pndm pack <dir> [--out DIR]
                                     build <id>-<version>.zip plus SHA256SUMS
PandemoniumInstaller pndm overlays build [--game DIR] [--force]
                                     pre-composite enabled video overlays into PandemoniumLoader/cache/overlays/
PandemoniumInstaller pndm overlays status [--game DIR]
                                     show matched, cached and pending video overlay clips
```

`--game-dir` also accepts the inner `PUKEY_GODDESS_SHOT_TRICK` folder.
Without `--yes`, the CLI asks on the terminal; a non-interactive invocation
must pass `--yes`.

`pndm validate`, `pndm pack` and `--inspect` share the `modtools::validate_manifest`
validator, which mirrors the loader's manifest and setting rules (unique
`dependencies`/`loadAfter` ids, `loadStage`, `saveNamespace`, `touchesSave`,
`permissions`, UTF-8 byte limits for string setting defaults and the
`api`/`apiVersion` alias). `pndm pack` validates before creating the output folder
or writing `<id>-<version>.zip` and `SHA256SUMS`, so rejected manifests preserve
existing output bytes. See [docs/MODDING.md](../docs/MODDING.md#manifest-validation)
for loader-versus-schema differences and offline limits.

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

## Read-only mod inspection

`--inspect PATH` classifies existing native mods, complete/partial IoStore sets,
script-runtime roots, bundled runtimes, proxy/ASI conflicts, configs, templates,
stock installed-root content, links, unknown binaries and mixed bundles without
writing or executing anything.
`--inspect-json PATH` emits the versioned, bounded schema-1 report for H46/H47.
See [INSPECTION.md](INSPECTION.md) for the contract, decisions, limits and
rejection rules.
