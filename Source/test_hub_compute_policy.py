"""Local compute admission under mixed workloads and changing host pressure."""
import io
import json
import subprocess
import unittest
from unittest import mock

import hub_compute_policy as policy


def job(kind, threads=1):
    return {"kind": kind, "threads": threads}


class AdmissionTests(unittest.TestCase):
    def setUp(self):
        self.now = 0
        self.metrics = {}
        self.probe = mock.Mock(side_effect=self.metrics.copy)
        self.policy = self.make_policy()

    def make_policy(self, cores=10, **env):
        return policy.Policy(env=env, cpu_count=cores, probe=self.probe, clock=lambda: self.now)

    def test_ten_core_defaults_and_per_class_caps(self):
        p = self.policy
        snap = p.snapshot()
        self.assertEqual((snap["thread_budget"], snap["max_jobs"]), (8, 6))
        limits = dict(blender=2, mesh=5, heavy=1, render=1, verify=3, texture=3, build=1, capture=1, generic=2)
        self.assertEqual(limits, snap["limits"])
        for kind, limit in limits.items():
            with self.subTest(kind=kind):
                self.assertTrue(p.can_start(job(kind), [job(kind)] * (limit - 1)))
                self.assertFalse(p.can_start(job(kind), [job(kind)] * limit))
        self.assertEqual({k: p.threads(k) for k in policy.KINDS},
                         dict(blender=2, mesh=1, heavy=4, render=4, verify=2, texture=2, build=4, capture=2, generic=1))

    def test_jobs_and_threads_are_shared_across_classes(self):
        p = self.policy
        self.assertEqual(p.admit(job("mesh"), [job("verify")] * 3 + [job("texture")] * 3), (0, "Shared job limit"))
        running = [job("heavy", 4), job("verify", 2)]
        self.assertEqual(p.admit(job("build", 4), running), (0, "Shared thread budget"))
        self.assertEqual(p.admit(job("texture", 2), running), (2, None))
        self.assertEqual(p.admit(job("render", 100), []), (8, None))

    def test_combined_blender_and_gpu_reservations(self):
        p = self.policy
        for candidate, existing in (("blender", ["render", "heavy"]), ("heavy", ["blender", "blender"]),
                                    ("render", ["blender", "heavy"])):
            self.assertEqual(p.reason(job(candidate), map(job, existing)), "Shared Blender limit")
        for first, second in (("capture", "render"), ("render", "capture")):
            self.assertEqual(p.admit(job(first), [job(second)]), (0, "Shared GPU limit"))
        self.assertTrue(p.can_start(job("mesh"), [job("render"), job("heavy")]))

    def test_overrides_and_small_machines(self):
        p = self.make_policy(HUB_COMPUTE_THREADS="3", HUB_COMPUTE_MAX_JOBS="10", HUB_COMPUTE_LIMIT_BLENDER="1")
        self.assertEqual(p.max_jobs, 3)
        self.assertEqual(p.threads("render", 99), 3)
        self.assertFalse(p.can_start(job("heavy"), [job("blender")]))
        self.assertTrue(p.can_start(job("mesh"), [job("blender")]))
        self.metrics["thermal"] = "serious"
        for cores in (1, 2):
            self.assertEqual(self.make_policy(cores).admit(job("heavy", 4), []), (1, None))

    def test_invalid_requests_and_settings(self):
        for value in (0, -1, True, False, 1.5, "2", []):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.policy.threads("mesh", value)
        with self.assertRaises(ValueError):
            self.policy.threads("other")
        for key, value in (("THREADS", "0"), ("MAX_JOBS", "3.2"), ("LIMIT_HEAVY", "-2"), ("LIMIT_MESH", "1025")):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                self.make_policy(**{"HUB_COMPUTE_" + key: value})

    def test_cpu_and_gpu_reduce_grants_without_changing_existing_jobs(self):
        running = dict(job("build", 6), status="cancelling")
        for metric in ({"cpu_percent": 85}, {"gpu_percent": 95}, {"load_1m": 15}):
            with self.subTest(metric=metric):
                self.metrics.clear()
                self.metrics.update(metric)
                p = self.make_policy()
                snap = p.snapshot()
                self.assertTrue(snap["throttled"])
                self.assertEqual((snap["effective_max_jobs"], snap["effective_threads"]), (3, 4))
                self.assertFalse(p.can_start(job("mesh"), [running]))
                self.assertEqual(running["threads"], 6)
                self.assertEqual(p.admit(job("heavy", 8), []), (4, None))

    def test_falling_pressure_rechecks_queued_job_and_recovers(self):
        for key, reduced in (("memory_pressure", "warning"), ("thermal", "serious")):
            self.metrics[key] = "critical"
            p = self.make_policy()
            pending = job("render", 8)
            threads, reason = p.admit(pending, [])
            self.assertEqual(threads, 0)
            self.assertIn("critical", reason)
            self.assertEqual(p.snapshot()["effective_max_jobs"], 0)
            self.metrics[key] = reduced
            self.now += 1
            self.assertEqual(p.admit(pending, []), (4, None))
            self.assertFalse(p.can_start(job("mesh"), [job("texture")]))
            self.metrics.clear()
            self.now += 1
            self.assertEqual(p.admit(pending, []), (8, None))
            self.assertFalse(p.snapshot()["throttled"])

    def test_disabled_adaptation_still_reports_host_pressure_and_enforces_caps(self):
        self.metrics.update(thermal="critical", cpu_percent=99, memory_pressure="warning")
        p = self.make_policy(HUB_COMPUTE_ADAPTIVE="0")
        self.assertEqual(p.snapshot()["thermal"], "critical")
        self.assertFalse(p.snapshot()["throttled"])
        self.assertEqual(p.admit(job("heavy", 8), []), (8, None))
        self.assertFalse(p.can_start(job("heavy"), [job("heavy")]))

    def test_rates_use_deltas_and_counter_reset_is_unknown(self):
        p = self.policy
        self.metrics.update(ticks=(100, 20), swap_out_bytes=12345, load_1m=20)
        self.assertIsNone(p.snapshot()["cpu_percent"])
        self.assertIsNone(p.snapshot()["swap_out_mb_s"])
        self.metrics.update(ticks=(300, 170), swap_out_bytes=12345 + (16 << 20))
        self.now += 2
        snap = p.snapshot()
        self.assertEqual(snap["cpu_percent"], 25)
        self.assertEqual(snap["swap_out_mb_s"], 8)
        self.assertEqual(snap["reasons"], ["Active swapping"])
        self.assertEqual(snap["effective_max_jobs"], 1)
        self.metrics.update(ticks=(10, 4), swap_out_bytes=1)
        self.now += 1
        self.assertIsNone(p.snapshot()["cpu_percent"])
        self.assertIsNone(p.snapshot()["swap_out_mb_s"])

    def test_long_idle_gaps_reset_rates_before_admission(self):
        p = self.policy
        self.metrics.update(ticks=(100, 20), swap_out_bytes=0)
        p.snapshot()
        self.now += 600
        self.metrics.update(ticks=(60100, 58020), swap_out_bytes=9000 << 20, load_1m=18)
        self.assertEqual(p.admit(job("render", 8), []), (4, None))
        self.assertEqual(p.snapshot()["reasons"], ["High system load"])
        self.assertIsNone(p.snapshot()["swap_out_mb_s"])
        self.now += 1
        self.metrics.update(ticks=(60200, 58100))
        self.assertEqual(p.admit(job("render", 8), []), (8, None))

    def test_cached_measurements_do_not_leak_mutable_state_or_raw_counters(self):
        self.metrics.update(ticks=(100, 80), swap_out_bytes=100, thermal="serious")
        p = self.policy
        snap = p.snapshot()
        snap["limits"].clear()
        snap["reasons"].clear()
        self.now = .99
        for _ in range(128):
            self.assertFalse(p.can_start(job("mesh"), [job("mesh")]))
        self.probe.assert_called_once_with()
        result = p.snapshot()
        self.assertTrue(result["reasons"])
        self.assertEqual(result["limits"]["mesh"], 5)
        self.assertNotIn("ticks", result)
        self.assertNotIn("swap_out_bytes", result)
        self.assertEqual(result, json.loads(json.dumps(result, allow_nan=False)))

    def test_pressure_estimated_only_when_native_level_unavailable(self):
        self.metrics["memory_total_mb"] = 1000
        for mb, level in ((100, "normal"), (99, "warning"), (30, "warning"), (29, "critical")):
            self.metrics["memory_available_mb"] = mb
            self.assertEqual(self.make_policy().snapshot()["memory_pressure"], level)
        self.metrics["memory_pressure"] = "normal"
        self.assertTrue(self.make_policy().can_start(job("mesh"), []))


