import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import render_api_inventory as render


class InventoryGuideTests(unittest.TestCase):
    def test_retired_blocks_starters_are_absent_and_core_starters_remain(self):
        inventory = json.loads((ROOT / "api/inventory.json").read_text(encoding="utf-8"))
        for name in ("blocks.starter", "blocks.everyTurns", "blocks.playEffect", "blocks.stopEffect"):
            self.assertNotIn(name, inventory["starters"])
        for name in ("workspace.basic", "workspace.language", "workspace.drink"):
            self.assertIn(name, inventory["starters"])
        self.assertIn("Mod.addDrink", inventory["features"])
        self.assertEqual(inventory["features"]["Mod.addDrink"]["minimumLoader"], "1.3.0")
        self.assertEqual(inventory["starters"]["workspace.drink"]["minimumLoader"], "1.3.0")

    def test_generator_rejects_retired_block_recipe_starter(self):
        inventory = render.load_inventory(ROOT)
        inventory["starters"]["blocks.everyTurns"] = {
            "minimumLoader": "1.3.0", "api": "^1.4", "features": [],
        }
        problems = render.validate_inventory(inventory, ROOT)
        self.assertTrue(any("blocks.everyTurns" in item and "retired" in item for item in problems), problems)

    def test_event_alias_parser_ignores_parameter_types_and_preserves_events(self):
        import tempfile
        sys.path.insert(0, str(ROOT / "tests"))
        import check_api_surface as surface
        with tempfile.TemporaryDirectory() as temp:
            probe = Path(temp) / "events.lua"
            probe.write_text(
                "---@alias Pndm.SampleEventName\n"
                "---| \"firstEvent\"\n"
                "---| \"secondEvent\" desc\n"
                "---@alias Pndm.SampleHandlers\n"
                "---| fun(who: \"player\"|\"fam\", n: number) thirdEvent\n",
                encoding="utf-8",
            )
            stubs = surface.parse_stubs([probe])
            self.assertEqual(stubs["events"], {"firstEvent", "secondEvent"})

    def test_inventory_events_exclude_parameter_values_and_keep_genuine_events(self):
        sys.path.insert(0, str(ROOT / "tests"))
        import check_api_surface as surface
        stubs = surface.parse_stubs(sorted((ROOT / "api/types").glob("*.lua")))
        self.assertNotIn("fam", stubs["events"])
        self.assertNotIn("player", stubs["events"])
        for event in ("alcoholChanged", "cardTierChanged", "battleEnd", "phase",
                      "coinsChanged", "newGame", "gameOver", "ending", "runReset",
                      "lobbyJoined", "barTalk", "drink", "bunny", "soulAcquired"):
            self.assertIn(event, stubs["events"])

    def test_guide_has_no_block_recipe_guidance_and_keeps_starters(self):
        guide = (ROOT / "docs/api/compatibility.md").read_text(encoding="utf-8")
        self.assertNotIn("Starter / recipe", guide)
        self.assertNotIn("Block recipes", guide)
        self.assertNotIn("| blocks.", guide)
        self.assertIn("| Starter | Minimum loader | API range | Feature checks |", guide)
        for name in ("workspace.basic", "workspace.language", "workspace.drink"):
            self.assertIn(f"| {name} |", guide)


if __name__ == "__main__":
    unittest.main()
