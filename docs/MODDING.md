<p align="center"><img src="../brand/wordmark-api.svg" alt="Pandemonium API" width="360"></p>

# Writing mods for PandemoniumLoader

> **Trust model.** Mods are trusted code. A mod's Lua runs with the full Lua standard library
> (`io`, `os`, `package`, ...) and the same rights as the game and the user. The per-mod
> environment exists only to keep each mod's globals separate; it is not a sandbox. Only install
> mods from authors you trust.

A mod is a folder in `Mods/` next to the game's `PUKEY_GODDESS_SHOT_TRICK` folder (in the game install folder).
It can contain Lua scripts, Unreal content paks, or both. Mods appear in the **Mods** menu on the title screen,
where players can enable/disable them and edit their settings.

## Your first mod

With the loader installed, open **Mods → Open Mods folder** on the title screen, then close the game.
[Download the starter ZIP](https://fierywolflevi.github.io/Pandemonium/MyMod.zip) and extract the
`MyMod` folder there, or create the two files below in a plain text editor. On Windows, show file
extensions so the files don't end in `.txt`. You don't need a separate Lua installation.

**`Mods/MyMod/mod.json`** identifies the mod and gives the player a key setting.

```json
{
  "format": 1,
  "id": "MyMod",
  "name": "My Mod",
  "version": "1.0.0",
  "api": "1.x",
  "game": "1.0.2",
  "lua": "main.lua",
  "settings": [
    { "key": "hotkey", "label": "Greeting key", "type": "key", "default": "F6" }
  ]
}
```

**`Mods/MyMod/main.lua`** runs when the loader starts the mod. The function inside
`Mod.keys.bind` runs later, each time the player presses the chosen key.

```lua
Mod.log("Ready")

Mod.keys.bind("hotkey", function()
    Mod.ui.toast("Cheers!")
end)
```

Start the game. Check that **My Mod** is on in **Mods**, restart if prompted, close the menu and press
**F6**. A **Cheers!** notification should appear. Change the message inside the quotes, save, restart
and try again. The two occurrences of `hotkey` connect the setting to the Lua callback.

Want autocomplete? See the [editor setup](../api/README.md). For more ideas, browse the
[API guides](api/README.md) or go straight to [testing and sharing](#test-and-share).

## Test and share

- **Missing from Mods?** Check for `Mods/MyMod/mod.json`, not `Mods/MyMod/MyMod/mod.json`.
  The folder name and `id` must match, including case. Use double quotes in JSON and no trailing commas.
- **Listed but nothing happens?** Search `PandemoniumLoader.log` (path below) for `[MyMod]`, `Ready`,
  `WARN` and `ERROR`. Check the greeting key in settings; restart after rebinding. If using a workspace,
  copy your latest files into the game again. The loader reads the installed copy.
- **Faster edits:** with the game closed, set `"debug": true` in the loader's existing `config/state.json`
  and restart. Look for `hot reload: Ctrl+R keybind active`. Use **Ctrl+R** for ordinary Lua/data edits.
  Restart for early-loading scripts, pak changes or a restart prompt.
- **Before sharing:** choose a unique folder name and matching `id`, set the display name and version,
  and test your ZIP in a clean folder. Zip the **mod folder** with its scripts, manifest and original
  assets. Leave out `config.json`, `data.json`, logs, editor files and private game exports.

## Folder layout

```
Mods/
  MyMod/
    mod.json              required
    main.lua              optional entry script (default name; see "lua" below)
    paks/                 optional: X.pak + X.utoc + X.ucas
    config.json           written by the loader: the player's current settings
    anything_else.lua     modules you load with Mod.require("anything_else")
```

The loader keeps its own files (state, cache, logs, update staging and switch markers) in
`PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/`, next to the runtime DLL, so `Mods/`
contains only mods and their data:

```
PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/
  Scripts/                     loader Lua modules
  PandemoniumLoader.log        run log (truncated every start)
  config/state.json            enabled flags, load order, loader settings
  cache/offsets.json           engine offsets keyed by executable hash
  cache/fsindex.txt            startup shallow snapshot of Mods/ and Content/Paks/~mods (deeper folders use the native directory listing)
  update/pending/              verified, staged self-update
  update/previous/             rollback copy of the last update
  update/boot-ok               boot-success marker
  update/denylist              versions the shim will not offer again
  crash/                       crash diagnostics
  install.json                 installer manifest
  debug, perf, no-lua, ...     optional switch/marker files
  perf.csv                     frame-time attribution
```

The folder name must equal the `id` in `mod.json`. Mods may also keep `data.json` (written by `Mod.data`) and
`lang/<code>.json` (read by `Mod.lang`).

## mod.json

Start with the [working manifest](#your-first-mod). `version` is your mod's version.
`api` is the range of **mod API** versions your mod supports, independent of the loader release number.
If you use newer features, narrow the range to match the API you need.

| Field | Required | Notes |
|---|---|---|
| `format` | yes | always `1` |
| `id` | yes | letters, digits, `_`; must equal the folder name |
| `name`, `version` | yes | text |
| `api` | recommended | semver range of the **mod API** your mod needs: `^1.0`, `~1.1`, `>=1.1`, `1.1.0`, `1.x`, or several joined by spaces (`>=1.1 <2`). Not satisfied by the loader's `Mod.apiVersion`: the mod is not loaded (state `error`, "needs mod API ^2.0, loader has 1.x"). Missing: warning "no api declared", treated as `^1.0` |
| `game` | no | game version the mod was tested on (`"1.0.2"`). A different running game version still loads the mod but shows a warning (newer: "may break"; older: "may not work") |
| `author`, `description` | no | text |
| `icon` | no | relative path of a square PNG (128x128 recommended) shown in the Mods menu. If omitted, `icon.png` is used when it exists; otherwise a placeholder with the mod's initial is shown |
| `lua` | no | relative path of the entry script. If omitted, `main.lua` is used when it exists |
| `paks` | no | `false` ignores the `paks/` folder; otherwise paks are detected automatically |
| `dependencies` | no | mod ids that must be enabled and load without error; they run first |
| `loadAfter` | no | optional mod ids that should load first when present and enabled |
| `loadStage` | no | `"ready"` by default; `"early"` runs during startup and requires a restart for edits |
| `saveNamespace` | no | namespace for [persistent storage](api/storage.md); defaults to the mod id |
| `settings` | no | array of [settings](#settings) shown in the Mods menu |
| `update` | no | `{ "github": "owner/repo", "asset": "Mod-*.zip" }` or `{ "url": "https://..." }`; exactly one of the two forms |
| `homepage`, `issues` | no | `https://` project / issue-tracker URLs |
| `license` | no | SPDX id or short name, e.g. `MIT` |
| `authors` | no | array of names (`author` still works) |
| `touchesSave` | no | `true` if the mod changes save data; the loader copies the `*.sav` files to `<Win64>/PandemoniumLoader/savebackup/<timestamp>/` before the mod runs for the first time |
| `permissions` | no | reserved capability names such as `["network"]`; informational for now |

Details on these fields, the data-conflict report and the save backup: [docs/api/loader.md](api/loader.md).

A mod with an invalid manifest is listed in the menu as **error** with the reason, and never affects other mods.

### Settings

Each entry: `key` (letters/digits/`_`), `label`, optional `description`, `type`, `default`.

| type | extra fields | value |
|---|---|---|
| `bool` | | `true`/`false` |
| `number` | `min`, `max`, `step` | values are clamped to min/max and snapped to `step` |
| `choice` | `choices` (array of strings) | one of the choices |
| `key` | | name of a `Key` table member, e.g. `"F6"`, `"NUM_ONE"`; unknown names are rejected |
| `string` | `maxLength` (default 256) | text |

Invalid values in `config.json` are ignored (the default is used) and logged.

## The Lua API

`main.lua` runs once at startup, if the mod is enabled, in its own environment. The standard Unreal scripting globals
work (`RegisterHook`, `FindFirstOf`, `ExecuteInGameThread`, `RegisterKeyBind`, `Key`, `FText`, ...), and global variables
you create stay private to your mod. You also get `Mod`:

| Member | Description |
|---|---|
| `Mod.id`, `Mod.name`, `Mod.version` | from the manifest |
| `Mod.apiVersion` | the loader's mod API version (a semver string); equals `Mod.game.apiVersion` |
| `Mod.dir` | mod folder, relative to the game's working directory, ends with `/` |
| `Mod.log(fmt, ...)` | `string.format`-style; writes `[MyMod] ...` to the loader log. Also `Mod.log.info/warn/error/debug` (see below) |
| `Mod.config.get(key)` | current value of a setting (default if never changed) |
| `Mod.config.set(key, value)` | validate + save; returns `true` or `false, err`. Does not call your own `onConfigChanged` |
| `Mod.onConfigChanged(fn)` | `fn(key, value)` after the player edits a setting in the menu |
| `Mod.onTitleScreen(fn)` | `fn(widget)` each time the title screen (`WB_Title_C`) is constructed |
| `Mod.require(name)` | loads `name.lua` from your folder (cached; `name` may contain `/`) |
| `Mod.key(settingKey)` | **deprecated** alias of `Mod.keys.fromSetting` (removed in 2.0) |

Errors thrown by `main.lua` or any callback are caught, logged with your mod id, and mark your mod as **error**.
Other mods keep working.

```lua
Mod.log("hello %s", Mod.name)

Mod.onTitleScreen(function(w)
    if not w:IsValid() then return end
    w.Version:SetText(FText("My build"))
end)

Mod.onConfigChanged(function(key, value)
    Mod.log("%s -> %s", key, tostring(value))
end)

Mod.keys.bind("hotkey", function() Mod.log("pressed") end)
```

### Rules that save you crashes

- Check every UObject with `:IsValid()`; lookups can return an invalid object instead of `nil`.
- Touch UObjects only on the game thread. The native loader runs key bindings, delays and repeating timers on the game tick. `ExecuteInGameThread` queues work on that same thread.
- Keep callbacks short. A timer or coroutine can split a loop across frames, but a long operation between yields can still freeze the game. There is no background Lua worker API in this build.
- Release [hooks](api/hooks.md) and key bindings with their handles when finished. Disabling a mod can still require a restart because other registrations and engine changes can persist. Read settings inside callbacks so changes apply live.
- Never hook `PlayerController:ClientRestart` in this game.
- Objects you create from Lua can be garbage collected; parent them into a widget tree.

## Enabling, disabling, load order

State is stored in `<Win64>/PandemoniumLoader/config/state.json`: `{ "enabled": {"MyMod": true}, "order": ["MyMod"] }`. New mods start
enabled. Edit `order` to change load order (dependencies always load before the mods that need them).
Enabling a Lua mod in the menu runs it immediately; disabling it needs a restart.

## Content paks

Put IoStore output in `MyMod/paks/`. **All three files are required**: `X.pak`, `X.utoc`, `X.ucas`
(a set missing one is skipped with a warning). At startup (and on enable/disable) the loader copies each complete set
to `Content/Paks/~mods/PNDM_<id>_<name>_P.pak/.utoc/.ucas` and deletes `PNDM_*` files of disabled or removed mods.
It never touches other files in that folder.

Each staged file has a `.pndmsig` sidecar containing a full-content `v2` digest (`v2:<size>:<hash>`) of the source.
Every launch hashes the whole source set to compare with that sidecar and also hashes the staged destination bytes,
so an edit anywhere in a source file is detected even when its length and timestamps did not change (for example one
byte at offset 128 KiB in a 256 KiB triple member), and a same-size damaged destination is repaired even when its sidecar
still matches the source. An interrupted A-to-B copy whose source was reverted to A is likewise detected and repaired.
Unchanged, verified sets are not re-copied: their destination files are left untouched and stay current. Missing or
old-format sidecars are re-copied once. A source read, destination read, copy or sidecar failure is never marked current;
the failed set is removed and retried on the next launch, while other mods' paks and unrelated files are left alone.

The engine mounts paks only at startup, so any staged pak change needs a restart (the menu tells the player). After an
edit, the next launch stages the new bytes under the same `PNDM_*` names without renaming or toggling the mod, and the
launch after that skips copying again. Restart the game once more to mount the staged pak in UE.

Building a pak with the UE 5.8 editor (project matching the game's `Bacchus` paths):

1. Create your assets under the same `/Game/...` paths you want to replace or add to.
2. Project Settings > Packaging: enable *Use Io Store*, *Generate Chunks*; cook the content.
3. Package (or run UnrealPak with `-Zen`/IoStore options such as `-cooked -iostore`) so the output contains
   `.pak`, `.utoc` and `.ucas`; chunk and name them `MyContent.*`.
4. Copy all three into `MyMod/paks/`.

For examining cooked game assets and confirming content paths, see the local [asset export workflow](ASSET_EXPORT.md).
For an author-side cooking workflow (a draft; in-game mounting is not confirmed yet), see the [content pak cooking guide](PAK_COOKING.md).
For hooks, reflection and low-level reference edits, see the [low-level Lua and reflection guide](LOW_LEVEL_MODDING.md).
For example, the Hellmouth bottle texture is `Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png`;
its game content path is `/Game/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010`.

## Utility API

Everything here is pcall-safe: callbacks that throw are logged as `[MyMod] ...` (hook errors are rate limited) and never
reach other mods. When a mod is **disabled**, the loader removes its hooks, object listeners and key binds and cancels its timers.

### Mod.log
`Mod.log(fmt, ...)` still works. `Mod.log.info/warn/error(fmt, ...)` add levels; `Mod.log.debug` prints only when
`"debug": true` is set in `<Win64>/PandemoniumLoader/config/state.json`. Formatting never throws (bad formats fall back to joined text).

### Mod.timer (callbacks run on the game thread)
| Call | |
|---|---|
| `Mod.timer.after(ms, fn)` | run once; returns a handle |
| `Mod.timer.every(ms, fn)` | repeat (minimum 10 ms) until `handle:cancel()`; the next tick is scheduled after `fn` ran |
| `Mod.timer.nextFrame(fn)` | run `fn` on the game thread as soon as possible |

Handles have `handle:cancel()` and `handle:isActive()`.

### Mod.keys
| Call | |
|---|---|
| `Mod.keys.bind(keyOrSettingKey, fn, {ctrl=,shift=,alt=})` | `keyOrSettingKey` is a `Key` name (`"F6"`) or the id of one of your `key` settings. Returns a handle (`handle.signature`, `handle.unbind()`) or `nil, err`. The handler runs on the game thread. If another enabled mod binds the same combination, both mods get a log warning. The bind is fixed at registration: a setting changed later applies after a restart |
| `Mod.keys.fromSetting(settingKey)` | the `Key` enum value of a `key` setting, or `nil` |

`unbind()` calls `UnregisterKeyBind`: the bind stops firing and the combination is freed in the conflict check. Disabling the
mod unbinds all of its keys.

### Hooks and objects
| Call | |
|---|---|
| `Mod.hook(path, pre, post)` | `RegisterHook` wrapper; `pre`/`post` optional (not both nil). Returns `{path, id, ids, unhook(), isActive()}` or `nil, err` (e.g. function not loaded yet). Callbacks receive the hook context as an extra last argument (see [hooks](api/hooks.md)) |
| `Mod.hook(path, {pre=, post=, block=})` | options form. `block = true` skips the original function; `block = fn(self, ..., ctx)` skips when it returns true |
| `Mod.onObject(classPath, fn)` | `NotifyOnNewObject` wrapper, `fn(obj)` per new object. Returns `{classPath, id, unhook(), isActive()}` or `nil, err` |
| `Mod.find(className)` | first valid object or `nil` |
| `Mod.findAll(className)` | array of valid objects (empty if none) |
| `Mod.findByName(name, className?)` | with `className`: first valid object of that class whose short or full name equals `name`; without: `StaticFindObject(name)` (needs a full path) |
| `Mod.isValid(obj)` | `true` only for a live UObject |

### Mod.data
Per-mod persistent key/value store in `Mods/<id>/data.json` (separate from the player's `config.json`).
`get(key, default)`, `set(key, value)` (JSON-encodable values; returns `true` or `false, err`), `delete(key)`, `all()`,
`clear()`, `flush()`. Writes are debounced (about 1 s); call `flush()` when you need it on disk right now.

### Mod.events, Mod.export, Mod.import
- `Mod.events.emit("ping", ...)` publishes `"<YourId>:ping"` (you can only emit your own events). Returns the number of handlers run.
- `Mod.events.on("OtherMod:ping", fn)` subscribes (`on("ping", fn)` means your own event); returns an `off()` function.
- `Mod.export(tbl)` publishes your API; `Mod.import("OtherMod")` returns it, or `nil, reason`. `OtherMod` must be in your
  `dependencies` (so it already ran) and enabled.

### Mod.util
`deepCopy`, `merge(base, over)` (new table, deep), `clamp`, `lerp`, `round(x, decimals)`, `trim`, `split(s, sep)` (plain
separator), `startsWith`, `endsWith`, `keys`, `values`, `contains`, `format(fmt, ...)` (never throws),
`json.encode/decode/array`, `random(seed)` returning a generator with `:next()` (0..1), `:int(a, b)`, `:pick(list)`
(same sequence on every platform).

```lua
-- run
local bounded = Mod.util.clamp(5, 0, 3)
assert(bounded == 3)
```

### Mod.lang
`Mod.lang.t(key, args?)` looks the key up in `lang/<code>.json` of your folder (flat `{"key": "text"}`; `{1}`, `{name}`
placeholders are filled from `args`) for the current language (`ja-JP` tries `ja-jp`, then `ja`), then `en`, then returns the key.
`Mod.lang.current()` is the game's language if detectable (else `"en"`); `Mod.lang.set("de")` overrides it.

### Version info
`Mod.gameInfo()` returns `{version, build, source}`: the game version from the title screen's `Ver.x.y.z` text
(`source = "title"`), the cached value from the last run before the title appears (`"cache"`), and the Steam build id.

### Cookbook

```lua
-- 1. a periodic check that survives errors
local h = Mod.timer.every(2000, function()
    local pc = Mod.find("BCS_PlayerController")   -- adjust to a real class
    if pc then Mod.log.debug("controller found") end
end)

-- 2. a hotkey with a modifier, remembered between runs
Mod.keys.bind("F7", function()
    local n = Mod.data.get("presses", 0) + 1
    Mod.data.set("presses", n)
    Mod.ui.toast(Mod.lang.t("pressed", { n }))
end, { ctrl = true })

-- 3. react to objects and talk to another mod
Mod.onObject("/Script/Engine.CameraComponent", function(cam) Mod.log.info("camera spawned") end)
local lib = Mod.import("MyLibMod")                -- listed in "dependencies"
if lib then lib.doThing() end
Mod.events.on("MyLibMod:ready", function() Mod.log("lib is ready") end)
```

## API areas

Browse the [topic guides](api/README.md) or [search the API reference](https://fierywolflevi.github.io/Pandemonium/reference/index.html). The status
column says how far a feature has been checked in the running game:

- **Tested in game**: observed working in the game.
- **Partly tested**: only the operations named have been observed in the game.
- **Experimental**: not yet confirmed in the game. Check return values and logs. A native engine call can
  still fail or crash even if the Lua code passes its tests.
- **Unavailable**: present in the API, but always returns "not supported yet".

Every module is loaded lazily and isolated: if one fails, the others (and your mod) keep working.

| Area | API | Status | Guide |
|---|---|---|---|
| Hooks | `Mod.hook`, `unhook()`, `ctx:skip()`, `ctx:setReturn()`, `Mod.hook(path, {block=})` | Partly tested: `Mod.hook` and `unhook`. Hook context and blocking are experimental | [hooks](api/hooks.md) |
| Object lookup and reflection | `Mod.find/findAll/findByName/isValid`, `Mod.onObject`, `Mod.findWhenReady`, `Mod.reflect.get/set` | Partly tested: `Mod.onObject`, `Mod.find`. The rest is experimental | [objects and reflection](api/objects.md) |
| Engine delegates | `BindDelegate(obj, "Prop", fn)`, `obj.Prop:Add/Remove/Clear` | Experimental | [delegates](api/delegates.md) |
| Enums | `Mod.enum(name)`, `Mod.enum.name/value/entries`, `GetEnum` | Read-only; unknown names return `nil, err` | [enums](api/enums.md) |
| Soft object properties | `Pndm.SoftObject` userdata (`:ToString()`, `:Get()`, `:Load()`) | Experimental | [soft objects](api/soft_objects.md) |
| Reflection dump | `Mod.debug.dump/inspect/classOf/functions` (developer tool) | Experimental | [debug](api/debug.md) |
| Battle phases and events | `Mod.game.phase()`, events `phase`, `alcoholChanged`, `cardTierChanged`, `ruleChanged`, `battleEnd`, `coinsChanged` source | Experimental | [game phases](api/game_phases.md) |
| Text tables | `Mod.text.get/find/entries/version/add/addFromFile/groups/currentLanguage` | Partly tested: reads. Writes need map-backed tables, which the game does not use | [text](api/text.md) |
| Dialogue and voices | `Mod.dialogue.add/addLine/say/replace/replaceLine/restoreLine/redirect/react/pool/subtitle/choice`, `drinks.add{reaction=}` | Experimental | [dialogue](api/dialogue.md) |
| Audio and video | `Mod.audio.play/voice/playFile/replace/restoreAll/stopAll/list`, `Mod.media.replace/restore/list/skipIntro` | Partly tested: `Mod.audio.play`, voice mute and restore, video path redirect and restore | [media](api/media.md) |
| Assets | `Mod.assets.texture/replace/add/get/restore/restoreAll/replaceFromFolder` | Partly tested: PNG import, reversible texture swap, WAV add and restore | [assets](api/assets.md) |
| Object references (native) | `ImportTexture`, `ReplaceReferences`, `RestoreReferences`, `FindReferencers` | Partly tested: PNG import, replace and restore | [references](api/references.md) |
| Native audio | `PndmAudio.load/play/stop/stopAll/isPlaying/duration/setBusVolume/getBusVolume/available` | Partly tested: WAV loading | [native audio](api/audio_native.md) |
| Drinks | drink `onConsumed`, `alcohol(ctx)`, `tp`, `pool`, `cards`, localized names, `Mod.game.on("reroll")`, `Mod.game.on("lineup")` | Partly tested: custom drinks, `onConsumed`, dynamic alcohol, reroll (NewDrinks) | [drink additions](api/game_drinks_ext.md) |
| Script cards, tokens, levels | `tricks.add{onUse=}`, `tricks.addToken`, `Mod.game.levels.*` | Experimental | [cards and levels](api/game_cards_ext.md) |
| Femme rules and AI | `Mod.game.famRules.*` including `everyGlasses/everyTurns/everyRounds` triggers, `Mod.game.fam.*` | Experimental | [Femme rules](api/fam_rules.md) |
| Souls, player, coins | Permanent-soul drink unlocks; `Mod.game.player.getCoins/addCoins/setCoins`; `Mod.ui.confirmSpend{cost=...}` | Partly tested: coins and `confirmSpend` | [souls and economy](api/souls_economy.md) |
| Run lifecycle and coin sources | `Mod.run` / `Mod.route` reset on new game, game over and endings; events `bunny`, `soulAcquired` | Experimental | [lifecycle](api/lifecycle.md) |
| World, FX, console | `Mod.world.*`, `Mod.world.light`, `Mod.world.fog`, `Mod.fx.motionBlur`, `Mod.console(cmd)` | Experimental | [world and motion blur](api/world.md) |
| UI widgets | `Mod.ui.toast/panel/subtitle/banner/message/confirm/confirmSpend/spendPrompt/choiceModal/settingsPanel/overlay`, `Mod.ui.title.*` | Partly tested: `toast`, `overlay`, `confirmSpend` | [UI widgets and coin spending](api/ui_widgets.md) |
| Trophies and routes | `Mod.trophies.*`, `Mod.route.*` | Tested (pure Lua, no game access) | [trophies](api/trophies.md), [route](api/route.md) |
| Endings and modes | `Mod.endings.list/get/on/add`, `Mod.modes.*` | `Mod.endings.trigger` handles custom definitions only; vanilla ending detection is experimental | [endings](api/endings.md), [modes](api/modes.md) |
| Persistent storage | `Mod.storage.open/namespace/list/delete` | Tested: versioned JSON stores, `saveNamespace` isolation, schema migrations | [storage](api/storage.md) |
| Loader metadata | extra `mod.json` fields, data-conflict report, save backup | Tested (loader only) | [loader](api/loader.md) |

Data-conflict report: when two enabled mods register the same drink, card, rule, soul, text key or key bind, the Mods menu
shows a warning on both (the first registration wins).

## Assets, audio and voice lines

Images, audio, videos and text can be replaced from loose files in the mod folder, with no `.pak` needed.


- `Mod.assets.replace(target, file, opts)` looks at the extension of `file`. Images go through the native `ImportTexture`
  and `ReplaceReferences` (every object that points at the original texture is rewritten, new holders are re-scanned with a
  throttle); audio goes to `Mod.audio.replace`; `.mp4` to `Mod.media.replace`. JSON text writes via `Mod.text` require map-backed tables, which the game does not use.
  The handle (`handle:restore()`, `handle:isActive()`) undoes it; `Mod.assets.restoreAll()` undoes everything of the mod and
  runs automatically when the mod is disabled.
- Cooked-only types (meshes, animations, blueprints, `.uasset`) cannot be replaced at runtime and return an error that
  points at a content pak (see "Content paks").
- Audio files play through `PndmAudio` (needs a working audio device; `PndmAudio.available()` tells). Voice lines: a text key
  or a `/Game/Bacchus/Audio/Voice/...` SoundWave is muted, and your file plays when the line is shown.
- Two mods cannot replace the same target: the second call returns `nil, "asset '...' is already used by ..."`.

```lua
-- replace a drink icon from a PNG in the mod folder, undo it on demand
local h, err = Mod.assets.replace("/Game/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010", "art/hellmouth.png")
if not h then Mod.log.warn("icon replace failed: %s", tostring(err)) end

-- a voiced line
Mod.dialogue.addLine{ key = "MYMOD_HELLO", text = { en = "Welcome back." }, voice = "voice/hello.ogg" }
Mod.dialogue.say("MYMOD_HELLO")

-- per-run data that resets on a new game, a zero-lives game over and every ending
Mod.run.onReset(function(ctx) Mod.log("run reset: %s %s", ctx.reason, tostring(ctx.endingId)) end)
Mod.game.on("bunny", function() Mod.log("bunny interaction") end)
```

## Security

Mods run with the user's rights and are not sandboxed. Do not ship obfuscated code, and declare in your mod's
description what it does (files it touches, network access, programs it starts). Users decide to trust you based on that.

## Versioning and deprecation

- The loader's mod API follows **semver** (`Mod.apiVersion`): minor releases only add; breaking changes
  only come with a new major. Declare what you need with `"api"` in `mod.json`; a mod whose range is not satisfied is not loaded.
- A name that gets replaced is **deprecated, not removed**: it keeps working for at least one whole major version.
  The first use per mod logs a deprecation warning that names the replacement (for example `Mod.keys.fromSetting` for
  `Mod.key`), and the warning appears in the Mods menu next to the mod.
- Game updates: set `"game"` to the version you tested. A newer or older running game still loads the mod but shows a warning.
- Mods that never declare `api` get a warning and are treated as `^1.0`.

## Troubleshooting

- **Log file**: `<game>/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/PandemoniumLoader.log`. Search for `[Pandemonium]` and `[YourModId]`.
- Mod missing from the menu: the folder needs a `mod.json`; folders starting with `_` or `.` are ignored.
- State `error` with "Invalid mod.json": the message names the field. Common causes: `id` differs from the folder name, trailing commas, missing `version`.
- "dependency ... missing/disabled": install and enable the dependency, then re-enable your mod.
- Mod does nothing: no Lua file found (check `lua` in the manifest) or an error in `main.lua` (see the log).
- Pak mod has no effect: all three files present? Did you restart? Check `Content/Paks/~mods/` for `PNDM_*` files.
- Settings not saved: the folder must be writable; look for "could not write config.json" in the log.
- No Mods menu: the UI module is separate from the core; the log says "UI module not available" when it is missing. Mods still run.

## Mod.game API

Created by `api/game.lua`; pure logic in `api/game_defs.lua` and `api/game_events.lua` (unit-tested). Every call is
pcall-protected and returns `ok, err` (or `nil, err`) instead of throwing; problems are written to the log as `[game] ...`.
Game facts and what has been tested in the game: [GAME_SYSTEMS.md](GAME_SYSTEMS.md).

| Call | Purpose |
|---|---|
| `Mod.game.apiVersion` | same semver string as `Mod.apiVersion` |
| `Mod.game.loadData(rel)` | decode a JSON file of the mod folder |
| `Mod.game.drinks.add(def)` / `addFromFile("drinks.json")` | register custom drinks (`id>=1000, name`; optional `alcohol tp template special icon description onlyByTransform followsBartender ignorePerGlassEffects unlock`) |
| `Mod.game.drinks.modify(id, patch)` / `get(id)` / `list()` / `unlock(id)` | change/read the game's own drinks |
| `Mod.game.tricks.add(def)` / `addFromFile("cards.json")` | register custom cards (`id name template drawRate requiredAlcohol params rankParams description icon special unlock`) |
| `Mod.game.tricks.modify(id, patch)` / `list()` / `give(id)` | patch, list, hand a card to the player |
| `Mod.game.rules.set(name,v)` / `get(name)` / `clear(name)` / `names()` | house rules (values clamped) |
| `Mod.game.state()` | `{inGame, coins, level, round, lifePoints, alcoholMax, handLimit, difficulty, challenge, tricks, turn, player, fam}` |
| `Mod.game.addCoins(n)` / `setCoins(n)` | coin actions |
| `Mod.game.on(event, fn)` | subscribe; returns an unsubscribe function; handler errors are isolated |
| `Mod.assets.texture(path)` | PNG/JPG/BMP/TGA -> Texture2D, cached (the rest of `Mod.assets` is described under "Assets, audio and voice lines") |
| `Mod.ui.toast(text, seconds=4)` | on-screen notification (top right, stacks up to 5, works in battle and title). Failures only log |

Events tested in the game (see [game systems](GAME_SYSTEMS.md#8-tested-in-the-game)): `gameStart(state)`, `roundChange(index)`,
`turnStart(state)`, `drink({who="player"|"fam", drinks={{id,name,alcohol,tp}}})`, `coinsChanged(delta,total)`,
`dialogue(text,speaker)` (may return replacement text), `trickUsed(info)`, `lifeLost(state)`, `levelChange(level)` and
`reroll(state)`. Never call `DrinkerStatusComponent:Drink` yourself (crash).

Experimental events: `phase`, `alcoholChanged`, `cardTierChanged`, `ruleChanged`, `battleEnd`, `lineup` and
`coinsChanging`. `coinsChanged` also passes a third `source` argument. The extension tables `Mod.game.phase()`, `levels`,
`famRules`, `fam`, `souls`, `player` and `keys` are described in their guides; `drinks.add` / `modify` accept more fields
(`alcohol` as a function, `pool`, `cards`, localized `name`/`description`, `reaction`) and `tricks.add` accepts `onUse`.

Dialogue replacement: a `dialogue(text, speaker)` handler may return a new string; it is shown instead. Handlers chain in registration order.
