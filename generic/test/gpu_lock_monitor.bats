#!/usr/bin/env bats

# gpu-lock-monitor maps each GPU allocated to a Slurm job to the Claude Code
# session whose job holds it and alerts that session when the card sits idle or
# underused; gpu-lock-hook.sh delivers the alert. scontrol is a fake that serves
# `show job -d` from $TMPD/jobs and `listpids` from $TMPD/pids; job processes
# are sleeping processes. nvidia-smi is a fake that reports per-card utilization
# from $TMPD/gpus and GPU processes from $TMPD/apps.

DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
MON="$DIR/gpu-lock-monitor.py"
HOOK="$DIR/gpu-lock-hook.sh"

setup() {
    TMPD="$(mktemp -d)"
    cat >"$TMPD/smi" <<EOF
#!/usr/bin/env bash
case "\$1" in
    --query-gpu=*) cat "$TMPD/gpus" ;;
    --query-compute-apps=*) cat "$TMPD/apps" 2>/dev/null ;;
esac
EOF
    chmod +x "$TMPD/smi"
    printf '0, GPU-a, 10\n1, GPU-b, 95\n' >"$TMPD/gpus"
    : >"$TMPD/apps"
    : >"$TMPD/jobs"
    : >"$TMPD/pids"
    cat >"$TMPD/scontrol" <<EOF
#!/usr/bin/env bash
case "\$1" in
    -d) cat "$TMPD/jobs" ;;
    listpids)
        echo "PID      JOBID    STEPID   LOCALID  GLOBALID"
        awk -v j="\$2" '\$2 == j' "$TMPD/pids" ;;
esac
EOF
    chmod +x "$TMPD/scontrol"
    pids=()
}

teardown() {
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
    rm -rf "$TMPD"
}

# job <id> <gres idx> <session> [env...]: a running job whose one process sleeps
# in that session. <gres idx> is the IDX list, e.g. 1 or 0,2-3. Sets $last to
# the pid. JOB_START overrides the start time.
job() {
    local id=$1 idx=$2 sess=$3
    shift 3
    env CLAUDE_CODE_SESSION_ID="$sess" "$@" sleep 300 3>&- &
    last=$!
    pids+=($last)
    local n=${idx//[^0-9,-]/} count
    count=$(python3 -c 'import sys; print(sum(len(range(int(p.split("-")[0]), int(p.split("-")[-1]) + 1)) for p in sys.argv[1].split(",")))' "$n")
    cat >>"$TMPD/jobs" <<EOF
JobId=$id JobName=test
   JobState=RUNNING Reason=None Dependency=(null)
   StartTime=${JOB_START:-2020-01-01T00:00:00} EndTime=Unknown Deadline=N/A
   JOB_GRES=gpu:$count
     Nodes=host CPU_IDs=9-24 Mem=0 GRES=gpu:$count(IDX:$n)

EOF
    echo "$last $id 0 0 0" >>"$TMPD/pids"
}

# on_card <gpu uuid> <pid>: report pid as a process on that card.
on_card() { echo "$1, $2, 1000" >>"$TMPD/apps"; }

monitor() {
    env _GPU_MON_SCONTROL="$TMPD/scontrol" GPU_MON_DIR="$TMPD/run" _GPU_MON_SMI="$TMPD/smi" \
        _GPU_MON_CLAUDE_SETTINGS="$TMPD/settings.json" _GPU_MON_AGY_HOOKS="$TMPD/gemini/config/hooks.json" GPU_MON_INTERVAL=0 GPU_MON_GRACE=0 \
        GPU_MON_UNLOCKED_GRACE=0 _GPU_MON_TICKS=3 "$@" python3 "$MON" run
}

kinds() { python3 -c 'import json, sys; print(" ".join(f"{a["kind"]}:{a["gpu"]}" for a in map(json.loads, open(sys.argv[1]))))' "$1"; }

hook() { printf '%s' "$2" | env GPU_MON_DIR="$TMPD/run" GPU_MON_WATCH_POLL=0.1 bash "$HOOK" "$1"; }

@test "an underused GPU job alerts the session whose job holds it" {
    job 7 0 sess-a
    on_card GPU-a "$last"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "underused:0" ]
    grep -q '"pid": '"$last" "$TMPD/run/alerts/sess-a.jsonl"
    grep -q '"job": 7' "$TMPD/run/alerts/sess-a.jsonl"
    grep -q 'averaged 10% utilization' "$TMPD/run/alerts/sess-a.jsonl"
}

@test "a busy card raises no alert" {
    job 7 1 sess-a
    on_card GPU-b "$last"
    monitor
    [ ! -e "$TMPD/run/alerts/sess-a.jsonl" ]
    python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["gpus"]["1"]["state"] == "ok"' "$TMPD/run/status.json"
}

@test "a job holding a card with nothing on the card is idle" {
    job 7 0 sess-a
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "idle:0" ]
}

