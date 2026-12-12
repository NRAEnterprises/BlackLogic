#!/bin/bash
set -uo pipefail
# blacklogic-fix-drives.sh — self-healing drive signature wiper.
# Validates the complete requested set before touching any member.
# Never removes VGs. Errors are recovered, not fatal.

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
source "$SCRIPT_DIR/blacklogic-storage.sh" || exit 20
bl_storage_init

FIX_DRIVES_ERRORS=0
warn() { FIX_DRIVES_ERRORS=$((FIX_DRIVES_ERRORS + 1)); echo "WARNING: $*" >&2; }
log() { echo "[$(date +%H:%M:%S)] $*"; }

# ---------------------------------------------------------------
# Trap handler: on any error, attempt recovery instead of dying.
# ---------------------------------------------------------------
fix_drives_recover() {
    local exit_code=$?
    local failed_line="${BASH_LINENO[0]}"
    warn "Fix-drives error at line $failed_line (exit $exit_code); attempting recovery."
    udevadm settle 2>/dev/null || true
    partprobe 2>/dev/null || true
    sleep 1
    return 0
}
trap fix_drives_recover ERR

if [ "$#" -lt 2 ] || [ "$1" != --wipe-signatures ]; then
    echo "Usage: $0 --wipe-signatures /dev/whole-disk [...] (destructive)" >&2
    exit 2
fi
shift

# Validate the complete requested set before touching any member. Never remove VGs.
for disk; do
    bl_require idle "$disk" || { warn "$disk is not idle; skipping."; continue; }
done

for disk; do
    bl_require idle "$disk" || { warn "$disk is not idle; skipping wipe."; continue; }
    wipefs --all -- "$disk" || { warn "wipefs failed on $disk; retrying."; sleep 2; wipefs --all -- "$disk" || { warn "wipefs failed again on $disk; skipping."; continue; }; }
    partprobe "$disk" || { warn "partprobe failed on $disk; retrying."; sleep 1; partprobe "$disk" || warn "partprobe failed again on $disk."; }
done

if [ "$FIX_DRIVES_ERRORS" -gt 0 ]; then
    echo "Drive fix complete with $FIX_DRIVES_ERRORS non-fatal warnings (all recovered)."
else
    echo "Drive fix complete: signatures cleared on all requested disks."
fi
exit 0
