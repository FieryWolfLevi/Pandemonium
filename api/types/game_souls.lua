---@meta
-- PandemoniumAPI: LuaLS annotations for souls and economy in `Mod.game`, and the per-run store `Mod.run`.
-- Guide: docs/api/souls_economy.md
-- Read by lua-language-server only; never loaded by the game.

-----------------------------------------------------------------------------------------------
-- Souls
-----------------------------------------------------------------------------------------------

---@class Pndm.SoulTextKeys
---@field name string text key of the display name
---@field text string text key of the description
---@field rank1? string text key of the first rank line
---@field rank2? string text key of the second rank line

---@class Pndm.SoulEntry
---@field id integer numeric soul id (custom souls keep the id passed to add)
---@field soulId? string FName soul identifier (e.g. `"PNDM_Soul_2001"` or `"SOULS_COMMON_BLESSED01"`)
---@field name string display name
---@field description string
---@field price integer|nil coin price
---@field spawn string|number|nil spawn point name (`"WallMirror"`, `"ToiletMirror"`, ...) or enum value
---@field spawnValue integer|nil numeric EBCS_SearchModeInteractPointID value
---@field slots? (string|integer)[] list of search-mode slots (`FixedSpotCandidates`)
---@field duration "permanent"|"nextRound"|"unknown"
---@field custom boolean registered by a mod
---@field loaded boolean asset realized in the running game
---@field asset string short asset name (`DA_Soul_Unique_Greed_01`)
---@field kind string|nil `"Unique"`, `"Common"`, `"Special"` or `"Custom"`
---@field tier string|nil two-digit tier of the asset name, e.g. `"01"`
---@field path string full object path (or the generated path before realization)
---@field textKeys Pndm.SoulTextKeys
---@field object? userdata the UBCS_SoulDataAsset (advanced use)

---@class Pndm.SoulSwallowContext
---@field soul Pndm.SoulEntry
---@field id integer
---@field name string
---@field path string
---@field price integer|nil
---@field spawn string|number|nil
---@field duration string
---@field source "hook"|"poll"|"unknown"
---@field object? userdata

---@class Pndm.SoulPassiveEffect
---@field alcoholMaxBonus? integer
---@field freeChangeCountBonus? integer
---@field handLimitBonus? integer

---@class Pndm.SoulNextRoundEffect
---@field alcoholMaxBonus? integer
---@field coinGainedMultiplier? number
---@field freeChangeCountBonus? integer
---@field requiredAlcoholOffset? integer

---@class Pndm.SoulAcquireOpts
---@field duration? "permanent"|"nextRound" override the soul's default duration
---@field force? boolean fallback to direct count/pending update if AcquireSoul returns false (default true)

---@class Pndm.SoulGrantEntry
---@field id integer
---@field soulId string
---@field duration "permanent"|"nextRound"
---@field count integer
---@field soul Pndm.SoulEntry|nil

---@class Pndm.SoulDef
---@field id integer `>= 1000` and `<= 99999`
---@field soulId? string optional FName soul identifier (defaults to `"PNDM_Soul_<id>"`)
---@field name string
---@field description? string
---@field price? integer 0..99999 (default 50)
---@field spawn? string|integer|(string|integer)[] `"bar"` (=WallMirror), `"restroom"` (=ToiletMirror) or an enum name/value (or array)
---@field slots? string|integer|(string|integer)[] alias of `spawn` for one or more existing search-mode slots
---@field duration? "permanent"|"nextRound" (default `"permanent"`)
---@field template? string|integer existing soul id, asset name or full path
---@field unlocksDrink? integer drink ID to unlock after acquisition of a permanent soul
---@field passiveEffect? Pndm.SoulPassiveEffect permanent passive modifiers written to `PassiveEffect`
---@field nextRoundEffect? Pndm.SoulNextRoundEffect next-round modifiers written to `NextRoundEffect`
---@field onSwallow? fun(ctx: Pndm.SoulSwallowContext)
---@field enabled? boolean

---@class Pndm.SoulPatch
---@field name? string
---@field description? string
---@field price? integer
---@field spawn? string|integer|(string|integer)[]
---@field slots? string|integer|(string|integer)[]
---@field duration? "permanent"|"nextRound"
---@field enabled? boolean

