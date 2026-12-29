# UI widgets: panels, subtitles and messages

Runnable examples: [NewDrinks](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/NewDrinks), [SandboxControls](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SandboxControls), [ChobiStory](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/ChobiStory).

`Mod.ui` can build small pieces of UI at runtime from the game's own UMG widgets. Widget availability depends on the active screen. A mod's panels, subtitles and messages are destroyed automatically when the mod is
disabled.

| Call | Purpose |
|---|---|
| `Mod.ui.panel(opts)` | a titled panel with text, buttons, checkboxes and sliders |
| `Mod.ui.subtitle(text, seconds=4)` | bottom-centre subtitle (replaces the previous one) |
| `Mod.ui.banner(opts_or_text, seconds=4)` | top-centre non-blocking banner with optional title |
| `Mod.ui.message(title, text, buttons, fn)` | a simple modal message box |
| `Mod.ui.confirm(opts_or_title, text, onConfirm, onCancel)` | two-button confirmation modal |
| `Mod.ui.confirmSpend(opts)` | ask before spending coins; returns `true, modalHandle` when shown, or `false, err` (an error string) |
| `Mod.ui.spendPrompt(opts)` | preferred spelling for coin spending; same behavior and return values as `confirmSpend` |
| `Mod.ui.choiceModal(opts)` | vertical choice modal for multiple options |
| `Mod.ui.settingsPanel(opts_or_path)` | build a settings panel from a JSON schema (`mod.json` or custom JSON) |
| `Mod.ui.overlay(opts)` | reusable full-picture image with optional fades |

The existing `Mod.ui.toast(text, seconds)` is unchanged.

## Image overlays

Create the overlay once, then call `:show()` when an event occurs. Showing an active overlay
restarts the effect. Use `:hide()` to stop it immediately. This example needs a PNG at
`art/flash.png` in your mod folder.

```lua
local flash = Mod.ui.overlay{
    image = "art/flash.png", seconds = 3, fadeIn = 0.5, fadeOut = 1, fit = "game"
}
Mod.game.on("reroll", function()
    flash:show()
end)
```

The example shows the default timing. Fades are included in the total duration.
`fit = "game"` covers the centred 16:9 game picture. Use `"screen"` for the whole window.
The default `zOrder` is 10000. Automatic preloading starts during a run. With `preload = false`,
use `:preload()` manually or allow the first `:show()` to import the texture.

## Panels

```lua
local panel = Mod.ui.panel{ title = "My Mod", x = 80, y = 120, width = 460, height = 360 }
panel:text("Choose what you want to do.")
panel:button("Drink a toast", function()
    Mod.ui.toast("Cheers!")
end)
panel:checkbox("Enabled", true, function(value)
    Mod.log("checkbox is now " .. tostring(value))
end)
panel:slider("Volume", 0, 100, 50, function(value)
    Mod.log("volume " .. value)
end)
```

All row methods return the panel, so they can be chained:

```lua
Mod.ui.panel("Settings")
    :text("Changes apply immediately.")
    :button("Close", function() end)
```

### Options

| Field | Default | Meaning |
|---|---|---|
| `title` | none | heading above the rows or on the game's native plaque; omit for a blank frame |
| `x`, `y` | `80`, `100` | top-left screen position in Slate units (Slate applies the viewport DPI scale); for an outer frame this stays the top-left of the expanded host |
| `width`, `height` | `460`, `360` | panel size in Slate units (minimum 80 x 48); for an outer frame these describe the content/frame box before the frame expands the host |
| `hidden` | `false` | create it hidden (also accepts `visible = false`) |
| `input` | `true` | show the mouse cursor while the panel is visible |
| `pause` | `false` | pause the game while the panel is visible |
| `z` | `1000` | viewport Z order |
| `background` | none | optional panel backdrop fill with alpha; strict colour string/table. Omitted keeps the native dark backdrop |
| `frame` | none | optional panel frame: `true` prefers the game's native frame asset with a solid fallback, or a table configures colour/width/placement/padding/asset (with `asset = true` the native frame is used and supplied solid fields are ignored while it is available) |
| `titleColor` | none | optional heading/title text colour |
| `titlePlacement` | `"outside"` | Solid frames only: `"outside"` puts the title above the opening; `"inside"` puts it within the opening above the rows |
| `titleAlign` | `"left"` | heading alignment: `"left"`, `"center"` or `"right"` |
| `titlePadding` | none | extra heading padding: a non-negative number or `{ Left, Top, Right, Bottom }` in Slate units (0..64) |
| `buttonBackground` | none | optional fill/background colour for this panel's button rows; accepts a colour string or table (see [Button colours](#button-colours)) |
| `buttonColor` | none | optional label/text colour for this panel's button rows; accepts a colour string or table |
| `buttonTint` | none | tint the original button textures instead of replacing them |
| `buttonHoverTint` | none | override the hovered texture tint or solid hover fill |

