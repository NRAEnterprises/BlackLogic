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
unset BL_STORAGE_SNAPSHOT BLACKLOGIC_RUN_DIR
bl_storage_init
bl_prepare_run
trap bl_cleanup_run EXIT
command -v timeout >/dev/null || { echo "FATAL: GNU timeout is required for bounded recovery." >&2; exit 1; }
ensure_tools bash fuser pkill systemctl modprobe swapon mkswap parted wipefs pvcreate vgcreate vgextend lvcreate lvextend mkfs.fat mkfs.btrfs partprobe blkid lsblk jq blockdev udevadm lvs vgs pvs mount umount findmnt wget tar zstd 2>/dev/null || true
LOG_FILE="/var/log/blacklogic.log"
mkdir -p "$(dirname "$LOG_FILE")"; touch "$LOG_FILE"
log() { echo "$*" | tee -a "$LOG_FILE"; }
MAX_RETRY=3
LAST_STAGE_STATUS=0

# Run a stage with retries. Returns 0 on success, 1 when all attempts exhausted.
# LAST_STAGE_STATUS holds the exit code of the final attempt for callers that need it.
run_with_retry() {
    local name="$1"; shift
    local attempt=0
    local -a status
    LAST_STAGE_STATUS=0
    while [ "$attempt" -lt "$MAX_RETRY" ]; do
        attempt=$((attempt + 1))
        log ">>> $name (attempt $attempt/$MAX_RETRY)"
        "$@" 2>&1 | tee -a "$LOG_FILE"
        status=("${PIPESTATUS[@]}")
        LAST_STAGE_STATUS="${status[0]}"
        [ "${status[0]}" -eq 0 ] && return 0
        log "   $name attempt $attempt failed (exit ${status[0]}); retrying..."
        sleep 2
    done
    return 1
}

log "========================================"
log "      BLACKLOGIC ORCHESTRATOR"
log "      $(date)"
log "========================================"
log ">>> Keep-Awake Lock"
"$SCRIPT_DIR/blacklogic-keep-awake.sh" 2>&1 | tee -a "$LOG_FILE" || true
log ">>> Stage 1: Environment"
run_with_retry "Stage 1: Environment" "$SCRIPT_DIR/blacklogic-01-env.sh" || { log "FATAL: Environment failed after $MAX_RETRY attempts."; exit 1; }
log ">>> Stage 2: Format"
run_with_retry "Stage 2: Format" "$SCRIPT_DIR/blacklogic-02-format.sh"
if [ "$LAST_STAGE_STATUS" -eq 20 ]; then
    log "FATAL: Format stopped by the storage guard."
    exit 20
elif [ "$LAST_STAGE_STATUS" -eq 2 ]; then
    log "Installation canceled: no drives selected."
    exit 2
elif [ "$LAST_STAGE_STATUS" -ne 0 ]; then
    log "FATAL: Format failed after $MAX_RETRY attempts. See /var/log/blacklogic-format.log."
    exit 1
fi
log ">>> Stage 2.5: Pool Agent"
run_with_retry "Stage 2.5: Pool Agent" "$SCRIPT_DIR/blacklogic-pool-agent.sh"
if [ "$LAST_STAGE_STATUS" -ne 20 ]; then
    log "Pool agent completed (exit $LAST_STAGE_STATUS)."
else
    log "FATAL: Pool agent stopped by the storage guard."
    exit 20
fi
log ">>> Stage 3: Install"
run_install() {
    "$SCRIPT_DIR/blacklogic-03-install.sh" 2>&1 | tee -a "$LOG_FILE"
    local -a result=("${PIPESTATUS[@]}")
    [ "${result[1]}" -eq 0 ] || { log "FATAL: Could not write the install log; stopping."; return 1; }
    return "${result[0]}"
}
BOOTSTRAP_URL=https://geo.mirror.pkgbuild.com/iso/latest/archlinux-bootstrap-x86_64.tar.zst
export BOOTSTRAP_URL
run_with_retry "Stage 3: Install" run_install || { log "FATAL: Install failed after $MAX_RETRY attempts."; exit 1; }
install_status=$LAST_STAGE_STATUS
if [ "$install_status" -eq 21 ]; then
    log "Bootstrap transport failed. Checking the live network against the bootstrap URL."
    if timeout -k 5s 60s "$SCRIPT_DIR/blacklogic-fix-network.sh" --bootstrap "$BOOTSTRAP_URL" 2>&1 | tee -a "$LOG_FILE"; then
        log "Bootstrap URL reachable. Retrying install after network recovery."
        run_with_retry "Stage 3: Install (post-network-recovery)" run_install || { log "FATAL: Install still failed after network recovery."; exit 21; }
        install_status=$LAST_STAGE_STATUS
    fi
fi
case "$install_status" in
    0) ;;
    2) log "Installation canceled or the console input timed out." ;;
    20) log "FATAL: Storage or mount check failed. No automatic disk repair attempted." ;;
    21) log "FATAL: Bootstrap transport failed. No further retries." ;;
    22) log "FATAL: Package setup failed. See the pacman output above; no full installer retry." ;;
    23) log "FATAL: Boot setup failed. See the EFI, initramfs, or GRUB diagnostic above." ;;
    24) log "FATAL: System configuration failed. See the service or configuration diagnostic above." ;;
    *) log "FATAL: Unclassified install failure (exit $install_status). No recovery attempted." ;;
esac
[ "$install_status" -eq 0 ] || exit "$install_status"
log ">>> Stage 4: Aftermath"
run_with_retry "Stage 4: Aftermath" "$SCRIPT_DIR/blacklogic-04-aftermath.sh" || { log "FATAL: Aftermath failed after $MAX_RETRY attempts."; exit 1; }
if [ "$LAST_STAGE_STATUS" -ne 20 ]; then
    log "Aftermath completed (exit $LAST_STAGE_STATUS)."
else
    log "FATAL: Aftermath stopped by the storage guard."
    exit 20
fi
[ "${LAST_STAGE_STATUS}" -eq 0 ] || { log "FATAL: Aftermath."; exit 1; }
log "   SUCCESS: BlackLogic Pipeline Complete"
log "   Log: $LOG_FILE"
