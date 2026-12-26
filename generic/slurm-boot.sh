#!/usr/bin/env bash
# Single-node Slurm at pod boot.
#
#   slurm-boot render <outdir>   write slurm.conf, gres.conf, cgroup.conf,
#                                cli_filter.lua, mem-config only
#   slurm-boot start             render to /etc/slurm, (re)start munged,
#                                slurmctld, slurmd, and watchdog; always exits 0
#   slurm-boot recover           restart any dead daemon without wiping state
#                                or killing running jobs (slurmstepd)
#   slurm-boot watchdog          poll daemons and call recover if one dies
#                                (single instance via flock)
#
# Core IDs come from cpu-layout.sh (PID 1's Cpus_allowed_list), never 0..N-1.
# Slurm's abstract CPU IDs equal machine IDs only without SMT. With SMT they
# follow the sysfs topology (cpu-layout.sh cpu_smt_layout) and the node is
# declared with Sockets/CoresPerSocket/ThreadsPerCore so jobs get whole cores.
# Every abstract ID that is not a job core (outside our cpuset, or shell-only)
# goes in CpuSpecList, so Slurm never allocates it. Without SMT, CPUs is the
# highest job core ID + 1. Measured in docs/superpowers/plans/
# 2026-12-20-slurm-spike-result.md.
#
# Test overrides: _CPU_LAYOUT_LIB, _CPU_SYSFS, _SLURM_SMI, _SLURM_BOOT_LOG, _SLURM_ETC,
# _SLURM_SPOOL, _SLURM_RUN, _SLURM_MUNGE_DIR, _SLURM_LOGDIR,
# _SLURM_MUNGE_RUN, _SLURM_WAIT_SECONDS, _SLURM_WATCHDOG_INTERVAL,
# _SLURM_WATCHDOG_TICKS, _MEM_CGROUP_V2, _MEM_CGROUP_V1,
# _MEMINFO, plus cpu-layout.sh's own.


SLURM_PROLOG=/usr/local/lib/slurm-task-prolog.sh
LOG=${_SLURM_BOOT_LOG:-/var/log/slurm-boot.log}
ETC=${_SLURM_ETC:-/etc/slurm}
SPOOL=${_SLURM_SPOOL:-/var/spool/slurm}
RUN=${_SLURM_RUN:-/run/slurm}
MUNGE_DIR=${_SLURM_MUNGE_DIR:-/etc/munge}
WAIT_SECONDS=${_SLURM_WAIT_SECONDS:-30}
LOGDIR=${_SLURM_LOGDIR:-/var/log/slurm}
MUNGE_RUN=${_SLURM_MUNGE_RUN:-/run/munge}

log() { echo "$(date '+%F %T') slurm-boot: $*" >> "$LOG" 2>/dev/null || true; }

status() {
    mkdir -p "$RUN" 2>/dev/null
    echo "$*" > "$RUN/boot-status" 2>/dev/null || true
}

if ! source "${_CPU_LAYOUT_LIB:-/usr/local/lib/cpu-layout.sh}" 2>/dev/null; then
    log "cannot source cpu-layout.sh"
    status "skipped: cannot source cpu-layout.sh"
    [[ ${1:-} == start ]] && exit 0
    exit 1
fi

# Prints the /dev/nvidiaM minor of each GPU, one per line, in nvidia-smi index
# order. Nothing if there is no nvidia-smi or no GPU.
_gpu_minors() {
    local smi="${_SLURM_SMI:-nvidia-smi}"
    command -v "$smi" >/dev/null 2>&1 || return 0
    "$smi" -q 2>/dev/null | sed -n 's/^[[:space:]]*Minor Number[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p'
}

