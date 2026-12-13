"""hub-compute CLI: payloads, exit codes, nested run and launcher install."""
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import hub_compute

SOURCE = Path(__file__).resolve().parent
LAUNCHER = SOURCE.parent / "scripts" / "hub-compute"


class FakeComputeError(RuntimeError):
    pass


class FakeDaemon:
    ComputeError = FakeComputeError
    TERMINAL = frozenset({"succeeded", "failed", "cancelled", "timed_out", "interrupted"})

    def __init__(self):
        self.calls = []
        self.replies = {}
        self.down = False
        self.foreground = []
        self.foreground_result = 0
        self.foreground_error = None

    def request(self, payload, *, autostart=True, timeout=5.0):
        self.calls.append((payload, autostart))
        if self.down and not autostart:
            raise FakeComputeError("daemon not running")
        reply = self.replies.get(payload["op"])
        if callable(reply):
            reply = reply(payload)
        return reply if reply is not None else {}

    def run_foreground(self, payload):
        self.foreground.append(payload)
        if self.foreground_error:
            raise self.foreground_error
        return self.foreground_result


def run_cli(argv, env=None):
    out, err = io.StringIO(), io.StringIO()
    saved = dict(os.environ)
    try:
        for key in [k for k in os.environ if k.startswith("HUB_COMPUTE_")]:
            del os.environ[key]
        os.environ.update(env or {})
        code = hub_compute.main(argv, out=out, err=err)
    finally:
        os.environ.clear()
        os.environ.update(saved)
    return code, out.getvalue(), err.getvalue()


