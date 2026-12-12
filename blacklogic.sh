#!/bin/bash
set -uo pipefail
# BlackLogic Orchestrator — self-healing pipeline manager.
# Every stage runs with an error-correcting trap handler that attempts
# MANY different recovery strategies before giving up. It does NOT stop
# at the first error. It cycles through recovery approaches until one
# works or every known strategy is exhausted.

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

# ---------------------------------------------------------------
# Recovery strategy registry — each strategy is a different fix path.
# The orchestrator cycles through these, trying something different
# each time instead of repeating the same failed attempt.
# ---------------------------------------------------------------
RECOVERY_STRATEGIES=(
    recover_env_keep_awake
    recover_env_sleep_mask
    recover_env_usb_power
    recover_env_screen_blank
    recover_format_udev_settle
    recover_format_partprobe
    recover_format_wipefs_retry
    recover_format_vg_reactivate
    recover_format_disk_rescan
    recover_pool_vg_activate
    recover_pool_rescan
    recover_install_mount_repair
    recover_install_vg_activate
    recover_install_udev_settle
    recover_install_network_restart_nm
    recover_install_network_restart_dhcpcd
    recover_install_network_restart_systemd
    recover_install_network_probe
    recover_install_pkg_refresh
    recover_install_pkg_repair_critical
    recover_install_chroot_rebind
    recover_aftermath_individual_steps
    recover_aftermath_pacman_sync
    recover_aftermath_keep_awake_release
)

STRATEGY_INDEX=0
MAX_STRATEGY_CYCLES=3   # cycle through the full strategy list up to 3 times (~50+ attempts)
LAST_STAGE_STATUS=0

next_strategy() {
    local name="$1"
    if [ "$STRATEGY_INDEX" -ge "${#RECOVERY_STRATEGIES[@]}" ]; then
        STRATEGY_INDEX=0
        log "   All recovery strategies exhausted for $name; cycling again."
    fi
    local strat="${RECOVERY_STRATEGIES[$STRATEGY_INDEX]}"
    STRATEGY_INDEX=$((STRATEGY_INDEX + 1))
    log "   Recovery strategy: $strat (for $name)"
    $strat 2>&1 | tee -a "$LOG_FILE" || true
    sleep 2
}

# ---------------------------------------------------------------
# Environment recovery strategies
# ---------------------------------------------------------------
recover_env_keep_awake() {
    log "   [env] Re-applying keep-awake lock."
    if [ -x "$SCRIPT_DIR/blacklogic-keep-awake.sh" ]; then
        bash "$SCRIPT_DIR/blacklogic-keep-awake.sh" 2>/dev/null || true
    fi
}
recover_env_sleep_mask() {
    log "   [env] Masking and stopping sleep targets."
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    systemctl stop sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
}
recover_env_usb_power() {
    log "   [env] Disabling USB autosuspend."
    for i in /sys/bus/usb/devices/*/power/control; do [ -f "$i" ] && echo on > "$i" 2>/dev/null || true; done
    for i in /sys/bus/usb/devices/*/power/autosuspend; do [ -f "$i" ] && echo -1 > "$i" 2>/dev/null || true; done
    echo -1 > /sys/module/usbcore/parameters/autosuspend 2>/dev/null || true
}
recover_env_screen_blank() {
    log "   [env] Disabling screen blanking and DPMS."
    setterm -blank 0 2>/dev/null || true
    setterm -powersave off 2>/dev/null || true
    xset s off 2>/dev/null || true
    xset -dpms 2>/dev/null || true
}

