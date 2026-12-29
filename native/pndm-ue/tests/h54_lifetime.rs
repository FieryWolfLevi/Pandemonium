//! H54: native callback snapshots stay safe while in use and release their
//! captured values after the last reader leaves.

mod common;

use std::collections::HashMap;
use std::ffi::c_void;
use std::hint::black_box;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Barrier, Mutex};
use std::time::Instant;

use common::{
    install_function, scene, ParamDef, Scene, Spec, CPF_PARM, CPF_RETURN_PARM, FUNC_NATIVE,
};
use pndm_scan::layout::Memory;
use pndm_ue::{
    dispatch_process_event, dispatch_process_event_with_delegates, DelegateRegistry, EngineOps,
    HookCallback, HookCtx, HookRegistry, Layouts, NameSource, NativeHookRegistry, NotifyCallback,
    ObjectCreateRegistry,
};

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

/// Captured value whose destruction proves a table/callback is gone.
struct DropProbe(Arc<AtomicUsize>);

impl Drop for DropProbe {
    fn drop(&mut self) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }
}

fn hook_callback(drops: &Arc<AtomicUsize>, calls: Option<&Arc<AtomicUsize>>) -> HookCallback {
    let probe = DropProbe(drops.clone());
    let calls = calls.cloned();
    Arc::new(move |_ctx: &HookCtx<'_>| {
        let _ = &probe;
        if let Some(calls) = &calls {
            calls.fetch_add(1, Ordering::SeqCst);
        }
    })
}

fn delegate_callback(
    drops: &Arc<AtomicUsize>,
    calls: Option<&Arc<AtomicUsize>>,
) -> Arc<dyn Fn(&HookCtx<'_>) + Send + Sync> {
    let probe = DropProbe(drops.clone());
    let calls = calls.cloned();
    Arc::new(move |_ctx: &HookCtx<'_>| {
        let _ = &probe;
        if let Some(calls) = &calls {
            calls.fetch_add(1, Ordering::SeqCst);
        }
    })
}

fn notify_callback(drops: &Arc<AtomicUsize>, calls: Option<&Arc<AtomicUsize>>) -> NotifyCallback {
    let probe = DropProbe(drops.clone());
    let calls = calls.cloned();
    Arc::new(move |_object: usize| {
        let _ = &probe;
        if let Some(calls) = &calls {
            calls.fetch_add(1, Ordering::SeqCst);
        }
    })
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

struct NoMemory;

impl Memory for NoMemory {
    fn read_into(&self, _addr: usize, _buf: &mut [u8]) -> bool {
        false
    }
}

struct FakeMemory(Vec<u8>);

impl Memory for FakeMemory {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        let Some(bytes) = self.0.get(addr..addr.saturating_add(buf.len())) else {
            return false;
        };
        buf.copy_from_slice(bytes);
        true
    }
}

fn native_target(memory: &mut FakeMemory, function: usize, original: usize) {
    let layouts = Layouts::default();
    let func_slot = function + layouts.ufunction.func as usize;
    let flags_at = function + layouts.ufunction.function_flags as usize;
    memory.0[flags_at..flags_at + 4].copy_from_slice(&FUNC_NATIVE.to_le_bytes());
    memory.0[func_slot..func_slot + 8].copy_from_slice(&(original as u64).to_le_bytes());
}

static STALE_ORIGINAL_CALLS: AtomicUsize = AtomicUsize::new(0);

unsafe extern "system" fn stale_original(
    _context: *mut c_void,
    _stack: *mut c_void,
    _result: *mut c_void,
) {
    STALE_ORIGINAL_CALLS.fetch_add(1, Ordering::SeqCst);
}

#[test]
fn hook_cycles_release_old_tables_and_keep_a_healthy_peer() {
    let mut scene = scene(Spec::ue5());
    let target = hook_target(&mut scene, "CycleFunc");
    let peer = hook_target(&mut scene, "HealthyPeer");
    let ops = Ops::new(&scene);
    let registry = HookRegistry::new();

    let peer_drops = Arc::new(AtomicUsize::new(0));
    let peer_calls = Arc::new(AtomicUsize::new(0));
    let peer_cb = hook_callback(&peer_drops, Some(&peer_calls));
    let peer_weak = Arc::downgrade(&peer_cb);
    let peer_id = registry.register(peer, Vec::new(), vec![peer_cb]);
    assert_eq!(peer_weak.strong_count(), 1);

    let mut dispatched = 0usize;
    for cycle in 0..250usize {
        let drops = Arc::new(AtomicUsize::new(0));
        let calls = Arc::new(AtomicUsize::new(0));
        let callback = hook_callback(&drops, Some(&calls));
        let weak = Arc::downgrade(&callback);
        let id = registry.register(target, Vec::new(), vec![callback]);
        assert_eq!(weak.strong_count(), 1);

        let mut parms = [0u8; 8];
        let mut originals = 0usize;
        dispatch_process_event(
            &registry,
            &scene.layouts,
            &scene.world,
            &ops,
            0x1234,
            target,
            parms.as_mut_ptr(),
            &mut || originals += 1,
        );
        dispatched += 1;
        assert_eq!(originals, 1);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        assert!(registry.unregister(id));
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "cycle {cycle}: the removed callback is still retained"
        );
        assert_eq!(weak.strong_count(), 0);
        assert_eq!(
            peer_weak.strong_count(),
            1,
            "cycle {cycle}: a healthy peer accumulated table references"
        );
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert!(!registry.unregister(id), "a second removal is a no-op");
    }
    assert_eq!(dispatched, 250);

    let mut parms = [0u8; 8];
    let mut originals = 0usize;
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        peer,
        parms.as_mut_ptr(),
        &mut || originals += 1,
    );
    assert_eq!(originals, 1);
    assert_eq!(peer_calls.load(Ordering::SeqCst), 1);
    assert_eq!(peer_drops.load(Ordering::SeqCst), 0);

    assert!(registry.unregister(peer_id));
    assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
    assert_eq!(peer_weak.strong_count(), 0);
}

