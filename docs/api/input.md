# Controller & Steam Deck input (`Mod.input`)

Runnable example: [SandboxControls](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SandboxControls).

`Mod.input` queries the game's live `CommonInputSubsystem` so mods can adapt prompts and behavior to
keyboard, gamepad, touch, and Steam Deck environments.

## Quick start

```lua
local info = Mod.input.info()
Mod.log("input=%s gamepad=%s deck=%s", tostring(info.type), tostring(info.gamepad), tostring(info.steamDeck))

Mod.input.onChange(function(newType, oldType)
    Mod.log("input switched from %s to %s", tostring(oldType), tostring(newType))
end)

local handle = Mod.input.bindAction("open_menu", {
    key = "F6",
    altKey = "F7", -- e.g. mapped to a Steam Deck back grip via Steam Input
    label = { keyboard = "F6", gamepad = "L4" },
}, function()
    Mod.ui.toast("Pressed " .. tostring(Mod.input.hint("open_menu")))
end)
```

## API

| Call | Description |
|---|---|
| `Mod.input.type()` | Returns `"keyboard"`, `"gamepad"`, or `"touch"` from `CommonInputSubsystem`, or `nil, err` before the subsystem exists. |
| `Mod.input.isGamepad()` | Returns `true` when the active input type is `"gamepad"`. |
| `Mod.input.gamepadName()` | Returns the active gamepad family name reported by CommonInput (e.g. `"XInput"`, `"PS5"`), or `nil`. |
| `Mod.input.isSteamDeck()` | Returns `boolean, evidence[]` based on `SteamDeck=1` / `SteamOS=1` environment variables or gamepad name. |
| `Mod.input.info()` | Returns `{ type, error?, gamepad, steamDeck, evidence }`. |
| `Mod.input.onChange(fn)` | Polls for input-type transitions every 500 ms while subscribed and calls `fn(newType, oldType)`. Returns an unsubscribe function. |
| `Mod.input.bindAction(name, spec, fn)` | Binds `spec.key` (and optional `spec.altKey`) via `Mod.keys.bind` with optional per-device `spec.label`. Cleaned up on mod disable. |
| `Mod.input.hint(name)` | Returns the prompt label for the active input device, falling back to the primary key name. |
| `Mod.input.actions()` | Lists registered actions (`{ { name, keys }, ... }`). |
| `Mod.input.pushLock(reason, maxSeconds?)` | Acquires one native `BCS_InputLockSubsystem` lock owned by this mod. `maxSeconds` defaults to `86400` (24 hours); omitted or `0` uses that default because the engine expires a 0-second lock almost immediately. Positive durations expire at the native wall-clock deadline. Returns `true` or `nil, err`. Auto-released on mod disable. |
| `Mod.input.popLock(reason)` | Releases this mod's most recent outstanding lock with `reason` (LIFO per reason, independent of other reasons and other mods); expired handles are reconciled first, one attempt per handle per call. A failed expired release of another reason does not skip a healthy requested lock: the healthy lock is still released once and the failure stays observable and retryable. Returns `true` or `nil, err`. |
| `Mod.input.isLocked()` | Native `BCS_InputLockSubsystem:IsInputLocked()` readback (`true` while any input lock is active), or `nil, err`. |
| `Mod.input.locks()` | This mod's outstanding locks as `{ { reason, id?, maxSeconds, serial }, ... }`; expired handles are reconciled so no stale entry remains. Returns `nil, err` if an expired handle cannot be released instead of hiding the failure; failed handles stay retained and retryable. |

## Input lock stack

`pushLock(reason)` acquires a lock on the game's own `BCS_InputLockSubsystem`, so the game
suppresses input exactly as it does for its own modal screens. The same reason can be pushed
several times: `popLock(reason)` releases the most recent one for your mod, and other reasons or
other mods' locks are untouched. `Mod.input.locks()` lists only this mod's outstanding locks;
`Mod.input.isLocked()` reads the shared native lock state.

