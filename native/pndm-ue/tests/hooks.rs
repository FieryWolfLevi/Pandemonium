//! M4: ProcessEvent dispatch, skip-original semantics, native Func restore and
//! object-create class derivation, on the synthetic UE5 scene.

mod common;

use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

use common::{
    install_function, scene, ParamDef, Scene, Spec, CPF_PARM, CPF_RETURN_PARM, FUNC_NATIVE,
};
use pndm_scan::layout::{GUObjectArrayLayout, Memory};
use pndm_ue::{
    class_is_a, dispatch_process_event, dispatch_process_event_with_delegates, DelegateRegistry,
    HookRegistry, Layouts, NameSource, NativeHookRegistry, NotifyId, ObjPtr, ObjectArray,
    ObjectCreateRegistry, Reflection, Value,
};
use pndm_ue::{EngineOps, FunctionParamInfo};

struct Ops {
    names: HashMap<(u32, u32), String>,
}

impl Ops {
    fn new(scene: &Scene) -> Self {
        let names = scene
            .world
            .names()
            .iter()
            .map(|(index, name)| ((*index, 0), name.clone()))
            .collect();
        Self { names }
    }
}

impl NameSource for Ops {
    fn base_name(&self, comparison_index: u32) -> Option<String> {
        self.fname_to_string(comparison_index, 0)
    }
}

impl EngineOps for Ops {
    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        self.names
            .iter()
            .find(|(_, value)| value.as_str() == name)
            .map(|(key, _)| *key)
    }

    fn fname_to_string(&self, comparison_index: u32, number: u32) -> Option<String> {
        let base = self.names.get(&(comparison_index, 0))?.clone();
        Some(if number == 0 {
            base
        } else {
            format!("{base}_{}", number - 1)
        })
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

fn hook_target(scene: &mut Scene, name: &str) -> usize {
    let function = scene.world.make_object(name, scene.function_class, 0);
    let params = [
        ParamDef {
            name: "Amount",
            class: "IntProperty",
            element_size: 4,
            offset: 0,
            flags: CPF_PARM,
        },
        ParamDef {
            name: "ReturnValue",
            class: "IntProperty",
            element_size: 4,
            offset: 4,
            flags: CPF_PARM | CPF_RETURN_PARM,
        },
    ];
    let classes = scene.classes.clone();
    install_function(
        &mut scene.world,
        &scene.spec,
        &classes,
        function,
        0,
        0x1000,
        &params,
    );
    function
}

#[test]
fn process_event_fast_path_calls_original_without_callbacks() {
    let mut scene = scene(Spec::ue5());
    let function = hook_target(&mut scene, "FastFunc");
    let ops = Ops::new(&scene);
    let registry = HookRegistry::new();
    let mut parms = [0u8; 8];
    let mut called = 0usize;

    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        function,
        parms.as_mut_ptr(),
        &mut || called += 1,
    );
    assert_eq!(called, 1);
    assert!(!registry.has_hook(function));
}

#[test]
fn delegate_dispatch_uses_the_signature_layout_and_skips_the_helper() {
    let mut scene = scene(Spec::ue5());
    let signature = hook_target(&mut scene, "DelegateSignature");
    let helper = scene
        .world
        .make_object("DelegateHelper", scene.function_class, 0);
    let classes = scene.classes.clone();
    install_function(
        &mut scene.world,
        &scene.spec,
        &classes,
        helper,
        0,
        0x2000,
        &[],
    );
    let ops = Ops::new(&scene);
    let hooks = HookRegistry::new();
    let delegates = DelegateRegistry::new();
    let seen = Arc::new(AtomicUsize::new(0));
    let sink = seen.clone();
    let id = delegates.register(
        0x5000,
        helper,
        move || Some(signature),
        Arc::new(move |ctx| {
            if let Some(Value::Int32(value)) = ctx.read_param_named("Amount") {
                sink.store(value as usize, Ordering::SeqCst);
            }
        }),
    );
    assert!(delegates.has_binding(0x5000, helper));

    let mut parms = [0u8; 8];
    parms[0..4].copy_from_slice(&7i32.to_le_bytes());
    let mut original_calls = 0usize;
    dispatch_process_event_with_delegates(
        &hooks,
        Some(&delegates),
        &scene.layouts,
        &scene.world,
        &ops,
        0x5000,
        helper,
        parms.as_mut_ptr(),
        &mut || original_calls += 1,
    );
    assert_eq!(seen.load(Ordering::SeqCst), 7);
    assert_eq!(original_calls, 0);

    assert!(delegates.unregister(id));
    assert!(!delegates.has_binding(0x5000, helper));
}

