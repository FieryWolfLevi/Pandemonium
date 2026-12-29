//! End-to-end tests for the standard scripting Lua surface.
//!
//! Everything here runs on a single test thread with an in-memory reflection
//! backend, so the same semantics the game needs are covered without the game.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};

use pndm_common::LoaderPaths;
use pndm_lua::backend::{BValue, Backend, CallResult, HookParamAccess, Obj, ParamInfo, ValueRef};
use pndm_lua::mods::Discovery;
use pndm_lua::services::{FnLogger, Logger, MockServices, Services};
use pndm_lua::{
    discover, dispatch_delay, dispatch_delegate, dispatch_hook, dispatch_job, dispatch_loop,
    dispatch_notify, install, is_active, pump_net, shutdown, start, Bridge, Bus, DiscoverResult,
    LuaHost, MockAudio, MockNet, NetEvent, NetMessage,
};

const DRINK: Obj = 0x20;
const CLASS_DRINK: Obj = 0x30;
const OUTER: Obj = 0x10;
const PROGRESS: Obj = 0x40;
const INVALID: Obj = 0x99;

// ---------------------------------------------------------------------------
// In-memory reflection backend
// ---------------------------------------------------------------------------

struct MockObject {
    name: String,
    full_name: String,
    class: Obj,
    class_name: String,
    outer: Obj,
    valid: bool,
}

enum Container {
    Array(Vec<BValue>),
    Struct(Vec<(String, BValue)>),
    Map(Vec<(BValue, BValue)>),
    Set(Vec<BValue>),
}

impl Container {
    fn marker(&self) -> BValue {
        match self {
            Container::Array(_) => BValue::ArrayRef,
            Container::Struct(_) => BValue::StructRef,
            Container::Map(_) => BValue::MapRef,
            Container::Set(_) => BValue::SetRef,
        }
    }
}

type ConstructCall = (Obj, Option<Obj>, Option<String>, Option<Obj>);

#[derive(Clone, Copy, Default)]
struct TriggerState {
    notify: Option<u64>,
    hook: Option<u64>,
    armed: bool,
}

struct TriggerServices {
    inner: MockServices,
    ids: std::rc::Rc<RefCell<TriggerState>>,
}

impl Services for TriggerServices {
    fn execute_in_game_thread(&self, callback: u64) {
        self.inner.execute_in_game_thread(callback);
    }
    fn execute_with_delay(&self, ms: u64, callback: u64) {
        self.inner.execute_with_delay(ms, callback);
    }
    fn loop_async(&self, ms: u64, callback: u64) {
        self.inner.loop_async(ms, callback);
    }
    fn register_hook(
        &self,
        path: &str,
        pre: Option<u64>,
        post: Option<u64>,
    ) -> Result<(u64, u64), String> {
        let ids = self.inner.register_hook(path, pre, post)?;
        let mut state = self.ids.borrow_mut();
        if ids.0 != 0 {
            state.hook = Some(ids.0);
        }
        state.armed = state.notify.is_some() && state.hook.is_some();
        Ok(ids)
    }
    fn unregister_hook(&self, id: u64) -> bool {
        self.inner.unregister_hook(id)
    }
    fn register_notify(&self, class_path: &str, callback: u64) -> Result<u64, String> {
        let id = self.inner.register_notify(class_path, callback)?;
        let mut state = self.ids.borrow_mut();
        state.notify = Some(id);
        state.armed = state.notify.is_some() && state.hook.is_some();
        Ok(id)
    }
    fn unregister_notify(&self, id: u64) -> bool {
        self.inner.unregister_notify(id)
    }
    fn register_key(&self, key: &str, modifiers: &[String], callback: u64) -> Result<u64, String> {
        self.inner.register_key(key, modifiers, callback)
    }
    fn unregister_key(&self, id: u64) -> bool {
        self.inner.unregister_key(id)
    }
    fn is_key_registered(&self, key: &str, modifiers: &[String]) -> bool {
        self.inner.is_key_registered(key, modifiers)
    }
}

struct TriggerHook {
    object: Obj,
}

impl HookParamAccess for TriggerHook {
    fn object(&self) -> Obj {
        self.object
    }
    fn params(&self) -> Vec<(ParamInfo, BValue)> {
        Vec::new()
    }
    fn write_param(&self, _index: usize, _value: &BValue) -> Result<(), String> {
        Ok(())
    }
    fn skip_original(&self) {}
}

type DelegateCalls = HashMap<(Obj, String), Vec<(u64, u64)>>;
type SpawnedObjects = Arc<Mutex<Vec<(Obj, Option<Obj>)>>>;

#[derive(Default)]
struct Mock {
    generation: std::rc::Rc<Cell<u32>>,
    fail_map_read: std::rc::Rc<Cell<bool>>,
    objects: RefCell<HashMap<Obj, MockObject>>,
    props: RefCell<HashMap<(Obj, String), BValue>>,
    live: RefCell<Vec<(ValueRef, BValue)>>,
    containers: RefCell<Vec<(ValueRef, Container)>>,
    funcs: RefCell<HashMap<(Obj, String), CallResult>>,
    arities: RefCell<HashMap<(Obj, String), usize>>,
    statics: RefCell<HashSet<(Obj, String)>>,
    calls: RefCell<Vec<(Obj, String, Vec<BValue>)>>,
    find: RefCell<HashMap<String, Obj>>,
    classes: RefCell<HashMap<String, Vec<Obj>>>,
    first: RefCell<HashMap<String, Obj>>,
    constructed: Arc<Mutex<Vec<ConstructCall>>>,
    delegates: RefCell<DelegateCalls>,
    delegate_handles: RefCell<HashMap<u64, (Obj, String, u64)>>,
    next_delegate: Cell<u64>,
    reject_delegate_removal: std::rc::Rc<Cell<bool>>,
    delegate_events: Arc<Mutex<Vec<(u64, u64)>>>,
    spawned: SpawnedObjects,
    ignored_names: Arc<Mutex<Vec<String>>>,
    spawn_available: Cell<bool>,
    debug: Cell<bool>,
    trigger: std::rc::Rc<RefCell<TriggerState>>,
    next: Cell<Obj>,
}

impl Mock {
    fn new() -> Self {
        Self {
            next: Cell::new(0x1000),
            next_delegate: Cell::new(1),
            trigger: std::rc::Rc::new(RefCell::new(TriggerState::default())),
            ..Self::default()
        }
    }

    fn add(&mut self, id: Obj, name: &str, class: Obj, class_name: &str, outer: Obj) {
        self.add_full(id, name, class, class_name, outer, None);
    }

    fn add_full(
        &mut self,
        id: Obj,
        name: &str,
        class: Obj,
        class_name: &str,
        outer: Obj,
        full_name: Option<&str>,
    ) {
        self.objects.get_mut().insert(
            id,
            MockObject {
                name: name.to_string(),
                full_name: full_name
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("{class_name} /Game/{name}.{name}")),
                class,
                class_name: class_name.to_string(),
                outer,
                valid: true,
            },
        );
    }

    fn mark_invalid(&mut self, id: Obj) {
        if let Some(object) = self.objects.get_mut().get_mut(&id) {
            object.valid = false;
        }
    }

    fn prop(mut self, object: Obj, name: &str, value: BValue) -> Self {
        self.props
            .get_mut()
            .insert((object, name.to_string()), value);
        self
    }

    fn container(mut self, reference: ValueRef, container: Container) -> Self {
        let containers = self.containers.get_mut();
        containers.retain(|(existing, _)| existing != &reference);
        containers.push((reference, container));
        self
    }

    fn function(mut self, object: Obj, name: &str, result: CallResult) -> Self {
        self.funcs
            .get_mut()
            .insert((object, name.to_string()), result);
        self
    }

    /// Register a function and enforce that the Lua layer supplied exactly
    /// `arity` arguments after dropping any colon receiver.
    fn function_n(mut self, object: Obj, name: &str, arity: usize, result: CallResult) -> Self {
        self.funcs
            .get_mut()
            .insert((object, name.to_string()), result);
        self.arities
            .get_mut()
            .insert((object, name.to_string()), arity);
        self
    }

    fn static_function_n(self, object: Obj, name: &str, arity: usize, result: CallResult) -> Self {
        let this = self.function_n(object, name, arity, result);
        this.statics.borrow_mut().insert((object, name.to_string()));
        this
    }

    fn find_as(mut self, path: &str, object: Obj) -> Self {
        self.find.get_mut().insert(path.to_string(), object);
        self
    }

    fn class_of(mut self, class_name: &str, objects: Vec<Obj>) -> Self {
        self.first
            .get_mut()
            .insert(class_name.to_string(), objects[0]);
        self.classes
            .get_mut()
            .insert(class_name.to_string(), objects);
        self
    }

    fn container_value(&self, reference: &ValueRef) -> Option<Container> {
        // Containers are returned by reference in the real backend; the tests
        // only need a copy of the current contents.
        self.containers
            .borrow()
            .iter()
            .find(|(candidate, _)| candidate == reference)
            .map(|(_, container)| match container {
                Container::Array(items) => Container::Array(items.clone()),
                Container::Struct(fields) => Container::Struct(fields.clone()),
                Container::Map(entries) => Container::Map(entries.clone()),
                Container::Set(items) => Container::Set(items.clone()),
            })
    }
}

impl Backend for Mock {
    fn capture(&self, object: usize) -> Result<pndm_lua::Handle, String> {
        let generation = self.generation.clone();
        let original = generation.get();
        Ok(std::rc::Rc::new(move || {
            if generation.get() == original && original != u32::MAX {
                Ok(object)
            } else {
                Err("stale UObject".into())
            }
        }))
    }

    fn is_valid(&self, object: Obj) -> bool {
        self.objects
            .borrow()
            .get(&object)
            .is_some_and(|object| object.valid)
    }

    fn full_name(&self, object: Obj) -> Option<String> {
        self.objects
            .borrow()
            .get(&object)
            .map(|object| object.full_name.clone())
    }

    fn name(&self, object: Obj) -> Option<String> {
        self.objects
            .borrow()
            .get(&object)
            .map(|object| object.name.clone())
    }

    fn class(&self, object: Obj) -> Option<Obj> {
        self.objects
            .borrow()
            .get(&object)
            .map(|object| object.class)
    }

    fn outer(&self, object: Obj) -> Option<Obj> {
        self.objects
            .borrow()
            .get(&object)
            .map(|object| object.outer)
    }

    fn class_name(&self, object: Obj) -> Option<String> {
        self.objects
            .borrow()
            .get(&object)
            .map(|object| object.class_name.clone())
    }

    fn is_a(&self, object: Obj, class_name: &str) -> bool {
        let objects = self.objects.borrow();
        let Some(object) = objects.get(&object) else {
            return false;
        };
        if object.class_name == class_name {
            return true;
        }
        let mut class = object.class;
        for _ in 0..16 {
            match objects.get(&class) {
                Some(current) if current.class_name == class_name => return true,
                Some(current) if current.class != 0 => class = current.class,
                _ => break,
            }
        }
        false
    }

    fn find_object(&self, path: &str) -> Option<Obj> {
        self.find.borrow().get(path).copied()
    }

    fn find_first_of(&self, class_name: &str) -> Option<Obj> {
        self.first.borrow().get(class_name).copied()
    }

    fn find_all_of(&self, class_name: &str) -> Vec<Obj> {
        self.classes
            .borrow()
            .get(class_name)
            .cloned()
            .unwrap_or_default()
    }

    fn find_object_args(&self, class: Option<Obj>, name: &str) -> Option<Obj> {
        self.objects.borrow().iter().find_map(|(id, object)| {
            if object.name != name {
                return None;
            }
            if class.is_some_and(|class| object.class != class) {
                return None;
            }
            Some(*id)
        })
    }

