#!/bin/bash
# SMPLOS_UPDATE_PRIORITY=core
# Install the local-VFS launch contract without discarding current history.
set -uo pipefail

REPO="${SMPLOS_REPO:-${SMPLOS_PATH:-$HOME/.local/share/smplos}/repo}"
DIR="$REPO/src/shared/pkgbuilds/dunst-smplos"
source "$REPO/src/shared/lib/smplos-pkgbuild.sh" || exit 1

required=$(smplos_pkgbuild_version "$DIR") || exit 1
if [[ "$(smplos_pkg_version dunst-smplos)" != "$required" ]]; then
    smplos_pkgbuild_install "$DIR" --ask 4 || {
        status=$?
        echo "  WARNING: Dunst local-VFS repair could not be installed; deferred."
        [[ $status -ne 75 ]] || exit 75
        echo "  ERROR: Dunst local-VFS repair failed; retry Update OS."
        exit "$status"
    }
fi
[[ "$(smplos_pkg_version dunst-smplos)" == "$required" ]] || {
    echo "  ERROR: Dunst local-VFS repair was not installed; retry Update OS."
    exit 1
}
echo "  Dunst local-VFS repair installed; the next desktop login activates it without changing history."
