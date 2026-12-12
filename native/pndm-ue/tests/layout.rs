//! Calibration tests on synthetic UE5 process memory.

mod common;

use std::collections::HashMap;
use std::time::Duration;

use common::{scene, Spec};
use pndm_ue::{
    calibrate_layouts, calibrate_layouts_with, CalibrationError, CalibrationProgress, FFieldLayout,
    FNameValue,
};

#[derive(Default)]
struct NoteLog {
    notes: Vec<String>,
    names: HashMap<u32, String>,
}

impl CalibrationProgress for NoteLog {
    fn stage_started(&mut self, _stage: &str) {}

    fn stage_finished(
        &mut self,
        _stage: &str,
        _outcome: Result<(), &CalibrationError>,
        _elapsed: Duration,
    ) {
    }

    fn note(&mut self, stage: &str, message: &str) {
        self.notes.push(format!("{stage}: {message}"));
    }

    fn resolve_name(&mut self, name: FNameValue) -> Option<String> {
        self.names.get(&name.comparison_index).cloned()
    }
}

fn calibrate(spec: Spec) -> (common::Scene, pndm_ue::Layouts) {
    let scene = scene(spec);
    let expected = scene.expected_names();
    let layouts = calibrate_layouts(&scene.world, &scene.targets(), &expected)
        .expect("synthetic scene must calibrate");
    (scene, layouts)
}

fn assert_spec(scene: &common::Scene, layouts: &pndm_ue::Layouts) {
    let spec = scene.spec;
    assert_eq!(layouts.ufield, spec.ufield);
    assert_eq!(layouts.ustruct, spec.ustruct);
    assert_eq!(layouts.ffield, spec.ffield);
    assert_eq!(layouts.ffield_class, spec.ffield_class);
    assert_eq!(layouts.fproperty.array_dim, spec.fproperty.array_dim);
    assert_eq!(layouts.fproperty.element_size, spec.fproperty.element_size);
    assert_eq!(
        layouts.fproperty.offset_internal,
        spec.fproperty.offset_internal
    );
    assert_eq!(layouts.fproperty.link_next, spec.fproperty.link_next);
    assert_eq!(
        layouts.fproperty.property_flags,
        spec.fproperty.property_flags
    );
    assert_eq!(
        layouts.fproperty.bool_field_size,
        spec.fproperty.bool_field_size
    );
    assert_eq!(
        layouts.fproperty.bool_byte_offset,
        spec.fproperty.bool_byte_offset
    );
    assert_eq!(
        layouts.fproperty.bool_byte_mask,
        spec.fproperty.bool_byte_mask
    );
    assert_eq!(
        layouts.fproperty.bool_field_mask,
        spec.fproperty.bool_field_mask
    );
    assert_eq!(
        layouts.fproperty.struct_property_struct,
        spec.fproperty.struct_property_struct
    );
    assert_eq!(layouts.fproperty.array_inner, spec.fproperty.array_inner);
    assert_eq!(layouts.ufunction, spec.ufunction);
    assert_eq!(layouts.uobject, common::uobject());
}

#[test]
fn calibrates_conventional_ue5_offsets() {
    let (scene, layouts) = calibrate(Spec::ue5());
    assert_spec(&scene, &layouts);
}

#[test]
fn calibrates_shifted_offsets_without_hardcoding() {
    let (scene, layouts) = calibrate(Spec::shifted());
    assert_spec(&scene, &layouts);
}

#[test]
fn calibrates_real_ue58_actor_dump() {
    let scene = common::real_dump_scene();
    let expected = scene.expected_names();
    let layouts = calibrate_layouts(&scene.world, &scene.targets(), &expected)
        .expect("captured UE 5.8 Actor/Object dump must calibrate");

    assert_eq!(layouts.ustruct.super_struct, 0x40);
    assert_eq!(layouts.ustruct.children, 0x48);
    assert_eq!(layouts.ustruct.child_properties, 0x50);
    assert_eq!(layouts.ustruct.properties_size, 0x58);
    assert_eq!(layouts.ustruct.property_link, 0x70);

    let actor = scene.actor_class;
    let child_properties = scene.world.read_u64(actor + 0x50) as usize;
    assert_eq!(
        scene.world.read_u64(actor + 0x70) as usize,
        child_properties
    );
    assert_eq!(scene.world.read_u64(actor + 0x38) & 0xffff_ffff, 1);
    assert_eq!(
        scene.world.read_u64(actor + 0x40) as usize,
        scene.object_class
    );
    assert_eq!(scene.world.read_u64(scene.object_class + 0x40), 0);
}