    fn read_ref(&self, reference: &ValueRef) -> Result<BValue, String> {
        if self.fail_map_read.get() && matches!(reference, ValueRef::MapValue { .. }) {
            return Err("map slot disappeared".into());
        }
        if let Some(value) = self
            .live
            .borrow()
            .iter()
            .find(|(candidate, _)| candidate == reference)
            .map(|(_, value)| value.clone())
        {
            return Ok(value);
        }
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
                .ok_or_else(|| format!("no property {name} on {object:#x}")),
            ValueRef::Field { base, name } => {
                if let Some(Container::Struct(fields)) = self.container_value(base) {
                    if let Some((_, value)) = fields.iter().find(|(field, _)| field == name) {
                        return Ok(value.clone());
                    }
                }
                Err(format!("no field {name}"))
            }
            ValueRef::Element { base, index } => self.array_get(base, *index),
            ValueRef::MapKey { base, index } => self
                .map_entries(base)?
                .get(*index as usize)
                .map(|(key, _)| key.clone())
                .ok_or_else(|| format!("map key {index} out of bounds")),
            ValueRef::MapValue { base, index } => self
                .map_entries(base)?
                .get(*index as usize)
                .map(|(_, value)| value.clone())
                .ok_or_else(|| format!("map value {index} out of bounds")),
        }
    }

    fn write_ref(&self, reference: &ValueRef, value: &BValue) -> Result<(), String> {
        // Live struct userdata is represented by its source reference so the
        // backend can copy it without a Lua-table round trip.
        if let BValue::StructSource(source) = value {
            let fields = self.struct_fields(source)?;
            return self.write_ref(reference, &BValue::Struct(fields));
        }
        if let Some((_, slot)) = self
            .live
            .borrow_mut()
            .iter_mut()
            .find(|(candidate, _)| candidate == reference)
        {
            *slot = value.clone();
            return Ok(());
        }
        match reference {
            ValueRef::Property { object, name } => {
                if !self.is_valid(*object) {
                    return Err(format!("cannot write {name} on an invalid object"));
                }
                if let BValue::Struct(fields) = value {
                    let mut containers = self.containers.borrow_mut();
                    containers.retain(|(candidate, _)| candidate != reference);
                    containers.push((reference.clone(), Container::Struct(fields.clone())));
                    return Ok(());
                }
                self.props
                    .borrow_mut()
                    .insert((*object, name.clone()), value.clone());
                Ok(())
            }
            ValueRef::Field { base, name } => {
                let mut containers = self.containers.borrow_mut();
                if let Some((_, Container::Struct(fields))) = containers
                    .iter_mut()
                    .find(|(candidate, _)| candidate == base.as_ref())
                {
                    if let Some((_, slot)) = fields.iter_mut().find(|(field, _)| field == name) {
                        *slot = value.clone();
                    } else {
                        fields.push((name.clone(), value.clone()));
                    }
                    return Ok(());
                }
                Err(format!("no field {name}"))
            }
            _ => Err("cannot write a composite reference".to_string()),
        }
    }

    fn struct_fields(&self, reference: &ValueRef) -> Result<Vec<(String, BValue)>, String> {
        if let Some(Container::Struct(fields)) = self.container_value(reference) {
            return Ok(fields);
        }
        match self.read_ref(reference)? {
            BValue::Struct(fields) => Ok(fields),
            _ => Err("not a struct".to_string()),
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

    fn array_remove(&self, reference: &ValueRef, index: u32) -> Result<bool, String> {
        let mut containers = self.containers.borrow_mut();
        if let Some((_, Container::Array(items))) = containers
            .iter_mut()
            .find(|(candidate, _)| candidate == reference)
        {
            if (index as usize) < items.len() {
                items.remove(index as usize);
                return Ok(true);
            }
            return Ok(false);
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

    fn map_remove(&self, reference: &ValueRef, key: &BValue) -> Result<bool, String> {
        let mut containers = self.containers.borrow_mut();
        if let Some((_, Container::Map(entries))) = containers
            .iter_mut()
            .find(|(candidate, _)| candidate == reference)
        {
            let before = entries.len();
            entries.retain(|(candidate, _)| candidate != key);
            return Ok(entries.len() != before);
        }
        Err("not a map".to_string())
    }

    fn set_len(&self, reference: &ValueRef) -> Result<u32, String> {
        match self.container_value(reference) {
            Some(Container::Set(items)) => Ok(items.len() as u32),
            _ => Err("not a set".to_string()),
        }
    }

    fn set_entries(&self, reference: &ValueRef) -> Result<Vec<BValue>, String> {
        match self.container_value(reference) {
            Some(Container::Set(items)) => Ok(items),
            _ => Err("not a set".to_string()),
        }
    }

    fn has_function(&self, object: Obj, name: &str) -> bool {
        self.funcs
            .borrow()
            .contains_key(&(object, name.to_string()))
    }

    fn is_static(&self, object: Obj, name: &str) -> bool {
        self.statics.borrow().contains(&(object, name.to_string()))
    }

    fn delegate_add(&self, reference: &ValueRef, callback: u64) -> Result<u64, String> {
        let ValueRef::Property { object, name } = reference else {
            return Err("delegate is not a property".to_string());
        };
        match self.props.borrow().get(&(*object, name.clone())) {
            Some(BValue::DelegateRef | BValue::MulticastDelegateRef) => {}
            Some(_) => return Err("property is not a script delegate".to_string()),
            None => return Err(format!("no property {name} on {object:#x}")),
        }
        let handle = self.next_delegate.get();
        self.next_delegate.set(handle + 1);
        let key = (*object, name.clone());
        let multicast = matches!(
            self.props.borrow().get(&key),
            Some(BValue::MulticastDelegateRef)
        );
        let mut delegates = self.delegates.borrow_mut();
        let entries = delegates.entry(key.clone()).or_default();
        let mut handles = self.delegate_handles.borrow_mut();
        if multicast {
            entries.push((handle, callback));
        } else {
            for (old, _) in entries.drain(..) {
                handles.remove(&old);
            }
            entries.push((handle, callback));
        }
        drop(handles);
        drop(delegates);
        self.delegate_handles
            .borrow_mut()
            .insert(handle, (*object, name.clone(), callback));
        self.delegate_events
            .lock()
            .unwrap()
            .push((handle, callback));
        Ok(handle)
    }

    fn delegate_remove(&self, reference: &ValueRef, handle: u64) -> Result<Option<u64>, String> {
        if self.reject_delegate_removal.get() {
            return Err("engine refused delegate removal".to_string());
        }
        let ValueRef::Property { object, name } = reference else {
            return Err("delegate is not a property".to_string());
        };
        let Some((owner, property, callback)) = self.delegate_handles.borrow_mut().remove(&handle)
        else {
            return Ok(None);
        };
        if owner != *object || property != *name {
            self.delegate_handles
                .borrow_mut()
                .insert(handle, (owner, property, callback));
            return Err("delegate handle belongs to a different property".to_string());
        }
        let mut delegates = self.delegates.borrow_mut();
        if let Some(entries) = delegates.get_mut(&(*object, name.clone())) {
            entries.retain(|(candidate, _)| *candidate != handle);
        }
        Ok(Some(callback))
    }

    fn delegate_clear(&self, reference: &ValueRef) -> Result<Vec<u64>, String> {
        let ValueRef::Property { object, name } = reference else {
            return Err("delegate is not a property".to_string());
        };
        let entries = self
            .delegates
            .borrow_mut()
            .remove(&(*object, name.clone()))
            .unwrap_or_default();
        let mut handles = self.delegate_handles.borrow_mut();
        let mut callbacks = Vec::new();
        for (handle, callback) in entries {
            handles.remove(&handle);
            callbacks.push(callback);
        }
        Ok(callbacks)
    }

    fn debug_enabled(&self) -> bool {
        self.debug.get()
    }

    fn spawn_object_available(&self) -> bool {
        self.spawn_available.get()
    }

    fn construct_via_spawn(&self, class: Obj, outer: Option<Obj>) -> Result<Obj, String> {
        self.spawned.lock().unwrap().push((class, outer));
        Ok(self.next.get())
    }

    fn construct_name_ignored(&self, name: &str) {
        self.ignored_names.lock().unwrap().push(name.to_string());
    }

    fn call(&self, object: Obj, function: &str, args: &[BValue]) -> Result<CallResult, String> {
        self.calls
            .borrow_mut()
            .push((object, function.to_string(), args.to_vec()));
        if let Some(expected) = self.arities.borrow().get(&(object, function.to_string())) {
            if args.len() != *expected {
                return Err(format!(
                    "too many arguments: {} supplied, {} expected",
                    args.len(),
                    expected
                ));
            }
        }
        self.funcs
            .borrow()
            .get(&(object, function.to_string()))
            .cloned()
            .ok_or_else(|| format!("no function {function} on {object:#x}"))
    }

    fn construct(
        &self,
        class: Obj,
        outer: Option<Obj>,
        name: Option<&str>,
        template: Option<Obj>,
    ) -> Result<Obj, String> {
        self.constructed
            .lock()
            .unwrap()
            .push((class, outer, name.map(str::to_string), template));
        let object = self.next.get();
        // Simulate the engine notifying subscribers *inside* the construction
        // call: a create notification followed by a ProcessEvent hook.  The Lua
        // host must defer both, not re-enter the active Lua call.
        let trigger = *self.trigger.borrow();
        if trigger.armed {
            self.trigger.borrow_mut().armed = false;
            if let Some(id) = trigger.notify {
                let _ = dispatch_notify(id, object);
            }
            if let Some(id) = trigger.hook {
                let _ = dispatch_hook(id, &TriggerHook { object });
            }
        }
        Ok(object)
    }
}

fn demo() -> Mock {
    let mut mock = Mock::new();
    mock.add(0x1, "Object", 0, "Object", 0);
    mock.add(
        CLASS_DRINK,
        "BCS_DrinkDataAsset",
        0x1,
        "BCS_DrinkDataAsset",
        0,
    );
    mock.add(OUTER, "Package", 0, "Package", 0);
    mock.add_full(
        DRINK,
        "DrinkData",
        CLASS_DRINK,
        "BCS_DrinkDataAsset",
        OUTER,
        Some("BCS_DrinkDataAsset /Game/Drinks/DA_Mojito.DA_Mojito"),
    );
    mock.add(
        PROGRESS,
        "PlayerProgressSubsystem",
        0x1,
        "BCS_PlayerProgressSubsystem",
        0,
    );
    mock.add(INVALID, "Broken", 0x1, "Broken", 0);
    mock.mark_invalid(INVALID);


    mock
        .prop(DRINK, "DrinkID", BValue::Name("Mojito".to_string()))
        .prop(DRINK, "Alcohol", BValue::Int(5))
        .prop(DRINK, "bIsSpecial", BValue::Bool(true))
        .prop(DRINK, "DrinkName", BValue::Text("Mojito".to_string()))
        .container(
            ValueRef::property(PROGRESS, "DrinkList"),
            Container::Array(vec![BValue::Object(DRINK), BValue::Int(5), BValue::Int(7)]),
        )
        .container(
            ValueRef::property(PROGRESS, "DrinkStruct"),
            Container::Struct(vec![
                ("DrinkID".to_string(), BValue::Name("Mojito".to_string())),
                ("Power".to_string(), BValue::Int(3)),
            ]),
        )
        .container(
            ValueRef::property(PROGRESS, "SkillDataMap"),
            Container::Map(vec![(
                BValue::Str("one".to_string()),
                BValue::Object(DRINK),
            )]),
        )
        .container(
            ValueRef::property(PROGRESS, "DrinkSet"),
            Container::Set(vec![
                BValue::Str("one".to_string()),
                BValue::Str("two".to_string()),
            ]),
        )
        .function(
            PROGRESS,
            "GetCoin",
            CallResult {
                return_value: Some(BValue::Int(7)),
                out_params: Vec::new(),
            },
        )
        .prop(DRINK, "OnClicked", BValue::MulticastDelegateRef)
        .prop(DRINK, "OnSave", BValue::DelegateRef)
        .prop(DRINK, "NotADelegate", BValue::Int(0))
        .find_as("/Game/Drinks/DA_Mojito.DA_Mojito", DRINK)
        .class_of("BCS_DrinkDataAsset", vec![DRINK])
        .class_of("BCS_PlayerProgressSubsystem", vec![PROGRESS])
}

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

struct Fixture {
    host: LuaHost,
    services: Arc<MockServices>,
    lines: Arc<Mutex<Vec<String>>>,
    delegate_events: Arc<Mutex<Vec<(u64, u64)>>>,
}

fn fixture(mock: Mock) -> Fixture {
    let services = MockServices::new();
    let lines = Arc::new(Mutex::new(Vec::new()));
    let sink = lines.clone();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
        sink.lock().unwrap().push(line.to_string())
    }));
    let delegate_events = mock.delegate_events.clone();
    let host = LuaHost::new(Box::new(mock), services.clone(), logger).unwrap();
    Fixture {
        host,
        services,
        lines,
        delegate_events,
    }
}

impl Fixture {
    fn run(&self, script: &str) {
        self.host
            .run_script(script, "@test")
            .unwrap_or_else(|err| panic!("script failed: {err}"));
    }

    fn log(&self) -> String {
        read_log(&self.lines)
    }
}

fn read_log(lines: &Arc<Mutex<Vec<String>>>) -> String {
    lines.lock().unwrap().join("\n")
}

// ---------------------------------------------------------------------------
// Globals
// ---------------------------------------------------------------------------

#[test]
fn every_compatibility_global_is_installed() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local functions = {
            "print", "ExecuteInGameThread", "ExecuteWithDelay", "LoopAsync",
            "StaticFindObject", "FindFirstOf", "FindAllOf", "FindObject",
            "NotifyOnNewObject", "RegisterHook", "UnregisterHook", "BindDelegate",
            "RegisterKeyBind", "UnregisterKeyBind", "IsKeyBindRegistered",
            "StaticConstructObject", "LoadAsset", "LoadClass", "FName", "FText",
            "CreateInvalidObject",
        }
        for _, name in ipairs(functions) do
            assert(type(_G[name]) == "function", name .. " missing")
        end
        assert(type(Key) == "table")
        assert(Key.A == 65)
        assert(ModifierKey.CONTROL == 17)
        assert(FName("abc"):ToString() == "abc")
        assert(FText(123):ToString() == "123")
        assert(("abc"):ToString() == "abc")
        assert(type(PndmAudio) == "table")
        "#,
    );
}

