#!/usr/bin/env bash
# Print a one-off report of CPU, memory, disk and top processes.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: server-stats [OPTIONS]

Prints a snapshot of CPU, memory, swap, disk and the top five processes by CPU
and memory. For a CSV history, use resource-monitor instead.

Options:
  -h, --help  Show this help
EOF
}

while (($#)); do
    case $1 in
        -h | --help)
            usage
            exit 0
            ;;
        *)
            su_die_usage "unknown option: $1"
            ;;
    esac
done

su_require_cmd awk df ps

read_cpu() {
    awk '/^cpu / {
        total = 0
        for (i = 2; i <= NF; i++) total += $i
        idle = $5 + $6
        print total, idle
        exit
    }' /proc/stat
}

read -r total1 idle1 <<<"$(read_cpu)"
sleep 1
read -r total2 idle2 <<<"$(read_cpu)"
cpu_pct=$(awk -v t1="$total1" -v i1="$idle1" -v t2="$total2" -v i2="$idle2" 'BEGIN {
    dt = t2 - t1
    di = i2 - i1
    if (dt <= 0) print "0.0"
    else printf "%.1f", (dt - di) * 100 / dt
}')

read -r mem_total mem_used mem_avail swap_total swap_used <<<"$(awk '
    /^MemTotal:/     { mem_total = $2 }
    /^MemAvailable:/ { mem_avail = $2 }
    /^SwapTotal:/    { swap_total = $2 }
    /^SwapFree:/     { swap_free = $2 }
    END {
        printf "%.1f %.1f %.1f %.1f %.1f\n",
            mem_total / 1048576, (mem_total - mem_avail) / 1048576,
            mem_avail / 1048576, swap_total / 1048576,
            (swap_total - swap_free) / 1048576
    }' /proc/meminfo)"
mem_pct=$(awk -v used="$mem_used" -v total="$mem_total" 'BEGIN {
    if (total > 0) printf "%.1f", used * 100 / total
    else print "0.0"
}')
swap_pct=$(awk -v used="$swap_used" -v total="$swap_total" 'BEGIN {
    if (total > 0) printf "%.1f", used * 100 / total
    else print "0.0"
}')

disk_line=$(df -P -B1 \
    -x tmpfs -x devtmpfs -x squashfs \
    -x proc -x sysfs -x cgroup -x cgroup2 -x nsfs -x ramfs -x autofs \
    2>/dev/null | awk 'NR > 1 {
        size += $2
        used += $3
        avail += $4
    } END { print size, used, avail }')
read -r disk_total disk_used disk_avail <<<"$disk_line"
disk_pct=$(awk -v used="$disk_used" -v total="$disk_total" 'BEGIN {
    if (total > 0) printf "%.1f", used * 100 / total
    else print "0.0"
}')

echo "Server stats:"
echo "---"
echo "Total CPU Usage: $cpu_pct %"
echo "---"
echo "Total Memory: $mem_total GiB"
echo "Used Memory: $mem_used GiB ($mem_pct %)"
echo "Free Memory: $mem_avail GiB"
echo "---"
echo "Total Swap: $swap_total GiB"
echo "Used Swap: $swap_used GiB ($swap_pct %)"
echo "---"
echo "Total Disk Space: $(su_human_bytes "$disk_total")"
echo "Used Disk Space: $(su_human_bytes "$disk_used") ($disk_pct %)"
echo "Free Disk Space: $(su_human_bytes "$disk_avail")"
echo "---"
echo "Top 5 Processes by CPU Usage:"
ps -eo comm,%cpu --sort=-%cpu | head -6 | tail -5
echo "---"
echo "Top 5 Processes by Memory Usage:"
ps -eo pid,comm,%mem --sort=-%mem | head -6 | tail -5
