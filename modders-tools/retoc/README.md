# retoc drop folder

The game keeps most of its content in **IoStore** containers (`.utoc` + `.ucas`), not in the loose
`.pak` file. That includes the localization `Text` assets and most textures, meshes, and data. To
extract them, `pak-extract --iostore` needs the `retoc` executable.

Public checkouts and release zips do **not** include `retoc`. Download a build from the upstream
project and put the executable here:

- Windows: `modders-tools/retoc/retoc.exe`
- Linux/macOS: `modders-tools/retoc/retoc`

Upstream releases: <https://github.com/trumank/retoc/releases>

> `retoc` is a command-line executable, not a `.dll`. If you have a `retoc.dll`, it is not the
> program this folder expects.

Setup and `pak-extract` auto-detect the executable here. You can also use a custom location:

```sh
python3 modders-tools/cli.py assets pak-extract /path/to/game --iostore --retoc /path/to/retoc -o ../assets_export
```

or set `PANDEMONIUM_RETOC` before running setup.

When `retoc` is missing, extraction still runs, but **only the loose `.pak` entries are exported**.
The game content, including `Bacchus/Content/Bacchus/Text`, will be absent, so locale and voice
exports are skipped. The setup output says so explicitly.

## Oodle

`retoc` may also need the Oodle library. Put `oo2core_9_win64.dll` in this folder next to
`retoc.exe` (or `liboo2corelinux64.so.9` next to `retoc`), and also keep a copy in
`modders-tools/oodle/` so `pak-extract` can decompress Oodle `.pak` entries.

These binaries are ignored by git and must not be committed.
