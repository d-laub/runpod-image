---
name: slurm
description: Use when running anything on this pod that is CPU-heavy, memory-heavy, longer than a minute, or needs a GPU (training, tests, builds, data processing); when using srun, sbatch, squeue, scontrol or scancel; when a resource-monitor alert arrives; or when a job is pending, failed, or Slurm is unreachable.
---

# Slurm on this pod

## Overview

This pod is one machine shared by several agents. Single-node Slurm hands out
its cores, memory and GPUs; nothing else does. **Every heavy command runs as a
Slurm job sized to what it really uses.** Your shell is deliberately small: a
few cores shared by every agent's shell, and no GPU.

## Read the pod first

The numbers differ per pod. Read them, never assume them:

| What | Command |
|------|---------|
| Is Slurm up | `cat /run/slurm/boot-status` (`ok`, `skipped: ...`, `failed: ...`) |
| Cores and memory jobs can use, now free | `scontrol show node \| grep -E 'CPUEfctv\|CPUAlloc\|RealMemory\|AllocMem\|Gres'` |
| Default memory per core, shell reserve | `cat /run/slurm/mem-config` (`def_mem_per_cpu_mib`, `reserve_mib`, `pool_mib`) |
| Jobs and why they wait | `squeue -o '%i %j %T %M %C %m %b %R'` |
| What jobs actually use | `resource-monitor status` |

`sinfo` counts the shell cores too; use `CPUEfctv` for job capacity.

## Size every job: cores, memory, GPUs

```bash
srun -c 8 --mem=40G --gres=gpu:1 pixi run python train.py
```

- **Cores (`-c`)**: what the job really runs in parallel. A job gets 1 core
  without `-c`. Slurm hands out whole physical cores, so an odd `-c` is rounded
  up (on a 2-thread-per-core pod `-c 1` holds 2 CPUs). Thread variables (`OMP_NUM_THREADS`,
  `PYTEST_XDIST_AUTO_NUM_WORKERS` and others) equal your `-c`. For worker pools a tool sizes
  itself (data loader workers, `multiprocessing.Pool()`, `make -j`), pass
  `$SLURM_CPUS_PER_TASK` explicitly: many tools count the whole machine.
- **Memory (`--mem`)**: without it a job reserves NumCPUs (the allocated CPUs, `scontrol show job`) × `def_mem_per_cpu_mib`.
  Pass `--mem` only when you have evidence the job needs more than that
  default (a measured peak, or the size of data it loads into memory); then
  ask for that need plus about 20%. No evidence: leave `--mem` off. A guess
  above the default holds memory other jobs could use, and resource-monitor
  flags it. Slurm does not enforce the reservation, so going over takes memory
  other jobs were promised; `resource-monitor` reports it.
- **GPUs (`--gres=gpu:K`)**: whole cards. Allocate them only for the GPU phase.
- **Size from evidence**: a previous run's peak (`resource-monitor status`
  while it runs), the size of the data it loads, the worker count it uses.

## Don't block your own tool call

A queued `srun` waits until resources free up, which can outlast your tool
call's timeout.

| Job | Use |
|-----|-----|
| Under a few minutes and resources are free | `srun ...` |
| Longer, or you can't be sure it starts now | `sbatch -J name -c N --mem=XG -o /root/logs/name-%j.log --wrap 'cd /path && cmd'` |
| Longer, and you need its exit code | the same with `sbatch --wait`, run as a background command |
| Many similar jobs | one `sbatch --array=0-19` script, indexing inputs by `$SLURM_ARRAY_TASK_ID` |

`sacct` does not work (no accounting). A finished job leaves `squeue`;
`scontrol show job <id>` keeps its `ExitCode` for a day. Always write a log file.

## Interactive work

