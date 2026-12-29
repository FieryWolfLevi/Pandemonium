//! M6: native Lua host integration.
//!
//! All Lua runs on the game thread.  The [`LiveBackend`] translates the
//! standard scripting surface in `pndm-lua` into M2/M3 reflection, M4 hooks and
//! M5 timers/keys.  The host is the default runtime; the `no-lua` switch in
//! the loader folder disables it (see [`pndm_lua::discover`] for the script
//! location).

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::Path;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use pndm_lua::backend::{
    BValue, Backend, CallResult, DataTableRows, DumpSummary, HookParamAccess, Obj, ParamInfo,
    ReferenceChange, ReferenceHit, ReferenceOptions, ReferenceReport, ValueRef,
};
use pndm_lua::services::{FnLogger, Logger, Services};
use pndm_scan::layout::{read_ptr, read_u32, Memory};
use pndm_scan::winmem::ProcessMemory;
use pndm_ue::validate::has_live_object_flags;
use pndm_ue::{
    allocated_slots_with_header, append_invocation, append_slot, call_function_with_layout, clear_allocation_bit,
    copy_struct_properties, function_layout, hash_name, hash_pointer, hash_u64, import_texture,
    key_hash_memory, properties::BoolMask, read_header, read_invocation,
    refresh_localize_text_data, remove_invocations,
    slot_address, verify_hash_chain, write_hash_entry, write_invocation,
    write_property_value_with_layout, DelegateId, EngineOps, FunctionLayout, HookCtx, Invocation,
    Layouts, MapPropertyLayout, ObjPtr, ParamLayout, Property, PropertyKind,
    ReferenceChange as UeReferenceChange, ReferenceOptions as UeReferenceOptions, Reflection,
    Value, CPF_PARM, RF_MARK_AS_ROOT_SET, RF_TRANSIENT, SIGNATURE_SCAN_OFFSETS,
};

use crate::live::LiveEngine;
use crate::m4;
use crate::Log;
use pndm_common::LoaderPaths;

/// M6 uses the same guarded live-memory view as M3–M5.
static MEMORY: ProcessMemory = ProcessMemory;

thread_local! {
    /// The game-thread host state.  Hook callbacks are `Send + Sync` (M4 keeps
    /// them in a process-wide registry), so they reach the state through this
    /// thread-local instead of capturing an `Rc`.
    static LIVE: RefCell<Option<Rc<LiveState>>> = const { RefCell::new(None) };
}

/// Set once `main.lua` (and the initial host setup) has finished.
static LUA_READY: AtomicBool = AtomicBool::new(false);
/// One-time diagnostic for a hook invoked on a non-game thread.
static OFF_THREAD_HOOK_LOGGED: AtomicBool = AtomicBool::new(false);

fn live() -> Option<Rc<LiveState>> {
    LIVE.with(|slot| slot.borrow().clone())
}

struct SendBox<T>(T);

// SAFETY: `SendBox` is used exactly once to hand state that was built on the
// loader worker to the game-thread closure.  The worker never touches it after
// the send, and all use happens on the single game thread afterwards.
unsafe impl<T> Send for SendBox<T> {}

/// Shared live reflection/engine state.  Everything is touched from the game
/// thread; the `RefCell` only prevents accidental re-entrant borrows (a hook
/// callback that calls back into Lua during an engine call fails cleanly
/// instead of panicking).
struct LiveState {
    reflection: RefCell<Reflection<'static, ProcessMemory, EngineNameSourceHolder>>,
    engine: &'static LiveEngine,
    layouts: Layouts,
    /// The `debug` switch exists: log every failed property/function lookup.
    debug: bool,
    /// `/Script/Engine.Default__GameplayStatics`, verified at startup.  When
    /// present, `StaticConstructObject` uses its reflected `SpawnObject`
    /// instead of the raw `StaticConstructObject_Internal` fallback.
    spawn_object: Option<pndm_ue::StrictObjectRef>,
    /// Native script-delegate bindings created through Lua.
    delegates: RefCell<DelegateManager>,
    /// Cached `UFunction` parameter layouts keyed by `UFunction` address.
    function_layouts: RefCell<HashMap<usize, Arc<FunctionLayout>>>,
}

/// One Lua callback bound into an engine script delegate.
#[derive(Clone)]
struct DelegateBinding {
    previous: Option<Invocation>,
    owner: pndm_ue::StrictObjectRef,
    hook: DelegateId,
    /// Address of the `FDelegateProperty` / `FMulticastDelegateProperty`.
    property: usize,
    multicast: bool,
    helper_index: u32,
    helper_serial: u32,
    function_name: pndm_ue::FNameValue,
    callback: u64,
}

/// Helper-object class/function plus all live delegate bindings.
#[derive(Default)]
struct DelegateManager {
    next_handle: u64,
    bindings: HashMap<u64, DelegateBinding>,
}

#[derive(Clone, Copy)]
struct HelperTarget {
    class: usize,
    function: usize,
    function_name: pndm_ue::FNameValue,
}

impl DelegateManager {
    fn next_handle(&mut self) -> u64 {
        self.next_handle = self.next_handle.saturating_add(1).max(1);
        self.next_handle
    }
}

/// `EngineNameSource` is a Windows-only type in `pndm-ue`; alias it so this
/// module stays readable.
type EngineNameSourceHolder = pndm_ue::EngineNameSource;

struct LiveBackend {
    state: Rc<LiveState>,
}

/// Verify the reflected, BlueprintCallable `UGameplayStatics::SpawnObject`
/// constructor once, while the engine is already serving reflection.
fn probe_spawn_object(
    reflection: &mut Reflection<'static, ProcessMemory, EngineNameSourceHolder>,
    log: &mut Log,
) -> Option<pndm_ue::StrictObjectRef> {
    const CDO: &str = "/Script/Engine.Default__GameplayStatics";
    let Some(library) = reflection.find_object_by_path_direct(CDO) else {
        log.log(&format!(
            "M6: StaticConstructObject: {CDO} not found; direct fallback only"
        ));
        return None;
    };
    let Some(class) = reflection.class(library) else {
        log.log(
            "M6: StaticConstructObject: GameplayStatics CDO has no class; direct fallback only",
        );
        return None;
    };
    match reflection.find_function(class, "SpawnObject") {
        Some(function) => {
            log.log(&format!(
                "M6: StaticConstructObject: using reflected UGameplayStatics::SpawnObject at {:#x} on {CDO}",
                function.address
            ));
            pndm_ue::StrictObjectRef::capture(reflection.array(), library)
        }
        None => {
            log.log(
                "M6: StaticConstructObject: UGameplayStatics::SpawnObject not found; direct fallback only",
            );
            None
        }
    }
}

impl LiveBackend {
    /// Run one of `KismetSystemLibrary`'s blocking loaders on its CDO.
    ///
    /// The Lua path string is marshalled into a 40-byte `TSoftObjectPtr` /
    /// `TSoftClassPtr` parameter by `pndm_ue::call`.  Game thread only.
    ///
    /// LoadAsset/LoadClass must not be called from inside object-construction or
    /// PostLoad notifications: the blocking loader runs `ProcessEvent` and can
    /// re-enter object creation while the engine is still initializing it.
    fn call_load_blocking(&self, function: &str, path: &str) -> Option<Obj> {
        let library = self.find_object("/Script/Engine.Default__KismetSystemLibrary")?;
        let result = self
            .call(library, function, &[BValue::Str(path.to_string())])
            .ok()?;
        match result.return_value {
            Some(BValue::Object(address)) if address != 0 => Some(address),
            _ => None,
        }
    }

    /// Class + function used for every delegate helper object.
    ///
    /// The helper's own UFunction is never executed (dispatch skips it); it
    /// only has to exist on the helper's class so the engine's script-delegate
    /// call can resolve `FunctionName`.  A plain `UObject` subclass with a
    /// native constructor (`GameplayStatics` first) keeps creation side-effect
    /// free.  A zero-parameter function is preferred in case a future path ever
    /// reaches the original.
    fn helper_target(
        &self,
        reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    ) -> Result<HelperTarget, String> {
        const PATHS: &[&str] = &[
            "/Script/Engine.GameplayStatics",
            "/Script/Engine.KismetSystemLibrary",
            "/Script/Engine.KismetMathLibrary",
            "/Script/Engine.KismetStringLibrary",
            "/Script/Engine.BlueprintFunctionLibrary",
        ];
        const NAMES: &[&str] = &[
            "GameplayStatics",
            "KismetSystemLibrary",
            "KismetMathLibrary",
            "KismetStringLibrary",
            "BlueprintFunctionLibrary",
        ];
        let mut classes = Vec::new();
        for path in PATHS {
            if let Some(class) = reflection.find_object_by_path(path) {
                classes.push(class);
            }
        }
        for name in NAMES {
            if let Some(class) = reflection.find_class_by_name(name) {
                classes.push(class);
            }
        }
        classes.dedup_by_key(|class| class.raw());

        for class in classes {
            if reflection.class_name(class).as_deref() != Some("Class") {
                continue;
            }
            let functions = reflection.own_functions_limited(class, 64);
            let Some(function) = functions
                .iter()
                .find(|function| function.parms_size == 0 && function.func != 0)
                .or_else(|| functions.iter().find(|function| function.parms_size == 0))
                .or_else(|| functions.iter().find(|function| function.func != 0))
                .or_else(|| functions.first())
            else {
                continue;
            };
            let Some((comparison_index, number)) = reflection
                .array()
                .name_key(ObjPtr::from_raw(function.address))
            else {
                continue;
            };
            let target = HelperTarget {
                class: class.raw(),
                function: function.address,
                function_name: pndm_ue::FNameValue::new(comparison_index, number),
            };

            return Ok(target);
        }
        Err("no engine class with a UFunction is available for delegate helpers".to_string())
    }

    /// Locate `FDelegateProperty::SignatureFunction`.
    ///
    /// UE keeps the signature pointer in the class-specific `FProperty`
    /// payload; this build starts that payload at `+0x68` (the same offset as
    /// `FStructProperty::Struct`).  Every candidate is validated as a
    /// `Function`/`DelegateFunction` object before it is used.
    fn delegate_signature(
        &self,
        reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
        property: &Property,
    ) -> Option<usize> {
        for offset in SIGNATURE_SCAN_OFFSETS {
            let Some(address) = property.address.checked_add(*offset) else {
                continue;
            };
            let Some(pointer) = pndm_scan::layout::read_ptr(&MEMORY, address) else {
                continue;
            };
            if pointer == 0 {
                continue;
            }
            let Some(class_name) = reflection.class_name(ObjPtr::from_raw(pointer)) else {
                continue;
            };
            if class_name != "Function" && class_name != "DelegateFunction" {
                continue;
            }
            let Some(function) = reflection.function_at(pointer) else {
                continue;
            };
            if function.parms_size <= 0x1000 {
                return Some(pointer);
            }
        }
        None
    }
}

fn object_weak(
    reflection: &Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    object: usize,
) -> Option<(u32, u32)> {
    let array = reflection.array();
    let index = array.internal_index(ObjPtr::from_raw(object))?;
    let serial = array.serial_number(index)?;
    Some((index, serial))
}

/// Is `object` still an element of `GUObjectArray` with a readable class?
fn object_is_live(
    reflection: &Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    object: Obj,
) -> bool {
    if object == 0 {
        return false;
    }
    let object = ObjPtr::from_raw(object);
    pndm_ue::StrictObjectRef::capture(reflection.array(), object).is_some()
        && reflection.class(object).is_some()
}

/// Resolve an `ImportTexture` path against the game working directory and
/// check that it names a supported image file.
fn resolve_texture_path(path: &str) -> Result<String, String> {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return Err("ImportTexture: no file path".to_string());
    }
    let candidate = Path::new(trimmed);
    let full = if candidate.is_absolute() {
        candidate.to_path_buf()
    } else {
        std::env::current_dir()
            .map_err(|error| format!("ImportTexture: cannot read the working directory: {error}"))?
            .join(candidate)
    };
    if !full.is_file() {
        return Err(format!("ImportTexture: file not found: {}", full.display()));
    }
    let extension = full
        .extension()
        .and_then(|extension| extension.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    if !matches!(extension.as_str(), "png" | "jpg" | "jpeg" | "bmp" | "tga") {
        return Err(format!(
            "ImportTexture: {} is not a PNG, JPG, BMP or TGA image",
            full.display()
        ));
    }
    Ok(full.to_string_lossy().into_owned())
}

fn delegate_callback(callback: u64) -> pndm_ue::DelegateCallback {
    Arc::new(move |context: &HookCtx<'_>| {
        if !crate::crash::on_game_thread() {
            return;
        }
        let Some(state) = live() else {
            return;
        };
        let adapter = HookAdapter {
            state,
            context,
            // a delegate has no pre/post phase; callbacks see it as a pre call
            pre: true,
        };
        if let Err(error) = pndm_lua::dispatch_delegate(callback, &adapter) {
            crate::crash::write_line(&format!(
                "[PandemoniumLoader] M6 delegate {callback} failed: {error}"
            ));
        }
    })
}

fn remove_binding_invocation(
    binding: &DelegateBinding,
    names: pndm_ue::FNameLayout,
) -> Result<(), String> {
    let array = m4::object_array().ok_or("UObject array unavailable")?;
    binding
        .owner
        .resolve(&array)
        .ok_or("stale delegate owner UObject")?;
    if binding.multicast {
        remove_invocations(&MEMORY, binding.property, names, |invocation| {
            *invocation == binding.invocation()
        })?;
    } else {
        let invocation = read_invocation(&MEMORY, binding.property, names)
            .ok_or("cannot read the FScriptDelegate")?;
        if invocation == binding.invocation() {
            let previous = binding.previous.ok_or("original delegate invocation unavailable")?;
            if !write_invocation(&MEMORY, binding.property, names, previous) {
                return Err("cannot restore the FScriptDelegate".to_string());
            }
        }
    }
    Ok(())
}

impl DelegateBinding {
    fn invocation(&self) -> Invocation {
        Invocation::new(self.helper_index, self.helper_serial, self.function_name)
    }
}

impl DelegateManager {
    fn forget(&mut self, handle: u64, binding: &DelegateBinding) {
        self.bindings.remove(&handle);
        if !binding.multicast {
            for successor in self.bindings.values_mut() {
                if successor.property == binding.property
                    && successor.previous == Some(binding.invocation())
                {
                    successor.previous = binding.previous;
                }
            }
        }
    }
}

/// Package/object/generated-class spellings tried before asking the engine.
fn asset_candidates(trimmed: &str) -> Vec<String> {
    let leaf = trimmed.rsplit('/').next().unwrap_or(trimmed);
    let mut candidates = Vec::new();
    if !leaf.contains('.') {
        candidates.push(format!("{trimmed}.{leaf}"));
        candidates.push(format!("{trimmed}.{leaf}_C"));
        candidates.push(format!("{trimmed}_C"));
    } else {
        candidates.push(format!("{trimmed}_C"));
        if let Some(stem) = leaf.strip_suffix("_C") {
            if !stem.is_empty() {
                let prefix = &trimmed[..trimmed.len() - leaf.len()];
                candidates.push(format!("{prefix}{stem}"));
            }
        }
    }
    candidates
}

/// Generated-class spellings for `LoadClass`, in engine-preferred order.
///
/// Without a `_C` suffix the order is `path.Leaf_C`, `path_C`, then the path
/// itself; a path that already names the generated class is tried as-is first.
fn class_candidates(trimmed: &str) -> Vec<String> {
    let leaf = trimmed.rsplit('/').next().unwrap_or(trimmed);
    let object_name = leaf.rsplit('.').next().unwrap_or(leaf);
    let mut candidates = Vec::new();
    if object_name.ends_with("_C") {
        candidates.push(trimmed.to_string());
        if let Some(stem) = object_name.strip_suffix("_C") {
            if !stem.is_empty() {
                let prefix = &trimmed[..trimmed.len() - object_name.len()];
                candidates.push(format!("{prefix}{stem}"));
            }
        }
        return candidates;
    }
    if leaf.contains('.') {
        candidates.push(format!("{trimmed}_C"));
    } else {
        candidates.push(format!("{trimmed}.{leaf}_C"));
    }
    candidates.push(format!("{trimmed}_C"));
    candidates.push(trimmed.to_string());
    candidates.dedup();
    candidates
}

struct LiveServices {
    state: Rc<LiveState>,
    hooks: RefCell<HashMap<u64, pndm_ue::HookId>>,
    keys: RefCell<HashMap<u64, (String, Vec<String>)>>,
    audio: Arc<dyn pndm_lua::audio::Audio>,
    net: Arc<dyn pndm_lua::net::Net>,
    bridge: Arc<dyn pndm_lua::bridge::Bridge>,
    update_paths: pndm_update::Paths,
}

