//! Reflection dump: readable per-package JSON plus an offline `.usmap` mapping.
//!
//! The walk is deliberately read-only and best-effort.  It is a debug tool, so
//! a missing property type degrades to `Unknown`/`ByteProperty` instead of
//! aborting the whole dump.  Binary output follows the public usmap format
//! (version 0 or uncompressed version 1); version 0 is the default because
//! every known consumer accepts it and it has no package-version header.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use pndm_scan::layout::{read_ptr, read_u32, read_u64, Memory};

use crate::call::CPF_RETURN_PARM;
use crate::names::NameSource;
use crate::objects::ObjPtr;
use crate::properties::{Property, PropertyKind, Value};
use crate::reflect::Reflection;

/// usmap magic (`0x30C4`), little-endian on disk.
pub const USMAP_MAGIC: u16 = 0x30C4;
/// Original usmap format.
pub const USMAP_VERSION_INITIAL: u8 = 0;
/// Package-versioning header; written with `HasVersioning = false`.
pub const USMAP_VERSION_PACKAGE: u8 = 1;

const MAX_DUMP_PROPERTIES: usize = 4096;
const MAX_DUMP_FUNCTIONS: usize = 4096;
const MAX_DUMP_ENUM_ENTRIES: usize = 65535;
const MAX_INSPECT_PROPERTIES: usize = 256;
const MAX_INSPECT_DEPTH: usize = 8;

// ---------------------------------------------------------------------------
// Data model
// ---------------------------------------------------------------------------

/// Every package selected by a dump.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ReflectionDump {
    pub packages: Vec<PackageDump>,
}

/// Reflection records that share one top-level package path.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PackageDump {
    pub name: String,
    pub classes: Vec<StructDump>,
    pub structs: Vec<StructDump>,
    pub enums: Vec<EnumDump>,
}

/// A `UClass` or `UScriptStruct`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StructDump {
    pub name: String,
    pub path: String,
    /// `"class"` or `"struct"`.
    pub kind: String,
    pub super_name: Option<String>,
    /// Own properties (follow `super` for inherited ones).
    pub properties: Vec<PropertyDump>,
    pub functions: Vec<FunctionDump>,
}

/// A property plus the recursive type tree used by usmap.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PropertyDump {
    pub name: String,
    /// Engine `FProperty` class, for example `ArrayProperty`.
    pub kind: String,
    pub offset: u32,
    pub size: i32,
    pub array_dim: i32,
    pub flags: u64,
    pub type_: TypeDump,
}

/// One node of a usmap property type tree.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TypeDump {
    /// usmap type name, for example `StructProperty`.
    pub kind: String,
    pub inner: Option<Box<TypeDump>>,
    pub value: Option<Box<TypeDump>>,
    pub struct_name: Option<String>,
    pub enum_name: Option<String>,
}

/// A `UFunction` with its parameter schema.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FunctionDump {
    pub name: String,
    pub flags: u32,
    pub num_parms: u8,
    pub parms_size: u16,
    pub params: Vec<PropertyDump>,
    pub return_value: Option<PropertyDump>,
}

/// A `UEnum` and its explicit values.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct EnumDump {
    pub name: String,
    pub path: String,
    pub values: Vec<EnumEntry>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct EnumEntry {
    pub name: String,
    pub value: i64,
}

impl TypeDump {
    pub fn simple(kind: &str) -> Self {
        Self {
            kind: kind.to_string(),
            ..Self::default()
        }
    }

    pub fn unknown() -> Self {
        Self::simple("Unknown")
    }
}

// ---------------------------------------------------------------------------
// Gathering
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ObjectKind {
    Class,
    Struct,
    Enum,
}

fn classify(class_name: &str) -> Option<ObjectKind> {
    // A class object's own class is a meta class (`Class`,
    // `BlueprintGeneratedClass`, `WidgetBlueprintGeneratedClass`, ...).
    if class_name == "Enum" || class_name.ends_with("Enum") {
        Some(ObjectKind::Enum)
    } else if class_name == "Class" || class_name.ends_with("Class") {
        Some(ObjectKind::Class)
    } else if class_name == "Struct"
        || class_name == "ScriptStruct"
        || class_name.ends_with("Struct")
    {
        Some(ObjectKind::Struct)
    } else {
        None
    }
}

fn normalize_filter(filter: Option<&str>) -> Option<String> {
    filter
        .map(str::trim)
        .map(|value| value.trim_end_matches('/').trim_end_matches('.'))
        .filter(|value| !value.is_empty())
        .map(str::to_string)
}

fn matches_filter(package: &str, filter: Option<&str>) -> bool {
    let Some(filter) = filter else {
        return true;
    };
    package == filter
        || package.starts_with(&format!("{filter}/"))
        || package.starts_with(&format!("{filter}."))
}

fn package_name<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    object: ObjPtr,
) -> Option<String> {
    let mut current = object;
    let mut last = object;
    for _ in 0..1024 {
        match reflection.outer(current) {
            Some(outer) if outer.raw() != 0 => {
                last = outer;
                current = outer;
            }
            _ => break,
        }
    }
    reflection.path_name(last)
}

fn super_struct<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    object: ObjPtr,
) -> Option<ObjPtr> {
    let layouts = *reflection.layouts()?;
    let address = object
        .raw()
        .checked_add(layouts.ustruct.super_struct as usize)?;
    let memory = reflection.array().memory();
    read_ptr(memory, address)
        .filter(|value| *value != 0)
        .map(ObjPtr::from_raw)
}

fn read_object_name<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    address: usize,
) -> Option<String> {
    if address == 0 {
        return None;
    }
    reflection.name(ObjPtr::from_raw(address))
}

fn is_enum_object<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    address: usize,
) -> bool {
    if address == 0 {
        return false;
    }
    reflection
        .class_name(ObjPtr::from_raw(address))
        .is_some_and(|name| name == "Enum" || name.ends_with("Enum"))
}

