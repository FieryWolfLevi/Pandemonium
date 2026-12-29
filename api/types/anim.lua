---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.anim`: animation montage playback.
-- Guide: docs/api/anim.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.AnimationPlayback
---@field duration number Montage_Play's returned montage duration
---@field stop fun(self: Pndm.AnimationPlayback, blendOut?: number): boolean, string|nil stop this playback with an optional blend out in seconds; false reports a rejected Montage_Stop, a disabled owner, or an unverified play-rate restore

---@class Pndm.AnimationOptions
---@field rate? number positive montage play rate (default 1)
---@field blendOut? number blend out in seconds used during mod cleanup (default 0.2)

---@class Pndm.AnimationChainStep
---@field montage userdata|string AnimMontage UObject or loaded path
---@field rate? number positive montage play rate
---@field blendOut? number blend out in seconds
---@field delay? number extra delay in seconds before advancing to the next step
---@field onStart? fun(index: integer, handle: Pndm.AnimationPlayback)
---@field onComplete? fun(index: integer)

---@class Pndm.AnimationChainOptions
---@field rate? number default play rate (default 1)
---@field blendOut? number default blend out in seconds (default 0.2)
---@field onComplete? fun() called once when all steps finish uninterrupted
---@field onInterrupt? fun(reason: string) called once when stopped, interrupted, or cleaned up

---@class Pndm.AnimationChainHandle
---@field stop fun(self: Pndm.AnimationChainHandle, blendOut?: number): boolean, string|nil
---@field interrupt fun(self: Pndm.AnimationChainHandle, nextMontage?: userdata|string, opts?: Pndm.AnimationOptions): Pndm.AnimationPlayback|boolean|nil, string|nil
---@field isPlaying fun(self: Pndm.AnimationChainHandle): boolean
---@field currentIndex fun(self: Pndm.AnimationChainHandle): integer|nil
---@field currentMontage fun(self: Pndm.AnimationChainHandle): userdata|nil

---@class Pndm.AnimationPostMatchOptions : Pndm.AnimationChainOptions
---@field once? boolean unsubscribe after the first post-match transition (default true)
---@field onTransition? fun(info: table) called after the post-match animation starts

---@class Pndm.Animation
---@field apiVersion string
---@field setPlayRate fun(multiplier: number, opts?: Pndm.BattleSpeedOptions): Pndm.BattleSpeedToken|nil, string|nil alias of Mod.battle.setSpeed for tracked battle animations and anim montages
---@field play fun(instance: userdata, montage: userdata|string, opts?: Pndm.AnimationOptions): Pndm.AnimationPlayback|nil, string|nil play an AnimMontage on an explicit live AnimInstance; string paths must already be loaded
---@field chain fun(instance: userdata, steps: (userdata|string|Pndm.AnimationChainStep)[], opts?: Pndm.AnimationChainOptions): Pndm.AnimationChainHandle|nil, string|nil play a sequence of montages with safe interruption and automatic cleanup
---@field onPostMatch fun(fn: fun(info: table)): fun() subscribe to post-match transition events
---@field playAfterMatch fun(instance: userdata, montageOrSteps: userdata|string|(userdata|string|Pndm.AnimationChainStep)[], opts?: Pndm.AnimationPostMatchOptions): fun()|nil, string|nil play a montage or chain automatically on post-match transition
---@field stop fun(instance: userdata, montage?: userdata|string, blendOut?: number): boolean, string|nil stop the specified montage, or all montages if montage is omitted
---@field stopAll fun(): integer stop every playback handle and chain started through this module

---@type Pndm.Animation
Mod.anim = nil
