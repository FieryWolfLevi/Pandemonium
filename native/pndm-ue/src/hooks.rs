//! Per-`UFunction` pre/post dispatch and native `Func` swapping (M4).
//!
//! Two registries live here:
//!
//! * [`HookRegistry`] dispatches callbacks for `UObject::ProcessEvent` calls.
//!   The detour itself lives in `pndm-hook`; the shared table it reads is this
//!   module's lock-free snapshot.  A call with no registration for the
//!   `UFunction` checks a per-table bitset first (one atomic load and one word
//!   load), then goes straight to the original function: no allocation, no
//!   lock, no name lookup and no callbacks.
//! * [`NativeHookRegistry`] swaps `UFunction::Func` for a generated thunk that
//!   reaches the script VM path (Blueprint → native calls bypass
//!   `ProcessEvent`).  The registry verifies `FUNC_Native`, remembers the
//!   original pointer and restores exactly that pointer on unhook.
//!
//! Both tables are immutable once published.  Registration builds a new
//! `HashMap`, publishes it with a release store and **leaks the old table**.
//! Hooks are registered a handful of times per process, so the bounded leak
//! buys readers a completely lock-free and allocation-free lookup (an
//! `ArcSwap` would need the same generation discipline, and the crate is not
//! vendored here).
//!
//! `ProcessEvent` callbacks are re-entrancy safe: dispatch holds no lock and
//! keeps all state on the calling thread, so a callback may call
//! `ProcessEvent` (directly or through the M3 call helper) again.

use std::cell::Cell;
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicPtr, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use pndm_scan::layout::Memory;

use crate::call::{
    function_layout, read_param_from_slice, write_param_into_slice, FunctionLayout, ParamLayout,
    CPF_RETURN_PARM, NO_RETURN_VALUE,
};
use crate::layout::Layouts;
use crate::properties::Value;
use crate::EngineOps;

/// `FUNC_Native`: the function has a native `UFunction::Func` entry point.
pub const FUNC_NATIVE: u32 = 0x0000_0400;
/// `FUNC_Static`: the function does not use its object as `this`.
pub const FUNC_STATIC: u32 = 0x0000_2000;

/// Maximum nested hook dispatch depth.  Beyond this a call goes straight to
/// the original function, so a callback that re-enters the same hook cannot
/// recurse into the Lua host forever.
const MAX_HOOK_DEPTH: u32 = 8;

thread_local! {
    static HOOK_DEPTH: Cell<u32> = const { Cell::new(0) };
}

/// RAII depth guard.  `enter` returns `None` when the limit is reached; the
/// caller then skips callbacks but still runs the original function.
struct DepthGuard;

impl DepthGuard {
    fn enter() -> Option<Self> {
        HOOK_DEPTH.with(|depth| {
            let next = depth.get().saturating_add(1);
            if next > MAX_HOOK_DEPTH {
                None
            } else {
                depth.set(next);
                Some(Self)
            }
        })
    }
}

impl Drop for DepthGuard {
    fn drop(&mut self) {
        HOOK_DEPTH.with(|depth| depth.set(depth.get().saturating_sub(1)));
    }
}

fn run_callback(callback: &HookCallback, ctx: &HookCtx<'_>) {
    // A panicking mod callback must never unwind through the engine frame.
    let _ = catch_unwind(AssertUnwindSafe(|| callback(ctx)));
}

