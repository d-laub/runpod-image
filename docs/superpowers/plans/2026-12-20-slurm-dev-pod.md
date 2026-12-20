# Single-node Slurm in the dev image — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development, dispatching independent tasks in parallel with superpowers:dispatching-parallel-agents. Implementers run on Sonnet (or weaker); escalate only for a second pass after a critical failure. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the flock GPU locks with a single-node Slurm inside the `generic` image, so agent jobs get dedicated GPUs and cores and unqueued work can't starve them.

**Architecture:** `slurm-boot` (run from `pre_start.sh`) generates `slurm.conf`/`gres.conf` from the container's real cpuset and GPUs and starts munge, slurmctld and slurmd. One shared bash library, `cpu-layout.sh`, defines usable cores and the shell/job core split for both `slurm-boot` and `cgroup-threads.sh`. Shells get the shell cores and no GPU; jobs get cores and GPUs from Slurm. `gpu-lock-monitor` switches its source of truth from flocks to Slurm jobs.

**Tech Stack:** bash, Slurm 23.11 (Ubuntu 24.04 `slurm-wlm`), munge, Python 3 stdlib (monitor), bats, GitHub Actions.

**Spec:** `docs/superpowers/specs/2026-12-20-slurm-dev-pod-design.md`

## Global Constraints

- Nothing in `pre_start.sh` may fail the boot (`/start.sh` runs it under `set -e`).
- Core IDs come from PID 1's `Cpus_allowed_list`, never `0..N-1`. N = CFS quota (rounded down) if set, else the list length; usable cores = first N of the list.
- Split only when N ≥ 32: first S = 8 usable cores are shell cores, the rest job cores. Below 32: no split.
- Slurm: `select/cons_tres` + `CR_Core`, `proctrack/linuxproc`, `task/affinity`, no cgroup plugins, no slurmdbd, one node, one default partition, no time limit, `SlurmUser=root`.
- `gres.conf`: explicit `File=/dev/nvidiaM` per GPU in `nvidia-smi` index order, M = that GPU's minor number; no NVML autodetect.
- Shells: `CUDA_VISIBLE_DEVICES=""` unless `SLURM_JOB_ID` is set.
- Remove `/root/.locks` and all flock instructions. No two arbitration schemes.
- Don't add new behavior-changing environment variables. Test-only path overrides (`_CPU_STATUS`, like the existing `_CGROUP_V2_CPU_MAX`) are allowed; they only locate files.
- bats tests in `generic/test/` and `coreweave/test/` gate CI; every new script gets tests there. Run all with `bats generic/test/ coreweave/test/`.

## Review Focus

1. **Small RunPod pod** (CFS quota 8, full-host cpuset 0-63): no split, shells and Slurm both use the first 8 allowed cores. → Task 1 and Task 2 tests.
2. **CPU image** (no `nvidia-smi`): `gres.conf` empty, node line has no `Gres=`, daemons still start. → Task 2 test.
3. **Slurm fails to start** (binary missing, slurmctld exits): `pre_start.sh` exits 0 and logs the failure. → Task 2 test.
4. **Shell inside a job** (`sbatch` script running `bash -l`, or `srun --pty bash`): `cgroup-threads.sh` must not re-pin to shell cores or blank `CUDA_VISIBLE_DEVICES` when `SLURM_JOB_ID` is set. → Task 1 test.
5. **Multi-GPU job** (`--gres=gpu:2`): both cards map to the same job and session in the monitor; neither is reported as "outside Slurm". → Task 3 test.

---

## Parallelism

Task 0 runs first (its result fixes the Slurm config keys Task 2 uses). Then Tasks 1–6 run in parallel, each in its own worktree under `.claude/worktrees/` (Task 6 in `~/projects/mutation-encoders/.claude/worktrees/`), merged into `slurm-dev-pod` in order 1, 2, 3, 4, 5. Task 2 depends on Task 1's interface only (fixed below), so both can be written at once. Task 7 runs last, with the user.

---

### Task 0: Spike — Slurm config on a sparse cpuset

Throwaway. Answers: does `CpuSpecList` + `SlurmdParameters=config_overrides` + `task/affinity` on Slurm 23.11 bind jobs only to job cores when the container cpuset is sparse and smaller than the hardware?

**Files:**
- Create: `docs/superpowers/plans/2026-12-20-slurm-spike-result.md` (the result; the spike code itself is not committed)

- [ ] **Step 1:** Start `docker run --rm -it --cpuset-cpus=<sparse set, e.g. 1-3,5-7 on a 8+ core host> ubuntu:24.04`, `apt-get install -y slurm-wlm munge`.
- [ ] **Step 2:** Write a minimal `slurm.conf` (Global Constraints keys; node `CPUs=6`, shell cores = first 2) and start munged, slurmctld, slurmd as root without systemd.
- [ ] **Step 3:** Verify: `srun -c 4 grep Cpus_allowed_list /proc/self/status` shows exactly the 4 job cores (machine IDs 3,5,6,7 for the example set); `srun -c 5` stays pending; `sinfo -o '%c'` shows the job-core count or total with spec cores reported by `scontrol show node`.
- [ ] **Step 4:** If `CpuSpecList` can't express it, try the fallback the spec allows (e.g. `CPUs` = job-core count with machine-ID mapping via `CpuSpecList` on abstract IDs, or `TaskProlog` re-pinning) until Step 3 passes.
- [ ] **Step 5:** Record in the result file: the working `slurm.conf` keys, how abstract Slurm CPU IDs map to machine IDs, munge vs `auth/slurm`, and the exact daemon start commands. Commit it.

