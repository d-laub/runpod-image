"""Unit tests for the pure CPU/memory judging in resource-monitor.py."""
import importlib.util
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("resource_monitor", os.path.join(HERE, "..", "resource-monitor.py"))
M = importlib.util.module_from_spec(spec)
spec.loader.exec_module(M)

GIB = 1024
NOW = 10_000.0
CFG = M.Config()


def job(**kw):
    base = dict(id=42, start=0.0, pids=frozenset({1}), cores_req=16, num_cpus=16,
                mem_reserved_mib=None, gpus=[])
    return M.JobInfo(**{**base, **kw})


def cpu_usage(values, held=1500, span=600, step=5):
    """Usage with one cores sample every `step` s over `span` s; values: number or f(i)."""
    u = M.Usage(since=NOW - held)
    n = span // step
    for i in range(n + 1):
        u.cpu.append((NOW - span + i * step, values(i) if callable(values) else values))
    return u


def mem_usage(mib, held=1500, span=600, step=30):
    u = M.Usage(since=NOW - held)
    n = span // step
    for i in range(n + 1):
        u.mem.append((NOW - span + i * step, mib(i) if callable(mib) else mib))
    return u


BLOCK = """JobId=42 JobName=test
   JobState=RUNNING Reason=None Dependency=(null)
   StartTime=2020-01-01T00:00:00 EndTime=Unknown Deadline=N/A
   NumNodes=1 NumCPUs=2 NumTasks=1 CPUs/Task=1 ReqB:S:C:T=0:0:*:*
   ReqTRES=cpu=1,mem=900G,node=1,billing=1
   AllocTRES={tres}
   JOB_GRES=gpu:1
     Nodes=host CPU_IDs=9-10 Mem=0 GRES=gpu:1(IDX:3)
"""


class ParseJobs(unittest.TestCase):
    def parse(self, tres):
        return M.parse_jobs(BLOCK.format(tres=tres), NOW)[42]

    def test_smt_job(self):
        j = self.parse("cpu=2,mem=14810M,node=1,billing=2")
        self.assertEqual((j.cores_req, j.num_cpus, j.mem_reserved_mib), (1, 2, 14810))
        self.assertEqual(j.gpus, [3])

    def test_alloc_without_mem_ignores_request(self):
        self.assertIsNone(self.parse("cpu=2,node=1,billing=2").mem_reserved_mib)

    def test_fractional_gib(self):
        self.assertEqual(self.parse("cpu=2,mem=1.50G,node=1").mem_reserved_mib, 1536)

    def test_no_mem(self):
        self.assertIsNone(self.parse("cpu=2,node=1").mem_reserved_mib)

    def test_only_running_jobs(self):
        text = BLOCK.format(tres="cpu=2,mem=1G").replace("RUNNING", "PENDING")
        self.assertEqual(M.parse_jobs(text, NOW), {})

    def test_no_cpu_info(self):
        j = M.parse_jobs("JobId=7 JobName=x\n   JobState=RUNNING\n", NOW)[7]
        self.assertEqual((j.cores_req, j.num_cpus, j.gpus), (0, 0, []))

    def test_cores_fall_back_to_num_cpus(self):
        text = "JobId=7\n   JobState=RUNNING\n   NumCPUs=4 NumTasks=1\n"
        self.assertEqual(M.parse_jobs(text, NOW)[7].cores_req, 4)


class ProcFacts(unittest.TestCase):
    def test_gone_pid(self):
        self.assertIsNone(M.cpu_seconds(2**30))
        self.assertIsNone(M.pss_mib(2**30))

    @unittest.skipUnless(os.path.isdir("/proc/self"), "needs /proc")
    def test_own_pid(self):
        self.assertGreaterEqual(M.cpu_seconds(os.getpid()), 0)


