#!/usr/bin/env bash
# Report unused accounts and stale home directories, and disable or remove an account safely.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: user-cleanup [OPTIONS]

Without --lock or --remove, prints a report of human accounts, their last login
and stale or orphaned home directories.

Options:
  --lock USER             Lock USER, expire the account and set a nologin shell
  --remove USER           Archive the home directory, then delete USER and the home
  --passwd FILE           Password file to read (default: /etc/passwd)
  --home-root DIR         Home directory root to inspect (default: /home)
  --inactive-days DAYS    Flag accounts inactive for DAYS (default: 90)
  --stale-home-days DAYS  Age used for orphaned home directories (default: 180)
  --archive-dir DIR       Where --remove stores home archives (default: USER_CLEANUP_ARCHIVE_DIR)
  --no-packages           Skip the orphaned package check
  -c, --config FILE       Config file (default: etc/server-utils.conf)
  -n, --dry-run           Print what would be done without changing anything
  -y, --yes               Do not ask before locking or removing
  -v, --verbose           Verbose logging
  -q, --quiet             Only log warnings and errors
  -h, --help              Show this help

--lock and --remove require root and act only on /etc/passwd and accounts with
UID >= USER_CLEANUP_UID_MIN (default 1000). An account with running processes is
never removed. --remove always writes a checksummed tar.gz of the home
directory before deleting it.

Exit codes: 0 success, 1 runtime error, 2 usage error.
EOF
}

action=""
action_user=""
passwd_file=""
home_root=""
inactive_days=""
stale_days=""
archive_dir=""
check_packages=1

while (($#)); do
    case $1 in
        --lock)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--lock needs a user"
            action=lock
            action_user=$2
            shift
            ;;
        --remove)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--remove needs a user"
            action=remove
            action_user=$2
            shift
            ;;
        --passwd)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--passwd needs a file"
            passwd_file=$2
            shift
            ;;
        --home-root)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--home-root needs a path"
            home_root=$2
            shift
            ;;
        --inactive-days)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--inactive-days needs a number"
            inactive_days=$2
            shift
            ;;
        --stale-home-days)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--stale-home-days needs a number"
            stale_days=$2
            shift
            ;;
        --archive-dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--archive-dir needs a path"
            archive_dir=$2
            shift
            ;;
        --no-packages) check_packages=0 ;;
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
state_dir=$(su_conf STATE_DIR "${XDG_STATE_HOME:-$HOME/.local/state}/server-utils")
[[ -n $passwd_file ]] || passwd_file=/etc/passwd
[[ -n $home_root ]] || home_root=$(su_conf USER_CLEANUP_HOME_ROOT "/home")
[[ -n $inactive_days ]] || inactive_days=$(su_conf USER_CLEANUP_INACTIVE_DAYS "90")
[[ -n $stale_days ]] || stale_days=$(su_conf USER_CLEANUP_STALE_HOME_DAYS "180")
[[ -n $archive_dir ]] || archive_dir=$(su_conf USER_CLEANUP_ARCHIVE_DIR "$state_dir/user-archives")
uid_min=$(su_conf USER_CLEANUP_UID_MIN "1000")
uid_max=$(su_conf USER_CLEANUP_UID_MAX "59999")

su_require_uint "--inactive-days" "$inactive_days"
su_require_uint "--stale-home-days" "$stale_days"
su_require_uint "USER_CLEANUP_UID_MIN" "$uid_min"
su_require_uint "USER_CLEANUP_UID_MAX" "$uid_max"
((inactive_days > 0)) || su_die_usage "--inactive-days must be greater than zero"
((stale_days > 0)) || su_die_usage "--stale-home-days must be greater than zero"
[[ -r $passwd_file ]] || su_die "cannot read password file: $passwd_file"
su_require_cmd awk basename cut date dirname du find head mktemp rm sed stat tail

account_lookup() {
    local user=$1
    awk -F: -v user="$user" '$1 == user { print $1, $3, $6, $7; found = 1 } END { exit !found }' "$passwd_file"
}

age_days() {
    local epoch=$1 now
    now=$(date +%s)
    printf '%s' $(((now - epoch) / 86400))
}

last_login() {
    local user=$1 line=""
    if su_have_cmd last; then
        line=$(last -n 1 -w "$user" 2>/dev/null | awk 'NR == 1 {
            $1 = ""
            $2 = ""
            $3 = ""
            sub(/^ +/, "")
            print
        }')
    fi
    if [[ -z $line ]] && su_have_cmd lastlog; then
        line=$(lastlog -u "$user" 2>/dev/null | awk 'NR == 2 {
            $1 = ""
            sub(/^ +/, "")
            print
        }')
    fi
    if [[ -n $line ]]; then
        printf '%s' "$line"
    else
        printf 'unknown'
    fi
}

archive_home() {
    local user=$1 home=$2 archive
    [[ -d $home ]] || {
        su_warn "home directory does not exist: $home"
        return 0
    }
    archive="$archive_dir/${user}-$(su_date_stamp).tar.gz"
    local suffix=1
    while [[ -e $archive ]]; do
        archive="$archive_dir/${user}-$(su_date_stamp)-$suffix.tar.gz"
        suffix=$((suffix + 1))
    done
    if ((SU_DRY_RUN)); then
        printf 'would archive %s to %s\n' "$home" "$archive" >&2
        printf '%s\n' "$archive"
        return 0
    fi
    mkdir -p -- "$archive_dir"
    chmod 700 -- "$archive_dir" 2>/dev/null || true
    su_info "archiving $home to $archive"
    if ! tar -czf "$archive" -C "$(dirname -- "$home")" "$(basename -- "$home")"; then
        rm -f -- "$archive"
        su_die "failed to archive $home; account was not changed"
    fi
    chmod 600 -- "$archive" 2>/dev/null || true
    (
        cd -- "$archive_dir"
        sha256sum -- "$(basename -- "$archive")" >"$(basename -- "$archive").sha256"
    )
    su_info "archive written: $archive"
    printf '%s\n' "$archive"
}

