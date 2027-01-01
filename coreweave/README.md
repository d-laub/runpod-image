# coreweave — run the images on CoreWeave (CKS)

Kubernetes manifests for running `ghcr.io/d-laub/runpod-image:gpu` on a
CoreWeave node. No separate image: the RunPod base's `/start.sh` is
platform-neutral, so the same image behaves the same on both platforms.

| RunPod                      | CoreWeave                                       |
|-----------------------------|-------------------------------------------------|
| Template secrets            | Secret `runpod-image-secrets` (`envFrom`)       |
| Network volume `/workspace` | PVC `workspace` (`shared-vast`) at `/workspace` |

`/workspace` is for data with no other copy. The DVC cache belongs on the
ephemeral `/root` (the DVC remote is the durable store), and so do project
checkouts, worktrees and pixi envs — see
[`generic/CLAUDE.md`](../generic/CLAUDE.md#large-data-only-when-a-volume-is-attached).

| Web terminal / SSH          | `kubectl exec`, or [SSH](#ssh)                  |
| Ephemeral `/root`           | Ephemeral `/root` (unchanged)                   |

## One-time setup

1. Generate a kubeconfig for the cluster. `cwic cluster auth` prompts
   interactively, so run it in a real terminal:

   ```bash
   cwic cluster auth <cluster>
   ```

   If `kubectl` then reports "no configuration has been provided", the
   generated config has an empty `current-context`. Set it:

   ```bash
   kubectl config use-context "$(kubectl config get-contexts -o name | head -n1)"
   ```

2. Create the Secret from a local env file (never commit it). Keys are the
   same as the RunPod template secrets in [`../generic/README.md`](../generic/README.md),
   plus optional `PUBLIC_KEY` for SSH. All keys are optional.

   ```bash
   kubectl create secret generic runpod-image-secrets --from-env-file=.env.coreweave
   ```

   An env file allows one line per value, so it can't hold several SSH keys:
   set those [separately](#ssh-keys), and again if you ever delete and recreate
   the Secret. Other changes take effect when the pod is recreated.

## Daily use

```bash
kubectl apply -k coreweave/   # PVC, pod-guard ConfigMap, pod
kubectl wait --for=condition=Ready pod/dev --timeout=15m   # first pull is slow
kubectl exec -it dev -- bash
```

New nodes run CoreWeave's HPC verification burn-in first, holding all 8 GPUs,
so the pod stays Pending until it ends (`kubectl get pods -n
cw-hpc-verification` is empty). `ACTIVE false` in `cwic node get` only means
the node is idle (no workloads), not that it is unready.

When done: `kubectl delete pod dev`. `/workspace` persists; `/root` does not,
so push your code first. The reserved node bills whether or not the pod runs.

Slurm runs inside the pod and shares its CPUs and GPUs between your shells
and your jobs. With 32 or more usable cores, shells get the first 8 and no
GPU; jobs get the rest (see `generic/CLAUDE.md`, "Compute: Slurm only"). Look
with `sinfo` (the node and its resources), `squeue` (running and queued jobs)
and `resource-monitor status` (each GPU and the job holding it). Start work with
`srun -c N [--gres=gpu:K] cmd` or `sbatch`; `scancel <jobid>` stops a job.

The pod has `CAP_SYS_PTRACE`, so `py-spy dump --pid <pid>` (and `py-spy top`,
`gdb -p`) work on running processes. Without it the node's
`kernel.yama.ptrace_scope=1` only allows tracing your own child processes,
e.g. `py-spy record -- python train.py`.

The container runs with AppArmor `Unconfined`. containerd's default profile
denies all mounts, even inside an unprivileged user namespace, and that blocks
the Antigravity CLI's terminal sandbox, so `agy` drops from Auto mode to
Default and asks before every command. Check it with
`agy --mode auto -p 'reply ok'`: no `--mode auto is not available` warning
means the sandbox works. Needs Kubernetes 1.30+ for the `appArmorProfile` field.

## Pod guard

The pod is a bare Pod with `restartPolicy: Never`, so anything that kills the
container loses `/root`. Two things can, and Kubernetes limits can't stop them,
because the limits are what do the killing:

- **Disk.** `/root`, `/tmp` and everything else outside `/workspace` live on
  the node's local disk (~7 TiB) with no quota. Below 5% free, the kubelet
  evicts the pod. An `ephemeral-storage` limit would evict it too.
- **Memory.** At the 900Gi limit, the kernel OOM-kills. Kubernetes sets
  `memory.oom.group=1`, so every process dies, PID 1 included.

[`pod-guard.sh`](pod-guard.sh) runs inside the pod and handles both:

- At startup it sets `memory.oom.group=0`, so an OOM kills one process
  instead of the whole pod. It also sets `memory.high` 2% below the limit,
  where the kernel slows allocations down instead of killing anything.
- Every 0.5 s it checks free space on `/` (pauses below 8%, resumes at 15%),
  free space on `/workspace` (5% / 8%), and memory headroom (7% / 12%).
  Memory headroom excludes page cache, because the kernel can free that.
- When a check trips, it SIGSTOPs running jobs (it doesn't kill them) and warns
  every terminal. Shells, sshd, tmux/zellij/aoe, editor servers, Claude Code,
  agy and the Slurm daemons (`slurmctld`, `slurmd`, `slurmstepd`, `slurmscriptd`, `munged`)
  keep running, and so do commands you start after the pause, so you can clean
  up: delete files, or for memory, kill one of the paused jobs the warning
  names. Once the tripped resource recovers, the jobs continue. If it keeps
  falling while paused, the guard pauses again, catching any new jobs.

How you and agents hear about it:

- **Claude Code agents on the pod.** The guard writes `/run/pod-guard/status`
  and, at startup, merges hooks into `/root/.claude/settings.json` that put it
  into every session's context: at session start, on each prompt, after each
  tool call, and always after a failed one. A pause that starts while an
  agent's command is running (or frozen) wakes the agent at once through an
  async `asyncRewake` hook. The hooks go in user settings because accounts
  with remote managed settings ignore `/etc/claude-code`.
- **Antigravity CLI (`agy`) agents.** The same hook script is installed as the
  `pod-guard` entry in `~/.gemini/config/hooks.json`. It injects the status as
  a system message at session start and before each model call (so also after
  each tool call), once per event per conversation, and again after a failed
  tool call. agy hooks are synchronous, so unlike Claude Code nothing wakes an
  agy agent while its command is frozen; it hears once the command returns.
- **Terminals.** Only terminals sitting at a shell prompt get the message, so
  full-screen apps like Claude Code's TUI aren't drawn over.

`/dev/shm` is sized to the memory limit. It counts against memory, and it
fills at 25 GiB/s, faster than any polling could catch a smaller tmpfs.

- See what it did: `kubectl logs dev | grep pod-guard`
- Distributed jobs: NCCL collectives can time out when they resume after a
  long pause.
- Not covered: CoreWeave draining or rebooting the node (maintenance, GPU
  faults). Push code; keep checkpoints (which have no other copy) on
  `/workspace`, but not the DVC cache or a checkout — those come back from the
  DVC remote and from git.

## Can't reach the pod

`kubectl exec`, `logs` and `port-forward` all go through CoreWeave's
`konnectivity-agent`. When it breaks they fail with `proxy error from
konnectivity-server ... 503`, while the pod keeps running.

1. Check the pod: `kubectl get pod dev`. `Running` with 0 restarts means it did
   not crash. **Don't recreate it**, that wipes `/root`.
2. Get in with direct SSH: `ssh coreweave-dev` (set up [below](#ssh)). If it
   times out, your IP probably changed: re-run `coreweave/ssh-access.sh`.
3. Check the agent: `kubectl get pods -n kube-system | grep konnectivity`. On a
   one-node cluster one of the two replicas is always `Pending`, because both
   need the same host ports. If none is `1/1` for 15 minutes, contact CoreWeave
   support.
4. See what the node was doing: `/workspace/pod-load/<UTC date>.log`, written
   every 30 s by [`load-recorder.sh`](load-recorder.sh). A high `blocked=` count
   on `xfs_*`, `do_rmdir` or `__flush_work` means many processes are waiting on
   the local filesystem, even if `io=` is near 0.

## SSH

Needs `PUBLIC_KEY` in the Secret; `/start.sh` then starts `sshd`.

### SSH keys

Use a P-384 key (`ssh-keygen -t ecdsa -b 384`). NIST deprecated Ed25519 and
P-256 on 2026-12-30 and disallows them for new signatures after 2027.
Post-quantum keys (`ssh-mldsa44-ed25519`) need OpenSSH 10.6 or later; the image
has Ubuntu 24.04's 9.6.

`PUBLIC_KEY` holds every allowed key, one per line. To add or remove one, put
the full list in a file and replace the value; other Secret values are kept:

```bash
cat ~/.ssh/id_ecdsa_p384.pub > keys.pub   # append any others with >>
kubectl patch secret runpod-image-secrets --type merge \
    -p "$(jq -n --rawfile k keys.pub '{stringData: {PUBLIC_KEY: $k}}')"
```

The pod reads it only at startup. For a running pod, also edit
`/root/.ssh/authorized_keys`, and test the new key before removing the old one.

### Direct (works while the tunnel is down)

```bash
coreweave/ssh-access.sh   # allows your current public IP, prints the ~/.ssh/config entry
```

This creates a public LoadBalancer ([`ssh-service.yaml`](ssh-service.yaml))
that accepts connections from that one IP. Re-run it when your IP changes, or
after recreating the pod (new host key). The address stays the same until you
delete the Service, and it bills until then: `kubectl delete svc dev-ssh`.

Keep the IP limit at least until the image can use post-quantum keys. It is a
second barrier if a key type turns out to be weak.

### Over port-forward (no public IP, needs the tunnel)

```bash
kubectl port-forward pod/dev 2222:22
ssh -p 2222 root@localhost
```

`~/.ssh/config` entry for editors:

```
Host coreweave-dev-forward
    HostName localhost
    Port 2222
    User root
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
```

Host-key checking is off because every new pod generates fresh host keys
behind the same `localhost:2222`.
