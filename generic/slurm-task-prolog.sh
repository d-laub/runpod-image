#!/usr/bin/env bash
# Slurm TaskProlog: every `export X=Y` line printed on stdout lands in the
# task's environment. Print nothing else ("print ..." lines go to the job's
# stdout).
#
# Sets every thread-count variable to the job's CPU count, overriding values a
# submitting shell exported (cgroup-threads.sh sets them to the shell's count).
# The count is --cpus-per-task when given, else the size of the task's own
# affinity mask, which task/affinity has already set.
#
# A job with no GPU allocated gets CUDA_VISIBLE_DEVICES empty: its submitter may
# never have sourced cgroup-threads.sh (kubectl exec, a Jupyter subprocess,
# non-interactive ssh) and so still holds every GPU.
#
# Test overrides: _CPU_LAYOUT_LIB, _TASK_STATUS.
source "${_CPU_LAYOUT_LIB:-/usr/local/lib/cpu-layout.sh}"

n=${SLURM_CPUS_PER_TASK:-}
if [[ -z $n ]]; then
    allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' "${_TASK_STATUS:-/proc/self/status}")
    n=$(cpu_list_count "$allowed")
fi
(( n >= 1 )) || n=1

# CUDA's default order is fastest-first; match nvidia-smi's index order, which
# gres.conf and CUDA_VISIBLE_DEVICES from Slurm follow.
echo "export CUDA_DEVICE_ORDER=PCI_BUS_ID"
for v in "${CPU_THREAD_VARS[@]}"; do
    echo "export $v=$n"
done
# SLURM_STEP_GPUS / SLURM_JOB_GPUS are set only when a GPU is allocated.
if [[ -z ${SLURM_STEP_GPUS:-} && -z ${SLURM_JOB_GPUS:-} ]]; then
    echo "export CUDA_VISIBLE_DEVICES="
fi
