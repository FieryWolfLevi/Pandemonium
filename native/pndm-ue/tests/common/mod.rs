//! Synthetic UE5 memory shared by the M2b layout and property tests.
//!
//! The world models just enough of a UE5 process for calibration: UClasses for
//! `Object`/`Actor`/`Pawn`, a `ChildProperties` chain, a `Children` chain of
//! `UFunction`s and the class-specific `FProperty` payloads.  Object and FName
//! values are resolved through an in-memory table, so no engine is involved.

#![allow(dead_code)]

use std::cell::RefCell;
use std::collections::HashMap;

use pndm_scan::layout::{Memory, UObjectLayout};
use pndm_ue::layout::{
    FFieldClassLayout, FFieldLayout, FPropertyLayout, Layouts, UFieldLayout, UFunctionLayout,
    UStructLayout,
};
use pndm_ue::NameSource;

pub const BASE: usize = 0x1000_0000;
pub const MEM_LEN: usize = 0x40_0000;
pub const UOBJ_SIZE: usize = 0x28;
pub const NULL_OUTER: usize = 0;

pub fn uobject() -> UObjectLayout {
    UObjectLayout::default()
}

/// Calibration layout under test.
#[derive(Debug, Clone, Copy)]
pub struct Spec {
    pub ufield: UFieldLayout,
    pub ustruct: UStructLayout,
    pub ffield: FFieldLayout,
    pub ffield_class: FFieldClassLayout,
    pub fproperty: FPropertyLayout,
    pub ufunction: UFunctionLayout,
}

impl Spec {
    pub fn ue5() -> Self {
        Self {
            ufield: UFieldLayout::default(),
            ustruct: UStructLayout::default(),
            ffield: FFieldLayout::default(),
            ffield_class: FFieldClassLayout::default(),
            fproperty: FPropertyLayout::default(),
            ufunction: UFunctionLayout::default(),
        }
    }

    /// Deliberately different 8-aligned offsets; the scanner must recover them.
    pub fn shifted() -> Self {
        Self {
            ufield: UFieldLayout { next: 0x28 },
            ustruct: UStructLayout {
                super_struct: 0x38,
                children: 0x48,
                child_properties: 0x30,
                properties_size: 0x58,
                property_link: 0x60,
            },
            ffield: FFieldLayout {
                class_private: 0x10,
                owner: 0x18,
                next: 0x30,
                name: 0x38,
                flags: 0x28,
            },
            ffield_class: FFieldClassLayout { name: 0x08 },
            fproperty: FPropertyLayout {
                array_dim: 0x40,
                element_size: 0x44,
                property_flags: 0x48,
                offset_internal: 0x5c,
                link_next: 0x60,
                bool_field_size: 0x90,
                bool_byte_offset: 0x91,
                bool_byte_mask: 0x92,
                bool_field_mask: 0x93,
                struct_property_struct: 0x90,
                array_inner: 0x90,
            },
            ufunction: UFunctionLayout {
                function_flags: 0xc0,
                num_parms: 0xc4,
                parms_size: 0xc6,
                return_value_offset: 0xc8,
                func: 0xe0,
            },
        }
    }

    pub fn layouts(&self) -> Layouts {
        Layouts {
            uobject: uobject(),
            ufield: self.ufield,
            ustruct: self.ustruct,
            ffield: self.ffield,
            ffield_class: self.ffield_class,
            fproperty: self.fproperty,
            ufunction: self.ufunction,
        }
    }
}

struct Region {
    base: usize,
    bytes: Vec<u8>,
}

/// Sparse synthetic process memory with an FName table.
pub struct World {
    regions: RefCell<Vec<Region>>,
    next: usize,
    names: HashMap<u32, String>,
    interned: HashMap<String, u32>,
    next_name: u32,
    next_index: u32,
}

impl World {
    pub fn new() -> Self {
        let mut world = Self {
            regions: RefCell::new(vec![Region {
                base: BASE,
                bytes: vec![0u8; MEM_LEN],
            }]),
            next: BASE + 0x1000,
            names: HashMap::new(),
            interned: HashMap::new(),
            next_name: 0,
            next_index: 0,
        };
        world.intern("None");
        world
    }

    /// Map an additional sparse region (for fixtures at real in-game
    /// addresses that are far outside the synthetic heap).
    pub fn map(&mut self, base: usize, len: usize) {
        self.regions.borrow_mut().push(Region {
            base,
            bytes: vec![0u8; len],
        });
    }

    pub fn alloc(&mut self, size: usize, align: usize) -> usize {
        let addr = (self.next + align - 1) & !(align - 1);
        self.next = addr + size;
        assert!(self.next <= BASE + MEM_LEN, "synthetic world exhausted");
        addr
    }

    pub fn write(&mut self, addr: usize, bytes: &[u8]) {
        let end = addr
            .checked_add(bytes.len())
            .expect("write range overflows");
        let mut regions = self.regions.borrow_mut();
        let index = regions
            .iter()
            .rposition(|region| addr >= region.base && end <= region.base + region.bytes.len())
            .unwrap_or_else(|| panic!("write at {addr:#x} is outside every mapped region"));
        let region = &mut regions[index];
        let start = addr - region.base;
        region.bytes[start..start + bytes.len()].copy_from_slice(bytes);
    }

    pub fn u8(&mut self, addr: usize, value: u8) {
        self.write(addr, &[value]);
    }

    pub fn u16(&mut self, addr: usize, value: u16) {
        self.write(addr, &value.to_le_bytes());
    }

    pub fn u32(&mut self, addr: usize, value: u32) {
        self.write(addr, &value.to_le_bytes());
    }

    pub fn i32(&mut self, addr: usize, value: i32) {
        self.write(addr, &value.to_le_bytes());
    }

    pub fn u64(&mut self, addr: usize, value: u64) {
        self.write(addr, &value.to_le_bytes());
    }

    pub fn i64(&mut self, addr: usize, value: i64) {
        self.write(addr, &value.to_le_bytes());
    }

    pub fn f32(&mut self, addr: usize, value: f32) {
        self.write(addr, &value.to_le_bytes());
    }

    pub fn f64(&mut self, addr: usize, value: f64) {
        self.write(addr, &value.to_le_bytes());
    }

    pub fn intern(&mut self, name: &str) -> u32 {
        if let Some(index) = self.interned.get(name) {
            return *index;
        }
        let mut index = self.next_name;
        while self.names.contains_key(&index) {
            index += 1;
        }
        self.next_name = index + 1;
        self.interned.insert(name.to_string(), index);
        self.names.insert(index, name.to_string());
        index
    }