#[test]
fn hook_self_unregister_keeps_the_snapshot_alive_until_dispatch_returns() {
    let mut scene = scene(Spec::ue5());
    let target = hook_target(&mut scene, "SelfRemoveFunc");
    let ops = Ops::new(&scene);
    let registry = Arc::new(HookRegistry::new());

    let id_slot = Arc::new(Mutex::new(None));
    let drops = Arc::new(AtomicUsize::new(0));
    let pre_calls = Arc::new(AtomicUsize::new(0));
    let post_calls = Arc::new(AtomicUsize::new(0));
    let removed = Arc::new(AtomicBool::new(false));

    let probe = DropProbe(drops.clone());
    let pre_registry = registry.clone();
    let pre_slot = id_slot.clone();
    let pre_drops = drops.clone();
    let pre_count = pre_calls.clone();
    let pre_removed = removed.clone();
    let pre: HookCallback = Arc::new(move |_ctx| {
        let _ = &probe;
        pre_count.fetch_add(1, Ordering::SeqCst);
        let id = pre_slot.lock().unwrap().unwrap();
        let did_remove = pre_registry.unregister(id);
        pre_removed.store(did_remove, Ordering::SeqCst);
        assert_eq!(
            pre_drops.load(Ordering::SeqCst),
            0,
            "the snapshot was freed while its callback was still running"
        );
        assert!(!pre_registry.has_hook(target));
    });
    let post_count = post_calls.clone();
    let post: HookCallback = Arc::new(move |_ctx| {
        post_count.fetch_add(1, Ordering::SeqCst);
    });

    let id = registry.register(target, vec![pre], vec![post]);
    *id_slot.lock().unwrap() = Some(id);

    let mut parms = [0u8; 8];
    let mut originals = 0usize;
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        target,
        parms.as_mut_ptr(),
        &mut || originals += 1,
    );
    assert_eq!(originals, 1);
    assert_eq!(pre_calls.load(Ordering::SeqCst), 1);
    assert!(
        post_calls.load(Ordering::SeqCst) == 1,
        "post callback from the removed entry must still run from the held snapshot"
    );
    assert!(removed.load(Ordering::SeqCst));
    assert_eq!(
        drops.load(Ordering::SeqCst),
        1,
        "the removed callback was not released after the reader exited"
    );
    assert!(!registry.has_hook(target));

    let mut originals = 0usize;
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        target,
        parms.as_mut_ptr(),
        &mut || originals += 1,
    );
    assert_eq!(originals, 1);
    assert_eq!(pre_calls.load(Ordering::SeqCst), 1);
    assert_eq!(post_calls.load(Ordering::SeqCst), 1);
}

#[test]
fn delegate_cycles_release_old_tables_and_keep_a_healthy_peer() {
    let mut scene = scene(Spec::ue5());
    let signature = hook_target(&mut scene, "DelegateSignature");
    let peer_signature = hook_target(&mut scene, "PeerDelegateSignature");
    let helper = scene
        .world
        .make_object("DelegateHelper", scene.function_class, 0);
    let peer_helper = scene
        .world
        .make_object("PeerDelegateHelper", scene.function_class, 0);
    let hooks = HookRegistry::new();
    let delegates = DelegateRegistry::new();

    let peer_drops = Arc::new(AtomicUsize::new(0));
    let peer_calls = Arc::new(AtomicUsize::new(0));
    let peer_cb = delegate_callback(&peer_drops, Some(&peer_calls));
    let peer_weak = Arc::downgrade(&peer_cb);
    let peer_id = delegates.register(0x6000, peer_helper, move || Some(peer_signature), peer_cb);
    assert_eq!(peer_weak.strong_count(), 1);

    for cycle in 0..250usize {
        let drops = Arc::new(AtomicUsize::new(0));
        let calls = Arc::new(AtomicUsize::new(0));
        let callback = delegate_callback(&drops, Some(&calls));
        let weak = Arc::downgrade(&callback);
        let id = delegates.register(0x5000, helper, move || Some(signature), callback);
        assert_eq!(weak.strong_count(), 1);

        let mut parms = [0u8; 8];
        let mut originals = 0usize;
        dispatch_process_event_with_delegates(
            &hooks,
            Some(&delegates),
            &scene.layouts,
            &scene.world,
            &Ops::new(&scene),
            0x5000,
            helper,
            parms.as_mut_ptr(),
            &mut || originals += 1,
        );
        assert_eq!(originals, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        assert!(delegates.unregister(id));
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "cycle {cycle}: the removed delegate callback is still retained"
        );
        assert_eq!(weak.strong_count(), 0);
        assert_eq!(
            peer_weak.strong_count(),
            1,
            "cycle {cycle}: a healthy delegate peer accumulated table references"
        );
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert!(!delegates.unregister(id));
    }

    let mut parms = [0u8; 8];
    let mut originals = 0usize;
    dispatch_process_event_with_delegates(
        &hooks,
        Some(&delegates),
        &scene.layouts,
        &scene.world,
        &Ops::new(&scene),
        0x6000,
        peer_helper,
        parms.as_mut_ptr(),
        &mut || originals += 1,
    );
    assert_eq!(originals, 0);
    assert_eq!(peer_calls.load(Ordering::SeqCst), 1);
    assert_eq!(peer_drops.load(Ordering::SeqCst), 0);

    assert!(delegates.unregister(peer_id));
    assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
    assert_eq!(peer_weak.strong_count(), 0);
}