/// Adapts the native mixer (`pndm-audio`) to the Lua service trait.
///
/// The engine is independent of the game: it decodes and mixes on its own
/// output thread and never touches reflection or Lua.
struct LiveAudio {
    engine: pndm_audio::AudioEngine,
}

impl LiveAudio {
    fn new() -> Self {
        Self {
            engine: pndm_audio::AudioEngine::new(),
        }
    }
}

fn lua_bus(bus: pndm_lua::audio::Bus) -> pndm_audio::Bus {
    match bus {
        pndm_lua::audio::Bus::Voice => pndm_audio::Bus::Voice,
        pndm_lua::audio::Bus::Sfx => pndm_audio::Bus::Sfx,
        pndm_lua::audio::Bus::Music => pndm_audio::Bus::Music,
        pndm_lua::audio::Bus::Ui => pndm_audio::Bus::Ui,
    }
}

impl pndm_lua::audio::Audio for LiveAudio {
    fn load(&self, path: &str) -> Result<u64, String> {
        self.engine.load(path)
    }

    fn play(&self, id: u64, options: pndm_lua::audio::PlayOptions) -> Result<u64, String> {
        self.engine.play(
            id,
            pndm_audio::PlayOptions {
                volume: options.volume,
                bus: lua_bus(options.bus),
                looped: options.looped,
            },
        )
    }

    fn stop(&self, handle: u64) -> bool {
        self.engine.stop(handle)
    }

    fn stop_all(&self, bus: Option<pndm_lua::audio::Bus>) {
        self.engine.stop_all(bus.map(lua_bus));
    }

    fn is_playing(&self, handle: u64) -> bool {
        self.engine.is_playing(handle)
    }

    fn duration(&self, id: u64) -> Option<f64> {
        self.engine.duration(id)
    }

    fn set_bus_volume(&self, bus: pndm_lua::audio::Bus, volume: f32) {
        self.engine.set_bus_volume(lua_bus(bus), volume);
    }

    fn get_bus_volume(&self, bus: pndm_lua::audio::Bus) -> f32 {
        self.engine.get_bus_volume(lua_bus(bus))
    }

    fn available(&self) -> Result<(), String> {
        self.engine.available()
    }
}

/// Adapts the dynamic Steamworks bridge (`pndm-net`) to the Lua service trait.
struct LiveNet {
    steam: pndm_net::SteamNet,
}

impl LiveNet {
    fn new() -> Self {
        Self {
            steam: pndm_net::SteamNet::new(),
        }
    }
}

fn net_lobby_type(kind: pndm_lua::net::LobbyType) -> pndm_net::LobbyType {
    match kind {
        pndm_lua::net::LobbyType::Private => pndm_net::LobbyType::Private,
        pndm_lua::net::LobbyType::FriendsOnly => pndm_net::LobbyType::FriendsOnly,
        pndm_lua::net::LobbyType::Public => pndm_net::LobbyType::Public,
        pndm_lua::net::LobbyType::Invisible => pndm_net::LobbyType::Invisible,
    }
}

fn lua_net_status(status: pndm_net::NetStatus) -> pndm_lua::net::NetStatus {
    pndm_lua::net::NetStatus {
        available: status.available,
        reason: status.reason,
        dll_loaded: status.dll_loaded,
        pipe_active: status.pipe_active,
        logged_on: status.logged_on,
        steam_id: status.steam_id,
        persona_name: status.persona_name,
        app_id: status.app_id,
        lobby_id: status.lobby_id,
        overlay_enabled: status.overlay_enabled,
        relay_status: status.relay_status,
    }
}

fn lua_net_event(event: pndm_net::NetEvent) -> pndm_lua::net::NetEvent {
    match event {
        pndm_net::NetEvent::LobbyCreated {
            ok,
            lobby_id,
            owner_id,
            result,
            reason,
        } => pndm_lua::net::NetEvent::LobbyCreated {
            ok,
            lobby_id,
            owner_id,
            result,
            reason,
        },
        pndm_net::NetEvent::LobbyJoined {
            ok,
            lobby_id,
            owner_id,
            locked,
            response,
            reason,
        } => pndm_lua::net::NetEvent::LobbyJoined {
            ok,
            lobby_id,
            owner_id,
            locked,
            response,
            reason,
        },
        pndm_net::NetEvent::MemberJoined {
            lobby_id,
            member_id,
            name,
        } => pndm_lua::net::NetEvent::MemberJoined {
            lobby_id,
            member_id,
            name,
        },
        pndm_net::NetEvent::MemberLeft {
            lobby_id,
            member_id,
            name,
        } => pndm_lua::net::NetEvent::MemberLeft {
            lobby_id,
            member_id,
            name,
        },
        pndm_net::NetEvent::LobbyDataUpdated {
            lobby_id,
            key,
            value,
        } => pndm_lua::net::NetEvent::LobbyDataUpdated {
            lobby_id,
            key,
            value,
        },
        pndm_net::NetEvent::SessionFailed { peer_id, reason } => {
            pndm_lua::net::NetEvent::SessionFailed { peer_id, reason }
        }
    }
}

impl pndm_lua::net::Net for LiveNet {
    fn available(&self) -> Result<(), String> {
        self.steam.available()
    }

    fn status(&self) -> pndm_lua::net::NetStatus {
        lua_net_status(self.steam.status())
    }

    fn local_id(&self) -> Option<u64> {
        self.steam.local_id()
    }

    fn persona_name(&self, steam_id: Option<u64>) -> Option<String> {
        self.steam.persona_name(steam_id)
    }

    fn create_lobby(&self, options: pndm_lua::net::CreateLobbyOptions) -> Result<(), String> {
        self.steam.create_lobby(pndm_net::CreateLobbyOptions {
            lobby_type: net_lobby_type(options.lobby_type),
            max_members: options.max_members,
        })
    }

    fn join_lobby(&self, lobby_id: u64) -> Result<(), String> {
        self.steam.join_lobby(lobby_id)
    }

    fn leave_lobby(&self) -> Result<(), String> {
        self.steam.leave_lobby()
    }

    fn current_lobby(&self) -> Option<u64> {
        self.steam.current_lobby()
    }

    fn invite_overlay(&self, lobby_id: Option<u64>) -> Result<(), String> {
        self.steam.invite_overlay(lobby_id)
    }

    fn get_lobby_members(
        &self,
        lobby_id: Option<u64>,
    ) -> Result<Vec<pndm_lua::net::LobbyMember>, String> {
        self.steam.get_lobby_members(lobby_id).map(|list| {
            list.into_iter()
                .map(|m| pndm_lua::net::LobbyMember {
                    id: m.id,
                    name: m.name,
                    is_owner: m.is_owner,
                    is_local: m.is_local,
                })
                .collect()
        })
    }

    fn get_lobby_owner(&self, lobby_id: Option<u64>) -> Option<u64> {
        self.steam.get_lobby_owner(lobby_id)
    }

    fn set_lobby_data(&self, key: &str, value: Option<&str>) -> Result<(), String> {
        self.steam.set_lobby_data(key, value)
    }

    fn get_lobby_data(&self, key: &str, lobby_id: Option<u64>) -> Option<String> {
        self.steam.get_lobby_data(key, lobby_id)
    }

    fn send(
        &self,
        peer_id: u64,
        channel: i32,
        payload: &[u8],
        options: pndm_lua::net::SendOptions,
    ) -> Result<(), String> {
        self.steam.send(
            peer_id,
            channel,
            payload,
            pndm_net::SendOptions {
                reliable: options.reliable,
                no_nagle: options.no_nagle,
                no_delay: options.no_delay,
            },
        )
    }

    fn close_session(&self, peer_id: u64) -> bool {
        self.steam.close_session(peer_id)
    }

    fn poll(&self, channels: &[i32]) -> pndm_lua::net::PollResult {
        let res = self.steam.poll(channels);
        pndm_lua::net::PollResult {
            events: res.events.into_iter().map(lua_net_event).collect(),
            messages: res
                .messages
                .into_iter()
                .map(|m| pndm_lua::net::NetMessage {
                    peer_id: m.peer_id,
                    channel: m.channel,
                    payload: m.payload,
                    reliable: m.reliable,
                    received_usec: m.received_usec,
                })
                .collect(),
        }
    }

    fn has_active_work(&self) -> bool {
        self.steam.has_active_work()
    }

    fn set_accept_sessions(&self, enabled: bool) {
        self.steam.set_accept_sessions(enabled);
    }
}

impl LiveServices {
    fn new(state: Rc<LiveState>, paths: &LoaderPaths) -> Self {
        let state_file = paths.state();
        let bridge = match std::fs::read_to_string(&state_file) {
            Ok(text) => pndm_lua::bridge::LocalBridge::from_state_text(Some(&text)),
            Err(_) => pndm_lua::bridge::LocalBridge::from_state_text(None),
        };
        Self {
            state,
            hooks: RefCell::new(HashMap::new()),
            keys: RefCell::new(HashMap::new()),
            audio: Arc::new(LiveAudio::new()),
            net: Arc::new(LiveNet::new()),
            bridge: Arc::new(bridge),
            update_paths: pndm_update::Paths::from_loader_dir(paths.loader_dir()),
        }
    }
}

// ---------------------------------------------------------------------------
// Small conversion helpers
// ---------------------------------------------------------------------------

fn read_bytes(memory: &dyn Memory, address: usize, len: usize) -> Option<Vec<u8>> {
    let mut bytes = vec![0u8; len];
    memory.read_into(address, &mut bytes).then_some(bytes)
}

fn write_i32(memory: &dyn Memory, address: usize, value: i32) -> Result<(), String> {
    memory
        .write_into(address, &value.to_le_bytes())
        .then_some(())
        .ok_or_else(|| format!("cannot write map hash field at {address:#x}"))
}

fn struct_type_of(
    reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    property: &Property,
) -> Option<usize> {
    let layouts = *reflection.layouts()?;
    if layouts.fproperty.struct_property_struct == 0 {
        return None;
    }
    read_ptr(
        reflection.array().memory(),
        property
            .address
            .checked_add(layouts.fproperty.struct_property_struct as usize)?,
    )
    .filter(|value| *value != 0)
}

fn struct_type_of_param(
    layouts: &Layouts,
    memory: &dyn Memory,
    param: &ParamLayout,
) -> Option<usize> {
    if param.struct_type != 0 {
        return Some(param.struct_type);
    }
    let _ = (layouts, memory);
    None
}

fn ue_value_to_bvalue(state: &LiveState, value: Value, struct_type: usize) -> BValue {
    match value {
        Value::Bool(value) => BValue::Bool(value),
        Value::Int8(value) => BValue::Int(i64::from(value)),
        Value::Int16(value) => BValue::Int(i64::from(value)),
        Value::Int32(value) => BValue::Int(i64::from(value)),
        Value::Int64(value) => BValue::Int(value),
        Value::UInt8(value) => BValue::Int(i64::from(value)),
        Value::UInt16(value) => BValue::Int(i64::from(value)),
        Value::UInt32(value) => BValue::Int(i64::from(value)),
        Value::UInt64(value) => BValue::UInt(value),
        Value::Float(value) => BValue::Float(f64::from(value)),
        Value::Double(value) => BValue::Float(value),
        Value::Byte(value) => BValue::Int(i64::from(value)),
        Value::Enum(value) => BValue::Int(i64::from(value)),
        Value::Name(value) => BValue::Name(value),
        Value::Str(value) => BValue::Str(value),
        Value::Text(value) => BValue::Text(value),
        Value::TextRaw(bytes) => match state.engine.text_to_string(&state.layouts, &MEMORY, &bytes)
        {
            Some(text) => BValue::Text(text),
            // Never hand raw engine FText bytes to Lua: a copy of a
            // refcounted FText that is later written back is a double owner.
            None => {
                crate::crash::write_line(
                    "[PandemoniumLoader] M6: ERROR: FText could not be converted to a string; returning empty text",
                );
                BValue::Text(String::new())
            }
        },
        Value::Vector([x, y, z]) => BValue::Struct(vec![
            ("X".to_string(), BValue::Float(x)),
            ("Y".to_string(), BValue::Float(y)),
            ("Z".to_string(), BValue::Float(z)),
        ]),
        Value::Raw(bytes) => {
            if struct_type != 0 {
                decode_buffer_struct(state, struct_type, &bytes)
            } else {
                BValue::Raw(bytes)
            }
        }
        Value::Object {
            address,
            class_name: _,
            name: _,
        } => BValue::Object(address),
        Value::SoftObject(path) => BValue::SoftObject(path),
        Value::Struct(fields) => BValue::Struct(
            fields
                .into_iter()
                .map(|(name, value)| (name, ue_value_to_bvalue(state, value, 0)))
                .collect(),
        ),
        Value::Array { len: _, elements } => BValue::Array(
            elements
                .into_iter()
                .map(|value| ue_value_to_bvalue(state, value, 0))
                .collect(),
        ),
        Value::Unsupported { .. } => BValue::Nil,
    }
}

struct BufferView<'a> {
    base: usize,
    bytes: &'a [u8],
    live: &'a dyn Memory,
}

impl Memory for BufferView<'_> {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        if let Some(offset) = addr.checked_sub(self.base) {
            if offset
                .checked_add(buf.len())
                .is_some_and(|end| end <= self.bytes.len())
            {
                buf.copy_from_slice(&self.bytes[offset..offset + buf.len()]);
                return true;
            }
        }
        self.live.read_into(addr, buf)
    }

    fn write_into(&self, _addr: usize, _buf: &[u8]) -> bool {
        false
    }
}

struct BufferMemory {
    bytes: RefCell<Vec<u8>>,
}

impl BufferMemory {
    fn new(len: usize) -> Self {
        Self {
            bytes: RefCell::new(vec![0u8; len]),
        }
    }

    fn into_inner(self) -> Vec<u8> {
        self.bytes.into_inner()
    }
}

impl Memory for BufferMemory {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        let bytes = self.bytes.borrow();
        if addr
            .checked_add(buf.len())
            .is_some_and(|end| end <= bytes.len())
        {
            buf.copy_from_slice(&bytes[addr..addr + buf.len()]);
            true
        } else {
            false
        }
    }

    fn write_into(&self, addr: usize, buf: &[u8]) -> bool {
        let mut bytes = self.bytes.borrow_mut();
        if addr
            .checked_add(buf.len())
            .is_some_and(|end| end <= bytes.len())
        {
            bytes[addr..addr + buf.len()].copy_from_slice(buf);
            true
        } else {
            false
        }
    }
}

