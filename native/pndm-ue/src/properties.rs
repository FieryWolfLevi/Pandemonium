//! Read-only property descriptions and values.
//!
//! [`Reflection`](crate::Reflection) builds these from calibrated layouts and
//! reads values through guarded [`Memory`](pndm_scan::layout::Memory) access.
//! Nothing in this module writes game memory.

use std::collections::BTreeMap;
use std::fmt;

/// Maximum nesting for struct/array reads (cycle and size guard).
pub const MAX_VALUE_DEPTH: usize = 8;

/// Maximum array elements copied by [`Value::Array`].
pub const MAX_ARRAY_ELEMENTS: usize = 16;

/// Coarse property type derived from the `FFieldClass` name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PropertyKind {
    Bool,
    Int8,
    Int16,
    Int32,
    Int64,
    UInt16,
    UInt32,
    UInt64,
    Float,
    Double,
    Byte,
    Enum,
    Name,
    Str,
    Text,
    Object,
    Class,
    WeakObject,
    SoftObject,
    Struct,
    Array,
    Map,
    Set,
    /// `FDelegateProperty` (one `FScriptDelegate`).
    Delegate,
    /// `FMulticastInlineDelegateProperty` (a `TArray<FScriptDelegate>`).
    MulticastDelegate,
    /// `FMulticastSparseDelegateProperty` (a global sparse registry, not a
    /// `TArray`).  Kept separate so a delegate write can never treat it as an
    /// inline array.
    SparseDelegate,
    Other(String),
}

impl PropertyKind {
    pub fn from_class_name(class_name: &str) -> Self {
        match class_name {
            "BoolProperty" => Self::Bool,
            "Int8Property" => Self::Int8,
            "Int16Property" => Self::Int16,
            "IntProperty" => Self::Int32,
            "Int64Property" => Self::Int64,
            "UInt16Property" => Self::UInt16,
            "UInt32Property" => Self::UInt32,
            "UInt64Property" => Self::UInt64,
            "FloatProperty" => Self::Float,
            "DoubleProperty" => Self::Double,
            "ByteProperty" => Self::Byte,
            "EnumProperty" => Self::Enum,
            "NameProperty" => Self::Name,
            "StrProperty" => Self::Str,
            "TextProperty" => Self::Text,
            // UE5 `TObjectPtr<>` members (e.g. `FSlateBrush::ResourceObject`)
            // are 8-byte object references too.
            "ObjectProperty" | "ObjectPtrProperty" | "LazyObjectProperty"
            | "InterfaceProperty" => Self::Object,
            "ClassProperty" | "ClassPtrProperty" => Self::Class,
            "WeakObjectProperty" => Self::WeakObject,
            "SoftObjectProperty" | "SoftClassProperty" => Self::SoftObject,
            "StructProperty" => Self::Struct,
            "ArrayProperty" => Self::Array,
            "MapProperty" => Self::Map,
            "SetProperty" => Self::Set,
            "DelegateProperty" => Self::Delegate,
            "MulticastDelegateProperty" | "MulticastInlineDelegateProperty" => {
                Self::MulticastDelegate
            }
            "MulticastSparseDelegateProperty" => Self::SparseDelegate,
            other => Self::Other(other.to_string()),
        }
    }

    /// The engine class name this kind was derived from.
    pub fn class_name(&self) -> &str {
        match self {
            Self::Bool => "BoolProperty",
            Self::Int8 => "Int8Property",
            Self::Int16 => "Int16Property",
            Self::Int32 => "IntProperty",
            Self::Int64 => "Int64Property",
            Self::UInt16 => "UInt16Property",
            Self::UInt32 => "UInt32Property",
            Self::UInt64 => "UInt64Property",
            Self::Float => "FloatProperty",
            Self::Double => "DoubleProperty",
            Self::Byte => "ByteProperty",
            Self::Enum => "EnumProperty",
            Self::Name => "NameProperty",
            Self::Str => "StrProperty",
            Self::Text => "TextProperty",
            Self::Object => "ObjectProperty",
            Self::Class => "ClassProperty",
            Self::WeakObject => "WeakObjectProperty",
            Self::SoftObject => "SoftObjectProperty",
            Self::Struct => "StructProperty",
            Self::Array => "ArrayProperty",
            Self::Map => "MapProperty",
            Self::Set => "SetProperty",
            Self::Delegate => "DelegateProperty",
            Self::MulticastDelegate => "MulticastInlineDelegateProperty",
            Self::SparseDelegate => "MulticastSparseDelegateProperty",
            Self::Other(name) => name,
        }
    }
}

impl fmt::Display for PropertyKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.class_name())
    }
}

/// Bool bitfield metadata (`FBoolProperty`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BoolMask {
    pub byte_offset: u8,
    pub byte_mask: u8,
}

