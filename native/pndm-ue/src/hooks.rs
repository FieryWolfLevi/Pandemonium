//! Per-`UFunction` pre/post dispatch and native `Func` swapping (M4).
//!
//! Two registries live here:
//!
//! * [`HookRegistry`] dispatches callbacks for `UObject::ProcessEvent` calls.
//!   The detour itself lives in `pndm-hook`; the shared table it reads is this
//!   module's lock-free snapshot.  A call with no registration for the
//!   `UFunction` checks a per-table bitset first (one atomic load and one word
//!   load), then goes straight to the original function: no allocation, no
//!   lock, no name lookup and no callbacks.  That is the reader entry and
//!   snapshot lookup path after the first thread/domain use; reader exit then
//!   drops the guard and calls `reclaim()`, which while a retired table is
//!   pinned locks `pending` (and the gate if free), scans reader records and
//!   can allocate `Vec`s.  Only `retired_count == 0` makes the whole
//!   dispatch/exit path lock-free and allocation-free.
//! * [`NativeHookRegistry`] swaps `UFunction::Func` for a generated thunk that
//!   reaches the script VM path (Blueprint → native calls bypass
//!   `ProcessEvent`).  The registry verifies `FUNC_Native`, remembers the
//!   original pointer and restores exactly that pointer on unhook.
//!
//! Both tables are immutable once published.  Registration builds a new
//! `HashMap` and publishes it with one atomic swap.  Replaced tables are
//! retired under an epoch guard and reclaimed only after every reader that
//! could still hold them has left dispatch, so a callback may unregister
//! itself (or another hook) while its old snapshot is still in use.  Reader
//! entry and snapshot lookup keep the hot path free of locks and allocations
//! after the first thread/domain use; reader exit is not lock-free or
//! allocation-free while a retired table is pinned (see `snapshot.rs`).
//!
//! `ProcessEvent` callbacks are re-entrancy safe: dispatch holds no lock and
//! keeps all state on the calling thread, so a callback may call
//! `ProcessEvent` (directly or through the M3 call helper) again.  Native
//! thunk code and the process-lifetime forwarding table of original `Func`
//! pointers are separate from these reclaimable callback snapshots.

use std::cell::Cell;
use std::collections::HashMap;
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicPtr, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use pndm_scan::layout::Memory;

use crate::call::{
    function_layout, read_param_from_slice, write_param_into_slice, FunctionLayout, ParamLayout,
    CPF_RETURN_PARM, NO_RETURN_VALUE,
};
use crate::layout::Layouts;
use crate::properties::Value;
use crate::snapshot::{self, Snapshot};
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
    domain: snapshot::Domain,
    next_id: AtomicU64,
    /// Serialises the read-modify-publish writers so two concurrent
    /// registrations cannot lose each other's entry.
    write_lock: Mutex<()>,
}

impl HookRegistry {
    pub const fn new() -> Self {
        Self {
            current: AtomicPtr::new(core::ptr::null_mut()),
            domain: snapshot::Domain::new(),
            next_id: AtomicU64::new(1),
            write_lock: Mutex::new(()),
        }
    }

    fn table(&self) -> Option<Snapshot<'_, HookTable>> {
        snapshot::load(&self.domain, &self.current)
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
        let _reclaim = snapshot::WriterReclaim::new(&self.domain);
        let id;
        {
            let _gate = self.domain.writer_gate();
            let _guard = self
                .write_lock
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            id = HookId(self.next_id.fetch_add(1, Ordering::Relaxed));
            let mut map = self.snapshot();
            map.entry(function)
                .or_default()
                .push(HookEntry { id, pre, post });
            snapshot::publish(&self.domain, &self.current, HookTable::new(map));
        }
        id
    }

    /// Remove one registration.  Returns whether it existed.
    pub fn unregister(&self, id: HookId) -> bool {
        let _reclaim = snapshot::WriterReclaim::new(&self.domain);
        let mut removed = false;
        {
            let _gate = self.domain.writer_gate();
            let _guard = self
                .write_lock
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            let cloned = self.table().map(|table| table.map.clone());
            if let Some(mut map) = cloned {
                for entries in map.values_mut() {
                    let before = entries.len();
                    entries.retain(|entry| entry.id != id);
                    removed |= entries.len() != before;
                }
                map.retain(|_, entries| !entries.is_empty());
                if removed {
                    snapshot::publish(&self.domain, &self.current, HookTable::new(map));
                }
            }
        }
        removed
    }

    /// Whether any callback is registered for `function` (diagnostics/tests).
    pub fn has_hook(&self, function: usize) -> bool {
        self.table().is_some_and(|table| {
            table
                .map
                .get(&function)
                .is_some_and(|entries| !entries.is_empty())
        })
    }

    /// Number of registered callbacks (pre and post) for `function`.
    pub fn callback_count(&self, function: usize) -> usize {
        self.table().map_or(0, |table| {
            table.map.get(&function).map_or(0, |entries| {
                entries
                    .iter()
                    .map(|entry| entry.pre.len() + entry.post.len())
                    .sum()
            })
        })
    }

    /// The fast path: one guarded snapshot load plus one bitset word.  `None`
    /// means "call the original with no allocation, lock, hash or name lookup".
    /// The snapshot's guard drop still runs `reclaim()`, which is only an
    /// allocation-free, lock-free early return while `retired_count == 0`.
    pub(crate) fn hooks_for(&self, function: usize) -> Option<Snapshot<'_, [HookEntry]>> {
        let table = self.table()?;
        if !table.may_contain(function) {
            return None;
        }
        table.try_map(|table| {
            table
                .map
                .get(&function)
                .map(|entries| entries.as_slice())
                .filter(|entries| !entries.is_empty())
        })
    }
}

impl Drop for HookRegistry {
    fn drop(&mut self) {
        let gate = self.domain.writer_gate();
        let ptr = self.current.swap(core::ptr::null_mut(), Ordering::SeqCst);
        if !ptr.is_null() {
            snapshot::retire(&self.domain, ptr);
        }
        drop(gate);
        self.domain.reclaim();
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
    domain: snapshot::Domain,
    next_id: AtomicU64,
    write_lock: Mutex<()>,
}

impl DelegateRegistry {
    pub const fn new() -> Self {
        Self {
            current: AtomicPtr::new(core::ptr::null_mut()),
            domain: snapshot::Domain::new(),
            next_id: AtomicU64::new(1),
            write_lock: Mutex::new(()),
        }
    }

    fn table(&self) -> Option<Snapshot<'_, DelegateTable>> {
        snapshot::load(&self.domain, &self.current)
    }

    /// Register `(object, function)` as a delegate helper pair.
    pub fn register(
        &self,
        object: usize,
        function: usize,
        signature: impl Fn() -> Option<usize> + Send + Sync + 'static,
        callback: DelegateCallback,
    ) -> DelegateId {
        let _reclaim = snapshot::WriterReclaim::new(&self.domain);
        let id;
        {
            let _gate = self.domain.writer_gate();
            let _guard = self
                .write_lock
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            id = DelegateId(self.next_id.fetch_add(1, Ordering::Relaxed));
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
            snapshot::publish(&self.domain, &self.current, DelegateTable { map });
        }
        id
    }

    /// Remove one registration.  Returns whether it existed.
    pub fn unregister(&self, id: DelegateId) -> bool {
        let _reclaim = snapshot::WriterReclaim::new(&self.domain);
        let mut removed = false;
        {
            let _gate = self.domain.writer_gate();
            let _guard = self
                .write_lock
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            let cloned = self.table().map(|table| table.map.clone());
            if let Some(mut map) = cloned {
                map.retain(|_, (candidate, _)| {
                    if *candidate == id.0 {
                        removed = true;
                        false
                    } else {
                        true
                    }
                });
                if removed {
                    snapshot::publish(&self.domain, &self.current, DelegateTable { map });
                }
            }
        }
        removed
    }

    /// Whether `(object, function)` is currently intercepted (diagnostics).
    pub fn has_binding(&self, object: usize, function: usize) -> bool {
        self.table()
            .is_some_and(|table| table.map.contains_key(&(object, function)))
    }
}

