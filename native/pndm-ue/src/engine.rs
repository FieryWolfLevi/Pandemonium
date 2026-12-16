//! Live engine access for names (Windows only).
//!
//! `FName::ToString` has the MSVC x64 member-function signature
//! `void FName::ToString(FString* out) const`: `this` in `RCX`, `out` in `RDX`.
//! We pass a zeroed [`FString`] so the engine allocates the buffer, copy the
//! UTF-16 result out, then release it through `GMalloc`'s vtable `Free` slot at
//! byte offset `0x48` (validated at M1 against `FMemory::Free`'s dispatcher).
//!
//! Layout calibration resolves expected names once through the `FName`
//! constructor (`FNAME_Find`) and compares raw indices; it can also render the
//! already-validated names of the sampled Actor functions through
//! [`NameSource`] for its diagnostic table.  `ToString` rejects any
//! `ComparisonIndex` at or above the loader-supplied bound.
//!
//! Every pointer is checked before use and every failure returns `None`.  No
//! game memory is written: only the engine-owned `FString` allocation is
//! touched, and it is freed again immediately.

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use pndm_scan::winmem;
use pndm_scan::Offsets;

use crate::layout::{FNameLayout, FNameValue};
use crate::names::NameSource;

/// `FString` (UE5): `{ TCHAR* Data; int32 Num; int32 Max; }`.
///
/// `Num` includes the terminating NUL.
#[repr(C)]
struct FString {
    data: *mut u16,
    num: i32,
    max: i32,
}

/// Raw `FName` storage: three words cover both the 8-byte and 12-byte shapes.
///
/// The engine constructor may write a `DisplayIndex` before the
/// `ComparisonIndex` (case-preserving builds), so the buffer is always large
/// enough for [`FNameLayout::ThreeFields`] and no call can overrun it.
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct FNameProbe {
    words: [u32; 3],
}

/// `void FName::ToString(FString& Out) const` on MSVC x64.
type ToStringFn = unsafe extern "system" fn(*const FNameProbe, *mut FString);
/// `FName* FName::FName(FName* this, const wchar_t* name, EFindName find)`.
type CtorFn = unsafe extern "system" fn(*mut FNameProbe, *const u16, u32) -> *mut FNameProbe;
/// `void FMalloc::Free(void* Ptr)` on MSVC x64.
type FreeFn = unsafe extern "system" fn(*mut c_void, *mut c_void);

/// `FMemory::Free` dispatches through `[vtable + 0x48]` (see M1 findings).
const GMALLOC_FREE_SLOT: usize = 0x48;

/// `EFindName::FNAME_Find`: look up without adding, yielding `None` when absent.
pub const FNAME_FIND: u32 = 0;
/// `EFindName::FNAME_Add`: look up, or add a new entry when absent.
pub const FNAME_ADD: u32 = 1;

/// Refuse absurd `FString::Num` values before trusting the buffer.
const MAX_STRING_CHARS: i32 = 16 * 1024 * 1024;

/// Engine entry points as first resolved.  Every `EngineNameSource` of one
/// process must carry exactly these addresses; a different value means the
/// struct was overwritten (or freed and reused) and the next indirect call
/// would jump into data, so the call is refused instead.
static PIN_TO_STRING: AtomicUsize = AtomicUsize::new(0);
static PIN_CTOR: AtomicUsize = AtomicUsize::new(0);
static PIN_FREE: AtomicUsize = AtomicUsize::new(0);
static CORRUPTION_LOGGED: AtomicBool = AtomicBool::new(false);

fn pin(slot: &AtomicUsize, value: usize) {
    let _ = slot.compare_exchange(0, value, Ordering::AcqRel, Ordering::Acquire);
}

/// Production [`NameSource`]: calls the game's `FName::ToString`.
#[derive(Clone)]
pub struct EngineNameSource {
    to_string: usize,
    ctor: usize,
    allocator: usize,
    free: usize,
    /// Reject `ComparisonIndex` values at or above this bound in `ToString`.
    index_limit: u32,
    /// Shape of the `FName` this build's constructor writes.
    fname_layout: FNameLayout,
}

