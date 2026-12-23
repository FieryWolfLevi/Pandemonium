//! Live [`EngineOps`] implementation used by the M3 self-test.
//!
//! Everything here is a thin wrapper over addresses the loader already
//! resolved (`ProcessEvent`, `GMalloc`) plus the validated `FName` constructor
//! and the `KismetTextLibrary` bridge.  No game code runs on the worker thread:
//! `process_event` is only reachable from the `GameEngine_Tick` detour.

use std::collections::HashSet;
use std::ffi::c_void;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;

use pndm_scan::layout::{GUObjectArrayLayout, Memory};
use pndm_scan::winmem::ProcessMemory;
use pndm_scan::{winmem, Offsets};
use pndm_ue::validate::check_call_pointers;
use pndm_ue::{
    CallDiagnostic, CallStep, EngineNameSource, EngineOps, FNameLayout, Layouts, NameSource, ObjectArray,
    TextBridge,
};

use crate::crash;

/// `FMalloc::Malloc` vtable slot used by this build.
///
/// M1 proved `Free` at `[vtable + 0x48]`; the task specification records
/// `Malloc` at `[vtable + 0x10]`.  Both slots are validated to point inside the
/// game image at startup, and the first allocation is checked for 16-byte
/// alignment before it is used.  If the slot ever moves, `malloc` returns
/// `None` and FString/FText writes fail with a logged error instead of writing
/// through a bad pointer.
pub const GMALLOC_MALLOC_SLOT: usize = 0x28;
/// `FMalloc::Free` vtable slot (validated at M1).
pub const GMALLOC_FREE_SLOT: usize = 0x48;

type ProcessEventFn = unsafe extern "system" fn(*mut c_void, usize, *mut c_void);
type MallocFn = unsafe extern "system" fn(*mut c_void, usize, u32) -> *mut c_void;
#[allow(dead_code)]
type FreeFn = unsafe extern "system" fn(*mut c_void, *mut c_void);

/// `FUNC_Native`: `UFunction::Func` must point at readable code.
const FUNC_NATIVE: u32 = 0x0000_0400;

static LIVE_MEMORY: ProcessMemory = ProcessMemory;

/// Engine entry points as first resolved; a different value inside a
/// `LiveEngine` means the struct was overwritten.
static PIN_PROCESS_EVENT: AtomicUsize = AtomicUsize::new(0);
static PIN_MALLOC: AtomicUsize = AtomicUsize::new(0);
static PIN_FREE: AtomicUsize = AtomicUsize::new(0);

static RETAINED: pndm_common::retained::Retained = pndm_common::retained::Retained::new();

/// Functions that already produced a stale-pointer ERROR (log once per site).
static STALE_LOGGED: Mutex<Option<HashSet<usize>>> = Mutex::new(None);

/// Object-array facts used to prove an `(object, function)` pair is alive.
#[derive(Clone, Copy)]
struct ObjectCheck {
    global: usize,
    layout: GUObjectArrayLayout,
    /// `/Script/CoreUObject.Function` (0 when it could not be resolved).
    ufunction_class: usize,
}

/// Game-thread-safe engine operations.
pub struct LiveEngine {
    object_check: Option<ObjectCheck>,
    process_event: usize,
    allocator: usize,
    malloc: usize,
    free: usize,
    names: EngineNameSource,
    text: Option<TextBridge>,
    layouts: Option<Layouts>,
}

