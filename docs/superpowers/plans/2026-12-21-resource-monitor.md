# Resource monitor Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Slurm reserves memory as well as cores and GPUs, and one renamed daemon, `resource-monitor`, alerts the owning agent when a job's GPUs, cores or memory are used inefficiently; the tested Slurm skill ships in the image.

**Architecture:** `slurm-boot` switches to `CR_Core_Memory` with a shell memory reserve and a proportional default share, and writes `/run/slurm/mem-config`. `gpu-lock-monitor.py` becomes `resource-monitor.py` (same single-file daemon, same alert delivery), takes command-line flags instead of `GPU_MON_*` variables, and adds per-job CPU (utime+stime deltas) and memory (PSS) judging next to the GPU judging. The skill at `generic/skills/slurm/SKILL.md` is copied into the Claude Code, agy and opencode skill directories at build time.

**Tech Stack:** bash, Python 3 stdlib (no new deps), Slurm 23.11 (`slurm-wlm`), bats.

**Spec:** `docs/superpowers/specs/2026-12-21-resource-monitor-design.md` (approved 2026-12-22). Read it; this plan only adds the decisions below.

## Global Constraints

- Branch `resource-monitor`, worktree `.claude/worktrees/resource-monitor`. Task 0 rebases it onto main after PR #27 merges; every later task starts from that.
- Test command (all tasks): `docker run --rm -v "$PWD":/w -w /w ubuntu:24.04 bash -c 'apt-get update -qq && apt-get install -y -qq bats python3 util-linux procps rsync gawk psmisc >/dev/null 2>&1 && bats generic/test/ coreweave/test/'`. All tests pass at the end of every task.
- No behavior-changing environment variables. Settings are flags. Locator/test overrides only, named `_RES_MON_*` (monitor) or the existing `_SLURM_*`/`_CPU_*`/`_MEM_*` (boot).
- Names: command `resource-monitor`, hook `resource-monitor-hook.sh`, state dir `/run/resource-monitor`, install dir `/opt/resource-monitor/`, symlink `/usr/local/bin/resource-monitor`. No alias for the old name.
- Alert kinds (JSON `kind`): `gpu-idle`, `gpu-underused`, `gpu-outside-slurm`, `cpu-idle`, `cpu-underused`, `mem-over`, `mem-underused`.
- Flag defaults: `--dir /run/resource-monitor`, `--interval 5`, `--mem-interval 30`, `--window 600`, `--grace 600`, `--gpu-thresh 50`, `--cpu-thresh 50`, `--mem-thresh 50`, `--mem-over-grace 60`, `--repeat 1800`, `--outside-grace 120`.
- Memory: reserve = max(4096 MiB, 10% of node MiB); `RealMemory` = node − reserve; `DefMemPerCPU` = floor(pool / job CPU count), minimum 1; `/run/slurm/mem-config` lines `reserve_mib=`, `pool_mib=`, `def_mem_per_cpu_mib=`.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Decisions added since the spec (SMT, PR #27)

- **Cores are judged against what the job asked for, not what it was allocated.** On SMT hosts Slurm allocates whole cores, so `-c 1` gets `NumCPUs=2`. "Cores requested" = `CPUs/Task` × `NumTasks` from `scontrol show job` (fall back to `NumCPUs` if either is missing). `cpu-underused` needs requested ≥ 2, and fires only if the suggested `-c` is below the requested count. `cpu-idle` uses the same requested count in its message.
- **Memory default share** = `NumCPUs` × `def_mem_per_cpu_mib`, because Slurm applies `DefMemPerCPU` per allocated CPU.
- **Job CPU count for `DefMemPerCPU`** = number of CPUs in `cpu_job_cores` (112 on the dev pod).

## Review Focus

1. A job process exits between two samples → its pid is dropped, no exception, other pids still counted. (Task 2 test `cpu: vanished pid`.)
2. `/proc/<pid>/smaps_rollup` unreadable (another user, old kernel) → that pid contributes 0 and memory alerts for the job are skipped when no pid was readable; the daemon keeps running. (Task 2 test `mem: unreadable smaps`.)
3. A job whose `scontrol show job` has no `mem=` in `TRES` (Slurm restarted with an old config) → memory kinds skipped for it, CPU/GPU still judged. (Task 2 test `mem: no reservation`.)
4. `-c 1` single-threaded job on an SMT host (`NumCPUs=2`, `CPUs/Task=1`) using 0.9 cores → no `cpu-underused`. (Task 2 test.)
5. Claude `settings.json` that is half-written / invalid JSON → left untouched, no migration attempted (existing behavior, keep a test). (Task 1 test.)

---

### Task 0: Rebase onto main (controller)

- [ ] Wait for PR #27 to merge. `git fetch && git rebase origin/main` in the worktree. Resolve `generic/cpu-layout.sh` / `generic/test/*.bats` conflicts in favor of main plus this branch's `PYTEST_XDIST_AUTO_NUM_WORKERS` addition (13 thread vars; the prolog test expects 15 lines).
- [ ] Run the test command. Expected: all pass.
- [ ] Add one line to `generic/skills/slurm/SKILL.md` under "Size every job", cores bullet: "Slurm hands out whole physical cores: an odd `-c` is rounded up (on a 2-thread-per-core pod `-c 1` holds 2 CPUs). Thread variables still equal your `-c`." Commit.

Tasks 1, 3 and 4 then run in parallel worktrees branched from the rebased head. Task 2 starts after Task 1 merges back.

### Task 1: Rename to resource-monitor, flags, hook migration, CPU-only start

**Files:**
- Rename: `generic/gpu-lock-monitor.py` → `generic/resource-monitor.py`; `generic/gpu-lock-hook.sh` → `generic/resource-monitor-hook.sh`; `generic/test/gpu_lock_monitor.bats` → `generic/test/resource_monitor.bats`
- Modify: `generic/Dockerfile` (install lines for the monitor), `generic/extend-bashrc.sh:~259-263`, `generic/README.md`, `coreweave/README.md`, `generic/skills/slurm/SKILL.md` (only if it names old paths)

**Interfaces (Produces, for Task 2):**
- `Config` frozen dataclass with fields `dir, interval, mem_interval, window, grace, gpu_thresh, cpu_thresh, mem_thresh, mem_over_grace, repeat, outside_grace` (floats except `dir: str`), built by `parse_args(argv) -> tuple[str, Config]` (command, config) with argparse subcommands `run`, `start`, `status`; `start` re-executes `run` with the same flags.
- Module-level `CFG: Config` set in `main()`; every former `DIR`/`INTERVAL`/... use reads `CFG.*`.
- Kind strings already renamed: `gpu-idle`, `gpu-underused`, `gpu-outside-slurm`.
- Locator overrides renamed `_RES_MON_SMI`, `_RES_MON_SCONTROL`, `_RES_MON_CLAUDE_SETTINGS`, `_RES_MON_AGY_HOOKS`, `_RES_MON_TICKS`; hook script reads `_RES_MON_DIR`, `_RES_MON_WATCH_POLL`.
- agy hooks.json key: `resource-monitor` (remove key `gpu-lock-monitor`).

- [ ] **Step 1: Rename files with `git mv`, update the test file's paths and env names, run tests.** Expected: FAIL (code still reads old names).
- [ ] **Step 2: Write failing tests** in `resource_monitor.bats`:
  - `flags override defaults`: `resource-monitor.py run --dir $TMPD/m --interval 0.1 --grace 0 --window 0.3 --gpu-thresh 50` with `_RES_MON_TICKS=5` produces `$TMPD/m/status.json`; `--help` lists all 11 flags.
  - `GPU_MON_* environment is ignored`: `GPU_MON_DIR=$TMPD/x` with `--dir $TMPD/m` → nothing written under `$TMPD/x`.
  - `kind names are prefixed`: the existing idle/underused/outside tests assert `"kind": "gpu-idle"` / `"gpu-underused"` / `"gpu-outside-slurm"`.
  - `migration: claude`: settings.json pre-seeded with a SessionStart, PreToolUse and PostToolUse entry whose command is `bash /opt/gpu-lock-monitor/gpu-lock-hook.sh watch` plus an unrelated user hook → after one run: no command contains `gpu-lock-hook.sh`, each event has exactly one `resource-monitor-hook.sh` entry, the unrelated hook is kept. Second run → file byte-identical.
  - `migration: agy`: hooks.json with key `gpu-lock-monitor` and an unrelated key → key removed, `resource-monitor` key added, unrelated kept.
  - `invalid settings.json untouched` (Review Focus 5): `{"hooks": ` → file unchanged after a run.
- [ ] **Step 3: Implement.** argparse flags as in Global Constraints; migration = existing filter generalized to drop entries containing `gpu-lock-hook.sh` **or** `resource-monitor-hook.sh` before appending ours (so the merge stays idempotent); agy: `hooks.pop("gpu-lock-monitor", None)`. Update the module docstring (settings section becomes the flag list). Hook script: rename vars, default dir `/run/resource-monitor`.
- [ ] **Step 4: CPU-only start.** `extend-bashrc.sh` starts the monitor when `[[ -x /usr/local/bin/resource-monitor ]] && command -v scontrol`, not on `nvidia-smi`. In the daemon, a missing `nvidia-smi` means no GPU sampling (status shows "no GPUs"); test `no nvidia-smi: runs, status says no GPUs` with `_RES_MON_SMI=/nonexistent`.
- [ ] **Step 5: Rename every remaining reference** outside `docs/`: `rg -n "gpu-lock|GPU_MON" --glob '!docs/**' .` must print nothing. Dockerfile installs `/opt/resource-monitor/{resource-monitor.py,resource-monitor-hook.sh}` and symlinks `/usr/local/bin/resource-monitor`.
- [ ] **Step 6: Run the test command.** Expected: all pass. Commit `Rename gpu-lock-monitor to resource-monitor; flags instead of env; migrate hooks`.

### Task 2: CPU and memory judging, job table (after Task 1)

**Files:**
- Modify: `generic/resource-monitor.py`, `generic/test/resource_monitor.bats`
- Create: `generic/test/resource_monitor_unit.py` (stdlib `unittest`, loads the monitor with `importlib.util.spec_from_file_location`; run from bats as `python3 -m unittest` in one `@test`)

**Interfaces:**
- Consumes: `Config`, `CFG`, `append_alert`, `owner`, alert dict shape from Task 1.
- Produces (pure, unit-tested):
  - `parse_jobs(text: str, now: float) -> dict[int, JobInfo]` for every RUNNING job, `JobInfo` dataclass: `id, start, pids, cores_req: int, num_cpus: int, mem_reserved_mib: int | None, gpus: list[int]`. Replaces `slurm_gpu_jobs` (GPU code uses `gpus`).
  - `cpu_seconds(pid) -> float | None` (utime+stime / `SC_CLK_TCK` from `/proc/<pid>/stat`, `None` if gone); `pss_mib(pid) -> float | None` (`Pss:` kB from `/proc/<pid>/smaps_rollup`).
  - `class Usage`: per job, keeps `(t, cores_used)` samples (from summed per-pid CPU-time deltas; a pid first seen contributes from its next sample) and `(t, mem_mib)` samples, trimmed to the window.
  - `judge_cpu(job: JobInfo, usage: Usage, now: float, cfg: Config) -> tuple[str, dict] | None` and `judge_mem(job, usage, now, cfg, def_mem_per_cpu_mib: int, pool_mib: int) -> tuple[str, dict] | None`, returning `(kind, fields)` with the spec's alert fields (`cores_alloc` = requested, `cores_used`; `mem_reserved_mib`, `mem_used_mib`, `mem_peak_mib`).
  - `suggest_cores(usage, now, cfg) -> int` = max(1, ceil(max of 1-minute means in the window)); `suggest_mem_gib(peak_mib, pool_mib) -> tuple[int, bool]` = (ceil(peak × 1.2 / 1024), capped) capped at pool.
  - `mem_config(path="/run/slurm/mem-config") -> dict[str, int]` (empty if missing → memory kinds skipped).

- [ ] **Step 1: Write failing unit tests** (`resource_monitor_unit.py`), using hand-built `JobInfo`/`Usage`:
  - `parse_jobs`: a dev-pod `scontrol -d show job` block with `NumCPUs=2 ... CPUs/Task=1 ... NumTasks=1 ... TRES=cpu=2,mem=14810M,node=1,billing=2` → `cores_req=1, num_cpus=2, mem_reserved_mib=14810`; a block with `mem=1.50G` → 1536; a block without `mem=` → `None` (Review Focus 3).
  - `cpu-idle`: requested 16, mean 0.05 over a full window after grace → `cpu-idle`; mean 0.1 → not idle.
  - `cpu-underused`: requested 32, mean 3.1, 1-minute peak 3.4 → `("cpu-underused", …)`, suggestion `-c 4`; mean 16.1 of 32 → None (just over 50%).
  - SMT `-c 1` (Review Focus 4): `cores_req=1, num_cpus=2`, mean 0.9 → None.
  - suggestion never below requested-trigger: requested 4, peak 3.6 → suggestion 4 = requested → None.
  - `mem-over`: reserved 29 GiB, samples at 61 GiB spanning ≥ 60 s with ≥ 2 samples → `mem-over`, suggestion `--mem=74G` (61 × 1.2 = 73.2 → 74); one sample only → None; one sample below in the span → None.
  - `mem-over` cap: peak 900 GiB, pool 810 GiB → suggestion 810 and the message says the job needs more than jobs can reserve.
  - `mem-underused`: reserved 400 GiB, default share 58 GiB, peak 40 GiB → `mem-underused`, `--mem=48G`; same but reserved == default share → None (spec anti-noise rule); peak 210 GiB (52.5%) → None.
  - no judging before grace; `mem-over` ignores grace (fires during grace).
- [ ] **Step 2: Run** `python3 -m unittest generic/test/resource_monitor_unit.py`. Expected: FAIL (missing names).
- [ ] **Step 3: Implement the pure functions** and wire them into `run()`: one `scontrol -d show job` per tick feeds both GPU and CPU/mem judging; CPU sampled every `--interval`, memory every `--mem-interval`. Alerts go through the existing `append_alert` + repeat rule, keyed by `(job, kind)`. Message wording follows the spec's gists and carries the fix (`-c N` / `--mem=NG`).
- [ ] **Step 4: Integration tests** in `resource_monitor.bats` (real processes, fake scontrol):
  - `cpu-idle end to end`: a job of 2 sleeping processes, `CPUs/Task=4`, `--grace 0 --window 0.5 --interval 0.1`, ticks 10 → `alerts/<session>.jsonl` has `"kind": "cpu-idle"` and `cores_alloc` 4.
  - `mem-over end to end`: a job whose process is `python3 -c 'b=bytearray(64<<20); import time; time.sleep(60)'`, `TRES=...mem=1M`, `--mem-interval 0.1 --mem-over-grace 0.3` → `mem-over` alert.
  - `cpu: vanished pid` (Review Focus 1): kill one of the job's pids mid-run → daemon still writes status.json after it, no traceback in its log.
  - `mem: unreadable smaps` (Review Focus 2): `_RES_MON_PROC=$TMPD/proc` pointing at a dir without the pid → no memory alert, no traceback. (`_RES_MON_PROC` is a locator override used only by `cpu_seconds`/`pss_mib`.)
- [ ] **Step 5: `status` job table**: rows of job id, owner session (first 8 chars), command (first 40 chars), held for, cores requested/used (mean), memory reserved/now/peak (GiB, one decimal), GPUs, active alert kinds; header line with reserve and default share from `mem-config`. Test `status shows the job table` asserts one row with the job id and `4/0.0` cores.
- [ ] **Step 6: Run the test command.** Expected: all pass. Commit `resource-monitor: judge CPU and memory per job`.

### Task 3: Slurm memory reservation (parallel with Task 1)

**Files:**
- Modify: `generic/slurm-boot.sh` (`render`, `start`), `generic/test/slurm_boot.bats`

**Interfaces (Produces):** `/run/slurm/mem-config` (path `$RUN/mem-config`, test override `_SLURM_RUN`) with exactly three lines `reserve_mib=<n>`, `pool_mib=<n>`, `def_mem_per_cpu_mib=<n>`; Task 2's `mem_config()` reads it.

- [ ] **Step 1: Failing tests** in `slurm_boot.bats` (existing `_MEMINFO` / `_MEM_CGROUP_*` overrides):
  - `memory: dev pod`: memory limit 900 GiB (921600 MiB), 112 job CPUs → slurm.conf has `SelectTypeParameters=CR_Core_Memory`, NodeName `RealMemory=829440`, `DefMemPerCPU=7405`; `mem-config` = `reserve_mib=92160`, `pool_mib=829440`, `def_mem_per_cpu_mib=7405`.
  - `memory: small pod floor`: 16 GiB node (16384 MiB), 4 job CPUs → reserve 4096, pool 12288, default 3072.
  - `memory: tiny pod`: 4 GiB node (4096 MiB), 4 job CPUs → the 4 GiB floor would leave nothing, so reserve = node / 2: reserve 2048, pool 2048, default 512; `boot-status` still `ok`; the boot log has a warning line containing `small memory`.
- [ ] **Step 2: Run, expect FAIL. Step 3: Implement** in `render` (`_mem_mib` stays the node figure). **Step 4: Run, expect PASS.**
- [ ] **Step 5: Real-Slurm check** in a local container built from `generic/Dockerfile`'s apt line (or `ubuntu:24.04` + `slurm-wlm munge liblua5.1-0`), run `slurm-boot start` with `_MEMINFO` faked to 16 GiB, then:
  - `srun --mem=20G true` → rejected ("Requested node configuration is not available" or memory spec error);
  - `sbatch -c 2 --wrap 'sleep 30'`, then `scontrol show job` → `mem=` equals `NumCPUs × DefMemPerCPU`;
  - two `sbatch --mem=8G --wrap 'sleep 30'` → one RUNNING, one PENDING (Resources).
  Record the commands and outputs in the task report. No new test file; this is a manual gate.
- [ ] **Step 6: Run the test command; commit** `slurm-boot: reserve memory through Slurm`.

### Task 4: Ship the Slurm skill (parallel with Tasks 1 and 3)

**Files:**
- Modify: `generic/Dockerfile`, `generic/README.md` (one line under what the image ships)
- Test: `generic/test/skill_install.bats` (new)

- [ ] **Step 1: Failing test** `skill_install.bats`: parse `generic/Dockerfile` and assert it copies `generic/skills/slurm` (as `skills/slurm` in the build context) to each of `/root/.claude/skills/slurm/`, `/root/.gemini/config/skills/slurm/`, `/root/.config/opencode/skills/slurm/`; and that `generic/skills/slurm/SKILL.md` frontmatter has `name: slurm` and a `description:` starting `Use when`.
- [ ] **Step 2: Implement**: one `COPY skills/slurm /opt/skills/slurm` and a `RUN` that copies it into the three directories after `setup_bash.sh` runs (so dlaub-togo's setup can't remove it). Check the build context path the workflow uses for `generic/` and match it.
- [ ] **Step 3: Run the test command; commit** `Ship the Slurm skill for Claude Code, agy and opencode`.

### Task 5: Pod check (controller, with the user)

- [ ] Merge Tasks 1-4 into `resource-monitor`, open the PR, and after the user approves the merge, let main build `:gpu`, recreate `dev` (already authorized pattern: ask first), then:
  - `cat /run/slurm/mem-config`; `scontrol show node | grep -E 'RealMemory|CfgTRES'`.
  - In a Claude Code session on the pod: `ls ~/.claude/skills/slurm`; settings.json has only `resource-monitor-hook.sh` entries.
  - Run `sbatch -c 8 --wrap 'sleep 900'` from a session → `cpu-idle` alert arrives in that session after the 10-minute grace.
  - Measure shell + agent memory during a real swarm (`ps -eo rss,args` summed outside Slurm jobs) and resize the 10% reserve if needed.
