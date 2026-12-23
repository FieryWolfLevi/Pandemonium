//! End-to-end tests for the native reference globals:
//! `FindReferencers`, `ReplaceReferences`, `RestoreReferences`, `ImportTexture`.
//!
//! The in-memory backend models a tiny object graph with one `Icon` property so
//! the Lua parsing/return-value contract is covered without the game.

use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::Arc;

use pndm_lua::backend::{
    BValue, Backend, CallResult, Obj, ReferenceChange, ReferenceHit, ReferenceOptions,
    ReferenceReport, ValueRef,
};
use pndm_lua::services::{FnLogger, Logger, MockServices};
use pndm_lua::LuaHost;

const OLD: Obj = 0x1000;
const NEW: Obj = 0x2000;
const DRINK: Obj = 0x3000;
const OTHER: Obj = 0x4000;
const TEXTURE: Obj = 0x5000;

#[derive(Default)]
struct Mock {
    objects: RefCell<HashMap<Obj, (String, String)>>,
    paths: RefCell<HashMap<String, Obj>>,
    /// `(owner, property, value)` tuples.
    refs: RefCell<Vec<(Obj, String, Obj)>>,
    texture: RefCell<Option<Obj>>,
    texture_error: RefCell<Option<String>>,
    imported: RefCell<Vec<String>>,
}

impl Mock {
    fn new() -> Self {
        let mock = Self::default();
        mock.add(OLD, "T_Old", "Texture2D");
        mock.add(NEW, "T_New", "Texture2D");
        mock.add(DRINK, "DA_Hellmouth", "BCS_DrinkDataAsset");
        mock.add(OTHER, "DA_Other", "OtherAsset");
        mock.add(TEXTURE, "T_Imported", "Texture2D");
        mock.paths
            .borrow_mut()
            .insert("/Game/Tex/T_Old.T_Old".to_string(), OLD);
        mock.paths
            .borrow_mut()
            .insert("/Game/Tex/T_New.T_New".to_string(), NEW);
        mock.refs
            .borrow_mut()
            .push((DRINK, "Icon".to_string(), OLD));
        mock.refs
            .borrow_mut()
            .push((OTHER, "Icon".to_string(), OLD));
        *mock.texture.borrow_mut() = Some(TEXTURE);
        mock
    }

    fn add(&self, object: Obj, name: &str, class_name: &str) {
        self.objects
            .borrow_mut()
            .insert(object, (name.to_string(), class_name.to_string()));
    }

    fn class_filter_matches(&self, object: Obj, filter: &[String]) -> bool {
        if filter.is_empty() {
            return true;
        }
        let objects = self.objects.borrow();
        let Some((_, class_name)) = objects.get(&object) else {
            return false;
        };
        filter.iter().any(|name| name == class_name)
    }
}

impl Backend for Mock {
    fn capture(&self, object: usize) -> Result<pndm_lua::Handle, String> {
        Ok(std::rc::Rc::new(move || Ok(object)))
    }

    fn is_valid(&self, object: Obj) -> bool {
        self.objects.borrow().contains_key(&object)
    }

    fn full_name(&self, object: Obj) -> Option<String> {
        self.objects
            .borrow()
            .get(&object)
            .map(|(name, class)| format!("{class} /Game/{name}.{name}"))
    }

    fn name(&self, object: Obj) -> Option<String> {
        self.objects
            .borrow()
            .get(&object)
            .map(|(name, _)| name.clone())
    }

    fn class(&self, _object: Obj) -> Option<Obj> {
        None
    }

    fn outer(&self, _object: Obj) -> Option<Obj> {
        None
    }

    fn class_name(&self, object: Obj) -> Option<String> {
        self.objects
            .borrow()
            .get(&object)
            .map(|(_, class)| class.clone())
    }

    fn find_object(&self, path: &str) -> Option<Obj> {
        self.paths.borrow().get(path).copied()
    }

    fn find_first_of(&self, _class_name: &str) -> Option<Obj> {
        None
    }

    fn find_all_of(&self, _class_name: &str) -> Vec<Obj> {
        Vec::new()
    }

    fn find_object_args(&self, _class: Option<Obj>, _name: &str) -> Option<Obj> {
        None
    }