/// Candidate property-address ranges are scanned because UE 5.8 calibration
/// only models `FArrayProperty::Inner`; the enum payload sits in the same
/// class-specific window.
fn enum_payload_candidates<M: Memory, S: NameSource>(
    reflection: &Reflection<'_, M, S>,
    property: &Property,
) -> Vec<(usize, usize)> {
    let Some(layouts) = reflection.layouts() else {
        return Vec::new();
    };
    let anchor = if layouts.fproperty.array_inner != 0 {
        layouts.fproperty.array_inner as usize
    } else {
        0x68
    };
    let memory = reflection.array().memory();
    let mut out = Vec::new();
    for offset in (anchor..=anchor.saturating_add(0x40)).step_by(8) {
        let Some(address) = property.address.checked_add(offset) else {
            continue;
        };
        let first = read_ptr(memory, address).unwrap_or(0);
        let second = read_ptr(memory, address.checked_add(8).unwrap_or(0)).unwrap_or(0);
        if first != 0 || second != 0 {
            out.push((first, second));
        }
    }
    out
}

fn enum_property_parts<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    property: &Property,
) -> Option<(Option<Property>, Option<String>)> {
    for (first, second) in enum_payload_candidates(reflection, property) {
        // FEnumProperty: UnderlyingProp followed by Enum.
        if is_enum_object(reflection, second) {
            let underlying = reflection.property_at(first);
            let name = read_object_name(reflection, second);
            return Some((underlying, name));
        }
        // Some builds place the enum first (or a byte property only has the
        // enum pointer).  Accept either order.
        if is_enum_object(reflection, first) {
            let underlying = reflection.property_at(second);
            let name = read_object_name(reflection, first);
            return Some((underlying, name));
        }
    }
    None
}

fn struct_type_name<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    property: &Property,
) -> Option<String> {
    let layouts = *reflection.layouts()?;
    if layouts.fproperty.struct_property_struct == 0 {
        return None;
    }
    let address = property
        .address
        .checked_add(layouts.fproperty.struct_property_struct as usize)?;
    let target = read_ptr(reflection.array().memory(), address).filter(|value| *value != 0)?;
    read_object_name(reflection, target)
}

fn property_type<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    property: &Property,
    depth: usize,
) -> TypeDump {
    if depth > 8 {
        return TypeDump::unknown();
    }

    match property.kind {
        PropertyKind::Bool => TypeDump::simple("BoolProperty"),
        PropertyKind::Int8 => TypeDump::simple("Int8Property"),
        PropertyKind::Int16 => TypeDump::simple("Int16Property"),
        PropertyKind::Int32 => TypeDump::simple("IntProperty"),
        PropertyKind::Int64 => TypeDump::simple("Int64Property"),
        PropertyKind::UInt16 => TypeDump::simple("UInt16Property"),
        PropertyKind::UInt32 => TypeDump::simple("UInt32Property"),
        PropertyKind::UInt64 => TypeDump::simple("UInt64Property"),
        PropertyKind::Float => TypeDump::simple("FloatProperty"),
        PropertyKind::Double => TypeDump::simple("DoubleProperty"),
        PropertyKind::Byte => {
            if let Some((_, Some(enum_name))) = enum_property_parts(reflection, property) {
                TypeDump {
                    kind: "EnumProperty".to_string(),
                    inner: Some(Box::new(TypeDump::simple("ByteProperty"))),
                    enum_name: Some(enum_name),
                    ..TypeDump::default()
                }
            } else {
                TypeDump::simple("ByteProperty")
            }
        }
        PropertyKind::Enum => {
            let (underlying, enum_name) =
                enum_property_parts(reflection, property).unwrap_or((None, None));
            let Some(enum_name) = enum_name else {
                return TypeDump::simple("ByteProperty");
            };
            let inner = underlying
                .as_ref()
                .map(|underlying| property_type(reflection, underlying, depth + 1))
                .unwrap_or_else(|| TypeDump::simple("ByteProperty"));
            TypeDump {
                kind: "EnumProperty".to_string(),
                inner: Some(Box::new(inner)),
                enum_name: Some(enum_name),
                ..TypeDump::default()
            }
        }
        PropertyKind::Name => TypeDump::simple("NameProperty"),
        PropertyKind::Str => TypeDump::simple("StrProperty"),
        PropertyKind::Text => TypeDump::simple("TextProperty"),
        PropertyKind::Object => TypeDump::simple("ObjectProperty"),
        PropertyKind::Class => TypeDump::simple("ObjectProperty"),
        PropertyKind::WeakObject => TypeDump::simple("WeakObjectProperty"),
        PropertyKind::SoftObject => TypeDump::simple("SoftObjectProperty"),
        PropertyKind::Struct => TypeDump {
            kind: "StructProperty".to_string(),
            struct_name: struct_type_name(reflection, property),
            ..TypeDump::default()
        },
        PropertyKind::Array => {
            let inner = array_inner_property(reflection, property)
                .map(|inner| Box::new(property_type(reflection, &inner, depth + 1)))
                .unwrap_or_else(|| Box::new(TypeDump::unknown()));
            TypeDump {
                kind: "ArrayProperty".to_string(),
                inner: Some(inner),
                ..TypeDump::default()
            }
        }
        PropertyKind::Set => {
            let inner = reflection
                .set_property_layout(property)
                .ok()
                .map(|layout| Box::new(property_type(reflection, &layout.element, depth + 1)))
                .unwrap_or_else(|| Box::new(TypeDump::unknown()));
            TypeDump {
                kind: "SetProperty".to_string(),
                inner: Some(inner),
                ..TypeDump::default()
            }
        }
        PropertyKind::Map => match reflection.map_property_layout(property) {
            Ok(layout) => TypeDump {
                kind: "MapProperty".to_string(),
                inner: Some(Box::new(property_type(reflection, &layout.key, depth + 1))),
                value: Some(Box::new(property_type(
                    reflection,
                    &layout.value,
                    depth + 1,
                ))),
                ..TypeDump::default()
            },
            Err(_) => TypeDump {
                kind: "MapProperty".to_string(),
                inner: Some(Box::new(TypeDump::unknown())),
                value: Some(Box::new(TypeDump::unknown())),
                ..TypeDump::default()
            },
        },
        PropertyKind::Delegate => TypeDump::simple("DelegateProperty"),
        PropertyKind::MulticastDelegate | PropertyKind::SparseDelegate => {
            TypeDump::simple("MulticastDelegateProperty")
        }
        PropertyKind::Other(ref name) => match name.as_str() {
            "DelegateProperty" => TypeDump::simple("DelegateProperty"),
            "MulticastDelegateProperty"
            | "MulticastInlineDelegateProperty"
            | "MulticastSparseDelegateProperty" => TypeDump::simple("MulticastDelegateProperty"),
            "InterfaceProperty" => TypeDump::simple("InterfaceProperty"),
            "FieldPathProperty" => TypeDump::simple("FieldPathProperty"),
            "OptionalProperty" => TypeDump::simple("OptionalProperty"),
            "LazyObjectProperty" => TypeDump::simple("LazyObjectProperty"),
            "AssetObjectProperty" => TypeDump::simple("AssetObjectProperty"),
            "SoftClassProperty" => TypeDump::simple("SoftObjectProperty"),
            "Utf8StrProperty" => TypeDump::simple("Utf8StrProperty"),
            "AnsiStrProperty" => TypeDump::simple("AnsiStrProperty"),
            _ => TypeDump::unknown(),
        },
    }
}

