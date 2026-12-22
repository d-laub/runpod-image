# Single-node Slurm in the dev image

**Date:** 2026-12-20
**Status:** Approved

## Why

On the CoreWeave dev pod (one container, 8 GPUs, 120-CPU quota) agent swarms
fight over GPUs and CPUs. Two causes, both in the image today:

1. **GPUs.** Arbitration is an honor-system flock on `/root/.locks/gpuN`
   (`generic/CLAUDE.md`, "GPUs: locks only"). Agents that skip it, or default to
   GPU 0, collide. `gpu-lock-monitor` reports misuse after the fact; nothing
   prevents it.
2. **CPUs.** `cgroup-threads.sh` pins every shell to cores `0..N-1` (N = quota,
   120) and sets `OMP_NUM_THREADS` and friends to N. Every agent's build, solve,
   or data loader starts N threads, so ten agents oversubscribe the cores tenfold.

Success: many agents work at once, each heavy job gets its own cores and GPUs,
and work that bypasses the queue cannot starve queued jobs.

## Goals

- One way to claim GPUs and CPUs for heavy work: Slurm (`srun`, `sbatch`,
  `salloc`).
- A job gets exactly the GPUs it asked for (`CUDA_VISIBLE_DEVICES` set by Slurm)
  and is pinned to exactly the cores it asked for, with thread-count variables
  matching.
- Commands run outside Slurm see no GPU and run on a small set of shell cores
  that jobs never get.
- The same image works on the CoreWeave 8-GPU pod, RunPod GPU pods (often 1
  GPU, small CPU quota), and the CPU image (no GPU).
- Agents keep receiving GPU-misuse alerts through the existing hooks.

## Non-goals

- Multi-node Slurm, SUNK, or anything cluster-level.
- Memory scheduling. pod-guard already protects memory; Slurm schedules cores
  and GPUs only (`select/cons_tres`, `CR_Core`).
- Accounting (`slurmdbd`), fairshare, multiple partitions.

## Anti-goals

- Two GPU arbitration schemes at once. The flock scheme is removed, not kept
  alongside.
- A boot that fails because Slurm failed. `/start.sh` runs `pre_start.sh` under
  `set -e`; Slurm startup failures must be logged and survived (the pod comes up
  without Slurm, and `sinfo` makes that obvious).
- Requiring privileges the pod doesn't have (no `SYS_ADMIN`, no systemd).

## Constraints

- Base image: `runpod/base` on Ubuntu 24.04. Slurm from apt (`slurm-wlm`,
  23.11.x). No systemd: daemons are started by hand.
- Container runs as root. `SlurmUser=root`, `SlurmdUser=root`.
- cgroup v2 may be read-only or not delegated (pod-guard already handles the
  read-only case). Slurm must not depend on cgroups.
- `pre_start.sh` runs once at boot, before sshd and before any session.
- **The CoreWeave pod has an exclusive, sparse cpuset, not a CFS quota**
  (measured 2026-12-20 on the dev pod): `cpu.max` is `max`, and
  `Cpus_allowed_list` is `1-28,32-63,65-92,96-127` (120 cores; the kubelet's
  static CPU manager keeps cores 0, 29-31, 64, 93-95). RunPod pods use a CFS
  quota over the whole host instead. Core IDs must therefore come from the
  allowed list, never from `0..N-1`. (Today's `cgroup-threads.sh` pins to
  `0-119`, which on this pod silently drops cores 120-127 and leaves 8 allowed
  cores unused; this change fixes that.)
- Shell tests (bats) gate the image build in CI; new scripts need bats tests in
  `generic/test/` (and `coreweave/test/` for pod-guard).

## Approaches considered

| Approach | Trade-off | Verdict |
|---|---|---|
| Single-node Slurm inside the container | Real GPU and core allocation; agents know `srun`/`sbatch` well; ~1 day of work | **Chosen** |
| task-spooler (`ts -G N`) | ~1 hour; GPU queue only, no core pinning, less familiar to agents | Rejected: CPU contention is half the problem |
| CoreWeave SUNK (Slurm on Kubernetes) | Cluster-wide, days of setup with CoreWeave, pays off only with many nodes | Rejected: one node |

Within the chosen approach, enforcement is by CPU affinity
(`task/affinity`, `proctrack/linuxproc`) and `CUDA_VISIBLE_DEVICES`, not cgroups
(`proctrack/cgroup`, `task/cgroup`). Slurm's cgroup v2 support expects systemd
or a delegated cgroup tree, which an unprivileged container doesn't reliably
have. The cost: a job could escape on purpose (call `sched_setaffinity`, reset
`CUDA_VISIBLE_DEVICES`). Accidental escape is the problem being solved, and the
monitor still flags GPU use outside Slurm.

