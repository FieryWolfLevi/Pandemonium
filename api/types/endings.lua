---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.endings`.
-- Guide: docs/api/endings.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.EndingHeading "BAD"|"TRUE END?"|"TRUE"|"HAPPY"

---@class Pndm.EndingInfo
---@field id string "END_000" .. "END_100"
---@field title string English title
---@field heading Pndm.EndingHeading
---@field textKey string the game text key (same as id)

---@class Pndm.EndingEvent
---@field id? string nil when the ending state could not be decoded
---@field className string live class name of the ending state/widget
---@field object any the UObject (touch it only on the game thread, check :IsValid())

---@class Pndm.EndingDef
---@field id string
---@field title string
---@field heading? Pndm.EndingHeading
---@field description? string optional gallery description
---@field gallery? boolean include in Mod.endings.gallery() (default true)
---@field video? string
---@field voice? string
---@field reset? boolean reset mod-owned run/route state when triggered (isolated from vanilla saves)
---@field when? fun(ctx: table): boolean
---@field save? "sandbox" isolated save storage (default "sandbox")
---@field custom? boolean true for registered definitions

---@class Pndm.EndingTriggerOptions
---@field ctx? table context passed to def.when
---@field skipWhen? boolean skip def.when evaluation
---@field reset? boolean force isolated run/route reset

---@class Pndm.EndingTriggerResult
---@field id string
---@field unlocked boolean
---@field reset boolean
---@field isolated boolean

---@class Pndm.EndingGalleryEntry
---@field id string
---@field title string
---@field heading Pndm.EndingHeading
---@field textKey string
---@field description? string
---@field video? string
---@field voice? string
---@field custom boolean
---@field unlocked boolean
---@field unlockedAt? integer

---@class Pndm.Endings
---@field event string "ending"
---@field headings Pndm.EndingHeading[]
---@field vanilla Pndm.EndingInfo[]
---@field list fun(): Pndm.EndingInfo[] copies
---@field get fun(id: string|integer): Pndm.EndingInfo|nil
---@field on fun(event: "ending", fn: fun(id: string|nil, info: Pndm.EndingEvent)): fun() returns unsubscribe
---@field add fun(def: Pndm.EndingDef): boolean|nil, string|nil register a custom ending with automatic cleanup
---@field trigger fun(id: string, opts?: Pndm.EndingTriggerOptions): boolean|nil, Pndm.EndingTriggerResult|string trigger a custom ending with isolated reset and gallery unlock
---@field gallery fun(): Pndm.EndingGalleryEntry[] list vanilla and custom endings with unlock state
---@field isUnlocked fun(id: string): boolean check whether a custom (or vanilla) ending is unlocked
---@field unlock fun(id: string): boolean, integer|string mark a custom ending unlocked in isolated storage
---@field clearUnlocked fun(id?: string): boolean, string|nil clear one or all custom ending unlocks in isolated storage
