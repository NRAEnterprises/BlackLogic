# Shared storage guard for the orchestrator and standalone storage stages.
bl_storage() {
    python3 "$SCRIPT_DIR/blacklogic-storage.py" "$@"
}

bl_storage_die() {
    printf 'FATAL: storage safety check failed; stopping before target writes (%s).\n' "$*" >&2
    exit 20
}

bl_storage_init() {
    local current
    current=$(bl_storage snapshot) || bl_storage_die 'current boot or disk inventory unresolved'
    if [ -z "${BL_STORAGE_SNAPSHOT+x}" ]; then
        BL_STORAGE_SNAPSHOT=$current
        export BL_STORAGE_SNAPSHOT
    fi
}

bl_require() {
    bl_storage "$@" || bl_storage_die "$*"
}

bl_require_vg() {
    local vg="$1" pv group volumes
    local -a targets=()
    # Query every PV, including missing PVs. An empty/error report is not evidence of safety.
    volumes=$(pvs --noheadings -o pv_name,vg_name --separator '|' --select "vg_name=$vg") || bl_storage_die "cannot query $vg"
    while IFS='|' read -r pv group; do
        pv=${pv//[[:space:]]/}
        group=${group//[[:space:]]/}
        [ -n "$pv$group" ] || continue
        [ "$group" = "$vg" ] && [[ "$pv" = /dev/* ]] || bl_storage_die "unknown PV in $vg"
        targets+=("$pv")
    done <<< "$volumes"
    [ "${#targets[@]}" -gt 0 ] || bl_storage_die "no known PVs in $vg"
    bl_require device "${targets[@]}"
}

bl_safe_label() {
    local label path output
    local -A matches=()
    for label; do
        output=$(blkid -t "LABEL=$label" -o device) || { [ "$?" -eq 2 ] || return 1; }
        while IFS= read -r path; do
            if [ -n "$path" ] && bl_storage filesystem "$path" 2>/dev/null; then
                matches["$path"]=1
            fi
        done <<< "$output"
    done
    [ "${#matches[@]}" -eq 1 ] || return 1
    printf '%s\n' "${!matches[@]}"
}

bl_prepare_run() {
    # No trust in stale /tmp state or logs; only the orchestrator shares this private directory.
    BLACKLOGIC_RUN_DIR=$(mktemp -d /run/blacklogic.XXXXXXXX) || bl_storage_die 'cannot create runtime directory'
    export BLACKLOGIC_RUN_DIR
}

bl_state_path() {
    local dir="${BLACKLOGIC_RUN_DIR:-}"
    [ -n "$dir" ] || return 0
    [[ "$dir" == /run/blacklogic.* && "$dir" != /run/blacklogic.*/* ]] &&
        [ -d "$dir" ] && [ ! -L "$dir" ] && [ "$(stat -c '%u:%a' -- "$dir")" = '0:700' ] ||
        bl_storage_die 'invalid current-run directory'
    printf '%s/state\n' "$dir"
}

bl_state_get() {
    local name="$1" path line
    path=$(bl_state_path) || return 1
    [ -n "$path" ] && [ -f "$path" ] && [ ! -L "$path" ] || return 0
    while IFS= read -r line; do
        case "$line" in "$name="*) printf '%s\n' "${line#*=}"; return 0 ;; esac
    done < "$path"
}

bl_cleanup_run() {
    # A failed unmount may leave a real filesystem under root. Never recurse here.
    rm -f -- "$BLACKLOGIC_RUN_DIR/state" "$BLACKLOGIC_RUN_DIR/state.firmware" \
        "$BLACKLOGIC_RUN_DIR/progress" "$BLACKLOGIC_RUN_DIR/selected"
    rmdir -- "$BLACKLOGIC_RUN_DIR/root" "$BLACKLOGIC_RUN_DIR" 2>/dev/null || true
}