fn array_inner_property<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    property: &Property,
) -> Option<Property> {
    let layouts = *reflection.layouts()?;
    if layouts.fproperty.array_inner == 0 {
        return None;
    }
    let address = property
        .address
        .checked_add(layouts.fproperty.array_inner as usize)?;
    let target = read_ptr(reflection.array().memory(), address).filter(|value| *value != 0)?;
    reflection.property_at(target)
}

fn property_dump<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    property: &Property,
) -> PropertyDump {
    PropertyDump {
        name: property.name.clone(),
        kind: property.kind.class_name().to_string(),
        offset: property.offset,
        size: property.element_size,
        array_dim: property.array_dim,
        flags: property.flags,
        type_: property_type(reflection, property, 0),
    }
}

fn function_dump<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    function: &crate::reflect::FunctionInfo,
) -> FunctionDump {
    let object = ObjPtr::from_raw(function.address);
    let mut params = Vec::new();
    let mut return_value = None;
    for property in reflection.own_properties(object) {
        if property.flags & CPF_RETURN_PARM != 0 {
            return_value = Some(property_dump(reflection, &property));
        } else {
            params.push(property_dump(reflection, &property));
        }
    }
    FunctionDump {
        name: function.name.clone(),
        flags: function.flags,
        num_parms: function.num_parms,
        parms_size: function.parms_size,
        params,
        return_value,
    }
}

fn strip_enum_prefix(name: &str) -> &str {
    name.rsplit("::").next().unwrap_or(name)
}

/// Read the `TArray<TPair<FName,int64>>` of a `UEnum`.
///
/// The exact `UEnum` member offset is not part of the calibrated layout, so a
/// bounded window is scanned for a plausible array.  A candidate must resolve
/// every sampled entry through the live `FName` cache.
fn read_enum_values<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    enum_object: ObjPtr,
) -> Vec<EnumEntry> {
    let candidates = {
        let memory = reflection.array().memory();
        let mut out = Vec::new();
        for offset in (0x30..=0x200).step_by(8) {
            let Some(base) = enum_object.raw().checked_add(offset) else {
                continue;
            };
            let Some(data) = read_ptr(memory, base) else {
                continue;
            };
            let Some(len) = read_u32(memory, base.saturating_add(8)) else {
                continue;
            };
            let Some(max) = read_u32(memory, base.saturating_add(12)) else {
                continue;
            };
            if data >= 0x1_0000 && len > 0 && len <= max && max <= MAX_DUMP_ENUM_ENTRIES as u32 {
                out.push((data, len as usize));
            }
        }
        out
    };

    let mut best: Option<Vec<EnumEntry>> = None;
    let mut best_score = 0usize;
    for (data, len) in candidates {
        let count = len.min(MAX_DUMP_ENUM_ENTRIES);
        let raw = {
            let memory = reflection.array().memory();
            let mut entries = Vec::with_capacity(count);
            for index in 0..count {
                let Some(address) = data.checked_add(index.saturating_mul(16)) else {
                    break;
                };
                let Some(comparison) = read_u32(memory, address) else {
                    break;
                };
                let Some(number) = read_u32(memory, address.saturating_add(4)) else {
                    break;
                };
                let value = read_u64(memory, address.saturating_add(8))
                    .map(|value| value as i64)
                    .unwrap_or(0);
                entries.push((comparison, number, value));
            }
            entries
        };
        if raw.len() != count {
            continue;
        }
        // Real enumerators are plain names (Number 0) with a non-zero index and a small value.  A
        // wrongly guessed array must be rejected here: handing its garbage indices to the engine's
        // name lookup can fault inside the engine, which a Rust guard cannot catch.
        let plausible = raw.iter().all(|(comparison, number, value)| {
            *comparison != 0 && *number == 0 && value.unsigned_abs() <= u64::from(u32::MAX)
        });
        if !plausible {
            continue;
        }

        let mut values = Vec::with_capacity(count);
        let mut score = 0usize;
        for (comparison, number, value) in raw {
            if let Some(name) = reflection.names_mut().name(comparison, number) {
                if !name.is_empty() {
                    score += 1;
                    values.push(EnumEntry {
                        name: strip_enum_prefix(&name).to_string(),
                        value,
                    });
                }
            }
        }
        if score == count && score > best_score {
            best_score = score;
            best = Some(values);
        }
    }
    best.unwrap_or_default()
}

