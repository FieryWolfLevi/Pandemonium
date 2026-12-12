//! End-to-end property reading on a calibrated synthetic scene.

mod common;

use common::{scene, Spec, TableNames, BASE};
use pndm_scan::layout::GUObjectArrayLayout;
use pndm_ue::{calibrate_layouts, ObjPtr, ObjectArray, PropertyKind, Reflection, Value};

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

fn setup() -> (common::Scene, pndm_ue::Layouts) {
    let scene = scene(Spec::ue5());
    let expected = scene.expected_names();
    let layouts =
        calibrate_layouts(&scene.world, &scene.targets(), &expected).expect("scene must calibrate");
    (scene, layouts)
}

fn reflection<'a>(
    scene: &'a common::Scene,
    layouts: pndm_ue::Layouts,
) -> Reflection<'a, common::World, TableNames> {
    let array = ObjectArray::new(&scene.world, BASE, LAYOUT);
    Reflection::new(array, TableNames(scene.names.clone())).with_layouts(layouts)
}

#[test]
fn lists_own_properties_in_chain_order() {
    let (scene, layouts) = setup();
    let mut reflection = reflection(&scene, layouts);
    let properties = reflection.own_properties(ObjPtr::from_raw(scene.actor_class));

    let names: Vec<&str> = properties.iter().map(|p| p.name.as_str()).collect();
    assert_eq!(names, scene.properties());
    for property in &properties {
        assert!(property.offset >= 0x28, "{property:?}");
    }
    assert_eq!(properties[0].kind, PropertyKind::Struct);
    assert_eq!(properties[1].kind, PropertyKind::Bool);
}

#[test]
fn properties_walk_the_super_chain() {
    let (scene, layouts) = setup();
    let mut reflection = reflection(&scene, layouts);
    let pawn = ObjPtr::from_raw(scene.pawn_class);
    let properties = reflection.properties(pawn);
    assert_eq!(properties.len(), 21, "2 Pawn + 19 Actor properties");
    assert_eq!(properties[0].name, "PawnSpeed");
    assert_eq!(properties[1].name, "bPawnFlag");
    assert_eq!(properties[2].name, "PrimaryActorTick");
    assert!(reflection.find_property(pawn, "bHidden").is_some());
}

#[test]
fn reads_every_supported_value_kind() {
    let (scene, layouts) = setup();
    let mut reflection = reflection(&scene, layouts);
    let class = ObjPtr::from_raw(scene.actor_class);
    let instance = ObjPtr::from_raw(scene.instance);

    let read = |reflection: &mut Reflection<'_, common::World, TableNames>, name: &str| {
        let property = reflection
            .find_property(class, name)
            .unwrap_or_else(|| panic!("missing property {name}"));
        reflection.read_value(instance, &property)
    };

    assert_eq!(read(&mut reflection, "bHidden"), Value::Bool(true));
    assert_eq!(read(&mut reflection, "bReplicates"), Value::Bool(false));
    assert_eq!(
        read(&mut reflection, "CustomTimeDilation"),
        Value::Float(1.5)
    );
    assert_eq!(read(&mut reflection, "SomeInt"), Value::Int32(-42));
    assert_eq!(read(&mut reflection, "SomeDouble"), Value::Double(2.25));
    assert_eq!(
        read(&mut reflection, "SomeName"),
        Value::Name("HelloName".into())
    );
    assert_eq!(read(&mut reflection, "SomeStr"), Value::Str("Hi".into()));
    assert_eq!(read(&mut reflection, "SomeByte"), Value::Byte(0xab));
    assert_eq!(
        read(&mut reflection, "SomeInt64"),
        Value::Int64(-123_456_789_012)
    );
    assert_eq!(read(&mut reflection, "SomeFloat2"), Value::Float(3.5));
    assert_eq!(read(&mut reflection, "SomeInt8"), Value::Int8(-5));
    assert_eq!(read(&mut reflection, "SomeInt16"), Value::Int16(-300));
    assert_eq!(read(&mut reflection, "SomeUInt16"), Value::UInt16(60_000));
    assert_eq!(
        read(&mut reflection, "SomeUInt32"),
        Value::UInt32(4_000_000_000)
    );
    assert_eq!(
        read(&mut reflection, "SomeUInt64"),
        Value::UInt64(0xdead_beef_1234_5678)
    );

    match read(&mut reflection, "OwnerRef") {
        Value::Object {
            address,
            class_name,
            name,
        } => {
            assert_eq!(address, scene.object_class);
            assert_eq!(class_name.as_deref(), Some("Class"));
            assert_eq!(name.as_deref(), Some("Object"));
        }
        other => panic!("OwnerRef was {other:?}"),
    }

    match read(&mut reflection, "PrimaryActorTick") {
        Value::Struct(fields) => {
            assert_eq!(fields.get("Value"), Some(&Value::Int32(7)));
        }
        other => panic!("PrimaryActorTick was {other:?}"),
    }

    match read(&mut reflection, "Tags") {
        Value::Array { len, elements } => {
            assert_eq!(len, 3);
            assert_eq!(
                elements,
                vec![Value::Int32(11), Value::Int32(22), Value::Int32(33)]
            );
        }
        other => panic!("Tags was {other:?}"),
    }

    match read(&mut reflection, "SomeText") {
        Value::Unsupported { kind } => assert_eq!(kind, "TextProperty"),
        other => panic!("SomeText was {other:?}"),
    }
}