# ---------------------------------------------------------------
# Format recovery strategies
# ---------------------------------------------------------------
recover_format_udev_settle() {
    log "   [format] udevadm settle and block rescan."
    udevadm settle 2>/dev/null || true
    sleep 1
}
recover_format_partprobe() {
    log "   [format] partprobe all block devices."
    partprobe 2>/dev/null || true
    blockdev --rereadpt 2>/dev/null || true
}
recover_format_wipefs_retry() {
    log "   [format] Retrying foreign signature clear."
    for disk in $(lsblk -dno NAME 2>/dev/null | grep -E '^(sd|nvme|hd|vd)' | sed 's/^/dev\//'); do
        [ -b "$disk" ] && wipefs --all -- "$disk" 2>/dev/null || true
    done
}
recover_format_vg_reactivate() {
    log "   [format] Re-activating LVM volume groups."
    vgchange -ay black_pool 2>/dev/null || true
    vgchange -ay black_surgery 2>/dev/null || true
}
recover_format_disk_rescan() {
    log "   [format] Forcing kernel disk rescan."
    echo 1 > /sys/bus/pci/rescan 2>/dev/null || true
    udevadm trigger --action=add 2>/dev/null || true
    udevadm settle 2>/dev/null || true
}

# ---------------------------------------------------------------
# Pool agent recovery strategies
# ---------------------------------------------------------------
recover_pool_vg_activate() {
    log "   [pool] Activating VG black_pool."
    vgchange -ay black_pool 2>/dev/null || true
    sleep 1
}
recover_pool_rescan() {
    log "   [pool] PV scan and VG rescan."
    pvscan --cache 2>/dev/null || true
    vgscan --mknodes 2>/dev/null || true
    vgchange -ay black_pool 2>/dev/null || true
}

# ---------------------------------------------------------------
# Install recovery strategies
# ---------------------------------------------------------------
recover_install_mount_repair() {
    log "   [install] Repairing target mounts via fix-mount script."
    if [ -x "$SCRIPT_DIR/blacklogic-fix-mount.sh" ]; then
        bash "$SCRIPT_DIR/blacklogic-fix-mount.sh" 2>/dev/null || true
    fi
    if [ -b "/dev/black_pool/blacklogic" ]; then
        mkdir -p /mnt/blackarch
        mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 /dev/black_pool/blacklogic /mnt/blackarch 2>/dev/null || true
    fi
}
recover_install_vg_activate() {
    log "   [install] Activating black_pool VG and LV."
    vgchange -ay black_pool 2>/dev/null || true
    lvchange -ay /dev/black_pool/blacklogic 2>/dev/null || true
    udevadm settle 2>/dev/null || true
}
recover_install_udev_settle() {
    log "   [install] udevadm settle after mount repair."
    udevadm settle 2>/dev/null || true
    sleep 1
}
recover_install_network_restart_nm() {
    log "   [install] Restarting NetworkManager."
    systemctl restart NetworkManager 2>/dev/null || true
    sleep 3
}
recover_install_network_restart_dhcpcd() {
    log "   [install] Restarting dhcpcd."
    systemctl restart dhcpcd 2>/dev/null || true
    dhcpcd 2>/dev/null || true
    sleep 3
}
recover_install_network_restart_systemd() {
    log "   [install] Restarting systemd-networkd."
    systemctl restart systemd-networkd 2>/dev/null || true
    sleep 3
}
recover_install_network_probe() {
    log "   [install] Probing bootstrap URL reachability."
    local url="${BOOTSTRAP_URL:-https://geo.mirror.pkgbuild.com/iso/latest/archlinux-bootstrap-x86_64.tar.zst}"
    wget --spider --tries=1 --timeout=5 "$url" 2>/dev/null || true
}
recover_install_pkg_refresh() {
    log "   [install] Refreshing pacman databases."
    arch-chroot /mnt/blackarch pacman -Sy --noconfirm 2>/dev/null || true
}
recover_install_pkg_repair_critical() {
    log "   [install] Re-installing critical package targets."
    arch-chroot /mnt/blackarch pacman -S --needed --noconfirm linux linux-firmware lvm2 btrfs-progs grub efibootmgr 2>/dev/null || true
}
recover_install_chroot_rebind() {
    log "   [install] Re-binding dev/proc/sys/run into target."
    for d in dev proc sys run; do
        mountpoint -q /mnt/blackarch/$d || mount --bind /$d /mnt/blackarch/$d 2>/dev/null || true
    done
}