/// A boxed callback shared between registrations and in-flight dispatch.
pub type HookCallback = Arc<dyn Fn(&HookCtx<'_>) + Send + Sync>;

/// Identity of a ProcessEvent registration.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct HookId(pub u64);

/// Identity of a native `Func`-swap registration.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct NativeHookId(pub u64);

/// Identity of one intercepted script-delegate binding.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct DelegateId(pub u64);

/// Callback invoked when a bound multicast/single delegate reaches one of our
/// helper objects.
pub type DelegateCallback = Arc<dyn Fn(&HookCtx<'_>) + Send + Sync>;

/// What a callback sees for one intercepted call.
///
/// `object`/`function` are the live `UObject*`/`UFunction*` addresses.  The
/// parameter block belongs to the original call and is read/written in place,
/// so a pre-callback's changes reach the original function and a post
/// callback's return rewrite reaches the caller.
pub struct HookCtx<'a> {
    object: usize,
    function: usize,
    parms: *mut u8,
    parms_len: usize,
    layout: Option<FunctionLayout>,
    layouts: &'a Layouts,
    memory: &'a dyn Memory,
    ops: &'a dyn EngineOps,
    skip: Cell<bool>,
    result_is_direct: bool,
}

impl<'a> HookCtx<'a> {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        layouts: &'a Layouts,
        memory: &'a dyn Memory,
        ops: &'a dyn EngineOps,
        object: usize,
        function: usize,
        parms: *mut u8,
        parms_len: usize,
        layout: Option<FunctionLayout>,
    ) -> Self {
        Self {
            object,
            function,
            parms,
            parms_len,
            layout,
            layouts,
            memory,
            ops,
            skip: Cell::new(false),
            result_is_direct: false,
        }
    }

    /// The `UObject*` the function was called on (the `this` argument).
    pub fn object(&self) -> usize {
        self.object
    }

    /// The `UFunction*` being dispatched.
    pub fn function(&self) -> usize {
        self.function
    }

    /// Raw engine parameter block.
    ///
    /// For `ProcessEvent` hooks this points at the function's `ParmsSize`
    /// block.  For a native `Func` hook (which has no marshalled parameter
    /// block there) it points at the engine's result slot.  Reading parameters
    /// through `FFrame` is M6 work.
    pub fn parms_ptr(&self) -> *mut u8 {
        self.parms
    }

    /// The engine's result pointer for a native `Func` hook (the same address
    /// [`HookCtx::parms_ptr`] returns); `null` for `ProcessEvent` hooks.
    pub fn result_ptr(&self) -> *mut u8 {
        if self.result_is_direct {
            self.parms
        } else {
            core::ptr::null_mut()
        }
    }

    fn mark_native_result(&mut self) {
        self.result_is_direct = true;
    }

    /// Length of the parameter block (`UFunction::ParmsSize`), or `0` when the
    /// call has no marshalled parameters.
    pub fn parms_len(&self) -> usize {
        self.parms_len
    }

    /// Parameters in declaration order (the return value included when the
    /// walk found it).  Empty when the parameter layout could not be read.
    pub fn params(&self) -> &[ParamLayout] {
        self.layout
            .as_ref()
            .map(|layout| layout.params.as_slice())
            .unwrap_or(&[])
    }

    /// The full parameter layout, cloned so a caller that must marshal a
    /// callback to another thread can rebuild an equivalent [`HookCtx`].
    pub fn function_layout(&self) -> Option<FunctionLayout> {
        self.layout.clone()
    }

    /// The raw parameter block as bytes, when one exists.
    pub fn parms_bytes(&self) -> Option<&[u8]> {
        if self.parms.is_null() || self.parms_len == 0 {
            return None;
        }
        // SAFETY: the detour passes the engine's own ParmsSize block and only
        // reads it while the original call is suspended in our handler.
        Some(unsafe { core::slice::from_raw_parts(self.parms as *const u8, self.parms_len) })
    }

    /// Read a parameter by declaration index.
    pub fn read_param(&self, index: usize) -> Option<Value> {
        let param = self.params().get(index)?;
        let bytes = self.parms_bytes()?;
        read_param_from_slice(self.layouts, self.memory, self.ops, param, bytes)
    }

    /// Read the first parameter whose name matches.
    pub fn read_param_named(&self, name: &str) -> Option<Value> {
        let index = self
            .params()
            .iter()
            .position(|param| param.name.as_deref() == Some(name))?;
        self.read_param(index)
    }

    /// Rewrite a parameter by declaration index.
    ///
    /// The write goes into the live engine block; the original function then
    /// observes the new value.
    pub fn write_param(&self, index: usize, value: &Value) -> Result<(), String> {
        let param = self
            .params()
            .get(index)
            .ok_or_else(|| format!("no parameter #{index}"))?
            .clone();
        self.write_layout_param(&param, value)
    }

    /// Rewrite the first parameter whose name matches.
    pub fn write_param_named(&self, name: &str, value: &Value) -> Result<(), String> {
        let param = self
            .params()
            .iter()
            .find(|param| param.name.as_deref() == Some(name))
            .ok_or_else(|| format!("no parameter named {name:?}"))?
            .clone();
        self.write_layout_param(&param, value)
    }

    fn write_layout_param(&self, param: &ParamLayout, value: &Value) -> Result<(), String> {
        if self.parms.is_null() {
            return Err("no parameter block is available for this call".to_string());
        }
        let bytes = self
            .parms_bytes()
            .ok_or_else(|| "parameter block is unavailable".to_string())?
            .to_vec();
        let mut owned = bytes;
        write_param_into_slice(
            self.layouts,
            self.memory,
            self.ops,
            param,
            &mut owned,
            value,
        )
        .map_err(|err| err.to_string())?;
        // SAFETY: `owned` has exactly `parms_len` bytes (checked by the packer)
        // and aliases the engine block whose lifetime covers this call.
        unsafe {
            core::ptr::copy_nonoverlapping(owned.as_ptr(), self.parms, owned.len());
        }
        Ok(())
    }

    /// Index of the return-value parameter, if present.
    pub fn return_index(&self) -> Option<usize> {
        self.layout.as_ref().and_then(FunctionLayout::return_index)
    }

    /// Read the current return value (pre-callbacks see the zeroed slot,
    /// post-callbacks see what the original function wrote).
    pub fn return_value(&self) -> Option<Value> {
        self.read_param(self.return_index()?)
    }

    /// Rewrite the return value; only meaningful in a post callback, but a pre
    /// callback that also skips the original can use it to synthesise one.
    pub fn write_return(&self, value: &Value) -> Result<(), String> {
        let index = self
            .return_index()
            .ok_or_else(|| "the function has no return value".to_string())?;
        self.write_param(index, value)
    }

    /// Ask the dispatcher not to call the original function.
    pub fn request_skip_original(&self) {
        self.skip.set(true);
    }

    pub fn skip_requested(&self) -> bool {
        self.skip.get()
    }

    /// Convenience for a return parameter flagged through an explicit offset
    /// that the flag walk did not mark.
    pub fn has_return(&self) -> bool {
        self.layout
            .as_ref()
            .map(|layout| {
                layout.return_offset != NO_RETURN_VALUE
                    || layout.params.iter().any(|param| param.is_return())
            })
            .unwrap_or(false)
    }

    /// The `CPF_ReturnParm` flag (kept here so callbacks do not need the
    /// constant import).
    pub fn return_flags() -> u64 {
        CPF_RETURN_PARM
    }
}

