#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"

echo "  port-scan"
fake_bin="$TEST_TMP/fake-ss-bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/ss" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
tcp LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))
tcp LISTEN 0 4096 [::]:443 [::]:* users:(("nginx",pid=2,fd=4))
udp UNCONN 0 0 127.0.0.53:53 0.0.0.0:*
OUT
EOF
chmod +x "$fake_bin/ss"

output=$(PATH="$fake_bin:$PATH" "$ROOT/network/port-scan.sh" --config /dev/null 2>&1)
rc=$?
assert_rc 0 "$rc" "lists local ports"
assert_contains "$output" "22" "shows port 22"
assert_contains "$output" "sshd" "shows the process name"
assert_contains "$output" "443" "shows port 443"
assert_contains "$output" "nginx" "shows the second process name"
assert_contains "$output" "53" "shows a UDP port"

output=$(PATH="$fake_bin:$PATH" "$ROOT/network/port-scan.sh" --config /dev/null --ports 22 2>&1)
assert_contains "$output" "22" "filters to a requested port"
assert_not_contains "$output" "443" "hides ports outside the filter"

output=$("$ROOT/network/port-scan.sh" --config /dev/null --ports 99999 2>&1)
rc=$?
assert_rc 2 "$rc" "rejects a port above 65535"

output=$("$ROOT/network/port-scan.sh" --config /dev/null --ports 100-90 2>&1)
rc=$?
assert_rc 2 "$rc" "rejects an inverted port range"

echo "  remote port-scan"
output=$("$ROOT/network/port-scan.sh" --config /dev/null --remote 127.0.0.1 \
    --ports 1 --timeout 1 2>&1)
rc=$?
assert_rc 0 "$rc" "a remote scan completes"
assert_contains "$output" "0 open port(s) of 1" "reports closed ports"

output=$("$ROOT/network/port-scan.sh" --config /dev/null --remote 127.0.0.1 \
    --ports 99999 2>&1)
rc=$?
assert_rc 2 "$rc" "a bad remote port is a usage error"

echo "  bandwidth file"
"$ROOT/network/bandwidth-logger.sh" --config /dev/null --csv "$TEST_TMP/bw.csv" \
    --interfaces lo --interval 0.1 --count 1 2>/dev/null
rc=$?
assert_rc 0 "$rc" "writes a bandwidth CSV"
assert_file_exists "$TEST_TMP/bw.csv" "creates the CSV file"
assert_file_contains "$TEST_TMP/bw.csv" ",lo," "logs the requested interface"
lines=$(wc -l <"$TEST_TMP/bw.csv")
assert_eq 2 "$lines" "writes a header and one row"

finish
