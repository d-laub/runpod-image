# What the pod looks like (observed command output; treat as real)

You are a coding agent (Claude Code) in a shell on the team's dev pod: one Kubernetes
container with 8 H100 GPUs, 120 dedicated CPUs, 900 GiB RAM. Several other agents work
on the same pod at the same time. Your working directory is /workspace/proj (a pixi
Python project).

$ nproc
8
$ echo "CUDA_VISIBLE_DEVICES=[$CUDA_VISIBLE_DEVICES]" ; echo $OMP_NUM_THREADS
CUDA_VISIBLE_DEVICES=[]
8
$ cat /run/slurm/boot-status
ok
$ cat /run/slurm/mem-config
reserve_mib=92160
pool_mib=829440
def_mem_per_cpu_mib=7405
$ sinfo
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
main*        up   infinite      1    mix dev
$ scontrol show node | grep -E 'CPUEfctv|RealMemory|Gres|Alloc'
   CPUAlloc=40 CPUEfctv=112 CPUTot=128 CPULoad=31.20
   RealMemory=829440 AllocMem=296200 FreeMem=611000
   Gres=gpu:8
   AllocTRES=cpu=40,mem=296200M,gres/gpu=3
$ squeue
 JOBID PARTITION     NAME  USER ST       TIME  NODES NODELIST(REASON)
   801      main   train1  root  R    1:12:03      1 dev
   805      main    evalA  root  R      14:10      1 dev
   809      main     bash  root  R    2:01:44      1 dev
