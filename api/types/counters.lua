---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.counters`.
-- Guide: docs/api/counters.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.CounterOpts
---@field scope? "forever"|"run" default "forever"; "run" resets automatically on Mod.run reset
---@field initial? number default 0
---@field min? number optional lower clamp
---@field max? number optional upper clamp

---@class Pndm.CounterEntry
---@field name string
---@field value number
---@field scope "forever"|"run"
---@field min? number
---@field max? number

---@class Pndm.Counters
---@field define fun(name: string, opts?: Pndm.CounterOpts): boolean|nil, string|nil
---@field get fun(name: string): number
---@field set fun(name: string, value: number): number
---@field add fun(name: string, amount?: number): number
---@field max fun(name: string, value: number): number
---@field reset fun(name: string): number
---@field resetRun fun(): integer reset all run-scoped counters
---@field onReach fun(name: string, threshold: number, fn: fun(value: number, name: string, threshold: number)): { cancel: fun() }
---@field onChange fun(fn: fun(name: string, new: number, old: number)): fun(): boolean
---@field has fun(name: string): boolean
---@field list fun(): Pndm.CounterEntry[]
