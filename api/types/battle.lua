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
---@field worldPos? Pndm.Location physical table actor location when readable
---@field screenPos? Pndm.ScreenPoint viewport coordinates when a live controller/viewport can project it

---@class Pndm.GlassPosition
---@field index integer 1-based board index
---@field glass userdata live `BCS_Glass` / `BP_Glass_C` actor
---@field address? integer stable object address when available
---@field worldPos? Pndm.Location physical table actor location
---@field screenPos? Pndm.ScreenPoint viewport coordinates when resolvable

---@class Pndm.GlassCommandToken
---@field kind string "setGlassLabel"|"addGlass"|"removeRandomGlass"|"breakAllGlasses"|"arrangeGlassesSymmetric"|"setFamAlcoholMax"|"countUpFamAlcoholMax"
---@field target? userdata affected glass actor when applicable
---@field restore fun(self: Pndm.GlassCommandToken): boolean, string|nil restore the exact pre-command state (idempotent)
---@field clear fun(self: Pndm.GlassCommandToken): boolean, string|nil alias of restore
---@field active fun(self: Pndm.GlassCommandToken): boolean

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

---@class Pndm.BattleSpeedOptions
---@field targets? userdata|userdata[] extra playback objects to include (paper flipbook/timeline/sequence/media/skeletal components or an actor with CustomTimeDilation)
---@field includeAll? boolean include every live playback component instead of only battle actors/components (default false)
---@field refreshMs? number finite refresh interval in ms, clamped to 10..5000 (default 100); non-finite or non-number values are rejected
---@field refresh? boolean false disables the periodic refresh (default true)

---@class Pndm.BattleSpeedToken
---@field clear fun(self: Pndm.BattleSpeedToken): boolean, string|nil stop scaling and restore every exact baseline; false reports a retained pending restore when a target rejects or silently ignores a write, or the owning mod is disabled
---@field set fun(self: Pndm.BattleSpeedToken, multiplier: number): boolean, string|nil false with "mod is disabled" after the owning mod is disabled
---@field setSpeed fun(self: Pndm.BattleSpeedToken, multiplier: number): boolean, string|nil alias of set
---@field active fun(self: Pndm.BattleSpeedToken): boolean
---@field value fun(self: Pndm.BattleSpeedToken): number|nil clamped multiplier while active

---@class Pndm.FamTrickInfo
---@field index? integer 1-based position in the context list
---@field card userdata live `BCS_FamSkillItemDataAsset`
---@field id? integer `SkillItemID`
---@field name? string localized display name
---@field requiredAlcohol? integer
---@field requiredAlcoholPercent? integer
---@field changeCost? integer
---@field usable? boolean native `HasUsableTrick()` result

---@class Pndm.OpponentTrickContext
---@field hand Pndm.FamTrickInfo[] Femme's current/available Trick cards
---@field glasses Pndm.GlassInfo[] glasses remaining on the board
---@field candidate? Pndm.FamTrickInfo the card the vanilla AI proposed
---@field partner? Pndm.FamTrickInfo partner card for a combo application
---@field combo boolean true for a combo decision
---@field turn? integer
---@field phase? Pndm.BattlePhase

---@alias Pndm.OpponentTrickResult nil|false|"skip"|integer|userdata|{ card?: integer|userdata, id?: integer, index?: integer, partner?: integer|userdata, skip?: boolean }

---@class Pndm.HandLimitOptions
---@field overflow? boolean show the overflow panel when the native hand widget cannot reach every card (default true)

---@class Pndm.HandLimitToken
---@field set fun(self: Pndm.HandLimitToken, maxCards: integer|nil): boolean, string|nil
---@field clear fun(self: Pndm.HandLimitToken): boolean
---@field active fun(self: Pndm.HandLimitToken): boolean
---@field value fun(self: Pndm.HandLimitToken): integer|nil nil while unlimited
---@field unlimited fun(self: Pndm.HandLimitToken): boolean