class CliTests(unittest.TestCase):
    def setUp(self):
        self.daemon = FakeDaemon()
        hub_compute.set_daemon(self.daemon)
        self.addCleanup(hub_compute.set_daemon, None)

    def test_status_json_passthrough_is_passive(self):
        reply = {"paused": False, "counts": {"running": 1}, "jobs": [], "version": 1,
                 "resources": {"cpu_count": 8}}
        self.daemon.replies["status"] = reply
        code, out, _ = run_cli(["status", "--json"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out), reply)
        self.assertEqual(self.daemon.calls, [({"op": "status"}, False)])

    def test_global_json_flag_before_command(self):
        self.daemon.replies["status"] = {"paused": False}
        code, out, _ = run_cli(["--json", "status"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out), {"paused": False})

    def test_daemon_down_is_exit_3_with_json_shape(self):
        self.daemon.down = True
        code, out, _ = run_cli(["status", "--json"])
        self.assertEqual(code, 3)
        parsed = json.loads(out)
        self.assertIs(parsed["running"], False)
        self.assertIn("error", parsed)
        code, out, err = run_cli(["jobs"])
        self.assertEqual((code, out), (3, ""))
        self.assertIn("unavailable", err)

    def test_start_autostarts(self):
        self.daemon.replies["status"] = {"paused": False, "counts": {}}
        code, _, _ = run_cli(["start"])
        self.assertEqual(code, 0)
        self.assertEqual(self.daemon.calls[0], ({"op": "status"}, True))

    def test_pause_resume_shutdown_ops(self):
        for command, op in (("pause", "pause"), ("resume", "resume"),
                            ("shutdown", "shutdown"), ("stop", "shutdown")):
            self.daemon.calls.clear()
            code, _, _ = run_cli([command])
            self.assertEqual(code, 0, command)
            self.assertEqual(self.daemon.calls[0][0]["op"], op)
        self.assertTrue(self.daemon.calls[0][1] is False)   # shutdown never autostarts

    def test_jobs_active_filter_and_text(self):
        jobs = [{"id": "a", "status": "running", "kind": "blender", "label": "L1",
                 "started": 1.0, "ended": None},
                {"id": "b", "status": "succeeded", "kind": "verify", "label": "L2",
                 "started": 1.0, "ended": 2.0}]
        self.daemon.replies["jobs"] = {"jobs": jobs}
        code, out, _ = run_cli(["jobs", "--active", "--json"])
        self.assertEqual([j["id"] for j in json.loads(out)["jobs"]], ["a"])
        code, out, _ = run_cli(["jobs"])
        self.assertIn("L1", out)
        self.assertIn("L2", out)

    def test_log_and_cancel_payloads(self):
        self.daemon.replies["log"] = {"output": "hello\n", "truncated": True, "job": {}}
        code, out, err = run_cli(["log", "abc", "--limit", "100"])
        self.assertEqual(out, "hello\n")
        self.assertIn("truncated", err)
        self.assertEqual(self.daemon.calls[0][0], {"op": "log", "id": "abc", "limit": 100})
        self.daemon.replies["cancel"] = {"job": {"id": "abc", "status": "cancelling"}}
        code, out, _ = run_cli(["cancel", "abc"])
        self.assertIn("cancelling", out)

    def test_submit_payload_and_id_output(self):
        self.daemon.replies["submit"] = {"job": {"id": "j1", "status": "queued"}}
        with tempfile.TemporaryDirectory() as tmp:
            code, out, _ = run_cli(
                ["submit", "build", "--label", "lbl", "--timeout", "30", "--threads", "2",
                 "--cwd", tmp, "--env", "A=1", "--env", "B=x=y",
                 "--artifact", "out.bin", "--", sys.executable, "-c", "pass"])
            self.assertEqual((code, out), (0, "j1\n"))
            payload, autostart = self.daemon.calls[0]
            self.assertTrue(autostart)
            self.assertEqual(payload["op"], "submit")
            self.assertEqual(payload["kind"], "build")
            self.assertEqual(payload["argv"], [sys.executable, "-c", "pass"])
            self.assertEqual(payload["cwd"], os.path.realpath(tmp) if payload["cwd"] != tmp else tmp)
            self.assertEqual(payload["env"], {"A": "1", "B": "x=y"})
            self.assertEqual((payload["label"], payload["timeout"], payload["threads"]),
                             ("lbl", 30.0, 2))
            self.assertEqual(payload["artifacts"], [os.path.abspath("out.bin")])
            self.assertNotIn("inherit_env", payload)

    def test_submit_resolves_argv0_with_caller_path(self):
        self.daemon.replies["submit"] = {"job": {"id": "j"}}
        run_cli(["submit", "generic", "--", "python3", "-V"])
        argv = self.daemon.calls[0][0]["argv"]
        self.assertTrue(os.path.isabs(argv[0]))
        self.assertEqual(argv[1:], ["-V"])

    def test_no_inherit_env_flag(self):
        self.daemon.replies["submit"] = {"job": {"id": "j"}}
        run_cli(["submit", "generic", "--no-inherit-env", "--env", "PATH=/bin:/usr/bin",
                 "--", "sh", "-c", ":"])
        payload = self.daemon.calls[0][0]
        self.assertIs(payload["inherit_env"], False)
        self.assertEqual(payload["env"], {"PATH": "/bin:/usr/bin"})

    def test_submit_wait_uses_job_exit_code(self):
        self.daemon.replies["submit"] = {"job": {"id": "j", "status": "queued"}}
        states = iter([{"id": "j", "status": "running"},
                       {"id": "j", "status": "failed", "exit_code": 7}])
        self.daemon.replies["get"] = lambda p: {"job": next(states)}
        code, out, _ = run_cli(["submit", "generic", "--wait", "--", "sh", "-c", "exit 7"])
        self.assertEqual(code, 7)
        self.assertIn("failed", out)

    def test_wait_timeout_is_124(self):
        self.daemon.replies["get"] = {"job": {"id": "j", "status": "running"}}
        code, _, err = run_cli(["wait", "j", "--timeout", "0.2", "--poll", "0.05"])
        self.assertEqual(code, 124)
        self.assertIn("still running", err)

    def test_exit_code_mapping(self):
        mapping = [({"status": "succeeded"}, 0),
                   ({"status": "failed", "exit_code": 3}, 3),
                   ({"status": "failed", "exit_code": -9}, 137),
                   ({"status": "failed", "exit_code": None}, 1),
                   ({"status": "cancelled"}, 130),
                   ({"status": "timed_out"}, 124),
                   ({"status": "interrupted"}, 75)]
        for job, expected in mapping:
            self.assertEqual(hub_compute.exit_code_for_job(job), expected, job)

    def test_run_delegates_to_foreground_and_returns_code(self):
        self.daemon.foreground_result = 9
        code, out, err = run_cli(["run", "verify", "--label", "vv", "--",
                                  sys.executable, "-c", "pass"])
        self.assertEqual((code, out, err), (9, "", ""))
        payload = self.daemon.foreground[0]
        self.assertEqual(payload["kind"], "verify")
        self.assertEqual(payload["argv"], [sys.executable, "-c", "pass"])
        self.assertEqual(payload["cwd"], os.getcwd())
        self.assertEqual(self.daemon.calls, [])      # nothing else sent to the daemon

    def test_run_error_before_start_is_69_when_unreachable(self):
        self.daemon.foreground_error = FakeComputeError("daemon not running")
        code, _, err = run_cli(["run", "generic", "--", sys.executable, "-c", "pass"])
        self.assertEqual(code, 69)
        self.assertIn("hub-compute:", err)

    def test_run_startup_failure_is_69(self):
        self.daemon.foreground_error = FakeComputeError(
            "hub-compute failed to start. Check the state directory and resource settings.")
        code, _, _ = run_cli(["run", "generic", "--", sys.executable, "-c", "pass"])
        self.assertEqual(code, 69)
        self.daemon.foreground_error = FakeComputeError("Timed out connecting to hub-compute")
        code, _, _ = run_cli(["run", "generic", "--", sys.executable, "-c", "pass"])
        self.assertEqual(code, 69)

    def test_run_other_error_is_1(self):
        self.daemon.foreground_error = FakeComputeError("bad payload")
        code, _, _ = run_cli(["run", "generic", "--", sys.executable, "-c", "pass"])
        self.assertEqual(code, 1)

    def test_run_command_not_found_never_reaches_daemon(self):
        code, _, err = run_cli(["run", "generic", "--", "definitely-not-a-command-xyz"])
        self.assertEqual(code, 127)
        self.assertIn("not found", err)
        self.assertEqual(self.daemon.foreground, [])
        code, _, _ = run_cli(["run", "generic", "--", "./no/such/file"])
        self.assertEqual(code, 127)

    def test_usage_errors(self):
        self.assertEqual(run_cli(["run", "generic"])[0], 2)
        self.assertEqual(run_cli(["submit", "generic", "--"])[0], 2)
        self.assertEqual(run_cli(["status", "--", "x"])[0], 2)
        self.assertEqual(run_cli(["run", "bogus-kind", "--", "x"])[0], 2)
        self.assertEqual(run_cli(["run", "generic", "--timeout", "0", "--", "x"])[0], 2)
        self.assertEqual(run_cli(["run", "generic", "--env", "NOEQ", "--", "x"])[0], 2)
        self.assertEqual(run_cli([])[0], 2)

    def test_dashdash_args_belong_to_child(self):
        self.daemon.replies["submit"] = {"job": {"id": "j"}}
        run_cli(["submit", "generic", "--", sys.executable, "--json", "--timeout", "5", "--", "x"])
        self.assertEqual(self.daemon.calls[0][0]["argv"][1:],
                         ["--json", "--timeout", "5", "--", "x"])


