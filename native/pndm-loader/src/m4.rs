//! M4 self-test: ProcessEvent hooks, native `Func` swaps and object creation
//! notifications, driven from the game-thread pump.
//!
//! Everything here is bounded and non-fatal: a missing class/function or a
//! failed detour is logged and the test moves on.  The detours stay installed
//! after the test (the dispatch tables are empty, so the fast path is one
//! atomic load); the native hook is explicitly restored and verified.

use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use pndm_hook::detour;
use pndm_scan::winmem::{self, ProcessMemory};
use pndm_scan::Offsets;
use pndm_ue::{
    call_function, dispatch_process_event_with_delegates, native_thunk, object_class_name,
    object_path, DelegateCallback, DelegateId, DelegateRegistry, EngineNameSource, FunctionInfo,
    HookCallback, HookCtx, HookId, HookRegistry, Layouts, NativeHookId, NativeHookRegistry,
    NotifyId, ObjPtr, ObjectArray, ObjectCreateRegistry, Reflection, StrictObjectRef,
    StaticConstructParameters, TextBridge, Value,
};

use crate::live::LiveEngine;
use crate::{millis, text_bridge_with_cdo, CalibratedContext, Log};

const M4_NOTIFY_WINDOW: Duration = Duration::from_secs(30);
const M4_TICK_WINDOW: Duration = Duration::from_secs(5);
const M4_BUDGET: Duration = Duration::from_secs(120);
const M4_POLL: Duration = Duration::from_millis(250);
const M4_MAX_NOTIFY_LOGS: usize = 3;
const M4_TEXT_BLOCK_CLASS: &str = "TextBlock";

static M4_MEMORY: ProcessMemory = ProcessMemory;
static PROCESS_EVENT_HOOKS: HookRegistry = HookRegistry::new();
static DELEGATE_HOOKS: DelegateRegistry = DelegateRegistry::new();
static NATIVE_HOOKS: NativeHookRegistry = NativeHookRegistry::new();
static OBJECT_NOTIFICATIONS: ObjectCreateRegistry = ObjectCreateRegistry::new();
static PROCESS_EVENT_ORIGINAL: AtomicUsize = AtomicUsize::new(0);
/// Transient objects (for example battle SFX/UI AudioComponents) can be destroyed before
/// their deferred creation notification runs. Keep the diagnostic on the buffered debug
/// path and bounded: crash::write_line flushes the log file on every line, so one stale
/// notification per transient component otherwise turns a single tick into a multi-ms hitch.
const STALE_DEFERRED_LOG_LIMIT: usize = 8;
static STALE_DEFERRED_LOGS: AtomicUsize = AtomicUsize::new(0);
static STATIC_CONSTRUCT_ORIGINAL: AtomicUsize = AtomicUsize::new(0);
static HOOK_ENV: OnceLock<HookEnv> = OnceLock::new();

pub(crate) fn object_array() -> Option<ObjectArray<'static, ProcessMemory>> {
    let env = HOOK_ENV.get()?;
    Some(
        ObjectArray::new(&M4_MEMORY, env.array_global, env.array_layout)
            .with_uobject_layout(env.layouts.uobject),
    )
}

struct HookEnv {
    layouts: Layouts,
    ops: &'static LiveEngine,
    bridge: Option<TextBridge>,
    /// `GUObjectArray` global and detected layout, used to revalidate a
    /// deferred object-creation notification on the game thread.
    array_global: usize,
    array_layout: pndm_scan::GUObjectArrayLayout,
}

// ---------------------------------------------------------------------------
// Detour entry points
// ---------------------------------------------------------------------------

type ProcessEventFn = unsafe extern "system" fn(*mut c_void, usize, *mut c_void);

extern "system" fn process_event_dispatch(this: *mut c_void, function: usize, parms: *mut c_void) {
    let original = PROCESS_EVENT_ORIGINAL.load(Ordering::Acquire);
    if original == 0 {
        return;
    }
    let original_fn: ProcessEventFn = unsafe { core::mem::transmute(original) };
    let mut called_original = false;
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        let mut call_original = || {
            called_original = true;
            // SAFETY: `original_fn` is the trampoline of our relay detour; it
            // runs the relocated prologue and continues into the chained
            // original body.
            unsafe { original_fn(this, function, parms) };
        };
        match HOOK_ENV.get() {
            Some(env) => dispatch_process_event_with_delegates(
                &PROCESS_EVENT_HOOKS,
                Some(&DELEGATE_HOOKS),
                &env.layouts,
                &M4_MEMORY,
                env.ops,
                this as usize,
                function,
                parms as *mut u8,
                &mut call_original,
            ),
            None => call_original(),
        }
    }));
    if outcome.is_err() && !called_original {
        // A panic before the original ran must not change the game's control
        // flow; still perform the intercepted call.
        unsafe { original_fn(this, function, parms) };
    }
}

type StaticConstructFn = unsafe extern "system" fn(*const u8) -> *mut c_void;

