import subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
AMD = ROOT / "src/shared/installer/config/hardware/amd.sh"


class StrixHaloSupport(unittest.TestCase):
    def test_script_parses_and_gated_on_apu_ids(self):
        subprocess.run(["bash", "-n", str(AMD)], check=True)
        text = AMD.read_text()
        self.assertIn("1002:(1586|1587)", text)
        self.assertIn("ttm pages_limit=", text)

    def test_packages_are_in_offline_repo_list(self):
        pkgs = (ROOT / "src/shared/packages-gpu.txt").read_text().split()
        for name in ("podman", "distrobox", "vulkan-tools"):
            self.assertIn(name, pkgs)

    def test_non_amd_machine_exits_cleanly(self):
        with tempfile.TemporaryDirectory() as d:
            lspci = Path(d, "lspci")
            lspci.write_text("#!/bin/sh\necho '00:02.0 VGA compatible controller: Intel Corp'\n")
            lspci.chmod(0o755)
            r = subprocess.run(["bash", str(AMD)], env={"PATH": f"{d}:/usr/bin:/bin"}, capture_output=True, text=True)
            self.assertEqual(r.returncode, 0)
            self.assertIn("No AMD GPU", r.stdout)


if __name__ == "__main__":
    unittest.main()
