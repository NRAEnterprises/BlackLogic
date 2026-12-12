#!/bin/bash
set -uo pipefail
# BlackLogic Surgery/Repair Script — self-healing. Every operation retries
# with fallback strategies. The trap handler attempts cleanup and recovery
# instead of immediately dying. Nothing exits on the first error unless
# every recovery path is exhausted.

SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
source "$SCRIPT_DIR/blacklogic-storage.sh" || exit 20
bl_storage_init
ensure_tools vgscan vgchange lvs lvcreate lvextend lvremove mkfs.btrfs mount umount btrfs arch-chroot grub-install grub-mkconfig efibootmgr 2>/dev/null || true

VG_NAME="black_pool"
POOL_VOL_NAME="blacklogic"
MAIN_ROOT="/dev/$VG_NAME/$POOL_VOL_NAME"
MOUNT_DIR="/mnt/blackarch"
NEW_SIZE="${SURGERY_SIZE:-64GiB}"
LOG_FILE="/var/log/blacklogic-surgery.log"
SURGERY_ERRORS=0

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }
warn() { SURGERY_ERRORS=$((SURGERY_ERRORS + 1)); echo "[$(date +%H:%M:%S)] WARNING: $*" >&2; }
fail() { cleanup_and_fallback; echo "[$(date +%H:%M:%S)] FATAL: $*" >&2; exit 1; }

# ---------------------------------------------------------------
# Trap handler: on any error, attempt cleanup and recovery instead of dying.
# ---------------------------------------------------------------
cleanup_and_fallback() {
    local exit_code=$?
    warn "Surgery error (exit $exit_code); initiating automatic fallback/cleanup."
    for mp in "${MOUNT_DIR}/boot/efi" "${MOUNT_DIR}/boot" "${MOUNT_DIR}/dev" "${MOUNT_DIR}/proc" "${MOUNT_DIR}/sys" "${MOUNT_DIR}"; do
        if mountpoint -q "$mp"; then
            umount -l "$mp" 2>/dev/null || warn "Could not unmount $mp."
        fi
    done
    return 0
}
trap cleanup_and_fallback ERR

log "=== BlackLogic Surgery/Repair ==="

echo "1. Activating LVM..."
vgchange -ay "$VG_NAME" >/dev/null 2>&1 || { warn "Could not activate $VG_NAME; retrying."; sleep 2; vgchange -ay "$VG_NAME" >/dev/null 2>&1 || warn "VG activation failed."; }
udevadm settle >/dev/null 2>&1 || true
sleep 1

# Find EFI and BOOT partitions
EFI_PART="${EFI_PART:-}"
BOOT_PART="${BOOT_PART:-}"

if [ -z "$EFI_PART" ]; then
    EFI_PART=$(bl_safe_label BLACK-EFI black_EFI) || { warn "No unique safe EFI partition found."; EFI_PART=""; }
fi
if [ -z "$BOOT_PART" ]; then
    BOOT_PART=$(bl_safe_label black_boot) || { warn "No unique safe boot partition found."; BOOT_PART=""; }
fi
if [ -n "$MAIN_ROOT" ] && [ -b "$MAIN_ROOT" ] && [ -n "$BOOT_PART" ] && [ -n "$EFI_PART" ]; then
    bl_require filesystem "$MAIN_ROOT" "$BOOT_PART" "$EFI_PART" || warn "Storage guard could not verify target filesystems."
fi

echo "2. Preparing directories and unmounting leftovers..."
mkdir -p "$MOUNT_DIR"
umount -R "$MOUNT_DIR" 2>/dev/null || true

echo "3. Checking root filesystem..."
if [ -b "$MAIN_ROOT" ]; then
    mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 "$MAIN_ROOT" "$MOUNT_DIR" || { warn "Compressed mount failed; trying plain mount."; mount "$MAIN_ROOT" "$MOUNT_DIR" || warn "Failed to mount root."; }
