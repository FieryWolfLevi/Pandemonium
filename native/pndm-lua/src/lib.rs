//! Lua 5.4 host and standard scripting API layer for PandemoniumLoader.
//!
//! The loader owns exactly one [`LuaHost`] on the game thread.  Everything that
//! enters Lua (the mod `main.lua`, timers, hooks, object notifications and key
//! binds) goes through the free `dispatch_*` functions in this module, so the
//! engine never sees a Lua unwind.
//!
//! The reflection and platform layers are abstracted by [`backend::Backend`]
//! and [`services::Services`].  `pndm-loader` supplies the live implementations;
//! the tests in this crate use in-memory fakes and therefore run on Linux.

pub mod audio;
pub mod backend;
pub mod bridge;
pub mod mods;
pub mod net;
pub mod services;

mod watchdog;
mod hot_reload;
mod mods_folder;
pub mod startup;

pub use audio::{Bus, MockAudio, PlayOptions, UnavailableAudio};
pub use bridge::{
    begin_tick, budget_remaining, budget_status, Bridge, BridgeBudgetStatus, BridgeMessage,
    BridgePollResult, BridgeStatus, LocalBridge, MockBridge, MockBridgeEvent, UnavailableBridge,
};
pub use net::{
    CreateLobbyOptions, LobbyMember, LobbyType, MockNet, Net, NetEvent, NetMessage, NetStatus,
    PollResult, SendOptions, UnavailableNet,
};
/// A backend-owned identity resolver. Only its successful result may be
/// passed to a synchronous backend operation.
pub type Handle = Rc<dyn Fn() -> Result<Obj, String>>;
type Snapshot = BValue<Handle>;
type Location = ValueRef<Handle>;

fn capture(core: &Core, object: Obj) -> Result<Handle, String> {
    if object == 0 {
        return Ok(Rc::new(|| Ok(0)));
    }
    core.backend.capture(object)
}

impl<O: Clone> ValueRef<O> {
    fn translate<T>(&self, f: &impl Fn(O) -> Result<T, String>) -> Result<ValueRef<T>, String> {
        Ok(match self {
            Self::Property { object, name } => ValueRef::Property {
                object: f(object.clone())?,
                name: name.clone(),
            },
            Self::Field { base, name } => ValueRef::Field {
                base: Box::new(base.translate(f)?),
                name: name.clone(),
            },
            Self::Element { base, index } => ValueRef::Element {
                base: Box::new(base.translate(f)?),
                index: *index,
            },
            Self::MapKey { base, index } => ValueRef::MapKey {
                base: Box::new(base.translate(f)?),
                index: *index,
            },
            Self::MapValue { base, index } => ValueRef::MapValue {
                base: Box::new(base.translate(f)?),
                index: *index,
            },
        })
    }
}
impl Location {
    fn resolve(&self) -> Result<ValueRef, String> {
        self.translate(&|handle| handle())
    }
}
fn retain_location(core: &Core, reference: &ValueRef) -> mlua::Result<Location> {
    reference.translate(&|o| capture(core, o)).map_err(runtime)
}

impl<O: Clone> BValue<O> {
    fn translate<T>(&self, f: &impl Fn(O) -> Result<T, String>) -> Result<BValue<T>, String> {
        Ok(match self {
            Self::Object(o) => BValue::Object(f(o.clone())?),
            Self::StructSource(r) => BValue::StructSource(r.translate(f)?),
            Self::Struct(fields) => BValue::Struct(
                fields
                    .iter()
                    .map(|(k, v)| Ok((k.clone(), v.translate(f)?)))
                    .collect::<Result<_, String>>()?,
            ),
            Self::Map(entries) => BValue::Map(
                entries
                    .iter()
                    .map(|(k, v)| Ok((k.translate(f)?, v.translate(f)?)))
                    .collect::<Result<_, String>>()?,
            ),
            Self::Array(items) => BValue::Array(
                items
                    .iter()
                    .map(|v| v.translate(f))
                    .collect::<Result<_, _>>()?,
            ),
            Self::Set(items) => BValue::Set(
                items
                    .iter()
                    .map(|v| v.translate(f))
                    .collect::<Result<_, _>>()?,
            ),
            Self::Nil => BValue::Nil,
            Self::ArrayRef => BValue::ArrayRef,
            Self::StructRef => BValue::StructRef,
            Self::MapRef => BValue::MapRef,
            Self::SetRef => BValue::SetRef,
            Self::DelegateRef => BValue::DelegateRef,
            Self::MulticastDelegateRef => BValue::MulticastDelegateRef,
            Self::Bool(v) => BValue::Bool(*v),
            Self::Int(v) => BValue::Int(*v),
            Self::UInt(v) => BValue::UInt(*v),
            Self::Float(v) => BValue::Float(*v),
            Self::Str(v) => BValue::Str(v.clone()),
            Self::Name(v) => BValue::Name(v.clone()),
            Self::Text(v) => BValue::Text(v.clone()),
            Self::SoftObject(v) => BValue::SoftObject(v.clone()),
            Self::Unsupported(v) => BValue::Unsupported(v.clone()),
            Self::Raw(v) => BValue::Raw(v.clone()),
        })
    }
}
impl BValue {
    fn retain(&self, core: &Core) -> Result<Snapshot, String> {
        self.translate(&|o| capture(core, o))
    }
}
impl Snapshot {
    fn resolve(&self) -> Result<BValue, String> {
        self.translate(&|handle| handle())
    }
}

pub use backend::{
    BValue, Backend, CallResult, DumpSummary, HookParamAccess, Obj, ParamInfo, ReferenceChange,
    ReferenceHit, ReferenceOptions, ReferenceReport, ValueRef,
};
pub use mods::{discover, DiscoverResult, Discovery};
pub use services::{FnLogger, Logger, MockServices, NullLogger, Services};

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::rc::Rc;

use mlua::{
    Function, Lua, LuaOptions, MetaMethod, MultiValue, RegistryKey, StdLib, Table, UserData,
    UserDataMethods, Value,
};

use pndm_common::{lua_path, LoaderPaths};
use pndm_hook::keys::KEY_NAMES;

// ---------------------------------------------------------------------------
// Host and callback registry
// ---------------------------------------------------------------------------

struct Core {
    backend: Box<dyn Backend>,
    services: std::sync::Arc<dyn Services>,
    logger: std::sync::Arc<dyn Logger>,
    next_callback: Cell<u64>,
    callbacks: RefCell<HashMap<u64, Rc<RegistryKey>>>,
    /// Callback id -> `file:line` captured with `debug.getinfo` at registration.
    /// Used by the attribution profiler to name queue/timer jobs.
    callback_sources: RefCell<HashMap<u64, String>>,
    /// Owning mod/feature id per callback (from its Lua source), for the
    /// crash popup and the error toast.  `None` = not a mod script.
    callback_mods: RefCell<HashMap<u64, Rc<str>>>,
    hook_callbacks: RefCell<HashMap<u64, Vec<u64>>>,
    notify_callbacks: RefCell<HashMap<u64, u64>>,
    key_callbacks: RefCell<HashMap<u64, u64>>,
    /// Delegate binding handle -> Lua callback registry id.
    delegate_callbacks: RefCell<HashMap<u64, u64>>,
    /// Native networking bridge behind `PndmNet`.
    net: std::sync::Arc<dyn net::Net>,
    /// Optional Lua pump callback called on the game thread when `pump_net()`
    /// observes pending events or messages.
    net_pump: RefCell<Option<Rc<RegistryKey>>>,
    /// Opt-in loopback event bridge behind `PndmBridge`.
    bridge: std::sync::Arc<dyn bridge::Bridge>,
    /// Optional Lua pump callback called on the game thread when
    /// `pump_bridge()` observes pending client messages.
    bridge_pump: RefCell<Option<Rc<RegistryKey>>>,
    /// Native inbox messages already polled but waiting for budget/Lua pump
    /// delivery.  Preserves FIFO order across budget exhaustion.
    bridge_pending: RefCell<VecDeque<bridge::BridgeMessage>>,
    /// Hint from Lua routers that at least one router has pending handler
    /// work (snapshot continuation) even when no native batch is waiting.
    bridge_lua_pending: Cell<bool>,
}

impl Core {
    fn log(&self, line: impl AsRef<str>) {
        self.logger.log(line.as_ref());
    }

    /// Trace one global entry when the loader's debug switch is on.  A hang
    /// inside the engine then leaves the global's name as the last log line.
    fn trace_global(&self, function: &str) {
        if self.backend.debug_enabled() {
            self.log(format!("M6 call: {function}"));
        }
    }

    fn add_callback(&self, lua: &Lua, function: Function) -> mlua::Result<u64> {
        let source = function_source(lua, &function);
        let key = lua.create_registry_value(function)?;
        let id = self.next_callback.get().max(1);
        self.next_callback.set(id.saturating_add(1));
        self.callbacks.borrow_mut().insert(id, Rc::new(key));
        if let Some(owner) = pndm_common::safeboot::context_from_source(&source) {
            self.callback_mods.borrow_mut().insert(id, Rc::from(owner));
        }
        self.callback_sources.borrow_mut().insert(id, source);
        Ok(id)
    }

    fn remove_callback(&self, lua: &Lua, id: u64) {
        self.callback_sources.borrow_mut().remove(&id);
        self.callback_mods.borrow_mut().remove(&id);
        if let Some(key) = self.callbacks.borrow_mut().remove(&id) {
            if let Ok(key) = Rc::try_unwrap(key) {
                let _ = lua.remove_registry_value(key);
            }
        }
        lua.expire_registry_values();
    }

    fn callback(&self, id: u64) -> Option<Rc<RegistryKey>> {
        self.callbacks.borrow().get(&id).cloned()
    }

    fn callback_mod(&self, id: u64) -> Option<Rc<str>> {
        self.callback_mods.borrow().get(&id).cloned()
    }

    fn take_callback(&self, id: u64) -> Option<Rc<RegistryKey>> {
        self.callback_sources.borrow_mut().remove(&id);
        self.callback_mods.borrow_mut().remove(&id);
        self.callbacks.borrow_mut().remove(&id)
    }

    fn callback_source(&self, id: u64) -> Option<String> {
        self.callback_sources.borrow().get(&id).cloned()
    }
}

/// The Lua state plus its native facades.
///
/// Construct one with [`LuaHost::new`], then either run a script directly
/// (tests) or install it with [`start`] so the dispatch entry points can reach
/// it.
pub struct LuaHost {
    lua: Lua,
    core: Rc<Core>,
}

/// Historical/readability alias used by callers that embed a single host.
pub type Host = LuaHost;

thread_local! {
    static HOST: RefCell<Option<Rc<LuaHost>>> = const { RefCell::new(None) };
}

/// Re-entrancy state for the single Lua host on this thread.
///
/// `depth` is non-zero while Lua is on the stack.  Callbacks that arrive from
/// an engine call made *by* Lua (object notifications, hooks, jobs, timers)
/// cannot safely run inline: the outer Lua call is still active and the engine
/// may still hold one of its own locks.  They are queued instead and run by
/// [`drain_deferred`] as soon as the outermost Lua entry returns.
struct EntryState {
    depth: Cell<u32>,
    draining: Cell<bool>,
    pending: RefCell<VecDeque<Box<dyn FnOnce()>>>,
}

thread_local! {
    static ENTRY: EntryState = const {
        EntryState {
            depth: Cell::new(0),
            draining: Cell::new(false),
            pending: RefCell::new(VecDeque::new()),
        }
    };
}

/// Is Lua currently running on this thread?
pub fn in_lua() -> bool {
    ENTRY.with(|state| state.depth.get() != 0)
}

/// Queue one engine callback to run after the current outermost Lua entry.
///
/// Jobs run FIFO on the game thread.  A job that itself enters Lua may queue
/// more work; the drain loop picks that up after the job returns.
pub fn defer(job: Box<dyn FnOnce()>) {
    ENTRY.with(|state| state.pending.borrow_mut().push_back(job));
}

/// Run every queued callback.  This is a no-op while Lua is active (the helper
/// at the end of the outermost entry calls it again) and re-entrancy safe.
pub fn drain_deferred() {
    ENTRY.with(|state| {
        if state.depth.get() != 0 || state.draining.get() {
            return;
        }
        state.draining.set(true);
        let mut ran = 0usize;
        loop {
            let job = state.pending.borrow_mut().pop_front();
            let Some(job) = job else {
                break;
            };
            ran += 1;
            // A bad deferred callback must not stop the rest.
            let _ = catch_unwind(AssertUnwindSafe(job));
        }
        pndm_hook::perf::record_stage(pndm_hook::perf::Stage::Deferred, ran);
        state.draining.set(false);
    });
}

/// Record what an in-flight Lua entry is waiting on (the watchdog reports it).
pub fn set_wait_reason(reason: &str) {
    watchdog::set_waiting(reason);
}

/// Clear the wait reason after the engine call returns.
pub fn clear_wait_reason() {
    watchdog::clear_waiting();
}

struct EntryGuard;

impl Drop for EntryGuard {
    fn drop(&mut self) {
        let outermost = ENTRY.with(|state| {
            let depth = state.depth.get().saturating_sub(1);
            state.depth.set(depth);
            depth == 0
        });
        if outermost {
            watchdog::leave();
            drain_deferred();
            with_host(|host| host.lua.expire_registry_values());
        }
    }
}

fn enter_lua(label: &str, logger: std::sync::Arc<dyn Logger>) -> EntryGuard {
    let outermost = ENTRY.with(|state| {
        let outermost = state.depth.get() == 0;
        state.depth.set(state.depth.get().saturating_add(1));
        outermost
    });
    if outermost {
        watchdog::enter(label, logger);
    }
    EntryGuard
}

impl LuaHost {
    /// Create a Lua state and install every compatibility global.
    pub fn new(
        backend: Box<dyn Backend>,
        services: std::sync::Arc<dyn Services>,
        logger: std::sync::Arc<dyn Logger>,
    ) -> Result<Self, String> {
        // The debug library is only used to render tracebacks for mod errors;
        // the loader is already inside the process, so the state is not a
        // security boundary.  All safe libraries remain available (io/os are
        // used by the existing fs.lua fallback).
        let lua = unsafe {
            Lua::unsafe_new_with(StdLib::ALL_SAFE | StdLib::DEBUG, LuaOptions::default())
        };
        let native_net: std::sync::Arc<dyn net::Net> = services
            .net()
            .unwrap_or_else(|| std::sync::Arc::new(net::UnavailableNet::default()));
        let native_bridge: std::sync::Arc<dyn bridge::Bridge> = services
            .bridge()
            .unwrap_or_else(|| std::sync::Arc::new(bridge::UnavailableBridge::default()));
        let core = Rc::new(Core {
            backend,
            services,
            logger,
            next_callback: Cell::new(1),
            callbacks: RefCell::new(HashMap::new()),
            callback_sources: RefCell::new(HashMap::new()),
            callback_mods: RefCell::new(HashMap::new()),
            hook_callbacks: RefCell::new(HashMap::new()),
            notify_callbacks: RefCell::new(HashMap::new()),
            key_callbacks: RefCell::new(HashMap::new()),
            delegate_callbacks: RefCell::new(HashMap::new()),
            net: native_net,
            net_pump: RefCell::new(None),
            bridge: native_bridge,
            bridge_pump: RefCell::new(None),
            bridge_pending: RefCell::new(VecDeque::new()),
            bridge_lua_pending: Cell::new(false),
        });
        let host = Self { lua, core };
        host.install_globals().map_err(|err| err.to_string())?;
        Ok(host)
    }

    /// The underlying Lua state.  Intended for the loader and tests.
    pub fn lua(&self) -> &Lua {
        &self.lua
    }

    /// Set `package.path` to the loader's `Scripts` directory.  The previous
    /// entries are kept as a fallback.
    pub fn set_package_path(&self, scripts_dir: &Path) -> Result<(), String> {
        let globals = self.lua.globals();
        let package: Table = globals
            .get("package")
            .map_err(|err| format!("Lua package table missing: {err}"))?;
        let current: String = package.get("path").unwrap_or_default();
        let dir = path_for_lua(scripts_dir);
        let mut path = format!("{dir}/?.lua;{dir}/?/init.lua");
        if !current.is_empty() {
            path.push(';');
            path.push_str(&current);
        }
        package
            .set("path", path)
            .map_err(|err| format!("cannot set package.path: {err}"))
    }

    /// Publish every loader-owned path to Lua as `PNDM.paths`.
    ///
    /// Directory values end in `/`; file values do not.  Scripts must use
    /// these values instead of relative `../../..` guesses, so the loader
    /// folder can move without changing Lua code.
    pub fn set_paths(&self, paths: &LoaderPaths) -> Result<(), String> {
        let lua = &self.lua;
        let table = lua.create_table().map_err(|err| err.to_string())?;
        let dir = |path: std::path::PathBuf| {
            let mut value = lua_path(&path);
            if !value.ends_with('/') {
                value.push('/');
            }
            value
        };
        let file = |path: std::path::PathBuf| lua_path(&path);
        let empty = || String::new();

        table
            .set("game_root", lua_path(paths.game_root()))
            .map_err(|err| err.to_string())?;
        table
            .set(
                "project",
                paths
                    .project_dir()
                    .map(lua_path)
                    .unwrap_or_else(empty),
            )
            .map_err(|err| err.to_string())?;
        table
            .set("loader", dir(paths.loader_dir().to_path_buf()))
            .map_err(|err| err.to_string())?;
        table
            .set("scripts", dir(paths.scripts_dir()))
            .map_err(|err| err.to_string())?;
        table
            .set("mods", dir(paths.mods_dir()))
            .map_err(|err| err.to_string())?;
        table
            .set(
                "pak",
                paths
                    .pak_dir()
                    .map(|path| dir(path.to_path_buf()))
                    .unwrap_or_else(empty),
            )
            .map_err(|err| err.to_string())?;
        table
            .set("config", dir(paths.config_dir()))
            .map_err(|err| err.to_string())?;
        table
            .set("cache", dir(paths.cache_dir()))
            .map_err(|err| err.to_string())?;
        table
            .set("update", dir(paths.update_dir()))
            .map_err(|err| err.to_string())?;
        table
            .set("crash", dir(paths.crash_dir()))
            .map_err(|err| err.to_string())?;
        table
            .set("dump", dir(paths.dump_dir()))
            .map_err(|err| err.to_string())?;
        table
            .set("savebackup", dir(paths.savebackup_dir()))
            .map_err(|err| err.to_string())?;
        table
            .set("native", dir(paths.native_dir()))
            .map_err(|err| err.to_string())?;
        // Windows LocalLow folder (where the game keeps its saves), empty
        // when the shell cannot report it.
        table
            .set(
                "locallow",
                pndm_common::backup::known_local_low()
                    .map(|path| path.replace('\\', "/"))
                    .unwrap_or_default(),
            )
            .map_err(|err| err.to_string())?;
        for (key, value) in [
            ("state", file(paths.state())),
            ("offsets", file(paths.offsets())),
            ("fsindex", file(paths.fsindex())),
            ("log", file(paths.log())),
            ("update_settings", file(paths.update_settings())),
            ("update_cache", file(paths.update_cache())),
            ("update_status", file(paths.update_status())),
            ("update_log", file(paths.update_log())),
            ("update_denylist", file(paths.update_denylist())),
            ("install", file(paths.install_manifest())),
            ("native_status", file(paths.native_status())),
            ("native_in_progress", file(paths.native_in_progress())),
            ("perf", file(paths.switch("perf"))),
            ("perf_csv", file(paths.perf_csv())),
            ("debug", file(paths.switch("debug"))),
            ("no_lua", file(paths.switch("no-lua"))),
            ("no_m3", file(paths.switch("no-m3"))),
            ("selftest", file(paths.switch("selftest"))),
        ] {
            table.set(key, value).map_err(|err| err.to_string())?;
        }

        let globals = lua.globals();
        let pndm: Table = match globals.get::<Table>("PNDM") {
            Ok(existing) => existing,
            Err(_) => lua.create_table().map_err(|err| err.to_string())?,
        };
        pndm
            .set("paths", table)
            .map_err(|err| err.to_string())?;
        // PNDM.version: the loader release (repo VERSION file), not the API
        // version (`core.version`).
        pndm.set("version", pndm_common::loader_version())
            .map_err(|err| err.to_string())?;
        let session = lua.create_table().map_err(|err| err.to_string())?;
        session
            .set("noMods", pndm_common::safeboot::session_no_mods())
            .map_err(|err| err.to_string())?;
        session
            .set("safeMode", pndm_common::safeboot::session_safe_mode())
            .map_err(|err| err.to_string())?;
        pndm.set("session", session).map_err(|err| err.to_string())?;
        // PNDM.setContext(id) -> previous id: marks the running mod/feature
        // for the crash popup.  Callers restore the previous value.
        pndm.set(
            "setContext",
            lua.create_function(|_, id: Option<String>| {
                Ok(pndm_common::safeboot::set_context(id.as_deref().unwrap_or("")))
            })
            .map_err(|err| err.to_string())?,
        )
        .map_err(|err| err.to_string())?;
        let open_folder = mods_folder::bind(lua, paths.mods_dir(), mods_folder::open)
            .map_err(|err| err.to_string())?;
        pndm.set("openModsFolder", open_folder)
            .map_err(|err| err.to_string())?;
        // Snapshot support only. No reload poller is enabled.
        pndm.set(
            "scanReloadFiles",
            lua.create_function(|lua, (directory, script): (String, String)| {
                match hot_reload::snapshot(Path::new(&directory), &script) {
                    Ok(files) => {
                        let table = lua.create_table()?;
                        for (path, stamp) in files { table.set(path, stamp)?; }
                        Ok((Some(table), None::<String>))
                    }
                    Err(err) => Ok((None, Some(err))),
                }
            }).map_err(|err| err.to_string())?,
        ).map_err(|err| err.to_string())?;
        pndm.set(
            "listDir",
            lua.create_function(|lua, directory: String| {
                let iter = match fs::read_dir(Path::new(&directory)) {
                    Ok(iter) => iter,
                    Err(err) => return Ok((None, None, Some(format!("cannot list {directory}: {err}")))),
                };
                let mut dirs = Vec::new();
                let mut files = Vec::new();
                for entry in iter.flatten() {
                    let name = match entry.file_name().into_string() {
                        Ok(name) if name != "." && name != ".." => name,
                        _ => continue,
                    };
                    let Ok(ft) = entry.file_type() else { continue };
                    if ft.is_dir() {
                        dirs.push(name);
                    } else if ft.is_file() {
                        files.push(name);
                    }
                }
                dirs.sort();
                files.sort();
                let dir_table = lua.create_table()?;
                for (i, name) in dirs.into_iter().enumerate() {
                    dir_table.set(i + 1, name)?;
                }
                let file_table = lua.create_table()?;
                for (i, name) in files.into_iter().enumerate() {
                    file_table.set(i + 1, name)?;
                }
                Ok((Some(dir_table), Some(file_table), None::<String>))
            }).map_err(|err| err.to_string())?,
        ).map_err(|err| err.to_string())?;
        globals.set("PNDM", pndm).map_err(|err| err.to_string())
    }

