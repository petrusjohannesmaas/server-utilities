#!/usr/bin/env bash
# Run every tests/test_*.sh script and report a summary.

set -uo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd -- "$root" || exit 1

total=0
failed=0
for test in tests/test_*.sh; do
    [[ -f $test ]] || continue
    total=$((total + 1))
    printf '\n== %s\n' "$(basename -- "$test")"
    if bash "$test"; then
        :
    else
        failed=$((failed + 1))
        printf 'FAILED: %s\n' "$test"
    fi
done

printf '\n%s test file(s), %s failed\n' "$total" "$failed"
((failed == 0))
