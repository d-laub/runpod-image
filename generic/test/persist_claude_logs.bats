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
