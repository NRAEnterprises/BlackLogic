#!/bin/bash
set -Eeuo pipefail
SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
source "$SCRIPT_DIR/blacklogic-storage.sh" || exit 20
bl_storage_init
ensure_tools parted wipefs pvcreate vgcreate vgextend lvcreate lvextend mkfs.fat mkfs.btrfs partprobe blkid lsblk jq blockdev udevadm smartctl mdadm fuser pkill systemctl modprobe swapon mkswap lvs vgs pvs mount umount findmnt wget tar zstd 2>/dev/null || true

VG_NAME="black_pool"
POOL_NAME="black_pool"
NEW_SIZE="64GiB"
CHUNK_SIZE="1G"
STATE_FILE=$(bl_state_path) || exit 20
if [ -z "$STATE_FILE" ]; then
    bl_prepare_run
    OWN_RUN_DIR=1
    STATE_FILE=$(bl_state_path) || exit 20
fi
LOG_FILE="/var/log/blacklogic-format.log"
PROGRESS_FILE="$BLACKLOGIC_RUN_DIR/progress"
STARTING_POOL_GIB="64"
LOCK_FILE="/run/lock/blacklogic-format.lock"
MAX_PART_WAIT="60"
# Include room for GPT backup metadata and 4 GiB recovery LV + LVM overhead.
SURGERY_END_MIB=5761
NVME_SWAP_END_MIB=13953
MIB_BYTES=1048576
FORMAT_STARTED=0
EFI_PART_SAVED=0
FIRMWARE_DETECTED=0

mkdir -p /tmp
: > "$PROGRESS_FILE"
warn() { echo "WARNING: $*" >&2; }
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }
fail() { echo "FATAL: $*" >&2; exit 1; }
format_exit_notice() {
    local status=$?
    if [ "$status" -ne 0 ] && [ "$FORMAT_STARTED" -eq 1 ]; then
        echo "WARNING: Formatting stopped after disk changes began; selected disks may be partially modified. No rollback was attempted." >&2
    fi
    if [ "${OWN_RUN_DIR:-0}" -eq 1 ]; then bl_cleanup_run; fi
}
trap format_exit_notice EXIT

# Prevent concurrent execution
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "Another format instance is running. Exiting."
    exit 1
fi

record_drive_done() {
    local d="$1"
    [ -n "$d" ] || return 0
    grep -qxF "$d" "$PROGRESS_FILE" 2>/dev/null || echo "$d" >> "$PROGRESS_FILE"
    sort -u "$PROGRESS_FILE" -o "$PROGRESS_FILE"
}

is_drive_done() {
    local d="$1"
    grep -qxF "$d" "$PROGRESS_FILE" 2>/dev/null
}

make_uuid() {
    local hex seed="$1"
    hex=$(printf '%s' "$seed" | sha256sum | cut -c1-32)
    printf '%s-%s-%s-%s-%s' "${hex:0:8}" "${hex:8:4}" "${hex:12:4}" "${hex:16:4}" "${hex:20:12}"
}

clear_foreign_signatures() {
    local dev="$1"
    bl_require idle "$dev"
    wipefs --all -- "$dev" || fail "Cannot clear signatures on $dev."
}

wait_for_partition() {
    local part="$1" max="$2" i=0
    while [ "$i" -lt "$max" ]; do
        [ -b "$part" ] && return 0
        udevadm settle 2>/dev/null || true
        partprobe "$(echo "$part" | sed 's/[0-9]*$//;s/p$//')" 2>/dev/null || true
        sleep 1
        i=$((i + 1))
    done
    return 1
}

disk_healthy() {
    local dev="$1"
    if command -v smartctl >/dev/null 2>&1; then
        smartctl -H "$dev" 2>/dev/null | grep -qi "PASSED" || return 1
    fi
    local sz
    sz=$(blockdev --getsize64 "$dev" 2>/dev/null || echo 0)
    [ "$sz" -ge 1073741824 ] || return 1
    return 0
}