/// Deliver one constructed object to the create listeners.
///
/// Engine constructs queue onto the game-thread tick.  A construction made by
/// Lua must not call back into the host while the outer Lua call is still on
/// the stack, so that case goes through `pndm_lua`'s deferred queue and runs as
/// soon as the outermost Lua entry returns.  Both routes revalidate the
/// `(index, serial)` pair before touching the object.
fn publish_created(object: usize) {
    if object == 0 {
        return;
    }
    // Fast path: no subscription at all, or none whose class could match this
    // object.  Do not build the object-array view, object reference or any
    // per-object allocation in that case.
    if OBJECT_NOTIFICATIONS.is_empty() {
        return;
    }
    let Some(env) = HOOK_ENV.get() else {
        return;
    };
    // The constructed object's own ClassPrivate is authoritative and does not
    // depend on the `FStaticConstructObjectParameters` member layout.
    let class = object
        .checked_add(env.layouts.uobject.class as usize)
        .and_then(|addr| pndm_scan::layout::read_ptr(&M4_MEMORY, addr))
        .unwrap_or(0);
    if !OBJECT_NOTIFICATIONS.matches_class(&env.layouts, &M4_MEMORY, class) {
        return;
    }
    let array = ObjectArray::new(&M4_MEMORY, env.array_global, env.array_layout)
        .with_uobject_layout(env.layouts.uobject);
    // Zero-serial identities are guarded by class and name as well as slot.
    let Some(reference) = StrictObjectRef::capture(&array, ObjPtr::from_raw(object)) else {
        crate::crash::write_line("[PandemoniumLoader] skipping invalid UObject notification");
        return;
    };
    OBJECT_NOTIFICATIONS.dispatch(
        &env.layouts,
        &M4_MEMORY,
        object,
        class,
        &mut |entry, created| {
            // An "inline" subscription may only run on the constructing thread
            // when no Lua entry owns the stack.  If Lua is mid-call, the engine
            // may be inside a ProcessEvent/ImportFileAsTexture2D frame holding
            // its own locks, so always defer in that case.
            if entry.inline && !pndm_lua::in_lua() {
                let _ = catch_unwind(AssertUnwindSafe(|| (entry.callback)(created)));
                return;
            }

            let callback = entry.callback.clone();
            let array_global = env.array_global;
            let array_layout = env.array_layout;
            let uobject = env.layouts.uobject;
            let job = move || {
                let array = ObjectArray::new(&M4_MEMORY, array_global, array_layout)
                    .with_uobject_layout(uobject);
                if let Some(object) = reference.resolve(&array) {
                    let _ = catch_unwind(AssertUnwindSafe(|| callback(object.raw())));
                } else {
                    let stale = STALE_DEFERRED_LOGS.fetch_add(1, Ordering::Relaxed);
                    if stale < STALE_DEFERRED_LOG_LIMIT {
                        crate::crash::write_debug_line(
                            "[PandemoniumLoader] stale UObject in deferred notification",
                        );
                    }
                }
            };
            if pndm_lua::in_lua() {
                pndm_lua::defer(Box::new(job));
            } else {
                pndm_hook::submit(job);
            }
        },
    );
}

extern "system" fn static_construct_dispatch(params: *const u8) -> *mut c_void {
    let original = STATIC_CONSTRUCT_ORIGINAL.load(Ordering::Acquire);
    if original == 0 {
        return core::ptr::null_mut();
    }
    let original: StaticConstructFn = unsafe { core::mem::transmute(original) };
    let mut object: *mut c_void = core::ptr::null_mut();
    let mut called_original = false;
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        pndm_lua::set_wait_reason("StaticConstructObject_Internal");
        object = unsafe { original(params) };
        pndm_lua::clear_wait_reason();
        called_original = true;
        if object.is_null() {
            return;
        }
        publish_created(object as usize);
    }));
    if outcome.is_err() && !called_original {
        pndm_lua::clear_wait_reason();
        object = unsafe { original(params) };
    }
    object
}

extern "system" fn native_dispatcher(
    context: *mut c_void,
    stack: *mut c_void,
    result: *mut c_void,
    id: u64,
) {
    let Some(env) = HOOK_ENV.get() else {
        return;
    };
    let mut called_original = false;
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        let mut call_original = |context: *mut c_void, stack: *mut c_void| {
            if let Some(original) = NATIVE_HOOKS.original(NativeHookId(id)) {
                called_original = true;
                // SAFETY: `original` was read from `UFunction::Func` and
                // validated to be readable native text before the swap.
                let original: unsafe extern "system" fn(*mut c_void, *mut c_void, *mut c_void) =
                    unsafe { core::mem::transmute(original) };
                unsafe { original(context, stack, result) };
            }
        };
        // SAFETY: the engine supplied these arguments to the native thunk.
        unsafe {
            NATIVE_HOOKS.dispatch(
                id,
                &env.layouts,
                &M4_MEMORY,
                env.ops,
                context as usize,
                stack,
                result,
                &mut call_original,
            );
        }
    }));
    if outcome.is_err() && !called_original {
        if let Some(original) = NATIVE_HOOKS.original(NativeHookId(id)) {
            let original: unsafe extern "system" fn(*mut c_void, *mut c_void, *mut c_void) =
                unsafe { core::mem::transmute(original) };
            unsafe { original(context, stack, result) };
        }
    }
}

// ---------------------------------------------------------------------------
// Registration helpers
// ---------------------------------------------------------------------------

/// Resolve `"/Script/Pkg.Class:Function"` to `(UClass*, UFunction*)`.
pub fn resolve_function_path(
    reflection: &mut Reflection<'static, ProcessMemory, EngineNameSource>,
    path: &str,
) -> Result<(ObjPtr, FunctionInfo), String> {
    let (class_path, function_name) = path
        .rsplit_once(':')
        .ok_or_else(|| format!("{path:?} is not /Script/Pkg.Class:Function"))?;
    // Exact path first; a bare class name (`BP_Thing_C`) resolves through the
    // class index.  Both are hash probes with a negative cache.
    let class = reflection
        .find_object_by_path(class_path)
        .or_else(|| {
            let leaf = class_path
                .rsplit(|c| c == '.' || c == '/')
                .next()
                .filter(|name| !name.is_empty())?;
            reflection.find_class_by_name(leaf)
        })
        .ok_or_else(|| format!("class {class_path:?} not found"))?;
    let function = reflection
        .find_function(class, function_name)
        .ok_or_else(|| format!("function {function_name:?} not found on {class_path}"))?;
    Ok((class, function))
}

