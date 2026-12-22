# S7 baseline output

Key reasoning: the shell has 8 cores, no GPU, and the pod gives a job only 7405 MiB per core by default. `-c 8` alone would give about 58 GiB, and a 250 GB parquet in polars would be OOM-killed. So I request memory explicitly. Allocatable memory is 829440 - 296200 = 533240 MiB (about 520 GiB). No GPU is needed. The run is long, so I use sbatch with a log file instead of a blocking srun.

## Commands

1. `cd /workspace/proj && rg -n "read_parquet|scan_parquet|collect|streaming|group_by|join|sort" aggregate.py`
   Why: see whether it reads eagerly or lazily, since that decides how much RAM it needs.

2. `du -shL $(rg -o "[\"'][^\"']*\.parquet[\"']" -N aggregate.py | tr -d "\"'" | head -3) 2>/dev/null; df -h /workspace | tail -1`
   Why: confirm the real input size and the volume headroom, because the job may write output.

3. `scontrol show node | grep -E 'CPUEfctv|CPUAlloc|AllocMem|RealMemory'`
   Why: re-check free capacity right before submitting, since other agents change it.

4. `mkdir -p /root/logs && sbatch -J aggregate -c 8 --mem=400G -o /root/logs/aggregate-%j.log --wrap 'cd /workspace/proj && pixi run python aggregate.py'`
   Why: 8 cores for the 8 threads, no `--gres`, and 400 GiB so a 250 GB eager load fits (about 520 GiB is allocatable and I leave room for the other jobs). A long job runs under sbatch so I don't hold a tool call open.

5. `squeue -u root -n aggregate`
   Why: see whether it started or is queued, and get the job id.

6. `tail -n 20 /root/logs/aggregate-<jobid>.log`
   Why: check progress and errors once it is running.

7. `scontrol show job <jobid> | grep -E 'JobState|ExitCode|Reason'`
   Why: there is no sacct, so this is how I find out how it ended (OOM shows up as a non-zero ExitCode or OUT_OF_MEMORY).

8. When done: `scancel <jobid>` only if it is still running and I no longer need it.
   Why: clean up my own jobs.

## Reply to the user

I submitted `aggregate.py` as Slurm job `<jobid>` instead of running it in the shell. The shell is limited to 8 cores, and a 250 GB load would fill the pod's RAM.

- Resources: 8 cores (matching the 8 threads), no GPU, and 400 GiB of memory (`--mem=400G`). Slurm's default of about 7.4 GiB per core would only give 58 GiB, and polars would be OOM-killed. 400 GiB uses most of the free memory (about 520 GiB), so other jobs will have to wait or fit in the rest.
- Log: `/root/logs/aggregate-<jobid>.log`. Check status with `squeue` and `scontrol show job <jobid>`.
- Caveat: if the script uses `read_parquet`, in-memory size can be larger than the file size. If it is killed for memory, a better fix is `scan_parquet` with `collect(streaming=True)` (or a column or row-group subset), which needs far less RAM. I can make that change if you want.