#[test]
fn post_hook_reads_param_and_rewrites_return() {
    let mut scene = scene(Spec::ue5());
    let function = hook_target(&mut scene, "PostFunc");
    let ops = Ops::new(&scene);
    let registry = HookRegistry::new();

    let seen_amount = Arc::new(AtomicUsize::new(0));
    let seen_return = Arc::new(AtomicUsize::new(0));
    let amount = seen_amount.clone();
    let ret = seen_return.clone();
    registry.register(
        function,
        Vec::new(),
        vec![Arc::new(move |ctx| {
            if let Some(Value::Int32(value)) = ctx.read_param_named("Amount") {
                amount.store(value as usize, Ordering::SeqCst);
            }
            if let Some(Value::Int32(value)) = ctx.return_value() {
                if value != 0 {
                    ret.store(1, Ordering::SeqCst);
                }
            }
            ctx.write_return(&Value::Int32(1)).unwrap();
        })],
    );

    let mut parms = [0u8; 8];
    parms[0..4].copy_from_slice(&7i32.to_le_bytes());
    let mut original_calls = 0usize;
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        function,
        parms.as_mut_ptr(),
        &mut || {
            original_calls += 1;
            parms[4..8].copy_from_slice(&1i32.to_le_bytes()); // the original returns 1
        },
    );
    assert_eq!(original_calls, 1);
    assert_eq!(seen_amount.load(Ordering::SeqCst), 7);
    assert_eq!(seen_return.load(Ordering::SeqCst), 1);
    // The callback rewrote the same value the original wrote.
    assert_eq!(i32::from_le_bytes(parms[4..8].try_into().unwrap()), 1);
}

#[test]
fn pre_hook_skip_original_still_runs_post() {
    let mut scene = scene(Spec::ue5());
    let function = hook_target(&mut scene, "SkipFunc");
    let ops = Ops::new(&scene);
    let registry = HookRegistry::new();
    let post_ran = Arc::new(AtomicUsize::new(0));
    let post_amount = Arc::new(AtomicUsize::new(0));

    let post = post_ran.clone();
    let amount = post_amount.clone();
    registry.register(
        function,
        vec![Arc::new(|ctx| {
            // A skip still lets post callbacks observe parameter writes.
            ctx.write_param_named("Amount", &Value::Int32(9)).unwrap();
            ctx.write_return(&Value::Int32(0)).unwrap();
            ctx.request_skip_original();
        })],
        vec![Arc::new(move |ctx| {
            if let Some(Value::Int32(value)) = ctx.read_param_named("Amount") {
                amount.store(value as usize, Ordering::SeqCst);
            }
            post.fetch_add(1, Ordering::SeqCst);
        })],
    );

    let mut parms = [0u8; 8];
    let mut original_calls = 0usize;
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        function,
        parms.as_mut_ptr(),
        &mut || original_calls += 1,
    );
    assert_eq!(original_calls, 0, "skip_original must not call the target");
    assert_eq!(post_ran.load(Ordering::SeqCst), 1, "post still runs");
    assert_eq!(
        i32::from_le_bytes(parms[4..8].try_into().unwrap()),
        0,
        "pre callback synthesised the return"
    );
    assert_eq!(
        post_amount.load(Ordering::SeqCst),
        9,
        "post callback sees the pre parameter write"
    );
}

#[test]
fn unregistered_hook_stops_dispatching_and_frees_the_slot() {
    let mut scene = scene(Spec::ue5());
    let function = hook_target(&mut scene, "RemoveFunc");
    let ops = Ops::new(&scene);
    let registry = HookRegistry::new();
    let pre_ran = Arc::new(AtomicUsize::new(0));
    let post_ran = Arc::new(AtomicUsize::new(0));

    let pre = pre_ran.clone();
    let post = post_ran.clone();
    let id = registry.register(
        function,
        vec![Arc::new(move |_ctx| {
            pre.fetch_add(1, Ordering::SeqCst);
        })],
        vec![Arc::new(move |_ctx| {
            post.fetch_add(1, Ordering::SeqCst);
        })],
    );
    assert_eq!(registry.callback_count(function), 2);

    let mut parms = [0u8; 8];
    // First dispatch runs both callbacks.
    let mut original_calls = 0usize;
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        function,
        parms.as_mut_ptr(),
        &mut || original_calls += 1,
    );
    assert_eq!(original_calls, 1);
    assert_eq!(pre_ran.load(Ordering::SeqCst), 1);
    assert_eq!(post_ran.load(Ordering::SeqCst), 1);

    // Removing the registration frees the function slot entirely: dispatch is
    // back on the unregistered fast path and no callback runs.
    assert!(registry.unregister(id));
    assert!(!registry.has_hook(function));
    assert_eq!(registry.callback_count(function), 0);
    let mut original_calls = 0usize;
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        function,
        parms.as_mut_ptr(),
        &mut || original_calls += 1,
    );
    assert_eq!(original_calls, 1);
    assert_eq!(pre_ran.load(Ordering::SeqCst), 1);
    assert_eq!(post_ran.load(Ordering::SeqCst), 1);
    assert!(!registry.unregister(id), "a second removal is a no-op");
}

