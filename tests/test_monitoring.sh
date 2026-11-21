#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"

echo "  resource-monitor"
output=$("$ROOT/monitoring/resource-monitor.sh" --config /dev/null --stdout --interval 0.2 --count 1 2>/dev/null)
rc=$?
assert_rc 0 "$rc" "one sample succeeds"
assert_contains "$output" "timestamp,host,load1,cpu_pct" "writes the CSV header"
row=$(printf '%s\n' "$output" | sed -n '2p')
columns=$(printf '%s\n' "$row" | awk -F, '{ print NF }')
assert_eq 16 "$columns" "writes 16 columns"

"$ROOT/monitoring/resource-monitor.sh" --config /dev/null --csv "$TEST_TMP/resource.csv" \
    --interval 0.1 --count 1 2>/dev/null
lines=$(wc -l <"$TEST_TMP/resource.csv")
assert_eq 2 "$lines" "writes a header and one row to the CSV file"

echo "  disk-space"
output=$("$ROOT/monitoring/disk-space.sh" --config /dev/null --warn 99 --critical 100 2>&1)
rc=$?
case $rc in
    0 | 3 | 4) ok "reports disk usage" ;;
    *) not_ok "reports disk usage" "unexpected exit $rc" ;;
esac
assert_contains "$output" "FILESYSTEM" "prints the table header"
assert_contains "$output" "/" "lists a mount point"

echo "  bandwidth-logger"
output=$("$ROOT/network/bandwidth-logger.sh" --config /dev/null --stdout \
    --interfaces lo --interval 0.2 --count 1 2>/dev/null)
rc=$?
assert_rc 0 "$rc" "one bandwidth sample succeeds"
assert_contains "$output" ",lo," "logs the loopback interface"

echo "  server-stats"
output=$("$ROOT/monitoring/server-stats.sh" 2>/dev/null)
assert_contains "$output" "Server stats:" "prints a server stats report"
assert_contains "$output" "Total CPU Usage:" "prints CPU usage"

echo "  service-watchdog"
output=$(STATE_DIR="$TEST_TMP/state" LOG_DIR="$TEST_TMP/logs" \
    "$ROOT/monitoring/service-watchdog.sh" --config /dev/null \
    --service server-utils-test-missing --no-restart 2>&1)
rc=$?
assert_rc 4 "$rc" "exits 4 for a missing service"
assert_file_exists "$TEST_TMP/logs/service-watchdog.log" "writes a watchdog log"

if [[ -d /run/systemd/system ]]; then
    echo "  service-watchdog restart"
    fake_systemd="$TEST_TMP/fake-systemd-bin"
    mkdir -p "$fake_systemd"
    cat >"$fake_systemd/systemctl" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    name=$arg
done
state="$FAKE_SYSTEMD_STATE/$name"
case $1 in
    is-active)
        [[ -e $state ]]
        ;;
    restart)
        touch "$state"
        ;;
esac
EOF
    chmod +x "$fake_systemd/systemctl"
    mkdir -p "$TEST_TMP/systemd-state"
    output=$(PATH="$fake_systemd:$PATH" FAKE_SYSTEMD_STATE="$TEST_TMP/systemd-state" \
        STATE_DIR="$TEST_TMP/state" LOG_DIR="$TEST_TMP/logs" \
        "$ROOT/monitoring/service-watchdog.sh" --config /dev/null \
        --service recovered-service 2>&1)
    rc=$?
    assert_rc 0 "$rc" "exits 0 when a restart recovers the service"
    assert_contains "$output" "restarted successfully" "reports the successful restart"
fi

if command -v python3 >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
    echo "  url-check"
    port=18765
    python3 -m http.server "$port" --bind 127.0.0.1 --directory "$TEST_TMP" \
        >"$TEST_TMP/http.log" 2>&1 &
    http_pid=$!
    trap 'kill "$http_pid" 2>/dev/null; rm -rf -- "$TEST_TMP"' EXIT
    ready=0
    for _ in $(seq 1 50); do
        if curl -s -o /dev/null "http://127.0.0.1:$port/"; then
            ready=1
            break
        fi
        sleep 0.1
    done
    if ((ready)); then
        output=$("$ROOT/monitoring/url-check.sh" --config /dev/null \
            --url "http://127.0.0.1:$port/" --log "$TEST_TMP/url.log" 2>&1)
        rc=$?
        assert_rc 0 "$rc" "a reachable URL is up"
        assert_file_contains "$TEST_TMP/url.log" "is up" "logs the successful check"
        output=$("$ROOT/monitoring/url-check.sh" --config /dev/null --timeout 1 \
            --url "http://127.0.0.1:65534/" --log "$TEST_TMP/url-down.log" 2>&1)
        rc=$?
        assert_rc 4 "$rc" "an unreachable URL exits 4"
    else
        not_ok "local HTTP server started" "python3 http.server did not respond"
    fi
    kill "$http_pid" 2>/dev/null || true
    wait "$http_pid" 2>/dev/null || true
fi

finish
