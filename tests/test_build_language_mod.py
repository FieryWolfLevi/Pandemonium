import json
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import build_language_mod as build
import export_voices as voices

def wav(path, byte=b'\0', frames=8000):
    with wave.open(str(path), 'wb') as f:
        f.setnchannels(1); f.setsampwidth(2); f.setframerate(8000); f.writeframes(byte * (frames * 2))

def write(path, obj): path.write_text(json.dumps(obj, ensure_ascii=False), encoding='utf-8')

class BuildLanguageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.base = Path(self.temp.name)
        self.ws = self.base / 'workspace'; self.ws.mkdir()
        for name in ('locales', 'translations'): (self.ws / name).mkdir()
        self.source = self.base / 'source'; self.source.mkdir()
        self.dubs = self.base / 'dubs'; self.dubs.mkdir()
        self.output = self.base / 'MyLanguage'
        self.reference = {'A': {'ONE': 'Original {0}', 'TWO': 'Original two', 'MENU': 'Menu', 'SAME': 'Same'}}
        entries = [{'group': 'A', 'key': k, 'source': 'synthetic.uasset'} for k in self.reference['A']]
        write(self.ws / 'references.json', {'format': 1, 'entries': entries})
        write(self.ws / 'locales/en.json', self.reference)
        wav(self.source / 'ONE.wav'); wav(self.source / 'TWO.wav')
        voices.create_catalog(self.source, self.ws, True)
    def tearDown(self): self.temp.cleanup()
    def translation(self, obj): write(self.ws / 'translations/uk.json', obj)
    def test_combined_generated_lua_and_partial_translation(self):
        text = 'Привіт {0} "\\\n\x01"; os.execute("bad") --'
        self.translation({'A': {'ONE': text, 'TWO': '', 'MENU': 'Меню', 'SAME': 'Same'}})
        wav(self.dubs / 'ONE.wav', b'\1'); wav(self.dubs / 'TWO.wav', b'\2')
        report = build.build(self.ws, self.output, 'translations/uk.json', self.dubs, 'en')
        self.assertEqual((report['translated_dialogue'], report['custom_dubs']), (1, 2))
        self.assertEqual(report['unsupported_translations'], [{'group': 'A', 'key': 'MENU'}])
        manifest = json.loads((self.output / 'mod.json').read_text())
        self.assertEqual((manifest['id'], manifest['lua'], manifest['format']), ('MyLanguage', 'main.lua', 1))
        self.assertEqual(sorted(p.name for p in self.output.iterdir()), ['main.lua', 'mod.json', 'voice'])
        expected = ','.join(str(b) for b in text.encode('utf-8'))
        main = (self.output / 'main.lua').read_text()
        self.assertIn('-- Minimum loader: PandemoniumLoader 1.1.0', main)
        self.assertNotIn('Mod.requireFeature', main)
        self.assertNotIn('1.3.0', main)
        script = '''local t, a = 0, 0
Mod = {dialogue = {replaceLine = function(key, edit)
 assert(key == "ONE"); assert(edit.text.en == string.char(%s)); assert(edit.voice == "voice/ONE.wav")
 t=t+1; return true end}, audio = {replace = function(key,path,opts)
 assert(key == "TWO" and path == "voice/TWO.wav" and opts.bus == "voice")
 a=a+1; return {} end}, log = {warn = function(...) error("unexpected warning") end}}
assert(loadfile(arg[1]))(); assert(t == 1 and a == 1)
''' % expected
        result = subprocess.run(['lua', '-', str(self.output / 'main.lua')], input=script, text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
    def test_translation_only_does_not_package_reference_or_blanks(self):
        self.translation({'A': {'ONE': 'Переклад {0}', 'TWO': '', 'SAME': 'Same'}})
        report = build.build(self.ws, self.output, 'translations/uk.json', None, 'en')
        self.assertEqual(report['translated_dialogue'], 1)
        self.assertEqual(sorted(p.name for p in self.output.iterdir()), ['main.lua', 'mod.json'])
        main = (self.output / 'main.lua').read_text(); self.assertNotIn('Original', main); self.assertNotIn('TWO', main)
        self.assertIn('-- Minimum loader: PandemoniumLoader 1.1.0', main)
        self.assertIn('Mod.dialogue.replaceLine', main)
        self.assertNotIn('Mod.requireFeature', main)
        self.assertNotIn('1.3.0', main)

    def test_translation_and_voice_dependencies_are_checked_separately(self):
        inventory = json.loads((Path(__file__).resolve().parents[1] / 'api/inventory.json').read_text())
        for feature in ('Mod.dialogue.replaceLine', 'Mod.audio.replace'):
            self.assertEqual(inventory['features'][feature]['minimumLoader'], '1.1.0')
        self.assertEqual(inventory['starters']['localization.dialogue']['features'],
                         ['Mod.dialogue.replaceLine'])
        self.assertEqual(inventory['starters']['localization.voices']['features'],
                         ['Mod.audio.replace'])
        self.translation({'A': {'ONE': 'Переклад {0}'}})
        build.build(self.ws, self.output, 'translations/uk.json', None, 'en')
        translated_main = (self.output / 'main.lua').read_text()
        self.assertIn('Mod.dialogue.replaceLine', translated_main)
        self.assertNotIn('Mod.audio.replace(', translated_main)
        self.assertIn('-- Minimum loader: PandemoniumLoader 1.1.0', translated_main)
        other = self.base / 'VoiceOnly'
        wav(self.dubs / 'TWO.wav', b'\2')
        build.build(self.ws, other, None, self.dubs, 'en')
        voice_main = (other / 'main.lua').read_text()
        self.assertIn('Mod.audio.replace(', voice_main)
        self.assertNotIn('Mod.dialogue.replaceLine(', voice_main)
        self.assertIn('-- Minimum loader: PandemoniumLoader 1.1.0', voice_main)

    def test_translated_and_voice_mods_run_with_v1_1_0_style_facade(self):
        wav(self.dubs / 'TWO.wav', b'\2')
        self.translation({'A': {'ONE': 'Переклад {0}'}})
        build.build(self.ws, self.output, 'translations/uk.json', self.dubs, 'en')
        # Both Mod.dialogue.replaceLine and Mod.audio.replace are present in v1.1.0;
        # the generated main.lua must not expect Mod.requireFeature or a newer loader.
        driver = r'''
local t, a = 0, 0
Mod = { apiVersion = "1.4.0",
    dialogue = { replaceLine = function(key, edit) t = t + 1; return true end },
    audio = { replace = function(key, path, opts) a = a + 1; return {} end },
    log = setmetatable({ warn = function() end }, { __call = function() end }) }
assert(loadfile(arg[1]))()
assert(t == 1 and a == 1)
'''
        result = subprocess.run(['lua', '-', str(self.output / 'main.lua')], input=driver,
                                text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_dub_only_mod_needs_only_the_older_audio_api(self):
        wav(self.dubs / 'TWO.wav', b'\2')
        build.build(self.ws, self.output, None, self.dubs, 'en')
        main = (self.output / 'main.lua').read_text()
        self.assertIn('-- Minimum loader: PandemoniumLoader 1.1.0', main)
        self.assertIn('Mod.audio.replace(', main)
        self.assertNotIn('requireFeature', main)
    def test_unsupported_only_reports_keys_without_creating_mod(self):
        self.translation({'A': {'MENU': 'Меню'}})
        with self.assertRaisesRegex(build.BuildError, 'MENU'):
            build.build(self.ws, self.output, 'translations/uk.json', None, 'en')
        self.assertFalse(self.output.exists())

    def test_dub_only_and_original_rejection(self):
        wav(self.dubs / 'TWO.wav', b'\2')
        self.assertEqual(build.build(self.ws, self.output, None, self.dubs, 'en')['custom_dubs'], 1)
        (self.dubs / 'ONE.wav').write_bytes((self.source / 'ONE.wav').read_bytes())
        with self.assertRaisesRegex(build.BuildError, 'matches original'): build.build(self.ws, self.base / 'Other', None, self.dubs, 'en')
        with self.assertRaisesRegex(build.BuildError, 'separate'): build.build(self.ws, self.base / 'Other', None, self.ws / 'voices/reference_audio', 'en')
    def test_invalid_inputs_and_output_boundaries(self):
        self.translation({'A': {'ONE': 'Bad missing placeholder'}})
        with self.assertRaisesRegex(build.BuildError, 'placeholder'): build.build(self.ws, self.output, 'translations/uk.json', None, 'en')
        self.translation({'A': {'UNKNOWN': 'x'}})
        with self.assertRaisesRegex(build.BuildError, 'unknown'): build.build(self.ws, self.output, 'translations/uk.json', None, 'en')
        with self.assertRaisesRegex(build.BuildError, 'translations/'): build.build(self.ws, self.output, 'locales/en.json', None, 'en')
        with self.assertRaisesRegex(build.BuildError, 'valid mod ID'): build.build(self.ws, self.base / 'bad-id', None, self.dubs, 'en')
        with self.assertRaises((build.BuildError, voices.VoiceError)): build.build(self.ws, self.ws / 'Inside', None, self.dubs, 'en')
        self.output.mkdir(); (self.output / 'keep').write_text('mine')
        with self.assertRaisesRegex(build.BuildError, 'overwrite'): build.build(self.ws, self.output, None, self.dubs, 'en')
        self.assertEqual((self.output / 'keep').read_text(), 'mine')
    def test_reject_duplicate_mappings_and_old_catalog(self):
        self.translation({'A': {'ONE': 'Переклад {0}'}})
        catpath = self.ws / 'voices/catalog.json'; doc = json.loads(catpath.read_text())
        del doc['voices']['ONE']['source_sha256']; write(catpath, doc)
        wav(self.dubs / 'ONE.wav', b'\2')
        with self.assertRaisesRegex(build.BuildError, 'regenerate'): build.build(self.ws, self.output, None, self.dubs, 'en')
        refs = json.loads((self.ws / 'references.json').read_text()); refs['entries'].append({'group': 'B', 'key': 'ONE', 'source': 'x'})
        write(self.ws / 'references.json', refs)
        with self.assertRaisesRegex(build.BuildError, 'ambiguous'): build.build(self.ws, self.output, 'translations/uk.json', None, 'en')

    def test_skips_sys_version_keys_by_default(self):
        self.reference['A']['SYS_VERSION_000'] = 'Ver.1.0.1'
        self.reference['A']['SYS_VERSION_DEMO_010'] = 'DEMO Ver.1.0.1'
        write(self.ws / 'locales/en.json', self.reference)
        entries = [{'group': 'A', 'key': k, 'source': 'synthetic.uasset'} for k in self.reference['A']]
        write(self.ws / 'references.json', {'format': 1, 'entries': entries})
        wav(self.source / 'SYS_VERSION_000.wav')
        import shutil
        shutil.rmtree(self.ws / 'voices')
        voices.create_catalog(self.source, self.ws, True)
        self.translation({'A': {'ONE': 'Переклад {0}', 'SYS_VERSION_000': 'Ver.1.0.0', 'SYS_VERSION_DEMO_010': 'DEMO 1.0.0'}})

        report = build.build(self.ws, self.output, 'translations/uk.json', None, 'en')
        self.assertEqual(report['translated_dialogue'], 1)
        self.assertEqual(
            report['skipped_version_keys'],
            [{'group': 'A', 'key': 'SYS_VERSION_000'}, {'group': 'A', 'key': 'SYS_VERSION_DEMO_010'}],
        )
        main = (self.output / 'main.lua').read_text(encoding='utf-8')
        self.assertNotIn('SYS_VERSION_000', main)
        self.assertNotIn('SYS_VERSION_DEMO_010', main)

        opt_in = self.base / 'WithVersion'
        report2 = build.build(self.ws, opt_in, 'translations/uk.json', None, 'en', include_version_keys=True)
        self.assertEqual(report2['translated_dialogue'], 2)
        self.assertEqual(report2['skipped_version_keys'], [])
        self.assertIn('SYS_VERSION_000', (opt_in / 'main.lua').read_text(encoding='utf-8'))

if __name__ == '__main__': unittest.main()
