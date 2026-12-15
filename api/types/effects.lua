---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.effects`.
-- Guide: docs/api/effects.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.EffectContext
---@field effect string full effect id ("ModId:name")
---@field target any
---@field stacks integer
---@field previousStacks? integer
---@field refreshed? boolean
---@field source? any
---@field data? any
---@field reason? "removed"|"expired"|"cleared"|"disabled"|"replaced"

---@class Pndm.EffectDef
---@field name? string display name
---@field apply fun(ctx: Pndm.EffectContext)
---@field remove? fun(ctx: Pndm.EffectContext)
---@field stacking? "refresh"|"stack"|"replace"|"ignore" default "refresh"
---@field maxStacks? integer default 99 for "stack", 1 otherwise
---@field duration? number default duration in milliseconds (> 0)

---@class Pndm.EffectApplyOpts
---@field duration? number milliseconds (> 0)
---@field source? any
---@field stacks? integer
---@field data? any

---@class Pndm.EffectHandle
---@field id string
---@field stacks integer
---@field expiresIn? number
---@field remove fun(): boolean
---@field isActive fun(): boolean

---@class Pndm.EffectSnapshot
---@field id string
---@field effect string
---@field target any
---@field stacks integer
---@field source? any
---@field expiresIn? number
---@field data? any
---@field applied integer

---@class Pndm.EffectListEntry
---@field id string
---@field owner string
---@field name string
---@field stacking string
---@field maxStacks integer
---@field duration? number
---@field own boolean

---@class Pndm.Effects
---@field define fun(name: string, def: Pndm.EffectDef): string|nil, string|nil returns fullId ("ModId:name")
---@field apply fun(effectId: string, target: any, opts?: Pndm.EffectApplyOpts): Pndm.EffectHandle|nil, string|nil
---@field remove fun(effectId: string, target: any): boolean, string|nil
---@field clear fun(target: any): integer
---@field has fun(effectId: string, target: any): boolean
---@field stacks fun(effectId: string, target: any): integer
---@field active fun(target: any): Pndm.EffectSnapshot[]
---@field list fun(): Pndm.EffectListEntry[]
---@field exists fun(effectId: string): boolean
---@field count fun(): integer
---@field on fun(event: "applied"|"removed"|"expired"|"*", fn: fun(info: Pndm.EffectSnapshot, event: string)): fun()
---@field describe fun(target: any): string
