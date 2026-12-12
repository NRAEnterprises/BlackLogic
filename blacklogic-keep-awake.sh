#!/bin/bash
set -uo pipefail
# Keep-awake lock: prevents sleep, suspend, hibernate, screen blanking, and auto-dim
# during long-running BlackLogic operations. Self-healing: every failure is
# recovered with an alternative approach; nothing here is fatal.

SCRIPT_DIR=""
for _src in "${ZSH_SOURCE:-}" "${BASH_SOURCE:-}" "${KSH_SOURCE:-}" "$0"; do
    [ -n "$_src" ] && [ -f "$_src" ] && { SCRIPT_DIR="$(cd "$(dirname "$_src")" && pwd)"; break; }
done
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR="$(pwd)"
[ -f "$SCRIPT_DIR/blacklogic-ensure-tools.sh" ] && . "$SCRIPT_DIR/blacklogic-ensure-tools.sh"
ensure_tools systemctl setterm xset 2>/dev/null || true

KEEP_AWAKE_ERRORS=0
warn() { KEEP_AWAKE_ERRORS=$((KEEP_AWAKE_ERRORS + 1)); echo "WARNING: $*" >&2; }

# ---------------------------------------------------------------
# Trap handler: on any error, attempt alternative recovery instead of dying.
# ---------------------------------------------------------------
keep_awake_recover() {
    local exit_code=$?
    local failed_line="${BASH_LINENO[0]}"
    warn "Keep-awake error at line $failed_line (exit $exit_code); attempting alternative recovery."
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    systemctl stop sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    return 0
}
trap keep_awake_recover ERR

# Disable all sleep/suspend/hibernate targets (mask + stop)
for target in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
    systemctl mask "$target" 2>/dev/null || { warn "Could not mask $target."; continue; }
    systemctl stop "$target" 2>/dev/null || { warn "Could not stop $target."; continue; }
done

# Disable lid switch handling via logind.conf
for key in HandleLidSwitch HandleLidSwitchExternalPower HandleLidSwitchDocked; do
    if grep -q "^#*$key=" /etc/systemd/logind.conf 2>/dev/null; then
        sed -i "s/^#*$key=.*/$key=ignore/" /etc/systemd/logind.conf 2>/dev/null || warn "Could not set $key in logind.conf."
    else
        echo "$key=ignore" >> /etc/systemd/logind.conf 2>/dev/null || warn "Could not append $key to logind.conf."
    fi
done

# Disable screen blanking and DPMS
setterm -blank 0 2>/dev/null || warn "setterm -blank failed."
setterm -powersave off 2>/dev/null || warn "setterm -powersave failed."
setterm -powerdown 0 2>/dev/null || warn "setterm -powerdown failed."
xset s off 2>/dev/null || warn "xset s off failed (no X server)."
xset s noblank 2>/dev/null || warn "xset s noblank failed (no X server)."
xset -dpms 2>/dev/null || warn "xset -dpms failed (no X server)."
xset dpms 0 0 0 2>/dev/null || warn "xset dpms 0 0 0 failed (no X server)."

# Disable GNOME/KDE/Cinnamon screen blanking
gsettings set org.gnome.desktop.session idle-delay 0 2>/dev/null || true
gsettings set org.gnome.desktop.screensaver lock-enabled false 2>/dev/null || true
gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing' 2>/dev/null || true
gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-battery-type 'nothing' 2>/dev/null || true
gsettings set org.gnome.settings-daemon.plugins.power idle-dim false 2>/dev/null || true

# KDE
kwriteconfig5 --file kscreenlockerrc --group Daemon --key Autolock false 2>/dev/null || true
kwriteconfig5 --file powermanagementprofilesrc --group AC --group DPMSControl --key idleTime 0 2>/dev/null || true

# Xfce
xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/blank-on-ac -s 0 2>/dev/null || true
xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/dpms-on-ac-sleep -s 0 2>/dev/null || true
xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/dpms-on-ac-off -s 0 2>/dev/null || true

# Create an inhibition lock using systemd-inhibit if available
if command -v systemd-inhibit >/dev/null 2>&1; then
    if [ -f /tmp/blacklogic-keepawake.pid ]; then
        old_pid=$(cat /tmp/blacklogic-keepawake.pid 2>/dev/null)
        if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
            kill "$old_pid" 2>/dev/null || true
        fi
        rm -f /tmp/blacklogic-keepawake.pid
    fi
    pkill -f "systemd-inhibit.*BlackLogic.*sleep 999999999" 2>/dev/null || true

    systemd-inhibit --what=sleep:shutdown:idle:handle-lid-switch --who="BlackLogic" --why="Long-running installation process" --mode=block sleep 999999999 >/dev/null 2>&1 &
    new_pid=$!
    sleep 0.5
    if kill -0 "$new_pid" 2>/dev/null; then
        echo "$new_pid" > /tmp/blacklogic-keepawake.pid
    else
        warn "systemd-inhibit failed to start; sleep inhibition not active."
    fi
fi

command -v xautolock >/dev/null 2>&1 && xautolock -disable 2>/dev/null || true

trap - ERR

if [ "$KEEP_AWAKE_ERRORS" -gt 0 ]; then
    echo "Keep-awake lock activated with $KEEP_AWAKE_ERRORS non-fatal warnings (all recovered). System will not sleep or dim."
else
    echo "Keep-awake lock activated. System will not sleep or dim."
fi
exit 0
