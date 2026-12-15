# Safe reflection and hooking (`Mod.safe`)

`Mod.safe` wraps low-level UObject lookup, weak references, hooks, and property patching with:

- **B2-aligned lifetime validation:** Every handle validates `IsValid()` and captured class identity before touching an object, rejecting stale or freed references with structured diagnostics instead of crashing.
- **Diagnostics:** Failures return `nil, err` (or `false, err`) with context, and `Mod.safe.hook` / `weakRef` / `patchProperty` expose `.stats()` or `:info()` for inspection.
- **A5 teardown:** Hooks, weak references, and property patches register cleanup actions so disabling or reloading a mod restores patched properties, unhooks callbacks, and releases references in reverse order.
- **D5 scheduling:** `Mod.safe` does not add its own scheduler. To defer work from a hook onto the game thread, use [ownership-aware scheduling](helpers.md#ownership-aware-scheduling) (`Mod.gameThread`, `Mod.delay`, `Mod.nextTick`).

See also: [low-level Lua and reflection guide](../LOW_LEVEL_MODDING.md), [raw hooks](hooks.md), [native references](references.md).

## `Mod.safe.find(target, opts?)`

Looks up a live `UObject` by class name (via `Mod.find`) or by object name/path (via `Mod.findByName` when `opts.byName`, `opts.className`, or `/`, `:`, `.` is present) and verifies `IsValid()`.

```lua
local controller, err = Mod.safe.find("PlayerController")
if not controller then
    Mod.log.warn("lookup failed: %s", tostring(err))
    return
end
```

Options (`opts`):

| Field | Type | Meaning |
|---|---|---|
| `className` | `string?` | Restrict name lookup to instances of this class |
| `byName` | `boolean?` | Force `Mod.findByName` even without path separators |
| `weak` | `boolean?` | Return a `Mod.safe.weakRef` handle instead of a raw `UObject` |
| `label` | `string?` | Diagnostic label when `weak = true` |
| `warn` | `boolean?` | Log a warning when no valid live object is found |

## `Mod.safe.weakRef(obj, labelOrOpts?)`

Wraps a live `UObject` in a lifetime-checked reference handle. Rejects `nil`, primitives, or invalid/stale objects immediately with `nil, err`.

```lua
local ref, err = Mod.safe.weakRef(controller, "player-controller")
if not ref then
    Mod.log.warn("weakRef rejected: %s", tostring(err))
    return
end

local ok, val = ref:read("bShowMouseCursor")
if ok ~= nil then
    Mod.log.info("cursor visible: %s", tostring(ok))
end
```

Methods on a `SafeWeakRef`:

| Method | Behaviour |
|---|---|
| `ref:isValid()` | Returns `true` only while the mod is enabled, not released, `IsValid()` passes, and class identity matches |
| `ref:get()` | Returns the `UObject`, or `nil, err` if stale or released |
| `ref:with(fn)` | Validates `ref:get()`, then calls `pcall(fn, obj)` and returns `ok, resOrErr` |
| `ref:read(propPath)` | Validates `ref:get()`, then reads a dotted property path via `Mod.reflect.get` |
| `ref:write(propPath, value)` | Validates `ref:get()`, then writes a dotted property path via `Mod.reflect.set` |
| `ref:info()` | Returns `{ valid, label, fullName, className, released, lastError }` |
| `ref:release()` | Releases the held reference (idempotent; also runs on A5 mod teardown) |

## `Mod.safe.hook(path, preOrOpts, post?)`

Registers a hook via `Mod.hook`, validating `self` with `IsValid()` before invoking `pre`, `post`, or `block` callbacks, isolating errors, and tracking diagnostics.

```lua
local hook, err = Mod.safe.hook("/Script/ExampleModule.ExampleActor:OnPing", {
    pre = function(self, param, ctx)
        -- `self` is guaranteed valid here (unless `allowInvalidSelf = true`).
        -- For deferred work, use Mod.nextTick / Mod.gameThread (D5).
        Mod.nextTick(function()
            if Mod.isValid(self) then
                Mod.log.debug("deferred tick for %s", self:GetFullName())
            end
        end)
    end,
})
if not hook then
    Mod.log.warn("safe hook failed: %s", tostring(err))
else
    Mod.log.info("hook active=%s calls=%d", tostring(hook.isActive()), hook.stats().calls)
end
```

Additional options in `preOrOpts`:

- `allowInvalidSelf` (`boolean?`): skip the `IsValid(self)` guard (default `false`).
- `handle.stats()` returns `{ path, active, calls, errors, skippedInvalidSelf, lastError }`.
- `handle.unhook()` removes the hook (also runs automatically on A5 mod teardown).

## `Mod.safe.patchProperty(target, propPath, value, opts?)`

Safely patches a reflected property on a live `UObject` (or `SafeWeakRef`, or `Mod.safe.find` target string), verifies the write, and registers A5 teardown to restore the previous value. Layered patches from multiple mods on the same `(object, property)` slot unwind in reverse order.

```lua
local patch, err = Mod.safe.patchProperty("PlayerController", "bShowMouseCursor", true)
if not patch then
    Mod.log.warn("patch rejected: %s", tostring(err))
    return
end

-- Later, or automatically on mod disable:
patch:restore()
```

Options (`opts`):

| Field | Type | Meaning |
|---|---|---|
| `className` | `string?` | Class filter when `target` is a lookup string |
| `byName` | `boolean?` | Force `Mod.findByName` when `target` is a lookup string |
| `verify` | `boolean?` | Read back the property after writing (default `true`) |
| `allowNilOriginal` | `boolean?` | Allow patching even if reading the original value returns `nil` (default `false`) |
| `strictRestore` | `boolean?` | Treat a stale/destroyed target during restore as a cleanup error (default `false`: logs a warning and succeeds) |

Handle methods: `patch:restore()`, `patch:isActive()`, `patch:info()`.