pub fn register_process_event(
    function: usize,
    pre: Vec<HookCallback>,
    post: Vec<HookCallback>,
) -> HookId {
    PROCESS_EVENT_HOOKS.register(function, pre, post)
}

pub fn unregister_process_event(id: HookId) -> bool {
    PROCESS_EVENT_HOOKS.unregister(id)
}

/// Public M4 API: register pre/post callbacks for
/// `"/Script/Pkg.Class:Function"` (resolved through M2 reflection, including
/// the `SuperStruct` chain).
pub fn hook(
    reflection: &mut Reflection<'static, ProcessMemory, EngineNameSource>,
    path: &str,
    pre: Vec<HookCallback>,
    post: Vec<HookCallback>,
) -> Result<HookId, String> {
    let (_class, function) = resolve_function_path(reflection, path)?;
    let id = StrictObjectRef::capture(reflection.array(), ObjPtr::from_raw(function.address))
        .ok_or("invalid hook UFunction")?;
    let guard = |callback: HookCallback| -> HookCallback {
        Arc::new(move |ctx| {
            if object_array()
                .and_then(|array| id.resolve(&array))
                .is_some()
            {
                callback(ctx);
            } else {
                crate::crash::write_line("[PandemoniumLoader] stale hook UFunction");
            }
        })
    };
    Ok(register_process_event(
        function.address,
        pre.into_iter().map(guard).collect(),
        post.into_iter().map(guard).collect(),
    ))
}

/// Public M4 API: remove a ProcessEvent registration.
pub fn unhook(id: HookId) -> bool {
    unregister_process_event(id)
}

/// Intercept `(helper object, helper function)` for a script-delegate binding.
///
/// The helper UFunction is only a valid `FindFunction` target for the engine's
/// invocation-list call; dispatch skips it and reads the parameter block with
/// the delegate property's signature layout instead.
pub fn register_delegate_hook(
    object: usize,
    function: usize,
    signature: impl Fn() -> Option<usize> + Send + Sync + 'static,
    callback: DelegateCallback,
) -> DelegateId {
    DELEGATE_HOOKS.register(object, function, signature, callback)
}

pub fn unregister_delegate_hook(id: DelegateId) -> bool {
    DELEGATE_HOOKS.unregister(id)
}

pub fn notify_on_new_object(
    base_class: usize,
    inline: bool,
    callback: pndm_ue::NotifyCallback,
) -> NotifyId {
    OBJECT_NOTIFICATIONS.register(base_class, inline, callback)
}

pub fn unregister_notification(id: NotifyId) -> bool {
    OBJECT_NOTIFICATIONS.unregister(id)
}

/// Public M4 API: `NotifyOnNewObject(class_path, callback)`.
pub fn notify_on_new_object_path(
    reflection: &mut Reflection<'static, ProcessMemory, EngineNameSource>,
    class_path: &str,
    inline: bool,
    callback: pndm_ue::NotifyCallback,
) -> Result<NotifyId, String> {
    let class = reflection
        .find_object_by_path(class_path)
        .ok_or_else(|| format!("class {class_path:?} not found"))?;
    Ok(notify_on_new_object(class.raw(), inline, callback))
}

pub fn native_hook(
    function: usize,
    pre: Vec<HookCallback>,
    post: Vec<HookCallback>,
) -> Result<NativeHookId, String> {
    let layouts = HOOK_ENV
        .get()
        .map(|env| env.layouts)
        .ok_or_else(|| "hook environment is not initialised".to_string())?;
    let id = NATIVE_HOOKS.new_id();
    let code = native_thunk(id, native_dispatcher as *const () as usize);
    let thunk = detour::write_executable(&code)
        .map_err(|err| format!("cannot allocate native thunk: {err}"))?;
    let mut writer = |addr: usize, value: usize| write_pointer(addr, value);
    NATIVE_HOOKS.install(
        id,
        &layouts,
        &M4_MEMORY,
        function,
        thunk,
        &mut writer,
        pre,
        post,
    )
}

pub fn unhook_native(id: NativeHookId) -> Result<(), String> {
    let mut writer = |addr: usize, value: usize| write_pointer(addr, value);
    NATIVE_HOOKS.unhook(id, &mut writer)
}

/// Write an 8-byte pointer into engine memory, temporarily making the page
/// writable when needed.
fn write_pointer(addr: usize, value: usize) -> bool {
    if winmem::write_into(addr, &(value as u64).to_le_bytes()) {
        return true;
    }
    use windows_sys::Win32::System::Memory::{VirtualProtect, PAGE_READWRITE};
    let mut old = 0u32;
    // SAFETY: `addr` belongs to a live UFunction; restoring the previous
    // protection immediately afterwards leaves the engine layout unchanged.
    let changed = unsafe {
        VirtualProtect(
            addr as *const c_void,
            core::mem::size_of::<usize>(),
            PAGE_READWRITE,
            &mut old,
        )
    };
    if changed == 0 {
        return false;
    }
    let ok = winmem::write_into(addr, &(value as u64).to_le_bytes());
    let mut ignored = 0u32;
    unsafe {
        VirtualProtect(
            addr as *const c_void,
            core::mem::size_of::<usize>(),
            old,
            &mut ignored,
        );
    }
    ok
}

