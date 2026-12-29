# Native game settings (`Mod.game.settings`)

Runnable example: [SandboxControls](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SandboxControls).

`Mod.game.settings` reads the game's live native user settings and reports changes while you
observe them. It wraps `BCS_GameUserSettings` (Special Effects, search FOV, search movement
speed) and `BCS_UserSettingsSubsystem` (saved Master/BGM/SE/Voice volumes, language preference).

Values are read from the live objects on every call. If a native object or getter is missing,
the call returns `nil, err`; it never substitutes a default or a cached value.

## Quick start

```lua
local settings, err = Mod.game.settings.get()
if settings then
    Mod.log("effects=%s fov=%d speed=%d master=%d lang=%d culture=%s",
        tostring(settings.specialEffects), settings.fov, settings.moveSpeed,
        settings.volumes.master, settings.language.index,
        tostring(settings.language.engineCulture))
else
    Mod.log.warn("settings unavailable: %s", tostring(err))
end

local off = Mod.game.settings.onChange(function(key, newValue, oldValue)
    Mod.log("setting %s: %s -> %s", key, tostring(oldValue), tostring(newValue))
end)
```

## API

| Call | Description |
|---|---|
| `Mod.game.settings.get()` | Full snapshot `{ specialEffects, fov, moveSpeed, volumes, language }`, or `nil, err`. |
| `Mod.game.settings.specialEffects()` | Special Effects ON/OFF from `BCS_GameUserSettings:IsSpecialScreenEffectEnabled()`. |
| `Mod.game.settings.fov()` | Search camera field of view in degrees from `GetSearchFieldOfView()`. |
| `Mod.game.settings.moveSpeed()` | Search movement speed percent from `GetSearchMoveSpeedPercent()`. |
| `Mod.game.settings.audio()` | Saved `{ master, bgm, se, voice }` volumes from `BCS_UserSettingsSubsystem:GetSavedSoundVolumes()`. |
| `Mod.game.settings.language()` | `{ index, needsSelect, defaultCulture, engineCulture }` from `GetCurrentLanguageIndex`, `NeedsFirstLanguageSelect`, `GetDefaultCulture` and the engine culture. |
| `Mod.game.settings.onChange(fn)` | Polls every 500 ms while subscribed; calls `fn(key, newValue, oldValue)` for each change and returns an unsubscribe function. Cleaned up automatically on mod disable. |

## Snapshot shape

```lua
local snapshot = {
    specialEffects = true,      -- boolean
    fov = 80,                   -- integer degrees (native clamps still apply)
    moveSpeed = 100,            -- integer percent
    volumes = { master = 100, bgm = 100, se = 100, voice = 100 },
    language = {
        index = 0,              -- BCS_UserSettingsSubsystem:GetCurrentLanguageIndex()
        needsSelect = false,    -- NeedsFirstLanguageSelect()
        defaultCulture = "en",  -- GetDefaultCulture()
        engineCulture = "en",   -- KismetInternationalizationLibrary:GetCurrentLanguage()
    },
}
```

## Change events

`onChange(fn)` compares two consecutive native snapshots and reports each changed key with
`(key, newValue, oldValue)`. Keys are `specialEffects`, `fov`, `moveSpeed`, `volume.master`,
`volume.bgm`, `volume.se`, `volume.voice`, `language.index`, `language.needsSelect`,
`language.defaultCulture` and `language.engineCulture`. A handler error is logged and other
handlers still run. Calling the returned unsubscribe function stops polling once the last listener
is removed.

## Language settings and custom languages

`language.index`, `language.defaultCulture` and `language.engineCulture` come from the native
settings subsystem and engine internationalization library. Loader-only custom languages
registered with `Mod.text.registerBundle` are **not** native picker entries and do not change
these values; use `Mod.text.currentLanguage()` to see the loader's active language (including a
custom one). Switching a base language through `Mod.text.setLanguage` changes the engine culture,
so `engineCulture` follows it and `onChange` reports the change.

This module is read-only: it does not write user settings or switch languages. Native
`BCS_DeveloperSettings_UserSettings` still defines the allowed FOV/movement ranges and defaults.
