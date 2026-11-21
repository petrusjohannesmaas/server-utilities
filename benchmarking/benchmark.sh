#!/usr/bin/env bash
# Run sysbench CPU, memory and file I/O benchmarks.

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shared/lib.sh
source "$script_dir/../shared/lib.sh"

usage() {
    cat <<'EOF'
Usage: benchmark [OPTIONS]

Runs sysbench CPU, memory and file I/O tests and writes the results to a
timestamped text file. File I/O runs in a temporary directory under the output
directory and removes its test files afterwards.

Options:
  --output-dir DIR    Where to write the report (default: state/benchmarks)
  --threads N         Threads for CPU and memory tests (default: CPU count)
  --file-size SIZE    File I/O test size (default: 2G)
  --no-hardware       Skip the hardware information section
  -n, --dry-run       Print the commands without running them
  -v, --verbose       Verbose logging
  -q, --quiet         Only log warnings and errors
  -h, --help          Show this help

Requires sysbench. lshw is used for hardware details when installed, with
uname and lscpu as fallbacks.

Exit codes: 0 benchmarks completed, 1 one or more tests failed, 2 usage error.
EOF
}

output_dir=""
threads=""
file_size=""
show_hardware=1

while (($#)); do
    case $1 in
        --output-dir)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--output-dir needs a path"
            output_dir=$2
            shift
            ;;
        --threads)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--threads needs a number"
            threads=$2
            shift
            ;;
        --file-size)
            [[ $# -ge 2 && -n $2 ]] || su_die_usage "--file-size needs a size"
            file_size=$2
            shift
            ;;
        --no-hardware) show_hardware=0 ;;
        -n | --dry-run) SU_DRY_RUN=1 ;;
        -v | --verbose) SU_VERBOSE=1 ;;
        -q | --quiet) SU_QUIET=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            su_die_usage "unknown option: $1"
            ;;
    esac
    shift
done

[[ -n $output_dir ]] || output_dir="${XDG_STATE_HOME:-$HOME/.local/state}/server-utils/benchmarks"
[[ -n $threads ]] || threads=$(nproc 2>/dev/null || echo 1)
[[ -n $file_size ]] || file_size="2G"

su_require_uint "--threads" "$threads"
((threads > 0)) || su_die_usage "--threads must be greater than zero"
[[ $file_size =~ ^[0-9]+[KMG]?$ ]] || su_die_usage "--file-size must look like 512M or 2G"
su_require_cmd awk date mkdir readlink rm uname

output_dir=$(readlink -f -- "$output_dir")
output="$output_dir/benchmark_$(date '+%Y-%m-%d_%H-%M-%S').txt"
work_dir="$output_dir/.fileio.$$"
failures=0

run_step() {
    local name=$1
    shift
    if ((SU_DRY_RUN)); then
        printf '+ %s\n' "$name" >&2
        printf '+' >&2
        printf ' %q' "$@" >&2
        printf '\n' >&2
        return 0
    fi
    su_info "$name"
    local rc=0
    if "$@" >>"$output" 2>&1; then
        return 0
    else
        rc=$?
    fi
    failures=$((failures + 1))
    su_error "$name failed with exit code $rc"
    printf '\n### %s FAILED (exit %s)\n' "$name" "$rc" >>"$output"
    return 0
}

if ((SU_DRY_RUN)); then
    printf 'would write %s\n' "$output"
    printf '+ cd %q\n' "$work_dir"
    printf '+ sysbench fileio cleanup\n'
    printf '+ sysbench fileio --file-total-size=%s --file-num=128 prepare\n' "$file_size"
    printf '+ sysbench fileio --file-test-mode=seqwr run\n'
    printf '+ sysbench fileio --file-test-mode=rndrw run\n'
    printf '+ sysbench fileio cleanup\n'
    printf '+ sysbench cpu --threads=%s run\n' "$threads"
    printf '+ sysbench memory --threads=%s run\n' "$threads"
    exit 0
fi

su_require_cmd sysbench
mkdir -p -- "$output_dir"
cat >"$output" <<EOF
System Benchmark Report - $(date)
==================================
Host: $(uname -n)
Kernel: $(uname -srm)
CPU: $(awk -F: '/model name/ { sub(/^ +/, "", $2); print $2; exit }' /proc/cpuinfo)
Threads: $threads
File I/O size: $file_size

EOF

run_step "CPU benchmark" sysbench cpu --threads="$threads" run
run_step "Memory benchmark" sysbench memory --threads="$threads" run

mkdir -p -- "$work_dir"
trap 'rm -rf -- "$work_dir"' EXIT
{
    printf '\n### Disk Performance ###\n'
} >>"$output"

fileio() {
    (cd -- "$work_dir" && sysbench fileio --file-total-size="$file_size" --file-num=128 "$@")
}

run_step "File I/O cleanup (before)" fileio cleanup
run_step "File I/O prepare" fileio prepare
run_step "File I/O sequential write" fileio --file-test-mode=seqwr run
run_step "File I/O random read/write" fileio --file-test-mode=rndrw run
run_step "File I/O cleanup (after)" fileio cleanup

if ((show_hardware)); then
    printf '\n### Hardware Information ###\n' >>"$output"
    if su_have_cmd lshw; then
        lshw -short >>"$output" 2>&1 || true
    else
        {
            uname -a
            if su_have_cmd lscpu; then
                lscpu
            fi
        } >>"$output" 2>&1 || true
    fi
fi

printf '\nBenchmark complete. Results saved in %s\n' "$output"
if ((failures > 0)); then
    su_error "$failures benchmark step(s) failed"
    exit 1
fi
