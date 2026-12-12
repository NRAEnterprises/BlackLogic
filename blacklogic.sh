#!/bin/bash
set -uo pipefail
# BlackLogic Orchestrator — self-healing pipeline manager.
# Every stage retries with multiple recovery strategies before giving up.
# Nothing exits on the first error unless every recovery is exhausted.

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
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }
MAX_RETRY=3
RECOVERY_DELAY=5
LAST_STAGE_STATUS=0

# ---------------------------------------------------------------
# Recovery strategies — each one attempts a different fix path
# ---------------------------------------------------------------

recover_environment() {
    log "   Recovery: re-running environment stage with keep-awake fallback."
    if [ -x "$SCRIPT_DIR/blacklogic-keep-awake.sh" ]; then
        bash "$SCRIPT_DIR/blacklogic-keep-awake.sh" 2>/dev/null || true
    fi
    # Mask sleep targets manually if keep-awake script is missing or failed
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    systemctl stop sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    return 0
}

recover_format() {
    log "   Recovery: attempting drive repair before re-formatting."
    if [ -x "$SCRIPT_DIR/blacklogic-fix-drives.sh" ]; then
        bash "$SCRIPT_DIR/blacklogic-fix-drives.sh" --wipe-signatures /dev/WHOLE_DISK 2>/dev/null || true
    fi
    # Re-probe block devices so the storage guard sees a fresh inventory
    udevadm settle 2>/dev/null || true
    partprobe 2>/dev/null || true
    sleep 2
    return 0
}

recover_pool_agent() {
    log "   Recovery: re-checking VG activation and pool state."
    vgchange -ay black_pool 2>/dev/null || true
    vgchange -ay black_surgery 2>/dev/null || true
    udevadm settle 2>/dev/null || true
    sleep 1
    return 0
}

recover_install_mount() {
    log "   Recovery: repairing target mounts before re-installing."
    if [ -x "$SCRIPT_DIR/blacklogic-fix-mount.sh" ]; then
        bash "$SCRIPT_DIR/blacklogic-fix-mount.sh" 2>/dev/null || true
    fi
    vgchange -ay black_pool 2>/dev/null || true
    udevadm settle 2>/dev/null || true
    sleep 1
    return 0
}

recover_install_network() {
    local bootstrap_url="$1"
    log "   Recovery: probing bootstrap URL and restarting network services."
    if [ -x "$SCRIPT_DIR/blacklogic-fix-network.sh" ]; then
        bash "$SCRIPT_DIR/blacklogic-fix-network.sh" --bootstrap "$bootstrap_url" 2>/dev/null || true
    fi
    # Also try the other network services directly
    for svc in NetworkManager systemd-networkd dhcpcd; do
        systemctl restart "$svc" 2>/dev/null || true
    done
    sleep 3
    return 0
}

recover_install_packages() {
    log "   Recovery: refreshing package databases and retrying package install."
    arch-chroot /mnt/blackarch pacman -Sy --noconfirm 2>/dev/null || true
    return 0
}

recover_aftermath() {
    log "   Recovery: re-running aftermath sub-steps individually."
    if [ -x "$SCRIPT_DIR/blacklogic-04-aftermath.sh" ]; then
        bash "$SCRIPT_DIR/blacklogic-04-aftermath.sh" 2>/dev/null || true
    fi
    return 0
}

# ---------------------------------------------------------------
# Stage runner: tries primary command, then recovery, then primary again.
# Returns 0 on success, 1 when all attempts exhausted.
# ---------------------------------------------------------------
run_stage() {
    local stage_name="$1"; shift
    local primary_cmd="$1"; shift
    local recovery_cmd="$1"; shift
    local attempt=0
    local -a status

    while [ "$attempt" -lt "$MAX_RETRY" ]; do
        attempt=$((attempt + 1))
        log ">>> $stage_name (attempt $attempt/$MAX_RETRY)"
        $primary_cmd 2>&1 | tee -a "$LOG_FILE"
        status=("${PIPESTATUS[@]}")
        LAST_STAGE_STATUS="${status[0]}"
        [ "${status[0]}" -eq 0 ] && return 0
        log "   Primary failed (exit ${status[0]}). Attempting recovery..."
        $recovery_cmd 2>&1 | tee -a "$LOG_FILE" || true
        sleep "$RECOVERY_DELAY"
    done
    log "   $stage_name exhausted all $MAX_RETRY attempts."
    return 1
}