#[test]
fn calibrates_ffield_with_eight_byte_owner() {
    let mut spec = Spec::ue5();
    spec.ffield = FFieldLayout {
        class_private: 0x08,
        owner: 0x10,
        next: 0x18,
        name: 0x20,
        flags: 0x28,
    };
    let (_, layouts) = calibrate(spec);
    assert_eq!(layouts.ffield, spec.ffield);
}

#[test]
fn calibrates_captured_ue58_ffield_bytes() {
    let scene = common::captured_ue58_scene();
    let expected = scene.expected_names();
    let layouts = calibrate_layouts(&scene.world, &scene.targets(), &expected)
        .expect("captured UE 5.8 FField bytes must calibrate");

    assert_eq!(
        layouts.ffield,
        FFieldLayout {
            class_private: 0x08,
            owner: 0x10,
            next: 0x18,
            name: 0x20,
            flags: 0x28,
        }
    );
    assert_eq!(layouts.ffield_class.name, 0x08);
    assert_eq!(layouts.fproperty.array_dim, 0x30);
    assert_eq!(layouts.fproperty.element_size, 0x34);
    assert_eq!(layouts.fproperty.property_flags, 0x38);
    assert_eq!(layouts.fproperty.offset_internal, 0x44);
    assert_eq!(layouts.fproperty.link_next, 0x48);
    assert_eq!(layouts.ustruct.children, 0x48);
    assert_eq!(layouts.ustruct.child_properties, 0x50);
    assert_eq!(layouts.ustruct.properties_size, 0x58);
    assert_eq!(layouts.ufunction, pndm_ue::UFunctionLayout::default());

    // The fixture really contains the captured words, not just the offsets.
    let world = &scene.world;
    let first = common::CAPTURED_FFIELD0;
    assert_eq!(world.read_u64(first), 0x6ffff0ad6150);
    assert_eq!(
        world.read_u64(first + 0x08),
        common::CAPTURED_FFIELD_CLASS_STRUCT as u64
    );
    assert_eq!(world.read_u64(first + 0x10), (scene.actor_class | 1) as u64);
    assert_eq!(
        world.read_u64(first + 0x18),
        common::CAPTURED_FFIELD1 as u64
    );
    assert_eq!(world.read_u64(first + 0x44) & 0xffff_ffff, 0x28);
    assert_eq!(
        world.read_u64(first + 0x48),
        common::CAPTURED_FFIELD1 as u64
    );
    assert_eq!(
        world.read_u64(common::CAPTURED_FFIELD_CLASS_STRUCT + 0x08),
        0x48
    );
    assert_eq!(
        world.read_u64(common::CAPTURED_FFIELD_CLASS_BOOL + 0x08),
        0x11
    );
    assert_eq!(
        world.read_u64(scene.actor_class + 0x58) & 0xffff_ffff,
        0x2a8,
        "Actor PropertiesSize"
    );
}

