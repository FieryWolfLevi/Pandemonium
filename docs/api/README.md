<p align="center"><img src="../../brand/wordmark-api.svg" alt="Pandemonium API" width="360"></p>

# PandemoniumAPI guides

One guide per area of the `Mod.` API, with examples and notes on what has been tested in the game. Start with the
[modding guide](../MODDING.md) if you are new; for editor autocomplete see the [SDK](../../api/README.md).

Every class, field and function is listed in the annotations in [api/types](../../api/types); the website renders them
as the API reference.

For project-relative exported asset names used by `Mod.assets`, see the [asset export guide](../ASSET_EXPORT.md).

## Runnable example mods

Each major API group has a small runnable example under `examples/`. They use only documented APIs and rely on
owner cleanup (A5) so disabling or reloading the mod removes their handlers, registrations and reversible changes.

| API group | Example mods |
|---|---|
| Battle, drinks, souls and rules | [BattleSpeed](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/BattleSpeed), [GlassTools](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/GlassTools), [TrickAIHand](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/TrickAIHand), [NewDrinks](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/NewDrinks), [SoulsAndRules](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SoulsAndRules) |
| Text and dialogue | [TextPack](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/TextPack), [ChobiStory](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/ChobiStory) |
| UI and overlays | [NewDrinks](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/NewDrinks), [SandboxControls](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SandboxControls), [ChobiStory](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/ChobiStory) |
| Input and settings | [SandboxControls](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SandboxControls) |
| Effects and media | [NewDrinks](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/NewDrinks), [MediaSwap](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/MediaSwap) |
| Assets | [AssetSwap](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/AssetSwap), [NewDrinks](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/NewDrinks) |
| Game state and events | [RunTracker](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/RunTracker), [LocalBridgeOverlay](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/LocalBridgeOverlay) |
| Loader, update and developer tools | [LoaderInspector](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/LoaderInspector), [Ultrawide](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/Ultrawide) |

`MediaSwap`, `AssetSwap` and `LoaderInspector` also include live-only paths (audio/video playback, texture import,
game tree lookups and profiler output); their offline mock coverage is in `tests/test_examples.lua`.

## Handle types

Calls that own a reversible change return a typed handle. See [handle types](handles.md) for the full list of
`Pndm.*Handle` classes and their fields and methods.

## Runtime metadata and tables

These fields and tables are available on the live facade in addition to the guides above:

| Path | Meaning |
|---|---|
| `Mod.anim.apiVersion` | animation module API semver string |
| `Mod.hasFeature` | runtime feature check for older 1.4.0 loaders (`Mod.features.has`) |
| `Mod.requireFeature` | feature check returning an actionable upgrade message (`Mod.features.require`) |
| `Mod.assets.apiVersion` | asset module API semver string |
| `Mod.audio.apiVersion` | audio module API semver string |
| `Mod.media.apiVersion` | media module API semver string |
| `Mod.bridge.maxFrameBytes` | maximum local bridge frame size in bytes |
| `Mod.bridge.maxTopicBytes` | maximum local bridge topic size in bytes |
| `Mod.bridge.maxNamespaceBytes` | maximum namespaced bridge topic size in bytes |
| `Mod.debug.modId` | id of the mod owning the debug facade |
| `Mod.endings.event` | last ending event payload |
| `Mod.endings.headings` | ending heading table |
| `Mod.endings.vanilla` | vanilla ending definitions |
| `Mod.game.famRules.builtin` | built-in Femme rule ids |
| `Mod.game.famRules.events` | events accepted by `Mod.game.famRules.on` |
| `Mod.loadStage` | manifest load stage (`"ready"` or `"early"`) |
| `Mod.run.handlers` | reset handlers registered with `Mod.run.onReset` |
| `Mod.keys` | key binding table |
| `Mod.reflect` | reflection helpers (`Mod.reflect.get`, `Mod.reflect.set`) |
| `Mod.ui.title` | custom title screen helpers |
| `Mod.util` | shared data helpers (`Mod.util.json` etc.) |
| `Mod.util.json` | JSON encode/decode helpers |

## Returned handle types

Many APIs return small handle tables. Their LuaLS classes are listed below; the shared methods
also appear on the handle objects returned by the API call (for example `handle:restore()`,
`handle:isActive()`, `handle:stop()` or `handle:cancel()`). See the individual guides for the
fields and cleanup rules.

