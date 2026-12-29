# Handle types

Many calls return a handle that owns the change and restores it explicitly or when the mod is disabled or reloaded. The LuaLS annotations live in `api/types`; each type below lists its public fields and methods.

| Handle type | Fields and methods |
|---|---|
| `Pndm.AnimationChainHandle` | `currentIndex`, `currentMontage`, `interrupt`, `isPlaying`, `stop` |
| `Pndm.AssetHandle` | `active`, `count`, `file`, `isActive`, `kind`, `object`, `partial`, `path`, `restore`, `target` |
| `Pndm.AudioReplaceHandle` | `file`, `isActive`, `modId`, `path`, `restore`, `target` |
| `Pndm.CutsceneHandle` | `id`, `interrupt`, `isPlaying`, `kind`, `onComplete`, `onInterrupt`, `skip`, `stop` |
| `Pndm.DialogueHandle` | `cancel`, `isActive`, `key`, `onFinished` |
| `Pndm.DialogueInjectChoiceHandle` | `active`, `isActive`, `off` |
| `Pndm.DrinkModifierHandle` | `cancel`, `id`, `isActive` |
| `Pndm.EffectHandle` | `expiresIn`, `id`, `isActive`, `remove`, `stacks` |
| `Pndm.ExtensionHandle` | `active`, `isActive`, `off` |
| `Pndm.FindReadyHandle` | `active`, `attempts`, `cancel`, `isActive` |
| `Pndm.FocusHandle` | `isActive`, `previous`, `restore`, `widget` |
| `Pndm.HookHandle` | `id`, `ids`, `isActive`, `path`, `unhook` |
| `Pndm.InputActionHandle` | `keys`, `unbind` |
| `Pndm.InspectorWatchHandle` | `isActive`, `last`, `poll`, `stop` |
| `Pndm.InteractableHandle` | `actor`, `id`, `isEnabled`, `remove`, `setEnabled`, `trigger` |
| `Pndm.KeyHandle` | `id`, `isActive`, `signature`, `unbind` |
| `Pndm.LipSyncHandle` | `active`, `component`, `id`, `isActive`, `kind`, `material`, `mouthOpen`, `mouthTable`, `movieName`, `onComplete`, `onInterrupt`, `reset`, `setMouth`, `speak`, `stop`, `subsystem`, `update` |
| `Pndm.ObjectHookHandle` | `classPath`, `id`, `isActive`, `unhook` |
| `Pndm.SafeHookHandle` | `id`, `ids`, `isActive`, `path`, `stats`, `unhook` |
| `Pndm.SafePatchHandle` | `info`, `isActive`, `restore` |
| `Pndm.ScreenLayerHandle` | `active`, `color`, `completed`, `data`, `id`, `image`, `interrupt`, `isActive`, `kind`, `onComplete`, `onInterrupt`, `skip`, `stop`, `subsystem`, `widget` |
| `Pndm.SpawnedActorHandle` | `actor`, `destroy`, `isValid`, `location`, `rotation` |
| `Pndm.StatusHandle` | `cancel`, `data`, `expires`, `getStacks`, `id`, `instanceId`, `isActive`, `label`, `maxStacks`, `refresh`, `remainingTurns`, `remove`, `stacking`, `stacks`, `target` |
| `Pndm.StorageHandle` | `all`, `clear`, `close`, `delete`, `flush`, `get`, `has`, `isOpen`, `namespace`, `path`, `reload`, `save`, `set`, `version` |
| `Pndm.TextBundleHandle` | `isActive`, `restore`, `stats`, `unregister` |
| `Pndm.TimerHandle` | `cancel`, `isActive` |
| `Pndm.UITitleHandle` | `active`, `isActive`, `off` |
| `Pndm.VoiceEffectHandle` | `active`, `id`, `isActive`, `kind`, `onComplete`, `onInterrupt`, `previous`, `profile`, `restore`, `stop`, `subsystem` |

Type annotations for handles used together:

```lua
---@type Pndm.AnimationChainHandle
local handle
---@type Pndm.AssetHandle
local handle
---@type Pndm.AudioReplaceHandle
local handle
---@type Pndm.CutsceneHandle
local handle
---@type Pndm.DialogueHandle
local handle
---@type Pndm.DialogueInjectChoiceHandle
local handle
---@type Pndm.DrinkModifierHandle
local handle
---@type Pndm.EffectHandle
local handle
---@type Pndm.ExtensionHandle
local handle
---@type Pndm.FindReadyHandle
local handle
---@type Pndm.FocusHandle
local handle
---@type Pndm.HookHandle
local handle
---@type Pndm.InputActionHandle
local handle
---@type Pndm.InspectorWatchHandle
local handle
---@type Pndm.InteractableHandle
local handle
---@type Pndm.KeyHandle
local handle
---@type Pndm.LipSyncHandle
local handle
---@type Pndm.ObjectHookHandle
local handle
---@type Pndm.SafeHookHandle
local handle
---@type Pndm.SafePatchHandle
local handle
---@type Pndm.ScreenLayerHandle
local handle
---@type Pndm.SpawnedActorHandle
local handle
---@type Pndm.StatusHandle
local handle
---@type Pndm.StorageHandle
local handle
---@type Pndm.TextBundleHandle
local handle
---@type Pndm.TimerHandle
local handle
---@type Pndm.UITitleHandle
local handle
---@type Pndm.VoiceEffectHandle
local handle
```

Examples of using handle methods are in the guides linked from the [API index](README.md).
