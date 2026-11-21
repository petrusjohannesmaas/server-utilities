#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"

fake_bin="$TEST_TMP/fake-backup-bin"
mkdir -p "$fake_bin" "$TEST_TMP/src" "$TEST_TMP/destination"
echo "backup data" >"$TEST_TMP/src/data.txt"
printf 'correct horse battery staple\n' >"$TEST_TMP/passphrase"
chmod 600 "$TEST_TMP/passphrase"

cat >"$fake_bin/rsync" <<'EOF'
#!/usr/bin/env bash
args=("$@")
src=${args[-2]}
cp -- "$src" "$FAKE_DEST/$(basename -- "$src")"
EOF
chmod +x "$fake_bin/rsync"

cat >"$fake_bin/rclone" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == copyto ]]; then
    cp -- "$2" "$FAKE_DEST/$(basename -- "$3")"
fi
EOF
chmod +x "$fake_bin/rclone"

echo "  remote-sync with rsync"
output=$(PATH="$fake_bin:$PATH" FAKE_DEST="$TEST_TMP/destination" \
    "$ROOT/backup/remote-sync.sh" --config /dev/null \
    --source "$TEST_TMP/src" --remote fake:/uploads/ --backend rsync \
    --passphrase-file "$TEST_TMP/passphrase" --work-dir "$TEST_TMP/work" \
    --keep-local 2>&1)
rc=$?
assert_rc 0 "$rc" "encrypts and uploads a source directory"
archive=$(find "$TEST_TMP/work" -maxdepth 1 -name '*.tar.gz.enc' | head -n 1)
assert_file_exists "$archive" "keeps the local archive with --keep-local"
assert_file_exists "$archive.sha256" "writes a local checksum"
uploaded=$(find "$TEST_TMP/destination" -maxdepth 1 -name '*.tar.gz.enc' | head -n 1)
assert_file_exists "$uploaded" "uploads the encrypted archive"
assert_file_exists "$uploaded.sha256" "uploads the checksum"
assert_contains "$output" "fake:/uploads/" "prints the remote location"

echo "  verify-backup"
output=$("$ROOT/backup/verify-backup.sh" --config /dev/null --file "$archive" \
    --passphrase-file "$TEST_TMP/passphrase" --test-restore 2>&1)
rc=$?
assert_rc 0 "$rc" "verifies a good backup"
assert_contains "$output" "checksum=OK" "checks the SHA-256 sidecar"
assert_contains "$output" "restore=OK" "extracts the archive"
assert_contains "$output" "entries=2" "counts the archived entries"

cp "$archive" "$TEST_TMP/corrupt.tar.gz.enc"
truncate -s 10 "$TEST_TMP/corrupt.tar.gz.enc"
output=$("$ROOT/backup/verify-backup.sh" --config /dev/null \
    --file "$TEST_TMP/corrupt.tar.gz.enc" --passphrase-file "$TEST_TMP/passphrase" 2>&1)
rc=$?
assert_rc 1 "$rc" "rejects a corrupt backup"

printf 'wrong passphrase\n' >"$TEST_TMP/wrong-passphrase"
chmod 600 "$TEST_TMP/wrong-passphrase"
output=$("$ROOT/backup/verify-backup.sh" --config /dev/null --file "$archive" \
    --passphrase-file "$TEST_TMP/wrong-passphrase" 2>&1)
rc=$?
assert_rc 1 "$rc" "rejects the wrong passphrase"

mkdir -p "$TEST_TMP/verifydir"
cp "$archive" "$archive.sha256" "$TEST_TMP/verifydir/"
output=$("$ROOT/backup/verify-backup.sh" --config /dev/null \
    --dir "$TEST_TMP/verifydir" --passphrase-file "$TEST_TMP/passphrase" 2>&1)
rc=$?
assert_rc 0 "$rc" "verifies every archive in a directory"

echo "  remote-sync with rclone"
rm -rf "$TEST_TMP/destination-rclone"
mkdir -p "$TEST_TMP/destination-rclone"
output=$(PATH="$fake_bin:$PATH" FAKE_DEST="$TEST_TMP/destination-rclone" \
    "$ROOT/backup/remote-sync.sh" --config /dev/null \
    --source "$TEST_TMP/src" --remote fake:uploads/ --backend rclone \
    --passphrase-file "$TEST_TMP/passphrase" --work-dir "$TEST_TMP/work-rclone" 2>&1)
rc=$?
assert_rc 0 "$rc" "uploads with rclone"
assert_eq 1 "$(find "$TEST_TMP/destination-rclone" -maxdepth 1 -name '*.tar.gz.enc' | wc -l)" \
    "copies the archive to the rclone destination"
assert_file_missing "$(find "$TEST_TMP/work-rclone" -maxdepth 1 -name '*.enc' 2>/dev/null | head -n 1)" \
    "removes the local archive without --keep-local"

echo "  remote-sync dry-run"
output=$("$ROOT/backup/remote-sync.sh" --config /dev/null \
    --source "$TEST_TMP/src" --remote fake:/uploads/ --backend rsync \
    --passphrase-file "$TEST_TMP/passphrase" --work-dir "$TEST_TMP/work-dry" \
    --dry-run 2>&1)
rc=$?
assert_rc 0 "$rc" "dry-run succeeds without ssh"
assert_contains "$output" "openssl enc" "prints the encryption command"
assert_file_missing "$TEST_TMP/work-dry" "dry-run does not create the work directory"

finish