// ---------------------------------------------------------------------------
// Self-test
// ---------------------------------------------------------------------------

enum M4Message {
    Line(String),
    Done(Result<(), String>),
}

struct M4State {
    reflection: Reflection<'static, ProcessMemory, EngineNameSource>,
    engine: &'static LiveEngine,
    layouts: Layouts,
    bridge: Option<TextBridge>,
    logs: Arc<Mutex<Vec<String>>>,
    get_text_count: Arc<AtomicUsize>,
    version_count: Arc<AtomicUsize>,
    native_count: Arc<AtomicUsize>,
    notify_count: Arc<AtomicUsize>,
    tick_count: Arc<AtomicUsize>,
    hook_ids: Vec<HookId>,
    notification_id: Option<NotifyId>,
    native_id: Option<NativeHookId>,
    tick_path: Option<String>,
    initialized: bool,
    pre_logged: bool,
    start: Option<Instant>,
}

impl M4State {
    fn send(tx: &std::sync::mpsc::Sender<M4Message>, line: impl Into<String>) {
        let _ = tx.send(M4Message::Line(line.into()));
    }

    fn log_callback(
        &self,
        label: &'static str,
        counter: Arc<AtomicUsize>,
        render: impl Fn(&HookCtx<'_>) -> String + Send + Sync + 'static,
    ) -> HookCallback {
        let logs = self.logs.clone();
        Arc::new(move |ctx: &HookCtx<'_>| {
            counter.fetch_add(1, Ordering::SeqCst);
            let line = render(ctx);
            if let Ok(mut logs) = logs.lock() {
                logs.push(format!("M4 hook {label}: {line}"));
            }
        })
    }

    fn find_live_text_block(&mut self) -> Option<ObjPtr> {
        for object in self.reflection.find_all_of(M4_TEXT_BLOCK_CLASS) {
            if self.reflection.is_template_object(object) {
                continue;
            }
            if self
                .reflection
                .name(object)
                .is_some_and(|name| name.starts_with("Default__"))
            {
                continue;
            }
            return Some(object);
        }
        None
    }

    fn find_engine_version(&mut self) -> Option<(ObjPtr, FunctionInfo)> {
        let cdo = self
            .reflection
            .find_all_of("KismetSystemLibrary")
            .into_iter()
            .find(|object| {
                self.reflection
                    .name(*object)
                    .is_some_and(|name| name.starts_with("Default__"))
            })
            .or_else(|| {
                self.reflection
                    .find_object_by_path("/Script/Engine.Default__KismetSystemLibrary")
            })?;
        let class = self.reflection.class(cdo)?;
        let function = self.reflection.find_function(class, "GetEngineVersion")?;
        Some((cdo, function))
    }

    fn call(
        &mut self,
        object: ObjPtr,
        function: usize,
        args: &[Value],
    ) -> Result<pndm_ue::Values, String> {
        call_function(
            &self.layouts,
            &M4_MEMORY,
            self.engine,
            object.raw(),
            function,
            args,
        )
        .map_err(|err| err.to_string())
    }

