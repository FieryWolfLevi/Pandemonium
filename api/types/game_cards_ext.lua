---@meta
-- PandemoniumAPI: LuaLS annotations for script-effect cards, transient tokens and the level table.
-- Guide: docs/api/game_cards_ext.md
-- Read by lua-language-server only; never loaded by the game.

---------------------------------------------------------------------------------------------------
-- Script-effect cards
---------------------------------------------------------------------------------------------------

---One drinker's live state at the moment a script card is used. `object` is the live
---BCS_DrinkerStatusComponent, so advanced mods can read/write more fields.
---@class Pndm.DrinkerState
---@field alcohol number current intoxication
---@field max number maximum intoxication
---@field object any live status component

---Context passed to `onUse(ctx)` of a script-effect card. Every helper is best effort and
---returns `false, err` (never throws) when the related game object was not found.
---@class Pndm.CardUseContext
---@field id integer the card's skill-item id
---@field trickId integer same as `id`
---@field name? string card name from the `trickUsed` event
---@field info table raw `trickUsed` event payload
---@field rank integer 1..4, computed from the card's required-alcohol thresholds
---@field previousRank? integer previous rank when called from `onRankChange`
---@field player? Pndm.DrinkerState snapshot before the callback
---@field fam? Pndm.DrinkerState snapshot before the callback
---@field revealGlass fun(i: integer): boolean, string|nil reveal the i-th glass (1-based)
---@field setGlassAlcohol fun(i: integer, value: number): boolean, string|nil set a glass's ABV
---@field addAlcohol fun(who: "player"|"fam", amount: number): boolean, string|nil add/remove intoxication
---@field giveCard fun(id: integer): boolean, string|nil put a card into the player's hand

---Per-rank configuration entry for `Mod.addCard`.
---@class Pndm.CardRankDef
---@field requiredAlcohol? integer minimum intoxication for this rank
---@field description? string|table<string, string> localized or plain description for this rank
---@field art? string relative/absolute image path for this rank
---@field icon? string alias of `art`
---@field params? table effect parameters for this rank

---Structured art configuration for `Mod.addCard`.
---@class Pndm.CardArtConfig
---@field ranks? string[]|table<string, string> 1..4 image paths
---@field background? string background image path
---@field fallback? string fallback image path when a rank art file is missing

---Extended fields of `Mod.addCard(def)` and `Mod.game.tricks.add(def)`.
---@class Pndm.CardDef : Pndm.TrickDef
---@field id integer >= 1000
---@field name string|table<string, string> card name or localized map `{ en = ..., ja = ... }`
---@field description? string|string[]|table<string, string|string[]> description or per-rank / localized text
---@field template? integer base trick id to clone (default 3, or 1 when `onUse` is set)
---@field drawRate? integer 0..1000
---@field requiredAlcohol? integer|integer[] threshold or 1..4 thresholds
---@field special? boolean
---@field unlock? boolean default true
---@field icon? string single art path
---@field art? string|string[]|Pndm.CardArtConfig single path, 1..4 paths, or art config (auto-discovers `card_1.png`..`card_4.png` when omitted)
---@field icons? string[]|table<string, string> 1..4 rank art paths
---@field background? string background image path
---@field fallback? string fallback image path
---@field ranks? table<integer|string, Pndm.CardRankDef> structured 4-rank definitions (keys 1..4)
---@field params? table effect numbers
---@field rankParams? table<integer|string, table> per-rank effect numbers
---@field onUse? fun(ctx: Pndm.CardUseContext) scripted effect callback
---@field neutralize? boolean default true for script cards
---@field onRankChange? fun(ctx: Pndm.CardUseContext) called when player intoxication crosses a rank threshold

---Extended fields of `Mod.game.tricks.add(def)` (merged into Pndm.TrickDef).
---@class Pndm.TrickDef
---@field art? string|string[]|Pndm.CardArtConfig
---@field icons? string[]|table<string, string>
---@field background? string
---@field fallback? string
---@field ranks? table<integer|string, Pndm.CardRankDef>
---@field onUse? fun(ctx: Pndm.CardUseContext) makes this a script-effect card; the card is cloned from `template`
---@field neutralize? boolean default true; zero the known effect numbers so the template does nothing visible
---@field onRankChange? fun(ctx: Pndm.CardUseContext) called when player intoxication crosses a rank threshold

---------------------------------------------------------------------------------------------------
-- Transient tokens
---------------------------------------------------------------------------------------------------