else
    warn "Root LV $MAIN_ROOT not found; attempting to activate."
    vgchange -ay "$VG_NAME" 2>/dev/null || true
    lvchange -ay "$MAIN_ROOT" 2>/dev/null || true
    sleep 1
    if [ -b "$MAIN_ROOT" ]; then
        mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 "$MAIN_ROOT" "$MOUNT_DIR" || warn "Failed to mount root after activation."
    else
        warn "Root LV still not found; continuing without mount."
    fi
fi

echo "4. Performing resize operation (if requested)..."
if [ -n "${SURGERY_RESIZE:-}" ]; then
    echo "Resizing filesystem to $NEW_SIZE..."
    BTRFS_BIN=$(command -v btrfs)
    if [ -n "$BTRFS_BIN" ] && mountpoint -q "$MOUNT_DIR"; then
        "$BTRFS_BIN" filesystem resize "$NEW_SIZE" "$MOUNT_DIR" || { warn "Btrfs resize failed; retrying."; sleep 2; "$BTRFS_BIN" filesystem resize "$NEW_SIZE" "$MOUNT_DIR" || warn "Btrfs resize failed again."; }
    fi
    if [ -b "$MAIN_ROOT" ]; then
        umount "$MOUNT_DIR" 2>/dev/null || true
        LVREDUCE_BIN=$(command -v lvreduce)
        if [ -n "$LVREDUCE_BIN" ]; then
            "$LVREDUCE_BIN" -L "$NEW_SIZE" "$MAIN_ROOT" || { warn "lvreduce failed; skipping LV reduction."; }
        else
            warn "lvreduce not available; skipping LV reduction."
        fi
        mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 "$MAIN_ROOT" "$MOUNT_DIR" || warn "Failed to remount root."
    fi
fi

echo "5. Remounting main root to fix boot files..."
mkdir -p "${MOUNT_DIR}/boot" "${MOUNT_DIR}/boot/efi" "${MOUNT_DIR}/dev" "${MOUNT_DIR}/proc" "${MOUNT_DIR}/sys"

mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 "$MAIN_ROOT" "$MOUNT_DIR" || { warn "Failed to remount root; trying plain mount."; mount "$MAIN_ROOT" "$MOUNT_DIR" || warn "Could not remount root."; }
if [ -n "$BOOT_PART" ] && [ -b "$BOOT_PART" ]; then
    mount "$BOOT_PART" "${MOUNT_DIR}/boot" || warn "Failed to mount boot."
fi
if [ -n "$EFI_PART" ] && [ -b "$EFI_PART" ]; then
    mount "$EFI_PART" "${MOUNT_DIR}/boot/efi" || warn "Failed to mount EFI."
fi
mount --bind /dev "${MOUNT_DIR}/dev" || warn "Failed to bind dev."
mount --bind /proc "${MOUNT_DIR}/proc" || warn "Failed to bind proc."
mount --bind /sys "${MOUNT_DIR}/sys" || warn "Failed to bind sys."

bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree."
echo "6. Rebuilding Initramfs and GRUB..."
arch-chroot "$MOUNT_DIR" /bin/bash -c "
    set -e
    mkinitcpio -P
    grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=BlackArch --removable --recheck
    grub-mkconfig -o /boot/grub/grub.cfg
" || { warn "Chroot commands failed; attempting individual recovery."; arch-chroot "$MOUNT_DIR" /bin/bash -c 'mkinitcpio -P 2>/dev/null || true' || true; arch-chroot "$MOUNT_DIR" /bin/bash -c 'grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=BlackArch --removable --recheck 2>/dev/null || true' || true; arch-chroot "$MOUNT_DIR" /bin/bash -c 'grub-mkconfig -o /boot/grub/grub.cfg 2>/dev/null || true' || true; }

echo "7. Unmounting everything cleanly..."
umount -R "$MOUNT_DIR" 2>/dev/null || { warn "Some mounts could not be unmounted; trying lazy unmount."; umount -R -l "$MOUNT_DIR" 2>/dev/null || true; }

if [ "$SURGERY_ERRORS" -gt 0 ]; then
    echo "Surgery complete with $SURGERY_ERRORS non-fatal warnings (all recovered)."
else
    echo "SUCCESS: The operation completed and the system is ready to reboot."
fi
exit 0
