#!/usr/bin/env bats

# resource-monitor maps each GPU allocated to a Slurm job to the Claude Code
# session whose job holds it and alerts that session when the card sits idle or
# underused; resource-monitor-hook.sh delivers the alert. scontrol is a fake that serves
# `show job -d` from $TMPD/jobs and `listpids` from $TMPD/pids; job processes
# are sleeping processes. nvidia-smi is a fake that reports per-card utilization
# from $TMPD/gpus and GPU processes from $TMPD/apps.

DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
MON="$DIR/resource-monitor.py"
HOOK="$DIR/resource-monitor-hook.sh"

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

# cpu_job <id> <sess> <cpus/task> <tres> <cmd...>: a running job with one process
# running <cmd> in that session and CPU/memory facts for Slurm. Sets $last.
cpu_job() {
    local id=$1 sess=$2 cpt=$3 tres=$4
    shift 4
    env CLAUDE_CODE_SESSION_ID="$sess" "$@" 3>&- &
    last=$!
    pids+=($last)
    cat >>"$TMPD/jobs" <<EOF
JobId=$id JobName=test
   JobState=RUNNING Reason=None Dependency=(null)
   StartTime=2020-01-01T00:00:00 EndTime=Unknown Deadline=N/A
   NumNodes=1 NumCPUs=$cpt NumTasks=1 CPUs/Task=$cpt
   ReqTRES=cpu=$cpt,mem=900G,node=1,billing=1
   AllocTRES=$tres

EOF
    echo "$last $id 0 0 0" >>"$TMPD/pids"
}

mem_config() { printf 'reserve_mib=4096\npool_mib=1000000\ndef_mem_per_cpu_mib=2048\n' >"$TMPD/mem-config"; }

# on_card <gpu uuid> <pid>: report pid as a process on that card.
on_card() { echo "$1, $2, 1000" >>"$TMPD/apps"; }

monitor() {
    env _RES_MON_SCONTROL="$TMPD/scontrol" _RES_MON_SMI="$TMPD/smi" \
        _RES_MON_CLAUDE_SETTINGS="$TMPD/settings.json" _RES_MON_AGY_HOOKS="$TMPD/gemini/config/hooks.json" \
        _RES_MON_AGY_BIN="$TMPD/bin/agy" \
        _RES_MON_MEM_CONFIG="$TMPD/mem-config" _RES_MON_TICKS=3 "$@" python3 "$MON" run --dir "$TMPD/run" --interval 0 --grace 0 --outside-grace 0 $FLAGS
}

kinds() { python3 -c 'import json, sys; print(" ".join(f"{a["kind"]}:{a["gpu"]}" for a in map(json.loads, open(sys.argv[1]))))' "$1"; }

hook() { printf '%s' "$2" | env _RES_MON_DIR="$TMPD/run" _RES_MON_WATCH_POLL=0.1 bash "$HOOK" "$1"; }

@test "an underused GPU job alerts the session whose job holds it" {
    job 7 0 sess-a
    on_card GPU-a "$last"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "gpu-underused:0" ]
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
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "gpu-idle:0" ]
}

@test "nothing is judged before the grace period" {
    JOB_START=$(date +%Y-%m-%dT%H:%M:%S) job 7 0 sess-a
    on_card GPU-a "$last"
    FLAGS="--grace 600" monitor
    [ ! -e "$TMPD/run/alerts/sess-a.jsonl" ]
}

@test "an alert repeats only after --repeat" {
    job 7 0 sess-a
    on_card GPU-a "$last"
    monitor _RES_MON_TICKS=6
    [ "$(wc -l <"$TMPD/run/alerts/sess-a.jsonl")" -eq 1 ]
}

@test "a multi-GPU job maps both cards to one session" {
    job 7 0-1 sess-a
    printf '0, GPU-a, 10\n1, GPU-b, 10\n' >"$TMPD/gpus"
    on_card GPU-a "$last"
    on_card GPU-b "$last"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "gpu-underused:0 gpu-underused:1" ]
    [ "$(grep -c '"job": 7' "$TMPD/run/alerts/sess-a.jsonl")" -eq 2 ]
    [ ! -e "$TMPD/run/alerts/_unowned.jsonl" ]
}

@test "a split GRES index list like 0,2-3 maps every card" {
    job 7 0,2-3 sess-a
    printf '0, GPU-a, 10\n1, GPU-b, 10\n2, GPU-c, 10\n3, GPU-d, 10\n' >"$TMPD/gpus"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "gpu-idle:0 gpu-idle:2 gpu-idle:3" ]
}

