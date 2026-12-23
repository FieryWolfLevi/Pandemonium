//! Symphonia decoding into interleaved `f32` PCM.

use std::fs::File;
use std::io::Cursor;
use std::path::Path;

use symphonia::core::codecs::audio::AudioDecoderOptions;
use symphonia::core::errors::Error;
use symphonia::core::formats::probe::Hint;
use symphonia::core::formats::{FormatOptions, TrackType};
use symphonia::core::io::{MediaSource, MediaSourceStream};
use symphonia::core::meta::MetadataOptions;

/// Hard per-file ceiling for in-memory decoding, regardless of the cache.
///
/// Callers with a smaller cache should pass their own limit (see
/// [`decode_file`]); this constant only protects [`decode_bytes`] from
/// runaway expansion when a tiny compressed file decodes to hours of PCM.
pub const MAX_DECODED_BYTES: usize = 512 * 1024 * 1024;

/// A completely decoded audio file.
#[derive(Debug)]
pub struct DecodedAudio {
    /// Interleaved `f32` samples in `-1.0..=1.0` (source gain is not changed).
    pub samples: Vec<f32>,
    /// Source channel count (at least 1).
    pub channels: u16,
    /// Source sample rate in Hz (at least 1).
    pub sample_rate: u32,
    /// Number of interleaved frames (`samples.len() / channels`).
    pub frames: usize,
}

impl DecodedAudio {
    /// Build a decoded buffer from interleaved samples.
    pub fn from_interleaved(
        samples: Vec<f32>,
        channels: u16,
        sample_rate: u32,
    ) -> Result<Self, String> {
        if channels == 0 {
            return Err("audio has no channels".to_string());
        }
        if sample_rate == 0 {
            return Err("audio has a zero sample rate".to_string());
        }
        if !samples.len().is_multiple_of(usize::from(channels)) {
            return Err("audio sample buffer is not frame-aligned".to_string());
        }
        let frames = samples.len() / usize::from(channels);
        if frames == 0 {
            return Err("audio contains no samples".to_string());
        }
        Ok(Self {
            samples,
            channels,
            sample_rate,
            frames,
        })
    }

    /// Length in seconds.
    pub fn duration(&self) -> f64 {
        self.frames as f64 / f64::from(self.sample_rate.max(1))
    }

    /// Approximate heap footprint of the decoded samples.
    pub fn bytes(&self) -> usize {
        self.samples.len() * std::mem::size_of::<f32>()
    }
}

/// Decode a complete file held in memory.
///
/// `extension` is an optional lower-case container hint (`wav`, `ogg`, `mp3`,
/// `flac`, ...).  Symphonia also probes the bytes when the hint is missing or
/// wrong.  The function decodes the whole file; callers cache the result.
/// Expansion is capped at [`MAX_DECODED_BYTES`].
pub fn decode_bytes(bytes: &[u8], extension: Option<&str>) -> Result<DecodedAudio, String> {
    if bytes.is_empty() {
        return Err("audio file is empty".to_string());
    }
    decode_source(
        Box::new(Cursor::new(bytes.to_vec())),
        extension,
        MAX_DECODED_BYTES,
    )
}

/// Decode a complete file directly from disk.
///
/// No copy of the compressed file is kept in memory.  `max_bytes` caps the
/// decoded PCM (use the cache limit so an oversized file is rejected before it
/// can exhaust memory).
pub fn decode_file(
    path: &Path,
    extension: Option<&str>,
    max_bytes: usize,
) -> Result<DecodedAudio, String> {
    let file = File::open(path).map_err(|err| format!("cannot open the file: {err}"))?;
    decode_source(Box::new(file), extension, max_bytes.max(1))
}