/// Read a value from `memory` at `address` using live property metadata.
fn read_value_at(
    state: &LiveState,
    reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    memory: &dyn Memory,
    address: usize,
    kind: &PropertyKind,
    element_size: usize,
    bool_mask: Option<BoolMask>,
    struct_type: usize,
    depth: usize,
) -> Result<BValue, String> {
    if depth > 16 {
        return Err("struct/array nesting is too deep".to_string());
    }
    let layouts = state.layouts;
    let u8_at = |offset: usize| -> Option<u8> {
        let mut byte = [0u8; 1];
        memory
            .read_into(address.checked_add(offset)?, &mut byte)
            .then_some(byte[0])
    };
    let u16_at = |offset: usize| -> Option<u16> {
        let mut bytes = [0u8; 2];
        memory
            .read_into(address.checked_add(offset)?, &mut bytes)
            .then(|| u16::from_le_bytes(bytes))
    };
    let u32_at = |offset: usize| -> Option<u32> {
        let mut bytes = [0u8; 4];
        memory
            .read_into(address.checked_add(offset)?, &mut bytes)
            .then(|| u32::from_le_bytes(bytes))
    };
    let u64_at = |offset: usize| -> Option<u64> {
        let mut bytes = [0u8; 8];
        memory
            .read_into(address.checked_add(offset)?, &mut bytes)
            .then(|| u64::from_le_bytes(bytes))
    };

    Ok(match kind {
        PropertyKind::Bool => {
            let mask = bool_mask.ok_or_else(|| "bool property has no mask".to_string())?;
            BValue::Bool(u8_at(mask.byte_offset as usize).unwrap_or(0) & mask.byte_mask != 0)
        }
        PropertyKind::Int8 => BValue::Int(i64::from(u8_at(0).unwrap_or(0) as i8)),
        PropertyKind::Int16 => BValue::Int(i64::from(u16_at(0).unwrap_or(0) as i16)),
        PropertyKind::Int32 => BValue::Int(i64::from(u32_at(0).unwrap_or(0) as i32)),
        PropertyKind::Int64 => BValue::Int(u64_at(0).unwrap_or(0) as i64),
        PropertyKind::UInt16 => BValue::Int(i64::from(u16_at(0).unwrap_or(0))),
        PropertyKind::UInt32 => BValue::Int(i64::from(u32_at(0).unwrap_or(0))),
        PropertyKind::UInt64 => BValue::UInt(u64_at(0).unwrap_or(0)),
        PropertyKind::Float => BValue::Float(f64::from(f32::from_bits(u32_at(0).unwrap_or(0)))),
        PropertyKind::Double => BValue::Float(f64::from_bits(u64_at(0).unwrap_or(0))),
        PropertyKind::Byte => BValue::Int(i64::from(u8_at(0).unwrap_or(0))),
        PropertyKind::Enum => match element_size {
            2 => BValue::Int(i64::from(u16_at(0).unwrap_or(0))),
            4 => BValue::Int(i64::from(u32_at(0).unwrap_or(0))),
            8 => BValue::Int(u64_at(0).unwrap_or(0) as i64),
            _ => BValue::Int(i64::from(u8_at(0).unwrap_or(0))),
        },
        PropertyKind::Name => {
            let index = u32_at(0).unwrap_or(0);
            let number = u32_at(4).unwrap_or(0);
            BValue::Name(
                state
                    .engine
                    .fname_to_string(index, number)
                    .unwrap_or_else(|| format!("FName({index},{number})")),
            )
        }
        PropertyKind::Str => {
            let data = u64_at(0).unwrap_or(0) as usize;
            let num = u32_at(8).unwrap_or(0) as i32;
            if data == 0 || num <= 0 {
                BValue::Str(String::new())
            } else {
                let units = (num as usize).saturating_sub(1);
                let mut bytes = vec![0u8; units.saturating_mul(2)];
                if memory.read_into(data, &mut bytes) {
                    let wide = bytes
                        .chunks_exact(2)
                        .map(|pair| u16::from_le_bytes([pair[0], pair[1]]))
                        .take_while(|unit| *unit != 0)
                        .collect::<Vec<_>>();
                    BValue::Str(String::from_utf16_lossy(&wide))
                } else {
                    BValue::Str(String::new())
                }
            }
        }
        PropertyKind::Text => {
            let bytes = read_bytes(memory, address, element_size)
                .ok_or_else(|| "cannot read FText bytes".to_string())?;
            match state.engine.text_to_string(&layouts, &MEMORY, &bytes) {
                Some(text) => BValue::Text(text),
                None => BValue::Raw(bytes),
            }
        }
        PropertyKind::Object | PropertyKind::Class | PropertyKind::WeakObject => {
            BValue::Object(u64_at(0).unwrap_or(0) as usize)
        }
        PropertyKind::Struct => {
            if struct_type == 0 {
                return Ok(BValue::Struct(Vec::new()));
            }
            let children = reflection.properties_arc(ObjPtr::from_raw(struct_type));
            let mut fields = Vec::with_capacity(children.len());
            for child in children.iter() {
                let child_address = address.saturating_add(child.offset as usize);
                let child_struct = struct_type_of(reflection, &child).unwrap_or(0);
                let value = read_value_at(
                    state,
                    reflection,
                    memory,
                    child_address,
                    &child.kind,
                    child.element_size.max(0) as usize,
                    child.bool_mask,
                    child_struct,
                    depth + 1,
                )?;
                fields.push((child.name.clone(), value));
            }
            BValue::Struct(fields)
        }
        PropertyKind::Array => {
            let data = u64_at(0).unwrap_or(0) as usize;
            let len = u32_at(8).unwrap_or(0);
            if data == 0 || len == 0 {
                BValue::Array(Vec::new())
            } else {
                BValue::Array(Vec::new())
            }
        }
        PropertyKind::SoftObject => pndm_ue::soft::read(memory, address, |index, number| {
            state.engine.fname_to_string(index, number)
        })
        .map(BValue::SoftObject)
        .unwrap_or_else(|| BValue::Unsupported(kind.to_string())),
        PropertyKind::Map
        | PropertyKind::Set
        | PropertyKind::Delegate
        | PropertyKind::MulticastDelegate
        | PropertyKind::SparseDelegate
        | PropertyKind::Other(_) => BValue::Unsupported(kind.to_string()),
    })
}

/// Read a map key/value or set element without detaching composite shapes.
///
/// Arrays and structs are returned as live reference markers, exactly like
/// `array_get` does, so a later `MapValue`/`MapKey` reference can still write
/// into the original slot.  Scalars use the normal property reader.
fn read_map_element(
    state: &LiveState,
    reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    memory: &dyn Memory,
    address: usize,
    property: &Property,
    depth: usize,
) -> Result<BValue, String> {
    match &property.kind {
        PropertyKind::Array => Ok(BValue::ArrayRef),
        PropertyKind::Struct => Ok(BValue::StructRef),
        PropertyKind::Map => Ok(BValue::MapRef),
        PropertyKind::Set => Ok(BValue::SetRef),
        _ => {
            let struct_type = struct_type_of(reflection, property).unwrap_or(0);
            read_value_at(
                state,
                reflection,
                memory,
                address,
                &property.kind,
                property.element_size.max(0) as usize,
                property.bool_mask,
                struct_type,
                depth,
            )
        }
    }
}

/// Hash a Lua-side map key with the same functions used for existing slots.
///
/// Only the key kinds listed here have a UE hash implementation in M6; other
/// kinds are rejected before any memory is touched.
fn key_hash_bvalue(
    state: &LiveState,
    kind: &PropertyKind,
    element_size: usize,
    value: &BValue,
) -> Result<u32, String> {
    let unsupported = || format!("TMap.Add: key type {kind} not supported");
    Ok(match kind {
        PropertyKind::Int8 => (number(value)? as i8 as i32) as u32,
        PropertyKind::Int16 => (number(value)? as i16 as i32) as u32,
        PropertyKind::Int32 => number(value)? as i32 as u32,
        PropertyKind::UInt16 => number(value)? as u16 as u32,
        PropertyKind::UInt32 => number(value)? as u32,
        PropertyKind::Byte => number(value)? as u8 as u32,
        PropertyKind::Enum => match element_size {
            1 => number(value)? as u8 as u32,
            2 => number(value)? as u16 as u32,
            4 => number(value)? as u32,
            8 => number(value)? as u64 as u32,
            _ => return Err(unsupported()),
        },
        PropertyKind::Int64 | PropertyKind::UInt64 => {
            let raw = match value {
                BValue::UInt(value) => *value,
                _ => number(value)? as u64,
            };
            hash_u64(raw)
        }
        PropertyKind::Name => {
            let name = match value {
                BValue::Name(name) | BValue::Str(name) => name,
                _ => return Err("expected an FName".to_string()),
            };
            let (index, number) = state
                .engine
                .find_name(name)
                .ok_or_else(|| format!("FName constructor failed for {name:?}"))?;
            hash_name(index, number)
        }
        PropertyKind::Object | PropertyKind::Class => {
            let address = match value {
                BValue::Object(address) => *address,
                BValue::Int(address) => *address as usize,
                BValue::Nil => 0,
                _ => return Err("expected a UObject".to_string()),
            };
            hash_pointer(address)
        }
        _ => return Err(unsupported()),
    })
}

/// Key comparison used by `Find` and by the overwrite path in `Add`.
fn keys_equal(left: &BValue, right: &BValue) -> bool {
    match (left, right) {
        (BValue::Name(a), BValue::Str(b)) | (BValue::Str(a), BValue::Name(b)) => a == b,
        (BValue::Int(a), BValue::UInt(b)) | (BValue::UInt(b), BValue::Int(a)) => {
            *a >= 0 && (*a as u64) == *b
        }
        (BValue::Int(a), BValue::Float(b)) | (BValue::Float(b), BValue::Int(a)) => {
            (*a as f64) == *b
        }
        (BValue::UInt(a), BValue::Float(b)) | (BValue::Float(b), BValue::UInt(a)) => {
            (*a as f64) == *b
        }
        _ => left == right,
    }
}

fn decode_buffer_struct(state: &LiveState, struct_type: usize, bytes: &[u8]) -> BValue {
    let Ok(mut reflection) = state.reflection.try_borrow_mut() else {
        return BValue::Raw(bytes.to_vec());
    };
    let view = BufferView {
        base: 0,
        bytes,
        live: &MEMORY,
    };
    match read_value_at(
        state,
        &mut reflection,
        &view,
        0,
        &PropertyKind::Struct,
        bytes.len(),
        None,
        struct_type,
        0,
    ) {
        Ok(value) => value,
        Err(_) => BValue::Raw(bytes.to_vec()),
    }
}

fn bvalue_to_ue_for_kind(
    state: &LiveState,
    reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    kind: &PropertyKind,
    struct_type: usize,
    size: usize,
    value: &BValue,
) -> Result<Value, String> {
    Ok(match kind {
        PropertyKind::Bool => match value {
            BValue::Bool(value) => Value::Bool(*value),
            BValue::Int(value) => Value::Bool(*value != 0),
            _ => return Err("expected a boolean".to_string()),
        },
        PropertyKind::Int8 => Value::Int8(number(value)? as i8),
        PropertyKind::Int16 => Value::Int16(number(value)? as i16),
        PropertyKind::Int32 => Value::Int32(number(value)? as i32),
        PropertyKind::Int64 => Value::Int64(number(value)?),
        PropertyKind::UInt16 => Value::UInt16(number(value)? as u16),
        PropertyKind::UInt32 => Value::UInt32(number(value)? as u32),
        PropertyKind::UInt64 => Value::UInt64(number(value)? as u64),
        PropertyKind::Float => Value::Float(float(value)? as f32),
        PropertyKind::Double => Value::Double(float(value)?),
        PropertyKind::Byte => Value::Byte(number(value)? as u8),
        PropertyKind::Enum => Value::Enum(number(value)? as u8),
        PropertyKind::Name => match value {
            BValue::Name(name) | BValue::Str(name) => Value::Name(name.clone()),
            _ => return Err("expected an FName".to_string()),
        },
        PropertyKind::Str => match value {
            BValue::Str(text) => Value::Str(text.clone()),
            _ => return Err("expected a string".to_string()),
        },
        PropertyKind::Text => match value {
            BValue::Text(text) => Value::Text(text.clone()),
            BValue::Raw(bytes) => Value::TextRaw(bytes.clone()),
            _ => return Err("expected an FText".to_string()),
        },
        PropertyKind::Object | PropertyKind::Class | PropertyKind::WeakObject => {
            let address = match value {
                BValue::Object(address) => *address,
                BValue::Int(address) => *address as usize,
                BValue::Nil => 0,
                _ => return Err("expected a UObject".to_string()),
            };
            Value::Object {
                address,
                class_name: None,
                name: None,
            }
        }
        PropertyKind::Struct => match value {
            BValue::StructSource(source) => {
                let source = resolve_ref(state, reflection, source)?;
                let source_struct = struct_type_of(reflection, &source.property).unwrap_or(0);
                if source.property.kind != PropertyKind::Struct {
                    return Err("struct source reference is not a struct".to_string());
                }
                if struct_type != 0 && source_struct == struct_type {
                    let memory = BufferMemory::new(size);
                    let children = reflection.properties_arc(ObjPtr::from_raw(struct_type));
                    copy_struct_properties(
                        &MEMORY,
                        &memory,
                        &MEMORY,
                        state.engine,
                        &state.layouts,
                        source.address,
                        0,
                        &children,
                        reflection,
                        0,
                    )?;
                    Value::Raw(memory.into_inner())
                } else {
                    // Different struct types: keep the previous table-based
                    // conversion, but read the source fields through reflection
                    // first.
                    let fields = read_value_at(
                        state,
                        reflection,
                        &MEMORY,
                        source.address,
                        &source.property.kind,
                        source.property.element_size.max(0) as usize,
                        source.property.bool_mask,
                        source_struct,
                        0,
                    )?;
                    return bvalue_to_ue_for_kind(
                        state,
                        reflection,
                        kind,
                        struct_type,
                        size,
                        &fields,
                    );
                }
            }
            BValue::Struct(fields) => {
                if struct_type == 0 {
                    return Err("struct type is unknown".to_string());
                }
                let memory = BufferMemory::new(size);
                let children = reflection.properties_arc(ObjPtr::from_raw(struct_type));
                for (name, field) in fields {
                    let Some(child) = children.iter().find(|child| &child.name == name) else {
                        continue;
                    };
                    let child_struct = struct_type_of(reflection, child).unwrap_or(0);
                    let ue = bvalue_to_ue_for_kind(
                        state,
                        reflection,
                        &child.kind,
                        child_struct,
                        child.element_size.max(0) as usize,
                        field,
                    )?;
                    write_property_value_with_layout(
                        &memory,
                        state.engine,
                        &state.layouts,
                        child.offset as usize,
                        child,
                        &ue,
                    )?;
                }
                Value::Raw(memory.into_inner())
            }
            // Never replay raw struct bytes: unreflected native members (e.g. a
            // `TSharedPtr`) would be duplicated without a refcount.
            BValue::Raw(_) => {
                return Err("raw struct bytes cannot be written; use a struct table".to_string())
            }
            _ => return Err("expected a struct table".to_string()),
        },
        // Soft object/class parameters and properties carry an asset path;
        // `call.rs`/`write.rs` turn it into the 40-byte TSoftObjectPtr layout.
        // A UObject is accepted too and stored as its own path.
        PropertyKind::SoftObject => match value {
            BValue::SoftObject(path) | BValue::Str(path) | BValue::Name(path) => {
                Value::SoftObject(path.clone())
            }
            BValue::Object(address) => {
                let path = reflection
                    .path_name(ObjPtr::from_raw(*address))
                    .ok_or_else(|| format!("cannot resolve the path of object {address:#x}"))?;
                Value::SoftObject(path)
            }
            BValue::Nil => Value::SoftObject(String::new()),
            _ => return Err("expected a soft object path string or UObject".to_string()),
        },
        PropertyKind::Array => match value {
            BValue::Array(items) => {
                let mut elements = Vec::with_capacity(items.len());
                for item in items {
                    match item {
                        BValue::Object(address) => elements.push(Value::Object {
                            address: *address,
                            class_name: None,
                            name: None,
                        }),
                        BValue::UInt(address) => elements.push(Value::UInt64(*address)),
                        BValue::Int(address) if *address >= 0 => {
                            elements.push(Value::UInt64(*address as u64))
                        }
                        BValue::Nil => elements.push(Value::Object {
                            address: 0,
                            class_name: None,
                            name: None,
                        }),
                        _ => {
                            return Err(
                                "array arguments must contain only UObject values".to_string()
                            )
                        }
                    }
                }
                Value::Array {
                    len: elements.len() as u32,
                    elements,
                }
            }
            _ => return Err("expected an array".to_string()),
        },
        PropertyKind::Map
        | PropertyKind::Set
        | PropertyKind::Delegate
        | PropertyKind::MulticastDelegate
        | PropertyKind::SparseDelegate
        | PropertyKind::Other(_) => return Err(format!("{kind} arguments are not supported yet")),
    })
}

/// Write `value` into an already resolved property (struct sources are
/// copied in place through reflection, raw struct bytes are refused).
fn write_resolved(
    state: &LiveState,
    reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    resolved: &Resolved,
    value: &BValue,
) -> Result<(), String> {
    let property = &resolved.property;
    let struct_type = struct_type_of(reflection, property).unwrap_or(0);
    // A struct userdata read from another property of the same
    // UScriptStruct is copied in place.  This keeps raw FName identities
    // (including `None`) and avoids rebuilding the value from rendered Lua
    // fields.
    if let BValue::StructSource(source) = value {
        if property.kind == PropertyKind::Struct {
            let source = resolve_ref(state, reflection, source)?;
            let source_struct = struct_type_of(reflection, &source.property).unwrap_or(0);
            if source.property.kind == PropertyKind::Struct
                && struct_type != 0
                && source_struct == struct_type
            {
                let children = reflection.properties_arc(ObjPtr::from_raw(struct_type));
                return copy_struct_properties(
                    &MEMORY,
                    &MEMORY,
                    &MEMORY,
                    state.engine,
                    &state.layouts,
                    source.address,
                    resolved.address,
                    &children,
                    &mut *reflection,
                    0,
                );
            }
        }
    }
    let ue = bvalue_to_ue_for_kind(
        state,
        reflection,
        &property.kind,
        struct_type,
        property.element_size.max(0) as usize,
        value,
    )?;
    write_property_value_with_layout(
        &MEMORY,
        state.engine,
        &state.layouts,
        resolved.address,
        property,
        &ue,
    )
}

