//! Native audio decoding and mixing for PandemoniumLoader.
//!
//! `pndm-audio` is deliberately independent of Lua and of the Unreal Engine:
//! [`AudioEngine`] takes plain paths and numbers, decodes complete files into
//! interleaved `f32` PCM, keeps the decoded audio in a size-bounded LRU cache
//! and mixes active voices on a dedicated output thread (`cpal`).  The Lua
//! binding in `pndm-lua` adapts this engine to the `PndmAudio` global through
//! the `Services` trait.
//!
//! The engine never panics across its public API: every failure is a
//! [`Result`]/`Option`, including a missing audio device.  This matters
//! because the game must keep running on machines without a usable output.
//!
//! Decoding uses [`symphonia`](https://github.com/pdeljanov/Symphonia)
//! (MPL-2.0) for WAV, Ogg/Vorbis, MP3 and FLAC.  Output uses
//! [`cpal`](https://github.com/RustAudio/cpal) (Apache-2.0), which selects
//! WASAPI on Windows and ALSA on Linux.

mod cache;
mod decode;
mod engine;
mod mixer;

pub use cache::{AudioCache, DEFAULT_CACHE_LIMIT};
pub use decode::{decode_bytes, decode_file, DecodedAudio, MAX_DECODED_BYTES};
pub use engine::{AudioEngine, AudioId, PlayHandle};
pub use mixer::Bus;

/// Options for one playback.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PlayOptions {
    /// Per-voice gain, clamped to `0.0..=2.0` when played.
    pub volume: f32,
    /// Mixer bus; each bus has its own volume.
    pub bus: Bus,
    /// Restart at the beginning when the source ends.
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