detect_firmware() {
    log "Detecting firmware requirements..."

    # CPU microcode
    if [ -f /proc/cpuinfo ]; then
        if grep -q "GenuineIntel" /proc/cpuinfo; then
            echo "intel-ucode" >> "$STATE_FILE.firmware"
            FIRMWARE_DETECTED=1
        elif grep -q "AuthenticAMD" /proc/cpuinfo; then
            echo "amd-ucode" >> "$STATE_FILE.firmware"
            FIRMWARE_DETECTED=1
        fi
    fi

    # GPU detection
    if command -v lspci >/dev/null 2>&1; then
        if lspci | grep -qi "NVIDIA"; then
            echo "nvidia" >> "$STATE_FILE.firmware"
            echo "nvidia-utils" >> "$STATE_FILE.firmware"
            FIRMWARE_DETECTED=1
        fi
        if lspci | grep -qi "AMD/ATI\|Advanced Micro Devices.*VGA"; then
            echo "xf86-video-amdgpu" >> "$STATE_FILE.firmware"
            echo "mesa" >> "$STATE_FILE.firmware"
            echo "vulkan-radeon" >> "$STATE_FILE.firmware"
            FIRMWARE_DETECTED=1
        fi
        if lspci | grep -qi "Intel.*Graphics"; then
            echo "xf86-video-intel" >> "$STATE_FILE.firmware"
            echo "mesa" >> "$STATE_FILE.firmware"
            echo "vulkan-intel" >> "$STATE_FILE.firmware"
            FIRMWARE_DETECTED=1
        fi
    fi

    # Wireless firmware
    if command -v lspci >/dev/null 2>&1; then
        lspci | grep -qi "Intel.*Wireless\|iwlwifi" && echo "iwlwifi" >> "$STATE_FILE.firmware"
        lspci | grep -qi "Realtek.*Wireless" && echo "rtl8xxxu" >> "$STATE_FILE.firmware"
        lspci | grep -qi "Atheros.*Wireless" && echo "ath10k" >> "$STATE_FILE.firmware"
    fi

    # If nothing detected, fall back to bulk
    if [ "$FIRMWARE_DETECTED" -eq 0 ]; then
        echo "linux-firmware" >> "$STATE_FILE.firmware"
    fi

    # Always include base firmware
    grep -qx "linux-firmware" "$STATE_FILE.firmware" 2>/dev/null || echo "linux-firmware" >> "$STATE_FILE.firmware"

    # Remove duplicates
    if [ -f "$STATE_FILE.firmware" ]; then
        sort -u "$STATE_FILE.firmware" -o "$STATE_FILE.firmware"
        log "Firmware packages detected:"
        cat "$STATE_FILE.firmware" | sed 's/^/  /'
    fi
}