fn struct_dump<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    object: ObjPtr,
    kind: &str,
) -> Option<StructDump> {
    let name = reflection.name(object)?;
    let path = reflection.path_name(object)?;
    let super_name =
        super_struct(reflection, object).and_then(|super_object| reflection.name(super_object));
    let properties = reflection
        .own_properties(object)
        .into_iter()
        .take(MAX_DUMP_PROPERTIES)
        .map(|property| property_dump(reflection, &property))
        .collect();
    let functions = reflection
        .own_functions_limited(object, MAX_DUMP_FUNCTIONS)
        .iter()
        .map(|function| function_dump(reflection, function))
        .collect();
    Some(StructDump {
        name,
        path,
        kind: kind.to_string(),
        super_name,
        properties,
        functions,
    })
}

fn enum_dump<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    object: ObjPtr,
) -> Option<EnumDump> {
    let name = reflection.name(object)?;
    let path = reflection.path_name(object)?;
    let values = read_enum_values(reflection, object);
    Some(EnumDump { name, path, values })
}

/// Optional sink for per-object progress lines (`kind name`), set by the host while a dump runs so a
/// crash inside the engine leaves the offending object as the last line of the log.
static PROGRESS_SINK: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// Install (or clear with `None`) the dump progress sink.
pub fn set_progress_sink(sink: Option<fn(&str)>) {
    PROGRESS_SINK.store(
        sink.map_or(0, |f| f as usize),
        std::sync::atomic::Ordering::Release,
    );
}

fn progress(text: &str) {
    let raw = PROGRESS_SINK.load(std::sync::atomic::Ordering::Acquire);
    if raw != 0 {
        // SAFETY: only `set_progress_sink` stores into the cell, and it stores `fn(&str)` pointers.
        let sink: fn(&str) = unsafe { core::mem::transmute(raw) };
        sink(text);
    }
}

/// Walk the live object array and collect every selected class/struct/enum.
///
/// The filter is a package prefix such as `/Script/Bacchus` or `/Game/Bacchus`.
/// An empty/`nil` filter selects every package.
pub fn gather_reflection<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    filter: Option<&str>,
) -> ReflectionDump {
    let filter = normalize_filter(filter);
    let filter = filter.as_deref();
    let mut packages: BTreeMap<String, PackageDump> = BTreeMap::new();
    let mut seen = HashSet::new();
    let count = reflection.count();

    for index in 0..count {
        progress(&format!("dump idx {index}/{count} get"));
        let Some(object) = reflection.get(index) else {
            continue;
        };
        progress(&format!("dump idx {index} obj {:#x} flags/class", object.raw()));
        if !seen.insert(object.raw()) {
            continue;
        }
        // The pass can take seconds; an object that is being destroyed or collected may already
        // have torn down the property chain we are about to read.
        if reflection
            .array()
            .flags(object)
            .is_some_and(crate::objects::flags_mark_garbage)
        {
            continue;
        }
        let Some(class_name) = reflection.class_name(object) else {
            continue;
        };
        let Some(kind) = classify(&class_name) else {
            continue;
        };
        progress(&format!("dump idx {index} {class_name} {:#x} package", object.raw()));
        let Some(package) = package_name(reflection, object) else {
            continue;
        };
        if !matches_filter(&package, filter) {
            continue;
        }
        progress(&format!("dump idx {index} {class_name} {:#x} body {package}", object.raw()));

        let entry = packages
            .entry(package.clone())
            .or_insert_with(|| PackageDump {
                name: package,
                ..PackageDump::default()
            });

        match kind {
            ObjectKind::Class => {
                if let Some(dump) = struct_dump(reflection, object, "class") {
                    entry.classes.push(dump);
                }
            }
            ObjectKind::Struct => {
                if let Some(dump) = struct_dump(reflection, object, "struct") {
                    entry.structs.push(dump);
                }
            }
            ObjectKind::Enum => {
                if let Some(dump) = enum_dump(reflection, object) {
                    entry.enums.push(dump);
                }
            }
        }
    }

    let mut packages = packages.into_values().collect::<Vec<_>>();
    for package in &mut packages {
        package
            .classes
            .sort_by(|left, right| left.name.cmp(&right.name));
        package
            .structs
            .sort_by(|left, right| left.name.cmp(&right.name));
        package
            .enums
            .sort_by(|left, right| left.name.cmp(&right.name));
    }
    packages.sort_by(|left, right| left.name.cmp(&right.name));
    ReflectionDump { packages }
}

// ---------------------------------------------------------------------------
// Inspect / functions
// ---------------------------------------------------------------------------

fn format_value(value: &Value, depth: usize) -> String {
    match value {
        Value::Struct(fields) => {
            if depth == 0 {
                return "{...}".to_string();
            }
            let mut out = String::from("{ ");
            for (index, (name, value)) in fields.iter().take(32).enumerate() {
                if index > 0 {
                    out.push_str(", ");
                }
                let _ = write!(out, "{name}={}", format_value(value, depth - 1));
            }
            if fields.len() > 32 {
                out.push_str(", ...");
            }
            out.push_str(" }");
            out
        }
        Value::Array { len, elements } => {
            let mut out = format!("Array(len={len}, [");
            for (index, value) in elements.iter().enumerate() {
                if index > 0 {
                    out.push_str(", ");
                }
                out.push_str(&format_value(value, depth.saturating_sub(1)));
            }
            out.push_str("])");
            out
        }
        Value::Object {
            class_name, name, ..
        } => format!(
            "Object(class={}, name={})",
            class_name.as_deref().unwrap_or("?"),
            name.as_deref().unwrap_or("?")
        ),
        Value::Text(value) => format!("Text({value:?})"),
        Value::Str(value) => format!("{value:?}"),
        Value::Name(value) => format!("Name({value:?})"),
        Value::Raw(bytes) => format!("Raw({} bytes)", bytes.len()),
        Value::Unsupported { kind } => format!("Unsupported({kind})"),
        other => other.to_string(),
    }
}

