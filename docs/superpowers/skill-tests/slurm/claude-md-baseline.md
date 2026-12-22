# Working on this pod (RunPod or CoreWeave)

This pod runs from a prebuilt Docker image (`ghcr.io/d-laub/runpod-image`).
Understand the filesystem model before you store anything.

## Filesystem & persistence

- **`HOME` is `/root`, on the container filesystem. It is EPHEMERAL.** Everything
  under `/root` — your shell history, installed packages, `pixi`/`cargo`/`rattler`
  caches, Claude config, scratch files — is **wiped when the pod is stopped,
  restarted, or the image is redeployed.** Do not assume anything here survives.
- **There is no implicit persistence.** Earlier images made `/root` live on a
  network volume; that is gone. Nothing you create is automatically saved.
- **Persist code by committing and pushing to GitHub.** That is the only durable
  store for source. Clone fresh each session; commit early and often. If a pod is
  about to be torn down, push first or the work is lost.
- **Caches are baked into the image** under `/root` (pixi globals at
  `/root/.pixi`, rattler cache, cargo). They are rebuildable — never try to
  persist or back them up.

## Compute: Slurm only

- **Slurm (single node) arbitrates CPUs and GPUs, and nothing else does.** Run
  anything heavy through it: GPU work, builds, solves, tests over a minute, data
  processing. Use `srun -c N [--gres=gpu:K] cmd` or `sbatch`, e.g.
  `srun -c 16 --gres=gpu:1 python train.py`. Slurm starts at boot and is
  configured from the pod's real cpuset and GPUs.
- **Shells have no GPU and few cores on purpose.** On a pod with 32 or more
  usable cores, shells (and so you) are pinned to the first 8 cores and have
  `CUDA_VISIBLE_DEVICES=""`. Slurm jobs get the other cores and all the GPUs.
  Smaller pods have no split. A plain `python train.py` in your shell sees no
  GPU; put it in a job instead.
- **Job defaults.** A job gets 1 core unless you pass `-c`, so size `-c` to what
  the job really uses. It gets GPUs only with `--gres=gpu:K`. Thread-count
  variables (`OMP_NUM_THREADS` and similar) are set to the job's core count.
  A job that doesn't fit right now waits in the queue.
- **A queued `srun` blocks**, and that can outlast your tool call's timeout.
  For anything long, don't hold the tool call open. Run
  `sbatch -o <logfile> --wrap '...'` (or `sbatch script.sh`) and read the log
  file. When you need the job's exit code, run `sbatch --wait -o <logfile>
  --wrap '...'` in the background: like `srun`, it blocks until the job ends
  and returns the job's exit code.
- **There is no accounting: `sacct` doesn't work.** A finished job drops out of
  `squeue`. `scontrol show job <id>` still shows it, with `ExitCode`, for a day
  (`MinJobAge=86400`). Write output to a log file so you can tell how it ended.
- **Look and clean up** with `squeue` and `scancel`. Cancel your own jobs when
  you are done with them. For the capacity jobs can use, run
  `scontrol show node | grep CPUEfctv`: `sinfo` counts the cores reserved for
  shells too.
- **For an interactive session, use `srun --pty bash`** (add `-c N` and
  `--gres=gpu:K`). Avoid `salloc`: its shell stays on the shell cores with no
  GPU while it holds the allocation.
- **A GPU is allocated to a job as a whole card, so keep it busy while the job
  holds it.** Allocate it for the GPU work only: run CPU-only phases
  (preprocessing, writing results, waiting on other jobs) in a separate job or
  a shell, and feed the GPU fast enough (data loader workers, batch size) that
  it isn't waiting on the host. `gpu-lock-monitor` watches the GPUs that Slurm
  jobs hold. Once a job has held a GPU for 10 minutes, if the card averaged
  under 50% utilization over the last 10 (or had nothing on it), it tells the
  session that launched the job (Claude Code or agy), and wakes it if idle
  (Claude Code only; agy hears at its next model call). Its alerts are `idle`,
  `underused`, and `outside-slurm` (a process using a GPU that no job holds, or
  that belongs to another job's allocation). Treat an alert as a bug in how the
  job uses the GPU: diagnose, fix, and tell the user. While Slurm is unavailable
  the monitor raises no `outside-slurm` alerts, and `gpu-lock-monitor status`
  says "Slurm unavailable". It shows every card, the job holding it, utilization and how long it has been
  allocated.

## When Slurm is down

If `srun`, `squeue` or `sinfo` fail or hang (for example "Unable to contact
slurm controller"):

- Read `cat /run/slurm/boot-status` (`ok`, `skipped: ...` or `failed: ...`),
  `/var/log/slurm-boot.log` and `/var/log/slurm/*.log`.
- Tell the user. Do not run heavy or GPU work in the shell meanwhile, and
  **never set `CUDA_VISIBLE_DEVICES` yourself** to get a GPU: that bypasses the
  arbitration that keeps other agents' jobs safe.
- `slurm-boot start` does nothing when Slurm is healthy, but when it is only
  half up it restarts every daemon and **kills running jobs**. Run it only
  after telling the user.

## Large data (only when a volume is attached)

Some pods attach a **volume at `/workspace`** (a RunPod network volume, or a
CoreWeave PVC). It is **small relative to the node's local disk** — typically
1 TiB against the ~7 TiB on `/` — it is **shared by every session on the pod**,
and a full volume breaks all of them. The generic image uses it for one thing
only: Claude chat logs (`~/.claude/projects`, `~/.claude/history.jsonl`) are
symlinked to `/workspace/claude/` at boot so transcripts and memory survive
restarts. Otherwise don't write there unless the project image or pod spec set
it up.

**What belongs on the volume:** bytes that have no other copy and are expensive
to reproduce — checkpoints you are still writing, a dataset with no remote
mirror, a licensed download you can't re-fetch.

**What does not:**

- **A DVC cache.** The DVC remote (R2) is the durable copy, so the cache is
  reconstructible by definition. Keep it on the ephemeral local disk —
  `dvc cache dir --local /root/dvc-cache` — and re-fetch after a restart. A cache
  on the volume buys nothing and is the easiest way to fill it.
- **Project checkouts, git worktrees, or `.pixi` environments.** Code belongs on
  `/root`, from git; an env belongs wherever `pixi install` puts it. A worktree on
  the volume carries its own materialized DVC outputs *and* its own env, so the
  heavy bytes multiply per worktree. (A 1 TiB volume reached 94% full this way:
  four abandoned worktrees of one stale checkout held 394 GiB between them, all
  of it re-derivable from R2.)
- **Scratch.** The volume is not overflow space for intermediates.

When a project does use it, the pattern is: real data lives under
`/workspace/<project>/…` and is **symlinked into the working tree** (e.g.
`/root/<project>/data` → `/workspace/<project>/data`). Code stays on `/root`
(git); only the unreproducible heavy bytes live on the volume.

**Check `df -h /workspace` before writing anything big**, and leave headroom:
pod-guard SIGSTOPs every running job when the volume drops below 5% free.

## Practical rules

- Treat the pod as disposable. Reproduce state from git + the image, not from
  whatever happens to be on disk.
- Before stopping a pod: `git status` / `git push` anything you care about.
- Don't put credentials or generated config anywhere expecting it to persist —
  RunPod template secrets (or the CoreWeave `runpod-image-secrets` Secret) are
  re-injected and re-wired into `/root` on every boot.
- **Cleaning up a worktree or a data dir on the volume: remove the symlinks
  first, then the directory.** A recursive delete that follows a symlink destroys
  whatever it points at — the shared data or the shared env, not just the link.