@test "nothing is judged before the grace period" {
    JOB_START=$(date +%Y-%m-%dT%H:%M:%S) job 7 0 sess-a
    on_card GPU-a "$last"
    monitor GPU_MON_GRACE=600
    [ ! -e "$TMPD/run/alerts/sess-a.jsonl" ]
}

@test "an alert repeats only after GPU_MON_REPEAT" {
    job 7 0 sess-a
    on_card GPU-a "$last"
    monitor _GPU_MON_TICKS=6
    [ "$(wc -l <"$TMPD/run/alerts/sess-a.jsonl")" -eq 1 ]
}

@test "a multi-GPU job maps both cards to one session" {
    job 7 0-1 sess-a
    printf '0, GPU-a, 10\n1, GPU-b, 10\n' >"$TMPD/gpus"
    on_card GPU-a "$last"
    on_card GPU-b "$last"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "underused:0 underused:1" ]
    [ "$(grep -c '"job": 7' "$TMPD/run/alerts/sess-a.jsonl")" -eq 2 ]
    [ ! -e "$TMPD/run/alerts/_unowned.jsonl" ]
}

@test "a split GRES index list like 0,2-3 maps every card" {
    job 7 0,2-3 sess-a
    printf '0, GPU-a, 10\n1, GPU-b, 10\n2, GPU-c, 10\n3, GPU-d, 10\n' >"$TMPD/gpus"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "idle:0 idle:2 idle:3" ]
}

@test "a process on a card no job holds is outside Slurm" {
    env CLAUDE_CODE_SESSION_ID=sess-b sleep 300 3>&- &
    pids+=($!)
    on_card GPU-b $!
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-b.jsonl")" = "outside-slurm:1" ]
    grep -q 'OUTSIDE Slurm' "$TMPD/run/alerts/sess-b.jsonl"
}

@test "a process on another job's card is outside Slurm" {
    job 7 0 sess-a
    job 8 1 sess-b
    on_card GPU-a "$last"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-b.jsonl")" = "outside-slurm:0 idle:1" ]
    [ ! -e "$TMPD/run/alerts/sess-a.jsonl" ] || ! grep -q outside-slurm "$TMPD/run/alerts/sess-a.jsonl"
}

@test "no Slurm (scontrol fails) raises no alert, even past the grace period" {
    env CLAUDE_CODE_SESSION_ID=sess-b sleep 300 3>&- &
    pids+=($!)
    on_card GPU-b $!
    printf '#!/bin/sh\nexit 1\n' >"$TMPD/scontrol"
    monitor
    [ ! -e "$TMPD/run/alerts/sess-b.jsonl" ]
    run env GPU_MON_DIR="$TMPD/run" python3 "$MON" status
    [[ $output == *"Slurm unavailable"* ]]
}

@test "an allocation's sample window survives one failed Slurm tick" {
    job 7 0 sess-a
    on_card GPU-a "$last"
    cp "$TMPD/scontrol" "$TMPD/scontrol.ok"
    # Tick 2 fails; ticks 1, 3 and 4 work. Judging needs 3 samples, so an alert
    # at tick 4 shows the window survived (a dropped allocation has only 2).
    cat >"$TMPD/scontrol" <<EOF
#!/usr/bin/env bash
if [ "\$1" = -d ]; then
    n=\$(cat "$TMPD/n" 2>/dev/null || echo 0); echo \$((n + 1)) >"$TMPD/n"
    [ "\$n" -eq 1 ] && exit 1
fi
exec "$TMPD/scontrol.ok" "\$@"
EOF
    chmod +x "$TMPD/scontrol"
    monitor _GPU_MON_TICKS=4
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "underused:0" ]
}

@test "a failed listpids does not flag the job's own processes" {
    job 7 0 sess-a
    on_card GPU-a "$last"
    cp "$TMPD/scontrol" "$TMPD/scontrol.ok"
    cat >"$TMPD/scontrol" <<EOF
#!/usr/bin/env bash
[ "\$1" = listpids ] && exit 1
exec "$TMPD/scontrol.ok" "\$@"
EOF
    chmod +x "$TMPD/scontrol"
    monitor
    ! grep -q outside-slurm "$TMPD/run/alerts/sess-a.jsonl"
}

@test "a missing scontrol does not crash the monitor" {
    monitor _GPU_MON_SCONTROL="$TMPD/nonexistent"
    python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["slurm"] is False' "$TMPD/run/status.json"
}

@test "an agy job alerts its root conversation, even from a subagent" {
    job 7 0 "" ANTIGRAVITY_ROOT_CONVERSATION_ID=conv-root ANTIGRAVITY_CONVERSATION_ID=conv-sub
    monitor
    [ "$(kinds "$TMPD/run/alerts/conv-root.jsonl")" = "idle:0" ]
    [ ! -e "$TMPD/run/alerts/conv-sub.jsonl" ]
}

@test "a job outside any session goes to the unowned log" {
    job 7 0 ""
    monitor
    [ "$(kinds "$TMPD/run/alerts/_unowned.jsonl")" = "idle:0" ]
}

