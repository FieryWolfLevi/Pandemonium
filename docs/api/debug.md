# Reflection dump and inspector (`Mod.debug`)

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
