//! M3: parameter packing and property writes on a synthetic UE5 scene.

mod common;

use std::cell::{Cell, RefCell};
use std::collections::HashMap;

use common::{
    install_function, link, make_property, scene, ParamDef, Scene, Spec, TableNames, BASE,
    CPF_PARM, CPF_RETURN_PARM, FUNC_NATIVE,
};
use pndm_scan::layout::{GUObjectArrayLayout, Memory};
use pndm_ue::{
    call_function, copy_struct_properties, flags_mark_template, is_class_meta_class_name,
    CallDiagnostic, CallStep, EngineOps, Layouts, ObjPtr, ObjectArray, PropertyKind, Reflection, Value, RF_ARCHETYPE_OBJECT,
    RF_CLASS_DEFAULT_OBJECT,
};

const LAYOUT: GUObjectArrayLayout = GUObjectArrayLayout {
    objects_offset: 0,
    num_elements_offset: 0x08,
    max_elements_offset: 0x0c,
    num_chunks_offset: 0x10,
    max_chunks_offset: 0x14,
    item_size: 0x18,
    object_offset: 0x08,
    chunk_size: 64 * 1024,
};

const ALLOC_BASE: usize = 0x2000_0000;
const ALLOC_LEN: usize = 0x10_0000;
/// UE5 `FText` is 24 bytes (`0x18`): the fixture deliberately returns the full
/// width so a 16-byte truncation is caught.
const MOCK_TEXT: [u8; 24] = [0x11; 24];

struct MockOps {
    names: RefCell<HashMap<String, (u32, u32)>>,
    next_name: Cell<u32>,
    next_alloc: Cell<usize>,
    alloc_end: usize,
    freed: RefCell<Vec<usize>>,
    sized_frees: RefCell<Vec<(usize, usize)>>,
    parms_size: Cell<usize>,
    last_parms: RefCell<Vec<u8>>,
    returns: RefCell<Vec<(usize, Vec<u8>)>>,
    text: [u8; 24],
    /// Mock reference count for the single `FText` returned by
    /// `string_to_text`.
    text_refs: Cell<i32>,
    text_releases: Cell<i32>,
    release_text_on_event: Cell<bool>,
    text_to_string_calls: Cell<usize>,
    /// Offset (from the block start) of 8 bytes the fake engine overwrites.
    stray_write: Cell<Option<usize>>,
    string_to_text_calls: Cell<usize>,
    /// Fake `operator=` on the return slot: offset whose old 8 bytes are "released".
    assign_return_at: Cell<Option<usize>>,
    stale_releases: Cell<usize>,
    errors: RefCell<Vec<String>>,
}

impl MockOps {
    fn new(world_names: HashMap<u32, String>) -> Self {
        let mut names = HashMap::new();
        let mut next = 0x10_0000u32;
        for (index, name) in world_names {
            names.insert(name, (index, 0));
            next = next.max(index + 1);
        }
        Self {
            names: RefCell::new(names),
            next_name: Cell::new(next),
            next_alloc: Cell::new(ALLOC_BASE),
            alloc_end: ALLOC_BASE + ALLOC_LEN,
            freed: RefCell::new(Vec::new()),
            sized_frees: RefCell::new(Vec::new()),
            parms_size: Cell::new(0),
            last_parms: RefCell::new(Vec::new()),
            returns: RefCell::new(Vec::new()),
            text: MOCK_TEXT,
            text_refs: Cell::new(0),
            text_releases: Cell::new(0),
            release_text_on_event: Cell::new(false),
            text_to_string_calls: Cell::new(0),
            stray_write: Cell::new(None),
            string_to_text_calls: Cell::new(0),
            assign_return_at: Cell::new(None),
            stale_releases: Cell::new(0),
            errors: RefCell::new(Vec::new()),
        }
    }

    fn set_return(&self, offset: usize, bytes: &[u8]) {
        self.returns.borrow_mut().push((offset, bytes.to_vec()));
    }

    fn parms(&self) -> Vec<u8> {
        self.last_parms.borrow().clone()
    }
}

impl EngineOps for MockOps {
    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        if let Some(key) = self.names.borrow().get(name) {
            return Some(*key);
        }
        let index = self.next_name.get();
        self.next_name.set(index + 1);
        self.names.borrow_mut().insert(name.to_string(), (index, 0));
        Some((index, 0))
    }

    fn fname_to_string(&self, comparison_index: u32, number: u32) -> Option<String> {
        let base = self
            .names
            .borrow()
            .iter()
            .find(|(_, (index, _))| *index == comparison_index)
            .map(|(name, _)| name.clone())?;
        Some(if number == 0 {
            base
        } else {
            format!("{base}_{}", number - 1)
        })
    }

    fn malloc(&self, size: usize) -> Option<usize> {
        let addr = (self.next_alloc.get() + 15) & !15;
        let end = addr.checked_add(size)?;
        if end > self.alloc_end {
            return None;
        }
        self.next_alloc.set(end);
        Some(addr)
    }

    fn free(&self, ptr: usize) {
        self.freed.borrow_mut().push(ptr);
    }

    fn free_sized(&self, ptr: usize, size: usize) {
        self.sized_frees.borrow_mut().push((ptr, size));
        self.free(ptr);
    }

    fn call_error(&self, message: &str) {
        self.errors.borrow_mut().push(message.to_string());
    }

    fn process_event(&self, _object: usize, _function: usize, parms: *mut u8) {
        let size = self.parms_size.get();
        if let Some(offset) = self.assign_return_at.get() {
            // `*(FText*)Result = value` first releases the old TRefCountPtr.
            let mut old = [0u8; 8];
            // SAFETY: the offset lies inside the caller's parameter block.
            unsafe { std::ptr::copy_nonoverlapping(parms.add(offset), old.as_mut_ptr(), 8) };
            if u64::from_le_bytes(old) != 0 {
                self.stale_releases.set(self.stale_releases.get() + 1);
            }
            unsafe { std::ptr::write_bytes(parms.add(offset), 0x33, 8) };
        }
        if let Some(offset) = self.stray_write.get() {
            // SAFETY: the test only targets bytes inside the reserved area or
            // the 64-byte canary behind it, both owned by the caller's buffer.
            unsafe { std::ptr::write_bytes(parms.add(offset), 0x5A, 8) };
        }
        // SAFETY: the caller allocated a buffer of at least `parms_size` bytes
        // and keeps it alive for the duration of the call.
        let bytes = unsafe { std::slice::from_raw_parts(parms, size) };
        *self.last_parms.borrow_mut() = bytes.to_vec();
        // Simulate a by-value `FText` parameter: the callee moves the value
        // out of the parameter block and destroys it once.  The source
        // reference produced by `string_to_text` stays leaked.
        if self.release_text_on_event.get() && bytes == MOCK_TEXT {
            self.text_releases.set(self.text_releases.get() + 1);
            self.text_refs.set(self.text_refs.get() - 1);
        }
        for (offset, value) in self.returns.borrow().iter() {
            // SAFETY: test fixtures only write inside the parameter block.
            unsafe {
                std::ptr::copy_nonoverlapping(value.as_ptr(), parms.add(*offset), value.len());
            }
        }
    }

    fn string_to_text(
        &self,
        _layouts: &Layouts,
        _memory: &dyn pndm_scan::layout::Memory,
        _text: &str,
    ) -> Option<Vec<u8>> {
        self.string_to_text_calls
            .set(self.string_to_text_calls.get() + 1);
        Some(self.text.to_vec())
    }

    fn text_to_string(
        &self,
        _layouts: &Layouts,
        _memory: &dyn pndm_scan::layout::Memory,
        _text: &[u8],
    ) -> Option<String> {
        self.text_to_string_calls
            .set(self.text_to_string_calls.get() + 1);
        Some("mock text".to_string())
    }
}

fn setup() -> (Scene, Layouts) {
    let scene = scene(Spec::ue5());
    let expected = scene.expected_names();
    let layouts = pndm_ue::calibrate_layouts(&scene.world, &scene.targets(), &expected)
        .expect("scene must calibrate");
    (scene, layouts)
}

fn reflection<'a>(scene: &'a Scene, layouts: Layouts) -> Reflection<'a, common::World, TableNames> {
    let array = ObjectArray::new(&scene.world, BASE, LAYOUT);
    Reflection::new(array, TableNames(scene.names.clone())).with_layouts(layouts)
}

fn function(scene: &Scene, layouts: Layouts, name: &str) -> pndm_ue::FunctionInfo {
    let array = ObjectArray::new(&scene.world, BASE, LAYOUT);
    let mut reflection =
        Reflection::new(array, TableNames(scene.names.clone())).with_layouts(layouts);
    reflection
        .find_function(ObjPtr::from_raw(scene.actor_class), name)
        .unwrap_or_else(|| panic!("missing function {name}"))
}

