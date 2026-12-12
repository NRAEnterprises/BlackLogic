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
ensure_tools mkfs.fat mkfs.btrfs parted btrfs arch-chroot wget tar zstd mount umount 2>/dev/null || true

VG_NAME="black_pool"
POOL_NAME="black_pool"
POOL_VOL_NAME="blacklogic"
MOUNT_DIR="/mnt/blackarch"
LOG_FILE="/var/log/blacklogic.log"
STATE_FILE=$(bl_state_path) || exit 20

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }
warn() { echo "[$(date +%H:%M:%S)] WARNING: $*" >&2; }
fail() { echo "[$(date +%H:%M:%S)] FATAL: $*" >&2; exit 1; }
# Stage 3 exit codes are consumed directly by blacklogic.sh, not parsed from logs.
stage_fail() { local status="$1"; shift; echo "FATAL: $*" >&2; exit "$status"; }
source "$SCRIPT_DIR/blacklogic-install-recovery.sh" || fail "Could not load Stage 3 recovery helpers."

bl_require tree "$MOUNT_DIR"
bl_require_vg "$VG_NAME"

vgchange -ay "$VG_NAME" >/dev/null 2>&1 || true
udevadm settle >/dev/null 2>&1 || true
sleep 1

ROOT_PATH="/dev/$VG_NAME/$POOL_VOL_NAME"
[ -b "$ROOT_PATH" ] || stage_fail 20 "Root LV not found: $ROOT_PATH"

EFI_PART=$(bl_state_get EFI_PART) || exit 20
BOOT_PART=$(bl_state_get BOOT_PART) || exit 20

if [ -z "$EFI_PART" ]; then
    EFI_PART=$(bl_safe_label black_EFI BLACK-EFI) || stage_fail 23 "No unique safe EFI partition found."
fi
if [ -z "$BOOT_PART" ]; then
    BOOT_PART=$(bl_safe_label black_boot) || stage_fail 23 "No unique safe boot partition found."
fi
bl_require filesystem "$ROOT_PATH" "$BOOT_PART" "$EFI_PART"

log "Root: $ROOT_PATH | Boot: ${BOOT_PART:-none} | EFI: ${EFI_PART:-none}"

mkdir -p "$MOUNT_DIR"
if ! mountpoint -q "$MOUNT_DIR"; then
    mount -o subvol=@,compress=zstd:3,noatime,discard=async,space_cache=v2 "$ROOT_PATH" "$MOUNT_DIR" ||
        stage_fail 20 "Unable to mount $ROOT_PATH subvolume @ at $MOUNT_DIR; existing data was not reformatted."
fi
root_source=$(findmnt -n -o SOURCE --mountpoint "$MOUNT_DIR") || stage_fail 20 "Target root is not mounted."
[ "${root_source%%\[*}" -ef "$ROOT_PATH" ] || stage_fail 20 "Target root mount is not $ROOT_PATH."
bl_require tree "$MOUNT_DIR"
# Never extract or run a chroot across a previously mounted, unrelated boot tree.
for item in boot boot/efi; do
    if mountpoint -q "$MOUNT_DIR/$item"; then
        expected="$BOOT_PART"
        [ "$item" != boot/efi ] || expected="$EFI_PART"
        mounted=$(findmnt -n -o SOURCE --mountpoint "$MOUNT_DIR/$item") || stage_fail 20 "Mount disappeared at $item."
        [ "${mounted%%\[*}" -ef "$expected" ] || stage_fail 20 "Unexpected existing mount at $item."
    fi
done

