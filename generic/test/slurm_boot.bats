#!/usr/bin/env bats

DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

setup() {
    TMPD="$(mktemp -d)"
    mkdir -p "$TMPD/bin"
}

teardown() {
    rm -rf "$TMPD"
}

# Usage: _stub_smi <minor>...   (GPUs in index order)
_stub_smi() {
    {
        echo '#!/usr/bin/env bash'
        echo "cat <<'OUT'"
        local i=0 m
        for m in "$@"; do
            echo "GPU 00000000:0$i:00.0"
            echo "    Product Name : Stub"
            echo "    Minor Number                          : $m"
            i=$((i + 1))
        done
        echo OUT
    } > "$TMPD/bin/nvidia-smi"
    chmod +x "$TMPD/bin/nvidia-smi"
}

# Usage: _render <cpu.max> <Cpus_allowed_list> [smi]; output in $TMPD/out
_render() {
    echo "$1" > "$TMPD/cpu.max"
    printf 'Name:\tinit\nCpus_allowed_list:\t%s\n' "$2" > "$TMPD/status"
    env -i PATH="$PATH" HOME="$HOME" \
        _CPU_LAYOUT_LIB="$DIR/cpu-layout.sh" \
        _CPU_STATUS="$TMPD/status" _CGROUP_V2_CPU_MAX="$TMPD/cpu.max" \
        _CGROUP_V1_QUOTA=/nonexistent _CGROUP_V1_PERIOD=/nonexistent \
        _SLURM_SMI="${3:-$TMPD/bin/missing}" \
        bash "$DIR/slurm-boot.sh" render "$TMPD/out"
}

@test "dev pod layout with 8 GPUs" {
    _stub_smi 0 1 2 3 4 5 6 7
    _render "max 100000" "1-28,32-63,65-92,96-127" "$TMPD/bin/nvidia-smi"
    grep -qx 'NodeName=.* CPUs=128 CpuSpecList=0-8,29-31,64,93-95 Gres=gpu:8 State=UNKNOWN' "$TMPD/out/slurm.conf"
    grep -qx 'GresTypes=gpu' "$TMPD/out/slurm.conf"
    grep -qx 'TaskProlog=/usr/local/lib/slurm-task-prolog.sh' "$TMPD/out/slurm.conf"
    grep -qx 'TaskPlugin=task/affinity' "$TMPD/out/slurm.conf"
    [ "$(cat "$TMPD/out/gres.conf")" = "$(for i in 0 1 2 3 4 5 6 7; do echo "Name=gpu File=/dev/nvidia$i"; done)" ]
    grep -qx 'CgroupPlugin=cgroup/v1' "$TMPD/out/cgroup.conf"
}

@test "gres.conf follows nvidia-smi index order and minors" {
    _stub_smi 5 2
    _render "max 100000" "0-63" "$TMPD/bin/nvidia-smi"
    [ "$(cat "$TMPD/out/gres.conf")" = $'Name=gpu File=/dev/nvidia5\nName=gpu File=/dev/nvidia2' ]
    grep -q 'Gres=gpu:2' "$TMPD/out/slurm.conf"
}

@test "no nvidia-smi: no gres at all" {
    _render "max 100000" "0-63"
    [ ! -s "$TMPD/out/gres.conf" ]
    ! grep -q 'Gres' "$TMPD/out/slurm.conf"
}

@test "8-core quota on 64-core host: no spec cores" {
    _render "800000 100000" "0-63"
    grep -qx 'NodeName=.* CPUs=8 State=UNKNOWN' "$TMPD/out/slurm.conf"
    ! grep -q CpuSpecList "$TMPD/out/slurm.conf"
}

@test "sparse cpuset below split threshold: spec = ids outside the cpuset" {
    _render "max 100000" "1-3,5-7,9-12"
    grep -qx 'NodeName=.* CPUs=13 CpuSpecList=0,4,8 State=UNKNOWN' "$TMPD/out/slurm.conf"
}

@test "start with slurmctld missing exits 0 and logs it" {
    if pgrep -x slurmctld >/dev/null 2>&1; then skip "real slurmctld running"; fi
    run env -i PATH="/usr/bin:/bin" _SLURM_BOOT_LOG="$TMPD/log" \
        _CPU_LAYOUT_LIB="$DIR/cpu-layout.sh" bash "$DIR/slurm-boot.sh" start
    [ "$status" -eq 0 ]
    grep -q slurmctld "$TMPD/log"
}

_prolog() {
    printf 'Name:\tx\nCpus_allowed_list:\t%s\n' "$1" > "$TMPD/status"
    shift
    env -i PATH="$PATH" "$@" _CPU_LAYOUT_LIB="$DIR/cpu-layout.sh" \
        _TASK_STATUS="$TMPD/status" bash "$DIR/slurm-task-prolog.sh"
}

@test "prolog uses SLURM_CPUS_PER_TASK, one export per thread var" {
    run _prolog "3-4" SLURM_CPUS_PER_TASK=16
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "export OMP_NUM_THREADS=16" ]
    [ "${#lines[@]}" -eq 12 ]
    [ -z "$(printf '%s\n' "${lines[@]}" | grep -v '^export [A-Z_]*=16$')" ]
}

@test "prolog overrides thread vars inherited from the submitting shell" {
    run _prolog "3-4" OMP_NUM_THREADS=8 SLURM_CPUS_PER_TASK=16
    [[ "$output" == *"export OMP_NUM_THREADS=16"* ]]
    [[ "$output" != *"=8"* ]]
}

@test "prolog without SLURM_CPUS_PER_TASK counts its own affinity" {
    run _prolog "3,5-7"
    [ "${lines[0]}" = "export OMP_NUM_THREADS=4" ]
}
