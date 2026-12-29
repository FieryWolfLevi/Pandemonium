# API compatibility, feature checks and calling conventions

PandemoniumLoader reports a separate **loader version** (the release number in `VERSION`) and **mod API version**
(`Mod.apiVersion`). The loader version does not tell you which API additions a build contains: `v1.1.0` and
`v1.3.0` both returned `1.4.0`, but `Mod.addSoul` was absent in `v1.1.0` and present in `v1.3.0`. The current
API version is `1.5.0` (released baseline `1.4.0` in loader `1.3.2`, with the additions listed below).

## Check a feature before calling it

`Mod.hasFeature(id)` returns `true` when this loader provides the public API path `id`, whether it is a callable,
a public table or a scalar field (for example `Mod.addSoul`, `Mod.ui.focus`, `Mod.game.settings`, `Mod.ui`,
`Mod.features` or `Mod.apiVersion`). `Mod.requireFeature(id)` returns `true`, or `false, message` with the minimum
loader/API version and an update link. Both are available from API `1.5.0`; on older 1.4.0 hosts, fall back to
checking the API member itself:

```lua
-- run
local function hasFeature(id, fallback)
    if type(Mod.hasFeature) == "function" then return Mod.hasFeature(id) end
    return fallback()
end
local available = hasFeature("Mod.addSoul", function() return type(Mod.addSoul) == "function" end)
assert(available)
local ok, message = Mod.requireFeature("Mod.addSoul")
assert(ok == true and message == nil)
-- An absent feature returns false and an actionable message instead of throwing.
local missing, err = Mod.requireFeature("Mod.notARealApi")
assert(missing == false and type(err) == "string")
assert(err:find("Update PandemoniumLoader:", 1, true) ~= nil)
```

A mod that needs a later addition should check first and show the upgrade instructions, so an older 1.4.0
host reports what to do instead of failing with `attempt to call a nil value`:

```lua
-- run
local function requireFeature(id, minimum, available)
    if type(Mod.requireFeature) == "function" then
        local ok, message = Mod.requireFeature(id)
        if ok then return true end
        Mod.log.error("%s", tostring(message))
        return false
    end
    if available() then return true end
    local loader = type(PNDM) == "table" and PNDM.version or "older than " .. minimum
    local message = string.format(
        "%s needs PandemoniumLoader %s or newer (Mod API ^1.4); this loader is %s. "
        .. "Update PandemoniumLoader: https://github.com/FieryWolfLevi/Pandemonium/releases",
        id, minimum, tostring(loader))
    Mod.log.error("%s", message)
    return false
end
if not requireFeature("Mod.addSoul", "1.3.0",
    function() return type(Mod.addSoul) == "function" end) then
    return
end
```

- A manifest range (`"api": "^1.4"`) cannot distinguish those 1.4.0 builds, and a new manifest field such as
  `apiVersion` is ignored by old loaders. Generated starters therefore use both the declared range and this runtime
  check; existing working manifests continue to load unchanged.
- If a mod requires API additions introduced after `1.4.0`, declare `"api": "^1.5"` as well. Old loaders that do
  enforce ranges reject it at manifest acceptance with `needs mod API ^1.5, loader has 1.4.0`; old loaders that
  ignore new manifest fields are still protected by the runtime feature check.
- `Mod.features.get(id)` returns `{ id, stability, minimumLoader, minimumApi, description, available, upgrade }`;
  `Mod.features.list()` lists the installed feature ids. `Mod.features.has` and `Mod.features.require` are the
  same functions as `Mod.hasFeature` and `Mod.requireFeature`.

## Preferred spellings and calling conventions

Keep existing callers working; these are the spellings new code should use.