**Produces:** the config template Task 2 implements.

---

### Task 1: Shared CPU layout + shell pinning

**Files:**
- Create: `generic/cpu-layout.sh` (sourced library, no shebang, `# shellcheck shell=bash`)
- Modify: `generic/cgroup-threads.sh`
- Modify: `generic/Dockerfile` (COPY `cpu-layout.sh` to `/usr/local/lib/cpu-layout.sh`)
- Test: `generic/test/cpu_layout.bats` (new), `generic/test/cgroup_threads.bats` (update)

**Interfaces (Produces):**
- `cpu_usable_cores` → prints usable core IDs, one per line, ascending. Reads `${_CPU_STATUS:-/proc/1/status}` for `Cpus_allowed_list` and the existing `_CGROUP_V2_CPU_MAX` / `_CGROUP_V1_*` overrides for the quota.
- `cpu_shell_cores` / `cpu_job_cores` → print a taskset-style list (`1-8`, `9-28,32-63,...`). With no split, both print all usable cores.
- `cpu_list_count <list>` → number of cores in a taskset-style list.
- `CPU_THREAD_VARS` → bash array of the thread-count variable names currently in `cgroup-threads.sh` (`OMP_NUM_THREADS` … `JULIA_NUM_THREADS`).
- `cpu_export_threads <n>` → exports every name in `CPU_THREAD_VARS` as `n`.
- Constants `CPU_SHELL_CORES=8`, `CPU_SPLIT_MIN=32`.

- [ ] **Step 1: Write failing tests in `cpu_layout.bats`**

```bash
@test "sparse cpuset, no quota: usable = allowed list" {
  # cpu.max "max 100000"; Cpus_allowed_list 1-28,32-63,65-92,96-127 (the dev pod)
  [ "$(count usable)" = 120 ]; [ "$(first usable)" = 1 ]; [ "$(last usable)" = 127 ]
}
@test "dev pod split: shell 1-8, job the other 112" {
  [ "$(shell)" = "1-8" ]; [ "$(job)" = "9-28,32-63,65-92,96-127" ]
}
@test "quota smaller than cpuset: first N allowed cores" {
  # cpu.max "800000 100000", allowed 0-63 -> 0-7, no split
  [ "$(shell)" = "0-7" ]; [ "$(job)" = "0-7" ]
}
@test "exactly CPU_SPLIT_MIN cores splits; one fewer does not" { ... 32 -> shell 0-7 job 8-31; 31 -> both 0-30 ... }
@test "cpu_list_count counts ranges and singletons" { [ "$(cpu_list_count 1-8,10,12-13)" = 11 ]; }
```

- [ ] **Step 2:** Run `bats generic/test/cpu_layout.bats`. Expected: FAIL (file missing).
- [ ] **Step 3:** Implement `generic/cpu-layout.sh`. Move the quota reader out of `cgroup-threads.sh` into it.
- [ ] **Step 4:** Run `bats generic/test/cpu_layout.bats`. Expected: PASS.
- [ ] **Step 5: Update `cgroup_threads.bats`** (failing first): sources `cpu-layout.sh` via a test override path; asserts on the dev-pod layout `OMP_NUM_THREADS=8`, `taskset` called with `-cp 1-8`, `CUDA_VISIBLE_DEVICES` exported and empty; with `SLURM_JOB_ID=5 CUDA_VISIBLE_DEVICES=3 OMP_NUM_THREADS=16` preset, all three are left unchanged and `taskset` is not called. Keep the existing quota tests, now asserting `OMP_NUM_THREADS` = shell-core count.
- [ ] **Step 6:** Change `cgroup-threads.sh` to: return early (after the double-source guard) if `SLURM_JOB_ID` is set; else pin to `cpu_shell_cores`, `cpu_export_threads $(cpu_list_count "$(cpu_shell_cores)")`, `export CUDA_VISIBLE_DEVICES=""`. It sources `cpu-layout.sh` from `${_CPU_LAYOUT:-/usr/local/lib/cpu-layout.sh}`.
- [ ] **Step 7:** Run `bats generic/test/`. Expected: PASS.
- [ ] **Step 8:** Commit `feat(generic): shared CPU layout; shells get shell cores and no GPU`.

---

### Task 2: slurm-boot — config generation and daemons

**Files:**
- Create: `generic/slurm-boot.sh` (installed `/usr/local/bin/slurm-boot`)
- Create: `generic/slurm-task-prolog.sh` (installed `/usr/local/lib/slurm-task-prolog.sh`)
- Modify: `generic/Dockerfile` (apt `slurm-wlm munge`; COPY both; drop `mkdir /root/.locks`)
- Modify: `generic/pre_start.sh`
- Test: `generic/test/slurm_boot.bats`

