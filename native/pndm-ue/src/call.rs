//! `UObject::ProcessEvent` invocation with parameter marshalling (M3).
//!
//! A `UFunction` describes its parameters as a chain of `FProperty`s hanging off
//! `UStruct::ChildProperties`.  To call it we build a zeroed, 16-byte-aligned
//! block of `Function->ParmsSize` bytes, copy every argument into the offset
//! that its `FProperty` declares, call the resolved native `ProcessEvent`, and
//! then read the `ReturnValue`/`CPF_OutParm` properties out of the same block.
//!
//! Only `pndm_scan::layout::Memory` is touched here, so the packing and
//! unpacking logic is unit tested against synthetic memory on any host.  The
//! engine-specific pieces (the `FName` constructor, `GMalloc` and the real
//! `ProcessEvent` call) sit behind [`EngineOps`]; the production implementation
//! lives in `pndm-loader`.
//!
//! `ProcessEvent` must run on the game thread.  M3 calls it only from a
//! `GameEngine_Tick` detour (see the `pndm-hook` crate); the loader never calls
//! [`call_function`] from its worker thread.
//!
//! # Ownership: leak, do not free
//!
//! The engine allocator (`GMalloc`) is the only allocator involved.  Memory
//! that a called UFUNCTION can see belongs to the engine, even when we created
//! it, because the script VM may move/reallocate/free an input or take ownership
//! of a by-value parameter.
//!
//! * Input `FString` TCHAR buffers are allocated through `GMalloc` (never with
//!   Rust's allocator).  They are deliberately **leaked** after `ProcessEvent`:
//!   a `FString` parameter may be passed by value and moved into the callee, so
//!   freeing it afterwards would be a double free (`MallocBinned3` fatal).
//!   One small buffer per string argument is an accepted temporary leak.
//! * Out/return `FString` buffers are allocated by the engine on the caller's
//!   behalf; they are copied out and released through `GMalloc` (the engine
//!   still owns the allocator, but not the returned buffer).
//! * `FText` is opaque and ref-counted (`TSharedRef<ITextData>` + flags); its
//!   size comes from the parameter's `ElementSize` (16 bytes / `0x10` here, UE5
//!   usually 24 / `0x18`).  Copying the bytes without incrementing the
//!   refcount and then destroying both copies releases the same reference
//!   twice, which also dies in `MallocBinned3`.  Therefore an `FText` produced
//!   by `KismetTextLibrary:Conv_StringToText` is **moved** into the parameter
//!   slot with one release left to the engine, and the source reference is
//!   never destroyed (leaked).  A `GetText` return is read through
//!   `Conv_TextToString` once and likewise leaked.  Never run a destructor, a
//!   `GMalloc::Free`, or a second copy over either buffer afterwards.
//!
//! In short: we may free only buffers we allocated that the engine provably
//! did not take ownership of; when in doubt, leak.  The bounded leaks are
//! logged as TODOs here and can be collected by a future owner-aware API.

use std::collections::HashMap;
use std::fmt::{self, Write as _};

use pndm_scan::layout::{read_array, read_ptr, read_u16, read_u32, read_u64, Memory};

use crate::callring::Phase;
use crate::layout::{FNameLayout, FNameValue, Layouts};
use crate::properties::{BoolMask, PropertyKind, Value, MAX_ARRAY_ELEMENTS, MAX_VALUE_DEPTH};

/// `CPF_Parm`: the property is a function parameter (including the return).
pub const CPF_PARM: u64 = 0x0000_0000_0000_0080;
/// `CPF_OutParm`: the parameter is written back by the function.
pub const CPF_OUT_PARM: u64 = 0x0000_0000_0000_0100;
/// `CPF_ReturnParm`: the parameter is the function's return value.
pub const CPF_RETURN_PARM: u64 = 0x0000_0000_0000_0400;

/// `UFunction::ReturnValueOffset` when the function returns nothing.
pub const NO_RETURN_VALUE: u16 = 0xffff;

/// Upper bound for `UFunction::ParmsSize` (a `uint16` in practice).
const MAX_PARMS_SIZE: usize = 0x1_0000;
/// Upper bound for the number of properties on a function.
const MAX_PARAMS: usize = 512;
/// Upper bound for an `FString` copied out of the engine.
const MAX_STRING_CHARS: usize = 16 * 1024 * 1024;

/// Sub-stage of [`call_function`], reported to the engine implementation so a
/// crash log can name the last action on the game thread.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CallStep {
    PackParams,
    ProcessEvent,
    ReadReturn,
}

/// Fixed-size state saved while a nested engine call owns the crash breadcrumb.
/// Implementations may use `step` to preserve their own diagnostic stage.
pub struct CallDiagnostic {
    pub detail: [u8; 768],
    pub len: usize,
    pub step: Option<usize>,
}

impl Default for CallDiagnostic {
    fn default() -> Self {
        Self { detail: [0; 768], len: 0, step: None }
    }
}

struct CallDiagnosticGuard<'a> {
    ops: &'a dyn EngineOps,
    previous: Option<CallDiagnostic>,
}

impl Drop for CallDiagnosticGuard<'_> {
    fn drop(&mut self) {
        if let Some(previous) = self.previous.take() {
            self.ops.leave_call(previous);
        }
    }
}

/// Engine operations the marshaller cannot perform itself.
///
/// Implementations are engine-backed in the loader; tests use a mock.  Every
/// method must be total (return `None`/do nothing on failure) and must not
/// panic.
pub trait EngineOps {
    /// Raw `FName` identity for `name` (engine constructor, find or add).
    fn find_name(&self, name: &str) -> Option<(u32, u32)>;
    /// Optional progress hook for crash diagnostics.
    fn call_step(&self, _step: CallStep) {}
    /// Breadcrumb describing the call and its return property, copied into a
    /// fixed crash-log buffer before `ProcessEvent`.  The default is a no-op
    /// for synthetic test worlds.
    fn call_detail(&self, _detail: &str) {}
    /// Publish an initial breadcrumb and return the previous diagnostic state.
    fn enter_call(&self, detail: &str) -> CallDiagnostic {
        self.call_detail(detail);
        CallDiagnostic::default()
    }
    /// Restore the diagnostic state after a call (including on early return).
    fn leave_call(&self, _previous: CallDiagnostic) {
        self.call_detail("");
    }
    /// Whether `[addr, addr + len)` is readable.  The live implementation uses
    /// `VirtualQuery`; synthetic test worlds default to `true` because their
    /// [`Memory`] reads already reject unmapped ranges.
    fn is_readable(&self, _addr: usize, _len: usize) -> bool {
        true
    }
    /// Final live-pointer validation immediately before `ProcessEvent`.
    fn validate_process_event(&self, _object: usize, _function: usize) -> Result<(), String> {
        Ok(())
    }
    /// Render a raw `FName` identity, including the `_N` suffix.
    fn fname_to_string(&self, comparison_index: u32, number: u32) -> Option<String>;
    /// In-memory `FName` shape used by delegate invocation entries.
    fn fname_layout(&self) -> FNameLayout {
        FNameLayout::TwoFields
    }
    /// `GMalloc->Malloc(size)`; 16-byte aligned engine memory.
    ///
    /// This is the injected engine allocator (the tests use a mock GMalloc).
    /// Every `FString` TCHAR buffer that the engine will see must come from
    /// here, never from a Rust `Vec`/`Box`.
    fn malloc(&self, size: usize) -> Option<usize>;
    /// `GMalloc->Free(ptr)`.
    ///
    /// Only called for buffers we allocated with [`EngineOps::malloc`] or for
    /// an out/return `FString` the engine handed to us.  It is never called for
    /// an input `FString` or for `FText` bytes (those are leaked on purpose;
    /// see the module ownership notes).
    fn free(&self, ptr: usize);
    /// Free a buffer attributed to `subsystem` (`"call"`, `"write"`, etc.).
    fn free_in(&self, _subsystem: &str, ptr: usize) {
        self.free(ptr);
    }
    /// Free a fresh allocation whose original requested size is still known.
    /// Implementations that do not track sizes retain the normal free behavior.
    fn free_sized(&self, ptr: usize, _requested_size: usize) {
        self.free(ptr);
    }
    /// Free a fresh allocation attributed to `subsystem` with known requested size.
    fn free_sized_in(&self, _subsystem: &str, ptr: usize, requested_size: usize) {
        self.free_sized(ptr, requested_size);
    }
    /// Report a non-fatal integrity problem of a call (e.g. a smashed canary).
    fn call_error(&self, _message: &str) {}
    /// `UObject::ProcessEvent(this, function, params)`.  Game thread only.
    fn process_event(&self, object: usize, function: usize, parms: *mut u8);
    /// Invoke a native `void (this)` member function on the game thread.
    /// Returns `Err` when unsupported by the backend.
    fn call_thiscall_void(&self, _target: usize, _this: usize) -> Result<(), String> {
        Err("call_thiscall_void is not supported by this backend".to_string())
    }
    /// `KismetTextLibrary:Conv_StringToText` on the CDO.
    ///
    /// The returned bytes are the engine's own `FText` value.  Its length is
    /// whatever `Conv_StringToText` reports as its return property's
    /// `ElementSize` (16 / `0x10` here, UE5: 24 / `0x18`), not a hard-coded
    /// size.  The source reference is leaked; callers move the bytes into one
    /// parameter slot and must never destroy the source.
    fn string_to_text(&self, layouts: &Layouts, memory: &dyn Memory, text: &str)
        -> Option<Vec<u8>>;
    /// `KismetTextLibrary:Conv_TextToString` on the CDO.
    ///
    /// The input `FText` bytes are passed once without incrementing the
    /// refcount; the conversion only borrows them, so the caller keeps leaking
    /// the reference afterwards.
    fn text_to_string(&self, layouts: &Layouts, memory: &dyn Memory, text: &[u8])
        -> Option<String>;
}

/// A failed call, with the stage that failed for the loader log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CallError {
    pub stage: &'static str,
    pub message: String,
}

impl CallError {
    fn new(stage: &'static str, message: impl Into<String>) -> Self {
        Self {
            stage,
            message: message.into(),
        }
    }
}

impl fmt::Display for CallError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.stage, self.message)
    }
}

impl std::error::Error for CallError {}

/// Return value plus every `CPF_OutParm` of a call, in declaration order.
#[derive(Debug, Clone, PartialEq)]
pub struct Values {
    pub return_value: Option<Value>,
    pub out_params: Vec<Value>,
    /// Raw parameter block captured immediately after `ProcessEvent`.
    ///
    /// This is diagnostics only: it contains the engine-written return value,
    /// out parameters and any input pointers the caller still owns.  It lets
    /// the live self-test show exactly what the engine left behind even when a
    /// property walk did not recognise a parameter.
    pub parms: Vec<u8>,
}

impl fmt::Display for Values {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "return={:?}", self.return_value)?;
        if !self.out_params.is_empty() {
            write!(f, " out={:?}", self.out_params)?;
        }
        Ok(())
    }
}

