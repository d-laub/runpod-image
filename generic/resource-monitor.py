#!/usr/bin/env python3
"""resource-monitor: tell agents when a Slurm job sits on an underused GPU.

GPU arbitration on the pod is single-node Slurm (jobs request `--gres=gpu:N`;
see CLAUDE.md). A job holding a card while it idles (CPU-bound phases, a data
loader starving the GPU, a finished job whose wrapper keeps the allocation)
wastes the card for everyone. This daemon finds those jobs and tells the agent
session (Claude Code or the Antigravity CLI, agy) that started them.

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

An alert is appended, one JSON line, to <dir>/alerts/<session>.jsonl and
repeated every --repeat seconds while the problem lasts. resource-monitor-hook.sh
(installed next to this script) delivers it into that session. In Claude Code
it wakes an idle agent through an asyncRewake hook, or adds it to the context of
a working agent after its next tool call. agy hooks are synchronous, so there
it is injected as a system message before the agent's next model call: a
working agent hears at once, an idle one when its user next writes. The daemon
merges those hooks into the Claude Code user settings (which reload live in
running sessions) and, when agy is set up (~/.gemini/config exists), into agy's
user hooks.json (read when agy starts), and re-merges them if something
rewrites either file. Jobs without a session (started from a human's shell) go
to alerts/_unowned.jsonl.

<dir>/status.json holds the current per-card picture;
`resource-monitor status` prints it as a table.

Usage:
    resource-monitor start    start the daemon in the background unless it runs
    resource-monitor run      run in the foreground (one instance per pod)
    resource-monitor status   print the per-card status table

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

Test hooks: _RES_MON_SMI (nvidia-smi command), _RES_MON_SCONTROL (scontrol command), _RES_MON_CLAUDE_SETTINGS
(settings file), _RES_MON_AGY_HOOKS (agy hooks.json), _RES_MON_TICKS (stop after
this many samples).
"""

import argparse
import collections
import dataclasses
import fcntl
import json
import os
import re
import shlex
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
TICKS = int(env("_RES_MON_TICKS", "0"))
HOOK = os.path.join(os.path.dirname(os.path.realpath(__file__)), "resource-monitor-hook.sh")
HOOK_NAMES = ("gpu-lock-hook.sh", "resource-monitor-hook.sh")  # the old name is migrated away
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
class Job:
    id: int
    pids: frozenset[int] | None  # None: listpids failed, membership unknown
    start: float  # epoch seconds the job started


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


def slurm_gpu_jobs():
    """{gpu index: Job} for every running job's allocated GPUs, or None if Slurm is unavailable."""
    try:
        text = scontrol("-d", "show", "job")
    except (OSError, subprocess.SubprocessError):
        return None
    jobs = {}
    for block in re.split(r"(?m)^(?=JobId=)", text):
        m = re.match(r"JobId=(\d+)", block)
        if not m or "JobState=RUNNING" not in block:
            continue
        gpus = [i for g in re.findall(r"GRES=\S*?gpu[^\s(]*\(IDX:([\d,-]+)\)", block) for i in expand(g)]
        if not gpus:
            continue
        jid = int(m.group(1))
        try:
            rows = scontrol("listpids", str(jid)).splitlines()
            pids = frozenset(int(r.split()[0]) for r in rows if r.split() and r.split()[0].isdigit())
        except (OSError, subprocess.SubprocessError):
            pids = None
        st = re.search(r"StartTime=(\S+)", block)
        job = Job(jid, pids, parse_start(st.group(1), time.time()) if st else time.time())
        for gpu in gpus:
            jobs[gpu] = job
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
    if not (os.path.isfile(HOOK) and os.path.isdir(os.path.dirname(AGY_HOOKS))):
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
    if state in ("idle", "underused") and now - alloc.alerted.get(state, -CFG.repeat) >= CFG.repeat:
        alloc.alerted[state] = now
        span = now - alloc.samples[0][0]
        append_alert({"time": time.time(), "kind": f"gpu-{state}", "gpu": gpu, "job": job.id, "pid": pid,
                      "session": session, "job_dir": job_dir, "cwd": cwd(pid) if pid else None,
                      "cmd": cmd, "mean_util": round(mean, 1), "held_s": int(held_for),
                      "message": message(f"gpu-{state}", gpu, job.id, pid, cmd, held_for, mean, span)})
        log(f"gpu{gpu} {state}: {mean:.0f}% over {dur(span)}, allocated {dur(held_for)}, "
            f"job {job.id}, pid {pid}, session {session}")
    return {"job": job.id, "pid": pid, "session": session, "job_dir": job_dir,
            "cmd": cmd[:120], "mean_util": round(mean, 1), "held_s": int(held_for), "state": state}


