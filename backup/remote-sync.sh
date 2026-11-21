#!/usr/bin/env bash
# Encrypt an archive and upload it with rsync or rclone.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: remote-sync --source PATH --remote DEST [OPTIONS]

Creates a tar.gz of PATH, encrypts it with AES-256 (PBKDF2), checks that it can
be decrypted, and uploads the archive and its .sha256 file. The remote path is
treated as a directory and must already exist.

Options:
  --source PATH           File or directory to archive (required)
  --remote DEST           rsync: user@host:/path/   rclone: remote:path/
  --backend rsync|rclone  Upload tool (default: BACKUP_BACKEND or rsync)
  --name NAME             Archive base name (default: source basename)
  --passphrase-file FILE  File whose first line is the passphrase
  --work-dir DIR          Local archive directory (default: BACKUP_WORK_DIR)
  --keep-local            Keep the local archive and prune to BACKUP_LOCAL_KEEP
  --no-verify             Skip the local decrypt-and-list check
  -c, --config FILE       Config file (default: etc/server-utils.conf)
  -n, --dry-run           Print the commands without creating or uploading anything
  -v, --verbose           Verbose logging
  -q, --quiet             Only log warnings and errors
  -h, --help              Show this help

The passphrase comes from --passphrase-file, BACKUP_PASSPHRASE_FILE,
SERVER_UTILS_BACKUP_PASSPHRASE_FILE, the SERVER_UTILS_BACKUP_PASSPHRASE
environment variable, or an interactive prompt, in that order.

Exit codes: 0 success, 1 runtime error, 2 usage error.
EOF
}

source_path=""
remote=""
backend=""
name=""
passphrase_file=""
work_dir=""
keep_local=0
verify=1

while (($#)); do
    case $1 in
        --source)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--source needs a path"
            source_path=$2
            shift
            ;;
        --remote)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--remote needs a destination"
            remote=$2
            shift
            ;;
        --backend)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--backend needs rsync or rclone"
            backend=$2
            shift
            ;;
        --name)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--name needs a name"
            name=$2
            shift
            ;;
        --passphrase-file)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--passphrase-file needs a file"
            passphrase_file=$2
            shift
            ;;
        --work-dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--work-dir needs a path"
            work_dir=$2
            shift
            ;;
        --keep-local) keep_local=1 ;;
        --no-verify) verify=0 ;;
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
[[ -n $backend ]] || backend=$(su_conf BACKUP_BACKEND "rsync")
[[ -n $work_dir ]] || work_dir=$(su_conf BACKUP_WORK_DIR "$state_dir/backups/staging")
[[ -n $passphrase_file ]] || passphrase_file=${SERVER_UTILS_BACKUP_PASSPHRASE_FILE:-$(su_conf BACKUP_PASSPHRASE_FILE "")}
local_keep=$(su_conf BACKUP_LOCAL_KEEP "5")
ssh_options_string=$(su_conf BACKUP_SSH_OPTIONS "-o BatchMode=yes")

[[ $backend == rsync || $backend == rclone ]] ||
    su_die_usage "--backend must be rsync or rclone"
su_require_uint "BACKUP_LOCAL_KEEP" "$local_keep"
[[ -n $source_path ]] || su_die_usage "--source is required"
[[ -e $source_path ]] || su_die "source does not exist: $source_path"
[[ -n $remote ]] || su_die_usage "--remote is required"
source_path=$(readlink -f -- "$source_path")
[[ -n $name ]] || name=$(basename -- "$source_path")
[[ $name =~ ^[A-Za-z0-9._-]+$ ]] ||
    su_die_usage "--name may only contain letters, digits, dot, underscore and dash"
su_require_cmd awk basename chmod date dirname find mkdir mktemp mv openssl readlink rm sha256sum sort stat tar

case $backend in
    rsync)
        su_require_cmd rsync ssh
        [[ $remote == *:* ]] || su_die_usage "rsync remote must look like user@host:/path/"
        remote=${remote%/}/
        ;;
    rclone)
        su_require_cmd rclone
        [[ $remote == *:* ]] || su_die_usage "rclone remote must look like remote:path/"
        remote=${remote%/}/
        ;;
esac

timestamp=$(su_date_stamp)
archive="$work_dir/$name-$timestamp.tar.gz.enc"
if ((SU_DRY_RUN)); then
    printf '+ tar -C %q -czf - %q | openssl enc -aes-256-cbc -pbkdf2 -salt -pass file:%q -out %q\n' \
        "$(dirname -- "$source_path")" "$(basename -- "$source_path")" \
        "${passphrase_file:-<passphrase>}" "$archive"
    printf '+ %s %q %q\n' "$backend" "$archive" "$remote"
    printf '+ %s %q %q\n' "$backend" "$archive.sha256" "$remote"
    exit 0
fi

