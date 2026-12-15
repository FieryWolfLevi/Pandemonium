---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.game.minigames`.
-- Guide: docs/api/game_minigames.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.CoinFlipOutcome "front"|"back"|"water"|"hell"|"heaven"|"hellspirytus"|boolean
---@alias Pndm.GlassPickKind "coinflip"|"heavenOrHell"|"check"|"checkAlcohol"|"remove"|"removeGlass"|"multiply"|"multiplyAlcohol"|"all"|"*"

---@class Pndm.CoinFlipEvent
---@field front boolean true when front (Water), false when back (Hellspirytus)
---@field side "front"|"back"
---@field drink "water"|"hell"
---@field source "widget"|"ability"
---@field forced boolean

---@class Pndm.MinigameSpeedToken
---@field set fun(self: Pndm.MinigameSpeedToken, percent: number): boolean, string|nil
---@field clear fun(self: Pndm.MinigameSpeedToken): boolean
---@field value fun(self: Pndm.MinigameSpeedToken): integer|nil
---@field active fun(self: Pndm.MinigameSpeedToken): boolean

---@class Pndm.MinigameOutcomeToken
---@field set fun(self: Pndm.MinigameOutcomeToken, outcome: Pndm.CoinFlipOutcome|fun(ctx: table): Pndm.CoinFlipOutcome|nil): boolean, string|nil
---@field clear fun(self: Pndm.MinigameOutcomeToken): boolean
---@field active fun(self: Pndm.MinigameOutcomeToken): boolean

---@class Pndm.MinigameState
---@field speed integer|nil
---@field outcomeForced boolean
---@field lastFlip Pndm.CoinFlipEvent|nil

---@class Pndm.HeavenOrHellOptions
---@field speed? number
---@field outcome? Pndm.CoinFlipOutcome|fun(ctx: table): Pndm.CoinFlipOutcome|nil
---@field onCoinFlip? fun(ev: Pndm.CoinFlipEvent)
---@field onGlassPick? fun(glass: any, ctx: { kind: string, ability: any }): any

---@class Pndm.HeavenOrHellController
---@field setSpeed fun(percent: number): Pndm.MinigameSpeedToken|nil, string|nil
---@field speed fun(percent: number): Pndm.MinigameSpeedToken|nil, string|nil
---@field setOutcome fun(outcome: Pndm.CoinFlipOutcome|fun(ctx: table): Pndm.CoinFlipOutcome|nil): Pndm.MinigameOutcomeToken|nil, string|nil
---@field outcome fun(outcome: Pndm.CoinFlipOutcome|fun(ctx: table): Pndm.CoinFlipOutcome|nil): Pndm.MinigameOutcomeToken|nil, string|nil
---@field onCoinFlip fun(fn: fun(ev: Pndm.CoinFlipEvent)): fun()
---@field onGlassPick fun(kindOrFn: Pndm.GlassPickKind|(fun(glass: any, ctx: { kind: string, ability: any }): any), maybeFn?: fun(glass: any, ctx: { kind: string, ability: any }): any): fun()
---@field state fun(): Pndm.MinigameState

---@class Pndm.GameMinigames : Pndm.HeavenOrHellController
---@field heavenOrHell fun(opts?: Pndm.HeavenOrHellOptions): Pndm.HeavenOrHellController
