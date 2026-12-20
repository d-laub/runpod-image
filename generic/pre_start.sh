#!/usr/bin/env bash
# Run by the base image's /start.sh at boot, before sshd and Jupyter start.
# /start.sh runs under `set -e`, so nothing here may fail the boot.

# Snapshot the container's real CPU list before pinning PID 1 below; after
# that, PID 1's own mask is the shell cores only. Keep an existing snapshot.
(
    [[ -s /run/cpu-allowed-list ]] && exit 0
    allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/1/status)
    [[ -n $allowed ]] && echo "$allowed" > /run/cpu-allowed-list
) || true

/usr/local/bin/slurm-boot start || true
# Keep what /start.sh launches next (sshd, Jupyter) on the shell cores.
(
    source /usr/local/lib/cpu-layout.sh && taskset -cp "$(cpu_shell_cores)" "$PPID"
) || true
/usr/local/bin/persist-claude-logs || true