pass_tmp=""
cleanup() {
    local -a files=()
    [[ -n ${tmp_archive:-} ]] && files+=("$tmp_archive")
    [[ -n ${pass_tmp:-} ]] && files+=("$pass_tmp")
    ((${#files[@]})) && rm -f -- "${files[@]}"
    return 0
}
trap cleanup EXIT

if [[ -n $passphrase_file ]]; then
    [[ -r $passphrase_file ]] || su_die "cannot read passphrase file: $passphrase_file"
    [[ -s $passphrase_file ]] || su_die "passphrase file is empty: $passphrase_file"
    mode=$(stat -c %a -- "$passphrase_file")
    if [[ ${mode: -2} != 00 ]]; then
        su_warn "passphrase file is readable by group or others (mode $mode)"
    fi
elif [[ -n ${SERVER_UTILS_BACKUP_PASSPHRASE:-} ]]; then
    su_warn "using SERVER_UTILS_BACKUP_PASSPHRASE from the environment; a passphrase file is safer"
    pass_tmp=$(mktemp)
    chmod 600 -- "$pass_tmp"
    printf '%s\n' "$SERVER_UTILS_BACKUP_PASSPHRASE" >"$pass_tmp"
    passphrase_file=$pass_tmp
elif [[ -t 0 ]]; then
    printf 'Passphrase: ' >&2
    read -r -s passphrase
    printf '\n' >&2
    [[ -n $passphrase ]] || su_die "empty passphrase"
    pass_tmp=$(mktemp)
    chmod 600 -- "$pass_tmp"
    printf '%s\n' "$passphrase" >"$pass_tmp"
    passphrase_file=$pass_tmp
else
    su_die "no passphrase; use --passphrase-file or BACKUP_PASSPHRASE_FILE"
fi

mkdir -p -- "$work_dir"
chmod 700 -- "$work_dir" 2>/dev/null || true
if [[ -e $archive ]]; then
    suffix=1
    while [[ -e "$work_dir/$name-$timestamp-$suffix.tar.gz.enc" ]]; do
        suffix=$((suffix + 1))
    done
    archive="$work_dir/$name-$timestamp-$suffix.tar.gz.enc"
fi

tmp_archive="$work_dir/.${name}.$$.tmp"
su_info "creating $archive"
if ! tar -C "$(dirname -- "$source_path")" -czf - "$(basename -- "$source_path")" |
    openssl enc -aes-256-cbc -pbkdf2 -salt -pass "file:$passphrase_file" -out "$tmp_archive"; then
    su_die "encryption failed"
fi
mv -- "$tmp_archive" "$archive"
chmod 600 -- "$archive" 2>/dev/null || true
(
    cd -- "$work_dir"
    sha256sum -- "$(basename -- "$archive")" >"$(basename -- "$archive").sha256"
)
chmod 600 -- "$archive.sha256" 2>/dev/null || true

if ((verify)); then
    su_info "verifying that the archive decrypts"
    if ! openssl enc -d -aes-256-cbc -pbkdf2 -pass "file:$passphrase_file" \
        -in "$archive" | tar -tzf - >/dev/null; then
        rm -f -- "$archive" "$archive.sha256"
        su_die "archive verification failed; upload cancelled"
    fi
fi

upload_file() {
    local file=$1
    local -a ssh_options=()
    local -a args=(-az --protect-args --partial)
    case $backend in
        rsync)
            read -r -a ssh_options <<<"$ssh_options_string"
            if ((${#ssh_options[@]})); then
                args+=(-e "ssh ${ssh_options[*]}")
            fi
            rsync "${args[@]}" -- "$file" "$remote"
            ;;
        rclone)
            rclone copyto "$file" "$remote$(basename -- "$file")"
            ;;
    esac
}

su_info "uploading to $remote"
if ! upload_file "$archive"; then
    su_error "upload failed; the archive is kept at $archive"
    exit 1
fi
if ! upload_file "$archive.sha256"; then
    su_error "archive uploaded but checksum upload failed; archive kept at $archive"
    exit 1
fi

su_info "uploaded $(basename -- "$archive")"
printf '%s\n' "$remote$(basename -- "$archive")"

if ((keep_local)); then
    if ((local_keep > 0)); then
        archived=()
        while IFS= read -r file; do
            archived+=("$file")
        done < <(find "$work_dir" -maxdepth 1 -type f -name '*.tar.gz.enc' \
            -printf '%T@ %p\n' | sort -rn | awk '{ sub(/^[^ ]+ /, ""); print }')
        if ((${#archived[@]} > local_keep)); then
            for old in "${archived[@]:local_keep}"; do
                su_debug "pruning $old"
                rm -f -- "$old" "$old.sha256"
            done
        fi
    fi
else
    rm -f -- "$archive" "$archive.sha256"
    su_info "removed the local archive; use --keep-local to keep it"
fi
