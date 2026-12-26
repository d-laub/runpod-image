#!/usr/bin/env bats

DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

setup() {
    TMPD="$(mktemp -d)"
    mkdir -p "$TMPD/bin"
    printf 'MemTotal:       16777216 kB\n' > "$TMPD/meminfo"
}

teardown() {
    if [[ -f "$TMPD/run/watchdog.pid" ]]; then
        kill "$(cat "$TMPD/run/watchdog.pid")" 2>/dev/null || true
    fi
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
        _SLURM_SMI="${3:-$TMPD/bin/missing}" _CPU_SNAPSHOT=/nonexistent _CPU_SYSFS="${SYSFS:-/nonexistent}" \
        _MEMINFO="$TMPD/meminfo" _MEM_CGROUP_V2="${MEM_V2:-/nonexistent}" \
        _MEM_CGROUP_V1=/nonexistent _SLURM_BOOT_LOG="$TMPD/log" _SLURM_RUN="$TMPD/run" \
        bash "$DIR/slurm-boot.sh" render "$TMPD/out"
}

@test "dev pod layout with 8 GPUs" {
    _stub_smi 0 1 2 3 4 5 6 7
    _render "max 100000" "1-28,32-63,65-92,96-127" "$TMPD/bin/nvidia-smi"
    grep -qx 'NodeName=.* NodeAddr=127.0.0.1 CPUs=128 RealMemory=12288 CpuSpecList=0-8,29-31,64,93-95 Gres=gpu:8 State=UNKNOWN' "$TMPD/out/slurm.conf"
    grep -qx "SlurmctldHost=$(hostname -s)(127.0.0.1)" "$TMPD/out/slurm.conf"
    grep -qx 'ReturnToService=2' "$TMPD/out/slurm.conf"
    grep -qx 'MinJobAge=86400' "$TMPD/out/slurm.conf"
    grep -qx 'SchedulerParameters=bf_interval=1,sched_interval=-1,bf_min_age_reserve=3600' "$TMPD/out/slurm.conf"
    grep -qx 'GresTypes=gpu' "$TMPD/out/slurm.conf"
    grep -qx 'TaskProlog=/usr/local/lib/slurm-task-prolog.sh' "$TMPD/out/slurm.conf"
    grep -qx 'TaskPlugin=task/affinity' "$TMPD/out/slurm.conf"
    grep -qx 'GetEnvTimeout=0' "$TMPD/out/slurm.conf"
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
    grep -qx 'NodeName=.* NodeAddr=127.0.0.1 CPUs=8 RealMemory=12288 State=UNKNOWN' "$TMPD/out/slurm.conf"
    ! grep -q CpuSpecList "$TMPD/out/slurm.conf"
}

@test "sparse cpuset below split threshold: spec = ids outside the cpuset" {
    _render "max 100000" "1-3,5-7,9-12"
    grep -qx 'NodeName=.* NodeAddr=127.0.0.1 CPUs=13 RealMemory=12288 CpuSpecList=0,4,8 State=UNKNOWN' "$TMPD/out/slurm.conf"
}

# Fake sysfs: 2 sockets x 32 cores x 2 threads, siblings n and n+64.
_dev_sysfs() {
    local n
    for (( n = 0; n < 128; n++ )); do
        mkdir -p "$TMPD/sys/cpu$n/topology"
        echo "$(( n % 64 )),$(( n % 64 + 64 ))" > "$TMPD/sys/cpu$n/topology/core_cpus_list"
        echo $(( (n % 64) / 32 )) > "$TMPD/sys/cpu$n/topology/physical_package_id"
    done
    SYSFS="$TMPD/sys"
}

@test "SMT dev pod: true topology and abstract CpuSpecList" {
    _dev_sysfs
    export SYSFS
    _render "max 100000" "1-28,32-63,65-92,96-127"
    grep -qx 'NodeName=.* NodeAddr=127.0.0.1 CPUs=128 Sockets=2 CoresPerSocket=32 ThreadsPerCore=2 RealMemory=12288 CpuSpecList=0-9,58-63 State=UNKNOWN' "$TMPD/out/slurm.conf"
    grep -qx 'SelectTypeParameters=CR_Core_Memory' "$TMPD/out/slurm.conf"
}

@test "no-SMT sysfs: node line unchanged" {
    local n
    for (( n = 0; n < 64; n++ )); do
        mkdir -p "$TMPD/sys/cpu$n/topology"
        echo "$n" > "$TMPD/sys/cpu$n/topology/core_cpus_list"
        echo 0 > "$TMPD/sys/cpu$n/topology/physical_package_id"
    done
    SYSFS="$TMPD/sys"
    export SYSFS
    _render "max 100000" "1-28,32-63"
    grep -qx 'NodeName=.* NodeAddr=127.0.0.1 CPUs=64 RealMemory=12288 CpuSpecList=0-8,29-31 State=UNKNOWN' "$TMPD/out/slurm.conf"
}

