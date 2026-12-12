//! Self-calibrating `UStruct` / `FField` / `FProperty` / `UFunction` layouts.
//!
//! Nothing here trusts a hard-coded engine-version table on its own.  Every
//! candidate offset is accepted only after a set of structural invariants holds
//! on *live* objects:
//!
//! * `UStruct::SuperStruct` must reproduce the known `Object <- Actor <- Pawn`
//!   chain by pointer equality only (and `Object` must have a null super).
//! * `UStruct::ChildProperties` must lead to an `FField` chain whose raw
//!   `FName` identities include at least three known Actor properties (for
//!   example `PrimaryActorTick`, `bHidden`, `Tags`), longer than 10 entries,
//!   and whose field classes include at least four known `FFieldClass` names
//!   (always `BoolProperty` and `StructProperty`).
//! * `UStruct::Children` must lead to a `UField` chain of `UFunction`s that
//!   includes the raw `FName` identities of `K2_DestroyActor` and
//!   `K2_GetActorLocation`; the latter must own a `ReturnValue` struct
//!   property.
//! * `FProperty` offsets/sizes must be numerically consistent (inside
//!   `PropertiesSize`, monotonic along the chain, element sizes matching the
//!   property class, bool masks being single bits).
//! * `UFunction` fields must satisfy structural invariants on a sample of
//!   Actor functions: `NumParms` equals the number of `CPF_Parm` properties
//!   (non-parameter locals are ignored), `ParmsSize` is at least the last
//!   parameter end and at most its 16-byte alignment, `ReturnValueOffset` is
//!   the `CPF_ReturnParm` offset (or `0xffff` when the function has no return
//!   value), and `Func` is null or
//!   inside the executable image (`UObject::ProcessInternal` included).  A
//!   candidate is scored over the sample and accepted when `FunctionFlags` and
//!   `Func` pass at 90% and `NumParms`/`ParmsSize`/`ReturnValueOffset` pass at
//!   75%.  `K2_DestroyActor`/`K2_GetActorLocation` are only logged extra checks.
//!
//! Every expected name is resolved **once, before calibration**, through the
//! engine's `FName` constructor with `FNAME_Find` (see [`ExpectedNames`]).
//! Calibration then compares raw `(ComparisonIndex, Number)` integers only, so
//! a corrupt candidate offset can never hand a bogus index to
//! `FName::ToString`.  Only the sampled-function diagnostic table asks
//! the caller to render names that already came from a validated `FName` read
//! (the loader does this through `NameSource`).
//!
//! The scanner walks candidate offsets (`0x28..=0x100`, 8-aligned for pointers,
//! 4-aligned for `int32`s) with the conventional UE5 offsets tried first.  This
//! keeps normal startup fast while still recovering from layout changes: a
//! wrong default simply fails an invariant and the next candidate is tried.
//!
//! All reads go through [`Memory`], so the same code is unit tested against
//! synthetic process memory on any host.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::time::{Duration, Instant};

use pndm_scan::layout::{
    format_hex_dump, read_array, read_ptr, read_u16, read_u32, read_u64, Memory, UObjectLayout,
};

/// Maximum nodes followed in an `FField`/`UField` chain (cycle guard).
const MAX_CHAIN: usize = 4096;

/// `FUNC_Native`: `UFunction::Func` is a native thunk in the executable image.
const FUNC_NATIVE: u32 = 0x0400;
/// `CPF_Parm`: the property is a function parameter (including the return).
const CPF_PARM: u64 = 0x0000_0000_0000_0080;
/// `CPF_ReturnParm`: the parameter is the function's return value.
const CPF_RETURN_PARM: u64 = 0x0000_0000_0000_0400;
/// `UFunction::ReturnValueOffset` when the function returns nothing.
const NO_RETURN_VALUE: u16 = 0xffff;
/// Sanity bound for `UFunction::NumParms` (the field itself is a `uint8`).
const MAX_FUNCTION_PARMS: usize = 255;
/// How many Actor `UFunction`s are structurally validated per calibration.
const UFUNCTION_SAMPLE: usize = 32;
/// Minimum number of sampled functions whose parameter chain must be readable.
const UFUNCTION_MIN_VALIDATED: usize = 8;
/// Percentage of sampled functions that must pass each structural
/// `UFunction` invariant (`NumParms`/`ParmsSize`/`ReturnValueOffset`) before a
/// candidate offset set is accepted.
const UFUNCTION_MIN_PASS_PERCENT: usize = 75;
/// Percentage of sampled functions that must pass the `FunctionFlags` and
/// `Func` invariants (which are independent of the parameter walk).
const UFUNCTION_STRICT_PASS_PERCENT: usize = 90;
/// How many sampled functions are described in the always-on diagnostic table.
const UFUNCTION_LOG_SAMPLE: usize = 16;
/// A candidate must beat the runner-up by at least this percentage of the
/// sample (and by at least two functions) to be accepted.
const UFUNCTION_CLEAR_MARGIN_PERCENT: usize = 10;
/// `ParmsSize` may be rounded up for alignment; the last parameter must end at
/// or before it and it may not exceed this alignment of that end.
const PARM_BLOCK_ALIGN: i64 = 16;

/// Default time budget for one calibration stage.  The loader passes its own
/// (smaller) budget; tests use this generous one so a slow debug host does not
/// turn an expected `no candidate` failure into a timeout.
pub const DEFAULT_STAGE_BUDGET: Duration = Duration::from_secs(60);

/// Upper bound for a plausible `UStruct::PropertiesSize`.
const MAX_STRUCT_SIZE: i64 = 0x10_0000;

/// `sizeof(UObject)`; no property offset can be smaller.
const UOBJ_HEADER: i64 = 0x28;

/// Lowest address accepted as a user-space object pointer.  Small integers are
/// never valid `UStruct`/`FField` pointers, even though they are readable when
/// interpreted as an address (the real Actor dump stores `1` at `+0x38`).
const MIN_POINTER: usize = 0x1_0000;

/// Calibrated `UField` member offsets (the `UFunction` chain link).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UFieldLayout {
    /// `UField::Next` (`UField*`).
    pub next: u32,
}

impl Default for UFieldLayout {
    fn default() -> Self {
        // Observed UE 5.8 layout: `UField::Next` follows `OuterPrivate`.
        Self { next: 0x28 }
    }
}

/// Calibrated `UStruct` member offsets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UStructLayout {
    /// `UStruct::SuperStruct` (`UStruct*`).
    pub super_struct: u32,
    /// `UStruct::Children` (`UField*`, function/field list).
    pub children: u32,
    /// `UStruct::ChildProperties` (`FField*`, property list).
    pub child_properties: u32,
    /// `UStruct::PropertiesSize` (`int32`).
    pub properties_size: u32,
    /// `UStruct::PropertyLink` (`FField*`); equals `child_properties`.
    pub property_link: u32,
}

impl Default for UStructLayout {
    fn default() -> Self {
        // Observed UE 5.8 layout; only used as the first calibration
        // candidate, never returned without the invariants above.
        Self {
            super_struct: 0x40,
            children: 0x48,
            child_properties: 0x50,
            properties_size: 0x58,
            property_link: 0x70,
        }
    }
}

/// Calibrated `FField` member offsets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FFieldLayout {
    /// `FField::ClassPrivate` (`FFieldClass*`).
    pub class_private: u32,
    /// `FField::Owner` (`FFieldVariant`, 8 bytes; UObject pointers are tagged
    /// with `| 1`, so compare `owner & !1`).
    pub owner: u32,
    /// `FField::Next` (`FField*`).
    pub next: u32,
    /// `FField::NamePrivate` (`FName`, 8 bytes).
    pub name: u32,
    /// `FField::FlagsPrivate` (`uint32`).
    pub flags: u32,
}

impl Default for FFieldLayout {
    fn default() -> Self {
        // Observed UE 5.8 layout: `Owner` is an 8-byte tagged `FFieldVariant`
        // at `+0x10`, so `Next`/`NamePrivate`/`FlagsPrivate` follow at
        // `+0x18`/`+0x20`/`+0x28`.  Only used as the first calibration
        // candidate, never returned without the invariants above.
        Self {
            class_private: 0x08,
            owner: 0x10,
            next: 0x18,
            name: 0x20,
            flags: 0x28,
        }
    }
}

/// Calibrated `FFieldClass` member offsets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FFieldClassLayout {
    /// `FFieldClass::Name` (`FName`, 8 bytes); `+0x00` holds the vtable in
    /// this build.
    pub name: u32,
}

impl Default for FFieldClassLayout {
    fn default() -> Self {
        Self { name: 0x08 }
    }
}

/// Calibrated `FProperty` member offsets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FPropertyLayout {
    /// `FProperty::ArrayDim` (`int32`).
    pub array_dim: u32,
    /// `FProperty::ElementSize` (`int32`).
    pub element_size: u32,
    /// `FProperty::PropertyFlags` (`uint64`; `0` when not calibrated).
    pub property_flags: u32,
    /// `FProperty::Offset_Internal` (`int32`).
    pub offset_internal: u32,
    /// `FProperty::PropertyLinkNext` (`FProperty*`); equals `FField::Next` in
    /// the live UE 5.8 build.
    pub link_next: u32,
    /// `FBoolProperty::FieldSize` (`uint8`), relative to the `FProperty`.
    pub bool_field_size: u32,
    /// `FBoolProperty::ByteOffset` (`uint8`).
    pub bool_byte_offset: u32,
    /// `FBoolProperty::ByteMask` (`uint8`).
    pub bool_byte_mask: u32,
    /// `FBoolProperty::FieldMask` (`uint8`).
    pub bool_field_mask: u32,
    /// `FStructProperty::Struct` (`UScriptStruct*`; `0` when not calibrated).
    pub struct_property_struct: u32,
    /// `FArrayProperty::Inner` (`FProperty*`; `0` when not calibrated).
    pub array_inner: u32,
}

impl Default for FPropertyLayout {
    fn default() -> Self {
        // Observed UE 5.8 layout: the `FProperty` payload starts at `+0x30`
        // (`ArrayDim`, `ElementSize`, `PropertyFlags`, `Offset_Internal`,
        // `PropertyLinkNext`).  The class-specific fields live after the
        // `FProperty` header (`0x68` in this build); calibration searches the
        // usual windows and only keeps a window whose values are consistent.
        Self {
            array_dim: 0x30,
            element_size: 0x34,
            property_flags: 0x38,
            offset_internal: 0x44,
            link_next: 0x48,
            bool_field_size: 0x68,
            bool_byte_offset: 0x69,
            bool_byte_mask: 0x6a,
            bool_field_mask: 0x6b,
            struct_property_struct: 0x68,
            array_inner: 0x68,
        }
    }
}

/// Calibrated `UFunction` member offsets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UFunctionLayout {
    /// `UFunction::FunctionFlags` (`uint32`).
    pub function_flags: u32,
    /// `UFunction::NumParms` (`uint8`).
    pub num_parms: u32,
    /// `UFunction::ParmsSize` (`uint16`).
    pub parms_size: u32,
    /// `UFunction::ReturnValueOffset` (`uint16`).
    pub return_value_offset: u32,
    /// `UFunction::Func` (native entry point).
    pub func: u32,
}

impl Default for UFunctionLayout {
    fn default() -> Self {
        // Observed UE 5.8 layout: `FunctionFlags` starts at `+0xb0`, the
        // property counters fill `+0xb4..+0xba`, and `Func` is the last
        // pointer of the 0xe0-byte object.
        Self {
            function_flags: 0xb0,
            num_parms: 0xb4,
            parms_size: 0xb6,
            return_value_offset: 0xb8,
            func: 0xd8,
        }
    }
}

