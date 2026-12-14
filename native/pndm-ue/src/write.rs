//! Property writes (M3).
//!
//! [`Reflection::set_property`] finds a property by name in the class/super
//! chain, checks its `FFieldClass` identity against the integer `FName` the
//! engine resolves for that class (`FloatProperty`, `TextProperty`, ...), and
//! only then writes the new value.
//!
//! Writes go through [`Memory::write_into`], which the live process implements
//! with a `VirtualQuery`-checked copy and only accepts writable pages.  `bool`
//! properties are written through their `FBoolProperty` byte/bit mask; an
//! `FString` reuses the existing buffer when its `Max` capacity is large enough
//! and otherwise allocates a fresh buffer through `GMalloc`.  The old buffer is
//! deliberately *not* freed: it was allocated by the engine for that property,
//! not by us, and M3 never releases memory it did not allocate.
//!
//! `FText` is opaque and ref-counted; its bytes are copied verbatim from the
//! engine's `Conv_StringToText` result (16 / `0x10` here, 24 / `0x18` in UE5).
//! The source reference is deliberately leaked (see `call.rs`): the property
//! receives the single reference, and we never destroy the temporary or run a
//! destructor over the old property bytes.  Copying without incrementing the
//! refcount and then destroying both copies would release it twice and crash
//! the engine allocator.

use pndm_scan::layout::{read_array, read_ptr, read_u32, Memory};

use crate::call::EngineOps;
use crate::layout::Layouts;
use crate::names::NameSource;
use crate::objects::ObjPtr;
use crate::properties::{Property, PropertyKind, Value};
use crate::reflect::Reflection;

fn read_u8(memory: &dyn Memory, addr: usize) -> Option<u8> {
    read_array::<1>(memory, addr).map(|bytes| bytes[0])
}

fn write_bytes(memory: &dyn Memory, addr: usize, bytes: &[u8]) -> Result<(), String> {
    if memory.write_into(addr, bytes) {
        Ok(())
    } else {
        Err(format!("cannot write {} bytes at {addr:#x}", bytes.len()))
    }
}

/// `GMalloc` memory is **not** zeroed.  A fresh element that is later written
/// through [`write_property_value_with_layout`] must start as all zero bytes:
/// the `FString` writer reuses an existing `Data` pointer when `Max` is large
/// enough, and with uninitialised bytes that pointer is garbage that we would
/// then overwrite with UTF-16 text (stack/heap corruption).
pub fn alloc_zeroed(ops: &dyn EngineOps, memory: &dyn Memory, bytes: usize) -> Option<usize> {
    let address = ops.malloc(bytes)?;
    if bytes > 0 && !memory.write_into(address, &vec![0u8; bytes]) {
        ops.free_sized_in("write", address, bytes);
        return None;
    }
    Some(address)
}

fn write_u8(memory: &dyn Memory, addr: usize, value: u8) -> Result<(), String> {
    write_bytes(memory, addr, &[value])
}

fn write_u16(memory: &dyn Memory, addr: usize, value: u16) -> Result<(), String> {
    write_bytes(memory, addr, &value.to_le_bytes())
}

fn write_u32(memory: &dyn Memory, addr: usize, value: u32) -> Result<(), String> {
    write_bytes(memory, addr, &value.to_le_bytes())
}

fn write_u64(memory: &dyn Memory, addr: usize, value: u64) -> Result<(), String> {
    write_bytes(memory, addr, &value.to_le_bytes())
}

fn write_usize(memory: &dyn Memory, addr: usize, value: usize) -> Result<(), String> {
    write_u64(memory, addr, value as u64)
}

fn utf16_bytes(text: &str) -> Vec<u8> {
    let mut wide: Vec<u16> = text.encode_utf16().collect();
    wide.push(0);
    let mut bytes = Vec::with_capacity(wide.len() * 2);
    for unit in wide {
        bytes.extend_from_slice(&unit.to_le_bytes());
    }
    bytes
}

/// Maximum nesting accepted by [`copy_struct_properties`].
const MAX_STRUCT_COPY_DEPTH: usize = 32;

/// Struct metadata lookup used by [`copy_struct_properties`].
pub trait StructCatalog {
    /// Properties declared directly on `struct_type`.
    fn properties_of(&mut self, struct_type: usize) -> Vec<Property>;
    /// Build a property from an `FProperty*`.
    fn property_at(&mut self, address: usize) -> Option<Property>;
}