impl EngineNameSource {
    /// Resolve `FName_ToString`, `FName_ctor_wchar` and `GMalloc` from the
    /// cached RVAs.
    ///
    /// Call only after validation succeeded (`GMalloc` is non-null by then).
    pub fn new(module_base: usize, offsets: &Offsets) -> Result<Self, String> {
        let to_string_rva = offsets
            .rva("FName_ToString")
            .ok_or_else(|| "cache has no FName_ToString RVA".to_string())?;
        let to_string = module_base
            .checked_add(to_string_rva as usize)
            .ok_or_else(|| "FName_ToString address overflows".to_string())?;
        if winmem::read_u8(to_string).is_none() {
            return Err(format!("FName_ToString at {to_string:#x} is unreadable"));
        }

        let ctor_rva = offsets
            .rva("FName_ctor_wchar")
            .ok_or_else(|| "cache has no FName_ctor_wchar RVA".to_string())?;
        let ctor = module_base
            .checked_add(ctor_rva as usize)
            .ok_or_else(|| "FName_ctor_wchar address overflows".to_string())?;
        if winmem::read_u8(ctor).is_none() {
            return Err(format!("FName_ctor_wchar at {ctor:#x} is unreadable"));
        }

        let gmalloc_rva = offsets
            .rva("GMalloc")
            .ok_or_else(|| "cache has no GMalloc RVA".to_string())?;
        let gmalloc = module_base
            .checked_add(gmalloc_rva as usize)
            .ok_or_else(|| "GMalloc address overflows".to_string())?;
        let allocator = winmem::read_ptr(gmalloc)
            .ok_or_else(|| format!("cannot read GMalloc at {gmalloc:#x}"))?;
        if allocator == 0 {
            return Err(format!("GMalloc at {gmalloc:#x} is still null"));
        }

        let vtable = winmem::read_ptr(allocator)
            .ok_or_else(|| format!("cannot read GMalloc vtable at {allocator:#x}"))?;
        let free = vtable
            .checked_add(GMALLOC_FREE_SLOT)
            .and_then(winmem::read_ptr)
            .ok_or_else(|| format!("cannot read GMalloc Free slot at {vtable:#x}+0x48"))?;
        if free == 0 || winmem::read_u8(free).is_none() {
            return Err(format!("GMalloc Free at {free:#x} is unreadable"));
        }

        pin(&PIN_TO_STRING, to_string);
        pin(&PIN_CTOR, ctor);
        pin(&PIN_FREE, free);
        Ok(Self {
            to_string,
            ctor,
            allocator,
            free,
            index_limit: u32::MAX,
            fname_layout: FNameLayout::default(),
        })
    }

    /// True while the engine entry points still equal the pinned originals.
    ///
    /// On a mismatch this logs one `ERROR` line with the struct's address and
    /// raw bytes (they show what overwrote it) and returns `false`.
    fn entry_points_intact(&self) -> bool {
        let ok = self.to_string == PIN_TO_STRING.load(Ordering::Acquire)
            && self.ctor == PIN_CTOR.load(Ordering::Acquire)
            && self.free == PIN_FREE.load(Ordering::Acquire);
        if !ok && !CORRUPTION_LOGGED.swap(true, Ordering::AcqRel) {
            let address = self as *const Self as usize;
            let mut dump = String::new();
            // SAFETY: `self` is a live reference, so its own bytes are readable.
            let bytes = unsafe {
                core::slice::from_raw_parts(address as *const u8, core::mem::size_of::<Self>())
            };
            for byte in bytes {
                dump.push_str(&format!("{byte:02x} "));
            }
            crate::callring::report_error(&format!(
                "[PandemoniumLoader] ERROR: EngineNameSource at {address:#x} is corrupted (to_string={:#x} expected {:#x}, ctor={:#x} expected {:#x}, free={:#x} expected {:#x}); refusing the engine call. bytes: {dump}",
                self.to_string,
                PIN_TO_STRING.load(Ordering::Acquire),
                self.ctor,
                PIN_CTOR.load(Ordering::Acquire),
                self.free,
                PIN_FREE.load(Ordering::Acquire),
            ));
        }
        ok
    }

    /// The `FMalloc*` used to free `FString` buffers.
    pub fn allocator(&self) -> usize {
        self.allocator
    }

    /// Bound `FName::ToString` to plausible `ComparisonIndex` values.
    ///
    /// The loader passes `max_live_object_name_index * 4 + 65536`; any value at
    /// or above the bound is rejected before the engine call.
    pub fn set_name_index_limit(&mut self, limit: u32) {
        self.index_limit = limit;
    }

    pub fn name_index_limit(&self) -> u32 {
        self.index_limit
    }

    /// The detected shape of the build's `FName`.
    pub fn fname_layout(&self) -> FNameLayout {
        self.fname_layout
    }

    /// Select how constructor output is interpreted by
    /// [`find_raw`](Self::find_raw) and friends.
    ///
    /// `ToString` input keeps the compact 8-byte shape that M1/M2a validated;
    /// only the constructor's output words vary between builds.
    pub fn set_fname_layout(&mut self, layout: FNameLayout) {
        self.fname_layout = layout;
    }

    /// Raw words written by `FName`'s constructor for `name` with `find`.
    ///
    /// The 12-byte buffer is always used, so this is safe to call before the
    /// layout is known.  Never calls `FName::ToString`.
    pub fn probe(&self, name: &str, find: u32) -> [u32; 3] {
        if self.ctor == 0 || !self.entry_points_intact() {
            return [0; 3];
        }
        let wide: Vec<u16> = name.encode_utf16().chain(std::iter::once(0)).collect();
        let mut out = FNameProbe::default();
        // SAFETY: `ctor` was validated at construction; `wide` is a
        // NUL-terminated UTF-16 string that outlives the call, and `out` is a
        // 12-byte writable local large enough for every supported layout.
        let ctor: CtorFn = unsafe { core::mem::transmute(self.ctor) };
        unsafe { ctor(&mut out, wide.as_ptr(), find) };
        out.words
    }

