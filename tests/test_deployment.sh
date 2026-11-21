#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"

echo "  config-sync"
fake_bin="$TEST_TMP/fake-sync-bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/rsync" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_RSYNC_LOG"
exit 0
EOF
chmod +x "$fake_bin/rsync"

echo "payload" >"$TEST_TMP/payload.txt"
cat >"$TEST_TMP/sync.conf" <<'EOF'
# test manifest
payload.txt | fakehost | /etc/payload.txt
EOF
log="$TEST_TMP/rsync.log"
output=$(PATH="$fake_bin:$PATH" FAKE_RSYNC_LOG="$log" \
    "$ROOT/deployment/config-sync.sh" --config /dev/null --manifest "$TEST_TMP/sync.conf" \
    --yes 2>&1)
rc=$?
assert_rc 0 "$rc" "syncs a manifest entry"
assert_file_contains "$log" "payload.txt" "passes the local path to rsync"
assert_file_contains "$log" "fakehost:/etc/payload.txt" "passes the remote path to rsync"

: >"$log"
output=$(PATH="$fake_bin:$PATH" FAKE_RSYNC_LOG="$log" \
    "$ROOT/deployment/config-sync.sh" --config /dev/null --manifest "$TEST_TMP/sync.conf" \
    --yes --dry-run 2>&1)
rc=$?
assert_rc 0 "$rc" "dry-run succeeds"
assert_file_contains "$log" "--dry-run" "dry-run passes --dry-run to rsync"

: >"$log"
output=$(PATH="$fake_bin:$PATH" FAKE_RSYNC_LOG="$log" \
    "$ROOT/deployment/config-sync.sh" --config /dev/null --manifest "$TEST_TMP/sync.conf" \
    --yes --host otherhost 2>&1)
rc=$?
assert_rc 0 "$rc" "a host filter with no matches is not an error"
assert_eq "" "$(cat "$log")" "a host filter skips other hosts"

mkdir -p "$TEST_TMP/fakehome"
echo "home payload" >"$TEST_TMP/fakehome/dotfile"
cat >"$TEST_TMP/home-sync.conf" <<'EOF'
~/dotfile | fakehost | /home/deploy/.dotfile
EOF
: >"$log"
output=$(HOME="$TEST_TMP/fakehome" PATH="$fake_bin:$PATH" FAKE_RSYNC_LOG="$log" \
    "$ROOT/deployment/config-sync.sh" --config /dev/null --manifest "$TEST_TMP/home-sync.conf" \
    --yes 2>&1)
rc=$?
assert_rc 0 "$rc" "expands a home-relative local path"
assert_file_contains "$log" "$TEST_TMP/fakehome/dotfile" "passes the expanded home path to rsync"

echo "  snapshot"
mkdir -p "$TEST_TMP/snap-src/sub"
echo "hello" >"$TEST_TMP/snap-src/sub/file.txt"
output=$("$ROOT/deployment/snapshot.sh" --config /dev/null \
    --path "$TEST_TMP/snap-src" --output-dir "$TEST_TMP/snaps" \
    --name test --keep 1 2>&1)
rc=$?
assert_rc 0 "$rc" "creates a snapshot"
assert_file_exists "$TEST_TMP/snaps/test.tar.gz" "writes the tarball"
assert_file_exists "$TEST_TMP/snaps/test.tar.gz.sha256" "writes a checksum"
assert_file_exists "$TEST_TMP/snaps/test.tar.gz.manifest" "writes a manifest"
listing=$(tar -tzf "$TEST_TMP/snaps/test.tar.gz")
assert_contains "$listing" "snap-src/sub/file.txt" "archives the requested path"
(cd "$TEST_TMP/snaps" && sha256sum -c test.tar.gz.sha256 >/dev/null 2>&1)
assert_rc 0 "$?" "the checksum verifies"
assert_file_contains "$TEST_TMP/snaps/test.tar.gz.manifest" "host=" "the manifest names the host"

sleep 1
"$ROOT/deployment/snapshot.sh" --config /dev/null \
    --path "$TEST_TMP/snap-src" --output-dir "$TEST_TMP/snaps" \
    --name test --keep 1 2>/dev/null
archives=$(find "$TEST_TMP/snaps" -maxdepth 1 -name '*.tar.gz' | wc -l)
assert_eq 1 "$archives" "prunes old snapshots"

"$ROOT/deployment/snapshot.sh" --config /dev/null \
    --path "$TEST_TMP/snap-src" --output-dir "$TEST_TMP/snaps" \
    --name plain --compression none 2>/dev/null
assert_file_exists "$TEST_TMP/snaps/plain.tar" "supports uncompressed snapshots"

output=$("$ROOT/backup/verify-backup.sh" --config /dev/null \
    --file "$TEST_TMP/snaps/plain.tar" 2>&1)