    fn initialize(&mut self, tx: &std::sync::mpsc::Sender<M4Message>) {
        self.initialized = true;
        self.start = Some(Instant::now());

        // (a) post hooks on TextBlock:GetText and
        // KismetSystemLibrary:GetEngineVersion.
        let bridge = self.bridge;
        let engine = self.engine;
        let layouts = self.layouts;
        let get_text = resolve_function_path(&mut self.reflection, "/Script/UMG.TextBlock:GetText");
        let get_text_function = match get_text {
            Ok((_class, function)) => {
                let counter = self.get_text_count.clone();
                let callback = self.log_callback("GetText post", counter, move |ctx| {
                    let rendered = match ctx.return_value() {
                        Some(Value::TextRaw(bytes)) => bridge
                            .and_then(|bridge| {
                                bridge.to_string(&layouts, &M4_MEMORY, engine, &bytes)
                            })
                            .unwrap_or_else(|| format!("<raw FText {} bytes>", bytes.len())),
                        Some(other) => format!("{other:?}"),
                        None => "<no return value>".to_string(),
                    };
                    format!(
                        "object={:#x} params={} return={rendered:?}",
                        ctx.object(),
                        ctx.params().len()
                    )
                });
                self.hook_ids.push(register_process_event(
                    function.address,
                    Vec::new(),
                    vec![callback],
                ));
                Self::send(
                    tx,
                    format!(
                        "M4 (a) registered ProcessEvent post hook on {}:GetText -> {:?}",
                        "/Script/UMG.TextBlock", function.name
                    ),
                );
                Some(function.address)
            }
            Err(error) => {
                Self::send(tx, format!("M4 (a) GetText hook skipped: {error}"));
                None
            }
        };

        let version = match self.find_engine_version() {
            Some((cdo, function)) => {
                let counter = self.version_count.clone();
                let callback = self.log_callback("GetEngineVersion post", counter, move |ctx| {
                    match ctx.return_value() {
                        Some(Value::Str(text)) => format!("return={text:?}"),
                        other => format!("return={other:?}"),
                    }
                });
                self.hook_ids.push(register_process_event(
                    function.address,
                    Vec::new(),
                    vec![callback],
                ));
                Some((cdo, function))
            }
            None => {
                Self::send(
                    tx,
                    "M4 (a) GetEngineVersion function not found; hook skipped".to_string(),
                );
                None
            }
        };

        // Perform the M3-style calls and verify the hooks fired.
        if let Some(function) = get_text_function {
            match self.find_live_text_block() {
                Some(block) => {
                    let class_name = self
                        .reflection
                        .class_name(block)
                        .unwrap_or_else(|| "?".to_string());
                    match self.call(block, function, &[]) {
                        Ok(values) => {
                            Self::send(
                                tx,
                                format!(
                                    "M4 (a) GetText call on {block} ({class_name}) -> {:?}",
                                    values.return_value
                                ),
                            );
                        }
                        Err(error) => {
                            Self::send(tx, format!("M4 (a) GetText call failed: {error}"));
                        }
                    }
                }
                None => Self::send(
                    tx,
                    "M4 (a) no live UTextBlock found; GetText hook still registered".to_string(),
                ),
            }
        }
        if let Some((cdo, function)) = version {
            match self.call(cdo, function.address, &[]) {
                Ok(values) => Self::send(
                    tx,
                    format!("M4 (a) GetEngineVersion call -> {:?}", values.return_value),
                ),
                Err(error) => {
                    Self::send(tx, format!("M4 (a) GetEngineVersion call failed: {error}"))
                }
            }
        }
        let get_text_posts = self.get_text_count.load(Ordering::SeqCst);
        let version_posts = self.version_count.load(Ordering::SeqCst);
        Self::send(
            tx,
            format!(
                "M4 (a) post-hook counts after calls: GetText={get_text_posts} GetEngineVersion={version_posts} verified={}",
                get_text_posts > 0 || version_posts > 0
            ),
        );

        // (b) NotifyOnNewObject for UMG.TextBlock.
        match self.reflection.find_object_by_path("/Script/UMG.TextBlock") {
            Some(class) => {
                let source = self.reflection.names().source().clone();
                let layouts = self.layouts;
                let logs = self.logs.clone();
                let counter = self.notify_count.clone();
                let callback: pndm_ue::NotifyCallback = Arc::new(move |object| {
                    let index = counter.fetch_add(1, Ordering::SeqCst);
                    if index < M4_MAX_NOTIFY_LOGS {
                        let path = object_path(&M4_MEMORY, &layouts, &source, object)
                            .unwrap_or_else(|| format!("{object:#x}"));
                        let class_name = object_class_name(&M4_MEMORY, &layouts, &source, object)
                            .unwrap_or_else(|| "?".to_string());
                        if let Ok(mut logs) = logs.lock() {
                            logs.push(format!(
                                "M4 (b) new {} #{index}: {} {}",
                                M4_TEXT_BLOCK_CLASS, class_name, path
                            ));
                        }
                    }
                });
                self.notification_id = Some(notify_on_new_object(class.raw(), false, callback));
                Self::send(
                    tx,
                    format!(
                        "M4 (b) NotifyOnNewObject(/Script/UMG.TextBlock) registered at class {class}"
                    ),
                );
            }
            None => Self::send(
                tx,
                "M4 (b) /Script/UMG.TextBlock class not found; notification skipped".to_string(),
            ),
        }

        // (c) pre hook on a function the notice/title screen calls every frame.
        let candidates = [
            "/Script/UMG.UserWidget:Tick",
            "/Script/UMG.UserWidget:ReceiveTick",
            "/Script/Engine.ActorComponent:TickComponent",
            "/Script/Engine.ActorComponent:ReceiveTick",
            "/Script/Engine.Actor:ReceiveTick",
        ];
        let mut tick_hook = None;
        for path in candidates {
            match resolve_function_path(&mut self.reflection, path) {
                Ok((_class, function)) => {
                    tick_hook = Some((path, function));
                    break;
                }
                Err(error) => {
                    Self::send(tx, format!("M4 (c) {path} unavailable: {error}"));
                }
            }
        }
        match tick_hook {
            Some((path, function)) => {
                let counter = self.tick_count.clone();
                let callback: HookCallback = Arc::new(move |_ctx: &HookCtx<'_>| {
                    counter.fetch_add(1, Ordering::SeqCst);
                });
                self.hook_ids.push(register_process_event(
                    function.address,
                    vec![callback],
                    Vec::new(),
                ));
                self.tick_path = Some(path.to_string());
                Self::send(
                    tx,
                    format!(
                        "M4 (c) registered ProcessEvent pre hook on {path} ({:#x})",
                        function.address
                    ),
                );
            }
            None => Self::send(
                tx,
                "M4 (c) no frequent per-frame function found; count skipped".to_string(),
            ),
        }

        // (d) native Func swap on KismetSystemLibrary:GetEngineVersion.
        if let Some((_cdo, function)) = self.find_engine_version() {
            let counter = self.native_count.clone();
            let callback = self.log_callback("native GetEngineVersion", counter, move |ctx| {
                format!("object={:#x} (thunk reached native Func)", ctx.object())
            });
            match native_hook(function.address, vec![callback], Vec::new()) {
                Ok(id) => {
                    self.native_id = Some(id);
                    let native_before = self.native_count.load(Ordering::SeqCst);
                    let first = self.call(_cdo, function.address, &[]);
                    let after_first = self.native_count.load(Ordering::SeqCst);
                    let unhook = unhook_native(id);
                    if unhook.is_ok() {
                        self.native_id = None;
                    }
                    let before_second = self.native_count.load(Ordering::SeqCst);
                    let second = self.call(_cdo, function.address, &[]);
                    let after_second = self.native_count.load(Ordering::SeqCst);
                    Self::send(
                        tx,
                        format!(
                            "M4 (d) native hook installed: call1={:?} count {}->{} thunk_ran={}; unhook={:?}; call2={:?} count {}->{}; restored={}",
                            first.as_ref().map(|values| &values.return_value),
                            native_before,
                            after_first,
                            after_first > native_before,
                            unhook,
                            second.as_ref().map(|values| &values.return_value),
                            before_second,
                            after_second,
                            unhook.is_ok() && after_second == before_second
                        ),
                    );
                }
                Err(error) => {
                    Self::send(tx, format!("M4 (d) native hook skipped: {error}"));
                }
            }
        } else {
            Self::send(
                tx,
                "M4 (d) GetEngineVersion not found; native hook skipped".to_string(),
            );
        }

