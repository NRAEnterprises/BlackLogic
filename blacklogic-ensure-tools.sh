#!/bin/bash
# Shared dependency installer for BlackLogic
# Usage: ensure_tools <cmd1> <cmd2> ...
# Network installation via pacman/apt/dnf/yum; no automatic USB mounts.

ensure_tools() {
    local missing=()
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    [ ${#missing[@]} -eq 0 ] && return 0
    echo "Missing tools: ${missing[*]} - attempting install..."

    # Primary: network install
    if command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm 2>/dev/null || true
        pacman -S --noconfirm --needed "${missing[@]}" 2>/dev/null && return 0
    elif command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq 2>/dev/null || true
        apt-get install -y "${missing[@]}" 2>/dev/null && return 0
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "${missing[@]}" 2>/dev/null && return 0
    elif command -v yum >/dev/null 2>&1; then
        yum install -y "${missing[@]}" 2>/dev/null && return 0
    fi

    # Never mount arbitrary disks to search for dependencies. Install missing
    # tools manually from trusted media when the package repositories are unavailable.
    echo "FATAL: Could not install: ${missing[*]}" >&2
    return 1
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "FATAL: This script must run as root. Use: sudo bash $0" >&2
        exit 1
    fi
}