fn decode_source(
    source: Box<dyn MediaSource>,
    extension: Option<&str>,
    max_bytes: usize,
) -> Result<DecodedAudio, String> {
    let stream = MediaSourceStream::new(source, Default::default());
    let mut hint = Hint::new();
    if let Some(extension) = extension.filter(|ext| !ext.is_empty()) {
        hint.with_extension(extension);
    }

    let mut format = symphonia::default::get_probe()
        .probe(
            &hint,
            stream,
            FormatOptions::default(),
            MetadataOptions::default(),
        )
        .map_err(|err| format!("unsupported audio container: {err}"))?;

    let track = format
        .default_track(TrackType::Audio)
        .ok_or_else(|| "audio file has no playable track".to_string())?;
    let track_id = track.id;
    let codec_params = track
        .codec_params
        .as_ref()
        .and_then(|params| params.audio())
        .ok_or_else(|| "audio file has no playable track".to_string())?
        .clone();

    let mut decoder = symphonia::default::get_codecs()
        .make_audio_decoder(&codec_params, &AudioDecoderOptions::default())
        .map_err(|err| format!("unsupported audio codec: {err}"))?;

    let mut samples: Vec<f32> = Vec::new();
    let mut channels = codec_params.channels.map(|c| c.count() as u16).unwrap_or(0);
    let mut sample_rate = codec_params.sample_rate.unwrap_or(0);

    loop {
        let packet = match format.next_packet() {
            Ok(Some(packet)) => packet,
            Ok(None) => break,
            Err(Error::IoError(err)) if err.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(Error::ResetRequired) => return Err("audio stream requires a reset".to_string()),
            Err(err) => return Err(format!("cannot read audio packet: {err}")),
        };
        if packet.track_id != track_id {
            continue;
        }

        let decoded = match decoder.decode(&packet) {
            Ok(decoded) => decoded,
            // A damaged packet is skipped; the rest of the file is still useful
            // for short voice clips and sound effects.
            Err(Error::DecodeError(_)) => continue,
            Err(Error::IoError(err)) if err.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(err) => return Err(format!("cannot decode audio packet: {err}")),
        };

        let spec = decoded.spec();
        if spec.channels().count() == 0 || spec.rate() == 0 {
            continue;
        }
        if channels == 0 {
            channels = spec.channels().count() as u16;
        }
        if sample_rate == 0 {
            sample_rate = spec.rate();
        }

        // Refuse before the allocation grows past the caller's limit.  Checked
        // per packet so a small compressed file cannot expand without bound.
        let packet_samples = decoded.samples_interleaved();
        let new_len = samples.len().saturating_add(packet_samples);
        if new_len.saturating_mul(std::mem::size_of::<f32>()) > max_bytes {
            return Err(format!(
                "decoded audio is larger than the {} MiB limit",
                max_bytes / (1024 * 1024)
            ));
        }

        // Copy the decoded packet directly into the interleaved output buffer.
        let start = samples.len();
        samples.resize(new_len, 0.0);
        decoded.copy_to_slice_interleaved::<f32, _>(&mut samples[start..]);
    }

    let channels = channels.max(1);
    if sample_rate == 0 {
        sample_rate = 44_100;
    }
    if !samples.len().is_multiple_of(usize::from(channels)) {
        samples.truncate(samples.len() - (samples.len() % usize::from(channels)));
    }
    DecodedAudio::from_interleaved(samples, channels, sample_rate)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Minimal 16-bit PCM WAV writer used by the unit tests.
    fn wav_i16(sample_rate: u32, channels: u16, samples: &[i16]) -> Vec<u8> {
        let data_len = (samples.len() * 2) as u32;
        let block_align = channels * 2;
        let byte_rate = sample_rate * u32::from(block_align);
        let mut out = Vec::with_capacity(44 + data_len as usize);
        out.extend_from_slice(b"RIFF");
        out.extend_from_slice(&(36 + data_len).to_le_bytes());
        out.extend_from_slice(b"WAVE");
        out.extend_from_slice(b"fmt ");
        out.extend_from_slice(&16u32.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes()); // PCM
        out.extend_from_slice(&channels.to_le_bytes());
        out.extend_from_slice(&sample_rate.to_le_bytes());
        out.extend_from_slice(&byte_rate.to_le_bytes());
        out.extend_from_slice(&block_align.to_le_bytes());
        out.extend_from_slice(&16u16.to_le_bytes());
        out.extend_from_slice(b"data");
        out.extend_from_slice(&data_len.to_le_bytes());
        for sample in samples {
            out.extend_from_slice(&sample.to_le_bytes());
        }
        out
    }

    #[test]
    fn decodes_a_generated_wav_in_memory() {
        let source = [0i16, 16_384, -16_384, 32_767, -32_768, 0];
        let bytes = wav_i16(8_000, 1, &source);
        let decoded = decode_bytes(&bytes, Some("wav")).expect("decode wav");

        assert_eq!(decoded.channels, 1);
        assert_eq!(decoded.sample_rate, 8_000);
        assert_eq!(decoded.frames, source.len());
        assert!((decoded.samples[1] - 0.5).abs() < 0.001);
        assert!((decoded.samples[2] + 0.5).abs() < 0.001);
        assert!((decoded.samples[3] - 0.99997).abs() < 0.001);
        assert!((decoded.samples[4] + 1.0).abs() < 0.001);
        assert!((decoded.duration() - 6.0 / 8_000.0).abs() < 1e-9);
        assert_eq!(decoded.bytes(), decoded.samples.len() * 4);
    }

    #[test]
    fn decodes_stereo_wav_interleaved() {
        let source = [1_000i16, -1_000, 2_000, -2_000];
        let bytes = wav_i16(44_100, 2, &source);
        let decoded = decode_bytes(&bytes, Some("wav")).expect("decode stereo wav");
        assert_eq!(decoded.channels, 2);
        assert_eq!(decoded.frames, 2);
        assert_eq!(decoded.samples.len(), 4);
    }

    #[test]
    fn decodes_a_long_wav_across_multiple_packets() {
        // Larger than one demuxer packet so the decode loop appends several
        // decoded buffers without dropping or duplicating frames.
        let frames = 8_192usize;
        let source: Vec<i16> = (0..frames).map(|i| (i % 2_000) as i16 - 1_000).collect();
        let bytes = wav_i16(44_100, 1, &source);
        let decoded = decode_bytes(&bytes, Some("wav")).expect("decode long wav");

        assert_eq!(decoded.channels, 1);
        assert_eq!(decoded.sample_rate, 44_100);
        assert_eq!(decoded.frames, frames);
        for (i, sample) in decoded.samples.iter().enumerate().step_by(257) {
            let expected = f32::from(source[i]) / 32_768.0;
            assert!(
                (sample - expected).abs() < 1e-4,
                "frame {i}: {sample} != {expected}"
            );
        }
    }

    #[test]
    fn decodes_long_stereo_wav_with_interleaving_across_packets() {
        let frames = 6_000usize;
        let mut source = Vec::with_capacity(frames * 2);
        for i in 0..frames {
            source.push((i % 1_000) as i16);
            source.push(-((i % 1_000) as i16));
        }
        let bytes = wav_i16(48_000, 2, &source);
        let decoded = decode_bytes(&bytes, Some("wav")).expect("decode long stereo wav");

        assert_eq!(decoded.channels, 2);
        assert_eq!(decoded.sample_rate, 48_000);
        assert_eq!(decoded.frames, frames);
        for i in 0..frames {
            let left = decoded.samples[i * 2];
            let right = decoded.samples[i * 2 + 1];
            let expected = (i % 1_000) as f32 / 32_768.0;
            assert!(
                (left - expected).abs() < 1e-4,
                "left frame {i}: {left} != {expected}"
            );
            assert!(
                (right + expected).abs() < 1e-4,
                "right frame {i}: {right} != -{expected}"
            );
        }
    }

    #[test]
    fn rejects_garbage_without_panicking() {
        assert!(decode_bytes(b"this is not audio", Some("wav")).is_err());
        assert!(decode_bytes(&[], None).is_err());
    }

    #[test]
    fn stops_decoding_when_the_sample_cap_is_reached() {
        let bytes = wav_i16(8_000, 1, &[0, 1, 2, 3]);
        let error = decode_source(Box::new(Cursor::new(bytes)), Some("wav"), 8).unwrap_err();
        assert!(error.contains("limit"), "{error}");
    }

    #[test]
    fn duration_rejects_empty_or_bad_buffers() {
        assert!(DecodedAudio::from_interleaved(Vec::new(), 1, 44_100).is_err());
        assert!(DecodedAudio::from_interleaved(vec![0.0, 0.0], 0, 44_100).is_err());
        assert!(DecodedAudio::from_interleaved(vec![0.0], 2, 44_100).is_err());
    }
}