// ---------------------------------------------------------------------------
// ProcessEvent registry
// ---------------------------------------------------------------------------

#[derive(Clone)]
pub(crate) struct HookEntry {
    id: HookId,
    pre: Vec<HookCallback>,
    post: Vec<HookCallback>,
}

/// Number of 64-bit words in the per-registry function filter.  16 KiB of
/// bitset covers 131072 pointer hashes; collisions only cause a HashMap lookup.
const FILTER_WORDS: usize = 2048;

struct HookTable {
    map: HashMap<usize, Vec<HookEntry>>,
    /// Bloom-style bitset of hooked `UFunction*` values.  The detour checks
    /// this before the map: a clear bit proves there is no registration, so the
    /// no-hook path is one atomic load plus one word load (no hash, no lock, no
    /// allocation, no name lookup).
    filter: Vec<u64>,
}

impl HookTable {
    fn new(map: HashMap<usize, Vec<HookEntry>>) -> Self {
        let mut filter = vec![0u64; FILTER_WORDS];
        for function in map.keys() {
            let (word, bit) = filter_slot(*function);
            filter[word] |= bit;
        }
        Self { map, filter }
    }

    fn may_contain(&self, function: usize) -> bool {
        let (word, bit) = filter_slot(function);
        self.filter.get(word).is_some_and(|value| value & bit != 0)
    }
}

fn filter_slot(function: usize) -> (usize, u64) {
    // Mix the pointer so nearby UFunction objects do not share a word.
    let mut value = function as u64;
    value ^= value >> 33;
    value = value.wrapping_mul(0xff51_afd7_ed55_8ccd);
    value ^= value >> 33;
    let index = (value as usize) & (FILTER_WORDS * 64 - 1);
    (index / 64, 1u64 << (index % 64))
}

/// Lock-free, immutable-snapshot registry keyed by `UFunction*`.
pub struct HookRegistry {
    current: AtomicPtr<HookTable>,
    next_id: AtomicU64,
    /// Serialises the read-modify-publish writers so two concurrent
    /// registrations cannot lose each other's entry.
    write_lock: Mutex<()>,
}

impl HookRegistry {
    pub const fn new() -> Self {
        Self {
            current: AtomicPtr::new(core::ptr::null_mut()),
            next_id: AtomicU64::new(1),
            write_lock: Mutex::new(()),
        }
    }

