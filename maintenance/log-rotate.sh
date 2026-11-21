#!/usr/bin/env bash
# Compress old logs and delete logs that are past their retention.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: log-rotate [OPTIONS] [DIR...]

Compresses log files older than --compress-after days, then deletes compressed
logs older than --delete-after days. Use --yes for unattended deletion.

Options:
  --dir DIR               Directory to scan; may be repeated (default: LOG_ROTATE_PATHS)
  --pattern GLOB          Log file pattern; may be repeated
                          (default: *.log, *.log.[0-9]*, syslog, messages, secure, auth.log)
  --compress-after DAYS   Compress files older than DAYS (default: 2)
  --delete-after DAYS     Delete .gz files older than DAYS; 0 disables (default: 30)
  -c, --config FILE       Config file (default: etc/server-utils.conf)
  -n, --dry-run           Print what would happen without changing files
  -y, --yes               Do not ask before deleting
  -v, --verbose           Print every file processed
  -q, --quiet             Only log warnings and errors
  -h, --help              Show this help

Files currently open according to lsof are skipped, when lsof is installed.
Compression runs before deletion, and gzip keeps the original file's mtime, so
a very old log can be compressed and deleted in the same run.

Exit codes: 0 success, 1 one or more files could not be processed, 2 usage error.
EOF
}

dir_args=()
pattern_args=()
compress_days=""
delete_days=""

while (($#)); do
    case $1 in
        --dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--dir needs a path"
            dir_args+=("$2")
            shift
            ;;
        --pattern)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--pattern needs a glob"
            pattern_args+=("$2")
            shift
            ;;
        --compress-after)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--compress-after needs a number"
            compress_days=$2
            shift
            ;;
        --delete-after)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--delete-after needs a number"
            delete_days=$2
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
            dir_args+=("$@")
            break
            ;;
        -*)
            su_die_usage "unknown option: $1"
            ;;
        *)
            dir_args+=("$1")
            ;;
    esac
    shift
done

su_load_config "$SU_CONFIG"
[[ -n $compress_days ]] || compress_days=$(su_conf LOG_ROTATE_COMPRESS_AFTER_DAYS "2")
[[ -n $delete_days ]] || delete_days=$(su_conf LOG_ROTATE_DELETE_AFTER_DAYS "30")
dir_list=$(su_conf LOG_ROTATE_PATHS "")
pattern_list=$(su_conf LOG_ROTATE_PATTERNS "*.log *.log.[0-9]* syslog messages secure auth.log")

su_require_uint "--compress-after" "$compress_days"
su_require_uint "--delete-after" "$delete_days"
su_require_cmd awk find gzip rm stat

if ((${#dir_args[@]} == 0)) && [[ -n $dir_list ]]; then
    IFS=', ' read -r -a dir_args <<<"$dir_list"
fi
((${#dir_args[@]})) || su_die "no directories given; use --dir or LOG_ROTATE_PATHS"

if ((${#pattern_args[@]} == 0)); then
    IFS=', ' read -r -a pattern_args <<<"$pattern_list"
fi
((${#pattern_args[@]})) || su_die "no patterns configured"

compressed=0
compressed_bytes=0
skipped=0
errors=0
file_count=0

for dir in "${dir_args[@]}"; do
    [[ -d $dir ]] || {
        su_warn "directory does not exist: $dir"
        continue
    }

    find_args=("$dir" -xdev -type f -mtime +"$compress_days" ! -name '*.gz' \()
    first=1
    for pattern in "${pattern_args[@]}"; do
        ((first)) || find_args+=(-o)
        find_args+=(-name "$pattern")
        first=0
    done
    find_args+=(\))

    while IFS= read -r -d '' file; do
        file_count=$((file_count + 1))
        if su_have_cmd lsof && lsof -- "$file" >/dev/null 2>&1; then
            su_warn "$file is open, skipping"
            skipped=$((skipped + 1))
            continue
        fi
        if [[ -e "$file.gz" ]]; then
            su_warn "$file.gz already exists, skipping $file"
            skipped=$((skipped + 1))
            continue
        fi

        size=$(stat -c %s -- "$file" 2>/dev/null || echo 0)
        if ((SU_DRY_RUN)); then
            printf 'would compress %s\n' "$file"
            compressed=$((compressed + 1))
            compressed_bytes=$((compressed_bytes + size))
            continue
        fi

        su_debug "compressing $file"
        if gzip -9 -- "$file"; then
            compressed=$((compressed + 1))
            compressed_bytes=$((compressed_bytes + size))
        else
            su_error "failed to compress $file"
            errors=$((errors + 1))
        fi
    done < <(find "${find_args[@]}" -print0 2>/dev/null)
done

su_info "compressed $compressed file(s), saving $(su_human_bytes "$compressed_bytes")"
((skipped == 0)) || su_warn "skipped $skipped file(s)"
((errors == 0)) || su_warn "$errors file(s) could not be compressed"

if ((delete_days == 0)); then
    su_info "deletion is disabled"
    ((errors == 0)) || exit 1
    exit 0
fi

deletable=()
for dir in "${dir_args[@]}"; do
    [[ -d $dir ]] || continue
    find_args=("$dir" -xdev -type f -mtime +"$delete_days" \()
    first=1
    for pattern in "${pattern_args[@]}"; do
        ((first)) || find_args+=(-o)
        find_args+=(-name "${pattern}.gz")
        first=0
    done
    find_args+=(\))
    while IFS= read -r -d '' file; do
        deletable+=("$file")
    done < <(find "${find_args[@]}" -print0 2>/dev/null)
done

if ((${#deletable[@]} == 0)); then
    su_info "no compressed logs are older than $delete_days days"
    ((errors == 0)) || exit 1
    exit 0
fi

delete_bytes=0
for file in "${deletable[@]}"; do
    delete_bytes=$((delete_bytes + $(stat -c %s -- "$file" 2>/dev/null || echo 0)))
done

su_info "${#deletable[@]} compressed file(s), $(su_human_bytes "$delete_bytes"), are past retention"
if ((SU_DRY_RUN)); then
    for file in "${deletable[@]}"; do
        printf 'would delete %s\n' "$file"
    done
elif su_confirm "Delete ${#deletable[@]} file(s)?"; then
    delete_errors=0
    for file in "${deletable[@]}"; do
        su_debug "deleting $file"
        rm -f -- "$file" || delete_errors=$((delete_errors + 1))
    done
    errors=$((errors + delete_errors))
    su_info "deleted $(( ${#deletable[@]} - delete_errors )) file(s)"
else
    su_info "deletion skipped; use --yes to allow it"
fi

((errors == 0)) || exit 1