**Interfaces:**
- Consumes: Task 1 (`cpu_usable_cores`, `cpu_shell_cores`, `cpu_job_cores`, `cpu_list_count`, `cpu_export_threads`); Task 0's config template.
- Produces: `slurm-boot render <outdir>` writes `slurm.conf` and `gres.conf` to `<outdir>` without starting anything; `slurm-boot start` renders to `/etc/slurm`, starts munged, slurmctld, slurmd, waits up to 30 s for `sinfo` to report the node idle, logs to `/var/log/slurm-boot.log`, and always exits 0. NodeName = `$(hostname -s)`. GPU discovery via `${_SLURM_SMI:-nvidia-smi}` (test stub path).

- [ ] **Step 1: Failing tests** (stub `nvidia-smi`, `_CPU_STATUS`, cgroup files; call `render`):
  - dev-pod layout + 8 GPUs (minors 0-7) → node line has the job-core count per Task 0's template, `Gres=gpu:8`; `gres.conf` has 8 lines `Name=gpu File=/dev/nvidia0`…`7` in index order; `TaskProlog=/usr/local/lib/slurm-task-prolog.sh`.
  - GPUs index 0,1 with minors 5,2 → `File=/dev/nvidia5` then `File=/dev/nvidia2`.
  - no `nvidia-smi` → empty `gres.conf`, no `Gres=` on the node line, no `GresTypes=gpu`.
  - 8-core quota on 64-core host → no spec cores, `CPUs=8`.
  - `start` with `slurmctld` missing from PATH → exit 0, log line contains `slurmctld`.
  - task prolog with `SLURM_CPUS_PER_TASK=16` prints `export OMP_NUM_THREADS=16` (one line per `CPU_THREAD_VARS` entry); with it unset, uses the count of the task's own `Cpus_allowed_list`.
- [ ] **Step 2:** Run `bats generic/test/slurm_boot.bats`. Expected: FAIL.
- [ ] **Step 3:** Implement `slurm-boot.sh` and `slurm-task-prolog.sh` per Task 0's result and the Global Constraints. `start` is idempotent: it kills any running munged/slurmctld/slurmd it started before (pidfiles under `/run/slurm`) and clears `StateSaveLocation` (`/var/spool/slurm/ctld`).
- [ ] **Step 4:** In `pre_start.sh`, before anything else: `/usr/local/bin/slurm-boot start || true`, then `taskset -cp "$(cpu_shell_cores)" "$PPID" || true` so sshd/Jupyter launched by `/start.sh` start on shell cores (source `cpu-layout.sh` first).
- [ ] **Step 5:** Run `bats generic/test/`. Expected: PASS.
- [ ] **Step 6:** Local check: `docker build generic/ --build-arg BASE_IMAGE=runpod/base:1.0.3-ubuntu2404 -t slurm-test` (CPU base), run it, `bash -lc 'srun -c 2 nproc'` prints `2`, `sinfo` shows the node idle.
- [ ] **Step 7:** Commit `feat(generic): single-node Slurm started at boot`.

---

### Task 3: gpu-lock-monitor reads Slurm instead of flocks

**Files:**
- Modify: `generic/gpu-lock-monitor.py`, `generic/gpu-lock-hook.sh` (comments/messages only)
- Test: `generic/test/gpu_lock_monitor.bats`

**Interfaces:**
- Consumes: Slurm CLI only. `${_GPU_MON_SCONTROL:-scontrol}` stub hook, like `_GPU_MON_SMI`.
- Produces: unchanged CLI (`start`, `run`, `status`), alert file format, hook install. Alert kinds become `idle`, `underused`, `outside-slurm` (replaces `unlocked`).

- [ ] **Step 1: Rewrite failing tests.** Replace the flock fixtures with a fake `scontrol` that serves `show job -d` output from `$TMPD/jobs` and `listpids` from `$TMPD/pids`. Tests, keeping existing names where the meaning holds:
  - "an underused GPU job alerts the session whose job holds it" — job 7 holds `gpu:1(IDX:1)`, its pid's environ has `CLAUDE_CODE_SESSION_ID=s1`, card 1 at 10% → alert in `alerts/s1.jsonl`, kind `underused`.
  - "a multi-GPU job maps both cards to one session" — `gpu:2(IDX:2-3)`, both cards idle → two alerts for `s1`, no `outside-slurm`.
  - "a process on a card no job holds is outside Slurm" — after `GPU_MON_UNLOCKED_GRACE`.
  - "a process on another job's card is outside Slurm" — pid belongs to job 8, card belongs to job 7.
  - "no Slurm (scontrol fails) treats every card as unheld" — no crash, `status` says Slurm unavailable.
  - The hook, agy, watcher and status-table tests stay; update expected wording.