When a mod is disabled, reloaded, or unloaded, every lock it still holds is released automatically,
so a disabled mod never leaves input stuck. Explicit `popLock` releases one lock and removes its
cleanup entry. The native lock is time-limited: `0` is not infinite in the running game (it expired
within a few hundred milliseconds in the live probe), so omitted/`0` maps to the 24-hour default and
a panel that must stay open longer should refresh or re-push its own lock. Positive `maxSeconds`
durations expire at their native wall-clock deadline, not at paused or dilated game time. The loader
exposes the native monotonic wall clock (`PNDM.monotonicSeconds`, `QueryPerformanceCounter`); a lock
deadline is timestamped after `AcquireLock` returns and adds a 50 ms grace margin. That grace is a
conservative inference for avoiding early release, not a guaranteed upper bound: without a usable
clock, individual expiry is not guessed and only confirmed native aggregate absence retires a handle.
`locks()`, `popLock` and disable cleanup reconcile only expired handles, one attempt per handle per
pass, so no stale entry remains while unrelated game or other-mod locks survive. Owners and reasons
are independent: a release failure on an expired handle keeps that handle, its cleanup and the
failure observable and retryable, but does not skip a different reason's healthy lock or another
owner's lock. A genuine release failure (thrown error, bare `false`, `false` with detail, or `nil`
with detail) is reported and keeps the entry and its retryable managed cleanup registered for the
next disable/cleanup attempt, without replaying a consumed one-shot action. Subsystem discovery is
fresh on every operation; a replacement subsystem (identified by `GetAddress`, not by equal name)
retains the old-origin handle without releasing it on the foreign subsystem, and returning to the
origin can reconcile it. Shared panel locks retain ownership across temporary subsystem loss and
retry release with nonblocking backoff without ever releasing a foreign handle on a replaced
subsystem.

```lua
Mod.input.pushLock("my modal")
Mod.input.pushLock("my modal")     -- nested: two native locks
Mod.log("locked=%s count=%d", tostring(Mod.input.isLocked()), #Mod.input.locks())
Mod.input.popLock("my modal")      -- releases the newest one; still locked
Mod.input.popLock("my modal")      -- releases the last one; input recovers
```

## Remaining Steam Deck & controller gaps

The following platform gaps remain and are tracked explicitly:

1. **No native XInput/DirectInput button polling in `pndm-hook`**: `Mod.keys.bind` and `Mod.input.bindAction`
   poll Win32 virtual keys via `GetAsyncKeyState`. They do not directly poll raw XInput controller buttons.
   On Steam Deck, controller-triggered mod shortcuts rely on Steam Input mapping a controller button (such as
   `L4`/`R4` back grips) to a keyboard key (for example `altKey = "F7"`).
2. **No native Steam Deck floating keyboard trigger**: text inputs in the title-screen Mods menu use keyboard
   focus and Win32 key events rather than calling Steamworks `ShowFloatingGamepadTextInput`. In Steam Deck
   Gaming Mode, users must open the on-screen keyboard manually (`STEAM + X`).
3. **Injected `Mod.ui.panel` focus traversal**: pointer/touch clicks work unchanged. While an interactive
   `Mod.ui.panel`, modal message or the title Mods panel owns input, `Mod.ui.focus.navigate/select/back` and
   engine `UINavPCComponent:NavigateInDirection` / `SimulateSelect` / `SimulateReturn` / `InputKey` calls are
   routed to that panel's visible navigation buttons (the title menu and game do not receive leaked input).
   The panel host stays the focused widget; the button ring tracks the selected control. Exact keys,
   held repeats/releases, prior input-mode restoration and retained native lock retries are described in
   [UI widgets](ui_widgets.md#modal-input-ownership).
   A custom host created outside `Mod.ui` still needs `Mod.ui.focus.push` and, if it has its own controls,
   its own focus handling. Raw mouse/pointer input to another widget is not intercepted.
4. **No physical Steam Deck / Gamescope hardware test in CI**: live verification runs offline in an isolated
   Linux Wine (`-nullrhi`) sandbox; physical Steam Deck Gamescope + Steam Input controller sessions remain
   to be verified on Deck hardware.