fn i32_at(bytes: &[u8], offset: usize) -> i32 {
    i32::from_le_bytes(bytes[offset..offset + 4].try_into().unwrap())
}

fn f32_at(bytes: &[u8], offset: usize) -> f32 {
    f32::from_le_bytes(bytes[offset..offset + 4].try_into().unwrap())
}

fn u32_at(bytes: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes(bytes[offset..offset + 4].try_into().unwrap())
}

fn u64_at(bytes: &[u8], offset: usize) -> u64 {
    u64::from_le_bytes(bytes[offset..offset + 8].try_into().unwrap())
}

#[test]
fn packs_integer_arguments_and_reads_the_return_value() {
    let (scene, layouts) = setup();
    let func = function(&scene, layouts, "FuncC");
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(func.parms_size as usize);
    ops.set_return(8, &5i32.to_le_bytes());

    let values = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        func.address,
        &[Value::Int32(2), Value::Int32(3)],
    )
    .expect("call must succeed");

    assert_eq!(values.return_value, Some(Value::Int32(5)));
    assert!(values.out_params.is_empty());
    let parms = ops.parms();
    assert_eq!(i32_at(&parms, 0), 2);
    assert_eq!(i32_at(&parms, 4), 3);
    assert_eq!(i32_at(&parms, 8), 0, "return starts zeroed");
}

#[test]
fn packs_floats_and_reads_a_vector_return() {
    let (scene, layouts) = setup();

    let speed = function(&scene, layouts, "FuncB");
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(speed.parms_size as usize);
    call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        speed.address,
        &[Value::Float(1.5)],
    )
    .expect("float call must succeed");
    assert_eq!(f32_at(&ops.parms(), 0), 1.5);

    let location = function(&scene, layouts, "K2_GetActorLocation");
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(location.parms_size as usize);
    let mut vector = Vec::new();
    for value in [1.25f64, -2.5, 3.0] {
        vector.extend_from_slice(&value.to_le_bytes());
    }
    ops.set_return(0, &vector);

    let values = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        location.address,
        &[],
    )
    .expect("vector call must succeed");
    assert_eq!(values.return_value, Some(Value::Vector([1.25, -2.5, 3.0])));
}

fn bool_param(name: &'static str, offset: i32, flags: u64) -> ParamDef {
    ParamDef {
        name,
        class: "BoolProperty",
        element_size: 1,
        offset,
        flags,
    }
}

#[test]
fn failed_fresh_allocation_write_reports_requested_size() {
    let (scene, _layouts) = setup();
    let ops = MockOps::new(scene.world.names());
    // The mock allocator returns an address that is not mapped in the world.
    assert!(pndm_ue::alloc_zeroed(&ops, &scene.world, 42).is_none());
    assert_eq!(ops.sized_frees.borrow().as_slice(), &[(ALLOC_BASE, 42)]);
    assert_eq!(ops.freed.borrow().as_slice(), &[ALLOC_BASE]);
}

#[test]
fn packs_bool_name_string_and_text_parameters() {
    let (mut scene, layouts) = setup();
    // FString storage for the mock allocator.
    scene.world.map(ALLOC_BASE, ALLOC_LEN);

    let params = [
        bool_param("Flag", 0, CPF_PARM),
        ParamDef {
            name: "Speed",
            class: "FloatProperty",
            element_size: 4,
            offset: 4,
            flags: CPF_PARM,
        },
        ParamDef {
            name: "SomeName",
            class: "NameProperty",
            element_size: 8,
            offset: 8,
            flags: CPF_PARM,
        },
        ParamDef {
            name: "SomeStr",
            class: "StrProperty",
            element_size: 0x10,
            offset: 0x10,
            flags: CPF_PARM,
        },
        ParamDef {
            name: "SomeText",
            class: "TextProperty",
            element_size: 0x18,
            offset: 0x20,
            flags: CPF_PARM,
        },
        bool_param("ReturnValue", 0x38, CPF_PARM | CPF_RETURN_PARM),
    ];

    let function_address = scene
        .world
        .make_object("TestAllParams", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x1000,
        &params,
    );
    // `install_function` does not fill the FBoolProperty mask bytes.
    let mut node = scene
        .world
        .read_u64(function_address + scene.spec.ustruct.child_properties as usize)
        as usize;
    while node != 0 {
        let fprop = scene.spec.fproperty;
        if scene
            .world
            .read_u64(node + scene.spec.ffield.class_private as usize)
            == scene.classes["BoolProperty"] as u64
        {
            scene.world.u8(node + fprop.bool_field_size as usize, 1);
            scene.world.u8(node + fprop.bool_byte_offset as usize, 0);
            scene.world.u8(node + fprop.bool_byte_mask as usize, 0x01);
            scene.world.u8(node + fprop.bool_field_mask as usize, 0x01);
        }
        node = scene.world.read_u64(node + scene.spec.ffield.next as usize) as usize;
    }

    // The fixture set ParmsSize to the last parameter end (0x31) and aligned
    // PropertiesSize up; give the mock the same ParmsSize the header holds.
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x40);
    ops.set_return(0x38, &[1]);

    let values = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[
            Value::Bool(true),
            Value::Float(2.5),
            Value::Name("HelloName".into()),
            Value::Str("Hi".into()),
            Value::Text("Pandemonium".into()),
        ],
    )
    .expect("packing call must succeed");
    assert_eq!(values.return_value, Some(Value::Bool(true)));

    let parms = ops.parms();
    assert_eq!(parms[0] & 1, 1, "bool bit set through the mask");
    assert_eq!(f32_at(&parms, 4), 2.5);
    let hello = scene
        .names
        .iter()
        .find(|(_, n)| n.as_str() == "HelloName")
        .unwrap();
    assert_eq!(u32_at(&parms, 8), *hello.0);
    assert_eq!(u32_at(&parms, 12), 0);

    let data = u64_at(&parms, 0x10) as usize;
    assert!((ALLOC_BASE..ALLOC_BASE + ALLOC_LEN).contains(&data));
    assert_eq!(u32_at(&parms, 0x18), 3, "Num includes the NUL");
    let mut wide = [0u16; 3];
    for (index, unit) in wide.iter_mut().enumerate() {
        let mut bytes = [0u8; 2];
        assert!(scene.world.read_into(data + index * 2, &mut bytes));
        *unit = u16::from_le_bytes(bytes);
    }
    assert_eq!(wide, [b'H' as u16, b'i' as u16, 0]);
    assert_eq!(&parms[0x20..0x38], &MOCK_TEXT);
}

#[test]
fn missing_and_extra_arguments_are_rejected() {
    let (scene, layouts) = setup();
    let func = function(&scene, layouts, "FuncC");
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(func.parms_size as usize);

    let missing = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        func.address,
        &[Value::Int32(1)],
    );
    assert!(missing.is_err());

    let extra = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        func.address,
        &[Value::Int32(1), Value::Int32(2), Value::Int32(3)],
    );
    assert!(extra.is_err());
}

fn append_actor_property(
    scene: &mut Scene,
    name: &str,
    class: &str,
    element_size: i32,
    offset: i32,
) -> usize {
    let mut last = scene
        .world
        .read_u64(scene.actor_class + scene.spec.ustruct.child_properties as usize)
        as usize;
    assert_ne!(last, 0);
    loop {
        let next = scene.world.read_u64(last + scene.spec.ffield.next as usize) as usize;
        if next == 0 {
            break;
        }
        last = next;
    }
    let node = make_property(
        &mut scene.world,
        &scene.spec,
        scene.actor_class,
        scene.classes[class],
        name,
        element_size,
        offset,
    );
    link(&mut scene.world, &scene.spec, last, node);
    node
}