- [ ] **Step 2:** `bats generic/test/gpu_lock_monitor.bats`. Expected: FAIL.
- [ ] **Step 3:** Replace `lock_files`/`holds`/`find_holders`/`held_locks` with `slurm_gpu_jobs() -> dict[int, Job]` (gpu index → `Job(id: int, pids: frozenset[int], start: float)`), parsing `scontrol -d show job` `GRES=gpu...(IDX:...)` per job and `scontrol listpids <id>`. Rename `Lock` to `Allocation`; status columns "lock/held" → "job/allocated". Messages tell the agent to run GPU work under `srun --gres=gpu:N` / `sbatch`, never to set `CUDA_VISIBLE_DEVICES` itself. Drop `GPU_MON_LOCKS`.
- [ ] **Step 4:** `bats generic/test/`. Expected: PASS.
- [ ] **Step 5:** Commit `feat(generic): gpu-lock-monitor tracks Slurm GPU jobs`.

---

### Task 4: Agent docs, READMEs, pod-guard

**Files:**
- Modify: `generic/CLAUDE.md` ("GPUs: locks only" → "Compute: Slurm only", content per spec "Agent instructions")
- Modify: `generic/README.md` (what the image includes; monitor section), `coreweave/README.md` (daily use: `sinfo`, `squeue`; pod-guard spared list)
- Modify: `coreweave/pod-guard.sh` (`spared_comm` adds `slurmctld|slurmd|slurmstepd|munged`)
- Test: `coreweave/test/pod_guard.bats`

- [ ] **Step 1:** Failing bats test: "pod-guard spares Slurm daemons" — a process with comm `slurmd` (and each other name) is not stopped when a pause trips; a `python` child of `slurmstepd` is stopped.
- [ ] **Step 2:** `bats coreweave/test/pod_guard.bats`. Expected: FAIL.
- [ ] **Step 3:** Update `spared_comm` and its comment.
- [ ] **Step 4:** `bats coreweave/test/`. Expected: PASS.
- [ ] **Step 5:** Rewrite the docs. `rg -n '\.locks|flock' generic coreweave` returns nothing except historical specs/plans under `docs/`.
- [ ] **Step 6:** Commit `docs: Slurm replaces GPU flocks; pod-guard spares Slurm daemons`.

---

### Task 5: CI publishes branch images without touching `:gpu`/`:cpu`

**Files:**
- Modify: `.github/workflows/docker-image.yml`

