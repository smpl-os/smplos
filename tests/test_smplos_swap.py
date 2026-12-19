"""smplos-swap: the helper behind Settings → Memory."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "src/shared/bin/smplos-swap"

MEMINFO = """\
MemTotal:       65699944 kB
MemFree:         6000000 kB
MemAvailable:   22000000 kB
"""
SWAPS_HEADER = "Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n"
# /proc/swaps reports a swap file one header page (4 KiB) short of its size.
DISK_128 = "/swapfile                               file\t\t134217724\t0\t\t10\n"
ZRAM_31 = "/dev/zram0                              partition\t32849916\t20000000\t100\n"


@unittest.skipIf(os.geteuid() == 0, "fixtures are ignored when run as root, by design")
class SwapHelper(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.write("meminfo", MEMINFO)
        self.write("swaps", SWAPS_HEADER + DISK_128 + ZRAM_31)
        self.write("cmdline", "BOOT_IMAGE=/vmlinuz root=/dev/mapper/root rw quiet\n")
        self.write("fstab", "/dev/mapper/root / ext4 rw 0 1\n")

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, name, text):
        (self.dir / name).write_text(text)

    def env(self):
        return {
            **os.environ,
            "SMPLOS_SWAP_PROC_SWAPS": str(self.dir / "swaps"),
            "SMPLOS_SWAP_PROC_MEMINFO": str(self.dir / "meminfo"),
            "SMPLOS_SWAP_PROC_CMDLINE": str(self.dir / "cmdline"),
            "SMPLOS_SWAP_FSTAB": str(self.dir / "fstab"),
        }

    def run_helper(self, *args):
        return subprocess.run(
            [str(HELPER), *args], env=self.env(), capture_output=True, text=True
        )

    def status(self):
        result = self.run_helper("status")
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def source(self, script):
        """Run `script` with the helper's functions loaded."""
        return subprocess.run(
            ["bash", "-c", f'source "{HELPER}"\n{script}'],
            env=self.env(),
            capture_output=True,
            text=True,
        )

    def test_status_reports_each_swap_in_whole_gib(self):
        status = self.status()
        self.assertEqual(status["ram_gib"], 63)
        self.assertEqual(status["zram_gib"], 31)
        # One page short still reads as the 128 GiB the file is, so an
        # unchanged slider never looks like a pending shrink.
        self.assertEqual(status["disk_gib"], 128)
        self.assertEqual(status["zram_max_gib"], 63)
        self.assertEqual(status["swap_path"], "/swapfile")
        self.assertFalse(status["hibernate"])
        self.assertGreaterEqual(status["disk_max_gib"], status["disk_gib"])
        self.assertLessEqual(status["disk_max_gib"], 128)

    def test_status_without_disk_swap_uses_the_fstab_file_or_the_default(self):
        self.write("swaps", SWAPS_HEADER + ZRAM_31)
        status = self.status()
        self.assertEqual(status["disk_gib"], 0)
        self.assertEqual(status["swap_path"], "/swapfile")

        self.write("fstab", "/dev/mapper/root / ext4 rw 0 1\n/var/swap/file none swap defaults 0 0\n")
        self.assertEqual(self.status()["swap_path"], "/var/swap/file")

    def test_status_with_no_swap_at_all(self):
        self.write("swaps", SWAPS_HEADER)
        status = self.status()
        self.assertEqual((status["zram_gib"], status["disk_gib"]), (0, 0))

    def test_swap_partitions_are_never_managed(self):
        self.write("swaps", SWAPS_HEADER + "/dev/nvme0n1p3 partition\t8388604\t0\t-2\n")
        self.write("fstab", "/dev/nvme0n1p3 none swap defaults 0 0\n")
        self.assertEqual(self.status()["swap_path"], "/swapfile")

    def test_hibernation_by_swap_file_offset_is_reported(self):
        self.write("cmdline", "root=/dev/sda2 resume=/dev/sda2 resume_offset=34816\n")
        self.assertTrue(self.status()["hibernate"])

    def test_apply_needs_root_and_whole_numbers(self):
        result = self.run_helper("apply", "8", "32")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ERROR: administrator rights are required", result.stderr)
        for args in [(), ("apply",), ("apply", "1"), ("resize", "1", "2")]:
            result = self.run_helper(*args)
            self.assertNotEqual(result.returncode, 0, args)
            self.assertTrue(result.stderr.startswith("ERROR: "), args)

    def test_fstab_keeps_one_entry_with_its_options(self):
        self.write(
            "fstab",
            textwrap.dedent(
                """\
                # /swapfile none swap defaults 0 0
                /dev/mapper/root / ext4 rw 0 1
                /swapfile none swap defaults,pri=10 0 0
                /swapfile none swap defaults 0 0
                /dev/nvme0n1p3 none swap sw 0 0
                """
            ),
        )
        result = self.source("SWAP_PATH=/swapfile; write_fstab 1")
        self.assertEqual(result.returncode, 0, result.stderr)
        fstab = (self.dir / "fstab").read_text()
        self.assertEqual(
            fstab,
            textwrap.dedent(
                """\
                # /swapfile none swap defaults 0 0
                /dev/mapper/root / ext4 rw 0 1
                /dev/nvme0n1p3 none swap sw 0 0
                /swapfile none swap defaults,pri=10 0 0
                """
            ),
        )
        self.assertTrue((self.dir / "fstab.smplos-swap.bak").exists())

    def test_fstab_removal_touches_only_the_managed_file(self):
        self.write(
            "fstab",
            "/swapfile none swap defaults 0 0\n/dev/nvme0n1p3 none swap sw 0 0\n",
        )
        result = self.source("SWAP_PATH=/swapfile; write_fstab 0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.dir / "fstab").read_text(), "/dev/nvme0n1p3 none swap sw 0 0\n")

    def test_swapoff_is_refused_when_its_pages_have_nowhere_to_go(self):
        # 20 GB on zram fits into 22 GB of free RAM plus the empty disk swap.
        ok = self.source("ensure_can_swapoff /dev/zram0")
        self.assertEqual(ok.returncode, 0, ok.stderr)

        self.write("meminfo", "MemTotal: 65699944 kB\nMemAvailable: 1000000 kB\n")
        self.write("swaps", SWAPS_HEADER + ZRAM_31)
        refused = self.source("ensure_can_swapoff /dev/zram0")
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("ERROR: /dev/zram0 holds 19 GiB", refused.stderr)

    def test_swapoff_check_ignores_inactive_swap(self):
        result = self.source("ensure_can_swapoff /var/not-active")
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