/// Render a bounded, human-readable object property list.
pub fn inspect_object<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    object: ObjPtr,
    depth: usize,
) -> String {
    let depth = depth.min(MAX_INSPECT_DEPTH);
    let header = reflection
        .full_name(object)
        .unwrap_or_else(|| format!("UObject@{:#x}", object.raw()));
    let mut out = String::new();
    let _ = writeln!(out, "{header}");
    let class = reflection.class(object);
    let properties = class
        .map(|class| reflection.properties(class))
        .unwrap_or_default();
    for (index, property) in properties.iter().take(MAX_INSPECT_PROPERTIES).enumerate() {
        let value = reflection.read_value(object, property);
        let rendered = format_value(&value, depth);
        let rendered = if rendered.len() > 2048 {
            format!("{}...", &rendered[..2048])
        } else {
            rendered
        };
        let _ = writeln!(
            out,
            "  {:<32} {:<18} @0x{:04x} = {}",
            property.name,
            property.kind.class_name(),
            property.offset,
            rendered
        );
        if index + 1 == MAX_INSPECT_PROPERTIES && properties.len() > MAX_INSPECT_PROPERTIES {
            let _ = writeln!(
                out,
                "  ... {} more properties",
                properties.len() - MAX_INSPECT_PROPERTIES
            );
        }
    }
    if properties.is_empty() {
        out.push_str("  (no properties)\n");
    }
    out
}

/// Function names on `object`'s class and its super chain, sorted and unique.
pub fn object_functions<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    object: ObjPtr,
) -> Vec<String> {
    // Accept both instances and class objects: for a UClass, list its own
    // functions instead of the functions of its meta class.
    let object_is_class = reflection
        .class_name(object)
        .is_some_and(|name| name == "Class" || name.ends_with("Class"));
    let mut class = if object_is_class {
        Some(object)
    } else {
        reflection.class(object)
    };
    let mut seen_classes = HashSet::new();
    let mut names = BTreeSet::new();
    for _ in 0..64 {
        let Some(current) = class else {
            break;
        };
        if !seen_classes.insert(current.raw()) {
            break;
        }
        for function in reflection.own_functions_limited(current, MAX_DUMP_FUNCTIONS) {
            names.insert(function.name);
        }
        class = super_struct(reflection, current);
    }
    names.into_iter().collect()
}

// ---------------------------------------------------------------------------
// JSON
// ---------------------------------------------------------------------------

fn json_escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if ch < ' ' => {
                let _ = write!(out, "\\u{:04x}", ch as u32);
            }
            ch => out.push(ch),
        }
    }
    out
}

fn json_str(value: &str) -> String {
    format!("\"{}\"", json_escape(value))
}

fn json_opt(value: Option<&str>) -> String {
    value.map(json_str).unwrap_or_else(|| "null".to_string())
}

fn type_json(type_: &TypeDump) -> String {
    format!(
        "{{\"kind\":{},\"inner\":{},\"value\":{},\"struct\":{},\"enum\":{}}}",
        json_str(&type_.kind),
        type_
            .inner
            .as_deref()
            .map(type_json)
            .unwrap_or_else(|| "null".to_string()),
        type_
            .value
            .as_deref()
            .map(type_json)
            .unwrap_or_else(|| "null".to_string()),
        json_opt(type_.struct_name.as_deref()),
        json_opt(type_.enum_name.as_deref())
    )
}

fn property_json(property: &PropertyDump, indent: &str) -> String {
    let child = format!("{indent}  ");
    let inner = property
        .type_
        .inner
        .as_deref()
        .map(type_json)
        .unwrap_or_else(|| "null".to_string());
    let value = property
        .type_
        .value
        .as_deref()
        .map(type_json)
        .unwrap_or_else(|| "null".to_string());
    let key = if property.type_.kind == "MapProperty" { inner.clone() } else { "null".to_string() };
    format!(
        concat!(
            "{{\n",
            "{child}\"name\":{name},\n",
            "{child}\"kind\":{kind},\n",
            "{child}\"offset\":{offset},\n",
            "{child}\"offset_hex\":{offset_hex},\n",
            "{child}\"size\":{size},\n",
            "{child}\"array_dim\":{array_dim},\n",
            "{child}\"flags\":{flags},\n",
            "{child}\"flags_hex\":{flags_hex},\n",
            "{child}\"inner\":{inner},\n",
            "{child}\"key\":{key},\n",
            "{child}\"value\":{value},\n",
            "{child}\"struct\":{struct_name},\n",
            "{child}\"enum\":{enum_name},\n",
            "{child}\"type\":{type_json}\n",
            "{indent}}}"
        ),
        indent = indent,
        child = child,
        name = json_str(&property.name),
        kind = json_str(&property.kind),
        offset = property.offset,
        offset_hex = json_str(&format!("0x{:x}", property.offset)),
        size = property.size,
        array_dim = property.array_dim,
        flags = property.flags,
        flags_hex = json_str(&format!("0x{:x}", property.flags)),
        inner = inner,
        key = key,
        value = value,
        struct_name = json_opt(property.type_.struct_name.as_deref()),
        enum_name = json_opt(property.type_.enum_name.as_deref()),
        type_json = type_json(&property.type_),
    )
}

