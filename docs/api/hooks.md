# Hooks, object listeners and key binds

This page documents the hook context (`ctx`), the options form of `Mod.hook`, and true removal of
hooks, object listeners and key binds. The `Mod.*` tables are available in every mod; see
`docs/MODDING.md` for the rest of the API.

## `Mod.hook(path, pre, post)`

```lua
local handle = Mod.hook("/Script/BCS.BCS_MainGameSubsystem:SetupDrinkDeck",
    function(self, lineup)
        -- pre: runs before the game function
    end,
    function(self, lineup)
        -- post: runs after it (also when a pre callback skipped it)
    end)
```

`pre` and `post` are optional, but at least one must be given. Both receive the object the function
was called on as `self` and every parameter as a `RemoteUnrealParam`-style userdata
(`param:get()` / `param:set(value)`).

The runtime appends one extra **last** argument, `ctx`. Existing two-argument callbacks keep
working unchanged because Lua ignores arguments a function does not declare.

### `ctx`

| Call | |
|---|---|
| `ctx:skip()` | Do not run the original function. Post callbacks still run and see the current parameters. Only meaningful in a pre callback |
| `ctx:setReturn(value)` | Write the function's return value. In a pre callback this also skips the original so the value is not overwritten |
| `ctx:getReturn()` | Current return value. A post callback sees what the original wrote; `nil` when the function has no return value |
| `ctx:isPre()` / `ctx:isPost()` | Which phase this callback runs in |

```lua
Mod.hook("/Script/BCS.BCS_MainGameSubsystem:GetSomething", function(self, ctx)
    ctx:setReturn(42)          -- the game never runs; callers get 42
end)

Mod.hook("/Script/BCS.BCS_MainGameSubsystem:GetSomething", nil,
    function(self, ctx)
        local original = ctx:getReturn()
        if original < 0 then ctx:setReturn(0) end
    end)
```

Errors in a callback are caught and logged once per callback (up to five messages); they never
reach the game. A mod that is disabled stops receiving callbacks immediately.

## Options form

```lua
Mod.hook(path, {
    pre   = function(self, param, ctx) end,       -- optional
    post  = function(self, param, ctx) end,       -- optional
    block = true,                                 -- skip the original function
})
```

`block` can be:

* `true` – always skip the original (the post callbacks still run).
* a function with the same arguments as a pre callback – skip when it returns a truthy value.
* `false`/`nil` – no blocking.

```lua
-- Block a call only for one specific drink id.
Mod.hook("/Script/BCS.BCS_MainGameSubsystem:PlayDrinkToBoard", {
    block = function(self, drinkId, ctx)
        return drinkId:get() == 1001
    end,
})
```

## Removal

`Mod.hook` returns a handle:

```lua
local handle = Mod.hook(path, function(self, params, ctx) end, function(self, params, ctx) end)
-- handle.path is the path that was registered
-- handle.id is the first native registration id (may be nil on old runtimes)
-- handle.ids contains the distinct native registration ids
-- handle:isActive() is false after unhook()
-- handle:unhook() removes the hook (returns true the first time)
```

When the runtime provides `UnregisterHook` (current loader), `unhook()` frees the native dispatch
entry; no callback of that registration runs again. Disabling a mod in the Mods menu unhooks every
hook and object listener it registered, so re-enabling does not stack duplicate callbacks.

`RegisterHook` can return one native registration id for the whole hook, or `0` for an absent
callback (for example a pre-only hook may return `id, 0` and a post-only hook `0, id`). `handle.ids`
contains each distinct non-zero id once, and `unhook()` unregisters each id once. A native
`UnregisterHook`/`UnregisterNotify` result of `false` means the id is already absent and counts as
removed. Only a thrown unregistration error is a failure: `unhook()` reports it and keeps the handle
active so a later `unhook()` or disable cleanup can retry the same ownership.

### Pre/post callbacks and the breaker

A `Mod.hook` registration with both `pre` and `post` is one handle and one ownership unit, but its
two callbacks have independent consecutive-error counters (and independent success resets). If either
callback reaches three consecutive unhandled errors, the whole hook registration is quarantined: both
callbacks stop running and the handle's native id is unregistered. If native unregistration throws
during quarantine, the callbacks stay suspended/inert and the registration remains owned for cleanup
retry. Other hook registrations and other mods are not affected.

`Mod.onObject(classPath, fn)` returns a handle with the same `unhook()`/`isActive()` methods; its
`unhook()` calls `UnregisterNotify`.

## Copy and adapt recipes

Find the exact function path and parameter signature in a dump or a tested game trace before
registering a hook. Registration failures now log the mod id and requested path; the path should
include the function name and signature expected by `RegisterHook`.

```lua
local handle, err = Mod.hook("/Script/YourModule.YourClass:YourFunction", {
    pre = function(self, params, ctx)
        -- Inspect only values confirmed for this function.
    end,
})
if not handle then Mod.log.warn("hook unavailable: " .. tostring(err)) end
```

For object replacement, use `ReplaceReferences` only after locating and checking both valid objects.
The options and return values depend on the native runtime; see [native references](references.md)
for the supported call and its limits.

```lua
local old = Mod.findByName("/Game/Path/OldAsset.OldAsset")
local replacement = Mod.findByName("/Game/Mods/MyMod/NewAsset.NewAsset")
if Mod.isValid(old) and Mod.isValid(replacement) then
    local changed, details = ReplaceReferences(old, replacement, { record = true })
    Mod.log.info("updated %s references", tostring(changed))
end
```

## Key binds

`Mod.keys.bind(...)` returns a handle with `signature` and `unbind()`. On the current runtime
`unbind()` calls `UnregisterKeyBind`, removes the bind from dispatch and frees the combination in
the cross-mod conflict check. `handle:isActive()` reports whether the bind is still live.

```lua
local bind = Mod.keys.bind("F6", function() end, { ctrl = true })
-- bind.signature is "CTRL+F6"
bind:unbind()
```

## Classes that are not loaded yet (pending registrations)

`RegisterHook("Class:Function")` and `NotifyOnNewObject(class)` no longer fail when the class has
not been loaded yet (a Blueprint class that only appears in a later level, a subsystem created
after the title screen). The registration is kept **pending**: the runtime retries it a few times
a second against its incremental class/path indexes and installs it automatically as soon as the
class appears. One line is written to the loader log per installed registration
(`pending hook installed: ...`); there is no per-call warning. The call returns normally, with a
handle that `unhook()`/`UnregisterHook`/`UnregisterNotify` accept both before and after the install.

* A class name or path that never exists stays pending for the whole session and costs a hash
  probe per retry, never an object-array scan. A missing *function* on a class that does exist is
  still an immediate error.
* Class and path lookups use the incremental indexes plus a negative cache that is dropped when
  the object array grows, so a miss costs well under a millisecond. Probing a list of candidate
  names at boot is therefore cheap; prefer registering all candidates over scanning for them.
* A bare class name (`BP_Thing_C:Function`) is accepted in addition to the full object path.

## Compatibility notes

* The `ctx` argument and true removal are provided by the native runtime. On an older runtime
  `ctx` is absent; guard optional use with `if ctx then ... end`. `unhook()`/`unbind()` still
  silence the callback.
* `pre` callbacks run in registration order. A later pre callback still runs after an earlier one
  called `ctx:skip()`; it can inspect or change the parameters.
* `ctx:setReturn` in a post callback replaces the value the caller receives.
* Hooks are process-global: two mods can hook the same function; each handle removes only its own
  registration.
