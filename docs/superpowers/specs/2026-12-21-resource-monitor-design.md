# Resource monitor: GPU, CPU and RAM reservations in Slurm

Status: approved 2026-12-22 (RAM reserved through Slurm, option 2). SMT amendments: see the plan, docs/superpowers/plans/2026-12-21-resource-monitor.md.
Builds on `docs/superpowers/specs/2026-12-20-slurm-dev-pod-design.md` (merged in PR #26).

## Why

Agent swarms on the dev pod fought over CPUs and GPUs. PR #26 put every heavy job
behind single-node Slurm: GPUs through `--gres=gpu:N`, cores through `-c N`. Two gaps
remain:

1. **A reservation is only as good as its size.** An agent that asks for `-c 32` and
   runs a single-threaded script holds 31 cores nobody else can get. Today only GPUs
   are checked (`gpu-lock-monitor`); cores are not.
2. **Memory is not reserved at all.** Slurm runs with `CR_Core`, so ten jobs can start
   that together need more RAM than the pod has. The first sign is pod-guard pausing
   processes or the kernel OOM-killing one.

The user wants RAM reserved through Slurm like cores and GPUs, and one monitor that
tells the owning agent when any of the three is used inefficiently, with the same
behavior the GPU alerts already have.

## Goals

- Slurm schedules memory: every job holds a memory reservation, by default
  proportional to its cores, or what it asks for with `--mem` / `--mem-per-cpu`.
- One daemon, renamed `resource-monitor`, judges each running job's GPUs (as today),
  cores and memory, and alerts the agent session that started the job.
- Alerts reach agents exactly as GPU alerts do today: same session attribution, same
  hook delivery (Claude Code asyncRewake + PostToolUse, agy PreInvocation), same
  repeat rule, same `_unowned.jsonl` for jobs without a session.
- `resource-monitor status` shows the per-GPU table (as today) plus a per-job table.
- Agents know how to size jobs: `generic/CLAUDE.md` explains `--mem` and the default.

## Non-goals

- **Enforcement.** No cgroup limits (the parent spec rules them out: cgroup/v2 needs
  systemd, cgroup/v1 enforces nothing here). A job can exceed its reservation; the
  monitor reports it, pod-guard remains the last-resort safety net.
- Watching processes outside Slurm jobs for CPU or memory. Shells and agents live on
  the shell cores and the shell memory reserve; pod-guard covers pod-wide pressure.
- Accounting (slurmdbd), history, multi-node.

## Anti-goals (would make this a failure even if it works)

- **Alert noise.** A job that took the default memory share and uses little of it must
  not be told it is wasteful. Agents that get frequent false alerts learn to ignore them.
- **Advice that breaks jobs.** A suggested size must leave headroom above what the job
  actually used; never suggest less than the job's peak.
- **Silent loss of the old hooks.** After the rename, agents must not get duplicate
  alerts (old + new hook) or none (old hook removed, new not installed).

## Approaches considered (memory)

1. **Watch only.** No reservation; alert when a job uses a large share of pod memory.
   Cheapest, but nothing stops oversubscription at scheduling time, and there is no
   "reserved vs used" to judge. Rejected by the user.
2. **Reserve memory through Slurm (chosen).** `CR_Core_Memory`, a default share per core,
   `--mem` for more. Jobs queue when memory is gone instead of starting and fighting.
   Costs: agents learn `--mem`; a job can wait for memory while cores are free;
   still no enforcement.
3. **Reserve and enforce with cgroups.** Ruled out by the parent spec's cgroup findings.

## Design

### Slurm memory reservation (`generic/slurm-boot.sh`)

- `SelectTypeParameters=CR_Core_Memory`.
- **Shell memory reserve.** Memory for shells, agents, daemons and `/dev/shm` stays out of
  Slurm's pool: node `RealMemory` = node memory (as today, `_mem_mib`) minus the reserve.
  Reserve = max(4 GiB, 10% of node memory). Dev pod: 900 GiB → 90 GiB reserve, 810 GiB
  for jobs. *My call, a first guess; the pod test measures agent memory under a swarm
  and resizes it.*
  - Reducing `RealMemory` is chosen over `MemSpecLimit`, because Slurm documents
    `MemSpecLimit` in terms of the cgroup task plugin, which we don't run.
- **Default share.** `DefMemPerCPU` = floor(job pool MiB / number of job cores).
  Dev pod: 810 GiB / 112 ≈ 7.2 GiB per core. Since the default is proportional, cores and
  memory run out together unless a job explicitly asks for more memory.
- A request larger than the pool is rejected at submit time (Slurm's normal behavior).
- `slurm-boot` writes the reserve, pool and default share to `/run/slurm/mem-config`
  (see builder-check answer 6).
- Small pods: the same rule applies (4 GiB floor). A pod whose memory is under ~8 GiB
  ends up with a tiny pool; that is acceptable, it is reported in boot status.

### Monitor rename

| Old | New |
|-----|-----|
| `gpu-lock-monitor` (`/usr/local/bin`) | `resource-monitor` |
| `gpu-lock-hook.sh` | `resource-monitor-hook.sh` |
| `/run/gpu-lock-monitor` | `/run/resource-monitor` |
| `generic/test/gpu_lock_monitor.bats` | `generic/test/resource_monitor.bats` |

- **Hook migration.** When the daemon merges its hooks into Claude Code's
  `settings.json` and agy's `hooks.json`, it first removes any hook entry whose command
  names `gpu-lock-hook.sh`, then merges the new entries, in the same write. Idempotent;
  the existing re-merge-on-rewrite loop keeps working.
- No compatibility alias for the old command name. Every reference in the repo
  (`CLAUDE.md`, READMEs, `extend-bashrc.sh`, `Dockerfile`, `coreweave/README.md`)
  moves to the new name.

### Settings: command-line flags

The user's rules forbid behavior-changing environment variables, and the monitor's
`GPU_MON_*` settings are exactly that. They become flags on `resource-monitor run` /
`start`, with the same defaults, plus new ones below. Test-only locator overrides
(`_GPU_MON_SMI` etc.) may stay environment variables, renamed `_RES_MON_*`.

| Flag | Default | Meaning |
|------|---------|---------|
| `--dir` | `/run/resource-monitor` | alerts, status, log |
| `--interval` | 5 s | sample period (GPU, CPU) |
| `--mem-interval` | 30 s | memory sample period (PSS reads cost more) |
| `--window` | 600 s | averaging window |
| `--grace` | 600 s | how long a job holds a resource before it is judged |
| `--gpu-thresh` | 50 % | GPU underused below this mean utilization |
| `--cpu-thresh` | 50 % | cores underused below this share of allocated cores |
| `--mem-thresh` | 50 % | memory underused below this share of the reservation (peak) |
| `--mem-over-grace` | 60 s | how long a job may stay above its reservation |
| `--repeat` | 1800 s | seconds between repeats of one alert |
| `--outside-grace` | 120 s | GPU use outside Slurm before flagging |

*The thresholds are first guesses; the pod test checks them against real jobs.*

### What is measured, per running job

The job's processes come from `scontrol listpids` (as today).

- **GPU:** unchanged.
- **Cores used:** sum of utime+stime (`/proc/<pid>/stat`) across the job's processes,
  differenced between samples, divided by wall time = cores in use. Processes that exit
  between samples lose their last slice; acceptable. There are no per-job cgroups to
  read instead.
- **Cores allocated:** the job's CPU count from `scontrol show job` (`NumCPUs`).
- **Memory used:** sum of PSS (`/proc/<pid>/smaps_rollup`, `Pss:`) across the job's
  processes, every `--mem-interval`. PSS, not RSS, so shared libraries and forked
  workers are not counted many times. Files a job writes to `/dev/shm` are not
  attributed to it (known gap; pod-guard still sees them).
- **Memory reserved:** the job's `mem=` from `TRES` in `scontrol show job`.
- **Default share** for the job: its allocated CPUs × `DefMemPerCPU`.

### Alert kinds

All kinds judge only after the job has held the resource for `--grace`, over the last
`--window`, except `mem-over`.

| Kind | Rule | Example message gist |
|------|------|----------------------|
| `gpu-idle` | as today's `idle` | unchanged wording |
| `gpu-underused` | as today's `underused` | unchanged wording |
| `gpu-outside-slurm` | as today's `outside-slurm` | unchanged wording |
| `cpu-idle` | mean cores used < 0.1 | "job 42 has held 16 cores for 25 min and used almost none; if it's an idle `srun --pty` shell, exit it" |
| `cpu-underused` | allocated ≥ 2 and mean used < `--cpu-thresh` % of allocated | "job 42 used 3.1 of 32 cores over 10 min; rerun with `-c 4`" |
| `mem-over` | used > reserved for `--mem-over-grace` | "job 42 uses 61 GiB but reserved 29 GiB; other jobs were promised that memory. Rerun with `--mem=72G`" |
| `mem-underused` | reserved > default share **and** peak in window < `--mem-thresh` % of reserved | "job 42 reserved 400 GiB and peaked at 40 GiB; rerun with `--mem=48G`" |

- **Suggested sizes:** cores = ceil(peak of 1-minute mean usage over the window), at
  least 1; memory = peak × 1.2, rounded up to a whole GiB. Never below the observed peak.
- The `mem-underused` gate (only jobs that asked for more than their default share) is
  the anti-noise rule: a default-share job never gets that alert, because with a
  proportional default it cannot hold memory that would otherwise be free.
- Repeat, delivery, attribution, `_unowned.jsonl`: unchanged from the GPU monitor.
- **Slurm unavailable:** as today — nothing is judged and no timer advances.

### `resource-monitor status`

Keeps the per-GPU table. Adds a per-job table: job id, owner session, command,
held for, cores allocated / used (mean over window), memory reserved / used now / peak,
GPUs, and any active alert kind. Also prints the shell memory reserve and default share.

### Agent guidance (`generic/CLAUDE.md`)

Replace the CPU/GPU section's sizing advice with: every `srun`/`sbatch` gets cores,
memory and optional GPUs; the default memory is about 7 GB per core on the dev pod
(print the real value from boot status); ask `--mem` for more; size from what a
previous run used (`resource-monitor status` shows it); an alert means resize, not
ignore.

### pod-guard

Unchanged. It still pauses non-Slurm-daemon processes under memory pressure and is the
safety net for jobs that exceed their reservation.

### Slurm agent skill (added 2026-12-21 at the user's request)

The image ships a skill that teaches agents Slurm as this pod runs it. No public Slurm
skill fits (they target multi-node sites reached over SSH: accounts, partitions, login
nodes), so it is written here, borrowing only general habits (`set -euo pipefail` in
job scripts, no `srun` around `mpirun`).

- **Source:** `generic/skills/slurm/SKILL.md` in this repo. Installed at build time to
  `/root/.claude/skills/slurm/` (Claude Code) and agy's user skills directory (the same
  place `npx skills add` puts agy skills in dlaub-togo's setup; builder confirms the path).
- **Trigger description:** running anything CPU-heavy, memory-heavy or on a GPU; any
  `srun`/`sbatch`/`squeue`; a resource-monitor alert; a pending or failed job.
- **Contents:**
  1. The pod: one node; shell cores vs job cores; memory reserve and default share; GPU
     count. Real values come from `/run/slurm/mem-config`, `sinfo`, `scontrol show node`;
     the skill never hard-codes dev-pod numbers as facts.
  2. Sizing: `srun -c N --mem=XG [--gres=gpu:N]`; size from the last run in
     `resource-monitor status`; what each alert kind means and the fix.
  3. Long jobs: `sbatch --wait` or a background Bash call so the agent's tool call does
     not block; `srun --pty bash` rather than `salloc`; output files and `scontrol show job`.
  4. Troubleshooting: pending reasons (`squeue -o %R`), Slurm down (boot status, logs),
     empty `CUDA_VISIBLE_DEVICES`, nested jobs.
- `generic/CLAUDE.md` keeps a short Slurm section: the one-line rule (heavy work goes
  through `srun`/`sbatch`) and a pointer to the skill. Details move into the skill.

## Builder-check answers (my calls)

1. **Directory and hook settings.** `--dir` is for tests; production always uses
   `/run/resource-monitor`. The hook script reads only locator overrides,
   `_RES_MON_DIR` and `_RES_MON_WATCH_POLL` (renamed from `GPU_MON_DIR` /
   `GPU_MON_WATCH_POLL`), with the fixed defaults. `status` accepts `--dir` too.
   `start` passes its flags through to `run`.
2. **CPU-only pods.** The monitor starts whenever Slurm is installed
   (`/usr/local/bin/resource-monitor` exists and `scontrol` is on PATH), not only when
   `nvidia-smi` exists. With no `nvidia-smi` it skips GPU sampling and judges cores
   and memory only; the GPU table in `status` says "no GPUs".
3. **Alert schema.** The hook forwards only `message` (checked: `gpu-lock-hook.sh`
   prints `a["message"]`). Every alert keeps `time`, `kind`, `job`, `pid`, `message`;
   GPU kinds keep `gpu` and their numbers; CPU kinds add `cores_alloc`, `cores_used`;
   memory kinds add `mem_reserved_mib`, `mem_used_mib`, `mem_peak_mib`.
4. **Kind names.** The JSON `kind` value changes to the prefixed names
   (`gpu-idle` etc.). Tests update. Alert files live in `/run`, which a pod restart
   clears, so there is nothing to migrate.
5. **`mem-over`.** Fires when every memory sample in the last `--mem-over-grace`
   seconds is above the reservation, with at least two samples. Same `--repeat` rule.
   Suggested `--mem` = peak × 1.2 rounded up to a GiB, capped at the pool; if the cap
   bites, the message says the job needs more memory than jobs can reserve here.
6. **Where the memory numbers live.** A sibling file `/run/slurm/mem-config` with
   `reserve_mib=`, `pool_mib=` and `def_mem_per_cpu_mib=` lines. `boot-status` stays a
   single status string because tests and `CLAUDE.md` read it that way.
7. **Default share.** Uses the job-core count (the cores in `cpu-layout.sh`'s job list),
   not `CPUs=maxid1`. A core here is one logical CPU, the unit `-c` counts. Minimum
   `DefMemPerCPU` is 1 MiB; anything that small is logged in boot status as a warning.
8. **Cores used.** Sum of per-pid CPU-time deltas; a pid seen for the first time
   contributes from its next sample; pids that come and go are handled as they appear.
   The first window after a job starts is covered by `--grace`.
9. **Hook migration.** Remove every hook entry, in any event and matcher, whose command
   string contains `gpu-lock-hook.sh`, in both files, then merge the new entries.
10. **Other references.** Rename everywhere outside `docs/`: the Dockerfile install path
    becomes `/opt/resource-monitor/`, plus `coreweave/README.md` and anything a grep finds.

## Tests (builder's call on structure; these behaviors must be covered)

- `slurm-boot render`: `CR_Core_Memory`, `RealMemory` = memory − reserve, `DefMemPerCPU`
  = pool / job cores, 4 GiB floor on a small pod.
- Monitor, with the existing fake `scontrol`/`nvidia-smi`/`/proc` pattern:
  - each alert kind fires, and does not fire just under its threshold;
  - `mem-underused` never fires for a default-share job;
  - `cpu-underused` never fires for a 1-core job;
  - suggested sizes are ≥ peak;
  - hook migration removes `gpu-lock-hook.sh` entries and adds the new ones once, for
    both Claude Code and agy files;
  - flags parse and override defaults.
- Real-Slurm container check: `srun --mem` larger than the pool is rejected; a job
  without `--mem` gets cores × `DefMemPerCPU`; two jobs that together exceed the pool
  queue.

## Pod test additions (with the existing T7 checks)

- Measure total memory of shells + agents during a swarm → resize the 10% reserve.
- Run a few real jobs and check the thresholds produce sensible alerts.

## Left to the builder

- Code structure inside the monitor (one file or a small package), as long as the
  installed command is `resource-monitor` and the hook script is
  `resource-monitor-hook.sh`.
- Exact message wording within the gists above.
