#!/usr/bin/env bash
# Keeps Claude Code, Antigravity CLI (agy), and Agent of Empires (aoe) state
# on the /workspace volume so they outlive the pod.
#
# /root is ephemeral, so:
#   - ~/.claude/projects (session transcripts, auto-memory)
#   - ~/.claude/history.jsonl (prompt history)
#   - ~/.gemini/antigravity-cli (conversations, brain, annotations, history, db)
#   - ~/.config/agent-of-empires/profiles (sessions.json; keeps daemon/ sockets local)
# would vanish on every restart. When a volume is mounted at /workspace, this
# moves them under /workspace/ and symlinks them back. Run at boot from
# /pre_start.sh, before any session starts; safe to re-run (a correct symlink
# is left alone).
#
# Anything already present locally is merged in first: a directory with
# `rsync --update` (the newer copy wins), history.jsonl by appending. With no
# volume mounted it does nothing.
#
# Test hooks: _PCL_VOLUME (default /workspace), _PCL_ASSUME_MOUNTED=1 skips
# the mountpoint check.
set -u

vol=${_PCL_VOLUME:-/workspace}

if [[ ${_PCL_ASSUME_MOUNTED:-0} != 1 ]] && ! mountpoint -q "$vol" 2>/dev/null; then
    exit 0
fi

persist_item() {
    local src=$1 dest=$2 kind=$3
    local src_parent dest_parent

    src_parent=$(dirname "$src")
    dest_parent=$(dirname "$dest")
    mkdir -p "$src_parent" "$dest_parent" || return 0

    if [[ -L $src ]]; then
        [[ $(readlink "$src") == "$dest" ]] && return 0
        echo "persist-claude-logs: $src links elsewhere ($(readlink "$src")); leaving it" >&2
        return 0
    fi

    if [[ -d $src ]]; then
        mkdir -p "$dest" && rsync -a --update "$src/" "$dest/" && rm -rf "$src" || return 0
    elif [[ -f $src ]]; then
        cat "$src" >> "$dest" && rm -f "$src" || return 0
    fi

    if [[ $kind == file ]]; then
        touch "$dest"
    else
        mkdir -p "$dest"
    fi
    ln -sfn "$dest" "$src"
}

persist_item "$HOME/.claude/projects" "$vol/claude/projects" dir
persist_item "$HOME/.claude/history.jsonl" "$vol/claude/history.jsonl" file
persist_item "$HOME/.gemini/antigravity-cli" "$vol/antigravity-cli" dir
persist_item "$HOME/.config/agent-of-empires/profiles" "$vol/aoe/profiles" dir
exit 0
