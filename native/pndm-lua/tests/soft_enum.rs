//! Soft-object properties and enum helpers through the Lua host.
//!
//! A tiny in-memory backend keeps this file independent from the large
//! compatibility mock.  It covers the userdata surface (`:ToString()`,
//! `:Get()`, `:Load()`), array/map elements and the native `GetEnum` global.

use std::cell::RefCell;
use std::collections::HashMap;

use pndm_lua::backend::{BValue, Backend, CallResult, Obj, ValueRef};
use pndm_lua::services::{FnLogger, Logger, MockServices};
use pndm_lua::LuaHost;

const DRINK: Obj = 0x20;
const PROGRESS: Obj = 0x40;

enum Container {
    Array(Vec<BValue>),
    Map(Vec<(BValue, BValue)>),
}

impl Container {
    fn marker(&self) -> BValue {
        match self {
            Container::Array(_) => BValue::ArrayRef,
            Container::Map(_) => BValue::MapRef,
        }
    }
}

#[derive(Default)]
struct Mock {
    props: RefCell<HashMap<(Obj, String), BValue>>,
    containers: RefCell<Vec<(ValueRef, Container)>>,
    find: RefCell<HashMap<String, Obj>>,
    first: RefCell<HashMap<String, Obj>>,
    enums: RefCell<HashMap<String, Vec<(String, i64)>>>,
}

impl Mock {
    fn prop(mut self, object: Obj, name: &str, value: BValue) -> Self {
        self.props
            .get_mut()
            .insert((object, name.to_string()), value);
        self
    }

    fn container(mut self, reference: ValueRef, container: Container) -> Self {
        self.containers.get_mut().push((reference, container));
        self
    }

    fn find_as(mut self, path: &str, object: Obj) -> Self {
        self.find.get_mut().insert(path.to_string(), object);
        self
    }

    fn first_of(mut self, class_name: &str, object: Obj) -> Self {
        self.first.get_mut().insert(class_name.to_string(), object);
        self
    }

    fn enum_entries(mut self, name: &str, entries: &[(&str, i64)]) -> Self {
        self.enums.get_mut().insert(
            name.to_string(),
            entries
                .iter()
                .map(|(entry, value)| (entry.to_string(), *value))
                .collect(),
        );
        self
    }

    fn container_value(&self, reference: &ValueRef) -> Option<Container> {
        self.containers
            .borrow()
            .iter()
            .find(|(candidate, _)| candidate == reference)
            .map(|(_, container)| match container {
                Container::Array(items) => Container::Array(items.clone()),
                Container::Map(entries) => Container::Map(entries.clone()),
            })
    }
}

impl Backend for Mock {
    fn capture(&self, object: usize) -> Result<pndm_lua::Handle, String> {
        Ok(std::rc::Rc::new(move || Ok(object)))
    }

    fn full_name(&self, object: Obj) -> Option<String> {
        Some(match object {
            DRINK => "BCS_DrinkDataAsset /Game/Drinks/DA_Mojito.DA_Mojito".to_string(),
            _ => format!("UObject@{object:#x}"),
        })
    }

    fn name(&self, object: Obj) -> Option<String> {
        Some(match object {
            DRINK => "DA_Mojito".to_string(),
            PROGRESS => "PlayerProgressSubsystem".to_string(),
            _ => format!("Object{object:#x}"),
        })
    }

    fn class(&self, _object: Obj) -> Option<Obj> {
        Some(0)
    }

    fn outer(&self, _object: Obj) -> Option<Obj> {
        Some(0)
    }

    fn class_name(&self, object: Obj) -> Option<String> {
        Some(match object {
            DRINK => "BCS_DrinkDataAsset".to_string(),
            _ => "UObject".to_string(),
        })
    }

    fn find_object(&self, path: &str) -> Option<Obj> {
        self.find.borrow().get(path).copied()
    }

    fn find_first_of(&self, class_name: &str) -> Option<Obj> {
        self.first.borrow().get(class_name).copied()
    }

    fn find_all_of(&self, _class_name: &str) -> Vec<Obj> {
        Vec::new()
    }

    fn find_object_args(&self, _class: Option<Obj>, _name: &str) -> Option<Obj> {
        None
    }

    fn enum_entries(&self, name: &str) -> Option<Vec<(String, i64)>> {
        self.enums.borrow().get(name).cloned()
    }