class UsageSampling(unittest.TestCase):
    def test_deltas_and_new_pids(self):
        u = M.Usage()
        u.sample_cpu(0.0, {1: 10.0}, 600)
        self.assertEqual(list(u.cpu), [])  # first sight contributes from the next sample
        u.sample_cpu(10.0, {1: 15.0, 2: 3.0}, 600)
        self.assertEqual(list(u.cpu), [(10.0, 0.5)])
        u.sample_cpu(20.0, {2: 13.0}, 600)  # pid 1 vanished: dropped, pid 2 counted
        self.assertEqual(list(u.cpu)[-1], (20.0, 1.0))

    def test_recycled_pid_starts_fresh(self):
        u = M.Usage()
        u.sample_cpu(0.0, {(1, 100): 10.0}, 600)
        u.sample_cpu(10.0, {(1, 200): 500.0}, 600)  # same pid, new process
        self.assertEqual(list(u.cpu), [])

    def test_trim_to_window(self):
        u = M.Usage()
        for t in range(0, 100, 10):
            u.sample_mem(float(t), 5.0, 30)
        self.assertEqual(u.mem[0][0], 60.0)


class AlertsDue(unittest.TestCase):
    def test_repeat_and_reset(self):
        al = {}
        self.assertEqual(M.alerts_due(al, ["a"], 100.0, 1800), ["a"])
        self.assertEqual(M.alerts_due(al, ["a"], 200.0, 1800), [])
        self.assertEqual(M.alerts_due(al, [], 300.0, 1800), [])      # the problem ended
        self.assertEqual(M.alerts_due(al, ["a"], 400.0, 1800), ["a"])  # and came back


class CpuJudging(unittest.TestCase):
    def test_idle(self):
        kind, f = M.judge_cpu(job(), cpu_usage(0.05), NOW, CFG)
        self.assertEqual((kind, f["cores_alloc"]), ("cpu-idle", 16))
        self.assertIn("16 cores", f["message"])

    def test_not_idle_at_point_one(self):
        r = M.judge_cpu(job(), cpu_usage(0.1), NOW, CFG)
        self.assertNotEqual(r and r[0], "cpu-idle")

    def test_underused_suggests_cores(self):
        u = cpu_usage(lambda i: 3.4 if 100 <= i < 112 else 3.0)
        kind, f = M.judge_cpu(job(cores_req=32, num_cpus=32), u, NOW, CFG)
        self.assertEqual((kind, f["cores_alloc"]), ("cpu-underused", 32))
        self.assertIn("-c 4", f["message"])
        self.assertEqual(M.suggest_cores(u, NOW, CFG), 4)

    def test_just_over_half_is_fine(self):
        self.assertIsNone(M.judge_cpu(job(cores_req=32, num_cpus=32), cpu_usage(16.1), NOW, CFG))

    def test_smt_single_core_job(self):
        self.assertIsNone(M.judge_cpu(job(cores_req=1, num_cpus=2), cpu_usage(0.9), NOW, CFG))

    def test_suggestion_not_below_request(self):
        u = cpu_usage(lambda i: 3.6 if i % 24 < 12 else 0.0)  # mean 1.8 of 4, 1-minute peak 3.6
        self.assertEqual(M.suggest_cores(u, NOW, CFG), 4)
        self.assertIsNone(M.judge_cpu(job(cores_req=4, num_cpus=4), u, NOW, CFG))

    def test_suggest_cores_at_least_one(self):
        self.assertEqual(M.suggest_cores(cpu_usage(0.2), NOW, CFG), 1)

    def test_no_judging_before_grace(self):
        self.assertIsNone(M.judge_cpu(job(), cpu_usage(0.0, held=100), NOW, CFG))

    def test_no_judging_without_data(self):
        self.assertIsNone(M.judge_cpu(job(), M.Usage(since=NOW - 1500), NOW, CFG))

    def test_unknown_cores_not_judged(self):
        self.assertIsNone(M.judge_cpu(job(cores_req=0, num_cpus=0), cpu_usage(0.0), NOW, CFG))


POOL = 810 * GIB


