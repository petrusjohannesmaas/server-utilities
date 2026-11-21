#!/usr/bin/env bash
# Verify that backups can be decrypted and extracted.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: verify-backup [OPTIONS] [FILE...]

Checks each backup's SHA-256 sidecar when present, decrypts it, lists the tar
contents and optionally extracts it. Nothing is written outside --restore-to or
a temporary directory.

Options:
  --file FILE             Backup to check; may be repeated
  --dir DIR               Check archives in DIR (default: BACKUP_VERIFY_DIR)
  --pattern GLOB          Archive pattern for --dir; may be repeated
  --passphrase-file FILE  File whose first line is the passphrase
  --restore-to DIR        Extract into DIR (it may not be /)
  --test-restore          Extract into a temporary directory and delete it
  -c, --config FILE       Config file (default: etc/server-utils.conf)
  -y, --yes               Allow extraction into a non-empty directory
  -v, --verbose           Verbose logging
  -q, --quiet             Only print results and errors
  -h, --help              Show this help

Supported files: *.tar.gz.enc, *.tar.gz, *.tgz, *.tar.zst and *.tar.
Passphrases are resolved the same way as remote-sync.

Exit codes: 0 all backups verified, 1 at least one failed, 2 usage error.
EOF
}

file_args=()
dir=""
pattern_args=()
passphrase_file=""
restore_to=""
test_restore=0

while (($#)); do
    case $1 in
        --file)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--file needs a path"
            file_args+=("$2")
            shift
            ;;
        --dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--dir needs a path"
            dir=$2
            shift
            ;;
        --pattern)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--pattern needs a glob"
            pattern_args+=("$2")
            shift
            ;;
        --passphrase-file)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--passphrase-file needs a file"
            passphrase_file=$2
            shift
            ;;
        --restore-to)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--restore-to needs a path"
            restore_to=$2
            shift
            ;;
        --test-restore) test_restore=1 ;;
        -c | --config)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--config needs a file"
            SU_CONFIG=$2
            shift
            ;;
        -y | --yes) SU_ASSUME_YES=1 ;;
        -v | --verbose) SU_VERBOSE=1 ;;
        -q | --quiet) SU_QUIET=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        --)
            shift
            file_args+=("$@")
            break
            ;;
        -*)
            su_die_usage "unknown option: $1"
            ;;
        *)
            file_args+=("$1")
            ;;
    esac
    shift
done

su_load_config "$SU_CONFIG"
[[ -n $dir ]] || dir=$(su_conf BACKUP_VERIFY_DIR "")
[[ -n $passphrase_file ]] || passphrase_file=${SERVER_UTILS_BACKUP_PASSPHRASE_FILE:-$(su_conf BACKUP_PASSPHRASE_FILE "")}