fn number(value: &BValue) -> Result<i64, String> {
    match value {
        BValue::Int(value) => Ok(*value),
        BValue::UInt(value) => Ok(*value as i64),
        BValue::Float(value) => Ok(*value as i64),
        BValue::Bool(value) => Ok(i64::from(*value)),
        _ => Err(format!("expected a number, got {value:?}")),
    }
}

fn float(value: &BValue) -> Result<f64, String> {
    match value {
        BValue::Float(value) => Ok(*value),
        _ => Ok(number(value)? as f64),
    }
}

// ---------------------------------------------------------------------------
// Backend
// ---------------------------------------------------------------------------

#[derive(Clone)]
struct Resolved {
    address: usize,
    property: Property,
}

fn resolve_ref(
    state: &LiveState,
    reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    reference: &ValueRef,
) -> Result<Resolved, String> {
    match reference {
        ValueRef::Property { object, name } => {
            let class = reflection
                .class(ObjPtr::from_raw(*object))
                .ok_or_else(|| format!("object {object:#x} has no class"))?;
            let property = reflection
                .find_property(class, name)
                .ok_or_else(|| format!("property {name:?} not found"))?;
            let address = object
                .checked_add(property.offset as usize)
                .ok_or_else(|| "property address overflows".to_string())?;
            Ok(Resolved { address, property })
        }
        ValueRef::Field { base, name } => {
            let parent = resolve_ref(state, reflection, base)?;
            if parent.property.kind != PropertyKind::Struct {
                return Err(format!(
                    "field {name:?} requested on {} property {:?}",
                    parent.property.kind, parent.property.name
                ));
            }
            let struct_type = struct_type_of(reflection, &parent.property)
                .ok_or_else(|| "struct type is unknown".to_string())?;
            let property = reflection
                .find_property(ObjPtr::from_raw(struct_type), name)
                .ok_or_else(|| format!("struct has no field {name:?}"))?;
            let address = parent
                .address
                .checked_add(property.offset as usize)
                .ok_or_else(|| "field address overflows".to_string())?;
            Ok(Resolved { address, property })
        }
        ValueRef::Element { base, index } => {
            let parent = resolve_ref(state, reflection, base)?;
            if parent.property.kind != PropertyKind::Array {
                return Err("element access on a non-array".to_string());
            }
            let memory = reflection.array().memory();
            let data = read_ptr(memory, parent.address)
                .ok_or_else(|| "array data is unreadable".to_string())?;
            let len = read_u32(memory, parent.address.saturating_add(8)).unwrap_or(0);
            if *index >= len {
                return Err(format!("array index {} out of bounds ({len})", index + 1));
            }
            let inner_offset = state.layouts.fproperty.array_inner as usize;
            let inner = (inner_offset != 0)
                .then(|| read_ptr(memory, parent.property.address.saturating_add(inner_offset)))
                .flatten()
                .ok_or_else(|| "array inner property is unavailable".to_string())?;
            let property = reflection
                .property_at(inner)
                .ok_or_else(|| "array inner property is unreadable".to_string())?;
            let size = property.element_size.max(0) as usize;
            let address = data
                .checked_add((*index as usize).saturating_mul(size))
                .ok_or_else(|| "array element address overflows".to_string())?;
            Ok(Resolved { address, property })
        }
        ValueRef::MapKey { base, index } | ValueRef::MapValue { base, index } => {
            let parent = resolve_ref(state, reflection, base)?;
            if parent.property.kind != PropertyKind::Map {
                return Err("map entry access on a non-TMap".to_string());
            }
            let layout = reflection.map_property_layout(&parent.property)?;
            let memory = reflection.array().memory();
            let header = read_header(memory, parent.address)?;
            if !header.is_allocated(memory, *index) {
                return Err(format!("map slot {index} is not allocated"));
            }
            let set = layout.layout.set_layout;
            let slot = slot_address(&header, set.size.max(0) as usize, *index)?;
            let is_value = matches!(reference, ValueRef::MapValue { .. });
            let (property, offset) = if is_value {
                (&layout.value, layout.layout.value_offset.max(0) as usize)
            } else {
                (&layout.key, 0)
            };
            let address = slot
                .checked_add(offset)
                .ok_or_else(|| "map entry address overflows".to_string())?;
            Ok(Resolved {
                address,
                property: property.clone(),
            })
        }
    }
}

impl Backend for LiveBackend {
    fn capture(&self, object: Obj) -> Result<pndm_lua::Handle, String> {
        let array = m4::object_array().ok_or("UObject array unavailable")?;
        let identity = pndm_ue::StrictObjectRef::capture(&array, ObjPtr::from_raw(object))
            .ok_or_else(|| {
                format!("invalid UObject {object:#x}: missing slot, garbage or unreachable")
            })?;
        Ok(Rc::new(move || {
            identity.resolve(&array).map(ObjPtr::raw).ok_or_else(|| {
                format!("stale UObject {identity:?}: freed, reused, garbage or unreachable")
            })
        }))
    }

    fn is_valid(&self, object: Obj) -> bool {
        if object == 0 {
            return false;
        }
        let Ok(reflection) = self.state.reflection.try_borrow_mut() else {
            return false;
        };
        let object = ObjPtr::from_raw(object);
        if !has_live_object_flags(reflection.array(), object) {
            return false;
        }
        // The object must still be a readable `UObject` with a readable class.
        // Do not consult a stale cached object/class name here: `IsValid` runs
        // on every poll of live UI and must stay O(1).
        let Some(_class) = reflection.class(object) else {
            return false;
        };
        match reflection.array().internal_index(object) {
            // `INDEX_NONE` is used for objects the array has not indexed yet
            // (for example a template being constructed).  The readable
            // class pointer above is the strongest check available then.
            Some(u32::MAX) => true,
            Some(index) => reflection.array().get(index) == Some(object),
            None => false,
        }
    }

    fn struct_is_valid(&self, reference: &ValueRef) -> bool {
        let Ok(mut reflection) = self.state.reflection.try_borrow_mut() else {
            return false;
        };
        let Ok(resolved) = resolve_ref(&self.state, &mut reflection, reference) else {
            return false;
        };
        if resolved.property.kind != PropertyKind::Struct {
            return false;
        }
        let size = resolved.property.element_size.max(0) as usize;
        if size == 0 {
            // A statically sized empty struct has no storage to validate.
            return true;
        }
        let memory = reflection.array().memory();
        let mut byte = [0u8; 1];
        let last = resolved.address.saturating_add(size - 1);
        // Never dereference the payload: only prove that the first and last
        // byte of the backing storage are readable.  Detached structs are
        // handled by the Lua layer and never reach this method.
        memory.read_into(resolved.address, &mut byte) && memory.read_into(last, &mut byte)
    }

    fn full_name(&self, object: Obj) -> Option<String> {
        let mut reflection = self.state.reflection.try_borrow_mut().ok()?;
        reflection.full_name(ObjPtr::from_raw(object))
    }

    fn name(&self, object: Obj) -> Option<String> {
        let mut reflection = self.state.reflection.try_borrow_mut().ok()?;
        reflection.name(ObjPtr::from_raw(object))
    }

    fn class(&self, object: Obj) -> Option<Obj> {
        let reflection = self.state.reflection.try_borrow().ok()?;
        reflection
            .class(ObjPtr::from_raw(object))
            .map(|class| class.raw())
    }

    fn outer(&self, object: Obj) -> Option<Obj> {
        let reflection = self.state.reflection.try_borrow().ok()?;
        reflection
            .outer(ObjPtr::from_raw(object))
            .map(|outer| outer.raw())
    }

    fn class_name(&self, object: Obj) -> Option<String> {
        let mut reflection = self.state.reflection.try_borrow_mut().ok()?;
        reflection.class_name(ObjPtr::from_raw(object))
    }

    fn is_a(&self, object: Obj, class_name: &str) -> bool {
        let Ok(mut reflection) = self.state.reflection.try_borrow_mut() else {
            return false;
        };
        let mut current = reflection.class(ObjPtr::from_raw(object));
        for _ in 0..64 {
            let Some(class) = current else {
                return false;
            };
            if reflection.name(class).as_deref() == Some(class_name) {
                return true;
            }
            current = reflection.class(class);
        }
        false
    }

    fn find_object(&self, path: &str) -> Option<Obj> {
        let mut reflection = self.state.reflection.try_borrow_mut().ok()?;
        reflection
            .find_object_by_path(path)
            .map(|object| object.raw())
    }

    fn find_first_of(&self, class_name: &str) -> Option<Obj> {
        let mut reflection = self.state.reflection.try_borrow_mut().ok()?;
        reflection
            .find_first_instance_of(class_name)
            .map(|object| object.raw())
    }

    fn find_all_of(&self, class_name: &str) -> Vec<Obj> {
        let Ok(mut reflection) = self.state.reflection.try_borrow_mut() else {
            return Vec::new();
        };
        reflection
            .find_all_instances_of(class_name)
            .into_iter()
            .map(|object| object.raw())
            .collect()
    }

    fn find_object_args(&self, class: Option<Obj>, name: &str) -> Option<Obj> {
        let mut reflection = self.state.reflection.try_borrow_mut().ok()?;
        if let Some(class) = class {
            let class_name = reflection.name(ObjPtr::from_raw(class))?;
            for object in reflection.find_all_of(&class_name) {
                if reflection.name(object).as_deref() == Some(name)
                    || reflection.full_name(object).as_deref() == Some(name)
                {
                    return Some(object.raw());
                }
            }
            return None;
        }
        if let Some(object) = reflection.find_object_by_path(name) {
            return Some(object.raw());
        }
        for index in 0..reflection.count() {
            let Some(object) = reflection.get(index) else {
                continue;
            };
            if reflection.name(object).as_deref() == Some(name) {
                return Some(object.raw());
            }
        }
        None
    }

    fn enum_entries(&self, name: &str) -> Option<Vec<(String, i64)>> {
        let mut reflection = self.state.reflection.try_borrow_mut().ok()?;
        let object = reflection.find_enum(name)?;
        let entries = reflection.enum_entries(object);
        if entries.is_empty() {
            return None;
        }
        Some(
            entries
                .into_iter()
                .map(|entry| (entry.name, entry.value))
                .collect(),
        )
    }

    fn data_table_rows(&self, object: Obj) -> Result<DataTableRows, String> {
        let rows = {
            let mut reflection = self.state.reflection.try_borrow_mut()
                .map_err(|_| "reflection is busy (re-entrant access)".to_string())?;
            reflection
                .data_table_rows(ObjPtr::from_raw(object))?
        };
        Ok(rows
            .into_iter()
            .map(|row| {
                let fields = row
                    .values
                    .into_iter()
                    .map(|(name, value)| (name, ue_value_to_bvalue(&self.state, value, 0)))
                    .collect();
                (row.key, fields)
            })
            .collect())
    }