    fn table(&self) -> Option<&'static HookTable> {
        let ptr = self.current.load(Ordering::Acquire);
        if ptr.is_null() {
            return None;
        }
        // SAFETY: published tables are never freed (see the module notes).
        Some(unsafe { &*ptr })
    }

    /// Publish `next`, leaking the replaced table.
    fn publish(&self, next: HookTable) {
        let boxed = Box::new(next);
        let ptr = Box::into_raw(boxed);
        self.current.store(ptr, Ordering::Release);
    }

    fn snapshot(&self) -> HashMap<usize, Vec<HookEntry>> {
        self.table()
            .map(|table| table.map.clone())
            .unwrap_or_default()
    }

    /// Register pre/post callbacks for `function`.
    pub fn register(
        &self,
        function: usize,
        pre: Vec<HookCallback>,
        post: Vec<HookCallback>,
    ) -> HookId {
        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let id = HookId(self.next_id.fetch_add(1, Ordering::Relaxed));
        let mut map = self.snapshot();
        map.entry(function)
            .or_default()
            .push(HookEntry { id, pre, post });
        self.publish(HookTable::new(map));
        id
    }

    /// Remove one registration.  Returns whether it existed.
    pub fn unregister(&self, id: HookId) -> bool {
        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let Some(table) = self.table() else {
            return false;
        };
        let mut removed = false;
        let mut map = table.map.clone();
        for entries in map.values_mut() {
            let before = entries.len();
            entries.retain(|entry| entry.id != id);
            removed |= entries.len() != before;
        }
        map.retain(|_, entries| !entries.is_empty());
        if removed {
            self.publish(HookTable::new(map));
        }
        removed
    }

    /// Whether any callback is registered for `function` (diagnostics/tests).
    pub fn has_hook(&self, function: usize) -> bool {
        self.table()
            .and_then(|table| table.map.get(&function))
            .is_some_and(|entries| !entries.is_empty())
    }

    /// Number of registered callbacks (pre and post) for `function`.
    pub fn callback_count(&self, function: usize) -> usize {
        self.table()
            .and_then(|table| table.map.get(&function))
            .map(|entries| {
                entries
                    .iter()
                    .map(|entry| entry.pre.len() + entry.post.len())
                    .sum()
            })
            .unwrap_or(0)
    }

    /// The fast path: one atomic load plus one bitset word.  `None` means "call
    /// the original with no allocation, lock, hash or name lookup".
    pub(crate) fn hooks_for(&self, function: usize) -> Option<&'static [HookEntry]> {
        let table = self.table()?;
        if !table.may_contain(function) {
            return None;
        }
        table
            .map
            .get(&function)
            .map(|entries| entries.as_slice())
            .filter(|entries| !entries.is_empty())
    }
}

impl Default for HookRegistry {
    fn default() -> Self {
        Self::new()
    }
}

// ---------------------------------------------------------------------------
// Script-delegate dispatch registry
// ---------------------------------------------------------------------------

#[derive(Clone)]
struct DelegateEntry {
    /// The delegate property's signature function.  Its parameter layout is
    /// the layout of the parameter block that the engine passes to the bound
    /// helper function, not the helper function's own (unrelated) layout.
    signature: Arc<dyn Fn() -> Option<usize> + Send + Sync>,
    callback: DelegateCallback,
}

struct DelegateTable {
    map: HashMap<(usize, usize), (u64, DelegateEntry)>,
}

/// Registry for `(helper object, helper UFunction)` pairs that stand in for a
/// Lua callback in an engine script-delegate invocation list.
///
/// A script delegate entry is just `{ weak object, function name }`.  We add a
/// rooted helper object with a real `UFunction` and intercept that exact
/// `ProcessEvent` pair before the function runs.  The parameter block still
/// belongs to the delegate's signature function, so dispatch builds the
/// [`HookCtx`] from `signature` and reuses the normal hook parameter reader.
pub struct DelegateRegistry {
    current: AtomicPtr<DelegateTable>,
    next_id: AtomicU64,
    write_lock: Mutex<()>,
}

impl DelegateRegistry {
    pub const fn new() -> Self {
        Self {
            current: AtomicPtr::new(core::ptr::null_mut()),
            next_id: AtomicU64::new(1),
            write_lock: Mutex::new(()),
        }
    }

    fn table(&self) -> Option<&'static DelegateTable> {
        let ptr = self.current.load(Ordering::Acquire);
        if ptr.is_null() {
            return None;
        }
        // SAFETY: published tables are never freed (same discipline as the
        // hook registries above).
        Some(unsafe { &*ptr })
    }

    fn publish(&self, next: DelegateTable) {
        let ptr = Box::into_raw(Box::new(next));
        self.current.store(ptr, Ordering::Release);
    }

    /// Register `(object, function)` as a delegate helper pair.
    pub fn register(
        &self,
        object: usize,
        function: usize,
        signature: impl Fn() -> Option<usize> + Send + Sync + 'static,
        callback: DelegateCallback,
    ) -> DelegateId {
        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let id = DelegateId(self.next_id.fetch_add(1, Ordering::Relaxed));
        let mut map = self
            .table()
            .map(|table| table.map.clone())
            .unwrap_or_default();
        map.insert(
            (object, function),
            (
                id.0,
                DelegateEntry {
                    signature: Arc::new(signature),
                    callback,
                },
            ),
        );
        self.publish(DelegateTable { map });
        id
    }

    /// Remove one registration.  Returns whether it existed.
    pub fn unregister(&self, id: DelegateId) -> bool {
        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let Some(table) = self.table() else {
            return false;
        };
        let mut removed = false;
        let mut map = table.map.clone();
        map.retain(|_, (candidate, _)| {
            if *candidate == id.0 {
                removed = true;
                false
            } else {
                true
            }
        });
        if removed {
            self.publish(DelegateTable { map });
        }
        removed
    }

    fn entry(&self, object: usize, function: usize) -> Option<DelegateEntry> {
        let table = self.table()?;
        table
            .map
            .get(&(object, function))
            .map(|(_, entry)| entry.clone())
    }

    /// Whether `(object, function)` is currently intercepted (diagnostics).
    pub fn has_binding(&self, object: usize, function: usize) -> bool {
        self.table()
            .is_some_and(|table| table.map.contains_key(&(object, function)))
    }
}

