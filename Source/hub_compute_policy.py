"""Shared, cooperative admission limits for the local compute daemon.

The daemon owns one Policy and serializes admission. A grant reserves threads
until the supervisor exits, even if a later sample reduces the budget. Nothing
here changes a running process or assumes arbitrary tools obey thread hints.
"""
from __future__ import annotations

import contextlib
import functools
import os
import re
import struct
import subprocess
import sys
import time


# (maximum simultaneous jobs, default threads per job)
_DEFAULTS = {
    "blender": (2, 2), "mesh": (5, 1), "heavy": (1, 4), "render": (1, 4),
    "verify": (3, 2), "texture": (3, 2), "build": (1, 4), "capture": (1, 2),
    "generic": (2, 1),
}
KINDS = tuple(_DEFAULTS)
_BLENDER = {"blender", "heavy", "render"}
_GPU = {"render", "capture"}
_MIB = 1 << 20
_UNKNOWN = dict(cpu_percent=None, load_1m=None, gpu_percent=None, thermal="unknown",
                memory_total_mb=None, memory_available_mb=None, memory_pressure="unknown",
                compressed_mb=None, swap_out_mb_s=None)


def _linux_sample():
    sample = {}
    with contextlib.suppress(OSError, ValueError, IndexError):
        with open("/proc/stat", encoding="ascii") as f:
            # Guest ticks are already in user/nice. Count iowait as idle.
            times = [int(v) for v in f.readline().split()[1:9]]
            sample["ticks"] = (sum(times), times[3] + times[4])
    with contextlib.suppress(OSError, ValueError, IndexError):
        with open("/proc/meminfo", encoding="ascii") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    sample["memory_total_mb"] = int(line.split()[1]) // 1024
                elif line.startswith("MemAvailable:"):
                    sample["memory_available_mb"] = int(line.split()[1]) // 1024
    with contextlib.suppress(OSError, ValueError, IndexError):
        with open("/proc/vmstat", encoding="ascii") as f:
            for line in f:
                if line.startswith("pswpout "):
                    sample["swap_out_bytes"] = int(line.split()[1]) * os.sysconf("SC_PAGE_SIZE")
                    break
    return sample


@functools.lru_cache(maxsize=1)
def _mach_host():
    # Reuse one Mach send right for the daemon's lifetime.
    import ctypes
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    return lib, lib.mach_host_self()


@functools.lru_cache(maxsize=1)
def _thermal_reader():
    """Bind NSProcessInfo.thermalState with pointer-width Objective-C signatures."""
    import ctypes as c
    c.CDLL("/System/Library/Frameworks/Foundation.framework/Foundation")
    objc = c.CDLL("/usr/lib/libobjc.A.dylib")
    objc.objc_getClass.restype = objc.sel_registerName.restype = c.c_void_p
    send = c.CFUNCTYPE(c.c_void_p, c.c_void_p, c.c_void_p)(("objc_msgSend", objc))
    read = c.CFUNCTYPE(c.c_long, c.c_void_p, c.c_void_p)(("objc_msgSend", objc))
    info = send(objc.objc_getClass(b"NSProcessInfo"), objc.sel_registerName(b"processInfo"))
    if not info:
        raise OSError("NSProcessInfo unavailable")
    return functools.partial(read, info, objc.sel_registerName(b"thermalState"))


