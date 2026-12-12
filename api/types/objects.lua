---@meta
-- PandemoniumAPI: LuaLS annotations for reflected objects and the reflection helpers.
-- Guide: docs/api/objects.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.Reflect
local Reflect = {}
---@param obj any
---@param path string dotted property path
---@return any|nil, string|nil
function Reflect.get(obj, path) end
---@param obj any
---@param path string dotted property path
---@param value any
---@return boolean, string|nil
function Reflect.set(obj, path, value) end

---@class Pndm.FindReadyOptions
---@field attempts? integer maximum lookups (default 60)
---@field interval? number milliseconds between lookups (default 250)

---@class Pndm.FindReadyHandle
---@field active boolean
---@field attempts integer
---@field cancel fun(self: Pndm.FindReadyHandle): boolean
---@field isActive fun(self: Pndm.FindReadyHandle): boolean

---@class Pndm.Objects
---@field reflect Pndm.Reflect
---@field findWhenReady fun(path: string, fn: fun(obj: any), opts?: Pndm.FindReadyOptions): Pndm.FindReadyHandle
local Objects = {}
return Objects