fn property_list_json(properties: &[PropertyDump], indent: &str) -> String {
    if properties.is_empty() {
        return "[]".to_string();
    }
    let child = format!("{indent}  ");
    let mut out = String::from("[\n");
    for (index, property) in properties.iter().enumerate() {
        out.push_str(&property_json(property, &child));
        if index + 1 != properties.len() {
            out.push(',');
        }
        out.push('\n');
    }
    out.push_str(indent);
    out.push(']');
    out
}

fn function_json(function: &FunctionDump, indent: &str) -> String {
    let child = format!("{indent}  ");
    format!(
        concat!(
            "{{\n",
            "{child}\"name\":{name},\n",
            "{child}\"flags\":{flags},\n",
            "{child}\"flags_hex\":{flags_hex},\n",
            "{child}\"num_parms\":{num_parms},\n",
            "{child}\"parms_size\":{parms_size},\n",
            "{child}\"params\":{params},\n",
            "{child}\"return\":{return_value}\n",
            "{indent}}}"
        ),
        indent = indent,
        child = child,
        name = json_str(&function.name),
        flags = function.flags,
        flags_hex = json_str(&format!("0x{:x}", function.flags)),
        num_parms = function.num_parms,
        parms_size = function.parms_size,
        params = property_list_json(&function.params, &child),
        return_value = function
            .return_value
            .as_ref()
            .map(|property| property_json(property, &child))
            .unwrap_or_else(|| "null".to_string()),
    )
}

fn function_list_json(functions: &[FunctionDump], indent: &str) -> String {
    if functions.is_empty() {
        return "[]".to_string();
    }
    let child = format!("{indent}  ");
    let mut out = String::from("[\n");
    for (index, function) in functions.iter().enumerate() {
        out.push_str(&function_json(function, &child));
        if index + 1 != functions.len() {
            out.push(',');
        }
        out.push('\n');
    }
    out.push_str(indent);
    out.push(']');
    out
}

fn struct_json(structure: &StructDump, indent: &str) -> String {
    let child = format!("{indent}  ");
    format!(
        concat!(
            "{{\n",
            "{child}\"name\":{name},\n",
            "{child}\"path\":{path},\n",
            "{child}\"kind\":{kind},\n",
            "{child}\"super\":{super_name},\n",
            "{child}\"properties\":{properties},\n",
            "{child}\"functions\":{functions}\n",
            "{indent}}}"
        ),
        indent = indent,
        child = child,
        name = json_str(&structure.name),
        path = json_str(&structure.path),
        kind = json_str(&structure.kind),
        super_name = json_opt(structure.super_name.as_deref()),
        properties = property_list_json(&structure.properties, &child),
        functions = function_list_json(&structure.functions, &child),
    )
}

fn struct_list_json(structures: &[StructDump], indent: &str) -> String {
    if structures.is_empty() {
        return "[]".to_string();
    }
    let child = format!("{indent}  ");
    let mut out = String::from("[\n");
    for (index, structure) in structures.iter().enumerate() {
        out.push_str(&struct_json(structure, &child));
        if index + 1 != structures.len() {
            out.push(',');
        }
        out.push('\n');
    }
    out.push_str(indent);
    out.push(']');
    out
}

fn enum_json(enumeration: &EnumDump, indent: &str) -> String {
    let child = format!("{indent}  ");
    let mut values = String::from("{\n");
    for (index, entry) in enumeration.values.iter().enumerate() {
        values.push_str(&format!(
            "{child}  {}: {}",
            json_str(&entry.name),
            entry.value
        ));
        if index + 1 != enumeration.values.len() {
            values.push(',');
        }
        values.push('\n');
    }
    values.push_str(&child);
    values.push('}');
    format!(
        concat!(
            "{{\n",
            "{child}\"name\":{name},\n",
            "{child}\"path\":{path},\n",
            "{child}\"values\":{values}\n",
            "{indent}}}"
        ),
        indent = indent,
        child = child,
        name = json_str(&enumeration.name),
        path = json_str(&enumeration.path),
        values = values,
    )
}

fn enum_list_json(enums: &[EnumDump], indent: &str) -> String {
    if enums.is_empty() {
        return "[]".to_string();
    }
    let child = format!("{indent}  ");
    let mut out = String::from("[\n");
    for (index, enumeration) in enums.iter().enumerate() {
        out.push_str(&enum_json(enumeration, &child));
        if index + 1 != enums.len() {
            out.push(',');
        }
        out.push('\n');
    }
    out.push_str(indent);
    out.push(']');
    out
}

/// Serialize one package to the readable JSON shape written by `DumpReflection`.
pub fn package_json(package: &PackageDump) -> String {
    format!(
        concat!(
            "{{\n",
            "  \"package\": {package},\n",
            "  \"classes\": {classes},\n",
            "  \"structs\": {structs},\n",
            "  \"enums\": {enums}\n",
            "}}\n"
        ),
        package = json_str(&package.name),
        classes = struct_list_json(&package.classes, "  "),
        structs = struct_list_json(&package.structs, "  "),
        enums = enum_list_json(&package.enums, "  "),
    )
}

// ---------------------------------------------------------------------------
// usmap
// ---------------------------------------------------------------------------

fn usmap_type_code(kind: &str) -> u8 {
    match kind {
        "ByteProperty" => 0,
        "BoolProperty" => 1,
        "IntProperty" => 2,
        "FloatProperty" => 3,
        "ObjectProperty" => 4,
        "NameProperty" => 5,
        "DelegateProperty" => 6,
        "DoubleProperty" => 7,
        "ArrayProperty" => 8,
        "StructProperty" => 9,
        "StrProperty" => 10,
        "TextProperty" => 11,
        "InterfaceProperty" => 12,
        "MulticastDelegateProperty" => 13,
        "WeakObjectProperty" => 14,
        "LazyObjectProperty" => 15,
        "AssetObjectProperty" => 16,
        "SoftObjectProperty" => 17,
        "UInt64Property" => 18,
        "UInt32Property" => 19,
        "UInt16Property" => 20,
        "Int64Property" => 21,
        "Int16Property" => 22,
        "Int8Property" => 23,
        "MapProperty" => 24,
        "SetProperty" => 25,
        "EnumProperty" => 26,
        "FieldPathProperty" => 27,
        "OptionalProperty" => 28,
        "Utf8StrProperty" => 29,
        "AnsiStrProperty" => 30,
        "ClassProperty" => 31,
        "MulticastInlineDelegateProperty" => 32,
        "SoftClassProperty" => 33,
        _ => 0xff,
    }
}