def run():
    os.makedirs(CFG.dir, exist_ok=True)
    me = open(f"{CFG.dir}/monitor.lock", "w")
    try:
        fcntl.flock(me, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("already running")
        return 0
    log(f"watching Slurm GPU jobs every {CFG.interval:g}s: alert below {CFG.gpu_thresh:g}% mean over "
        f"{CFG.window:g}s once a card is allocated {CFG.grace:g}s")
    allocs = {}    # gpu -> Allocation
    outside = {}   # (gpu, pid, starttime) -> [first seen, last alert]
    settings_at = None
    tick = 0
    while True:
        now = time.monotonic()
        if settings_at is None or now - settings_at >= SETTINGS_EVERY:
            install_hooks()
            settings_at = now
        try:
            gpus = sample_gpus()
        except FileNotFoundError:
            gpus = {}  # no nvidia-smi: a CPU-only pod, nothing to sample
        except (OSError, subprocess.SubprocessError, ValueError) as e:
            log(f"nvidia-smi failed: {e}")
            gpus = None
        if gpus is not None:
            jobs = slurm_gpu_jobs()
            # While Slurm is unavailable nothing is judged and no timer advances:
            # allocations, sample windows and outside-Slurm grace timers wait for it.
            status = {"time": time.time(), "threshold": CFG.gpu_thresh, "window": CFG.window,
                      "slurm": jobs is not None, "gpus": {}}
            live = set()
            for gpu, g in sorted(gpus.items()):
                st = {"util": g["util"], "procs": [p for p, _ in g["procs"]]}
                status["gpus"][str(gpu)] = st
                if jobs is None:
                    st["state"] = "unknown"
                    live.update(k for k in outside if k[0] == gpu)
                    continue
                job = jobs.get(gpu)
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
            tmp = f"{CFG.dir}/status.json.tmp"
            with open(tmp, "w") as f:
                json.dump(status, f, indent=1)
            os.replace(tmp, f"{CFG.dir}/status.json")
        tick += 1
        if TICKS and tick >= TICKS:
            return 0
        time.sleep(max(0.0, CFG.interval - (time.monotonic() - now)))


def status():
    raw = read(f"{CFG.dir}/status.json")
    if raw is None:
        print(f"no {CFG.dir}/status.json: is the monitor running? Start it: resource-monitor start")
        return 1
    s = json.loads(raw)
    print(f"resource-monitor, {time.time() - s['time']:.0f}s ago: mean over {dur(s['window'])}, "
          f"alert below {s['threshold']:.0f}%")
    if not s.get("slurm", True):
        print("Slurm unavailable (scontrol missing or failing): allocations are kept and nothing is judged until Slurm is back")
    if not s["gpus"]:
        print("no GPUs")
    print(f"{'gpu':>3} {'now':>4} {'mean':>5} {'state':<13} {'alloc':>6} {'job':>6} {'session':<8} cmd")
    for gpu, g in sorted(s["gpus"].items(), key=lambda kv: int(kv[0])):
        mean = f"{g['mean_util']:.0f}%" if "mean_util" in g else "-"
        held = dur(g["held_s"]) if "held_s" in g else "-"
        print(f"{gpu:>3} {g['util']:>3.0f}% {mean:>5} {g['state']:<13} {held:>6} "
              f"{g.get('job') or '-':>6} {(g.get('session') or '-')[:8]:<8} {g.get('cmd') or ''}")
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
                      ("status", "print the per-card status table")):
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