impl Default for DelegateRegistry {
    fn default() -> Self {
        Self::new()
    }
}

/// Dispatch one `ProcessEvent` call.
///
/// With no registration for `function` this is the hot path: an atomic load and
/// a `HashMap` lookup, then `call_original()`.  Nothing is allocated.  When
/// callbacks exist, the parameter chain is walked once, every pre callback
/// runs in registration order, the original is called unless a pre callback
/// requested a skip, and every post callback runs (also after a skip, so a
/// post callback can synthesise the return value).
#[allow(clippy::too_many_arguments)]
pub fn dispatch_process_event(
    registry: &HookRegistry,
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    object: usize,
    function: usize,
    parms: *mut u8,
    call_original: &mut dyn FnMut(),
) {
    dispatch_process_event_with_delegates(
        registry,
        None,
        layouts,
        memory,
        ops,
        object,
        function,
        parms,
        call_original,
    );
}

/// Same as [`dispatch_process_event`], with an optional script-delegate table.
///
/// A matching delegate helper pair is handled first: the delegate's signature
/// layout is used to read the engine parameter block, the Lua callback runs,
/// and the helper's original function is never called (it exists only to make
/// the engine accept the invocation list entry).
#[allow(clippy::too_many_arguments)]
pub fn dispatch_process_event_with_delegates(
    registry: &HookRegistry,
    delegates: Option<&DelegateRegistry>,
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    object: usize,
    function: usize,
    parms: *mut u8,
    call_original: &mut dyn FnMut(),
) {
    if let Some(delegate) = delegates.and_then(|table| table.entry(object, function)) {
        let entry = delegate;
        // Never decode a parameter block through a stale signature.
        let Some(signature) = (entry.signature)() else {
            return;
        };
        // Deep re-entry falls back to the real function, exactly like a normal
        // hook.  The helper UFunction is never a game function, but running it
        // is still safer than unbounded recursion.
        let Some(_depth) = DepthGuard::enter() else {
            call_original();
            return;
        };
        let layout = function_layout(layouts, memory, ops, signature).ok();
        let parms_len = layout.as_ref().map(|layout| layout.parms_size).unwrap_or(0);
        let ctx = HookCtx::new(
            layouts, memory, ops, object, signature, parms, parms_len, layout,
        );
        run_callback(&entry.callback, &ctx);
        return;
    }

    let Some(entries) = registry.hooks_for(function) else {
        call_original();
        return;
    };
    // Deep re-entry (a callback calling the hooked function again) falls back
    // to the original function without running callbacks.
    let Some(_depth) = DepthGuard::enter() else {
        call_original();
        return;
    };

    let layout = function_layout(layouts, memory, ops, function).ok();
    let parms_len = layout.as_ref().map(|layout| layout.parms_size).unwrap_or(0);
    let ctx = HookCtx::new(
        layouts, memory, ops, object, function, parms, parms_len, layout,
    );

    for entry in entries {
        for callback in &entry.pre {
            // A panicking pre-callback is isolated and must not prevent the
            // original from running.
            pndm_hook::perf::record_pe_hook();
            run_callback(callback, &ctx);
        }
    }
    if !ctx.skip_requested() {
        call_original();
    }
    for entry in entries {
        for callback in &entry.post {
            pndm_hook::perf::record_pe_hook();
            run_callback(callback, &ctx);
        }
    }
}

// ---------------------------------------------------------------------------
// Native Func-swap registry
// ---------------------------------------------------------------------------

#[derive(Clone)]
struct NativeEntry {
    function: usize,
    func_slot: usize,
    original: usize,
    pre: Vec<HookCallback>,
    post: Vec<HookCallback>,
}

struct NativeTable {
    by_id: HashMap<u64, NativeEntry>,
    by_function: HashMap<usize, u64>,
    /// Original `Func` pointers of unregistered hooks.  A thread that already
    /// loaded a thunk before `unhook` restored the slot can still reach the
    /// dispatcher with this id; it must call the original, not run callbacks.
    retired: HashMap<u64, usize>,
}

/// Registry for `UFunction::Func` swaps (native calls that bypass
/// `ProcessEvent`).
pub struct NativeHookRegistry {
    current: AtomicPtr<NativeTable>,
    next_id: AtomicU64,
    write_lock: Mutex<()>,
}

/// Write a 64-bit value at an absolute address.  Returns `false` on failure.
pub type PointerWriter<'a> = dyn FnMut(usize, usize) -> bool + 'a;

