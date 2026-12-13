import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import locale_pack as pack


class LocalePackTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "locales").mkdir()
        self.reference = {"Menu": {"HELLO": "Hi {0}", "COUNT": "{{count}} items", "PLAIN": "[A phrase]"}}
        (self.root / "locales/en.json").write_text(json.dumps(self.reference), encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def test_init_creates_blank_matching_shape_and_never_overwrites(self):
        output = pack.init_template(self.root, "uk", "en")
        self.assertEqual(json.loads(output.read_text()), {"Menu": {"HELLO": "", "COUNT": "", "PLAIN": ""}})
        output.write_text("keep", encoding="utf-8")
        with self.assertRaisesRegex(pack.PackError, "overwrite"):
            pack.init_template(self.root, "uk", "en")
        self.assertEqual(output.read_text(), "keep")

    def test_incomplete_and_strict_completion(self):
        target = self.root / "translations/uk.json"
        target.parent.mkdir()
        target.write_text(json.dumps({"Menu": {"HELLO": "Привіт {0}", "COUNT": "", "PLAIN": "[A phrase]"}}), encoding="utf-8")
        report, failed = pack.check_locale(self.root, "translations/uk.json", "en")
        self.assertEqual(report["status"], "incomplete")
        self.assertFalse(failed)
        report, failed = pack.check_locale(self.root, "translations/uk.json", "en", strict=True)
        self.assertEqual(report["empty"], ["Menu.COUNT"])
        self.assertTrue(failed)

    def test_literal_percent_text_is_not_a_placeholder(self):
        self.reference["Menu"]["PLAIN"] = "50% ready"
        (self.root / "locales/en.json").write_text(json.dumps(self.reference), encoding="utf-8")
        target = self.root / "translations/uk.json"
        target.parent.mkdir()
        target.write_text(json.dumps({"Menu": {"HELLO": "Привіт {0}", "COUNT": "{{count}} items", "PLAIN": "50% готово"}}), encoding="utf-8")
        report, failed = pack.check_locale(self.root, "translations/uk.json", "en")
        self.assertEqual(report["status"], "complete")
        self.assertFalse(report["placeholder_mismatches"])
        self.assertFalse(failed)

    def test_reports_missing_extra_and_mismatched_placeholders(self):
        target = self.root / "translations/uk.json"
        target.parent.mkdir()
        target.write_text(json.dumps({"Menu": {"HELLO": "Привіт", "OTHER": "Extra"}, "Extra": {"X": "x"}}), encoding="utf-8")
        report, failed = pack.check_locale(self.root, "translations/uk.json", "en")
        self.assertEqual(report["status"], "broken")
        self.assertEqual(report["missing"], ["Menu.COUNT", "Menu.PLAIN"])
        self.assertEqual(report["extra"], ["Extra.X", "Menu.OTHER"])
        self.assertEqual(report["placeholder_mismatches"][0]["entry"], "Menu.HELLO")
        self.assertTrue(failed)

    def test_duplicate_json_keys_and_invalid_shapes_fail_closed(self):
        target = self.root / "translations/uk.json"
        target.parent.mkdir()
        target.write_text('{"Menu":{"X":"a","X":"b"}}', encoding="utf-8")
        with self.assertRaisesRegex(pack.PackError, "duplicate JSON key"):
            pack.check_locale(self.root, "translations/uk.json", "en")
        target.write_text('{"Menu":{"X":5}}', encoding="utf-8")
        with self.assertRaisesRegex(pack.PackError, "must be a string"):
            pack.check_locale(self.root, "translations/uk.json", "en")

    def test_rejects_traversal_and_symlinks(self):
        with self.assertRaisesRegex(pack.PackError, "safe relative"):
            pack.check_locale(self.root, "../escape.json", "en")
        target = self.root / "translations/uk.json"
        target.parent.mkdir()
        outside = self.root / "outside.json"
        outside.write_text("{}", encoding="utf-8")
        target.symlink_to(outside)
        with self.assertRaisesRegex(pack.PackError, "symlink"):
            pack.check_locale(self.root, "translations/uk.json", "en")


if __name__ == "__main__":
    unittest.main()
