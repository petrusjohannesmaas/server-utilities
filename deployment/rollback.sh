#!/usr/bin/env bash
# Keep previous versions of deployed files and directories.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: rollback COMMAND [OPTIONS]

Commands:
  save NAME PATH          Store a copy of PATH under NAME
  list [NAME]             List stored names, or versions of NAME
  show NAME [--version V] List the files in a stored version
  restore NAME            Restore the newest version, or use --version V
  prune NAME              Keep only the newest versions

Options:
  --version VERSION       Version timestamp, as shown by list (default: newest)
  --target PATH           Restore to PATH instead of the original source
  --no-save-current       Do not store the current target before restoring
  --dir DIR               Version store (default: ROLLBACK_DIR)
  --keep N                Versions to keep (default: ROLLBACK_KEEP or 5; 0 keeps all)
  -c, --config FILE       Config file (default: etc/server-utils.conf)
  -n, --dry-run           Print what would be done
  -y, --yes               Do not ask before restoring
  -v, --verbose           Verbose logging
  -q, --quiet             Only log warnings and errors
  -h, --help              Show this help

Versions are stored under:
  ROLLBACK_DIR/NAME/YYYYMMDDTHHMMSSZ/{payload,meta}

A directory restore uses rsync --delete, so files added after the saved version
are removed. save and restore never run without an explicit command.

Exit codes: 0 success, 1 runtime error, 2 usage error.
EOF
}

command_name=""
command_args=()
store_dir=""
keep=""
version=""
target=""
save_current=1

while (($#)); do
    case $1 in
        --dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--dir needs a path"
            store_dir=$2
            shift
            ;;
        --keep)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--keep needs a number"
            keep=$2
            shift
            ;;
        --version)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--version needs a timestamp"
            version=$2
            shift
            ;;
        --target)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--target needs a path"
            target=$2
            shift
            ;;
        --no-save-current) save_current=0 ;;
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
            command_args+=("$@")
            break
            ;;
        -*)
            su_die_usage "unknown option: $1"
            ;;
        *)
            if [[ -z $command_name ]]; then
                command_name=$1
            else
                command_args+=("$1")
            fi
            ;;
    esac
    shift
done

[[ -n $command_name ]] || su_die_usage "missing command; see --help"

su_load_config "$SU_CONFIG"
state_dir=$(su_conf STATE_DIR "${XDG_STATE_HOME:-$HOME/.local/state}/server-utils")
[[ -n $store_dir ]] || store_dir=$(su_conf ROLLBACK_DIR "$state_dir/rollback")
[[ -n $keep ]] || keep=$(su_conf ROLLBACK_KEEP "5")
su_require_uint "--keep" "$keep"
su_require_cmd awk basename chmod cp cut dirname du find head ls mkdir mv readlink rm sed sha256sum sort stat wc xargs

validate_name() {
    [[ $1 =~ ^[A-Za-z0-9._-]+$ ]] ||
        su_die_usage "name may only contain letters, digits, dot, underscore and dash: $1"
    [[ $1 != . && $1 != .. ]] || su_die_usage "invalid name: $1"
}

meta_value() {
    local file=$1 key=$2
    sed -n "s/^${key}=//p" "$file" | head -n 1
}

version_root() {
    printf '%s/%s' "$store_dir" "$1"
}

version_path() {
    printf '%s/%s' "$(version_root "$1")" "$2"
}

latest_version() {
    local name=$1 root
    root=$(version_root "$name")
    [[ -d $root ]] || return 1
    find "$root" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | tail -n 1
}

prune_name() {
    local name=$1 max=$2 root old
    ((max == 0)) && return 0
    root=$(version_root "$name")
    [[ -d $root ]] || return 0
    local removed=0
    while IFS= read -r old; do
        [[ -n $old ]] || continue
        su_debug "pruning $root/$old"
        rm -rf -- "${root:?}/${old:?}"
        removed=$((removed + 1))
    done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' |
        sort -r | tail -n +"$((max + 1))")
    ((removed == 0)) || su_info "pruned $removed old version(s) of $name"
}

save_version() {
    local name=$1 path=$2 max=$3
    local root absolute timestamp dir tmp kind sha file_count

    [[ -e $path ]] || su_die "path does not exist: $path"
    absolute=$(readlink -f -- "$path")
    root=$(version_root "$name")
    mkdir -p -- "$root"
    chmod 700 -- "$store_dir" "$root" 2>/dev/null || true

    timestamp=$(su_date_stamp)
    dir="$root/$timestamp"
    if [[ -e $dir ]]; then
        local suffix=1
        while [[ -e "$root/${timestamp}-$suffix" ]]; do
            suffix=$((suffix + 1))
        done
        dir="$root/${timestamp}-$suffix"
    fi
    tmp="$root/.${timestamp}.tmp.$$"

    mkdir -p -- "$tmp"
    if ! cp -a -- "$absolute" "$tmp/payload"; then
        rm -rf -- "$tmp"
        su_die "failed to copy $absolute"
    fi
    if [[ -d $absolute ]]; then
        kind="dir"
        sha=""
        file_count=$(find "$tmp/payload" -type f | wc -l)
    else
        kind="file"
        sha=$(sha256sum -- "$tmp/payload" | awk '{ print $1 }')
        file_count=1
    fi

    {
        printf 'name=%s\n' "$name"
        printf 'source=%s\n' "$absolute"
        printf 'kind=%s\n' "$kind"
        printf 'created=%s\n' "$(su_timestamp)"
        printf 'sha256=%s\n' "$sha"
        printf 'file_count=%s\n' "$file_count"
    } >"$tmp/meta"

    mv -- "$tmp" "$dir"
    chmod 700 -- "$dir" 2>/dev/null || true
    su_info "saved $absolute as $dir"
    printf '%s\n' "$dir"
    prune_name "$name" "$max"
}

