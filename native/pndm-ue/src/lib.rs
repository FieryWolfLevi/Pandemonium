//! Read-only UE5 reflection primitives (milestone M2a).
//!
//! Everything here is pure logic over the [`Memory`](pndm_scan::layout::Memory)
//! trait, so the object walk, path building and name cache are unit-tested on
//! any host with synthetic process memory.  The only Windows-specific piece is
//! the `engine` module, which resolves names through the game's real `FName`
//! constructor (`FNAME_Find`) and renders validated names through
//! `FName::ToString`, freeing the returned `FString` through `GMalloc`.
//!
//! The loader plugs in a guarded live-memory implementation
//! ([`pndm_scan::winmem::ProcessMemory`]) after layout calibration.  Nothing in
//! this crate writes game memory: `FName::ToString` writes an `FString` that
//! the engine allocates, and that buffer is released again through the engine
//! allocator.  Layout calibration compares raw `FName` integers supplied by
//! [`ExpectedNames`]; it only renders sampled function names that already came
//! from a validated `FName` read, through the caller's `NameSource`.

pub mod call;
pub mod callring;
pub mod construct;
pub mod delegates;
pub mod dump;
pub mod hooks;
pub mod layout;
pub mod maps;
pub mod names;
pub mod notify;
pub mod objects;
pub mod properties;
pub mod references;
pub mod reflect;
pub mod retry;
mod snapshot;
pub mod soft;
pub mod validate;
pub mod write;

#[cfg(windows)]
pub mod engine;

pub use call::{
    call_function, call_function_with_layout, fname_string, function_layout, function_param_info,
    raw_name,
    read_param_from_slice, render_fname, write_param_into_slice, CallDiagnostic, CallError, CallStep, EngineOps,
    FunctionLayout, FunctionParamInfo, ParamLayout, TextBridge, Values, CPF_OUT_PARM, CPF_PARM,
    CPF_RETURN_PARM, NO_RETURN_VALUE,
};
pub use construct::{StaticConstructParameters, STATIC_CONSTRUCT_PARAMETERS_SIZE};
pub use delegates::{
    append_invocation, read_invocation, read_invocations, read_list, remove_invocations,
    write_invocation, EntryLayout, EntryLayout as DelegateEntryLayout, Invocation, InvocationList,
    MULTICAST_DELEGATE_SIZE, RF_MARK_AS_ROOT_SET, RF_TRANSIENT, SIGNATURE_SCAN_OFFSETS,
    SINGLE_DELEGATE_SIZE,
};
pub use hooks::{
    dispatch_process_event, dispatch_process_event_with_delegates, native_thunk, DelegateCallback,
    DelegateId, DelegateRegistry, HookCallback, HookCtx, HookId, HookRegistry, NativeHookId,
    NativeHookRegistry, FUNC_NATIVE, FUNC_STATIC,
};
pub use layout::{
    calibrate_layouts, calibrate_layouts_with, CalibrationError, CalibrationProgress,
    CalibrationTargets, ExpectedNames, FFieldClassLayout, FFieldLayout, FNameLayout, FNameValue,
    FPropertyLayout, Layouts, PropertyClass, UFieldLayout, UFunctionLayout, UStructLayout,
};
pub use maps::{
    allocated_slots, allocated_slots_with_header, append_slot, clear_allocation_bit, hash_combine_fast, hash_name, hash_pointer, hash_u64,
    key_hash_memory, read_header, slot_address, verify_hash_chain, write_hash_entry, AppendedSlot,
    MapPropertyLayout, MapSetHeader, ScriptMapLayout, ScriptSetLayout, SetPropertyLayout,
    MAP_SET_HEADER_SIZE,
};
pub use names::{NameCache, NameSource};
pub use notify::{class_is_a, NotifyCallback, NotifyEntry, NotifyId, ObjectCreateRegistry};
pub use objects::{
    flags_mark_garbage, flags_mark_template, is_class_meta_class_name, object_class_name,
    object_path, ObjPtr, ObjectArray, ObjectIter, ObjectRef, SlotSnapshot, StrictObjectRef,
    RF_ARCHETYPE_OBJECT, RF_BEGIN_DESTROYED, RF_CLASS_DEFAULT_OBJECT, RF_FINISH_DESTROYED,
    RF_MIRRORED_GARBAGE, EINTERNAL_ROOT_SET,
};
pub use properties::{Property, PropertyKind, Value};
pub use references::{
    import_texture, refresh_localize_text_data, resolve_localize_register_fn, ReferenceChange,
    ReferenceMatch, ReferenceOptions, ReplaceReport, DEFAULT_MAX_REFERENCERS,
    MAX_CONTAINER_ELEMENTS, MAX_REFERENCERS, MAX_REFERENCE_DEPTH,
};
pub use reflect::{DataTableRow, EnumEntry, FunctionInfo, Reflection};
pub use retry::{retry_until, RetryFailure, RetryLog, RetryPolicy};
pub use soft::{
    format as format_soft_object_path, parse as parse_soft_object_path, SOFT_OBJECT_SIZE,
};
pub use write::{
    alloc_zeroed, copy_struct_properties, write_property_value, write_property_value_with_layout, StructCatalog,
};

#[cfg(windows)]
pub use engine::{EngineNameSource, FNAME_ADD, FNAME_FIND};
