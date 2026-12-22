# generic — project-agnostic RunPod dev image

The base `d-laub/runpod-image:latest` / `:gpu` / `:cpu`. Includes:

- dlaub-togo bash setup (oh-my-bash + agnoster-multiline theme + zellij config)
- pixi global tools (rg, bat, fd, zoxide, dvc, dvc-s3, rclone, awscli, uv, wandb, …)
- Rust toolchain (`cargo`, `cargo-binstall`, `cargo-update`)
- Claude Code + RTK + superpowers plugin + tilth + marimo + RunPod / SeqPro / genoray / GenVarLoader skills
- `HOME=/root` on the container filesystem — **ephemeral**, wiped on pod stop/redeploy. No network-volume persistence: code is git-tracked and pushed to GitHub, caches are baked into the image, and only large data (project images) lives on a volume via an explicit symlink. See `/root/.claude/CLAUDE.md` (shipped in the image) for the pattern.
- Single-node Slurm (`slurmctld`, `slurmd`, munge), started at boot from `/pre_start.sh` by `/usr/local/bin/slurm-boot`. The config is generated from the pod's real cpuset and GPUs. It arbitrates CPUs and GPUs for agents (see `CLAUDE.md`, "Compute: Slurm only")
- `resource-monitor`: watches the GPUs, cores and memory that Slurm jobs hold and tells the agent session owning a job when they sit idle or underused, memory outgrows its reservation, or a GPU is used outside Slurm (see below)
- A `slurm` agent skill (`generic/skills/slurm`), installed for Claude Code (`~/.claude/skills`), agy (`~/.gemini/config/skills`) and opencode (`~/.config/opencode/skills`)
- `persist-claude-logs`: at boot (`/pre_start.sh`), if a volume is mounted at `/workspace`, moves Claude chat logs (`~/.claude/projects`: transcripts + auto-memory; `~/.claude/history.jsonl`) to `/workspace/claude/` and symlinks them back, so `claude --resume` works across restarts. No volume → no-op
- Runtime config of rclone / aws (both `r2-scratch` and default profiles) / wandb / git identity from RunPod template secrets (re-wired into `/root` on every boot)

What it does **not** do: clone any project repo, pull any data. Bring your own. If you want a project-specific bootstrap (clone repo, `pixi install`, `dvc pull`, rclone-data-down), build a project image `FROM` this one (see the top-level README).

## RunPod template secrets

All optional — the image runs fine without any of them, just with the corresponding feature inert.

| Secret              | Purpose                                                    |
|---------------------|------------------------------------------------------------|
| `GITHUB_TOKEN`          | `gh auth setup-git` for private repo access over HTTPS; also installs skills from private repos (e.g. `standardmodelbio/lmx`) in the background on first shell — log at `~/.local/share/runpod-image/deferred-skills.log` |
| `R2_SCRATCH_ACCESS` | R2 access key — used by rclone / aws CLI / dvc-s3          |
| `R2_SCRATCH_SECRET` | R2 secret key                                              |
| `R2_ENDPOINT`       | R2 endpoint URL (e.g. `https://<account>.r2.cloudflarestorage.com`) |
| `WANDB_API_KEY`     | `wandb login` for run tracking                             |
| `GIT_USER_NAME`     | `git config --global user.name`; falls back to `gh api user .name` |
| `GIT_USER_EMAIL`    | `git config --global user.email`; falls back to `gh api user .email` |

## Build locally

```bash
# GPU
docker build generic/ -t ghcr.io/d-laub/runpod-image:gpu

# CPU
docker build \
  --build-arg BASE_IMAGE=runpod/base:1.0.3-ubuntu2404 \
  -t ghcr.io/d-laub/runpod-image:cpu \
  generic/
```

## Use on RunPod

Reference the image in a RunPod template:

- `ghcr.io/d-laub/runpod-image:latest` (= `:gpu` on the default branch)
- `ghcr.io/d-laub/runpod-image:gpu`
- `ghcr.io/d-laub/runpod-image:cpu`

No network volume is needed — `HOME=/root` is ephemeral by design. Push code to
GitHub before stopping a pod; nothing on disk survives a stop/redeploy.

## Slurm and the GPU lock monitor

Agents run heavy work through Slurm (see `CLAUDE.md`, "Compute: Slurm only").
Slurm starts at boot and is configured from the real cpuset and GPUs.

- **Shell cores.** On a pod with 32 or more usable cores, interactive shells
  (and the agents started from them) are pinned to the first 8 usable cores
  and have `CUDA_VISIBLE_DEVICES=""`. Slurm jobs get the remaining cores and
  all the GPUs. Smaller pods have no split.
