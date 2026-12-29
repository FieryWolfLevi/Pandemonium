# Mod.storage

Versioned, persistent per-mod storage isolated by `saveNamespace`, with schema migration hooks and
automatic cleanup on mod disable or reload.

Unlike `Mod.data` (which writes a single unversioned `data.json` inside the mod folder),
`Mod.storage` stores versioned JSON envelopes under `PandemoniumLoader/config/storage/<saveNamespace>/`
so data survives mod updates and stays isolated across namespaces. Prefer `Mod.storage` when data needs
a version or migration; the two stores are independent and do not share keys. Store-handle methods use
colon calls (`store:get`, `store:set`, `store:save`, `store:close`).

## Quick start

```lua
local store, err = Mod.storage.open({
    name = "progress",
    version = 2,
    defaults = { highScore = 0, unlocked = {} },
    migrations = {
        [2] = function(data, fromVersion)
            data.unlocked = data.unlocked or {}
            if data.bestScore ~= nil then
                data.highScore = data.bestScore
                data.bestScore = nil
            end
        end,
    },
})
if store then
    local score = store:get("highScore", 0)
    store:set("highScore", math.max(score, 1200))
end
```

## API

| Call | |
|---|---|
| `Mod.storage.open(opts?)` | Opens (or creates/migrates) a store. `opts` may be a store name or `{ name?, version?, defaults?, migrations?, migrate?, allowDowngrade?, namespace?, autoSave? }`. Returns `store` or `nil, err` |
| `Mod.storage.namespace()` | Returns the mod's effective `saveNamespace` (`mod.json` `saveNamespace` or `Mod.id`) |
| `Mod.storage.list()` | Returns sorted store names in the mod's namespace |
| `Mod.storage.delete(name?)` | Closes and deletes a store in the mod's namespace |

### Store handle methods

| Method | |
|---|---|
| `store:get(key, default?)` | Reads a key (returns a copy for tables, or `default` if unset) |
| `store:set(key, value)` | Sets a JSON-encodable value (`nil` deletes). Auto-saves unless `autoSave = false` |
| `store:delete(key)` | Removes `key` |
| `store:has(key)` | Returns `true` if `key` is present |
| `store:all()` | Returns a copy of all stored key/value pairs |
| `store:clear()` | Removes all keys |
| `store:save()` / `store:flush()` | Atomically writes the store to disk |
| `store:reload()` | Reloads the store from disk |
| `store:version()` | Returns the active schema version |
| `store:namespace()` | Returns the store's `saveNamespace` |
| `store:path()` | Returns the underlying file path |
| `store:isOpen()` | Returns `true` while open and the mod is enabled |
| `store:close()` | Flushes pending changes and closes the handle |

If a write, flush or close fails, `save`/`flush` return `false, err` (`set`/`delete`/`clear` do so when auto-save is
on); the existing file on disk is preserved and the change stays pending so a later `save()` can retry it while the
handle is open. `close()` reports a pending flush failure the same way.

## `saveNamespace` isolation

In `mod.json`, you may set `"saveNamespace": "my_shared_namespace"` (1–64 safe characters:
letters, digits, `_`, `-`, `.`). When omitted, `saveNamespace` defaults to the mod's `id`.

- Two mods with different namespaces cannot read or overwrite each other's stores.
- Passing `namespace` to `Mod.storage.open` that differs from the mod's effective `saveNamespace`
  fails closed with `nil, err`.

## Schema migrations and downgrade protection

- `migrations[v]` runs sequentially for each version `storedVersion + 1 .. targetVersion`.
- `migrate(data, fromVersion, toVersion)` runs if provided for custom or multi-step migrations.
- If a migration throws or returns `false` / `nil, err`, `Mod.storage.open` fails without
  overwriting the existing file on disk.
- Opening a file with a newer `schemaVersion` than `version` fails closed unless
  `allowDowngrade = true`.

## Automatic cleanup

All open store handles are automatically flushed and closed when the mod is disabled or reloaded.

## Retained handles across reload/disable

If another mod keeps a `Mod.storage` factory, store handle or exported closure from an older generation:

- `Mod.storage.open(...)` and `Mod.storage.delete(...)` on the stale factory return `nil, err` with a reason
  such as `mod '<id>' is not active`. They do not create or migrate files, delete a replacement store, or
  register cleanup entries.
- An open stale handle rejects `set`/`delete`/`clear`/`save`/`flush`/`reload`/`close` with `false, err`
  (`mod '<id>' is not active`) without writing or closing anything.
- A handle already closed by cleanup keeps its existing behavior: writes return `false, "storage handle is closed"`,
  a clean `save()`/`flush()` on an existing file is a no-op `true`, and reads return the closed defaults.
- Read-only `namespace()`, `list()`, `version()` and `path()` still report the captured generation's metadata;
  `list()` reflects the files currently in that captured namespace. Intentional sharing between two live mods
  with the same `saveNamespace` is unchanged.
