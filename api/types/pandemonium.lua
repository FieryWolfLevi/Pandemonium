---@meta
-- PandemoniumAPI: LuaLS annotations for the `Mod` table available in every mod's environment.
-- Guide: docs/MODDING.md
-- Read by lua-language-server only; never loaded by the game.

------------------------------------------------------------------------------------------------
-- mod.json (see api/mod.schema.json)
------------------------------------------------------------------------------------------------

---@alias Pndm.SettingType "bool"|"number"|"choice"|"key"|"string"

---@class Pndm.Setting
---@field key string letters, digits, `_`
---@field label string
---@field description? string
---@field type Pndm.SettingType
---@field default any
---@field min? number `number` settings: clamp minimum
---@field max? number `number` settings: clamp maximum
---@field step? number `number` settings: snap step
---@field choices? string[] `choice` settings: allowed values
---@field maxLength? integer `string` settings (default 256)

---@class Pndm.UpdateGithub
---@field github string GitHub repository as `owner/repo`
---@field asset? string release asset glob (default `<id>-*.zip`)

---@class Pndm.UpdateUrl
---@field url string https:// URL of an update manifest JSON

---@alias Pndm.Update Pndm.UpdateGithub|Pndm.UpdateUrl

---@class Pndm.UpdateManifest
---@field version string new mod version (semver)
---@field download string https:// URL of the new mod zip
---@field sha256? string SHA-256 of the zip
---@field notes? string release notes
---@field api? string semver range of the mod API the new version needs
---@field game? string game version the new version was tested on

---@class Pndm.NativeEntry
---@field path string relative .dll/.asi path inside the mod folder
---@field sha256 string pinned SHA-256 (64 hex characters)
---@field architecture "x64"|"x86"|"arm64" declared PE architecture; only x64 is loaded
---@field role "standalone"|"proxy" standalone DLL loaded by PandemoniumLoader, or proxy (blocked/external)
---@field settings? string[] optional adjacent companion settings files validated inside the mod folder
---@field gameBuildSha256? string optional pinned game executable SHA-256

---@class Pndm.Manifest
---@field format 1
---@field id string letters, digits, `_`; equals the folder name
---@field name string
---@field version string semver
---@field api? string semver range of the mod API, e.g. "^1.0"
---@field apiVersion? string semver range or version of the mod API (alias for api)
---@field game? string tested game version
---@field author? string
---@field description? string
---@field icon? string relative PNG path (default icon.png)
---@field lua? string entry script (default main.lua)
---@field paks? boolean false ignores paks/
---@field dependencies? string[] mod ids loaded first
---@field loadAfter? string[] optional mod ids loaded first if present and enabled
---@field loadStage? "ready"|"early" load stage ("ready" default, "early" opt-in)
---@field luaCompat? "extlua-4.0-subset-v1" explicit per-mod external-runtime 4.0-style Lua subset mode (H48)
---@field nativeEntry? Pndm.NativeEntry explicit standalone native DLL entry (disabled by default; restart required)
---@field saveNamespace? string persistent storage namespace for Mod.storage
---@field settings? Pndm.Setting[]
---@field update? Pndm.Update GitHub repo or an external update manifest URL
---@field homepage? string https:// project page
---@field issues? string https:// issue tracker
---@field license? string SPDX identifier or short license name
---@field authors? string[] people who made the mod

------------------------------------------------------------------------------------------------
-- Shared types
------------------------------------------------------------------------------------------------

---@class Pndm.FeatureInfo
---@field id string public API path or feature name
---@field stability "stable"|"experimental"|"deprecated"
---@field minimumLoader string minimum known PandemoniumLoader version
---@field minimumApi string minimum mod API version
---@field description? string short feature description
---@field available boolean true when this loader provides the feature
---@field upgrade string loader update URL

---@class Pndm.Features
---@field has fun(id: string): boolean true when this loader provides the public API feature
---@field require fun(id: string): boolean, string|nil true, or false and an actionable upgrade message for older 1.4.0 loaders
---@field get fun(id: string): Pndm.FeatureInfo|nil
---@field list fun(): string[] installed feature ids, sorted

---@class Pndm.TimerHandle
---@field cancel fun(self: Pndm.TimerHandle)
---@field isActive fun(self: Pndm.TimerHandle): boolean

---@class Pndm.KeyHandle
---@field signature string
---@field id? integer native bind id
---@field isActive fun(self: Pndm.KeyHandle): boolean
---@field unbind fun(self: Pndm.KeyHandle): boolean removes the native bind