#[test]
fn calibrates_captured_ue58_ufunction_bytes() {
    let scene = common::captured_ufunction_scene();
    let expected = scene.expected_names();
    let layouts = calibrate_layouts(&scene.world, &scene.targets(), &expected)
        .expect("captured UE 5.8 UFunction bytes must calibrate");

    assert_eq!(
        layouts.ufunction,
        pndm_ue::UFunctionLayout {
            function_flags: 0xb0,
            num_parms: 0xb4,
            parms_size: 0xb6,
            return_value_offset: 0xb8,
            func: 0xd8,
        }
    );
    assert_eq!(layouts.ufield.next, 0x28);

    let world = &scene.world;
    let first = common::CAPTURED_UFUNCTION0;
    assert_eq!(world.read_u64(first), 0x6ffff0a79f68);
    assert_eq!(world.read_u64(first + 0x08) & 0xffff_ffff, 0x41);
    assert_eq!(world.read_u64(first + 0x0c) & 0xffff_ffff, 0x2265);
    assert_eq!(
        world.read_u64(first + common::uobject().class as usize),
        common::CAPTURED_UFUNCTION_CLASS as u64
    );
    assert_eq!(
        world.read_u64(first + common::uobject().name as usize) & 0xffff_ffff,
        0x2af72
    );
    assert_eq!(
        world.read_u64(first + common::uobject().outer as usize),
        scene.actor_class as u64
    );
    assert_eq!(
        world.read_u64(first + layouts.ufield.next as usize),
        (common::CAPTURED_UFUNCTION0 - 0xe0) as u64
    );
    assert_eq!(
        world.read_u64(first + layouts.ustruct.child_properties as usize),
        common::CAPTURED_UFUNCTION_PARAMS as u64
    );
    assert_eq!(
        world.read_u64(first + layouts.ustruct.properties_size as usize) & 0xffff_ffff,
        8
    );
    // 03 04 02 54 | 02 00 | 05 00 | 04 00 | 00 00
    assert_eq!(
        world.read_u64(first + layouts.ufunction.function_flags as usize) & 0xffff_ffff,
        0x5402_0403
    );
    assert_eq!(
        world.read_u64(first + layouts.ufunction.num_parms as usize) & 0xffff_ffff,
        0x0005_0002,
        "NumParms=2, ParmsSize=5"
    );
    assert_eq!(
        world.read_u64(first + layouts.ufunction.return_value_offset as usize) & 0xffff,
        4
    );
    assert_eq!(
        world.read_u64(first + layouts.ufunction.func as usize),
        common::CAPTURED_UFUNCTION_FUNC as u64
    );

    // Independently validate the invariants over the whole Actor chain.
    let ffield = layouts.ffield;
    let fprop = layouts.fproperty;
    let mut current =
        world.read_u64(scene.actor_class + layouts.ustruct.children as usize) as usize;
    let mut validated = 0usize;
    let mut with_params = 0usize;
    let mut without_params = 0usize;
    let mut native = 0usize;
    while current != 0 && validated < 64 {
        let address = current;
        let class_name_index =
            world.read_u64(address + common::uobject().name as usize) & 0xffff_ffff;
        let name = scene
            .names
            .get(&(class_name_index as u32))
            .cloned()
            .unwrap_or_else(|| format!("{class_name_index:#x}"));

        let function_flags =
            world.read_u64(address + layouts.ufunction.function_flags as usize) as u32;
        let words = world.read_u64(address + layouts.ufunction.num_parms as usize);
        let num_parms = (words & 0xff) as usize;
        let parms_size = ((words >> 16) & 0xffff) as i64;
        let return_value_offset = ((words >> 32) & 0xffff) as u16;
        let properties_size =
            world.read_u64(address + layouts.ustruct.properties_size as usize) as i64 & 0xffff_ffff;
        let func = world.read_u64(address + layouts.ufunction.func as usize) as usize;

        let mut param_count = 0usize;
        let mut max_end = 0i64;
        let mut return_offset = None;
        let mut param =
            world.read_u64(address + layouts.ustruct.child_properties as usize) as usize;
        let mut guard = 0;
        while param != 0 && guard < 64 {
            let flags = world.read_u64(param + fprop.property_flags as usize);
            let offset = world.read_u64(param + fprop.offset_internal as usize) as i32 as i64;
            let element = world.read_u64(param + fprop.element_size as usize) as i32 as i64;
            let dim = world.read_u64(param + fprop.array_dim as usize) as i32 as i64;
            if flags & 0x80 != 0 {
                param_count += 1;
                max_end = max_end.max(offset + element * dim);
                if flags & 0x400 != 0 {
                    return_offset = Some(offset as u16);
                }
            }
            param = world.read_u64(param + ffield.next as usize) as usize;
            guard += 1;
        }

        assert_eq!(num_parms, param_count, "{name}: NumParms");
        assert_eq!(parms_size, max_end, "{name}: ParmsSize");
        assert!(
            parms_size <= properties_size,
            "{name}: ParmsSize/PropertiesSize"
        );
        assert_eq!(
            return_value_offset,
            return_offset.unwrap_or(0xffff),
            "{name}: ReturnValueOffset"
        );
        if function_flags & 0x400 != 0 {
            assert!(
                func >= scene.code_start && func < scene.code_end,
                "{name}: native Func {func:#x} outside image"
            );
            native += 1;
        }
        if param_count > 0 {
            with_params += 1;
        } else {
            without_params += 1;
        }
        if name == "K2_DestroyActor" || name == "K2_GetActorLocation" {
            println!(
                "UFunction {name}: flags={function_flags:#x} NumParms={num_parms} ParmsSize={parms_size} ReturnValueOffset={return_value_offset:#x} Func={func:#x}"
            );
        }
        validated += 1;
        current = world.read_u64(address + layouts.ufield.next as usize) as usize;
    }
    println!(
        "validated {validated} Actor UFunctions ({native} native, {with_params} with params, {without_params} without)"
    );
    assert!(validated >= 8);
    assert!(with_params > 0 && without_params > 0);
    assert!(native >= 4);
}

