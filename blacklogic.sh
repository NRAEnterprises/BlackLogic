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
# Failure recording / learning.
# Every primary failure and every recovery attempt is appended as
# one JSON object per line to FAILURE_LOG:
#   {"ts":...,"stage":...,"attempt":N,"exit":N,"signature":"...",
#    "strategy":"...","strategy_exit":N,"outcome":"...","error":"..."}
# run_stage uses this run's tried-set to skip strategies that have
# already failed for the stage; the log on disk persists across
# runs for inspection (and is the first thing to upload when stuck).
# ---------------------------------------------------------------
FAILURE_LOG="/var/log/blacklogic-failures.log"
touch "$FAILURE_LOG" 2>/dev/null || FAILURE_LOG=/tmp/blacklogic-failures.log
MAX_STAGE_ATTEMPTS=50   # hard safety cap per stage; see run_stage
LAST_STAGE_STATUS=0

json_escape() {
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/ }
    s=${s//$'\t'/ }
    s=${s//$'\r'/ }
    printf '%s' "$s"
}

record_failure() {
    # record_failure stage attempt exit_code signature strategy strategy_exit outcome error
    local stage="$1" attempt="$2" code="$3" sig="$4" strat="$5" sexit="$6" outcome="$7" err="$8"
    [ -z "$sexit" ] && sexit=0
    printf '{"ts":"%s","stage":"%s","attempt":%s,"exit":%s,"signature":"%s","strategy":"%s","strategy_exit":%s,"outcome":"%s","error":"%s"}\n' \
        "$(date -Iseconds 2>/dev/null || date +%FT%T%z)" \
        "$(json_escape "$stage")" "$attempt" "$code" \
        "$(json_escape "$sig")" "$(json_escape "$strat")" "$sexit" \
        "$(json_escape "$outcome")" "$(json_escape "$err")" >> "$FAILURE_LOG" 2>/dev/null || true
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
# NOTE: there is deliberately no blanket wipefs recovery here. Signature
# clearing happens only inside blacklogic-02-format.sh, guarded by the
# storage guard, on user-selected disks only.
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
# Stage runner with learning.
#   run_stage "Stage name" "primary command" strategy1 strategy2 ...
#
# Behavior:
#   - Runs the primary command. On success, records outcome=success
#     and returns 0.
#   - On failure, records the failure (stage, attempt, exit code,
#     error signature, last error lines) to FAILURE_LOG.
#   - Picks the NEXT strategy for THIS stage that has not yet been
#     tried in this run_stage call, runs it, records its outcome.
#     A strategy that already failed for this stage is never retried
#     unless the failure signature changed (a progress signal).
#   - When every strategy for the stage has been tried and the
#     failure signature is unchanged, stops: repeating the same
#     approaches against the same failure does not help.
#   - Exit 20 (storage-guard safety refusal) and exit 2 (user cancel)
#     are terminal by design: recorded, then returned immediately.
#     Auto-recovery never overrides the storage safety guard or a
#     user cancellation.
#   - Hard cap MAX_STAGE_ATTEMPTS guarantees termination.
# Returns 0 on success, 1 on exhaustion. LAST_STAGE_STATUS holds the
# final primary exit code.
# ---------------------------------------------------------------
run_stage() {
    local stage_name="$1"; shift
    local primary_cmd="$1"; shift
    local -a strategies=("$@")
    local attempt=0
    local -a status
    local -A tried=()
    local prev_sig=""
    local sig="" excerpt="" strat="" sexit=0 tmp_out=""

    LAST_STAGE_STATUS=0

    while [ "$attempt" -lt "$MAX_STAGE_ATTEMPTS" ]; do
        attempt=$((attempt + 1))
        log ">>> $stage_name (attempt $attempt)"
        tmp_out=$(mktemp 2>/dev/null) || tmp_out=/tmp/blacklogic-stage.out
        $primary_cmd 2>&1 | tee "$tmp_out" | tee -a "$LOG_FILE"
        status=("${PIPESTATUS[@]}")
        LAST_STAGE_STATUS="${status[0]}"
        excerpt=$(grep -v '^[[:space:]]*$' "$tmp_out" 2>/dev/null | tail -n 3 | tr '\n' ' ' | cut -c1-300)
        sig="$stage_name|${status[0]}|$(printf '%s' "$excerpt" | tail -c 120 | sed 's/[0-9]\+/N/g')"
        rm -f "$tmp_out" 2>/dev/null || true

        if [ "${status[0]}" -eq 0 ]; then
            record_failure "$stage_name" "$attempt" 0 "$sig" "" 0 success "$excerpt"
            return 0
        fi

        record_failure "$stage_name" "$attempt" "${status[0]}" "$sig" "" "" failed "$excerpt"
        log "   Primary failed (exit ${status[0]})."

        # Terminal by design: storage-guard refusal (20) / user cancel (2).
        if [ "${status[0]}" -eq 20 ] || [ "${status[0]}" -eq 2 ]; then
            log "   Exit ${status[0]} is terminal (storage guard refusal / user cancel); not retrying."
            return 1
        fi

        # Pick the next untried strategy for THIS stage.
        strat=""
        local s
        for s in "${strategies[@]}"; do
            [ -z "${tried[$s]:-}" ] && { strat="$s"; break; }
        done

        if [ -z "$strat" ]; then
            # All strategies tried. Continue only if the failure mode
            # changed since the previous pass (real progress signal).
            if [ -n "$prev_sig" ] && [ "$sig" != "$prev_sig" ]; then
                log "   All strategies tried, but failure mode changed; resetting strategy set."
                tried=()
                prev_sig="$sig"
                continue
            fi
            log "   $stage_name: all ${#strategies[@]} recovery strategies exhausted against the same failure (signature unchanged). Giving up after $attempt attempts."
            record_failure "$stage_name" "$attempt" "${status[0]}" "$sig" "" "" exhausted "$excerpt"
            return 1
        fi
        prev_sig="$sig"
        tried["$strat"]=1
        log "   Trying recovery strategy: $strat"
        $strat 2>&1 | tee -a "$LOG_FILE"
        sexit="${PIPESTATUS[0]}"
        record_failure "$stage_name" "$attempt" "${status[0]}" "$sig" "$strat" "$sexit" recovery_attempted "$excerpt"
        sleep 2
    done

    log "   $stage_name hit the hard attempt cap ($MAX_STAGE_ATTEMPTS). Giving up."
    record_failure "$stage_name" "$attempt" "$LAST_STAGE_STATUS" "$sig" "" "" exhausted "$excerpt"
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
    recover_env_keep_awake recover_env_sleep_mask recover_env_usb_power recover_env_screen_blank \
    || { log "FATAL: Environment failed after all recovery strategies."; exit 1; }

# ----- Stage 2: Format -----
log ">>> Stage 2: Format"
run_stage "Stage 2: Format" \
    "bash $SCRIPT_DIR/blacklogic-02-format.sh" \
    recover_format_udev_settle recover_format_partprobe recover_format_vg_reactivate recover_format_disk_rescan
case "$LAST_STAGE_STATUS" in
    0) ;;
    20) log "FATAL: Format stopped by the storage guard."; exit 20 ;;
    2) log "Installation canceled: no drives selected."; exit 2 ;;
    *) log "FATAL: Format failed after all recovery strategies. See /var/log/blacklogic-format.log."; exit 1 ;;
