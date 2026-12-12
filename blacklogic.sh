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
log "========================================"
log "      BLACKLOGIC ORCHESTRATOR"
log "      $(date)"
log "========================================"
log ">>> Keep-Awake Lock"
"$SCRIPT_DIR/blacklogic-keep-awake.sh" 2>&1 | tee -a "$LOG_FILE" || true
log ">>> Stage 1: Environment"
"$SCRIPT_DIR/blacklogic-01-env.sh" 2>&1 | tee -a "$LOG_FILE" || { log "FATAL: Env."; exit 1; }
log ">>> Stage 2: Format"
"$SCRIPT_DIR/blacklogic-02-format.sh" 2>&1 | tee -a "$LOG_FILE"
format_status=("${PIPESTATUS[@]}")
if [ "${format_status[0]}" -eq 20 ]; then
    log "FATAL: Format stopped by the storage guard."
    exit 20
elif [ "${format_status[0]}" -eq 2 ]; then
    log "Installation canceled: no drives selected."
    exit 2
elif [ "${format_status[0]}" -ne 0 ] || [ "${format_status[1]}" -ne 0 ]; then
    log "FATAL: Format failed. No automatic disk cleanup or retry was attempted. See /var/log/blacklogic-format.log."
    exit 1
fi
log ">>> Stage 2.5: Pool Agent"
"$SCRIPT_DIR/blacklogic-pool-agent.sh" 2>&1 | tee -a "$LOG_FILE"
pool_status=("${PIPESTATUS[@]}")
[ "${pool_status[0]}" -ne 20 ] || exit 20
log ">>> Stage 3: Install"
run_install() {
    "$SCRIPT_DIR/blacklogic-03-install.sh" 2>&1 | tee -a "$LOG_FILE"
    local -a result=("${PIPESTATUS[@]}")
    [ "${result[1]}" -eq 0 ] || { log "FATAL: Could not write the install log; stopping."; return 1; }
    return "${result[0]}"
}
BOOTSTRAP_URL=https://geo.mirror.pkgbuild.com/iso/latest/archlinux-bootstrap-x86_64.tar.zst
export BOOTSTRAP_URL
run_install
install_status=$?
if [ "$install_status" -eq 21 ]; then
    log "Bootstrap transport failed. Checking the live network against the bootstrap URL."
    if timeout -k 5s 60s "$SCRIPT_DIR/blacklogic-fix-network.sh" --bootstrap "$BOOTSTRAP_URL" 2>&1 | tee -a "$LOG_FILE"; then
        log "Bootstrap URL reachable. Retrying once, before any configuration prompts."
        run_install
        install_status=$?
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
"$SCRIPT_DIR/blacklogic-04-aftermath.sh" 2>&1 | tee -a "$LOG_FILE"
after_status=("${PIPESTATUS[@]}")
[ "${after_status[0]}" -ne 20 ] || exit 20
[ "${after_status[0]}" -eq 0 ] && [ "${after_status[1]}" -eq 0 ] || { log "FATAL: Aftermath."; exit 1; }
log "   SUCCESS: BlackLogic Pipeline Complete"
log "   Log: $LOG_FILE"