`Mod.ui.panel("Title")` is a shortcut for `Mod.ui.panel{ title = "Title" }`.
`settingsPanel` forwards the button defaults to its underlying panel. Checkbox rows inherit
the panel's button colours and tints. Slider arrows, message choices and title/menu controls keep their native
colours even when panel button defaults are set.

### Methods

| Method | Purpose |
|---|---|
| `panel:text(str)` | add a wrapped text row |
| `panel:button(label, fn, opts?)` | add a button; `fn()` runs when clicked; optional `opts` can override `background`, `color`, `tint` and `hoverTint` for this row |
| `panel:checkbox(label, value, fn)` | add a checkbox row; `fn(newValue)` runs once when toggled by the pointer row or a native checkbox state change |
| `panel:slider(label, min, max, value, fn)` | add a slider row with `<` / `>` buttons; `fn(newValue)` receives the clamped value |
| `panel:show()` | show the panel |
| `panel:hide()` | hide the panel but keep its rows |
| `panel:clear([title])` | remove all rows (and optionally replace the title) without destroying the panel; useful for paged content |
| `panel:destroy()` | remove the panel and release its widgets |
| `panel:isVisible()` / `panel:isDestroyed()` | current state |

The slider accepts an optional sixth argument (`step`) after the callback; without it a sensible step is
chosen from the range. Checkbox and slider callbacks are isolated: an error is logged for the mod and does
not break the game or the UI.

Rows are created in the order the methods are called. Calling `show()` again after `hide()` keeps the
existing rows. Panel option defaults and per-row option tables survive `hide()`/`show()` and rebuilds;
caller colour tables are copied and never mutated.

### Button colours

Use `panel:button("Play", play, {tint="#71d5ff", color="#fff4ba", hoverTint="#ffcb73"})`
to keep the game's textured button shape. A tint multiplies the native artwork, so the
displayed colour depends on the texture. Use `background` instead for a flat colour.
The row's fill mode overrides the panel's; `background` wins over `tint` at the same level.
`hoverTint` overrides the hover colour in both modes. `settingsPanel` also forwards
`buttonTint` and `buttonHoverTint`.

`panel:button(label, fn, opts)` accepts optional per-button `background` (fill) and `color` (label text)
fields. They override the panel's `buttonBackground` / `buttonColor` defaults per field; a missing or
invalid row field falls back to a valid panel default, and an invalid panel field falls back to the
native look. Unknown option names warn and are ignored. Colour values are:

- A hex string in `#RRGGBB` or `#RRGGBBAA` form, case-insensitive hex digits. Hex strings are **sRGB**
  (like CSS/web colours): RGB channels are converted to linear `LinearColor`, the optional alpha byte
  defaults to `1` and is not gamma-converted. `#141414` renders dark, `#336699` near `(51, 102, 153)`,
  and `#33669980` is half-transparent.
- A fresh table `{ R = ..., G = ..., B = ..., A = ... }` with uppercase keys and finite numbers in
  `[0, 1]`; `A` is optional and defaults to `1`. Numeric tables are passed directly as linear
  `LinearColor` channels (matching native `SetBrushColor`), so `{ R = 0.2, G = 0.1, B = 0.1 }` displays
  brighter than `#336699` does. Short hex, non-hex text, lowercase/unknown keys, arrays, missing
  channels, NaN/infinity and out-of-range values are rejected. Shared colour constants and caller
  tables are never changed.

A dark theme example (hex labels and table overrides):

