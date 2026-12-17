#!/bin/bash
# Migration: actually hide FL Studio's stray 800x800 Wine window.
#
# Context: hypr/windows.conf and hypr/windows.lua have shipped an `opacity 0`
#          windowrule for FL Studio's untitled 800x800 XWayland surface since
#          2026-10. It was emitted BEFORE the catch-all `class = .*` opacity
#          rule, and Hyprland applies the LAST matching rule, so the default
#          theme opacity immediately put the window back on screen. Users saw a
#          white 800x800 box floating over the arrangement, stealing focus and
#          eating clicks.
#
# Safety:  These files are user/Settings-owned. A file is only rewritten when
#          the old rule is present and the new one is not, a verified backup is
#          taken first, file mode is kept and symlinks are left alone.
#          Idempotent: a second run does nothing.
set -euo pipefail

python3 - <<'PY'
import os
import re
import stat
import tempfile
from pathlib import Path

CONF_OLD = (
    "# FL Studio spawns a blank 800x800 XWayland surface with no title — hide it\n"
    "windowrule = opacity 0.0 override 0.0 override, match:class ^(fl64\\.exe|FL64\\.exe)$, match:title ^$\n"
)
CONF_NEW = (
    "\n"
    "# FL Studio (Wine) maps a stray, untitled 800x800 VCL surface (\"TApplication\")\n"
    "# as a visible top-level window. It is not part of FL's UI, but it covers the\n"
    "# arrangement and steals focus/clicks. Hide it.\n"
    "# Last matching rule wins, so this must stay after the catch-all opacity\n"
    "# rules above — that is why it lives at the end of the file.\n"
    "windowrule = opacity 0.0 override 0.0 override, no_initial_focus on, no_focus on, "
    "match:class ^(?i)(fl64|fl)\\.exe$, match:title ^$\n"
)

LUA_OLD = re.compile(
    r"-- FL Studio spawns a blank 800x800 XWayland surface with no title — hide it\.\n"
    r"hl\.window_rule\(\{\n"
    r"\s*match = \{ class = \"\^\(fl64\\\\\.exe\|FL64\\\\\.exe\)\$\", title = \"\^\$\" \},\n"
    r"\s*opacity = \"0\.0 override 0\.0 override\",\n"
    r"\}\)\n"
)
LUA_NEW = (
    "\n"
    "-- FL Studio (Wine) maps a stray, untitled 800x800 VCL surface (\"TApplication\")\n"
    "-- as a visible top-level window. It is not part of FL's UI, but it covers the\n"
    "-- arrangement and steals focus/clicks. Hide it.\n"
    "-- Last matching rule wins, so this must stay after the catch-all opacity\n"
    "-- rules above — that is why it lives at the end of the file.\n"
    "hl.window_rule({\n"
    "    match = { class = \"^(?i)(fl64|fl)\\\\.exe$\", title = \"^$\" },\n"
    "    opacity = \"0.0 override 0.0 override\",\n"
    "    no_initial_focus = true,\n"
    "    no_focus = true,\n"
    "})\n"
)

NEW_MARKERS = ("no_focus on, match:class ^(?i)(fl64|fl)", "no_focus = true")


def write_verified(path, original, updated, suffix):
    before = path.stat()
    mode = stat.S_IMODE(before.st_mode)
    descriptor, backup = tempfile.mkstemp(prefix=path.name + suffix, dir=path.parent)
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(original)
        stream.flush()
        os.fchmod(stream.fileno(), mode)
        os.fsync(stream.fileno())
    if Path(backup).read_bytes() != original:
        raise SystemExit(f"ERROR: backup verification failed: {backup}")
    descriptor, temporary = tempfile.mkstemp(prefix=path.name + ".tmp.", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(updated)
            stream.flush()
            os.fchmod(stream.fileno(), mode)
            os.fsync(stream.fileno())
        if path.stat() != before or path.read_bytes() != original:
            raise SystemExit(f"ERROR: {path} changed during migration; not overwriting")
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)
    print(f"  {path.name}: FL Studio ghost-window rule fixed (backup: {backup})")


def fix_conf(path):
    text = path.read_text(encoding="utf-8", errors="surrogateescape")
    if CONF_OLD not in text:
        if NEW_MARKERS[0] in text:
            print(f"  {path.name}: already fixed, skipping")
        else:
            print(f"  {path.name}: no FL Studio ghost-window rule, skipping")
        return
    updated = text.replace(CONF_OLD, "")
    if not updated.endswith("\n"):
        updated += "\n"
    updated += CONF_NEW
    write_verified(path, text.encode("utf-8", errors="surrogateescape"),
                   updated.encode("utf-8", errors="surrogateescape"),
                   ".pre-fl-ghost-window.")


def fix_lua(path):
    text = path.read_text(encoding="utf-8", errors="surrogateescape")
    match = LUA_OLD.search(text)
    if match is None:
        if NEW_MARKERS[1] in text:
            print(f"  {path.name}: already fixed, skipping")
        else:
            print(f"  {path.name}: no FL Studio ghost-window rule, skipping")
        return
    updated = text[:match.start()] + text[match.end():]
    if not updated.endswith("\n"):
        updated += "\n"
    updated += LUA_NEW
    write_verified(path, text.encode("utf-8", errors="surrogateescape"),
                   updated.encode("utf-8", errors="surrogateescape"),
                   ".pre-fl-ghost-window.")


found = False
for name, handler in (("windows.lua", fix_lua), ("windows.conf", fix_conf)):
    path = Path.home() / ".config/hypr" / name
    if not path.exists():
        continue
    found = True
    if path.is_symlink():
        print(f"  WARNING: {path} is a symlink; not modifying it. Copy the FL Studio "
              f"ghost-window rule from the stock {name} by hand.")
        continue
    handler(path)
if not found:
    print("  No Hyprland windows config found, nothing to do")
PY

echo "  Log out and back in (or run 'hyprctl reload') to apply the window rule"