@test "a process on a card no job holds is outside Slurm" {
    env CLAUDE_CODE_SESSION_ID=sess-b sleep 300 3>&- &
    pids+=($!)
    on_card GPU-b $!
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-b.jsonl")" = "gpu-outside-slurm:1" ]
    grep -q 'OUTSIDE Slurm' "$TMPD/run/alerts/sess-b.jsonl"
}

@test "a process on another job's card is outside Slurm" {
    job 7 0 sess-a
    job 8 1 sess-b
    on_card GPU-a "$last"
    monitor
    [ "$(kinds "$TMPD/run/alerts/sess-b.jsonl")" = "gpu-outside-slurm:0 gpu-idle:1" ]
    [ ! -e "$TMPD/run/alerts/sess-a.jsonl" ] || ! grep -q outside-slurm "$TMPD/run/alerts/sess-a.jsonl"
}

@test "no Slurm (scontrol fails) raises no alert, even past the grace period" {
    env CLAUDE_CODE_SESSION_ID=sess-b sleep 300 3>&- &
    pids+=($!)
    on_card GPU-b $!
    printf '#!/bin/sh\nexit 1\n' >"$TMPD/scontrol"
    monitor
    [ ! -e "$TMPD/run/alerts/sess-b.jsonl" ]
    run python3 "$MON" status --dir "$TMPD/run"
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
    monitor _RES_MON_TICKS=4
    [ "$(kinds "$TMPD/run/alerts/sess-a.jsonl")" = "gpu-underused:0" ]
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
    monitor _RES_MON_SCONTROL="$TMPD/nonexistent"
    python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["slurm"] is False' "$TMPD/run/status.json"
}

@test "an agy job alerts its root conversation, even from a subagent" {
    job 7 0 "" ANTIGRAVITY_ROOT_CONVERSATION_ID=conv-root ANTIGRAVITY_CONVERSATION_ID=conv-sub
    monitor
    [ "$(kinds "$TMPD/run/alerts/conv-root.jsonl")" = "gpu-idle:0" ]
    [ ! -e "$TMPD/run/alerts/conv-sub.jsonl" ]
}

@test "a job outside any session goes to the unowned log" {
    job 7 0 ""
    monitor
    [ "$(kinds "$TMPD/run/alerts/_unowned.jsonl")" = "gpu-idle:0" ]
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
assert post[0] == "mine" and len(post) == 2 and post[1].endswith("resource-monitor-hook.sh PostToolUse"), post
for event in ("SessionStart", "PreToolUse"):
    (entry,) = s["hooks"][event]
    assert entry["hooks"][0]["asyncRewake"] is True, entry
EOF
}

@test "agy hooks merge into hooks.json idempotently, keeping the rest" {
    mkdir -p "$TMPD/gemini/config" "$TMPD/bin" && touch "$TMPD/bin/agy"
    echo '{"mine": {"PreToolUse": [{"matcher": "run_command", "hooks": [{"command": "x"}]}]}}' >"$TMPD/gemini/config/hooks.json"
    monitor
    cp "$TMPD/gemini/config/hooks.json" "$TMPD/first.json"
    monitor
    cmp "$TMPD/first.json" "$TMPD/gemini/config/hooks.json"
    python3 - "$TMPD/gemini/config/hooks.json" <<'EOF'
import json, sys
h = json.load(open(sys.argv[1]))
assert set(h) == {"mine", "resource-monitor"}, h
(entry,) = h["resource-monitor"]["PreInvocation"]
assert entry["command"].endswith("resource-monitor-hook.sh agy"), entry
EOF
}

@test "agy hooks are not installed where agy is not installed" {
    mkdir -p "$TMPD/gemini/config/skills"
    monitor
    [ ! -e "$TMPD/gemini/config/hooks.json" ]
}

@test "the agy hook injects each alert once, to the main agent only" {
    job 7 0 "" ANTIGRAVITY_ROOT_CONVERSATION_ID=conv-root
    monitor
    run hook agy '{"conversationId": "conv-sub", "hookEventName": "PreInvocation"}'
    [ "$output" = "{}" ]
    run hook agy '{"conversationId": "conv-root", "hookEventName": "PreInvocation"}'
    python3 -c 'import json, sys
(step,) = json.loads(sys.argv[1])["injectSteps"]
assert step["systemMessage"]["systemMessage"].startswith("resource-monitor: your Slurm job 7 holds"), step' "$output"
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
    [[ $output == *'"additionalContext": "resource-monitor: your Slurm job 7 holds'* ]]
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
    grep -q 'resource-monitor: your Slurm job 7 holds GPU 0' "$TMPD/err"
}