class LauncherTests(unittest.TestCase):
    def run_launcher(self, args, env_extra=None):
        env = dict(os.environ)
        env.update(env_extra or {})
        return subprocess.run([sys.executable, str(LAUNCHER)] + args, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)

    def test_nested_run_is_transparent(self):
        script = ("import sys,os;"
                  "sys.stdout.buffer.write(b'o\\x00\\xff\\n');"
                  "sys.stderr.buffer.write(b'e\\xfe\\n');"
                  "sys.stdout.write(os.getcwd());sys.exit(7)")
        with tempfile.TemporaryDirectory() as tmp:
            done = self.run_launcher(
                ["run", "generic", "--cwd", tmp, "--env", "X=1", "--", sys.executable, "-c", script],
                {"HUB_COMPUTE_ACTIVE": "1"})
            self.assertEqual(done.returncode, 7)
            self.assertTrue(done.stdout.startswith(b"o\x00\xff\n"))
            self.assertEqual(os.path.realpath(done.stdout[4:].decode()), os.path.realpath(tmp))
            self.assertEqual(done.stderr, b"e\xfe\n")

    def test_nested_run_keeps_job_env_and_adds_env(self):
        script = "import os,sys;sys.stdout.write(os.environ['HUB_COMPUTE_JOB_ID']+os.environ['X'])"
        done = self.run_launcher(
            ["run", "generic", "--env", "X=1", "--", sys.executable, "-c", script],
            {"HUB_COMPUTE_ACTIVE": "1", "HUB_COMPUTE_JOB_ID": "jj"})
        self.assertEqual((done.returncode, done.stdout), (0, b"jj1"))

    def test_nested_run_missing_command(self):
        done = self.run_launcher(["run", "generic", "--", "definitely-not-a-command-xyz"],
                                 {"HUB_COMPUTE_ACTIVE": "1"})
        self.assertEqual(done.returncode, 127)

    def test_launcher_usage_error_does_not_need_daemon(self):
        done = self.run_launcher(["run", "generic"])
        self.assertEqual(done.returncode, 2)
        self.assertIn(b"needs a command", done.stderr)

    def test_launcher_via_symlink_and_missing_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            link = Path(tmp) / "hc"
            link.symlink_to(LAUNCHER)
            done = subprocess.run([sys.executable, str(link), "--help"],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
            self.assertEqual(done.returncode, 0)
            self.assertIn(b"hub-compute", done.stdout)


class InstallTests(unittest.TestCase):
    def setUp(self):
        hub_compute.set_daemon(FakeDaemon())
        self.addCleanup(hub_compute.set_daemon, None)

    def test_install_is_idempotent_and_reversible(self):
        with tempfile.TemporaryDirectory() as tmp:
            bindir = os.path.join(tmp, "bin")
            code, out, _ = run_cli(["install", "--dir", bindir])
            self.assertEqual(code, 0)
            link = Path(bindir) / "hub-compute"
            self.assertTrue(link.is_symlink())
            self.assertEqual(link.resolve(), LAUNCHER.resolve())
            code, out, _ = run_cli(["install", "--dir", bindir])
            self.assertEqual(code, 0)
            self.assertIn("already installed", out)
            code, out, _ = run_cli(["uninstall", "--dir", bindir])
            self.assertEqual(code, 0)
            self.assertFalse(link.exists() or link.is_symlink())

    def test_install_refuses_foreign_file_without_force(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "hub-compute"
            target.write_text("mine")
            code, _, err = run_cli(["install", "--dir", tmp])
            self.assertEqual(code, 1)
            self.assertIn("--force", err)
            self.assertEqual(target.read_text(), "mine")
            code, _, err = run_cli(["uninstall", "--dir", tmp])
            self.assertEqual(code, 1)
            self.assertTrue(target.exists())
            self.assertEqual(run_cli(["install", "--dir", tmp, "--force"])[0], 0)
            self.assertTrue(target.is_symlink())


class VerifyShortcutTests(unittest.TestCase):
    """``submit|run verify --asset ... --out ...`` builds vv check; OUT is an artifact."""

    def setUp(self):
        self.daemon = FakeDaemon()
        hub_compute.set_daemon(self.daemon)
        self.addCleanup(hub_compute.set_daemon, None)
        self.tmp = tempfile.mkdtemp(prefix="hc-verify-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.vv = os.path.join(self.tmp, "vv")
        with open(self.vv, "w") as stream:
            stream.write("#!/bin/sh\nexit 0\n")
        os.chmod(self.vv, 0o755)
        with open(os.path.join(self.tmp, "model.obj"), "w") as stream:
            stream.write("v 0 0 0\n")

    def test_submit_verify_runs_vv_check_with_absolute_paths(self):
        self.daemon.replies["submit"] = {"job": {"id": "j1", "status": "queued"}}
        code, out, _ = run_cli(["submit", "verify", "--cwd", self.tmp, "--asset", "model.obj",
                                "--out", "report", "--vv", self.vv])
        self.assertEqual((code, out), (0, "j1\n"))
        payload, autostart = self.daemon.calls[0]
        self.assertTrue(autostart)
        self.assertEqual(payload["kind"], "verify")
        self.assertEqual(payload["cwd"], self.tmp)
        self.assertEqual(payload["argv"], [self.vv, "check", os.path.join(self.tmp, "model.obj"),
                                           "--out", os.path.join(self.tmp, "report")])
        self.assertEqual(payload["artifacts"], [os.path.join(self.tmp, "report")])
        self.assertEqual(payload["label"], "verify model.obj")

    def test_run_verify_forwards_extra_args_and_exit_code(self):
        self.daemon.foreground_result = 3
        code, _, _ = run_cli(["run", "verify", "--cwd", self.tmp, "--asset", "model.obj",
                              "--out", "report", "--vv", self.vv, "--", "--contract", "c.json"])
        self.assertEqual(code, 3)
        payload = self.daemon.foreground[0]
        self.assertEqual(payload["argv"], [self.vv, "check", os.path.join(self.tmp, "model.obj"),
                                           "--out", os.path.join(self.tmp, "report"),
                                           "--contract", "c.json"])
        self.assertEqual(payload["artifacts"], [os.path.join(self.tmp, "report")])

    def test_out_after_dashdash_is_rejected_before_the_daemon(self):
        code, _, err = run_cli(["submit", "verify", "--cwd", self.tmp, "--asset", "model.obj",
                                "--out", "report", "--vv", self.vv, "--", "--out", "other"])
        self.assertEqual(code, 2)
        self.assertIn("--out", err)
        self.assertEqual(self.daemon.calls, [])

    def test_missing_asset_or_launcher_is_a_usage_error(self):
        code, _, err = run_cli(["submit", "verify", "--cwd", self.tmp, "--asset", "nope.obj",
                                "--out", "report", "--vv", self.vv])
        self.assertEqual((code, "no such asset" in err), (2, True))
        code, _, err = run_cli(["run", "verify", "--cwd", self.tmp, "--asset", "model.obj",
                                "--out", "report", "--vv", os.path.join(self.tmp, "missing")])
        self.assertEqual((code, "launcher not found" in err), (2, True))
        self.assertEqual((self.daemon.calls, self.daemon.foreground), ([], []))

    def test_asset_flags_need_verify_kind_and_both_paths(self):
        code, _, err = run_cli(["submit", "generic", "--asset", "model.obj", "--out", "report",
                                "--", "/bin/echo", "x"])
        self.assertEqual(code, 2)
        self.assertIn("apply only to KIND verify", err)
        code, _, err = run_cli(["submit", "verify", "--cwd", self.tmp, "--asset", "model.obj",
                                "--vv", self.vv])
        self.assertEqual(code, 2)
        self.assertIn("needs both --asset and --out", err)
        self.assertEqual(self.daemon.calls, [])

    def test_explicit_verify_command_is_unchanged(self):
        self.daemon.replies["submit"] = {"job": {"id": "j"}}
        code, _, _ = run_cli(["submit", "verify", "--cwd", self.tmp, "--", sys.executable, "-V"])
        self.assertEqual(code, 0)
        payload = self.daemon.calls[0][0]
        self.assertEqual(payload["argv"][1:], ["-V"])
        self.assertNotIn("artifacts", payload)

    def test_submit_verify_wait_returns_the_report_job_exit_code(self):
        self.daemon.replies["submit"] = {"job": {"id": "v1", "status": "queued"}}
        self.daemon.replies["get"] = {"job": {
            "id": "v1", "status": "failed", "exit_code": 2, "kind": "verify",
            "label": "verify model.obj", "submitted": 1.0, "started": 1.0, "ended": 2.0}}
        code, _, _ = run_cli(["submit", "verify", "--cwd", self.tmp, "--asset", "model.obj",
                              "--out", "report", "--vv", self.vv, "--wait",
                              "--poll-interval", "0.01"])
        self.assertEqual(code, 2)


class VerifyBuilderTests(unittest.TestCase):
    def test_paths_are_normalised_and_out_equals_form_is_refused(self):
        import hub_compute_verify
        with tempfile.TemporaryDirectory() as tmp:
            vv = os.path.join(tmp, "vv")
            with open(vv, "w") as stream:
                stream.write("#!/bin/sh\n")
            os.chmod(vv, 0o755)
            with open(os.path.join(tmp, "a.glb"), "w") as stream:
                stream.write("")
            with self.assertRaises(hub_compute_verify.VerifyError):
                hub_compute_verify.verify_job("a.glb", "r", cwd=tmp, vv=vv, extra=["--out=x"])
            argv, artifacts = hub_compute_verify.verify_job(
                "./a.glb", "sub/../r", cwd=tmp, vv=vv)
            self.assertEqual(argv, [vv, "check", os.path.join(tmp, "a.glb"), "--out",
                                    os.path.join(tmp, "r")])
            self.assertEqual(artifacts, [os.path.join(tmp, "r")])
            os.chmod(vv, 0o644)
            with self.assertRaises(hub_compute_verify.VerifyError):
                hub_compute_verify.verify_job("a.glb", "r", cwd=tmp, vv=vv)


class BlenderShortcutTests(unittest.TestCase):
    """``submit|run blender|render`` shortcuts & safe batching via CLI."""

    def setUp(self):
        self.daemon = FakeDaemon()
        hub_compute.set_daemon(self.daemon)
        self.addCleanup(hub_compute.set_daemon, None)
        self.tmp = tempfile.mkdtemp(prefix="hc-blender-cli-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.blender = os.path.join(self.tmp, "fake-blender")
        with open(self.blender, "w", encoding="utf-8") as stream:
            stream.write("#!/bin/sh\nexit 0\n")
        os.chmod(self.blender, 0o755)
        self.script_a = os.path.join(self.tmp, "build_a.py")
        self.script_b = os.path.join(self.tmp, "build_b.py")
        self.scene = os.path.join(self.tmp, "interior.blend")
        for path in (self.script_a, self.script_b, self.scene):
            Path(path).write_text("# stub\n", encoding="utf-8")

    def test_submit_blender_script_shortcut_uses_dynamic_exec_shim(self):
        self.daemon.replies["submit"] = {"job": {"id": "b1", "status": "queued"}}
        code, out, err = run_cli([
            "submit", "blender", "--cwd", self.tmp, "--blender", self.blender,
            "--script", "build_a.py", "--", "--out", "mesh.glb",
        ])
        self.assertEqual((code, out, err), (0, "b1\n", ""))
        payload, autostart = self.daemon.calls[0]
        self.assertTrue(autostart)
        self.assertEqual(payload["kind"], "blender")
        self.assertEqual(payload["cwd"], os.path.realpath(self.tmp) if payload["cwd"] != self.tmp else self.tmp)
        self.assertEqual(payload["label"], "blender:build_a.py")
        argv = payload["argv"]
        self.assertIn("--exec-blender", argv)
        self.assertIn(self.blender, argv)
        self.assertIn("--python", argv)
        self.assertIn(os.path.join(self.tmp, "build_a.py"), argv)
        self.assertEqual(argv[-3:], ["--", "--out", "mesh.glb"])

    def test_submit_render_scene_shortcut_defaults_frame_1_and_records_artifact(self):
        self.daemon.replies["submit"] = {"job": {"id": "r1", "status": "queued"}}
        code, out, err = run_cli([
            "submit", "render", "--cwd", self.tmp, "--blender", self.blender,
            "--scene", "interior.blend", "--engine", "CYCLES",
            "--render-output", "renders/frame_####", "--render-format", "PNG",
        ])
        self.assertEqual((code, out, err), (0, "r1\n", ""))
        payload = self.daemon.calls[0][0]
        self.assertEqual(payload["kind"], "render")
        argv = payload["argv"]
        self.assertIn(self.scene, argv)
        self.assertIn("-E", argv)
        self.assertIn("CYCLES", argv)
        self.assertIn("-f", argv)
        self.assertIn("1", argv)
        self.assertIn(os.path.join(self.tmp, "renders"), payload["artifacts"])

    def test_submit_multi_script_batch_packs_into_one_job_and_supports_split(self):
        ids = iter(["j1", "j2"])
        self.daemon.replies["submit"] = lambda p: {"job": {"id": next(ids), "status": "queued", "kind": p["kind"]}}
        batch_dir = os.path.join(self.tmp, "batches")
        code, out, err = run_cli([
            "submit", "blender", "--cwd", self.tmp, "--blender", self.blender,
            "--batch-dir", batch_dir, "--script", "build_a.py", "--script", "build_b.py",
        ])
        self.assertEqual((code, out, err), (0, "j1\n", ""))
        self.assertEqual(len(self.daemon.calls), 1)
        payload = self.daemon.calls[0][0]
        self.assertEqual(payload["label"], "blender:batch(2)")
        self.assertIn("--run-batch", payload["argv"])
        self.assertTrue(any(a.endswith(".jsonl") for a in payload["artifacts"]))

        # With --max-tasks 1, splits into two submitted jobs and returns both IDs.
        self.daemon.calls.clear()
        ids = iter(["j3", "j4"])
        code, out, err = run_cli([
            "submit", "blender", "--cwd", self.tmp, "--blender", self.blender,
            "--batch-dir", batch_dir, "--max-tasks", "1", "--json",
            "--script", "build_a.py", "--script", "build_b.py",
        ])
        self.assertEqual((code, err), (0, ""))
        data = json.loads(out)
        self.assertEqual([j["id"] for j in data["jobs"]], ["j3", "j4"])
        self.assertEqual(len(data["batches"]), 2)

    def test_run_blender_manifest_batch_uses_foreground(self):
        manifest = os.path.join(self.tmp, "tasks.json")
        Path(manifest).write_text(json.dumps({
            "tasks": [{"script": "build_a.py"}, {"script": "build_b.py", "isolate": True}]
        }), encoding="utf-8")
        self.daemon.foreground_result = 0
        code, _, err = run_cli([
            "run", "blender", "--cwd", self.tmp, "--blender", self.blender,
            "--batch-dir", os.path.join(self.tmp, "b"), "--batch", manifest,
        ])
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(len(self.daemon.foreground), 2)

    def test_blender_shortcut_validation_errors(self):
        # Wrong kind
        code, _, err = run_cli(["submit", "verify", "--script", self.script_a, "--blender", self.blender])
        self.assertEqual(code, 2)
        self.assertIn("blender, mesh, heavy or render", err)
        # Combined verify + blender flags
        code, _, err = run_cli(["submit", "verify", "--asset", self.scene, "--out", "r", "--script", self.script_a])
        self.assertEqual(code, 2)
        self.assertIn("cannot be combined", err)
        # Missing script rejected before daemon
        code, _, err = run_cli(["submit", "blender", "--cwd", self.tmp, "--blender", self.blender,
                                "--script", "missing.py"])
        self.assertEqual(code, 2)
        self.assertIn("not found", err)
        # Generic explicit blender command still works untouched
        self.daemon.replies["submit"] = {"job": {"id": "g1", "status": "queued"}}
        code, out, _ = run_cli(["submit", "blender", "--", self.blender, "--version"])
        self.assertEqual((code, out), (0, "g1\n"))
        self.assertEqual(self.daemon.calls[0][0]["argv"], [self.blender, "--version"])


if __name__ == "__main__":
    unittest.main()