    pub fn fname(&mut self, addr: usize, name: &str) {
        let index = self.intern(name);
        self.u32(addr, index);
        self.u32(addr + 4, 0);
    }

    /// Write the raw `FName` index from the captured game (its index is far
    /// above the synthetic table's small sequential indices).
    pub fn fname_with_index(&mut self, addr: usize, index: u32, name: &str) {
        self.names.insert(index, name.to_string());
        self.interned.insert(name.to_string(), index);
        self.u32(addr, index);
        self.u32(addr + 4, 0);
    }

    /// Add a captured `FName` index without writing it anywhere yet.
    pub fn register_name(&mut self, index: u32, name: &str) {
        self.names.insert(index, name.to_string());
        self.interned.insert(name.to_string(), index);
    }

    pub fn names(&self) -> HashMap<u32, String> {
        self.names.clone()
    }

    /// Raw `(ComparisonIndex, Number)` for a name in the synthetic table.
    pub fn name_key(&self, name: &str) -> Option<(u32, u32)> {
        self.interned.get(name).map(|index| (*index, 0))
    }

    /// Upper bound the real loader would derive from live object names.
    pub fn name_index_limit(&self) -> u32 {
        self.names
            .keys()
            .copied()
            .max()
            .unwrap_or(0)
            .saturating_add(1)
            .saturating_mul(4)
            .saturating_add(65_536)
    }

    /// Resolve the names calibration needs, like the loader does through the
    /// engine's `FNAME_Find` constructor.
    pub fn expected_names(&self) -> pndm_ue::ExpectedNames {
        pndm_ue::ExpectedNames::from_find(|name| self.name_key(name))
            .expect("synthetic FName table must contain every calibration name")
    }

    pub fn read_u64(&self, addr: usize) -> u64 {
        let mut bytes = [0u8; 8];
        assert!(self.read_into(addr, &mut bytes), "unreadable {addr:#x}");
        u64::from_le_bytes(bytes)
    }

    fn init_object(&mut self, object: usize, name: &str, class: usize, outer: usize) {
        let index = self.next_index;
        self.next_index += 1;
        self.u64(object, BASE as u64); // vtable (inside the synthetic image)
        self.u32(object + 0x08, 0x4000_8000);
        self.u32(object + 0x0c, index);
        self.u64(object + 0x10, class as u64);
        self.fname(object + 0x18, name);
        self.u64(object + 0x20, outer as u64);
    }

    pub fn make_object(&mut self, name: &str, class: usize, outer: usize) -> usize {
        let object = self.alloc(0x300, 8);
        self.init_object(object, name, class, outer);
        object
    }

    /// Build a `UObject` at an exact captured in-game address.
    pub fn make_object_at(
        &mut self,
        object: usize,
        name: &str,
        class: usize,
        outer: usize,
    ) -> usize {
        self.init_object(object, name, class, outer);
        object
    }

    pub fn make_ffield_class(&mut self, name: &str) -> usize {
        let class = self.alloc(0x40, 8);
        self.init_ffield_class(class, name);
        class
    }

    fn init_ffield_class(&mut self, class: usize, name: &str) {
        // This build starts FFieldClass with a vtable-like pointer and puts
        // its `FName` at `+0x08`.
        self.u64(class, 0x6ffff0ade128);
        self.fname(class + 0x08, name);
    }
}

impl Memory for World {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        let Some(end) = addr.checked_add(buf.len()) else {
            return false;
        };
        let regions = self.regions.borrow();
        for region in regions.iter().rev() {
            let region_end = region.base + region.bytes.len();
            if addr >= region.base && end <= region_end {
                buf.copy_from_slice(&region.bytes[addr - region.base..end - region.base]);
                return true;
            }
        }
        false
    }

    fn write_into(&self, addr: usize, buf: &[u8]) -> bool {
        let Some(end) = addr.checked_add(buf.len()) else {
            return false;
        };
        let mut regions = self.regions.borrow_mut();
        for region in regions.iter_mut().rev() {
            let region_end = region.base + region.bytes.len();
            if addr >= region.base && end <= region_end {
                let start = addr - region.base;
                region.bytes[start..start + buf.len()].copy_from_slice(buf);
                return true;
            }
        }
        false
    }
}

/// [`NameSource`] over a captured FName table.
pub struct TableNames(pub HashMap<u32, String>);

impl NameSource for TableNames {
    fn base_name(&self, comparison_index: u32) -> Option<String> {
        self.0.get(&comparison_index).cloned()
    }

    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        self.0
            .iter()
            .find(|(_, value)| value.as_str() == name)
            .map(|(index, _)| (*index, 0))
    }

    fn index_is_valid(&self, comparison_index: u32) -> bool {
        self.0.contains_key(&comparison_index)
    }
}

pub fn make_property(
    world: &mut World,
    spec: &Spec,
    owner: usize,
    class: usize,
    name: &str,
    element_size: i32,
    offset: i32,
) -> usize {
    let property = world.alloc(0x200, 8);
    let ffield = spec.ffield;
    let fprop = spec.fproperty;
    world.u64(property + ffield.class_private as usize, class as u64);
    world.u64(property + ffield.owner as usize, (owner | 1) as u64);
    world.fname(property + ffield.name as usize, name);
    world.u32(property + ffield.flags as usize, 0);
    world.i32(property + fprop.array_dim as usize, 1);
    world.i32(property + fprop.element_size as usize, element_size);
    world.u64(property + fprop.property_flags as usize, 0x1001);
    world.i32(property + fprop.offset_internal as usize, offset);
    property
}

pub fn link(world: &mut World, spec: &Spec, node: usize, next: usize) {
    world.u64(node + spec.ffield.next as usize, next as u64);
    world.u64(node + spec.fproperty.link_next as usize, next as u64);
}

/// `UFunction` parameter flags used by the fixture.
pub const CPF_PARM: u64 = 0x80;
pub const CPF_RETURN_PARM: u64 = 0x400;
pub const NO_RETURN_VALUE: u16 = 0xffff;
pub const FUNC_NATIVE: u32 = 0x0006_0400;
/// The `FunctionFlags` of the UFunction captured in game.
const CAPTURED_FUNCTION_FLAGS: u32 = 0x5402_0403;

#[derive(Debug, Clone, Copy)]
pub struct ParamDef {
    pub name: &'static str,
    pub class: &'static str,
    pub element_size: i32,
    pub offset: i32,
    pub flags: u64,
}

