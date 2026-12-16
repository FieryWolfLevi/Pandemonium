//! Soft-object properties and `UEnum` entries on a synthetic UE5 world.

mod common;

use std::cell::RefCell;
use std::collections::HashMap;

use common::{link, make_property, Spec, TableNames, World, BASE};
use pndm_scan::layout::{GUObjectArrayLayout, Memory};
use pndm_ue::call::EngineOps;
use pndm_ue::call::{read_param_from_slice, write_param_into_slice, ParamLayout, CPF_PARM};
use pndm_ue::layout::Layouts;
use pndm_ue::{
    write_property_value_with_layout, ObjPtr, ObjectArray, PropertyKind, Reflection, Value,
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

struct MockOps {
    names: RefCell<HashMap<String, (u32, u32)>>,
}

impl MockOps {
    fn new(names: HashMap<u32, String>) -> Self {
        Self {
            names: RefCell::new(
                names
                    .into_iter()
                    .map(|(index, name)| (name, (index, 0)))
                    .collect(),
            ),
        }
    }
}

impl EngineOps for MockOps {
    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        self.names.borrow().get(name).copied()
    }

    fn fname_to_string(&self, comparison_index: u32, _number: u32) -> Option<String> {
        self.names
            .borrow()
            .iter()
            .find(|(_, (index, _))| *index == comparison_index)
            .map(|(name, _)| name.clone())
    }

    fn malloc(&self, _size: usize) -> Option<usize> {
        None
    }

    fn free(&self, _ptr: usize) {}

    fn process_event(&self, _object: usize, _function: usize, _parms: *mut u8) {}

    fn string_to_text(
        &self,
        _layouts: &Layouts,
        _memory: &dyn Memory,
        _text: &str,
    ) -> Option<Vec<u8>> {
        None
    }

    fn text_to_string(
        &self,
        _layouts: &Layouts,
        _memory: &dyn Memory,
        _text: &[u8],
    ) -> Option<String> {
        None
    }
}

/// Intern `path`'s two `FName`s and write the 40-byte payload at `base`.
fn write_soft(world: &mut World, base: usize, path: &str) {
    let (package, asset, sub_path) = pndm_ue::parse_soft_object_path(path).unwrap();
    let (package_index, package_number) = {
        let index = world.intern(&package);
        (index, 0)
    };
    let (asset_index, asset_number) = {
        let index = world.intern(&asset);
        (index, 0)
    };
    world.u32(base + 8, package_index);
    world.u32(base + 12, package_number);
    world.u32(base + 16, asset_index);
    world.u32(base + 20, asset_number);
    if !sub_path.is_empty() {
        let wide: Vec<u16> = sub_path.encode_utf16().collect();
        let data = world.alloc((wide.len() + 1) * 2, 2);
        for (index, unit) in wide.iter().enumerate() {
            world.u16(data + index * 2, *unit);
        }
        world.u16(data + wide.len() * 2, 0);
        world.u64(base + 24, data as u64);
        world.u32(base + 32, (wide.len() + 1) as u32);
        world.u32(base + 36, (wide.len() + 1) as u32);
    }
}

/// Publish `objects` as the `GUObjectArray` contents at [`BASE`].
fn install_object_array(world: &mut World, objects: &[usize]) {
    let objects_array = BASE + 0x100;
    let chunk = BASE + 0x200;
    world.u64(BASE, objects_array as u64);
    world.u32(BASE + 0x08, objects.len() as u32);
    world.u32(BASE + 0x0c, objects.len() as u32);
    world.u32(BASE + 0x10, 1);
    world.u32(BASE + 0x14, 1);
    world.u64(objects_array, chunk as u64);
    for (index, object) in objects.iter().enumerate() {
        world.u64(chunk + index * 0x18 + 0x08, *object as u64);
    }
}

struct Fixture {
    world: World,
    layouts: Layouts,
    holder: usize,
    instance: usize,
    enum_object: usize,
}

