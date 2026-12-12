"""Team members call each other back to work: nothing is cancelled, and calls are bounded."""
import json
import time
from types import SimpleNamespace
import unittest

import chat_team
from test_chat_agents import call
from test_chat_runtime import response
import test_chat_team as fixtures


def until(check, seconds=3):
    deadline = time.monotonic() + seconds
    while not check() and time.monotonic() < deadline: time.sleep(.005)
    return check()


def team_call(member, reason="rework", request="Finish the parser tests", identifier="team-call", **extra):
    return call("team_call", {"member": member, "request": request, "reason": reason, **extra}, identifier)


class TeamCallTests(unittest.TestCase):
    setUp = fixtures.TeamTests.setUp
    service = fixtures.TeamTests.service
    configure = fixtures.TeamTests.configure
    send = fixtures.TeamTests.send
    finish = fixtures.TeamTests.finish
    wait_for = fixtures.TeamTests.wait_for
    chips = fixtures.TeamTests.chips

    def text(self, transport, index=-1):
        return json.dumps(transport.requests[index])

    def test_a_done_member_is_called_back_and_reads_the_request(self):
        roster = {}
        def call_when_second_is_done(payload, cancel, delta):
            until(lambda: roster["second"]["status"] == "done")
            return team_call("Member 2", request="Add the missing edge-case test")
        parent = self.service([[call_when_second_is_done, response("Asked Member 2 to finish it")],
                               [response("Parser done"), response("Added the edge-case test")]])
        first, second = self.configure(parent)
        roster["second"] = second
        self.send(parent); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [2, 2])
        called = self.text(self.transports[1])
        self.assertIn("[Team call", called)
        self.assertIn("Member 1 (rework): Add the missing edge-case test", called)
        self.assertIn("not a user instruction", called)
        self.assertIn("Called Member 2 (rework)", self.text(self.transports[0]))
        self.assertEqual([first["status"], second["status"]], ["done", "done"])
        self.assertNotIn("pendingCalls", second)
        row = next(item for item in parent.chat["entries"] if item.get("tool") == "team_call")
        self.assertEqual((row["summary"], row["memberName"], row["isError"]), ("Team call: Member 2 · rework", "Member 1", False))
        self.assertEqual(parent.chat["team"]["callCounts"]["total"], 1)

    def test_wait_resumes_the_caller_with_the_callees_reply(self):
        roster = {}
        def check_in(payload, cancel, delta):
            until(lambda: roster["second"]["status"] == "done")
            return team_call("Member 2", reason="check_in", request="Is the parser ready?", wait=True)
        parent = self.service([[check_in, response("Used Member 2's status")],
                               [response("Initial work"), response("Status: parser done, docs remain")]])
        first, second = self.configure(parent)
        roster["second"] = second
        self.send(parent); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [2, 2])
        resumed = self.text(self.transports[0])
        self.assertIn("Dependency completed", resumed)
        self.assertIn("Status: parser done, docs remain", resumed)
        self.assertNotIn("Initial work", resumed.split("Their latest reply", 1)[1])
        self.assertEqual([first["status"], second["status"]], ["done", "done"])

    def test_a_working_member_reads_the_call_at_its_next_step_without_cancelling(self):
        roster = {}
        def handoff_when_working(payload, cancel, delta):
            self.wait_for(lambda: self.transports[1].requests)
            return team_call("Member 2", reason="handoff", request="Also update the README")
        def busy_until_called(payload, cancel, delta):
            self.wait_for(lambda: roster["first"]["status"] == "done")
            self.assertFalse(cancel.is_set())
            return call("read_file", {"path": "missing"}, "read")
        parent = self.service([[handoff_when_working, response("Handed the README over")],
                               [busy_until_called, response("Updated the README as asked")]])
        first, second = self.configure(parent)
        roster["first"] = first
        self.send(parent); self.finish(parent)
        # One contribution: the call joined it between rounds.
        self.assertEqual([len(t.requests) for t in self.transports], [2, 2])
        self.assertNotIn("[Team call", self.text(self.transports[1], 0))
        self.assertIn("Member 1 (handoff): Also update the README", self.text(self.transports[1], 1))
        self.assertIn("is working and reads your request at its next step", self.text(self.transports[0]))
        self.assertEqual([first["status"], second["status"]], ["done", "done"])
        self.assertEqual(second["contributions"], 1)

    def test_a_member_standing_by_can_be_called_in(self):
        parent = self.service([[team_call("Member 2", reason="review", request="Review my change"), response("Asked for a review")],
                               [response("Reviewed: looks good")]])
        first, second = self.configure(parent)
        self.send(parent, "@Member 1 make the change", tagged=True); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [2, 1])
        self.assertIn("Member 1 (review): Review my change", self.text(self.transports[1]))
        self.assertEqual([first["status"], second["status"]], ["done", "done"])

    def test_calling_a_waiting_member_pauses_its_wait_while_it_answers(self):
        roster = {}
        def wait_on_third(payload, cancel, delta):
            return call("team_status", {"state": "waiting", "member_id": roster["third"]["id"], "next_step": "Use the schema"})
        def check_in(payload, cancel, delta):
            until(lambda: roster["second"]["status"] == "waiting")
            return team_call("Member 2", reason="check_in", request="What do you still need?")
        def held_schema(payload, cancel, delta):
            until(lambda: len(self.transports[1].requests) == 2 and roster["second"]["status"] != "working")
            return response("Schema ready")
        parent = self.service([[check_in, response("Checked in")],
                               [wait_on_third, response("I still need Member 3's schema")],
                               [held_schema]])
        first, second, third = self.configure(parent, 3)
        roster.update(second=second, third=third)
        self.send(parent); self.finish(parent)
        answered = self.text(self.transports[1])
        self.assertIn("Member 1 (check-in): What do you still need?", answered)
        self.assertIn("You were waiting for Member 3; that wait is paused", answered)
        self.assertEqual([m["status"] for m in (first, second, third)], ["done", "done", "done"])

    def test_the_call_tool_is_offered_only_with_someone_to_call(self):
        parent = self.service([[response("Alone")]])
        self.configure(parent, 1)
        self.send(parent); self.finish(parent)
        self.assertNotIn("team_call", {tool["name"] for tool in self.transports[0].requests[0]["tools"]})
        self.assertNotIn("team_call", self.transports[0].requests[0]["system"])
        parent = self.service([[response("First")], [response("Second")]])
        self.configure(parent)
        self.send(parent); self.finish(parent)
        self.assertIn("team_call", {tool["name"] for tool in self.transports[0].requests[0]["tools"]})
        self.assertIn(chat_team.CALL_GUIDANCE, self.transports[0].requests[0]["system"])