## Design

### Placement

Everything goes in the `generic` image, so RunPod and CoreWeave behave the
same and `CLAUDE.md` describes one scheme. Project images built on it
(`gvf-germ-som`) inherit it.

### Config generated at boot

A new script, `generic/slurm-boot.sh` (installed as
`/usr/local/bin/slurm-boot`, run from `pre_start.sh`, `|| true`), writes
`/etc/slurm/slurm.conf` and `/etc/slurm/gres.conf` from what the container
actually has, then starts the daemons:

- **Usable cores.** The ordered list of cores in PID 1's `Cpus_allowed_list`,
  cut to the first N, where N = the CFS quota if there is one (rounded down,
  as today), else the length of the list. One shared function, sourced by both
  `slurm-boot.sh` and `cgroup-threads.sh`, computes this, so there is one
  definition.
- **Shell cores and job cores.** If N ≥ 32, the first S usable cores are shell
  cores and the rest are job cores, with S = 8 to start (see "Sizing S"). If
  N < 32 there is no split: shells and jobs share all usable cores (a small
  RunPod pod can't spare 8 cores; contention there is accepted).
- **Telling Slurm about the split.** Preferred: specialized cores
  (`CpuSpecList`), which Slurm never allocates to jobs. Whether `CpuSpecList`,
  `config_overrides` and `task/affinity` combine correctly on 23.11 with a
  sparse cpuset is unproven, so the plan's first task is a spike on a real
  container that answers it. If it doesn't work, the builder may use any other
  configuration with the same outcome (jobs are bound only to job cores, never
  to shell cores or to cores outside the allowed list, and `sinfo` shows the
  job-core count) without coming back for approval.
- **Node line.** One node, name = `$(hostname)`, `CPUs=N`, `Gres=gpu:G`, with
  `SlurmdParameters=config_overrides` so slurmd accepts a CPU count smaller than
  the hardware it detects. One partition, default, no time limit.
- **GPUs.** G = number of GPUs `nvidia-smi` lists (0 on the CPU image or when
  `nvidia-smi` is absent). `gres.conf` lists the device files explicitly, with
  no NVML autodetect, so there's no dependency on an NVML plugin package. Each
  entry is the `/dev/nvidiaM` whose minor number matches that GPU (from
  `nvidia-smi --query-gpu=index,...` or `nvidia-smi -q` "Minor Number"), in
  `nvidia-smi` index order, so a RunPod pod given a subset of a host's GPUs
  maps correctly. On the CoreWeave pod both are 0-7 (measured).
- **Job defaults.** Slurm's: a job with no `-c` gets 1 core; GPUs only with
  `--gres=gpu:K`; a job that doesn't fit waits in the queue (no `--immediate`).
- **Auth.** munge (key generated at boot, `munged` started first). The builder
  may use `auth/slurm` instead if it works on 23.11 without extra daemons.
- **State.** `StateSaveLocation` and spool dirs under `/var/spool/slurm`
  (ephemeral, fine: jobs don't survive a pod restart anyway).
- **Scheduler.** `select/cons_tres` with `CR_Core`; `proctrack/linuxproc`;
  `task/affinity`; `TaskPlugin` binds each task to its allocated cores by
  default (`TaskPluginParam` / `CpuBind` so that `srun` without `--cpu-bind`
  still binds).
- **TaskProlog.** Exports the thread-count variables that
  `cgroup-threads.sh` sets (`OMP_NUM_THREADS`, `MKL_NUM_THREADS`,
  `RAYON_NUM_THREADS`, ...) to the job's allocated CPU count, so a `-c 16` job
  runs 16 threads, not the shell's value. The variable list lives in one place,
  shared with `cgroup-threads.sh`.

### Shells

`cgroup-threads.sh` changes from "pin to `0..N-1`, threads = N" to "pin to the
shell cores, threads = number of shell cores", using the same split rule as
`slurm-boot.sh` (shared function). It also exports `CUDA_VISIBLE_DEVICES=""`
unless it is already set by Slurm (`SLURM_JOB_ID` present). So:

- An agent's plain `python train.py` sees no GPU and gets 8 cores.
- **Processes that don't start from an interactive shell.** Claude Code and
  agy are launched from a shell, so they and their Bash tools inherit the
  affinity and environment. To cover sshd, Jupyter and anything else `/start.sh`
  launches, `pre_start.sh` also pins its parent (`/start.sh`, PID 1's tree after
  it) to the shell cores before those start. A non-interactive process that
  skips `.bashrc` may still see GPUs; the monitor reports any GPU use outside
  Slurm, which is accepted as the remaining gap.
- `srun -c 16 --gres=gpu:1 python train.py` gets its own card and 16 job
  cores. Slurm propagates the caller's environment (`--export=ALL`, the
  default), so pixi envs and `PATH` carry over; the GPU plugin overwrites
  `CUDA_VISIBLE_DEVICES`, and TaskProlog overwrites the thread variables.

### Agent instructions

`generic/CLAUDE.md` replaces "GPUs: locks only" with a "Compute: Slurm only"
section:

- Anything heavy (GPU use, builds, solves, tests over a minute, data
  processing) goes through `srun -c N [--gres=gpu:K]` or `sbatch`. Size `-c` to
  what the job uses.
- Shells have no GPU and a few cores on purpose.
- A queued `srun` blocks until resources free up, which can outlast a tool
  call's timeout. For anything long, use `sbatch` (and `sbatch --wait` or
  `squeue` to follow it) or run `srun` in the background.
