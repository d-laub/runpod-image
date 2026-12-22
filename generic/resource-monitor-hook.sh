#!/usr/bin/env bash
# Claude Code and Antigravity CLI (agy) hook: delivers resource-monitor alerts
# (GPU, CPU and memory alerts for a Slurm job of this session, or a GPU used
# outside Slurm) into the session that owns the job. resource-monitor
# installs it in ~/.claude/settings.json and ~/.gemini/config/hooks.json for
# every session on the pod.
#
#   resource-monitor-hook.sh watch        async hook with asyncRewake, on SessionStart and
#                                         PreToolUse(Bash): waits in the background and
#                                         wakes the agent when an alert arrives, so an
#                                         agent idling while its job runs still hears
#                                         about it. One watcher per session; after it
#                                         fires, the next Bash call arms a new one.
#   resource-monitor-hook.sh PostToolUse  adds undelivered alerts to the model's context.
#   resource-monitor-hook.sh agy          agy PreInvocation hook: injects undelivered
#                                         alerts as a system message before the model
#                                         call. agy hooks are synchronous, so an idle
#                                         agy agent hears when its user next writes.
#
# Each alert is delivered once per session: both modes advance one shared byte
# cursor into the session's alerts file under a flock. Only the main agent gets
# alerts (subagents share its session_id; the main agent owns the session's jobs).
# In agy the session is the root conversation: the monitor files a job under
# ANTIGRAVITY_ROOT_CONVERSATION_ID, which equals the main agent's conversationId,
# so a subagent's hook (its own conversationId) finds no alerts.
# Hook input JSON arrives on stdin; session_id and agent_id (Claude Code) or
# conversationId (agy) are used.

dir=${_RES_MON_DIR:-/run/resource-monitor}
poll=${_RES_MON_WATCH_POLL:-10}

input=$(cat)
field() { sed -n "s/.*\"$1\" *: *\"\([^\"]*\)\".*/\1/p" <<<"$input" | head -n1; }
if [[ $1 == agy ]]; then
    # agy parses stdout as JSON and logs empty output as an error.
    trap '[[ -n $answered ]] || echo "{}"' EXIT
    session=$(field conversationId)
    [[ -n $session ]] || exit 0
else
    session=$(field session_id)
    [[ -n $session && -z $(field agent_id) ]] || exit 0
fi
session=${session//[^A-Za-z0-9_-]/_}
alerts=$dir/alerts/$session.jsonl
state=$dir/sessions/$session
mkdir -p "$state" 2>/dev/null || exit 0

# Print the messages of alerts not yet delivered, and mark them delivered.
claim() {
    local off size
    [[ -s $alerts ]] || return 1
    {
        flock 8
        off=$(cat "$state/cursor" 2>/dev/null || echo 0)
        size=$(stat -c %s "$alerts")
        ((size > off)) || return 1
        tail -c +$((off + 1)) "$alerts" | head -c $((size - off)) |
            python3 -c 'import json, sys, time
for line in sys.stdin:
    try:
        a = json.loads(line)
        if a["time"] > time.time() - 3600:  # a resumed session skips stale news
            print(a["message"])
    except (ValueError, KeyError):
        pass'
        echo "$size" >"$state/cursor"
    } 8>>"$state/cursor.lock"
}

case $1 in
    watch)
        # Another watcher for this session is alive.
        exec 9>>"$state/watch.lock"
        flock -n 9 || exit 0
        claude_pid=${CLAUDE_PID:-$PPID}
        while kill -0 "$claude_pid" 2>/dev/null; do
            if msg=$(claim) && [[ -n $msg ]]; then
                echo "$msg" >&2
                exit 2
            fi
            sleep "$poll"
        done
        ;;
    PostToolUse)
        msg=$(claim) && [[ -n $msg ]] || exit 0
        python3 -c 'import json, sys
print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": sys.argv[1]}}))' "$msg"
        ;;
    agy)
        msg=$(claim) && [[ -n $msg ]] || exit 0
        python3 -c 'import json, sys
print(json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": sys.argv[1]}}]}))' "$msg" &&
            answered=1
        ;;
esac
exit 0
