#!/usr/bin/env python3
"""Batch-generate Pirate-Japanese voice dubs for PirateSpeak using a local VOICEVOX Engine.

Default voice: VOICEVOX:春歌ナナ (Haruka Nana, Normal style ID 54).
Credit required when distributing generated audio: VOICEVOX:春歌ナナ

When NumPy is available and the local game voice reference WAVs are present, each clip is
calibrated against the original Femme Soule line: voiced duration, punctuation pauses,
leading/trailing silence, median F0, intonation range and active loudness.
"""

from __future__ import annotations

import argparse
import copy
import io
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import wave
from pathlib import Path

try:
    import numpy as np
except ImportError:  # calibration is optional; output falls back to mood presets
    np = None

DEFAULT_SPEAKER_NAME = "春歌ナナ"
DEFAULT_STYLE_NAME = "ノーマル"
DEFAULT_SPEAKER_ID = 54

# Base VOICEVOX parameters per mood. When calibration is active these are only the starting point.
MOOD_PRESETS: dict[str, dict[str, float]] = {
    "normal":  {"speedScale": 0.82, "pitchScale": 0.02, "intonationScale": 1.15, "pauseLengthScale": 1.20, "volumeScale": 1.00},
    "playful": {"speedScale": 0.86, "pitchScale": 0.03, "intonationScale": 1.25, "pauseLengthScale": 1.15, "volumeScale": 1.00},
    "tipsy":   {"speedScale": 0.76, "pitchScale": 0.01, "intonationScale": 1.18, "pauseLengthScale": 1.30, "volumeScale": 1.00},
    "intense": {"speedScale": 0.86, "pitchScale": 0.00, "intonationScale": 1.28, "pauseLengthScale": 1.15, "volumeScale": 1.05},
    "gentle":  {"speedScale": 0.78, "pitchScale": 0.01, "intonationScale": 1.05, "pauseLengthScale": 1.25, "volumeScale": 0.95},
}

DEFAULT_GAIN_DB = 8.2
DEFAULT_REFERENCE_SUBDIR = Path("reference/assets/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice")
DEFAULT_REFERENCE_AUDIO_SUBDIR = Path("reference/assets/PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio")
AUDIO_EXTENSIONS = (".ogg", ".wav", ".mp3", ".flac")

CATEGORY_ORDER = (
    "voice_dialogue",
    "voice_nonverbal",
    "voice_unscripted",
    "sfx_vocal",
    "sfx",
    "bgm",
    "me",
)

CATEGORY_INFO: dict[str, dict[str, str]] = {
    "voice_dialogue": {
        "bus": "voice",
        "mode": "TTS (default)",
        "folder": "replace/Content/Bacchus/Audio/Voice",
        "description": "Spoken dialogue lines dubbed by default.",
    },
    "voice_nonverbal": {
        "bus": "voice",
        "mode": "TTS (opt-in)",
        "folder": "replace/Content/Bacchus/Audio/Voice",
        "description": "Non-verbal laughs, hums ('mmh'), groans, and puke reactions (pass --include-nonverbal).",
    },
    "voice_unscripted": {
        "bus": "voice",
        "mode": "Manual / add text",
        "folder": "replace/Content/Bacchus/Audio/Voice",
        "description": "Voice WAVs without a matching dialogue text entry.",
    },
    "sfx_vocal": {
        "bus": "sfx",
        "mode": "Manual audio",
        "folder": "replace/Content/Bacchus/Audio/SE",
        "description": "Character/vocal SFX (vomit, kiss, cheers/drinking reactions) to swap for voice/gender changes.",
    },
    "sfx": {
        "bus": "sfx",
        "mode": "Manual audio",
        "folder": "replace/Content/Bacchus/Audio/SE",
        "description": "UI, gameplay, ambient, and footstep sound effects.",
    },
    "bgm": {
        "bus": "music",
        "mode": "Manual audio",
        "folder": "replace/Content/Bacchus/Audio/BGM",
        "description": "Background music tracks.",
    },
    "me": {
        "bus": "music",
        "mode": "Manual audio",
        "folder": "replace/Content/Bacchus/Audio/ME",
        "description": "Short music stingers / jingles.",
    },
}

VOCAL_SFX_STEMS = {
    "BATTLE_TRICK_PUKEYKISS_000",
    "BATTLE_TRICK_PUKEYKISS_010",
    "BATTLE_TRICK_PUKEYKISS_020",
    "BATTLE_TRICK_PUKEYKISS_030",
    "CheersReaction",
    "DrinkingReaction",
    "Kiss",
    "KeyPuke",
    "PaperPuke",
    "PlayerVomit",
    "PlayerVomit_Toilet",
    "LEVEL4_OVERKILL_PUKE_SE",
    "T_PLAYER_PUKEYKISS_A_SE",
}

# Audio analysis settings for calibration.
ANALYSIS_SR = 16000
FRAME_MS = 25
HOP_MS = 10
ACTIVE_THRESH_FLOOR = 0.0015
ACTIVE_THRESH_RATIO = 0.05  # -26 dB below the clip's 95th-percentile frame RMS
PAUSE_MIN_SECONDS = 0.12
F0_MIN_HZ = 120.0
F0_MAX_HZ = 550.0
# Empirically, VOICEVOX pitchScale changes log(F0) by about 3.8 per unit on Haruka Nana.
PITCH_LOG_PER_UNIT = 3.8


def clamp(value: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, value))