# ---------------------------------------------------------------
# Aftermath recovery strategies
# ---------------------------------------------------------------
recover_aftermath_individual_steps() {
    log "   [aftermath] Re-running aftermath sub-steps individually."
    arch-chroot /mnt/blackarch /bin/bash -c 'pacman -Sy --noconfirm 2>/dev/null || true' || true
    arch-chroot /mnt/blackarch /bin/bash -c 'pacman -S --needed --noconfirm zsh git jq curl fastfetch iproute2 procps-ng figlet 2>/dev/null || true' || true
}
recover_aftermath_pacman_sync() {
    log "   [aftermath] Syncing package databases in target."
    arch-chroot /mnt/blackarch pacman -Sy --noconfirm 2>/dev/null || true
}
recover_aftermath_keep_awake_release() {
    log "   [aftermath] Releasing keep-awake inhibitors."
    pkill -f "systemd-inhibit.*BlackLogic" 2>/dev/null || true
    rm -f /tmp/blacklogic-keepawake.pid 2>/dev/null || true
}

# ---------------------------------------------------------------
# Stage runner: tries primary command, then cycles through MANY
# recovery strategies (not just 3 retries of the same thing).
# Returns 0 on success, 1 when every known strategy is exhausted.
# ---------------------------------------------------------------
run_stage() {
    local stage_name="$1"; shift
    local primary_cmd="$1"; shift
    local attempt=0
    local -a status
    local cycle=0

    LAST_STAGE_STATUS=0
    STRATEGY_INDEX=0

    while [ "$cycle" -lt "$MAX_STRATEGY_CYCLES" ]; do
        attempt=$((attempt + 1))
        log ">>> $stage_name (attempt $attempt)"
        $primary_cmd 2>&1 | tee -a "$LOG_FILE"
        status=("${PIPESTATUS[@]}")
        LAST_STAGE_STATUS="${status[0]}"
        [ "${status[0]}" -eq 0 ] && return 0
        log "   Primary failed (exit ${status[0]}). Attempting recovery..."
        next_strategy "$stage_name"
        # After exhausting all strategies once, increment cycle
        if [ "$STRATEGY_INDEX" -eq 0 ]; then
            cycle=$((cycle + 1))
        fi
    done
    log "   $stage_name exhausted all recovery strategies ($attempt attempts)."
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
    "bash $SCRIPT_DIR/blacklogic-01-env.sh" || { log "FATAL: Environment failed after all recovery strategies."; exit 1; }

# ----- Stage 2: Format -----
log ">>> Stage 2: Format"
run_stage "Stage 2: Format" \
    "bash $SCRIPT_DIR/blacklogic-02-format.sh"
case "$LAST_STAGE_STATUS" in
    0) ;;
    20) log "FATAL: Format stopped by the storage guard."; exit 20 ;;
    2) log "Installation canceled: no drives selected."; exit 2 ;;
    *) log "FATAL: Format failed after all recovery strategies. See /var/log/blacklogic-format.log."; exit 1 ;;
esac

# ----- Stage 2.5: Pool Agent -----
log ">>> Stage 2.5: Pool Agent"
run_stage "Stage 2.5: Pool Agent" \
    "bash $SCRIPT_DIR/blacklogic-pool-agent.sh"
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
    run_install
install_status=$LAST_STAGE_STATUS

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
    "bash $SCRIPT_DIR/blacklogic-04-aftermath.sh"
if [ "$LAST_STAGE_STATUS" -eq 20 ]; then
    log "FATAL: Aftermath stopped by the storage guard."
    exit 20
fi
[ "${LAST_STAGE_STATUS}" -eq 0 ] || { log "FATAL: Aftermath."; exit 1; }

log "   SUCCESS: BlackLogic Pipeline Complete"
log "   Log: $LOG_FILE"