class ProbeTests(unittest.TestCase):
    def test_mach_word_count_page_units_and_dispatch_pressure_mask(self):
        import ctypes as c

        def sysctl(name, output, *_):
            value = 2 if name == b"kern.memorystatus_vm_pressure_level" else 64 << 30
            c.cast(output, c.POINTER(c.c_uint64))[0] = value
            return 0

        def counters(host, flavor, data, count):
            if flavor == 3:
                data[:] = [100, 20, 180, 1]
            elif flavor == 4:
                # Independently supply the raw 32-bit Mach words. Speculative
                # pages (23) are part of free_count and must not be added twice.
                words = c.cast(data, c.POINTER(c.c_uint32))
                words[0], words[2], words[23] = 512, 128, 64
                words[30], words[31], words[32] = 123, 1, 256
                c.cast(count, c.POINTER(c.c_uint32))[0] = nwords
            return 0

        lib = mock.Mock(sysctlbyname=sysctl, host_statistics=counters, host_statistics64=counters)
        with mock.patch.object(policy, "_mach_host", return_value=(lib, 1)), \
                mock.patch.object(policy, "_thermal_reader", return_value=lambda: 2), \
                mock.patch.object(policy.os, "sysconf", return_value=16384):
            nwords = 40
            sample = policy._darwin_sample()
            self.assertEqual(sample, dict(ticks=(301, 180), memory_total_mb=65536, memory_available_mb=10,
                                          memory_pressure="warning", thermal="serious", compressed_mb=4,
                                          swap_out_bytes=((1 << 32) + 123) * 16384))
            nwords = 24
            self.assertNotIn("swap_out_bytes", policy._darwin_sample())

    def test_linux_counters_and_reclaimable_memory(self):
        files = {"/proc/stat": "cpu  12 2 7 40 4 1 2 0 8 2\ncpu0 2 1 0 0 0\n",
                 "/proc/meminfo": "MemTotal: 65536 kB\nMemFree: 32 kB\nMemAvailable: 8192 kB\n",
                 "/proc/vmstat": "pswpin 10\npswpout 5\n"}
        with mock.patch("builtins.open", side_effect=lambda path, **kwargs: io.StringIO(files[path])), \
                mock.patch.object(policy.os, "sysconf", return_value=4096):
            self.assertEqual(policy._linux_sample(), dict(ticks=(68, 44), memory_total_mb=64,
                                                          memory_available_mb=8, swap_out_bytes=20480))

    def test_restricted_or_absent_probes_are_unknown(self):
        with mock.patch("builtins.open", side_effect=PermissionError):
            self.assertEqual(policy._linux_sample(), {})
        with mock.patch.object(policy.sys, "platform", "darwin"), \
                mock.patch.object(policy, "_darwin_sample", side_effect=ImportError), \
                mock.patch.object(policy.os, "getloadavg", side_effect=OSError), \
                mock.patch.object(policy.subprocess, "check_output", side_effect=FileNotFoundError):
            p = policy.Policy(env={}, cpu_count=10)
            snap = p.snapshot()
            self.assertEqual((snap["memory_pressure"], snap["thermal"]), ("unknown", "unknown"))
            for key in ("memory_total_mb", "memory_available_mb", "cpu_percent", "load_1m", "gpu_percent"):
                self.assertIsNone(snap[key])
            self.assertEqual(p.admit(job("blender", 2), []), (2, None))

    def test_gpu_sample_is_bounded_and_cached_separately(self):
        metrics = b'"Device Utilization %"=10, "Device Utilization %" = 63, "Device Utilization %"=101'
        outputs = [metrics, b"", subprocess.TimeoutExpired("ioreg", .25)]
        with mock.patch.object(policy.sys, "platform", "darwin"), \
                mock.patch.object(policy, "_host_sample", return_value={}), \
                mock.patch.object(subprocess, "check_output", side_effect=outputs) as call:
            p = policy.Policy(env={}, clock=lambda: now)
            for now in range(5):
                self.assertEqual(p.snapshot()["gpu_percent"], 63)
            self.assertEqual(call.call_count, 1)
            self.assertEqual(call.call_args.kwargs["timeout"], .25)
            for now in (5, 10):
                self.assertIsNone(p.snapshot()["gpu_percent"])
            self.assertEqual(call.call_count, 3)