#[test]
fn pndm_audio_fails_soft_without_a_native_backend() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local ok, reason = PndmAudio.available()
        assert(ok == false and type(reason) == "string")
        local id, err = PndmAudio.load("x.wav")
        assert(id == nil and type(err) == "string")
        local handle, play_err = PndmAudio.play(1)
        assert(handle == nil and type(play_err) == "string")
        "#,
    );
}

fn fixture_with_audio(audio: std::sync::Arc<MockAudio>) -> (LuaHost, Arc<MockServices>) {
    let services = MockServices::new();
    services.set_audio(audio);
    let logger: Arc<dyn Logger> = Arc::new(pndm_lua::NullLogger);
    let host = LuaHost::new(Box::new(demo()), services.clone(), logger).unwrap();
    (host, services)
}

#[test]
fn pndm_audio_forwards_to_the_services_backend() {
    let audio = MockAudio::new();
    let (host, _services) = fixture_with_audio(audio.clone());
    host.run_script(
        r#"
        local ok, reason = PndmAudio.available()
        assert(ok == true and reason == nil)

        local id, err = PndmAudio.load("audio/test.wav")
        assert(type(id) == "number" and err == nil)
        assert(PndmAudio.duration(id) == 2.5)

        local handle, play_err = PndmAudio.play(id, { volume = 0.5, bus = "voice", loop = true })
        assert(type(handle) == "number" and play_err == nil)
        assert(PndmAudio.isPlaying(handle) == true)

        local second = PndmAudio.play(id, { volume = 4, bus = "music" })
        assert(type(second) == "number")

        PndmAudio.setBusVolume("music", 0.25)
        assert(PndmAudio.getBusVolume("music") == 0.25)
        PndmAudio.setBusVolume("ui", 9)
        assert(PndmAudio.getBusVolume("ui") == 2)

        PndmAudio.stopAll("voice")
        assert(PndmAudio.isPlaying(handle) == false)
        assert(PndmAudio.isPlaying(second) == true)
        PndmAudio.stop(second)
        assert(PndmAudio.isPlaying(second) == false)
        "#,
        "@test",
    )
    .unwrap();

    assert_eq!(
        audio.loads.lock().unwrap().as_slice(),
        ["audio/test.wav".to_string()]
    );
    let plays = audio.plays.lock().unwrap();
    assert_eq!(plays.len(), 2);
    assert_eq!(plays[0].1.volume, 0.5);
    assert_eq!(plays[0].1.bus, Bus::Voice);
    assert!(plays[0].1.looped);
    // Out-of-range volumes are clamped before they reach the backend.
    assert_eq!(plays[1].1.volume, 2.0);
    assert_eq!(plays[1].1.bus, Bus::Music);
    drop(plays);

    assert_eq!(
        audio.stop_all_calls.lock().unwrap().as_slice(),
        [Some(Bus::Voice)]
    );
    assert_eq!(audio.stops.lock().unwrap().as_slice(), [2]);
}

#[test]
fn pndm_audio_rejects_bad_arguments_without_raising() {
    let audio = MockAudio::new();
    let (host, _services) = fixture_with_audio(audio);
    host.run_script(
        r#"
        local a, aerr = PndmAudio.load(nil)
        assert(a == nil and tostring(aerr):find("path"))
        local b, berr = PndmAudio.play("not an id")
        assert(b == nil and tostring(berr):find("positive integer"))
        local c, cerr = PndmAudio.play(999)
        assert(c == nil and tostring(cerr):find("not loaded"))
        local d, derr = PndmAudio.play(1, "options")
        assert(d == nil and tostring(derr):find("table"))
        local e, eerr = PndmAudio.setBusVolume("bad", 1)
        assert(e == nil and tostring(eerr):find("voice"))
        local f, ferr = PndmAudio.setBusVolume("sfx", "loud")
        assert(f == nil and tostring(ferr):find("volume"))
        local g, gerr = PndmAudio.getBusVolume("bad")
        assert(g == nil and tostring(gerr):find("voice"))
        local h, herr = PndmAudio.stopAll("bad")
        assert(h == nil and tostring(herr):find("voice"))
        assert(PndmAudio.stop(-1) == false)
        assert(PndmAudio.isPlaying("nope") == false)
        assert(PndmAudio.duration(999) == nil)
        "#,
        "@test",
    )
    .unwrap();
}

#[test]
fn pndm_audio_reports_an_unavailable_device() {
    let audio = MockAudio::unavailable("no output device");
    let (host, _services) = fixture_with_audio(audio);
    host.run_script(
        r#"
        local ok, reason = PndmAudio.available()
        assert(ok == false and reason == "no output device")
        local id, err = PndmAudio.load("x.wav")
        assert(id == nil and err == "no output device")
        local handle, play_err = PndmAudio.play(1)
        assert(handle == nil and play_err == "no output device")
        "#,
        "@test",
    )
    .unwrap();
}

#[test]
fn out_parameters_follow_the_return_value() {
    let mock = demo()
        .function_n(
            PROGRESS,
            "ProjectWorldLocationToScreen",
            1,
            CallResult {
                return_value: Some(BValue::Bool(true)),
                out_params: vec![BValue::Struct(vec![
                    ("X".to_string(), BValue::Float(321.5)),
                    ("Y".to_string(), BValue::Float(-12.0)),
                ])],
            },
        )
        .function_n(
            PROGRESS,
            "GetViewportSize",
            2,
            CallResult {
                return_value: None,
                out_params: vec![BValue::Int(1280), BValue::Int(720)],
            },
        );
    let fixture = fixture(mock);
    fixture.run(
        r#"
        local pp = FindFirstOf("BCS_PlayerProgressSubsystem")
        local ok, screen = pp:ProjectWorldLocationToScreen({ X = 0, Y = 0, Z = 0 })
        print("project", ok, screen.X, screen.Y)
        local none, width, height = pp:GetViewportSize(0, 0)
        print("viewport", none == nil, width, height)
        "#,
    );
    let log = fixture.log();
    assert!(log.contains("project\ttrue\t321.5\t-12"), "{log}");
    assert!(log.contains("viewport\ttrue\t1280\t720"), "{log}");
}

#[test]
fn print_joins_arguments_with_tabs() {
    let fixture = fixture(demo());
    fixture.run(r#"print("a", 1, true)"#);
    assert_eq!(fixture.log(), "a\t1\ttrue");
}

#[test]
fn execution_globals_forward_requests_to_services() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        ExecuteInGameThread(function() end)
        ExecuteWithDelay(250, function() end)
        LoopAsync(16, function() end)
        "#,
    );
    assert_eq!(fixture.services.jobs.lock().unwrap().len(), 1);
    let timers = fixture.services.timers.lock().unwrap();
    assert_eq!(timers.len(), 1);
    assert_eq!(timers[0].0, 250);
    let loops = fixture.services.loops.lock().unwrap();
    assert_eq!(loops.len(), 1);
    assert_eq!(loops[0].0, 16);
}

#[test]
fn find_globals_cover_path_class_and_name_forms() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local path = "/Game/Drinks/DA_Mojito.DA_Mojito"
        local o = StaticFindObject(path)
        assert(o and o:GetAddress() == 0x20)
        assert(StaticFindObject("/missing") == nil)

        assert(FindFirstOf("BCS_DrinkDataAsset"):GetAddress() == 0x20)
        assert(FindFirstOf("NoSuchClass") == nil)

        local all = FindAllOf("BCS_DrinkDataAsset")
        assert(#all == 1 and all[1]:GetAddress() == 0x20)
        assert(#FindAllOf("NoSuchClass") == 0)

        assert(FindObject(path):GetAddress() == 0x20)
        assert(FindObject(o:GetClass(), "DrinkData"):GetAddress() == 0x20)
        assert(FindObject(nil, "DrinkData"):GetAddress() == 0x20)
        assert(FindObject("/missing") == nil)

        assert(LoadAsset(path):GetAddress() == 0x20)
        assert(LoadAsset("/missing") == nil)
        assert(LoadClass(path):GetAddress() == 0x20)
        assert(LoadClass("/missing") == nil)
        "#,
    );
}

// ---------------------------------------------------------------------------
// UObject userdata
// ---------------------------------------------------------------------------

#[test]
fn object_metadata_methods_work() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local o = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        assert(o:IsValid())
        assert(o:GetFullName() == "BCS_DrinkDataAsset /Game/Drinks/DA_Mojito.DA_Mojito")
        assert(o:GetFName():ToString() == "DrinkData")
        assert(o:GetName() == "DrinkData")
        assert(o:GetClass():GetName() == "BCS_DrinkDataAsset")
        assert(o:GetOuter():GetName() == "Package")
        assert(o:GetAddress() == 0x20)
        assert(o:type() == "BCS_DrinkDataAsset")
        assert(o:IsA("BCS_DrinkDataAsset"))
        assert(o:IsA("Object"))
        assert(not o:IsA("SomethingElse"))
        assert(tostring(o) == "BCS_DrinkDataAsset /Game/Drinks/DA_Mojito.DA_Mojito")
        "#,
    );
}

#[test]
fn reflected_names_compare_as_strings_and_texts_keep_tostring() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        assert(d.DrinkID == "Mojito")
        assert(d.Alcohol == 5)
        assert(d.bIsSpecial == true)
        assert(type(d.DrinkName) == "userdata")
        assert(d.DrinkName:ToString() == "Mojito")
        assert(d.Missing == nil)
        "#,
    );
}

#[test]
fn properties_can_be_written_and_stale_objects_are_safe() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        d.Alcohol = 8
        assert(d.Alcohol == 8)

        local bad = CreateInvalidObject()
        assert(not bad:IsValid())
        assert(bad:GetFullName() == nil)
        assert(bad.Alcohol == nil)
        local ok = pcall(function() bad.Alcohol = 1 end)
        assert(not ok)
        "#,
    );
}

#[test]
fn ufunctions_are_callable_as_methods() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local p = FindFirstOf("BCS_PlayerProgressSubsystem")
        assert(p:GetCoin() == 7)
        "#,
    );
}

// ---------------------------------------------------------------------------
// Containers
// ---------------------------------------------------------------------------

#[test]
fn arrays_are_one_based_and_support_foreach_add_get_and_assignment() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local p = FindFirstOf("BCS_PlayerProgressSubsystem")
        local a = p.DrinkList
        assert(a:GetArrayNum() == 3)
        assert(a[1]:GetAddress() == 0x20)
        assert(a[2] == 5)

        local seen = {}
        a:ForEach(function(i, v) seen[i] = v end)
        assert(seen[1]:GetAddress() == 0x20)
        assert(seen[2] == 5)
        assert(seen[3] == 7)

        a[2] = 9
        assert(a[2] == 9)

        a:Add(11)
        assert(a:GetArrayNum() == 4)
        assert(a[4] == 11)
        assert(#a == 4)

        assert(a:RemoveAt(1) == true)
        assert(a:GetArrayNum() == 3)
        assert(a[1]:GetAddress() == 0x20)
        assert(a[2] == 7)
        assert(a[3] == 11)
        assert(a:RemoveAt(9) == false)
        local neg = pcall(function() a:RemoveAt(-1) end)
        assert(not neg)

        local copy = a:get()
        assert(copy:GetArrayNum() == 3)
        assert(a[0] == nil)
        "#,
    );
}

#[test]
fn structs_read_and_write_fields_in_place() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local p = FindFirstOf("BCS_PlayerProgressSubsystem")
        local s = p.DrinkStruct
        assert(s.DrinkID == "Mojito")
        assert(s.Power == 3)
        s.Power = 4
        assert(p.DrinkStruct.Power == 4)
        assert(s.Missing == nil)
        "#,
    );
}

#[test]
fn maps_iterate_find_and_add_entries() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local p = FindFirstOf("BCS_PlayerProgressSubsystem")
        local m = p.SkillDataMap
        assert(m:GetArrayNum() == 1)

        local found = m:Find("one")
        assert(found and found:get():GetAddress() == 0x20)
        assert(m:Find("two") == nil)

        local entries = 0
        m:ForEach(function(k, v)
            entries = entries + 1
            assert(k:get() == "one")
            assert(v:get():GetAddress() == 0x20)
        end)
        assert(entries == 1)

        m:Add("two", 42)
        assert(m:GetArrayNum() == 2)
        assert(m:Find("two"):get() == 42)

        assert(m:Remove("one") == true)
        assert(m:GetArrayNum() == 1)
        assert(m:Find("one") == nil)
        assert(m:Find("two"):get() == 42)
        assert(m:Remove("missing") == false)
        "#,
    );
}

