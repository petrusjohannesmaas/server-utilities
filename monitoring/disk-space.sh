#!/usr/bin/env bash
# Warn when filesystems pass usage thresholds and optionally clean old files.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: disk-space [OPTIONS] [MOUNT...]

Prints disk usage for all local filesystems, or only for the given mounts.
Exits 3 when a filesystem reaches the warning threshold and 4 when it reaches
the critical threshold.

Options:
  --mount PATH          Check PATH; may be repeated
  --warn PERCENT        Warning threshold (default: DISK_WARN_PERCENT or 80)
  --critical PERCENT    Critical threshold (default: DISK_CRITICAL_PERCENT or 90)
  --cleanup             Delete old log and temp files while a threshold is crossed
  --cleanup-dir DIR     Directory to clean; may be repeated (default: DISK_CLEANUP_DIRS)
  --cleanup-age DAYS    Only delete files older than DAYS (default: DISK_CLEANUP_AGE_DAYS or 14)
  -c, --config FILE     Config file (default: etc/server-utils.conf)
  -n, --dry-run         Print what would be deleted
  -y, --yes             Do not ask before deleting files
  -v, --verbose         Print each deleted file
  -q, --quiet           Only print the report and errors
  -h, --help            Show this help

Cleanup only considers regular files named *.log, *.log.*, *.gz, *.old or *.tmp.
It runs after the report, and only when at least one filesystem is at or above
the warning threshold.

Exit codes: 0 healthy, 1 cleanup error, 2 usage error, 3 warning, 4 critical.
EOF
}

warn_pct=""
critical_pct=""
cleanup=0
cleanup_dirs=()
cleanup_age=""
mount_args=()

while (($#)); do
    case $1 in
        --mount)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--mount needs a path"
            mount_args+=("$2")
            shift
            ;;
        --warn)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--warn needs a percentage"
            warn_pct=$2
            shift
            ;;
        --critical)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--critical needs a percentage"
            critical_pct=$2
            shift
            ;;
        --cleanup) cleanup=1 ;;
        --cleanup-dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--cleanup-dir needs a path"
            cleanup_dirs+=("$2")
            shift
            ;;
        --cleanup-age)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--cleanup-age needs a number of days"
            cleanup_age=$2
            shift
            ;;
        -c | --config)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--config needs a file"
            SU_CONFIG=$2
            shift
            ;;
        -n | --dry-run) SU_DRY_RUN=1 ;;
        -y | --yes) SU_ASSUME_YES=1 ;;
        -v | --verbose) SU_VERBOSE=1 ;;
        -q | --quiet) SU_QUIET=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        --)
            shift
            mount_args+=("$@")
            break
            ;;
        -*)
            su_die_usage "unknown option: $1"
            ;;
        *)
            mount_args+=("$1")
            ;;
    esac
    shift
done

su_load_config "$SU_CONFIG"
[[ -n $warn_pct ]] || warn_pct=$(su_conf DISK_WARN_PERCENT "80")
[[ -n $critical_pct ]] || critical_pct=$(su_conf DISK_CRITICAL_PERCENT "90")
[[ -n $cleanup_age ]] || cleanup_age=$(su_conf DISK_CLEANUP_AGE_DAYS "14")

su_require_uint "--warn" "$warn_pct"
su_require_uint "--critical" "$critical_pct"
su_require_uint "--cleanup-age" "$cleanup_age"
((warn_pct <= 100 && critical_pct <= 100)) || su_die_usage "thresholds must be 0-100"
((warn_pct < critical_pct)) || su_die_usage "--warn must be lower than --critical"

if ((${#cleanup_dirs[@]} == 0)); then
    cleanup_list=$(su_conf DISK_CLEANUP_DIRS "")
    if [[ -n $cleanup_list ]]; then
        IFS=', ' read -r -a cleanup_dirs <<<"$cleanup_list"
    fi
fi

su_require_cmd awk df find rm stat

printf '%-28s %10s %10s %10s %6s %-8s %s\n' \
    "FILESYSTEM" "SIZE" "USED" "AVAIL" "USE" "STATUS" "MOUNT"

severity=0
report_line() {
    local fs=$1 size=$2 used=$3 avail=$4 pct=$5 mount=$6 status
    if ((pct >= critical_pct)); then
        status="CRITICAL"
        ((severity < 4)) && severity=4
    elif ((pct >= warn_pct)); then
        status="WARNING"
        ((severity < 3)) && severity=3
    else
        status="OK"
    fi
    printf '%-28s %10s %10s %10s %5s%% %-8s %s\n' \
        "$fs" "$(su_human_bytes "$size")" "$(su_human_bytes "$used")" \
        "$(su_human_bytes "$avail")" "$pct" "$status" "$mount"
}

if ((${#mount_args[@]})); then
    for mount in "${mount_args[@]}"; do
        line=$(df -P -B1 -- "$mount" 2>/dev/null | awk 'NR == 2') || true
        if [[ -z $line ]]; then
            su_warn "cannot read disk usage for $mount"
            continue
        fi
        read -r fs size used avail pct mount_point <<<"$line"
        report_line "$fs" "$size" "$used" "$avail" "${pct%\%}" "$mount_point"
    done
else
    while IFS= read -r line; do
        read -r fs size used avail pct mount_point <<<"$line"
        report_line "$fs" "$size" "$used" "$avail" "${pct%\%}" "$mount_point"
    done < <(df -P -B1 \
        -x tmpfs -x devtmpfs -x squashfs \
        -x proc -x sysfs -x cgroup -x cgroup2 -x nsfs -x ramfs -x autofs \
        2>/dev/null | awk 'NR > 1')
fi

if ((severity == 4)); then
    su_error "disk usage is critical"
elif ((severity == 3)); then
    su_warn "disk usage is above the warning threshold"
elif ((severity == 0)); then
    su_info "disk usage is healthy"
fi

if ((cleanup && severity >= 3)); then
    if ((${#cleanup_dirs[@]} == 0)); then
        su_warn "cleanup requested but no directories are configured; set DISK_CLEANUP_DIRS or use --cleanup-dir"
        exit "$severity"
    fi

    su_info "looking for files older than $cleanup_age days"
    candidates=()
    for dir in "${cleanup_dirs[@]}"; do
        if [[ ! -d $dir ]]; then
            su_warn "cleanup directory does not exist: $dir"
            continue
        fi
        while IFS= read -r -d '' file; do
            candidates+=("$file")
        done < <(find "$dir" -xdev -type f -mtime +"$cleanup_age" \
            \( -name '*.log' -o -name '*.log.*' -o -name '*.gz' \
            -o -name '*.old' -o -name '*.tmp' \) -print0 2>/dev/null)
    done

    if ((${#candidates[@]} == 0)); then
        su_info "no cleanup candidates found"
    else
        total=0
        for file in "${candidates[@]}"; do
            size=$(stat -c %s -- "$file" 2>/dev/null || echo 0)
            total=$((total + size))
        done
        su_info "${#candidates[@]} file(s), $(su_human_bytes "$total"), can be deleted"
        if ((SU_DRY_RUN)); then
            for file in "${candidates[@]}"; do
                printf 'would delete %s\n' "$file"
            done
        elif su_confirm "Delete ${#candidates[@]} file(s)?"; then
            errors=0
            for file in "${candidates[@]}"; do
                su_debug "deleting $file"
                rm -f -- "$file" || errors=$((errors + 1))
            done
            su_info "deleted $(( ${#candidates[@]} - errors )) file(s)"
            ((errors == 0)) || exit 1
        else
            su_info "cleanup skipped"
        fi
    fi
fi

exit "$severity"
