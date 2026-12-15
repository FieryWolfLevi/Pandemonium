# Controller & Steam Deck input (`Mod.input`)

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

## Remaining Steam Deck & controller gaps

The following platform gaps remain and are tracked explicitly:

1. **No native XInput/DirectInput button polling in `pndm-hook`**: `Mod.keys.bind` and `Mod.input.bindAction`
   poll Win32 virtual keys via `GetAsyncKeyState`. They do not directly poll raw XInput controller buttons.
   On Steam Deck, controller-triggered mod shortcuts rely on Steam Input mapping a controller button (such as
   `L4`/`R4` back grips) to a keyboard key (for example `altKey = "F7"`).
2. **No native Steam Deck floating keyboard trigger**: text inputs in the title-screen Mods menu use keyboard
   focus and Win32 key events rather than calling Steamworks `ShowFloatingGamepadTextInput`. In Steam Deck
   Gaming Mode, users must open the on-screen keyboard manually (`STEAM + X`).
3. **Dynamically injected `Mod.ui.panel` widgets do not auto-join `UINav` focus graphs**: panels created by
   `Mod.ui.panel`, `Mod.debug.profiler.show`, and `Mod.debug.inspector.show` respond to pointer/touch clicks
   (trackpad or touchscreen on Steam Deck) rather than D-pad navigation via `UINavPCComponent`.
4. **No physical Steam Deck / Gamescope hardware test in CI**: live verification runs offline in an isolated
   Linux Wine (`-nullrhi`) sandbox; physical Steam Deck Gamescope + Steam Input controller sessions remain
   to be verified on Deck hardware.