#[test]
fn sets_iterate_and_contain_elements() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local p = FindFirstOf("BCS_PlayerProgressSubsystem")
        local s = p.DrinkSet
        assert(#s == 2)
        assert(s:GetArrayNum() == 2)
        assert(s:Contains("one"))
        assert(not s:Contains("three"))

        local seen = {}
        s:ForEach(function(item) seen[#seen + 1] = item end)
        assert(#seen == 2)
        assert(seen[1] == "one" and seen[2] == "two")
        "#,
    );
}

#[test]
fn static_construct_object_and_invalid_object_factory() {
    let mock = demo();
    let constructed = mock.constructed.clone();
    let fixture = fixture(mock);
    fixture.run(
        r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        local o = StaticConstructObject(
            d:GetClass(), d:GetOuter(), FName("PNDM_Test"), 0, 0, false, false, d)
        assert(o:GetAddress() == 0x1000)
        "#,
    );
    assert_eq!(
        constructed.lock().unwrap().as_slice(),
        &[(
            CLASS_DRINK,
            Some(OUTER),
            Some("PNDM_Test".to_string()),
            Some(DRINK)
        )]
    );
}

#[test]
fn static_construct_prefers_spawn_object_when_available() {
    let mock = demo();
    mock.spawn_available.set(true);
    let spawned = mock.spawned.clone();
    let ignored = mock.ignored_names.clone();
    let constructed = mock.constructed.clone();
    let fixture = fixture(mock);
    fixture.run(
        r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        local o = StaticConstructObject(
            d:GetClass(), d:GetOuter(), FName("PNDM_Spawn"))
        assert(o:GetAddress() == 0x1000)
        "#,
    );
    assert_eq!(
        spawned.lock().unwrap().as_slice(),
        &[(CLASS_DRINK, Some(OUTER))]
    );
    assert_eq!(
        ignored.lock().unwrap().as_slice(),
        &["PNDM_Spawn".to_string()]
    );
    assert!(constructed.lock().unwrap().is_empty());
}

#[test]
fn static_construct_uses_fallback_when_template_is_provided() {
    let mock = demo();
    mock.spawn_available.set(true);
    let spawned = mock.spawned.clone();
    let constructed = mock.constructed.clone();
    let fixture = fixture(mock);
    fixture.run(
        r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        local o = StaticConstructObject(
            d:GetClass(), d:GetOuter(), FName("PNDM_Clone"), 0, 0, false, false, d)
        assert(o:GetAddress() == 0x1000)
        "#,
    );
    assert!(spawned.lock().unwrap().is_empty());
    assert_eq!(
        constructed.lock().unwrap().as_slice(),
        &[(
            CLASS_DRINK,
            Some(OUTER),
            Some("PNDM_Clone".to_string()),
            Some(DRINK)
        )]
    );
}

#[test]
fn static_construct_uses_direct_fallback_only_without_spawn() {
    let mock = demo();
    let spawned = mock.spawned.clone();
    let constructed = mock.constructed.clone();
    let fixture = fixture(mock);
    fixture.run(
        r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        local o = StaticConstructObject(d:GetClass(), d:GetOuter(), nil, 0, 0, false, false, d)
        assert(o:GetAddress() == 0x1000)
        "#,
    );
    assert!(spawned.lock().unwrap().is_empty());
    assert_eq!(
        constructed.lock().unwrap().as_slice(),
        &[(CLASS_DRINK, Some(OUTER), None, Some(DRINK))]
    );
}

#[test]
fn debug_log_names_global_calls() {
    let mock = demo();
    mock.debug.set(true);
    let fixture = fixture(mock);
    fixture.run(
        r#"
        FindFirstOf("TestObject")
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        StaticConstructObject(d:GetClass(), d:GetOuter())
        "#,
    );
    let log = fixture.log();
    assert!(log.contains("M6 call: FindFirstOf"), "{log}");
    assert!(log.contains("M6 call: StaticFindObject"), "{log}");
    assert!(log.contains("M6 call: StaticConstructObject"), "{log}");
}

// ---------------------------------------------------------------------------
// Key binds and notifications
// ---------------------------------------------------------------------------

#[test]
fn key_binds_accept_names_codes_and_modifiers() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local first = RegisterKeyBind(Key.F9, function() end)
        assert(type(first) == "number")
        assert(IsKeyBindRegistered(Key.F9))
        assert(IsKeyBindRegistered("F9"))
        assert(not IsKeyBindRegistered(Key.F9, { ModifierKey.CONTROL }))

        local second = RegisterKeyBind("F9", { ModifierKey.CONTROL }, function() end)
        assert(type(second) == "number")
        assert(IsKeyBindRegistered("F9", { ModifierKey.CONTROL }))
        assert(IsKeyBindRegistered(Key.F9, { 0x11 }))
        assert(not IsKeyBindRegistered("F9", { ModifierKey.SHIFT }))
        UnregisterKeyBind(first)
        assert(not IsKeyBindRegistered(Key.F9))
        UnregisterKeyBind(second)
        "#,
    );
    assert_eq!(
        fixture.services.keys.lock().unwrap().as_slice(),
        &[
            ("F9".to_string(), Vec::new()),
            ("F9".to_string(), vec!["CONTROL".to_string()]),
        ]
    );
}

#[test]
fn notify_callbacks_receive_the_new_object() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        NotifyOnNewObject("/Script/Bacchus.BCS_DrinkDataAsset", function(obj)
            print("new object", obj:GetAddress())
        end)
        "#,
    );
    let registration = fixture.services.notifications.lock().unwrap()[0].clone();
    let callback = registration
        .rsplit_once('#')
        .map(|(_, callback)| callback.parse::<u64>().unwrap())
        .unwrap();
    let lines = fixture.lines.clone();
    install(fixture.host).unwrap();
    assert!(dispatch_notify(callback, DRINK));
    let log = read_log(&lines);
    assert!(log.contains("new object\t32"), "{log}");
    shutdown();
}

// ---------------------------------------------------------------------------
// Game-thread dispatch
// ---------------------------------------------------------------------------

#[test]
fn queued_jobs_and_delays_run_once() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        ExecuteInGameThread(function() print("job fired") end)
        ExecuteWithDelay(10, function() print("delay fired") end)
        "#,
    );
    let job = fixture.services.jobs.lock().unwrap()[0];
    let (delay, delay_callback) = fixture.services.timers.lock().unwrap()[0];
    assert_eq!(delay, 10);

    let lines = fixture.lines.clone();
    install(fixture.host).unwrap();
    assert!(dispatch_job(job));
    assert!(dispatch_delay(delay_callback));
    assert!(!dispatch_delay(delay_callback));
    let log = read_log(&lines);
    assert_eq!(log.matches("job fired").count(), 1);
    assert_eq!(log.matches("delay fired").count(), 1);
    shutdown();
}

#[test]
fn loop_async_keeps_running_until_lua_returns_true() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        _G.ticks = 0
        LoopAsync(5, function()
            _G.ticks = _G.ticks + 1
            print("tick", _G.ticks)
            return _G.ticks >= 2
        end)
        "#,
    );
    let callback = fixture.services.loops.lock().unwrap()[0].1;

    let lines = fixture.lines.clone();
    install(fixture.host).unwrap();
    assert!(dispatch_loop(callback));
    assert!(!dispatch_loop(callback));
    assert!(!dispatch_loop(callback));
    let log = read_log(&lines);
    assert!(log.contains("tick\t1"), "{log}");
    assert!(log.contains("tick\t2"), "{log}");
    assert!(!log.contains("tick\t3"), "{log}");
    shutdown();
}

// ---------------------------------------------------------------------------
// Hooks
// ---------------------------------------------------------------------------

struct MockHook {
    object: Obj,
    params: Vec<(ParamInfo, BValue)>,
    writes: RefCell<Vec<(usize, BValue)>>,
    skipped: Cell<bool>,
    ret: Option<BValue>,
    return_writes: RefCell<Vec<BValue>>,
    pre: bool,
}

impl MockHook {
    fn new(object: Obj, params: Vec<(ParamInfo, BValue)>) -> Self {
        Self {
            object,
            params,
            writes: RefCell::new(Vec::new()),
            skipped: Cell::new(false),
            ret: None,
            return_writes: RefCell::new(Vec::new()),
            pre: false,
        }
    }

    fn pre(mut self) -> Self {
        self.pre = true;
        self
    }

    fn ret(mut self, value: BValue) -> Self {
        self.ret = Some(value);
        self
    }
}

impl HookParamAccess for MockHook {
    fn object(&self) -> Obj {
        self.object
    }

    fn params(&self) -> Vec<(ParamInfo, BValue)> {
        self.params.clone()
    }

    fn write_param(&self, index: usize, value: &BValue) -> Result<(), String> {
        self.writes.borrow_mut().push((index, value.clone()));
        Ok(())
    }

    fn skip_original(&self) {
        self.skipped.set(true);
    }

    fn return_value(&self) -> Option<BValue> {
        self.ret.clone()
    }

    fn write_return(&self, value: &BValue) -> Result<(), String> {
        self.return_writes.borrow_mut().push(value.clone());
        Ok(())
    }

    fn is_pre(&self) -> bool {
        self.pre
    }
}

#[test]
fn hook_parameters_can_be_read_and_written_back() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        RegisterHook("/Script/Foo.Bar:Baz", function(self, amount)
            print("hook self", self:get():GetAddress())
            print("hook amount", amount:get())
            amount:set(9)
        end, nil)
        "#,
    );
    let (path, pre, post) = fixture.services.hooks.lock().unwrap()[0].clone();
    assert_eq!(path, "/Script/Foo.Bar:Baz");
    let pre = pre.expect("pre callback id");
    assert!(post.is_none());

    let hook = MockHook::new(
        PROGRESS,
        vec![(
            ParamInfo {
                name: Some("Amount".to_string()),
                class_name: "IntProperty".to_string(),
                writable: true,
            },
            BValue::Int(5),
        )],
    );
    let lines = fixture.lines.clone();
    install(fixture.host).unwrap();
    dispatch_hook(pre, &hook).unwrap();
    assert_eq!(hook.writes.borrow().as_slice(), &[(0, BValue::Int(9))]);
    let log = read_log(&lines);
    assert!(log.contains("hook self\t64"), "{log}");
    assert!(log.contains("hook amount\t5"), "{log}");
    shutdown();
}

#[test]
fn hook_context_skip_stops_the_original() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        RegisterHook("/Script/Foo.Bar:Baz", function(self, ctx)
            ctx:skip()
        end, nil)
        "#,
    );
    let (_, pre, _) = fixture.services.hooks.lock().unwrap()[0].clone();
    let pre = pre.expect("pre callback id");
    let hook = MockHook::new(PROGRESS, Vec::new()).pre();
    install(fixture.host).unwrap();
    dispatch_hook(pre, &hook).unwrap();
    assert!(hook.skipped.get(), "ctx:skip() requests the skip");
    assert!(hook.return_writes.borrow().is_empty());
    shutdown();
}

#[test]
fn hook_context_return_override_reads_and_writes_both_phases() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        RegisterHook("/Script/Foo.Bar:Baz",
            function(self, ctx)
                print("pre-return", tostring(ctx:getReturn()))
                print("pre", ctx:isPre(), ctx:isPost())
                ctx:setReturn(42)
            end,
            function(self, ctx)
                print("post-return", ctx:getReturn())
                print("post", ctx:isPre(), ctx:isPost())
                ctx:setReturn(43)
            end)
        "#,
    );
    let (_, pre, post) = fixture.services.hooks.lock().unwrap()[0].clone();
    let pre = pre.expect("pre callback id");
    let post = post.expect("post callback id");

    let pre_hook = MockHook::new(PROGRESS, Vec::new()).pre();
    let post_hook = MockHook::new(PROGRESS, Vec::new()).ret(BValue::Int(7));
    let lines = fixture.lines.clone();
    install(fixture.host).unwrap();
    dispatch_hook(pre, &pre_hook).unwrap();
    assert_eq!(
        pre_hook.return_writes.borrow().as_slice(),
        &[BValue::Int(42)]
    );
    assert!(
        pre_hook.skipped.get(),
        "a pre setReturn also skips the original"
    );

    dispatch_hook(post, &post_hook).unwrap();
    assert_eq!(
        post_hook.return_writes.borrow().as_slice(),
        &[BValue::Int(43)]
    );
    assert!(
        !post_hook.skipped.get(),
        "a post setReturn does not request a skip"
    );

    let log = read_log(&lines);
    assert!(log.contains("pre-return\tnil"), "{log}");
    assert!(log.contains("pre\ttrue\tfalse"), "{log}");
    assert!(log.contains("post-return\t7"), "{log}");
    assert!(log.contains("post\tfalse\ttrue"), "{log}");
    shutdown();
}

// ---------------------------------------------------------------------------
// Full loader parity checklist (repo/tests/test_m6_parity.lua)
// ---------------------------------------------------------------------------

const PARITY_OBJECT: Obj = 0x20;
const PARITY_CLASS: Obj = 0x30;
const PARITY_OTHER: Obj = 0x21;
const PARITY_TREE: Obj = 0x40;
const PARITY_ROOT: Obj = 0x50;
const PARITY_SLOT: Obj = 0x52;
const PARITY_CDO: Obj = 0x60;
const PARITY_WBL: Obj = 0x62;
const PARITY_TEMPLATE: Obj = 0x70;
const PARITY_WIDGET: Obj = 0x71;
const PARITY_NESTED: Obj = 0x91;
const PARITY_PATH: &str = "/Game/Test/DA_Test.DA_Test";
const PARITY_TEMPLATE_PATH: &str = "/Game/Test/ButtonTemplate.ButtonTemplate";

fn value_return(value: BValue) -> CallResult {
    CallResult {
        return_value: Some(value),
        out_params: Vec::new(),
    }
}