const NO_PARAMS: &[ParamDef] = &[];
const PARAMS_CAPTURED: &[ParamDef] = &[
    ParamDef {
        name: "Amount",
        class: "IntProperty",
        element_size: 4,
        offset: 0,
        flags: CPF_PARM,
    },
    ParamDef {
        name: "ReturnValue",
        class: "BoolProperty",
        element_size: 1,
        offset: 4,
        flags: CPF_PARM | CPF_RETURN_PARM,
    },
];
const PARAMS_FLOAT: &[ParamDef] = &[ParamDef {
    name: "Speed",
    class: "FloatProperty",
    element_size: 4,
    offset: 0,
    flags: CPF_PARM,
}];
const PARAMS_THREE: &[ParamDef] = &[
    ParamDef {
        name: "A",
        class: "IntProperty",
        element_size: 4,
        offset: 0,
        flags: CPF_PARM,
    },
    ParamDef {
        name: "B",
        class: "IntProperty",
        element_size: 4,
        offset: 4,
        flags: CPF_PARM,
    },
    ParamDef {
        name: "ReturnValue",
        class: "IntProperty",
        element_size: 4,
        offset: 8,
        flags: CPF_PARM | CPF_RETURN_PARM,
    },
];
const PARAMS_VECTOR: &[ParamDef] = &[ParamDef {
    name: "ReturnValue",
    class: "StructProperty",
    element_size: 24,
    offset: 0,
    flags: CPF_PARM | CPF_RETURN_PARM,
}];

struct FunctionDef {
    name: &'static str,
    flags: u32,
    params: &'static [ParamDef],
}

/// Twelve Actor functions with a mix of native/no-param/return signatures.
/// `K2_DestroyActor` and `K2_GetActorLocation` remain the two anchors used by
/// `UStruct::Children` calibration; every other function exercises the general
/// `UFunction` invariants.
const ACTOR_FUNCTIONS: &[FunctionDef] = &[
    FunctionDef {
        name: "FuncA",
        flags: CAPTURED_FUNCTION_FLAGS,
        params: PARAMS_CAPTURED,
    },
    FunctionDef {
        name: "FuncB",
        flags: FUNC_NATIVE,
        params: PARAMS_FLOAT,
    },
    FunctionDef {
        name: "FuncC",
        flags: FUNC_NATIVE,
        params: PARAMS_THREE,
    },
    FunctionDef {
        name: "K2_DestroyActor",
        flags: FUNC_NATIVE,
        params: NO_PARAMS,
    },
    FunctionDef {
        name: "FuncD",
        flags: FUNC_NATIVE,
        params: PARAMS_FLOAT,
    },
    FunctionDef {
        name: "K2_GetActorLocation",
        flags: FUNC_NATIVE,
        params: PARAMS_VECTOR,
    },
    FunctionDef {
        name: "FuncE",
        flags: FUNC_NATIVE,
        params: NO_PARAMS,
    },
    FunctionDef {
        name: "FuncF",
        flags: FUNC_NATIVE,
        params: NO_PARAMS,
    },
    FunctionDef {
        name: "FuncG",
        flags: FUNC_NATIVE,
        params: PARAMS_THREE,
    },
    FunctionDef {
        name: "FuncH",
        flags: FUNC_NATIVE,
        params: NO_PARAMS,
    },
    FunctionDef {
        name: "FuncI",
        flags: FUNC_NATIVE,
        params: PARAMS_FLOAT,
    },
    FunctionDef {
        name: "FuncJ",
        flags: FUNC_NATIVE,
        params: NO_PARAMS,
    },
];

/// Write a `UFunction`'s parameter chain, header and `PropertiesSize`.
pub fn install_function(
    world: &mut World,
    spec: &Spec,
    classes: &HashMap<&'static str, usize>,
    function: usize,
    flags: u32,
    func: usize,
    params: &[ParamDef],
) {
    let mut nodes = Vec::with_capacity(params.len());
    for param in params {
        let node = make_property(
            world,
            spec,
            function,
            classes[param.class],
            param.name,
            param.element_size,
            param.offset,
        );
        world.u64(node + spec.fproperty.property_flags as usize, param.flags);
        nodes.push(node);
    }
    for index in 0..nodes.len().saturating_sub(1) {
        link(world, spec, nodes[index], nodes[index + 1]);
    }
    if let Some(first) = nodes.first() {
        world.u64(
            function + spec.ustruct.child_properties as usize,
            *first as u64,
        );
        world.u64(
            function + spec.ustruct.property_link as usize,
            *first as u64,
        );
    }

    let mut num_parms = 0u8;
    let mut parms_size = 0i32;
    let mut return_offset = NO_RETURN_VALUE;
    for param in params {
        if param.flags & CPF_PARM == 0 {
            continue;
        }
        num_parms += 1;
        parms_size = parms_size.max(param.offset + param.element_size);
        if param.flags & CPF_RETURN_PARM != 0 {
            return_offset = param.offset as u16;
        }
    }
    let properties_size = (parms_size.max(8) + 7) & !7;
    let layout = spec.ufunction;
    world.u32(function + layout.function_flags as usize, flags);
    world.u8(function + layout.num_parms as usize, num_parms);
    world.u16(function + layout.parms_size as usize, parms_size as u16);
    world.u16(
        function + layout.return_value_offset as usize,
        return_offset,
    );
    world.u64(function + layout.func as usize, func as u64);
    world.i32(
        function + spec.ustruct.properties_size as usize,
        properties_size,
    );
    world.u8(function + spec.ustruct.properties_size as usize + 4, 1);
}

/// Build the shared 12-node Actor `UFunction` chain at synthetic addresses.
fn install_actor_functions(
    world: &mut World,
    spec: &Spec,
    classes: &HashMap<&'static str, usize>,
    actor_class: usize,
    function_class: usize,
    code_start: usize,
) {
    let mut functions = Vec::with_capacity(ACTOR_FUNCTIONS.len());
    for definition in ACTOR_FUNCTIONS {
        functions.push(world.make_object(definition.name, function_class, NULL_OUTER));
    }
    for (index, definition) in ACTOR_FUNCTIONS.iter().enumerate() {
        let function = functions[index];
        if index + 1 < functions.len() {
            world.u64(
                function + spec.ufield.next as usize,
                functions[index + 1] as u64,
            );
        }
        install_function(
            world,
            spec,
            classes,
            function,
            definition.flags,
            code_start + 0x100 + index * 0x10,
            definition.params,
        );
    }
    world.u64(
        actor_class + spec.ustruct.children as usize,
        functions[0] as u64,
    );
}

