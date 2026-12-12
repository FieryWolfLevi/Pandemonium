# native: the loader DLLs

The Rust side of PandemoniumLoader, cross-compiled for Windows (`x86_64-pc-windows-gnu`). The game imports
`version.dll`, so dropping the proxy next to the executable is enough; no game file is replaced. Under Proton the game's
Wine prefix needs the `version` DLL override set to `native,builtin` (the installer does this).

| Crate | What it does |
|---|---|
| `pndm-proxy` | Builds `version.dll`: forwards the real system exports and loads `PandemoniumLoader.dll` |
| `pndm-loader` | Builds `PandemoniumLoader.dll`: finds the engine functions, installs the hooks and starts Lua |
| `pndm-scan` | Finds engine symbols in the game executable (also an offline CLI) |
| `pndm-ue` | Reads Unreal reflection data: objects, names, paths |
| `pndm-hook` | Function detours, the game-thread job queue, timers and key binds |
| `pndm-lua` | The Lua 5.4 host and the scripting globals used by `loader/PandemoniumLoader/Scripts` |
| `pndm-audio` | The `PndmAudio` global: decodes and plays WAV, Ogg, MP3 and FLAC |
| `pndm-update` | Staged, signed self-update |
| `pndm-common` | Shared paths, backups and safe-boot checks |

## Build

```sh
rustup target add x86_64-pc-windows-gnu
# or your distribution's equivalents
sudo apt install mingw-w64 pkg-config libasound2-dev
./tools/build_native.sh               # writes both DLLs to dist/native/
```

Without MinGW you can still check and test:

```sh
cd native
cargo check --release --target x86_64-pc-windows-gnu
cargo test --workspace                # runs on Linux against an in-memory engine
```

## Files the loader uses

All under `<game>/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/`:

| File | Purpose |
|---|---|
| `PandemoniumLoader.log` | log of the latest run |
| `cache/offsets.json` | engine offsets, keyed by the executable's hash and rebuilt when the game updates |
| `no-lua` | create it to run without Lua mods |
| `no-m3` | create it to skip all engine hooks (troubleshooting) |
| `selftest` | create it to run the in-game self-tests |

Creating `PandemoniumLoader.disabled` next to `version.dll` stops the loader from starting at all.

## Notes

* All real work runs on a worker thread, never inside `DllMain`.
* Release builds keep `panic = "unwind"`, so a crash inside a mod callback is caught, logged and isolated instead of
  closing the game.
* Live `TMap`/`TSet` access is not implemented yet; map properties return a clear error.