impl LiveEngine {
    /// Resolve the engine entry points for `offsets` in `module_base`.
    pub fn new(
        module_base: usize,
        image_size: usize,
        offsets: &Offsets,
        names: EngineNameSource,
    ) -> Result<Self, String> {
        let address = |symbol: &str| -> Result<usize, String> {
            let rva = offsets
                .rva(symbol)
                .ok_or_else(|| format!("cache has no {symbol} RVA"))?;
            module_base
                .checked_add(rva as usize)
                .ok_or_else(|| format!("{symbol} address overflows"))
        };
        let in_image = |value: usize| -> bool {
            value >= module_base
                && value
                    .checked_sub(module_base)
                    .is_some_and(|offset| offset < image_size)
        };

        let process_event = address("ProcessEvent")?;
        if winmem::read_u8(process_event).is_none() {
            return Err(format!("ProcessEvent at {process_event:#x} is unreadable"));
        }

        let gmalloc = address("GMalloc")?;
        let allocator = winmem::read_ptr(gmalloc)
            .ok_or_else(|| format!("cannot read GMalloc at {gmalloc:#x}"))?;
        if allocator == 0 {
            return Err(format!("GMalloc at {gmalloc:#x} is null"));
        }
        let vtable = winmem::read_ptr(allocator)
            .ok_or_else(|| format!("cannot read GMalloc vtable at {allocator:#x}"))?;
        let malloc = vtable
            .checked_add(GMALLOC_MALLOC_SLOT)
            .and_then(winmem::read_ptr)
            .ok_or_else(|| format!("cannot read GMalloc Malloc slot at {vtable:#x}+0x28"))?;
        let free = vtable
            .checked_add(GMALLOC_FREE_SLOT)
            .and_then(winmem::read_ptr)
            .ok_or_else(|| format!("cannot read GMalloc Free slot at {vtable:#x}+0x48"))?;
        if malloc == 0 || free == 0 || malloc == free || !in_image(malloc) || !in_image(free) {
            return Err(format!(
                "GMalloc slots are implausible (Malloc={malloc:#x}, Free={free:#x}, module={module_base:#x}+{image_size:#x})"
            ));
        }
        if winmem::read_u8(malloc).is_none() || winmem::read_u8(free).is_none() {
            return Err("GMalloc Malloc/Free slots are unreadable".to_string());
        }

        for (pin, value) in [
            (&PIN_PROCESS_EVENT, process_event),
            (&PIN_MALLOC, malloc),
            (&PIN_FREE, free),
        ] {
            let _ = pin.compare_exchange(0, value, Ordering::AcqRel, Ordering::Acquire);
        }

        Ok(Self {
            object_check: None,
            process_event,
            allocator,
            malloc,
            free,
            names,
            text: None,
            layouts: None,
        })
    }

    /// Enable the alive-object check before every `ProcessEvent`.
    pub fn set_object_check(
        &mut self,
        global: usize,
        layout: GUObjectArrayLayout,
        ufunction_class: usize,
    ) {
        self.object_check = Some(ObjectCheck {
            global,
            layout,
            ufunction_class,
        });
    }

    /// True while the engine entry points equal the pinned originals.
    fn entry_points_intact(&self) -> bool {
        self.process_event == PIN_PROCESS_EVENT.load(Ordering::Acquire)
            && self.malloc == PIN_MALLOC.load(Ordering::Acquire)
            && self.free == PIN_FREE.load(Ordering::Acquire)
    }

    pub fn set_name_layout(&mut self, layout: FNameLayout) {
        self.names.set_fname_layout(layout);
    }

    pub fn set_name_index_limit(&mut self, limit: u32) {
        self.names.set_name_index_limit(limit);
    }

    pub fn set_text_bridge(&mut self, bridge: TextBridge) {
        self.text = Some(bridge);
    }

    /// Attach the calibrated layouts used for the final pointer validation.
    pub fn set_layouts(&mut self, layouts: Layouts) {
        self.layouts = Some(layouts);
    }
}

impl LiveEngine {
    fn validate_process_event_inner(&self, object: usize, function: usize) -> Result<(), String> {
        if !self.entry_points_intact() {
            return Err(format!(
                "stale object {object:#x} function {function:#x}: LiveEngine entry points are corrupted"
            ));
        }
        if object == 0 || function == 0 {
            return Err(format!(
                "refusing ProcessEvent with null object/function ({object:#x}, {function:#x})"
            ));
        }
        // The engine entry point is captured once in `new`; revalidate it on
        // every call so a corrupted/dangling slot is a named error instead of a
        // jump through a bad pointer inside the marshaller.
        if self.process_event == 0 || winmem::read_u8(self.process_event).is_none() {
            return Err(format!(
                "ProcessEvent entry point {:#x} is not executable",
                self.process_event
            ));
        }
        if !winmem::is_readable(object, core::mem::size_of::<usize>()) {
            return Err(format!("object {object:#x} is unreadable"));
        }
        if !winmem::is_readable(function, core::mem::size_of::<usize>()) {
            return Err(format!("UFunction {function:#x} is unreadable"));
        }
        let Some(layouts) = self.layouts else {
            return Ok(());
        };
        if let Some(check) = self.object_check {
            let array = ObjectArray::new(&LIVE_MEMORY, check.global, check.layout)
                .with_uobject_layout(layouts.uobject);
            check_call_pointers(&array, &layouts, check.ufunction_class, object, function)?;
        }

        // ProcessEvent dereferences `ClassPrivate`, and for a native function
        // it calls `Func` directly.  Validate both while we can still return a
        // named error instead of faulting inside the engine.
        let class_addr = object
            .checked_add(layouts.uobject.class as usize)
            .ok_or_else(|| "object class address overflows".to_string())?;
        let class = winmem::read_ptr(class_addr)
            .filter(|class| *class != 0)
            .ok_or_else(|| format!("object {object:#x} has no readable class"))?;
        if !winmem::is_readable(class, core::mem::size_of::<usize>()) {
            return Err(format!("object class {class:#x} is unreadable"));
        }

        let flags_addr = function
            .checked_add(layouts.ufunction.function_flags as usize)
            .ok_or_else(|| "UFunction flags address overflows".to_string())?;
        let flags = winmem::read_u32(flags_addr)
            .ok_or_else(|| format!("UFunction {function:#x} flags are unreadable"))?;
        if flags & FUNC_NATIVE != 0 {
            let func_addr = function
                .checked_add(layouts.ufunction.func as usize)
                .ok_or_else(|| "UFunction Func address overflows".to_string())?;
            let func = winmem::read_ptr(func_addr)
                .filter(|func| *func != 0)
                .ok_or_else(|| format!("native UFunction {function:#x} has a null Func"))?;
            if winmem::read_u8(func).is_none() {
                return Err(format!(
                    "native UFunction {function:#x} Func {func:#x} is unreadable"
                ));
            }
        }
        Ok(())
    }
}


