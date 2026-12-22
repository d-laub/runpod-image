#!/usr/bin/env bats
bats_require_minimum_version 1.5.0

# All tests source the script in a clean subshell with:
#   - fake cgroup files written to a tmpdir
#   - cgroup path overrides passed via env vars (_CGROUP_V2_CPU_MAX etc.)
#   - a no-op taskset binary injected at the front of PATH

GENERIC="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
SCRIPT="$GENERIC/cgroup-threads.sh"
# Library path and PID 1 status are overridden so tests don't need the image.
export _CPU_LAYOUT="$GENERIC/cpu-layout.sh"

setup() {
    TMPD="$(mktemp -d)"
    mkdir -p "$TMPD/bin" "$TMPD/v2" "$TMPD/v1/cpu"
    # No-op taskset so the script doesn't try to set affinity on the test PID
    printf '#!/bin/sh\necho "$@" >> "%s/taskset.log"\nexit 0\n' "$TMPD" > "$TMPD/bin/taskset"
    chmod +x "$TMPD/bin/taskset"
    export _SAVED_PATH="$PATH"
    export PATH="$TMPD/bin:$PATH"
    # Default layout: 64 allowed cores 0-63
    printf 'Cpus_allowed_list:\t0-63\n' > "$TMPD/status"
    export _CPU_STATUS="$TMPD/status"
}

teardown() {
    rm -rf "$TMPD"
    export PATH="$_SAVED_PATH"
    unset _SAVED_PATH
}

# Source the script in a clean subshell and print OMP_NUM_THREADS.
# Usage: _run v2_cpu_max_file v1_quota_file v1_period_file
_run() {
    env -i \
        _CPU_LAYOUT="$_CPU_LAYOUT" _CPU_STATUS="$_CPU_STATUS" _CPU_SYSFS=/nonexistent \
        PATH="$PATH" \
        HOME="$HOME" \
        _CGROUP_V2_CPU_MAX="$1" \
        _CGROUP_V1_QUOTA="$2" \
        _CGROUP_V1_PERIOD="$3" \
        bash --norc --noprofile -c "source '$SCRIPT'; printf '%s' \"\$OMP_NUM_THREADS\""
}

@test "cgroup v2: quota/period yields correct thread count" {
    echo "400000 100000" > "$TMPD/v2/cpu.max"
    result=$(_run "$TMPD/v2/cpu.max" /nonexistent /nonexistent)
    [ "$result" = "4" ]
}

@test "cgroup v2: fractional quota rounds down" {
    # 2.5 cores → 2 threads. Rounding up would over-subscribe the quota and
    # reintroduce the CFS throttling this script exists to prevent.
    echo "250000 100000" > "$TMPD/v2/cpu.max"
    result=$(_run "$TMPD/v2/cpu.max" /nonexistent /nonexistent)
    [ "$result" = "2" ]
}

@test "cgroup v2: quota=max falls through to v1" {
    echo "max 100000" > "$TMPD/v2/cpu.max"
    echo "800000" > "$TMPD/v1/cpu/quota"
    echo "100000" > "$TMPD/v1/cpu/period"
    result=$(_run "$TMPD/v2/cpu.max" "$TMPD/v1/cpu/quota" "$TMPD/v1/cpu/period")
    [ "$result" = "8" ]
}

@test "cgroup v1: positive quota yields correct thread count" {
    echo "200000" > "$TMPD/v1/cpu/quota"
    echo "100000" > "$TMPD/v1/cpu/period"
    result=$(_run /nonexistent "$TMPD/v1/cpu/quota" "$TMPD/v1/cpu/period")
    [ "$result" = "2" ]
}

@test "cgroup v1: fractional quota rounds down" {
    echo "250000" > "$TMPD/v1/cpu/quota"
    echo "100000" > "$TMPD/v1/cpu/period"
    result=$(_run /nonexistent "$TMPD/v1/cpu/quota" "$TMPD/v1/cpu/period")
    [ "$result" = "2" ]
}

@test "cgroup v1: quota=-1 falls through to shell-core count" {
    echo "-1" > "$TMPD/v1/cpu/quota"
    echo "100000" > "$TMPD/v1/cpu/period"
    expected=8
    result=$(_run /nonexistent "$TMPD/v1/cpu/quota" "$TMPD/v1/cpu/period")
    [ "$result" = "$expected" ]
}

@test "no cgroup files: shell-core count" {
    expected=8
    result=$(_run /nonexistent /nonexistent /nonexistent)
    [ "$result" = "$expected" ]
}

@test "result floored at 1 when detection returns 0" {
    # quota < period → integer division gives 0
    echo "50000 100000" > "$TMPD/v2/cpu.max"
    result=$(_run "$TMPD/v2/cpu.max" /nonexistent /nonexistent)
    [ "$result" = "1" ]
}

