#!/bin/bash
#
# smplOS ISO Builder - Container Build Script
# Runs inside a privileged Podman/Docker container (archlinux:latest).
# Supports: Official repos, AUR (via prebuilt), Flatpak, AppImages
#
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../shared/lib/smplos-packages.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../shared/lib/smplos-app-bundle.sh"

###############################################################################
# Configuration
###############################################################################

BUILD_DIR="/build"
SRC_DIR="$BUILD_DIR/src"
RELEASE_DIR="$BUILD_DIR/release"
PREBUILT_DIR="$BUILD_DIR/prebuilt"
CACHE_DIR="/var/cache/smplos"
OFFLINE_MIRROR_DIR="$CACHE_DIR/mirror/offline"
WORK_DIR="$CACHE_DIR/work"
PROFILE_DIR="$CACHE_DIR/profile"

# From environment
KIOSK="${KIOSK:-}"
COMPOSITOR="${COMPOSITOR:-hyprland}"
EDITIONS="${EDITIONS:-}"
VERBOSE="${VERBOSE:-}"
SKIP_AUR="${SKIP_AUR:-}"
SKIP_FLATPAK="${SKIP_FLATPAK:-}"
SKIP_APPIMAGE="${SKIP_APPIMAGE:-}"
RELEASE="${RELEASE:-}"
NO_CACHE="${NO_CACHE:-}"

# Read version from src/VERSION (single source of truth); env override still works
BUILD_VERSION="${BUILD_VERSION:-$(tr -d '[:space:]' < "$SRC_DIR/VERSION" 2>/dev/null || echo "0.1.0")}"

# ISO metadata
ISO_NAME="smplos"
ISO_VERSION="$(date +%y%m%d-%H%M)"
ISO_LABEL="SMPLOS_$(date +%Y%m)"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step()  { echo -e "${BLUE}==>${NC} $*"; }
log_sub()   { echo -e "${CYAN}  ->${NC} $*"; }

# Package arrays
declare -a ALL_PACKAGES=()
declare -a AUR_PACKAGES=()
declare -a GPU_PACKAGES=()   # offline-repo-only: not installed into live squashfs
declare -a FLATPAK_PACKAGES=()
declare -a APPIMAGE_PACKAGES=()

###############################################################################
# Helpers
###############################################################################

# Retry a command up to 3 times with backoff
retry() {
    local n=0
    while true; do
        "$@" && return 0
        ((n++))
        [[ $n -ge 3 ]] && { log_error "Failed after 3 attempts: $*"; return 1; }
        log_warn "Retry $n/3: $*"
        sleep $((n * 5))
    done
}

# Read a package list file, skipping comments and blank lines
read_package_list() {
    local file="$1"
    local -n arr="$2"
    [[ -f "$file" ]] || return 0
    while IFS= read -r line; do
        line="${line%%#*}"   # strip inline comments
        line="${line%% *}"   # take first word only (package name)
        line="${line## }"    # trim leading spaces
        [[ -z "$line" ]] && continue
        arr+=("$line")
    done < "$file"
}

###############################################################################
# System Setup (runs in Docker container)
###############################################################################

setup_build_env() {
    log_step "Setting up build environment"

    # ── Network connectivity check ──────────────────────────────────────
    # Fail fast with actionable advice instead of hanging on DNS timeouts.
    log_step "Checking network connectivity"
    if curl -sf --max-time 10 --head https://archlinux.org > /dev/null 2>&1; then
        log_info "Network OK"
    elif curl -sf --max-time 10 --head http://archlinux.org > /dev/null 2>&1; then
        log_warn "HTTPS failed but HTTP works -- possible TLS/proxy issue"
    else
        log_error "No network connectivity from inside the build container."
        log_error ""
        log_error "Troubleshooting:"
        log_error "  1. Check your internet connection"
        log_error "  2. Check DNS: run 'host archlinux.org' on the host"
        log_error "  3. If using Podman, try: podman run --rm --network=host archlinux:latest curl -I https://archlinux.org"
        log_error "  4. If using Docker, try: docker run --rm archlinux:latest curl -I https://archlinux.org"
        log_error "  5. Firewall/VPN may be blocking container traffic"
        log_error "  6. Corporate proxy? Set HTTP_PROXY/HTTPS_PROXY env vars"
        die "Cannot proceed without network access"
    fi

    # ── Ensure pacman cache directory exists ────────────────────────────
    # The archlinux:latest container image may not have /var/cache/pacman/pkg/.
    # Without it, pacman warns: "couldn't find or create package cache".
    mkdir -p /var/cache/pacman/pkg

    # ── Bootstrap mirrorlist ────────────────────────────────────────────
    # Minimal reliable mirrors to bootstrap pacman + install reflector.
    cat > /etc/pacman.d/mirrorlist << 'MIRRORS'
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
MIRRORS
    
    # Enable multilib repo (needed for lib32-* Wine/audio packages)
    if ! grep -q '^\[multilib\]' /etc/pacman.conf; then
        echo -e '\n[multilib]\nInclude = /etc/pacman.d/mirrorlist' >> /etc/pacman.conf
    fi

    # Disable pacman's 10-second download timeout.  Containers and CI runners
    # often have slow DNS; the default timeout is too aggressive and causes
    # "Resolving timed out" on perfectly reachable mirrors.
    if ! grep -q '^DisableDownloadTimeout' /etc/pacman.conf; then
        sed -i '/^\[options\]/a DisableDownloadTimeout' /etc/pacman.conf
    fi

    # Initialize pacman keyring and populate trust database BEFORE adding any
    # third-party repos. The [linux-surface] repo must NOT be in pacman.conf
    # yet, or `pacman -Sy` below will try to sync its database and fail on
    # "signature from \"linux-surface\" is unknown trust".
    pacman-key --init
    pacman-key --populate archlinux
    retry pacman --noconfirm -Sy --needed archlinux-keyring
    # Re-populate after update so newly-shipped keys are trusted
    pacman-key --populate archlinux

    # Import + locally sign the linux-surface signing key. We do NOT suppress
    # errors here: a missing key would silently break the build later with
    # "signature from \"linux-surface\" is unknown trust".
    curl -fsSL https://raw.githubusercontent.com/linux-surface/linux-surface/master/pkg/keys/surface.asc \
        | pacman-key --add -
    pacman-key --lsign-key 56C464BAAC421453

    # NOW add the [linux-surface] repo line, after the key is trusted.
    if ! grep -q '^\[linux-surface\]' /etc/pacman.conf; then
        echo -e '\n[linux-surface]\nServer = https://pkg.surfacelinux.com/arch/' >> /etc/pacman.conf
    fi

    # Sync databases now that linux-surface repo + key are both ready.
    # Without this, the next `pacman -S` would error with:
    #   "database file for 'linux-surface' does not exist (use '-Sy' to download)"
    retry pacman --noconfirm -Sy

    # Install reflector first so we can find the fastest mirrors
    retry pacman --noconfirm -S reflector

    # ── Reflector: find 20 best mirrors ───────────────────────────────
    # --sort age  = most recently synced mirrors (metadata-only, no download
    #              speed tests, finishes in seconds).
    # --fastest N = download-tests candidates and is SLOW -- do NOT use it.
    # 30s timeout prevents reflector from hanging on flaky networks.
    # Falls back to the bootstrap mirrors on failure.
    log_step "Finding fastest mirrors with reflector"
    if timeout 30 reflector \
        --protocol https \
        --age 6 \
        --latest 20 \
        --sort age \
        --save /etc/pacman.d/mirrorlist 2>&1; then
        log_info "Reflector: $(grep -c '^Server' /etc/pacman.d/mirrorlist) mirrors selected"
    else
        log_warn "Reflector timed out or failed, continuing with bootstrap mirrors"
    fi

    # Re-sync databases with the optimized mirrorlist
    retry pacman --noconfirm -Sy
    
    # Install build dependencies (these go in the build container, not the ISO)
    retry pacman --noconfirm -S archiso git sudo base-devel jq grub
    
    # Create build user for any AUR packages we need to compile
    if ! id "builder" &>/dev/null; then
        useradd -m -G wheel builder
        echo "builder ALL=(ALL) NOPASSWD: ALL" >> /etc/sudoers
    fi
    
    log_info "Build environment ready"
}

###############################################################################
# Package Collection
###############################################################################