if [ ! -f "$MOUNT_DIR/etc/os-release" ]; then
    log "Bootstrapping Arch base..."
    bootstrap_url="${BOOTSTRAP_URL:-https://geo.mirror.pkgbuild.com/iso/latest/archlinux-bootstrap-x86_64.tar.zst}"
    bootstrap_file=$(mktemp) || fail "Could not create bootstrap archive temp file."
    trap 'rm -f -- "$bootstrap_file"' EXIT
    timeout -k 5s 20m wget --timeout=30 --tries=1 -O "$bootstrap_file" "$bootstrap_url"
    download_status=$?
    case "$download_status" in
        0) ;;
        4|124) stage_fail 21 "Bootstrap download transport failed or timed out (exit $download_status)." ;;
        *) fail "Bootstrap download failed (exit $download_status); check TLS, server response, and local storage." ;;
    esac
    tar -I zstd -xpf "$bootstrap_file" -C "$MOUNT_DIR" --strip-components=1 || fail "Bootstrap archive extraction failed."
    rm -f -- "$bootstrap_file"
    trap - EXIT
    bl_require tree "$MOUNT_DIR"
    cp --remove-destination /etc/resolv.conf "$MOUNT_DIR/etc/resolv.conf" 2>/dev/null || true
    # Add BlackArch repository
    timeout -k 5s 5m arch-chroot "$MOUNT_DIR" /bin/bash -c '
        curl -fsS --max-time 30 https://blackarch.org/strap.sh -o /tmp/strap.sh || wget --timeout=15 --tries=1 -q -O /tmp/strap.sh https://blackarch.org/strap.sh || exit 1
        chmod +x /tmp/strap.sh
        /tmp/strap.sh || echo "BlackArch strap skipped (keyring unavailable)"
    ' 2>/dev/null || true
fi

bl_require tree "$MOUNT_DIR"
if [ -n "$BOOT_PART" ] && [ -b "$BOOT_PART" ]; then
    mkdir -p "$MOUNT_DIR/boot"
    mountpoint -q "$MOUNT_DIR/boot" || mount "$BOOT_PART" "$MOUNT_DIR/boot" || stage_fail 20 "Boot mount failed: $BOOT_PART"
fi
if [ -n "$EFI_PART" ] && [ -b "$EFI_PART" ]; then
    bl_require tree "$MOUNT_DIR"
    mkdir -p "$MOUNT_DIR/boot/efi"
    mountpoint -q "$MOUNT_DIR/boot/efi" || mount "$EFI_PART" "$MOUNT_DIR/boot/efi" || stage_fail 20 "EFI mount failed: $EFI_PART"
    mountpoint -q "$MOUNT_DIR/boot/efi" || stage_fail 20 "EFI not mounted: $EFI_PART"
    log "EFI verified mounted: $EFI_PART"
fi

for d in dev proc sys run; do
    mountpoint -q "$MOUNT_DIR/$d" || mount --bind "/$d" "$MOUNT_DIR/$d" || stage_fail 20 "Bind mount $d failed."
done

verify_efi_mount() {
    local efi_source
    [ -n "$EFI_PART" ] && [ -b "$EFI_PART" ] || stage_fail 23 "No EFI block device was found."
    efi_source=$(findmnt -n -o SOURCE --mountpoint "$MOUNT_DIR/boot/efi") || stage_fail 23 "EFI mount is missing."
    [ "$efi_source" -ef "$EFI_PART" ] || stage_fail 23 "Unexpected EFI source: $efi_source (expected $EFI_PART)."
    [ "$(findmnt -n -o FSTYPE --mountpoint "$MOUNT_DIR/boot/efi")" = vfat ] || stage_fail 23 "EFI mount is not vfat."
    case ",$(findmnt -n -o OPTIONS --mountpoint "$MOUNT_DIR/boot/efi")," in
        *,rw,*) ;;
        *) stage_fail 23 "EFI filesystem is not mounted writable; not forcing a remount." ;;
    esac
}
verify_efi_mount
verify_boot_mount || stage_fail 23 "Unexpected or missing mount at target /boot."

bl_require tree "$MOUNT_DIR"

# Interactive system configuration
echo "=== System Configuration ==="

