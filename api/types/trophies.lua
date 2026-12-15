---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.trophies`.
-- Guide: docs/api/trophies.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.TrophyDef
---@field id string|integer unique inside this mod
---@field name string shown in the toast and viewers
---@field description? string
---@field icon? string relative PNG path (stored for your own viewer; the core toast does not draw it)
---@field hidden? boolean hide it in your own viewer if you want
---@field counter? string name of a Mod.counters counter to bind progress to
---@field goal? number target counter value (> 0) that unlocks the trophy

---@class Pndm.TrophyStats
---@field total integer
---@field unlocked integer
---@field percent number

---@class Pndm.TrophyProgress
---@field cur number current value (clamped to 0..max)
---@field max number goal, > 0

---@class Pndm.TrophyEntry: Pndm.TrophyDef
---@field unlocked boolean
---@field unlockedAt? integer UNIX time (seconds) when it was unlocked
---@field progress? Pndm.TrophyProgress

---@class Pndm.Trophies
---@field add fun(def: Pndm.TrophyDef): boolean|nil, string|nil
---@field unlock fun(id: string|integer): boolean|nil, string|nil true when unlocked now; false, "already unlocked"
---@field progress fun(id: string|integer, cur?: number, max?: number): Pndm.TrophyProgress|boolean|nil, boolean|string without cur/max returns the stored progress; with them stores it and unlocks when cur >= max
---@field isUnlocked fun(id: string|integer): boolean
---@field list fun(): Pndm.TrophyEntry[] registration order, copies
---@field get fun(id: string|integer): Pndm.TrophyEntry|nil lookup by trophy ID
---@field onUnlock fun(fn: fun(trophy: Pndm.TrophyDef)): fun(): boolean subscribe to trophy unlock events
---@field reset fun(id: string|integer): boolean|nil, string|nil clear unlock state and progress for a trophy
---@field stats fun(): Pndm.TrophyStats summary counts and completion percentage
