//! The `FStaticConstructObjectParameters` block passed to
//! `StaticConstructObject_Internal`.
//!
//! UE 5.x starts the struct with the same fields that UE 4.25 introduced:
//!
//! ```text
//! +0x00  const UClass* Class
//! +0x08  UObject* Outer
//! +0x10  FName Name              (ComparisonIndex u32, Number u32)
//! +0x18  EObjectFlags SetFlags
//! +0x1c  EInternalObjectFlags InternalSetFlags
//! +0x20  bool bCopyTransientsFromClassDefaults
//! +0x21  bool bAssumeTemplateIsArchetype
//! +0x28  UObject* Template
//! +0x30  FObjectInstancingGraph* InstanceGraph
//! +0x38  UPackage* ExternalPackage
//! +0x40  TFunction<void()> PropertyInitCallback
//! ...    FObjectInitializer::FOverrides* SubobjectOverrides
//! ...    int32 SerialNumber
//! ...    remote-object id / padding
//! ```
//!
//! Later releases append fields (the callback, subobject overrides, serial
//! number and remote id) but never move the leading members.  The block is
//! therefore built as a generously sized, fully zeroed buffer with only the
//! leading fields written.  That is ABI-safe on every 5.x build we target and
//! keeps a zeroed callback / override pointer, which the engine treats as
//! "not supplied".

/// Size of the zeroed parameter block handed to the engine.
///
/// The real struct is smaller on every 5.x build (well below `0x100`); the
/// extra zero bytes are deliberately harmless and leave room for fields added
/// after [`EXTERNAL_PACKAGE_OFFSET`].
pub const STATIC_CONSTRUCT_PARAMETERS_SIZE: usize = 0x100;

const CLASS_OFFSET: usize = 0x00;
const OUTER_OFFSET: usize = 0x08;
const NAME_OFFSET: usize = 0x10;
const SET_FLAGS_OFFSET: usize = 0x18;
const INTERNAL_SET_FLAGS_OFFSET: usize = 0x1c;
const COPY_TRANSIENTS_OFFSET: usize = 0x20;
const ASSUME_TEMPLATE_IS_ARCHETYPE_OFFSET: usize = 0x21;
const TEMPLATE_OFFSET: usize = 0x28;
const INSTANCE_GRAPH_OFFSET: usize = 0x30;
const EXTERNAL_PACKAGE_OFFSET: usize = 0x38;

/// A zero-initialised `FStaticConstructObjectParameters` block.
#[repr(C, align(16))]
pub struct StaticConstructParameters {
    bytes: [u8; STATIC_CONSTRUCT_PARAMETERS_SIZE],
}

impl StaticConstructParameters {
    /// Start a block with the required three leading fields.
    pub fn new(class: usize, outer: usize, name_index: u32, name_number: u32) -> Self {
        let mut params = Self {
            bytes: [0; STATIC_CONSTRUCT_PARAMETERS_SIZE],
        };
        params.write_usize(CLASS_OFFSET, class);
        params.write_usize(OUTER_OFFSET, outer);
        params.write_u32(NAME_OFFSET, name_index);
        params.write_u32(NAME_OFFSET + 4, name_number);
        params
    }

    /// `EObjectFlags` applied to the new object.
    pub fn with_set_flags(mut self, flags: u32) -> Self {
        self.write_u32(SET_FLAGS_OFFSET, flags);
        self
    }

    /// `EInternalObjectFlags` applied to the new object.
    pub fn with_internal_set_flags(mut self, flags: u32) -> Self {
        self.write_u32(INTERNAL_SET_FLAGS_OFFSET, flags);
        self
    }

    /// Copy transient properties from the class defaults instead of `Template`.
    pub fn with_copy_transients(mut self, value: bool) -> Self {
        self.bytes[COPY_TRANSIENTS_OFFSET] = u8::from(value);
        self
    }

