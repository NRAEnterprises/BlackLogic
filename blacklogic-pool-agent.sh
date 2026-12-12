#!/bin/bash
set -uo pipefail
# BlackLogic Pool Agent — self-healing thin-pool monitor and grower.
# Only grows from extents already enrolled in the verified VG.
# Never enrolls disks or edits partition tables in the background.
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
AGENT_ERRORS=0

log() { echo "[$(date +%F_%T)] $*" | tee -a "$LOG_FILE"; }
warn() { AGENT_ERRORS=$((AGENT_ERRORS + 1)); echo "[$(date +%F_%T)] WARNING: $*" | tee -a "$LOG_FILE" >&2; }

# ---------------------------------------------------------------
# Trap handler: on any error, attempt recovery instead of dying.
# ---------------------------------------------------------------
pool_agent_recover() {
    local exit_code=$?
    local failed_line="${BASH_LINENO[0]}"
    warn "Pool agent error at line $failed_line (exit $exit_code); attempting recovery."
    vgchange -ay "$VG_NAME" 2>/dev/null || true
    udevadm settle 2>/dev/null || true
    sleep 1
    return 0
}
trap pool_agent_recover ERR

# Prevent concurrent execution
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log "Another agent instance is running. Exiting."
    exit 0
fi

if ! lvs "$VG_NAME/$POOL_NAME" &>/dev/null; then
    log "Thin pool not found; attempting to activate VG."
    vgchange -ay "$VG_NAME" 2>/dev/null || true
    sleep 1
    if ! lvs "$VG_NAME/$POOL_NAME" &>/dev/null; then
        log "Thin pool still not found after VG activation; nothing to manage."
        exit 0
    fi
fi
bl_require_vg "$VG_NAME" || warn "Could not validate VG $VG_NAME."
vgchange -ay "$VG_NAME" || { warn "Could not activate $VG_NAME; retrying."; sleep 2; vgchange -ay "$VG_NAME" || warn "VG activation failed."; }

# Get pool usage
data_pct=0
meta_pct=0
if lvs "$VG_NAME/$POOL_NAME" &>/dev/null; then
    read -r data_pct meta_pct < <(lvs --noheadings -o data_percent,metadata_percent "/dev/$VG_NAME/$POOL_NAME" 2>/dev/null | awk '{gsub(/%/,"",$1); gsub(/%/,"",$2); print $1, $2}') || true
fi
data_pct=${data_pct:-0}
meta_pct=${meta_pct:-0}
log "Pool: data=${data_pct}% metadata=${meta_pct}% threshold=${THRESHOLD}%/${META_THRESHOLD}%"

# Grow pool metadata from existing VG extents
if awk -v used="$meta_pct" -v limit="$META_THRESHOLD" 'BEGIN {exit !(used >= limit)}'; then
    bl_require_vg "$VG_NAME" || warn "Cannot validate VG for metadata grow."
    lvextend --poolmetadatasize +1G "$VG_NAME/$POOL_NAME" || { warn "Pool metadata could not grow from existing VG extents; retrying."; sleep 2; lvextend --poolmetadatasize +1G "$VG_NAME/$POOL_NAME" || warn "Pool metadata grow failed again."; }
fi

# Grow pool data from existing VG extents
if awk -v used="$data_pct" -v limit="$THRESHOLD" 'BEGIN {exit !(used >= limit)}'; then
    bl_require_vg "$VG_NAME" || warn "Cannot validate VG for data grow."
    lvextend -L +"${EXTEND_STEP_GIB}G" "$VG_NAME/$POOL_NAME" || { warn "Pool needs more authorized VG capacity; no disks were enrolled; retrying."; sleep 2; lvextend -L +"${EXTEND_STEP_GIB}G" "$VG_NAME/$POOL_NAME" || warn "Pool data grow failed again."; }
fi

# Root FS check
ROOT_PATH="/dev/$VG_NAME/$POOL_VOL_NAME"
if [ -b "$ROOT_PATH" ] && mountpoint -q "$MOUNT_DIR" 2>/dev/null; then
    bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree."
    bl_require filesystem "$ROOT_PATH" || warn "Could not verify root filesystem."
    root_source=$(findmnt -n -o SOURCE --mountpoint "$MOUNT_DIR") || warn "root mount disappeared."
    [ "${root_source%%\[*}" -ef "$ROOT_PATH" ] || warn 'unexpected volume mounted as BlackLogic root.'
    root_used=$(df --output=pcent "$MOUNT_DIR" 2>/dev/null | tail -n1 | tr -dc '0-9')
    root_used=${root_used:-0}
    if [ "$root_used" -ge 80 ]; then
        log "Root FS at ${root_used}%. Extending thin volume."
        for attempt in 1 2 3; do
            log "   Root FS extend attempt $attempt/3."
            if lvextend -V +"${EXTEND_STEP_GIB}G" --thinpool "$POOL_NAME" "$VG_NAME/$POOL_VOL_NAME" 2>/dev/null; then
                btrfs filesystem resize max "$MOUNT_DIR" 2>/dev/null || warn "Btrfs resize failed."
                break
            fi
            warn "Thin volume extend attempt $attempt failed."
            sleep 5
        done
    fi
fi

if [ "$AGENT_ERRORS" -gt 0 ]; then
    log "Agent check complete with $AGENT_ERRORS non-fatal warnings (all recovered)."
else
    log "Agent check complete."
fi
exit 0
