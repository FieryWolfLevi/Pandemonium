# Vanilla achievement guard (`Mod.achievements`)

`Mod.achievements` lets a mod suppress vanilla Steam achievements and achievement stats during
sandbox, cheat or practice sessions. It wraps `BCS_AchievementSubsystem` at the local call
boundary: while any suppression is active, the guard hooks skip the original
`Unlock`, `AddStat` and `SetStatMax` calls. When the last suppression is removed, the hooks are
uninstalled and native calls run again.

This is separate from `Mod.trophies`, which are mod-local offline trophies stored in
`Mod.data`. The guard never grants or fakes an achievement and never changes the native
`IsAchievementDisabled()` state.

## Quick start

```lua
local ok, err = Mod.achievements.suppress("sandbox mode")
if not ok then
    Mod.log.warn("achievement guard unavailable: %s", tostring(err))
end

-- later, when the sandbox/cheat session ends
Mod.achievements.restore("sandbox mode")

-- or explicit:
-- Mod.achievements.restore()
```

## API

| Call | Description |
|---|---|
| `Mod.achievements.suppress(reason?)` | Adds one suppression owned by this mod (`reason` defaults to `"mod"`, 1..128 characters). Installs the native guard hooks on first use. Returns `true` or `nil, err`. |
| `Mod.achievements.restore(reason?)` | Removes this mod's most recent suppression (optionally only one with the same `reason`). The last suppression uninstalls the guard hooks. Returns `true` or `nil, err`. |
| `Mod.achievements.isSuppressed()` | `true` while any mod holds a suppression. |
| `Mod.achievements.suppressions()` | Active suppressions in activation order: `{ { mod = id, reason = text }, ... }`. |
| `Mod.achievements.status()` | Local guard-boundary state: `{ suppressed, hooks, seen, blocked }`. `hooks` is the count of installed native hook registrations, `seen` counts observed native `Unlock`/`AddStat`/`SetStatMax` calls and `blocked` counts observed calls skipped while suppressed. |

## Ownership and cleanup

Suppressions are reference-counted across mods. If mod A and mod B both suppress, restoring
only A keeps the guard active until B restores too. Disabling a mod automatically removes its
suppressions and uninstalls the guard hooks once no other mod holds one, so a disabled mod
never leaves achievements blocked. Calling `restore()` again after a suppression was already
removed returns `nil, err` and changes nothing.

The guard is a local hook boundary, not a Steamworks claim: it prevents the game's native
achievement subsystem calls from running while suppressed, without granting any real
achievement or altering saved unlock records.