/// One `CPF_Parm` property of a `UFunction`.
#[derive(Debug, Clone)]
struct Param {
    address: usize,
    offset: usize,
    element_size: usize,
    array_dim: usize,
    flags: u64,
    kind: PropertyKind,
    bool_mask: Option<BoolMask>,
    struct_type: usize,
    /// `FArrayProperty::Inner` for `ArrayProperty` parameters.
    inner: usize,
}

impl Param {
    fn size(&self) -> usize {
        self.element_size.saturating_mul(self.array_dim)
    }

    fn is_parm(&self) -> bool {
        is_parameter_flags(self.flags)
    }

    fn is_out(&self) -> bool {
        self.flags & CPF_OUT_PARM != 0
    }

    fn is_return(&self) -> bool {
        self.flags & CPF_RETURN_PARM != 0
    }
}

/// Diagnostic description of one function parameter, used by the live loader's
/// always-on M3 log.  It is deliberately separate from the internal
/// [`Param`] so unit tests and callers keep a stable, simple API.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FunctionParamInfo {
    /// `FField::NamePrivate` rendered through the engine, when available.
    pub name: Option<String>,
    /// Property class (`StrProperty`, `TextProperty`, ...).
    pub class_name: String,
    /// `Offset_Internal`, relative to the parameter block.
    pub offset: usize,
    /// `ElementSize`.
    pub element_size: usize,
    /// `ArrayDim`.
    pub array_dim: usize,
    /// `ElementSize * ArrayDim`.
    pub size: usize,
    /// `FProperty::PropertyFlags`.
    pub flags: u64,
}

/// A property counts as a function parameter when any of the parameter bits is
/// set.  Return values normally carry `CPF_Parm | CPF_OutParm | CPF_ReturnParm`,
/// but some builds/variants only mark the return bit; accepting all three keeps
/// such a return property in the walk instead of silently dropping it.
fn is_parameter_flags(flags: u64) -> bool {
    flags & (CPF_PARM | CPF_OUT_PARM | CPF_RETURN_PARM) != 0
}

/// Property class names mapped to [`PropertyKind`] once per call.
struct KindTable {
    kinds: HashMap<(u32, u32), PropertyKind>,
}

impl KindTable {
    fn new(ops: &dyn EngineOps) -> Self {
        const NAMES: &[&str] = &[
            "BoolProperty",
            "Int8Property",
            "Int16Property",
            "IntProperty",
            "Int64Property",
            "UInt16Property",
            "UInt32Property",
            "UInt64Property",
            "FloatProperty",
            "DoubleProperty",
            "ByteProperty",
            "EnumProperty",
            "NameProperty",
            "StrProperty",
            "TextProperty",
            "ObjectProperty",
            "ClassProperty",
            "WeakObjectProperty",
            "SoftObjectProperty",
            "SoftClassProperty",
            "StructProperty",
            "ArrayProperty",
            "MapProperty",
            "SetProperty",
            "InterfaceProperty",
            "LazyObjectProperty",
        ];
        let mut kinds = HashMap::with_capacity(NAMES.len());
        for name in NAMES {
            if let Some(key) = ops.find_name(name) {
                kinds.insert(key, PropertyKind::from_class_name(name));
            }
        }
        Self { kinds }
    }

    fn kind(&self, key: (u32, u32)) -> Option<PropertyKind> {
        self.kinds.get(&key).cloned()
    }
}

fn read_u8(mem: &dyn Memory, addr: usize) -> Option<u8> {
    read_array::<1>(mem, addr).map(|bytes| bytes[0])
}

/// A zeroed, 16-byte-aligned parameter block.
///
/// The block lives on the stack/heap of the calling thread.  `ProcessEvent`
/// only reads and writes it during the call, so a local allocation is enough
/// (the spec allows either a local aligned buffer or `GMalloc`).
struct ParamBuffer {
    blocks: Vec<Block>,
    len: usize,
    /// Bytes the engine may legitimately touch (>= `len`); the guard follows.
    reserved: usize,
}

/// Bytes of canary placed after the reserved parameter area.
const GUARD_BYTES: usize = 64;
const GUARD_PATTERN: u8 = 0xA5;

#[repr(C, align(16))]
#[derive(Clone, Copy)]
struct Block([u8; 16]);

impl ParamBuffer {
    fn new(len: usize) -> Self {
        let count = len.div_ceil(16).max(1);
        Self {
            blocks: vec![Block([0u8; 16]); count],
            len,
            reserved: count * 16,
        }
    }

    /// Heap block of `len` logical bytes, `reserved` zeroed bytes (rounded up
    /// to 16) the engine may write, and a canary behind them.
    fn guarded(len: usize, reserved: usize) -> Self {
        let reserved = reserved.max(len).div_ceil(16).max(1) * 16;
        let count = (reserved + GUARD_BYTES) / 16;
        let mut buffer = Self {
            blocks: vec![Block([0u8; 16]); count],
            len,
            reserved,
        };
        // SAFETY: the guard lies inside the allocation (`count * 16` bytes).
        unsafe {
            core::ptr::write_bytes(buffer.as_mut_ptr().add(reserved), GUARD_PATTERN, GUARD_BYTES);
        }
        buffer
    }

    /// True when the canary behind the reserved area is untouched.
    fn guard_intact(&self) -> bool {
        if self.blocks.len() * 16 < self.reserved + GUARD_BYTES {
            return true; // unguarded buffer
        }
        // SAFETY: the guard lies inside the allocation.
        let guard = unsafe {
            core::slice::from_raw_parts(self.as_ptr().add(self.reserved), GUARD_BYTES)
        };
        guard.iter().all(|byte| *byte == GUARD_PATTERN)
    }

    /// Copy an existing engine parameter block into an aligned local buffer.
    fn from_slice(src: &[u8]) -> Self {
        let mut buffer = Self::new(src.len());
        if !src.is_empty() {
            // SAFETY: both allocations cover `src.len()` bytes and do not
            // overlap (the local buffer is freshly allocated).
            unsafe {
                core::ptr::copy_nonoverlapping(src.as_ptr(), buffer.as_mut_ptr(), src.len());
            }
        }
        buffer
    }

    /// Write the whole buffer back to an engine-owned parameter block.
    fn copy_to(&self, dst: *mut u8) {
        if dst.is_null() || self.len == 0 {
            return;
        }
        // SAFETY: callers pass a live `ParmsSize` block (or one of the same
        // length); the source is this buffer's own allocation.
        unsafe {
            core::ptr::copy_nonoverlapping(self.as_ptr(), dst, self.len);
        }
    }

    fn as_mut_ptr(&mut self) -> *mut u8 {
        self.blocks.as_mut_ptr() as *mut u8
    }

    fn as_ptr(&self) -> *const u8 {
        self.blocks.as_ptr() as *const u8
    }

    fn bytes(&self) -> &[u8] {
        // SAFETY: `blocks` is a contiguous allocation of `count * 16` bytes and
        // `len <= count * 16`.
        unsafe { core::slice::from_raw_parts(self.as_ptr(), self.len) }
    }

    fn write(&mut self, offset: usize, bytes: &[u8]) -> Result<(), CallError> {
        let end = offset
            .checked_add(bytes.len())
            .ok_or_else(|| CallError::new("pack", "parameter offset overflows"))?;
        if end > self.len {
            return Err(CallError::new(
                "pack",
                format!(
                    "parameter write [{offset:#x}..{end:#x}) exceeds ParmsSize {:#x}",
                    self.len
                ),
            ));
        }
        // SAFETY: the bounds check above proves the range is inside the
        // allocation.
        unsafe {
            core::ptr::copy_nonoverlapping(
                bytes.as_ptr(),
                self.as_mut_ptr().add(offset),
                bytes.len(),
            );
        }
        Ok(())
    }

    fn read(&self, offset: usize, len: usize) -> Option<&[u8]> {
        self.bytes().get(offset..offset.checked_add(len)?)
    }

    /// Zero a range inside the block after its value has been moved out.
    fn zero(&mut self, offset: usize, len: usize) -> Result<(), CallError> {
        let end = offset
            .checked_add(len)
            .ok_or_else(|| CallError::new("return", "parameter offset overflows"))?;
        if end > self.len {
            return Err(CallError::new(
                "return",
                format!(
                    "parameter range [{offset:#x}..{end:#x}) exceeds ParmsSize {:#x}",
                    self.len
                ),
            ));
        }
        // SAFETY: the bounds check proves the range is inside the allocation.
        unsafe {
            core::ptr::write_bytes(self.as_mut_ptr().add(offset), 0, len);
        }
        Ok(())
    }

    fn write_usize(&mut self, offset: usize, value: usize) -> Result<(), CallError> {
        self.write(offset, &(value as u64).to_le_bytes())
    }

    fn write_i64(&mut self, offset: usize, value: i64) -> Result<(), CallError> {
        self.write(offset, &value.to_le_bytes())
    }

    fn write_u64(&mut self, offset: usize, value: u64) -> Result<(), CallError> {
        self.write(offset, &value.to_le_bytes())
    }

    fn write_i32(&mut self, offset: usize, value: i32) -> Result<(), CallError> {
        self.write(offset, &value.to_le_bytes())
    }

    fn write_u32(&mut self, offset: usize, value: u32) -> Result<(), CallError> {
        self.write(offset, &value.to_le_bytes())
    }

    fn write_i16(&mut self, offset: usize, value: i16) -> Result<(), CallError> {
        self.write(offset, &value.to_le_bytes())
    }

    fn write_u16(&mut self, offset: usize, value: u16) -> Result<(), CallError> {
        self.write(offset, &value.to_le_bytes())
    }

    fn write_f32(&mut self, offset: usize, value: f32) -> Result<(), CallError> {
        self.write(offset, &value.to_le_bytes())
    }

    fn write_f64(&mut self, offset: usize, value: f64) -> Result<(), CallError> {
        self.write(offset, &value.to_le_bytes())
    }
}

/// Move an `FText` value out of a completed parameter block.
///
/// `FText` carries a reference-counted `TSharedRef<ITextData>`.  Copying the
/// bytes *without* clearing the source creates two owners for one reference:
/// the engine destroys one, and the other then points at freed `ITextData`, so
/// the next virtual call reads a garbage vtable (in the observed crash the
/// vtable address was UTF-16 text).  Treat the engine's return/out slot as a
/// move: copy the bytes and zero the source, exactly like a C++ move leaves its
/// source empty.  No destructor is ever run over bytes this code did not
/// initialise.
fn take_text_bytes(
    buffer: &mut ParamBuffer,
    offset: usize,
    size: usize,
) -> Result<Vec<u8>, CallError> {
    let bytes = buffer
        .read(offset, size)
        .ok_or_else(|| CallError::new("return", "FText is truncated in the parameter block"))?
        .to_vec();
    buffer.zero(offset, size)?;
    Ok(bytes)
}

/// Header fields of a `UFunction` that describe the parameter block.
#[derive(Debug, Clone, Copy)]
struct FunctionHeader {
    num_parms: usize,
    parms_size: usize,
    return_offset: u16,
}