do_save() {
    ((${#command_args[@]} == 2)) || su_die_usage "save needs NAME and PATH"
    local name=${command_args[0]} path=${command_args[1]}
    validate_name "$name"
    if ((SU_DRY_RUN)); then
        printf 'would save %s as %s/%s/<timestamp>\n' "$path" "$store_dir" "$name"
        return 0
    fi
    save_version "$name" "$path" "$keep"
}

do_list() {
    ((${#command_args[@]} <= 1)) || su_die_usage "list takes an optional name"
    local name=${command_args[0]:-} root dir meta
    if [[ -z $name ]]; then
        [[ -d $store_dir ]] || {
            su_info "no versions in $store_dir"
            return 0
        }
        printf '%-24s %8s  %s\n' "NAME" "VERSIONS" "LATEST"
        while IFS= read -r root; do
            name=$(basename -- "$root")
            printf '%-24s %8s  %s\n' "$name" \
                "$(find "$root" -mindepth 1 -maxdepth 1 -type d | wc -l)" \
                "$(latest_version "$name" || echo -)"
        done < <(find "$store_dir" -mindepth 1 -maxdepth 1 -type d | sort)
        return 0
    fi

    validate_name "$name"
    root=$(version_root "$name")
    [[ -d $root ]] || {
        su_info "no versions of $name in $root"
        return 0
    }
    printf '%-20s %-5s %10s  %s\n' "VERSION" "KIND" "SIZE" "SOURCE"
    while IFS= read -r dir; do
        meta="$dir/meta"
        printf '%-20s %-5s %10s  %s\n' \
            "$(basename -- "$dir")" \
            "$(meta_value "$meta" kind)" \
            "$(du -sh -- "$dir/payload" 2>/dev/null | cut -f1)" \
            "$(meta_value "$meta" source)"
    done < <(find "$root" -mindepth 1 -maxdepth 1 -type d | sort -r)
}

do_show() {
    ((${#command_args[@]} == 1)) || su_die_usage "show needs a name"
    local name=${command_args[0]} dir
    validate_name "$name"
    dir=$(resolve_version "$name" "$version") || exit 1
    if [[ -f $dir/payload ]]; then
        ls -l -- "$dir/payload"
    else
        find "$dir/payload" -maxdepth 2 -printf '%y %10s %p\n' | sort
    fi
}

resolve_version() {
    local name=$1 wanted=${2:-}
    local root dir
    root=$(version_root "$name")
    [[ -d $root ]] || su_die "no versions of $name in $root"
    if [[ -n $wanted ]]; then
        dir="$root/$wanted"
        [[ -d $dir ]] || su_die "version not found: $name $wanted"
        printf '%s' "$dir"
    else
        dir=$(latest_version "$name") || su_die "no versions of $name in $root"
        printf '%s' "$root/$dir"
    fi
}

do_restore() {
    ((${#command_args[@]} == 1)) || su_die_usage "restore needs a name"
    local name=${command_args[0]} dir kind source destination
    validate_name "$name"
    dir=$(resolve_version "$name" "$version") || exit 1

    source=$(meta_value "$dir/meta" source)
    kind=$(meta_value "$dir/meta" kind)
    destination=${target:-$source}
    [[ -n $destination ]] || su_die "no target path and no source in $dir/meta"
    [[ $destination != "/" ]] || su_die "refusing to restore over /"

    if ((!SU_DRY_RUN)); then
        if [[ -e $destination ]]; then
            [[ -w $destination ]] || su_die "target is not writable: $destination"
        else
            [[ -w $(dirname -- "$destination") ]] ||
                su_die "target directory is not writable: $(dirname -- "$destination")"
        fi
        su_confirm "Restore $name version $(basename -- "$dir") to $destination?" ||
            su_die "restore cancelled"
    fi

    su_info "restoring $(basename -- "$dir") to $destination"
    if ((save_current && !SU_DRY_RUN)) && [[ -e $destination ]]; then
        save_version "$name" "$destination" 0 >/dev/null
        su_info "saved the current target first"
    fi

    if [[ $kind == file ]]; then
        if [[ -d $destination ]]; then
            su_die "stored version is a file but the target is a directory: $destination"
        fi
        su_run mkdir -p -- "$(dirname -- "$destination")"
        su_run cp -a -- "$dir/payload" "$destination"
        if ((!SU_DRY_RUN)); then
            expected=$(meta_value "$dir/meta" sha256)
            actual=$(sha256sum -- "$destination" | awk '{ print $1 }')
            if [[ -n $expected && $expected != "$actual" ]]; then
                su_error "checksum mismatch after restore: $destination"
                exit 1
            fi
        fi
    elif [[ $kind == dir ]]; then
        if [[ -e $destination && ! -d $destination ]]; then
            su_die "stored version is a directory but the target is not: $destination"
        fi
        su_require_cmd rsync
        su_run mkdir -p -- "$destination"
        su_run rsync -a --delete -- "$dir/payload/" "$destination/"
    else
        su_die "unknown kind '$kind' in $dir/meta"
    fi

    su_info "restored $destination"
}

do_prune() {
    ((${#command_args[@]} == 1)) || su_die_usage "prune needs a name"
    local name=${command_args[0]}
    validate_name "$name"
    if ((SU_DRY_RUN)); then
        printf 'would keep the newest %s version(s) of %s\n' "$keep" "$name"
        return 0
    fi
    prune_name "$name" "$keep"
}

case $command_name in
    save) do_save ;;
    list) do_list ;;
    show) do_show ;;
    restore) do_restore ;;
    prune) do_prune ;;
    *)
        su_die_usage "unknown command: $command_name"
        ;;
esac
