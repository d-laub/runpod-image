#!/usr/bin/env bash
# Keeps Claude Code chat logs on the /workspace volume so they outlive the pod.
#
# /root is ephemeral, so ~/.claude/projects (session transcripts, auto-memory)
# and ~/.claude/history.jsonl (prompt history) would vanish on every restart.
# When a volume is mounted at /workspace, this moves them to /workspace/claude/
# and symlinks them back. Run at boot from /pre_start.sh, before any Claude
# session starts; safe to re-run (a correct symlink is left alone).
#
# Anything already in ~/.claude is merged in first: a directory with
# `rsync --update` (the newer copy of a transcript wins), history.jsonl by
# appending. With no volume mounted it does nothing.
#
# Test hooks: _PCL_VOLUME (default /workspace), _PCL_ASSUME_MOUNTED=1 skips
# the mountpoint check.
set -u

vol=${_PCL_VOLUME:-/workspace}
src_root=$HOME/.claude
dest_root=$vol/claude

if [[ ${_PCL_ASSUME_MOUNTED:-0} != 1 ]] && ! mountpoint -q "$vol" 2>/dev/null; then
    exit 0
fi

mkdir -p "$src_root" "$dest_root" || exit 0

for name in projects history.jsonl; do
    src=$src_root/$name
    dest=$dest_root/$name

    if [[ -L $src ]]; then
        [[ $(readlink "$src") == "$dest" ]] && continue
        echo "persist-claude-logs: $src links elsewhere ($(readlink "$src")); leaving it" >&2
        continue
    fi

    if [[ -d $src ]]; then
        mkdir -p "$dest" && rsync -a --update "$src/" "$dest/" && rm -rf "$src" || continue
    elif [[ -f $src ]]; then
        cat "$src" >> "$dest" && rm -f "$src" || continue
    fi

    [[ $name == *.jsonl ]] && touch "$dest" || mkdir -p "$dest"
    ln -sfn "$dest" "$src"
done
exit 0