fn function_header(
    memory: &dyn Memory,
    layouts: &Layouts,
    function: usize,
) -> Result<FunctionHeader, CallError> {
    let ufunction = layouts.ufunction;
    let num_parms = read_u8(
        memory,
        function
            .checked_add(ufunction.num_parms as usize)
            .ok_or_else(|| CallError::new("call", "function address overflows"))?,
    )
    .ok_or_else(|| CallError::new("call", "UFunction::NumParms is unreadable"))?
        as usize;
    let parms_size = read_u16(
        memory,
        function
            .checked_add(ufunction.parms_size as usize)
            .ok_or_else(|| CallError::new("call", "function address overflows"))?,
    )
    .ok_or_else(|| CallError::new("call", "UFunction::ParmsSize is unreadable"))?
        as usize;
    if parms_size > MAX_PARMS_SIZE {
        return Err(CallError::new(
            "call",
            format!("implausible ParmsSize {parms_size:#x}"),
        ));
    }
    let return_offset = read_u16(
        memory,
        function
            .checked_add(ufunction.return_value_offset as usize)
            .ok_or_else(|| CallError::new("call", "function address overflows"))?,
    )
    .unwrap_or(NO_RETURN_VALUE);
    Ok(FunctionHeader {
        num_parms,
        parms_size,
        return_offset,
    })
}

/// Walk one property chain and describe every entry that carries a parameter
/// flag.
///
/// `flags_offset` and `next_offset` are explicit so the caller can retry with
/// the known UE5 offsets when calibration could not identify them.  A
/// `ChildProperties` chain follows `FField::Next`, while `UStruct::PropertyLink`
/// (when this build populates it) can follow `FProperty::PropertyLinkNext`.
fn walk_param_chain(
    memory: &dyn Memory,
    layouts: &Layouts,
    ops: &dyn EngineOps,
    kinds: &KindTable,
    first: usize,
    flags_offset: usize,
    next_offset: usize,
) -> Result<Vec<Param>, CallError> {
    let ffield = layouts.ffield;
    let fprop = layouts.fproperty;

    let mut params = Vec::new();
    let mut current = first;
    let mut seen = std::collections::HashSet::new();
    while current != 0 {
        if params.len() >= MAX_PARAMS || !seen.insert(current) {
            return Err(CallError::new(
                "params",
                format!("parameter chain exceeds {MAX_PARAMS} nodes or cycles"),
            ));
        }
        let base = current;
        let meta = |offset: u32| base.checked_add(offset as usize);
        let next = meta(next_offset as u32).and_then(|addr| read_ptr(memory, addr));

        let flags = read_u64(
            memory,
            base.checked_add(flags_offset)
                .ok_or_else(|| CallError::new("params", "PropertyFlags address overflows"))?,
        )
        .ok_or_else(|| CallError::new("params", "PropertyFlags is unreadable"))?;
        // Non-parameter locals can have any property class; only parameter
        // entries are marshalled, so skip everything else before resolving the
        // field class.
        if !is_parameter_flags(flags) {
            current = match next {
                Some(next) => next,
                None => break,
            };
            continue;
        }

        let class_ptr = meta(ffield.class_private)
            .and_then(|addr| read_ptr(memory, addr))
            .ok_or_else(|| CallError::new("params", format!("FFieldClass missing at {base:#x}")))?;
        if class_ptr == 0 {
            return Err(CallError::new(
                "params",
                format!("FFieldClass at {base:#x} is null"),
            ));
        }
        let class_key = class_ptr
            .checked_add(layouts.ffield_class.name as usize)
            .and_then(|addr| read_u32(memory, addr).zip(read_u32(memory, addr + 4)))
            .ok_or_else(|| CallError::new("params", "FFieldClass name is unreadable"))?;
        let kind = kinds.kind(class_key).ok_or_else(|| {
            let rendered = ops
                .fname_to_string(class_key.0, class_key.1)
                .unwrap_or_else(|| format!("#{:#x}/{}", class_key.0, class_key.1));
            CallError::new(
                "params",
                format!("unsupported parameter property class {rendered} at {base:#x}"),
            )
        })?;

        let offset = meta(fprop.offset_internal)
            .and_then(|addr| read_u32(memory, addr))
            .ok_or_else(|| CallError::new("params", "Offset_Internal is unreadable"))?
            as usize;
        let element_size = meta(fprop.element_size)
            .and_then(|addr| read_u32(memory, addr))
            .ok_or_else(|| CallError::new("params", "ElementSize is unreadable"))?
            as usize;
        let array_dim = meta(fprop.array_dim)
            .and_then(|addr| read_u32(memory, addr))
            .ok_or_else(|| CallError::new("params", "ArrayDim is unreadable"))?
            as usize;
        let bool_mask = if kind == PropertyKind::Bool && fprop.bool_field_size != 0 {
            let byte_offset = meta(fprop.bool_byte_offset)
                .and_then(|addr| read_u8(memory, addr))
                .ok_or_else(|| {
                    CallError::new("params", "FBoolProperty::ByteOffset is unreadable")
                })?;
            let byte_mask = meta(fprop.bool_byte_mask)
                .and_then(|addr| read_u8(memory, addr))
                .ok_or_else(|| CallError::new("params", "FBoolProperty::ByteMask is unreadable"))?;
            (byte_mask != 0).then_some(BoolMask {
                byte_offset,
                byte_mask,
            })
        } else {
            None
        };

        let struct_type = if kind == PropertyKind::Struct && fprop.struct_property_struct != 0 {
            meta(fprop.struct_property_struct)
                .and_then(|addr| read_ptr(memory, addr))
                .unwrap_or(0)
        } else {
            0
        };
        let inner = if kind == PropertyKind::Array && fprop.array_inner != 0 {
            meta(fprop.array_inner)
                .and_then(|addr| read_ptr(memory, addr))
                .unwrap_or(0)
        } else {
            0
        };

        params.push(Param {
            address: base,
            offset,
            element_size,
            array_dim,
            flags,
            kind,
            bool_mask,
            struct_type,
            inner,
        });

        current = match next {
            Some(next) => next,
            None => break,
        };
    }

    Ok(params)
}

/// Read an `FProperty`'s type/size metadata without requiring parameter flags.
///
/// Used to decode `ArrayProperty` elements; an element's `Offset_Internal` is
/// relative to the element, not the owning function, so callers can treat the
/// result as a standalone value descriptor.
fn read_property_meta(
    memory: &dyn Memory,
    layouts: &Layouts,
    kinds: &KindTable,
    address: usize,
) -> Result<Param, CallError> {
    let ffield = layouts.ffield;
    let fprop = layouts.fproperty;
    let meta = |offset: u32| address.checked_add(offset as usize);

    let class_ptr = meta(ffield.class_private)
        .and_then(|addr| read_ptr(memory, addr))
        .ok_or_else(|| CallError::new("array", "element FFieldClass is unreadable"))?;
    let class_key = class_ptr
        .checked_add(layouts.ffield_class.name as usize)
        .and_then(|addr| read_u32(memory, addr).zip(read_u32(memory, addr + 4)))
        .ok_or_else(|| CallError::new("array", "element FFieldClass name is unreadable"))?;
    let kind = kinds.kind(class_key).ok_or_else(|| {
        CallError::new(
            "array",
            format!("unsupported array element property class at {address:#x}"),
        )
    })?;
    let offset = meta(fprop.offset_internal)
        .and_then(|addr| read_u32(memory, addr))
        .ok_or_else(|| CallError::new("array", "element Offset_Internal is unreadable"))?
        as usize;
    let element_size = meta(fprop.element_size)
        .and_then(|addr| read_u32(memory, addr))
        .ok_or_else(|| CallError::new("array", "element ElementSize is unreadable"))?
        as usize;
    let array_dim = meta(fprop.array_dim)
        .and_then(|addr| read_u32(memory, addr))
        .ok_or_else(|| CallError::new("array", "element ArrayDim is unreadable"))?
        as usize;
    let bool_mask = if kind == PropertyKind::Bool && fprop.bool_field_size != 0 {
        let byte_offset = meta(fprop.bool_byte_offset)
            .and_then(|addr| read_u8(memory, addr))
            .ok_or_else(|| CallError::new("array", "element bool mask is unreadable"))?;
        let byte_mask = meta(fprop.bool_byte_mask)
            .and_then(|addr| read_u8(memory, addr))
            .ok_or_else(|| CallError::new("array", "element bool mask is unreadable"))?;
        (byte_mask != 0).then_some(BoolMask {
            byte_offset,
            byte_mask,
        })
    } else {
        None
    };
    let struct_type = if kind == PropertyKind::Struct && fprop.struct_property_struct != 0 {
        meta(fprop.struct_property_struct)
            .and_then(|addr| read_ptr(memory, addr))
            .unwrap_or(0)
    } else {
        0
    };
    let inner = if kind == PropertyKind::Array && fprop.array_inner != 0 {
        meta(fprop.array_inner)
            .and_then(|addr| read_ptr(memory, addr))
            .unwrap_or(0)
    } else {
        0
    };
    Ok(Param {
        address,
        offset,
        element_size,
        array_dim,
        flags: 0,
        kind,
        bool_mask,
        struct_type,
        inner,
    })
}

/// How well a candidate parameter walk agrees with the function header.
///
/// A wrong chain (`ChildProperties` versus `PropertyLink`) or a wrong
/// `PropertyFlags` offset is rejected by comparing against `NumParms`,
/// `ParmsSize` and `ReturnValueOffset`, all of which the engine maintains
/// independently of the walk.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct ParamScore {
    count_matches: bool,
    return_matches: bool,
    fits_parms_size: bool,
    chain_rank: u8,
    next_rank: u8,
    flags_rank: u8,
}

fn score_params(
    params: &[Param],
    header: FunctionHeader,
    chain_rank: u8,
    next_rank: u8,
    flags_rank: u8,
) -> ParamScore {
    let count_matches = params.len() == header.num_parms;
    let return_matches = if header.return_offset == NO_RETURN_VALUE {
        !params.iter().any(Param::is_return)
    } else {
        params
            .iter()
            .any(|param| param.is_return() || param.offset == header.return_offset as usize)
    };
    let fits_parms_size = params.iter().all(|param| {
        param
            .offset
            .checked_add(param.size())
            .is_some_and(|end| end <= header.parms_size)
    });
    ParamScore {
        count_matches,
        return_matches,
        fits_parms_size,
        chain_rank,
        next_rank,
        flags_rank,
    }
}

