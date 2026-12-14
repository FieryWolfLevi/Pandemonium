# Oodle library drop folder

Some cooked asset archives store entries compressed with Oodle. `pak-extract` can read
uncompressed, zlib, and gzip entries without help, but **Oodle-compressed entries need an Oodle
shared library**. For the Pandemonium pak this is about 1,600 of the 4,600 entries, including many
textures and other useful assets.

Public checkouts and release zips do **not** include the library. Oodle is proprietary Epic Games
technology; there is no public standalone download. It ships with Unreal Engine (and inside some UE
games), so use a copy you are licensed to use. See the official
[Oodle Data documentation](https://dev.epicgames.com/documentation/unreal-engine/oodle-data).
Put your copy here:

| Platform | Typical filename |
| --- | --- |
| Windows | `oo2core_9_win64.dll` (or another `oo2core_*_win64.dll`) |
| Linux | `liboo2corelinux64.so.9` (or another `liboo2core*.so*`) |
| macOS | `liboo2core*.dylib` |

`pak-extract` automatically searches this folder (as well as the game install, `OODLE_LIB`, and
`third_party/retoc/bin/`). No flag is needed when the file is here.

If the library lives somewhere else, use either:

```sh
python3 modders-tools/cli.py assets pak-extract /path/to/game --oodle /path/to/oo2core_9_win64.dll
```

or set an environment variable before running setup/extraction:

```bat
set PANDEMONIUM_OODLE=C:\path\to\oo2core_9_win64.dll
set OODLE_LIB=C:\path\to\oo2core_9_win64.dll
```

`setup-workspace` also accepts `--oodle <path>` and forwards it to the exporter.

Without a library, extraction still succeeds for uncompressed entries and prints one summary line
for the skipped Oodle entries.

These binary files are ignored by git and must not be committed.