#[test]
fn panicking_pre_callback_still_calls_the_original() {
    let mut scene = scene(Spec::ue5());
    let function = hook_target(&mut scene, "PanicFunc");
    let ops = Ops::new(&scene);
    let registry = HookRegistry::new();
    let post_ran = Arc::new(AtomicUsize::new(0));

    let post = post_ran.clone();
    registry.register(
        function,
        vec![Arc::new(|_ctx| panic!("pre callback panic"))],
        vec![Arc::new(move |_ctx| {
            post.fetch_add(1, Ordering::SeqCst);
        })],
    );

    let mut parms = [0u8; 8];
    let mut original_calls = 0usize;
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        function,
        parms.as_mut_ptr(),
        &mut || original_calls += 1,
    );
    assert_eq!(original_calls, 1, "the original still runs");
    assert_eq!(
        post_ran.load(Ordering::SeqCst),
        1,
        "later callbacks still run"
    );
}

#[test]
fn native_func_swap_writes_and_restores_exactly() {
    let mut scene = scene(Spec::ue5());
    let function = scene
        .world
        .make_object("NativeFunc", scene.function_class, 0);
    let classes = scene.classes.clone();
    const ORIGINAL: usize = 0x6fff_0000_1111;
    install_function(
        &mut scene.world,
        &scene.spec,
        &classes,
        function,
        FUNC_NATIVE,
        ORIGINAL,
        &[],
    );
    let slot = function + scene.spec.ufunction.func as usize;
    assert_eq!(scene.world.read_u64(slot), ORIGINAL as u64);

    let registry = NativeHookRegistry::new();
    let mut writer =
        |addr: usize, value: usize| scene.world.write_into(addr, &(value as u64).to_le_bytes());

    const THUNK: usize = 0x6fff_0000_2222;
    let id = registry.new_id();
    registry
        .install(
            id,
            &scene.layouts,
            &scene.world,
            function,
            THUNK,
            &mut writer,
            vec![],
            vec![],
        )
        .unwrap();
    assert_eq!(scene.world.read_u64(slot), THUNK as u64);
    assert_eq!(registry.original(id), Some(ORIGINAL));

    // A duplicate registration is rejected while the swap is active.
    assert!(registry
        .install(
            registry.new_id(),
            &scene.layouts,
            &scene.world,
            function,
            THUNK,
            &mut writer,
            vec![],
            vec![],
        )
        .is_err());

    registry.unhook(id, &mut writer).unwrap();
    assert_eq!(scene.world.read_u64(slot), ORIGINAL as u64);
    assert!(!registry.has_hook(function));
    assert!(registry.unhook(id, &mut writer).is_err());
}

#[test]
fn native_swap_rejects_non_native_functions() {
    let mut scene = scene(Spec::ue5());
    let function = scene
        .world
        .make_object("BlueprintFunc", scene.function_class, 0);
    let classes = scene.classes.clone();
    install_function(
        &mut scene.world,
        &scene.spec,
        &classes,
        function,
        0,
        0x6fff_0000_3333,
        &[],
    );
    let registry = NativeHookRegistry::new();
    let mut writer = |_addr: usize, _value: usize| true;
    assert!(registry
        .install(
            registry.new_id(),
            &scene.layouts,
            &scene.world,
            function,
            0x6fff_0000_4444,
            &mut writer,
            vec![],
            vec![],
        )
        .is_err());
}

#[test]
fn class_derivation_walks_super_struct() {
    let scene = scene(Spec::ue5());
    let layouts = scene.layouts;
    assert!(class_is_a(
        &scene.world,
        &layouts,
        scene.pawn_class,
        scene.object_class
    ));
    assert!(class_is_a(
        &scene.world,
        &layouts,
        scene.pawn_class,
        scene.actor_class
    ));
    assert!(class_is_a(
        &scene.world,
        &layouts,
        scene.pawn_class,
        scene.pawn_class
    ));
    assert!(!class_is_a(
        &scene.world,
        &layouts,
        scene.actor_class,
        scene.pawn_class
    ));
    assert!(!class_is_a(
        &scene.world,
        &layouts,
        scene.object_class,
        scene.actor_class
    ));
}