def http_request(url: str, data: bytes | None = None, content_type: str | None = None, method: str = "GET") -> bytes:
    headers = {}
    if content_type:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read()


def resolve_speaker_id(base_url: str, speaker_name: str, style_name: str, fallback_id: int) -> tuple[int, str]:
    try:
        raw = http_request(f"{base_url}/speakers", method="GET")
        speakers = json.loads(raw.decode("utf-8"))
    except Exception as exc:
        print(f"[warn] Could not query /speakers ({exc}); falling back to speaker ID {fallback_id}.")
        return fallback_id, f"{speaker_name} (ID {fallback_id})"

    for sp in speakers:
        if sp.get("name") == speaker_name:
            styles = sp.get("styles") or []
            for st in styles:
                if st.get("name") == style_name:
                    return int(st["id"]), f"{speaker_name} ({style_name}, ID {st['id']})"
            if styles:
                st = styles[0]
                return int(st["id"]), f"{speaker_name} ({st.get('name', '?')}, ID {st['id']})"

    print(f"[warn] Speaker '{speaker_name}' not found in /speakers; falling back to ID {fallback_id}.")
    return fallback_id, f"ID {fallback_id}"


def build_audio_query(base_url: str, speaker_id: int, text: str) -> dict:
    qs = urllib.parse.urlencode({"text": text, "speaker": speaker_id})
    query_bytes = http_request(f"{base_url}/audio_query?{qs}", data=b"", method="POST")
    return json.loads(query_bytes.decode("utf-8"))


def synthesize_query(base_url: str, speaker_id: int, query: dict) -> bytes:
    synth_qs = urllib.parse.urlencode({"speaker": speaker_id})
    return http_request(
        f"{base_url}/synthesis?{synth_qs}",
        data=json.dumps(query, ensure_ascii=False).encode("utf-8"),
        content_type="application/json",
        method="POST",
    )


def synthesize_wav(base_url: str, speaker_id: int, text: str, mood: str) -> bytes:
    query = build_audio_query(base_url, speaker_id, text)
    preset = MOOD_PRESETS.get(mood, MOOD_PRESETS["normal"])
    for key, value in preset.items():
        query[key] = value
    return synthesize_query(base_url, speaker_id, query)


# ---------------------------------------------------------------------------
# Reference/generated audio metrics (NumPy only; no external decoder needed)
# ---------------------------------------------------------------------------

def _load_wav(source: bytes | str | Path) -> tuple[object, int]:
    if isinstance(source, (bytes, bytearray)):
        fobj = io.BytesIO(source)
        close_fobj = True
    else:
        fobj = open(source, "rb")
        close_fobj = True
    try:
        with wave.open(fobj, "rb") as w:
            sr = w.getframerate()
            channels = w.getnchannels()
            sample_width = w.getsampwidth()
            raw = w.readframes(w.getnframes())
    finally:
        if close_fobj:
            fobj.close()
    if sample_width == 2:
        samples = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    elif sample_width == 1:
        samples = (np.frombuffer(raw, dtype=np.uint8).astype(np.float32) - 128.0) / 128.0
    elif sample_width == 4:
        samples = np.frombuffer(raw, dtype="<i4").astype(np.float32) / 2147483648.0
    else:
        raise ValueError(f"Unsupported WAV sample width: {sample_width}")
    if channels > 1:
        samples = samples.reshape(-1, channels).mean(axis=1)
    if sr != ANALYSIS_SR and len(samples) > 1:
        n2 = max(1, int(round(len(samples) * ANALYSIS_SR / sr)))
        samples = np.interp(np.linspace(0, len(samples) - 1, n2), np.arange(len(samples)), samples).astype(np.float32)
        sr = ANALYSIS_SR
    return samples, sr