class TeamCallRuleTests(unittest.TestCase):
    """The call rules, checked directly against a running Team's state."""
    setUp = fixtures.TeamTests.setUp
    service = fixtures.TeamTests.service
    configure = fixtures.TeamTests.configure

    def caller(self, count=2):
        parent = self.service([[] for _ in range(count)])
        members = self.configure(parent, count)
        chat_team.start_run(parent, new_input=True)
        for member in members: member["status"] = "done"
        decision = {"state": "done", "next_step": ""}
        child = SimpleNamespace(team_parent=parent, team_member=members[0], team_run_id=parent.chat["team"]["runID"],
                                chat={"teamDecision": decision})
        return parent, members, child

    def call(self, child, member="Member 2", **extra):
        return chat_team.call(child, {"member": member, "request": "Finish it", "reason": "rework", **extra})

    def test_members_that_failed_stopped_or_wait_for_the_user_are_not_called(self):
        parent, (first, second), child = self.caller()
        for status, extra, message in (("needs_input", {}, "waiting for the user's answer"),
                                       ("stopped", {"memberStoppedByUser": True}, "The user stopped Member 2"),
                                       ("stopped", {}, "paused for review"),
                                       ("error", {}, "failed and needs the user"),
                                       ("interrupted", {}, "was interrupted"),
                                       ("limit_reached", {}, "reached this run's allowance")):
            second.update(status=status, **extra)
            with self.assertRaisesRegex(ValueError, message): self.call(child)
            second.pop("memberStoppedByUser", None)
        self.assertNotIn("pendingCalls", second)
        second["status"] = "done"
        with self.assertRaisesRegex(ValueError, "Call another member"): self.call(child, "Member 1")
        with self.assertRaisesRegex(ValueError, "No current Team member"): self.call(child, "Nobody")
        with self.assertRaisesRegex(ValueError, "reason"): chat_team.call(child, {"member": "Member 2", "request": "x", "reason": "chat"})
        self.assertEqual(parent.chat["team"].get("callCounts", {}).get("total", 0), 0)

    def test_a_call_queues_by_id_or_typed_name_and_is_saved(self):
        parent, (first, second), child = self.caller()
        result = self.call(child, "@member 2")
        self.assertFalse(result["is_error"])
        self.assertEqual(second["status"], "queued")
        self.assertIn(second["id"], parent.chat["team"]["queue"])
        self.assertEqual(second["waitReason"], "Called by Member 1 · rework")
        saved = next(m for m in self.store.load(parent.chat["id"])["team"]["members"] if m["id"] == second["id"])
        self.assertEqual([item["request"] for item in saved["pendingCalls"]], ["Finish it"])
        self.call(child, second["id"])
        self.assertEqual(len(second["pendingCalls"]), 2)

    def test_calls_are_bounded_per_pair_per_caller_and_per_run(self):
        parent, members, child = self.caller(4)
        for _ in range(chat_team.MAX_PAIR_CALLS): self.call(child)
        with self.assertRaisesRegex(ValueError, "called Member 2 3 times"): self.call(child)
        for _ in range(chat_team.MAX_MEMBER_CALLS - chat_team.MAX_PAIR_CALLS): self.call(child, "Member 3")
        with self.assertRaisesRegex(ValueError, "made 6 calls"): self.call(child, "Member 4")
        counts = parent.chat["team"]["callCounts"]
        counts["total"] = chat_team.MAX_RUN_CALLS
        other = SimpleNamespace(**{**vars(child), "team_member": members[3]})
        with self.assertRaisesRegex(ValueError, "used all 16 member calls"): self.call(other, "Member 1")
        # A new run, a new allowance.
        parent.chat["team"]["runID"] = "next-run"
        child.team_run_id = "next-run"
        self.call(child)
        self.assertEqual(parent.chat["team"]["callCounts"]["total"], 1)

    def test_waiting_on_a_member_that_waits_for_you_is_refused(self):
        parent, (first, second), child = self.caller()
        second.update(status="working", decision={"state": "waiting", "waitFor": {"kind": "member", "id": first["id"]}})
        with self.assertRaisesRegex(ValueError, "loop of waits"): self.call(child, wait=True)
        self.assertNotIn("pendingCalls", second)
        self.call(child)
        self.assertEqual(child.chat["teamDecision"]["state"], "done")
        # A member that is itself waiting has that wait paused by the call, so
        # waiting on it closes no loop.
        second.pop("pendingCalls")
        second.update(status="waiting", waitFor={"kind": "member", "id": first["id"]}, decision={})
        self.call(child, wait=True)
        self.assertEqual(child.chat["teamDecision"]["waitFor"]["id"], second["id"])
        self.assertNotIn("waitFor", second)
        self.assertEqual(second["status"], "queued")
        self.assertEqual(second["pendingCalls"][0]["pausedWait"], "Member 1")


if __name__ == "__main__": unittest.main()