#[test]
fn delegate_conflicting_owner_replacement_releases_the_old_binding() {
    let mut scene = scene(Spec::ue5());
    let signature = hook_target(&mut scene, "ConflictSignature");
    let helper = scene
        .world
        .make_object("ConflictHelper", scene.function_class, 0);
    let hooks = HookRegistry::new();
    let delegates = DelegateRegistry::new();
    let ops = Ops::new(&scene);

    let first_drops = Arc::new(AtomicUsize::new(0));
    let first_calls = Arc::new(AtomicUsize::new(0));
    let first_cb = delegate_callback(&first_drops, Some(&first_calls));
    let first_id = delegates.register(0x7000, helper, move || Some(signature), first_cb);

    let second_drops = Arc::new(AtomicUsize::new(0));
    let second_calls = Arc::new(AtomicUsize::new(0));
    let second_cb = delegate_callback(&second_drops, Some(&second_calls));
    let second_id = delegates.register(0x7000, helper, move || Some(signature), second_cb);

    assert_eq!(
        first_drops.load(Ordering::SeqCst),
        1,
        "replacing an owner must release the previous binding's captured values"
    );
    assert_eq!(first_calls.load(Ordering::SeqCst), 0);
    assert_eq!(second_calls.load(Ordering::SeqCst), 0);
    assert!(
        !delegates.unregister(first_id),
        "the old owner id must not remove the replacement"
    );
    assert!(delegates.has_binding(0x7000, helper));

    let mut parms = [0u8; 8];
    let mut originals = 0usize;
    dispatch_process_event_with_delegates(
        &hooks,
        Some(&delegates),
        &scene.layouts,
        &scene.world,
        &ops,
        0x7000,
        helper,
        parms.as_mut_ptr(),
        &mut || originals += 1,
    );
    assert_eq!(originals, 0);
    assert_eq!(first_calls.load(Ordering::SeqCst), 0);
    assert_eq!(second_calls.load(Ordering::SeqCst), 1);
    assert_eq!(second_drops.load(Ordering::SeqCst), 0);

    assert!(delegates.unregister(second_id));
    assert_eq!(second_drops.load(Ordering::SeqCst), 1);
}

#[test]
fn delegate_self_unregister_keeps_the_snapshot_alive_until_dispatch_returns() {
    let mut scene = scene(Spec::ue5());
    let signature = hook_target(&mut scene, "DelegateSelfRemoveSignature");
    let helper = scene
        .world
        .make_object("DelegateSelfRemove", scene.function_class, 0);
    let hooks = HookRegistry::new();
    let delegates = Arc::new(DelegateRegistry::new());
    let ops = Ops::new(&scene);

    let id_slot = Arc::new(Mutex::new(None));
    let drops = Arc::new(AtomicUsize::new(0));
    let calls = Arc::new(AtomicUsize::new(0));
    let removed = Arc::new(AtomicBool::new(false));

    let probe = DropProbe(drops.clone());
    let callback_registry = delegates.clone();
    let callback_slot = id_slot.clone();
    let callback_drops = drops.clone();
    let callback_calls = calls.clone();
    let callback_removed = removed.clone();
    let callback = Arc::new(move |_ctx: &HookCtx<'_>| {
        let _ = &probe;
        callback_calls.fetch_add(1, Ordering::SeqCst);
        let id = callback_slot.lock().unwrap().unwrap();
        let did_remove = callback_registry.unregister(id);
        callback_removed.store(did_remove, Ordering::SeqCst);
        assert_eq!(
            callback_drops.load(Ordering::SeqCst),
            0,
            "the delegate snapshot was freed while its callback was still running"
        );
    });
    let id = delegates.register(0x7100, helper, move || Some(signature), callback);
    *id_slot.lock().unwrap() = Some(id);

    let mut parms = [0u8; 8];
    let mut originals = 0usize;
    dispatch_process_event_with_delegates(
        &hooks,
        Some(&delegates),
        &scene.layouts,
        &scene.world,
        &ops,
        0x7100,
        helper,
        parms.as_mut_ptr(),
        &mut || originals += 1,
    );
    assert_eq!(originals, 0);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert!(removed.load(Ordering::SeqCst));
    assert_eq!(
        drops.load(Ordering::SeqCst),
        1,
        "the removed delegate callback was not released after the reader exited"
    );
    assert!(!delegates.has_binding(0x7100, helper));
}

#[test]
fn notify_cycles_release_old_tables_and_keep_a_healthy_peer() {
    let mut scene = scene(Spec::ue5());
    let peer_instance = scene
        .world
        .make_object("PeerPawnInstance", scene.pawn_class, 0);
    let registry = ObjectCreateRegistry::new();

    let peer_drops = Arc::new(AtomicUsize::new(0));
    let peer_calls = Arc::new(AtomicUsize::new(0));
    let peer_cb = notify_callback(&peer_drops, Some(&peer_calls));
    let peer_weak = Arc::downgrade(&peer_cb);
    let peer_id = registry.register(scene.pawn_class, true, peer_cb);
    assert_eq!(peer_weak.strong_count(), 1);

    for cycle in 0..250usize {
        let drops = Arc::new(AtomicUsize::new(0));
        let calls = Arc::new(AtomicUsize::new(0));
        let callback = notify_callback(&drops, Some(&calls));
        let weak = Arc::downgrade(&callback);
        let id = registry.register(scene.actor_class, true, callback);
        assert_eq!(weak.strong_count(), 1);

        let mut delivered = 0usize;
        registry.dispatch(
            &scene.layouts,
            &scene.world,
            scene.instance,
            scene.actor_class,
            &mut |entry, object| {
                delivered += 1;
                (entry.callback)(object);
            },
        );
        assert_eq!(delivered, 1);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        assert!(registry.unregister(id));
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "cycle {cycle}: the removed notification callback is still retained"
        );
        assert_eq!(weak.strong_count(), 0);
        assert_eq!(
            peer_weak.strong_count(),
            1,
            "cycle {cycle}: a healthy notification peer accumulated table references"
        );
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert!(!registry.unregister(id));
    }

    let mut delivered = 0usize;
    registry.dispatch(
        &scene.layouts,
        &scene.world,
        peer_instance,
        scene.pawn_class,
        &mut |entry, object| {
            delivered += 1;
            (entry.callback)(object);
        },
    );
    assert_eq!(delivered, 1);
    assert_eq!(peer_calls.load(Ordering::SeqCst), 1);
    assert_eq!(peer_drops.load(Ordering::SeqCst), 0);

    assert!(registry.unregister(peer_id));
    assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
    assert_eq!(peer_weak.strong_count(), 0);
}