#[test]
fn writes_primitives_bools_names_strings_and_text() {
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);
    // A real UE5 24-byte (`0x18`) FText property that M3 can write.
    append_actor_property(&mut scene, "SomeFText", "TextProperty", 0x18, 0x100);
    scene.names = scene.world.names();

    let ops = MockOps::new(scene.world.names());
    let instance = ObjPtr::from_raw(scene.instance);
    let mut reflection = reflection(&scene, layouts);

    reflection
        .set_property(instance, "bHidden", &Value::Bool(false), &ops)
        .expect("bool write");
    let hidden = reflection
        .find_property(ObjPtr::from_raw(scene.actor_class), "bHidden")
        .unwrap();
    assert_eq!(reflection.read_value(instance, &hidden), Value::Bool(false));

    reflection
        .set_property(instance, "CustomTimeDilation", &Value::Float(2.5), &ops)
        .expect("float write");
    let dilation = reflection
        .find_property(ObjPtr::from_raw(scene.actor_class), "CustomTimeDilation")
        .unwrap();
    assert_eq!(
        reflection.read_value(instance, &dilation),
        Value::Float(2.5)
    );

    reflection
        .set_property(instance, "SomeName", &Value::Name("NewName".into()), &ops)
        .expect("FName write");
    // `NameCache` is read-only and the mock added `NewName` to its own table;
    // compare the raw FName identity instead of rendering through the cache.
    let written = ops.find_name("NewName").unwrap();
    assert_eq!(
        scene.world.read_u64(scene.instance + 0x70) as u32,
        written.0
    );

    let old_string = scene.world.read_u64(scene.instance + 0x78) as usize;
    reflection
        .set_property(instance, "SomeStr", &Value::Str("Hello".into()), &ops)
        .expect("FString write");
    let string = reflection
        .find_property(ObjPtr::from_raw(scene.actor_class), "SomeStr")
        .unwrap();
    assert_eq!(
        reflection.read_value(instance, &string),
        Value::Str("Hello".into())
    );
    let new_string = scene.world.read_u64(scene.instance + 0x78) as usize;
    assert_ne!(new_string, old_string);
    assert!((ALLOC_BASE..ALLOC_BASE + ALLOC_LEN).contains(&new_string));
    assert!(
        ops.freed.borrow().is_empty(),
        "the old engine buffer must not be freed"
    );

    // A shorter string fits the new capacity and must not allocate again.
    let alloc_before = ops.next_alloc.get();
    reflection
        .set_property(instance, "SomeStr", &Value::Str("Yo".into()), &ops)
        .expect("FString reuse");
    assert_eq!(ops.next_alloc.get(), alloc_before);
    assert_eq!(
        reflection.read_value(instance, &string),
        Value::Str("Yo".into())
    );

    reflection
        .set_property(instance, "SomeFText", &Value::Text("hello".into()), &ops)
        .expect("FText write");
    let text_bytes = {
        let mut bytes = [0u8; 24];
        assert!(scene.world.read_into(scene.instance + 0x100, &mut bytes));
        bytes
    };
    assert_eq!(text_bytes, MOCK_TEXT);
}

#[test]
fn struct_copy_preserves_raw_names_and_deep_copies_owned_fields() {
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);
    let copy = scene.world.make_object("ActorCopy", scene.actor_class, 0);

    let ops = MockOps::new(scene.world.names());
    let instance = ObjPtr::from_raw(scene.instance);
    let target = ObjPtr::from_raw(copy);
    let mut reflection = reflection(&scene, layouts);
    let properties = reflection.properties(ObjPtr::from_raw(scene.actor_class));
    copy_struct_properties(
        &scene.world,
        &scene.world,
        &scene.world,
        &ops,
        &layouts,
        scene.instance,
        copy,
        &properties,
        &mut reflection,
        0,
    )
    .expect("struct copy");

    // FName fields keep their raw (ComparisonIndex, Number) identity.
    assert_eq!(
        scene.world.read_u64(copy + 0x70),
        scene.world.read_u64(scene.instance + 0x70)
    );
    // Nested structs and scalars are copied by value.
    for name in [
        "PrimaryActorTick",
        "bHidden",
        "CustomTimeDilation",
        "SomeInt",
        "SomeInt64",
        "SomeByte",
        "SomeUInt64",
    ] {
        let property = properties
            .iter()
            .find(|property| property.name == name)
            .unwrap_or_else(|| panic!("missing {name}"));
        assert_eq!(
            reflection.read_value(target, property),
            reflection.read_value(instance, property),
            "{name}"
        );
    }
    // FString and TArray receive new engine allocations instead of sharing the
    // source pointers.
    assert_ne!(
        scene.world.read_u64(copy + 0x78),
        scene.world.read_u64(scene.instance + 0x78)
    );
    assert_ne!(
        scene.world.read_u64(copy + 0x88),
        scene.world.read_u64(scene.instance + 0x88)
    );
}

/// A struct whose reflected fields (`SomeInt` at 0x58, `SomeInt64` at 0xb8)
/// surround unreflected native storage (a fake `TSharedPtr`, 0x60..0xb0).
/// Copies must never carry the unreflected bytes across.
#[test]
fn struct_copies_never_carry_unreflected_native_members() {
    const GAP: std::ops::Range<usize> = 0x60..0xb0;
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);
    let source = scene.instance;
    let fresh = scene.world.make_object("Fresh", scene.actor_class, 0);
    let dirty = scene.world.make_object("Dirty", scene.actor_class, 0);
    let second = scene.world.make_object("Second", scene.actor_class, 0);
    scene.world.write(source + 0x58, &7i32.to_le_bytes());
    scene.world.write(source + 0xb8, &9i64.to_le_bytes());
    scene.world.write(source + GAP.start, &[0xAA; 0x50]);
    scene.world.write(dirty + GAP.start, &[0x55; 0x50]);

    let ops = MockOps::new(scene.world.names());
    let mut reflection = reflection(&scene, layouts);
    let all = reflection.properties(ObjPtr::from_raw(scene.actor_class));
    let reflected: Vec<_> = all
        .into_iter()
        .filter(|property| property.name == "SomeInt" || property.name == "SomeInt64")
        .collect();
    assert_eq!(reflected.len(), 2);

    let copy = |from: usize, to: usize, reflection: &mut Reflection<'_, _, _>| {
        copy_struct_properties(
            &scene.world,
            &scene.world,
            &scene.world,
            &ops,
            &layouts,
            from,
            to,
            &reflected,
            reflection,
            0,
        )
        .expect("struct copy")
    };
    let region = |at: usize| {
        let mut bytes = [0u8; 0x50];
        assert!(scene.world.read_into(at + GAP.start, &mut bytes));
        bytes
    };

    // Read/param style copy into a zeroed destination.
    copy(source, fresh, &mut reflection);
    assert_eq!(region(fresh), [0u8; 0x50]);
    assert_eq!(scene.world.read_u64(fresh + 0xb8), 9);
    assert_eq!(scene.world.read_u64(fresh + 0x58) as u32, 7);
    // Assignment onto a live destination keeps the destination's own bytes.
    copy(source, dirty, &mut reflection);
    assert_eq!(region(dirty), [0x55u8; 0x50]);
    assert_eq!(scene.world.read_u64(dirty + 0xb8), 9);
    // A copy of a copy is still clean.
    copy(fresh, second, &mut reflection);
    assert_eq!(region(second), [0u8; 0x50]);
    assert_eq!(scene.world.read_u64(second + 0xb8), 9);
}

/// One field of a synthetic `UScriptStruct`:
/// (name, FField class, element size, offset, nested struct).
type FieldDef = (&'static str, &'static str, i32, i32, Option<usize>);

fn make_struct(scene: &mut Scene, name: &str, size: i32, fields: &[FieldDef]) -> usize {
    let target = scene
        .world
        .make_object(name, scene.script_struct_class, 0);
    let mut nodes = Vec::new();
    for (field, class, element_size, offset, nested) in fields {
        if !scene.classes.contains_key(class) {
            let created = scene.world.make_ffield_class(class);
            scene.classes.insert(class, created);
        }
        let node = make_property(
            &mut scene.world,
            &scene.spec,
            target,
            scene.classes[class],
            field,
            *element_size,
            *offset,
        );
        match *class {
            "StructProperty" => scene.world.u64(
                node + scene.spec.fproperty.struct_property_struct as usize,
                nested.expect("struct field needs a type") as u64,
            ),
            "BoolProperty" => {
                let fprop = scene.spec.fproperty;
                scene.world.u8(node + fprop.bool_field_size as usize, 1);
                scene.world.u8(node + fprop.bool_byte_offset as usize, 0);
                scene.world.u8(node + fprop.bool_byte_mask as usize, 0x04);
                scene.world.u8(node + fprop.bool_field_mask as usize, 0x04);
            }
            _ => {}
        }
        nodes.push(node);
    }
    for pair in nodes.windows(2) {
        link(&mut scene.world, &scene.spec, pair[0], pair[1]);
    }
    scene.world.u64(
        target + scene.spec.ustruct.child_properties as usize,
        nodes[0] as u64,
    );
    scene.world.u64(
        target + scene.spec.ustruct.property_link as usize,
        nodes[0] as u64,
    );
    scene
        .world
        .i32(target + scene.spec.ustruct.properties_size as usize, size);
    target
}