/// Walk the parameter chain of `function`.
///
/// UE5 keeps parameters in `UStruct::ChildProperties`, but this build also
/// exposes the same list through `UStruct::PropertyLink`; some functions only
/// populate the latter.  Both chains are therefore candidates.  The calibrated
/// `FProperty::PropertyFlags` offset is tried first, then the known UE5 offsets;
/// the winning walk is the one whose parameter count/return offset/size agree
/// with the `UFunction` header.
fn function_params(
    memory: &dyn Memory,
    layouts: &Layouts,
    ops: &dyn EngineOps,
    kinds: &KindTable,
    function: usize,
    header: FunctionHeader,
) -> Result<Vec<Param>, CallError> {
    let ustruct = layouts.ustruct;
    let ffield = layouts.ffield;
    let fprop = layouts.fproperty;

    let read_first = |offset: u32| -> usize {
        function
            .checked_add(offset as usize)
            .and_then(|addr| read_ptr(memory, addr))
            .unwrap_or(0)
    };
    let child = read_first(ustruct.child_properties);
    let link = if ustruct.property_link != 0 && ustruct.property_link != ustruct.child_properties {
        read_first(ustruct.property_link)
    } else {
        0
    };
    let chains: Vec<(u8, usize)> = match (child, link) {
        (0, 0) => Vec::new(),
        (0, link) => vec![(1, link)],
        (child, 0) => vec![(2, child)],
        (child, link) if child == link => vec![(2, child)],
        (child, link) => vec![(2, child), (1, link)],
    };

    let primary_flags = if layouts.fproperty.property_flags != 0 {
        layouts.fproperty.property_flags as usize
    } else {
        0x38
    };
    let mut flag_offsets: Vec<(u8, usize)> = vec![(2, primary_flags)];
    for offset in [0x38usize, 0x40, 0x30, 0x48] {
        if !flag_offsets.iter().any(|(_, seen)| *seen == offset) {
            flag_offsets.push((1, offset));
        }
    }

    let mut next_offsets: Vec<(u8, usize)> = vec![(2, ffield.next as usize)];
    if fprop.link_next != 0 && fprop.link_next != ffield.next {
        next_offsets.push((1, fprop.link_next as usize));
    }

    let mut best: Option<(ParamScore, Vec<Param>)> = None;
    let mut first_error: Option<CallError> = None;
    for (chain_rank, first) in chains {
        for (next_rank, next_offset) in next_offsets.iter().copied() {
            for (flags_rank, flags_offset) in flag_offsets.iter().copied() {
                match walk_param_chain(
                    memory,
                    layouts,
                    ops,
                    kinds,
                    first,
                    flags_offset,
                    next_offset,
                ) {
                    Ok(params) => {
                        let score =
                            score_params(&params, header, chain_rank, next_rank, flags_rank);
                        if best.as_ref().is_none_or(|(current, _)| score > *current) {
                            best = Some((score, params));
                        }
                    }
                    Err(error) => {
                        first_error.get_or_insert(error);
                    }
                }
            }
        }
    }

    match best {
        Some((_, params)) => Ok(params),
        None => match first_error {
            Some(error) => Err(error),
            None => Ok(Vec::new()),
        },
    }
}

impl Param {
    fn info(
        &self,
        memory: &dyn Memory,
        layouts: &Layouts,
        ops: &dyn EngineOps,
    ) -> FunctionParamInfo {
        let name = self
            .address
            .checked_add(layouts.ffield.name as usize)
            .and_then(|addr| read_u32(memory, addr).zip(read_u32(memory, addr + 4)))
            .and_then(|(index, number)| ops.fname_to_string(index, number));
        FunctionParamInfo {
            name,
            class_name: self.kind.class_name().to_string(),
            offset: self.offset,
            element_size: self.element_size,
            array_dim: self.array_dim,
            size: self.size(),
            flags: self.flags,
        }
    }
}

/// Describe the parameters of `function` exactly as [`call_function`] sees
/// them.  This is the diagnostic the live loader prints before an M3 call.
pub fn function_param_info(
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    function: usize,
) -> Result<Vec<FunctionParamInfo>, CallError> {
    let header = function_header(memory, layouts, function)?;
    let kinds = KindTable::new(ops);
    let params = function_params(memory, layouts, ops, &kinds, function, header)?;
    Ok(params
        .iter()
        .map(|param| param.info(memory, layouts, ops))
        .collect())
}

/// A `CPF_Parm` property described independently of its live `FProperty`.
///
/// This is the stable view hooks use: the hook layer walks the chain once per
/// invocation (and only while callbacks are registered) and can then read or
/// rewrite the parameter block by name or index without touching the chain
/// again.
#[derive(Debug, Clone)]
pub struct ParamLayout {
    pub name: Option<String>,
    pub offset: usize,
    pub element_size: usize,
    pub array_dim: usize,
    pub flags: u64,
    pub kind: PropertyKind,
    pub bool_mask: Option<BoolMask>,
    pub struct_type: usize,
    /// `FArrayProperty::Inner` for `ArrayProperty` parameters.
    pub inner: usize,
}

impl ParamLayout {
    pub fn size(&self) -> usize {
        self.element_size.saturating_mul(self.array_dim)
    }

    pub fn is_return(&self) -> bool {
        self.flags & CPF_RETURN_PARM != 0
    }

    pub fn is_out(&self) -> bool {
        self.flags & CPF_OUT_PARM != 0
    }
}

impl Param {
    fn layout(&self, memory: &dyn Memory, layouts: &Layouts, ops: &dyn EngineOps) -> ParamLayout {
        let name = self
            .address
            .checked_add(layouts.ffield.name as usize)
            .and_then(|addr| read_u32(memory, addr).zip(read_u32(memory, addr + 4)))
            .and_then(|(index, number)| ops.fname_to_string(index, number));
        ParamLayout {
            name,
            offset: self.offset,
            element_size: self.element_size,
            array_dim: self.array_dim,
            flags: self.flags,
            kind: self.kind.clone(),
            bool_mask: self.bool_mask,
            struct_type: self.struct_type,
            inner: self.inner,
        }
    }
}

impl ParamLayout {
    fn as_param(&self) -> Param {
        Param {
            address: 0,
            offset: self.offset,
            element_size: self.element_size,
            array_dim: self.array_dim,
            flags: self.flags,
            kind: self.kind.clone(),
            bool_mask: self.bool_mask,
            struct_type: self.struct_type,
            inner: self.inner,
        }
    }
}

/// Header and parameter list of a `UFunction`, as seen by a hook invocation.
#[derive(Debug, Clone)]
pub struct FunctionLayout {
    pub parms_size: usize,
    pub return_offset: u16,
    pub params: Vec<ParamLayout>,
}

impl FunctionLayout {
    /// Index of the return-value parameter, if the walk found one.
    pub fn return_index(&self) -> Option<usize> {
        self.params
            .iter()
            .position(|param| param.is_return())
            .or_else(|| {
                if self.return_offset == NO_RETURN_VALUE {
                    None
                } else {
                    self.params
                        .iter()
                        .position(|param| param.offset == self.return_offset as usize)
                }
            })
    }
}

/// Walk `function` once and describe every parameter for hook callbacks.
pub fn function_layout(
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    function: usize,
) -> Result<FunctionLayout, CallError> {
    let header = function_header(memory, layouts, function)?;
    let kinds = KindTable::new(ops);
    let params = function_params(memory, layouts, ops, &kinds, function, header)?;
    Ok(FunctionLayout {
        parms_size: header.parms_size,
        return_offset: header.return_offset,
        params: params
            .iter()
            .map(|param| param.layout(memory, layouts, ops))
            .collect(),
    })
}

/// Read one parameter out of a raw engine parameter block.
///
/// Out/return `FString` buffers referenced by the block are **not** released
/// here; hook callbacks are observers first and must never free engine memory
/// they did not allocate.
pub fn read_param_from_slice(
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    param: &ParamLayout,
    block: &[u8],
) -> Option<Value> {
    if block.len() < param.offset.saturating_add(param.size()) {
        return None;
    }
    let buffer = ParamBuffer::from_slice(block);
    let param = param.as_param();
    let kinds = KindTable::new(ops);
    read_param(&buffer, memory, ops, layouts, &kinds, &param, &[], 0)
        .ok()
        .map(|(value, _)| value)
}

/// Write one parameter into a raw engine parameter block.
///
/// `FString` input buffers are allocated through the engine allocator and
/// intentionally leaked (see the module ownership notes); `FText` values are
/// moved with the single reference the engine expects.
pub fn write_param_into_slice(
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    param: &ParamLayout,
    block: &mut [u8],
    value: &Value,
) -> Result<(), CallError> {
    if block.len() < param.offset.saturating_add(param.size()) {
        return Err(CallError::new(
            "pack",
            format!(
                "parameter at {:#x}..{:#x} exceeds the {:#x}-byte parameter block",
                param.offset,
                param.offset.saturating_add(param.size()),
                block.len()
            ),
        ));
    }
    let mut buffer = ParamBuffer::from_slice(block);
    let mut owned = Vec::new();
    write_param(
        &mut buffer,
        memory,
        ops,
        layouts,
        &param.as_param(),
        value,
        &mut owned,
        false,
    )?;
    if buffer.len != block.len() {
        return Err(CallError::new("pack", "parameter buffer length changed"));
    }
    let ptr = block.as_mut_ptr();
    buffer.copy_to(ptr);
    // `owned` FString allocations stay alive: the engine may take ownership of
    // a by-value parameter.
    Ok(())
}

fn as_i128(value: &Value) -> Option<i128> {
    Some(match value {
        Value::Int8(v) => i128::from(*v),
        Value::Int16(v) => i128::from(*v),
        Value::Int32(v) => i128::from(*v),
        Value::Int64(v) => i128::from(*v),
        Value::UInt8(v) => i128::from(*v),
        Value::UInt16(v) => i128::from(*v),
        Value::UInt32(v) => i128::from(*v),
        Value::UInt64(v) => i128::from(*v),
        Value::Byte(v) | Value::Enum(v) => i128::from(*v),
        _ => return None,
    })
}

fn as_f64(value: &Value) -> Option<f64> {
    match value {
        Value::Float(v) => Some(f64::from(*v)),
        Value::Double(v) => Some(*v),
        _ => as_i128(value).map(|v| v as f64),
    }
}