fn parity_mock() -> Mock {
    let mut mock = Mock::new();
    mock.add(0x1, "Object", 0, "Object", 0);
    mock.add(0x10, "Package", 0, "Package", 0);
    mock.add(0x61, "Test", 0, "Package", 0);
    mock.add(PARITY_CLASS, "TestObject", 0x1, "Class", 0x61);
    mock.add_full(
        PARITY_OBJECT,
        "TestObject",
        PARITY_CLASS,
        "TestObject",
        0x10,
        Some("TestObject /Game/Test/DA_Test.DA_Test"),
    );
    mock.add(0x31, "WidgetChild", 0x1, "WidgetChild", PARITY_ROOT);
    mock.add(
        PARITY_OTHER,
        "WidgetChild",
        0x31,
        "WidgetChild",
        PARITY_ROOT,
    );
    mock.add(PARITY_TREE, "WidgetTree", 0x1, "WidgetTree", PARITY_OBJECT);
    mock.add(PARITY_ROOT, "RootWidget", 0x1, "CanvasPanel", PARITY_TREE);
    mock.add(PARITY_SLOT, "Slot", 0x1, "CanvasPanelSlot", PARITY_ROOT);
    mock.add(
        PARITY_NESTED,
        "Nested",
        0x1,
        "NestedContainer",
        PARITY_OBJECT,
    );
    mock.add(PARITY_CDO, "Default__TestLibrary", 0x1, "Object", 0x61);
    mock.add(
        PARITY_WBL,
        "Default__WidgetBlueprintLibrary",
        0x1,
        "Object",
        0x61,
    );
    mock.add(0x32, "Button", 0x1, "Class", 0x61);
    mock.add(
        PARITY_TEMPLATE,
        "ButtonTemplate",
        0x32,
        "Button",
        PARITY_OBJECT,
    );
    mock.add(PARITY_WIDGET, "ButtonWidget", 0x32, "Button", PARITY_OBJECT);

    let linear = |r: f64, g: f64, b: f64, a: f64| {
        BValue::Struct(vec![
            ("R".to_string(), BValue::Float(r)),
            ("G".to_string(), BValue::Float(g)),
            ("B".to_string(), BValue::Float(b)),
            ("A".to_string(), BValue::Float(a)),
        ])
    };
    let brush = |name: &str, tint: BValue, top: i64| {
        BValue::Struct(vec![
            ("ResourceName".to_string(), BValue::Name(name.to_string())),
            ("TintColor".to_string(), tint),
            (
                "Margin".to_string(),
                BValue::Struct(vec![
                    ("Left".to_string(), BValue::Int(0)),
                    ("Top".to_string(), BValue::Int(top)),
                    ("Right".to_string(), BValue::Int(0)),
                    ("Bottom".to_string(), BValue::Int(0)),
                ]),
            ),
        ])
    };
    let template_style = Container::Struct(
        vec![
            ("Normal", brush("None", linear(0.1, 0.2, 0.3, 1.0), 2)),
            ("Hovered", brush("Hovered", linear(0.4, 0.5, 0.6, 1.0), 3)),
            ("Pressed", brush("Pressed", linear(0.7, 0.8, 0.9, 1.0), 4)),
            ("Disabled", brush("None", linear(0.0, 0.0, 0.0, 0.5), 0)),
        ]
        .into_iter()
        .map(|(name, value)| (name.to_string(), value))
        .collect(),
    );

    let noarg = [
        "GetNumber",
        "GetText",
        "GetChildrenCount",
        "GetZOrder",
        "GetOffsets",
        "GetAlignment",
        "GetDesiredSize",
        "GetVisibility",
        "GetScrollOffset",
        "GetAlcoholMax",
        "GetCoin",
        "GetCurrentGameLevel",
        "GetCurrentRoundIndex",
        "GetDifficulty",
        "GetHandLimit",
        "GetLP",
        "GetPlayerLevel",
        "IsInChallengeMode",
        "GetScreenResolution",
        "GetViewportScale",
        "GetCurrentLanguage",
        "IsInViewport",
        "HasKeyboardFocus",
        "IsHovered",
        "ClearChildren",
        "RemoveFromParent",
        "SwitchButtonStyle",
        "SwitchTextColorToDefault",
        "SetKeyboardFocus",
        "OnButtonUnhovered",
    ];
    let onearg = [
        "SetText",
        "SetVisibility",
        "SetContent",
        "SetPadding",
        "SetBrushColor",
        "SetAnchors",
        "SetOffsets",
        "SetPosition",
        "SetSize",
        "SetAutoSize",
        "SetZOrder",
        "SetAlignment",
        "SetHorizontalAlignment",
        "SetVerticalAlignment",
        "SetWidthOverride",
        "SetHeightOverride",
        "SetFont",
        "SetColorAndOpacity",
        "SetAutoWrapText",
        "SetJustification",
        "SetShadowOffset",
        "SetShadowColorAndOpacity",
        "SetMinDesiredWidth",
        "SetRenderScale",
        "SetRenderTransformPivot",
        "SetRenderOpacity",
        "SetIsEnabled",
        "SetAnchorsInViewport",
        "SetDesiredSizeInViewport",
        "AddChild",
        "AddChildToCanvas",
        "AddChildToVerticalBox",
        "AddChildToHorizontalBox",
        "AddChildToOverlay",
        "AddCoin",
        "AddCurrentSkillItem",
        "IsDrinkUnlocked",
        "SetCoin",
        "UnlockDrink",
        "SetOther",
        "SetNumber",
        "DisableInput",
        "EnableInput",
        "AddToViewport",
        "PreConstruct",
        "SetAllowAllMenuInput",
        "IsInputKeyDown",
        "GetChildAt",
    ];
    for name in noarg {
        mock = mock.function_n(PARITY_OBJECT, name, 0, CallResult::default());
    }
    for name in onearg {
        mock = mock.function_n(PARITY_OBJECT, name, 1, CallResult::default());
    }
    mock = mock
        .function_n(PARITY_OBJECT, "SetHeading", 2, CallResult::default())
        .function_n(
            PARITY_OBJECT,
            "SetBrushFromTexture",
            2,
            CallResult::default(),
        )
        .function_n(
            PARITY_OBJECT,
            "SetPositionInViewport",
            2,
            CallResult::default(),
        )
        .function_n(PARITY_OBJECT, "GetNumber", 0, value_return(BValue::Int(7)))
        .function_n(
            PARITY_OBJECT,
            "GetText",
            0,
            value_return(BValue::Text("ufunction text".to_string())),
        )
        .static_function_n(
            PARITY_OBJECT,
            "StaticNumber",
            0,
            value_return(BValue::Int(11)),
        )
        .function_n(
            PARITY_OBJECT,
            "GetChildrenCount",
            0,
            value_return(BValue::Int(7)),
        )
        .function_n(
            PARITY_OBJECT,
            "GetChildAt",
            1,
            value_return(BValue::Object(PARITY_OTHER)),
        )
        .function_n(PARITY_OBJECT, "GetZOrder", 0, value_return(BValue::Int(1)))
        .function_n(
            PARITY_OBJECT,
            "GetOffsets",
            0,
            value_return(BValue::Struct(vec![
                ("Left".to_string(), BValue::Int(1)),
                ("Top".to_string(), BValue::Int(2)),
            ])),
        )
        .function_n(
            PARITY_OBJECT,
            "GetAlignment",
            0,
            value_return(BValue::Struct(vec![
                ("X".to_string(), BValue::Float(0.5)),
                ("Y".to_string(), BValue::Float(0.5)),
            ])),
        )
        .function_n(
            PARITY_ROOT,
            "GetChildrenCount",
            0,
            value_return(BValue::Int(7)),
        )
        .function_n(
            PARITY_ROOT,
            "GetChildAt",
            1,
            value_return(BValue::Object(PARITY_OTHER)),
        )
        .function_n(PARITY_SLOT, "GetZOrder", 0, value_return(BValue::Int(1)))
        .function_n(PARITY_SLOT, "SetZOrder", 1, CallResult::default())
        .function_n(
            PARITY_SLOT,
            "GetOffsets",
            0,
            value_return(BValue::Struct(vec![
                ("Left".to_string(), BValue::Int(1)),
                ("Top".to_string(), BValue::Int(2)),
            ])),
        )
        .function_n(
            PARITY_SLOT,
            "GetAlignment",
            0,
            value_return(BValue::Struct(vec![
                ("X".to_string(), BValue::Float(0.5)),
                ("Y".to_string(), BValue::Float(0.5)),
            ])),
        )
        .static_function_n(
            PARITY_CDO,
            "Create",
            1,
            value_return(BValue::Object(PARITY_OTHER)),
        )
        .static_function_n(
            PARITY_WBL,
            "Create",
            3,
            value_return(BValue::Object(PARITY_WIDGET)),
        )
        .function_n(PARITY_WIDGET, "SetText", 1, CallResult::default())
        .function_n(PARITY_WIDGET, "PreConstruct", 1, CallResult::default())
        .prop(PARITY_OBJECT, "Number", BValue::Int(3))
        .prop(PARITY_OBJECT, "Label", BValue::Name("hello".to_string()))
        .prop(PARITY_OBJECT, "Text", BValue::Text("hi".to_string()))
        .prop(PARITY_OBJECT, "WidgetTree", BValue::Object(PARITY_TREE))
        .prop(PARITY_OBJECT, "NullRef", BValue::Object(0))
        .prop(PARITY_OBJECT, "Nested", BValue::Object(PARITY_NESTED))
        .prop(PARITY_TREE, "RootWidget", BValue::Object(PARITY_ROOT))
        .prop(PARITY_ROOT, "ChildrenCount", BValue::Int(7))
        .prop(PARITY_OTHER, "Slot", BValue::Object(PARITY_SLOT))
        .prop(PARITY_TEMPLATE, "bUseTextColor", BValue::Bool(true))
        .prop(
            PARITY_TEMPLATE,
            "TextDefaultColor",
            linear(1.0, 0.5, 0.25, 1.0),
        )
        .prop(
            PARITY_TEMPLATE,
            "TextNavigatedColor",
            linear(0.25, 0.5, 1.0, 1.0),
        )
        .prop(PARITY_TEMPLATE, "In Width Override", BValue::Float(362.5))
        .prop(PARITY_TEMPLATE, "In Height Override", BValue::Float(64.0))
        .prop(PARITY_TEMPLATE, "FontSize", BValue::Int(26))
        .container(
            ValueRef::property(PARITY_TEMPLATE, "Button Style"),
            template_style,
        )
        .container(
            ValueRef::property(PARITY_OBJECT, "Array"),
            Container::Array(vec![
                BValue::Str("one".to_string()),
                BValue::Int(5),
                BValue::Object(PARITY_OBJECT),
            ]),
        )
        .container(
            ValueRef::property(PARITY_OBJECT, "Struct"),
            Container::Struct(vec![
                ("Field".to_string(), BValue::Str("value".to_string())),
                ("Power".to_string(), BValue::Int(3)),
            ]),
        )
        .container(
            ValueRef::property(PARITY_OBJECT, "Map"),
            Container::Map(vec![(BValue::Str("one".to_string()), BValue::Int(1))]),
        )
        .container(
            ValueRef::property(PARITY_SLOT, "Padding"),
            Container::Struct(vec![
                ("Left".to_string(), BValue::Int(1)),
                ("Top".to_string(), BValue::Int(1)),
                ("Right".to_string(), BValue::Int(2)),
                ("Bottom".to_string(), BValue::Int(2)),
            ]),
        )
        .find_as(PARITY_PATH, PARITY_OBJECT)
        .find_as("/Script/Test.TestObject", PARITY_CLASS)
        .find_as("/Script/Test.Default__TestLibrary", PARITY_CDO)
        .find_as("/Script/UMG.Default__WidgetBlueprintLibrary", PARITY_WBL)
        .find_as(PARITY_TEMPLATE_PATH, PARITY_TEMPLATE)
        .class_of("TestObject", vec![PARITY_OBJECT])
        .class_of("WidgetChild", vec![PARITY_OTHER])
        .class_of("Button", vec![PARITY_TEMPLATE, PARITY_WIDGET]);
    mock
}

#[test]
fn loader_script_parity_checklist() {
    let fixture = fixture(parity_mock());
    fixture.run(include_str!("../../../tests/test_m6_parity.lua"));

    // The mock enforces arity, so the script already proves the colon receiver
    // is dropped.  Check the recorded argument lists for the static-vs-object
    // case too.
    let notifications = fixture.services.notifications.lock().unwrap().clone();
    assert!(notifications
        .iter()
        .any(|entry| entry.starts_with("/Script/Test.TestObject#")));
    let (path, pre, post) = fixture.services.hooks.lock().unwrap()[0].clone();
    assert_eq!(path, "/Script/Test.TestObject:DoThing");
    let pre = pre.expect("pre hook id");
    let post = post.expect("post hook id");

    let job = fixture.services.jobs.lock().unwrap()[0];
    let (delay, delay_callback) = fixture.services.timers.lock().unwrap()[0];
    let loop_callback = fixture.services.loops.lock().unwrap()[0].1;
    assert_eq!(delay, 25);

    let hook = MockHook::new(
        PARITY_OBJECT,
        vec![(
            ParamInfo {
                name: Some("Amount".to_string()),
                class_name: "IntProperty".to_string(),
                writable: true,
            },
            BValue::Int(5),
        )],
    );
    install(fixture.host).unwrap();
    assert!(dispatch_job(job));
    assert!(dispatch_delay(delay_callback));
    assert!(dispatch_loop(loop_callback));
    dispatch_hook(pre, &hook).unwrap();
    dispatch_hook(post, &hook).unwrap();
    let notify_callback = notifications[0]
        .rsplit_once('#')
        .map(|(_, id)| id.parse::<u64>().unwrap())
        .unwrap();
    assert!(dispatch_notify(notify_callback, PARITY_OBJECT));
    shutdown();

    assert_eq!(hook.writes.borrow().as_slice(), &[(0, BValue::Int(9))]);
}