#[test]
fn reads_ufunction_metadata_and_finds_classes() {
    let (scene, layouts) = setup();
    let mut reflection = reflection(&scene, layouts);
    let actor_class = ObjPtr::from_raw(scene.actor_class);
    let functions = reflection.own_functions(actor_class);
    assert_eq!(functions.len(), 12);
    assert!(functions.iter().all(|function| function.flags & 0x400 != 0));

    let first = &functions[0];
    assert_eq!(first.name, "FuncA");
    assert_eq!(first.num_parms, 2);
    assert_eq!(first.parms_size, 5);
    assert_eq!(first.return_value_offset, 4);

    let destroy = functions
        .iter()
        .find(|function| function.name == "K2_DestroyActor")
        .expect("K2_DestroyActor");
    assert_eq!(destroy.num_parms, 0);
    assert_eq!(destroy.parms_size, 0);
    assert_eq!(destroy.return_value_offset, 0xffff);

    let location = functions
        .iter()
        .find(|function| function.name == "K2_GetActorLocation")
        .expect("K2_GetActorLocation");
    assert_eq!(location.num_parms, 1);
    assert_eq!(location.parms_size, 24);
    assert_eq!(location.return_value_offset, 0);
}

#[test]
fn guards_a_cyclic_child_properties_chain() {
    let (scene, mut layouts) = setup();
    // Point the second Actor property back at the first: no infinite loop.
    let first = scene
        .world
        .read_u64(scene.actor_class + scene.spec.ustruct.child_properties as usize)
        as usize;
    let second = scene
        .world
        .read_u64(first + scene.spec.ffield.next as usize) as usize;
    let mut world = scene.world;
    world.u64(second + scene.spec.ffield.next as usize, first as u64);
    let array = ObjectArray::new(&world, BASE, LAYOUT);
    let mut reflection =
        Reflection::new(array, TableNames(scene.names.clone())).with_layouts(layouts);
    let properties = reflection.own_properties(ObjPtr::from_raw(scene.actor_class));
    assert_eq!(
        properties.len(),
        2,
        "cycle must stop after the two real nodes"
    );
    // Silence the unused-mut lint for the copied layouts value.
    layouts = scene.layouts;
    assert_eq!(
        layouts.ustruct.child_properties,
        scene.spec.ustruct.child_properties
    );
}
