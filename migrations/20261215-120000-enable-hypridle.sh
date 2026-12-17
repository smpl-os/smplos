#!/bin/bash
# Migration: make sure hypridle (lock / screen-off / suspend timers) is enabled
# Context: installed systems had hypridle.service disabled, so the machine never slept.
set -euo pipefail

command -v hypridle >/dev/null || { echo "  hypridle not installed, skipping"; exit 0; }
systemctl --user enable hypridle.service
systemctl --user is-active --quiet graphical-session.target \
    && { systemctl --user start hypridle.service || true; }
exit 0