    fn read_ref(&self, reference: &ValueRef) -> Result<BValue, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy (re-entrant access)".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        let property = &resolved.property;
        match property.kind {
            PropertyKind::Array => return Ok(BValue::ArrayRef),
            PropertyKind::Struct => return Ok(BValue::StructRef),
            PropertyKind::Map => return Ok(BValue::MapRef),
            PropertyKind::Set => return Ok(BValue::SetRef),
            PropertyKind::Delegate => return Ok(BValue::DelegateRef),
            PropertyKind::MulticastDelegate => return Ok(BValue::MulticastDelegateRef),
            PropertyKind::SparseDelegate => {
                return Ok(BValue::Unsupported("SparseDelegate".to_string()))
            }
            _ => {}
        }
        let struct_type = struct_type_of(&mut reflection, property).unwrap_or(0);
        read_value_at(
            &self.state,
            &mut reflection,
            &MEMORY,
            resolved.address,
            &property.kind,
            property.element_size.max(0) as usize,
            property.bool_mask,
            struct_type,
            0,
        )
    }

    fn write_ref(&self, reference: &ValueRef, value: &BValue) -> Result<(), String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy (re-entrant access)".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        let property = &resolved.property;
        // A rejected write is never silent: it is logged as an ERROR that
        // names the property and returned to Lua with the same text.
        write_resolved(&self.state, &mut reflection, &resolved, value).map_err(|error| {
            let message = format!("write to property {} rejected: {error}", property.name);
            crate::crash::write_line(&format!("[PandemoniumLoader] M6: ERROR: {message}"));
            message
        })
    }

    fn struct_fields(&self, reference: &ValueRef) -> Result<Vec<(String, BValue)>, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy (re-entrant access)".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        let property = &resolved.property;
        if property.kind != PropertyKind::Struct {
            return Err("not a struct".to_string());
        }
        let struct_type = struct_type_of(&mut reflection, property).unwrap_or(0);
        let value = read_value_at(
            &self.state,
            &mut reflection,
            &MEMORY,
            resolved.address,
            &property.kind,
            property.element_size.max(0) as usize,
            property.bool_mask,
            struct_type,
            0,
        )?;
        match value {
            BValue::Struct(fields) => Ok(fields),
            _ => Err("struct fields are unavailable".to_string()),
        }
    }

    fn array_len(&self, reference: &ValueRef) -> Result<u32, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Array {
            return Err("not an array".to_string());
        }
        read_u32(
            reflection.array().memory(),
            resolved.address.saturating_add(8),
        )
        .ok_or_else(|| "array length is unreadable".to_string())
    }

    fn array_get(&self, reference: &ValueRef, index: u32) -> Result<BValue, String> {
        self.read_ref(&ValueRef::element(reference.clone(), index))
    }

    fn array_set(&self, reference: &ValueRef, index: u32, value: &BValue) -> Result<(), String> {
        self.write_ref(&ValueRef::element(reference.clone(), index), value)
    }

    fn array_push(&self, reference: &ValueRef, value: &BValue) -> Result<(), String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Array {
            return Err("Add on a non-array".to_string());
        }
        let memory = reflection.array().memory();
        let old_data = read_ptr(memory, resolved.address).unwrap_or(0);
        let len = read_u32(memory, resolved.address.saturating_add(8)).unwrap_or(0);
        let inner_offset = self.state.layouts.fproperty.array_inner as usize;
        let inner = (inner_offset != 0)
            .then(|| {
                read_ptr(
                    memory,
                    resolved.property.address.saturating_add(inner_offset),
                )
            })
            .flatten()
            .ok_or_else(|| "array inner property is unavailable".to_string())?;
        let inner_property = reflection
            .property_at(inner)
            .ok_or_else(|| "array inner property is unreadable".to_string())?;
        let size = inner_property.element_size.max(0) as usize;
        if size == 0 {
            return Err("array element has no size".to_string());
        }
        let new_len = len
            .checked_add(1)
            .ok_or_else(|| "array is too large".to_string())?;
        let new_bytes = (new_len as usize)
            .checked_mul(size)
            .ok_or_else(|| "array allocation overflows".to_string())?;
        // Zeroed: the new element may be an FString whose writer trusts
        // whatever Data/Max the slot already holds.
        let new_data = pndm_ue::alloc_zeroed(self.state.engine, memory, new_bytes)
            .ok_or_else(|| "GMalloc failed for TArray growth".to_string())?;
        if len > 0 && old_data != 0 {
            let mut bytes = vec![0u8; len as usize * size];
            if !memory.read_into(old_data, &mut bytes) {
                return Err("cannot copy the existing array contents".to_string());
            }
            if !memory.write_into(new_data, &bytes) {
                return Err("cannot write the new array contents".to_string());
            }
        }
        let element_address = new_data + len as usize * size;
        let struct_type = struct_type_of(&mut reflection, &inner_property).unwrap_or(0);
        let ue = bvalue_to_ue_for_kind(
            &self.state,
            &mut reflection,
            &inner_property.kind,
            struct_type,
            size,
            value,
        )?;
        write_property_value_with_layout(
            &MEMORY,
            self.state.engine,
            &self.state.layouts,
            element_address,
            &inner_property,
            &ue,
        )?;
        memory.write_into(resolved.address, &(new_data as u64).to_le_bytes());
        memory.write_into(resolved.address.saturating_add(8), &new_len.to_le_bytes());
        memory.write_into(resolved.address.saturating_add(12), &new_len.to_le_bytes());
        // The old buffer is engine-owned; M6 does not free memory it did not
        // allocate (see the M3 ownership notes).
        Ok(())
    }

    fn array_remove(&self, reference: &ValueRef, index: u32) -> Result<bool, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy (re-entrant access)".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Array {
            return Err("RemoveAt on a non-array".to_string());
        }
        let memory = reflection.array().memory();
        let data = read_ptr(memory, resolved.address)
            .ok_or_else(|| "array data is unreadable".to_string())?;
        let len = read_u32(memory, resolved.address.saturating_add(8))
            .ok_or_else(|| "array length is unreadable".to_string())?;
        if index >= len {
            return Ok(false);
        }
        let inner_offset = self.state.layouts.fproperty.array_inner as usize;
        let inner = (inner_offset != 0)
            .then(|| {
                read_ptr(
                    memory,
                    resolved.property.address.saturating_add(inner_offset),
                )
            })
            .flatten()
            .ok_or_else(|| "array inner property is unavailable".to_string())?;
        let inner_property = reflection
            .property_at(inner)
            .ok_or_else(|| "array inner property is unreadable".to_string())?;
        let size = inner_property.element_size.max(0) as usize;
        if size == 0 {
            return Err("array element has no size".to_string());
        }
        let remaining = (len - index - 1) as usize;
        if remaining > 0 && data != 0 {
            let src = data
                .checked_add((index as usize + 1).saturating_mul(size))
                .ok_or_else(|| "array source address overflows".to_string())?;
            let dst = data
                .checked_add((index as usize).saturating_mul(size))
                .ok_or_else(|| "array destination address overflows".to_string())?;
            let mut bytes = vec![0u8; remaining * size];
            if !memory.read_into(src, &mut bytes) {
                return Err("cannot read array contents for RemoveAt".to_string());
            }
            if !memory.write_into(dst, &bytes) {
                return Err("cannot write array contents for RemoveAt".to_string());
            }
        }
        let new_len = len - 1;
        memory
            .write_into(resolved.address.saturating_add(8), &new_len.to_le_bytes())
            .then_some(())
            .ok_or_else(|| "cannot write array length".to_string())?;
        memory
            .write_into(resolved.address.saturating_add(12), &new_len.to_le_bytes())
            .then_some(())
            .ok_or_else(|| "cannot write array max length".to_string())?;
        Ok(true)
    }

    fn delegate_add(&self, reference: &ValueRef, callback: u64) -> Result<u64, String> {
        let array = m4::object_array().ok_or("UObject array unavailable")?;
        let capture = |o| {
            pndm_ue::StrictObjectRef::capture(&array, ObjPtr::from_raw(o))
                .ok_or_else(|| format!("invalid delegate UObject {o:#x}"))
        };
        let mut root = reference;
        let owner = loop {
            match root {
                ValueRef::Property { object, .. } => break capture(*object)?,
                ValueRef::Field { base, .. }
                | ValueRef::Element { base, .. }
                | ValueRef::MapKey { base, .. }
                | ValueRef::MapValue { base, .. } => root = base,
            }
        };
        let (address, multicast, signature) = {
            let mut reflection = self
                .state
                .reflection
                .try_borrow_mut()
                .map_err(|_| "reflection is busy".to_string())?;
            let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
            let multicast = match &resolved.property.kind {
                PropertyKind::MulticastDelegate => true,
                PropertyKind::Delegate => false,
                PropertyKind::SparseDelegate => {
                    return Err(format!(
                        "property {:?} is a sparse multicast delegate, which is not stored inline and cannot be bound",
                        resolved.property.name
                    ))
                }
                other => {
                    return Err(format!(
                        "property {:?} is {other}, not a script delegate",
                        resolved.property.name
                    ))
                }
            };
            let signature = self
                .delegate_signature(&mut reflection, &resolved.property)
                .ok_or_else(|| {
                    format!(
                        "cannot locate SignatureFunction for delegate property {:?}",
                        resolved.property.name
                    )
                })?;
            (resolved.address, multicast, signature)
        };

        let target = {
            let mut reflection = self
                .state
                .reflection
                .try_borrow_mut()
                .map_err(|_| "reflection is busy".to_string())?;
            self.helper_target(&mut reflection)?
        };
        let signature = capture(signature)?;
        let function = capture(target.function)?;
        capture(target.class)?;
        let owner_raw = owner
            .resolve(&array)
            .ok_or("stale delegate owner UObject")?
            .raw();
        // Root the helper so GC keeps it alive for as long as the entry exists.  The raw
        // constructor honours the root flag; SpawnObject ignores it, so it is only the
        // fallback for helper classes that cannot be constructed directly.
        let helper_flags = Some(RF_MARK_AS_ROOT_SET as i64 | RF_TRANSIENT as i64);
        let helper_object = match self.construct_fallback(
            target.class,
            Some(owner_raw),
            None,
            helper_flags,
            None,
            false,
            false,
        ) {
            Ok(object) => object,
            Err(_) => self.construct_ex(
                target.class,
                Some(owner_raw),
                None,
                helper_flags,
                None,
                false,
                false,
            )?,
        };
        let helper = capture(helper_object)?;
        let (helper_index, helper_serial) = {
            let reflection = self
                .state
                .reflection
                .try_borrow()
                .map_err(|_| "reflection is busy".to_string())?;
            object_weak(&reflection, helper_object)
                .ok_or_else(|| "helper object is not in GUObjectArray".to_string())?
        };
        let names = self.state.engine.fname_layout();
        let invocation = Invocation::new(helper_index, helper_serial, target.function_name);
        let previous = if multicast {
            None
        } else {
            Some(read_invocation(&MEMORY, address, names).ok_or("cannot read the FScriptDelegate")?)
        };
        let hook = m4::register_delegate_hook(
            helper_object,
            function
                .resolve(&array)
                .ok_or("stale delegate UFunction")?
                .raw(),
            move || {
                let array = m4::object_array()?;
                if owner.resolve(&array).is_none()
                    || helper.resolve(&array).is_none()
                    || function.resolve(&array).is_none()
                {
                    crate::crash::write_line("[PandemoniumLoader] stale delegate UObject");
                    return None;
                }
                let resolved = signature.resolve(&array);
                if resolved.is_none() {
                    crate::crash::write_line("[PandemoniumLoader] stale delegate signature");
                }
                resolved.map(ObjPtr::raw)
            },
            delegate_callback(callback),
        );

        let added = if multicast {
            append_invocation(&MEMORY, self.state.engine, address, names, invocation)
        } else {
            write_invocation(&MEMORY, address, names, invocation)
                .then_some(())
                .ok_or_else(|| "cannot write the FScriptDelegate".to_string())
        };
        if let Err(error) = added {
            m4::unregister_delegate_hook(hook);
            return Err(error);
        }

        let mut manager = self.state.delegates.borrow_mut();
        let handle = manager.next_handle();
        manager.bindings.insert(
            handle,
            DelegateBinding {
                previous,
                owner,
                hook,
                property: address,
                multicast,
                helper_index,
                helper_serial,
                function_name: target.function_name,
                callback,
            },
        );
        Ok(handle)
    }

    fn delegate_remove(&self, reference: &ValueRef, handle: u64) -> Result<Option<u64>, String> {
        let binding = {
            let manager = self.state.delegates.borrow();
            manager.bindings.get(&handle).cloned()
        };
        let Some(binding) = binding else {
            return Ok(None);
        };
        let address = {
            let mut reflection = self
                .state
                .reflection
                .try_borrow_mut()
                .map_err(|_| "reflection is busy".to_string())?;
            resolve_ref(&self.state, &mut reflection, reference)?.address
        };
        if address != binding.property {
            return Err("delegate handle belongs to a different property".to_string());
        }
        remove_binding_invocation(&binding, self.state.engine.fname_layout())?;
        m4::unregister_delegate_hook(binding.hook);
        self.state.delegates.borrow_mut().forget(handle, &binding);
        Ok(Some(binding.callback))
    }

    fn delegate_clear(&self, reference: &ValueRef) -> Result<Vec<u64>, String> {
        let address = {
            let mut reflection = self
                .state
                .reflection
                .try_borrow_mut()
                .map_err(|_| "reflection is busy".to_string())?;
            resolve_ref(&self.state, &mut reflection, reference)?.address
        };
        let mut handles = {
            let manager = self.state.delegates.borrow();
            manager.bindings.iter()
                .filter(|(_, binding)| binding.property == address)
                .map(|(handle, _)| *handle)
                .collect::<Vec<_>>()
        };
        handles.sort_unstable_by(|a, b| b.cmp(a));
        let names = self.state.engine.fname_layout();
        let mut removed = Vec::new();
        for handle in handles {
            let binding = self.state.delegates.borrow().bindings[&handle].clone();
            remove_binding_invocation(&binding, names)?;
            m4::unregister_delegate_hook(binding.hook);
            self.state.delegates.borrow_mut().forget(handle, &binding);
            removed.push(binding.callback);
        }
        Ok(removed)
    }

    fn map_len(&self, reference: &ValueRef) -> Result<u32, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Map {
            return Err("not a TMap".to_string());
        }
        Ok(read_header(&MEMORY, resolved.address)?.live_len())
    }

    fn map_entries(&self, reference: &ValueRef) -> Result<Vec<(BValue, BValue)>, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Map {
            return Err("not a TMap".to_string());
        }
        let layout = reflection.map_property_layout(&resolved.property)?;
        let header = read_header(&MEMORY, resolved.address)?;
        let slots = allocated_slots_with_header(&MEMORY, &header)?;
        let size = layout.layout.set_layout.size.max(0) as usize;
        let value_offset = layout.layout.value_offset.max(0) as usize;
        let mut entries = Vec::with_capacity(slots.len());
        for slot in slots {
            let address = slot_address(&header, size, slot)?;
            let key = read_map_element(
                &self.state,
                &mut reflection,
                &MEMORY,
                address,
                &layout.key,
                0,
            )?;
            let value_address = address
                .checked_add(value_offset)
                .ok_or_else(|| "map value address overflows".to_string())?;
            let value = read_map_element(
                &self.state,
                &mut reflection,
                &MEMORY,
                value_address,
                &layout.value,
                0,
            )?;
            entries.push((key, value));
        }
        Ok(entries)
    }

    fn map_entry_indices(&self, reference: &ValueRef) -> Result<Vec<u32>, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Map {
            return Err("not a TMap".to_string());
        }
        let header = read_header(&MEMORY, resolved.address)?;
        allocated_slots_with_header(&MEMORY, &header)
    }

    fn map_find(
        &self,
        reference: &ValueRef,
        key: &BValue,
    ) -> Result<Option<(u32, BValue)>, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Map {
            return Err("not a TMap".to_string());
        }
        let layout = reflection.map_property_layout(&resolved.property)?;
        let header = read_header(&MEMORY, resolved.address)?;
        let slots = allocated_slots_with_header(&MEMORY, &header)?;
        let size = layout.layout.set_layout.size.max(0) as usize;
        let value_offset = layout.layout.value_offset.max(0) as usize;
        for slot in slots {
            let address = slot_address(&header, size, slot)?;
            let existing = read_map_element(
                &self.state,
                &mut reflection,
                &MEMORY,
                address,
                &layout.key,
                0,
            )?;
            if keys_equal(&existing, key) {
                let value_address = address
                    .checked_add(value_offset)
                    .ok_or_else(|| "map value address overflows".to_string())?;
                let value = read_map_element(
                    &self.state,
                    &mut reflection,
                    &MEMORY,
                    value_address,
                    &layout.value,
                    0,
                )?;
                return Ok(Some((slot, value)));
            }
        }
        Ok(None)
    }

    fn map_add(&self, reference: &ValueRef, key: &BValue, value: &BValue) -> Result<(), String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Map {
            return Err("Add on a non-TMap".to_string());
        }
        let layout: MapPropertyLayout = reflection.map_property_layout(&resolved.property)?;
        let set = layout.layout.set_layout;
        let size = set.size.max(0) as usize;
        let value_offset = layout.layout.value_offset.max(0) as usize;
        let header = read_header(&MEMORY, resolved.address)?;
        let slots = allocated_slots_with_header(&MEMORY, &header)?;

        // Existing key: overwrite the value in place, keeping the slot and its
        // hash links untouched.
        for slot in slots {
            let address = slot_address(&header, size, slot)?;
            let existing = read_map_element(
                &self.state,
                &mut reflection,
                &MEMORY,
                address,
                &layout.key,
                0,
            )?;
            if keys_equal(&existing, key) {
                let value_address = address
                    .checked_add(value_offset)
                    .ok_or_else(|| "map value address overflows".to_string())?;
                let struct_type = struct_type_of(&mut reflection, &layout.value).unwrap_or(0);
                let ue = bvalue_to_ue_for_kind(
                    &self.state,
                    &mut reflection,
                    &layout.value.kind,
                    struct_type,
                    layout.value.element_size.max(0) as usize,
                    value,
                )?;
                return write_property_value_with_layout(
                    &MEMORY,
                    self.state.engine,
                    &self.state.layouts,
                    value_address,
                    &layout.value,
                    &ue,
                );
            }
        }

        // Insert.  Hash the key with the same functions the engine uses, then
        // prove every existing slot is reachable before touching memory.
        let hash = key_hash_bvalue(
            &self.state,
            &layout.key.kind,
            layout.key.element_size.max(0) as usize,
            key,
        )?;
        verify_hash_chain(&MEMORY, &header, set, |address| {
            key_hash_memory(
                &layout.key.kind,
                layout.key.element_size.max(0) as usize,
                &MEMORY,
                address,
            )
        })?;
        let bucket = hash & (header.hash_size - 1);
        let mut old_head = header
            .hash_entry(&MEMORY, bucket)
            .ok_or_else(|| "TMap.Add: hash layout mismatch, refusing to write".to_string())?;
        // An allocated-but-empty table may leave the inline head zeroed.  No
        // live slot can be its head, so use INDEX_NONE to avoid a self-cycle.
        if header.live_len() == 0 {
            old_head = -1;
        }

        // Convert both values before mutating the map so a bad Lua value cannot
        // leave a half-inserted element.
        let key_struct = struct_type_of(&mut reflection, &layout.key).unwrap_or(0);
        let key_ue = bvalue_to_ue_for_kind(
            &self.state,
            &mut reflection,
            &layout.key.kind,
            key_struct,
            layout.key.element_size.max(0) as usize,
            key,
        )?;
        let value_struct = struct_type_of(&mut reflection, &layout.value).unwrap_or(0);
        let value_ue = bvalue_to_ue_for_kind(
            &self.state,
            &mut reflection,
            &layout.value.kind,
            value_struct,
            layout.value.element_size.max(0) as usize,
            value,
        )?;

        let mut allocate = |bytes: usize| self.state.engine.malloc(bytes);
        let appended = append_slot(&MEMORY, resolved.address, size, &mut allocate, |address| {
            // Fill the new slot completely in the new buffer before the
            // header is published.
            write_property_value_with_layout(
                &MEMORY,
                self.state.engine,
                &self.state.layouts,
                address,
                &layout.key,
                &key_ue,
            )?;
            let value_address = address
                .checked_add(value_offset)
                .ok_or_else(|| "map value address overflows".to_string())?;
            write_property_value_with_layout(
                &MEMORY,
                self.state.engine,
                &self.state.layouts,
                value_address,
                &layout.value,
                &value_ue,
            )?;
            let hash_index_address = address
                .checked_add(set.hash_index_offset.max(0) as usize)
                .ok_or_else(|| "map HashIndex address overflows".to_string())?;
            write_i32(&MEMORY, hash_index_address, bucket as i32)?;
            let hash_next_address = address
                .checked_add(set.hash_next_id_offset.max(0) as usize)
                .ok_or_else(|| "map HashNextId address overflows".to_string())?;
            write_i32(&MEMORY, hash_next_address, old_head)?;
            Ok(())
        })?;
        // The slot and header are committed; link it into its bucket last.
        write_hash_entry(
            &MEMORY,
            resolved.address,
            &header,
            bucket,
            appended.index as i32,
        )?;
        Ok(())
    }

    fn map_remove(&self, reference: &ValueRef, key: &BValue) -> Result<bool, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy (re-entrant access)".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Map {
            return Err("Remove on a non-TMap".to_string());
        }
        let layout: MapPropertyLayout = reflection.map_property_layout(&resolved.property)?;
        let set = layout.layout.set_layout;
        let size = set.size.max(0) as usize;
        let header = read_header(&MEMORY, resolved.address)?;
        let slots = allocated_slots_with_header(&MEMORY, &header)?;
        let mut found: Option<u32> = None;
        for slot in slots {
            let address = slot_address(&header, size, slot)?;
            let existing = read_map_element(&self.state, &mut reflection, &MEMORY, address, &layout.key, 0)?;
            if keys_equal(&existing, key) {
                found = Some(slot);
                break;
            }
        }
        let Some(slot) = found else { return Ok(false); };
        let address = slot_address(&header, size, slot)?;
        let next_addr = address
            .checked_add(set.hash_next_id_offset.max(0) as usize)
            .ok_or_else(|| "hash-next address overflows".to_string())?;
        let index_addr = address
            .checked_add(set.hash_index_offset.max(0) as usize)
            .ok_or_else(|| "hash-index address overflows".to_string())?;
        let hash_next = read_u32(&MEMORY, next_addr).unwrap_or(0) as i32;
        let hash_index = read_u32(&MEMORY, index_addr).ok_or_else(|| "hash index is unreadable".to_string())? as i32;
        if hash_index >= 0 {
            let bucket = hash_index as u32;
            let head = header.hash_entry(&MEMORY, bucket).unwrap_or(-1) as i32;
            if head == slot as i32 {
                write_hash_entry(&MEMORY, resolved.address, &header, bucket, hash_next)?;
            } else {
                let mut current = head;
                for _ in 0..header.num.max(1) {
                    if current < 0 {
                        break;
                    }
                    let current_slot = current as u32;
                    if current_slot >= header.num {
                        break;
                    }
                    let current_address = slot_address(&header, size, current_slot)?;
                    let current_next_addr = current_address
                        .checked_add(set.hash_next_id_offset.max(0) as usize)
                        .ok_or_else(|| "hash-next address overflows".to_string())?;
                    let next = read_u32(&MEMORY, current_next_addr).unwrap_or(0) as i32;
                    if next == slot as i32 {
                        write_i32(&MEMORY, current_next_addr, hash_next)?;
                        break;
                    }
                    current = next;
                }
            }
        }
        clear_allocation_bit(&MEMORY, resolved.address, &header, slot)?;
        let first_free = header.first_free_index;
        write_i32(&MEMORY, address, first_free)?;
        write_i32(&MEMORY, resolved.address.saturating_add(0x30), slot as i32)?;
        let new_free = header.num_free_indices.max(0).checked_add(1).ok_or_else(|| "free count overflows".to_string())?;
        write_i32(&MEMORY, resolved.address.saturating_add(0x34), new_free)?;
        Ok(true)
    }

    fn set_len(&self, reference: &ValueRef) -> Result<u32, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Set {
            return Err("not a TSet".to_string());
        }
        Ok(read_header(&MEMORY, resolved.address)?.live_len())
    }

    fn set_entries(&self, reference: &ValueRef) -> Result<Vec<BValue>, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let resolved = resolve_ref(&self.state, &mut reflection, reference)?;
        if resolved.property.kind != PropertyKind::Set {
            return Err("not a TSet".to_string());
        }
        let layout = reflection.set_property_layout(&resolved.property)?;
        let header = read_header(&MEMORY, resolved.address)?;
        let slots = allocated_slots_with_header(&MEMORY, &header)?;
        let size = layout.layout.size.max(0) as usize;
        let struct_type = struct_type_of(&mut reflection, &layout.element).unwrap_or(0);
        let mut entries = Vec::with_capacity(slots.len());
        for slot in slots {
            let address = slot_address(&header, size, slot)?;
            // Sets are read-only in this milestone, so decode struct elements
            // instead of returning a marker that has no live reference.
            entries.push(read_value_at(
                &self.state,
                &mut reflection,
                &MEMORY,
                address,
                &layout.element.kind,
                layout.element.element_size.max(0) as usize,
                layout.element.bool_mask,
                struct_type,
                0,
            )?);
        }
        Ok(entries)
    }

    fn has_function(&self, object: Obj, name: &str) -> bool {
        let Ok(mut reflection) = self.state.reflection.try_borrow_mut() else {
            return false;
        };
        let Some(class) = reflection.class(ObjPtr::from_raw(object)) else {
            return false;
        };
        reflection.find_function(class, name).is_some()
    }

    fn is_static(&self, object: Obj, name: &str) -> bool {
        let Ok(mut reflection) = self.state.reflection.try_borrow_mut() else {
            return false;
        };
        let Some(class) = reflection.class(ObjPtr::from_raw(object)) else {
            return false;
        };
        reflection
            .find_function(class, name)
            .is_some_and(|function| function.flags & pndm_ue::FUNC_STATIC != 0)
    }

    fn failed_lookup(&self, kind: &str, object: Obj, name: &str) {
        if !self.state.debug {
            return;
        }
        let owner = self
            .full_name(object)
            .or_else(|| self.class_name(object))
            .unwrap_or_else(|| format!("{object:#x}"));
        crate::crash::write_debug_line(&format!(
            "[PandemoniumLoader] M6 debug: failed {kind} lookup {name:?} on {owner}"
        ));
    }

    /// Load an asset, blocking on the game thread.
    ///
    /// Already-loaded spellings are resolved first (the same package/object/
    /// generated-class forms as before).  If none exists, the engine's
    /// `KismetSystemLibrary:LoadAsset_Blocking(TSoftObjectPtr<UObject>)` runs
    /// through `ProcessEvent`; callers already guarantee the game thread.
    ///
    /// A `UPackage` match for the bare path is skipped before trying the
    /// `path.Leaf` spellings.  Do not call this from object-construction or
    /// PostLoad notifications.
    fn load_asset(&self, path: &str) -> Option<Obj> {
        let trimmed = path.trim_end_matches('/');
        if let Some(object) = self.find_object(trimmed) {
            if self.class_name(object).as_deref() != Some("Package") {
                return Some(object);
            }
        }
        // `LoadAsset("/Game/.../WB_X")` names the package, while UE stores the
        // asset itself as `/Game/.../WB_X.WB_X` and its generated class as
        // `...WB_X.WB_X_C`.  Try those spellings before loading.
        for candidate in asset_candidates(trimmed) {
            if let Some(object) = self.find_object(&candidate) {
                return Some(object);
            }
        }
        self.call_load_blocking("LoadAsset_Blocking", trimmed)
    }

    /// Load a class asset, blocking on the game thread.
    ///
    /// Tries generated-class spellings (`path.Leaf_C`, `path_C`, then the path
    /// itself) both as already-loaded objects and through
    /// `KismetSystemLibrary:LoadClassAsset_Blocking(TSoftClassPtr<UObject>)`.
    /// Only objects whose class is `Class` or a subclass are accepted.
    /// Game thread only: the blocking loader runs `ProcessEvent`.  Do not call
    /// this from object-construction or PostLoad notifications.
    fn load_class(&self, path: &str) -> Option<Obj> {
        let trimmed = path.trim_end_matches('/');
        for candidate in class_candidates(trimmed) {
            if let Some(object) = self.find_object(&candidate) {
                if self.is_a(object, "Class") {
                    return Some(object);
                }
            }
            if let Some(object) = self.call_load_blocking("LoadClassAsset_Blocking", &candidate) {
                if self.is_a(object, "Class") {
                    return Some(object);
                }
            }
        }
        None
    }

    fn find_referencers(&self, object: Obj, max: usize) -> Result<Vec<ReferenceHit>, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        if !object_is_live(&reflection, object) {
            return Err("FindReferencers: the object is not live".to_string());
        }
        Ok(reflection
            .find_referencers(ObjPtr::from_raw(object), max)
            .into_iter()
            .map(|hit| ReferenceHit {
                object: hit.object,
                property: hit.property,
            })
            .collect())
    }

    fn replace_references(
        &self,
        old: Obj,
        new: Obj,
        options: &ReferenceOptions,
    ) -> Result<ReferenceReport, String> {
        if old == 0 || new == 0 {
            return Err("ReplaceReferences: both objects must be valid".to_string());
        }
        if old == new {
            return Err("ReplaceReferences: the old and new objects are the same".to_string());
        }
        let ue_options = UeReferenceOptions {
            class_filter: options.class_filter.clone(),
            dry_run: options.dry_run,
            max: options.max,
            include_defaults: options.include_defaults,
            record: options.record,
        };
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        if !object_is_live(&reflection, old) {
            return Err("ReplaceReferences: the old object is not live".to_string());
        }
        if !object_is_live(&reflection, new) {
            return Err("ReplaceReferences: the new object is not live".to_string());
        }
        let report = reflection.replace_references(
            ObjPtr::from_raw(old),
            ObjPtr::from_raw(new),
            &ue_options,
            self.state.engine,
        )?;
        Ok(ReferenceReport {
            count: report.count,
            changes: report
                .changes
                .into_iter()
                .map(|change| ReferenceChange {
                    object: change.object,
                    property: change.property,
                    old: change.old,
                })
                .collect(),
            truncated: report.truncated,
        })
    }

    fn restore_references(&self, changes: &[ReferenceChange]) -> Result<usize, String> {
        let changes = changes
            .iter()
            .map(|change| UeReferenceChange {
                object: change.object,
                property: change.property.clone(),
                old: change.old,
                new: 0,
            })
            .collect::<Vec<_>>();
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        Ok(reflection.restore_references(&changes, self.state.engine))
    }

    fn import_texture(&self, path: &str) -> Result<Obj, String> {
        let filename = resolve_texture_path(path)?;
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let texture = import_texture(&mut reflection, self.state.engine, &filename)?;
        Ok(texture.raw())
    }

    fn refresh_localize_text_data(&self, object: Obj) -> Result<(), String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        refresh_localize_text_data(&mut reflection, self.state.engine, ObjPtr::from_raw(object))
    }

    fn dump_reflection(&self, out_dir: &str, filter: Option<&str>) -> Result<DumpSummary, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy (re-entrant access)".to_string())?;
        pndm_ue::dump::set_progress_sink(Some(|line| crate::crash::set_call_detail(line)));
        let written = pndm_ue::dump::write_dump(&mut reflection, Path::new(out_dir), filter);
        pndm_ue::dump::set_progress_sink(None);
        let written = written?;
        Ok(DumpSummary {
            packages: written.package_count,
            classes: written.class_count,
            structs: written.struct_count,
            enums: written.enum_count,
            files: written.files,
            usmap: Some(written.usmap),
        })
    }

    fn inspect_object(&self, object: Obj, depth: usize) -> Result<String, String> {
        if object == 0 {
            return Err("invalid object".to_string());
        }
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy (re-entrant access)".to_string())?;
        Ok(pndm_ue::dump::inspect_object(
            &mut reflection,
            ObjPtr::from_raw(object),
            depth,
        ))
    }

    fn object_functions(&self, object: Obj) -> Vec<String> {
        if object == 0 {
            return Vec::new();
        }
        let Ok(mut reflection) = self.state.reflection.try_borrow_mut() else {
            return Vec::new();
        };
        pndm_ue::dump::object_functions(&mut reflection, ObjPtr::from_raw(object))
    }

    fn call(&self, object: Obj, function: &str, args: &[BValue]) -> Result<CallResult, String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let class = reflection
            .class(ObjPtr::from_raw(object))
            .ok_or_else(|| format!("object {object:#x} has no class"))?;
        let function = reflection
            .find_function(class, function)
            .ok_or_else(|| format!("function {function:?} not found"))?;
        let layout: Arc<FunctionLayout> = {
            let cached = self
                .state
                .function_layouts
                .borrow()
                .get(&function.address)
                .filter(|layout| layout.parms_size == function.parms_size as usize)
                .cloned();
            match cached {
                Some(layout) => layout,
                None => {
                    let computed = Arc::new(
                        function_layout(
                            &self.state.layouts,
                            &MEMORY,
                            self.state.engine,
                            function.address,
                        )
                        .map_err(|error| error.to_string())?,
                    );
                    let mut cache = self.state.function_layouts.borrow_mut();
                    if cache.len() >= 4096 {
                        cache.clear();
                    }
                    cache.insert(function.address, Arc::clone(&computed));
                    computed
                }
            }
        };
        if self.state.debug {
            let owner = reflection
                .name(class)
                .unwrap_or_else(|| format!("{object:#x}"));
            let params = layout
                .params
                .iter()
                .filter(|param| param.flags & CPF_PARM != 0 && !param.is_return())
                .map(|param| {
                    format!(
                        "{}@0x{:x}:0x{:x}",
                        param.kind.class_name(),
                        param.offset,
                        param.size()
                    )
                })
                .collect::<Vec<_>>()
                .join(", ");
            let result = layout
                .return_index()
                .map(|index| {
                    let param = &layout.params[index];
                    format!(
                        "{}@0x{:x}:0x{:x}",
                        param.kind.class_name(),
                        param.offset,
                        param.size()
                    )
                })
                .unwrap_or_else(|| "none".to_string());
            crate::crash::write_debug_line(&format!(
                "[PandemoniumLoader] M6 call: {owner}:{} params=[{params}] return={result}",
                function.name
            ));
        }
        let params = layout
            .params
            .iter()
            .filter(|param| param.flags & CPF_PARM != 0 && !param.is_return())
            .collect::<Vec<_>>();
        let mut ue_args = Vec::with_capacity(args.len());
        let mut argument_index = 0usize;
        for param in &params {
            match args.get(argument_index) {
                Some(value) => {
                    let struct_type =
                        struct_type_of_param(&self.state.layouts, &MEMORY, param).unwrap_or(0);
                    ue_args.push(bvalue_to_ue_for_kind(
                        &self.state,
                        &mut reflection,
                        &param.kind,
                        struct_type,
                        param.size(),
                        value,
                    )?);
                    argument_index += 1;
                }
                None if param.is_out() => {}
                None => {
                    return Err(format!(
                        "missing argument #{} ({:?})",
                        argument_index, param.name
                    ))
                }
            }
        }
        if argument_index < args.len() {
            return Err(format!(
                "too many arguments: {} supplied, {} expected",
                args.len(),
                argument_index
            ));
        }
        // `call_function` runs `ProcessEvent`, and Lua hooks / object-creation
        // notifications may re-enter reflection while it is running.  Release
        // the borrow after every layout/argument read above.
        drop(reflection);
        pndm_lua::set_wait_reason(&format!("ProcessEvent {}", function.name));
        let values = call_function_with_layout(
            &self.state.layouts,
            &MEMORY,
            self.state.engine,
            object,
            function.address,
            &layout,
            &ue_args,
        );
        pndm_lua::clear_wait_reason();
        let values = values.map_err(|error| error.to_string())?;

        // Result decoding re-borrows lazily (nested structs) as needed.
        let mut result = CallResult::default();
        if let Some(index) = layout.return_index() {
            if let Some(value) = values.return_value.clone() {
                let param = &layout.params[index];
                let struct_type =
                    struct_type_of_param(&self.state.layouts, &MEMORY, param).unwrap_or(0);
                result.return_value = Some(ue_value_to_bvalue(&self.state, value, struct_type));
            }
        }
        let mut out_index = 0usize;
        for param in layout
            .params
            .iter()
            .filter(|param| param.flags & CPF_PARM != 0 && !param.is_return() && param.is_out())
        {
            if let Some(value) = values.out_params.get(out_index) {
                let struct_type =
                    struct_type_of_param(&self.state.layouts, &MEMORY, param).unwrap_or(0);
                result
                    .out_params
                    .push(ue_value_to_bvalue(&self.state, value.clone(), struct_type));
            }
            out_index += 1;
        }
        Ok(result)
    }

    fn debug_enabled(&self) -> bool {
        self.state.debug
    }

    fn spawn_object_available(&self) -> bool {
        self.state.spawn_object.is_some()
    }

    /// Primary construction path: call the reflected, BlueprintCallable
    /// `UGameplayStatics::SpawnObject(TSubclassOf<UObject>, UObject*)` through
    /// `ProcessEvent` on the GameplayStatics CDO.
    fn construct_via_spawn(&self, class: Obj, outer: Option<Obj>) -> Result<Obj, String> {
        let library = self.state.spawn_object.ok_or_else(|| {
            "UGameplayStatics::SpawnObject was unavailable at startup".to_string()
        })?;
        let library = library
            .resolve(
                self.state
                    .reflection
                    .try_borrow()
                    .map_err(|_| "reflection busy")?
                    .array(),
            )
            .ok_or("stale UObject: GameplayStatics")?
            .raw();
        let result = self.call(
            library,
            "SpawnObject",
            &[BValue::Object(class), BValue::Object(outer.unwrap_or(0))],
        )?;
        match result.return_value {
            Some(BValue::Object(address)) if address != 0 => Ok(address),
            Some(BValue::Object(_)) => Err("SpawnObject returned a null object".to_string()),
            _ => Err("SpawnObject returned no object".to_string()),
        }
    }

    fn construct_name_ignored(&self, name: &str) {
        crate::crash::write_line(&format!(
            "[PandemoniumLoader] M6: StaticConstructObject name {name:?} ignored (UGameplayStatics::SpawnObject creates unnamed objects)"
        ));
    }

    /// Fallback only: the raw `StaticConstructObject_Internal` entry point.
    ///
    /// The Lua layer reaches this only when [`Backend::spawn_object_available`]
    /// is false, i.e. the reflected `SpawnObject` was not present at startup.
    /// The call itself uses the relay trampoline, so it never re-enters our
    /// detour/notification dispatcher.
    fn construct(
        &self,
        class: Obj,
        outer: Option<Obj>,
        name: Option<&str>,
        template: Option<Obj>,
    ) -> Result<Obj, String> {
        self.construct_fallback(class, outer, name, None, template, false, false)
    }

    fn construct_fallback(
        &self,
        class: Obj,
        outer: Option<Obj>,
        name: Option<&str>,
        flags: Option<i64>,
        template: Option<Obj>,
        copy_transients: bool,
        assume_template_is_archetype: bool,
    ) -> Result<Obj, String> {
        let name = match name {
            Some(name) => Some(
                self.state
                    .engine
                    .find_name(name)
                    .ok_or_else(|| format!("FName constructor failed for {name:?}"))?,
            ),
            None => None,
        };
        m4::construct_object(
            class,
            outer,
            name,
            flags,
            template,
            copy_transients,
            assume_template_is_archetype,
        )
    }
}