/// Build a complete synthetic scene with the requested calibration offsets.
pub fn scene(spec: Spec) -> Scene {
    let mut world = World::new();

    let class_class = world.make_object("Class", 0, NULL_OUTER);
    let function_class = world.make_object("Function", class_class, NULL_OUTER);
    let object_class = world.make_object("Object", class_class, NULL_OUTER);
    let actor_class = world.make_object("Actor", class_class, NULL_OUTER);
    let pawn_class = world.make_object("Pawn", class_class, NULL_OUTER);
    let script_struct_class = world.make_object("ScriptStruct", class_class, NULL_OUTER);
    let struct_target = world.make_object("TestStruct", script_struct_class, NULL_OUTER);

    let code = world.alloc(0x1000, 16);
    let code_start = code;
    let code_end = code + 0x1000;

    let mut classes = HashMap::new();
    for name in [
        "BoolProperty",
        "StructProperty",
        "FloatProperty",
        "IntProperty",
        "DoubleProperty",
        "ObjectProperty",
        "NameProperty",
        "StrProperty",
        "ArrayProperty",
        "TextProperty",
        "ByteProperty",
        "EnumProperty",
        "ClassProperty",
        "Int64Property",
        "Int8Property",
        "Int16Property",
        "UInt16Property",
        "UInt32Property",
        "UInt64Property",
    ] {
        classes.insert(name, world.make_ffield_class(name));
    }
    let class_of = |name: &str| -> usize { classes[name] };

    // --- struct target: one int at offset 0, size 0x20 ---------------------
    let struct_value = make_property(
        &mut world,
        &spec,
        struct_target,
        class_of("IntProperty"),
        "Value",
        4,
        0,
    );
    world.u64(
        struct_target + spec.ustruct.child_properties as usize,
        struct_value as u64,
    );
    world.i32(struct_target + spec.ustruct.properties_size as usize, 0x20);

    // --- Actor's own property chain (19 fields) ----------------------------
    let defs: [(&str, &str, i32, i32); 19] = [
        ("PrimaryActorTick", "StructProperty", 0x20, 0x30),
        ("bHidden", "BoolProperty", 1, 0x50),
        ("CustomTimeDilation", "FloatProperty", 4, 0x54),
        ("SomeInt", "IntProperty", 4, 0x58),
        ("SomeDouble", "DoubleProperty", 8, 0x60),
        ("OwnerRef", "ObjectProperty", 8, 0x68),
        ("SomeName", "NameProperty", 8, 0x70),
        ("SomeStr", "StrProperty", 0x10, 0x78),
        ("Tags", "ArrayProperty", 0x10, 0x88),
        ("SomeText", "TextProperty", 0x18, 0x98),
        ("SomeByte", "ByteProperty", 1, 0xb0),
        ("SomeInt64", "Int64Property", 8, 0xb8),
        ("bReplicates", "BoolProperty", 1, 0xc0),
        ("SomeFloat2", "FloatProperty", 4, 0xc8),
        ("SomeInt8", "Int8Property", 1, 0xd0),
        ("SomeInt16", "Int16Property", 2, 0xd4),
        ("SomeUInt16", "UInt16Property", 2, 0xd8),
        ("SomeUInt32", "UInt32Property", 4, 0xdc),
        ("SomeUInt64", "UInt64Property", 8, 0xe0),
    ];
    let mut nodes = Vec::new();
    for (name, class, element_size, offset) in defs {
        nodes.push(make_property(
            &mut world,
            &spec,
            actor_class,
            class_of(class),
            name,
            element_size,
            offset,
        ));
    }
    let array_inner = make_property(
        &mut world,
        &spec,
        actor_class,
        class_of("IntProperty"),
        "Inner",
        4,
        0,
    );
    for (index, node) in nodes.iter().enumerate() {
        if index + 1 < nodes.len() {
            link(&mut world, &spec, *node, nodes[index + 1]);
        }
        let class_name = defs[index].1;
        match class_name {
            "StructProperty" => world.u64(
                *node + spec.fproperty.struct_property_struct as usize,
                struct_target as u64,
            ),
            "ArrayProperty" => world.u64(
                *node + spec.fproperty.array_inner as usize,
                array_inner as u64,
            ),
            "BoolProperty" => {
                let fprop = spec.fproperty;
                world.u8(*node + fprop.bool_field_size as usize, 1);
                world.u8(*node + fprop.bool_byte_offset as usize, 0);
                world.u8(*node + fprop.bool_byte_mask as usize, 0x01);
                world.u8(*node + fprop.bool_field_mask as usize, 0x01);
            }
            _ => {}
        }
    }
    world.u64(
        actor_class + spec.ustruct.child_properties as usize,
        nodes[0] as u64,
    );
    world.u64(
        actor_class + spec.ustruct.property_link as usize,
        nodes[0] as u64,
    );
    world.i32(actor_class + spec.ustruct.properties_size as usize, 0x200);

    // --- Pawn's own properties (two fields) --------------------------------
    let pawn_float = make_property(
        &mut world,
        &spec,
        pawn_class,
        class_of("FloatProperty"),
        "PawnSpeed",
        4,
        0x300,
    );
    let pawn_bool = make_property(
        &mut world,
        &spec,
        pawn_class,
        class_of("BoolProperty"),
        "bPawnFlag",
        1,
        0x308,
    );
    link(&mut world, &spec, pawn_float, pawn_bool);
    let fprop = spec.fproperty;
    world.u8(pawn_bool + fprop.bool_field_size as usize, 1);
    world.u8(pawn_bool + fprop.bool_byte_offset as usize, 0);
    world.u8(pawn_bool + fprop.bool_byte_mask as usize, 0x01);
    world.u8(pawn_bool + fprop.bool_field_mask as usize, 0x01);
    world.u64(
        pawn_class + spec.ustruct.child_properties as usize,
        pawn_float as u64,
    );
    world.u64(
        pawn_class + spec.ustruct.property_link as usize,
        pawn_float as u64,
    );
    world.i32(pawn_class + spec.ustruct.properties_size as usize, 0x400);

    // --- SuperStruct chain --------------------------------------------------
    world.u64(
        actor_class + spec.ustruct.super_struct as usize,
        object_class as u64,
    );
    world.u64(
        pawn_class + spec.ustruct.super_struct as usize,
        actor_class as u64,
    );

    // --- UFunction chain (12 nodes, includes the two anchors) --------------
    install_actor_functions(
        &mut world,
        &spec,
        &classes,
        actor_class,
        function_class,
        code_start,
    );

    // --- instance values ----------------------------------------------------
    let instance = world.make_object("ActorInstance", actor_class, NULL_OUTER);
    world.u8(instance + 0x50, 1); // bHidden = true
    world.i32(instance + 0x30, 7); // PrimaryActorTick.Value
    world.f32(instance + 0x54, 1.5);
    world.i32(instance + 0x58, -42);
    world.f64(instance + 0x60, 2.25);
    world.u64(instance + 0x68, object_class as u64);
    world.fname(instance + 0x70, "HelloName");
    let text = world.alloc(8, 2);
    world.u16(text, b'H' as u16);
    world.u16(text + 2, b'i' as u16);
    world.u16(text + 4, 0);
    world.u64(instance + 0x78, text as u64);
    world.u32(instance + 0x78 + 8, 3);
    world.u32(instance + 0x78 + 12, 3);
    let array_data = world.alloc(12, 4);
    for (index, value) in [11i32, 22, 33].iter().enumerate() {
        world.i32(array_data + index * 4, *value);
    }
    world.u64(instance + 0x88, array_data as u64);
    world.u32(instance + 0x88 + 8, 3);
    world.u32(instance + 0x88 + 12, 3);
    world.u8(instance + 0xb0, 0xab);
    world.i64(instance + 0xb8, -123_456_789_012);
    world.f32(instance + 0xc8, 3.5);
    world.u8(instance + 0xd0, (-5i8) as u8);
    world.u16(instance + 0xd4, (-300i16) as u16);
    world.u16(instance + 0xd8, 60_000);
    world.u32(instance + 0xdc, 4_000_000_000);
    world.u64(instance + 0xe0, 0xdead_beef_1234_5678);

    let names = world.names();

    Scene {
        world,
        spec,
        layouts: spec.layouts(),
        object_class,
        actor_class,
        pawn_class,
        function_class,
        script_struct_class,
        struct_target,
        instance,
        code_start,
        code_end,
        property_names: defs.iter().map(|definition| definition.0).collect(),
        classes,
        names,
    }
}

