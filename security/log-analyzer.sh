#!/usr/bin/env bash
# Summarise failed logins and other authentication events from log files.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: log-analyzer [OPTIONS] [LOG...]

Reads auth.log, secure or similar logs and reports failed SSH logins, invalid
users, accepted logins, PAM failures and sudo failures. Compressed *.gz logs
are decompressed on the fly.

Options:
  --file FILE          Log file to read; may be repeated
  --top N              Show the top N entries per section (default: 10)
  --warn N             Exit 3 at N failed logins (default: LOG_ANALYZER_WARN or 20)
  --critical N         Exit 4 at N failed logins (default: LOG_ANALYZER_CRITICAL or 100)
  --output FILE        Also write the report to FILE
  -c, --config FILE    Config file (default: etc/server-utils.conf)
  -h, --help           Show this help

Without log arguments, LOG_ANALYZER_FILES is used.

Exit codes: 0 no threshold crossed, 1 runtime error, 2 usage error,
3 warning threshold, 4 critical threshold.
EOF
}

file_args=()
top=""
warn_count=""
critical_count=""
output=""

while (($#)); do
    case $1 in
        --file)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--file needs a path"
            file_args+=("$2")
            shift
            ;;
        --top)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--top needs a number"
            top=$2
            shift
            ;;
        --warn)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--warn needs a number"
            warn_count=$2
            shift
            ;;
        --critical)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--critical needs a number"
            critical_count=$2
            shift
            ;;
        --output)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--output needs a file"
            output=$2
            shift
            ;;
        -c | --config)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--config needs a file"
            SU_CONFIG=$2
            shift
            ;;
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
[[ -n $top ]] || top=$(su_conf LOG_ANALYZER_TOP "10")
[[ -n $warn_count ]] || warn_count=$(su_conf LOG_ANALYZER_WARN "20")
[[ -n $critical_count ]] || critical_count=$(su_conf LOG_ANALYZER_CRITICAL "100")
file_list=$(su_conf LOG_ANALYZER_FILES "")

su_require_uint "--top" "$top"
su_require_uint "--warn" "$warn_count"
su_require_uint "--critical" "$critical_count"
((top > 0)) || su_die_usage "--top must be greater than zero"
((warn_count <= critical_count)) || su_die_usage "--warn must not exceed --critical"

files=()
if ((${#file_args[@]})); then
    files=("${file_args[@]}")
elif [[ -n $file_list ]]; then
    IFS=', ' read -r -a files <<<"$file_list"
fi
((${#files[@]})) || su_die "no log files given; use --file or LOG_ANALYZER_FILES"

su_require_cmd awk cat grep head sed sort uniq wc

tmp_dir=$(mktemp -d)
trap 'rm -rf -- "$tmp_dir"' EXIT
input="$tmp_dir/input.log"
: >"$input"

found=()
for file in "${files[@]}"; do
    if [[ ! -r $file ]]; then
        su_warn "cannot read $file, skipping"
        continue
    fi
    case $file in
        *.gz)
            su_require_cmd zcat
            zcat -- "$file" >>"$input" || su_die "failed to decompress $file"
            ;;
        *)
            cat -- "$file" >>"$input" || su_die "failed to read $file"
            ;;
    esac
    found+=("$file")
done

((${#found[@]})) || su_die "none of the log files could be read"

total_lines=$(wc -l <"$input")

failed_ips=$(grep -h 'Failed password for' "$input" |
    sed -nE 's/.*Failed password for (invalid user )?[^ ]+ from ([^ ]+).*/\2/p' || true)
failed_users=$(grep -h 'Failed password for' "$input" |
    sed -nE 's/.*Failed password for (invalid user )?([^ ]+).*/\2/p' || true)
invalid_users=$(grep -h 'Invalid user ' "$input" |
    sed -nE 's/.*Invalid user ([^ ]+) from .*/\1/p' || true)
accepted_ips=$(grep -h 'Accepted ' "$input" |
    sed -nE 's/.*Accepted [^ ]+ for [^ ]+ from ([^ ]+).*/\1/p' || true)
pam_ips=$(grep -h 'authentication failure' "$input" |
    sed -nE 's/.*rhost=([^ ]+).*/\1/p' || true)
sudo_failures=$(grep -hc 'sudo.*authentication failure' "$input" || true)
failed_total=$(printf '%s\n' "$failed_ips" | awk 'NF { n++ } END { print n + 0 }')
accepted_total=$(printf '%s\n' "$accepted_ips" | awk 'NF { n++ } END { print n + 0 }')
invalid_total=$(printf '%s\n' "$invalid_users" | awk 'NF { n++ } END { print n + 0 }')
pam_total=$(printf '%s\n' "$pam_ips" | awk 'NF { n++ } END { print n + 0 }')

ranked() {
    printf '%s\n' "$1" | awk 'NF' | sort | uniq -c | sort -rn | head -n "$top"
}

print_ranked() {
    local title=$1 data=$2
    printf '%s\n' "$title"
    if [[ -z $data ]]; then
        printf '  (none)\n'
    else
        printf '%s\n' "$data" | sed 's/^/  /'
    fi
    printf '\n'
}

report="$tmp_dir/report.txt"
{
    printf 'Log analyzer report\n'
    printf 'Generated: %s\n' "$(su_timestamp)"
    printf 'Files: %s\n' "${found[*]}"
    printf 'Lines read: %s\n\n' "$total_lines"

    printf 'Summary\n'
    printf '  Failed SSH logins: %s\n' "$failed_total"
    printf '  Invalid user attempts: %s\n' "$invalid_total"
    printf '  Accepted SSH logins: %s\n' "$accepted_total"
    printf '  PAM authentication failures: %s\n' "$pam_total"
    printf '  Sudo authentication failures: %s\n\n' "$sudo_failures"

    print_ranked "Top failed source IPs" "$(ranked "$failed_ips")"
    print_ranked "Top targeted users" "$(ranked "$failed_users")"
    print_ranked "Top invalid users" "$(ranked "$invalid_users")"
    print_ranked "Top accepted source IPs" "$(ranked "$accepted_ips")"
    print_ranked "Top PAM failure source IPs" "$(ranked "$pam_ips")"

    printf 'Thresholds: warning %s, critical %s\n' "$warn_count" "$critical_count"
} >"$report"

cat -- "$report"
if [[ -n $output ]]; then
    mkdir -p -- "$(dirname -- "$output")"
    cp -- "$report" "$output"
fi

if ((failed_total >= critical_count)); then
    su_error "$failed_total failed logins is at or above the critical threshold ($critical_count)"
    exit 4
elif ((failed_total >= warn_count)); then
    su_warn "$failed_total failed logins is at or above the warning threshold ($warn_count)"
    exit 3
fi
