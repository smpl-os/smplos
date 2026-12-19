"""smplos-appcompat: the compatibility database and its shims.

Covers the FL Studio profile (which builds run under which Wine), version
detection from the executable, shim application and the launcher gate. Nothing
here starts Wine for real: a fake `wine` answers --version and records calls.
"""

import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "src/shared/bin/smplos-appcompat"
SETUP = ROOT / "src/shared/bin/fl-studio-setup"
APPCOMPAT = ROOT / "src/shared/appcompat"
PROFILE = APPCOMPAT / "fl-studio.profile"

FAKE_PREFIX = "Image-Line/FL Studio 2025"
FL_25 = "25.2.5.5319"
FL_26 = "26.1.7.5654"


def write_exe(root, version, folder=FAKE_PREFIX, name="FL64.exe"):
    """An executable carrying its version as a PE VERSIONINFO string."""
    exe = root / "prefixes/flstudio/drive_c/Program Files" / folder / name
    exe.parent.mkdir(parents=True, exist_ok=True)
    exe.write_bytes(b"MZ" + b"\x00" * 64 + version.encode("utf-16-le") + b"\x00" * 64)
    return exe


class EngineFixture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.bin = self.root / "bin"
        self.data = self.root / "data"
        for path in (self.home, self.bin, self.data):
            path.mkdir()

        self.wine_log = self.root / "wine.log"
        (self.bin / "wine").write_text(textwrap.dedent("""\
            #!/bin/sh
            if [ "$1" = "--version" ]; then
                echo "wine-${FAKE_WINE_VERSION:-11.20}"
                exit 0
            fi
            echo "WOULD-RUN $*" >> "%s"
            echo "WOULD-RUN $*"
            """ % self.wine_log))
        (self.bin / "winetricks").write_text(textwrap.dedent("""\
            #!/bin/sh
            echo "WINETRICKS $*" >> "%s"
            """ % self.wine_log))
        for script in ("wine", "winetricks"):
            (self.bin / script).chmod(0o755)

        self.env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "LC_ALL": "C",
            "XDG_DATA_HOME": str(self.data),
            "XDG_DATA_DIRS": str(self.root / "sys-data"),
            "SMPLOS_WINEPREFIXES": str(self.root / "prefixes"),
            "SMPLOS_APPCOMPAT_NO_DIALOG": "1",
        }

    def engine(self, *args, env=None, check=False):
        return subprocess.run(
            [str(ENGINE), *map(str, args)],
            capture_output=True, text=True, env={**self.env, **(env or {})},
            check=check,
        )

    def prefix(self):
        return self.root / "prefixes/flstudio"

    def desktop_entry(self, app_id="fl-studio"):
        return self.data / "applications" / f"{app_id}.desktop"

    def fields(self, *args):
        result = self.engine("info", "fl-studio", *args)
        return dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)

    def install(self, version):
        write_exe(self.root, version)


class DetectionTests(EngineFixture):
    def test_info_reads_build_and_prefix_without_starting_it(self):
        self.install(FL_25)
        info = self.fields()
        self.assertEqual(info["version"], FL_25)
        self.assertEqual(info["status"], "ok")
        self.assertEqual(info["prefix"], str(self.prefix()))
        self.assertEqual(info["recommended"], FL_25)
        self.assertEqual(info["running"], "0")
        self.assertTrue(info["exe"].endswith("FL64.exe"))
        self.assertFalse(self.wine_log.exists(), "detection must not run wine")

    def test_not_installed_is_reported_plainly(self):
        info = self.fields()
        self.assertEqual(info["status"], "not-installed")
        self.assertEqual(info["version"], "")
        self.assertEqual(info["exe"], "")

    def test_prefers_64_bit_executable(self):
        self.install(FL_25)
        write_exe(self.root, FL_25, name="FL.exe")
        self.assertTrue(self.fields()["exe"].endswith("FL64.exe"))


