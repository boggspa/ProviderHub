"""Native Swift and live CLI/daemon qualification for the desktop Checks inspector."""
import json
from pathlib import Path
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

from check_worker_imports import check as check_worker_imports


SOURCE = Path(__file__).resolve().parent
ROOT = SOURCE.parent


SWIFT_CASES = r'''
@main struct ComputeInspectorCases {
    nonisolated static func check(_ condition: Bool, _ message: String) {
        if !condition { fatalError("ComputeInspector check failed: \(message)") }
    }

    @MainActor static func main() async throws {
        let tempRoot = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

        // 1. Standby exit-3 handling and native Mach fallback telemetry
        let standbyClient = ChatComputeClient { args in
            check(args == ["jobs", "--json"], "Unexpected standby args: \(args)")
            let body = #"{"running":false,"error":"hub-compute: daemon unavailable (not running)"}"#
            return .init(exitCode: 3, stdout: Data(body.utf8), stderr: Data())
        }
        let standbyModel = ChatComputeModel(client: standbyClient)
        await standbyModel.refresh()
        guard let standbySnap = standbyModel.snapshot else {
            fatalError("Expected standby snapshot")
        }
        check(!standbySnap.serviceRunning && !standbySnap.hasDaemonResources, "Standby flags wrong")
        check(standbyModel.cliAvailable && standbyModel.notice.isEmpty && standbyModel.activeJobCount == 0,
              "Standby should be clean, not an error notice: \(standbyModel.notice)")
        check((standbySnap.resources.cpuCount ?? 0) >= 1 && (standbySnap.resources.memoryTotalMB ?? 0) > 0,
              "Local host fallback telemetry missing: \(standbySnap.resources)")

        // 2. Full daemon snapshot decoding, throttled budgets, grouping & workspace matching
        actor MockState {
            var paused = false
            var cancelledIDs: [String] = []
            var commands: [[String]] = []

            func record(_ args: [String]) { commands.append(args) }
            func setPaused(_ p: Bool) -> Bool { paused = p; return paused }
            func markCancelled(_ id: String) { cancelledIDs.append(id) }
            func isCancelled(_ id: String) -> Bool { cancelledIDs.contains(id) }
        }
        let state = MockState()
        let wsPath = "/Users/dev/BF2-Rework"
        let activeClient = ChatComputeClient { args in
            await state.record(args)
            let isPaused = await state.paused
            if args == ["pause", "--json"] {
                _ = await state.setPaused(true)
                return .init(exitCode: 0, stdout: Data(#"{"paused":true,"resources":{"cpu_count":10,"thread_budget":8,"max_jobs":6,"effective_threads":8,"effective_max_jobs":6,"memory_pressure":"normal","thermal":"nominal"},"counts":{"queued":1,"running":2,"succeeded":5},"jobs":[]}"#.utf8), stderr: Data())
            }
            if args == ["resume", "--json"] {
                _ = await state.setPaused(false)
                return .init(exitCode: 0, stdout: Data(#"{"paused":false,"resources":{"cpu_count":10,"thread_budget":8,"max_jobs":6,"effective_threads":8,"effective_max_jobs":6,"memory_pressure":"normal","thermal":"nominal"},"counts":{"queued":1,"running":2,"succeeded":5},"jobs":[]}"#.utf8), stderr: Data())
            }
            if args.count == 3 && args[0] == "cancel" && args[2] == "--json" {
                let jid = args[1]
                await state.markCancelled(jid)
                let payload = """
                {"job":{"id":"\(jid)","kind":"blender","label":"Hull boolean","cwd":"\(wsPath)","status":"cancelling","submitted":1700000000,"started":1700000002,"threads":2,"pid":4242,"artifacts":["\(wsPath)/hull.glb"],"error":""}}
                """
                return .init(exitCode: 0, stdout: Data(payload.utf8), stderr: Data())
            }
            if args.count == 5 && args[0] == "log" && args[2] == "--limit" && args[4] == "--json" {
                let jid = args[1]
                let payload = """
                {"output":"Fra:1 Mem:211.4M | Boolean exact solver ok\\n","truncated":true,"job":{"id":"\(jid)","kind":"blender","label":"Hull boolean","cwd":"\(wsPath)","status":"running","submitted":1700000000,"started":1700000002,"threads":2,"pid":4242,"artifacts":["\(wsPath)/hull.glb"],"error":""}}
                """
                return .init(exitCode: 0, stdout: Data(payload.utf8), stderr: Data())
            }

            let cancelled = await state.isCancelled("job_blend_1")
            let blendStatus = cancelled ? "cancelled" : "running"
            let runningCount = cancelled ? 2 : 3
            let cancelledCount = cancelled ? 1 : 0
            let fullJSON = """
            {
              "paused": \(isPaused ? "true" : "false"),
              "version": 1,
              "daemon_pid": 9001,
              "resources": {
                "cpu_count": 10,
                "cpu_percent": 87.4,
                "load_1m": 6.25,
                "memory_total_mb": 65536,
                "memory_available_mb": 22528,
                "memory_pressure": "warning",
                "compressed_mb": 4096,
                "swap_out_mb_s": 9.5,
                "thermal": "serious",
                "gpu_percent": 41.0,
                "thread_budget": 8,
                "max_jobs": 6,
                "effective_threads": 4,
                "effective_max_jobs": 1,
                "limits": {"blender": 2, "verify": 3, "render": 1},
                "adaptive": true,
                "throttled": true,
                "reasons": ["Memory pressure warning", "Thermal state serious", "Active swapping"]
              },
              "counts": {
                "queued": 2,
                "running": \(runningCount),
                "cancelling": 0,
                "succeeded": 14,
                "failed": 1,
                "timed_out": 1,
                "cancelled": \(cancelledCount),
                "interrupted": 0,
                "cache_hits": 9
              },
              "jobs": [
                {"id": "job_verify_1", "kind": "verify", "label": "Hull topology check", "cwd": "\(wsPath)/assets", "status": "running", "submitted": 1700000005, "started": 1700000006, "threads": 2, "pid": 4301, "foreground": true, "artifacts": [], "error": ""},
                {"id": "job_blend_1", "kind": "blender", "label": "Hull boolean", "cwd": "\(wsPath)", "status": "\(blendStatus)", "submitted": 1700000000, "started": 1700000002, "ended": \(cancelled ? "1700000012" : "null"), "exit_code": \(cancelled ? "130" : "null"), "threads": 2, "pid": 4242, "artifacts": ["\(wsPath)/hull.glb"], "error": ""},
                {"id": "job_render_1", "kind": "render", "label": "Turntable preview", "cwd": "/Users/dev/OtherProject", "status": "running", "submitted": 1700000003, "started": 1700000004, "threads": 4, "pid": 4290, "artifacts": ["/Users/dev/OtherProject/turntable.png"], "error": ""},
                {"id": "job_queue_2", "kind": "texture", "label": "Normal map bake", "cwd": "\(wsPath)", "status": "queued", "submitted": 1700000020, "threads": 2, "reason": "Memory pressure warning"},
                {"id": "job_queue_1", "kind": "blender", "label": "Landing gear bevels", "cwd": "\(wsPath)", "status": "queued", "submitted": 1700000010, "threads": 2, "reason": "Shared Blender limit"},
                {"id": "job_done_1", "kind": "verify", "label": "Crate LOD check", "cwd": "\(wsPath)", "status": "succeeded", "submitted": 1699999900, "started": 1699999901, "ended": 1699999916, "exit_code": 0, "threads": 2, "artifacts": ["\(wsPath)/.checks/crate/report.json"], "error": ""},
                {"id": "job_fail_1", "kind": "heavy", "label": "Broken cutter", "cwd": "/Users/dev/OtherProject", "status": "failed", "submitted": 1699999950, "started": 1699999951, "ended": 1699999960, "exit_code": 2, "threads": 4, "artifacts": [], "error": "Boolean non-manifold input"}
              ]
            }
            """
            return .init(exitCode: 0, stdout: Data(fullJSON.utf8), stderr: Data())
        }

        let model = ChatComputeModel(client: activeClient)
        await model.refresh()
        guard let snap = model.snapshot else { fatalError("Expected active snapshot") }
        check(snap.serviceRunning && snap.hasDaemonResources && snap.daemonPID == 9001, "Active service metadata")
        check(snap.resources.throttled && snap.resources.adaptive && snap.resources.compressedMB == 4096, "Extended policy fields")
        check(snap.resources.swapOutMBPerSec == 9.5 && snap.resources.reasons.count == 3, "Swap & throttle reasons")
        check(snap.resources.budgetSummaryText == "4/8 threads · 1/6 jobs", "Throttled budget text: \(String(describing: snap.resources.budgetSummaryText))")
        check(snap.resources.memorySummaryText == "22.0 / 64 GB avail", "Memory summary text: \(String(describing: snap.resources.memorySummaryText))")
        check(snap.runningCount == 3 && snap.queuedCount == 2 && snap.activeCount == 5, "Active counts")
        check(snap.completedCount == 14 && snap.failedCount == 2 && snap.cacheHits == 9, "Terminal & cache counts")

        // Canonical kind grouping order: blender, render, verify
        check(snap.runningGroups.map(\.kind) == ["blender", "render", "verify"],
              "Canonical running groups wrong: \(snap.runningGroups.map(\.kind))")
        // Queued FIFO order: job_queue_1 (1700000010) before job_queue_2 (1700000020)
        check(snap.queuedJobs.map(\.id) == ["job_queue_1", "job_queue_2"], "Queued FIFO order wrong")
        // Terminal newest-first order: job_fail_1 (1699999960) before job_done_1 (1699999916)
        check(snap.terminalJobs.map(\.id) == ["job_fail_1", "job_done_1"], "Terminal order wrong")
        // The list: this workspace first, a check apart from other jobs
        let everywhere = ChatCheckList(snapshot: snap, workspace: nil)
        check(everywhere.others.map(\.id) == ["job_fail_1"] && everywhere.checks.map(\.id) == ["job_done_1"], "Whole-Mac list")
        let scoped = ChatCheckList(snapshot: snap, workspace: wsPath)
        check(scoped.others.isEmpty && scoped.checks.map(\.id) == ["job_done_1"], "Another workspace's job leaked in")
        check(scoped.active.map(\.id) == ["job_blend_1", "job_verify_1", "job_queue_1", "job_queue_2"], "Active order: \(scoped.active.map(\.id))")
        check(snap.jobs(in: wsPath).count == 5 && snap.jobs(in: nil).isEmpty && snap.jobs(in: "/Users/dev/Quiet").isEmpty, "Workspace jobs decide the tab")

        // Runs into one folder are one row, the newest; a job's report path comes from its output
        func run(_ id: String, _ out: String, ended: Double, status: String = "succeeded", kind: String = "verify") -> ChatComputeJob {
            ChatComputeJob(id: id, kind: kind, label: "vv check hull", cwd: wsPath, status: status, started: ended - 5, ended: ended, artifacts: [out])
        }
        var repeated = snap
        repeated.jobs = [run("old", wsPath + "/.checks/hull", ended: 10), run("new", wsPath + "/.checks/hull/", ended: 30, status: "failed", kind: "blender"),
                         run("other", wsPath + "/.checks/hull/after", ended: 20)]
        let named = URL(fileURLWithPath: wsPath + "/.checks/direct/report.json", isDirectory: false)
        let known = URL(fileURLWithPath: wsPath + "/.checks/hull/report.json", isDirectory: false)
        let grouped = ChatCheckList(snapshot: repeated, workspace: wsPath, reports: [named, known])
        check(grouped.checks.map(\.id) == [named.path, "new", "other"] && grouped.others.isEmpty, "Grouped checks: \(grouped.checks.map(\.id))")
        check(grouped.checks[1].runs == 2 && grouped.checks[1].report == known && grouped.checks[1].title == "hull" && grouped.checks[1].input == nil, "Newest run stands for both")
        check(grouped.checks[2].title == "hull/after" && grouped.checks[2].input == "hull" && grouped.checks[0].title == "direct", "Row names")
        let long = (0..<30).map { run("r\($0)", "/x/\($0)", ended: Double($0)) }
        check(ChatCheckList.preview(long, open: []).count == 20 && ChatCheckList.preview(long, open: ["r25"]).count == 26,
              "An open row disappeared behind the preview")
        check(snap.jobs.first(where: { $0.id == "job_verify_1" })?.foreground == true, "Foreground flag lost")
        check(snap.jobs.first(where: { $0.id == "job_verify_1" })?.belongsToWorkspace(wsPath) == true, "Subfolder workspace match")
        check(snap.jobs.first(where: { $0.id == "job_render_1" })?.belongsToWorkspace(wsPath) == false, "Unrelated workspace matched")

        // 3. Reject flag-injection / malformed job IDs before invoking subprocess
        for badID in ["", "-rf", "--json", "job id", "job\nid", String(repeating: "a", count: 129)] {
            check(!ChatComputeJob.isValidID(badID), "Accepted bad job ID: \(badID)")
            do {
                _ = try await activeClient.cancel(jobID: badID)
                fatalError("Expected invalidIdentifier for \(badID)")
            } catch ChatComputeError.invalidIdentifier {
                // Expected
            }
            do {
                _ = try await activeClient.fetchLog(jobID: badID)
                fatalError("Expected invalidIdentifier for log \(badID)")
            } catch ChatComputeError.invalidIdentifier {
                // Expected
            }
        }

        // 4. Load log, cancel job, pause & resume transitions
        await model.loadLog(jobID: "job_blend_1")
        check(model.logs["job_blend_1"]?.truncated == true, "Log truncation flag")
        check(model.logs["job_blend_1"]?.output.contains("Boolean exact solver ok") == true, "Log text")

        await model.cancel(jobID: "job_blend_1")
        check(model.snapshot?.runningCount == 2 && model.snapshot?.cancelledCount == 1, "Post-cancel counts")

        await model.togglePause()
        check(model.snapshot?.paused == true, "Expected paused == true")
        await model.togglePause()
        check(model.snapshot?.paused == false, "Expected paused == false")

        // 5. Unavailable CLI keeps local hardware telemetry visible
        let unavailClient = ChatComputeClient { _ in throw ChatComputeError.unavailable }
        let unavailModel = ChatComputeModel(client: unavailClient)
        await unavailModel.refresh()
        check(!unavailModel.cliAvailable && !unavailModel.notice.isEmpty, "Unavailable notice expected")
        check((unavailModel.snapshot?.resources.cpuCount ?? 0) >= 1, "Fallback CPU count should remain visible")

        // 5b. The scheduler stops itself when idle; its history file still answers
        let historyFile = tempRoot.appendingPathComponent("jobs.json")
        func save(_ jobs: String, paused: Bool = false) throws {
            try Data("{\"version\":1,\"paused\":\(paused),\"jobs\":[\(jobs)]}".utf8).write(to: historyFile, options: .atomic)
        }
        actor Calls { var count = 0; func add() { count += 1 } }
        let calls = Calls()
        let asleep = ChatComputeClient(history: historyFile) { _ in
            await calls.add()
            return .init(exitCode: 3, stdout: Data(#"{"running":false}"#.utf8), stderr: Data())
        }
        let done = "{\"id\":\"a\",\"kind\":\"verify\",\"label\":\"vv check hull\",\"cwd\":\"\(wsPath)\",\"status\":\"succeeded\",\"started\":5,\"ended\":9}"
        let watching = ChatComputeModel(client: asleep)
        await watching.observe()
        check(watching.snapshot == nil, "No history file should mean nothing to show")
        try save(done)
        await watching.observe(); await watching.observe()
        var asked = await calls.count
        check(watching.snapshot?.jobs(in: wsPath).map(\.id) == ["a"] && asked == 0, "Finished jobs should need no process (\(asked))")
        try save(done + ",{\"id\":\"b\",\"kind\":\"verify\",\"cwd\":\"\(wsPath)\",\"status\":\"running\",\"started\":10}", paused: true)
        await watching.observe(); await watching.observe()
        asked = await calls.count
        check(asked == 1 && watching.activeJobCount == 0 && watching.snapshot?.paused == true, "A running job is checked with the scheduler once (\(asked))")
        check(watching.snapshot?.jobs.map(\.status) == ["succeeded", "interrupted"], "A job that died with the scheduler is not running")
        try Data("{".utf8).write(to: historyFile, options: .atomic)
        await watching.observe()
        check(watching.snapshot?.jobs.count == 2, "A bad history file wiped the list")

        // 6. Narrow (260 pt) and Wide (520 pt) Inspector hosting layout verification
        _ = NSApplication.shared
        await model.refresh()
        for width: CGFloat in [260, 520] {
            let view = VStack(spacing: 0) {
                ChatSharedInspectorTabs(items: ChatInspectorTab.allCases.map { tab in
                    let count = tab == .processes ? 12 : (tab == .checks ? 5 : 0)
                    return .init(id: tab.rawValue, label: tab.label, title: tab.title, icon: tab.icon, count: count)
                }, selected: "checks", accent: .orange) { _ in }
                ChatChecksPane(
                    compute: model,
                    workspace: wsPath,
                    selection: .constant(nil),
                    accent: .orange,
                    canPreviewMesh: { $0.hasSuffix(".glb") },
                    onPreviewMesh: { _ in }
                )
            }
            let hosting = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: -20000, y: -20000, width: width, height: 720),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 100_000_000)
            hosting.layoutSubtreeIfNeeded()
            check(hosting.frame.width <= width, "Inspector overflowed \(width) pt (got \(hosting.frame.width) pt)")
            window.contentView = nil
        }

        // 7. Live subprocess integration via HUB_COMPUTE_BIN against real hub_compute.py
        if CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "--live-cli" {
            let liveClient = ChatComputeClient()
            let liveModel = ChatComputeModel(client: liveClient)
            await liveModel.refresh()
            check(liveModel.snapshot?.serviceRunning == false && liveModel.activeJobCount == 0,
                  "Fresh HUB_COMPUTE_HOME should start in standby")

            // Toggle pause on standby autostarts the real daemon in paused state, then resume
            await liveModel.togglePause()
            check(liveModel.snapshot?.serviceRunning == true && liveModel.snapshot?.paused == true,
                  "Live togglePause should autostart daemon in paused state (notice: \(liveModel.notice))")
            await liveModel.togglePause()
            check(liveModel.snapshot?.paused == false, "Live togglePause second call should resume")
            _ = tempRoot
        }

        print("CHAT_COMPUTE_SWIFT_OK")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "SwiftUI Checks inspector tests require macOS")
class ChatComputeInspectorTests(unittest.TestCase):
    def test_swift_compute_model_pane_security_layout_and_live_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            compute_home = root / "compute-home"
            compute_home.mkdir(mode=0o700)

            shared = (ROOT / "Packages/ProviderHubRemote/Sources/ProviderHubRemote/ChatSharedInspector.swift").read_text()
            tabs = (SOURCE / "ChatInspectorModel.swift").read_text()
            harness = "import SwiftUI\nimport AppKit\n"
            for text, marker in [(tabs, "enum ChatInspectorTab:"), (shared, "struct ChatSharedInspectorTabs:")]:
                start = text.index(marker)
                harness += text[start:text.index("\n}\n", start) + 3] + "\n"

            (root / "Cases.swift").write_text(harness + SWIFT_CASES)
            binary = root / "test-chat-compute"
            compiled = subprocess.run([
                "xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", f"{platform.machine()}-apple-macosx14.0",
                "-module-cache-path", str(root / "cache"),
                str(SOURCE / "HubTheme.swift"),
                str(SOURCE / "ChatCompute.swift"),
                str(SOURCE / "ChatChecksPane.swift"),
                str(SOURCE / "ChatVisualEvidence.swift"), str(SOURCE / "ChatVisualEvidencePane.swift"),
                str(SOURCE / "ChatImageViewer.swift"),
                str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI",
                "-o", str(binary),
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)

            env = dict(os.environ)
            env["HUB_COMPUTE_HOME"] = str(compute_home)
            env["HUB_COMPUTE_BIN"] = str(ROOT / "scripts/hub-compute")
            env["PYTHONDONTWRITEBYTECODE"] = "1"

            args = [str(binary), str(root)]
            if (ROOT / "scripts/hub-compute").is_file() and (SOURCE / "hub_compute.py").is_file():
                args.append("--live-cli")

            ran = subprocess.run(args, capture_output=True, text=True, env=env, timeout=45)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("CHAT_COMPUTE_SWIFT_OK", ran.stdout)
            if "--live-cli" in args:
                subprocess.run(
                    [str(ROOT / "scripts/hub-compute"), "shutdown", "--json"],
                    capture_output=True, text=True, env=env, timeout=10,
                )

    def test_compute_inspector_wiring_and_signature_hygiene(self):
        tabs = (SOURCE / "ChatInspectorModel.swift").read_text()
        self.assertIn("case changes, agents, side, processes, browser, checks", tabs)
        self.assertIn('case .checks: "Checks"', tabs)
        for gone in ("case .evidence", "case .compute"):
            self.assertNotIn(gone, tabs)

        inspector = (SOURCE / "ChatInspector.swift").read_text()
        self.assertIn("@StateObject private var compute = ChatComputeModel()", inspector)
        self.assertIn("ChatChecksPane(", inspector)
        # The tab is there only with something to show, and nothing is left standing on it.
        self.assertIn("allCases.filter { $0 != .checks || hasChecks }", inspector)
        self.assertIn("if stranded { model.inspectorTab = .changes }", inspector)

        compute_swift = (SOURCE / "ChatCompute.swift").read_text()
        self.assertIn('env["PYTHONDONTWRITEBYTECODE"] = "1"', compute_swift)
        self.assertIn('["-I", "-B", bundledLauncher]', compute_swift)
        self.assertIn('["-E", "-s", "-B", bundledScript]', compute_swift)
        for forbidden in ("prepare_attachments", "blackboard_attach", "attach_image", "ChatAttachment("):
            self.assertNotIn(forbidden, compute_swift)

    def test_packaged_bundle_imports_and_isolated_start_run_shutdown(self):
        build_sh = (SOURCE / "build.sh").read_text()
        match = re.search(r"^for module in (chat_provider_activity [^;]+); do$", build_sh, re.MULTILINE)
        self.assertIsNotNone(match, "Could not locate packaged worker module list in Source/build.sh")
        modules = match.group(1).split()
        for expected in (
            "hub_compute", "hub_compute_blender", "hub_compute_daemon",
            "hub_compute_policy", "hub_compute_verify",
        ):
            self.assertIn(expected, modules)
        self.assertIn('"$SOURCE_DIR/ChatCompute.swift"', build_sh)
        self.assertIn('"$SOURCE_DIR/ChatChecksPane.swift"', build_sh)
        self.assertIn('cp "$PACKAGE_DIR/scripts/hub-compute" "$APP_DIR/Contents/Resources/scripts/hub-compute"', build_sh)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            app_resources = root / "Provider Hub.app" / "Contents" / "Resources"
            worker_dir = app_resources / "worker"
            scripts_dir = app_resources / "scripts"
            worker_dir.mkdir(parents=True)
            scripts_dir.mkdir(parents=True)

            for mod in modules:
                shutil.copy2(SOURCE / f"{mod}.py", worker_dir / f"{mod}.py")
            for asset in ("plugin-dependencies.lock.json", "provider_branding.json", "model-usage-rates.json"):
                shutil.copy2(SOURCE / asset, worker_dir / asset)
            shutil.copytree(SOURCE / "vendor", worker_dir / "vendor")
            for pycache in worker_dir.rglob("__pycache__"):
                shutil.rmtree(pycache)

            packaged_launcher = scripts_dir / "hub-compute"
            shutil.copy2(ROOT / "scripts" / "hub-compute", packaged_launcher)
            packaged_launcher.chmod(0o755)

            bundled_py = ROOT / "Provider Hub.app" / "Contents" / "Resources" / "python" / "bin" / "python3"
            python_bin = str(bundled_py if bundled_py.is_file() and os.access(bundled_py, os.X_OK) else Path(sys.executable))

            # 1. Verify build.sh's isolated import gate passes on the assembled worker
            check_worker_imports(worker_dir, python_bin)

            # 2. Verify packaged start -> run -> shutdown with isolated flags (-I -B)
            #    from a clean external cwd and a private 0700 HUB_COMPUTE_HOME.
            private_state = root / "private-state"
            private_state.mkdir(mode=0o700)
            outside_cwd = root / "outside-cwd"
            outside_cwd.mkdir()

            env = {
                "HOME": os.environ.get("HOME", str(root)),
                "PATH": os.environ.get("PATH", os.defpath),
                "TMPDIR": str(root),
                "HUB_COMPUTE_HOME": str(private_state),
                "HUB_COMPUTE_ADAPTIVE": "0",
                "PYTHONDONTWRITEBYTECODE": "1",
                "PYTHONNOUSERSITE": "1",
            }

            def invoke(*cli_args: str) -> subprocess.CompletedProcess:
                return subprocess.run(
                    [python_bin, "-I", "-B", str(packaged_launcher), *cli_args],
                    cwd=str(outside_cwd),
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )

            try:
                started = invoke("start", "--json")
                self.assertEqual(started.returncode, 0, started.stdout + started.stderr)
                start_payload = json.loads(started.stdout)
                self.assertFalse(start_payload["paused"])
                self.assertGreater(start_payload.get("daemon_pid") or 0, 0)

                ran = invoke(
                    "run", "generic", "--label", "packaged-smoke", "--",
                    python_bin, "-I", "-B", "-c",
                    "import os, sys; sys.stdout.write(os.environ['HUB_COMPUTE_ACTIVE'] + ':' + os.environ['HUB_COMPUTE_THREADS'] + '\\n')",
                )
                self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
                self.assertEqual(ran.stderr, "")
                active_flag, thread_grant = ran.stdout.strip().split(":")
                self.assertEqual(active_flag, "1")
                self.assertGreaterEqual(int(thread_grant), 1)

                jobs = invoke("jobs", "--json")
                self.assertEqual(jobs.returncode, 0, jobs.stdout + jobs.stderr)
                jobs_payload = json.loads(jobs.stdout)
                self.assertEqual(jobs_payload["counts"]["succeeded"], 1)
                self.assertEqual(len(jobs_payload["jobs"]), 1)
                job = jobs_payload["jobs"][0]
                self.assertEqual(job["label"], "packaged-smoke")
                self.assertTrue(job["foreground"])

                # Foreground run keeps the private test state log-free
                log_res = invoke("log", job["id"], "--json")
                self.assertEqual(log_res.returncode, 0, log_res.stdout + log_res.stderr)
                self.assertEqual(json.loads(log_res.stdout)["output"], "")
                self.assertEqual(list(private_state.rglob("*.log")), [])
            finally:
                stopped = invoke("shutdown", "--json")

            self.assertEqual(stopped.returncode, 0, stopped.stdout + stopped.stderr)
            self.assertTrue(json.loads(stopped.stdout).get("stopped"))

            after = invoke("status", "--json")
            self.assertEqual(after.returncode, 3, after.stdout + after.stderr)
            self.assertFalse(json.loads(after.stdout).get("running", True))

            # Packaged Resources must remain 100% free of bytecode caches
            self.assertEqual(list(app_resources.rglob("__pycache__")), [])
            self.assertEqual(list(app_resources.rglob("*.pyc")), [])


if __name__ == "__main__":
    unittest.main()
