//! Platform hooks the Lua layer needs from the loader.
//!
//! Callback IDs index functions stored in the host's Lua registry.  The real
//! loader wraps IDs in `pndm-hook` / `pndm-ue` callbacks that call the
//! `dispatch_*` free functions; unit tests use the mock in this module.

use std::sync::Arc;

/// Logging sink used by `print`, caught Lua errors and the Lua watchdog.
///
/// The watchdog logs from a monitor thread, so the sink must be safe to call
/// from another thread; it never runs Lua or touches the game.
pub trait Logger: Send + Sync + 'static {
    fn log(&self, line: &str);
}

/// A logger that discards output (useful for tests and before the loader log
/// is available).
pub struct NullLogger;

impl Logger for NullLogger {
    fn log(&self, _line: &str) {}
}

/// A logger that forwards to a closure.
pub struct FnLogger<F: Fn(&str) + Send + Sync + 'static>(pub F);

impl<F: Fn(&str) + Send + Sync + 'static> Logger for FnLogger<F> {
    fn log(&self, line: &str) {
        (self.0)(line)
    }
}

/// Registry/timing/input operations supplied by the loader.
pub trait Services: 'static {
    fn execute_in_game_thread(&self, callback: u64);
    fn execute_with_delay(&self, ms: u64, callback: u64);
    fn loop_async(&self, ms: u64, callback: u64);

    fn register_hook(
        &self,
        path: &str,
        pre: Option<u64>,
        post: Option<u64>,
    ) -> Result<(u64, u64), String>;
    fn unregister_hook(&self, id: u64) -> bool;

    fn register_notify(&self, class_path: &str, callback: u64) -> Result<u64, String>;
    fn unregister_notify(&self, id: u64) -> bool;

    fn register_key(&self, key: &str, modifiers: &[String], callback: u64) -> Result<u64, String>;
    fn unregister_key(&self, id: u64) -> bool;
    fn is_key_registered(&self, key: &str, modifiers: &[String]) -> bool;

    /// Native audio engine exposed as the `PndmAudio` global.
    ///
    /// Hosts without audio support keep the default (`None`); the Lua global
    /// is still installed and reports "not installed" through `available()`.
    fn audio(&self) -> Option<Arc<dyn crate::audio::Audio>> {
        None
    }

    /// Native Steamworks networking bridge exposed as the `PndmNet` global.
    ///
    /// Hosts without Steamworks support keep the default (`None`); the Lua
    /// global is still installed and fails soft through `available()`.
    fn net(&self) -> Option<Arc<dyn crate::net::Net>> {
        None
    }

    /// Opt-in loopback event bridge exposed as the `PndmBridge` global.
    ///
    /// Hosts without a bridge keep the default (`None`); the Lua global is
    /// still installed and fails soft through `available()`.
    fn bridge(&self) -> Option<Arc<dyn crate::bridge::Bridge>> {
        None
    }

    /// Trigger an in-game background update stage (`PNDM.installUpdate()`).
    ///
    /// Hosts without self-update support keep the default (`Err(...)`);
    /// Lua receives `(false, reason)`.
    fn install_update(&self) -> Result<(), String> {
        Err("in-game update installer is unavailable".into())
    }
}

type MockHook = (String, Option<u64>, Option<u64>);

/// Test services: record calls and never touch the engine.
#[derive(Default)]
pub struct MockServices {
    pub lines: std::sync::Mutex<Vec<String>>,
    pub hooks: std::sync::Mutex<Vec<MockHook>>,
    pub notifications: std::sync::Mutex<Vec<String>>,
    pub keys: std::sync::Mutex<Vec<(String, Vec<String>)>>,
    pub key_ids: std::sync::Mutex<std::collections::HashMap<u64, (String, Vec<String>)>>,
    pub timers: std::sync::Mutex<Vec<(u64, u64)>>,
    pub loops: std::sync::Mutex<Vec<(u64, u64)>>,
    pub jobs: std::sync::Mutex<Vec<u64>>,
    audio: std::sync::Mutex<Option<Arc<dyn crate::audio::Audio>>>,
    net: std::sync::Mutex<Option<Arc<dyn crate::net::Net>>>,
    bridge: std::sync::Mutex<Option<Arc<dyn crate::bridge::Bridge>>>,
    #[allow(clippy::type_complexity)]
    install_update_handler:
        std::sync::Mutex<Option<Box<dyn Fn() -> Result<(), String> + Send + Sync>>>,
    pub install_update_calls: std::sync::atomic::AtomicUsize,
    next: std::sync::atomic::AtomicU64,
}

