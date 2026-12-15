#!/usr/bin/env bash
# Agent hook: tells coding agents on the pod when pod-guard pauses or resumes
# work, from pod-guard's status file. Named for Claude Code, but also serves agy;
# renaming would break the hooks already installed in running pods. pod-guard
# installs it for every session of Claude Code (~/.claude/settings.json) and of
# the Antigravity CLI, agy (~/.gemini/config/hooks.json).
#
# Claude Code:
#   claude-hook.sh <event>       SessionStart, UserPromptSubmit, PostToolUse:
#                               add the status to the model's context, once per
#                               event per session. PostToolUseFailure: always, since
#                               a command frozen by the pause is a likely cause.
#   claude-hook.sh watch         async PreToolUse(Bash) hook with asyncRewake: waits
#                               in the background and wakes the agent if a pause
#                               starts while its command (or a background task) is
#                               running, since no hook fires until a frozen command
#                               ends. One watcher per session, kept alive while the
#                               session keeps running Bash.
# agy:
#   claude-hook.sh agy <event>   SessionStart, PreInvocation (before every model
#                               call, so also after each tool call): inject the
#                               status as a system message, once per event per
#                               conversation. PostToolUse: a failed tool re-arms
#                               the event, so the next model call sees it again.
#                               agy hooks are synchronous, so there is no watcher.
#
# Hook input JSON arrives on stdin. Claude Code: session_id and (inside a subagent)
# agent_id. agy: conversationId. Subagents share their parent's session_id, so state
# is kept per agent: otherwise the first agent to fire a hook claims the event and
# every other agent in the session never sees it.

status=${POD_GUARD_STATUS:-/run/pod-guard/status}
watch_idle=${POD_GUARD_WATCH_IDLE:-3600} # seconds without Bash calls before a watcher exits
poll=${POD_GUARD_WATCH_POLL:-2}

agy=0
if [[ $1 == agy ]]; then
    agy=1
    shift
fi

input=$(cat)
field() { sed -n "s/.*\"$1\" *: *\"\([^\"]*\)\".*/\1/p" <<<"$input" | head -n1; }
if ((agy)); then
    session=agy-$(field conversationId)
    agent=
else
    session=$(field session_id)
    agent=$(field agent_id)
fi
# agy parses stdout strictly, so it always gets a JSON object.
empty() { ((agy)) && echo '{}'; exit 0; }
state="${status%/*}/sessions/${session:-unknown}${agent:+/agents/$agent}"
mkdir -p "$state" 2>/dev/null || empty

key() { head -n1 "$status" 2>/dev/null; }
message() { tail -n +2 "$status"; }

# Claim the current event for this session; fails if already shown.
claim() {
    local k
    k=$(key)
    [[ -n $k && $k != "$(cat "$state/seen" 2>/dev/null)" ]] || return 1
    echo "$k" >"$state/seen"
}

if ((agy)); then
    case $1 in
        PostToolUse)
            [[ -n $(field error) ]] && rm -f "$state/seen"
            empty
            ;;
        *)
            claim || empty
            python3 -c 'import json, sys
print(json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": sys.argv[1]}}]}))' "$(message)"
            ;;
    esac
    exit 0
fi

case $1 in
    watch)
        touch "$state/heartbeat"
        # Another watcher for this session is alive: the heartbeat extends it.
        if [[ -f $state/watcher ]] && kill -0 "$(<"$state/watcher")" 2>/dev/null; then
            exit 0
        fi
        echo $$ >"$state/watcher"
        while (($(date +%s) - $(stat -c %Y "$state/heartbeat") < watch_idle)); do
            # Only a new pause is urgent enough to wake the agent.
            if [[ $(key) == paused* ]] && claim; then
                message >&2
                exit 2
            fi
            sleep "$poll"
        done
        ;;
    PostToolUseFailure)
        [[ -s $status ]] || exit 0
        claim
        message >&2
        exit 2
        ;;
    *)
        claim || exit 0
        python3 -c 'import json, sys
print(json.dumps({"hookSpecificOutput": {"hookEventName": sys.argv[1], "additionalContext": sys.argv[2]}}))' "$1" "$(message)"
        ;;
esac
