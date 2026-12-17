# UI widgets: panels, subtitles and messages

`Mod.ui` can build small pieces of UI at runtime from the game's own UMG widgets. Widget availability depends on the active screen. A mod's panels, subtitles and messages are destroyed automatically when the mod is
disabled.

| Call | Purpose |
|---|---|
| `Mod.ui.panel(opts)` | a titled panel with text, buttons, checkboxes and sliders |
| `Mod.ui.subtitle(text, seconds=4)` | bottom-centre subtitle (replaces the previous one) |
| `Mod.ui.banner(opts_or_text, seconds=4)` | top-centre non-blocking banner with optional title |
| `Mod.ui.message(title, text, buttons, fn)` | a simple modal message box |
| `Mod.ui.confirm(opts_or_title, text, onConfirm, onCancel)` | two-button confirmation modal |
| `Mod.ui.confirmSpend(opts)` | confirm, recheck current coins, and deduct once |
| `Mod.ui.spendPrompt(opts)` | spend prompt returning `true, modalHandle` (or `false, err`) |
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
| `title` | none | heading shown above the rows |
| `x`, `y` | `80`, `100` | screen position in pixels |
| `width`, `height` | `460`, `360` | panel size in pixels (minimum 80 x 48) |
| `hidden` | `false` | create it hidden (also accepts `visible = false`) |
| `input` | `true` | show the mouse cursor while the panel is visible |
| `pause` | `false` | pause the game while the panel is visible |
| `z` | `1000` | viewport Z order |

`Mod.ui.panel("Title")` is a shortcut for `Mod.ui.panel{ title = "Title" }`.

### Methods

| Method | Purpose |
|---|---|
| `panel:text(str)` | add a wrapped text row |
| `panel:button(label, fn)` | add a button; `fn()` runs when clicked |
| `panel:checkbox(label, value, fn)` | add a checkbox row; `fn(newValue)` runs when toggled |
| `panel:slider(label, min, max, value, fn)` | add a slider row with `<` / `>` buttons; `fn(newValue)` receives the clamped value |
| `panel:show()` | show the panel |
| `panel:hide()` | hide the panel but keep its rows |
| `panel:destroy()` | remove the panel and release its widgets |
| `panel:isVisible()` / `panel:isDestroyed()` | current state |

The slider accepts an optional sixth argument (`step`) after the callback; without it a sensible step is
chosen from the range. Checkbox and slider callbacks are isolated: an error is logged for the mod and does
not break the game or the UI.

Rows are created in the order the methods are called. Calling `show()` again after `hide()` keeps the
existing rows.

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
the balance is too low. It returns `true` when the prompt was shown, or `false, err` (invalid cost, coins unavailable, not enough
coins). Tested in the game: Confirm deducts exactly, Cancel does not.

The modal dims the screen, shows the mouse cursor and pauses the game (both best effort). Buttons are
limited to eight.

## Banners, prompts, choice modals and settings panels

- `Mod.ui.banner(text, seconds)` or `Mod.ui.banner{ title, text, seconds }`: shows a non-blocking top-centre banner that auto-closes after `seconds` (clamped `0.5..30`) or on `:close()`.
- `Mod.ui.confirm(title, text, onConfirm, onCancel)` or `Mod.ui.confirm{ title, text, confirmLabel, cancelLabel, pause, onConfirm, onCancel }`: two-button confirmation modal returning a `Pndm.UIMessage` handle.
- `Mod.ui.spendPrompt(opts)`: alias for `Mod.ui.confirmSpend(opts)` that returns `true, modalHandle` when shown.
- `Mod.ui.choiceModal{ title, text, choices, cancelLabel, pause, onSelect, onCancel }`: vertical modal for selecting one of `choices` (strings or `{ label, value }`).
- `Mod.ui.settingsPanel(opts_or_path)`: reads a JSON settings array or `mod.json` `"settings"` schema, builds checkboxes/sliders/choice cyclers bound to `Mod.config`, and adds Reset Defaults / Close buttons. Inline setting schemas require `type = "bool"` — `"boolean"` is rejected as an unknown type.

All panels and modals track nested input leases, mouse cursor visibility, widget focus (`SetInputMode_GameAndUIEx` / `SetInputMode_GameOnly`, `SetUserFocus`, `SetKeyboardFocus`), and pause state (`GameplayStatics:SetGamePaused`), cleanly restoring the previous state on close or mod teardown.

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

## Click detection

UMG Button `OnClicked` delegates cannot be bound from Lua yet. Buttons therefore use the game's native
navigation-button widget, and clicks are observed through one hook on the game's navigation component - the
same mechanism the loader's own Mods menu uses. A click handler runs on a later tick, so it is safe for a
callback to add or remove widgets. Checkboxes use a clickable row with a real UMG checkbox as its state
indicator; sliders are changed with the `<` / `>` buttons, which keeps them usable with both mouse and
controller navigation.

## Lifetimes and failures

- Keep the returned panel object if you need to update or close it later; rows are not addressable by name.
- All widgets are owned by the mod and removed when the mod is disabled.
- If a required engine class or the navigation-button asset is unavailable, the failure is logged once and
  the panel stays a valid but inert object. Calls never throw into the game.
