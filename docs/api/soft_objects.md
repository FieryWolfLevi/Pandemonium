# Soft object properties

`SoftObjectProperty` and `SoftClassProperty` store a *path* to an asset instead
of a hard reference, so the asset is not forced into memory. PandemoniumAPI
exposes these properties as a `Pndm.SoftObject` userdata:

```lua
local drink = Mod.findByName("DA_Mojito", "BCS_DrinkDataAsset")
local icon = drink.Icon                    -- Pndm.SoftObject
print(icon:ToString())                      -- "/Game/Textures/Drink/..."
local image = icon:Get()                    -- already-loaded texture or nil
local loaded = icon:Load()                  -- block-loads it (game thread)
```

## Reading

| Expression | Result |
|---|---|
| `obj.SoftProp` | `Pndm.SoftObject` userdata, or `nil` when the property is empty |
| `soft:ToString()` / `tostring(soft)` | asset path such as `"/Game/Dir/Asset.Asset"` |
| `soft:GetPathName()` | same path as `ToString()` |
| `soft:IsNull()` | `true` for an empty reference |
| `soft:Get()` | the object when that asset is already loaded, else `nil` |
| `soft:Load()` | loads the asset through the engine's blocking loader and returns it, or `nil` |

`:Get()` never loads anything. `:Load()` runs on the game thread and should be
called from a game-thread callback (`Mod.timer`, hooks, `ExecuteInGameThread`),
not from `Mod.require`/`main.lua` setup.

A soft property inside a `TArray` reads the same way:

```lua
local soul = Mod.findByName("DA_Soul_001", "BCS_SoulDataAsset")
soul.Icons:ForEach(function(_, icon)
    print(icon:ToString())
end)
```

`TMap` values of soft type are returned as the same userdata (`map:Find(k):get()`).

## Writing

Assign either a path string or a `UObject`; a `UObject` is stored as its own
path:

```lua
drink.Icon = "/Game/Textures/Drink/DA_Icons.DA_Icons"
drink.IconSoft = LoadAsset("/Game/Textures/Drink/DA_Icons.DA_Icons")  -- uses its path
drink.Icon = nil                                                      -- clears it
```

A `Pndm.SoftObject` read from another property can be written back directly.

Accepted path forms:

* `"/Game/Dir/Asset"` – the asset name defaults to the last path segment;
* `"/Game/Dir/Asset.Asset"` – package and object name explicitly;
* `"/Game/Dir/Asset.Asset:SubPath"` – a sub-object path is accepted but only the
  top-level asset is stored (see limitations).

Array and map elements accept the same values:

```lua
local icons = data.Icons
icons[1] = "/Game/Textures/New.New"
icons:Add("/Game/Textures/Other.Other")
```

## Limitations

* The engine's weak-pointer cache and the `SubPathString` are cleared on write;
  writing a path with `:SubPath` stores only the package/asset pair.
* `GetEnum`-style reflection is not involved; a path that does not resolve still
  writes successfully (matching Unreal's own soft-path semantics).
* Soft values inside `TMap` keys are not supported (only values).
