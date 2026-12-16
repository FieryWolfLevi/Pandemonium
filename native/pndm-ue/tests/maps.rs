//! `TMap`/`TSet` layout calibration, sparse slot iteration and hash checks.

mod common;

use std::cell::RefCell;

use common::{make_property, Spec, TableNames, World, BASE};
use pndm_scan::layout::GUObjectArrayLayout;
use pndm_ue::maps::{
    allocated_slots, append_slot, hash_name, hash_pointer, hash_u64, key_hash_memory, read_header,
    verify_hash_chain, write_hash_entry, ScriptSetLayout,
};
use pndm_ue::{ObjectArray, PropertyKind, Reflection};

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

fn reflection<'a>(world: &'a World, spec: &Spec) -> Reflection<'a, World, TableNames> {
    let array = ObjectArray::new(world, BASE, LAYOUT);
    Reflection::new(array, TableNames(world.names())).with_layouts(spec.layouts())
}

#[allow(clippy::too_many_arguments)]
fn write_map_header(
    world: &mut World,
    address: usize,
    data: usize,
    num: u32,
    max: u32,
    inline: [u32; 4],
    allocation_data: usize,
    num_bits: u32,
    max_bits: u32,
    hash_inline: u32,
    hash_data: usize,
    hash_size: u32,
) {
    world.u64(address, data as u64);
    world.u32(address + 8, num);
    world.u32(address + 0x0c, max);
    for (index, word) in inline.iter().enumerate() {
        world.u32(address + 0x10 + index * 4, *word);
    }
    world.u64(address + 0x20, allocation_data as u64);
    world.u32(address + 0x28, num_bits);
    world.u32(address + 0x2c, max_bits);
    world.u32(address + 0x30, u32::MAX);
    world.u32(address + 0x34, 0);
    world.u32(address + 0x38, hash_inline);
    world.u64(address + 0x40, hash_data as u64);
    world.u32(address + 0x48, hash_size);
}

#[test]
fn map_and_set_layouts_are_calibrated_from_the_property_payload() {
    let mut world = World::new();
    let spec = Spec::ue5();
    let key_class = world.make_ffield_class("IntProperty");
    let value_class = world.make_ffield_class("ObjectProperty");
    let set_class = world.make_ffield_class("SetProperty");
    let map_class = world.make_ffield_class("MapProperty");

    let key = make_property(&mut world, &spec, 0, key_class, "Key", 4, 0);
    let value = make_property(&mut world, &spec, 0, value_class, "Value", 8, 0);
    let map_property = make_property(&mut world, &spec, 0, map_class, "DrinkCache", 0x50, 0x100);
    let payload = spec.fproperty.array_inner as usize;
    world.u64(map_property + payload, key as u64);
    world.u64(map_property + payload + 8, value as u64);
    world.i32(map_property + payload + 16, 8);
    world.i32(map_property + payload + 20, 0x40);
    world.i32(map_property + payload + 24, 0x44);
    world.i32(map_property + payload + 28, 0x50);

    let element = make_property(&mut world, &spec, 0, value_class, "Element", 8, 0);
    let set_property = make_property(&mut world, &spec, 0, set_class, "Seen", 0x40, 0x200);
    world.u64(set_property + payload, element as u64);
    world.i32(set_property + payload + 8, 0x30);
    world.i32(set_property + payload + 12, 0x34);
    world.i32(set_property + payload + 16, 0x40);

    let mut reflection = reflection(&world, &spec);
    let map = reflection.property_at(map_property).expect("map property");
    assert_eq!(map.kind, PropertyKind::Map);
    let layout = reflection.map_property_layout(&map).expect("map layout");
    assert_eq!(layout.key.name, "Key");
    assert_eq!(layout.value.name, "Value");
    assert_eq!(layout.layout.value_offset, 8);
    assert_eq!(layout.layout.set_layout.size, 0x50);
    assert_eq!(layout.layout.set_layout.hash_next_id_offset, 0x40);
    assert_eq!(layout.layout.set_layout.hash_index_offset, 0x44);

    let set = reflection.property_at(set_property).expect("set property");
    assert_eq!(set.kind, PropertyKind::Set);
    let layout = reflection.set_property_layout(&set).expect("set layout");
    assert_eq!(layout.element.name, "Element");
    assert_eq!(layout.layout.size, 0x40);
    assert_eq!(layout.layout.hash_next_id_offset, 0x30);
    assert_eq!(layout.layout.hash_index_offset, 0x34);
}

