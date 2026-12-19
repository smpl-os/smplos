import calendar
import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "src/shared/bin"


class LockClockTests(unittest.TestCase):
    """The lock-screen clock hops between spots so no pixel stays lit for hours.

    hyprlock labels cannot move, so hyprlock.conf has one label per spot and
    smplos-lock-clock decides which of them shows the time. `date` is a stub
    that reports a chosen moment; hyprlock itself is never started.
    """

    SCRIPT = BIN / "smplos-lock-clock"
    CONF = ROOT / "src/compositors/hyprland/hypr/hyprlock.conf"
    NBSP = b"\xc2\xa0"
    DATE_STUB = textwrap.dedent("""\
        #!/bin/bash
        [[ -n $DATE_FAIL ]] && exit 1
        out=$(@REAL@ -d "@$FAKE_EPOCH" "$@") || exit 1
        [[ -n $TAMPER ]] && out=${out/October/'Oct&<>ober'}
        printf '%s\\n' "$out"
        """)
    # The widest time and date block hyprlock renders (JetBrainsMono 64 with an
    # 18 pt date) is 322 x 147 px; rounded up.
    BLOCK = (330, 150)
    SCREENS = ((1280, 720), (1366, 768), (1920, 1080), (2560, 1440), (3440, 1440), (3840, 2160))

    @staticmethod
    def utc(*moment):
        return calendar.timegm(moment)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.stubs = Path(self.temp.name)
        (self.stubs / "date").write_text(self.DATE_STUB.replace("@REAL@", shutil.which("date")))
        (self.stubs / "date").chmod(0o755)
        self.env = {k: v for k, v in os.environ.items() if k not in ("FAKE_EPOCH", "DATE_FAIL", "TAMPER")}
        self.env.update(PATH=f"{self.stubs}:{os.environ['PATH']}", TZ="UTC", LC_ALL="C")

    def run_script(self, *args, epoch=None, **env):
        env = dict(self.env, **env)
        if epoch is not None:
            env["FAKE_EPOCH"] = str(epoch)
        return subprocess.run([str(self.SCRIPT), *args], env=env, capture_output=True, timeout=30)

    @classmethod
    def parse_config(cls):
        variables, blocks, block = {}, [], None
        for number, raw in enumerate(cls.CONF.read_text().splitlines()):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.endswith("{"):
                block = {"kind": line[:-1].strip(), "line": number, "props": {}}
            elif line == "}":
                blocks.append(block)
                block = None
            else:
                key, _, value = (part.strip() for part in line.partition("="))
                if block is not None:
                    block["props"][key] = value
                elif key.startswith("$"):
                    variables[key[1:]] = (value, number)
        return variables, blocks

    def clock_labels(self):
        variables, blocks = self.parse_config()
        labels = [b for b in blocks if b["kind"] == "label" and "smplos-lock-clock" in b["props"].get("text", "")]
        self.assertTrue(labels, "hyprlock.conf has no clock labels")
        return variables, blocks, labels

    def spots(self, labels):
        found = []
        for label in labels:
            match = re.fullmatch(r"(-?[\d.]+)%, (-?[\d.]+)%", label["props"]["position"])
            self.assertIsNotNone(match, f"position must be in %: {label['props']['position']}")
            found.append((float(match[1]), float(match[2])))
        return found

    @staticmethod
    def shell_command(label, variables):
        """What hyprlock hands to /bin/sh: variables expanded, cmd[...] cut off at the first ]."""
        text = label["props"]["text"]
        for name, (value, _) in variables.items():
            text = text.replace(f"${name}", value)
        return text[text.index("]") + 1:]

    def test_helper_is_executable_bash(self):
        self.assertTrue(os.access(self.SCRIPT, os.X_OK))
        self.assertEqual(self.SCRIPT.read_text().splitlines()[0], "#!/bin/bash")

    def test_exactly_one_slot_shows_the_clock_and_it_hops_every_period(self):
        start = self.utc(2026, 10, 18, 12, 30, 0)
        for hop in range(12):
            for offset in (0, 5, 9):
                epoch = start + hop * 10 + offset
                with self.subTest(epoch=epoch):
                    shown = [slot for slot in range(6)
                             if self.run_script(str(slot), "6", "10", epoch=epoch).stdout != self.NBSP]
                    self.assertEqual(shown, [hop % 6])

    def test_the_visible_slot_prints_the_time_and_the_date(self):
        for moment, slot, hhmm, day in (
            ((2026, 10, 18, 12, 34, 56), 5, "12:34", "Sunday, October 18"),
            ((2027, 3, 5, 0, 7, 3), 0, "00:07", "Friday, March 05"),
        ):
            with self.subTest(moment=moment):
                result = self.run_script(str(slot), "6", "10", epoch=self.utc(*moment))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, f'{hhmm}\n<span size="18432">{day}</span>'.encode())
                self.assertEqual(result.stderr, b"")

    def test_hidden_slots_print_a_no_break_space_and_nothing_else(self):
        for slot in range(5):
            with self.subTest(slot=slot):
                result = self.run_script(str(slot), "6", "10", epoch=self.utc(2026, 10, 18, 12, 34, 56))
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, self.NBSP, b""))

    def test_markup_characters_in_the_date_are_escaped(self):
        result = self.run_script("5", "6", "10", epoch=self.utc(2026, 10, 18, 12, 34, 56), TAMPER="1")
        self.assertEqual(result.stdout, b'12:34\n<span size="18432">Sunday, Oct&amp;&lt;&gt;ober 18</span>')

    def test_bad_arguments_are_refused_without_printing_anything(self):
        for args in ([], ["0", "6"], ["0", "6", "10", "x"], ["abc", "6", "10"], ["0", "six", "10"],
                     ["0", "6", "ten"], ["6", "6", "10"], ["0", "0", "10"], ["0", "6", "0"],
                     ["-1", "6", "10"], ["0", "6", "-10"], ["1.5", "6", "10"], ["", "6", "10"],
                     ["0 ", "6", "10"], ["0", "6", "1234567890"]):
            with self.subTest(args=args):
                result = self.run_script(*args, epoch=self.utc(2026, 10, 18, 12, 34, 56))
                self.assertEqual((result.returncode, result.stdout), (2, b""))
                self.assertIn(b"usage:", result.stderr)

    def test_leading_zeros_are_decimal_not_octal(self):
        result = self.run_script("08", "09", "10", epoch=self.utc(2026, 10, 18, 12, 34, 56))
        self.assertEqual((result.returncode, result.stderr), (0, b""))

    def test_a_failing_date_fails_the_helper_so_the_config_hides_the_clock(self):
        result = self.run_script("0", "6", "10", epoch=self.utc(2026, 10, 18, 12, 34, 56), DATE_FAIL="1")
        self.assertEqual((result.returncode, result.stdout), (1, b""))

    def test_there_is_one_label_per_slot_in_clockwise_order(self):
        _, _, labels = self.clock_labels()
        pattern = re.compile(r"cmd\[update:\$clock_tick\] smplos-lock-clock (\d+) (\d+) \$clock_hop \|\| printf '\\302\\240'")
        slots, counts = [], set()
        for label in labels:
            match = pattern.fullmatch(label["props"]["text"])
            self.assertIsNotNone(match, label["props"]["text"])
            slots.append(int(match[1]))
            counts.add(int(match[2]))
        self.assertEqual(slots, list(range(len(labels))))
        self.assertEqual(counts, {len(labels)})

    def test_no_static_clock_is_left_next_to_the_moving_one(self):
        _, blocks = self.parse_config()
        for block in blocks:
            if block["kind"] == "label":
                self.assertNotIn("$TIME", block["props"].get("text", ""))

    def test_all_clock_labels_share_one_style(self):
        _, _, labels = self.clock_labels()
        styles = {tuple(sorted((k, v) for k, v in label["props"].items() if k not in ("text", "position")))
                  for label in labels}
        self.assertEqual(len(styles), 1, styles)

    def test_hop_and_tick_are_defined_first_and_fit_together(self):
        variables, _, labels = self.clock_labels()
        for name in ("clock_hop", "clock_tick"):
            self.assertLess(variables[name][1], min(label["line"] for label in labels), name)
        hop, tick = int(variables["clock_hop"][0]), int(variables["clock_tick"][0])
        self.assertGreaterEqual(tick, 1000, "every tick runs one command per label per monitor")
        self.assertEqual(hop * 1000 % tick, 0, "the clock must be able to hop on a tick")

    def test_every_spot_is_on_screen_and_clear_of_the_password_field(self):
        _, blocks, labels = self.clock_labels()
        field = next(b for b in blocks if b["kind"] == "input-field")["props"]
        fw, fh = (float(v) + 2 * float(field["outline_thickness"]) for v in field["size"].split(","))
        fx, fy = (float(v) for v in field["position"].split(","))
        bw, bh = self.BLOCK
        for width, height in self.SCREENS:
            for slot, (x, y) in enumerate(self.spots(labels)):
                cx, cy = x * width / 100, y * height / 100
                with self.subTest(screen=(width, height), slot=slot):
                    self.assertLessEqual(abs(cx) + bw / 2, width / 2)
                    self.assertLessEqual(abs(cy) + bh / 2, height / 2)
                    self.assertTrue(abs(cx - fx) >= (bw + fw) / 2 or abs(cy - fy) >= (bh + fh) / 2)

    def test_consecutive_spots_do_not_overlap_so_the_clock_really_moves(self):
        _, _, labels = self.clock_labels()
        spots = self.spots(labels)
        self.assertEqual(len(set(spots)), len(spots))
        bw, bh = self.BLOCK
        for width, height in self.SCREENS:
            scaled = [(x * width / 100, y * height / 100) for x, y in spots]
            for slot, (a, b) in enumerate(zip(scaled, scaled[1:] + scaled[:1])):
                with self.subTest(screen=(width, height), slot=slot):
                    self.assertTrue(abs(a[0] - b[0]) >= bw or abs(a[1] - b[1]) >= bh)

    def test_hyprlock_commands_show_the_clock_in_exactly_one_label(self):
        variables, _, labels = self.clock_labels()
        epoch = self.utc(2026, 10, 18, 12, 34, 56)
        env = dict(self.env, PATH=f"{self.stubs}:{BIN}:{os.environ['PATH']}", FAKE_EPOCH=str(epoch))
        results = [subprocess.run(["/bin/sh", "-c", self.shell_command(label, variables)],
                                  env=env, capture_output=True, timeout=30) for label in labels]
        self.assertEqual([r.returncode for r in results], [0] * len(labels))
        visible = (epoch // int(variables["clock_hop"][0])) % len(labels)
        self.assertEqual([r.stdout != self.NBSP for r in results], [i == visible for i in range(len(labels))])
        self.assertEqual(results[visible].stdout, b'12:34\n<span size="18432">Sunday, October 18</span>')

    def test_a_missing_helper_hides_the_clock_instead_of_breaking_the_lock_screen(self):
        variables, _, labels = self.clock_labels()
        env = dict(self.env, PATH=str(self.stubs))
        for label in labels:
            result = subprocess.run(["/bin/sh", "-c", self.shell_command(label, variables)],
                                    env=env, capture_output=True, timeout=30)
            self.assertEqual((result.returncode, result.stdout), (0, self.NBSP))


if __name__ == "__main__":
    unittest.main()