/// Pack one argument into `buffer` at `param`'s offset.
#[allow(clippy::too_many_arguments)]
fn write_param(
    buffer: &mut ParamBuffer,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    layouts: &Layouts,
    param: &Param,
    value: &Value,
    owned: &mut Vec<usize>,
    // Only the `Conv_TextToString` bridge may pass raw FText bytes through
    // without taking ownership: that function borrows its `const FText&`.
    allow_borrowed_text: bool,
) -> Result<(), CallError> {
    let base = param.offset;
    let type_error = || {
        CallError::new(
            "pack",
            format!(
                "argument {:?} does not fit {} (size {})",
                value,
                param.kind,
                param.size()
            ),
        )
    };

    match param.kind {
        PropertyKind::Bool => {
            let Value::Bool(enabled) = value else {
                return Err(type_error());
            };
            let mask = param
                .bool_mask
                .ok_or_else(|| CallError::new("pack", "BoolProperty has no byte mask"))?;
            let byte_offset = base
                .checked_add(mask.byte_offset as usize)
                .ok_or_else(|| CallError::new("pack", "bool byte offset overflows"))?;
            let current = buffer
                .read(byte_offset, 1)
                .and_then(|bytes| bytes.first().copied())
                .unwrap_or(0);
            let byte = if *enabled {
                current | mask.byte_mask
            } else {
                current & !mask.byte_mask
            };
            buffer.write(byte_offset, &[byte])
        }
        PropertyKind::Int8 => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = i8::try_from(v).map_err(|_| type_error())?;
            buffer.write(base, &v.to_le_bytes())
        }
        PropertyKind::Int16 => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = i16::try_from(v).map_err(|_| type_error())?;
            buffer.write_i16(base, v)
        }
        PropertyKind::Int32 => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = i32::try_from(v).map_err(|_| type_error())?;
            buffer.write_i32(base, v)
        }
        PropertyKind::Int64 => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = i64::try_from(v).map_err(|_| type_error())?;
            buffer.write_i64(base, v)
        }
        PropertyKind::UInt16 => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = u16::try_from(v).map_err(|_| type_error())?;
            buffer.write_u16(base, v)
        }
        PropertyKind::UInt32 => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = u32::try_from(v).map_err(|_| type_error())?;
            buffer.write_u32(base, v)
        }
        PropertyKind::UInt64 => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = u64::try_from(v).map_err(|_| type_error())?;
            buffer.write_u64(base, v)
        }
        PropertyKind::Float => {
            let v = as_f64(value).ok_or_else(type_error)?;
            buffer.write_f32(base, v as f32)
        }
        PropertyKind::Double => {
            let v = as_f64(value).ok_or_else(type_error)?;
            buffer.write_f64(base, v)
        }
        PropertyKind::Byte => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = u8::try_from(v).map_err(|_| type_error())?;
            buffer.write(base, &[v])
        }
        PropertyKind::Enum => {
            let v = as_i128(value).ok_or_else(type_error)?;
            let v = u64::try_from(v).map_err(|_| type_error())?;
            match param.element_size {
                1 => buffer.write(base, &[v as u8]),
                2 => buffer.write_u16(base, v as u16),
                4 => buffer.write_u32(base, v as u32),
                8 => buffer.write_u64(base, v),
                _ => Err(type_error()),
            }
        }
        PropertyKind::Name => {
            let Value::Name(name) = value else {
                return Err(type_error());
            };
            let (index, number) = ops.find_name(name).ok_or_else(|| {
                CallError::new("pack", format!("FName constructor failed for {name:?}"))
            })?;
            buffer.write_u32(base, index)?;
            buffer.write_u32(base + 4, number)
        }
        PropertyKind::Str => {
            let Value::Str(text) = value else {
                return Err(type_error());
            };
            let mut wide: Vec<u16> = text.encode_utf16().collect();
            wide.push(0);
            let bytes = utf16_bytes(&wide);
            // The engine allocator sometimes returns null in the live game; an FString that is only read
            // by the callee (the usual `const FString&`) can live in a leaked, 16-byte aligned block of ours.
            let allocated = ops.malloc(bytes.len());
            let data = match allocated {
                Some(data) => data,
                None => leak_aligned_block(&bytes)
                    .ok_or_else(|| CallError::new("pack", "no memory for FString argument"))?,
            };
            if !memory.write_into(data, &bytes) {
                if allocated.is_some() {
                    ops.free_sized_in("call", data, bytes.len());
                } else {
                    ops.free_in("call", data);
                }
                return Err(CallError::new(
                    "pack",
                    format!("cannot write FString data at {data:#x}"),
                ));
            }
            owned.push(data);
            // FString { Data, Num, Max }; Num includes the NUL.
            buffer.write_usize(base, data)?;
            buffer.write_i32(base + 8, wide.len() as i32)?;
            buffer.write_i32(base + 12, wide.len() as i32)
        }
        PropertyKind::Text => {
            let bytes = match value {
                Value::Text(text) => ops
                    .string_to_text(layouts, memory, text)
                    .ok_or_else(|| CallError::new("pack", "Conv_StringToText failed"))?,
                Value::TextRaw(bytes) if allow_borrowed_text => bytes.clone(),
                Value::TextRaw(bytes) => {
                    // Copying an FText without AddRef and then destroying both
                    // copies releases it twice.  Round-trip through the engine
                    // so the slot receives a fresh owned reference.
                    let rendered = ops.text_to_string(layouts, memory, bytes).ok_or_else(|| {
                        CallError::new("pack", "Conv_TextToString failed for FText argument")
                    })?;
                    ops.string_to_text(layouts, memory, &rendered)
                        .ok_or_else(|| CallError::new("pack", "Conv_StringToText failed"))?
                }
                _ => return Err(type_error()),
            };
            if bytes.len() > param.size() {
                return Err(CallError::new(
                    "pack",
                    format!(
                        "FText is {} bytes but its parameter slot is {} bytes",
                        bytes.len(),
                        param.size()
                    ),
                ));
            }
            buffer.write(base, &bytes)
        }
        PropertyKind::Object | PropertyKind::Class | PropertyKind::WeakObject => {
            let address = match value {
                Value::Object { address, .. } => *address,
                Value::UInt64(address) => usize::try_from(*address).unwrap_or(0),
                _ => return Err(type_error()),
            };
            buffer.write_usize(base, address)
        }
        PropertyKind::Struct => match value {
            Value::Vector([x, y, z]) => {
                if param.size() < 24 {
                    return Err(type_error());
                }
                buffer.write_f64(base, *x)?;
                buffer.write_f64(base + 8, *y)?;
                buffer.write_f64(base + 16, *z)
            }
            Value::Raw(bytes) => {
                if bytes.len() > param.size() {
                    return Err(type_error());
                }
                buffer.write(base, bytes)
            }
            _ => Err(type_error()),
        },
        PropertyKind::SoftObject => {
            let path = match value {
                Value::Str(path) | Value::SoftObject(path) => path,
                _ => return Err(type_error()),
            };
            write_soft_object_path(buffer, ops, param, path)
        }
        PropertyKind::Array => {
            let Value::Array { len, elements } = value else {
                return Err(type_error());
            };
            if *len == 0 || elements.is_empty() {
                buffer.write_usize(base, 0)?;
                buffer.write_u32(base + 8, 0)?;
                buffer.write_u32(base + 12, 0)?;
                return Ok(());
            }
            let count = elements.len() as u32;
            let mut addresses = Vec::with_capacity(elements.len());
            for element in elements {
                match element {
                    Value::Object { address, .. } => addresses.push(*address as u64),
                    Value::UInt64(address) => addresses.push(*address),
                    _ => {
                        return Err(CallError::new(
                            "pack",
                            "only object arrays are supported as call arguments",
                        ))
                    }
                }
            }
            let bytes_len = addresses.len() * 8;
            let data = ops
                .malloc(bytes_len)
                .ok_or_else(|| CallError::new("pack", "no memory for TArray argument"))?;
            let mut bytes = Vec::with_capacity(bytes_len);
            for address in addresses {
                bytes.extend_from_slice(&address.to_le_bytes());
            }
            if !memory.write_into(data, &bytes) {
                ops.free_sized_in("call", data, bytes_len);
                return Err(CallError::new(
                    "pack",
                    format!("cannot write TArray data at {data:#x}"),
                ));
            }
            owned.push(data);
            buffer.write_usize(base, data)?;
            buffer.write_u32(base + 8, count)?;
            buffer.write_u32(base + 12, count)?;
            Ok(())
        }
        PropertyKind::Map
        | PropertyKind::Set
        | PropertyKind::Delegate
        | PropertyKind::MulticastDelegate
        | PropertyKind::SparseDelegate
        | PropertyKind::Other(_) => Err(CallError::new(
            "pack",
            format!("{} parameters are not supported in M3", param.kind),
        )),
    }
}

/// `TSoftObjectPtr` / `TSoftClassPtr` / `FSoftObjectPath` on x64 is 40 bytes:
///
/// ```text
/// +0x00 FWeakObjectPtr { int32 ObjectIndex, int32 ObjectSerialNumber }
/// +0x08 FSoftObjectPath {
///          FTopLevelAssetPath { FName PackageName, FName AssetName }
///          FString SubPathString { TCHAR* Data, int32 Num, int32 Max }
///       }
/// ```
///
/// The weak pointer starts null (the asset is not loaded yet).  Only the two
/// `FName`s are written; `SubPathString` stays empty.  A `:SubPath` suffix is
/// accepted but intentionally ignored, matching the asset-loading milestone.
fn write_soft_object_path(
    buffer: &mut ParamBuffer,
    ops: &dyn EngineOps,
    param: &Param,
    path: &str,
) -> Result<(), CallError> {
    if param.element_size != 40 {
        return Err(CallError::new(
            "pack",
            format!(
                "{} parameter has ElementSize {} but a 40-byte soft path is required",
                param.kind, param.element_size
            ),
        ));
    }
    if path.trim().is_empty() {
        return buffer.write(param.offset, &[0u8; crate::soft::SOFT_OBJECT_SIZE]);
    }
    let (package, asset) = parse_soft_object_path(path)?;
    let (package_index, package_number) = ops.find_name(&package).ok_or_else(|| {
        CallError::new("pack", format!("FName constructor failed for {package:?}"))
    })?;
    let (asset_index, asset_number) = ops
        .find_name(&asset)
        .ok_or_else(|| CallError::new("pack", format!("FName constructor failed for {asset:?}")))?;
    // Clear the weak-pointer cache and the sub-path FString before storing the
    // two names.  The previous sub-path buffer (if any) is engine-owned and is
    // intentionally not freed, matching the property writer.
    buffer.write(param.offset, &[0u8; crate::soft::SOFT_OBJECT_SIZE])?;
    buffer.write_u32(param.offset + 8, package_index)?;
    buffer.write_u32(param.offset + 12, package_number)?;
    buffer.write_u32(param.offset + 16, asset_index)?;
    buffer.write_u32(param.offset + 20, asset_number)
}

/// Split `/Game/Dir/Asset[.Asset][:Sub]` into `(PackageName, AssetName)`.
///
/// Dot-less paths default the asset name to the last `/` segment.  The package
/// name keeps its full `/Game/...` spelling because that is what
/// `FTopLevelAssetPath::PackageName` stores.
fn parse_soft_object_path(path: &str) -> Result<(String, String), CallError> {
    crate::soft::parse(path)
        .map(|(package, asset, _sub_path)| (package, asset))
        .map_err(|message| CallError::new("pack", message))
}

fn utf16_bytes(wide: &[u16]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(wide.len() * 2);
    for unit in wide {
        bytes.extend_from_slice(&unit.to_le_bytes());
    }
    bytes
}

/// Decode the `{TCHAR* Data, int32 Num, int32 Max}` payload of an `FString`
/// whose fields were already read from either process memory or the local
/// parameter block.
///
/// Validation is deliberately strict: a misidentified property (for example a
/// struct or `FText` decoded as `FString`) must produce an error instead of
/// dereferencing text bytes as a pointer.  `Data == 0` is the empty string;
/// otherwise `Max` must be sane, `Num` must fit inside `[0, Max]`, and the
/// whole character range must be readable.
fn decode_fstring(
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    data: usize,
    num: i32,
    max: i32,
    owned_inputs: &[usize],
) -> Result<(String, Option<usize>), CallError> {
    let bad = |detail: &str| {
        CallError::new(
            "return",
            format!("invalid FString (Data={data:#x}, Num={num}, Max={max}): {detail}"),
        )
    };
    if data == 0 {
        return if num <= 0 && max <= 0 {
            Ok((String::new(), None))
        } else {
            Err(bad("null Data with non-zero Num/Max"))
        };
    }
    if num < 0 || max < 0 {
        return Err(bad("negative Num/Max"));
    }
    let num = num as usize;
    let max = max as usize;
    if max >= MAX_STRING_CHARS {
        return Err(bad("implausible Max (must be < 1<<24)"));
    }
    if num > max {
        return Err(bad("Num is greater than Max"));
    }
    if num == 0 {
        // No characters to read; do not release an unvalidated pointer.
        return Ok((String::new(), None));
    }
    let units = num - 1;
    let byte_len = units.checked_mul(2).ok_or_else(|| bad("size overflow"))?;
    if byte_len > 0 && !ops.is_readable(data, byte_len) {
        return Err(bad("Data is not in a readable region"));
    }
    let mut bytes = vec![0u8; byte_len];
    if !memory.read_into(data, &mut bytes) {
        return Err(bad("Data is unreadable"));
    }
    let mut wide = Vec::with_capacity(units);
    for pair in bytes.as_chunks::<2>().0 {
        wide.push(u16::from_le_bytes([pair[0], pair[1]]));
    }
    if let Some(end) = wide.iter().position(|unit| *unit == 0) {
        wide.truncate(end);
    }
    let release = (!owned_inputs.contains(&data)).then_some(data);
    Ok((String::from_utf16_lossy(&wide), release))
}

