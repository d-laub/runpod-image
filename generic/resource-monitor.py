#!/usr/bin/env python3
"""resource-monitor: tell agents when a Slurm job sits on idle or underused GPUs, cores or memory.

GPU arbitration on the pod is single-node Slurm (jobs request `--gres=gpu:N`;
see CLAUDE.md). A job holding a card while it idles (CPU-bound phases, a data
loader starving the GPU, a finished job whose wrapper keeps the allocation)
wastes the card for everyone; so do cores and memory a job holds and does not use.
This daemon finds those jobs and tells the agent session (Claude Code or the
Antigravity CLI, agy) that started them. It also runs on CPU-only pods with
Slurm, where it judges cores and memory only.

Every --interval seconds it samples each card's utilization and maps each
card to the running Slurm job allocated it (`scontrol -d show job`, GRES index)
and that job to its processes (`scontrol listpids`). A Claude Code job inherits
CLAUDE_CODE_SESSION_ID and an agy job ANTIGRAVITY_ROOT_CONVERSATION_ID, so the
job's process environment names the session that owns it. Once a card has been
allocated for --grace seconds, its mean utilization over the last
--window seconds is judged:

    idle       no process on the card for the whole window
    underused  mean utilization below --gpu-thresh percent
    ok         otherwise

A job with `--gres=gpu:2` holds two cards; each is judged on its own but both
belong to the same job and session. It also flags processes that use a card
without belonging to the job that holds it ("outside-slurm") for
--outside-grace seconds. If scontrol is missing or fails, nothing is judged
and no timer advances until it answers again; `status` says Slurm is unavailable.

Cores and memory are judged per job, from the same `scontrol -d show job`. Cores
used = the summed CPU-time deltas of the job's processes per second (sampled
every --interval); memory used = their summed PSS (every --mem-interval). Cores
are judged against what the job asked for (CPUs/Task x NumTasks), not the whole
cores Slurm allocates on SMT hosts; memory against the job's AllocTRES mem= and, for
sizing, /run/slurm/mem-config (reserve_mib, pool_mib, def_mem_per_cpu_mib; without
it, or without mem= in the job, memory is not judged). After --grace and over
--window (judging starts once the samples cover half the window, and at least 3 samples):

    cpu-idle        mean cores used below 0.1
    cpu-underused   2+ cores requested, mean below --cpu-thresh percent of them and a
                    smaller `-c` would do (busiest minute, rounded up)
    mem-over        every sample for --mem-over-grace seconds above the reservation
                    (no grace period); suggests --mem = peak x 1.2, capped at the pool
    mem-underused   reserved above the default share (NumCPUs x def_mem_per_cpu_mib) and
                    the peak below --mem-thresh percent of the reservation

`status` also prints a table of running jobs: owner session, command, held for,
cores requested/used, memory reserved/now/peak (GiB), GPUs and active alert kinds.

An alert is appended, one JSON line, to <dir>/alerts/<session>.jsonl and
repeated every --repeat seconds while the problem lasts. resource-monitor-hook.sh
(installed next to this script) delivers it into that session. In Claude Code
it wakes an idle agent through an asyncRewake hook, or adds it to the context of
a working agent after its next tool call. agy hooks are synchronous, so there
it is injected as a system message before the agent's next model call: a
working agent hears at once, an idle one when its user next writes. The daemon
merges those hooks into the Claude Code user settings (which reload live in
running sessions) and, when agy is installed (on PATH or /root/.local/bin/agy), into agy's
user hooks.json (read when agy starts), and re-merges them if something
rewrites either file. Jobs without a session (started from a human's shell) go
to alerts/_unowned.jsonl.

<dir>/status.json holds the current per-card and per-job picture;
`resource-monitor status` prints it as tables.

Usage:
    resource-monitor start    start the daemon in the background unless it runs
    resource-monitor run      run in the foreground (one instance per pod)
    resource-monitor status   print the per-card and per-job status tables

Settings (flags of `run` and `start`; `status` takes --dir), defaults in brackets:
    --dir (/run/resource-monitor)   alerts, status, log
    --interval (5)                  seconds between samples
    --mem-interval (30)             seconds between memory samples
    --window (600)                  seconds averaged
    --grace (600)                   seconds a resource is allocated before judging
    --gpu-thresh (50)               percent GPU utilization below which it alerts
    --cpu-thresh (50)               percent of requested cores below which it alerts
    --mem-thresh (50)               percent of reserved memory below which it alerts
    --mem-over-grace (60)           seconds over the memory reservation before alerting
    --repeat (1800)                 seconds between repeats of one alert
    --outside-grace (120)           seconds before a use outside Slurm is flagged

Test hooks (locators only): _RES_MON_PROC (/proc for CPU time and PSS), _RES_MON_MEM_CONFIG
(/run/slurm/mem-config), _RES_MON_SMI (nvidia-smi command), _RES_MON_SCONTROL (scontrol command), _RES_MON_CLAUDE_SETTINGS
(settings file), _RES_MON_AGY_HOOKS (agy hooks.json), _RES_MON_AGY_BIN (agy executable), _RES_MON_TICKS (stop after
this many samples).
"""