/// A live `FProperty` in a class or struct.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Property {
    /// Address of the `FProperty` itself.
    pub address: usize,
    pub name: String,
    /// Raw `FName` of the property (integer identity, no rendering needed).
    pub name_key: (u32, u32),
    /// Raw `FName` of the `FFieldClass` (`FloatProperty`, ...).
    pub class_key: (u32, u32),
    pub kind: PropertyKind,
    /// `Offset_Internal`, relative to the owning object/struct.
    pub offset: u32,
    /// `ElementSize`.
    pub element_size: i32,
    /// `ArrayDim`.
    pub array_dim: i32,
    /// `PropertyFlags` (`0` when not calibrated).
    pub flags: u64,
    /// Bool bit selection for `BoolProperty`.
    pub bool_mask: Option<BoolMask>,
}

/// A property value read from live memory.
#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Bool(bool),
    Int8(i8),
    Int16(i16),
    Int32(i32),
    Int64(i64),
    UInt8(u8),
    UInt16(u16),
    UInt32(u32),
    UInt64(u64),
    Float(f32),
    Double(f64),
    Byte(u8),
    Enum(u8),
    /// `FName` rendered through the engine.
    Name(String),
    /// `FString` as UTF-8.
    Str(String),
    /// `FText` rendered through `KismetTextLibrary:Conv_TextToString`.
    Text(String),
    /// Opaque engine `FText` bytes (16 bytes in older builds, 24 / `0x18` in
    /// UE5), for passing an existing text back into a UFunction without a
    /// round-trip through the engine.
    TextRaw(Vec<u8>),
    /// `FVector` (three `double`s in UE5's large-world-coordinates build).
    Vector([f64; 3]),
    /// Raw bytes for a struct parameter whose fields this milestone does not
    /// interpret (for example an FVector passed as `StructProperty`).
    Raw(Vec<u8>),
    /// Object/class/weak reference: address plus resolved class and name.
    Object {
        address: usize,
        class_name: Option<String>,
        name: Option<String>,
    },
    /// `TSoftObjectPtr` / `TSoftClassPtr` rendered as an asset path, for
    /// example `"/Game/Dir/Asset.Asset"`.
    SoftObject(String),
    /// Nested struct, keyed by property name.
    Struct(BTreeMap<String, Value>),
    /// TArray length plus the first [`MAX_ARRAY_ELEMENTS`] elements.
    Array {
        len: u32,
        elements: Vec<Value>,
    },
    /// Types not read in M2 (e.g. `FText`).
    Unsupported {
        kind: String,
    },
}

impl fmt::Display for Value {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Bool(value) => write!(f, "Bool({value})"),
            Self::Int8(value) => write!(f, "Int8({value})"),
            Self::Int16(value) => write!(f, "Int16({value})"),
            Self::Int32(value) => write!(f, "Int32({value})"),
            Self::Int64(value) => write!(f, "Int64({value})"),
            Self::UInt8(value) => write!(f, "UInt8({value})"),
            Self::UInt16(value) => write!(f, "UInt16({value})"),
            Self::UInt32(value) => write!(f, "UInt32({value})"),
            Self::UInt64(value) => write!(f, "UInt64({value})"),
            Self::Float(value) => write!(f, "Float({value})"),
            Self::Double(value) => write!(f, "Double({value})"),
            Self::Byte(value) => write!(f, "Byte({value})"),
            Self::Enum(value) => write!(f, "Enum({value})"),
            Self::Name(value) => write!(f, "Name({value})"),
            Self::Str(value) => write!(f, "Str({value:?})"),
            Self::Text(value) => write!(f, "Text({value:?})"),
            Self::TextRaw(value) => write!(f, "TextRaw({value:02x?})"),
            Self::Vector([x, y, z]) => write!(f, "Vector({x}, {y}, {z})"),
            Self::Raw(bytes) => write!(f, "Raw({} bytes)", bytes.len()),
            Self::Object {
                address,
                class_name,
                name,
            } => write!(
                f,
                "Object(class={}, name={}, ptr={address:#x})",
                class_name.as_deref().unwrap_or("?"),
                name.as_deref().unwrap_or("?")
            ),
            Self::SoftObject(path) => write!(f, "SoftObject({path:?})"),
            Self::Struct(fields) => {
                write!(f, "Struct({{")?;
                for (index, (name, value)) in fields.iter().enumerate() {
                    if index > 0 {
                        write!(f, ", ")?;
                    }
                    write!(f, "{name}={value}")?;
                }
                write!(f, "}})")
            }
            Self::Array { len, elements } => {
                write!(f, "Array(len={len}, [")?;
                for (index, value) in elements.iter().enumerate() {
                    if index > 0 {
                        write!(f, ", ")?;
                    }
                    write!(f, "{value}")?;
                }
                write!(f, "])")
            }
            Self::Unsupported { kind } => write!(f, "Unsupported({kind})"),
        }
    }
}