@test "hooks merge into settings idempotently, keeping the rest" {
    echo '{"theme": "dark", "hooks": {"PostToolUse": [{"hooks": [{"type": "command", "command": "mine"}]}]}}' >"$TMPD/settings.json"
    monitor
    monitor
    python3 - "$TMPD/settings.json" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["theme"] == "dark"
post = [h["command"] for e in s["hooks"]["PostToolUse"] for h in e["hooks"]]
assert post[0] == "mine" and len(post) == 2 and post[1].endswith("gpu-lock-hook.sh PostToolUse"), post
for event in ("SessionStart", "PreToolUse"):
    (entry,) = s["hooks"][event]
    assert entry["hooks"][0]["asyncRewake"] is True, entry
EOF
}

@test "agy hooks merge into hooks.json idempotently, keeping the rest" {
    mkdir -p "$TMPD/gemini/config"
    echo '{"mine": {"PreToolUse": [{"matcher": "run_command", "hooks": [{"command": "x"}]}]}}' >"$TMPD/gemini/config/hooks.json"
    monitor
    cp "$TMPD/gemini/config/hooks.json" "$TMPD/first.json"
    monitor
    cmp "$TMPD/first.json" "$TMPD/gemini/config/hooks.json"
    python3 - "$TMPD/gemini/config/hooks.json" <<'EOF'
import json, sys
h = json.load(open(sys.argv[1]))
assert set(h) == {"mine", "gpu-lock-monitor"}, h
(entry,) = h["gpu-lock-monitor"]["PreInvocation"]
assert entry["command"].endswith("gpu-lock-hook.sh agy"), entry
EOF
}

@test "agy hooks are not installed where agy is not set up" {
    monitor
    [ ! -e "$TMPD/gemini" ]
}

@test "the agy hook injects each alert once, to the main agent only" {
    job 7 0 "" ANTIGRAVITY_ROOT_CONVERSATION_ID=conv-root
    monitor
    run hook agy '{"conversationId": "conv-sub", "hookEventName": "PreInvocation"}'
    [ "$output" = "{}" ]
    run hook agy '{"conversationId": "conv-root", "hookEventName": "PreInvocation"}'
    python3 -c 'import json, sys
(step,) = json.loads(sys.argv[1])["injectSteps"]
assert step["systemMessage"]["systemMessage"].startswith("gpu-lock-monitor: your Slurm job 7 holds"), step' "$output"
    run hook agy '{"conversationId": "conv-root"}'
    [ "$output" = "{}" ]
    run hook agy '{}'
    [ "$output" = "{}" ]
}

@test "stale alerts are skipped without an empty delivery" {
    mkdir -p "$TMPD/run/alerts"
    echo '{"time": 0, "message": "old"}' >"$TMPD/run/alerts/sess-a.jsonl"
    cp "$TMPD/run/alerts/sess-a.jsonl" "$TMPD/run/alerts/conv-a.jsonl"
    run hook PostToolUse '{"session_id": "sess-a"}'
    [ -z "$output" ]
    run hook agy '{"conversationId": "conv-a"}'
    [ "$output" = "{}" ]
}

@test "PostToolUse delivers each alert once, to the main agent only" {
    job 7 0 sess-a
    monitor
    run hook PostToolUse '{"session_id": "sess-a", "agent_id": "sub1"}'
    [ -z "$output" ]
    run hook PostToolUse '{"session_id": "sess-a"}'
    [[ $output == *'"additionalContext": "gpu-lock-monitor: your Slurm job 7 holds'* ]]
    run hook PostToolUse '{"session_id": "sess-a"}'
    [ -z "$output" ]
    run hook PostToolUse '{"session_id": "sess-other"}'
    [ -z "$output" ]
}

@test "the watcher wakes the agent with exit 2 when an alert arrives" {
    job 7 0 sess-a
    export CLAUDE_PID=$$
    hook watch '{"session_id": "sess-a"}' 2>"$TMPD/err" 3>&- &
    watcher=$!
    sleep 0.3
    # A second watcher for the same session exits at once.
    run hook watch '{"session_id": "sess-a"}'
    [ "$status" -eq 0 ]
    monitor
    wait "$watcher" && rc=0 || rc=$?
    [ "$rc" -eq 2 ]
    grep -q 'gpu-lock-monitor: your Slurm job 7 holds GPU 0' "$TMPD/err"
}

@test "the watcher exits when its session's claude process is gone" {
    CLAUDE_PID=999999999 run hook watch '{"session_id": "sess-a"}'
    [ "$status" -eq 0 ]
}

@test "status prints one row per card" {
    job 7 0 sess-a
    on_card GPU-a "$last"
    monitor
    run env GPU_MON_DIR="$TMPD/run" python3 "$MON" status
    [ "$status" -eq 0 ]
    [[ ${lines[2]} == *"underused"*"sess-a"* ]]
    [[ ${lines[3]} == "  1  95%"*"free"* ]]
}