#[test]
fn map_and_set_scan_starts_at_the_payload_not_destructor_link() {
    let mut world = World::new();
    let spec = Spec::ue5();
    let key_class = world.make_ffield_class("IntProperty");
    let value_class = world.make_ffield_class("ObjectProperty");
    let set_class = world.make_ffield_class("SetProperty");
    let map_class = world.make_ffield_class("MapProperty");
    let payload = spec.fproperty.array_inner as usize;

    let key = make_property(&mut world, &spec, 0, key_class, "Key", 4, 0);
    let value = make_property(&mut world, &spec, 0, value_class, "Value", 8, 0);
    let decoy_key = make_property(&mut world, &spec, 0, key_class, "DecoyKey", 4, 0);
    let decoy_value = make_property(&mut world, &spec, 0, value_class, "DecoyValue", 8, 0);
    let map_property = make_property(&mut world, &spec, 0, map_class, "DrinkCache", 0x50, 0x100);
    // `array_inner - 16` is FProperty::DestructorLinkNext in UE 5.x.  Put a
    // valid consecutive FProperty pair there so the old scan would see a
    // plausible (but wrong) key/value pair.
    world.u64(map_property + payload - 16, decoy_key as u64);
    world.u64(map_property + payload - 8, decoy_value as u64);
    world.u64(map_property + payload, key as u64);
    world.u64(map_property + payload + 8, value as u64);
    world.i32(map_property + payload + 16, 8);
    world.i32(map_property + payload + 20, 0x40);
    world.i32(map_property + payload + 24, 0x44);
    world.i32(map_property + payload + 28, 0x50);

    let element = make_property(&mut world, &spec, 0, value_class, "Element", 8, 0);
    let decoy_element = make_property(&mut world, &spec, 0, value_class, "DecoyElement", 8, 0);
    let set_property = make_property(&mut world, &spec, 0, set_class, "Seen", 0x40, 0x200);
    world.u64(set_property + payload - 16, decoy_element as u64);
    // Bytes the old scan would have read as the decoy's set layout.  Its size
    // is the low half of the real ElementProp pointer, so validation rejects it.
    world.i32(set_property + payload - 8, 0x30);
    world.i32(set_property + payload - 4, 0x34);
    world.u64(set_property + payload, element as u64);
    world.i32(set_property + payload + 8, 0x30);
    world.i32(set_property + payload + 12, 0x34);
    world.i32(set_property + payload + 16, 0x40);

    let mut reflection = reflection(&world, &spec);
    let map = reflection.property_at(map_property).expect("map property");
    let layout = reflection.map_property_layout(&map).expect("map layout");
    assert_eq!(layout.key.name, "Key");
    assert_eq!(layout.value.name, "Value");
    assert_eq!(layout.layout.value_offset, 8);
    assert_eq!(layout.layout.set_layout.hash_next_id_offset, 0x40);
    assert_eq!(layout.layout.set_layout.hash_index_offset, 0x44);

    let set = reflection.property_at(set_property).expect("set property");
    let layout = reflection.set_property_layout(&set).expect("set layout");
    assert_eq!(layout.element.name, "Element");
    assert_eq!(layout.layout.hash_next_id_offset, 0x30);
    assert_eq!(layout.layout.hash_index_offset, 0x34);
    assert_eq!(layout.layout.size, 0x40);
}

