#!/usr/bin/env bash
# Delete old files from temp and cache directories.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: tmp-purge [OPTIONS] [DIR...]

Deletes regular files older than --days under each directory. Directories are
only removed with --dirs, and only when they are empty.

Options:
  --dir DIR          Directory to purge; may be repeated (default: TMP_PURGE_PATHS or /tmp)
  --days DAYS        Age in days (default: TMP_PURGE_AGE_DAYS or 7)
  --dirs             Also remove empty directories older than DAYS
  -c, --config FILE  Config file (default: etc/server-utils.conf)
  -n, --dry-run      Print what would be deleted
  -y, --yes          Do not ask before deleting
  -v, --verbose      Print every deleted path
  -q, --quiet        Only log warnings and errors
  -h, --help         Show this help

Exit codes: 0 success, 1 one or more paths could not be deleted, 2 usage error.
EOF
}

dir_args=()
days=""
remove_dirs=0

while (($#)); do
    case $1 in
        --dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--dir needs a path"
            dir_args+=("$2")
            shift
            ;;
        --days)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--days needs a number"
            days=$2
            shift
            ;;
        --dirs) remove_dirs=1 ;;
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
[[ -n $days ]] || days=$(su_conf TMP_PURGE_AGE_DAYS "7")
dir_list=$(su_conf TMP_PURGE_PATHS "/tmp")

su_require_uint "--days" "$days"
((days > 0)) || su_die_usage "--days must be greater than zero"
su_require_cmd awk find readlink rm rmdir stat

if ((${#dir_args[@]} == 0)) && [[ -n $dir_list ]]; then
    IFS=', ' read -r -a dir_args <<<"$dir_list"
fi
((${#dir_args[@]})) || su_die "no directories given; use --dir or TMP_PURGE_PATHS"

files=()
for dir in "${dir_args[@]}"; do
    [[ -d $dir ]] || {
        su_warn "directory does not exist: $dir"
        continue
    }
    absolute=$(readlink -f -- "$dir")
    [[ $absolute != / ]] || su_die "refusing to purge /"
    while IFS= read -r -d '' file; do
        files+=("$file")
    done < <(find "$absolute" -xdev -type f -mtime +"$days" -print0 2>/dev/null)
done

old_dirs=()
if ((remove_dirs)); then
    for dir in "${dir_args[@]}"; do
        [[ -d $dir ]] || continue
        absolute=$(readlink -f -- "$dir")
        while IFS= read -r -d '' subdir; do
            old_dirs+=("$subdir")
        done < <(find "$absolute" -xdev -depth -type d -empty -mtime +"$days" -print0 2>/dev/null)
    done
fi

total_bytes=0
for file in "${files[@]}"; do
    total_bytes=$((total_bytes + $(stat -c %s -- "$file" 2>/dev/null || echo 0)))
done

if ((${#files[@]} == 0 && ${#old_dirs[@]} == 0)); then
    su_info "nothing older than $days days"
    exit 0
fi

su_info "${#files[@]} file(s), $(su_human_bytes "$total_bytes"), ${#old_dirs[@]} empty director(ies) can be removed"
if ((SU_DRY_RUN)); then
    for file in "${files[@]}"; do
        printf 'would delete %s\n' "$file"
    done
    for dir in "${old_dirs[@]}"; do
        printf 'would remove directory %s\n' "$dir"
    done
    exit 0
fi

if ! su_confirm "Delete ${#files[@]} file(s) and ${#old_dirs[@]} director(ies)?"; then
    su_info "purge skipped; use --yes to allow it"
    exit 0
fi

file_errors=0
dir_errors=0
for file in "${files[@]}"; do
    su_debug "deleting $file"
    rm -f -- "$file" || {
        su_warn "could not delete $file"
        file_errors=$((file_errors + 1))
    }
done

for dir in "${old_dirs[@]}"; do
    su_debug "removing directory $dir"
    rmdir -- "$dir" 2>/dev/null || {
        su_warn "could not remove $dir"
        dir_errors=$((dir_errors + 1))
    }
done

su_info "deleted $(( ${#files[@]} - file_errors )) file(s), removed $(( ${#old_dirs[@]} - dir_errors )) director(ies)"
if ((file_errors + dir_errors > 0)); then
    su_error "$((file_errors + dir_errors)) path(s) could not be removed; run as root for files owned by other users"
    exit 1
fi
