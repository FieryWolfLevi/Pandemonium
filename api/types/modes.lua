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
---@field save? "sandbox" requests isolated save storage (all launched modes run isolated)

---@class Pndm.ModeEntry: Pndm.ModeDef
---@field id string
---@field rounds integer
---@field level integer
---@field rules? (string|number)[]|table<string, number|boolean>
---@field custom boolean always true for add()

---@class Pndm.ModeSkipTip
---@field rounds integer rounds skipped
---@field coins integer price

---@class Pndm.ModeLaunchOpts
---@field persist? boolean persist isolated mode state via Mod.storage (default true)
---@field reset? boolean clear saved mode state, write defaults and bypass corrupt saved values (default false)
---@field replace? boolean stop this mod's active mode session first; failed old stop retains it (default false)
---@field requireGame? boolean fail if BCS_PlayerProgressSubsystem is unavailable (default false)
---@field transition? boolean also invoke PrepareChallengeNewGameFromTitle/StartChallengeFromTitle (default false)

---@class Pndm.ModeState
---@field modeId string
---@field rounds integer
---@field level integer
---@field round integer
---@field coins integer
---@field completed boolean

---@class Pndm.ModeSession
---@field id string
---@field mode Pndm.ModeEntry
---@field isolated boolean always true
---@field isActive fun(): boolean true until fully closed, even while stop is pending or the mod is disabled
---@field state fun(): Pndm.ModeState frozen mode progress once stop starts
---@field setState fun(self: Pndm.ModeSession, patch: table): boolean, string|nil validates and rolls back on failure
---@field save fun(): boolean, string|nil false, err on getter/store failure
---@field stop fun(): boolean, string|nil false, "stage: detail" while retryable cleanup remains

---@class Pndm.Modes
---@field moods table<integer, string> level 1..5 names ("Breezy" .. "Challenging")
---@field skipTips Pndm.ModeSkipTip[] the 99-Showdowns skip options (5/400, 10/800)
---@field vanilla table[] the built-in 99 Showdowns entry
---@field add fun(def: Pndm.ModeDef): boolean|nil, string|nil
---@field list fun(): Pndm.ModeEntry[] registration order, copies
---@field get fun(id: string|integer): Pndm.ModeEntry|nil
---@field launch fun(id: string|integer, opts?: Pndm.ModeLaunchOpts): Pndm.ModeSession|nil, string|nil exclusive process-wide session; fails closed and rolls back
---@field start fun(id: string|integer, opts?: Pndm.ModeLaunchOpts): Pndm.ModeSession|nil, string|nil alias of launch
---@field active fun(): Pndm.ModeSession|nil returns this mod's active or pending session, or nil
---@field stop fun(): boolean, string|nil false, "stage: detail" while retryable cleanup remains stops the currently active mode session
