---@meta
-- PandemoniumAPI: LuaLS annotations for soft object and soft class property values.
-- Guide: docs/api/soft_objects.md
-- Read by lua-language-server only; never loaded by the game.

---A `TSoftObjectPtr` / `TSoftClassPtr` property or parameter value.
---
---Read `obj.SoftProp`; write a path string or a UObject back.
---```lua
---local icon = data.Icon            -- Pndm.SoftObject|nil
---print(icon:ToString())            -- "/Game/Dir/Asset.Asset"
---local texture = icon:Get()        -- only if already loaded
---local loaded = icon:Load()        -- blocking load
---data.Icon = "/Game/Dir/Asset.Asset"
---```
---@class Pndm.SoftObject
local SoftObject = {}

---The asset path, e.g. `"/Game/Dir/Asset.Asset"`.
---@return string
function SoftObject:ToString() end

---Alias of `ToString`.
---@return string
function SoftObject:GetPathName() end

---True when the property holds no path.
---@return boolean
function SoftObject:IsNull() end

---The object when the asset is already loaded; never loads anything.
---@return any|nil
function SoftObject:Get() end

---Loads the asset through the engine's blocking loader (game thread only).
---@return any|nil
function SoftObject:Load() end
