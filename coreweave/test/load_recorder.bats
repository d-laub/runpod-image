#!/usr/bin/env bats

# Runs the recorder against a fake /proc (_LOAD_RECORDER_PROC).

SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/load-recorder.sh"

setup() {
    TMPD="$(mktemp -d)"
    P="$TMPD/proc"
    mkdir -p "$P/pressure"
    echo "99.28 91.96 100.42 7/900 1234" >"$P/loadavg"
    for r in cpu io memory; do
        printf 'some avg10=9.00 avg60=1.50 avg300=9.00 total=9\nfull avg10=9.00 avg60=0.25 avg300=9.00 total=9\n' >"$P/pressure/$r"
    done
}

teardown() {
    [[ -n ${REC:-} ]] && kill "$REC" 2>/dev/null
    rm -rf "$TMPD"
}

# fake_proc PID COMM STATE WCHAN
fake_proc() {
    mkdir "$P/$1"
    echo "$1 ($2) $3 1 1 1 0" >"$P/$1/stat"
    printf '%s' "$4" >"$P/$1/wchan"
}

record() {
    LOAD_RECORDER_DIR="$TMPD/out" LOAD_RECORDER_INTERVAL=0.1 _LOAD_RECORDER_PROC="$P" \
        bash "$SCRIPT" >"$TMPD/log" 2>&1 3>&- &
    REC=$!
    for _ in $(seq 50); do
        LINE=$(head -n1 "$TMPD"/out/"$(date -u +%F)".log 2>/dev/null) && [[ -n $LINE ]] && return 0
        sleep 0.1
    done
    cat "$TMPD/log" >&2
    return 1
}

@test "nothing blocked: load and avg60 pressure only" {
    fake_proc 10 bash S do_wait
    record
    [[ $LINE == *"Z load=99.28 cpu=1.50 io=1.50/0.25 mem=1.50/0.25 blocked=0" ]]
}

@test "blocked processes are counted and grouped, most common first" {
    fake_proc 10 pytest D do_rmdir
    fake_proc 11 git D xfs_buf_lock
    fake_proc 12 git D xfs_buf_lock
    fake_proc 13 "a (b) c" D x
    fake_proc 14 bash S do_wait
    record
    [[ $LINE == *"blocked=4 git:xfs_buf_lock=2 a_(b)_c:x=1 pytest:do_rmdir=1" ]]
}

@test "deletes only its own old logs" {
    mkdir "$TMPD/out"
    touch -d '20 days ago' "$TMPD/out/2020-01-01.log" "$TMPD/out/notes.log"
    touch -d '3 days ago' "$TMPD/out/2020-01-02.log"
    record
    [ ! -e "$TMPD/out/2020-01-01.log" ]
    [ -e "$TMPD/out/2020-01-02.log" ]
    [ -e "$TMPD/out/notes.log" ]
}