// ---------------------------------------------------------------------------
// Re-entrant engine callbacks
// ---------------------------------------------------------------------------

#[test]
fn reentrant_construct_and_hook_callbacks_are_deferred_in_order() {
    use std::time::Duration;

    let (tx, rx) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || {
        let ids = std::rc::Rc::new(RefCell::new(TriggerState::default()));
        let mut mock = demo();
        mock.trigger = ids.clone();
        // The host requires Arc; this mock stays on the worker thread.
        #[allow(clippy::arc_with_non_send_sync)]
        let services: Arc<dyn Services> = Arc::new(TriggerServices {
            inner: MockServices::default(),
            ids: ids.clone(),
        });

        let lines = Arc::new(Mutex::new(Vec::new()));
        let sink = lines.clone();
        let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
            sink.lock().unwrap().push(line.to_string())
        }));

        let dir = std::env::temp_dir().join(format!(
            "pndm-lua-reentrant-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let main_script = dir.join("main.lua");
        std::fs::write(
            &main_script,
            r#"
            NotifyOnNewObject("/Script/Test.Thing", function(object)
                print("notify")
            end)
            RegisterHook("/Script/Test.Thing:Run", function(self)
                print("hook")
            end)
            print("construct-start")
            local object = StaticConstructObject(FindFirstOf("BCS_DrinkDataAsset"), nil)
            assert(object ~= nil)
            print("construct-end")
            "#,
        )
        .unwrap();
        let discovery = Discovery {
            scripts_dir: dir.clone(),
            main_script,
        };

        let paths = LoaderPaths::new(&dir, None::<std::path::PathBuf>, &dir);
        let result = start(
            Box::new(mock),
            services,
            logger,
            &paths,
            &DiscoverResult::Enabled(discovery),
        )
        .map_err(|error| error.to_string());
        shutdown();
        let _ = std::fs::remove_dir_all(&dir);
        let lines = lines.lock().unwrap().clone();
        let _ = tx.send((result, lines));
    });

    let (result, lines) = match rx.recv_timeout(Duration::from_secs(10)) {
        Ok(result) => result,
        Err(_) => panic!("Lua host deadlocked while construct/hook callbacks re-entered"),
    };
    result.unwrap();
    worker.join().unwrap();
    assert_eq!(
        lines,
        vec![
            "construct-start".to_string(),
            "construct-end".to_string(),
            "notify".to_string(),
            "hook".to_string(),
        ]
    );
}

// ---------------------------------------------------------------------------
// Discovery / startup / error handling
// ---------------------------------------------------------------------------

#[test]
fn start_reports_a_missing_script() {
    let services: Arc<dyn Services> = MockServices::new();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(|_| {}));
    let paths = LoaderPaths::new(
        ".",
        None::<std::path::PathBuf>,
        ".",
    );
    let error = start(
        Box::new(demo()),
        services,
        logger,
        &paths,
        &DiscoverResult::ScriptMissing(std::path::PathBuf::from("missing/main.lua")),
    )
    .unwrap_err();
    assert!(error.contains("missing/main.lua"), "{error}");
    assert!(!is_active());
}

#[test]
fn start_runs_the_main_script() {
    let dir = std::env::temp_dir().join(format!(
        "pndm-lua-start-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let main_script = dir.join("main.lua");
    std::fs::write(&main_script, "print('native script started')").unwrap();
    let discovery = Discovery {
        scripts_dir: dir.clone(),
        main_script: main_script.clone(),
    };

    let services: Arc<dyn Services> = MockServices::new();
    let lines = Arc::new(Mutex::new(Vec::new()));
    let sink = lines.clone();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
        sink.lock().unwrap().push(line.to_string())
    }));
    let paths = LoaderPaths::new(&dir, None::<std::path::PathBuf>, &dir);
    start(
        Box::new(demo()),
        services,
        logger,
        &paths,
        &DiscoverResult::Enabled(discovery),
    )
    .unwrap();
    assert!(is_active());
    assert!(lines
        .lock()
        .unwrap()
        .iter()
        .any(|line| line == "native script started"));
    shutdown();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn discovery_uses_the_loader_scripts_folder() {
    let dir = std::env::temp_dir().join(format!(
        "pndm-lua-discovery-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let loader = dir.join("Binaries/Win64/PandemoniumLoader");
    let scripts = loader.join("Scripts");
    std::fs::create_dir_all(&scripts).unwrap();
    assert_eq!(
        discover(&loader),
        DiscoverResult::ScriptMissing(scripts.join("main.lua"))
    );
    std::fs::write(scripts.join("main.lua"), "print('x')").unwrap();
    match discover(&loader) {
        DiscoverResult::Enabled(discovery) => {
            assert_eq!(discovery.scripts_dir, scripts);
            assert_eq!(discovery.main_script, scripts.join("main.lua"));
        }
        other => panic!("unexpected {other:?}"),
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn multicast_delegate_add_remove_and_clear() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito").OnClicked
        assert(type(d) == "userdata")
        assert(tostring(d) == "ScriptDelegate")
        local first = d:Add(function() end)
        local second = d:Add(function() end)
        assert(type(first) == "number")
        assert(type(second) == "number")
        assert(first ~= second)
        assert(d:Remove(first) == true)
        assert(d:Remove(first) == false)
        assert(d:Clear() == 1)
        assert(d:Clear() == 0)
        "#,
    );
}

#[test]
fn single_delegate_add_replaces_and_clear_keeps_game_bindings_out() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local d = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito").OnSave
        local first = d:Add(function() end)
        local second = d:Add(function() end)
        assert(d:Remove(first) == false)
        assert(d:Remove(second) == true)
        assert(d:Clear() == 0)
        "#,
    );
}

#[test]
fn delegate_dispatch_marshals_the_signature_parameters() {
    struct DelegateContext;
    impl HookParamAccess for DelegateContext {
        fn object(&self) -> Obj {
            0
        }
        fn params(&self) -> Vec<(ParamInfo, BValue)> {
            vec![(
                ParamInfo {
                    name: Some("Amount".to_string()),
                    class_name: "IntProperty".to_string(),
                    writable: true,
                },
                BValue::Int(42),
            )]
        }
        fn write_param(&self, _index: usize, _value: &BValue) -> Result<(), String> {
            Ok(())
        }
        fn skip_original(&self) {}
    }

    let fixture = fixture(demo());
    fixture.run(
        r#"
        BindDelegate(
            StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito"),
            "OnClicked",
            function(amount) print("delegate", amount:get()) end
        )
        "#,
    );
    let callback = fixture.delegate_events.lock().unwrap()[0].1;
    let lines = fixture.lines.clone();
    install(fixture.host).unwrap();
    dispatch_delegate(callback, &DelegateContext).unwrap();
    let log = read_log(&lines);
    assert!(log.contains("delegate\t42"), "{log}");
    shutdown();
}

#[test]
fn bind_delegate_global_is_sugar_for_the_property_userdata() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        local button = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        local first = BindDelegate(button, "OnClicked", function() end)
        local second = BindDelegate(button, "OnClicked", function() end)
        assert(type(first) == "number" and type(second) == "number")
        assert(button.OnClicked:Remove(first))
        assert(button.OnClicked:Clear() == 1)
        assert(button.OnClicked:Clear() == 0)

        local ok, err = pcall(function()
            BindDelegate(button, "NotADelegate", function() end)
        end)
        assert(not ok and tostring(err):find("not a script delegate"))

        local missing, missing_err = pcall(function()
            BindDelegate(button, "DoesNotExist", function() end)
        end)
        assert(not missing and tostring(missing_err):find("property"))
        "#,
    );
}

#[test]
fn owned_delegate_teardown_is_reverse_and_reports_failed_removal() {
    let mock = demo();
    let reject_removal = mock.reject_delegate_removal.clone();
    let fixture = fixture(mock);
    fixture.run(
        r#"
        delegate_cleanups = {}
        local nativeTrack = _PNDMOwnDelegate
        _PNDMOwnDelegate = function(remove, source)
            assert(source == "@test")
            local number = #delegate_cleanups + 1
            delegate_cleanups[number] = function()
                print("remove", number)
                return remove()
            end
        end
        button = StaticFindObject("/Game/Drinks/DA_Mojito.DA_Mojito")
        first = BindDelegate(button, "OnClicked", function() print("first") end)
        second = button.OnClicked:Add(function() print("second") end)
        third = button.OnClicked:Add(function() print("third") end)
        assert(button.OnClicked:Remove(first))
        _PNDMOwnDelegate = nativeTrack
        "#,
    );
    reject_removal.set(true);
    fixture.run(
        r#"
        local ok, err = pcall(delegate_cleanups[3])
        assert(not ok and tostring(err):find("engine refused delegate removal"))
        "#,
    );
    reject_removal.set(false);
    fixture.run(
        r#"
        assert(delegate_cleanups[2]())
        assert(delegate_cleanups[1]()) -- already removed explicitly
        assert(button.OnClicked:Clear() == 1) -- only the failed binding is still native
        "#,
    );
    let log = fixture.log();
    let removals = log.lines().filter(|line| line.starts_with("remove")).collect::<Vec<_>>();
    assert_eq!(removals, ["remove\t3", "remove\t2", "remove\t1"]);
}

#[test]
fn lua_errors_are_logged_with_a_traceback_and_do_not_escape() {
    let fixture = fixture(demo());
    let error = fixture
        .host
        .run_script("error('kaboom')", "@test")
        .unwrap_err();
    assert!(error.contains("kaboom"), "{error}");
    let log = fixture.log();
    assert!(log.contains("kaboom"), "{log}");
    assert!(log.contains("stack traceback"), "{log}");

    let error = fixture
        .host
        .run_script("this is not valid lua", "@test")
        .unwrap_err();
    assert!(error.contains("Lua load error"), "{error}");
}

