#!/usr/bin/env bash
# Log CPU, memory, swap and disk usage over time as CSV.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: resource-monitor [OPTIONS]

Append one CSV row per mount on each sample. Use it from cron for a one-off
sample, or run it continuously under systemd.

Options:
  --csv FILE          Write to FILE (default: MONITOR_CSV)
  --mount PATH        Monitor PATH; repeat for several mounts
  --interval SECONDS  Sampling window (default: MONITOR_INTERVAL or 5)
  --count N           Number of samples; 0 runs until interrupted (default: 1)
  --stdout            Write CSV to stdout instead of a file
  --no-header         Do not write the header row
  -c, --config FILE   Config file (default: etc/server-utils.conf)
  -n, --dry-run       Print the CSV that would be written
  -v, --verbose       Verbose logging
  -q, --quiet         Only log warnings and errors
  -h, --help          Show this help

Exit codes: 0 success, 1 runtime error, 2 usage error.
EOF
}

csv=""
interval=""
count=""
mount_args=()
to_stdout=0
write_header=1

while (($#)); do
    case $1 in
        --csv)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--csv needs a file"
            csv=$2
            shift
            ;;
        --mount)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--mount needs a path"
            mount_args+=("$2")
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
[[ -n $csv ]] || csv=$(su_conf MONITOR_CSV "$state_dir/metrics/resource-usage.csv")
[[ -n $interval ]] || interval=$(su_conf MONITOR_INTERVAL "5")
[[ -n $count ]] || count=$(su_conf MONITOR_COUNT "1")
mount_list=$(su_conf MONITOR_MOUNTS "/")

[[ $interval =~ ^[0-9]+([.][0-9]+)?$ ]] ||
    su_die_usage "--interval must be a number of seconds"
su_require_uint "--count" "$count"
su_require_cmd awk df date sleep uname

mounts=()
if ((${#mount_args[@]})); then
    mounts=("${mount_args[@]}")
elif [[ -n $mount_list ]]; then
    IFS=', ' read -r -a mounts <<<"$mount_list"
fi
((${#mounts[@]})) || su_die "no mounts configured; set MONITOR_MOUNTS or use --mount"

host=$(uname -n)
header="timestamp,host,load1,cpu_pct,mem_total_mib,mem_used_mib,mem_available_mib,mem_pct,swap_total_mib,swap_used_mib,swap_pct,mount,disk_total_gib,disk_used_gib,disk_available_gib,disk_pct"

read_cpu() {
    awk '/^cpu / {
        total = 0
        for (i = 2; i <= NF; i++) total += $i
        idle = $5 + $6
        print total, idle
        exit
    }' /proc/stat
}

read_memory() {
    awk '
        /^MemTotal:/     { mem_total = $2 }
        /^MemAvailable:/ { mem_avail = $2 }
        /^SwapTotal:/    { swap_total = $2 }
        /^SwapFree:/     { swap_free = $2 }
        END {
            mem_used = mem_total - mem_avail
            swap_used = swap_total - swap_free
            mem_pct = mem_total > 0 ? mem_used * 100 / mem_total : 0
            swap_pct = swap_total > 0 ? swap_used * 100 / swap_total : 0
            printf "%.2f %.2f %.2f %.2f %.2f %.2f %.2f\n",
                mem_total / 1024, mem_used / 1024, mem_avail / 1024, mem_pct,
                swap_total / 1024, swap_used / 1024, swap_pct
        }' /proc/meminfo
}

write_rows() {
    local line=$1
    if ((to_stdout || SU_DRY_RUN)); then
        printf '%s\n' "$line"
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
    printf '%s\n' "$line" >&9
    exec 9>&-
}

sample=0
while :; do
    sample=$((sample + 1))

    read -r total1 idle1 <<<"$(read_cpu)"
    sleep "$interval"
    read -r total2 idle2 <<<"$(read_cpu)"

    cpu_pct=$(awk -v t1="$total1" -v i1="$idle1" -v t2="$total2" -v i2="$idle2" 'BEGIN {
        dt = t2 - t1
        di = i2 - i1
        if (dt <= 0) printf "0.00"
        else printf "%.2f", (dt - di) * 100 / dt
    }')
    read -r load1 _ </proc/loadavg
    read -r mem_total mem_used mem_avail mem_pct swap_total swap_used swap_pct <<<"$(read_memory)"
    timestamp=$(su_timestamp)

    rows=()
    for mount in "${mounts[@]}"; do
        if ! disk=$(df -P -B1 -- "$mount" 2>/dev/null | awk 'NR == 2 { print $2, $3, $4, $5 }'); then
            su_warn "cannot read disk usage for $mount"
            continue
        fi
        if [[ -z $disk ]]; then
            su_warn "cannot read disk usage for $mount"
            continue
        fi
        read -r disk_total disk_used disk_avail disk_pct <<<"$disk"
        disk_pct=${disk_pct%\%}
        rows+=("$(awk -v ts="$timestamp" -v host="$host" -v load1="$load1" -v cpu="$cpu_pct" \
            -v mt="$mem_total" -v mu="$mem_used" -v ma="$mem_avail" -v mp="$mem_pct" \
            -v st="$swap_total" -v su="$swap_used" -v sp="$swap_pct" \
            -v mount="$mount" -v dt="$disk_total" -v du="$disk_used" -v da="$disk_avail" -v dp="$disk_pct" \
            'BEGIN {
                printf "%s,%s,%s,%s,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%s,%.2f,%.2f,%.2f,%s\n",
                    ts, host, load1, cpu, mt, mu, ma, mp, st, su, sp,
                    mount, dt / 1073741824, du / 1073741824, da / 1073741824, dp
            }')")
    done

    if ((${#rows[@]} == 0)); then
        su_error "no mount could be sampled"
        exit 1
    fi

    if ((write_header && sample == 1 && (to_stdout || SU_DRY_RUN))); then
        printf '%s\n' "$header"
    fi
    for row in "${rows[@]}"; do
        write_rows "$row"
    done

    su_debug "sample $sample written"

    ((count == 0 || sample < count)) || break
done
