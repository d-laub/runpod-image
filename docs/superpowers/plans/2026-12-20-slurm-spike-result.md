# Slurm spike result (single-node, sparse cpuset)

Date 2026-12-20. Slurm 23.11.4 (Ubuntu 24.04 apt `slurm-wlm`), aarch64 Docker Desktop,
`docker run --cpuset-cpus=1-3,5-7,9-12` (10 allowed cores, 14 on the VM, shell cores = 1,2,
job cores = 3,5,6,7,9,10,11,12). Container: root, no systemd, `/sys/fs/cgroup` mounted
read-only (cgroup2). Verdict: **works**, with the key choices below.

## Findings that shape the design

1. **Abstract Slurm CPU IDs equal machine IDs (identity map).** With `config_overrides` and
   `CPUs=N`, abstract ID i is machine CPU i. `CPUs=10` on this cpuset gave `srun -c 4` ->
   `Cpus_allowed_list: 1-3` (abstract 0-3 intersected with the cpuset), which is wrong.
   So `CPUs` must be **max allowed machine ID + 1** (13 here; on the pod, 128), and every
   machine ID that is not a job core (outside the allowed list, plus shell cores) goes in
   `CpuSpecList`. Slurm then never allocates them. `CPUs` smaller than slurmd's detected
   count is accepted under `config_overrides` (tested 13 and 14 vs detected 14); it logs
   "Node configuration differs from hardware" and carries on. `CPUs` need not equal the
   detected count, but must be >= max allowed ID + 1.
2. `slurmd -C` ignores the cpuset: reports `CPUs=14 ... CoresPerSocket=14` (host VM count),
   not 10. Do not derive config from it.
3. **slurmd refuses to start with the default cgroup plugin when cgroup is read-only / no
   systemd** (`cgroup/v2` init fails: dbus / cannot create `system.slice/..._slurmstepd.scope`;
   `IgnoreSystemd=yes` still fails with "No such file"; `CgroupPlugin=disabled` does not exist
   in 23.11). Workaround that works: `/etc/slurm/cgroup.conf` containing
   `CgroupPlugin=cgroup/v1`. slurmd starts, nothing is enforced via cgroups, no mount needed.
   (Untested on the real pod; it is the same read-only cgroup2 situation, so expect it to work,
   but Task 2/3 should verify on the pod.)
4. **Default binding works with `TaskPlugin=task/affinity` and `TaskPluginParam=None`** (no
   `--cpu-bind` needed): `srun -c 4` -> `Cpus_allowed_list: 3,5-7`. Two concurrent `-c 4`
   jobs got `3,5-7` and `9-12` (disjoint). A third needing cores waits; `--immediate` errors
   as expected. `srun -c 9` (more than the 8 job cores) is rejected immediately
   ("Requested node configuration is not available") rather than pending; a feasible request
   that doesn't currently fit stays PENDING.
5. `sinfo -o %c` / `%C` show **13 (CPUs=N total)**, not the job-core count. The job-core count
   is `CPUEfctv=8` in `scontrol show node` (and `CoreSpecCount=5`, `CPUSpecList=0-2,4,8`).
   Spec text "sinfo shows the job-core count" cannot hold exactly; use `sinfo -o '%n %c %C'`
   plus `scontrol show node` (or `sinfo -N -o '%N %Z'`-style custom parsing) in tests, or
   print CPUEfctv.
6. **TaskProlog**: lines `export X=Y` on stdout reach the task env (`SPIKE=4 OMP=4`, from
   `SLURM_CPUS_ON_NODE`). Lines starting `print ` are echoed into the task's stdout (the
   spike's `print hello-from-prolog` showed up before every srun output), so the real
   prolog must not emit `print`. Plain unprefixed stdout is ignored.
7. **GRES without real GPUs is cheap**: `GresTypes=gpu`, node `Gres=gpu:2`, `gres.conf`
   with `Name=gpu File=/dev/null` and `Name=gpu File=/dev/zero` (two real char devices; one
   file per GPU, count must match or the node goes `inval`). `srun --gres=gpu:1` set
   `CUDA_VISIBLE_DEVICES=0`; `gpu:2` set `0,1` (also `GPU_DEVICE_ORDINAL`, `SLURM_STEP_GPUS`).
   With real GPUs use `/dev/nvidiaM` per GPU in `nvidia-smi` index order. Note the values are
   the Slurm GPU index (0..G-1 in gres.conf order), which equals the minor only when the
   order matches.

## Working config (template for Task 2)

Substitute: `H=$(hostname)`, `MAXID1` = highest allowed machine ID + 1, `SPEC` = every ID in
`0..MAXID1-1` that is not a job core (disallowed IDs + shell cores), as a comma list.

`/etc/slurm/slurm.conf`
```
ClusterName=dev
SlurmctldHost=$H
AuthType=auth/munge
SlurmUser=root
SlurmdUser=root
StateSaveLocation=/var/spool/slurm/ctld
SlurmdSpoolDir=/var/spool/slurm/d
SlurmctldLogFile=/var/log/slurm/slurmctld.log
SlurmdLogFile=/var/log/slurm/slurmd.log
SlurmctldPidFile=/run/slurmctld.pid
SlurmdPidFile=/run/slurmd.pid
SelectType=select/cons_tres
SelectTypeParameters=CR_Core
ProctrackType=proctrack/linuxproc
TaskPlugin=task/affinity
TaskPluginParam=None
SlurmdParameters=config_overrides
TaskProlog=/etc/slurm/taskprolog.sh
GresTypes=gpu
NodeName=$H CPUs=$MAXID1 CpuSpecList=$SPEC Gres=gpu:$G State=UNKNOWN
PartitionName=main Nodes=$H Default=YES MaxTime=INFINITE State=UP
```
(Omit `GresTypes` and `Gres=` when G=0. The spike used no RealMemory; add `RealMemory` if
memory gets reported oddly: `scontrol show node` showed `RealMemory=1`, harmless since
memory is not scheduled.)

`/etc/slurm/cgroup.conf`: `CgroupPlugin=cgroup/v1`

`/etc/slurm/gres.conf` (spike): one `Name=gpu File=<dev>` line per GPU.

## Daemon start commands (as root, no systemd)

```
mkdir -p /var/spool/slurm/ctld /var/spool/slurm/d /var/log/slurm /run/munge
[ -f /etc/munge/munge.key ] || dd if=/dev/urandom of=/etc/munge/munge.key bs=1 count=1024
chown munge:munge /etc/munge/munge.key /run/munge; chmod 400 /etc/munge/munge.key
su -s /bin/sh munge -c munged
slurmctld
slurmd
```
Order: munged, slurmctld, slurmd; sleep ~3s before `sinfo` (node shows `unk` then `idle`).
Restarting during the spike required `pkill -9 slurmd slurmctld slurmscriptd slurmstepd` and a
2s wait, otherwise slurmctld failed with "Address already in use" (stale `slurmscriptd`).
Clear `/var/spool/slurm/ctld/*` on boot (ephemeral anyway).

## Auth

munge works (installed by apt, key generated at boot, `munged` run by the `munge` user).
`auth/slurm` was not tried; munge is the sure path.

## Noise to expect (harmless)

`error: MPI: Cannot create context for mpi/pmix_v5` and "can not load PMIx library" in
slurmd.log; set `MpiDefault=none` in slurm.conf to try to quiet it (not tested).
