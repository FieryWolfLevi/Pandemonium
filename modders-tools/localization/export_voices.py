#!/usr/bin/env python3
"""Catalog exported voice WAVs and check custom dubs without copying game audio into the repo.

  export_voices.py catalog ASSET_EXPORT_ROOT_OR_VOICE WORKSPACE [--out DIR] [--copy-reference]
  export_voices.py check WORKSPACE CUSTOM_DUB_DIRECTORY

Catalog creation writes to WORKSPACE/voices by default; --out chooses another
directory, such as a sibling of the asset tree. --copy-reference puts private
listening copies under reference_audio, separate from custom dubs.
Check accepts a partial flat folder of WAV, OGG, MP3 or FLAC replacements and
prints JSON. Only WAV duration is inspected; other formats are not decoded.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import wave
from collections import defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
PROJECT_VOICE = 'PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Audio/Voice'
EXTENSIONS = {'.wav', '.ogg', '.mp3', '.flac'}
MAX_FILES = 100_000
MAX_FILE_BYTES = 512 * 1024 * 1024
MAX_JSON_BYTES = 64 * 1024 * 1024

class VoiceError(ValueError):
    pass

def outside_repo(path: Path) -> Path:
    resolved = path.resolve(strict=True)
    if resolved == REPO or resolved.is_relative_to(REPO):
        raise VoiceError('path must be outside the repository')
    return resolved

def directory(path: Path) -> Path:
    # Reject symlinks in existing path components, rather than following them.
    absolute = Path(os.path.abspath(path))
    for component in (absolute, *absolute.parents):
        if component.is_symlink(): raise VoiceError(f'symlink not allowed: {component}')
    if not absolute.is_dir(): raise VoiceError(f'not a directory: {absolute}')
    return outside_repo(absolute)

def files(root: Path):
    result = []
    for current, dirs, names in os.walk(root, followlinks=False):
        for name in dirs + names:
            if (Path(current) / name).is_symlink():
                raise VoiceError(f'symlink not allowed: {(Path(current) / name).relative_to(root)}')
        for name in names:
            path = Path(current) / name
            if not path.is_file(): raise VoiceError(f'not a regular file: {path.relative_to(root)}')
            if path.stat().st_size > MAX_FILE_BYTES: raise VoiceError(f'file too large: {path.relative_to(root)}')
            result.append(path)
            if len(result) > MAX_FILES: raise VoiceError('too many files')
    return sorted(result, key=lambda p: p.relative_to(root).as_posix())

def load_json(path: Path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_JSON_BYTES:
        raise VoiceError(f'missing, symlinked, or oversized JSON: {path.name}')
    try:
        return json.loads(path.read_text(encoding='utf-8'))
    except (ValueError, UnicodeError) as exc:
        raise VoiceError(f'invalid JSON: {path.name}') from exc

def wav_info(path: Path):
    try:
        with wave.open(str(path), 'rb') as wav:
            rate, frames = wav.getframerate(), wav.getnframes()
            if rate <= 0 or wav.getnchannels() <= 0 or wav.getsampwidth() <= 0 or wav.getcomptype() != 'NONE':
                raise VoiceError(f'unsupported WAV: {path.name}')
            # Decode every PCM frame so a truncated data chunk does not pass as valid.
            read = 0
            while chunk := wav.readframes(65536): read += len(chunk)
            if read != frames * wav.getnchannels() * wav.getsampwidth():
                raise VoiceError(f'truncated WAV: {path.name}')
            return {'duration_seconds': round(frames / rate, 6), 'frames': frames,
                    'sample_rate': rate, 'channels': wav.getnchannels(), 'sample_width_bytes': wav.getsampwidth()}
    except (wave.Error, EOFError, ZeroDivisionError) as exc:
        raise VoiceError(f'invalid WAV: {path.name}') from exc

def voice_dir(root: Path):
    direct = root / PROJECT_VOICE
    return directory(direct) if direct.is_dir() else root

def create_catalog(root: Path, workspace: Path, copy_reference=False, out: Path | None = None):
    root, workspace = directory(root), directory(workspace)
    voice = voice_dir(root)
    output = Path(os.path.abspath(out)) if out is not None else workspace / 'voices'
    if output.exists() or output.is_symlink(): raise VoiceError(f'{output} already exists')
    if output == voice or output.is_relative_to(voice) or voice.is_relative_to(output):
        raise VoiceError('voice output and voice tree must be separate')
    refs = load_json(workspace / 'references.json')
    if not isinstance(refs, dict) or refs.get('format') != 1 or not isinstance(refs.get('entries'), list):
        raise VoiceError('unsupported references.json')
    lookup = defaultdict(list)
    for entry in refs['entries']:
        if not isinstance(entry, dict) or not all(isinstance(entry.get(k), str) and entry[k] for k in ('group', 'key', 'source')):
            raise VoiceError('invalid reference entry')
        lookup[entry['key']].append({'group': entry['group'], 'key': entry['key']})
    source_files = files(voice)
    if not source_files: raise VoiceError('no voice files found')
    catalog = {}; seen = set(); unresolved = []; ambiguous = []
    for path in source_files:
        rel = path.relative_to(voice).as_posix(); stem = path.stem
        if path.suffix.lower() != '.wav': raise VoiceError(f'unsupported source file: {rel}')
        if not re.fullmatch(r'[A-Za-z0-9_-]+', stem) or stem.casefold() in seen:
            raise VoiceError(f'duplicate or invalid voice stem: {stem}')
        seen.add(stem.casefold())
        matches = lookup.get(stem, [])
        if not matches: unresolved.append(stem)
        elif len(matches) > 1: ambiguous.append({'stem': stem, 'matches': matches})
        sub = matches[0] if len(matches) == 1 else None
        relative = f'{PROJECT_VOICE}/{rel}'
        catalog[stem] = {'relative_path': relative, 'source_format': 'wav', 'source_sha256': digest(path).hex(), **wav_info(path),
                         'sound_target': '/Game/Bacchus/Audio/Voice/' + rel[:-len(path.suffix)],
                         'replacement_filename': stem + '.wav', 'subtitle': sub}
    document = {'format': 1, 'voices': catalog,
                'counts': {'voices': len(catalog), 'matched': len(catalog) - len(unresolved) - len(ambiguous),
                           'unresolved': len(unresolved), 'ambiguous': len(ambiguous)},
                'diagnostics': {'unresolved': unresolved, 'ambiguous': ambiguous}}
    output.parent.mkdir(parents=True, exist_ok=True)
    output.mkdir()
    try:
        if copy_reference:
            reference = output / 'reference_audio'; reference.mkdir()
            for source in source_files:
                dest = reference / (source.stem + '.wav')
                with source.open('rb') as src, dest.open('xb') as dst: shutil.copyfileobj(src, dst)
                if digest(source) != digest(dest): raise VoiceError(f'copy verification failed: {source.name}')
        (output / 'catalog.json').write_text(json.dumps(document, ensure_ascii=False, sort_keys=True, indent=2) + '\n', encoding='utf-8', newline='\n')
    except BaseException:
        shutil.rmtree(output)
        raise
    return document['counts']

def digest(path):
    hasher = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            hasher.update(chunk)
    return hasher.digest()

def check_dubs(workspace: Path, dubs: Path):
    workspace, dubs = directory(workspace), directory(dubs)
    voices_dir = directory(workspace / 'voices')
    if dubs == voices_dir or dubs.is_relative_to(voices_dir) or voices_dir.is_relative_to(dubs):
        raise VoiceError('custom dubs must be separate from the catalog and reference audio')
    doc = load_json(voices_dir / 'catalog.json')
    if not isinstance(doc, dict) or doc.get('format') != 1 or not isinstance(doc.get('voices'), dict):
        raise VoiceError('unsupported voice catalog')
    catalog = doc['voices']; by_case = {}
    for stem, value in catalog.items():
        if not isinstance(stem, str) or not re.fullmatch(r'[A-Za-z0-9_-]+', stem) or stem.casefold() in by_case or not isinstance(value, dict):
            raise VoiceError('invalid voice catalog entries')
        duration = value.get('duration_seconds')
        if not isinstance(duration, (int, float)) or isinstance(duration, bool) or not 0 <= duration <= 86400:
            raise VoiceError('invalid catalog duration')
        by_case[stem.casefold()] = stem
    supplied = defaultdict(list); unsupported = []; unknown = []; invalid = []; case_mismatches = []; durations = []
    for path in files(dubs):
        rel = path.relative_to(dubs).as_posix()
        if path.parent != dubs or path.suffix.lower() not in EXTENSIONS:
            unsupported.append(rel); continue
        stem = by_case.get(path.stem.casefold())
        if stem is None: unknown.append(rel); continue
        supplied[stem].append(rel)
        if stem != path.stem: case_mismatches.append({'file': rel, 'expected_stem': stem})
        if path.suffix.lower() == '.wav':
            try: info = wav_info(path)
            except VoiceError as exc:
                invalid.append({'file': rel, 'reason': str(exc)}); continue
            expected, actual = catalog[stem]['duration_seconds'], info['duration_seconds']
            delta = round(actual - expected, 6)
            if abs(delta) > max(expected * 0.2, 0.1):
                durations.append({'file': rel, 'reference_seconds': expected, 'custom_seconds': actual, 'difference_seconds': delta})
    duplicates = [{'stem': stem, 'files': paths} for stem, paths in sorted(supplied.items()) if len(paths) > 1]
    return {'format': 1, 'counts': {'catalog': len(catalog), 'matched_stems': len(supplied), 'missing': len(catalog) - len(supplied)},
            'missing': sorted(set(catalog) - set(supplied)), 'unknown': unknown, 'duplicates': duplicates,
            'unsupported': unsupported, 'invalid': invalid, 'case_mismatches': case_mismatches,
            'duration_differences': durations,
            'duration_unchecked': sorted(path for paths in supplied.values() for path in paths if Path(path).suffix.lower() != '.wav'),
            'duration_rule': 'report WAV differences exceeding both 20% of reference and 0.1 seconds'}

def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    cat = sub.add_parser('catalog', help='create a new private voice catalog')
    cat.add_argument('input', type=Path); cat.add_argument('workspace', type=Path)
    cat.add_argument('--out', type=Path, help='catalog output directory (default: WORKSPACE/voices)')
    cat.add_argument('--copy-reference', action='store_true', help='copy private listening WAVs into reference_audio')
    check = sub.add_parser('check', help='check a partial custom dub folder')
    check.add_argument('workspace', type=Path); check.add_argument('dubs', type=Path)
    args = parser.parse_args(argv)
    try:
        result = create_catalog(args.input, args.workspace, args.copy_reference, args.out) if args.command == 'catalog' else check_dubs(args.workspace, args.dubs)
    except (OSError, VoiceError) as exc:
        print(f'voice export failed: {exc}', file=sys.stderr); return 1
    print(json.dumps(result, ensure_ascii=False, sort_keys=True, indent=2))
    if args.command == 'check' and any(result[name] for name in ('unknown', 'duplicates', 'unsupported', 'invalid')):
        return 2
    return 0

if __name__ == '__main__': raise SystemExit(main())
