#!/usr/bin/env bash
# Create a checksummed tarball of selected paths.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: snapshot [OPTIONS] [PATH...]

Creates a tarball of the given paths, writes a SHA-256 checksum and a small
manifest next to it, then prunes old snapshots. Absolute paths are stored in
the archive without their leading slash, so extracting it from / is explicit:

  tar -xzf snapshot.tar.gz -C /etc ...   # inspect first with tar -tzf

Options:
  --path PATH           Path to include; may be repeated (default: SNAPSHOT_PATHS or /etc)
  --output-dir DIR      Where to write snapshots (default: SNAPSHOT_DIR)
  --name NAME           Archive base name (default: snapshot-TIMESTAMP)
  --exclude PATTERN     tar exclude pattern; may be repeated (default: SNAPSHOT_EXCLUDES)
  --compression TYPE    gzip, zstd or none (default: SNAPSHOT_COMPRESSION or gzip)
  --keep N              Keep the N newest snapshots; 0 keeps all (default: SNAPSHOT_KEEP or 7)
  --one-file-system     Do not cross filesystem boundaries
  -c, --config FILE     Config file (default: etc/server-utils.conf)
  -n, --dry-run         Print the tar command without writing anything
  -v, --verbose         Verbose logging
  -q, --quiet           Only log warnings and errors
  -h, --help            Show this help

Paths with spaces are not supported. Run as root to read every file under /etc.

Exit codes: 0 success, 1 runtime error, 2 usage error.
EOF
}

path_args=()
exclude_args=()
output_dir=""
name=""
compression=""
keep=""
one_fs=0

while (($#)); do
    case $1 in
        --path)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--path needs a path"
            path_args+=("$2")
            shift
            ;;
        --output-dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--output-dir needs a path"
            output_dir=$2
            shift
            ;;
        --name)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--name needs a name"
            name=$2
            shift
            ;;
        --exclude)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--exclude needs a pattern"
            exclude_args+=("$2")
            shift
            ;;
        --compression)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--compression needs a type"
            compression=$2
            shift
            ;;
        --keep)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--keep needs a number"
            keep=$2
            shift
            ;;
        --one-file-system) one_fs=1 ;;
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
            path_args+=("$@")
            break
            ;;
        -*)
            su_die_usage "unknown option: $1"
            ;;
        *)
            path_args+=("$1")
            ;;
    esac
    shift
done

su_load_config "$SU_CONFIG"
state_dir=$(su_conf STATE_DIR "${XDG_STATE_HOME:-$HOME/.local/state}/server-utils")
[[ -n $output_dir ]] || output_dir=$(su_conf SNAPSHOT_DIR "$state_dir/snapshots")
[[ -n $name ]] || name="snapshot-$(su_date_stamp)"
[[ -n $compression ]] || compression=$(su_conf SNAPSHOT_COMPRESSION "gzip")
[[ -n $keep ]] || keep=$(su_conf SNAPSHOT_KEEP "7")
path_list=$(su_conf SNAPSHOT_PATHS "/etc")
exclude_list=$(su_conf SNAPSHOT_EXCLUDES "proc/* sys/* dev/* run/* */node_modules/* */.cache/*")

[[ $name =~ ^[A-Za-z0-9._-]+$ ]] || su_die_usage "--name may only contain letters, digits, dot, underscore and dash"
case $compression in
    gzip | zstd | none) ;;
    *) su_die_usage "--compression must be gzip, zstd or none" ;;
esac
su_require_uint "--keep" "$keep"
su_require_cmd awk chmod date find grep mkdir mv readlink rm sha256sum sort stat tar uname

