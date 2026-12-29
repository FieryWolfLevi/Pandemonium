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
---@field filmGrain? number|false descriptive alias for `grain`
---@field chromaticAberration? number|false scene fringe 0..10
---@field motionBlur? number|false amount 0..1
---@field bloom? number|false intensity 0..50
---@field flashRim? number|false bloom-pulse alias for `bloom`
---@field screenSmoke? number|false grey screen veil 0..1 (SceneColorTint)

---@class Pndm.RoomInfo
---@field room string resolved room name or level name
---@field zone "bar"|"restroom"|"femmeRoom"|"battle"|"unknown"
---@field level? string current UE level name
---@field previous? string previous room name
---@field source string transition source ("mainGame"|"searchMode"|"searchResume"|"chobiSearch"|"chobiResume"|"famRoom"|"subLevel"|"world"|"searchWidget"|"poll")

---@class Pndm.Rotation
---@field pitch? number
---@field yaw? number
---@field roll? number

---@class Pndm.SpawnActorOptions
---@field destroyOnCleanup? boolean destroy actor automatically on mod disable/reload (default true)

---@class Pndm.SpawnedActorHandle
---@field actor userdata spawned actor UObject
---@field location Pndm.Location
---@field rotation Pndm.Rotation
---@field isValid fun(): boolean
---@field destroy fun(): boolean

---@class Pndm.InteractableDef
---@field id string 1..64 alphanumeric/underscore/hyphen id
---@field label? string display label
---@field room? string room name
---@field zone? string zone name
---@field location? Pndm.Location
---@field rotation? Pndm.Rotation
---@field radius? number interaction radius (default 150)
---@field enabled? boolean initial enabled state (default true)
---@field actorClass? userdata|string optional actor UClass or path to spawn
---@field when? fun(ctx?: table): boolean optional precondition
---@field onInteract fun(ctx: table): any handler invoked when triggered

---@class Pndm.InteractableHandle
---@field id string
---@field actor? Pndm.SpawnedActorHandle
---@field remove fun(): boolean
---@field setEnabled fun(enabled: boolean): boolean
---@field isEnabled fun(): boolean
---@field trigger fun(ctx?: table): boolean, any

---@class Pndm.InteractableInfo
---@field id string
---@field label string
---@field room? string
---@field zone? string
---@field location Pndm.Location
---@field radius number
---@field enabled boolean
---@field modId string

---@class Pndm.ScreenPoint
---@field x number viewport X in pixels
---@field y number viewport Y in pixels
---@field onScreen boolean native `ProjectWorldLocationToScreen` result (false = behind the camera/offscreen)
---@field inViewport boolean true only when the native projection succeeded and x/y are inside [0,width) x [0,height); neither flag implies lack of occlusion

---@class Pndm.World
---@field light fun(component: userdata, values: Pndm.LightOptions): boolean|nil, string|nil apply intensity to the explicitly supplied light component
---@field fog fun(component: userdata, values: Pndm.FogOptions): boolean|nil, string|nil apply settings to the explicitly supplied exponential height fog component
---@field player fun(): userdata|nil the player pawn
---@field setTimeScale fun(scale: number): boolean|nil, string|nil global game speed, clamped to 0.01..20
---@field setWalkSpeed fun(speed: number): boolean|nil, string|nil CharacterMovement.MaxWalkSpeed
---@field teleport fun(x: number, y: number, z: number): boolean|nil, string|nil
---@field location fun(): Pndm.Location|nil
---@field projectToScreen fun(x: number, y: number, z: number): Pndm.ScreenPoint|nil, string|nil project a world point through `PlayerController:ProjectWorldLocationToScreen`; fails soft without a controller or valid viewport, and on missing/throwing/malformed/nonfinite projection results
---@field freeCamera fun(on: boolean): boolean|nil, string|nil best-effort spectator/debug camera
---@field hud fun(visible: boolean): boolean|nil, string|nil hide or restore the gameplay HUD widgets
---@field zone fun(): "bar"|"restroom"|"femmeRoom"|"battle"|"unknown"
---@field onEnterRoom fun(fn: fun(room: string, info: Pndm.RoomInfo)): fun() subscribe to room/zone entry transitions; returns an unsubscribe function
---@field on fun(event: "interact"|"enterRoom", fn: fun(...): boolean|nil): fun() returns an unsubscribe function; return false on "interact" to request cancellation
---@field spawnActor fun(classOrPath: userdata|string, location?: Pndm.Location, rotation?: Pndm.Rotation, opts?: Pndm.SpawnActorOptions): Pndm.SpawnedActorHandle|nil, string|nil spawn an actor in the active world with automatic cleanup
---@field addInteractable fun(def: Pndm.InteractableDef): Pndm.InteractableHandle|nil, string|nil register a custom interactable (optionally spawning an actor) with automatic cleanup
---@field removeInteractable fun(id: string): boolean, string|nil remove a custom interactable registered by this mod
---@field interactables fun(roomFilter?: string): Pndm.InteractableInfo[] list active custom interactables
---@field triggerInteractable fun(id: string, ctx?: table): boolean, any trigger a registered custom interactable

---@class Pndm.LightOptions
---@field intensity? number light intensity, finite and >= 0

---@class Pndm.FogOptions
---@field density? number FogDensity, finite and >= 0
---@field startDistance? number StartDistance in world units, finite and >= 0

---@class Pndm.FX
---@field drunk fun(level: integer|false): boolean|nil, string|nil 0..4, false restores the baseline drunk state
---@field drunkDistortion fun(level: integer|boolean): boolean|nil, string|nil descriptive alias for `drunk`; true means level 1
---@field postProcess fun(values: Pndm.PostProcessOptions): boolean|nil, string|nil
---@field vignette fun(onOrAmount: boolean|number): boolean|nil, string|nil true sets 1, false restores, number sets 0..10
---@field filmGrain fun(onOrAmount: boolean|number): boolean|nil, string|nil true sets 0.3, false restores, number sets 0..10
---@field chromaticAberration fun(onOrAmount: boolean|number): boolean|nil, string|nil true sets 1, false restores, number sets 0..10
---@field motionBlur fun(onOrAmount: boolean|number): boolean|nil, string|nil true sets amount to 1, false restores the original value, number sets 0..1
---@field screenSmoke fun(onOrAmount: boolean|number): boolean|nil, string|nil true sets 1, false restores, number sets 0..1 grey screen veil
---@field flashRim fun(onOrAmount: boolean|number): boolean|nil, string|nil true sets 3, false restores, number sets 0..50 bloom pulse
---@field cameraShake fun(onOrScale: boolean|number): boolean|nil, string|nil true sets scale 1, false stops the instance, number sets scale 0..10
---@field cameraShakeActive fun(): boolean, string|nil, boolean|nil true while this mod owns a running shake; second result is "asset" or "instance", third is engine verification
---@field stop fun(name?: string): boolean|nil, string|nil restore one named effect, or all effects when omitted
---@field reset fun(): boolean|nil, string|nil restore this mod's post-processing, drunk and camera-shake changes