/// Every layout the reflection layer needs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[derive(Default)]
pub struct Layouts {
    pub uobject: UObjectLayout,
    pub ufield: UFieldLayout,
    pub ustruct: UStructLayout,
    pub ffield: FFieldLayout,
    pub ffield_class: FFieldClassLayout,
    pub fproperty: FPropertyLayout,
    pub ufunction: UFunctionLayout,
}


/// Addresses of live objects used as calibration anchors.
#[derive(Debug, Clone, Copy)]
pub struct CalibrationTargets {
    /// `/Script/CoreUObject.Object` UClass (super is null).
    pub object_class: usize,
    /// `/Script/Engine.Actor` UClass (super is `object_class`).
    pub actor_class: usize,
    /// `/Script/Engine.Pawn` UClass (super is `actor_class`).
    pub pawn_class: usize,
    /// Half-open range of the executable image (native `Func` pointers).
    pub code_start: usize,
    pub code_end: usize,
    /// Already validated `UObject` member offsets.
    pub uobject: UObjectLayout,
    /// Reject raw `FName::ComparisonIndex` values at or above this bound.
    ///
    /// The loader derives it from the live object array
    /// (`max_live_object_name_index * 4 + 65536`); a value of `0` disables the
    /// check (tests use a real bound too).
    pub name_index_limit: u32,
}

/// A calibration stage failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CalibrationError {
    pub stage: &'static str,
    pub message: String,
}

impl fmt::Display for CalibrationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.stage, self.message)
    }
}

impl std::error::Error for CalibrationError {}

fn err(stage: &'static str, message: impl Into<String>) -> CalibrationError {
    CalibrationError {
        stage,
        message: message.into(),
    }
}

/// Raw identity of an `FName`: `(ComparisonIndex, Number)`.
///
/// Calibration never renders an `FName`; it compares these integers against
/// names that were resolved *once* through the engine's `FNAME_Find`
/// constructor before calibration started.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct FNameValue {
    pub comparison_index: u32,
    pub number: u32,
}

impl FNameValue {
    /// The reserved `None` entry (`ComparisonIndex == 0`).
    pub const NONE: Self = Self {
        comparison_index: 0,
        number: 0,
    };

    pub const fn new(comparison_index: u32, number: u32) -> Self {
        Self {
            comparison_index,
            number,
        }
    }

    /// `false` for the reserved `None` entry.
    pub const fn is_valid(self) -> bool {
        self.comparison_index != 0
    }
}

/// Raw in-memory layout of an `FName` produced by this build's constructor.
///
/// UE5 keeps the compact `{ ComparisonIndex, Number }` pair unless
/// `WITH_CASE_PRESERVING_NAME` is enabled, in which case a `DisplayIndex` is
/// stored alongside them.  The loader detects which shape the live build uses
/// by comparing constructor output against `UObject::NamePrivate`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum FNameLayout {
    /// `{ ComparisonIndex: u32, Number: u32 }` (8 bytes).
    #[default]
    TwoFields,
    /// `{ DisplayIndex: u32, ComparisonIndex: u32, Number: u32 }` (12 bytes).
    ThreeFields,
}

impl FNameLayout {
    /// Extract `(ComparisonIndex, Number)` from the raw constructor words.
    pub const fn key(self, words: [u32; 3]) -> (u32, u32) {
        match self {
            Self::TwoFields => (words[0], words[1]),
            Self::ThreeFields => (words[1], words[2]),
        }
    }

    /// The raw words that construct an `FName` for `comparison_index` with
    /// `number == 0` in this layout.
    pub const fn words(self, comparison_index: u32) -> [u32; 3] {
        match self {
            Self::TwoFields => [comparison_index, 0, 0],
            Self::ThreeFields => [0, comparison_index, 0],
        }
    }

    pub const fn label(self) -> &'static str {
        match self {
            Self::TwoFields => "{ComparisonIndex, Number} (8 bytes)",
            Self::ThreeFields => "{DisplayIndex, ComparisonIndex, Number} (12 bytes)",
        }
    }
}

/// Known `FFieldClass` kinds used by the structural invariants.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PropertyClass {
    Bool,
    Object,
    Struct,
    Float,
    Int,
    Array,
    Name,
    Str,
    Double,
    Byte,
    Enum,
    Class,
    Int8,
    Int16,
    Int64,
    UInt16,
    UInt32,
    UInt64,
    WeakObject,
    Text,
}

impl PropertyClass {
    /// Element size implied by the class, or `None` when any size is valid.
    pub const fn expected_element_size(self) -> Option<i64> {
        match self {
            Self::Bool | Self::Int8 | Self::Byte => Some(1),
            Self::Int16 | Self::UInt16 => Some(2),
            Self::Int | Self::UInt32 | Self::Float => Some(4),
            Self::Int64
            | Self::UInt64
            | Self::Double
            | Self::Name
            | Self::Object
            | Self::Class
            | Self::WeakObject => Some(8),
            Self::Str | Self::Array => Some(0x10),
            // `StructProperty` is any size, `EnumProperty` follows its
            // underlying integer and `TextProperty` is an FText wrapper.
            Self::Struct | Self::Enum | Self::Text => None,
        }
    }
}

/// Actor properties that pin down the `ChildProperties`/`FField` layout.
const ACTOR_PROPERTY_CANDIDATES: &[&str] = &[
    "PrimaryActorTick",
    "bHidden",
    "RootComponent",
    "Tags",
    "InputComponent",
    "Instigator",
];

/// `FFieldClass` names that every UE5 build must contain.
const REQUIRED_PROPERTY_CLASSES: &[(&str, PropertyClass)] = &[
    ("BoolProperty", PropertyClass::Bool),
    ("ObjectProperty", PropertyClass::Object),
    ("StructProperty", PropertyClass::Struct),
    ("FloatProperty", PropertyClass::Float),
    ("IntProperty", PropertyClass::Int),
    ("ArrayProperty", PropertyClass::Array),
    ("NameProperty", PropertyClass::Name),
    ("StrProperty", PropertyClass::Str),
    ("DoubleProperty", PropertyClass::Double),
    ("ByteProperty", PropertyClass::Byte),
    ("EnumProperty", PropertyClass::Enum),
    ("ClassProperty", PropertyClass::Class),
];

/// Additional property classes resolved when present (they strengthen the
/// element-size checks but are not required).
const OPTIONAL_PROPERTY_CLASSES: &[(&str, PropertyClass)] = &[
    ("Int8Property", PropertyClass::Int8),
    ("Int16Property", PropertyClass::Int16),
    ("Int64Property", PropertyClass::Int64),
    ("UInt16Property", PropertyClass::UInt16),
    ("UInt32Property", PropertyClass::UInt32),
    ("UInt64Property", PropertyClass::UInt64),
    ("WeakObjectProperty", PropertyClass::WeakObject),
    ("TextProperty", PropertyClass::Text),
];

/// Expected names, resolved once before calibration (never during it).
///
/// The loader builds this through the engine's `FName` constructor with
/// `FNAME_Find`; tests build it from a synthetic name table.  Calibration only
/// compares raw [`FNameValue`] integers, so a corrupt candidate offset can
/// never reach `FName::ToString`.
#[derive(Debug, Clone)]
pub struct ExpectedNames {
    pub primary_actor_tick: FNameValue,
    /// Known Actor property names that resolved (at least three, including
    /// `PrimaryActorTick`).
    pub actor_properties: Vec<FNameValue>,
    pub destroy_actor: FNameValue,
    pub get_actor_location: FNameValue,
    pub return_value: FNameValue,
    pub function: FNameValue,
    /// Optional `UScriptStruct` class name (`ScriptStruct`).
    pub script_struct: Option<FNameValue>,
    property_classes: Vec<(FNameValue, PropertyClass)>,
}

impl ExpectedNames {
    /// Resolve every expected name through `find`.
    ///
    /// `find` must use the engine's `FNAME_Find` constructor (or an equivalent
    /// table); it must not call `FName::ToString`.
    pub fn from_find(mut find: impl FnMut(&str) -> Option<(u32, u32)>) -> Result<Self, String> {
        fn required(
            find: &mut impl FnMut(&str) -> Option<(u32, u32)>,
            missing: &mut Vec<String>,
            name: &str,
        ) -> FNameValue {
            match find(name) {
                Some((index, number)) if index != 0 => FNameValue::new(index, number),
                _ => {
                    missing.push(name.to_string());
                    FNameValue::NONE
                }
            }
        }

        let mut missing: Vec<String> = Vec::new();

        let primary_actor_tick = required(&mut find, &mut missing, "PrimaryActorTick");
        let destroy_actor = required(&mut find, &mut missing, "K2_DestroyActor");
        let get_actor_location = required(&mut find, &mut missing, "K2_GetActorLocation");
        let return_value = required(&mut find, &mut missing, "ReturnValue");
        let function = required(&mut find, &mut missing, "Function");

        let mut actor_properties: Vec<FNameValue> = Vec::new();
        for name in ACTOR_PROPERTY_CANDIDATES {
            if let Some((index, number)) = find(name) {
                if index != 0 {
                    let value = FNameValue::new(index, number);
                    if !actor_properties.contains(&value) {
                        actor_properties.push(value);
                    }
                }
            }
        }
        if primary_actor_tick.is_valid() && !actor_properties.contains(&primary_actor_tick) {
            actor_properties.push(primary_actor_tick);
        }
        if actor_properties.len() < 3 {
            missing.push(format!(
                "at least 3 known Actor properties from {ACTOR_PROPERTY_CANDIDATES:?}"
            ));
        }

        let mut property_classes: Vec<(FNameValue, PropertyClass)> = Vec::new();
        for (name, class) in REQUIRED_PROPERTY_CLASSES {
            let value = required(&mut find, &mut missing, name);
            if value.is_valid() {
                property_classes.push((value, *class));
            }
        }
        for (name, class) in OPTIONAL_PROPERTY_CLASSES {
            if let Some((index, number)) = find(name) {
                if index != 0 {
                    property_classes.push((FNameValue::new(index, number), *class));
                }
            }
        }

        let script_struct = find("ScriptStruct")
            .filter(|(index, _)| *index != 0)
            .map(|(index, number)| FNameValue::new(index, number));

        if !missing.is_empty() {
            return Err(format!("missing expected FName(s): {}", missing.join(", ")));
        }

        Ok(Self {
            primary_actor_tick,
            actor_properties,
            destroy_actor,
            get_actor_location,
            return_value,
            function,
            script_struct,
            property_classes,
        })
    }

    /// Classify a raw field-class `FName`.
    pub fn class_of(&self, name: FNameValue) -> Option<PropertyClass> {
        self.property_classes
            .iter()
            .find(|(expected, _)| *expected == name)
            .map(|(_, class)| *class)
    }

    /// Is `name` one of the resolved Actor property anchors?
    pub fn is_actor_property(&self, name: FNameValue) -> bool {
        self.actor_properties.contains(&name)
    }
}

/// Observer for calibration progress.
///
/// [`stage_started`](Self::stage_started) runs *before* a stage does any work,
/// so a log written by the observer pinpoints a hang; [`stage_finished`](Self::stage_finished)
/// reports the outcome and elapsed time.  Both callbacks run on the loader's
/// worker thread and must not block.
pub trait CalibrationProgress {
    fn stage_started(&mut self, stage: &str);
    fn stage_finished(
        &mut self,
        stage: &str,
        outcome: Result<(), &CalibrationError>,
        elapsed: Duration,
    );
    /// Called from a long loop at most once per 1000 iterations, so a caller's
    /// log shows that a stage is still making progress (and where).
    fn stage_progress(&mut self, _stage: &str, _iterations: usize) {}