do_action() {
    local user=$action_user uid home shell
    [[ $passwd_file == /etc/passwd ]] ||
        su_die "--lock and --remove only work with /etc/passwd"
    [[ $user =~ ^[a-z_][a-z0-9_-]*$ ]] || su_die_usage "invalid user name: $user"

    account=$(account_lookup "$user") || su_die "user not found: $user"
    read -r _ uid home shell <<<"$account"
    ((uid >= uid_min && uid <= uid_max)) ||
        su_die "refusing to change system account $user (UID $uid)"
    ((uid != EUID)) || su_die "refusing to act on the account running this script"

    if su_have_cmd pgrep && pgrep -u "$uid" >/dev/null 2>&1; then
        su_die "$user has running processes; stop them first"
    fi

    su_require_root
    su_require_cmd tar sha256sum userdel usermod chage

    if [[ $action == lock ]]; then
        if ! su_confirm "Lock $user, expire it and set its shell to nologin?"; then
            su_die "lock cancelled"
        fi
        su_run usermod -L -s /usr/sbin/nologin "$user"
        su_run chage -E 0 "$user"
        su_info "$user is locked; home directory $home was left in place"
        return 0
    fi

    su_info "user $user, UID $uid, home $home, shell $shell"
    archive=$(archive_home "$user" "$home")
    [[ -n $archive ]] && su_info "the home archive will be kept at $archive"
    if ! su_confirm "Delete $user and the home directory $home?"; then
        su_die "removal cancelled; the archive was kept"
    fi
    su_run userdel -r "$user"
    su_info "$user was removed"
}

print_report() {
    local user uid home last size flags home_age candidate
    local have_lastlog=0 lastlog_file
    local -A known_homes=()
    local -a inactive=()

    su_require_cmd head

    if su_have_cmd lastlog; then
        lastlog_file=$(mktemp)
        if lastlog -b "$inactive_days" >"$lastlog_file" 2>/dev/null; then
            have_lastlog=1
            while read -r user _; do
                [[ -n $user && $user != Username ]] && inactive+=("$user")
            done < <(tail -n +2 "$lastlog_file")
        fi
        rm -f -- "$lastlog_file"
    fi

    printf '%-18s %6s %10s %-42s %s\n' "USER" "UID" "HOME SIZE" "LAST LOGIN" "FLAGS"
    while IFS=' ' read -r user uid home _shell; do
        [[ -n $user ]] || continue
        known_homes["$home"]=1
        flags=""
        if [[ ! -d $home ]]; then
            size="-"
            flags="NO_HOME"
        else
            size=$(du -sh -- "$home" 2>/dev/null | cut -f1 || echo "?")
        fi

        last=$(last_login "$user")
        if [[ $last == *"Never logged in"* ]]; then
            flags="${flags:+$flags,}NEVER_LOGGED_IN"
        fi

        if ((have_lastlog)); then
            for candidate in "${inactive[@]}"; do
                if [[ $candidate == "$user" ]]; then
                    flags="${flags:+$flags,}INACTIVE"
                    break
                fi
            done
        elif [[ -d $home ]]; then
            home_age=$(age_days "$(stat -c %Y -- "$home")")
            ((home_age >= inactive_days)) && flags="${flags:+$flags,}INACTIVE"
        fi

        printf '%-18s %6s %10s %-42s %s\n' "$user" "$uid" "$size" "${last:0:42}" "${flags:--}"
    done < <(awk -F: -v min="$uid_min" -v max="$uid_max" '
        $3 + 0 >= min && $3 + 0 <= max && $7 !~ /(nologin|false)$/ {
            print $1, $3, $6, $7
        }' "$passwd_file")

    printf '\nOrphaned home directories in %s:\n' "$home_root"
    if [[ ! -d $home_root ]]; then
        printf '  (directory not found)\n'
    else
        found_orphan=0
        while IFS= read -r -d '' home; do
            [[ ${known_homes[$home]+x} ]] && continue
            found_orphan=1
            size=$(du -sh -- "$home" 2>/dev/null | cut -f1 || echo "?")
            age=$(age_days "$(stat -c %Y -- "$home")")
            age_note=""
            ((age >= stale_days)) && age_note=" (stale)"
            printf '  %-40s %8s  updated %s days ago%s\n' "$home" "$size" "$age" "$age_note"
        done < <(find "$home_root" -mindepth 1 -maxdepth 1 -type d \
            ! -name lost+found -print0 2>/dev/null)
        ((found_orphan)) || printf '  (none)\n'
    fi

    if ((check_packages)); then
        printf '\nOrphaned packages:\n'
        if su_have_cmd deborphan; then
            packages=$(deborphan 2>/dev/null | head -n 20 || true)
            if [[ -n $packages ]]; then
                printf '%s\n' "$packages" | sed 's/^/  /'
            else
                printf '  (none)\n'
            fi
        else
            printf '  (deborphan is not installed; skipped)\n'
        fi
    fi
}

if [[ -n $action ]]; then
    do_action
else
    print_report
fi
