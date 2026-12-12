//! Mixing, sample-rate conversion and the command queue shared with the
//! output thread.

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use crossbeam_channel::Receiver;

use crate::decode::DecodedAudio;
use crate::PlayOptions;

/// Mixer buses.  Each bus has an independent volume applied to every voice on
/// it; the voice volume is applied on top.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Bus {
    Voice,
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

/// One active sound.  Rendered by the output callback; never touched by the
/// game thread.
pub(crate) struct Voice {
    pub handle: u64,
    pub audio: Arc<DecodedAudio>,
    /// Source frame position, fractional for linear resampling.
    pos: f64,
    /// Source frames consumed per output frame.
    step: f64,
    volume: f32,
    bus: Bus,
    looped: bool,
    pub alive: Arc<AtomicBool>,
}

impl Voice {
    pub fn new(
        handle: u64,
        audio: Arc<DecodedAudio>,
        device_rate: u32,
        options: PlayOptions,
        alive: Arc<AtomicBool>,
    ) -> Self {
        let source_rate = f64::from(audio.sample_rate.max(1));
        let device_rate = f64::from(device_rate.max(1));
        Self {
            handle,
            audio,
            pos: 0.0,
            step: source_rate / device_rate,
            volume: sanitize_volume(options.volume),
            bus: options.bus,
            looped: options.looped,
            alive,
        }
    }

    pub fn bus(&self) -> Bus {
        self.bus
    }

    /// Mix this voice into an interleaved output buffer.
    ///
    /// Returns `false` when the voice ended during this buffer and should be
    /// dropped.  Missing output channels duplicate the last source channel
    /// (mono becomes stereo).  Extra source channels are ignored.
    pub fn render(&mut self, out: &mut [f32], out_channels: usize, gain: f32) -> bool {
        let frames = self.audio.frames;
        let out_channels = out_channels.max(1);
        if frames == 0 || out_channels == 0 || out.len() < out_channels {
            return false;
        }

        let src_channels = usize::from(self.audio.channels.max(1));
        let output_frames = out.len() / out_channels;
        let total_gain = self.volume * gain;

        for frame in 0..output_frames {
            if self.pos >= frames as f64 {
                if self.looped {
                    self.pos %= frames as f64;
                } else {
                    return false;
                }
            }
            let base = self.pos as usize;
            let fraction = (self.pos - base as f64) as f32;
            let next = if base + 1 < frames {
                base + 1
            } else if self.looped {
                0
            } else {
                base
            };

            for channel in 0..out_channels {
                let source_channel = if channel < src_channels {
                    channel
                } else {
                    src_channels - 1
                };
                let offset = base * src_channels + source_channel;
                let next_offset = next * src_channels + source_channel;
                let current = self.audio.samples[offset];
                let following = self.audio.samples[next_offset];
                let sample = current + (following - current) * fraction;
                out[frame * out_channels + channel] += sample * total_gain;
            }

            self.pos += self.step;
        }

        // A voice that lands exactly on the end is kept for this buffer; the
        // next callback reports `false` from the check above.  This avoids
        // dropping the final buffer when the source length is a multiple of
        // the output period.
        true
    }
}

pub(crate) enum Command {
    Play(Voice),
    Stop(u64),
    StopAll { bus: Option<Bus> },
}

