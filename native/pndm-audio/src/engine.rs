//! The public audio engine: loading, cache, voices and lazy output thread.

use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, UNIX_EPOCH};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SampleFormat, SizedSample, Stream};
use crossbeam_channel::{unbounded, Receiver, Sender};

use crate::cache::{AudioCache, DEFAULT_CACHE_LIMIT};
use crate::decode::decode_file;
use crate::mixer::{self, bus_volume, sanitize_volume, Command, Shared, Voice};
use crate::{Bus, PlayOptions};

/// Identifies one cached decoded file.
pub type AudioId = u64;

/// Identifies one live playback.
pub type PlayHandle = u64;

#[derive(Clone, Copy, Debug)]
struct DeviceInfo {
    sample_rate: u32,
    channels: usize,
}

struct HandleInfo {
    alive: Arc<AtomicBool>,
    bus: Bus,
}

/// State owned by the mixer thread handshake.  `receiver` is only present
/// while the thread is not running (initial state or after a failed start).
struct Runtime {
    sender: Option<Sender<Command>>,
    receiver: Option<Receiver<Command>>,
    stop: Option<Sender<()>>,
    join: Option<JoinHandle<()>>,
    device: Option<DeviceInfo>,
}

/// Native audio engine.
///
/// Cheap to construct: no device is touched until the first [`play`].  Every
/// method is safe to call from the game thread and never panics; the audio
/// callback never calls back into the engine or the game.
///
/// [`play`]: AudioEngine::play
pub struct AudioEngine {
    cache: Mutex<AudioCache>,
    bus_volumes: Arc<[AtomicU32; 4]>,
    handles: Mutex<HashMap<u64, HandleInfo>>,
    next_handle: AtomicU64,
    runtime: Mutex<Runtime>,
}

impl Default for AudioEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl AudioEngine {
    pub fn new() -> Self {
        Self::with_cache_limit(DEFAULT_CACHE_LIMIT)
    }

    /// Create an engine with a custom decoded-audio cap (bytes).
    pub fn with_cache_limit(limit: usize) -> Self {
        Self {
            cache: Mutex::new(AudioCache::new(limit)),
            bus_volumes: Arc::new([
                AtomicU32::new(1.0f32.to_bits()),
                AtomicU32::new(1.0f32.to_bits()),
                AtomicU32::new(1.0f32.to_bits()),
                AtomicU32::new(1.0f32.to_bits()),
            ]),
            handles: Mutex::new(HashMap::new()),
            next_handle: AtomicU64::new(1),
            runtime: Mutex::new(Runtime {
                sender: None,
                receiver: None,
                stop: None,
                join: None,
                device: None,
            }),
        }
    }

    /// `Ok(())` when an output device can be opened; otherwise a reason.
    ///
    /// This probes the default device without starting the output stream, so
    /// it is safe to call before the first sound.
    pub fn available(&self) -> Result<(), String> {
        let host = cpal::default_host();
        let device = host
            .default_output_device()
            .ok_or_else(|| "no audio output device is available".to_string())?;
        let config = device
            .default_output_config()
            .map_err(|err| format!("no usable audio output configuration: {err}"))?;
        if !supported_sample_format(config.sample_format()) {
            return Err(format!(
                "the output device uses an unsupported sample format ({:?})",
                config.sample_format()
            ));
        }
        Ok(())
    }

    /// Decode (or reuse a cached decoding of) `path`.
    ///
    /// Relative paths are resolved against the process working directory,
    /// which is the game's working directory.  The cache key includes the
    /// file's modification time, so editing a file is picked up on the next
    /// load.
    pub fn load(&self, path: &str) -> Result<AudioId, String> {
        let resolved = resolve_path(path)?;
        let metadata = fs::metadata(&resolved)
            .map_err(|err| format!("cannot open {}: {err}", resolved.display()))?;
        if !metadata.is_file() {
            return Err(format!("{} is not a file", resolved.display()));
        }
        let modified = metadata
            .modified()
            .ok()
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map(|duration| duration.as_nanos())
            .unwrap_or(0);
        let key = format!("{}\u{0}{}", resolved.to_string_lossy(), modified);

        {
            let mut cache = lock(&self.cache);
            if let Some(id) = cache.get(&key) {
                return Ok(id);
            }
        }

        let extension = resolved
            .extension()
            .and_then(|extension| extension.to_str())
            .map(|extension| extension.to_ascii_lowercase());
        let limit = lock(&self.cache).limit();
        let decoded = decode_file(&resolved, extension.as_deref(), limit)
            .map_err(|err| format!("cannot decode {}: {err}", resolved.display()))?;
        let mut cache = lock(&self.cache);
        cache.insert(key, Arc::new(decoded))
    }

