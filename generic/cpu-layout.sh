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
# SMT: Slurm numbers CPUs abstractly (cores ordered by socket then lowest thread
# id, threads ascending within a core). On SMT hosts that differs from machine
# IDs, so cpu_smt_layout reads the topology from sysfs. On SMT hosts the shell
# cores are whole physical cores (all threads usable) so shells and jobs never
# share a core. Without SMT or readable topology, abstract IDs = machine IDs.
#
# Test overrides: _CPU_SYSFS, _CPU_SNAPSHOT, _CPU_STATUS, _CGROUP_V2_CPU_MAX, _CGROUP_V1_QUOTA,
# _CGROUP_V1_PERIOD.

CPU_SHELL_CORES=8
CPU_SPLIT_MIN=32

CPU_THREAD_VARS=(
    OMP_NUM_THREADS OPENBLAS_NUM_THREADS MKL_NUM_THREADS
    VECLIB_MAXIMUM_THREADS BLIS_NUM_THREADS NUMEXPR_NUM_THREADS
    NUMBA_NUM_THREADS RAYON_NUM_THREADS PYTORCH_OPENMP_THREADS
    TF_NUM_INTEROP_THREADS TF_NUM_INTRAOP_THREADS JULIA_NUM_THREADS
    # pytest-xdist's -n auto counts the host's physical cores (via psutil),
    # ignoring the affinity mask, so a 16-core job would start 64 workers.
    PYTEST_XDIST_AUTO_NUM_WORKERS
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

# Prints "pkg firstcpu sibling-list" (comma separated) per physical core, in
# Slurm's abstract order. Nothing if sysfs topology is unreadable.
_cpu_cores() {
    local sysfs="${_CPU_SYSFS:-/sys/devices/system/cpu}"
    local d n f sib first
    for d in "$sysfs"/cpu[0-9]*; do
        [[ -d $d/topology ]] || continue
        n=${d##*/cpu}
        f=$d/topology/core_cpus_list
        [[ -r $f ]] || f=$d/topology/thread_siblings_list
        [[ -r $f && -r $d/topology/physical_package_id ]] || continue
        sib=$(< "$f")
        first=${sib%%[,-]*}
        (( first == n )) || continue
        echo "$(< "$d/topology/physical_package_id") $first $(_cpu_expand "$sib" | paste -sd, -)"
    done | sort -n -k1,1 -k2,2
}

# Prints the SMT shape "sockets cores-per-socket threads-per-core" on the first
# line, then the machine CPU ID of each abstract CPU, one per line. Fails (no
# output) without SMT, with unreadable or non-uniform topology, or if the
# optional taskset-style list $1 names a CPU outside the topology.
cpu_smt_layout() {
    local pkg first sibs
    local -a ids=()
    local -A per_pkg=() known=()
    local h=0 nc=0 i
    while read -r pkg first sibs; do
        [[ -n $pkg ]] || continue
        local -a t=()
        IFS=, read -ra t <<< "$sibs"
        (( h == 0 )) && h=${#t[@]}
        (( ${#t[@]} == h )) || return 1
        per_pkg[$pkg]=$(( ${per_pkg[$pkg]:-0} + 1 ))
        ids+=("${t[@]}")
        nc=$(( nc + 1 ))
    done < <(_cpu_cores)
    (( h > 1 )) || return 1
    local s=${#per_pkg[@]} c
    c=$(( nc / s ))
    for pkg in "${!per_pkg[@]}"; do (( per_pkg[$pkg] == c )) || return 1; done
    if [[ -n ${1:-} ]]; then
        for i in "${ids[@]}"; do known[$i]=1; done
        while read -r i; do [[ -n ${known[$i]:-} ]] || return 1; done < <(_cpu_expand "$1")
    fi
    echo "$s $c $h"
    printf '%s\n' "${ids[@]}"
}

# Prints the usable cores that fall in the given split (shell|job).
_cpu_part() {
    local ids layout
    mapfile -t ids < <(cpu_usable_cores)
    if (( ${#ids[@]} < CPU_SPLIT_MIN )); then
        printf '%s\n' "${ids[@]}" | _cpu_compress
        return
    fi
    if layout=$(cpu_smt_layout "$(printf '%s\n' "${ids[@]}" | _cpu_compress)"); then
        local -a abs
        local -A usable=() shell=()
        local id i j ok n=0 h
        h=${layout%%$'\n'*}; h=${h##* }
        mapfile -t abs < <(tail -n +2 <<< "$layout")
        for id in "${ids[@]}"; do usable[$id]=1; done
        for (( i = 0; i + h <= ${#abs[@]} && n < CPU_SHELL_CORES; i += h )); do
            ok=1
            for (( j = 0; j < h; j++ )); do [[ -n ${usable[${abs[i+j]}]:-} ]] || ok=0; done
            (( ok )) || continue
            for (( j = 0; j < h; j++ )); do shell[${abs[i+j]}]=1; done
            n=$(( n + h ))
        done
        for id in "${ids[@]}"; do
            if [[ $1 == shell ]]; then
                [[ -n ${shell[$id]:-} ]] && echo "$id"
            else
                [[ -n ${shell[$id]:-} ]] || echo "$id"
            fi
        done | _cpu_compress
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