impl NativeHookRegistry {
    pub const fn new() -> Self {
        Self {
            current: AtomicPtr::new(core::ptr::null_mut()),
            next_id: AtomicU64::new(1),
            write_lock: Mutex::new(()),
        }
    }

    fn table(&self) -> Option<&'static NativeTable> {
        let ptr = self.current.load(Ordering::Acquire);
        if ptr.is_null() {
            return None;
        }
        // SAFETY: published tables are never freed.
        Some(unsafe { &*ptr })
    }

    fn publish(&self, next: NativeTable) {
        let ptr = Box::into_raw(Box::new(next));
        self.current.store(ptr, Ordering::Release);
    }

    /// Allocate an id before generating a thunk (the thunk embeds it).
    pub fn new_id(&self) -> NativeHookId {
        NativeHookId(self.next_id.fetch_add(1, Ordering::Relaxed))
    }

    /// Install a native hook on `function` by writing `thunk` to its `Func`
    /// field.  Rejects non-native functions and duplicate registrations.
    #[allow(clippy::too_many_arguments)]
    pub fn install(
        &self,
        id: NativeHookId,
        layouts: &Layouts,
        memory: &dyn Memory,
        function: usize,
        thunk: usize,
        writer: &mut PointerWriter<'_>,
        pre: Vec<HookCallback>,
        post: Vec<HookCallback>,
    ) -> Result<NativeHookId, String> {
        if function == 0 {
            return Err("native hook target is null".to_string());
        }
        if thunk == 0 {
            return Err("native hook thunk is null".to_string());
        }
        let func_slot = function
            .checked_add(layouts.ufunction.func as usize)
            .ok_or_else(|| "UFunction::Func address overflows".to_string())?;
        let mut bytes = [0u8; 4];
        if !memory.read_into(
            function
                .checked_add(layouts.ufunction.function_flags as usize)
                .ok_or_else(|| "UFunction::FunctionFlags address overflows".to_string())?,
            &mut bytes,
        ) {
            return Err(format!("cannot read FunctionFlags of {function:#x}"));
        }
        let flags = u32::from_le_bytes(bytes);
        if flags & FUNC_NATIVE == 0 {
            return Err(format!(
                "UFunction {function:#x} is not FUNC_Native (flags {flags:#x})"
            ));
        }
        let mut pointer = [0u8; 8];
        if !memory.read_into(func_slot, &mut pointer) {
            return Err(format!("cannot read UFunction::Func at {func_slot:#x}"));
        }
        let original = usize::try_from(u64::from_le_bytes(pointer))
            .map_err(|_| "original Func does not fit in usize".to_string())?;
        if original == 0 {
            return Err(format!("UFunction {function:#x} has a null Func"));
        }

        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let current = self.table();
        if current.is_some_and(|table| table.by_function.contains_key(&function)) {
            return Err(format!("UFunction {function:#x} is already native-hooked"));
        }
        let previous_by_id = current.map(|table| table.by_id.clone()).unwrap_or_default();
        let previous_by_function = current
            .map(|table| table.by_function.clone())
            .unwrap_or_default();
        let retired = current
            .map(|table| table.retired.clone())
            .unwrap_or_default();

        let mut by_id = previous_by_id.clone();
        let mut by_function = previous_by_function.clone();
        by_id.insert(
            id.0,
            NativeEntry {
                function,
                func_slot,
                original,
                pre,
                post,
            },
        );
        by_function.insert(function, id.0);
        // Publish the table entry *before* installing the thunk.  Once the
        // write is visible, any thread that reaches the thunk can find its id;
        // before the write, new calls still execute the original Func.
        self.publish(NativeTable {
            by_id,
            by_function,
            retired: retired.clone(),
        });
        if !writer(func_slot, thunk) {
            // Undo the publication so the failed install leaves no entry.
            self.publish(NativeTable {
                by_id: previous_by_id,
                by_function: previous_by_function,
                retired,
            });
            return Err(format!("cannot write UFunction::Func at {func_slot:#x}"));
        }
        Ok(id)
    }

    /// Restore the original `Func` and remove the registration.
    ///
    /// The pointer is restored *before* the table is replaced, so an
    /// in-flight thunk either still finds its entry or cannot be reached from
    /// new calls anymore.  A failed write leaves the registration intact.
    pub fn unhook(&self, id: NativeHookId, writer: &mut PointerWriter<'_>) -> Result<(), String> {
        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let Some(table) = self.table() else {
            return Err(format!("native hook {id:?} is not registered"));
        };
        let Some(entry) = table.by_id.get(&id.0).cloned() else {
            return Err(format!("native hook {id:?} is not registered"));
        };
        if !writer(entry.func_slot, entry.original) {
            return Err(format!(
                "cannot restore UFunction::Func at {:#x}",
                entry.func_slot
            ));
        }
        let mut by_id = table.by_id.clone();
        let mut by_function = table.by_function.clone();
        let mut retired = table.retired.clone();
        by_id.remove(&id.0);
        by_function.remove(&entry.function);
        // Keep the original reachable for a thunk call that was already in
        // flight when the slot was restored.
        retired.insert(id.0, entry.original);
        self.publish(NativeTable {
            by_id,
            by_function,
            retired,
        });
        Ok(())
    }

    /// Dispatch a thunk invocation.  `id` comes from the generated thunk's
    /// fourth argument; callbacks see the object/function and (for post
    /// callbacks) the engine result pointer.  Parameter access through `FFrame`
    /// is M6 work.
    ///
    /// # Safety
    /// `object`, `stack`, and `result` must be valid arguments for the original
    /// native function retained by the thunk, including for a stale invocation.
    #[allow(clippy::too_many_arguments)]
    pub unsafe fn dispatch(
        &self,
        id: u64,
        layouts: &Layouts,
        memory: &dyn Memory,
        ops: &dyn EngineOps,
        object: usize,
        stack: *mut core::ffi::c_void,
        result: *mut core::ffi::c_void,
        call_original: &mut dyn FnMut(*mut core::ffi::c_void, *mut core::ffi::c_void),
    ) {
        let Some(table) = self.table() else {
            call_original(object as *mut core::ffi::c_void, stack);
            return;
        };
        let Some(entry) = table.by_id.get(&id) else {
            // A stale thunk after unhook: the table retains its original
            // pointer, so call that instead of returning into the VM.
            if let Some(original) = table.retired.get(&id).copied() {
                let original: unsafe extern "system" fn(
                    *mut core::ffi::c_void,
                    *mut core::ffi::c_void,
                    *mut core::ffi::c_void,
                ) = unsafe { core::mem::transmute(original) };
                unsafe { original(object as *mut core::ffi::c_void, stack, result) };
                return;
            }
            call_original(object as *mut core::ffi::c_void, stack);
            return;
        };
        // Deep re-entry falls back to the original function.
        let Some(_depth) = DepthGuard::enter() else {
            call_original(object as *mut core::ffi::c_void, stack);
            return;
        };
        let mut ctx = HookCtx::new(
            layouts,
            memory,
            ops,
            object,
            entry.function,
            result as *mut u8,
            0,
            None,
        );
        ctx.mark_native_result();
        for callback in &entry.pre {
            run_callback(callback, &ctx);
        }
        if !ctx.skip_requested() {
            call_original(object as *mut core::ffi::c_void, stack);
        }
        for callback in &entry.post {
            run_callback(callback, &ctx);
        }
    }

    pub fn has_hook(&self, function: usize) -> bool {
        self.table()
            .is_some_and(|table| table.by_function.contains_key(&function))
    }

    pub fn original(&self, id: NativeHookId) -> Option<usize> {
        let table = self.table()?;
        table
            .by_id
            .get(&id.0)
            .map(|entry| entry.original)
            .or_else(|| table.retired.get(&id.0).copied())
    }
}

