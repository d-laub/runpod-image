#!/usr/bin/env bash
# Run by the base image's /start.sh at boot, before sshd and Jupyter start.
# /start.sh runs under `set -e`, so nothing here may fail the boot.
/usr/local/bin/persist-claude-logs || true