# Interactive drive selection
select_drives_to_format() {
    local candidates
    local -a ALL_DRIVES=()
    candidates=$(bl_storage candidates) || bl_storage_die 'could not enumerate eligible disks'

    # Gather all eligible drives
    while IFS= read -r DEV_NAME; do
        [ -z "$DEV_NAME" ] && continue
        local DEV="/dev/$DEV_NAME"
        # Check if drive has data
        local HAS_DATA=0
        if blkid -s TYPE "$DEV" &>/dev/null || lsblk -n -o FSTYPE "$DEV" 2>/dev/null | grep -q .; then
            HAS_DATA=1
        elif lsblk -n -o LABEL "$DEV" 2>/dev/null | grep -q .; then
            HAS_DATA=1
        elif lsblk -n -o PARTLABEL "$DEV" 2>/dev/null | grep -q .; then
            HAS_DATA=1
        fi

        local SIZE_HR=$(lsblk -bdno SIZE "$DEV" 2>/dev/null | numfmt --to=iec 2>/dev/null || echo "${SIZE}B")
        local STATUS="no recognized signatures (not proof of empty)"
        [ "$HAS_DATA" -eq 1 ] && STATUS="has data"
        ALL_DRIVES+=("$DEV_NAME|$SIZE_HR|$STATUS")
    done <<< "$candidates"

    if [ "${#ALL_DRIVES[@]}" -eq 0 ]; then
        fail "No eligible drives found."
    fi

    # A blank, invalid, or interrupted answer must never erase any disk.
    local -a FINAL_SELECTED=() INPUT_SEL=()
    local -A CHOSEN=()
    local i=1 sel idx
    echo "=== Drive Selection ==="
    echo "No drives are selected. Enter numbers to SELECT, 'all' to select all, or 'none' to cancel."
    for entry in "${ALL_DRIVES[@]}"; do
        IFS='|' read -r DEV_NAME SIZE_HR STATUS <<< "$entry"
        echo "  $i) /dev/$DEV_NAME ($SIZE_HR) - $STATUS"
        i=$((i + 1))
    done
    read -r -t 300 -a INPUT_SEL < /dev/tty || { echo "Drive selection canceled."; exit 2; }
    if [ "${#INPUT_SEL[@]}" -eq 0 ] || { [ "${#INPUT_SEL[@]}" -eq 1 ] && [ "${INPUT_SEL[0]}" = none ]; }; then
        echo "No drives selected for formatting."
        exit 2
    fi
    if [ "${#INPUT_SEL[@]}" -eq 1 ] && [ "${INPUT_SEL[0]}" = all ]; then
        FINAL_SELECTED=("${ALL_DRIVES[@]}")
    else
        for sel in "${INPUT_SEL[@]}"; do
            [[ "$sel" =~ ^[1-9][0-9]{0,5}$ ]] || { echo "Invalid selection: $sel" >&2; exit 2; }
            idx=$((10#$sel - 1))
            [ "$idx" -lt "${#ALL_DRIVES[@]}" ] || { echo "Selection out of range: $sel" >&2; exit 2; }
            [ -z "${CHOSEN[$idx]:-}" ] || { echo "Duplicate selection: $sel" >&2; exit 2; }
            CHOSEN[$idx]=1
            FINAL_SELECTED+=("${ALL_DRIVES[$idx]}")
        done
    fi

    # Save selection
    printf '%s\n' "${FINAL_SELECTED[@]}" > "$BLACKLOGIC_RUN_DIR/selected"
}

echo "=== Stage 2: Drive Formatting ==="
if vgs "$VG_NAME" &>/dev/null; then
    bl_require_vg "$VG_NAME"
    vgchange -ay "$VG_NAME" || fail "Could not activate $VG_NAME"
fi
if vgs black_surgery &>/dev/null; then
    bl_require_vg black_surgery
fi

detect_firmware
eligible=$(bl_storage candidates) || bl_storage_die 'could not enumerate eligible disks'
if [ -z "$eligible" ] && [ -b "/dev/$VG_NAME/blacklogic" ]; then
    bl_require filesystem "/dev/$VG_NAME/blacklogic"
    echo "No unclaimed eligible disks; retaining the existing BlackLogic root."
    exit 0
fi

# Select drives to format
select_drives_to_format

# Classify the whole current selection before planning any destructive operation.
declare -a DRIVES=()
HAS_BOOT_LAYOUT=0
while IFS= read -r line; do
    [ -z "$line" ] && continue
    IFS='|' read -r DEV_NAME SIZE_HR STATUS <<< "$line"
    DEV="/dev/$DEV_NAME"
    bl_require idle "$DEV"
    TRAN=$(lsblk -dno TRAN "$DEV" 2>/dev/null || echo "unknown")
    ROTA=$(lsblk -dno ROTA "$DEV" 2>/dev/null || echo "1")
    if [[ "$DEV_NAME" == nvme* ]]; then
        CLASS=100
    elif [ "$TRAN" = "usb" ] || [ "$ROTA" = "0" ]; then
        CLASS=50
    else
        CLASS=10
    fi
    [ "$CLASS" -eq 10 ] || HAS_BOOT_LAYOUT=1
    DRIVES+=("$DEV|$CLASS")
done < "$BLACKLOGIC_RUN_DIR/selected"
[ "${#DRIVES[@]}" -gt 0 ] || fail "No drives selected."

# HDD-only installs need the same boot/EFI/recovery layout as a non-NVMe SSD.
if [ "$HAS_BOOT_LAYOUT" -eq 0 ]; then
    IFS='|' read -r FIRST_DISK _ <<< "${DRIVES[0]}"
    DRIVES[0]="$FIRST_DISK|50"
fi

# Validate every selected disk, including space for the GPT backup, before wipefs.
for D in "${DRIVES[@]}"; do
    IFS='|' read -r DEV CLASS <<< "$D"
    bl_require idle "$DEV"
    SIZE=$(blockdev --getsize64 "$DEV") || fail "Cannot determine size of $DEV."
    [[ "$SIZE" =~ ^[0-9]+$ && "${#SIZE}" -le 18 ]] || fail "Invalid disk size for $DEV."
    case "$CLASS" in
        10) POOL_START_MIB=1 ;;
        50) POOL_START_MIB=$SURGERY_END_MIB ;;
        100) POOL_START_MIB=$NVME_SWAP_END_MIB ;;
        *) fail "Unknown disk layout for $DEV." ;;
    esac
    MIN_BYTES=$(((POOL_START_MIB + STARTING_POOL_GIB * 1024 + 1) * MIB_BYTES))
    [ "$SIZE" -ge "$MIN_BYTES" ] || fail "$DEV is too small for its layout: need at least $MIN_BYTES bytes including GPT reserve. No disks were modified."
    disk_healthy "$DEV" || warn "$DEV failed health check."