#[test]
fn notify_reentrant_removal_keeps_the_snapshot_alive() {
    let scene = scene(Spec::ue5());
    let registry = Arc::new(ObjectCreateRegistry::new());

    let id_slot = Arc::new(Mutex::new(None));
    let drops = Arc::new(AtomicUsize::new(0));
    let calls = Arc::new(AtomicUsize::new(0));
    let removed = Arc::new(AtomicBool::new(false));

    let probe = DropProbe(drops.clone());
    let callback_calls = calls.clone();
    let callback: NotifyCallback = Arc::new(move |_object| {
        let _ = &probe;
        callback_calls.fetch_add(1, Ordering::SeqCst);
    });
    let id = registry.register(scene.actor_class, true, callback);
    *id_slot.lock().unwrap() = Some(id);

    let run_registry = registry.clone();
    let run_slot = id_slot.clone();
    let run_drops = drops.clone();
    let run_removed = removed.clone();
    let mut delivered = 0usize;
    registry.dispatch(
        &scene.layouts,
        &scene.world,
        scene.instance,
        scene.actor_class,
        &mut |entry, object| {
            delivered += 1;
            let id = run_slot.lock().unwrap().unwrap();
            let did_remove = run_registry.unregister(id);
            run_removed.store(did_remove, Ordering::SeqCst);
            assert_eq!(
                run_drops.load(Ordering::SeqCst),
                0,
                "the notification snapshot was freed while dispatch still held it"
            );
            (entry.callback)(object);
        },
    );
    assert_eq!(delivered, 1);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert!(removed.load(Ordering::SeqCst));
    assert_eq!(
        drops.load(Ordering::SeqCst),
        1,
        "the removed notification callback was not released after the reader exited"
    );
    assert!(registry.is_empty());
}

type QueuedNotificationJob = Box<dyn FnOnce() + Send>;

#[test]
fn queued_notification_job_keeps_its_callback_alive_after_removal() {
    let scene = scene(Spec::ue5());
    let registry = ObjectCreateRegistry::new();
    let queued: Arc<Mutex<Vec<QueuedNotificationJob>>> = Arc::new(Mutex::new(Vec::new()));

    let drops = Arc::new(AtomicUsize::new(0));
    let calls = Arc::new(AtomicUsize::new(0));
    let callback = notify_callback(&drops, Some(&calls));
    let id = registry.register(scene.actor_class, true, callback);

    let run_queued = queued.clone();
    let run_drops = drops.clone();
    let mut delivered = 0usize;
    registry.dispatch(
        &scene.layouts,
        &scene.world,
        scene.instance,
        scene.actor_class,
        &mut |entry, object| {
            delivered += 1;
            let callback = entry.callback.clone();
            let drops = run_drops.clone();
            run_queued.lock().unwrap().push(Box::new(move || {
                assert_eq!(
                    drops.load(Ordering::SeqCst),
                    0,
                    "the queued job lost its callback before it ran"
                );
                callback(object);
            }));
        },
    );
    assert_eq!(delivered, 1);
    assert_eq!(calls.load(Ordering::SeqCst), 0, "the job is still queued");

    assert!(registry.unregister(id));
    assert_eq!(
        drops.load(Ordering::SeqCst),
        0,
        "the queued job must keep the callback alive after removal"
    );

    let job = queued.lock().unwrap().remove(0);
    job();
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(
        drops.load(Ordering::SeqCst),
        1,
        "the callback was not released when the queued job finished"
    );
    drop(queued);
    assert_eq!(drops.load(Ordering::SeqCst), 1);
}

#[test]
fn native_hook_cycles_release_callbacks_and_keep_stale_forwarding() {
    STALE_ORIGINAL_CALLS.store(0, Ordering::SeqCst);
    let layouts = Layouts::default();
    let mut memory = FakeMemory(vec![0u8; 0x4000]);
    let target_function = 0x1000usize;
    let peer_function = 0x1800usize;
    let original = stale_original as *const () as usize;
    native_target(&mut memory, target_function, original);
    native_target(&mut memory, peer_function, original);
    let scene = scene(Spec::ue5());
    let ops = Ops::new(&scene);
    let registry = NativeHookRegistry::new();

    let peer_drops = Arc::new(AtomicUsize::new(0));
    let peer_calls = Arc::new(AtomicUsize::new(0));
    let peer_cb = hook_callback(&peer_drops, Some(&peer_calls));
    let peer_weak = Arc::downgrade(&peer_cb);
    let peer_id = registry.new_id();
    let mut writer = |_addr: usize, _value: usize| true;
    registry
        .install(
            peer_id,
            &layouts,
            &memory,
            peer_function,
            0x4001,
            &mut writer,
            Vec::new(),
            vec![peer_cb],
        )
        .unwrap();
    assert_eq!(peer_weak.strong_count(), 1);

    let mut last_id = None;
    for cycle in 0..250usize {
        let drops = Arc::new(AtomicUsize::new(0));
        let calls = Arc::new(AtomicUsize::new(0));
        let callback = hook_callback(&drops, Some(&calls));
        let weak = Arc::downgrade(&callback);
        let id = registry.new_id();
        registry
            .install(
                id,
                &layouts,
                &memory,
                target_function,
                0x4000,
                &mut writer,
                Vec::new(),
                vec![callback],
            )
            .unwrap();
        assert_eq!(weak.strong_count(), 1);

        let mut fallback = 0usize;
        let mut result = 0u8;
        unsafe {
            registry.dispatch(
                id.0,
                &layouts,
                &memory,
                &ops,
                0x1234,
                core::ptr::null::<c_void>() as *mut c_void,
                &mut result as *mut u8 as *mut c_void,
                &mut |_context, _stack| fallback += 1,
            );
        }
        assert_eq!(fallback, 1);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        registry.unhook(id, &mut writer).unwrap();
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "cycle {cycle}: the removed native hook callback is still retained"
        );
        assert_eq!(weak.strong_count(), 0);
        assert_eq!(
            peer_weak.strong_count(),
            1,
            "cycle {cycle}: a healthy native peer accumulated table references"
        );
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(registry.original(id), Some(original));
        last_id = Some(id);
    }

    let stale = last_id.unwrap();
    let mut fallback = 0usize;
    let mut result = 0u8;
    unsafe {
        registry.dispatch(
            stale.0,
            &layouts,
            &memory,
            &ops,
            0x1234,
            core::ptr::null::<c_void>() as *mut c_void,
            &mut result as *mut u8 as *mut c_void,
            &mut |_context, _stack| fallback += 1,
        );
    }
    assert_eq!(fallback, 0, "a stale thunk must use the retained original");
    assert_eq!(STALE_ORIGINAL_CALLS.load(Ordering::SeqCst), 1);
    assert!(registry.has_hook(peer_function));

    let mut peer_fallback = 0usize;
    unsafe {
        registry.dispatch(
            peer_id.0,
            &layouts,
            &memory,
            &ops,
            0x1234,
            core::ptr::null::<c_void>() as *mut c_void,
            &mut result as *mut u8 as *mut c_void,
            &mut |_context, _stack| peer_fallback += 1,
        );
    }
    assert_eq!(peer_fallback, 1);
    assert_eq!(peer_calls.load(Ordering::SeqCst), 1);
    assert_eq!(peer_drops.load(Ordering::SeqCst), 0);

    registry.unhook(peer_id, &mut writer).unwrap();
    assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
    assert_eq!(peer_weak.strong_count(), 0);
}