// ---------------------------------------------------------------------------
// Hook parameters
// ---------------------------------------------------------------------------

struct HookAdapter<'a> {
    state: Rc<LiveState>,
    context: &'a HookCtx<'a>,
    /// `true` when this adapter belongs to a pre callback.
    pre: bool,
}

impl HookParamAccess for HookAdapter<'_> {
    fn object(&self) -> Obj {
        self.context.object()
    }

    fn params(&self) -> Vec<(ParamInfo, BValue)> {
        self.context
            .params()
            .iter()
            .filter(|param| !param.is_return())
            .filter_map(|param| {
                let value = self.context.read_param(
                    self.context
                        .params()
                        .iter()
                        .position(|candidate| std::ptr::eq(candidate, param))?,
                )?;
                let struct_type =
                    struct_type_of_param(&self.state.layouts, &MEMORY, param).unwrap_or(0);
                Some((
                    ParamInfo {
                        name: param.name.clone(),
                        class_name: param.kind.class_name().to_string(),
                        writable: true,
                    },
                    ue_value_to_bvalue(&self.state, value, struct_type),
                ))
            })
            .collect()
    }

    fn write_param(&self, index: usize, value: &BValue) -> Result<(), String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let params = self.context.params();
        let actual = params
            .iter()
            .enumerate()
            .filter(|(_, param)| !param.is_return())
            .nth(index)
            .map(|(actual, _)| actual)
            .ok_or_else(|| format!("no hook parameter #{index}"))?;
        let param = &params[actual];
        let struct_type = struct_type_of_param(&self.state.layouts, &MEMORY, param).unwrap_or(0);
        let ue = bvalue_to_ue_for_kind(
            &self.state,
            &mut reflection,
            &param.kind,
            struct_type,
            param.size(),
            value,
        )?;
        self.context
            .write_param(actual, &ue)
            .map_err(|error| error.to_string())
    }

    fn skip_original(&self) {
        self.context.request_skip_original();
    }

    fn return_value(&self) -> Option<BValue> {
        let index = self.context.return_index()?;
        let value = self.context.read_param(index)?;
        let param = self.context.params().get(index)?;
        let struct_type = struct_type_of_param(&self.state.layouts, &MEMORY, param).unwrap_or(0);
        Some(ue_value_to_bvalue(&self.state, value, struct_type))
    }

    fn write_return(&self, value: &BValue) -> Result<(), String> {
        let index = self
            .context
            .return_index()
            .ok_or_else(|| "the function has no return value".to_string())?;
        let param = self
            .context
            .params()
            .get(index)
            .cloned()
            .ok_or_else(|| "the return parameter is unavailable".to_string())?;
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let struct_type = struct_type_of_param(&self.state.layouts, &MEMORY, &param).unwrap_or(0);
        let ue = bvalue_to_ue_for_kind(
            &self.state,
            &mut reflection,
            &param.kind,
            struct_type,
            param.size(),
            value,
        )?;
        drop(reflection);
        self.context
            .write_param(index, &ue)
            .map_err(|error| error.to_string())
    }

    fn is_pre(&self) -> bool {
        self.pre
    }
}

