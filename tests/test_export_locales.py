import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import export_locales as e


def i(n): return struct.pack('<i', n)
def s(value, wide=False):
    if not value: return i(0)
    if wide:
        raw = value.encode('utf-16le') + b'\0\0'
        return i(-(len(raw) // 2)) + raw
    raw = value.encode('utf-8') + b'\0'
    return i(len(raw)) + raw

def fixture(folder, group='Demo', languages=('ja', 'en'), rows=None):
    if rows is None: rows = [('KEY', ['日本語', '<b>line\n😀</b>']), ('EMPTY', ['', ''])]
    stem = e.PREFIX + group
    data = b'\x01\x05' + i(len(languages)) + b''.join(s(x) for x in languages) + i(len(rows))
    for key, cells in rows:
        data += b'\0\x05' + s(key) + i(len(cells)) + b''.join(s(x, True) for x in cells)
    data += bytes(4)
    names = [stem, 'LocalizeTextData']
    name_table = b''.join(s(x) + bytes(4) for x in names)
    package = s('/Game/Test/' + stem)
    # Header contains the same table offsets and single export used by retoc.
    start = 4 + 4 + 16 + 20 + 4 + 4 + len(package) + 4 + 8 + 16 + 8 + 8 + 48
    no = start; io = no + len(name_table); eo = io + 32; dep = eo + 68; total = dep
    header = e.TAG + i(-9) + bytes(16) + bytes(20) + i(total) + i(0) + package + bytes(4)
    header += i(len(names)) + i(no) + bytes(16) + i(1) + i(eo) + i(1) + i(io) + i(dep) + bytes(44)
    header += name_table + bytes(16) + i(0) + i(1) + i(0) + i(0)
    header += i(-1) + bytes(12) + i(0) + i(0) + bytes(4) + struct.pack('<qq', len(data), total) + bytes(24)
    assert len(header) == total
    (folder / (stem + '.uasset')).write_bytes(header)
    (folder / (stem + '.uexp')).write_bytes(data + e.TAG)

class ExportLocalesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.text = self.base / 'Text'; self.text.mkdir()
        self.out = self.base / 'out'
    def tearDown(self): self.tmp.cleanup()
    def test_literal_cells_metadata_and_determinism(self):
        fixture(self.text)
        counts = e.export(self.text, self.out)
        self.assertEqual(counts, {'groups': 1, 'keys': 2, 'cells': 4, 'empty_cells': 2})
        data = json.loads((self.out / 'locales/en.json').read_text())
        self.assertEqual(data['Demo']['KEY'], '<b>line\n😀</b>')
        self.assertEqual(data['Demo']['EMPTY'], '')
        refs = json.loads((self.out / 'references.json').read_text())
        self.assertEqual(refs['groups']['Demo']['language_order'], ['ja', 'en'])
        self.assertEqual(refs['entries'][0]['source'], e.PREFIX + 'Demo.uasset')
        other = self.base / 'other'; e.export(self.text, other)
        for p in self.out.rglob('*.json'):
            self.assertEqual(p.read_bytes(), (other / p.relative_to(self.out)).read_bytes())
    def test_missing_and_cross_group_ambiguity(self):
        fixture(self.text, 'A', ('en', 'ja'), [('KEY', ['x'])])
        fixture(self.text, 'B', ('EN', 'ja'), [('KEY', ['', 'y'])])
        e.export(self.text, self.out)
        refs = json.loads((self.out / 'references.json').read_text())
        self.assertEqual(refs['diagnostics']['ambiguous_keys'], [{'key': 'KEY', 'groups': ['A', 'B']}])
        self.assertEqual(refs['diagnostics']['missing'], [{'group': 'A', 'key': 'KEY', 'language': 'ja'}])
        self.assertNotIn('KEY', json.loads((self.out / 'locales/ja.json').read_text())['A'])
    def test_reject_duplicate_and_corrupt_before_output(self):
        fixture(self.text, rows=[('KEY', ['a', 'b']), ('KEY', ['c', 'd'])])
        with self.assertRaisesRegex(e.FormatError, 'duplicate key'): e.export(self.text, self.out)
        self.assertFalse(self.out.exists())
        fixture(self.text)
        file = next(self.text.glob('*.uexp')); file.write_bytes(file.read_bytes()[:-7])
        with self.assertRaises(e.FormatError): e.export(self.text, self.out)
        self.assertFalse(self.out.exists())
    def test_no_overwrite_and_unmatched_pair(self):
        fixture(self.text); self.out.mkdir(); (self.out / 'mine').write_text('keep')
        with self.assertRaises(FileExistsError): e.export(self.text, self.out)
        self.assertEqual((self.out / 'mine').read_text(), 'keep')
        next(self.text.glob('*.uexp')).unlink()
        with self.assertRaisesRegex(e.FormatError, 'unmatched'): e.export(self.text, self.base / 'new')
    def test_case_collision_and_invalid_lengths(self):
        fixture(self.text, languages=('en', 'EN'))
        with self.assertRaisesRegex(e.FormatError, 'ambiguous language'): e.export(self.text, self.out)
        with self.assertRaises(e.FormatError): e.Reader(i(0x7fffffff)).string()
        with self.assertRaises(e.FormatError): e.Reader(i(2) + b'ab').string()
    def test_reject_repo_output(self):
        fixture(self.text)
        with self.assertRaisesRegex(e.FormatError, 'outside'): e.export(self.text, e.REPO / 'unexpected')

if __name__ == '__main__': unittest.main()
