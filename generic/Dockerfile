# Project-agnostic RunPod dev image: dlaub-togo shell + pixi globals +
# Claude tooling + RunPod secret wiring. Does NOT clone any repo or fetch any
# data — bring your own.
#
# HOME stays /root (the container filesystem) — ephemeral and wiped on pod
# stop/redeploy. Nothing is persisted on a network volume: code is git-tracked
# and pulled from GitHub, caches are baked into the image, and only large data
# (if a project needs it) belongs on an attached volume via an explicit
# symlink. /root/.claude/CLAUDE.md documents this pattern for pod work.
#
# Build args:
#   BASE_IMAGE     — runpod/base GPU (default) or CPU.
#   DLAUB_TOGO_REF — upstream d-laub/dlaub-togo commit (or branch) to install.
#                    CI pins a resolved SHA so an upstream change busts that
#                    layer's cache; local builds default to the `main` tip.
#   OPENSSH_VERSION — oldest OpenSSH package version to accept. CI passes
#                    Ubuntu's current one, so a security update busts that
#                    layer's cache; local builds take whatever apt offers.

ARG BASE_IMAGE=runpod/base:1.0.3-cuda1281-ubuntu2404
FROM ${BASE_IMAGE}

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        liblua5.1-0 \
        munge \
        rsync \
        slurm-wlm \
    && rm -f /etc/munge/munge.key \
    && rm -rf /var/lib/apt/lists/*

# Build-time: install dlaub-togo shell + pixi globals + Claude tooling into
# /root. setup_bash.sh is a thin wrapper that clones upstream dlaub-togo and
# runs its setup_bash.sh after a minimal overlay.
ARG DLAUB_TOGO_REF=main
COPY setup_bash.sh /tmp/setup_bash.sh
# gh_token (optional): a GitHub token, used only to pin agent-of-empires; see setup_bash.sh.
RUN --mount=type=secret,id=gh_token DLAUB_TOGO_REF="${DLAUB_TOGO_REF}" bash /tmp/setup_bash.sh \
    && rm /tmp/setup_bash.sh

# Sets CPU affinity + thread-count env vars (core split from cpu-layout.sh) on every login shell
# and job runner entry point that uses bash -l / bash --login.
COPY cpu-layout.sh /usr/local/lib/cpu-layout.sh
COPY cgroup-threads.sh /etc/profile.d/cgroup-threads.sh

# Kills shells/zellij clients left by disconnected `kubectl exec` sessions;
# run from .bashrc on each new exec login (see extend-bashrc.sh).
COPY reap-stale-exec.sh /usr/local/bin/reap-stale-exec
RUN chmod 0755 /usr/local/bin/reap-stale-exec

# Single-node Slurm, started at boot by pre_start.sh. The prolog sets thread
# counts to each job's CPU count. The munge key is generated per pod at boot
# (the apt package's key would be shared by every pod from this image).
COPY slurm-boot.sh /usr/local/bin/slurm-boot
COPY slurm-task-prolog.sh /usr/local/lib/slurm-task-prolog.sh
RUN chmod 0755 /usr/local/bin/slurm-boot /usr/local/lib/slurm-task-prolog.sh

# Claude chat logs (~/.claude/projects, history.jsonl) move to /workspace/claude
# and are symlinked back at every boot, when a volume is mounted there.
# /start.sh runs /pre_start.sh before sshd/Jupyter, so before any session.
COPY persist-claude-logs.sh /usr/local/bin/persist-claude-logs
COPY pre_start.sh /pre_start.sh
RUN chmod 0755 /usr/local/bin/persist-claude-logs /pre_start.sh

# Append runtime secret/git glue to /root/.bashrc.
COPY extend-bashrc.sh /tmp/extend-bashrc.sh
RUN cat /tmp/extend-bashrc.sh >> /root/.bashrc && rm /tmp/extend-bashrc.sh

# Global Claude instructions describing the ephemeral-/root, git-for-code,
# volume-only-for-data filesystem pattern, so pod work follows it.
COPY CLAUDE.md /root/.claude/CLAUDE.md

# Tells the Claude Code session that owns a Slurm job when the GPU it holds sits
# idle or underused, or when a process uses a GPU that no job holds. Started from
# .bashrc (extend-bashrc.sh); the hook lives next to the daemon, which installs it.
COPY resource-monitor.py resource-monitor-hook.sh /opt/resource-monitor/
RUN chmod 0755 /opt/resource-monitor/resource-monitor.py \
    && ln -s /opt/resource-monitor/resource-monitor.py /usr/local/bin/resource-monitor

# Agent skill for Slurm usage, installed for Claude Code, agy and opencode. Done
# after setup_bash.sh so dlaub-togo's setup cannot remove it.
COPY skills/slurm /opt/skills/slurm
RUN for d in /root/.claude/skills /root/.gemini/config/skills /root/.config/opencode/skills; do \
        mkdir -p "$d/slurm" && cp -r /opt/skills/slurm/. "$d/slurm/"; \
    done

# SSH pubkey auth needs no special handling: HOME is the default /root, so
# RunPod's setup_ssh writes $PUBLIC_KEY (one key per line) to /root/.ssh/
# authorized_keys on the container fs, where perms satisfy sshd's StrictModes.
#
# Key-only login and Ubuntu's latest OpenSSH fixes (the base image lags). Late,
# so an OpenSSH update rebuilds little. The package's install script generates
# host keys; they must not ship, or every pod would share keys anyone can pull.
# /start.sh generates them per pod when missing.
COPY sshd-key-only.conf /etc/ssh/sshd_config.d/00-key-only.conf
ARG OPENSSH_VERSION=
RUN apt-get update \
    && apt-get install -y --no-install-recommends -o Dpkg::Options::=--force-confold \
        openssh-client openssh-server \
    && rm -rf /var/lib/apt/lists/* \
    && for p in openssh-client openssh-server; do \
        dpkg --compare-versions "$(dpkg-query -Wf '${Version}' "$p")" ge "${OPENSSH_VERSION:-0}" || exit 1; \
    done \
    && ssh-keygen -A && mkdir -p /run/sshd && sshd -T > /tmp/sshd.txt \
    && for s in 'passwordauthentication no' 'kbdinteractiveauthentication no' \
        'permitrootlogin without-password' 'pubkeyauthentication yes'; do \
        grep -qx "$s" /tmp/sshd.txt || { echo "sshd: expected '$s'" >&2; exit 1; }; \
    done \
    && rm -f /tmp/sshd.txt /etc/ssh/ssh_host_*

ENV PATH=/root/.pixi/bin:/root/.cargo/bin:${PATH}

WORKDIR /root
