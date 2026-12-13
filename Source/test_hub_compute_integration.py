"""Independent end-to-end and stress integration tests for hub-compute.

Exercises the real Unix-socket daemon, resource policy engine, CLI and shell
launcher, Swift Compute inspector JSON contract, process-group cleanup, crash
recovery, and (when available on the host) real headless Blender and
visual-verify (vv) workflows.
"""
from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SOURCE = Path(__file__).resolve().parent
ROOT = SOURCE.parent
LAUNCHER = ROOT / "scripts" / "hub-compute"
CLI_SCRIPT = SOURCE / "hub_compute.py"

if str(SOURCE) not in sys.path:
    sys.path.insert(0, str(SOURCE))

import hub_compute_daemon as daemon_mod  # noqa: E402
import hub_compute_policy as policy_mod  # noqa: E402


def _find_blender() -> str | None:
    candidates = [
        os.environ.get("BLENDER_BIN") or "",
        "/Applications/Blender.app/Contents/MacOS/Blender",
        shutil.which("blender") or "",
    ]
    for candidate in candidates:
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def _find_vv() -> str | None:
    candidates = [
        str(Path.home() / ".agents" / "skills" / "visual-verify" / "scripts" / "vv"),
        str(Path.home() / ".local" / "bin" / "vv"),
        shutil.which("vv") or "",
    ]
    for candidate in candidates:
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _wait_until(predicate, *, timeout: float = 10.0, step: float = 0.05) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(step)
    return bool(predicate())


def _socket_fallback_dir(home: Path) -> Path:
    digest = hashlib.sha256(os.fsencode(home.resolve())).hexdigest()[:24]
    return Path("/tmp") / f"hub-compute-{os.getuid()}-{digest}"


def _clean_env(home: Path, **overrides: str) -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("HUB_COMPUTE_")}
    env["HUB_COMPUTE_HOME"] = str(home)
    env["HUB_COMPUTE_ADAPTIVE"] = "0"
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env.update(overrides)
    return env


def _run_cmd(
    argv: list[str],
    *,
    env: dict[str, str],
    cwd: Path | None = None,
    timeout: float = 30.0,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        cwd=str(cwd) if cwd else None,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


class ComputeIntegrationBase(unittest.TestCase):
    """Base test case providing an isolated private 0700 HUB_COMPUTE_HOME."""

    def setUp(self) -> None:
        self._homes: list[Path] = []
        self._extra_pids: list[int] = []
        self.home = self._make_home("hub-compute-it-")
        self.work = Path(tempfile.mkdtemp(prefix="hub-compute-work-"))
        self.addCleanup(self._cleanup_all)

    def _make_home(self, prefix: str) -> Path:
        path = Path(tempfile.mkdtemp(prefix=prefix))
        os.chmod(path, 0o700)
        self._homes.append(path)
        return path

    def _shutdown_home(self, home: Path) -> None:
        env = _clean_env(home)
        status = _run_cmd([sys.executable, "-B", str(CLI_SCRIPT), "status", "--json"], env=env, timeout=10)
        daemon_pid = None
        if status.returncode == 0:
            try:
                payload = json.loads(status.stdout)
            except json.JSONDecodeError:
                payload = {}
            daemon_pid = payload.get("daemon_pid")
            for job in payload.get("jobs") or []:
                if job.get("status") not in daemon_mod.TERMINAL:
                    _run_cmd(
                        [sys.executable, "-B", str(CLI_SCRIPT), "cancel", str(job["id"]), "--json"],
                        env=env,
                        timeout=5,
                    )
            _wait_until(
                lambda: self._is_idle_or_down(env),
                timeout=5.0,
                step=0.05,
            )
            _run_cmd([sys.executable, "-B", str(CLI_SCRIPT), "shutdown", "--json"], env=env, timeout=5)
        if isinstance(daemon_pid, int) and daemon_pid > 0:
            if not _wait_until(lambda: not _pid_alive(daemon_pid), timeout=2.0, step=0.05):
                for sig in (signal.SIGTERM, signal.SIGKILL):
                    try:
                        os.kill(daemon_pid, sig)
                    except ProcessLookupError:
                        break
                    if _wait_until(lambda: not _pid_alive(daemon_pid), timeout=1.0, step=0.05):
                        break
        fallback = _socket_fallback_dir(home)
        if fallback.exists():
            shutil.rmtree(fallback, ignore_errors=True)

    @staticmethod
    def _is_idle_or_down(env: dict[str, str]) -> bool:
        res = _run_cmd([sys.executable, "-B", str(CLI_SCRIPT), "status", "--json"], env=env, timeout=5)
        if res.returncode != 0:
            return True
        try:
            data = json.loads(res.stdout)
        except json.JSONDecodeError:
            return True
        counts = data.get("counts") or {}
        return (counts.get("queued", 0) + counts.get("running", 0) + counts.get("cancelling", 0)) == 0

    def _cleanup_all(self) -> None:
        for home in reversed(self._homes):
            try:
                self._shutdown_home(home)
            except Exception:
                pass
        for pid in self._extra_pids:
            if _pid_alive(pid):
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
        for home in reversed(self._homes):
            shutil.rmtree(home, ignore_errors=True)
        shutil.rmtree(self.work, ignore_errors=True)

    def cli(
        self,
        *args: str,
        env: dict[str, str] | None = None,
        use_launcher: bool = True,
        cwd: Path | None = None,
        timeout: float = 30.0,
    ) -> subprocess.CompletedProcess[str]:
        argv = [str(LAUNCHER), *args] if use_launcher else [sys.executable, "-B", str(CLI_SCRIPT), *args]
        return _run_cmd(argv, env=env or _clean_env(self.home), cwd=cwd, timeout=timeout)


class LifecycleAndInstallIntegrationTests(ComputeIntegrationBase):
    def test_passive_queries_never_autostart_and_return_standby_exit_3(self) -> None:
        env = _clean_env(self.home)
        for cmd in (
            ("status", "--json"),
            ("jobs", "--json"),
            ("get", "nonexistent", "--json"),
            ("cancel", "nonexistent", "--json"),
            ("log", "nonexistent", "--json"),
            ("shutdown", "--json"),
        ):
            with self.subTest(cmd=cmd):
                res = self.cli(*cmd, env=env)
                self.assertEqual(res.returncode, 3, res.stderr)
                parsed = json.loads(res.stdout)
                self.assertIs(parsed["running"], False)
                self.assertTrue(isinstance(parsed.get("error"), str) and parsed["error"])

        plain = self.cli("status", env=env)
        self.assertEqual(plain.returncode, 3)
        self.assertEqual(plain.stdout, "")
        self.assertIn("unavailable", plain.stderr.lower())
        self.assertFalse((self.home / "compute.sock").exists())
        self.assertFalse((self.home / "daemon.lock").exists())

    def test_launcher_install_uninstall_and_symlink_roundtrip(self) -> None:
        bin_dir = self.work / "bin"
        env = _clean_env(self.home)

        res = self.cli("install", "--dir", str(bin_dir), env=env)
        self.assertEqual(res.returncode, 0, res.stderr)
        link = bin_dir / "hub-compute"
        self.assertTrue(link.is_symlink())
        self.assertEqual(link.resolve(), LAUNCHER.resolve())

        again = self.cli("install", "--dir", str(bin_dir), env=env)
        self.assertEqual(again.returncode, 0)
        self.assertIn("already installed", again.stdout)

        # Execute live daemon lifecycle strictly through the installed symlink.
        started = _run_cmd([str(link), "start", "--json"], env=env)
        self.assertEqual(started.returncode, 0, started.stderr)
        snap = json.loads(started.stdout)
        self.assertEqual(snap["version"], daemon_mod.VERSION)
        self.assertIs(snap["paused"], False)
        self.assertGreater(snap["daemon_pid"], 0)

        ran = _run_cmd(
            [str(link), "run", "generic", "--", sys.executable, "-c", "print('symlink-run-ok')"],
            env=env,
        )
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(ran.stdout.strip(), "symlink-run-ok")

        stopped = _run_cmd([str(link), "shutdown", "--json"], env=env)
        self.assertEqual(stopped.returncode, 0, stopped.stderr)
        self.assertIs(json.loads(stopped.stdout)["stopped"], True)
        self.assertTrue(_wait_until(lambda: not _pid_alive(snap["daemon_pid"]), timeout=5.0))

        # Foreign file guard on install/uninstall.
        uninstalled = self.cli("uninstall", "--dir", str(bin_dir), env=env)
        self.assertEqual(uninstalled.returncode, 0, uninstalled.stderr)
        self.assertFalse(link.exists())

        link.write_text("#!/bin/sh\necho foreign\n")
        self.assertNotEqual(self.cli("install", "--dir", str(bin_dir), env=env).returncode, 0)
        self.assertNotEqual(self.cli("uninstall", "--dir", str(bin_dir), env=env).returncode, 0)
        self.assertEqual(self.cli("install", "--dir", str(bin_dir), "--force", env=env).returncode, 0)
        self.assertTrue(link.is_symlink())
        self.assertEqual(self.cli("uninstall", "--dir", str(bin_dir), env=env).returncode, 0)

    def test_long_state_dir_socket_fallback_and_unsafe_permissions_rejected(self) -> None:
        long_home = self.home / ("nested_" + "a" * 45) / ("state_" + "b" * 45)
        long_home.mkdir(parents=True, mode=0o700)
        os.chmod(long_home, 0o700)
        self.assertGreater(len(os.fsencode(str(long_home / "compute.sock"))), 100)
        self._homes.append(long_home)

        env = _clean_env(long_home)
        res = self.cli("run", "generic", "--", sys.executable, "-c", "print('long-home-ok')", env=env)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), "long-home-ok")
        fallback_dir = _socket_fallback_dir(long_home)
        self.assertTrue((fallback_dir / "compute.sock").exists())

        # World/group-readable HUB_COMPUTE_HOME must be rejected.
        unsafe_home = self.work / "unsafe-home"
        unsafe_home.mkdir(mode=0o755)
        os.chmod(unsafe_home, 0o755)
        bad = self.cli("start", "--json", env=_clean_env(unsafe_home))
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("0700", (bad.stdout + bad.stderr))


