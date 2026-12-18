"""Lifecycle and isolation of the local admission service and its supervisors."""
import concurrent.futures
import contextlib
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

import hub_compute_daemon as daemon
import hub_compute_policy as policy


def wait_until(predicate, seconds=30):
    # The poll returns as soon as the predicate holds, so a passing wait is
    # just as fast; the ceiling only bounds how long a stuck wait takes to
    # fail. A loaded machine can take more than five seconds to reap a
    # signalled daemon or job, so allow 30.
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if predicate():
            return
        time.sleep(.025)
    raise AssertionError("Timed out waiting for job state")


def _diag(pid):
    """Dump process state when a service-loss check fails on a runner."""
    ps = subprocess.run(["ps", "-o", "pid,ppid,stat,command", "-p", str(pid)],
                        capture_output=True, text=True).stdout.strip()
    print(f"diag pid={pid} sigterm_handler={signal.getsignal(signal.SIGTERM)} ps={ps!r}",
          file=sys.stderr)


class ComputeServiceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve() / "compute"
        config = {key: value for key, value in os.environ.items() if not key.startswith("HUB_COMPUTE_")}
        config.update(HUB_COMPUTE_HOME=str(self.root), HUB_COMPUTE_ADAPTIVE="0",
                      HUB_COMPUTE_THREADS="3", HUB_COMPUTE_MAX_JOBS="2")
        env = patch.dict(os.environ, config, clear=True)
        env.start()
        self.addCleanup(env.stop)
        self.addCleanup(self.stop)

    def stop(self):
        with contextlib.suppress(daemon.ComputeError):
            for job in daemon.request({"op": "jobs"}, autostart=False)["jobs"]:
                if job["status"] not in daemon.TERMINAL:
                    daemon.request({"op": "cancel", "id": job["id"]}, autostart=False)
                    self.finish(job["id"])
            daemon.request({"op": "shutdown"}, autostart=False)

    def submit(self, code, **options):
        return daemon.request(dict(op="submit", kind="mesh", cwd=str(self.root.parent),
                                   argv=[sys.executable, "-c", code], **options))["job"]["id"]

    def finish(self, job_id):
        job = daemon.request({"op": "wait", "id": job_id, "seconds": 8}, timeout=10)["job"]
        self.assertIn(job["status"], daemon.TERMINAL, job)
        return job

    def test_one_service_under_concurrent_cold_start_and_quick_restart(self):
        def status(_):
            return daemon.request({"op": "status"})["daemon_pid"]

        with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
            pids = set(pool.map(status, range(24)))
        self.assertEqual(len(pids), 1)
        self.assertEqual(stat.S_IMODE(self.root.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(daemon._endpoint(self.root, False).stat().st_mode), 0o600)
        daemon.request({"op": "pause"})
        daemon.request({"op": "shutdown"})
        with self.assertRaises(daemon.ComputeUnavailable):
            daemon.request({"op": "status"}, autostart=False)
        new = daemon.request({"op": "status"})
        self.assertNotIn(new["daemon_pid"], pids)
        self.assertTrue(new["paused"])

    def test_passive_query_and_untrusted_service_paths(self):
        with self.assertRaises(daemon.ComputeUnavailable):
            daemon.request({"op": "status"}, autostart=False)
        self.assertFalse(self.root.exists())
        self.root.symlink_to(self.root.parent, target_is_directory=True)
        with self.assertRaisesRegex(daemon.ComputeError, "private directory"):
            daemon.request({"op": "status"})
        self.root.unlink()
        self.root.mkdir(mode=0o700)
        self.root.chmod(0o755)
        with self.assertRaisesRegex(daemon.ComputeError, "private directory"):
            daemon.request({"op": "status"})
        self.root.chmod(0o700)
        original = self.root / "keep"
        original.write_text("preserved")
        (self.root / "daemon.lock").symlink_to(original)
        with self.assertRaises(daemon.ComputeError):
            daemon.request({"op": "status"})
        self.assertEqual(original.read_text(), "preserved")

    def test_malformed_packets_and_invalid_submissions_never_run(self):
        for raw in (b"not JSON\n", b'{"op":"status","version":99}\n',
                    b'{"op":"submit","version":1,"argv":["/bin/true"]}\n',
                    b"x" * (daemon.MAX_PACKET + 1)):
            with daemon._connect(True, 3) as conn:
                conn.sendall(raw)
                self.assertIn("error", json.loads(conn.recv(2048)))
        for invalid in ({"argv": []}, {"argv": [1]}, {"cwd": "relative"}, {"kind": "magic"},
                        {"threads": -1}, {"label": "\nsplit"}, {"env": {"A=B": "c"}},
                        {"inherit_env": 1}, {"artifacts": ["../outside"]}, {"timeout": -1}):
            with self.subTest(invalid=invalid), self.assertRaises(daemon.ComputeError):
                daemon.request({"op": "submit", "argv": [sys.executable], **invalid})
        with patch.dict(os.environ, HUB_COMPUTE_ACTIVE="1"), self.assertRaisesRegex(daemon.ComputeError, "Nested"):
            self.submit("pass")
        self.assertFalse(daemon.request({"op": "status"})["jobs"])

    def test_queue_cancellation_and_restart_never_replay_commands(self):
        daemon.request({"op": "pause"})
        never_run = self.root.parent / "should-not-exist"
        job_id = self.submit("open('should-not-exist', 'w').close()")
        with self.assertRaisesRegex(daemon.ComputeError, "active or queued"):
            daemon.request({"op": "shutdown"})
        for _ in range(2):
            job = daemon.request({"op": "cancel", "id": job_id})["job"]
            self.assertEqual((job["status"], job["exit_code"], job["started"]), ("cancelled", 130, None))
        pending = self.submit("open('should-not-exist', 'w').close()")
        pid = daemon.request({"op": "status"})["daemon_pid"]
        # SIGKILL, not SIGTERM: a runner can start this suite with SIGTERM
        # blocked or ignored, and both are inherited across fork/exec, so the
        # daemon would never act on it. SIGKILL is unmaskable and simulates
        # the same abrupt service loss; the daemon installs no SIGTERM
        # handler, so a default-disposition SIGTERM kills it identically.
        os.kill(pid, signal.SIGKILL)
        try:
            wait_until(lambda: not alive(pid))
        except AssertionError:
            _diag(pid)
            raise
        jobs = {job["id"]: job for job in daemon.request({"op": "resume"})["jobs"]}
        self.assertEqual(jobs[job_id]["status"], "cancelled")
        self.assertEqual(jobs[pending]["status"], "interrupted")
        self.assertFalse(never_run.exists())

    def test_caller_environment_and_large_output_are_private_and_bounded(self):
        program = ("import os,sys; print('x'*300000); print(os.getenv('PARENT_ONLY'),os.getenv('LOCAL'),"
                   "os.getenv('HUB_COMPUTE_THREADS'),os.getenv('OMP_NUM_THREADS'),os.getenv('HUB_COMPUTE_ACTIVE'))")
        with patch.dict(os.environ, PARENT_ONLY="private-value"):
            job_id = self.submit(program, env={"LOCAL": "child-only"}, inherit_env=False, threads=20)
        job = self.finish(job_id)
        self.assertEqual((job["exit_code"], job["threads"]), (0, 3))
        data = daemon.request({"op": "log", "id": job_id, "limit": daemon.TAIL})
        self.assertTrue(data["truncated"])
        self.assertEqual(len(data["output"]), daemon.TAIL)
        self.assertTrue(data["output"].endswith("None child-only 3 3 1\n"))
        self.assertEqual(daemon.request({"op": "log", "id": job_id, "limit": 2})["output"], "1\n")
        history = self.root / "jobs.json"
        self.assertEqual(stat.S_IMODE(history.stat().st_mode), 0o600)
        for text in (history.read_text(), json.dumps(daemon.request({"op": "jobs"}))):
            for secret in ("child-only", "private-value", "PARENT_ONLY", "argv", "print('x'*"):
                self.assertNotIn(secret, text)

    def test_job_with_grandchild_cancelled_even_if_it_ignores_termination(self):
        marker = self.root.parent / "descendant"
        program = ("import os,signal,subprocess,sys,time; signal.signal(signal.SIGTERM,signal.SIG_IGN); "
                   "child=subprocess.Popen([sys.executable, '-c', 'import time;time.sleep(20)']); "
                   "open('descendant','w').write(str(child.pid)); time.sleep(20)")
        job_id = self.submit(program, timeout=8)
        wait_until(lambda: marker.is_file() and marker.stat().st_size)
        descendant = int(marker.read_text())
        self.assertTrue(alive(descendant))
        daemon.request({"op": "cancel", "id": job_id})
        self.assertEqual(self.finish(job_id)["status"], "cancelled")
        wait_until(lambda: not alive(descendant))

    def test_lost_service_stops_running_work_and_never_replays_it(self):
        path = self.root.parent / "ran"
        job_id = self.submit("import os,time; open('ran','a').write(str(os.getpid())+'\\n'); time.sleep(12)")
        wait_until(lambda: path.is_file() and path.stat().st_size)
        pid = int(path.read_text())
        server = daemon.request({"op": "status"})["daemon_pid"]
        os.kill(server, signal.SIGKILL)  # unmaskable; see the queue test above
        try:
            wait_until(lambda: not alive(pid))
        except AssertionError:
            _diag(pid)
            _diag(server)
            raise
        job = self.finish(job_id)
        if (job["status"], job["exit_code"]) != ("interrupted", 75):
            _diag(server)
        self.assertEqual((job["status"], job["exit_code"]), ("interrupted", 75))
        self.assertEqual(path.read_text(), f"{pid}\n")

    def test_timeout_failure_and_missing_executable_are_distinct(self):
        timeout = self.finish(self.submit("import time;time.sleep(5)", timeout=.15))
        self.assertEqual((timeout["status"], timeout["exit_code"]), ("timed_out", 124))
        failure = self.finish(self.submit("raise SystemExit(42)"))
        self.assertEqual((failure["status"], failure["exit_code"]), ("failed", 42))
        missing = daemon.request({"op": "submit", "argv": [str(self.root / "missing")]})["job"]
        self.assertEqual(self.finish(missing["id"])["exit_code"], 127)

    def test_queue_holds_under_critical_pressure_and_uses_updated_grant(self):
        self.root.mkdir(mode=0o700)
        sample = {"memory_pressure": "critical"}
        clock = [0]
        limits = policy.Policy(env={"HUB_COMPUTE_THREADS": "6"}, cpu_count=10,
                               probe=sample.copy, clock=lambda: clock[0])
        queue = daemon._Queue(self.root, limits)
        with queue.changed:
            job = queue._new({"kind": "heavy", "threads": 5, "label": "A", "cwd": str(self.root), "artifacts": []})
            queue.ready.add(job["id"])
            queue._admit()
            self.assertEqual(job["status"], "queued")
            self.assertIn("critical", job["reason"])
            sample["memory_pressure"] = "warning"
            clock[0] = 2
            queue._admit()
            self.assertEqual((job["status"], job["threads"]), ("running", 3))
            self.assertEqual(daemon._child_env({"env": {}, "inherit_env": False}, job)["HUB_COMPUTE_THREADS"], "3")


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True