def _yin_f0(samples, sr: int, energies, active_mask) -> "np.ndarray":
    frame = int(0.032 * sr)
    hop = int(0.010 * sr)
    tau_min = max(1, int(sr / F0_MAX_HZ))
    tau_max = min(frame - 2, int(sr / F0_MIN_HZ))
    nfft = 1
    while nfft < 2 * frame:
        nfft *= 2
    f0_values = []
    max_frames = min(len(energies), max(0, (len(samples) - frame) // hop + 1))
    for i in range(max_frames):
        if not active_mask[i]:
            continue
        seg = samples[i * hop : i * hop + frame]
        seg = seg - seg.mean()
        spectrum = np.fft.rfft(seg, nfft)
        ac = np.fft.irfft(spectrum * np.conj(spectrum), nfft)[:frame]
        if ac[0] <= 1e-9:
            continue
        diffs = 2.0 * (ac[0] - ac[: tau_max + 2])
        diffs[0] = 0.0
        cumsum = np.cumsum(diffs[1:])
        tau = tau_min
        found = False
        while tau < tau_max:
            denom = cumsum[tau - 1]
            cm = diffs[tau] * tau / denom if denom > 1e-9 else 1.0
            if cm < 0.25:
                found = True
                break
            tau += 1
        if not found:
            vals = np.where(
                cumsum[tau_min - 1 : tau_max - 1] > 1e-9,
                diffs[tau_min:tau_max] * np.arange(tau_min, tau_max) / cumsum[tau_min - 1 : tau_max - 1],
                1.0,
            )
            tau = tau_min + int(np.argmin(vals))
        if tau <= tau_min:
            continue
        if tau >= tau_max:
            tau = tau_max - 1

        def cm_at(t: int) -> float:
            d = cumsum[t - 1]
            return diffs[t] * t / d if d > 1e-9 else 1.0

        a, b, c = cm_at(tau - 1), cm_at(tau), cm_at(tau + 1)
        den = a - 2 * b + c
        shift = 0.5 * (a - c) / den if abs(den) > 1e-9 else 0.0
        shift = clamp(shift, -1.0, 1.0)
        f = sr / (tau + shift)
        if F0_MIN_HZ * 0.8 <= f <= F0_MAX_HZ * 1.2:
            f0_values.append(f)
    return np.array(f0_values, dtype=np.float32)


def analyze_audio(source: bytes | str | Path) -> dict:
    samples, sr = _load_wav(source)
    duration = len(samples) / sr
    frame = int(FRAME_MS / 1000 * sr)
    hop = int(HOP_MS / 1000 * sr)
    n_frames = max(1, (len(samples) - frame) // hop + 1) if len(samples) >= frame else 0
    energies = np.zeros(n_frames, dtype=np.float32)
    for i in range(n_frames):
        seg = samples[i * hop : i * hop + frame]
        energies[i] = float(np.sqrt(np.mean(seg * seg)))
    if n_frames == 0:
        return {
            "duration": duration, "active": 0.0, "lead": 0.0, "trail": 0.0,
            "pause_total": 0.0, "pause_count": 0, "rms_db": -60.0,
            "f0": 0.0, "f0_iqr": 0.0, "active_ratio": 0.0,
        }

    # Relative activity threshold works for both loud original WAVs and quiet raw VOICEVOX output.
    p95 = float(np.percentile(energies, 95))
    threshold = max(ACTIVE_THRESH_FLOOR, p95 * ACTIVE_THRESH_RATIO)
    active = energies > threshold
    active_duration = float(active.sum()) * hop / sr
    idx = np.flatnonzero(active)
    if len(idx):
        first, last = int(idx[0]), int(idx[-1])
        lead = first * hop / sr
        trail = max(0.0, duration - (last * hop + frame) / sr)
        inner = ~active[first : last + 1]
        runs = []
        run = 0
        for flag in inner:
            if flag:
                run += 1
            elif run:
                runs.append(run * hop / sr)
                run = 0
        if run:
            runs.append(run * hop / sr)
        pauses = [r for r in runs if r >= PAUSE_MIN_SECONDS]
    else:
        lead = trail = 0.0
        pauses = []
    active_energies = energies[active]
    rms_db = float(20 * math.log10(float(np.mean(active_energies)) + 1e-9)) if len(active_energies) else -60.0
    f0 = _yin_f0(samples, sr, energies, active)
    if len(f0) > 0:
        f0_med = float(np.median(f0))
        f0_iqr = float(np.percentile(f0, 75) - np.percentile(f0, 25)) if len(f0) > 5 else 0.0
    else:
        f0_med = f0_iqr = 0.0
    return {
        "duration": duration,
        "active": active_duration,
        "lead": lead,
        "trail": trail,
        "pause_total": float(sum(pauses)),
        "pause_count": len(pauses),
        "rms_db": rms_db,
        "f0": f0_med,
        "f0_iqr": f0_iqr,
        "active_ratio": (active_duration / duration if duration > 0 else 0.0),
    }


# ---------------------------------------------------------------------------
# Per-clip calibration
# ---------------------------------------------------------------------------

def _error_cost(metrics: dict, target: dict) -> float:
    return (
        abs(metrics["active"] - target["active"]) / max(target["active"], 0.3)
        + 0.7 * abs(metrics["f0"] - target["f0"]) / max(target["f0"], 150.0)
        + 0.5 * abs(metrics["f0_iqr"] - target["f0_iqr"]) / max(target["f0_iqr"], 40.0)
        + 0.5 * abs(metrics["pause_total"] - target["pause_total"]) / max(target["pause_total"], 0.5)
        + 0.25 * (abs(metrics["lead"] - target["lead"]) + abs(metrics["trail"] - target["trail"])) / 0.5
    )


def _is_converged(metrics: dict, target: dict) -> bool:
    active_ok = abs(metrics["active"] - target["active"]) / max(target["active"], 0.3) < 0.02
    f0_ok = target["f0"] <= 80 or abs(metrics["f0"] - target["f0"]) / max(target["f0"], 150.0) < 0.03
    iqr_ok = target["f0_iqr"] <= 20 or abs(metrics["f0_iqr"] - target["f0_iqr"]) / max(target["f0_iqr"], 40.0) < 0.12
    pause_ok = abs(metrics["pause_total"] - target["pause_total"]) <= max(0.08, target["pause_total"] * 0.15)
    silence_ok = abs(metrics["lead"] - target["lead"]) <= 0.05 and abs(metrics["trail"] - target["trail"]) <= 0.06
    return active_ok and f0_ok and iqr_ok and pause_ok and silence_ok


def calibrate_clip(base_url: str, speaker_id: int, text: str, mood: str, target: dict,
                   passes: int, verbose: bool = False) -> dict:
    """Iteratively tune VOICEVOX parameters so metrics match the original clip."""
    query = build_audio_query(base_url, speaker_id, text)
    preset = MOOD_PRESETS.get(mood, MOOD_PRESETS["normal"])
    for key, value in preset.items():
        query[key] = value

    # pre/postPhonemeLength are scaled by 1/speedScale inside VOICEVOX.
    speed = query["speedScale"]
    query["prePhonemeLength"] = clamp(target["lead"] * speed - 0.08, 0.0, 4.5)
    query["postPhonemeLength"] = clamp(target["trail"] * speed - 0.05, 0.0, 4.5)

    best = None
    first_metrics = None
    executed_passes = 0
    for pass_index in range(1, passes + 1):
        executed_passes = pass_index
        wav_bytes = synthesize_query(base_url, speaker_id, query)
        metrics = analyze_audio(wav_bytes)
        if first_metrics is None:
            # Baseline for the report = the old fixed preset + fixed 8.2 dB gain behavior.
            first_metrics = dict(metrics)
            first_metrics["rms_db"] = first_metrics["rms_db"] + DEFAULT_GAIN_DB
        cost = _error_cost(metrics, target)
        if verbose:
            print(
                f"    pass {pass_index}: dur={metrics['duration']:.2f}/{target['duration']:.2f} "
                f"active={metrics['active']:.2f}/{target['active']:.2f} "
                f"f0={metrics['f0']:.0f}/{target['f0']:.0f} "
                f"iqr={metrics['f0_iqr']:.0f}/{target['f0_iqr']:.0f} "
                f"pause={metrics['pause_total']:.2f}/{target['pause_total']:.2f} "
                f"lead={metrics['lead']:.2f}/{target['lead']:.2f} "
                f"trail={metrics['trail']:.2f}/{target['trail']:.2f} "
                f"cost={cost:.2f} speed={query['speedScale']:.3f} pitch={query['pitchScale']:+.3f} "
                f"inton={query['intonationScale']:.3f} pauseScale={query['pauseLengthScale']:.3f}"
            )
        if best is None or cost < best["cost"]:
            best = {
                "cost": cost,
                "wav": wav_bytes,
                "metrics": metrics,
                "query": copy.deepcopy(query),
                "best_pass": pass_index,
            }
        if pass_index == passes or _is_converged(metrics, target):
            break

        old_speed = query["speedScale"]
        new_speed = old_speed
        if metrics["active"] > 0.05 and target["active"] > 0.2:
            new_speed = clamp(old_speed * (metrics["active"] / target["active"]), 0.5, 2.0)
            query["speedScale"] = new_speed

        if metrics["f0"] > 50 and target["f0"] > 80:
            query["pitchScale"] = clamp(
                query["pitchScale"] + math.log(target["f0"] / metrics["f0"]) / PITCH_LOG_PER_UNIT,
                -0.15, 0.15,
            )

        if metrics["f0_iqr"] > 5 and target["f0_iqr"] > 20:
            query["intonationScale"] = clamp(
                query["intonationScale"] * (target["f0_iqr"] / metrics["f0_iqr"]),
                0.2, 2.5,
            )

        if target["pause_total"] < 0.04:
            if metrics["pause_total"] > 0.12:
                query["pauseLengthScale"] = clamp(query["pauseLengthScale"] * 0.35, 0.15, 2.5)
        elif metrics["pause_total"] > 0.04:
            ratio = target["pause_total"] / metrics["pause_total"]
            query["pauseLengthScale"] = clamp(
                query["pauseLengthScale"] * ratio * (new_speed / old_speed),
                0.15, 2.5,
            )

        lead_offset = max(0.0, metrics["lead"] * old_speed - query["prePhonemeLength"])
        trail_offset = max(0.0, metrics["trail"] * old_speed - query["postPhonemeLength"])
        query["prePhonemeLength"] = clamp(target["lead"] * new_speed - lead_offset, 0.0, 4.5)
        query["postPhonemeLength"] = clamp(target["trail"] * new_speed - trail_offset, 0.0, 4.5)

    best["first_metrics"] = first_metrics
    best["passes_used"] = executed_passes
    return best


# ---------------------------------------------------------------------------
# FFmpeg post-processing
# ---------------------------------------------------------------------------

def save_audio(wav_bytes: bytes, out_path: Path, fmt: str, ogg_quality: int,
               gain_db: float = DEFAULT_GAIN_DB, target_rms_db: float | None = None) -> dict | None:
    """Apply loudness gain/limiter and encode. Returns final WAV metrics when analyzable."""
    out_path.parent.mkdir(parents=True, exist_ok=True)
    ffmpeg = shutil.which("ffmpeg")
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)
        raw_path = tmp / "raw.wav"
        raw_path.write_bytes(wav_bytes)
        src_path = raw_path
        final_metrics = None

        if ffmpeg is not None and abs(gain_db) > 0.05:
            gain = gain_db
            for attempt in range(3):
                proc_path = tmp / f"proc{attempt}.wav"
                af = f"volume={gain:+.2f}dB,alimiter=limit=0.95"
                subprocess.run(
                    ["ffmpeg", "-y", "-v", "error", "-i", str(raw_path), "-af", af,
                     "-c:a", "pcm_s16le", str(proc_path)],
                    check=True,
                )
                src_path = proc_path
                if target_rms_db is not None and np is not None:
                    final_metrics = analyze_audio(proc_path)
                    residual = target_rms_db - final_metrics["rms_db"]
                    if abs(residual) <= 0.25 or attempt == 2:
                        break
                    gain += residual
                else:
                    break

        if fmt == "wav":
            shutil.copyfile(src_path, out_path)
        else:
            subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-i", str(src_path),
                 "-c:a", "libvorbis", "-q:a", str(ogg_quality), str(out_path)],
                check=True,
            )
        if final_metrics is None and np is not None:
            try:
                final_metrics = analyze_audio(src_path)
            except Exception:
                final_metrics = None
        return final_metrics