    fn read_ref(&self, reference: &ValueRef) -> Result<BValue, String> {
        if let Some(marker) = self
            .containers
            .borrow()
            .iter()
            .find(|(candidate, _)| candidate == reference)
            .map(|(_, container)| container.marker())
        {
            return Ok(marker);
        }
        match reference {
            ValueRef::Property { object, name } => self
                .props
                .borrow()
                .get(&(*object, name.clone()))
                .cloned()
                .ok_or_else(|| format!("no property {name}")),
            ValueRef::Element { base, index } => self.array_get(base, *index),
            ValueRef::MapValue { base, index } => self
                .map_entries(base)?
                .get(*index as usize)
                .map(|(_, value)| value.clone())
                .ok_or_else(|| format!("map value {index} out of bounds")),
            _ => Err("unsupported reference".to_string()),
        }
    }

    fn write_ref(&self, reference: &ValueRef, value: &BValue) -> Result<(), String> {
        match reference {
            ValueRef::Property { object, name } => {
                self.props
                    .borrow_mut()
                    .insert((*object, name.clone()), value.clone());
                Ok(())
            }
            ValueRef::Element { .. } => self.array_set(reference, element_index(reference)?, value),
            _ => Err("cannot write a composite reference".to_string()),
        }
    }

    fn array_len(&self, reference: &ValueRef) -> Result<u32, String> {
        match self.container_value(reference) {
            Some(Container::Array(items)) => Ok(items.len() as u32),
            _ => Err("not an array".to_string()),
        }
    }

    fn array_get(&self, reference: &ValueRef, index: u32) -> Result<BValue, String> {
        match self.container_value(reference) {
            Some(Container::Array(items)) => items
                .get(index as usize)
                .cloned()
                .ok_or_else(|| format!("array index {index} out of bounds")),
            _ => Err("not an array".to_string()),
        }
    }

    fn array_set(&self, reference: &ValueRef, index: u32, value: &BValue) -> Result<(), String> {
        let mut containers = self.containers.borrow_mut();
        if let Some((_, Container::Array(items))) = containers
            .iter_mut()
            .find(|(candidate, _)| candidate == reference)
        {
            if let Some(slot) = items.get_mut(index as usize) {
                *slot = value.clone();
                return Ok(());
            }
            return Err(format!("array index {index} out of bounds"));
        }
        Err("not an array".to_string())
    }

    fn array_push(&self, reference: &ValueRef, value: &BValue) -> Result<(), String> {
        let mut containers = self.containers.borrow_mut();
        if let Some((_, Container::Array(items))) = containers
            .iter_mut()
            .find(|(candidate, _)| candidate == reference)
        {
            items.push(value.clone());
            return Ok(());
        }
        Err("not an array".to_string())
    }

    fn map_len(&self, reference: &ValueRef) -> Result<u32, String> {
        match self.container_value(reference) {
            Some(Container::Map(entries)) => Ok(entries.len() as u32),
            _ => Err("not a map".to_string()),
        }
    }

    fn map_entries(&self, reference: &ValueRef) -> Result<Vec<(BValue, BValue)>, String> {
        match self.container_value(reference) {
            Some(Container::Map(entries)) => Ok(entries),
            _ => Err("not a map".to_string()),
        }
    }

    fn map_find(
        &self,
        reference: &ValueRef,
        key: &BValue,
    ) -> Result<Option<(u32, BValue)>, String> {
        match self.container_value(reference) {
            Some(Container::Map(entries)) => Ok(entries
                .into_iter()
                .enumerate()
                .find(|(_, (candidate, _))| candidate == key)
                .map(|(index, (_, value))| (index as u32, value))),
            _ => Err("not a map".to_string()),
        }
    }

    fn map_add(&self, reference: &ValueRef, key: &BValue, value: &BValue) -> Result<(), String> {
        let mut containers = self.containers.borrow_mut();
        if let Some((_, Container::Map(entries))) = containers
            .iter_mut()
            .find(|(candidate, _)| candidate == reference)
        {
            if let Some((_, slot)) = entries.iter_mut().find(|(candidate, _)| candidate == key) {
                *slot = value.clone();
            } else {
                entries.push((key.clone(), value.clone()));
            }
            return Ok(());
        }
        Err("not a map".to_string())
    }

    fn call(&self, _object: Obj, function: &str, _args: &[BValue]) -> Result<CallResult, String> {
        Err(format!("unexpected call to {function}"))
    }

