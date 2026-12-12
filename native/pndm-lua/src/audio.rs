//! Native audio bridge used by the `PndmAudio` Lua global.
//!
//! The real implementation (`pndm-audio`) lives behind [`Audio`].  The loader
//! supplies it through [`crate::services::Services::audio`]; unit tests use
//! [`MockAudio`], and a host without an audio service gets
//! [`UnavailableAudio`] so the global always exists and fails softly.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

/// Mixer bus names shared with `PndmAudio`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[derive(Default)]
pub enum Bus {
    Voice,
    #[default]
    Sfx,
    Music,
    Ui,
}

impl Bus {
    pub const ALL: [Bus; 4] = [Bus::Voice, Bus::Sfx, Bus::Music, Bus::Ui];

    pub fn index(self) -> usize {
        match self {
            Bus::Voice => 0,
            Bus::Sfx => 1,
            Bus::Music => 2,
            Bus::Ui => 3,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Bus::Voice => "voice",
            Bus::Sfx => "sfx",
            Bus::Music => "music",
            Bus::Ui => "ui",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "voice" => Some(Bus::Voice),
            "sfx" => Some(Bus::Sfx),
            "music" => Some(Bus::Music),
            "ui" => Some(Bus::Ui),
            _ => None,
        }
    }
}


/// Options accepted by [`Audio::play`].
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PlayOptions {
    pub volume: f32,
    pub bus: Bus,
    pub looped: bool,
}

impl Default for PlayOptions {
    fn default() -> Self {
        Self {
            volume: 1.0,
            bus: Bus::Sfx,
            looped: false,
        }
    }
}

/// Operations exposed to Lua as the `PndmAudio` table.
///
/// Implementations must never panic; failures are `Err(reason)` or `None`.
/// The engine is shared with the audio output thread, so implementations must
/// be thread-safe.
pub trait Audio: Send + Sync + 'static {
    fn load(&self, path: &str) -> Result<u64, String>;
    fn play(&self, id: u64, options: PlayOptions) -> Result<u64, String>;
    fn stop(&self, handle: u64) -> bool;
    fn stop_all(&self, bus: Option<Bus>);
    fn is_playing(&self, handle: u64) -> bool;
    fn duration(&self, id: u64) -> Option<f64>;
    fn set_bus_volume(&self, bus: Bus, volume: f32);
    fn get_bus_volume(&self, bus: Bus) -> f32;
    /// `Ok(())` when sound can be produced, otherwise a reason.
    fn available(&self) -> Result<(), String>;
}

/// Stand-in used when the loader did not install a native audio engine.
pub struct UnavailableAudio {
    reason: String,
}

impl Default for UnavailableAudio {
    fn default() -> Self {
        Self {
            reason: "the native audio backend is not installed".to_string(),
        }
    }
}

impl UnavailableAudio {
    pub fn with_reason(reason: impl Into<String>) -> Self {
        Self {
            reason: reason.into(),
        }
    }
}

impl Audio for UnavailableAudio {
    fn load(&self, _path: &str) -> Result<u64, String> {
        Err(self.reason.clone())
    }

    fn play(&self, _id: u64, _options: PlayOptions) -> Result<u64, String> {
        Err(self.reason.clone())
    }

    fn stop(&self, _handle: u64) -> bool {
        false
    }

    fn stop_all(&self, _bus: Option<Bus>) {}

    fn is_playing(&self, _handle: u64) -> bool {
        false
    }

    fn duration(&self, _id: u64) -> Option<f64> {
        None
    }

    fn set_bus_volume(&self, _bus: Bus, _volume: f32) {}

    fn get_bus_volume(&self, _bus: Bus) -> f32 {
        1.0
    }

    fn available(&self) -> Result<(), String> {
        Err(self.reason.clone())
    }
}

/// Recording fake for the Lua tests.
pub struct MockAudio {
    failure: Mutex<Option<String>>,
    next_id: AtomicU64,
    next_handle: AtomicU64,
    pub loads: Mutex<Vec<String>>,
    pub plays: Mutex<Vec<(u64, PlayOptions)>>,
    pub stops: Mutex<Vec<u64>>,
    pub stop_all_calls: Mutex<Vec<Option<Bus>>>,
    pub durations: Mutex<HashMap<u64, f64>>,
    /// Live handle -> bus, so `stop_all(Some(bus))` only stops that bus.
    pub playing: Mutex<HashMap<u64, Bus>>,
    pub bus_volumes: Mutex<[f32; 4]>,
}

impl Default for MockAudio {
    fn default() -> Self {
        Self {
            failure: Mutex::new(None),
            next_id: AtomicU64::new(1),
            next_handle: AtomicU64::new(1),
            loads: Mutex::new(Vec::new()),
            plays: Mutex::new(Vec::new()),
            stops: Mutex::new(Vec::new()),
            stop_all_calls: Mutex::new(Vec::new()),
            durations: Mutex::new(HashMap::new()),
            playing: Mutex::new(HashMap::new()),
            bus_volumes: Mutex::new([1.0; 4]),
        }
    }
}

impl MockAudio {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// A fake whose device could not be opened.
    pub fn unavailable(reason: &str) -> Arc<Self> {
        let audio = Arc::new(Self::default());
        *audio.failure.lock().unwrap() = Some(reason.to_string());
        audio
    }

    fn check(&self) -> Result<(), String> {
        match &*self.failure.lock().unwrap() {
            Some(reason) => Err(reason.clone()),
            None => Ok(()),
        }
    }
}

impl Audio for MockAudio {
    fn load(&self, path: &str) -> Result<u64, String> {
        self.check()?;
        self.loads.lock().unwrap().push(path.to_string());
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.durations.lock().unwrap().insert(id, 2.5);
        Ok(id)
    }

    fn play(&self, id: u64, options: PlayOptions) -> Result<u64, String> {
        self.check()?;
        if !self.durations.lock().unwrap().contains_key(&id) {
            return Err(format!("audio id {id} is not loaded"));
        }
        self.plays.lock().unwrap().push((id, options));
        let handle = self.next_handle.fetch_add(1, Ordering::Relaxed);
        self.playing.lock().unwrap().insert(handle, options.bus);
        Ok(handle)
    }

    fn stop(&self, handle: u64) -> bool {
        self.stops.lock().unwrap().push(handle);
        self.playing.lock().unwrap().remove(&handle).is_some()
    }

    fn stop_all(&self, bus: Option<Bus>) {
        self.stop_all_calls.lock().unwrap().push(bus);
        let mut playing = self.playing.lock().unwrap();
        if let Some(bus) = bus {
            playing.retain(|_, candidate| *candidate != bus);
        } else {
            playing.clear();
        }
    }

    fn is_playing(&self, handle: u64) -> bool {
        self.playing.lock().unwrap().contains_key(&handle)
    }

    fn duration(&self, id: u64) -> Option<f64> {
        self.durations.lock().unwrap().get(&id).copied()
    }

    fn set_bus_volume(&self, bus: Bus, volume: f32) {
        if volume.is_finite() {
            self.bus_volumes.lock().unwrap()[bus.index()] = volume.clamp(0.0, 2.0);
        }
    }

    fn get_bus_volume(&self, bus: Bus) -> f32 {
        self.bus_volumes.lock().unwrap()[bus.index()]
    }

    fn available(&self) -> Result<(), String> {
        self.check()
    }
}
