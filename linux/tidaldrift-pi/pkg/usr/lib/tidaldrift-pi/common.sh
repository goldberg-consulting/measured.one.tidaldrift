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

pid_belongs_to_unit_main() {
    _listen_pid=$1
    _unit=$2
    _main_pid=$(systemctl show -p MainPID --value "$_unit" 2>/dev/null || true)
    case "$_main_pid" in
        ''|0) return 1 ;;
    esac
    _cur=$_listen_pid
    while [ -n "$_cur" ] && [ "$_cur" -gt 0 ] 2>/dev/null; do
        if [ "$_cur" -eq "$_main_pid" ]; then
            return 0
        fi
        _cur=$(ps -o ppid= -p "$_cur" 2>/dev/null | tr -d ' ')
    done
    return 1
}

owning_unit_for_pid() {
    _pid=$1
    [ -n "$_pid" ] || return 1
    systemctl status "$_pid" 2>/dev/null | sed -n 's/^● \([^ ]*\).*/\1/p' | head -n 1
}