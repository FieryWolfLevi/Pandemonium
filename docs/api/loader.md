# Loader metadata, conflicts and save backups

Runnable example: [LoaderInspector](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/LoaderInspector).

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
| `nativeEntry` | object | Explicit standalone x64 DLL/ASI entry: required `path` (relative `.dll`/`.asi` inside the mod folder, original names such as `version.dll` allowed), `sha256` (64 hex), `architecture` (`x64`, `x86` or `arm64`; only `x64` loads), `role` (`standalone` loads; `proxy` stays blocked/external); optional `settings` (relative companion files, max 16, inside the mod folder, typically adjacent) and `gameBuildSha256` (pinned game executable SHA-256). User enablement is separate in `config/state.json` `nativeEnabled` and defaults off; native changes always need a restart and native code is not Lua-isolated. |
| `luaCompat` | string | Explicit per-mod Lua compatibility mode. Only `"extlua-4.0-subset-v1"` is accepted: isolated external-runtime 4.0-style sibling modules, delayed game-thread loop, key/map hooks, hooks, object validity and owner cleanup (see [external 4.0-style Lua compatibility](../MODDING.md#external-40-style-lua-compatibility)). Omitted means the normal Pandemonium environment; external/unqualified mods stay external. |

The loader validates `update` metadata. Per-mod update checks, badges and automatic installation are still pending. Restart the game after replacing a mod manually.

The loader ignores unknown top-level fields, but the editor schema flags them to catch typos.
An incompatible `api` range still prevents loading.
Invalid values for the fields above are reported as "Invalid mod.json" and the mod is not loaded.

The loader also strictly validates `nativeEntry`: unknown fields, path escapes/symlinks,
non-DLL/ASI paths, bad SHA-256 pins, duplicates in `settings`, unsupported architecture/role
values and traversal are rejected. The same full loader manifest validation (id/folder match,
required fields, schema/luaCompat/API/dependency/settings/update rules) gates native execution:
an invalid manifest blocks its native entry before any `LoadLibrary`. At startup the loader further checks the actual PE header
(x64 DLL), file containment, SHA-256 identity, declared companion settings existence, pinned
game build identity, and duplicate enabled entry filenames/SHA-256; any problem blocks only that
entry with a visible reason (`native/status.json` and the Mods panel). Safe boot (`no-lua` or
safe-start no-mods) bypasses plugins before activation; `native/in-progress.json` preserves interrupted entries across other entries loading;
disabling or removing the interrupted entry (or deleting the marker) clears it for a clean
re-enable/reinstall. Competing-host preflight currently checks `Win64/dwmapi.dll` only. No live unload,
reload or hot swap occurs.

`permissions` names are lowercase and may contain letters, digits, `_`, `.` and `-`; the first
character must be a letter. `network` is the reserved name for mods that use HTTP. Unknown names are
accepted for forward compatibility.

The loader also validates the manifest list fields strictly: `dependencies` and
`loadAfter` must be arrays of unique valid mod ids (self references are rejected),
`loadStage` is `"ready"` or `"early"`, `saveNamespace` is 1–64 ASCII letters,
digits, `_`, `-` or `.` (not `.` or `..`), `luaCompat` is the exact mode string
`"extlua-4.0-subset-v1"`, `touchesSave` is a boolean, and
`permissions` entries are unique lowercase names matching
`^[a-z][a-z0-9_.-]*$`. String setting defaults are limited by `maxLength` in UTF-8
bytes (default 256). The JSON decoder drops object-valued `null` fields, so an
optional field set to `null` behaves as absent; nulls inside arrays remain entries.
`pndm validate`, `pndm pack` and `--inspect` share these rules, and `pndm pack`
rejects an invalid manifest before writing its ZIP or `SHA256SUMS`. The editor
schema is stricter in some places (unknown top-level fields, duplicate `authors`,
integer `maxLength`) and cannot express loader checks such as self/duplicate ids,
setting default inclusion or `api`/`apiVersion` agreement, so schema-valid does not
by itself mean runtime-compatible.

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
| `Mod.loader.profiles.apply(name, opts?)` | Applies a profile via the registry (disables first so conflicting mods can swap cleanly; supports `opts.dryRun` and `opts.strict`) and returns truthful `saved`/`pending`/`failed` details. |
| `Mod.loader.profiles.rename(old, new)` | Renames a saved profile. |
| `Mod.loader.profiles.delete(name)` | Deletes a saved profile. |

### Profile apply results

`profiles.apply(name, opts?)` keeps the existing `ok`, `plan`, `enabled`, `disabled`, `failed`,
`restartRequired` and `dryRun` fields and adds:

| Field | Meaning |
|---|---|
| `changes` | One record per considered mod id: `{ id, action = "enable"\|"disable"\|"unchanged"\|"missing", status = "saved"\|"pending"\|"rejected"\|"unchanged"\|"missing"\|"failed", saved, pending, rejected, error?, restartRequired }`. |
| `pending` | Visual list of saves still pending: `{ id, action, error, restartRequired }`. A failed final profile/state save appears under `id = "(state)"` with `action = "state"`. |
| `profile` | `{ name, previous, changed, saved }`; `previous` is the active profile before this call, `changed` is `previous ~= name` and `saved` is whether the final profile/state save succeeded. |
| `pendingBefore` | `true` when `state.json` had unsaved dirty state on entry. |
| `savedPending` | `true` when this call's successful save persisted state that was already dirty on entry (`pendingBefore`). |

`enabled` and `disabled` remain clean-success-only compatibility lists; failed cleanup/load and
pending-save entries appear only in `changes`, `failed` and `pending` as appropriate. `ok` is `true`
only when the final profile save succeeded (unless `dryRun`), there are no failed or pending entries,
and no unchanged profile entry is already broken (`error`/`pending_restart`). Missing profile entries
stay non-failing and only appear in `plan.missing` and `changes` with action/status `"missing"`.
`dryRun = true` is plan-only: no registry toggles, no save and empty `changes`/`pending`.

After each registry toggle the result is classified from the observed `ModInfo` (`enabled` changed
or not, `state`, `error`) and the actual dirty flag, never by matching error text. A planned toggle
that does not reach the requested flag is `"rejected"` (for example during hot reload). A changed
toggle with no error is `"saved"`, even if callbacks dirty state later. A changed toggle whose state
save failed leaves the flag in memory and is `"pending"` until a successful whole-state save (a later
mod save, an external H50 same-value retry/H53 save, or the final profile save) promotes it to
`"saved"`; an unrelated failed save does not hide that pending evidence. A durable flag whose
cleanup or load failed is `"failed"` with `saved = true`
and `restartRequired` when applicable; that cleanup failure stays visible on retries and through the
existing H50 retry path.

Pending records are reconciled against the current registry state on every apply. An entry carried
from an earlier failed save is re-inspected from actual `ModInfo`, so a newly observed `error` or
`pending_restart`/`restartRequired` is surfaced as `"failed"` with `saved = true` after the flag is
promoted, never cleared to `"saved"`/`ok = true`. When a successful whole-state save is observed
after a record was marked pending (for example an H50 same-value retry, a successful H53
rename/delete save, or another whole-state save), stale pending mod/state records are cleared instead
of being resurrected, even if a later unrelated failed save leaves `state.json` dirty again; a
still-broken profile entry remains surfaced through the unchanged-entry check.
`savedPending` distinguishes a clean no-op (`pendingBefore = false` or no save) from a retry that
persisted already-dirty state.

If `config/state.json` cannot be saved, `rename` and `delete` return `false, err` and restore the profile list and active
selection; unrelated pending changes stay pending. `save` returns `nil, err`. If the final state save in `apply` fails,
the result has `ok = false`, `profile.saved = false` and a `failed`/`pending` entry with `id = "(state)"`.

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

1. writes the usual details to the current `PandemoniumLoader.log` (the previous two sessions are kept as
   `PandemoniumLoader.log.1` and `PandemoniumLoader.log.2`; rotation runs at startup before opening the new log
   under one startup ownership lock that stays held for the entire process/crash-reporting lifetime, including after
   the worker returns and during safe-start metadata updates). This ownership begins at log rotation/open and covers
   crash reporting and safe-start metadata; earlier early-pak staging, `fsindex` writes and other preparation have their
   own guards and are not widened by this lock. Rotation never truncates the current log before its final rename
   succeeds, but completed backup moves/removals from an earlier step remain if a later step fails; those completed
   moves are reconciled in `crash/last.json`. If rotation or opening fails, logging is disabled and the game still
   starts; the owner's new crash then records an empty `log` claim instead of claiming the old current log;
2. writes `crash/last.json` for the startup owner (time, exception code, internal step, the mod that was running when
   known, log path or empty when no session log opened, `"acknowledged": false`); on the next start the record's `log`
   path follows its session when the file is rotated to `.log.1` or `.log.2`. A non-owner startup process does not
   write shared `crash/last.json`: its crash diagnostics go to a precomputed isolated
   `crash/nonowner-last.<pid>.json` with an empty log claim so the active owner's record cannot be truncated during
   its modal or acknowledgement;
3. shows one error message box ("the mod X / PandemoniumLoader crashed, the game will close, log folder");
4. lets the game's own crash handling continue.

On the next start, before any mod loads, an unacknowledged record produces a dialog:

| Button | Result |
| --- | --- |
| Yes | start normally |
| No | start with the crashing mod disabled (`enabled[<id>] = false` in `config/state.json`) |
| Cancel | start without any mods this session (config/state files are not modified, but the crash record is still acknowledged and the crash streak is updated) |

When no mod could be named, the dialog only offers OK (normal) and Cancel. Unless a Shift Safe Mode
sample has already set the session to no mods (in which case `guard.rs` returns before touching the crash
files), the record is then marked acknowledged and the consecutive-crash streak is updated. If the same
built-in feature (for example `loader:title_menu`, the Mods menu) is the cause twice in a row, it is switched
off automatically and you are told once. Switched-off features are listed in `config/state.json` and can be
turned back on by setting them to `true`:

Safe-start `last.json` and `streak.json` reads, writes, removal and acknowledgement all happen while the
same process-lifetime ownership is held; a competing startup that cannot acquire ownership skips these
metadata changes, starts with logging disabled, and reports any crash only to its isolated non-owner file.
Ownership stays held while the owner's game is active, so a later loader cannot rotate its delete-shared
current log or replace its crash record. Existing `last.json` and `streak.json` are validated strictly, not
with the permissive public parser: out-of-range codes, wrong-typed optional fields, malformed acknowledgement
values, zero/out-of-range/fractional streak counts and unknown streak structure are refused before mutation.
Unknown record fields are preserved when the record is acknowledged; unknown state fields are preserved by
state edits. Existing unreadable or parseable-but-malformed `state.json` is also refused rather than treated
as empty and overwritten. Full safe-start inspection then refuses all streak, state and acknowledgement
writes/removal so evidence is preserved for diagnosis and retry. A durable precomputed
`crash/safe-start.json` transaction marker records the crash identity and target streak before the streak is
published; identity ignores only rotation-retargeted `log` and acknowledgement state, so a retry after rotation
(`current -> .1 -> .2 -> detached`) still reuses the same target without counting the crash twice, while a
distinct new crash times/fields counts normally and preserves peer state entries/unknown fields. Auto-disable
is announced only after its state publication succeeds; failed pending cleanup/state publication logs its
specific failure and retains files for retry.

```json
{ "features": { "title_menu": false } }
```

Metadata accessors are restricted to the intended loader paths `crash/last.json`, `crash/streak.json`,
`crash/safe-start.json` and `config/state.json` with exact lexical spelling; outside/non-metadata/relative/root paths,
`..` traversal and existing symlink/reparse components are rejected without touching targets. Every existing ancestor and
leaf of `loader_dir` and the intended metadata path is checked before read/write/remove, rotation reads/publications
(including `last.json` read/rename/replace) and lock creation; `loader_dir` itself is rechecked on every metadata
operation. This is a lexical preflight, not an atomic openat/dirfd transaction: a concurrent rewriter that swaps a
checked path between the check and the actual read/write/rename/remove can still race (rotation/publication use checked
atomic stage/replace under startup ownership; the crash handler has the separate boot guard below). Case-folded, 8.3,
UNC/device or other Windows lexical aliases are not canonicalized; native Windows confirmation of share/lock and
reparse behavior remains separate. On native Windows any symlink/reparse attribute is rejected. Under Wine only the
bwrap/drive mount alias reported as an `IO_REPARSE_TAG_MOUNT_POINT` directory is accepted for components up to
`loader_dir`; `IO_REPARSE_TAG_LX_SYMLINK` and every other reparse tag or uncertain existing metadata fail closed,
including crash/metadata leaves below `loader_dir` (Wine itself may follow Unix file symlinks before metadata APIs see
them; that Wine limitation is explicit and never weakens native checks). The ownership directory check reads
`FILE_ATTRIBUTE_DIRECTORY` because Wine classifies its mount point as a symlink `FileType` while native Windows still
requires a real directory. For crash-report publication under Wine, an existing destination cannot be proven not to be
a Unix file symlink through Win32 metadata, so it refuses the target; a missing destination is opened with
`CREATE_NEW`, so a later link makes the open fail instead of overwriting its target.

The production crash-report target is validated at boot: a linked `last.json`, crash directory or loader ancestor
refuses the target entirely before handler publication. The Windows handler still only formats into fixed stack
buffers and performs one precomputed create/write with no added locks, allocation, rotation or file management; it
skips `CreateFileW`/`WriteFile` when no complete non-empty record is available (never `CREATE_ALWAYS` zero bytes), and
opens the final leaf with `FILE_FLAG_OPEN_REPARSE_POINT`. Ancestor replacement after the boot check remains a
documented check/use race; native Win32 popup/handler execution still needs native confirmation. Live disposable
Windows/Wine ownership evidence measures direct lock-acquisition wait (including released-lock control), separate from
whole-game startup time; native Windows lock/share/reparse/lexical-alias behavior still needs native confirmation and is
not inferred from host tests or Wine.

Crash records use one fixed 4096-byte non-generic bounded formatter: the primary full record (including an extremely
long escaped session-log path or step/detail/mod fields) is used only when it fits exactly in 4096 bytes. On overflow
the buffer is cleared and a detached fallback retries with an empty `log` claim and UTF-8-safe truncated
step/detail/mod limits (128/256/64 bytes); if that fails, a final minimal record preserves the real time/code or returns
no record. Worst-case control-byte escapes still fit; partial/invalid JSON, hardcoded zero time/code and empty-file
publication never occur. Normal and crash lines use a fixed `BoundedLine<N>` formatter that limits content to `N - 1`
bytes so the terminating newline always fits, truncates only on a UTF-8 character boundary, and `finish_line` ensures
exactly one newline; oversized strings and call-ring lines therefore never emit partial/unterminated lines.

The `no-lua` switch file still disables the whole Lua host.

### Safe Mode (Shift at startup)

Hold **Shift** while the loader starts to boot once with Lua mods disabled, without creating or editing the
`no-lua` switch file. The loader logs `Safe Mode triggered` for that launch. Shift is sampled at two points:

* **Early sample** (before early mod/pak staging): the early pak sync is skipped entirely, so cooked mod paks
  are not staged or removed for that boot; the background Lua preload thread is skipped (bundled Lua modules can still be read synchronously later if no preload exists), and the crash prompt/guard is skipped
  because the session is already marked as having no mods. This early return also preserves an
  unacknowledged crash record and the safe-start streak for the next normal launch.
* **Late sample** (after engine/user32 initialization): Lua mods are still disabled for the boot, save
  backups and the crash prompt are skipped, but cooked paks may already have been staged by the earlier pak
  sync and are not removed or rolled back by the late sample.

The Shift shortcut does not write the `no-lua` switch file or change config/state files; ordinary startup
writes such as log rotation, boot markers and crash diagnostics can still occur. The next normal launch loads
mods again. Crash-dialog **Cancel** is distinct from Shift Safe Mode: it is selected inside `guard.rs` after
the crash record and streak have been read, so it acknowledges the record and updates the streak before
starting without mods. If the `no-lua` switch file is present it still takes precedence.

## Script error toasts and circuit breaker

A Lua error inside a mod (loading, hooks, timers, notifications, key binds) is still written to the log and
is now also shown as a short in-game toast naming the mod. Toasts are rate limited (at most one every 10
seconds, and one per mod per minute) so a failing hook cannot flood the screen.

Repeating callbacks (`Mod.hook`, `Mod.onObject`, `Mod.timer.every`, and frame callbacks such as
`Mod.nextTick`/`Mod.gameThread`/`Mod.delay`/`Mod.timer.nextFrame`) are additionally protected by a per-mod
circuit breaker. After **3 consecutive unhandled errors** in one callback registration it is quarantined:
timers are cancelled, hooks/object listeners are unregistered, the loader log records the offending `Mod.id`
and the error summary once, and further invocations are skipped without logging or toasting. A successful
callback clears the consecutive streak. Quarantine applies only to the broken callback chain; other
callbacks and other mods continue to run.

One-shot scheduling APIs (`Mod.nextTick`, `Mod.gameThread`, `Mod.delay`, `Mod.timer.after`,
`Mod.timer.nextFrame`) share breaker state only across a self-rescheduled chain using the same callback
function through the same API in the same mod instance generation. The same function used through a
different scheduling API, another mod, or a reloaded mod instance gets an independent state, so one
self-rescheduled chain cannot quarantine an unrelated registration. For a hook with both `pre` and `post`,
the two callbacks have separate consecutive-error streaks but belong to one handle: either callback
tripping quarantines and unregisters the whole hook registration. Native unregistration returning
`false` means the id is already absent and is treated as removed; a thrown unregistration error retains
ownership for cleanup retry.
