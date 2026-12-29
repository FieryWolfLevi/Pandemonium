# Modding guides

New here? [Make a hotkey that shows a greeting](MODDING.md#your-first-mod).
Then change one thing, restart the game and check the result. A plain text editor is enough.

## Pick a project

| I want to… | Read first | Next step |
|---|---|---|
| Give players a choice | [Settings](MODDING.md#settings) | [Input and controller prompts](api/input.md) |
| Respond to a game event | [Game API](MODDING.md#modgame-api) | [Battle phases](api/game_phases.md) |
| Add a drink or a card | [Drinks](api/game_drinks_ext.md) | [Cards and levels](api/game_cards_ext.md) |
| Show a panel or a message | [UI widgets](api/ui_widgets.md) | [Timers and helpers](api/helpers.md) |
| Remember progress | [Stored data](api/storage.md) | [Run lifecycle](api/lifecycle.md) |
| Translate a mod or replace voices | [Your own strings](MODDING.md#modlang) | [Game text](api/text.md) and [dialogue](api/dialogue.md) |
| Change art or music | [Assets](api/assets.md) | [Audio and video](api/media.md) |
| Diagnose a problem | [Test and share](MODDING.md#test-and-share) | [Debugging](api/debug.md) and [conflicts](api/loader.md) |
| Install or recover the loader manually | [Manual loader update](MODDING.md#manual-loader-update) | [Troubleshooting](MODDING.md#troubleshooting) |

## Look up an API

- [API guides by topic](api/README.md) explain how to use each area.
- [Search the API reference](https://fierywolflevi.github.io/Pandemonium/reference/index.html) by function, field or type name.
- [Editor setup](../api/README.md) explains how to get completion and JSON validation.
- [Feature status](MODDING.md#api-areas) and [game systems](GAME_SYSTEMS.md) distinguish observed behavior from experimental features.

## Advanced workflows

Use [asset export](ASSET_EXPORT.md) to find paths in your own game files,
[pak cooking](PAK_COOKING.md) to package cooked content, or
[low-level modding](LOW_LEVEL_MODDING.md) to inspect engine objects and build a local SDK.
These tools are optional for Lua mods. The [historical API audit](API_EVIDENCE_MATRIX.md)
records what was tested at one point in development.