impl<M: Memory, S: NameSource> StructCatalog for Reflection<'_, M, S> {
    fn properties_of(&mut self, struct_type: usize) -> Vec<Property> {
        self.properties(ObjPtr::from_raw(struct_type))
    }

    fn property_at(&mut self, address: usize) -> Option<Property> {
        Reflection::property_at(self, address)
    }
}

fn copy_plain_bytes(
    source: &dyn Memory,
    destination: &dyn Memory,
    source_address: usize,
    destination_address: usize,
    len: usize,
) -> Result<(), String> {
    if len == 0 {
        return Ok(());
    }
    let mut bytes = vec![0u8; len];
    if !source.read_into(source_address, &mut bytes) {
        return Err(format!(
            "cannot read {len} bytes of struct storage at {source_address:#x}"
        ));
    }
    if !destination.write_into(destination_address, &bytes) {
        return Err(format!(
            "cannot write {len} bytes of struct storage at {destination_address:#x}"
        ));
    }
    Ok(())
}

fn read_fstring(memory: &dyn Memory, base: usize) -> Result<String, String> {
    let data = read_ptr(memory, base).unwrap_or(0);
    let num = read_u32(memory, base.saturating_add(8)).unwrap_or(0) as i32;
    if data == 0 || num <= 0 {
        return Ok(String::new());
    }
    let units = (num as usize).saturating_sub(1);
    let bytes_len = units
        .checked_mul(2)
        .ok_or_else(|| "FString length overflows".to_string())?;
    let mut bytes = vec![0u8; bytes_len];
    if !memory.read_into(data, &mut bytes) {
        return Err(format!("cannot read FString data at {data:#x}"));
    }
    let wide = bytes
        .as_chunks::<2>().0.iter()
        .map(|pair| u16::from_le_bytes([pair[0], pair[1]]))
        .take_while(|unit| *unit != 0)
        .collect::<Vec<_>>();
    Ok(String::from_utf16_lossy(&wide))
}