fn fixture() -> Fixture {
    let spec = Spec::ue5();
    let mut world = World::new();
    let class_class = world.make_object("Class", 0, 0);
    let holder = world.make_object("SoftHolder", class_class, 0);
    let instance = world.make_object("SoftInstance", holder, 0);
    let enum_class = world.make_object("Enum", class_class, 0);
    let package = world.make_object("TestPackage", class_class, 0);
    let enum_object = world.make_object("EBCS_Test", enum_class, package);

    let soft_class = world.make_ffield_class("SoftObjectProperty");
    let array_class = world.make_ffield_class("ArrayProperty");
    let soft = make_property(&mut world, &spec, holder, soft_class, "Icon", 40, 0x28);
    let inner = make_property(&mut world, &spec, holder, soft_class, "Inner", 40, 0);
    let array = make_property(&mut world, &spec, holder, array_class, "Icons", 0x10, 0x68);
    world.u64(array + spec.fproperty.array_inner as usize, inner as u64);
    link(&mut world, &spec, soft, array);
    world.u64(holder + spec.ustruct.child_properties as usize, soft as u64);
    world.u64(holder + spec.ustruct.property_link as usize, soft as u64);
    world.i32(holder + spec.ustruct.properties_size as usize, 0x100);

    write_soft(&mut world, instance + 0x28, "/Game/Test/Icon.Icon:Sub");
    let data = world.alloc(80, 8);
    write_soft(&mut world, data, "/Game/Test/One.One");
    write_soft(&mut world, data + 40, "/Game/Test/Two.Two");
    world.u64(instance + 0x68, data as u64);
    world.u32(instance + 0x68 + 8, 2);
    world.u32(instance + 0x68 + 12, 2);

    // UEnum::Names at the UE5 offset (UField base + 0x30).
    let names = world.alloc(4 * 16, 8);
    for (index, (name, value)) in [
        ("None", 0i64),
        ("BookPile", 1),
        ("WallMirror", 3),
        ("_MAX", 4),
    ]
    .iter()
    .enumerate()
    {
        world.fname(names + index * 16, name);
        world.i64(names + index * 16 + 8, *value);
    }
    world.u64(enum_object + 0x30, names as u64);
    world.u32(enum_object + 0x38, 4);
    world.u32(enum_object + 0x3c, 4);

    // Names the write tests intern through `EngineOps::find_name`.
    for name in [
        "/Game/Test/Other",
        "Other",
        "/Game/Test/Param",
        "Param",
        "/Game/Test/Replaced",
        "Replaced",
    ] {
        world.intern(name);
    }

    install_object_array(
        &mut world,
        &[
            class_class,
            holder,
            instance,
            enum_class,
            package,
            enum_object,
        ],
    );

    Fixture {
        world,
        layouts: spec.layouts(),
        holder,
        instance,
        enum_object,
    }
}

fn reflection<'a>(fixture: &'a Fixture) -> Reflection<'a, World, TableNames> {
    let array = ObjectArray::new(&fixture.world, BASE, LAYOUT);
    Reflection::new(array, TableNames(fixture.world.names())).with_layouts(fixture.layouts)
}

#[test]
fn reads_soft_property_path_and_sub_path() {
    let fixture = fixture();
    let mut reflection = reflection(&fixture);
    let class = ObjPtr::from_raw(fixture.holder);
    let property = reflection.find_property(class, "Icon").expect("Icon");
    assert_eq!(property.kind, PropertyKind::SoftObject);
    assert_eq!(
        reflection.read_value(ObjPtr::from_raw(fixture.instance), &property),
        Value::SoftObject("/Game/Test/Icon.Icon:Sub".to_string())
    );
}

#[test]
fn writes_soft_property_as_path_and_clears_the_weak_pointer() {
    let fixture = fixture();
    let mut reflection = reflection(&fixture);
    let ops = MockOps::new(fixture.world.names());
    let object = ObjPtr::from_raw(fixture.instance);
    let property = reflection
        .find_property(ObjPtr::from_raw(fixture.holder), "Icon")
        .expect("Icon");
    // The fixture starts with a sub-path; writing a fresh path must clear the
    // weak pointer and the sub-path string.
    reflection
        .set_property(
            object,
            "Icon",
            &Value::SoftObject("/Game/Test/Other.Other".to_string()),
            &ops,
        )
        .unwrap();
    assert_eq!(
        reflection.read_value(object, &property),
        Value::SoftObject("/Game/Test/Other.Other".to_string())
    );
    let base = fixture.instance + property.offset as usize;
    assert_eq!(fixture.world.read_u64(base), 0, "weak pointer is cleared");
    assert_eq!(fixture.world.read_u64(base + 24), 0, "sub-path is cleared");

    // An empty path clears the reference (the Lua `nil` assignment).
    reflection
        .set_property(object, "Icon", &Value::SoftObject(String::new()), &ops)
        .unwrap();
    assert_eq!(
        reflection.read_value(object, &property),
        Value::SoftObject(String::new())
    );
    assert_eq!(
        fixture.world.read_u64(base + 8),
        0,
        "package name is cleared"
    );
}