#[test]
fn cached_nested_and_delayed_handles_reject_freed_and_reused_slots() {
    for generation in [u32::MAX, 1] {
        let mock = demo();
        let slot = mock.generation.clone();
        let fixture = fixture(mock);
        fixture.run(
            r#"
 local o=FindFirstOf("BCS_PlayerProgressSubsystem")
 local a,s,m,t=o.DrinkList,o.DrinkStruct,o.SkillDataMap,o.DrinkSet
 local p=m:Find("one")
 local d=a[1].OnClicked
 local f=o.GetCoin
 assert(f()==7 and s.Power==3 and p:get():GetName()=="DrinkData")
 ExecuteWithDelay(1,function()
    local function stale(fn)
        local ok,err=pcall(fn)
        assert(not ok and tostring(err):find("stale UObject"), tostring(err))
    end
    stale(function() return o:GetAddress() end)
    stale(function() return o:IsValid() end)
    stale(function() return tostring(o) end)
    stale(function() return o.DrinkList end)
    stale(function() o.X=1 end)
    stale(function() return #a end)
    stale(function() return s.Power end)
    stale(function() return m:Find("one") end)
    stale(function() return t:Contains("one") end)
    stale(function() return p:get() end)
    stale(function() return d:Clear() end)
    stale(function() return RestoreReferences({{object=o,property="X",old=o}}) end)
    stale(function() return InspectObject(o) end)
    stale(f)
    print("all rejected")
 end)
 "#,
        );
        let callback = fixture.services.timers.lock().unwrap()[0].1;
        let lines = fixture.lines.clone();
        install(fixture.host).unwrap();
        slot.set(generation);
        dispatch_delay(callback);
        shutdown();
        let log = read_log(&lines);
        assert!(log.contains("all rejected"), "{log}");
    }
}

#[test]
fn cached_hook_snapshot_rejects_reused_nested_object() {
    let mock = demo();
    let slot = mock.generation.clone();
    let fixture = fixture(mock);
    fixture.run(
        r#"
 RegisterHook("/Script/Foo.Bar:Baz",function(_,p)
    assert(p:get()[1].Child:GetName()=="DrinkData")
    ExecuteWithDelay(1,function()
        local ok,err=pcall(function() return p:get() end)
        assert(not ok and tostring(err):find("stale UObject"))
        print("snapshot rejected")
    end)
 end,nil)
 "#,
    );
    let pre = fixture.services.hooks.lock().unwrap()[0].1.unwrap();
    let hook = MockHook::new(
        PROGRESS,
        vec![(
            ParamInfo {
                name: None,
                class_name: "ArrayProperty".into(),
                writable: false,
            },
            BValue::Array(vec![BValue::Struct(vec![(
                "Child".into(),
                BValue::Object(DRINK),
            )])]),
        )],
    );
    let lines = fixture.lines.clone();
    install(fixture.host).unwrap();
    dispatch_hook(pre, &hook).unwrap();
    slot.set(1);
    let callback = fixture.services.timers.lock().unwrap()[0].1;
    dispatch_delay(callback);
    shutdown();
    let log = read_log(&lines);
    assert!(log.contains("snapshot rejected"), "{log}");
}

#[test]
fn failed_live_parameter_read_does_not_replay_snapshot() {
    let mock = demo();
    let fail = mock.fail_map_read.clone();
    let fixture = fixture(mock);
    fixture.run(
        r#"
        local o=FindFirstOf("BCS_PlayerProgressSubsystem")
        cachedParam=o.SkillDataMap:Find("one")
        assert(cachedParam:get():GetName()=="DrinkData")
    "#,
    );
    fail.set(true);
    fixture.run(
        r#"
        local ok,err=pcall(function() return cachedParam:get() end)
        assert(not ok and tostring(err):find("map slot disappeared"),tostring(err))
    "#,
    );
}

#[test]
fn one_shot_jobs_and_delays_release_lua_registry_values() {
    let fixture = fixture(demo());
    // Install a LoopAsync driver that schedules 4 KiB-payload one-shot jobs & delays and measures Lua heap.
    fixture.run(
        r#"
        _G.samples = {}
        local step = 0
        LoopAsync(1, function()
            step = step + 1
            if step <= 200 then
                local payload = string.rep("x", 8192) .. tostring(step)
                ExecuteInGameThread(function() return #payload end)
                ExecuteWithDelay(1, function() return #payload end)
            else
                collectgarbage("collect")
                collectgarbage("collect")
                print("KB:" .. tostring(math.floor(collectgarbage("count"))))
            end
            return false
        end)
        "#,
    );
    let loop_cb = fixture.services.loops.lock().unwrap()[0].1;
    let services = fixture.services.clone();
    let lines = fixture.lines.clone();
    install(fixture.host).unwrap();

    // Run 200 rounds of scheduling + dispatching (400 one-shot callbacks * 8 KiB = ~3.2 MiB if leaked).
    for _ in 0..200 {
        assert!(dispatch_loop(loop_cb));
        let jobs: Vec<u64> = services.jobs.lock().unwrap().drain(..).collect();
        for j in jobs {
            assert!(dispatch_job(j));
        }
        let timers: Vec<(u64, u64)> = services.timers.lock().unwrap().drain(..).collect();
        for (_, d) in timers {
            assert!(dispatch_delay(d));
        }
    }
    assert!(dispatch_loop(loop_cb));
    shutdown();

    let log = read_log(&lines);
    let kb: i64 = log
        .lines()
        .find_map(|line| line.strip_prefix("KB:"))
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or_else(|| panic!("missing KB line in log: {log}"));
    // Without remove_registry_value, 400 x 8 KiB payloads would pin > 3,200 KB in LUA_REGISTRYINDEX.
    assert!(
        kb < 512,
        "one-shot callbacks leaked into Lua registry: heap={kb} KB (expected < 512 KB)"
    );
}

#[test]
fn pndm_list_dir_lists_sorted_dirs_and_files() {
    let root = std::env::temp_dir().join(format!(
        "pndm-listdir-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(root.join("alpha")).unwrap();
    std::fs::create_dir_all(root.join("beta")).unwrap();
    std::fs::write(root.join("z.json"), "{}").unwrap();
    std::fs::write(root.join("a.lua"), "return 1").unwrap();

    let fixture = fixture(demo());
    let paths = pndm_common::LoaderPaths::from_win64(&root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64"));
    fixture.host.set_paths(&paths).unwrap();
    let root_str = root.to_string_lossy().replace('\\', "/");
    fixture.run(&format!(
        r#"
        local dirs, files, err = PNDM.listDir("{root_str}")
        assert(err == nil, tostring(err))
        assert(#dirs == 2 and dirs[1] == "alpha" and dirs[2] == "beta")
        assert(#files == 2 and files[1] == "a.lua" and files[2] == "z.json")
        local d2, f2, err2 = PNDM.listDir("{root_str}/does-not-exist")
        assert(d2 == nil and f2 == nil and type(err2) == "string")
        "#
    ));
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn pndm_net_fails_soft_without_a_native_backend() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        assert(type(PndmNet) == "table")
        local ok, reason = PndmNet.available()
        assert(ok == false and type(reason) == "string" and #reason > 0)
        local st = PndmNet.status()
        assert(st.available == false and st.dllLoaded == false)
        assert(PndmNet.localId() == nil)
        local ok2, err2 = PndmNet.createLobby({ type = "friends", maxMembers = 2 })
        assert(ok2 == false and type(err2) == "string")
        local ok3, err3 = PndmNet.send("76561198000000002", 0, "hi")
        assert(ok3 == false and type(err3) == "string")
        local ok4 = PndmNet.leaveLobby()
        assert(ok4 == true)
        local polled = PndmNet.poll()
        assert(type(polled.events) == "table" and #polled.events == 0)
        assert(type(polled.messages) == "table" and #polled.messages == 0)
        "#,
    );
}

#[test]
fn pndm_net_forwards_lobby_and_p2p_and_pumps_on_game_thread() {
    let net = MockNet::new();
    let services = MockServices::with_net(net.clone());
    let lines = Arc::new(Mutex::new(Vec::<String>::new()));
    let logger_lines = lines.clone();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
        logger_lines.lock().unwrap().push(line.to_string());
    }));
    let host = LuaHost::new(Box::new(demo()), services, logger).unwrap();
    host.run_script(
        r#"
        local ok, err = PndmNet.available()
        assert(ok == true and err == nil, tostring(err))
        assert(PndmNet.localId() == "76561198000000001")
        assert(PndmNet.personaName() == "PlayerOne")

        -- Bad arguments fail soft without throwing
        local b1, e1 = PndmNet.createLobby({ maxMembers = 999 })
        assert(b1 == false and type(e1) == "string")
        local b2, e2 = PndmNet.send("not-an-id", 0, "x")
        assert(b2 == false and type(e2) == "string")
        local b3, e3 = PndmNet.send("76561198000000002", 0, string.rep("a", PndmNet.maxWirePayloadBytes + 1))
        assert(b3 == false and type(e3) == "string")

        assert(PndmNet.createLobby({ type = "friends", maxMembers = 4 }))
        assert(PndmNet.setLobbyData("mode", "coop"))
        assert(PndmNet.getLobbyData("mode") == "coop")
        assert(PndmNet.inviteOverlay())
        local members = PndmNet.getLobbyMembers()
        assert(#members == 1 and members[1].isOwner == true and members[1].isLocal == true)

        assert(PndmNet.send("76561198000000002", 0, "hello\0world", { reliable = true }))

        _G.pumped = { events = {}, messages = {} }
        PndmNet.setAcceptSessions(true)
        PndmNet.setPumpCallback(function(batch)
            for _, ev in ipairs(batch.events) do
                _G.pumped.events[#_G.pumped.events + 1] = ev.type
            end
            for _, msg in ipairs(batch.messages) do
                _G.pumped.messages[#_G.pumped.messages + 1] = msg.peerId .. ":" .. msg.payload
            end
            print("PUMPED:" .. #_G.pumped.events .. ":" .. #_G.pumped.messages)
        end)
        "#,
        "pndm_net_test",
    )
    .unwrap();

    assert_eq!(net.sent_packets().len(), 1);
    assert_eq!(net.sent_packets()[0].payload, b"hello\0world");
    assert_eq!(net.invite_overlays().len(), 1);
    assert!(net.accept_sessions_enabled());

    net.push_event(NetEvent::MemberJoined {
        lobby_id: 109775241000000001,
        member_id: 76561198000000002,
        name: "PlayerTwo".to_string(),
    });
    net.push_message(NetMessage {
        peer_id: 76561198000000002,
        channel: 0,
        payload: b"pong!".to_vec(),
        reliable: true,
        received_usec: 42,
    });

    install(host).unwrap();
    pump_net();
    shutdown();

    let log = read_log(&lines);
    assert!(log.contains("PUMPED:3:1"), "unexpected pump log: {log}");
}

#[test]
fn pndm_bridge_fails_soft_without_a_native_backend() {
    let fixture = fixture(demo());
    fixture.run(
        r#"
        assert(type(PndmBridge) == "table")
        local ok, reason = PndmBridge.available()
        assert(ok == false and type(reason) == "string" and #reason > 0)
        local st = PndmBridge.status()
        assert(st.available == false and st.enabled == false and st.listening == false)
        local ok2, err2 = PndmBridge.emit("Mod:event", "{}")
        assert(ok2 == false and type(err2) == "string")
        local polled = PndmBridge.poll()
        assert(type(polled.messages) == "table" and #polled.messages == 0)
        assert(PndmBridge.setPumpCallback(nil) == true)
        assert(type(PndmBridge.threadId()) == "number")
        assert(PndmBridge.maxFrameBytes == 65536)
        assert(PndmBridge.maxTopicBytes == 128)
        assert(PndmBridge.maxNamespaceBytes == 192)
        assert(PndmBridge.maxClients == 32)
        assert(PndmBridge.defaultPort == 17321)
        "#,
    );
}

#[test]
fn pndm_bridge_forwards_events_and_pumps_on_game_thread() {
    let bridge = pndm_lua::MockBridge::new();
    let services = MockServices::with_bridge(bridge.clone());
    let lines = Arc::new(Mutex::new(Vec::<String>::new()));
    let logger_lines = lines.clone();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
        logger_lines.lock().unwrap().push(line.to_string());
    }));
    let host = LuaHost::new(Box::new(demo()), services, logger).unwrap();
    host.run_script(
        r#"
        local ok, err = PndmBridge.available()
        assert(ok == true and err == nil, tostring(err))
        local st = PndmBridge.status()
        assert(st.available == true and st.enabled == true and st.listening == true)
        assert(st.address == "127.0.0.1" and st.port == 17321)

        -- Bad arguments fail soft without throwing.
        local b1, e1 = PndmBridge.emit("", "{}")
        assert(b1 == false and type(e1) == "string")
        local b2, e2 = PndmBridge.emit("Mod:event", "not json")
        assert(b2 == false and type(e2) == "string")
        local b3, e3 = PndmBridge.emit("Mod:event", nil)
        assert(b3 == true and e3 == nil)

        assert(PndmBridge.emit("Mod:event", "{\"a\":1,\"b\":null}"))
        local beforeThread = PndmBridge.threadId()
        assert(type(beforeThread) == "number")
        _G.pumped = {}
        PndmBridge.setPumpCallback(function(batch)
            local tid = PndmBridge.threadId()
            local rows = {}
            for _, msg in ipairs(batch.messages) do
                rows[#rows + 1] = msg.topic .. ":" .. tostring(msg.data.k) .. ":" ..
                    tostring(msg.data.nilValue) .. ":" .. tostring(msg.clientId) .. ":" ..
                    tostring(msg.frameBytes) .. ":" .. type(msg.data)
            end
            print("BRIDGE_PUMPED:" .. #rows .. ":" .. tostring(tid == beforeThread)
                .. ":" .. table.concat(rows, ","))
        end)
        "#,
        "pndm_bridge_test",
    )
    .unwrap();

    let emitted = bridge.emitted();
    assert_eq!(emitted.len(), 2);
    assert_eq!(emitted[0].topic, "Mod:event");
    assert_eq!(emitted[0].data_json, "null");
    assert_eq!(emitted[1].data_json, "{\"a\":1,\"b\":null}");

    bridge.push_message(
        "Mod:cmd",
        serde_json::json!({"k": "v", "nilValue": null}),
        9,
        33,
    );
    bridge.push_message("Mod:other", serde_json::json!([1, 2]), 10, 44);

    install(host).unwrap();
    pndm_lua::pump_bridge();
    shutdown();

    let log = read_log(&lines);
    assert!(log.contains("BRIDGE_PUMPED:2:true:"), "unexpected bridge log: {log}");
    assert!(log.contains("Mod:cmd:v:nil:9:33:table"), "unexpected bridge log: {log}");
    assert!(log.contains("Mod:other:nil:nil:10:44:table"), "unexpected bridge log: {log}");
}

#[test]
fn pndm_install_update_invokes_service_and_reports_unavailable_cleanly() {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let services = MockServices::new();
    let host = LuaHost::new(
        Box::new(demo()),
        services.clone(),
        Arc::new(pndm_lua::NullLogger),
    )
    .unwrap();

    // Unavailable by default: returns (false, reason) and still records the service call.
    host.run_script(
        r#"
        assert(type(PNDM) == "table" and type(PNDM.installUpdate) == "function")
        assert(type(PNDM.monotonicSeconds) == "function")
        local t0 = PNDM.monotonicSeconds()
        local t1 = PNDM.monotonicSeconds()
        assert(type(t0) == "number" and t0 >= 0 and type(t1) == "number" and t1 >= t0)
        local ok, reason = PNDM.installUpdate()
        assert(ok == false and type(reason) == "string" and #reason > 0, tostring(reason))
        "#,
        "install_update_unavailable",
    )
    .unwrap();
    assert_eq!(services.install_update_calls.load(Ordering::Relaxed), 1);

    // Wired handler: returns (true) on start and (false, reason) when busy.
    let handler_calls = Arc::new(AtomicUsize::new(0));
    let handler_calls_clone = handler_calls.clone();
    services.set_install_update(move || {
        let call = handler_calls_clone.fetch_add(1, Ordering::Relaxed);
        if call == 0 {
            Ok(())
        } else {
            Err("update installation is already in progress".into())
        }
    });

    host.run_script(
        r##"
        local n1 = select("#", PNDM.installUpdate())
        assert(n1 == 1, "expected single true return, got " .. n1)
        local ok2, reason2 = PNDM.installUpdate()
        assert(ok2 == false and reason2 == "update installation is already in progress", tostring(reason2))
        "##,
        "install_update_wired",
    )
    .unwrap();
    assert_eq!(handler_calls.load(Ordering::Relaxed), 2);
    assert_eq!(services.install_update_calls.load(Ordering::Relaxed), 3);
}

#[test]
fn pndm_bridge_shared_budget_denies_at_exhaustion_and_keeps_pending_fifo() {
    let bridge = pndm_lua::MockBridge::new();
    let services = MockServices::with_bridge(bridge.clone());
    let lines = Arc::new(Mutex::new(Vec::<String>::new()));
    let logger_lines = lines.clone();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
        logger_lines.lock().unwrap().push(line.to_string());
    }));
    let host = LuaHost::new(Box::new(demo()), services, logger).unwrap();
    host.run_script(
        r#"
        PndmBridge.setPumpCallback(function(batch)
            local rows = {}
            for _, msg in ipairs(batch.messages) do
                rows[#rows + 1] = msg.topic .. ":" .. tostring(msg.data.k)
            end
            print("H40_PUMP:" .. table.concat(rows, ","))
        end)
        "#,
        "h40_pump_setup",
    )
    .unwrap();

    // Explicit emit at exhaustion fails before accepting and is not emitted.
    pndm_lua::set_bridge_budget_limit(1);
    pndm_lua::begin_tick();
    host.run_script(
        r#"
        assert(PndmBridge._spend(1) == true)
        local ok, reason = PndmBridge.emit("Mod:event", "{\"n\":1}")
        assert(ok == false and type(reason) == "string", tostring(reason))
        local hasBudget = tostring(reason):find("budget", 1, true) ~= nil
        print("H40_DENY:" .. tostring(ok) .. ":" .. tostring(hasBudget))
        "#,
        "h40_deny",
    )
    .unwrap();
    assert!(bridge.emitted().is_empty());

    // Explicit raw poll returns a bounded FIFO prefix and leaves the rest in
    // the native inbox without incrementing dropped counters.
    bridge.push_message("Mod:a", serde_json::json!({"k": "a", "text": "one"}), 7, 40);
    bridge.push_message("Mod:b", serde_json::json!({"k": "b", "text": "two"}), 8, 40);
    pndm_lua::set_bridge_budget_limit(2);
    pndm_lua::begin_tick();
    host.run_script(
        r#"
        local batch = PndmBridge.poll()
        local rows = {}
        for _, msg in ipairs(batch.messages) do
            rows[#rows + 1] = msg.topic .. ":" .. tostring(msg.data.k)
        end
        print("H40_RAW:" .. #batch.messages .. ":" .. table.concat(rows, ","))
        "#,
        "h40_raw_first",
    )
    .unwrap();
    let status = bridge.status();
    assert!(status.messages_deferred >= 1, "status={status:?}");
    assert_eq!(status.messages_dropped, 0);
    pndm_lua::begin_tick();
    host.run_script(
        r#"
        local batch = PndmBridge.poll()
        local rows = {}
        for _, msg in ipairs(batch.messages) do
            rows[#rows + 1] = msg.topic .. ":" .. tostring(msg.data.k)
        end
        print("H40_RAW:" .. #batch.messages .. ":" .. table.concat(rows, ","))
        "#,
        "h40_raw_second",
    )
    .unwrap();

    // Pump-callback delivery uses the same epoch budget and preserves the
    // polled batch for the next tick instead of dropping it.
    install(host).unwrap();
    bridge.push_message("Mod:c", serde_json::json!({"k": "c"}), 9, 20);
    bridge.push_message("Mod:d", serde_json::json!({"k": "d"}), 10, 20);
    pndm_lua::set_bridge_budget_limit(2);
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();
    pndm_lua::set_bridge_budget_limit(2);
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();
    for _ in 0..8 {
        pndm_lua::begin_tick();
        pndm_lua::pump_bridge();
    }

    let log = read_log(&lines);
    assert!(log.contains("H40_DENY:false:true"), "unexpected log: {log}");
    assert!(log.contains("H40_RAW:1:Mod:a:a"), "unexpected log: {log}");
    assert!(log.contains("H40_RAW:1:Mod:b:b"), "unexpected log: {log}");
    assert!(log.contains("H40_PUMP:Mod:c:c"), "unexpected log: {log}");
    assert!(log.contains("H40_PUMP:Mod:d:d"), "unexpected log: {log}");
    let c_pos = log.find("H40_PUMP:Mod:c:c").unwrap();
    let d_pos = log.find("H40_PUMP:Mod:d:d").unwrap();
    assert!(c_pos < d_pos, "pump order changed: {log}");
    let status = bridge.status();
    assert_eq!(status.messages_dropped, 0);
    assert_eq!(status.messages_delivered, 4);
    shutdown();
    pndm_lua::set_bridge_budget_limit(1_048_576);
}

#[test]
fn pndm_bridge_tick_pump_resumes_lua_deferred_handlers_without_new_traffic() {
    use std::path::PathBuf;

    let bridge = pndm_lua::MockBridge::new();
    let services = MockServices::with_bridge(bridge.clone());
    let lines = Arc::new(Mutex::new(Vec::<String>::new()));
    let logger_lines = lines.clone();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
        logger_lines.lock().unwrap().push(line.to_string());
    }));
    let host = LuaHost::new(Box::new(demo()), services, logger).unwrap();
    let scripts = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../loader/PandemoniumLoader/Scripts");
    host.set_package_path(&scripts).unwrap();
    host.run_script(
        r#"
        local bridgeMod = require("api.bridge")
        local m = { id = "H40Tick", enabled = true, cleanups = {} }
        local api = { shared = {}, bridgeBackend = PndmBridge }
        local facade = bridgeMod.forMod(m, api)
        _G.H40_ORDER = {}
        for i = 1, 3 do
            facade.onMessage("cmd", function()
                _G.H40_ORDER[#_G.H40_ORDER + 1] = i
                print("H40_HANDLER:" .. tostring(i))
            end)
        end
        "#,
        "h40_tick_setup",
    )
    .unwrap();

    install(host).unwrap();
    bridge.push_message("H40Tick:cmd", serde_json::json!({"n": 1}), 4, 30);

    // Tick 1: native poll spends the whole small epoch on the message itself,
    // so delivery is preserved as native-pending work.
    pndm_lua::set_bridge_budget_limit(1);
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();
    assert_eq!(bridge.status().messages_delivered, 1);

    // Tick 2: the batch reaches Lua, where two handler starts fit and the
    // third is deferred by the shared Lua allowance.
    pndm_lua::set_bridge_budget_limit(2);
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();

    // Tick 3: no new native traffic arrives.  The production tick pump must
    // still invoke the Lua pump callback so the pending third handler resumes.
    pndm_lua::set_bridge_budget_limit(2);
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();
    // One more quiescent tick must not duplicate anything.
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();

    shutdown();
    let log = read_log(&lines);
    assert!(log.contains("H40_HANDLER:1"), "unexpected log: {log}");
    assert!(log.contains("H40_HANDLER:2"), "unexpected log: {log}");
    assert!(log.contains("H40_HANDLER:3"), "unexpected log: {log}");
    let one = log.find("H40_HANDLER:1").unwrap();
    let two = log.find("H40_HANDLER:2").unwrap();
    let three = log.find("H40_HANDLER:3").unwrap();
    assert!(one < two && two < three, "handler FIFO changed: {log}");
    assert_eq!(log.matches("H40_HANDLER:1").count(), 1, "log: {log}");
    assert_eq!(log.matches("H40_HANDLER:2").count(), 1, "log: {log}");
    assert_eq!(log.matches("H40_HANDLER:3").count(), 1, "log: {log}");
    let status = bridge.status();
    assert_eq!(status.messages_dropped, 0);
    assert_eq!(status.messages_delivered, 1);
    pndm_lua::set_bridge_budget_limit(1_048_576);
}

#[test]
fn pndm_bridge_pending_pump_batch_is_bounded_by_the_current_epoch() {
    let bridge = pndm_lua::MockBridge::new();
    let services = MockServices::with_bridge(bridge.clone());
    let lines = Arc::new(Mutex::new(Vec::<String>::new()));
    let logger_lines = lines.clone();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
        logger_lines.lock().unwrap().push(line.to_string());
    }));
    let host = LuaHost::new(Box::new(demo()), services, logger).unwrap();
    host.run_script(
        r#"
        PndmBridge.setPumpCallback(function(batch)
            local rows = {}
            for _, msg in ipairs(batch.messages) do
                rows[#rows + 1] = msg.topic .. ":" .. tostring(msg.data.k)
            end
            print("H40_BOUND:" .. #batch.messages .. ":" .. table.concat(rows, ","))
        end)
        "#,
        "h40_bound_setup",
    )
    .unwrap();
    install(host).unwrap();
    for name in ["a", "b", "c"] {
        bridge.push_message(
            format!("Mod:{name}"),
            serde_json::json!({"k": name}),
            1,
            20,
        );
    }
    // Polling all three spends the epoch while removing them from the native
    // inbox; delivery is held in the shared pending FIFO.
    pndm_lua::set_bridge_budget_limit(21);
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();
    assert_eq!(bridge.status().messages_delivered, 3);
    // One unit per tick must deliver exactly one pending message per epoch.
    for _ in 0..2 {
        pndm_lua::set_bridge_budget_limit(1);
        pndm_lua::begin_tick();
        pndm_lua::pump_bridge();
    }
    pndm_lua::set_bridge_budget_limit(1);
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();
    shutdown();
    let log = read_log(&lines);
    assert!(log.contains("H40_BOUND:1:Mod:a:a"), "unexpected log: {log}");
    assert!(log.contains("H40_BOUND:1:Mod:b:b"), "unexpected log: {log}");
    assert!(log.contains("H40_BOUND:1:Mod:c:c"), "unexpected log: {log}");
    let a = log.find("H40_BOUND:1:Mod:a:a").unwrap();
    let b = log.find("H40_BOUND:1:Mod:b:b").unwrap();
    let c = log.find("H40_BOUND:1:Mod:c:c").unwrap();
    assert!(a < b && b < c, "pending pump FIFO changed: {log}");
    assert!(!log.contains("H40_BOUND:3:"), "pending batch ignored budget: {log}");
    assert_eq!(bridge.status().messages_dropped, 0);
    pndm_lua::set_bridge_budget_limit(1_048_576);
}

#[test]
fn pndm_bridge_raw_poll_charges_pending_delivery_in_current_epoch() {
    let bridge = pndm_lua::MockBridge::new();
    let services = MockServices::with_bridge(bridge.clone());
    let lines = Arc::new(Mutex::new(Vec::<String>::new()));
    let logger_lines = lines.clone();
    let logger: Arc<dyn Logger> = Arc::new(FnLogger(move |line: &str| {
        logger_lines.lock().unwrap().push(line.to_string());
    }));
    let host = LuaHost::new(Box::new(demo()), services, logger).unwrap();
    host.run_script(
        r#"
        PndmBridge.setPumpCallback(function(batch)
            print("H40_PUMP:" .. tostring(#batch.messages))
        end)
        _G.H40_RAW_JOB = ExecuteInGameThread(function()
            local batch = PndmBridge.poll()
            local st = PndmBridge.status()
            print("H40_PENDING_RAW:" .. tostring(#batch.messages) .. ":" ..
                tostring(st.budgetRemaining) .. ":" .. tostring(st.budgetExhaustions))
        end)
        assert(type(_G.H40_RAW_JOB) == "number")
        "#,
        "h40_raw_pending_setup",
    )
    .unwrap();
    install(host).unwrap();
    bridge.push_message("Mod:p", serde_json::json!({"n": 1}), 1, 20);
    pndm_lua::set_bridge_budget_limit(1);
    pndm_lua::begin_tick();
    pndm_lua::pump_bridge();
    // Native poll removed the message but spent the epoch, so it is held as
    // native-pending work for a later delivery.
    assert_eq!(bridge.status().messages_delivered, 1);
    assert!(bridge.status().event_frames_queued == 0);

    pndm_lua::set_bridge_budget_limit(1);
    pndm_lua::begin_tick();
    assert!(dispatch_job(1));
    shutdown();
    let log = read_log(&lines);
    assert!(log.contains("H40_PENDING_RAW:1:0:"), "unexpected log: {log}");
    assert!(!log.contains("H40_PUMP:"), "unexpected pump callback: {log}");
    let status = bridge.status();
    assert_eq!(status.messages_dropped, 0);
    pndm_lua::set_bridge_budget_limit(1_048_576);
}