#[test]
fn create_registry_matches_base_and_derived_classes() {
    let scene = scene(Spec::ue5());
    let registry = ObjectCreateRegistry::new();
    let hits = Arc::new(AtomicUsize::new(0));
    let hits_cb = hits.clone();
    let id: NotifyId = registry.register(
        scene.actor_class,
        false,
        Arc::new(move |_object| {
            hits_cb.fetch_add(1, Ordering::SeqCst);
        }),
    );
    let mut delivered = Vec::new();
    registry.dispatch(
        &scene.layouts,
        &scene.world,
        scene.instance,
        scene.actor_class,
        &mut |_entry, object| delivered.push(object),
    );
    assert_eq!(delivered, vec![scene.instance]);
    assert_eq!(
        hits.load(Ordering::SeqCst),
        0,
        "queued callback is not run inline"
    );

    // Dispatch itself must not match an unrelated class.
    let mut unrelated = 0;
    registry.dispatch(
        &scene.layouts,
        &scene.world,
        scene.instance,
        scene.object_class,
        &mut |_entry, _object| unrelated += 1,
    );
    assert_eq!(unrelated, 0);
    assert!(registry.unregister(id));
    assert!(registry.is_empty());
    // A removed listener is no longer delivered to.
    let mut after_removal = 0;
    registry.dispatch(
        &scene.layouts,
        &scene.world,
        scene.instance,
        scene.actor_class,
        &mut |_entry, _object| after_removal += 1,
    );
    assert_eq!(after_removal, 0);
}

#[test]
fn template_filter_rejects_class_trees_but_keeps_live_widgets() {
    let mut scene = scene(Spec::ue5());
    let class_class = scene.world.read_u64(scene.object_class + 0x10) as usize;
    let widget_metaclass = scene
        .world
        .make_object("WidgetBlueprintGeneratedClass", class_class, 0);
    let widget_tree_class = scene.world.make_object("WidgetTree", class_class, 0);
    let wb_class = scene.world.make_object("WB_Title_C", widget_metaclass, 0);
    let live_tree = scene.world.make_object("WidgetTree", widget_tree_class, 0);
    let live_text = scene.world.make_object("LabelText", wb_class, live_tree);
    let template_tree = scene
        .world
        .make_object("WidgetTree", widget_tree_class, wb_class);
    let template_text = scene
        .world
        .make_object("LabelText", wb_class, template_tree);

    let gu = scene.world.alloc(0x20, 8);
    let objects = scene.world.alloc(8, 8);
    let chunk = scene.world.alloc(0x18 * 8, 8);
    let objects_in_array = [
        scene.object_class,
        scene.actor_class,
        class_class,
        wb_class,
        widget_metaclass,
        live_tree,
        live_text,
        template_text,
    ];
    for (index, object) in objects_in_array.iter().enumerate() {
        scene.world.u64(chunk + index * 0x18 + 8, *object as u64);
    }
    scene.world.u64(gu, objects as u64);
    scene.world.u64(objects, chunk as u64);
    scene.world.u32(gu + 8, objects_in_array.len() as u32);
    let layout = GUObjectArrayLayout {
        objects_offset: 0,
        num_elements_offset: 8,
        max_elements_offset: 12,
        num_chunks_offset: 16,
        max_chunks_offset: 20,
        item_size: 0x18,
        object_offset: 8,
        chunk_size: 1024,
    };
    let array = ObjectArray::new(&scene.world, gu, layout);
    let ops = Ops::new(&scene);
    let mut reflection = Reflection::new(array, ops).with_layouts(scene.layouts);

    assert!(!reflection.is_template_object(ObjPtr::from_raw(live_text)));
    assert!(!reflection.is_template_object(ObjPtr::from_raw(live_tree)));
    assert!(reflection.is_template_object(ObjPtr::from_raw(wb_class)));
    assert!(reflection.is_template_object(ObjPtr::from_raw(template_tree)));
    assert!(reflection.is_template_object(ObjPtr::from_raw(template_text)));
}

#[test]
fn param_layout_matches_function_param_info() {
    let mut scene = scene(Spec::ue5());
    let function = hook_target(&mut scene, "LayoutFunc");
    let ops = Ops::new(&scene);
    let layout = pndm_ue::function_layout(&scene.layouts, &scene.world, &ops, function).unwrap();
    let info: Vec<FunctionParamInfo> =
        pndm_ue::function_param_info(&scene.layouts, &scene.world, &ops, function).unwrap();
    assert_eq!(layout.params.len(), info.len());
    for (layout, info) in layout.params.iter().zip(info.iter()) {
        assert_eq!(layout.offset, info.offset);
        assert_eq!(layout.size(), info.size);
    }
}