done

printf 'The following disks will be erased:\n'
for D in "${DRIVES[@]}"; do printf '  %s\n' "${D%%|*}"; done
printf 'Type ERASE to confirm, or anything else to cancel: '
read -r -t 300 CONFIRM < /dev/tty || { echo "Formatting canceled."; exit 2; }
[ "$CONFIRM" = ERASE ] || { echo "Formatting canceled."; exit 2; }

SUCCESS=0
for D in "${DRIVES[@]}"; do
    IFS='|' read -r DEV CLASS <<< "$D"
    echo "Formatting unclaimed drive $DEV (class $CLASS)..."

    # Refuse live ancestry and in-use devices rather than killing holders or removing VGs.
    bl_require idle "$DEV"
    FORMAT_STARTED=1
    clear_foreign_signatures "$DEV"
    sleep 1
    partprobe "$DEV" 2>/dev/null || true
    blockdev --rereadpt "$DEV" 2>/dev/null || true

    if ! parted -s "$DEV" unit MiB mklabel gpt 2>/dev/null; then
        echo "parted mklabel failed on $DEV; retrying after signature clear."
        bl_require idle "$DEV"
        clear_foreign_signatures "$DEV"
        sleep 2
        parted -s "$DEV" unit MiB mklabel gpt 2>/dev/null || fail "parted mklabel failed on $DEV."
    fi
    sleep 1

    PS=""
    [[ "$DEV" =~ [0-9]$ ]] && PS="p"

    if [ "$CLASS" -eq 10 ]; then
        parted -s "$DEV" unit MiB mkpart black_pool 1MiB "$((1 + STARTING_POOL_GIB * 1024))MiB" >/dev/null 2>&1 || { fail "Failed creating pool partition on $DEV."; }
        LVM_PART="${DEV}${PS}1"
    else
        parted -s "$DEV" unit MiB mkpart black_boot 1MiB 1025MiB >/dev/null 2>&1 || { fail "Failed creating boot partition on $DEV."; }
        parted -s "$DEV" unit MiB mkpart black_EFI 1025MiB 1537MiB >/dev/null 2>&1 || { fail "Failed creating EFI partition on $DEV."; }
        parted -s "$DEV" set 2 esp on || fail "Cannot mark EFI partition on $DEV."
        parted -s "$DEV" unit MiB mkpart black_surgery 1537MiB "${SURGERY_END_MIB}MiB" >/dev/null 2>&1 || { fail "Failed creating surgery partition on $DEV."; }
        HAS_SWAP=$(lsblk -n -o LABEL "$DEV" 2>/dev/null | grep -c "BLACK-SWAP" || true)
        if [ "$CLASS" -eq 100 ] && [ "$HAS_SWAP" -eq 0 ]; then
            parted -s "$DEV" unit MiB mkpart black_swap "${SURGERY_END_MIB}MiB" "${NVME_SWAP_END_MIB}MiB" >/dev/null 2>&1 || { fail "Failed creating swap partition on $DEV."; }
            wait_for_partition "${DEV}${PS}4" "$MAX_PART_WAIT" || fail "Swap partition missing on $DEV."
            bl_require partition "${DEV}${PS}4"
            mkswap -L "black_swap" "${DEV}${PS}4" || fail "Cannot format swap on $DEV."
            parted -s "$DEV" unit MiB mkpart black_pool "${NVME_SWAP_END_MIB}MiB" "$((NVME_SWAP_END_MIB + STARTING_POOL_GIB * 1024))MiB" >/dev/null 2>&1 || { fail "Failed creating pool partition on $DEV."; }
            LVM_PART="${DEV}${PS}5"
        else
            parted -s "$DEV" unit MiB mkpart black_pool "${SURGERY_END_MIB}MiB" "$((SURGERY_END_MIB + STARTING_POOL_GIB * 1024))MiB" >/dev/null 2>&1 || { fail "Failed creating pool partition on $DEV."; }
            LVM_PART="${DEV}${PS}4"
        fi
        for n in 1 2 3; do
            wait_for_partition "${DEV}${PS}${n}" "$MAX_PART_WAIT" || fail "Missing partition on $DEV"
        done
        bl_require partition "${DEV}${PS}1" "${DEV}${PS}2" "${DEV}${PS}3"
        if ! mkfs.btrfs -L black_boot -f "${DEV}${PS}1" >/dev/null 2>&1; then
            fail "Failed to format boot partition on $DEV."
        fi
        if ! mkfs.fat -F32 -n "BLACK-EFI" "${DEV}${PS}2" >/dev/null 2>&1; then
            fail "Failed to format EFI partition on $DEV."
        fi
        if ! pvcreate -ff -y "${DEV}${PS}3" 2>/dev/null; then
            fail "Failed to create recovery PV on $DEV."
        fi
        if vgs black_surgery &>/dev/null; then
            bl_require_vg black_surgery
            vgextend black_surgery "${DEV}${PS}3" || fail "Cannot extend recovery VG on $DEV."
        else
            vgcreate black_surgery "${DEV}${PS}3" || fail "Cannot create recovery VG on $DEV."
        fi
    fi

    if ! wait_for_partition "$LVM_PART" "$MAX_PART_WAIT"; then
        fail "Partition node missing: $LVM_PART."
    fi

    bl_require partition "$LVM_PART"
    SERIAL=$(lsblk -no SERIAL "$DEV" 2>/dev/null | head -n1 | tr -d ' ' || true)
    [ -z "$SERIAL" ] && SERIAL="$DEV_NAME"
    PV_UUID=$(make_uuid "${SERIAL}-${LVM_PART}")

    pv_ok=0
    if pvcreate -ff -y --uuid "$PV_UUID" "$LVM_PART" 2>/dev/null; then
        pv_ok=1
    else
        echo "pvcreate with UUID failed on $LVM_PART; retrying with random UUID."
        pvcreate -ff -y "$LVM_PART" 2>/dev/null && pv_ok=1
    fi
    [ "$pv_ok" -eq 0 ] && { fail "pvcreate failed on $LVM_PART."; }

    # Label PV as black_driveN (lowest unassigned number starting at 0)
    DRIVE_NUM=0
    while pvs --noheadings -o pv_tags 2>/dev/null | tr ',' '