class CompatibilityVerdictTests(EngineFixture):
    def test_known_good_build_runs(self):
        self.install(FL_25)
        self.assertEqual(self.engine("check", "fl-studio").returncode, 0)

    def test_new_signature_needs_wine_11_21(self):
        result = self.engine("check", "fl-studio", "26.1.4", env={"FAKE_WINE_VERSION": "11.20"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("60273", result.stderr)
        self.assertIn("11.21", result.stderr)
        self.assertIn(FL_25, result.stderr, "should point at a build that runs")

        allowed = self.engine("check", "fl-studio", "26.1.4", env={"FAKE_WINE_VERSION": "11.21"})
        self.assertEqual(allowed.returncode, 0)

    def test_old_build_below_certificate_break_still_runs(self):
        result = self.engine("check", "fl-studio", "26.1.3", env={"FAKE_WINE_VERSION": "11.20"})
        self.assertEqual(result.returncode, 0)

    def test_versions_compare_numerically(self):
        # 26.10 is newer than 11.9 in each component, not as a string.
        self.assertEqual(self.engine("check", "fl-studio", "26.10",
                                     env={"FAKE_WINE_VERSION": "11.9"}).returncode, 1)
        self.assertEqual(self.engine("check", "fl-studio", "26.1.4",
                                     env={"FAKE_WINE_VERSION": "11.2"}).returncode, 1)

    def test_newest_check_asks_about_the_latest_known_build(self):
        result = self.engine("check", "fl-studio", "newest", env={"FAKE_WINE_VERSION": "11.20"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("11.21", result.stderr)
        self.assertEqual(self.engine("check", "fl-studio", "newest",
                                     env={"FAKE_WINE_VERSION": "11.21"}).returncode, 0)

    def test_wine_below_minimum_is_blocked(self):
        self.install(FL_25)
        result = self.engine("check", "fl-studio", env={"FAKE_WINE_VERSION": "8.0"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("9.0", result.stderr)

    def test_status_shows_reason_and_missing_shims(self):
        self.install(FL_26)
        result = self.engine("status", "fl-studio")
        self.assertIn("blocked", result.stdout)
        self.assertIn("60273", result.stdout)
        self.assertIn("missing:", result.stdout)


class ShimTests(EngineFixture):
    def make_shims_applied(self, version=FL_25):
        """A prefix where every FL shim except the launcher is in place."""
        prefix = self.prefix()
        (prefix / "drive_c/windows/Fonts").mkdir(parents=True, exist_ok=True)
        (prefix / "drive_c/windows/Fonts/arial.ttf").write_bytes(b"font")
        (prefix / "drive_c/windows/system32").mkdir(parents=True, exist_ok=True)
        (prefix / "drive_c/windows/system32/d3d9.dll").write_bytes(b"\x00" * 1_200_000)
        major = version.split(".")[0]
        (prefix / "user.reg").write_text(
            "[Software\\\\Image-Line\\\\FL Studio %s\\\\Devices\\\\MIDI input\\\\"
            "PipeWire-System - input] 1\n\"Enabled\"=\"0\"\n\n"
            "[Software\\\\Image-Line\\\\FL Studio %s\\\\Devices\\\\MIDI input\\\\"
            "PipeWire-RT-Event - input] 1\n\"Enabled\"=\"0\"\n" % (major, major))

    def wine_entry(self, name, app_pattern, prefix=None):
        entry = self.data / "applications/wine/Programs/Image-Line" / name
        entry.parent.mkdir(parents=True, exist_ok=True)
        entry.write_text(
            '[Desktop Entry]\nType=Application\nName=%s\n'
            'Exec=env "WINEPREFIX=%s" wine "C:\\\\x\\\\%s"\n'
            % (name, prefix or self.prefix(), app_pattern))
        return entry

    def test_apply_writes_a_gated_entry_and_drops_wines_duplicate(self):
        self.install(FL_25)
        self.make_shims_applied()
        duplicate = self.wine_entry("FL Studio 2025.desktop", "FL Studio 2025.lnk")
        folder = self.wine_entry("More....desktop", "More....lnk")

        result = self.engine("apply", "fl-studio")
        self.assertEqual(result.returncode, 0, result.stderr)

        entry = self.desktop_entry().read_text()
        self.assertIn(f"Exec={ENGINE} launch fl-studio", entry)
        self.assertIn("StartupWMClass=fl64.exe", entry)
        self.assertFalse(duplicate.exists(), "wine's FL entry must go")
        self.assertTrue(folder.exists(), "wine's folder link is not our entry")
        self.assertNotIn("WINETRICKS", self.wine_log.read_text() if self.wine_log.exists() else "")

    def test_apply_is_idempotent(self):
        self.install(FL_25)
        self.make_shims_applied()
        self.engine("apply", "fl-studio")
        second = self.engine("apply", "fl-studio")
        self.assertEqual(second.returncode, 0)
        self.assertIn("all shims already applied", second.stderr)
        self.assertNotIn("missing:", self.engine("status", "fl-studio").stdout)

    def test_apply_refuses_a_build_this_wine_cannot_run(self):
        self.install(FL_26)
        self.make_shims_applied(FL_26)
        result = self.engine("apply", "fl-studio")
        self.assertEqual(result.returncode, 1)
        self.assertIn("60273", result.stderr)
        self.assertFalse(self.desktop_entry().exists(), "nothing should be changed")

    def test_apply_refuses_while_the_app_is_running(self):
        self.install(FL_25)
        # No shims applied: corefonts is missing, so apply would edit the prefix.
        running = subprocess.Popen(["bash", "-c", "exec -a FL64.exe sleep 30"])
        self.addCleanup(running.kill)
        try:
            info = self.fields()
            if info["running"] != "1":
                self.skipTest("pgrep cannot see a renamed process here")
            result = self.engine("apply", "fl-studio")
            self.assertEqual(result.returncode, 1)
            self.assertIn("close FL Studio", result.stderr)
        finally:
            running.kill()
            running.wait()


class LaunchGateTests(EngineFixture):
    def test_blocked_build_warns_then_starts(self):
        self.install(FL_26)
        result = self.engine("launch", "fl-studio")
        self.assertEqual(result.returncode, 0)
        self.assertIn("60273", result.stderr)
        self.assertIn("WOULD-RUN", self.wine_log.read_text())

    def test_supported_build_starts_silently(self):
        self.install(FL_25)
        result = self.engine("launch", "fl-studio")
        self.assertEqual(result.returncode, 0)
        self.assertNotIn("WARNING", result.stderr)
        self.assertIn("WOULD-RUN", self.wine_log.read_text())

    def test_not_installed_does_not_start_wine(self):
        result = self.engine("launch", "fl-studio")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.wine_log.exists())


class ProfileDataTests(unittest.TestCase):
    """The FL Studio entry in the database, independent of the engine code."""

    def setUp(self):
        self.text = PROFILE.read_text()

    def test_points_at_the_known_good_build(self):
        self.assertIn(f'APP_RECOMMENDED="{FL_25}"', self.text)

    def test_declares_the_certificate_rule(self):
        self.assertIn('"26.1.4|11.21|', self.text)
        self.assertIn("60273", self.text)

    def test_declares_the_shims_fl_needs(self):
        for shim in ("corefonts", "dxvk", "fl-midi-inputs", "gated-launcher"):
            self.assertIn(shim, self.text)

    def test_profiles_live_outside_the_engine(self):
        self.assertEqual(PROFILE.parent, APPCOMPAT)
        self.assertTrue(any(APPCOMPAT.glob("*.profile")))


class SetupWiringTests(unittest.TestCase):
    """fl-studio-setup installs; it must not carry its own compatibility policy."""

    def setUp(self):
        self.source = SETUP.read_text()

    def body(self, name):
        start = self.source.index(f"{name}() {{")
        remainder = self.source[start + 1:]
        return remainder[:remainder.index("\n}\n")]

    def test_checks_the_requested_version_before_downloading(self):
        install = self.body("do_install")
        self.assertIn('require_runnable_version "$FL_STUDIO_VERSION"', install)
        self.assertLess(install.index("require_runnable_version"),
                        install.index("download_installer"))

    def test_delegates_status_repair_and_launch(self):
        self.assertIn('"$APPCOMPAT" status', self.body("do_status"))
        self.assertIn('apply "$APP_ID"', self.body("do_repair"))
        self.assertIn('"$APPCOMPAT" launch', self.body("do_launch"))

    def test_no_hardcoded_version_or_shim_names(self):
        self.assertNotIn(FL_25, self.source)
        for shim in ("corefonts", "dxvk", "PipeWire"):
            self.assertNotIn(shim, self.source)


if __name__ == "__main__":
    unittest.main()