```lua
local panel = Mod.ui.panel{
    title = "Themed Menu", x = 80, y = 120, width = 460, height = 360,
    buttonBackground = "#141414",   -- dark sRGB hex fill for every button row
    buttonColor = "#f5f5f5",        -- light text
}
panel:button("Start", function() end)
panel:button("Settings", function() end, { background = { R = 0.12, G = 0.08, B = 0.2, A = 1 }, color = "#ffcc33" })
panel:button("Delete", function() end, { background = "#7a1f1f", color = "#ffffff" })
```

Normal uses the requested background exactly. Hovered and pressed backgrounds are derived visibly
distinct variants (blended towards white or black in display sRGB, preferring the direction that keeps
readable contrast with the requested text colour); near-black/near-white backgrounds use the available
direction. The requested alpha is preserved exactly in every state, including an explicit alpha of zero,
and the chosen text colour is mirrored to the hovered/pressed foreground style fields when available.
The styled fill is applied to a fresh reflected `ButtonStyle` on the inner button after attachment; the
template is never mutated. Button labels keep the stock 1.3.2 styling: the 20 pt default in the
48-unit row, native content-slot padding, native `NormalPadding`/`PressedPadding` (including the native
pressed movement), centred alignment/justification and `NavText`/`NavButton` lookup. No guessed
screen-pixel offset and no forced 28 pt font are applied. This keeps the original 1.3.2 input paths
(no mandatory modal blocking). With no colour options the
native look/defaults are unchanged.

### Optional panel background, frame and title

All visual theme fields are optional. With none of them the default panel structure, native
backdrop, title position/colour and input paths are unchanged. Colours use the same strict
[colour formats](#button-colours) as buttons (hex is display sRGB, numeric tables are linear,
alpha is preserved, including an explicit zero). `settingsPanel` forwards `background`, `frame`,
`titleColor`, `titlePlacement`, `titleAlign` and `titlePadding` to its panel.

```lua
-- Backdrop with alpha plus a centred, coloured heading (no frame).
local panel = Mod.ui.panel{
    title = "Themed Menu", width = 460, height = 360,
    background = "#0b1220cc",       -- dark blue backdrop, ~80% opaque
    titleColor = "#9ad7ff",
    titleAlign = "center",
    titlePadding = 4,
}

-- Configurable solid frame, inset so the panel keeps its outer size.
local framed = Mod.ui.panel{
    title = "Inner frame", width = 460, height = 420,
    background = "#101820e0",
    frame = { color = "#5cc8ff", width = 6, placement = "inner", padding = 4 },
    titleColor = "#d8f3ff",
    titlePlacement = "inside",
}
framed:button("Close", function() framed:destroy() end)

-- Native WB_Common_Frame_C frame and heading plaque, like the Mods menu.
local native = Mod.ui.panel{
    title = "Native frame", width = 460, height = 520,
    background = "#050107f0",
    frame = true,                    -- falls back to a solid frame if assets are unavailable
    titlePlacement = "outside",      -- uses the frame's heading plaque
}
native:button("Close", function() native:destroy() end)

-- Outer frame: content keeps the unstyled size; the host grows right/down from x,y.
local outer = Mod.ui.panel{
    title = "Outer frame", x = 80, y = 100, width = 460, height = 360,
    frame = { color = "#ffb347", width = 4, placement = "outer", padding = 2 },
    titleAlign = "right",
}
```

#### Frame fields

`frame` is `false`/omitted (no frame), `true`, or a table:

| Field | Default | Meaning |
|---|---|---|
| `color` | cool grey linear `{ 0.66, 0.66, 0.72, 1 }` | solid frame colour with alpha |
| `width` | `2` | border thickness in Slate units (Slate applies the DPI scale); `0` draws no strips, negative/non-finite/invalid values warn and fall back to `2`, values above `64` are clamped to `64`, and an inner frame is further clamped so minimum content bounds remain |
| `placement` | `"inner"` | `"inner"` keeps the panel `width`/`height` and insets content by `width` plus `padding`; `"outer"` preserves the unstyled content dimensions and expands the host by `2*width` plus horizontal/vertical padding plus the reserved outside-title row (40 Slate units plus title padding when a separate title is shown), growing right/down from `x,y` without clipping content |
| `padding` | `0` | extra gap between the frame and content as a non-negative number or `{ Left, Top, Right, Bottom }`, in Slate units (0..64) |
| `asset` | see below | prefer the game's native `WB_Common_Frame_C` widget when `true`. `frame = true`, `frame = {}` and tables naming only `placement` prefer it; naming `color`, `width` or `padding` selects the configurable solid frame unless `asset = true` is explicit. While `asset = true` selects the native frame, supplied solid `color`, `width` and `padding` fields are accepted but ignored. If the asset is unavailable or creation fails, the panel warns once and uses the solid frame with those fields (or their defaults) |

