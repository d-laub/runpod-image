# Appended to /root/.bashrc at build time. Runs on every interactive shell.
# /root is ephemeral, so the secret/git wiring below re-applies on each boot.

# Load RunPod-injected env vars (rp_environment exports the template secrets).
# The base image's /start.sh dumps the WHOLE container env there, PATH included,
# so restore PATH afterwards: the bare container PATH would otherwise drop the
# ~/.local/bin (claude) and other entries .bashrc added above.
# _RP_ENVIRONMENT overrides the path for testing.
# /start.sh appends a bare, PATH-clobbering `source /etc/rp_environment` on boot
# unless .bashrc already contains that text; the next line is it, as a marker.
# source /etc/rp_environment
if [[ -f ${_RP_ENVIRONMENT:=/etc/rp_environment} ]]; then
    _path=$PATH
    source "$_RP_ENVIRONMENT"
    PATH=$_path
    unset _path
fi
unset _RP_ENVIRONMENT

# Configure git over HTTPS using gh-resolved GITHUB_TOKEN
if command -v gh >/dev/null 2>&1 && [[ -n ${GITHUB_TOKEN:-} ]]; then
    gh auth setup-git 2>/dev/null || true
fi

# Private-repo skills are kept out of the public image (see setup_bash.sh).
# Install them once per boot, in the background, via the git auth wired above.
# The lock dir makes this run once even with many shells; the log records it.
# `command mkdir` bypasses dlaub-togo's `alias mkdir='mkdir -pv'` (aliases
# expand in .bashrc), whose -p never fails and would defeat the lock; `>|`
# writes the log despite its noclobber.
_deferred_skills=${HOME}/.local/share/runpod-image/deferred-skills.sh
if [[ -s $_deferred_skills && -n ${GITHUB_TOKEN:-} ]] && command mkdir "${_deferred_skills%.sh}.lock" 2>/dev/null; then
    (bash "$_deferred_skills" >|"${_deferred_skills%.sh}.log" 2>&1 &)
fi
unset _deferred_skills

# Runtime git identity: prefer GIT_USER_* secrets, fall back to gh-resolved
_set_git_identity() {
    local name="${GIT_USER_NAME:-}"
    local email="${GIT_USER_EMAIL:-}"
    if [[ -z $name || -z $email ]] && command -v gh >/dev/null 2>&1 && [[ -n ${GITHUB_TOKEN:-} ]]; then
        name="${name:-$(gh api user --jq .name 2>/dev/null || true)}"
        email="${email:-$(gh api user --jq .email 2>/dev/null || true)}"
    fi
    [[ -n $name ]]  && git config --global user.name  "$name"
    [[ -n $email ]] && git config --global user.email "$email"
}
_set_git_identity

# Configure rclone r2-scratch remote (idempotent — skip if config already exists)
if [[ -n ${R2_SCRATCH_ACCESS:-} && -n ${R2_SCRATCH_SECRET:-} && -n ${R2_ENDPOINT:-} && ! -f ${HOME}/.config/rclone/rclone.conf ]]; then
    rclone config create r2-scratch s3 \
        provider=Cloudflare \
        access_key_id="$R2_SCRATCH_ACCESS" \
        secret_access_key="$R2_SCRATCH_SECRET" \
        endpoint="$R2_ENDPOINT" \
        acl=private >/dev/null
fi

# Configure AWS profiles: r2-scratch (named) + default (for boto / dvc s3:// remotes)
if [[ -n ${R2_SCRATCH_ACCESS:-} && -n ${R2_SCRATCH_SECRET:-} && ! -f ${HOME}/.aws/credentials ]]; then
    aws configure set aws_access_key_id     "$R2_SCRATCH_ACCESS" --profile r2-scratch
    aws configure set aws_secret_access_key "$R2_SCRATCH_SECRET" --profile r2-scratch
    aws configure set region auto                                 --profile r2-scratch
    # default profile so tools that read default work without project config changes
    aws configure set aws_access_key_id     "$R2_SCRATCH_ACCESS"
    aws configure set aws_secret_access_key "$R2_SCRATCH_SECRET"
    aws configure set region auto
fi

# wandb (creates ~/.netrc on first login)
if [[ -n ${WANDB_API_KEY:-} && ! -f ${HOME}/.netrc ]] && command -v wandb >/dev/null 2>&1; then
    wandb login --relogin "$WANDB_API_KEY" >/dev/null 2>&1 || true
fi

# Enforce cgroup CPU quota via affinity mask + thread-count env vars.
# Covers interactive non-login shells; login shells get it via /etc/profile.d/.
# shellcheck source=/etc/profile.d/cgroup-threads.sh
source /etc/profile.d/cgroup-threads.sh

# A disconnected `kubectl exec -- bash` never gets SIGHUP (kubelet keeps the pty
# open), so its shell and zellij client linger as stale clients forever. Only
# one terminal is ever live, so a new exec login (parent PID 0, outside the
# container's pid namespace) reaps the older ones. Never runs in zellij panes.
if [[ $- == *i* && $PPID == 0 && -z ${ZELLIJ:-} && -x /usr/local/bin/reap-stale-exec ]]; then
    /usr/local/bin/reap-stale-exec "$$"
fi

# One resource-monitor per pod (it exits at once if one runs): it tells agents
# whose Slurm job holds an idle or underused GPU, idle or underused cores, or
# memory it outgrew or barely uses. Pods with Slurm only, CPU-only pods too:
# without nvidia-smi it samples no GPUs and judges cores and memory.
if [[ $- == *i* ]] && command -v scontrol >/dev/null 2>&1 && [[ -x /usr/local/bin/resource-monitor ]]; then
    (/usr/local/bin/resource-monitor start >/dev/null 2>&1 &)
fi