    /// Execute a file and log any error (including a traceback).
    pub fn run_file(&self, path: &Path) -> Result<(), String> {
        let source = fs::read_to_string(path)
            .map_err(|err| format!("cannot read {}: {err}", path.display()))?;
        let name = format!("@{}", path.display());
        self.run_script(&source, &name)
    }

    /// Execute a chunk.  The error is logged and returned; it never unwinds
    /// into the caller's engine frames.
    pub fn run_script(&self, source: &str, name: &str) -> Result<(), String> {
        let function = match self
            .lua
            .load(source)
            .set_name(name.to_string())
            .into_function()
        {
            Ok(function) => function,
            Err(err) => {
                let message = format!("Lua load error in {name}: {err}");
                self.core.log(&message);
                return Err(message);
            }
        };
        match self.call_lua(function, Vec::new()) {
            Ok(_) => Ok(()),
            Err(err) => {
                let message = format!("Lua error in {name}: {err}");
                self.core.log(&message);
                Err(message)
            }
        }
    }

    /// Call a global function by name with already-translated arguments.
    pub fn call_global(&self, name: &str, args: &[BValue]) -> Result<Option<BValue>, String> {
        let globals = self.lua.globals();
        let function: Function = globals
            .get(name)
            .map_err(|err| format!("global {name:?} is not a function: {err}"))?;
        let values = args
            .iter()
            .cloned()
            .map(|value| bvalue_to_lua(&self.lua, &self.core, value, None))
            .collect::<mlua::Result<Vec<_>>>()
            .map_err(|err| err.to_string())?;
        let result = self
            .call_lua(function, values)
            .map_err(|err| err.to_string())?;
        let Some(value) = result.first() else {
            return Ok(None);
        };
        lua_to_bvalue(value)
            .map(Some)
            .map_err(|err| err.to_string())
    }

    fn install_globals(&self) -> mlua::Result<()> {
        let lua = &self.lua;
        let core = self.core.clone();
        let globals = lua.globals();

        // `("text"):ToString()` is not a Lua string method.  Several existing
        // scripts call it on values that may be FName-based strings, so make
        // plain strings answer it too.  (FText/FName userdata have their own
        // method.)
        if let Ok(string) = globals.get::<Table>("string") {
            string.set(
                "ToString",
                lua.create_function(|_, value: String| Ok(value))?,
            )?;
        }

        let printer = core.clone();
        globals.set(
            "print",
            lua.create_function(move |_, values: MultiValue| {
                let mut line = String::new();
                for value in values.iter() {
                    if !line.is_empty() {
                        line.push('\t');
                    }
                    line.push_str(&value_to_string(value)?);
                }
                printer.log(line);
                Ok(())
            })?,
        )?;

        let execution = core.clone();
        globals.set(
            "ExecuteInGameThread",
            lua.create_function(move |lua, function: Function| {
                let id = execution.add_callback(lua, function)?;
                execution.services.execute_in_game_thread(id);
                Ok(id)
            })?,
        )?;

        let delayed = core.clone();
        globals.set(
            "ExecuteWithDelay",
            lua.create_function(move |lua, (ms, function): (f64, Function)| {
                let id = delayed.add_callback(lua, function)?;
                delayed.services.execute_with_delay(millis(ms), id);
                Ok(id)
            })?,
        )?;

        let looping = core.clone();
        globals.set(
            "LoopAsync",
            lua.create_function(move |lua, (ms, function): (f64, Function)| {
                let id = looping.add_callback(lua, function)?;
                looping.services.loop_async(millis(ms), id);
                Ok(id)
            })?,
        )?;

        let find = core.clone();
        globals.set(
            "StaticFindObject",
            lua.create_function(move |lua, path: String| {
                find.trace_global("StaticFindObject");
                let found = timed("StaticFindObject", &path, || {
                    find.backend.find_object(&path)
                });
                object_value(lua, &find, found)
            })?,
        )?;

        let first = core.clone();
        globals.set(
            "FindFirstOf",
            lua.create_function(move |lua, class_name: String| {
                first.trace_global("FindFirstOf");
                let found = timed("FindFirstOf", &class_name, || {
                    first.backend.find_first_of(&class_name)
                });
                object_value(lua, &first, found)
            })?,
        )?;

        let all = core.clone();
        globals.set(
            "FindAllOf",
            lua.create_function(move |lua, class_name: String| {
                all.trace_global("FindAllOf");
                let found = timed("FindAllOf", &class_name, || {
                    all.backend.find_all_of(&class_name)
                });
                let table = lua.create_table()?;
                for (index, object) in found.into_iter().enumerate() {
                    table.set(index + 1, new_object(lua, &all, object)?)?;
                }
                Ok(table)
            })?,
        )?;

        let find_object = core.clone();
        globals.set(
            "FindObject",
            lua.create_function(move |lua, values: MultiValue| {
                find_object.trace_global("FindObject");
                let args = values.iter().cloned().collect::<Vec<_>>();
                let label = args
                    .last()
                    .and_then(value_string)
                    .unwrap_or_else(|| "FindObject".to_string());
                let found = timed("FindObject", &label, || {
                    find_object_args(&find_object, &args)
                })?;
                object_value(lua, &find_object, found)
            })?,
        )?;

        let asset = core.clone();
        globals.set(
            "LoadAsset",
            lua.create_function(move |lua, path: String| {
                asset.trace_global("LoadAsset");
                let found = timed("LoadAsset", &path, || asset.backend.load_asset(&path));
                object_value(lua, &asset, found)
            })?,
        )?;

        let class = core.clone();
        globals.set(
            "LoadClass",
            lua.create_function(move |lua, path: String| {
                class.trace_global("LoadClass");
                let found = timed("LoadClass", &path, || class.backend.load_class(&path));
                object_value(lua, &class, found)
            })?,
        )?;

        let referencers = core.clone();
        globals.set(
            "FindReferencers",
            lua.create_function(move |lua, (object, max): (Value, Value)| {
                referencers.trace_global("FindReferencers");
                let Some(object) = value_object(&object)? else {
                    return lua_nil_error(lua, "FindReferencers: expected a UObject");
                };
                let max = match max {
                    Value::Nil => 0,
                    Value::Integer(max) => max.max(0) as usize,
                    Value::Number(max) => max.max(0.0) as usize,
                    _ => return lua_nil_error(lua, "FindReferencers: max must be a number"),
                };
                let hits = timed("FindReferencers", "UObject", || {
                    referencers.backend.find_referencers(object, max)
                });
                let hits = match hits {
                    Ok(hits) => hits,
                    Err(err) => return lua_nil_error(lua, err),
                };
                let table = lua.create_table()?;
                for (index, hit) in hits.iter().enumerate() {
                    let entry = lua.create_table()?;
                    entry.set("object", new_object(lua, &referencers, hit.object)?)?;
                    entry.set("property", hit.property.as_str())?;
                    table.set(index + 1, entry)?;
                }
                Ok(MultiValue::from_vec(vec![Value::Table(table)]))
            })?,
        )?;

        let replace = core.clone();
        globals.set(
            "ReplaceReferences",
            lua.create_function(move |lua, (old, new, opts): (Value, Value, Value)| {
                replace.trace_global("ReplaceReferences");
                let Some(old) = value_object(&old)? else {
                    return lua_nil_error(lua, "ReplaceReferences: expected the old UObject");
                };
                let Some(new) = value_object(&new)? else {
                    return lua_nil_error(lua, "ReplaceReferences: expected the new UObject");
                };
                let opts = match opts {
                    Value::Nil => None,
                    Value::Table(opts) => Some(opts),
                    _ => return lua_nil_error(lua, "ReplaceReferences: opts must be a table"),
                };
                let options = match reference_options_from_lua(opts) {
                    Ok(options) => options,
                    Err(err) => return lua_nil_error(lua, err.to_string()),
                };
                let report = timed("ReplaceReferences", "UObject", || {
                    replace.backend.replace_references(old, new, &options)
                });
                let report = match report {
                    Ok(report) => report,
                    Err(err) => return lua_nil_error(lua, err),
                };
                let changes = if options.record {
                    Value::Table(reference_changes_to_lua(lua, &replace, &report)?)
                } else {
                    Value::Nil
                };
                Ok(MultiValue::from_vec(vec![
                    Value::Integer(report.count as i64),
                    changes,
                ]))
            })?,
        )?;

        let restore = core.clone();
        globals.set(
            "RestoreReferences",
            lua.create_function(move |lua, changes: Value| {
                restore.trace_global("RestoreReferences");
                let Value::Table(changes) = changes else {
                    return lua_nil_error(lua, "RestoreReferences: expected the changes table");
                };
                let changes = match reference_changes_from_lua(&changes) {
                    Ok(changes) => changes,
                    Err(err) => return lua_nil_error(lua, err.to_string()),
                };
                // Resolve only after all Lua table reads, which may run metamethods.
                let mut resolved = Vec::new();
                let mut stale = None;
                for (object, property, old) in changes {
                    match object().and_then(|object| {
                        Ok(ReferenceChange {
                            object,
                            property,
                            old: old()?,
                        })
                    }) {
                        Ok(change) => resolved.push(change),
                        Err(err) => stale = Some(err),
                    }
                }
                if resolved.is_empty() {
                    if let Some(err) = stale {
                        return Err(runtime(err));
                    }
                }
                let restored = timed("RestoreReferences", "changes", || {
                    restore.backend.restore_references(&resolved)
                });
                match restored {
                    Ok(count) => Ok(MultiValue::from_vec(vec![Value::Integer(count as i64)])),
                    Err(err) => lua_nil_error(lua, err),
                }
            })?,
        )?;

        let import = core.clone();
        globals.set(
            "ImportTexture",
            lua.create_function(move |lua, path: Value| {
                import.trace_global("ImportTexture");
                let Some(path) = value_string(&path) else {
                    return lua_nil_error(lua, "ImportTexture: expected a file path");
                };
                let imported = timed("ImportTexture", &path, || import.backend.import_texture(&path));
                match imported {
                    Ok(texture) => object_value(lua, &import, Some(texture))
                        .map(|value| MultiValue::from_vec(vec![value])),
                    Err(err) => lua_nil_error(lua, err),
                }
            })?,
        )?;

        let refresh_loc = core.clone();
        globals.set(
            "RefreshLocalizeTextData",
            lua.create_function(move |lua, asset: Value| {
                refresh_loc.trace_global("RefreshLocalizeTextData");
                let Some(object) = value_object(&asset)?.filter(|object| *object != 0) else {
                    return lua_nil_error(
                        lua,
                        "RefreshLocalizeTextData: expected a LocalizeTextData UObject",
                    );
                };
                let result = timed("RefreshLocalizeTextData", "asset", || {
                    refresh_loc.backend.refresh_localize_text_data(object)
                });
                match result {
                    Ok(()) => Ok(MultiValue::from_vec(vec![Value::Boolean(true)])),
                    Err(err) => lua_nil_error(lua, err),
                }
            })?,
        )?;

        let dump = core.clone();
        globals.set(
            "DumpReflection",
            lua.create_function(move |lua, values: MultiValue| {
                let args = values.iter().cloned().collect::<Vec<_>>();
                let Some(out_dir) = args.first().and_then(value_string) else {
                    return Ok(MultiValue::from_vec(vec![
                        Value::Nil,
                        Value::String(
                            lua.create_string("DumpReflection: output directory must be a string")?,
                        ),
                    ]));
                };
                let filter = args.get(1).and_then(value_string);
                match dump.backend.dump_reflection(&out_dir, filter.as_deref()) {
                    Ok(summary) => {
                        let table = lua.create_table()?;
                        table.set("packages", summary.packages)?;
                        table.set("classes", summary.classes)?;
                        table.set("structs", summary.structs)?;
                        table.set("enums", summary.enums)?;
                        let files = lua.create_table()?;
                        for (index, file) in summary.files.iter().enumerate() {
                            files.set(index + 1, file.as_str())?;
                        }
                        table.set("files", files)?;
                        table.set("usmap", summary.usmap)?;
                        Ok(MultiValue::from_vec(vec![Value::Table(table), Value::Nil]))
                    }
                    Err(err) => Ok(MultiValue::from_vec(vec![
                        Value::Nil,
                        Value::String(lua.create_string(&err)?),
                    ])),
                }
            })?,
        )?;

        let inspect = core.clone();
        globals.set(
            "InspectObject",
            lua.create_function(move |lua, values: MultiValue| {
                let args = values.iter().cloned().collect::<Vec<_>>();
                let Some(object) = args
                    .first()
                    .map(value_object)
                    .transpose()?
                    .flatten()
                    .filter(|object| *object != 0)
                else {
                    return Ok(MultiValue::from_vec(vec![
                        Value::Nil,
                        Value::String(lua.create_string("InspectObject: expected a UObject")?),
                    ]));
                };
                let depth = match args.get(1) {
                    Some(Value::Integer(depth)) if *depth >= 0 => (*depth as usize).min(8),
                    _ => 2,
                };
                match inspect.backend.inspect_object(object, depth) {
                    Ok(text) => Ok(MultiValue::from_vec(vec![
                        Value::String(lua.create_string(&text)?),
                        Value::Nil,
                    ])),
                    Err(err) => Ok(MultiValue::from_vec(vec![
                        Value::Nil,
                        Value::String(lua.create_string(&err)?),
                    ])),
                }
            })?,
        )?;

        let object_functions = core.clone();
        globals.set(
            "GetObjectFunctions",
            lua.create_function(move |lua, value: Value| {
                let table = lua.create_table()?;
                let Some(object) = value_object(&value)?.filter(|object| *object != 0) else {
                    return Ok(table);
                };
                for (index, name) in object_functions
                    .backend
                    .object_functions(object)
                    .into_iter()
                    .enumerate()
                {
                    table.set(index + 1, name)?;
                }
                Ok(table)
            })?,
        )?;

        // GetEnum("EBCS_...") -> { Entry = value, [value] = "Entry", ... }
        //
        // Forward and reverse lookup live in the same table: string keys name
        // entries, integer keys name values.  Unknown enums return nil plus a
        // short error instead of throwing, and the lookup is bounded by the
        // calibrated reflection code so a missing name cannot stall the game.
        let enums = core.clone();
        globals.set(
            "GetEnum",
            lua.create_function(move |lua, name: String| {
                let Some(entries) = timed("GetEnum", &name, || enums.backend.enum_entries(&name))
                else {
                    let err = format!("unknown enum '{name}'");
                    return Ok(MultiValue::from_vec(vec![
                        Value::Nil,
                        Value::String(lua.create_string(&err)?),
                    ]));
                };
                let table = lua.create_table()?;
                for (entry, value) in entries {
                    table.set(entry.as_str(), value)?;
                    if !entry.is_empty() {
                        table.set(value, entry.as_str())?;
                    }
                }
                Ok(MultiValue::from_vec(vec![Value::Table(table)]))
            })?,
        )?;

        // GetDataTableRows(dt) -> { [rowKey] = { Field = value, ... }, ... }
        //
        // `UDataTable::RowMap` is a direct TMap member, so it is invisible to
        // the ordinary property reader.  This bridge reads the live row map and
        // the RowStruct fields on the game thread and returns a detached table.
        let tables = core.clone();
        globals.set(
            "GetDataTableRows",
            lua.create_function(move |lua, value: Value| {
                let Some(object) = value_object(&value)?.filter(|object| *object != 0) else {
                    return Ok(MultiValue::from_vec(vec![
                        Value::Nil,
                        Value::String(lua.create_string("GetDataTableRows: expected a UDataTable")?),
                    ]));
                };
                let rows = timed("GetDataTableRows", "", || tables.backend.data_table_rows(object));
                let rows = match rows {
                    Ok(rows) => rows,
                    Err(err) => {
                        return Ok(MultiValue::from_vec(vec![
                            Value::Nil,
                            Value::String(lua.create_string(format!(
                                "GetDataTableRows: {err}"
                            ))?),
                        ]));
                    }
                };
                let out = lua.create_table()?;
                for (key, fields) in rows {
                    let row = lua.create_table()?;
                    for (name, value) in fields {
                        row.set(name, bvalue_to_lua(lua, &tables, value, None)?)?;
                    }
                    out.set(key, row)?;
                }
                Ok(MultiValue::from_vec(vec![Value::Table(out)]))
            })?,
        )?;

        let construct = core.clone();
        globals.set(
            "StaticConstructObject",
            lua.create_function(move |lua, values: MultiValue| {
                construct.trace_global("StaticConstructObject");
                let args = values.iter().cloned().collect::<Vec<_>>();
                let class = args
                    .first()
                    .map(value_object)
                    .transpose()?
                    .flatten()
                    .filter(|object| *object != 0)
                    .ok_or_else(|| runtime("StaticConstructObject: class must be a UObject"))?;
                let outer = args
                    .get(1)
                    .map(value_object)
                    .transpose()?
                    .flatten()
                    .filter(|o| *o != 0);
                let name = args.get(2).map(value_name).transpose()?.flatten();
                let flags = match args.get(3) {
                    Some(Value::Integer(flags)) => Some(*flags),
                    _ => None,
                };
                let copy_transients = args
                    .get(5)
                    .and_then(|value| value.as_boolean())
                    .unwrap_or(false);
                let assume_archetype = args
                    .get(6)
                    .and_then(|value| value.as_boolean())
                    .unwrap_or(false);
                let template = args
                    .iter()
                    .skip(3)
                    .map(value_object)
                    .collect::<mlua::Result<Vec<_>>>()?
                    .into_iter()
                    .flatten()
                    .find(|o| *o != 0);
                let label = name
                    .clone()
                    .unwrap_or_else(|| "StaticConstructObject".to_string());
                let constructed = timed("StaticConstructObject", &label, || {
                    construct.backend.construct_ex(
                        class,
                        outer,
                        name.as_deref(),
                        flags,
                        template,
                        copy_transients,
                        assume_archetype,
                    )
                });
                match constructed {
                    Ok(object) => new_object(lua, &construct, object),
                    Err(err) => Err(runtime(format!("StaticConstructObject: {err}"))),
                }
            })?,
        )?;

        let fname = core.clone();
        globals.set(
            "FName",
            lua.create_function(move |lua, value: Value| {
                fname.trace_global("FName");
                let name = value_to_string(&value)?;
                let started = pndm_hook::perf::now_nanos();
                let userdata = lua.create_userdata(NameValue { name })?;
                let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
                if pndm_hook::perf::enabled() {
                    if let Ok(value) = userdata.borrow::<NameValue>() {
                        pndm_hook::perf::record_op("FName", &[&value.name], elapsed);
                    }
                }
                let _ = &fname;
                Ok(Value::UserData(userdata))
            })?,
        )?;

        let ftext = core.clone();
        globals.set(
            "FText",
            lua.create_function(move |lua, value: Value| {
                ftext.trace_global("FText");
                let text = value_text(&value)?;
                let started = pndm_hook::perf::now_nanos();
                let userdata = lua.create_userdata(TextValue { text })?;
                let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
                if pndm_hook::perf::enabled() {
                    if let Ok(value) = userdata.borrow::<TextValue>() {
                        pndm_hook::perf::record_op("FText", &[&value.text], elapsed);
                    }
                }
                let _ = &ftext;
                Ok(Value::UserData(userdata))
            })?,
        )?;

        globals.set(
            "CreateInvalidObject",
            lua.create_function({
                let core = core.clone();
                move |lua, ()| {
                    core.trace_global("CreateInvalidObject");
                    new_object(lua, &core, 0)
                }
            })?,
        )?;

        let notify = core.clone();
        globals.set(
            "NotifyOnNewObject",
            lua.create_function(move |lua, (path, function): (String, Function)| {
                notify.trace_global("NotifyOnNewObject");
                let callback = notify.add_callback(lua, function)?;
                match timed("NotifyOnNewObject", &path, || {
                    notify.services.register_notify(&path, callback)
                }) {
                    Ok(id) => {
                        notify.notify_callbacks.borrow_mut().insert(id, callback);
                        Ok(id)
                    }
                    Err(err) => {
                        notify.remove_callback(lua, callback);
                        Err(runtime(err))
                    }
                }
            })?,
        )?;

        let unregister_notify = core.clone();
        globals.set(
            "UnregisterNotify",
            lua.create_function(move |lua, id: u64| {
                unregister_notify.trace_global("UnregisterNotify");
                let callback = unregister_notify.notify_callbacks.borrow_mut().remove(&id);
                let removed = timed("UnregisterNotify", &id.to_string(), || {
                    unregister_notify.services.unregister_notify(id)
                });
                if let Some(callback) = callback {
                    unregister_notify.remove_callback(lua, callback);
                }
                Ok(removed)
            })?,
        )?;

        let hook = core.clone();
        globals.set(
            "RegisterHook",
            lua.create_function(move |lua, values: MultiValue| {
                hook.trace_global("RegisterHook");
                let args = values.iter().cloned().collect::<Vec<_>>();
                let path = args
                    .first()
                    .and_then(value_string)
                    .ok_or_else(|| runtime("RegisterHook: path must be a string"))?;
                let pre = callback_arg(args.get(1));
                let post = callback_arg(args.get(2));
                if pre.is_none() && post.is_none() {
                    return Err(runtime("RegisterHook: give a pre and/or post callback"));
                }
                let pre_id = match pre {
                    Some(function) => Some(hook.add_callback(lua, function)?),
                    None => None,
                };
                let post_id = match post {
                    Some(function) => match hook.add_callback(lua, function) {
                        Ok(id) => Some(id),
                        Err(err) => {
                            if let Some(id) = pre_id {
                                hook.remove_callback(lua, id);
                            }
                            return Err(err);
                        }
                    },
                    None => None,
                };
                match timed("RegisterHook", &path, || {
                    hook.services.register_hook(&path, pre_id, post_id)
                }) {
                    Ok((pre_hook, post_hook)) => {
                        if let Some(callback) = pre_id {
                            hook.hook_callbacks
                                .borrow_mut()
                                .entry(pre_hook)
                                .or_default()
                                .push(callback);
                        }
                        if let Some(callback) = post_id {
                            hook.hook_callbacks
                                .borrow_mut()
                                .entry(post_hook)
                                .or_default()
                                .push(callback);
                        }
                        Ok((pre_hook, post_hook))
                    }
                    Err(err) => {
                        if let Some(id) = pre_id {
                            hook.remove_callback(lua, id);
                        }
                        if let Some(id) = post_id {
                            hook.remove_callback(lua, id);
                        }
                        Err(runtime(err))
                    }
                }
            })?,
        )?;

        let unhook = core.clone();
        globals.set(
            "UnregisterHook",
            lua.create_function(move |lua, id: u64| {
                unhook.trace_global("UnregisterHook");
                let callbacks = unhook.hook_callbacks.borrow_mut().remove(&id);
                let removed = unhook.services.unregister_hook(id);
                if let Some(callbacks) = callbacks {
                    for callback in callbacks {
                        unhook.remove_callback(lua, callback);
                    }
                }
                Ok(removed)
            })?,
        )?;

        let bind_delegate = core.clone();
        globals.set(
            "BindDelegate",
            lua.create_function(
                move |lua, (object, property, function): (Value, String, Function)| {
                    let object = value_object(&object)?
                        .filter(|object| *object != 0)
                        .ok_or_else(|| runtime("BindDelegate: object must be a UObject"))?;
                    let reference = ValueRef::property(object, property);
                    match bind_delegate.backend.read_ref(&reference) {
                        Ok(BValue::DelegateRef | BValue::MulticastDelegateRef) => {}
                        Ok(_) => {
                            return Err(runtime("BindDelegate: property is not a script delegate"))
                        }
                        Err(err) => {
                            return Err(runtime(format!(
                                "BindDelegate: cannot read delegate property: {err}"
                            )))
                        }
                    }
                    let location = retain_location(&bind_delegate, &reference)?;
                    add_delegate(lua, &bind_delegate, &location, function)
                        .map_err(|err| runtime(format!("BindDelegate: {err}")))
                },
            )?,
        )?;

        let key_bind = core.clone();
        globals.set(
            "RegisterKeyBind",
            lua.create_function(move |lua, values: MultiValue| {
                key_bind.trace_global("RegisterKeyBind");
                let args = values.iter().cloned().collect::<Vec<_>>();
                let key = args
                    .first()
                    .and_then(value_key_name)
                    .ok_or_else(|| runtime("RegisterKeyBind: unknown key"))?;
                let (modifiers, function) = match args.get(1) {
                    Some(Value::Function(function)) => (Vec::new(), function.clone()),
                    Some(Value::Table(table)) => {
                        let modifiers = modifier_names(table)?;
                        let function = callback_arg(args.get(2)).ok_or_else(|| {
                            runtime("RegisterKeyBind: callback must be a function")
                        })?;
                        (modifiers, function)
                    }
                    Some(Value::Nil) | None => {
                        let function = callback_arg(args.get(2)).ok_or_else(|| {
                            runtime("RegisterKeyBind: callback must be a function")
                        })?;
                        (Vec::new(), function)
                    }
                    Some(other) => {
                        return Err(runtime(format!(
                            "RegisterKeyBind: expected modifiers table, got {}",
                            other.type_name()
                        )))
                    }
                };
                let callback = key_bind.add_callback(lua, function)?;
                match timed("RegisterKeyBind", &key, || {
                    key_bind.services.register_key(&key, &modifiers, callback)
                }) {
                    Ok(id) => {
                        key_bind.key_callbacks.borrow_mut().insert(id, callback);
                        Ok(id)
                    }
                    Err(err) => {
                        key_bind.remove_callback(lua, callback);
                        Err(runtime(err))
                    }
                }
            })?,
        )?;

        let unregister_key = core.clone();
        globals.set(
            "UnregisterKeyBind",
            lua.create_function(move |lua, id: u64| {
                unregister_key.trace_global("UnregisterKeyBind");
                let callback = unregister_key.key_callbacks.borrow_mut().remove(&id);
                let removed = unregister_key.services.unregister_key(id);
                if let Some(callback) = callback {
                    unregister_key.remove_callback(lua, callback);
                }
                Ok(removed)
            })?,
        )?;

        let is_key = core.clone();
        globals.set(
            "IsKeyBindRegistered",
            lua.create_function(move |_, values: MultiValue| {
                is_key.trace_global("IsKeyBindRegistered");
                let args = values.iter().cloned().collect::<Vec<_>>();
                let Some(key) = args.first().and_then(value_key_name) else {
                    return Ok(false);
                };
                let modifiers = match args.get(1) {
                    Some(Value::Table(table)) => modifier_names(table)?,
                    _ => Vec::new(),
                };
                Ok(timed("IsKeyBindRegistered", &key, || {
                    is_key.services.is_key_registered(&key, &modifiers)
                }))
            })?,
        )?;

        let key_table = lua.create_table()?;
        for (name, code) in KEY_NAMES {
            key_table.set(*name, i64::from(*code))?;
        }
        globals.set("Key", key_table)?;

        let modifier_table = lua.create_table()?;
        modifier_table.set("SHIFT", 0x10)?;
        modifier_table.set("CONTROL", 0x11)?;
        modifier_table.set("CTRL", 0x11)?;
        modifier_table.set("ALT", 0x12)?;
        globals.set("ModifierKey", modifier_table)?;

        let native_audio: std::sync::Arc<dyn audio::Audio> = core
            .services
            .audio()
            .unwrap_or_else(|| std::sync::Arc::new(audio::UnavailableAudio::default()));
        install_audio_globals(lua, &globals, native_audio)?;
        install_net_globals(lua, &globals, core.clone())?;
        install_bridge_globals(lua, &globals, core.clone())?;

        let pndm: Table = match globals.get::<Table>("PNDM") {
            Ok(existing) => existing,
            Err(_) => lua.create_table()?,
        };
        // QueryPerformanceCounter-backed monotonic wall clock; the input-lock deadline uses the
        // same native wall clock as the game and is unaffected by world pause or time dilation.
        pndm.set(
            "monotonicSeconds",
            lua.create_function(|_, (): ()| {
                Ok(pndm_hook::perf::now_nanos() as f64 / 1_000_000_000.0)
            })?,
        )?;
        let updater = core.clone();
        pndm.set(
            "installUpdate",
            lua.create_function(move |lua, (): ()| match updater.services.install_update() {
                Ok(()) => Ok(MultiValue::from_vec(vec![Value::Boolean(true)])),
                Err(reason) => Ok(MultiValue::from_vec(vec![
                    Value::Boolean(false),
                    Value::String(lua.create_string(&reason)?),
                ])),
            })?,
        )?;
        globals.set("PNDM", pndm)?;

        Ok(())
    }

