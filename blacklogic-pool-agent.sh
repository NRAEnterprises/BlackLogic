#!/bin/bash
set -uo pipefail
SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
source "$SCRIPT_DIR/blacklogic-storage.sh" || exit 20
bl_storage_init
ensure_tools lvs vgs lvextend pvcreate parted btrfs jq blockdev udevadm mount umount 2>/dev/null || true

VG_NAME="black_pool"
POOL_NAME="black_pool"
POOL_VOL_NAME="blacklogic"
MOUNT_DIR="/mnt/blackarch"
LOG_FILE="/var/log/blacklogic-pool-agent.log"
THRESHOLD="${POOL_AGENT_THRESHOLD:-70}"
META_THRESHOLD="${POOL_AGENT_META_THRESHOLD:-80}"
EXTEND_STEP_GIB="${POOL_AGENT_STEP:-32}"
LOCK_FILE="/run/lock/blacklogic-pool-agent.lock"

log() { echo "[$(date +%F_%T)] $*" | tee -a "$LOG_FILE"; }
warn() { echo "[$(date +%F_%T)] WARNING: $*" | tee -a "$LOG_FILE" >&2; }
fail() { echo "[$(date +%F_%T)] FATAL: $*" | tee -a "$LOG_FILE" >&2; exit 1; }

# Prevent concurrent execution
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log "Another agent instance is running. Exiting."
    exit 0
fi

if ! lvs "$VG_NAME/$POOL_NAME" &>/dev/null; then
    log "Thin pool not found, nothing to manage."
    exit 0
fi
bl_require_vg "$VG_NAME"
vgchange -ay "$VG_NAME" || fail "Could not activate $VG_NAME"

# Get pool usage
data_pct=0
meta_pct=0
if lvs "$VG_NAME/$POOL_NAME" &>/dev/null; then
    read -r data_pct meta_pct < <(lvs --noheadings -o data_percent,metadata_percent "/dev/$VG_NAME/$POOL_NAME" 2>/dev/null | awk '{gsub(/%/,"",$1); gsub(/%/,"",$2); print $1, $2}')
fi
data_pct=${data_pct:-0}
meta_pct=${meta_pct:-0}
log "Pool: data=${data_pct}% metadata=${meta_pct}% threshold=${THRESHOLD}%/${META_THRESHOLD}%"

# Never enroll a disk or edit a partition table in the background. Grow only
# from extents already enrolled in the verified, current BlackLogic VG.
if awk -v used="$meta_pct" -v limit="$META_THRESHOLD" 'BEGIN {exit !(used >= limit)}'; then
    bl_require_vg "$VG_NAME"
    lvextend --poolmetadatasize +1G "$VG_NAME/$POOL_NAME" || warn "Pool metadata could not grow from existing VG extents."
fi
if awk -v used="$data_pct" -v limit="$THRESHOLD" 'BEGIN {exit !(used >= limit)}'; then
    bl_require_vg "$VG_NAME"
    lvextend -L +"${EXTEND_STEP_GIB}G" "$VG_NAME/$POOL_NAME" || warn "Pool needs more authorized VG capacity; no disks were enrolled."
fi

# Root FS check
ROOT_PATH="/dev/$VG_NAME/$POOL_VOL_NAME"
if [ -b "$ROOT_PATH" ] && mountpoint -q "$MOUNT_DIR" 2>/dev/null; then
    bl_require tree "$MOUNT_DIR"
    bl_require filesystem "$ROOT_PATH"
    root_source=$(findmnt -n -o SOURCE --mountpoint "$MOUNT_DIR") || bl_storage_die "root mount disappeared"
    [ "${root_source%%\[*}" -ef "$ROOT_PATH" ] || bl_storage_die 'unexpected volume mounted as BlackLogic root'
    root_used=$(df --output=pcent "$MOUNT_DIR" 2>/dev/null | tail -n1 | tr -dc '0-9')
    root_used=${root_used:-0}
    if [ "$root_used" -ge 80 ]; then
        log "Root FS at ${root_used}%. Extending thin volume."
        if ! lvextend -V +"${EXTEND_STEP_GIB}G" --thinpool "$POOL_NAME" "$VG_NAME/$POOL_VOL_NAME" 2>/dev/null; then
            log "Thin volume extend failed."
        else
            btrfs filesystem resize max "$MOUNT_DIR" 2>/dev/null || log "Btrfs resize failed."
        fi
    fi
fi

log "Agent check complete."
exit 0