pub(crate) struct Shared {
    pub voices: Mutex<Vec<Voice>>,
    pub bus_volumes: Arc<[AtomicU32; 4]>,
    pub channels: usize,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub(crate) fn sanitize_volume(volume: f32) -> f32 {
    if volume.is_finite() {
        volume.clamp(0.0, 2.0)
    } else {
        1.0
    }
}

pub(crate) fn bus_volume(volumes: &[AtomicU32; 4], bus: Bus) -> f32 {
    f32::from_bits(volumes[bus.index()].load(Ordering::Relaxed)).clamp(0.0, 2.0)
}

/// Drain pending commands, render every live voice and clamp the result.
///
/// Runs on the audio callback thread only.
pub(crate) fn render_buffer(data: &mut [f32], shared: &Shared, commands: &Receiver<Command>) {
    let channels = shared.channels.max(1);
    let mut voices = lock(&shared.voices);

    while let Ok(command) = commands.try_recv() {
        match command {
            Command::Play(voice) => voices.push(voice),
            Command::Stop(handle) => {
                for voice in voices.iter() {
                    if voice.handle == handle {
                        voice.alive.store(false, Ordering::Release);
                    }
                }
                voices.retain(|voice| voice.handle != handle);
            }
            Command::StopAll { bus } => {
                for voice in voices.iter() {
                    if bus.is_none_or(|bus| voice.bus() == bus) {
                        voice.alive.store(false, Ordering::Release);
                    }
                }
                if let Some(bus) = bus {
                    voices.retain(|voice| voice.bus() != bus);
                } else {
                    voices.clear();
                }
            }
        }
    }

    data.fill(0.0);
    let volumes: [f32; 4] = [
        bus_volume(&shared.bus_volumes, Bus::Voice),
        bus_volume(&shared.bus_volumes, Bus::Sfx),
        bus_volume(&shared.bus_volumes, Bus::Music),
        bus_volume(&shared.bus_volumes, Bus::Ui),
    ];

    voices.retain_mut(|voice| {
        if !voice.alive.load(Ordering::Acquire) {
            return false;
        }
        let gain = volumes[voice.bus().index()];
        let keep = voice.render(data, channels, gain);
        if !keep {
            voice.alive.store(false, Ordering::Release);
        }
        keep
    });

    // Digital silence is a hard ceiling: never send out-of-range samples to
    // the device, no matter how many voices were summed.
    for sample in data.iter_mut() {
        *sample = sample.clamp(-1.0, 1.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn voice(samples: Vec<f32>, rate: u32, options: PlayOptions, device_rate: u32) -> Voice {
        let audio =
            Arc::new(DecodedAudio::from_interleaved(samples, 1, rate).expect("synthetic audio"));
        Voice::new(
            1,
            audio,
            device_rate,
            options,
            Arc::new(AtomicBool::new(true)),
        )
    }

    fn stereo_voice(left: Vec<f32>, right: Vec<f32>) -> Voice {
        let mut samples = Vec::with_capacity(left.len() * 2);
        for (l, r) in left.into_iter().zip(right) {
            samples.push(l);
            samples.push(r);
        }
        let audio = Arc::new(DecodedAudio::from_interleaved(samples, 2, 8_000).unwrap());
        Voice::new(
            1,
            audio,
            8_000,
            PlayOptions::default(),
            Arc::new(AtomicBool::new(true)),
        )
    }

    #[test]
    fn per_voice_and_bus_volumes_multiply() {
        let options = PlayOptions {
            volume: 0.5,
            bus: Bus::Voice,
            looped: false,
        };
        let mut voice = voice(vec![0.5; 4], 8_000, options, 8_000);
        let mut out = [0.0f32; 4];
        assert!(voice.render(&mut out, 1, 0.5)); // 0.5 sample * 0.5 voice * 0.5 bus
        for sample in out {
            assert!((sample - 0.125).abs() < 1e-6, "{sample}");
        }
    }

    #[test]
    fn mono_is_duplicated_to_stereo() {
        let mut voice = voice(vec![0.25; 2], 8_000, PlayOptions::default(), 8_000);
        let mut out = [0.0f32; 4];
        assert!(voice.render(&mut out, 2, 1.0));
        assert!((out[0] - 0.25).abs() < 1e-6);
        assert!((out[1] - 0.25).abs() < 1e-6);
        assert!((out[2] - 0.25).abs() < 1e-6);
        assert!((out[3] - 0.25).abs() < 1e-6);
    }

    #[test]
    fn stereo_channels_are_kept_separate() {
        let mut voice = stereo_voice(vec![0.1, 0.2], vec![-0.1, -0.2]);
        let mut out = [0.0f32; 4];
        assert!(voice.render(&mut out, 2, 1.0));
        assert!((out[0] - 0.1).abs() < 1e-6);
        assert!((out[1] + 0.1).abs() < 1e-6);
        assert!((out[2] - 0.2).abs() < 1e-6);
        assert!((out[3] + 0.2).abs() < 1e-6);
    }

    #[test]
    fn linear_resampler_upsamples_at_half_step() {
        // Source 4 Hz sampled into an 8 Hz device -> step 0.5.
        let samples = vec![0.0, 1.0, 0.0, -1.0];
        let mut voice = voice(samples, 4, PlayOptions::default(), 8);
        let mut out = [0.0f32; 8];
        assert!(voice.render(&mut out, 1, 1.0));
        let expected = [0.0, 0.5, 1.0, 0.5, 0.0, -0.5, -1.0, -1.0];
        for (actual, expected) in out.iter().zip(expected) {
            assert!((actual - expected).abs() < 1e-6, "{actual} != {expected}");
        }
        // The next buffer starts after the source ended.
        let mut tail = [0.0f32; 8];
        assert!(!voice.render(&mut tail, 1, 1.0));
    }

    #[test]
    fn linear_resampler_downsamples() {
        let samples = vec![0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0];
        let mut voice = voice(samples, 8, PlayOptions::default(), 4); // step 2.0
        let mut out = [0.0f32; 4];
        assert!(voice.render(&mut out, 1, 1.0));
        assert_eq!(out, [0.0, 2.0, 4.0, 6.0]);
    }

    #[test]
    fn looping_wraps_to_the_start() {
        let options = PlayOptions {
            looped: true,
            ..PlayOptions::default()
        };
        let mut voice = voice(vec![0.0, 1.0], 2, options, 2);
        let mut out = [0.0f32; 6];
        assert!(voice.render(&mut out, 1, 1.0));
        assert_eq!(out, [0.0, 1.0, 0.0, 1.0, 0.0, 1.0]);
    }

    #[test]
    fn the_final_mix_is_clamped() {
        let (tx, rx) = crossbeam_channel::unbounded();
        let shared = Shared {
            voices: Mutex::new(Vec::new()),
            bus_volumes: Arc::new([
                AtomicU32::new(1.0f32.to_bits()),
                AtomicU32::new(1.0f32.to_bits()),
                AtomicU32::new(1.0f32.to_bits()),
                AtomicU32::new(1.0f32.to_bits()),
            ]),
            channels: 2,
        };
        for handle in 0..2 {
            let audio = Arc::new(DecodedAudio::from_interleaved(vec![0.9; 4], 1, 8_000).unwrap());
            let voice = Voice::new(
                handle,
                audio,
                8_000,
                PlayOptions::default(),
                Arc::new(AtomicBool::new(true)),
            );
            tx.send(Command::Play(voice)).unwrap();
        }
        let mut out = [0.0f32; 8];
        render_buffer(&mut out, &shared, &rx);
        for sample in out {
            assert!((sample - 1.0).abs() < 1e-6, "clamped to {sample}");
        }
    }

    #[test]
    fn volumes_are_clamped_and_nan_becomes_one() {
        assert_eq!(sanitize_volume(-1.0), 0.0);
        assert_eq!(sanitize_volume(3.0), 2.0);
        assert_eq!(sanitize_volume(f32::NAN), 1.0);
    }
}