    /// Run a registered callback with the owning mod marked as "current" (for
    /// the crash popup) and report a failure to the in-game error toast.
    fn call_callback(
        &self,
        mod_id: Option<Rc<str>>,
        function: Function,
        args: Vec<Value>,
    ) -> Result<Vec<Value>, String> {
        let guard = mod_id
            .as_deref()
            .map(pndm_common::safeboot::enter_context);
        let result = self.call_lua(function, args);
        drop(guard);
        if let Err(message) = &result {
            self.report_script_error(mod_id.as_deref().unwrap_or(""), message);
        }
        result
    }

    /// Call `PNDM.onScriptError(modId, firstLine)` when the Lua side
    /// installed it (it shows a rate-limited toast).  Never fails.
    fn report_script_error(&self, mod_id: &str, message: &str) {
        let Ok(pndm) = self.lua.globals().get::<Table>("PNDM") else {
            return;
        };
        let Ok(hook) = pndm.get::<Function>("onScriptError") else {
            return;
        };
        let first = message.lines().next().unwrap_or(message);
        let (Ok(id), Ok(text)) = (
            self.lua.create_string(mod_id),
            self.lua.create_string(first),
        ) else {
            return;
        };
        let _ = self.call_lua(hook, vec![Value::String(id), Value::String(text)]);
    }

    fn call_lua(
        &self,
        function: Function,
        args: Vec<Value>,
    ) -> Result<Vec<Value>, String> {
        let _entry = enter_lua("Lua entry", self.core.logger.clone());
        let lua = &self.lua;
        let xpcall: Function = lua
            .globals()
            .get("xpcall")
            .map_err(|err| format!("xpcall unavailable: {err}"))?;
        let traceback: Function = lua
            .globals()
            .get::<Table>("debug")
            .and_then(|debug| debug.get("traceback"))
            .map_err(|err| format!("debug.traceback unavailable: {err}"))?;

        let mut call_args = Vec::with_capacity(args.len() + 2);
        call_args.push(Value::Function(function));
        call_args.push(Value::Function(traceback));
        call_args.extend(args);

        let result: MultiValue = xpcall
            .call(MultiValue::from_vec(call_args))
            .map_err(|err| err.to_string())?;
        let mut values = result.into_iter().collect::<Vec<_>>();
        let success = values
            .first()
            .is_some_and(|value| value.as_boolean() == Some(true));
        if success {
            values.remove(0);
            Ok(values)
        } else {
            let message = values
                .get(1)
                .map(|v| value_to_string(v).unwrap_or_else(|e| e.to_string()))
                .unwrap_or_else(|| "unknown Lua error".to_string());
            Err(message)
        }
    }
}

// ---------------------------------------------------------------------------
// PndmAudio global
// ---------------------------------------------------------------------------

/// Install the `PndmAudio` table.
///
/// Every failure is returned as `nil, reason` (or `false`) instead of raising a
/// Lua error, so a mod cannot crash the game by calling audio with bad input.
fn install_audio_globals(
    lua: &Lua,
    globals: &Table,
    audio: std::sync::Arc<dyn audio::Audio>,
) -> mlua::Result<()> {
    let table = lua.create_table()?;

    let load = audio.clone();
    table.set(
        "load",
        lua.create_function(move |lua, path: Value| {
            let Some(path) = audio_string(&path) else {
                return audio_error(lua, "load: path must be a string");
            };
            match load.load(&path) {
                Ok(id) => Ok(audio_value(id as i64)),
                Err(err) => audio_error(lua, &err),
            }
        })?,
    )?;

    let play = audio.clone();
    table.set(
        "play",
        lua.create_function(move |lua, (id, options): (Value, Option<Value>)| {
            let Some(id) = audio_id(&id) else {
                return audio_error(lua, "play: id must be a positive integer");
            };
            let options = match parse_play_options(options) {
                Ok(options) => options,
                Err(err) => return audio_error(lua, &format!("play: {err}")),
            };
            match play.play(id, options) {
                Ok(handle) => Ok(audio_value(handle as i64)),
                Err(err) => audio_error(lua, &err),
            }
        })?,
    )?;

    let stop = audio.clone();
    table.set(
        "stop",
        lua.create_function(move |_, handle: Value| match audio_id(&handle) {
            Some(handle) => Ok(stop.stop(handle)),
            None => Ok(false),
        })?,
    )?;

    let stop_all = audio.clone();
    table.set(
        "stopAll",
        lua.create_function(move |lua, bus: Option<Value>| {
            let bus = match bus {
                None | Some(Value::Nil) => None,
                Some(Value::String(bus)) => match audio::Bus::parse(&bus.to_string_lossy()) {
                    Some(bus) => Some(bus),
                    None => {
                        return audio_error(lua, "stopAll: bus must be voice, sfx, music or ui")
                    }
                },
                Some(other) => {
                    return audio_error(
                        lua,
                        &format!("stopAll: bus must be a string, got {}", other.type_name()),
                    )
                }
            };
            stop_all.stop_all(bus);
            Ok(MultiValue::from_vec(vec![Value::Boolean(true)]))
        })?,
    )?;

    let playing = audio.clone();
    table.set(
        "isPlaying",
        lua.create_function(move |_, handle: Value| match audio_id(&handle) {
            Some(handle) => Ok(playing.is_playing(handle)),
            None => Ok(false),
        })?,
    )?;

    let duration = audio.clone();
    table.set(
        "duration",
        lua.create_function(move |_, id: Value| {
            let Some(id) = audio_id(&id) else {
                return Ok(Value::Nil);
            };
            Ok(match duration.duration(id) {
                Some(seconds) if seconds.is_finite() => Value::Number(seconds),
                _ => Value::Nil,
            })
        })?,
    )?;

    let set_bus = audio.clone();
    table.set(
        "setBusVolume",
        lua.create_function(move |lua, (bus, volume): (Value, Value)| {
            let Some(bus) = audio_bus(&bus) else {
                return audio_error(lua, "setBusVolume: bus must be voice, sfx, music or ui");
            };
            let Some(volume) = audio_number(&volume) else {
                return audio_error(lua, "setBusVolume: volume must be a number");
            };
            set_bus.set_bus_volume(bus, volume as f32);
            Ok(MultiValue::from_vec(vec![Value::Boolean(true)]))
        })?,
    )?;

    let get_bus = audio.clone();
    table.set(
        "getBusVolume",
        lua.create_function(move |lua, bus: Value| match audio_bus(&bus) {
            Some(bus) => Ok(MultiValue::from_vec(vec![Value::Number(f64::from(
                get_bus.get_bus_volume(bus),
            ))])),
            None => audio_error(lua, "getBusVolume: bus must be voice, sfx, music or ui"),
        })?,
    )?;

    let available = audio;
    table.set(
        "available",
        lua.create_function(move |lua, ()| match available.available() {
            Ok(()) => Ok(MultiValue::from_vec(vec![Value::Boolean(true), Value::Nil])),
            Err(reason) => Ok(MultiValue::from_vec(vec![
                Value::Boolean(false),
                Value::String(lua.create_string(&reason)?),
            ])),
        })?,
    )?;

    globals.set("PndmAudio", table)?;
    Ok(())
}

fn audio_id(value: &Value) -> Option<u64> {
    let positive = match value {
        Value::Integer(value) => u64::try_from(*value).ok(),
        Value::Number(value) if value.is_finite() && value.fract() == 0.0 && *value >= 1.0 => {
            Some(*value as u64)
        }
        _ => None,
    }?;
    (positive != 0).then_some(positive)
}

fn audio_string(value: &Value) -> Option<String> {
    match value {
        Value::String(value) => Some(value.to_string_lossy()),
        _ => None,
    }
}

fn audio_bus(value: &Value) -> Option<audio::Bus> {
    audio_string(value).and_then(|bus| audio::Bus::parse(&bus))
}

fn audio_number(value: &Value) -> Option<f64> {
    match value {
        Value::Integer(value) => Some(*value as f64),
        Value::Number(value) if value.is_finite() => Some(*value),
        _ => None,
    }
}

fn audio_value(value: i64) -> MultiValue {
    MultiValue::from_vec(vec![Value::Integer(value), Value::Nil])
}

fn audio_error(lua: &Lua, reason: &str) -> mlua::Result<MultiValue> {
    Ok(MultiValue::from_vec(vec![
        Value::Nil,
        Value::String(lua.create_string(reason)?),
    ]))
}

fn parse_play_options(options: Option<Value>) -> Result<audio::PlayOptions, String> {
    let mut parsed = audio::PlayOptions::default();
    let options = match options {
        None | Some(Value::Nil) => return Ok(parsed),
        Some(Value::Table(table)) => table,
        Some(other) => {
            return Err(format!(
                "options must be a table, got {}",
                other.type_name()
            ))
        }
    };
    if let Some(volume) = options
        .get::<Option<f64>>("volume")
        .map_err(|err| err.to_string())?
    {
        if volume.is_finite() {
            parsed.volume = (volume as f32).clamp(0.0, 2.0);
        }
    }
    if let Some(mut bus) = options
        .get::<Option<String>>("bus")
        .map_err(|err| err.to_string())?
    {
        if bus.is_empty() {
            bus = "sfx".to_string();
        }
        parsed.bus = audio::Bus::parse(&bus)
            .ok_or_else(|| "bus must be voice, sfx, music or ui".to_string())?;
    }
    if let Some(looped) = options
        .get::<Option<bool>>("loop")
        .map_err(|err| err.to_string())?
    {
        parsed.looped = looped;
    }
    Ok(parsed)
}

// ---------------------------------------------------------------------------
// PndmNet global
// ---------------------------------------------------------------------------