rc=$?
assert_rc 0 "$rc" "verify-backup accepts a plain tar snapshot"
assert_contains "$output" "checksum=OK" "verify-backup finds the snapshot checksum"

output=$("$ROOT/deployment/snapshot.sh" --config /dev/null --dry-run \
    --path "$TEST_TMP/snap-src" --output-dir "$TEST_TMP/snaps-dry" --name dry 2>&1)
rc=$?
assert_rc 0 "$rc" "snapshot dry-run succeeds"
assert_contains "$output" "tar" "snapshot dry-run prints the tar command"
assert_file_missing "$TEST_TMP/snaps-dry" "snapshot dry-run does not create the output directory"

echo "  rollback"
echo "v1" >"$TEST_TMP/conf.txt"
output=$("$ROOT/deployment/rollback.sh" save testfile "$TEST_TMP/conf.txt" \
    --dir "$TEST_TMP/store" --keep 5 2>&1)
rc=$?
assert_rc 0 "$rc" "saves a file"
assert_file_exists "$TEST_TMP/store/testfile" "creates the version store"

echo "v2" >"$TEST_TMP/conf.txt"
"$ROOT/deployment/rollback.sh" restore testfile --dir "$TEST_TMP/store" \
    --target "$TEST_TMP/conf.txt" --yes --no-save-current 2>/dev/null
rc=$?
assert_rc 0 "$rc" "restores a file"
assert_eq "v1" "$(cat "$TEST_TMP/conf.txt")" "restores the saved content"

echo "v3" >"$TEST_TMP/conf.txt"
"$ROOT/deployment/rollback.sh" restore testfile --dir "$TEST_TMP/store" \
    --target "$TEST_TMP/conf.txt" --yes 2>/dev/null
rc=$?
assert_rc 0 "$rc" "restores and saves the current target"
saved_versions=$(find "$TEST_TMP/store/testfile" -mindepth 1 -maxdepth 1 -type d | wc -l)
assert_eq 2 "$saved_versions" "keeps the pre-restore version"

output=$("$ROOT/deployment/rollback.sh" list testfile --dir "$TEST_TMP/store" 2>/dev/null)
assert_contains "$output" "VERSION" "lists the stored versions"
output=$("$ROOT/deployment/rollback.sh" show testfile --dir "$TEST_TMP/store" 2>/dev/null)
assert_contains "$output" "payload" "shows the stored payload"

mkdir -p "$TEST_TMP/confdir"
echo "one" >"$TEST_TMP/confdir/a.txt"
echo "remove" >"$TEST_TMP/confdir/remove.txt"
"$ROOT/deployment/rollback.sh" save testdir "$TEST_TMP/confdir" \
    --dir "$TEST_TMP/store" --keep 5 2>/dev/null
echo "changed" >"$TEST_TMP/confdir/a.txt"
rm -f "$TEST_TMP/confdir/remove.txt"
echo "extra" >"$TEST_TMP/confdir/extra.txt"
"$ROOT/deployment/rollback.sh" restore testdir --dir "$TEST_TMP/store" \
    --target "$TEST_TMP/confdir" --yes --no-save-current 2>/dev/null
rc=$?
assert_rc 0 "$rc" "restores a directory"
assert_eq "one" "$(cat "$TEST_TMP/confdir/a.txt")" "restores changed files"
assert_file_exists "$TEST_TMP/confdir/remove.txt" "restores deleted files"
assert_file_missing "$TEST_TMP/confdir/extra.txt" "removes files added after the save"

echo "v3" >"$TEST_TMP/conf.txt"
"$ROOT/deployment/rollback.sh" restore testfile --dir "$TEST_TMP/store" \
    --target "$TEST_TMP/conf.txt" --yes --no-save-current --dry-run 2>/dev/null
assert_eq "v3" "$(cat "$TEST_TMP/conf.txt")" "dry-run does not change the target"

echo "p1" >"$TEST_TMP/prune.txt"
"$ROOT/deployment/rollback.sh" save prune "$TEST_TMP/prune.txt" \
    --dir "$TEST_TMP/store" --keep 2 2>/dev/null
sleep 1
echo "p2" >"$TEST_TMP/prune.txt"
"$ROOT/deployment/rollback.sh" save prune "$TEST_TMP/prune.txt" \
    --dir "$TEST_TMP/store" --keep 2 2>/dev/null
sleep 1
echo "p3" >"$TEST_TMP/prune.txt"
"$ROOT/deployment/rollback.sh" save prune "$TEST_TMP/prune.txt" \
    --dir "$TEST_TMP/store" --keep 2 2>/dev/null
versions=$(find "$TEST_TMP/store/prune" -mindepth 1 -maxdepth 1 -type d | wc -l)
assert_eq 2 "$versions" "prunes to the requested version count"

finish
