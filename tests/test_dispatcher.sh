#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"

echo "  dispatcher"
output=$("$ROOT/bin/server-utils" list 2>&1)
rc=$?
assert_rc 0 "$rc" "list succeeds"
count=$(printf '%s\n' "$output" | wc -l)
assert_eq 19 "$count" "lists all commands"
assert_contains "$output" "resource-monitor" "lists resource-monitor"

output=$("$ROOT/bin/server-utils" --version 2>&1)
assert_eq "server-utils 0.1.0" "$output" "prints the version"

"$ROOT/bin/server-utils" no-such-command >/dev/null 2>&1
assert_rc 2 "$?" "an unknown command exits 2"

"$ROOT/bin/server-utils" --help >/dev/null 2>&1
assert_rc 0 "$?" "help exits 0"

output=$("$ROOT/bin/server-utils" resource-monitor --config /dev/null \
    --stdout --interval 0.1 --count 1 2>/dev/null)
rc=$?
assert_rc 0 "$rc" "runs a command through the dispatcher"
assert_contains "$output" "timestamp,host" "the dispatched command receives its arguments"

ln -s "$ROOT/bin/server-utils" "$TEST_TMP/server-utils-link"
output=$("$TEST_TMP/server-utils-link" --version 2>&1)
assert_eq "server-utils 0.1.0" "$output" "works through a symlink"

finish