    /// Start a voice for a cached id.  Starts the output stream on first use.
    ///
    /// Only the first call can wait for the device to open (bounded to five
    /// seconds).  Once the mixer runs, this just pushes one command to the
    /// audio thread; rendering never holds a lock the game thread needs.
    pub fn play(&self, id: AudioId, options: PlayOptions) -> Result<PlayHandle, String> {
        let audio = {
            let cache = lock(&self.cache);
            cache
                .get_audio(id)
                .ok_or_else(|| format!("audio id {id} is not loaded (or was evicted)"))?
        };

        let device = self.ensure_started()?;
        let handle = self.next_handle.fetch_add(1, Ordering::Relaxed).max(1);
        let alive = Arc::new(AtomicBool::new(true));

        {
            let mut handles = lock(&self.handles);
            handles.retain(|_, info| info.alive.load(Ordering::Relaxed));
            handles.insert(
                handle,
                HandleInfo {
                    alive: alive.clone(),
                    bus: options.bus,
                },
            );
        }

        let voice = Voice::new(handle, audio, device.sample_rate, options, alive.clone());
        let sender = lock(&self.runtime).sender.clone();
        let Some(sender) = sender else {
            lock(&self.handles).remove(&handle);
            return Err("the audio mixer is not running".to_string());
        };
        if sender.send(Command::Play(voice)).is_err() {
            lock(&self.handles).remove(&handle);
            self.mark_output_stopped();
            return Err("the audio mixer stopped unexpectedly".to_string());
        }
        Ok(handle)
    }

    /// Stop one handle.  Returns whether it was still known to the engine.
    pub fn stop(&self, handle: PlayHandle) -> bool {
        let known = lock(&self.handles).remove(&handle).is_some();
        if known {
            let sender = lock(&self.runtime).sender.clone();
            if let Some(sender) = sender {
                let _ = sender.send(Command::Stop(handle));
            }
        }
        known
    }

    /// Stop every voice, or every voice on one bus.
    pub fn stop_all(&self, bus: Option<Bus>) {
        {
            let mut handles = lock(&self.handles);
            for info in handles.values() {
                if bus.is_none_or(|bus| info.bus == bus) {
                    info.alive.store(false, Ordering::Release);
                }
            }
            if let Some(bus) = bus {
                handles.retain(|_, info| info.bus != bus);
            } else {
                handles.clear();
            }
        }
        let sender = lock(&self.runtime).sender.clone();
        if let Some(sender) = sender {
            let _ = sender.send(Command::StopAll { bus });
        }
    }

    /// Is the handle still producing sound?
    pub fn is_playing(&self, handle: PlayHandle) -> bool {
        let mut handles = lock(&self.handles);
        let alive = handles.get(&handle).map(|info| info.alive.clone());
        match alive {
            Some(alive) => {
                let playing = alive.load(Ordering::Acquire);
                if !playing {
                    handles.remove(&handle);
                }
                playing
            }
            None => false,
        }
    }

    /// Duration of a cached id in seconds.
    pub fn duration(&self, id: AudioId) -> Option<f64> {
        let cache = lock(&self.cache);
        cache.get_audio(id).map(|audio| audio.duration())
    }

    /// Set a bus volume; values are clamped to `0.0..=2.0`.
    pub fn set_bus_volume(&self, bus: Bus, volume: f32) {
        self.bus_volumes[bus.index()].store(sanitize_volume(volume).to_bits(), Ordering::Release);
    }

    /// Current bus volume.
    pub fn get_bus_volume(&self, bus: Bus) -> f32 {
        bus_volume(&self.bus_volumes, bus)
    }

    /// Number of decoded samples currently cached (diagnostics/tests).
    pub fn cached_bytes(&self) -> usize {
        lock(&self.cache).bytes()
    }