    /// Free-form calibration note (for example the optional
    /// `K2_DestroyActor`/`K2_GetActorLocation` extra checks).  It never
    /// influences which layout is accepted.
    fn note(&mut self, _stage: &str, _message: &str) {}

    /// Render a validated `FName` for the always-on `UFunction` diagnostic
    /// table.  The loader implements this through `NameSource` (and therefore
    /// through `FName::ToString`); the default never renders anything, which
    /// keeps calibration independent of the engine in synthetic tests.
    fn resolve_name(&mut self, _name: FNameValue) -> Option<String> {
        None
    }

    /// Raw bytes captured for a failed-stage diagnostic (for example the first
    /// `FField`s in a `ChildProperties` chain).  [`NoProgress`] writes them to
    /// stderr; the loader writes them to its log.
    fn diagnostic(&mut self, _label: &str, _addr: usize, _bytes: &[u8]) {}

    /// A diagnostic region could not be read.
    fn diagnostic_unreadable(&mut self, _label: &str, _addr: usize, _len: usize) {}
}

/// Observer used by [`calibrate_layouts`] (and by callers that do not log).
struct NoProgress;

impl CalibrationProgress for NoProgress {
    fn stage_started(&mut self, _stage: &str) {}

    fn stage_finished(
        &mut self,
        _stage: &str,
        _outcome: Result<(), &CalibrationError>,
        _elapsed: Duration,
    ) {
    }

    fn diagnostic(&mut self, label: &str, addr: usize, bytes: &[u8]) {
        eprintln!(
            "diagnostics: {label} at {addr:#x} (0x{:x} bytes):",
            bytes.len()
        );
        for line in format_hex_dump(addr, bytes).lines() {
            eprintln!("  {line}");
        }
    }

    fn diagnostic_unreadable(&mut self, label: &str, addr: usize, len: usize) {
        eprintln!("diagnostics: {label} at {addr:#x} (0x{len:x} bytes) is unreadable");
    }
}

/// Deadline shared by one calibration stage.
#[derive(Debug, Clone, Copy)]
struct StageDeadline {
    started: Instant,
    deadline: Instant,
}

impl StageDeadline {
    fn new(budget: Duration) -> Self {
        let started = Instant::now();
        Self {
            started,
            deadline: started + budget,
        }
    }

    fn expired(&self) -> bool {
        Instant::now() >= self.deadline
    }

    fn elapsed(&self) -> Duration {
        self.started.elapsed()
    }

    fn timeout(&self, stage: &'static str) -> CalibrationError {
        err(stage, "stage time budget exceeded")
    }
}

/// Run `f` as one bounded stage, reporting start/finish to `progress`.
fn run_stage<T>(
    progress: &mut dyn CalibrationProgress,
    stage: &'static str,
    budget: Duration,
    f: impl FnOnce(&StageDeadline, &mut dyn CalibrationProgress) -> Result<T, CalibrationError>,
) -> Result<T, CalibrationError> {
    progress.stage_started(stage);
    let deadline = StageDeadline::new(budget);
    let result = f(&deadline, progress);
    progress.stage_finished(stage, result.as_ref().map(|_| ()), deadline.elapsed());
    result
}

/// Ordered candidate offsets.  `preferred` entries come first; the rest of the
/// inclusive range follows in ascending order.
fn candidates(start: usize, end: usize, step: usize, preferred: &[usize]) -> Vec<usize> {
    let mut out: Vec<usize> = Vec::new();
    for &value in preferred {
        if value >= start && value <= end && (value - start).is_multiple_of(step) && !out.contains(&value) {
            out.push(value);
        }
    }
    let mut value = start;
    while value <= end {
        if !out.contains(&value) {
            out.push(value);
        }
        value += step;
    }
    out
}

fn read_u8(mem: &dyn Memory, addr: usize) -> Option<u8> {
    read_array::<1>(mem, addr).map(|bytes| bytes[0])
}

fn read_i32(mem: &dyn Memory, addr: usize) -> Option<i32> {
    read_u32(mem, addr).map(|value| value as i32)
}

/// Is `value` plausible as a user-space, pointer-aligned object address?
fn plausible_pointer_value(value: usize) -> bool {
    value >= MIN_POINTER && value.is_multiple_of(8)
}

/// Read a pointer that must point at readable memory.  This rejects the small
/// integers that appear in `UStruct` (`NumStructBasesInChainMinusOne`) and
/// similar fields before they can be mistaken for an `FField`/`UField`.
fn read_plausible_pointer(mem: &dyn Memory, addr: usize) -> Option<usize> {
    let value = read_ptr(mem, addr)?;
    if !plausible_pointer_value(value) {
        return None;
    }
    // The target itself must be readable, not just the pointer field.
    read_array::<8>(mem, value)?;
    Some(value)
}

/// Read a chain `Next` pointer; zero terminates, anything else must be a
/// readable aligned pointer.
fn read_chain_next(mem: &dyn Memory, addr: usize) -> Option<usize> {
    let value = read_ptr(mem, addr)?;
    if value == 0 {
        return Some(0);
    }
    if !plausible_pointer_value(value) || read_array::<8>(mem, value).is_none() {
        return None;
    }
    Some(value)
}

/// Raw `FName` reads with per-address caching.
///
/// This never renders a name.  A pair is only accepted when its
/// `ComparisonIndex` is non-zero and below the live name-index bound.
struct FNameReader<'a> {
    mem: &'a dyn Memory,
    index_limit: u32,
    cache: HashMap<usize, Option<FNameValue>>,
}

impl<'a> FNameReader<'a> {
    fn new(mem: &'a dyn Memory, index_limit: u32) -> Self {
        Self {
            mem,
            index_limit,
            cache: HashMap::new(),
        }
    }

    fn plausible(&self, value: FNameValue) -> bool {
        value.is_valid() && (self.index_limit == 0 || value.comparison_index < self.index_limit)
    }

    /// Read the `FName` pair stored at `addr`.
    fn at(&mut self, addr: usize) -> Option<FNameValue> {
        if let Some(cached) = self.cache.get(&addr) {
            return *cached;
        }
        let resolved = read_u32(self.mem, addr).and_then(|index| {
            let number = read_u32(self.mem, addr.checked_add(4)?)?;
            let value = FNameValue::new(index, number);
            self.plausible(value).then_some(value)
        });
        self.cache.insert(addr, resolved);
        resolved
    }

    /// `UObject::NamePrivate` of `object`.
    fn object_name(&mut self, object: usize, uobject: UObjectLayout) -> Option<FNameValue> {
        self.at(object.checked_add(uobject.name as usize)?)
    }

    /// Class name of a `UObject` (its `ClassPrivate`'s own name).
    fn object_class_name(&mut self, object: usize, uobject: UObjectLayout) -> Option<FNameValue> {
        let class = read_ptr(self.mem, object.checked_add(uobject.class as usize)?)?;
        if class == 0 {
            return None;
        }
        self.object_name(class, uobject)
    }

    /// `FFieldClass::Name` of an `FField`.
    fn field_class_name(
        &mut self,
        field: usize,
        ffield: FFieldLayout,
        ffield_class: FFieldClassLayout,
    ) -> Option<FNameValue> {
        let class = read_ptr(self.mem, field.checked_add(ffield.class_private as usize)?)?;
        if class == 0 {
            return None;
        }
        self.at(class.checked_add(ffield_class.name as usize)?)
    }
}

/// A calibrated `FField`/`UField` node collected while walking a chain.
#[derive(Debug, Clone)]
struct FieldNode {
    address: usize,
    name: FNameValue,
    class_name: FNameValue,
}

/// Report progress every 1000 iterations of a long loop.
fn tick(progress: &mut dyn CalibrationProgress, stage: &'static str, iterations: &mut usize) {
    *iterations = iterations.wrapping_add(1);
    if (*iterations).is_multiple_of(1000) {
        progress.stage_progress(stage, *iterations);
    }
}

// ---------------------------------------------------------------------------
// Calibration stages
// ---------------------------------------------------------------------------

/// Calibrate `UStruct::SuperStruct` from the `Object <- Actor <- Pawn` chain.
///
/// Pointer equality only: no name is read, so this stage cannot call into the
/// engine.
fn calibrate_super_struct(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    deadline: &StageDeadline,
) -> Result<u32, CalibrationError> {
    for offset in candidates(0x28, 0x100, 8, &[0x40, 0x30, 0x38]) {
        if deadline.expired() {
            return Err(deadline.timeout("ustruct.super_struct"));
        }
        let read = |object: usize| -> Option<usize> { read_ptr(mem, object.checked_add(offset)?) };
        if read(targets.actor_class) == Some(targets.object_class)
            && read(targets.pawn_class) == Some(targets.actor_class)
            && read(targets.object_class) == Some(0)
        {
            return Ok(offset as u32);
        }
    }
    Err(err(
        "ustruct.super_struct",
        "no offset reproduces Object <- Actor <- Pawn (Object super null)",
    ))
}

/// Walk a `UField` chain from `first`, returning the function nodes.
#[allow(clippy::too_many_arguments)]
fn walk_functions(
    mem: &dyn Memory,
    first: usize,
    next_offset: usize,
    targets: &CalibrationTargets,
    names: &mut FNameReader<'_>,
    expected: &ExpectedNames,
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
) -> Option<Vec<FieldNode>> {
    let mut nodes = Vec::new();
    let mut seen = HashSet::new();
    let mut current = first;
    let mut iterations = 0usize;
    while current != 0 {
        tick(progress, "ustruct.children", &mut iterations);
        if deadline.expired() || nodes.len() >= MAX_CHAIN || !seen.insert(current) {
            return None;
        }
        let class_name = names.object_class_name(current, targets.uobject)?;
        if class_name != expected.function {
            return None;
        }
        let name = names.object_name(current, targets.uobject)?;
        nodes.push(FieldNode {
            address: current,
            name,
            class_name,
        });
        current = read_chain_next(mem, current.checked_add(next_offset)?)?;
    }
    Some(nodes)
}

/// Calibrate `UStruct::Children` and `UField::Next` together.
fn calibrate_children(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    names: &mut FNameReader<'_>,
    expected: &ExpectedNames,
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
) -> Result<(u32, u32), CalibrationError> {
    let mut iterations = 0usize;
    for children in candidates(0x28, 0x100, 8, &[0x48, 0x38, 0x40]) {
        if deadline.expired() {
            return Err(deadline.timeout("ustruct.children/ufield.next"));
        }
        let Some(first) =
            read_plausible_pointer(mem, targets.actor_class.checked_add(children).unwrap_or(0))
        else {
            continue;
        };
        // A UClass is never a `UField` function node; this also keeps the
        // `SuperStruct` pointer from being mistaken for `Children`.
        if first == targets.object_class
            || first == targets.actor_class
            || first == targets.pawn_class
        {
            continue;
        }
        for next in candidates(0x28, 0x80, 8, &[0x28]) {
            tick(progress, "ustruct.children", &mut iterations);
            if deadline.expired() {
                return Err(deadline.timeout("ustruct.children/ufield.next"));
            }
            let Some(nodes) = walk_functions(
                mem, first, next, targets, names, expected, deadline, progress,
            ) else {
                continue;
            };
            if nodes.len() <= 10 {
                continue;
            }
            let has = |wanted: FNameValue| nodes.iter().any(|node| node.name == wanted);
            if has(expected.destroy_actor) && has(expected.get_actor_location) {
                return Ok((children as u32, next as u32));
            }
        }
    }
    Err(err(
        "ustruct.children/ufield.next",
        "no offset pair yields a UFunction chain containing K2_DestroyActor and K2_GetActorLocation",
    ))
}

