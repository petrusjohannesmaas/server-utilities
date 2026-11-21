#!/usr/bin/env bash
# Back up, inspect and restore nftables or iptables rules.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: firewall-sync COMMAND [OPTIONS]

Commands:
  backup              Save the current ruleset
  list                List saved rulesets for this host
  show [FILE]         Print FILE, or the latest saved ruleset
  diff [FILE] [FILE]  Compare two rulesets; with one file, compare to latest
  restore FILE        Apply FILE to the running firewall

Options:
  --dir DIR           Backup directory (default: FIREWALL_DIR)
  --keep N            Keep the N newest backups; 0 keeps all (default: 20)
  --tool nft|iptables Back up with this tool instead of auto-detecting
  --flush             Flush all nftables rules before restore (destructive)
  -c, --config FILE   Config file (default: etc/server-utils.conf)
  -n, --dry-run       Print what would be done
  -y, --yes           Do not ask before restoring
  -v, --verbose       Print commands
  -q, --quiet         Only log warnings and errors
  -h, --help          Show this help

Restoring firewall rules over SSH can lock you out. Keep a working session open
and check the ruleset before applying it. nft restore appends rules unless
--flush is given; iptables-restore replaces the tables in the file.

Exit codes: 0 success, 1 runtime error, 2 usage error.
EOF
}

command_name=""
command_args=()
backup_dir=""
keep=""
tool=""
flush=0

while (($#)); do
    case $1 in
        --dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--dir needs a path"
            backup_dir=$2
            shift
            ;;
        --keep)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--keep needs a number"
            keep=$2
            shift
            ;;
        --tool)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--tool needs nft or iptables"
            tool=$2
            shift
            ;;
        --flush) flush=1 ;;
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
[[ -n $backup_dir ]] || backup_dir=$(su_conf FIREWALL_DIR "$state_dir/firewall")
[[ -n $keep ]] || keep=$(su_conf FIREWALL_KEEP "20")
[[ -n $tool ]] || tool=$(su_conf FIREWALL_TOOL "auto")
su_require_uint "--keep" "$keep"
[[ $tool == auto || $tool == nft || $tool == iptables ]] ||
    su_die_usage "--tool must be auto, nft or iptables"

host=$(uname -n)
host_dir="$backup_dir/$host"
latest="$host_dir/latest"

su_require_cmd awk basename cat find grep head readlink rm sed sort stat

detect_tool() {
    if [[ $tool != auto ]]; then
        printf '%s' "$tool"
        return
    fi
    if su_have_cmd nft; then
        printf 'nft'
    elif su_have_cmd iptables-save; then
        printf 'iptables'
    else
        su_die "neither nft nor iptables-save is installed"
    fi
}

detect_file_type() {
    local file=$1
    case $file in
        *.nft) printf 'nft'; return ;;
        *.iptables) printf 'iptables'; return ;;
    esac
    if head -n 20 -- "$file" | grep -qE '^[[:space:]]*(table[[:space:]]|flush[[:space:]]|add[[:space:]])'; then
        printf 'nft'
    elif head -n 20 -- "$file" | grep -qE '^\*[a-z]+'; then
        printf 'iptables'
    else
        return 1
    fi
}