#[allow(clippy::too_many_arguments)]
fn copy_property_element(
    source_memory: &dyn Memory,
    destination_memory: &dyn Memory,
    engine_memory: &dyn Memory,
    ops: &dyn EngineOps,
    layouts: &Layouts,
    source: usize,
    destination: usize,
    property: &Property,
    catalog: &mut dyn StructCatalog,
    depth: usize,
) -> Result<(), String> {
    if depth > MAX_STRUCT_COPY_DEPTH {
        return Err("struct copy nesting is too deep".to_string());
    }
    let size = property.element_size.max(0) as usize;
    match property.kind {
        PropertyKind::Bool => {
            let mask = property
                .bool_mask
                .ok_or_else(|| format!("{} has no FBoolProperty mask", property.name))?;
            let mut byte = [0u8; 1];
            let source_byte = source
                .checked_add(mask.byte_offset as usize)
                .ok_or_else(|| "bool source offset overflows".to_string())?;
            if !source_memory.read_into(source_byte, &mut byte) {
                return Err(format!("cannot read bool property {}", property.name));
            }
            let enabled = byte[0] & mask.byte_mask != 0;
            write_property_value_with_layout(
                destination_memory,
                ops,
                layouts,
                destination,
                property,
                &Value::Bool(enabled),
            )
        }
        PropertyKind::Int8
        | PropertyKind::Int16
        | PropertyKind::Int32
        | PropertyKind::Int64
        | PropertyKind::UInt16
        | PropertyKind::UInt32
        | PropertyKind::UInt64
        | PropertyKind::Float
        | PropertyKind::Double
        | PropertyKind::Byte
        | PropertyKind::Enum => {
            if size == 0 {
                return Err(format!("{} has no storage", property.name));
            }
            copy_plain_bytes(source_memory, destination_memory, source, destination, size)
        }
        // Copy the raw `FName` identity: re-interning the rendered string would
        // turn the reserved `None` entry into an error and would also lose the
        // case-preserving `DisplayIndex` in builds that carry one.
        PropertyKind::Name => {
            let len = if size == 0 { 8 } else { size };
            copy_plain_bytes(source_memory, destination_memory, source, destination, len)
        }
        PropertyKind::Str => {
            let text = read_fstring(source_memory, source)?;
            write_property_value_with_layout(
                destination_memory,
                ops,
                layouts,
                destination,
                property,
                &Value::Str(text),
            )
        }
        PropertyKind::Text => {
            if size == 0 {
                return Err(format!("{} has no FText storage", property.name));
            }
            let mut bytes = vec![0u8; size];
            if !source_memory.read_into(source, &mut bytes) {
                return Err(format!("cannot read FText property {}", property.name));
            }
            let rendered = ops
                .text_to_string(layouts, engine_memory, &bytes)
                .ok_or_else(|| format!("Conv_TextToString failed for {}", property.name))?;
            let fresh = ops
                .string_to_text(layouts, engine_memory, &rendered)
                .ok_or_else(|| format!("Conv_StringToText failed for {}", property.name))?;
            if fresh.len() > size {
                return Err(format!(
                    "{} is a {size}-byte FText but the engine returned {} bytes",
                    property.name,
                    fresh.len()
                ));
            }
            if !destination_memory.write_into(destination, &fresh) {
                return Err(format!("cannot write FText property {}", property.name));
            }
            Ok(())
        }
        PropertyKind::Object | PropertyKind::Class | PropertyKind::WeakObject => {
            let len = if size == 0 { 8 } else { size };
            copy_plain_bytes(source_memory, destination_memory, source, destination, len)
        }
        PropertyKind::Struct => {
            let offset = layouts.fproperty.struct_property_struct as usize;
            let type_address = property
                .address
                .checked_add(offset)
                .ok_or_else(|| "struct type address overflows".to_string())?;
            let struct_type = (offset != 0)
                .then(|| read_ptr(engine_memory, type_address))
                .flatten()
                .filter(|value| *value != 0)
                .ok_or_else(|| format!("{} has no struct type", property.name))?;
            let nested = catalog.properties_of(struct_type);
            copy_struct_properties(
                source_memory,
                destination_memory,
                engine_memory,
                ops,
                layouts,
                source,
                destination,
                &nested,
                catalog,
                depth + 1,
            )
        }
        PropertyKind::Array => {
            let offset = layouts.fproperty.array_inner as usize;
            let inner_address = property
                .address
                .checked_add(offset)
                .ok_or_else(|| "array inner address overflows".to_string())?;
            let inner = (offset != 0)
                .then(|| read_ptr(engine_memory, inner_address))
                .flatten()
                .filter(|value| *value != 0)
                .ok_or_else(|| format!("{} has no inner property", property.name))?;
            let inner_property = catalog
                .property_at(inner)
                .ok_or_else(|| format!("{} inner property is unreadable", property.name))?;
            let element_size = inner_property.element_size.max(0) as usize;
            let source_data = read_ptr(source_memory, source).unwrap_or(0);
            let len = read_u32(source_memory, source.saturating_add(8)).unwrap_or(0);
            if len > 0 && element_size == 0 {
                return Err(format!("{} has zero-sized elements", property.name));
            }
            let destination_data = if len > 0 {
                let bytes = (len as usize)
                    .checked_mul(element_size)
                    .ok_or_else(|| "array allocation overflows".to_string())?;
                if source_data == 0 {
                    return Err(format!("{} has no array data", property.name));
                }
                alloc_zeroed(ops, destination_memory, bytes)
                    .ok_or_else(|| "GMalloc failed for struct TArray copy".to_string())?
            } else {
                0
            };
            for index in 0..len as usize {
                let source_element = source_data
                    .checked_add(index.saturating_mul(element_size))
                    .ok_or_else(|| "source array element address overflows".to_string())?;
                let destination_element = destination_data
                    .checked_add(index.saturating_mul(element_size))
                    .ok_or_else(|| "destination array element address overflows".to_string())?;
                copy_property_element(
                    source_memory,
                    destination_memory,
                    engine_memory,
                    ops,
                    layouts,
                    source_element,
                    destination_element,
                    &inner_property,
                    catalog,
                    depth + 1,
                )?;
            }
            write_usize(destination_memory, destination, destination_data)?;
            write_u32(destination_memory, destination.saturating_add(8), len)?;
            write_u32(destination_memory, destination.saturating_add(12), len)
        }
        PropertyKind::SoftObject => {
            if size != crate::soft::SOFT_OBJECT_SIZE {
                return Err(format!(
                    "{} is a {size}-byte soft object property",
                    property.name
                ));
            }
            let path = crate::soft::read(source_memory, source, |index, number| {
                ops.fname_to_string(index, number)
            })
            .ok_or_else(|| format!("cannot read soft object property {}", property.name))?;
            crate::soft::write(destination_memory, destination, &path, |name| {
                ops.find_name(name)
            })
            .map_err(|message| format!("{}: {message}", property.name))
        }
        PropertyKind::Map
        | PropertyKind::Set
        | PropertyKind::Delegate
        | PropertyKind::MulticastDelegate
        | PropertyKind::SparseDelegate
        | PropertyKind::Other(_) => Err(format!(
            "{} properties are not supported by the struct copy",
            property.kind
        )),
    }
}