import argparse
import collections
import dataclasses
import fcntl
import json
import math
import os
import re
import shlex
import shutil
import subprocess
import sys
import time

env = os.environ.get


@dataclasses.dataclass(frozen=True)
class Config:
    dir: str = "/run/resource-monitor"
    interval: float = 5
    mem_interval: float = 30
    window: float = 600
    grace: float = 600
    gpu_thresh: float = 50
    cpu_thresh: float = 50
    mem_thresh: float = 50
    mem_over_grace: float = 60
    repeat: float = 1800
    outside_grace: float = 120


CFG = Config()  # replaced by main() with the parsed flags
SMI = shlex.split(env("_RES_MON_SMI", "nvidia-smi"))
SCONTROL = shlex.split(env("_RES_MON_SCONTROL", "scontrol"))
SETTINGS = env("_RES_MON_CLAUDE_SETTINGS", os.path.expanduser("~/.claude/settings.json"))
AGY_HOOKS = env("_RES_MON_AGY_HOOKS", os.path.expanduser("~/.gemini/config/hooks.json"))
AGY_BIN = env("_RES_MON_AGY_BIN", shutil.which("agy") or "/root/.local/bin/agy")
TICKS = int(env("_RES_MON_TICKS", "0"))
PROC = env("_RES_MON_PROC", "/proc")  # only cpu_seconds and pss_mib read it
MEM_CONFIG = env("_RES_MON_MEM_CONFIG", "/run/slurm/mem-config")
HOOK = os.path.join(os.path.dirname(os.path.realpath(__file__)), "resource-monitor-hook.sh")
HOOK_NAMES = ("gpu-lock-hook.sh", "resource-monitor-hook.sh")  # the old name is migrated away
OWNER_RETRY = 60  # seconds between owner lookups for a job with no session yet
SETTINGS_EVERY = 60  # seconds between checks that our hooks are still installed


def log(msg):
    print(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} resource-monitor: {msg}", flush=True)


def read(path, mode="r"):
    try:
        with open(path, mode) as f:
            return f.read()
    except OSError:
        return None


def dur(seconds):
    m = int(seconds) // 60
    return f"{m // 60}h{m % 60:02d}m" if m >= 60 else f"{m}m"


# --- process facts ---------------------------------------------------------

def starttime(pid):
    stat = read(f"/proc/{pid}/stat")
    # Fields after the parenthesised comm, which may itself contain spaces.
    return int(stat.rsplit(")", 1)[1].split()[19]) if stat else None


CLK_TCK = os.sysconf("SC_CLK_TCK")


def cpu_seconds(pid):
    """utime + stime of a process in seconds, None if it is gone."""
    stat = read(f"{PROC}/{pid}/stat")
    if not stat:
        return None
    try:
        f = stat.rsplit(")", 1)[1].split()
        return (int(f[11]) + int(f[12])) / CLK_TCK
    except (IndexError, ValueError):
        return None


def pss_mib(pid):
    """Proportional set size of a process in MiB, None if it is gone or unreadable."""
    m = re.search(r"(?m)^Pss:\s+(\d+) kB", read(f"{PROC}/{pid}/smaps_rollup") or "")
    return int(m.group(1)) / 1024 if m else None


def cmdline(pid, limit=200):
    raw = read(f"/proc/{pid}/cmdline", "rb") or b""
    s = raw.replace(b"\0", b" ").decode(errors="replace").strip()
    return s if len(s) <= limit else s[: limit - 3] + "..."


def environ(pid):
    raw = read(f"/proc/{pid}/environ", "rb") or b""
    out = {}
    for item in raw.split(b"\0"):
        k, sep, v = item.partition(b"=")
        if sep and k.startswith((b"CLAUDE", b"ANTIGRAVITY")):
            out[k.decode()] = v.decode(errors="replace")
    return out


def cwd(pid):
    try:
        return os.readlink(f"/proc/{pid}/cwd")
    except OSError:
        return None


# --- GPUs and Slurm jobs ----------------------------------------------------------

def smi(*query):
    out = subprocess.run([*SMI, *query, "--format=csv,noheader,nounits"],
                         capture_output=True, text=True, timeout=30, check=True).stdout
    return [[c.strip() for c in line.split(",")] for line in out.splitlines() if line.strip()]


def number(s):
    try:
        return float(s)
    except ValueError:  # "[N/A]", "[Not Supported]"
        return 0.0


def sample_gpus():
    """{index: {"uuid", "util", "procs": [(pid, MiB)]}}"""
    gpus = {}
    for idx, uuid, util in smi("--query-gpu=index,uuid,utilization.gpu"):
        gpus[int(idx)] = {"uuid": uuid, "util": number(util), "procs": []}
    by_uuid = {g["uuid"]: g for g in gpus.values()}
    for uuid, pid, mem in smi("--query-compute-apps=gpu_uuid,pid,used_memory"):
        if uuid in by_uuid and pid.isdigit():
            by_uuid[uuid]["procs"].append((int(pid), int(number(mem))))
    return gpus