' | grep -qx "black_drive${DRIVE_NUM}"; do
        DRIVE_NUM=$((DRIVE_NUM + 1))
    done
    pvchange --addtag "black_drive${DRIVE_NUM}" "$LVM_PART" || fail "Cannot tag $LVM_PART."

    pvresize "$LVM_PART" || fail "Cannot resize $LVM_PART."

    if vgs "$VG_NAME" &>/dev/null; then
        bl_require_vg "$VG_NAME"
        vgextend "$VG_NAME" "$LVM_PART" 2>/dev/null || { fail "vgextend failed for $LVM_PART."; }
    else
        vgcreate "$VG_NAME" "$LVM_PART" 2>/dev/null || { fail "vgcreate failed for $LVM_PART."; }
    fi
    sleep 1

    bl_require_vg "$VG_NAME"
    # Create the thin pool sized to fill the VG (leave room for metadata).
    # Only create once; on later drives grow it to consume newly added space.
    if ! lvs "$VG_NAME/$POOL_NAME" &>/dev/null; then
        lvcreate --type thin-pool -l 95%VG -c "$CHUNK_SIZE" -n "$POOL_NAME" "$VG_NAME" 2>/dev/null || { fail "lvcreate thin-pool failed on $DEV."; }
    else
        # Grow existing pool to absorb space from newly added PVs.
        lvextend -l +100%FREE "$VG_NAME/$POOL_NAME" || fail "Could not grow thin pool after adding $DEV."
    fi

    # Create the root LV only if missing or lacking a btrfs signature.
    # NEVER reformat an existing valid root LV (that would destroy an install).
    ROOT_OK=0
    if lvs "$VG_NAME/blacklogic" &>/dev/null && blkid -s TYPE -o value "/dev/$VG_NAME/blacklogic" 2>/dev/null | grep -q btrfs; then
        ROOT_OK=1
    fi
    if [ "$ROOT_OK" -eq 0 ]; then
        lvchange -ay "$VG_NAME/blacklogic" 2>/dev/null || true
        if lvs "$VG_NAME/blacklogic" &>/dev/null; then fail "Existing root is not verified as Btrfs; refusing to replace it."; fi
        # Size the root LV to fit inside the thin pool (90% of pool data size).
        POOL_GIB=$(lvs --noheadings -o lv_size --units g "$VG_NAME/$POOL_NAME" 2>/dev/null | tr -dc '0-9' || echo 0)
        ROOT_SIZE="$NEW_SIZE"
        if [ "${POOL_GIB:-0}" -gt 0 ]; then
            ROOT_MAX=$((POOL_GIB * 90 / 100))
            [ "$ROOT_MAX" -lt 64 ] && ROOT_MAX=64
            NEW_GIB=$(echo "$NEW_SIZE" | tr -dc '0-9')
            if [ "${NEW_GIB:-0}" -gt "$ROOT_MAX" ]; then ROOT_SIZE="${ROOT_MAX}G"; fi
        fi
        if ! lvcreate -V "$ROOT_SIZE" --thinpool "$POOL_NAME" -n "blacklogic" "$VG_NAME" 2>/dev/null; then
            fail "lvcreate root LV failed on $DEV."
        fi
        lvchange -ay "$VG_NAME/blacklogic" 2>/dev/null || true
        bl_require device "/dev/$VG_NAME/blacklogic"
        if ! mkfs.btrfs -f "/dev/$VG_NAME/blacklogic" >/dev/null 2>&1; then
            fail "mkfs.btrfs failed on $DEV."
        fi
        temp_mount="$BLACKLOGIC_RUN_DIR/root"
        mkdir -p "$temp_mount"
        bl_require tree "$temp_mount"
        mount "/dev/$VG_NAME/blacklogic" "$temp_mount" || fail "Cannot mount the new root filesystem."
        if ! btrfs subvolume create "$temp_mount/@"; then
            umount "$temp_mount" || true
            fail "Cannot create the root subvolume."
        fi
        umount "$temp_mount" || fail "Cannot unmount the temporary root filesystem."
    fi
    # Create blacksurgery LV in black_surgery VG
    if vgs black_surgery &>/dev/null && ! lvs black_surgery/blacksurgery &>/dev/null; then
        bl_require_vg black_surgery
        lvcreate -L 4G -n blacksurgery black_surgery || fail "Cannot create the recovery volume."
        bl_require device /dev/black_surgery/blacksurgery
        mkfs.btrfs -f /dev/black_surgery/blacksurgery || fail "Cannot format the recovery volume."
    fi
    # Save boot and EFI partition paths for install stage (first drive with these partitions)
    if [ "$CLASS" -ne 10 ] && [ "$EFI_PART_SAVED" -eq 0 ]; then
        EFI_PART="${DEV}${PS}2"
        BOOT_PART="${DEV}${PS}1"
        echo "EFI_PART=$EFI_PART" >> "$STATE_FILE"
        echo "BOOT_PART=$BOOT_PART" >> "$STATE_FILE"
        EFI_PART_SAVED=1
    fi
    record_drive_done "$DEV"
    echo "  $DEV -> blacklogic (pool partition: ${STARTING_POOL_GIB}GiB starting allocation)"
    SUCCESS=1
done

[ "$SUCCESS" -eq 0 ] && { echo "No drives formatted."; exit 1; }

echo "Format complete. No unselected devices were enrolled by reconciliation."
exit 0