if ((${#pattern_args[@]} == 0)); then
    pattern_args=("*.tar.gz.enc" "*.tar.gz" "*.tgz" "*.tar.zst" "*.tar")
fi

if [[ -n $dir ]]; then
    [[ -d $dir ]] || su_die "backup directory not found: $dir"
    find_args=("$dir" -maxdepth 1 -type f \()
    first=1
    for pattern in "${pattern_args[@]}"; do
        ((first)) || find_args+=(-o)
        find_args+=(-name "$pattern")
        first=0
    done
    find_args+=(\))
    while IFS= read -r -d '' file; do
        file_args+=("$file")
    done < <(find "${find_args[@]}" -print0 2>/dev/null)
fi

((${#file_args[@]})) || su_die "no backups given; use --file, --dir or BACKUP_VERIFY_DIR"
su_require_cmd awk basename dirname find mkdir mktemp rm sha256sum stat tar wc

if [[ $restore_to == / ]]; then
    su_die "refusing to restore into /"
fi
if [[ -n $restore_to && -d $restore_to ]] &&
    [[ -n $(find "$restore_to" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then
    if ((!SU_ASSUME_YES)); then
        su_confirm "Extract into non-empty directory $restore_to?" ||
            su_die "restore cancelled"
    fi
fi

tmp_dir=$(mktemp -d)

pass_tmp=""
cleanup_pass() {
    [[ -n ${pass_tmp:-} ]] && rm -f -- "$pass_tmp"
    return 0
}
trap 'cleanup_pass; rm -rf -- "$tmp_dir"' EXIT

needs_passphrase=0
for file in "${file_args[@]}"; do
    [[ $file == *.enc ]] && needs_passphrase=1
done

if ((needs_passphrase)); then
    if [[ -n $passphrase_file ]]; then
        [[ -r $passphrase_file ]] || su_die "cannot read passphrase file: $passphrase_file"
        [[ -s $passphrase_file ]] || su_die "passphrase file is empty: $passphrase_file"
    elif [[ -n ${SERVER_UTILS_BACKUP_PASSPHRASE:-} ]]; then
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
        su_die "encrypted backups need a passphrase; use --passphrase-file"
    fi
    su_require_cmd openssl
fi

list_archive() {
    local file=$1 destination=$2
    case $file in
        *.enc)
            openssl enc -d -aes-256-cbc -pbkdf2 -pass "file:$passphrase_file" -in "$file" |
                tar -tzf - >"$destination"
            ;;
        *.tar.zst)
            su_require_cmd zstd
            tar --zstd -tf "$file" >"$destination"
            ;;
        *.tar.gz | *.tgz)
            tar -tzf "$file" >"$destination"
            ;;
        *.tar)
            tar -tf "$file" >"$destination"
            ;;
        *)
            su_die "unsupported archive type: $file"
            ;;
    esac
}

extract_archive() {
    local file=$1 destination=$2
    case $file in
        *.enc)
            openssl enc -d -aes-256-cbc -pbkdf2 -pass "file:$passphrase_file" -in "$file" |
                tar -xzf - -C "$destination"
            ;;
        *.tar.zst)
            tar --zstd -xf "$file" -C "$destination"
            ;;
        *.tar.gz | *.tgz)
            tar -xzf "$file" -C "$destination"
            ;;
        *.tar)
            tar -xf "$file" -C "$destination"
            ;;
    esac
}

failures=0
for file in "${file_args[@]}"; do
    [[ -f $file ]] || {
        su_error "file not found: $file"
        failures=$((failures + 1))
        continue
    }
    su_info "checking $file"

    checksum="not found"
    if [[ -f "$file.sha256" ]]; then
        if (cd -- "$(dirname -- "$file")" &&
            sha256sum -c -- "$(basename -- "$file").sha256" >/dev/null 2>&1); then
            checksum="OK"
        else
            checksum="FAILED"
        fi
    fi

    list_file="$tmp_dir/list.txt"
    if ! list_archive "$file" "$list_file"; then
        su_error "$file could not be decrypted or listed"
        failures=$((failures + 1))
        continue
    fi
    entries=$(wc -l <"$list_file")

    restore_status="-"
    if [[ -n $restore_to ]] || ((test_restore)); then
        if [[ -n $restore_to ]]; then
            destination=$restore_to
            mkdir -p -- "$destination"
        else
            destination=$(mktemp -d "$tmp_dir/restore.XXXXXX")
        fi
        if extract_archive "$file" "$destination"; then
            restore_status="OK"
        else
            restore_status="FAILED"
            failures=$((failures + 1))
        fi
    fi

    printf '%-50s size=%-10s entries=%-6s checksum=%-9s restore=%s\n' \
        "$(basename -- "$file")" "$(su_human_bytes "$(stat -c %s -- "$file")")" \
        "$entries" "$checksum" "$restore_status"
    [[ $checksum == FAILED ]] && failures=$((failures + 1))
done

if ((failures > 0)); then
    su_error "$failures check(s) failed"
    exit 1
fi
su_info "all backups verified"
