//! Tests for the reflection-dump / debug globals with an in-memory backend.

use std::cell::{Cell, RefCell};
use std::sync::Arc;

use pndm_lua::backend::{BValue, Backend, CallResult, DumpSummary, Obj, ValueRef};
use pndm_lua::services::{MockServices, NullLogger};
use pndm_lua::LuaHost;

const OBJECT: Obj = 0x20;

#[derive(Default)]
struct DumpMock {
    dumps: RefCell<Vec<(String, Option<String>)>>,
    fail: Cell<bool>,
}

impl Backend for DumpMock {
    fn capture(&self, object: usize) -> Result<pndm_lua::Handle, String> {
        Ok(std::rc::Rc::new(move || Ok(object)))
    }

    fn full_name(&self, object: Obj) -> Option<String> {
        (object == OBJECT).then(|| "BCS_DrinkDataAsset /Game/X.X".to_string())
    }

    fn name(&self, object: Obj) -> Option<String> {
        (object == OBJECT).then(|| "X".to_string())
    }

    fn class(&self, object: Obj) -> Option<Obj> {
        (object == OBJECT).then_some(0x30)
    }

    fn outer(&self, _object: Obj) -> Option<Obj> {
        None
    }

    fn find_object(&self, path: &str) -> Option<Obj> {
        (path == "/Game/X").then_some(OBJECT)
    }

    fn find_first_of(&self, _class_name: &str) -> Option<Obj> {
        Some(OBJECT)
    }

    fn find_all_of(&self, _class_name: &str) -> Vec<Obj> {
        vec![OBJECT]
    }

    fn find_object_args(&self, _class: Option<Obj>, _name: &str) -> Option<Obj> {
        Some(OBJECT)
    }

    fn read_ref(&self, _reference: &ValueRef) -> Result<BValue, String> {
        Err("not implemented".to_string())
    }

    fn write_ref(&self, _reference: &ValueRef, _value: &BValue) -> Result<(), String> {
        Err("not implemented".to_string())
    }

    fn array_len(&self, _reference: &ValueRef) -> Result<u32, String> {
        Err("not implemented".to_string())
    }

    fn array_get(&self, _reference: &ValueRef, _index: u32) -> Result<BValue, String> {
        Err("not implemented".to_string())
    }

    fn array_set(&self, _reference: &ValueRef, _index: u32, _value: &BValue) -> Result<(), String> {
        Err("not implemented".to_string())
    }

    fn call(&self, _object: Obj, _function: &str, _args: &[BValue]) -> Result<CallResult, String> {
        Err("not implemented".to_string())
    }

    fn construct(
        &self,
        _class: Obj,
        _outer: Option<Obj>,
        _name: Option<&str>,
        _template: Option<Obj>,
    ) -> Result<Obj, String> {
        Err("not implemented".to_string())
    }

    fn dump_reflection(&self, out_dir: &str, filter: Option<&str>) -> Result<DumpSummary, String> {
        self.dumps
            .borrow_mut()
            .push((out_dir.to_string(), filter.map(str::to_string)));
        if self.fail.get() {
            return Err("boom".to_string());
        }
        Ok(DumpSummary {
            packages: 2,
            classes: 3,
            structs: 4,
            enums: 5,
            files: vec![format!("{out_dir}/Script_Bacchus.json")],
            usmap: Some(format!("{out_dir}/reflection.usmap")),
        })
    }

    fn inspect_object(&self, object: Obj, depth: usize) -> Result<String, String> {
        if object != OBJECT {
            return Err("invalid object".to_string());
        }
        Ok(format!(
            "BCS_DrinkDataAsset /Game/X.X depth={depth}\n  Alcohol @0x30 = 5"
        ))
    }

    fn object_functions(&self, object: Obj) -> Vec<String> {
        if object == OBJECT {
            vec!["GetCoin".to_string(), "SetCoin".to_string()]
        } else {
            Vec::new()
        }
    }
}

fn host(mock: DumpMock) -> LuaHost {
    LuaHost::new(Box::new(mock), MockServices::new(), Arc::new(NullLogger)).expect("host")
}

#[test]
fn dump_reflection_global_returns_the_native_summary() {
    let host = host(DumpMock::default());
    host.run_script(
        r#"
        local summary, err = DumpReflection("/tmp/out", "/Script/Bacchus")
        assert(err == nil, tostring(err))
        assert(summary.packages == 2)
        assert(summary.classes == 3)
        assert(summary.structs == 4)
        assert(summary.enums == 5)
        assert(summary.files[1] == "/tmp/out/Script_Bacchus.json")
        assert(summary.usmap == "/tmp/out/reflection.usmap")
        local no_filter = DumpReflection("/tmp/out")
        assert(no_filter.packages == 2)
        assert(DumpReflection(5) == nil)
        "#,
        "@dump",
    )
    .unwrap();
}

#[test]
fn dump_reflection_backend_errors_are_reported_not_thrown() {
    let host = host(DumpMock {
        fail: Cell::new(true),
        ..DumpMock::default()
    });
    host.run_script(
        r#"
        local summary, err = DumpReflection("/tmp/out")
        assert(summary == nil)
        assert(err == "boom", tostring(err))
        "#,
        "@dump-error",
    )
    .unwrap();
}

#[test]
fn inspect_and_function_globals_work_on_objects() {
    let host = host(DumpMock::default());
    host.run_script(
        r#"
        local object = StaticFindObject("/Game/X")
        assert(object ~= nil)
        local text, err = InspectObject(object, 99)
        assert(err == nil, tostring(err))
        assert(text:find("depth=8", 1, true), text)
        assert(text:find("Alcohol", 1, true), text)
        local functions = GetObjectFunctions(object)
        assert(#functions == 2)
        assert(functions[1] == "GetCoin")
        assert(functions[2] == "SetCoin")
        local missing = InspectObject(nil)
        assert(missing == nil)
        assert(#GetObjectFunctions(nil) == 0)
        "#,
        "@inspect",
    )
    .unwrap();
}