# Prints the node memory in MiB: min(cgroup limit, MemTotal).
_mem_mib() {
    local v2="${_MEM_CGROUP_V2:-/sys/fs/cgroup/memory.max}"
    local v1="${_MEM_CGROUP_V1:-/sys/fs/cgroup/memory/memory.limit_in_bytes}"
    local meminfo="${_MEMINFO:-/proc/meminfo}"
    local mib limit
    mib=$(( $(sed -n 's/^MemTotal:[[:space:]]*\([0-9]*\) kB.*/\1/p' "$meminfo") / 1024 ))
    for f in "$v2" "$v1"; do
        [[ -f $f ]] || continue
        limit=$(< "$f")
        [[ $limit =~ ^[0-9]+$ ]] || continue
        limit=$(( limit / 1048576 ))
        (( limit > 0 && limit < mib )) && mib=$limit
    done
    echo "$mib"
}

# Prints "reserve pool default" in MiB for a node of $1 MiB and $2 job CPUs.
# The reserve is max(4 GiB, 10% of the node), or half the node when 4 GiB would
# leave nothing. DefMemPerCPU is the pool split over the job CPUs, at least 1.
_mem_split() {
    local node=$1 ncpu=$2 reserve def
    reserve=$(( node / 10 > 4096 ? node / 10 : 4096 ))
    if (( reserve >= node )); then
        reserve=$(( node / 2 ))
        log "warning: small memory ($node MiB); reserving half ($reserve MiB)"
    fi
    def=$(( (node - reserve) / ncpu ))
    (( def > 1 )) || log "warning: DefMemPerCPU is only $(( def > 0 ? def : 1 )) MiB ($node MiB node, $ncpu job CPUs)"
    echo "$reserve $(( node - reserve )) $(( def > 0 ? def : 1 ))"
}

