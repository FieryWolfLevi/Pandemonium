import contextlib
import io
import json
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import export_voices as v

def wav(path, frames=8000):
    with wave.open(str(path), 'wb') as f:
        f.setnchannels(1); f.setsampwidth(2); f.setframerate(8000)
        f.writeframes(bytes(frames * 2))

def refs(path, entries):
    (path / 'references.json').write_text(json.dumps({'format': 1, 'entries': entries}))

def ref(group, key): return {'group': group, 'key': key, 'source': 'synthetic.uasset'}

class VoiceExportTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.root = Path(self.tmp.name)
        self.voice = self.root / 'Voice'; self.voice.mkdir()
        self.workspace = self.root / 'workspace'; self.workspace.mkdir()
        self.dubs = self.root / 'custom'; self.dubs.mkdir()
    def tearDown(self): self.tmp.cleanup()
    def test_catalog_exact_ambiguous_unresolved_and_copy(self):
        for name in ('ONE', 'TWO', 'THREE'): wav(self.voice / (name + '.wav'))
        refs(self.workspace, [ref('A', 'ONE'), ref('A', 'TWO'), ref('B', 'TWO')])
        result = v.create_catalog(self.voice, self.workspace, True)
        self.assertEqual(result, {'voices': 3, 'matched': 1, 'ambiguous': 1, 'unresolved': 1})
        doc = json.loads((self.workspace / 'voices/catalog.json').read_text())
        one = doc['voices']['ONE']
        self.assertEqual(one['subtitle'], {'group': 'A', 'key': 'ONE'})
        self.assertEqual(one['sound_target'], '/Game/Bacchus/Audio/Voice/ONE')
        self.assertEqual(one['duration_seconds'], 1.0)
        self.assertEqual((self.workspace / 'voices/reference_audio/ONE.wav').read_bytes(), (self.voice / 'ONE.wav').read_bytes())
        self.assertIsNone(doc['voices']['TWO']['subtitle'])
        with self.assertRaisesRegex(v.VoiceError, 'already exists'): v.create_catalog(self.voice, self.workspace, True)
    def test_dub_check_partial_duplicate_unknown_and_duration(self):
        wav(self.voice / 'ONE.wav'); wav(self.voice / 'TWO.wav')
        refs(self.workspace, [ref('A', 'ONE')]); v.create_catalog(self.voice, self.workspace)
        wav(self.dubs / 'one.wav', frames=16000)
        (self.dubs / 'ONE.ogg').write_bytes(b'synthetic')
        (self.dubs / 'UNKNOWN.mp3').write_bytes(b'synthetic')
        (self.dubs / 'notes.txt').write_text('notes')
        result = v.check_dubs(self.workspace, self.dubs)
        self.assertEqual(result['missing'], ['TWO'])
        self.assertEqual(len(result['duplicates']), 1)
        self.assertEqual(result['unknown'], ['UNKNOWN.mp3'])
        self.assertEqual(result['unsupported'], ['notes.txt'])
        self.assertEqual(result['duration_unchecked'], ['ONE.ogg'])
        self.assertEqual(result['duration_differences'][0]['difference_seconds'], 1.0)
        self.assertEqual(result['case_mismatches'][0]['expected_stem'], 'ONE')
    def test_corrupt_wav_and_duplicates_fail_without_output(self):
        (self.voice / 'ONE.wav').write_bytes(b'broken'); refs(self.workspace, [])
        with self.assertRaises(v.VoiceError): v.create_catalog(self.voice, self.workspace, True)
        self.assertFalse((self.workspace / 'voices').exists())
        wav(self.voice / 'ONE.wav'); wav(self.voice / 'one.wav')
        with self.assertRaisesRegex(v.VoiceError, 'duplicate'): v.create_catalog(self.voice, self.workspace)
        self.assertFalse((self.workspace / 'voices').exists())
    def test_symlinks_refused_and_reference_folder_not_custom(self):
        wav(self.voice / 'ONE.wav'); refs(self.workspace, [])
        (self.voice / 'link.wav').symlink_to(self.voice / 'ONE.wav')
        with self.assertRaisesRegex(v.VoiceError, 'symlink'): v.create_catalog(self.voice, self.workspace)
        (self.voice / 'link.wav').unlink(); v.create_catalog(self.voice, self.workspace, True)
        with self.assertRaisesRegex(v.VoiceError, 'separate'): v.check_dubs(self.workspace, self.workspace / 'voices/reference_audio')
        (self.dubs / 'link.wav').symlink_to(self.voice / 'ONE.wav')
        with self.assertRaisesRegex(v.VoiceError, 'symlink'): v.check_dubs(self.workspace, self.dubs)
    def test_check_exit_status(self):
        wav(self.voice / 'ONE.wav'); wav(self.voice / 'TWO.wav')
        refs(self.workspace, []); v.create_catalog(self.voice, self.workspace)
        wav(self.dubs / 'ONE.wav', frames=16000)
        def check():
            with contextlib.redirect_stdout(io.StringIO()) as output:
                status = v.main(['check', str(self.workspace), str(self.dubs)])
            return status, json.loads(output.getvalue())
        status, report = check()
        self.assertEqual(status, 0)  # Missing TWO and duration differences are advisory.
        self.assertTrue(report['missing'] and report['duration_differences'])
        for name, content in [('UNKNOWN.ogg', b'x'), ('ONE.ogg', b'x'), ('notes.txt', b'x')]:
            path = self.dubs / name; path.write_bytes(content)
            self.assertEqual(check()[0], 2); path.unlink()
        (self.dubs / 'ONE.wav').write_bytes(b'broken')
        self.assertEqual(check()[0], 2)

    def test_catalog_output_can_sit_beside_the_asset_tree(self):
        asset_root = self.root / 'assets'
        voice = asset_root / v.PROJECT_VOICE
        voice.mkdir(parents=True)
        wav(voice / 'ONE.wav')
        workspace = self.root / 'reference'
        workspace.mkdir()
        refs(workspace, [ref('A', 'ONE')])
        out = workspace / 'voices'
        result = v.create_catalog(asset_root, workspace, out=out)
        self.assertEqual(result['voices'], 1)
        self.assertTrue((out / 'catalog.json').is_file())
        self.assertFalse((out / 'voices').exists())
        with self.assertRaisesRegex(v.VoiceError, 'separate'):
            v.create_catalog(asset_root, workspace, out=voice / 'catalog')

    def test_cli_catalog_out_option(self):
        asset_root = self.root / 'assets'
        voice = asset_root / v.PROJECT_VOICE
        voice.mkdir(parents=True)
        wav(voice / 'ONE.wav')
        workspace = self.root / 'reference'
        workspace.mkdir()
        refs(workspace, [])
        out = workspace / 'voices'
        with contextlib.redirect_stdout(io.StringIO()) as output:
            status = v.main(['catalog', str(asset_root), str(workspace), '--out', str(out)])
        self.assertEqual(status, 0)
        self.assertTrue((out / 'catalog.json').is_file())
        json.loads(output.getvalue())

    def test_asset_export_root_and_invalid_custom_wav(self):
        voice = self.root / v.PROJECT_VOICE; voice.mkdir(parents=True)
        wav(voice / 'ONE.wav'); refs(self.workspace, [])
        v.create_catalog(self.root, self.workspace)
        (self.dubs / 'ONE.wav').write_bytes(b'broken')
        self.assertEqual(len(v.check_dubs(self.workspace, self.dubs)['invalid']), 1)

if __name__ == '__main__': unittest.main()