/// An `FButtonStyle`-shaped value: three `FSlateBrush`es with nested
/// `Margin`/`TintColor` structs, a `TObjectPtr` `ResourceObject`, `DrawAs` and
/// a bitfield bool.  Unreflected padding sits between the fields.
fn button_style_types(scene: &mut Scene) -> (usize, usize) {
    let margin = make_struct(
        scene,
        "Margin",
        8,
        &[
            ("Left", "FloatProperty", 4, 0, None),
            ("Right", "FloatProperty", 4, 4, None),
        ],
    );
    let linear = make_struct(
        scene,
        "LinearColor",
        8,
        &[
            ("R", "FloatProperty", 4, 0, None),
            ("G", "FloatProperty", 4, 4, None),
        ],
    );
    let slate_color = make_struct(
        scene,
        "SlateColor",
        12,
        &[
            ("SpecifiedColor", "StructProperty", 8, 0, Some(linear)),
            ("ColorUseRule", "ByteProperty", 1, 8, None),
        ],
    );
    let brush = make_struct(
        scene,
        "SlateBrush",
        0x30,
        &[
            ("Margin", "StructProperty", 8, 0x08, Some(margin)),
            ("TintColor", "StructProperty", 12, 0x10, Some(slate_color)),
            ("ResourceObject", "ObjectPtrProperty", 8, 0x20, None),
            ("DrawAs", "ByteProperty", 1, 0x28, None),
            ("bIsDynamicallyLoaded", "BoolProperty", 1, 0x29, None),
        ],
    );
    let style = make_struct(
        scene,
        "ButtonStyle",
        0x90,
        &[
            ("Normal", "StructProperty", 0x30, 0x00, Some(brush)),
            ("Hovered", "StructProperty", 0x30, 0x30, Some(brush)),
            ("Pressed", "StructProperty", 0x30, 0x60, Some(brush)),
        ],
    );
    (brush, style)
}

fn fill_brush(world: &mut common::World, at: usize, object: u64, draw_as: u8, tint: f32) {
    world.f32(at + 0x08, 1.5); // Margin.Left
    world.f32(at + 0x0c, 2.5); // Margin.Right
    world.f32(at + 0x10, tint); // TintColor.SpecifiedColor.R
    world.f32(at + 0x14, tint / 2.0); // ... .G
    world.u8(at + 0x18, 1); // TintColor.ColorUseRule
    world.u64(at + 0x20, object); // ResourceObject
    world.u8(at + 0x28, draw_as); // DrawAs
    world.u8(at + 0x29, 0x04); // bIsDynamicallyLoaded
}

fn read_brush(world: &common::World, at: usize) -> (f32, f32, f32, f32, u8, u64, u8, u8) {
    let mut bytes = [0u8; 0x30];
    assert!(world.read_into(at, &mut bytes));
    (
        f32_at(&bytes, 0x08),
        f32_at(&bytes, 0x0c),
        f32_at(&bytes, 0x10),
        f32_at(&bytes, 0x14),
        bytes[0x18],
        u64_at(&bytes, 0x20),
        bytes[0x28],
        bytes[0x29],
    )
}

#[test]
fn button_style_copy_keeps_nested_structs_and_object_references() {
    let (mut scene, layouts) = setup();
    let (_brush, style) = button_style_types(&mut scene);
    scene.names = scene.world.names();
    let source = scene.world.alloc(0x90, 8);
    let fresh = scene.world.alloc(0x90, 8);
    let dirty = scene.world.alloc(0x90, 8);
    fill_brush(&mut scene.world, source, 0xAAAA_0001, 5, 0.25);
    fill_brush(&mut scene.world, source + 0x30, 0xBBBB_0002, 7, 0.75);
    fill_brush(&mut scene.world, source + 0x60, 0xCCCC_0003, 9, 1.0);
    // Unreflected padding inside a brush must never be carried across.
    scene.world.write(source + 0x2a, &[0xEE; 6]);
    scene.world.write(dirty + 0x2a, &[0x11; 6]);

    let ops = MockOps::new(scene.world.names());
    let mut reflection = reflection(&scene, layouts);
    let props = reflection.properties(ObjPtr::from_raw(style));
    assert_eq!(props.len(), 3);
    for target in [fresh, dirty] {
        copy_struct_properties(
            &scene.world,
            &scene.world,
            &scene.world,
            &ops,
            &layouts,
            source,
            target,
            &props,
            &mut reflection,
            0,
        )
        .expect("button style copy");
        for (slot, object, draw_as, tint) in [
            (0x00usize, 0xAAAA_0001u64, 5u8, 0.25f32),
            (0x30, 0xBBBB_0002, 7, 0.75),
            (0x60, 0xCCCC_0003, 9, 1.0),
        ] {
            // Margin, TintColor (nested), ResourceObject, DrawAs and the
            // bitfield bool all survive.
            assert_eq!(
                read_brush(&scene.world, target + slot),
                (1.5, 2.5, tint, tint / 2.0, 1, object, draw_as, 0x04),
                "brush at {slot:#x}"
            );
        }
    }
    let mut padding = [0u8; 6];
    assert!(scene.world.read_into(fresh + 0x2a, &mut padding));
    assert_eq!(padding, [0u8; 6]);
    assert!(scene.world.read_into(dirty + 0x2a, &mut padding));
    assert_eq!(padding, [0x11u8; 6]);
}

#[test]
fn brush_to_brush_copy_inside_one_style_keeps_the_resource_object() {
    // `style.Normal = style.Hovered`: the Lua `st.Normal = src.Hovered` shape.
    let (mut scene, layouts) = setup();
    let (brush, style) = button_style_types(&mut scene);
    scene.names = scene.world.names();
    let value = scene.world.alloc(0x90, 8);
    fill_brush(&mut scene.world, value, 0x1111, 1, 0.5);
    fill_brush(&mut scene.world, value + 0x30, 0x2222, 2, 0.9);
    let ops = MockOps::new(scene.world.names());
    let mut reflection = reflection(&scene, layouts);
    let brush_props = reflection.properties(ObjPtr::from_raw(brush));
    copy_struct_properties(
        &scene.world,
        &scene.world,
        &scene.world,
        &ops,
        &layouts,
        value + 0x30,
        value,
        &brush_props,
        &mut reflection,
        0,
    )
    .expect("brush copy");
    assert_eq!(read_brush(&scene.world, value).5, 0x2222);
    assert_eq!(
        read_brush(&scene.world, value),
        read_brush(&scene.world, value + 0x30)
    );
    let _ = style;
}

#[test]
fn an_unsupported_field_is_reported_by_name_but_does_not_stop_the_copy() {
    let (mut scene, layouts) = setup();
    let odd = make_struct(
        &mut scene,
        "OddBrush",
        0x20,
        &[
            ("Weird", "MapProperty", 0x50, 0x00, None),
            ("ResourceObject", "ObjectPtrProperty", 8, 0x08, None),
            ("DrawAs", "ByteProperty", 1, 0x10, None),
        ],
    );
    scene.names = scene.world.names();
    let source = scene.world.alloc(0x20, 8);
    let target = scene.world.alloc(0x20, 8);
    scene.world.u64(source + 0x08, 0xABCD);
    scene.world.u8(source + 0x10, 3);
    let ops = MockOps::new(scene.world.names());
    let mut reflection = reflection(&scene, layouts);
    let props = reflection.properties(ObjPtr::from_raw(odd));
    let error = copy_struct_properties(
        &scene.world,
        &scene.world,
        &scene.world,
        &ops,
        &layouts,
        source,
        target,
        &props,
        &mut reflection,
        0,
    )
    .expect_err("a map field cannot be copied");
    assert!(error.contains("Weird"), "{error}");
    assert_eq!(scene.world.read_u64(target + 0x08), 0xABCD);
    let mut draw_as = [0u8; 1];
    assert!(scene.world.read_into(target + 0x10, &mut draw_as));
    assert_eq!(draw_as[0], 3);
}

#[test]
fn property_writes_check_the_field_class() {
    let (scene, layouts) = setup();
    let ops = MockOps::new(scene.world.names());
    let instance = ObjPtr::from_raw(scene.instance);
    let mut reflection = reflection(&scene, layouts);

    let error = reflection
        .set_property(instance, "SomeInt", &Value::Float(1.0), &ops)
        .expect_err("Float into IntProperty must fail");
    assert!(error.contains("does not fit"), "{error}");
    assert_eq!(
        reflection
            .find_property(ObjPtr::from_raw(scene.actor_class), "SomeInt")
            .map(|property| property.kind),
        Some(PropertyKind::Int32)
    );
}