fn collect_type_names(type_: &TypeDump, names: &mut BTreeSet<String>) {
    if type_.kind == "StructProperty" {
        names.insert(
            type_
                .struct_name
                .clone()
                .unwrap_or_else(|| "UnknownStruct".to_string()),
        );
    }
    if let Some(name) = &type_.enum_name {
        names.insert(name.clone());
    }
    if let Some(inner) = &type_.inner {
        collect_type_names(inner, names);
    }
    if let Some(value) = &type_.value {
        collect_type_names(value, names);
    }
}

fn collect_names(dump: &ReflectionDump) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    for package in &dump.packages {
        for structure in package.classes.iter().chain(package.structs.iter()) {
            names.insert(structure.name.clone());
            if let Some(super_name) = &structure.super_name {
                names.insert(super_name.clone());
            }
            for property in &structure.properties {
                names.insert(property.name.clone());
                collect_type_names(&property.type_, &mut names);
            }
        }
        for enumeration in &package.enums {
            names.insert(enumeration.name.clone());
            for entry in &enumeration.values {
                names.insert(entry.name.clone());
            }
        }
    }
    names
}

fn all_structs(dump: &ReflectionDump) -> BTreeMap<String, &StructDump> {
    let mut structures = BTreeMap::new();
    for package in &dump.packages {
        for structure in package.classes.iter().chain(package.structs.iter()) {
            structures
                .entry(structure.name.clone())
                .or_insert(structure);
        }
    }
    structures
}

fn all_enums(dump: &ReflectionDump) -> BTreeMap<String, &EnumDump> {
    let mut enums = BTreeMap::new();
    for package in &dump.packages {
        for enumeration in &package.enums {
            enums.entry(enumeration.name.clone()).or_insert(enumeration);
        }
    }
    enums
}

fn write_u16(out: &mut Vec<u8>, value: u16) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn write_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn write_i32(out: &mut Vec<u8>, value: i32) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn write_type(
    out: &mut Vec<u8>,
    type_: &TypeDump,
    names: &BTreeMap<String, i32>,
) -> Result<(), String> {
    // An enum without a resolved name would make the record unreadable; write
    // the underlying numeric storage instead so the rest of the map stays
    // usable.
    let kind = if type_.kind == "EnumProperty" && type_.enum_name.is_none() {
        type_
            .inner
            .as_deref()
            .map(|inner| inner.kind.as_str())
            .unwrap_or("ByteProperty")
    } else {
        type_.kind.as_str()
    };
    out.push(usmap_type_code(kind));
    match kind {
        "EnumProperty" => {
            let inner = type_
                .inner
                .as_deref()
                .cloned()
                .unwrap_or_else(|| TypeDump::simple("ByteProperty"));
            write_type(out, &inner, names)?;
            let enum_name = type_
                .enum_name
                .as_deref()
                .ok_or_else(|| "EnumProperty without an enum name".to_string())?;
            let index = names
                .get(enum_name)
                .copied()
                .ok_or_else(|| format!("enum {enum_name:?} is missing from the name table"))?;
            write_i32(out, index);
        }
        "StructProperty" => {
            let struct_name = type_.struct_name.as_deref().unwrap_or("UnknownStruct");
            let index = names
                .get(struct_name)
                .copied()
                .ok_or_else(|| format!("struct {struct_name:?} is missing from the name table"))?;
            write_i32(out, index);
        }
        "ArrayProperty" | "SetProperty" | "OptionalProperty" => {
            if let Some(inner) = &type_.inner {
                write_type(out, inner, names)?;
            } else {
                write_type(out, &TypeDump::unknown(), names)?;
            }
        }
        "MapProperty" => {
            if let Some(inner) = &type_.inner {
                write_type(out, inner, names)?;
            } else {
                write_type(out, &TypeDump::unknown(), names)?;
            }
            if let Some(value) = &type_.value {
                write_type(out, value, names)?;
            } else {
                write_type(out, &TypeDump::unknown(), names)?;
            }
        }
        _ => {}
    }
    Ok(())
}

