#!/usr/bin/env bash
# Helpers shared by the test scripts. Source this file from each test.

set -uo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export ROOT
if [[ -z ${TMPDIR:-} && -d /tmp/opencode ]]; then
    TMP_BASE=/tmp/opencode
else
    TMP_BASE=${TMPDIR:-/tmp}
fi
mkdir -p -- "$TMP_BASE"
TEST_TMP=$(mktemp -d "$TMP_BASE/server-utils-test.XXXXXX")
trap 'rm -rf -- "$TEST_TMP"' EXIT

FAILS=0
CHECKS=0

ok() {
    CHECKS=$((CHECKS + 1))
    printf '    ok - %s\n' "$1"
}

not_ok() {
    CHECKS=$((CHECKS + 1))
    FAILS=$((FAILS + 1))
    printf '    not ok - %s\n' "$1"
    if (($# > 1)); then
        printf '      %s\n' "$2"
    fi
}

assert_eq() {
    local expected=$1 actual=$2 message=$3
    if [[ $expected == "$actual" ]]; then
        ok "$message"
    else
        not_ok "$message" "expected [$expected], got [$actual]"
    fi
}

assert_contains() {
    local haystack=$1 needle=$2 message=$3
    if [[ $haystack == *"$needle"* ]]; then
        ok "$message"
    else
        not_ok "$message" "output does not contain [$needle]"
    fi
}

assert_not_contains() {
    local haystack=$1 needle=$2 message=$3
    if [[ $haystack != *"$needle"* ]]; then
        ok "$message"
    else
        not_ok "$message" "output unexpectedly contains [$needle]"
    fi
}

assert_rc() {
    local expected=$1 actual=$2 message=$3
    if [[ $expected == "$actual" ]]; then
        ok "$message"
    else
        not_ok "$message" "expected exit $expected, got $actual"
    fi
}

assert_file_exists() {
    if [[ -e $1 ]]; then
        ok "$2"
    else
        not_ok "$2" "missing file $1"
    fi
}

assert_file_missing() {
    if [[ ! -e $1 ]]; then
        ok "$2"
    else
        not_ok "$2" "$1 should not exist"
    fi
}

assert_file_contains() {
    local file=$1 needle=$2 message=$3
    if [[ -f $file ]] && grep -qF -- "$needle" "$file"; then
        ok "$message"
    else
        not_ok "$message" "$file does not contain [$needle]"
    fi
}

finish() {
    printf '    %s check(s), %s failure(s)\n' "$CHECKS" "$FAILS"
    ((FAILS == 0))
}
