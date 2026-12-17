"""The package and repository run the same synthetic notification bridge tests."""

import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

path = Path(__file__).resolve().parents[1] / "src/shared/pkgbuilds/dunst-smplos/test_activation.py"
spec = importlib.util.spec_from_file_location("dunst_activation_tests", path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
HelperTests = module.HelperTests
PrivateBusTests = module.PrivateBusTests
LuaTests = module.LuaTests
NativeTests = module.NativeTests


class DeliveryTests(unittest.TestCase):
    def test_offline_recipe_and_no_install_restart_hook(self):
        shared = path.parents[2]
        self.assertIn("dunst-smplos", (shared / "packages-aur.txt").read_text())
        self.assertNotRegex((shared / "packages.txt").read_text(), r"(?m)^\s*dunst\s*$")
        self.assertIn("dunst-smplos", (shared / "update-policy/os-suite-packages.txt").read_text())
        recipe = (path.parent / "PKGBUILD").read_text()
        self.assertNotIn("'SKIP'", recipe)
        self.assertNotRegex(recipe, r"(?m)^\s*install=")
        self.assertIn("SMPLOS_DUNST_SOURCE=", recipe)

    def test_dunst_local_files_bypass_gvfs_for_every_launch_path(self):
        root = path.parents[4]
        recipe = (path.parent / "PKGBUILD").read_text()
        unit = (path.parent / "dunst.service").read_text()
        autostart_conf = (
            root / "src/compositors/hyprland/hypr/autostart.conf"
        ).read_text()
        autostart_lua = (
            root / "src/compositors/hyprland/hypr/autostart.lua"
        ).read_text()
        self.assertIn("pkgrel=3", recipe)
        self.assertIn("install -Dm644 \"$srcdir/dunst.service\"", recipe)
        self.assertIn("Environment=GIO_USE_VFS=local", unit)
        self.assertIn("env GIO_USE_VFS=local dunst", autostart_conf)
        self.assertIn("env GIO_USE_VFS=local dunst", autostart_lua)

    def test_local_vfs_migration_installs_without_restarting_or_clearing_history(self):
        repo = path.parents[4]
        script = repo / "migrations/20261202-090000-dunst-local-vfs.sh"
        text = script.read_text()
        self.assertIn("SMPLOS_UPDATE_PRIORITY=core", text)
        self.assertNotRegex(text, r"\b(kill|pkill|killall|dunstctl|hyprctl|systemctl|pkexec|sudo)\b")
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            lib = root / "src/shared/lib/smplos-pkgbuild.sh"
            lib.parent.mkdir(parents=True)
            lib.write_text(
                'smplos_pkgbuild_version() { printf "1.13.2-3\\n"; }\n'
                'smplos_pkg_version() { printf "%s\\n" "$CURRENT_VERSION"; }\n'
                'smplos_pkgbuild_install() { CURRENT_VERSION=1.13.2-3; }\n')
            result = subprocess.run(
                ["/bin/bash", str(script)], text=True, capture_output=True, timeout=5,
                env={"PATH": temp, "SMPLOS_REPO": temp,
                     "CURRENT_VERSION": "1.13.2-2"})
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            self.assertIn("without changing history", result.stdout)

    def test_actual_migration_only_installs_or_reports_retryable_failure(self):
        repo = path.parents[4]
        script = repo / "migrations/20261028-080000-signal-notification-workspace.sh"
        text = script.read_text()
        self.assertNotRegex(text, r"\b(kill|pkill|killall|dunstctl|hyprctl|systemctl|pkexec|sudo)\b")
        for installed, fail, expected in (("", "0", 0), ("1.13.2-1", "0", 0), ("", "1", 1)):
            with self.subTest(installed=installed, fail=fail), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                lib = root / "src/shared/lib/smplos-pkgbuild.sh"
                lib.parent.mkdir(parents=True)
                lib.write_text(
                    'smplos_pkgbuild_version() { printf "1.13.2-1\\n"; }\n'
                    'smplos_pkg_version() { printf "%s\\n" "$CURRENT_VERSION"; }\n'
                    'smplos_pkgbuild_install() {\n'
                    '  [[ "$TEST_FAIL" == 0 ]] || return 1\n'
                    '  CURRENT_VERSION=1.13.2-1\n'
                    '}\n')
                result = subprocess.run(
                    ["/bin/bash", str(script)], text=True, capture_output=True, timeout=5,
                    env={"PATH": temp, "SMPLOS_REPO": temp,
                         "CURRENT_VERSION": installed, "TEST_FAIL": fail})
                self.assertEqual(expected, result.returncode, result.stdout + result.stderr)
                if expected:
                    self.assertIn("retry Update OS", result.stdout)
                else:
                    self.assertRegex(result.stdout, "NOT activated|no daemon restart")

    def test_dispatcher_repair_reenrolls_existing_machines_without_restarting_daemon(self):
        repo = path.parents[4]
        script = repo / "migrations/20261114-030000-signal-notification-dispatch.sh"
        self.assertIn("SMPLOS_UPDATE_PRIORITY=core", script.read_text())
        self.assertNotRegex(script.read_text(), r"\b(kill|pkill|killall|dunstctl|hyprctl|systemctl|pkexec|sudo)\b")
        for installed, fail, expected in (("", "0", 0), ("1.13.2-1", "0", 0),
                                         ("1.13.2-2", "0", 0), ("1.13.2-1", "1", 1)):
            with self.subTest(installed=installed, fail=fail), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                lib = root / "src/shared/lib/smplos-pkgbuild.sh"
                lib.parent.mkdir(parents=True)
                lib.write_text(
                    'smplos_pkgbuild_version() { printf "1.13.2-2\\n"; }\n'
                    'smplos_pkg_version() { printf "%s\\n" "$CURRENT_VERSION"; }\n'
                    'smplos_pkgbuild_install() {\n'
                    '  [[ "$TEST_FAIL" == 0 ]] || return 1\n'
                    '  CURRENT_VERSION=1.13.2-2\n'
                    '}\n')
                result = subprocess.run(
                    ["/bin/bash", str(script)], text=True, capture_output=True, timeout=5,
                    env={"PATH": temp, "SMPLOS_REPO": temp,
                         "CURRENT_VERSION": installed, "TEST_FAIL": fail})
                self.assertEqual(expected, result.returncode, result.stdout + result.stderr)
                self.assertIn("retry Update OS" if expected else "next click", result.stdout)