- `squeue`, `sinfo`, `scancel` to look and clean up; cancel your own jobs when
  done.
- Keep the GPU busy while the job holds it (carry over the existing guidance
  and the monitor's alert behavior).

### Monitor

`gpu-lock-monitor` keeps its job (alert the owning session about wasted or
misused GPUs) and its delivery path (`gpu-lock-hook.sh`, the Claude Code and
agy hooks), but its source of truth changes from flocks to Slurm:

- **GPU → job** from Slurm (e.g. `scontrol show job -d` / `squeue` with the
  `GRES` index), **job → processes** from `scontrol listpids` or the job's
  step pids.
- **Session** from the job processes' environment, as today
  (`CLAUDE_CODE_SESSION_ID`, `ANTIGRAVITY_ROOT_CONVERSATION_ID`).
- **Alerts** keep their meaning: *idle* and *underused* for a GPU allocated to
  a job, *unlocked* becomes *outside Slurm* (a process on a card that no job
  holds, or that belongs to a different job's allocation).
- Settings, grace periods and the `status` table stay; "lock held" columns
  become "job / allocated for".
- Name stays `gpu-lock-monitor` unless renaming is cheap; the builder decides
  (a rename must update the hook install paths and both READMEs in the same
  change).

`/root/.locks` and the flock instructions are removed.

### pod-guard

`coreweave/pod-guard.sh` adds `slurmctld`, `slurmd`, `slurmstepd` and `munged`
to the spared set, so a pause never freezes the scheduler. Job processes are
still paused as today.

### Docs

`generic/README.md` (monitor section, what the image includes) and
`coreweave/README.md` (daily use: `sinfo`, `squeue`) describe the new scheme.

### Testing on a real pod (decided)

The end-to-end check runs on the real `dev` pod: CI builds a test image tag
from the branch, and the user recreates `dev` with that tag at a quiet moment
(this wipes `/root` and stops running agents, so it is the user's call when).
Everything before that is validated in a local container (no GPUs, stubbed
`nvidia-smi`) and bats tests.

### `mutation-encoders` migration (decided, same project)

`mutation-encoders` takes `/root/.locks/gpuN` itself (`scripts/gpu_lock.sh`,
`src/mutation_encoders/evaluation/device.py`, the evo2 and gdc_wgs scripts)
and sets `CUDA_VISIBLE_DEVICES` directly. Under this design that bypasses
Slurm. A follow-up branch in that repo replaces the lock with
`srun --gres=gpu:1` (or `sbatch`), keeping its CPU fallback for pods without
Slurm. It ships together with the image change.

## Sizing S

8 shell cores is a starting value, not a measurement. Before fixing it, run a
typical swarm on the dev pod and record CPU used by everything outside Slurm
jobs (agent processes, editors, git, shells), e.g. per-second samples of the
shell cores' busy time. Pick S as the smallest core count that covers a high
percentile of that load. If measuring isn't possible during implementation,
ship 8 and note the measurement as a follow-up issue.

## Left to the builder

- munge vs `auth/slurm`.
- Exact `slurm.conf` keys for default binding and the CPU override.
- How the monitor queries Slurm (`scontrol` vs `squeue` formats) and how it
  maps GPU indices.
- Whether to rename `gpu-lock-monitor`.
- Test strategy for Slurm-dependent code in CI (stub `scontrol`/`squeue` the
  way the monitor already stubs `nvidia-smi` via `_GPU_MON_SMI`); a real
  end-to-end check on the dev pod before merging.
