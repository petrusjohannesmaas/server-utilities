#!/usr/bin/env bash
# shellcheck source=helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"

echo "  benchmark"
"$ROOT/benchmarking/benchmark.sh" --help >/dev/null 2>&1
assert_rc 0 "$?" "help succeeds"

output=$("$ROOT/benchmarking/benchmark.sh" --dry-run --output-dir "$TEST_TMP/bench" 2>&1)
rc=$?
assert_rc 0 "$rc" "dry-run succeeds without sysbench"
assert_contains "$output" "sysbench cpu" "prints the CPU benchmark command"
assert_contains "$output" "sysbench fileio" "prints the file I/O commands"
assert_file_missing "$TEST_TMP/bench" "dry-run does not create the output directory"

output=$("$ROOT/benchmarking/benchmark.sh" --threads 0 2>&1)
rc=$?
assert_rc 2 "$rc" "rejects zero threads"

output=$("$ROOT/benchmarking/benchmark.sh" --file-size nonsense 2>&1)
rc=$?
assert_rc 2 "$rc" "rejects an invalid file size"

finish
