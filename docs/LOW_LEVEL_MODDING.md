# Low-level Lua and reflection guide

Use the higher-level `Mod.*` APIs when they cover the job. When you need low-level reflection or hooks, prefer `Mod.safe` (`Mod.safe.find`, `Mod.safe.weakRef`, `Mod.safe.hook`, `Mod.safe.patchProperty`) for lifetime validation, diagnostics, and automatic teardown. Raw `Mod.hook` and reflected property edits depend on engine names and live object state, so treat them as a last resort. The examples below use synthetic paths and values. Replace them only with names confirmed in your own supported game build.

## Find names before using them

The loader provides live inspection tools. Run costly dumps from a timer or key bind, not every frame:

```lua
Mod.timer.after(5000, function()
    local summary, err = Mod.debug.dump("/Script/Bacchus")
    if not summary then
        Mod.log.warn("reflection dump failed: %s", tostring(err))
        return
    end
    Mod.log.info("dumped %d packages; map at %s", summary.packages, summary.usmap)
end)
```

The dump writes reflected classes, structs, enums and function/property schemas under
`PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/dump/`, plus an uncompressed `.usmap` for offline asset tools. It describes reflected
schemas; it does not prove a function is called in the situation you intend or that a property is safe to
change. Inspect an already-found object and list its reflected functions:

## Local reflection workflow and editor SDK

From the folder containing `modders-tools/`, the unified tooling can turn your local dump into a versioned snapshot, inspect
the `.usmap`, index symbols, compare builds, and generate LuaLS annotations. Keep all extracted data,
indexes, and generated SDK files outside your source checkout. Skip the `diff` command until you have two builds.

```sh
python3 modders-tools/cli.py snapshot --input /path/to/dump --out ../local-reflection --version local
python3 modders-tools/cli.py usmap validate ../local-reflection/snapshot.usmap
python3 modders-tools/cli.py index build --snapshot ../local-reflection --db ../local-reflection/discovery.sqlite
python3 modders-tools/cli.py index query --db ../local-reflection/discovery.sqlite --query BCS_Board
python3 modders-tools/cli.py diff ../previous-reflection ../local-reflection --fail-on-breaking
python3 modders-tools/cli.py sdk --input ../local-reflection/snapshot.json --out ../local-sdk --filter /Script/Bacchus
```

`snapshot` also accepts `--compress-json` to write `snapshot.json.gz`. Use the same `sdk --input` option
with the compressed file or the SQLite index. The optional `--filter` selects packages by case-insensitive
substring, such as `/Script/Bacchus` or `/Game/Bacchus`. The generator emits package-grouped EmmyLua
annotations for reflected classes, structs, properties, functions, and enums. Add the generated directory
to the existing `workspace.library` list in your project's `.luarc.json`; `api/types` remains the maintained runtime
API stub directory. The checked-in configuration includes the conventional sibling path `../local-sdk`.
See [asset export instructions](ASSET_EXPORT.md) for asset extraction and conversion, and the locale
workflow in the [modding guide](MODDING.md) for translations and voice catalogs.

```lua
local obj = Mod.find("SyntheticExampleObject")
if not obj or not Mod.isValid(obj) then
    Mod.log.info("synthetic object is not loaded")
    return
end
Mod.log.info("%s", Mod.debug.inspect(obj, 2))
for _, name in ipairs(Mod.debug.functions(obj)) do
    Mod.log.debug("reflected function: %s", name)
end
```

`Mod.find` uses a class name and may return no live instance. `Mod.findByName` can locate an object by
short name among instances of a class, or by full object path without a class. `Mod.debug.inspect` and
`Mod.debug.functions` return diagnostic information; do not infer a callable signature solely from a
function name. Check parameters in the dump and, where needed, inspect the runtime hook parameter behavior
with a reversible, read-only log probe.

## Raw hook recipe

Use the fully qualified reflected function path, commonly
`/Script/Module.Class:Function`. The following path is intentionally fictitious:

```lua
local hook, err = Mod.hook(
    "/Script/ExampleModule.ExampleSubsystem:OnSyntheticSignal",
    function(self, param, ctx)
        if not Mod.isValid(self) then return end
        local ok, value = pcall(function() return param:get() end)
        if ok then Mod.log.debug("signal parameter: %s", tostring(value)) end
    end)

if not hook then
    Mod.log.warn("hook registration failed: %s", tostring(err))
end
```

Hook parameters are `RemoteUnrealParam`-style values: read with `:get()` and write with `:set(value)`.
The loader appends the hook context as the final callback argument. In a pre callback, `ctx:skip()` skips
the original function; `ctx:setReturn(value)` also skips it and supplies a return value. In a post callback,
`ctx:getReturn()` reads the current return and `ctx:setReturn(value)` changes what the caller receives.
Use only a context operation appropriate to that phase. `Mod.hook` catches callback errors and returns a
handle (or `nil, err`) for registration. Call `hook.unhook()` when your feature no longer needs it; the
loader also cleans up registrations when a mod is disabled.