| Area | Preferred spelling | Why / distinct behavior |
|---|---|---|
| Hooks | `Mod.hook(path, pre, post)` or `Mod.hook(path, { pre=, post=, block= })`; remove with `handle:unhook()` and check `handle:isActive()` | Callback arguments are `(self, parameters..., ctx)` in both forms. Use the options form when using `block`. `handle:unhook()` frees the native registration when the runtime provides `UnregisterHook`; `handle.unhook()` remains accepted for older callers. `Mod.onObject` handles use the same `handle:unhook()`/`handle:isActive()` convention. |
| Timers | `Mod.timer.after(ms, fn)`, `Mod.timer.every(ms, fn)`, `Mod.timer.nextFrame(fn)` use **milliseconds**; `Mod.delay(seconds, fn, opts)`, `Mod.nextTick(fn, opts)` and `Mod.gameThread(fn, opts)` are the ownership-aware scheduling shortcuts | `Mod.delay` takes **seconds** and defaults to cancelling on `battleEnd`; pass `{ scope = "mod" }` to survive battle end. `Mod.timer.every` has a 10 ms minimum and schedules its next tick after `fn` returns. All handles use `handle:cancel()` and `handle:isActive()`. |
| Persistent data | `Mod.storage.open({ name, version, defaults, migrations, migrate })` for versioned, namespace-isolated storage; `Mod.data` for simple unversioned `data.json` values | `Mod.storage` writes versioned JSON envelopes under `config/storage/<saveNamespace>/` and runs migrations; `Mod.data` is a single unversioned store in the mod folder. They are separate stores, not aliases. |
| Confirmation and coins | `Mod.ui.confirm(...)` for a non-coin confirmation; `Mod.ui.spendPrompt({ cost, ... })` for coin spending; `Mod.ui.confirmSpend(opts)` remains an alias | `confirm` does not inspect or deduct coins. `spendPrompt`/`confirmSpend` re-check the balance on Confirm, deduct once and call `onConfirm(cost)`. Both return `true, modalHandle` when shown, or `false, err` (an error string) when validation fails, coins are unavailable or the balance is too short. |
| Restore handles | Colon calls on handles: `handle:restore()`, `handle:cancel()`, `handle:stop()`, `handle:unhook()`, `handle:unbind()`, `handle:isActive()` | Handles are tables with methods; colon calls pass the handle as `self`. Dot calls such as `handle.unhook()` still work where the method has no required `self`, but new code should use the colon spelling consistently. |

## Stability, minimum versions and verified scope

The table below is generated from `api/inventory.json` by `tools/render_api_inventory.py`;
`tests/check_api_surface.py` fails if it drifts. Stability is one of
`stable`, `experimental` or `deprecated`; minimum versions are the first loader/API release known to contain the API.
Rows cover runtime callables, tables and scalar fields plus LuaLS aliases. Minima are compared against
bounded offline probes of the actual released trees (`v1.1.0`, `v1.2.0`, `v1.3.0`, `v1.3.1` and the `v1.3.2`
release commit `15488e2`); `unreleased (after 1.3.2)` means the path is absent from all proven release observations.
The probe tool (`tools/probe_api_releases.py`) records provenance/commit SHAs and marks unavailable trees as
`unknown` rather than treating them as proven absence; packaged checks use the committed observations without git.

