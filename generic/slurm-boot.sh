#!/usr/bin/env bash
# Single-node Slurm at pod boot.
#
#   slurm-boot render <outdir>   write slurm.conf, gres.conf, cgroup.conf only
#   slurm-boot start             render to /etc/slurm, (re)start munged,
#                                slurmctld, slurmd; always exits 0
#
# Core IDs come from cpu-layout.sh (PID 1's Cpus_allowed_list), never 0..N-1.
# Slurm's abstract CPU IDs equal machine IDs under config_overrides, so CPUs is
# the highest job core ID + 1 and every ID below that which is not a job core
# (cores outside our cpuset, and the shell-only cores) goes in CpuSpecList.
# Slurm then never allocates them. Measured in docs/superpowers/plans/
# 2026-12-20-slurm-spike-result.md.
#
# Test overrides: _CPU_LAYOUT_LIB, _SLURM_SMI, _SLURM_BOOT_LOG, plus cpu-layout.sh's own.

source "${_CPU_LAYOUT_LIB:-/usr/local/lib/cpu-layout.sh}"

SLURM_PROLOG=/usr/local/lib/slurm-task-prolog.sh
LOG=${_SLURM_BOOT_LOG:-/var/log/slurm-boot.log}

# Prints the /dev/nvidiaM minor of each GPU, one per line, in nvidia-smi index
# order. Nothing if there is no nvidia-smi or no GPU.
_gpu_minors() {
    local smi="${_SLURM_SMI:-nvidia-smi}"
    command -v "$smi" >/dev/null 2>&1 || return 0
    "$smi" -q 2>/dev/null | sed -n 's/^[[:space:]]*Minor Number[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p'
}

render() {
    local out=$1 host jobs maxid1 spec="" id g
    host=$(hostname -s)
    jobs=$(cpu_job_cores)
    mkdir -p "$out"

    # IDs in 0..maxid1-1 that are not job cores.
    local -A is_job=()
    while read -r id; do is_job[$id]=1; done < <(_cpu_expand "$jobs")
    maxid1=$(( $(_cpu_expand "$jobs" | tail -n1) + 1 ))
    spec=$(for (( id = 0; id < maxid1; id++ )); do
        [[ -n ${is_job[$id]:-} ]] || echo "$id"
    done | _cpu_compress)

    local minors
    mapfile -t minors < <(_gpu_minors)
    g=${#minors[@]}
    : > "$out/gres.conf"
    local m
    for m in "${minors[@]}"; do
        echo "Name=gpu File=/dev/nvidia$m" >> "$out/gres.conf"
    done

    {
        cat <<CONF
ClusterName=dev
SlurmctldHost=$host
AuthType=auth/munge
SlurmUser=root
SlurmdUser=root
StateSaveLocation=/var/spool/slurm/ctld
SlurmdSpoolDir=/var/spool/slurm/d
SlurmctldLogFile=/var/log/slurm/slurmctld.log
SlurmdLogFile=/var/log/slurm/slurmd.log
SlurmctldPidFile=/run/slurmctld.pid
SlurmdPidFile=/run/slurmd.pid
SelectType=select/cons_tres
SelectTypeParameters=CR_Core
ProctrackType=proctrack/linuxproc
TaskPlugin=task/affinity
TaskPluginParam=None
SlurmdParameters=config_overrides
MpiDefault=none
TaskProlog=$SLURM_PROLOG
CONF
        (( g > 0 )) && echo "GresTypes=gpu"
        local node="NodeName=$host CPUs=$maxid1"
        [[ -n $spec ]] && node+=" CpuSpecList=$spec"
        (( g > 0 )) && node+=" Gres=gpu:$g"
        echo "$node State=UNKNOWN"
        echo "PartitionName=main Nodes=$host Default=YES MaxTime=INFINITE State=UP"
    } > "$out/slurm.conf"

    # cgroup/v2 needs systemd; v1 starts without enforcing anything.
    echo "CgroupPlugin=cgroup/v1" > "$out/cgroup.conf"
}

log() { echo "$(date '+%F %T') slurm-boot: $*" >> "$LOG"; }

# Runs a command, logging (never propagating) failure.
try() {
    "$@" >> "$LOG" 2>&1 || log "failed: $*"
}

start() {
    mkdir -p "$(dirname "$LOG")"
    log "start"

    if command -v pkill >/dev/null 2>&1; then
        pkill -9 -x slurmd; pkill -9 -x slurmctld
        pkill -9 -x slurmscriptd; pkill -9 -x slurmstepd; pkill -x munged
        sleep 2
    fi
    rm -rf /var/spool/slurm/ctld
    mkdir -p /var/spool/slurm/ctld /var/spool/slurm/d /var/log/slurm /run/munge /etc/munge /etc/slurm

    try render /etc/slurm
    if [[ ! -f /etc/munge/munge.key ]]; then
        try dd if=/dev/urandom of=/etc/munge/munge.key bs=1 count=1024
    fi
    try chown munge:munge /etc/munge/munge.key /run/munge
    try chmod 400 /etc/munge/munge.key
    try su -s /bin/sh munge -c munged
    try slurmctld
    try slurmd

    local i
    for i in $(seq 30); do
        if sinfo -h -o '%t' 2>/dev/null | grep -qx 'idle'; then
            log "node idle after ${i}s"
            return 0
        fi
        sleep 1
    done
    log "node not idle after 30s"
}

case ${1:-} in
    render) render "${2:?usage: slurm-boot render <outdir>}" ;;
    start) start || true ;;
    *) echo "usage: slurm-boot render <outdir> | start" >&2; exit 2 ;;
esac
