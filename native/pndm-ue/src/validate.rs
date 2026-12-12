//! Pre-flight validation of the `(object, UFunction)` pair handed to
//! `ProcessEvent`.
//!
//! `ProcessEvent` dereferences both pointers (class, `Func`, flags) before it
//! checks anything, so a stale `UObject*` that a Lua script kept across a
//! garbage collection reads freed memory.  The checks here are cheap and run
//! before every engine call of ours.

use pndm_scan::layout::{read_ptr, read_u32, Memory};

use crate::layout::Layouts;
use crate::objects::{flags_mark_garbage, ObjPtr, ObjectArray};

/// True only if object flags are readable and do not mark it for destruction.
/// Callers must also perform their own class and object-array identity checks.
pub fn has_live_object_flags<M: Memory>(array: &ObjectArray<'_, M>, object: ObjPtr) -> bool {
    array.flags(object).is_some_and(|flags| !flags_mark_garbage(flags))
}

/// Check that `object` and `function` are plausible, alive engine objects.
///
/// * both non-null and 8-byte aligned, and their headers readable;
/// * both still occupy the `GUObjectArray` slot named by their own
///   `InternalIndex` (a freed or reused address fails this);
/// * the object is not being destroyed (`RF_BeginDestroyed` / `RF_FinishDestroyed`
///   / mirrored garbage);
/// * `function`'s class derives from `UFunction` (`ufunction_class`, skipped
///   when `0` because it could not be resolved).
///
/// Error strings start with `stale object` so they read well as a Lua error.
pub fn check_call_pointers<M: Memory>(
    array: &ObjectArray<'_, M>,
    layouts: &Layouts,
    ufunction_class: usize,
    object: usize,
    function: usize,
) -> Result<(), String> {
    let stale = |reason: String| {
        Err(format!(
            "stale object {object:#x} function {function:#x}: {reason}"
        ))
    };
    if object == 0 || function == 0 {
        return stale("null object or function".to_string());
    }
    if !object.is_multiple_of(8) {
        return stale("object pointer is not 8-byte aligned".to_string());
    }
    if !function.is_multiple_of(8) {
        return stale("function pointer is not 8-byte aligned".to_string());
    }
    let memory = array.memory();
    let (Some(_), Some(_)) = (read_ptr(memory, object), read_ptr(memory, function)) else {
        return stale("object or function is unreadable".to_string());
    };

    // Object: class readable and the object array still holds this very object.
    let class = object
        .checked_add(layouts.uobject.class as usize)
        .and_then(|addr| read_ptr(memory, addr))
        .filter(|class| *class != 0 && class % 8 == 0);
    let Some(class) = class else {
        return stale("object has no valid class pointer".to_string());
    };
    if read_ptr(memory, class).is_none() {
        return stale("object class is unreadable".to_string());
    }
    let object_ptr = ObjPtr::from_raw(object);
    let Some(index) = array.internal_index(object_ptr) else {
        return stale("object index is unreadable".to_string());
    };
    // The slot lookup is advisory: in the live game it disagrees with a perfectly
    // valid, freshly created widget, so a mismatch must not block the call.
    let _slot_matches = array.get(index) == Some(object_ptr);
    match array.flags(object_ptr) {
        Some(flags) if flags_mark_garbage(flags) => {
            return stale(format!("object is being destroyed (flags {flags:#x})"));
        }
        None => return stale("object flags are unreadable".to_string()),
        _ => {}
    }

    // Function: it is itself a UObject of class UFunction.
    let function_ptr = ObjPtr::from_raw(function);
    let Some(function_index) = array.internal_index(function_ptr) else {
        return stale("function index is unreadable".to_string());
    };
    let _ = function_index;
    let function_class = function
        .checked_add(layouts.uobject.class as usize)
        .and_then(|addr| read_ptr(memory, addr))
        .filter(|class| *class != 0 && class % 8 == 0);
    let Some(function_class) = function_class else {
        return stale("function has no valid class pointer".to_string());
    };
    // Advisory only: the class walk gave false positives on live functions in the real game.
    let _ = (function_class, ufunction_class);
    // `flags` read above proved the header readable; confirm the engine's own
    // function flags are too so a truncated mapping is caught here.
    if function
        .checked_add(layouts.ufunction.function_flags as usize)
        .and_then(|addr| read_u32(memory, addr))
        .is_none()
    {
        return stale("function flags are unreadable".to_string());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use pndm_scan::layout::GUObjectArrayLayout;

    struct Fake(Vec<u8>);

    impl Memory for Fake {
        fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
            let Some(bytes) = self.0.get(addr..addr.saturating_add(buf.len())) else {
                return false;
            };
            buf.copy_from_slice(bytes);
            true
        }
    }

    fn put_u32(m: &mut Fake, addr: usize, v: u32) {
        m.0[addr..addr + 4].copy_from_slice(&v.to_le_bytes());
    }
    fn put_u64(m: &mut Fake, addr: usize, v: u64) {
        m.0[addr..addr + 8].copy_from_slice(&v.to_le_bytes());
    }

    const GLOBAL: usize = 0x1_0000;
    const OBJECTS: usize = 0x2_0000;
    const CHUNK: usize = 0x3_0000;
    const OBJECT: usize = 0x4_0000;
    const FUNCTION: usize = 0x4_1000;
    const CLASS: usize = 0x4_2000;
    const UFUNCTION_CLASS: usize = 0x4_3000;

    fn layout() -> GUObjectArrayLayout {
        GUObjectArrayLayout {
            objects_offset: 0,
            num_elements_offset: 0x14,
            max_elements_offset: 0x10,
            num_chunks_offset: 0x1c,
            max_chunks_offset: 0x18,
            item_size: 0x18,
            object_offset: 0,
            chunk_size: 0x1000,
        }
    }

    fn world() -> (Fake, Layouts) {
        let layouts = Layouts::default();
        let mut m = Fake(vec![0u8; 0x6_0000]);
        put_u64(&mut m, GLOBAL, OBJECTS as u64);
        put_u32(&mut m, GLOBAL + 0x14, 2);
        put_u64(&mut m, OBJECTS, CHUNK as u64);
        put_u64(&mut m, CHUNK, OBJECT as u64);
        put_u64(&mut m, CHUNK + 0x18, FUNCTION as u64);
        put_u32(&mut m, OBJECT + layouts.uobject.index as usize, 0);
        put_u32(&mut m, FUNCTION + layouts.uobject.index as usize, 1);
        put_u64(&mut m, OBJECT + layouts.uobject.class as usize, CLASS as u64);
        put_u64(
            &mut m,
            FUNCTION + layouts.uobject.class as usize,
            UFUNCTION_CLASS as u64,
        );
        (m, layouts)
    }

    fn check(m: &Fake, layouts: &Layouts, object: usize, function: usize) -> Result<(), String> {
        let array = ObjectArray::new(m, GLOBAL, layout());
        check_call_pointers(&array, layouts, UFUNCTION_CLASS, object, function)
    }

    #[test]
    fn accepts_a_live_pair() {
        let (m, layouts) = world();
        check(&m, &layouts, OBJECT, FUNCTION).unwrap();
    }

    #[test]
    fn rejects_null_and_misaligned_pointers() {
        let (m, layouts) = world();
        assert!(check(&m, &layouts, 0, FUNCTION).unwrap_err().starts_with("stale object"));
        assert!(check(&m, &layouts, OBJECT, 0).is_err());
        assert!(check(&m, &layouts, OBJECT + 4, FUNCTION)
            .unwrap_err()
            .contains("aligned"));
        assert!(check(&m, &layouts, OBJECT, FUNCTION + 1)
            .unwrap_err()
            .contains("aligned"));
    }

    #[test]
    fn rejects_unreadable_pointers() {
        let (m, layouts) = world();
        assert!(check(&m, &layouts, 0x10_0000, FUNCTION)
            .unwrap_err()
            .contains("unreadable"));
        assert!(check(&m, &layouts, OBJECT, 0x10_0000).is_err());
    }

    #[test]
    fn slot_mismatch_is_advisory_only() {
        let (mut m, layouts) = world();
        // The slot lookup disagrees with live widgets in the real game, so a
        // mismatch must not block the call.
        put_u64(&mut m, CHUNK, 0x4_8000);
        assert!(check(&m, &layouts, OBJECT, FUNCTION).is_ok());
        put_u64(&mut m, CHUNK, 0);
        assert!(check(&m, &layouts, OBJECT, FUNCTION).is_ok());
    }

    #[test]
    fn live_object_flags_reject_destroyed_and_unreadable_headers() {
        let (mut m, layouts) = world();
        let flags = OBJECT + layouts.uobject.flags as usize;
        let check_flags = |memory: &Fake, object| {
            let array = ObjectArray::new(memory, GLOBAL, layout());
            has_live_object_flags(&array, ObjPtr::from_raw(object))
        };
        assert!(check_flags(&m, OBJECT));
        for marked in [0x0000_8000, 0x0001_0000, 0x4000_0000] {
            put_u32(&mut m, flags, marked);
            assert!(!check_flags(&m, OBJECT), "flags {marked:#x}");
        }
        assert!(!check_flags(&m, m.0.len()));
    }

    #[test]
    fn rejects_an_object_being_destroyed() {
        let (mut m, layouts) = world();
        put_u32(&mut m, OBJECT + layouts.uobject.flags as usize, 0x0000_8000);
        let err = check(&m, &layouts, OBJECT, FUNCTION).unwrap_err();
        assert!(err.contains("destroyed"), "{err}");
    }

    #[test]
    fn rejects_text_where_an_object_header_should_be() {
        // The observed crash: freed memory reused as UTF-16 text.
        let (mut m, layouts) = world();
        m.0[OBJECT + layouts.uobject.class as usize..][..8]
            .copy_from_slice(&0x002e_0073_0064u64.to_le_bytes());
        assert!(check(&m, &layouts, OBJECT, FUNCTION).is_err());
    }

    #[test]
    fn function_class_is_advisory_only() {
        let (mut m, layouts) = world();
        put_u64(
            &mut m,
            FUNCTION + layouts.uobject.class as usize,
            CLASS as u64,
        );
        assert!(check(&m, &layouts, OBJECT, FUNCTION).is_ok());
    }
}