With `asset = true` (including a bare `frame = true`), the native frame is used and supplied
solid `color`, `width` and `padding` values are ignored; they are used only when the native asset
is unavailable or creation fails and the solid frame fallback is built. Unknown frame/panel option
names warn and are ignored. Frame strips and the native frame
widget are hit-test invisible, so decoration does not steal pointer input. The native asset is
stretched with anchored canvas slots (`0..1`) and the frame strips use anchored edges; no
texture size or aspect ratio is forced. Content anchors/slots and frame thickness use native Slate
units, so 100/125/150/200% UI scales stay relative instead of using hard-coded screen pixels.
`"inner"`/`"outer"` describe the **frame**; `titlePlacement` (`"inside"`/`"outside"`) separately
describes the **title** and never reuses those words. On a panel too small for a separate outside
title row, an inner frame clamps its width to `0` as needed and falls back to placing the title inside
rather than overflowing the host. The native frame asset uses the anchored content opening (roughly
8.5% side and 15% top / 14% bottom insets); an outer native frame expands the host so that opening
keeps the unstyled content dimensions.

Native frames use the game's green heading when `title` is supplied. Omit `title` or pass an
empty string for a blank frame. Custom title colour, alignment and padding apply to non-native
frames and unframed panels; `titlePlacement` affects only solid frames. `examples/PanelLab` adds a title-screen
button for cycling through the background, solid frame and native frame examples.

## Subtitles

```lua
Mod.ui.subtitle("The bar is closing soon.", 5)
```

Shows `text` in the bottom centre for `seconds` (default 4, clamped to 0.5..30). A new subtitle replaces the
old one and restarts the timer. Returns `true` when the subtitle was shown.

This is text only; it does not play a voice line or animate a character.

## Messages

```lua
Mod.ui.message("Leave the bar?", "Your current run will end.", { "Stay", "Leave" }, function(label, index)
    if label == "Leave" then
        -- ...
    end
end)
```

`buttons` may be an array of strings, an array of `{ label = "...", value = ... }` tables, or a map
`{ Yes = true, No = false }`. It defaults to `{ "OK" }`. The callback receives the button label, its 1-based
index, and its `value` (defaults to the label). The message closes itself after the callback runs. A returned
handle also has `:close()` and `:isOpen()`.

`Mod.ui.message(title, text, fn)` is a shortcut for a message with one `OK` button.

`confirmSpend{ cost, title?, text?, onConfirm?, onCancel? }` asks "Spend N coins?" with Confirm and Cancel
buttons. The balance is read again when Confirm is clicked, because it may have changed; if it is still enough, the cost is
deducted with `Mod.game.player.addCoins(-cost)` and `onConfirm(cost)` runs. `onCancel(reason)` runs when the player cancels or
the balance is too low. It returns `true, modalHandle` (the modal handle has `:close()` and `:isOpen()`) when the prompt was shown,
or `false, err` where `err` is an error string (invalid cost, coins unavailable, not enough coins). `spendPrompt` is the preferred
spelling and returns the same values. Tested in the game: Confirm deducts exactly, Cancel does not.

The modal dims the screen, shows the mouse cursor and pauses the game (both best effort). Buttons are
limited to eight.

## Banners, prompts, choice modals and settings panels

