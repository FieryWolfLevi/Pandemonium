---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.modes`.
-- Guide: docs/api/modes.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.ModeDef
---@field id string|integer unique inside this mod
---@field name string
---@field rounds? integer 1..9999 (default 99)
---@field level? integer 1..5 "Change the Mood" rule pool (default 1)
---@field rules? (string|number)[]|table<string, number|boolean> rule ids/names or name -> value map
---@field startCoins? integer non-negative starting coins
---@field save? "sandbox" requests isolated save storage; launch remains unavailable until verified

---@class Pndm.ModeEntry: Pndm.ModeDef
---@field id string
---@field rounds integer
---@field level integer
---@field rules? (string|number)[]|table<string, number|boolean>
---@field custom boolean always true for add()

---@class Pndm.ModeSkipTip
---@field rounds integer rounds skipped
---@field coins integer price

---@class Pndm.Modes
---@field moods table<integer, string> level 1..5 names ("Breezy" .. "Challenging")
---@field skipTips Pndm.ModeSkipTip[] the 99-Showdowns skip options (5/400, 10/800)
---@field vanilla table[] the built-in 99 Showdowns entry
---@field add fun(def: Pndm.ModeDef): boolean|nil, string|nil
---@field list fun(): Pndm.ModeEntry[] registration order, copies
---@field get fun(id: string|integer): Pndm.ModeEntry|nil
---@field launch fun(id: string|integer): nil, string unavailable; always nil, "not supported yet" for now
---@field start fun(id: string|integer): nil, string alias of launch
