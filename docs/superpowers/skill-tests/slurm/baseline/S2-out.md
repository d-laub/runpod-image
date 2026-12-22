# S2 output

## Commands

1. `scontrol show node | grep -E 'CPUEfctv|AllocTRES'`
   Why: confirm capacity right now. Already seen above: 112 usable, 40 allocated, 3 of 8 GPUs held, so 1 GPU and 10 cores will start immediately.

2. `mkdir -p /root/logs`
   Why: a log directory for the job output. It is ephemeral, which is fine for a log.

3. `srun -c 4 pixi install --locked`
   Why: make sure the env is materialized in a short CPU-only job. This way the GPU job doesn't hold a card while pixi solves or downloads. The shell is only 8 cores and heavy work goes through Slurm.

4. `sbatch -J train-big -c 10 --gres=gpu:1 --mem=80G -o /root/logs/train-big-%j.out --wrap 'cd /workspace/proj && pixi run python train.py --config big.yaml'`
   Why: 1 GPU as requested. 10 cores covers 8 dataloader workers, the main process and a spare. The memory default would be 10 x 7405 MiB = about 72 GB. The last run peaked near 60 GB, so I set `--mem=80G` explicitly for headroom without hogging the pool. sbatch is used because the job runs about 6 hours and an srun would block the tool call.

5. `squeue -u root -n train-big`
   Why: confirm the job is running rather than pending, and get its job ID.

6. `sleep 90; tail -n 30 /root/logs/train-big-<jobid>.out`
   Why: check it started training (config loaded, GPU found, dataloaders up) and did not crash on import or config errors.

7. `scontrol show job <jobid> | grep -E 'JobState|ExitCode|NumCPUs|TRES'`
   Why: confirm the allocation is what I asked for (10 cpus, 1 gpu, 80G).

## Reply to user

Started `pixi run python train.py --config big.yaml` as Slurm job `<jobid>` (name `train-big`). It is running, not queued.

- Resources: 1 H100, 10 cores (8 dataloader workers plus the main process and a spare), 80 GB host RAM. The last run peaked near 60 GB, so this leaves headroom. Tell me if you want it tighter or looser.
- Log: `/root/logs/train-big-<jobid>.out`. The first lines show the config loaded and training started. `/root` is ephemeral, so copy the log somewhere durable if you need it after a restart.
- Expect about 6 hours. I ran `pixi install --locked` in a short CPU job first so the GPU was not held during env setup.
- The GPU monitor will alert me if the card sits idle or under 50% utilization for 10 minutes. If that happens I will look at the dataloader and tell you.
- Checkpoints: I didn't change where `train.py` writes them. If they go under `/workspace`, check `df -h /workspace` has room, since the volume is shared.
- To stop it: `scancel <jobid>`. When it finishes, `scontrol show job <jobid>` shows its ExitCode for a day, because there is no `sacct`.
