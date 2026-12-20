# shellcheck shell=bash
# Sourced, never executed — no shebang by design; the directive above is what
# lets shellcheck know the target shell.
#
# Pins interactive shells to their reserved "shell cores" and hides GPUs, so
# agent swarms in shells cannot starve Slurm jobs of CPU or GPU. The core
# layout (usable cores, shell/job split, quota handling) lives in cpu-layout.sh.
#   1. CPU affinity mask (taskset) — fixes sched_getaffinity-based discovery
#      (glibc nproc, Python os.sched_getaffinity, OpenMP, Rust num_cpus/Rayon)
#   2. Thread-count env vars — belt-and-suspenders for libs that read env vars
#      before querying the kernel (BLAS, Numba, Julia, TF, etc.)
#   3. CUDA_VISIBLE_DEVICES="" — GPUs are for Slurm jobs only.
#
# Inside a Slurm job (SLURM_JOB_ID set) Slurm has already set affinity, threads
# and GPUs for the job, so this does nothing.
#
# Installed to /etc/profile.d/ (login shells) and sourced from .bashrc
# (interactive non-login shells). Guard makes double-sourcing a no-op.
#
# Override paths for testing: _CPU_LAYOUT, plus the cgroup/status overrides
# documented in cpu-layout.sh.

[ -n "$BASH_VERSION" ] || return 0

[[ -n ${_CGROUP_THREADS_APPLIED:-} ]] && return 0
[[ -n ${SLURM_JOB_ID:-} ]] && return 0

# shellcheck source=cpu-layout.sh
# A missing library must not break every login: do nothing, quietly.
source "${_CPU_LAYOUT:-/usr/local/lib/cpu-layout.sh}" 2>/dev/null || return 0

_SHELL_CORES=$(cpu_shell_cores)

if command -v taskset >/dev/null 2>&1; then
    taskset -cp "$_SHELL_CORES" "$$" >/dev/null 2>&1 || true
fi

cpu_export_threads "$(cpu_list_count "$_SHELL_CORES")"
export CUDA_VISIBLE_DEVICES=""
export _CGROUP_THREADS_APPLIED=1

unset _SHELL_CORES