#[test]
fn native_hook_self_unregister_keeps_the_snapshot_alive_until_dispatch_returns() {
    let layouts = Layouts::default();
    let mut memory = FakeMemory(vec![0u8; 0x4000]);
    let function = 0x1000usize;
    let original = stale_original as *const () as usize;
    native_target(&mut memory, function, original);
    let scene = scene(Spec::ue5());
    let ops = Ops::new(&scene);
    let registry = Arc::new(NativeHookRegistry::new());

    let id_slot = Arc::new(Mutex::new(None));
    let drops = Arc::new(AtomicUsize::new(0));
    let pre_calls = Arc::new(AtomicUsize::new(0));
    let post_calls = Arc::new(AtomicUsize::new(0));
    let removed = Arc::new(AtomicBool::new(false));

    let probe = DropProbe(drops.clone());
    let pre_registry = registry.clone();
    let pre_slot = id_slot.clone();
    let pre_drops = drops.clone();
    let pre_count = pre_calls.clone();
    let pre_removed = removed.clone();
    let pre: HookCallback = Arc::new(move |_ctx| {
        let _ = &probe;
        pre_count.fetch_add(1, Ordering::SeqCst);
        let id = pre_slot.lock().unwrap().unwrap();
        let mut writer = |_addr: usize, _value: usize| true;
        let did_remove = pre_registry.unhook(id, &mut writer).is_ok();
        pre_removed.store(did_remove, Ordering::SeqCst);
        assert_eq!(
            pre_drops.load(Ordering::SeqCst),
            0,
            "the native snapshot was freed while its callback was still running"
        );
        assert!(!pre_registry.has_hook(function));
    });
    let post_count = post_calls.clone();
    let post: HookCallback = Arc::new(move |_ctx| {
        post_count.fetch_add(1, Ordering::SeqCst);
    });

    let id = registry.new_id();
    let mut writer = |_addr: usize, _value: usize| true;
    registry
        .install(
            id,
            &layouts,
            &memory,
            function,
            0x4000,
            &mut writer,
            vec![pre],
            vec![post],
        )
        .unwrap();
    *id_slot.lock().unwrap() = Some(id);

    let mut fallback = 0usize;
    let mut result = 0u8;
    unsafe {
        registry.dispatch(
            id.0,
            &layouts,
            &memory,
            &ops,
            0x1234,
            core::ptr::null::<c_void>() as *mut c_void,
            &mut result as *mut u8 as *mut c_void,
            &mut |_context, _stack| fallback += 1,
        );
    }
    assert_eq!(fallback, 1);
    assert_eq!(pre_calls.load(Ordering::SeqCst), 1);
    assert_eq!(
        post_calls.load(Ordering::SeqCst),
        1,
        "post callback from the removed native entry must still run"
    );
    assert!(removed.load(Ordering::SeqCst));
    assert_eq!(
        drops.load(Ordering::SeqCst),
        1,
        "the removed native callback was not released after the reader exited"
    );
    assert!(!registry.has_hook(function));
    assert_eq!(registry.original(id), Some(original));
}