#[test]
fn soft_array_elements_read_and_write_paths() {
    let fixture = fixture();
    let mut reflection = reflection(&fixture);
    let class = ObjPtr::from_raw(fixture.holder);
    let array_property = reflection.find_property(class, "Icons").expect("Icons");
    match reflection.read_value(ObjPtr::from_raw(fixture.instance), &array_property) {
        Value::Array { len, elements } => {
            assert_eq!(len, 2);
            assert_eq!(
                elements,
                vec![
                    Value::SoftObject("/Game/Test/One.One".to_string()),
                    Value::SoftObject("/Game/Test/Two.Two".to_string())
                ]
            );
        }
        other => panic!("Icons was {other:?}"),
    }

    // Write the second element through the same generic property writer the
    // Lua `TArray` layer uses.
    let ops = MockOps::new(fixture.world.names());
    let array_address = fixture.instance + array_property.offset as usize;
    let data = fixture.world.read_u64(array_address) as usize;
    let inner_address = fixture
        .world
        .read_u64(array_property.address + fixture.layouts.fproperty.array_inner as usize)
        as usize;
    let inner = reflection
        .property_at(inner_address)
        .expect("inner property");
    write_property_value_with_layout(
        &fixture.world,
        &ops,
        &fixture.layouts,
        data + 40,
        &inner,
        &Value::SoftObject("/Game/Test/Replaced.Replaced".to_string()),
    )
    .unwrap();
    match reflection.read_value(ObjPtr::from_raw(fixture.instance), &array_property) {
        Value::Array { elements, .. } => assert_eq!(
            elements[1],
            Value::SoftObject("/Game/Test/Replaced.Replaced".to_string())
        ),
        other => panic!("Icons was {other:?}"),
    }
}

#[test]
fn soft_parameters_read_and_write_paths() {
    let fixture = fixture();
    let ops = MockOps::new(fixture.world.names());
    let param = ParamLayout {
        name: Some("Asset".to_string()),
        offset: 0,
        element_size: 40,
        array_dim: 1,
        flags: CPF_PARM,
        kind: PropertyKind::SoftObject,
        bool_mask: None,
        struct_type: 0,
        inner: 0,
    };
    let mut block = [0u8; 40];
    write_param_into_slice(
        &fixture.layouts,
        &fixture.world,
        &ops,
        &param,
        &mut block,
        &Value::Str("/Game/Test/Param.Param".to_string()),
    )
    .unwrap();
    assert_eq!(
        read_param_from_slice(&fixture.layouts, &fixture.world, &ops, &param, &block),
        Some(Value::SoftObject("/Game/Test/Param.Param".to_string()))
    );
    // A soft value and the weak-pointer cache from the previous value are
    // replaced as a whole.
    write_param_into_slice(
        &fixture.layouts,
        &fixture.world,
        &ops,
        &param,
        &mut block,
        &Value::SoftObject("/Game/Test/Other.Other".to_string()),
    )
    .unwrap();
    assert_eq!(
        read_param_from_slice(&fixture.layouts, &fixture.world, &ops, &param, &block),
        Some(Value::SoftObject("/Game/Test/Other.Other".to_string()))
    );
}

#[test]
fn finds_and_reads_enum_entries() {
    let fixture = fixture();
    let mut reflection = reflection(&fixture);
    let enum_object = reflection.find_enum("EBCS_Test").expect("short name");
    assert_eq!(enum_object.raw(), fixture.enum_object);
    let entries = reflection.enum_entries(enum_object);
    let pairs: Vec<(&str, i64)> = entries
        .iter()
        .map(|entry| (entry.name.as_str(), entry.value))
        .collect();
    assert_eq!(
        pairs,
        vec![("None", 0), ("BookPile", 1), ("WallMirror", 3), ("_MAX", 4)]
    );

    // The reflection layer also accepts a full path.
    assert_eq!(
        reflection
            .find_enum("TestPackage.EBCS_Test")
            .map(|object| object.raw()),
        Some(fixture.enum_object)
    );
    assert!(reflection.find_enum("EBCS_Missing").is_none());
    assert!(reflection
        .enum_entries(ObjPtr::from_raw(fixture.instance))
        .is_empty());
}

#[test]
fn enum_reader_rejects_implausible_name_indices_before_decoding() {
    let mut fixture = fixture();
    // Replace the real `Names` header with an array whose only entry points at
    // an index outside the name table.  The old reader decoded it, which in a
    // live process hands garbage to `FName::ToString`; the guarded reader must
    // reject the candidate and report "no entries".
    let bad = fixture.world.alloc(16, 8);
    fixture.world.u32(bad, 0x7fff_ff00);
    fixture.world.u32(bad + 4, 0);
    fixture.world.i64(bad + 8, 7);
    fixture.world.u64(fixture.enum_object + 0x30, bad as u64);
    fixture.world.u32(fixture.enum_object + 0x38, 1);
    fixture.world.u32(fixture.enum_object + 0x3c, 1);

    let mut reflection = reflection(&fixture);
    let enum_object = reflection.find_enum("EBCS_Test").expect("short name");
    assert!(reflection.enum_entries(enum_object).is_empty());
}