/// Decode an `FString` stored inside the local parameter block.
///
/// A function's `ParmsSize` block stores an `FString` by value: the struct's
/// `Data` pointer points into process memory while `Num`/`Max` live in the
/// block.  Reading the pointer from process memory (as property reads do)
/// would be wrong here.
fn read_fstring_from_buffer(
    buffer: &ParamBuffer,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    offset: usize,
    owned_inputs: &[usize],
) -> Result<(String, Option<usize>), CallError> {
    let missing = || {
        CallError::new(
            "return",
            "FString fields are missing from the parameter block",
        )
    };
    let data = buffer.read(offset, 8).ok_or_else(missing)?;
    let data = usize::try_from(u64::from_le_bytes(data.try_into().map_err(|_| missing())?))
        .map_err(|_| missing())?;
    let num = buffer
        .read(offset.checked_add(8).ok_or_else(missing)?, 4)
        .ok_or_else(missing)?;
    let num = i32::from_le_bytes(num.try_into().map_err(|_| missing())?);
    let max = buffer
        .read(offset.checked_add(12).ok_or_else(missing)?, 4)
        .ok_or_else(missing)?;
    let max = i32::from_le_bytes(max.try_into().map_err(|_| missing())?);
    decode_fstring(memory, ops, data, num, max, owned_inputs)
}

/// Read one parameter value out of the completed parameter block.
///
/// Decoding is driven by the declared `FProperty` kind and never dereferences
/// an address that is not part of that type's layout.  Composite kinds this
/// milestone does not interpret are returned as [`Value::Raw`] bytes.
#[allow(clippy::too_many_arguments)]
fn read_param(
    buffer: &ParamBuffer,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    layouts: &Layouts,
    kinds: &KindTable,
    param: &Param,
    owned_inputs: &[usize],
    depth: usize,
) -> Result<(Value, Option<usize>), CallError> {
    let base = param.offset;
    let bytes = buffer.read(base, param.size()).ok_or_else(|| {
        CallError::new(
            "return",
            format!(
                "{} parameter at {:#x}..{:#x} is outside the parameter block",
                param.kind,
                base,
                base.saturating_add(param.size())
            ),
        )
    })?;
    let u8_at = |offset: usize| bytes.get(offset).copied();
    let u16_at = |offset: usize| {
        bytes
            .get(offset..offset + 2)
            .map(|b| u16::from_le_bytes([b[0], b[1]]))
    };
    let u32_at = |offset: usize| {
        bytes
            .get(offset..offset + 4)
            .map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    };
    let u64_at = |offset: usize| {
        bytes
            .get(offset..offset + 8)
            .map(|b| u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]))
    };

    let missing = |what: &str| {
        CallError::new(
            "return",
            format!("{} is truncated in the parameter block", what),
        )
    };

    Ok(match param.kind {
        PropertyKind::Bool => {
            let mask = param
                .bool_mask
                .ok_or_else(|| CallError::new("return", "BoolProperty has no byte mask"))?;
            let byte = u8_at(mask.byte_offset as usize).unwrap_or(0);
            (Value::Bool(byte & mask.byte_mask != 0), None)
        }
        PropertyKind::Int8 => (
            Value::Int8(u8_at(0).ok_or_else(|| missing("Int8"))? as i8),
            None,
        ),
        PropertyKind::Int16 => (
            Value::Int16(u16_at(0).ok_or_else(|| missing("Int16"))? as i16),
            None,
        ),
        PropertyKind::Int32 => (
            Value::Int32(u32_at(0).ok_or_else(|| missing("Int32"))? as i32),
            None,
        ),
        PropertyKind::Int64 => (
            Value::Int64(u64_at(0).ok_or_else(|| missing("Int64"))? as i64),
            None,
        ),
        PropertyKind::UInt16 => (
            Value::UInt16(u16_at(0).ok_or_else(|| missing("UInt16"))?),
            None,
        ),
        PropertyKind::UInt32 => (
            Value::UInt32(u32_at(0).ok_or_else(|| missing("UInt32"))?),
            None,
        ),
        PropertyKind::UInt64 => (
            Value::UInt64(u64_at(0).ok_or_else(|| missing("UInt64"))?),
            None,
        ),
        PropertyKind::Float => (
            Value::Float(f32::from_bits(u32_at(0).ok_or_else(|| missing("Float"))?)),
            None,
        ),
        PropertyKind::Double => (
            Value::Double(f64::from_bits(u64_at(0).ok_or_else(|| missing("Double"))?)),
            None,
        ),
        PropertyKind::Byte => {
            let value = match param.element_size {
                2 => u16_at(0).ok_or_else(|| missing("Byte"))? as u8,
                4 => u32_at(0).ok_or_else(|| missing("Byte"))? as u8,
                8 => u64_at(0).ok_or_else(|| missing("Byte"))? as u8,
                _ => u8_at(0).ok_or_else(|| missing("Byte"))?,
            };
            (Value::Byte(value), None)
        }
        PropertyKind::Enum => {
            let value = match param.element_size {
                2 => u16_at(0).ok_or_else(|| missing("Enum"))? as u8,
                4 => u32_at(0).ok_or_else(|| missing("Enum"))? as u8,
                8 => u64_at(0).ok_or_else(|| missing("Enum"))? as u8,
                _ => u8_at(0).ok_or_else(|| missing("Enum"))?,
            };
            (Value::Enum(value), None)
        }
        PropertyKind::Name => {
            let index = u32_at(0).ok_or_else(|| missing("Name"))?;
            let number = u32_at(4).ok_or_else(|| missing("Name"))?;
            match ops.fname_to_string(index, number) {
                Some(name) => (Value::Name(name), None),
                None => (
                    Value::Unsupported {
                        kind: format!("NameProperty({index},{number})"),
                    },
                    None,
                ),
            }
        }
        PropertyKind::Str => {
            let (text, release) =
                read_fstring_from_buffer(buffer, memory, ops, base, owned_inputs)?;
            (Value::Str(text), release)
        }
        // Text values are opaque: keep the full parameter slot (16 bytes in
        // older builds, 24 / 0x18 in UE5).  The bytes are copied verbatim and
        // never freed here; the engine owns the reference.
        PropertyKind::Text => (Value::TextRaw(bytes.to_vec()), None),
        PropertyKind::Object | PropertyKind::Class | PropertyKind::WeakObject => {
            let address = u64_at(0).ok_or_else(|| missing(param.kind.class_name()))?;
            (
                Value::Object {
                    address: usize::try_from(address).unwrap_or(0),
                    class_name: None,
                    name: None,
                },
                None,
            )
        }
        PropertyKind::Struct => {
            if param.size() >= 24 {
                if let (Some(x), Some(y), Some(z)) = (u64_at(0), u64_at(8), u64_at(16)) {
                    let name = struct_name(memory, layouts, ops, param);
                    if name.as_deref().is_none_or(|name| name.contains("Vector")) {
                        return Ok((
                            Value::Vector([
                                f64::from_bits(x),
                                f64::from_bits(y),
                                f64::from_bits(z),
                            ]),
                            None,
                        ));
                    }
                }
            }
            (Value::Raw(bytes.to_vec()), None)
        }
        PropertyKind::SoftObject => {
            if param.size() < crate::soft::SOFT_OBJECT_SIZE {
                return Ok((Value::Raw(bytes.to_vec()), None));
            }
            let package = match (u32_at(8), u32_at(12)) {
                (Some(index), Some(number)) => {
                    ops.fname_to_string(index, number).unwrap_or_default()
                }
                _ => String::new(),
            };
            let asset = match (u32_at(16), u32_at(20)) {
                (Some(index), Some(number)) => {
                    ops.fname_to_string(index, number).unwrap_or_default()
                }
                _ => String::new(),
            };
            let sub_path = base
                .checked_add(24)
                .and_then(|offset| {
                    read_fstring_from_buffer(buffer, memory, ops, offset, owned_inputs).ok()
                })
                .map(|(text, _release)| text)
                .unwrap_or_default();
            (
                Value::SoftObject(crate::soft::format(&package, &asset, &sub_path)),
                None,
            )
        }
        PropertyKind::Array => {
            let data = u64_at(0).ok_or_else(|| missing("TArray Data"))?;
            let len = u32_at(8).ok_or_else(|| missing("TArray Num"))?;
            if data == 0 || len == 0 {
                (
                    Value::Array {
                        len: 0,
                        elements: Vec::new(),
                    },
                    None,
                )
            } else if param.inner == 0 || depth >= MAX_VALUE_DEPTH {
                // Without the element FProperty the array payload cannot be
                // decoded safely; keep the header bytes instead of guessing.
                (Value::Raw(bytes.to_vec()), None)
            } else {
                let inner = match read_property_meta(memory, layouts, kinds, param.inner) {
                    Ok(inner) => inner,
                    Err(_) => return Ok((Value::Raw(bytes.to_vec()), None)),
                };
                if inner.element_size == 0
                    || matches!(
                        inner.kind,
                        PropertyKind::Array | PropertyKind::Map | PropertyKind::Set
                    )
                {
                    return Ok((Value::Raw(bytes.to_vec()), None));
                }
                let count = (len as usize).min(MAX_ARRAY_ELEMENTS);
                let mut elements = Vec::with_capacity(count);
                for index in 0..count {
                    let Some(address) = usize::try_from(data).ok().and_then(|data| {
                        data.checked_add(index.saturating_mul(inner.element_size))
                    }) else {
                        return Err(CallError::new("return", "array element address overflows"));
                    };
                    if !ops.is_readable(address, inner.element_size) {
                        return Err(CallError::new(
                            "return",
                            format!(
                                "array element {index} at {address:#x} is unreadable (element size {:#x})",
                                inner.element_size
                            ),
                        ));
                    }
                    let mut element_bytes = vec![0u8; inner.element_size];
                    if !memory.read_into(address, &mut element_bytes) {
                        return Err(CallError::new(
                            "return",
                            format!("array element {index} at {address:#x} is unreadable"),
                        ));
                    }
                    let element_buffer = ParamBuffer::from_slice(&element_bytes);
                    let mut element = inner.clone();
                    element.offset = 0;
                    element.array_dim = 1;
                    let (value, _) = read_param(
                        &element_buffer,
                        memory,
                        ops,
                        layouts,
                        kinds,
                        &element,
                        owned_inputs,
                        depth + 1,
                    )?;
                    elements.push(value);
                }
                (Value::Array { len, elements }, None)
            }
        }
        // Map/Set and any property class this milestone does not interpret:
        // return the raw parameter bytes and never dereference them.
        PropertyKind::Map
        | PropertyKind::Set
        | PropertyKind::Delegate
        | PropertyKind::MulticastDelegate
        | PropertyKind::SparseDelegate
        | PropertyKind::Other(_) => (Value::Raw(bytes.to_vec()), None),
    })
}