#[test]
fn concurrent_hook_publication_and_dispatch_release_retired_callbacks() {
    const WRITER_CYCLES: usize = 400;
    const DISPATCH_THREADS: usize = 3;
    const DISPATCH_COUNT: usize = 2000;
    const FUNCTION: usize = 0x2000;

    let draws_scene = scene(Spec::ue5());
    let ops = Arc::new(Ops::new(&draws_scene));
    let layouts = Layouts::default();
    let registry = Arc::new(HookRegistry::new());
    let barrier = Arc::new(Barrier::new(1 + DISPATCH_THREADS));

    let anchor_drops = Arc::new(AtomicUsize::new(0));
    let anchor_calls = Arc::new(AtomicUsize::new(0));
    let anchor_cb = hook_callback(&anchor_drops, Some(&anchor_calls));
    let anchor_weak = Arc::downgrade(&anchor_cb);
    let anchor_id = registry.register(FUNCTION, Vec::new(), vec![anchor_cb]);
    assert_eq!(anchor_weak.strong_count(), 1);

    let churn_drops = Arc::new(AtomicUsize::new(0));
    let churn_calls = Arc::new(AtomicUsize::new(0));
    let originals = Arc::new(AtomicUsize::new(0));

    let mut handles = Vec::new();
    {
        let registry = registry.clone();
        let barrier = barrier.clone();
        let drops = churn_drops.clone();
        let calls = churn_calls.clone();
        handles.push(std::thread::spawn(move || {
            barrier.wait();
            for _ in 0..WRITER_CYCLES {
                let callback = hook_callback(&drops, Some(&calls));
                let id = registry.register(FUNCTION, Vec::new(), vec![callback]);
                std::thread::yield_now();
                assert!(registry.unregister(id));
            }
        }));
    }
    for _ in 0..DISPATCH_THREADS {
        let registry = registry.clone();
        let barrier = barrier.clone();
        let ops = ops.clone();
        let originals = originals.clone();
        handles.push(std::thread::spawn(move || {
            barrier.wait();
            for _ in 0..DISPATCH_COUNT {
                let mut parms = [0u8; 8];
                let originals = originals.clone();
                dispatch_process_event(
                    &registry,
                    &layouts,
                    &NoMemory,
                    ops.as_ref(),
                    0x1234,
                    FUNCTION,
                    parms.as_mut_ptr(),
                    &mut || {
                        originals.fetch_add(1, Ordering::SeqCst);
                    },
                );
            }
        }));
    }
    for handle in handles {
        handle.join().unwrap();
    }

    let total = DISPATCH_THREADS * DISPATCH_COUNT;
    assert_eq!(originals.load(Ordering::SeqCst), total);
    assert_eq!(anchor_calls.load(Ordering::SeqCst), total);
    assert!(churn_calls.load(Ordering::SeqCst) <= total);
    assert_eq!(
        churn_drops.load(Ordering::SeqCst),
        WRITER_CYCLES,
        "not every retired churn callback was reclaimed after the last reader left"
    );
    assert_eq!(anchor_weak.strong_count(), 1);
    assert_eq!(anchor_drops.load(Ordering::SeqCst), 0);

    assert!(registry.unregister(anchor_id));
    assert_eq!(anchor_drops.load(Ordering::SeqCst), 1);
    assert_eq!(anchor_weak.strong_count(), 0);
}

#[test]
fn concurrent_notify_publication_and_dispatch_release_retired_callbacks() {
    const WRITER_CYCLES: usize = 300;
    const DISPATCH_THREADS: usize = 3;
    const DISPATCH_COUNT: usize = 1500;
    const ACTOR_CLASS: usize = 0x200;
    const OBJECT: usize = 0x100;

    let layouts = Layouts::default();
    let registry = Arc::new(ObjectCreateRegistry::new());
    let barrier = Arc::new(Barrier::new(1 + DISPATCH_THREADS));

    let anchor_drops = Arc::new(AtomicUsize::new(0));
    let anchor_calls = Arc::new(AtomicUsize::new(0));
    let anchor_cb = notify_callback(&anchor_drops, Some(&anchor_calls));
    let anchor_weak = Arc::downgrade(&anchor_cb);
    let anchor_id = registry.register(ACTOR_CLASS, true, anchor_cb);
    assert_eq!(anchor_weak.strong_count(), 1);

    let churn_drops = Arc::new(AtomicUsize::new(0));
    let churn_calls = Arc::new(AtomicUsize::new(0));
    let delivered = Arc::new(AtomicUsize::new(0));

    let mut handles = Vec::new();
    {
        let registry = registry.clone();
        let barrier = barrier.clone();
        let drops = churn_drops.clone();
        let calls = churn_calls.clone();
        handles.push(std::thread::spawn(move || {
            barrier.wait();
            for _ in 0..WRITER_CYCLES {
                let callback = notify_callback(&drops, Some(&calls));
                let id = registry.register(ACTOR_CLASS, true, callback);
                std::thread::yield_now();
                assert!(registry.unregister(id));
            }
        }));
    }
    for _ in 0..DISPATCH_THREADS {
        let registry = registry.clone();
        let barrier = barrier.clone();
        let delivered = delivered.clone();
        handles.push(std::thread::spawn(move || {
            barrier.wait();
            for _ in 0..DISPATCH_COUNT {
                delivered.fetch_add(1, Ordering::SeqCst);
                registry.dispatch(
                    &layouts,
                    &NoMemory,
                    OBJECT,
                    ACTOR_CLASS,
                    &mut |entry, object| {
                        (entry.callback)(object);
                    },
                );
            }
        }));
    }
    for handle in handles {
        handle.join().unwrap();
    }

    let total = DISPATCH_THREADS * DISPATCH_COUNT;
    assert_eq!(delivered.load(Ordering::SeqCst), total);
    assert_eq!(anchor_calls.load(Ordering::SeqCst), total);
    assert!(churn_calls.load(Ordering::SeqCst) <= total);
    assert_eq!(
        churn_drops.load(Ordering::SeqCst),
        WRITER_CYCLES,
        "not every retired notification callback was reclaimed after the last reader left"
    );
    assert_eq!(anchor_weak.strong_count(), 1);
    assert_eq!(anchor_drops.load(Ordering::SeqCst), 0);

    assert!(registry.unregister(anchor_id));
    assert_eq!(anchor_drops.load(Ordering::SeqCst), 1);
    assert_eq!(anchor_weak.strong_count(), 0);
}

fn log_callback(
    label: &'static str,
    log: &Arc<Mutex<Vec<&'static str>>>,
    drops: &Arc<AtomicUsize>,
) -> HookCallback {
    let log = log.clone();
    let probe = DropProbe(drops.clone());
    Arc::new(move |_ctx| {
        let _ = &probe;
        log.lock().unwrap().push(label);
    })
}

