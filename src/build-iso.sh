#!/bin/bash
#
# smplOS ISO Builder
# Builds the ISO in a clean Arch Linux container for reproducibility.
# Uses Podman (preferred, daemonless) or Docker as the container runtime.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
# ISOs, build caches and logs live in the main checkout so every worktree shares
# one known location (override with SMPLOS_OUTPUT_ROOT).
OUTPUT_ROOT="${SMPLOS_OUTPUT_ROOT:-$(dirname "$(git -C "$PROJECT_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")}"
[[ -d "$OUTPUT_ROOT" && "$OUTPUT_ROOT" != "." ]] || OUTPUT_ROOT="$PROJECT_ROOT"
source "$SCRIPT_DIR/shared/lib/smplos-app-bundle.sh"
source "$SCRIPT_DIR/shared/lib/smplos-release-package.sh"

# Build log directory (persists across runs for debugging)
LOG_DIR="$OUTPUT_ROOT/.cache/logs"
mkdir -p "$LOG_DIR"
BUILD_LOG="$LOG_DIR/build-$(date +%Y%m%d-%H%M%S).log"

# Tee all output (stdout + stderr) to the log file AND the terminal for the
# entire script lifetime.  Using exec here avoids the external pipe approach
# (./build-iso.sh | tee ...) which gets killed by SIGINT when you run any
# monitoring command in the same terminal session.
exec > >(tee -a "$BUILD_LOG") 2>&1

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step()  { echo -e "\n${BLUE}${BOLD}==>${NC}${BOLD} $*${NC}"; }
log_tip()   { echo -e "${CYAN}  Tip:${NC} $*"; }

# Build-stage tracking for the final summary
BUILD_START_TIME=$SECONDS
declare -a _STAGE_OK=()
declare -a _STAGE_WARN=()
declare -a _STAGE_FAIL=()
_stage_ok()   { _STAGE_OK+=("$*"); }
_stage_warn() { _STAGE_WARN+=("$*"); }
_stage_fail() { _STAGE_FAIL+=("$*"); }

# Print the final build summary (called on both success and failure)
print_build_summary() {
    local elapsed=$(( SECONDS - BUILD_START_TIME ))
    local mins=$(( elapsed / 60 )) secs=$(( elapsed % 60 ))
    echo ""
    echo -e "${BOLD}══════════════════════════════════════════${NC}"
    echo -e "${BOLD}  Build Summary${NC}"
    echo -e "${BOLD}══════════════════════════════════════════${NC}"
    local s
    for s in "${_STAGE_OK[@]+${_STAGE_OK[@]}}";   do echo -e "  ${GREEN}✓${NC}  $s"; done
    for s in "${_STAGE_WARN[@]+${_STAGE_WARN[@]}}"; do echo -e "  ${YELLOW}⚠${NC}  $s"; done
    for s in "${_STAGE_FAIL[@]+${_STAGE_FAIL[@]}}"; do echo -e "  ${RED}✗${NC}  $s"; done
    echo -e "  ${BLUE}⧗${NC}  Elapsed: ${mins}m ${secs}s"
    echo -e "  ${BLUE}📄${NC}  Log: $BUILD_LOG"
    echo -e "${BOLD}══════════════════════════════════════════${NC}"
    echo ""
}

# die with contextual help — always shows WHAT failed, WHY, and WHAT TO DO
#   die_help "What failed" "Likely cause" "How to fix it"
die_help() {
    local what="${1:-Build failed}" why="${2:-}" fix="${3:-}"
    _stage_fail "$what"
    echo ""
    echo -e "${RED}${BOLD}╔══ BUILD FAILED ══════════════════════════════════════╗${NC}"
    echo -e "${RED}${BOLD}  ✗ ${NC}${BOLD}${what}${NC}"
    if [[ -n "$why" ]]; then
        echo -e "${YELLOW}  ↳ Why:  ${NC}${why}"
    fi
    if [[ -n "$fix" ]]; then
        echo -e "${GREEN}  ↳ Fix:  ${NC}${fix}"
    fi
    echo -e "${BLUE}  ↳ Log:  ${NC}${BUILD_LOG}"
    echo -e "${RED}${BOLD}╚════════════════════════════════════════════════════╝${NC}"
    print_build_summary
    exit 1
}

# Legacy die — kept for caller compatibility; prefer die_help for new error sites
die() { die_help "$*" "" "Check the log for details: $BUILD_LOG"; }

###############################################################################
# Help
###############################################################################

show_help() {
    cat << 'EOF'
smplOS ISO Builder

Usage: build-iso.sh [EDITIONS...] [OPTIONS]

Editions (stackable):
    -p, --productivity      Office & workflow (LibreOffice, KeePassXC, etc.)
    -c, --creators          Design & media (OBS, Kdenlive, GIMP)
    -m, --communication     Chat & calls (Discord, Signal, Slack, etc.)
    -d, --development       Developer tools (LazyVim, lazygit)
    -a, --ai                AI tools (ollama, etc.)
    --all                   All editions (equivalent to -p -c -m -d -a)
    --kiosk                 Minimal Brave-only kiosk flavor (Ethernet, auto-updates,
                            idle suspend, USB video via Brave); ignores editions

Options:
    --compositor NAME       Compositor to build (hyprland, dwm) [default: hyprland]
    -r, --release           Release build: max xz compression (slow, smallest ISO)
    -n, --no-cache          Force fresh package downloads
    -v, --verbose           Verbose output
    --skip-aur              Skip AUR packages (faster, no Rust compilation)
    --skip-flatpak          Skip Flatpak packages
    --skip-appimage         Skip AppImages
    --clean-apps            Wipe app build cache before compiling (full rebuild)
    --download-apps         Download app binaries from GitHub releases (default)
    --build-apps            Fetch native app releases via build-apps.sh
    --publish-plugins       After a successful build, upload the ABI-matched
                            compositor plugin(s) to their GitHub release so the
                            fleet installs them on the next update (needs gh auth)
    -h, --help              Show this help

Examples:
    ./build-iso.sh                        # Base build (downloads apps from GitHub)
    ./build-iso.sh -p                     # Productivity edition
    ./build-iso.sh --all                  # All editions
    ./build-iso.sh --all --skip-aur       # All editions, skip AUR
    ./build-iso.sh --release              # Max compression for release
    ./build-iso.sh --build-apps           # Fetch native apps through build-apps.sh
EOF
}

###############################################################################
# Arguments
###############################################################################

COMPOSITOR="hyprland"
EDITIONS=""
RELEASE=""
NO_CACHE=""
VERBOSE=""
SKIP_AUR=""
SKIP_FLATPAK=""
SKIP_APPIMAGE=""
CLEAN_APPS=""
DOWNLOAD_APPS="1"   # Default: download pre-built binaries from GitHub releases
KIOSK=""
PUBLISH_PLUGINS="" # Opt-in: publish compositor plugin .so to its release after build

parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            -p|--productivity)  EDITIONS="${EDITIONS:+$EDITIONS,}productivity"; shift ;;
            -c|--creators)      EDITIONS="${EDITIONS:+$EDITIONS,}creators"; shift ;;
            -m|--communication) EDITIONS="${EDITIONS:+$EDITIONS,}communication"; shift ;;
            -d|--development)   EDITIONS="${EDITIONS:+$EDITIONS,}development"; shift ;;
            -a|--ai)            EDITIONS="${EDITIONS:+$EDITIONS,}ai"; shift ;;
            --all)              EDITIONS="productivity,creators,communication,development,ai"; shift ;;
            --kiosk)            KIOSK="1"; EDITIONS=""; shift ;;
            --compositor)       COMPOSITOR="$2"; shift 2 ;;
            -r|--release)       RELEASE="1"; shift ;;
            -n|--no-cache)      NO_CACHE="1"; shift ;;
            -v|--verbose)       VERBOSE="1"; shift ;;
            --skip-aur)         SKIP_AUR="1"; shift ;;
            --skip-flatpak)     SKIP_FLATPAK="1"; shift ;;
            --skip-appimage)    SKIP_APPIMAGE="1"; shift ;;
            --clean-apps)       CLEAN_APPS="1"; shift ;;
            --download-apps)    DOWNLOAD_APPS="1"; shift ;;
            --build-apps)       DOWNLOAD_APPS=""; shift ;;
            --publish-plugins)  PUBLISH_PLUGINS="1"; shift ;;
            -h|--help)          show_help; exit 0 ;;
            *) die "Unknown option: $1 (see --help)" ;;
        esac
    done
}

###############################################################################
# Container Runtime Detection
###############################################################################

# Container command -- set by detect_runtime()
CTR=""

detect_runtime() {
    if command -v podman &>/dev/null; then
        # mkarchiso needs real root (loop devices, mount, mksquashfs).
        # Rootless podman --privileged only grants unprivileged-user caps,
        # which is not enough.  So we need sudo for the actual container runs,
        # but podman itself needs no daemon or background service.
        CTR="sudo podman"
        log_info "Container runtime: Podman ($(podman --version 2>/dev/null | head -1))"

        # Podman 6.x tightened its native-overlay checks and now refuses to
        # start on ext4/ext2 backings unless fuse-overlayfs is available as a
        # userspace fallback.  Detect that here and auto-install rather than
        # dying deep inside "podman pull" with a cryptic backing-filesystem
        # error.
        if ! sudo podman info &>/dev/null; then
            local podman_err
            podman_err=$(sudo podman info 2>&1 || true)
            if echo "$podman_err" | grep -q "overlay.*not supported\|backing file system is unsupported"; then
                log_warn "Podman cannot use native overlay on this filesystem"
                if ! command -v fuse-overlayfs &>/dev/null; then
                    local distro
                    distro=$(detect_distro)
                    log_info "Installing fuse-overlayfs (userspace overlay fallback)"
                    case "$distro" in
                        arch|endeavouros|manjaro|garuda|cachyos|smplos)
                            sudo pacman -S --noconfirm --needed fuse-overlayfs ;;
                        ubuntu|debian|pop|linuxmint|zorin)
                            sudo apt-get install -y fuse-overlayfs ;;
                        fedora|nobara)
                            sudo dnf install -y fuse-overlayfs ;;
                        opensuse*|sles)
                            sudo zypper install -y fuse-overlayfs ;;
                        void)
                            sudo xbps-install -y fuse-overlayfs ;;
                        *)
                            die_help \
                                "Podman refuses to use overlay on this filesystem and fuse-overlayfs is not installed" \
                                "Podman 6.x rejects native overlay on ext2/3/4 without a userspace fallback" \
                                "Install fuse-overlayfs manually for your distro, then re-run the build"
                            ;;
                    esac
                fi
                # Re-verify
                if ! sudo podman info &>/dev/null; then
                    die_help \
                        "Podman still cannot initialise storage after installing fuse-overlayfs" \
                        "$(sudo podman info 2>&1 | tail -3 | tr '\n' ' ')" \
                        "Inspect: sudo podman info | head -30 — you may need to edit /etc/containers/storage.conf"
                fi
                log_info "Podman storage OK (using fuse-overlayfs fallback)"
            fi
        fi
    elif command -v docker &>/dev/null; then
        CTR="docker"
        # Docker needs its daemon running and the user in the docker group
        if ! docker info &>/dev/null 2>&1; then
            if sudo -n docker info &>/dev/null 2>&1; then
                CTR="sudo docker"
            else
                die "Docker daemon not running. Start it: sudo systemctl start docker"
            fi
        fi
        log_info "Container runtime: Docker ($(docker --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+' | head -1))"
        # Docker's daemon architecture needs SIGPIPE protection
        trap '' PIPE
    else
        return 1
    fi
}

install_runtime() {
    local distro="$1"
    log_step "Installing Podman"

    # fuse-overlayfs is needed when podman's native overlay driver rejects
    # the backing filesystem (podman 6.x has been stricter about ext4).
    case "$distro" in
        arch|endeavouros|manjaro|garuda|cachyos|smplos)
            sudo pacman -S --noconfirm --needed podman fuse-overlayfs
            ;;
        ubuntu|debian|pop|linuxmint|zorin)
            sudo apt-get update
            sudo apt-get install -y podman fuse-overlayfs
            ;;
        fedora|nobara)
            sudo dnf install -y podman fuse-overlayfs
            ;;
        opensuse*|sles)
            sudo zypper install -y podman fuse-overlayfs
            ;;
        void)
            sudo xbps-install -y podman fuse-overlayfs
            ;;
        *)
            die "Unknown distro '$distro'. Install podman manually: https://podman.io/docs/installation"
            ;;
    esac
}

###############################################################################
# Prerequisites
###############################################################################

detect_distro() {
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        echo "${ID:-unknown}"
    elif command -v lsb_release &>/dev/null; then
        lsb_release -si | tr '[:upper:]' '[:lower:]'
    else
        echo "unknown"
    fi
}

# Returns the distro ID to use for package manager detection.
# Falls back to ID_LIKE when the exact ID is not recognised.
resolve_distro() {
    local id="$1"
    case "$id" in
        arch|endeavouros|manjaro|garuda|cachyos|smplos|\
        ubuntu|debian|pop|linuxmint|zorin|\
        fedora|nobara|\
        opensuse*|sles|\
        void)
            echo "$id"
            return
            ;;
    esac
    # Unknown ID – try ID_LIKE
    if [[ -f /etc/os-release ]]; then
        local like
        like=$(. /etc/os-release; echo "${ID_LIKE:-}")
        # ID_LIKE can be a space-separated list; take the first token
        like=${like%% *}
        if [[ -n "$like" ]]; then
            echo "$like"
            return
        fi
    fi
    echo "$id"
}

