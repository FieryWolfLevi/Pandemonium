#!/usr/bin/env python3
"""Export literal localization cells from retoc legacy assets, without game files in the repo.

Usage: python tools/export_locales.py ASSET_EXPORT_ROOT_OR_TEXT -o NEW_DIRECTORY
The output directory must not exist and must be outside this repository. No existing
files are modified. A missing cell is omitted; a serialized empty string stays "".
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import struct
import sys
from collections import defaultdict
from pathlib import Path

TAG = b'\xc1\x83\x2a\x9e'
PREFIX = 'DA_LocalizeTextData_'
REPO = Path(__file__).resolve().parents[1]
MAX_FILE = 64 * 1024 * 1024
MAX_STRING = 1024 * 1024
MAX_COUNT = 100_000

class FormatError(ValueError):
    pass

class Reader:
    def __init__(self, data: bytes):
        self.data, self.pos = data, 0
    def take(self, n: int) -> bytes:
        if n < 0 or n > len(self.data) - self.pos:
            raise FormatError('truncated or invalid length')
        p = self.pos
        self.pos += n
        return self.data[p:self.pos]
    def seek(self, pos: int):
        if not 0 <= pos <= len(self.data):
            raise FormatError('invalid offset')
        self.pos = pos
    def i32(self) -> int:
        return struct.unpack('<i', self.take(4))[0]
    def u32(self) -> int:
        return struct.unpack('<I', self.take(4))[0]
    def i64(self) -> int:
        return struct.unpack('<q', self.take(8))[0]
    def count(self, limit=MAX_COUNT):
        n = self.i32()
        if n < 0 or n > limit:
            raise FormatError('invalid count')
        return n
    def string(self):
        n = self.i32()
        if n == 0:
            return ''
        size = n if n > 0 else -2 * n
        if size > MAX_STRING:
            raise FormatError('string too large')
        raw = self.take(size)
        width = 1 if n > 0 else 2
        if len(raw) < width or raw[-width:] != bytes(width):
            raise FormatError('unterminated string')
        try:
            result = raw[:-width].decode('utf-8' if n > 0 else 'utf-16le')
        except UnicodeError as exc:
            raise FormatError('invalid string encoding') from exc
        if '\x00' in result:
            raise FormatError('embedded NUL in string')
        return result

def read_file(path: Path) -> bytes:
    if not path.is_file() or path.is_symlink() or path.stat().st_size > MAX_FILE:
        raise FormatError(f'missing, symlinked, or oversized file: {path.name}')
    data = path.read_bytes()
    if len(data) > MAX_FILE:
        raise FormatError(f'oversized file: {path.name}')
    return data

def payload(asset: Path, exp: Path) -> bytes:
    """Read the one LocalizeTextData export via its legacy package tables."""
    header, data = read_file(asset), read_file(exp)
    r = Reader(header)
    if r.take(4) != TAG or r.i32() != -9:
        raise FormatError('unsupported package header')
    r.take(16); r.take(20)
    total = r.i32()
    versions = r.count(1024); r.take(versions * 20)
    r.string(); r.u32()
    nc, no = r.count(), r.i32()
    r.take(16)
    ec, eo = r.count(), r.i32()
    ic, io = r.count(), r.i32()
    offsets = [r.i32() for _ in range(12)]
    if total != len(header) or not (0 <= no < io < eo < total) or ec != 1:
        raise FormatError('invalid package table layout')
    dep = min((v for v in offsets if eo < v <= total), default=0)
    stride = dep - eo
    if not 60 <= stride <= 160:
        raise FormatError('invalid export table')
    names = []
    r.seek(no)
    for _ in range(nc):
        names.append(r.string()); r.take(4)
    if r.pos > io:
        raise FormatError('overlapping name table')
    def name(index, number):
        if not 0 <= index < len(names) or number < 0:
            raise FormatError('invalid name index')
        return names[index] if number == 0 else f'{names[index]}_{number - 1}'
    r.seek(io); imports = []
    for _ in range(ic):
        r.take(16); r.i32(); index, number = r.i32(), r.i32(); r.i32()
        imports.append(name(index, number))
    if r.pos > eo:
        raise FormatError('overlapping import table')
    r.seek(eo)
    cls, sup, template, outer = (r.i32() for _ in range(4))
    ni, number = r.i32(), r.i32(); r.u32(); size, offset = r.i64(), r.i64()
    if cls >= 0 or -cls > len(imports) or imports[-cls - 1] != 'LocalizeTextData' or outer != 0:
        raise FormatError('unexpected export class')
    if name(ni, number) != asset.stem or offset != total or size < 0 or size != len(data) - 4 or data[-4:] != TAG:
        raise FormatError('invalid export extent or package footer')
    return data[:size]

def parse_group(asset: Path, exp: Path):
    r = Reader(payload(asset, exp))
    if r.take(2) != b'\x01\x05':
        raise FormatError('unsupported localization layout')
    languages = [r.string() for _ in range(r.count(256))]
    codes = [s.lower() for s in languages]
    if not codes or any(not re.fullmatch(r'[a-z0-9]+(?:-[a-z0-9]+)*', c) for c in codes) or len(set(codes)) != len(codes):
        raise FormatError('invalid or ambiguous language codes')
    rows = []
    seen = set()
    for _ in range(r.count()):
        if r.take(2) != b'\x00\x05':
            raise FormatError('unsupported row layout')
        key = r.string()
        if not key or key in seen:
            raise FormatError(f'missing or duplicate key: {key!r}')
        seen.add(key)
        count = r.count(256)
        if count > len(codes):
            raise FormatError('more cells than languages')
        rows.append((key, [r.string() for _ in range(count)]))
    if r.take(4) != bytes(4) or r.pos != len(r.data):
        raise FormatError('unexpected localization trailer')
    return languages, codes, rows

def text_directory(root: Path) -> Path:
    if any(root.glob(PREFIX + '*.uasset')) or any(root.glob(PREFIX + '*.uexp')):
        return root
    return root / 'PUKEY_GODDESS_SHOT_TRICK' / 'Content' / 'Bacchus' / 'Text'

def export(root: Path, out: Path):
    root = root.resolve(strict=True)
    text = text_directory(root)
    if not text.is_dir():
        raise FormatError('Text directory not found')
    out = out.resolve()
    if out == REPO or out.is_relative_to(REPO) or out == root or out.is_relative_to(root):
        raise FormatError('output must be outside the repository and input tree')
    assets = {p.stem: p for p in text.glob(PREFIX + '*.uasset')}
    exps = {p.stem: p for p in text.glob(PREFIX + '*.uexp')}
    if len(assets) > 1024 or len(exps) > 1024:
        raise FormatError('too many localization assets')
    if not assets or assets.keys() != exps.keys():
        raise FormatError('missing or unmatched localization asset pair')
    locales = defaultdict(dict); groups = {}; refs = []; occurrences = defaultdict(list); missing = []
    seen_groups = set()
    for stem in sorted(assets):
        group = stem[len(PREFIX):]
        if not group or group.casefold() in seen_groups:
            raise FormatError('missing or ambiguous group')
        seen_groups.add(group.casefold())
        try:
            original, codes, rows = parse_group(assets[stem], exps[stem])
        except FormatError as exc:
            raise FormatError(f'{stem}: {exc}') from exc
        groups[group] = {'source': assets[stem].name, 'language_order': original, 'rows': len(rows)}
        for code in codes:
            locales[code][group] = {}
        for key, cells in rows:
            refs.append({'group': group, 'key': key, 'source': assets[stem].name})
            occurrences[key].append(group)
            for i, code in enumerate(codes):
                if i < len(cells): locales[code][group][key] = cells[i]
                else: missing.append({'group': group, 'key': key, 'language': code})
    for group in groups:
        for code in sorted(locales):
            if group not in locales[code]:
                missing.append({'group': group, 'language': code, 'reason': 'language absent from group'})
    ambiguous = [{'key': key, 'groups': sorted(set(gs))} for key, gs in sorted(occurrences.items()) if len(set(gs)) > 1]
    references = {'format': 1, 'languages': sorted(locales), 'groups': groups, 'entries': refs,
                  'counts': {'groups': len(groups), 'keys': len(refs), 'cells': sum(len(rows) for loc in locales.values() for rows in loc.values()),
                             'empty_cells': sum(v == '' for loc in locales.values() for rows in loc.values() for v in rows.values())},
                  'diagnostics': {'missing': missing, 'ambiguous_keys': ambiguous, 'duplicate_keys': []}}
    out.mkdir(parents=False, exist_ok=False)
    try:
        (out / 'locales').mkdir()
        def write(path, obj):
            path.write_text(json.dumps(obj, ensure_ascii=False, sort_keys=True, indent=2) + '\n', encoding='utf-8', newline='\n')
        for code, obj in sorted(locales.items()): write(out / 'locales' / (code + '.json'), obj)
        write(out / 'references.json', references)
    except BaseException:
        shutil.rmtree(out)
        raise
    return references['counts']

def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('input', type=Path, help='retoc asset export root or Bacchus/Text directory')
    parser.add_argument('-o', '--output', type=Path, required=True, help='new directory outside the repository')
    args = parser.parse_args(argv)
    try:
        counts = export(args.input, args.output)
    except (OSError, FormatError) as exc:
        print(f'export failed: {exc}', file=sys.stderr)
        return 1
    print(json.dumps(counts, sort_keys=True))
    return 0

if __name__ == '__main__':
    raise SystemExit(main())