---@class Pndm.GameSouls
---@field list fun(): Pndm.SoulEntry[] game and custom souls, sorted by id
---@field get fun(nameOrPath: string|integer): Pndm.SoulEntry|nil, string|nil
---@field modify fun(nameOrPath: string|integer, patch: Pndm.SoulPatch): boolean, string|nil
---@field add fun(def: Pndm.SoulDef): boolean, string|nil clone + register a custom soul
---@field acquire fun(nameOrPath: string|integer, opts?: Pndm.SoulAcquireOpts): boolean, string|nil acquire/grant a soul
---@field grant fun(nameOrPath: string|integer, duration?: "permanent"|"nextRound"): boolean, string|nil grant a soul with explicit duration
---@field isOwned fun(nameOrPath: string|integer): boolean true if currently owned or active for next round
---@field isActive fun(nameOrPath: string|integer): boolean alias of isOwned
---@field getAcquired fun(): Pndm.SoulGrantEntry[] currently owned/active souls
---@field assignSlot fun(spot: string|integer, nameOrPath: string|integer): boolean, string|nil assign a soul to an existing search slot
---@field getAssigned fun(spot: string|integer): Pndm.SoulEntry|nil, string|nil get the soul currently assigned to a slot
---@field on fun(event: "swallow", fn: fun(ctx: Pndm.SoulSwallowContext)): fun() returns an unsubscribe function

-----------------------------------------------------------------------------------------------
-- Player stats / keys
-----------------------------------------------------------------------------------------------

---@class Pndm.PlayerState
---@field alcohol number|nil current intoxication of the player
---@field alcoholMax number|nil
---@field lives integer|nil
---@field coins integer|nil
---@field playerLevel integer|nil character level (1..20)
---@field level integer|nil current game level
---@field round integer|nil current round index

---@class Pndm.GamePlayer
---@field getCoins fun(): integer|nil current coins (nil before a run)
---@field addCoins fun(n: number): boolean, string|nil add (or subtract) coins
---@field setCoins fun(n: number): boolean, string|nil set coins (>= 0); applied as an AddCoin delta so the HUD updates
---@field get fun(): Pndm.PlayerState|nil
---@field setAlcohol fun(value: number): boolean, string|nil clamped to 0..alcoholMax
---@field setAlcoholMax fun(value: number): boolean, string|nil
---@field addLives fun(n: integer): boolean, string|nil may be negative
---@field setLives fun(n: integer): boolean, string|nil
---@field getCoins fun(): integer|nil current coin balance when available
---@field addCoins fun(n: integer): boolean, string|nil alias of Mod.game.addCoins
---@field setCoins fun(n: integer): boolean, string|nil alias of Mod.game.setCoins
---@field getLevel fun(): integer|nil current character level
---@field setLevel fun(level: integer): boolean, string|nil set character level (supports > 20 when extended)
---@field addLevel fun(delta: integer): boolean, string|nil add/subtract character levels
---@field getMaxLevel fun(): integer|nil effective max character level
---@field getXP fun(): integer|nil current total XP
---@field setXP fun(xp: integer): boolean, string|nil set total XP (respects extended XP cap)
---@field addXP fun(delta: integer): boolean, string|nil add/subtract XP
---@field getXPCap fun(): integer|nil extended XP cap if set
---@field getStoryLevel fun(): integer|nil current story level
---@field setStoryLevel fun(level: integer): boolean, string|nil set story level (supports extended story levels)
---@field getMaxStoryLevel fun(): integer|nil effective max story level

---@class Pndm.GameKeys
---@field has fun(name: "Silver"|"Gold"|"GoddessFragment"|string): boolean|nil, string|nil
---@field list fun(): string[] the built-in key names

-----------------------------------------------------------------------------------------------
-- Mod.game extensions
-----------------------------------------------------------------------------------------------

---Game event added by api/game_souls.lua.

---coinsChanging(delta: integer, source: string) -> number|nil
---Return a different number to change the amount passed to `BCS_PlayerProgressSubsystem:AddCoin`.
---@alias Pndm.CoinsChangingHandler fun(delta: integer, source: string): number|nil

-----------------------------------------------------------------------------------------------
-- Mod.run
-----------------------------------------------------------------------------------------------

---@class Pndm.RunResetContext
---@field id string id of the new run
---@field previousId string|nil
---@field reason "manual"|"newGame"|"perdition"|"ending"|"init"|string
---@field started number|nil
---@field endingId? string "END_NNN" when reason == "ending" (or "perdition" from END_000)
---@field detail? table raw lifecycle payload (gameOver/ending info)

---@class Pndm.Run
---@field id fun(): string id of the current run
---@field get fun(key: string, default?: any): any
---@field set fun(key: string, value: any): boolean, string|nil values must be JSON-encodable; nil deletes
---@field delete fun(key: string): boolean, string|nil
---@field all fun(): table<string, any>
---@field reset fun(reason?: string): string starts a new run and returns its id
---@field onReset fun(fn: fun(ctx: Pndm.RunResetContext)): fun() returns an unsubscribe function
---@field started fun(): number|nil creation time of the current run
---@field load fun(): table load the backing record for the current run
---@field track fun(state: table): boolean internal lifecycle position tracking
---@field onGameStart fun(state: table): boolean internal start notification that can reset run data
---@field close fun() detach the run store and clear reset handlers
