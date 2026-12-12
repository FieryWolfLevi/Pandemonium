---@meta
-- PandemoniumAPI: LuaLS annotations for extended `Mod.game.drinks` and `Mod.game.rules`.
-- Guide: docs/api/game_drinks_ext.md
-- Adds names to the `Mod.game` annotations in pandemonium.lua.
-- Read by lua-language-server only; never loaded by the game.

-----------------------------------------------------------------------------------------------
-- Extended drink definitions
-----------------------------------------------------------------------------------------------

---@class Pndm.DrinkerStatus
---@field alcohol number current intoxication (nil while no battle is running)
---@field max number current maximum intoxication

---@class Pndm.DrinkContext
---@field player? Pndm.DrinkerStatus
---@field fam? Pndm.DrinkerStatus
---@field level? integer current story/level number
---@field round? integer current round index
---@field turn? integer current turn on the battle subsystem
---@field difficulty? integer raw `GetDifficulty()` value
---@field challenge boolean true in 99 Showdowns / challenge mode
---@field rules integer[] active Femme rule ids, best effort (may be empty)

---@alias Pndm.Pool "start"|"special"|"rule"|"card"

---@alias Pndm.AlcoholFn fun(ctx: Pndm.DrinkContext): number

---@class Pndm.DrinkExt
---@field unlockedBySoul? integer add only, initially locked until a permanent soul with this ID is acquired
---@field alcohol? number|Pndm.AlcoholFn number = fixed ABV; function = dynamic ABV evaluated before each lineup
---@field tp? integer challenge bonus 1..3
---@field pool? Pndm.Pool start (normal deck), special (House Special), rule, card
---@field cards? table<integer, integer> card id -> draw weight; the base map is 70/20/10 for ids 1/2/3
---@field name? string|table<string, string> localized literals, e.g. `{ en = "Brew", ja = "..." }`
---@field description? string|table<string, string> localized literals
---@field reaction? string|string[] dialogue text keys stored for reaction scripts

---@class Pndm.DrinkEntryExt : Pndm.DrinkEntry
---@field unlockedBySoul? integer soul ID declared by the drink
---@field pool? Pndm.Pool
---@field cards? table<integer, integer> effective card weight map (70/20/10 defaults + overrides)
---@field cardOverrides? table<integer, integer> only the entries a mod set
---@field reaction? string[] stored reaction text keys
---@field alcoholDynamic? boolean true when the definition uses an alcohol function
---@field nameByLang? table<string, string> all localized name literals
---@field descriptionByLang? table<string, string> all localized description literals

-----------------------------------------------------------------------------------------------
-- Extended drink facade
-----------------------------------------------------------------------------------------------

---@alias Pndm.LineupHandler fun(ids: integer[], ctx: Pndm.DrinkContext)

---@class Pndm.GameDrinksExt
---@field add fun(def: Pndm.DrinkDef|Pndm.DrinkExt): boolean|nil, string|nil
---@field addFromFile fun(rel?: string): integer|nil, string|nil
---@field modify fun(id: integer, patch: Pndm.DrinkExt): boolean|nil, string|nil
---@field get fun(id: integer): Pndm.DrinkEntryExt|nil
---@field list fun(): Pndm.DrinkEntryExt[]
---@field unlock fun(id: integer): boolean|nil, string|nil
---@field lineup fun(): integer[] three ids seen at the last `SetupDrinkDeck` (empty before the first battle)
---@field refresh fun(id?: integer): boolean re-evaluates dynamic ABV / re-applies card weights now
---@field probe fun(id?: integer): table|nil, string|nil diagnostic: candidate engine properties and found fields

-----------------------------------------------------------------------------------------------
-- Extended rules facade
-----------------------------------------------------------------------------------------------

---@class Pndm.GameRulesExt
---@field set fun(name: string, value: number): boolean|nil, string|nil `freeChanges` / `changeCost` fail soft if the field is unknown
---@field get fun(name: string): number|nil, string|nil
---@field clear fun(name: string)
---@field names fun(): string[]
---@field probe fun(): table list candidate fields for freeChanges / changeCost with their values

-----------------------------------------------------------------------------------------------
-- Event
-----------------------------------------------------------------------------------------------
-- `Mod.game.on("lineup", fn)` - fn(ids: integer[], ctx: Pndm.DrinkContext); edit `ids` in place.
-- The event is emitted from a best-effort post/pre hook of BCS_MainGameSubsystem:SetupDrinkDeck and is
-- Experimental until the lineup property is confirmed in the game; use Mod.game.drinks.probe().