@test "the watcher exits when its session's claude process is gone" {
    CLAUDE_PID=999999999 run hook watch '{"session_id": "sess-a"}'
    [ "$status" -eq 0 ]
}

@test "status prints one row per card" {
    job 7 0 sess-a
    on_card GPU-a "$last"
    monitor
    run python3 "$MON" status --dir "$TMPD/run"
    [ "$status" -eq 0 ]
    [[ ${lines[2]} == *"underused"*"sess-a"* ]]
    [[ ${lines[3]} == "  1  95%"*"free"* ]]
}

@test "flags override defaults" {
    job 7 0 sess-a
    run env _RES_MON_SCONTROL="$TMPD/scontrol" _RES_MON_SMI="$TMPD/smi" _RES_MON_TICKS=5 \
        python3 "$MON" run --dir "$TMPD/m" --interval 0.1 --grace 0 --window 0.3 --gpu-thresh 50
    [ "$status" -eq 0 ]
    [ -f "$TMPD/m/status.json" ]
    run python3 "$MON" run --help
    for f in dir interval mem-interval window grace gpu-thresh cpu-thresh mem-thresh mem-over-grace repeat outside-grace; do
        [[ $output == *"--$f "* ]] || { echo "missing --$f"; return 1; }
    done
}

@test "GPU_MON_* environment is ignored" {
    GPU_MON_DIR="$TMPD/x" run env _RES_MON_SCONTROL="$TMPD/scontrol" _RES_MON_SMI="$TMPD/smi" _RES_MON_TICKS=2 \
        python3 "$MON" run --dir "$TMPD/m" --interval 0
    [ ! -e "$TMPD/x" ]
    [ -f "$TMPD/m/status.json" ]
}

seed_old_claude() {
    cat >"$TMPD/settings.json" <<'EOF'
{"hooks": {
 "SessionStart": [{"hooks": [{"type": "command", "command": "bash /opt/gpu-lock-monitor/gpu-lock-hook.sh watch", "async": true}]}],
 "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "bash /opt/gpu-lock-monitor/gpu-lock-hook.sh watch"}]}],
 "PostToolUse": [{"hooks": [{"type": "command", "command": "bash /opt/gpu-lock-monitor/gpu-lock-hook.sh PostToolUse"}]},
                 {"hooks": [{"type": "command", "command": "mine"}]}]}}
EOF
}

@test "migration: claude hooks of the old name are replaced, idempotently" {
    seed_old_claude
    monitor
    cp "$TMPD/settings.json" "$TMPD/first.json"
    monitor
    cmp "$TMPD/first.json" "$TMPD/settings.json"
    python3 - "$TMPD/settings.json" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))
for event, entries in s["hooks"].items():
    cmds = [h["command"] for e in entries for h in e["hooks"]]
    assert not any("gpu-lock" in c for c in cmds), cmds
    assert sum("resource-monitor-hook.sh" in c for c in cmds) == 1, (event, cmds)
assert any(h["command"] == "mine" for e in s["hooks"]["PostToolUse"] for h in e["hooks"])
EOF
}

@test "migration: agy hooks key of the old name is replaced" {
    mkdir -p "$TMPD/gemini/config" "$TMPD/bin" && touch "$TMPD/bin/agy"
    echo '{"gpu-lock-monitor": {"PreInvocation": []}, "mine": {}}' >"$TMPD/gemini/config/hooks.json"
    monitor
    python3 - "$TMPD/gemini/config/hooks.json" <<'EOF'
import json, sys
assert set(json.load(open(sys.argv[1]))) == {"mine", "resource-monitor"}
EOF
}

@test "invalid settings.json is left untouched" {
    printf '{"hooks": ' >"$TMPD/settings.json"
    monitor
    [ "$(cat "$TMPD/settings.json")" = '{"hooks": ' ]
}

@test "no nvidia-smi: runs, status says no GPUs" {
    monitor _RES_MON_SMI=/nonexistent
    run python3 "$MON" status --dir "$TMPD/run"
    [ "$status" -eq 0 ]
    [[ $output == *"no GPUs"* ]]
    [[ $output == *"GPU alert below"* ]]
    [[ $output != *"state"* ]]
}

