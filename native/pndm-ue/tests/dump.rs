//! Reflection-dump writers: readable JSON shapes and the usmap binary format.

use std::path::PathBuf;

use pndm_ue::dump::{
    package_json, write_dump_records, write_usmap, EnumDump, EnumEntry, FunctionDump, PackageDump,
    PropertyDump, ReflectionDump, StructDump, TypeDump, USMAP_MAGIC, USMAP_VERSION_INITIAL,
    USMAP_VERSION_PACKAGE,
};

fn property(name: &str, kind: &str, type_: TypeDump) -> PropertyDump {
    PropertyDump {
        name: name.to_string(),
        kind: kind.to_string(),
        offset: 0x30,
        size: 4,
        array_dim: 1,
        flags: 0,
        type_,
    }
}

fn sample() -> ReflectionDump {
    let card_array = TypeDump {
        kind: "ArrayProperty".to_string(),
        inner: Some(Box::new(TypeDump {
            kind: "StructProperty".to_string(),
            struct_name: Some("BCS_Card".to_string()),
            ..TypeDump::default()
        })),
        ..TypeDump::default()
    };
    let drink_enum = TypeDump {
        kind: "EnumProperty".to_string(),
        inner: Some(Box::new(TypeDump::simple("ByteProperty"))),
        enum_name: Some("EBCS_Drink".to_string()),
        ..TypeDump::default()
    };
    let card_map = TypeDump {
        kind: "MapProperty".to_string(),
        inner: Some(Box::new(TypeDump::simple("NameProperty"))),
        value: Some(Box::new(TypeDump::simple("IntProperty"))),
        ..TypeDump::default()
    };

    ReflectionDump {
        packages: vec![PackageDump {
            name: "/Script/Bacchus".to_string(),
            classes: vec![StructDump {
                name: "BCS_DrinkDataAsset".to_string(),
                path: "/Script/Bacchus.BCS_DrinkDataAsset".to_string(),
                kind: "class".to_string(),
                super_name: Some("DataAsset".to_string()),
                properties: vec![
                    property("Alcohol", "IntProperty", TypeDump::simple("IntProperty")),
                    property("Cards", "ArrayProperty", card_array),
                    property("DrinkID", "EnumProperty", drink_enum),
                    property("Weights", "MapProperty", card_map),
                ],
                functions: vec![FunctionDump {
                    name: "GetAlcohol".to_string(),
                    flags: 0x400,
                    num_parms: 2,
                    parms_size: 8,
                    params: vec![property(
                        "Index",
                        "IntProperty",
                        TypeDump::simple("IntProperty"),
                    )],
                    return_value: Some(property(
                        "ReturnValue",
                        "IntProperty",
                        TypeDump::simple("IntProperty"),
                    )),
                }],
            }],
            structs: vec![StructDump {
                name: "BCS_Card".to_string(),
                path: "/Script/Bacchus.BCS_Card".to_string(),
                kind: "struct".to_string(),
                super_name: None,
                properties: vec![property(
                    "Value",
                    "IntProperty",
                    TypeDump::simple("IntProperty"),
                )],
                functions: Vec::new(),
            }],
            enums: vec![EnumDump {
                name: "EBCS_Drink".to_string(),
                path: "/Script/Bacchus.EBCS_Drink".to_string(),
                values: vec![
                    EnumEntry {
                        name: "Water".to_string(),
                        value: 0,
                    },
                    EnumEntry {
                        name: "Beer".to_string(),
                        value: 1,
                    },
                    EnumEntry {
                        name: "Wine".to_string(),
                        value: 7,
                    },
                ],
            }],
        }],
    }
}

