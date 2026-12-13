"""Unit and live Blender 5.0.1 tests for Source/hub_compute_blender.py."""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parent
LAUNCHER = SOURCE.parent / "scripts" / "hub-compute"
if str(SOURCE) not in sys.path:
    sys.path.insert(0, str(SOURCE))

import hub_compute_blender as hcb
import hub_compute_daemon as hcd


def _has_real_blender() -> bool:
    try:
        hcb.find_blender()
        return True
    except hcb.BlenderError:
        return False


def _make_executable(path: Path, body: str) -> str:
    path.write_text(body, encoding="utf-8")
    os.chmod(path, 0o755)
    return str(path)


class TestDiscoveryAndProbe(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="hc-blender-disc-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self._saved_env = dict(os.environ)
        for key in ("HUB_COMPUTE_BLENDER", "VV_BLENDER"):
            os.environ.pop(key, None)

    def tearDown(self) -> None:
        os.environ.clear()
        os.environ.update(self._saved_env)

    def test_find_blender_explicit_and_errors(self) -> None:
        exe = _make_executable(self.tmp / "blender", "#!/bin/sh\necho 'Blender 5.0.1'\n")
        self.assertEqual(hcb.find_blender(exe), os.path.abspath(exe))

        non_exec = self.tmp / "plain"
        non_exec.write_text("nope\n", encoding="utf-8")
        os.chmod(non_exec, 0o644)
        with self.assertRaises(hcb.BlenderError):
            hcb.find_blender(str(non_exec))
        with self.assertRaises(hcb.BlenderError):
            hcb.find_blender(str(self.tmp / "missing"))

    def test_find_blender_env_precedence_and_probe(self) -> None:
        exe_hub = _make_executable(
            self.tmp / "hub-blender",
            "#!/bin/sh\necho 'Blender 5.0.1 (hash abc built 2025-12-16)'\n",
        )
        exe_vv = _make_executable(
            self.tmp / "vv-blender",
            "#!/bin/sh\necho 'Blender 4.2.0'\n",
        )
        os.environ["VV_BLENDER"] = exe_vv
        self.assertEqual(hcb.find_blender(), os.path.abspath(exe_vv))
        os.environ["HUB_COMPUTE_BLENDER"] = exe_hub
        self.assertEqual(hcb.find_blender(), os.path.abspath(exe_hub))

        info = hcb.probe_blender()
        self.assertEqual(info["path"], os.path.abspath(exe_hub))
        self.assertEqual(info["version"], "5.0.1")
        self.assertEqual(info["version_tuple"], [5, 0, 1])
        self.assertIn("Blender 5.0.1", info["line"])

        bad = _make_executable(self.tmp / "bad-blender", "#!/bin/sh\necho boom >&2\nexit 1\n")
        with self.assertRaises(hcb.BlenderError):
            hcb.probe_blender(bad)

        os.environ["HUB_COMPUTE_BLENDER"] = str(self.tmp / "does-not-exist")
        with self.assertRaises(hcb.BlenderError):
            hcb.find_blender()

    def test_current_rss_mb_positive(self) -> None:
        rss = hcb.current_rss_mb()
        self.assertIsNotNone(rss)
        assert rss is not None
        self.assertGreater(rss, 0.0)


class TestArgvAndJobBuilder(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="hc-blender-argv-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.blender = _make_executable(self.tmp / "blender", "#!/bin/sh\nexit 0\n")
        self.script = self.tmp / "work.py"
        self.script.write_text("print('hi')\n", encoding="utf-8")
        self.blend = self.tmp / "scene.blend"
        self.blend.write_bytes(b"BLENDER")

    def test_argv_ordering_and_cwd_resolution(self) -> None:
        argv = hcb.build_blender_argv(
            "work.py",
            blend="scene.blend",
            python_expr="print(1)",
            script_args=["--threads", "99", "--out", "a.glb"],
            threads=3,
            factory_startup=True,
            allow_autoexec=False,
            render_frame=5,
            render_start=1,
            render_end=10,
            render_scene="Main",
            render_engine="CYCLES",
            render_output="//renders/out_####",
            render_format="PNG",
            python_exit_code=7,
            blender=self.blender,
            base_dir=str(self.tmp),
            check_exists=True,
        )
        self.assertEqual(argv[0], os.path.abspath(self.blender))
        self.assertEqual(argv[1:5], ["--background", "--factory-startup", "--disable-autoexec", "--threads"])
        self.assertEqual(argv[5], "3")
        # .blend MUST precede -S, -E, -o, -F, --python and -f.
        i_blend = argv.index(str(self.blend.resolve()) if str(self.blend.resolve()) in argv else os.path.abspath(self.blend))
        i_scene = argv.index("-S")
        i_engine = argv.index("-E")
        i_out = argv.index("-o")
        i_py = argv.index("--python")
        i_frame = argv.index("-f")
        i_sep = argv.index("--")
        self.assertTrue(i_blend < i_scene < i_engine < i_out < i_py < i_frame < i_sep)
        self.assertEqual(argv[i_out + 1], "//renders/out_####")
        self.assertEqual(argv[i_sep + 1 :], ["--threads", "99", "--out", "a.glb"])

    def test_build_exec_argv_strips_only_blender_threads(self) -> None:
        raw = [
            self.blender, "--background", "--threads", "8", "-t", "4", "--threads=6",
            "--python", str(self.script), "--", "--threads", "99",
        ]
        wrapped = hcb.build_exec_argv(raw, default_threads=2)
        self.assertEqual(wrapped[1:5], ["-I", "-B", hcb.SCRIPT, "--exec-blender"])
        self.assertEqual(wrapped[5:8], ["--default-threads", "2", "--"])
        tail = wrapped[8:]
        self.assertEqual(tail, [self.blender, "--background", "--python", str(self.script), "--", "--threads", "99"])

    def test_validation_rejects_bad_inputs(self) -> None:
        with self.assertRaises(hcb.BlenderError):
            hcb.build_blender_argv(blender=self.blender)
        with self.assertRaises(hcb.BlenderError):
            hcb.build_blender_argv(render_frame=1, render_anim=True, blender=self.blender)
        with self.assertRaises(hcb.BlenderError):
            hcb.build_blender_argv(render_anim=True, render_start=10, render_end=5, blender=self.blender)
        with self.assertRaises(hcb.BlenderError):
            hcb.build_blender_argv(render_frame=1, render_engine="BAD ENGINE!", blender=self.blender)
        with self.assertRaises(hcb.BlenderError):
            hcb.build_blender_argv(render_frame=1, render_scene="-bad", blender=self.blender)
        with self.assertRaises(hcb.BlenderError):
            hcb.build_blender_argv(script=str(self.script), extra_args=["--", "x"], blender=self.blender)
        with self.assertRaises(hcb.BlenderError):
            hcb.build_blender_argv(script="missing.py", blender=self.blender, base_dir=str(self.tmp), check_exists=True)
        with self.assertRaises(hcb.BlenderError):
            hcb.build_job("invalid-kind", script=str(self.script), blender=self.blender)
        with self.assertRaises(hcb.BlenderError):
            hcb.build_job("blender", script=str(self.script), threads=True, blender=self.blender)  # type: ignore[arg-type]

    def test_build_job_defaults_kind_and_sets_no_bytecode(self) -> None:
        render_job = hcb.build_job(
            blend="scene.blend",
            render_frame=1,
            cwd=str(self.tmp),
            blender=self.blender,
            check_exists=True,
        )
        self.assertEqual(render_job["kind"], "render")
        self.assertEqual(render_job["env"]["PYTHONDONTWRITEBYTECODE"], "1")
        self.assertIn("--exec-blender", render_job["argv"])

        static_job = hcb.build_job(
            script="work.py",
            cwd=str(self.tmp),
            threads=3,
            dynamic_threads=False,
            blender=self.blender,
            check_exists=True,
        )
        self.assertEqual(static_job["kind"], "blender")
        self.assertEqual(static_job["threads"], 3)
        self.assertNotIn("--exec-blender", static_job["argv"])
        self.assertIn("--threads", static_job["argv"])


class TestExecBlenderShim(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="hc-blender-shim-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.fake = _make_executable(
            self.tmp / "fake-blender",
            "#!/bin/sh\n"
            f'exec "{sys.executable}" -B -c '
            '"import json, os, sys; print(json.dumps({\'pid\': os.getpid(), \'argv\': sys.argv[1:]}))" '
            '"$0" "$@"\n',
        )

    def test_exec_blender_injects_env_threads_same_pid_and_fallback(self) -> None:
        raw = [self.fake, "--background", "--factory-startup", "--python", "a.py", "--", "--threads", "99"]
        shim = hcb.build_exec_argv(raw, default_threads=4)

        env = dict(os.environ, HUB_COMPUTE_THREADS="2")
        proc = subprocess.Popen(shim, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        expected_pid = proc.pid
        stdout, stderr = proc.communicate(timeout=15)
        self.assertEqual(proc.returncode, 0, stderr)
        data = json.loads(stdout)
        self.assertEqual(data["pid"], expected_pid)
        self.assertEqual(
            data["argv"],
            [self.fake, "--background", "--threads", "2", "--factory-startup", "--python", "a.py", "--", "--threads", "99"],
        )

        # Fallback to --default-threads when HUB_COMPUTE_THREADS is unset or invalid.
        for bad_val in (None, "not-an-int", "0", "9999"):
            env2 = dict(os.environ)
            if bad_val is None:
                env2.pop("HUB_COMPUTE_THREADS", None)
            else:
                env2["HUB_COMPUTE_THREADS"] = bad_val
            done = subprocess.run(shim, capture_output=True, text=True, env=env2, timeout=15)
            self.assertEqual(done.returncode, 0, done.stderr)
            data2 = json.loads(done.stdout)
            self.assertEqual(data2["argv"][2:4], ["--threads", "4"])

    def test_exec_blender_error_exit_codes(self) -> None:
        bad = subprocess.run([sys.executable, "-I", "-B", hcb.SCRIPT, "--exec-blender"],
                             capture_output=True, text=True, timeout=15)
        self.assertEqual(bad.returncode, 2)
        missing = subprocess.run(
            [sys.executable, "-I", "-B", hcb.SCRIPT, "--exec-blender", "--", "/nonexistent/blender-xyz"],
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(missing.returncode, 127)


class TestBatchPlanningAndManifests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="hc-blender-plan-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.blender = _make_executable(self.tmp / "blender", "#!/bin/sh\nexit 0\n")
        self.scripts = []
        for name in ("s1.py", "s2.py", "s3.py", "s4.py", "s5.py"):
            p = self.tmp / name
            p.write_text("pass\n", encoding="utf-8")
            self.scripts.append(str(p))
        self.blend = str(self.tmp / "shared.blend")
        Path(self.blend).write_bytes(b"BLENDER")

    def test_plan_batches_chunks_compatible_and_isolates_unsafe(self) -> None:
        tasks = [
            hcb.BatchTask(script=self.scripts[0], kind="mesh"),
            hcb.BatchTask(script=self.scripts[1], kind="mesh"),
            hcb.BatchTask(script=self.scripts[2], kind="heavy"),
            hcb.BatchTask(script=self.scripts[3], allow_autoexec=True),
            hcb.BatchTask(script=self.scripts[4], env={"BLENDER_USER_SCRIPTS": "/tmp"}),
            hcb.BatchTask(script=self.scripts[0], isolate=True),
            hcb.BatchTask(script=self.scripts[1], factory_startup=False),
            hcb.BatchTask(script=self.scripts[2], kind="blender"),
            hcb.BatchTask(script=self.scripts[3], kind="mesh"),
        ]
        plans = hcb.plan_batches(tasks, max_tasks_per_worker=4, cwd=str(self.tmp))
        self.assertEqual(len(plans), 7)
        self.assertEqual((plans[0].kind, plans[0].isolated, len(plans[0].tasks)), ("mesh", False, 2))
        self.assertEqual((plans[1].kind, plans[1].isolated, plans[1].reason), ("heavy", True, "kind_heavy_isolated"))
        self.assertEqual((plans[2].isolated, plans[2].reason), (True, "autoexec_isolated"))
        self.assertEqual((plans[3].isolated, plans[3].reason), (True, "process_env_isolated"))
        self.assertEqual((plans[4].isolated, plans[4].reason), (True, "explicit_isolate"))
        self.assertEqual((plans[5].isolated, plans[5].reason), (True, "user_startup_isolated"))
        self.assertEqual((plans[6].kind, plans[6].isolated, len(plans[6].tasks)), ("blender", False, 2))

    def test_adjacent_reuse_blend_stays_grouped(self) -> None:
        tasks = [
            hcb.BatchTask(script=self.scripts[0]),
            hcb.BatchTask(script=self.scripts[1]),
            hcb.BatchTask(script=self.scripts[2], blend=self.blend, reuse_blend=True),
            hcb.BatchTask(script=self.scripts[3], blend=self.blend, reuse_blend=True),
        ]
        plans = hcb.plan_batches(tasks, max_tasks_per_worker=3, cwd=str(self.tmp))
        self.assertEqual(len(plans), 2)
        self.assertEqual([len(p.tasks) for p in plans], [2, 2])
        self.assertTrue(all(t.reuse_blend and t.blend == self.blend for t in plans[1].tasks))

    def test_manifest_permissions_load_and_remaining_plan(self) -> None:
        raw_manifest = self.tmp / "input_tasks.json"
        raw_manifest.write_text(json.dumps({
            "tasks": [
                {"script": "s1.py", "args": ["--a"], "task_id": "t1"},
                {"script": "s2.py", "scene": "shared.blend", "reuse_blend": True, "task_id": "t2"},
                {"script": "s3.py", "scene": "shared.blend", "reuse_blend": True, "task_id": "t3"},
            ]
        }), encoding="utf-8")
        loaded = hcb.load_batch_tasks(raw_manifest, cwd=str(self.tmp), check_exists=True)
        self.assertEqual([t.task_id for t in loaded], ["t1", "t2", "t3"])
        plans = hcb.plan_batches(loaded, max_tasks_per_worker=8, max_rss_mb=1024, blender=self.blender, cwd=str(self.tmp))
        self.assertEqual(len(plans), 1)

        work_dir = self.tmp / "private_work"
        payload, manifest_path, results_path = hcb.prepare_batch_job(plans[0], work_dir=work_dir, cwd=str(self.tmp))
        self.assertEqual(stat.S_IMODE(work_dir.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(manifest_path.stat().st_mode), 0o600)
        self.assertIn(str(results_path), payload["artifacts"])
        self.assertIn("--run-batch", payload["argv"])

        # Simulate partial results with recycling and verify summarize_batch + remaining_plan.
        results_path.write_text(
            json.dumps({"task_id": "t1", "status": "succeeded", "elapsed_s": 0.25, "rss_mb": 300.0}) + "\n"
            + json.dumps({"task_id": "t2", "status": "recycled", "exit_code": 78, "elapsed_s": 0.0, "rss_mb": 300.0}) + "\n"
            + json.dumps({"task_id": "t3", "status": "recycled", "exit_code": 78, "elapsed_s": 0.0, "rss_mb": 300.0}) + "\n",
            encoding="utf-8",
        )
        recs = hcb.load_batch_results(results_path)
        summary = hcb.summarize_batch(recs)
        self.assertEqual((summary["succeeded"], summary["recycled"], summary["failed"]), (1, 2, 0))
        self.assertEqual(summary["remaining_task_ids"], ["t2", "t3"])
        self.assertEqual(summary["peak_rss_mb"], 300.0)

        cont = hcb.remaining_plan(plans[0], recs)
        self.assertIsNotNone(cont)
        assert cont is not None
        self.assertEqual([t.task_id for t in cont.tasks], ["t2", "t3"])
        self.assertIsNone(hcb.remaining_plan(cont, [
            {"task_id": "t2", "status": "succeeded"},
            {"task_id": "t3", "status": "succeeded"},
        ]))


@unittest.skipUnless(_has_real_blender(), "Requires local Blender installation")
class TestLiveBlender(unittest.TestCase):
    def setUp(self) -> None:
        self.work = Path(tempfile.mkdtemp(prefix="hc-blender-live-")).resolve()
        self.home = Path(tempfile.mkdtemp(prefix="hc-bhome-", dir="/tmp")).resolve()
        os.chmod(self.home, 0o700)
        self.addCleanup(self._cleanup)
        self._saved_env = dict(os.environ)

    def _cleanup(self) -> None:
        env = dict(self._saved_env)
        env["HUB_COMPUTE_HOME"] = str(self.home)
        env["HUB_COMPUTE_ADAPTIVE"] = "0"
        try:
            subprocess.run(
                [sys.executable, "-B", str(LAUNCHER), "shutdown"],
                env=env, capture_output=True, text=True, timeout=10,
            )
        except Exception:
            pass
        os.environ.clear()
        os.environ.update(self._saved_env)
        shutil.rmtree(self.work, ignore_errors=True)
        shutil.rmtree(self.home, ignore_errors=True)

    def _daemon_env(self, **extra: str) -> dict:
        env = {k: v for k, v in self._saved_env.items() if not k.startswith("HUB_COMPUTE_")}
        env.update(
            HUB_COMPUTE_HOME=str(self.home),
            HUB_COMPUTE_ADAPTIVE="0",
            HUB_COMPUTE_THREADS="2",
            PYTHONDONTWRITEBYTECODE="1",
        )
        env.update(extra)
        return env

    def _run_foreground(self, payload: dict, env: dict) -> int:
        saved = dict(os.environ)
        try:
            os.environ.clear()
            os.environ.update(env)
            return int(hcd.run_foreground(payload))
        finally:
            os.environ.clear()
            os.environ.update(saved)

    def _cli(self, *args: str, env: dict) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, "-B", str(LAUNCHER), *args],
            cwd=str(self.work), env=env, capture_output=True, text=True, timeout=120,
        )

    def test_probe_cli_mode_isolated(self) -> None:
        done = subprocess.run(
            [sys.executable, "-I", "-B", hcb.SCRIPT, "--probe", "--json"],
            capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        info = json.loads(done.stdout)
        self.assertTrue(info["ok"])
        self.assertTrue(info["version"])
        self.assertTrue(os.path.isfile(info["path"]))

    def test_dynamic_thread_downsizing_via_real_daemon(self) -> None:
        proof = self.work / "threads_proof.json"
        script = self.work / "check_threads.py"
        script.write_text(
            "import bpy, json, os, pathlib, sys\n"
            "argv = sys.argv[sys.argv.index('--') + 1:]\n"
            "pathlib.Path(argv[0]).write_text(json.dumps({\n"
            "    'env_threads': os.environ.get('HUB_COMPUTE_THREADS'),\n"
            "    'active': os.environ.get('HUB_COMPUTE_ACTIVE'),\n"
            "    'threads_mode': bpy.context.scene.render.threads_mode,\n"
            "    'threads': bpy.context.scene.render.threads,\n"
            "}), encoding='utf-8')\n",
            encoding="utf-8",
        )
        # Request 4 threads while daemon total thread budget is 2 -> policy grants 2, shim passes --threads 2.
        payload = hcb.build_job(
            "blender",
            script=str(script),
            script_args=(str(proof),),
            cwd=str(self.work),
            threads=4,
            dynamic_threads=True,
            artifacts=(str(proof),),
        )
        rc = self._run_foreground(payload, self._daemon_env(HUB_COMPUTE_THREADS="2"))
        self.assertEqual(rc, 0)
        data = json.loads(proof.read_text(encoding="utf-8"))
        self.assertEqual(data["active"], "1")
        self.assertEqual(data["env_threads"], "2")
        self.assertEqual(data["threads_mode"], "FIXED")
        self.assertEqual(data["threads"], 2)

    def test_live_batch_scene_reset_same_pid_and_orphan_purge(self) -> None:
        script_a = self.work / "task_a.py"
        script_b = self.work / "task_b.py"
        out_a = self.work / "a.json"
        out_b = self.work / "b.json"
        script_a.write_text(
            "import bpy, json, os, pathlib, sys\n"
            "argv = sys.argv[sys.argv.index('--') + 1:]\n"
            "bpy.ops.mesh.primitive_cube_add(size=1.0)\n"
            "bpy.context.active_object.name = 'LeakObjectFromTaskA'\n"
            "bpy.data.meshes.new('OrphanMeshFromTaskA')\n"
            "pathlib.Path(argv[0]).write_text(json.dumps({\n"
            "    'pid': os.getpid(),\n"
            "    'task_id': os.environ.get('HUB_COMPUTE_BATCH_TASK_ID'),\n"
            "    'custom': os.environ.get('TASK_TAG'),\n"
            "    'objects': sorted(o.name for o in bpy.data.objects),\n"
            "}), encoding='utf-8')\n",
            encoding="utf-8",
        )
        script_b.write_text(
            "import bpy, json, os, pathlib, sys\n"
            "argv = sys.argv[sys.argv.index('--') + 1:]\n"
            "pathlib.Path(argv[0]).write_text(json.dumps({\n"
            "    'pid': os.getpid(),\n"
            "    'task_id': os.environ.get('HUB_COMPUTE_BATCH_TASK_ID'),\n"
            "    'custom': os.environ.get('TASK_TAG'),\n"
            "    'objects': sorted(o.name for o in bpy.data.objects),\n"
            "    'meshes': sorted(m.name for m in bpy.data.meshes),\n"
            "    'threads': bpy.context.scene.render.threads,\n"
            "}), encoding='utf-8')\n",
            encoding="utf-8",
        )
        tasks = [
            hcb.BatchTask(script=str(script_a), script_args=(str(out_a),), env={"TASK_TAG": "A"}, task_id="step-a"),
            hcb.BatchTask(script=str(script_b), script_args=(str(out_b),), task_id="step-b"),
        ]
        plans = hcb.plan_batches(tasks, cwd=str(self.work))
        self.assertEqual(len(plans), 1)
        payload, _, results_path = hcb.prepare_batch_job(plans[0], work_dir=self.work / "bwork", cwd=str(self.work))
        rc = self._run_foreground(payload, self._daemon_env(HUB_COMPUTE_THREADS="2"))
        self.assertEqual(rc, 0)

        da = json.loads(out_a.read_text(encoding="utf-8"))
        db = json.loads(out_b.read_text(encoding="utf-8"))
        self.assertEqual(da["pid"], db["pid"])  # True single-process batch!
        self.assertIn("LeakObjectFromTaskA", da["objects"])
        self.assertNotIn("LeakObjectFromTaskA", db["objects"])
        self.assertNotIn("OrphanMeshFromTaskA", db["meshes"])
        self.assertEqual(da["custom"], "A")
        self.assertIsNone(db["custom"])  # Per-task env did not leak!
        self.assertEqual(db["threads"], 2)

        recs = hcb.load_batch_results(results_path)
        self.assertEqual([r["status"] for r in recs], ["succeeded", "succeeded"])
        self.assertEqual([r["task_id"] for r in recs], ["step-a", "step-b"])

    def test_live_reuse_blend_and_clean_reload_after_failure(self) -> None:
        base_blend = self.work / "base.blend"
        make_blend = self.work / "make_blend.py"
        make_blend.write_text(
            "import bpy, sys\n"
            "out = sys.argv[sys.argv.index('--') + 1]\n"
            "bpy.ops.wm.read_factory_settings(use_empty=True)\n"
            "bpy.ops.mesh.primitive_cube_add(size=1.0)\n"
            "bpy.context.active_object.name = 'SharedBaseCube'\n"
            "bpy.ops.wm.save_as_mainfile(filepath=out)\n",
            encoding="utf-8",
        )
        env = self._daemon_env()
        self.assertEqual(
            self._run_foreground(hcb.build_job("blender", script=str(make_blend), script_args=(str(base_blend),), cwd=str(self.work)), env),
            0,
        )
        self.assertTrue(base_blend.is_file())

        t1 = self.work / "r1.py"
        t2 = self.work / "r2.py"
        t3 = self.work / "r3_fail.py"
        t4 = self.work / "r4_after_fail.py"
        p2 = self.work / "p2.json"
        p4 = self.work / "p4.json"
        t1.write_text(
            "import bpy\n"
            "assert 'SharedBaseCube' in bpy.data.objects\n"
            "bpy.ops.mesh.primitive_ico_sphere_add()\n"
            "bpy.context.active_object.name = 'TransientTag'\n",
            encoding="utf-8",
        )
        t2.write_text(
            "import bpy, json, pathlib, sys\n"
            "out = sys.argv[sys.argv.index('--') + 1]\n"
            "pathlib.Path(out).write_text(json.dumps(sorted(o.name for o in bpy.data.objects)), encoding='utf-8')\n",
            encoding="utf-8",
        )
        t3.write_text(
            "import bpy\n"
            "bpy.ops.mesh.primitive_cube_add()\n"
            "bpy.context.active_object.name = 'CorruptedByFail'\n"
            "raise RuntimeError('intentional task failure')\n",
            encoding="utf-8",
        )
        t4.write_text(
            "import bpy, json, pathlib, sys\n"
            "out = sys.argv[sys.argv.index('--') + 1]\n"
            "pathlib.Path(out).write_text(json.dumps(sorted(o.name for o in bpy.data.objects)), encoding='utf-8')\n",
            encoding="utf-8",
        )
        tasks = [
            hcb.BatchTask(script=str(t1), blend=str(base_blend), reuse_blend=True, task_id="r1"),
            hcb.BatchTask(script=str(t2), blend=str(base_blend), reuse_blend=True, script_args=(str(p2),), task_id="r2"),
            hcb.BatchTask(script=str(t3), blend=str(base_blend), reuse_blend=True, task_id="r3"),
            hcb.BatchTask(script=str(t4), blend=str(base_blend), reuse_blend=True, script_args=(str(p4),), task_id="r4"),
        ]
        plans = hcb.plan_batches(tasks, cwd=str(self.work))
        self.assertEqual(len(plans), 1)
        payload, _, results_path = hcb.prepare_batch_job(plans[0], work_dir=self.work / "rwork", cwd=str(self.work))
        rc = self._run_foreground(payload, env)
        self.assertEqual(rc, 1)

        objs2 = json.loads(p2.read_text(encoding="utf-8"))
        objs4 = json.loads(p4.read_text(encoding="utf-8"))
        self.assertIn("TransientTag", objs2)       # Reused loaded .blend between r1 -> r2
        self.assertEqual(objs4, ["SharedBaseCube"])  # Clean reload after r3 failed!
        recs = hcb.load_batch_results(results_path)
        self.assertEqual([r["status"] for r in recs], ["succeeded", "succeeded", "failed", "succeeded"])
        self.assertEqual([r["reused_blend"] for r in recs], [False, True, True, False])

    def test_live_fail_fast_and_rss_recycling_continuation(self) -> None:
        env = self._daemon_env()
        s_exit5 = self.work / "exit5.py"
        s_ok = self.work / "ok.py"
        s_exit5.write_text("import sys; sys.exit(5)\n", encoding="utf-8")
        s_ok.write_text(
            "import pathlib, sys\n"
            "out = sys.argv[sys.argv.index('--') + 1]\n"
            "pathlib.Path(out).write_text('done', encoding='utf-8')\n",
            encoding="utf-8",
        )

        # 1) fail_fast=True stops after exit(5) and marks task 2 skipped.
        m_skip = self.work / "never.txt"
        plans_ff = hcb.plan_batches(
            [
                hcb.BatchTask(script=str(s_exit5), task_id="f1"),
                hcb.BatchTask(script=str(s_ok), script_args=(str(m_skip),), task_id="f2"),
            ],
            fail_fast=True,
            cwd=str(self.work),
        )
        payload_ff, _, res_ff = hcb.prepare_batch_job(plans_ff[0], work_dir=self.work / "ff", cwd=str(self.work))
        self.assertEqual(self._run_foreground(payload_ff, env), 5)
        self.assertFalse(m_skip.exists())
        recs_ff = hcb.load_batch_results(res_ff)
        self.assertEqual([r["status"] for r in recs_ff], ["failed", "skipped"])

        # 2) max_rss_mb=1 forces worker recycling after task 1 (exit 78); remaining_plan finishes tasks 2 & 3.
        m1, m2, m3 = self.work / "m1.txt", self.work / "m2.txt", self.work / "m3.txt"
        plans_rss = hcb.plan_batches(
            [
                hcb.BatchTask(script=str(s_ok), script_args=(str(m1),), task_id="c1"),
                hcb.BatchTask(script=str(s_ok), script_args=(str(m2),), task_id="c2"),
                hcb.BatchTask(script=str(s_ok), script_args=(str(m3),), task_id="c3"),
            ],
            max_rss_mb=1,
            cwd=str(self.work),
        )
        payload_r1, _, res_r1 = hcb.prepare_batch_job(plans_rss[0], work_dir=self.work / "rss1", cwd=str(self.work))
        self.assertEqual(self._run_foreground(payload_r1, env), hcb.EXIT_RECYCLED)
        self.assertTrue(m1.is_file())
        self.assertFalse(m2.exists())
        recs_r1 = hcb.load_batch_results(res_r1)
        self.assertEqual([r["status"] for r in recs_r1], ["succeeded", "recycled", "recycled"])

        cont = hcb.remaining_plan(plans_rss[0], recs_r1)
        self.assertIsNotNone(cont)
        assert cont is not None
        cont.max_rss_mb = 8192
        payload_r2, _, res_r2 = hcb.prepare_batch_job(cont, work_dir=self.work / "rss2", cwd=str(self.work))
        self.assertEqual(self._run_foreground(payload_r2, env), 0)
        self.assertTrue(m2.is_file())
        self.assertTrue(m3.is_file())
        self.assertIsNone(hcb.remaining_plan(cont, hcb.load_batch_results(res_r2)))

    def test_live_cli_shortcuts_script_batch_and_render(self) -> None:
        env = self._daemon_env()
        # 1) Single script shortcut via `hub-compute submit blender --script ... --wait`
        out_txt = self.work / "cli_single.txt"
        s1 = self.work / "cli_s1.py"
        s2 = self.work / "cli_s2.py"
        s1.write_text(
            "import os, pathlib, sys\n"
            "argv = sys.argv[sys.argv.index('--') + 1:]\n"
            "pathlib.Path(argv[0]).write_text(f'pid={os.getpid()}:arg={argv[1]}', encoding='utf-8')\n",
            encoding="utf-8",
        )
        s2.write_text(
            "import os, pathlib, sys\n"
            "argv = sys.argv[sys.argv.index('--') + 1:]\n"
            "pathlib.Path(argv[0] + '.2').write_text(f'pid={os.getpid()}', encoding='utf-8')\n",
            encoding="utf-8",
        )
        done1 = self._cli(
            "submit", "blender", "--script", "cli_s1.py", "--wait", "--", str(out_txt), "hello",
            env=env,
        )
        self.assertEqual(done1.returncode, 0, done1.stderr + done1.stdout)
        self.assertIn(":arg=hello", out_txt.read_text(encoding="utf-8"))

        # 2) Multi-script batch shortcut via `hub-compute submit blender --script s1 --script s2 --wait`
        batch_out = self.work / "cli_batch.txt"
        done2 = self._cli(
            "submit", "blender", "--script", "cli_s1.py", "--script", "cli_s2.py",
            "--wait", "--", str(batch_out), "batched",
            env=env,
        )
        self.assertEqual(done2.returncode, 0, done2.stderr + done2.stdout)
        p1 = batch_out.read_text(encoding="utf-8").split(":")[0]
        p2 = Path(str(batch_out) + ".2").read_text(encoding="utf-8")
        self.assertEqual(p1, p2)  # Ran in same headless Blender worker PID

        # 3) Real headless render shortcut: `hub-compute submit render --scene mini.blend --frame 1 ...`
        mini_blend = self.work / "mini.blend"
        mk_scene = self.work / "make_render_scene.py"
        mk_scene.write_text(
            "import bpy, sys\n"
            "out = sys.argv[sys.argv.index('--') + 1]\n"
            "bpy.ops.wm.read_factory_settings(use_empty=True)\n"
            "bpy.ops.mesh.primitive_cube_add(location=(0, 0, 0))\n"
            "bpy.ops.object.camera_add(location=(0, -4, 0), rotation=(1.5708, 0, 0))\n"
            "bpy.context.scene.camera = bpy.context.active_object\n"
            "s = bpy.context.scene\n"
            "s.render.engine = 'CYCLES'\n"
            "s.cycles.device = 'CPU'\n"
            "s.cycles.samples = 1\n"
            "s.cycles.use_denoising = False\n"
            "s.render.resolution_x = 16\n"
            "s.render.resolution_y = 16\n"
            "s.render.resolution_percentage = 100\n"
            "bpy.ops.wm.save_as_mainfile(filepath=out)\n",
            encoding="utf-8",
        )
        done_mk = self._cli("run", "blender", "--script", "make_render_scene.py", "--", str(mini_blend), env=env)
        self.assertEqual(done_mk.returncode, 0, done_mk.stderr)

        render_dir = self.work / "renders"
        render_dir.mkdir()
        done_r = self._cli(
            "submit", "render", "--scene", "mini.blend",
            "--render-output", "renders/shot_####", "--render-format", "PNG",
            "--wait", "--json",
            env=env,
        )
        self.assertEqual(done_r.returncode, 0, done_r.stderr + done_r.stdout)
        job = json.loads(done_r.stdout)["job"]
        self.assertEqual(job["status"], "succeeded")
        self.assertEqual(job["kind"], "render")
        self.assertIn(os.path.abspath(str(render_dir)), job["artifacts"])
        rendered_png = render_dir / "shot_0001.png"
        self.assertTrue(rendered_png.is_file(), f"Expected rendered PNG at {rendered_png}")
        self.assertGreater(rendered_png.stat().st_size, 64)

        # 4) Nested `HUB_COMPUTE_ACTIVE=1` runs Blender shortcut directly with parent thread budget.
        nested_out = self.work / "nested_threads.json"
        nested_script = self.work / "nested_check.py"
        nested_script.write_text(
            "import bpy, json, os, pathlib, sys\n"
            "out = sys.argv[sys.argv.index('--') + 1]\n"
            "pathlib.Path(out).write_text(json.dumps({\n"
            "    'env_threads': os.environ.get('HUB_COMPUTE_THREADS'),\n"
            "    'threads': bpy.context.scene.render.threads,\n"
            "}), encoding='utf-8')\n",
            encoding="utf-8",
        )
        nested_env = self._daemon_env(HUB_COMPUTE_ACTIVE="1", HUB_COMPUTE_JOB_ID="parent-job", HUB_COMPUTE_THREADS="2")
        done_nested = self._cli("run", "blender", "--script", "nested_check.py", "--", str(nested_out), env=nested_env)
        self.assertEqual(done_nested.returncode, 0, done_nested.stderr + done_nested.stdout)
        nested_data = json.loads(nested_out.read_text(encoding="utf-8"))
        self.assertEqual(nested_data["env_threads"], "2")
        self.assertEqual(nested_data["threads"], 2)

        if sys.dont_write_bytecode:
            pycache = SOURCE / "__pycache__"
            self.assertEqual(
                list(pycache.glob("hub_compute_blender*.pyc")) if pycache.exists() else [],
                [],
            )


if __name__ == "__main__":
    unittest.main()