class MemJudging(unittest.TestCase):
    def judge(self, j, u, def_per_cpu=29 * GIB, pool=POOL):
        return M.judge_mem(j, u, NOW, CFG, def_per_cpu, pool)

    def test_over(self):
        j = job(mem_reserved_mib=29 * GIB)
        u = mem_usage(61 * GIB, span=60)
        kind, f = self.judge(j, u)
        self.assertEqual(kind, "mem-over")
        self.assertIn("--mem=74G", f["message"])
        self.assertEqual((f["mem_reserved_mib"], f["mem_used_mib"], f["mem_peak_mib"]),
                         (29 * GIB, 61 * GIB, 61 * GIB))

    def test_over_ignores_grace(self):
        j = job(mem_reserved_mib=29 * GIB)
        self.assertEqual(self.judge(j, mem_usage(61 * GIB, held=10, span=60))[0], "mem-over")

    def test_over_needs_two_samples(self):
        u = M.Usage(since=NOW - 1500)
        u.mem.append((NOW, 61 * GIB))
        self.assertIsNone(self.judge(job(mem_reserved_mib=29 * GIB), u))

    def test_over_needs_every_sample_above(self):
        u = mem_usage(lambda i: 5 * GIB if i == 1 else 61 * GIB, span=60)
        self.assertIsNone(self.judge(job(mem_reserved_mib=29 * GIB), u))

    def test_over_needs_the_whole_grace(self):
        u = M.Usage(since=NOW - 1500)
        u.mem.extend([(NOW - 20, 61 * GIB), (NOW, 61 * GIB)])
        self.assertIsNone(self.judge(job(mem_reserved_mib=29 * GIB), u))

    def test_over_cap(self):
        j = job(mem_reserved_mib=29 * GIB)
        kind, f = self.judge(j, mem_usage(900 * GIB, span=60))
        self.assertEqual(kind, "mem-over")
        self.assertIn("--mem=810G", f["message"])
        self.assertIn("more memory than jobs can reserve", f["message"])

    def test_suggest_mem_gib(self):
        self.assertEqual(M.suggest_mem_gib(61 * GIB, POOL), (74, False))
        self.assertEqual(M.suggest_mem_gib(50 * GIB, POOL), (60, False))
        self.assertEqual(M.suggest_mem_gib(900 * GIB, POOL), (810, True))

    def underused_job(self, reserved=400 * GIB):
        return job(num_cpus=2, mem_reserved_mib=reserved)

    def test_underused(self):
        kind, f = self.judge(self.underused_job(), mem_usage(40 * GIB))
        self.assertEqual(kind, "mem-underused")
        self.assertIn("--mem=48G", f["message"])

    def test_default_share_never_underused(self):
        self.assertIsNone(self.judge(self.underused_job(58 * GIB), mem_usage(5 * GIB)))

    def test_over_half_is_fine(self):
        self.assertIsNone(self.judge(self.underused_job(), mem_usage(210 * GIB)))

    def test_no_underused_before_grace(self):
        self.assertIsNone(self.judge(self.underused_job(), mem_usage(40 * GIB, held=100)))

    def test_over_without_default_share(self):
        j = job(mem_reserved_mib=29 * GIB)
        self.assertEqual(M.judge_mem(j, mem_usage(61 * GIB, span=60), NOW, CFG, None, POOL)[0], "mem-over")

    def test_no_reservation_skips_memory(self):
        self.assertIsNone(self.judge(job(mem_reserved_mib=None), mem_usage(900 * GIB)))


class MemConfig(unittest.TestCase):
    def test_missing(self):
        self.assertEqual(M.mem_config("/nonexistent/mem-config"), {})

    def test_parse(self):
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".conf") as f:
            f.write("reserve_mib=92160\npool_mib=829440\ndef_mem_per_cpu_mib=7405\n")
            f.flush()
            self.assertEqual(M.mem_config(f.name), {"reserve_mib": 92160, "pool_mib": 829440,
                                                    "def_mem_per_cpu_mib": 7405})


if __name__ == "__main__":
    unittest.main()