---@class Pndm.Battle
---@field setSpeed fun(multiplier: number, opts?: Pndm.BattleSpeedOptions): Pndm.BattleSpeedToken|nil, string|nil scale battle animation play rates in 0.25..4.0 without global time dilation; restored on clear/disable
---@field onOpponentTrickSelect fun(fn: fun(ctx: Pndm.OpponentTrickContext): Pndm.OpponentTrickResult): fun(): boolean|nil, string|nil inspect Femme's hand/glasses when the game proposes a Trick, override or skip the card the normal `SuggestChangeRules` flow applies exactly once, and restore/vanilla on unsubscribe or disable
---@field setHandLimit fun(maxCards: integer|nil, opts?: Pndm.HandLimitOptions): Pndm.HandLimitToken|nil, string|nil override `GetHandLimit` (nil = unlimited, finite int32 values only), rebase external property changes, show a paged, clickable overflow panel, and restore the vanilla cap/errors on clear/disable
---@field onPhase fun(phaseOrOpts: Pndm.BattlePhase|Pndm.BattlePhaseOptions|fun(phase: Pndm.BattlePhase, state: Pndm.GameState), fn?: fun(phase: Pndm.BattlePhase, state: Pndm.GameState)): fun()
---@field everyNTurns fun(n: integer, optsOrFn: Pndm.BattleCadenceOptions|fun(turn: integer, state: Pndm.GameState), fn?: fun(turn: integer, state: Pndm.GameState)): fun()
---@field everyNGlasses fun(n: integer, optsOrFn: Pndm.BattleCadenceOptions|fun(count: integer, who: "player"|"fam", drink: table), fn?: fun(count: integer, who: "player"|"fam", drink: table)): fun()
---@field getGlasses fun(): Pndm.GlassInfo[]
---@field getGlassPositions fun(): Pndm.GlassPosition[] board index -> live actor identity/world position plus viewport coordinates when resolvable
---@field modifyGlass fun(target: integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata, patch: Pndm.GlassPatch): boolean, string|nil
---@field setGlassLabel fun(target: integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata, label: string): Pndm.GlassCommandToken|nil, string|nil call native `SetGlassLabel`; restored on clear/disable
---@field addGlass fun(drinkIdOrAsset: integer|userdata|{drinkId: integer}, opts?: { placer?: userdata }): Pndm.GlassCommandToken|nil, string|nil call native `AddGlassToBoard`; the added actor is removed again on clear/disable
---@field removeRandomGlass fun(opts?: { index?: integer, target?: integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata, glass?: integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata }|integer): Pndm.GlassCommandToken|nil, string|nil remove one random (or selected) glass from the board, `BCS_ActorSelectionSubsystem.RegisteredActors` and active selection candidates without destroying it; exact actor/neighbour registration and visibility are restored on clear/disable
---@field breakAllGlasses fun(opts?: table): Pndm.GlassCommandToken|nil, string|nil reversibly removes every current board glass from gameplay/selection registration (not just visibility); restores exact identities and registrations on clear/disable; does not produce shatter VFX
---@field arrangeGlassesSymmetric fun(spacingScale?: number): Pndm.GlassCommandToken|nil, string|nil call `ArrangeGlassesSymmetric`; exact per-glass transforms return on clear/disable
---@field setFamAlcoholMax fun(value: integer, opts?: table): Pndm.GlassCommandToken|nil, string|nil set Femme's cap independently of the player cap; restored on clear/disable
---@field countUpFamAlcoholMax fun(delta?: integer, opts?: table): Pndm.GlassCommandToken|nil, string|nil add to Femme's cap (default 1) independently of the player cap; restored on clear/disable
---@field forceGlassPick fun(whoOrTarget: "player"|"fam"|"bartender"|integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata, target?: integer|Pndm.BattleSlot|Pndm.GlassInfo|userdata): boolean, string|nil
---@field skipTurn fun(optsOrMode?: Pndm.SkipMode|Pndm.SkipOptions|fun(ctx: Pndm.SkipContext): boolean|Pndm.SkipMode): fun()
---@field skipSelection fun(optsOrWho?: Pndm.BattleWho|Pndm.SkipOptions|fun(ctx: Pndm.SkipContext): boolean): fun()
---@field skipConsumption fun(optsOrWho?: Pndm.BattleWho|Pndm.SkipOptions|fun(ctx: Pndm.SkipContext): boolean): fun()
---@field addTempCard fun(cardIdOrAsset: integer|userdata, opts?: Pndm.TempCardOptions): Pndm.TempCardToken|nil, string|nil
---@field removeTempCard fun(token: Pndm.TempCardToken): boolean
---@field endsCardPhase fun(guardOrId: boolean|integer|Pndm.CardPhaseGuardOptions|(fun(ctx: Pndm.CardPhaseContext): boolean?), maybeBool?: boolean): fun()
---@field excludeFromChaosTrick fun(spec: boolean|integer|integer[]|{ ids?: integer[], allCustom?: boolean }): Pndm.ChaosExclusionToken|nil, string|nil
---@field setMaxIntox fun(value: number, opts?: Pndm.MaxIntoxOptions): Pndm.MaxIntoxToken|nil, string|nil
