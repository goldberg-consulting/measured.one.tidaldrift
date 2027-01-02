# shellcheck shell=sh
# Shared tidaldrift-pi helpers (sourced only; not executed directly).
# Inputs are validated so root-run helpers are not influenced by odd usernames
# or geometry strings in /etc/default/tidaldrift-pi.

validate_service_user() {
    _user=$1
    case "$_user" in
        ''|*[!a-zA-Z0-9._-]*)
            echo "tidaldrift-pi: invalid username" >&2
            return 1
            ;;
    esac
    if ! getent passwd "$_user" >/dev/null 2>&1; then
        echo "tidaldrift-pi: user not found: $_user" >&2
        return 1
    fi
}

# Sets TIDALDRIFT_PI_GEOMETRY_EFFECTIVE (always WIDTHxHEIGHT within allowed range).
tidaldrift_pi_load_geometry() {
    TIDALDRIFT_PI_GEOMETRY_EFFECTIVE=1920x1080
    if [ -r /etc/default/tidaldrift-pi ]; then
        # shellcheck disable=SC1091
        . /etc/default/tidaldrift-pi
    fi
    val="${TIDALDRIFT_PI_GEOMETRY:-}"
    if [ -n "$val" ] && printf '%s' "$val" | grep -Eq '^[0-9]+x[0-9]+$'; then
        W=${val%x*}
        H=${val#*x}
        if [ "$W" -ge 640 ] && [ "$H" -ge 480 ] && [ "$W" -le 7680 ] && [ "$H" -le 4320 ]; then
            TIDALDRIFT_PI_GEOMETRY_EFFECTIVE=$val
        fi
    fi
}

listener_pid_from_ss_line() {
    printf '%s' "$1" | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -n 1
}

# True when listen_pid is in the systemd cgroup for unit (MainPID ancestry is unreliable
# for Type=forking tigervncserver).
pid_belongs_to_unit_cgroup() {
    _listen_pid=$1
    _unit=$2
    [ -n "$_listen_pid" ] || return 1

    _cgroup=$(systemctl show -p ControlGroup --value "$_unit" 2>/dev/null || true)
    if [ -n "$_cgroup" ] && [ "$_cgroup" != "/" ]; then
        for _procs in "/sys/fs/cgroup${_cgroup}/cgroup.procs" \
            "/sys/fs/cgroup/systemd${_cgroup}/cgroup.procs"; do
            if [ -f "$_procs" ] && grep -qx "$_listen_pid" "$_procs" 2>/dev/null; then
                return 0
            fi
        done
    fi

    if [ ! -r "/proc/$_listen_pid/cgroup" ]; then
        return 1
    fi
    if grep -qF "$_unit" "/proc/$_listen_pid/cgroup" 2>/dev/null; then
        return 0
    fi
    _escaped=$(printf '%s' "$_unit" | sed 's/@/\\x40/g')
    grep -qF "$_escaped" "/proc/$_listen_pid/cgroup" 2>/dev/null
}

owning_unit_for_pid() {
    _pid=$1
    [ -n "$_pid" ] || return 1
    if command -v systemctl >/dev/null 2>&1; then
        _u=$(systemctl show -p Id --value "$_pid" 2>/dev/null || true)
        if [ -n "$_u" ] && [ "$_u" != "[not set]" ]; then
            printf '%s' "$_u"
            return 0
        fi
    fi
    systemctl status "$_pid" 2>/dev/null | sed -n 's/^● \([^ ]*\).*/\1/p' | head -n 1
}

# Only stop manager-owned *.service units (e.g. wayvnc.service), not scopes or user slices.
is_system_stoppable_service() {
    _unit=$1
    [ -n "$_unit" ] || return 1
    case "$_unit" in
        *.service)
            case "$_unit" in
                user@*|session-*|*.scope|*.slice|*.socket|*.target|*.path|*.timer|*.mount)
                    return 1
                    ;;
            esac
            if [ "$(systemctl show -p LoadState --value "$_unit" 2>/dev/null)" = "not-found" ]; then
                return 1
            fi
            return 0
            ;;
    esac
    return 1
}