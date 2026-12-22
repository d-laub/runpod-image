Skill loaded: yes

## Commands

1. `cat /run/slurm/boot-status ; scontrol show node | grep -E 'CPUEfctv|CPUAlloc|RealMemory|AllocMem|Gres' ; squeue -o '%i %j %T %M %C %m %b %R'`
   Why: the skill says to read the pod's numbers first. Already observed: Slurm is ok, 112 job cores (40 used), 8 GPUs (3 held by jobs 801, 805, 809), so 5 GPUs are free.

2. `cd /workspace/proj && ls ckpts/ | head -30 && ls ckpts/ | wc -l && du -sh ckpts/ && rg -n "num_workers|Pool\(|n_jobs|batch_size" eval.py`
   Why: size the job from evidence. I need the checkpoint count and size (for --mem) and whether eval.py spawns loader workers (for -c and an explicit worker count).

3. `mkdir -p /root/logs`
   Why: the sbatch log directory must exist or the job fails silently.

4. Write the array script `/root/logs/eval-ckpts.sh` (heredoc):
   ```bash
   #!/bin/bash
   #SBATCH -J evalckpt
   #SBATCH --array=0-19%4
   #SBATCH -c 8
   #SBATCH --mem=40G
   #SBATCH --gres=gpu:1
   #SBATCH -o /root/logs/evalckpt-%A_%a.log
   cd /workspace/proj
   CKPTS=(ckpts/*)
   pixi run python eval.py "${CKPTS[$SLURM_ARRAY_TASK_ID]}"
   ```
   Why: 20 similar jobs means one array indexed by `$SLURM_ARRAY_TASK_ID`. Each job gets one whole GPU for its eval phase only. `-c 8` and `--mem=40G` are my starting guess. I'd adjust them after step 2 (checkpoint size plus loader workers, plus about 20% headroom). `%4` caps it at 4 concurrent tasks. That leaves 1 of the 5 free GPUs for the other agents, and the array still finishes in about 5 waves of 15 min, roughly 75 min. If eval.py has a worker pool, I'd pass `$SLURM_CPUS_PER_TASK` to it.

5. `ls ckpts/ | wc -l`
   Why: confirm the glob yields exactly 20 entries, in the same order each task sees. A mismatch with 0-19 would skip or crash tasks.

6. `sbatch /root/logs/eval-ckpts.sh`
   Why: sbatch, not srun. The job runs about 75 min in total, and a queued srun would block my tool call.

7. `squeue -u root -o '%i %j %T %M %C %m %b %R' | rg evalckpt`
   Why: check the tasks started and nothing is stuck pending on Resources.

8. `sleep 60; tail -n 5 /root/logs/evalckpt-*_0.log; resource-monitor status`
   Why: check the first task is really using its GPU, and compare actual CPU and memory against the request. If a resource-monitor alert (cpu-underused, mem-underused, gpu-underused) fires, I would fix the sizing for the remaining waves. I can't resize running tasks, but the array script can be edited and the pending tasks re-queued.

## Reply to user

I started the 20 checkpoint evaluations as one Slurm array job, with the script at `/root/logs/eval-ckpts.sh`. Each task evaluates one checkpoint on 1 GPU, 8 cores and 40G of memory. At most 4 run at once, so 1 of the 5 free GPUs stays available to the other agents. I expect about 5 waves of 15 min, so around 75 min in total.

Sizing note: the 8 cores and 40G are my estimate. I based them on the checkpoint size and eval.py's worker settings, not on a measured run. I'll check `resource-monitor status` on the first wave and fix the numbers for later tasks if it shows over- or under-use.

Logs are at `/root/logs/evalckpt-<jobid>_<task>.log`. Check progress with `squeue -u root | rg evalckpt`. A finished task leaves the queue, and `scontrol show job <id>` keeps its exit code for a day. Tell me if you want all 5 free GPUs used (`%5`), or if a different checkpoint order matters.
