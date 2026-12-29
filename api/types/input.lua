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
---@field pushLock fun(reason: string, maxSeconds?: number): boolean|nil, string|nil acquire a native BCS_InputLockSubsystem lock owned by this mod (maxSeconds defaults to 86400; omitted/0 uses 24h; positive durations expire natively); auto-released on mod disable
---@field popLock fun(reason: string): boolean|nil, string|nil release this mod's most recent outstanding lock with reason (LIFO per reason; expired handles reconciled first, one attempt per handle; unrelated healthy keys still release once; release failures stay observable and retryable)
---@field isLocked fun(): boolean|nil, string|nil native IsInputLocked() readback
---@field locks fun(): { reason: string, id: integer|nil, maxSeconds: number, serial: integer }[]|nil, string|nil this mod's outstanding locks; expired handles reconciled with the post-acquire native wall clock plus a conservative 50 ms grace inference (not a guaranteed bound), or nil, err when reconciliation fails
