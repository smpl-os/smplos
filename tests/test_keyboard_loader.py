from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
LOADER = ROOT / "src/compositors/hyprland/hypr/keyboard_loader.lua"


class KeyboardLoaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.lua = shutil.which("lua") or shutil.which("lua5.4")
        if cls.lua is None:
            raise unittest.SkipTest("Lua required")

    def load(self, content):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / "input.conf"
            config.write_text(content)
            script = r"""
local events = {}
hl = { config = function(value)
    assert(next(value) ~= nil)
    events[#events + 1] = value
end }
local loader = assert(loadfile(arg[1]))()
loader.load(arg[2])
print(#events)
if events[1] then
    print(events[1].input.kb_layout)
    print(events[1].input.kb_variant)
    print(events[1].input.kb_options)
end
"""
            result = subprocess.run(
                [self.lua, "-", str(LOADER), str(config)],
                input=script, text=True, capture_output=True, timeout=5,
            )
            self.assertEqual(0, result.returncode, result.stderr)
            return [line for line in result.stdout.splitlines()
                    if not line.startswith("keyboard_loader:")]

    def test_restores_layout_variant_and_options_from_input_block(self):
        events = self.load(
            "input {\n"
            " kb_layout = us,us\n"
            " kb_variant = ,rus\n"
            " kb_options = ctrl:nocaps,grp:alt_shift_toggle\n"
            "}\n"
        )
        self.assertEqual(events, [
            "1", "us,us", ",rus", "ctrl:nocaps,grp:alt_shift_toggle",
        ])

    def test_invalid_layout_never_reaches_hyprland(self):
        events = self.load(
            "input {\n"
            " kb_layout = us,ru'});os.execute('bad\n"
            " kb_variant = ,phonetic\n"
            " kb_options = grp:alt_shift_toggle\n"
            "}\n"
        )
        self.assertEqual(events, ["0"])

    def test_missing_file_leaves_defaults_untouched(self):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                [self.lua, "-",
                 f'hl={{config=function() error("unexpected") end}}; '
                 f'assert(loadfile("{LOADER}"))().load("{Path(directory) / "missing"}")'],
                text=True, capture_output=True, timeout=5,
            )
            self.assertEqual(0, result.returncode, result.stderr)


if __name__ == "__main__":
    unittest.main()
