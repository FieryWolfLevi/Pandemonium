---@meta
-- PandemoniumAPI: LuaLS annotations for enum helpers.
-- Guide: docs/api/enums.md
-- Read by lua-language-server only; never loaded by the game.

---One `UEnum` rendered with both lookup directions.
---
---String keys map entry names to values; integer keys map values back to names.
---@class Pndm.EnumTable
---@field [string] integer
---@field [integer] string

---The `Mod.enum` callable table.
---@class Pndm.EnumApi
---@field entries fun(enumName: string): Pndm.EnumTable|nil, string|nil
---@field name fun(enumName: string, value: integer): string|nil, string|nil
---@field value fun(enumName: string, entryName: string): integer|nil, string|nil
---@operator call: fun(enumName: string): Pndm.EnumTable|nil, string|nil
local EnumApi = {}

---Native global: the same table as `Mod.enum(enumName)`.
---@param enumName string short name or full `/Script/Module.Enum` path
---@return Pndm.EnumTable|nil
function GetEnum(enumName) end
