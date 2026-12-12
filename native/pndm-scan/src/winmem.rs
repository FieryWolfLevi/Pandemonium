//! Guarded reads of live process memory (Windows only).
//!
//! Every access is validated with `VirtualQuery` before anything is
//! dereferenced: the whole range must consist of committed pages whose
//! protection allows reads.  This is the `IsBadReadPtr`-free replacement the
//! loader uses for validating cached offsets against the running module.
//!
//! The helpers never panic: an unreadable address yields `None` (or `false`
//! for [`copy_into`]), so a bad cached RVA can only make validation fail, not
//! crash the game.

use windows_sys::Win32::System::Memory::{
    VirtualQuery, MEMORY_BASIC_INFORMATION, MEM_COMMIT, PAGE_EXECUTE_READ, PAGE_EXECUTE_READWRITE,
    PAGE_EXECUTE_WRITECOPY, PAGE_GUARD, PAGE_NOACCESS, PAGE_READONLY, PAGE_READWRITE,
    PAGE_WRITECOPY,
};

/// Whether a page protection value permits writing.
fn protection_writable(protect: u32) -> bool {
    if protect & PAGE_GUARD != 0 || protect & PAGE_NOACCESS != 0 {
        return false;
    }
    matches!(
        protect & 0xff,
        PAGE_READWRITE | PAGE_WRITECOPY | PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY
    )
}

/// Whether a page protection value permits reading.
///
/// `PAGE_EXECUTE` alone grants no read access, so it is deliberately not
/// accepted.  The low byte holds the base protection; the high bits are
/// modifiers (`PAGE_NOCACHE`, `PAGE_WRITECOMBINE`, ...) which do not affect
/// readability.
fn protection_readable(protect: u32) -> bool {
    if protect & PAGE_GUARD != 0 || protect & PAGE_NOACCESS != 0 {
        return false;
    }
    matches!(
        protect & 0xff,
        PAGE_READONLY
            | PAGE_READWRITE
            | PAGE_WRITECOPY
            | PAGE_EXECUTE_READ
            | PAGE_EXECUTE_READWRITE
            | PAGE_EXECUTE_WRITECOPY
    )
}

/// True when every page touched by `[addr, addr + len)` is committed and
/// readable.
pub fn is_readable(addr: usize, len: usize) -> bool {
    if len == 0 {
        return true;
    }
    let Some(end) = addr.checked_add(len) else {
        return false;
    };
    let mut current = addr;
    while current < end {
        let mut info = MEMORY_BASIC_INFORMATION::default();
        let written = unsafe {
            VirtualQuery(
                current as *const core::ffi::c_void,
                &mut info,
                core::mem::size_of::<MEMORY_BASIC_INFORMATION>(),
            )
        };
        if written == 0 {
            return false;
        }
        if info.State != MEM_COMMIT || !protection_readable(info.Protect) {
            return false;
        }
        let Some(region_end) = (info.BaseAddress as usize).checked_add(info.RegionSize) else {
            return false;
        };
        if region_end <= current {
            return false;
        }
        current = region_end.min(end);
    }
    true
}

/// Copy `dst.len()` bytes from `src` into `dst`, but only after confirming the
/// whole source range is readable.  Returns `false` without touching `dst` if
/// it is not.
pub fn copy_into(dst: &mut [u8], src: usize) -> bool {
    if !is_readable(src, dst.len()) {
        return false;
    }
    if !dst.is_empty() {
        unsafe {
            core::ptr::copy_nonoverlapping(src as *const u8, dst.as_mut_ptr(), dst.len());
        }
    }
    true
}

/// True when every page touched by `[addr, addr + len)` is committed and
/// writable.
pub fn is_writable(addr: usize, len: usize) -> bool {
    if len == 0 {
        return true;
    }
    let Some(end) = addr.checked_add(len) else {
        return false;
    };
    let mut current = addr;
    while current < end {
        let mut info = MEMORY_BASIC_INFORMATION::default();
        let written = unsafe {
            VirtualQuery(
                current as *const core::ffi::c_void,
                &mut info,
                core::mem::size_of::<MEMORY_BASIC_INFORMATION>(),
            )
        };
        if written == 0 {
            return false;
        }
        if info.State != MEM_COMMIT || !protection_writable(info.Protect) {
            return false;
        }
        let Some(region_end) = (info.BaseAddress as usize).checked_add(info.RegionSize) else {
            return false;
        };
        if region_end <= current {
            return false;
        }
        current = region_end.min(end);
    }
    true
}

/// Copy `src` to `dst`, but only after confirming the whole destination range
/// is writable.  Returns `false` without touching memory if it is not.
pub fn write_into(dst: usize, src: &[u8]) -> bool {
    if !is_writable(dst, src.len()) {
        return false;
    }
    if !src.is_empty() {
        unsafe {
            core::ptr::copy_nonoverlapping(src.as_ptr(), dst as *mut u8, src.len());
        }
    }
    true
}

/// Read a fixed-size array from process memory.
pub fn read_array<const N: usize>(addr: usize) -> Option<[u8; N]> {
    let mut out = [0u8; N];
    copy_into(&mut out, addr).then_some(out)
}

pub fn read_u8(addr: usize) -> Option<u8> {
    read_array::<1>(addr).map(|b| b[0])
}

pub fn read_u16(addr: usize) -> Option<u16> {
    read_array::<2>(addr).map(u16::from_le_bytes)
}

pub fn read_u32(addr: usize) -> Option<u32> {
    read_array::<4>(addr).map(u32::from_le_bytes)
}

pub fn read_i32(addr: usize) -> Option<i32> {
    read_u32(addr).map(|v| v as i32)
}

pub fn read_u64(addr: usize) -> Option<u64> {
    read_array::<8>(addr).map(u64::from_le_bytes)
}

/// Read a native pointer-sized value.
#[cfg(target_pointer_width = "64")]
pub fn read_ptr(addr: usize) -> Option<usize> {
    read_u64(addr).and_then(|v| usize::try_from(v).ok())
}

#[cfg(target_pointer_width = "32")]
pub fn read_ptr(addr: usize) -> Option<usize> {
    read_u32(addr).map(|v| v as usize)
}

/// Live-process memory behind [`Memory`](crate::layout::Memory), so the
/// layout calibration can be unit tested on synthetic buffers and still run
/// against the game's heap.
pub struct ProcessMemory;

impl crate::layout::Memory for ProcessMemory {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        copy_into(buf, addr)
    }

    fn write_into(&self, addr: usize, buf: &[u8]) -> bool {
        write_into(addr, buf)
    }
}