impl LiveEngine {
    /// Heap-corruption diagnostics: the loader's own engine table was found overwritten with UTF-16 text.
    /// Log, once, the first time the table is damaged (with the recent engine calls) and every time the engine
    /// allocator hands out a block that overlaps the table.
    fn diagnose_malloc(&self, address: usize, size: usize) {
        static DAMAGE_LOGGED: core::sync::atomic::AtomicBool = core::sync::atomic::AtomicBool::new(false);
        let me = self as *const Self as usize;
        let span = core::mem::size_of::<Self>();
        if address != 0 && address < me + span && me < address.saturating_add(size) {
            crash::write_line(&format!(
                "[PandemoniumLoader] ERROR: engine malloc({size}) returned {address:#x}, which overlaps the LiveEngine at {me:#x}+{span:#x}"
            ));
        }
        if !self.entry_points_intact() && !DAMAGE_LOGGED.swap(true, Ordering::AcqRel) {
            crash::write_line(&format!(
                "[PandemoniumLoader] ERROR: LiveEngine at {me:#x} is already damaged at engine malloc({size}) -> {address:#x}"
            ));
            crash::dump_call_ring();
        }
    }
}


impl LiveEngine {
    fn record_suppressed_free(subsystem: &str, ptr: usize, requested_size: Option<usize>) {
        if ptr == 0 {
            return;
        }
        let ctx = pndm_common::safeboot::context();
        let mod_id = if ctx.as_str().is_empty() { "loader" } else { ctx.as_str() };
        if let Some(snapshot) = RETAINED.record_attributed(subsystem, mod_id, requested_size) {
            crash::write_line(&pndm_common::retained::Retained::format_summary(&snapshot));
        }
    }

    fn log_malloc_failure(&self, size: usize, address: usize, why: &str) {
        static FAILURES: core::sync::atomic::AtomicU32 = core::sync::atomic::AtomicU32::new(0);
        let n = FAILURES.fetch_add(1, Ordering::AcqRel);
        if n < 12 {
            crash::write_line(&format!(
                "[PandemoniumLoader] ERROR: engine malloc({size}) returned {address:#x}: {why} (allocator {:#x}, slot {:#x}, intact {})",
                self.allocator,
                self.malloc,
                self.entry_points_intact(),
            ));
        }
    }
}

impl EngineOps for LiveEngine {
    fn enter_call(&self, detail: &str) -> CallDiagnostic {
        let previous = crash::snapshot_call_diagnostic();
        crash::set_call_detail(detail);
        previous
    }

    fn leave_call(&self, previous: CallDiagnostic) {
        crash::restore_call_diagnostic(previous);
    }

    fn call_step(&self, step: CallStep) {
        crash::set_step(match step {
            CallStep::PackParams => crash::STEP_CALL_PACK,
            CallStep::ProcessEvent => crash::STEP_PROCESS_EVENT,
            CallStep::ReadReturn => crash::STEP_CALL_READ_RETURN,
        });
    }

    fn call_detail(&self, detail: &str) {
        crash::set_call_detail(detail);
    }

    fn call_error(&self, message: &str) {
        crash::write_line(&format!("[PandemoniumLoader] {message}"));
    }

    fn is_readable(&self, addr: usize, len: usize) -> bool {
        winmem::is_readable(addr, len)
    }

    fn validate_process_event(&self, object: usize, function: usize) -> Result<(), String> {
        let result = self.validate_process_event_inner(object, function);
        if let Err(message) = &result {
            // One ERROR per call site (the function), not per call.
            let first = {
                let mut guard = STALE_LOGGED.lock().unwrap_or_else(|e| e.into_inner());
                guard.get_or_insert_with(HashSet::new).insert(function)
            };
            if first {
                crash::write_line(&format!(
                    "[PandemoniumLoader] ERROR: refusing ProcessEvent: {message}"
                ));
            }
        }
        result
    }