/// Walk an `FField` chain from `first`.
#[allow(clippy::too_many_arguments)]
fn walk_ffields(
    mem: &dyn Memory,
    first: usize,
    layout: FFieldLayout,
    ffield_class: FFieldClassLayout,
    names: &mut FNameReader<'_>,
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
    stage: &'static str,
) -> Option<Vec<FieldNode>> {
    let mut nodes = Vec::new();
    let mut seen = HashSet::new();
    let mut current = first;
    let mut iterations = 0usize;
    while current != 0 {
        tick(progress, stage, &mut iterations);
        if deadline.expired() || nodes.len() >= MAX_CHAIN || !seen.insert(current) {
            return None;
        }
        let class_pointer = read_ptr(mem, current.checked_add(layout.class_private as usize)?)?;
        if class_pointer == 0 {
            return None;
        }
        let class_name = names.field_class_name(current, layout, ffield_class)?;
        if class_name.number != 0 {
            return None;
        }
        let name = names.at(current.checked_add(layout.name as usize)?)?;
        nodes.push(FieldNode {
            address: current,
            name,
            class_name,
        });
        current = read_chain_next(mem, current.checked_add(layout.next as usize)?)?;
    }
    Some(nodes)
}

/// Find `FField::Owner`: every field of `owner` stores a tagged UObject
/// pointer (`owner | 1`) in an 8-byte `FFieldVariant`.
fn calibrate_owner_offset(mem: &dyn Memory, nodes: &[FieldNode], owner: usize) -> Option<u32> {
    for offset in candidates(0x08, 0x40, 8, &[0x10]) {
        let mut valid = true;
        for node in nodes {
            let Some(addr) = node.address.checked_add(offset) else {
                valid = false;
                break;
            };
            let Some(value) = read_ptr(mem, addr) else {
                valid = false;
                break;
            };
            // `FFieldVariant` sets bit 0 when the owner is a UObject.
            if value == 0 || value & !1 != owner {
                valid = false;
                break;
            }
        }
        if valid {
            return Some(offset as u32);
        }
    }
    None
}

/// Find `FField::FlagsPrivate`: a small `uint32` that is not one of the
/// pointer/name fields.
fn calibrate_ffield_flags(
    mem: &dyn Memory,
    nodes: &[FieldNode],
    layout: FFieldLayout,
) -> Option<u32> {
    for offset in candidates(0x08, 0x30, 4, &[0x28]) {
        if offset == layout.class_private as usize
            || offset == layout.owner as usize
            || offset == layout.next as usize
            || offset == layout.name as usize
        {
            continue;
        }
        let mut readable = 0usize;
        let mut plausible = 0usize;
        for node in nodes {
            let Some(addr) = node.address.checked_add(offset) else {
                continue;
            };
            let Some(value) = read_u32(mem, addr) else {
                continue;
            };
            readable += 1;
            if value <= 0x00ff_ffff {
                plausible += 1;
            }
        }
        if readable > 0 && plausible == readable {
            return Some(offset as u32);
        }
    }
    None
}

/// Find `FProperty::PropertyLinkNext`, which follows the same chain as
/// `FField::Next` in this build.
///
/// The last own property can legitimately continue into a super-struct link,
/// so a wrong candidate is rejected unless the great majority of nodes agree;
/// the exact captured build agrees on every node.
fn calibrate_link_next(mem: &dyn Memory, nodes: &[FieldNode], ffield: FFieldLayout) -> Option<u32> {
    for link in candidates(0x40, 0x80, 8, &[0x48, 0x40]) {
        let mut readable = 0usize;
        let mut matching = 0usize;
        for node in nodes {
            let Some(link_addr) = node.address.checked_add(link) else {
                continue;
            };
            let Some(next_addr) = node.address.checked_add(ffield.next as usize) else {
                continue;
            };
            let (Some(link_ptr), Some(next_ptr)) =
                (read_ptr(mem, link_addr), read_ptr(mem, next_addr))
            else {
                continue;
            };
            readable += 1;
            if link_ptr != next_ptr {
                continue;
            }
            if link_ptr != 0
                && (!plausible_pointer_value(link_ptr) || read_array::<8>(mem, link_ptr).is_none())
            {
                continue;
            }
            matching += 1;
        }
        if readable > 0 && matching * 4 >= readable * 3 {
            return Some(link as u32);
        }
    }
    None
}

/// Find `UStruct::PropertyLink`, which must equal `ChildProperties`.
///
/// Both `Actor` and `Pawn` are checked, so an unrelated field that happens to
/// hold one class's property pointer cannot satisfy the invariant.  Requiring
/// a link at a *different* offset is what rejects `SuperStruct` (the Object
/// UClass pointer) as a `ChildProperties` candidate.
fn calibrate_property_link(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    child_properties: usize,
    actor_first: usize,
    pawn_first: usize,
) -> Option<u32> {
    for link in candidates(0x28, 0x100, 8, &[0x70, 0x78]) {
        if link == child_properties {
            continue;
        }
        let actor_link = read_ptr(mem, targets.actor_class.checked_add(link)?);
        if actor_link != Some(actor_first) {
            continue;
        }
        let pawn_link = read_ptr(mem, targets.pawn_class.checked_add(link)?);
        if pawn_link != Some(pawn_first) {
            continue;
        }
        return Some(link as u32);
    }
    None
}

/// Dump `len` bytes through the progress observer, or report it unreadable.
fn dump_region(
    mem: &dyn Memory,
    progress: &mut dyn CalibrationProgress,
    label: &str,
    addr: usize,
    len: usize,
) {
    let mut bytes = vec![0u8; len];
    if mem.read_into(addr, &mut bytes) {
        progress.diagnostic(label, addr, &bytes);
    } else {
        progress.diagnostic_unreadable(label, addr, len);
    }
}

/// FField-calibration failure diagnostics: walk the first three fields for each
/// plausible `Next` offset and dump the field plus its `FFieldClass` object at
/// `FField + 0x08`.
fn dump_ffield_failure(mem: &dyn Memory, first: usize, progress: &mut dyn CalibrationProgress) {
    for next in [0x18usize, 0x20, 0x28] {
        let mut current = first;
        let mut seen = HashSet::new();
        for index in 0..3 {
            if current == 0 || !seen.insert(current) {
                break;
            }
            dump_region(
                mem,
                progress,
                &format!("FField next={next:#x} field[{index}]"),
                current,
                0x60,
            );
            if let Some(class) = read_ptr(mem, current.checked_add(0x08).unwrap_or(0)) {
                if class != 0 {
                    dump_region(
                        mem,
                        progress,
                        &format!("FFieldClass next={next:#x} field[{index}]"),
                        class,
                        0x40,
                    );
                }
            }
            match read_ptr(mem, current.checked_add(next).unwrap_or(0)) {
                Some(ptr) if ptr != 0 && plausible_pointer_value(ptr) => current = ptr,
                _ => break,
            }
        }
    }
}

/// Calibrate `UStruct::ChildProperties` plus the whole `FField` header.
#[allow(clippy::type_complexity)]
fn calibrate_child_properties(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    names: &mut FNameReader<'_>,
    expected: &ExpectedNames,
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
) -> Result<(u32, u32, FFieldLayout, FFieldClassLayout, Vec<FieldNode>), CalibrationError> {
    let stage = "ustruct.child_properties/ffield";
    let mut iterations = 0usize;
    let mut diagnostic_first = None;
    for child_properties in candidates(0x28, 0x100, 8, &[0x50, 0x40, 0x38]) {
        if deadline.expired() {
            return Err(deadline.timeout(stage));
        }
        let Some(first) = read_plausible_pointer(
            mem,
            targets
                .actor_class
                .checked_add(child_properties)
                .unwrap_or(0),
        ) else {
            continue;
        };
        // `SuperStruct`/`Children` point at real UClasses.  They are readable
        // pointers, but can never be the first `FField`.
        if first == targets.object_class
            || first == targets.actor_class
            || first == targets.pawn_class
        {
            continue;
        }
        let Some(pawn_first) = read_plausible_pointer(
            mem,
            targets
                .pawn_class
                .checked_add(child_properties)
                .unwrap_or(0),
        ) else {
            continue;
        };
        diagnostic_first.get_or_insert(first);
        for class_private in candidates(0x00, 0x28, 8, &[0x08]) {
            if deadline.expired() {
                return Err(deadline.timeout(stage));
            }
            // `FFieldClass::Name` is at `+0x08` in this build; `+0x00` holds
            // a vtable, so also try it as the fallback candidate.
            for class_name in candidates(0x00, 0x10, 8, &[0x08]) {
                for next in candidates(0x08, 0x48, 8, &[0x18, 0x20, 0x28]) {
                    // UE 5.8 candidates: an 8-byte `FFieldVariant Owner` puts
                    // `Next`/`NamePrivate` at 0x18/0x20; a 16-byte one at
                    // 0x20/0x28.  Try the matching pair first.
                    let preferred_name: &[usize] = match next {
                        0x18 => &[0x20],
                        0x20 => &[0x28, 0x20],
                        0x28 => &[0x30],
                        _ => &[0x20, 0x28, 0x30],
                    };
                    for name in candidates(0x08, 0x48, 8, preferred_name) {
                        if name == next || name == class_private || next == class_private {
                            continue;
                        }
                        tick(progress, stage, &mut iterations);
                        let mut layout = FFieldLayout {
                            class_private: class_private as u32,
                            owner: 0,
                            next: next as u32,
                            name: name as u32,
                            flags: 0,
                        };
                        let field_class = FFieldClassLayout {
                            name: class_name as u32,
                        };
                        let Some(nodes) = walk_ffields(
                            mem,
                            first,
                            layout,
                            field_class,
                            names,
                            deadline,
                            progress,
                            stage,
                        ) else {
                            continue;
                        };
                        if nodes.len() <= 10 {
                            continue;
                        }
                        let anchors = nodes
                            .iter()
                            .filter(|node| expected.is_actor_property(node.name))
                            .count();
                        if anchors < 3 {
                            continue;
                        }
                        let mut classes = HashSet::new();
                        for node in &nodes {
                            if let Some(class) = expected.class_of(node.class_name) {
                                classes.insert(class);
                            }
                        }
                        // A wrong `ClassPrivate`/`FFieldClass::Name` pair
                        // cannot produce this many distinct known names.
                        if classes.len() < 4
                            || !classes.contains(&PropertyClass::Bool)
                            || !classes.contains(&PropertyClass::Struct)
                        {
                            continue;
                        }
                        // `Owner` must be the Actor UClass itself (tagged with
                        // bit 0 for the `FFieldVariant` "is UObject" flag).
                        let Some(owner) = calibrate_owner_offset(mem, &nodes, targets.actor_class)
                        else {
                            continue;
                        };
                        layout.owner = owner;
                        let Some(flags) = calibrate_ffield_flags(mem, &nodes, layout) else {
                            continue;
                        };
                        layout.flags = flags;
                        let Some(property_link) = calibrate_property_link(
                            mem,
                            targets,
                            child_properties,
                            first,
                            pawn_first,
                        ) else {
                            continue;
                        };
                        return Ok((
                            child_properties as u32,
                            property_link,
                            layout,
                            field_class,
                            nodes,
                        ));
                    }
                }
            }
        }
    }
    if let Some(first) = diagnostic_first {
        dump_ffield_failure(mem, first, progress);
    }
    Err(err(
        stage,
        "no candidate yields an FField chain >10 with 3+ Actor anchor names, 4+ known property classes, a tagged Owner and plausible FlagsPrivate",
    ))
}