| Handle type | Returned by |
|---|---|
| `AnimationChainHandle` | `Mod.anim.chain` |
| `AssetHandle` | `Mod.assets.replace` |
| `AudioReplaceHandle` | `Mod.audio.replace` |
| `CutsceneHandle` | `Mod.cutscene.play` |
| `DialogueHandle` | `Mod.dialogue.add` |
| `DialogueInjectChoiceHandle` | `Mod.dialogue.injectChoice` |
| `DrinkModifierHandle` | `Mod.game.drinks.nextModifier` |
| `EffectHandle` | `Mod.effects.apply` |
| `ExtensionHandle` | `Mod.game.levels.extend` |
| `FindReadyHandle` | `Mod.findWhenReady` |
| `HookHandle` | `Mod.hook` |
| `InputActionHandle` | `Mod.input.bindAction` |
| `InspectorWatchHandle` | `Mod.debug.inspector.watch` |
| `InteractableHandle` | `Mod.world.addInteractable` |
| `KeyHandle` | `Mod.keys.bind` |
| `ObjectHookHandle` | `Mod.onObject` |
| `SafeHookHandle` | `Mod.safe.hook` |
| `SafePatchHandle` | `Mod.safe.patchProperty` |
| `SpawnedActorHandle` | `Mod.world.spawnActor` |
| `StorageHandle` | `Mod.storage.open` |
| `TextBundleHandle` | `Mod.text.registerBundle` |
| `TimerHandle` | `Mod.timer.after` |
| `UITitleHandle` | `Mod.ui.title.customize` |

| Page | Topic |
|---|---|
| [achievements](achievements.md) | Vanilla Steam achievement guard (`Mod.achievements`) |
| [anim](anim.md) | Animation montages |
| [assets](assets.md) | Assets (`Mod.assets`) |
| [audio_native](audio_native.md) | Native audio |
| [battle](battle.md) | Battle controls, Chaos exclusion, and max intoxication (`Mod.battle`) |
| [compatibility](compatibility.md) | API versions, `Mod.hasFeature`/`Mod.requireFeature`, calling conventions and stability inventory |
| [counters](counters.md) | Progression counters (`Mod.counters`) |
| [cutscene](cutscene.md) | On-demand cutscenes (`Mod.cutscene`) |
| [debug](debug.md) | Reflection dump, live inspector and profiler (`Mod.debug`) |
| [delegates](delegates.md) | Engine delegates (experimental) |
| [dialogue](dialogue.md) | Dialogue, voice and reactions |
| [effects](effects.md) | Shared cross-mod effects (`Mod.effects`) |
| [endings](endings.md) | Mod.endings |
| [enums](enums.md) | Enums |
| [fam_rules](fam_rules.md) | Femme's rules and AI (`Mod.game.famRules`, `Mod.game.fam`) |
| [game_cards_ext](game_cards_ext.md) | Script-effect cards, tokens and levels |
| [game_drinks_ext](game_drinks_ext.md) | Extended drinks: dynamic ABV, pools, card odds and lineups |
| [game_minigames](game_minigames.md) | Heaven or Hell coin-flip and glass-pick minigames (`Mod.game.minigames`) |
| [game_phases](game_phases.md) | Battle phases and status events |
| [game_settings](game_settings.md) | Native user settings readback and change events (`Mod.game.settings`) |
| [handles](handles.md) | Handle types and their fields/methods |
| [helpers](helpers.md) | Data, timers, utilities, game lookups and run lifecycle internals |
| [hooks](hooks.md) | Hooks, object listeners and key binds |
| [input](input.md) | Controller & Steam Deck input (`Mod.input`) |
| [lifecycle](lifecycle.md) | Run lifecycle |
| [loader](loader.md) | Loader metadata, conflicts, profiles and save backups (`Mod.loader`) |
| [local_bridge](local_bridge.md) | Opt-in localhost event bridge (`Mod.bridge`) |
| [media](media.md) | Audio and video |
| [modes](modes.md) | Mod.modes |
| [net](net.md) | Steamworks lobbies and P2P networking (`Mod.net`, experimental) |
| [objects](objects.md) | Object lookup and reflection |
| [random](random.md) | Deterministic seeds and named RNG streams (`Mod.random`) |
| [references](references.md) | Native references (`FindReferencers`, `ReplaceReferences`, `ImportTexture`) |
| [route](route.md) | Mod.route |
| [safe](safe.md) | Safe reflection, weak references, hooks and property patches (`Mod.safe`) |
| [soft_objects](soft_objects.md) | Soft object properties |
| [souls_economy](souls_economy.md) | Souls, player stats, keys and per-run data |
| [status](status.md) | Status effects (`Mod.status`) |
| [storage](storage.md) | Versioned persistent mod storage (`Mod.storage`) |
| [text](text.md) | Text tables (`Mod.text`) |
| [trophies](trophies.md) | Mod.trophies |
| [ui_focus](ui_focus.md) | Controller focus stack and button guides (`Mod.ui.focus`, `Mod.ui.buttonGuide`) |
| [ui_widgets](ui_widgets.md) | UI widgets: panels, subtitles and messages |
| [world](world.md) | World, FX and console API |
