#!/usr/bin/env bash
# Log per-interface network traffic rates to CSV.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: bandwidth-logger [OPTIONS]

Samples /proc/net/dev twice and writes the bytes per second for each interface.
Run once from cron, or with --count 0 under systemd for continuous logging.

Options:
  --csv FILE            Output file (default: BANDWIDTH_CSV)
  --interfaces LIST     Comma-separated interfaces (default: BANDWIDTH_INTERFACES or all except lo)
  --interval SECONDS    Sampling window (default: BANDWIDTH_INTERVAL or 5)
  --count N             Number of samples; 0 runs until interrupted (default: 1)
  --stdout              Write CSV to stdout instead of a file
  --no-header           Do not write the header row
  -c, --config FILE     Config file (default: etc/server-utils.conf)
  -n, --dry-run         Print the CSV that would be written
  -v, --verbose         Verbose logging
  -q, --quiet           Only log warnings and errors
  -h, --help            Show this help

Exit codes: 0 success, 1 runtime error, 2 usage error.
EOF
}

csv=""
interfaces_spec=""
interval=""
count=""
to_stdout=0
write_header=1

while (($#)); do
    case $1 in
        --csv)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--csv needs a file"
            csv=$2
            shift
            ;;
        --interfaces)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--interfaces needs a list"
            interfaces_spec=$2
            shift
            ;;
        --interval)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--interval needs a number"
            interval=$2
            shift
            ;;
        --count)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--count needs a number"
            count=$2
            shift
            ;;
        --stdout) to_stdout=1 ;;
        --no-header) write_header=0 ;;
        -c | --config)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--config needs a file"
            SU_CONFIG=$2
            shift
            ;;
        -n | --dry-run) SU_DRY_RUN=1 ;;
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
state_dir=$(su_conf STATE_DIR "${XDG_STATE_HOME:-$HOME/.local/state}/server-utils")
[[ -n $csv ]] || csv=$(su_conf BANDWIDTH_CSV "$state_dir/metrics/bandwidth.csv")
[[ -n $interfaces_spec ]] || interfaces_spec=$(su_conf BANDWIDTH_INTERFACES "")
[[ -n $interval ]] || interval=$(su_conf BANDWIDTH_INTERVAL "5")
[[ -n $count ]] || count=$(su_conf BANDWIDTH_COUNT "1")

[[ $interval =~ ^[0-9]+([.][0-9]+)?$ ]] ||
    su_die_usage "--interval must be a number of seconds"
awk -v value="$interval" 'BEGIN { exit !(value > 0) }' ||
    su_die_usage "--interval must be greater than zero"
su_require_uint "--count" "$count"
su_require_cmd awk date mkdir sleep uname
[[ -r /proc/net/dev ]] || su_die "/proc/net/dev is not readable"

declare -A selected=()
if [[ -n $interfaces_spec ]]; then
    IFS=', ' read -r -a selected_list <<<"$interfaces_spec"
    for interface in "${selected_list[@]}"; do
        selected["$interface"]=1
    done
fi

host=$(uname -n)
header="timestamp,host,interface,rx_bytes,tx_bytes,rx_bytes_per_sec,tx_bytes_per_sec"

write_row() {
    local row=$1
    if ((to_stdout || SU_DRY_RUN)); then
        printf '%s\n' "$row"
        return
    fi
    mkdir -p -- "$(dirname -- "$csv")"
    exec 9>>"$csv"
    if su_have_cmd flock; then
        flock 9
    fi
    if ((write_header)) && [[ ! -s $csv ]]; then
        printf '%s\n' "$header" >&9
    fi
    printf '%s\n' "$row" >&9
    exec 9>&-
}

declare -A first_rx=() first_tx=()
sample=0
while :; do
    sample=$((sample + 1))
    first_rx=()
    first_tx=()

    while read -r interface rx tx; do
        first_rx["$interface"]=$rx
        first_tx["$interface"]=$tx
    done < <(awk 'NR > 2 {
        interface = $1
        sub(/:$/, "", interface)
        print interface, $2, $10
    }' /proc/net/dev)

    start_ns=$(date +%s%N)
    sleep "$interval"
    end_ns=$(date +%s%N)
    elapsed=$(awk -v start="$start_ns" -v end="$end_ns" 'BEGIN { printf "%.3f", (end - start) / 1000000000 }')

    timestamp=$(su_timestamp)
    rows=()
    while read -r interface rx tx; do
        [[ -n ${first_rx[$interface]+x} ]] || continue
        if ((${#selected[@]})); then
            [[ -n ${selected[$interface]+x} ]] || continue
        elif [[ $interface == lo ]]; then
            continue
        fi

        delta_rx=$((rx - first_rx[$interface]))
        delta_tx=$((tx - first_tx[$interface]))
        if ((delta_rx < 0 || delta_tx < 0)); then
            su_warn "$interface counters went backwards; skipping"
            continue
        fi
        rates=$(awk -v drx="$delta_rx" -v dtx="$delta_tx" -v secs="$elapsed" 'BEGIN {
            if (secs <= 0) secs = 1
            printf "%.2f %.2f", drx / secs, dtx / secs
        }')
        read -r rx_rate tx_rate <<<"$rates"
        rows+=("$timestamp,$host,$interface,$rx,$tx,$rx_rate,$tx_rate")
    done < <(awk 'NR > 2 {
        interface = $1
        sub(/:$/, "", interface)
        print interface, $2, $10
    }' /proc/net/dev)

    if ((${#rows[@]} == 0)); then
        su_warn "no matching interfaces found"
    else
        if ((write_header && sample == 1 && (to_stdout || SU_DRY_RUN))); then
            printf '%s\n' "$header"
        fi
        for row in "${rows[@]}"; do
            write_row "$row"
        done
    fi

    su_debug "sample $sample written"
    ((count == 0 || sample < count)) || break
done
