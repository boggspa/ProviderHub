"""A finished delegate helper continues with its own history; uncertain helpers never do."""
import threading
from types import SimpleNamespace
import unittest

from chat_agents import CONTINUE_NOTE, _helper, background_running, delegate_status, recover_agents, validate_delegate
from chat_runtime import ChatService, entry
import test_chat_agents as fixtures
from test_chat_agents import call
from test_chat_runtime import response


class HelperContinuationTests(unittest.TestCase):
    setUp = fixtures.AgentTests.setUp
    service = fixtures.AgentTests.service
    send = fixtures.AgentTests.send
    finish = fixtures.AgentTests.finish
    wait_for = fixtures.AgentTests.wait_for

    def continue_first(self, parent, task="Add tests for the edge cases", identifier="continue", **extra):
        """The parent's reply that continues the chat's first saved helper."""
        def reply(payload, cancel, delta):
            return call("delegate", {"agent_id": parent.chat["agents"][0]["id"], "task": task, **extra}, identifier)
        return reply

    def result_text(self, identifier):
        """The tool result the parent's model read for one of its calls."""
        for message in self.transport.requests[-1]["messages"]:
            for block in message["content"]:
                if block.get("type") == "tool_result" and block["tool_use_id"] == identifier:
                    return block["content"][0]["text"]
        self.fail("no result for " + identifier)

    def record(self, parent, **fields):
        return {"id": "a" * 32, "title": "Helper", "status": "ready", "route": parent.chat["route"],
                "account": parent.chat["account"], "scope": parent.choice()["scope"], "label": "Ollama",
                "workspace": parent.chat["workspace"], "approvalMode": "yolo", "effort": "", "readOnly": False,
                "entries": [entry("user", "Old task"), entry("assistant", "Old answer")],
                "messages": [{"role": "user", "content": [{"type": "text", "text": "Old task"}]},
                             {"role": "assistant", "content": [{"type": "text", "text": "Old answer"}]}], **fields}

    def test_a_finished_helper_continues_with_its_own_history(self):
        parent = self.service([], [[response("Parser written")], [response("Edge-case tests added")]])
        self.transport.responses[:] = [call("delegate", {"task": "Write the parser"}, "first"),
                                       self.continue_first(parent), response("All done")]
        self.send(parent); self.finish(parent)
        self.assertEqual(len(parent.chat["agents"]), 1)
        helper = parent.chat["agents"][0]
        self.assertEqual((helper["status"], helper["continuations"], helper["task"]),
                         ("ready", 1, "Add tests for the edge cases"))
        self.assertEqual([item["text"] for item in helper["entries"] if item["kind"] in {"user", "assistant"}],
                         ["Write the parser", "Parser written", "Add tests for the edge cases", "Edge-case tests added"])
        # The continuation ran with the helper's whole provider history, on its model.
        sent = self.children[1].requests[0]
        texts = [block["text"] for message in sent["messages"] for block in message["content"] if block.get("type") == "text"]
        self.assertEqual(texts[0], "Write the parser")
        self.assertIn("Parser written", texts)
        self.assertEqual(texts[-1], CONTINUE_NOTE + "Add tests for the edge cases")
        self.assertEqual(sent["model"], self.children[0].requests[0]["model"])
        # The parent reads only this run's answer, labelled as a continuation.
        result = self.result_text("continue")
        self.assertIn(f"Helper {helper['id']}", result)
        self.assertIn("(continued, ready)", result)
        self.assertIn("Edge-case tests added", result)
        self.assertNotIn("Parser written", result)
        rows = [item for item in parent.chat["entries"] if item.get("tool") == "delegate"]
        self.assertEqual([row.get("agentID") for row in rows], [helper["id"]] * 2)
        self.assertEqual(rows[1]["summary"], "Continue helper: Add tests for the edge cases")
        self.assertEqual(parent.chat["delegationsThisTurn"], 2)
        saved = self.store.load(parent.chat["id"])["agents"]
        self.assertEqual([(agent["id"], agent["continuations"]) for agent in saved], [(helper["id"], 1)])

    def test_only_a_helper_that_finished_normally_continues(self):
        parent = self.service([], [])
        identifier = "a" * 32
        for status, message in (("working", "still working"), ("error", "failed before finishing"),
                                ("stopped", "was stopped"), ("interrupted", "was interrupted"),
                                ("limit_reached", "reached its run limit")):
            parent.chat["agents"] = [self.record(parent, status=status)]
            with self.assertRaisesRegex(ValueError, message):
                validate_delegate(parent, {"agent_id": identifier, "task": "More"})
        parent.chat["agents"] = [self.record(parent)]
        self.assertEqual(validate_delegate(parent, {"agent_id": identifier, "task": "More"})[0]["id"], parent.choice()["id"])
        for args, message in (({"agent_id": "missing", "task": "More"}, "No helper with that ID"),
                              ({"agent_id": identifier, "task": "More", "choice": parent.models[1]["id"]}, "keeps its own model"),
                              ({"agent_id": identifier, "task": "More", "effort": "low"}, "keeps its own model"),
                              ({"tasks": [{"task": "A", "agent_id": identifier}, {"task": "B"}]}, "Lanes are always new")):
            with self.assertRaisesRegex(ValueError, message): validate_delegate(parent, args)
        parent.chat["agents"] = [self.record(parent, workspace="/elsewhere")]
        with self.assertRaisesRegex(ValueError, "another folder"):
            validate_delegate(parent, {"agent_id": identifier, "task": "More"})
        parent.chat["agents"] = [self.record(parent, route="ollama/gone")]
        with self.assertRaisesRegex(ValueError, "no longer enabled"):
            validate_delegate(parent, {"agent_id": identifier, "task": "More"})
        parent.chat["agents"] = [self.record(parent, scope="another-connection")]
        with self.assertRaisesRegex(ValueError, "connection changed"):
            validate_delegate(parent, {"agent_id": identifier, "task": "More"})
        parent.chat["agents"] = [self.record(parent)]
        parent._delegations = 4
        with self.assertRaisesRegex(ValueError, "four-helper limit"):
            validate_delegate(parent, {"agent_id": identifier, "task": "More"})

    def test_a_continued_helper_takes_todays_approval_mode_and_keeps_its_identity(self):
        parent = self.service([], [[]])
        parent.chat["approvalMode"] = "manual"
        record = self.record(parent, continuations=1, effort="high")
        child = _helper(parent, {"task": "New task"}, parent.choice(), "low", "call", parallel=False, resume=record)
        self.assertEqual(child.chat["approvalMode"], "manual", "a saved YOLO helper never outlives today's mode")
        self.assertEqual((child.chat["id"], child.chat["continuations"], child.chat["effort"]), (record["id"], 2, "low"))
        self.assertEqual(child.role, "delegate")
        self.assertEqual(child.entry_floor, 2)
        self.assertEqual(child.chat["messages"][-1]["content"][0]["text"], CONTINUE_NOTE + "New task")
        self.assertNotIn("memberID", child.chat)

    def test_a_continued_lane_stays_read_only(self):
        parent = self.service([], [[response("Lane A")], [response("Lane B")], [response("Lane A again")]])
        lanes = {"tasks": [{"task": "Look at A"}, {"task": "Look at B"}]}
        self.transport.responses[:] = [call("delegate", lanes, "lanes"), self.continue_first(parent, "Look deeper at A"),
                                       response("Done")]
        self.send(parent); self.finish(parent)
        lane = parent.chat["agents"][-1]
        self.assertEqual((lane["task"], lane["readOnly"], lane["continuations"]), ("Look deeper at A", True, 1))
        offered = {tool["name"] for tool in self.children[2].requests[0]["tools"]}
        self.assertIn("read_file", offered)
        self.assertFalse(offered & {"apply_patch", "run_shell", "delegate"})

    def test_a_background_continuation_reports_its_own_result(self):
        release = threading.Event(); self.addCleanup(release.set)
        def slow(payload, cancel, delta):
            release.wait(3); return response("Second answer")
        parent = self.service([], [[response("First answer")], [slow]])
        self.transport.responses[:] = [call("delegate", {"task": "First"}, "first"),
                                       self.continue_first(parent, "Second", background=True), response("Carrying on")]
        self.send(parent); self.finish(parent)
        helper_id = parent.chat["agents"][0]["id"]
        self.assertTrue(background_running(parent))
        with self.assertRaisesRegex(ValueError, "still working"):
            validate_delegate(parent, {"agent_id": helper_id, "task": "Third"})
        running = delegate_status(parent, {"agent_id": helper_id})["content"][0]["text"]
        self.assertIn("Still running", running)
        release.set()
        finished = delegate_status(parent, {"agent_id": helper_id, "wait_seconds": 5})["content"][0]["text"]
        self.assertIn("Second answer", finished)
        self.assertNotIn("First answer", finished)
        self.wait_for(lambda: not background_running(parent))
        self.assertEqual(parent.chat["agents"][0]["status"], "ready")

    def test_status_reads_the_latest_run_of_a_helper_continued_in_the_foreground(self):
        parent = self.service([], [[response("First answer")], [response("Second answer")]])
        self.transport.responses[:] = [call("delegate", {"task": "First", "background": True}, "first"), response("Waiting")]
        self.send(parent); self.finish(parent)
        self.wait_for(lambda: not background_running(parent))
        self.transport.responses[:] = [self.continue_first(parent, "Second"), response("Done")]
        self.send(parent); self.finish(parent)
        helper_id = parent.chat["agents"][0]["id"]
        # The registry still holds the first run; the second went back with its own call.
        self.assertNotIn("answer", delegate_status(parent, {})["content"][0]["text"])
        for _ in range(2):
            text = delegate_status(parent, {"agent_id": helper_id})["content"][0]["text"]
            self.assertIn("Second answer", text); self.assertNotIn("First answer", text)
            parent.background_helpers.clear()

    def test_a_failed_continuation_never_returns_the_earlier_answer(self):
        parent = self.service([], [[response("Parser written")], [RuntimeError("provider down")]])
        self.transport.responses[:] = [call("delegate", {"task": "Write the parser"}, "first"),
                                       self.continue_first(parent), response("Noted")]
        self.send(parent); self.finish(parent)
        result = self.result_text("continue")
        self.assertIn("(continued, error)", result)
        self.assertIn("Helper produced no final answer. Its model request failed: provider down", result)
        self.assertNotIn("Parser written", result)
        helper = parent.chat["agents"][0]
        self.assertEqual(helper["status"], "error")
        with self.assertRaisesRegex(ValueError, "failed before finishing"):
            validate_delegate(parent, {"agent_id": helper["id"], "task": "Again"})

    def test_a_team_member_continues_only_its_own_helpers(self):
        parent = self.service([], [])
        record = self.record(parent, memberID="member-a")
        parent.chat["agents"] = [record]
        member = SimpleNamespace(role="team", team_member={"id": "member-b"}, team_parent=parent, chat=parent.chat,
                                 choice=parent.choice, _delegations=0)
        arguments = {"agent_id": record["id"], "task": "More"}
        with self.assertRaisesRegex(ValueError, "another Team member"): validate_delegate(member, arguments)
        member.team_member = {"id": "member-a"}
        self.assertEqual(validate_delegate(member, arguments)[0]["id"], parent.choice()["id"])
        # A solo parent's own helpers carry no member, so a member's is not one of them.
        with self.assertRaisesRegex(ValueError, "another Team member"): validate_delegate(parent, arguments)

    def test_a_continuation_cut_short_by_a_crash_stays_for_inspection(self):
        parent = self.service([], [])
        record = self.record(parent, status="working", continuations=1)
        record["messages"].append(call("apply_patch", {"patch": "uncertain"}))
        chat = {"agents": [record]}
        self.assertTrue(recover_agents(chat, ChatService.settle))
        parent.chat["agents"] = chat["agents"]
        with self.assertRaisesRegex(ValueError, "was interrupted"):
            validate_delegate(parent, {"agent_id": record["id"], "task": "Carry on"})


if __name__ == "__main__": unittest.main()