#[test]
fn finds_functions_through_the_super_chain_by_integer_fname() {
    let (mut scene, layouts) = setup();
    let function_address = scene
        .world
        .make_object("SuperFunc", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x2000,
        &[],
    );
    scene.world.u64(
        scene.object_class + scene.spec.ustruct.children as usize,
        function_address as u64,
    );
    scene.names = scene.world.names();

    let mut reflection = reflection(&scene, layouts);
    let found = reflection
        .find_function(ObjPtr::from_raw(scene.pawn_class), "SuperFunc")
        .expect("Pawn -> Actor -> Object chain must find Object's function");
    assert_eq!(found.address, function_address);
    assert_eq!(found.name, "SuperFunc");
}

fn fstring_bytes(data: usize, num: i32) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(16);
    bytes.extend_from_slice(&(data as u64).to_le_bytes());
    bytes.extend_from_slice(&num.to_le_bytes());
    bytes.extend_from_slice(&num.to_le_bytes());
    bytes
}

#[test]
fn decodes_an_fstring_return_value_from_the_param_buffer() {
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);

    let params = [ParamDef {
        name: "ReturnValue",
        class: "StrProperty",
        element_size: 0x10,
        offset: 0,
        flags: CPF_PARM | CPF_RETURN_PARM,
    }];
    let function_address = scene
        .world
        .make_object("StrReturn", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x3000,
        &params,
    );

    // `FString` returned by the engine: {TCHAR* Data, int32 Num, int32 Max}.
    let mut wide = Vec::new();
    for unit in "World".encode_utf16() {
        wide.extend_from_slice(&unit.to_le_bytes());
    }
    wide.extend_from_slice(&0u16.to_le_bytes());
    scene.world.write(ALLOC_BASE, &wide);

    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x10);
    ops.set_return(0, &fstring_bytes(ALLOC_BASE, 6));

    let values = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[],
    )
    .expect("FString return call must succeed");

    assert_eq!(values.return_value, Some(Value::Str("World".into())));
    assert_eq!(values.parms.len(), 0x10);
    assert!(
        ops.freed.borrow().contains(&ALLOC_BASE),
        "the engine-allocated return buffer must be released"
    );
}

#[test]
fn find_function_prefers_the_most_derived_class() {
    let (mut scene, layouts) = setup();
    let base = scene
        .world
        .make_object("OverrideMe", scene.function_class, scene.object_class);
    let derived = scene
        .world
        .make_object("OverrideMe", scene.function_class, scene.actor_class);
    for (address, code) in [(base, 0x4000usize), (derived, 0x4010)] {
        install_function(
            &mut scene.world,
            &scene.spec,
            &scene.classes,
            address,
            FUNC_NATIVE,
            code,
            &[],
        );
    }

    // Object declares the base version; Actor's chain gets the override first.
    scene.world.u64(
        scene.object_class + scene.spec.ustruct.children as usize,
        base as u64,
    );
    let actor_first = scene
        .world
        .read_u64(scene.actor_class + scene.spec.ustruct.children as usize);
    scene
        .world
        .u64(derived + scene.spec.ufield.next as usize, actor_first);
    scene.world.u64(
        scene.actor_class + scene.spec.ustruct.children as usize,
        derived as u64,
    );
    scene.names = scene.world.names();

    let mut reflection = reflection(&scene, layouts);
    let found = reflection
        .find_function(ObjPtr::from_raw(scene.actor_class), "OverrideMe")
        .expect("derived function");
    assert_eq!(found.address, derived);
    let base_found = reflection
        .find_function(ObjPtr::from_raw(scene.object_class), "OverrideMe")
        .expect("base function");
    assert_eq!(base_found.address, base);
}

#[test]
fn copies_the_full_24_byte_ftext_into_the_param_slot() {
    let (mut scene, layouts) = setup();
    let params = [ParamDef {
        name: "Text",
        class: "TextProperty",
        element_size: 0x18,
        offset: 0,
        flags: CPF_PARM,
    }];
    let function_address = scene
        .world
        .make_object("SetTextLike", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x5000,
        &params,
    );
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x18);

    call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[Value::Text("Pandemonium".into())],
    )
    .expect("FText parameter must pack");

    assert_eq!(ops.parms(), MOCK_TEXT.to_vec());
}

#[test]
fn ftext_return_is_moved_without_destroying_or_freeing_it() {
    let (mut scene, layouts) = setup();
    let params = [ParamDef {
        name: "ReturnValue",
        class: "TextProperty",
        element_size: 0x18,
        offset: 0,
        flags: CPF_PARM | CPF_RETURN_PARM,
    }];
    let function_address = scene
        .world
        .make_object("MakeTextLike", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x7000,
        &params,
    );
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x18);
    ops.set_return(0, &MOCK_TEXT);

    let values = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[],
    )
    .expect("FText return must decode");

    // The bytes are moved out byte-for-byte.  Rust never runs a destructor on
    // the engine's FText and never frees the returned reference.
    assert_eq!(
        values.return_value,
        Some(Value::TextRaw(MOCK_TEXT.to_vec()))
    );
    assert!(ops.freed.borrow().is_empty());
    assert_eq!(ops.text_releases.get(), 0);
}

#[test]
fn falls_back_to_property_link_and_known_flag_offset() {
    let (mut scene, layouts) = setup();
    let params = [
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
    ];
    let function_address = scene.world.make_object("LinkOnly", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x6000,
        &params,
    );
    // Simulate a failed `PropertyFlags` calibration and a function that only
    // publishes its parameters through `UStruct::PropertyLink`, linked via
    // `FProperty::PropertyLinkNext` rather than `FField::Next`.
    let mut layouts = layouts;
    layouts.fproperty.property_flags = 0;
    scene.world.u64(
        function_address + scene.spec.ustruct.child_properties as usize,
        0,
    );
    let first = scene
        .world
        .read_u64(function_address + scene.spec.ustruct.property_link as usize)
        as usize;
    assert_ne!(first, 0);
    scene.world.u64(first + scene.spec.ffield.next as usize, 0);

    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(8);
    call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[Value::Int32(11), Value::Int32(22)],
    )
    .expect("PropertyLink + known flags offset must find both parameters");

    let parms = ops.parms();
    assert_eq!(i32_at(&parms, 0), 11);
    assert_eq!(i32_at(&parms, 4), 22);
}

#[test]
fn return_value_offset_excludes_a_return_without_the_return_flag() {
    let (mut scene, layouts) = setup();
    // `CPF_Parm` only: no `CPF_ReturnParm`.  The header's `ReturnValueOffset`
    // is the only thing that identifies this slot as the return value.
    let params = [ParamDef {
        name: "ReturnValue",
        class: "IntProperty",
        element_size: 4,
        offset: 0,
        flags: CPF_PARM,
    }];
    let function_address = scene
        .world
        .make_object("OffsetReturn", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x7000,
        &params,
    );
    scene.world.u16(
        function_address + scene.spec.ufunction.return_value_offset as usize,
        0,
    );

    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(4);
    ops.set_return(0, &42i32.to_le_bytes());
    let values = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[],
    )
    .expect("offset-only return must not require an argument");

    assert_eq!(values.return_value, Some(Value::Int32(42)));
}

#[test]
fn fstring_inputs_are_gmalloc_allocated_and_leaked() {
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);
    let params = [ParamDef {
        name: "SomeStr",
        class: "StrProperty",
        element_size: 0x10,
        offset: 0,
        flags: CPF_PARM,
    }];
    let function_address = scene.world.make_object("StrArg", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x9000,
        &params,
    );

    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x10);
    call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[Value::Str("Hi".into())],
    )
    .expect("FString argument must pack");

    let parms = ops.parms();
    let data = u64_at(&parms, 0) as usize;
    assert!(
        (ALLOC_BASE..ALLOC_BASE + ALLOC_LEN).contains(&data),
        "the TCHAR buffer must come from the injected GMalloc"
    );
    assert!(
        ops.freed.borrow().is_empty(),
        "input FString buffers are leaked after ProcessEvent, not freed"
    );
}

#[test]
fn ftext_move_releases_the_engine_reference_only_once() {
    let (mut scene, layouts) = setup();
    let params = [ParamDef {
        name: "InText",
        class: "TextProperty",
        element_size: 0x18,
        offset: 0,
        flags: CPF_PARM,
    }];
    let function_address = scene
        .world
        .make_object("SetTextLike", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x9100,
        &params,
    );

    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x18);
    // One leaked reference from the source `Conv_StringToText` result.
    ops.text_refs.set(1);
    ops.release_text_on_event.set(true);

    call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[Value::Text("Pandemonium".into())],
    )
    .expect("FText parameter must pack");

    assert_eq!(ops.parms(), MOCK_TEXT.to_vec());
    assert_eq!(
        ops.text_releases.get(),
        1,
        "the moved-in FText is destroyed exactly once by the callee"
    );
    assert_eq!(ops.text_refs.get(), 0);
    assert!(
        ops.freed.borrow().is_empty(),
        "FText bytes are never released through GMalloc::Free"
    );
}