/// Install the `PndmNet` table backed by `core.net`.
///
/// Every failure is returned as `false, reason` or `nil, reason` so mods cannot
/// crash the game on bad arguments or when Steam is offline/uninitialized.
fn install_net_globals(lua: &Lua, globals: &Table, core: Rc<Core>) -> mlua::Result<()> {
    let table = lua.create_table()?;
    let net = core.net.clone();

    let avail = net.clone();
    table.set(
        "available",
        lua.create_function(move |lua, ()| match avail.available() {
            Ok(()) => Ok(MultiValue::from_vec(vec![Value::Boolean(true), Value::Nil])),
            Err(reason) => Ok(MultiValue::from_vec(vec![
                Value::Boolean(false),
                Value::String(lua.create_string(&reason)?),
            ])),
        })?,
    )?;

    let status = net.clone();
    table.set(
        "status",
        lua.create_function(move |lua, ()| net_status_to_lua(lua, &status.status()))?,
    )?;

    let local_id = net.clone();
    table.set(
        "localId",
        lua.create_function(move |lua, ()| match local_id.local_id() {
            Some(id) => Ok(Value::String(lua.create_string(id.to_string())?)),
            None => Ok(Value::Nil),
        })?,
    )?;

    let persona = net.clone();
    table.set(
        "personaName",
        lua.create_function(move |lua, steam_id: Option<Value>| {
            let parsed = match steam_id {
                None | Some(Value::Nil) => None,
                Some(v) => match net_steam_id(&v) {
                    Some(id) => Some(id),
                    None => return Ok(Value::Nil),
                },
            };
            match persona.persona_name(parsed) {
                Some(name) => Ok(Value::String(lua.create_string(&name)?)),
                None => Ok(Value::Nil),
            }
        })?,
    )?;

    let create_lobby = net.clone();
    table.set(
        "createLobby",
        lua.create_function(move |lua, opts: Option<Value>| {
            let options = match parse_create_lobby_options(opts) {
                Ok(o) => o,
                Err(err) => return net_bool_err(lua, &format!("createLobby: {err}")),
            };
            match create_lobby.create_lobby(options) {
                Ok(()) => Ok(net_bool_ok()),
                Err(err) => net_bool_err(lua, &err),
            }
        })?,
    )?;

    let join_lobby = net.clone();
    table.set(
        "joinLobby",
        lua.create_function(move |lua, lobby_id: Value| {
            let Some(lobby_id) = net_steam_id(&lobby_id) else {
                return net_bool_err(lua, "joinLobby: lobbyId must be a valid SteamID64");
            };
            match join_lobby.join_lobby(lobby_id) {
                Ok(()) => Ok(net_bool_ok()),
                Err(err) => net_bool_err(lua, &err),
            }
        })?,
    )?;

    let leave_lobby = net.clone();
    table.set(
        "leaveLobby",
        lua.create_function(move |lua, ()| match leave_lobby.leave_lobby() {
            Ok(()) => Ok(net_bool_ok()),
            Err(err) => net_bool_err(lua, &err),
        })?,
    )?;

    let current_lobby = net.clone();
    table.set(
        "currentLobby",
        lua.create_function(move |lua, ()| match current_lobby.current_lobby() {
            Some(id) => Ok(Value::String(lua.create_string(id.to_string())?)),
            None => Ok(Value::Nil),
        })?,
    )?;

    let invite = net.clone();
    table.set(
        "inviteOverlay",
        lua.create_function(move |lua, lobby_id: Option<Value>| {
            let target = match lobby_id {
                None | Some(Value::Nil) => None,
                Some(v) => match net_steam_id(&v) {
                    Some(id) => Some(id),
                    None => {
                        return net_bool_err(lua, "inviteOverlay: lobbyId must be a valid SteamID64")
                    }
                },
            };
            match invite.invite_overlay(target) {
                Ok(()) => Ok(net_bool_ok()),
                Err(err) => net_bool_err(lua, &err),
            }
        })?,
    )?;

    let members = net.clone();
    table.set(
        "getLobbyMembers",
        lua.create_function(move |lua, lobby_id: Option<Value>| {
            let target = match lobby_id {
                None | Some(Value::Nil) => None,
                Some(v) => match net_steam_id(&v) {
                    Some(id) => Some(id),
                    None => {
                        return net_nil_err(
                            lua,
                            "getLobbyMembers: lobbyId must be a valid SteamID64",
                        )
                    }
                },
            };
            match members.get_lobby_members(target) {
                Ok(list) => {
                    let out = lua.create_table()?;
                    for (index, member) in list.iter().enumerate() {
                        let row = lua.create_table()?;
                        row.set("id", member.id.to_string())?;
                        row.set("name", member.name.as_str())?;
                        row.set("isOwner", member.is_owner)?;
                        row.set("isLocal", member.is_local)?;
                        out.set(index + 1, row)?;
                    }
                    Ok(MultiValue::from_vec(vec![Value::Table(out), Value::Nil]))
                }
                Err(err) => net_nil_err(lua, &err),
            }
        })?,
    )?;

    let owner = net.clone();
    table.set(
        "getLobbyOwner",
        lua.create_function(move |lua, lobby_id: Option<Value>| {
            let target = match lobby_id {
                None | Some(Value::Nil) => None,
                Some(v) => match net_steam_id(&v) {
                    Some(id) => Some(id),
                    None => return Ok(Value::Nil),
                },
            };
            match owner.get_lobby_owner(target) {
                Some(id) => Ok(Value::String(lua.create_string(id.to_string())?)),
                None => Ok(Value::Nil),
            }
        })?,
    )?;

    let set_data = net.clone();
    table.set(
        "setLobbyData",
        lua.create_function(move |lua, (key, value): (Value, Option<Value>)| {
            let Some(key) = audio_string(&key) else {
                return net_bool_err(lua, "setLobbyData: key must be a string");
            };
            let value = match value {
                None | Some(Value::Nil) => None,
                Some(Value::String(s)) => Some(s.to_string_lossy()),
                Some(Value::Integer(n)) => Some(n.to_string()),
                Some(Value::Number(n)) if n.is_finite() => Some(n.to_string()),
                Some(Value::Boolean(b)) => Some(if b { "true" } else { "false" }.to_string()),
                Some(other) => {
                    return net_bool_err(
                        lua,
                        &format!(
                            "setLobbyData: value must be string/number/boolean/nil, got {}",
                            other.type_name()
                        ),
                    );
                }
            };
            match set_data.set_lobby_data(&key, value.as_deref()) {
                Ok(()) => Ok(net_bool_ok()),
                Err(err) => net_bool_err(lua, &err),
            }
        })?,
    )?;

    let get_data = net.clone();
    table.set(
        "getLobbyData",
        lua.create_function(move |lua, (key, lobby_id): (Value, Option<Value>)| {
            let Some(key) = audio_string(&key) else {
                return Ok(Value::Nil);
            };
            let target = match lobby_id {
                None | Some(Value::Nil) => None,
                Some(v) => match net_steam_id(&v) {
                    Some(id) => Some(id),
                    None => return Ok(Value::Nil),
                },
            };
            match get_data.get_lobby_data(&key, target) {
                Some(val) => Ok(Value::String(lua.create_string(&val)?)),
                None => Ok(Value::Nil),
            }
        })?,
    )?;

    let send = net.clone();
    table.set(
        "send",
        lua.create_function(
            move |lua, (peer_id, channel, payload, opts): (Value, Value, Value, Option<Value>)| {
                let Some(peer_id) = net_steam_id(&peer_id) else {
                    return net_bool_err(lua, "send: peerId must be a valid SteamID64");
                };
                let Some(channel) = net_channel(&channel) else {
                    return net_bool_err(lua, "send: channel must be an integer in 0..=65535");
                };
                let payload_bytes = match payload {
                    Value::String(s) => s.as_bytes().to_vec(),
                    other => {
                        return net_bool_err(
                            lua,
                            &format!("send: payload must be a string, got {}", other.type_name()),
                        )
                    }
                };
                let options = match parse_send_options(opts) {
                    Ok(o) => o,
                    Err(err) => return net_bool_err(lua, &format!("send: {err}")),
                };
                match send.send(peer_id, channel, &payload_bytes, options) {
                    Ok(()) => Ok(net_bool_ok()),
                    Err(err) => net_bool_err(lua, &err),
                }
            },
        )?,
    )?;

    let close = net.clone();
    table.set(
        "closeSession",
        lua.create_function(move |_, peer_id: Value| match net_steam_id(&peer_id) {
            Some(id) => Ok(close.close_session(id)),
            None => Ok(false),
        })?,
    )?;

    let poll = net.clone();
    table.set(
        "poll",
        lua.create_function(move |lua, channels: Option<Value>| {
            let list = parse_channels_list(channels);
            let res = poll.poll(&list);
            poll_result_to_lua(lua, &res)
        })?,
    )?;

    let accept = net.clone();
    table.set(
        "setAcceptSessions",
        lua.create_function(move |_, enabled: bool| {
            accept.set_accept_sessions(enabled);
            Ok(true)
        })?,
    )?;

    let pump_core = core.clone();
    table.set(
        "setPumpCallback",
        lua.create_function(move |lua, cb: Option<Value>| {
            let previous = pump_core.net_pump.borrow_mut().take();
            if let Some(prev) = previous {
                if let Ok(key) = Rc::try_unwrap(prev) {
                    let _ = lua.remove_registry_value(key);
                }
            }
            match cb {
                None | Some(Value::Nil) => Ok(true),
                Some(Value::Function(func)) => {
                    let key = lua.create_registry_value(func)?;
                    *pump_core.net_pump.borrow_mut() = Some(Rc::new(key));
                    Ok(true)
                }
                Some(_) => Ok(false),
            }
        })?,
    )?;

    table.set("maxWirePayloadBytes", net::MAX_WIRE_PAYLOAD_BYTES as i64)?;

    globals.set("PndmNet", table)?;
    Ok(())
}

/// Game-thread tick pump for `PndmNet`.
///
/// Called from `pndm-loader`'s tick observer.  Does zero Lua work when no lobby,
/// pending call, or P2P channel is active or when `poll()` yields nothing.
pub fn pump_net() {
    if in_lua() {
        return;
    }
    let Some(host) = current_host() else {
        return;
    };
    if !host.core.net.has_active_work() {
        return;
    }
    let pump_key = host.core.net_pump.borrow().clone();
    let Some(pump_key) = pump_key else {
        return;
    };
    let polled = host.core.net.poll(&[0]);
    if polled.is_empty() {
        return;
    }
    let Ok(func) = host.lua.registry_value::<Function>(pump_key.as_ref()) else {
        return;
    };
    let Ok(table) = poll_result_to_lua(&host.lua, &polled) else {
        return;
    };
    if let Err(err) = host.call_lua(func, vec![Value::Table(table)]) {
        host.core.log(format!("PndmNet pump failed: {err}"));
    }
}

// ---------------------------------------------------------------------------
// PndmBridge global
// ---------------------------------------------------------------------------

/// Install the `PndmBridge` table backed by `core.bridge`.
///
/// Every failure is returned as `false, reason` (or `nil, reason`) so mods
/// cannot crash the game on bad arguments or when the bridge is disabled.
fn install_bridge_globals(lua: &Lua, globals: &Table, core: Rc<Core>) -> mlua::Result<()> {
    let table = lua.create_table()?;
    let bridge = core.bridge.clone();

    let avail = bridge.clone();
    table.set(
        "available",
        lua.create_function(move |lua, ()| match avail.available() {
            Ok(()) => Ok(MultiValue::from_vec(vec![Value::Boolean(true), Value::Nil])),
            Err(reason) => Ok(MultiValue::from_vec(vec![
                Value::Boolean(false),
                Value::String(lua.create_string(&reason)?),
            ])),
        })?,
    )?;

    let status = bridge.clone();
    table.set(
        "status",
        lua.create_function(move |lua, ()| bridge_status_to_lua(lua, &status.status()))?,
    )?;

    let emit = bridge.clone();
    table.set(
        "emit",
        lua.create_function(move |lua, (topic, data): (Value, Option<Value>)| {
            let topic = match topic {
                Value::String(value) => value.to_string_lossy(),
                other => {
                    return bridge_bool_error(
                        lua,
                        &format!("emit: topic must be a string, got {}", other.type_name()),
                    )
                }
            };
            let data = match data {
                None | Some(Value::Nil) => "null".to_string(),
                Some(Value::String(value)) => value.to_string_lossy(),
                Some(other) => {
                    return bridge_bool_error(
                        lua,
                        &format!(
                            "emit: data must be JSON text, got {}",
                            other.type_name()
                        ),
                    )
                }
            };
            match emit.emit(&topic, &data) {
                Ok(_) => Ok(MultiValue::from_vec(vec![Value::Boolean(true), Value::Nil])),
                Err(reason) => Ok(MultiValue::from_vec(vec![
                    Value::Boolean(false),
                    Value::String(lua.create_string(&reason)?),
                ])),
            }
        })?,
    )?;

    let pending_core = core.clone();
    table.set(
        "_setPendingWork",
        lua.create_function(move |_, pending: Value| {
            pending_core
                .bridge_lua_pending
                .set(matches!(pending, Value::Boolean(true)));
            Ok(())
        })?,
    )?;

    table.set(
        "_spend",
        lua.create_function(move |_, units: Value| {
            let units = match units {
                Value::Integer(n) if n > 0 => n as u64,
                Value::Number(n) if n.is_finite() && n >= 0.0 => n as u64,
                _ => 1,
            };
            Ok(bridge::spend_work(units))
        })?,
    )?;

    let poll_core = core.clone();
    table.set(
        "poll",
        lua.create_function(move |lua, ()| {
            if bridge::budget_remaining() == 0 {
                let _ = bridge::spend_work(1);
                return bridge_poll_to_lua(lua, &bridge::BridgePollResult::default());
            }
            let mut messages = Vec::new();
            {
                let mut pending = poll_core.bridge_pending.borrow_mut();
                while let Some(message) = pending.pop_front() {
                    // Pending messages were polled from the native inbox in
                    // an earlier epoch; charge their delivery/conversion to
                    // the current epoch and stop at budget exhaustion.
                    if !bridge::spend_work(1) {
                        pending.push_front(message);
                        break;
                    }
                    let cost = 1u64.saturating_add(bridge::json_value_cost(&message.data));
                    bridge::charge_work(cost);
                    messages.push(message);
                }
            }
            if messages.is_empty() && poll_core.bridge_pending.borrow().is_empty() {
                // Native poll charges its own messages in the current epoch.
                messages = poll_core.bridge.poll().messages;
            }
            bridge_poll_to_lua(
                lua,
                &bridge::BridgePollResult { messages },
            )
        })?,
    )?;

    let pump_core = core.clone();
    table.set(
        "setPumpCallback",
        lua.create_function(move |lua, cb: Option<Value>| {
            let previous = pump_core.bridge_pump.borrow_mut().take();
            if let Some(prev) = previous {
                if let Ok(key) = Rc::try_unwrap(prev) {
                    let _ = lua.remove_registry_value(key);
                }
            }
            match cb {
                None | Some(Value::Nil) => Ok(true),
                Some(Value::Function(func)) => {
                    let key = lua.create_registry_value(func)?;
                    *pump_core.bridge_pump.borrow_mut() = Some(Rc::new(key));
                    Ok(true)
                }
                Some(_) => Ok(false),
            }
        })?,
    )?;

    table.set("maxFrameBytes", bridge::MAX_FRAME_BYTES as i64)?;
    table.set("maxTopicBytes", bridge::MAX_TOPIC_BYTES as i64)?;
    table.set("maxNamespaceBytes", bridge::MAX_NAMESPACE_BYTES as i64)?;
    table.set("maxClients", bridge::MAX_CLIENTS as i64)?;
    table.set("defaultPort", bridge::DEFAULT_PORT as i64)?;
    table.set(
        "threadId",
        lua.create_function(move |_, ()| Ok(bridge::current_thread_id() as i64))?,
    )?;

    globals.set("PndmBridge", table)?;
    Ok(())
}

fn bridge_bool_error(lua: &Lua, reason: &str) -> mlua::Result<MultiValue> {
    Ok(MultiValue::from_vec(vec![
        Value::Boolean(false),
        Value::String(lua.create_string(reason)?),
    ]))
}

fn lua_count(value: u64) -> i64 {
    value.min(i64::MAX as u64) as i64
}

fn bridge_status_to_lua(lua: &Lua, status: &bridge::BridgeStatus) -> mlua::Result<Table> {
    let table = lua.create_table()?;
    table.set("available", status.available)?;
    table.set("enabled", status.enabled)?;
    table.set("listening", status.listening)?;
    table.set(
        "address",
        match &status.address {
            Some(address) => Value::String(lua.create_string(address)?),
            None => Value::Nil,
        },
    )?;
    table.set(
        "port",
        match status.port {
            Some(port) => Value::Integer(i64::from(port)),
            None => Value::Nil,
        },
    )?;
    table.set("clients", lua_count(status.clients as u64))?;
    table.set("framesReceived", lua_count(status.frames_received))?;
    table.set("messagesReceived", lua_count(status.messages_received))?;
    table.set("messagesDelivered", lua_count(status.messages_delivered))?;
    table.set("eventsEmitted", lua_count(status.events_emitted))?;
    table.set("eventFramesQueued", lua_count(status.event_frames_queued))?;
    table.set("oversizedRejected", lua_count(status.oversized_rejected))?;
    table.set("invalidRejected", lua_count(status.invalid_rejected))?;
    table.set("clientsRejected", lua_count(status.clients_rejected))?;
    table.set("messagesDropped", lua_count(status.messages_dropped))?;
    table.set("blankFrames", lua_count(status.blank_frames))?;
    table.set(
        "framingScannedBytes",
        lua_count(status.framing_scanned_bytes),
    )?;
    table.set("jsonParses", lua_count(status.json_parses))?;
    table.set("jsonEncodes", lua_count(status.json_encodes))?;
    table.set("jsonConversions", lua_count(status.json_conversions))?;
    table.set("acceptAttempts", lua_count(status.accept_attempts))?;
    table.set("acceptRetries", lua_count(status.accept_retries))?;
    table.set("readAttempts", lua_count(status.read_attempts))?;
    table.set("readRetries", lua_count(status.read_retries))?;
    table.set("readBytes", lua_count(status.read_bytes))?;
    table.set("writeAttempts", lua_count(status.write_attempts))?;
    table.set("writeRetries", lua_count(status.write_retries))?;
    table.set("writeBytes", lua_count(status.write_bytes))?;
    table.set("setupFailures", lua_count(status.setup_failures))?;
    table.set("messagesDeferred", lua_count(status.messages_deferred))?;
    table.set("pollDeferred", lua_count(status.poll_deferred))?;
    table.set(
        "eventFramesDeferred",
        lua_count(status.event_frames_deferred),
    )?;
    table.set("tickEpoch", lua_count(status.tick_epoch))?;
    table.set("budgetLimit", lua_count(status.budget_limit))?;
    table.set("budgetRemaining", lua_count(status.budget_remaining))?;
    table.set("budgetTicks", lua_count(status.budget_ticks))?;
    table.set("budgetDenials", lua_count(status.budget_denials))?;
    table.set(
        "budgetExhaustions",
        lua_count(status.budget_exhaustions),
    )?;
    // Lua router-wide callback counters are filled by Mod.bridge.status();
    // low-level PndmBridge has no router, so report zeroes rather than nil.
    table.set("callbacksStarted", 0)?;
    table.set("callbacksDeferred", 0)?;
    table.set("callbacksRetiredSkipped", 0)?;
    table.set("callbacksFailed", 0)?;
    table.set("subscriptions", 0)?;
    table.set(
        "reason",
        match &status.reason {
            Some(reason) => Value::String(lua.create_string(reason)?),
            None => Value::Nil,
        },
    )?;
    Ok(table)
}

fn json_number_to_lua(value: &serde_json::Number) -> Value {
    if let Some(value) = value.as_i64() {
        Value::Integer(value)
    } else if let Some(value) = value.as_u64() {
        if value <= i64::MAX as u64 {
            Value::Integer(value as i64)
        } else {
            Value::Number(value as f64)
        }
    } else {
        match value.as_f64() {
            Some(value) if value.is_finite() => Value::Number(value),
            _ => Value::Nil,
        }
    }
}

fn json_to_lua(lua: &Lua, value: &serde_json::Value, depth: usize) -> mlua::Result<Value> {
    if depth > 64 {
        return Err(mlua::Error::RuntimeError(
            "JSON nesting exceeds 64 levels".to_string(),
        ));
    }
    Ok(match value {
        serde_json::Value::Null => Value::Nil,
        serde_json::Value::Bool(value) => Value::Boolean(*value),
        serde_json::Value::Number(value) => json_number_to_lua(value),
        serde_json::Value::String(value) => Value::String(lua.create_string(value)?),
        serde_json::Value::Array(items) => {
            let table = lua.create_table()?;
            for (index, item) in items.iter().enumerate() {
                table.set(index + 1, json_to_lua(lua, item, depth + 1)?)?;
            }
            Value::Table(table)
        }
        serde_json::Value::Object(entries) => {
            let table = lua.create_table()?;
            for (key, item) in entries {
                table.set(key.as_str(), json_to_lua(lua, item, depth + 1)?)?;
            }
            Value::Table(table)
        }
    })
}

fn bridge_poll_to_lua(lua: &Lua, result: &bridge::BridgePollResult) -> mlua::Result<Table> {
    let table = lua.create_table()?;
    let messages = lua.create_table()?;
    for (index, message) in result.messages.iter().enumerate() {
        let row = lua.create_table()?;
        row.set("topic", message.topic.as_str())?;
        row.set("data", json_to_lua(lua, &message.data, 0)?)?;
        row.set("clientId", lua_count(message.client_id))?;
        row.set("frameBytes", lua_count(message.frame_bytes as u64))?;
        messages.set(index + 1, row)?;
    }
    table.set("messages", messages)?;
    Ok(table)
}