class ConcurrencyAndBudgetStressTests(ComputeIntegrationBase):
    def test_multi_agent_flood_enforces_shared_caps_and_thread_env(self) -> None:
        env = _clean_env(
            self.home,
            HUB_COMPUTE_ADAPTIVE="0",
            HUB_COMPUTE_THREADS="4",
            HUB_COMPUTE_MAX_JOBS="3",
            HUB_COMPUTE_LIMIT_BLENDER="2",
            HUB_COMPUTE_LIMIT_HEAVY="1",
            HUB_COMPUTE_LIMIT_RENDER="1",
            HUB_COMPUTE_LIMIT_CAPTURE="1",
            HUB_COMPUTE_LIMIT_VERIFY="2",
            HUB_COMPUTE_LIMIT_MESH="3",
        )
        # Boot the daemon once with deterministic limits.
        boot = self.cli("start", "--json", env=env)
        self.assertEqual(boot.returncode, 0, boot.stderr)
        snap = json.loads(boot.stdout)
        self.assertEqual(snap["resources"]["thread_budget"], 4)
        self.assertEqual(snap["resources"]["max_jobs"], 3)

        ledger = self.work / "ledger.jsonl"
        lock_path = self.work / "ledger.lock"
        worker_script = self.work / "stress_worker.py"
        worker_script.write_text(
            "import fcntl, json, os, sys, time\n"
            "ledger_path, lock_path, kind, tag = sys.argv[1:5]\n"
            "def record(event):\n"
            "    with open(lock_path, 'a+') as lf:\n"
            "        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)\n"
            "        with open(ledger_path, 'a', encoding='utf-8') as out:\n"
            "            out.write(json.dumps(event) + '\\n')\n"
            "            out.flush()\n"
            "        fcntl.flock(lf.fileno(), fcntl.LOCK_UN)\n"
            "env = {k: os.environ.get(k) for k in (\n"
            "    'HUB_COMPUTE_ACTIVE', 'HUB_COMPUTE_JOB_ID', 'HUB_COMPUTE_THREADS',\n"
            "    'OMP_NUM_THREADS', 'OPENBLAS_NUM_THREADS', 'VECLIB_MAXIMUM_THREADS',\n"
            "    'MKL_NUM_THREADS', 'NUMEXPR_NUM_THREADS')}\n"
            "record({'event': 'start', 'kind': kind, 'tag': tag, 'pid': os.getpid(), 'env': env})\n"
            "time.sleep(0.18)\n"
            "record({'event': 'end', 'kind': kind, 'tag': tag, 'pid': os.getpid(), 'env': env})\n"
            "print(f'DONE {tag}')\n",
            encoding="utf-8",
        )

        # Mix background submit --wait and synchronous foreground run across 14 jobs,
        # including a heavy job requesting 99 threads (must clamp to budget 4).
        specs: list[tuple[str, str, int | None, str]] = [
            ("submit", "blender", None, "b1"),
            ("run", "blender", None, "b2"),
            ("submit", "blender", None, "b3"),
            ("submit", "heavy", 99, "h1"),
            ("run", "render", 2, "r1"),
            ("submit", "render", 2, "r2"),
            ("run", "capture", 1, "c1"),
            ("submit", "capture", 1, "c2"),
            ("submit", "verify", 1, "v1"),
            ("run", "verify", 1, "v2"),
            ("submit", "verify", 1, "v3"),
            ("submit", "mesh", None, "m1"),
            ("run", "mesh", None, "m2"),
            ("submit", "mesh", None, "m3"),
        ]

        def launch(spec: tuple[str, str, int | None, str]) -> tuple[str, subprocess.CompletedProcess[str]]:
            mode, kind, req_threads, tag = spec
            cmd = [mode, kind, "--label", f"stress-{tag}"]
            if req_threads is not None:
                cmd += ["--threads", str(req_threads)]
            if mode == "submit":
                cmd += ["--wait"]
            cmd += ["--", sys.executable, str(worker_script), str(ledger), str(lock_path), kind, tag]
            return tag, self.cli(*cmd, env=env, timeout=60.0)

        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(launch, specs))

        for tag, proc in results:
            self.assertEqual(proc.returncode, 0, f"{tag} failed: stdout={proc.stdout!r} stderr={proc.stderr!r}")

        events = [json.loads(line) for line in ledger.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertEqual(len(events), len(specs) * 2)

        active: dict[str, tuple[str, int]] = {}
        peak_jobs = 0
        seen_tags: set[str] = set()
        heavy_threads = None

        for ev in events:
            tag = ev["tag"]
            kind = ev["kind"]
            jenv = ev["env"]
            if ev["event"] == "start":
                seen_tags.add(tag)
                self.assertEqual(jenv["HUB_COMPUTE_ACTIVE"], "1")
                self.assertTrue(jenv["HUB_COMPUTE_JOB_ID"])
                granted = int(jenv["HUB_COMPUTE_THREADS"])
                self.assertGreaterEqual(granted, 1)
                self.assertLessEqual(granted, 4)
                for blas_key in (
                    "OMP_NUM_THREADS",
                    "OPENBLAS_NUM_THREADS",
                    "VECLIB_MAXIMUM_THREADS",
                    "MKL_NUM_THREADS",
                    "NUMEXPR_NUM_THREADS",
                ):
                    self.assertEqual(jenv[blas_key], str(granted), f"{tag}: {blas_key} mismatch")
                if tag == "h1":
                    heavy_threads = granted
                active[tag] = (kind, granted)
                peak_jobs = max(peak_jobs, len(active))

                # Enforce all shared and per-class admission invariants at every overlap instant.
                total_jobs = len(active)
                total_threads = sum(t for _, t in active.values())
                blender_group = sum(1 for k, _ in active.values() if k in {"blender", "heavy", "render"})
                gpu_group = sum(1 for k, _ in active.values() if k in {"render", "capture"})
                verify_count = sum(1 for k, _ in active.values() if k == "verify")
                mesh_count = sum(1 for k, _ in active.values() if k == "mesh")

                self.assertLessEqual(total_jobs, 3, f"max_jobs exceeded: {active}")
                self.assertLessEqual(total_threads, 4, f"thread_budget exceeded: {active}")
                self.assertLessEqual(blender_group, 2, f"shared blender cap exceeded: {active}")
                self.assertLessEqual(gpu_group, 1, f"shared GPU cap exceeded: {active}")
                self.assertLessEqual(verify_count, 2, f"verify cap exceeded: {active}")
                self.assertLessEqual(mesh_count, 3, f"mesh cap exceeded: {active}")
            else:
                active.pop(tag)

        self.assertEqual(active, {})
        self.assertEqual(seen_tags, {tag for _, _, _, tag in specs})
        self.assertEqual(heavy_threads, 4, "heavy --threads 99 should clamp to shared thread budget 4")
        self.assertGreaterEqual(peak_jobs, 2, "workload should overlap concurrently within budget")


class ForegroundRunAndRecursionTests(ComputeIntegrationBase):
    def test_foreground_run_preserves_stdio_cwd_env_and_nonzero_exit(self) -> None:
        env = _clean_env(self.home)
        sub_cwd = self.work / "nested-cwd"
        sub_cwd.mkdir()
        artifact = sub_cwd / "out.txt"

        code = (
            "import os, sys\n"
            "sys.stdout.write(f'OUT|{os.path.realpath(os.getcwd())}|{os.environ.get(\"MY_FLAG\")}\\n')\n"
            "sys.stderr.write('ERR|detail-line\\n')\n"
            "sys.exit(42)\n"
        )
        res = self.cli(
            "run",
            "verify",
            "--label",
            "fg-nonzero",
            "--cwd",
            str(sub_cwd),
            "--env",
            "MY_FLAG=alpha99",
            "--artifact",
            str(artifact),
            "--",
            sys.executable,
            "-c",
            code,
            env=env,
        )
        self.assertEqual(res.returncode, 42)
        self.assertEqual(res.stdout, f"OUT|{os.path.realpath(str(sub_cwd))}|alpha99\n")
        self.assertEqual(res.stderr, "ERR|detail-line\n")

        jobs_res = self.cli("jobs", "--json", env=env)
        self.assertEqual(jobs_res.returncode, 0)
        jobs = json.loads(jobs_res.stdout)["jobs"]
        self.assertEqual(len(jobs), 1)
        job = jobs[0]
        self.assertEqual(job["label"], "fg-nonzero")
        self.assertEqual(job["status"], "failed")
        self.assertEqual(job["exit_code"], 42)
        self.assertIs(job["foreground"], True)
        self.assertEqual(job["artifacts"], [os.path.abspath(str(artifact))])

    def test_foreground_run_prequeue_127_and_126_do_not_start_daemon(self) -> None:
        env = _clean_env(self.home)
        missing = self.cli("run", "generic", "--", "definitely_not_a_real_binary_hub_compute_test", env=env)
        self.assertEqual(missing.returncode, 127)
        self.assertEqual(self.cli("status", "--json", env=env).returncode, 3)

        non_exec = self.work / "not_executable.sh"
        non_exec.write_text("#!/bin/sh\necho nope\n", encoding="utf-8")
        os.chmod(non_exec, 0o644)
        denied = self.cli("run", "generic", "--", str(non_exec), env=env)
        self.assertEqual(denied.returncode, 126)
        self.assertEqual(self.cli("status", "--json", env=env).returncode, 3)

    def test_nested_run_bypasses_queue_and_nested_submit_is_refused(self) -> None:
        env = _clean_env(self.home, HUB_COMPUTE_MAX_JOBS="1", HUB_COMPUTE_THREADS="2")
        self.assertEqual(self.cli("start", "--json", env=env).returncode, 0)

        outer_script = self.work / "outer_nested.py"
        outer_script.write_text(
            "import json, os, subprocess, sys\n"
            "launcher = sys.argv[1]\n"
            "parent_id = os.environ['HUB_COMPUTE_JOB_ID']\n"
            "inner_run = subprocess.run(\n"
            "    [launcher, 'run', 'generic', '--', sys.executable, '-c',\n"
            "     'import os, json; print(json.dumps({\"id\": os.environ.get(\"HUB_COMPUTE_JOB_ID\"), \"active\": os.environ.get(\"HUB_COMPUTE_ACTIVE\")}))'],\n"
            "    capture_output=True, text=True, timeout=15,\n"
            ")\n"
            "inner_submit = subprocess.run(\n"
            "    [launcher, 'submit', 'generic', '--', sys.executable, '-c', 'print(\"bad\")'],\n"
            "    capture_output=True, text=True, timeout=15,\n"
            ")\n"
            "print(json.dumps({\n"
            "    'parent_id': parent_id,\n"
            "    'inner_run_rc': inner_run.returncode,\n"
            "    'inner_run_out': inner_run.stdout.strip(),\n"
            "    'inner_submit_rc': inner_submit.returncode,\n"
            "    'inner_submit_err': inner_submit.stderr.strip(),\n"
            "}))\n",
            encoding="utf-8",
        )
        res = self.cli("run", "verify", "--", sys.executable, str(outer_script), str(LAUNCHER), env=env, timeout=20)
        self.assertEqual(res.returncode, 0, res.stderr)
        report = json.loads(res.stdout)
        self.assertEqual(report["inner_run_rc"], 0)
        inner_payload = json.loads(report["inner_run_out"])
        self.assertEqual(inner_payload["id"], report["parent_id"])
        self.assertEqual(inner_payload["active"], "1")
        self.assertNotEqual(report["inner_submit_rc"], 0)
        self.assertIn("nested", report["inner_submit_err"].lower())

        jobs = json.loads(self.cli("jobs", "--json", env=env).stdout)["jobs"]
        self.assertEqual(len(jobs), 1, "nested run/submit must not create additional queue entries")

    def test_foreground_sigint_cancels_job_and_reaps_grandchild_group(self) -> None:
        env = _clean_env(self.home)
        marker = self.work / "fg_pids.json"
        spawn_script = self.work / "spawn_tree.py"
        spawn_script.write_text(
            "import json, os, pathlib, subprocess, sys, time\n"
            "marker = pathlib.Path(sys.argv[1])\n"
            "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])\n"
            "tmp = marker.with_suffix('.tmp')\n"
            "tmp.write_text(json.dumps({'leader': os.getpid(), 'grandchild': child.pid}))\n"
            "tmp.replace(marker)\n"
            "time.sleep(60)\n",
            encoding="utf-8",
        )
        proc = subprocess.Popen(
            [str(LAUNCHER), "run", "generic", "--label", "fg-sigint", "--", sys.executable, str(spawn_script), str(marker)],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            self.assertTrue(_wait_until(marker.exists, timeout=10.0), "foreground job never started")
            pids = json.loads(marker.read_text(encoding="utf-8"))
            self._extra_pids.extend([pids["leader"], pids["grandchild"]])
            proc.send_signal(signal.SIGINT)
            _, stderr = proc.communicate(timeout=15)
            self.assertEqual(proc.returncode, 130, stderr)
            self.assertTrue(_wait_until(lambda: not _pid_alive(pids["leader"]), timeout=5.0))
            self.assertTrue(_wait_until(lambda: not _pid_alive(pids["grandchild"]), timeout=5.0))
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)

        jobs = json.loads(self.cli("jobs", "--json", env=env).stdout)["jobs"]
        self.assertEqual(jobs[0]["status"], "cancelled")
        self.assertEqual(jobs[0]["exit_code"], 130)


class QueueControlTimeoutLogsAndCrashRecoveryTests(ComputeIntegrationBase):
    def test_pause_cancel_queued_refuse_busy_shutdown_and_resume_drains(self) -> None:
        env = _clean_env(self.home)
        paused = self.cli("pause", "--json", env=env)
        self.assertEqual(paused.returncode, 0, paused.stderr)
        self.assertIs(json.loads(paused.stdout)["paused"], True)

        j1 = json.loads(
            self.cli("submit", "generic", "--label", "q1", "--json", "--", sys.executable, "-c", "print('j1')", env=env).stdout
        )["job"]["id"]
        j2 = json.loads(
            self.cli("submit", "generic", "--label", "q2", "--json", "--", sys.executable, "-c", "print('j2')", env=env).stdout
        )["job"]["id"]

        # While paused, both jobs remain queued with explicit reason and shutdown is refused.
        time.sleep(0.25)
        active_snap = json.loads(self.cli("jobs", "--active", "--json", env=env).stdout)
        by_id = {j["id"]: j for j in active_snap["jobs"]}
        self.assertEqual(by_id[j1]["status"], "queued")
        self.assertEqual(by_id[j2]["status"], "queued")
        self.assertEqual(by_id[j1]["reason"], "Queue paused")
        self.assertEqual(by_id[j2]["reason"], "Queue paused")

        busy_stop = self.cli("shutdown", "--json", env=env)
        self.assertNotEqual(busy_stop.returncode, 0)

        # Cancel queued j1 immediately.
        cancelled = self.cli("cancel", j1, "--json", env=env)
        self.assertEqual(cancelled.returncode, 0, cancelled.stderr)
        self.assertEqual(json.loads(cancelled.stdout)["job"]["status"], "cancelled")
        self.assertEqual(json.loads(cancelled.stdout)["job"]["exit_code"], 130)

        # Resume lets j2 run and complete cleanly.
        resumed = self.cli("resume", "--json", env=env)
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        self.assertIs(json.loads(resumed.stdout)["paused"], False)

        waited = self.cli("wait", j2, "--timeout", "15", "--json", env=env)
        self.assertEqual(waited.returncode, 0, waited.stderr)
        self.assertEqual(json.loads(waited.stdout)["job"]["status"], "succeeded")
        log2 = json.loads(self.cli("log", j2, "--json", env=env).stdout)
        self.assertIn("j2", log2["output"])
        self.assertIs(log2["truncated"], False)

        # Now idle -> shutdown succeeds.
        stop = self.cli("shutdown", "--json", env=env)
        self.assertEqual(stop.returncode, 0, stop.stderr)
        self.assertIs(json.loads(stop.stdout)["stopped"], True)

    def test_cancel_running_and_timeout_reap_process_groups(self) -> None:
        env = _clean_env(self.home)
        spawn_script = self.work / "spawn_bg.py"
        spawn_script.write_text(
            "import json, os, pathlib, subprocess, sys, time\n"
            "marker = pathlib.Path(sys.argv[1])\n"
            "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])\n"
            "tmp = marker.with_suffix('.tmp')\n"
            "tmp.write_text(json.dumps({'leader': os.getpid(), 'grandchild': child.pid}))\n"
            "tmp.replace(marker)\n"
            "time.sleep(60)\n",
            encoding="utf-8",
        )

        # 1) Cancel running background job.
        m_cancel = self.work / "cancel_pids.json"
        sub = self.cli(
            "submit", "generic", "--label", "bg-cancel", "--json", "--",
            sys.executable, str(spawn_script), str(m_cancel),
            env=env,
        )
        self.assertEqual(sub.returncode, 0, sub.stderr)
        job_id = json.loads(sub.stdout)["job"]["id"]
        self.assertTrue(_wait_until(m_cancel.exists, timeout=10.0), "bg-cancel never started")
        cancel_pids = json.loads(m_cancel.read_text(encoding="utf-8"))
        self._extra_pids.extend([cancel_pids["leader"], cancel_pids["grandchild"]])

        # Wait timeout while still running must exit 124 without killing the job.
        short_wait = self.cli("wait", job_id, "--timeout", "0.15", env=env)
        self.assertEqual(short_wait.returncode, 124)

        self.assertEqual(self.cli("cancel", job_id, "--json", env=env).returncode, 0)
        waited = self.cli("wait", job_id, "--timeout", "15", "--json", env=env)
        self.assertEqual(waited.returncode, 130, waited.stderr)
        self.assertEqual(json.loads(waited.stdout)["job"]["status"], "cancelled")
        self.assertTrue(_wait_until(lambda: not _pid_alive(cancel_pids["leader"]), timeout=5.0))
        self.assertTrue(_wait_until(lambda: not _pid_alive(cancel_pids["grandchild"]), timeout=5.0))

        # 2) Timeout background job with --wait.
        m_timeout = self.work / "timeout_pids.json"
        timed = self.cli(
            "submit", "generic", "--label", "bg-timeout", "--timeout", "0.7", "--wait", "--json", "--",
            sys.executable, str(spawn_script), str(m_timeout),
            env=env,
            timeout=20.0,
        )
        self.assertEqual(timed.returncode, 124, timed.stderr)
        timed_job = json.loads(timed.stdout)["job"]
        self.assertEqual(timed_job["status"], "timed_out")
        self.assertEqual(timed_job["exit_code"], 124)
        if m_timeout.exists():
            t_pids = json.loads(m_timeout.read_text(encoding="utf-8"))
            self._extra_pids.extend([t_pids["leader"], t_pids["grandchild"]])
            self.assertTrue(_wait_until(lambda: not _pid_alive(t_pids["leader"]), timeout=5.0))
            self.assertTrue(_wait_until(lambda: not _pid_alive(t_pids["grandchild"]), timeout=5.0))

    def test_background_log_caps_at_64kib_and_supports_tail_limit(self) -> None:
        env = _clean_env(self.home)
        noisy = (
            "print('HEAD_SENTINEL_FIRST_LINE')\n"
            "for i in range(1600):\n"
            "    print(f'LINE-{i:04d}-' + 'x' * 60)\n"
            "print('TAIL_SENTINEL_FINAL_LINE')\n"
        )
        res = self.cli(
            "submit", "generic", "--label", "noisy-log", "--wait", "--json", "--",
            sys.executable, "-c", noisy,
            env=env,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        job_id = json.loads(res.stdout)["job"]["id"]

        full_log = json.loads(self.cli("log", job_id, "--limit", "65536", "--json", env=env).stdout)
        self.assertIs(full_log["truncated"], True)
        self.assertLessEqual(len(full_log["output"].encode("utf-8")), 65536)
        self.assertIn("TAIL_SENTINEL_FINAL_LINE", full_log["output"])
        self.assertNotIn("HEAD_SENTINEL_FIRST_LINE", full_log["output"])

        small_log = json.loads(self.cli("log", job_id, "--limit", "128", "--json", env=env).stdout)
        self.assertIs(small_log["truncated"], True)
        self.assertLessEqual(len(small_log["output"].encode("utf-8")), 128)
        self.assertIn("TAIL_SENTINEL_FINAL_LINE", small_log["output"])

    def test_daemon_sigkill_marks_inflight_interrupted_without_replaying(self) -> None:
        env = _clean_env(self.home)
        runs_file = self.work / "runs.log"
        started_marker = self.work / "crash_started.json"
        script = self.work / "once_only.py"
        script.write_text(
            "import json, os, pathlib, sys, time\n"
            "runs, marker = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])\n"
            "with runs.open('a', encoding='utf-8') as f:\n"
            "    f.write(f'{os.getpid()}\\n')\n"
            "    f.flush()\n"
            "tmp = marker.with_suffix('.tmp')\n"
            "tmp.write_text(json.dumps({'pid': os.getpid()}))\n"
            "tmp.replace(marker)\n"
            "time.sleep(30)\n",
            encoding="utf-8",
        )
        sub = self.cli(
            "submit", "generic", "--label", "crash-victim", "--json", "--",
            sys.executable, str(script), str(runs_file), str(started_marker),
            env=env,
        )
        self.assertEqual(sub.returncode, 0, sub.stderr)
        job_id = json.loads(sub.stdout)["job"]["id"]
        self.assertTrue(_wait_until(started_marker.exists, timeout=10.0), "crash-victim never started")
        child_pid = json.loads(started_marker.read_text(encoding="utf-8"))["pid"]
        self._extra_pids.append(child_pid)

        status_before = json.loads(self.cli("status", "--json", env=env).stdout)
        old_daemon_pid = status_before["daemon_pid"]
        os.kill(old_daemon_pid, signal.SIGKILL)
        self.assertTrue(_wait_until(lambda: not _pid_alive(old_daemon_pid), timeout=5.0))
        # Supervisor detects socket disconnect and terminates the running child group.
        self.assertTrue(_wait_until(lambda: not _pid_alive(child_pid), timeout=5.0))

        # Restarting the daemon reloads history, marks prior active job interrupted, and never replays it.
        reboot = self.cli("start", "--json", env=env)
        self.assertEqual(reboot.returncode, 0, reboot.stderr)
        after = json.loads(reboot.stdout)
        self.assertNotEqual(after["daemon_pid"], old_daemon_pid)
        by_id = {j["id"]: j for j in after["jobs"]}
        self.assertEqual(by_id[job_id]["status"], "interrupted")
        self.assertEqual(by_id[job_id]["exit_code"], 75)
        self.assertIsNone(by_id[job_id]["pid"])
        self.assertEqual(len(runs_file.read_text(encoding="utf-8").splitlines()), 1)


class SwiftInspectorContractTests(ComputeIntegrationBase):
    """Validates the exact CLI JSON schema decoded by Source/ChatCompute.swift."""

    def test_swift_inspector_commands_and_adaptive_telemetry_contract(self) -> None:
        # Match Carbon's Swift runner: python -B Source/hub_compute.py with adaptive probes enabled.
        env = _clean_env(self.home, HUB_COMPUTE_ADAPTIVE="1")

        down = self.cli("jobs", "--json", env=env, use_launcher=False)
        self.assertEqual(down.returncode, 3)
        down_json = json.loads(down.stdout)
        self.assertIs(down_json["running"], False)
        self.assertIsInstance(down_json["error"], str)

        sub = self.cli(
            "submit", "verify", "--label", "inspector-smoke", "--wait", "--json", "--",
            sys.executable, "-c", "print('inspector-log-line')",
            env=env,
            use_launcher=False,
        )
        self.assertEqual(sub.returncode, 0, sub.stderr)
        job_id = json.loads(sub.stdout)["job"]["id"]

        jobs_res = self.cli("jobs", "--json", env=env, use_launcher=False)
        self.assertEqual(jobs_res.returncode, 0, jobs_res.stderr)
        snap = json.loads(jobs_res.stdout)
        self.assertEqual(snap["version"], 1)
        self.assertIsInstance(snap["daemon_pid"], int)
        self.assertGreater(snap["daemon_pid"], 0)
        self.assertIsInstance(snap["paused"], bool)
        self.assertIsInstance(snap["counts"], dict)
        self.assertIsInstance(snap["jobs"], list)
        self.assertGreaterEqual(len(snap["jobs"]), 1)

        # Verify ChatComputeResources CodingKeys and value domains.
        res = snap["resources"]
        expected_res_keys = {
            "cpu_count",
            "cpu_percent",
            "load_1m",
            "memory_total_mb",
            "memory_available_mb",
            "memory_pressure",
            "compressed_mb",
            "swap_out_mb_s",
            "thermal",
            "gpu_percent",
            "thread_budget",
            "max_jobs",
            "effective_threads",
            "effective_max_jobs",
            "limits",
            "adaptive",
            "throttled",
            "reasons",
        }
        self.assertTrue(expected_res_keys.issubset(res.keys()), expected_res_keys - set(res.keys()))
        self.assertIn(res["memory_pressure"], {"normal", "warning", "critical", "unknown"})
        self.assertIn(res["thermal"], {"nominal", "fair", "serious", "critical", "unknown"})
        self.assertIs(res["adaptive"], True)
        self.assertIsInstance(res["throttled"], bool)
        self.assertIsInstance(res["reasons"], list)
        self.assertIsInstance(res["thread_budget"], int)
        self.assertIsInstance(res["max_jobs"], int)
        self.assertIsInstance(res["effective_threads"], int)
        self.assertIsInstance(res["effective_max_jobs"], int)
        self.assertEqual(set(res["limits"].keys()), set(policy_mod.KINDS))
        for limit_val in res["limits"].values():
            self.assertIsInstance(limit_val, int)
            self.assertGreaterEqual(limit_val, 1)

        # Verify ChatComputeJob CodingKeys.
        job = snap["jobs"][0]
        expected_job_keys = {
            "id", "kind", "label", "cwd", "status", "submitted", "started",
            "ended", "exit_code", "threads", "pid", "artifacts", "error", "reason",
            "foreground", "timeout",
        }
        self.assertTrue(expected_job_keys.issubset(job.keys()), expected_job_keys - set(job.keys()))
        self.assertEqual(job["id"], job_id)
        self.assertFalse(job["id"].startswith("-"))
        self.assertEqual(job["kind"], "verify")
        self.assertEqual(job["status"], "succeeded")
        self.assertIs(job["foreground"], False)
        self.assertIsInstance(job["timeout"], (int, float))
        self.assertIsInstance(job["threads"], int)
        self.assertGreaterEqual(job["threads"], 1)
        self.assertIsInstance(job["artifacts"], list)

        # Verify ChatComputeLog CodingKeys (with Swift's 16384 limit).
        log_res = self.cli("log", job_id, "--limit", "16384", "--json", env=env, use_launcher=False)
        self.assertEqual(log_res.returncode, 0, log_res.stderr)
        log_json = json.loads(log_res.stdout)
        self.assertIn("inspector-log-line", log_json["output"])
        self.assertIsInstance(log_json["truncated"], bool)
        self.assertEqual(log_json["job"]["id"], job_id)

        # Verify pause/resume/cancel JSON shapes used by Swift inspector controls.
        self.assertIs(json.loads(self.cli("pause", "--json", env=env, use_launcher=False).stdout)["paused"], True)
        self.assertIs(json.loads(self.cli("resume", "--json", env=env, use_launcher=False).stdout)["paused"], False)
        cancel_done = self.cli("cancel", job_id, "--json", env=env, use_launcher=False)
        self.assertEqual(cancel_done.returncode, 0, cancel_done.stderr)
        self.assertEqual(json.loads(cancel_done.stdout)["job"]["id"], job_id)


class RealBlenderAndVisualVerifyE2ETests(ComputeIntegrationBase):
    """Real headless Blender + live visual-verify (vv) end-to-end smoke tests."""

    @unittest.skipUnless(_find_blender() and _find_vv(), "Requires local Blender and visual-verify (vv)")
    def test_real_blender_export_and_vv_check_receipt_via_hub_compute(self) -> None:
        blender = _find_blender()
        vv = _find_vv()
        assert blender and vv
        env = _clean_env(self.home, HUB_COMPUTE_ADAPTIVE="0", HUB_COMPUTE_THREADS="4", HUB_COMPUTE_MAX_JOBS="2")

        glb_path = self.work / "unit_cube.glb"
        proof_path = self.work / "blender_env.json"
        export_py = self.work / "export_cube.py"
        export_py.write_text(
            "import bpy, json, os, pathlib, sys\n"
            "argv = sys.argv[sys.argv.index('--') + 1:]\n"
            "out_glb, proof = argv[0], pathlib.Path(argv[1])\n"
            "bpy.ops.wm.read_factory_settings(use_empty=True)\n"
            "bpy.ops.mesh.primitive_cube_add(size=1.0, calc_uvs=True)\n"
            "bpy.ops.export_scene.gltf(filepath=out_glb, export_format='GLB')\n"
            "proof.write_text(json.dumps({\n"
            "    'active': os.environ.get('HUB_COMPUTE_ACTIVE'),\n"
            "    'job_id': os.environ.get('HUB_COMPUTE_JOB_ID'),\n"
            "    'threads': os.environ.get('HUB_COMPUTE_THREADS'),\n"
            "    'omp': os.environ.get('OMP_NUM_THREADS'),\n"
            "}))\n",
            encoding="utf-8",
        )

        b_res = self.cli(
            "run", "blender", "--label", "e2e-export-cube", "--threads", "2",
            "--artifact", str(glb_path), "--",
            blender, "--background", "--factory-startup", "--python-exit-code", "1",
            "--python", str(export_py), "--", str(glb_path), str(proof_path),
            env=env,
            timeout=90.0,
        )
        self.assertEqual(b_res.returncode, 0, f"Blender failed:\n{b_res.stdout}\n{b_res.stderr}")
        self.assertTrue(glb_path.is_file() and glb_path.stat().st_size > 0)
        proof = json.loads(proof_path.read_text(encoding="utf-8"))
        self.assertEqual(proof["active"], "1")
        self.assertTrue(proof["job_id"])
        self.assertEqual(proof["threads"], "2")
        self.assertEqual(proof["omp"], "2")

        vv_out = self.work / "vv_report"
        v_res = self.cli(
            "run", "verify", "--label", "e2e-vv-check", "--artifact", str(vv_out / "report.json"), "--",
            vv, "check", str(glb_path), "--out", str(vv_out),
            env=env,
            timeout=90.0,
        )
        self.assertIn(v_res.returncode, (0, 1, 2), f"vv check errored:\n{v_res.stdout}\n{v_res.stderr}")
        report_json = vv_out / "report.json"
        self.assertTrue(report_json.is_file())
        report = json.loads(report_json.read_text(encoding="utf-8"))
        self.assertIn("verdict", report.get("summary") or {})

        # Receipt check runs standalone (fast read-only verification) and must match cleanly.
        rcpt = _run_cmd([vv, "receipt", str(report_json)], env=env, timeout=30.0)
        self.assertEqual(rcpt.returncode, 0, f"vv receipt failed:\n{rcpt.stdout}\n{rcpt.stderr}")
        self.assertIn("RECEIPT MATCH", rcpt.stdout + rcpt.stderr)

        jobs = json.loads(self.cli("jobs", "--json", env=env).stdout)["jobs"]
        kinds = {j["label"]: j["kind"] for j in jobs}
        self.assertEqual(kinds.get("e2e-export-cube"), "blender")
        self.assertEqual(kinds.get("e2e-vv-check"), "verify")

    @unittest.skipUnless(_find_vv(), "Requires local visual-verify (vv)")
    def test_cli_verify_shortcut_records_artifact_and_matches_receipt(self) -> None:
        vv = _find_vv()
        assert vv
        env = _clean_env(self.home, HUB_COMPUTE_ADAPTIVE="0", HUB_COMPUTE_THREADS="4")
        obj_path = self.work / "tri_shortcut.obj"
        obj_path.write_text("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n", encoding="utf-8")
        out_dir = self.work / "shortcut_out"

        res = self.cli(
            "submit", "verify",
            "--asset", str(obj_path),
            "--out", str(out_dir),
            "--vv", vv,
            "--label", "verify-shortcut-e2e",
            "--wait", "--json",
            "--", "--no-render",
            env=env,
            timeout=90.0,
        )
        self.assertIn(res.returncode, (0, 1), f"verify shortcut failed:\n{res.stdout}\n{res.stderr}")
        job = json.loads(res.stdout)["job"]
        self.assertEqual(job["kind"], "verify")
        self.assertEqual(job["label"], "verify-shortcut-e2e")
        self.assertIn(os.path.abspath(str(out_dir)), job["artifacts"])
        self.assertTrue((out_dir / "report.json").is_file())

        fetched = json.loads(self.cli("get", job["id"], "--json", env=env).stdout)["job"]
        self.assertIn(os.path.abspath(str(out_dir)), fetched["artifacts"])

        rcpt = _run_cmd([vv, "receipt", str(out_dir)], env=env, timeout=30.0)
        self.assertEqual(rcpt.returncode, 0, f"vv receipt failed:\n{rcpt.stdout}\n{rcpt.stderr}")
        self.assertIn("RECEIPT MATCH", rcpt.stdout + rcpt.stderr)

    @unittest.skipUnless(_find_blender(), "Requires local Blender")
    def test_blender_job_builder_integration_if_present(self) -> None:
        try:
            import hub_compute_blender as blender_mod
        except ImportError:
            self.skipTest("Source/hub_compute_blender.py not yet present")

        env = _clean_env(self.home, HUB_COMPUTE_ADAPTIVE="0", HUB_COMPUTE_THREADS="4")
        probe = blender_mod.probe_blender()
        self.assertTrue(probe.get("path"))
        self.assertTrue(probe.get("version"))

        proof_path = self.work / "builder_proof.json"
        script = self.work / "builder_task.py"
        script.write_text(
            "import bpy, json, os, pathlib, sys\n"
            "argv = sys.argv[sys.argv.index('--') + 1:]\n"
            "pathlib.Path(argv[0]).write_text(json.dumps({\n"
            "    'active': os.environ.get('HUB_COMPUTE_ACTIVE'),\n"
            "    'threads_env': os.environ.get('HUB_COMPUTE_THREADS'),\n"
            "    'blender_threads': bpy.context.scene.render.threads,\n"
            "}), encoding='utf-8')\n",
            encoding="utf-8",
        )
        # Check whether --exec-blender CLI entry is already wired in hub_compute_blender.py.
        has_exec_entry = "--exec-blender" in Path(blender_mod.__file__).read_text(encoding="utf-8") and "__main__" in Path(blender_mod.__file__).read_text(encoding="utf-8")
        payload = blender_mod.build_job(
            "blender",
            script=str(script),
            script_args=(str(proof_path),),
            cwd=str(self.work),
            label="blender-builder-e2e",
            threads=2,
            dynamic_threads=has_exec_entry,
            artifacts=(str(proof_path),),
        )
        saved = dict(os.environ)
        try:
            os.environ.clear()
            os.environ.update(env)
            code = daemon_mod.run_foreground(payload)
        finally:
            os.environ.clear()
            os.environ.update(saved)
        self.assertEqual(code, 0)
        proof = json.loads(proof_path.read_text(encoding="utf-8"))
        self.assertEqual(proof["active"], "1")
        self.assertEqual(proof["threads_env"], "2")

    @unittest.skipUnless(_find_blender(), "Requires local Blender")
    def test_blender_batch_module_integration_if_present(self) -> None:
        try:
            import hub_compute_blender as blender_mod
        except ImportError:
            self.skipTest("Source/hub_compute_blender.py not yet present")
        if not all(hasattr(blender_mod, name) for name in ("BatchTask", "plan_batches", "build_batch_job")):
            self.skipTest("hub_compute_blender batching API not yet present")

        env = _clean_env(self.home, HUB_COMPUTE_ADAPTIVE="0", HUB_COMPUTE_THREADS="4")
        probe = blender_mod.probe_blender()
        self.assertTrue(probe.get("path"))

        marker_a = self.work / "batch_a.txt"
        marker_b = self.work / "batch_b.txt"
        task_script = self.work / "batch_task.py"
        task_script.write_text(
            "import pathlib, sys\n"
            "argv = sys.argv[sys.argv.index('--') + 1:]\n"
            "pathlib.Path(argv[0]).write_text(argv[1], encoding='utf-8')\n",
            encoding="utf-8",
        )
        tasks = [
            blender_mod.BatchTask(script=str(task_script), script_args=(str(marker_a), "A")),
            blender_mod.BatchTask(script=str(task_script), script_args=(str(marker_b), "B")),
        ]
        plans = blender_mod.plan_batches(tasks)
        self.assertEqual(len(plans), 1)
        payload = blender_mod.build_batch_job(plans[0], work_dir=str(self.work / "batch_work"), cwd=str(self.work))

        saved = dict(os.environ)
        try:
            os.environ.clear()
            os.environ.update(env)
            code = daemon_mod.run_foreground(payload)
        finally:
            os.environ.clear()
            os.environ.update(saved)
        self.assertEqual(code, 0)
        self.assertEqual(marker_a.read_text(encoding="utf-8"), "A")
        self.assertEqual(marker_b.read_text(encoding="utf-8"), "B")

    @unittest.skipUnless(_find_vv(), "Requires local visual-verify (vv)")
    def test_vv_auto_routing_and_standalone_fallback_if_present(self) -> None:
        vv = _find_vv()
        assert vv
        vvlib_dir = Path(vv).resolve().parent / "vvlib"
        has_compute_hook = any(
            "VV_COMPUTE" in p.read_text(encoding="utf-8", errors="ignore")
            for p in vvlib_dir.glob("*.py")
        )
        if not has_compute_hook:
            self.skipTest("visual-verify auto-routing (VV_HUB_COMPUTE) not yet landed")

        # Build a minimal valid ASCII OBJ triangle for fast vv check.
        obj_path = self.work / "tri.obj"
        obj_path.write_text("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n", encoding="utf-8")

        # 1) Direct vv invocation with VV_HUB_COMPUTE pointing at our launcher routes through daemon.
        env_routed = _clean_env(self.home, VV_HUB_COMPUTE=str(LAUNCHER))
        out_routed = self.work / "vv_auto"
        r1 = _run_cmd([vv, "check", str(obj_path), "--out", str(out_routed)], env=env_routed, timeout=90.0)
        self.assertIn(r1.returncode, (0, 1, 2), r1.stderr)
        jobs = json.loads(self.cli("jobs", "--json", env=env_routed).stdout)["jobs"]
        self.assertTrue(any(j["kind"] == "verify" for j in jobs), f"expected auto-routed verify job, got {jobs}")

        # 2) Explicit opt-out runs standalone without starting a separate fresh daemon.
        fresh_home = self._make_home("hub-compute-standalone-")
        env_off = _clean_env(fresh_home, VV_COMPUTE="0", VV_HUB_COMPUTE=str(LAUNCHER))
        out_off = self.work / "vv_standalone"
        r2 = _run_cmd([vv, "check", str(obj_path), "--out", str(out_off)], env=env_off, timeout=90.0)
        self.assertIn(r2.returncode, (0, 1, 2), r2.stderr)
        self.assertEqual(self.cli("status", "--json", env=env_off).returncode, 3)


if __name__ == "__main__":
    unittest.main()