---@class Pndm.HookHandle
---@field path string function path the hook was registered for
---@field id? integer first native registration id
---@field ids? integer[] distinct native registration ids
---@field isActive fun(self: Pndm.HookHandle): boolean
---@field unhook fun(self: Pndm.HookHandle): boolean removes the native hook

---@class Pndm.ObjectHookHandle
---@field classPath? string
---@field id? integer native notification id
---@field isActive fun(self: Pndm.ObjectHookHandle): boolean
---@field unhook fun(self: Pndm.ObjectHookHandle): boolean removes the native listener

---@class Pndm.KeyModifiers
---@field ctrl? boolean
---@field shift? boolean
---@field alt? boolean

---@class Pndm.GameInfo
---@field version string|nil game version, e.g. "1.0.0"
---@field build string|nil Steam build id
---@field source "title"|"steam"|"cache"|nil

---@class Pndm.Random
---@field next fun(self: Pndm.Random): number 0..1
---@field int fun(self: Pndm.Random, a: integer, b: integer): integer
---@field pick fun(self: Pndm.Random, list: any[]): any

------------------------------------------------------------------------------------------------
-- Mod.log / config
------------------------------------------------------------------------------------------------

---@class Pndm.Log
---@overload fun(fmt: string, ...: any)
---@field info fun(fmt: string, ...: any)
---@field warn fun(fmt: string, ...: any)
---@field error fun(fmt: string, ...: any)
---@field debug fun(fmt: string, ...: any) prints only when `"debug": true` is set in PandemoniumLoader/config/state.json

---@class Pndm.Config
---@field get fun(key: string): any current value (default if never changed)
---@field set fun(key: string, value: any): boolean, string|nil validates and saves; does not call your onConfigChanged

------------------------------------------------------------------------------------------------
-- Mod.timer / keys / data / events / util / lang
------------------------------------------------------------------------------------------------

---@class Pndm.ScheduleOptions
---@field cancelOnBattleEnd? boolean cancel if a battle ends before execution
---@field scope? "battle"|"mod" scheduling lifetime scope

---@class Pndm.Timer
---@field cancelAll fun() cancels all timers owned by this mod
---@field after fun(ms: integer, fn: fun()): Pndm.TimerHandle
---@field every fun(ms: integer, fn: fun()): Pndm.TimerHandle minimum 10 ms
---@field nextFrame fun(fn: fun())

---@class Pndm.Keys
---@field bind fun(keyOrSettingKey: string, fn: fun(), mods?: Pndm.KeyModifiers): Pndm.KeyHandle|nil, string|nil
---@field fromSetting fun(settingKey: string): any|nil the `Key` enum value of a `key` setting

---@class Pndm.Data
---@field get fun(key: string, default?: any): any
---@field set fun(key: string, value: any): boolean, string|nil
---@field delete fun(key: string): boolean, string|nil
---@field all fun(): table<string, any>
---@field clear fun()
---@field flush fun() write to disk now (writes are debounced ~1 s)

---@class Pndm.Events
---@field emit fun(name: string, ...: any): integer publishes "<YourId>:name"; returns handlers run
---@field on fun(name: string, fn: fun(...: any)): fun() returns an off() function

---@class Pndm.Json
---@field encode fun(v: any): string
---@field decode fun(s: string): any, string|nil
---@field array fun(t?: table): table marks a table as a JSON array

---@class Pndm.Util
---@field deepCopy fun(v: any): any
---@field merge fun(base: table, over: table): table new table, deep
---@field clamp fun(x: number, lo: number, hi: number): number
---@field lerp fun(a: number, b: number, t: number): number
---@field round fun(x: number, decimals?: integer): number
---@field trim fun(s: string): string
---@field split fun(s: string, sep: string): string[] plain separator
---@field startsWith fun(s: string, prefix: string): boolean
---@field endsWith fun(s: string, suffix: string): boolean
---@field keys fun(t: table): any[]
---@field values fun(t: table): any[]
---@field contains fun(t: table, value: any): boolean
---@field format fun(fmt: string, ...: any): string never throws
---@field json Pndm.Json
---@field random fun(seed: integer): Pndm.Random same sequence on every platform

---@class Pndm.Lang
---@field t fun(key: string, args?: table): string looks up lang/<code>.json, then en, then the key
---@field current fun(): string
---@field set fun(code: string)

------------------------------------------------------------------------------------------------
-- Mod.game
------------------------------------------------------------------------------------------------