/// Game-thread tick pump for `PndmBridge`.
///
/// Called from `pndm-loader`'s tick observer next to `pump_net()`.  It does zero
/// Lua work when the bridge is disabled, idle, or no Lua pump callback is set.
pub fn pump_bridge() {
    if in_lua() {
        return;
    }
    let Some(host) = current_host() else {
        return;
    };
    let lua_pending = host.core.bridge_lua_pending.get();
    let has_core_pending = !host.core.bridge_pending.borrow().is_empty();
    if !lua_pending && !has_core_pending && !host.core.bridge.has_active_work() {
        return;
    }
    let pump_key = host.core.bridge_pump.borrow().clone();
    let Some(pump_key) = pump_key else {
        return;
    };
    if !bridge::has_budget() {
        return;
    }
    let mut messages = Vec::new();
    let mut drained_pending = false;
    if has_core_pending {
        // Each earlier polled message is delivered as one bounded item in the
        // current epoch; keep any remainder at the front of the FIFO.
        drained_pending = true;
        let mut pending = host.core.bridge_pending.borrow_mut();
        while let Some(message) = pending.pop_front() {
            if !bridge::spend_work(1) {
                pending.push_front(message);
                break;
            }
            let cost = 1u64.saturating_add(bridge::json_value_cost(&message.data));
            bridge::charge_work(cost);
            messages.push(message);
        }
    }
    if messages.is_empty() && !lua_pending && !drained_pending {
        messages = host.core.bridge.poll().messages;
    }
    if messages.is_empty() && !lua_pending {
        return;
    }
    if !bridge::has_budget() && !drained_pending {
        // Native poll spent the epoch on the message itself; keep the polled
        // batch in FIFO order for the next tick.
        let mut pending = host.core.bridge_pending.borrow_mut();
        for message in messages.into_iter().rev() {
            pending.push_front(message);
        }
        return;
    }
    let Ok(func) = host.lua.registry_value::<Function>(pump_key.as_ref()) else {
        let mut pending = host.core.bridge_pending.borrow_mut();
        for message in messages.into_iter().rev() {
            pending.push_front(message);
        }
        return;
    };
    let batch = bridge::BridgePollResult { messages };
    let Ok(table) = bridge_poll_to_lua(&host.lua, &batch) else {
        let mut pending = host.core.bridge_pending.borrow_mut();
        for message in batch.messages.into_iter().rev() {
            pending.push_front(message);
        }
        return;
    };
    // Invoke the Lua pump callback even when `messages` is empty: the Lua
    // router may have deferred handler work from an earlier tick and needs a
    // quiescent dispatch call.  The callback start is charged to the current
    // epoch; the first Lua handler start may consume the same positive
    // allowance atomically so tiny limits still make progress.
    let result = host.call_lua(func, vec![Value::Table(table)]);
    bridge::charge_work(1);
    if let Err(err) = result {
        host.core.log(format!("PndmBridge pump failed: {err}"));
    }
}

/// Set the per-tick bridge work allowance for the calling thread.
///
/// Tests inject small limits here; production keeps the default allowance.
pub fn set_bridge_budget_limit(limit: u64) {
    bridge::configure_budget_limit(limit);
}

fn net_bool_ok() -> MultiValue {
    MultiValue::from_vec(vec![Value::Boolean(true), Value::Nil])
}

fn net_bool_err(lua: &Lua, reason: &str) -> mlua::Result<MultiValue> {
    Ok(MultiValue::from_vec(vec![
        Value::Boolean(false),
        Value::String(lua.create_string(reason)?),
    ]))
}

fn net_nil_err(lua: &Lua, reason: &str) -> mlua::Result<MultiValue> {
    Ok(MultiValue::from_vec(vec![
        Value::Nil,
        Value::String(lua.create_string(reason)?),
    ]))
}

fn net_steam_id(value: &Value) -> Option<u64> {
    let parsed = match value {
        Value::String(s) => s.to_string_lossy().trim().parse::<u64>().ok(),
        Value::Integer(n) if *n > 0 => Some(*n as u64),
        Value::Number(n) if n.is_finite() && n.fract() == 0.0 && *n >= 1.0 => Some(*n as u64),
        _ => None,
    }?;
    (parsed != 0).then_some(parsed)
}

fn net_channel(value: &Value) -> Option<i32> {
    let n = match value {
        Value::Integer(n) => Some(*n),
        Value::Number(n) if n.is_finite() && n.fract() == 0.0 => Some(*n as i64),
        _ => None,
    }?;
    if (0..=65_535).contains(&n) {
        Some(n as i32)
    } else {
        None
    }
}

fn parse_channels_list(value: Option<Value>) -> Vec<i32> {
    let Some(Value::Table(table)) = value else {
        return vec![0];
    };
    let mut out = Vec::new();
    for v in table.sequence_values::<Value>().flatten() {
        if let Some(ch) = net_channel(&v) {
            if !out.contains(&ch) {
                out.push(ch);
            }
        }
    }
    if out.is_empty() {
        out.push(0);
    }
    out
}

fn parse_create_lobby_options(options: Option<Value>) -> Result<net::CreateLobbyOptions, String> {
    let mut parsed = net::CreateLobbyOptions::default();
    let table = match options {
        None | Some(Value::Nil) => return Ok(parsed),
        Some(Value::Table(t)) => t,
        Some(other) => {
            return Err(format!(
                "options must be a table, got {}",
                other.type_name()
            ))
        }
    };
    if let Some(kind) = table
        .get::<Option<String>>("type")
        .map_err(|err| err.to_string())?
    {
        parsed.lobby_type = net::LobbyType::parse(&kind)
            .ok_or_else(|| "type must be private, friends, public or invisible".to_string())?;
    }
    if let Some(max) = table
        .get::<Option<i64>>("maxMembers")
        .map_err(|err| err.to_string())?
    {
        if max < i64::from(net::MIN_LOBBY_MEMBERS) || max > i64::from(net::MAX_LOBBY_MEMBERS) {
            return Err(format!(
                "maxMembers must be between {} and {}",
                net::MIN_LOBBY_MEMBERS,
                net::MAX_LOBBY_MEMBERS
            ));
        }
        parsed.max_members = max as u32;
    }
    Ok(parsed)
}

fn parse_send_options(options: Option<Value>) -> Result<net::SendOptions, String> {
    let mut parsed = net::SendOptions::default();
    let table = match options {
        None | Some(Value::Nil) => return Ok(parsed),
        Some(Value::Table(t)) => t,
        Some(other) => {
            return Err(format!(
                "options must be a table, got {}",
                other.type_name()
            ))
        }
    };
    if let Some(reliable) = table
        .get::<Option<bool>>("reliable")
        .map_err(|err| err.to_string())?
    {
        parsed.reliable = reliable;
    }
    if let Some(no_nagle) = table
        .get::<Option<bool>>("noNagle")
        .map_err(|err| err.to_string())?
    {
        parsed.no_nagle = no_nagle;
    }
    if let Some(no_delay) = table
        .get::<Option<bool>>("noDelay")
        .map_err(|err| err.to_string())?
    {
        parsed.no_delay = no_delay;
    }
    Ok(parsed)
}

fn net_status_to_lua(lua: &Lua, status: &net::NetStatus) -> mlua::Result<Table> {
    let tbl = lua.create_table()?;
    tbl.set("available", status.available)?;
    if let Some(reason) = &status.reason {
        tbl.set("reason", reason.as_str())?;
    }
    tbl.set("dllLoaded", status.dll_loaded)?;
    tbl.set("pipeActive", status.pipe_active)?;
    tbl.set("loggedOn", status.logged_on)?;
    if let Some(id) = status.steam_id {
        tbl.set("steamId", id.to_string())?;
    }
    if let Some(name) = &status.persona_name {
        tbl.set("personaName", name.as_str())?;
    }
    if let Some(app_id) = status.app_id {
        tbl.set("appId", i64::from(app_id))?;
    }
    if let Some(lobby) = status.lobby_id {
        tbl.set("lobbyId", lobby.to_string())?;
    }
    tbl.set("overlayEnabled", status.overlay_enabled)?;
    if let Some(relay) = status.relay_status {
        tbl.set("relayStatus", i64::from(relay))?;
    }
    Ok(tbl)
}

fn poll_result_to_lua(lua: &Lua, res: &net::PollResult) -> mlua::Result<Table> {
    let root = lua.create_table()?;
    let events = lua.create_table()?;
    for (idx, ev) in res.events.iter().enumerate() {
        let row = lua.create_table()?;
        match ev {
            net::NetEvent::LobbyCreated {
                ok,
                lobby_id,
                owner_id,
                result,
                reason,
            } => {
                row.set("type", "lobbyCreated")?;
                row.set("ok", *ok)?;
                if let Some(id) = lobby_id {
                    row.set("lobbyId", id.to_string())?;
                }
                if let Some(id) = owner_id {
                    row.set("ownerId", id.to_string())?;
                }
                row.set("result", i64::from(*result))?;
                if let Some(r) = reason {
                    row.set("reason", r.as_str())?;
                }
            }
            net::NetEvent::LobbyJoined {
                ok,
                lobby_id,
                owner_id,
                locked,
                response,
                reason,
            } => {
                row.set("type", "lobbyJoined")?;
                row.set("ok", *ok)?;
                if let Some(id) = lobby_id {
                    row.set("lobbyId", id.to_string())?;
                }
                if let Some(id) = owner_id {
                    row.set("ownerId", id.to_string())?;
                }
                row.set("locked", *locked)?;
                row.set("response", i64::from(*response))?;
                if let Some(r) = reason {
                    row.set("reason", r.as_str())?;
                }
            }
            net::NetEvent::MemberJoined {
                lobby_id,
                member_id,
                name,
            } => {
                row.set("type", "memberJoined")?;
                row.set("lobbyId", lobby_id.to_string())?;
                row.set("memberId", member_id.to_string())?;
                row.set("name", name.as_str())?;
            }
            net::NetEvent::MemberLeft {
                lobby_id,
                member_id,
                name,
            } => {
                row.set("type", "memberLeft")?;
                row.set("lobbyId", lobby_id.to_string())?;
                row.set("memberId", member_id.to_string())?;
                row.set("name", name.as_str())?;
            }
            net::NetEvent::LobbyDataUpdated {
                lobby_id,
                key,
                value,
            } => {
                row.set("type", "lobbyDataUpdated")?;
                row.set("lobbyId", lobby_id.to_string())?;
                if let Some(k) = key {
                    row.set("key", k.as_str())?;
                }
                if let Some(v) = value {
                    row.set("value", v.as_str())?;
                }
            }
            net::NetEvent::SessionFailed { peer_id, reason } => {
                row.set("type", "sessionFailed")?;
                row.set("peerId", peer_id.to_string())?;
                row.set("reason", reason.as_str())?;
            }
        }
        events.set(idx + 1, row)?;
    }

    let messages = lua.create_table()?;
    for (idx, msg) in res.messages.iter().enumerate() {
        let row = lua.create_table()?;
        row.set("peerId", msg.peer_id.to_string())?;
        row.set("channel", i64::from(msg.channel))?;
        row.set("payload", lua.create_string(&msg.payload)?)?;
        row.set("reliable", msg.reliable)?;
        row.set("receivedUsec", msg.received_usec)?;
        messages.set(idx + 1, row)?;
    }

    root.set("events", events)?;
    root.set("messages", messages)?;
    Ok(root)
}

// ---------------------------------------------------------------------------
// Public lifecycle and dispatch entry points
// ---------------------------------------------------------------------------

/// Create, install and run the native Lua host for a discovery result.
///
/// Lua errors are logged and returned so the loader can report them in its log
/// and Mods menu; they are never allowed to escape into an engine frame.
pub fn start(
    backend: Box<dyn Backend>,
    services: std::sync::Arc<dyn Services>,
    logger: std::sync::Arc<dyn Logger>,
    paths: &LoaderPaths,
    discovery: &DiscoverResult,
) -> Result<(), String> {
    start_prepared(backend, services, logger, paths, discovery, startup::Sources::default())
}

/// Start on the game thread using sources read by the loader worker.
pub fn start_prepared(
    backend: Box<dyn Backend>,
    services: std::sync::Arc<dyn Services>,
    logger: std::sync::Arc<dyn Logger>,
    paths: &LoaderPaths,
    discovery: &DiscoverResult,
    sources: startup::Sources,
) -> Result<(), String> {
    let discovery = match discovery {
        DiscoverResult::Enabled(discovery) => discovery,
        DiscoverResult::ScriptMissing(path) => {
            return Err(format!("native Lua script missing: {}", path.display()))
        }
    };

    let host = Rc::new(LuaHost::new(backend, services, logger)?);
    host.set_paths(paths)?;
    host.set_package_path(&discovery.scripts_dir)?;
    install_shared(host.clone())?;
    sources.during(host.lua(), || host.run_file(&discovery.main_script))
        .map_err(|err| err.to_string())?
}

/// Install an already-created host for dispatch.  Only one host can own the
/// game thread's Lua state.
pub fn install(host: LuaHost) -> Result<(), String> {
    install_shared(Rc::new(host))
}

fn install_shared(host: Rc<LuaHost>) -> Result<(), String> {
    HOST.with(|slot| {
        if slot.borrow().is_some() {
            return Err("a Lua host is already installed on this thread".to_string());
        }
        *slot.borrow_mut() = Some(host);
        Ok(())
    })
}

/// Is a host installed on the current thread?
pub fn is_active() -> bool {
    HOST.with(|slot| slot.borrow().is_some())
}

/// Drop the host (used by the loader's kill switch and tests).
pub fn shutdown() {
    HOST.with(|slot| {
        slot.borrow_mut().take();
    });
}

fn with_host<R>(f: impl FnOnce(&LuaHost) -> R) -> Option<R> {
    HOST.with(|slot| slot.borrow().as_ref().map(|host| f(host)))
}

/// Run a queued game-thread job.  Returns `false` when the host is gone.
pub fn dispatch_job(id: u64) -> bool {
    if in_lua() {
        defer(Box::new(move || {
            let _ = dispatch_job(id);
        }));
        return true;
    }
    let source = with_host(|host| host.core.callback_source(id))
        .flatten()
        .unwrap_or_else(|| "?".to_string());
    let started = pndm_hook::perf::now_nanos();
    let ran = dispatch_callback(id, Vec::new(), true, "ExecuteInGameThread").is_some();
    let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
    pndm_hook::perf::record_entry(pndm_hook::perf::EntryKind::Job, elapsed);
    pndm_hook::perf::record_op("queue.job", &[&source], elapsed);
    ran
}

/// Run a one-shot delayed callback.
pub fn dispatch_delay(id: u64) -> bool {
    if in_lua() {
        defer(Box::new(move || {
            let _ = dispatch_delay(id);
        }));
        return true;
    }
    let started = pndm_hook::perf::now_nanos();
    let source = with_host(|host| host.core.callback_source(id))
        .flatten()
        .unwrap_or_else(|| "?".to_string());
    let ran = dispatch_callback(id, Vec::new(), true, "ExecuteWithDelay").is_some();
    let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
    pndm_hook::perf::record_entry(pndm_hook::perf::EntryKind::Timer, elapsed);
    pndm_hook::perf::record_op("queue.delay", &[&source], elapsed);
    ran
}

/// Run one loop iteration.
///
/// The return value follows `pndm_hook::timers`: `true` means "keep looping".
/// The Lua side keeps the established convention (returning `true` stops the
/// loop).
pub fn dispatch_loop(id: u64) -> bool {
    if in_lua() {
        // The timer keeps running; if the deferred callback asks to stop, it
        // removes the callback and the next iteration returns `false`.
        defer(Box::new(move || {
            let _ = dispatch_loop(id);
        }));
        return true;
    }
    let started = pndm_hook::perf::now_nanos();
    let source = with_host(|host| host.core.callback_source(id))
        .flatten()
        .unwrap_or_else(|| "?".to_string());
    let Some(stop) = dispatch_callback(id, Vec::new(), false, "LoopAsync") else {
        return false;
    };
    let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
    pndm_hook::perf::record_entry(pndm_hook::perf::EntryKind::Timer, elapsed);
    pndm_hook::perf::record_op("queue.loop", &[&source], elapsed);
    if stop {
        with_host(|host| host.core.remove_callback(&host.lua, id));
        false
    } else {
        true
    }
}

/// Run a key-bind callback.
pub fn dispatch_key(id: u64) -> bool {
    if in_lua() {
        defer(Box::new(move || {
            let _ = dispatch_key(id);
        }));
        return true;
    }
    let started = pndm_hook::perf::now_nanos();
    let source = with_host(|host| host.core.callback_source(id))
        .flatten()
        .unwrap_or_else(|| "?".to_string());
    let ran = dispatch_callback(id, Vec::new(), false, "key bind").is_some();
    let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
    pndm_hook::perf::record_entry(pndm_hook::perf::EntryKind::Keybind, elapsed);
    pndm_hook::perf::record_op("lua.key", &[&source], elapsed);
    ran
}

/// Run a new-object notification with the object handle.
pub fn dispatch_notify(id: u64, object: Obj) -> bool {
    if in_lua() {
        let Some(host) = current_host() else {
            return false;
        };
        let handle = match capture(&host.core, object) {
            Ok(h) => h,
            Err(e) => {
                host.core.log(e);
                return false;
            }
        };
        defer(Box::new(move || match handle() {
            Ok(o) => {
                let _ = dispatch_notify(id, o);
            }
            Err(e) => host.core.log(e),
        }));
        return true;
    }
    let started = pndm_hook::perf::now_nanos();
    let source = with_host(|host| host.core.callback_source(id))
        .flatten()
        .unwrap_or_else(|| "?".to_string());
    let ran = dispatch_object_callback(id, object, "NotifyOnNewObject").is_some();
    let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
    pndm_hook::perf::record_entry(pndm_hook::perf::EntryKind::Notify, elapsed);
    pndm_hook::perf::record_op("lua.notify", &[&source], elapsed);
    ran
}

/// A hook call captured while Lua is active, so it can run after the outer Lua
/// entry returns.  Parameter writes cannot reach the engine after the original
/// function has already returned; they are reported instead of being silently
/// lost.
struct HookSnapshot {
    object: Handle,
    params: Vec<(ParamInfo, Snapshot)>,
}

/// Run a pre/post hook callback.
///
/// Hook parameters are exposed as `RemoteUnrealParam`-style userdata.  A
/// `:set(value)` is written back through [`HookParamAccess::write_param`] after
/// the Lua callback returns successfully, so a mod can edit `this`/params the
/// same way the standard hook parameter API allows.
///
/// An extra `HookContext` userdata is appended after the last parameter (so
/// existing `function(self, param)` callbacks keep working).  It exposes
/// `:skip()`, `:setReturn(value)` and `:getReturn()`; see [`HookCtxUserdata`].
///
/// If this hook fired from an engine call made by Lua, it cannot run inline:
/// the outer Lua call (and possibly an engine lock) is still active.  It is
/// snapshotted and queued until that outermost Lua entry returns.
pub fn dispatch_hook(id: u64, context: &dyn HookParamAccess) -> Result<(), String> {
    if in_lua() {
        let host = current_host().ok_or("no Lua host")?;
        let snapshot = HookSnapshot {
            object: capture(&host.core, context.object())?,
            params: context
                .params()
                .into_iter()
                .map(|(i, v)| Ok((i, v.retain(&host.core)?)))
                .collect::<Result<_, String>>()?,
        };
        defer(Box::new(move || {
            if let Err(err) = dispatch_hook_snapshot(id, &snapshot) {
                if let Some(host) = current_host() {
                    host.core.log(format!("hook callback {id} failed: {err}"));
                }
            }
        }));
        return Ok(());
    }
    dispatch_hook_now(id, context)
}

