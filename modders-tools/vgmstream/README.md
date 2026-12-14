# vgmstream-cli drop folder

The game stores `SoundWave` dialogue and audio as **Bink Audio** (`.binka`). `ue_convert.py`
(used automatically by `pak-extract --iostore`) decodes `.binka` to `.wav` when `vgmstream-cli` is
available. Without it, audio stays `.binka`, so `export-voices catalog` (which requires `.wav`
sources for custom dubs) cannot run.

Public checkouts and release zips do **not** include `vgmstream-cli`. Download a build from the
upstream project and put it here:

- Windows: extract `vgmstream-win64.zip` here so `modders-tools/vgmstream/vgmstream-cli.exe` and its
  companion `.dll` files sit in this folder.
- Linux / macOS: `modders-tools/vgmstream/vgmstream-cli` (or install `vgmstream-cli` on `PATH`).

Upstream releases: <https://github.com/vgmstream/vgmstream/releases>

Setup, `pak-extract`, and `ue-convert` auto-detect the executable here (and on `PATH`). You can
also pass a custom location:

```sh
python3 modders-tools/cli.py assets pak-extract /path/to/game --iostore --vgmstream /path/to/vgmstream-cli -o ../assets_export
python3 modders-tools/cli.py assets ue-convert /path/to/legacy -o /path/to/converted --vgmstream /path/to/vgmstream-cli
```

`setup-workspace` also accepts `--vgmstream <path>`, and `PANDEMONIUM_VGMSTREAM` or `VGMSTREAM`
can be set in the environment.

Without `vgmstream-cli`, asset extraction, texture conversion, and locale export still succeed;
Bink audio simply stays `.binka` and reference voice cataloging is skipped.

These binaries are ignored by git and must not be committed.
