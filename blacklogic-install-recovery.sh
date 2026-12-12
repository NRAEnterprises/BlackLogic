# Stage 3 recovery helpers; sourced by blacklogic-03-install.sh.
# Decisions use current command status/output and installed-system checks only.

target_timed() {
    local limit="$1"; shift
    LC_ALL=C timeout -k 30s "$limit" arch-chroot "$MOUNT_DIR" "$@"
}

package_pacman() {
    target_timed 45m /bin/bash -c 'yes "" | pacman "$@"; exit "${PIPESTATUS[1]}"' -- "$@"
}

package_download_failure() {
    local diagnostic="$1" status="$2"
    if grep -Eqi 'unable to lock database|could not lock database|db\.lck|signature|PGP|corrupt|conflicting files|could not satisfy dependencies|target not found|no space left|permission denied|read-only file system' <<< "$diagnostic"; then
        echo stop
    elif [ "$status" -eq 124 ] || grep -Eqi 'could not resolve (host|proxy)|failed to connect|connection timed out|operation too slow|network is unreachable' <<< "$diagnostic"; then
        echo transport
    elif grep -Eqi 'failed retrieving file.*\.pkg\.tar.*returned error: 404' <<< "$diagnostic"; then
        echo stale-mirror
    else
        echo stop
    fi
}

install_package_targets() {
    local diagnostic status remedy
    local -a options=(-S --noconfirm)
    if [ "$1" = --repair ]; then
        shift
    else
        options+=(--needed)
    fi
    printf '>>> Downloading package targets: %s\n' "$*"
    if diagnostic=$(package_pacman "${options[@]}" --downloadonly -- "$@" 2>&1); then
        printf '%s\n' "$diagnostic"
    else
        status=$?
        printf '%s\n' "$diagnostic" >&2
        if [ -e "$MOUNT_DIR/var/lib/pacman/db.lck" ]; then
            echo 'Pacman database lock remains; stopping without removing it.' >&2
            return "$status"
        fi
        remedy=$(package_download_failure "$diagnostic" "$status")
        case "$remedy" in
            transport)
                if [ "${PACKAGE_NETWORK_RECOVERY_USED:-0}" -ne 0 ]; then
                    echo 'Package network recovery already used in this run.' >&2
                    return "$status"
                fi
                PACKAGE_NETWORK_RECOVERY_USED=1
                echo 'Package transport failed. Checking the Arch repository endpoint before one download retry.'
                timeout -k 5s 60s "$SCRIPT_DIR/blacklogic-fix-network.sh" --bootstrap \
                    https://geo.mirror.pkgbuild.com/core/os/x86_64/core.db || return "$status"
                package_pacman "${options[@]}" --downloadonly -- "$@" || return "$?"
                ;;
            stale-mirror)
                if [ "${PACKAGE_SYNC_RECOVERY_USED:-0}" -ne 0 ]; then
                    echo 'Package repository refresh already used in this run.' >&2
                    return "$status"
                fi
                PACKAGE_SYNC_RECOVERY_USED=1
                echo 'Mirror returned HTTP 404 for a package file. Refreshing and upgrading the target in one transaction.'
                package_pacman -Syu "${options[@]:1}" -- "$@"
                return "$?"
                ;;
            *)
                echo 'No automatic package repair for this download error. Original diagnostic is above.' >&2
                return "$status"
                ;;
        esac
    fi
    printf '>>> Installing downloaded package targets: %s\n' "$*"
    # Never automatically repeat a transaction that may have started writing files.
    package_pacman "${options[@]}" -- "$@"
}

enable_target_service() {
    local package="$1" unit="$2"
    if [ ! -f "$MOUNT_DIR/usr/lib/systemd/system/$unit" ]; then
        echo "Target unit $unit is missing. Reinstalling its package ($package) once."
        install_package_targets --repair "$package" || return 1
        [ -f "$MOUNT_DIR/usr/lib/systemd/system/$unit" ] || return 1
    fi
    systemctl --root="$MOUNT_DIR" enable "$unit" &&
        systemctl --root="$MOUNT_DIR" is-enabled --quiet "$unit"
}

verify_boot_mount() {
    local source
    if [ -n "$BOOT_PART" ]; then
        source=$(findmnt -n -o SOURCE --mountpoint "$MOUNT_DIR/boot") || return 1
        [ -b "$BOOT_PART" ] && [ "$source" -ef "$BOOT_PART" ]
    else
        # No separate /boot was selected; it must be a directory on target root.
        ! mountpoint -q "$MOUNT_DIR/boot"
    fi
}

recover_boot_artifact() {
    local path="$1" package="$2"
    if [ ! -s "$MOUNT_DIR$path" ]; then
        echo "Missing boot component $path. Reinstalling its package ($package) once."
        install_package_targets --repair "$package" || return 1
        [ -s "$MOUNT_DIR$path" ] || return 1
    fi
}

install_efi_loader() {
    local status source_hash fallback_hash
    local fallback="$MOUNT_DIR/boot/efi/EFI/BOOT/BOOTX64.EFI"
    local named="$MOUNT_DIR/boot/efi/EFI/BlackArch/grubx64.efi"
    local -a args=(--target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=BlackArch --no-nvram --recheck)
    if target_timed 5m grub-install "${args[@]}" --removable; then
        [ ! -s "$fallback" ] || return 0
        echo 'GRUB reported success without the removable EFI binary; trying the named EFI installation.'
    else
        status=$?
        echo "grub-install failed (exit $status); no permission, disk, or firmware assumptions made." >&2
        return "$status"
    fi
    verify_efi_mount
    target_timed 5m grub-install "${args[@]}" || return "$?"
    [ -s "$named" ] || return 1
    mkdir -p -- "${fallback%/*}" && cp -- "$named" "$fallback" || return 1
    source_hash=$(sha256sum < "$named") && fallback_hash=$(sha256sum < "$fallback") &&
        [ "$source_hash" = "$fallback_hash" ]
}
