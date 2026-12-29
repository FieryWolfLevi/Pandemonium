#!/usr/bin/env python3
"""Build a partial dialogue translation/dub mod from a private workspace.

Example: build_language_mod.py WORKSPACE /path/to/Mods/MyLanguage \
    --translation translations/uk.json --dubs /path/to/my-dubs --reference en
Output must be a new directory outside the repository, workspace and dub tree.
Only uniquely voice-linked translated dialogue is supported; other changed rows
are reported. Subtitles use dialogue language fallback for all game languages.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
from pathlib import Path

import locale_pack as lp
import export_voices as voices

VERSION_KEY_PREFIX = 'SYS_VERSION_'

class BuildError(ValueError):
    pass

def disjoint(a: Path, b: Path):
    return a != b and not a.is_relative_to(b) and not b.is_relative_to(a)

def lua_string(text: str) -> str:
    # Decimal escapes have exactly three digits, so subsequent digits cannot merge.
    return '"' + ''.join('\\%03d' % ord(c) if ord(c) < 32 or ord(c) == 127 else
                         '\\"' if c == '"' else '\\\\' if c == '\\' else c for c in text) + '"'

def build(workspace: Path, output: Path, translation: str | None, dubs: Path | None, reference: str,
          include_version_keys: bool = False):
    root = voices.directory(workspace)
    if not translation and not dubs: raise BuildError('provide --translation and/or --dubs')
    if not lp.CODE_RE.fullmatch(reference): raise BuildError('invalid reference code')
    parent = voices.directory(output.parent)
    if not re.fullmatch(r'[A-Za-z0-9_]+', output.name): raise BuildError('output folder must be a valid mod ID (letters, digits, underscore)')
    out = parent / output.name
    if out.exists() or out.is_symlink(): raise BuildError('refusing to overwrite output')
    if not disjoint(out, root): raise BuildError('output and workspace must be separate')
    dub_root = voices.directory(dubs) if dubs else None
    if dub_root and (not disjoint(dub_root, root) or not disjoint(out, dub_root)):
        raise BuildError('custom dubs, workspace, and output must be separate')
    catalog_path = lp._safe_child(root, 'voices/catalog.json', must_exist=True)
    cat = lp._read_json(catalog_path)
    if not isinstance(cat, dict) or cat.get('format') != 1 or not isinstance(cat.get('voices'), dict): raise BuildError('invalid voice catalog')
    catalog = cat['voices']
    refs = lp._read_json(lp._safe_child(root, 'references.json', must_exist=True))
    if not isinstance(refs, dict) or refs.get('format') != 1 or not isinstance(refs.get('entries'), list): raise BuildError('invalid references.json')
    refs_by_key = {}
    for item in refs['entries']:
        if not isinstance(item, dict) or not all(isinstance(item.get(k), str) and item[k] for k in ('group', 'key', 'source')):
            raise BuildError('invalid reference entry')
        refs_by_key.setdefault(item['key'], []).append(item['group'])
    pointers = {}; hashes = set(); seen_stems = set()
    for stem, entry in catalog.items():
        if (not isinstance(stem, str) or not re.fullmatch(r'[A-Za-z0-9_.-]{1,200}', stem) or
            stem.casefold() in seen_stems or not isinstance(entry, dict)):
            raise BuildError('invalid or duplicate catalog stem')
        seen_stems.add(stem.casefold())
        digest = entry.get('source_sha256')
        if dub_root and (not isinstance(digest, str) or not re.fullmatch(r'[0-9a-f]{64}', digest)):
            raise BuildError('catalog lacks source SHA-256; regenerate the voice catalog with the current exporter')
        if digest: hashes.add(digest)
        link = entry.get('subtitle')
        if link is not None:
            if not isinstance(link, dict) or not isinstance(link.get('group'), str) or link.get('key') != stem:
                raise BuildError(f'invalid subtitle mapping: {stem}')
            group = link['group']
            if refs_by_key.get(stem) != [group] or (group, stem) in pointers:
                raise BuildError(f'ambiguous subtitle mapping: {stem}')
            pointers[(group, stem)] = stem
    translated = {}; unsupported = []; skipped_version_keys = []; dub_files = {}; warnings = []
    if translation:
        rel = Path(translation)
        if rel.is_absolute() or len(rel.parts) != 2 or rel.parts[0] != 'translations' or rel.suffix.lower() != '.json':
            raise BuildError('--translation must be translations/<code>.json')
        if not lp.CODE_RE.fullmatch(rel.stem): raise BuildError('invalid translation locale code')
        target_path = lp._safe_child(root, translation, must_exist=True)
        ref_path = lp._safe_child(root, f'locales/{reference}.json', must_exist=True)
        if target_path == ref_path: raise BuildError('translation cannot be the reference file')
        report, failed = lp.check_locale(root, translation, reference)
        if failed or report['extra']:
            raise BuildError('translation contains unknown keys or placeholder/markup mismatches')
        target, original = lp._read_json(target_path), lp._read_json(ref_path)
        for group, rows in sorted(target.items()):
            for key, text in sorted(rows.items()):
                if not text.strip() or text == original[group][key]: continue
                if not include_version_keys and key.startswith(VERSION_KEY_PREFIX):
                    skipped_version_keys.append({'group': group, 'key': key})
                    continue
                stem = pointers.get((group, key))
                if stem is None: unsupported.append({'group': group, 'key': key})
                elif stem in translated: raise BuildError(f'duplicate dialogue mapping: {stem}')
                else: translated[stem] = text
        if skipped_version_keys:
            print(f'warning: skipped {len(skipped_version_keys)} {VERSION_KEY_PREFIX}* key(s) so game updates keep their own version badge (pass --include-version-keys to override)',
                  file=sys.stderr)
    if dub_root:
        report = voices.check_dubs(root, dub_root)
        if any(report[k] for k in ('unknown', 'duplicates', 'unsupported', 'invalid')):
            raise BuildError('dub check failed: ' + json.dumps({k: report[k] for k in ('unknown', 'duplicates', 'unsupported', 'invalid')}, ensure_ascii=False))
        warnings = report['duration_differences']
        by_fold = {stem.casefold(): stem for stem in catalog}
        for path in voices.files(dub_root):
            stem = by_fold[path.stem.casefold()]
            if voices.digest(path).hex() in hashes:
                raise BuildError(f'dub matches original voice audio: {path.name}')
            dub_files[stem] = path
    if not translated and not dub_files:
        raise BuildError(f'no supported changed dialogue translations or custom dubs to package; unsupported translations ({len(unsupported)}): ' + json.dumps(unsupported, ensure_ascii=False))
    lines = [
        '-- Generated dialogue and custom voice replacements.',
        '-- Minimum loader: PandemoniumLoader 1.1.0 or newer (Mod API ^1.4; API 1.4.0+).',
    ]
    for stem in sorted(set(translated) | set(dub_files)):
        key = lua_string(stem)
        path = lua_string('voice/' + stem + dub_files[stem].suffix.lower()) if stem in dub_files else None
        if stem in translated:
            fields = 'text = { en = ' + lua_string(translated[stem]) + ' }'
            if path: fields += ', voice = ' + path
            lines += [f'do local ok, err = Mod.dialogue.replaceLine({key}, {{ {fields} }})',
                      f'  if not ok then Mod.log.warn("Dialogue replacement failed for %s: %s", {key}, tostring(err)) end end']
        else:
            lines += [f'do local handle, err = Mod.audio.replace({key}, {path}, {{ bus = "voice" }})',
                      f'  if not handle then Mod.log.warn("Voice replacement failed for %s: %s", {key}, tostring(err)) end end']
    manifest = {'format': 1, 'id': out.name, 'name': out.name, 'version': '1.0.0', 'api': '^1.4.0',
                'description': 'Partial dialogue translation and voice replacements.', 'lua': 'main.lua'}
    out.mkdir()
    try:
        (out / 'mod.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8', newline='\n')
        (out / 'main.lua').write_text('\n'.join(lines) + '\n', encoding='utf-8', newline='\n')
        if dub_files:
            (out / 'voice').mkdir()
            for stem, source in sorted(dub_files.items()):
                dest = out / 'voice' / (stem + source.suffix.lower())
                with source.open('rb') as src, dest.open('xb') as dst: shutil.copyfileobj(src, dst)
                if voices.digest(dest) != voices.digest(source) or voices.digest(dest).hex() in hashes:
                    raise BuildError(f'dub changed or matched original while copying: {source.name}')
    except BaseException:
        shutil.rmtree(out)
        raise
    return {'translated_dialogue': len(translated), 'custom_dubs': len(dub_files), 'unsupported_translations': unsupported,
            'skipped_version_keys': skipped_version_keys,
            'duration_warnings': warnings, 'language_behavior': 'dialogue text falls back to this translation for all game languages'}

def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('workspace', type=Path); parser.add_argument('output', type=Path)
    parser.add_argument('--translation', help='edited translations/<code>.json in the workspace')
    parser.add_argument('--dubs', type=Path, help='external flat custom-dub directory')
    parser.add_argument('--reference', default='en')
    parser.add_argument('--include-version-keys', action='store_true',
                        help='include SYS_VERSION_* keys (skipped by default so game version labels stay accurate)')
    args = parser.parse_args(argv)
    try: result = build(args.workspace, args.output, args.translation, args.dubs, args.reference,
                        include_version_keys=args.include_version_keys)
    except (OSError, ValueError, lp.PackError, voices.VoiceError) as exc:
        print(f'build failed: {exc}', file=sys.stderr); return 1
    print(json.dumps(result, ensure_ascii=False, sort_keys=True, indent=2)); return 0

if __name__ == '__main__': raise SystemExit(main())