Do not call engine object APIs from arbitrary callbacks or worker contexts. Schedule object work using
the ownership-aware helpers (`Mod.gameThread`, `Mod.delay`, `Mod.nextTick` — see [scheduling](api/helpers.md#ownership-aware-scheduling))
so queued callbacks cancel automatically on mod disable/reload or battle end. Avoid re-entering the hooked function from its own callback. Some
native hook paths queue recursive dispatch; a deferred `skip` or return change may no longer affect the
original invocation. Never hook `PlayerController:ClientRestart` in this game. Do not retain temporary
parameter wrappers beyond the callback.

## Startup and scheduling

The native loader reads shared Lua sources from its own `Scripts/core`, `Scripts/api` and `Scripts/ui` directories on the bootstrap worker. During startup, `require` checks `package.preload` first and can then use these in-memory sources. Missing or skipped sources fall back to normal Lua lookup. The temporary searcher is removed when the loader entry script returns.

Lua compilation, mod entry scripts, timers, key callbacks and Unreal object access still run on the game thread. Keep expensive work out of title-screen callbacks. Break long loops into bounded steps and schedule the next step on a later frame. A single slow engine call can still block a frame.

To investigate a slow launch, compare the worker read time in the loader log with the separate `startup:` lines for configuration, scanning, pak sync, mod loading and UI setup. The first mod can pay for shared module initialization. Individual mod timings are included in the load total and only logged at 10 ms or above.

## Reflected reference replacement

For object references, use `FindReferencers` and `ReplaceReferences` only after identifying the exact live
objects. Start with a dry run and a narrow class filter. This example has no game asset names:

```lua
Mod.timer.after(3000, function()
    local old = LoadAsset("/Game/Mods/SampleLantern/T_SampleOriginal")
    local new = ImportTexture(Mod.dir .. "art/lantern_replacement.png")
    if not old or not new or not Mod.isValid(old) or not Mod.isValid(new) then
        Mod.log.warn("synthetic texture objects are unavailable")
        return
    end

    local preview, previewErr = ReplaceReferences(old, new, {
        dryRun = true,
        classFilter = "ExampleHolder",
        max = 100,
    })
    if not preview then
        Mod.log.warn("reference preview failed: %s", tostring(previewErr))
        return
    end
    Mod.log.info("dry run found %d candidate reference(s)", preview)
    -- Review the preview and make a deliberate follow-up before any write.
end)
```

`ReplaceReferences` walks reflected object/class/weak-object fields, nested structs, arrays and map
values. It skips sets and map keys. A match can still be wrong for your purpose, and non-reflected native
members are invisible. `classFilter`, `max`, and `dryRun` constrain discovery. Only after reviewing
matches should a separate operation use `record = true`; pass the returned change list to
`RestoreReferences(changes)` to restore the prior pointers. A dry run is read-only. Do not automate the
write immediately after the preview or apply broad replacements to unknown live objects.

Prefer `Mod.assets.replace` for supported image/audio/video/text files. It wraps applicable import,
reference recording, restoration and cleanup behavior. `ReplaceReferences` is a low-level live-object
operation; it does not turn a loose mesh or animation file into a cooked Unreal asset.

## Lifetime and failure guards

- Check `Mod.isValid(obj)` before accessing a UObject. Engine lookups can yield invalid wrappers rather
  than `nil`; protect uncertain reflected reads with `pcall` and log the object path and property.
- Keep UObject access on the game thread. Timers and key handlers are convenient entry points; use
  `ExecuteInGameThread` when entering from a callback that may run elsewhere.
- Imported textures are rooted by the native helper. Other temporary objects created by Lua may be
  collected; parent UI objects into a live widget tree and retain references for as long as needed.
- Reflected structs may be copied when read. Editing a nested Lua representation may not update the
  original property; write the complete value back through the appropriate reflected setter and verify
  the resulting property under a controlled probe.
- Hard object references, soft object paths and package names have different loading behavior. A live
  reference walk does not guarantee that soft references or unloaded packages are changed.
- Keep probes observational or reversible. Do not test hooks by changing save data, unlocking content,
  advancing rounds or triggering endings.

## Confirm before relying on behavior

Unit tests with mocked engine objects verify wrapper behavior only. They do not confirm a reflected path,
signature, parameter type, callback timing, object lifetime, or gameplay effect in the running game. Record
the tested game build and exact observed log/UI result for each engine-dependent claim. If a name is absent,
the callback does not fire naturally, or restoration cannot be confirmed, treat that integration as
experimental and do not ship it as a dependable feature.

References: [safe reflection & hooks (`Mod.safe`)](api/safe.md), [hook API](api/hooks.md), [reflection dump API](api/debug.md),
[native reference tools](api/references.md), [runtime asset helpers](api/assets.md), [pak & mesh/montage cooking](PAK_COOKING.md).