def _darwin_sample():
    import ctypes as c
    lib, host = _mach_host()

    def sysctl(name):
        value = c.c_uint64()
        size = c.c_size_t(c.sizeof(value))
        if lib.sysctlbyname(name, c.byref(value), c.byref(size), None, 0) == 0:
            return value.value

    sample = {}
    total = sysctl(b"hw.memsize")
    if total:
        sample["memory_total_mb"] = total // _MIB
    # The sysctl exports dispatch masks, unlike the kernel's internal enum.
    level = sysctl(b"kern.memorystatus_vm_pressure_level")
    sample["memory_pressure"] = {1: "normal", 2: "warning", 4: "critical"}.get(level, "unknown")
    ticks = (c.c_uint32 * 4)()
    count = c.c_uint32(len(ticks))
    if lib.host_statistics(host, 3, ticks, c.byref(count)) == 0 and count.value == 4:  # HOST_CPU_LOAD_INFO
        sample["ticks"] = (sum(ticks), ticks[2])

    # HOST_VM_INFO64 returns a count in 32-bit words. The stable prefix in
    # mach/vm_statistics.h contains four page counts, nine event counters,
    # purgeable/speculative counts, four compression/swap counters and the
    # compressor page count. Older kernels may omit the last five fields.
    prefix = struct.Struct("=4I9Q2I4QI")
    vm = (c.c_uint64 * 32)()
    count = c.c_uint32(c.sizeof(vm) // 4)
    if lib.host_statistics64(host, 4, vm, c.byref(count)) == 0 and count.value * 4 >= prefix.size:
        fields = prefix.unpack_from(vm)
        free, inactive = fields[0], fields[2]
        swapouts, compressed = fields[-2:]
        page = os.sysconf("SC_PAGE_SIZE")
        # Approximate reclaimable memory. free_count includes speculative pages.
        sample["memory_available_mb"] = (free + inactive) * page // _MIB
        sample["compressed_mb"] = compressed * page // _MIB
        sample["swap_out_bytes"] = swapouts * page
    with contextlib.suppress(AttributeError, OSError, ValueError):
        state = _thermal_reader()()
        sample["thermal"] = {0: "nominal", 1: "fair", 2: "serious", 3: "critical"}.get(state, "unknown")
    return sample


def _darwin_gpu():
    # Only some accelerators expose a percentage. Do not infer zero from an
    # absent property or use a privileged sampling tool. Retain no raw output.
    try:
        data = subprocess.check_output(
            ["/usr/sbin/ioreg", "-r", "-d", "1", "-c", "IOAccelerator", "-l", "-w", "0"],
            stderr=subprocess.DEVNULL, timeout=.25)
    except (OSError, subprocess.SubprocessError):
        return None
    values = (int(v) for v in re.findall(rb'"Device Utilization %"\s*=\s*([0-9]{1,3})\b', data))
    return max((v for v in values if v <= 100), default=None)


def _host_sample():
    sample = {}
    with contextlib.suppress(AttributeError, ImportError, OSError, ValueError):
        if sys.platform == "darwin":
            sample = _darwin_sample()
        elif sys.platform.startswith("linux"):
            sample = _linux_sample()
    with contextlib.suppress(AttributeError, OSError):
        sample["load_1m"] = round(os.getloadavg()[0], 2)
    return sample


def _setting(env, key, default):
    name = "HUB_COMPUTE_" + key
    if name not in env:
        return default
    value = env[name]
    if not re.fullmatch(r"[0-9]{1,4}", value) or not 1 <= int(value) <= 1024:
        raise ValueError(f"{name} must be an integer from 1 to 1024")
    return int(value)


class Policy:
    """Sample only on demand. All clients and queued jobs share the latest sample."""

    def __init__(self, *, env=None, cpu_count=None, probe=None, clock=time.monotonic):
        env = os.environ if env is None else env
        self.cpu_count = cpu_count or os.cpu_count() or 1
        reserve = 2 if self.cpu_count >= 8 else 1
        self.thread_budget = _setting(env, "THREADS", max(1, self.cpu_count - reserve))
        self.max_jobs = min(self.thread_budget, _setting(env, "MAX_JOBS", 6))
        self.limits = {k: min(self.max_jobs, _setting(env, "LIMIT_" + k.upper(), limit))
                       for k, (limit, _) in _DEFAULTS.items()}
        self.adaptive = env.get("HUB_COMPUTE_ADAPTIVE", "1") != "0"
        self._probe = probe or _host_sample
        self._gpu = _darwin_gpu if probe is None and sys.platform == "darwin" else None
        self._clock = clock
        self._previous = {}
        self._sampled = self._gpu_sampled = float("-inf")
        self._resources = {}

    def threads(self, kind, requested=None):
        """Validate a request when queued. Allocation happens at grant time."""
        if kind not in KINDS:
            raise ValueError(f"Unknown compute kind {kind!r}")
        if requested is None:
            requested = _DEFAULTS[kind][1]
        if type(requested) is not int or requested < 1:
            raise ValueError("threads must be a positive integer")
        return min(requested, self.thread_budget)

    def _measure(self, now):
        sample = self._probe()
        result = dict(_UNKNOWN, **sample)
        if self._gpu is not None:
            if now - self._gpu_sampled >= 5:
                result["gpu_percent"] = self._gpu()
                self._gpu_sampled = now
            else:
                result["gpu_percent"] = self._resources["gpu_percent"]
        ticks = result.pop("ticks", None)
        swapped = result.pop("swap_out_bytes", None)
        # A daemon that has been idle for minutes has no recent rate sample.
        # Fall back to load average until the next pair of nearby readings.
        elapsed = now - self._sampled
        previous = self._previous if elapsed <= 10 else {}
        if ticks and previous.get("ticks"):
            old_total, old_idle = previous["ticks"]
            total, idle = ticks[0] - old_total, ticks[1] - old_idle
            if total > 0 and 0 <= idle <= total:
                result["cpu_percent"] = round(100 * (total - idle) / total, 1)
        old_swap = previous.get("swap_out_bytes")
        if swapped is not None and old_swap is not None and swapped >= old_swap:
            result["swap_out_mb_s"] = round((swapped - old_swap) / _MIB / elapsed, 2)
        self._previous = sample
        self._sampled = now
        total, available = result["memory_total_mb"], result["memory_available_mb"]
        if result["memory_pressure"] == "unknown" and total and available is not None:
            ratio = available / total
            result["memory_pressure"] = "critical" if ratio < .03 else "warning" if ratio < .10 else "normal"
        return result

    def _budget(self, sample):
        threads, jobs = self.thread_budget, self.max_jobs
        reasons = []
        if self.adaptive:
            memory, thermal = sample["memory_pressure"], sample["thermal"]
            if memory in ("warning", "critical"):
                reasons.append(f"Memory pressure {memory}")
            if thermal in ("serious", "critical"):
                reasons.append(f"Thermal state {thermal}")
            if (sample["swap_out_mb_s"] or 0) >= 8:
                reasons.append("Active swapping")
            if "critical" in (memory, thermal):
                return 0, 0, reasons
            if reasons:
                jobs = 1
            cpu = sample["cpu_percent"]
            if cpu is not None and cpu >= 85:
                reasons.append("High CPU use")
            elif cpu is None and (sample["load_1m"] or 0) >= self.cpu_count * 1.5:
                reasons.append("High system load")
            if (sample["gpu_percent"] or 0) >= 95:
                reasons.append("High GPU use")
            if reasons:
                threads, jobs = max(1, threads // 2), max(1, jobs // 2)
        return threads, jobs, reasons

    def _current(self):
        now = self._clock()
        if now - self._sampled >= 1:
            sample = self._measure(now)
            threads, jobs, reasons = self._budget(sample)
            self._resources = dict(sample, cpu_count=self.cpu_count, thread_budget=self.thread_budget,
                                   max_jobs=self.max_jobs, effective_threads=threads, effective_max_jobs=jobs,
                                   adaptive=self.adaptive, throttled=bool(reasons), reasons=reasons)
        return self._resources

    def snapshot(self):
        sample = self._current()
        return dict(sample, limits=self.limits.copy(), reasons=sample["reasons"].copy())

    def admit(self, job, running):
        """Return (granted threads, blocker) based on one consistent sample.

        Count all existing grants including cancelling jobs. A large request can
        shrink to a reduced machine budget but waits for other jobs to drain.
        """
        current = self._current()
        kind = job["kind"]
        requested = self.threads(kind, job.get("threads"))
        active = []
        reserved = 0
        for other in running:
            active.append(other["kind"])
            reserved += other["threads"]
        if len(active) >= current["effective_max_jobs"]:
            return 0, ", ".join(current["reasons"]) or "Shared job limit"
        if active.count(kind) >= self.limits[kind]:
            return 0, f"{kind.capitalize()} job limit"
        if kind in _BLENDER and sum(k in _BLENDER for k in active) >= self.limits["blender"]:
            return 0, "Shared Blender limit"
        if kind in _GPU and sum(k in _GPU for k in active) >= max(self.limits[k] for k in _GPU):
            return 0, "Shared GPU limit"
        budget = current["effective_threads"]
        grant = min(requested, budget)
        if reserved + grant > budget:
            return 0, "Shared thread budget"
        return grant, None

    def reason(self, job, running):
        return self.admit(job, running)[1]

    def can_start(self, job, running):
        return self.reason(job, running) is None
