#!/usr/bin/env bats

# Sources cpu-layout.sh in a clean subshell with a fake PID 1 status file and
# fake cgroup files.

LIB="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/cpu-layout.sh"

setup() {
    TMPD="$(mktemp -d)"
}

teardown() {
    rm -rf "$TMPD"
}

# Usage: _layout <cpu.max contents> <Cpus_allowed_list> <expression>
_layout() {
    echo "$1" > "$TMPD/cpu.max"
    printf 'Name:\tinit\nCpus_allowed_list:\t%s\n' "$2" > "$TMPD/status"
    env -i PATH="$PATH" HOME="$HOME" \
        _CPU_STATUS="$TMPD/status" _CPU_SNAPSHOT="${SNAPSHOT:-/nonexistent}" _CPU_SYSFS="${SYSFS:-/nonexistent}" \
        _CGROUP_V2_CPU_MAX="$TMPD/cpu.max" \
        _CGROUP_V1_QUOTA=/nonexistent _CGROUP_V1_PERIOD=/nonexistent \
        bash --norc --noprofile -c "source '$LIB'; $3"
}

@test "sparse cpuset, no quota: usable = allowed list" {
    run _layout "max 100000" "1-28,32-63,65-92,96-127" \
        'cpu_usable_cores | { mapfile -t a; echo "${#a[@]} ${a[0]} ${a[-1]}"; }'
    [ "$output" = "120 1 127" ]
}

@test "dev pod split: shell 1-8, job the other 112" {
    run _layout "max 100000" "1-28,32-63,65-92,96-127" 'cpu_shell_cores'
    [ "$output" = "1-8" ]
    run _layout "max 100000" "1-28,32-63,65-92,96-127" 'cpu_job_cores'
    [ "$output" = "9-28,32-63,65-92,96-127" ]
    run _layout "max 100000" "1-28,32-63,65-92,96-127" 'cpu_list_count "$(cpu_job_cores)"'
    [ "$output" = "112" ]
}

@test "quota smaller than cpuset: first N allowed cores, no split" {
    run _layout "800000 100000" "0-63" 'cpu_shell_cores'
    [ "$output" = "0-7" ]
    run _layout "800000 100000" "0-63" 'cpu_job_cores'
    [ "$output" = "0-7" ]
}

@test "exactly CPU_SPLIT_MIN cores splits; one fewer does not" {
    run _layout "max 100000" "0-31" 'echo "$(cpu_shell_cores) $(cpu_job_cores)"'
    [ "$output" = "0-7 8-31" ]
    run _layout "max 100000" "0-30" 'echo "$(cpu_shell_cores) $(cpu_job_cores)"'
    [ "$output" = "0-30 0-30" ]
}

@test "quota rounds down and floors at 1" {
    run _layout "250000 100000" "0-63" 'cpu_shell_cores'
    [ "$output" = "0-1" ]
    run _layout "50000 100000" "0-63" 'cpu_shell_cores'
    [ "$output" = "0" ]
}

@test "quota larger than cpuset is capped at cpuset size" {
    run _layout "6400000 100000" "0-3" 'cpu_shell_cores'
    [ "$output" = "0-3" ]
}

@test "cpu_list_count counts ranges and singletons" {
    run _layout "max 100000" "0-3" 'cpu_list_count 1-8,10,12-13'
    [ "$output" = "11" ]
}

@test "cpu_export_threads exports every thread var" {
    run _layout "max 100000" "0-3" \
        'cpu_export_threads 5; [ "${#CPU_THREAD_VARS[@]}" = 13 ]; bash -c "echo \$OMP_NUM_THREADS \$JULIA_NUM_THREADS"'
    [ "$status" -eq 0 ]
    [ "$output" = "5 5" ]
}

@test "singletons and ranges compress correctly" {
    run _layout "max 100000" "1,3-4,6,8-9" 'cpu_shell_cores'
    [ "$output" = "1,3-4,6,8-9" ]
}

@test "snapshot wins over a pinned PID 1 status" {
    echo "1-28,32-63,65-92,96-127" > "$TMPD/snap"
    SNAPSHOT="$TMPD/snap" run _layout "max 100000" "1-8" 'cpu_list_count "$(cpu_job_cores)"'
    [ "$output" = "112" ]
}

@test "no snapshot: falls back to PID 1 status" {
    run _layout "max 100000" "1-8" 'cpu_job_cores'
    [ "$output" = "1-8" ]
}

@test "empty snapshot: falls back to PID 1 status" {
    : > "$TMPD/snap"
    SNAPSHOT="$TMPD/snap" run _layout "max 100000" "1-8" 'cpu_job_cores'
    [ "$output" = "1-8" ]
}

# Usage: _fake_sysfs <packages> <cores-per-package> <threads>  (siblings n, n+N, ...)
_fake_sysfs() {
    local p=$1 c=$2 t=$3 total=$(( $1 * $2 * $3 )) n core i sib
    local half=$(( total / t ))
    SYSFS="$TMPD/sys"
    for (( n = 0; n < total; n++ )); do
        core=$(( n % half ))
        sib=$(for (( i = 0; i < t; i++ )); do echo $(( core + i * half )); done | paste -sd, -)
        mkdir -p "$SYSFS/cpu$n/topology"
        echo "$sib" > "$SYSFS/cpu$n/topology/core_cpus_list"
        echo $(( core / c )) > "$SYSFS/cpu$n/topology/physical_package_id"
    done
}

@test "SMT dev pod: shell is whole cores 1-4,65-68; job is the rest" {
    _fake_sysfs 2 32 2
    export SYSFS
    run _layout "max 100000" "1-28,32-63,65-92,96-127" 'cpu_shell_cores'
    [ "$output" = "1-4,65-68" ]
    run _layout "max 100000" "1-28,32-63,65-92,96-127" 'cpu_job_cores'
    [ "$output" = "5-28,32-63,69-92,96-127" ]
    run _layout "max 100000" "1-28,32-63,65-92,96-127" 'cpu_list_count "$(cpu_job_cores)"'
    [ "$output" = "112" ]
}

@test "SMT: thread_siblings_list is the fallback for core_cpus_list" {
    _fake_sysfs 2 32 2
    for f in "$TMPD"/sys/cpu*/topology/core_cpus_list; do mv "$f" "${f%core_cpus_list}thread_siblings_list"; done
    export SYSFS
    run _layout "max 100000" "1-28,32-63,65-92,96-127" 'cpu_shell_cores'
    [ "$output" = "1-4,65-68" ]
}

@test "no SMT sysfs: same as without topology" {
    _fake_sysfs 2 32 1
    export SYSFS
    run _layout "max 100000" "1-28,32-63,65-92,96-127" 'cpu_shell_cores'
    [ "$output" = "1-8" ]
}
