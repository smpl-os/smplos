# AppCompat profile: FL Studio (Image-Line)
#
# Read by smplos-appcompat. Everything below is data; only the shims that are
# truly FL-specific are functions, and they live at the end of this file.
#
# Session-level quirks that cannot be expressed as prefix shims live in the
# compositor config instead: FL maps a stray untitled 800x800 VCL surface, which
# hypr/windows.conf and niri/window-rules.kdl hide (migrations deliver the fix
# to existing installs).

APP_ID="fl-studio"
APP_NAME="FL Studio"
APP_VENDOR="Image-Line"
APP_PREFIX_NAME="flstudio"

APP_SEARCH_ROOTS=(
    "drive_c/Program Files/Image-Line"
    "drive_c/Program Files (x86)/Image-Line"
)
APP_EXES=(FL64.exe FL.exe)

# Menu entry. Wine's own entries for this app are replaced by a gated one.
APP_WM_CLASS="fl64.exe"
APP_CATEGORIES="Audio;Music;AudioVideo;"
APP_COMMENT="Digital Audio Workstation (via Wine)"
APP_MENU_PATTERN='FL(64)?\.exe|FL Studio [0-9]'

# Last build confirmed to install and run. Used in the "install instead" hint.
APP_RECOMMENDED="25.2.5.5319"

APP_WINE_MIN="9.0"

# FL Studio 26.1.4 replaced its code signature with PKCS#7 attributes in an
# order Wine re-encoded before verifying, so wintrust rejects the binary and the
# app exits (WineHQ bug 60273). Fixed upstream on 2026-10-19, after Wine 11.20
# was released, so 11.21 is the first release that can run those builds.
#
#   "<first app version>|<minimum wine>|<why>"
APP_WINE_RULES=(
    "26.1.4|11.21|its code signature is rejected at launch (WineHQ bug 60273)"
)

# corefonts  FL's VCL dialogs and plugin UIs draw with MS core fonts
# dxvk       FLEX and FL's D3D9 UI need DXVK; wined3d leaves FLEX blank
# fl-midi-*  PipeWire's ALSA ports appear as MIDI inputs that cannot be opened
# launcher   menu entry that asks the version gate before starting FL
APP_SHIMS=(corefonts dxvk fl-midi-inputs gated-launcher)

# --- FL-specific shim -------------------------------------------------------
#
# FL lists PipeWire's internal ALSA-sequencer ports ("PipeWire-System - input",
# "PipeWire-RT-Event - input") as MIDI inputs. Wine's ALSA MIDI backend
# enumerates them but cannot subscribe to them (they belong to the PipeWire
# daemon and are not openable by other clients), so FL pops "The driver was not
# enabled" on every launch. Mark them disabled up front; a real MIDI keyboard
# still appears as its own port and enables fine.
shim_fl_midi_inputs() {
    local prefix="$1" version="$2" exe found dev majors=()

    # Every build actually present in the prefix, not just the one detected.
    while read -r exe; do
        [[ -n "$exe" ]] || continue
        found="$(app_exe_version "$exe" || true)"
        [[ -n "$found" ]] && majors+=("FL Studio ${found%%.*}")
    done < <(app_exes "$prefix")
    [[ ${#majors[@]} -gt 0 ]] || majors=("FL Studio ${version%%.*}")

    while read -r found; do
        [[ -n "$found" ]] || continue
        for dev in "PipeWire-System - input" "PipeWire-RT-Event - input"; do
            WINEPREFIX="$prefix" WINEARCH=win64 WINE_DISABLE_WAYLAND=1 \
                WINEDLLOVERRIDES="mscoree=d;mshtml=d" \
                wine reg add "HKCU\\Software\\Image-Line\\${found}\\Devices\\MIDI input\\${dev}" \
                /v Enabled /d 0 /f >/dev/null 2>&1 || true
        done
    done < <(printf '%s\n' "${majors[@]}" | sort -u)

    # `wine reg add` returns before wineserver persists user.reg; stop it so a
    # status check right after sees the change. FL is closed (apply checks).
    WINEPREFIX="$prefix" wineserver -k 2>/dev/null || true
    log "disabled FL's unusable PipeWire MIDI inputs"
}

shim_fl_midi_inputs_applied() {
    local major="${2%%.*}" reg="$1/user.reg"
    [[ -f "$reg" ]] || return 1
    awk -v major="$major" '
        /^\[/ {
            block = ($0 ~ ("Image-Line.*FL Studio " major ".*MIDI input.*PipeWire-(System|RT-Event) - input"))
            if (block) blocks++
            next
        }
        block && /"Enabled"="0"/ { disabled++ }
        END { exit !(blocks >= 2 && disabled >= blocks) }
    ' "$reg"
}