def find_reference_dir(mod_dir: Path, explicit: str | None) -> Path | None:
    if explicit:
        path = Path(explicit).expanduser()
        return path if path.is_dir() else None
    env_path = os.environ.get("PANDEMONIUM_VOICE_REFERENCE")
    candidates = []
    if env_path:
        candidates.append(Path(env_path).expanduser())
    # mod_dir is <workspace>/mods/PirateSpeak
    workspace_root = mod_dir.parents[1] if len(mod_dir.parents) >= 2 else mod_dir
    candidates.append(workspace_root / DEFAULT_REFERENCE_SUBDIR)
    candidates.append(Path.cwd() / DEFAULT_REFERENCE_SUBDIR)
    for candidate in candidates:
        if candidate.is_dir():
            return candidate
    return None


def find_reference_audio_root(mod_dir: Path, ref_dir: Path | None) -> Path | None:
    if ref_dir is not None:
        if ref_dir.name == "Voice" and ref_dir.parent.name == "Audio":
            return ref_dir.parent
        if ref_dir.name == "Audio" and (ref_dir / "Voice").is_dir():
            return ref_dir
    workspace_root = mod_dir.parents[1] if len(mod_dir.parents) >= 2 else mod_dir
    for candidate in (workspace_root / DEFAULT_REFERENCE_AUDIO_SUBDIR, Path.cwd() / DEFAULT_REFERENCE_AUDIO_SUBDIR):
        if candidate.is_dir():
            return candidate
    return None