---@alias Pndm.GameEventName
---| "gameStart"
---| "roundChange"
---| "turnStart"
---| "drink"
---| "coinsChanged"
---| "dialogue"
---| "trickUsed"
---| "lifeLost"
---| "levelChange"
---| "phase"           experimental: see docs/api/game_phases.md
---| "alcoholChanged"  experimental
---| "cardTierChanged" experimental
---| "ruleChanged"     experimental
---| "battleEnd"       experimental
---| "reroll"          the bar's reroll button was pressed (fn(state))
---| "lineup"          experimental: editable three-drink lineup, see docs/api/game_drinks_ext.md
---| "coinsChanging"   pre-hook of AddCoin; the handler may return a new amount
---| "bunny"           experimental: rabbit interaction, see docs/api/lifecycle.md
---| "soulAcquired"    experimental: soul acquisition, fn(soulName, info)

---@class Pndm.GameState
---@field inGame boolean
---@field coins integer
---@field level integer
---@field round integer
---@field lifePoints integer
---@field alcoholMax number
---@field handLimit integer
---@field difficulty any
---@field challenge any
---@field tricks any
---@field turn any
---@field player any
---@field fam any

---@class Pndm.DrinkEntry
---@field id integer
---@field name string
---@field alcohol number
---@field tp number

---@class Pndm.DrinkEvent
---@field who "player"|"fam"
---@field drinks Pndm.DrinkEntry[]

---@class Pndm.DrinkConsumedContext
---@field id integer Custom drink ID
---@field who "player"|"fam"
---@field drink Pndm.DrinkEntry matching drink in the notification
---@field drinks Pndm.DrinkEntry[] all drinks in the same notification

---@class Pndm.DrinkDef
---@field id integer >= 1000
---@field name string
---@field alcohol? number
---@field tp? number
---@field template? any
---@field special? any
---@field icon? string
---@field description? string
---@field onlyByTransform? boolean
---@field followsBartender? boolean
---@field ignorePerGlassEffects? boolean
---@field unlock? any
---@field onConsumed? fun(ctx: Pndm.DrinkConsumedContext)
---@field unlockedBySoul? integer starts locked until a permanent soul with this ID is acquired

---@class Pndm.TrickDef
---@field id integer
---@field name string
---@field template any
---@field drawRate? number
---@field requiredAlcohol? number
---@field params? table
---@field rankParams? table
---@field description? string
---@field icon? string
---@field special? any
---@field unlock? any

---@class Pndm.GameDrinks: Pndm.GameDrinksExt
---@field add fun(def: Pndm.DrinkDef): boolean|nil, string|nil
---@field addFromFile fun(rel?: string): integer|nil, string|nil
---@field modify fun(id: integer, patch: table): boolean|nil, string|nil
---@field get fun(id: integer): table|nil
---@field list fun(): table[]
---@field unlock fun(id: integer): boolean|nil, string|nil

---@class Pndm.GameTricks
---@field add fun(def: Pndm.TrickDef): boolean|nil, string|nil
---@field addFromFile fun(rel?: string): integer|nil, string|nil
---@field modify fun(id: integer, patch: table): boolean|nil, string|nil
---@field list fun(): table[]
---@field give fun(id: integer): boolean|nil, string|nil

---@class Pndm.GameRules: Pndm.GameRulesExt
---@field set fun(name: string, value: number|boolean): boolean|nil, string|nil values are clamped
---@field get fun(name: string): any
---@field clear fun(name: string)
---@field names fun(): string[]

---@class Pndm.Game
---@field ruleNames fun(): string[] sorted base game rule names
---@field apiVersion string same as Mod.apiVersion
---@field loadData fun(rel: string): any, string|nil decode a JSON file of the mod folder
---@field drinks Pndm.GameDrinks
---@field tricks Pndm.GameTricks
---@field rules Pndm.GameRules
---@field state fun(): Pndm.GameState
---@field addCoins fun(n: integer): boolean|nil, string|nil
---@field setCoins fun(n: integer): boolean|nil, string|nil
---@field on fun(event: Pndm.GameEventName, fn: fun(...: any): any): fun() returns an unsubscribe function
---@field phase fun(): Pndm.BattlePhase|nil name of the active battle state ability (experimental)
---@field levels Pndm.GameLevels level table rows (experimental)
---@field famRules Pndm.GameFamRules Femme rule pools and custom rules (experimental)
---@field fam Pndm.GameFam Femme state and AI pick override (experimental)
---@field minigames Pndm.GameMinigames Heaven or Hell coin-flip and glass-pick minigame hooks
---@field souls Pndm.GameSouls souls (experimental)
---@field player Pndm.GamePlayer player intoxication / lives
---@field keys Pndm.GameKeys Silver / Gold / Goddess Fragment flags
---@field events string[] names accepted by `on`
---@field settings Pndm.GameSettings native user settings readback and change events

