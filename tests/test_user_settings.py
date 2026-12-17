"""smplos-user-settings: layouts survive a stock input.conf rewrite and schema drift."""
import json, os, subprocess, sys, tempfile, unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parents[1] / "src/shared/bin/smplos-user-settings"
STOCK = "input {\n    kb_layout = us\n    kb_variant =\n    kb_options = ctrl:nocaps\n    follow_mouse = 2\n}\n"
USER = "input {\n    kb_layout = us,ru\n    kb_variant = ,phonetic\n    kb_options = grp:alt_space_toggle\n}\n"


class UserSettings(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.conf = self.dir / "input.conf"
        self.store = self.dir / "settings.json"
        self.env = dict(os.environ, SMPLOS_INPUT_CONF=str(self.conf), SMPLOS_SETTINGS_STORE=str(self.store),
                        SMPLOS_SETTINGS_BACKUPS=str(self.dir / "bak"))

    def run_tool(self, command):
        return subprocess.run([sys.executable, str(TOOL), command], env=self.env, capture_output=True, text=True)

    def test_layout_survives_stock_overwrite(self):
        self.conf.write_text(USER)
        self.run_tool("capture")
        self.conf.write_text(STOCK)
        self.run_tool("apply")
        text = self.conf.read_text()
        self.assertIn("kb_layout = us,ru", text)
        self.assertIn("kb_variant = ,phonetic", text)
        self.assertIn("follow_mouse = 2", text)
        self.assertEqual(json.loads(self.store.read_text())["schema_version"], 1)

    def test_unknown_keys_and_corrupt_store(self):
        self.store.write_text(json.dumps({"schema_version": 1, "keyboard": {"kb_layout": "us,de"}, "future": {"x": 1}}))
        self.conf.write_text(USER)
        self.run_tool("capture")
        data = json.loads(self.store.read_text())
        self.assertEqual(data["future"], {"x": 1})
        self.store.write_text("{not json")
        self.assertEqual(self.run_tool("capture").returncode, 0)
        self.assertEqual(json.loads(self.store.read_text())["keyboard"]["kb_layout"], "us,ru")

    def test_invalid_values_are_ignored(self):
        self.store.write_text(json.dumps({"schema_version": 1, "keyboard": {"kb_layout": "us; rm -rf"}}))
        self.conf.write_text(STOCK)
        self.run_tool("apply")
        self.assertEqual(self.conf.read_text(), STOCK)


if __name__ == "__main__":
    unittest.main()