def entry_category(item: dict) -> str:
    cat = item.get("category")
    if isinstance(cat, str) and cat:
        return cat
    mood = item.get("mood", "normal")
    text = (item.get("tts_text") or "").strip()
    return "voice_nonverbal" if (mood == "skip" or not text) else "voice_dialogue"


def entry_replace_relpath(item: dict) -> str:
    rel = item.get("replace_relpath")
    if isinstance(rel, str) and rel:
        return rel
    return f"Content/Bacchus/Audio/Voice/{item['voice_key']}"


def entry_output_path(item: dict, mod_dir: Path, out_dir: Path, custom_out_dir: bool, fmt: str) -> Path:
    cat = entry_category(item)
    rel = entry_replace_relpath(item)
    if custom_out_dir and cat in ("voice_dialogue", "voice_nonverbal", "voice_unscripted"):
        return out_dir / f"{Path(rel).name}.{fmt}"
    return mod_dir / "replace" / f"{rel}.{fmt}"


def entry_has_replacement(item: dict, mod_dir: Path, out_dir: Path, custom_out_dir: bool) -> bool:
    base = entry_output_path(item, mod_dir, out_dir, custom_out_dir, "ogg").with_suffix("")
    return any(base.with_suffix(ext).is_file() for ext in AUDIO_EXTENSIONS)


def resolve_reference_wav(item: dict, ref_dir: Path | None, ref_audio_root: Path | None) -> Path | None:
    rel = entry_replace_relpath(item)
    marker = "Content/Bacchus/Audio/"
    if ref_audio_root is not None and rel.startswith(marker):
        candidate = ref_audio_root / f"{rel[len(marker):]}.wav"
        if candidate.is_file():
            return candidate
    if ref_dir is not None:
        stem = item.get("key") or Path(rel).name
        candidate = ref_dir / f"{stem}.wav"
        if candidate.is_file():
            return candidate
    return None


def wav_duration(path: Path) -> float:
    with wave.open(str(path), "rb") as wf:
        return round(wf.getnframes() / wf.getframerate(), 2)


def scaffold_audio_dirs(mod_dir: Path) -> list[Path]:
    base = mod_dir / "replace" / "Content" / "Bacchus" / "Audio"
    targets = [base / "Voice", base / "BGM", base / "ME", base / "SE", base / "SE" / "Footstep"]
    for d in targets:
        d.mkdir(parents=True, exist_ok=True)
    return targets


def print_status(entries: list[dict], mod_dir: Path, out_dir: Path, custom_out_dir: bool) -> None:
    counts: dict[str, int] = {}
    present: dict[str, int] = {}
    for item in entries:
        cat = entry_category(item)
        counts[cat] = counts.get(cat, 0) + 1
        if entry_has_replacement(item, mod_dir, out_dir, custom_out_dir):
            present[cat] = present.get(cat, 0) + 1
    ordered = list(CATEGORY_ORDER) + sorted(c for c in counts if c not in CATEGORY_INFO)
    print(f"Audio catalog status ({len(entries)} total entries):")
    print(f"  {'category':<18} {'count':>5} {'found':>5}  {'bus':<6} {'mode':<18} folder")
    for cat in ordered:
        n = counts.get(cat, 0)
        if n == 0 and cat not in CATEGORY_INFO:
            continue
        info = CATEGORY_INFO.get(cat, {"bus": "?", "mode": "?", "folder": "?"})
        print(f"  {cat:<18} {n:>5} {present.get(cat, 0):>5}  {info['bus']:<6} {info['mode']:<18} {info['folder']}")
    print("\nCategory notes:")
    for cat in ordered:
        if cat in CATEGORY_INFO:
            print(f"  - {cat}: {CATEGORY_INFO[cat]['description']}")