// ---------------------------------------------------------------------------
// Services
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Object notifications
// ---------------------------------------------------------------------------

/// Resolve a `NotifyOnNewObject` target the way the scripts spell it.
///
/// Exact engine class paths (`/Script/UMG.UserWidget`) and generated Blueprint
/// class paths (`/Game/.../WB_Title.WB_Title_C`) are tried first.  If the class
/// has not been loaded under that exact path yet, fall back to the final
/// component and strip `_C` suffixes (`WB_Title_C_C` -> `WB_Title_C`).  Dispatch
/// still uses the `UStruct::SuperStruct` chain, so registering on `UserWidget`
/// also sees every widget Blueprint instance.
fn resolve_notify_class(
    reflection: &mut Reflection<'_, ProcessMemory, EngineNameSourceHolder>,
    class_path: &str,
) -> Option<ObjPtr> {
    if let Some(class) = reflection.find_object_by_path(class_path) {
        return Some(class);
    }
    let leaf = class_path
        .rsplit(|c| c == '.' || c == '/')
        .next()
        .filter(|name| !name.is_empty())?;
    let mut name = leaf;
    loop {
        if let Some(class) = reflection.find_class_by_name(name) {
            return Some(class);
        }
        match name.strip_suffix("_C") {
            Some(stripped) if !stripped.is_empty() => name = stripped,
            _ => return None,
        }
    }
}

// ---------------------------------------------------------------------------
// Pending hooks / notifications (class not loaded yet)
// ---------------------------------------------------------------------------

/// Ids handed to Lua for a pending registration.  They live far above the
/// sequential ids the engine registries hand out, so the two never collide.
const PENDING_ID_BASE: u64 = 1 << 48;
/// How often pending registrations are retried (game-thread timer).
const PENDING_POLL_MS: u64 = 250;

struct PendingHook {
    id: u64,
    path: String,
    pre: Vec<pndm_ue::HookCallback>,
    post: Vec<pndm_ue::HookCallback>,
}

struct PendingNotify {
    id: u64,
    class_path: String,
    callback: pndm_ue::NotifyCallback,
}

#[derive(Default)]
struct PendingState {
    next_id: u64,
    hooks: Vec<PendingHook>,
    notifies: Vec<PendingNotify>,
    /// Pending id -> real registry id, once installed.
    hook_alias: HashMap<u64, u64>,
    notify_alias: HashMap<u64, u64>,
    polling: bool,
    announced: bool,
}

thread_local! {
    static PENDING: RefCell<PendingState> = RefCell::new(PendingState::default());
}

/// True for the "class not loaded" failure of `m4::hook` (as opposed to a
/// missing function on a class that exists).
fn is_class_missing(error: &str) -> bool {
    error.starts_with("class ") && error.ends_with(" not found")
}

fn pending_fresh_id(state: &mut PendingState) -> u64 {
    state.next_id += 1;
    PENDING_ID_BASE + state.next_id
}

fn pending_add_hook(
    path: &str,
    pre: Vec<pndm_ue::HookCallback>,
    post: Vec<pndm_ue::HookCallback>,
) -> u64 {
    let (id, start) = PENDING.with(|cell| {
        let mut state = cell.borrow_mut();
        let id = pending_fresh_id(&mut state);
        state.hooks.push(PendingHook {
            id,
            path: path.to_string(),
            pre,
            post,
        });
        if !state.announced {
            state.announced = true;
            crate::crash::write_line(
                "[PandemoniumLoader] M6: hooks/notifications on classes that are not loaded yet stay pending and install when the class appears",
            );
        }
        (id, !std::mem::replace(&mut state.polling, true))
    });
    if start {
        pndm_hook::loop_async(PENDING_POLL_MS, poll_pending);
    }
    id
}

fn pending_add_notify(class_path: &str, callback: pndm_ue::NotifyCallback) -> u64 {
    let (id, start) = PENDING.with(|cell| {
        let mut state = cell.borrow_mut();
        let id = pending_fresh_id(&mut state);
        state.notifies.push(PendingNotify {
            id,
            class_path: class_path.to_string(),
            callback,
        });
        (id, !std::mem::replace(&mut state.polling, true))
    });
    if start {
        pndm_hook::loop_async(PENDING_POLL_MS, poll_pending);
    }
    id
}

/// `Some(result)` when `id` belongs to the pending machinery (still pending or
/// already installed from pending), `None` for an ordinary registration.
fn pending_remove_hook(id: u64) -> Option<bool> {
    if id < PENDING_ID_BASE {
        return None;
    }
    let real = PENDING.with(|cell| {
        let mut state = cell.borrow_mut();
        let before = state.hooks.len();
        state.hooks.retain(|hook| hook.id != id);
        if state.hooks.len() != before {
            return Err(true);
        }
        Ok(state.hook_alias.remove(&id))
    });
    match real {
        Err(done) => Some(done),
        Ok(Some(real)) => Some(m4::unregister_process_event(pndm_ue::HookId(real))),
        Ok(None) => Some(false),
    }
}

fn pending_remove_notify(id: u64) -> Option<bool> {
    if id < PENDING_ID_BASE {
        return None;
    }
    let real = PENDING.with(|cell| {
        let mut state = cell.borrow_mut();
        let before = state.notifies.len();
        state.notifies.retain(|notify| notify.id != id);
        if state.notifies.len() != before {
            return Err(true);
        }
        Ok(state.notify_alias.remove(&id))
    });
    match real {
        Err(done) => Some(done),
        Ok(Some(real)) => Some(m4::unregister_notification(pndm_ue::NotifyId(real))),
        Ok(None) => Some(false),
    }
}

fn register_lua_notify(
    class: ObjPtr,
    callback: pndm_ue::NotifyCallback,
) -> Result<pndm_ue::NotifyId, String> {
    let array = m4::object_array().ok_or("UObject array unavailable")?;
    let identity = pndm_ue::StrictObjectRef::capture(&array, class)
        .ok_or("invalid notification class UObject")?;
    Ok(m4::notify_on_new_object(
        class.raw(),
        false,
        Arc::new(move |object| {
            if identity.resolve(&array).is_some() {
                callback(object);
            } else {
                crate::crash::write_line("M6: stale notification class UObject");
            }
        }),
    ))
}

/// Retry every pending registration.  Returns `false` (stop the timer) once
/// nothing is pending.  A retry is a hash probe against the incremental class /
/// path indexes plus a negative cache, so an idle poll costs microseconds.
fn poll_pending() -> bool {
    let (hooks, notifies) = PENDING.with(|cell| {
        let mut state = cell.borrow_mut();
        (
            std::mem::take(&mut state.hooks),
            std::mem::take(&mut state.notifies),
        )
    });
    if hooks.is_empty() && notifies.is_empty() {
        return PENDING.with(|cell| {
            let mut state = cell.borrow_mut();
            // Registrations made while the lists were taken out must not stop
            // the timer.
            let keep = !state.hooks.is_empty() || !state.notifies.is_empty();
            if !keep {
                state.polling = false;
            }
            keep
        });
    }
    let Some(live_state) = live() else {
        return restore_pending(hooks, notifies);
    };
    let Ok(mut reflection) = live_state.reflection.try_borrow_mut() else {
        return restore_pending(hooks, notifies);
    };
    let mut keep_hooks = Vec::new();
    for hook in hooks {
        match m4::hook(&mut reflection, &hook.path, hook.pre.clone(), hook.post.clone()) {
            Ok(real) => {
                crate::crash::write_line(&format!(
                    "[PandemoniumLoader] M6: pending hook installed: {}",
                    hook.path
                ));
                PENDING.with(|cell| cell.borrow_mut().hook_alias.insert(hook.id, real.0));
            }
            Err(error) if is_class_missing(&error) => keep_hooks.push(hook),
            Err(error) => crate::crash::write_line(&format!(
                "[PandemoniumLoader] M6: pending hook dropped: {}: {error}",
                hook.path
            )),
        }
    }
    let mut keep_notifies = Vec::new();
    for notify in notifies {
        match resolve_notify_class(&mut reflection, &notify.class_path) {
            Some(class) => {
                let Ok(real) = register_lua_notify(class, notify.callback.clone()) else {
                    crate::crash::write_line("M6: invalid pending notification class");
                    continue;
                };
                crate::crash::write_line(&format!(
                    "[PandemoniumLoader] M6: pending notification installed: {}",
                    notify.class_path
                ));
                PENDING.with(|cell| cell.borrow_mut().notify_alias.insert(notify.id, real.0));
            }
            None => keep_notifies.push(notify),
        }
    }
    drop(reflection);
    restore_pending(keep_hooks, keep_notifies)
}

/// Put still-pending registrations back (ahead of any added meanwhile).
fn restore_pending(hooks: Vec<PendingHook>, notifies: Vec<PendingNotify>) -> bool {
    PENDING.with(|cell| {
        let mut state = cell.borrow_mut();
        let added_hooks = std::mem::take(&mut state.hooks);
        let added_notifies = std::mem::take(&mut state.notifies);
        state.hooks = hooks;
        state.hooks.extend(added_hooks);
        state.notifies = notifies;
        state.notifies.extend(added_notifies);
        let keep = !state.hooks.is_empty() || !state.notifies.is_empty();
        if !keep {
            state.polling = false;
        }
        keep
    })
}

impl Services for LiveServices {
    fn execute_in_game_thread(&self, callback: u64) {
        pndm_hook::execute_in_game_thread(move || {
            pndm_lua::dispatch_job(callback);
        });
    }

    fn execute_with_delay(&self, ms: u64, callback: u64) {
        pndm_hook::execute_with_delay(ms, move || {
            pndm_lua::dispatch_delay(callback);
        });
    }

    fn loop_async(&self, ms: u64, callback: u64) {
        pndm_hook::loop_async(ms, move || pndm_lua::dispatch_loop(callback));
    }

