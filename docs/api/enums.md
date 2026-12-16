# Enums

> **Known issue in loader 1.3.1:** `Mod.enum` and `GetEnum` can stall or crash the game,
> including at the title screen. Avoid live lookups on that release. The examples below
> describe the intended interface.

Unreal enums are reflected as `UEnum` objects. PandemoniumAPI can read their
entries by name, so mods can write readable constants instead of magic numbers:

```lua
local mode = Mod.enum("EBCS_SearchModeInteractPointID")
local wallMirror = mode.WallMirror         -- 3
local wallMirrorName = mode[3]             -- "WallMirror"

local name = Mod.enum.name("EBCS_SearchModeInteractPointID", 3)      -- "WallMirror"
local value = Mod.enum.value("EBCS_SearchModeInteractPointID", "WallMirror") -- 3
```

The same data is available as the global `GetEnum`, which is what `Mod.enum`
wraps:

```lua
local modes = GetEnum("EBCS_SearchModeInteractPointID")
print(modes.WallMirror)   -- 3
print(modes[3])           -- "WallMirror"
```

## `Mod.enum(enumName)`

Returns a table with both lookup directions:

* `table[entryName] = value` (string keys);
* `table[value] = entryName` (integer keys).

`_MAX` and any explicit entries are included. If the enum is unknown the call
returns `nil, err` instead of throwing, so a mod can probe an enum added by a
future game patch:

```lua
local modes, err = Mod.enum("EBCS_AddedLater")
if not modes then
    Mod.log.warn("enum unavailable: %s", err)
end
```

`enumName` accepts the short name (`"EBCS_SearchModeInteractPointID"`) or a full
object path (`"/Script/Bacchus.EBCS_SearchModeInteractPointID"`).

## `Mod.enum.name(enumName, value)`

Returns the entry name for a numeric value, or `nil, err` when the enum does not
exist or has no such value. Useful for logging:

```lua
local function modeName(v)
    return (Mod.enum.name("EBCS_SearchModeInteractPointID", v)) or tostring(v)
end
```

## `Mod.enum.value(enumName, entryName)`

Returns the numeric value for an entry name, or `nil, err`.

## `Mod.enum.entries(enumName)`

Returns the same table as `Mod.enum(enumName)`. Results are cached: enum data is
static for the lifetime of the process.

## Enum properties stay numeric

Reading or writing an `EnumProperty` (and a `ByteProperty` used as an enum)
continues to use plain numbers. This keeps existing scripts working:

```lua
local state = FindFirstOf("BCS_MainGameSubsystem")
-- existing code: numbers in, numbers out
state.Mode = Mod.enum.value("EBCS_SearchModeInteractPointID", "WallMirror")
print(state.Mode)  -- 3
```

## Notes

* The table includes generated `_MAX` entries; reverse lookup of a value with
  duplicate names returns the last entry Unreal reports.
* `GetEnum` and `Mod.enum` are read-only. Changing an enum entry in memory is not
  supported.