    fn read_ref(&self, reference: &ValueRef) -> Result<BValue, String> {
        match reference {
            ValueRef::Property { object, name } => self
                .refs
                .borrow()
                .iter()
                .find(|(owner, property, _)| owner == object && property == name)
                .map(|(_, _, value)| BValue::Object(*value))
                .ok_or_else(|| format!("no property {name}")),
            _ => Err("not a property".to_string()),
        }
    }

    fn write_ref(&self, reference: &ValueRef, value: &BValue) -> Result<(), String> {
        let ValueRef::Property { object, name } = reference else {
            return Err("not a property".to_string());
        };
        let BValue::Object(value) = value else {
            return Err("not an object".to_string());
        };
        let mut refs = self.refs.borrow_mut();
        let Some((_, _, slot)) = refs
            .iter_mut()
            .find(|(owner, property, _)| owner == object && property == name)
        else {
            return Err(format!("no property {name}"));
        };
        *slot = *value;
        Ok(())
    }

    fn array_len(&self, _reference: &ValueRef) -> Result<u32, String> {
        Err("not an array".to_string())
    }

    fn array_get(&self, _reference: &ValueRef, _index: u32) -> Result<BValue, String> {
        Err("not an array".to_string())
    }

    fn array_set(&self, _reference: &ValueRef, _index: u32, _value: &BValue) -> Result<(), String> {
        Err("not an array".to_string())
    }

    fn call(&self, _object: Obj, _function: &str, _args: &[BValue]) -> Result<CallResult, String> {
        Err("no functions".to_string())
    }

    fn construct(
        &self,
        _class: Obj,
        _outer: Option<Obj>,
        _name: Option<&str>,
        _template: Option<Obj>,
    ) -> Result<Obj, String> {
        Err("not supported".to_string())
    }

    fn find_referencers(&self, object: Obj, max: usize) -> Result<Vec<ReferenceHit>, String> {
        if !self.is_valid(object) {
            return Err("the object is not live".to_string());
        }
        let limit = if max == 0 { 1000 } else { max };
        Ok(self
            .refs
            .borrow()
            .iter()
            .filter(|(_, _, value)| *value == object)
            .take(limit)
            .map(|(owner, property, _)| ReferenceHit {
                object: *owner,
                property: property.clone(),
            })
            .collect())
    }

    fn replace_references(
        &self,
        old: Obj,
        new: Obj,
        options: &ReferenceOptions,
    ) -> Result<ReferenceReport, String> {
        if !self.is_valid(old) || !self.is_valid(new) {
            return Err("both objects must be live".to_string());
        }
        let limit = if options.max == 0 { 1000 } else { options.max };
        let mut report = ReferenceReport::default();
        let mut refs = self.refs.borrow_mut();
        for (owner, property, value) in refs.iter_mut() {
            if report.count >= limit {
                report.truncated = true;
                break;
            }
            if *value != old || !self.class_filter_matches(*owner, &options.class_filter) {
                continue;
            }
            if !options.dry_run {
                *value = new;
            }
            report.count += 1;
            if options.record {
                report.changes.push(ReferenceChange {
                    object: *owner,
                    property: property.clone(),
                    old,
                });
            }
        }
        Ok(report)
    }

    fn restore_references(&self, changes: &[ReferenceChange]) -> Result<usize, String> {
        let mut restored = 0;
        let mut refs = self.refs.borrow_mut();
        for change in changes {
            if let Some((_, _, value)) = refs.iter_mut().find(|(owner, property, _)| {
                *owner == change.object && *property == change.property
            }) {
                *value = change.old;
                restored += 1;
            }
        }
        Ok(restored)
    }

    fn import_texture(&self, path: &str) -> Result<Obj, String> {
        self.imported.borrow_mut().push(path.to_string());
        if let Some(error) = self.texture_error.borrow().clone() {
            return Err(error);
        }
        (*self.texture
            .borrow())
            .ok_or_else(|| "no texture".to_string())
    }
}

struct Fixture {
    host: LuaHost,
}