#[test]
fn sparse_slots_follow_the_allocation_bit_array() {
    let mut world = World::new();
    let header = world.alloc(0x50, 16);
    let data = world.alloc(4 * 16, 16);
    write_map_header(
        &mut world,
        header,
        data,
        4,
        4,
        [0b0101, 0, 0, 0],
        0,
        4,
        128,
        u32::MAX,
        0,
        1,
    );

    let header_value = read_header(&world, header).expect("header");
    assert_eq!(header_value.live_len(), 4);
    assert_eq!(allocated_slots(&world, header).unwrap(), vec![0, 2]);
    assert!(header_value.is_allocated(&world, 2));
    assert!(!header_value.is_allocated(&world, 1));

    // Once the secondary pointer is non-null the reader must use its words,
    // even for slots below 128.
    let secondary = world.alloc(8, 16);
    world.u32(secondary, 0b1010);
    world.u32(secondary + 4, 0);
    write_map_header(
        &mut world,
        header,
        data,
        4,
        4,
        [0, 0, 0, 0],
        secondary,
        4,
        64,
        u32::MAX,
        0,
        1,
    );
    let header_value = read_header(&world, header).expect("header");
    assert_eq!(allocated_slots(&world, header).unwrap(), vec![1, 3]);
    assert!(header_value.is_allocated(&world, 3));
}

#[test]
fn append_slot_sets_bits_and_copies_the_old_array() {
    let mut world = World::new();
    let spec = Spec::ue5();
    let header = world.alloc(0x50, 16);
    let old_data = world.alloc(2 * 16, 16);
    world.write(old_data, &[0xaa; 32]);
    write_map_header(
        &mut world,
        header,
        old_data,
        2,
        2,
        [0b11, 0, 0, 0],
        0,
        2,
        128,
        u32::MAX,
        0,
        1,
    );
    let new_data = world.alloc(3 * 16, 16);
    let allocations = RefCell::new(vec![new_data]);

    let appended = append_slot(
        &world,
        header,
        16,
        &mut |_bytes| {
            let remaining = &mut *allocations.borrow_mut();
            if remaining.is_empty() {
                None
            } else {
                Some(remaining.remove(0))
            }
        },
        |_address| Ok(()),
    )
    .expect("append");
    assert_eq!(appended.index, 2);
    assert_eq!(appended.address, new_data + 32);
    assert_eq!(appended.previous.num, 2);

    let header_value = read_header(&world, header).expect("header");
    assert_eq!(header_value.data, new_data);
    assert_eq!(header_value.num, 3);
    assert_eq!(header_value.max, 3);
    assert!(header_value.is_allocated(&world, 2));
    assert_eq!(world.read_u64(new_data), world.read_u64(old_data));
    assert_eq!(&spec.fproperty.array_inner, &0x68);
}

#[test]
fn append_slot_does_not_publish_a_failed_prepare() {
    let mut world = World::new();
    let header = world.alloc(0x50, 16);
    let old_data = world.alloc(2 * 16, 16);
    world.write(old_data, &[0xaa; 32]);
    write_map_header(
        &mut world,
        header,
        old_data,
        2,
        2,
        [0b11, 0, 0, 0],
        0,
        2,
        128,
        u32::MAX,
        0,
        1,
    );
    let before = read_header(&world, header).expect("header");
    let new_data = world.alloc(3 * 16, 16);
    let allocations = RefCell::new(vec![new_data]);

    let error = append_slot(
        &world,
        header,
        16,
        &mut |_bytes| {
            let remaining = &mut *allocations.borrow_mut();
            if remaining.is_empty() {
                None
            } else {
                Some(remaining.remove(0))
            }
        },
        |_address| Err("fill failed".to_string()),
    )
    .expect_err("a failed fill must abort the insert");
    assert_eq!(error, "fill failed");

    let after = read_header(&world, header).expect("header");
    assert_eq!(after, before);
    assert_eq!(world.read_u64(header), old_data as u64);
}