    fn construct(
        &self,
        _class: Obj,
        _outer: Option<Obj>,
        _name: Option<&str>,
        _template: Option<Obj>,
    ) -> Result<Obj, String> {
        Err("unexpected construct".to_string())
    }
}

fn element_index(reference: &ValueRef) -> Result<u32, String> {
    match reference {
        ValueRef::Element { index, .. } => Ok(*index),
        _ => Err("not an element".to_string()),
    }
}

fn fixture() -> LuaHost {
    let mock = Mock::default()
        .prop(
            DRINK,
            "Icon",
            BValue::SoftObject("/Game/Textures/Icon.Icon".to_string()),
        )
        .prop(DRINK, "EmptyIcon", BValue::SoftObject(String::new()))
        .container(
            ValueRef::property(PROGRESS, "Icons"),
            Container::Array(vec![
                BValue::SoftObject("/Game/Textures/One.One".to_string()),
                BValue::SoftObject("/Game/Textures/Two.Two".to_string()),
            ]),
        )
        .container(
            ValueRef::property(PROGRESS, "IconMap"),
            Container::Map(vec![(
                BValue::Str("one".to_string()),
                BValue::SoftObject("/Game/Textures/MapIcon.MapIcon".to_string()),
            )]),
        )
        .find_as("/Game/Drinks/DA_Mojito.DA_Mojito", DRINK)
        .find_as("/Game/Textures/Icon.Icon", DRINK)
        .first_of("BCS_PlayerProgressSubsystem", PROGRESS)
        .enum_entries(
            "EBCS_SearchModeInteractPointID",
            &[("None", 0), ("BookPile", 1), ("WallMirror", 3), ("_MAX", 4)],
        );
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(|_| {}));
    LuaHost::new(Box::new(mock), MockServices::new(), logger).expect("host")
}

use std::sync::Arc;

fn run(script: &str) {
    fixture()
        .run_script(script, "@soft_enum")
        .unwrap_or_else(|error| panic!("script failed: {error}"));
}

#[test]
fn soft_property_userdata_exposes_path_get_and_load() {
    run(r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        local icon = d.Icon
        assert(type(icon) == "userdata")
        assert(icon:ToString() == "/Game/Textures/Icon.Icon")
        assert(tostring(icon) == "/Game/Textures/Icon.Icon")
        assert(icon:GetPathName() == "/Game/Textures/Icon.Icon")
        assert(icon:IsNull() == false)
        assert(icon:Get():GetAddress() == 0x20)
        assert(icon:Load():GetAddress() == 0x20)
        assert(d.EmptyIcon == nil)

        -- A plain path string and a soft userdata are both accepted.
        d.Icon = "/Game/Textures/Icon.Icon"
        assert(d.Icon:ToString() == "/Game/Textures/Icon.Icon")
        d.Icon = icon
        assert(d.Icon:ToString() == "/Game/Textures/Icon.Icon")
        d.Icon = nil
        assert(d.Icon == nil)
        "#);
}

#[test]
fn soft_array_and_map_elements_share_the_userdata_type() {
    run(r#"
        local p = FindFirstOf("BCS_PlayerProgressSubsystem")
        local icons = p.Icons
        assert(icons:GetArrayNum() == 2)
        assert(icons[1]:ToString() == "/Game/Textures/One.One")
        icons[2] = "/Game/Textures/Three.Three"
        assert(icons[2]:ToString() == "/Game/Textures/Three.Three")
        icons:Add("/Game/Textures/Four.Four")
        assert(icons:GetArrayNum() == 3)
        assert(icons[3]:ToString() == "/Game/Textures/Four.Four")

        local map = p.IconMap
        assert(map:Find("one"):get():ToString() == "/Game/Textures/MapIcon.MapIcon")
        map:Add("two", icons[1])
        assert(map:Find("two"):get():ToString() == "/Game/Textures/One.One")
        "#);
}

#[test]
fn get_enum_returns_forward_and_reverse_tables() {
    run(r#"
        assert(type(GetEnum) == "function")
        local e = GetEnum("EBCS_SearchModeInteractPointID")
        assert(type(e) == "table")
        assert(e.WallMirror == 3)
        assert(e.BookPile == 1)
        assert(e[3] == "WallMirror")
        assert(e[0] == "None")
        assert(e._MAX == 4)
        assert(e[4] == "_MAX")
        local missing, err = GetEnum("EBCS_Missing")
        assert(missing == nil)
        assert(type(err) == "string" and err:find("unknown enum") ~= nil)
        "#);
}
