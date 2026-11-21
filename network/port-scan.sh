#!/usr/bin/env bash
# List local listening ports or probe a remote host.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: port-scan [OPTIONS]

Without --remote, lists local listening TCP and UDP sockets with ss. With
--remote, tries a TCP connection to each port and prints the open ones.

Options:
  --remote HOST       Probe HOST instead of listing local sockets
  --ports SPEC        Comma-separated ports and ranges, for example 22,80,8000-8010
  --timeout SECONDS   Per-port timeout for remote scans (default: 1)
  -c, --config FILE   Config file (default: etc/server-utils.conf)
  -v, --verbose       Verbose logging
  -q, --quiet         Only log warnings and errors
  -h, --help          Show this help

Local scans show every listening port unless --ports is given. Remote scans
default to PORT_SCAN_PORTS. A large range is scanned serially and can take a
long time; keep the timeout small.

Exit codes: 0 scan completed, 1 runtime error, 2 usage error.
EOF
}

remote_host=""
ports_spec=""
timeout_secs=""
ports_given=0

while (($#)); do
    case $1 in
        --remote)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--remote needs a host"
            remote_host=$2
            shift
            ;;
        --ports)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--ports needs a list"
            ports_spec=$2
            ports_given=1
            shift
            ;;
        --timeout)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--timeout needs a number"
            timeout_secs=$2
            shift
            ;;
        -c | --config)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--config needs a file"
            SU_CONFIG=$2
            shift
            ;;
        -v | --verbose) SU_VERBOSE=1 ;;
        -q | --quiet) SU_QUIET=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        *)
            su_die_usage "unknown option: $1"
            ;;
    esac
    shift
done
(($# == 0)) || su_die_usage "unexpected argument: $1"

su_load_config "$SU_CONFIG"
[[ -n $timeout_secs ]] || timeout_secs=$(su_conf PORT_SCAN_TIMEOUT "1")
if [[ -z $ports_spec ]]; then
    ports_spec=$(su_conf PORT_SCAN_PORTS "22,80,443,3306,5432,6379,8080")
fi

su_require_uint "--timeout" "$timeout_secs"
((timeout_secs > 0)) || su_die_usage "--timeout must be greater than zero"

parse_ports() {
    local spec=$1 item low high port
    local -a items=()
    IFS=',' read -r -a items <<<"$spec"
    ((${#items[@]})) || su_die_usage "--ports is empty"
    for item in "${items[@]}"; do
        item=${item//[[:space:]]/}
        [[ -n $item ]] || continue
        if [[ $item =~ ^([0-9]+)-([0-9]+)$ ]]; then
            low=$((10#${BASH_REMATCH[1]}))
            high=$((10#${BASH_REMATCH[2]}))
            ((low >= 1 && high <= 65535 && low <= high)) ||
                su_die_usage "invalid port range: $item"
            for ((port = low; port <= high; port++)); do
                printf '%s\n' "$port"
            done
        elif [[ $item =~ ^[0-9]+$ ]]; then
            port=$((10#$item))
            ((port >= 1 && port <= 65535)) || su_die_usage "invalid port: $item"
            printf '%s\n' "$port"
        else
            su_die_usage "invalid port or range: $item"
        fi
    done
}

scan_local() {
    su_require_cmd awk sort ss
    local allowed="" rows=""
    if ((ports_given)); then
        allowed=$(parse_ports "$ports_spec" | sort -n -u)
    fi

    rows=$(ss -H -tulpn 2>/dev/null | awk '
        {
            proto = $1
            local_addr = $5
            count = split(local_addr, parts, ":")
            port = parts[count]
            address = substr(local_addr, 1, length(local_addr) - length(port) - 1)
            process = "-"
            if ($7 ~ /^users:/) {
                process = $7
                sub(/^users:\(\("/, "", process)
                sub(/".*/, "", process)
            }
            print proto "\t" address "\t" port "\t" process
        }' | sort -t $'\t' -k3,3n -k1,1)

    if [[ -n $allowed ]]; then
        rows=$(printf '%s\n' "$rows" | awk -F '\t' -v allowed="$allowed" '
            BEGIN {
                count = split(allowed, list, "\n")
                for (i = 1; i <= count; i++) keep[list[i]] = 1
            }
            NF && keep[$3] { print }
        ')
    fi

    printf '%-6s %-30s %5s  %s\n' "PROTO" "ADDRESS" "PORT" "PROCESS"
    if [[ -z $rows ]]; then
        printf '  (no listening ports found)\n'
        return 0
    fi
    printf '%s\n' "$rows" | awk -F '\t' '{
        printf "%-6s %-30s %5s  %s\n", $1, $2, $3, $4
    }'
}

scan_remote() {
    su_require_cmd awk bash sort timeout
    local port open=0 total=0 port_output
    local -a ports=()
    port_output=$(parse_ports "$ports_spec") || exit $?
    mapfile -t ports < <(printf '%s\n' "$port_output" | sort -n -u)
    total=${#ports[@]}

    printf 'Scanning %s (%s TCP ports)\n' "$remote_host" "$total"
    for port in "${ports[@]}"; do
        # shellcheck disable=SC2016 # $1 and $2 are expanded by the child bash.
        if timeout "$timeout_secs" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$remote_host" "$port" 2>/dev/null; then
            printf '  %5s open\n' "$port"
            open=$((open + 1))
        else
            su_debug "port $port closed or filtered"
        fi
    done
    printf '%s open port(s) of %s\n' "$open" "$total"
}

if [[ -n $remote_host ]]; then
    scan_remote
else
    scan_local
fi
