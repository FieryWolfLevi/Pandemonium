# Native references (`FindReferencers`, `ReplaceReferences`, `ImportTexture`)

These globals work on live Unreal objects. They are the native half of
`Mod.assets.replace`: `ImportTexture` turns an image file into a `UTexture2D`,
and `ReplaceReferences` repoints every live property that used the old object.
All calls run on the game thread and fail soft (`nil, err`), never throwing into
your mod.

> **Status: partly tested.** PNG import, replacement and restore worked on a drink icon in the game. The
> reflection walk is unit-tested, but the full set of live assets it finds has not been inspected. Use `FindReferencers` (and `ReplaceReferences` with
> `dryRun = true`) first and check the returned matches.

## `ImportTexture(path)`

```lua
local texture, err = ImportTexture(Mod.dir .. "art/icon.png")
if not texture then Mod.log.warn("import failed: %s", err) end
```

`path` is absolute, or relative to the game's working directory
`PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/` (not the game root). A relative
`"Mods/MyMod/art/icon.png"` is resolved under `Binaries/Win64/` and fails with
`Path not found`; use `Mod.dir .. "art/icon.png"` or an absolute path instead.
PNG, JPG/JPEG, BMP and TGA are accepted. The result is a `UTexture2D` kept in the
root set (`RF_MarkAsRootSet`), so the garbage collector does not free it while
Lua still holds the object.

The engine call is
`/Script/Engine.KismetRenderingLibrary:ImportFileAsTexture2D(WorldContext, Filename)`
on the library CDO, using the first live `PlayerController`, `GameInstance` or
`World` as the world context. An imported texture has no asset package; treat it
as a transient object.

## `FindReferencers(obj, max)`

Returns an array of every live property that points at `obj`:

```lua
local drink = Mod.findByName("DA_Mojito", "BCS_DrinkDataAsset")
for _, hit in ipairs(FindReferencers(drink.Icon, 50)) do
    Mod.log.info("%s -> %s", hit.object:GetFullName(), hit.property)
end
```

Each entry is `{ object = UObject, property = "Path.To.Prop" }`:

* `property` is a dotted path; `[n]` marks an array or static-array element,
  `[#n]` marks a `TMap` value (its sparse slot index).
* `max` caps the result count; `0` or `nil` uses the loader default (10,000).
* The object itself is not returned, class defaults/archetypes are skipped, and
  `TSet` elements are never reported (rewriting one would corrupt its hash).

## `ReplaceReferences(old, new, opts)`

Rewrites every live property that points at `old` so it points at `new`:

```lua
local oldTexture = LoadAsset("/Game/Bacchus/Art/UI/Drink/T_Drink_Mojito.T_Drink_Mojito")
local newTexture = ImportTexture(Mod.dir .. "art/mojito.png")
local count, changes = ReplaceReferences(oldTexture, newTexture, {
    classFilter = "BCS_DrinkDataAsset",  -- string or array of class names
    record = true,                      -- keep a rollback list
})
if not count then
    Mod.log.warn("replace failed")
elseif count == 0 then
    Mod.log.warn("no live property referenced the old texture")
end
```

`opts` is optional; all fields are optional:

| Field | Meaning |
|---|---|
| `classFilter` | class name or list of class names to scan; super classes match. Omitted = every live class |
| `dryRun` | report matches without writing anything |
| `max` | cap the number of matches (default 10,000) |
| `includeDefaults` | also scan class default objects and archetypes (default `false`) |
| `record` | return a rollback list as the second result (default `false`) |

The walk covers object, class and weak-object properties directly on instances,
and recurses into nested structs, `TArray` elements and `TMap` values. `TMap`
keys and `TSet` elements are left alone, as are `old` and `new` themselves.
Objects that are already being destroyed or collected are skipped.

On success the first result is the number of properties that matched. With
`record = true` the second result is an array of
`{ object = UObject, property = "Path.To.Prop", old = UObject }` entries; it also
carries `count` and `truncated` fields. `truncated` is `true` when `max` stopped
the walk early.

## `RestoreReferences(changes)`

```lua
local restored = RestoreReferences(changes)
```

Writes each recorded `old` object back. Entries whose object or property has
since disappeared are skipped. Returns the number actually restored.

`ReplaceReferences` is useful after a UI object has already read its texture:
the walk changes the *source* data assets, so widgets created later pick up the
new texture. To refresh a widget that is already on screen, reload/recreate it
(for example by changing screens) or also assign the texture to the widget's
`Image` property directly.

## Why a replacement can miss

* A widget may have copied the texture pointer into a non-reflected native
  member (not a `UPROPERTY`); the walk cannot see those.
* `old` may not be loaded. Use `LoadAsset(path)` first so a real object exists.
* A CDO or archetype may be the only referencer; pass
  `includeDefaults = true` if that is intentional.
* A `TMap` key or `TSet` entry may hold the reference; those are intentionally
  skipped.
* `max` (or the 10,000 default) may truncate a very common texture. Check the
  `truncated` field and raise `max`.

## Probe snippets

Check that the native object array and the reflection walk agree on a real
texture before replacing anything:

```lua
-- run from a Mod.timer.after(...) / key bind on the game thread
local drink = Mod.findByName("DA_Mojito", "BCS_DrinkDataAsset")
if not drink then Mod.log.warn("drink not found") return end
local icon = drink.Icon
Mod.log.info("icon: %s", icon and icon:GetFullName() or "nil")
local hits = FindReferencers(icon, 100)
Mod.log.info("referencers: %d", #hits)
for i, hit in ipairs(hits) do
    Mod.log.info("  [%d] %s . %s", i, hit.object:GetFullName(), hit.property)
end
```

If `referencers` is 0, the drink icon is not a direct hard reference (it may be
a soft object property or copied into a widget). Check the log and the property
kind with `Mod.debug.inspect(drink, 1)`.

Confirm the import itself works:

```lua
Mod.timer.after(3000, function()
    local texture, err = ImportTexture(Mod.dir .. "art/icon.png")
    Mod.log.info("ImportTexture: %s (%s)", texture and texture:GetFullName() or "nil", tostring(err))
end)
```

Confirm the rewrite is visible in the UI:

```lua
Mod.timer.after(5000, function()
    local old = LoadAsset("/Game/Bacchus/Art/UI/Drink/T_Drink_Mojito.T_Drink_Mojito")
    local new = ImportTexture(Mod.dir .. "art/mojito.png")
    local count, changes = ReplaceReferences(old, new, {record = true})
    Mod.log.info("replaced %s property/properties", tostring(count))
    -- open the drink menu / inspect the drink card: the new image should appear.
    -- RestoreReferences(changes) puts the original texture back.
end)
```
Asset replacement targets can also use project-relative exported paths. See the
[asset export guide](../ASSET_EXPORT.md) and [assets reference](assets.md); the native reference functions
described here still operate on live objects and reflected references.
