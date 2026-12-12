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
---@field video? string
---@field voice? string
---@field reset? boolean
---@field when? fun(ctx: table): boolean
---@field save? "sandbox" requests isolated save storage; trigger remains unavailable until verified
---@field custom? boolean true for registered definitions

---@class Pndm.Endings
---@field event string "ending"
---@field headings Pndm.EndingHeading[]
---@field vanilla Pndm.EndingInfo[]
---@field list fun(): Pndm.EndingInfo[] copies
---@field get fun(id: string|integer): Pndm.EndingInfo|nil
---@field on fun(event: "ending", fn: fun(id: string|nil, info: Pndm.EndingEvent)): fun() returns unsubscribe
---@field add fun(def: Pndm.EndingDef): boolean|nil, string|nil registers pure Lua data only
---@field trigger fun(id: string): nil, string unavailable until ending flow and isolated save path are verified