/// Build the captured UE 5.8 `Actor`/`Object` UClass dump.
///
/// Offsets: `SuperStruct=0x40`, `Children=0x48`, `ChildProperties=0x50`,
/// `PropertiesSize=0x58`, `PropertyLink=0x70`; `+0x30` is
/// `StructBaseChainArray`, `+0x38` is `NumStructBasesInChainMinusOne` (Actor
/// 1, Pawn 2).  The small integer at `+0x38` and the Object UClass pointer at
/// `+0x40` are exactly the values the old scanner misread.
pub fn real_dump_scene() -> Scene {
    let mut scene = scene(Spec::ue5());
    let actor = scene.actor_class;
    let pawn = scene.pawn_class;
    let object = scene.object_class;

    // Actor header: flags 0x43, index 0xd, outer /Script/Engine, UField::Next 0.
    let engine = scene.world.alloc(0x30, 8);
    scene.world.fname(engine, "/Script/Engine");
    scene.world.u32(actor + 0x08, 0x43);
    scene.world.u32(actor + 0x0c, 0xd);
    scene.world.u64(actor + 0x20, engine as u64);
    scene.world.u64(actor + 0x28, 0);

    // StructBaseChain arrays and their super-depth counts.
    let actor_bases = scene.world.alloc(0x10, 8);
    scene.world.u64(actor_bases, object as u64);
    scene.world.u64(actor + 0x30, actor_bases as u64);
    scene.world.u32(actor + 0x38, 1);

    let pawn_bases = scene.world.alloc(0x20, 8);
    scene.world.u64(pawn_bases, pawn as u64);
    scene.world.u64(pawn_bases + 8, actor as u64);
    scene.world.u64(pawn_bases + 16, object as u64);
    scene.world.u64(pawn + 0x30, pawn_bases as u64);
    scene.world.u32(pawn + 0x38, 2);

    // Exact Actor size and the remaining real-dump pointers.
    scene.world.i32(actor + 0x58, 0x2a8);
    scene.world.u64(actor + 0x78, actor_bases as u64);
    scene.world.u64(actor + 0x88, object as u64);

    // Object UClass: SuperStruct is null, and it has its own fields too.
    scene.world.u64(object + 0x40, 0);
    scene.world.u32(object + 0x08, 0x43);
    scene.world.u32(object + 0x0c, 0);
    scene.world.u64(object + 0x28, 0);
    let object_bases = scene.world.alloc(0x10, 8);
    scene.world.u64(object_bases, object as u64);
    scene.world.u64(object + 0x30, object_bases as u64);
    scene.world.u32(object + 0x38, 0);
    scene.world.i32(object + 0x58, 0x10);

    // Object's own property (`SomeInt` in the Actor chain is an IntProperty).
    let mut some_int = scene.world.read_u64(actor + 0x50) as usize;
    for _ in 0..3 {
        some_int = scene
            .world
            .read_u64(some_int + scene.spec.ffield.next as usize) as usize;
    }
    let int_class = scene
        .world
        .read_u64(some_int + scene.spec.ffield.class_private as usize) as usize;
    let object_value = scene.world.alloc(0x200, 8);
    scene.world.u64(
        object_value + scene.spec.ffield.class_private as usize,
        int_class as u64,
    );
    scene.world.fname(
        object_value + scene.spec.ffield.name as usize,
        "ObjectValue",
    );
    let fprop = scene.spec.fproperty;
    scene.world.i32(object_value + fprop.array_dim as usize, 1);
    scene
        .world
        .i32(object_value + fprop.element_size as usize, 4);
    scene
        .world
        .u32(object_value + fprop.property_flags as usize, 0x1001);
    scene
        .world
        .i32(object_value + fprop.offset_internal as usize, 0);
    scene.world.u64(object + 0x50, object_value as u64);
    scene.world.u64(object + 0x70, object_value as u64);

    scene
}

// Exact addresses and bytes captured from the live UE 5.8 game.  The FField
// and FFieldClass regions are sparse mappings so the fixture reproduces the
// real tagged Owner pointer instead of rebasing it.
pub const CAPTURED_ACTOR_CLASS: usize = 0x7fff_ddff_2c90;
pub const CAPTURED_FFIELD0: usize = 0x7ff1_fe14_3480;
pub const CAPTURED_FFIELD1: usize = 0x7ff1_fe14_3400;
pub const CAPTURED_FFIELD_CLASS_STRUCT: usize = 0x6fff_f2a6_61b0;
pub const CAPTURED_FFIELD_CLASS_BOOL: usize = 0x6fff_f2a6_5860;

#[allow(clippy::too_many_arguments)]
fn write_property_node(
    world: &mut World,
    spec: &Spec,
    address: usize,
    owner: usize,
    class: usize,
    name: &str,
    element_size: i32,
    offset: i32,
) -> usize {
    let ffield = spec.ffield;
    let fprop = spec.fproperty;
    world.u64(address, 0x6ffff0ad6150); // FField vtable
    world.u64(address + ffield.class_private as usize, class as u64);
    world.u64(address + ffield.owner as usize, (owner | 1) as u64);
    world.fname(address + ffield.name as usize, name);
    world.u32(address + ffield.flags as usize, 0);
    world.i32(address + fprop.array_dim as usize, 1);
    world.i32(address + fprop.element_size as usize, element_size);
    world.u64(address + fprop.property_flags as usize, 0x1001);
    world.i32(address + fprop.offset_internal as usize, offset);
    address
}