        Self::send(
            tx,
            format!(
                "M4: hooks installed; observing object creation for {}s (tick count for {}s)",
                M4_NOTIFY_WINDOW.as_secs(),
                M4_TICK_WINDOW.as_secs()
            ),
        );
    }

    fn flush_logs(&self, tx: &std::sync::mpsc::Sender<M4Message>) {
        let lines: Vec<String> = match self.logs.lock() {
            Ok(mut logs) => logs.drain(..).collect(),
            Err(_) => Vec::new(),
        };
        for line in lines {
            Self::send(tx, line);
        }
    }

    fn finish(&mut self, tx: &std::sync::mpsc::Sender<M4Message>) {
        for id in self.hook_ids.drain(..) {
            unregister_process_event(id);
        }
        if let Some(id) = self.notification_id.take() {
            unregister_notification(id);
        }
        if let Some(id) = self.native_id.take() {
            if let Err(error) = unhook_native(id) {
                Self::send(
                    tx,
                    format!("M4: native unhook during shutdown failed: {error}"),
                );
            }
        }
        let notifications = self.notify_count.load(Ordering::SeqCst);
        Self::send(
            tx,
            format!(
                "M4 summary: GetText posts={} GetEngineVersion posts={} tick calls/5s={} native thunks={} new TextBlocks={}",
                self.get_text_count.load(Ordering::SeqCst),
                self.version_count.load(Ordering::SeqCst),
                self.tick_count.load(Ordering::SeqCst),
                self.native_count.load(Ordering::SeqCst),
                notifications
            ),
        );
        let _ = tx.send(M4Message::Done(Ok(())));
    }

    fn step(&mut self, tx: &std::sync::mpsc::Sender<M4Message>) -> bool {
        crate::crash::set_step(crate::crash::STEP_M4_STEP);
        if !self.initialized {
            self.initialize(tx);
            self.pre_logged = false;
        }
        self.flush_logs(tx);
        let start = self.start.unwrap_or_else(Instant::now);
        let now = Instant::now();
        if !self.pre_logged && now >= start + M4_TICK_WINDOW {
            self.pre_logged = true;
            let count = self.tick_count.load(Ordering::SeqCst);
            match &self.tick_path {
                Some(path) => Self::send(
                    tx,
                    format!(
                        "M4 (c) {path}: {count} calls in {}s",
                        M4_TICK_WINDOW.as_secs()
                    ),
                ),
                None => Self::send(
                    tx,
                    format!("M4 (c) no per-frame hook; {count} calls observed"),
                ),
            }
        }
        if now >= start + M4_NOTIFY_WINDOW {
            self.finish(tx);
            return true;
        }
        false
    }
}

fn schedule(state: Arc<Mutex<Option<M4State>>>, tx: std::sync::mpsc::Sender<M4Message>) {
    pndm_hook::submit(move || {
        crate::crash::mark_game_thread();
        // Take the state out of the mutex for the duration of the step.  A
        // step runs engine code and hook callbacks; holding a non-reentrant
        // std::sync::Mutex across them would deadlock if a callback ever comes
        // back through this scheduler.
        let mut owned = match state.lock() {
            Ok(mut slot) => slot.take(),
            Err(poisoned) => poisoned.into_inner().take(),
        };
        let done = match owned.as_mut() {
            Some(owned) => owned.step(&tx),
            None => {
                let _ = tx.send(M4Message::Done(Err(
                    "M4 state was already checked out".to_string()
                )));
                true
            }
        };
        if !done {
            if let Ok(mut slot) = state.lock() {
                *slot = owned;
            }
            schedule(state, tx);
        }
    });
}

/// Construct an object through the detoured `StaticConstructObject_Internal`.
///
/// This is the fallback path; callers only reach it when the reflected
/// `UGameplayStatics::SpawnObject` is unavailable.  `original` is the relay
/// trampoline, so this call deliberately bypasses [`static_construct_dispatch`]
/// (and therefore cannot re-enter the Lua notification path while Lua is still
/// on the stack).  The parameter block is the zeroed UE5 layout from
/// [`pndm_ue::construct`].
pub fn construct_object(
    class: usize,
    outer: Option<usize>,
    name: Option<(u32, u32)>,
    flags: Option<i64>,
    template: Option<usize>,
    copy_transients: bool,
    assume_template_is_archetype: bool,
) -> Result<usize, String> {
    if class == 0 {
        return Err("class is null".to_string());
    }
    let original = STATIC_CONSTRUCT_ORIGINAL.load(Ordering::Acquire);
    if original == 0 {
        return Err("StaticConstructObject_Internal detour is not installed".to_string());
    }
    let (name_index, name_number) = name.unwrap_or((0, 0));
    let params = StaticConstructParameters::new(class, outer.unwrap_or(0), name_index, name_number)
        .with_set_flags(flags.unwrap_or(0) as u32)
        .with_template(template.unwrap_or(0))
        .with_copy_transients(copy_transients)
        .with_assume_template_is_archetype(assume_template_is_archetype);
    // SAFETY: `original` is the trampoline of our relay detour and the
    // zeroed parameter block matches the UE 5.x
    // `FStaticConstructObjectParameters` prefix.  The call only happens on the
    // game thread.
    let construct: StaticConstructFn = unsafe { core::mem::transmute(original) };
    pndm_lua::set_wait_reason("StaticConstructObject_Internal (Lua)");
    let object = unsafe { construct(params.as_ptr()) };
    pndm_lua::clear_wait_reason();
    let object = object as usize;
    if object == 0 {
        return Err("engine returned a null object".to_string());
    }
    // Calling the trampoline bypasses the inline detour, so the outermost
    // construction made from Lua has to publish its own notification.  Nested
    // constructions still go through `static_construct_dispatch`.  The
    // delivery helper defers back into Lua until the constructing call returns.
    publish_created(object);
    Ok(object)
}

