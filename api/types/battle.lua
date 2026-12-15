---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.battle`.
-- Guide: docs/api/battle.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.BattleSlot "left"|"center"|"right"
---@alias Pndm.BattleWho "player"|"fam"|"bartender"|"both"
---@alias Pndm.SkipMode "turn"|"selection"|"consumption"

---@class Pndm.BattlePhaseOptions
---@field phase? Pndm.BattlePhase|Pndm.BattlePhase[] filter to one or more phase names
---@field once? boolean automatically unsubscribe after the first matching phase

---@class Pndm.BattleCadenceOptions
---@field offset? integer phase offset applied before modulo N (default 0)
---@field who? Pndm.BattleWho filter for `everyNGlasses` (`"both"` default, `"player"`, or `"fam"`)
---@field persistAcrossBattles? boolean keep glass counter across battles (default false)

---@class Pndm.GlassInfo
---@field index integer 1-based index on the board
---@field glass userdata live `BCS_Glass` / `BP_Glass_C` actor
---@field drinkId? integer
---@field drinkName? string
---@field alcohol? number
---@field defaultAlcohol? number
---@field tp? number
---@field isSpecial? boolean
---@field multiplier? number `EffectToDrink.Multiplier`
---@field opened? boolean `bIsOpenedToPlayer`
---@field knownToPlayer? boolean `bIsKnownToPlayer`
---@field knownToBartender? boolean `bIsKnownToBartender`
---@field selectedBy? "player"|"fam"
---@field placedBy? "player"|"fam"
---@field label? string

---@class Pndm.GlassPatch
---@field drink? integer|userdata `DrinkID` or `BCS_DrinkDataAsset`
---@field drinkId? integer `DrinkID`
---@field alcohol? number overrides `DrinkData.Alcohol` (on a duplicated asset when possible)
---@field updateDefault? boolean also update `DefaultAlcohol` when setting `alcohol` (default true)
---@field multiplier? number sets `EffectToDrink.Multiplier`
---@field opened? boolean calls `OpenToPlayer` / `CloseFromPlayer`
---@field knownToPlayer? boolean
---@field knownToBartender? boolean
---@field label? string calls `SetGlassLabel`

---@class Pndm.SkipContext
---@field kind "selection"|"consumption"
---@field who "player"|"fam"
---@field phase? Pndm.BattlePhase
---@field turn integer

---@class Pndm.SkipOptions
---@field mode? Pndm.SkipMode `"turn"` (selection + consumption), `"selection"` (glass pick only), or `"consumption"` (drinking only)
---@field who? Pndm.BattleWho `"both"` (default), `"player"`, or `"fam"`
---@field count? integer number of matching events to skip (default 1)
---@field persist? boolean keep skipping until unsubscribed
---@field when? fun(ctx: Pndm.SkipContext): boolean|Pndm.SkipMode

---@class Pndm.TempCardOptions
---@field turns? integer|false turns before auto-removal (default 1; `0` or `false` keeps until battle end or `:remove()`)
---@field allowOverLimit? boolean allow adding beyond hand limit (default true)
---@field faceDown? boolean
---@field sealed? boolean
---@field removeOnBattleEnd? boolean auto-remove on `battleEnd` (default true)

---@class Pndm.TempCardToken
---@field remove fun(self: Pndm.TempCardToken): boolean
---@field isActive fun(self: Pndm.TempCardToken): boolean
---@field turnsRemaining fun(self: Pndm.TempCardToken): integer|nil
---@field id fun(self: Pndm.TempCardToken): integer|nil
---@field asset fun(self: Pndm.TempCardToken): userdata|nil

---@class Pndm.CardPhaseContext
---@field cardId? integer
---@field skillItem? userdata
---@field phase? Pndm.BattlePhase
---@field turn integer

---@class Pndm.CardPhaseGuardOptions
---@field cardId? integer restrict to a specific `SkillItemID` (nil matches all cards)
---@field ends boolean `true` forces ending `SelectTrickCard`; `false` prevents ending it

---@class Pndm.ChaosExclusionToken
---@field clear fun(self: Pndm.ChaosExclusionToken): boolean
---@field active fun(self: Pndm.ChaosExclusionToken): boolean

---@class Pndm.MaxIntoxOptions
---@field who? "player"|"fam"|"both" target drinker (default `"player"`)
---@field mode? "dynamic"|"round"|"battle" lifetime mode (default `"dynamic"`)
---@field round? integer optional round index filter

---@class Pndm.MaxIntoxToken
---@field set fun(self: Pndm.MaxIntoxToken, value: number): boolean, string|nil
---@field clear fun(self: Pndm.MaxIntoxToken): boolean
---@field value fun(self: Pndm.MaxIntoxToken): integer|nil

---@class Pndm.Battle
---@field onPhase fun(phaseOrOpts: Pndm.BattlePhase|Pndm.BattlePhaseOptions|fun(phase: Pndm.BattlePhase, state: Pndm.GameState), fn?: fun(phase: Pndm.BattlePhase, state: Pndm.GameState)): fun()
---@field everyNTurns fun(n: integer, optsOrFn: Pndm.BattleCadenceOptions|fun(turn: integer, state: Pndm.GameState), fn?: fun(turn: integer, state: Pndm.GameState)): fun()
---@field everyNGlasses fun(n: integer, optsOrFn: Pndm.BattleCadenceOptions|fun(count: integer, who: "player"|"fam", drink: table), fn?: fun(count: integer, who: "player"|"fam", drink: table)): fun()
---@field getGlasses fun(): Pndm.GlassInfo[]
---@field modifyGlass fun(target: integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata, patch: Pndm.GlassPatch): boolean, string|nil
---@field forceGlassPick fun(whoOrTarget: "player"|"fam"|"bartender"|integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata, target?: integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata): boolean, string|nil
---@field skipTurn fun(optsOrMode?: Pndm.SkipMode|Pndm.SkipOptions|fun(ctx: Pndm.SkipContext): boolean|Pndm.SkipMode): fun()
---@field skipSelection fun(optsOrWho?: Pndm.BattleWho|Pndm.SkipOptions|fun(ctx: Pndm.SkipContext): boolean): fun()
---@field skipConsumption fun(optsOrWho?: Pndm.BattleWho|Pndm.SkipOptions|fun(ctx: Pndm.SkipContext): boolean): fun()
---@field addTempCard fun(cardIdOrAsset: integer|userdata, opts?: Pndm.TempCardOptions): Pndm.TempCardToken|nil, string|nil
---@field removeTempCard fun(token: Pndm.TempCardToken): boolean
---@field endsCardPhase fun(guardOrId: boolean|integer|Pndm.CardPhaseGuardOptions|fun(ctx: Pndm.CardPhaseContext): boolean|nil, maybeBool?: boolean): fun()
---@field excludeFromChaosTrick fun(spec: boolean|integer|integer[]|{ ids?: integer[], allCustom?: boolean }): Pndm.ChaosExclusionToken|nil, string|nil
---@field setMaxIntox fun(value: number, opts?: Pndm.MaxIntoxOptions): Pndm.MaxIntoxToken|nil, string|nil