/// A scene built from the exact `FField`/`FFieldClass` bytes captured in game.
pub fn captured_ue58_scene() -> Scene {
    let spec = Spec::ue5();
    let mut world = World::new();

    // Captured FName indices: BoolProperty=0x11, StructProperty=0x48,
    // bHidden=0xf7b91 and PrimaryActorTick=0xf7b99.
    world.register_name(0x11, "BoolProperty");
    world.register_name(0x48, "StructProperty");
    world.register_name(0xf7b91, "bHidden");
    world.register_name(0xf7b99, "PrimaryActorTick");

    world.map(CAPTURED_ACTOR_CLASS, 0x400);
    world.map(0x7ff1_fe14_2000, 0x2000); // 0x...3480 down to 0x...2b00
    world.map(0x6fff_f2a6_5000, 0x3000); // captured FFieldClasses

    let class_class = world.make_object("Class", 0, NULL_OUTER);
    let function_class = world.make_object("Function", class_class, NULL_OUTER);
    let object_class = world.make_object("Object", class_class, NULL_OUTER);
    let pawn_class = world.make_object("Pawn", class_class, NULL_OUTER);
    let script_struct_class = world.make_object("ScriptStruct", class_class, NULL_OUTER);
    let struct_target = world.make_object("TestStruct", script_struct_class, NULL_OUTER);
    let actor_class = world.make_object_at(CAPTURED_ACTOR_CLASS, "Actor", class_class, NULL_OUTER);

    let code = world.alloc(0x1000, 16);
    let (code_start, code_end) = (code, code + 0x1000);

    let mut classes = HashMap::new();
    for name in [
        "FloatProperty",
        "IntProperty",
        "DoubleProperty",
        "ObjectProperty",
        "NameProperty",
        "StrProperty",
        "ArrayProperty",
        "TextProperty",
        "ByteProperty",
        "EnumProperty",
        "ClassProperty",
        "Int64Property",
        "Int8Property",
        "Int16Property",
        "UInt16Property",
        "UInt32Property",
        "UInt64Property",
    ] {
        classes.insert(name, world.make_ffield_class(name));
    }
    // Exact captured FFieldClass objects (vtable at +0x00, FName at +0x08).
    world.write(
        CAPTURED_FFIELD_CLASS_STRUCT,
        &[
            0x28, 0xe1, 0xad, 0xf0, 0xff, 0x6f, 0x00, 0x00, // vtable-like
            0x48, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // Name StructProperty
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // Id
            0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, // CastFlags
            0x01, 0x80, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, // ClassFlags
            0x00, 0x57, 0xa6, 0xf2, 0xff, 0x6f, 0x00, 0x00, // SuperClass
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // DefaultObject
            0xa0, 0x8a, 0x5f, 0xeb, 0xff, 0x6f, 0x00, 0x00,
        ],
    );
    world.u64(CAPTURED_FFIELD_CLASS_BOOL, 0x6ffff0ade128);
    world.u32(CAPTURED_FFIELD_CLASS_BOOL + 0x08, 0x11); // BoolProperty
    world.u32(CAPTURED_FFIELD_CLASS_BOOL + 0x0c, 0);
    classes.insert("StructProperty", CAPTURED_FFIELD_CLASS_STRUCT);
    classes.insert("BoolProperty", CAPTURED_FFIELD_CLASS_BOOL);
    let class_of = |name: &str| -> usize { classes[name] };

    // Struct target for PrimaryActorTick (ElementSize is the captured 0x30).
    let struct_value = make_property(
        &mut world,
        &spec,
        struct_target,
        class_of("IntProperty"),
        "Value",
        4,
        0,
    );
    world.u64(
        struct_target + spec.ustruct.child_properties as usize,
        struct_value as u64,
    );
    world.i32(struct_target + spec.ustruct.properties_size as usize, 0x30);

    let defs: [(&str, &str, i32, i32); 19] = [
        ("PrimaryActorTick", "StructProperty", 0x30, 0x28),
        ("bHidden", "BoolProperty", 1, 0x58),
        ("Tags", "ArrayProperty", 0x10, 0x60),
        ("RootComponent", "ObjectProperty", 8, 0x70),
        ("CustomTimeDilation", "FloatProperty", 4, 0x78),
        ("SomeInt", "IntProperty", 4, 0x7c),
        ("SomeDouble", "DoubleProperty", 8, 0x80),
        ("SomeName", "NameProperty", 8, 0x88),
        ("SomeStr", "StrProperty", 0x10, 0x90),
        ("SomeText", "TextProperty", 0x18, 0xa0),
        ("SomeByte", "ByteProperty", 1, 0xb8),
        ("SomeInt64", "Int64Property", 8, 0xc0),
        ("bReplicates", "BoolProperty", 1, 0xc8),
        ("SomeFloat2", "FloatProperty", 4, 0xcc),
        ("SomeInt8", "Int8Property", 1, 0xd0),
        ("SomeInt16", "Int16Property", 2, 0xd4),
        ("SomeUInt16", "UInt16Property", 2, 0xd8),
        ("SomeUInt32", "UInt32Property", 4, 0xdc),
        ("SomeUInt64", "UInt64Property", 8, 0xe0),
    ];

    let address_of = |index: usize| -> usize { CAPTURED_FFIELD0 - index * 0x80 };
    let mut nodes = Vec::with_capacity(defs.len());
    for (index, (name, class, element_size, offset)) in defs.iter().enumerate() {
        let address = address_of(index);
        write_property_node(
            &mut world,
            &spec,
            address,
            actor_class,
            class_of(class),
            name,
            *element_size,
            *offset,
        );
        nodes.push(address);
    }
    // Overwrite the two captured nodes with their exact in-game `FName` indices.
    world.fname_with_index(
        CAPTURED_FFIELD0 + spec.ffield.name as usize,
        0xf7b99,
        "PrimaryActorTick",
    );
    world.fname_with_index(
        CAPTURED_FFIELD1 + spec.ffield.name as usize,
        0xf7b91,
        "bHidden",
    );
    // Captured bytes at Field[1] +0x3c: 00 00 00 00 10 00 18 00, then the
    // 0x58 Offset_Internal.  (RepIndex=0x10, BlueprintReplicationCondition=0x18.)
    world.u32(CAPTURED_FFIELD1 + 0x3c, 0);
    world.u16(CAPTURED_FFIELD1 + 0x40, 0x0010);
    world.u8(CAPTURED_FFIELD1 + 0x42, 0x18);
    world.u8(CAPTURED_FFIELD1 + 0x43, 0);
    world.i32(CAPTURED_FFIELD1 + 0x44, 0x58);

    let array_inner = make_property(
        &mut world,
        &spec,
        actor_class,
        class_of("IntProperty"),
        "Inner",
        4,
        0,
    );
    for index in 0..nodes.len() {
        let next = nodes.get(index + 1).copied().unwrap_or(0);
        let node = nodes[index];
        world.u64(node + spec.ffield.next as usize, next as u64);
        world.u64(node + spec.fproperty.link_next as usize, next as u64);
    }
    world.u64(
        nodes[0] + spec.fproperty.struct_property_struct as usize,
        struct_target as u64,
    );
    world.u64(
        nodes[2] + spec.fproperty.array_inner as usize,
        array_inner as u64,
    );
    for index in [1usize, 12] {
        let node = nodes[index];
        world.u8(node + spec.fproperty.bool_field_size as usize, 1);
        world.u8(node + spec.fproperty.bool_byte_offset as usize, 0);
        world.u8(node + spec.fproperty.bool_byte_mask as usize, 0x01);
        world.u8(node + spec.fproperty.bool_field_mask as usize, 0x01);
    }

    // Actor's captured UStruct header.  PropertiesSize is the real 0x2a8.
    world.u32(actor_class + 0x08, 0x43);
    world.u32(actor_class + 0x0c, 0xd);
    world.u64(actor_class + 0x28, 0);
    let actor_bases = world.alloc(0x10, 8);
    world.u64(actor_bases, object_class as u64);
    world.u64(actor_class + 0x30, actor_bases as u64);
    world.u32(actor_class + 0x38, 1);
    world.u64(actor_class + 0x40, object_class as u64);
    world.u64(actor_class + 0x50, nodes[0] as u64);
    world.i32(actor_class + 0x58, 0x2a8);
    world.u64(actor_class + 0x70, nodes[0] as u64);
    world.u64(actor_class + 0x78, actor_bases as u64);
    world.u64(actor_class + 0x88, object_class as u64);
    world.u64(object_class + 0x40, 0);
    world.u64(object_class + 0x28, 0);
    world.i32(object_class + 0x58, 0x10);

    // Pawn: two own fields plus the Actor super-chain link.
    let pawn_float = make_property(
        &mut world,
        &spec,
        pawn_class,
        class_of("FloatProperty"),
        "PawnSpeed",
        4,
        0x300,
    );
    let pawn_bool = make_property(
        &mut world,
        &spec,
        pawn_class,
        class_of("BoolProperty"),
        "bPawnFlag",
        1,
        0x308,
    );
    link(&mut world, &spec, pawn_float, pawn_bool);
    let fprop = spec.fproperty;
    world.u8(pawn_bool + fprop.bool_field_size as usize, 1);
    world.u8(pawn_bool + fprop.bool_byte_offset as usize, 0);
    world.u8(pawn_bool + fprop.bool_byte_mask as usize, 0x01);
    world.u8(pawn_bool + fprop.bool_field_mask as usize, 0x01);
    world.u64(
        pawn_class + spec.ustruct.child_properties as usize,
        pawn_float as u64,
    );
    world.u64(
        pawn_class + spec.ustruct.property_link as usize,
        pawn_float as u64,
    );
    world.i32(pawn_class + spec.ustruct.properties_size as usize, 0x400);
    world.u64(
        pawn_class + spec.ustruct.super_struct as usize,
        actor_class as u64,
    );

    // Actor's UFunction chain: Children at +0x48 and UField::Next at +0x28.
    install_actor_functions(
        &mut world,
        &spec,
        &classes,
        actor_class,
        function_class,
        code_start,
    );

    let instance = world.make_object("ActorInstance", actor_class, NULL_OUTER);
    world.u8(instance + 0x58, 1); // bHidden
    world.i32(instance + 0x30, 7); // PrimaryActorTick.Value

    let names = world.names();
    Scene {
        world,
        spec,
        layouts: spec.layouts(),
        object_class,
        actor_class,
        pawn_class,
        function_class,
        script_struct_class,
        struct_target,
        instance,
        code_start,
        code_end,
        property_names: defs.iter().map(|definition| definition.0).collect(),
        classes,
        names,
    }
}

