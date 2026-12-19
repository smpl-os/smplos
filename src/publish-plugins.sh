#!/bin/bash
# Build the Hyprland plugins against the INSTALLED Hyprland and publish them to
# the `plugins` release, where `smplos-plugins sync` downloads them by ABI key.
# Run once per Hyprland series (e.g. host for 0.56, a container for 0.57).
# Needs base-devel, the hyprland headers and an authenticated gh.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export SMPLOS_PLUGIN_DIR="$tmp/out" SMPLOS_PLUGIN_URL=""
"$root/src/shared/bin/smplos-plugins" sync --src "$root/src/compositors/hyprland/plugins" --rebuild
cd "$tmp/out"
for so in *.so; do sha256sum "$so" | sed "s/  .*/  ${so%%.*}.so/" > "$so.sha256"; done
gh release view plugins -R smpl-os/smplos >/dev/null 2>&1 ||
    gh release create plugins -R smpl-os/smplos -t "Prebuilt Hyprland plugins" -n "ABI-keyed plugin binaries for Update OS."
gh release upload plugins -R smpl-os/smplos --clobber ./*