def print_category_entries(entries: list[dict], category: str, mod_dir: Path, out_dir: Path, custom_out_dir: bool) -> int:
    matched = [item for item in entries if entry_category(item) == category]
    if not matched:
        print(f"[warn] No entries found for category '{category}'. Known: {', '.join(CATEGORY_ORDER)}")
        return 1
    print(f"Entries in '{category}' ({len(matched)}):")
    for item in matched:
        mark = "OK " if entry_has_replacement(item, mod_dir, out_dir, custom_out_dir) else "   "
        dur = item.get("target_duration")
        dur_s = f"{dur:.2f}s" if isinstance(dur, (int, float)) else "?"
        text = (item.get("tts_text") or "").strip()
        extra = f" | {text}" if text else ""
        rec = f" [recommended_mood={item['recommended_mood']}]" if item.get("recommended_mood") else ""
        print(f"  {mark}{item['voice_key']} ({dur_s}){rec}{extra}")
    return 0


def sync_reference_catalog(script_path: Path, ref_audio_path: Path) -> int:
    if not ref_audio_path.is_dir():
        print(f"[error] Reference Audio directory not found: {ref_audio_path}", file=sys.stderr)
        return 1
    entries = json.loads(script_path.read_text(encoding="utf-8"))
    by_rel = {entry_replace_relpath(item): item for item in entries}
    by_key = {item["voice_key"]: item for item in entries}
    added = 0
    for wav_path in sorted(ref_audio_path.rglob("*.wav")):
        rel = wav_path.relative_to(ref_audio_path)
        top = rel.parts[0]
        if top not in ("Voice", "SE", "BGM", "ME"):
            continue
        rel_no_ext = rel.with_suffix("").as_posix()
        replace_rel = f"Content/Bacchus/Audio/{rel_no_ext}"
        if replace_rel in by_rel:
            continue
        stem = wav_path.stem
        vkey = stem if top == "Voice" else rel_no_ext
        if vkey in by_key:
            continue
        dur = wav_duration(wav_path)
        if top == "Voice":
            rec = {
                "voice_key": vkey,
                "group": "Voice_Unscripted",
                "key": stem,
                "sound_target": f"/Game/Bacchus/Audio/Voice/{stem}",
                "replace_relpath": replace_rel,
                "target_duration": dur,
                "category": "voice_unscripted",
                "bus": "voice",
                "default_enabled": False,
                "tts_supported": False,
                "mood": "skip",
                "tts_text": "",
                "skip_reason": "unscripted_voice",
                "notes": "Voice WAV with no matching dialogue text entry; add tts_text or replace manually.",
            }
        elif top == "SE":
            sub_no_ext = rel.relative_to("SE").with_suffix("").as_posix()
            is_vocal = stem in VOCAL_SFX_STEMS
            is_footstep = len(rel.parts) > 2 and rel.parts[1] == "Footstep"
            rec = {
                "voice_key": vkey,
                "group": "SE_Vocal" if is_vocal else ("SE_Footstep" if is_footstep else "SE"),
                "key": stem,
                "sound_target": f"/Game/Bacchus/Audio/SE/{sub_no_ext}",
                "replace_relpath": replace_rel,
                "target_duration": dur,
                "category": "sfx_vocal" if is_vocal else "sfx",
                "bus": "sfx",
                "default_enabled": False,
                "tts_supported": False,
                "mood": "skip",
                "tts_text": "",
                "skip_reason": "manual_audio_vocal_sfx" if is_vocal else "manual_audio_sfx",
            }
            if is_vocal:
                rec["notes"] = "Character/vocal SFX; replace manually when swapping character voice/gender."
        elif top == "BGM":
            rec = {
                "voice_key": vkey,
                "group": "BGM",
                "key": stem,
                "sound_target": f"/Game/Bacchus/Audio/BGM/{stem}",
                "replace_relpath": replace_rel,
                "target_duration": dur,
                "category": "bgm",
                "bus": "music",
                "default_enabled": False,
                "tts_supported": False,
                "mood": "skip",
                "tts_text": "",
                "skip_reason": "manual_audio_bgm",
            }
        else:
            rec = {
                "voice_key": vkey,
                "group": "ME",
                "key": stem,
                "sound_target": f"/Game/Bacchus/Audio/ME/{stem}",
                "replace_relpath": replace_rel,
                "target_duration": dur,
                "category": "me",
                "bus": "music",
                "default_enabled": False,
                "tts_supported": False,
                "mood": "skip",
                "tts_text": "",
                "skip_reason": "manual_audio_me",
            }
        entries.append(rec)
        by_rel[replace_rel] = rec
        by_key[vkey] = rec
        added += 1
    if added > 0:
        script_path.write_text(json.dumps(entries, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(f"Synced reference Audio tree: {added} new entr{'y' if added == 1 else 'ies'} added (total: {len(entries)}).")
    return 0


def format_skipped_summary(skipped_by_cat: dict[str, int]) -> str:
    if not skipped_by_cat:
        return "none"
    parts = []
    ordered = list(CATEGORY_ORDER) + sorted(c for c in skipped_by_cat if c not in CATEGORY_INFO)
    for cat in ordered:
        n = skipped_by_cat.get(cat, 0)
        if n <= 0:
            continue
        if cat == "voice_nonverbal":
            parts.append(f"{cat}: {n} (pass --include-nonverbal to dub)")
        else:
            parts.append(f"{cat}: {n}")
    return ", ".join(parts)


def main() -> int:
    script_dir = Path(__file__).resolve().parent
    mod_dir = script_dir.parent
    default_out_dir = mod_dir / "replace" / "Content" / "Bacchus" / "Audio" / "Voice"

    parser = argparse.ArgumentParser(description="Generate Pirate-Japanese VOICEVOX dubs and manage the full game audio catalog for PirateSpeak.")
    parser.add_argument("--script", type=Path, default=script_dir / "pirate_ja_voices.json", help="Path to pirate_ja_voices.json")
    parser.add_argument("--out-dir", type=Path, default=None, help="Override output folder for Voice files (default: replace/Content/Bacchus/Audio/Voice)")
    parser.add_argument("--reference-dir", default=None, help="Folder containing the original <KEY>.wav voice files (enables per-clip calibration)")
    parser.add_argument("--no-calibrate", action="store_true", help="Use only the fixed mood presets; do not calibrate per clip against reference WAVs")
    parser.add_argument("--calibration-passes", type=int, default=4, help="Maximum synthesis passes per clip (default: 4; stops early when matched)")
    parser.add_argument("--verbose-calibration", action="store_true", help="Print per-pass metrics while calibrating each clip")
    parser.add_argument("--url", default="http://127.0.0.1:50021", help="Local VOICEVOX Engine base URL")
    parser.add_argument("--speaker-name", default=DEFAULT_SPEAKER_NAME, help="VOICEVOX character name")
    parser.add_argument("--style-name", default=DEFAULT_STYLE_NAME, help="VOICEVOX style name")
    parser.add_argument("--speaker-id", type=int, default=None, help="Explicit VOICEVOX speaker ID (skips name lookup)")
    parser.add_argument("--format", choices=("ogg", "wav"), default="ogg", help="Output audio format (default: ogg)")
    parser.add_argument("--ogg-quality", type=int, default=5, help="Vorbis quality 0..10 for ogg (default: 5)")
    parser.add_argument("--include-nonverbal", action="store_true", help="Also generate voice_nonverbal clips ('mmh', laughs, groans, puke reactions)")
    parser.add_argument("--categories", default="", help="Comma-separated categories to generate (default: voice_dialogue, or +voice_nonverbal with --include-nonverbal)")
    parser.add_argument("--status", "--list-categories", dest="status", action="store_true", help="Show counts and replacement coverage for all audio categories")
    parser.add_argument("--list-category", default="", help="List all entries in one category (e.g. voice_nonverbal, sfx_vocal, bgm, me)")
    parser.add_argument("--scaffold-audio-dirs", action="store_true", help="Create empty replace/Content/Bacchus/Audio/{Voice,BGM,ME,SE,SE/Footstep} folders")
    parser.add_argument("--sync-reference", type=Path, default=None, help="Scan a Content/Bacchus/Audio reference folder and append any new WAVs to --script")
    parser.add_argument("--overwrite", action="store_true", help="Re-generate files that already exist")
    parser.add_argument("--limit", type=int, default=0, help="Stop after generating N clips (0 = all)")
    parser.add_argument("--only", default="", help="Comma-separated list of voice_keys to generate")
    parser.add_argument("--dry-run", action="store_true", help="Print what would be generated without calling VOICEVOX")
    args = parser.parse_args()

    custom_out_dir = args.out_dir is not None
    out_dir = args.out_dir if custom_out_dir else default_out_dir

    if args.scaffold_audio_dirs:
        created = scaffold_audio_dirs(mod_dir)
        print("Scaffolded audio folders:")
        for d in created:
            print(f"  {d}")
        if not args.status and not args.list_category and args.sync_reference is None and not args.dry_run:
            return 0

    if args.sync_reference is not None:
        return sync_reference_catalog(args.script, args.sync_reference.expanduser())

    entries = json.loads(args.script.read_text(encoding="utf-8"))

    if args.status:
        print_status(entries, mod_dir, out_dir, custom_out_dir)
        if not args.list_category:
            return 0

    if args.list_category:
        return print_category_entries(entries, args.list_category.strip(), mod_dir, out_dir, custom_out_dir)

    if args.format == "ogg" and not args.dry_run and shutil.which("ffmpeg") is None:
        print("[error] ffmpeg is required for --format ogg (or pass --format wav).", file=sys.stderr)
        return 1

    if args.categories.strip():
        allowed_categories = {c.strip() for c in args.categories.split(",") if c.strip()}
    else:
        allowed_categories = {"voice_dialogue"}
        if args.include_nonverbal:
            allowed_categories.add("voice_nonverbal")
    only_set = {k.strip() for k in args.only.split(",") if k.strip()} if args.only else None

    queue = []
    skipped_by_cat: dict[str, int] = {}
    for item in entries:
        vkey = item["voice_key"]
        cat = entry_category(item)
        text = (item.get("tts_text") or "").strip()
        if only_set is not None and vkey not in only_set:
            continue
        if cat not in allowed_categories or not text:
            skipped_by_cat[cat] = skipped_by_cat.get(cat, 0) + 1
            continue
        queue.append(item)

    skipped_total = sum(skipped_by_cat.values())
    if args.limit > 0:
        queue = queue[: args.limit]

    ref_dir = None
    if not args.no_calibrate:
        if np is None:
            print("[warn] NumPy is not installed; per-clip calibration disabled (pip install numpy).")
        else:
            ref_dir = find_reference_dir(mod_dir, args.reference_dir)
            if ref_dir is None:
                print("[warn] Original voice WAVs not found; per-clip calibration disabled. Use --reference-dir PATH to enable it.")
    ref_audio_root = find_reference_audio_root(mod_dir, ref_dir)

    calibrate = (ref_dir is not None or ref_audio_root is not None) and np is not None and not args.no_calibrate

    if args.dry_run:
        ref_hits = sum(1 for item in queue if calibrate and resolve_reference_wav(item, ref_dir, ref_audio_root) is not None)
        mode = f"per-clip calibration ({ref_hits}/{len(queue)} have reference WAVs)" if calibrate else "mood presets only"
        print(f"[dry-run] Would generate {len(queue)} {args.format} file(s) using {mode}.")
        print(f"          Categories queued: {', '.join(sorted(allowed_categories))}")
        print(f"          Skipped {skipped_total}: {format_skipped_summary(skipped_by_cat)}")
        if calibrate:
            print(f"          Reference folder: {ref_dir or ref_audio_root}")
        for item in queue[:10]:
            cat = entry_category(item)
            mood = item.get("mood", "normal")
            if mood == "skip":
                mood = item.get("recommended_mood") or "normal"
            out_path = entry_output_path(item, mod_dir, out_dir, custom_out_dir, args.format)
            print(f"  {out_path.name} [{cat}/{mood}]: {item['tts_text']}")
        return 0

    base_url = args.url.rstrip("/")
    if args.speaker_id is not None:
        speaker_id, label = args.speaker_id, f"ID {args.speaker_id}"
    else:
        speaker_id, label = resolve_speaker_id(base_url, args.speaker_name, args.style_name, DEFAULT_SPEAKER_ID)

    print(f"VOICEVOX Engine: {base_url} | Speaker: {label} | Clips: {len(queue)} | Skipped {skipped_total}: {format_skipped_summary(skipped_by_cat)}")
    if calibrate:
        print(f"Calibrating per clip against reference WAVs: {ref_dir or ref_audio_root} (max {args.calibration_passes} passes)")

    generated = 0
    existing = 0
    failed = 0
    calibrated = 0
    before_errors: list[dict] = []
    after_errors: list[dict] = []
    for idx, item in enumerate(queue, 1):
        vkey = item["voice_key"]
        mood = item.get("mood", "normal")
        if mood == "skip":
            mood = item.get("recommended_mood") or "normal"
        out_path = entry_output_path(item, mod_dir, out_dir, custom_out_dir, args.format)
        if out_path.exists() and not args.overwrite:
            existing += 1
            continue
        try:
            target = None
            best = None
            if calibrate:
                ref_wav = resolve_reference_wav(item, ref_dir, ref_audio_root)
                if ref_wav is not None:
                    target = analyze_audio(ref_wav)
                    best = calibrate_clip(
                        base_url, speaker_id, item["tts_text"], mood, target,
                        args.calibration_passes, verbose=args.verbose_calibration,
                    )
                    wav_bytes = best["wav"]
                    source_metrics = best["metrics"]
                    passes_used = best["passes_used"]
                    gain_db = clamp(target["rms_db"] - source_metrics["rms_db"], -10.0, 18.0)

            if target is None:
                wav_bytes = synthesize_wav(base_url, speaker_id, item["tts_text"], mood)
                source_metrics = analyze_audio(wav_bytes) if np is not None else None
                passes_used = 1
                gain_db = DEFAULT_GAIN_DB

            final_metrics = save_audio(
                wav_bytes, out_path, args.format, args.ogg_quality, gain_db,
                target_rms_db=(target["rms_db"] if target is not None else None),
            )
            generated += 1
            if target is not None:
                calibrated += 1
                if best is not None and best.get("first_metrics") is not None:
                    before_errors.append({"target": target, "metrics": best["first_metrics"]})
                if final_metrics is not None:
                    after_errors.append({"target": target, "metrics": final_metrics})
            suffix = f" [calibrated, passes={passes_used}]" if target is not None else ""
            print(f"[{idx}/{len(queue)}] {out_path.name}{suffix}")
        except Exception as exc:  # keep long batches going; report the line that failed
            failed += 1
            print(f"[error] {vkey}: {exc}", file=sys.stderr)

    if generated > 0 or existing > 0:
        marker = mod_dir / "replace" / ".voices_ready"
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text("ok\n", encoding="utf-8")

    if calibrated:
        def summarize(pairs: list[dict]) -> tuple[float, ...]:
            def mae(key: str) -> float:
                return sum(abs(p["metrics"][key] - p["target"][key]) for p in pairs) / len(pairs)
            return (mae("active"), mae("f0"), mae("f0_iqr"), mae("pause_total"), mae("rms_db"))
        labels = ("voiced dur (s)", "median F0 (Hz)", "F0 IQR (Hz)", "pauses (s)", "RMS (dB)")
        if before_errors:
            b = summarize(before_errors)
            print("Before calibration MAE: " + " | ".join(f"{l}: {v:.2f}" for l, v in zip(labels, b)))
        if after_errors:
            a = summarize(after_errors)
            n = len(after_errors)
            print(f"After calibration MAE ({n} clips): " + " | ".join(f"{l}: {v:.2f}" for l, v in zip(labels, a)))

    print(f"Done! Generated: {generated}, Already existed: {existing}, Failed: {failed}, Skipped: {skipped_total} ({format_skipped_summary(skipped_by_cat)})")
    print("Reminder: include credit 'VOICEVOX:春歌ナナ' when distributing generated voice files.")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