check_prerequisites() {
    log_step "Checking prerequisites"
    local distro
    distro=$(detect_distro)
    log_info "Detected distro: $distro"

    # Container runtime installed?
    if ! detect_runtime; then
        log_warn "No container runtime found (podman or docker)"
        read -rp "Install Podman automatically? [Y/n] " answer
        if [[ "${answer,,}" != "n" ]]; then
            install_runtime "$(resolve_distro "$distro")"
            detect_runtime || die "Podman installation failed"
        else
            die "A container runtime is required. Install podman: https://podman.io/docs/installation"
        fi
    fi

    # Disk space check (need ~10GB)
    local free_gb
    free_gb=$(df --output=avail -BG "$PROJECT_ROOT" 2>/dev/null | tail -1 | tr -dc '0-9')
    if [[ -n "$free_gb" && "$free_gb" -lt 10 ]]; then
        log_warn "Low disk space: ${free_gb}GB free (10GB+ recommended)"
        read -rp "Continue anyway? [y/N] " answer
        [[ "${answer,,}" == "y" ]] || exit 1
    fi

    log_info "Prerequisites OK"

    # Pre-authenticate sudo so the password prompt happens here with context,
    # not mid-build with no explanation.  mkarchiso requires real root for
    # loop devices, mount, and mksquashfs -- rootless containers can't do that.
    if [[ "$CTR" == sudo* ]]; then
        log_info "sudo is required: mkarchiso needs root for loop devices and mounts"
        sudo -v || die "sudo authentication failed"
    fi
}

###############################################################################
# Build Custom Packages from local PKGBUILDs (src/shared/pkgbuilds/*)
###############################################################################

build_custom_packages() {
    local prebuilt_dir="$PROJECT_ROOT/build/prebuilt"
    local pkgbuild_dir="$SCRIPT_DIR/shared/pkgbuilds"
    mkdir -p "$prebuilt_dir"

    [[ -d "$pkgbuild_dir" ]] || return 0

    local need_build=()
    declare -A pkg_resolved_ver pkg_recipe_dir
    for dir in "$pkgbuild_dir"/*/; do
        [[ -f "$dir/PKGBUILD" ]] || continue
        local pkg
        pkg=$(basename "$dir")
        # A PENDING file parks a recipe whose source is not published yet.
        if [[ -f "$dir/PENDING" ]]; then
            log_info "Skipping custom package $pkg: $(head -1 "$dir/PENDING")"
            continue
        fi

        if [[ "$pkg" == control-surface ]]; then
            source "$SCRIPT_DIR/shared/lib/smplos-control-surface.sh"
            local metadata resolved="$PROJECT_ROOT/build/resolved-pkgbuilds/$pkg"
            local release_api=latest apps_marker="$PROJECT_ROOT/.cache/app-binaries/.smpl-apps-version"
            if [[ -s "$apps_marker" ]]; then
                local apps_tag
                apps_tag=$(cat "$apps_marker")
                [[ "$apps_tag" =~ ^v[0-9]+(\.[0-9]+)+$ ]] || {
                    echo "Invalid smpl-apps cache version: $apps_marker" >&2
                    return 1
                }
                release_api="tags/$apps_tag"
            fi
            metadata=$(mktemp /tmp/smplos-control-release.XXXXXX)
            if ! { curl -fsSL --connect-timeout 15 --max-time 30 \
                "https://api.github.com/repos/smpl-os/smpl-apps/releases/$release_api" -o "$metadata" &&
                smplos_control_surface_prepare "$dir" "$metadata" "$resolved"; }; then
                rm -f "$metadata"
                die_help "Cannot resolve latest control-surface release" \
                    "Release metadata or its matching SHA256 is unavailable" \
                    "Retry the build after the published release is complete"
                return 1
            fi
            rm -f "$metadata"
            dir="$resolved"
        fi
        pkg_recipe_dir[$pkg]="$dir"

        # Read the expected version from the resolved PKGBUILD.
        local pkgver pkgrel
        pkgver=$(grep -E '^pkgver=' "$dir/PKGBUILD" | head -1 | cut -d= -f2 | tr -d '"'"'"' ' || true)
        pkgrel=$(grep -E '^pkgrel=' "$dir/PKGBUILD" | head -1 | cut -d= -f2 | tr -d '"'"'"' ' || true)

        # If the PKGBUILD defines _gh_owner/_gh_repo, query GitHub for the
        # latest release so we always build the newest version automatically.
        local gh_owner gh_repo release_json=""
        gh_owner=$(grep -E '^_gh_owner=' "$dir/PKGBUILD" | head -1 | cut -d= -f2 | tr -d '"'"'"' ' || true)
        gh_repo=$(grep -E '^_gh_repo=' "$dir/PKGBUILD" | head -1 | cut -d= -f2 | tr -d '"'"'"' ' || true)
        if [[ -n "$gh_owner" && -n "$gh_repo" ]]; then
            local latest
            release_json=$(curl -fsSL "https://api.github.com/repos/${gh_owner}/${gh_repo}/releases/latest" 2>/dev/null || true)
            [[ -n "$release_json" ]] && release_json=$(_gh_release_with_package "${gh_owner}/${gh_repo}" "$release_json")
            latest=$(grep -oP '"tag_name"\s*:\s*"\Kv?[^"]+' <<< "$release_json" | sed 's/^v//' || true)
            if [[ -n "$latest" && "$latest" != "$pkgver" ]]; then
                log_info "GitHub has $pkg $latest (PKGBUILD says $pkgver) — will rebuild"
                pkgver="$latest"
            fi
        fi

        if [[ -n "$pkgver" && -n "$pkgrel" ]] && \
           ls "$prebuilt_dir"/${pkg}-${pkgver}-${pkgrel}-*.pkg.tar.* &>/dev/null 2>&1; then
            log_info "Found prebuilt custom package: $pkg ($pkgver-$pkgrel)"
            if [[ "$pkg" == nemo-smpl ]]; then
                smplos_nemo_package_valid "$prebuilt_dir/$pkg-$pkgver-$pkgrel-x86_64.pkg.tar.zst" "$pkgver" ||
                    die "nemo-smpl: invalid cached package; rerun prebuilt app download before building"
            fi
        else
            # Try to download a pre-built .pkg.tar.zst from the GitHub release
            # before falling back to a slow container build from source.
            local _downloaded=false
            if [[ -n "${gh_owner:-}" && -n "${gh_repo:-}" && -n "$pkgver" ]]; then
                local _pkg_asset_url
                _pkg_asset_url=$(grep -oP '"browser_download_url"\s*:\s*"\K[^"]*'"${pkg}"'-[^"]*x86_64\.pkg\.tar\.zst' <<< "$release_json" \
                    | head -1 || true)
                if [[ -n "$_pkg_asset_url" ]]; then
                    log_info "Downloading prebuilt $pkg $pkgver from GitHub release..."
                    local _pkg_filename _pkg_staged
                    _pkg_filename=$(basename "$_pkg_asset_url")
                    _pkg_staged=$(mktemp "$prebuilt_dir/.package-download.XXXXXX")
                    if curl -fSL --connect-timeout 30 --retry 3 \
                        "$_pkg_asset_url" -o "$_pkg_staged"; then
                        if [[ "$pkg" == nemo-smpl ]] &&
                            ! { smplos_verify_release_checksum "$_pkg_staged" "$_pkg_asset_url" "$release_json" &&
                                smplos_nemo_package_valid "$_pkg_staged" "$pkgver"; }; then
                            rm -f "$_pkg_staged"
                            die "nemo-smpl: invalid release package; prior cache retained"
                        fi
                        mv -f "$_pkg_staged" "$prebuilt_dir/$_pkg_filename"
                        log_info "Downloaded $pkg $pkgver prebuilt package"
                        _downloaded=true
                    else
                        rm -f "$_pkg_staged"
                        log_warn "$pkg: download failed, will build from source"
                    fi
                fi
            fi
            if ! $_downloaded; then
                # Keep prior archives until a replacement succeeds; the builder
                # selects the newest package using pacman's version ordering.
                need_build+=("$pkg")
            fi
        fi
        pkg_resolved_ver[$pkg]="$pkgver"
    done

    [[ ${#need_build[@]} -eq 0 ]] && return 0

    log_step "Building custom packages: ${need_build[*]}"
    log_info "These are smplOS-specific packages built from local PKGBUILDs (src/shared/pkgbuilds/)"

    for pkg in "${need_build[@]}"; do
        local pkgver_override="${pkg_resolved_ver[$pkg]}"
        log_info "Building $pkg (locked to v${pkgver_override})..."
        $CTR run --rm \
            --network=host \
            -e "PKGVER_OVERRIDE=${pkgver_override}" \
            -v "${pkg_recipe_dir[$pkg]}:/build/pkg:ro" \
            -v "$prebuilt_dir:/output" \
            archlinux:latest bash -c "
                set -e
                retry() {
                    local n=0
                    while true; do
                        \"\$@\" && return 0
                        ((n++))
                        [[ \$n -ge 3 ]] && { echo \"FAILED after 3 tries: \$*\"; return 1; }
                        echo \"RETRY \$n/3: \$*\"
                        sleep \$((n * 5))
                    done
                }
                retry pacman -Syu --noconfirm
                retry pacman -S --noconfirm --needed base-devel git
                useradd -m builder
                echo 'builder ALL=(ALL) NOPASSWD: ALL' >> /etc/sudoers
                cp -r /build/pkg /home/builder/$pkg
                chown -R builder:builder /home/builder/$pkg
                cd /home/builder/$pkg
                sudo -u builder makepkg -s --noconfirm
                cp *.pkg.tar.* /output/
                echo \"==> $pkg done\"
            " || die_help \
                "Custom package build failed: $pkg" \
                "makepkg error inside the build container (see output above for details)" \
                "Common causes:\n    - Network error downloading the package source (check connectivity and retry)\n    - Broken upstream source URL (check the PKGBUILD in src/shared/pkgbuilds/$pkg/)\n    - Disk full (need 10 GB+ free)\n  Re-run:  ./build-iso.sh          (cached packages are reused)\n  Skip:    ./build-iso.sh --skip-aur  (skips custom + AUR packages)"
    done
    _stage_ok "Custom packages built: ${need_build[*]}"
    log_info "Custom packages saved to: $prebuilt_dir"
}

###############################################################################
# Build Missing AUR Packages (with retries and proper DNS)
###############################################################################

# Print the current AUR version (pkgver-pkgrel) of a package; fails if unknown.
aur_package_version() {
    local json version
    json=$(curl -fsS --max-time 20 "https://aur.archlinux.org/rpc/v5/info?arg%5B%5D=$1") || return 1
    version=$(sed -n 's/.*"Version":"\([^"]*\)".*/\1/p' <<< "$json")
    [[ "$version" =~ ^[0-9A-Za-z._:+~-]+$ ]] || return 1
    printf '%s\n' "$version"
}

