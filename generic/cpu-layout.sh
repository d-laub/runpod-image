# shellcheck shell=bash
# Sourced, never executed — no shebang by design; the directive above is what
# lets shellcheck know the target shell.
#
# Single source of truth for which CPU cores this container may use, and how
# they are split between interactive shells and Slurm jobs. Sourced by
# cgroup-threads.sh (shells) and by the Slurm boot script (job cores).
#
# Core IDs come from PID 1's Cpus_allowed_list, never 0..N-1: on a shared node
# the cpuset is sparse (e.g. 1-28,32-63,65-92,96-127), and pinning to "0-7"
# would name cores we do not own.
#
# N is the CFS quota (rounded DOWN) if one is set, else the cpuset size; the
# usable cores are the first N of the cpuset. Rounding down matters: rounding
# up over-subscribes the quota and reintroduces the CFS throttling the quota
# handling exists to prevent. Quotas below one core floor to 0 and are raised
# to 1, the only case where 1 is a floor rather than a measurement.
#
# Split: with at least CPU_SPLIT_MIN usable cores, the first CPU_SHELL_CORES
# are reserved for shells and the rest go to jobs, so agent swarms in shells
# cannot starve Slurm jobs. Below that there is too little to split and both
# lists are all usable cores.
#
# PID 1's mask is pinned to the shell cores after boot (pre_start.sh), so
# pre_start.sh first snapshots the original list to /run/cpu-allowed-list; that
# snapshot wins when present and non-empty.
#
# Test overrides: _CPU_SNAPSHOT, _CPU_STATUS, _CGROUP_V2_CPU_MAX, _CGROUP_V1_QUOTA,
# _CGROUP_V1_PERIOD.

CPU_SHELL_CORES=8
CPU_SPLIT_MIN=32

CPU_THREAD_VARS=(
    OMP_NUM_THREADS OPENBLAS_NUM_THREADS MKL_NUM_THREADS
    VECLIB_MAXIMUM_THREADS BLIS_NUM_THREADS NUMEXPR_NUM_THREADS
    NUMBA_NUM_THREADS RAYON_NUM_THREADS PYTORCH_OPENMP_THREADS
    TF_NUM_INTEROP_THREADS TF_NUM_INTRAOP_THREADS JULIA_NUM_THREADS
)

# Prints the CFS quota in whole cores, or nothing if no quota is set.
_cpu_quota() {
    local v2="${_CGROUP_V2_CPU_MAX:-/sys/fs/cgroup/cpu.max}"
    local v1q="${_CGROUP_V1_QUOTA:-/sys/fs/cgroup/cpu/cpu.cfs_quota_us}"
    local v1p="${_CGROUP_V1_PERIOD:-/sys/fs/cgroup/cpu/cpu.cfs_period_us}"
    local quota period

    if [[ -f $v2 ]]; then
        read -r quota period < "$v2"
        if [[ $quota != max ]]; then
            echo $(( quota / period ))
            return
        fi
    fi

    if [[ -f $v1q && -f $v1p ]]; then
        quota=$(< "$v1q")
        period=$(< "$v1p")
        if (( quota > 0 )); then
            echo $(( quota / period ))
            return
        fi
    fi
}

# Prints every core ID in a taskset-style list, one per line.
_cpu_expand() {
    local part lo hi
    local IFS=,
    for part in $1; do
        lo=${part%-*}
        hi=${part#*-}
        seq "$lo" "$hi"
    done
}

# Reads core IDs (one per line, ascending) on stdin; prints a taskset-style list.
_cpu_compress() {
    local id start="" prev="" out=""
    _flush() { out+="${out:+,}$start$([[ $start != "$prev" ]] && echo "-$prev")"; }
    while read -r id; do
        if [[ -z $start ]]; then
            start=$id
        elif (( id != prev + 1 )); then
            _flush
            start=$id
        fi
        prev=$id
    done
    [[ -n $start ]] || return 0
    _flush
    echo "$out"
    unset -f _flush
}

cpu_usable_cores() {
    local status="${_CPU_STATUS:-/proc/1/status}"
    local allowed n
    local snapshot="${_CPU_SNAPSHOT:-/run/cpu-allowed-list}"
    [[ -s $snapshot ]] && allowed=$(< "$snapshot")
    [[ -n ${allowed:-} ]] || allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' "$status")
    [[ -n $allowed ]] || allowed="0-$(( $(nproc --all) - 1 ))"

    local ids
    mapfile -t ids < <(_cpu_expand "$allowed")
    n=$(_cpu_quota)
    n=${n:-${#ids[@]}}
    (( n < 1 )) && n=1
    (( n > ${#ids[@]} )) && n=${#ids[@]}
    printf '%s\n' "${ids[@]:0:n}"
}

# Prints the usable cores that fall in the given split (shell|job).
_cpu_part() {
    local ids
    mapfile -t ids < <(cpu_usable_cores)
    if (( ${#ids[@]} < CPU_SPLIT_MIN )); then
        printf '%s\n' "${ids[@]}" | _cpu_compress
    elif [[ $1 == shell ]]; then
        printf '%s\n' "${ids[@]:0:CPU_SHELL_CORES}" | _cpu_compress
    else
        printf '%s\n' "${ids[@]:CPU_SHELL_CORES}" | _cpu_compress
    fi
}

cpu_shell_cores() { _cpu_part shell; }
cpu_job_cores() { _cpu_part job; }

# Number of cores in a taskset-style list.
cpu_list_count() { _cpu_expand "$1" | wc -l | tr -d ' '; }

# Exports every thread-count variable as $1.
cpu_export_threads() {
    local v
    for v in "${CPU_THREAD_VARS[@]}"; do
        export "$v=$1"
    done
}