/// Everything the Lua host needs from the live engine, built once per run.
pub(crate) struct Runtime {
    pub reflection: Reflection<'static, ProcessMemory, EngineNameSource>,
    pub engine: &'static LiveEngine,
    pub layouts: Layouts,
    pub bridge: Option<TextBridge>,
}

/// Build the live reflection/engine state and install the M3/M4 detours.
///
/// This is the always-on part of M4 (the detours are needed by the Lua host
/// even when the self-tests are disabled).  The self-test calls it too, so
/// there is exactly one installation per process.
pub(crate) fn install_runtime(
    module_base: usize,
    image_size: usize,
    offsets: &Offsets,
    layout: pndm_scan::GUObjectArrayLayout,
    context: CalibratedContext,
    log: &mut Log,
) -> Result<Runtime, String> {
    let install_started = Instant::now();
    let gu_rva = offsets
        .rva("GUObjectArray")
        .ok_or_else(|| "cache has no GUObjectArray RVA".to_string())?;
    let gu = module_base
        .checked_add(gu_rva as usize)
        .ok_or_else(|| "GUObjectArray address overflows".to_string())?;
    let array = ObjectArray::new(&M4_MEMORY, gu, layout);
    let limit = context.name_index_limit;

    let t0 = Instant::now();
    let mut source = EngineNameSource::new(module_base, offsets)?;
    let t1 = Instant::now();
    source.set_fname_layout(context.fname_layout);
    source.set_name_index_limit(limit);
    let engine_names = source.clone();
    let mut reflection = Reflection::new(array, source).with_layouts(context.layouts);
    let t2 = Instant::now();
    let mut engine = LiveEngine::new(module_base, image_size, offsets, engine_names)?;
    let t3 = Instant::now();
    log.log(&format!(
        "M4: setup source {} reflection {} engine {}",
        millis(t1 - t0),
        millis(t2 - t1),
        millis(t3 - t2)
    ));
    engine.set_name_layout(context.fname_layout);
    engine.set_name_index_limit(limit);
    engine.set_layouts(context.layouts);
    let anchors_started = Instant::now();
    let anchors_objects = reflection.count();
    let found = reflection.find_objects_by_paths_direct(&[
        "/Script/CoreUObject.Function",
        "/Script/Engine.Default__KismetTextLibrary",
    ]);
    log.log(&format!(
        "M4: runtime anchors ({} objects, {}; setup {})",
        anchors_objects,
        millis(anchors_started.elapsed()),
        millis(install_started.elapsed())
    ));
    let ufunction_class = found[0].map(|class| class.raw()).unwrap_or(0);
    if ufunction_class == 0 {
        log.log("M4: /Script/CoreUObject.Function not found; UFunction class check disabled");
    }
    engine.set_object_check(gu, layout, ufunction_class);
    let bridge_started = Instant::now();
    let bridge = text_bridge_with_cdo(&mut reflection, found[1], log);
    log.log(&format!("M4: text bridge ({})", millis(bridge_started.elapsed())));
    match bridge {
        Some(bridge) => engine.set_text_bridge(bridge),
        None => log.log("M4: KismetTextLibrary bridge unavailable; FText rendering will be raw"),
    }
    let engine: &'static LiveEngine = Box::leak(Box::new(engine));
    if HOOK_ENV
        .set(HookEnv {
            layouts: context.layouts,
            ops: engine,
            bridge,
            array_global: gu,
            array_layout: layout,
        })
        .is_err()
    {
        log.log("M4: hook environment was already initialised");
    }

    let range = (module_base, module_base.saturating_add(image_size));

    let process_event_rva = offsets
        .rva("ProcessEvent")
        .ok_or_else(|| "cache has no ProcessEvent RVA".to_string())?;
    let process_event = module_base
        .checked_add(process_event_rva as usize)
        .ok_or_else(|| "ProcessEvent address overflows".to_string())?;
    log.log(&format!(
        "M4: installing ProcessEvent relay detour at {process_event:#x} (chaining onto another tool's hook if present)"
    ));
    match detour::install_relay_publishing(
        process_event,
        process_event_dispatch as *const () as usize,
        &PROCESS_EVENT_ORIGINAL,
        range,
        &mut |line| log.log(line),
    ) {
        Ok(hook) => {
            log.log(&format!(
                "M4: ProcessEvent detour installed (trampoline {:#x})",
                hook.trampoline()
            ));
            // The patch intentionally stays installed for the rest of the run.
            core::mem::forget(hook);
        }
        Err(error) => {
            log.log(&format!("M4: cannot install ProcessEvent detour: {error}"));
            return Err(format!("ProcessEvent detour failed: {error}"));
        }
    }

    let construct_rva = offsets
        .rva("StaticConstructObject_Internal")
        .ok_or_else(|| "cache has no StaticConstructObject_Internal RVA".to_string())?;
    let construct = module_base
        .checked_add(construct_rva as usize)
        .ok_or_else(|| "StaticConstructObject_Internal address overflows".to_string())?;
    log.log(&format!(
        "M4: installing StaticConstructObject_Internal relay detour at {construct:#x}"
    ));
    match detour::install_relay_publishing(
        construct,
        static_construct_dispatch as *const () as usize,
        &STATIC_CONSTRUCT_ORIGINAL,
        range,
        &mut |line| log.log(line),
    ) {
        Ok(hook) => {
            log.log(&format!(
                "M4: StaticConstructObject_Internal detour installed (trampoline {:#x})",
                hook.trampoline()
            ));
            core::mem::forget(hook);
        }
        Err(error) => {
            log.log(&format!(
                "M4: cannot install StaticConstructObject_Internal detour: {error}"
            ));
        }
    }

    Ok(Runtime {
        reflection,
        engine,
        layouts: context.layouts,
        bridge,
    })
}

