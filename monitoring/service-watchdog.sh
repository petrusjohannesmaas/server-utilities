#!/usr/bin/env bash
# Check critical services and restart the ones that are down.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: service-watchdog [OPTIONS]

Checks systemd services (or plain processes when systemd is unavailable) and
restarts failed services. Every failure and restart is logged with a timestamp.

Options:
  --service NAME      Service to check; repeat for several services
  --no-restart        Report failures without restarting anything
  -c, --config FILE   Config file (default: etc/server-utils.conf)
  -n, --dry-run       Do not restart; print what would be done
  -y, --yes           Do not ask for confirmation
  -v, --verbose       Verbose logging
  -q, --quiet         Only log warnings and errors
  -h, --help          Show this help

Services default to WATCHDOG_SERVICES from the config file. Without systemd,
the name is matched against process names with pgrep and cannot be restarted.

Exit codes: 0 all healthy, 1 runtime error, 2 usage error, 4 service down.
EOF
}

service_args=()
no_restart=0

while (($#)); do
    case $1 in
        --service)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--service needs a name"
            service_args+=("$2")
            shift
            ;;
        --no-restart) no_restart=1 ;;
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
log_dir=$(su_conf LOG_DIR "$state_dir/logs")
service_list=$(su_conf WATCHDOG_SERVICES "")

services=()
if ((${#service_args[@]})); then
    services=("${service_args[@]}")
elif [[ -n $service_list ]]; then
    IFS=', ' read -r -a services <<<"$service_list"
fi
((${#services[@]})) || su_die "no services given; use --service or WATCHDOG_SERVICES"

su_log_init "$log_dir/service-watchdog.log"

use_systemd=0
if su_have_cmd systemctl && [[ -d /run/systemd/system ]]; then
    use_systemd=1
else
    su_require_cmd pgrep
fi
su_require_cmd sleep

check_service() {
    local name=$1
    if ((use_systemd)); then
        systemctl is-active --quiet "$name"
    else
        pgrep -x "$name" >/dev/null 2>&1
    fi
}

restart_service() {
    local name=$1
    if ((use_systemd)); then
        su_run systemctl restart "$name" || return 1
        sleep 2
    else
        su_warn "$name is not managed by systemd; cannot restart it"
        return 1
    fi
}

failed=0
restarted=0
unhealthy=0
for service in "${services[@]}"; do
    if check_service "$service"; then
        su_info "$service is running"
        continue
    fi

    failed=$((failed + 1))
    su_error "$service is down"
    if ((no_restart)); then
        unhealthy=$((unhealthy + 1))
        continue
    fi
    if ((SU_DRY_RUN)); then
        unhealthy=$((unhealthy + 1))
        su_info "would restart $service"
        continue
    fi

    su_info "restarting $service"
    if restart_service "$service" && check_service "$service"; then
        restarted=$((restarted + 1))
        su_info "$service restarted successfully"
    else
        unhealthy=$((unhealthy + 1))
        su_error "$service could not be restarted"
    fi
done

if ((unhealthy > 0)); then
    su_error "$unhealthy service(s) are down, $restarted restarted"
    exit 4
fi

if ((failed > 0)); then
    su_info "$failed service(s) failed a check, $restarted restarted successfully"
else
    su_info "all services are healthy"
fi
