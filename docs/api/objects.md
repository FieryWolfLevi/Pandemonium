# Object lookup and reflection

`Mod.findWhenReady(path, fn, opts)` checks a full object path until it finds a valid object or reaches its bound. It defaults to 60 lookups, 250 ms apart. The returned handle exposes `:cancel()`, `:isActive()`, and the number of lookups in `attempts`. The timer is owned by the mod and stops when the mod is disabled.

```lua
local ready = Mod.findWhenReady("/Game/Bacchus/Blueprints/BP_GameInstance.BP_GameInstance_C", function(obj)
    Mod.log.info("game instance is ready")
end, { attempts = 40, interval = 250 })
-- ready:cancel() -- optional
```

`Mod.reflect.get(obj, "A.B.C")` safely reads a dotted property path and returns `value` or `nil, error`. `Mod.reflect.set(obj, "A.B.C", value)` safely writes the final property and returns `true` or `false, error`. These helpers protect Lua from missing fields and reflected access errors; they do not validate Unreal property types or make arbitrary writes safe. Use only properties you have verified, and keep UObject access on the game thread.

```lua
local amount, err = Mod.reflect.get(obj, "Alcohol.CurrentValue")
if amount ~= nil then
    local ok, setErr = Mod.reflect.set(obj, "Alcohol.CurrentValue", amount + 1)
end
```