- **Boot status and logs.** `/run/slurm/boot-status` holds `ok`,
  `skipped: <reason>` or `failed: <reason>` from the last `slurm-boot start`.
  Logs: `/var/log/slurm-boot.log` and `/var/log/slurm/*.log` (`slurmctld.log`,
  `slurmd.log`). `slurm-boot start` is a no-op when Slurm is healthy and
  restarts every daemon (killing running jobs) when it is half up. Finished
  jobs stay visible in `scontrol show job <id>` for a day (`MinJobAge`); there
  is no accounting, so `sacct` does not work.
- **Jobs.** A job gets 1 core without `-c`, and GPUs only with `--gres=gpu:K`.
  Thread-count variables (`OMP_NUM_THREADS` and similar) are set to the job's
  core count. Jobs that don't fit wait in the queue.

A GPU, cores or memory held by a job that does not use them waste them for
everyone else. `resource-monitor` (`/opt/resource-monitor/`) finds those jobs
and tells the session that started them.

- **Start.** Each interactive shell runs `resource-monitor start`, which
  launches the daemon unless it already runs (one per pod, held by a flock on
  `/run/resource-monitor/monitor.lock`). Log: `/run/resource-monitor/monitor.log`.
  It also runs on CPU-only pods that have Slurm: with no `nvidia-smi` it
  samples no GPUs and judges cores and memory only.
- **What it checks.** Every 5 s it samples each card's utilization and maps
  each card to the Slurm job that has it allocated, and that job to its
  processes. Once a GPU has been allocated to a job for 10 minutes, it judges
  the last 10 minutes: **gpu-idle** (nothing on the card) or **gpu-underused** (mean
  utilization under 50%). It also flags a process that uses a card for 2
  minutes with no job holding it, or from another job's allocation
  (**gpu-outside-slurm**). While Slurm is unavailable (`scontrol` missing, failing
  or timing out), it raises no gpu-outside-slurm alerts and keeps the job
  allocations it already knows; `resource-monitor status` then shows "Slurm
  unavailable". The `state` column of its GPU table keeps the bare names
  (idle, underused, outside-slurm).
- **Cores and memory.** Every 5 s it sums the CPU time of each job's
  processes (cores in use); every 30 s it sums their PSS (memory in use).
  Cores are judged against what the job asked for (`-c` times tasks, not the
  whole cores Slurm allocates on SMT hosts), memory against the job's `mem=`
  reservation. After the same grace period and over the last window (judging starts once
  the samples cover half the window, with at least 3 samples):
  **cpu-idle** (mean under 0.1 cores), **cpu-underused** (asked for 2 or more
  cores, mean under 50% of them; the alert names a smaller `-c`),
  **mem-over** (above the reservation for 60 s; needs no grace; names a
  `--mem` with 20% headroom, capped at what jobs can reserve) and
  **mem-underused** (reserved more than the default share and the peak stayed
  under 50% of it; a job on the default share never gets this one). Memory
  kinds need `/run/slurm/mem-config` and are skipped for a job without `mem=`.
- **Who hears.** Claude Code jobs inherit `CLAUDE_CODE_SESSION_ID` and
  Antigravity CLI (`agy`) jobs `ANTIGRAVITY_ROOT_CONVERSATION_ID`, so the alert
  goes to the session that launched the job, even if the job was reparented
  or launched by a subagent. Each alert reaches the main agent once and
  repeats every 30 minutes while the problem lasts. Jobs started outside an
  agent are logged to `alerts/_unowned.jsonl`. The daemon merges
  `resource-monitor-hook.sh` into each agent's user config and re-merges it if the
  file is rewritten:
  - **Claude Code** (`/root/.claude/settings.json`, reloaded live): an async
    `asyncRewake` watcher wakes an idle agent, and a `PostToolUse` hook adds
    the alert to a working agent's context.
  - **agy** (`/root/.gemini/config/hooks.json`, only if `/root/.gemini/config`
    exists; agy reads it at startup): a `PreInvocation` hook injects the
    alert as a system message before the next model call. agy hooks are
    synchronous, so an idle agy agent hears when its user next writes.
- **See it.** `resource-monitor status` prints every card (utilization now
  and averaged, the job holding it, how long it has been allocated, owning
  session, command) and a table of running jobs: owner session, command, how
  long held, cores requested/used, memory reserved/now/peak in GiB, GPUs, and
  active alert kinds. `squeue` and `sinfo` show the Slurm side.
- **Tune.** Flags of `resource-monitor run` and `start` (defaults in
  brackets; see `resource-monitor run --help`): `--gpu-thresh` (50),
  `--window` (600 s), `--grace` (600 s), `--repeat` (1800 s), `--interval`
  (5 s), `--outside-grace` (120 s), plus `--dir`, `--mem-interval`,
  `--cpu-thresh`, `--mem-thresh` and `--mem-over-grace`.
