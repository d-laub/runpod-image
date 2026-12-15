#!/usr/bin/env python3
"""gpu-lock-monitor: tell agents when a GPU lock they hold sits on an underused card.

GPU arbitration on the pod is the flock on /root/.locks/gpuN (see CLAUDE.md
"GPUs: locks only"). A held lock blocks every other agent from that card, so a
job holding one while its card idles (CPU-bound phases, a data loader starving
the GPU, a finished job whose wrapper still holds the lock) wastes the card for
everyone. This daemon finds those jobs and tells the agent session (Claude Code
or the Antigravity CLI, agy) that started them.

Every GPU_MON_INTERVAL seconds it samples each card's utilization and maps each
held gpuN lock to the process holding it. A Claude Code job inherits
CLAUDE_CODE_SESSION_ID and an agy job ANTIGRAVITY_ROOT_CONVERSATION_ID, so the
holder's environment names the session that owns it, even when the job was
reparented away from that session. Once a lock has
been held for GPU_MON_GRACE seconds, its mean utilization over the last
GPU_MON_WINDOW seconds is judged:

    idle       no process on the card for the whole window
    underused  mean utilization below GPU_MON_THRESH percent
    ok         otherwise

It also flags processes that use a card without holding its lock ("unlocked")
for GPU_MON_UNLOCKED_GRACE seconds.

An alert is appended, one JSON line, to $GPU_MON_DIR/alerts/<session>.jsonl and
repeated every GPU_MON_REPEAT seconds while the problem lasts. gpu-lock-hook.sh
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

$GPU_MON_DIR/status.json holds the current per-card picture;
`gpu-lock-monitor status` prints it as a table.

Usage:
    gpu-lock-monitor start    start the daemon in the background unless it runs
    gpu-lock-monitor run      run in the foreground (one instance per pod)
    gpu-lock-monitor status   print the per-card status table

Settings (environment), defaults in brackets:
    GPU_MON_LOCKS (/root/.locks)          the lock directory
    GPU_MON_DIR (/run/gpu-lock-monitor)   alerts, status, log
    GPU_MON_INTERVAL (5)                  seconds between samples
    GPU_MON_WINDOW (600)                  seconds averaged
    GPU_MON_GRACE (600)                   seconds a lock is held before judging
    GPU_MON_THRESH (50)                   percent utilization below which it alerts
    GPU_MON_REPEAT (1800)                 seconds between repeats of one alert
    GPU_MON_UNLOCKED_GRACE (120)          seconds before an unlocked use is flagged

Test hooks: _GPU_MON_SMI (nvidia-smi command), _GPU_MON_CLAUDE_SETTINGS
(settings file), _GPU_MON_AGY_HOOKS (agy hooks.json), _GPU_MON_TICKS (stop after
this many samples).
"""

import collections
import fcntl
import json
import os
import re
import shlex
import subprocess
import sys
import time

env = os.environ.get
LOCKS = env("GPU_MON_LOCKS", "/root/.locks")
DIR = env("GPU_MON_DIR", "/run/gpu-lock-monitor")
INTERVAL = float(env("GPU_MON_INTERVAL", "5"))
WINDOW = float(env("GPU_MON_WINDOW", "600"))
GRACE = float(env("GPU_MON_GRACE", "600"))
THRESH = float(env("GPU_MON_THRESH", "50"))
REPEAT = float(env("GPU_MON_REPEAT", "1800"))
UNLOCKED_GRACE = float(env("GPU_MON_UNLOCKED_GRACE", "120"))
SMI = shlex.split(env("_GPU_MON_SMI", "nvidia-smi"))
SETTINGS = env("_GPU_MON_CLAUDE_SETTINGS", os.path.expanduser("~/.claude/settings.json"))
AGY_HOOKS = env("_GPU_MON_AGY_HOOKS", os.path.expanduser("~/.gemini/config/hooks.json"))
TICKS = int(env("_GPU_MON_TICKS", "0"))
HOOK = os.path.join(os.path.dirname(os.path.realpath(__file__)), "gpu-lock-hook.sh")
SETTINGS_EVERY = 60  # seconds between checks that our hooks are still installed


def log(msg):
    print(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} gpu-lock-monitor: {msg}", flush=True)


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


# --- GPUs and locks ----------------------------------------------------------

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