#[test]
fn package_json_has_classes_properties_functions_and_enums() {
    let json = package_json(&sample().packages[0]);
    assert!(json.contains("\"package\": \"/Script/Bacchus\""), "{json}");
    assert!(json.contains("\"name\":\"BCS_DrinkDataAsset\""), "{json}");
    assert!(json.contains("\"super\":\"DataAsset\""), "{json}");
    assert!(json.contains("\"name\":\"Alcohol\""), "{json}");
    assert!(json.contains("\"kind\":\"ArrayProperty\""), "{json}");
    assert!(json.contains("\"kind\":\"StructProperty\""), "{json}");
    assert!(json.contains("\"struct\":\"BCS_Card\""), "{json}");
    assert!(json.contains("\"enum\":\"EBCS_Drink\""), "{json}");
    assert!(
        json.contains("\"inner\":{\"kind\":\"NameProperty\""),
        "{json}"
    );
    assert!(
        json.contains("\"value\":{\"kind\":\"IntProperty\""),
        "{json}"
    );
    assert!(json.contains("\"name\":\"GetAlcohol\""), "{json}");
    assert!(json.contains("\"return\":"), "{json}");
    assert!(json.contains("\"ReturnValue\""), "{json}");
    assert!(json.contains("\"Water\": 0"), "{json}");
    assert!(json.contains("\"Wine\": 7"), "{json}");
}

// ---------------------------------------------------------------------------
// Minimal usmap parser for assertions
// ---------------------------------------------------------------------------

struct Reader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    fn take(&mut self, len: usize) -> &'a [u8] {
        let end = self.pos + len;
        let slice = &self.bytes[self.pos..end];
        self.pos = end;
        slice
    }

    fn u8(&mut self) -> u8 {
        self.take(1)[0]
    }

    fn u16(&mut self) -> u16 {
        u16::from_le_bytes(self.take(2).try_into().unwrap())
    }

    fn u32(&mut self) -> u32 {
        u32::from_le_bytes(self.take(4).try_into().unwrap())
    }

    fn i32(&mut self) -> i32 {
        i32::from_le_bytes(self.take(4).try_into().unwrap())
    }
}

fn read_type(reader: &mut Reader<'_>, names: &[String]) -> String {
    let code = reader.u8();
    match code {
        26 => {
            let inner = read_type(reader, names);
            let name = names[reader.i32() as usize].clone();
            format!("Enum({inner},{name})")
        }
        9 => {
            let name = names[reader.i32() as usize].clone();
            format!("Struct({name})")
        }
        8 | 25 | 28 => {
            let inner = read_type(reader, names);
            format!("{code}[{inner}]")
        }
        24 => {
            let key = read_type(reader, names);
            let value = read_type(reader, names);
            format!("Map({key},{value})")
        }
        other => other.to_string(),
    }
}

struct ParsedStruct {
    name: String,
    super_name: Option<String>,
    property_count: u16,
    serializable_count: u16,
    properties: Vec<(u16, u8, String, String)>,
}

struct ParsedEnum {
    name: String,
    entries: Vec<String>,
}

struct ParsedUsmap {
    version: u8,
    names: Vec<String>,
    enums: Vec<ParsedEnum>,
    structs: Vec<ParsedStruct>,
}

fn parse_usmap(bytes: &[u8]) -> ParsedUsmap {
    let mut reader = Reader::new(bytes);
    assert_eq!(reader.u16(), USMAP_MAGIC);
    let version = reader.u8();
    if version >= USMAP_VERSION_PACKAGE {
        assert_eq!(reader.u8(), 0, "HasVersioning must be false");
    }
    assert_eq!(reader.u8(), 0, "compression must be None");
    let compressed = reader.u32();
    let decompressed = reader.u32();
    assert_eq!(compressed, decompressed);
    let data = reader.take(decompressed as usize);
    let mut reader = Reader::new(data);

    let name_count = reader.u32() as usize;
    let mut names = Vec::with_capacity(name_count);
    for _ in 0..name_count {
        let len = reader.u8() as usize;
        names.push(String::from_utf8(reader.take(len).to_vec()).unwrap());
    }

    let enum_count = reader.u32() as usize;
    let mut enums = Vec::with_capacity(enum_count);
    for _ in 0..enum_count {
        let name = names[reader.i32() as usize].clone();
        let count = reader.u8() as usize;
        let mut entries = Vec::with_capacity(count);
        for _ in 0..count {
            entries.push(names[reader.i32() as usize].clone());
        }
        enums.push(ParsedEnum { name, entries });
    }

    let struct_count = reader.u32() as usize;
    let mut structs = Vec::with_capacity(struct_count);
    for _ in 0..struct_count {
        let name = names[reader.i32() as usize].clone();
        let super_index = reader.i32();
        let super_name = (super_index >= 0).then(|| names[super_index as usize].clone());
        let property_count = reader.u16();
        let serializable_count = reader.u16();
        let mut properties = Vec::new();
        for _ in 0..serializable_count {
            let index = reader.u16();
            let array_dim = reader.u8();
            let property_name = names[reader.i32() as usize].clone();
            let type_repr = read_type(&mut reader, &names);
            properties.push((index, array_dim, property_name, type_repr));
        }
        structs.push(ParsedStruct {
            name,
            super_name,
            property_count,
            serializable_count,
            properties,
        });
    }

    ParsedUsmap {
        version,
        names,
        enums,
        structs,
    }
}

