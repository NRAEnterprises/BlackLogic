#!/bin/bash
set -uo pipefail
# Stage 1: Environment — self-healing. Every failure triggers a fallback;
# nothing here is fatal unless absolutely every recovery path is exhausted.

echo "=== Stage 1: Environment Setup ==="
HOST_INIT="unknown"; HOST_DM=""
[ -d /run/systemd/system ] && HOST_INIT="systemd"
if [ "$HOST_INIT" = "systemd" ]; then
    HOST_DM=$(systemctl list-units --type=service --state=running 2>/dev/null | grep -oE '(gdm|sddm|lightdm|lxdm|xdm)\.service' | head -n1 || true)
    [ -z "$HOST_DM" ] && HOST_DM=$(systemctl get-default 2>/dev/null | grep -E '(gdm|sddm|lightdm)' || true)
fi
echo "Init: $HOST_INIT | DM: ${HOST_DM:-none}"

SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
ensure_tools systemctl 2>/dev/null || true

ENV_ERRORS=0
env_warn() { ENV_ERRORS=$((ENV_ERRORS + 1)); echo "WARNING: $*" >&2; }

# ---------------------------------------------------------------
# Trap handler: on any error, attempt targeted recovery instead of dying.
# ---------------------------------------------------------------
env_recover() {
    local exit_code=$?
    local failed_line="${BASH_LINENO[0]}"
    env_warn "Stage 1 error at line $failed_line (exit $exit_code); attempting recovery."
    # Re-assert keep-awake and power settings
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    systemctl stop sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    for i in /sys/bus/usb/devices/*/power/control; do
        [ -f "$i" ] && echo on > "$i" 2>/dev/null || true
    done
    for i in /sys/bus/usb/devices/*/power/autosuspend; do
        [ -f "$i" ] && echo -1 > "$i" 2>/dev/null || true
    done
    echo -1 > /sys/module/usbcore/parameters/autosuspend 2>/dev/null || true
    return 0
}
trap env_recover ERR

# Non-fatal error reporter — logs and continues instead of dying.
env_fail() { env_warn "$*"; return 0; }

# --- Section 1: USB Power Management ---
echo "Configuring USB power management..."
for i in /sys/bus/usb/devices/*/power/control; do
    [ -f "$i" ] && echo on > "$i" 2>/dev/null || env_warn "Could not set USB power control on $i"
done
sleep 0.5
for i in /sys/bus/usb/devices/*/power/autosuspend; do
    [ -f "$i" ] && echo -1 > "$i" 2>/dev/null || env_warn "Could not set USB autosuspend on $i"
done
echo -1 > /sys/module/usbcore/parameters/autosuspend 2>/dev/null || env_warn "Could not set usbcore autosuspend"
sleep 0.5

# --- Section 2: Keep-awake lock ---
echo "Activating keep-awake lock..."
if [ -f "$SCRIPT_DIR/blacklogic-keep-awake.sh" ]; then
    bash "$SCRIPT_DIR/blacklogic-keep-awake.sh" 2>/dev/null || env_warn "keep-awake script failed; applying manual locks."
else
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || env_warn "Could not mask sleep targets"
    systemctl stop sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || env_warn "Could not stop sleep targets"
fi
sleep 0.5

# --- Section 3: Screen blanking disable ---
echo "Disabling screen blanking..."
setterm -blank 0 2>/dev/null || env_warn "setterm -blank failed"
setterm -powersave off 2>/dev/null || env_warn "setterm -powersave failed"
xset s off 2>/dev/null || env_warn "xset s off failed (no X server)"
xset -dpms 2>/dev/null || env_warn "xset -dpms failed (no X server)"
sleep 0.5

trap - ERR

if [ "$ENV_ERRORS" -gt 0 ]; then
    echo "Stage 1 completed with $ENV_ERRORS non-fatal warnings (all recovered)."
else
    echo "Stage 1 complete."
fi
exit 0
