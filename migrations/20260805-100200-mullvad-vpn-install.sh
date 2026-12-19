#!/bin/bash
# SMPLOS_UPDATE_PRIORITY=optional
set -uo pipefail

if pacman -Q mullvad-vpn-bin &>/dev/null; then
    echo "  mullvad-vpn-bin already installed — nothing to do"
    exit 0
fi

if ! pacman -Si mullvad-vpn-bin >/dev/null 2>&1; then
    echo "  WARNING: mullvad-vpn-bin has no verified binary in a configured repository; deferred."
    echo "  Install an explicitly reviewed prebuilt package manually if desired."
    exit 75
fi

if ! sudo pacman -S --needed --noconfirm mullvad-vpn-bin; then
    echo "  ERROR: repository installation of mullvad-vpn-bin failed; retry Update OS."
    exit 1
fi
pacman -Q mullvad-vpn-bin >/dev/null 2>&1 || exit 1
echo "  Installed $(pacman -Q mullvad-vpn-bin | awk '{print $1" "$2}')"