fn dispatch_hook_now(id: u64, context: &dyn HookParamAccess) -> Result<(), String> {
    let Some(host) = current_host() else {
        return Err("no Lua host is installed on this thread".to_string());
    };
    let Some(key) = host.core.callback(id) else {
        return Ok(());
    };
    let function: Function = host
        .lua
        .registry_value(key.as_ref())
        .map_err(|err| format!("hook callback {id} unavailable: {err}"))?;

    let object = new_object(&host.lua, &host.core, context.object())
        .map_err(|err| format!("cannot build hook context object: {err}"))?;
    let params = context
        .params()
        .into_iter()
        .map(|(i, v)| Ok((i, v.retain(&host.core)?)))
        .collect::<Result<Vec<_>, String>>()?;
    let mut states = Vec::with_capacity(params.len());
    let mut args = Vec::with_capacity(params.len() + 2);
    args.push(object);
    for (index, (info, value)) in params.into_iter().enumerate() {
        let state = Rc::new(RefCell::new(HookParamState {
            index,
            info,
            value,
            dirty: None,
        }));
        args.push(Value::UserData(
            host.lua
                .create_userdata(ParamUserdata {
                    core: host.core.clone(),
                    source: ParamSource::Hook(state.clone()),
                })
                .map_err(|err| format!("cannot build hook parameter: {err}"))?,
        ));
        states.push(state);
    }
    let hook_context = Rc::new(HookCtxState {
        return_value: RefCell::new(
            context
                .return_value()
                .map(|v| v.retain(&host.core))
                .transpose()?,
        ),
        return_set: Cell::new(false),
        skip: Cell::new(false),
        pre: context.is_pre(),
    });
    args.push(Value::UserData(
        host.lua
            .create_userdata(HookCtxUserdata {
                core: host.core.clone(),
                state: hook_context.clone(),
            })
            .map_err(|err| format!("cannot build hook context: {err}"))?,
    ));

    let started = pndm_hook::perf::now_nanos();
    let result = host.call_callback(host.core.callback_mod(id), function, args);
    pndm_hook::perf::record_entry(
        pndm_hook::perf::EntryKind::Hook,
        pndm_hook::perf::now_nanos().saturating_sub(started),
    );
    match result {
        Ok(_) => {
            for state in states {
                let state = state.borrow();
                if let Some(value) = &state.dirty {
                    if let Err(err) = context.write_param(state.index, &value.resolve()?) {
                        host.core.log(format!(
                            "hook callback {id}: cannot write parameter {}: {err}",
                            state.info.name.as_deref().unwrap_or("#")
                        ));
                    }
                }
            }
            if hook_context.return_set.get() {
                if let Some(value) = hook_context.return_value.borrow().clone() {
                    match context.write_return(&value.resolve()?) {
                        // A pre callback that synthesises the return value must
                        // also stop the original from overwriting it.
                        Ok(()) if context.is_pre() => context.skip_original(),
                        Ok(()) => {}
                        Err(err) => host
                            .core
                            .log(format!("hook callback {id}: cannot write return: {err}")),
                    }
                }
            }
            if hook_context.skip.get() {
                context.skip_original();
            }
            Ok(())
        }
        Err(err) => {
            host.core.log(format!("hook callback {id} failed: {err}"));
            Ok(())
        }
    }
}

fn dispatch_hook_snapshot(id: u64, snapshot: &HookSnapshot) -> Result<(), String> {
    let Some(host) = current_host() else {
        return Err("no Lua host is installed on this thread".to_string());
    };
    let Some(key) = host.core.callback(id) else {
        return Ok(());
    };
    let function: Function = host
        .lua
        .registry_value(key.as_ref())
        .map_err(|err| format!("hook callback {id} unavailable: {err}"))?;

    let object = new_object(&host.lua, &host.core, (snapshot.object)()?)
        .map_err(|err| format!("cannot build hook context object: {err}"))?;
    let mut states = Vec::with_capacity(snapshot.params.len());
    let mut args = Vec::with_capacity(snapshot.params.len() + 2);
    args.push(object);
    for (index, (info, value)) in snapshot.params.iter().cloned().enumerate() {
        let state = Rc::new(RefCell::new(HookParamState {
            index,
            info,
            value,
            dirty: None,
        }));
        args.push(Value::UserData(
            host.lua
                .create_userdata(ParamUserdata {
                    core: host.core.clone(),
                    source: ParamSource::Hook(state.clone()),
                })
                .map_err(|err| format!("cannot build hook parameter: {err}"))?,
        ));
        states.push(state);
    }
    // The original call has already returned, so skip/setReturn cannot take
    // effect; the context is still passed so such callbacks do not error.
    let hook_context = Rc::new(HookCtxState {
        return_value: RefCell::new(None),
        return_set: Cell::new(false),
        skip: Cell::new(false),
        pre: false,
    });
    args.push(Value::UserData(
        host.lua
            .create_userdata(HookCtxUserdata {
                core: host.core.clone(),
                state: hook_context.clone(),
            })
            .map_err(|err| format!("cannot build hook context: {err}"))?,
    ));

    let started = pndm_hook::perf::now_nanos();
    let result = host.call_callback(host.core.callback_mod(id), function, args);
    pndm_hook::perf::record_entry(
        pndm_hook::perf::EntryKind::Hook,
        pndm_hook::perf::now_nanos().saturating_sub(started),
    );
    if let Err(err) = result {
        host.core.log(format!("hook callback {id} failed: {err}"));
        return Ok(());
    }
    for state in states {
        let state = state.borrow();
        if state.dirty.is_some() {
            host.core.log(format!(
                "hook callback {id}: deferred write to parameter {} was not applied",
                state.info.name.as_deref().unwrap_or("#")
            ));
        }
    }
    if hook_context.skip.get() || hook_context.return_set.get() {
        host.core.log(format!(
            "hook callback {id}: deferred skip/setReturn was not applied"
        ));
    }
    Ok(())
}

/// Run a script-delegate callback with the delegate's parameters.
///
/// The parameter block belongs to the delegate's signature function and is
/// already described by `context`; the helper object is internal and is not
/// exposed to the mod.  A `:set(value)` writes back into the engine block just
/// like a hook parameter.
pub fn dispatch_delegate(id: u64, context: &dyn HookParamAccess) -> Result<(), String> {
    let Some(host) = current_host() else {
        return Err("no Lua host is installed on this thread".to_string());
    };
    let Some(key) = host.core.callback(id) else {
        return Ok(());
    };
    let function: Function = host
        .lua
        .registry_value(key.as_ref())
        .map_err(|err| format!("delegate callback {id} unavailable: {err}"))?;

    let params = context
        .params()
        .into_iter()
        .map(|(i, v)| Ok((i, v.retain(&host.core)?)))
        .collect::<Result<Vec<_>, String>>()?;
    let mut states = Vec::with_capacity(params.len());
    let mut args = Vec::with_capacity(params.len());
    for (index, (info, value)) in params.into_iter().enumerate() {
        let state = Rc::new(RefCell::new(HookParamState {
            index,
            info,
            value,
            dirty: None,
        }));
        args.push(Value::UserData(
            host.lua
                .create_userdata(ParamUserdata {
                    core: host.core.clone(),
                    source: ParamSource::Hook(state.clone()),
                })
                .map_err(|err| format!("cannot build delegate parameter: {err}"))?,
        ));
        states.push(state);
    }

    let result = match host.call_callback(host.core.callback_mod(id), function, args) {
        Ok(_) => {
            for state in states {
                let state = state.borrow();
                if let Some(value) = &state.dirty {
                    if let Err(err) = context.write_param(state.index, &value.resolve()?) {
                        host.core.log(format!(
                            "delegate callback {id}: cannot write parameter {}: {err}",
                            state.info.name.as_deref().unwrap_or("#")
                        ));
                    }
                }
            }
            Ok(())
        }
        Err(err) => {
            host.core
                .log(format!("delegate callback {id} failed: {err}"));
            Ok(())
        }
    };
    result
}

fn current_host() -> Option<Rc<LuaHost>> {
    HOST.with(|slot| slot.borrow().as_ref().cloned())
}

fn dispatch_callback(id: u64, args: Vec<Value>, one_shot: bool, label: &str) -> Option<bool> {
    let host = current_host()?;
    let owner = host.core.callback_mod(id);
    let key = if one_shot {
        host.core.take_callback(id)?
    } else {
        host.core.callback(id)?
    };
    let function_res: mlua::Result<Function> = host.lua.registry_value(key.as_ref());
    if one_shot {
        match Rc::try_unwrap(key) {
            Ok(raw_key) => {
                let _ = host.lua.remove_registry_value(raw_key);
            }
            Err(shared_key) => {
                drop(shared_key);
                host.lua.expire_registry_values();
            }
        }
    } else {
        drop(key);
    }
    let function = match function_res {
        Ok(function) => function,
        Err(err) => {
            host.core
                .log(format!("{label} callback {id} unavailable: {err}"));
            return None;
        }
    };
    let result = match host.call_callback(owner, function, args) {
        Ok(values) => Some(
            values
                .first()
                .is_some_and(|value| matches!(value, Value::Boolean(true))),
        ),
        Err(err) => {
            host.core
                .log(format!("{label} callback {id} failed: {err}"));
            None
        }
    };
    result
}

fn dispatch_object_callback(id: u64, object: Obj, label: &str) -> Option<bool> {
    let host = current_host()?;
    let value = match new_object(&host.lua, &host.core, object) {
        Ok(value) => value,
        Err(err) => {
            host.core
                .log(format!("{label} callback {id}: cannot build object: {err}"));
            return None;
        }
    };
    dispatch_callback(id, vec![value], false, label)
}

// ---------------------------------------------------------------------------
// BValue <-> Lua
// ---------------------------------------------------------------------------

fn bvalue_to_lua(
    lua: &Lua,
    core: &Rc<Core>,
    value: BValue,
    reference: Option<&ValueRef>,
) -> mlua::Result<Value> {
    Ok(match value {
        BValue::Nil => Value::Nil,
        BValue::Bool(value) => Value::Boolean(value),
        BValue::Int(value) => Value::Integer(value),
        BValue::UInt(value) => {
            if value <= i64::MAX as u64 {
                Value::Integer(value as i64)
            } else {
                Value::Number(value as f64)
            }
        }
        BValue::Float(value) => Value::Number(value),
        BValue::Str(value) => Value::String(lua.create_string(&value)?),
        // FName properties behave like strings in the existing scripts
        // (`d.DrinkID == id`).  The explicit `FName(str)` constructor still
        // returns a userdata with `:ToString()`.
        BValue::Name(value) => Value::String(lua.create_string(&value)?),
        BValue::Text(value) => Value::UserData(lua.create_userdata(TextValue { text: value })?),
        // A null soft reference reads as `nil` (like a null object), otherwise
        // as a userdata that renders its path and can resolve/load the asset.
        BValue::SoftObject(path) => {
            if path.is_empty() {
                Value::Nil
            } else {
                Value::UserData(lua.create_userdata(SoftObjectUserdata {
                    core: Rc::clone(core),
                    path,
                })?)
            }
        }
        BValue::Object(object) => {
            if object == 0 {
                Value::Nil
            } else {
                new_object(lua, core, object)?
            }
        }
        BValue::ArrayRef => match reference {
            Some(reference) => array_userdata(
                lua,
                core,
                ArrayStore::Live(retain_location(core, reference)?),
            )?,
            None => Value::Nil,
        },
        BValue::StructRef => match reference {
            Some(reference) => struct_userdata(
                lua,
                core,
                StructStore::Live(retain_location(core, reference)?),
            )?,
            None => Value::Nil,
        },
        BValue::StructSource(reference) => struct_userdata(
            lua,
            core,
            StructStore::Live(retain_location(core, &reference)?),
        )?,
        BValue::MapRef => match reference {
            Some(reference) => {
                map_userdata(lua, core, MapStore::Live(retain_location(core, reference)?))?
            }
            None => Value::Nil,
        },
        BValue::SetRef => match reference {
            Some(reference) => {
                set_userdata(lua, core, SetStore::Live(retain_location(core, reference)?))?
            }
            None => Value::Nil,
        },
        BValue::DelegateRef | BValue::MulticastDelegateRef => match reference {
            Some(reference) => delegate_userdata(lua, core, reference.clone())?,
            None => Value::Nil,
        },
        BValue::Array(items) => array_userdata(
            lua,
            core,
            ArrayStore::Detached(Rc::new(RefCell::new(
                items
                    .iter()
                    .map(|v| v.retain(core))
                    .collect::<Result<_, String>>()
                    .map_err(runtime)?,
            ))),
        )?,
        BValue::Struct(fields) => struct_userdata(
            lua,
            core,
            StructStore::Detached(Rc::new(RefCell::new(
                fields
                    .iter()
                    .map(|(k, v)| Ok((k.clone(), v.retain(core)?)))
                    .collect::<Result<_, String>>()
                    .map_err(runtime)?,
            ))),
        )?,
        BValue::Map(entries) => map_userdata(
            lua,
            core,
            MapStore::Detached(Rc::new(RefCell::new(
                entries
                    .iter()
                    .map(|(k, v)| Ok((k.retain(core)?, v.retain(core)?)))
                    .collect::<Result<_, String>>()
                    .map_err(runtime)?,
            ))),
        )?,
        BValue::Set(items) => set_userdata(
            lua,
            core,
            SetStore::Detached(Rc::new(RefCell::new(
                items
                    .iter()
                    .map(|v| v.retain(core))
                    .collect::<Result<_, String>>()
                    .map_err(runtime)?,
            ))),
        )?,
        BValue::Unsupported(_) => Value::Nil,
        BValue::Raw(bytes) => Value::String(lua.create_string(&bytes)?),
    })
}

fn lua_to_bvalue(value: &Value) -> Result<BValue, String> {
    Ok(match value {
        Value::Nil => BValue::Nil,
        Value::Boolean(value) => BValue::Bool(*value),
        Value::Integer(value) => BValue::Int(*value),
        Value::Number(value) => BValue::Float(*value),
        Value::String(value) => BValue::Str(
            value
                .to_str()
                .map_err(|err| format!("string is not UTF-8: {err}"))?
                .to_string(),
        ),
        Value::UserData(userdata) => {
            if userdata.is::<ObjectUserdata>() {
                let object = userdata
                    .borrow::<ObjectUserdata>()
                    .map_err(|err| err.to_string())?;
                BValue::Object((object.object)()?)
            } else if userdata.is::<NameValue>() {
                BValue::Name(
                    userdata
                        .borrow::<NameValue>()
                        .map_err(|err| err.to_string())?
                        .name
                        .clone(),
                )
            } else if userdata.is::<TextValue>() {
                BValue::Text(
                    userdata
                        .borrow::<TextValue>()
                        .map_err(|err| err.to_string())?
                        .text
                        .clone(),
                )
            } else if userdata.is::<SoftObjectUserdata>() {
                BValue::SoftObject(
                    userdata
                        .borrow::<SoftObjectUserdata>()
                        .map_err(|err| err.to_string())?
                        .path
                        .clone(),
                )
            } else if userdata.is::<ArrayUserdata>() {
                let array = userdata
                    .borrow::<ArrayUserdata>()
                    .map_err(|err| err.to_string())?;
                BValue::Array(array.snapshot()?)
            } else if userdata.is::<StructUserdata>() {
                let structure = userdata
                    .borrow::<StructUserdata>()
                    .map_err(|err| err.to_string())?;
                match &structure.store {
                    StructStore::Live(reference) => BValue::StructSource(reference.resolve()?),
                    StructStore::Detached(fields) => {
                        Snapshot::Struct(fields.borrow().clone()).resolve()?
                    }
                }
            } else if userdata.is::<MapUserdata>() {
                let map = userdata
                    .borrow::<MapUserdata>()
                    .map_err(|err| err.to_string())?;
                BValue::Map(map.snapshot()?)
            } else if userdata.is::<SetUserdata>() {
                let set = userdata
                    .borrow::<SetUserdata>()
                    .map_err(|err| err.to_string())?;
                BValue::Set(set.snapshot()?)
            } else if userdata.is::<ParamUserdata>() {
                userdata
                    .borrow::<ParamUserdata>()
                    .map_err(|err| err.to_string())?
                    .get_bvalue()?
            } else if userdata.is::<DelegateUserdata>() {
                BValue::Unsupported("delegate".to_string())
            } else {
                BValue::Unsupported("userdata".to_string())
            }
        }
        Value::Table(table) => table_to_bvalue(table)?,
        other => BValue::Unsupported(other.type_name().to_string()),
    })
}

fn table_to_bvalue(table: &Table) -> Result<BValue, String> {
    let len = table.raw_len();
    if len > 0 {
        let mut items = Vec::with_capacity(len);
        for index in 1..=len {
            let value: Value = table
                .raw_get(index)
                .map_err(|err| format!("cannot read array item {index}: {err}"))?;
            items.push(lua_to_bvalue(&value)?);
        }
        return Ok(BValue::Array(items));
    }

    let mut fields = Vec::new();
    for pair in table.clone().pairs::<Value, Value>() {
        let (key, value) = pair.map_err(|err| format!("cannot read table entry: {err}"))?;
        let key = value_to_string(&key).map_err(|e| e.to_string())?;
        fields.push((key, lua_to_bvalue(&value)?));
    }
    Ok(BValue::Struct(fields))
}

fn new_object(lua: &Lua, core: &Rc<Core>, object: Obj) -> mlua::Result<Value> {
    Ok(Value::UserData(lua.create_userdata(ObjectUserdata {
        core: core.clone(),
        object: capture(core, object).map_err(runtime)?,
    })?))
}

fn object_value(
    lua: &Lua,
    core: &Rc<Core>,
    object: Option<Obj>,
) -> mlua::Result<Value> {
    match object {
        Some(object) if object != 0 => new_object(lua, core, object),
        _ => Ok(Value::Nil),
    }
}

fn array_userdata(
    lua: &Lua,
    core: &Rc<Core>,
    store: ArrayStore,
) -> mlua::Result<Value> {
    Ok(Value::UserData(lua.create_userdata(ArrayUserdata {
        core: core.clone(),
        store,
    })?))
}

fn struct_userdata(
    lua: &Lua,
    core: &Rc<Core>,
    store: StructStore,
) -> mlua::Result<Value> {
    Ok(Value::UserData(lua.create_userdata(StructUserdata {
        core: core.clone(),
        store,
    })?))
}

fn map_userdata(
    lua: &Lua,
    core: &Rc<Core>,
    store: MapStore,
) -> mlua::Result<Value> {
    Ok(Value::UserData(lua.create_userdata(MapUserdata {
        core: core.clone(),
        store,
    })?))
}

fn set_userdata(
    lua: &Lua,
    core: &Rc<Core>,
    store: SetStore,
) -> mlua::Result<Value> {
    Ok(Value::UserData(lua.create_userdata(SetUserdata {
        core: core.clone(),
        store,
    })?))
}

fn delegate_userdata(lua: &Lua, core: &Rc<Core>, reference: ValueRef) -> mlua::Result<Value> {
    Ok(Value::UserData(lua.create_userdata(DelegateUserdata {
        core: core.clone(),
        reference: retain_location(core, &reference)?,
    })?))
}

fn runtime(message: impl Into<String>) -> mlua::Error {
    mlua::Error::runtime(message.into())
}

/// Capture `<file>:<line>` for a Lua function with `debug.getinfo`.
///
/// Called once per callback registration, never on a hot path.  Failures (C
/// functions, a stripped debug library) degrade to `?` instead of erroring.
fn function_source(lua: &Lua, function: &Function) -> String {
    let fallback = || "?".to_string();
    let Ok(globals) = lua.globals().get::<Table>("debug") else {
        return fallback();
    };
    let Ok(getinfo) = globals.get::<Function>("getinfo") else {
        return fallback();
    };
    let Ok(info) = getinfo.call::<Table>((function.clone(), "S")) else {
        return fallback();
    };
    let source: String = info.get("short_src").unwrap_or_else(|_| "?".to_string());
    let line: i64 = info.get("linedefined").unwrap_or(-1);
    if line >= 0 {
        format!("{source}:{line}")
    } else {
        source
    }
}

/// Run one Lua->engine operation and report it when it takes too long.
///
/// The timer is two `QueryPerformanceCounter` reads; the profiler allocates
/// only when the operation exceeds the 5 ms slow-call threshold, or once per
/// distinct operation per second while `<Win64>/PandemoniumLoader/perf` exists.
fn timed<T>(op: &str, name: &str, operation: impl FnOnce() -> T) -> T {
    let started = pndm_hook::perf::now_nanos();
    let result = operation();
    let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
    pndm_hook::perf::record_slow_call(op, name, elapsed);
    pndm_hook::perf::record_op(op, &[name], elapsed);
    result
}

/// [`timed`] with a `class.member` (or caller-chosen separator) label.
///
/// The class name is resolved only while the attribution marker exists, so a
/// normal session pays nothing for it.
fn timed_member<T>(
    op: &str,
    core: &Core,
    object: Obj,
    name: &str,
    separator: char,
    operation: impl FnOnce() -> T,
) -> T {
    let class = if pndm_hook::perf::enabled() {
        core.backend.class_name(object)
    } else {
        None
    };
    let started = pndm_hook::perf::now_nanos();
    let result = operation();
    let elapsed = pndm_hook::perf::now_nanos().saturating_sub(started);
    pndm_hook::perf::record_slow_call(op, name, elapsed);
    match class {
        Some(class) => pndm_hook::perf::record_op_sep(op, &[&class, name], separator, elapsed),
        None => pndm_hook::perf::record_op(op, &[name], elapsed),
    }
    result
}

fn millis(value: f64) -> u64 {
    if value.is_finite() && value > 0.0 {
        value.min(u64::MAX as f64) as u64
    } else {
        0
    }
}

fn path_for_lua(path: &Path) -> String {
    path.to_string_lossy().replace('\\', "/")
}

fn value_to_string(value: &Value) -> mlua::Result<String> {
    Ok(match value {
        Value::Nil => "nil".to_string(),
        Value::Boolean(value) => value.to_string(),
        Value::Integer(value) => value.to_string(),
        Value::Number(value) => value.to_string(),
        Value::String(value) => value
            .to_str()
            .map(|text| text.to_string())
            .unwrap_or_default(),
        Value::UserData(userdata) => {
            if let Ok(name) = userdata.borrow::<NameValue>() {
                name.name.clone()
            } else if let Ok(text) = userdata.borrow::<TextValue>() {
                text.text.clone()
            } else if let Ok(soft) = userdata.borrow::<SoftObjectUserdata>() {
                soft.path.clone()
            } else {
                value.to_string()?
            }
        }
        _ => value.to_string()?,
    })
}