def lock_files():
    """{inode: gpu index} for LOCKS/gpuN."""
    out = {}
    for name in os.listdir(LOCKS) if os.path.isdir(LOCKS) else ():
        m = re.fullmatch(r"gpu(\d+)", name)
        if m:
            try:
                out[os.stat(os.path.join(LOCKS, name)).st_ino] = int(m.group(1))
            except OSError:
                pass
    return out


def holds(pid, ino):
    """Whether pid has an fd whose open file holds a flock on inode ino."""
    try:
        fds = os.listdir(f"/proc/{pid}/fdinfo")
    except OSError:
        return False
    pat = re.compile(rf"^lock:.*FLOCK.*:{ino} ", re.M)
    return any(pat.search(read(f"/proc/{pid}/fdinfo/{fd}") or "") for fd in fds)


def find_holders(paths):
    """{inode: oldest pid holding its flock} for paths ({path: inode}), by scanning every fd."""
    best = {}
    for d in os.listdir("/proc"):
        if not d.isdigit():
            continue
        try:
            fds = os.listdir(f"/proc/{d}/fd")
        except OSError:
            continue
        for fd in fds:
            try:
                ino = paths.get(os.readlink(f"/proc/{d}/fd/{fd}"))
            except OSError:
                continue
            if ino is not None and holds(d, ino):
                st = starttime(d)
                if st is not None and (ino not in best or st < best[ino][1]):
                    best[ino] = (int(d), st)
    return {ino: pid for ino, (pid, _) in best.items()}


_holders = {}       # inode -> pid found by scanning
_scanned_at = None  # last full fd scan
SCAN_EVERY = 30     # seconds between scans when a lock looks free


def held_locks():
    """{gpu index: holder pid (or None if unknown)} for every held gpuN lock.

    /proc/locks lists locks taken in this pid namespace only (and may show a
    holder as pid 0), but jobs launched by agents in other namespaces of the
    same container lock the same files. For a lock file it doesn't name a live
    holder for, the holder is found from its fds: fdinfo shows the flock an
    open file holds whatever namespace took it. A full fd scan costs ~0.1 s, so
    a lock that looks free is rescanned at most every SCAN_EVERY seconds.
    """
    global _scanned_at
    files = lock_files()
    held = {}
    for line in (read("/proc/locks") or "").splitlines():
        f = line.split()
        if len(f) < 6 or "->" in f or f[1] != "FLOCK" or f[3] != "WRITE":
            continue
        ino = int(f[5].rsplit(":", 1)[1])
        pid = int(f[4])
        if ino in files and pid > 0 and os.path.exists(f"/proc/{pid}"):
            held[files[ino]] = pid
    unknown = {}
    for ino, gpu in files.items():
        if gpu in held:
            continue
        pid = _holders.get(ino)
        if pid is not None and holds(pid, ino):
            held[gpu] = pid
        else:
            unknown[os.path.join(LOCKS, f"gpu{gpu}")] = ino
    now = time.monotonic()
    if unknown and (_scanned_at is None or now - _scanned_at >= SCAN_EVERY
                    or any(_holders.get(ino) is not None for ino in unknown.values())):
        _scanned_at = now
        found = find_holders(unknown)
        for ino in unknown.values():
            _holders[ino] = found.get(ino)
            if ino in found:
                held[files[ino]] = found[ino]
    return held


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
    os.makedirs(f"{DIR}/alerts", exist_ok=True)
    name = re.sub(r"[^A-Za-z0-9_-]", "_", alert.get("session") or "_unowned")
    fd = os.open(f"{DIR}/alerts/{name}.jsonl", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    try:
        os.write(fd, (json.dumps(alert) + "\n").encode())  # one O_APPEND write: no torn lines
    finally:
        os.close(fd)


ADVICE = (
    "A held lock blocks every other agent from this card, so holding it while the card idles "
    "wastes it. Find out why: is the job CPU- or IO-bound (py-spy dump --pid {pid}; check data "
    "loader workers, batch size, host-side preprocessing), or holding the lock through a CPU-only "
    "phase or after its GPU work ended? Then fix it: keep CPU-only phases outside the lock, feed "
    "the GPU faster, or run on CPU if the GPU isn't needed. If the job has long left and the fix "
    "is clear, restarting it may pay off; otherwise fix the launch for next time. Don't touch "
    "other agents' jobs. Tell the user what you found. Live picture: gpu-lock-monitor status"
)


def message(kind, gpu, pid, cmd, held_for, mean, span):
    job = f"pid {pid}: {cmd}"
    if kind == "unlocked":
        return (f"gpu-lock-monitor: your process on GPU {gpu} ({job}) has used the card for "
                f"{dur(held_for)} WITHOUT holding /root/.locks/gpu{gpu}. Other agents trust the lock "
                f"alone and may start jobs on this card. Relaunch it under `flock /root/.locks/gpu{gpu} "
                f"env CUDA_VISIBLE_DEVICES={gpu} ...` and tell the user.")
    if kind == "idle":
        what = (f"your job holds /root/.locks/gpu{gpu} but nothing has run on GPU {gpu} for the last "
                f"{dur(span)} (lock held {dur(held_for)}). Lock holder: {job}.")
    else:
        what = (f"your job on GPU {gpu} (/root/.locks/gpu{gpu}) has averaged {mean:.0f}% utilization "
                f"over the last {dur(span)} (alert threshold {THRESH:.0f}%; lock held "
                f"{dur(held_for)}). Job: {job}.")
    return f"gpu-lock-monitor: {what} {ADVICE.format(pid=pid)}"


# --- agent hooks ---------------------------------------------------------------

def write_json(path, obj):
    tmp = path + ".gpu-lock-monitor.tmp"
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
    if hooks.get("gpu-lock-monitor") != ours:
        hooks["gpu-lock-monitor"] = ours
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
                if not any("gpu-lock-hook.sh" in x.get("command", "") for x in e.get("hooks", []))]
        new = kept + [entry]
        if hooks.get(event) != new:
            hooks[event], changed = new, True
    if changed:
        os.makedirs(os.path.dirname(SETTINGS) or ".", exist_ok=True)
        write_json(SETTINGS, settings)
        log(f"Claude Code hooks installed in {SETTINGS}")