    /// Tell the engine that `Template` is known to be an archetype.
    pub fn with_assume_template_is_archetype(mut self, value: bool) -> Self {
        self.bytes[ASSUME_TEMPLATE_IS_ARCHETYPE_OFFSET] = u8::from(value);
        self
    }

    /// Property template, or `0` for the class default object.
    pub fn with_template(mut self, template: usize) -> Self {
        self.write_usize(TEMPLATE_OFFSET, template);
        self
    }

    /// Optional object-instancing graph.
    pub fn with_instance_graph(mut self, graph: usize) -> Self {
        self.write_usize(INSTANCE_GRAPH_OFFSET, graph);
        self
    }

    /// Optional external package.
    pub fn with_external_package(mut self, package: usize) -> Self {
        self.write_usize(EXTERNAL_PACKAGE_OFFSET, package);
        self
    }

    /// Pointer for the engine entry point.
    pub fn as_ptr(&self) -> *const u8 {
        self.bytes.as_ptr()
    }

    /// Raw bytes, used by the layout tests.
    pub fn as_bytes(&self) -> &[u8; STATIC_CONSTRUCT_PARAMETERS_SIZE] {
        &self.bytes
    }

    fn write_usize(&mut self, offset: usize, value: usize) {
        self.bytes[offset..offset + core::mem::size_of::<usize>()]
            .copy_from_slice(&value.to_le_bytes());
    }

    fn write_u32(&mut self, offset: usize, value: u32) {
        self.bytes[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read_usize(bytes: &[u8], offset: usize) -> usize {
        usize::from_le_bytes(bytes[offset..offset + 8].try_into().unwrap())
    }

    fn read_u32(bytes: &[u8], offset: usize) -> u32 {
        u32::from_le_bytes(bytes[offset..offset + 4].try_into().unwrap())
    }

    #[test]
    fn leading_fields_match_the_ue5_layout() {
        let params = StaticConstructParameters::new(0x11, 0x22, 0x33, 0x44)
            .with_set_flags(0x55)
            .with_internal_set_flags(0x66)
            .with_copy_transients(true)
            .with_assume_template_is_archetype(true)
            .with_template(0x77)
            .with_instance_graph(0x88)
            .with_external_package(0x99);
        let bytes = params.as_bytes();
        assert_eq!(read_usize(bytes, CLASS_OFFSET), 0x11);
        assert_eq!(read_usize(bytes, OUTER_OFFSET), 0x22);
        assert_eq!(read_u32(bytes, NAME_OFFSET), 0x33);
        assert_eq!(read_u32(bytes, NAME_OFFSET + 4), 0x44);
        assert_eq!(read_u32(bytes, SET_FLAGS_OFFSET), 0x55);
        assert_eq!(read_u32(bytes, INTERNAL_SET_FLAGS_OFFSET), 0x66);
        assert_eq!(bytes[COPY_TRANSIENTS_OFFSET], 1);
        assert_eq!(bytes[ASSUME_TEMPLATE_IS_ARCHETYPE_OFFSET], 1);
        assert_eq!(read_usize(bytes, TEMPLATE_OFFSET), 0x77);
        assert_eq!(read_usize(bytes, INSTANCE_GRAPH_OFFSET), 0x88);
        assert_eq!(read_usize(bytes, EXTERNAL_PACKAGE_OFFSET), 0x99);
    }

    #[test]
    fn unused_fields_stay_zero() {
        let params = StaticConstructParameters::new(0x11, 0x22, 0, 0);
        let bytes = params.as_bytes();
        // Padding after the two bools.
        assert!(bytes[0x22..0x28].iter().all(|byte| *byte == 0));
        // Callback / overrides / serial / remote id (and the spare tail).
        assert!(bytes[0x40..].iter().all(|byte| *byte == 0));
        // Internal flags are optional.
        assert_eq!(read_u32(bytes, INTERNAL_SET_FLAGS_OFFSET), 0);
    }
}