fn value_text(value: &Value) -> mlua::Result<String> {
    if matches!(value, Value::Nil) {
        Ok(String::new())
    } else {
        value_to_string(value)
    }
}

fn value_string(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => text.to_str().ok().map(|text| text.to_string()),
        Value::UserData(userdata) => {
            if let Ok(name) = userdata.borrow::<NameValue>() {
                Some(name.name.clone())
            } else if let Ok(text) = userdata.borrow::<TextValue>() {
                Some(text.text.clone())
            } else if let Ok(soft) = userdata.borrow::<SoftObjectUserdata>() {
                Some(soft.path.clone())
            } else {
                None
            }
        }
        _ => None,
    }
}

fn value_name(value: &Value) -> mlua::Result<Option<String>> {
    if matches!(value, Value::Nil) {
        Ok(None)
    } else {
        value_to_string(value).map(Some)
    }
}

fn object_handle(value: &Value) -> Option<Handle> {
    let Value::UserData(ud) = value else {
        return None;
    };
    ud.borrow::<ObjectUserdata>().ok().map(|o| o.object.clone())
}

fn value_object(value: &Value) -> mlua::Result<Option<Obj>> {
    object_handle(value)
        .map(|h| h())
        .transpose()
        .map_err(runtime)
}

fn lua_nil_error(lua: &Lua, message: impl AsRef<str>) -> mlua::Result<MultiValue> {
    Ok(MultiValue::from_vec(vec![
        Value::Nil,
        Value::String(lua.create_string(message.as_ref())?),
    ]))
}

/// Parse the `opts` table accepted by `ReplaceReferences`.
fn reference_options_from_lua(table: Option<Table>) -> mlua::Result<ReferenceOptions> {
    let mut options = ReferenceOptions::default();
    let Some(table) = table else {
        return Ok(options);
    };
    match table.get::<Value>("classFilter")? {
        Value::Nil => {}
        Value::String(filter) => options.class_filter.push(filter.to_str()?.to_string()),
        Value::Table(list) => {
            for value in list.sequence_values::<String>() {
                options.class_filter.push(value?);
            }
        }
        _ => {
            return Err(mlua::Error::RuntimeError(
                "ReplaceReferences: classFilter must be a class name or a list of names"
                    .to_string(),
            ))
        }
    }
    options.dry_run = table.get::<Option<bool>>("dryRun")?.unwrap_or(false);
    options.max = table.get::<Option<i64>>("max")?.unwrap_or(0).max(0) as usize;
    options.include_defaults = table
        .get::<Option<bool>>("includeDefaults")?
        .unwrap_or(false);
    options.record = table.get::<Option<bool>>("record")?.unwrap_or(false);
    Ok(options)
}

/// Parse the rollback table accepted by `RestoreReferences`.
fn reference_changes_from_lua(table: &Table) -> mlua::Result<Vec<(Handle, String, Handle)>> {
    let mut changes = Vec::new();
    for entry in table.clone().sequence_values::<Table>() {
        let entry = entry?;
        let object = entry
            .get::<Value>("object")
            .ok()
            .and_then(|value| object_handle(&value))
            .ok_or_else(|| {
                mlua::Error::RuntimeError(
                    "RestoreReferences: each change needs an `object`".to_string(),
                )
            })?;
        let property = entry.get::<Option<String>>("property")?.ok_or_else(|| {
            mlua::Error::RuntimeError(
                "RestoreReferences: each change needs a `property`".to_string(),
            )
        })?;
        let old = entry
            .get::<Value>("old")
            .ok()
            .and_then(|value| object_handle(&value))
            .ok_or_else(|| {
                mlua::Error::RuntimeError(
                    "RestoreReferences: each change needs an `old` object".to_string(),
                )
            })?;
        changes.push((object, property, old));
    }
    Ok(changes)
}

/// Build the `{object, property, old}` rollback list returned by
/// `ReplaceReferences` when `record = true`.
fn reference_changes_to_lua(
    lua: &Lua,
    core: &Rc<Core>,
    report: &ReferenceReport,
) -> mlua::Result<Table> {
    let table = lua.create_table()?;
    for (index, change) in report.changes.iter().enumerate() {
        let entry = lua.create_table()?;
        entry.set("object", new_object(lua, core, change.object)?)?;
        entry.set("property", change.property.as_str())?;
        entry.set("old", new_object(lua, core, change.old)?)?;
        table.set(index + 1, entry)?;
    }
    // Named fields do not affect `#changes` or `ipairs`.
    table.set("count", report.count)?;
    table.set("truncated", report.truncated)?;
    Ok(table)
}

fn callback_arg(value: Option<&Value>) -> Option<Function> {
    match value {
        Some(Value::Function(function)) => Some(function.clone()),
        _ => None,
    }
}

fn find_object_args(core: &Core, args: &[Value]) -> mlua::Result<Option<Obj>> {
    if args.len() >= 2 {
        let class = value_object(&args[0])?.filter(|o| *o != 0);
        if let Some(name) = value_string(&args[1]) {
            return Ok(core.backend.find_object_args(class, &name));
        }
    }
    Ok(args.first().and_then(value_string).and_then(|name| {
        core.backend
            .find_object(&name)
            .or_else(|| core.backend.find_object_args(None, &name))
    }))
}

fn value_key_name(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => text.to_str().ok().map(|text| text.to_string()),
        Value::Integer(code) => {
            let code = (*code).rem_euclid(256) as u8;
            pndm_hook::keys::key_name(code)
                .map(|name| name.to_string())
                .or_else(|| Some(code.to_string()))
        }
        Value::UserData(userdata) => {
            if let Ok(name) = userdata.borrow::<NameValue>() {
                Some(name.name.clone())
            } else {
                None
            }
        }
        _ => None,
    }
}

fn modifier_names(table: &Table) -> mlua::Result<Vec<String>> {
    let mut names = Vec::new();
    for value in table.clone().sequence_values::<Value>() {
        let value = value?;
        let name = match value {
            Value::String(text) => text
                .to_str()
                .map(|text| text.to_string())
                .unwrap_or_default(),
            Value::Integer(code) => modifier_from_code(code),
            Value::UserData(userdata) => userdata
                .borrow::<NameValue>()
                .map(|name| name.name.clone())
                .unwrap_or_default(),
            _ => String::new(),
        };
        match name.as_str() {
            "SHIFT" | "CONTROL" | "CTRL" | "ALT" => names.push(if name == "CTRL" {
                "CONTROL".to_string()
            } else {
                name
            }),
            _ => {}
        }
    }
    Ok(names)
}

fn modifier_from_code(code: i64) -> String {
    match code {
        // pndm-hook Modifiers bit values
        1 | 0x10 => "SHIFT".to_string(),
        2 | 0x11 => "CONTROL".to_string(),
        4 | 0x12 => "ALT".to_string(),
        _ => String::new(),
    }
}

// ---------------------------------------------------------------------------
// Script-delegate userdata
// ---------------------------------------------------------------------------

/// Live `FScriptDelegate`/`FMulticastScriptDelegate` property.
///
/// `:Add(fn)` stores the Lua callback in the host registry and asks the
/// backend to append a helper invocation.  The returned handle is only valid
/// for `:Remove` on the same delegate; `:Clear` removes every binding that was
/// created through this loader (game bindings stay untouched).
struct DelegateUserdata {
    core: Rc<Core>,
    reference: Location,
}

fn remove_delegate(lua: &Lua, core: &Core, location: &Location, handle: u64) -> mlua::Result<bool> {
    if !core.delegate_callbacks.borrow().contains_key(&handle) {
        return Ok(false);
    }
    let reference = location.resolve().map_err(runtime)?;
    match core
        .backend
        .delegate_remove(&reference, handle)
        .map_err(runtime)?
    {
        Some(callback) => {
            core.delegate_callbacks.borrow_mut().remove(&handle);
            core.remove_callback(lua, callback);
            Ok(true)
        }
        None => Ok(false),
    }
}

fn add_delegate(
    lua: &Lua,
    core: &Rc<Core>,
    location: &Location,
    function: Function,
) -> mlua::Result<i64> {
    let reference = location.resolve().map_err(runtime)?;
    let tracker = lua.globals().get::<Option<Function>>("_PNDMOwnDelegate")?;
    let source = tracker.as_ref().and_then(|_| function.info().source);
    let callback = core.add_callback(lua, function)?;
    let handle = match core.backend.delegate_add(&reference, callback) {
        Ok(handle) => handle,
        Err(err) => {
            core.remove_callback(lua, callback);
            return Err(runtime(err));
        }
    };
    core.delegate_callbacks
        .borrow_mut()
        .insert(handle, callback);
    if let Some(track) = tracker {
        let owner = core.clone();
        let location = location.clone();
        let cleanup = lua.create_function(move |lua, ()| {
            if !owner.delegate_callbacks.borrow().contains_key(&handle) {
                return Ok(true);
            }
            let result = remove_delegate(lua, &owner, &location, handle);
            // Even when the engine binding cannot be removed, Lua must stop
            // dispatching the disabled mod's callback.
            if let Some(callback) = owner.delegate_callbacks.borrow_mut().remove(&handle) {
                owner.remove_callback(lua, callback);
            }
            if result? {
                Ok(true)
            } else {
                Err(runtime("delegate removal was rejected"))
            }
        })?;
        track.call::<()>((cleanup, source))?;
    }
    Ok(handle as i64)
}

impl UserData for DelegateUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("Add", |lua, this, function: Function| {
            add_delegate(lua, &this.core, &this.reference, function)
        });

        methods.add_method("Remove", |lua, this, handle: i64| {
            let handle = u64::try_from(handle)
                .map_err(|_| runtime("delegate Remove: handle must be non-negative"))?;
            remove_delegate(lua, &this.core, &this.reference, handle)
        });

        methods.add_method("Clear", |lua, this, ()| {
            match this
                .core
                .backend
                .delegate_clear(&this.reference.resolve().map_err(runtime)?)
            {
                Ok(callbacks) => {
                    let count = callbacks.len() as i64;
                    for callback in &callbacks {
                        this.core.remove_callback(lua, *callback);
                    }
                    this.core
                        .delegate_callbacks
                        .borrow_mut()
                        .retain(|_, callback| !callbacks.contains(callback));
                    Ok(count)
                }
                Err(err) => Err(runtime(err)),
            }
        });

        methods.add_meta_method(MetaMethod::ToString, |_, _, ()| {
            Ok("ScriptDelegate".to_string())
        });
    }
}

// ---------------------------------------------------------------------------
// UObject userdata
// ---------------------------------------------------------------------------

struct ObjectUserdata {
    core: Rc<Core>,
    object: Handle,
}

impl UserData for ObjectUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("IsValid", |_, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            Ok(timed("IsValid", "UObject", || {
                this.core.backend.is_valid(object)
            }))
        });
        methods.add_method("GetFullName", |_, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            Ok(timed("GetFullName", "UObject", || {
                this.core.backend.full_name(object)
            }))
        });
        methods.add_method("GetFName", |lua, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            let name =
                timed("GetFName", "UObject", || this.core.backend.name(object)).unwrap_or_default();
            Ok(Value::UserData(lua.create_userdata(NameValue { name })?))
        });
        methods.add_method("GetName", |_, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            Ok(timed("GetName", "UObject", || this.core.backend.name(object)).unwrap_or_default())
        });
        methods.add_method("GetClass", |lua, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            let class = timed("GetClass", "UObject", || this.core.backend.class(object));
            object_value(lua, &this.core, class)
        });
        methods.add_method("GetOuter", |lua, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            let outer = timed("GetOuter", "UObject", || this.core.backend.outer(object));
            object_value(lua, &this.core, outer)
        });
        methods.add_method("GetAddress", |_, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            Ok(this.core.backend.address(object) as i64)
        });
        methods.add_method("type", |_, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            Ok(
                timed("type", "UObject", || this.core.backend.class_name(object))
                    .unwrap_or_else(|| "UObject".to_string()),
            )
        });
        methods.add_method("IsA", |_, this, class: Value| {
            let object = (this.object)().map_err(runtime)?;
            let class_name = match &class {
                Value::String(text) => text.to_str().map(|text| text.to_string()).ok(),
                Value::UserData(_) => value_object(&class)?.and_then(|o| this.core.backend.name(o)),
                _ => None,
            };
            Ok(class_name
                .as_deref()
                .is_some_and(|name| timed("IsA", name, || this.core.backend.is_a(object, name))))
        });
        methods.add_method("get", |lua, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            new_object(lua, &this.core, object)
        });

        methods.add_meta_method(MetaMethod::Index, |lua, this, key: Value| {
            let object = (this.object)().map_err(runtime)?;
            let Value::String(text) = &key else {
                return Ok(Value::Nil);
            };
            let Ok(name) = text.to_str() else {
                return Ok(Value::Nil);
            };
            let reference = ValueRef::property(object, name.as_ref());
            let read = timed_member("property.get", &this.core, object, &name, '.', || {
                this.core.backend.read_ref(&reference)
            });
            match read {
                Ok(value) => bvalue_to_lua(lua, &this.core, value, Some(&reference)),
                Err(_) => {
                    let has_function = timed_member(
                        "property.has_function",
                        &this.core,
                        object,
                        &name,
                        '.',
                        || this.core.backend.has_function(object, name.as_ref()),
                    );
                    if has_function {
                        callable(
                            lua,
                            this.core.clone(),
                            this.object.clone(),
                            name.to_string(),
                        )
                    } else {
                        this.core
                            .backend
                            .failed_lookup("property", object, name.as_ref());
                        Ok(Value::Nil)
                    }
                }
            }
        });
        methods.add_meta_method(
            MetaMethod::NewIndex,
            |_, this, (key, value): (Value, Value)| {
                let object = (this.object)().map_err(runtime)?;
                let Some(name) = value_string(&key) else {
                    return Err(runtime("UObject property name must be a string"));
                };
                let value = lua_to_bvalue(&value).map_err(runtime)?;
                let reference = ValueRef::property(object, name.clone());
                timed_member("property.set", &this.core, object, &name, '.', || {
                    this.core.backend.write_ref(&reference, &value)
                })
                .map_err(runtime)
            },
        );
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| {
            let object = (this.object)().map_err(runtime)?;
            Ok(this
                .core
                .backend
                .full_name(object)
                .unwrap_or_else(|| format!("UObject@{:#x}", object)))
        });
    }
}

fn callable(lua: &Lua, core: Rc<Core>, handle: Handle, name: String) -> mlua::Result<Value> {
    Ok(Value::Function(lua.create_function(
        move |lua, args: MultiValue| {
            let mut values = Vec::with_capacity(args.len());
            for value in args.iter() {
                values.push(lua_to_bvalue(value).map_err(runtime)?);
            }
            let object = handle().map_err(runtime)?;
            // `widget:GetText()` is sugar for `widget.GetText(widget)`.  A UFunction
            // closure is a plain Lua function, so Lua passes the receiver as the
            // first argument; the engine call itself expects only the declared
            // parameters.  Drop that receiver:
            //
            // * always when it is the object the closure was looked up on (this
            //   also covers a static function called on its CDO);
            // * for a non-static function, a leading *different* UObject is still
            //   the colon receiver (the engine supplies `this` itself).
            //
            // A static function called with dot syntax keeps every argument because
            // its first parameter may legitimately be an object (e.g.
            // `WBL.Create(widget, class)`).
            if let Some(BValue::Object(receiver)) = values.first().cloned() {
                let static_function =
                    timed_member("function.is_static", &core, object, &name, ':', || {
                        core.backend.is_static(object, &name)
                    });
                if receiver == object || (!static_function && receiver != 0) {
                    values.remove(0);
                }
            }
            let result = timed_member("call", &core, object, &name, ':', || {
                core.backend.call(object, &name, &values)
            })
            .map_err(|err| {
                core.backend.failed_lookup("function", object, &name);
                runtime(err)
            })?;
            // Lua's first result stays the UFunction return value.  Functions with
            // `CPF_OutParm` parameters (ProjectWorldLocationToScreen,
            // GetViewportSize, ...) append those values afterwards in declaration
            // order.  Existing callers that read only the first result keep working.
            let mut results = Vec::with_capacity(1 + result.out_params.len());
            match result.return_value {
                Some(value) => results.push(bvalue_to_lua(lua, &core, value, None)?),
                None => results.push(Value::Nil),
            }
            for value in result.out_params {
                results.push(bvalue_to_lua(lua, &core, value, None)?);
            }
            Ok(MultiValue::from_vec(results))
        },
    )?))
}

struct NameValue {
    name: String,
}

impl UserData for NameValue {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("ToString", |_, this, ()| Ok(this.name.clone()));
        methods.add_method("GetName", |_, this, ()| Ok(this.name.clone()));
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| Ok(this.name.clone()));
    }
}

struct TextValue {
    text: String,
}

impl UserData for TextValue {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("ToString", |_, this, ()| Ok(this.text.clone()));
        methods.add_method("GetText", |lua, this, ()| {
            Ok(Value::UserData(lua.create_userdata(TextValue {
                text: this.text.clone(),
            })?))
        });
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| Ok(this.text.clone()));
    }
}

/// A `TSoftObjectPtr` / `TSoftClassPtr` property or parameter value.
///
/// `:Get()` only resolves an asset that is already loaded; `:Load()` runs the
/// engine's blocking loader (game thread only).
struct SoftObjectUserdata {
    core: Rc<Core>,
    path: String,
}

impl UserData for SoftObjectUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("ToString", |_, this, ()| Ok(this.path.clone()));
        methods.add_method("GetPathName", |_, this, ()| Ok(this.path.clone()));
        methods.add_method("IsNull", |_, this, ()| Ok(this.path.is_empty()));
        methods.add_method("Get", |lua, this, ()| {
            object_value(lua, &this.core, this.core.backend.find_object(&this.path))
        });
        methods.add_method("Load", |lua, this, ()| {
            object_value(lua, &this.core, this.core.backend.load_asset(&this.path))
        });
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| Ok(this.path.clone()));
    }
}

// ---------------------------------------------------------------------------
// TArray
// ---------------------------------------------------------------------------

#[derive(Clone)]
enum ArrayStore {
    Live(Location),
    Detached(Rc<RefCell<Vec<Snapshot>>>),
}

struct ArrayUserdata {
    core: Rc<Core>,
    store: ArrayStore,
}

impl ArrayUserdata {
    fn len(&self) -> Result<u32, String> {
        match &self.store {
            ArrayStore::Live(reference) => self.core.backend.array_len(&reference.resolve()?),
            ArrayStore::Detached(items) => Ok(items.borrow().len() as u32),
        }
    }

    fn get(&self, index: u32) -> Result<BValue, String> {
        match &self.store {
            ArrayStore::Live(reference) => {
                self.core.backend.array_get(&reference.resolve()?, index)
            }
            ArrayStore::Detached(items) => items
                .borrow()
                .get(index as usize)
                .ok_or_else(|| format!("array index {index} out of bounds"))?
                .resolve(),
        }
    }

    fn reference(&self, index: u32) -> mlua::Result<Option<ValueRef>> {
        Ok(match &self.store {
            ArrayStore::Live(reference) => Some(ValueRef::element(
                reference.resolve().map_err(runtime)?,
                index,
            )),
            ArrayStore::Detached(_) => None,
        })
    }

    fn set(&self, index: u32, value: &BValue) -> Result<(), String> {
        match &self.store {
            ArrayStore::Live(reference) => {
                if index >= self.len()? {
                    if index == self.len()? {
                        return self.core.backend.array_push(&reference.resolve()?, value);
                    }
                    return Err(format!(
                        "cannot assign index {} of an array with {} elements",
                        index + 1,
                        self.len()?
                    ));
                }
                self.core
                    .backend
                    .array_set(&reference.resolve()?, index, value)
            }
            ArrayStore::Detached(items) => {
                let retained = value.retain(&self.core)?;
                let mut items = items.borrow_mut();
                if index as usize >= items.len() {
                    items.resize(index as usize, BValue::Nil);
                    items.push(retained);
                } else {
                    items[index as usize] = retained;
                }
                Ok(())
            }
        }
    }

    fn push(&self, value: &BValue) -> Result<(), String> {
        match &self.store {
            ArrayStore::Live(reference) => {
                self.core.backend.array_push(&reference.resolve()?, value)
            }
            ArrayStore::Detached(items) => {
                items.borrow_mut().push(value.retain(&self.core)?);
                Ok(())
            }
        }
    }

    fn snapshot(&self) -> Result<Vec<BValue>, String> {
        let len = self.len()?;
        (0..len).map(|index| self.get(index)).collect()
    }
}

