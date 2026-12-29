# Reflection dump and inspector (`Mod.debug`)

Runnable example: [LoaderInspector](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/LoaderInspector).

`Mod.debug` is a developer tool. It reads the game's live reflection data and
can write an offline mapping file (`.usmap`) for tools that parse unversioned
assets. All reads happen on the game thread; a dump is bounded but may take a
moment on a large filter, so run it from a timer or a key bind, not every frame.

```lua
-- run
Mod.onTitleScreen(function()
    Mod.timer.after(5000, function()
        local summary, err = Mod.debug.dump("/Script/Bacchus")
        if not summary then
            Mod.log.warn("dump failed: %s", err)
            return
        end
        Mod.log.info("wrote %d packages (%d classes) to %s",
            summary.packages, summary.classes, summary.usmap)
    end)
end)
```

`Mod.debug.modId` is the `id` of the mod that owns this facade; use it when logging or
attributing diagnostics from shared debug output.

## `Mod.debug.dump(filter?)`

Walks every live `UClass`, `UScriptStruct` and `UEnum` object. `filter` is an
optional package prefix such as `"/Script/Bacchus"`, `"/Game/Bacchus"` or a
single asset package path. With no filter the whole object array is dumped.

It writes to `<Win64>/PandemoniumLoader/dump/`:

* one readable JSON file per package (`Script_Bacchus.json` for
  `/Script/Bacchus`), with:
  * classes and structs: `super`, own properties (`name`, `kind`, `offset`,
    `size`, `array_dim`, `flags`, recursive `inner`/`value`/`struct`/`enum`
    type information) and functions (`name`, `flags`, parameters with their
    types, return value);
  * enums: a `values` object mapping entry name to value;
* `reflection.usmap`: a standard uncompressed usmap v0 mapping (names, enums,
  structs and recursive property schemas) for offline asset tools.

Returns a summary table `{ packages, classes, structs, enums, files, usmap }`,
or `nil, err`.

## `Mod.debug.inspect(object, depth?)`

Returns a multiline string of the object's class, every property (name, kind,
offset and current value) and a short nested rendering of structs/arrays.
`depth` defaults to `2` and is clamped to `0..8`; at most 256 properties are
shown.

```lua
local drink = Mod.find("BCS_DrinkDataAsset")
Mod.log.info("%s", Mod.debug.inspect(drink, 1))
```

## `Mod.debug.classOf(object)`

Returns the class name, and as a second value the class object. Returns
`nil, err` for something that is not a UObject.

```lua
local class, classObject = Mod.debug.classOf(drink)
```

## `Mod.debug.functions(object)`

Returns a sorted array of `UFunction` names declared on the object's class and
its super chain.

```lua
for _, name in ipairs(Mod.debug.functions(drink)) do
    Mod.log.info("function: %s", name)
end
```

## Native globals

The module is a thin wrapper around three runtime globals, in case a script
needs them directly:

```lua
DumpReflection(outDir, filter)          -- filter is optional; summary table or nil, err
InspectObject(object, depth)            -- depth is optional; string or nil, err
GetObjectFunctions(object)             -- array of names
```

## Low-level investigation recipes

Use the dump to discover names before writing a hook. Keep filters narrow, run
from a timer or key bind, and record the game version with any result. The
reflection dump is marked **experimental** in the API table of the modding guide; a successful Lua call alone does not establish that a
game-specific path or hook point works.

```lua
-- Find the class and callable names of a live object before choosing a hook.
local obj = Mod.find("BCS_DrinkDataAsset")
if obj then
    local className = Mod.debug.classOf(obj)
    Mod.log.info("class: %s", tostring(className))
    for _, name in ipairs(Mod.debug.functions(obj)) do
        Mod.log.info("function: %s", name)
    end
    Mod.log.info("%s", Mod.debug.inspect(obj, 2))
end
```

For `Mod.hook`, use a path and signature confirmed by the dump or a live probe;
check every hook result and retain its handle for cleanup. Hook callback argument
and return shapes are engine-specific, so do not copy a guessed signature into a
release mod. See [hooks](hooks.md) for the tested wrapper contract.

For reference replacement, first identify and retain both UObject references,
then call `ReplaceReferences(oldObject, newObject, opts)` and retain its returned
change set. Restore that exact set with `RestoreReferences(changeSet)` during
cleanup. The native operation and its game-specific results still require an
in-game probe; do not use it to mutate save or progression objects.

## Event logger (`Mod.debug.eventLog`)

Opt-in bounded ring-buffer logger for `Mod.game` and `Mod.events` emissions plus
loader lifecycle events. Disabled by default with zero overhead when off, and
never retains raw `UObject` / `userdata` references.

