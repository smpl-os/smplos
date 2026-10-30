#!/bin/bash
# Retain the fleet migration name without removing intentional package pins.
set -euo pipefail
echo "  Preserving pacman IgnorePkg/IgnoreGroup; Update OS validates their dependency closure."
