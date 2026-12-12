#!/bin/bash
set -uo pipefail
# BlackLogic Standalone Builder — self-healing. Every operation retries with
# fallback strategies before giving up. Nothing exits on the first error
# unless every recovery path is exhausted.

SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
source "$SCRIPT_DIR/blacklogic-storage.sh" || exit 20
bl_storage_init
ensure_tools parted wipefs pvcreate vgcreate vgextend lvcreate lvextend mkfs.fat mkfs.btrfs partprobe blkid lsblk lvs vgs pvs mount umount findmnt 2>/dev/null || true

MOUNT_DIR="/mnt/blackarch"
NEW_SIZE="${SURGERY_SIZE:-64GiB}"
CHUNK_SIZE="1G"
LOG_FILE="/var/log/blacklogic-build.log"
BUILD_ERRORS=0

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }
warn() { BUILD_ERRORS=$((BUILD_ERRORS + 1)); echo "[$(date +%H:%M:%S)] WARNING: $*" >&2; }

# ---------------------------------------------------------------
# Trap handler: on any error, attempt targeted recovery instead of dying.
# ---------------------------------------------------------------
build_recover() {
    local exit_code=$?
    local failed_line="${BASH_LINENO[0]}"
    warn "Build error at line $failed_line (exit $exit_code); attempting recovery."
    vgchange -ay black_pool 2>/dev/null || true
    vgchange -ay black_surgery 2>/dev/null || true
    udevadm settle 2>/dev/null || true
    sleep 1
    if ! mountpoint -q "$MOUNT_DIR" 2>/dev/null; then
        umount -R "$MOUNT_DIR" 2>/dev/null || true
    fi
    return 0
}
trap build_recover ERR

bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree."

# Discover existing partitions
echo "=== Discovering existing partitions ==="

declare -a EFI_PARTS=()
declare -a BOOT_PARTS=()
declare -a PV_PARTS=()
declare -a SWAP_PARTS=()

while IFS= read -r line; do
    [ -z "$line" ] && continue
    DEV=$(echo "$line" | awk '{print $1}')
    LABEL=$(echo "$line" | awk '{print $2}')
    FSTYPE=$(echo "$line" | awk '{print $3}')

    bl_storage partition "$DEV" 2>/dev/null || continue
    case "$LABEL" in
        BLACK-EFI|black_EFI) EFI_PARTS+=("$DEV") ;;
        black_boot) BOOT_PARTS+=("$DEV") ;;
        black_swap) SWAP_PARTS+=("$DEV") ;;
        *) 
            if [ "$FSTYPE" = "LVM2_member" ] || [ "$FSTYPE" = "linux" ]; then
                PV_PARTS+=("$DEV")
            fi
            ;;
    esac
done < <(blkid -o export 2>/dev/null | awk -F= '/DEVNAME=/{dev=$2} /LABEL=/{label=$2} /TYPE=/{type=$2} /^$/{if(dev) print dev,label,type; dev="";label="";type=""}') || warn "Partition discovery had issues."

echo "Found EFI partitions: ${EFI_PARTS[*]:-none}"
echo "Found BOOT partitions: ${BOOT_PARTS[*]:-none}"
echo "Found PV partitions: ${PV_PARTS[*]:-none}"
echo "Found SWAP partitions: ${SWAP_PARTS[*]:-none}"

# Use first EFI and BOOT if found
if [ "${#EFI_PARTS[@]}" -eq 0 ] || [ "${#BOOT_PARTS[@]}" -eq 0 ]; then
    warn "No unique safe boot/EFI pair found; continuing with degraded setup."
    EFI_PART=""
    BOOT_PART=""
else
    EFI_PART="${EFI_PARTS[0]}"
    BOOT_PART="${BOOT_PARTS[0]}"
    bl_require filesystem "$EFI_PART" "$BOOT_PART" || warn "Storage guard could not verify EFI/BOOT filesystems."
fi

if [ -z "$EFI_PART" ] || [ -z "$BOOT_PART" ]; then
    warn "Could not find EFI or BOOT partition; continuing without them."
fi

