//! Reflection facade used by the Lua compatibility layer.
//!
//! The real implementation lives behind this trait in `pndm-loader`; the unit
//! tests in this crate use a small in-memory model.  Keeping the trait free of
//! engine types means the whole Lua surface (including object, array, struct
//! and hook-parameter semantics) is exercised on Linux without the game.

/// Opaque object handle.  `0` means "invalid / null object".
pub type Obj = usize;

/// Detached snapshot of one `UDataTable`: `(row key, fields)`.
pub type DataTableRows<O = Obj> = Vec<(String, Vec<(String, BValue<O>)>)>;

/// A reflected value, translated to/from Lua by the host.
#[derive(Clone, Debug, PartialEq)]
pub enum BValue<O = Obj> {
    Nil,
    Bool(bool),
    Int(i64),
    UInt(u64),
    Float(f64),
    Str(String),
    /// An `FName` rendered as text.
    Name(String),
    /// An `FText` rendered as text.
    Text(String),
    /// A `TSoftObjectPtr` / `TSoftClassPtr` asset path.
    SoftObject(String),
    Object(O),
    /// A live property/param whose shape is a `TArray`; use the array methods.
    ArrayRef,
    /// A live property/param whose shape is a struct; use field access.
    StructRef,
    /// A live struct value that is being assigned to another struct property.
    ///
    /// Carrying the source reference lets the backend copy the struct with its
    /// native/reflection semantics instead of re-interning names from a Lua
    /// table round trip.
    StructSource(ValueRef<O>),
    /// A live property/param whose shape is a `TMap`.
    MapRef,
    /// A live property/param whose shape is a `TSet`.
    SetRef,
    /// A live `FScriptDelegate` property.
    DelegateRef,
    /// A live `FMulticastScriptDelegate` property.
    MulticastDelegateRef,
    /// Detached array contents (hook parameters and map/array snapshots).
    Array(Vec<BValue<O>>),
    /// Detached struct fields (hook parameters and snapshots).
    Struct(Vec<(String, BValue<O>)>),
    /// Detached map entries (snapshots).
    Map(Vec<(BValue<O>, BValue<O>)>),
    /// Detached set elements (snapshots).
    Set(Vec<BValue<O>>),
    /// A value the backend cannot interpret yet.
    Unsupported(String),
    /// Opaque bytes (diagnostics / raw structs).
    Raw(Vec<u8>),
}

/// A location inside live engine memory.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ValueRef<O = Obj> {
    /// A property of an object, addressed by name.
    Property { object: O, name: String },
    /// A field of a struct property.
    Field {
        base: Box<ValueRef<O>>,
        name: String,
    },
    /// An element of an array property.
    Element { base: Box<ValueRef<O>>, index: u32 },
    /// The key of a map entry, addressed by the entry's iteration index.
    MapKey { base: Box<ValueRef<O>>, index: u32 },
    /// The value of a map entry, addressed by the entry's iteration index.
    MapValue { base: Box<ValueRef<O>>, index: u32 },
}

impl ValueRef {
    pub fn property(object: Obj, name: impl Into<String>) -> Self {
        Self::Property {
            object,
            name: name.into(),
        }
    }

    pub fn field(base: ValueRef, name: impl Into<String>) -> Self {
        Self::Field {
            base: Box::new(base),
            name: name.into(),
        }
    }

    pub fn element(base: ValueRef, index: u32) -> Self {
        Self::Element {
            base: Box::new(base),
            index,
        }
    }
}

/// Return value plus every out parameter of a call, in declaration order.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct CallResult {
    pub return_value: Option<BValue>,
    pub out_params: Vec<BValue>,
}

/// One live property that points at a particular object.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReferenceHit {
    /// Object that owns the property.
    pub object: Obj,
    /// Dotted path inside that object (`"Icon"`, `"Skin.Icon"`, `"Map[#3]"`).
    pub property: String,
}

/// One rewritten property, kept so it can be restored later.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReferenceChange {
    /// Object that owns the property.
    pub object: Obj,
    /// Dotted path inside that object (the same shape as
    /// [`ReferenceHit::property`]).
    pub property: String,
    /// Object the property pointed at before the rewrite.
    pub old: Obj,
}