    fn register_hook(
        &self,
        path: &str,
        pre: Option<u64>,
        post: Option<u64>,
    ) -> Result<(u64, u64), String> {
        let mut reflection = self
            .state
            .reflection
            .try_borrow_mut()
            .map_err(|_| "reflection is busy".to_string())?;
        let mut pre_callbacks: Vec<pndm_ue::HookCallback> = Vec::new();
        let mut post_callbacks: Vec<pndm_ue::HookCallback> = Vec::new();
        if let Some(callback) = pre {
            pre_callbacks.push(Arc::new(move |context: &HookCtx<'_>| {
                // A pre-hook may change arguments and skip the original, so it
                // cannot be safely replayed later.  Skip it off-thread.
                if !crate::crash::on_game_thread() {
                    log_off_thread_hook();
                    return;
                }
                let Some(state) = live() else {
                    return;
                };
                let adapter = HookAdapter {
                    state,
                    context,
                    pre: true,
                };
                if let Err(error) = pndm_lua::dispatch_hook(callback, &adapter) {
                    crate::crash::write_line(&format!(
                        "[PandemoniumLoader] M6 hook {callback} failed: {error}"
                    ));
                }
            }));
        }
        if let Some(callback) = post {
            post_callbacks.push(Arc::new(move |context: &HookCtx<'_>| {
                if crate::crash::on_game_thread() {
                    let Some(state) = live() else {
                        return;
                    };
                    let adapter = HookAdapter {
                        state,
                        context,
                        pre: false,
                    };
                    if let Err(error) = pndm_lua::dispatch_hook(callback, &adapter) {
                        crate::crash::write_line(&format!(
                            "[PandemoniumLoader] M6 hook {callback} failed: {error}"
                        ));
                    }
                    return;
                }
                // Post-callbacks only observe; replay them on the game thread
                // with a snapshot of the parameter block.
                log_off_thread_hook();
                let snapshot = match HookSnapshot::from_context(context) {
                    Ok(snapshot) => snapshot,
                    Err(error) => {
                        crate::crash::write_line(&format!(
                            "M6 hook {callback} snapshot failed: {error}"
                        ));
                        return;
                    }
                };
                pndm_hook::submit(move || run_snapshot_hook(callback, snapshot));
            }));
        }
        let pending_pre = pre_callbacks.clone();
        let pending_post = post_callbacks.clone();
        let id = match m4::hook(&mut reflection, path, pre_callbacks, post_callbacks) {
            Ok(id) => id.0,
            Err(error) if is_class_missing(&error) => {
                drop(reflection);
                let id = pending_add_hook(path, pending_pre, pending_post);
                return Ok((
                    if pre.is_some() { id } else { 0 },
                    if post.is_some() { id } else { 0 },
                ));
            }
            Err(error) => return Err(error),
        };
        self.hooks.borrow_mut().insert(id, pndm_ue::HookId(id));
        Ok((
            if pre.is_some() { id } else { 0 },
            if post.is_some() { id } else { 0 },
        ))
    }

    fn unregister_hook(&self, id: u64) -> bool {
        if let Some(handled) = pending_remove_hook(id) {
            return handled;
        }
        let removed = self.hooks.borrow_mut().remove(&id);
        removed.is_some_and(|id| m4::unregister_process_event(id))
    }

    fn register_notify(&self, class_path: &str, callback: u64) -> Result<u64, String> {
        let notify: pndm_ue::NotifyCallback = Arc::new(move |object| {
            pndm_lua::dispatch_notify(callback, object);
        });
        let class = {
            let mut reflection = self
                .state
                .reflection
                .try_borrow_mut()
                .map_err(|_| "reflection is busy".to_string())?;
            resolve_notify_class(&mut reflection, class_path)
        };
        let Some(class) = class else {
            // Not loaded yet: keep the subscription pending and install it as
            // soon as the class appears.
            return Ok(pending_add_notify(class_path, notify));
        };
        let id = register_lua_notify(class, notify)?;
        Ok(id.0)
    }

    fn unregister_notify(&self, id: u64) -> bool {
        if let Some(handled) = pending_remove_notify(id) {
            return handled;
        }
        m4::unregister_notification(pndm_ue::NotifyId(id))
    }

    fn register_key(&self, key: &str, modifiers: &[String], callback: u64) -> Result<u64, String> {
        let names = modifiers.iter().map(String::as_str).collect::<Vec<_>>();
        let stored = modifiers.to_vec();
        let modifiers = pndm_hook::Modifiers::from_names(&names)?;
        let key = key.to_string();
        let callback: pndm_hook::KeyCallback = Arc::new(move || {
            pndm_lua::dispatch_key(callback);
        });
        let id = pndm_hook::register_key_bind(&key, modifiers, callback)?;
        self.keys.borrow_mut().insert(id, (key, stored));
        Ok(id)
    }

    fn unregister_key(&self, id: u64) -> bool {
        let tracked = self.keys.borrow_mut().remove(&id).is_some();
        // Always ask the platform registry: a bind whose tracking entry was
        // lost must still be removed from dispatch.
        let removed = pndm_hook::unregister_key_bind(id);
        tracked || removed
    }

    fn is_key_registered(&self, key: &str, modifiers: &[String]) -> bool {
        self.keys.borrow().values().any(|(candidate, names)| {
            candidate == key
                && names.len() == modifiers.len()
                && modifiers.iter().all(|modifier| names.contains(modifier))
        })
    }

    fn audio(&self) -> Option<Arc<dyn pndm_lua::audio::Audio>> {
        Some(self.audio.clone())
    }

    fn net(&self) -> Option<Arc<dyn pndm_lua::net::Net>> {
        Some(self.net.clone())
    }

    fn bridge(&self) -> Option<Arc<dyn pndm_lua::bridge::Bridge>> {
        Some(self.bridge.clone())
    }

    fn install_update(&self) -> Result<(), String> {
        pndm_update::stage_now(&self.update_paths, pndm_common::loader_version(), None)
    }
}

// ---------------------------------------------------------------------------
// Boot-success marker
// ---------------------------------------------------------------------------

const BOOT_MARKER_FALLBACK: Duration = Duration::from_secs(60);
/// How often the boot marker re-checks for the title screen.  The check itself
/// is cheap now that class lookups use an incremental index, but it must not
/// run on every engine tick: one job per second is enough for a boot marker.
const BOOT_MARKER_POLL: Duration = Duration::from_secs(1);

/// Schedule the one-shot shim boot-success marker.
///
/// The marker is written when the Lua host is ready and the first
/// `WB_Title_C` instance exists, or after 60 s of stable game-thread ticks
/// (whichever comes first).  A missing Lua host therefore cannot make every
/// update roll back forever.
fn schedule_boot_marker(paths: LoaderPaths) {
    let started = Instant::now();
    pndm_hook::submit(move || step_boot_marker(paths, started));
}

fn step_boot_marker(paths: LoaderPaths, started: Instant) {
    let title = live()
        .and_then(|state| {
            let mut reflection = state.reflection.try_borrow_mut().ok()?;
            let found = reflection
                .find_all_of("WB_Title_C")
                .into_iter()
                .any(|object| {
                    !reflection.is_template_object(object)
                        && !reflection
                            .name(object)
                            .is_some_and(|name| name.starts_with("Default__"))
                });
            Some(found)
        })
        .unwrap_or(false);
    let ready = LUA_READY.load(Ordering::Acquire);
    if (ready && title) || started.elapsed() >= BOOT_MARKER_FALLBACK {
        match pndm_update::mark_boot_ok(&paths) {
            Ok(()) => {
                crate::crash::write_line("[PandemoniumLoader] update: boot-success marker written")
            }
            Err(error) => crate::crash::write_line(&format!(
                "[PandemoniumLoader] update: cannot write boot-success marker: {error}"
            )),
        }
        return;
    }
    // Back off: the title screen appears on human timescales, so polling once
    // per second is indistinguishable from event-driven while keeping the
    // boot-time tick cost flat.
    pndm_hook::execute_with_delay(BOOT_MARKER_POLL.as_millis() as u64, move || {
        step_boot_marker(paths, started)
    });
}

/// Keep only self-contained parameter bytes. A shallow copy of a container
/// or opaque struct could dereference freed storage on the game thread.
struct HookSnapshot {
    object: pndm_ue::StrictObjectRef,
    function: pndm_ue::StrictObjectRef,
    objects: Vec<(usize, pndm_ue::StrictObjectRef)>,
    parms: Vec<u8>,
    layout: Option<pndm_ue::FunctionLayout>,
}

impl HookSnapshot {
    fn from_context(context: &HookCtx<'_>) -> Result<Self, String> {
        let array = m4::object_array().ok_or("UObject array unavailable")?;
        let capture = |address| {
            pndm_ue::StrictObjectRef::capture(&array, ObjPtr::from_raw(address))
                .ok_or_else(|| format!("invalid hook UObject {address:#x}"))
        };
        let mut layout = context.function_layout();
        let bytes = context.parms_bytes().unwrap_or_default();
        let mut parms = vec![0; bytes.len()];
        let mut objects = Vec::new();
        for param in layout.iter_mut().flat_map(|l| &mut l.params) {
            use PropertyKind::*;
            param.struct_type = 0;
            param.inner = 0;
            let range = param.offset..param.offset.saturating_add(param.size());
            let data = bytes.get(range.clone()).ok_or("truncated hook parameter")?;
            match param.kind {
                Object | Class if data.len() == 8 => {
                    let ptr =
                        usize::from_le_bytes(data.try_into().map_err(|_| "invalid object size")?);
                    if ptr != 0 {
                        objects.push((param.offset, capture(ptr)?));
                    }
                }
                Bool | Int8 | Int16 | Int32 | Int64 | UInt16 | UInt32 | UInt64 | Float | Double
                | Byte | Enum | Name => parms[range].copy_from_slice(data),
                _ => {
                    return Err(format!(
                        "cannot safely defer {} parameter {:?}",
                        param.kind, param.name
                    ))
                }
            }
        }
        Ok(Self {
            object: capture(context.object())?,
            function: capture(context.function())?,
            objects,
            parms,
            layout,
        })
    }
}

fn run_snapshot_hook(callback: u64, snapshot: HookSnapshot) {
    if let Err(error) = dispatch_snapshot(callback, snapshot) {
        crate::crash::write_line(&format!("M6 hook {callback} failed: {error}"));
    }
}

fn dispatch_snapshot(callback: u64, snapshot: HookSnapshot) -> Result<(), String> {
    let state = live().ok_or("Lua host unavailable")?;
    let array = m4::object_array().ok_or("UObject array unavailable")?;
    let resolve = |id: pndm_ue::StrictObjectRef| {
        id.resolve(&array)
            .map(ObjPtr::raw)
            .ok_or_else(|| format!("stale hook UObject {id:?}"))
    };
    let mut parms = snapshot.parms;
    for (offset, identity) in snapshot.objects {
        parms[offset..offset + 8].copy_from_slice(&resolve(identity)?.to_le_bytes());
    }
    let parm_ptr = if parms.is_empty() {
        core::ptr::null_mut()
    } else {
        parms.as_mut_ptr()
    };
    let context = HookCtx::new(
        &state.layouts,
        &MEMORY,
        state.engine,
        resolve(snapshot.object)?,
        resolve(snapshot.function)?,
        parm_ptr,
        parms.len(),
        snapshot.layout,
    );
    let adapter = HookAdapter {
        state: state.clone(),
        context: &context,
        pre: false,
    };
    pndm_lua::dispatch_hook(callback, &adapter)
}

fn log_off_thread_hook() {
    if !OFF_THREAD_HOOK_LOGGED.swap(true, Ordering::AcqRel) {
        crate::crash::write_line(
            "[PandemoniumLoader] M6: hook fired on a non-game thread; pre-callbacks are skipped and post-callbacks are marshalled to the game thread",
        );
    }
}

// ---------------------------------------------------------------------------
// Startup
// ---------------------------------------------------------------------------

fn make_logger() -> Arc<dyn Logger> {
    Arc::new(FnLogger(|line: &str| {
        let text = format!("[PandemoniumLoader] {line}");
        // The per-call trace only exists while the `debug` switch does; keep
        // it buffered so tracing does not add a disk flush to every call.
        if line.starts_with("M6 call:") || line.starts_with("M6 debug:") {
            crate::crash::write_debug_line(&text);
        } else {
            crate::crash::write_line(&text);
        }
    }))
}

/// Per-tick index budget.  Building the class/instance/path indexes from boot
/// keeps every later lookup a hash probe without ever adding a visible tick.
const INDEX_TICK_BUDGET: Duration = Duration::from_micros(1_500);

/// When the reflection index is already caught up with `GUObjectArray`, run the
/// rotating reconciliation sweep every N ticks instead of every single frame so
/// idle title/gameplay ticks stay near zero overhead.
const IDLE_SWEEP_INTERVAL_TICKS: u32 = 6;

thread_local! {
    static IDLE_SWEEP_COOLDOWN: Cell<u32> = const { Cell::new(0) };
}

/// Tick observer start: begin one shared bridge work-budget epoch before
/// queued jobs, timers, deferred callbacks, `pump_net()` and `pump_bridge()`.
extern "system" fn begin_tick_lua() {
    pndm_lua::begin_tick();
}

/// Tick observer: advance the incremental reflection indexes and run Lua
/// callbacks that were deferred until after the active Lua entry.
extern "system" fn drain_deferred_lua() {
    if let Some(state) = live() {
        let should_advance = IDLE_SWEEP_COOLDOWN.with(|cooldown| {
            let left = cooldown.get();
            if left == 0 {
                true
            } else {
                cooldown.set(left - 1);
                false
            }
        });
        if should_advance {
            if let Ok(mut reflection) = state.reflection.try_borrow_mut() {
                let complete = reflection.advance_indexes(INDEX_TICK_BUDGET);
                if complete {
                    IDLE_SWEEP_COOLDOWN.with(|cooldown| {
                        cooldown.set(IDLE_SWEEP_INTERVAL_TICKS - 1);
                    });
                }
            }
        }
    }
    pndm_lua::drain_deferred();
    pndm_lua::pump_net();
    pndm_lua::pump_bridge();
}

/// Start the native host for `discovery` on the game thread and wait for the
/// initial `main.lua` to finish.
fn start(
    services: Arc<LiveServices>,
    paths: &LoaderPaths,
    discovery: &pndm_lua::DiscoverResult,
    preloaded_sources: Option<std::thread::JoinHandle<(pndm_lua::startup::Sources, Duration)>>,
    log: &mut Log,
) -> Result<(), String> {
    let backend = Box::new(LiveBackend {
        state: services.state.clone(),
    });
    let services_state = services.state.clone();
    let services_trait: Arc<dyn Services> = services;
    let logger = make_logger();
    let join_started = Instant::now();
    let sources = match preloaded_sources.and_then(|handle| handle.join().ok()) {
        Some((sources, bg_elapsed)) => {
            log.log(&format!(
                "M6: preloaded {} shared modules (bg {:.1} ms, wait {:.1} ms)",
                sources.count(),
                bg_elapsed.as_secs_f64() * 1000.0,
                join_started.elapsed().as_secs_f64() * 1000.0
            ));
            sources
        }
        None => {
            let sources = pndm_lua::startup::Sources::read(&paths.scripts_dir());
            log.log(&format!(
                "M6: worker read {} shared modules in {:.1} ms",
                sources.count(),
                join_started.elapsed().as_secs_f64() * 1000.0
            ));
            sources
        }
    };
    let discovery = discovery.clone();
    let paths = paths.clone();
    let (tx, rx) = std::sync::mpsc::channel();
    let payload = SendBox((backend, services_trait, services_state, logger, paths, discovery, sources));
    pndm_hook::execute_in_game_thread(move || launch(payload, tx));
    match rx.recv_timeout(Duration::from_secs(30)) {
        Ok(result) => {
            match &result {
                Ok(()) => log.log("M6: native Lua host started"),
                Err(error) => log.log(&format!("M6: native Lua start failed: {error}")),
            }
            result
        }
        Err(error) => {
            let message = format!("M6: game-thread Lua start did not run: {error}");
            log.log(&message);
            Err(message)
        }
    }
}

/// Runs on the game thread.  Kept as a separate function so the closure only
/// captures the `SendBox` as a whole (disjoint closure capture would otherwise
/// look through it and reject the non-`Send` fields).
fn launch(
    payload: SendBox<(
        Box<LiveBackend>,
        Arc<dyn Services>,
        Rc<LiveState>,
        Arc<dyn Logger>,
        LoaderPaths,
        pndm_lua::DiscoverResult,
        pndm_lua::startup::Sources,
    )>,
    tx: std::sync::mpsc::Sender<Result<(), String>>,
) {
    let SendBox((backend, services, state, logger, paths, discovery, sources)) = payload;
    LIVE.with(|slot| {
        *slot.borrow_mut() = Some(state);
    });
    let result = pndm_lua::start_prepared(backend, services, logger, &paths, &discovery, sources);
    if result.is_ok() {
        LUA_READY.store(true, Ordering::Release);
    }
    let _ = tx.send(result);
}

/// Build the shared state and start the host unless the kill switch is set.
pub fn run(
    runtime: m4::Runtime,
    paths: &LoaderPaths,
    win64: &Path,
    preloaded_sources: Option<std::thread::JoinHandle<(pndm_lua::startup::Sources, Duration)>>,
    log: &mut Log,
) {
    // Write the update shim's boot-success marker once the game is clearly
    // up.  This runs even if the Lua host is disabled or its script is
    // missing, so a valid update is never rolled back forever.
    schedule_boot_marker(paths.clone());

    // A leftover proxy from a different script loader can load its own hooks
    // into the same process.  Name the file so users can find it, but do not
    // suggest a product: the loader works either way, it may just conflict.
    if win64.join("dwmapi.dll").exists() {
        log.log("another script loader (dwmapi.dll) is installed; it may conflict");
    }
    if paths.switch("no-lua").exists() {
        log.log("M6: native Lua disabled (loader/no-lua exists)");
        return;
    }
    let discovery = pndm_lua::discover(paths.loader_dir());
    match &discovery {
        pndm_lua::DiscoverResult::ScriptMissing(path) => {
            log.log(&format!(
                "M6: native Lua script missing: {}",
                path.display()
            ));
            return;
        }
        pndm_lua::DiscoverResult::Enabled(_) => {}
    }
    let mut reflection = runtime.reflection;
    let spawn_object = probe_spawn_object(&mut reflection, log);
    let state = Rc::new(LiveState {
        reflection: RefCell::new(reflection),
        engine: runtime.engine,
        layouts: runtime.layouts,
        debug: paths.switch("debug").exists(),
        delegates: RefCell::new(DelegateManager::default()),
        spawn_object,
        function_layouts: RefCell::new(HashMap::new()),
    });
    let services = Arc::new(LiveServices::new(state, paths));
    if let Some(status) = services.bridge().map(|bridge| bridge.status()) {
        if status.enabled {
            match &status.reason {
                Some(reason) => log.log(&format!("H08: local bridge unavailable: {reason}")),
                None => log.log(&format!(
                    "H08: local bridge listening on 127.0.0.1:{}",
                    status.port.unwrap_or(0)
                )),
            }
        }
    }
    pndm_hook::set_begin_tick_hook(begin_tick_lua as *const () as usize);
    pndm_hook::set_tick_hook(drain_deferred_lua as *const () as usize);
    if let Err(error) = start(services, paths, &discovery, preloaded_sources, log) {
        log.log(&format!("M6: {error}"));
    }
}