// Exact addresses and bytes of the first Actor `UFunction` captured in game.
// `Next` points to the following UFunction 0xe0 bytes lower, so `sizeof` is
// `0xe0` and `Func` is the last pointer at `+0xd8`.
pub const CAPTURED_UFUNCTION0: usize = 0x7ff5_fe11_17e0;
pub const CAPTURED_UFUNCTION_CLASS: usize = 0x7fff_ddff_a4c0;
pub const CAPTURED_UFUNCTION_PARAMS: usize = 0x7ff4_7e10_c770;
pub const CAPTURED_UFUNCTION_PARAMS_NEXT: usize = 0x7ff4_7e10_c700;
pub const CAPTURED_UFUNCTION_FUNC: usize = 0x6fff_ec50_b630;
pub const CAPTURED_CODE_BASE: usize = 0x6fff_ec50_0000;
pub const CAPTURED_CODE_LEN: usize = 0x1_0000;

#[allow(clippy::too_many_arguments)]
fn write_param_property_at(
    world: &mut World,
    spec: &Spec,
    address: usize,
    owner: usize,
    class: usize,
    name: &str,
    element_size: i32,
    offset: i32,
    flags: u64,
) -> usize {
    let ffield = spec.ffield;
    let fprop = spec.fproperty;
    world.u64(address, 0x6ffff0ad6150); // FField vtable
    world.u64(address + ffield.class_private as usize, class as u64);
    world.u64(address + ffield.owner as usize, (owner | 1) as u64);
    world.fname(address + ffield.name as usize, name);
    world.u32(address + ffield.flags as usize, 0);
    world.i32(address + fprop.array_dim as usize, 1);
    world.i32(address + fprop.element_size as usize, element_size);
    world.u64(address + fprop.property_flags as usize, flags);
    world.i32(address + fprop.offset_internal as usize, offset);
    address
}