    /// Resolve `name` through the engine's `FName` constructor with
    /// `FNAME_Find` semantics.
    ///
    /// Returns `{ ComparisonIndex: 0, Number: 0 }` (the `None` entry) when the
    /// name is not in the pool.  Never calls `FName::ToString`.
    pub fn find_raw(&self, name: &str) -> FNameValue {
        self.find_raw_with(name, FNAME_FIND)
    }

    /// Like [`find_raw`](Self::find_raw) but with an explicit `EFindName`.
    pub fn find_raw_with(&self, name: &str, find: u32) -> FNameValue {
        let words = self.probe(name, find);
        let (comparison_index, number) = self.fname_layout.key(words);
        FNameValue::new(comparison_index, number)
    }

    /// Like [`find_raw`](Self::find_raw), but `None` for the `None` entry.
    pub fn find(&self, name: &str) -> Option<FNameValue> {
        let value = self.find_raw(name);
        value.is_valid().then_some(value)
    }
}

impl NameSource for EngineNameSource {
    fn index_is_valid(&self, comparison_index: u32) -> bool {
        // Index 0 is the reserved `None` entry and always safe to render.
        comparison_index == 0
            || self.index_limit == 0
            || comparison_index < self.index_limit
    }

    fn base_name(&self, comparison_index: u32) -> Option<String> {
        if self.to_string == 0 || self.allocator == 0 || self.free == 0 {
            return None;
        }
        if !self.entry_points_intact() {
            return None;
        }
        // Never hand an unvalidated index to the engine.
        if self.index_limit != 0 && comparison_index >= self.index_limit {
            return None;
        }

        // Ask for the `Number == 0` rendering; `NameCache` adds `_N`.
        //
        // `ToString` receives the *live* `FName` shape, which M1/M2a proved is
        // the compact 8-byte pair for this build.  The constructor-output
        // layout detected for `find_raw` does not change that ABI.
        let name = FNameProbe {
            words: FNameLayout::TwoFields.words(comparison_index),
        };
        let mut out = FString {
            data: std::ptr::null_mut(),
            num: 0,
            max: 0,
        };

        // SAFETY: both addresses were validated at construction, the local
        // `FNameProbe`/`FString` live across the call, and the signature matches
        // the engine ABI.  `FString` starts zeroed so the engine allocates it.
        let to_string: ToStringFn = unsafe { core::mem::transmute(self.to_string) };
        unsafe { to_string(&name, &mut out) };

        // Copy before freeing; `out` still owns the allocation.
        let text = unsafe { copy_fstring(&out) };

        let data = out.data;
        if !data.is_null() {
            // SAFETY: `data` came from the engine's allocator in the call
            // above; `free` is the validated `[vtable+0x48]` entry.
            let free: FreeFn = unsafe { core::mem::transmute(self.free) };
            unsafe { free(self.allocator as *mut c_void, data as *mut c_void) };
        }
        text
    }

    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        // `None` is a valid `FName` (ComparisonIndex 0, Number 0) even though
        // the constructor reports it as a lookup miss.  Lua reads it back from
        // a real `NameProperty` as the string "None", so accept it explicitly.
        if let Some(reserved) = crate::names::reserved_name_key(name) {
            return Some(reserved);
        }
        // Prefer an existing entry; fall back to adding it when the game has
        // never interned the name yet.  Both paths use the engine constructor
        // validated at M2b and never render anything.
        let value = self.find_raw_with(name, FNAME_FIND);
        let value = if value.is_valid() {
            value
        } else {
            self.find_raw_with(name, FNAME_ADD)
        };
        value
            .is_valid()
            .then_some((value.comparison_index, value.number))
    }
}

/// Copy a just-filled `FString` into a Rust `String`, without touching memory
/// that is not readable.
///
/// # Safety
/// `string` must come from a completed `FName::ToString` call.
unsafe fn copy_fstring(string: &FString) -> Option<String> {
    let data = string.data;
    let num = string.num;
    if data.is_null() {
        return (num <= 0).then(String::new);
    }
    if num < 0 {
        return None;
    }
    if num == 0 {
        return Some(String::new());
    }
    if num > MAX_STRING_CHARS {
        return None;
    }

    // `Num` includes the terminating NUL.
    let units = (num as usize) - 1;
    let bytes = units.checked_mul(2)?;
    if data as usize % core::mem::align_of::<u16>() != 0 {
        return None;
    }
    if !winmem::is_readable(data as usize, bytes) {
        return None;
    }

    let slice = std::slice::from_raw_parts(data, units);
    // Be tolerant of an engine that reports a larger Num: stop at the first NUL.
    let end = slice
        .iter()
        .position(|&unit| unit == 0)
        .unwrap_or(slice.len());
    Some(String::from_utf16_lossy(&slice[..end]))
}