# --- the loop --------------------------------------------------------------------

class Lock:
    def __init__(self, ident, now):
        self.ident, self.since = ident, now
        self.samples = collections.deque()  # (t, util, processes on the card)
        self.alerted = {}  # kind -> last alert time


def judge(gpu, g, holder, lk, now):
    """Status entry for a held lock; appends an alert when one is due."""
    lk.samples.append((now, g["util"], len(g["procs"])))
    while lk.samples and lk.samples[0][0] < now - WINDOW:
        lk.samples.popleft()
    # The job on the card is its biggest GPU process, else the lock holder.
    procs = sorted(g["procs"], key=lambda p: -p[1])
    pid = procs[0][0] if procs else holder
    session, job_dir = owner([p for p in (pid, holder) if p])
    mean = sum(s[1] for s in lk.samples) / len(lk.samples)
    held_for = now - lk.since
    state = "warming"
    if held_for >= GRACE and len(lk.samples) >= 3:
        if all(s[2] == 0 for s in lk.samples):
            state = "idle"
        elif mean < THRESH:
            state = "underused"
        else:
            state = "ok"
    cmd = cmdline(pid) if pid else "(lock holder not found)"
    if state in ("idle", "underused") and now - lk.alerted.get(state, -REPEAT) >= REPEAT:
        lk.alerted[state] = now
        span = now - lk.samples[0][0]
        append_alert({"time": time.time(), "kind": state, "gpu": gpu, "pid": pid, "holder": holder,
                      "session": session, "job_dir": job_dir, "cwd": cwd(pid) if pid else None,
                      "cmd": cmd, "mean_util": round(mean, 1), "held_s": int(held_for),
                      "message": message(state, gpu, pid, cmd, held_for, mean, span)})
        log(f"gpu{gpu} {state}: {mean:.0f}% over {dur(span)}, held {dur(held_for)}, "
            f"pid {pid}, session {session}")
    return {"lock": "held", "holder": holder, "pid": pid, "session": session, "job_dir": job_dir,
            "cmd": cmd[:120], "mean_util": round(mean, 1), "held_s": int(held_for), "state": state}