#[test]
fn raw_ftext_arguments_are_round_tripped_instead_of_copied() {
    let (mut scene, layouts) = setup();
    let params = [ParamDef {
        name: "InText",
        class: "TextProperty",
        element_size: 0x18,
        offset: 0,
        flags: CPF_PARM,
    }];
    let function_address = scene
        .world
        .make_object("SetTextLike", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function_address,
        FUNC_NATIVE,
        0x9100,
        &params,
    );

    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x18);
    call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        function_address,
        &[Value::TextRaw(vec![0x22; 0x18])],
    )
    .expect("raw FText must be converted, not rejected");

    assert_eq!(ops.text_to_string_calls.get(), 1);
    assert_eq!(ops.parms(), MOCK_TEXT.to_vec());
}

#[test]
fn archetype_and_cdo_objects_are_filtered() {
    assert!(flags_mark_template(RF_ARCHETYPE_OBJECT));
    assert!(flags_mark_template(RF_CLASS_DEFAULT_OBJECT));
    assert!(!flags_mark_template(0x4000_8000));
    // `0x200` is RF_NeedLoad, not RF_ArchetypeObject.
    assert!(!flags_mark_template(0x200));

    assert!(is_class_meta_class_name("Class"));
    assert!(is_class_meta_class_name("WidgetBlueprintGeneratedClass"));
    assert!(is_class_meta_class_name("BlueprintGeneratedClass"));
    assert!(!is_class_meta_class_name("TextBlock"));
    // A live widget instance of that generated class is not itself a class.
    assert!(!is_class_meta_class_name("WB_Common_SkipButton_C"));
}

fn install_return(scene: &mut Scene, class: &'static str, element_size: i32, code: usize) -> usize {
    let params = [ParamDef {
        name: "ReturnValue",
        class,
        element_size,
        offset: 0,
        flags: CPF_PARM | CPF_RETURN_PARM,
    }];
    let function = scene
        .world
        .make_object("ReturnKind", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function,
        FUNC_NATIVE,
        code,
        &params,
    );
    function
}

fn first_child(scene: &Scene, function: usize) -> usize {
    scene
        .world
        .read_u64(function + scene.spec.ustruct.child_properties as usize) as usize
}

/// `TextBridge::from_string` must go through the real call path
/// (`Conv_StringToText(FString) -> FText`) and receive the raw FText bytes.
#[test]
fn text_bridge_from_string_returns_the_raw_ftext_bytes() {
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);
    let params = [
        ParamDef {
            name: "InString",
            class: "StrProperty",
            element_size: 0x10,
            offset: 0,
            flags: CPF_PARM,
        },
        ParamDef {
            name: "ReturnValue",
            class: "TextProperty",
            element_size: 0x18,
            offset: 0x10,
            flags: CPF_PARM | CPF_RETURN_PARM,
        },
    ];
    let function = scene
        .world
        .make_object("Conv_StringToText", scene.function_class, 0);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function,
        FUNC_NATIVE,
        0xb000,
        &params,
    );
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x28);
    ops.set_return(0x10, &MOCK_TEXT);

    let bridge = pndm_ue::TextBridge::new(scene.instance, function, 0);
    let bytes = bridge
        .from_string(&layouts, &scene.world, &ops, "Pandemonium")
        .expect("from_string must yield the raw FText");
    assert_eq!(bytes, MOCK_TEXT.to_vec());
    assert!(ops.freed.borrow().is_empty(), "FText bytes are never freed");
    assert_eq!(ops.text_releases.get(), 0);
}

#[test]
fn text_return_is_opaque_and_never_decoded_as_fstring() {
    let (mut scene, layouts) = setup();
    let function = install_return(&mut scene, "TextProperty", 0x18, 0xa000);

    // Bytes that would look like "ference" if a text slot were misread as an
    // FString Data pointer.
    let mut text = Vec::new();
    text.extend_from_slice(b"ference\0");
    text.resize(0x18, 0);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x18);
    ops.set_return(0, &text);

    let values = call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
        .expect("FText return is copied verbatim");
    assert_eq!(values.return_value, Some(Value::TextRaw(text)));
    assert!(ops.freed.borrow().is_empty(), "FText bytes are never freed");
}

#[test]
fn invalid_fstring_returns_are_rejected_without_dereferencing_or_freeing() {
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);
    let function = install_return(&mut scene, "StrProperty", 0x10, 0xa100);

    // `Data` is the ASCII text bytes from the crash report, not a pointer.
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x10);
    ops.set_return(0, &fstring_bytes(0x0065_636e_6572_6566, 3));
    let error = call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
        .expect_err("unreadable FString Data must be an error");
    assert_eq!(error.stage, "return");
    assert!(
        ops.freed.borrow().is_empty(),
        "an invalid FString pointer is never handed to GMalloc::Free"
    );

    // Num larger than Max: rejected before the pointer is read.
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x10);
    ops.set_return(0, &fstring_bytes(ALLOC_BASE, 5));
    let mut bytes = fstring_bytes(ALLOC_BASE, 5);
    bytes[12..16].copy_from_slice(&2i32.to_le_bytes());
    ops.set_return(0, &bytes);
    assert!(call_function(&layouts, &scene.world, &ops, scene.instance, function, &[],).is_err());
    assert!(ops.freed.borrow().is_empty());

    // Max >= 1<<24 is implausible even when the pointer is readable.
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x10);
    let mut bytes = fstring_bytes(ALLOC_BASE, 3);
    bytes[12..16].copy_from_slice(&(1i32 << 24).to_le_bytes());
    ops.set_return(0, &bytes);
    assert!(call_function(&layouts, &scene.world, &ops, scene.instance, function, &[],).is_err());
    assert!(ops.freed.borrow().is_empty());
}

#[test]
fn mods_menu_scalar_and_object_returns_decode_by_property_class() {
    let (mut scene, layouts) = setup();

    let function = install_return(&mut scene, "IntProperty", 4, 0xa200);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(4);
    ops.set_return(0, &17i32.to_le_bytes());
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("Int32 return")
            .return_value,
        Some(Value::Int32(17))
    );

    let function = install_return(&mut scene, "FloatProperty", 4, 0xa210);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(4);
    ops.set_return(0, &1.5f32.to_le_bytes());
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("Float return")
            .return_value,
        Some(Value::Float(1.5))
    );

    let function = install_return(&mut scene, "DoubleProperty", 8, 0xa220);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(8);
    ops.set_return(0, &2.25f64.to_le_bytes());
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("Double return")
            .return_value,
        Some(Value::Double(2.25))
    );

    let function = install_return(&mut scene, "ByteProperty", 1, 0xa230);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(1);
    ops.set_return(0, &[3]);
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("Byte return")
            .return_value,
        Some(Value::Byte(3))
    );

    // Slate visibility (EnumProperty, one byte) is read by the mirror loop.
    let function = install_return(&mut scene, "EnumProperty", 1, 0xa240);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(1);
    ops.set_return(0, &[2]);
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("Enum return")
            .return_value,
        Some(Value::Enum(2))
    );

    let function = install_return(&mut scene, "BoolProperty", 1, 0xa250);
    let node = first_child(&scene, function);
    let fprop = scene.spec.fproperty;
    scene.world.u8(node + fprop.bool_field_size as usize, 1);
    scene.world.u8(node + fprop.bool_byte_offset as usize, 0);
    scene.world.u8(node + fprop.bool_byte_mask as usize, 0x01);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(1);
    ops.set_return(0, &[1]);
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("Bool return")
            .return_value,
        Some(Value::Bool(true))
    );

    // `GetChildAt`/`AddChildToCanvas` return ObjectProperty; `GetClass` returns
    // ClassProperty.  Both are pointer-width and never dereferenced here.
    for (class, code) in [("ObjectProperty", 0xa260), ("ClassProperty", 0xa270)] {
        let function = install_return(&mut scene, class, 8, code);
        let ops = MockOps::new(scene.world.names());
        ops.parms_size.set(8);
        ops.set_return(0, &(scene.instance as u64).to_le_bytes());
        assert_eq!(
            call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
                .expect("object/class return")
                .return_value,
            Some(Value::Object {
                address: scene.instance,
                class_name: None,
                name: None,
            })
        );
    }

    // `GetFName` returns NameProperty (an FName, not an FString).
    let function = install_return(&mut scene, "NameProperty", 8, 0xa280);
    let index = scene.world.intern("WidgetTree");
    let mut name = Vec::new();
    name.extend_from_slice(&index.to_le_bytes());
    name.extend_from_slice(&0u32.to_le_bytes());
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(8);
    ops.set_return(0, &name);
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("Name return")
            .return_value,
        Some(Value::Name("WidgetTree".into()))
    );
}