---@class Pndm.Assets
---@field texture fun(path: string): userdata|nil, string|nil PNG/JPG/BMP/TGA -> Texture2D, cached (more in api/types/assets.lua)

---@class Pndm.UI
---@field toast fun(text: string, seconds?: number): boolean on-screen notification (default 4 s)
---@field confirmSpend fun(opts: { cost: integer, title?: string, text?: string, onConfirm?: fun(cost: integer), onCancel?: fun(reason: string) }): boolean, Pndm.UIMessage|string|nil "spend N coins?" prompt; true and the modal handle when shown, or false and an error string; re-checks the balance on Confirm, deducts it, then calls onConfirm
---@field spendPrompt fun(opts: Pndm.UIConfirmSpendOptions): boolean, Pndm.UIMessage|string|nil preferred spelling for coin spending; true and the modal handle when shown, or false and an error string
---@field overlay fun(opts: { image: string, seconds?: number, fadeIn?: number, fadeOut?: number, fit?: "game"|"screen", preload?: boolean, zOrder?: integer }): { show: fun(self): boolean, hide: fun(self), preload: fun(self): boolean } full-picture image overlay with fades, built once and reused
---@field panel fun(opts?: Pndm.UIPanelOptions|string): Pndm.UIPanel runtime panel; a string is used as the title
---@field subtitle fun(text: string, seconds?: number): boolean bottom-centre subtitle (default 4 s, 0.5..30 s)
---@field message fun(title: string, text: string, buttons?: string[]|Pndm.UIMessageButton[]|table<string, any>, fn?: fun(label: string, index: integer, value: any)): Pndm.UIMessage modal message box
---@field focus Pndm.UIFocus CommonUI/UINavigation focus stack helpers
---@field buttonGuide Pndm.ButtonGuide BCS_ButtonGuideLibrary and button-guide glyph helpers

------------------------------------------------------------------------------------------------
-- Mod
------------------------------------------------------------------------------------------------

---@class Pndm.Mod: Pndm.Objects
---@field id string
---@field name string
---@field version string
---@field dir string mod folder relative to the game's working directory, ends with "/"
---@field loadStage "ready"|"early" load stage declared in mod.json ("ready" or "early")
---@field apiVersion string mod API semver string
---@field hasFeature fun(id: string): boolean true when this loader provides the public API feature; prefer this over assuming Mod.apiVersion alone
---@field requireFeature fun(id: string): boolean, string|nil true, or false and an actionable upgrade message for older 1.4.0 loaders
---@field features Pndm.Features runtime feature checks and metadata (same has/require as Mod.hasFeature/Mod.requireFeature)
---@field log Pndm.Log
---@field config Pndm.Config
---@field timer Pndm.Timer
---@field keys Pndm.Keys
---@field data Pndm.Data
---@field storage Pndm.Storage versioned persistent storage isolated by saveNamespace
---@field events Pndm.Events
---@field util Pndm.Util
---@field lang Pndm.Lang
---@field game Pndm.Game
---@field addDrink fun(def: Pndm.DrinkDef|Pndm.DrinkExt): boolean|nil, string|nil
---@field addCard fun(def: Pndm.CardDef|Pndm.TrickDef): boolean|nil, string|nil
---@field addRule fun(def: Pndm.FamRuleDef): boolean, string|nil
---@field addSoul fun(def: Pndm.SoulDef): boolean|nil, string|nil
---@field nextDrinkModifier fun(opts: Pndm.DrinkModifierOpts): Pndm.DrinkModifierHandle|nil, string|nil
---@field assets Pndm.Assets
---@field ui Pndm.UI
---@field safe Pndm.Safe lifetime-validated hooks, weak references, lookups, and property patches
---@field debug Pndm.Debug reflection dump / inspect (developer tool)
---@field enum Pndm.EnumApi enum name/value tables
---@field text Pndm.Text game localized text tables
---@field dialogue Pndm.Dialogue dialogue lines, voices, reactions (experimental)
---@field audio Pndm.Audio sound and voice playback
---@field media Pndm.Media video replacement and intro skip; path redirect and restore tested in the game
---@field world Pndm.World time scale, teleport, camera, HUD, zone (experimental)
---@field fx Pndm.FX drunk / post-process effects (experimental)
---@field console fun(cmd: string): boolean|nil, string|nil run an Unreal console command (shipping builds may ignore some)
---@field cutscene Pndm.Cutscene on-demand cutscenes with completion and safe interruption handling
---@field anim Pndm.Animation montage playback, chaining, safe interruption, and post-match transitions
---@field battle Pndm.Battle battle phase/cadence hooks, glass manipulation, turn/card-phase guards, and reversible animation speed
---@field net Pndm.Net Steamworks lobbies and P2P packet transport over Valve SDR relay
---@field bridge Pndm.Bridge opt-in localhost event bridge (experimental; disabled by default)
---@field run Pndm.Run per-run key/value data
---@field status Pndm.Status status effect stacking and expiry
---@field trophies Pndm.Trophies mod-local achievements
---@field random Pndm.Random deterministic seeded random streams
---@field counters Pndm.Counters persistent progression counters with thresholds
---@field effects Pndm.Effects shared cross-mod effect definitions and instances
---@field loader Pndm.Loader loader state, conflict inspection, and mod profiles
---@field input Pndm.Input controller and Steam Deck input awareness
---@field achievements Pndm.Achievements vanilla Steam achievement guard and local suppression boundary
---@field route Pndm.Routes multi-step state machines
---@field endings Pndm.Endings vanilla ending observer and custom ending gallery
---@field modes Pndm.Modes challenge-mode definitions and isolated mode launch
local Mod = {}

