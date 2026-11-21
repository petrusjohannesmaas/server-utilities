#!/usr/bin/env bash
# Check TLS certificate expiry dates.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: cert-check [OPTIONS] [HOST[:PORT]...]

Connects to each host, reads the leaf certificate and reports how many days are
left before it expires.

Options:
  --host HOST[:PORT]  Target to check; may be repeated (default port: 443)
  --file FILE         Read targets from FILE, one per line; # starts a comment
  --warn DAYS         Warning threshold (default: CERT_WARN_DAYS or 30)
  --critical DAYS     Critical threshold (default: CERT_CRITICAL_DAYS or 7)
  --timeout SECONDS   Connection timeout (default: CERT_TIMEOUT or 10)
  -c, --config FILE   Config file (default: etc/server-utils.conf)
  -v, --verbose       Print subject and issuer for each certificate
  -q, --quiet         Only print warnings and errors
  -h, --help          Show this help

Targets default to CERT_HOSTS. IPv6 targets must be written as [address]:port.

Exit codes: 0 all certificates are valid, 1 runtime error, 2 usage error,
3 warning threshold, 4 expired, critical or unreachable.
EOF
}

target_args=()
file_args=()
warn_days=""
critical_days=""
timeout_secs=""

while (($#)); do
    case $1 in
        --host)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--host needs a target"
            target_args+=("$2")
            shift
            ;;
        --file)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--file needs a path"
            file_args+=("$2")
            shift
            ;;
        --warn)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--warn needs a number of days"
            warn_days=$2
            shift
            ;;
        --critical)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--critical needs a number of days"
            critical_days=$2
            shift
            ;;
        --timeout)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--timeout needs a number"
            timeout_secs=$2
            shift
            ;;
        -c | --config)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--config needs a file"
            SU_CONFIG=$2
            shift
            ;;
        -v | --verbose) SU_VERBOSE=1 ;;
        -q | --quiet) SU_QUIET=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        --)
            shift
            target_args+=("$@")
            break
            ;;
        -*)
            su_die_usage "unknown option: $1"
            ;;
        *)
            target_args+=("$1")
            ;;
    esac
    shift
done

su_load_config "$SU_CONFIG"
[[ -n $warn_days ]] || warn_days=$(su_conf CERT_WARN_DAYS "30")
[[ -n $critical_days ]] || critical_days=$(su_conf CERT_CRITICAL_DAYS "7")
[[ -n $timeout_secs ]] || timeout_secs=$(su_conf CERT_TIMEOUT "10")
host_list=$(su_conf CERT_HOSTS "")

su_require_uint "--warn" "$warn_days"
su_require_uint "--critical" "$critical_days"
su_require_uint "--timeout" "$timeout_secs"
((timeout_secs > 0)) || su_die_usage "--timeout must be greater than zero"
((warn_days >= critical_days)) ||
    su_die_usage "--warn must be greater than or equal to --critical"
su_require_cmd awk date openssl sed timeout

for file in "${file_args[@]}"; do
    [[ -r $file ]] || su_die "cannot read target file: $file"
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%%#*}
        line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        [[ -n $line ]] && target_args+=("$line")
    done <"$file"
done

if ((${#target_args[@]} == 0)); then
    if [[ -n $host_list ]]; then
        IFS=', ' read -r -a target_args <<<"$host_list"
    fi
fi
((${#target_args[@]})) || su_die "no targets given; use --host, --file or CERT_HOSTS"

printf '%-34s %5s %5s  %-10s %-12s %s\n' "HOST" "PORT" "DAYS" "EXPIRES" "STATUS" "ISSUER"

status=0
for target in "${target_args[@]}"; do
    host=$target
    port=443
    if [[ $target =~ ^(.*):([0-9]+)$ ]]; then
        host=${BASH_REMATCH[1]}
        port=${BASH_REMATCH[2]}
    fi
    [[ -n $host ]] || {
        su_warn "empty target, skipping"
        continue
    }

    if ! cert=$(timeout "$timeout_secs" openssl s_client \
        -connect "$host:$port" -servername "$host" </dev/null 2>/dev/null |
        openssl x509 -noout -enddate -subject -issuer 2>/dev/null); then
        printf '%-34s %5s %5s  %-10s %-12s %s\n' "$host" "$port" "-" "-" "ERROR" "-"
        su_error "could not read a certificate from $host:$port"
        status=4
        continue
    fi

    not_after=$(printf '%s\n' "$cert" | sed -n 's/^notAfter=//p')
    subject=$(printf '%s\n' "$cert" | sed -n 's/^subject=//p')
    issuer=$(printf '%s\n' "$cert" | sed -n 's/^issuer=//p')

    if [[ -z $not_after ]]; then
        printf '%-34s %5s %5s  %-10s %-12s %s\n' "$host" "$port" "-" "-" "ERROR" "-"
        su_error "no expiry date in the certificate from $host:$port"
        status=4
        continue
    fi

    end_epoch=$(date -d "$not_after" +%s 2>/dev/null || true)
    if [[ -z $end_epoch ]]; then
        printf '%-34s %5s %5s  %-10s %-12s %s\n' "$host" "$port" "-" "-" "ERROR" "-"
        su_error "cannot parse expiry date from $host:$port: $not_after"
        status=4
        continue
    fi

    now_epoch=$(date +%s)
    days=$(((end_epoch - now_epoch) / 86400))
    expires=$(date -u -d "@$end_epoch" '+%Y-%m-%d')
    if ((end_epoch <= now_epoch)); then
        state="EXPIRED"
        status=4
        su_error "$host:$port certificate expired on $expires"
    elif ((days <= critical_days)); then
        state="CRITICAL"
        status=4
        su_error "$host:$port certificate expires in $days day(s)"
    elif ((days <= warn_days)); then
        state="WARNING"
        ((status < 3)) && status=3
        su_warn "$host:$port certificate expires in $days day(s)"
    else
        state="OK"
    fi

    printf '%-34s %5s %5d  %-10s %-12s %s\n' \
        "$host" "$port" "$days" "$expires" "$state" "${issuer:-unknown}"
    if ((SU_VERBOSE)); then
        su_debug "subject: ${subject:-unknown}"
    fi
done

exit "$status"