render() {
    local out=$1 host jobs maxid1 spec="" id g s c h node_mib reserve pool def
    host=$(hostname -s)
    jobs=$(cpu_job_cores)
    [[ -n $jobs ]] || { log "no job cores"; return 1; }
    mkdir -p "$out"

    # Abstract CPU IDs that are not job cores go in CpuSpecList. With SMT the
    # abstract IDs follow the sysfs topology; otherwise they equal machine IDs
    # and CPUs is the highest job core ID + 1.
    local -A is_job=()
    node_mib=$(_mem_mib)
    read -r reserve pool def < <(_mem_split "$node_mib" "$(_cpu_expand "$jobs" | wc -l)")
    # mem-config is read by resource-monitor; start installs it into $RUN.
    printf 'reserve_mib=%s\npool_mib=%s\ndef_mem_per_cpu_mib=%s\n' "$reserve" "$pool" "$def" > "$out/mem-config"

    local layout shape="" abs=()
    while read -r id; do is_job[$id]=1; done < <(_cpu_expand "$jobs")
    if layout=$(cpu_smt_layout "$jobs"); then
        read -r s c h <<< "${layout%%$'\n'*}"
        shape=" Sockets=$s CoresPerSocket=$c ThreadsPerCore=$h"
        mapfile -t abs < <(tail -n +2 <<< "$layout")
    else
        mapfile -t abs < <(seq 0 "$(_cpu_expand "$jobs" | tail -n1)")
    fi
    maxid1=${#abs[@]}
    spec=$(for (( id = 0; id < maxid1; id++ )); do
        [[ -n ${is_job[${abs[id]}]:-} ]] || echo "$id"
    done | _cpu_compress)

    local minors
    mapfile -t minors < <(_gpu_minors)
    g=${#minors[@]}
    local smi="${_SLURM_SMI:-nvidia-smi}" listed=0
    if command -v "$smi" >/dev/null 2>&1; then
        listed=$("$smi" -L 2>/dev/null | grep -c '^GPU')
    fi
    (( g < listed )) && log "warning: parsed $g GPU minors but nvidia-smi -L lists $listed"
    : > "$out/gres.conf"
    local m
    for m in "${minors[@]}"; do
        echo "Name=gpu File=/dev/nvidia$m" >> "$out/gres.conf"
    done

    {
        cat <<CONF
ClusterName=dev
SlurmctldHost=$host(127.0.0.1)
AuthType=auth/munge
SlurmUser=root
SlurmdUser=root
StateSaveLocation=/var/spool/slurm/ctld
SlurmdSpoolDir=/var/spool/slurm/d
SlurmctldLogFile=/var/log/slurm/slurmctld.log
SlurmdLogFile=/var/log/slurm/slurmd.log
SlurmctldPidFile=/run/slurm/slurmctld.pid
SlurmdPidFile=/run/slurm/slurmd.pid
SelectType=select/cons_tres
SelectTypeParameters=CR_Core_Memory
DefMemPerCPU=$def
ProctrackType=proctrack/linuxproc
TaskPlugin=task/affinity
TaskPluginParam=None
SlurmdParameters=config_overrides
MpiDefault=none
# slurm-wlm 23.11.4 calls clone(CLONE_NEWPID | SIGCHLD) in env_array_user_default()
# for --get-user-env / --export=NONE; without CAP_SYS_ADMIN that fails with EPERM
# and calls fatal(), killing slurmd. 0 short-circuits to env_cache before clone().
GetEnvTimeout=0
# Without accounting the main scheduler can never start a queued job: it fails
# every one as InvalidAccount (assoc_mgr_validate_assoc_id returns an error when
# there are no association lists), which hides why the job waits and fills
# slurmctld.log. sched_interval=-1 turns it off. The backfill pass starts all
# queued jobs; bf_interval=1 runs it every second instead of every 30 s.
# Waiting jobs then show reason None. Measured with slurm-wlm 23.11.4.
# Backfill plans a waiting job's start by reserving whole nodes. With one node,
# one job waiting for a GPU held back every later job that could outlast its
# planned start, CPU-only ones included. bf_min_age_reserve=3600 lets later jobs
# that fit start until a job has waited an hour; then it gets its reservation,
# so a job needing many GPUs or cores still gets its turn. That needs time limits
# on the running jobs: with none, no start can be planned and nothing is reserved.
SchedulerParameters=bf_interval=1,sched_interval=-1,bf_min_age_reserve=3600
ReturnToService=2
# Keep finished jobs for a day so scontrol show job still has their ExitCode.
MinJobAge=86400
TaskProlog=$SLURM_PROLOG
# A SIGKILLed srun otherwise leaves its allocation (GPUs included) held forever.
InactiveLimit=60
# Whole-core allocation makes a bare srun -c 1 start one task per thread; the
# filter pins ntasks to 1 unless the user asked for more.
CliFilterPlugins=cli_filter/lua
CONF
        (( g > 0 )) && echo "GresTypes=gpu"
        local node="NodeName=$host NodeAddr=127.0.0.1 CPUs=$maxid1$shape RealMemory=$pool"
        [[ -n $spec ]] && node+=" CpuSpecList=$spec"
        (( g > 0 )) && node+=" Gres=gpu:$g"
        echo "$node State=UNKNOWN"
        echo "PartitionName=main Nodes=$host Default=YES MaxTime=INFINITE State=UP"
    } > "$out/slurm.conf"

    cat > "$out/cli_filter.lua" <<'LUA'
-- With whole-core allocation, srun -c 1 alone starts one task per thread of the core.
function slurm_cli_pre_submit(options, pack_offset)
  if options["cpus-per-task"] == "1" and options["ntasks"] == "1" then
    options["ntasks"] = "1"
  end
  return slurm.SUCCESS
end
function slurm_cli_setup_defaults(options, early_pass) return slurm.SUCCESS end
function slurm_cli_post_submit(offset, job_id, step_id) return slurm.SUCCESS end
LUA

    # cgroup/v2 needs systemd; v1 starts without enforcing anything.
    echo "CgroupPlugin=cgroup/v1" > "$out/cgroup.conf"
}

FAIL=""
# Runs a command, logging (never propagating) failure.
try() {
    "$@" >> "$LOG" 2>&1 || { log "failed: $*"; FAIL=${FAIL:-$*}; }
}

# Ubuntu's slurm-wlm ships /usr/sbin/slurm{ctld,d,stepd} as symlinks to
# *-wlm binaries; after `scontrol reconfigure`, Slurm re-execs /proc/self/exe
# so /proc/<pid>/comm becomes slurmctld-wlm / slurmd-wlm.
_SLURMD_RE='slurmd(-wlm)?'
_SLURMCTLD_RE='slurmctld(-wlm)?'
_SLURMSTEPD_RE='slurmstepd(-wlm)?'

# True when the controller answers and slurmd runs: nothing to restart.
_already_up() {
    timeout 2 scontrol ping 2>/dev/null | grep -q ' is UP' && pgrep -x "$_SLURMD_RE" >/dev/null 2>&1
}

# Stops the daemons, waiting (bounded) for them to exit, then SIGKILLs.
_stop_daemons() {
    local names=("$_SLURMD_RE" "$_SLURMCTLD_RE" slurmscriptd "$_SLURMSTEPD_RE" munged) n i
    command -v pkill >/dev/null 2>&1 || return 0
    for n in "${names[@]}"; do pkill -x "$n"; done
    for (( i = 0; i < 20; i++ )); do
        pgrep -x "$(IFS='|'; echo "${names[*]}")" >/dev/null 2>&1 || return 0
        sleep 0.5
    done
    for n in "${names[@]}"; do pkill -9 -x "$n"; done
    sleep 1
}

# Writes a minimal cached login environment for root so --export=NONE and
# --get-user-env succeed when GetEnvTimeout=0 short-circuits env_array_user_default.
_write_env_cache() {
    local dir="$SPOOL/ctld/env_cache"
    mkdir -p "$dir" 2>/dev/null || return 1
    cat > "$dir/root" <<'ENV'
PATH=/root/.pixi/bin:/root/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HOME=/root
USER=root
LOGNAME=root
SHELL=/bin/bash
ENV
    chmod 644 "$dir/root" 2>/dev/null || true
}

# Spawns the background watchdog in its own session and detached from stdio so
# callers (and bats) do not block or tear it down with their process group.
_start_watchdog() {
    mkdir -p "$RUN" 2>/dev/null || true
    if command -v setsid >/dev/null 2>&1; then
        setsid bash "$0" watchdog </dev/null >/dev/null 2>&1 3>&- &
    else
        nohup bash "$0" watchdog </dev/null >/dev/null 2>&1 3>&- &
    fi
}

# Restarts any dead Slurm daemon without wiping state or killing running jobs.
recover() {
    mkdir -p "$(dirname "$LOG")" "$RUN" 2>/dev/null
    [[ -f $ETC/slurm.conf ]] || return 0
    FAIL=""
    local restarted=()

    if ! pgrep -x munged >/dev/null 2>&1; then
        log "recover: munged not running; restarting"
        try timeout 30 su -s /bin/sh munge -c munged
        restarted+=(munged)
    fi
    if ! pgrep -x "$_SLURMCTLD_RE" >/dev/null 2>&1; then
        log "recover: slurmctld not running; restarting (preserving state)"
        [[ -f $SPOOL/ctld/env_cache/root ]] || _write_env_cache || true
        try timeout 30 slurmctld
        restarted+=(slurmctld)
    fi
    if ! pgrep -x "$_SLURMD_RE" >/dev/null 2>&1; then
        log "recover: slurmd not running; restarting (preserving running jobs)"
        try timeout 30 slurmd
        restarted+=(slurmd)
    fi

    (( ${#restarted[@]} > 0 )) || return 0

    local host state
    host=$(hostname -s)
    state=$(timeout 2 sinfo -h -o '%t' 2>/dev/null | head -n1)
    if [[ $state == down* || $state == drain* ]]; then
        log "recover: node state is '$state'; resuming $host"
        try timeout 5 scontrol update "NodeName=$host" State=RESUME
    fi

    if [[ -z $FAIL ]]; then
        log "recover: restarted ${restarted[*]}"
        status ok
        return 0
    fi
    log "recover: failed (${FAIL})"
    status "failed: recover ${FAIL}"
    return 1
}

# Polls Slurm daemons and runs non-destructive recovery if any exits.
# Single-instance via flock; backs off if daemons crash-loop.
watchdog() {
    mkdir -p "$(dirname "$LOG")" "$RUN" 2>/dev/null
    exec 9>"$RUN/watchdog.lock"
    flock -n 9 || return 0
    echo "$$" > "$RUN/watchdog.pid" 2>/dev/null || true
    trap 'rm -f "$RUN/watchdog.pid" 2>/dev/null || true' EXIT

    local interval="${_SLURM_WATCHDOG_INTERVAL:-10}"
    local max_ticks="${_SLURM_WATCHDOG_TICKS:-0}"
    local window=120 max_restarts=5 backoff=60
    (( max_ticks > 0 )) && backoff="$interval"
    local ticks=0 restarts=() now kept=() ts

    while (( max_ticks == 0 || ticks < max_ticks )); do
        sleep "$interval"
        ticks=$(( ticks + 1 ))
        if [[ -f $ETC/slurm.conf ]] && {
            ! pgrep -x "$_SLURMD_RE" >/dev/null 2>&1 \
            || ! pgrep -x "$_SLURMCTLD_RE" >/dev/null 2>&1 \
            || ! pgrep -x munged >/dev/null 2>&1
        }; then
            now=$SECONDS
            kept=()
            for ts in "${restarts[@]}"; do
                (( now - ts < window )) && kept+=("$ts")
            done
            restarts=("${kept[@]}")
            if (( ${#restarts[@]} >= max_restarts )); then
                log "watchdog: crash loop (${#restarts[@]} restarts in ${window}s); backing off ${backoff}s"
                status "failed: slurm daemon crash loop"
                restarts=()
                sleep "$backoff"
                continue
            fi
            restarts+=("$now")
            recover || true
        fi
    done
}

start() {
    mkdir -p "$(dirname "$LOG")" 2>/dev/null
    log "start"

    if _already_up; then
        log "already up"
        status ok
        return 0
    fi
    if [[ -z $(cpu_job_cores) ]]; then
        log "no job cores; skipping Slurm"
        status "skipped: no job cores"
        return 0
    fi

    _stop_daemons
    rm -rf "$SPOOL/ctld"
    mkdir -p "$SPOOL/ctld" "$SPOOL/d" "$LOGDIR" "$RUN" "$MUNGE_RUN" "$MUNGE_DIR" "$ETC" 2>/dev/null
    _write_env_cache || log "warning: cannot write env_cache/root"

    try render "$ETC"
    # Atomic: resource-monitor never sees a partial file.
    local mc="$RUN/mem-config"
    { cp "$ETC/mem-config" "$mc.tmp.$$" && chmod 644 "$mc.tmp.$$" && mv -f "$mc.tmp.$$" "$mc"; } 2>/dev/null \
        || { rm -f "$mc.tmp.$$" 2>/dev/null; log "warning: cannot write mem-config"; }
    # Fresh key per pod: the one the apt package makes is public in the image.
    local key="$MUNGE_DIR/munge.key"
    rm -f "$key"
    local old_umask
    old_umask=$(umask); umask 077
    try dd if=/dev/urandom of="$key" bs=1 count=1024
    umask "$old_umask"
    try chown munge:munge "$key" "$MUNGE_RUN"
    try chmod 400 "$key"
    # timeout: a daemon that hangs in the foreground must not block boot.
    try timeout 30 su -s /bin/sh munge -c munged
    try timeout 30 slurmctld
    try timeout 30 slurmd

    local end=$(( SECONDS + WAIT_SECONDS ))
    while (( SECONDS < end )); do
        if timeout 2 sinfo -h -o '%t' 2>/dev/null | grep -qx 'idle'; then
            log "node idle"
            status ok
            _start_watchdog
            return 0
        fi
        sleep 1
    done
    log "node not idle after ${WAIT_SECONDS}s"
    status "failed: ${FAIL:-node not idle after ${WAIT_SECONDS}s}"
}

case ${1:-} in
    render) render "${2:?usage: slurm-boot render <outdir>}" ;;
    start) start || true ;;
    recover) recover ;;
    watchdog) watchdog ;;
    *) echo "usage: slurm-boot render <outdir> | start | recover | watchdog" >&2; exit 2 ;;
esac