#[test]
fn append_slot_grows_the_allocation_bits_past_128() {
    let mut world = World::new();
    let header = world.alloc(0x50, 16);
    let old_data = world.alloc(128 * 16, 16);
    write_map_header(
        &mut world,
        header,
        old_data,
        128,
        128,
        [u32::MAX; 4],
        0,
        128,
        128,
        u32::MAX,
        0,
        1,
    );
    let new_data = world.alloc(129 * 16, 16);
    let secondary = world.alloc(20, 16);
    let allocations = RefCell::new(vec![new_data, secondary]);

    let appended = append_slot(
        &world,
        header,
        16,
        &mut |_bytes| {
            let remaining = &mut *allocations.borrow_mut();
            if remaining.is_empty() {
                None
            } else {
                Some(remaining.remove(0))
            }
        },
        |_address| Ok(()),
    )
    .expect("append");
    assert_eq!(appended.index, 128);
    assert_eq!(appended.address, new_data + 128 * 16);

    let header_value = read_header(&world, header).expect("header");
    assert_eq!(header_value.data, new_data);
    assert_eq!(header_value.num, 129);
    assert_eq!(header_value.allocation_data, secondary);
    assert!(header_value.max_bits >= 129);
    assert!(header_value.is_allocated(&world, 128));
    for slot in 0..128 {
        assert!(header_value.is_allocated(&world, slot));
    }
    assert_eq!(
        world.read_u64(secondary),
        u64::from(u32::MAX) | (u64::from(u32::MAX) << 32)
    );
}

#[test]
fn hash_functions_match_the_engine_formulas() {
    assert_eq!(hash_u64(0x1_0000_0002), 2 + 23);
    assert_eq!(hash_name(7, 0), 2_654_436_230);
    assert_eq!(hash_name(7, 3), 2_654_436_233);
    assert_eq!(hash_pointer(0x1234_5670), hash_u64(0x0123_4567));
    assert_eq!(
        key_hash_memory(
            &PropertyKind::Int32,
            4,
            &Mem([0xfe, 0xff, 0xff, 0xff, 0, 0, 0, 0]),
            0
        ),
        Ok(0xffff_fffe)
    );
    let name = Mem([7, 0, 0, 0, 3, 0, 0, 0]);
    assert_eq!(
        key_hash_memory(&PropertyKind::Name, 8, &name, 0),
        Ok(2_654_436_233)
    );
}

#[test]
fn write_hash_entry_rejects_a_missing_secondary_table() {
    let mut world = World::new();
    let header = world.alloc(0x50, 16);
    let data = world.alloc(16, 16);
    write_map_header(
        &mut world,
        header,
        data,
        1,
        1,
        [1, 0, 0, 0],
        0,
        1,
        128,
        u32::MAX,
        0,
        2,
    );
    let header_value = read_header(&world, header).expect("header");
    let error = write_hash_entry(&world, header, &header_value, 0, 0)
        .expect_err("HashSize > 1 with a null HashData must be rejected");
    assert!(error.contains("HashData"), "{error}");
}

#[test]
fn self_check_rejects_a_broken_hash_chain() {
    let mut world = World::new();
    let header = world.alloc(0x50, 16);
    let slot_size = 16;
    let data = world.alloc(2 * slot_size, 16);
    world.u32(data, 0x10);
    world.u32(data + slot_size, 0x11);
    world.i32(data + 4, -1);
    world.i32(data + slot_size + 4, -1);
    let hash_data = world.alloc(8, 8);
    world.u32(hash_data, 0);
    world.u32(hash_data + 4, 1);
    write_map_header(
        &mut world,
        header,
        data,
        2,
        2,
        [0b11, 0, 0, 0],
        0,
        2,
        128,
        0,
        hash_data,
        2,
    );
    let header_value = read_header(&world, header).expect("header");
    let layout = ScriptSetLayout {
        hash_next_id_offset: 4,
        hash_index_offset: 8,
        size: slot_size as i32,
    };
    assert!(verify_hash_chain(&world, &header_value, layout, |address| {
        key_hash_memory(&PropertyKind::Int32, 4, &world, address)
    })
    .is_ok());

    world.u32(hash_data, u32::MAX);
    let error = verify_hash_chain(&world, &header_value, layout, |address| {
        key_hash_memory(&PropertyKind::Int32, 4, &world, address)
    })
    .expect_err("broken chain must be rejected");
    assert!(error.contains("hash layout mismatch"), "{error}");
}