- `Mod.ui.banner(text, seconds)` or `Mod.ui.banner{ title, text, seconds }`: shows a non-blocking top-centre banner that auto-closes after `seconds` (clamped `0.5..30`) or on `:close()`.
- `Mod.ui.confirm(title, text, onConfirm, onCancel)` or `Mod.ui.confirm{ title, text, confirmLabel, cancelLabel, pause, onConfirm, onCancel }`: two-button confirmation modal returning a `Pndm.UIMessage` handle.
- `Mod.ui.spendPrompt(opts)`: preferred spelling for `Mod.ui.confirmSpend(opts)` (an alias with the same behavior) that returns `true, modalHandle` when shown, or `false, err` (an error string).
- `Mod.ui.choiceModal{ title, text, choices, cancelLabel, pause, onSelect, onCancel }`: vertical modal for selecting one of `choices` (strings or `{ label, value }`).
- `Mod.ui.settingsPanel(opts_or_path)`: reads a JSON settings array or `mod.json` `"settings"` schema, builds checkboxes/sliders/choice cyclers bound to `Mod.config`, and adds Reset Defaults / Close buttons. Inline setting schemas require `type = "bool"` — `"boolean"` is rejected as an unknown type.

All panels and modals track nested input leases, mouse cursor visibility, widget focus (`SetInputMode_GameAndUIEx` / `SetInputMode_GameOnly`, `SetUserFocus`, `SetKeyboardFocus`), and pause state (`GameplayStatics:SetGamePaused`), cleanly restoring the previous state on close or mod teardown.

## Modal input ownership

Interactive panels, messages, `confirm`, `confirmSpend`, `choiceModal` and `settingsPanel` (when
`input` is not `false`) own modal input while open:

- Each open panel leases one native `BCS_InputLockSubsystem` lock and shows the mouse cursor if it was
  hidden; the panel host receives focus and the active title menu stays focused only on its own disabled
  controls. The panel and title menu do not receive leaked keyboard or controller
  navigation/accept input: UINav input methods are consumed/routed to the panel while its lease is
  active. The panel's visible navigation buttons form a logical focus ring driven by
  `Mod.ui.focus.navigate/select/back`, by the engine's `UINavPCComponent` input methods, and by
  native keyboard key binds (`RETURN`, `SPACE`, `LEFT_ARROW`, `RIGHT_ARROW`, `UP_ARROW`, `DOWN_ARROW`)
  polled while the game window is foreground. `Escape` is the polled title key bind; it closes only the
  top lease, so a `Mod.ui.panel` above the Mods panel closes first and leaves the Mods panel open.
  Keyboard/controller keys use exact FKey names: `SpaceBar`, `Enter`/`RETURN` and
  `Gamepad_FaceButton_Bottom` activate, `Escape` and `Gamepad_FaceButton_Right` go Back, and
  `Left`/`Right`/`Up`/`Down` (arrows/`*_ARROW`) plus `Gamepad_DPad_*` navigate. Shoulders, triggers,
  special/other faces and `BackSpace` are not mapped; text editing consumes panel input without
  triggering navigation or activation. Press actions run once; held repeats and the matching release are
  consumed even after a panel closes, so they do not leak to the game or close the next panel. A fresh
  press after release works normally. Polling and `InputKey` are coordinated per physical press in either
  order, including when the top lease popped earlier in that frame. Clicking a button whose callback
  raises an error logs the error and keeps the panel and lock until it is closed.
- Overlapping panels share one ownership stack. Closing an older panel releases only its own lock and
  leaves the newer panel focused and locked. Closing the newest panel returns focus to the older
  panel host and keeps its focus-ring position. The Mods panel snapshots the original enabled state of
  the title controls: they stay suppressed until the last lease closes (also when the lower Mods panel
  closes out of order or is lost by the watchdog) and are restored exactly once to that original state
  (an originally disabled control stays disabled). On the first panel the previous UMG mode is
  snapshotted: closing the last panel restores the prior `GameAndUI`/`UIOnly`/`GameOnly` mode (with its
  host and flags) when known, or preserves the existing mode rather than forcing `GameOnly`; cursor state
  is restored only when the last panel closes, and unrelated locks owned by the game or other mods always
  survive.
- Explicit close (`panel:hide()`, `panel:destroy()`, message close, Back/Esc) releases the lease;
  disabling/reloading the owning mod runs the same cleanup automatically. A short watchdog releases
  leases whose widget was removed by a map transition or title rebuild, so input cannot stay stuck.