log "========================================"
log "      BLACKLOGIC ORCHESTRATOR"
log "      $(date)"
log "========================================"

# ----- Stage 0: Keep-Awake Lock (best effort, never fatal) -----
log ">>> Keep-Awake Lock"
bash "$SCRIPT_DIR/blacklogic-keep-awake.sh" 2>&1 | tee -a "$LOG_FILE" || true

# ----- Stage 1: Environment -----
log ">>> Stage 1: Environment"
run_stage "Stage 1: Environment" \
    "bash $SCRIPT_DIR/blacklogic-01-env.sh" \
    "recover_environment" || { log "FATAL: Environment failed after all recovery attempts."; exit 1; }

# ----- Stage 2: Format -----
log ">>> Stage 2: Format"
run_stage "Stage 2: Format" \
    "bash $SCRIPT_DIR/blacklogic-02-format.sh" \
    "recover_format"
case "$LAST_STAGE_STATUS" in
    0) ;;
    20) log "FATAL: Format stopped by the storage guard."; exit 20 ;;
    2) log "Installation canceled: no drives selected."; exit 2 ;;
    *) log "FATAL: Format failed after all recovery attempts. See /var/log/blacklogic-format.log."; exit 1 ;;
esac

# ----- Stage 2.5: Pool Agent -----
log ">>> Stage 2.5: Pool Agent"
run_stage "Stage 2.5: Pool Agent" \
    "bash $SCRIPT_DIR/blacklogic-pool-agent.sh" \
    "recover_pool_agent"
if [ "$LAST_STAGE_STATUS" -eq 20 ]; then
    log "FATAL: Pool agent stopped by the storage guard."
    exit 20
fi
log "   Pool agent completed (exit $LAST_STAGE_STATUS)."

# ----- Stage 3: Install -----
log ">>> Stage 3: Install"
run_install() {
    "$SCRIPT_DIR/blacklogic-03-install.sh" 2>&1 | tee -a "$LOG_FILE"
    local -a result=("${PIPESTATUS[@]}")
    [ "${result[1]}" -eq 0 ] || { log "FATAL: Could not write the install log; stopping."; return 1; }
    return "${result[0]}"
}
BOOTSTRAP_URL=https://geo.mirror.pkgbuild.com/iso/latest/archlinux-bootstrap-x86_64.tar.zst
export BOOTSTRAP_URL

run_stage "Stage 3: Install" \
    run_install \
    "recover_install_mount"
install_status=$LAST_STAGE_STATUS

if [ "$install_status" -eq 21 ]; then
    log "Bootstrap transport failed. Attempting network recovery."
    recover_install_network "$BOOTSTRAP_URL"
    log "   Retrying install after network recovery."
    run_stage "Stage 3: Install (post-network-recovery)" \
        run_install \
        "recover_install_packages"
    install_status=$LAST_STAGE_STATUS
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

# ----- Stage 4: Aftermath -----
log ">>> Stage 4: Aftermath"
run_stage "Stage 4: Aftermath" \
    "bash $SCRIPT_DIR/blacklogic-04-aftermath.sh" \
    "recover_aftermath"
if [ "$LAST_STAGE_STATUS" -eq 20 ]; then
    log "FATAL: Aftermath stopped by the storage guard."
    exit 20
fi
[ "${LAST_STAGE_STATUS}" -eq 0 ] || { log "FATAL: Aftermath."; exit 1; }

log "   SUCCESS: BlackLogic Pipeline Complete"
log "   Log: $LOG_FILE"