/// Small fixed-size memory used for direct hash reads.
struct Mem([u8; 8]);

impl pndm_scan::layout::Memory for Mem {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        let Some(end) = addr.checked_add(buf.len()) else {
            return false;
        };
        if end > self.0.len() {
            return false;
        }
        buf.copy_from_slice(&self.0[addr..end]);
        true
    }

    fn write_into(&self, _addr: usize, _buf: &[u8]) -> bool {
        false
    }
}

/// Live UE 5.8: `FStructProperty::Struct` (end of the FProperty base) is at 0x70 but
/// `FArrayProperty::Inner` is at 0x78 (it follows `ArrayFlags`).  `KeyProp` is at 0x70, so the
/// scan must start at the struct offset, not at the array inner offset.
#[test]
fn map_and_set_payload_starts_at_the_struct_offset_when_array_inner_is_later() {
    let mut world = World::new();
    let mut spec = Spec::ue5();
    spec.fproperty.array_inner = spec.fproperty.struct_property_struct + 8;
    let key_class = world.make_ffield_class("IntProperty");
    let value_class = world.make_ffield_class("ObjectProperty");
    let set_class = world.make_ffield_class("SetProperty");
    let map_class = world.make_ffield_class("MapProperty");

    let key = make_property(&mut world, &spec, 0, key_class, "DrinkCache_Key", 4, 0);
    let value = make_property(&mut world, &spec, 0, value_class, "DrinkCache", 8, 0);
    let map_property = make_property(&mut world, &spec, 0, map_class, "DrinkCache", 0x50, 0x100);
    let payload = spec.fproperty.struct_property_struct as usize;
    world.u64(map_property + payload, key as u64);
    world.u64(map_property + payload + 8, value as u64);
    // FScriptMapLayout read live: ValueOffset 8, next 16, index 20, size 24 (+ sparse layout).
    world.i32(map_property + payload + 16, 8);
    world.i32(map_property + payload + 20, 16);
    world.i32(map_property + payload + 24, 20);
    world.i32(map_property + payload + 28, 24);

    let element = make_property(&mut world, &spec, 0, value_class, "Element", 8, 0);
    let set_property = make_property(&mut world, &spec, 0, set_class, "Seen", 0x40, 0x200);
    world.u64(set_property + payload, element as u64);
    world.i32(set_property + payload + 8, 0x10);
    world.i32(set_property + payload + 12, 0x14);
    world.i32(set_property + payload + 16, 0x18);

    let mut reflection = reflection(&world, &spec);
    let map = reflection.property_at(map_property).expect("map property");
    let layout = reflection.map_property_layout(&map).expect("map layout");
    assert_eq!(layout.key.name, "DrinkCache_Key");
    assert_eq!(layout.value.name, "DrinkCache");
    assert_eq!(layout.layout.value_offset, 8);
    assert_eq!(layout.layout.set_layout.hash_next_id_offset, 16);
    assert_eq!(layout.layout.set_layout.hash_index_offset, 20);
    assert_eq!(layout.layout.set_layout.size, 24);

    let set = reflection.property_at(set_property).expect("set property");
    let layout = reflection.set_property_layout(&set).expect("set layout");
    assert_eq!(layout.element.name, "Element");
    assert_eq!(layout.layout.size, 0x18);
}
