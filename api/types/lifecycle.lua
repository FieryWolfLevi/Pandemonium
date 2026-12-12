---@meta
-- PandemoniumAPI: LuaLS annotations for the shared run lifecycle and its coin-source events.
-- Guide: docs/api/lifecycle.md
-- Extends `Pndm.GameEventName` from pandemonium.lua.
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.LifecycleEvent
---| "newGame"
---| "gameOver"
---| "ending"
---| "runReset"

---@class Pndm.BunnyEvent
---@field source "bunny"
---@field functionName? string the interaction UFunction that fired
---@field script? string the CS_Search_Rabbit script/asset name when found

---@class Pndm.SoulAcquiredEvent
---@field source "soul purchase"
---@field name? string soul name read from the data asset (same as the first handler argument)
---@field functionName? string the acquisition UFunction that fired
---@field script? string the CS_Search_* script/asset name when found

---@alias Pndm.CoinSourceEventHandlers
---| fun(info: Pndm.BunnyEvent) bunny
---| fun(soulName: string|nil, info: Pndm.SoulAcquiredEvent) soulAcquired