#[test]
fn multiple_hooks_keep_pre_post_order_and_remove_only_the_requested_entry() {
    let mut scene = scene(Spec::ue5());
    let target = hook_target(&mut scene, "OrderedFunc");
    let ops = Ops::new(&scene);
    let registry = HookRegistry::new();
    let log = Arc::new(Mutex::new(Vec::new()));
    let first_drops = Arc::new(AtomicUsize::new(0));
    let second_drops = Arc::new(AtomicUsize::new(0));
    let third_drops = Arc::new(AtomicUsize::new(0));

    let first = registry.register(
        target,
        vec![log_callback("pre1", &log, &first_drops)],
        Vec::new(),
    );
    let second = registry.register(
        target,
        vec![log_callback("pre2", &log, &second_drops)],
        vec![log_callback("post2", &log, &second_drops)],
    );
    let third = registry.register(
        target,
        Vec::new(),
        vec![log_callback("post3", &log, &third_drops)],
    );
    assert_eq!(registry.callback_count(target), 4);

    let mut parms = [0u8; 8];
    let originals = Arc::new(AtomicUsize::new(0));
    let outer_originals = originals.clone();
    let outer_log = log.clone();
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        target,
        parms.as_mut_ptr(),
        &mut || {
            outer_originals.fetch_add(1, Ordering::SeqCst);
            outer_log.lock().unwrap().push("original");
        },
    );
    assert_eq!(
        *log.lock().unwrap(),
        vec!["pre1", "pre2", "original", "post2", "post3"]
    );
    assert_eq!(originals.load(Ordering::SeqCst), 1);

    assert!(registry.unregister(second));
    assert_eq!(
        second_drops.load(Ordering::SeqCst),
        2,
        "removing the middle registration must release both of its callbacks"
    );
    assert_eq!(first_drops.load(Ordering::SeqCst), 0);
    assert_eq!(third_drops.load(Ordering::SeqCst), 0);
    assert_eq!(registry.callback_count(target), 2);

    log.lock().unwrap().clear();
    let mut originals = 0usize;
    let outer_log = log.clone();
    dispatch_process_event(
        &registry,
        &scene.layouts,
        &scene.world,
        &ops,
        0x1234,
        target,
        parms.as_mut_ptr(),
        &mut || {
            originals += 1;
            outer_log.lock().unwrap().push("original");
        },
    );
    assert_eq!(*log.lock().unwrap(), vec!["pre1", "original", "post3"]);
    assert_eq!(originals, 1);

    assert!(registry.unregister(first));
    assert!(registry.unregister(third));
    assert_eq!(first_drops.load(Ordering::SeqCst), 1);
    assert_eq!(third_drops.load(Ordering::SeqCst), 1);
    assert!(!registry.has_hook(target));
}

#[test]
fn hook_recursion_stays_bounded_and_reclaims_after_dispatch_unwinds() {
    let mut scene = scene(Spec::ue5());
    let target = hook_target(&mut scene, "RecursiveFunc");
    let ops = Arc::new(Ops::new(&scene));
    let registry = Arc::new(HookRegistry::new());
    let layouts = Layouts::default();
    let calls = Arc::new(AtomicUsize::new(0));
    let originals = Arc::new(AtomicUsize::new(0));
    let drops = Arc::new(AtomicUsize::new(0));

    let probe = DropProbe(drops.clone());
    let callback_registry = registry.clone();
    let callback_calls = calls.clone();
    let callback_originals = originals.clone();
    let callback_ops = ops.clone();
    let callback: HookCallback = Arc::new(move |_ctx| {
        let _ = &probe;
        let depth = callback_calls.fetch_add(1, Ordering::SeqCst) + 1;
        if depth < 20 {
            let mut parms = [0u8; 8];
            let originals = callback_originals.clone();
            dispatch_process_event(
                &callback_registry,
                &layouts,
                &NoMemory,
                callback_ops.as_ref(),
                0x1234,
                target,
                parms.as_mut_ptr(),
                &mut || {
                    originals.fetch_add(1, Ordering::SeqCst);
                },
            );
        }
    });
    let id = registry.register(target, Vec::new(), vec![callback]);

    let outer_originals = originals.clone();
    let mut parms = [0u8; 8];
    dispatch_process_event(
        &registry,
        &layouts,
        &NoMemory,
        ops.as_ref(),
        0x1234,
        target,
        parms.as_mut_ptr(),
        &mut || {
            outer_originals.fetch_add(1, Ordering::SeqCst);
        },
    );
    assert_eq!(
        calls.load(Ordering::SeqCst),
        8,
        "the recursion guard still bounds callback nesting to 8"
    );
    assert_eq!(
        originals.load(Ordering::SeqCst),
        9,
        "the outer, bounded levels and the fallback must each call the original once"
    );
    assert_eq!(drops.load(Ordering::SeqCst), 0);
    assert!(registry.unregister(id));
    assert_eq!(drops.load(Ordering::SeqCst), 1);
}

