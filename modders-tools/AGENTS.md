# AGENTS.md: making mods for PandemoniumLoader

Guidance for AI coding agents (and people) writing mods for PUKEY GODDESS SHOT TRICK with Pandemonium. It
summarises the API, a working method, and the lessons learned building the example mods. For changes to the loader
itself, read [CONTRIBUTING.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/CONTRIBUTING.md) instead.

> This guide is copied to the root of a generated modding workspace by
> `modders-tools/setup-workspace.sh` / `setup-workspace.bat`, so coding agents opened in the workspace read it
> automatically. The links below point at the public repository documentation.

## Ground rules

- **Mods are trusted code.** A mod's Lua has the full standard library and the user's rights. Do exactly what the
  mod's description says, and nothing else: no hidden network access, no obfuscation, no files outside the mod folder
  unless the mod says so.
- **No game files in a mod.** Don't ship extracted textures, audio, text or `.uasset` files from the game. Ship your
  own art, or replace game assets at runtime from files the player supplies.
- **Found a problem in the loader or the API?** Don't silently work around it. Open an issue with the
  [issue form](https://github.com/FieryWolfLevi/Pandemonium/issues/new/choose), including `PandemoniumLoader.log`,
  the smallest mod that shows the problem and what you expected. A workaround in your mod can stay, but mention it in
  the issue.
- **Found a security problem** (a mod escaping what the loader promises, an installer or update weakness)? Don't open
  a public issue. Follow [SECURITY.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/SECURITY.md).

## Where things are

| What | Where |
|---|---|
| Mods | `<game>/Mods/<ModId>/` (next to the `PUKEY_GODDESS_SHOT_TRICK` folder) |
| Loader log | `<game>/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/PandemoniumLoader.log` (rewritten every start) |
| Loader settings | `.../PandemoniumLoader/config/state.json` |
| Switch files | `.../PandemoniumLoader/no-lua`, `perf`, `selftest` (create an empty file to turn one on) |
| Getting started | [docs/MODDING.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md) |
| One guide per API area | [docs/api/](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/README.md) |
| Every class, field and function | [api/types/](https://github.com/FieryWolfLevi/Pandemonium/tree/main/api/types) (LuaLS annotations), also on the [website](https://fierywolflevi.github.io/Pandemonium/reference/index.html) |
| What has been tested in the game | [docs/GAME_SYSTEMS.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/GAME_SYSTEMS.md) |
| Finding game asset paths | [docs/ASSET_EXPORT.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/ASSET_EXPORT.md) |
| Hooks and reflection | [docs/LOW_LEVEL_MODDING.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/LOW_LEVEL_MODDING.md) |
| Example mods | [examples/](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples): NewDrinks (data, art, events), SkipIntro (small, settings), Ultrawide (widgets, camera, performance), PanelLab (panel backgrounds, colours, frames) |

## Making a mod, step by step

1. **Pick the closest example** and copy it: MyMod for an F6 greeting, SkipIntro for a script with settings, NewDrinks for custom
   content, Ultrawide for UI and camera work, PanelLab for panel backgrounds, frames and themed controls.
2. **Write `mod.json`.** The folder name must equal `id`. Declare the API range you need and the
   game version you tested (`"game"`). Optional: `settings`, `dependencies`, `loadAfter`, `loadStage` (`"ready"`
   default, `"early"` opt-in), `saveNamespace`, `icon`, `touchesSave` (set it if you change save data; the loader then
   backs up the saves), `license`, `update`. All fields are in
   [docs/MODDING.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#modjson); `api/mod.schema.json` validates the file.
3. **Set up autocomplete.** Point lua-language-server at `api/types` (the SDK in each release has a ready
   `.luarc.json`). Fix every warning it shows; wrong field names are the most common bug.
4. **Check the status of each API you use** in the table in [docs/MODDING.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#api-areas).
   *Tested in game* means observed on a specific build. *Partly tested* names what worked.
   Check errors from experimental APIs. `Mod.enum` and `GetEnum` are read-only; unknown names return `nil, err`.
5. **Start small & iterate fast.** Get one visible effect working (a toast, a log line) before adding more. Set
   `"debug": true` in `config/state.json` to enable **`Ctrl+R` hot reload** for Lua and data changes (`.pak` and
   `loadStage: "early"` edits still require a restart).
6. **Read the log after every run.** Search for `[YourModId]`, `ERROR`, `WARN`, `SLOW` and `PERF`.
7. **Test with other mods enabled** and with your mod switched off and on again in the Mods menu.
8. **Check and release.** In a generated workspace run `./check-mod.sh mods/<id>` to check the folder
   statically (no game launch and no proof of live behaviour), then `./build-zip.sh mods/<id>` to preview
   and build `<id>-<version>.zip` plus `SHA256SUMS` with a short release description. Packaging is blocked
   while errors remain. Extract the ZIP **directly into `<game>/Mods/`** (do not create a subfolder first);
   the ZIP already has one `<id>/` root and yields `<game>/Mods/<id>/mod.json`. Build ZIP excludes local
   state, saves, logs, workspace references, SDK/reference exports and links outside the mod folder, while
   shared `pndm pack`/`.pndmignore` rules exclude dotfiles and old ZIP/SHA256SUMS and keep author defaults.
   Project/workspace/current-folder installer binaries are never run automatically; put a trusted
   PandemoniumInstaller in an absolute trusted `PATH` directory outside cwd/workspace/project (relative/empty
   PATH entries and aliases into those folders are ignored), set `PANDEMONIUM_PNDM`/`PNDM_BIN`, or pass
   `--pndm /path/to/PandemoniumInstaller` (explicit opt-ins are preserved) to use `pndm validate`/`pndm pack`. Without it the bundled
   packer uses the same flat conventions and Build ZIP adapts both to the rooted share ZIP.

## The API at a glance

Your `main.lua` runs once at startup in its own environment, with a `Mod` table and the standard Unreal scripting
globals (`RegisterHook`, `FindFirstOf`, `FindAllOf`, `NotifyOnNewObject`, `ExecuteInGameThread`, `RegisterKeyBind`,
`Key`, `FText`, ...). Errors in your callbacks are caught, logged with your mod id, and never reach other mods.

| Area | Main calls | Guide |
|---|---|---|
| Basics | `Mod.id/name/version/dir`, `Mod.apiVersion`, `Mod.require`, `Mod.onTitleScreen` | [MODDING](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#the-lua-api) |
| Settings and data | `Mod.config.get/set`, `Mod.onConfigChanged`, `Mod.data.get/set/flush`, `Mod.lang.t` | [MODDING](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#utility-api) |
| Logging | `Mod.log`, `Mod.log.info/warn/error/debug` | [MODDING](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#modlog) |
| Timers and keys | `Mod.timer.after/every/nextFrame`, `Mod.keys.bind/fromSetting` | [MODDING](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#modtimer-callbacks-run-on-the-game-thread) |
| Hooks and objects | `Mod.hook`, `Mod.onObject`, `Mod.safe.*`, `Mod.find/findAll/findByName/isValid`, `Mod.findWhenReady`, `Mod.reflect.get/set` | [hooks](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/hooks.md), [objects](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/objects.md) |
| Other mods | `Mod.events.emit/on`, `Mod.export`, `Mod.import`, `Mod.effects.*`, `Mod.loader.*` | [MODDING](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#modevents-modexport-modimport) |
| Game state, battle & minigames | `Mod.game.state()`, `Mod.game.on(event, fn)`, `Mod.game.addCoins/setCoins`, `Mod.battle.*`, `Mod.game.minigames.*` | [MODDING](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#modgame-api), [game phases](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/game_phases.md) |
| Drinks, cards, rules | `Mod.addDrink`, `Mod.nextDrinkModifier`, `Mod.addCard`, `Mod.addRule`, `Mod.game.drinks.*`, `Mod.game.tricks.*`, `Mod.game.rules.*`, `Mod.game.famRules.*` | [drinks](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/game_drinks_ext.md), [cards](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/game_cards_ext.md), [Femme rules](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/fam_rules.md) |
| Souls, player, coins | `Mod.addSoul`, `Mod.game.souls.*`, `Mod.game.player.*`, `Mod.ui.confirmSpend` | [souls and economy](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/souls_economy.md) |
| UI & status | `Mod.ui.toast/panel/message/subtitle/overlay/banner/confirm/confirmSpend/spendPrompt/choiceModal/settingsPanel`, `Mod.ui.title.*`, `Mod.status.*` | [UI widgets](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/ui_widgets.md) |
| Assets and media | `Mod.assets.texture/replace/restore`, `Mod.audio.*`, `Mod.media.*`, `PndmAudio.*` | [assets](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/assets.md), [media](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/media.md), [native audio](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/audio_native.md) |
| Text and dialogue | `Mod.text.get/find/registerBundle`, `Mod.dialogue.*` | [text](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/text.md), [dialogue](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/dialogue.md) |
| Runs, modes, storage & progress | `Mod.run.*`, `Mod.route.*`, `Mod.modes.*`, `Mod.storage.*`, `Mod.trophies.*`, `Mod.counters.*`, `Mod.endings.*`, `Mod.random.*` | [lifecycle](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/lifecycle.md), [route](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/route.md), [trophies](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/trophies.md) |
| World, cutscenes, anims & VFX | `Mod.world.*`, `Mod.cutscene.*`, `Mod.anim.*`, `Mod.fx.*`, `Mod.input.*`, `Mod.console` | [world](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/world.md) |
| Developer tools | `Mod.debug.*` (including `Mod.debug.inspector`, `Mod.debug.profiler`), `Mod.enum` | [debug](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/debug.md), [enums](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/enums.md) |

Game events tested in the game: `gameStart`, `turnStart`, `roundChange`, `coinsChanged`, `dialogue` (return a string
to replace the line), `drink`, `trickUsed`, `lifeLost`, `levelChange`, `reroll`.

```lua
-- A typical small mod: a hotkey from the mod's settings, a game event and saved data.
Mod.keys.bind("hotkey", function()
    local state = Mod.game.state()
    Mod.ui.toast(("Coins: %s"):format(tostring(state and state.coins)))
end)

Mod.game.on("drink", function(info)
    if info.who == "player" then
        Mod.data.set("drinks", Mod.data.get("drinks", 0) + 1)
    end
end)
```

## Rules for touching the game

These come from crashes and dead ends, so follow them.

- **Check `obj:IsValid()` before reading any object property.** Reading through a null object crashes the game, and
  `pcall` cannot catch it.
- **Do engine work on the game thread.** Hooks, timers, key binds and `Mod.onObject` callbacks already run there; from
  anywhere else use `ExecuteInGameThread` or `Mod.timer.nextFrame`.
- **Never call `BCS_DrinkerStatusComponent:Drink` yourself:** it crashes. Use `Mod.game.on("drink")`.
- **Hooks also fire for functions you call from Lua.** Guard against re-entering your own hook.
- **Object parameters of a hook are only readable in the pre callback.**
- **Blueprint classes load late** (with the title screen or the battle). Use `Mod.findWhenReady` or `Mod.onObject`,
  or retry `Mod.hook` on a timer until it succeeds, instead of failing at startup.
- **`FindFirstOf` can return a template or an unused instance.** When several exist, pick the live one (for widgets,
  the one that is visible or bound in its parent).
- **The battle copies game data.** `Start` duplicates the rule and drink assets, so patch the originals before a
  battle and re-apply when it starts (`Mod.game.drinks` and `rules` already do this). Write a changed drink value to
  every drink asset with that id.
- **Arrays can't be assigned whole** (`obj.Array = other`); add elements one at a time.
- **Text fields are `FText`:** `obj.Field = FText("text")`. Literal text is not translated; use `Mod.lang` for your
  own strings. The game's localisation tables are read-only.
- **Custom drink and card ids must be 1000 to 99999.** Unlocked ids are saved, and the loader re-registers them every
  launch.
- **Undo what you change.** Keep the handles that `Mod.assets`, `Mod.hook` and `Mod.timer` return; the loader cleans
  them up when the mod is disabled, but your own reflection writes are yours to restore.
- **The game's Blueprints overwrite widget layouts.** Apply layout changes idempotently: read the current value
  back and re-apply when it differs, instead of remembering that you already applied it once.

## Keeping the game smooth

Lag in a mod almost always comes from repeated object searches or heavy work in something that runs every frame.

- **Don't search every frame.** `FindFirstOf`, `FindAllOf` and `StaticFindObject` walk the object table and can take
  hundreds of milliseconds. Look an object up once, cache it, and look again only when `IsValid()` fails.
- **React instead of polling.** `Mod.onObject(classPath, fn)` tells you when a new instance appears, and hooks tell you
  when something happens. If you must poll, use `Mod.timer.every` with an interval of 250 ms or more and stop the timer
  when you're done.
- **Keep hooks short** on functions the game calls often (ticks, `ProcessEvent`-heavy paths). Do the minimum there
  and defer the rest with `Mod.timer.nextFrame`.
- **Load and decode once.** Import textures and audio once and reuse them; `Mod.ui.overlay` already does this.

Finding the cause:

| Log line | Meaning |
|---|---|
| `SLOW <operation> <name> <ms>` | one engine call from Lua took more than 5 ms; the name tells you which lookup |
| `PandemoniumLoader WARN: tick work <ms> (...)` | Pandemonium's work in one frame took more than 8 ms |
| `M6 Lua watchdog: ... has run for >2s` | one Lua callback has been running for over two seconds |
| `PERF top: <op> n=<count> ms=<total>` | with the `perf` switch file: the costliest operations of a slow second |

Create an empty `perf` file in `.../PandemoniumLoader/` to also get `perf.csv`: one row per second with frame time,
Pandemonium's share, and the time spent in hooks, timers and object notifications.

## Debugging

- **Hot reload (`Ctrl+R`) & debug logs.** Set `"debug": true` in `config/state.json` to enable `Mod.log.debug` output
  and `Ctrl+R` hot reload for Lua/data changes (the loader validates syntax/JSON before tearing down and runs full
  cleanup on reload).
- **Inspect live objects & performance.** Use `Mod.debug.dump` / `Mod.debug.inspect`, `Mod.debug.inspector` (live snapshot,
  diff, watch), `Mod.debug.profiler` (per-mod timings), and `Mod.loader.conflicts()` to spot hook/registration clashes, or
  export the game's assets ([docs/ASSET_EXPORT.md](https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/ASSET_EXPORT.md)).
- **Check returns.** Most calls return `nil, err` or `false, err` instead of throwing; log `err`.
- **Isolate.** Disable other mods, or create the `no-lua` file to start the game without any Lua mods.
- **Say what you observed.** In READMEs and issues, keep "works in the game" apart from "should work": name the
  game build and what you saw in the game or the log.