/// A scene whose first Actor UFunction is the exact in-game byte capture,
/// followed by eleven more functions at the real 0xe0-byte spacing.
pub fn captured_ufunction_scene() -> Scene {
    let mut scene = captured_ue58_scene();
    let spec = scene.spec;
    let actor = scene.actor_class;

    scene
        .world
        .map((CAPTURED_UFUNCTION0 - 12 * 0xe0) & !0xfff, 0x3000);
    scene.world.map(CAPTURED_UFUNCTION_CLASS & !0xfff, 0x1000);
    scene.world.map(CAPTURED_UFUNCTION_PARAMS & !0xfff, 0x1000);
    scene.world.map(CAPTURED_CODE_BASE, CAPTURED_CODE_LEN);

    let class_class = scene
        .world
        .read_u64(scene.function_class + uobject().class as usize) as usize;
    scene.world.make_object_at(
        CAPTURED_UFUNCTION_CLASS,
        "Function",
        class_class,
        NULL_OUTER,
    );

    let mut classes: HashMap<&'static str, usize> = HashMap::new();
    for name in [
        "IntProperty",
        "BoolProperty",
        "FloatProperty",
        "StructProperty",
    ] {
        classes.insert(name, scene.world.make_ffield_class(name));
    }

    let first = CAPTURED_UFUNCTION0;
    scene
        .world
        .make_object_at(first, "CapturedFunc", CAPTURED_UFUNCTION_CLASS, actor);
    // Exact captured UObject/UField words.
    scene.world.u64(first, 0x6ffff0a79f68);
    scene.world.u32(first + 0x08, 0x41);
    scene.world.u32(first + 0x0c, 0x2265);
    scene.world.u64(
        first + uobject().class as usize,
        CAPTURED_UFUNCTION_CLASS as u64,
    );
    scene
        .world
        .fname_with_index(first + uobject().name as usize, 0x2af72, "CapturedFunc");
    scene
        .world
        .u64(first + uobject().outer as usize, actor as u64);
    scene.world.u64(
        first + spec.ufield.next as usize,
        (CAPTURED_UFUNCTION0 - 0xe0) as u64,
    );
    scene.world.u64(first + 0x30, 0);
    scene.world.u32(first + 0x38, 0);
    scene
        .world
        .u64(first + spec.ustruct.super_struct as usize, 0);
    scene.world.u64(first + spec.ustruct.children as usize, 0);
    scene.world.u64(
        first + spec.ustruct.child_properties as usize,
        CAPTURED_UFUNCTION_PARAMS as u64,
    );
    scene
        .world
        .i32(first + spec.ustruct.properties_size as usize, 8);
    scene
        .world
        .u8(first + spec.ustruct.properties_size as usize + 4, 1);
    scene.world.u64(
        first + spec.ustruct.property_link as usize,
        CAPTURED_UFUNCTION_PARAMS as u64,
    );

    // The two captured parameters: int32 parm at 0, bool return at 4.
    write_param_property_at(
        &mut scene.world,
        &spec,
        CAPTURED_UFUNCTION_PARAMS,
        first,
        classes["IntProperty"],
        "Amount",
        4,
        0,
        CPF_PARM,
    );
    write_param_property_at(
        &mut scene.world,
        &spec,
        CAPTURED_UFUNCTION_PARAMS_NEXT,
        first,
        classes["BoolProperty"],
        "ReturnValue",
        1,
        4,
        CPF_PARM | CPF_RETURN_PARM,
    );
    scene.world.u64(
        CAPTURED_UFUNCTION_PARAMS + spec.ffield.next as usize,
        CAPTURED_UFUNCTION_PARAMS_NEXT as u64,
    );
    scene.world.u64(
        CAPTURED_UFUNCTION_PARAMS + spec.fproperty.link_next as usize,
        CAPTURED_UFUNCTION_PARAMS_NEXT as u64,
    );

    // Exact captured UFunction header (`0xe0`-byte object).
    let layout = spec.ufunction;
    scene.world.u32(
        first + layout.function_flags as usize,
        CAPTURED_FUNCTION_FLAGS,
    );
    scene.world.u8(first + layout.num_parms as usize, 2);
    scene.world.u16(first + layout.parms_size as usize, 5);
    scene
        .world
        .u16(first + layout.return_value_offset as usize, 4);
    scene.world.u16(first + 0xba, 0);
    scene.world.u16(first + 0xbc, 0);
    scene.world.u64(first + 0xc0, 0);
    scene.world.u64(first + 0xc8, 0);
    scene.world.u32(first + 0xd0, 0);
    scene
        .world
        .u64(first + layout.func as usize, CAPTURED_UFUNCTION_FUNC as u64);

    // The remaining eleven functions live 0xe0 bytes below each other.
    for (index, definition) in ACTOR_FUNCTIONS.iter().enumerate().skip(1) {
        let address = CAPTURED_UFUNCTION0 - index * 0xe0;
        scene
            .world
            .make_object_at(address, definition.name, CAPTURED_UFUNCTION_CLASS, actor);
        let next = if index + 1 < ACTOR_FUNCTIONS.len() {
            address - 0xe0
        } else {
            0
        };
        scene
            .world
            .u64(address + spec.ufield.next as usize, next as u64);
        install_function(
            &mut scene.world,
            &spec,
            &classes,
            address,
            definition.flags,
            CAPTURED_CODE_BASE + 0x100 + index * 0x10,
            definition.params,
        );
    }
    scene
        .world
        .u64(actor + spec.ustruct.children as usize, first as u64);

    scene.code_start = CAPTURED_CODE_BASE;
    scene.code_end = CAPTURED_CODE_BASE + CAPTURED_CODE_LEN;
    scene.names = scene.world.names();
    scene
}

impl Scene {
    pub fn targets(&self) -> pndm_ue::CalibrationTargets {
        pndm_ue::CalibrationTargets {
            object_class: self.object_class,
            actor_class: self.actor_class,
            pawn_class: self.pawn_class,
            code_start: self.code_start,
            code_end: self.code_end,
            uobject: uobject(),
            name_index_limit: self.world.name_index_limit(),
        }
    }

    pub fn properties(&self) -> Vec<&'static str> {
        self.property_names.clone()
    }

    pub fn expected_names(&self) -> pndm_ue::ExpectedNames {
        self.world.expected_names()
    }
}

/// A calibrated scene plus the addresses the reflection test needs.
pub struct Scene {
    pub world: World,
    pub spec: Spec,
    pub layouts: Layouts,
    pub object_class: usize,
    pub actor_class: usize,
    pub pawn_class: usize,
    pub function_class: usize,
    pub script_struct_class: usize,
    pub struct_target: usize,
    pub instance: usize,
    pub code_start: usize,
    pub code_end: usize,
    pub property_names: Vec<&'static str>,
    pub classes: HashMap<&'static str, usize>,
    pub names: HashMap<u32, String>,
}
