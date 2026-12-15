---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.world`, `Mod.fx` and `Mod.console`.
-- Guide: docs/api/world.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.Location
---@field x number
---@field y number
---@field z number

---@class Pndm.PostProcessOptions
---@field vignette? number|false intensity 0..10; false restores the original setting
---@field grain? number|false film grain 0..10
---@field chromaticAberration? number|false scene fringe 0..10
---@field motionBlur? number|false amount 0..1
---@field bloom? number|false intensity 0..50

---@class Pndm.RoomInfo
---@field room string resolved room name or level name
---@field zone "bar"|"restroom"|"femmeRoom"|"battle"|"unknown"
---@field level? string current UE level name
---@field previous? string previous room name
---@field source string transition source ("mainGame"|"searchMode"|"searchResume"|"chobiSearch"|"chobiResume"|"famRoom"|"subLevel"|"world"|"searchWidget"|"poll")

---@class Pndm.World
---@field light fun(component: userdata, values: Pndm.LightOptions): boolean|nil, string|nil apply intensity to the explicitly supplied light component
---@field fog fun(component: userdata, values: Pndm.FogOptions): boolean|nil, string|nil apply settings to the explicitly supplied exponential height fog component
---@field player fun(): userdata|nil the player pawn
---@field setTimeScale fun(scale: number): boolean|nil, string|nil global game speed, clamped to 0.01..20
---@field setWalkSpeed fun(speed: number): boolean|nil, string|nil CharacterMovement.MaxWalkSpeed
---@field teleport fun(x: number, y: number, z: number): boolean|nil, string|nil
---@field location fun(): Pndm.Location|nil
---@field freeCamera fun(on: boolean): boolean|nil, string|nil best-effort spectator/debug camera
---@field hud fun(visible: boolean): boolean|nil, string|nil hide or restore the gameplay HUD widgets
---@field zone fun(): "bar"|"restroom"|"femmeRoom"|"battle"|"unknown"
---@field onEnterRoom fun(fn: fun(room: string, info: Pndm.RoomInfo)): fun() subscribe to room/zone entry transitions; returns an unsubscribe function
---@field on fun(event: "interact"|"enterRoom", fn: fun(...): boolean|nil): fun() returns an unsubscribe function; return false on "interact" to request cancellation

---@class Pndm.LightOptions
---@field intensity? number light intensity, finite and >= 0

---@class Pndm.FogOptions
---@field density? number FogDensity, finite and >= 0
---@field startDistance? number StartDistance in world units, finite and >= 0

---@class Pndm.FX
---@field drunk fun(level: integer|false): boolean|nil, string|nil 0..4, false turns it off
---@field postProcess fun(values: Pndm.PostProcessOptions): boolean|nil, string|nil
---@field motionBlur fun(onOrAmount: boolean|number): boolean|nil, string|nil true sets amount to 1, false restores the original value, number sets 0..1
---@field reset fun(): boolean|nil, string|nil restore this mod's post-processing and drunk changes