`srun -c N --mem=XG --gres=gpu:1 --pty bash` gives a shell inside a job. Your
tool calls usually cannot hold an interactive terminal: write a small script and
run it as a job instead, and give the user the `srun --pty` line to run
themselves. Never `salloc`: its shell stays on the shell cores with no GPU while
holding the allocation. Exit interactive jobs as soon as you are done.

## resource-monitor alerts

An alert names your job, what it reserved and what it used. Treat it as a bug
in how the job is sized or fed.

| Alert | Fix |
|-------|-----|
| `gpu-idle`, `gpu-underused` | move CPU phases out of the GPU job; feed the GPU faster (more loader workers, bigger batch) |
| `gpu-outside-slurm` | a process uses a GPU without a job holding it: stop it, rerun through Slurm |
| `cpu-idle` | the job holds cores and does nothing: often a forgotten `srun --pty`; exit or `scancel` it |
| `cpu-underused` | rerun with the suggested `-c`, or make the code use the cores |
| `mem-over` | rerun with the suggested `--mem`; if it is far over, stop it now, since other jobs can be OOM-killed |
| `mem-underused` | rerun with the suggested `--mem` |

A running job cannot be resized. If it is nearly done and nothing is queued
behind it (`squeue -t PD`), let it finish and size the next run correctly.
Tell the user what you changed.

## A job is pending

`squeue -o '%i %T %C %m %b %R'` shows the reason. `None` (usual for
`sbatch` jobs here) or `Resources`: its request does not fit what is free, or
it waits behind earlier jobs; compare with `scontrol show node`. `InvalidAccount`
(older images) is false: read it as `None`. Shrink the request if
it asked for more than it needs, or tell the user which jobs hold what. A GPU
showing 0% in `nvidia-smi` is still not yours to use: run on it only through a
job that Slurm gave it to.

A job that fits what is free starts at once, even behind waiting jobs. Once a job
has waited an hour, Slurm holds the whole node for its planned start: later
`sbatch` jobs then start only if their time limit ends before it. So pass
`-t <minutes>` when you know a safe upper bound (the job is killed at the limit):
short jobs can go first, and jobs needing many cores or GPUs get a planned start.
Without limits on the running jobs, a large job can wait indefinitely while small
ones keep arriving; tell the user if that happens.

## When Slurm is down

`srun`/`squeue` fail or hang ("Unable to contact slurm controller"):

1. Read `/run/slurm/boot-status`, `/var/log/slurm-boot.log`, `/var/log/slurm/*.log`.
2. Tell the user what you found.
3. `slurm-boot recover` restarts only missing daemons (`slurmd`, `slurmctld`,
   `munged`) without wiping state or killing running jobs; the watchdog runs it
   automatically every 10 s. `slurm-boot start` resets everything and **kills
   every running job** — run it only if `recover` cannot fix it and after the
   user agrees.

Until Slurm is back, **run nothing heavy in your shell**: no test suites, builds
or data processing, however short, niced or time-boxed, and never set
`CUDA_VISIBLE_DEVICES` yourself. The shell cores are shared by every agent's
shell; heavy work there stalls all of them. A deadline doesn't change this:
tell the user it can't run until Slurm is back, and offer the restart.

## Red flags

| Thought | Reality |
|---------|---------|
| "It's only 90 seconds / niced / in my own shell" | Shell cores are shared by every agent. Heavy work goes in a job, or waits. |
| "GPU 5 is at 0%, I'll just use it" | Unallocated to you means not yours. Use Slurm. |
| "`-n auto` / default workers will match the job" | Many tools count the whole machine. Use `$SLURM_CPUS_PER_TASK`. |
| "The default memory is probably enough" | Default = allocated CPUs (NumCPUs) × `def_mem_per_cpu_mib`. Compare it with what the job loads. |
| "I'll add a bit of `--mem` headroom to be safe" | Without evidence of need, the default is the right size. Padding is waste the monitor reports. |
| "`srun` it and wait" (for a long job) | Use `sbatch` and read the log; a queued `srun` blocks your tool call. |