<!-- api-inventory:start -->
| API / alias | Kind | Stability | Minimum loader | Minimum API | Verified scope |
|---|---|---|---|---|---|
| `Mod.achievements` | runtime | stable | 1.4.0 | 1.5.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.addCard` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.addDrink` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.addRule` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.addSoul` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.anim` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.apiVersion` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.assets` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.audio` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.battle` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.bridge` | runtime | experimental | 1.4.0 | 1.5.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.config` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.console` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.counters` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.cutscene` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.data` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.debug` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.delay` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.dialogue` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.dir` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.effects` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.endings` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.enum` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.events` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.export` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.features` | runtime | stable | 1.4.0 | 1.5.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.find` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.findAll` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.findByName` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.findWhenReady` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.fx` | runtime | experimental | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.game` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.gameInfo` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.gameThread` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.hasFeature` | runtime | stable | 1.4.0 | 1.5.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.hook` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.id` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.import` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.input` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.isValid` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.key` | runtime | deprecated | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.keys` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.lang` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.loadStage` | runtime | stable | 1.3.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.loader` | runtime | stable | 1.3.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.log` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.media` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.modes` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.name` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.net` | runtime | experimental | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.nextDrinkModifier` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.nextTick` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.onConfigChanged` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.onObject` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.onTitleScreen` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.random` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.reflect` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.require` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.requireFeature` | runtime | stable | 1.4.0 | 1.5.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.route` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.run` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.safe` | runtime | experimental | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.status` | runtime | stable | 1.3.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.storage` | runtime | stable | 1.3.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.text` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.timer` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.trophies` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.ui` | runtime | stable | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.util` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.version` | runtime | stable | 1.1.0 | 1.4.0 | Offline unit/integration tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Mod.world` | runtime | experimental | 1.1.0 | 1.4.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.game.settings` | runtime | stable | 1.4.0 | 1.5.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.ui.buttonGuide` | runtime | stable | 1.4.0 | 1.5.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Mod.ui.focus` | runtime | stable | 1.4.0 | 1.5.0 | Offline mocks and tests (tests/run.lua, tests/check_api_surface.py); live game not verified in H29 |
| `Pndm.AlcoholFn` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.AssetKind` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.AudioBus` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.BattlePhase` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.BattleResult` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.BattleSlot` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.BattleWho` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.CoinFlipOutcome` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.CoinSource` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.CoinSourceEventHandlers` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.CoinsChangingHandler` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.DialogueReactionEvent` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.DrinkModifierExpires` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.DrinkModifierTarget` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.EndingHeading` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.FocusDirection` | alias | stable | 1.4.0 | 1.5.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.GameEventHandlers` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.GameEventName` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.GamePhaseEventHandlers` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.GlassPickKind` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.InputType` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.LifecycleEvent` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.LineupHandler` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.LobbyType` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.NetEventName` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.OpponentTrickResult` | alias | stable | 1.4.0 | 1.5.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.Permission` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.Pool` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.RoutePersist` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.SettingType` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.SkipMode` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.StatusExpires` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.StatusStacking` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.StorageMigrateAllFn` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.StorageMigrationFn` | alias | stable | 1.3.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.TextGroup` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.TextLanguage` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.UIColor` | alias | stable | 1.3.3 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.UIFramePlacement` | alias | stable | 1.3.3 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.UITitleAlign` | alias | stable | 1.3.3 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.UITitlePlacement` | alias | stable | 1.3.3 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
| `Pndm.Update` | alias | stable | 1.1.0 | 1.4.0 | Offline LuaLS annotations and tests (tests/run.lua, tests/check_api_surface.py); no live game run in H29 |
<!-- api-inventory:end -->

## Starters and generated files

Minimum known loader versions for the workspace starters are generated from the same inventory:

<!-- starter-compat:start -->
| Starter | Minimum loader | API range | Feature checks |
|---|---|---|---|
| localization.dialogue | 1.1.0 | `^1.4.0` | `Mod.dialogue.replaceLine` |
| localization.voices | 1.1.0 | `^1.4.0` | `Mod.audio.replace` |
| workspace.basic | 1.1.0 | `1.x` | none |
| workspace.drink | 1.3.0 | `^1.4` | `Mod.addDrink`, `Mod.battle.modifyGlass` |
| workspace.language | 1.1.0 | `1.x` | none |
<!-- starter-compat:end -->

- The basic and language starters use only APIs present in `v1.1.0`; they declare `"api": "1.x"`.
- The drink starter needs `Mod.addDrink` and `Mod.battle.modifyGlass` (loader `1.3.0+`, API `^1.4`); its
  generated `main.lua` checks those features and logs an actionable upgrade message on older 1.4.0 hosts.
  It gates board placement, delayed retries and the optional consume effect on successful registration of
  its `DRINK_ID`; a rejected or missing ID logs the reason and leaves other owners and unrelated
  definitions alone.
- The localization builder's translation path uses `Mod.dialogue.replaceLine` and its voice-dub path uses
  `Mod.audio.replace` separately; both are present in `v1.1.0`, so either generated mod declares minimum
  loader `1.1.0` and does not claim a `1.3.0` requirement.

## Experimental features and advisory permissions

- **Experimental opt-in:** existing experimental APIs (`Mod.net`, `Mod.bridge`, `Mod.delegates`, hook context,
  `Mod.game.phase`, `Mod.fx`, and others marked `experimental` above) remain available to installed mods
  without an opt-in. Hiding them behind a new flag would break working mods. Future experimental APIs should be
  additive and marked `experimental` in the inventory; any opt-in must be an additional check or setting, never a
  gate that removes an existing API.
- **Permissions are advisory:** `permissions` in `mod.json` is informational only and shown to the player. It does
  not restrict code: mods are trusted code and are not sandboxed. The schema, loader guide and modding guide use
  the same wording; see [loader metadata](loader.md) for the full trust model.