impl Default for NativeHookRegistry {
    fn default() -> Self {
        Self::new()
    }
}

/// Machine code for a native `Func` thunk:
///
/// ```text
/// mov r9, id          ; 4th Windows x64 argument (rcx, rdx, r8, r9)
/// mov rax, dispatcher
/// jmp rax
/// ```
///
/// The engine calls `Func(UObject* Context, FFrame& Stack, void* Result)`.
/// `r9` is volatile in that signature, so using it for the registration id
/// leaves every engine-visible argument untouched.  The `jmp` (not `call`)
/// keeps the caller's return address intact, so the C++ dispatcher can return
/// straight to the script VM.
pub fn native_thunk(id: NativeHookId, dispatcher: usize) -> Vec<u8> {
    let mut code = Vec::with_capacity(22);
    code.extend_from_slice(&[0x49, 0xb9]); // mov r9, imm64
    code.extend_from_slice(&id.0.to_le_bytes());
    code.extend_from_slice(&[0x48, 0xb8]); // mov rax, imm64
    code.extend_from_slice(&(dispatcher as u64).to_le_bytes());
    code.extend_from_slice(&[0xff, 0xe0]); // jmp rax
    code
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_thunk_loads_id_and_dispatcher() {
        let code = native_thunk(NativeHookId(0x1122_3344_5566_7788), 0x7fff_0000_1234);
        assert_eq!(&code[..2], &[0x49, 0xb9]);
        assert_eq!(
            u64::from_le_bytes(code[2..10].try_into().unwrap()),
            0x1122_3344_5566_7788
        );
        assert_eq!(&code[10..12], &[0x48, 0xb8]);
        assert_eq!(
            u64::from_le_bytes(code[12..20].try_into().unwrap()),
            0x7fff_0000_1234
        );
        assert_eq!(&code[20..22], &[0xff, 0xe0]);
    }

    #[test]
    fn empty_registry_is_the_fast_path() {
        let registry = HookRegistry::new();
        assert!(!registry.has_hook(0x1234));
        assert!(registry.hooks_for(0x1234).is_none());
        assert_eq!(registry.callback_count(0x1234), 0);
    }

    #[test]
    fn function_filter_rejects_unregistered_pointers_first() {
        let registry = HookRegistry::new();
        registry.register(0x1000, vec![], vec![]);
        assert!(registry.hooks_for(0x1000).is_some());
        assert!(registry.hooks_for(0x2000).is_none());
        assert!(!registry.has_hook(0x2000));
    }

    #[test]
    fn unregister_removes_only_the_requested_entry() {
        let registry = HookRegistry::new();
        let first = registry.register(0x10, vec![], vec![]);
        let second = registry.register(0x10, vec![], vec![]);
        assert_eq!(registry.hooks_for(0x10).unwrap().len(), 2);
        assert!(registry.unregister(first));
        assert_eq!(registry.hooks_for(0x10).unwrap().len(), 1);
        assert!(!registry.unregister(first));
        assert!(registry.unregister(second));
        assert!(registry.hooks_for(0x10).is_none());
    }

    #[test]
    fn concurrent_registrations_do_not_lose_entries() {
        let registry = Arc::new(HookRegistry::new());
        let mut threads = Vec::new();
        for _ in 0..8 {
            let registry = registry.clone();
            threads.push(std::thread::spawn(move || {
                for _ in 0..50 {
                    registry.register(0x20, vec![], vec![]);
                }
            }));
        }
        for thread in threads {
            thread.join().unwrap();
        }
        assert_eq!(registry.callback_count(0x20), 0);
        assert_eq!(registry.hooks_for(0x20).unwrap().len(), 400);
    }

    struct FakeMemory(Vec<u8>);

    impl Memory for FakeMemory {
        fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
            let Some(bytes) = self.0.get(addr..addr.saturating_add(buf.len())) else {
                return false;
            };
            buf.copy_from_slice(bytes);
            true
        }
    }

    fn native_target() -> (FakeMemory, usize, usize) {
        let layouts = Layouts::default();
        let function = 0x1000usize;
        let func_slot = function + layouts.ufunction.func as usize;
        let mut memory = FakeMemory(vec![0u8; 0x2000]);
        memory.0[function + layouts.ufunction.function_flags as usize
            ..function + layouts.ufunction.function_flags as usize + 4]
            .copy_from_slice(&FUNC_NATIVE.to_le_bytes());
        let original = 0x3000usize;
        memory.0[func_slot..func_slot + 8].copy_from_slice(&(original as u64).to_le_bytes());
        (memory, function, original)
    }

    #[test]
    fn native_entry_is_published_before_the_func_swap() {
        let registry = NativeHookRegistry::new();
        let layouts = Layouts::default();
        let (memory, function, original) = native_target();
        let id = registry.new_id();
        let mut writer = |_addr: usize, _value: usize| {
            // The dispatcher may observe the thunk as soon as the writer
            // returns, so the table entry must already be visible.
            assert!(registry.has_hook(function));
            assert_eq!(registry.original(id), Some(original));
            true
        };
        registry
            .install(
                id,
                &layouts,
                &memory,
                function,
                0x4000,
                &mut writer,
                vec![],
                vec![],
            )
            .unwrap();
        assert_eq!(registry.original(id), Some(original));
    }

    #[test]
    fn failed_native_swap_removes_the_published_entry() {
        let registry = NativeHookRegistry::new();
        let layouts = Layouts::default();
        let (memory, function, _original) = native_target();
        let id = registry.new_id();
        let mut writer = |_addr: usize, _value: usize| false;
        assert!(registry
            .install(
                id,
                &layouts,
                &memory,
                function,
                0x4000,
                &mut writer,
                vec![],
                vec![]
            )
            .is_err());
        assert!(!registry.has_hook(function));
        assert_eq!(registry.original(id), None);
    }

    #[test]
    fn unhook_retains_the_original_for_stale_thunks() {
        let registry = NativeHookRegistry::new();
        let layouts = Layouts::default();
        let (memory, function, original) = native_target();
        let id = registry.new_id();
        let mut writer = |_addr: usize, _value: usize| true;
        registry
            .install(
                id,
                &layouts,
                &memory,
                function,
                0x4000,
                &mut writer,
                vec![],
                vec![],
            )
            .unwrap();
        registry.unhook(id, &mut writer).unwrap();
        assert!(!registry.has_hook(function));
        assert_eq!(registry.original(id), Some(original));
    }
}