#[test]
fn tolerates_real_world_ufunction_quirks() {
    let mut scene = common::captured_ufunction_scene();
    let spec = scene.spec;
    let first = common::CAPTURED_UFUNCTION0;
    let second_param = common::CAPTURED_UFUNCTION_PARAMS_NEXT;

    // A non-parameter local in `ChildProperties` must not be counted.
    scene
        .world
        .u64(second_param + spec.fproperty.property_flags as usize, 0);
    // NumParms counts only the remaining `CPF_Parm`; ParmsSize is aligned up
    // past the last real parameter; no return parameter means 0xffff.
    scene.world.u8(first + spec.ufunction.num_parms as usize, 1);
    scene
        .world
        .u16(first + spec.ufunction.parms_size as usize, 16);
    scene
        .world
        .u16(first + spec.ufunction.return_value_offset as usize, 0xffff);
    // `Func` may be null for some real functions.
    scene.world.u64(first + spec.ufunction.func as usize, 0);

    let expected = scene.expected_names();
    let layouts = calibrate_layouts(&scene.world, &scene.targets(), &expected)
        .expect("real-world UFunction quirks must still calibrate");
    assert_eq!(layouts.ufunction, pndm_ue::UFunctionLayout::default());
}

#[test]
fn rejects_broken_super_chain() {
    let mut scene = scene(Spec::ue5());
    let super_offset = scene.spec.ustruct.super_struct as usize;
    // Pawn now claims Object as its super, not Actor.
    scene
        .world
        .u64(scene.pawn_class + super_offset, scene.object_class as u64);
    let expected = scene.expected_names();
    let result = calibrate_layouts(&scene.world, &scene.targets(), &expected);
    let error = result.expect_err("broken super chain must not calibrate");
    assert_eq!(error.stage, "ustruct.super_struct");
}

#[test]
fn rejects_missing_anchor_property() {
    let mut scene = scene(Spec::ue5());
    // The second node in the Actor chain is bHidden (see common::defs).
    let first = scene
        .world
        .read_u64(scene.actor_class + scene.spec.ustruct.child_properties as usize);
    let second = scene
        .world
        .read_u64(first as usize + scene.spec.ffield.next as usize);
    scene.world.fname(
        second as usize + scene.spec.ffield.name as usize,
        "NotHidden",
    );
    let expected = scene.expected_names();
    let result = calibrate_layouts(&scene.world, &scene.targets(), &expected);
    let error = result.expect_err("missing bHidden must not calibrate");
    assert_eq!(error.stage, "ustruct.child_properties/ffield");
}

/// The bytes at `FProperty+0x40` (`RepIndex`/`BlueprintReplicationCondition`)
/// are often more consistently non-zero than `PropertyFlags` at `+0x38`.  A
/// previous calibration preferred the candidate with the largest non-zero
/// count, then read parameter flags from `+0x40` and reported `CPF_Parm=0` for
/// every function.  `PropertyFlags` is a `uint64` and cannot overlap
/// `Offset_Internal`, so `+0x38` must win.
fn make_rep_index_look_better_than_flags(scene: &mut common::Scene) {
    let next = scene.spec.ffield.next as usize;
    let flags = scene.spec.fproperty.property_flags as usize;
    let mut node = scene
        .world
        .read_u64(scene.actor_class + scene.spec.ustruct.child_properties as usize)
        as usize;
    let mut first = true;
    while node != 0 {
        // Only the low dword; `+0x44` is `Offset_Internal`.
        scene.world.u32(node + 0x40, 1);
        if first {
            scene.world.u64(node + flags, 0);
            first = false;
        }
        node = scene.world.read_u64(node + next) as usize;
    }
}

#[test]
fn parameter_walk_reads_two_params_from_ufunction_child_properties() {
    let mut scene = common::captured_ufunction_scene();
    make_rep_index_look_better_than_flags(&mut scene);
    let expected = scene.expected_names();
    let mut notes = NoteLog {
        notes: Vec::new(),
        names: scene.names.clone(),
    };
    let layouts = calibrate_layouts_with(
        &scene.world,
        &scene.targets(),
        &expected,
        pndm_ue::layout::DEFAULT_STAGE_BUDGET,
        &mut notes,
    )
    .expect("synthetic UFunction with two parameters must calibrate");

    assert_eq!(
        layouts.fproperty.property_flags, scene.spec.fproperty.property_flags,
        "must not mistake RepIndex at +0x40 for PropertyFlags"
    );

    let sample = notes
        .notes
        .iter()
        .find(|note| note.contains("sample[0] name=") && note.contains("CPF_Parm="))
        .expect("sample[0] diagnostic row");
    assert!(sample.contains("CPF_Parm=2"), "{sample}");
    assert!(sample.contains("last_param_end=5"), "{sample}");
    assert!(sample.contains("return_offset=0x4"), "{sample}");

    let child = notes
        .notes
        .iter()
        .find(|note| note.contains("sample[0] child[0]"))
        .expect("sample[0] first child property diagnostic");
    assert!(child.contains("name=Amount"), "{child}");
    assert!(child.contains("flags=0x80"), "{child}");
    assert!(child.contains("offset=0x0"), "{child}");
    assert!(child.contains("size=4"), "{child}");
}
