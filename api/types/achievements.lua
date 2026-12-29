---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.achievements`.
-- Guide: docs/api/achievements.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.AchievementSuppression
---@field mod string mod id that owns the suppression
---@field reason string reason passed to suppress()

---@class Pndm.AchievementGuardStatus
---@field suppressed boolean true while any mod holds a suppression
---@field hooks integer number of installed native guard hook registrations (0 when restored)
---@field seen integer native Unlock/AddStat/SetStatMax calls observed at the guard boundary
---@field blocked integer observed calls skipped by the active guard

---@class Pndm.Achievements
---@field suppress fun(reason?: string): boolean|nil, string|nil suppress vanilla achievements and achievement stats; removed automatically on mod disable
---@field restore fun(reason?: string): boolean|nil, string|nil remove this mod's most recent suppression (optionally one with reason); the last removal uninstalls the guard hooks
---@field isSuppressed fun(): boolean true while any mod holds a suppression
---@field suppressions fun(): Pndm.AchievementSuppression[] active suppressions in activation order
---@field status fun(): Pndm.AchievementGuardStatus local guard-boundary state and counters