fn fixture(mock: Mock) -> Fixture {
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(|_line: &str| {}));
    let host = LuaHost::new(Box::new(mock), MockServices::new(), logger).unwrap();
    Fixture { host }
}

impl Fixture {
    fn run(&self, script: &str) {
        self.host
            .run_script(script, "@references")
            .unwrap_or_else(|err| panic!("script failed: {err}"));
    }
}

#[test]
fn replacement_globals_round_trip() {
    let fixture = fixture(Mock::new());
    fixture.run(
        r#"
        local old = StaticFindObject("/Game/Tex/T_Old.T_Old")
        local new = StaticFindObject("/Game/Tex/T_New.T_New")
        assert(old and old:IsValid() and new and new:IsValid())

        local hits = FindReferencers(old, 10)
        assert(#hits == 2, "expected two referencers")
        assert(hits[1].property == "Icon")
        assert(hits[1].object:GetName() == "DA_Hellmouth")
        assert(hits[2].object:GetName() == "DA_Other")

        -- dryRun reports without writing.
        local dry = ReplaceReferences(old, new, {dryRun = true})
        assert(dry == 2)
        assert(#FindReferencers(old, 10) == 2)
        assert(#FindReferencers(new, 10) == 0)

        -- classFilter is a plain string.
        local count, changes = ReplaceReferences(old, new, {
            record = true,
            classFilter = "BCS_DrinkDataAsset",
        })
        assert(count == 1)
        assert(#changes == 1)
        assert(changes.count == 1)
        assert(changes.truncated == false)
        assert(changes[1].property == "Icon")
        assert(changes[1].old:GetName() == "T_Old")
        assert(#FindReferencers(new, 10) == 1)
        assert(#FindReferencers(old, 10) == 1)

        assert(RestoreReferences(changes) == 1)
        assert(#FindReferencers(old, 10) == 2)
        assert(#FindReferencers(new, 10) == 0)

        -- classFilter as a list and max apply.
        local limited = ReplaceReferences(old, new, {
            dryRun = true,
            max = 1,
            classFilter = {"BCS_DrinkDataAsset", "OtherAsset"},
        })
        assert(limited == 1)
        "#,
    );
}

#[test]
fn find_referencers_rejects_a_non_object() {
    let fixture = fixture(Mock::new());
    fixture.run(
        r#"
        local hits, err = FindReferencers("not an object", 10)
        assert(hits == nil)
        assert(type(err) == "string" and err:find("UObject"))
        "#,
    );
}

#[test]
fn import_texture_returns_a_rooted_object_or_an_error() {
    let fixture = fixture(Mock::new());
    fixture.run(
        r#"
        local texture = ImportTexture("art/icon.png")
        assert(texture and texture:IsValid())
        assert(texture:GetName() == "T_Imported")
        "#,
    );
}

#[test]
fn import_texture_fails_soft() {
    let mock = Mock::new();
    *mock.texture_error.borrow_mut() = Some("not an image".to_string());
    let fixture = fixture(mock);
    fixture.run(
        r#"
        local texture, err = ImportTexture("art/icon.txt")
        assert(texture == nil)
        assert(err == "not an image")
        "#,
    );
    fixture.run(
        r#"
        local texture, err = ImportTexture(42)
        assert(texture == nil)
        assert(type(err) == "string" and err:find("path"))
        "#,
    );
}

#[test]
fn restore_references_rejects_a_bad_table() {
    let fixture = fixture(Mock::new());
    fixture.run(
        r#"
        local count, err = RestoreReferences({ { property = "Icon" } })
        assert(count == nil)
        assert(type(err) == "string" and err:find("object"))
        "#,
    );
}

#[test]
fn refresh_localize_text_data_validates_argument_and_calls_backend() {
    let fixture = fixture(Mock::new());
    fixture.run(
        r#"
        local ok, err = RefreshLocalizeTextData("not an object")
        assert(ok == nil)
        assert(type(err) == "string" and err:find("LocalizeTextData"))
        local old = StaticFindObject("/Game/Tex/T_Old.T_Old")
        local ok2, err2 = RefreshLocalizeTextData(old)
        assert(ok2 == nil)
        assert(type(err2) == "string" and err2:find("not supported"))
        "#,
    );
}