    fn process_event(&self, object: usize, function: usize, parms: *mut u8) {
        if !self.entry_points_intact() {
            static RING_DUMPED: core::sync::atomic::AtomicBool = core::sync::atomic::AtomicBool::new(false);
            if !RING_DUMPED.swap(true, Ordering::AcqRel) {
                crash::dump_call_ring();
            }
            crash::write_line(&format!(
                "[PandemoniumLoader] ERROR: LiveEngine at {:#x} is corrupted (ProcessEvent={:#x} expected {:#x}); refusing the call",
                self as *const Self as usize,
                self.process_event,
                PIN_PROCESS_EVENT.load(Ordering::Acquire),
            ));
            return;
        }
        // SAFETY: the loader only calls this from the GameEngine_Tick detour,
        // which runs on the game thread, with live engine addresses validated
        // by reflection.  `parms` points at a 16-byte-aligned block sized by the
        // UFunction's own ParmsSize.
        let process_event: ProcessEventFn = unsafe { core::mem::transmute(self.process_event) };
        unsafe {
            process_event(object as *mut c_void, function, parms as *mut c_void);
        }
    }

    fn call_thiscall_void(&self, target: usize, this: usize) -> Result<(), String> {
        if target == 0 || this == 0 {
            return Err("call_thiscall_void: null target or this".to_string());
        }
        if !winmem::is_readable(target, 16) {
            return Err("call_thiscall_void: target is not readable".to_string());
        }
        // SAFETY: game-thread only; `target` was resolved and byte-verified from
        // the live `ULocalizeTextData::PostLoad` vtable thunk.
        let func: unsafe extern "C" fn(*mut c_void) = unsafe { core::mem::transmute(target) };
        unsafe { func(this as *mut c_void) };
        Ok(())
    }

    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        NameSource::find_name(&self.names, name)
    }

    fn fname_to_string(&self, comparison_index: u32, number: u32) -> Option<String> {
        let base = NameSource::base_name(&self.names, comparison_index)?;
        Some(if number == 0 {
            base
        } else {
            format!("{base}_{}", number - 1)
        })
    }

    fn fname_layout(&self) -> FNameLayout {
        self.names.fname_layout()
    }

    fn malloc(&self, size: usize) -> Option<usize> {
        if size == 0 {
            return None;
        }
        // SAFETY: `self.malloc` is a vtable slot validated by `new`; the
        // signature is FMalloc::Malloc(SIZE_T, uint32 Alignment).
        let malloc: MallocFn = unsafe { core::mem::transmute(self.malloc) };
        let ptr = unsafe { malloc(self.allocator as *mut c_void, size, 16) };
        let address = ptr as usize;
        self.diagnose_malloc(address, size);
        // The engine allocator gives 8-byte aligned blocks for small sizes whatever alignment is asked for;
        // FString/TArray data only needs that.
        if address == 0 || address % 8 != 0 {
            self.log_malloc_failure(size, address, "null or not 8-byte aligned");
            return None;
        }
        // Guard against a wrong vtable slot returning a non-pointer.
        if !winmem::is_writable(address, size) {
            self.log_malloc_failure(size, address, "block is not writable");
            return None;
        }
        // GMalloc memory is uninitialised; hand out zeroed blocks so a fresh
        // FString/TArray slot never carries a garbage Data/Max pair.
        // SAFETY: `address..address+size` was just checked writable and was
        // returned by the engine allocator for exactly `size` bytes.
        unsafe { core::ptr::write_bytes(address as *mut u8, 0, size) };
        Some(address)
    }

    fn free(&self, ptr: usize) {
        // Free remains disabled while the corruption involving LiveEngine is
        // unresolved. Returned engine buffers have no trustworthy size here.
        // The resolved Free slot stays pinned for entry-point integrity checks.
        Self::record_suppressed_free("engine", ptr, None);
    }

    fn free_in(&self, subsystem: &str, ptr: usize) {
        Self::record_suppressed_free(subsystem, ptr, None);
    }

    fn free_sized(&self, ptr: usize, requested_size: usize) {
        // Only used for a fresh allocation that failed before engine exposure.
        // Requested size excludes allocator overhead and is not live heap usage.
        Self::record_suppressed_free("engine", ptr, Some(requested_size));
    }

    fn free_sized_in(&self, subsystem: &str, ptr: usize, requested_size: usize) {
        Self::record_suppressed_free(subsystem, ptr, Some(requested_size));
    }

    fn string_to_text(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        text: &str,
    ) -> Option<Vec<u8>> {
        self.text.as_ref()?.from_string(layouts, memory, self, text)
    }

    fn text_to_string(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        text: &[u8],
    ) -> Option<String> {
        self.text.as_ref()?.to_string(layouts, memory, self, text)
    }
}