impl MockServices {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// Install the fake/real audio engine used by `PndmAudio`.
    pub fn set_audio(&self, audio: Arc<dyn crate::audio::Audio>) {
        *self.audio.lock().unwrap() = Some(audio);
    }

    /// Create services with an audio engine already installed.
    pub fn with_audio(audio: Arc<dyn crate::audio::Audio>) -> Arc<Self> {
        let services = Self::new();
        services.set_audio(audio);
        services
    }

    /// Install the fake/real networking bridge used by `PndmNet`.
    pub fn set_net(&self, net: Arc<dyn crate::net::Net>) {
        *self.net.lock().unwrap() = Some(net);
    }

    /// Create services with a networking bridge already installed.
    pub fn with_net(net: Arc<dyn crate::net::Net>) -> Arc<Self> {
        let services = Self::new();
        services.set_net(net);
        services
    }

    /// Install the local event bridge used by `PndmBridge` and `Mod.bridge`.
    pub fn set_bridge(&self, bridge: Arc<dyn crate::bridge::Bridge>) {
        *self.bridge.lock().unwrap() = Some(bridge);
    }

    /// Create services with a local event bridge already installed.
    pub fn with_bridge(bridge: Arc<dyn crate::bridge::Bridge>) -> Arc<Self> {
        let services = Self::new();
        services.set_bridge(bridge);
        services
    }

    /// Install the handler invoked by `PNDM.installUpdate()`.
    pub fn set_install_update<F>(&self, handler: F)
    where
        F: Fn() -> Result<(), String> + Send + Sync + 'static,
    {
        *self.install_update_handler.lock().unwrap() = Some(Box::new(handler));
    }

    fn next_id(&self) -> u64 {
        self.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1
    }
}

impl Services for MockServices {
    fn execute_in_game_thread(&self, callback: u64) {
        self.jobs.lock().unwrap().push(callback);
    }

    fn execute_with_delay(&self, ms: u64, callback: u64) {
        self.timers.lock().unwrap().push((ms, callback));
    }

    fn loop_async(&self, ms: u64, callback: u64) {
        self.loops.lock().unwrap().push((ms, callback));
    }

    fn register_hook(
        &self,
        path: &str,
        pre: Option<u64>,
        post: Option<u64>,
    ) -> Result<(u64, u64), String> {
        self.hooks
            .lock()
            .unwrap()
            .push((path.to_string(), pre, post));
        let pre_id = pre.map(|_| self.next_id()).unwrap_or(0);
        let post_id = post.map(|_| self.next_id()).unwrap_or(0);
        Ok((pre_id, post_id))
    }

    fn unregister_hook(&self, _id: u64) -> bool {
        true
    }

    fn register_notify(&self, class_path: &str, callback: u64) -> Result<u64, String> {
        self.notifications
            .lock()
            .unwrap()
            .push(format!("{class_path}#{callback}"));
        Ok(self.next_id())
    }

    fn unregister_notify(&self, _id: u64) -> bool {
        true
    }

    fn register_key(&self, key: &str, modifiers: &[String], _callback: u64) -> Result<u64, String> {
        let id = self.next_id();
        self.keys
            .lock()
            .unwrap()
            .push((key.to_string(), modifiers.to_vec()));
        self.key_ids
            .lock()
            .unwrap()
            .insert(id, (key.to_string(), modifiers.to_vec()));
        Ok(id)
    }

    fn unregister_key(&self, id: u64) -> bool {
        self.key_ids.lock().unwrap().remove(&id).is_some()
    }

    fn is_key_registered(&self, key: &str, modifiers: &[String]) -> bool {
        self.key_ids
            .lock()
            .unwrap()
            .values()
            .any(|(candidate, mods)| candidate == key && mods == modifiers)
    }

    fn audio(&self) -> Option<Arc<dyn crate::audio::Audio>> {
        self.audio.lock().unwrap().clone()
    }

    fn net(&self) -> Option<Arc<dyn crate::net::Net>> {
        self.net.lock().unwrap().clone()
    }

    fn bridge(&self) -> Option<Arc<dyn crate::bridge::Bridge>> {
        self.bridge.lock().unwrap().clone()
    }

    fn install_update(&self) -> Result<(), String> {
        self.install_update_calls
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let guard = self.install_update_handler.lock().unwrap();
        match guard.as_deref() {
            Some(handler) => handler(),
            None => Err("in-game update installer is unavailable".into()),
        }
    }
}