impl Drop for DelegateRegistry {
    fn drop(&mut self) {
        let gate = self.domain.writer_gate();
        let ptr = self.current.swap(core::ptr::null_mut(), Ordering::SeqCst);
        if !ptr.is_null() {
            snapshot::retire(&self.domain, ptr);
        }
        drop(gate);
        self.domain.reclaim();
    }
}

impl Default for DelegateRegistry {
    fn default() -> Self {
        Self::new()
    }
}

/// Dispatch one `ProcessEvent` call.
///
/// With no registration for `function` this is the hot path: a guarded
/// snapshot load, a bitset check and (only after a bit hit) a `HashMap`
/// lookup, then `call_original()`.  Nothing is allocated or locked on reader
/// entry and lookup (after the first thread/domain use), but dropping the
/// snapshot guard calls `reclaim()`; while a retired table is pinned that
/// takes `pending` and can lock the gate/retired/threads lists, scan readers
/// and allocate `Vec`s.  Only `retired_count == 0` keeps the exit path
/// lock-free and allocation-free.  When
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
    if let Some(delegates) = delegates {
        if let Some(table) = delegates.table() {
            if let Some((_, entry)) = table.map.get(&(object, function)) {
                // Never decode a parameter block through a stale signature.
                let Some(signature) = (entry.signature)() else {
                    return;
                };
                // Deep re-entry falls back to the real function, exactly like
                // a normal hook.  The helper UFunction is never a game
                // function, but running it is still safer than unbounded
                // recursion.
                let Some(_depth) = DepthGuard::enter() else {
                    call_original();
                    return;
                };
                let layout = function_layout(layouts, memory, ops, signature).ok();
                let parms_len = layout.as_ref().map(|layout| layout.parms_size).unwrap_or(0);
                let ctx = HookCtx::new(
                    layouts, memory, ops, object, signature, parms, parms_len, layout,
                );
                // `table` stays alive across the callback: a self-unregister
                // publishes a new table but cannot reclaim this snapshot
                // until dispatch returns and drops the guard.
                run_callback(&entry.callback, &ctx);
                return;
            }
        }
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

    for entry in entries.iter() {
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
    for entry in entries.iter() {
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
    domain: snapshot::Domain,
    next_id: AtomicU64,
    write_lock: Mutex<()>,
}

/// Write a 64-bit value at an absolute address.  Returns `false` on failure.
pub type PointerWriter<'a> = dyn FnMut(usize, usize) -> bool + 'a;

impl NativeHookRegistry {
    pub const fn new() -> Self {
        Self {
            current: AtomicPtr::new(core::ptr::null_mut()),
            domain: snapshot::Domain::new(),
            next_id: AtomicU64::new(1),
            write_lock: Mutex::new(()),
        }
    }

    fn table(&self) -> Option<Snapshot<'_, NativeTable>> {
        snapshot::load(&self.domain, &self.current)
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

        let _reclaim = snapshot::WriterReclaim::new(&self.domain);
        let result = {
            let _gate = self.domain.writer_gate();
            let _guard = self
                .write_lock
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            (|| -> Result<NativeHookId, String> {
                let current = self.table();
                if current
                    .as_ref()
                    .is_some_and(|table| table.by_function.contains_key(&function))
                {
                    return Err(format!("UFunction {function:#x} is already native-hooked"));
                }
                let previous_by_id = current
                    .as_ref()
                    .map(|table| table.by_id.clone())
                    .unwrap_or_default();
                let previous_by_function = current
                    .as_ref()
                    .map(|table| table.by_function.clone())
                    .unwrap_or_default();
                let retired = current
                    .as_ref()
                    .map(|table| table.retired.clone())
                    .unwrap_or_default();
                drop(current);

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
                // Publish the table entry *before* installing the thunk.
                // Once the write is visible, any thread that reaches the
                // thunk can find its id; before the write, new calls still
                // execute the original Func.
                snapshot::publish(
                    &self.domain,
                    &self.current,
                    NativeTable {
                        by_id,
                        by_function,
                        retired: retired.clone(),
                    },
                );
                match catch_unwind(AssertUnwindSafe(|| writer(func_slot, thunk))) {
                    Ok(true) => Ok(id),
                    Ok(false) => {
                        // Undo the publication so the failed install leaves no
                        // entry.  The temporary table is retired and reclaimed
                        // once no reader can see it.
                        snapshot::publish(
                            &self.domain,
                            &self.current,
                            NativeTable {
                                by_id: previous_by_id,
                                by_function: previous_by_function,
                                retired,
                            },
                        );
                        Err(format!("cannot write UFunction::Func at {func_slot:#x}"))
                    }
                    Err(payload) => {
                        // A panicking writer gets the same rollback as a failed
                        // write; the reclamation guard releases the temporary
                        // table's callbacks after the gate and write lock drop.
                        snapshot::publish(
                            &self.domain,
                            &self.current,
                            NativeTable {
                                by_id: previous_by_id,
                                by_function: previous_by_function,
                                retired,
                            },
                        );
                        resume_unwind(payload);
                    }
                }
            })()
        };
        result
    }

    /// Restore the original `Func` and remove the registration.
    ///
    /// The pointer is restored *before* the table is replaced, so an
    /// in-flight thunk either still finds its entry or cannot be reached from
    /// new calls anymore.  A failed write leaves the registration intact.
    pub fn unhook(&self, id: NativeHookId, writer: &mut PointerWriter<'_>) -> Result<(), String> {
        let _reclaim = snapshot::WriterReclaim::new(&self.domain);
        let result = {
            let _gate = self.domain.writer_gate();
            let _guard = self
                .write_lock
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            (|| -> Result<(), String> {
                let Some(table) = self.table() else {
                    return Err(format!("native hook {id:?} is not registered"));
                };
                let Some(entry) = table.by_id.get(&id.0).cloned() else {
                    return Err(format!("native hook {id:?} is not registered"));
                };
                let mut by_id = table.by_id.clone();
                let mut by_function = table.by_function.clone();
                let mut retired = table.retired.clone();
                drop(table);
                let restored = match catch_unwind(AssertUnwindSafe(|| {
                    writer(entry.func_slot, entry.original)
                })) {
                    Ok(restored) => restored,
                    Err(payload) => resume_unwind(payload),
                };
                if !restored {
                    return Err(format!(
                        "cannot restore UFunction::Func at {:#x}",
                        entry.func_slot
                    ));
                }
                by_id.remove(&id.0);
                by_function.remove(&entry.function);
                // Keep the original reachable for a thunk call that was
                // already in flight when the slot was restored.  This
                // forwarding table is process-lifetime metadata; the
                // replaceable callback snapshot is reclaimed separately.
                retired.insert(id.0, entry.original);
                snapshot::publish(
                    &self.domain,
                    &self.current,
                    NativeTable {
                        by_id,
                        by_function,
                        retired,
                    },
                );
                Ok(())
            })()
        };
        result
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

impl Drop for NativeHookRegistry {
    fn drop(&mut self) {
        let gate = self.domain.writer_gate();
        let ptr = self.current.swap(core::ptr::null_mut(), Ordering::SeqCst);
        if !ptr.is_null() {
            snapshot::retire(&self.domain, ptr);
        }
        drop(gate);
        self.domain.reclaim();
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

    use std::sync::atomic::{AtomicBool, AtomicUsize};

    use crate::snapshot::{
        exercise_reader_exit_during_owner_scan, exercise_reclaim_race,
        exercise_requester_retry_adopts_released_gate, exercise_writer_pause, ReclaimControl,
    };

    struct DropCounter(Arc<AtomicUsize>);

    impl Drop for DropCounter {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }

    struct DropAction<F: FnOnce()>(Option<F>);

    impl<F: FnOnce()> Drop for DropAction<F> {
        fn drop(&mut self) {
            if let Some(action) = self.0.take() {
                action();
            }
        }
    }

    /// Minimal `EngineOps` for registry dispatch tests whose callbacks do not
    /// read parameters.  `function_layout` fails cleanly, so `HookCtx` carries
    /// no parameters and only the callbacks and original call matter.
    struct NoOps;

    impl EngineOps for NoOps {
        fn find_name(&self, _name: &str) -> Option<(u32, u32)> {
            None
        }

        fn fname_to_string(&self, _comparison_index: u32, _number: u32) -> Option<String> {
            None
        }

        fn malloc(&self, _size: usize) -> Option<usize> {
            None
        }

        fn free(&self, _ptr: usize) {}

        fn process_event(&self, _object: usize, _function: usize, _parms: *mut u8) {}

        fn string_to_text(
            &self,
            _layouts: &Layouts,
            _memory: &dyn Memory,
            _text: &str,
        ) -> Option<Vec<u8>> {
            None
        }

        fn text_to_string(
            &self,
            _layouts: &Layouts,
            _memory: &dyn Memory,
            _text: &[u8],
        ) -> Option<String> {
            None
        }
    }

    #[test]
    fn hook_reader_guard_keeps_the_old_table_across_unregister() {
        let registry = HookRegistry::new();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let id = registry.register(0x10, Vec::new(), vec![callback]);

        let first_reader = registry.hooks_for(0x10).unwrap();
        let second_reader = registry.hooks_for(0x10).unwrap();
        assert_eq!(first_reader.len(), 1);
        assert_eq!(second_reader[0].id, id);
        assert!(registry.unregister(id));
        assert!(!registry.has_hook(0x10));
        assert_eq!(
            drops.load(Ordering::SeqCst),
            0,
            "an active reader must prevent reclamation"
        );
        // The old snapshot is still valid and readable while either guard
        // lives, even though the current table no longer contains the hook.
        assert_eq!(first_reader.len(), 1);
        assert_eq!(second_reader[0].id, id);

        drop(first_reader);
        assert_eq!(
            drops.load(Ordering::SeqCst),
            0,
            "a second nested reader is still holding the old table"
        );
        assert_eq!(second_reader[0].id, id);
        drop(second_reader);
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "the old table must be reclaimed after the last reader exits"
        );
    }

    #[test]
    fn delegate_reader_guard_keeps_the_old_table_across_unregister() {
        let registry = DelegateRegistry::new();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let id = registry.register(0x5000, 0x6000, || Some(0x7000), callback);

        let reader = registry.table().unwrap();
        assert!(reader.map.contains_key(&(0x5000, 0x6000)));
        assert!(registry.unregister(id));
        assert!(!registry.has_binding(0x5000, 0x6000));
        assert_eq!(drops.load(Ordering::SeqCst), 0);
        assert!(reader.map.contains_key(&(0x5000, 0x6000)));
        drop(reader);
        assert_eq!(drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn dropping_a_registry_releases_its_current_snapshot() {
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        {
            let registry = HookRegistry::new();
            registry.register(0x20, Vec::new(), vec![callback]);
            assert_eq!(drops.load(Ordering::SeqCst), 0);
        }
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "registry teardown must retire and release the current table"
        );
    }

    #[test]
    fn dropping_a_delegate_registry_releases_its_current_snapshot() {
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        {
            let registry = DelegateRegistry::new();
            registry.register(0x5000, 0x6000, || Some(0x7000), callback);
            assert_eq!(drops.load(Ordering::SeqCst), 0);
        }
        assert_eq!(drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn dropping_a_native_registry_releases_its_current_snapshot() {
        let layouts = Layouts::default();
        let (memory, function, _original) = native_target();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        {
            let registry = NativeHookRegistry::new();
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
                    Vec::new(),
                    vec![callback],
                )
                .unwrap();
            assert_eq!(drops.load(Ordering::SeqCst), 0);
        }
        assert_eq!(drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn failed_native_swap_releases_its_callbacks() {
        let registry = NativeHookRegistry::new();
        let layouts = Layouts::default();
        let (memory, function, _original) = native_target();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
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
                Vec::new(),
                vec![callback],
            )
            .is_err());
        assert!(!registry.has_hook(function));
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "the undone publication must release the temporary callbacks"
        );
    }

    #[test]
    fn reader_entering_after_stale_reclaim_scan_cannot_use_a_freed_hook_table() {
        let registry = Arc::new(HookRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let initial: HookCallback = Arc::new(|_ctx| {});
        let _first = registry.register(0x40, Vec::new(), vec![initial]);
        let counter = DropCounter(drops.clone());
        let probe_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let probe_id = registry.register(0x40, Vec::new(), vec![probe_callback]);

        let control = ReclaimControl::new();
        control.pause_reclaim();
        registry.domain.set_test_control(control.clone());

        let reclaim_registry = registry.clone();
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let (observed, after) = exercise_reclaim_race(
            control,
            move || {
                let later: HookCallback = Arc::new(|_ctx| {});
                reclaim_registry.register(0x40, Vec::new(), vec![later]);
            },
            move || {
                // Pause inside `load` after the reader guard is active and
                // after the current table pointer has been loaded.
                let held = reader_registry.table().unwrap();
                drop(held);
            },
            move || {
                assert!(retire_registry.unregister(probe_id));
            },
            drops.clone(),
        );
        assert_eq!(
            observed, 0,
            "a reader active after the released reclaim scan must not see its table freed"
        );
        assert_eq!(
            after, 1,
            "the retired table must be reclaimed after the owning reader exits"
        );
    }

    #[test]
    fn reader_entering_after_stale_reclaim_scan_cannot_use_a_freed_delegate_table() {
        let registry = Arc::new(DelegateRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let initial: DelegateCallback = Arc::new(|_ctx| {});
        let _first = registry.register(0x5000, 0x6000, || Some(0x7000), initial);
        let counter = DropCounter(drops.clone());
        let probe_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let probe_id = registry.register(0x5001, 0x6001, || Some(0x7001), probe_callback);

        let control = ReclaimControl::new();
        control.pause_reclaim();
        registry.domain.set_test_control(control.clone());

        let reclaim_registry = registry.clone();
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let (observed, after) = exercise_reclaim_race(
            control,
            move || {
                let later: DelegateCallback = Arc::new(|_ctx| {});
                reclaim_registry.register(0x5002, 0x6002, || Some(0x7002), later);
            },
            move || {
                let held = reader_registry.table().unwrap();
                drop(held);
            },
            move || {
                assert!(retire_registry.unregister(probe_id));
            },
            drops.clone(),
        );
        assert_eq!(
            observed, 0,
            "a reader active after the released reclaim scan must not see its delegate table freed"
        );
        assert_eq!(
            after, 1,
            "the retired delegate table must be reclaimed after its reader exits"
        );
    }

    #[test]
    fn reader_entering_after_stale_reclaim_scan_cannot_use_a_freed_native_table() {
        let registry = Arc::new(NativeHookRegistry::new());
        let layouts = Layouts::default();
        let mut memory = FakeMemory(vec![0u8; 0x2000]);
        let first_function = 0x1000usize;
        let probe_function = 0x1200usize;
        let later_function = 0x1400usize;
        for function in [first_function, probe_function, later_function] {
            mark_native_target(&mut memory, function, 0x3000);
        }
        let mut writer = |_addr: usize, _value: usize| true;
        let drops = Arc::new(AtomicUsize::new(0));

        let first_id = registry.new_id();
        registry
            .install(
                first_id,
                &layouts,
                &memory,
                first_function,
                0x4000,
                &mut writer,
                Vec::new(),
                Vec::new(),
            )
            .unwrap();

        let counter = DropCounter(drops.clone());
        let probe_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let probe_id = registry.new_id();
        registry
            .install(
                probe_id,
                &layouts,
                &memory,
                probe_function,
                0x4001,
                &mut writer,
                Vec::new(),
                vec![probe_callback],
            )
            .unwrap();

        let control = ReclaimControl::new();
        control.pause_reclaim();
        registry.domain.set_test_control(control.clone());

        let reclaim_registry = registry.clone();
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let (observed, after) = exercise_reclaim_race(
            control,
            move || {
                let id = reclaim_registry.new_id();
                let mut writer = |_addr: usize, _value: usize| true;
                reclaim_registry
                    .install(
                        id,
                        &layouts,
                        &memory,
                        later_function,
                        0x4002,
                        &mut writer,
                        Vec::new(),
                        Vec::new(),
                    )
                    .unwrap();
            },
            move || {
                let held = reader_registry.table().unwrap();
                drop(held);
            },
            move || {
                let mut writer = |_addr: usize, _value: usize| true;
                assert!(retire_registry.unhook(probe_id, &mut writer).is_ok());
            },
            drops.clone(),
        );
        assert_eq!(
            observed, 0,
            "a reader active after the released reclaim scan must not see its native table freed"
        );
        assert_eq!(
            after, 1,
            "the retired native table must be reclaimed after its reader exits"
        );
    }

    #[test]
    fn hook_destructor_stays_outside_the_writer_lock_and_writer_release_reclaims() {
        let registry = Arc::new(HookRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let under_lock = Arc::new(AtomicBool::new(false));
        let drop_registry = registry.clone();
        let drop_drops = drops.clone();
        let drop_under_lock = under_lock.clone();
        let action = DropAction(Some(move || {
            if drop_registry.write_lock.try_lock().is_err() {
                drop_under_lock.store(true, Ordering::SeqCst);
            }
            drop_drops.fetch_add(1, Ordering::SeqCst);
        }));
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &action;
        });
        let id = registry.register(0x50, Vec::new(), vec![callback]);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let writer_registry = registry.clone();
        let reclaim_registry = registry.clone();
        let (before, during, after) = exercise_writer_pause(
            control,
            move || {
                assert!(writer_registry.unregister(id));
            },
            move || {
                reclaim_registry.domain.reclaim();
            },
            drops.clone(),
        );
        assert_eq!(before, 0);
        assert_eq!(
            during, 0,
            "a concurrent reclaimer must not drop while the writer lock is held"
        );
        assert_eq!(
            after, 1,
            "the writer must reclaim its retired table after releasing the lock"
        );
        assert!(
            !under_lock.load(Ordering::SeqCst),
            "a captured destructor ran while the hook writer lock was held"
        );
    }

    #[test]
    fn delegate_destructor_stays_outside_the_writer_lock_and_writer_release_reclaims() {
        let registry = Arc::new(DelegateRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let under_lock = Arc::new(AtomicBool::new(false));
        let drop_registry = registry.clone();
        let drop_drops = drops.clone();
        let drop_under_lock = under_lock.clone();
        let action = DropAction(Some(move || {
            if drop_registry.write_lock.try_lock().is_err() {
                drop_under_lock.store(true, Ordering::SeqCst);
            }
            drop_drops.fetch_add(1, Ordering::SeqCst);
        }));
        let callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &action;
        });
        let id = registry.register(0x5100, 0x6100, || Some(0x7100), callback);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let writer_registry = registry.clone();
        let reclaim_registry = registry.clone();
        let (before, during, after) = exercise_writer_pause(
            control,
            move || {
                assert!(writer_registry.unregister(id));
            },
            move || {
                reclaim_registry.domain.reclaim();
            },
            drops.clone(),
        );
        assert_eq!(before, 0);
        assert_eq!(during, 0);
        assert_eq!(after, 1);
        assert!(!under_lock.load(Ordering::SeqCst));
    }

    #[test]
    fn native_destructor_stays_outside_the_writer_lock_and_writer_release_reclaims() {
        let registry = Arc::new(NativeHookRegistry::new());
        let layouts = Layouts::default();
        let mut memory = FakeMemory(vec![0u8; 0x2000]);
        let function = 0x1600usize;
        mark_native_target(&mut memory, function, 0x3000);
        let drops = Arc::new(AtomicUsize::new(0));
        let under_lock = Arc::new(AtomicBool::new(false));
        let drop_registry = registry.clone();
        let drop_drops = drops.clone();
        let drop_under_lock = under_lock.clone();
        let action = DropAction(Some(move || {
            if drop_registry.write_lock.try_lock().is_err() {
                drop_under_lock.store(true, Ordering::SeqCst);
            }
            drop_drops.fetch_add(1, Ordering::SeqCst);
        }));
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &action;
        });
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
                Vec::new(),
                vec![callback],
            )
            .unwrap();

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let writer_registry = registry.clone();
        let reclaim_registry = registry.clone();
        let (before, during, after) = exercise_writer_pause(
            control,
            move || {
                let mut writer = |_addr: usize, _value: usize| true;
                assert!(writer_registry.unhook(id, &mut writer).is_ok());
            },
            move || {
                reclaim_registry.domain.reclaim();
            },
            drops.clone(),
        );
        assert_eq!(before, 0);
        assert_eq!(during, 0);
        assert_eq!(after, 1);
        assert!(!under_lock.load(Ordering::SeqCst));
    }

    #[test]
    fn reader_exit_during_gate_owner_stale_scan_reclaims_hook_table() {
        let registry = Arc::new(HookRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let initial: HookCallback = Arc::new(|_ctx| {});
        let _first = registry.register(0x60, Vec::new(), vec![initial]);
        let counter = DropCounter(drops.clone());
        let probe_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let probe_id = registry.register(0x60, Vec::new(), vec![probe_callback]);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let owner_registry = registry.clone();
        let (after_exit, after_owner) = exercise_reader_exit_during_owner_scan(
            control,
            move || {
                let held = reader_registry.table().unwrap();
                drop(held);
            },
            move || {
                assert!(retire_registry.unregister(probe_id));
            },
            move || {
                owner_registry.domain.reclaim();
            },
            drops.clone(),
        );
        assert_eq!(after_exit, 0);
        assert_eq!(
            after_owner, 1,
            "the last reader exit must hand off reclamation to the gate owner"
        );
    }

    #[test]
    fn reader_exit_during_gate_owner_stale_scan_reclaims_delegate_table() {
        let registry = Arc::new(DelegateRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let initial: DelegateCallback = Arc::new(|_ctx| {});
        let _first = registry.register(0x5200, 0x6200, || Some(0x7200), initial);
        let counter = DropCounter(drops.clone());
        let probe_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let probe_id = registry.register(0x5201, 0x6201, || Some(0x7201), probe_callback);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let owner_registry = registry.clone();
        let (after_exit, after_owner) = exercise_reader_exit_during_owner_scan(
            control,
            move || {
                let held = reader_registry.table().unwrap();
                drop(held);
            },
            move || {
                assert!(retire_registry.unregister(probe_id));
            },
            move || {
                owner_registry.domain.reclaim();
            },
            drops.clone(),
        );
        assert_eq!(after_exit, 0);
        assert_eq!(after_owner, 1);
    }

    #[test]
    fn reader_exit_during_gate_owner_stale_scan_reclaims_native_table() {
        let registry = Arc::new(NativeHookRegistry::new());
        let layouts = Layouts::default();
        let mut memory = FakeMemory(vec![0u8; 0x2000]);
        let first_function = 0x1800usize;
        let probe_function = 0x1a00usize;
        for function in [first_function, probe_function] {
            mark_native_target(&mut memory, function, 0x3000);
        }
        let mut writer = |_addr: usize, _value: usize| true;
        let drops = Arc::new(AtomicUsize::new(0));
        let first_id = registry.new_id();
        registry
            .install(
                first_id,
                &layouts,
                &memory,
                first_function,
                0x4000,
                &mut writer,
                Vec::new(),
                Vec::new(),
            )
            .unwrap();
        let counter = DropCounter(drops.clone());
        let probe_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let probe_id = registry.new_id();
        registry
            .install(
                probe_id,
                &layouts,
                &memory,
                probe_function,
                0x4001,
                &mut writer,
                Vec::new(),
                vec![probe_callback],
            )
            .unwrap();

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let owner_registry = registry.clone();
        let (after_exit, after_owner) = exercise_reader_exit_during_owner_scan(
            control,
            move || {
                let held = reader_registry.table().unwrap();
                drop(held);
            },
            move || {
                let mut writer = |_addr: usize, _value: usize| true;
                assert!(retire_registry.unhook(probe_id, &mut writer).is_ok());
            },
            move || {
                owner_registry.domain.reclaim();
            },
            drops.clone(),
        );
        assert_eq!(after_exit, 0);
        assert_eq!(after_owner, 1);
    }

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

    fn mark_native_target(memory: &mut FakeMemory, function: usize, original: usize) {
        let layouts = Layouts::default();
        let func_slot = function + layouts.ufunction.func as usize;
        let flags_at = function + layouts.ufunction.function_flags as usize;
        memory.0[flags_at..flags_at + 4].copy_from_slice(&FUNC_NATIVE.to_le_bytes());
        memory.0[func_slot..func_slot + 8].copy_from_slice(&(original as u64).to_le_bytes());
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

    #[test]
    fn hook_destructor_reentrant_unregister_is_drained_by_outer_reclaim() {
        let registry = Arc::new(HookRegistry::new());
        let c_drops = Arc::new(AtomicUsize::new(0));
        let c_counter = DropCounter(c_drops.clone());
        let c_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &c_counter;
        });
        let c_id = registry.register(0x70, Vec::new(), vec![c_callback]);

        let reentrant_done = Arc::new(AtomicUsize::new(0));
        let reentrant_ok = Arc::new(AtomicBool::new(false));
        let b_registry = registry.clone();
        let b_done = reentrant_done.clone();
        let b_ok = reentrant_ok.clone();
        let action = DropAction(Some(move || {
            let removed = b_registry.unregister(c_id);
            b_ok.store(removed, Ordering::SeqCst);
            b_done.fetch_add(1, Ordering::SeqCst);
        }));
        let b_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &action;
        });
        let b_id = registry.register(0x71, Vec::new(), vec![b_callback]);

        assert!(registry.unregister(b_id));
        assert_eq!(reentrant_done.load(Ordering::SeqCst), 1);
        assert!(reentrant_ok.load(Ordering::SeqCst));
        assert_eq!(
            c_drops.load(Ordering::SeqCst),
            1,
            "the table retired by the destructor's reentrant unregister must be drained by the outer reclaim"
        );
        assert!(!registry.has_hook(0x70));
        assert!(!registry.has_hook(0x71));
    }

    #[test]
    fn hook_destructor_reentrant_register_retires_previous_table_without_deadlock() {
        let registry = Arc::new(HookRegistry::new());
        let d_drops = Arc::new(AtomicUsize::new(0));
        let d_registry = registry.clone();
        let d_counter_src = d_drops.clone();
        let d_done = Arc::new(AtomicBool::new(false));
        let d_done_cb = d_done.clone();
        let action = DropAction(Some(move || {
            let counter = DropCounter(d_counter_src.clone());
            let callback: HookCallback = Arc::new(move |_ctx| {
                let _ = &counter;
            });
            let _ = d_registry.register(0x73, Vec::new(), vec![callback]);
            d_done_cb.store(true, Ordering::SeqCst);
        }));
        let b_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &action;
        });
        let b_id = registry.register(0x72, Vec::new(), vec![b_callback]);

        assert!(registry.unregister(b_id));
        assert!(d_done.load(Ordering::SeqCst));
        assert_eq!(d_drops.load(Ordering::SeqCst), 0);
        assert!(registry.has_hook(0x73));
        let d_id = registry.hooks_for(0x73).unwrap()[0].id;
        assert_eq!(d_drops.load(Ordering::SeqCst), 0);
        assert!(registry.unregister(d_id));
        assert_eq!(d_drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn delegate_destructor_reentrant_unregister_is_drained_by_outer_reclaim() {
        let registry = Arc::new(DelegateRegistry::new());
        let c_drops = Arc::new(AtomicUsize::new(0));
        let c_counter = DropCounter(c_drops.clone());
        let c_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &c_counter;
        });
        let c_id = registry.register(0x5300, 0x6300, || Some(0x7300), c_callback);

        let reentrant_done = Arc::new(AtomicUsize::new(0));
        let reentrant_ok = Arc::new(AtomicBool::new(false));
        let b_registry = registry.clone();
        let b_done = reentrant_done.clone();
        let b_ok = reentrant_ok.clone();
        let action = DropAction(Some(move || {
            let removed = b_registry.unregister(c_id);
            b_ok.store(removed, Ordering::SeqCst);
            b_done.fetch_add(1, Ordering::SeqCst);
        }));
        let b_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &action;
        });
        let b_id = registry.register(0x5301, 0x6301, || Some(0x7301), b_callback);

        assert!(registry.unregister(b_id));
        assert_eq!(reentrant_done.load(Ordering::SeqCst), 1);
        assert!(reentrant_ok.load(Ordering::SeqCst));
        assert_eq!(
            c_drops.load(Ordering::SeqCst),
            1,
            "the delegate table retired by the destructor's reentrant unregister must be drained"
        );
        assert!(!registry.has_binding(0x5300, 0x6300));
        assert!(!registry.has_binding(0x5301, 0x6301));
    }

    #[test]
    fn delegate_destructor_reentrant_register_retires_previous_table_without_deadlock() {
        let registry = Arc::new(DelegateRegistry::new());
        let d_drops = Arc::new(AtomicUsize::new(0));
        let d_registry = registry.clone();
        let d_counter_src = d_drops.clone();
        let d_done = Arc::new(AtomicBool::new(false));
        let d_done_cb = d_done.clone();
        let action = DropAction(Some(move || {
            let counter = DropCounter(d_counter_src.clone());
            let callback: DelegateCallback = Arc::new(move |_ctx| {
                let _ = &counter;
            });
            let _ = d_registry.register(0x5303, 0x6303, || Some(0x7303), callback);
            d_done_cb.store(true, Ordering::SeqCst);
        }));
        let b_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &action;
        });
        let b_id = registry.register(0x5302, 0x6302, || Some(0x7302), b_callback);

        assert!(registry.unregister(b_id));
        assert!(d_done.load(Ordering::SeqCst));
        assert_eq!(d_drops.load(Ordering::SeqCst), 0);
        assert!(registry.has_binding(0x5303, 0x6303));
        let d_id = registry.table().unwrap().map[&(0x5303, 0x6303)].0;
        assert_eq!(d_drops.load(Ordering::SeqCst), 0);
        assert!(registry.unregister(DelegateId(d_id)));
        assert_eq!(d_drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn failed_native_restore_keeps_the_registration_and_callbacks() {
        let registry = NativeHookRegistry::new();
        let layouts = Layouts::default();
        let (memory, function, original) = native_target();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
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
                Vec::new(),
                vec![callback],
            )
            .unwrap();
        let mut failing = |_addr: usize, _value: usize| false;
        assert!(registry.unhook(id, &mut failing).is_err());
        assert!(registry.has_hook(function));
        assert_eq!(registry.original(id), Some(original));
        assert_eq!(
            drops.load(Ordering::SeqCst),
            0,
            "a failed restore must keep the callback and the registration"
        );
        registry.unhook(id, &mut writer).unwrap();
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        assert!(!registry.has_hook(function));
        assert_eq!(registry.original(id), Some(original));
    }

    #[test]
    fn panicking_hook_register_reclaims_the_retired_table() {
        let registry = HookRegistry::new();
        let first_drops = Arc::new(AtomicUsize::new(0));
        let first_counter = DropCounter(first_drops.clone());
        let first_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &first_counter;
        });
        let first_weak = Arc::downgrade(&first_callback);
        let first_id = registry.register(0x80, Vec::new(), vec![first_callback]);

        let control = ReclaimControl::new();
        control.panic_writer_once();
        registry.domain.set_test_control(control);

        let second_drops = Arc::new(AtomicUsize::new(0));
        let second_counter = DropCounter(second_drops.clone());
        let second_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &second_counter;
        });
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.register(0x81, Vec::new(), vec![second_callback])
        }));
        assert!(result.is_err());
        assert_eq!(
            first_weak.strong_count(),
            1,
            "the table retired by the panicking writer must be reclaimed"
        );
        assert_eq!(
            second_drops.load(Ordering::SeqCst),
            0,
            "the newly published table still owns its callback"
        );
        let second_id = registry.hooks_for(0x81).unwrap()[0].id;
        assert!(registry.unregister(second_id));
        assert_eq!(second_drops.load(Ordering::SeqCst), 1);
        assert_eq!(first_weak.strong_count(), 1);
        assert!(registry.unregister(first_id));
        assert_eq!(first_drops.load(Ordering::SeqCst), 1);
        assert!(registry.hooks_for(0x80).is_none());
    }

    #[test]
    fn panicking_hook_unregister_reclaims_the_retired_table() {
        let registry = HookRegistry::new();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let id = registry.register(0x82, Vec::new(), vec![callback]);

        let control = ReclaimControl::new();
        control.panic_writer_once();
        registry.domain.set_test_control(control);
        let result =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| registry.unregister(id)));
        assert!(result.is_err());
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "the table retired by the panicking unregister must be reclaimed"
        );
        assert!(registry.hooks_for(0x82).is_none());
    }

    #[test]
    fn panicking_delegate_register_reclaims_the_retired_table() {
        let registry = DelegateRegistry::new();
        let first_drops = Arc::new(AtomicUsize::new(0));
        let first_counter = DropCounter(first_drops.clone());
        let first_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &first_counter;
        });
        let first_weak = Arc::downgrade(&first_callback);
        let first_id = registry.register(0x5400, 0x6400, || Some(0x7400), first_callback);

        let control = ReclaimControl::new();
        control.panic_writer_once();
        registry.domain.set_test_control(control);

        let second_drops = Arc::new(AtomicUsize::new(0));
        let second_counter = DropCounter(second_drops.clone());
        let second_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &second_counter;
        });
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.register(0x5401, 0x6401, || Some(0x7401), second_callback)
        }));
        assert!(result.is_err());
        assert_eq!(
            first_weak.strong_count(),
            1,
            "the delegate table retired by the panicking writer must be reclaimed"
        );
        assert_eq!(second_drops.load(Ordering::SeqCst), 0);
        let second_id = {
            let table = registry.table().unwrap();
            DelegateId(table.map[&(0x5401, 0x6401)].0)
        };
        assert!(registry.unregister(second_id));
        assert_eq!(second_drops.load(Ordering::SeqCst), 1);
        assert_eq!(first_weak.strong_count(), 1);
        assert!(registry.unregister(first_id));
        assert_eq!(first_drops.load(Ordering::SeqCst), 1);
        assert!(!registry.has_binding(0x5400, 0x6400));
    }

    #[test]
    fn panicking_delegate_unregister_reclaims_the_retired_table() {
        let registry = DelegateRegistry::new();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let id = registry.register(0x5402, 0x6402, || Some(0x7402), callback);

        let control = ReclaimControl::new();
        control.panic_writer_once();
        registry.domain.set_test_control(control);
        let result =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| registry.unregister(id)));
        assert!(result.is_err());
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "the delegate table retired by the panicking unregister must be reclaimed"
        );
        assert!(!registry.has_binding(0x5402, 0x6402));
    }

    #[test]
    fn panicking_native_install_rolls_back_and_reclaims_the_retired_table() {
        let registry = NativeHookRegistry::new();
        let layouts = Layouts::default();
        let (mut memory, first_function, _first_original) = native_target();
        let second_function = 0x1200usize;
        mark_native_target(&mut memory, second_function, 0x3200);
        let mut writer = |_addr: usize, _value: usize| true;

        let first_drops = Arc::new(AtomicUsize::new(0));
        let first_counter = DropCounter(first_drops.clone());
        let first_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &first_counter;
        });
        let first_weak = Arc::downgrade(&first_callback);
        let first_id = registry.new_id();
        registry
            .install(
                first_id,
                &layouts,
                &memory,
                first_function,
                0x4000,
                &mut writer,
                Vec::new(),
                vec![first_callback],
            )
            .unwrap();
        assert_eq!(first_drops.load(Ordering::SeqCst), 0);

        let second_drops = Arc::new(AtomicUsize::new(0));
        let second_counter = DropCounter(second_drops.clone());
        let second_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &second_counter;
        });
        let second_id = registry.new_id();
        let mut panicking = |_addr: usize, _value: usize| -> bool {
            panic!("test pointer writer panic");
        };
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.install(
                second_id,
                &layouts,
                &memory,
                second_function,
                0x4100,
                &mut panicking,
                Vec::new(),
                vec![second_callback],
            )
        }));
        assert!(result.is_err());
        assert_eq!(
            first_weak.strong_count(),
            1,
            "the table retired by the panicking install must be reclaimed"
        );
        assert_eq!(
            second_drops.load(Ordering::SeqCst),
            1,
            "the failed publication's callbacks must be released after the writer unwinds"
        );
        assert!(!registry.has_hook(second_function));
        assert_eq!(registry.original(second_id), None);
        assert!(registry.has_hook(first_function));
        assert!(registry.unhook(first_id, &mut writer).is_ok());
        assert_eq!(first_drops.load(Ordering::SeqCst), 1);
        assert!(!registry.has_hook(first_function));
    }

    #[test]
    fn panicking_native_restore_keeps_the_registration_and_callbacks() {
        let registry = NativeHookRegistry::new();
        let layouts = Layouts::default();
        let (memory, function, original) = native_target();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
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
                Vec::new(),
                vec![callback],
            )
            .unwrap();

        let mut panicking = |_addr: usize, _value: usize| -> bool {
            panic!("test pointer restore panic");
        };
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.unhook(id, &mut panicking)
        }));
        assert!(result.is_err());
        assert!(registry.has_hook(function));
        assert_eq!(registry.original(id), Some(original));
        assert_eq!(
            drops.load(Ordering::SeqCst),
            0,
            "a panicking restore must keep the callback and the registration"
        );
        registry.unhook(id, &mut writer).unwrap();
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        assert!(!registry.has_hook(function));
        assert_eq!(registry.original(id), Some(original));
    }

    #[test]
    fn panicking_hook_unregister_with_held_reader_reclaims_after_panic() {
        let registry = Arc::new(HookRegistry::new());
        let old_drops = Arc::new(AtomicUsize::new(0));
        let old_counter = DropCounter(old_drops.clone());
        let old_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &old_counter;
        });
        let old_weak = Arc::downgrade(&old_callback);
        let old_id = registry.register(0xA0, Vec::new(), vec![old_callback]);

        let pinned_drops = Arc::new(AtomicUsize::new(0));
        let pinned_counter = DropCounter(pinned_drops.clone());
        let pinned_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &pinned_counter;
        });
        let pinned_weak = Arc::downgrade(&pinned_callback);
        let pinned_id = registry.register(0xA0, Vec::new(), vec![pinned_callback]);

        let peer_drops = Arc::new(AtomicUsize::new(0));
        let peer_calls = Arc::new(AtomicUsize::new(0));
        let peer_counter = DropCounter(peer_drops.clone());
        let peer_calls_cb = peer_calls.clone();
        let peer_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &peer_counter;
            peer_calls_cb.fetch_add(1, Ordering::SeqCst);
        });
        let peer_weak = Arc::downgrade(&peer_callback);
        let peer_id = registry.register(0xA0, Vec::new(), vec![peer_callback]);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        control.pause_reclaim();
        let pauser_registry = registry.clone();
        let pauser = std::thread::spawn(move || {
            assert!(pauser_registry.unregister(old_id));
        });
        control.wait_reclaim_paused();
        // The first writer retired the old table and is paused in its
        // reclamation before taking the gate.  This reader pins the current
        // table, not the older retired table.
        let held = registry.hooks_for(0xA0).unwrap();
        assert_eq!(held.len(), 2);
        assert!(held.iter().all(|entry| entry.id != old_id));
        assert!(held.iter().any(|entry| entry.id == pinned_id));
        assert!(held.iter().any(|entry| entry.id == peer_id));
        assert_eq!(old_weak.strong_count(), 1);

        control.panic_writer_once();
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.unregister(pinned_id)
        }));
        assert!(result.is_err());
        let old_reclaimed_during_panic = old_drops.load(Ordering::SeqCst);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(held.len(), 2);
        assert!(held.iter().any(|entry| entry.id == pinned_id));
        assert_eq!(registry.callback_count(0xA0), 1);

        control.release_reclaim();
        pauser.join().unwrap();
        assert_eq!(
            old_reclaimed_during_panic, 1,
            "WriterReclaim must reclaim the older retired table while the held reader pins the newer one"
        );
        assert_eq!(
            pinned_weak.strong_count(),
            1,
            "the reader-pinned table must retain its captured callback"
        );
        assert_eq!(
            old_drops.load(Ordering::SeqCst),
            1,
            "the older retired callback must drop exactly once"
        );
        assert_eq!(old_weak.strong_count(), 0);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);

        // A subsequent writer must acquire the gate released by the
        // panicking writer while the reader still holds its snapshot.
        let later_drops = Arc::new(AtomicUsize::new(0));
        let later_calls = Arc::new(AtomicUsize::new(0));
        let later_counter = DropCounter(later_drops.clone());
        let later_calls_cb = later_calls.clone();
        let later_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &later_counter;
            later_calls_cb.fetch_add(1, Ordering::SeqCst);
        });
        let later_weak = Arc::downgrade(&later_callback);
        let later_id = registry.register(0xA0, Vec::new(), vec![later_callback]);

        let layouts = Layouts::default();
        let memory = FakeMemory(Vec::new());
        let ops = NoOps;
        let mut parms = [0u8; 8];
        let mut original_calls = 0usize;
        dispatch_process_event(
            &registry,
            &layouts,
            &memory,
            &ops,
            0x1234,
            0xA0,
            parms.as_mut_ptr(),
            &mut || original_calls += 1,
        );
        assert_eq!(original_calls, 1);
        assert_eq!(peer_calls.load(Ordering::SeqCst), 1);
        assert_eq!(later_calls.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(held.len(), 2);

        drop(held);
        assert_eq!(
            pinned_drops.load(Ordering::SeqCst),
            1,
            "the reader-pinned table must drop its callback exactly once after the reader releases"
        );
        assert_eq!(pinned_weak.strong_count(), 0);
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(later_drops.load(Ordering::SeqCst), 0);
        assert_eq!(later_weak.strong_count(), 1);

        registry.domain.reclaim();
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 1);
        let mut original_calls = 0usize;
        dispatch_process_event(
            &registry,
            &layouts,
            &memory,
            &ops,
            0x1234,
            0xA0,
            parms.as_mut_ptr(),
            &mut || original_calls += 1,
        );
        assert_eq!(original_calls, 1);
        assert_eq!(peer_calls.load(Ordering::SeqCst), 2);
        assert_eq!(later_calls.load(Ordering::SeqCst), 2);

        assert!(registry.unregister(peer_id));
        assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_weak.strong_count(), 0);
        assert!(registry.unregister(later_id));
        assert_eq!(later_drops.load(Ordering::SeqCst), 1);
        assert_eq!(later_weak.strong_count(), 0);
        assert!(registry.hooks_for(0xA0).is_none());
        drop(registry);
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
        assert_eq!(later_drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn panicking_delegate_unregister_with_held_reader_reclaims_after_panic() {
        let registry = Arc::new(DelegateRegistry::new());
        let old_drops = Arc::new(AtomicUsize::new(0));
        let old_counter = DropCounter(old_drops.clone());
        let old_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &old_counter;
        });
        let old_weak = Arc::downgrade(&old_callback);
        let old_id = registry.register(0x5600, 0x6600, || Some(0x7600), old_callback);

        let pinned_drops = Arc::new(AtomicUsize::new(0));
        let pinned_counter = DropCounter(pinned_drops.clone());
        let pinned_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &pinned_counter;
        });
        let pinned_weak = Arc::downgrade(&pinned_callback);
        let pinned_id = registry.register(0x5601, 0x6601, || Some(0x7601), pinned_callback);

        let peer_drops = Arc::new(AtomicUsize::new(0));
        let peer_calls = Arc::new(AtomicUsize::new(0));
        let peer_counter = DropCounter(peer_drops.clone());
        let peer_calls_cb = peer_calls.clone();
        let peer_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &peer_counter;
            peer_calls_cb.fetch_add(1, Ordering::SeqCst);
        });
        let peer_weak = Arc::downgrade(&peer_callback);
        let peer_id = registry.register(0x5602, 0x6602, || Some(0x7602), peer_callback);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        control.pause_reclaim();
        let pauser_registry = registry.clone();
        let pauser = std::thread::spawn(move || {
            assert!(pauser_registry.unregister(old_id));
        });
        control.wait_reclaim_paused();
        let held = registry.table().unwrap();
        assert_eq!(held.map.len(), 2);
        assert!(held.map.contains_key(&(0x5601, 0x6601)));
        assert!(held.map.contains_key(&(0x5602, 0x6602)));
        assert!(!held.map.contains_key(&(0x5600, 0x6600)));
        assert_eq!(old_weak.strong_count(), 1);

        control.panic_writer_once();
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.unregister(pinned_id)
        }));
        assert!(result.is_err());
        let old_reclaimed_during_panic = old_drops.load(Ordering::SeqCst);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert!(held.map.contains_key(&(0x5601, 0x6601)));
        assert_eq!(held.map[&(0x5601, 0x6601)].0, pinned_id.0);
        assert!(!registry.has_binding(0x5601, 0x6601));
        assert!(registry.has_binding(0x5602, 0x6602));

        control.release_reclaim();
        pauser.join().unwrap();
        assert_eq!(
            old_reclaimed_during_panic, 1,
            "WriterReclaim must reclaim the older retired delegate table while the held reader pins the newer one"
        );
        assert_eq!(
            pinned_weak.strong_count(),
            1,
            "the reader-pinned delegate table must retain its captured callback"
        );
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(old_weak.strong_count(), 0);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);

        let later_drops = Arc::new(AtomicUsize::new(0));
        let later_calls = Arc::new(AtomicUsize::new(0));
        let later_counter = DropCounter(later_drops.clone());
        let later_calls_cb = later_calls.clone();
        let later_callback: DelegateCallback = Arc::new(move |_ctx| {
            let _ = &later_counter;
            later_calls_cb.fetch_add(1, Ordering::SeqCst);
        });
        let later_weak = Arc::downgrade(&later_callback);
        let later_id = registry.register(0x5603, 0x6603, || Some(0x7603), later_callback);

        let hooks = HookRegistry::new();
        let layouts = Layouts::default();
        let memory = FakeMemory(Vec::new());
        let ops = NoOps;
        let mut parms = [0u8; 8];
        let mut original_calls = 0usize;
        dispatch_process_event_with_delegates(
            &hooks,
            Some(&registry),
            &layouts,
            &memory,
            &ops,
            0x5602,
            0x6602,
            parms.as_mut_ptr(),
            &mut || original_calls += 1,
        );
        assert_eq!(peer_calls.load(Ordering::SeqCst), 1);
        assert_eq!(original_calls, 0);
        dispatch_process_event_with_delegates(
            &hooks,
            Some(&registry),
            &layouts,
            &memory,
            &ops,
            0x5603,
            0x6603,
            parms.as_mut_ptr(),
            &mut || original_calls += 1,
        );
        assert_eq!(later_calls.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert!(held.map.contains_key(&(0x5601, 0x6601)));

        drop(held);
        assert_eq!(
            pinned_drops.load(Ordering::SeqCst),
            1,
            "the reader-pinned delegate table must drop its callback exactly once after the reader releases"
        );
        assert_eq!(pinned_weak.strong_count(), 0);
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(later_drops.load(Ordering::SeqCst), 0);
        assert_eq!(later_weak.strong_count(), 1);

        registry.domain.reclaim();
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 1);
        dispatch_process_event_with_delegates(
            &hooks,
            Some(&registry),
            &layouts,
            &memory,
            &ops,
            0x5602,
            0x6602,
            parms.as_mut_ptr(),
            &mut || original_calls += 1,
        );
        assert_eq!(peer_calls.load(Ordering::SeqCst), 2);
        assert_eq!(later_calls.load(Ordering::SeqCst), 1);

        assert!(registry.unregister(peer_id));
        assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_weak.strong_count(), 0);
        assert!(registry.unregister(later_id));
        assert_eq!(later_drops.load(Ordering::SeqCst), 1);
        assert_eq!(later_weak.strong_count(), 0);
        assert!(!registry.has_binding(0x5602, 0x6602));
        assert!(!registry.has_binding(0x5603, 0x6603));
        drop(registry);
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
        assert_eq!(later_drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn panicking_native_install_with_held_reader_reclaims_after_panic() {
        let registry = Arc::new(NativeHookRegistry::new());
        let layouts = Layouts::default();
        let mut memory = FakeMemory(vec![0u8; 0x3000]);
        let old_function = 0x0e00usize;
        let pinned_function = 0x1000usize;
        let peer_function = 0x1200usize;
        let temp_function = 0x1400usize;
        for (function, original) in [
            (old_function, 0x2e00usize),
            (pinned_function, 0x3000usize),
            (peer_function, 0x3200usize),
            (temp_function, 0x3400usize),
        ] {
            mark_native_target(&mut memory, function, original);
        }
        let mut writer = |_addr: usize, _value: usize| true;

        let old_drops = Arc::new(AtomicUsize::new(0));
        let old_counter = DropCounter(old_drops.clone());
        let old_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &old_counter;
        });
        let old_weak = Arc::downgrade(&old_callback);
        let old_id = registry.new_id();
        registry
            .install(
                old_id,
                &layouts,
                &memory,
                old_function,
                0x4000,
                &mut writer,
                Vec::new(),
                vec![old_callback],
            )
            .unwrap();

        let pinned_drops = Arc::new(AtomicUsize::new(0));
        let pinned_counter = DropCounter(pinned_drops.clone());
        let pinned_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &pinned_counter;
        });
        let pinned_weak = Arc::downgrade(&pinned_callback);
        let pinned_id = registry.new_id();
        registry
            .install(
                pinned_id,
                &layouts,
                &memory,
                pinned_function,
                0x4001,
                &mut writer,
                Vec::new(),
                vec![pinned_callback],
            )
            .unwrap();

        let peer_drops = Arc::new(AtomicUsize::new(0));
        let peer_calls = Arc::new(AtomicUsize::new(0));
        let peer_counter = DropCounter(peer_drops.clone());
        let peer_calls_cb = peer_calls.clone();
        let peer_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &peer_counter;
            peer_calls_cb.fetch_add(1, Ordering::SeqCst);
        });
        let peer_weak = Arc::downgrade(&peer_callback);
        let peer_id = registry.new_id();
        registry
            .install(
                peer_id,
                &layouts,
                &memory,
                peer_function,
                0x4002,
                &mut writer,
                Vec::new(),
                vec![peer_callback],
            )
            .unwrap();

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        control.pause_reclaim();
        let pause_registry = registry.clone();
        let pauser = std::thread::spawn(move || {
            let mut writer = |_addr: usize, _value: usize| true;
            assert!(pause_registry.unhook(old_id, &mut writer).is_ok());
        });
        control.wait_reclaim_paused();
        let held = registry.table().unwrap();
        assert_eq!(held.by_id.len(), 2);
        assert!(!held.by_id.contains_key(&old_id.0));
        assert!(held.by_id.contains_key(&pinned_id.0));
        assert!(held.by_id.contains_key(&peer_id.0));
        assert_eq!(old_weak.strong_count(), 1);

        let temp_drops = Arc::new(AtomicUsize::new(0));
        let temp_counter = DropCounter(temp_drops.clone());
        let temp_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &temp_counter;
        });
        let temp_weak = Arc::downgrade(&temp_callback);
        let temp_id = registry.new_id();
        let mut panicking = |_addr: usize, _value: usize| -> bool {
            panic!("test pointer writer panic");
        };
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.install(
                temp_id,
                &layouts,
                &memory,
                temp_function,
                0x4003,
                &mut panicking,
                Vec::new(),
                vec![temp_callback],
            )
        }));
        assert!(result.is_err());
        let old_reclaimed_during_panic = old_drops.load(Ordering::SeqCst);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(temp_drops.load(Ordering::SeqCst), 0);
        assert_eq!(held.by_id.len(), 2);
        assert!(held.by_id.contains_key(&pinned_id.0));
        assert!(!registry.has_hook(temp_function));
        assert_eq!(registry.original(temp_id), None);
        assert!(registry.has_hook(peer_function));
        assert!(registry.has_hook(pinned_function));

        control.release_reclaim();
        pauser.join().unwrap();
        assert_eq!(
            old_reclaimed_during_panic, 1,
            "WriterReclaim must reclaim the older retired native table while the held reader pins the newer one"
        );
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(old_weak.strong_count(), 0);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(temp_drops.load(Ordering::SeqCst), 0);

        // A subsequent writer restores the gate released by the panicking
        // writer while the reader still holds its snapshot.
        assert!(registry.unhook(pinned_id, &mut writer).is_ok());
        assert!(!registry.has_hook(pinned_function));
        assert_eq!(registry.original(pinned_id), Some(0x3000usize));
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert!(held.by_id.contains_key(&pinned_id.0));

        let ops = NoOps;
        let mut fallback = 0usize;
        let mut result_byte = 0u8;
        unsafe {
            registry.dispatch(
                peer_id.0,
                &layouts,
                &memory,
                &ops,
                0x1234,
                core::ptr::null::<core::ffi::c_void>() as *mut core::ffi::c_void,
                &mut result_byte as *mut u8 as *mut core::ffi::c_void,
                &mut |_context, _stack| fallback += 1,
            );
        }
        assert_eq!(peer_calls.load(Ordering::SeqCst), 1);
        assert_eq!(fallback, 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(held.by_id.len(), 2);

        drop(held);
        assert_eq!(
            pinned_drops.load(Ordering::SeqCst),
            1,
            "the reader-pinned native table must drop its callback exactly once after the reader releases"
        );
        assert_eq!(pinned_weak.strong_count(), 0);
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(temp_drops.load(Ordering::SeqCst), 1);
        assert_eq!(temp_weak.strong_count(), 0);

        registry.domain.reclaim();
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 1);
        assert_eq!(temp_drops.load(Ordering::SeqCst), 1);
        let mut fallback = 0usize;
        unsafe {
            registry.dispatch(
                peer_id.0,
                &layouts,
                &memory,
                &ops,
                0x1234,
                core::ptr::null::<core::ffi::c_void>() as *mut core::ffi::c_void,
                &mut result_byte as *mut u8 as *mut core::ffi::c_void,
                &mut |_context, _stack| fallback += 1,
            );
        }
        assert_eq!(peer_calls.load(Ordering::SeqCst), 2);
        assert_eq!(fallback, 1);

        assert!(registry.unhook(peer_id, &mut writer).is_ok());
        assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_weak.strong_count(), 0);
        assert!(!registry.has_hook(peer_function));
        assert_eq!(registry.original(old_id), Some(0x2e00usize));
        assert_eq!(registry.original(peer_id), Some(0x3200usize));
        drop(registry);
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
        assert_eq!(temp_drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn requester_retry_adopts_the_gate_released_by_the_owner() {
        let registry = Arc::new(HookRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let initial: HookCallback = Arc::new(|_ctx| {});
        let _first = registry.register(0x74, Vec::new(), vec![initial]);
        let counter = DropCounter(drops.clone());
        let probe_callback: HookCallback = Arc::new(move |_ctx| {
            let _ = &counter;
        });
        let probe_id = registry.register(0x74, Vec::new(), vec![probe_callback]);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let owner_registry = registry.clone();
        let requester_registry = registry.clone();
        let (while_reader_held, after_reader_exit, final_count) =
            exercise_requester_retry_adopts_released_gate(
                control,
                move || {
                    let held = reader_registry.table().unwrap();
                    drop(held);
                },
                move || {
                    assert!(retire_registry.unregister(probe_id));
                },
                move || {
                    owner_registry.domain.reclaim();
                },
                move || {
                    requester_registry.domain.reclaim();
                },
                drops.clone(),
            );
        assert_eq!(while_reader_held, 0);
        assert_eq!(after_reader_exit, 1);
        assert_eq!(final_count, 1);
    }
}