#[test]
fn struct_and_array_returns_decode_without_dereferencing_raw_bytes() {
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);

    // `GetDesiredSize`/`GetOffsets`/`GetAlignment` return 16-byte structs.
    let function = install_return(&mut scene, "StructProperty", 0x10, 0xb000);
    let payload = [0x66u8; 0x10];
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x10);
    ops.set_return(0, &payload);
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("struct return")
            .return_value,
        Some(Value::Raw(payload.to_vec()))
    );

    // ArrayProperty: the header is {Data, Num, Max} and the inner property
    // describes the element type.  Elements are decoded one by one.
    let function = install_return(&mut scene, "ArrayProperty", 0x10, 0xb100);
    let prop = first_child(&scene, function);
    let inner = make_property(
        &mut scene.world,
        &scene.spec,
        function,
        scene.classes["IntProperty"],
        "Inner",
        4,
        0,
    );
    scene.world.u64(
        prop + scene.spec.fproperty.array_inner as usize,
        inner as u64,
    );
    for (index, value) in [7i32, 8, 9].into_iter().enumerate() {
        scene.world.i32(ALLOC_BASE + index * 4, value);
    }
    let mut array = Vec::new();
    array.extend_from_slice(&(ALLOC_BASE as u64).to_le_bytes());
    array.extend_from_slice(&3u32.to_le_bytes());
    array.extend_from_slice(&3u32.to_le_bytes());
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x10);
    ops.set_return(0, &array);
    assert_eq!(
        call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
            .expect("array return")
            .return_value,
        Some(Value::Array {
            len: 3,
            elements: vec![Value::Int32(7), Value::Int32(8), Value::Int32(9)],
        })
    );

    // Map/Set are opaque in M3: return the raw slot, never walk it.
    let map_class = scene.world.make_ffield_class("MapProperty");
    scene.classes.insert("MapProperty", map_class);
    let set_class = scene.world.make_ffield_class("SetProperty");
    scene.classes.insert("SetProperty", set_class);
    for (class, code) in [("MapProperty", 0xb200), ("SetProperty", 0xb210)] {
        let function = install_return(&mut scene, class, 0x10, code);
        let ops = MockOps::new(scene.world.names());
        ops.parms_size.set(0x10);
        ops.set_return(0, &payload);
        assert_eq!(
            call_function(&layouts, &scene.world, &ops, scene.instance, function, &[])
                .expect("map/set return")
                .return_value,
            Some(Value::Raw(payload.to_vec()))
        );
    }
}

/// An engine wrapper whose `process_event` re-enters `call_function` before it
/// returns, simulating an engine call (for example `ImportFileAsTexture2D`)
/// that constructs an object and dispatches another `ProcessEvent` while the
/// outer call is still on the stack.
struct ReentrantOps<'a> {
    inner: &'a MockOps,
    layouts: Layouts,
    world: &'a common::World,
    nested: Cell<Option<(usize, usize)>>,
    nested_ok: Cell<bool>,
    nested_runs: Cell<u32>,
    detail: RefCell<String>,
    step: Cell<Option<CallStep>>,
    observed: RefCell<Vec<(String, Option<CallStep>)>>,
    panic_on_event: Cell<bool>,
}

impl EngineOps for ReentrantOps<'_> {
    fn enter_call(&self, detail: &str) -> CallDiagnostic {
        let old = self.detail.borrow();
        let mut snapshot = CallDiagnostic { len: old.len(), ..CallDiagnostic::default() };
        snapshot.detail[..snapshot.len].copy_from_slice(old.as_bytes());
        snapshot.step = self.step.get().map(|step| match step {
            CallStep::PackParams => 0,
            CallStep::ProcessEvent => 1,
            CallStep::ReadReturn => 2,
        });
        drop(old);
        self.call_detail(detail);
        snapshot
    }

    fn leave_call(&self, previous: CallDiagnostic) {
        *self.detail.borrow_mut() = std::str::from_utf8(&previous.detail[..previous.len]).unwrap().into();
        self.step.set(previous.step.map(|step| match step {
            0 => CallStep::PackParams,
            1 => CallStep::ProcessEvent,
            _ => CallStep::ReadReturn,
        }));
    }

    fn call_detail(&self, detail: &str) {
        *self.detail.borrow_mut() = detail.to_owned();
    }

    fn call_step(&self, step: CallStep) {
        self.step.set(Some(step));
    }

    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        self.inner.find_name(name)
    }

    fn fname_to_string(&self, comparison_index: u32, number: u32) -> Option<String> {
        self.inner.fname_to_string(comparison_index, number)
    }

    fn malloc(&self, size: usize) -> Option<usize> {
        self.inner.malloc(size)
    }

    fn free(&self, ptr: usize) {
        self.inner.free(ptr);
    }

    fn process_event(&self, object: usize, function: usize, parms: *mut u8) {
        self.observed.borrow_mut().push((self.detail.borrow().clone(), self.step.get()));
        assert!(!self.panic_on_event.get(), "simulated unwind");
        self.inner.process_event(object, function, parms);
        if let Some((nested_object, nested_function)) = self.nested.take() {
            let result = call_function(
                &self.layouts,
                self.world,
                self,
                nested_object,
                nested_function,
                &[],
            );
            self.nested_runs.set(self.nested_runs.get() + 1);
            self.nested_ok.set(result.is_ok());
            self.observed.borrow_mut().push((self.detail.borrow().clone(), self.step.get()));
        }
    }

    fn string_to_text(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        text: &str,
    ) -> Option<Vec<u8>> {
        self.inner.string_to_text(layouts, memory, text)
    }

    fn text_to_string(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        text: &[u8],
    ) -> Option<String> {
        self.inner.text_to_string(layouts, memory, text)
    }
}

#[test]
fn nested_process_event_from_inside_an_engine_call_is_safe() {
    let (mut scene, layouts) = setup();
    let make_function = |scene: &mut Scene, name: &str, code: usize| {
        let function = scene
            .world
            .make_object(name, scene.function_class, 0);
        install_function(
            &mut scene.world,
            &scene.spec,
            &scene.classes,
            function,
            FUNC_NATIVE,
            code,
            &[],
        );
        function
    };
    let outer = make_function(&mut scene, "OuterEvent", 0xc000);
    let nested = make_function(&mut scene, "NestedEvent", 0xc010);

    let inner = MockOps::new(scene.world.names());
    inner.parms_size.set(0);
    let ops = ReentrantOps {
        inner: &inner,
        layouts,
        world: &scene.world,
        nested: Cell::new(Some((scene.instance, nested))),
        nested_ok: Cell::new(false),
        nested_runs: Cell::new(0),
        detail: RefCell::new("prior detail".into()),
        step: Cell::new(Some(CallStep::ReadReturn)),
        observed: RefCell::new(Vec::new()),
        panic_on_event: Cell::new(false),
    };

    let result = call_function(
        &layouts,
        &scene.world,
        &ops,
        scene.instance,
        outer,
        &[],
    )
    .expect("outer ProcessEvent must survive the nested call");
    assert!(result.return_value.is_none());
    assert_eq!(ops.nested_runs.get(), 1, "the nested ProcessEvent must run once");
    assert!(
        ops.nested_ok.get(),
        "the nested ProcessEvent must complete successfully"
    );
    let observed = ops.observed.borrow();
    assert!(observed[0].0.contains("OuterEvent"));
    assert!(observed[1].0.contains("NestedEvent"));
    assert_eq!(observed[0], observed[2]);
    assert!(observed.iter().all(|(_, step)| *step == Some(CallStep::ProcessEvent)));
    drop(observed);
    assert_eq!(&*ops.detail.borrow(), "prior detail");
    assert_eq!(ops.step.get(), Some(CallStep::ReadReturn));

    // Both validation errors and packing errors restore the prior breadcrumb.
    assert!(call_function(&layouts, &scene.world, &ops, 0, outer, &[]).is_err());
    assert!(call_function(&layouts, &scene.world, &ops, scene.instance, outer, &[Value::Int32(1)]).is_err());
    assert_eq!(&*ops.detail.borrow(), "prior detail");
    assert_eq!(ops.step.get(), Some(CallStep::ReadReturn));

    *ops.detail.borrow_mut() = String::new();
    ops.step.set(None);
    call_function(&layouts, &scene.world, &ops, scene.instance, outer, &[]).unwrap();
    assert!(ops.detail.borrow().is_empty());
    assert_eq!(ops.step.get(), None);

    *ops.detail.borrow_mut() = "prior detail".into();
    ops.step.set(Some(CallStep::ReadReturn));
    ops.panic_on_event.set(true);
    let unwind = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _ = call_function(&layouts, &scene.world, &ops, scene.instance, outer, &[]);
    }));
    assert!(unwind.is_err());
    assert_eq!(&*ops.detail.borrow(), "prior detail");
    assert_eq!(ops.step.get(), Some(CallStep::ReadReturn));
}

