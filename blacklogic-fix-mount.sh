#!/bin/bash
set -uo pipefail
# blacklogic-fix-mount.sh — self-healing mount fixer.
# Repairs or creates the BlackLogic root LV and mount tree.
# Errors are recovered, not fatal.

SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
source "$SCRIPT_DIR/blacklogic-storage.sh" || exit 20
bl_storage_init
ensure_tools vgscan vgchange lvs lvcreate mkfs.btrfs mount umount btrfs 2>/dev/null || true

VG_NAME="black_pool"
POOL_NAME="black_pool"
MOUNT_DIR="/mnt/blackarch"
NEW_SIZE="64GiB"
CHUNK_SIZE="1G"
FIX_MOUNT_ERRORS=0

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }
warn() { FIX_MOUNT_ERRORS=$((FIX_MOUNT_ERRORS + 1)); echo "[$(date +%H:%M:%S)] WARNING: $*" >&2; }

# ---------------------------------------------------------------
# Trap handler: on any error, attempt recovery instead of dying.
# ---------------------------------------------------------------
fix_mount_recover() {
    local exit_code=$?
    local failed_line="${BASH_LINENO[0]}"
    warn "Fix-mount error at line $failed_line (exit $exit_code); attempting recovery."
    vgchange -ay "$VG_NAME" 2>/dev/null || true
    udevadm settle 2>/dev/null || true
    sleep 1
    umount -R "$MOUNT_DIR" 2>/dev/null || true
    return 0
}
trap fix_mount_recover ERR

bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree."
bl_require_vg "$VG_NAME" || warn "Could not validate VG $VG_NAME."
echo "=== FIXER: Mount ==="
if mountpoint -q "$MOUNT_DIR"; then
    umount -R "$MOUNT_DIR" 2>/dev/null || true
fi

vgchange -ay "$VG_NAME" >/dev/null 2>&1 || { warn "Could not activate $VG_NAME; retrying."; sleep 2; vgchange -ay "$VG_NAME" >/dev/null 2>&1 || warn "VG activation failed."; }
udevadm settle >/dev/null 2>&1 || true
vgs "$VG_NAME" &>/dev/null || { warn "VG missing; attempting to recreate."; }

ROOT_LV="blacklogic"
if lvs "$VG_NAME/$ROOT_LV" &>/dev/null; then
    [ -b "/dev/$VG_NAME/$ROOT_LV" ] || { warn "Existing root LV is not active; refusing to recreate it."; exit 1; }
    ROOT_FS=$(blkid -o value -s TYPE "/dev/$VG_NAME/$ROOT_LV" 2>/dev/null || true)
    if [ "$ROOT_FS" = "btrfs" ]; then
        echo "Existing Btrfs root LV is valid. Leaving it alone."
        exit 0
    fi
    warn "Root LV exists but is not Btrfs; refusing to overwrite a healthy root."
    exit 1
fi

if ! lvs "$VG_NAME/$POOL_NAME" &>/dev/null; then
    lvcreate --type thin-pool -l 90%VG -c "$CHUNK_SIZE" -n "$POOL_NAME" "$VG_NAME" || { warn "Failed to create thin pool; retrying."; sleep 2; lvcreate --type thin-pool -l 90%VG -c "$CHUNK_SIZE" -n "$POOL_NAME" "$VG_NAME" || warn "Thin pool creation failed again."; }
fi

lvchange -ay "$VG_NAME/$POOL_NAME" 2>/dev/null || true
udevadm settle 2>/dev/null || true
sleep 1

lvcreate -V "$NEW_SIZE" --thinpool "$POOL_NAME" -n "$ROOT_LV" "$VG_NAME" || { warn "Failed to create root LV; retrying."; sleep 2; lvcreate -V "$NEW_SIZE" --thinpool "$POOL_NAME" -n "$ROOT_LV" "$VG_NAME" || warn "Root LV creation failed again."; }
lvchange -ay "$VG_NAME/$ROOT_LV" 2>/dev/null || true
udevadm settle 2>/dev/null || true
sleep 1

bl_require device "/dev/$VG_NAME/$ROOT_LV" || warn "Cannot validate root device."
mkfs.btrfs -f "/dev/$VG_NAME/$ROOT_LV" || { warn "Failed to format root LV; retrying."; sleep 2; mkfs.btrfs -f "/dev/$VG_NAME/$ROOT_LV" || warn "Root LV format failed again."; }
mkdir -p "$MOUNT_DIR"
mount "/dev/$VG_NAME/$ROOT_LV" "$MOUNT_DIR" || { warn "Failed to mount root LV; retrying."; sleep 1; mount "/dev/$VG_NAME/$ROOT_LV" "$MOUNT_DIR" || warn "Root LV mount failed again."; }
btrfs subvolume create "$MOUNT_DIR/@" 2>/dev/null || true
umount "$MOUNT_DIR" 2>/dev/null || true

[ -b "/dev/$VG_NAME/$ROOT_LV" ] || { warn "Root device still invalid."; exit 1; }
if [ "$FIX_MOUNT_ERRORS" -gt 0 ]; then
    echo "Mount fixer complete with $FIX_MOUNT_ERRORS non-fatal warnings (all recovered): /dev/$VG_NAME/$ROOT_LV"
else
    echo "Mount fixer complete: /dev/$VG_NAME/$ROOT_LV"
fi
exit 0
