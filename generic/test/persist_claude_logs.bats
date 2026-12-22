#!/usr/bin/env bats

SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/persist-claude-logs.sh"

setup() {
    TMPD="$(mktemp -d)"
    mkdir -p "$TMPD/home/.claude" "$TMPD/vol"
}

teardown() {
    rm -rf "$TMPD"
}

_run() {
    HOME="$TMPD/home" _PCL_VOLUME="$TMPD/vol" _PCL_ASSUME_MOUNTED=1 bash "$SCRIPT"
}

@test "does nothing when no volume is mounted" {
    HOME="$TMPD/home" _PCL_VOLUME="$TMPD/vol" bash "$SCRIPT"
    [ ! -e "$TMPD/vol/claude" ]
    [ ! -L "$TMPD/home/.claude/projects" ]
}

@test "fresh boot: links projects and history.jsonl to the volume" {
    _run
    [ "$(readlink "$TMPD/home/.claude/projects")" = "$TMPD/vol/claude/projects" ]
    [ "$(readlink "$TMPD/home/.claude/history.jsonl")" = "$TMPD/vol/claude/history.jsonl" ]
    [ -d "$TMPD/vol/claude/projects" ]
    [ -f "$TMPD/vol/claude/history.jsonl" ]
}

@test "restart: earlier logs on the volume are visible again" {
    mkdir -p "$TMPD/vol/claude/projects/-root"
    echo old > "$TMPD/vol/claude/projects/-root/s1.jsonl"
    echo h1 > "$TMPD/vol/claude/history.jsonl"
    _run
    [ "$(cat "$TMPD/home/.claude/projects/-root/s1.jsonl")" = old ]
    [ "$(cat "$TMPD/home/.claude/history.jsonl")" = h1 ]
}

@test "local logs are merged into the volume, not lost" {
    mkdir -p "$TMPD/vol/claude/projects/-root" "$TMPD/home/.claude/projects/-root"
    echo old > "$TMPD/vol/claude/projects/-root/s1.jsonl"
    echo new > "$TMPD/home/.claude/projects/-root/s2.jsonl"
    echo h1 > "$TMPD/vol/claude/history.jsonl"
    echo h2 > "$TMPD/home/.claude/history.jsonl"
    _run
    [ -L "$TMPD/home/.claude/projects" ]
    [ "$(cat "$TMPD/vol/claude/projects/-root/s1.jsonl")" = old ]
    [ "$(cat "$TMPD/vol/claude/projects/-root/s2.jsonl")" = new ]
    [ "$(cat "$TMPD/vol/claude/history.jsonl")" = "$(printf 'h1\nh2')" ]
}

@test "re-running is a no-op" {
    _run
    echo x > "$TMPD/home/.claude/projects/s.jsonl"
    _run
    [ "$(readlink "$TMPD/home/.claude/projects")" = "$TMPD/vol/claude/projects" ]
    [ "$(cat "$TMPD/vol/claude/projects/s.jsonl")" = x ]
}

@test "a symlink pointing elsewhere is left alone" {
    mkdir -p "$TMPD/other"
    ln -s "$TMPD/other" "$TMPD/home/.claude/projects"
    _run
    [ "$(readlink "$TMPD/home/.claude/projects")" = "$TMPD/other" ]
}

@test "fresh boot: links antigravity-cli and aoe profiles to the volume" {
    _run
    [ "$(readlink "$TMPD/home/.gemini/antigravity-cli")" = "$TMPD/vol/antigravity-cli" ]
    [ "$(readlink "$TMPD/home/.config/agent-of-empires/profiles")" = "$TMPD/vol/aoe/profiles" ]
    [ -d "$TMPD/vol/antigravity-cli" ]
    [ -d "$TMPD/vol/aoe/profiles" ]
}

@test "local antigravity-cli and aoe profiles are merged into the volume" {
    mkdir -p "$TMPD/vol/antigravity-cli/conversations" "$TMPD/home/.gemini/antigravity-cli/conversations"
    echo old > "$TMPD/vol/antigravity-cli/conversations/c1.db"
    echo new > "$TMPD/home/.gemini/antigravity-cli/conversations/c2.db"
    mkdir -p "$TMPD/vol/aoe/profiles/main" "$TMPD/home/.config/agent-of-empires/profiles/other"
    echo s1 > "$TMPD/vol/aoe/profiles/main/sessions.json"
    echo s2 > "$TMPD/home/.config/agent-of-empires/profiles/other/sessions.json"
    _run
    [ -L "$TMPD/home/.gemini/antigravity-cli" ]
    [ "$(cat "$TMPD/vol/antigravity-cli/conversations/c1.db")" = old ]
    [ "$(cat "$TMPD/vol/antigravity-cli/conversations/c2.db")" = new ]
    [ -L "$TMPD/home/.config/agent-of-empires/profiles" ]
    [ "$(cat "$TMPD/vol/aoe/profiles/main/sessions.json")" = s1 ]
    [ "$(cat "$TMPD/vol/aoe/profiles/other/sessions.json")" = s2 ]
}

@test "does not move aoe daemon directory" {
    mkdir -p "$TMPD/home/.config/agent-of-empires/daemon"
    echo keep > "$TMPD/home/.config/agent-of-empires/daemon/lifetime.lock"
    _run
    [ ! -L "$TMPD/home/.config/agent-of-empires" ]
    [ ! -L "$TMPD/home/.config/agent-of-empires/daemon" ]
    [ "$(cat "$TMPD/home/.config/agent-of-empires/daemon/lifetime.lock")" = keep ]
}