/// Encode a dump as a standard uncompressed `.usmap`.
///
/// Supported versions are 0 (initial) and 1 (package-version header with
/// `HasVersioning = false`).  Version 0 is used by [`write_dump`].
pub fn write_usmap(dump: &ReflectionDump, version: u8) -> Result<Vec<u8>, String> {
    if version != USMAP_VERSION_INITIAL && version != USMAP_VERSION_PACKAGE {
        return Err(format!("unsupported usmap version {version} (use 0 or 1)"));
    }
    let names = collect_names(dump);
    for name in &names {
        if name.len() > u8::MAX as usize {
            return Err(format!(
                "name {name:?} is {} bytes; usmap v0/v1 stores an 8-bit length",
                name.len()
            ));
        }
    }
    let mut name_index = BTreeMap::new();
    for (index, name) in names.iter().enumerate() {
        name_index.insert(name.clone(), index as i32);
    }

    let enums = all_enums(dump);
    let structures = all_structs(dump);

    let mut data = Vec::new();
    write_u32(&mut data, names.len() as u32);
    for name in &names {
        data.push(name.len() as u8);
        data.extend_from_slice(name.as_bytes());
    }

    write_u32(&mut data, enums.len() as u32);
    for (name, enumeration) in &enums {
        let index = name_index
            .get(name)
            .copied()
            .ok_or_else(|| format!("enum {name:?} is missing from the name table"))?;
        write_i32(&mut data, index);
        let count = enumeration.values.len().min(u8::MAX as usize);
        data.push(count as u8);
        for entry in enumeration.values.iter().take(count) {
            let entry_index = name_index.get(&entry.name).copied().ok_or_else(|| {
                format!("enum entry {:?} is missing from the name table", entry.name)
            })?;
            write_i32(&mut data, entry_index);
        }
    }

    write_u32(&mut data, structures.len() as u32);
    for (name, structure) in &structures {
        let index = name_index
            .get(name)
            .copied()
            .ok_or_else(|| format!("struct {name:?} is missing from the name table"))?;
        write_i32(&mut data, index);
        let super_index = structure
            .super_name
            .as_ref()
            .and_then(|super_name| name_index.get(super_name).copied())
            .unwrap_or(-1);
        write_i32(&mut data, super_index);

        let property_count = structure
            .properties
            .iter()
            .map(|property| property.array_dim.max(1) as u32)
            .sum::<u32>();
        let property_count = u16::try_from(property_count)
            .map_err(|_| format!("struct {name:?} has more than 65535 property slots"))?;
        let serializable_count = u16::try_from(structure.properties.len())
            .map_err(|_| format!("struct {name:?} has more than 65535 properties"))?;
        write_u16(&mut data, property_count);
        write_u16(&mut data, serializable_count);

        let mut slot = 0u16;
        for property in &structure.properties {
            write_u16(&mut data, slot);
            data.push(property.array_dim.clamp(1, u8::MAX as i32) as u8);
            let property_index = name_index.get(&property.name).copied().ok_or_else(|| {
                format!(
                    "property {:?} is missing from the name table",
                    property.name
                )
            })?;
            write_i32(&mut data, property_index);
            write_type(&mut data, &property.type_, &name_index)?;
            slot = slot.saturating_add(property.array_dim.max(1) as u16);
        }
    }

    let mut out = Vec::new();
    write_u16(&mut out, USMAP_MAGIC);
    out.push(version);
    if version >= USMAP_VERSION_PACKAGE {
        out.push(0); // HasVersioning = false; no package/custom-version block
    }
    out.push(0); // EUsmapCompressionMethod::None
    write_u32(&mut out, data.len() as u32);
    write_u32(&mut out, data.len() as u32);
    out.extend_from_slice(&data);
    Ok(out)
}

// ---------------------------------------------------------------------------
// File output
// ---------------------------------------------------------------------------

/// Counts and paths produced by [`write_dump`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WrittenDump {
    pub package_count: usize,
    pub class_count: usize,
    pub struct_count: usize,
    pub enum_count: usize,
    pub files: Vec<String>,
    pub usmap: String,
}

fn sanitize_filename(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    for ch in name.trim_matches('/').chars() {
        if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
            out.push(ch);
        } else {
            out.push('_');
        }
    }
    let out = out.trim_matches('_');
    if out.is_empty() {
        "package".to_string()
    } else {
        out.to_string()
    }
}

fn write_dump_dir(dump: &ReflectionDump, out_dir: &Path) -> Result<WrittenDump, String> {
    fs::create_dir_all(out_dir)
        .map_err(|error| format!("cannot create {}: {error}", out_dir.display()))?;
    let mut used = HashSet::new();
    let mut files = Vec::new();
    let mut class_count = 0;
    let mut struct_count = 0;
    let mut enum_count = 0;

    for package in &dump.packages {
        let base = sanitize_filename(&package.name);
        let mut candidate = base.clone();
        let mut suffix = 2;
        while !used.insert(candidate.clone()) {
            candidate = format!("{base}_{suffix}");
            suffix += 1;
        }
        let path = out_dir.join(format!("{candidate}.json"));
        fs::write(&path, package_json(package))
            .map_err(|error| format!("cannot write {}: {error}", path.display()))?;
        files.push(path.to_string_lossy().replace('\\', "/"));
        class_count += package.classes.len();
        struct_count += package.structs.len();
        enum_count += package.enums.len();
    }

    let usmap_path = out_dir.join("reflection.usmap");
    let usmap = write_usmap(dump, USMAP_VERSION_INITIAL)?;
    fs::write(&usmap_path, usmap)
        .map_err(|error| format!("cannot write {}: {error}", usmap_path.display()))?;

    Ok(WrittenDump {
        package_count: dump.packages.len(),
        class_count,
        struct_count,
        enum_count,
        files,
        usmap: usmap_path.to_string_lossy().replace('\\', "/"),
    })
}

/// Write an already-gathered dump to `out_dir` (useful for offline tooling and
/// tests that do not have live engine memory).
pub fn write_dump_records(dump: &ReflectionDump, out_dir: &Path) -> Result<WrittenDump, String> {
    write_dump_dir(dump, out_dir)
}

/// Gather, write one JSON per package and write `reflection.usmap`.
///
/// This runs on the game thread in the caller.  It never panics on unreadable
/// engine memory; individual records are simply skipped.
pub fn write_dump<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    out_dir: &Path,
    filter: Option<&str>,
) -> Result<WrittenDump, String> {
    let dump = gather_reflection(reflection, filter);
    write_dump_dir(&dump, out_dir)
}

/// Convenience for callers that already have a path string.
pub fn write_dump_to<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    out_dir: &str,
    filter: Option<&str>,
) -> Result<WrittenDump, String> {
    write_dump(reflection, Path::new(out_dir), filter)
}

/// Path helper shared by the live backend and tests.
pub fn usmap_path(out_dir: &Path) -> PathBuf {
    out_dir.join("reflection.usmap")
}