/// Reflection-driven deep copy of one struct value.
///
/// This is the fallback used when the engine's `UScriptStruct` copy operation is
/// not available.  It copies each property with its own ownership semantics:
/// `FName` as raw identity, `FString`/`FText` through engine allocation, object
/// references raw, nested structs recursively and `TArray` element-wise.
#[allow(clippy::too_many_arguments)]
pub fn copy_struct_properties(
    source_memory: &dyn Memory,
    destination_memory: &dyn Memory,
    engine_memory: &dyn Memory,
    ops: &dyn EngineOps,
    layouts: &Layouts,
    source: usize,
    destination: usize,
    properties: &[Property],
    catalog: &mut dyn StructCatalog,
    depth: usize,
) -> Result<(), String> {
    if depth > MAX_STRUCT_COPY_DEPTH {
        return Err("struct copy nesting is too deep".to_string());
    }
    let element_size = |property: &Property| property.element_size.max(0) as usize;
    // One property that cannot be copied must not stop the others (a brush
    // that loses `DrawAs` after an unsupported field renders as a white box):
    // copy everything that can be copied, then report every failure by name.
    let mut failures: Vec<String> = Vec::new();
    for property in properties {
        let count = property.array_dim.max(1) as usize;
        let stride = element_size(property);
        for index in 0..count {
            let result = (|| {
                let offset = (property.offset as usize)
                    .checked_add(index.saturating_mul(stride))
                    .ok_or_else(|| "offset overflows".to_string())?;
                let source_element = source
                    .checked_add(offset)
                    .ok_or_else(|| "source address overflows".to_string())?;
                let destination_element = destination
                    .checked_add(offset)
                    .ok_or_else(|| "destination address overflows".to_string())?;
                copy_property_element(
                    source_memory,
                    destination_memory,
                    engine_memory,
                    ops,
                    layouts,
                    source_element,
                    destination_element,
                    property,
                    catalog,
                    depth,
                )
            })();
            if let Err(message) = result {
                failures.push(format!("{}: {message}", property.name));
            }
        }
    }
    if failures.is_empty() {
        Ok(())
    } else {
        Err(failures.join("; "))
    }
}

