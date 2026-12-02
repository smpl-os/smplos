import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "src/shared/bin/popup-click-check"


class PopupClickFocusTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.state_path = root / "state.json"
        self.calls_path = root / "calls.jsonl"
        self.calls_path.touch()
        (self.bin / "pgrep").write_text("#!/bin/sh\nexit 1\n")
        (self.bin / "pgrep").chmod(0o755)
        (self.bin / "hyprctl").write_text("""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
state = json.loads(Path(os.environ["TEST_STATE"]).read_text())
args = sys.argv[1:]
with open(os.environ["TEST_CALLS"], "a") as log:
    log.write(json.dumps(args) + "\\n")
if "cursorpos" in args:
    print(json.dumps(state["cursor"]))
elif "clients" in args:
    print(json.dumps(state["clients"]))
elif "activewindow" in args:
    print(json.dumps(state["active"]))
elif args[:1] == ["dispatch"]:
    state["active"] = {"address": args[1].split("address:")[-1].rstrip("'})")}
    Path(os.environ["TEST_STATE"]).write_text(json.dumps(state))
    print("ok")
else:
    raise SystemExit(2)
""")
        (self.bin / "hyprctl").chmod(0o755)
        self.env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "TEST_STATE": str(self.state_path),
            "TEST_CALLS": str(self.calls_path),
        }

    def run_check(self, cursor, clients, active):
        self.state_path.write_text(json.dumps({
            "cursor": cursor, "clients": clients, "active": active,
        }))
        subprocess.run([str(CHECK)], env=self.env, check=True, timeout=5)
        calls = [json.loads(line) for line in self.calls_path.read_text().splitlines()]
        return [call for call in calls if call[:1] == ["dispatch"]]

    @staticmethod
    def signal():
        return {
            "address": "0x20", "class": "signal", "tags": ["messenger*"],
            "mapped": True, "hidden": False, "floating": True,
            "workspace": {"id": 1}, "at": [100, 100], "size": [400, 600],
            "focusHistoryID": 1,
        }

    def test_click_inside_messenger_focuses_it(self):
        dispatches = self.run_check(
            {"x": 200, "y": 200}, [self.signal()], {"address": "0x10"},
        )
        self.assertEqual(
            dispatches,
            [["dispatch", "hl.dsp.focus({window='address:0x20'})"]],
        )

    def test_click_on_popover_over_messenger_does_not_steal_focus(self):
        popup = {
            "address": "0x30", "class": "smpl-bar",
            "title": "smpl-bar:quick-settings", "tags": [],
            "mapped": True, "hidden": False,
            "workspace": {"id": 1}, "at": [150, 150], "size": [100, 100],
        }
        dispatches = self.run_check(
            {"x": 200, "y": 200}, [self.signal(), popup], {"address": "0x30"},
        )
        self.assertEqual(dispatches, [])

    def test_click_outside_messenger_does_not_focus_it(self):
        dispatches = self.run_check(
            {"x": 20, "y": 20}, [self.signal()], {"address": "0x10"},
        )
        self.assertEqual(dispatches, [])


if __name__ == "__main__":
    unittest.main()
