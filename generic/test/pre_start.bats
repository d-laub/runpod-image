#!/usr/bin/env bats

DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

setup() {
    TMPD="$(mktemp -d)"
    mkdir -p "$TMPD/bin"
    printf 'Name:\tinit\nCpus_allowed_list:\t0-63\n' > "$TMPD/proc1"
    echo "max 100000" > "$TMPD/cpu.max"
    : > "$TMPD/calls"
    local c
    for c in slurm-boot persist-claude-logs; do
        printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$TMPD" > "$TMPD/bin/$c"
    done
    printf '#!/bin/sh\necho "taskset $*" >> "%s/calls"\n' "$TMPD" > "$TMPD/bin/taskset"
    chmod +x "$TMPD"/bin/*
}

teardown() {
    rm -rf "$TMPD"
}

# Runs pre_start.sh as a child of a bash that records its PID in $TMPD/ppid
# (the trailing `:` stops bash exec-ing the last command).
_pre_start() {
    env -i PATH="$TMPD/bin:/usr/bin:/bin" \
        _PRE_START_SNAPSHOT="$TMPD/snapshot" _PRE_START_PROC1="$TMPD/proc1" \
        _PRE_START_BIN="$TMPD/bin" _CPU_LAYOUT_LIB="$DIR/cpu-layout.sh" \
        _CPU_SNAPSHOT="$TMPD/snapshot" _CPU_STATUS=/nonexistent _CPU_SYSFS=/nonexistent \
        _CGROUP_V2_CPU_MAX="$TMPD/cpu.max" \
        _CGROUP_V1_QUOTA=/nonexistent _CGROUP_V1_PERIOD=/nonexistent \
        bash -c 'echo $$ > "'"$TMPD"'/ppid"; bash "'"$DIR"'/pre_start.sh"; :'
}

@test "order: snapshot, then slurm-boot start, then pin of PPID, then persist" {
    run _pre_start
    [ "$status" -eq 0 ]
    [ "$(cat "$TMPD/snapshot")" = "0-63" ]
    [ "$(cat "$TMPD/calls")" = "slurm-boot start
taskset -cp 0-7 $(cat "$TMPD/ppid")
persist-claude-logs " ]
}

@test "snapshot exists before slurm-boot runs" {
    printf '#!/bin/sh\ncat "%s/snapshot" >> "%s/calls"\n' "$TMPD" "$TMPD" > "$TMPD/bin/slurm-boot"
    run _pre_start
    [ "$(head -n1 "$TMPD/calls")" = "0-63" ]
}

@test "an existing non-empty snapshot is kept" {
    echo "1-28,32-63" > "$TMPD/snapshot"
    run _pre_start
    [ "$(cat "$TMPD/snapshot")" = "1-28,32-63" ]
}

@test "a failing slurm-boot does not stop the pin or fail the script" {
    printf '#!/bin/sh\necho "slurm-boot $*" >> "%s/calls"\nexit 1\n' "$TMPD" > "$TMPD/bin/slurm-boot"
    run _pre_start
    [ "$status" -eq 0 ]
    grep -qx "taskset -cp 0-7 $(cat "$TMPD/ppid")" "$TMPD/calls"
    grep -qx 'persist-claude-logs ' "$TMPD/calls"
}
