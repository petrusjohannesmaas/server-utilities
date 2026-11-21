#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"

echo "  log-analyzer"
cat >"$TEST_TMP/auth.log" <<'EOF'
Jan  1 10:00:00 host sshd[1]: Failed password for invalid user bob from 203.0.113.5 port 22 ssh2
Jan  1 10:01:00 host sshd[1]: Failed password for root from 198.51.100.9 port 22 ssh2
Jan  1 10:02:00 host sshd[1]: Failed password for root from 198.51.100.9 port 22 ssh2
Jan  1 10:03:00 host sshd[1]: Accepted publickey for alice from 192.0.2.10 port 22 ssh2
Jan  1 10:04:00 host sshd[1]: Invalid user carol from 203.0.113.5 port 22
EOF
output=$("$ROOT/security/log-analyzer.sh" --config /dev/null --file "$TEST_TMP/auth.log" \
    --warn 2 --critical 10 --output "$TEST_TMP/report.txt" 2>&1)
rc=$?
assert_rc 3 "$rc" "exits 3 above the warning threshold"
assert_contains "$output" "Failed SSH logins: 3" "counts failed logins"
assert_contains "$output" "Accepted SSH logins: 1" "counts accepted logins"
assert_contains "$output" "Top failed source IPs" "prints the top failure section"
assert_file_contains "$TEST_TMP/report.txt" "Log analyzer report" "writes the report file"

gzip -c "$TEST_TMP/auth.log" >"$TEST_TMP/auth.log.gz"
output=$("$ROOT/security/log-analyzer.sh" --config /dev/null --file "$TEST_TMP/auth.log.gz" \
    --warn 100 --critical 200 2>/dev/null)
rc=$?
assert_rc 0 "$rc" "reads a compressed log"
assert_contains "$output" "Failed SSH logins: 3" "counts failed logins in a .gz file"

echo "  cert-check"
fake_bin="$TEST_TMP/fake-cert-bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/openssl" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == s_client ]]; then
    cat >/dev/null
    echo CONNECTED
else
    cat >/dev/null
    printf 'notAfter=Dec 31 23:59:59 2030 GMT\nsubject=CN = test.example\nissuer=CN = Test CA\n'
fi
EOF
chmod +x "$fake_bin/openssl"

output=$(PATH="$fake_bin:$PATH" "$ROOT/security/cert-check.sh" --config /dev/null \
    --host example.com --warn 30 --critical 7 2>&1)
rc=$?
assert_rc 0 "$rc" "a valid certificate passes"
assert_contains "$output" "OK" "marks the certificate OK"
assert_contains "$output" "Test CA" "prints the issuer"

cat >"$fake_bin/openssl" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == s_client ]]; then
    cat >/dev/null
    echo CONNECTED
else
    cat >/dev/null
    printf 'notAfter=Jan  1 00:00:00 2000 GMT\nsubject=CN = old.example\nissuer=CN = Old CA\n'
fi
EOF
chmod +x "$fake_bin/openssl"
output=$(PATH="$fake_bin:$PATH" "$ROOT/security/cert-check.sh" --config /dev/null \
    --host old.example 2>&1)
rc=$?
assert_rc 4 "$rc" "an expired certificate exits 4"
assert_contains "$output" "EXPIRED" "marks the certificate EXPIRED"

output=$("$ROOT/security/cert-check.sh" --config /dev/null --warn 7 --critical 30 \
    --host example.com 2>&1)
rc=$?
assert_rc 2 "$rc" "inverted thresholds are a usage error"

echo "  firewall-sync"
output=$("$ROOT/security/firewall-sync.sh" list --config /dev/null --dir "$TEST_TMP/firewall" 2>&1)
rc=$?
assert_rc 0 "$rc" "an empty backup directory is not an error"
assert_contains "$output" "no backups" "reports an empty backup directory"

printf 'table inet filter {\n}\n' >"$TEST_TMP/a.nft"
printf 'table inet filter {\n  chain input {\n  }\n}\n' >"$TEST_TMP/b.nft"
output=$("$ROOT/security/firewall-sync.sh" show --config /dev/null "$TEST_TMP/a.nft" 2>&1)
assert_contains "$output" "table inet filter" "show prints a ruleset"
output=$("$ROOT/security/firewall-sync.sh" diff --config /dev/null "$TEST_TMP/a.nft" "$TEST_TMP/b.nft" 2>&1)
rc=$?
assert_rc 0 "$rc" "diff exits 0 when files differ"
assert_contains "$output" "chain input" "diff shows the added rules"

if ! command -v nft >/dev/null 2>&1 && ! command -v iptables-save >/dev/null 2>&1; then
    output=$("$ROOT/security/firewall-sync.sh" backup --config /dev/null 2>&1)
    rc=$?
    assert_rc 1 "$rc" "backup fails cleanly without a firewall tool"
    assert_contains "$output" "neither nft nor iptables-save" "explains the missing firewall tool"
fi

fake_fw="$TEST_TMP/fake-firewall-bin"
mkdir -p "$fake_fw"
cat >"$fake_fw/nft" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == list ]]; then
    printf 'table inet filter {\n  chain input {\n  }\n}\n'
fi
EOF
chmod +x "$fake_fw/nft"
output=$(PATH="$fake_fw:$PATH" "$ROOT/security/firewall-sync.sh" backup \
    --config /dev/null --tool nft --dir "$TEST_TMP/fw" 2>&1)
rc=$?
assert_rc 0 "$rc" "backs up nftables rules"
saved=$(find "$TEST_TMP/fw" -name '*.nft' | head -n 1)
assert_file_exists "$saved" "writes an nft ruleset file"
assert_file_contains "$saved" "table inet filter" "saves the nft ruleset content"
assert_file_exists "$TEST_TMP/fw/$(uname -n)/latest" "updates the latest symlink"

output=$(PATH="$fake_fw:$PATH" "$ROOT/security/firewall-sync.sh" restore "$saved" \
    --config /dev/null --yes --dry-run 2>&1)
rc=$?
assert_rc 0 "$rc" "nft restore dry-run succeeds"
assert_contains "$output" "nft -f" "prints the nft restore command"

cat >"$fake_fw/iptables-save" <<'EOF'
#!/usr/bin/env bash
printf '*filter\n:INPUT ACCEPT [0:0]\nCOMMIT\n'
EOF
cat >"$fake_fw/iptables-restore" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
EOF
chmod +x "$fake_fw/iptables-save" "$fake_fw/iptables-restore"
output=$(PATH="$fake_fw:$PATH" "$ROOT/security/firewall-sync.sh" backup \
    --config /dev/null --tool iptables --dir "$TEST_TMP/fw" 2>&1)
rc=$?
assert_rc 0 "$rc" "backs up iptables rules"
saved=$(find "$TEST_TMP/fw" -name '*.iptables' | head -n 1)
assert_file_exists "$saved" "writes an iptables ruleset file"
assert_file_contains "$saved" "*filter" "saves the iptables ruleset content"

output=$(PATH="$fake_fw:$PATH" "$ROOT/security/firewall-sync.sh" restore "$saved" \
    --config /dev/null --yes --dry-run 2>&1)
rc=$?
assert_rc 0 "$rc" "iptables restore dry-run succeeds"
assert_contains "$output" "iptables-restore" "prints the iptables restore command"

finish