impl UserData for ArrayUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("GetArrayNum", |_, this, ()| {
            Ok(i64::from(this.len().map_err(runtime)?))
        });
        methods.add_method("get", |lua, this, ()| {
            if let ArrayStore::Live(location) = &this.store {
                location.resolve().map_err(runtime)?;
            }
            array_userdata(lua, &this.core, this.store.clone())
        });
        methods.add_method("ForEach", |lua, this, function: Function| {
            let len = this.len().map_err(runtime)?;
            for index in 0..len {
                let value = this.get(index).map_err(runtime)?;
                let element =
                    bvalue_to_lua(lua, &this.core, value, this.reference(index)?.as_ref())?;
                function.call::<()>((i64::from(index + 1), element))?;
            }
            Ok(())
        });
        methods.add_method("Add", |_, this, value: Value| {
            let value = lua_to_bvalue(&value).map_err(runtime)?;
            this.push(&value).map_err(runtime)
        });
        methods.add_method("RemoveAt", |_, this, index: i64| {
            if index < 0 {
                return Err(runtime("array RemoveAt index must be >= 0"));
            }
            let index = index as u32;
            match &this.store {
                ArrayStore::Live(reference) => this
                    .core
                    .backend
                    .array_remove(&reference.resolve().map_err(runtime)?, index)
                    .map_err(runtime),
                ArrayStore::Detached(items) => {
                    let mut items = items.borrow_mut();
                    if (index as usize) < items.len() {
                        items.remove(index as usize);
                        Ok(true)
                    } else {
                        Ok(false)
                    }
                }
            }
        });
        methods.add_meta_method(MetaMethod::Index, |lua, this, key: Value| {
            let Some(index) = array_index(&key) else {
                return Ok(Value::Nil);
            };
            let value = this.get(index).map_err(runtime)?;
            let reference = this.reference(index)?;
            bvalue_to_lua(lua, &this.core, value, reference.as_ref())
        });
        methods.add_meta_method(
            MetaMethod::NewIndex,
            |_, this, (key, value): (Value, Value)| {
                let index = array_index(&key).ok_or_else(|| runtime("array index must be >= 1"))?;
                let value = lua_to_bvalue(&value).map_err(runtime)?;
                this.set(index, &value).map_err(runtime)
            },
        );
        methods.add_meta_method(MetaMethod::Len, |_, this, ()| {
            Ok(i64::from(this.len().map_err(runtime)?))
        });
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| {
            Ok(format!("TArray({})", this.len().map_err(runtime)?))
        });
    }
}

fn array_index(value: &Value) -> Option<u32> {
    match value {
        Value::Integer(index) if *index >= 1 => Some((*index - 1) as u32),
        Value::Number(index) if *index >= 1.0 => Some((*index as u32).saturating_sub(1)),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// TStruct
// ---------------------------------------------------------------------------

#[derive(Clone)]
enum StructStore {
    Live(Location),
    Detached(Rc<RefCell<Vec<(String, Snapshot)>>>),
}

struct StructUserdata {
    core: Rc<Core>,
    store: StructStore,
}

impl StructUserdata {
    fn is_valid(&self) -> Result<bool, String> {
        Ok(match &self.store {
            StructStore::Live(reference) => {
                self.core.backend.struct_is_valid(&reference.resolve()?)
            }
            // A detached struct is a copy owned by this Lua state.
            StructStore::Detached(_) => true,
        })
    }

    fn get(&self, name: &str) -> Result<BValue, String> {
        match &self.store {
            StructStore::Live(reference) => self
                .core
                .backend
                .read_ref(&ValueRef::field(reference.resolve()?, name)),
            StructStore::Detached(fields) => fields
                .borrow()
                .iter()
                .find(|(field, _)| field == name)
                .ok_or_else(|| format!("struct has no field {name:?}"))?
                .1
                .resolve(),
        }
    }

    fn reference(&self, name: &str) -> mlua::Result<Option<ValueRef>> {
        Ok(match &self.store {
            StructStore::Live(reference) => {
                Some(ValueRef::field(reference.resolve().map_err(runtime)?, name))
            }
            StructStore::Detached(_) => None,
        })
    }

    fn set(&self, name: &str, value: &BValue) -> Result<(), String> {
        match &self.store {
            StructStore::Live(reference) => self
                .core
                .backend
                .write_ref(&ValueRef::field(reference.resolve()?, name), value),
            StructStore::Detached(fields) => {
                let mut fields = fields.borrow_mut();
                if let Some((_, slot)) = fields.iter_mut().find(|(field, _)| field == name) {
                    *slot = value.retain(&self.core)?;
                } else {
                    fields.push((name.to_string(), value.retain(&self.core)?));
                }
                Ok(())
            }
        }
    }
}

impl UserData for StructUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("get", |lua, this, ()| {
            if let StructStore::Live(location) = &this.store {
                location.resolve().map_err(runtime)?;
            }
            struct_userdata(lua, &this.core, this.store.clone())
        });
        methods.add_method("IsValid", |_, this, ()| {
            timed("IsValid", "TStruct", || this.is_valid()).map_err(runtime)
        });
        methods.add_meta_method(MetaMethod::Index, |lua, this, key: Value| {
            let Some(name) = value_string(&key) else {
                return Ok(Value::Nil);
            };
            match timed("struct.get", &name, || this.get(&name)) {
                Ok(value) => {
                    let reference = this.reference(&name)?;
                    bvalue_to_lua(lua, &this.core, value, reference.as_ref())
                }
                Err(error) => {
                    if let StructStore::Live(r) = &this.store {
                        r.resolve().map_err(runtime)?;
                    } else if let StructStore::Detached(fields) = &this.store {
                        if fields.borrow().iter().any(|(field, _)| field == &name) {
                            return Err(runtime(error));
                        }
                    }
                    Ok(Value::Nil)
                }
            }
        });
        methods.add_meta_method(
            MetaMethod::NewIndex,
            |_, this, (key, value): (Value, Value)| {
                let Some(name) = value_string(&key) else {
                    return Err(runtime("struct field name must be a string"));
                };
                let value = lua_to_bvalue(&value).map_err(runtime)?;
                timed("struct.set", &name, || this.set(&name, &value)).map_err(runtime)
            },
        );
        methods.add_meta_method(MetaMethod::ToString, |_, _, ()| Ok("TStruct".to_string()));
    }
}

// ---------------------------------------------------------------------------
// TMap
// ---------------------------------------------------------------------------

#[derive(Clone)]
enum MapStore {
    Live(Location),
    Detached(Rc<RefCell<Vec<(Snapshot, Snapshot)>>>),
}

struct MapUserdata {
    core: Rc<Core>,
    store: MapStore,
}

impl MapUserdata {
    fn len(&self) -> Result<u32, String> {
        match &self.store {
            MapStore::Live(reference) => self.core.backend.map_len(&reference.resolve()?),
            MapStore::Detached(entries) => Ok(entries.borrow().len() as u32),
        }
    }

    fn entries(&self) -> Result<Vec<(BValue, BValue)>, String> {
        match &self.store {
            MapStore::Live(reference) => self.core.backend.map_entries(&reference.resolve()?),
            MapStore::Detached(entries) => entries
                .borrow()
                .iter()
                .map(|(k, v)| Ok((k.resolve()?, v.resolve()?)))
                .collect(),
        }
    }

    /// Entries paired with the sparse slot index used by `MapKey`/`MapValue`.
    fn entries_with_indices(&self) -> Result<Vec<(u32, BValue, BValue)>, String> {
        match &self.store {
            MapStore::Live(reference) => {
                let entries = self.core.backend.map_entries(&reference.resolve()?)?;
                let indices = self.core.backend.map_entry_indices(&reference.resolve()?)?;
                if entries.len() != indices.len() {
                    return Err(format!(
                        "map backend returned {} entries but {} slot indices",
                        entries.len(),
                        indices.len()
                    ));
                }
                Ok(indices
                    .into_iter()
                    .zip(entries)
                    .map(|(index, (key, value))| (index, key, value))
                    .collect())
            }
            MapStore::Detached(entries) => entries
                .borrow()
                .iter()
                .enumerate()
                .map(|(index, (key, value))| Ok((index as u32, key.resolve()?, value.resolve()?)))
                .collect(),
        }
    }

    fn key_reference(&self, index: u32) -> mlua::Result<Option<ValueRef>> {
        Ok(match &self.store {
            MapStore::Live(reference) => Some(ValueRef::MapKey {
                base: Box::new(reference.resolve().map_err(runtime)?),
                index,
            }),
            MapStore::Detached(_) => None,
        })
    }

    fn value_reference(&self, index: u32) -> mlua::Result<Option<ValueRef>> {
        Ok(match &self.store {
            MapStore::Live(reference) => Some(ValueRef::MapValue {
                base: Box::new(reference.resolve().map_err(runtime)?),
                index,
            }),
            MapStore::Detached(_) => None,
        })
    }

    fn snapshot(&self) -> Result<Vec<(BValue, BValue)>, String> {
        self.entries()
    }
}

impl UserData for MapUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("GetArrayNum", |_, this, ()| {
            Ok(i64::from(this.len().map_err(runtime)?))
        });
        methods.add_method("get", |lua, this, ()| {
            if let MapStore::Live(location) = &this.store {
                location.resolve().map_err(runtime)?;
            }
            map_userdata(lua, &this.core, this.store.clone())
        });
        methods.add_method("ForEach", |lua, this, function: Function| {
            let entries = this
                .entries_with_indices()
                .map_err(runtime)?
                .into_iter()
                .map(|(index, key, value)| {
                    let key =
                        param_userdata(lua, &this.core, this.key_reference(index)?, key, false)?;
                    let value =
                        param_userdata(lua, &this.core, this.value_reference(index)?, value, true)?;
                    Ok((key, value))
                })
                .collect::<mlua::Result<Vec<_>>>()?;
            for (key, value) in entries {
                function.call::<()>((key, value))?;
            }
            Ok(())
        });
        methods.add_method("Find", |lua, this, wanted: Value| {
            let wanted = lua_to_bvalue(&wanted).map_err(runtime)?;
            match &this.store {
                MapStore::Live(reference) => {
                    let found = this
                        .core
                        .backend
                        .map_find(&reference.resolve().map_err(runtime)?, &wanted)
                        .map_err(runtime)?;
                    match found {
                        Some((index, value)) => param_userdata(
                            lua,
                            &this.core,
                            this.value_reference(index)?,
                            value,
                            true,
                        ),
                        None => Ok(Value::Nil),
                    }
                }
                MapStore::Detached(_) => {
                    let entries = this.entries_with_indices().map_err(runtime)?;
                    if let Some((index, _, value)) = entries
                        .iter()
                        .find(|(_, key, _)| key == &wanted || value_equals(key, &wanted))
                    {
                        return param_userdata(
                            lua,
                            &this.core,
                            this.value_reference(*index)?,
                            value.clone(),
                            true,
                        );
                    }
                    Ok(Value::Nil)
                }
            }
        });
        methods.add_method("Add", |_, this, (key, value): (Value, Value)| {
            let key = lua_to_bvalue(&key).map_err(runtime)?;
            let value = lua_to_bvalue(&value).map_err(runtime)?;
            match &this.store {
                MapStore::Live(reference) => this
                    .core
                    .backend
                    .map_add(&reference.resolve().map_err(runtime)?, &key, &value)
                    .map_err(runtime),
                MapStore::Detached(entries) => {
                    entries.borrow_mut().push((
                        key.retain(&this.core).map_err(runtime)?,
                        value.retain(&this.core).map_err(runtime)?,
                    ));
                    Ok(())
                }
            }
        });
        methods.add_method("Remove", |_, this, wanted: Value| {
            let wanted = lua_to_bvalue(&wanted).map_err(runtime)?;
            match &this.store {
                MapStore::Live(reference) => this
                    .core
                    .backend
                    .map_remove(&reference.resolve().map_err(runtime)?, &wanted)
                    .map_err(runtime),
                MapStore::Detached(entries) => {
                    let mut entries = entries.borrow_mut();
                    let before = entries.len();
                    entries.retain(|(k, _)| {
                        let key = k.resolve().unwrap_or(BValue::Nil);
                        !(key == wanted || value_equals(&key, &wanted))
                    });
                    Ok(entries.len() != before)
                }
            }
        });
        methods.add_meta_method(MetaMethod::Len, |_, this, ()| {
            Ok(i64::from(this.len().map_err(runtime)?))
        });
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| {
            Ok(format!("TMap({})", this.len().map_err(runtime)?))
        });
    }
}

// ---------------------------------------------------------------------------
// TSet
// ---------------------------------------------------------------------------

#[derive(Clone)]
enum SetStore {
    Live(Location),
    Detached(Rc<RefCell<Vec<Snapshot>>>),
}

struct SetUserdata {
    core: Rc<Core>,
    store: SetStore,
}

impl SetUserdata {
    fn len(&self) -> Result<u32, String> {
        match &self.store {
            SetStore::Live(reference) => self.core.backend.set_len(&reference.resolve()?),
            SetStore::Detached(items) => Ok(items.borrow().len() as u32),
        }
    }

    fn entries(&self) -> Result<Vec<BValue>, String> {
        match &self.store {
            SetStore::Live(reference) => self.core.backend.set_entries(&reference.resolve()?),
            SetStore::Detached(items) => items.borrow().iter().map(Snapshot::resolve).collect(),
        }
    }

    fn snapshot(&self) -> Result<Vec<BValue>, String> {
        self.entries()
    }
}

impl UserData for SetUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("GetArrayNum", |_, this, ()| {
            Ok(i64::from(this.len().map_err(runtime)?))
        });
        methods.add_method("get", |lua, this, ()| {
            if let SetStore::Live(location) = &this.store {
                location.resolve().map_err(runtime)?;
            }
            set_userdata(lua, &this.core, this.store.clone())
        });
        methods.add_method("ForEach", |lua, this, function: Function| {
            // A callback can free or replace later items before their turn.
            let items = this
                .entries()
                .map_err(runtime)?
                .iter()
                .map(|v| v.retain(&this.core))
                .collect::<Result<Vec<_>, _>>()
                .map_err(runtime)?;
            for item in items {
                let item = bvalue_to_lua(lua, &this.core, item.resolve().map_err(runtime)?, None)?;
                function.call::<()>(item)?;
            }
            Ok(())
        });
        methods.add_method("Contains", |_, this, wanted: Value| {
            let wanted = lua_to_bvalue(&wanted).map_err(runtime)?;
            Ok(this
                .entries()
                .map_err(runtime)?
                .iter()
                .any(|item| item == &wanted || value_equals(item, &wanted)))
        });
        methods.add_method("Add", |_, _, _value: Value| {
            Err::<(), _>(runtime("TSet.Add not supported yet"))
        });
        methods.add_meta_method(MetaMethod::Len, |_, this, ()| {
            Ok(i64::from(this.len().map_err(runtime)?))
        });
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| {
            Ok(format!("TSet({})", this.len().map_err(runtime)?))
        });
    }
}

fn value_equals(left: &BValue, right: &BValue) -> bool {
    match (left, right) {
        (BValue::Name(a), BValue::Str(b)) | (BValue::Str(a), BValue::Name(b)) => a == b,
        _ => left == right,
    }
}

// ---------------------------------------------------------------------------
// RemoteUnrealParam-style wrappers
// ---------------------------------------------------------------------------

/// Mutable state shared by one `HookContext` userdata.
struct HookCtxState {
    /// Value returned by `:getReturn()`; starts as the engine's current slot.
    return_value: RefCell<Option<Snapshot>>,
    /// A Lua `:setReturn(value)` call happened.
    return_set: Cell<bool>,
    /// A Lua `:skip()` call happened.
    skip: Cell<bool>,
    /// `true` in pre callbacks, `false` in post callbacks.
    pre: bool,
}

/// `ctx` appended after the last hook parameter.
///
/// Methods:
/// * `ctx:skip()` - do not run the original function (pre callbacks only).
/// * `ctx:setReturn(value)` - write the return slot; in a pre callback this
///   also skips the original so the value survives.
/// * `ctx:getReturn()` - read the current/written return value.
/// * `ctx:isPre()` / `ctx:isPost()` - which phase this callback runs in.
struct HookCtxUserdata {
    core: Rc<Core>,
    state: Rc<HookCtxState>,
}

impl UserData for HookCtxUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("skip", |_, this, ()| {
            this.state.skip.set(true);
            Ok(())
        });
        methods.add_method("setReturn", |_, this, value: Value| {
            let value = lua_to_bvalue(&value).map_err(runtime)?;
            *this.state.return_value.borrow_mut() =
                Some(value.retain(&this.core).map_err(runtime)?);
            this.state.return_set.set(true);
            Ok(())
        });
        methods.add_method("getReturn", |lua, this, ()| {
            let value = this.state.return_value.borrow().clone();
            match value {
                Some(value) => {
                    bvalue_to_lua(lua, &this.core, value.resolve().map_err(runtime)?, None)
                }
                None => Ok(Value::Nil),
            }
        });
        methods.add_method("isPre", |_, this, ()| Ok(this.state.pre));
        methods.add_method("isPost", |_, this, ()| Ok(!this.state.pre));
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| {
            Ok(format!(
                "HookContext({})",
                if this.state.pre { "pre" } else { "post" }
            ))
        });
    }
}

#[derive(Clone)]
enum ParamSource {
    Detached(Rc<RefCell<Snapshot>>),
    Live { reference: Location },
    Hook(Rc<RefCell<HookParamState>>),
}

struct HookParamState {
    index: usize,
    info: ParamInfo,
    value: Snapshot,
    dirty: Option<Snapshot>,
}

struct ParamUserdata {
    core: Rc<Core>,
    source: ParamSource,
}

impl ParamUserdata {
    fn reference(&self) -> Result<Option<ValueRef>, String> {
        match &self.source {
            ParamSource::Live { reference } => reference.resolve().map(Some),
            _ => Ok(None),
        }
    }
    fn get_bvalue(&self) -> Result<BValue, String> {
        match &self.source {
            ParamSource::Detached(v) => v.borrow().resolve(),
            ParamSource::Live { reference } => self.core.backend.read_ref(&reference.resolve()?),
            ParamSource::Hook(state) => state.borrow().value.resolve(),
        }
    }

    fn set_bvalue(&self, value: BValue) -> Result<(), String> {
        match &self.source {
            ParamSource::Detached(slot) => {
                *slot.borrow_mut() = value.retain(&self.core)?;
                Ok(())
            }
            ParamSource::Live { reference, .. } => {
                self.core.backend.write_ref(&reference.resolve()?, &value)
            }
            ParamSource::Hook(state) => {
                let value = value.retain(&self.core)?;
                let mut state = state.borrow_mut();
                state.value = value.clone();
                state.dirty = Some(value);
                Ok(())
            }
        }
    }
}

fn param_userdata(
    lua: &Lua,
    core: &Rc<Core>,
    reference: Option<ValueRef>,
    fallback: BValue,
    writable: bool,
) -> mlua::Result<Value> {
    let source = if let Some(reference) = reference {
        ParamSource::Live {
            reference: retain_location(core, &reference)?,
        }
    } else {
        let _ = writable;
        ParamSource::Detached(Rc::new(RefCell::new(
            fallback.retain(core).map_err(runtime)?,
        )))
    };
    Ok(Value::UserData(lua.create_userdata(ParamUserdata {
        core: core.clone(),
        source,
    })?))
}

impl UserData for ParamUserdata {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("get", |lua, this, ()| {
            let value = this.get_bvalue().map_err(runtime)?;
            bvalue_to_lua(
                lua,
                &this.core,
                value,
                this.reference().map_err(runtime)?.as_ref(),
            )
        });
        methods.add_method("set", |_, this, value: Value| {
            let value = lua_to_bvalue(&value).map_err(runtime)?;
            this.set_bvalue(value).map_err(runtime)
        });
        methods.add_meta_method(MetaMethod::ToString, |_, this, ()| {
            Ok(format!(
                "RemoteUnrealParam({:?})",
                this.get_bvalue().map_err(runtime)?
            ))
        });
    }
}

// ---------------------------------------------------------------------------
// Tests for the host itself run in tests/compat.rs; the module tests below
// cover tiny pure helpers.
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn path_uses_forward_slashes_for_lua() {
        assert_eq!(
            path_for_lua(Path::new(r"C:\Game\PandemoniumLoader\Scripts")),
            "C:/Game/PandemoniumLoader/Scripts"
        );
    }

    #[test]
    fn array_indices_are_one_based() {
        assert_eq!(array_index(&Value::Integer(1)), Some(0));
        assert_eq!(array_index(&Value::Integer(2)), Some(1));
        assert_eq!(array_index(&Value::Integer(0)), None);
    }

    #[test]
    fn modifier_aliases_are_accepted() {
        assert_eq!(modifier_from_code(2), "CONTROL");
        assert_eq!(modifier_from_code(0x11), "CONTROL");
        assert_eq!(modifier_from_code(4), "ALT");
    }
}
