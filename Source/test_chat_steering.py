import threading
import time
import unittest
from unittest.mock import patch

from chat_runtime import ChatService, UPDATE_DENIED, UPDATE_NOT_STARTED
import test_chat_runtime as fixtures


class ChatSteeringTests(unittest.TestCase):
    """An update joins the running turn; it never cancels work in progress."""

    def setUp(self):
        self.fixture = fixtures.ChatRuntimeTests(); self.fixture.setUp()
        self.addCleanup(self.fixture.doCleanups)
        self.started = threading.Event(); self.release = threading.Event()
        self.addCleanup(self.release.set)

    def streaming(self, payload, cancel, delta):
        """A reply that streams until the test releases it, or Stop cancels it."""
        delta("Partial answer")
        self.started.set()
        while not self.release.wait(.01):
            if cancel.is_set(): raise InterruptedError("interrupted")
        delta(" finished")
        return fixtures.response("Partial answer finished")

    def wait_done(self, service, seconds=4):
        deadline = time.monotonic() + seconds
        while service.busy and time.monotonic() < deadline: time.sleep(.01)
        self.assertFalse(service.busy)

    def steer(self, service, text="New direction"):
        service.handle({"command": "steer", "id": service.chat["id"], "text": text})

    def user_text(self, message):
        return [block["text"] for block in message["content"] if block.get("type") == "text"]

    def test_update_waits_for_the_streaming_reply_then_joins_the_same_turn(self):
        service, transport = self.fixture.service([self.streaming, fixtures.response("Updated answer")])
        self.fixture.send(service); self.assertTrue(self.started.wait(2))
        started_at = service.turn_started_at
        self.steer(service)
        self.assertFalse(service.cancel.is_set())
        self.assertEqual(len(transport.requests), 1)
        saved = self.fixture.store.load(service.chat["id"])
        self.assertEqual(saved["pending_update"]["content"][0]["text"], "New direction")
        self.assertTrue(service.busy)
        states = [event for event in self.fixture.events if event.get("event") == "state"]
        self.assertFalse(states[-1]["interrupting"])
        self.release.set(); self.wait_done(service)
        self.assertEqual(len(transport.requests), 2)
        messages = transport.requests[-1]["messages"]
        self.assertEqual(self.user_text(messages[-2]), ["Partial answer finished"])
        self.assertEqual(messages[-1]["role"], "user")
        self.assertEqual(messages[-1]["content"][0], {"type": "text", "text": "New direction"})
        self.assertEqual([item["text"] for item in service.chat["entries"] if item["kind"] == "assistant"],
                         ["Partial answer finished", "Updated answer"])
        self.assertEqual(service.chat["status"], "ready")
        self.assertNotIn("pending_update", self.fixture.store.load(service.chat["id"]))
        self.assertIsNotNone(started_at)

    def test_stop_after_an_update_keeps_it_without_running_it(self):
        service, transport = self.fixture.service([self.streaming])
        self.fixture.send(service); self.assertTrue(self.started.wait(2))
        self.steer(service); service.handle({"command": "stop"})
        self.wait_done(service)
        self.assertEqual(len(transport.requests), 1)
        self.assertEqual(service.chat["status"], "stopped")
        self.assertEqual(service.chat["messages"][-1]["content"][0]["text"], "New direction")
        self.assertNotIn("pending_update", self.fixture.store.load(service.chat["id"]))

    def test_updates_sent_before_the_boundary_reach_the_model_together_in_order(self):
        service, transport = self.fixture.service([self.streaming, fixtures.response()])
        self.fixture.send(service); self.assertTrue(self.started.wait(2))
        self.steer(service, "First update"); self.steer(service, "Second update")
        self.assertEqual([item["text"] for item in service.chat["entries"] if item["kind"] == "user"][-2:],
                         ["First update", "Second update"])
        self.release.set(); self.wait_done(service)
        self.assertEqual(len(transport.requests), 2)
        last = transport.requests[-1]["messages"][-1]
        self.assertEqual(self.user_text(last), ["First update", "Second update"])
        self.assertEqual(sum(self.user_text(message) == ["First update", "Second update"]
                             for message in transport.requests[-1]["messages"]), 1)

    def test_update_answers_a_pending_approval_and_the_rest_of_its_batch_waits(self):
        first = "*** Begin Patch\n*** Add File: never.txt\n+never\n*** End Patch"
        second = "*** Begin Patch\n*** Add File: later.txt\n+later\n*** End Patch"
        batch = {"role": "assistant", "stop_reason": "tool_use", "usage": {"input_tokens": 1}, "content": [
            {"type": "tool_use", "id": "first", "name": "apply_patch", "input": {"patch": first}},
            {"type": "tool_use", "id": "second", "name": "apply_patch", "input": {"patch": second}}]}
        service, transport = self.fixture.service([batch, fixtures.response("Updated")])
        self.fixture.send(service); self.fixture.approval(service)
        self.steer(service); self.wait_done(service)
        self.assertIsNone(service.approval)
        self.assertFalse((self.fixture.root / "never.txt").exists())
        self.assertFalse((self.fixture.root / "later.txt").exists())
        messages = transport.requests[-1]["messages"]
        results = {block["tool_use_id"]: block for message in messages for block in message["content"] if block["type"] == "tool_result"}
        self.assertEqual(results["first"]["content"][0]["text"], UPDATE_DENIED)
        self.assertEqual(results["second"]["content"][0]["text"], UPDATE_NOT_STARTED)
        self.assertTrue(all(block["is_error"] for block in results.values()))
        self.assertEqual(messages[-1]["content"][0]["text"], "New direction")
        self.assertIn({"event": "approval", "approval": None}, self.fixture.events)

    def test_update_leaves_a_helpers_approval_with_the_user(self):
        service, _ = self.fixture.service([])
        service.approval = {"id": "helper-action", "summary": "Helper · write", "workspace": str(self.fixture.root)}
        service.approval_event.clear()
        service._working = True
        self.addCleanup(setattr, service, "_working", False)
        self.assertFalse(service._answer_with_update())
        self.assertFalse(service.approval_event.is_set())
        self.assertFalse(service._update_answered_approval)

    def test_update_dismisses_only_the_question_the_turn_waits_for(self):
        ask = {"role": "assistant", "stop_reason": "tool_use", "usage": {"input_tokens": 1}, "content": [
            {"type": "tool_use", "id": "ask", "name": "request_user_input",
             "input": {"questions": [{"id": "db", "question": "Which database?"}]}}]}
        service, transport = self.fixture.service([ask, fixtures.response("Using Postgres")])
        self.fixture.send(service)
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline and not any(
                item.get("question", {}).get("status") == "pending" for item in service.chat["entries"]):
            time.sleep(.01)
        self.steer(service, "Postgres, please"); self.wait_done(service)
        card = next(item for item in service.chat["entries"] if item["kind"] == "question")
        self.assertEqual(card["question"]["status"], "dismissed")
        messages = transport.requests[-1]["messages"]
        self.assertIn('"status": "dismissed"', messages[-2]["content"][0]["content"][0]["text"])
        self.assertEqual(messages[-1]["content"][0]["text"], "Postgres, please")

    def test_update_that_arrives_as_the_turn_ends_continues_it(self):
        service, transport = self.fixture.service([fixtures.response("First answer"), fixtures.response("Second answer")])
        original, steered = service.publish, []
        def publish(*args, **kwargs):
            # The run's closing save: the reply is final but the turn is busy.
            if not steered and service.busy and service.chat.get("status") == "ready":
                steered.append(True); self.steer(service, "Late direction")
            return original(*args, **kwargs)
        service.publish = publish
        self.fixture.send(service); self.wait_done(service)
        self.assertEqual(steered, [True])
        self.assertEqual(len(transport.requests), 2)
        self.assertEqual(transport.requests[1]["messages"][-1]["content"][0]["text"], "Late direction")
        self.assertEqual(service.chat["entries"][-1]["text"], "Second answer")
        self.assertEqual(service.chat["status"], "ready")

    def test_invalid_update_does_not_touch_active_work(self):
        service, _ = self.fixture.service([self.streaming])
        self.fixture.send(service); self.assertTrue(self.started.wait(2))
        with self.assertRaises(ValueError): self.steer(service, "")
        self.assertFalse(service.cancel.is_set())
        self.assertNotIn("pending_update", service.chat)
        service.handle({"command": "stop"}); self.wait_done(service)

    def test_crash_recovers_the_update_as_user_input_without_running_it(self):
        service, transport = self.fixture.service([])
        pending = service.prepare_update({"text": "Saved direction"})
        service.chat["entries"].append(pending["entry"])
        service.chat["pending_update"] = pending; service.chat["status"] = "stopped"; service.save()
        recovered = ChatService(self.fixture.store, transport, self.fixture.events.append)
        recovered.initialize()
        self.assertEqual(recovered.chat["messages"][-1]["content"][0]["text"], "Saved direction")
        self.assertEqual(recovered.chat["status"], "interrupted")
        self.assertFalse(recovered.busy); self.assertEqual(transport.requests, [])

    def test_git_inspection_does_not_block_stop_or_touch_model_history(self):
        service, _ = self.fixture.service([self.streaming])
        self.fixture.send(service); self.assertTrue(self.started.wait(2))
        git_entered = threading.Event(); git_release = threading.Event()
        self.addCleanup(git_release.set)
        def blocked_git(workspace): git_entered.set(); git_release.wait(3); return None
        with patch("chat_runtime.git_status", side_effect=blocked_git):
            service.handle({"command": "git_status", "id": service.chat["id"]})
            self.assertTrue(git_entered.wait(2))
            service.handle({"command": "stop"})
            self.assertTrue(service.cancel.is_set())
            self.wait_done(service); git_release.set()

    def test_idle_update_starts_immediately_as_an_ordinary_turn(self):
        service, transport = self.fixture.service([fixtures.response()])
        self.steer(service, "Already idle")
        self.wait_done(service)
        self.assertEqual(transport.requests[0]["messages"][0]["content"][0]["text"], "Already idle")

    def test_running_shell_finishes_and_its_real_result_precedes_the_update(self):
        call = {"content": [{"type": "tool_use", "id": "shell", "name": "run_shell", "input": {
            "command": "printf started > started.txt; sleep 1; printf finished > finished.txt; printf done", "timeout": 15}}],
            "stop_reason": "tool_use"}
        service, transport = self.fixture.service([call, fixtures.response("Updated")])
        service.handle({"command": "configure", "approvalMode": "yolo"})
        self.fixture.send(service)
        deadline = time.monotonic() + 3
        while not (self.fixture.root / "started.txt").exists() and time.monotonic() < deadline: time.sleep(.01)
        self.assertTrue((self.fixture.root / "started.txt").exists())
        self.steer(service)
        self.assertFalse(service.cancel.is_set())
        self.wait_done(service, seconds=8)
        self.assertEqual((self.fixture.root / "finished.txt").read_text(), "finished")
        messages = transport.requests[-1]["messages"]
        results = [block for message in messages for block in message["content"] if block["type"] == "tool_result"]
        self.assertEqual(len(results), 1)
        self.assertFalse(results[0]["is_error"])
        self.assertNotIn("cancelled", str(results[0]["content"]))
        self.assertNotIn("New direction", str(results))
        self.assertEqual(messages[-1]["content"][0]["text"], "New direction")


if __name__ == "__main__": unittest.main()