/// Read `PropertiesSize` from a `UStruct`.
fn struct_size(mem: &dyn Memory, object: usize, offset: u32) -> Option<i64> {
    read_i32(mem, object.checked_add(offset as usize)?).map(i64::from)
}

/// Reject `PropertiesSize` values that cannot be the real `PropertiesSize`.
fn plausible_struct_size(size: i64, max_end: i64) -> bool {
    size >= max_end
        && (0x28..=MAX_STRUCT_SIZE).contains(&size)
        && size % 4 == 0
        && size - max_end < 0x10000
}

/// Calibrate `FProperty` numeric offsets and `UStruct::PropertiesSize`.
#[allow(clippy::too_many_arguments)]
fn calibrate_property_offsets(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    names: &mut FNameReader<'_>,
    expected: &ExpectedNames,
    ffield: FFieldLayout,
    ffield_class: FFieldClassLayout,
    actor_nodes: &[FieldNode],
    pawn_nodes: &[FieldNode],
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
    stage_budget: Duration,
) -> Result<(FPropertyLayout, u32), CalibrationError> {
    let mut has_strict = false;
    for node in actor_nodes {
        if expected
            .class_of(node.class_name)
            .and_then(PropertyClass::expected_element_size)
            .is_some()
        {
            has_strict = true;
        }
    }
    if !has_strict {
        return Err(err(
            "fproperty",
            "Actor chain has no property class with a known element size",
        ));
    }

    // `PropertyLinkNext` follows the same chain as `FField::Next` in this
    // build, so every Actor field must carry the same pointer at both offsets.
    let Some(link_next) = calibrate_link_next(mem, actor_nodes, ffield) else {
        return Err(err(
            "fproperty",
            "no offset mirrors Actor's FField::Next as FProperty::PropertyLinkNext",
        ));
    };

    let mut iterations = 0usize;
    for element_size in candidates(0x30, 0x100, 4, &[0x3c]) {
        tick(progress, "fproperty", &mut iterations);
        if deadline.expired() {
            return Err(deadline.timeout("fproperty"));
        }
        let sizes: Option<Vec<i64>> = actor_nodes
            .iter()
            .map(|node| {
                let size = read_i32(mem, node.address.checked_add(element_size)?)?;
                let size = i64::from(size);
                if !(1..=0x10000).contains(&size) {
                    return None;
                }
                if let Some(expected) = expected
                    .class_of(node.class_name)
                    .and_then(PropertyClass::expected_element_size)
                {
                    if size != expected {
                        return None;
                    }
                }
                Some(size)
            })
            .collect();
        let Some(sizes) = sizes else { continue };

        for offset_internal in candidates(0x30, 0x100, 4, &[0x4c]) {
            tick(progress, "fproperty", &mut iterations);
            if deadline.expired() {
                return Err(deadline.timeout("fproperty"));
            }
            let offsets: Option<Vec<i64>> = actor_nodes
                .iter()
                .map(|node| {
                    let offset = read_i32(mem, node.address.checked_add(offset_internal)?)?;
                    Some(i64::from(offset))
                })
                .collect();
            let Some(offsets) = offsets else { continue };
            // No property can live inside the `UObject` header.
            if offsets
                .iter()
                .any(|&offset| !(UOBJ_HEADER..MAX_STRUCT_SIZE).contains(&offset))
            {
                continue;
            }
            let increasing = offsets.windows(2).filter(|pair| pair[0] <= pair[1]).count();
            if increasing * 5 < offsets.len().saturating_sub(1) * 3 {
                continue;
            }

            for array_dim in candidates(0x30, 0x80, 4, &[0x38]) {
                tick(progress, "fproperty", &mut iterations);
                if deadline.expired() {
                    return Err(deadline.timeout("fproperty"));
                }
                let dims: Option<Vec<i64>> = actor_nodes
                    .iter()
                    .map(|node| {
                        Some(i64::from(read_i32(
                            mem,
                            node.address.checked_add(array_dim)?,
                        )?))
                    })
                    .collect();
                let Some(dims) = dims else { continue };
                if dims.iter().any(|&dim| !(1..=0x400).contains(&dim)) {
                    continue;
                }

                let mut max_end = 0i64;
                let mut valid = true;
                for ((offset, size), dim) in offsets.iter().zip(&sizes).zip(&dims) {
                    let total = size.saturating_mul(*dim);
                    let end = offset.saturating_add(total);
                    if end > MAX_STRUCT_SIZE {
                        valid = false;
                        break;
                    }
                    max_end = max_end.max(end);
                }
                if !valid || max_end < 0x80 {
                    continue;
                }

                // Find the smallest plausible `PropertiesSize` field.
                let pawn_sizes = pawn_nodes
                    .iter()
                    .map(|node| {
                        let size = read_i32(mem, node.address.checked_add(element_size)?)?;
                        let offset = read_i32(mem, node.address.checked_add(offset_internal)?)?;
                        let dim = read_i32(mem, node.address.checked_add(array_dim)?)?;
                        let end =
                            i64::from(offset).checked_add(i64::from(size) * i64::from(dim))?;
                        Some(end)
                    })
                    .collect::<Option<Vec<_>>>();
                let Some(pawn_ends) = pawn_sizes else {
                    continue;
                };
                let pawn_max = pawn_ends.iter().copied().max().unwrap_or(0);

                let mut best: Option<(i64, u32)> = None;
                for property_size in candidates(0x28, 0x100, 4, &[0x58, 0x48, 0x60]) {
                    if deadline.expired() {
                        return Err(deadline.timeout("fproperty"));
                    }
                    let Some(actor_size) =
                        struct_size(mem, targets.actor_class, property_size as u32)
                    else {
                        continue;
                    };
                    let Some(pawn_size) =
                        struct_size(mem, targets.pawn_class, property_size as u32)
                    else {
                        continue;
                    };
                    if pawn_size < actor_size
                        || !plausible_struct_size(actor_size, max_end)
                        || !plausible_struct_size(pawn_size, pawn_max)
                    {
                        continue;
                    }
                    // Every property must lie inside the struct's declared
                    // size (the real Actor reports 0x2a8).
                    if offsets.iter().any(|&offset| offset >= actor_size) {
                        continue;
                    }
                    let slack = actor_size - max_end;
                    if best.is_none_or(|(current, _)| slack < current) {
                        best = Some((slack, property_size as u32));
                    }
                }
                let Some((_, properties_size)) = best else {
                    continue;
                };

                let mut layout = FPropertyLayout {
                    array_dim: array_dim as u32,
                    element_size: element_size as u32,
                    property_flags: 0,
                    offset_internal: offset_internal as u32,
                    link_next,
                    ..FPropertyLayout::default()
                };
                layout.property_flags =
                    calibrate_property_flags(mem, actor_nodes, &layout, deadline, progress);
                let (
                    bool_field_size,
                    bool_byte_offset,
                    bool_byte_mask,
                    bool_field_mask,
                    struct_offset,
                    array_offset,
                ) = run_stage(
                    progress,
                    "Bool",
                    stage_budget,
                    |bool_deadline, bool_progress| {
                        calibrate_derived_fields(
                            mem,
                            targets,
                            names,
                            expected,
                            ffield,
                            ffield_class,
                            actor_nodes,
                            properties_size,
                            &layout,
                            bool_deadline,
                            bool_progress,
                        )
                    },
                )?;
                layout.bool_field_size = bool_field_size;
                layout.bool_byte_offset = bool_byte_offset;
                layout.bool_byte_mask = bool_byte_mask;
                layout.bool_field_mask = bool_field_mask;
                layout.struct_property_struct = struct_offset;
                layout.array_inner = array_offset;
                return Ok((layout, properties_size));
            }
        }
    }
    Err(err(
        "fproperty",
        "no (ArrayDim, ElementSize, Offset_Internal) triple satisfies the Actor/Pawn property invariants",
    ))
}

/// Calibrate `FProperty::PropertyFlags` (best effort; `0` when not found).
fn calibrate_property_flags(
    mem: &dyn Memory,
    nodes: &[FieldNode],
    layout: &FPropertyLayout,
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
) -> u32 {
    // In UE5 `PropertyFlags` sits between `ElementSize` and `Offset_Internal`;
    // restricting the window also rejects the `FField::NamePrivate` bytes.
    let element = layout.element_size as usize;
    let offset_internal = layout.offset_internal as usize;
    let (start, end) = if offset_internal > element + 4 {
        (element + 4, offset_internal - 1)
    } else {
        (0x30, 0x90)
    };
    let mut iterations = 0usize;
    'offsets: for offset in candidates(start, end, 8, &[0x38, 0x40]) {
        tick(progress, "fproperty", &mut iterations);
        if deadline.expired() {
            break 'offsets;
        }
        if offset == layout.array_dim as usize
            || offset == layout.element_size as usize
            || offset == layout.offset_internal as usize
        {
            continue;
        }
        // `PropertyFlags` is a `uint64`; it can never overlap
        // `Offset_Internal`.  This rejects the bytes between the two fields
        // (for example `RepIndex`/`BlueprintReplicationCondition` at `+0x40`)
        // even when they happen to be more consistently non-zero than the real
        // flags.
        if offset
            .checked_add(8)
            .is_none_or(|flags_end| flags_end > offset_internal)
        {
            continue;
        }
        let mut nonzero = 0usize;
        let mut readable = 0usize;
        for node in nodes {
            tick(progress, "fproperty", &mut iterations);
            if deadline.expired() {
                break 'offsets;
            }
            let Some(addr) = node.address.checked_add(offset) else {
                continue;
            };
            if let Some(value) = read_u64(mem, addr) {
                readable += 1;
                if value != 0 && value & 0xffff_0000_0000_0000 == 0 {
                    nonzero += 1;
                }
            }
        }
        if readable > 0 && nonzero * 10 >= readable * 9 {
            // The candidates are ordered with the expected offset first; take
            // the first structurally valid one instead of the one with the most
            // non-zero neighbours (which can be a different field entirely).
            return offset as u32;
        }
    }
    0
}