#[test]
fn engine_writes_up_to_the_reserved_extent_are_not_reported() {
    let (scene, layouts) = setup();
    let func = function(&scene, layouts, "FuncC");
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(func.parms_size as usize);
    // Write the last 8 bytes of the rounded-up parameter area.
    let rounded = (func.parms_size as usize).div_ceil(16) * 16;
    ops.stray_write.set(Some(rounded - 8));
    call_function(&layouts, &scene.world, &ops, scene.instance, func.address,
        &[Value::Int32(2), Value::Int32(3)]).expect("call must succeed");
    assert!(ops.errors.borrow().is_empty(), "{:?}", ops.errors.borrow());
}

#[test]
fn a_smashed_canary_behind_the_parameter_block_is_reported() {
    let (scene, layouts) = setup();
    let func = function(&scene, layouts, "FuncC");
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(func.parms_size as usize);
    let rounded = (func.parms_size as usize).div_ceil(16) * 16;
    // 8 bytes into the guard; the fixture's PropertiesSize is not larger than
    // ParmsSize, so the reserved extent ends at `rounded`.
    ops.stray_write.set(Some(rounded + 8));
    call_function(&layouts, &scene.world, &ops, scene.instance, func.address,
        &[Value::Int32(2), Value::Int32(3)]).expect("call must succeed");
    let errors = ops.errors.borrow();
    assert_eq!(errors.len(), 1, "{errors:?}");
    assert!(errors[0].starts_with("ERROR:") && errors[0].contains("canary"), "{errors:?}");
}

#[test]
fn the_same_text_used_twice_is_converted_fresh_each_time_and_never_released() {
    let (mut scene, layouts) = setup();
    let params = [ParamDef {
        name: "InText",
        class: "TextProperty",
        element_size: 0x18,
        offset: 0,
        flags: CPF_PARM,
    }];
    let function_address = scene.world.make_object("SetTextTwice", scene.function_class, 0);
    install_function(&mut scene.world, &scene.spec, &scene.classes, function_address,
        FUNC_NATIVE, 0x5100, &params);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x18);
    let text = Value::Text("Mods".into());
    for _ in 0..2 {
        call_function(&layouts, &scene.world, &ops, scene.instance, function_address,
            std::slice::from_ref(&text)).expect("FText parameter must pack");
        assert_eq!(ops.parms(), MOCK_TEXT.to_vec());
    }
    // One engine FText per use, no free/release performed by Rust.
    assert_eq!(ops.string_to_text_calls.get(), 2);
    assert!(ops.freed.borrow().is_empty());
    assert_eq!(ops.text_releases.get(), 0);
}

#[test]
fn a_raw_ftext_argument_is_rendered_and_rebuilt_not_copied() {
    let (mut scene, layouts) = setup();
    let params = [ParamDef {
        name: "InText",
        class: "TextProperty",
        element_size: 0x18,
        offset: 0,
        flags: CPF_PARM,
    }];
    let function_address = scene.world.make_object("SetTextRaw", scene.function_class, 0);
    install_function(&mut scene.world, &scene.spec, &scene.classes, function_address,
        FUNC_NATIVE, 0x5200, &params);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x18);
    call_function(&layouts, &scene.world, &ops, scene.instance, function_address,
        &[Value::TextRaw(vec![0x77; 24])]).expect("raw FText must round-trip");
    assert_eq!(ops.text_to_string_calls.get(), 1);
    assert_eq!(ops.string_to_text_calls.get(), 1);
    assert_eq!(ops.parms(), MOCK_TEXT.to_vec(), "the raw bytes must not reach the slot");
}

#[test]
fn return_slot_is_zero_before_the_native_assigns_it_even_after_a_string_call() {
    let (mut scene, layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);
    let params = [
        ParamDef { name: "InString", class: "StrProperty", element_size: 0x10, offset: 0, flags: CPF_PARM },
        ParamDef { name: "ReturnValue", class: "TextProperty", element_size: 0x10, offset: 0x10,
            flags: CPF_PARM | CPF_RETURN_PARM },
    ];
    let function_address = scene.world.make_object("ConvLike", scene.function_class, 0);
    install_function(&mut scene.world, &scene.spec, &scene.classes, function_address,
        FUNC_NATIVE, 0x5300, &params);
    let ops = MockOps::new(scene.world.names());
    ops.parms_size.set(0x20);
    ops.assign_return_at.set(Some(0x10));
    for text in ["Mods", "a much longer string that fills the earlier buffer"] {
        call_function(&layouts, &scene.world, &ops, scene.instance, function_address,
            &[Value::Str(text.into())]).expect("call must succeed");
    }
    assert_eq!(ops.stale_releases.get(), 0, "operator= released stale bytes");
    assert!(ops.errors.borrow().is_empty(), "{:?}", ops.errors.borrow());
}

#[test]
fn alloc_zeroed_clears_recycled_engine_memory() {
    let (mut scene, _layouts) = setup();
    scene.world.map(ALLOC_BASE, ALLOC_LEN);
    let ops = MockOps::new(scene.world.names());
    // Simulate GMalloc recycling a block that still holds old string data.
    assert!(scene.world.write_into(ALLOC_BASE, &[0xEE; 0x40]));
    let address = pndm_ue::alloc_zeroed(&ops, &scene.world, 0x40).expect("allocation");
    assert_eq!(address, ALLOC_BASE);
    let mut bytes = [0xFFu8; 0x40];
    assert!(scene.world.read_into(address, &mut bytes));
    assert_eq!(bytes, [0u8; 0x40], "fresh engine memory must not leak stale Data/Max");
}

#[test]
fn a_known_function_name_is_not_looked_up_as_a_property() {
    let (mut scene, layouts) = setup();
    let function = scene
        .world
        .make_object("SetVisibility", scene.function_class, scene.object_class);
    install_function(
        &mut scene.world,
        &scene.spec,
        &scene.classes,
        function,
        FUNC_NATIVE,
        0x4000,
        &[],
    );
    let first = scene
        .world
        .read_u64(scene.actor_class + scene.spec.ustruct.children as usize);
    scene
        .world
        .u64(function + scene.spec.ufield.next as usize, first);
    scene.world.u64(
        scene.actor_class + scene.spec.ustruct.children as usize,
        function as u64,
    );
    scene.names = scene.world.names();

    let mut reflection = reflection(&scene, layouts);
    let class = ObjPtr::from_raw(scene.actor_class);
    let existing: Vec<String> = reflection
        .properties(class)
        .into_iter()
        .map(|property| property.name)
        .collect();

    // Before the function is known, a miss walks and still returns None.
    assert!(reflection.find_property(class, "SetVisibility").is_none());
    assert!(reflection.find_function(class, "SetVisibility").is_some());
    // Afterwards the miss is answered from the function cache.
    assert!(reflection.find_property(class, "SetVisibility").is_none());
    // Real properties are unaffected.
    for name in existing {
        assert!(reflection.find_property(class, &name).is_some(), "{name}");
    }
}

#[test]
fn repeated_property_lookups_agree_with_the_first_walk() {
    let (scene, layouts) = setup();
    let mut reflection = reflection(&scene, layouts);
    let class = ObjPtr::from_raw(scene.actor_class);
    let all = reflection.properties(class);
    assert!(!all.is_empty());
    // A miss builds the per-class index; every name must still resolve to the
    // same (most derived) property afterwards, and unknown names stay misses.
    assert!(reflection.find_property(class, "NoSuchField").is_none());
    for property in &all {
        let found = reflection.find_property(class, &property.name).expect("indexed");
        let first = all.iter().find(|p| p.name == property.name).unwrap();
        assert_eq!(found.address, first.address, "{}", property.name);
    }
    assert!(reflection.find_property(class, "NoSuchField").is_none());
}
