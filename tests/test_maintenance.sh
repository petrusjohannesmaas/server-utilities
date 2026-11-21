#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"

echo "  log-rotate"
mkdir -p "$TEST_TMP/logs"
echo "old" >"$TEST_TMP/logs/old.log"
touch -d '10 days ago' "$TEST_TMP/logs/old.log"
echo "fresh" >"$TEST_TMP/logs/fresh.log"
echo "expired" >"$TEST_TMP/logs/expired.log.gz"
touch -d '40 days ago' "$TEST_TMP/logs/expired.log.gz"

output=$("$ROOT/maintenance/log-rotate.sh" --config /dev/null --dir "$TEST_TMP/logs" \
    --compress-after 1 --delete-after 0 2>&1)
rc=$?
assert_rc 0 "$rc" "compresses old logs"
assert_file_exists "$TEST_TMP/logs/old.log.gz" "gzip creates the compressed file"
assert_file_missing "$TEST_TMP/logs/old.log" "gzip removes the original"
assert_file_exists "$TEST_TMP/logs/fresh.log" "leaves fresh logs alone"
assert_file_exists "$TEST_TMP/logs/expired.log.gz" "does not delete when deletion is disabled"

output=$("$ROOT/maintenance/log-rotate.sh" --config /dev/null --dir "$TEST_TMP/logs" \
    --compress-after 365 --delete-after 30 --yes 2>&1)
rc=$?
assert_rc 0 "$rc" "deletes expired logs"
assert_file_missing "$TEST_TMP/logs/expired.log.gz" "deletes a log past retention"
assert_file_exists "$TEST_TMP/logs/old.log.gz" "keeps a compressed log within retention"

echo "  tmp-purge"
mkdir -p "$TEST_TMP/tmp"
echo "old" >"$TEST_TMP/tmp/old"
touch -d '10 days ago' "$TEST_TMP/tmp/old"
echo "new" >"$TEST_TMP/tmp/new"

output=$("$ROOT/maintenance/tmp-purge.sh" --config /dev/null --dir "$TEST_TMP/tmp" \
    --days 7 --yes --dry-run 2>&1)
rc=$?
assert_rc 0 "$rc" "dry-run succeeds"
assert_contains "$output" "would delete" "dry-run lists the file"
assert_file_exists "$TEST_TMP/tmp/old" "dry-run keeps the file"

output=$("$ROOT/maintenance/tmp-purge.sh" --config /dev/null --dir "$TEST_TMP/tmp" \
    --days 7 --yes 2>&1)
rc=$?
assert_rc 0 "$rc" "purges old files"
assert_file_missing "$TEST_TMP/tmp/old" "deletes the old file"
assert_file_exists "$TEST_TMP/tmp/new" "keeps the new file"

mkdir -p "$TEST_TMP/tmp/empty-old"
touch -d '10 days ago' "$TEST_TMP/tmp/empty-old"
"$ROOT/maintenance/tmp-purge.sh" --config /dev/null --dir "$TEST_TMP/tmp" \
    --days 7 --dirs --yes 2>/dev/null
assert_file_missing "$TEST_TMP/tmp/empty-old" "removes old empty directories with --dirs"

output=$("$ROOT/maintenance/tmp-purge.sh" --config /dev/null --dir / --dry-run --yes 2>&1)
rc=$?
assert_rc 1 "$rc" "refuses to purge /"
assert_contains "$output" "refusing to purge /" "explains why / is refused"

echo "  user-cleanup"
mkdir -p "$TEST_TMP/home/alice" "$TEST_TMP/home/orphan"
echo "data" >"$TEST_TMP/home/alice/file"
cat >"$TEST_TMP/passwd" <<EOF
alice:x:1001:1001::${TEST_TMP}/home/alice:/bin/bash
bob:x:1002:1002::${TEST_TMP}/home/bob:/usr/sbin/nologin
EOF
output=$("$ROOT/maintenance/user-cleanup.sh" --config /dev/null \
    --passwd "$TEST_TMP/passwd" --home-root "$TEST_TMP/home" --no-packages 2>&1)
rc=$?
assert_rc 0 "$rc" "prints the account report"
assert_contains "$output" "alice" "lists a human account"
assert_not_contains "$output" "bob" "skips accounts with a nologin shell"
assert_contains "$output" "orphan" "lists an orphaned home directory"

output=$("$ROOT/maintenance/user-cleanup.sh" --config /dev/null \
    --passwd "$TEST_TMP/passwd" --home-root "$TEST_TMP/home" --no-packages \
    --remove alice --yes 2>&1)
rc=$?
assert_rc 1 "$rc" "refuses destructive actions against a test passwd file"
assert_contains "$output" "only work with /etc/passwd" "explains the passwd-file restriction"

finish
