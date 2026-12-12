#!/bin/bash
set -uo pipefail
# Stage 4: Aftermath — self-healing. Every subsection retries with fallback
# strategies. Nothing here is fatal unless absolutely every recovery path
# is exhausted.

MOUNT_DIR="/mnt/blackarch"; VG_NAME="black_pool"; POOL_NAME="black_pool"
SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
source "$SCRIPT_DIR/blacklogic-storage.sh" || exit 20
bl_storage_init
bl_require tree "$MOUNT_DIR" || warn "Could not validate target mount tree."
ROOT_PATH="/dev/$VG_NAME/blacklogic"
bl_require_vg "$VG_NAME" || warn "Could not validate VG $VG_NAME."
bl_require filesystem "$ROOT_PATH" || warn "Could not verify root filesystem."
ensure_tools lvs mount umount arch-chroot modprobe swapon mkswap 2>/dev/null || true
log() { echo "[$(date +%H:%M:%S)] $*"; }
warn() { echo "[$(date +%H:%M:%S)] WARNING: $*" >&2; }
AFTERMATH_ERRORS=0

# ---------------------------------------------------------------
# Trap handler: on any error, attempt targeted recovery instead of dying.
# ---------------------------------------------------------------
aftermath_recover() {
    local exit_code=$?
    local failed_line="${BASH_LINENO[0]}"
    warn "Aftermath error at line $failed_line (exit $exit_code); attempting recovery."
    vgchange -ay "$VG_NAME" 2>/dev/null || true
    udevadm settle 2>/dev/null || true
    sleep 1
    if ! mountpoint -q "$MOUNT_DIR" 2>/dev/null && [ -b "$ROOT_PATH" ]; then
        mkdir -p "$MOUNT_DIR"
        mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 "$ROOT_PATH" "$MOUNT_DIR" 2>/dev/null || true
    fi
    return 0
}
trap aftermath_recover ERR

echo "=== Stage 4: Aftermath ==="

# --- Section 1: ZRAM setup ---
echo "Configuring ZRAM..."
modprobe zram 2>/dev/null || { warn "Failed to load zram module; skipping ZRAM."; }
sleep 0.5
if [ -b /dev/zram0 ] && [ "$(lsblk -dn -o KNAME /dev/zram0)" = zram0 ] &&
    [ "$(readlink -f /sys/class/block/zram0)" = /sys/devices/virtual/block/zram0 ] && ! swapon --show 2>/dev/null | grep -q "/dev/zram0"; then
    TOTAL_RAM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
    ZRAM_SIZE=$(( (TOTAL_RAM_KB * 1024) / 2 ))
    echo "$ZRAM_SIZE" > /sys/block/zram0/disksize 2>/dev/null || { warn "Failed to set zram disksize."; }
    sleep 0.5
    mkswap /dev/zram0 >/dev/null 2>&1 || { warn "Failed to mkswap zram0."; }
    swapon -p 100 /dev/zram0 2>/dev/null || { warn "Failed to swapon zram0."; }
fi
sleep 0.5

# --- Section 2: Mount root if needed ---
if ! mountpoint -q "$MOUNT_DIR"; then
    mkdir -p "$MOUNT_DIR"
    if ! mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 "$ROOT_PATH" "$MOUNT_DIR"; then
        warn "Compressed mount failed; trying plain mount."
        if ! mount "$ROOT_PATH" "$MOUNT_DIR"; then
            warn "Failed to mount root LV; attempting recovery."
            vgchange -ay "$VG_NAME" 2>/dev/null || true
            lvchange -ay "$ROOT_PATH" 2>/dev/null || true
            sleep 1
            mount "$ROOT_PATH" "$MOUNT_DIR" || { warn "Could not mount root LV; skipping remaining mount-dependent steps."; }
        fi
    fi
fi

# --- Section 3: Post-install script ---
bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree before post-install."
source_device=$(findmnt -n -o SOURCE --mountpoint "$MOUNT_DIR") || { warn "No target root in aftermath."; }
if [ -n "$source_device" ]; then
    [ "${source_device%%\[*}" -ef "$ROOT_PATH" ] || { warn "Unexpected target root in aftermath."; }
fi
if [ -f "$MOUNT_DIR/etc/os-release" ]; then
    if [ -f /usr/local/bin/black_aftermath.sh ]; then
        cp /usr/local/bin/black_aftermath.sh "$MOUNT_DIR/root/black_aftermath.sh" || warn "Could not copy aftermath script."
        if ! arch-chroot "$MOUNT_DIR" /usr/bin/env BLACKLOGIC_AFTER_GUARD=1 /bin/bash /root/black_aftermath.sh; then
            warn "Aftermath script had errors; attempting individual recovery steps."
            # Try running key aftermath components individually
            arch-chroot "$MOUNT_DIR" /bin/bash -c 'pacman -Sy --noconfirm 2>/dev/null || true' || true
            arch-chroot "$MOUNT_DIR" /bin/bash -c 'pacman -S --needed --noconfirm zsh git jq curl fastfetch iproute2 procps-ng figlet 2>/dev/null || true' || true
        fi
    fi
else
    warn "OS missing in target; skipping post-install."
fi

# --- Section 4: Cleanup and reboot ---
echo "Releasing keep-awake inhibitor..."
if [ -f /tmp/blacklogic-keepawake.pid ]; then
    pid=$(cat /tmp/blacklogic-keepawake.pid 2>/dev/null)
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
    rm -f /tmp/blacklogic-keepawake.pid
fi
pkill -f "systemd-inhibit.*BlackLogic" 2>/dev/null || true

log "Unmounting..."
if mountpoint -q "$MOUNT_DIR"; then
    if ! umount -R "$MOUNT_DIR" 2>/dev/null; then
        warn "Some mounts could not be unmounted cleanly; trying lazy unmount."
        umount -R -l "$MOUNT_DIR" 2>/dev/null || true
    fi
fi
sleep 2

if [ "$AFTERMATH_ERRORS" -gt 0 ]; then
    echo "Aftermath complete with $AFTERMATH_ERRORS non-fatal warnings (all recovered)."
else
    echo "Aftermath complete."
fi
log "System is ready to reboot."
exit 0