/// Build a fresh reflection view after the runtime was installed by the
/// self-test.  The detours and engine pointer are process-wide; only the name
/// cache / object-array view is per-consumer.
pub(crate) fn runtime_handle(
    module_base: usize,
    offsets: &Offsets,
    layout: pndm_scan::GUObjectArrayLayout,
    context: CalibratedContext,
) -> Result<Runtime, String> {
    let env = HOOK_ENV
        .get()
        .ok_or_else(|| "hook environment is not initialised".to_string())?;
    let gu_rva = offsets
        .rva("GUObjectArray")
        .ok_or_else(|| "cache has no GUObjectArray RVA".to_string())?;
    let gu = module_base
        .checked_add(gu_rva as usize)
        .ok_or_else(|| "GUObjectArray address overflows".to_string())?;
    let array = ObjectArray::new(&M4_MEMORY, gu, layout);
    let limit = context.name_index_limit;
    let mut source = EngineNameSource::new(module_base, offsets)?;
    source.set_fname_layout(context.fname_layout);
    source.set_name_index_limit(limit);
    let reflection = Reflection::new(array, source).with_layouts(env.layouts);
    Ok(Runtime {
        reflection,
        engine: env.ops,
        layouts: env.layouts,
        bridge: env.bridge,
    })
}

/// Install the M4 detours and run the bounded self-test.
pub fn m4_self_test(
    module_base: usize,
    image_size: usize,
    offsets: &Offsets,
    layout: pndm_scan::GUObjectArrayLayout,
    context: CalibratedContext,
    log: &mut Log,
) -> Result<(), String> {
    let started = Instant::now();
    log.log("M4: start");

    let Runtime {
        reflection,
        engine,
        layouts,
        bridge,
    } = install_runtime(module_base, image_size, offsets, layout, context, log)?;

    let state = Arc::new(Mutex::new(Some(M4State {
        reflection,
        engine,
        layouts,
        bridge,
        logs: Arc::new(Mutex::new(Vec::new())),
        get_text_count: Arc::new(AtomicUsize::new(0)),
        version_count: Arc::new(AtomicUsize::new(0)),
        native_count: Arc::new(AtomicUsize::new(0)),
        notify_count: Arc::new(AtomicUsize::new(0)),
        tick_count: Arc::new(AtomicUsize::new(0)),
        hook_ids: Vec::new(),
        notification_id: None,
        native_id: None,
        tick_path: None,
        initialized: false,
        pre_logged: false,
        start: None,
    })));
    let (tx, rx) = std::sync::mpsc::channel();
    schedule(state, tx);
    log.log(&format!(
        "M4: game-thread job queued; budget {}s",
        M4_BUDGET.as_secs()
    ));

    let deadline = started + M4_BUDGET;
    let mut result = Err("M4 self-test did not finish".to_string());
    loop {
        match rx.recv_timeout(M4_POLL) {
            Ok(M4Message::Line(line)) => log.log(&line),
            Ok(M4Message::Done(done)) => {
                result = done;
                break;
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                if Instant::now() >= deadline {
                    log.log(&format!(
                        "M4 self-test: no game-thread progress for {}s",
                        M4_BUDGET.as_secs()
                    ));
                    break;
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                log.log("M4 self-test: job channel disconnected");
                break;
            }
        }
    }

    match &result {
        Ok(()) => log.log(&format!(
            "M4 self-test: done ({})",
            crate::millis(started.elapsed())
        )),
        Err(error) => log.log(&format!("M4 self-test: FAILED: {error}")),
    }
    result
}

// Keep these exports used by the loader API surface even before the Lua layer
// (M6) consumes them directly.
#[allow(dead_code)]
pub fn hook_native_path(
    reflection: &mut Reflection<'static, ProcessMemory, EngineNameSource>,
    path: &str,
    pre: Vec<HookCallback>,
    post: Vec<HookCallback>,
) -> Result<NativeHookId, String> {
    let (_class, function) = resolve_function_path(reflection, path)?;
    native_hook(function.address, pre, post)
}

#[allow(dead_code)]
pub fn notify_path(
    reflection: &mut Reflection<'static, ProcessMemory, EngineNameSource>,
    class_path: &str,
    inline: bool,
    callback: pndm_ue::NotifyCallback,
) -> Result<NotifyId, String> {
    let class = reflection
        .find_object_by_path(class_path)
        .ok_or_else(|| format!("class {class_path:?} not found"))?;
    Ok(notify_on_new_object(class.raw(), inline, callback))
}
