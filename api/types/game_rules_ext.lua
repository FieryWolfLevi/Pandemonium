---@meta
-- PandemoniumAPI: LuaLS annotations for Femme rules (`Mod.game.famRules`) and Femme AI and state (`Mod.game.fam`).
-- Guide: docs/api/fam_rules.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.FamRule
---@field id integer 1..19 for the game's rules, >= 1000 for mod rules
---@field name string
---@field description string
---@field category string|nil
---@field textKey string|nil localization key, when the asset uses one
---@field custom boolean true for rules registered with famRules.add
---@field loaded boolean true when the data asset is available in this session
---@field levels integer[] story levels whose pool contains this rule (1..5)
---@field active boolean true when the live battle reports this rule as active

---@class Pndm.FamChallengeMultipliers
---@field coinGain? number
---@field famCoinGain? number
---@field coinCost? number

---@class Pndm.FamRuleDef
---@field id integer >= 1000
---@field name string
---@field description? string
---@field category? string
---@field levels? integer[] default {3,4,5}
---@field template? integer existing rule id to clone (default 1)
---@field onApply? fun(ctx: Pndm.FamRuleCtx) called when the rule becomes active
---@field onTurn? fun(ctx: Pndm.FamRuleCtx) called on each turn while active
---@field onRemove? fun(ctx: Pndm.FamRuleCtx) called when the rule stops being active
---@field everyGlasses? integer positive interval in Femme drink notifications, counted per round
---@field everyTurns? integer positive turn interval, counted per round
---@field everyRounds? integer positive round interval, counted per run from registration
---@field onTrigger? fun(ctx: Pndm.FamRuleTriggerCtx) called at a cadence threshold while the rule is active
---@field rerolls? integer number of free rerolls per battle/turn (0..99) while active
---@field hiddenAbvs? boolean|integer[] `true` or list of drink ids whose ABV UI is hidden while active
---@field hiddenAbv? boolean|integer[] alias for `hiddenAbvs`
---@field excludeFromChaosTrick? boolean|integer[] `true` (all custom tricks) or list of trick ids protected from Chaos Trick while active
---@field challengeMultiplier? number multiplier in (0, 100] applied to `coinGain` and `famCoinGain` during Challenge runs while active
---@field challengeBonusMul? number alias for `challengeMultiplier`
---@field challengeMultipliers? Pndm.FamChallengeMultipliers per-key multipliers applied during Challenge runs while active

---@class Pndm.FamRuleCtx
---@field id integer
---@field name string
---@field rule Pndm.FamRuleDef
---@field rules integer[] all rule ids active in this turn
---@field fam Pndm.FamState|nil
---@field game Pndm.GameState|nil

---@class Pndm.FamRuleTriggerCtx : Pndm.FamRuleCtx
---@field trigger "glasses"|"turns"|"rounds"
---@field count integer count for the triggering interval

---@class Pndm.FamRuleChanged
---@field rules integer[] active rules after the change
---@field previous integer[] active rules before the change
---@field added integer[]
---@field removed integer[]
---@field initial? boolean true for the first observation of a battle

---@class Pndm.GameFamRules
---@field events string[] currently {"ruleChanged"}
---@field builtin integer[] ids of the game's 18 rules
---@field list fun(): Pndm.FamRule[]
---@field get fun(id: integer): Pndm.FamRule|nil, string|nil
---@field pool fun(level: integer): integer[]|nil, string|nil returns matching ids (read)
---@field pool fun(level: integer, spec: integer[]|{add?: integer[], remove?: integer[]}): integer[]|nil, string|nil applies a patch and returns the new pool
---@field setPool fun(level: integer, spec: integer[]|{add?: integer[], remove?: integer[]}): boolean, string|nil replaces or patches a level pool
---@field add fun(def: Pndm.FamRuleDef): boolean, string|nil
---@field trigger fun(id: integer): boolean, string|nil best effort (experimental game entry point)
---@field on fun(event: "ruleChanged", fn: fun(ev: Pndm.FamRuleChanged)): fun() returns an unsubscribe function

---@class Pndm.FamGlass
---@field index integer 1-based index to return from the onPick callback
---@field obj any the glass UObject (also available as `object`)
---@field object any
---@field DrinkID? integer
---@field Alcohol? number
---@field selectable? boolean
---@field IsSelected? boolean
---@field bSelected? boolean

---@class Pndm.FamState
---@field alcohol number|nil current intoxication of Femme
---@field max number|nil maximum intoxication of Femme
---@field level integer|nil story level
---@field round integer|nil round index
---@field turn any|nil battle turn
---@field gauge number|nil fam-rule gauge, when the game exposes it
---@field rules integer[] currently active rule ids
---@field lastPick? { index: integer }

---@class Pndm.GameFam
---@field state fun(): Pndm.FamState|nil, string|nil
---@field onPick fun(fn: fun(glasses: Pndm.FamGlass[]): integer|nil): fun() returns an unsubscribe function