/// Measure reader-entry miss/dispatch costs only for quiescent registries
/// (`retired_count == 0`): no retired table is pinned during any case, so
/// reader exits return before the pending/gate/reader-scan reclamation path.
/// Pinned-retired reader exits are deliberately not covered by this benchmark.
#[test]
#[ignore = "manual H54 miss/dispatch cost measurement"]
fn fast_miss_and_dispatch_cost() {
    const ITERATIONS: usize = 1_000_000;
    const WARMUP: usize = 10_000;
    const FUNCTION: usize = 0x2000;
    const ACTOR_CLASS: usize = 0x200;
    const OBJECT: usize = 0x100;

    let scene = scene(Spec::ue5());
    let ops = Ops::new(&scene);
    let layouts = Layouts::default();
    let mut parms = [0u8; 8];

    // ProcessEvent with no registration: the bitset fast miss.
    let miss_registry = HookRegistry::new();
    let mut miss_originals = 0usize;
    for _ in 0..WARMUP {
        dispatch_process_event(
            &miss_registry,
            &layouts,
            &NoMemory,
            &ops,
            0x1234,
            FUNCTION,
            parms.as_mut_ptr(),
            &mut || miss_originals += 1,
        );
    }
    let started = Instant::now();
    for _ in 0..ITERATIONS {
        dispatch_process_event(
            &miss_registry,
            &layouts,
            &NoMemory,
            &ops,
            0x1234,
            FUNCTION,
            parms.as_mut_ptr(),
            &mut || miss_originals += 1,
        );
    }
    let hook_miss_ns = started.elapsed().as_nanos() as f64 / ITERATIONS as f64;
    assert_eq!(miss_originals, WARMUP + ITERATIONS);

    // ProcessEvent miss on a populated table (a peer is registered for a
    // different UFunction): guard + bitset word, no HashMap lookup.
    let peer_registry = HookRegistry::new();
    let peer_callback: HookCallback = Arc::new(|_ctx| {});
    let peer_id = peer_registry.register(0x3000, Vec::new(), vec![peer_callback]);
    let mut peer_miss_originals = 0usize;
    for _ in 0..WARMUP {
        dispatch_process_event(
            &peer_registry,
            &layouts,
            &NoMemory,
            &ops,
            0x1234,
            FUNCTION,
            parms.as_mut_ptr(),
            &mut || peer_miss_originals += 1,
        );
    }
    let started = Instant::now();
    for _ in 0..ITERATIONS {
        dispatch_process_event(
            &peer_registry,
            &layouts,
            &NoMemory,
            &ops,
            0x1234,
            FUNCTION,
            parms.as_mut_ptr(),
            &mut || peer_miss_originals += 1,
        );
    }
    let hook_peer_miss_ns = started.elapsed().as_nanos() as f64 / ITERATIONS as f64;
    assert_eq!(peer_miss_originals, WARMUP + ITERATIONS);
    assert!(peer_registry.unregister(peer_id));

    // ProcessEvent with one post callback (plus the original call).
    let dispatch_registry = HookRegistry::new();
    let callback: HookCallback = Arc::new(|_ctx| {});
    let hook_id = dispatch_registry.register(FUNCTION, Vec::new(), vec![callback]);
    let mut dispatch_originals = 0usize;
    for _ in 0..WARMUP {
        dispatch_process_event(
            &dispatch_registry,
            &layouts,
            &NoMemory,
            &ops,
            0x1234,
            FUNCTION,
            parms.as_mut_ptr(),
            &mut || dispatch_originals += 1,
        );
    }
    let started = Instant::now();
    for _ in 0..ITERATIONS {
        dispatch_process_event(
            &dispatch_registry,
            &layouts,
            &NoMemory,
            &ops,
            0x1234,
            FUNCTION,
            parms.as_mut_ptr(),
            &mut || dispatch_originals += 1,
        );
    }
    let hook_dispatch_ns = started.elapsed().as_nanos() as f64 / ITERATIONS as f64;
    assert_eq!(dispatch_originals, WARMUP + ITERATIONS);
    assert!(dispatch_registry.unregister(hook_id));

    // Object-create fast miss and one-listener dispatch.
    let notify_miss = ObjectCreateRegistry::new();
    let mut miss_delivered = 0usize;
    for _ in 0..WARMUP {
        notify_miss.dispatch(
            &layouts,
            &NoMemory,
            OBJECT,
            ACTOR_CLASS,
            &mut |_entry, _object| miss_delivered += 1,
        );
    }
    let started = Instant::now();
    for _ in 0..ITERATIONS {
        notify_miss.dispatch(
            &layouts,
            &NoMemory,
            OBJECT,
            ACTOR_CLASS,
            &mut |_entry, _object| miss_delivered += 1,
        );
    }
    let notify_miss_ns = started.elapsed().as_nanos() as f64 / ITERATIONS as f64;
    assert_eq!(miss_delivered, 0);

    // Object-create miss on a populated table (unrelated class): guard +
    // class-set miss, no matching subscription.
    let notify_peer_miss = ObjectCreateRegistry::new();
    let notify_peer_cb: NotifyCallback = Arc::new(|_object| {});
    let notify_peer_id = notify_peer_miss.register(ACTOR_CLASS, true, notify_peer_cb);
    let mut peer_delivered = 0usize;
    for _ in 0..WARMUP {
        notify_peer_miss.dispatch(
            &layouts,
            &NoMemory,
            OBJECT,
            0x300,
            &mut |_entry, _object| peer_delivered += 1,
        );
    }
    let started = Instant::now();
    for _ in 0..ITERATIONS {
        notify_peer_miss.dispatch(
            &layouts,
            &NoMemory,
            OBJECT,
            0x300,
            &mut |_entry, _object| peer_delivered += 1,
        );
    }
    let notify_peer_miss_ns = started.elapsed().as_nanos() as f64 / ITERATIONS as f64;
    assert_eq!(peer_delivered, 0);
    assert!(notify_peer_miss.unregister(notify_peer_id));

    let notify_dispatch = ObjectCreateRegistry::new();
    let notify_cb: NotifyCallback = Arc::new(|_object| {});
    let notify_id = notify_dispatch.register(ACTOR_CLASS, true, notify_cb);
    let mut delivered = 0usize;
    for _ in 0..WARMUP {
        notify_dispatch.dispatch(
            &layouts,
            &NoMemory,
            OBJECT,
            ACTOR_CLASS,
            &mut |_entry, _object| delivered += 1,
        );
    }
    let started = Instant::now();
    for _ in 0..ITERATIONS {
        notify_dispatch.dispatch(
            &layouts,
            &NoMemory,
            OBJECT,
            ACTOR_CLASS,
            &mut |_entry, _object| delivered += 1,
        );
    }
    let notify_dispatch_ns = started.elapsed().as_nanos() as f64 / ITERATIONS as f64;
    assert_eq!(delivered, WARMUP + ITERATIONS);
    assert!(notify_dispatch.unregister(notify_id));

    black_box((miss_originals, dispatch_originals, delivered));
    println!(
        "H54_BENCH hook_miss_ns={hook_miss_ns:.2} hook_peer_miss_ns={hook_peer_miss_ns:.2} hook_dispatch_ns={hook_dispatch_ns:.2} notify_miss_ns={notify_miss_ns:.2} notify_peer_miss_ns={notify_peer_miss_ns:.2} notify_dispatch_ns={notify_dispatch_ns:.2}"
    );
}
