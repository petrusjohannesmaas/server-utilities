#!/usr/bin/env bash
# Shared helpers for the server-utilities scripts.
#
# Source this file from a script, do not run it directly:
#
#   script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
#   # shellcheck source=../shared/lib.sh
#   source "$script_dir/../shared/lib.sh"

if [[ -n ${SERVER_UTILITIES_LIB_LOADED:-} ]]; then
    return 0
fi
SERVER_UTILITIES_LIB_LOADED=1

SU_LIB_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SU_ROOT=$(cd -- "$SU_LIB_DIR/.." && pwd)
export SU_ROOT

SU_VERBOSE=${SU_VERBOSE:-0}
SU_QUIET=${SU_QUIET:-0}
SU_DRY_RUN=${SU_DRY_RUN:-0}
SU_ASSUME_YES=${SU_ASSUME_YES:-0}
SU_LOG_FILE=${SU_LOG_FILE:-}
SU_CONFIG=${SU_CONFIG:-}

declare -gA SU_CONF=()

# Remove leading and trailing whitespace.
_su_trim() {
    local value=$1
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    printf '%s' "$value"
}

# Load key=value pairs from a config file into SU_CONF.
# Values are literal: no variable expansion, command substitution or ~ expansion.
# A value may be wrapped in single or double quotes to keep spaces or '#'.
su_load_config() {
    local file=${1:-$SU_CONFIG} line key value
    if [[ -z $file ]]; then
        if [[ -f "$SU_ROOT/etc/server-utils.conf" ]]; then
            file="$SU_ROOT/etc/server-utils.conf"
        elif [[ -f /etc/server-utils/server-utils.conf ]]; then
            file=/etc/server-utils/server-utils.conf
        else
            return 0
        fi
    elif [[ ! -f $file ]]; then
        su_warn "config file not found: $file"
        return 0
    fi

    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        line=$(_su_trim "$line")
        [[ -z $line || $line == \#* ]] && continue

        if [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$ ]]; then
            key=${BASH_REMATCH[1]}
            value=$(_su_trim "${BASH_REMATCH[2]}")
            if [[ $value == \"*\" && ${#value} -ge 2 ]]; then
                value=${value:1:${#value}-2}
            elif [[ $value == \'*\' && ${#value} -ge 2 ]]; then
                value=${value:1:${#value}-2}
            else
                value=${value%%[[:space:]]#*}
                value=$(_su_trim "$value")
            fi
            SU_CONF["$key"]=$value
        else
            su_warn "ignoring malformed config line in $file: $line"
        fi
    done <"$file"
}

# Print a config value. Precedence: environment variable, config file, default.
su_conf() {
    local key=$1 default=${2-}
    if [[ -v $key ]]; then
        printf '%s' "${!key}"
    elif [[ -n ${SU_CONF[$key]+x} ]]; then
        printf '%s' "${SU_CONF[$key]}"
    else
        printf '%s' "$default"
    fi
}

su_timestamp() {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
}

su_date_stamp() {
    date -u '+%Y%m%dT%H%M%SZ'
}

su_human_bytes() {
    awk -v bytes="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB PiB", unit, " ")
        value = bytes + 0
        unit_index = 1
        while (value >= 1024 && unit_index < 6) {
            value /= 1024
            unit_index++
        }
        if (unit_index == 1) {
            printf "%.0f %s", value, unit[unit_index]
        } else {
            printf "%.1f %s", value, unit[unit_index]
        }
    }'
}

# Validate that a value is a non-negative integer.
su_require_uint() {
    local name=$1 value=$2
    [[ $value =~ ^[0-9]+$ ]] || su_die_usage "$name must be a non-negative integer, got: $value"
}

su_log_init() {
    local file=$1
    mkdir -p -- "$(dirname -- "$file")"
    : >>"$file"
    chmod 640 -- "$file" 2>/dev/null || true
    SU_LOG_FILE=$file
}

su_log() {
    local level=$1
    shift
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S%z') [$level] $*"

    if [[ -n $SU_LOG_FILE ]]; then
        printf '%s\n' "$line" >>"$SU_LOG_FILE" || true
    fi

    case $level in
        DEBUG) ((SU_VERBOSE)) && printf '%s\n' "$line" >&2 ;;
        INFO) ((SU_QUIET)) || printf '%s\n' "$line" >&2 ;;
        *) printf '%s\n' "$line" >&2 ;;
    esac
    return 0
}

su_debug() { su_log DEBUG "$*"; }
su_info() { su_log INFO "$*"; }
su_warn() { su_log WARN "$*"; }
su_error() { su_log ERROR "$*"; }

su_die() {
    su_error "$*"
    exit 1
}

su_die_usage() {
    su_error "$*"
    exit 2
}

su_have_cmd() {
    command -v "$1" >/dev/null 2>&1
}

su_require_cmd() {
    local cmd
    for cmd in "$@"; do
        su_have_cmd "$cmd" || su_die "required command not found: $cmd"
    done
}

su_require_root() {
    ((EUID == 0)) && return 0
    if ((SU_DRY_RUN)); then
        su_warn "not running as root; dry run only"
        return 0
    fi
    su_die "this action needs root; run it with sudo"
}

# Ask for confirmation. Returns 0 for yes, 1 for no.
# Without a terminal, returns 1 unless --yes was given.
su_confirm() {
    local prompt=$1 reply
    ((SU_ASSUME_YES)) && return 0
    [[ -t 0 ]] || return 1
    printf '%s [y/N] ' "$prompt" >&2
    read -r reply || return 1
    [[ $reply == y || $reply == Y || $reply == yes || $reply == YES ]]
}

# Print and run a command. In dry-run mode the command is only printed.
su_run() {
    if ((SU_VERBOSE || SU_DRY_RUN)); then
        printf '+' >&2
        printf ' %q' "$@" >&2
        printf '\n' >&2
    fi
    ((SU_DRY_RUN)) && return 0
    "$@"
}
