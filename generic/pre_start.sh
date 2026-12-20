#!/usr/bin/env bash
# Run by the base image's /start.sh at boot, before sshd and Jupyter start.
# /start.sh runs under `set -e`, so nothing here may fail the boot.
/usr/local/bin/slurm-boot start || true
# Keep what /start.sh launches next (sshd, Jupyter) on the shell cores.
(
    source /usr/local/lib/cpu-layout.sh && taskset -cp "$(cpu_shell_cores)" "$PPID"
) || true
/usr/local/bin/persist-claude-logs || true