/// Write one live property value at `base`.
///
/// `base` is the absolute address of the property's storage; `property` only
/// supplies its type information.  This is used both for object properties and
/// for nested struct fields / array elements addressed by the Lua backend.
/// `FText` needs the calibrated layouts for the Kismet round-trip, so it is
/// handled by [`write_property_value`] below.
pub fn write_property_value(
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    _layouts: &Layouts,
    base: usize,
    property: &Property,
    value: &Value,
) -> Result<(), String> {
    let size =
        (property.element_size.max(0) as usize).saturating_mul(property.array_dim.max(0) as usize);
    let mismatch = || {
        format!(
            "{:?} does not fit {} property {} (ElementSize {}, ArrayDim {})",
            value, property.kind, property.name, property.element_size, property.array_dim
        )
    };
    if property.array_dim != 1 {
        return Err(format!(
            "array property {} writes are not supported in M3",
            property.name
        ));
    }

    match property.kind {
        PropertyKind::Bool => {
            let Value::Bool(enabled) = value else {
                return Err(mismatch());
            };
            let mask = property
                .bool_mask
                .ok_or_else(|| format!("{} has no FBoolProperty mask", property.name))?;
            let addr = base
                .checked_add(mask.byte_offset as usize)
                .ok_or_else(|| "bool byte offset overflows".to_string())?;
            let current = read_u8(memory, addr).unwrap_or(0);
            let byte = if *enabled {
                current | mask.byte_mask
            } else {
                current & !mask.byte_mask
            };
            write_u8(memory, addr, byte)
        }
        PropertyKind::Int8 => match value {
            Value::Int8(v) if size == 1 => write_bytes(memory, base, &v.to_le_bytes()),
            _ => Err(mismatch()),
        },
        PropertyKind::Int16 => match value {
            Value::Int16(v) if size == 2 => write_bytes(memory, base, &v.to_le_bytes()),
            _ => Err(mismatch()),
        },
        PropertyKind::Int32 => match value {
            Value::Int32(v) if size == 4 => write_bytes(memory, base, &v.to_le_bytes()),
            _ => Err(mismatch()),
        },
        PropertyKind::Int64 => match value {
            Value::Int64(v) if size == 8 => write_bytes(memory, base, &v.to_le_bytes()),
            _ => Err(mismatch()),
        },
        PropertyKind::UInt16 => match value {
            Value::UInt16(v) if size == 2 => write_u16(memory, base, *v),
            _ => Err(mismatch()),
        },
        PropertyKind::UInt32 => match value {
            Value::UInt32(v) if size == 4 => write_u32(memory, base, *v),
            _ => Err(mismatch()),
        },
        PropertyKind::UInt64 => match value {
            Value::UInt64(v) if size == 8 => write_u64(memory, base, *v),
            _ => Err(mismatch()),
        },
        PropertyKind::Float => match value {
            Value::Float(v) if size == 4 => write_u32(memory, base, v.to_bits()),
            _ => Err(mismatch()),
        },
        PropertyKind::Double => match value {
            Value::Double(v) if size == 8 => write_u64(memory, base, v.to_bits()),
            _ => Err(mismatch()),
        },
        PropertyKind::Byte => match value {
            Value::Byte(v) if size == 1 => write_u8(memory, base, *v),
            _ => Err(mismatch()),
        },
        PropertyKind::Enum => match value {
            Value::Enum(v) => match size {
                1 => write_u8(memory, base, *v),
                2 => write_u16(memory, base, u16::from(*v)),
                4 => write_u32(memory, base, u32::from(*v)),
                8 => write_u64(memory, base, u64::from(*v)),
                _ => Err(mismatch()),
            },
            _ => Err(mismatch()),
        },
        PropertyKind::Name => match value {
            Value::Name(name) => {
                let (index, number) = ops
                    .find_name(name)
                    .ok_or_else(|| format!("FName constructor failed for {name:?}"))?;
                write_u32(memory, base, index)?;
                write_u32(memory, base + 4, number)
            }
            _ => Err(mismatch()),
        },
        PropertyKind::Str => match value {
            Value::Str(text) => {
                if size != 0x10 {
                    return Err(mismatch());
                }
                let bytes = utf16_bytes(text);
                let units = bytes.len() / 2;
                let existing_data = read_ptr(memory, base).unwrap_or(0);
                let existing_max = read_u32(memory, base + 12).unwrap_or(0) as usize;
                if existing_data != 0 && existing_max >= units {
                    write_bytes(memory, existing_data, &bytes)?;
                    write_u32(memory, base + 8, units as u32)
                } else {
                    let allocated = ops.malloc(bytes.len());
                    let data = match allocated {
                        Some(data) => data,
                        None => crate::call::leak_aligned_block(&bytes)
                            .ok_or_else(|| "no memory for FString write".to_string())?,
                    };
                    if let Err(err) = write_bytes(memory, data, &bytes) {
                        if allocated.is_some() {
                            ops.free_sized_in("write", data, bytes.len());
                        } else {
                            ops.free_in("write", data);
                        }
                        return Err(err);
                    }
                    // The previous buffer (if any) is engine-owned and is not
                    // freed here; M3 only frees memory it allocated itself.
                    write_usize(memory, base, data)?;
                    write_u32(memory, base + 8, units as u32)?;
                    write_u32(memory, base + 12, units as u32)
                }
            }
            _ => Err(mismatch()),
        },
        PropertyKind::Text => Err(format!(
            "FText property {} must be written through write_property_value",
            property.name
        )),
        PropertyKind::Object | PropertyKind::Class | PropertyKind::WeakObject => match value {
            Value::Object { address, .. } if size == 8 => write_usize(memory, base, *address),
            _ => Err(mismatch()),
        },
        PropertyKind::Struct => match value {
            Value::Vector([x, y, z]) => {
                if size < 24 {
                    return Err(mismatch());
                }
                write_bytes(memory, base, &x.to_le_bytes())?;
                write_bytes(memory, base + 8, &y.to_le_bytes())?;
                write_bytes(memory, base + 16, &z.to_le_bytes())
            }
            Value::Raw(bytes) => {
                if bytes.len() > size {
                    return Err(mismatch());
                }
                write_bytes(memory, base, bytes)
            }
            _ => Err(mismatch()),
        },
        PropertyKind::SoftObject => {
            let value = match value {
                Value::SoftObject(path) | Value::Str(path) => path,
                _ => return Err(mismatch()),
            };
            if size != crate::soft::SOFT_OBJECT_SIZE {
                return Err(mismatch());
            }
            crate::soft::write(memory, base, value, |name| ops.find_name(name))
        }
        PropertyKind::Array
        | PropertyKind::Map
        | PropertyKind::Set
        | PropertyKind::Delegate
        | PropertyKind::MulticastDelegate
        | PropertyKind::SparseDelegate
        | PropertyKind::Other(_) => Err(format!(
            "{} properties are not supported for writes in M3",
            property.kind
        )),
    }
}

