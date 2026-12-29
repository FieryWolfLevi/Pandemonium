<p align="center"><img src="../brand/wordmark-api.svg" alt="Pandemonium API" width="360"></p>

# Writing mods for PandemoniumLoader

> **Trust model.** Mods are trusted code. A mod's Lua runs with the full Lua standard library
> (`io`, `os`, `package`, ...) and the same rights as the game and the user. The per-mod
> environment exists only to keep each mod's globals separate; it is not a sandbox. Only install
> mods from authors you trust.

A mod is a folder in `Mods/` next to the game's `PUKEY_GODDESS_SHOT_TRICK` folder (in the game install folder).
It can contain Lua scripts, Unreal content paks, or both. Mods appear in the **Mods** menu on the title screen,
where players can enable/disable them and edit their settings.

## Your first mod

With the loader installed, open **Mods → Open Mods folder** on the title screen, then close the game.
[Download the starter ZIP](https://fierywolflevi.github.io/Pandemonium/MyMod.zip) and extract the
`MyMod` folder there, or create the two files below in a plain text editor. On Windows, show file
extensions so the files don't end in `.txt`. You don't need a separate Lua installation.

**`Mods/MyMod/mod.json`** identifies the mod and gives the player a key setting.

```json
{
  "format": 1,
  "id": "MyMod",
  "name": "My Mod",
  "version": "1.0.0",
  "api": "1.x",
  "game": "1.0.2",
  "lua": "main.lua",
  "settings": [
    { "key": "hotkey", "label": "Greeting key", "type": "key", "default": "F6" }
  ]
}
```

**`Mods/MyMod/main.lua`** runs when the loader starts the mod. The function inside
`Mod.keys.bind` runs later, each time the player presses the chosen key.

```lua
Mod.log("Ready")

Mod.keys.bind("hotkey", function()
    Mod.ui.toast("Cheers!")
end)
```

Start the game. Check that **My Mod** is on in **Mods**, restart if prompted, close the menu and press
**F6**. A **Cheers!** notification should appear. Change the message inside the quotes, save, restart
and try again. The two occurrences of `hotkey` connect the setting to the Lua callback.

Want a custom drink without writing Lua? The [workspace wizard](https://fierywolflevi.github.io/Pandemonium/modding.html#drink-starter)
and `modders-tools/cli.py create-mod --template drink` generate it from a drink name and alcohol value,
with optional original PNG artwork and an [optional consume-effect lesson](https://fierywolflevi.github.io/Pandemonium/modding.html#drink-consume-lesson).
If another enabled mod owns the same drink ID (or `drinks.json` has no matching entry), the generated
`main.lua` logs the reason and skips board placement, delayed retries and the consume effect so the other
owner and board stay untouched; change `DRINK_ID` and `id` together or create a mod with an unused ID.

Want autocomplete? See the [editor setup](../api/README.md). For more ideas, browse the
[API guides](api/README.md) or go straight to [testing and sharing](#test-and-share).

## Test and share

- **Missing from Mods?** Check for `Mods/MyMod/mod.json`, not `Mods/MyMod/MyMod/mod.json`.
  The folder name and `id` must match, including case. Use double quotes in JSON and no trailing commas.
- **Listed but nothing happens?** Search `PandemoniumLoader.log` (path below) for `[MyMod]`, `Ready`,
  `WARN` and `ERROR`. Check the greeting key in settings; restart after rebinding. If using a workspace,
  copy your latest files into the game again. The loader reads the installed copy.
- **Faster edits:** open **Mods** on the title screen and use **Reload** after changing a mod's Lua or
  data files. Toggle a Lua mod off/on in the same panel to run its cleanup and `onTitleScreen` callback
  again without a restart. The panel shows rejected/blocked reasons, affected mod ids, cleanup failures
  and **Restart required** cases; a rejected reload keeps the previous working mods. If a mod's
  `main.lua` throws while loading, its partial callbacks, export and newly registered cleanups are
  rolled back, and the panel reports the activation failure with the failed mod ids, error text and the
  healthy mods that reloaded; repair the file and use **Reload** again. If a mod with a failed
  cleanup is removed, reinstalled or replaced with different folder-lettering in the same session,
  the loader keeps that failed owner and **Restart required** barrier until a restart, keeps unrelated
  mods working and does not run replacement code; restart to activate the repaired/returned copy.
  Restart for early-loading scripts, pak changes or a restart prompt. Developers can also set `"debug": true` in
  `config/state.json` and look for `hot reload: Ctrl+R keybind active`; **Ctrl+R** uses the same
  validation and reload path.
- **Before sharing:** choose a unique folder name and matching `id`, set the display name and version,
  and test your ZIP in a clean folder. Check it statically first, then build the ZIP:

  ```bash
  # from a generated workspace; or use modders-tools/cli.py check-mod/build-zip in a checkout
  ./check-mod.sh mods/MyMod          # static checks; never launches the game or runs mod Lua
  ./build-zip.sh mods/MyMod           # preview the archive, block errors, write <id>-<version>.zip + SHA256SUMS
  ```

  **Check mod** checks the folder ID, `mod.json` and `drinks.json`/`cards.json` against the shipped
  schemas and loader rules, required files (including complete matching regular-file `paks/X.pak`,
  `X.utoc`, `X.ucas` triples), case-sensitive art paths, duplicate content IDs, malformed JSON with
  line/column, malformed `game` versions (distinct from the optional installed comparison), empty `choice`
  lists, `update.asset` parent references (`..`), hostless/user-info `homepage`/`issues`/`update.url`, and
  known compatibility requirements (for example a mod API range that does not include API 1.5.0). Missing or
  malformed required shipped schemas (`mod`, `drinks`, `cards`) are errors, not skipped. It rejects non-strict JSON (`NaN`, `Infinity`, `-Infinity` and numbers that overflow a
  double), mirrors the real loader's setting defaults (implicit 256-byte / explicit `maxLength` UTF-8
  string limits, `choice`/`key` defaults, `number` limits and finite values) and normalizes integral
  numeric IDs written as decimals/exponents (booleans are not IDs). Each error names the mod, file,
  field or line, observed value and a specific fix. Exit status is `0` for no errors, `1` for errors
  and `2` for usage problems. Optional checks that need an installed game or enabled mods are reported
  separately and never block packaging; static checks **cannot prove live behaviour**, so test the mod
  in the game too.

  **Build ZIP** shows the archive preview and refuses to write anything while check errors remain. It
  reuses `pndm validate`/`pndm pack` when available, then adapts the flat `pndm pack` output at the
  share boundary into one `<ModId>/` archive root, so the ZIP's `<ModId>-<version>.zip` extracts
  **directly into `<game>/Mods/`** (do not create a subfolder first) and yields
  `<game>/Mods/MyMod/mod.json`, not `Mods/MyMod/MyMod/mod.json`. `SHA256SUMS` is recomputed over the
  adapted ZIP. Both the installer and bundled paths use the same adaptation, verify actual member bytes
  against the staged preview and verify temporary artifacts before publication; failures keep prior good
  ZIP/SHA256SUMS outputs. Unsafe/nonportable entry paths (backslash, colon, control characters,
  reserved Windows device names, trailing spaces/dots, over 240 UTF-8 bytes), final rooted `<ModId>/...`
  entries (including reserved device ModIds and the 240-byte limit), nonportable output basenames and
  file-count/4 GiB size limits are rejected before either backend.

  **Filtering ownership:** Build ZIP owns the `config.json`/`data.json` local-state, saves, logs,
  workspace-reference, SDK/reference-export and outside-the-mod-folder link exclusions plus the
  archive coverage check. Shared `pndm pack`/schema rules own dotfiles/dot-directories, existing
  `*.zip`/`SHA256SUMS` and `.pndmignore`; `.pndmignore` is still honoured and author defaults in
  `mod.json` are kept.

  **Installer CLI discovery:** project, workspace and current-folder binaries are never run
  automatically. Use a trusted `pndm` / `PandemoniumInstaller` in an absolute trusted `PATH`
  directory outside current-folder, workspace and project folders (or symlink/rename it as `pndm` there; relative
  and empty `PATH` entries and aliases into those folders are ignored), a trusted
  `PANDEMONIUM_PNDM`/`PNDM_BIN` environment variable, or opt in with `--pndm PATH` (explicit opt-ins are
  preserved even inside the workspace). Without the
  installer CLI the bundled checker/packer uses the same schemas and flat ZIP/SHA256SUMS conventions.
  The finished output shows the ZIP path, direct-extraction installation steps and a short release
  description with dependencies and tested versions (unverified claims stay blank).

## Folder layout

```
Mods/
  MyMod/
    mod.json              required
    main.lua              optional entry script (default name; see "lua" below)
    paks/                 optional: X.pak + X.utoc + X.ucas
    config.json           written by the loader: the player's current settings
    anything_else.lua     modules you load with Mod.require("anything_else")
```

The loader keeps its own files (state, cache, logs, update staging and switch markers) in
`PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/`, next to the runtime DLL, so `Mods/`
contains only mods and their data:

```
PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/
  Scripts/                     loader Lua modules
  PandemoniumLoader.log        current run log (.log.1 and .log.2 are the previous two sessions)
  config/state.json            enabled flags, load order, loader settings
  cache/offsets.json           engine offsets keyed by executable hash
  cache/fsindex.txt            startup shallow snapshot of Mods/ and Content/Paks/~mods (deeper folders use the native directory listing)
  update/pending/              verified, staged self-update
  update/previous/             rollback copy of the last update
  update/boot-ok               boot-success marker
  update/denylist              versions the shim will not offer again
  crash/                       crash diagnostics
  native/status.json           last native-plugin startup result shown in the panel
  native/in-progress.json      startup transaction marker for interrupted-startup recovery
  install.json                 installer manifest
  debug, perf, no-lua, ...     optional switch/marker files
  perf.csv                     frame-time attribution
```

The folder name must equal the `id` in `mod.json`. Mods may also keep `data.json` (written by `Mod.data`) and
`lang/<code>.json` (read by `Mod.lang`).

## Manual loader update

The **Mods** panel normally installs loader updates in-game. If it reports a
staging error, for example **Access is denied** on an older Windows build, close
the game completely and install the latest release manually. This also applies
when you use the standalone installer from the same release.

1. Download `PandemoniumLoader-<version>.zip` or the standalone installer from the
   [latest release](https://github.com/FieryWolfLevi/Pandemonium/releases/latest).
2. Close the game completely. On Steam Deck, wait until the game process and
   its Wine/Proton session have exited.
3. In
   `PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/update/`, create
   a new, empty folder such as `manual-recovery-2026-12-18`. If `update/`
   does not exist, skip this step. Move these
   update-transaction entries into it if they exist (move them, do not delete
   them):
   `pending/`, `.pending-old/`, crash-leftover staging temp folders named
   `.pending-<pid>-<nanos>-<n>/`, `previous/`, `applying.json`, `boot.json` and
   `boot-ok`.
   If a move fails, stop before replacing files. Otherwise a stale update
   or rollback could overwrite your manual installation at the next launch.
   Do not move the whole `update/` folder. Keep `update.json`,
   `update-cache.json`, `update-status.json`, `update.log`, `shim.log` and
   `denylist` and `rollback.txt` in place. Also keep `install.json`, `config/`, `cache/`,
   `Mods/` and saves.
   The `denylist` prevents a version that failed to boot from being offered
   again. Do this before replacing any loader files. Keep the quarantine folder
   until the new loader starts successfully; it preserves the old rollback copy
   and diagnostics if you need them.
   The updater removes `.pending-old` only when it is a complete staged update
   whose manifest, file names, allowlisted destinations, sizes and SHA-256
   digests all verify. An unknown, partial or mixed `.pending-old` tree is left
   in place and the loader log warns you to inspect or quarantine it and follow
   these manual recovery steps before staging another update. Any existing
   `.pending-old` entry blocks rotating a new update, including a dangling
   symlink; the error preserves it and points here for manual recovery.
   The updater removes crash-leftover `.pending-<pid>-<nanos>-<n>/` staging
   temp folders only when the name has the allocator's exact canonical numeric
   form (non-zero PID, canonical decimal nanoseconds and attempt `0`–`127`),
   the owning process is definitely gone, and the folder has positive
   ownership evidence: either a valid updater ownership marker plus only
   regular staged file names in `files/`, or a complete staged tree whose
   manifest, file names, destinations, sizes and SHA-256 digests all verify.
   Padded or out-of-range names, partial legacy folders without that evidence,
   files, links/reparse points and folders with unrelated or mixed contents
   are left in place; the loader log warns you to inspect or quarantine them
   and follow these manual recovery steps.
4. Extract the whole ZIP into the game folder (the folder containing
   `PUKEY_GODDESS_SHOT_TRICK.exe`).
5. Run `install.bat` on Windows or `install.sh` on Linux / Steam Deck.
6. Start the game again.

The `Mods` folder, loader settings, cache and saves are kept. If you use the
standalone installer, do step 3 first and then run that installer instead of
steps 4–5.

## mod.json

Start with the [working manifest](#your-first-mod). `version` is your mod's version.
`api` is the range of **mod API** versions your mod supports, independent of the loader release number.
If you use newer features, narrow the range to match the API you need.

| Field | Required | Notes |
|---|---|---|
| `format` | yes | always `1` |
| `id` | yes | letters, digits, `_`; must equal the folder name |
| `name`, `version` | yes | text |
| `api` | recommended | semver range of the **mod API** your mod needs: `^1.0`, `~1.1`, `>=1.1`, `1.1.0`, `1.x`, or several joined by spaces (`>=1.1 <2`). Not satisfied by the loader's `Mod.apiVersion`: the mod is not loaded (state `error`, "needs mod API ^2.0, loader has 1.x"). Missing: warning "no api declared", treated as `^1.0` |
| `game` | no | game version the mod was tested on (`"1.0.2"`). A different running game version still loads the mod but shows a warning (newer: "may break"; older: "may not work") |
| `author`, `description` | no | text |
| `icon` | no | relative path of a square PNG (128x128 recommended) shown in the Mods menu. If omitted, `icon.png` is used when it exists; otherwise a placeholder with the mod's initial is shown |
| `lua` | no | relative path of the entry script. If omitted, `main.lua` is used when it exists |
| `paks` | no | `false` ignores the `paks/` folder; otherwise paks are detected automatically |
| `dependencies` | no | mod ids that must be enabled and load without error; they run first |
| `loadAfter` | no | optional mod ids that should load first when present and enabled |
| `loadStage` | no | `"ready"` by default; `"early"` runs during startup and requires a restart for edits |
| `nativeEntry` | no | explicit standalone x64 DLL/ASI entry (`path`, `sha256`, `architecture`, `role`, optional `settings`/`gameBuildSha256`); user enablement defaults off and changes need a restart — see [Native DLL plugins](#native-dll-plugins) |
| `saveNamespace` | no | namespace for [persistent storage](api/storage.md); defaults to the mod id |
| `settings` | no | array of [settings](#settings) shown in the Mods menu |
| `update` | no | `{ "github": "owner/repo", "asset": "Mod-*.zip" }` or `{ "url": "https://..." }`; exactly one of the two forms |
| `homepage`, `issues` | no | `https://` project / issue-tracker URLs |
| `license` | no | SPDX id or short name, e.g. `MIT` |
| `authors` | no | array of names (`author` still works) |
| `touchesSave` | no | `true` if the mod changes save data; the loader copies the `*.sav` files to `<Win64>/PandemoniumLoader/savebackup/<timestamp>/` before the mod runs for the first time |
| `permissions` | no | reserved capability names such as `["network"]`; informational only and shown to the player; mods are trusted code and are not sandboxed |

Details on these fields, the data-conflict report and the save backup: [docs/api/loader.md](api/loader.md).

A mod with an invalid manifest is listed in the menu as **error** with the reason, and never affects other mods.

### Manifest validation

`pndm validate` and `pndm pack` in the installer use the same manifest validator as
`--inspect`, matching the loader's `core/manifest.lua`/`core/settings.lua` rules:
`dependencies` and `loadAfter` are arrays of unique valid mod ids (self references
are rejected), `loadStage` is `"ready"` or `"early"`, `saveNamespace` is 1–64
letters, digits, `_`, `-` or `.` (not `.` or `..`), `touchesSave` is a boolean,
`permissions` entries are unique lowercase names starting with a letter, and
string setting defaults are limited by UTF-8 **byte** length. JSON object values
set to `null` are treated as absent, as in the loader's JSON decoder;
`pndm pack` preserves the original `mod.json` bytes. The loader's Lua table model
also accepts `{}` in place of an array for list fields, but `pndm validate` and
`api/mod.schema.json` intentionally require JSON arrays. `pndm pack` validates
before creating the output directory or writing the ZIP and `SHA256SUMS`, so a
rejected manifest leaves existing output files untouched.

The editor schema is a lint, not a runtime compatibility guarantee. It rejects
unknown top-level fields to catch typos, while the loader (and `pndm validate`)
ignores them for forward compatibility; it also rejects duplicate `authors` and
decimal `maxLength`, and cannot express self/duplicate id, setting default
membership/min-max/step or `api`/`apiVersion` agreement checks. A schema-valid
manifest can therefore still fail in the loader (for example duplicate
dependencies, a conflicting `api`/`apiVersion` pair, or an oversized default),
while a loader-valid manifest can be schema-invalid (for example an unknown
top-level field, duplicate author or `{}` list). `pndm validate` is offline:
`key` setting defaults are checked for identifier shape, while an unknown game
`Key` name is a runtime-only failure; number defaults outside `min`/`max` are
accepted and coerced by the runtime rather than rewritten by `pack`.

### Settings

Each entry: `key` (letters/digits/`_`), `label`, optional `description`, `type`, `default`.

| type | extra fields | value |
|---|---|---|
| `bool` | | `true`/`false` |
| `number` | `min`, `max`, `step` | values are clamped to min/max and snapped to `step` |
| `choice` | `choices` (array of strings) | one of the choices |
| `key` | | name of a `Key` table member, e.g. `"F6"`, `"NUM_ONE"`; unknown names are rejected |
| `string` | `maxLength` (default 256) | text |

Invalid values in `config.json` are ignored (the default is used) and logged.

## The Lua API

`main.lua` runs once at startup, if the mod is enabled, in its own environment. The standard Unreal scripting globals
work (`RegisterHook`, `FindFirstOf`, `ExecuteInGameThread`, `RegisterKeyBind`, `Key`, `FText`, ...), and global variables
you create stay private to your mod. You also get `Mod`:

| Member | Description |
|---|---|
| `Mod.id`, `Mod.name`, `Mod.version` | from the manifest |
| `Mod.apiVersion` | the loader's mod API version (a semver string); equals `Mod.game.apiVersion` |
| `Mod.dir` | mod folder, relative to the game's working directory, ends with `/` |
| `Mod.log(fmt, ...)` | `string.format`-style; writes `[MyMod] ...` to the loader log. Also `Mod.log.info/warn/error/debug` (see below) |
| `Mod.config.get(key)` | current value of a setting (default if never changed) |
| `Mod.config.set(key, value)` | validate + save; returns `true` or `false, err`. Does not call your own `onConfigChanged` |
| `Mod.onConfigChanged(fn)` | `fn(key, value)` after the player edits a setting in the menu |
| `Mod.onTitleScreen(fn)` | `fn(widget)` each time the title screen (`WB_Title_C`) is constructed |
| `Mod.require(name)` | loads `name.lua` from your folder (cached; `name` may contain `/`) |
| `Mod.key(settingKey)` | **deprecated** alias of `Mod.keys.fromSetting` (removed in 2.0) |

Errors thrown by `main.lua` or any callback are caught, logged with your mod id, and mark your mod as **error**.
If `main.lua` throws during load or reload, handlers, subscriptions, exports and cleanups acquired before
the error are rolled back; dependent mods report a dependency failure while unrelated mods keep working.
After disabling, reloading or repairing an entry, `Mod.events`, `Mod.export`, `Mod.import` and other facade
handles retained from the old attempt are inert, so only the current activation publishes or cleans up.
Persisted handles follow the same ownership rule: a retained old `Mod.config.set`, `Mod.storage.open`/`delete`
or open storage handle write/clear/close, and `Mod.data.set`/`clear`/dirty `flush` fail with a reason such as
`mod '<id>' is not active` (or `storage handle is closed` once closed) without modifying the replacement's
settings, files or callbacks. Read-only getters, storage namespace/list and clean closed flushes keep their
normal read/no-op behavior. Player settings changed from the Mods panel still save for a disabled mod, and
mods that intentionally share a `saveNamespace` can keep using it while both are live.

```lua
Mod.log("hello %s", Mod.name)

Mod.onTitleScreen(function(w)
    if not w:IsValid() then return end
    w.Version:SetText(FText("My build"))
end)

Mod.onConfigChanged(function(key, value)
    Mod.log("%s -> %s", key, tostring(value))
end)

Mod.keys.bind("hotkey", function() Mod.log("pressed") end)
```

### Rules that save you crashes

- Check every UObject with `:IsValid()`; lookups can return an invalid object instead of `nil`.
- Touch UObjects only on the game thread. The native loader runs key bindings, delays and repeating timers on the game tick. `ExecuteInGameThread` queues work on that same thread.
- Keep callbacks short. A timer or coroutine can split a loop across frames, but a long operation between yields can still freeze the game. There is no background Lua worker API in this build.
- Release [hooks](api/hooks.md) and key bindings with their handles when finished. Register cleanup through the API handles so disabling a mod can remove its hooks, listeners, timers and effects. Paks and early-loading scripts still require a restart when toggled or edited. Read settings inside callbacks so changes apply live.
- Never hook `PlayerController:ClientRestart` in this game.
- Objects you create from Lua can be garbage collected; parent them into a widget tree.

## Enabling, disabling, load order

State is stored in `<Win64>/PandemoniumLoader/config/state.json`: `{ "enabled": {"MyMod": true}, "order": ["MyMod"] }`. New mods start
enabled. Edit `order` to change load order (dependencies always load before the mods that need them).
Enabling or disabling an ordinary Lua mod in the Mods panel runs its cleanup or `main.lua` (and
`onTitleScreen` callbacks) live. **Reload** reloads all enabled mods after file edits and shows the
result in the panel; syntax/manifest/dependency errors leave the running mods untouched, an entry that
throws while loading is rolled back and reported as an activation failure with its dependent mods,
while a cleanup failure marks only that mod as needing a restart and keeps the other mods working.
Failed teardown ownership, its error and the restart barrier are retained in the process even if that
mod's folder is removed, reinstalled or only case-replaced; absent failed owners are not listed as
installed, replacement code stays blocked until a fresh process, and retryable cleanup work remains
retryable. Paks, early-loading scripts and irreversibly registered state still ask for a restart.

## Native DLL plugins

PandemoniumLoader stays the sole owner of `Win64/version.dll`. It can additionally load a
small number of explicitly declared standalone x64 DLL/ASI plugins from mod folders. A file
named `version.dll` inside `Mods/PUKEY_FOV/` is **not** activated by its filename: activation
requires an explicit `nativeEntry` object in that mod's `mod.json` and explicit user enablement
(default off), valid path containment, x64 PE header, pinned SHA-256 identity, and no duplicate
DLL filename/SHA-256 conflict among enabled entries.

```json
{
  "nativeEntry": {
    "path": "version.dll",
    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    "architecture": "x64",
    "role": "standalone",
    "settings": ["PukeyFOVMod.ini"]
  }
}
```

- `role: "standalone"` means the DLL initializes itself when mapped (for example from `DllMain`).
  `role: "proxy"` explicitly declares that it needs `Win64/version.dll` startup ownership; it is
  listed as blocked/unsupported and stays external (no chaining, no second proxy owner).
- The panel shows the owner, entry path/hash, **restart required**, blocked reason, last startup
  result (`loaded`, `blocked`, `failed`, `bypassed`, `disabled`, `not_run`) and the trust boundary.
  Toggle **Native plugin (restart)** in the mod's detail pane; default is OFF.
- Native DLL code runs in the game process with the same rights as the game. It is **not** Lua-isolated
  or sandboxed. No live unload, reload or hot swap is performed: enabling, disabling, changing metadata
  or fixing identity needs a full game restart. Reload/hot reload reports restart-required instead of
  touching the loaded plugin.
- Companion `settings` files inside the mod folder (typically adjacent) are validated for containment/existence and never rewritten by the loader; the plugin reads its own settings next to its module path. Changed/missing pinned files, wrong
  architecture, pinned game-build mismatch, duplicate entry basename/SHA-256 and unsupported proxy roles
  are blocked before any `LoadLibrary` call; a healthy peer still loads.
- **Safe boot / recovery:** the `no-lua` switch (and safe-start "start without mods") bypasses native
  plugins before activation, writes status `bypassed`, and loads nothing. The loader writes
  `native/in-progress.json` before mapping plugins and keeps only the current process's entries there.
  If the game dies during mapping, the next startup blocks that entry as `previous startup was interrupted`
  and preserves its marker while unaffected entries load normally. Close the game, then recover by
  disabling `config/state.json` `nativeEnabled` for that entry, removing the mod folder/settings, or
  deleting `PandemoniumLoader/native/in-progress.json`, and restart. Disabling or removing an interrupted
  entry clears its stale marker on that start, so re-enabling/reinstalling the same identity loads cleanly.
- Competing-host preflight currently recognizes `Win64/dwmapi.dll`; other foreign proxy hosts are shown
  by the read-only installed inventory but are not auto-detected or chained by native preflight.
- Installer/update/uninstall never overwrites a foreign `Win64/version.dll` or another existing foreign
  file at a planned target: it reports a **Foreign file conflict** and leaves bytes untouched. Uninstall
  removes only files whose bytes still match the install manifest and preserves user-replaced/third-party
  files, reporting them; `Mods/`, native plugin files/settings and unrelated `Win64` files are kept.

## Existing external mods (read-only)

The title-screen **Mods** panel now lists installed external entries read-only alongside
managed native mods. Use the **Filter** button to cycle All / Installed / External, enter
a **Search** term (name, source, owner, state or kind), and use **Refresh list** to
re-scan after external file or marker changes. The read-only external scan runs when the
panel is opened or refreshed (never during title-shell startup) and is deferred off the
click path; the panel shows a bounded-scan summary, notices/truncation reasons, each
row's root scope limit and truthful available/unavailable actions. External rows have no toggle, settings,
callbacks, dependencies or profile entries; they are never inserted into the loader
registry and Pandemonium never loads their scripts or changes their markers/settings.

Recognized read-only roots are the game `Mods/` folder (entries without a native
`mod.json`), structural Win64 external script-runtime `Mods/` roots, `Content/Paks`, `Content/Paks/~mods`,
top-level Win64 proxy/ASI/plugin candidates, and explicit additional roots listed one per
line in `PandemoniumLoader/config/external-roots.txt` (read-only; arbitrary paths from
external script-runtime settings are not followed automatically). Each row preserves its original root,
directory and filename, including numeric patch suffixes such as `_999` and literal
sibling names such as `#2`. Priority and winner are shown as **unknown**: display order
and numeric suffixes are not load order, and no asset parser or sidecar is consulted.

States are conservative. Marker files (`enabled.txt`, `mods.txt`) show configured
enabled/disabled, conflicting markers or an unconfirmed version-specific override;
disk presence is never reported as loaded. A script runtime row can show configured
enabled with runtime missing when no external script-runtime DLL/directory is found beside Win64;
even a present runtime is only `unconfirmed` until a future compatibility task proves
execution. Duplicate display names are separate rows until the same exact replacement
target path is shared, which is shown as a proven replacement-target conflict with
contents/priority/winner still unverified. Stock base `Content/Paks` files, template/example
folders, managed staged pak copies with matching `.pndmsig` sidecars and proven identical
duplicate bundles are excluded; an unmanaged `PNDM_`/`PGST_` prefix without a matching
sidecar stays visible with uncertainty, and `Mods/Staged/paks/` remains visible as a local
replacement candidate. Managed plugins inside a valid native manifest are shown as
read-only rows owned by that native mod.

The installer has the same read-only pre-launch view without starting the game:
`PandemoniumInstaller --installed-preview --game-dir PATH` (human preview) and
`--installed-json` (schema 1 `pandemonium.installed-view`), plus repeatable
`--extra-root PATH`. The installer Status screen also shows a collapsible preview. Proxy
conflicts at `Win64/version.dll` are reported before launch with the unverified startup
owner and a manual next action; the installer does not migrate, rename, back up, launch
or resolve anything automatically. H46 is inventory/display only; managed import and
runtime qualification belong to later tasks.

## Content paks

Put IoStore output in `MyMod/paks/`. **All three files are required**: `X.pak`, `X.utoc`, `X.ucas`
(a set missing one is skipped with a warning). At startup (and on enable/disable) the loader copies each complete set
to `Content/Paks/~mods/PNDM_<id>_<name>_P.pak/.utoc/.ucas` and deletes `PNDM_*` files of disabled or removed mods.
It never touches other files in that folder.

Each staged file has a `.pndmsig` sidecar containing a full-content `v2` digest (`v2:<size>:<hash>`) of the source.
Every launch hashes the whole source set to compare with that sidecar and also hashes the staged destination bytes,
so an edit anywhere in a source file is detected even when its length and timestamps did not change (for example one
byte at offset 128 KiB in a 256 KiB triple member), and a same-size damaged destination is repaired even when its sidecar
still matches the source. An interrupted A-to-B copy whose source was reverted to A is likewise detected and repaired.
Unchanged, verified sets are not re-copied: their destination files are left untouched and stay current. Missing or
old-format sidecars are re-copied once. A source read, destination read, copy or sidecar failure is never marked current;
the failed set is removed and retried on the next launch, while other mods' paks and unrelated files are left alone.

The engine mounts paks only at startup, so any staged pak change needs a restart (the menu tells the player). After an
edit, the next launch stages the new bytes under the same `PNDM_*` names without renaming or toggling the mod, and the
launch after that skips copying again. Restart the game once more to mount the staged pak in UE.

Building a pak with the UE 5.8 editor (project matching the game's `Bacchus` paths):

1. Create your assets under the same `/Game/...` paths you want to replace or add to.
2. Project Settings > Packaging: enable *Use Io Store*, *Generate Chunks*; cook the content.
3. Package (or run UnrealPak with `-Zen`/IoStore options such as `-cooked -iostore`) so the output contains
   `.pak`, `.utoc` and `.ucas`; chunk and name them `MyContent.*`.
4. Copy all three into `MyMod/paks/`.

For examining cooked game assets and confirming content paths, see the local [asset export workflow](ASSET_EXPORT.md).
For an author-side cooking workflow (a draft; in-game mounting is not confirmed yet), see the [content pak cooking guide](PAK_COOKING.md).
For hooks, reflection and low-level reference edits, see the [low-level Lua and reflection guide](LOW_LEVEL_MODDING.md).
For example, the Hellmouth bottle texture is `Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png`;
its game content path is `/Game/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010`.

## Utility API

Everything here is pcall-safe: callbacks that throw are logged as `[MyMod] ...` (hook errors are rate limited) and never
reach other mods. When a mod is **disabled**, the loader removes its hooks, object listeners and key binds and cancels its timers.

### Mod.log
`Mod.log(fmt, ...)` still works. `Mod.log.info/warn/error(fmt, ...)` add levels; `Mod.log.debug` prints only when
`"debug": true` is set in `<Win64>/PandemoniumLoader/config/state.json`. Formatting never throws (bad formats fall back to joined text).

### Mod.timer (callbacks run on the game thread)
| Call | |
|---|---|
| `Mod.timer.after(ms, fn)` | run once; returns a handle |
| `Mod.timer.every(ms, fn)` | repeat (minimum 10 ms) until `handle:cancel()`; the next tick is scheduled after `fn` ran |
| `Mod.timer.nextFrame(fn)` | run `fn` on the game thread as soon as possible |

Handles have `handle:cancel()` and `handle:isActive()`.

### Mod.keys
| Call | |
|---|---|
| `Mod.keys.bind(keyOrSettingKey, fn, {ctrl=,shift=,alt=})` | `keyOrSettingKey` is a `Key` name (`"F6"`) or the id of one of your `key` settings. Returns a handle (`handle.signature`, `handle:unbind()`) or `nil, err`. The handler runs on the game thread. If another enabled mod binds the same combination, both mods get a log warning. The bind is fixed at registration: a setting changed later applies after a restart |
| `Mod.keys.fromSetting(settingKey)` | the `Key` enum value of a `key` setting, or `nil` |

`unbind()` calls `UnregisterKeyBind`: the bind stops firing and the combination is freed in the conflict check. Disabling the
mod unbinds all of its keys.

### Hooks and objects
| Call | |
|---|---|
| `Mod.hook(path, pre, post)` | `RegisterHook` wrapper; `pre`/`post` optional (not both nil). Returns `{path, id, ids, unhook(), isActive()}` or `nil, err` (e.g. function not loaded yet). Callbacks receive the hook context as an extra last argument (see [hooks](api/hooks.md)) |
| `Mod.hook(path, {pre=, post=, block=})` | options form. `block = true` skips the original function; `block = fn(self, ..., ctx)` skips when it returns true |
| `Mod.onObject(classPath, fn)` | `NotifyOnNewObject` wrapper, `fn(obj)` per new object. Returns `{classPath, id, unhook(), isActive()}` or `nil, err` |
| `Mod.find(className)` | first valid object or `nil` |
| `Mod.findAll(className)` | array of valid objects (empty if none) |
| `Mod.findByName(name, className?)` | with `className`: first valid object of that class whose short or full name equals `name`; without: `StaticFindObject(name)` (needs a full path) |
| `Mod.isValid(obj)` | `true` only for a live UObject |

### Mod.data
Per-mod persistent key/value store in `Mods/<id>/data.json` (separate from the player's `config.json`).
`get(key, default)`, `set(key, value)` (JSON-encodable values; returns `true` or `false, err`), `delete(key)`, `all()`,
`clear()`, `flush()`. Writes are debounced (about 1 s); call `flush()` when you need it on disk right now.

### Mod.events, Mod.export, Mod.import
- `Mod.events.emit("ping", ...)` publishes `"<YourId>:ping"` (you can only emit your own events). Returns the number of handlers run.
- `Mod.events.on("OtherMod:ping", fn)` subscribes (`on("ping", fn)` means your own event); returns an `off()` function.
- `Mod.export(tbl)` publishes your API; `Mod.import("OtherMod")` returns it, or `nil, reason`. `OtherMod` must be in your
  `dependencies` (so it already ran) and enabled.

### Mod.util
`deepCopy`, `merge(base, over)` (new table, deep), `clamp`, `lerp`, `round(x, decimals)`, `trim`, `split(s, sep)` (plain
separator), `startsWith`, `endsWith`, `keys`, `values`, `contains`, `format(fmt, ...)` (never throws),
`json.encode/decode/array`, `random(seed)` returning a generator with `:next()` (0..1), `:int(a, b)`, `:pick(list)`
(same sequence on every platform).

```lua
-- run
local bounded = Mod.util.clamp(5, 0, 3)
assert(bounded == 3)
```

### Mod.lang
`Mod.lang.t(key, args?)` looks the key up in `lang/<code>.json` of your folder (flat `{"key": "text"}`; `{1}`, `{name}`
placeholders are filled from `args`) for the current language (`ja-JP` tries `ja-jp`, then `ja`), then `en`, then returns the key.
`Mod.lang.current()` is the game's language if detectable (else `"en"`); `Mod.lang.set("de")` overrides it.

### Version info
`Mod.gameInfo()` returns `{version, build, source}`: the game version from the title screen's `Ver.x.y.z` text
(`source = "title"`), the cached value from the last run before the title appears (`"cache"`), and the Steam build id.

### Cookbook

```lua
-- 1. a periodic check that survives errors
local h = Mod.timer.every(2000, function()
    local pc = Mod.find("BCS_PlayerController")   -- adjust to a real class
    if pc then Mod.log.debug("controller found") end
end)

-- 2. a hotkey with a modifier, remembered between runs
Mod.keys.bind("F7", function()
    local n = Mod.data.get("presses", 0) + 1
    Mod.data.set("presses", n)
    Mod.ui.toast(Mod.lang.t("pressed", { n }))
end, { ctrl = true })

-- 3. react to objects and talk to another mod
Mod.onObject("/Script/Engine.CameraComponent", function(cam) Mod.log.info("camera spawned") end)
local lib = Mod.import("MyLibMod")                -- listed in "dependencies"
if lib then lib.doThing() end
Mod.events.on("MyLibMod:ready", function() Mod.log("lib is ready") end)
```

## External 4.0-style Lua compatibility

Mods can opt in explicitly with `"luaCompat": "extlua-4.0-subset-v1"` in `mod.json` to run an
unmodified, user-supplied script written for the documented external scripting runtime's Lua API,
version 4.0.0, without installing that runtime or any bundled runtime code. The mode is per mod and
opt-in: mods without the field keep the normal Pandemonium environment, and external mod folders
outside `Mods/` (or without `mod.json`) are never discovered or executed automatically. The loader
does not rewrite `main.lua`/sibling scripts, does not patch global `require`/`dofile`/`package` or
`Key`, and does not run two copies of a mod.

Exactly what the subset provides:

| Area | Supported behaviour |
|---|---|
| Entry and modules | `main.lua` (or the manifest `lua` path inside the mod folder) runs in its private environment. `require(name)`, `dofile(path)`, `loadfile(path)` and `load` use a per-activation `package` table (`package.path`, `package.loaded`, `package.preload`) rooted at the entry script's folder; sibling modules and nested `?/init.lua` files resolve inside the mod folder only. `.` becomes `/` in module names, `.lua` is optional, module cycles error clearly, cached modules are private to the activation, and a reload/re-enable starts with fresh module state. Traversal, absolute paths outside the mod folder and external `package.path` patterns are rejected with a `luaCompat` diagnostic. Standard `debug.getinfo(1, "S").source` still reports the real script path so folder-relative `dofile`/`package.path` code works. |
| Delayed game-thread loop | `LoopInGameThreadWithDelay(delayMs, fn)` returns a numeric handle (starting at 1 per activation), runs `fn` on the game thread, logs callback errors and keeps going, ignores the callback's return value (version 4.0.0 behaviour) and stops through `CancelDelayedAction(handle)` (returns `true` once, then `false`) or disable/reload. `LoopAsync(delayMs, fn)` is the older form that stops when `fn` returns `true`. `ExecuteInGameThread(fn)` and `ExecuteWithDelay(ms, fn)` run callbacks on the game thread with owned error isolation; callbacks from a retired activation are suppressed. |
| Hooks | `RegisterHook(path, pre, post)` follows 4.0 path rules: `/Script/...` takes an optional pre callback and optional post callback; any other path treats callback 2 as a post callback and ignores callback 3. Callback 1..N are the object and function parameters as userdata with `:get()`/`:set()` (the loader's trailing hook context is not passed to the mod). For post callbacks, when the loader exposes a return slot (`ctx:getReturn() ~= nil`), an extra return-value argument is appended which supports `:get()`/`:set()`; it is a Lua table wrapper, not engine userdata. A non-nil callback return value overrides the UFunction return value (`nil` leaves it unchanged) for engine-originated calls; callbacks for a call made from mod Lua are deferred until that outer Lua entry returns, so they are observed once but cannot change that synchronous caller's return value. Callback errors are logged and do not stop other hooks. `UnregisterHook(path, preId, postId)` removes the registration and returns `nil`; zero ids mean "no callback for that half" and never match another registration's absent half. Registration ids are opaque loader ids and the same id may be returned for both halves. Disabling, reloading or rolling back a failed load unregisters all owned hooks and silences old callbacks. |
| Key binds | `RegisterKeyBind(key, fn)` and `RegisterKeyBind(key, modifiersTable, fn)` bind through the loader's existing game-thread key dispatch and return `nil`. The environment has private copies of `Key` and `ModifierKey` with the same documented virtual-key names and numeric codes; `IsKeyBindRegistered` is available from the normal bindings. Callback errors are logged; disable/reload unregisters owned binds and suppresses old callbacks. The reference API has no global unregister function; cleanup is automatic (the loader's normal `UnregisterKeyBind` extension remains visible on the environment). |
| Map hook | `RegisterLoadMapPostHook(fn)` returns `nil` and registers a callback invoked in registration order once per observed World change on the game thread. A lightweight owned game-thread watcher (100 ms poll) compares the current `World` object; it does not add a native `LoadMap` detour, AOB scan, custom offset or second native hook. The callback receives five arguments `(Engine, World, nil, nil, "")`: `Engine` and `World` behave like other object userdata (`:IsValid()`, `:GetFullName()`, `:get()`), while the FURL and PendingNetGame positions are `nil` in this subset and the error string is `""`. Errors are logged and do not block later hooks. Disable/reload removes the hook and stops the watcher; there is no unregister function in the reference API. |
| Objects and validity | Existing Pandemonium bindings remain available: `FindFirstOf`, `FindAllOf`, `StaticFindObject`, `FindObject`, `StaticConstructObject`, `CreateInvalidObject`, `FName`, `FText`, `LoadAsset`, `LoadClass`, object `:IsValid()`, `:GetAddress()`, `:GetFullName()`, `:GetFName()`, `:GetClass()`, `:GetOuter()`, `:get()`, property reads/writes and reflected UFunction calls. |
| Owner tracking and diagnostics | Every loop handle, hook, key bind and map hook belongs to the current H31 activation. Disable and reload clean them up; a failed entry rolls them back and retires callbacks. Errors name the mod id and callback; invalid modules/paths and unsupported calls include `luaCompat` and the reason. The manifest mode appears in `ModInfo.luaCompat` and the Mods panel detail. Existing enable/disable state, save backup behavior (`touchesSave`), permissions metadata and original files are unchanged. |

Unsupported in this first subset (calls raise an actionable `luaCompat ... is unsupported` error;
optional helpers can still be probed with `pcall`/`type`):

- Native/custom properties and offsets: `RegisterCustomProperty`; native modules, AOB scans, custom
  offsets, native detours and reconstructed ABI bindings.
- Lifecycle/engine hooks other than `RegisterHook`/`RegisterLoadMapPostHook`:
  `RegisterLoadMapPreHook`, `RegisterInitGameStatePreHook/PostHook`,
  `RegisterBeginPlayPreHook/PostHook`, process-console/call-function/ULocalPlayerExec hooks,
  console command handlers, `RegisterCustomEvent`.
- Other lookup/delayed-action helpers: `FindObjects`, `ForEachUObject`, `ExecuteAsync`,
  `ExecuteInGameThreadWithDelay` and the delayed-action pause/reset/query family,
  `MakeActionHandle`.
- Tools/helpers: `DumpAllObjects`, `GenerateSDK`, `GenerateLuaTypes`,
  `GenerateUHTCompatibleHeaders`, `DumpStaticMeshes`, `DumpAllActors`, `DumpUSMAP`,
  `DumpJMAP`, `RestartCurrentMod`, `UninstallCurrentMod`, `RestartMod`, `UninstallMod`,
  `IterateGameDirectories`, and third-party shared helper libraries such as `UEHelpers` (a
  missing `require` names the module and searched paths).
- Marginal Lua library gaps: C modules/`package.loadlib`/`package.searchpath` are not provided, and
  the map hook gives nil placeholders for the FURL/PendingNetGame positions described above.

Verified comparison limits against the pinned 4.0.0 reference runtime (recorded in the private task
evidence): the selected `/Game` title `Construct` hook matches for both the normal game trigger and a
separate reflected call (including callback argument count and validity), as do timer error/cancel
semantics, explicit `UnregisterHook` removal, and the map hook's count/engine/world arguments. Reported
explicitly rather than hidden: (1) a nested Blueprint-to-Blueprint call made by the game inside a
Blueprint function (for example `WB_Title_C:RefreshChallengeButton` called from `Construct`) bypasses
Pandemonium's ProcessEvent hook when triggered normally by the Blueprint VM; it is observed when called
directly/reflected, after the deferred flush; (2) reflected calls made from mod Lua defer hook callbacks
until the outer Lua entry returns, so a post callback cannot change that synchronous caller's return
value (the reference applies it inline); (3) for a `/Script` native hook whose Lua-originated snapshot
exposes no return slot, the post return-parameter argument is omitted and the original result stands;
(4) the map hook's FURL and PendingNetGame argument positions are `nil` instead of runtime userdata.
These are the exact observed boundaries of this subset; native modules, custom properties, custom
offsets, AOB scans and native detours remain excluded.

The compatibility runtime table exposes `GetVersion()` returning `4, 0, 0`. This subset is verified
against the public 4.0.0 API documentation and original inert fixtures only; no third-party mod is
repackaged, converted or claimed as qualified. Mods that need native modules, custom properties or
custom offsets stay external unless they only use the subset above. The first live qualification is
for the verified timer/hook/map/key subset; exact reference runtime identity, game/content identity
and separate reference/Pandemonium-only comparisons are recorded in the private task evidence.

## API areas

Browse the [topic guides](api/README.md) or [search the API reference](https://fierywolflevi.github.io/Pandemonium/reference/index.html). The status
column says how far a feature has been checked in the running game:

- **Tested in game**: observed working in the game.
- **Partly tested**: only the operations named have been observed in the game.
- **Experimental**: not yet confirmed in the game. Check return values and logs. A native engine call can
  still fail or crash even if the Lua code passes its tests.
- **Unavailable**: present in the API, but always returns "not supported yet".

Every module is loaded lazily and isolated: if one fails, the others (and your mod) keep working.

| Area | API | Status | Guide |
|---|---|---|---|
| Hooks | `Mod.hook`, `unhook()`, `ctx:skip()`, `ctx:setReturn()`, `Mod.hook(path, {block=})` | Partly tested: `Mod.hook` and `unhook`. Hook context and blocking are experimental | [hooks](api/hooks.md) |
| Object lookup and reflection | `Mod.find/findAll/findByName/isValid`, `Mod.onObject`, `Mod.findWhenReady`, `Mod.reflect.get/set` | Partly tested: `Mod.onObject`, `Mod.find`. The rest is experimental | [objects and reflection](api/objects.md) |
| Engine delegates | `BindDelegate(obj, "Prop", fn)`, `obj.Prop:Add/Remove/Clear` | Experimental | [delegates](api/delegates.md) |
| Enums | `Mod.enum(name)`, `Mod.enum.name/value/entries`, `GetEnum` | Read-only; unknown names return `nil, err` | [enums](api/enums.md) |
| Soft object properties | `Pndm.SoftObject` userdata (`:ToString()`, `:Get()`, `:Load()`) | Experimental | [soft objects](api/soft_objects.md) |
| Reflection dump | `Mod.debug.dump/inspect/classOf/functions` (developer tool) | Experimental | [debug](api/debug.md) |
| Battle phases and events | `Mod.game.phase()`, events `phase`, `alcoholChanged`, `cardTierChanged`, `ruleChanged`, `battleEnd`, `coinsChanged` source | Experimental | [game phases](api/game_phases.md) |
| Battle controls & animation speed | `Mod.battle.*`, `Mod.anim.setPlayRate` | Partly tested: battle speed scales live playback components and restores baselines; opponent Trick AI hooks and hand limits are live-tested | [battle controls](api/battle.md), [animation montages](api/anim.md) |
| Text tables | `Mod.text.get/find/entries/version/add/addFromFile/groups/currentLanguage` | Partly tested: reads. Writes need map-backed tables, which the game does not use | [text](api/text.md) |
| Dialogue and voices | `Mod.dialogue.add/addLine/say/replace/replaceLine/restoreLine/redirect/react/pool/subtitle/choice`, `drinks.add{reaction=}` | Experimental | [dialogue](api/dialogue.md) |
| Audio and video | `Mod.audio.play/voice/playFile/replace/restoreAll/stopAll/list`, `Mod.media.replace/restore/list/skipIntro` | Partly tested: `Mod.audio.play`, voice mute and restore, video path redirect and restore | [media](api/media.md) |
| Assets | `Mod.assets.texture/replace/add/get/restore/restoreAll/replaceFromFolder` | Partly tested: PNG import, reversible texture swap, WAV add and restore | [assets](api/assets.md) |
| Object references (native) | `ImportTexture`, `ReplaceReferences`, `RestoreReferences`, `FindReferencers` | Partly tested: PNG import, replace and restore | [references](api/references.md) |
| Native audio | `PndmAudio.load/play/stop/stopAll/isPlaying/duration/setBusVolume/getBusVolume/available` | Partly tested: WAV loading | [native audio](api/audio_native.md) |
| Drinks | drink `onConsumed`, `alcohol(ctx)`, `tp`, `pool`, `cards`, localized names, `Mod.game.on("reroll")`, `Mod.game.on("lineup")` | Partly tested: custom drinks, `onConsumed`, dynamic alcohol, reroll (NewDrinks) | [drink additions](api/game_drinks_ext.md) |
| Script cards, tokens, levels | `tricks.add{onUse=}`, `tricks.addToken`, `Mod.game.levels.*` | Experimental | [cards and levels](api/game_cards_ext.md) |
| Femme rules and AI | `Mod.game.famRules.*` including `everyGlasses/everyTurns/everyRounds` triggers, `Mod.game.fam.*`, `Mod.battle.onOpponentTrickSelect` | Experimental | [Femme rules](api/fam_rules.md), [battle controls](api/battle.md) |
| Souls, player, coins | Permanent-soul drink unlocks; `Mod.game.player.getCoins/addCoins/setCoins`; `Mod.ui.confirmSpend{cost=...}` | Partly tested: coins and `confirmSpend` | [souls and economy](api/souls_economy.md) |
| Run lifecycle and coin sources | `Mod.run` / `Mod.route` reset on new game, game over and endings; events `bunny`, `soulAcquired` | Experimental | [lifecycle](api/lifecycle.md) |
| World, FX, console | `Mod.world.*`, `Mod.world.light`, `Mod.world.fog`, `Mod.fx.motionBlur`, `Mod.console(cmd)` | Experimental | [world and motion blur](api/world.md) |
| Local event bridge | `Mod.bridge.available/status/emit/onMessage/poll` | Experimental, opt-in localhost only | [local event bridge](api/local_bridge.md) |
| UI widgets | `Mod.ui.toast/panel/subtitle/banner/message/confirm/confirmSpend/spendPrompt/choiceModal/settingsPanel/overlay`, `Mod.ui.title.*` | Partly tested: `toast`, `overlay`, `confirmSpend`; modal input ownership, exact keys/repeats, mode restoration and retained lock retries are tested live/unit | [UI widgets and coin spending](api/ui_widgets.md) |
| Controller focus and guides | `Mod.ui.focus.get/push/navigate/select/back`, `Mod.ui.buttonGuide.text/family/moveKeys/setAction` | Tested live on the title screen with `UINavPCComponent`/`BCS_ButtonGuideLibrary` readback | [Controller focus and button guides](api/ui_focus.md) |
| Native settings | `Mod.game.settings.get/specialEffects/fov/moveSpeed/audio/language/onChange` | Tested live against `BCS_UserSettingsSubsystem` and `BCS_GameUserSettings` | [Native game settings](api/game_settings.md) |
| Input locks | `Mod.input.pushLock/popLock/isLocked/locks` | Tested live with nested locks, native wall-clock timed expiry reconciliation, disable cleanup, restored title controls, and 24-hour default expiry (engine 0-second locks expire immediately) | [Input and controller prompts](api/input.md) |
| Vanilla achievement guard | `Mod.achievements.suppress/restore/isSuppressed/suppressions/status` | Tested live at the local `BCS_AchievementSubsystem` guard boundary | [Vanilla achievement guard](api/achievements.md) |
| Trophies and routes | `Mod.trophies.*`, `Mod.route.*` | Tested (pure Lua, no game access) | [trophies](api/trophies.md), [route](api/route.md) |
| Endings and modes | `Mod.endings.list/get/on/add`, `Mod.modes.*` | `Mod.endings.trigger` handles custom definitions only; vanilla ending detection is experimental | [endings](api/endings.md), [modes](api/modes.md) |
| Persistent storage | `Mod.storage.open/namespace/list/delete` | Tested: versioned JSON stores, `saveNamespace` isolation, schema migrations | [storage](api/storage.md) |
| Loader metadata | extra `mod.json` fields, data-conflict report, save backup | Tested (loader only) | [loader](api/loader.md) |

Data-conflict report: when two enabled mods register the same drink, card, rule, soul, text key or key bind, the Mods menu
shows a warning on both (the first registration wins).

## Assets, audio and voice lines

Images, audio, videos and text can be replaced from loose files in the mod folder, with no `.pak` needed.


- `Mod.assets.replace(target, file, opts)` looks at the extension of `file`. Images go through the native `ImportTexture`
  and `ReplaceReferences` (every object that points at the original texture is rewritten, new holders are re-scanned with a
  throttle); audio goes to `Mod.audio.replace`; `.mp4` to `Mod.media.replace`. JSON text writes via `Mod.text` require map-backed tables, which the game does not use.
  The handle (`handle:restore()`, `handle:isActive()`) undoes it; `Mod.assets.restoreAll()` undoes everything of the mod and
  runs automatically when the mod is disabled.
- Cooked-only types (meshes, animations, blueprints, `.uasset`) cannot be replaced at runtime and return an error that
  points at a content pak (see "Content paks").
- Audio files play through `PndmAudio` (needs a working audio device; `PndmAudio.available()` tells). Voice lines: a text key
  or a `/Game/Bacchus/Audio/Voice/...` SoundWave is muted, and your file plays when the line is shown.
- Two mods cannot replace the same target: the second call returns `nil, "asset '...' is already used by ..."`.

```lua
-- replace a drink icon from a PNG in the mod folder, undo it on demand
local h, err = Mod.assets.replace("/Game/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010", "art/hellmouth.png")
if not h then Mod.log.warn("icon replace failed: %s", tostring(err)) end

-- a voiced line
Mod.dialogue.addLine{ key = "MYMOD_HELLO", text = { en = "Welcome back." }, voice = "voice/hello.ogg" }
Mod.dialogue.say("MYMOD_HELLO")

-- per-run data that resets on a new game, a zero-lives game over and every ending
Mod.run.onReset(function(ctx) Mod.log("run reset: %s %s", ctx.reason, tostring(ctx.endingId)) end)
Mod.game.on("bunny", function() Mod.log("bunny interaction") end)
```

## Security

Mods run with the user's rights and are not sandboxed. Do not ship obfuscated code, and declare in your mod's
description what it does (files it touches, network access, programs it starts). Users decide to trust you based on that.

## Versioning and deprecation

- The loader's mod API follows **semver** (`Mod.apiVersion`): minor releases only add; breaking changes
  only come with a new major. Declare what you need with `"api"` in `mod.json`; a mod whose range is not satisfied is not loaded.
- A name that gets replaced is **deprecated, not removed**: it keeps working for at least one whole major version.
  The first use per mod logs a deprecation warning that names the replacement (for example `Mod.keys.fromSetting` for
  `Mod.key`), and the warning appears in the Mods menu next to the mod.
- Game updates: set `"game"` to the version you tested. A newer or older running game still loads the mod but shows a warning.
- Mods that never declare `api` get a warning and are treated as `^1.0`.
- API `1.5.0` adds runtime feature checks: `Mod.hasFeature("Mod.addSoul")` and
  `Mod.requireFeature("Mod.addSoul")` tell mods whether an addition is present instead of trusting
  `Mod.apiVersion` alone. Earlier `1.4.0` loaders also omit the check itself, so guard with
  `type(Mod.hasFeature) == "function"` and fall back to checking the API member; see the
  [compatibility guide](api/compatibility.md) for the tested pattern and update message.
- New mods that use APIs added after `1.4.0` should also declare `"api": "^1.5"`. Existing manifests
  keep working. `apiVersion` in a manifest is only an alias for `api`; old loaders that ignore new
  manifest fields are still protected by the runtime feature check.

## Troubleshooting

- **Log file**: `<game>/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/PandemoniumLoader.log` is the current session; the previous two sessions are `PandemoniumLoader.log.1` and `.log.2`. Search for `[Pandemonium]` and `[YourModId]`.
- Mod missing from the menu: the folder needs a `mod.json`; folders starting with `_` or `.` are ignored.
- State `error` with "Invalid mod.json": the message names the field. Common causes: `id` differs from the folder name, trailing commas, missing `version`.
- "dependency ... missing/disabled": install and enable the dependency, then re-enable your mod.
- Mod does nothing: no Lua file found (check `lua` in the manifest) or an error in `main.lua` (see the log).
- Pak mod has no effect: all three files present? Did you restart? Check `Content/Paks/~mods/` for `PNDM_*` files.
- Settings not saved: the folder must be writable; look for "could not write config.json" in the log.
- No Mods menu: the UI module is separate from the core; the log says "UI module not available" when it is missing. Mods still run.

## Mod.game API

Created by `api/game.lua`; pure logic in `api/game_defs.lua` and `api/game_events.lua` (unit-tested). Every call is
pcall-protected and returns `ok, err` (or `nil, err`) instead of throwing; problems are written to the log as `[game] ...`.
Game facts and what has been tested in the game: [GAME_SYSTEMS.md](GAME_SYSTEMS.md).

| Call | Purpose |
|---|---|
| `Mod.game.apiVersion` | same semver string as `Mod.apiVersion` |
| `Mod.game.loadData(rel)` | decode a JSON file of the mod folder |
| `Mod.game.drinks.add(def)` / `addFromFile("drinks.json")` | register custom drinks (`id>=1000, name`; optional `alcohol tp template special icon description onlyByTransform followsBartender ignorePerGlassEffects unlock`) |
| `Mod.game.drinks.modify(id, patch)` / `get(id)` / `list()` / `unlock(id)` | change/read the game's own drinks |
| `Mod.game.tricks.add(def)` / `addFromFile("cards.json")` | register custom cards (`id name template drawRate requiredAlcohol params rankParams description icon special unlock`) |
| `Mod.game.tricks.modify(id, patch)` / `list()` / `give(id)` | patch, list, hand a card to the player |
| `Mod.game.rules.set(name,v)` / `get(name)` / `clear(name)` / `names()` | house rules (values clamped) |
| `Mod.game.state()` | `{inGame, coins, level, round, lifePoints, alcoholMax, handLimit, difficulty, challenge, tricks, turn, player, fam}` |
| `Mod.game.addCoins(n)` / `setCoins(n)` | coin actions |
| `Mod.game.on(event, fn)` | subscribe; returns an unsubscribe function; handler errors are isolated |
| `Mod.assets.texture(path)` | PNG/JPG/BMP/TGA -> Texture2D, cached (the rest of `Mod.assets` is described under "Assets, audio and voice lines") |
| `Mod.battle.onOpponentTrickSelect(fn)` | inspect Femme's hand/glasses and override or skip her applied Trick; returns an unsubscribe function |
| `Mod.battle.setHandLimit(n)` / `setHandLimit(nil, opts)` | override the hand cap (`nil` = unlimited) and show an overflow list when the native hand UI cannot reach every card |
| `Mod.ui.toast(text, seconds=4)` | on-screen notification (top right, stacks up to 5, works in battle and title). Failures only log |

Events tested in the game (see [game systems](GAME_SYSTEMS.md#8-tested-in-the-game)): `gameStart(state)`, `roundChange(index)`,
`turnStart(state)`, `drink({who="player"|"fam", drinks={{id,name,alcohol,tp}}})`, `coinsChanged(delta,total)`,
`dialogue(text,speaker)` (may return replacement text), `trickUsed(info)`, `lifeLost(state)`, `levelChange(level)` and
`reroll(state)`. Never call `DrinkerStatusComponent:Drink` yourself (crash).

Experimental events: `phase`, `alcoholChanged`, `cardTierChanged`, `ruleChanged`, `battleEnd`, `lineup` and
`coinsChanging`. `coinsChanged` also passes a third `source` argument. The extension tables `Mod.game.phase()`, `levels`,
`famRules`, `fam`, `souls`, `player` and `keys` are described in their guides; `drinks.add` / `modify` accept more fields
(`alcohol` as a function, `pool`, `cards`, localized `name`/`description`, `reaction`) and `tricks.add` accepts `onUse`.

Dialogue replacement: a `dialogue(text, speaker)` handler may return a new string; it is shown instead. Handlers chain in registration order.