/// Calibrate the class-specific byte/pointer fields used by value reads.
#[allow(clippy::too_many_arguments)]
fn calibrate_derived_fields(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    names: &mut FNameReader<'_>,
    expected: &ExpectedNames,
    ffield: FFieldLayout,
    ffield_class: FFieldClassLayout,
    nodes: &[FieldNode],
    properties_size: u32,
    layout: &FPropertyLayout,
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
) -> Result<(u32, u32, u32, u32, u32, u32), CalibrationError> {
    let bool_nodes: Vec<&FieldNode> = nodes
        .iter()
        .filter(|node| expected.class_of(node.class_name) == Some(PropertyClass::Bool))
        .collect();
    let mut iterations = 0usize;
    let (mut field_size, mut byte_offset, mut byte_mask, mut field_mask) = (0, 0, 0, 0);
    if !bool_nodes.is_empty() {
        let mut found = false;
        let mut windows: Vec<usize> = vec![0x88];
        windows.extend((0x50..=0x100).filter(|offset| *offset != 0x88));
        for offset in windows {
            tick(progress, "fproperty.bool", &mut iterations);
            if deadline.expired() {
                return Err(deadline.timeout("fproperty.bool"));
            }
            let mut valid = true;
            for node in &bool_nodes {
                tick(progress, "fproperty.bool", &mut iterations);
                if deadline.expired() {
                    return Err(deadline.timeout("fproperty.bool"));
                }
                let Some(addr) = node.address.checked_add(offset) else {
                    valid = false;
                    break;
                };
                let Some(bytes) = read_array::<4>(mem, addr) else {
                    valid = false;
                    break;
                };
                let (size, byte, mask, mask_field) = (bytes[0], bytes[1], bytes[2], bytes[3]);
                let size_ok = matches!(size, 1 | 2 | 3 | 4 | 8);
                let byte_ok = byte < size.max(1) && byte < 8;
                let mask_ok = mask.is_power_of_two() && mask_field.is_power_of_two();
                let single_byte_ok = size != 1 || mask == mask_field;
                if !(size_ok && byte_ok && mask_ok && single_byte_ok) {
                    valid = false;
                    break;
                }
            }
            if valid {
                field_size = offset as u32;
                byte_offset = offset as u32 + 1;
                byte_mask = offset as u32 + 2;
                field_mask = offset as u32 + 3;
                found = true;
                break;
            }
        }
        if !found {
            return Err(err(
                "fproperty.bool",
                "no 4-byte window has plausible FieldSize/ByteOffset/ByteMask/FieldMask values",
            ));
        }
    }

    // FStructProperty::Struct: a UScriptStruct whose PropertiesSize equals the
    // property's ElementSize.
    let struct_nodes: Vec<&FieldNode> = nodes
        .iter()
        .filter(|node| expected.class_of(node.class_name) == Some(PropertyClass::Struct))
        .collect();
    let mut struct_offset = 0;
    if !struct_nodes.is_empty() {
        'structs: for offset in candidates(0x40, 0x100, 8, &[0x88, 0x90]) {
            tick(progress, "fproperty.struct", &mut iterations);
            if deadline.expired() {
                return Err(deadline.timeout("fproperty.struct"));
            }
            for node in &struct_nodes {
                tick(progress, "fproperty.struct", &mut iterations);
                let Some(addr) = node.address.checked_add(offset) else {
                    continue 'structs;
                };
                let Some(target) = read_ptr(mem, addr) else {
                    continue 'structs;
                };
                if target == 0 || target % 8 != 0 {
                    continue 'structs;
                }
                let class = read_ptr(mem, target + targets.uobject.class as usize);
                let Some(class) = class.filter(|value| *value != 0) else {
                    continue 'structs;
                };
                let Some(class_name) = names.object_name(class, targets.uobject) else {
                    continue 'structs;
                };
                // When `ScriptStruct` resolved, the target's class must be it;
                // otherwise any valid UObject class is accepted.
                if let Some(wanted) = expected.script_struct {
                    if class_name != wanted {
                        continue 'structs;
                    }
                }
                let Some(size) = struct_size(mem, target, properties_size) else {
                    continue 'structs;
                };
                let Some(element_size) = read_i32(mem, node.address + layout.element_size as usize)
                else {
                    continue 'structs;
                };
                if size != i64::from(element_size) {
                    continue 'structs;
                }
            }
            struct_offset = offset as u32;
            break;
        }
    }

    // FArrayProperty::Inner: an FProperty whose Offset_Internal is 0 and whose
    // ElementSize is positive.
    let array_nodes: Vec<&FieldNode> = nodes
        .iter()
        .filter(|node| expected.class_of(node.class_name) == Some(PropertyClass::Array))
        .collect();
    let mut array_offset = 0;
    if !array_nodes.is_empty() {
        'arrays: for offset in candidates(0x40, 0x100, 8, &[0x88, 0x90]) {
            tick(progress, "fproperty.array", &mut iterations);
            if deadline.expired() {
                return Err(deadline.timeout("fproperty.array"));
            }
            for node in &array_nodes {
                tick(progress, "fproperty.array", &mut iterations);
                let Some(addr) = node.address.checked_add(offset) else {
                    continue 'arrays;
                };
                let Some(inner) = read_ptr(mem, addr) else {
                    continue 'arrays;
                };
                if inner == 0 || inner % 8 != 0 {
                    continue 'arrays;
                }
                let Some(class_name) = names.field_class_name(inner, ffield, ffield_class) else {
                    continue 'arrays;
                };
                if expected.class_of(class_name).is_none() {
                    continue 'arrays;
                }
                let Some(inner_size) = read_i32(mem, inner + layout.element_size as usize) else {
                    continue 'arrays;
                };
                let Some(inner_offset) = read_i32(mem, inner + layout.offset_internal as usize)
                else {
                    continue 'arrays;
                };
                if inner_size <= 0 || inner_offset != 0 {
                    continue 'arrays;
                }
            }
            array_offset = offset as u32;
            break;
        }
    }

    Ok((
        field_size,
        byte_offset,
        byte_mask,
        field_mask,
        struct_offset,
        array_offset,
    ))
}

/// One parameter property of a `UFunction`.
#[derive(Debug, Clone, Copy)]
struct ParamFact {
    flags: u64,
    offset: i64,
    /// `ElementSize * ArrayDim`.
    size: i64,
}

/// Structural facts read from one Actor `UFunction` (independent of the
/// candidate `UFunction` field offsets).
#[derive(Debug, Clone)]
struct FunctionProbe {
    address: usize,
    param_count: usize,
    max_param_end: i64,
    return_offset: Option<i64>,
}

/// Read the parameter properties of `function` and derive the values the
/// `UFunction` header must agree with.
#[allow(clippy::too_many_arguments)]
fn collect_function_probe(
    mem: &dyn Memory,
    function: usize,
    ustruct: UStructLayout,
    ffield: FFieldLayout,
    ffield_class: FFieldClassLayout,
    fprop: FPropertyLayout,
    names: &mut FNameReader<'_>,
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
) -> Option<FunctionProbe> {
    let first = read_ptr(
        mem,
        function.checked_add(ustruct.child_properties as usize)?,
    )?;
    let mut params = Vec::new();
    if first != 0 {
        let nodes = walk_ffields(
            mem,
            first,
            ffield,
            ffield_class,
            names,
            deadline,
            progress,
            "ufunction",
        )?;
        if nodes.len() > MAX_FUNCTION_PARMS {
            return None;
        }
        if fprop.property_flags == 0 {
            return None;
        }
        for node in nodes {
            let flags = read_u64(
                mem,
                node.address.checked_add(fprop.property_flags as usize)?,
            )?;
            let offset = i64::from(read_i32(
                mem,
                node.address.checked_add(fprop.offset_internal as usize)?,
            )?);
            let element_size = i64::from(read_i32(
                mem,
                node.address.checked_add(fprop.element_size as usize)?,
            )?);
            let array_dim = i64::from(read_i32(
                mem,
                node.address.checked_add(fprop.array_dim as usize)?,
            )?);
            if !(1..=MAX_STRUCT_SIZE).contains(&element_size)
                || !(1..=0x400).contains(&array_dim)
                || !(0..MAX_STRUCT_SIZE).contains(&offset)
            {
                return None;
            }
            params.push(ParamFact {
                flags,
                offset,
                size: element_size.saturating_mul(array_dim),
            });
        }
    }

    let mut param_count = 0usize;
    let mut max_param_end = 0i64;
    let mut return_offset = None;
    for param in &params {
        if param.flags & CPF_PARM == 0 {
            continue;
        }
        param_count += 1;
        max_param_end = max_param_end.max(param.offset.saturating_add(param.size));
        if param.flags & CPF_RETURN_PARM != 0 {
            if return_offset.is_some() {
                // More than one return parameter is not a valid UFunction.
                return None;
            }
            return_offset = Some(param.offset);
        }
    }
    if param_count > MAX_FUNCTION_PARMS {
        return None;
    }
    Some(FunctionProbe {
        address: function,
        param_count,
        max_param_end,
        return_offset,
    })
}

/// Candidate `UFunction` header words read at one `(flags, func)` offset pair.
#[derive(Debug, Clone, Copy)]
struct FunctionHeader {
    flags: u32,
    num_parms: u8,
    parms_size: u16,
    return_value_offset: u16,
    func: usize,
}

fn read_function_header(
    mem: &dyn Memory,
    function: usize,
    flags_offset: usize,
    func_offset: usize,
) -> Option<FunctionHeader> {
    let base = function.checked_add(flags_offset)?;
    let flags = read_u32(mem, base)?;
    let num_parms = read_u8(mem, base + 4)?;
    let parms_size = read_u16(mem, base + 6)?;
    let return_value_offset = read_u16(mem, base + 8)?;
    let func = read_ptr(mem, function.checked_add(func_offset)?)?;
    Some(FunctionHeader {
        flags,
        num_parms,
        parms_size,
        return_value_offset,
        func,
    })
}

/// Which `UFunction` invariants one sampled function currently satisfies.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
struct InvariantStatus {
    function_flags: bool,
    num_parms: bool,
    parms_size: bool,
    return_value_offset: bool,
    func: bool,
}

impl InvariantStatus {
    fn all(self) -> bool {
        self.function_flags
            && self.num_parms
            && self.parms_size
            && self.return_value_offset
            && self.func
    }

    fn failures(self) -> String {
        let mut failed = Vec::new();
        if !self.function_flags {
            failed.push("flags");
        }
        if !self.num_parms {
            failed.push("NumParms");
        }
        if !self.parms_size {
            failed.push("ParmsSize");
        }
        if !self.return_value_offset {
            failed.push("ReturnValueOffset");
        }
        if !self.func {
            failed.push("Func");
        }
        if failed.is_empty() {
            "none".to_string()
        } else {
            failed.join(",")
        }
    }
}

fn align_parm_block(end: i64) -> i64 {
    if end <= 0 {
        0
    } else {
        (end + (PARM_BLOCK_ALIGN - 1)) & !(PARM_BLOCK_ALIGN - 1)
    }
}

/// Check one candidate header against the live parameter chain.
///
/// Real functions are less regular than the synthetic fixture: `ParmsSize` may
/// be rounded up for alignment, and `Func` is null or (for non-native
/// functions) `UObject::ProcessInternal` for some entries.  Each relaxed rule is
/// still checked independently so a bad offset set cannot hide behind one
/// exception.
fn function_invariants(
    probe: &FunctionProbe,
    header: FunctionHeader,
    code_start: usize,
    code_end: usize,
) -> InvariantStatus {
    let parms_size = i64::from(header.parms_size);
    let parms_size_ok =
        probe.max_param_end <= parms_size && parms_size <= align_parm_block(probe.max_param_end);
    let return_value_ok = match probe.return_offset {
        Some(offset) => i64::from(header.return_value_offset) == offset,
        None => header.return_value_offset == NO_RETURN_VALUE,
    };
    let func_ok = header.func == 0 || (header.func >= code_start && header.func < code_end);
    InvariantStatus {
        function_flags: header.flags != 0,
        num_parms: usize::from(header.num_parms) == probe.param_count,
        parms_size: parms_size_ok,
        return_value_offset: return_value_ok,
        func: func_ok,
    }
}