@test "guard: double-source leaves env vars unchanged" {
    echo "400000 100000" > "$TMPD/v2/cpu.max"
    result=$(
        env -i \
        _CPU_LAYOUT="$_CPU_LAYOUT" _CPU_STATUS="$_CPU_STATUS" _CPU_SYSFS=/nonexistent \
            PATH="$PATH" \
            HOME="$HOME" \
            _CGROUP_V2_CPU_MAX="$TMPD/v2/cpu.max" \
            _CGROUP_V1_QUOTA=/nonexistent \
            _CGROUP_V1_PERIOD=/nonexistent \
            bash --norc --noprofile -c "
                source '$SCRIPT'
                OMP_NUM_THREADS=999
                source '$SCRIPT'
                printf '%s' \"\$OMP_NUM_THREADS\"
            "
    )
    [ "$result" = "999" ]
}

@test "cgroup v1: missing period file falls through to shell-core count" {
    echo "200000" > "$TMPD/v1/cpu/quota"
    # period file deliberately absent
    expected=8
    result=$(_run /nonexistent "$TMPD/v1/cpu/quota" /nonexistent)
    [ "$result" = "$expected" ]
}

@test "all 12 thread-count env vars are exported and equal" {
    echo "400000 100000" > "$TMPD/v2/cpu.max"
    result=$(
        env -i \
        _CPU_LAYOUT="$_CPU_LAYOUT" _CPU_STATUS="$_CPU_STATUS" _CPU_SYSFS=/nonexistent \
            PATH="$PATH" \
            HOME="$HOME" \
            _CGROUP_V2_CPU_MAX="$TMPD/v2/cpu.max" \
            _CGROUP_V1_QUOTA=/nonexistent \
            _CGROUP_V1_PERIOD=/nonexistent \
            bash --norc --noprofile -c "
                source '$SCRIPT'
                echo \"\$OMP_NUM_THREADS \$OPENBLAS_NUM_THREADS \$MKL_NUM_THREADS \
\$VECLIB_MAXIMUM_THREADS \$BLIS_NUM_THREADS \$NUMEXPR_NUM_THREADS \
\$NUMBA_NUM_THREADS \$RAYON_NUM_THREADS \$PYTORCH_OPENMP_THREADS \
\$TF_NUM_INTEROP_THREADS \$TF_NUM_INTRAOP_THREADS \$JULIA_NUM_THREADS\"
            "
    )
    [ "$result" = "4 4 4 4 4 4 4 4 4 4 4 4" ]
}

# Dev pod layout: no quota, sparse cpuset -> shell cores 1-8.
_devpod() {
    echo "max 100000" > "$TMPD/v2/cpu.max"
    printf 'Cpus_allowed_list:\t1-28,32-63,65-92,96-127\n' > "$TMPD/status"
    env -i PATH="$PATH" HOME="$HOME" \
        _CPU_LAYOUT="$_CPU_LAYOUT" _CPU_STATUS="$TMPD/status" _CPU_SYSFS=/nonexistent \
        _CGROUP_V2_CPU_MAX="$TMPD/v2/cpu.max" \
        _CGROUP_V1_QUOTA=/nonexistent _CGROUP_V1_PERIOD=/nonexistent \
        "$@" \
        bash --norc --noprofile -c "$SNIPPET"
}

@test "dev pod: shell pinned to 1-8, 8 threads, GPUs hidden" {
    SNIPPET="source '$SCRIPT'; printf '%s|%s|%s' \"\$OMP_NUM_THREADS\" \"\${CUDA_VISIBLE_DEVICES-unset}\" \"\$(export -p | grep -c 'CUDA_VISIBLE_DEVICES=\"\"')\""
    result=$(_devpod)
    [ "$result" = "8||1" ]
    grep -qx -- "-cp 1-8 [0-9]*" "$TMPD/taskset.log"
}

@test "inside a Slurm job: affinity, threads and GPUs are left alone" {
    SNIPPET="source '$SCRIPT'; printf '%s|%s' \"\$OMP_NUM_THREADS\" \"\$CUDA_VISIBLE_DEVICES\""
    result=$(_devpod SLURM_JOB_ID=5 CUDA_VISIBLE_DEVICES=3 OMP_NUM_THREADS=16)
    [ "$result" = "16|3" ]
    [ ! -e "$TMPD/taskset.log" ]
}

@test "missing cpu-layout.sh: silent no-op, no taskset, GPUs untouched" {
    SNIPPET="source '$SCRIPT'; printf '%s|%s|%s' \"\${CUDA_VISIBLE_DEVICES-unset}\" \"\${_CGROUP_THREADS_APPLIED-unset}\" \"\${OMP_NUM_THREADS-unset}\""
    run --separate-stderr _devpod _CPU_LAYOUT=/nonexistent
    [ "$output" = "unset|unset|unset" ]
    [ -z "$stderr" ]
    [ ! -e "$TMPD/taskset.log" ]
}