    fn ensure_started(&self) -> Result<DeviceInfo, String> {
        let mut runtime = lock(&self.runtime);
        if let Some(device) = runtime.device {
            return Ok(device);
        }
        if runtime.join.is_some() {
            return Err("the audio output is still starting".to_string());
        }

        let (sender, receiver) = match (runtime.sender.take(), runtime.receiver.take()) {
            (Some(sender), Some(receiver)) => (sender, receiver),
            _ => unbounded(),
        };
        runtime.sender = Some(sender);

        let (stop_tx, stop_rx) = unbounded::<()>();
        let (ready_tx, ready_rx) =
            std::sync::mpsc::channel::<Result<DeviceInfo, (String, Option<Receiver<Command>>)>>();
        let bus_volumes = self.bus_volumes.clone();

        let join = thread::Builder::new()
            .name("pndm-audio-mixer".to_string())
            .spawn(move || match start_output(receiver, bus_volumes) {
                Ok((stream, device)) => {
                    let _ = ready_tx.send(Ok(device));
                    // Keep the stream (and therefore the device callback) alive
                    // until the engine is dropped or times out.
                    let _ = stop_rx.recv();
                    drop(stream);
                }
                Err((error, receiver)) => {
                    let _ = ready_tx.send(Err((error, receiver)));
                }
            });

        let join = match join {
            Ok(join) => join,
            Err(err) => {
                let (sender, receiver) = unbounded();
                runtime.sender = Some(sender);
                runtime.receiver = Some(receiver);
                return Err(format!("cannot start the audio mixer thread: {err}"));
            }
        };

        match ready_rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(device)) => {
                runtime.device = Some(device);
                runtime.stop = Some(stop_tx);
                runtime.join = Some(join);
                Ok(device)
            }
            Ok(Err((error, receiver))) => {
                let _ = join.join();
                match receiver {
                    Some(receiver) => runtime.receiver = Some(receiver),
                    None => {
                        let (sender, receiver) = unbounded();
                        runtime.sender = Some(sender);
                        runtime.receiver = Some(receiver);
                    }
                }
                Err(error)
            }
            Err(_) => {
                // A hung device open must not freeze future calls.  Detach the
                // thread (it stops when the sentinel is received) and let the
                // next play try a fresh channel/thread.
                let _ = stop_tx.send(());
                runtime.sender = None;
                runtime.receiver = None;
                Err("timed out while opening the audio output device".to_string())
            }
        }
    }

    fn mark_output_stopped(&self) {
        let mut runtime = lock(&self.runtime);
        runtime.device = None;
        runtime.sender = None;
        runtime.receiver = None;
        runtime.stop = None;
        if let Some(join) = runtime.join.take() {
            let _ = join.join();
        }
    }
}

impl Drop for AudioEngine {
    fn drop(&mut self) {
        if let Ok(mut runtime) = self.runtime.lock() {
            runtime.sender = None;
            if let Some(stop) = runtime.stop.take() {
                let _ = stop.send(());
            }
            if let Some(join) = runtime.join.take() {
                let _ = join.join();
            }
        }
    }
}

fn supported_sample_format(format: SampleFormat) -> bool {
    matches!(
        format,
        SampleFormat::F32
            | SampleFormat::I16
            | SampleFormat::U16
            | SampleFormat::I32
            | SampleFormat::F64
    )
}

fn resolve_path(path: &str) -> Result<PathBuf, String> {
    if path.trim().is_empty() {
        return Err("audio path is empty".to_string());
    }
    let path = PathBuf::from(path);
    if path.is_absolute() {
        Ok(path)
    } else {
        std::env::current_dir()
            .map(|directory| directory.join(path))
            .map_err(|err| format!("cannot resolve the working directory: {err}"))
    }
}

type StreamOpenResult = Result<(Stream, DeviceInfo), (String, Option<Receiver<Command>>)>;

fn start_output(
    receiver: Receiver<Command>,
    bus_volumes: Arc<[AtomicU32; 4]>,
) -> StreamOpenResult {
    let host = cpal::default_host();
    let Some(device) = host.default_output_device() else {
        return Err((
            "no audio output device is available".to_string(),
            Some(receiver),
        ));
    };
    let supported = match device.default_output_config() {
        Ok(config) => config,
        Err(err) => {
            return Err((
                format!("no usable audio output configuration: {err}"),
                Some(receiver),
            ))
        }
    };
    let sample_format = supported.sample_format();
    let config: cpal::StreamConfig = supported.into();
    let device_info = DeviceInfo {
        sample_rate: config.sample_rate.0,
        channels: usize::from(config.channels),
    };
    let shared = Arc::new(Shared {
        voices: Mutex::new(Vec::new()),
        bus_volumes,
        channels: device_info.channels.max(1),
    });

    macro_rules! build {
        ($sample:ty) => {
            build_output_stream::<$sample>(&device, &config, shared, receiver)
        };
    }

    let stream = match sample_format {
        SampleFormat::F32 => build!(f32),
        SampleFormat::I16 => build!(i16),
        SampleFormat::U16 => build!(u16),
        SampleFormat::I32 => build!(i32),
        SampleFormat::F64 => build!(f64),
        other => {
            return Err((
                format!("the output device uses an unsupported sample format ({other:?})"),
                None,
            ))
        }
    };

    match stream {
        Ok(stream) => Ok((stream, device_info)),
        Err(error) => Err((error, None)),
    }
}