#[test]
fn usmap_v0_roundtrips_names_enums_structs_and_property_schemas() {
    let bytes = write_usmap(&sample(), USMAP_VERSION_INITIAL).unwrap();
    assert_eq!(&bytes[..2], &USMAP_MAGIC.to_le_bytes());
    assert_eq!(bytes[2], 0);

    let parsed = parse_usmap(&bytes);
    assert_eq!(parsed.version, 0);
    for expected in [
        "BCS_DrinkDataAsset",
        "DataAsset",
        "Alcohol",
        "Cards",
        "BCS_Card",
        "EBCS_Drink",
        "Water",
        "Beer",
        "Wine",
    ] {
        assert!(
            parsed.names.iter().any(|name| name == expected),
            "{expected}"
        );
    }

    let drink_enum = parsed
        .enums
        .iter()
        .find(|enumeration| enumeration.name == "EBCS_Drink")
        .expect("enum");
    assert_eq!(drink_enum.entries, vec!["Water", "Beer", "Wine"]);

    let drink = parsed
        .structs
        .iter()
        .find(|structure| structure.name == "BCS_DrinkDataAsset")
        .expect("class");
    assert_eq!(drink.super_name.as_deref(), Some("DataAsset"));
    assert_eq!(drink.property_count, 4);
    assert_eq!(drink.serializable_count, 4);
    assert_eq!(drink.properties[0].2, "Alcohol");
    assert_eq!(drink.properties[1].3, "8[Struct(BCS_Card)]");
    assert_eq!(drink.properties[2].3, "Enum(0,EBCS_Drink)");
    assert_eq!(drink.properties[3].3, "Map(5,2)");

    let card = parsed
        .structs
        .iter()
        .find(|structure| structure.name == "BCS_Card")
        .expect("struct");
    assert!(card.super_name.is_none());
    assert_eq!(card.properties[0].3, "2");
}

#[test]
fn usmap_v1_uncompressed_header_is_accepted() {
    let bytes = write_usmap(&sample(), USMAP_VERSION_PACKAGE).unwrap();
    assert_eq!(&bytes[..2], &USMAP_MAGIC.to_le_bytes());
    assert_eq!(bytes[2], 1);
    assert_eq!(bytes[3], 0, "HasVersioning false");
    assert_eq!(bytes[4], 0, "compression None");
    let parsed = parse_usmap(&bytes);
    assert_eq!(parsed.version, 1);
    assert!(parsed
        .structs
        .iter()
        .any(|s| s.name == "BCS_DrinkDataAsset"));
}

#[test]
fn write_dump_records_creates_one_json_per_package_and_the_usmap() {
    let mut dir = std::env::temp_dir();
    dir.push(format!(
        "pndm-dump-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let written = write_dump_records(&sample(), &dir).expect("write dump");
    assert_eq!(written.package_count, 1);
    assert_eq!(written.class_count, 1);
    assert_eq!(written.struct_count, 1);
    assert_eq!(written.enum_count, 1);
    assert_eq!(written.files.len(), 1);
    assert_eq!(
        PathBuf::from(&written.files[0]),
        dir.join("Script_Bacchus.json")
    );
    assert_eq!(PathBuf::from(&written.usmap), dir.join("reflection.usmap"));
    let json = std::fs::read_to_string(&written.files[0]).expect("json");
    assert!(json.contains("\"BCS_DrinkDataAsset\""));
    let usmap = std::fs::read(&written.usmap).expect("usmap");
    assert_eq!(&usmap[..2], &USMAP_MAGIC.to_le_bytes());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn unsupported_usmap_version_is_an_error() {
    let error = write_usmap(&sample(), 2).unwrap_err();
    assert!(error.contains("unsupported"), "{error}");
}
