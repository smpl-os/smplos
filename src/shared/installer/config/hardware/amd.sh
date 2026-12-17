#!/bin/bash
# Hardware detection: AMD GPU
# Installs Vulkan + video-acceleration drivers for AMD GPUs (RDNA, GCN, APU)
# from the bundled offline repo.  Runs during post-install while pacman.conf
# still points to the offline mirror — no internet required.

AMD="$(lspci 2>/dev/null | grep -iE '(VGA|3D|Display).*\b(AMD|ATI|Radeon)\b|\b(AMD|ATI|Radeon)\b.*(VGA|3D|Display)')"

if [[ -z "$AMD" ]]; then
    echo "  [GPU] No AMD GPU detected, skipping"
    exit 0
fi

echo "  [GPU] AMD GPU detected: $AMD"

# mesa:             OpenGL/EGL base library + amdgpu DRM userspace
# vulkan-radeon:    AMD Vulkan via Mesa RADV (required by Hyprland)
# libva-mesa-driver: VAAPI hardware video decode (VDPAU/NVDEC equivalent for AMD)
PACKAGES=(mesa lib32-mesa vulkan-radeon lib32-vulkan-radeon libva-mesa-driver)

echo "  [GPU] Installing: ${PACKAGES[*]}"
sudo pacman -S --noconfirm --needed "${PACKAGES[@]}"

echo "  [GPU] AMD driver setup complete"

# ── Strix Halo / Ryzen AI Max (gfx1151) AI-workstation support ───────────────
# Unified-memory APUs (PCI 1002:1586/1587, Radeon 8050S/8060S) run ROCm/Vulkan
# AI workloads (vLLM, ComfyUI, llama.cpp) from containers, so the image only
# carries the host side: kernel/firmware (linux-lts 6.18+ and linux-firmware are
# already installed), device access, container runtime and GPU memory limits.
# ROCm and the frameworks themselves stay out of the image.
if lspci -nn 2>/dev/null | grep -qiE '\[1002:(1586|1587)\]'; then
    echo "  [GPU] Strix Halo APU detected, enabling AI host support"
    sudo pacman -S --noconfirm --needed podman distrobox vulkan-tools

    # /dev/kfd (compute) and /dev/dri/renderD* are group-owned by render
    for grp in render video; do
        sudo usermod -aG "$grp" "${SUDO_USER:-$USER}" 2>/dev/null || true
    done

    # Let the GPU map up to ~90% of RAM (4 KiB pages) for large models.
    mem_kib=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
    pages=$(( mem_kib * 90 / 100 / 4 ))
    sudo install -d /etc/modprobe.d
    printf '# Managed by smplOS config/hardware/amd.sh (Strix Halo unified memory)\noptions ttm pages_limit=%s page_pool_size=%s\n' \
        "$pages" "$pages" | sudo tee /etc/modprobe.d/smplos-strix-halo.conf >/dev/null
fi