/// Options for [`Backend::replace_references`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ReferenceOptions {
    /// Class names to scan; empty means every live class.  Super classes match.
    pub class_filter: Vec<String>,
    /// Report matches without writing anything.
    pub dry_run: bool,
    /// Maximum number of matches; `0` means the backend default.
    pub max: usize,
    /// Also scan class default objects and archetypes.
    pub include_defaults: bool,
    /// Keep a rollback list in [`ReferenceReport::changes`].
    pub record: bool,
}

/// Result of [`Backend::replace_references`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ReferenceReport {
    /// Number of properties that matched (and were rewritten unless
    /// `dry_run` was set).
    pub count: usize,
    /// Rollback list; populated only when `record` was requested.
    pub changes: Vec<ReferenceChange>,
    /// `true` when `max` stopped the walk before every object was visited.
    pub truncated: bool,
}

/// Result of [`Backend::dump_reflection`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DumpSummary {
    /// Number of packages written (one JSON file each).
    pub packages: usize,
    pub classes: usize,
    pub structs: usize,
    pub enums: usize,
    /// Paths of the JSON files that were written.
    pub files: Vec<String>,
    /// Path of the `.usmap` file that was written.
    pub usmap: Option<String>,
}

/// Metadata for one hook parameter.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParamInfo {
    pub name: Option<String>,
    pub class_name: String,
    /// `true` when a Lua `:set()` is written back to the engine block.
    pub writable: bool,
}

