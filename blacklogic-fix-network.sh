#!/bin/bash
set -Eeuo pipefail
SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root
if [ "${1:-}" = --bootstrap ]; then
    [ "$#" -eq 2 ] || exit 1
    probe() { wget --spider --tries=1 --timeout=5 "$1"; }
    probe "$2" && exit 0
    # Do not install packages, rewrite mirrors, or start another network manager.
    for service in NetworkManager.service systemd-networkd.service dhcpcd.service; do
        if systemctl is-active --quiet "$service"; then
            systemctl restart "$service" || exit 1
            for attempt in 1 2 3; do
                sleep 2
                probe "$2" && exit 0
            done
            break
        fi
    done
    echo "Bootstrap URL still unreachable; no retry authorized." >&2
    exit 1
fi
ensure_tools ping systemctl dhclient dhcpcd reflector 2>/dev/null || true

HOST_INIT=unknown
[ ! -d /run/systemd/system ] || HOST_INIT=systemd

echo "=== FIXER: Network ==="
if ping -c1 -W3 archlinux.org &>/dev/null; then
    echo "Network up."
    exit 0
fi

case "$HOST_INIT" in
    systemd)
        systemctl restart NetworkManager 2>/dev/null || true
        sleep 3
        ping -c1 -W3 archlinux.org &>/dev/null || systemctl restart dhcpcd 2>/dev/null || true
        ;;
    *)
        dhclient 2>/dev/null || dhcpcd 2>/dev/null || true
        ;;
esac

if ping -c1 -W3 archlinux.org &>/dev/null; then
    echo "Network restored."
else
    echo "Network still down."
fi

if command -v reflector >/dev/null 2>&1; then
    reflector --latest 10 --sort rate --save /etc/pacman.d/mirrorlist 2>/dev/null || true
fi

exit 0