- Fail-soft: if `BCS_InputLockSubsystem`, a widget class/focus API or native lock release fails, the
  failure is logged once and the panel stays usable: the remaining restores still run, a failed native
  release or acquisition is retained and retried on later ticks with nonblocking exponential backoff
  (capped at 15 s) and diagnostics; temporary subsystem loss keeps ownership, and a replaced subsystem
  is never asked to release a foreign handle. A missing lock subsystem leaves the UMG input mode/focus
  fallback in place. A missing `RegisterHook` on the first acquire retries nonblockingly while the lease
  stays active, and partial hook registration records each missing hook, retries only the missing hooks
  without duplicating successful ones, and logs diagnostics. No engine call blocks the game thread.

Limits:

- `Mod.ui.banner`, `Mod.ui.subtitle`, `Mod.ui.toast` and `Mod.ui.overlay` are non-modal and never
  acquire an input lock. `input = false` opts a panel out of modal input ownership.
- Native locks use a 24-hour maximum lifetime (`Mod.input.pushLock` uses the same default); a modal
  that stays open longer should not rely on a single lock surviving forever.
- The focus ring covers the panel's visible `WB_UINavButton_*_C` buttons (including checkbox rows
  and slider `<`/`>` steppers) and the Mods panel's native `WB_UINavButton_UseImage_C` buttons.
  Injected panel buttons are not viewport-focusable in the live game, so the panel host remains the
  actual focused widget while the ring tracks the selected control. The slider track itself is still
  changed by pointer drag or the stepper buttons; pointer input to other widgets is not intercepted.
- Raw controller input is routed through `UINavPCComponent`; real keyboard input uses the native key
  bind polling route (`RegisterKeyBind`) in addition to any engine path. If hook registration itself is
  unavailable, `Mod.ui.focus.*` calls still route to the panel but the engine's own navigation path is
  not intercepted. Physical Steam Deck/controller hardware remains to be verified on Deck.

## Title menu extensions

`Mod.ui.title.addButton{ text, order?, onClick }` and `Mod.ui.title.addScreen{ title, order?, build }` add entries
to the title-screen Mods panel. Entries appear in a **MOD OPTIONS** row above the mod list, sorted by ascending
`order` (ties sort by mod id). `text` and `title` are passed through `Mod.lang.t`, so they can be localization
keys. A screen entry opens a `Mod.ui.panel` titled with `title`; `build(panel)` receives its panel builder and
a Back button closes it. These entries use the Mods menu's existing native navigation buttons and shared
click dispatch. Controller navigation has not been tested in the game.

For full custom title screens, `Mod.ui.title.customize(opts)` customizes the `WB_Title_C` screen itself:

```lua
local ok, handle = Mod.ui.title.customize({
    background = "title_bg.png", -- or .mp4 video
    music = "title_theme.ogg",
    versionText = "My Mod v1.0",
    hideButtons = { "Button_Discord", "Button_Twitter" },
    overlay = function(panel, widget)
        panel:text("Welcome to my overhaul!")
    end,
})
```

`Mod.ui.title.restore()` removes this mod's customizations (they are also restored automatically on mod disable).
`Mod.ui.title.getWidget()` returns the active `WB_Title_C` widget when available.

## Pause Menu and Growth Screen extensions

Non-title menus use the same ownership and click-dispatch model as the title menu:

```lua
local ok, handle = Mod.ui.pause.addButton{
    text = "Quick Note",
    order = 10,
    onClick = function() Mod.log("pause button clicked") end,
}
Mod.ui.pause.addSection{
    title = "My Section",
    order = 20,
    buttons = {
        { text = "Action A", onClick = function() end },
    },
}
Mod.ui.growth.addButton{
    text = "Growth Action",
    order = 5,
    onClick = function() end,
}
Mod.ui.growth.addSection{
    title = "Build",
    order = 6,
    build = function(section)
        section:text("Extra controls appear in the real menu tree.")
        section:button("Build action", function() end)
    end,
}
```

`Mod.ui.pause` injects into the live Pause Menu widget (`WB_GameMenu_C`) and `Mod.ui.growth` into the Growth Screen widget (`WB_GameOver_C`).
Both expose:

| Method | Purpose |
|---|---|
| `addButton{ text, order?, onClick }` | add one `WB_UINavButton_Text_C` control with the shared click hook |
| `addSection{ title?, order?, buttons?, build? }` | add a titled section; `build(section)` provides `section:button(text, fn)` and `section:text(text)` |
| `getWidget()` | returns the active menu widget when available |

Use `Mod.ui.pause.getWidget()` / `Mod.ui.growth.getWidget()` to query the currently live widget.
`addButton` and `addSection` return a `Pndm.UIMenuHandle`; call `handle:off()` to remove only that registration's controls and callbacks.

A screen is injected only after it is live in the viewport, so controls are never attached to an early, hidden or stale widget instance. While a registration exists the loader keeps checking the real menu, re-injecting the controls if the game rebuilds the widget tree when the screen is opened again.

Callbacks run on the next tick through the real `UINavComponent:OnButtonClicked` hook and are guarded against errors.
Entries are owned by the mod: disabling, reloading, or calling `handle:off()` removes that owner's controls and click map entries while leaving other mods' controls untouched. Opening the menu again creates fresh controls and still invokes each click callback once per click. `text` and `title` pass through `Mod.lang.t`.
Injections are removed automatically when the owning mod is disabled or reloaded; explicit cleanup is also available through each returned handle. The modal/panel input API (`Mod.ui.panel`) follows the Pause/Growth lifecycle and is unaffected by these hooks.

## Click detection

UMG Button `OnClicked` delegates cannot be bound from Lua yet. Buttons therefore use the game's native
navigation-button widget, and clicks are observed through one hook on the game's navigation component - the
same mechanism the loader's own Mods menu uses. A click handler runs on a later tick, so it is safe for a
callback to add or remove widgets. Checkbox rows label the full-row native navigation button and use a real
UMG checkbox as the state indicator. A pointer click on the row toggles the stored value, synchronises the
native checkbox and runs the row callback once without rebuilding the panel. The native checkbox
`OnCheckStateChanged` delegate is also bound (via `BindDelegate`, with the delegate property
`Add`/`Remove` fallback) when available, so keyboard, gamepad or accessibility activation updates the
stored row value and runs the same callback once; programmatic `SetIsChecked` synchronisation is guarded
so it cannot fire a duplicate callback. If the native state-change binding is unavailable, the panel logs
one `checkbox_bind` warning and checkbox rows remain pointer-driven. Sliders bind the native
`OnValueChanged` delegate (via `BindDelegate`, with the delegate
property `Add`/`Remove` fallback) when available; dragging the thumb and the `<` / `>` steppers both
update the stored/label value in place, snapping to the row step. A user drag callback does not write
the snapped value back with `SetValue` under the pointer, so the native thumb follows the drag; stepper
and programmatic updates still synchronise the native slider. A visible panel with sliders also
reads the thumb values every 50 ms when timers are available, so missing events do not leave
the number stale. Repeated samples in the same step do not trigger duplicate callbacks.

## Lifetimes and failures

- Keep the returned panel object if you need to update or close it later; rows are not addressable by name.
- All widgets are owned by the mod and removed when the mod is disabled.
- If a required engine class or the navigation-button asset is unavailable, the failure is logged once and
  the panel stays a valid but inert object. Calls never throw into the game.

## Screen layers, fades and flashes

The screen-layer wrappers are available under `Mod.ui` as aliases of `Mod.cutscene`: `screenImage`,
`fade`, `flash`, `flipbook` and `staffRoll`. They create mod-owned UMG overlays over the game picture and
restore the native subsystem's previous `ActiveWidget` on stop or disable. See
[cutscenes and screen layers](cutscene.md#screen-layers-credits-and-cut-ins) for options and handles.

```lua
local fade = Mod.ui.fade({ from = 0, to = 1, seconds = 0.4, color = "#000000" })
-- the overlay is visible and held; fade:stop() removes it
Mod.ui.flash({ color = "red", seconds = 0.15, opacity = 0.5 })
Mod.ui.screenImage({ image = "art/notice.png", seconds = 3, fadeIn = 0.2 })
```