def run():
    os.makedirs(DIR, exist_ok=True)
    me = open(f"{DIR}/monitor.lock", "w")
    try:
        fcntl.flock(me, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("already running")
        return 0
    log(f"watching {LOCKS}/gpuN every {INTERVAL:g}s: alert below {THRESH:g}% mean over "
        f"{WINDOW:g}s once a lock is held {GRACE:g}s")
    locks = {}     # gpu -> Lock
    unlocked = {}  # (gpu, pid, starttime) -> [first seen, last alert]
    settings_at = None
    tick = 0
    while True:
        now = time.monotonic()
        if settings_at is None or now - settings_at >= SETTINGS_EVERY:
            install_hooks()
            settings_at = now
        try:
            gpus = sample_gpus()
        except (OSError, subprocess.SubprocessError, ValueError) as e:
            log(f"nvidia-smi failed: {e}")
            gpus = None
        if gpus is not None:
            held = held_locks()
            status = {"time": time.time(), "threshold": THRESH, "window": WINDOW, "gpus": {}}
            live = set()
            for gpu, g in sorted(gpus.items()):
                st = {"util": g["util"], "procs": [p for p, _ in g["procs"]]}
                if gpu in held:
                    holder = held[gpu]
                    ident = (holder, starttime(holder) if holder else None)
                    if gpu not in locks or locks[gpu].ident != ident:
                        locks[gpu] = Lock(ident, now)
                    st.update(judge(gpu, g, holder, locks[gpu], now))
                else:
                    locks.pop(gpu, None)
                    st.update(lock="free", state="unlocked" if g["procs"] else "free")
                    for pid, _ in g["procs"]:
                        key = (gpu, pid, starttime(pid))
                        live.add(key)
                        seen = unlocked.setdefault(key, [now, None])
                        if now - seen[0] >= UNLOCKED_GRACE and (seen[1] is None or now - seen[1] >= REPEAT):
                            seen[1] = now
                            session, job_dir = owner([pid])
                            cmd = cmdline(pid)
                            append_alert({"time": time.time(), "kind": "unlocked", "gpu": gpu, "pid": pid,
                                          "session": session, "job_dir": job_dir, "cwd": cwd(pid), "cmd": cmd,
                                          "message": message("unlocked", gpu, pid, cmd, now - seen[0], 0, 0)})
                            log(f"gpu{gpu} used without its lock by pid {pid}, session {session}")
                status["gpus"][str(gpu)] = st
            for key in set(unlocked) - live:
                del unlocked[key]
            tmp = f"{DIR}/status.json.tmp"
            with open(tmp, "w") as f:
                json.dump(status, f, indent=1)
            os.replace(tmp, f"{DIR}/status.json")
        tick += 1
        if TICKS and tick >= TICKS:
            return 0
        time.sleep(max(0.0, INTERVAL - (time.monotonic() - now)))


def status():
    raw = read(f"{DIR}/status.json")
    if raw is None:
        print(f"no {DIR}/status.json: is the monitor running? Start it: gpu-lock-monitor start")
        return 1
    s = json.loads(raw)
    print(f"gpu-lock-monitor, {time.time() - s['time']:.0f}s ago: mean over {dur(s['window'])}, "
          f"alert below {s['threshold']:.0f}%")
    print(f"{'gpu':>3} {'now':>4} {'mean':>5} {'state':<9} {'held':>6} {'session':<8} job")
    for gpu, g in sorted(s["gpus"].items(), key=lambda kv: int(kv[0])):
        mean = f"{g['mean_util']:.0f}%" if "mean_util" in g else "-"
        held = dur(g["held_s"]) if "held_s" in g else "-"
        print(f"{gpu:>3} {g['util']:>3.0f}% {mean:>5} {g['state']:<9} {held:>6} "
              f"{(g.get('session') or '-')[:8]:<8} {g.get('cmd') or ''}")
    return 0


def start():
    os.makedirs(DIR, exist_ok=True)
    with open(f"{DIR}/monitor.lock", "w") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0  # already running
        fcntl.flock(f, fcntl.LOCK_UN)
    with open(f"{DIR}/monitor.log", "a") as out:
        subprocess.Popen([sys.executable, os.path.realpath(__file__), "run"], stdin=subprocess.DEVNULL,
                         stdout=out, stderr=out, start_new_session=True)
    return 0


if __name__ == "__main__":
    cmds = {"run": run, "status": status, "start": start}
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    if cmd not in cmds:
        print(__doc__)
        sys.exit(2)
    sys.exit(cmds[cmd]())