/// Write a property value, including the layout-aware `FText` round-trip.
pub fn write_property_value_with_layout(
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    layouts: &Layouts,
    base: usize,
    property: &Property,
    value: &Value,
) -> Result<(), String> {
    let size =
        (property.element_size.max(0) as usize).saturating_mul(property.array_dim.max(0) as usize);
    if property.kind == PropertyKind::Text {
        let bytes = match value {
            Value::Text(text) => ops
                .string_to_text(layouts, memory, text)
                .ok_or_else(|| "Conv_StringToText failed".to_string())?,
            Value::TextRaw(bytes) => {
                // Never copy a borrowed/raw FText into a property slot: the
                // engine would later release both copies.  Render it and create
                // a fresh owned FText instead.
                let rendered = ops
                    .text_to_string(layouts, memory, bytes)
                    .ok_or_else(|| "Conv_TextToString failed for FText write".to_string())?;
                ops.string_to_text(layouts, memory, &rendered)
                    .ok_or_else(|| "Conv_StringToText failed".to_string())?
            }
            _ => {
                return Err(format!(
                    "{value:?} does not fit {} property {}",
                    property.kind, property.name
                ))
            }
        };
        if bytes.len() > size {
            return Err(format!(
                "{} is a {size}-byte FText but the engine returned {} bytes",
                property.name,
                bytes.len()
            ));
        }
        return write_bytes(memory, base, &bytes);
    }
    write_property_value(memory, ops, layouts, base, property, value)
}

impl<M: Memory, S: NameSource> Reflection<'_, M, S> {
    /// Write `value` to the property `name` of `object`.
    ///
    /// The property is searched in the object's class and every super class.
    /// The `FFieldClass` name is checked as a raw integer `FName` against
    /// `ops.find_name(kind.class_name())` before any byte is written.
    pub fn set_property(
        &mut self,
        object: ObjPtr,
        name: &str,
        value: &Value,
        ops: &dyn EngineOps,
    ) -> Result<(), String> {
        let class = self
            .class(object)
            .ok_or_else(|| format!("cannot read the class of {object}"))?;
        let property = self.find_property(class, name).ok_or_else(|| {
            format!(
                "property {name:?} not found on {}",
                self.class_name(object).unwrap_or_else(|| "?".to_string())
            )
        })?;

        let expected = ops.find_name(property.kind.class_name()).ok_or_else(|| {
            format!(
                "cannot resolve the FName for property class {}",
                property.kind
            )
        })?;
        if property.class_key != expected {
            return Err(format!(
                "property {name:?} has field class {:#x}/{} but {} was expected",
                property.class_key.0, property.class_key.1, property.kind
            ));
        }

        let base = object
            .raw()
            .checked_add(property.offset as usize)
            .ok_or_else(|| "property address overflows".to_string())?;
        let size = (property.element_size.max(0) as usize)
            .saturating_mul(property.array_dim.max(0) as usize);
        if size == 0 {
            return Err(format!("property {name:?} has no storage"));
        }

        let layouts = self
            .layouts()
            .ok_or_else(|| "layout calibration missing".to_string())?;
        write_property_value_with_layout(
            self.array().memory(),
            ops,
            layouts,
            base,
            &property,
            value,
        )
    }
}
