#!/bin/bash
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
source "$SCRIPT_DIR/blacklogic-storage.sh"
bl_storage_init
if [ "$#" -lt 2 ] || [ "$1" != --wipe-signatures ]; then
    echo "Usage: $0 --wipe-signatures /dev/whole-disk [...] (destructive)" >&2
    exit 2
fi
shift
# Validate the complete requested set before touching any member. Never remove VGs.
bl_require idle "$@"
for disk; do
    bl_require idle "$disk"
    wipefs --all -- "$disk"
    partprobe "$disk"
done