fn struct_name(
    memory: &dyn Memory,
    layouts: &Layouts,
    ops: &dyn EngineOps,
    param: &Param,
) -> Option<String> {
    if param.struct_type == 0 {
        return None;
    }
    let name_addr = param
        .struct_type
        .checked_add(layouts.uobject.name as usize)?;
    let index = read_u32(memory, name_addr)?;
    let number = read_u32(memory, name_addr.checked_add(4)?)?;
    ops.fname_to_string(index, number)
}

/// The parameter that receives the function's return value.
///
/// `CPF_ReturnParm` is authoritative when present; `ReturnValueOffset` is the
/// fallback for builds that only mark the slot through the header.
fn return_param(params: &[Param], header: FunctionHeader) -> Option<&Param> {
    params.iter().find(|param| param.is_return()).or_else(|| {
        if header.return_offset == NO_RETURN_VALUE {
            None
        } else {
            params
                .iter()
                .find(|param| param.offset == header.return_offset as usize)
        }
    })
}

fn is_return_param(param: &Param, params: &[Param], header: FunctionHeader) -> bool {
    return_param(params, header).is_some_and(|returned| core::ptr::eq(returned, param))
}

/// Fixed-capacity formatter for the crash breadcrumb (no heap allocation).
struct DetailBuf<const N: usize> {
    bytes: [u8; N],
    len: usize,
}

impl<const N: usize> DetailBuf<N> {
    fn new() -> Self {
        Self {
            bytes: [0u8; N],
            len: 0,
        }
    }

    fn as_str(&self) -> &str {
        // SAFETY: the only writer is `fmt::Write::write_str`, which copies
        // valid UTF-8 from `&str`.
        unsafe { core::str::from_utf8_unchecked(&self.bytes[..self.len]) }
    }
}

impl<const N: usize> fmt::Write for DetailBuf<N> {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        let room = self.bytes.len().saturating_sub(self.len);
        let mut count = text.len().min(room);
        while !text.is_char_boundary(count) {
            count -= 1;
        }
        self.bytes[self.len..self.len + count].copy_from_slice(&text.as_bytes()[..count]);
        self.len += count;
        Ok(())
    }
}

fn detail_fname(
    memory: &dyn Memory,
    layouts: &Layouts,
    ops: &dyn EngineOps,
    object: usize,
) -> Option<String> {
    let addr = object.checked_add(layouts.uobject.name as usize)?;
    let index = read_u32(memory, addr)?;
    let number = read_u32(memory, addr.checked_add(4)?)?;
    ops.fname_to_string(index, number)
}

fn detail_class_name(
    memory: &dyn Memory,
    layouts: &Layouts,
    ops: &dyn EngineOps,
    object: usize,
) -> Option<String> {
    let class = object
        .checked_add(layouts.uobject.class as usize)
        .and_then(|addr| read_ptr(memory, addr))
        .filter(|class| *class != 0)?;
    detail_fname(memory, layouts, ops, class)
}

/// Describe one call for the crash log: owner class, function, every parameter
/// kind and the authoritative return property.
fn describe_call<const N: usize>(
    memory: &dyn Memory,
    layouts: &Layouts,
    ops: &dyn EngineOps,
    object: usize,
    function: usize,
    params: &[Param],
    header: FunctionHeader,
) -> DetailBuf<N> {
    let mut out = DetailBuf::<N>::new();
    let owner =
        detail_class_name(memory, layouts, ops, object).unwrap_or_else(|| format!("{object:#x}"));
    let name =
        detail_fname(memory, layouts, ops, function).unwrap_or_else(|| format!("{function:#x}"));
    let _ = write!(
        out,
        "{owner}:{name} parms=0x{:x} params=[",
        header.parms_size
    );
    for (index, param) in params
        .iter()
        .filter(|param| param.is_parm() && !is_return_param(param, params, header))
        .enumerate()
    {
        if index > 0 {
            let _ = out.write_str(", ");
        }
        let _ = write!(
            out,
            "{}@0x{:x}:0x{:x}",
            param.kind.class_name(),
            param.offset,
            param.size()
        );
    }
    let _ = out.write_str("]");
    match return_param(params, header) {
        Some(param) => {
            let _ = write!(
                out,
                " return={}@0x{:x}:0x{:x} flags=0x{:x}",
                param.kind.class_name(),
                param.offset,
                param.size(),
                param.flags
            );
        }
        None => {
            let _ = out.write_str(" return=none");
        }
    }
    out
}

/// Call `UFunction` `function` on `object`.
///
/// `args` are the non-return `CPF_Parm` values in declaration order.  An
/// out-only parameter that is not given an argument is left zeroed.
#[derive(Clone, Copy, Default)]
struct CallOptions<'a> {
    allow_borrowed_text: bool,
    precomputed_layout: Option<&'a FunctionLayout>,
}

pub fn call_function(
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    object: usize,
    function: usize,
    args: &[Value],
) -> Result<Values, CallError> {
    call_function_mode(
        layouts,
        memory,
        ops,
        object,
        function,
        args,
        CallOptions::default(),
    )
}

/// Call `UFunction` `function` on `object` using a pre-walked [`FunctionLayout`]
/// when its `parms_size` matches the live header.
pub fn call_function_with_layout(
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    object: usize,
    function: usize,
    layout: &FunctionLayout,
    args: &[Value],
) -> Result<Values, CallError> {
    call_function_mode(
        layouts,
        memory,
        ops,
        object,
        function,
        args,
        CallOptions {
            allow_borrowed_text: false,
            precomputed_layout: Some(layout),
        },
    )
}

fn call_function_mode(
    layouts: &Layouts,
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    object: usize,
    function: usize,
    args: &[Value],
    options: CallOptions<'_>,
) -> Result<Values, CallError> {
    let allow_borrowed_text = options.allow_borrowed_text;
    let precomputed_layout = options.precomputed_layout;
    let mut initial = DetailBuf::<768>::new();
    let _ = write!(initial, "object={object:#x} function={function:#x}");
    let _diagnostic = CallDiagnosticGuard {
        ops,
        previous: Some(ops.enter_call(initial.as_str())),
    };
    ops.call_step(CallStep::PackParams);
    if object == 0 {
        return Err(CallError::new("call", "object is null"));
    }
    if function == 0 {
        return Err(CallError::new("call", "UFunction is null"));
    }
    // `ProcessEvent` dereferences both pointers before it does any bounds
    // checking.  A stale object/function would therefore fault inside the
    // engine with registers that look unrelated to the caller, so reject an
    // unreadable pointer here with a named stage instead.
    if read_array::<8>(memory, object).is_none() {
        return Err(CallError::new(
            "call",
            format!("object {object:#x} is unreadable"),
        ));
    }
    if read_array::<8>(memory, function).is_none() {
        return Err(CallError::new(
            "call",
            format!("UFunction {function:#x} is unreadable"),
        ));
    }
    let header = function_header(memory, layouts, function)?;
    let parms_size = header.parms_size;

    // The live implementation can additionally check the native `Func` thunk
    // and module mappings; synthetic test worlds use the default no-op.
    ops.validate_process_event(object, function)
        .map_err(|message| CallError::new("call", message))?;

    let (mut kinds, params): (Option<KindTable>, Vec<Param>) = match precomputed_layout {
        Some(layout) if layout.parms_size == header.parms_size => {
            (None, layout.params.iter().map(ParamLayout::as_param).collect())
        }
        _ => {
            let kinds = KindTable::new(ops);
            let params = function_params(memory, layouts, ops, &kinds, function, header)?;
            (Some(kinds), params)
        }
    };
    for param in params.iter().filter(|param| param.is_parm()) {
        let end = param
            .offset
            .checked_add(param.size())
            .ok_or_else(|| CallError::new("call", "parameter offset overflows"))?;
        if end > parms_size {
            return Err(CallError::new(
                "call",
                format!(
                    "parameter at {:#x}..{end:#x} exceeds ParmsSize {parms_size:#x}",
                    param.offset
                ),
            ));
        }
    }
    // Store the breadcrumb before any engine call.  The buffer is fixed-size,
    // so a crash handler can read it without allocating.
    let detail = describe_call::<768>(memory, layouts, ops, object, function, &params, header);
    ops.call_detail(detail.as_str());
    ops.call_step(CallStep::PackParams);

    // Reserve the largest extent any description of the signature implies:
    // `ParmsSize`, the function's `PropertiesSize` and the highest property end.
    let properties_size = function
        .checked_add(layouts.ustruct.properties_size as usize)
        .and_then(|addr| read_array::<4>(memory, addr))
        .map(|bytes| i32::from_le_bytes(bytes).max(0) as usize)
        .filter(|size| *size <= MAX_PARMS_SIZE)
        .unwrap_or(0);
    let highest = params
        .iter()
        .filter_map(|param| param.offset.checked_add(param.size()))
        .max()
        .unwrap_or(0);
    let reserve = parms_size.max(properties_size).max(highest).min(MAX_PARMS_SIZE);
    let mut buffer = ParamBuffer::guarded(parms_size, reserve);
    let owner_hint = detail.as_str().split(" parms=").next().unwrap_or("call").to_string();

    let mut owned_inputs: Vec<usize> = Vec::new();
    let mut argument_index = 0usize;
    // `CPF_ReturnParm` wins; `ReturnValueOffset` is the fallback for builds
    // that omit the flag.  Either way the return slot is never an argument.
    for param in params
        .iter()
        .filter(|param| param.is_parm() && !is_return_param(param, &params, header))
    {
        match args.get(argument_index) {
            Some(value) => {
                write_param(
                    &mut buffer,
                    memory,
                    ops,
                    layouts,
                    param,
                    value,
                    &mut owned_inputs,
                    allow_borrowed_text,
                )?;
                argument_index += 1;
            }
            None if param.is_out() => {}
            None => {
                return Err(CallError::new(
                    "pack",
                    format!(
                        "missing argument #{} for parameter at offset {:#x} ({}); {} argument(s) supplied",
                        argument_index,
                        param.offset,
                        param.kind,
                        args.len()
                    ),
                ));
            }
        }
    }
    if let Some(extra) = args.get(argument_index) {
        return Err(CallError::new(
            "pack",
            format!("too many arguments: {extra:?} has no parameter"),
        ));
    }

    // SAFETY: `object`/`function` are live engine addresses supplied by the
    // caller (validated above and by reflection); `buffer` is a zeroed,
    // 16-byte-aligned block of at least `ParmsSize` bytes.  The loader only
    // calls this from the game thread's tick detour.
    // Native exec thunks assign the return/out values (`*(FText*)Result = ...`),
    // and that assignment releases whatever the slot held.  Every return/out
    // slot (and all padding) must therefore be exactly zero here, whatever the
    // argument packing did.
    for param in params
        .iter()
        .filter(|param| param.is_parm() && (param.is_out() || is_return_param(param, &params, header)))
    {
        if param.is_out() && !is_return_param(param, &params, header) && argument_was_supplied(param, &params, header, args.len()) {
            continue; // an out parameter that carries a caller-supplied value
        }
        if buffer
            .read(param.offset, param.size())
            .is_some_and(|slot| slot.iter().any(|byte| *byte != 0))
        {
            ops.call_error(&format!(
                "ERROR: return/out slot at {:#x} was not zero before the call; clearing it",
                param.offset
            ));
            let _ = buffer.zero(param.offset, param.size());
        }
    }
    ops.call_step(CallStep::ProcessEvent);
    // Black-box recorder: `begin` before the engine runs, `end` after it
    // returned.  A crash report shows the last call that has no `end`.
    let ring_name = owner_hint.as_str();
    crate::callring::record(Phase::Begin, ring_name, object, function, parms_size);
    ops.process_event(object, function, buffer.as_mut_ptr());
    crate::callring::record(Phase::End, ring_name, object, function, parms_size);
    // Snapshot exactly what the engine left behind before any temporary
    // FString input buffer is released.  This is the diagnostic the live M3
    // log prints for a missing/unrecognised return value.
    if !buffer.guard_intact() {
        ops.call_error(&format!(
            "ERROR: {owner_hint} wrote past its parameter block (ParmsSize {parms_size:#x}, reserved {:#x}); canary smashed",
            buffer.reserved
        ));
    }
    let parms = buffer.bytes().to_vec();
    ops.call_step(CallStep::ReadReturn);
    // By-value FText/FString inputs were consumed (and destroyed) by the
    // engine's own ProcessEvent.  Forget our copy of the slot so nothing on
    // our side can ever treat it as a live owner; no destructor runs here.
    for param in params.iter().filter(|param| {
        param.is_parm()
            && !param.is_out()
            && !is_return_param(param, &params, header)
            && matches!(param.kind, PropertyKind::Text | PropertyKind::Str)
    }) {
        let _ = buffer.zero(param.offset, param.size());
    }

    let mut return_value = None;
    let mut out_params = Vec::new();
    let mut released: Vec<usize> = Vec::new();
    for param in params.iter().filter(|param| param.is_parm()) {
        let is_return = is_return_param(param, &params, header);
        if !is_return && !param.is_out() {
            continue;
        }
        // A returned/out `FText` is moved out of the engine block: the bytes
        // become the single owner and the source slot is zeroed.  Copying it
        // without clearing the source would leave two owners for one
        // `TSharedRef` and a later destructor would call through freed data.
        let (value, release) = if param.kind == PropertyKind::Text {
            (
                Value::TextRaw(take_text_bytes(&mut buffer, param.offset, param.size())?),
                None,
            )
        } else {
            let kinds = kinds.get_or_insert_with(|| KindTable::new(ops));
            read_param(
                &buffer,
                memory,
                ops,
                layouts,
                kinds,
                param,
                &owned_inputs,
                0,
            )?
        };
        if let Some(ptr) = release {
            if !released.contains(&ptr) && !owned_inputs.contains(&ptr) {
                released.push(ptr);
            }
        }
        if is_return {
            return_value = Some(value);
        } else {
            out_params.push(value);
        }
    }

    // Out/return FStrings are fresh engine allocations that the caller owns;
    // copy them out and give the buffer back to the engine allocator.
    //
    // TODO(ownership): `owned_inputs` is intentionally *not* freed.  A
    // UFUNCTION may take ownership of a by-value FString (or reallocate/free
    // it internally), so freeing it here is a double free on MallocBinned3.
    // These may accumulate until the packer can ask the engine which
    // parameters were moved.  `owned_inputs` is still used to avoid releasing
    // an out FString that aliases an input buffer.
    for ptr in &released {
        if !owned_inputs.contains(ptr) {
            ops.free_in("call", *ptr);
        }
    }

    Ok(Values {
        return_value,
        out_params,
        parms,
    })
}