@dataclasses.dataclass(frozen=True)
class JobInfo:
    id: int
    start: float  # epoch seconds the job started
    pids: frozenset[int] | None = None  # None: listpids failed, membership unknown
    cores_req: int = 0  # CPUs/Task x NumTasks: what the job asked for (0: unknown)
    num_cpus: int = 0  # NumCPUs: what Slurm allocated (whole cores on SMT hosts)
    mem_reserved_mib: int | None = None  # None: no mem= in AllocTRES
    gpus: list[int] = dataclasses.field(default_factory=list)


def scontrol(*args):
    return subprocess.run([*SCONTROL, *args], capture_output=True, text=True,
                          timeout=30, check=True).stdout


def expand(spec):
    """'0,2-3' -> [0, 2, 3]"""
    out = []
    for part in spec.split(","):
        lo, _, hi = part.partition("-")
        out.extend(range(int(lo), int(hi or lo) + 1))
    return out


def parse_start(text, default):
    try:
        return time.mktime(time.strptime(text, "%Y-%m-%dT%H:%M:%S"))
    except ValueError:
        return default


def mem_mib(text):
    """'14810M' -> 14810, '1.50G' -> 1536 (Slurm prints K, M, G or T; bare numbers are M)."""
    m = re.fullmatch(r"([\d.]+)([KMGT]?)", text)
    if not m:
        return None
    scale = {"K": 1 / 1024, "": 1, "M": 1, "G": 1024, "T": 1024 ** 2}[m.group(2)]
    return round(float(m.group(1)) * scale)


def parse_jobs(text, now):
    """{id: JobInfo} for every RUNNING job in `scontrol -d show job` output (pids unknown)."""
    jobs = {}
    for block in re.split(r"(?m)^(?=JobId=)", text):
        m = re.match(r"JobId=(\d+)", block)
        if not m or "JobState=RUNNING" not in block:
            continue
        num = lambda key: int(g.group(1)) if (g := re.search(rf"\b{key}=(\d+)", block)) else None
        num_cpus, per_task, tasks = num("NumCPUs"), num("CPUs/Task"), num("NumTasks")
        cores_req = per_task * tasks if per_task and tasks else (num_cpus or 0)
        tres = re.search(r"(?m)(?:^|\s)AllocTRES=(\S*)", block)
        mem = re.search(r"(?:^|,)mem=([^,\s]+)", tres.group(1)) if tres else None
        gpus = [i for g in re.findall(r"GRES=\S*?gpu[^\s(]*\(IDX:([\d,-]+)\)", block) for i in expand(g)]
        st = re.search(r"StartTime=(\S+)", block)
        jid = int(m.group(1))
        jobs[jid] = JobInfo(jid, parse_start(st.group(1), now) if st else now, None, cores_req,
                            num_cpus or 0, mem_mib(mem.group(1)) if mem else None, gpus)
    return jobs


def list_jobs():
    """{id: JobInfo} for the running jobs, or None if Slurm is unavailable."""
    try:
        jobs = parse_jobs(scontrol("-d", "show", "job"), time.time())
    except (OSError, subprocess.SubprocessError):
        return None
    for jid, job in jobs.items():
        try:
            rows = scontrol("listpids", str(jid)).splitlines()
            pids = frozenset(int(r.split()[0]) for r in rows if r.split() and r.split()[0].isdigit())
        except (OSError, subprocess.SubprocessError):
            pids = None
        jobs[jid] = dataclasses.replace(job, pids=pids)
    return jobs


def owner(pids):
    """(session id, job dir) from the first pid whose environment names an agent session.

    For agy the session is the root conversation, so a subagent's job is
    reported to the main agent, as in Claude Code.
    """
    for pid in pids:
        e = environ(pid)
        if e.get("CLAUDE_CODE_SESSION_ID"):
            return e["CLAUDE_CODE_SESSION_ID"], e.get("CLAUDE_JOB_DIR")
        agy = e.get("ANTIGRAVITY_ROOT_CONVERSATION_ID") or e.get("ANTIGRAVITY_CONVERSATION_ID")
        if agy:
            return agy, None
    return None, None


# --- alerts ------------------------------------------------------------------