/// Reflection operations the Lua host needs.
///
/// Every method must be total: failures are reported as `Err`/`None`, never by
/// panicking, because a stale object can be touched from Lua at any time.
pub trait Backend: 'static {
    /// Capture now and revalidate the original identity on every invocation.
    fn capture(&self, object: Obj) -> Result<super::Handle, String>;

    fn is_valid(&self, object: Obj) -> bool {
        object != 0
    }

    /// Does a live struct reference still address readable backing memory?
    ///
    /// Detached struct values are owned by Lua and can use the default `true`.
    /// The live backend resolves the reference and verifies the bytes are
    /// readable; a stale object or a property that no longer exists is false.
    fn struct_is_valid(&self, _reference: &ValueRef) -> bool {
        true
    }
    fn full_name(&self, object: Obj) -> Option<String>;
    fn name(&self, object: Obj) -> Option<String>;
    fn class(&self, object: Obj) -> Option<Obj>;
    fn outer(&self, object: Obj) -> Option<Obj>;
    fn address(&self, object: Obj) -> usize {
        object
    }
    fn class_name(&self, object: Obj) -> Option<String> {
        let class = self.class(object)?;
        self.name(class)
    }
    fn is_a(&self, object: Obj, class_name: &str) -> bool {
        self.class_name(object).as_deref() == Some(class_name)
    }

    fn find_object(&self, path: &str) -> Option<Obj>;
    fn find_first_of(&self, class_name: &str) -> Option<Obj>;
    fn find_all_of(&self, class_name: &str) -> Vec<Obj>;
    fn find_object_args(&self, class: Option<Obj>, name: &str) -> Option<Obj>;

    /// Entries of a `UEnum` (or `UUserDefinedEnum`) as `(name, value)` pairs.
    ///
    /// `name` may be the short enum name (`EBCS_...`), a full object path or a
    /// path suffix.  Backends without enum reflection return `None`.
    fn enum_entries(&self, _name: &str) -> Option<Vec<(String, i64)>> {
        None
    }

    /// Detached rows of a live `UDataTable` as `(row key, (field, value))`.
    ///
    /// The generic property reader cannot reach `UDataTable::RowMap` because it
    /// is not a reflected `FMapProperty`.  Backends without table reflection
    /// return `None`.
    fn data_table_rows(&self, _object: Obj) -> Result<DataTableRows, String> {
        Err("data table rows are not supported by this backend".to_string())
    }

    fn read_ref(&self, reference: &ValueRef) -> Result<BValue, String>;
    fn write_ref(&self, reference: &ValueRef, value: &BValue) -> Result<(), String>;

    /// Snapshot every field of a live struct reference.
    ///
    /// Used when a struct userdata is passed back to the engine (for example
    /// `new_widget['Button Style'] = template['Button Style']`): the Lua layer
    /// must copy the current field values instead of writing a zeroed struct.
    fn struct_fields(&self, _reference: &ValueRef) -> Result<Vec<(String, BValue)>, String> {
        Err("struct snapshot is not supported by this backend".to_string())
    }

    fn array_len(&self, reference: &ValueRef) -> Result<u32, String>;
    fn array_get(&self, reference: &ValueRef, index: u32) -> Result<BValue, String>;
    fn array_set(&self, reference: &ValueRef, index: u32, value: &BValue) -> Result<(), String>;
    fn array_push(&self, _reference: &ValueRef, _value: &BValue) -> Result<(), String> {
        Err("TArray:Add is not supported for this array".to_string())
    }
    fn array_remove(&self, _reference: &ValueRef, _index: u32) -> Result<bool, String> {
        Err("TArray:RemoveAt is not supported for this array".to_string())
    }

    fn map_len(&self, _reference: &ValueRef) -> Result<u32, String> {
        Err("TMap is not supported yet".to_string())
    }
    fn map_entries(&self, _reference: &ValueRef) -> Result<Vec<(BValue, BValue)>, String> {
        Err("TMap is not supported yet".to_string())
    }
    /// Sparse slot indices matching [`Backend::map_entries`].
    ///
    /// The real backend returns the engine's sparse slot index so a later
    /// `MapKey`/`MapValue` reference keeps addressing the same element.  A
    /// detached/ordinal backend can keep the default `0..len`.
    fn map_entry_indices(&self, reference: &ValueRef) -> Result<Vec<u32>, String> {
        Ok((0..self.map_len(reference)?).collect())
    }
    /// Find `key`, returning its sparse slot index and value.
    ///
    /// The index lets callers build a live `MapValue` reference without
    /// re-scanning the map with `value_equals` (which would lose the original
    /// slot identity for duplicate-looking values).
    fn map_find(
        &self,
        _reference: &ValueRef,
        _key: &BValue,
    ) -> Result<Option<(u32, BValue)>, String> {
        Err("TMap is not supported yet".to_string())
    }
    fn map_add(&self, _reference: &ValueRef, _key: &BValue, _value: &BValue) -> Result<(), String> {
        Err("TMap is not supported yet".to_string())
    }
    fn map_remove(&self, _reference: &ValueRef, _key: &BValue) -> Result<bool, String> {
        Err("TMap:Remove is not supported yet".to_string())
    }

    fn set_len(&self, _reference: &ValueRef) -> Result<u32, String> {
        Err("TSet is not supported yet".to_string())
    }
    fn set_entries(&self, _reference: &ValueRef) -> Result<Vec<BValue>, String> {
        Err("TSet is not supported yet".to_string())
    }

    /// Does `object` have a callable `UFunction` named `name`?
    fn has_function(&self, _object: Obj, _name: &str) -> bool {
        false
    }

    /// Is `object`'s `UFunction` named `name` a `FUNC_Static`?
    ///
    /// The Lua layer uses this to tell `obj:StaticFn(arg)` (the object is just
    /// the colon receiver) from `obj.StaticFn(other_object)` (the object is a
    /// real first argument).  Backends without function flags can keep the
    /// default: only a receiver identical to the bound object is dropped.
    fn is_static(&self, _object: Obj, _name: &str) -> bool {
        false
    }

    /// Diagnostic hook for a failed property/function lookup.  The live backend
    /// prints one line when `<Win64>/PandemoniumLoader/debug` exists; tests and the default
    /// implementation are silent.
    fn failed_lookup(&self, _kind: &str, _object: Obj, _name: &str) {}

    /// Add a Lua callback to a delegate property.
    ///
    /// `callback` is a host registry id.  The returned handle identifies this
    /// one binding for [`Backend::delegate_remove`].  Backends without native
    /// delegate support keep the default error.
    fn delegate_add(&self, _reference: &ValueRef, _callback: u64) -> Result<u64, String> {
        Err("delegate properties are not supported by this backend".to_string())
    }

    /// Remove one binding.  Returns its callback registry id when it was ours.
    fn delegate_remove(&self, _reference: &ValueRef, _handle: u64) -> Result<Option<u64>, String> {
        Err("delegate properties are not supported by this backend".to_string())
    }

    /// Remove every binding of ours from the delegate.  Returns the callback
    /// registry ids that must be released.
    fn delegate_clear(&self, _reference: &ValueRef) -> Result<Vec<u64>, String> {
        Err("delegate properties are not supported by this backend".to_string())
    }

    /// Whether `<Win64>/PandemoniumLoader/debug` enabled call tracing.
    ///
    /// The Lua host uses this for the `M6 call: <global>` lines, so no engine
    /// work happens on the normal path.  Backends without a debug switch keep
    /// the silent default.
    fn debug_enabled(&self) -> bool {
        false
    }

    /// Is the reflected `UGameplayStatics::SpawnObject` path usable?
    ///
    /// The live backend probes this once at startup and only reports `true`
    /// when the CDO and its `UFunction` were verified through reflection.
    fn spawn_object_available(&self) -> bool {
        false
    }

    /// Construct through `UGameplayStatics::SpawnObject` (`ProcessEvent`).
    ///
    /// Only called when [`Backend::spawn_object_available`] is `true`, so a
    /// failed call must not be retried through `StaticConstructObject_Internal`
    /// (that fallback is reserved for engines where the reflected function does
    /// not exist at all).
    fn construct_via_spawn(&self, _class: Obj, _outer: Option<Obj>) -> Result<Obj, String> {
        Err("UGameplayStatics::SpawnObject is unavailable".to_string())
    }

    /// Report that a requested name is ignored on the `SpawnObject` path.
    fn construct_name_ignored(&self, _name: &str) {}

    fn call(&self, object: Obj, function: &str, args: &[BValue]) -> Result<CallResult, String>;

    fn construct(
        &self,
        class: Obj,
        outer: Option<Obj>,
        name: Option<&str>,
        template: Option<Obj>,
    ) -> Result<Obj, String>;

    /// Extended fallback construction.
    ///
    /// Backends that understand the full `StaticConstructObject` argument list
    /// override this so the fallback keeps the flags/template when the
    /// `SpawnObject` path is unavailable.  The default ignores the extended
    /// arguments and forwards to [`Backend::construct`].
    #[allow(clippy::too_many_arguments)]
    fn construct_fallback(
        &self,
        class: Obj,
        outer: Option<Obj>,
        name: Option<&str>,
        _flags: Option<i64>,
        template: Option<Obj>,
        _copy_transients: bool,
        _assume_template_is_archetype: bool,
    ) -> Result<Obj, String> {
        self.construct(class, outer, name, template)
    }

    /// Compatibility construction with the extended argument list.
    ///
    /// `flags` is the `EObjectFlags` value passed as argument 4 (some scripts
    /// use `RF_PUBLIC_STANDALONE`).  `copy_transients` and
    /// `assume_template_is_archetype` are the two booleans the standard
    /// `StaticConstructObject` shape accepts before the template.
    ///
    /// When the reflected `UGameplayStatics::SpawnObject` is available it is the
    /// primary path (it is BlueprintCallable and goes through `ProcessEvent`);
    /// the direct `StaticConstructObject_Internal` fallback is entered when
    /// `SpawnObject` is unavailable OR when a `template` object is requested
    /// (`SpawnObject` cannot clone a template).  When no template is given,
    /// `SpawnObject` is preferred even if a name is passed.
    #[allow(clippy::too_many_arguments)]
    fn construct_ex(
        &self,
        class: Obj,
        outer: Option<Obj>,
        name: Option<&str>,
        flags: Option<i64>,
        template: Option<Obj>,
        copy_transients: bool,
        assume_template_is_archetype: bool,
    ) -> Result<Obj, String> {
        if self.spawn_object_available() && template.is_none() {
            if let Some(name) = name {
                self.construct_name_ignored(name);
            }
            return self.construct_via_spawn(class, outer);
        }
        self.construct_fallback(
            class,
            outer,
            name,
            flags,
            template,
            copy_transients,
            assume_template_is_archetype,
        )
    }

    /// Asset lookup.  The real backend resolves already-loaded objects by path
    /// and otherwise calls `KismetSystemLibrary:LoadAsset_Blocking`.
    ///
    /// Game thread only: the blocking loader runs `ProcessEvent`.
    fn load_asset(&self, path: &str) -> Option<Obj> {
        self.find_object(path)
    }

    /// Class lookup.  The real backend resolves already-loaded classes by path
    /// and otherwise calls `KismetSystemLibrary:LoadClassAsset_Blocking`.
    ///
    /// Game thread only: the blocking loader runs `ProcessEvent`.
    fn load_class(&self, path: &str) -> Option<Obj> {
        self.find_object(path)
    }

    /// Every live property that points at `object`, up to `max` entries
    /// (`0` means the backend default).
    ///
    /// Game thread only: the walk reads live object memory.
    fn find_referencers(&self, _object: Obj, _max: usize) -> Result<Vec<ReferenceHit>, String> {
        Err("reference lookup is not supported by this backend".to_string())
    }

    /// Rewrite every live property that points at `old` so it points at `new`.
    ///
    /// Game thread only: writes live object memory.
    fn replace_references(
        &self,
        _old: Obj,
        _new: Obj,
        _options: &ReferenceOptions,
    ) -> Result<ReferenceReport, String> {
        Err("reference replacement is not supported by this backend".to_string())
    }

    /// Undo a rollback list from [`Backend::replace_references`]; returns the
    /// number of properties that were restored.
    fn restore_references(&self, _changes: &[ReferenceChange]) -> Result<usize, String> {
        Err("reference restore is not supported by this backend".to_string())
    }

    /// Import a PNG/JPG/BMP/TGA file as a rooted `UTexture2D`.
    ///
    /// `path` is absolute or relative to the game's working directory.  Game
    /// thread only: the import runs through `ProcessEvent`.
    fn import_texture(&self, _path: &str) -> Result<Obj, String> {
        Err("texture import is not supported by this backend".to_string())
    }

    /// Re-register a live `LocalizeTextData` asset into `FStringTableRegistry`
    /// and `FTextLocalizationManager` (`PolyglotTextSource` + live display
    /// table + `DirtyTextRevision()`). Game thread only.
    fn refresh_localize_text_data(&self, _object: Obj) -> Result<(), String> {
        Err("RefreshLocalizeTextData is not supported by this backend".to_string())
    }

    /// Write a reflection dump (per-package JSON plus one `.usmap`) to
    /// `out_dir`.  `filter` is an optional package prefix such as
    /// `/Script/Bacchus` or `/Game/Bacchus`.
    ///
    /// Game thread only: every record is read from live engine memory.
    fn dump_reflection(
        &self,
        _out_dir: &str,
        _filter: Option<&str>,
    ) -> Result<DumpSummary, String> {
        Err("reflection dump is not supported by this backend".to_string())
    }

    /// Render a bounded, human-readable property list for `object`.
    fn inspect_object(&self, _object: Obj, _depth: usize) -> Result<String, String> {
        Err("object inspection is not supported by this backend".to_string())
    }

    /// Function names on `object`'s class and its super chain.
    fn object_functions(&self, _object: Obj) -> Vec<String> {
        Vec::new()
    }
}

/// Parameter block presented to a hook callback.
pub trait HookParamAccess {
    /// The `this` object.
    fn object(&self) -> Obj;
    /// Parameters in declaration order (the return value is not included).
    fn params(&self) -> Vec<(ParamInfo, BValue)>;
    /// Write a modified parameter back to the live engine block.
    fn write_param(&self, index: usize, value: &BValue) -> Result<(), String>;
    /// Ask the hook dispatcher to skip the original function.
    fn skip_original(&self);

    /// Current return value of the intercepted call, when it has one.
    ///
    /// A pre callback sees the incoming (usually zeroed) slot; a post callback
    /// sees what the original function wrote.
    fn return_value(&self) -> Option<BValue> {
        None
    }

    /// Rewrite the return slot.
    ///
    /// The Lua host also requests a skip of the original when a **pre**
    /// callback calls this: otherwise the original would overwrite the value
    /// immediately afterwards.
    fn write_return(&self, _value: &BValue) -> Result<(), String> {
        Err("the hook has no return value".to_string())
    }

    /// `true` for a callback registered as `pre`, `false` for `post`.
    fn is_pre(&self) -> bool {
        false
    }
}