@test "cli_filter.lua written; CliFilterPlugins and InactiveLimit set" {
    _render "max 100000" "0-63"
    grep -qx 'CliFilterPlugins=cli_filter/lua' "$TMPD/out/slurm.conf"
    grep -qx 'InactiveLimit=60' "$TMPD/out/slurm.conf"
    grep -q 'function slurm_cli_pre_submit' "$TMPD/out/cli_filter.lua"
    grep -q 'options\["ntasks"\] = "1"' "$TMPD/out/cli_filter.lua"
}

# Hermetic `start`: every root is redirected into $TMPD and every external
# command is a stub that records its name in $TMPD/calls.
_start_env() {
    echo "max 100000" > "$TMPD/cpu.max"
    printf 'Name:\tinit\nCpus_allowed_list:\t0-15\n' > "$TMPD/status"
    mkdir -p "$TMPD/stub"
    local c
    for c in pkill munged slurmctld slurmd su chown; do
        printf '#!/bin/sh\necho %s >> "%s/calls"\n' "$c" "$TMPD" > "$TMPD/stub/$c"
    done
    printf '#!/bin/sh\nexit 1\n' > "$TMPD/stub/pgrep"
    printf '#!/bin/sh\necho "${STUB_SINFO-idle}"\n' > "$TMPD/stub/sinfo"
    printf '#!/bin/sh\necho "${STUB_PING-Slurmctld(primary) at x is DOWN}"\n' > "$TMPD/stub/scontrol"
    chmod +x "$TMPD"/stub/*
}

_start() {
    env -i PATH="$TMPD/stub:/usr/bin:/bin" HOME="$HOME" "$@" \
        _CPU_LAYOUT_LIB="$DIR/cpu-layout.sh" _CPU_SNAPSHOT=/nonexistent _CPU_SYSFS=/nonexistent \
        _CPU_STATUS="$TMPD/status" _CGROUP_V2_CPU_MAX="$TMPD/cpu.max" \
        _CGROUP_V1_QUOTA=/nonexistent _CGROUP_V1_PERIOD=/nonexistent \
        _MEMINFO="$TMPD/meminfo" _MEM_CGROUP_V2=/nonexistent _MEM_CGROUP_V1=/nonexistent \
        _SLURM_BOOT_LOG="$TMPD/log" _SLURM_ETC="$TMPD/etc" _SLURM_SPOOL="$TMPD/spool" \
        _SLURM_RUN="$TMPD/run" _SLURM_MUNGE_DIR="$TMPD/munge" \
        _SLURM_LOGDIR="$TMPD/logdir" _SLURM_MUNGE_RUN="$TMPD/mrun" _SLURM_WAIT_SECONDS=1 \
        _SLURM_WATCHDOG_TICKS=1 _SLURM_WATCHDOG_INTERVAL=60 \
        bash "$DIR/slurm-boot.sh" start
}

@test "start (stubbed): renders config, starts daemons in order, fresh munge key, status ok" {
    _start_env
    mkdir -p "$TMPD/munge"; echo oldkey > "$TMPD/munge/munge.key"
    SECONDS=0
    run _start
    [ "$status" -eq 0 ]
    [ "$SECONDS" -lt 3 ]
    grep -q 'CPUs=16' "$TMPD/etc/slurm.conf"
    [ "$(wc -c < "$TMPD/munge/munge.key")" -eq 1024 ]
    [ "$(cat "$TMPD/run/boot-status")" = ok ]
    [ "$(stat -c %a "$TMPD/munge/munge.key")" = 400 ]
    [ "$(grep -v pkill "$TMPD/calls" | grep -E 'su|slurmctld|slurmd' | tr '\n' ' ')" = "su slurmctld slurmd " ]
}

@test "start (stubbed): daemon starts are wrapped in timeout" {
    _start_env
    printf '#!/bin/sh\necho "timeout $*" >> "%s/calls"\nshift; exec "$@"\n' "$TMPD" > "$TMPD/stub/timeout"
    chmod +x "$TMPD/stub/timeout"
    run _start
    [ "$status" -eq 0 ]
    grep -qx 'timeout 30 slurmctld' "$TMPD/calls"
    grep -qx 'timeout 30 slurmd' "$TMPD/calls"
    grep -qx 'timeout 30 su -s /bin/sh munge -c munged' "$TMPD/calls"
}

@test "start (stubbed): slurmctld missing exits 0, logs it, status failed" {
    _start_env
    rm "$TMPD/stub/slurmctld"
    run _start STUB_SINFO=down
    [ "$status" -eq 0 ]
    grep -q slurmctld "$TMPD/log"
    grep -q '^failed: timeout 30 slurmctld' "$TMPD/run/boot-status"
}

@test "start (stubbed): already up is a no-op" {
    _start_env
    printf '#!/bin/sh\nexit 0\n' > "$TMPD/stub/pgrep"
    run _start STUB_PING="Slurmctld(primary) at x is UP"
    [ "$status" -eq 0 ]
    grep -q 'already up' "$TMPD/log"
    [ ! -e "$TMPD/calls" ]
    [ ! -e "$TMPD/etc/slurm.conf" ]
}

@test "start (stubbed): no job cores is skipped" {
    _start_env
    run env -i PATH="$TMPD/stub:/usr/bin:/bin" _CPU_LAYOUT_LIB=/nonexistent \
        _SLURM_BOOT_LOG="$TMPD/log" _SLURM_RUN="$TMPD/run" bash "$DIR/slurm-boot.sh" start
    [ "$status" -eq 0 ]
    [ "$(cat "$TMPD/run/boot-status")" = "skipped: cannot source cpu-layout.sh" ]
}

@test "start (stubbed): empty job-core list is skipped" {
    _start_env
    printf 'cpu_job_cores() { :; }\n' > "$TMPD/emptylib.sh"
    run env -i PATH="$TMPD/stub:/usr/bin:/bin" _CPU_LAYOUT_LIB="$TMPD/emptylib.sh" \
        _SLURM_BOOT_LOG="$TMPD/log" _SLURM_RUN="$TMPD/run" _SLURM_ETC="$TMPD/etc" \
        bash "$DIR/slurm-boot.sh" start
    [ "$status" -eq 0 ]
    [ "$(cat "$TMPD/run/boot-status")" = "skipped: no job cores" ]
    [ ! -e "$TMPD/calls" ]
}

@test "RealMemory is min(cgroup limit, MemTotal)" {
    echo 536870912 > "$TMPD/memmax"
    MEM_V2="$TMPD/memmax" _render "max 100000" "0-15"
    grep -q 'RealMemory=256' "$TMPD/out/slurm.conf"
    echo max > "$TMPD/memmax"
    MEM_V2="$TMPD/memmax" _render "max 100000" "0-15"
    grep -q 'RealMemory=12288' "$TMPD/out/slurm.conf"
}

@test "warns when fewer GPU minors parse than nvidia-smi -L lists" {
    printf '#!/bin/sh\n[ "$1" = -L ] && { echo "GPU 0: x"; echo "GPU 1: x"; exit 0; }\necho "    Minor Number : 0"\n' > "$TMPD/bin/nvidia-smi"
    chmod +x "$TMPD/bin/nvidia-smi"
    _render "max 100000" "0-15" "$TMPD/bin/nvidia-smi"
    grep -q 'warning: parsed 1 GPU minors' "$TMPD/log"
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
    [ "${lines[1]}" = "export OMP_NUM_THREADS=16" ]
    [ "${#lines[@]}" -eq 15 ]
    [ "${lines[0]}" = "export CUDA_DEVICE_ORDER=PCI_BUS_ID" ]
    [ "${lines[14]}" = "export CUDA_VISIBLE_DEVICES=" ]
    [ -z "$(printf '%s\n' "${lines[@]:1:13}" | grep -v '^export [A-Z_]*=16$')" ]
}

@test "prolog empties CUDA_VISIBLE_DEVICES for a job with no GPU, whatever the submitter had" {
    run _prolog "3-4" CUDA_VISIBLE_DEVICES=0,1 SLURM_CPUS_PER_TASK=2
    [ "${lines[-1]}" = "export CUDA_VISIBLE_DEVICES=" ]
}

@test "prolog leaves CUDA_VISIBLE_DEVICES alone when a GPU is allocated" {
    run _prolog "3-4" SLURM_CPUS_PER_TASK=2 SLURM_JOB_GPUS=0
    [[ "$output" != *CUDA_VISIBLE_DEVICES* ]]
    run _prolog "3-4" SLURM_CPUS_PER_TASK=2 SLURM_STEP_GPUS=1
    [[ "$output" != *CUDA_VISIBLE_DEVICES* ]]
}

@test "prolog overrides thread vars inherited from the submitting shell" {
    run _prolog "3-4" OMP_NUM_THREADS=8 SLURM_CPUS_PER_TASK=16
    [[ "$output" == *"export OMP_NUM_THREADS=16"* ]]
    [[ "$output" != *"=8"* ]]
}

@test "prolog without SLURM_CPUS_PER_TASK counts its own affinity" {
    run _prolog "3,5-7"
    [ "${lines[1]}" = "export OMP_NUM_THREADS=4" ]
}

# Usage: _mem_node <MiB>
_mem_node() { printf 'MemTotal: %d kB\n' $(( $1 * 1024 )) > "$TMPD/meminfo"; }

_mem_config() { cat "${1:-$TMPD/out}/mem-config"; }

@test "memory: dev pod" {
    _mem_node 921600
    _render "max 100000" "1-28,32-63,65-92,96-127"
    grep -qx 'SelectTypeParameters=CR_Core_Memory' "$TMPD/out/slurm.conf"
    grep -q ' RealMemory=829440 ' "$TMPD/out/slurm.conf"
    grep -qx 'DefMemPerCPU=7405' "$TMPD/out/slurm.conf"
    [ "$(_mem_config)" = "$(printf 'reserve_mib=92160\npool_mib=829440\ndef_mem_per_cpu_mib=7405')" ]
}

@test "memory: start installs mem-config mode 644 and leaves no temp file" {
    _mem_node 16384
    _start_env
    printf 'Name:\tinit\nCpus_allowed_list:\t0-3\n' > "$TMPD/status"
    run _start
    [ "$(stat -c %a "$TMPD/run/mem-config")" = 644 ]
    [ -z "$(ls "$TMPD/run" | grep tmp)" ]
}

@test "memory: render does not touch the live mem-config" {
    mkdir -p "$TMPD/run"
    echo live > "$TMPD/run/mem-config"
    _mem_node 16384
    _render "max 100000" "0-3"
    [ "$(cat "$TMPD/run/mem-config")" = live ]
    [ -f "$TMPD/out/mem-config" ]
}

@test "memory: a very small DefMemPerCPU is logged" {
    _mem_node 4
    _render "max 100000" "0-3"
    grep -q 'warning: DefMemPerCPU is only 1 MiB' "$TMPD/log"
}

@test "memory: small pod floor" {
    _mem_node 16384
    _render "max 100000" "0-3"
    grep -q ' RealMemory=12288 ' "$TMPD/out/slurm.conf"
    grep -qx 'DefMemPerCPU=3072' "$TMPD/out/slurm.conf"
    [ "$(_mem_config)" = "$(printf 'reserve_mib=4096\npool_mib=12288\ndef_mem_per_cpu_mib=3072')" ]
}

@test "memory: tiny pod" {
    _mem_node 4096
    _start_env
    printf 'Name:\tinit\nCpus_allowed_list:\t0-3\n' > "$TMPD/status"
    run _start
    [ "$status" -eq 0 ]
    [ "$(cat "$TMPD/run/boot-status")" = ok ]
    grep -q ' RealMemory=2048 ' "$TMPD/etc/slurm.conf"
    grep -qx 'DefMemPerCPU=512' "$TMPD/etc/slurm.conf"
    [ "$(_mem_config "$TMPD/run")" = "$(printf 'reserve_mib=2048\npool_mib=2048\ndef_mem_per_cpu_mib=512')" ]
    grep -q 'small memory' "$TMPD/log"
}

_recover() {
    env -i PATH="$TMPD/stub:/usr/bin:/bin" HOME="$HOME" "$@" \
        _CPU_LAYOUT_LIB="$DIR/cpu-layout.sh" _CPU_SNAPSHOT=/nonexistent _CPU_SYSFS=/nonexistent \
        _SLURM_BOOT_LOG="$TMPD/log" _SLURM_ETC="$TMPD/etc" _SLURM_SPOOL="$TMPD/spool" \
        _SLURM_RUN="$TMPD/run" _SLURM_MUNGE_DIR="$TMPD/munge" \
        _SLURM_LOGDIR="$TMPD/logdir" _SLURM_MUNGE_RUN="$TMPD/mrun" \
        bash "$DIR/slurm-boot.sh" recover
}

_watchdog() {
    env -i PATH="$TMPD/stub:/usr/bin:/bin" HOME="$HOME" "$@" \
        _CPU_LAYOUT_LIB="$DIR/cpu-layout.sh" _CPU_SNAPSHOT=/nonexistent _CPU_SYSFS=/nonexistent \
        _SLURM_BOOT_LOG="$TMPD/log" _SLURM_ETC="$TMPD/etc" _SLURM_SPOOL="$TMPD/spool" \
        _SLURM_RUN="$TMPD/run" _SLURM_MUNGE_DIR="$TMPD/munge" \
        _SLURM_LOGDIR="$TMPD/logdir" _SLURM_MUNGE_RUN="$TMPD/mrun" \
        _SLURM_WATCHDOG_INTERVAL=0 \
        bash "$DIR/slurm-boot.sh" watchdog
}

@test "start (stubbed): writes env_cache/root mode 644" {
    _start_env
    run _start
    [ "$status" -eq 0 ]
    [ -f "$TMPD/spool/ctld/env_cache/root" ]
    [ "$(stat -c %a "$TMPD/spool/ctld/env_cache/root")" = 644 ]
    grep -q '^PATH=' "$TMPD/spool/ctld/env_cache/root"
    grep -qx 'HOME=/root' "$TMPD/spool/ctld/env_cache/root"
}

@test "recover: no-op when all daemons are running" {
    _start_env
    mkdir -p "$TMPD/etc"; touch "$TMPD/etc/slurm.conf"
    printf '#!/bin/sh\nexit 0\n' > "$TMPD/stub/pgrep"
    run _recover
    [ "$status" -eq 0 ]
    [ ! -e "$TMPD/calls" ]
}

@test "recover: restarts only slurmd without wiping state or killing jobs" {
    _start_env
    mkdir -p "$TMPD/etc" "$TMPD/spool/ctld" "$TMPD/munge"
    touch "$TMPD/etc/slurm.conf"
    echo state > "$TMPD/spool/ctld/job_state"
    echo keepkey > "$TMPD/munge/munge.key"
    # munged and slurmctld alive; slurmd dead
    cat > "$TMPD/stub/pgrep" <<'SH'
#!/bin/sh
printf '%s\n' munged slurmctld | grep -Eqx "$2"
SH
    chmod +x "$TMPD/stub/pgrep"
    run _recover STUB_SINFO=mix
    [ "$status" -eq 0 ]
    [ "$(cat "$TMPD/calls")" = "slurmd" ]
    [ "$(cat "$TMPD/spool/ctld/job_state")" = "state" ]
    [ "$(cat "$TMPD/munge/munge.key")" = "keepkey" ]
    [ "$(cat "$TMPD/run/boot-status")" = "ok" ]
}

@test "recover: resumes node when sinfo reports down" {
    _start_env
    mkdir -p "$TMPD/etc"; touch "$TMPD/etc/slurm.conf"
    cat > "$TMPD/stub/pgrep" <<'SH'
#!/bin/sh
printf '%s\n' munged slurmctld | grep -Eqx "$2"
SH
    printf '#!/bin/sh\necho "scontrol $*" >> "%s/calls"\n' "$TMPD" > "$TMPD/stub/scontrol"
    chmod +x "$TMPD/stub/pgrep" "$TMPD/stub/scontrol"
    run _recover STUB_SINFO="down*"
    [ "$status" -eq 0 ]
    grep -qx 'slurmd' "$TMPD/calls"
    grep -q '^scontrol update NodeName=.* State=RESUME$' "$TMPD/calls"
}

@test "watchdog: recovers dead slurmd and backs off on crash loop" {
    _start_env
    mkdir -p "$TMPD/etc"; touch "$TMPD/etc/slurm.conf"
    cat > "$TMPD/stub/pgrep" <<'SH'
#!/bin/sh
printf '%s\n' munged slurmctld-wlm | grep -Eqx "$2"
SH
    chmod +x "$TMPD/stub/pgrep"
    # 6 ticks with slurmd always dead -> 5 restarts then crash-loop backoff on tick 6
    run _watchdog _SLURM_WATCHDOG_TICKS=6
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'slurmd' "$TMPD/calls")" -eq 5 ]
    grep -q 'crash loop' "$TMPD/log"
    [ "$(cat "$TMPD/run/boot-status")" = "failed: slurm daemon crash loop" ]
}

@test "recover and already_up recognize -wlm process names after reconfigure" {
    _start_env
    mkdir -p "$TMPD/etc"; touch "$TMPD/etc/slurm.conf"
    cat > "$TMPD/stub/pgrep" <<'SH'
#!/bin/sh
printf '%s\n' munged slurmctld-wlm slurmd-wlm | grep -Eqx "$2"
SH
    chmod +x "$TMPD/stub/pgrep"
    run _recover
    [ "$status" -eq 0 ]
    [ ! -e "$TMPD/calls" ]

    run _start STUB_PING="Slurmctld(primary) at x is UP"
    [ "$status" -eq 0 ]
    grep -q 'already up' "$TMPD/log"
    [ ! -e "$TMPD/calls" ]
}