/// `KismetTextLibrary` bridge: converts between Rust strings and `FText` by
/// calling the engine's own static conversion functions on the CDO.
#[derive(Debug, Clone, Copy)]
pub struct TextBridge {
    library: usize,
    string_to_text: usize,
    text_to_string: usize,
}

impl TextBridge {
    pub fn new(library: usize, string_to_text: usize, text_to_string: usize) -> Self {
        Self {
            library,
            string_to_text,
            text_to_string,
        }
    }

    /// `Conv_StringToText`: returns the engine's `FText` value.
    ///
    /// The length comes from the function's return property (`ElementSize`), so
    /// UE5's 24-byte `FText` is copied in full instead of being truncated to
    /// the old 16-byte assumption.  The return slot's reference is leaked on
    /// purpose: the bytes are moved into exactly one parameter slot by the
    /// caller, which leaves the engine the single release it expects.  Never
    /// release this reference from Rust and never copy it into a second slot
    /// that the engine will also destruct.
    pub fn from_string(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        ops: &dyn EngineOps,
        text: &str,
    ) -> Option<Vec<u8>> {
        if self.library == 0 || self.string_to_text == 0 {
            return None;
        }
        // Raw-return call: the engine's FText bytes come back untouched
        // (`Value::TextRaw`), never decoded into a string-backed value.
        let values = match call_function(
            layouts,
            memory,
            ops,
            self.library,
            self.string_to_text,
            &[Value::Str(text.to_string())],
        ) {
            Ok(values) => values,
            Err(err) => {
                ops.call_error(&format!("Conv_StringToText bridge call failed: {err}"));
                return None;
            }
        };
        match values.return_value {
            Some(Value::TextRaw(bytes)) => Some(bytes),
            other => {
                ops.call_error(&format!(
                    "Conv_StringToText returned {other:?} instead of raw FText bytes"
                ));
                None
            }
        }
    }

    /// `Conv_TextToString`: renders an `FText` value.
    ///
    /// The bytes are passed exactly once as a borrowed `const FText&`.  The
    /// conversion does not take ownership, so the caller keeps the reference
    /// leaked and may still move the same bytes into one writer call later.
    pub fn to_string(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        ops: &dyn EngineOps,
        text: &[u8],
    ) -> Option<String> {
        if self.library == 0 || self.text_to_string == 0 {
            return None;
        }
        // `Conv_TextToString` borrows its `const FText&`; this is the one call
        // allowed to pass the raw bytes without transferring ownership.
        let values = call_function_mode(
            layouts,
            memory,
            ops,
            self.library,
            self.text_to_string,
            &[Value::TextRaw(text.to_vec())],
            CallOptions {
                allow_borrowed_text: true,
                precomputed_layout: None,
            },
        )
        .ok()?;
        match values.return_value {
            Some(Value::Str(text)) => Some(text),
            _ => None,
        }
    }
}


/// A leaked, 16-byte aligned copy of `bytes` (zero padded to a multiple of 16).  Used when the engine
/// allocator fails; the block is never freed, so the engine must only read it.
pub fn leak_aligned_block(bytes: &[u8]) -> Option<usize> {
    let words = bytes.len().div_ceil(16).max(1);
    let block: &'static mut [u128] = Box::leak(vec![0u128; words].into_boxed_slice());
    let address = block.as_mut_ptr() as usize;
    if !address.is_multiple_of(16) {
        return None;
    }
    // SAFETY: the block is `words * 16 >= bytes.len()` bytes long and freshly allocated.
    unsafe { core::ptr::copy_nonoverlapping(bytes.as_ptr(), address as *mut u8, bytes.len()) };
    Some(address)
}

/// Convert a raw `FName` identity to the display string the engine uses
/// (`Name`, or `Name_N` for `Number > 0`).
pub fn render_fname(ops: &dyn EngineOps, index: u32, number: u32) -> Option<String> {
    ops.fname_to_string(index, number)
}

/// Convenience: resolve an `FName` and render it.
pub fn fname_string(ops: &dyn EngineOps, name: &str) -> Option<String> {
    let (index, number) = ops.find_name(name)?;
    render_fname(ops, index, number)
}

/// A raw `FName` identity helper for callers that only need the integer pair.
pub fn raw_name(ops: &dyn EngineOps, name: &str) -> Option<FNameValue> {
    ops.find_name(name)
        .map(|(index, number)| FNameValue::new(index, number))
}

/// Out parameters are packed from arguments in declaration order; true when
/// this one received a value.
fn argument_was_supplied(
    target: &Param,
    params: &[Param],
    header: FunctionHeader,
    supplied: usize,
) -> bool {
    for (index, param) in params
        .iter()
        .filter(|param| param.is_parm() && !is_return_param(param, params, header))
        .enumerate()
    {
        if index >= supplied {
            return false;
        }
        if core::ptr::eq(param, target) {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::{parse_soft_object_path, take_text_bytes, DetailBuf, ParamBuffer};
    use std::fmt::Write as _;

    #[test]
    fn breadcrumb_truncates_on_a_utf8_boundary() {
        let mut detail = DetailBuf::<4>::new();
        write!(detail, "abcé").unwrap();
        assert_eq!(detail.as_str(), "abc");
    }

    #[test]
    fn text_return_is_moved_out_and_the_source_slot_is_zeroed() {
        // A mock engine wrote a 16-byte FText into a return slot.
        let mut buffer = ParamBuffer::new(0x20);
        let text = [
            0x11u8, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee,
            0xff, 0x01,
        ];
        buffer.write(0x10, &text).unwrap();

        let moved = take_text_bytes(&mut buffer, 0x10, text.len()).unwrap();
        assert_eq!(moved, text);
        // Move semantics: the source slot must be empty, otherwise the engine
        // (or our own copy) could release the same TSharedRef twice.
        assert_eq!(buffer.read(0x10, text.len()).unwrap(), &[0u8; 16]);
        // The input half of the block is untouched.
        assert_eq!(buffer.read(0, 0x10).unwrap(), &[0u8; 16]);
    }

    #[test]
    fn soft_paths_accept_package_object_and_subpath_forms() {
        assert_eq!(
            parse_soft_object_path("/Game/Dir/Asset.Asset").unwrap(),
            ("/Game/Dir/Asset".to_string(), "Asset".to_string())
        );
        assert_eq!(
            parse_soft_object_path("/Game/Dir/Asset").unwrap(),
            ("/Game/Dir/Asset".to_string(), "Asset".to_string())
        );
        assert_eq!(
            parse_soft_object_path("/Game/Dir/Asset.Asset:Sub").unwrap(),
            ("/Game/Dir/Asset".to_string(), "Asset".to_string())
        );
        assert_eq!(
            parse_soft_object_path("/Game/A.B/C").unwrap(),
            ("/Game/A.B/C".to_string(), "C".to_string())
        );
    }

    #[test]
    fn soft_paths_reject_empty_forms() {
        assert!(parse_soft_object_path("").is_err());
        assert!(parse_soft_object_path("/Game/Dir/").is_err());
        assert!(parse_soft_object_path("/Game/Dir/Asset.").is_err());
    }
}