# A cached build is reused only if it matches the current AUR version; if the
# AUR cannot be queried, any cached build is accepted.
aur_prebuilt_current() {
    local directory="$1" package="$2" version
    # Packages with a pinned local recipe are built by build_custom_packages;
    # never replace them with a newer AUR build.
    if [[ -f "$SCRIPT_DIR/shared/pkgbuilds/$package/PKGBUILD" ]]; then
        compgen -G "$directory/$package-*.pkg.tar.*" >/dev/null
        return
    fi
    version=$(aur_package_version "$package") || version=""
    if [[ -z "$version" ]]; then
        log_warn "Cannot query AUR version of $package; reusing any cached build"
        version='[0-9]*-*'
    fi
    compgen -G "$directory/$package-$version-*.pkg.tar.*" >/dev/null
}

build_missing_aur_packages() {
    local prebuilt_dir="$PROJECT_ROOT/build/prebuilt"
    mkdir -p "$prebuilt_dir"

    # Collect AUR package names from all package lists
    local aur_packages=()
    local aur_lists=("$SCRIPT_DIR/shared/packages-aur.txt" "$SCRIPT_DIR/compositors/${COMPOSITOR}/packages-aur.txt")
    [[ -n "$KIOSK" ]] && aur_lists=("$SCRIPT_DIR/kiosk/packages-aur.txt" "$SCRIPT_DIR/kiosk/packages-local.txt")
    for f in "${aur_lists[@]}"; do
        [[ -f "$f" ]] || continue
        while IFS= read -r line; do
            [[ "$line" =~ ^#.*$ || -z "$line" ]] && continue
            aur_packages+=("$line")
        done < "$f"
    done
    # Edition AUR extras (iterate all stacked editions)
    if [[ -n "${EDITIONS:-}" && -z "$KIOSK" ]]; then
        IFS=',' read -ra _eds <<< "$EDITIONS"
        for _ed in "${_eds[@]}"; do
            local _aur_file="$SCRIPT_DIR/editions/${_ed}/packages-aur-extra.txt"
            [[ -f "$_aur_file" ]] || continue
            while IFS= read -r line; do
                [[ "$line" =~ ^#.*$ || -z "$line" ]] && continue
                aur_packages+=("$line")
            done < "$_aur_file"
        done
    fi
    [[ ${#aur_packages[@]} -eq 0 ]] && return 0

    # Check which need building
    local need_build=()
    for pkg in "${aur_packages[@]}"; do
        if ! aur_prebuilt_current "$prebuilt_dir" "$pkg"; then
            need_build+=("$pkg")
        else
            log_info "Found prebuilt: $pkg"
        fi
    done
    [[ ${#need_build[@]} -eq 0 ]] && { log_info "All AUR packages already built"; return 0; }

    log_step "Building AUR packages: ${need_build[*]}"

    # Detect if any package needs Rust (avoid installing rustup otherwise)
    local rust_line=""
    for pkg in "${need_build[@]}"; do
        case "$pkg" in *-rs|*-rust)
            rust_line="retry pacman -S --noconfirm --needed rustup && rustup default stable"
            break ;;
        esac
    done

    # Write package list to file (avoids shell quoting bugs in heredoc)
    local pkg_list_file
    pkg_list_file=$(mktemp)
    printf '%s\n' "${need_build[@]}" > "$pkg_list_file"

    $CTR run --rm \
        --network=host \
        -v "$prebuilt_dir:/output" \
        -v "$pkg_list_file:/tmp/packages.txt:ro" \
        archlinux:latest bash -c "
            set -e
            retry() {
                local n=0
                while true; do
                    \"\$@\" && return 0
                    ((n++))
                    [[ \$n -ge 3 ]] && { echo \"FAILED after 3 tries: \$*\"; return 1; }
                    echo \"RETRY \$n/3: \$*\"
                    sleep \$((n * 5))
                done
            }
            retry pacman -Syu --noconfirm
            retry pacman -S --noconfirm --needed base-devel git
            ${rust_line}
            useradd -m builder
            echo 'builder ALL=(ALL) NOPASSWD: ALL' >> /etc/sudoers
            cd /home/builder
            failed_pkgs=()
            while IFS= read -r pkg; do
                [[ -z \"\$pkg\" ]] && continue
                echo \"==> Building \$pkg...\"
                if ! retry sudo -u builder git clone \"https://aur.archlinux.org/\$pkg.git\"; then
                    echo \"WARN: \$pkg -- could not clone from AUR (network error or package not found)\"
                    echo \"      Check: https://aur.archlinux.org/packages/\$pkg\"
                    failed_pkgs+=(\"\$pkg (git clone failed)\")
                    continue
                fi
                cd \"\$pkg\"
                # Import any PGP keys required by the package
                if grep -q 'validpgpkeys' PKGBUILD; then
                    grep -A 20 'validpgpkeys=' PKGBUILD \
                        | grep -oP '[0-9A-F]{16,}' \
                        | while read -r key; do
                            echo \"==> Importing GPG key: \$key\"
                            sudo -u builder gpg --keyserver keyserver.ubuntu.com --recv-keys \"\$key\" 2>/dev/null \
                                || sudo -u builder gpg --keyserver keys.openpgp.org --recv-keys \"\$key\" 2>/dev/null \
                                || echo \"WARN: could not import key \$key\"
                        done
                fi
                if sudo -u builder makepkg -s --noconfirm 2>&1; then
                    cp *.pkg.tar.* /output/
                    echo \"==> \$pkg built OK\"
                else
                    exit_code=\$?
                    # Try to categorise the failure for a new user
                    if dmesg 2>/dev/null | tail -5 | grep -qi 'out of memory\|oom'; then
                        echo \"WARN: \$pkg -- build killed by OOM (out of memory). Try closing other apps.\"
                    elif grep -q 'curl: (22)\|HTTP error\|could not download' /tmp/\$pkg-build.log 2>/dev/null; then
                        echo \"WARN: \$pkg -- source download failed (HTTP error). Likely a temporary upstream outage.\"
                        echo \"      Retry the build in a few minutes.\"
                    elif grep -q 'error\[E' /tmp/\$pkg-build.log 2>/dev/null; then
                        echo \"WARN: \$pkg -- Rust COMPILE ERROR (not a mere warning). See output above.\"
                        echo \"      This is likely a smplOS bug — please report it at https://github.com/smpl-os\"
                    else
                        echo \"WARN: \$pkg -- makepkg failed (exit \$exit_code). See output above for the root cause.\"
                    fi
                    failed_pkgs+=(\"\$pkg (makepkg failed)\")
                fi
                cd ..
            done < /tmp/packages.txt
            if [ \${#failed_pkgs[@]} -gt 0 ]; then
                echo \"\"
                echo \"==> ⚠  The following AUR packages could not be built:\"
                for fp in \"\${failed_pkgs[@]}\"; do echo \"    • \$fp\"; done
                echo \"    The ISO will still be built — these packages just won't be included.\"
                echo \"    Re-run ./build-iso.sh to retry them (other packages are cached).\"
                echo \"\"
            fi
            echo '==> All AUR packages done!'
        " || die_help \
            "AUR package container crashed unexpectedly" \
            "The container itself failed (not just one package). This is unusual." \
            "Try: ./build-iso.sh --skip-aur  to skip AUR and build the ISO without those packages\n  Or:  ./build-iso.sh --no-cache  to force a fresh package download"

    rm -f "$pkg_list_file"
    _stage_ok "AUR packages processed"
    log_info "AUR packages saved to: $prebuilt_dir"
}

###############################################################################
# Download Pre-built App Binaries from GitHub Releases (with local cache)
###############################################################################

# Resolution order for each app repo (smpl-apps, st-smpl, nemo, micro):
#
#   1. Query GitHub API for the latest release tag.
#   2. If GitHub is reachable and the remote version is NEWER than the local
#      cache, download and update the cache.
#   3. If GitHub is unreachable or the cached version is already up-to-date,
#      use the cached binaries.
#   4. If nothing is cached either, fall back to build/prebuilt-apps/ where
#      the user can manually drop pre-built binaries (offline / air-gapped).
#
# Cache layout:
#   build/prebuilt-apps/           ← manual / user-provided fallback (checked into git or
#                                    populated by hand before offline builds)
#   build/prebuilt/                ← pacman packages (nemo-smpl .pkg.tar.zst)
#   .cache/app-binaries/           ← auto-managed download cache (gitignored)
#   .cache/app-binaries/.smpl-apps-version   ← e.g. "v0.1.1"
#   .cache/app-binaries/.st-smpl-version     ← e.g. "v1.0.0"
#   .cache/app-binaries/.nemo-smpl-version   ← e.g. "v1.4.2"
#   .cache/app-binaries/.micro-smpl-version  ← e.g. "v2.0.15"

# Compare two semver tags (with optional leading 'v'). Returns 0 if $1 > $2.
_version_gt() {
    local a="${1#v}" b="${2#v}"
    [[ "$a" == "$b" ]] && return 1
    # Sort and check if a comes second (= greater)
    local highest
    highest=$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -1)
    [[ "$highest" == "$a" ]]
}

# Try to fetch JSON from GitHub API. Sets _gh_json and returns 0 on success.
_gh_api() {
    local url="$1"
    _gh_json=""
    _gh_json=$(curl -fsSL --connect-timeout 15 --max-time 30 "$url" 2>/dev/null) || return 1
    [[ -n "$_gh_json" ]]
}

# Newest release can be published before its CI assets exist; fall back to the
# newest stable release that carries a package. Prints the release JSON.
_gh_release_with_package() {
    local repo="$1" latest_json="$2"
    if grep -q "x86_64.pkg.tar.zst" <<< "$latest_json"; then
        printf '%s' "$latest_json"
        return 0
    fi
    local complete
    complete=$(curl -fsSL --connect-timeout 15 --max-time 30 \
        "https://api.github.com/repos/${repo}/releases?per_page=10" 2>/dev/null |
        python3 -c 'import json,sys
for r in json.load(sys.stdin):
    if not r.get("draft") and not r.get("prerelease") and any(a["name"].endswith("x86_64.pkg.tar.zst") for a in r.get("assets", [])):
        print(json.dumps(r)); break' 2>/dev/null || true)
    if [[ -n "$complete" ]]; then
        log_warn "$repo: latest release has no package assets; using newest complete release" >&2
        printf '%s' "$complete"
    else
        printf '%s' "$latest_json"
    fi
}

download_prebuilt_apps() {
    local cache_dir="$PROJECT_ROOT/.cache/app-binaries"
    local fallback_dir="$PROJECT_ROOT/build/prebuilt-apps"
    mkdir -p "$cache_dir"

    log_step "Resolving pre-built app binaries"

    # ── smpl-apps ────────────────────────────────────────────────────────────
    local cached_apps_ver="" remote_apps_ver="" need_apps_download=false
    local apps_ver_file="$cache_dir/.smpl-apps-version"

    # Read cached version
    [[ -f "$apps_ver_file" ]] && cached_apps_ver=$(cat "$apps_ver_file")

    # Query GitHub
    if _gh_api "https://api.github.com/repos/smpl-os/smpl-apps/releases/latest"; then
        remote_apps_ver=$(echo "$_gh_json" | grep -oP '"tag_name"\s*:\s*"\K[^"]+' || true)

        if [[ -n "$remote_apps_ver" ]]; then
            if [[ -z "$cached_apps_ver" ]] || ! smplos_app_bundle_valid "$cache_dir"; then
                log_info "smpl-apps: no local cache, will download $remote_apps_ver"
                need_apps_download=true
            elif _version_gt "$remote_apps_ver" "$cached_apps_ver"; then
                log_info "smpl-apps: newer release $remote_apps_ver (cached: $cached_apps_ver)"
                need_apps_download=true
            else
                log_info "smpl-apps: cache is up-to-date ($cached_apps_ver)"
            fi
        else
            log_warn "smpl-apps: could not parse remote tag"
        fi
    else
        log_warn "smpl-apps: GitHub unreachable, using cached/fallback binaries"
    fi

    if $need_apps_download; then
        local tarball_url
        tarball_url=$(echo "$_gh_json" \
            | grep -oP '"browser_download_url"\s*:\s*"\K[^"]*smpl-apps-[^"]*x86_64\.tar\.gz' \
            | head -1 || true)
        if [[ -n "$tarball_url" ]]; then
            log_info "Downloading $tarball_url"
            if smplos_download_app_bundle "$tarball_url" "$cache_dir"; then
                echo "$remote_apps_ver" > "$apps_ver_file"
                log_info "smpl-apps $remote_apps_ver cached"
            else
                die "smpl-apps: release $remote_apps_ver is incomplete or could not be downloaded; refusing to build with stale apps"
            fi
        else
            die "smpl-apps: no tarball asset in release $remote_apps_ver"
        fi
    fi

    # Verify we have the apps (either from download or cache)
    local have_apps=false
    if smplos_app_bundle_valid "$cache_dir"; then
        have_apps=true
    fi

    # Fallback: check user-provided directory
    if ! $have_apps && smplos_app_bundle_valid "$fallback_dir"; then
        log_info "smpl-apps: using manually-provided binaries from build/prebuilt-apps/"
        local app
        for app in "${SMPLOS_APP_BINS[@]}"; do
            install -m755 "$fallback_dir/$app" "$cache_dir/$app"
        done
        install -m644 "$fallback_dir/smpl-calendar-alertd.service" \
            "$cache_dir/smpl-calendar-alertd.service"
        # A manually supplied bundle has no verified release tag.
        rm -f "$apps_ver_file"
        smplos_app_bundle_valid "$cache_dir" ||
            die "smpl-apps: assembled manual fallback cache is invalid"
        have_apps=true
    fi

    if ! $have_apps; then
        die "No smpl-apps binaries available (GitHub unreachable + no cache + no fallback).
Place the complete release bundle in build/prebuilt-apps/ or retry online."
    fi

    # ── st-smpl (optional) ───────────────────────────────────────────────────
    local cached_st_ver="" remote_st_ver="" need_st_download=false
    local st_ver_file="$cache_dir/.st-smpl-version"

    [[ -f "$st_ver_file" ]] && cached_st_ver=$(cat "$st_ver_file")

    if _gh_api "https://api.github.com/repos/smpl-os/st-smpl/releases/latest"; then
        remote_st_ver=$(echo "$_gh_json" | grep -oP '"tag_name"\s*:\s*"\K[^"]+' || true)

        if [[ -n "$remote_st_ver" ]]; then
            if [[ -z "$cached_st_ver" ]]; then
                need_st_download=true
            elif _version_gt "$remote_st_ver" "$cached_st_ver"; then
                log_info "st-smpl: newer release $remote_st_ver (cached: $cached_st_ver)"
                need_st_download=true
            else
                log_info "st-smpl: cache is up-to-date ($cached_st_ver)"
            fi
        fi
    else
        log_warn "st-smpl: GitHub unreachable"
    fi

    if $need_st_download; then
        local st_asset_url
        st_asset_url=$(echo "$_gh_json" \
            | grep -oP '"browser_download_url"\s*:\s*"\K[^"]*st[^"]*x86_64[^"]*' \
            | head -1 || true)
        if [[ -n "$st_asset_url" ]]; then
            log_info "Downloading st-smpl $remote_st_ver"
            if curl -fSL --connect-timeout 30 --retry 3 \
                "$st_asset_url" -o "$cache_dir/st-wl"; then
                chmod +x "$cache_dir/st-wl"
                echo "$remote_st_ver" > "$st_ver_file"
                log_info "st-smpl $remote_st_ver cached"
            else
                log_warn "st-smpl: download failed"
            fi
        fi
    fi

    # Fallback: user-provided st-wl
    if [[ ! -f "$cache_dir/st-wl" ]] && [[ -f "$fallback_dir/st-wl" ]]; then
        log_info "st-smpl: using manually-provided binary from build/prebuilt-apps/"
        cp -a "$fallback_dir/st-wl" "$cache_dir/st-wl"
    fi

    if [[ ! -f "$cache_dir/st-wl" ]]; then
        log_warn "st-smpl: no binary available (will use system terminal fallback)"
    fi

    # ── nemo-smpl pacman package ──────────────────────────────────────────
    # nemo-smpl is a pacman package (.pkg.tar.zst), not a standalone binary.
    # It goes into build/prebuilt/ alongside other AUR/custom packages so
    # build_custom_packages() can skip the container build when it exists.
    local prebuilt_dir="$PROJECT_ROOT/build/prebuilt"
    mkdir -p "$prebuilt_dir"
    local cached_nemo_ver="" remote_nemo_ver="" need_nemo_download=false
    local nemo_ver_file="$cache_dir/.nemo-smpl-version"

    [[ -f "$nemo_ver_file" ]] && cached_nemo_ver=$(cat "$nemo_ver_file")

    if _gh_api "https://api.github.com/repos/smpl-os/nemo-smpl/releases/latest"; then
        _gh_json=$(_gh_release_with_package smpl-os/nemo-smpl "$_gh_json")
        remote_nemo_ver=$(echo "$_gh_json" | grep -oP '"tag_name"\s*:\s*"\K[^"]+' || true)

        if [[ -n "$remote_nemo_ver" ]]; then
            if [[ -z "$cached_nemo_ver" ]] || ! smplos_nemo_package_valid \
                "$prebuilt_dir/nemo-smpl-${cached_nemo_ver#v}-1-x86_64.pkg.tar.zst" "$cached_nemo_ver" 2>/dev/null; then
                log_info "nemo-smpl: no local cache, will download $remote_nemo_ver"
                need_nemo_download=true
            elif _version_gt "$remote_nemo_ver" "$cached_nemo_ver"; then
                log_info "nemo-smpl: newer release $remote_nemo_ver (cached: $cached_nemo_ver)"
                need_nemo_download=true
            else
                log_info "nemo-smpl: cache is up-to-date ($cached_nemo_ver)"
            fi
        fi
    else
        log_warn "nemo-smpl: GitHub unreachable"
    fi

    if $need_nemo_download; then
        local nemo_pkg_url
        nemo_pkg_url=$(echo "$_gh_json" \
            | grep -oP '"browser_download_url"\s*:\s*"\K[^"]*nemo-smpl-[^"]*x86_64\.pkg\.tar\.zst' \
            | head -1 || true)
        if [[ -n "$nemo_pkg_url" ]]; then
            local nemo_pkg_name staged_nemo
            nemo_pkg_name=$(basename "$nemo_pkg_url")
            staged_nemo=$(mktemp "$prebuilt_dir/.nemo-download.XXXXXX")
            log_info "Downloading $nemo_pkg_url"
            if curl -fSL --connect-timeout 30 --retry 3 \
                "$nemo_pkg_url" -o "$staged_nemo" &&
                smplos_verify_release_checksum "$staged_nemo" "$nemo_pkg_url" "$_gh_json" &&
                smplos_nemo_package_valid "$staged_nemo" "$remote_nemo_ver"; then
                mv -f "$staged_nemo" "$prebuilt_dir/$nemo_pkg_name"
                echo "$remote_nemo_ver" > "$nemo_ver_file"
                log_info "nemo-smpl $remote_nemo_ver cached in $prebuilt_dir"
            else
                rm -f "$staged_nemo"
                die "nemo-smpl: release download/validation failed; prior cache retained, refusing stale ISO"
            fi
        else
            if ! grep -qE 'nemo-smpl-[^"]*-arch-x86_64-rootfs\.tar\.zst' <<< "$_gh_json"; then
                die "nemo-smpl: release $remote_nemo_ver has no package or rootfs asset; wait for publication"
            fi
            log_warn "nemo-smpl: no .pkg.tar.zst asset in release $remote_nemo_ver (rootfs only)"
            log_info "nemo-smpl: will be built from PKGBUILD by build_custom_packages()"
        fi
    fi

    # Fallback: user-provided nemo-smpl package
    if ! ls "$prebuilt_dir"/nemo-smpl-[0-9]*-*-*.pkg.tar.* &>/dev/null 2>&1; then
        if ls "$fallback_dir"/nemo-smpl-*.pkg.tar.* &>/dev/null 2>&1; then
            log_info "nemo-smpl: using manually-provided package from build/prebuilt-apps/"
            cp -a "$fallback_dir"/nemo-smpl-*.pkg.tar.* "$prebuilt_dir/"
        else
            log_info "nemo-smpl: no prebuilt package — build_custom_packages() will build it"
        fi
    fi

    # ── micro-smpl (text editor binary) ──────────────────────────────────────
    # micro-smpl is a standalone binary (like st-smpl), not a pacman package.
    # It's a fork of micro with dynamic config reloading (live theme switching).
    local cached_micro_ver="" remote_micro_ver="" need_micro_download=false
    local micro_ver_file="$cache_dir/.micro-smpl-version"

    [[ -f "$micro_ver_file" ]] && cached_micro_ver=$(cat "$micro_ver_file")

    if _gh_api "https://api.github.com/repos/smpl-os/micro/releases/latest"; then
        remote_micro_ver=$(echo "$_gh_json" | grep -oP '"tag_name"\s*:\s*"\K[^"]+' || true)

        if [[ -n "$remote_micro_ver" ]]; then
            if [[ -z "$cached_micro_ver" ]]; then
                need_micro_download=true
            elif _version_gt "$remote_micro_ver" "$cached_micro_ver"; then
                log_info "micro-smpl: newer release $remote_micro_ver (cached: $cached_micro_ver)"
                need_micro_download=true
            else
                log_info "micro-smpl: cache is up-to-date ($cached_micro_ver)"
            fi
        fi
    else
        log_warn "micro-smpl: GitHub unreachable"
    fi

    if $need_micro_download; then
        local micro_asset_url
        micro_asset_url=$(echo "$_gh_json" \
            | grep -oP '"browser_download_url"\s*:\s*"\K[^"]*micro[^"]*linux64[^"]*\.tar\.gz' \
            | head -1 || true)
        if [[ -n "$micro_asset_url" ]]; then
            log_info "Downloading micro-smpl $remote_micro_ver"
            local micro_tmpdir
            micro_tmpdir=$(mktemp -d)
            if curl -fSL --connect-timeout 30 --retry 3 \
                    "$micro_asset_url" | tar -xz -C "$micro_tmpdir"; then
                # The tarball extracts to micro-VERSION/micro
                local micro_bin
                micro_bin=$(find "$micro_tmpdir" -name micro -type f | head -1)
                if [[ -n "$micro_bin" ]]; then
                    cp "$micro_bin" "$cache_dir/micro"
                    chmod +x "$cache_dir/micro"
                    echo "$remote_micro_ver" > "$micro_ver_file"
                    log_info "micro-smpl $remote_micro_ver cached"
                fi
            else
                log_warn "micro-smpl: download failed"
            fi
            rm -rf "$micro_tmpdir"
        fi
    fi

    # Fallback: user-provided micro binary
    if [[ ! -f "$cache_dir/micro" ]] && [[ -f "$fallback_dir/micro" ]]; then
        log_info "micro-smpl: using manually-provided binary from build/prebuilt-apps/"
        cp -a "$fallback_dir/micro" "$cache_dir/micro"
    fi

    if [[ ! -f "$cache_dir/micro" ]]; then
        log_warn "micro-smpl: no binary available (will fall back to upstream micro package)"
    fi

    # Companion service/config files must not become executables.
    local binary
    for binary in "$cache_dir"/*; do
        if smplos_app_is_elf "$binary"; then
            chmod +x "$binary" || return 1
        fi
    done

    log_info "App binaries ready in $cache_dir:"
    ls -lh "$cache_dir"
}

###############################################################################
# Container Build
###############################################################################

run_build() {
    log_step "Starting ISO build"
    log_info "Compositor: $COMPOSITOR"
    [[ -n "$EDITIONS" ]]  && log_info "Editions: $EDITIONS"
    [[ -n "$RELEASE" ]]  && log_info "Release: max xz compression"
    [[ -n "$SKIP_AUR" ]] && log_info "Skipping: AUR"

    local release_dir="$OUTPUT_ROOT/release"
    mkdir -p "$release_dir"

    # Dated build cache: same-day rebuilds reuse packages, new day = fresh
    local build_date
    build_date=$(date +%Y-%m-%d)
    local cache_dir="$OUTPUT_ROOT/.cache/build_${build_date}"
    mkdir -p "$cache_dir/pacman" "$cache_dir/offline-repo"

    # Prune old caches (keep last 2 days)
    # Use sudo because the container creates root-owned files inside these dirs
    if [[ -d "$OUTPUT_ROOT/.cache" ]]; then
        find "$OUTPUT_ROOT/.cache" -maxdepth 1 -name 'build_*' -type d \
            | sort | head -n -2 | xargs -r sudo rm -rf
    fi

    local prebuilt_dir="$PROJECT_ROOT/build/prebuilt"

    # Persistent whisper model cache — survives across builds and can be
    # pre-populated manually (place model files in build/dictation/base.en/).
    local dictation_dir="$PROJECT_ROOT/build/dictation"
    mkdir -p "$dictation_dir"

    # ── Get app binaries ─────────────────────────────────────────────────────
    # Default: download pre-built releases from GitHub (fast, no Rust toolchain needed).
    # Pass --build-apps to compile locally via build-apps.sh instead.
    local app_bin_dir="$PROJECT_ROOT/.cache/app-binaries"
    if [[ -n "$KIOSK" ]]; then
        log_info "Kiosk flavor: skipping native smpl-apps (st-wl only)"
        mkdir -p "$app_bin_dir"
        bash "$SCRIPT_DIR/fetch-st.sh"
    elif [[ -n "$DOWNLOAD_APPS" ]]; then
        download_prebuilt_apps
    else
        log_info "Building apps locally via build-apps.sh..."
        local build_apps_args=(all)
        [[ -n "$CLEAN_APPS" ]] && build_apps_args=(--clean all)
        "$SCRIPT_DIR/build-apps.sh" "${build_apps_args[@]}"
    fi

    local run_args=(
        --rm --privileged
        --network=host
        -v "$SCRIPT_DIR:/build/src:ro"
        -v "$release_dir:/build/release"
        -v "$cache_dir/offline-repo:/var/cache/smplos/mirror/offline"
        -v "$cache_dir/pacman:/var/cache/smplos/pacman-cache"
        -v "$app_bin_dir:/build/app-binaries:ro"
        -v "$dictation_dir:/var/cache/smplos/models/whisper"
        -e "COMPOSITOR=$COMPOSITOR"
        -e "KIOSK=$KIOSK"
        -e "HOST_UID=$(id -u)"
        -e "HOST_GID=$(id -g)"
    )

    # Mount host pacman cache if on Arch-based system (huge speedup)
    if [[ -d /var/cache/pacman/pkg ]]; then
        log_info "Mounting host pacman cache (Arch detected)"
        run_args+=(-v "/var/cache/pacman/pkg:/var/cache/pacman/pkg:ro")
    fi

    # Mount prebuilt AUR packages
    if [[ -d "$prebuilt_dir" ]] && ls "$prebuilt_dir"/*.pkg.tar.* &>/dev/null 2>&1; then
        log_info "Mounting prebuilt AUR packages"
        run_args+=(-v "$prebuilt_dir:/build/prebuilt:ro")
    fi

    run_args+=(-e "BUILD_VERSION=${BUILD_VERSION:-0.1.0}")
    [[ -n "$EDITIONS" ]]       && run_args+=(-e "EDITIONS=$EDITIONS")
    [[ -n "$RELEASE" ]]       && run_args+=(-e "RELEASE=1")
    [[ -n "$NO_CACHE" ]]      && run_args+=(-e "NO_CACHE=1")
    [[ -n "$VERBOSE" ]]       && run_args+=(-e "VERBOSE=1")
    [[ -n "$SKIP_AUR" ]]      && run_args+=(-e "SKIP_AUR=1")
    [[ -n "$SKIP_FLATPAK" ]]  && run_args+=(-e "SKIP_FLATPAK=1")
    [[ -n "$SKIP_APPIMAGE" ]] && run_args+=(-e "SKIP_APPIMAGE=1")

    log_info "Pulling Arch Linux image..."
    $CTR pull archlinux:latest

    log_info "Build log: $BUILD_LOG"

    $CTR run "${run_args[@]}" archlinux:latest \
        /build/src/builder/build.sh 2>&1 | tee -a "$BUILD_LOG"

    local rc="${PIPESTATUS[0]}"
    if [[ "$rc" -ne 0 ]]; then
        echo ""
        log_error "══ Last 25 lines of build output ══"
        tail -40 "$BUILD_LOG" 2>/dev/null \
            | grep -v '\[INFO\]\|\-\->' \
            | grep -v '^$' \
            | tail -25 \
            || true
        log_error "════════════════════════════════════"
        die_help \
            "ISO build failed inside the container (exit code: $rc)" \
            "See the last output lines above — the real error is usually a few lines before the end" \
            "Common fixes:\n    • Network blip?       Re-run: ./build-iso.sh\n    • Slow mirror?        Re-run: ./build-iso.sh --no-cache\n    • Flatpak failing?    Try:    ./build-iso.sh --skip-flatpak\n    • AppImage failing?   Try:    ./build-iso.sh --skip-appimage\n    • More detail?        Re-run: ./build-iso.sh --verbose\n    • Full log:           $BUILD_LOG"
    fi

    _stage_ok "ISO built successfully"
    echo ""
    log_info "Build complete!"
    ls -lh "$release_dir"/*.iso 2>/dev/null || log_warn "No ISO found in output"
    log_info "Disk used by build output (delete .cache/build_* or old ISOs to reclaim):"
    du -sh "$OUTPUT_ROOT/.cache" "$release_dir" 2>/dev/null || true
}

###############################################################################
# Main
###############################################################################

main() {
    echo -e "${BOLD}smplOS ISO Builder${NC}\n"

    parse_args "$@"
    check_prerequisites

    # Increment build version (patch segment) and export for the container
    local version_file="$SCRIPT_DIR/VERSION"
    if [[ -f "$version_file" ]]; then
        local current major minor patch
        current=$(cat "$version_file")
        major="${current%%.*}"; rest="${current#*.}"; minor="${rest%%.*}"; patch="${rest##*.}"
        patch=$((patch + 1))
        BUILD_VERSION="${major}.${minor}.${patch}"
        echo "$BUILD_VERSION" > "$version_file"
    else
        BUILD_VERSION="0.1.0"
        echo "$BUILD_VERSION" > "$version_file"
    fi
    export BUILD_VERSION
    log_info "Build version: v${BUILD_VERSION}"

    # Keep sudo alive in the background (build takes 15+ min, default sudo
    # timeout is ~5 min).  Killed automatically when this script exits.
    if [[ "$CTR" == sudo* ]]; then
        ( while true; do sudo -v; sleep 60; done ) &
        SUDO_KEEPALIVE_PID=$!
        trap 'kill $SUDO_KEEPALIVE_PID 2>/dev/null' EXIT
    fi

    if [[ -z "$SKIP_AUR" ]]; then
        build_custom_packages
        build_missing_aur_packages
    else
        log_warn "Skipping AUR and custom packages (--skip-aur)"
        _stage_warn "AUR + custom packages skipped (--skip-aur)"
    fi

    run_build
    print_build_summary

    # Opt-in: ship the ABI-matched compositor plugin(s) the build just exported
    # to release/plugins/ up to their GitHub release, so already-running
    # machines install them on the next full 'smplos-update'. Best-effort.
    if [[ -n "$PUBLISH_PLUGINS" ]]; then
        if [[ -d "$OUTPUT_ROOT/release/plugins" ]]; then
            log_info "Publishing compositor plugin(s) to their GitHub release..."
            "$SCRIPT_DIR/builder/publish-plugins.sh" \
                || log_warn "Plugin publish failed (build still succeeded)"
        else
            log_warn "--publish-plugins set but release/plugins/ is empty (plugin build skipped?)"
        fi
    fi
}

main "$@"