paths=()
if ((${#path_args[@]})); then
    paths=("${path_args[@]}")
elif [[ -n $path_list ]]; then
    IFS=', ' read -r -a paths <<<"$path_list"
fi
((${#paths[@]})) || su_die "no paths given; use --path or SNAPSHOT_PATHS"

if ((${#exclude_args[@]} == 0)) && [[ -n $exclude_list ]]; then
    IFS=', ' read -r -a exclude_args <<<"$exclude_list"
fi

tar_paths=()
for path in "${paths[@]}"; do
    [[ -e $path ]] || su_die "path does not exist: $path"
    if [[ -r $path ]]; then
        :
    else
        su_warn "cannot read $path without more privileges"
    fi
    abs=$(readlink -f -- "$path")
    tar_paths+=("${abs#/}")
done

case $compression in
    gzip)
        extension="tar.gz"
        compress_arg="-z"
        ;;
    zstd)
        extension="tar.zst"
        compress_arg="--zstd"
        if ! su_have_cmd zstd; then
            su_die "zstd is not installed"
        fi
        if ! tar --help 2>/dev/null | grep -q -- '--zstd'; then
            su_die "this tar does not support --zstd"
        fi
        ;;
    none)
        extension="tar"
        compress_arg=""
        ;;
esac

archive="$output_dir/$name.$extension"
counter=1
while [[ -e $archive ]]; do
    archive="$output_dir/$name-$counter.$extension"
    counter=$((counter + 1))
done

tar_args=(--create --file "$archive" --warning=no-file-changed)
[[ -n $compress_arg ]] && tar_args+=("$compress_arg")
((one_fs)) && tar_args+=(--one-file-system)
for pattern in "${exclude_args[@]}"; do
    tar_args+=("--exclude=$pattern")
done
tar_args+=(-C / -- "${tar_paths[@]}")

if ((SU_DRY_RUN)); then
    printf '+ tar' >&2
    printf ' %q' "${tar_args[@]}" >&2
    printf '\n' >&2
    exit 0
fi

mkdir -p -- "$output_dir"
chmod 700 -- "$output_dir" 2>/dev/null || true
temp_archive="$output_dir/.$name.$$.tmp"
temp_args=("${tar_args[@]}")
for index in "${!temp_args[@]}"; do
    if [[ ${temp_args[index]} == "$archive" ]]; then
        temp_args[index]=$temp_archive
    fi
done

su_info "creating $archive"
tar_rc=0
tar "${temp_args[@]}" || tar_rc=$?
if ((tar_rc > 1)); then
    rm -f -- "$temp_archive"
    su_die "tar failed with exit code $tar_rc"
elif ((tar_rc == 1)); then
    su_warn "tar reported that some files changed while it ran; the archive is still usable"
fi

mv -f -- "$temp_archive" "$archive"
chmod 600 -- "$archive" 2>/dev/null || true

(
    cd -- "$output_dir"
    sha256sum -- "$(basename -- "$archive")" >"$(basename -- "$archive").sha256"
)
chmod 600 -- "$archive.sha256" 2>/dev/null || true

{
    printf 'created=%s\n' "$(su_timestamp)"
    printf 'host=%s\n' "$(uname -n)"
    printf 'archive=%s\n' "$(basename -- "$archive")"
    printf 'compression=%s\n' "$compression"
    printf 'paths=%s\n' "${paths[*]}"
    printf 'excludes=%s\n' "${exclude_args[*]}"
    printf 'one_file_system=%s\n' "$one_fs"
} >"$archive.manifest"
chmod 600 -- "$archive.manifest" 2>/dev/null || true

su_info "wrote $(su_human_bytes "$(stat -c %s -- "$archive")") to $archive"

if ((keep > 0)); then
    archived=()
    while IFS= read -r file; do
        [[ -f "$file.manifest" ]] && archived+=("$file")
    done < <(find "$output_dir" -maxdepth 1 -type f \
        \( -name '*.tar.gz' -o -name '*.tar.zst' -o -name '*.tar' \) \
        -printf '%T@ %p\n' | sort -rn | awk '{ sub(/^[^ ]+ /, ""); print }')

    if ((${#archived[@]} > keep)); then
        for old in "${archived[@]:keep}"; do
            su_info "pruning $old"
            rm -f -- "$old" "$old.sha256" "$old.manifest"
        done
    fi
fi