esac

# ----- Stage 2.5: Pool Agent -----
log ">>> Stage 2.5: Pool Agent"
run_stage "Stage 2.5: Pool Agent" \
    "bash $SCRIPT_DIR/blacklogic-pool-agent.sh" \
    recover_pool_vg_activate recover_pool_rescan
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
    recover_install_mount_repair recover_install_vg_activate recover_install_udev_settle \
    recover_install_network_restart_nm recover_install_network_restart_dhcpcd recover_install_network_restart_systemd \
    recover_install_network_probe recover_install_pkg_refresh recover_install_pkg_repair_critical \
    recover_install_chroot_rebind
install_status=$LAST_STAGE_STATUS

case "$install_status" in
    0) ;;
    2) log "Installation canceled or the console input timed out." ;;
    20) log "FATAL: Storage or mount check failed. No automatic disk repair attempted." ;;
    21) log "FATAL: Bootstrap transport failed after all network recovery strategies." ;;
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
    recover_aftermath_individual_steps recover_aftermath_pacman_sync recover_aftermath_keep_awake_release
if [ "$LAST_STAGE_STATUS" -eq 20 ]; then
    log "FATAL: Aftermath stopped by the storage guard."
    exit 20
fi
[ "${LAST_STAGE_STATUS}" -eq 0 ] || { log "FATAL: Aftermath."; exit 1; }

log "   SUCCESS: BlackLogic Pipeline Complete"
log "   Log: $LOG_FILE"