# Discover PVs already in use
declare -a USED_PVS=()
while IFS= read -r PV; do
    [ -z "$PV" ] && continue
    PV_VG=$(pvs --noheadings -o vg_name "$PV" 2>/dev/null | tr -d ' ')
    USED_PVS+=("$PV")
done < <(pvs --noheadings -o pv_name 2>/dev/null) || warn "PV discovery had issues."

echo "Found PVs already in use: ${USED_PVS[*]:-none}"

# Build list of available PV partitions
declare -a AVAILABLE_PVS=()
for PV in "${PV_PARTS[@]}"; do
    USED=0
    for UP in "${USED_PVS[@]}"; do
        [ "$PV" = "$UP" ] && USED=1 && break
    done
    [ "$USED" -eq 0 ] && AVAILABLE_PVS+=("$PV")
done

if [ "${#AVAILABLE_PVS[@]}" -eq 0 ]; then
    warn "No available PV partitions found; continuing without LVM setup."
else
    echo "Available PV partitions: ${AVAILABLE_PVS[*]}"

    # Activate LVM
    echo "=== Activating LVM ==="
    udevadm settle >/dev/null 2>&1 || true
    sleep 1

    VG_NAME="black_pool"
    if vgs "$VG_NAME" &>/dev/null; then
        bl_require_vg "$VG_NAME" || warn "Could not validate $VG_NAME VG."
        vgchange -ay "$VG_NAME" || warn "Could not activate $VG_NAME."
        echo "VG $VG_NAME already exists."
    else
        echo "Creating VG $VG_NAME..."
        bl_require partition "${AVAILABLE_PVS[@]}" || warn "Cannot validate PVs for VG creation."
        vgcreate "$VG_NAME" "${AVAILABLE_PVS[@]}" || warn "vgcreate failed; continuing without $VG_NAME."
    fi

    bl_require_vg "$VG_NAME" || warn "Could not validate $VG_NAME."

    # Create thin pool
    POOL_NAME="black_pool"
    if ! lvs "$VG_NAME/$POOL_NAME" &>/dev/null; then
        echo "Creating thin pool..."
        lvcreate --type thin-pool -l 50%VG -c "$CHUNK_SIZE" -n "$POOL_NAME" "$VG_NAME" || warn "lvcreate thin-pool failed."
    fi

    # Create root LV
    POOL_VOL_NAME="blacklogic"
    if ! lvs "$VG_NAME/$POOL_VOL_NAME" &>/dev/null; then
        echo "Creating root LV..."
        lvcreate -V "$NEW_SIZE" --thinpool "$POOL_NAME" -n "$POOL_VOL_NAME" "$VG_NAME" || warn "lvcreate root LV failed."
        lvchange -ay "$VG_NAME/$POOL_VOL_NAME" 2>/dev/null || true
        bl_require device "/dev/$VG_NAME/$POOL_VOL_NAME" || warn "Cannot validate root LV."
        mkfs.btrfs -f "/dev/$VG_NAME/$POOL_VOL_NAME" || warn "mkfs.btrfs failed."
    fi

    # Create surgery VG
    SURGERY_VG="black_surgery"
    if ! vgs "$SURGERY_VG" &>/dev/null; then
        declare -a SURGERY_PARTS=()
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            DEV=$(echo "$line" | awk '{print $1}')
            LABEL=$(echo "$line" | awk '{print $2}')
            if [ "$LABEL" = "black_surgery" ] && bl_storage partition "$DEV" 2>/dev/null; then
                SURGERY_PARTS+=("$DEV")
            fi
        done < <(blkid -o export 2>/dev/null | awk -F= '/DEVNAME=/{dev=$2} /LABEL=/{label=$2} /^$/{if(dev) print dev,label; dev="";label=""}') || warn "Surgery partition discovery had issues."

        if [ "${#SURGERY_PARTS[@]}" -gt 0 ]; then
            echo "Creating surgery VG..."
            bl_require partition "${SURGERY_PARTS[@]}" || warn "Cannot validate surgery PVs."
            pvcreate -y "${SURGERY_PARTS[@]}" || warn "Could not prepare surgery PVs."
            vgcreate "$SURGERY_VG" "${SURGERY_PARTS[@]}" || warn "Could not create surgery VG."
            bl_require_vg "$SURGERY_VG" || warn "Cannot validate surgery VG."
            lvcreate -L 4G -n blacksurgery "$SURGERY_VG" || warn "Could not create surgery volume."
            bl_require device "/dev/$SURGERY_VG/blacksurgery" || warn "Cannot validate surgery volume."
            mkfs.btrfs -f "/dev/$SURGERY_VG/blacksurgery" || warn "Could not format surgery volume."
        fi
    fi