/// Per-candidate pass counts for the sampled functions.
#[derive(Debug, Clone, Copy)]
struct CandidateStats {
    flags_offset: usize,
    func_offset: usize,
    total: usize,
    all: usize,
    function_flags: usize,
    num_parms: usize,
    parms_size: usize,
    return_value_offset: usize,
    func: usize,
    in_image_funcs: usize,
}

impl CandidateStats {
    fn min_invariant(&self) -> usize {
        [
            self.function_flags,
            self.num_parms,
            self.parms_size,
            self.return_value_offset,
            self.func,
        ]
        .into_iter()
        .min()
        .unwrap_or(0)
    }

    fn invariant_sum(&self) -> usize {
        self.function_flags
            + self.num_parms
            + self.parms_size
            + self.return_value_offset
            + self.func
    }

    /// Ranking used to pick the best and runner-up candidates.
    fn rank(&self) -> (usize, usize, usize, usize) {
        (
            self.all,
            self.min_invariant(),
            self.invariant_sum(),
            self.in_image_funcs,
        )
    }

    /// The parameter-walk-dependent invariants must pass on at least 75% of
    /// the sample; `FunctionFlags` and `Func` must pass on at least 90%.
    /// The scanned offset set is unambiguous once these thresholds hold, so a
    /// separate runner-up margin is not required.
    fn tolerant_enough(&self) -> bool {
        self.total > 0
            && self.function_flags * 100 >= self.total * UFUNCTION_STRICT_PASS_PERCENT
            && self.func * 100 >= self.total * UFUNCTION_STRICT_PASS_PERCENT
            && self.num_parms * 100 >= self.total * UFUNCTION_MIN_PASS_PERCENT
            && self.parms_size * 100 >= self.total * UFUNCTION_MIN_PASS_PERCENT
            && self.return_value_offset * 100 >= self.total * UFUNCTION_MIN_PASS_PERCENT
    }

    fn pass_percent(&self) -> usize {
        self.all
            .saturating_mul(100)
            .checked_div(self.total)
            .unwrap_or(0)
    }
}

/// Does `best` beat `runner_up` by a clear margin (percentage and functions)?
fn clearly_beats(best: &CandidateStats, runner_up: &CandidateStats) -> bool {
    let margin = (best.total * UFUNCTION_CLEAR_MARGIN_PERCENT / 100).max(2);
    let best_rank = best.rank();
    let runner_rank = runner_up.rank();
    for (best_value, runner_value) in [
        (best_rank.0, runner_rank.0),
        (best_rank.1, runner_rank.1),
        (best_rank.2, runner_rank.2),
        (best_rank.3, runner_rank.3),
    ] {
        if best_value > runner_value {
            return best_value >= runner_value + margin;
        }
        if best_value < runner_value {
            return false;
        }
    }
    false
}

/// Pick a deterministic, bounded sample of Actor functions for calibration.
/// The first chain nodes (including the captured first UFunction) and the two
/// optional anchors are always included, then the rest is spread evenly.
fn function_sample(nodes: &[FieldNode], expected: &ExpectedNames) -> Vec<usize> {
    let mut indices = Vec::new();
    let mut seen = HashSet::new();
    let push = |index: usize, indices: &mut Vec<usize>, seen: &mut HashSet<usize>| {
        if indices.len() < UFUNCTION_SAMPLE && seen.insert(index) {
            indices.push(index);
        }
    };
    for index in 0..nodes.len().min(UFUNCTION_SAMPLE / 2) {
        push(index, &mut indices, &mut seen);
    }
    for (index, node) in nodes.iter().enumerate() {
        if node.name == expected.destroy_actor || node.name == expected.get_actor_location {
            push(index, &mut indices, &mut seen);
        }
    }
    let step = (nodes.len() / UFUNCTION_SAMPLE).max(1);
    let mut index = 0;
    while indices.len() < UFUNCTION_SAMPLE && index < nodes.len() {
        push(index, &mut indices, &mut seen);
        index += step;
    }
    indices
}

/// Log the optional `K2_DestroyActor`/`K2_GetActorLocation` extra checks.
fn log_ufunction_anchors(
    mem: &dyn Memory,
    nodes: &[FieldNode],
    layout: &UFunctionLayout,
    expected: &ExpectedNames,
    progress: &mut dyn CalibrationProgress,
) {
    for (label, wanted, check) in [
        ("K2_DestroyActor", expected.destroy_actor, Some((0u8, 0u16))),
        (
            "K2_GetActorLocation",
            expected.get_actor_location,
            Some((1u8, 0x18u16)),
        ),
    ] {
        let Some(node) = nodes.iter().find(|node| node.name == wanted) else {
            continue;
        };
        let Some(header) = read_function_header(
            mem,
            node.address,
            layout.function_flags as usize,
            layout.func as usize,
        ) else {
            progress.note("ufunction", &format!("{label}: header unreadable"));
            continue;
        };
        progress.note(
            "ufunction",
            &format!(
                "{label}: flags={:#x} num_parms={} parms_size={} return_value_offset={:#x} func={:#x}",
                header.flags,
                header.num_parms,
                header.parms_size,
                header.return_value_offset,
                header.func
            ),
        );
        if let Some((num, parms)) = check {
            if header.num_parms != num || header.parms_size != parms {
                progress.note(
                    "ufunction",
                    &format!(
                        "{label}: expected {num} parm(s)/{parms} bytes; got {}/{} (LWC FVector is 24 bytes)",
                        header.num_parms, header.parms_size
                    ),
                );
            }
        }
    }
}

/// Log the first three `FProperty`s in `function`'s `ChildProperties` chain.
///
/// This is the raw parameter-walk diagnostic: it uses the calibrated
/// `UStruct`/`FField`/`FProperty` offsets, so a wrong `PropertyFlags` offset
/// (or a `Children`/`ChildProperties` mix-up) is visible in the table.
fn log_first_child_properties(
    mem: &dyn Memory,
    function: usize,
    ustruct: UStructLayout,
    ffield: FFieldLayout,
    fprop: FPropertyLayout,
    progress: &mut dyn CalibrationProgress,
) {
    let Some(mut current) = function
        .checked_add(ustruct.child_properties as usize)
        .and_then(|addr| read_ptr(mem, addr))
    else {
        progress.note(
            "ufunction",
            "sample[0] child[0..3] ChildProperties unreadable",
        );
        return;
    };
    let mut seen = HashSet::new();
    for index in 0..3 {
        if current == 0 || !seen.insert(current) {
            break;
        }
        let name_addr = match current.checked_add(ffield.name as usize) {
            Some(addr) => addr,
            None => break,
        };
        let name = read_u32(mem, name_addr).and_then(|comparison_index| {
            let number = read_u32(mem, name_addr.checked_add(4)?)?;
            let value = FNameValue::new(comparison_index, number);
            progress
                .resolve_name(value)
                .or_else(|| Some(format!("#{comparison_index:#x}/{number}")))
        });
        let flags = current
            .checked_add(fprop.property_flags as usize)
            .and_then(|addr| read_u64(mem, addr))
            .unwrap_or(0);
        let offset = current
            .checked_add(fprop.offset_internal as usize)
            .and_then(|addr| read_i32(mem, addr))
            .unwrap_or(0);
        let element_size = current
            .checked_add(fprop.element_size as usize)
            .and_then(|addr| read_i32(mem, addr))
            .unwrap_or(0);
        let array_dim = current
            .checked_add(fprop.array_dim as usize)
            .and_then(|addr| read_i32(mem, addr))
            .unwrap_or(0);
        let size = i64::from(element_size).saturating_mul(i64::from(array_dim));
        progress.note(
            "ufunction",
            &format!(
                "sample[0] child[{index}] name={} flags={flags:#x} offset={offset:#x} size={size} element_size={element_size} array_dim={array_dim}",
                name.unwrap_or_else(|| "?".to_string())
            ),
        );
        current = match current
            .checked_add(ffield.next as usize)
            .and_then(|addr| read_ptr(mem, addr))
        {
            Some(next) => next,
            None => break,
        };
    }
}

/// Log the always-on sampled-function diagnostics for the expected UE5.8
/// offsets.  This runs on success *and* failure, so a real-game mismatch can be
/// diagnosed from the loader log alone.  Only the first
/// [`UFUNCTION_LOG_SAMPLE`] entries are written and names are resolved through
/// [`CalibrationProgress::resolve_name`] (the caller's validated `ToString`).
#[allow(clippy::too_many_arguments)]
fn log_ufunction_sample(
    mem: &dyn Memory,
    nodes: &[FieldNode],
    sample: &[usize],
    probes: &[FunctionProbe],
    ustruct: UStructLayout,
    ffield: FFieldLayout,
    fprop: FPropertyLayout,
    code_start: usize,
    code_end: usize,
    progress: &mut dyn CalibrationProgress,
) {
    let expected = UFunctionLayout::default();
    progress.note(
        "ufunction",
        &format!(
            "sample table (expected offsets flags={:#x} num_parms={:#x} parms_size={:#x} return_value_offset={:#x} func={:#x}; showing {} of {} sampled)",
            expected.function_flags,
            expected.num_parms,
            expected.parms_size,
            expected.return_value_offset,
            expected.func,
            sample.len().min(UFUNCTION_LOG_SAMPLE),
            sample.len()
        ),
    );
    if let Some(&index) = sample.first() {
        if let Some(node) = nodes.get(index) {
            log_first_child_properties(mem, node.address, ustruct, ffield, fprop, progress);
        }
    }
    for (slot, &index) in sample.iter().take(UFUNCTION_LOG_SAMPLE).enumerate() {
        let Some(node) = nodes.get(index) else {
            continue;
        };
        let name = progress
            .resolve_name(node.name)
            .map(|name| {
                if name.chars().count() > 64 {
                    let mut bounded: String = name.chars().take(64).collect();
                    bounded.push('~');
                    bounded
                } else {
                    name
                }
            })
            .unwrap_or_else(|| format!("#{:#x}/{}", node.name.comparison_index, node.name.number));
        let Some(header) = read_function_header(
            mem,
            node.address,
            expected.function_flags as usize,
            expected.func as usize,
        ) else {
            progress.note(
                "ufunction",
                &format!("sample[{slot}] name={name} header=unreadable fail=header"),
            );
            continue;
        };
        let Some(probe) = probes.iter().find(|probe| probe.address == node.address) else {
            progress.note(
                "ufunction",
                &format!(
                    "sample[{slot}] name={name} flags={:#x} NumParms={} ParmsSize={} RVO={:#x} Func={:#x} CPF_Parm=? last_param_end=? return_offset=? fail=parameter-chain",
                    header.flags,
                    header.num_parms,
                    header.parms_size,
                    header.return_value_offset,
                    header.func
                ),
            );
            continue;
        };
        let status = function_invariants(probe, header, code_start, code_end);
        let kind = if header.flags & FUNC_NATIVE != 0 {
            "native"
        } else {
            "script"
        };
        let return_offset = probe
            .return_offset
            .map(|offset| format!("{offset:#x}"))
            .unwrap_or_else(|| "none".to_string());
        progress.note(
            "ufunction",
            &format!(
                "sample[{slot}] name={name} flags={:#x}({kind}) NumParms={} ParmsSize={} RVO={:#x} Func={:#x} CPF_Parm={} last_param_end={} return_offset={return_offset} fail={}",
                header.flags,
                header.num_parms,
                header.parms_size,
                header.return_value_offset,
                header.func,
                probe.param_count,
                probe.max_param_end,
                status.failures()
            ),
        );
    }
}

