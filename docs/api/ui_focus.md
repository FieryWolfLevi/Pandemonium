# Controller focus and button guides (`Mod.ui.focus`, `Mod.ui.buttonGuide`)

Runnable example: [SandboxControls](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SandboxControls).

These helpers wrap the game's CommonUI/UINavigation focus stack and `BCS_ButtonGuideLibrary`
so custom panels and injected menus can take focus, return it cleanly, and show the same
controller/Steam Deck guide text as the game's own UI.

## Quick start

```lua
local widget = Mod.ui.focus.get()
if widget then
    Mod.log("focused: %s", tostring(widget:GetFullName()))
end

local handle, err = Mod.ui.focus.push(panelHost)
if handle then
    Mod.ui.focus.navigate("Down")
    Mod.log("guide: %s", tostring(Mod.ui.buttonGuide.text("Select")))
    -- explicit restore; disabling the mod restores automatically as well
    handle:restore()
else
    Mod.log.warn("focus unavailable: %s", tostring(err))
end
```

## `Mod.ui.focus`

| Call | Description |
|---|---|
| `Mod.ui.focus.get()` | Current focused widget: the active `UINavWidget.CurrentComponent` (CommonUI/UINavigation), the active `UINavWidget`, or a UMG widget reporting keyboard focus. Returns `nil` when no widget is focused. |
| `Mod.ui.focus.push(widget)` | Remembers the current focused widget, focuses `widget` (via `SetUserFocus` / `SetKeyboardFocus` / `SetFocus`) and returns a handle `{ widget, previous, restore(), isActive() }`, or `nil, err` if focus did not move. The previous focus is restored by `handle:restore()` or automatically when the mod is disabled. |
| `Mod.ui.focus.navigate(direction)` | While a `Mod.ui.panel`/modal (or the Mods panel) owns input, moves focus among its visible buttons with an `EUINavigation` entry (`"Left"`, `"Right"`, `"Up"`, `"Down"`, `"Next"`, `"Previous"` or its integer value) and consumes the event so the title/game does not navigate. Otherwise sends `UINavPCComponent:NavigateInDirection`. |
| `Mod.ui.focus.select()` | While a panel/modal owns input, activates the focused panel button (or the first button); otherwise sends `UINavPCComponent:SimulateSelect()` (controller accept). |
| `Mod.ui.focus.back()` | While a panel/modal owns input, runs its Back/close action (hides a panel, closes a message or closes the Mods panel); otherwise sends `UINavPCComponent:SimulateReturn()`. |

Pushes nest: restoring the newest push returns focus to the previous pushed widget, and
restoring an older push while a newer push is still active does not steal focus. If a saved
previous widget no longer exists, restore returns focus to the game viewport instead.

## `Mod.ui.buttonGuide`

| Call | Description |
|---|---|
| `Mod.ui.buttonGuide.text(action, family?)` | Displayed guide text for an `EBCS_ButtonGuideAction` (for example `"Select"`, `"Confirm"`, `"Back"`, `"Menu"`, `"Move"`, `"Interact"`, or an integer). With `family` (`EBCS_ButtonGuideDeviceFamily`, e.g. `"Keyboard"`, `"Xbox"`, `"PlayStation"`, `"Switch"`) it returns that family's text. Returns `nil, err` when the library or enum is unavailable. |
| `Mod.ui.buttonGuide.family()` | Current device family as `{ name, value }` from `BCS_ButtonGuideLibrary:GetCurrentDeviceFamily`. |
| `Mod.ui.buttonGuide.moveKeys(presetId)` | `MakeMoveKeysGlyph(presetId)` string for a move-key preset id. |
| `Mod.ui.buttonGuide.setAction(glyph, action)` | Sets `Action` on a `BCS_ButtonGuideGlyph` and calls `RefreshGlyph()`. |

Guide text comes from the game's own `BCS_ButtonGuideLibrary`, so it follows the active input
device and controller family without hard-coded labels. `Mod.ui` panels and modals already
manage their own input leases; use `Mod.ui.focus.push` for custom hosts or injected widgets that
are not created by `Mod.ui.panel`.

While an interactive panel/modal or the Mods panel is open, the shared modal input owner hooks
`UINavPCComponent:NavigateInDirection`, `SimulateSelect`, `SimulateReturn` and `InputKey`, routes
them to the panel's button ring and skips the original title/game call. Real keyboard input also uses
native key binds (`RETURN`/`SPACE`/`LEFT_ARROW`/`RIGHT_ARROW`/`UP_ARROW`/`DOWN_ARROW`) polled while
the game window is foreground; `Escape` closes only the top lease, so a `Mod.ui.panel` above the Mods
panel closes first and leaves the Mods panel open. `InputKey` uses exact key names
(`SpaceBar`/`Enter`/`Gamepad_FaceButton_Bottom` activate, `Escape`/`Gamepad_FaceButton_Right` Back,
arrows/`Gamepad_DPad_*` navigate); polling and `InputKey` are coordinated per press in either order,
held repeats and releases are consumed once per press including after the panel closes, and
`BackSpace`/shoulders/triggers/special faces are not mapped. Text editing is preserved.
`Mod.ui.focus.get()` therefore returns the panel host, guide text stays the same, and the game input
lock remains held. Closing the last panel restores the previous focus (or the game viewport), the prior
UMG input mode when known (or preserves it), and cursor state; title controls keep their original
enabled state until the last lease closes. See [UI widgets](ui_widgets.md#modal-input-ownership) for
the ownership limits.