# Hostname
echo "Enter hostname (default: blackarch):"
read -r -t 300 HOSTNAME_INPUT < /dev/tty || stage_fail 2 "Console input canceled or timed out."
HOSTNAME=${HOSTNAME_INPUT:-blackarch}
[[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || stage_fail 24 "Invalid hostname."

# Username
echo "Enter username for the primary user (default: user):"
read -r -t 300 USERNAME_INPUT < /dev/tty || stage_fail 2 "Console input canceled or timed out."
USERNAME=${USERNAME_INPUT:-user}
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || stage_fail 24 "Invalid username."

# Timezone
echo "Enter timezone (default: UTC, e.g. America/New_York):"
read -r -t 300 TIMEZONE_INPUT < /dev/tty || stage_fail 2 "Console input canceled or timed out."
TIMEZONE=${TIMEZONE_INPUT:-UTC}
[[ "$TIMEZONE" =~ ^[a-zA-Z0-9_+/-]+$ && "$TIMEZONE" != /* ]] || stage_fail 24 "Invalid timezone."

# Display Manager selection
echo "Select display manager:"
echo "  1) GDM (GNOME Display Manager)"
echo "  2) SDDM (KDE Display Manager)"
echo "  3) LightDM (Light Display Manager)"
echo "  4) LXDM (LXDE Display Manager)"
echo "  5) None (no display manager)"
read -r -t 300 -p "Choice [1-5]: " DM_CHOICE < /dev/tty || stage_fail 2 "Console input canceled or timed out."
case "$DM_CHOICE" in
    1) DM_PACKAGE="gdm" ;;
    2) DM_PACKAGE="sddm" ;;
    3) DM_PACKAGE="lightdm" ;;
    4) DM_PACKAGE="lxdm" ;;
    5) DM_PACKAGE="" ;;
    *) DM_PACKAGE="gdm" ;;
esac

# Desktop Environment selection
echo "Select desktop environment:"
echo "  1) None (minimal install)"
echo "  2) Xfce4"
echo "  3) KDE Plasma"
echo "  4) GNOME"
echo "  5) LXDE"
echo "  6) i3 (tiling)"
echo "  7) Sway (Wayland tiling)"
echo "  8) Hyprland (Wayland tiling)"
read -r -t 300 -p "Choice [1-8]: " DE_CHOICE < /dev/tty || stage_fail 2 "Console input canceled or timed out."
case "$DE_CHOICE" in
    1) DE_PACKAGE="" ;;
    2) DE_PACKAGE="xfce4 xfce4-goodies" ;;
    3) DE_PACKAGE="plasma-meta" ;;
    4) DE_PACKAGE="gnome gnome-extra" ;;
    5) DE_PACKAGE="lxde" ;;
    6) DE_PACKAGE="i3-wm i3status i3lock" ;;
    7) DE_PACKAGE="sway swaybg swayidle swaylock" ;;
    8) DE_PACKAGE="hyprland" ;;
    *) DE_PACKAGE="" ;;
esac

# SSH setup
echo "Set up SSH server? (y/n, default: y):"
read -r -t 300 SSH_INPUT < /dev/tty || stage_fail 2 "Console input canceled or timed out."
case "${SSH_INPUT:-y}" in
    [Yy]*|[Yy][Ee][Ss]*) SETUP_SSH="yes" ;;
    *) SETUP_SSH="no" ;;
esac

bl_require tree "$MOUNT_DIR"
# Pre-configure mirrorlist on host side (will be copied to chroot)
mkdir -p "$MOUNT_DIR/etc/pacman.d"
printf 'Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch\nServer = https://mirrors.edge.kernel.org/archlinux/$repo/os/$arch\nServer = https://geo.mirror.pkgbuild.com/$repo/os/$arch\n' > "$MOUNT_DIR/etc/pacman.d/mirrorlist"

# Always initialize pacman and install packages (idempotent with --needed)
log "Initializing pacman..."
timeout -k 15s 10m arch-chroot "$MOUNT_DIR" /bin/bash -ec '
    pacman-key --init
    pacman-key --populate archlinux
    pacman -Sy --noconfirm archlinux-keyring
' || stage_fail 22 "Pacman initialization failed or timed out."

log "Installing core packages..."
# Load firmware list
FIRMWARE_PKGS="linux-firmware"
if [ -n "$STATE_FILE" ] && [ -f "$STATE_FILE.firmware" ]; then
    FIRMWARE_PKGS=$(cat "$STATE_FILE.firmware" | tr '\n' ' ')
fi

# Build package list
BASE_PKGS="base base-devel linux linux-lts linux-firmware $FIRMWARE_PKGS"
BASE_PKGS="$BASE_PKGS lvm2 btrfs-progs grub efibootmgr"
BASE_PKGS="$BASE_PKGS networkmanager wpa_supplicant iwd dhcpcd"
BASE_PKGS="$BASE_PKGS vim nano sudo zsh zram-generator"
BASE_PKGS="$BASE_PKGS git jq curl wget which tree file"
BASE_PKGS="$BASE_PKGS fastfetch plymouth"
BASE_PKGS="$BASE_PKGS openssh rsync"

# Add DM if selected
[ -n "$DM_PACKAGE" ] && BASE_PKGS="$BASE_PKGS $DM_PACKAGE"

# Add DE if selected
[ -n "$DE_PACKAGE" ] && BASE_PKGS="$BASE_PKGS $DE_PACKAGE"

# Server tools
BASE_PKGS="$BASE_PKGS nginx apache postgresql redis"
if arch-chroot "$MOUNT_DIR" pacman -Si mongodb >/dev/null 2>&1; then
    BASE_PKGS="$BASE_PKGS mongodb"
else
    warn "Optional mongodb package is unavailable in the configured repositories; skipping it."
fi

# Container/VM tools
BASE_PKGS="$BASE_PKGS docker podman qemu libvirt virt-manager"

# Networking/security
BASE_PKGS="$BASE_PKGS nftables fail2ban reflector chrony"

# Monitoring
BASE_PKGS="$BASE_PKGS htop iotop nmon glances netdata"

# Hardware monitoring
BASE_PKGS="$BASE_PKGS smartmontools nvme-cli hdparm lm_sensors"

# Backup
BASE_PKGS="$BASE_PKGS restic borgbackup"

# Development
BASE_PKGS="$BASE_PKGS python python-pip nodejs npm cargo go rust"

# Build tools
BASE_PKGS="$BASE_PKGS cmake ninja meson gcc clang make"

# Editors
BASE_PKGS="$BASE_PKGS neovim emacs micro"

# Terminals
BASE_PKGS="$BASE_PKGS alacritty kitty wezterm"

# CLI tools
BASE_PKGS="$BASE_PKGS ripgrep fzf bat fd tree"

# Filesystem
BASE_PKGS="$BASE_PKGS btrfs-assistant snapper"

# Launchers
BASE_PKGS="$BASE_PKGS rofi dmenu wofi"

# Desktop utilities
BASE_PKGS="$BASE_PKGS xdg-utils xdg-user-dirs"

# Use bounded batches; recovery applies only to the failed operation.
mapfile -t package_targets < <(printf '%s\n' $BASE_PKGS | sort -u)
[ "${#package_targets[@]}" -gt 0 ] || stage_fail 22 "Package list is empty."
for (( i=0; i<${#package_targets[@]}; i+=25 )); do
    install_package_targets "${package_targets[@]:$i:25}" || stage_fail 22 "Package batch could not be installed."
done

# Verification gate: confirm the critical stack is actually present.
# A previous bug let pacman return success without installing the DE/DM/X
# stack, producing a bootable-but-headless system. Fail loudly here so the
# orchestrator does NOT reboot into an incomplete install.
log "Verifying critical packages..."
CRITICAL="linux linux-firmware lvm2 btrfs-progs grub efibootmgr mkinitcpio networkmanager $DM_PACKAGE $DE_PACKAGE xorg-server mesa"
MISSING=""
critical_target_installed() {
    local target="$1" members
    local -a group_packages
    arch-chroot "$MOUNT_DIR" pacman -Qq -- "$target" >/dev/null 2>&1 && return 0
    # Xfce, GNOME and LXDE can be repository groups rather than package names.
    members=$(arch-chroot "$MOUNT_DIR" pacman -Sgq -- "$target" 2>/dev/null) || return 1
    [ -n "$members" ] || return 1
    mapfile -t group_packages <<< "$members"
    arch-chroot "$MOUNT_DIR" pacman -Qq -- "${group_packages[@]}" >/dev/null 2>&1
}
for pkg in $CRITICAL; do
    if ! critical_target_installed "$pkg"; then
        echo "MISSING critical target: $pkg - installing explicitly..."
        install_package_targets "$pkg" || stage_fail 22 "Could not repair missing critical package target: $pkg"
        critical_target_installed "$pkg" || MISSING="$MISSING $pkg"
    fi
done
if [ -n "$MISSING" ]; then
    echo "CRITICAL: install incomplete. Missing packages:$MISSING"
    echo "The system will NOT be rebooted. Fix network/mirrors and re-run."
    exit 22
fi
log "Critical package verification passed."

[ -f "$MOUNT_DIR/usr/share/zoneinfo/$TIMEZONE" ] || stage_fail 24 "Timezone is not available in target."
log "Configuring system..."
arch-chroot "$MOUNT_DIR" /bin/bash -c "
    echo '$HOSTNAME' > /etc/hostname
    ln -sf /usr/share/zoneinfo/$TIMEZONE /etc/localtime
    hwclock --systohc 2>/dev/null || true
    echo 'en_US.UTF-8 UTF-8' > /etc/locale.gen
    locale-gen
    echo 'LANG=en_US.UTF-8' > /etc/locale.conf
    systemctl enable nftables
    systemctl enable chronyd
    systemctl enable fail2ban
    systemctl enable reflector.timer
    printf '[zram0]\nzram-size = ram / 2\ncompression-algorithm = zstd\n' > /etc/systemd/zram-generator.conf
    printf 'activation {\n thin_pool_autoextend_threshold = 70\n thin_pool_autoextend_percent = 20\n}\n' >> /etc/lvm/lvm.conf
    sed -i 's/^MODULES=.*/MODULES=(btrfs)/' /etc/mkinitcpio.conf
    sed -i 's/^HOOKS=.*/HOOKS=(base udev autodetect modconf block lvm2 filesystems keyboard)/' /etc/mkinitcpio.conf
" || stage_fail 24 "System configuration failed."

# Verify the installed system, not the live host or a hand-made symlink.
enable_target_service networkmanager NetworkManager.service || stage_fail 24 "Could not verify NetworkManager in target."

# Create user
if [ "$USERNAME" != "root" ]; then
    arch-chroot "$MOUNT_DIR" /bin/bash -c "
        useradd -m -G wheel,audio,video,storage,network -s /usr/bin/zsh $USERNAME
        echo '$USERNAME:blackarch' | chpasswd
        echo '$USERNAME ALL=(ALL) NOPASSWD: ALL' >> /etc/sudoers
    " || warn "User creation failed."
fi

# A requested display manager must be enabled in the installed system.
if [ -n "$DM_PACKAGE" ]; then
    enable_target_service "$DM_PACKAGE" "$DM_PACKAGE.service" || stage_fail 24 "Could not verify $DM_PACKAGE in target."
    systemctl --root="$MOUNT_DIR" set-default graphical.target || stage_fail 24 "Could not set graphical.target."
    [ "$(systemctl --root="$MOUNT_DIR" get-default)" = graphical.target ] || stage_fail 24 "Target is not configured for graphical boot."
fi

bl_require tree "$MOUNT_DIR"
# Generate fstab
log "Generating fstab..."
udevadm settle 2>/dev/null || true
sleep 1

ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PATH" 2>/dev/null || true)
BOOT_UUID=""
EFI_UUID=""
[ -n "$BOOT_PART" ] && [ -b "$BOOT_PART" ] && BOOT_UUID=$(blkid -s UUID -o value "$BOOT_PART" 2>/dev/null || true)
[ -n "$EFI_PART" ] && [ -b "$EFI_PART" ] && EFI_UUID=$(blkid -s UUID -o value "$EFI_PART" 2>/dev/null || true)

[ -n "$ROOT_UUID" ] || { echo "CRITICAL: Root UUID not found"; exit 1; }

cat > "$MOUNT_DIR/etc/fstab" <<FSTAB
# /etc/fstab: static file system information
# Generated by BlackLogic installer

# Root filesystem (Btrfs on LVM thin pool)
UUID=$ROOT_UUID  /  btrfs  rw,relatime,compress=zstd:3,space_cache=v2,subvol=@  0  0
FSTAB

if [ -n "$BOOT_UUID" ]; then
    echo "UUID=$BOOT_UUID  /boot  btrfs  rw,relatime  0  2" >> "$MOUNT_DIR/etc/fstab"
fi
if [ -n "$EFI_UUID" ]; then
    echo "UUID=$EFI_UUID  /boot/efi  vfat  rw,relatime,fmask=0022,dmask=0022,codepage=437,iocharset=ascii,shortname=mixed,utf8,errors=remount-ro  0  1" >> "$MOUNT_DIR/etc/fstab"
fi

log "fstab generated:"
cat "$MOUNT_DIR/etc/fstab" | tee -a "$LOG_FILE"

# Deduplicate pacman.conf
awk '
/^\[core\]$/ || /^\[extra\]$/ {
    if (seen[$0]++) { skip=1; next }
    skip=0; print; next
}
skip && /^Include = \/etc\/pacman.d\/mirrorlist$/ { next }
{ skip=0; print }
' "$MOUNT_DIR/etc/pacman.conf" > "$MOUNT_DIR/etc/pacman.conf.clean" && mv "$MOUNT_DIR/etc/pacman.conf.clean" "$MOUNT_DIR/etc/pacman.conf"

if grep -q "mirror.rackspace.com" "$MOUNT_DIR/etc/pacman.d/mirrorlist" 2>/dev/null; then :; else
    printf 'Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch\nServer = https://mirrors.edge.kernel.org/archlinux/$repo/os/$arch\nServer = https://geo.mirror.pkgbuild.com/$repo/os/$arch\n' > "$MOUNT_DIR/etc/pacman.d/mirrorlist"
fi

log "Installing GRUB..."
bl_require tree "$MOUNT_DIR"
bl_require filesystem "$ROOT_PATH" "$BOOT_PART" "$EFI_PART"
verify_efi_mount
verify_boot_mount || stage_fail 23 "Unexpected or missing mount at target /boot."
recover_boot_artifact /boot/vmlinuz-linux linux || stage_fail 23 "Kernel missing after package repair."
recover_boot_artifact /usr/lib/grub/x86_64-efi/modinfo.sh grub || stage_fail 23 "GRUB EFI platform files missing after package repair."

target_timed 15m mkinitcpio -P || stage_fail 23 "mkinitcpio failed or timed out."
[ -s "$MOUNT_DIR/boot/initramfs-linux.img" ] || stage_fail 23 "Kernel initramfs missing after mkinitcpio."
install_efi_loader || stage_fail 23 "GRUB EFI loader installation did not verify."

target_timed 5m /bin/bash -ec '
    sed -i "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"rd.lvm.vg=black_pool rd.lvm.lv=black_pool/black_pool rd.lvm.lv=black_pool/blacklogic\"|" /etc/default/grub
    grep -q "^GRUB_CMDLINE_LINUX=" /etc/default/grub || echo "GRUB_CMDLINE_LINUX=\"rd.lvm.vg=black_pool rd.lvm.lv=black_pool/black_pool rd.lvm.lv=black_pool/blacklogic\"" >> /etc/default/grub
    grub-mkconfig -o /boot/grub/grub.cfg
    grub-script-check /boot/grub/grub.cfg
' || stage_fail 23 "GRUB configuration generation or syntax validation failed."
[ -s "$MOUNT_DIR/boot/grub/grub.cfg" ] || stage_fail 23 "Generated grub.cfg is missing."
log "GRUB configuration and removable EFI loader verified."
arch-chroot "$MOUNT_DIR" /bin/bash -o pipefail -c 'echo "root:blackarch" | chpasswd' || stage_fail 24 "Root account setup failed."

# Setup snapper for Btrfs snapshots
arch-chroot "$MOUNT_DIR" /bin/bash -c '
    if command -v snapper >/dev/null 2>&1; then
        snapper create-config /
        systemctl enable snapper-timeline.timer 2>/dev/null || true
        systemctl enable snapper-cleanup.timer 2>/dev/null || true
    fi
' || true

# Setup reflector
arch-chroot "$MOUNT_DIR" /bin/bash -c '
    if command -v reflector >/dev/null 2>&1; then
        cat > /etc/xdg/reflector/reflector.conf <<EOF
--save /etc/pacman.d/mirrorlist
--protocol https
--latest 20
--sort rate
EOF
        systemctl enable reflector.timer 2>/dev/null || true
    fi
' || true

# Setup fail2ban
arch-chroot "$MOUNT_DIR" /bin/bash -c '
    if command -v fail2ban-server >/dev/null 2>&1; then
        systemctl enable fail2ban 2>/dev/null || true
    fi
' || true

# Setup chrony
arch-chroot "$MOUNT_DIR" /bin/bash -c '
    if command -v chronyd >/dev/null 2>&1; then
        systemctl enable chronyd 2>/dev/null || true
    fi
' || true

# Setup nftables
arch-chroot "$MOUNT_DIR" /bin/bash -c '
    if command -v nft >/dev/null 2>&1; then
        systemctl enable nftables 2>/dev/null || true
    fi
' || true

# SSH setup if selected
if [ "$SETUP_SSH" = "yes" ]; then
    arch-chroot "$MOUNT_DIR" /bin/bash -c '
        ssh-keygen -A
        systemctl enable sshd
    ' || warn "SSH setup failed."
fi

log "Install complete."
exit 0