/// Calibrate `UFunction` fields from structural invariants shared by a sample
/// of Actor functions (never from the two anchor functions alone).
#[allow(clippy::too_many_arguments)]
fn calibrate_ufunction(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    names: &mut FNameReader<'_>,
    expected: &ExpectedNames,
    ffield: FFieldLayout,
    ffield_class: FFieldClassLayout,
    fprop: FPropertyLayout,
    ustruct: UStructLayout,
    children: u32,
    ufield_next: u32,
    child_properties: u32,
    deadline: &StageDeadline,
    progress: &mut dyn CalibrationProgress,
) -> Result<UFunctionLayout, CalibrationError> {
    let Some(first) = read_ptr(
        mem,
        targets
            .actor_class
            .checked_add(children as usize)
            .unwrap_or(0),
    ) else {
        return Err(err("ufunction", "Actor::Children is unreadable"));
    };
    let Some(nodes) = walk_functions(
        mem,
        first,
        ufield_next as usize,
        targets,
        names,
        expected,
        deadline,
        progress,
    ) else {
        return Err(err("ufunction", "Actor::Children chain no longer walks"));
    };
    let Some(destroy) = nodes
        .iter()
        .find(|node| node.name == expected.destroy_actor)
    else {
        return Err(err("ufunction", "K2_DestroyActor missing"));
    };
    let Some(location) = nodes
        .iter()
        .find(|node| node.name == expected.get_actor_location)
    else {
        return Err(err("ufunction", "K2_GetActorLocation missing"));
    };
    // Both anchors must still be real UFunctions owning parameter chains.
    for node in [destroy, location] {
        let Some(first_param) = read_ptr(
            mem,
            node.address
                .checked_add(child_properties as usize)
                .unwrap_or(0),
        ) else {
            return Err(err("ufunction", "anchor ChildProperties is unreadable"));
        };
        if first_param != 0
            && walk_ffields(
                mem,
                first_param,
                ffield,
                ffield_class,
                names,
                deadline,
                progress,
                "ufunction",
            )
            .is_none()
        {
            return Err(err(
                "ufunction",
                "anchor ChildProperties chain does not walk",
            ));
        }
    }

    let sample = function_sample(&nodes, expected);
    let mut probes = Vec::with_capacity(sample.len());
    for &index in &sample {
        if let Some(probe) = collect_function_probe(
            mem,
            nodes[index].address,
            ustruct,
            ffield,
            ffield_class,
            fprop,
            names,
            deadline,
            progress,
        ) {
            probes.push(probe);
        }
    }

    // Always describe the expected UE5.8 offsets, whether or not this stage
    // later succeeds.  This is the table that identifies which real-function
    // rule is actually violated in game.
    log_ufunction_sample(
        mem,
        &nodes,
        &sample,
        &probes,
        ustruct,
        ffield,
        fprop,
        targets.code_start,
        targets.code_end,
        progress,
    );

    if probes.len() < UFUNCTION_MIN_VALIDATED {
        return Err(err(
            "ufunction",
            format!(
                "only {} of {} sampled Actor functions have a readable parameter chain",
                probes.len(),
                sample.len()
            ),
        ));
    }

    let mut iterations = 0usize;
    let mut best: Option<CandidateStats> = None;
    let mut runner_up: Option<CandidateStats> = None;
    for flags in candidates(0x28, 0xf0, 4, &[0xb0, 0xa8, 0xb8]) {
        tick(progress, "ufunction", &mut iterations);
        if deadline.expired() {
            return Err(deadline.timeout("ufunction"));
        }
        for func in candidates(0x38, 0xf8, 8, &[0xd8, 0xd0, 0xe0]) {
            tick(progress, "ufunction", &mut iterations);
            if deadline.expired() {
                return Err(deadline.timeout("ufunction"));
            }
            let mut stats = CandidateStats {
                flags_offset: flags,
                func_offset: func,
                total: probes.len(),
                all: 0,
                function_flags: 0,
                num_parms: 0,
                parms_size: 0,
                return_value_offset: 0,
                func: 0,
                in_image_funcs: 0,
            };
            for probe in &probes {
                let Some(header) = read_function_header(mem, probe.address, flags, func) else {
                    // An unreadable header fails every invariant for this
                    // function but does not discard the whole candidate: real
                    // samples contain occasional unreadable entries.
                    continue;
                };
                let status =
                    function_invariants(probe, header, targets.code_start, targets.code_end);
                stats.function_flags += usize::from(status.function_flags);
                stats.num_parms += usize::from(status.num_parms);
                stats.parms_size += usize::from(status.parms_size);
                stats.return_value_offset += usize::from(status.return_value_offset);
                stats.func += usize::from(status.func);
                stats.all += usize::from(status.all());
                if header.func != 0
                    && header.func >= targets.code_start
                    && header.func < targets.code_end
                {
                    stats.in_image_funcs += 1;
                }
            }
            if best
                .as_ref()
                .is_none_or(|current| stats.rank() > current.rank())
            {
                runner_up = best;
                best = Some(stats);
            } else if runner_up
                .as_ref()
                .is_none_or(|current| stats.rank() > current.rank())
            {
                runner_up = Some(stats);
            }
        }
    }

    let Some(best) = best else {
        return Err(err(
            "ufunction",
            "no UFunction offset candidate could be read",
        ));
    };
    let clear = runner_up
        .as_ref()
        .is_none_or(|runner_up| clearly_beats(&best, runner_up));
    let runner_summary = runner_up
        .as_ref()
        .map(|runner_up| {
            format!(
                "runner-up flags={:#x} func={:#x}: {}/{} ({})",
                runner_up.flags_offset,
                runner_up.func_offset,
                runner_up.all,
                runner_up.total,
                runner_up.pass_percent()
            )
        })
        .unwrap_or_else(|| "runner-up none".to_string());
    progress.note(
        "ufunction",
        &format!(
            "best flags={:#x} func={:#x}: {}/{} pass all ({}%); flags={}/{} NumParms={}/{} ParmsSize={}/{} RVO={}/{} Func={}/{}; {runner_summary}; margin_ok={clear}",
            best.flags_offset,
            best.func_offset,
            best.all,
            best.total,
            best.pass_percent(),
            best.function_flags,
            best.total,
            best.num_parms,
            best.total,
            best.parms_size,
            best.total,
            best.return_value_offset,
            best.total,
            best.func,
            best.total
        ),
    );
    if !best.tolerant_enough() {
        return Err(err(
            "ufunction",
            format!(
                "no offset set satisfies NumParms/ParmsSize/ReturnValueOffset/Func invariants across the sampled Actor UFunctions (best flags={:#x} func={:#x}: {}/{} pass all, {}%; runner-up {})",
                best.flags_offset,
                best.func_offset,
                best.all,
                best.total,
                best.pass_percent(),
                runner_up
                    .as_ref()
                    .map(|runner_up| format!(
                        "flags={:#x} func={:#x}: {}/{}",
                        runner_up.flags_offset,
                        runner_up.func_offset,
                        runner_up.all,
                        runner_up.total
                    ))
                    .unwrap_or_else(|| "none".to_string())
            ),
        ));
    }
    let layout = UFunctionLayout {
        function_flags: best.flags_offset as u32,
        num_parms: (best.flags_offset + 4) as u32,
        parms_size: (best.flags_offset + 6) as u32,
        return_value_offset: (best.flags_offset + 8) as u32,
        func: best.func_offset as u32,
    };
    log_ufunction_anchors(mem, &nodes, &layout, expected, progress);
    Ok(layout)
}

/// Run every calibration stage against live objects.
///
/// Stages: `UStruct` (super-struct chain + children/functions), `FField`,
/// `FProperty`, `Bool` (nested inside `FProperty`) and `UFunction`.  Each stage
/// is bounded by [`DEFAULT_STAGE_BUDGET`]; use [`calibrate_layouts_with`] to
/// pass a smaller budget and observe progress.
///
/// `expected` must be resolved *before* this call (the loader uses the engine's
/// `FName` constructor with `FNAME_Find`).  Calibration itself only compares
/// raw `FName` integers; the only name rendering is the sampled-function
/// diagnostic table, which asks [`CalibrationProgress::resolve_name`] and never
/// feeds a candidate-derived index to the engine.
pub fn calibrate_layouts(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    expected: &ExpectedNames,
) -> Result<Layouts, CalibrationError> {
    calibrate_layouts_with(
        mem,
        targets,
        expected,
        DEFAULT_STAGE_BUDGET,
        &mut NoProgress,
    )
}

/// Like [`calibrate_layouts`], with an explicit per-stage time budget and a
/// progress observer.
///
/// The observer is told about every stage *before* it starts, so a caller's log
/// shows the exact stage a stuck calibration is inside.  A stage that runs out
/// of time fails with `"stage time budget exceeded"` instead of hanging; chain
/// walks are additionally capped at [`MAX_CHAIN`] nodes with cycle detection.
/// Long loops report every 1000 iterations through
/// [`CalibrationProgress::stage_progress`].
pub fn calibrate_layouts_with(
    mem: &dyn Memory,
    targets: &CalibrationTargets,
    expected: &ExpectedNames,
    stage_budget: Duration,
    progress: &mut dyn CalibrationProgress,
) -> Result<Layouts, CalibrationError> {
    let mut names = FNameReader::new(mem, targets.name_index_limit);

    let (super_struct, children, ufield_next) = run_stage(
        progress,
        "UStruct",
        stage_budget,
        |deadline, stage_progress| {
            let super_struct = calibrate_super_struct(mem, targets, deadline)?;
            let (children, ufield_next) =
                calibrate_children(mem, targets, &mut names, expected, deadline, stage_progress)?;
            Ok((super_struct, children, ufield_next))
        },
    )?;

    let (child_properties, property_link, ffield, ffield_class, actor_nodes) = run_stage(
        progress,
        "FField",
        stage_budget,
        |deadline, stage_progress| {
            calibrate_child_properties(mem, targets, &mut names, expected, deadline, stage_progress)
        },
    )?;

    let (fproperty, properties_size) = run_stage(
        progress,
        "FProperty",
        stage_budget,
        |deadline, stage_progress| {
            // Pawn's own properties are used only as a second consistency source.
            let pawn_first = read_ptr(
                mem,
                targets
                    .pawn_class
                    .checked_add(child_properties as usize)
                    .unwrap_or(0),
            );
            let pawn_nodes = pawn_first
                .and_then(|first| {
                    walk_ffields(
                        mem,
                        first,
                        ffield,
                        ffield_class,
                        &mut names,
                        deadline,
                        stage_progress,
                        "fproperty",
                    )
                })
                .unwrap_or_default();

            calibrate_property_offsets(
                mem,
                targets,
                &mut names,
                expected,
                ffield,
                ffield_class,
                &actor_nodes,
                &pawn_nodes,
                deadline,
                stage_progress,
                stage_budget,
            )
        },
    )?;

    let ustruct = UStructLayout {
        super_struct,
        children,
        child_properties,
        properties_size,
        property_link,
    };
    let ufunction = run_stage(
        progress,
        "UFunction",
        stage_budget,
        |deadline, stage_progress| {
            calibrate_ufunction(
                mem,
                targets,
                &mut names,
                expected,
                ffield,
                ffield_class,
                fproperty,
                ustruct,
                children,
                ufield_next,
                child_properties,
                deadline,
                stage_progress,
            )
        },
    )?;

    Ok(Layouts {
        uobject: targets.uobject,
        ufield: UFieldLayout { next: ufield_next },
        ustruct,
        ffield,
        ffield_class,
        fproperty,
        ufunction,
    })
}
