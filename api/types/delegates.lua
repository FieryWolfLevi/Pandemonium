---@meta
-- PandemoniumAPI: LuaLS annotations for engine delegates (native globals, experimental).
-- Guide: docs/api/delegates.md
-- Read by lua-language-server only; never loaded by the game.

---A delegate property read from a UObject (`obj.OnClicked`). Inline single and multicast delegates only.
---@class ScriptDelegate
---@field Add fun(self: ScriptDelegate, fn: fun(...: any): any): integer|nil binds `fn`; returns a handle
---@field Remove fun(self: ScriptDelegate, handle: integer): boolean
---@field Clear fun(self: ScriptDelegate): integer removes every binding made by this loader, returns the count

---Binds `fn` to the delegate property `property` of `object`. Returns a handle, or `nil, err`.
---Callback parameters use the same `param:get()` / `param:set(v)` objects as hook callbacks.
---@param object any UObject
---@param property string name of a DelegateProperty / MulticastDelegateProperty
---@param fn fun(...: any): any
---@return integer|nil handle
---@return string|nil err
function BindDelegate(object, property, fn) end
