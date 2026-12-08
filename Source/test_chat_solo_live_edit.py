"""Mid-turn permissions and solo model, effort, and speed changes."""
import copy
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest

from chat_runtime import ChatService, ChatStore, SOLO_NOT_STARTED
from chat_sessions import ChatHost
from chat_tools import ChatToolRunner
from test_chat_runtime import FakeTransport, model, response


SPEEDS = [{"id": "fast", "label": "Fast", "detail": "2x speed"},
          {"id": "ultrafast", "label": "Ultrafast", "detail": "4x speed"}]


def tool_response(calls, text=""):
    content = ([{"type": "text", "text": text}] if text else []) + [
        {"type": "tool_use", "id": call_id, "name": name, "input": args}
        for call_id, name, args in calls
    ]
    return {"role": "assistant", "content": content, "stop_reason": "tool_use", "usage": {"input_tokens": 12}}


class SoloLiveEditTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.store = ChatStore(self.root, lock=False)
        self.events = []
        self.models = [
            {**model("ollama/test"), "speeds": SPEEDS, "label": "Alpha"},
            {**model("ollama/other", "work"), "label": "Beta"},
            {**model("claude/sonnet", "acct"), "label": "Claude Sonnet"},
        ]
        self.transports = []
        self.pending = []
        self.host = ChatHost(self.store, self.make_transport([]), self.events.append,
                             child_factory=self.next_transport)
        self.host.models = copy.deepcopy(self.models)
        self.addCleanup(self.host.shutdown)

    def make_transport(self, responses):
        transport = FakeTransport(list(responses))
        transport.rows = copy.deepcopy(self.models)
        return transport

    def next_transport(self):
        responses = self.pending.pop(0) if self.pending else []
        transport = self.make_transport(responses)
        self.transports.append(transport)
        return transport

    def create(self, choice=None, workspace=None):
        folder = workspace or self.root
        self.host.handle({"command": "create", "choice": choice or self.models[0]["id"], "workspace": str(folder)})
        return self.host.view_id

    def send(self, identifier, responses, text="Please work"):
        self.pending.append(responses)
        service = self.host.session(identifier)
        service.transport = self.next_transport()
        self.host.handle({"command": "send", "chat": identifier, "id": identifier, "text": text})
        return service, service.transport

    def wait(self, predicate, timeout=4):
        deadline = time.monotonic() + timeout
        while not predicate() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(predicate(), "condition did not settle in time")

    def test_approval_mode_tightening_mid_turn_asks_before_next_tool(self):
        chat_id = self.create()
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "yolo"})
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        executed = []

        class BlockingRunner(ChatToolRunner):
            def execute(inner, name, args):
                executed.append(args["command"])
                if args["command"] == "first":
                    entered.set()
                    release.wait(4)
                    self.assertFalse(inner.cancel_event.is_set())
                return {"content": [{"type": "text", "text": "ran " + args["command"]}],
                        "is_error": False, "summary": "Shell " + args["command"], "changed_files": []}

        service = self.host.session(chat_id)
        service.runner_type = BlockingRunner
        first = tool_response([("c1", "run_shell", {"command": "first"}), ("c2", "run_shell", {"command": "second"})])
        service, transport = self.send(chat_id, [first, response("All done")])
        self.assertTrue(entered.wait(3))
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "manual"})
        self.assertEqual(service.chat["approvalMode"], "manual")
        release.set()
        self.wait(lambda: service.approval is not None)
        self.assertEqual(executed, ["first"])
        self.host.handle({"command": "approve", "chat": chat_id, "id": service.approval["id"], "allow": False})
        self.wait(lambda: not service.busy)
        self.assertEqual(executed, ["first"])
        self.assertIn("Manual:", transport.requests[-1]["system"])
        self.assertEqual(self.store.load(chat_id)["approvalMode"], "manual")

    def test_approval_mode_loosening_to_yolo_auto_approves_pending_prompt(self):
        chat_id = self.create()
        first = tool_response([("c1", "run_shell", {"command": "printf auto > auto.txt"})])
        service, transport = self.send(chat_id, [first, response("Finished")])
        self.wait(lambda: service.approval is not None)
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "yolo"})
        self.wait(lambda: not service.busy)
        self.assertEqual((self.root / "auto.txt").read_text(), "auto")
        self.assertEqual(service.chat["approvalMode"], "yolo")
        self.assertTrue(any(e.get("event") == "approval" and e.get("approval") is None for e in self.events))
        self.assertIn("YOLO:", transport.requests[-1]["system"])

    def test_accept_edits_auto_approves_repo_patch_but_keeps_shell_prompt(self):
        subprocess.run(["git", "init", "--quiet", str(self.root)], check=True)
        chat_id = self.create()
        patch = "*** Begin Patch\n*** Add File: live.txt\n+ok\n*** End Patch"
        first = tool_response([("c1", "apply_patch", {"patch": patch})])
        service, _ = self.send(chat_id, [first, response("Patched")])
        self.wait(lambda: service.approval is not None)
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "accept_edits"})
        self.wait(lambda: not service.busy)
        self.assertEqual((self.root / "live.txt").read_text(), "ok\n")

        # Reset to manual; switching to accept_edits must leave a pending shell prompt open.
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "manual"})
        shell = tool_response([("c2", "run_shell", {"command": "echo still-asks"})])
        service, _ = self.send(chat_id, [shell, response("Done")])
        self.wait(lambda: service.approval is not None)
        approval_id = service.approval["id"]
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "accept_edits"})
        time.sleep(0.05)
        self.assertIsNotNone(service.approval)
        self.assertEqual(service.approval["id"], approval_id)
        self.host.handle({"command": "approve", "chat": chat_id, "id": approval_id, "allow": False})
        self.wait(lambda: not service.busy)

    def test_approval_mode_changes_live_for_working_team_and_auto_approves_member_prompt(self):
        chat_id = self.create()
        member = {"name": "Builder", "choice": self.models[0]["id"], "effort": "", "responsibility": ""}
        self.host.handle({"command": "configure_team", "chat": chat_id, "id": chat_id, "enabled": True, "members": [member]})
        shell = tool_response([("c1", "run_shell", {"command": "printf team > team.txt"})])
        self.pending.append([shell, response("Team done")])
        service = self.host.session(chat_id)
        self.host.handle({"command": "send", "chat": chat_id, "id": chat_id, "text": "Go"})
        self.wait(lambda: service.approval is not None)
        # Model/effort via solo configure stays blocked on a working Team.
        with self.assertRaisesRegex(ValueError, "Stop this chat"):
            self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "effort": "low"})
        # Approval mode applies live to the working Team and auto-approves its pending prompt.
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "yolo"})
        self.wait(lambda: not service.busy)
        self.assertEqual((self.root / "team.txt").read_text(), "team")
        self.assertEqual(service.chat["approvalMode"], "yolo")

    def test_solo_model_switch_during_stream_takes_effect_immediately(self):
        chat_id = self.create()
        started = threading.Event()

        def blocked_alpha(payload, cancel, delta):
            delta("Partial from Alpha")
            started.set()
            self.assertTrue(cancel.wait(3), "model switch did not cancel in-flight stream")
            raise InterruptedError("cancelled for switch")

        service, transport = self.send(chat_id, [blocked_alpha, response("Completed by Beta")])
        self.assertTrue(started.wait(3))
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id,
                          "choice": self.models[1]["id"], "effort": "high"})
        self.assertFalse(service.cancel.is_set(), "model switch must not trigger Stop/Steer cancel")
        self.wait(lambda: not service.busy)
        self.assertEqual(len(transport.requests), 2)
        self.assertEqual(transport.requests[0]["model"], "ollama/test")
        self.assertEqual(transport.requests[1]["model"], "ollama/other")
        self.assertEqual(transport.requests[1]["_provider_hub_account"], "work")
        self.assertEqual(transport.requests[1]["output_config"], {"effort": "high"})
        self.assertEqual(transport.requests[1]["messages"][-1]["role"], "user")
        self.assertIn("Partial from Alpha", str(transport.requests[1]["messages"]))
        saved = self.store.load(chat_id)
        self.assertEqual(saved["route"], "ollama/other")
        self.assertEqual(saved["account"], "work")
        self.assertEqual(saved["effort"], "high")
        self.assertEqual(len(saved["archives"]), 1)
        self.assertTrue(any(row["kind"] == "notice" and "Switched to Beta" in row["text"] for row in saved["entries"]))
        self.assertTrue(any(row["kind"] == "assistant" and row["text"] == "Completed by Beta" for row in saved["entries"]))

    def test_solo_effort_and_speed_change_during_stream_restarts_immediately_without_archiving(self):
        chat_id = self.create()
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "effort": "low"})
        started = threading.Event()

        def blocked_low(payload, cancel, delta):
            delta("Aborted low-effort start")
            started.set()
            self.assertTrue(cancel.wait(3), "effort/speed change did not cancel in-flight stream")
            raise InterruptedError("cancelled for settings")

        service, transport = self.send(chat_id, [blocked_low, response("High-effort fast answer")])
        self.assertTrue(started.wait(3))
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "effort": "high", "speed": "fast"})
        self.assertFalse(service.cancel.is_set())
        self.wait(lambda: not service.busy)
        self.assertEqual(len(transport.requests), 2)
        self.assertEqual(transport.requests[0].get("output_config"), {"effort": "low"})
        self.assertNotIn("speed", transport.requests[0])
        self.assertEqual(transport.requests[1].get("output_config"), {"effort": "high"})
        self.assertEqual(transport.requests[1].get("speed"), "fast")
        saved = self.store.load(chat_id)
        self.assertEqual(saved.get("archives", []), [])
        self.assertFalse(any(row["kind"] == "notice" and "Switched to" in row["text"] for row in saved["entries"]))
        assistant_texts = [row["text"] for row in saved["entries"] if row["kind"] == "assistant"]
        self.assertEqual(assistant_texts, ["High-effort fast answer"])

    def test_solo_model_switch_during_tool_waits_for_tool_and_skips_unstarted_calls(self):
        chat_id = self.create()
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "yolo"})
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        executed = []

        class SlowRunner(ChatToolRunner):
            def execute(inner, name, args):
                executed.append(args["command"])
                entered.set()
                release.wait(4)
                self.assertFalse(inner.cancel_event.is_set(), "model switch must never cancel an active tool")
                return {"content": [{"type": "text", "text": "tool-1 real output"}],
                        "is_error": False, "summary": "Ran tool 1", "changed_files": []}

        service = self.host.session(chat_id)
        service.runner_type = SlowRunner
        calls = tool_response([("c1", "run_shell", {"command": "tool-1"}), ("c2", "run_shell", {"command": "tool-2"})])
        service, transport = self.send(chat_id, [calls, response("Beta finished")])
        self.assertTrue(entered.wait(3))
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id,
                          "choice": self.models[1]["id"], "effort": "high"})
        # While the running tool finishes, summaries expose pendingChange without mutating saved route yet.
        pending = service.pending_solo_change()
        self.assertIsNotNone(pending)
        self.assertEqual(pending["choice"], self.models[1]["id"])
        self.assertEqual(service.chat["route"], "ollama/test")
        chats_events = [e for e in self.events if e.get("event") == "chats"]
        self.assertTrue(any(row.get("pendingChange", {}).get("choice") == self.models[1]["id"]
                            for row in chats_events[-1]["chats"] if row["id"] == chat_id))
        release.set()
        self.wait(lambda: not service.busy)
        self.assertEqual(executed, ["tool-1"])
        self.assertIsNone(service.pending_solo_change())
        self.assertEqual(transport.requests[-1]["model"], "ollama/other")
        self.assertIn("tool-1 real output", str(transport.requests[-1]["messages"]))
        saved = self.store.load(chat_id)
        archived_results = [block for msg in saved["archives"][0]["messages"]
                            for block in msg.get("content", []) if block.get("type") == "tool_result"]
        by_id = {block["tool_use_id"]: block["content"][0]["text"] for block in archived_results}
        self.assertEqual(by_id["c1"], "tool-1 real output")
        self.assertEqual(by_id["c2"], SOLO_NOT_STARTED)

    def test_solo_model_switch_to_claude_mid_turn_carries_current_turn_tool_results(self):
        chat_id = self.create()
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "yolo"})
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        class SlowRunner(ChatToolRunner):
            def execute(inner, name, args):
                entered.set()
                release.wait(4)
                return {"content": [{"type": "text", "text": "applied fix in app.py"}],
                        "is_error": False, "summary": "Patch app.py", "changed_files": ["app.py"]}

        service = self.host.session(chat_id)
        service.runner_type = SlowRunner
        calls = tool_response([("c1", "run_shell", {"command": "work"})])
        service, transport = self.send(chat_id, [calls, response("Claude finished")], text="Fix app.py")
        self.assertTrue(entered.wait(3))
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "choice": self.models[2]["id"]})
        release.set()
        self.wait(lambda: not service.busy)
        self.assertEqual(transport.requests[-1]["model"], "claude/sonnet")
        final_msg = transport.requests[-1]["messages"][-1]
        self.assertEqual(final_msg["role"], "user")
        self.assertIn("Fix app.py", str(final_msg))
        self.assertIn("applied fix in app.py", str(final_msg))

    def test_solo_switch_reverted_during_tool_or_unwinding_stream_keeps_active_model(self):
        # Part 1: revert while a tool is running.
        chat_id = self.create()
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "yolo"})
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        class SlowRunner(ChatToolRunner):
            def execute(inner, name, args):
                entered.set()
                release.wait(4)
                return {"content": [{"type": "text", "text": "done"}],
                        "is_error": False, "summary": "Shell", "changed_files": []}

        service = self.host.session(chat_id)
        service.runner_type = SlowRunner
        service, transport = self.send(chat_id, [tool_response([("c1", "run_shell", {"command": "x"})]), response("Kept Alpha")])
        self.assertTrue(entered.wait(3))
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "choice": self.models[1]["id"]})
        self.assertIsNotNone(service.pending_solo_change())
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "choice": self.models[0]["id"], "effort": "high"})
        self.assertIsNone(service.pending_solo_change())
        release.set()
        self.wait(lambda: not service.busy)
        self.assertEqual(transport.requests[-1]["model"], "ollama/test")
        self.assertEqual(transport.requests[-1].get("output_config"), {"effort": "high"})
        self.assertEqual(self.store.load(chat_id).get("archives", []), [])

        # Part 2: revert while the cancelled stream is still unwinding.
        started, unwind = threading.Event(), threading.Event()
        self.addCleanup(unwind.set)

        def slow_unwind(payload, cancel, delta):
            started.set()
            self.assertTrue(cancel.wait(3))
            unwind.wait(3)
            raise InterruptedError("cancelled")

        service, transport = self.send(chat_id, [slow_unwind, response("Restarted Alpha cleanly")])
        self.assertTrue(started.wait(3))
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "choice": self.models[1]["id"]})
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "choice": self.models[0]["id"], "effort": "high"})
        unwind.set()
        self.wait(lambda: not service.busy)
        self.assertEqual(service.chat["status"], "ready")
        self.assertEqual(len(transport.requests), 2)
        self.assertEqual(transport.requests[-1]["model"], "ollama/test")

    def test_workspace_and_invalid_configure_remain_blocked_without_interrupting(self):
        chat_id = self.create()
        other = self.root / "other"
        other.mkdir()
        started, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def blocked(payload, cancel, delta):
            started.set()
            release.wait(4)
            self.assertFalse(cancel.is_set())
            return response("Uninterrupted")

        service, _ = self.send(chat_id, [blocked])
        self.assertTrue(started.wait(3))
        with self.assertRaisesRegex(ValueError, "Stop this chat"):
            self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "workspace": str(other)})
        with self.assertRaisesRegex(ValueError, "workspace changed"):
            self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id,
                              "approvalMode": "yolo", "expectedWorkspace": str(other)})
        with self.assertRaises(ValueError):
            self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "invented"})
        with self.assertRaises(ValueError):
            self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "effort": "bogus"})
        with self.assertRaises(ValueError):
            self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "speed": "warp"})
        self.assertEqual(service.chat["approvalMode"], "manual")
        release.set()
        self.wait(lambda: not service.busy)
        self.assertEqual(service.chat["status"], "ready")

    def test_steer_with_staged_model_switch_hands_off_without_duplicating_steer(self):
        chat_id = self.create()
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "approvalMode": "yolo"})
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        class HeldRunner(ChatToolRunner):
            def execute(inner, name, args):
                entered.set()
                release.wait(4)
                return {"content": [{"type": "text", "text": "work finished"}],
                        "is_error": False, "summary": "Shell", "changed_files": []}

        service = self.host.session(chat_id)
        service.runner_type = HeldRunner
        service, transport = self.send(chat_id, [tool_response([("c1", "run_shell", {"command": "work"})]),
                                                 response("Beta took the steer")])
        self.assertTrue(entered.wait(3))
        self.host.handle({"command": "configure", "chat": chat_id, "id": chat_id, "choice": self.models[1]["id"]})
        self.host.handle({"command": "steer", "chat": chat_id, "id": chat_id, "text": "Pivot to Beta"})
        self.assertFalse(service.cancel.is_set(), "the running tool finishes; the update follows it")
        release.set()
        self.wait(lambda: not service.busy)
        self.assertEqual(len(transport.requests), 2)
        self.assertEqual(transport.requests[-1]["model"], "ollama/other")
        serialized = str(transport.requests[-1]["messages"])
        self.assertEqual(serialized.count("Pivot to Beta"), 1)
        self.assertIn("work finished", serialized)
        self.assertEqual(service.chat["route"], "ollama/other")


if __name__ == "__main__":
    unittest.main()
