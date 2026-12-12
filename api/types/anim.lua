---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.anim`: animation montage playback.
-- Guide: docs/api/anim.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.AnimationPlayback
---@field duration number Montage_Play's returned montage duration
---@field stop fun(self: Pndm.AnimationPlayback, blendOut?: number): boolean stop this playback with an optional blend out in seconds

---@class Pndm.AnimationOptions
---@field rate? number positive montage play rate (default 1)
---@field blendOut? number blend out in seconds used during mod cleanup (default 0.2)

---@class Pndm.Animation
---@field apiVersion string
---@field play fun(instance: userdata, montage: userdata|string, opts?: Pndm.AnimationOptions): Pndm.AnimationPlayback|nil, string|nil play an AnimMontage on an explicit live AnimInstance; string paths must already be loaded
---@field stop fun(instance: userdata, montage?: userdata|string, blendOut?: number): boolean, string|nil stop the specified montage, or all montages if montage is omitted
---@field stopAll fun(): integer stop every playback handle started through this module

---@type Pndm.Animation
Mod.anim = nil