collect_packages() {
    log_step "Collecting package lists"

    if [[ -n "$KIOSK" ]]; then
        # Live ISO keeps only the releng base + installer tools; the target
        # system's packages are downloaded to the offline mirror only.
        ALL_PACKAGES=(gum jq curl openssl archinstall linux-lts)
        read_package_list "$SRC_DIR/kiosk/packages.txt" GPU_PACKAGES
        [[ -z "$SKIP_AUR" ]] && read_package_list "$SRC_DIR/kiosk/packages-aur.txt" AUR_PACKAGES
        read_package_list "$SRC_DIR/kiosk/packages-local.txt" AUR_PACKAGES
        log_info "Kiosk: live ${#ALL_PACKAGES[@]}, target ${#GPU_PACKAGES[@]}, AUR ${#AUR_PACKAGES[@]}"
        return 0
    fi
    
    local compositor_dir="$SRC_DIR/compositors/$COMPOSITOR"
    
    # Official packages (installed into live squashfs)
    read_package_list "$compositor_dir/packages.txt" ALL_PACKAGES
    read_package_list "$SRC_DIR/shared/packages.txt" ALL_PACKAGES

    # GPU packages (offline-repo-only: downloaded for post-install hw detection,
    # NOT added to packages.x86_64 — the live ISO is a TUI, needs no GPU driver)
    read_package_list "$SRC_DIR/shared/packages-gpu.txt" GPU_PACKAGES
    
    # Edition extra official packages (iterate all stacked editions)
    if [[ -n "${EDITIONS:-}" ]]; then
        IFS=',' read -ra _eds <<< "$EDITIONS"
        for _ed in "${_eds[@]}"; do
            read_package_list "$SRC_DIR/editions/$_ed/packages-extra.txt" ALL_PACKAGES
        done
    fi

    # AUR packages
    if [[ -z "$SKIP_AUR" ]]; then
        read_package_list "$compositor_dir/packages-aur.txt" AUR_PACKAGES
        read_package_list "$SRC_DIR/shared/packages-aur.txt" AUR_PACKAGES
        # Edition AUR extras (iterate all stacked editions)
        if [[ -n "${EDITIONS:-}" ]]; then
            IFS=',' read -ra _eds <<< "$EDITIONS"
            for _ed in "${_eds[@]}"; do
                read_package_list "$SRC_DIR/editions/$_ed/packages-aur-extra.txt" AUR_PACKAGES
            done
        fi
    fi
    
    # Flatpak packages
    if [[ -z "$SKIP_FLATPAK" ]]; then
        read_package_list "$compositor_dir/packages-flatpak.txt" FLATPAK_PACKAGES
        read_package_list "$SRC_DIR/shared/packages-flatpak.txt" FLATPAK_PACKAGES
    fi
    
    # AppImage packages
    if [[ -z "$SKIP_APPIMAGE" ]]; then
        read_package_list "$compositor_dir/packages-appimage.txt" APPIMAGE_PACKAGES
        read_package_list "$SRC_DIR/shared/packages-appimage.txt" APPIMAGE_PACKAGES
    fi
    
    # Remove duplicates
    ALL_PACKAGES=($(printf '%s\n' "${ALL_PACKAGES[@]}" | sort -u))
    [[ ${#AUR_PACKAGES[@]} -gt 0 ]] && AUR_PACKAGES=($(printf '%s\n' "${AUR_PACKAGES[@]}" | sort -u))
    
    log_info "Package counts:"
    log_info "  Official (live squashfs): ${#ALL_PACKAGES[@]}"
    log_info "  GPU (offline-repo-only):  ${#GPU_PACKAGES[@]}"
    log_info "  AUR: ${#AUR_PACKAGES[@]}"
    log_info "  Flatpak: ${#FLATPAK_PACKAGES[@]}"
    log_info "  AppImage: ${#APPIMAGE_PACKAGES[@]}"
}

###############################################################################
# Profile Setup - copy releng as base, then add our configs
###############################################################################

setup_profile() {
    log_step "Setting up archiso profile"
    
    # Create directories
    mkdir -p "$CACHE_DIR"
    mkdir -p "$OFFLINE_MIRROR_DIR"
    mkdir -p "$WORK_DIR"

    # Always wipe profile dir so stale files from previous builds
    # never contaminate the new ISO.
    rm -rf "$PROFILE_DIR"
    mkdir -p "$PROFILE_DIR"
    
    # We base our ISO on the official arch ISO (releng) config
    cp -r /usr/share/archiso/configs/releng/* "$PROFILE_DIR/"
    
    # Remove reflector service (we'll use our offline mirror)
    rm -rf "$PROFILE_DIR/airootfs/etc/systemd/system/multi-user.target.wants/reflector.service" 2>/dev/null || true
    rm -rf "$PROFILE_DIR/airootfs/etc/systemd/system/reflector.service.d" 2>/dev/null || true
    rm -rf "$PROFILE_DIR/airootfs/etc/xdg/reflector" 2>/dev/null || true
    
    # Remove the default motd
    rm -f "$PROFILE_DIR/airootfs/etc/motd" 2>/dev/null || true

    # Remove releng efiboot/ — we use uefi.grub (not uefi.systemd-boot).
    # The two bootmodes are mutually exclusive in mkarchiso; leftover
    # systemd-boot entries in efiboot/ would cause validation errors.
    rm -rf "$PROFILE_DIR/efiboot" 2>/dev/null || true

    # Remove releng grub/ — setup_boot() writes our own grub.cfg + loopback.cfg
    rm -rf "$PROFILE_DIR/grub" 2>/dev/null || true

    log_info "Base releng profile copied"
}

###############################################################################
# Download All Packages to Offline Mirror
###############################################################################

download_packages() {
    log_step "Downloading packages to offline mirror"
    
    # If --no-cache was passed, wipe the offline mirror to force fresh downloads
    if [[ -n "$NO_CACHE" ]]; then
        log_warn "--no-cache: clearing offline mirror (full re-download)"
        rm -rf "$OFFLINE_MIRROR_DIR"/*
    fi
    
    # Get packages from the base releng packages.x86_64
    local releng_packages=()
    read_package_list "$PROFILE_DIR/packages.x86_64" releng_packages
    
    # Combine all packages: releng base + ours + GPU-only (offline repo only)
    local all_download_packages=("${releng_packages[@]}" "${ALL_PACKAGES[@]}" "${GPU_PACKAGES[@]}")
    
    # Remove duplicates
    all_download_packages=($(printf '%s\n' "${all_download_packages[@]}" | sort -u))
    
    # Count existing cached packages
    local cached_count=0
    cached_count=$(find "$OFFLINE_MIRROR_DIR" -name '*.pkg.tar.*' ! -name '*.sig' 2>/dev/null | wc -l)
    log_info "Cached packages: $cached_count, requested: ${#all_download_packages[@]}"
    
    # pacman -Syw skips packages already present in --cachedir,
    # so only new/updated packages are actually downloaded
    mkdir -p /tmp/offlinedb
    retry pacman --noconfirm -Sy --dbpath /tmp/offlinedb
    retry pacman --noconfirm -Syw "${all_download_packages[@]}" \
        --cachedir "$OFFLINE_MIRROR_DIR/" \
        --dbpath /tmp/offlinedb
    
    local new_count
    new_count=$(find "$OFFLINE_MIRROR_DIR" -name '*.pkg.tar.*' ! -name '*.sig' 2>/dev/null | wc -l)
    log_info "Packages after sync: $new_count (downloaded $((new_count - cached_count)) new)"
    
    # Clean stale package versions: if foo-1.0 and foo-1.1 both exist, remove foo-1.0
    # paccache keeps only the latest version per package (-rk1), matching our cachedir
    if command -v paccache &>/dev/null; then
        log_info "Cleaning stale package versions..."
        paccache -rk1 -c "$OFFLINE_MIRROR_DIR" 2>/dev/null || true
    fi
    
    # Remove .sig files from offline mirror.  With SigLevel = Optional TrustAll,
    # pacman skips verification when no .sig exists.  But if a .sig IS present,
    # pacman verifies it against the container's keyring — which may lack the
    # signing key, causing "corrupted package (PGP signature)" errors.
    # Deleting .sig files avoids this entirely.
    local sig_count
    sig_count=$(find "$OFFLINE_MIRROR_DIR" -name '*.sig' 2>/dev/null | wc -l)
    if [[ $sig_count -gt 0 ]]; then
        log_info "Removing $sig_count .sig files (not needed with TrustAll)..."
        find "$OFFLINE_MIRROR_DIR" -name '*.sig' -delete
    fi
    
    # Validate package integrity: remove any corrupted files now so they don't
    # cause checksum errors later during mkarchiso's pacstrap
    log_info "Validating package integrity..."
    local bad=0
    for pkg_file in "$OFFLINE_MIRROR_DIR"/*.pkg.tar.{zst,xz}; do
        [[ -f "$pkg_file" ]] || continue
        if ! bsdtar -tf "$pkg_file" &>/dev/null; then
            log_warn "Removing corrupted package: $(basename "$pkg_file")"
            rm -f "$pkg_file" "${pkg_file}.sig"
            ((bad++)) || true
        fi
    done
    if [[ $bad -gt 0 ]]; then
        log_warn "Removed $bad corrupted package(s), re-downloading..."
        retry pacman --noconfirm -Syw "${all_download_packages[@]}" \
            --cachedir "$OFFLINE_MIRROR_DIR/" \
            --dbpath /tmp/offlinedb
    fi
}

###############################################################################
# Prepare Flatpak Install List
###############################################################################

download_flatpaks() {
    if [[ -n "$SKIP_FLATPAK" || ${#FLATPAK_PACKAGES[@]} -eq 0 ]]; then
        return
    fi

    log_step "Preparing Flatpak install list"

    # Flatpak offline bundling inside a build container is fragile (needs
    # full runtime downloads, D-Bus, etc.).  Instead we embed a simple list
    # of app IDs.  smplos-flatpak-setup installs them from Flathub on first
    # login when internet is available.
    for app_id in "${FLATPAK_PACKAGES[@]}"; do
        log_info "Queued for first-boot install: $app_id"
    done

    log_info "${#FLATPAK_PACKAGES[@]} Flatpak(s) will install on first boot (requires internet)"
}

###############################################################################
# Download AppImages
###############################################################################

download_appimages() {
    if [[ -n "$SKIP_APPIMAGE" || ${#APPIMAGE_PACKAGES[@]} -eq 0 ]]; then
        return
    fi

    log_step "Downloading AppImages"

    local appimage_cache="$CACHE_DIR/appimages"
    mkdir -p "$appimage_cache"

    for entry in "${APPIMAGE_PACKAGES[@]}"; do
        local name="${entry%%|*}"
        local url="${entry##*|}"

        if [[ -z "$name" || -z "$url" || "$name" == "$url" ]]; then
            log_warn "Invalid AppImage entry (expected name|url): $entry"
            continue
        fi

        local dest="$appimage_cache/${name}.AppImage"
        if [[ -f "$dest" ]]; then
            log_info "Cached: $name"
        else
            log_info "Downloading: $name from $url"
            if retry curl -L -o "$dest" "$url" 2>&1 | tail -3; then
                chmod +x "$dest"
                log_info "Downloaded: $name ($(du -h "$dest" | cut -f1))"
            else
                log_warn "Failed to download AppImage: $name"
                rm -f "$dest"
            fi
        fi
    done

    log_info "AppImages ready"
}

###############################################################################
# Cache Whisper AI Models for Offline Dictation
###############################################################################

# Download a single whisper model variant.
# Usage: _cache_one_whisper_model <model_name>
# Models are cached in $CACHE_DIR/models/whisper/<model_name>/
# which is volume-mounted to build/dictation/ on the host.
_cache_one_whisper_model() {
    local model_name="$1"

    # Resolve the HuggingFace repo and file list per model.
    # Systran repos (base.en, base, small, medium) use vocabulary.txt.
    # deepdml large-v3-turbo uses vocabulary.json + preprocessor_config.json.
    local hf_repo model_files
    case "$model_name" in
        large-v3-turbo)
            hf_repo="deepdml/faster-whisper-large-v3-turbo-ct2"
            model_files=(config.json model.bin tokenizer.json vocabulary.json preprocessor_config.json)
            ;;
        *)
            hf_repo="Systran/faster-whisper-${model_name}"
            model_files=(config.json model.bin tokenizer.json vocabulary.txt)
            ;;
    esac

    local model_dir="$CACHE_DIR/models/whisper/${model_name}"

    # Skip if already cached (idempotent) — this covers both manually-placed
    # files in build/dictation/<model>/ and previously-downloaded models that
    # persisted via the volume mount.
    if [[ -f "$model_dir/model.bin" ]]; then
        local size
        size=$(du -sh "$model_dir" | cut -f1)
        log_info "  ${model_name}: already cached ($size)"
        return 0
    fi

    mkdir -p "$model_dir"

    log_info "  ${model_name}: downloading from ${hf_repo}..."
    log_info "    Tip: place model files in build/dictation/${model_name}/ to skip download"
    local failed=0
    for f in "${model_files[@]}"; do
        local url="https://huggingface.co/${hf_repo}/resolve/main/${f}"
        local dest="$model_dir/$f"
        if [[ -f "$dest" ]]; then
            log_sub "$f: already cached"
            continue
        fi
        log_sub "Downloading $f..."
        if retry curl -fSL --max-time 300 -o "$dest" "$url" 2>&1; then
            log_sub "$f: $(du -h "$dest" | cut -f1)"
        else
            log_warn "Failed to download $f from $url"
            rm -f "$dest"
            ((failed++)) || true
        fi
    done

    if [[ $failed -gt 0 ]]; then
        log_warn "  ${model_name}: download had $failed failures — skipping"
        rm -rf "$model_dir"
        return 1
    fi

    # Verify model.bin is a valid CTranslate2 model (not an HTML error page)
    local bin_size
    bin_size=$(stat -c%s "$model_dir/model.bin" 2>/dev/null || echo 0)
    if [[ $bin_size -lt 10000000 ]]; then  # base.en model.bin is ~148MB
        log_warn "  ${model_name}: model.bin is suspiciously small (${bin_size} bytes) — removing"
        rm -rf "$model_dir"
        return 1
    fi

    local total_size
    total_size=$(du -sh "$model_dir" | cut -f1)
    log_info "  ${model_name}: cached (${total_size})"
}

cache_whisper_models() {
    log_step "Caching Whisper models for offline dictation"
    log_info "Cache dir: build/dictation/ (volume-mounted, persistent)"

    # Models to bundle in the ISO.  base.en = English-optimized (fastest),
    # base = multilingual (99 languages including Chinese, Japanese, etc.).
    # Both are ~148 MB — minimal overhead for full language coverage.
    local models=(base.en base)
    local ok=0

    for m in "${models[@]}"; do
        if _cache_one_whisper_model "$m"; then
            ((ok++)) || true
        fi
    done

    if [[ $ok -eq 0 ]]; then
        log_warn "No Whisper models cached — dictation will require online setup"
    else
        log_info "Whisper: ${ok}/${#models[@]} models cached"
    fi
}

###############################################################################
# Handle AUR Packages (use prebuilt or build)
###############################################################################

process_aur_packages() {
    log_step "Processing AUR packages"
    
    if [[ ${#AUR_PACKAGES[@]} -eq 0 ]]; then
        log_info "No AUR packages to process"
        return
    fi
    
    for pkg in "${AUR_PACKAGES[@]}"; do
        log_sub "Processing: $pkg"
        
        # Check for prebuilt package first
        local found=0
        if [[ -d "$PREBUILT_DIR" ]]; then
            local prebuilt_file
            prebuilt_file=$(smplos_latest_package "$PREBUILT_DIR" "$pkg") || return 1
            if [[ -n "$prebuilt_file" ]]; then
                log_info "Using prebuilt: $(basename "$prebuilt_file")"
                cp "$prebuilt_file" "$OFFLINE_MIRROR_DIR/"
                found=1
            fi
        fi
        
        if [[ $found -eq 0 ]]; then
            # No prebuilt — try building from AUR inside the container
            log_warn "No prebuilt for $pkg — building from AUR..."
            local build_tmp
            build_tmp=$(mktemp -d)
            if sudo -u builder git clone --depth 1 \
                    "https://aur.archlinux.org/${pkg}.git" "$build_tmp/$pkg" 2>/dev/null; then
                # Import any PGP keys the PKGBUILD requires
                if grep -q 'validpgpkeys' "$build_tmp/$pkg/PKGBUILD" 2>/dev/null; then
                    grep -A 20 'validpgpkeys=' "$build_tmp/$pkg/PKGBUILD" \
                        | grep -oP '[0-9A-F]{16,}' \
                        | while read -r _key; do
                            sudo -u builder gpg --keyserver keyserver.ubuntu.com \
                                --recv-keys "$_key" 2>/dev/null || true
                        done
                fi
                if (cd "$build_tmp/$pkg" && sudo -u builder makepkg -s --noconfirm 2>&1); then
                    shopt -s nullglob
                    for built in "$build_tmp/$pkg/"*.pkg.tar.{zst,xz}; do
                        [[ -f "$built" && ! "$built" == *"-debug-"* ]] || continue
                        log_info "Built from AUR: $(basename "$built")"
                        cp "$built" "$OFFLINE_MIRROR_DIR/"
                        found=1
                    done
                    shopt -u nullglob
                fi
            fi
            rm -rf "$build_tmp"
            if [[ $found -eq 0 ]]; then
                log_warn "Failed to build $pkg from AUR — package will be missing from ISO"
            fi
        fi
    done
    
    log_info "AUR packages processed"
    
    # AUR packages have dependencies on official repo packages (e.g. AUR apps may need
    # gtk-layer-shell, vscode needs lsof). Extract those
    # deps from the prebuilt .PKGINFO and download them to the offline mirror.
    log_info "Resolving AUR package dependencies..."
    local aur_deps=()
    for pkg in "${AUR_PACKAGES[@]}"; do
        shopt -s nullglob
        for pkg_file in "$OFFLINE_MIRROR_DIR"/${pkg}-[0-9]*.pkg.tar.{zst,xz}; do
            [[ -f "$pkg_file" ]] || continue
            while IFS=' = ' read -r key val; do
                [[ "$key" == "depend" ]] && aur_deps+=("${val%%[><=]*}")
            done < <(bsdtar -xOf "$pkg_file" .PKGINFO 2>/dev/null || true)
        done
        shopt -u nullglob
    done
    
    if [[ ${#aur_deps[@]} -gt 0 ]]; then
        # Deduplicate
        aur_deps=($(printf '%s\n' "${aur_deps[@]}" | sort -u))
        log_info "Downloading ${#aur_deps[@]} dependencies of AUR packages..."
        # Try a single batch download first (fast path).  pacman -Syw is
        # transactional: if ANY name is unresolvable (e.g. an AUR-only or
        # virtual dep that is satisfied by a 'provides' in the mirror, like
        # 'nemo' supplied by nemo-smpl), the WHOLE batch aborts and downloads
        # nothing -- leaving the offline mirror missing every other dep too.
        # So if the batch fails, fall back to downloading each dependency
        # individually so one unresolvable name can't sink all the rest.
        if ! pacman --noconfirm -Syw "${aur_deps[@]}" \
                --cachedir "$OFFLINE_MIRROR_DIR/" \
                --dbpath /tmp/offlinedb 2>&1; then
            log_warn "Batch dependency download failed -- retrying each dependency individually"
            local _dep
            for _dep in "${aur_deps[@]}"; do
                if ! pacman --noconfirm -Syw "$_dep" \
                        --cachedir "$OFFLINE_MIRROR_DIR/" \
                        --dbpath /tmp/offlinedb 2>&1; then
                    log_warn "  Skipping unresolvable dependency '$_dep' (likely satisfied by a provides/replaces already in the mirror)"
                fi
            done
        fi
        
        # Remove any .sig files from the new downloads
        find "$OFFLINE_MIRROR_DIR" -name '*.sig' -delete 2>/dev/null || true
    fi
}

###############################################################################
# Create Repository Database
###############################################################################

stage_selected_app_formats() {
    local airootfs="$1" entry name archive
    mkdir -p "$airootfs/opt/appimages" "$airootfs/opt/flatpaks" || return 1
    rm -f -- "$airootfs/opt/appimages/Logseq.AppImage" || return 1
    for entry in "${APPIMAGE_PACKAGES[@]}"; do
        name="${entry%%|*}"
        archive="$CACHE_DIR/appimages/$name.AppImage"
        if [[ ! -f "$archive" ]]; then
            log_error "Selected AppImage is missing from the build cache: $name"
            return 1
        fi
        install -m755 -- "$archive" "$airootfs/opt/appimages/$name.AppImage" || return 1
    done
    if (( ${#FLATPAK_PACKAGES[@]} )); then
        printf '%s\n' "${FLATPAK_PACKAGES[@]}" > "$airootfs/opt/flatpaks/install-online.txt" || return 1
    else
        rm -f -- "$airootfs/opt/flatpaks/install-online.txt" || return 1
    fi
    log_info "Bundled ${#APPIMAGE_PACKAGES[@]} selected AppImage(s); ${#FLATPAK_PACKAGES[@]} selected Flatpak(s)"
}

prune_retired_note_packages() {
    local package archive candidate entries=""
    local database="$OFFLINE_MIRROR_DIR/offline.db.tar.gz"
    if [[ -f "$database" ]]; then
        entries=$(bsdtar -tf "$database") || return 1
    fi
    # Grafium is temporarily unbundled pending its AUR package.
    for package in grafium-bin logseq logseq-bin logseq-git logseq-desktop logseq-desktop-bin logseq-desktop-git; do
        for archive in "$OFFLINE_MIRROR_DIR/$package"-[0-9]*.pkg.tar.{zst,xz} \
                       "$OFFLINE_MIRROR_DIR/$package-debug"-[0-9]*.pkg.tar.{zst,xz}; do
            [[ -f "$archive" ]] || continue
            log_info "Removing retired build package: $(basename "$archive")"
            rm -f -- "$archive" "$archive.sig" || return 1
        done
        for candidate in "$package" "$package-debug"; do
            if grep -qE "^${candidate}-[0-9][^/]*/desc$" <<< "$entries"; then
                repo-remove "$database" "$candidate" || return 1
            fi
        done
    done
}

create_repo_database() {
    log_step "Creating offline repository database"
    prune_retired_note_packages || {
        log_error "Cannot exclude unbundled notes packages from the offline build cache"
        return 1
    }
    
    cd "$OFFLINE_MIRROR_DIR"

    # ── Remove stock packages that AUR replacements provide ──────────────
    # AUR packages like nemo-smpl declare provides=(nemo) conflicts=(nemo).
    # But download_packages() also pulled in stock nemo (as a dependency of
    # nemo-fileroller etc.).  If both are in the repo, pacstrap may install
    # the stock version first and then fail to install the AUR replacement.
    # Fix: for each AUR package that declares "replaces" or "conflicts",
    # remove the conflicting stock package from the mirror.
    for pkg in "${AUR_PACKAGES[@]}"; do
        shopt -s nullglob
        for pkg_file in "$OFFLINE_MIRROR_DIR"/${pkg}-[0-9]*.pkg.tar.{zst,xz}; do
            [[ -f "$pkg_file" && ! "$pkg_file" == *"-debug-"* ]] || continue
            local conflicts=()
            while IFS=' = ' read -r key val; do
                [[ "$key" == "conflict" || "$key" == "replaces" ]] && conflicts+=("${val%%[><=]*}")
            done < <(bsdtar -xOf "$pkg_file" .PKGINFO 2>/dev/null || true)
            for conflict in "${conflicts[@]}"; do
                for stock_file in "$OFFLINE_MIRROR_DIR"/${conflict}-[0-9]*.pkg.tar.{zst,xz}; do
                    [[ -f "$stock_file" ]] || continue
                    # Don't remove the AUR package itself (it may match the conflict name pattern)
                    [[ "$(basename "$stock_file")" == "${pkg}-"* ]] && continue
                    log_info "Removing stock '$conflict' (replaced by AUR '$pkg'): $(basename "$stock_file")"
                    rm -f "$stock_file"
                done
            done
        done
        shopt -u nullglob
    done
    
    # Count packages
    local pkg_count=$(ls -1 *.pkg.tar.* 2>/dev/null | wc -l || echo 0)
    
    if [[ $pkg_count -eq 0 ]]; then
        log_error "No packages found in offline mirror!"
        exit 1
    fi
    
    # Create repo database (match .zst and .xz, exclude .sig files)
    log_info "Creating repository database with $pkg_count packages..."
    local pkg_files=()
    for f in "$OFFLINE_MIRROR_DIR/"*.pkg.tar.{zst,xz}; do
        [[ -f "$f" ]] && pkg_files+=("$f")
    done
    if [[ ${#pkg_files[@]} -eq 0 ]]; then
        log_error "No .pkg.tar.zst or .pkg.tar.xz files found!"
        exit 1
    fi
    # Retain cached archives, but never let their glob order downgrade the repo.
    # Rebuild the database from scratch: --new skips entries already present,
    # so a re-downloaded archive of the same version kept its old checksum and
    # pacstrap then rejected it as corrupted.
    rm -f -- "$OFFLINE_MIRROR_DIR"/offline.db* "$OFFLINE_MIRROR_DIR"/offline.files*
    repo-add --prevent-downgrade "$OFFLINE_MIRROR_DIR/offline.db.tar.gz" "${pkg_files[@]}" || {
        log_error "Failed to create repo database"
        exit 1
    }
    
    log_info "Repository database created"
}

###############################################################################
# Create pacman.conf for the ISO
###############################################################################

setup_pacman_conf() {
    log_step "Setting up pacman configuration"
    
    # Create pacman.conf that uses our offline mirror.
    # ONLY the offline repo is listed here -- online repos are intentionally
    # excluded.  Including [core]/[extra]/[multilib] causes mkarchiso's
    # pacstrap to pull newer versions from the internet whose PGP signatures
    # may not match the container's keyring, leading to intermittent
    # "corrupted package (PGP signature)" failures.  All packages we need
    # are already downloaded into the offline mirror by download_packages().
    cat > "$PROFILE_DIR/pacman.conf" << 'PACMANCONF'
[options]
HoldPkg     = pacman glibc
Architecture = auto
ParallelDownloads = 5
SigLevel    = Optional TrustAll
LocalFileSigLevel = Optional
# CacheDir MUST be set to the offline mirror.  Without it, mkarchiso's
# _make_pacman_conf() falls back to the system CacheDir (the host's
# /var/cache/pacman/pkg mounted read-only).  Those host packages have PGP
# signatures that don't match the container's keyring, causing "corrupted
# package (PGP signature)" errors during pacstrap.
CacheDir    = /var/cache/smplos/mirror/offline/

[offline]
SigLevel = Optional TrustAll
Server = file:///var/cache/smplos/mirror/offline/
PACMANCONF

    # Create a symlink so mkarchiso can access the offline mirror
    mkdir -p /var/cache/smplos/mirror
    if [[ ! -L /var/cache/smplos/mirror/offline && "$OFFLINE_MIRROR_DIR" != "/var/cache/smplos/mirror/offline" ]]; then
        ln -sf "$OFFLINE_MIRROR_DIR" /var/cache/smplos/mirror/offline
    fi
    
    # The live ISO's pacman.conf uses ONLY the offline repo.  All packages are
    # pre-downloaded into /var/cache/smplos/mirror/offline/ with a repo-add'd
    # database.  No internet required for installation.
    # Post-install, install.sh restores a standard config with online mirrors.
    mkdir -p "$PROFILE_DIR/airootfs/etc"
    cat > "$PROFILE_DIR/airootfs/etc/pacman.conf" << 'LIVECONF'
[options]
HoldPkg     = pacman glibc
Architecture = auto
ParallelDownloads = 5
SigLevel    = Optional TrustAll
LocalFileSigLevel = Optional

[offline]
SigLevel = Optional TrustAll
Server = file:///var/cache/smplos/mirror/offline/
LIVECONF
    
    log_info "pacman.conf configured"
}

###############################################################################
# Update packages.x86_64
###############################################################################

update_package_list() {
    log_step "Updating package list"
    
    # Add our packages to the existing packages.x86_64
    printf '%s\n' "${ALL_PACKAGES[@]}" >> "$PROFILE_DIR/packages.x86_64"
    
    # Add AUR packages (they're in our offline repo now)
    if [[ ${#AUR_PACKAGES[@]} -gt 0 ]]; then
        printf '%s\n' "${AUR_PACKAGES[@]}" >> "$PROFILE_DIR/packages.x86_64"
    fi
    
    # Default the live ISO to the LTS kernel. The bleeding-edge `linux` package
    # (inherited from the releng base packages.x86_64) has caused suspend/resume
    # regressions on some machines. linux-lts is more stable and also matches the
    # kernel the installer lays down on disk (see installer configurator).
    if grep -qx 'linux' "$PROFILE_DIR/packages.x86_64"; then
        sed -i 's/^linux$/linux-lts/' "$PROFILE_DIR/packages.x86_64"
        log_info "Live ISO kernel: linux -> linux-lts"
    fi
    # Guarantee linux-lts is present even if the releng base ever drops `linux`.
    grep -qx 'linux-lts' "$PROFILE_DIR/packages.x86_64" || echo 'linux-lts' >> "$PROFILE_DIR/packages.x86_64"

    # Remove duplicates while preserving order
    local temp_file=$(mktemp)
    awk '!seen[$0]++' "$PROFILE_DIR/packages.x86_64" > "$temp_file"
    mv "$temp_file" "$PROFILE_DIR/packages.x86_64"
    
    log_info "Package list updated: $(wc -l < "$PROFILE_DIR/packages.x86_64") packages"
}

###############################################################################
# Update profiledef.sh
###############################################################################

update_profiledef() {
    log_step "Updating profile definition"
    
    cat > "$PROFILE_DIR/profiledef.sh" << PROFILEDEF
#!/usr/bin/env bash
# shellcheck disable=SC2034

iso_name="$ISO_NAME"
iso_label="$ISO_LABEL"
iso_publisher="smplOS"
iso_application="smplOS Live/Installer"
iso_version="$ISO_VERSION"
install_dir="arch"
buildmodes=('iso')
bootmodes=('bios.syslinux' 'uefi.grub')
arch="x86_64"
pacman_conf="pacman.conf"
airootfs_image_type="squashfs"
$(if [[ -n "$RELEASE" ]]; then
    echo "airootfs_image_tool_options=('-comp' 'xz' '-Xbcj' 'x86' '-Xdict-size' '1M' '-b' '1M')"
else
    echo "airootfs_image_tool_options=('-comp' 'zstd' '-Xcompression-level' '15' '-b' '1M')"
fi)
bootstrap_tarball_compression=('zstd' '-c' '-T0' '--auto-threads=logical' '--long' '-19')
file_permissions=(
  ["/etc/shadow"]="0:0:400"
  ["/root"]="0:0:750"
  ["/root/.automated_script.sh"]="0:0:755"
  ["/usr/local/bin/"]="0:0:755"
  ["/var/cache/smplos/mirror/offline/"]="0:0:775"
)
PROFILEDEF
    chmod +x "$PROFILE_DIR/profiledef.sh"
    
    log_info "Profile definition updated"
}

###############################################################################
# Install pre-built apps into airootfs
#
# Apps are built BEFORE the ISO container starts by build-apps.sh (called from
# build-iso.sh). Pre-built binaries are mounted at /build/app-binaries/.
# This function just copies them into the right places in airootfs.
###############################################################################

install_prebuilt_apps() {
    log_step "Installing pre-built apps"

    local airootfs="$PROFILE_DIR/airootfs"
    local bin_dir="/build/app-binaries"

    if [[ ! -d "$bin_dir" ]]; then
        log_error "No pre-built binaries at $bin_dir; run build-apps.sh before build-iso.sh"
        return 1
    fi
    # The downloaded release is checksum-verified by build-iso.sh on the host.
    # This bare Arch builder has not installed the target runtime libraries yet,
    # so validate ELF shape here instead of asking ldd to resolve the target OS.
    smplos_app_bundle_valid "$bin_dir" smplos_app_is_elf || return 1

    # ── st-wl terminal ──
    # As of 2026-07-26, the only st we can install is st-wl, fetched by
    # fetch-st.sh from the smpl-os/st-smpl release. The binary, terminfo,
    # desktop entry, and man page all live in $bin_dir (populated by
    # fetch-st.sh). If a future non-hyprland compositor edition needs its
    # own st variant, add a companion fetcher and branch on $COMPOSITOR here.
    local bin_name="st-wl"

    if [[ -f "$bin_dir/$bin_name" ]]; then
        install -Dm755 "$bin_dir/$bin_name" "$airootfs/usr/local/bin/$bin_name"
        install -Dm755 "$bin_dir/$bin_name" "$airootfs/root/smplos/bin/$bin_name"
        log_info "$bin_name: installed"

        # Companion files come from the st-smpl release tag (see fetch-st.sh).
        if [[ -f "$bin_dir/${bin_name}.info" ]]; then
            tic -sx "$bin_dir/${bin_name}.info" -o "$airootfs/usr/share/terminfo" 2>/dev/null || true
        fi
        if [[ -f "$bin_dir/${bin_name}.desktop" ]]; then
            install -Dm644 "$bin_dir/${bin_name}.desktop" "$airootfs/usr/share/applications/${bin_name}.desktop"
        fi
        if [[ -f "$bin_dir/${bin_name}.1" ]]; then
            install -Dm644 "$bin_dir/${bin_name}.1" "$airootfs/usr/share/man/man1/${bin_name}.1"
        fi
    else
        log_warn "$bin_name: not found in $bin_dir (did fetch-st.sh run?)"
    fi

    # ── Rust apps ──
    for app in "${SMPLOS_APP_BINS[@]}"; do
        if [[ -f "$bin_dir/$app" ]]; then
            install -Dm755 "$bin_dir/$app" "$airootfs/usr/local/bin/$app"
            install -Dm755 "$bin_dir/$app" "$airootfs/root/smplos/bin/$app"
            log_info "$app: installed"
        else
            log_error "$app: not found in $bin_dir"
        return 1
        fi
    done

    local calendar_unit=smpl-calendar-alertd.service
    local calendar_units="$airootfs/etc/skel/.config/systemd/user"
    install -Dm644 "$bin_dir/$calendar_unit" "$calendar_units/$calendar_unit"
    install -Dm644 "$bin_dir/$calendar_unit" \
        "$airootfs/etc/skel/.local/state/smplos/calendar-service/last-installed.service"
    mkdir -p "$calendar_units/default.target.wants"
    ln -sfn "../$calendar_unit" "$calendar_units/default.target.wants/$calendar_unit"
    install -Dm644 "$bin_dir/$calendar_unit" \
        "$airootfs/root/smplos/config/systemd/user/$calendar_unit"
    mkdir -p "$airootfs/root/smplos/config/systemd/user/default.target.wants"
    ln -sfn "../$calendar_unit" \
        "$airootfs/root/smplos/config/systemd/user/default.target.wants/$calendar_unit"

    # ── micro editor ──
    if [[ -f "$bin_dir/micro" ]]; then
        install -Dm755 "$bin_dir/micro" "$airootfs/usr/local/bin/micro"
        install -Dm755 "$bin_dir/micro" "$airootfs/root/smplos/bin/micro"
        log_info "micro: installed (smpl-os fork with dynamic config reloading)"
    else
        log_warn "micro: not found in $bin_dir (will fall back to upstream pacman package)"
    fi

    # ── xr-workspace (VITURE XR virtual monitors) ──
    if [[ -f "$bin_dir/xr-workspace" ]]; then
        install -Dm755 "$bin_dir/xr-workspace"        "$airootfs/usr/local/bin/xr-workspace"
        install -Dm755 "$bin_dir/xr-workspace"        "$airootfs/root/smplos/bin/xr-workspace"
        [[ -f "$bin_dir/xrctl" ]]               && install -Dm755 "$bin_dir/xrctl"               "$airootfs/usr/local/bin/xrctl"
        [[ -f "$bin_dir/xr-game" ]]             && install -Dm755 "$bin_dir/xr-game"             "$airootfs/usr/local/bin/xr-game"
        [[ -f "$bin_dir/xr-glasses-hotplugd" ]] && install -Dm755 "$bin_dir/xr-glasses-hotplugd" "$airootfs/usr/local/bin/xr-glasses-hotplugd"
        install_xr_packaging "$airootfs"
        log_info "xr-workspace: installed (auto-launches on VITURE glasses connect)"
    else
        log_warn "xr-workspace: not found in $bin_dir (build with: build-apps.sh xr)"
    fi

    log_info "All pre-built apps installed"
}

###############################################################################
# install_xr_packaging — deploy xr-workspace's udev rule, systemd user service,
# Hyprland snippet and default config.
#
# Source of truth is the smplOS repo itself (NOT the xr-workspace build output),
# so the exact same files reach existing installs via smplos-os-update
# (sync_configs / sync_hypr_configs + the xr-glasses migration). This guarantees
# the ISO and the update path never drift. The xr-workspace repo's own
# packaging/ dir remains the upstream reference for standalone installs.
###############################################################################
install_xr_packaging() {
    local airootfs="$1"
    local udev_src="$SRC_DIR/shared/system/udev/99-viture-xr.rules"
    local unit_src="$SRC_DIR/shared/configs/systemd/user/xr-glasses.service"
    local hypr_src="$SRC_DIR/compositors/hyprland/hypr/xr-workspace.conf"
    local cfg_src="$SRC_DIR/shared/configs/xr-workspace/config.json"

    # udev rule — IMU uaccess + hotplug tag. Also deployed by the generic udev
    # loop later, but install it here too so it is present even if that runs first.
    if [[ -f "$udev_src" ]]; then
        install -Dm644 "$udev_src" "$airootfs/etc/udev/rules.d/99-viture-xr.rules"
        install -Dm644 "$udev_src" "$airootfs/root/smplos/system/udev/99-viture-xr.rules"
    fi

    # systemd user service — auto-enabled for every user via skel. The unit file
    # itself is also copied by the generic configs→skel step; the symlink below
    # is what actually enables it on first login.
    local user_dir="$airootfs/etc/skel/.config/systemd/user"
    mkdir -p "$user_dir/default.target.wants"
    if [[ -f "$unit_src" ]]; then
        install -Dm644 "$unit_src" "$user_dir/xr-glasses.service"
        # graphical-session.target is pulled in by the session; default.target
        # wants gives us auto-start on login across compositors.
        ln -sf ../xr-glasses.service "$user_dir/default.target.wants/xr-glasses.service" 2>/dev/null || true
    fi

    # Hyprland snippet — also deployed by the compositor-config step; keep here
    # so it lands even when xr is built standalone.
    if [[ -f "$hypr_src" ]]; then
        install -Dm644 "$hypr_src" "$airootfs/etc/skel/.config/hypr/xr-workspace.conf"
    fi

    # Default renderer config — also deployed by configs→skel; harmless to repeat.
    if [[ -f "$cfg_src" ]]; then
        install -Dm644 "$cfg_src" "$airootfs/etc/skel/.config/xr-workspace/config.json"
    fi
}

install_keypad_packaging() {
    local airootfs="$1"
    source "$SRC_DIR/shared/lib/smplos-keypad-units.sh"
    smplos_keypad_sync_units "$SRC_DIR/shared/configs/systemd/user" \
        "$airootfs/etc/skel/.config/systemd/user" \
        "$airootfs/etc/skel/.local/state/smplos/keypad-units"
    install -Dm644 "$SRC_DIR/shared/configs/systemd/user/control-surface.service" \
        "$airootfs/root/smplos/config/systemd/user/control-surface.service"
    smplos_mouse_sync_units "$SRC_DIR/shared/configs/systemd/user" \
        "$airootfs/etc/skel/.config/systemd/user" \
        "$airootfs/etc/skel/.local/state/smplos/mouse-units"
    install -Dm644 "$SRC_DIR/shared/configs/systemd/user/mouse-remap.service" \
        "$airootfs/root/smplos/config/systemd/user/mouse-remap.service"
}

###############################################################################
# Build the Hyprland compositor plugins (smpl-hud, ...)
#
# A Hyprland plugin only loads into the exact Hyprland build it was compiled
# against, so it is compiled here against the very hyprland package this ISO
# installs and stored under that build's ABI key in
# /usr/local/lib/smplos/plugins, where both the live session and the installed
# system load it from. The build and key logic is smplos-plugins' own, so the
# ISO and Update OS (which rebuilds after a Hyprland update) cannot drift.
#
# The plugin only adds the HUD window frames, so a failure warns instead of
# failing the ISO build; windows then keep their stock borders.
###############################################################################

# Newest package file for $1 in the offline mirror (empty when there is none).
mirror_package_file() {
    find "$OFFLINE_MIRROR_DIR" -maxdepth 1 -name "$1-[0-9]*.pkg.tar.*" ! -name '*.sig' 2>/dev/null \
        | sort -V | tail -n1
}

require_approved_hyprland_series() {
    [[ "$COMPOSITOR" == "hyprland" ]] || return 0
    local package
    package=$(mirror_package_file hyprland)
    [[ -n "$package" ]] || return 0
    # The ISO must ship the Hyprland series Update OS approves; otherwise the
    # first update on a fresh install hits a series mismatch it cannot resolve.
    local approved shipped
    approved=$(sed -n 's/^HYPRLAND_SERIES="\{0,1\}\([0-9]*\.[0-9]*\)"\{0,1\}.*/\1/p' \
        "$SRC_DIR/shared/update-policy/critical-bundle.conf" | head -n1)
    shipped=$(basename "$package" | sed -n 's/^hyprland-\(1:\)\{0,1\}\([0-9]*\.[0-9]*\)\..*/\2/p')
    if [[ -n "$approved" && "$shipped" != "$approved" && -z "${SMPLOS_ALLOW_HYPRLAND_MISMATCH:-}" ]]; then
        log_error "ISO would ship Hyprland ${shipped:-?} but the approved series is $approved (src/shared/update-policy/critical-bundle.conf)."
        log_error "Validate the new series and raise HYPRLAND_SERIES, or set SMPLOS_ALLOW_HYPRLAND_MISMATCH=1."
        exit 1
    fi
}

build_hyprland_plugins() {
    local src="$SRC_DIR/compositors/hyprland/plugins"
    [[ "$COMPOSITOR" == "hyprland" && -d "$src" ]] || return 0
    log_step "Building Hyprland plugins"

    local plugin_dir="$PROFILE_DIR/airootfs/usr/local/lib/smplos/plugins" package
    package=$(mirror_package_file hyprland)
    if [[ -z "$package" ]]; then
        log_warn "Hyprland plugins skipped: no hyprland package in the offline mirror"
        return 0
    fi

    # The headers must come from the package the ISO ships, not from whatever
    # version the repositories carry today.
    if ! retry pacman --noconfirm -Sy || ! retry pacman --noconfirm -U --needed "$package"; then
        log_warn "Hyprland plugins skipped: could not install $(basename "$package") to compile against"
        return 0
    fi

    mkdir -p "$plugin_dir"
    if SMPLOS_PLUGIN_DIR="$plugin_dir" bash "$SRC_DIR/shared/bin/smplos-plugins" sync --src "$src" \
        && compgen -G "$plugin_dir/*.so" >/dev/null; then
        log_info "Hyprland plugins built for $(basename "$package")"
    else
        rm -rf "$plugin_dir"
        log_warn "Hyprland plugins skipped: the build failed (see above); windows keep their stock borders"
    fi
}

###############################################################################
# Configure Airootfs
###############################################################################

setup_kiosk_airootfs() {
    log_step "Configuring kiosk airootfs"
    local airootfs="$PROFILE_DIR/airootfs"

    mkdir -p "$airootfs/root/smplos-kiosk" "$airootfs/var/cache/smplos/mirror" \
        "$airootfs/etc/systemd/system/getty@tty1.service.d"
    log_info "Copying offline repository into airootfs..."
    cp -r --reflink=auto "$OFFLINE_MIRROR_DIR" "$airootfs/var/cache/smplos/mirror/offline"

    cp -r "$SRC_DIR/kiosk/overlay" "$airootfs/root/smplos-kiosk/overlay"
    cp "$SRC_DIR/kiosk/packages.txt" "$SRC_DIR/kiosk/packages-aur.txt" "$SRC_DIR/kiosk/packages-local.txt" "$airootfs/root/smplos-kiosk/"
    cp /build/app-binaries/st-wl /build/app-binaries/st-wl.info "$airootfs/root/smplos-kiosk/overlay/" \
        || log_error "st-wl missing from /build/app-binaries (did fetch-st.sh run?)"
    cp "$SRC_DIR/kiosk/kiosk-install" "$airootfs/root/.automated_script.sh"
    chmod +x "$airootfs/root/.automated_script.sh"

    cat > "$airootfs/etc/systemd/system/getty@tty1.service.d/autologin.conf" << 'AUTOLOGIN'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear %I 38400 linux
AUTOLOGIN
    # The live ISO cannot run systemd-coredump; mask its register unit to avoid a boot-time dependency failure
    ln -sf /dev/null "$airootfs/etc/systemd/system/systemd-coredump-register.service"
    echo "smplos-kiosk" > "$airootfs/etc/hostname"
    echo "LANG=en_US.UTF-8" > "$airootfs/etc/locale.conf"
}

setup_airootfs() {
    log_step "Configuring airootfs"
    
    local airootfs="$PROFILE_DIR/airootfs" lib
    local skel="$airootfs/etc/skel"
    
    # Create directories
    mkdir -p "$skel/.config"
    mkdir -p "$airootfs/usr/local/bin"

    # 1. Populate /etc/skel from src/shared/skel (dotfiles)
    if [[ -d "$SRC_DIR/shared/skel" ]]; then
       log_info "Populating /etc/skel from src/shared/skel..."
       cp -r "$SRC_DIR/shared/skel/"* "$skel/" 2>/dev/null || true
    fi

    # 2. Populate /etc/skel/.config from src/shared/configs
    if [[ -d "$SRC_DIR/shared/configs" ]]; then
        log_info "Populating /etc/skel/.config from src/shared/configs..."
        cp -r "$SRC_DIR/shared/configs/"* "$skel/.config/" 2>/dev/null || true
    fi
    install_keypad_packaging "$airootfs"

    mkdir -p "$airootfs/root/smplos/install/helpers"
    mkdir -p "$airootfs/root/smplos/config"
    mkdir -p "$airootfs/root/smplos/branding/plymouth"
    mkdir -p "$airootfs/opt/appimages"
    mkdir -p "$airootfs/opt/flatpaks"
    mkdir -p "$airootfs/var/cache/smplos/mirror"

    stage_selected_app_formats "$airootfs" || return 1

    # ── Bundle Whisper AI models for offline dictation ──────────────────────────
    local whisper_cache="$CACHE_DIR/models/whisper"
    local bundled_any=false
    if [[ -d "$whisper_cache" ]]; then
        for model_dir in "$whisper_cache"/*/; do
            local mname
            mname=$(basename "$model_dir")
            if [[ -f "$model_dir/model.bin" ]]; then
                log_info "Bundling Whisper ${mname} model into ISO"
                local whisper_dest="$airootfs/usr/share/smplos/models/whisper/${mname}"
                mkdir -p "$whisper_dest"
                cp "$model_dir/"* "$whisper_dest/"
                # Also stage for installer (post-install deploys to installed system)
                mkdir -p "$airootfs/root/smplos/models/whisper/${mname}"
                cp "$model_dir/"* "$airootfs/root/smplos/models/whisper/${mname}/"
                log_info "  ${mname}: $(du -sh "$whisper_dest" | cut -f1)"
                bundled_any=true
            fi
        done
    fi
    if ! $bundled_any; then
        log_warn "No Whisper models cached — dictation will require online setup"
    fi

    # ── Default voxtype config (dictation) ────────────────────────────────────
    log_info "Deploying default voxtype config"
    mkdir -p "$skel/.config/voxtype"
    cat > "$skel/.config/voxtype/config.toml" << 'VOXCFG'
# Voxtype configuration for smplOS
# Local AI speech-to-text -- fully offline, no cloud.
# Press SUPER+CTRL+X to start/stop dictation.

# Use compositor keybindings instead of built-in hotkey
[hotkey]
enabled = false

state_file = "auto"

[whisper]
model = "base"
language = "auto"

[output]
mode = "type"
fallback_to_clipboard = true
append_text = " "

[output.notification]
on_transcription = true

[audio]
device = "auto"
sample_rate = 16000
max_duration_secs = 60

[audio.feedback]
enabled = true
theme = "default"
VOXCFG
    # Also stage for installer
    mkdir -p "$airootfs/root/smplos/config/voxtype"
    cp "$skel/.config/voxtype/config.toml" "$airootfs/root/smplos/config/voxtype/config.toml"
    
    # Copy offline mirror into airootfs
    # Uses --reflink=auto for CoW on supported filesystems (avoids real duplication)
    # Can't use symlinks — mkarchiso rejects paths outside airootfs
    log_info "Copying offline repository into airootfs..."
    cp -r --reflink=auto "$OFFLINE_MIRROR_DIR" "$airootfs/var/cache/smplos/mirror/offline"
    
    # Copy shared bin scripts
    if [[ -d "$SRC_DIR/shared/bin" ]]; then
        log_info "Copying shared scripts"
        cp -r "$SRC_DIR/shared/bin/"* "$airootfs/usr/local/bin/" 2>/dev/null || true
        chmod +x "$airootfs/usr/local/bin/"* 2>/dev/null || true
        
        # Also stage scripts for the installer to deploy to the installed system
        mkdir -p "$airootfs/root/smplos/bin"
        cp -r "$SRC_DIR/shared/bin/"* "$airootfs/root/smplos/bin/" 2>/dev/null || true
        chmod +x "$airootfs/root/smplos/bin/"* 2>/dev/null || true
    fi

    # Copy shared shell libraries and Python helpers (NOT executable — must not go in bin)
    if [[ -d "$SRC_DIR/shared/lib" ]]; then
        log_info "Copying shared shell libraries"
        mkdir -p "$airootfs/usr/local/lib/smplos" "$airootfs/root/smplos/lib"
        for lib in "$SRC_DIR/shared/lib/"*.sh "$SRC_DIR/shared/lib/"*.py; do
            [[ -f "$lib" ]] || continue
            install -m644 "$lib" "$airootfs/usr/local/lib/smplos/" || return 1
            install -m644 "$lib" "$airootfs/root/smplos/lib/" || return 1
        done
    fi

    # Copy AppCompat profiles (the compatibility database for Windows apps)
    if [[ -d "$SRC_DIR/shared/appcompat" ]]; then
        log_info "Copying appcompat profiles"
        mkdir -p "$airootfs/usr/local/share/smplos/appcompat" "$airootfs/root/smplos/appcompat"
        cp "$SRC_DIR/shared/appcompat/"*.profile "$airootfs/usr/local/share/smplos/appcompat/" 2>/dev/null || true
        cp "$SRC_DIR/shared/appcompat/"*.profile "$airootfs/root/smplos/appcompat/" 2>/dev/null || true
        chmod 644 "$airootfs/usr/local/share/smplos/appcompat/"*.profile 2>/dev/null || true
    fi

    # Copy AppCompat profiles (the compatibility database for Windows apps)
    if [[ -d "$SRC_DIR/shared/appcompat" ]]; then
        log_info "Copying appcompat profiles"
        mkdir -p "$airootfs/usr/local/share/smplos/appcompat" "$airootfs/root/smplos/appcompat"
        cp "$SRC_DIR/shared/appcompat/"*.profile "$airootfs/usr/local/share/smplos/appcompat/" 2>/dev/null || true
        cp "$SRC_DIR/shared/appcompat/"*.profile "$airootfs/root/smplos/appcompat/" 2>/dev/null || true
        chmod 644 "$airootfs/usr/local/share/smplos/appcompat/"*.profile 2>/dev/null || true
    fi
    
    # Deploy shared web app .desktop files and icons (available in all editions)
    if [[ -d "$SRC_DIR/shared/applications" ]]; then
        log_info "Deploying shared web app entries"
        mkdir -p "$skel/.local/share/applications"
        cp "$SRC_DIR/shared/applications/"*.desktop "$skel/.local/share/applications/" 2>/dev/null || true
        mkdir -p "$airootfs/root/smplos/applications"
        cp "$SRC_DIR/shared/applications/"*.desktop "$airootfs/root/smplos/applications/" 2>/dev/null || true
        if [[ -d "$SRC_DIR/shared/applications/icons/hicolor" ]]; then
            mkdir -p "$airootfs/usr/share/icons"
            cp -r "$SRC_DIR/shared/applications/icons/hicolor" "$airootfs/usr/share/icons/"
            mkdir -p "$airootfs/root/smplos/icons/hicolor"
            cp -r "$SRC_DIR/shared/applications/icons/hicolor/"* "$airootfs/root/smplos/icons/hicolor/"
        fi
    fi
    
    # Deploy custom os-release (so fastfetch shows "smplOS" not "Arch Linux")
    if [[ -f "$SRC_DIR/shared/system/os-release" ]]; then
        log_info "Deploying custom os-release (v${BUILD_VERSION})"
        mkdir -p "$airootfs/etc"
        sed "s/@BUILD_VERSION@/${BUILD_VERSION}/g" \
            "$SRC_DIR/shared/system/os-release" > "$airootfs/etc/os-release"
        # Also stage for installer to deploy to installed system
        mkdir -p "$airootfs/root/smplos/system"
        sed "s/@BUILD_VERSION@/${BUILD_VERSION}/g" \
            "$SRC_DIR/shared/system/os-release" > "$airootfs/root/smplos/system/os-release"
    fi

    # Deploy dconf overrides (system-wide GSettings defaults, e.g. Nemo keybindings)
    if [[ -d "$SRC_DIR/shared/system/dconf" ]]; then
        log_info "Deploying dconf overrides"
        mkdir -p "$airootfs/etc/dconf/db/local.d"
        mkdir -p "$airootfs/etc/dconf/profile"
        cp "$SRC_DIR/shared/system/dconf/"* "$airootfs/etc/dconf/db/local.d/" 2>/dev/null || true

        # dconf profile: tells dconf to check user db first, then local overrides
        cat > "$airootfs/etc/dconf/profile/user" << 'DCONF_PROFILE'
user-db:user
system-db:local
DCONF_PROFILE

        # Also stage for installer
        mkdir -p "$airootfs/root/smplos/system/dconf"
        cp "$SRC_DIR/shared/system/dconf/"* "$airootfs/root/smplos/system/dconf/" 2>/dev/null || true
    fi

    # Deploy udev rules (e.g. MTP device access without gphoto2 conflicts)
    if [[ -d "$SRC_DIR/shared/system/udev" ]]; then
        log_info "Deploying udev rules"
        mkdir -p "$airootfs/etc/udev/rules.d"
        cp "$SRC_DIR/shared/system/udev/"*.rules "$airootfs/etc/udev/rules.d/" 2>/dev/null || true
        
        # Also stage for installer to deploy to installed system
        mkdir -p "$airootfs/root/smplos/system/udev"
        cp "$SRC_DIR/shared/system/udev/"*.rules "$airootfs/root/smplos/system/udev/" 2>/dev/null || true
    fi

    # Stage system units and journald drop-ins (GPU fault recorder) for the installer
    for kind in systemd journald; do
        if [[ -d "$SRC_DIR/shared/system/$kind" ]]; then
            mkdir -p "$airootfs/root/smplos/system/$kind"
            cp "$SRC_DIR/shared/system/$kind/"* "$airootfs/root/smplos/system/$kind/"
        fi
    done
    
    # smplOS fonts (keypad cheatsheet icons): the live user's font dir, and
    # the installer's copy (install.sh -> ~/.local/share/fonts/smplos/)
    if compgen -G "$SRC_DIR/shared/fonts/*.ttf" >/dev/null; then
        log_info "Copying smplOS fonts"
        local _font
        for _font in "$SRC_DIR/shared/fonts/"*.ttf "$SRC_DIR/shared/fonts/keypad-icons/LICENSE-tabler-icons.txt"; do
            install -Dm644 "$_font" "$skel/.local/share/fonts/smplos/$(basename "$_font")"
            install -Dm644 "$_font" "$airootfs/root/smplos/fonts/$(basename "$_font")"
        done
    fi

    # Deploy default wallpaper (default theme: first sorted background)
    local default_theme="matrix-hud"
    if [[ -d "$SRC_DIR/shared/themes/$default_theme/backgrounds" ]]; then
        log_info "Deploying default wallpaper"
        local default_bg=$(find "$SRC_DIR/shared/themes/$default_theme/backgrounds" -maxdepth 1 -type f \( -name '*.jpg' -o -name '*.png' \) | sort | head -1)  # still only; live video is a theme background
        if [[ -n "$default_bg" ]]; then
            local ext="${default_bg##*.}"
            # To skel (for live ISO session)
            mkdir -p "$skel/Pictures/Wallpapers"
            cp "$default_bg" "$skel/Pictures/Wallpapers/default.$ext"
            # To smplos install path (for installed system via install.sh)
            mkdir -p "$airootfs/root/smplos/wallpapers"
            cp "$default_bg" "$airootfs/root/smplos/wallpapers/default.$ext"
        fi
    fi

    # Deploy theme system
    if [[ -d "$SRC_DIR/shared/themes" ]]; then
        log_info "Deploying theme system"
        
        # Stock themes — each is self-contained with pre-baked configs
        # Skip _templates (dev-only, not needed at runtime)
        local smplos_data="$airootfs/root/smplos"
        mkdir -p "$smplos_data/themes"
        for theme_dir in "$SRC_DIR/shared/themes"/*/; do
            [[ "$(basename "$theme_dir")" == _* ]] && continue
            cp -r "$theme_dir" "$smplos_data/themes/"
        done
        
        # Also to skel for live session
        local smplos_skel_data="$skel/.local/share/smplos"
        mkdir -p "$smplos_skel_data/themes"
        cp -r "$smplos_data/themes/"* "$smplos_skel_data/themes/"

        # Deploy DC highlighters bundle (stock syntax colors for theme-set-dc)
        if [[ -f "$SRC_DIR/shared/configs/smplos/dc-highlighters.json" ]]; then
            log_info "Deploying DC highlighters bundle"
            cp "$SRC_DIR/shared/configs/smplos/dc-highlighters.json" "$smplos_data/dc-highlighters.json"
            cp "$SRC_DIR/shared/configs/smplos/dc-highlighters.json" "$smplos_skel_data/dc-highlighters.json"
        fi
        
        # Pre-set the default theme as the active theme for live session
        # Each theme ships all its configs pre-baked, just copy the whole dir
        mkdir -p "$skel/.config/smplos/current/theme"
        echo "$default_theme" > "$skel/.config/smplos/current/theme.name"
        cp -r "$SRC_DIR/shared/themes/$default_theme/"* "$skel/.config/smplos/current/theme/"
        
        # Link pre-baked configs into app config dirs for live session
        local theme_src="$SRC_DIR/shared/themes/$default_theme"
        install -Dm644 "$theme_src/nemo.css" "$skel/.config/smplos/nemo-theme.css"
        mkdir -p "$skel/.config/hypr" && cp "$theme_src/hyprland.conf" "$skel/.config/hypr/theme.conf" 2>/dev/null || true
        cp "$theme_src/hyprlock.conf" "$skel/.config/hypr/hyprlock-theme.conf" 2>/dev/null || true
        mkdir -p "$skel/.config/foot" && cp "$theme_src/foot.ini" "$skel/.config/foot/theme.ini" 2>/dev/null || true
        # Rofi theme (single file used by launcher + all dialogs)
        mkdir -p "$skel/.config/rofi"
        cp "$theme_src/smplos-launcher.rasi" "$skel/.config/rofi/smplos-launcher.rasi" 2>/dev/null || true
        # st -- no config file to copy, colors applied at runtime via OSC escape sequences
        mkdir -p "$skel/.config/btop/themes" && cp "$theme_src/btop.theme" "$skel/.config/btop/themes/current.theme" 2>/dev/null || true
        # Fish shell theme colors
        mkdir -p "$skel/.config/fish" && cp "$theme_src/fish.theme" "$skel/.config/fish/theme.fish" 2>/dev/null || true
        # micro text editor colorscheme
        mkdir -p "$skel/.config/micro/colorschemes" && cp "$theme_src/micro.theme" "$skel/.config/micro/colorschemes/smplos.micro" 2>/dev/null || true
        # Browser (Brave/Chromium) -- set toolbar color via managed policy
        local browser_bg
        browser_bg=$(grep '^background' "$theme_src/colors.toml" | sed 's/.*"\(#[0-9a-fA-F]*\)".*/\1/')
        if [[ -n "$browser_bg" ]]; then
            local policy="{\"BrowserThemeColor\": \"$browser_bg\", \"BackgroundModeEnabled\": false}"
            mkdir -p "$airootfs/etc/brave/policies/managed"
            echo "$policy" > "$airootfs/etc/brave/policies/managed/color.json"
            mkdir -p "$airootfs/etc/chromium/policies/managed"
            echo "$policy" > "$airootfs/etc/chromium/policies/managed/color.json"
        fi
        # Dunst: concatenate core settings + theme colors
        local dunst_core="$SRC_DIR/shared/configs/dunst/dunstrc"
        if [[ -f "$SRC_DIR/compositors/$COMPOSITOR/configs/dunst/dunstrc" ]]; then
            dunst_core="$SRC_DIR/compositors/$COMPOSITOR/configs/dunst/dunstrc"
        fi
        if [[ -f "$dunst_core" ]]; then
            mkdir -p "$skel/.config/dunst"
            # dunstrc.base = pristine core (what theme-set re-composes from
            # when switching themes). dunstrc = composed (core + theme),
            # which is the path dunst actually reads at startup.
            cp "$dunst_core" "$skel/.config/dunst/dunstrc.base"
            cat "$dunst_core" "$theme_src/dunstrc.theme" > "$skel/.config/dunst/dunstrc"
        fi
    fi
    
    # Deploy release config — tells smplos-os-update where to fetch OS updates
    # Set SMPLOS_GITHUB_REPO to owner/repo before publishing the repository.
    mkdir -p "$airootfs/etc"
    cat > "$airootfs/etc/smplos-release.conf" << 'RELCONF'
# smplOS Release Configuration
# Configures the git-based update system (smplos-os-update).
# The repo is cloned to ~/.local/share/smplos/repo/ and updated via git pull.
SMPLOS_GITHUB_REPO="smpl-os/smplos"
RELCONF
    log_info "Release config deployed (/etc/smplos-release.conf)"

    # Copy compositor configurations
    local compositor_dir="$SRC_DIR/compositors/$COMPOSITOR"
    if [[ -d "$compositor_dir" ]]; then
        if [[ -d "$compositor_dir/hypr" ]]; then
            log_info "Copying Hyprland configuration"
            mkdir -p "$skel/.config/hypr"
            cp -r "$compositor_dir/hypr/"* "$skel/.config/hypr/"
        fi
        
        if [[ -d "$compositor_dir/configs" ]]; then
            cp -r "$compositor_dir/configs/"* "$skel/.config/" 2>/dev/null || true
        fi
    fi

    # Copy shared bindings.conf into the compositor config dir
    # This file is the single source of truth for keybindings across compositors
    if [[ -f "$SRC_DIR/shared/configs/smplos/bindings.conf" ]]; then
        log_info "Copying shared bindings.conf"
        mkdir -p "$skel/.config/hypr" "$skel/.config/smplos"
        cp "$SRC_DIR/shared/configs/smplos/bindings.conf" "$skel/.config/hypr/bindings.conf"
        cp "$SRC_DIR/shared/configs/smplos/bindings.conf" "$skel/.config/smplos/bindings.conf"
    fi

    # Copy messengers.conf (default messenger apps for toggle keybindings)
    if [[ -f "$SRC_DIR/shared/configs/smplos/messengers.conf" ]]; then
        log_info "Copying messengers.conf"
        mkdir -p "$skel/.config/smplos"
        cp "$SRC_DIR/shared/configs/smplos/messengers.conf" "$skel/.config/smplos/messengers.conf"
        # Create empty placeholder so Hyprland source doesn't fail before generator runs
        touch "$skel/.config/hypr/messenger-bindings.conf"
    fi

    # Copy bar.conf (default taskbar settings: workspace count, style, etc.)
    if [[ -f "$SRC_DIR/shared/configs/smplos/bar.conf" ]]; then
        log_info "Copying bar.conf"
        mkdir -p "$skel/.config/smplos"
        cp "$SRC_DIR/shared/configs/smplos/bar.conf" "$skel/.config/smplos/bar.conf"
    fi
    
    # Copy installer (gum-based configurator + helpers)
    if [[ -d "$SRC_DIR/shared/installer" ]]; then
        log_info "Copying smplOS installer stack"
        
        # Copy configurator
        cp "$SRC_DIR/shared/installer/configurator" "$airootfs/root/configurator"
        chmod +x "$airootfs/root/configurator"
        
        # Copy helpers
        cp -r "$SRC_DIR/shared/installer/helpers/"* "$airootfs/root/smplos/install/helpers/"

        # Copy hardware detection scripts (run post-install for GPU driver setup)
        if [[ -d "$SRC_DIR/shared/installer/config/hardware" ]]; then
            mkdir -p "$airootfs/root/smplos/install/config/hardware"
            cp "$SRC_DIR/shared/installer/config/hardware/"*.sh \
                "$airootfs/root/smplos/install/config/hardware/"
            chmod +x "$airootfs/root/smplos/install/config/hardware/"*.sh
        fi
        
        # Copy post-install script
        cp "$SRC_DIR/shared/installer/install.sh" "$airootfs/root/smplos/install.sh"
        chmod +x "$airootfs/root/smplos/install.sh"
        
        # Copy automated script
        cp "$SRC_DIR/shared/installer/automated_script.sh" "$airootfs/root/.automated_script.sh"
        chmod +x "$airootfs/root/.automated_script.sh"
    fi

    # Copy package lists so the configurator can read them at install time
    # Merge shared + compositor packages into a single list (the configurator reads one file)
    local compositor_dir="$SRC_DIR/compositors/$COMPOSITOR"
    log_info "Merging shared + compositor package lists for installer"
    : > "$airootfs/root/smplos/packages.txt"  # start empty
    if [[ -f "$SRC_DIR/shared/packages.txt" ]]; then
        cat "$SRC_DIR/shared/packages.txt" >> "$airootfs/root/smplos/packages.txt"
    fi
    if [[ -f "$compositor_dir/packages.txt" ]]; then
        cat "$compositor_dir/packages.txt" >> "$airootfs/root/smplos/packages.txt"
    fi
    # Merge shared + compositor AUR package lists
    : > "$airootfs/root/smplos/packages-aur.txt"  # start empty
    if [[ -f "$SRC_DIR/shared/packages-aur.txt" ]]; then
        cat "$SRC_DIR/shared/packages-aur.txt" >> "$airootfs/root/smplos/packages-aur.txt"
    fi
    if [[ -f "$compositor_dir/packages-aur.txt" ]]; then
        cat "$compositor_dir/packages-aur.txt" >> "$airootfs/root/smplos/packages-aur.txt"
    fi
    # Copy edition extra packages if building with editions (merge all stacked editions)
    if [[ -n "${EDITIONS:-}" ]]; then
        : > "$airootfs/root/smplos/packages-extra.txt"
        IFS=',' read -ra _eds <<< "$EDITIONS"
        for _ed in "${_eds[@]}"; do
            if [[ -f "$SRC_DIR/editions/$_ed/packages-extra.txt" ]]; then
                log_info "Merging edition ($_ed) extra packages"
                cat "$SRC_DIR/editions/$_ed/packages-extra.txt" >> "$airootfs/root/smplos/packages-extra.txt"
            fi
        done
    fi
    # Append edition AUR extras to merged AUR list
    if [[ -n "${EDITIONS:-}" ]]; then
        IFS=',' read -ra _eds <<< "$EDITIONS"
        for _ed in "${_eds[@]}"; do
            if [[ -f "$SRC_DIR/editions/$_ed/packages-aur-extra.txt" ]]; then
                log_info "Appending edition ($_ed) AUR packages"
                cat "$SRC_DIR/editions/$_ed/packages-aur-extra.txt" >> "$airootfs/root/smplos/packages-aur.txt"
            fi
        done
    fi

    # Deploy edition-specific .desktop files and icons
    if [[ -n "${EDITIONS:-}" ]]; then
        IFS=',' read -ra _eds <<< "$EDITIONS"
        for _ed in "${_eds[@]}"; do
            local ed_dir="$SRC_DIR/editions/$_ed"
            # .desktop files → skel + smplos data
            if [[ -d "$ed_dir/applications" ]]; then
                log_info "Deploying edition ($_ed) desktop entries"
                mkdir -p "$skel/.local/share/applications"
                cp "$ed_dir/applications/"*.desktop "$skel/.local/share/applications/" 2>/dev/null || true
                mkdir -p "$airootfs/root/smplos/applications"
                cp "$ed_dir/applications/"*.desktop "$airootfs/root/smplos/applications/" 2>/dev/null || true
            fi
            # Icons → system icon theme (hicolor)
            if [[ -d "$ed_dir/icons/hicolor" ]]; then
                log_info "Deploying edition ($_ed) icons"
                mkdir -p "$airootfs/usr/share/icons"
                cp -r "$ed_dir/icons/hicolor" "$airootfs/usr/share/icons/"
                # Also to smplos data for installer to deploy
                mkdir -p "$airootfs/root/smplos/icons/hicolor"
                cp -r "$ed_dir/icons/hicolor/"* "$airootfs/root/smplos/icons/hicolor/"
            fi
        done
    fi
    
    # Mask Plymouth services on the live ISO so plymouthd doesn't start.
    # Plymouth is in packages.txt so archinstall installs it to the target,
    # but we must prevent it from running during live boot (crashes VMs).
    local sysd="$airootfs/etc/systemd/system"
    ln -sf /dev/null "$sysd/plymouth-start.service" 2>/dev/null || true
    ln -sf /dev/null "$sysd/plymouth-read-write.service" 2>/dev/null || true
    ln -sf /dev/null "$sysd/plymouth-quit.service" 2>/dev/null || true
    ln -sf /dev/null "$sysd/plymouth-quit-wait.service" 2>/dev/null || true
    log_info "Plymouth services masked on live ISO"

    # Copy Plymouth theme files to post-install staging area.
    local branding_plymouth="$SRC_DIR/shared/configs/smplos/branding/plymouth"
    if [[ -d "$branding_plymouth" ]]; then
        log_info "Staging Plymouth theme for post-install use"
        cp -r "$branding_plymouth/"* "$airootfs/root/smplos/branding/plymouth/"
    fi
    
    # Font cache hook: rebuild fc-cache after font packages install
    # This eliminates the ~3s cold-start penalty on first terminal launch
    mkdir -p "$airootfs/etc/pacman.d/hooks"
    cat > "$airootfs/etc/pacman.d/hooks/90-fc-cache.hook" << 'FCHOOK'
[Trigger]
Type = Package
Operation = Install
Operation = Upgrade
Target = ttf-*
Target = otf-*
Target = noto-fonts*

[Action]
Description = Rebuilding font cache...
When = PostTransaction
Exec = /usr/bin/fc-cache -f
FCHOOK
    log_info "Font cache pacman hook installed"

    # Copy configs for post-install
    if [[ -d "$SRC_DIR/shared/configs" ]]; then
        cp -r "$SRC_DIR/shared/configs/"* "$airootfs/root/smplos/config/" 2>/dev/null || true
    fi
    if [[ -d "$compositor_dir/hypr" ]]; then
        mkdir -p "$airootfs/root/smplos/config/hypr"
        cp -r "$compositor_dir/hypr/"* "$airootfs/root/smplos/config/hypr/" 2>/dev/null || true
    fi
    # Copy shared bindings.conf into post-install hypr config
    if [[ -f "$SRC_DIR/shared/configs/smplos/bindings.conf" ]]; then
        mkdir -p "$airootfs/root/smplos/config/hypr" "$airootfs/root/smplos/config/smplos"
        cp "$SRC_DIR/shared/configs/smplos/bindings.conf" "$airootfs/root/smplos/config/hypr/bindings.conf"
        cp "$SRC_DIR/shared/configs/smplos/bindings.conf" "$airootfs/root/smplos/config/smplos/bindings.conf"
    fi
    # Copy messengers.conf into post-install store
    if [[ -f "$SRC_DIR/shared/configs/smplos/messengers.conf" ]]; then
        cp "$SRC_DIR/shared/configs/smplos/messengers.conf" "$airootfs/root/smplos/config/smplos/messengers.conf"
        touch "$airootfs/root/smplos/config/hypr/messenger-bindings.conf"
    fi
    # Copy shared configs (dunst, etc.) into post-install store
    if [[ -d "$SRC_DIR/shared/configs/dunst" ]]; then
        mkdir -p "$airootfs/root/smplos/config/dunst"
        cp -r "$SRC_DIR/shared/configs/dunst/"* "$airootfs/root/smplos/config/dunst/" 2>/dev/null || true
    fi
    # Copy other compositor configs (share-picker, etc.)
    if [[ -d "$compositor_dir/configs" ]]; then
        cp -r "$compositor_dir/configs/"* "$airootfs/root/smplos/config/" 2>/dev/null || true
    fi
    
    # Setup systemd services
    setup_services "$airootfs"
    
    # Setup helper scripts
    setup_helper_scripts "$airootfs"
    
    log_info "Airootfs configured"
}

setup_services() {
    local airootfs="$1"
    
    log_info "Setting up systemd services"

    # Local printing activates on demand; Avahi resolves DNS-SD printers.
    mkdir -p "$airootfs/etc/systemd/system/sockets.target.wants" \
        "$airootfs/etc/systemd/system/multi-user.target.wants"
    ln -sf /usr/lib/systemd/system/cups.socket \
        "$airootfs/etc/systemd/system/sockets.target.wants/cups.socket"
    ln -sf /usr/lib/systemd/system/avahi-daemon.service \
        "$airootfs/etc/systemd/system/multi-user.target.wants/avahi-daemon.service"
    
    mkdir -p "$airootfs/etc/systemd/system/getty@tty1.service.d"
    
    # Enable NetworkManager
    ln -sf /usr/lib/systemd/system/NetworkManager.service \
        "$airootfs/etc/systemd/system/multi-user.target.wants/NetworkManager.service" 2>/dev/null || true
    
    # Enable iptsd for Microsoft Surface touch support
    ln -sf /usr/lib/systemd/system/iptsd.service \
        "$airootfs/etc/systemd/system/multi-user.target.wants/iptsd.service" 2>/dev/null || true

    # Enable Mullvad VPN daemon (installed via src/shared/pkgbuilds/mullvad-vpn-bin).
    # CLI and GUI need the daemon running to talk to it. This does NOT auto-connect
    # -- the user must still `mullvad account login` and `mullvad connect`.
    # The sibling mullvad-early-boot-blocking.service (network kill-switch) is
    # intentionally NOT enabled by default: it would block all traffic until the
    # user has logged into their account.
    ln -sf /usr/lib/systemd/system/mullvad-daemon.service \
        "$airootfs/etc/systemd/system/multi-user.target.wants/mullvad-daemon.service" 2>/dev/null || true
    
    # Auto-login on tty1
    cat > "$airootfs/etc/systemd/system/getty@tty1.service.d/autologin.conf" << 'AUTOLOGIN'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear %I 38400 linux
AUTOLOGIN

    echo "smplos" > "$airootfs/etc/hostname"
    echo "LANG=en_US.UTF-8" > "$airootfs/etc/locale.conf"
    echo "en_US.UTF-8 UTF-8" >> "$airootfs/etc/locale.gen"

    # Boot log service: auto-saves dmesg + journal to Ventoy partition after boot
    # Only activates when /dev/disk/by-label/Ventoy exists (i.e. booted from Ventoy USB)
    cat > "$airootfs/etc/systemd/system/smplos-boot-log.service" << 'BOOTLOGSVC'
[Unit]
Description=Save boot log to Ventoy disk (smplOS debug)
After=local-fs.target systemd-journald.service
ConditionPathExists=/dev/disk/by-label/Ventoy

[Service]
Type=oneshot
ExecStart=/usr/local/bin/smplos-boot-log
StandardOutput=journal
StandardError=journal
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
BOOTLOGSVC
    ln -sf /etc/systemd/system/smplos-boot-log.service \
        "$airootfs/etc/systemd/system/multi-user.target.wants/smplos-boot-log.service" 2>/dev/null || true

    # Enable systemd user units (app cache builder)
    local skel="$airootfs/etc/skel"
    local user_wants="$skel/.config/systemd/user/default.target.wants"
    mkdir -p "$user_wants"
    ln -sf ../smplos-app-cache.service "$user_wants/smplos-app-cache.service" 2>/dev/null || true
    ln -sf ../smplos-app-cache.path "$user_wants/smplos-app-cache.path" 2>/dev/null || true
    ln -sf ../smplos-openchamber-theme.path "$user_wants/smplos-openchamber-theme.path" 2>/dev/null || true

    # Voxtype dictation daemon (systemd user service)
    # Service file lives in skel so it's available to all users.
    # dictation-prime will set up the HF cache on first use.
    local user_dir="$skel/.config/systemd/user"
    cat > "$user_dir/voxtype.service" << 'VOXSVC'
[Unit]
Description=Voxtype local AI dictation daemon
Documentation=https://github.com/peteonrails/voxtype
After=graphical-session.target

[Service]
ExecStart=/usr/bin/voxtype daemon
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
VOXSVC
    # Don't auto-enable — dictation-prime handles this on first use
    # so the daemon doesn't start before the model cache is primed

    # sync-center daemon (systemd user service — auto-enabled for all users)
    cat > "$user_dir/sync-center-daemon.service" << 'SYNCSVC'
[Unit]
Description=smplOS Sync Center daemon
After=graphical-session.target

[Service]
Type=simple
ExecStart=/usr/local/bin/sync-center-daemon
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
SYNCSVC
    ln -sf ../sync-center-daemon.service "$user_wants/sync-center-daemon.service" 2>/dev/null || true

    # hypridle (idle daemon: lock / DPMS / suspend timeouts)
    # The unit file itself is shipped by the `hypridle` Arch package to
    # /usr/lib/systemd/user/hypridle.service and declares
    # `WantedBy=graphical-session.target`, so the wants symlink must live in
    # `graphical-session.target.wants` (NOT default.target.wants). Hyprland is
    # started without a session manager: smplos-session-services (autostart)
    # starts smplos-session.target, shipped to skel with the shared configs,
    # which activates that target at every login. Enabling it removes
    # the historical failure mode where `exec-once = hypridle` fired once per
    # session and, if hypridle ever died, Settings would keep advertising
    # timeouts that never actually fired.
    local user_graphical_wants="$skel/.config/systemd/user/graphical-session.target.wants"
    mkdir -p "$user_graphical_wants"
    ln -sf /usr/lib/systemd/user/hypridle.service \
        "$user_graphical_wants/hypridle.service" 2>/dev/null || true

    # Macro keypad app (control-surface.service) ships with the shared configs
    # but is deliberately NOT enabled: udev starts it when a keypad is plugged
    # in and BindsTo= stops it on unplug (KEYPAD.md).
}

setup_helper_scripts() {
    local airootfs="$1"
    
    # Flatpak first-boot setup: add Flathub remote and install listed apps
    cat > "$airootfs/usr/local/bin/smplos-flatpak-setup" << 'FLATPAKSETUP'
#!/bin/bash
# Install Flatpak apps from the bundled list (requires internet)

FLATPAK_LIST="/opt/flatpaks/install-online.txt"
MARKER="$HOME/.config/smplos-flatpak-done"
LOG="$HOME/.cache/smplos/flatpak-setup.log"

mkdir -p "$(dirname "$LOG")"
exec &> >(tee -a "$LOG")

# Let sandboxed Flatpak apps read removable drives. Flatpak gives each app its
# own mount namespace with a private /run, so USB sticks that udisks mounts
# under /run/media are invisible inside the sandbox (they look empty) unless we
# explicitly bind the removable-media tree in. Applies globally to every
# Flatpak (idempotent), and runs on every login so it also covers apps the user
# installs later. Note: an app already running when a drive is plugged in must
# still be relaunched to pick up the new mount (sandbox mount snapshot).
if command -v flatpak &>/dev/null; then
    flatpak override --user --filesystem=/run/media 2>/dev/null || true
    flatpak override --user --filesystem=/media 2>/dev/null || true
fi

[[ -f "$MARKER" ]] && { echo "Flatpak setup already done"; exit 0; }
[[ -f "$FLATPAK_LIST" ]] || { echo "No flatpak list at $FLATPAK_LIST"; exit 0; }

echo "==> smplos-flatpak-setup starting at $(date)"

# Wait for network (up to 30s)
for i in $(seq 1 30); do
    if ping -c1 -W1 flathub.org &>/dev/null; then
        echo "Network available"
        break
    fi
    [[ $i -eq 30 ]] && { echo "No network after 30s, will retry next login"; exit 0; }
    sleep 1
done

flatpak remote-add --if-not-exists --user flathub https://dl.flathub.org/repo/flathub.flatpakrepo || {
    echo "ERROR: Failed to add Flathub remote"
    exit 0
}

installed=0
failed=0
while IFS= read -r app_id; do
    [[ -z "$app_id" || "$app_id" == \#* ]] && continue
    echo "Installing Flatpak: $app_id"
    if flatpak install --noninteractive --user flathub "$app_id" 2>&1; then
        installed=$((installed + 1))
        # Rename the desktop entry to include (Flatpak) suffix
        local_desktop="$HOME/.local/share/flatpak/exports/share/applications/${app_id}.desktop"
        override_desktop="$HOME/.local/share/applications/${app_id}.desktop"
        if [[ -f "$local_desktop" ]]; then
            mkdir -p "$HOME/.local/share/applications"
            sed 's/^Name=\(.*\)/Name=\1 (Flatpak)/' "$local_desktop" > "$override_desktop"
        fi
    else
        echo "Warning: Failed to install $app_id"
        failed=$((failed + 1))
    fi
done < "$FLATPAK_LIST"

echo "==> Flatpak setup complete: $installed installed, $failed failed"

# Only mark done if all succeeded
if [[ $failed -eq 0 ]]; then
    mkdir -p "$(dirname "$MARKER")"
    touch "$MARKER"
else
    echo "Some apps failed — will retry next login"
fi
FLATPAKSETUP
    chmod +x "$airootfs/usr/local/bin/smplos-flatpak-setup"
    
    # AppImage setup: create desktop entries for bundled AppImages
    cat > "$airootfs/usr/local/bin/smplos-appimage-setup" << 'APPIMAGESETUP'
#!/bin/bash
# Create desktop entries for bundled AppImages
set -euo pipefail

mkdir -p "$HOME/.local/share/applications"
mkdir -p "$HOME/.local/share/icons"

for appimage in /opt/appimages/*.AppImage; do
    [[ -f "$appimage" ]] || continue
    name=$(basename "$appimage" .AppImage)
    desktop_file="$HOME/.local/share/applications/${name}-appimage.desktop"

    # Skip if already created
    [[ -f "$desktop_file" ]] && continue

    # Try to extract icon from the AppImage
    icon_name="application-x-executable"
    tmpdir=$(mktemp -d)
    if cd "$tmpdir" && "$appimage" --appimage-extract '*.png' &>/dev/null; then
        icon_src=$(find "$tmpdir/squashfs-root" -name '*.png' -size +1k 2>/dev/null | head -1)
        if [[ -n "$icon_src" ]]; then
            cp "$icon_src" "$HOME/.local/share/icons/${name}-appimage.png"
            icon_name="${name}-appimage"
        fi
    fi
    rm -rf "$tmpdir"

    cat > "$desktop_file" << EOF
[Desktop Entry]
Type=Application
Name=${name} (AppImage)
Exec=${appimage} --no-sandbox %U
Icon=${icon_name}
Terminal=false
Categories=Utility;
EOF
    echo "Created desktop entry: ${name} (AppImage)"
done
APPIMAGESETUP
    chmod +x "$airootfs/usr/local/bin/smplos-appimage-setup"

    # Boot log helper: writes dmesg + journal to the Ventoy data partition
    # Useful for diagnosing live-session boot failures (black screen, hangs, etc.)
    # The matching systemd service is enabled in setup_services()
    cat > "$airootfs/usr/local/bin/smplos-boot-log" << 'BOOTLOG'
#!/bin/bash
# smplos-boot-log: save boot logs to the Ventoy data partition for debugging.
# Each boot run gets its own timestamped subdirectory under smplos-boot-logs/
# so you can always tell which log is the most recent.
set -euo pipefail

LOG_ROOT="smplos-boot-logs"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)

# Find Ventoy data partition by its well-known label
VENTOY_DEV=$(blkid -L Ventoy 2>/dev/null || true)
if [[ -z "$VENTOY_DEV" ]]; then
    echo "smplos-boot-log: Ventoy partition not found (label 'Ventoy') — skipping"
    exit 0
fi

MNT=$(mktemp -d /run/smplos-ventoy-XXXXXX)
trap 'umount "$MNT" 2>/dev/null; rmdir "$MNT" 2>/dev/null' EXIT

if ! mount -o rw,noatime "$VENTOY_DEV" "$MNT" 2>/dev/null; then
    echo "smplos-boot-log: could not mount $VENTOY_DEV rw — is it write-protected?"
    exit 1
fi

# Each run gets its own subdirectory: YYYYMMDD-HHMMSS/
RUN_DIR="$MNT/$LOG_ROOT/$TIMESTAMP"
mkdir -p "$RUN_DIR"

# ── Run summary: first thing to open when investigating a boot failure ────
cat > "$RUN_DIR/summary.txt" << EOF
=== smplOS Boot Log ===
Timestamp : $TIMESTAMP
Kernel    : $(uname -r)
Cmdline   : $(cat /proc/cmdline)
Hostname  : $(cat /etc/hostname 2>/dev/null || echo unknown)
Uptime    : $(uptime -p 2>/dev/null || uptime)
$(lspci 2>/dev/null | grep -iE 'vga|3d|display|nvidia|amd|intel' | sed 's/^/GPU       : /')
======================
EOF

dmesg > "$RUN_DIR/dmesg.log"
journalctl -b 0 --no-pager > "$RUN_DIR/journal.log" 2>/dev/null || true
sync

echo "smplos-boot-log: logs saved → $LOG_ROOT/$TIMESTAMP/{summary.txt,dmesg.log,journal.log}"
BOOTLOG
    chmod +x "$airootfs/usr/local/bin/smplos-boot-log"
}

###############################################################################
# Setup Boot Configuration
###############################################################################

setup_boot() {
    log_step "Configuring boot"

    # ── GRUB for UEFI ────────────────────────────────────────────────
    # Use uefi.grub bootmode (like Omarchy).  GRUB's embedded config
    # searches for the ISO device at runtime, making it fully compatible
    # with Ventoy (both "normal" and "GRUB2" modes), direct USB boot,
    # and optical media.  systemd-boot does NOT work with Ventoy because
    # Ventoy can't properly chain-load systemd-boot's EFI binary.
    #
    # mkarchiso's uefi.grub bootmode:
    #   1. Processes grub/*.cfg with placeholder substitution
    #   2. Creates GRUB EFI binaries via grub-mkstandalone
    #   3. Embeds a search config that finds the ISO device
    #   4. Copies grub.cfg + loopback.cfg to /boot/grub/ on the ISO

    # Remove releng efiboot directory — uefi.grub and uefi.systemd-boot
    # are mutually exclusive; leftover systemd-boot entries cause errors.
    rm -rf "$PROFILE_DIR/efiboot" 2>/dev/null || true

    # NOTE: Do NOT generate a custom GRUB font for the live ISO.
    # mkarchiso's grub-mkstandalone embeds its own unicode.pf2 and
    # overriding it can cause "syntax error" on some firmware.
    # The installed system gets a HiDPI font via install.sh instead.

    # ── grub.cfg (vanilla Arch releng with smplOS labels) ───────────
    # Uses the EXACT vanilla Arch releng grub.cfg structure.
    # Only changes: title text, default ID, added Safe Mode entry.
    mkdir -p "$PROFILE_DIR/grub"
    cat > "$PROFILE_DIR/grub/grub.cfg" << 'GRUBCFG'
# Load partition table and file system modules
insmod part_gpt
insmod part_msdos
insmod fat
insmod iso9660
insmod ntfs
insmod ntfscomp
insmod exfat
insmod udf

# Use graphics-mode output
if loadfont "${prefix}/fonts/unicode.pf2" ; then
    insmod all_video
    set gfxmode="auto"
    terminal_input console
    terminal_output console
fi

# Enable serial console
insmod serial
insmod usbserial_common
insmod usbserial_ftdi
insmod usbserial_pl2303
insmod usbserial_usbdebug
if serial --unit=0 --speed=115200; then
    terminal_input --append serial
    terminal_output --append serial
fi

# Get a human readable platform identifier
if [ "${grub_platform}" == 'efi' ]; then
    archiso_platform='UEFI'
elif [ "${grub_platform}" == 'pc' ]; then
    archiso_platform='BIOS'
else
    archiso_platform="${grub_cpu}-${grub_platform}"
fi

# Set default menu entry
default=smplos
timeout=15
timeout_style=menu


# Menu entries

menuentry "smplOS (%ARCH%, ${archiso_platform})" --class arch --class gnu-linux --class gnu --class os --id 'smplos' {
    set gfxpayload=keep
    linux /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-lts archisobasedir=%INSTALL_DIR% archisosearchuuid=%ARCHISO_UUID% console=tty0 console=ttyS0,115200
    initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-lts.img
}

menuentry "smplOS Surface Laptop (%ARCH%, ${archiso_platform})" --class arch --class gnu-linux --class gnu --class os --id 'smplos-surface' {
    set gfxpayload=keep
    linux /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-surface archisobasedir=%INSTALL_DIR% archisosearchuuid=%ARCHISO_UUID% console=tty0 console=ttyS0,115200
    initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-surface.img
}

menuentry "smplOS Safe Mode (%ARCH%, ${archiso_platform})" --class arch --class gnu-linux --class gnu --class os --id 'smplos-safe' {
    set gfxpayload=keep
    linux /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-lts archisobasedir=%INSTALL_DIR% archisosearchuuid=%ARCHISO_UUID% nomodeset nouveau.modeset=0 mce=off console=tty0 console=ttyS0,115200
    initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-lts.img
}
GRUBCFG

    # ── loopback.cfg (vanilla Arch releng with smplOS labels) ────────
    # For Ventoy / loopback booting. Uses img_dev/img_loop.
    cat > "$PROFILE_DIR/grub/loopback.cfg" << 'LOOPBACKCFG'
# https://www.supergrubdisk.org/wiki/Loopback.cfg

# Search for the ISO volume
search --no-floppy --set=archiso_img_dev --file "${iso_path}"
probe --set archiso_img_dev_uuid --fs-uuid "${archiso_img_dev}"

# Get a human readable platform identifier
if [ "${grub_platform}" == 'efi' ]; then
    archiso_platform='UEFI'
elif [ "${grub_platform}" == 'pc' ]; then
    archiso_platform='BIOS'
else
    archiso_platform="${grub_cpu}-${grub_platform}"
fi

# Set default menu entry
default=smplos
timeout=15
timeout_style=menu


# Menu entries

menuentry "smplOS (%ARCH%, ${archiso_platform})" --class arch --class gnu-linux --class gnu --class os --id 'smplos' {
    set gfxpayload=keep
    linux /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-lts archisobasedir=%INSTALL_DIR% img_dev=UUID=${archiso_img_dev_uuid} img_loop="${iso_path}" console=tty0 console=ttyS0,115200
    initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-lts.img
}

menuentry "smplOS Surface Laptop (%ARCH%, ${archiso_platform})" --class arch --class gnu-linux --class gnu --class os --id 'smplos-surface' {
    set gfxpayload=keep
    linux /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-surface archisobasedir=%INSTALL_DIR% img_dev=UUID=${archiso_img_dev_uuid} img_loop="${iso_path}" console=tty0 console=ttyS0,115200
    initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-surface.img
}

menuentry "smplOS Safe Mode (%ARCH%, ${archiso_platform})" --class arch --class gnu-linux --class gnu --class os --id 'smplos-safe' {
    set gfxpayload=keep
    linux /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-lts archisobasedir=%INSTALL_DIR% img_dev=UUID=${archiso_img_dev_uuid} img_loop="${iso_path}" nomodeset nouveau.modeset=0 mce=off console=tty0 console=ttyS0,115200
    initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-lts.img
}
LOOPBACKCFG

    # ── Syslinux for BIOS boot ────────────────────────────────────────
    mkdir -p "$PROFILE_DIR/syslinux"
    cat > "$PROFILE_DIR/syslinux/syslinux.cfg" << 'SYSLINUXCFG'
DEFAULT select

LABEL select
COM32 whichsys.c32
APPEND -pxe- pxe -sys- sys -iso- sys

LABEL pxe
CONFIG archiso_pxe.cfg

LABEL sys
CONFIG archiso_sys.cfg
SYSLINUXCFG

    # Overwrite the releng head so the menu title says smplOS, not Arch Linux
    cat > "$PROFILE_DIR/syslinux/archiso_head.cfg" << 'SYSHEAD'
SERIAL 0 115200
UI vesamenu.c32
MENU TITLE smplOS
MENU BACKGROUND splash.png

MENU WIDTH 78
MENU MARGIN 4
MENU ROWS 7
MENU VSHIFT 10
MENU TABMSGROW 14
MENU CMDLINEROW 14
MENU HELPMSGROW 16
MENU HELPMSGENDROW 29

MENU COLOR border       30;44   #40ffffff #a0000000 std
MENU COLOR title        1;36;44 #9033ccff #a0000000 std
MENU COLOR sel          7;37;40 #e0ffffff #20ffffff all
MENU COLOR unsel        37;44   #50ffffff #a0000000 std
MENU COLOR help         37;40   #c0ffffff #a0000000 std
MENU COLOR timeout_msg  37;40   #80ffffff #00000000 std
MENU COLOR timeout      1;37;40 #c0ffffff #00000000 std
MENU COLOR msg07        37;40   #90ffffff #a0000000 std
MENU COLOR tabmsg       31;40   #30ffffff #00000000 std

MENU CLEAR
MENU IMMEDIATE
SYSHEAD

    # Overwrite the releng tail — remove memtest, HDT, chain-boot; keep only reboot/poweroff
    cat > "$PROFILE_DIR/syslinux/archiso_tail.cfg" << 'SYSTAIL'
LABEL reboot
MENU LABEL Reboot
COM32 reboot.c32

LABEL poweroff
MENU LABEL Power Off
COM32 poweroff.c32
SYSTAIL

    # archiso_sys.cfg: vanilla Arch INCLUDE pattern (copied 1:1)
    cat > "$PROFILE_DIR/syslinux/archiso_sys.cfg" << 'ARCHISOSYS'
INCLUDE archiso_head.cfg

DEFAULT arch
TIMEOUT 150

INCLUDE archiso_sys-linux.cfg

INCLUDE archiso_tail.cfg
ARCHISOSYS

    # archiso_sys-linux.cfg: smplOS boot entries (vanilla format, %ARCH% placeholder)
    cat > "$PROFILE_DIR/syslinux/archiso_sys-linux.cfg" << 'ARCHISOSYSLINUX'
LABEL arch
TEXT HELP
Boot smplOS live / install medium on BIOS.
ENDTEXT
MENU LABEL smplOS (%ARCH%, BIOS)
LINUX /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-lts
INITRD /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-lts.img
APPEND archisobasedir=%INSTALL_DIR% archisosearchuuid=%ARCHISO_UUID%

LABEL arch_surface
TEXT HELP
Boot smplOS on Surface Laptop (uses linux-surface kernel).
ENDTEXT
MENU LABEL smplOS Surface Laptop (%ARCH%, BIOS)
LINUX /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-surface
INITRD /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-surface.img
APPEND archisobasedir=%INSTALL_DIR% archisosearchuuid=%ARCHISO_UUID%

LABEL arch_safe
TEXT HELP
Boot smplOS in Safe Mode (nomodeset, MCE off) on BIOS.
ENDTEXT
MENU LABEL smplOS Safe Mode (%ARCH%, BIOS)
LINUX /%INSTALL_DIR%/boot/%ARCH%/vmlinuz-linux-lts
INITRD /%INSTALL_DIR%/boot/%ARCH%/initramfs-linux-lts.img
APPEND archisobasedir=%INSTALL_DIR% archisosearchuuid=%ARCHISO_UUID% nomodeset nouveau.modeset=0 mce=off
ARCHISOSYSLINUX

    log_info "Boot configuration updated"
}

###############################################################################
# Build ISO
###############################################################################

build_iso() {
    log_step "Building ISO image"
    
    mkdir -p "$RELEASE_DIR"
    
    mkarchiso -v -w "$WORK_DIR" -o "$RELEASE_DIR" "$PROFILE_DIR"
    
    local iso_file
    iso_file=$(find "$RELEASE_DIR" -maxdepth 1 -name "*.iso" -type f -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)
    
    if [[ -n "$iso_file" && -f "$iso_file" ]]; then
        # Format: smplos_<editions>_<timestamp>.iso
        # Editions use first-letter abbreviations: p=productivity c=creators
        # m=communication d=development a=ai l=lite
        # e.g. --all → smplos_pcmda_260223-0152.iso
        local ed_slug=""
        if [[ -n "$KIOSK" ]]; then
            ed_slug="kiosk"
        elif [[ -n "$EDITIONS" ]]; then
            local -A ed_map=([productivity]=p [creators]=c [communication]=m [development]=d [ai]=a [lite]=l)
            IFS=',' read -ra ed_list <<< "$EDITIONS"
            for ed in "${ed_list[@]}"; do
                ed_slug+="${ed_map[$ed]:-${ed:0:1}}"
            done
        fi
        local new_name
        if [[ -n "$ed_slug" ]]; then
            new_name="${ISO_NAME}_${ed_slug}_${ISO_VERSION}.iso"
        else
            new_name="${ISO_NAME}_${ISO_VERSION}.iso"
        fi
        
        mv "$iso_file" "$RELEASE_DIR/$new_name"
        
        log_info ""
        log_info "ISO built successfully!"
        log_info "File: $new_name"
        log_info "Size: $(du -h "$RELEASE_DIR/$new_name" | cut -f1)"

        # Verify boot configs on the ISO
        log_info ""
        log_info "=== Boot config verification ==="
        log_info "--- grub.cfg first 5 menuentry lines ---"
        bsdtar -xOf "$RELEASE_DIR/$new_name" boot/grub/grub.cfg 2>/dev/null | grep -m5 'menuentry\|linux \|initrd ' || log_info "(no grub.cfg found)"
        log_info "--- loopback.cfg first 5 menuentry lines ---"
        bsdtar -xOf "$RELEASE_DIR/$new_name" boot/grub/loopback.cfg 2>/dev/null | grep -m5 'menuentry\|linux \|initrd ' || log_info "(no loopback.cfg found)"
        log_info "--- EFI/BOOT contents ---"
        bsdtar -tf "$RELEASE_DIR/$new_name" 2>/dev/null | grep -i 'EFI/BOOT' || log_info "(no EFI/BOOT found)"
        log_info "=== End verification ==="
    else
        log_error "ISO file not found!"
        exit 1
    fi
    
    if [[ -n "${HOST_UID:-}" && -n "${HOST_GID:-}" ]]; then
        chown -R "$HOST_UID:$HOST_GID" "$RELEASE_DIR/"
    fi
}

###############################################################################
# Build Update Tarball (published alongside the ISO to GitHub Releases)
#
# Produces release/smplos-update-X.Y.Z.tar.gz — the artifact that
# smplos-os-update downloads to update an already-installed system.
# The tarball contains:
#   bin/      → /usr/local/bin/   (always updated, users never edit scripts)
#   config/   → ~/.config/        (smart: only if unmodified by user)
#   themes/   → ~/.local/share/smplos/themes/  (always updated)
#   manifest.txt  policy + path for every file
#   VERSION   version string
###############################################################################

# NOTE: build_update_tarball() was removed — smplOS now uses git-based updates.
# Users receive script/config updates via `smplos-os-update` which does `git pull`
# on ~/.local/share/smplos/repo/ and syncs files from there.

build_update_tarball() {
    # No-op: smplOS now uses git-based updates instead of tarball delivery.
    # Kept as a stub in case external scripts call it.
    log_info "Skipping update tarball — smplOS now uses git-based updates"
}

###############################################################################
# Main
###############################################################################

main_kiosk() {
    setup_build_env
    collect_packages
    setup_profile
    download_packages
    process_aur_packages
    create_repo_database
    require_approved_hyprland_series
    setup_pacman_conf
    update_package_list
    update_profiledef
    setup_kiosk_airootfs
    setup_boot
    build_iso
    log_info "Kiosk build completed successfully!"
}

main() {
    [[ -n "$KIOSK" ]] && { main_kiosk; return; }
    log_info "smplOS ISO Builder"
    log_info "=================="
    log_info "Compositor: $COMPOSITOR"
    [[ -n "$EDITIONS" ]] && log_info "Editions: $EDITIONS"
    [[ -n "$RELEASE" ]] && log_info "Release mode: max xz compression"
    [[ -n "$SKIP_AUR" ]] && log_info "AUR: disabled"
    [[ -n "$SKIP_FLATPAK" ]] && log_info "Flatpak: disabled"
    [[ -n "$SKIP_APPIMAGE" ]] && log_info "AppImage: disabled"
    log_info ""
    
    setup_build_env
    collect_packages
    setup_profile
    download_packages
    process_aur_packages
    download_flatpaks
    download_appimages
    cache_whisper_models
    create_repo_database
    setup_pacman_conf
    update_package_list
    update_profiledef
    setup_airootfs
    install_prebuilt_apps
    build_hyprland_plugins
    setup_boot
    build_iso
    
    log_info ""
    log_info "Build completed successfully!"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