prune_backups() {
    ((keep == 0)) && return 0
    local -a files=() old
    while IFS= read -r file; do
        [[ -n $file ]] && files+=("$file")
    done < <(find "$host_dir" -maxdepth 1 -type f \
        \( -name '*.nft' -o -name '*.iptables' \) -printf '%T@ %p\n' |
        sort -rn | awk '{ sub(/^[^ ]+ /, ""); print }')

    ((${#files[@]} > keep)) || return 0
    for old in "${files[@]:keep}"; do
        su_debug "pruning $old"
        rm -f -- "$old"
    done
}

do_backup() {
    local selected file tmp
    selected=$(detect_tool)
    su_require_cmd head

    if [[ $selected == nft ]]; then
        su_require_cmd nft
    else
        su_require_cmd iptables-save
    fi

    mkdir -p -- "$host_dir"
    chmod 700 -- "$backup_dir" "$host_dir" 2>/dev/null || true
    stamp=$(su_date_stamp)
    file="$host_dir/$stamp.${selected}"
    suffix=1
    while [[ -e $file ]]; do
        file="$host_dir/$stamp-$suffix.${selected}"
        suffix=$((suffix + 1))
    done

    if ((SU_DRY_RUN)); then
        if [[ $selected == nft ]]; then
            printf '+ nft list ruleset > %q\n' "$file"
        else
            printf '+ iptables-save > %q\n' "$file"
        fi
        return 0
    fi

    tmp="$host_dir/.backup.$$"
    (
        umask 077
        if [[ $selected == nft ]]; then
            nft list ruleset >"$tmp"
        else
            iptables-save >"$tmp"
        fi
    ) || {
        rm -f -- "$tmp"
        su_die "failed to read the firewall rules; run this as root"
    }

    mv -f -- "$tmp" "$file"
    chmod 600 -- "$file" 2>/dev/null || true
    ln -sfn -- "$(basename -- "$file")" "$latest"
    prune_backups
    printf '%s\n' "$file"
    su_info "saved $file"
}

do_list() {
    [[ -d $host_dir ]] || {
        su_info "no backups in $host_dir"
        return 0
    }
    printf '%-20s %10s  %s\n' "SAVED (UTC)" "SIZE" "FILE"
    local file name
    while IFS= read -r file; do
        name=$(basename -- "$file")
        printf '%-20s %10s  %s\n' \
            "${name%%.*}" "$(su_human_bytes "$(stat -c %s -- "$file")")" "$name"
    done < <(find "$host_dir" -maxdepth 1 -type f \
        \( -name '*.nft' -o -name '*.iptables' \) | sort -r)
}

resolve_file() {
    local file=${1:-}
    if [[ -z $file ]]; then
        [[ -e $latest ]] || su_die "no backup file given and no latest backup in $host_dir"
        file=$(readlink -f -- "$latest")
    fi
    [[ -f $file ]] || su_die "file not found: $file"
    printf '%s' "$file"
}

do_show() {
    local file
    file=$(resolve_file "${command_args[0]:-}") || exit 1
    cat -- "$file"
}

do_diff() {
    su_require_cmd diff
    local left right
    if ((${#command_args[@]} >= 2)); then
        left=${command_args[0]}
        right=${command_args[1]}
    elif ((${#command_args[@]} == 1)); then
        left=$(resolve_file "") || exit 1
        right=${command_args[0]}
    else
        su_die_usage "diff needs one or two files"
    fi
    [[ -f $left ]] || su_die "file not found: $left"
    [[ -f $right ]] || su_die "file not found: $right"
    diff -u -- "$left" "$right" || true
}

do_restore() {
    local file type
    ((${#command_args[@]} == 1)) || su_die_usage "restore needs exactly one file"
    file=$(resolve_file "${command_args[0]}") || exit 1
    type=$(detect_file_type "$file") || su_die "cannot tell whether $file is nft or iptables rules"

    su_require_root
    if ! su_confirm "Apply $file to the running firewall?"; then
        su_die "restore cancelled"
    fi

    if [[ $type == nft ]]; then
        su_require_cmd nft
        if ((flush)); then
            su_run nft flush ruleset
        fi
        su_run nft -f "$file"
    else
        su_require_cmd iptables-restore
        if ((SU_DRY_RUN)); then
            printf '+ iptables-restore < %q\n' "$file"
        else
            iptables-restore <"$file"
        fi
    fi
    su_info "restored firewall rules from $file"
}

case $command_name in
    backup) ((${#command_args[@]} == 0)) || su_die_usage "backup takes no arguments"; do_backup ;;
    list) ((${#command_args[@]} == 0)) || su_die_usage "list takes no arguments"; do_list ;;
    show) ((${#command_args[@]} <= 1)) || su_die_usage "show takes at most one file"; do_show ;;
    diff) do_diff ;;
    restore) do_restore ;;
    *)
        su_die_usage "unknown command: $command_name"
        ;;
esac
