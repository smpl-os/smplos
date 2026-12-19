#!/bin/bash
# Migration: seed the versioned user-settings store from the live input.conf
# Context: Update OS used to rewrite input.conf and wipe the user's keyboard layouts.
set -euo pipefail

tool="${SMPLOS_PATH:-/usr/local/bin}/smplos-user-settings"
[[ -x "$tool" ]] || tool="$(command -v smplos-user-settings || true)"
[[ -n "$tool" ]] || { echo "  smplos-user-settings not installed, skipping"; exit 0; }
python3 "$tool" capture