- `Mod.debug.eventLog.enable(opts?)` — enable logging (`maxEntries`, `mirror`, `filter`, `clearFilter`)
- `Mod.debug.eventLog.disable()` — disable logging
- `Mod.debug.eventLog.isEnabled()` — returns whether logging is active
- `Mod.debug.eventLog.entries(limit?)` — return recent `{ seq, time, source, event, summary }` entries
- `Mod.debug.eventLog.clear()` — clear buffered entries and return the cleared count
- `Mod.debug.eventLog.record(source, event, ...)` — record a custom event when enabled
- `Mod.debug.eventLog.stats()` — return `{ enabled, count, dropped, maxEntries, seq }`
- `Mod.debug.eventLog.onEvent(fn)` — subscribe to live entries (auto-cleaned on mod unload/reload)

## Isolated scenario controls (`Mod.debug.scenario`) & `Ctrl+R` hot reload

Developer controls for running isolated test scenarios and triggering safe
`Ctrl+R` Lua/data hot reloads (active when `"debug": true` is set in
`config/state.json`):

- `Mod.debug.scenario.begin(name, opts?)` — start an isolated scenario
- `Mod.debug.scenario.finish()` — drain scenario cleanups in reverse order and return a summary
- `Mod.debug.scenario.status()` — return `{ active, name, durationMs, cleanups }`
- `Mod.debug.scenario.defer(label, fn)` — register a scenario-scoped cleanup callback
- `Mod.debug.scenario.reload()` — validate on disk, run reverse-order cleanup on `ready`-stage mods, and reload; rejects syntax/manifest/dependency errors without tearing down running mods, and flags irreversible changes (pak edits, `early`-stage edits, failed cleanups) as requiring a restart. The title-screen Mods panel **Reload** action uses the same validation/reload path without needing `"debug": true`; its result includes `status`, `reason`, `errors`, affected `mods` and any cleanup-only `failed` ids. A rejected reload keeps working mods running, and a cleanup failure reloads the other mods while marking only the failed ids as restart-required. If a mod's Lua entry throws during activation, its partial handlers, export, title callback and newly registered cleanups are rolled back synchronously; the reload reports `status = "activation_failed"`, `ok = false`, only healthy activated mods in `mods`, and deterministic activation/dependency entries in `errors` (with no failed activations in `failed`). Rollback cleanup failures take `cleanup_failed`/`restartRequired = true` precedence and include both diagnostics. The panel shows the failed ids/errors and healthy reloaded peers; stale event/export/import handles from retired or failed activations remain inert.
- `Mod.debug.scenario.resetState()` — clear scenario, lifecycle detector, and event log state
- `Mod.debug.scenario.run(name, fn, opts?)` — run `fn` inside `begin`/`finish` and return `ok, result, summary`

## Profiling dashboard (`Mod.debug.profiler`)

Opt-in per-mod callback profiler that times hooks, timers, key handlers, and object listeners across
all mods. Disabled by default (a single boolean check per callback when off).

- `Mod.debug.profiler.enable()` / `Mod.debug.profiler.disable()` / `Mod.debug.profiler.isEnabled()` — toggle timing
- `Mod.debug.profiler.reset()` — clear recorded samples
- `Mod.debug.profiler.snapshot(modId?)` — structured per-mod timing snapshot sorted by `totalMs`
- `Mod.debug.profiler.dashboard(opts?)` — fixed-width text table (`{ top?, mod? }`)
- `Mod.debug.profiler.measure(label, fn, ...)` — time a custom block under this mod
- `Mod.debug.profiler.write(name?)` — write `<name>.txt` and `<name>.json` into the loader dump folder
- `Mod.debug.profiler.show(opts?)` / `Mod.debug.profiler.hide()` — open or close an on-screen `Mod.ui.panel` dashboard

## Live object inspector (`Mod.debug.inspector`)

Structured search, snapshotting, diffing, live property watching, and an optional on-screen panel
built on `Mod.debug.inspect` and `Mod.debug.functions`:

- `Mod.debug.inspector.find(query, opts?)` — find live UObjects by class name or `/...` path (excludes `Default__*` CDOs unless `includeCDO = true`)
- `Mod.debug.inspector.snapshot(obj, opts?)` — structured `{ valid, name, fullName, class, properties, functions, raw }`
- `Mod.debug.inspector.diff(before, after)` — compare two snapshots or tables into `{ changed, added, removed }`
- `Mod.debug.inspector.readPath(obj, propPath)` — safely traverse dotted property paths
- `Mod.debug.inspector.watch(target, propPaths, opts)` — poll watched properties on a timer and fire `opts.onChange(changes, values)` (auto-cleaned on mod disable)
- `Mod.debug.inspector.show(targetOrQuery, opts?)` / `Mod.debug.inspector.hide()` — open or close an on-screen `Mod.ui.panel` inspector

## Conflict summary (`Mod.debug.conflicts`)

- `Mod.debug.conflicts()` — shortcut returning the readable multi-line conflict report from `Mod.loader.conflictText()`