---@param fn fun(key: string, value: any)
function Mod.onConfigChanged(fn) end

---@param fn fun(widget: userdata) called each time WB_Title_C is constructed
function Mod.onTitleScreen(fn) end

---Schedules `fn` on the game thread, guarded by mod ownership.
---@param fn fun()
---@param opts? Pndm.ScheduleOptions
---@return Pndm.TimerHandle
function Mod.gameThread(fn, opts) end

---Schedules `fn` on the game thread after `seconds`, cancelling on reload and applicable battle end.
---@param seconds number
---@param fn fun()
---@param opts? Pndm.ScheduleOptions
---@return Pndm.TimerHandle
function Mod.delay(seconds, fn, opts) end

---Schedules `fn` on the next game-thread tick, cancelling on reload and applicable battle end.
---@param fn fun()
---@param opts? Pndm.ScheduleOptions
---@return Pndm.TimerHandle
function Mod.nextTick(fn, opts) end

---Loads `name.lua` from the mod folder (cached; `name` may contain `/`).
---@param name string
---@return any
function Mod.require(name) end

---Callbacks receive an extra last argument `ctx` (see Pndm.HookContext).
---@param path string function path for RegisterHook
---@param pre? fun(self: any, ...: any)
---@param post? fun(self: any, ...: any)
---@overload fun(path: string, opts: Pndm.HookOptions): Pndm.HookHandle|nil, string|nil
---@return Pndm.HookHandle|nil, string|nil
function Mod.hook(path, pre, post) end

---@param classPath string
---@param fn fun(obj: any)
---@return Pndm.ObjectHookHandle|nil, string|nil
function Mod.onObject(classPath, fn) end

---@param className string
---@return any|nil
function Mod.find(className) end

---@param className string
---@return any[]
function Mod.findAll(className) end

---@param name string
---@param className? string
---@return any|nil
function Mod.findByName(name, className) end

---@param obj any
---@return boolean
function Mod.isValid(obj) end

---Publishes this mod's API to dependents.
---@param tbl table
function Mod.export(tbl) end

---@param modId string must be listed in `dependencies` and enabled
---@return table|nil, string|nil
function Mod.import(modId) end

---@return Pndm.GameInfo
function Mod.gameInfo() end

---@deprecated use Mod.keys.fromSetting
---@param settingKey string
---@return any|nil
function Mod.key(settingKey) end

---The mod API table, available as a global in every mod.
---@type Pndm.Mod
Mod = Mod

------------------------------------------------------------------------------------------------
-- Game event payloads (arguments of Mod.game.on handlers)
------------------------------------------------------------------------------------------------
-- gameStart(state: Pndm.GameState)
-- roundChange(index: integer)
-- turnStart(state: Pndm.GameState)
-- drink(ev: Pndm.DrinkEvent)
-- coinsChanged(delta: integer, total: integer)
-- dialogue(text: string, speaker: string) -> string|nil   (return a string to replace the line)
-- trickUsed(info: table)
-- lifeLost(state: Pndm.GameState)
-- levelChange(level: integer)

---@alias Pndm.GameEventHandlers
---| fun(state: Pndm.GameState) gameStart, turnStart, lifeLost
---| fun(index: integer) roundChange, levelChange
---| fun(ev: Pndm.DrinkEvent) drink
---| fun(delta: integer, total: integer) coinsChanged
---| fun(text: string, speaker: string): string|nil dialogue
---| fun(info: table) trickUsed
