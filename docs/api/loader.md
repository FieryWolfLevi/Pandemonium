# Loader metadata, conflicts and save backups

They are loader-level: mods declare facts in `mod.json`, and the loader reports problems in the **Mods** menu.
No new `Mod.*` function is required to use them.

## New `mod.json` fields

```json
{
  "format": 1,
  "id": "MyMod",
  "name": "My Mod",
  "version": "1.0.0",
  "update": { "github": "you/my-mod", "asset": "MyMod-*.zip" },
  "homepage": "https://example.com/my-mod",
  "issues": "https://example.com/my-mod/issues",
  "license": "MIT",
  "authors": ["You", "A Friend"],
  "touchesSave": true,
  "permissions": ["network"]
}
```

| Field | Type | Meaning |
|---|---|---|
| `update` | object | Where to look for new versions: `{ "github": "owner/repo", "asset": "glob" }` or `{ "url": "https://..." }`. Use exactly one of `github` / `url`. `asset` must be a file-name glob (default `<id>-*.zip`). |
| `homepage`, `issues` | string | `https://` project and issue-tracker URLs. |
| `license` | string | SPDX identifier or a short license name, e.g. `MIT`. |
| `authors` | string[] | People who made the mod. `author` (singular) is still supported. |
| `touchesSave` | boolean | `true` when the mod changes data that the game stores in its save file. The loader copies the save files before the mod runs for the first time. Default `false`. |
| `permissions` | string[] | Reserved capability names, for example `"network"`. Informational only and shown to the player; mods are trusted code and are not sandboxed. Default empty. |

The loader validates `update` metadata. Per-mod update checks, badges and automatic installation are still pending. Restart the game after replacing a mod manually.

The loader ignores unknown top-level fields, but the editor schema flags them to catch typos.
An incompatible `api` range still prevents loading.
Invalid values for the fields above are reported as "Invalid mod.json" and the mod is not loaded.

`permissions` names are lowercase and may contain letters, digits, `_`, `.` and `-`; the first
character must be a letter. `network` is the reserved name for mods that use HTTP. Unknown names are
accepted for forward compatibility.

## Data-conflict report

Several mods can claim the same game id or resource: a drink id, a card/skill-item id, a rule name, a soul id, a
key-bind signature, a text-table key, or an asset/reference replacement target. The loader keeps one shared registry of those claims and
lists a warning for every id that two or more enabled mods use.

Warnings appear in `ModInfo.warnings` (shown by the Mods menu), for example:

```
data conflict: drink '3001' is also used by OtherMod
```

Only enabled mods count: disabling the other mod removes the warning immediately. The report is sorted
by kind and id, so it is stable between launches. A mod re-registering its own id is not a conflict.

Feature modules use the shared registry (`api.shared.conflicts`) to record registrations:

```lua
local conflicts = api.shared.conflicts
conflicts.claim("drink", id, modId)   -- true, or false + a message when another mod owns it
conflicts.claim("asset", target, modId) -- replacement target, such as a package path
conflicts.release("drink", id, modId) -- when a registration is removed
```

`conflicts.list()` returns `{ { kind = "drink", id = "3001", mods = { "MyMod", "OtherMod" } }, ... }`.

## Runtime loader inspection & mod profiles (`Mod.loader`)

Tooling mods can query installed mods, inspect data conflicts, and manage named mod profiles stored in `config/state.json`:

| Call | Purpose |
|---|---|
| `Mod.loader.mods()` | Lists all discovered mods in load order (`{ id, name, version, enabled, state, error?, warnings, hasLua, hasPaks }`). |
| `Mod.loader.get(id)` | Returns the info table for one mod, or `nil`. |
| `Mod.loader.conflicts()` | Returns a structured conflict report `{ claims, kinds, conflicts, mods }` for enabled mods. |
| `Mod.loader.inspectConflict(kind, id)` | Inspects every claimant (active and inactive) for one `(kind, id)` pair. |
| `Mod.loader.conflictText()` | Returns a readable multi-line summary of current claims and conflicts. |
| `Mod.loader.profiles.list()` | Lists saved mod profiles (`{ name, mods, enabled, active, created }`). |
| `Mod.loader.profiles.get(name)` | Returns a profile's full `{ name, mods, created, active }`, or `nil`. |
| `Mod.loader.profiles.active()` | Returns the active profile name, or `nil`. |
| `Mod.loader.profiles.save(name, opts?)` | Saves the current enabled/disabled states under `name` (`opts.only` limits to selected mod ids). |
| `Mod.loader.profiles.diff(name, opts?)` | Computes `{ name, enable, disable, unchanged, missing }` without changing state (`opts.strict = true` also disables unlisted enabled mods). |
| `Mod.loader.profiles.apply(name, opts?)` | Applies a profile via the registry (disables first so conflicting mods can swap cleanly; supports `opts.dryRun` and `opts.strict`). |
| `Mod.loader.profiles.rename(old, new)` | Renames a saved profile. |
| `Mod.loader.profiles.delete(name)` | Deletes a saved profile. |