def append_alert(alert):
    os.makedirs(f"{CFG.dir}/alerts", exist_ok=True)
    name = re.sub(r"[^A-Za-z0-9_-]", "_", alert.get("session") or "_unowned")
    fd = os.open(f"{CFG.dir}/alerts/{name}.jsonl", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    try:
        os.write(fd, (json.dumps(alert) + "\n").encode())  # one O_APPEND write: no torn lines
    finally:
        os.close(fd)


ADVICE = (
    "A job's allocation blocks every other agent from this card, so holding it while the card "
    "idles wastes it. Find out why: is the job CPU- or IO-bound (py-spy dump --pid {pid}; check "
    "data loader workers, batch size, host-side preprocessing), or holding the allocation through "
    "a CPU-only phase or after its GPU work ended? Then fix it: keep CPU-only phases out of the "
    "GPU job, feed the GPU faster, or run on CPU if the GPU isn't needed. If the job has long "
    "left and the fix is clear, `scancel` and resubmitting may pay off; otherwise fix the launch "
    "for next time. Don't touch other agents' jobs. Tell the user what you found. Live picture: "
    "resource-monitor status"
)


def message(kind, gpu, job_id, pid, cmd, held_for, mean, span):
    proc = f"pid {pid}: {cmd}"
    if kind == "gpu-outside-slurm":
        return (f"resource-monitor: your process on GPU {gpu} ({proc}) has used the card for "
                f"{dur(held_for)} OUTSIDE Slurm: no job holds it for this process. Other agents "
                f"trust Slurm alone and may be scheduled onto this card. Relaunch it under "
                f"`srun --gres=gpu:N ...` or `sbatch --gres=gpu:N ...` (Slurm sets "
                f"CUDA_VISIBLE_DEVICES; never set it yourself) and tell the user.")
    if kind == "gpu-idle":
        what = (f"your Slurm job {job_id} holds GPU {gpu} but nothing has run on it for the last "
                f"{dur(span)} (allocated {dur(held_for)}). Job process: {proc}.")
    else:
        what = (f"your Slurm job {job_id} on GPU {gpu} has averaged {mean:.0f}% utilization "
                f"over the last {dur(span)} (alert threshold {CFG.gpu_thresh:.0f}%; allocated "
                f"{dur(held_for)}). Job process: {proc}.")
    return f"resource-monitor: {what} {ADVICE.format(pid=pid)}"


# --- CPU and memory judging (pure) ------------------------------------------

CPU_IDLE_BELOW = 0.1   # mean cores used below which a job is idle
HEADROOM = 1.2         # suggested memory = peak x this
MIN_SPAN = 0.5         # judge a window only once samples cover this share of it
MIN_SAMPLES = 3


def mem_config(path=MEM_CONFIG):
    """{reserve_mib, pool_mib, def_mem_per_cpu_mib} written by slurm-boot; empty if missing."""
    out = {}
    for line in (read(path) or "").splitlines():
        key, _, val = line.partition("=")
        if val.strip().isdigit():
            out[key.strip()] = int(val)
    return out


class Usage:
    """What one job has used recently: (t, cores) and (t, MiB) samples, trimmed to the window."""

    def __init__(self, since=0.0):
        self.since = since  # monotonic time the job started (or we first saw it, if later)
        self.cpu = collections.deque()
        self.mem = collections.deque()
        self._prev = {}  # (pid, start time) -> (t, cpu seconds) at the last sample; a reused pid starts fresh

    @staticmethod
    def _trim(samples, now, window):
        while samples and samples[0][0] < now - window:
            samples.popleft()

    def sample_cpu(self, now, cpu_by_pid, window):
        """Add cores used since the last sample; a process seen for the first time counts from the next.

        cpu_by_pid is keyed by (pid, start time) so that a recycled pid is a new process."""
        used = None
        for pid, secs in cpu_by_pid.items():
            before = self._prev.get(pid)
            if before and now > before[0]:
                used = (used or 0.0) + max(0.0, secs - before[1]) / (now - before[0])
        self._prev = {pid: (now, secs) for pid, secs in cpu_by_pid.items()}  # vanished processes drop out
        if used is not None:
            self.cpu.append((now, used))
        self._trim(self.cpu, now, window)

    def sample_mem(self, now, mib, keep):
        """Add a memory sample and drop those older than `keep` seconds."""
        self.mem.append((now, mib))
        self._trim(self.mem, now, keep)


def window_of(samples, now, cfg):
    """Values in the last window, or None until enough samples cover enough of it."""
    pts = [(t, v) for t, v in samples if t >= now - cfg.window]
    if len(pts) < MIN_SAMPLES or pts[-1][0] - pts[0][0] < MIN_SPAN * cfg.window:
        return None
    return [v for _, v in pts]


def alerts_due(alerted, active, now, repeat):
    """Kinds in `active` whose last alert is at least `repeat` s old (or none yet).

    `alerted` (kind -> last alert time) is updated: due kinds are stamped and kinds no longer
    active are forgotten, so a problem that ends and comes back alerts again at once."""
    due = [k for k in active if now - alerted.get(k, -repeat) >= repeat]
    for k in list(alerted):
        if k not in active:
            del alerted[k]
    alerted.update(dict.fromkeys(due, now))
    return due


def ceil(x):
    return math.ceil(round(x, 6))  # 60.000000000000004 is 60


def suggest_cores(usage, now, cfg):
    """ceil of the highest 1-minute mean cores used in the window, at least 1."""
    pts = [(t, v) for t, v in usage.cpu if t >= now - cfg.window]
    peak = max((sum(v for u, v in pts[: i + 1] if u > t - 60) / sum(1 for u, _ in pts[: i + 1] if u > t - 60)
                for i, (t, _) in enumerate(pts)), default=0.0)
    return max(1, ceil(peak))


def suggest_mem_gib(peak_mib, pool_mib):
    """(GiB to ask for = peak plus headroom, whether the pool capped it)."""
    gib = ceil(peak_mib * HEADROOM / 1024)
    if gib * 1024 > pool_mib:
        return pool_mib // 1024, True
    return gib, False


def judge_cpu(job, usage, now, cfg):
    """(kind, alert fields) if the job's cores are idle or underused, else None."""
    held = now - usage.since
    vals = window_of(usage.cpu, now, cfg)
    if job.cores_req < 1 or held < cfg.grace or vals is None:
        return None
    mean = sum(vals) / len(vals)
    span = now - min(t for t, _ in usage.cpu if t >= now - cfg.window)
    fields = {"cores_alloc": job.cores_req, "cores_used": round(mean, 2), "held_s": int(held)}
    head = f"resource-monitor: your Slurm job {job.id} has held {job.cores_req} cores for {dur(held)}"
    tail = " Live picture: resource-monitor status"
    if mean < CPU_IDLE_BELOW:
        return "cpu-idle", {**fields, "message": (
            f"{head} and used almost none ({mean:.2f} over the last {dur(span)}). If it is an idle "
            f"`srun --pty` shell, exit it. Otherwise find out why it computes nothing (`py-spy dump "
            f"--pid <pid>`) and relaunch with `-c N` for the cores it really uses; cores held here "
            f"are cores no other agent can have.{tail}")}
    if job.cores_req >= 2 and mean < cfg.cpu_thresh / 100 * job.cores_req:
        ask = suggest_cores(usage, now, cfg)
        if ask < job.cores_req:
            return "cpu-underused", {**fields, "message": (
                f"{head} but used {mean:.1f} of them over the last {dur(span)} (alert threshold "
                f"{cfg.cpu_thresh:.0f}%). Rerun with `-c {ask}` (its busiest minute needed {ask}); cores "
                f"held here are cores no other agent can have.{tail}")}
    return None


def judge_mem(job, usage, now, cfg, def_mem_per_cpu_mib, pool_mib):  # def_mem_per_cpu_mib: None if unknown
    """(kind, alert fields) if the job outgrew or barely uses its memory reservation, else None."""
    reserved = job.mem_reserved_mib
    if reserved is None or not usage.mem:
        return None
    held = now - usage.since
    recent = [(t, v) for t, v in usage.mem if t >= now - cfg.window]
    if not recent:
        return None
    peak, used = max(v for _, v in recent), usage.mem[-1][1]
    fields = {"mem_reserved_mib": reserved, "mem_used_mib": round(used), "mem_peak_mib": round(peak),
              "held_s": int(held)}
    tail = " Live picture: resource-monitor status"
    # Over the reservation: every sample of the last --mem-over-grace seconds, and the one
    # just before it, so that the stretch really lasted that long.
    cut = now - cfg.mem_over_grace
    stretch = [(t, v) for t, v in usage.mem if t >= cut]
    before = [(t, v) for t, v in usage.mem if t < cut]
    if before:
        stretch.insert(0, before[-1])
    if (len(stretch) >= 2 and stretch[-1][0] - stretch[0][0] >= cfg.mem_over_grace
            and all(v > reserved for _, v in stretch)):
        gib, capped = suggest_mem_gib(peak, pool_mib)
        fix = (f"It needs more memory than jobs can reserve here (the most is `--mem={gib}G`); "
               f"split the work up or shrink it." if capped else f"Rerun with `--mem={gib}G`.")
        return "mem-over", {**fields, "message": (
            f"resource-monitor: your Slurm job {job.id} uses {used / 1024:.0f} GiB but reserved "
            f"{reserved / 1024:.0f} GiB; other jobs were promised that memory. {fix}{tail}")}
    # Reserved far more than the default share and far more than it ever used.
    vals = window_of(usage.mem, now, cfg)
    if vals is None or held < cfg.grace or job.num_cpus < 1 or not def_mem_per_cpu_mib:
        return None
    if reserved > job.num_cpus * def_mem_per_cpu_mib and peak < cfg.mem_thresh / 100 * reserved:
        gib, _ = suggest_mem_gib(peak, pool_mib)
        if gib * 1024 < reserved:
            return "mem-underused", {**fields, "message": (
                f"resource-monitor: your Slurm job {job.id} reserved {reserved / 1024:.0f} GiB and peaked "
                f"at {peak / 1024:.0f} GiB over the last {dur(now - usage.mem[0][0])}. Rerun with "
                f"`--mem={gib}G`; memory held here is memory no other agent can have.{tail}")}
    return None


# --- agent hooks ---------------------------------------------------------------

def write_json(path, obj):
    tmp = path + ".resource-monitor.tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, indent=2)
    os.replace(tmp, path)


def install_hooks():
    install_claude_hooks()
    install_agy_hooks()


def install_agy_hooks():
    """Add our named hook to agy's user hooks.json, if agy is set up on this pod."""
    if not (os.path.isfile(HOOK) and os.path.exists(AGY_BIN) and os.path.isdir(os.path.dirname(AGY_HOOKS))):
        return
    try:
        with open(AGY_HOOKS) as f:
            hooks = json.load(f)
    except FileNotFoundError:
        hooks = {}
    except (OSError, ValueError):
        return  # half-written or hand-broken: don't make it worse
    # PreInvocation runs before every model call: cheap when nothing is pending.
    ours = {"PreInvocation": [{"type": "command", "command": f"bash {HOOK} agy", "timeout": 10}]}
    if "gpu-lock-monitor" in hooks or hooks.get("resource-monitor") != ours:
        hooks.pop("gpu-lock-monitor", None)  # renamed to resource-monitor
        hooks["resource-monitor"] = ours
        write_json(AGY_HOOKS, hooks)
        log(f"agy hooks installed in {AGY_HOOKS}")


def install_claude_hooks():
    """Merge our hooks into the user settings, leaving everything else alone."""
    if not os.path.isfile(HOOK):
        return
    try:
        with open(SETTINGS) as f:
            settings = json.load(f)
    except FileNotFoundError:
        settings = {}
    except (OSError, ValueError):
        return  # half-written or hand-broken: don't make it worse
    h = f"bash {HOOK}"
    # One watcher per session waits in the background and wakes the agent on an
    # alert; SessionStart arms it, each Bash call re-arms it after it fired.
    watch = {"type": "command", "command": f"{h} watch", "async": True, "asyncRewake": True,
             "timeout": 7 * 86400}
    ours = {
        "SessionStart": {"hooks": [watch]},
        "PreToolUse": {"matcher": "Bash", "hooks": [watch]},
        "PostToolUse": {"hooks": [{"type": "command", "command": f"{h} PostToolUse"}]},
    }
    hooks = settings.setdefault("hooks", {})
    changed = False
    for event, entry in ours.items():
        kept = [e for e in hooks.get(event, [])
                if not any(n in x.get("command", "") for x in e.get("hooks", []) for n in HOOK_NAMES)]
        new = kept + [entry]
        if hooks.get(event) != new:
            hooks[event], changed = new, True
    if changed:
        os.makedirs(os.path.dirname(SETTINGS) or ".", exist_ok=True)
        write_json(SETTINGS, settings)
        log(f"Claude Code hooks installed in {SETTINGS}")


# --- the loop --------------------------------------------------------------------

class Allocation:
    def __init__(self, job, now):
        self.job = job
        # Monotonic time the job got the card; a job started before we saw it counts from its start.
        self.since = now - max(0.0, time.time() - job.start)
        self.samples = collections.deque()  # (t, util, processes on the card)
        self.alerted = {}  # kind -> last alert time


def judge(gpu, g, alloc, now):
    """Status entry for an allocated card; appends an alert when one is due."""
    job = alloc.job
    alloc.samples.append((now, g["util"], len(g["procs"])))
    while alloc.samples and alloc.samples[0][0] < now - CFG.window:
        alloc.samples.popleft()
    # The job on the card is its biggest GPU process that belongs to the job, else any job process.
    jpids = job.pids or frozenset()
    procs = sorted((p for p in g["procs"] if p[0] in jpids), key=lambda p: -p[1])
    pid = procs[0][0] if procs else min(jpids, default=None)
    session, job_dir = owner([p for p in (pid, *sorted(jpids)) if p])
    mean = sum(s[1] for s in alloc.samples) / len(alloc.samples)
    held_for = now - alloc.since
    state = "warming"
    if held_for >= CFG.grace and len(alloc.samples) >= 3:
        if all(s[2] == 0 for s in alloc.samples):
            state = "idle"
        elif mean < CFG.gpu_thresh:
            state = "underused"
        else:
            state = "ok"
    cmd = cmdline(pid) if pid else "(job process not found)"
    if alerts_due(alloc.alerted, [state] if state in ("idle", "underused") else [], now, CFG.repeat):
        span = now - alloc.samples[0][0]
        append_alert({"time": time.time(), "kind": f"gpu-{state}", "gpu": gpu, "job": job.id, "pid": pid,
                      "session": session, "job_dir": job_dir, "cwd": cwd(pid) if pid else None,
                      "cmd": cmd, "mean_util": round(mean, 1), "held_s": int(held_for),
                      "message": message(f"gpu-{state}", gpu, job.id, pid, cmd, held_for, mean, span)})
        log(f"gpu{gpu} {state}: {mean:.0f}% over {dur(span)}, allocated {dur(held_for)}, "
            f"job {job.id}, pid {pid}, session {session}")
    return {"job": job.id, "pid": pid, "session": session, "job_dir": job_dir,
            "cmd": cmd[:120], "mean_util": round(mean, 1), "held_s": int(held_for), "state": state}


class JobState:
    def __init__(self, job, now):
        # Monotonic time the job started; one that began before we saw it counts from its start.
        self.usage = Usage(now - max(0.0, time.time() - job.start))
        self.alerted = {}  # kind -> last alert time
        self.session = self.job_dir = None
        self.owner_at = None  # monotonic time of the last owner() lookup


def judge_gpus(gpus, jobs, allocs, outside, status, now):
    """Fill status["gpus"], judge each allocated card and flag use outside Slurm."""
    gpu_job = None if jobs is None else {g: j for j in jobs.values() for g in j.gpus}
    live = set()
    for gpu, g in sorted(gpus.items()):
        st = {"util": g["util"], "procs": [p for p, _ in g["procs"]]}
        status["gpus"][str(gpu)] = st
        if gpu_job is None:
            st["state"] = "unknown"
            live.update(k for k in outside if k[0] == gpu)
            continue
        job = gpu_job.get(gpu)
        if job is not None:
            if gpu not in allocs or allocs[gpu].job.id != job.id:
                allocs[gpu] = Allocation(job, now)
            allocs[gpu].job = job
            st.update(judge(gpu, g, allocs[gpu], now))
        else:
            allocs.pop(gpu, None)
            st.update(state="outside-slurm" if g["procs"] else "free")
        for pid, _ in g["procs"]:
            if job is not None and (job.pids is None or pid in job.pids):
                # Unknown membership (listpids failed): don't judge this tick.
                if job.pids is None:
                    live.update(k for k in outside if k[:2] == (gpu, pid))
                continue
            key = (gpu, pid, starttime(pid))
            live.add(key)
            seen = outside.setdefault(key, [now, None])
            if now - seen[0] >= CFG.outside_grace and (seen[1] is None or now - seen[1] >= CFG.repeat):
                seen[1] = now
                session, job_dir = owner([pid])
                cmd = cmdline(pid)
                append_alert({"time": time.time(), "kind": "gpu-outside-slurm", "gpu": gpu, "pid": pid,
                              "job": job.id if job else None, "session": session,
                              "job_dir": job_dir, "cwd": cwd(pid), "cmd": cmd,
                              "message": message("gpu-outside-slurm", gpu, None, pid, cmd, now - seen[0], 0, 0)})
                log(f"gpu{gpu} used outside Slurm by pid {pid}, session {session}")
    for key in set(outside) - live:
        del outside[key]


def judge_jobs(jobs, states, status, now, mem_due, mem_cfg):
    """Sample every job's cores (and memory when due), judge them, fill status["jobs"]."""
    for jid in set(states) - set(jobs):
        del states[jid]
    for job in jobs.values():
        if job.id not in states:
            states[job.id] = JobState(job, now)
        state = states[job.id]
        usage, pids = state.usage, sorted(job.pids or ())
        if job.pids is not None:
            cpu = {(p, starttime(p)): c for p in pids if (c := cpu_seconds(p)) is not None}
            usage.sample_cpu(now, cpu, CFG.window)
            if mem_due:
                pss = [m for p in pids if (m := pss_mib(p)) is not None]
                if pss:  # nothing readable: no sample, so no memory alert
                    usage.sample_mem(now, sum(pss), max(CFG.window, CFG.mem_over_grace))
        if state.session is None and (state.owner_at is None or now - state.owner_at >= OWNER_RETRY):
            state.owner_at = now
            state.session, state.job_dir = owner(pids)
        verdicts = [judge_cpu(job, usage, now, CFG)]
        if "pool_mib" in mem_cfg:  # mem-over needs the pool; mem-underused also the default share
            verdicts.append(judge_mem(job, usage, now, CFG, mem_cfg.get("def_mem_per_cpu_mib"), mem_cfg["pool_mib"]))
        pid = pids[0] if pids else None
        cmd = cmdline(pid) if pid else "(job process not found)"
        found = dict(filter(None, verdicts))
        active = list(found)
        for kind in alerts_due(state.alerted, active, now, CFG.repeat):
            fields = found[kind]
            append_alert({"time": time.time(), "kind": kind, "job": job.id, "pid": pid,
                          "session": state.session, "job_dir": state.job_dir,
                          "cwd": cwd(pid) if pid else None, "cmd": cmd, **fields})
            log(f"job {job.id} {kind}: {fields['message'].split(': ', 1)[1][:150]} (session {state.session})")
        cores = [v for t, v in usage.cpu if t >= now - CFG.window]
        mems = [v for t, v in usage.mem if t >= now - CFG.window]
        status["jobs"][str(job.id)] = {
            "session": state.session, "cmd": cmd[:120], "held_s": int(now - usage.since),
            "cores_req": job.cores_req, "cores_used": sum(cores) / len(cores) if cores else None,
            "mem_reserved_mib": job.mem_reserved_mib, "mem_now_mib": mems[-1] if mems else None,
            "mem_peak_mib": max(mems) if mems else None, "gpus": job.gpus, "alerts": active}


def run():
    os.makedirs(CFG.dir, exist_ok=True)
    me = open(f"{CFG.dir}/monitor.lock", "w")
    try:
        fcntl.flock(me, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("already running")
        return 0
    log(f"watching Slurm jobs' GPUs, cores and memory every {CFG.interval:g}s (memory every "
        f"{CFG.mem_interval:g}s): alert below {CFG.gpu_thresh:g}% GPU, {CFG.cpu_thresh:g}% of requested "
        f"cores or {CFG.mem_thresh:g}% of reserved memory, averaged over {CFG.window:g}s once a "
        f"resource is held {CFG.grace:g}s")
    allocs = {}    # gpu -> Allocation
    outside = {}   # (gpu, pid, starttime) -> [first seen, last alert]
    states = {}    # job id -> JobState
    settings_at = mem_at = None
    tick = 0
    while True:
        now = time.monotonic()
        if settings_at is None or now - settings_at >= SETTINGS_EVERY:
            install_hooks()
            settings_at = now
        mem_due = mem_at is None or now - mem_at >= CFG.mem_interval
        if mem_due:
            mem_at = now
        try:
            gpus = sample_gpus()
        except FileNotFoundError:
            gpus = {}  # no nvidia-smi: a CPU-only pod, nothing to sample
        except (OSError, subprocess.SubprocessError, ValueError) as e:
            log(f"nvidia-smi failed: {e}")
            gpus = None
        jobs = list_jobs()
        mem_cfg = mem_config(MEM_CONFIG)
        # While Slurm is unavailable nothing is judged and no timer advances:
        # allocations, sample windows and outside-Slurm grace timers wait for it.
        status = {"time": time.time(), "threshold": CFG.gpu_thresh, "window": CFG.window,
                  "slurm": jobs is not None, "gpus": {}, "jobs": {}, "mem": mem_cfg}
        if gpus is not None:
            judge_gpus(gpus, jobs, allocs, outside, status, now)
        if jobs is not None:
            judge_jobs(jobs, states, status, now, mem_due, mem_cfg)
        tmp = f"{CFG.dir}/status.json.tmp"
        with open(tmp, "w") as f:
            json.dump(status, f, indent=1)
        os.replace(tmp, f"{CFG.dir}/status.json")
        tick += 1
        if TICKS and tick >= TICKS:
            return 0
        time.sleep(max(0.0, CFG.interval - (time.monotonic() - now)))


def gib(mib):
    return "-" if mib is None else f"{mib / 1024:.1f}"


def status():
    raw = read(f"{CFG.dir}/status.json")
    if raw is None:
        print(f"no {CFG.dir}/status.json: is the monitor running? Start it: resource-monitor start")
        return 1
    s = json.loads(raw)
    print(f"resource-monitor, {time.time() - s['time']:.0f}s ago: mean over {dur(s['window'])}, "
          f"GPU alert below {s['threshold']:.0f}%")
    if not s.get("slurm", True):
        print("Slurm unavailable (scontrol missing or failing): allocations are kept and nothing is judged until Slurm is back")
    if not s["gpus"]:
        print("no GPUs")
    else:
        print(f"{'gpu':>3} {'now':>4} {'mean':>5} {'state':<13} {'alloc':>6} {'job':>6} {'session':<8} cmd")
    for gpu, g in sorted(s["gpus"].items(), key=lambda kv: int(kv[0])):
        mean = f"{g['mean_util']:.0f}%" if "mean_util" in g else "-"
        held = dur(g["held_s"]) if "held_s" in g else "-"
        print(f"{gpu:>3} {g['util']:>3.0f}% {mean:>5} {g['state']:<13} {held:>6} "
              f"{g.get('job') or '-':>6} {(g.get('session') or '-')[:8]:<8} {g.get('cmd') or ''}")
    mc = s.get("mem") or {}
    if mc:
        print(f"\nmemory: shell reserve {gib(mc.get('reserve_mib'))} GiB, jobs get "
              f"{gib(mc.get('def_mem_per_cpu_mib'))} GiB per CPU unless they ask for more (--mem)")
    if not s.get("jobs"):
        print("no running jobs")
        return 0
    print(f"{'job':>6} {'session':<8} {'cmd':<40} {'held':>6} {'cores req/used':>14} "
          f"{'mem GiB res/now/peak':>22} {'gpus':<5} alerts")
    for jid, j in sorted(s["jobs"].items(), key=lambda kv: int(kv[0])):
        cores = f"{j['cores_req']}/{j['cores_used']:.1f}" if j["cores_used"] is not None else f"{j['cores_req']}/-"
        mem = "/".join(gib(j[k]) for k in ("mem_reserved_mib", "mem_now_mib", "mem_peak_mib"))
        print(f"{jid:>6} {(j['session'] or '-')[:8]:<8} {j['cmd'][:40]:<40} {dur(j['held_s']):>6} "
              f"{cores:>14} {mem:>22} {','.join(map(str, j['gpus'])) or '-':<5} {','.join(j['alerts']) or '-'}")
    return 0


def start(argv):
    os.makedirs(CFG.dir, exist_ok=True)
    with open(f"{CFG.dir}/monitor.lock", "w") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0  # already running
        fcntl.flock(f, fcntl.LOCK_UN)
    with open(f"{CFG.dir}/monitor.log", "a") as out:
        subprocess.Popen([sys.executable, os.path.realpath(__file__), "run", *argv], stdin=subprocess.DEVNULL,
                         stdout=out, stderr=out, start_new_session=True)
    return 0


def parse_args(argv):
    """(command, Config) from the command line; the flags are shared by every command."""
    flags = argparse.ArgumentParser(add_help=False)
    for f in dataclasses.fields(Config):
        flags.add_argument(f"--{f.name.replace('_', '-')}", dest=f.name, type=f.type if f.type is str else float,
                           default=f.default, help=f"(default {f.default})")
    ap = argparse.ArgumentParser(prog="resource-monitor", description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="command", required=True)
    for name, doc in (("run", "run in the foreground (one instance per pod)"),
                      ("start", "start the daemon in the background unless it runs"),
                      ("status", "print the per-card and per-job status tables")):
        sub.add_parser(name, parents=[flags], help=doc, description=doc)
    ns = vars(ap.parse_args(argv))
    return ns.pop("command"), Config(**ns)


def main(argv):
    global CFG
    command, CFG = parse_args(argv or ["status"])
    if command == "start":
        return start(argv[1:])
    return {"run": run, "status": status}[command]()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
