from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
KB_SYNC = ROOT / "src/shared/bin/kb-sync"


class KeyboardLayoutSyncTests(unittest.TestCase):
    def test_preserves_configured_options_when_adding_layout_switching(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            config = root / "home/.config/hypr/input.conf"
            config.parent.mkdir(parents=True)
            config.write_text(
                "input {\n"
                "    kb_layout = us,ru\n"
                "    kb_variant = ,phonetic\n"
                "    kb_options = ctrl:nocaps,altwin:menu_win\n"
                "}\n"
            )
            calls = root / "calls"
            hyprctl = bin_dir / "hyprctl"
            hyprctl.write_text(
                "#!/bin/bash\n"
                "if [[ $1 == -j && $2 == devices ]]; then\n"
                "  echo '{\"keyboards\":[{\"name\":\"usb-keyboard\",\"main\":true,\"active_layout_index\":0}]}'\n"
                "elif [[ $1 == dispatch ]]; then\n"
                "  printf '%s\\n' \"$2\" > \"$CALLS\"\n"
                "elif [[ $1 == switchxkblayout ]]; then\n"
                "  exit 0\n"
                "fi\n"
            )
            hyprctl.chmod(0o755)
            jq = bin_dir / "jq"
            jq.write_text("#!/bin/sh\nif [ \"$1\" = -r ]; then echo usb-keyboard; else cat; fi\n")
            jq.chmod(0o755)
            result = subprocess.run(
                ["timeout", "3s", "bash", str(KB_SYNC)],
                env={
                    "HOME": str(root / "home"),
                    "WAYLAND_DISPLAY": "wayland-1",
                    "HYPRLAND_INSTANCE_SIGNATURE": "fixture",
                    "PATH": f"{bin_dir}:/usr/bin:/bin",
                    "CALLS": str(calls),
                    "XDG_RUNTIME_DIR": str(root / "runtime"),
                },
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 124)
            expression = calls.read_text()
            self.assertIn(
                "kb_options='ctrl:nocaps,altwin:menu_win,grp:alt_space_toggle'",
                expression,
            )

    def test_update_migrates_alt_shift_toggle_and_keeps_menu_win(self):
        script = (Path(__file__).resolve().parents[1] / "src/shared/bin/smplos-os-update").read_text()
        body = script.split("_merge_input_conf() {", 1)[1].split("\n    }\n", 1)[0]
        seds = [l.strip() for l in body.splitlines() if l.strip().startswith("sed -i")]
        self.assertEqual(len(seds), 2)
        with tempfile.TemporaryDirectory() as tmp:
            merged = Path(tmp) / "input.conf"
            merged.write_text("    kb_options = compose:caps,grp:alt_shift_toggle\n")
            for sed in seds:
                subprocess.run(["bash", "-c", sed], env={"merged": str(merged), "PATH": "/usr/bin:/bin"}, check=True)
            self.assertEqual(
                merged.read_text().strip(),
                "kb_options = compose:caps,grp:alt_space_toggle,altwin:menu_win",
            )

    def test_alt_shift_layout_binds_and_toggle_script(self):
        binds = (ROOT / "src/shared/configs/smplos/bindings.conf").read_text()
        for line in (
            "bindnd = ALT, SHIFT_L, Arm layout switch, exec, layout-toggle arm",
            "bindrndi = ALT, SHIFT_L, Switch keyboard layout, exec, layout-toggle fire",
            "bindrndi = ALT, ALT_L, Switch keyboard layout, exec, layout-toggle fire",
            "bindd = ALT, TAB, Cycle windows, exec, layout-toggle tab next",
            "bindd = ALT SHIFT, TAB, Cycle windows (reverse), exec, layout-toggle tab prev",
        ):
            self.assertIn(line, binds)
        script = ROOT / "src/shared/bin/layout-toggle"
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            log = Path(tmp) / "calls"
            for name in ("hyprctl", "bar-ctl"):
                stub = bin_dir / name
                stub.write_text(f'#!/bin/bash\necho "{name} $*" >> {log}\n')
                stub.chmod(0o755)
            env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "XDG_RUNTIME_DIR": tmp}

            def run(*args):
                subprocess.run([str(script), *args], env=env, check=True)

            run("fire")
            self.assertFalse(log.exists())
            run("arm"); run("fire"); run("fire")
            self.assertEqual(log.read_text().strip(), "hyprctl switchxkblayout all next")
            log.unlink()
            run("arm"); run("tab", "prev"); run("fire")
            self.assertEqual(log.read_text().strip(), "bar-ctl popup window-switcher prev")


if __name__ == "__main__":
    unittest.main()
