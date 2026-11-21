#!/usr/bin/env bash
# Push local files to remote servers described in a manifest.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: config-sync [OPTIONS]

Reads a manifest with one sync entry per line:

  local/path | user@host | /remote/path

Blank lines and lines starting with # are ignored. Relative local paths are
resolved from the manifest's directory. A trailing slash on the local path
copies its contents; without one, rsync creates the directory on the remote.

Options:
  --manifest FILE     Manifest to use (default: SYNC_MANIFEST or etc/sync.conf)
  --host HOST         Only sync entries for this host
  --exclude FILE      Pass FILE to rsync as --exclude-from
  --delete            Delete remote files that no longer exist locally
  --base-dir DIR      Resolve relative local paths from DIR instead of the manifest directory
  -c, --config FILE   Config file (default: etc/server-utils.conf)
  -n, --dry-run       Run rsync with --dry-run; no files are changed
  -y, --yes           Do not ask before each entry
  -v, --verbose       Print rsync commands and itemised changes
  -q, --quiet         Only log warnings and errors
  -h, --help          Show this help

SSH uses SYNC_SSH_OPTIONS (default: -o BatchMode=yes). Requires rsync and ssh
on this machine, and a reachable rsync on each remote host.

Exit codes: 0 success, 1 one or more entries failed, 2 usage error.
EOF
}

manifest=""
host_filter=""
exclude_file=""
base_dir=""
delete_remote=0

while (($#)); do
    case $1 in
        --manifest)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--manifest needs a file"
            manifest=$2
            shift
            ;;
        --host)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--host needs a name"
            host_filter=$2
            shift
            ;;
        --exclude)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--exclude needs a file"
            exclude_file=$2
            shift
            ;;
        --delete) delete_remote=1 ;;
        --base-dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--base-dir needs a path"
            base_dir=$2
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
[[ -n $manifest ]] || manifest=$(su_conf SYNC_MANIFEST "$SU_ROOT/etc/sync.conf")
ssh_options_string=$(su_conf SYNC_SSH_OPTIONS "-o BatchMode=yes")

[[ -f $manifest ]] || su_die "manifest not found: $manifest"
[[ -n $base_dir ]] || base_dir=$(cd -- "$(dirname -- "$manifest")" && pwd)
[[ -d $base_dir ]] || su_die "base directory not found: $base_dir"
if [[ -n $exclude_file && ! -r $exclude_file ]]; then
    su_die "exclude file not readable: $exclude_file"
fi

su_require_cmd rsync ssh

read -r -a ssh_options <<<"$ssh_options_string"
rsync_args=(-azs --itemize-changes --human-readable)
((SU_DRY_RUN)) && rsync_args+=(--dry-run)
((delete_remote)) && rsync_args+=(--delete)
[[ -n $exclude_file ]] && rsync_args+=(--exclude-from="$exclude_file")
if ((${#ssh_options[@]})); then
    rsync_args+=(-e "ssh ${ssh_options[*]}")
fi

if ((delete_remote && !SU_DRY_RUN && !SU_ASSUME_YES)) && [[ ! -t 0 ]]; then
    su_die "no terminal for the --delete confirmation; use --yes"
fi
if ((delete_remote && !SU_DRY_RUN)); then
    su_confirm "Delete remote files that are missing locally?" ||
        su_die "sync cancelled"
fi
if ((!SU_ASSUME_YES && !SU_DRY_RUN)) && [[ ! -t 0 ]]; then
    su_die "no terminal for per-entry confirmation; use --yes"
fi

trim() {
    local value=$1
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    printf '%s' "$value"
}

entries=0
failed=0
line_number=0
while IFS= read -r line || [[ -n $line ]]; do
    line_number=$((line_number + 1))
    line=${line%$'\r'}
    line=$(trim "$line")
    [[ -z $line || $line == \#* ]] && continue

    IFS='|' read -r local_spec remote_host remote_path extra <<<"$line"
    if [[ -n ${extra:-} ]]; then
        su_warn "line $line_number has more than three fields, skipping"
        failed=$((failed + 1))
        continue
    fi
    local_spec=$(trim "${local_spec:-}")
    remote_host=$(trim "${remote_host:-}")
    remote_path=$(trim "${remote_path:-}")
    if [[ -z $local_spec || -z $remote_host || -z $remote_path ]]; then
        su_warn "line $line_number does not have three fields, skipping"
        failed=$((failed + 1))
        continue
    fi
    if [[ -n $host_filter && $remote_host != "$host_filter" ]]; then
        continue
    fi

    if [[ $local_spec == '~' ]]; then
        local_path=$HOME
    elif [[ ${local_spec:0:1} == '~' && ${local_spec:1:1} == '/' ]]; then
        local_path="$HOME/${local_spec:2}"
    else
        local_path=$local_spec
    fi
    if [[ $local_path != /* ]]; then
        local_path="$base_dir/$local_path"
    fi
    if [[ ! -e $local_path ]]; then
        su_error "local path does not exist: $local_path"
        failed=$((failed + 1))
        continue
    fi

    entries=$((entries + 1))
    su_info "$local_path -> $remote_host:$remote_path"
    if ! ((SU_DRY_RUN)) && ! su_confirm "Sync this entry?"; then
        su_warn "skipped $local_path"
        continue
    fi

    if ((SU_VERBOSE || SU_DRY_RUN)); then
        printf '+' >&2
        printf ' %q' rsync "${rsync_args[@]}" -- "$local_path" "$remote_host:$remote_path" >&2
        printf '\n' >&2
    fi

    if rsync "${rsync_args[@]}" -- "$local_path" "$remote_host:$remote_path"; then
        su_info "synced $local_path"
    else
        su_error "rsync failed for $local_path"
        failed=$((failed + 1))
    fi
done <"$manifest"

if ((entries == 0)); then
    su_warn "no entries matched"
fi
if ((failed > 0)); then
    su_error "$failed entr(y/ies) failed"
    exit 1
fi
su_info "sync complete"
