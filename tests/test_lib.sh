#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"
# shellcheck source=../shared/lib.sh
source "$ROOT/shared/lib.sh"

config="$TEST_TMP/server-utils.conf"
cat >"$config" <<'EOF'
FOO=bar
QUOTED="hello world"
SINGLE='single value'
HASH="value#notcomment"
PLAIN=value # trailing comment
EMPTY=
EOF

su_load_config "$config" 2>/dev/null

assert_eq "bar" "$(su_conf FOO default)" "reads a plain value"
assert_eq "hello world" "$(su_conf QUOTED)" "reads a double-quoted value"
assert_eq "single value" "$(su_conf SINGLE)" "reads a single-quoted value"
assert_eq "value#notcomment" "$(su_conf HASH)" "keeps # inside quotes"
assert_eq "value" "$(su_conf PLAIN)" "strips an inline comment"
assert_eq "" "$(su_conf EMPTY fallback)" "keeps an explicitly empty value"
assert_eq "fallback" "$(su_conf MISSING fallback)" "uses the default for a missing key"

export FOO=from_environment
assert_eq "from_environment" "$(su_conf FOO default)" "environment overrides the config file"
unset FOO

assert_eq "0 B" "$(su_human_bytes 0)" "formats zero bytes"
assert_eq "1.0 KiB" "$(su_human_bytes 1024)" "formats KiB"
assert_eq "1.5 KiB" "$(su_human_bytes 1536)" "formats fractional KiB"
assert_eq "1.0 MiB" "$(su_human_bytes 1048576)" "formats MiB"

SU_DRY_RUN=1
su_run touch "$TEST_TMP/dry-run-file" 2>/dev/null
assert_file_missing "$TEST_TMP/dry-run-file" "su_run does not run commands in dry-run mode"

SU_DRY_RUN=0
su_run touch "$TEST_TMP/real-file" 2>/dev/null
assert_file_exists "$TEST_TMP/real-file" "su_run runs commands normally"

finish