---Definition of `Mod.game.tricks.addToken(def)`.
---@class Pndm.TokenDef
---@field id integer >= 1000
---@field name string
---@field template? integer default 101 (Demon's Liver); 201 is Bad Buzz
---@field perGlass? number per-glass amount written to the effect's `Value`
---@field turns? integer default 2; applied best effort (the template already expires after two turns)
---@field drawRate? integer
---@field requiredAlcohol? integer|integer[]
---@field description? string|string[]
---@field icon? string relative PNG path
---@field special? boolean
---@field unlock? boolean
---@field params? table extra effect numbers (Value/Multiply/Multiplier/AlcoholMultiplier/RandomPercent)

---@class Pndm.TokenInfo
---@field id integer
---@field name string
---@field template integer 101 (Demon's Liver) or 201 (Bad Buzz)
---@field perGlass? number
---@field turns integer
---@field tuned boolean the engine asset was found and tuning was attempted
---@field turnsSet? boolean a turn/duration property accepted the value

---Extended `Mod.game.tricks` methods.
---@class Pndm.GameTricks
---@field addToken fun(def: Pndm.TokenDef): boolean|nil, string|nil
---@field tokens fun(): Pndm.TokenInfo[]

---------------------------------------------------------------------------------------------------
-- Character Level table (distinct from DA_GameLevel_* Story Level assets)
---------------------------------------------------------------------------------------------------

---One Character Level row of DT_PlayerLevelStatus. Fields are `nil` when that column could not be resolved.
---@class Pndm.LevelRow
---@field level integer
---@field key string row name as stored in the DataTable
---@field xp? integer
---@field xpHard? integer
---@field alcoholMax? integer
---@field initialHand? integer
---@field handLimit? integer
---@field lives? integer
---@field lp? integer alias of `lives`
---@field trickCount? integer
---@field soulCapacity? integer
---@field names table<string, string> canonical field -> runtime struct field name
---@field missing string[] canonical fields that could not be read

---Fields accepted by `Mod.game.levels.modify(level, patch)`.
---@class Pndm.LevelPatch
---@field xp? integer
---@field alcoholMax? integer
---@field initialHand? integer
---@field handLimit? integer
---@field lives? integer

---@class Pndm.LevelProbe
---@field path string
---@field found boolean
---@field name? string full name of the DataTable
---@field rows? integer
---@field keys? string[] first 25 row names
---@field rawValuePointers? integer rows whose value is a raw address (unreadable today)
---@field mapping? table<string, string> canonical field -> resolved struct field
---@field unresolved? string[]
---@field firstRow? table candidate fields read from the first row
---@field firstRowValues? table canonical fields of the first row
---@field error? string

---@class Pndm.LevelExtendOptions
---@field maxLevel? integer new max character level (>= 20)
---@field xpCap? integer custom XP cap (>= 0)
---@field levels? table<integer, Pndm.LevelPatch> explicit row definitions for levels > 20
---@field curve? fun(level: integer): Pndm.LevelPatch generator for levels > 20

---@class Pndm.StoryExtendOptions
---@field maxStoryLevel integer new max story level (>= 3)
---@field levels? table<integer, table> optional per-story-level overrides

---@class Pndm.ExtensionHandle
---@field active boolean
---@field off fun(self: Pndm.ExtensionHandle): boolean
---@field isActive fun(self: Pndm.ExtensionHandle): boolean

---@class Pndm.GameLevels
---@field get fun(level: integer): Pndm.LevelRow|nil, string|nil
---@field modify fun(level: integer, patch: Pndm.LevelPatch): boolean|nil, string|nil
---@field count fun(): integer, string|nil
---@field probe fun(): Pndm.LevelProbe
---@field extend fun(opts: Pndm.LevelExtendOptions): boolean, Pndm.ExtensionHandle|string|nil
---@field setMaxLevel fun(maxLevel: integer, curveOrTable?: (fun(level: integer): table)|table): boolean, Pndm.ExtensionHandle|string|nil
---@field setXPCap fun(cap: integer): boolean, Pndm.ExtensionHandle|string|nil
---@field getExtended fun(level: integer): table|nil
---@field extendStory fun(opts: Pndm.StoryExtendOptions): boolean, Pndm.ExtensionHandle|string|nil
---@field getStoryLevel fun(): integer|nil
---@field setStoryLevel fun(level: integer): boolean, string|nil
---@field getMaxStoryLevel fun(): integer|nil

---Extended `Mod.game` fields (merged into Pndm.Game).