@test "cpu-idle end to end" {
    cpu_job 9 sess-c 4 cpu=4,mem=8192M,node=1 sleep 300
    sleep 300 3>&- &
    pids+=($!)
    echo "$! 9 0 0 0" >>"$TMPD/pids"
    FLAGS="--interval 0.1 --window 0.5" monitor _RES_MON_TICKS=10
    grep -q '"kind": "cpu-idle"' "$TMPD/run/alerts/sess-c.jsonl"
    grep -q '"cores_alloc": 4' "$TMPD/run/alerts/sess-c.jsonl"
}

@test "mem-over end to end" {
    mem_config
    cpu_job 9 sess-m 1 cpu=1,mem=1M,node=1 python3 -c 'b=bytearray(b"x")*(64<<20); import time; time.sleep(60)'
    sleep 1
    FLAGS="--interval 0.1 --mem-interval 0.1 --mem-over-grace 0.3" monitor _RES_MON_TICKS=10
    grep -q '"kind": "mem-over"' "$TMPD/run/alerts/sess-m.jsonl"
    grep -q '"mem_reserved_mib": 1,' "$TMPD/run/alerts/sess-m.jsonl"
}

@test "mem: no reservation skips memory, CPU is still judged" {
    mem_config
    cpu_job 9 sess-m 4 cpu=4,node=1 python3 -c 'b=bytearray(b"x")*(64<<20); import time; time.sleep(60)'
    sleep 1
    FLAGS="--interval 0.1 --mem-interval 0.1 --mem-over-grace 0.3 --window 0.5" monitor _RES_MON_TICKS=10
    ! grep -q '"kind": "mem' "$TMPD/run/alerts/sess-m.jsonl"
    grep -q '"kind": "cpu-idle"' "$TMPD/run/alerts/sess-m.jsonl"
}

@test "mem: unreadable smaps raises no alert and no traceback" {
    mem_config
    mkdir "$TMPD/proc"
    cpu_job 9 sess-m 1 cpu=1,mem=1M,node=1 python3 -c 'b=bytearray(b"x")*(64<<20); import time; time.sleep(60)'
    sleep 1
    FLAGS="--interval 0.1 --mem-interval 0.1 --mem-over-grace 0.3" run monitor _RES_MON_TICKS=10 _RES_MON_PROC="$TMPD/proc"
    [ "$status" -eq 0 ]
    [[ $output != *Traceback* ]]
    [ ! -e "$TMPD/run/alerts/sess-m.jsonl" ] || ! grep -q '"kind": "mem' "$TMPD/run/alerts/sess-m.jsonl"
}

@test "cpu: a vanished pid does not stop the monitor" {
    cpu_job 9 sess-c 4 cpu=4,mem=8192M,node=1 sleep 300
    sleep 300 3>&- &
    dead=$!
    pids+=($dead)
    echo "$dead 9 0 0 0" >>"$TMPD/pids"
    FLAGS="--interval 0.1 --window 0.5" monitor _RES_MON_TICKS=15 >"$TMPD/log" 2>&1 &
    mon=$!
    sleep 0.6
    kill "$dead"
    wait "$mon"
    ! grep -q Traceback "$TMPD/log"
    python3 -c 'import json, sys, time; assert time.time() - json.load(open(sys.argv[1]))["time"] < 5' "$TMPD/run/status.json"
    grep -q '"kind": "cpu-idle"' "$TMPD/run/alerts/sess-c.jsonl"
}

@test "status shows the job table" {
    mem_config
    cpu_job 9 sess-c 4 cpu=4,mem=8192M,node=1 sleep 300
    FLAGS="--interval 0.05 --window 0.5" monitor
    run env _RES_MON_MEM_CONFIG="$TMPD/mem-config" python3 "$MON" status --dir "$TMPD/run"
    [ "$status" -eq 0 ]
    [[ $output == *"reserve 4.0 GiB"* ]]
    row=$(printf '%s\n' "${lines[@]}" | grep '^ *9 ')
    [[ $row == *"sess-c"*"4/0.0"*"8.0/"* ]]
    [ "$(printf '%s\n' "${lines[@]}" | grep -c '^ *9 ')" -eq 1 ]
}

@test "the unit tests pass" {
    run python3 -m unittest "$DIR/test/resource_monitor_unit.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