If `config/state.json` cannot be saved, `rename` and `delete` return `false, err` and restore the profile list and active
selection; unrelated pending changes stay pending. `save` returns `nil, err`. If the final state save in `apply` fails,
the result has `ok = false` and a `failed` entry with `id = "(state)"`.

## Save backup

Before a mod with `"touchesSave": true` runs for the first time, the loader copies the game's save
files (`*.sav`) to:

```
<Win64>/PandemoniumLoader/savebackup/<timestamp>/
```

The backup is taken once per mod; the fact that it was taken is stored in
`<Win64>/PandemoniumLoader/config/state.json`, so it is not repeated on later launches. If no save exists yet (new
player), nothing is copied and the loader tries again on a later launch. Backup failures never block
the mod: they are logged and shown as a warning.

The game keeps its saves (`GameData.sav`, `SystemData.sav`) in the Windows (or Wine/Proton) profile at
`%USERPROFILE%\AppData\LocalLow\AllianceArts\PUKEY_GODDESS_SHOT_TRICK\`. The loader looks there first
(the folder is resolved with `SHGetKnownFolderPath(FOLDERID_LocalAppDataLow)`, falling back to
`%USERPROFILE%\AppData\LocalLow`), then in the standard Unreal layout
(`%LOCALAPPDATA%\PUKEY_GODDESS_SHOT_TRICK\Saved\SaveGames`).
For unusual installs, set the `PNDM_SAVE_DIR` environment variable to the folder that holds the `.sav` files before
starting the game.

## Automatic save backups

On every start with mods enabled (no `no-lua` switch, and not after choosing "start without mods"), the
loader copies the whole save folder (the one described above, including sub-folders) on a background
thread, so boot is not slowed:

```
<Win64>/PandemoniumLoader/backups/<YYYYMMDD-HHMMSS>/
```

* Only the newest 5 backups are kept; older ones are deleted.
* A backup is skipped when the save folder has not changed since the newest backup (same files, sizes
  and modification times; recorded in the backup's `.snapshot` file).
* A backup is written to a `.partial` folder and renamed when complete, so an interrupted copy is never
  counted as a backup.
* To restore, close the game and copy the files back into the `SaveGames` folder.

This is independent of the per-mod `touchesSave` backup, which goes to `savebackup/`.

## Crash handling

When the game crashes with a fatal exception the loader:

1. writes the usual details to `PandemoniumLoader.log`;
2. writes `crash/last.json` (time, exception code, internal step, the mod that was running when known, log
   path, `"acknowledged": false`);
3. shows one error message box ("the mod X / PandemoniumLoader crashed, the game will close, log folder");
4. lets the game's own crash handling continue.

On the next start, before any mod loads, an unacknowledged record produces a dialog:

| Button | Result |
| --- | --- |
| Yes | start normally |
| No | start with the crashing mod disabled (`enabled[<id>] = false` in `config/state.json`) |
| Cancel | start without any mods this session (nothing is changed on disk) |

When no mod could be named, the dialog only offers OK (normal) and Cancel. The record is then marked
acknowledged. If the same built-in feature (for example `loader:title_menu`, the Mods menu) is the cause
twice in a row, it is switched off automatically and you are told once. Switched-off features are listed
in `config/state.json` and can be turned back on by setting them to `true`:

```json
{ "features": { "title_menu": false } }
```

The `no-lua` switch file still disables the whole Lua host.

## Script error toasts

A Lua error inside a mod (loading, hooks, timers, notifications, key binds) is still written to the log and
is now also shown as a short in-game toast naming the mod. Toasts are rate limited (at most one every 10
seconds, and one per mod per minute) so a failing hook cannot flood the screen.