fn build_output_stream<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    shared: Arc<Shared>,
    commands: Receiver<Command>,
) -> Result<Stream, String>
where
    T: SizedSample + FromSample<f32>,
{
    let mut scratch = Vec::<f32>::new();
    let stream = device
        .build_output_stream(
            config,
            move |data: &mut [T], _info: &cpal::OutputCallbackInfo| {
                if scratch.len() != data.len() {
                    scratch.resize(data.len(), 0.0);
                }
                mixer::render_buffer(&mut scratch, &shared, &commands);
                for (destination, source) in data.iter_mut().zip(scratch.iter()) {
                    *destination = T::from_sample(*source);
                }
            },
            |_error: cpal::StreamError| {
                // The device disappeared.  The next play probes again; there is
                // nothing useful to log from the real-time thread here.
            },
            None,
        )
        .map_err(|err| format!("cannot open the audio output stream: {err}"))?;
    stream
        .play()
        .map_err(|err| format!("cannot start the audio output stream: {err}"))?;
    Ok(stream)
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::time::SystemTime;

    struct TempFile(PathBuf);

    impl Drop for TempFile {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }

    fn wav_i16(sample_rate: u32, samples: &[i16]) -> Vec<u8> {
        let data_len = (samples.len() * 2) as u32;
        let mut out = Vec::new();
        out.extend_from_slice(b"RIFF");
        out.extend_from_slice(&(36 + data_len).to_le_bytes());
        out.extend_from_slice(b"WAVEfmt ");
        out.extend_from_slice(&16u32.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&sample_rate.to_le_bytes());
        out.extend_from_slice(&(sample_rate * 2).to_le_bytes());
        out.extend_from_slice(&2u16.to_le_bytes());
        out.extend_from_slice(&16u16.to_le_bytes());
        out.extend_from_slice(b"data");
        out.extend_from_slice(&data_len.to_le_bytes());
        for sample in samples {
            out.extend_from_slice(&sample.to_le_bytes());
        }
        out
    }

    fn temp_wav(name: &str) -> TempFile {
        let path = std::env::temp_dir().join(format!(
            "pndm-audio-{name}-{}-{}.wav",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|duration| duration.as_nanos())
                .unwrap_or(0)
        ));
        let mut file = fs::File::create(&path).expect("create wav");
        file.write_all(&wav_i16(8_000, &[0, 1000, -1000, 0]))
            .expect("write wav");
        TempFile(path)
    }

    #[test]
    fn loading_the_same_path_twice_uses_the_cache() {
        let temp = temp_wav("cache");
        let engine = AudioEngine::new();
        let first = engine.load(temp.0.to_str().unwrap()).expect("first load");
        let second = engine.load(temp.0.to_str().unwrap()).expect("second load");
        assert_eq!(first, second);
        assert!((engine.duration(first).unwrap() - 4.0 / 8_000.0).abs() < 1e-9);
        assert_eq!(engine.cached_bytes(), 4 * 4);
    }

    #[test]
    fn files_larger_than_the_cache_limit_are_rejected_before_caching() {
        let temp = temp_wav("toolarge");
        let engine = AudioEngine::with_cache_limit(8);
        let error = engine.load(temp.0.to_str().unwrap()).unwrap_err();
        assert!(error.contains("limit"), "{error}");
        assert_eq!(engine.cached_bytes(), 0);
    }

    #[test]
    fn missing_files_and_unknown_ids_fail_softly() {
        let engine = AudioEngine::new();
        assert!(engine.load("/definitely/not/here.wav").is_err());
        assert!(engine.play(999, PlayOptions::default()).is_err());
        assert_eq!(engine.duration(999), None);
        assert!(!engine.is_playing(999));
        assert!(!engine.stop(999));
    }

    #[test]
    fn bus_volumes_round_trip_and_clamp() {
        let engine = AudioEngine::new();
        assert_eq!(engine.get_bus_volume(Bus::Sfx), 1.0);
        engine.set_bus_volume(Bus::Voice, 0.25);
        assert_eq!(engine.get_bus_volume(Bus::Voice), 0.25);
        engine.set_bus_volume(Bus::Music, 9.0);
        assert_eq!(engine.get_bus_volume(Bus::Music), 2.0);
        engine.set_bus_volume(Bus::Ui, -1.0);
        assert_eq!(engine.get_bus_volume(Bus::Ui), 0.0);
    }

    #[test]
    fn available_never_panics() {
        let engine = AudioEngine::new();
        let _ = engine.available();
    }

    #[test]
    fn play_without_a_device_returns_an_error() {
        let engine = AudioEngine::new();
        if engine.available().is_ok() {
            // A real device exists on this machine; do not make test noise.
            return;
        }
        let temp = temp_wav("nodevice");
        let id = engine.load(temp.0.to_str().unwrap()).expect("load");
        let error = engine
            .play(id, PlayOptions::default())
            .expect_err("no device should fail");
        assert!(!error.is_empty());
    }
}
