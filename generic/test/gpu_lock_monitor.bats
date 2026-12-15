#!/usr/bin/env bats

# gpu-lock-monitor maps each held /root/.locks/gpuN flock to the Claude Code
# session whose job holds it and alerts that session when the card sits idle or
# underused; gpu-lock-hook.sh delivers the alert. Locks here are real flocks on
# files in a temp dir, held by sleeping processes; nvidia-smi is a fake that
# reports per-card utilization from $TMPD/gpus and GPU processes from $TMPD/apps.

DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
MON="$DIR/gpu-lock-monitor.py"
HOOK="$DIR/gpu-lock-hook.sh"

setup() {
    TMPD="$(mktemp -d)"
    mkdir -p "$TMPD/locks"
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
    pids=()
}

teardown() {
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
    rm -rf "$TMPD"
}

# hold <gpu> <session>: hold the card's lock from a process in that session.
hold() {
    env CLAUDE_CODE_SESSION_ID="$2" flock "$TMPD/locks/gpu$1" sleep 300 3>&- &
    pids+=($!)
    # Wait until the lock is actually taken.
    while flock -n "$TMPD/locks/gpu$1" true; do sleep 0.05; done
    last=$!
}

# on_card <gpu uuid> <pid>: report pid as a process on that card.
on_card() { echo "$1, $2, 1000" >>"$TMPD/apps"; }

monitor() {
    env GPU_MON_LOCKS="$TMPD/locks" GPU_MON_DIR="$TMPD/run" _GPU_MON_SMI="$TMPD/smi" \
        _GPU_MON_CLAUDE_SETTINGS="$TMPD/settings.json" _GPU_MON_AGY_HOOKS="$TMPD/gemini/config/hooks.json" GPU_MON_INTERVAL=0 GPU_MON_GRACE=0 \
        GPU_MON_UNLOCKED_GRACE=0 _GPU_MON_TICKS=3 "$@" python3 "$MON" run
}

kinds() { python3 -c 'import json, sys; print(" ".join(f"{a["kind"]}:{a["gpu"]}" for a in map(json.loads, open(sys.argv[1]))))' "$1"; }

hook() { printf '%s' "$2" | env GPU_MON_DIR="$TMPD/run" GPU_MON_WATCH_POLL=0.1 bash "$HOOK" "$1"; }

@test "an underused lock alerts the session whose job holds it" {
    hold 0 sess-a
    on_card GPU-a "$last"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "underused:0" ]
    grep -q '"pid": '"$last" "$TMPD/run/alerts/sess-a.jsonl"
    grep -q 'averaged 10% utilization' "$TMPD/run/alerts/sess-a.jsonl"
}

@test "a busy card raises no alert" {
    hold 1 sess-a
    on_card GPU-b "$last"
    monitor
    [ ! -e "$TMPD/run/alerts/sess-a.jsonl" ]
    python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["gpus"]["1"]["state"] == "ok"' "$TMPD/run/status.json"
}

@test "a lock held with nothing on the card is idle" {
    hold 0 sess-a
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "idle:0" ]
}

@test "nothing is judged before the grace period" {
    hold 0 sess-a
    on_card GPU-a "$last"
    monitor GPU_MON_GRACE=600
    [ ! -e "$TMPD/run/alerts/sess-a.jsonl" ]
}

@test "an alert repeats only after GPU_MON_REPEAT" {
    hold 0 sess-a
    on_card GPU-a "$last"
    monitor _GPU_MON_TICKS=6
    [ "$(wc -l <"$TMPD/run/alerts/sess-a.jsonl")" -eq 1 ]
}

@test "using a card without its lock alerts that process's session" {
    env CLAUDE_CODE_SESSION_ID=sess-b sleep 300 3>&- &
    pids+=($!)
    on_card GPU-b $!
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-b.jsonl")" = "unlocked:1" ]
}

@test "an agy job alerts its root conversation, even from a subagent" {
    env -u CLAUDE_CODE_SESSION_ID ANTIGRAVITY_ROOT_CONVERSATION_ID=conv-root ANTIGRAVITY_CONVERSATION_ID=conv-sub \
        flock "$TMPD/locks/gpu0" sleep 300 3>&- &
    pids+=($!)
    while flock -n "$TMPD/locks/gpu0" true; do sleep 0.05; done
    monitor
    [ "$(kinds "$TMPD/run/alerts/conv-root.jsonl")" = "idle:0" ]
    [ ! -e "$TMPD/run/alerts/conv-sub.jsonl" ]
}

@test "a job outside any session goes to the unowned log" {
    hold 0 ""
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
    env -u CLAUDE_CODE_SESSION_ID ANTIGRAVITY_ROOT_CONVERSATION_ID=conv-root flock "$TMPD/locks/gpu0" sleep 300 3>&- &
    pids+=($!)
    while flock -n "$TMPD/locks/gpu0" true; do sleep 0.05; done
    monitor
    run hook agy '{"conversationId": "conv-sub", "hookEventName": "PreInvocation"}'
    [ "$output" = "{}" ]
    run hook agy '{"conversationId": "conv-root", "hookEventName": "PreInvocation"}'
    python3 -c 'import json, sys
(step,) = json.loads(sys.argv[1])["injectSteps"]
assert step["systemMessage"]["systemMessage"].startswith("gpu-lock-monitor: your job holds"), step' "$output"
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
    hold 0 sess-a
    monitor
    run hook PostToolUse '{"session_id": "sess-a", "agent_id": "sub1"}'
    [ -z "$output" ]
    run hook PostToolUse '{"session_id": "sess-a"}'
    [[ $output == *'"additionalContext": "gpu-lock-monitor: your job holds'* ]]
    run hook PostToolUse '{"session_id": "sess-a"}'
    [ -z "$output" ]
    run hook PostToolUse '{"session_id": "sess-other"}'
    [ -z "$output" ]
}

@test "the watcher wakes the agent with exit 2 when an alert arrives" {
    hold 0 sess-a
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
    grep -q 'gpu-lock-monitor: your job holds /root/.locks/gpu0' "$TMPD/err"
}

@test "the watcher exits when its session's claude process is gone" {
    CLAUDE_PID=999999999 run hook watch '{"session_id": "sess-a"}'
    [ "$status" -eq 0 ]
}

@test "status prints one row per card" {
    hold 0 sess-a
    on_card GPU-a "$last"
    monitor
    run env GPU_MON_DIR="$TMPD/run" python3 "$MON" status
    [ "$status" -eq 0 ]
    [[ ${lines[2]} == *"underused"*"sess-a"* ]]
    [[ ${lines[3]} == "  1  95%"*"free"* ]]
}
