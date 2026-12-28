#!/usr/bin/env bash
# load-recorder: log load to /workspace so an incident leaves evidence that
# survives the pod. One line per sample:
#
#   <UTC time> load=<1m> cpu=<some> io=<some>/<full> mem=<some>/<full> blocked=<n> [<comm>:<wchan>=<n> ...]
#
# cpu/io/mem are the node's pressure stall percentages (PSI avg60). blocked
# counts the pod's processes in uninterruptible sleep, then the 5 most common
# places they wait. On 2026-12-28 the konnectivity tunnel broke while pytest and
# `git worktree remove` runs queued on XFS locks: io pressure read ~0, and only
# the blocked processes showed it.
#
# Separate from pod-guard so that a hung /workspace can't block the guard.
#
#   LOAD_RECORDER_DIR (/workspace/pod-load)  one file per UTC day
#   LOAD_RECORDER_INTERVAL (30)              seconds between samples
#   LOAD_RECORDER_KEEP_DAYS (14)             older files are deleted
#
# Test hook: _LOAD_RECORDER_PROC (default /proc).
set -uo pipefail

dir=${LOAD_RECORDER_DIR:-/workspace/pod-load}
interval=${LOAD_RECORDER_INTERVAL:-30}
keep_days=${LOAD_RECORDER_KEEP_DAYS:-14}
proc=${_LOAD_RECORDER_PROC:-/proc}

# avg60 of line $2 (some|full) of pressure file $1.
psi() { sed -n "s/^$2 .*avg60=\([0-9.]*\).*/\1/p" "$proc/pressure/$1" 2>/dev/null; }

# "<comm>:<wchan>" of each process in uninterruptible sleep. Reads only stat
# and wchan: cmdline can itself block on a stuck process.
blocked() {
    local d stat comm rest wchan
    for d in "$proc"/[0-9]*; do
        { stat=$(<"$d/stat"); } 2>/dev/null || continue
        rest=${stat##*) }
        [[ $rest == D* ]] || continue
        comm=${stat#*(} comm=${comm%)*}
        { wchan=$(<"$d/wchan"); } 2>/dev/null || wchan='?'
        echo "${comm// /_}:$wchan"
    done
}

sample() {
    local load list n=0 top=
    read -r load _ <"$proc/loadavg"
    list=$(blocked)
    if [[ -n $list ]]; then
        n=$(wc -l <<<"$list")
        top=$(sort <<<"$list" | uniq -c | sort -k1,1nr -k2 | awk 'NR <= 5 {printf " %s=%d", $2, $1}')
    fi
    echo "$(date -u +%FT%TZ) load=$load cpu=$(psi cpu some) io=$(psi io some)/$(psi io full) mem=$(psi memory some)/$(psi memory full) blocked=$((n))$top"
}

while :; do
    file=$dir/$(date -u +%F).log
    if [[ ! -e $file ]]; then
        mkdir -p "$dir"
        find "$dir" -maxdepth 1 -name '????-??-??.log' -mtime +"$keep_days" -delete
    fi
    sample >>"$file"
    sleep "$interval"
done
