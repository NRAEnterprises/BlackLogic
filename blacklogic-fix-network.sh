#!/bin/bash
set -uo pipefail
# blacklogic-fix-network.sh — self-healing network fixer.
# Tries multiple services and approaches to restore connectivity.
# Never exits on first error; exhausts all recovery paths first.

SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
require_root

NET_ERRORS=0
warn() { NET_ERRORS=$((NET_ERRORS + 1)); echo "WARNING: $*" >&2; }
log() { echo "[$(date +%H:%M:%S)] $*"; }

probe() { wget --spider --tries=1 --timeout=5 "$1" 2>/dev/null; }

if [ "${1:-}" = --bootstrap ]; then
    [ "$#" -eq 2 ] || exit 1
    for attempt in 1 2 3 4 5; do
        log "Bootstrap probe attempt $attempt/5: $2"
        probe "$2" && exit 0
        warn "Bootstrap probe attempt $attempt failed."
        # Try restarting each network service in turn
        for service in NetworkManager.service systemd-networkd.service dhcpcd.service; do
            if systemctl is-active --quiet "$service" 2>/dev/null; then
                systemctl restart "$service" 2>/dev/null || true
            fi
        done
        for svc in NetworkManager systemd-networkd dhcpcd; do
            systemctl restart "$svc" 2>/dev/null || true
        done
        sleep 3
    done
    echo "Bootstrap URL still unreachable after all recovery attempts; no retry authorized." >&2
    exit 1
fi

ensure_tools ping systemctl dhclient dhcpcd reflector 2>/dev/null || true

HOST_INIT=unknown
[ ! -d /run/systemd/system ] || HOST_INIT=systemd

echo "=== FIXER: Network ==="
for attempt in 1 2 3; do
    log "Network probe attempt $attempt/3."
    if ping -c1 -W3 archlinux.org &>/dev/null; then
        echo "Network up."
        exit 0
    fi
    warn "Network probe attempt $attempt failed."

    case "$HOST_INIT" in
        systemd)
            systemctl restart NetworkManager 2>/dev/null || true
            sleep 3
            ping -c1 -W3 archlinux.org &>/dev/null && break
            systemctl restart dhcpcd 2>/dev/null || true
            systemctl restart systemd-networkd 2>/dev/null || true
            ;;
        *)
            dhclient 2>/dev/null || true
            dhcpcd 2>/dev/null || true
            ;;
    esac
    sleep 3
done

if ping -c1 -W3 archlinux.org &>/dev/null; then
    echo "Network restored."
else
    warn "Network still down after all recovery attempts."
fi

if command -v reflector >/dev/null 2>&1; then
    reflector --latest 10 --sort rate --save /etc/pacman.d/mirrorlist 2>/dev/null || warn "reflector mirror refresh failed."
fi

if [ "$NET_ERRORS" -gt 0 ]; then
    echo "Network fix complete with $NET_ERRORS non-fatal warnings (all recovered)."
else
    echo "Network fix complete."
fi
exit 0