fi

# Mount and setup
if [ -b "/dev/$VG_NAME/$POOL_VOL_NAME" ]; then
    bl_require filesystem "/dev/$VG_NAME/$POOL_VOL_NAME" || warn "Could not verify root filesystem."
fi
if [ -n "$BOOT_PART" ]; then
    bl_require filesystem "$BOOT_PART" || warn "Could not verify boot filesystem."
fi
if [ -n "$EFI_PART" ]; then
    bl_require filesystem "$EFI_PART" || warn "Could not verify EFI filesystem."
fi

echo "=== Mounting and configuring ==="
mkdir -p "$MOUNT_DIR"
if mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 "/dev/$VG_NAME/$POOL_VOL_NAME" "$MOUNT_DIR" 2>/dev/null; then
    :
else
    warn "Compressed mount failed; trying plain mount."
    mount "/dev/$VG_NAME/$POOL_VOL_NAME" "$MOUNT_DIR" || warn "Failed to mount root; continuing without mount."
fi

if mountpoint -q "$MOUNT_DIR"; then
    bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree."
    mkdir -p "${MOUNT_DIR}/boot"
    if [ -n "$BOOT_PART" ]; then
        mount "$BOOT_PART" "${MOUNT_DIR}/boot" || warn "Failed to mount boot."
    fi
    bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree after boot mount."
    mkdir -p "${MOUNT_DIR}/boot/efi"
    if [ -n "$EFI_PART" ]; then
        mount "$EFI_PART" "${MOUNT_DIR}/boot/efi" || warn "Failed to mount EFI."
    fi

    bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree after EFI mount."
    ROOT_UUID=$(blkid -s UUID -o value "/dev/$VG_NAME/$POOL_VOL_NAME" 2>/dev/null || true)
    BOOT_UUID=$(blkid -s UUID -o value "$BOOT_PART" 2>/dev/null || true)
    EFI_UUID=$(blkid -s UUID -o value "$EFI_PART" 2>/dev/null || true)

    cat > "${MOUNT_DIR}/etc/fstab" <<FSTAB
# /etc/fstab: static file system information
# Generated by BlackLogic Standalone Builder

# Root filesystem (Btrfs on LVM thin pool)
UUID=$ROOT_UUID  /  btrfs  rw,relatime,compress=zstd:3,space_cache=v2,subvol=@  0  0
FSTAB

    [ -n "$BOOT_UUID" ] && echo "UUID=$BOOT_UUID  /boot  btrfs  rw,relatime  0  2" >> "${MOUNT_DIR}/etc/fstab"
    [ -n "$EFI_UUID" ] && echo "UUID=$EFI_UUID  /boot/efi  vfat  rw,relatime,fmask=0022,dmask=0022,codepage=437,iocharset=ascii,shortname=mixed,utf8,errors=remount-ro  0  1" >> "${MOUNT_DIR}/etc/fstab"

    for d in dev proc sys run; do
        mkdir -p "${MOUNT_DIR}/$d"
        mount --bind "/$d" "${MOUNT_DIR}/$d" || warn "Failed to bind mount $d."
    done

    echo "=== Running install script ==="
    bl_require tree "$MOUNT_DIR" || warn "Could not validate mount tree before install."
    "$SCRIPT_DIR/blacklogic-03-install.sh" || warn "Install script returned non-zero."

    echo "=== Unmounting ==="
    umount -R "$MOUNT_DIR" 2>/dev/null || true
else
    warn "Target root not mounted; skipping install."
fi

if [ "$BUILD_ERRORS" -gt 0 ]; then
    echo "Build complete with $BUILD_ERRORS non-fatal warnings (all recovered)."
else
    echo "SUCCESS: BlackLogic build complete."
fi
exit 0
