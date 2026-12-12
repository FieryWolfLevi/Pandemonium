---@meta
-- PandemoniumAPI: LuaLS annotations for battle phase and status events of `Mod.game`.
-- Guide: docs/api/game_phases.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.BattlePhase
---| "Start"
---| "1stCheers"
---| "PlayDrinkToBoard"
---| "ShuffleDrinksOnBoard"
---| "SuggestChangeRules"
---| "SelectTrickCard"
---| "ChoiseSkillItem"
---| "CoinFlip"
---| "SelectGlassPlayer"
---| "SelectGlassBartender"
---| "SelectedGlassBoth"
---| "Cheer"
---| "ReduceAlcohol"
---| "DrawCard"
---| "BustPlayer"
---| "BustBartender"
---| "BustBoth"
---| "GameOver"
---| "CustomDeck"
---| "Ending"
---| string unknown `Ending*` variants use their own suffix

---@alias Pndm.BattleResult "win"|"overkill"|"draw"|"lose"|"overkillLose"

---@alias Pndm.CoinSource "battle bonus"|"win"|"overkill"|"discard"|"bunny"|"soul purchase"|"rule change"|"unknown"

---@class Pndm.GameState
---@field phase? Pndm.BattlePhase current battle state ability (only set on `phase` event payloads)

---@alias Pndm.GamePhaseEventHandlers
---| fun(name: Pndm.BattlePhase, state: Pndm.GameState) phase
---| fun(who: "player"|"fam", old: number, new: number, max: number) alcoholChanged
---| fun(cardId: integer, oldTier: integer, newTier: integer) cardTierChanged
---| fun(delta: integer, total: integer, source: Pndm.CoinSource) coinsChanged
---| fun(ruleIds: (integer|string)[]) ruleChanged
---| fun(result: Pndm.BattleResult) battleEnd