- [ ] **Step 1:** Make `type=raw,value=${{ matrix.variant }}` and its `-build_id` tag `enable={{is_default_branch}}`; keep the branch tag (`<branch>-gpu`). Allow push on `workflow_dispatch` from any branch (pull_request still doesn't push). Do the same for the project-flavor stage.
- [ ] **Step 2:** Verify with `actionlint` (via `uvx`/pixi exec if not installed). Expected: no errors.
- [ ] **Step 3:** Commit `ci: branch builds push only their branch tag`.

---

### Task 6: mutation-encoders uses Slurm (separate repo)

Repo `~/projects/mutation-encoders`, branch `slurm-gpus`.

**Files:**
- Rename: `scripts/gpu_lock.sh` → `scripts/gpu_run.sh`, usage `scripts/gpu_run.sh [-c N] <command> [args...]` (default `-c 8`). With `srun` on PATH: `exec srun --gres=gpu:1 -c N "$@"`. Without: warn, then run with `CUDA_VISIBLE_DEVICES=` on CPU. Its old env knobs (`GPU_CANDIDATES`, `GPU_MAX_USED_MIB`, `GPU_LOCK_POLL`, `GPU_FALLBACK`) go away: Slurm queues instead.
- Modify: `scripts/evo2/run_full.sh`, `scripts/evo2/run_pilot.sh` (replace `CUDA_VISIBLE_DEVICES=$gpu flock ...` with `srun --gres=gpu:1 ...`), all callers listed by `rg -n 'gpu_lock|\.locks'` (ladder scripts, `run_molbench.py` docstring — drop its `taskset -c 0-15`, use `-c 16`), `README.md`, docstrings in `evaluation/device.py`, `molbench/bench.py`, `benchmark_fit_devices.py`, `run_mutation_baselines.py`.
- `device.py` logic is unchanged: Slurm sets `CUDA_VISIBLE_DEVICES`, so `gpu_assigned()` still works. Add a unit test only if a test file for `device.py` exists; otherwise none.

- [ ] **Step 1:** Make the edits. `rg -n 'gpu_lock|\.locks|flock' --glob '!docs/**'` returns nothing.
- [ ] **Step 2:** `bash -n` on every changed script; run the repo's test suite (pixi/uv per its README). Expected: PASS.
- [ ] **Step 3:** Commit `Run GPU jobs through Slurm instead of /root/.locks flocks`. Don't push until Task 7 passes.

---

### Task 7: End-to-end on the dev pod (with the user)

- [ ] **Step 1:** Push `slurm-dev-pod`; run the workflow with `gh workflow run docker-image.yml --ref slurm-dev-pod`; wait for `ghcr.io/d-laub/runpod-image:slurm-dev-pod-gpu`.
- [ ] **Step 2:** Ask the user to pick a quiet moment, then recreate `dev` with that image (`kubectl delete pod dev`, edit image tag locally without committing, `kubectl apply -k coreweave/`).
- [ ] **Step 3:** In the pod, verify. Don't use `nproc`: GNU `nproc` honors `OMP_NUM_THREADS`. Use `grep Cpus_allowed_list /proc/self/status`. Don't use `sinfo` for CPU counts: it includes the reserved cores. Use `scontrol show node | grep CPUEfctv`.
  - `sinfo -N -o '%N %G %t'` → node idle, `gpu:8`; `scontrol show node | grep CPUEfctv` → `CPUEfctv=112` (or the Task 0 equivalent).
  - Plain shell: `grep Cpus_allowed_list /proc/self/status` = `1-8`, `taskset -cp $$` = `1-8`, `python -c 'import torch;print(torch.cuda.device_count())'` = 0.
  - `srun -c 16 --gres=gpu:2 bash -c 'grep Cpus_allowed_list /proc/self/status; echo $CUDA_VISIBLE_DEVICES $OMP_NUM_THREADS'` → 16 cores, two indices, `16`.
  - 9 × `sbatch --gres=gpu:1 --wrap 'sleep 60'` → 8 running, 1 pending.
  - A `torch` loop run without `srun` but with `CUDA_VISIBLE_DEVICES=0` set by hand → `outside-slurm` alert within ~2 min in `gpu-lock-monitor status`.
  - (a) SMT map: two concurrent `srun -c 56 grep Cpus_allowed_list /proc/self/status` give disjoint subsets of `9-28,32-63,65-92,96-127`. `srun -c 112 true` runs; `srun -c 113 true` is rejected.
  - (b) CPU-only jobs see no GPU: `srun -c 4 env | grep CUDA_VISIBLE` prints an empty value, and `srun -c 4 python -c 'import torch;print(torch.cuda.device_count())'` prints 0. Check from a pinned shell and via `kubectl exec dev -- srun -c 4 ...` (a submitter that never sourced `cgroup-threads.sh`).
  - (c) `srun --pty bash`: check `Cpus_allowed_list`, `OMP_NUM_THREADS` and `CUDA_VISIBLE_DEVICES` inside it, and `grep -E 'CUDA_|_THREADS' /etc/rp_environment` (nothing from the shell split may leak in there).
  - (d) In `srun --gres=gpu:1 python -c 'import torch;print(torch.cuda.get_device_properties(0).uuid)'`, the UUID equals the `nvidia-smi --query-gpu=index,uuid --format=csv` row at the index `gpu-lock-monitor status` shows for that job.
  - (e) `taskset -cp 1` (PID 1) and the sshd process's affinity are both `1-8`.
  - (f) `kill -9` a pending `srun` and a running `srun`: afterwards `squeue` and `gpu-lock-monitor status` show no allocation still holding a GPU.
  - (g) pod-guard forced pause with a job running: `slurmctld`, `slurmd`, `slurmstepd`, `slurmscriptd` and `munged` are not in state `T`, and after the resume the node is not `DOWN` (`sinfo`).
  - (h) Boot: boot timing in `/var/log/slurm-boot.log` is acceptable, `cat /run/slurm/boot-status` is `ok`, `getent hosts $(hostname -s)` resolves, and `/var/log/slurm/slurmd.log` has no fatal cgroup errors.
  - (i) Inside a Claude Code session's Bash tool: `Cpus_allowed_list` is `1-8` and `CUDA_VISIBLE_DEVICES` is empty.
  - (j) Each boot gets a different munge key: compare `sha256sum /etc/munge/munge.key` across two boots.
  - (k) Run the CPU image and a small RunPod pod once before announcing.
  - `kubectl logs dev | grep pod-guard` shows no Slurm daemon paused during a forced pause test if one is cheap; otherwise skip (covered by (g)).
- [ ] **Step 4:** If `CpuSpecList` can't express it, try the fallback the spec allows (e.g. `CPUs` = job-core count with machine-ID mapping via `CpuSpecList` on abstract IDs, or `TaskProlog` re-pinning) until Step 3 passes.
- [ ] **Step 5:** Record in the result file: the working `slurm.conf` keys, how abstract Slurm CPU IDs map to machine IDs, munge vs `auth/slurm`, and the exact daemon start commands. Commit it.

**Produces:** the config template Task 2 implements.

---

### Task 1: Shared CPU layout + shell pinning

**Files:**
- Create: `generic/cpu-layout.sh` (sourced library, no shebang, `# shellcheck shell=bash`)
- Modify: `generic/cgroup-threads.sh`
- Modify: `generic/Dockerfile` (COPY `cpu-layout.sh` to `/usr/local/lib/cpu-layout.sh`)
- Test: `generic/test/cpu_layout.bats` (new), `generic/test/cgroup_threads.bats` (update)

**Interfaces (Produces):**
- `cpu_usable_cores` → prints usable core IDs, one per line, ascending. Reads `${_CPU_STATUS:-/proc/1/status}` for `Cpus_allowed_list` and the existing `_CGROUP_V2_CPU_MAX` / `_CGROUP_V1_*` overrides for the quota.
- `cpu_shell_cores` / `cpu_job_cores` → print a taskset-style list (`1-8`, `9-28,32-63,...`). With no split, both print all usable cores.
- `cpu_list_count <list>` → number of cores in a taskset-style list.
- `CPU_THREAD_VARS` → bash array of the thread-count variable names currently in `cgroup-threads.sh` (`OMP_NUM_THREADS` … `JULIA_NUM_THREADS`).
- `cpu_export_threads <n>` → exports every name in `CPU_THREAD_VARS` as `n`.
- Constants `CPU_SHELL_CORES=8`, `CPU_SPLIT_MIN=32`.

- [ ] **Step 1: Write failing tests in `cpu_layout.bats`**

```bash
@test "sparse cpuset, no quota: usable = allowed list" {
  # cpu.max "max 100000"; Cpus_allowed_list 1-28,32-63,65-92,96-127 (the dev pod)
  [ "$(count usable)" = 120 ]; [ "$(first usable)" = 1 ]; [ "$(last usable)" = 127 ]
}
@test "dev pod split: shell 1-8, job the other 112" {
  [ "$(shell)" = "1-8" ]; [ "$(job)" = "9-28,32-63,65-92,96-127" ]
}
@test "quota smaller than cpuset: first N allowed cores" {
  # cpu.max "800000 100000", allowed 0-63 -> 0-7, no split
  [ "$(shell)" = "0-7" ]; [ "$(job)" = "0-7" ]
}
@test "exactly CPU_SPLIT_MIN cores splits; one fewer does not" { ... 32 -> shell 0-7 job 8-31; 31 -> both 0-30 ... }
@test "cpu_list_count counts ranges and singletons" { [ "$(cpu_list_count 1-8,10,12-13)" = 11 ]; }
```

- [ ] **Step 2:** Run `bats generic/test/cpu_layout.bats`. Expected: FAIL (file missing).
- [ ] **Step 3:** Implement `generic/cpu-layout.sh`. Move the quota reader out of `cgroup-threads.sh` into it.
- [ ] **Step 4:** Run `bats generic/test/cpu_layout.bats`. Expected: PASS.
- [ ] **Step 5: Update `cgroup_threads.bats`** (failing first): sources `cpu-layout.sh` via a test override path; asserts on the dev-pod layout `OMP_NUM_THREADS=8`, `taskset` called with `-cp 1-8`, `CUDA_VISIBLE_DEVICES` exported and empty; with `SLURM_JOB_ID=5 CUDA_VISIBLE_DEVICES=3 OMP_NUM_THREADS=16` preset, all three are left unchanged and `taskset` is not called. Keep the existing quota tests, now asserting `OMP_NUM_THREADS` = shell-core count.
- [ ] **Step 6:** Change `cgroup-threads.sh` to: return early (after the double-source guard) if `SLURM_JOB_ID` is set; else pin to `cpu_shell_cores`, `cpu_export_threads $(cpu_list_count "$(cpu_shell_cores)")`, `export CUDA_VISIBLE_DEVICES=""`. It sources `cpu-layout.sh` from `${_CPU_LAYOUT:-/usr/local/lib/cpu-layout.sh}`.
- [ ] **Step 7:** Run `bats generic/test/`. Expected: PASS.
- [ ] **Step 8:** Commit `feat(generic): shared CPU layout; shells get shell cores and no GPU`.

---

### Task 2: slurm-boot — config generation and daemons

**Files:**
- Create: `generic/slurm-boot.sh` (installed `/usr/local/bin/slurm-boot`)
- Create: `generic/slurm-task-prolog.sh` (installed `/usr/local/lib/slurm-task-prolog.sh`)
- Modify: `generic/Dockerfile` (apt `slurm-wlm munge`; COPY both; drop `mkdir /root/.locks`)
- Modify: `generic/pre_start.sh`
- Test: `generic/test/slurm_boot.bats`

**Interfaces:**
- Consumes: Task 1 (`cpu_usable_cores`, `cpu_shell_cores`, `cpu_job_cores`, `cpu_list_count`, `cpu_export_threads`); Task 0's config template.
- Produces: `slurm-boot render <outdir>` writes `slurm.conf` and `gres.conf` to `<outdir>` without starting anything; `slurm-boot start` renders to `/etc/slurm`, starts munged, slurmctld, slurmd, waits up to 30 s for `sinfo` to report the node idle, logs to `/var/log/slurm-boot.log`, and always exits 0. NodeName = `$(hostname -s)`. GPU discovery via `${_SLURM_SMI:-nvidia-smi}` (test stub path).

- [ ] **Step 1: Failing tests** (stub `nvidia-smi`, `_CPU_STATUS`, cgroup files; call `render`):
  - dev-pod layout + 8 GPUs (minors 0-7) → node line has the job-core count per Task 0's template, `Gres=gpu:8`; `gres.conf` has 8 lines `Name=gpu File=/dev/nvidia0`…`7` in index order; `TaskProlog=/usr/local/lib/slurm-task-prolog.sh`.
  - GPUs index 0,1 with minors 5,2 → `File=/dev/nvidia5` then `File=/dev/nvidia2`.
  - no `nvidia-smi` → empty `gres.conf`, no `Gres=` on the node line, no `GresTypes=gpu`.
  - 8-core quota on 64-core host → no spec cores, `CPUs=8`.
  - `start` with `slurmctld` missing from PATH → exit 0, log line contains `slurmctld`.
  - task prolog with `SLURM_CPUS_PER_TASK=16` prints `export OMP_NUM_THREADS=16` (one line per `CPU_THREAD_VARS` entry); with it unset, uses the count of the task's own `Cpus_allowed_list`.
- [ ] **Step 2:** Run `bats generic/test/slurm_boot.bats`. Expected: FAIL.
- [ ] **Step 3:** Implement `slurm-boot.sh` and `slurm-task-prolog.sh` per Task 0's result and the Global Constraints. `start` is idempotent: it kills any running munged/slurmctld/slurmd it started before (pidfiles under `/run/slurm`) and clears `StateSaveLocation` (`/var/spool/slurm/ctld`).
- [ ] **Step 4:** In `pre_start.sh`, before anything else: `/usr/local/bin/slurm-boot start || true`, then `taskset -cp "$(cpu_shell_cores)" "$PPID" || true` so sshd/Jupyter launched by `/start.sh` start on shell cores (source `cpu-layout.sh` first).
- [ ] **Step 5:** Run `bats generic/test/`. Expected: PASS.
- [ ] **Step 6:** Local check: `docker build generic/ --build-arg BASE_IMAGE=runpod/base:1.0.3-ubuntu2404 -t slurm-test` (CPU base), run it, `bash -lc 'srun -c 2 nproc'` prints `2`, `sinfo` shows the node idle.
- [ ] **Step 7:** Commit `feat(generic): single-node Slurm started at boot`.

---

### Task 3: gpu-lock-monitor reads Slurm instead of flocks

**Files:**
- Modify: `generic/gpu-lock-monitor.py`, `generic/gpu-lock-hook.sh` (comments/messages only)
- Test: `generic/test/gpu_lock_monitor.bats`

**Interfaces:**
- Consumes: Slurm CLI only. `${_GPU_MON_SCONTROL:-scontrol}` stub hook, like `_GPU_MON_SMI`.
- Produces: unchanged CLI (`start`, `run`, `status`), alert file format, hook install. Alert kinds become `idle`, `underused`, `outside-slurm` (replaces `unlocked`).

- [ ] **Step 1: Rewrite failing tests.** Replace the flock fixtures with a fake `scontrol` that serves `show job -d` output from `$TMPD/jobs` and `listpids` from `$TMPD/pids`. Tests, keeping existing names where the meaning holds:
  - "an underused GPU job alerts the session whose job holds it" — job 7 holds `gpu:1(IDX:1)`, its pid's environ has `CLAUDE_CODE_SESSION_ID=s1`, card 1 at 10% → alert in `alerts/s1.jsonl`, kind `underused`.
  - "a multi-GPU job maps both cards to one session" — `gpu:2(IDX:2-3)`, both cards idle → two alerts for `s1`, no `outside-slurm`.
  - "a process on a card no job holds is outside Slurm" — after `GPU_MON_UNLOCKED_GRACE`.
  - "a process on another job's card is outside Slurm" — pid belongs to job 8, card belongs to job 7.
  - "no Slurm (scontrol fails) treats every card as unheld" — no crash, `status` says Slurm unavailable.
  - The hook, agy, watcher and status-table tests stay; update expected wording.
- [ ] **Step 2:** `bats generic/test/gpu_lock_monitor.bats`. Expected: FAIL.
- [ ] **Step 3:** Replace `lock_files`/`holds`/`find_holders`/`held_locks` with `slurm_gpu_jobs() -> dict[int, Job]` (gpu index → `Job(id: int, pids: frozenset[int], start: float)`), parsing `scontrol -d show job` `GRES=gpu...(IDX:...)` per job and `scontrol listpids <id>`. Rename `Lock` to `Allocation`; status columns "lock/held" → "job/allocated". Messages tell the agent to run GPU work under `srun --gres=gpu:N` / `sbatch`, never to set `CUDA_VISIBLE_DEVICES` itself. Drop `GPU_MON_LOCKS`.
- [ ] **Step 4:** `bats generic/test/`. Expected: PASS.
- [ ] **Step 5:** Commit `feat(generic): gpu-lock-monitor tracks Slurm GPU jobs`.

---

### Task 4: Agent docs, READMEs, pod-guard

**Files:**
- Modify: `generic/CLAUDE.md` ("GPUs: locks only" → "Compute: Slurm only", content per spec "Agent instructions")
- Modify: `generic/README.md` (what the image includes; monitor section), `coreweave/README.md` (daily use: `sinfo`, `squeue`; pod-guard spared list)
- Modify: `coreweave/pod-guard.sh` (`spared_comm` adds `slurmctld|slurmd|slurmstepd|munged`)
- Test: `coreweave/test/pod_guard.bats`

- [ ] **Step 1:** Failing bats test: "pod-guard spares Slurm daemons" — a process with comm `slurmd` (and each other name) is not stopped when a pause trips; a `python` child of `slurmstepd` is stopped.
- [ ] **Step 2:** `bats coreweave/test/pod_guard.bats`. Expected: FAIL.
- [ ] **Step 3:** Update `spared_comm` and its comment.
- [ ] **Step 4:** `bats coreweave/test/`. Expected: PASS.
- [ ] **Step 5:** Rewrite the docs. `rg -n '\.locks|flock' generic coreweave` returns nothing except historical specs/plans under `docs/`.
- [ ] **Step 6:** Commit `docs: Slurm replaces GPU flocks; pod-guard spares Slurm daemons`.

---

### Task 5: CI publishes branch images without touching `:gpu`/`:cpu`

**Files:**
- Modify: `.github/workflows/docker-image.yml`

- [ ] **Step 1:** Make `type=raw,value=${{ matrix.variant }}` and its `-build_id` tag `enable={{is_default_branch}}`; keep the branch tag (`<branch>-gpu`). Allow push on `workflow_dispatch` from any branch (pull_request still doesn't push). Do the same for the project-flavor stage.
- [ ] **Step 2:** Verify with `actionlint` (via `uvx`/pixi exec if not installed). Expected: no errors.
- [ ] **Step 3:** Commit `ci: branch builds push only their branch tag`.

---

### Task 6: mutation-encoders uses Slurm (separate repo)

Repo `~/projects/mutation-encoders`, branch `slurm-gpus`.

**Files:**
- Rename: `scripts/gpu_lock.sh` → `scripts/gpu_run.sh`, usage `scripts/gpu_run.sh [-c N] <command> [args...]` (default `-c 8`). With `srun` on PATH: `exec srun --gres=gpu:1 -c N "$@"`. Without: warn, then run with `CUDA_VISIBLE_DEVICES=` on CPU. Its old env knobs (`GPU_CANDIDATES`, `GPU_MAX_USED_MIB`, `GPU_LOCK_POLL`, `GPU_FALLBACK`) go away: Slurm queues instead.
- Modify: `scripts/evo2/run_full.sh`, `scripts/evo2/run_pilot.sh` (replace `CUDA_VISIBLE_DEVICES=$gpu flock ...` with `srun --gres=gpu:1 ...`), all callers listed by `rg -n 'gpu_lock|\.locks'` (ladder scripts, `run_molbench.py` docstring — drop its `taskset -c 0-15`, use `-c 16`), `README.md`, docstrings in `evaluation/device.py`, `molbench/bench.py`, `benchmark_fit_devices.py`, `run_mutation_baselines.py`.
- `device.py` logic is unchanged: Slurm sets `CUDA_VISIBLE_DEVICES`, so `gpu_assigned()` still works. Add a unit test only if a test file for `device.py` exists; otherwise none.

- [ ] **Step 1:** Make the edits. `rg -n 'gpu_lock|\.locks|flock' --glob '!docs/**'` returns nothing.
- [ ] **Step 2:** `bash -n` on every changed script; run the repo's test suite (pixi/uv per its README). Expected: PASS.
- [ ] **Step 3:** Commit `Run GPU jobs through Slurm instead of /root/.locks flocks`. Don't push until Task 7 passes.

---

### Task 7: End-to-end on the dev pod (with the user)

- [ ] **Step 1:** Push `slurm-dev-pod`; run the workflow with `gh workflow run docker-image.yml --ref slurm-dev-pod`; wait for `ghcr.io/d-laub/runpod-image:slurm-dev-pod-gpu`.
- [ ] **Step 2:** Ask the user to pick a quiet moment, then recreate `dev` with that image (`kubectl delete pod dev`, edit image tag locally without committing, `kubectl apply -k coreweave/`).
- [ ] **Step 3:** In the pod, verify:
  - `sinfo -N -o '%N %c %G %t'` → node idle, 112 job CPUs (or the Task 0 equivalent), `gpu:8`.
  - Plain shell: `nproc` = 8, `taskset -cp $$` = `1-8`, `python -c 'import torch;print(torch.cuda.device_count())'` = 0.
  - `srun -c 16 --gres=gpu:2 bash -c 'nproc; echo $CUDA_VISIBLE_DEVICES $OMP_NUM_THREADS'` → `16`, two indices, `16`.
  - 9 × `sbatch --gres=gpu:1 --wrap 'sleep 60'` → 8 running, 1 pending.
  - A `torch` loop run without `srun` but with `CUDA_VISIBLE_DEVICES=0` set by hand → `outside-slurm` alert within ~2 min in `gpu-lock-monitor status`.
  - `kubectl logs dev | grep pod-guard` shows no Slurm daemon paused during a forced pause test if one is cheap; otherwise skip.
- [ ] **Step 4:** Measure shell-core load during a normal swarm (spec "Sizing S"): sample `/proc/stat` per-CPU busy for cores 1-8 every second for 10 min; report the p95. If unavailable, open a GitHub issue to do it.
- [ ] **Step 5:** Open PRs for both repos (runpod-image first; mutation-encoders references it).
