---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.input`.
-- Guide: docs/api/input.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.InputType "keyboard"|"gamepad"|"touch"

---@class Pndm.InputInfo
---@field type Pndm.InputType|nil
---@field error? string
---@field gamepad string|nil
---@field steamDeck boolean
---@field evidence string[]

---@class Pndm.InputActionSpec
---@field key string primary Key name (or key setting id)
---@field altKey? string optional secondary Key name (e.g. mapped via Steam Input on Steam Deck)
---@field ctrl? boolean
---@field shift? boolean
---@field alt? boolean
---@field label? { keyboard?: string, gamepad?: string, touch?: string }

---@class Pndm.InputActionHandle
---@field unbind fun(): boolean
---@field keys string[]

---@class Pndm.Input
---@field type fun(): Pndm.InputType|nil, string|nil current active input type from CommonInputSubsystem
---@field isGamepad fun(): boolean
---@field gamepadName fun(): string|nil
---@field isSteamDeck fun(): boolean, string[]
---@field info fun(): Pndm.InputInfo
---@field onChange fun(fn: fun(newType: Pndm.InputType, oldType: Pndm.InputType|nil)): fun()
---@field bindAction fun(name: string, spec: Pndm.InputActionSpec, fn: fun()): Pndm.InputActionHandle|nil, string|nil
---@field hint fun(name: string): string|nil, string|nil prompt label for the active input type
---@field actions fun(): { name: string, keys: string[] }[]
