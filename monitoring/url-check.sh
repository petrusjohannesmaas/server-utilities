#!/usr/bin/env bash
# Check HTTP endpoints and log whether they are reachable.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: url-check [OPTIONS] [URL...]

Requests each URL and logs its HTTP status. A URL is up when the response code
is 200-399. Results go to the log file and to stderr.

Options:
  --url URL           URL to check; may be repeated
  --timeout SECONDS   Request timeout (default: URL_CHECK_TIMEOUT or 10)
  --notify            Send a desktop notification for failed checks
  --log FILE          Log file (default: LOG_DIR/url-check.log)
  -c, --config FILE   Config file (default: etc/server-utils.conf)
  -q, --quiet         Only log failures
  -h, --help          Show this help

URLs default to URL_CHECK_URLS. Exit codes: 0 all up, 1 runtime error,
2 usage error, 4 at least one URL is down.
EOF
}

url_args=()
timeout_secs=""
log_file=""
notify=""
notify_set=0

while (($#)); do
    case $1 in
        --url)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--url needs a URL"
            url_args+=("$2")
            shift
            ;;
        --timeout)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--timeout needs a number"
            timeout_secs=$2
            shift
            ;;
        --notify)
            notify=1
            notify_set=1
            ;;
        --log)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--log needs a file"
            log_file=$2
            shift
            ;;
        -c | --config)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--config needs a file"
            SU_CONFIG=$2
            shift
            ;;
        -q | --quiet) SU_QUIET=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        --)
            shift
            url_args+=("$@")
            break
            ;;
        -*)
            su_die_usage "unknown option: $1"
            ;;
        *)
            url_args+=("$1")
            ;;
    esac
    shift
done

su_load_config "$SU_CONFIG"
state_dir=$(su_conf STATE_DIR "${XDG_STATE_HOME:-$HOME/.local/state}/server-utils")
log_dir=$(su_conf LOG_DIR "$state_dir/logs")
url_list=$(su_conf URL_CHECK_URLS "")
[[ -n $timeout_secs ]] || timeout_secs=$(su_conf URL_CHECK_TIMEOUT "10")
((notify_set)) || notify=$(su_conf URL_CHECK_NOTIFY "0")
[[ -n $log_file ]] || log_file="$log_dir/url-check.log"

su_require_uint "--timeout" "$timeout_secs"
((timeout_secs > 0)) || su_die_usage "--timeout must be greater than zero"
[[ $notify == 0 || $notify == 1 ]] || su_die "URL_CHECK_NOTIFY must be 0 or 1"

urls=()
if ((${#url_args[@]})); then
    urls=("${url_args[@]}")
elif [[ -n $url_list ]]; then
    IFS=', ' read -r -a urls <<<"$url_list"
fi
((${#urls[@]})) || su_die "no URLs given; use --url or URL_CHECK_URLS"

su_require_cmd curl
su_log_init "$log_file"

down=0
for url in "${urls[@]}"; do
    status=$(curl -sS -L -o /dev/null --max-time "$timeout_secs" \
        -w '%{http_code}' -- "$url" 2>/dev/null || echo 000)

    if [[ $status =~ ^[0-9]{3}$ ]] && ((status >= 200 && status < 400)); then
        su_info "$url is up (HTTP $status)"
    else
        down=$((down + 1))
        su_error "$url is down (HTTP $status)"
        if ((notify)) && su_have_cmd notify-send && [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
            notify-send "URL down: $url" "HTTP status: $status" || true
        fi
    fi
done

if ((down > 0)); then
    su_error "$down of ${#urls[@]} URL(s) are down"
    exit 4
fi

su_info "all URLs are up"
