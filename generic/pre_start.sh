#!/usr/bin/env bash
# Run by the base image's /start.sh at boot, before sshd and Jupyter start.
# /start.sh runs under `set -e`, so nothing here may fail the boot.
#
# Test overrides: _PRE_START_SNAPSHOT, _PRE_START_PROC1, _PRE_START_BIN,
# _CPU_LAYOUT_LIB (plus cpu-layout.sh's own).
snapshot=${_PRE_START_SNAPSHOT:-/run/cpu-allowed-list}
bin=${_PRE_START_BIN:-/usr/local/bin}

# Snapshot the container's real CPU list before pinning PID 1 below; after
# that, PID 1's own mask is the shell cores only. Keep an existing snapshot.
(
    [[ -s $snapshot ]] && exit 0
    allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' "${_PRE_START_PROC1:-/proc/1/status}")
    [[ -n $allowed ]] && echo "$allowed" > "$snapshot"
) || true

"$bin/slurm-boot" start || true
# Keep what /start.sh launches next (sshd, Jupyter) on the shell cores.
(
    source "${_CPU_LAYOUT_LIB:-/usr/local/lib/cpu-layout.sh}" && taskset -cp "$(cpu_shell_cores)" "$PPID"
) || true
"$bin/persist-claude-logs" || true
