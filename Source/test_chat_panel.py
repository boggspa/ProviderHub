"""Panel: the Boss and Captains take untagged messages and dispatch tasks to members.

Real ChatService scheduling with scripted providers, as test_chat_team. A Team
whose structure is "team" must behave exactly as before.
"""
import json
import time
import unittest
import unittest.mock

import chat_team
import chat_todos
from test_chat_agents import call
from test_chat_runtime import response
import test_chat_team as fixtures


def until(check, seconds=3):
    deadline = time.monotonic() + seconds
    while not check() and time.monotonic() < deadline: time.sleep(.005)
    return check()


def dispatch(member, brief="Write the parser tests", identifier="dispatch", **extra):
    if "task" not in extra and "task_id" not in extra: extra["task"] = "Parser tests"
    return call("panel_dispatch", {"member": member, "brief": brief, **extra}, identifier)


class PanelTests(unittest.TestCase):
    setUp = fixtures.TeamTests.setUp
    service = fixtures.TeamTests.service
    send = fixtures.TeamTests.send
    finish = fixtures.TeamTests.finish
    wait_for = fixtures.TeamTests.wait_for
    chips = fixtures.TeamTests.chips

    def configure(self, parent, ranks=("boss", "member", "member"), *, structure="panel", request="config-request"):
        specs = [{"choice": parent.models[i % 2]["id"], "name": f"Member {i + 1}", "effort": "",
                  "responsibility": f"Responsibility {i + 1}", "rank": rank} for i, rank in enumerate(ranks)]
        parent.handle({"command": "configure_team", "id": parent.chat["id"], "enabled": True,
                       "execution": {"mode": "contribution", "structure": structure},
                       "members": specs, "request": request})
        return (parent.chat.get("team") or {}).get("members")

    def notice(self, request):
        return next(e for e in reversed(self.events) if e.get("request") == request).get("notice")

    def text(self, transport, index=-1):
        return json.dumps(transport.requests[index])

    def tools(self, transport, index=0):
        return {tool["name"]: tool for tool in transport.requests[index]["tools"]}

    def test_an_untagged_message_runs_only_the_boss_and_captains(self):
        parent = self.service([[response("Boss plan")], [response("Captain plan")], []])
        boss, captain, member = self.configure(parent, ("boss", "captain", "member"))
        self.send(parent); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [1, 1, 0])
        self.assertEqual([boss["status"], captain["status"], member["status"]], ["done", "done", "ready"])
        request = next(e for e in parent.chat["entries"] if e["kind"] == "user")
        self.assertEqual(request["panelTo"], [{"id": boss["id"], "name": "Member 1"}, {"id": captain["id"], "name": "Member 2"}])
        self.assertNotIn("mentions", request)
        system = self.transports[0].requests[0]["system"]
        self.assertIn(chat_team.PANEL_GUIDANCE, system)
        self.assertIn(chat_team.LEAD_GUIDANCE, system)
        self.assertIn(chat_team.BOSS_GUIDANCE, system)
        self.assertIn(chat_team.CAPTAIN_GUIDANCE, self.transports[1].requests[0]["system"])
        tools = self.tools(self.transports[0])
        self.assertTrue(chat_team.PANEL_TOOLS <= set(tools))
        self.assertIn("member_ids", tools["team_status"]["input_schema"]["properties"])
        self.assertEqual([m["rank"] for m in chat_team.public(parent.chat["team"])["members"]], ["boss", "captain", "member"])

    def test_dispatch_starts_only_that_member_and_completes_its_task(self):
        parent = self.service([[dispatch("Member 2"), response("Dispatched the parser tests")],
                               [response("Parser tests written")], []])
        boss, second, third = self.configure(parent)
        self.send(parent); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [2, 1, 0])
        brief = self.text(self.transports[1], 0)
        self.assertIn("[Panel dispatch from Member 1", brief)
        self.assertIn("Write the parser tests", brief)
        self.assertIn("not a user instruction", brief)
        self.assertIn("A Panel lead dispatched a task to you", brief)
        task = chat_todos.tasks(parent.chat)[0]
        self.assertEqual((task["title"], task["owner"], task["status"]), ("Parser tests", second["id"], "completed"))
        self.assertEqual(task["assignedBy"], {"id": boss["id"], "name": "Member 1"})
        ledger = parent.chat["team"]["dispatches"]
        self.assertEqual([(row["to"], row["status"], row["evidence"]) for row in ledger], [(second["id"], "done", False)])
        reply = next(e for e in parent.chat["entries"] if e.get("memberID") == second["id"] and e["kind"] == "assistant")
        self.assertEqual(reply["dispatchID"], ledger[0]["id"])
        self.assertEqual([boss["status"], second["status"], third["status"]], ["done", "done", "ready"])
        self.assertNotIn("dispatch", second)
        member_tools = self.tools(self.transports[1])
        self.assertFalse(chat_team.PANEL_TOOLS & set(member_tools))
        self.assertNotIn("needs_input", member_tools["team_status"]["input_schema"]["properties"]["state"]["enum"])
        self.assertIn(chat_team.MEMBER_GUIDANCE, self.transports[1].requests[0]["system"])
        row = next(e for e in parent.chat["entries"] if e.get("tool") == "panel_dispatch")
        self.assertTrue(row["summary"].startswith("Panel dispatch: Member 2"), row["summary"])
        self.assertEqual(chat_team.public(parent.chat["team"])["dispatches"][0]["taskTitle"], "Parser tests")

    def test_waiting_on_several_members_resumes_the_lead_once_with_every_reply(self):
        wait_both = call("team_status", {"state": "waiting", "member_ids": ["Member 2", "Member 3"],
                                         "next_step": "Combine their results"}, "wait")
        parent = self.service([[dispatch("Member 2", task="Parser"),
                                dispatch("Member 3", "Write the docs", task="Docs", identifier="docs"),
                                wait_both, response("Combined the parser and the docs")],
                               [response("Parser done")], [response("Docs done")]])
        boss, second, third = self.configure(parent)
        self.send(parent); self.finish(parent)
        # Waiting ends the lead's turn at once; it resumes once, with both replies.
        self.assertEqual(len(self.transports[0].requests), 4)
        resumed = self.text(self.transports[0])
        self.assertIn("Dependency completed", resumed)
        self.assertIn("Parser done", resumed)
        self.assertIn("Docs done", resumed)
        self.assertEqual([m["status"] for m in (boss, second, third)], ["done"] * 3)
        self.assertEqual(sorted(row["status"] for row in parent.chat["team"]["dispatches"]), ["done", "done"])
        self.assertEqual({task["status"] for task in chat_todos.tasks(parent.chat)}, {"completed"})

    def test_await_returns_as_soon_as_a_watched_member_finishes(self):
        parent = self.service([[dispatch("Member 2"), call("panel_await", {"seconds": 60}, "watch"), response("Reviewed it")],
                               [response("Parser tests written")]])
        self.configure(parent, ("boss", "member"))
        # finish() allows four seconds: a 60 second await that did not wake would fail it.
        self.send(parent); self.finish(parent)
        watched = self.text(self.transports[0])
        self.assertIn("A watched member is no longer working", watched)
        self.assertIn("Parser tests written", watched)
        row = next(e for e in parent.chat["entries"] if e.get("tool") == "panel_await")
        self.assertFalse(row.get("isError"))

    def test_await_wakes_when_a_member_messages_the_lead(self):
        def ask(payload, cancel, delta):
            until(lambda: any(e.get("tool") == "panel_await" for e in parent.chat["entries"]))
            time.sleep(.2)
            return call("team_call", {"member": "Member 1", "request": "Which parser file?", "reason": "check_in"}, "ask")
        def answer(payload, cancel, delta):
            return response("Told it: parser.py")
        parent = self.service([[dispatch("Member 2"), call("panel_await", {"seconds": 60}, "watch"), answer],
                               [ask, response("Wrote the tests after asking")]])
        self.configure(parent, ("boss", "member"))
        self.send(parent); self.finish(parent)
        answered = self.text(self.transports[0], 2)
        self.assertIn("A teammate sent you a message", answered)
        self.assertIn("Which parser file?", answered)

    def test_members_cannot_dispatch_claim_ask_the_user_or_call_peers(self):
        steps = [call("panel_dispatch", {"member": "Member 3", "brief": "Help", "task": "Help"}, "a"),
                 call("team_task_update", {"title": "A new task"}, "b"),
                 call("team_call", {"member": "Member 3", "request": "Help me", "reason": "handoff"}, "c"),
                 call("team_status", {"state": "needs_input", "next_step": "Which file?"}, "d"),
                 response("Did it myself")]
        parent = self.service([steps])
        boss, second, third = self.configure(parent)
        self.send(parent, "@Member 2 tidy the imports", tagged=True); self.finish(parent)
        errors = [e["tool"] for e in parent.chat["entries"] if e.get("kind") == "tool" and e.get("isError")]
        self.assertEqual(errors, ["panel_dispatch", "team_task_update", "team_call", "team_status"])
        transcript = self.text(self.transports[0])
        self.assertIn("Only the Boss and Captains use panel_dispatch", transcript)
        self.assertIn("the Boss and Captains create and assign tasks", transcript)
        self.assertIn("members message the Boss or a Captain", transcript)
        self.assertIn("the leads decide what to ask the user", transcript)
        self.assertEqual([boss["status"], second["status"], third["status"]], ["ready", "done", "ready"])
        self.assertEqual(chat_todos.tasks(parent.chat), [])

    def test_leads_are_never_dispatched_and_busy_or_idle_members_are_refused(self):
        def busy(payload, cancel, delta):
            until(lambda: len(self.transports[0].requests) >= 5)
            return response("Parser done")
        parent = self.service([[call("team_call", {"member": "Member 3", "request": "Start", "reason": "handoff"}, "idle"),
                                dispatch("Member 2", task="Captain work", identifier="lead"),
                                dispatch("Member 3", task="Parser", identifier="first"),
                                dispatch("Member 3", "Write the docs", task="Docs", identifier="second"),
                                response("Planned")],
                               [response("Captain notes")], [busy]])
        self.configure(parent, ("boss", "captain", "member"))
        self.send(parent); self.finish(parent)
        transcript = self.text(self.transports[0])
        self.assertIn("Member 3 is not working on a task. Give it one with panel_dispatch", transcript)
        self.assertIn("Member 2 is a lead", transcript)
        self.assertIn('Member 3 is working on \\"Parser\\" for Member 1', transcript)
        self.assertEqual([task["title"] for task in chat_todos.tasks(parent.chat)], ["Parser"])
        self.assertEqual(parent.chat["team"].get("callCounts", {}).get("total", 0), 0)

    def test_a_lead_steers_a_working_member_without_spending_calls(self):
        def steer(payload, cancel, delta):
            until(lambda: self.transports[1].requests)
            return call("team_call", {"member": "Member 2", "request": "Also cover empty input", "reason": "handoff"}, "steer")
        def busy(payload, cancel, delta):
            until(lambda: len(self.transports[0].requests) >= 3)
            return call("read_file", {"path": "notes.txt"}, "read")
        (self.root / "notes.txt").write_text("Parser notes\n")
        parent = self.service([[dispatch("Member 2"), steer, response("Steered")],
                               [busy, response("Covered empty input too")]])
        boss, second = self.configure(parent, ("boss", "member"))
        self.send(parent); self.finish(parent)
        self.assertIn("Also cover empty input", self.text(self.transports[1], 1))
        self.assertEqual(second["contributions"], 1)
        self.assertEqual(parent.chat["team"].get("callCounts", {}).get("total", 0), 0)
        # A read counts as a tool result for the lane.
        self.assertTrue(parent.chat["team"]["dispatches"][0]["evidence"])

    def test_the_same_brief_after_a_lane_with_no_tool_results_is_refused(self):
        def block(payload, cancel, delta):
            task = chat_todos.tasks(parent.chat)[0]
            return call("team_task_update", {"task_id": task["id"], "status": "blocked"}, "block")
        def again(payload, cancel, delta):
            task = chat_todos.tasks(parent.chat)[0]
            return call("panel_dispatch", {"member": "Member 2", "brief": "Write the parser tests",
                                           "task_id": task["id"]}, "again")
        parent = self.service([[dispatch("Member 2", wait=True), again, response("Stopping here")],
                               [block, response("Blocked: there is no parser yet")]])
        self.configure(parent, ("boss", "member"))
        self.send(parent); self.finish(parent)
        self.assertIn("recorded no tool results", self.text(self.transports[0]))
        self.assertIn("Blocked: there is no parser yet", self.text(self.transports[0], 1))
        self.assertEqual(chat_todos.tasks(parent.chat)[0]["status"], "blocked")
        self.assertEqual(len(self.transports[1].requests), 2)

    def test_assign_schedules_a_task_without_starting_the_member(self):
        parent = self.service([[call("panel_assign", {"member": "Member 2", "task": "Docs", "detail": "Write the README"}, "assign"),
                                response("Scheduled")], []])
        boss, second = self.configure(parent, ("boss", "member"))
        self.send(parent); self.finish(parent)
        self.assertEqual(len(self.transports[1].requests), 0)
        task = chat_todos.tasks(parent.chat)[0]
        self.assertEqual((task["owner"], task["status"], task["detail"]), (second["id"], "pending", "Write the README"))
        self.assertEqual(second["status"], "ready")

    def test_an_idle_roster_edit_keeps_the_ledger_and_closes_leftover_lanes(self):
        parent = self.service([[dispatch("Member 2"), response("Dispatched the parser tests")], [response("Parser tests written")],
                               [dispatch("Docs", "Write the docs", "again", task="Docs"), response("Dispatched the docs")],
                               [response("Docs written")]])
        boss, second, third = self.configure(parent)
        self.send(parent); self.finish(parent)
        team = parent.chat["team"]
        done, usage = dict(team["dispatches"][0]), dict(team["runUsage"])
        # A lane left open, as Stop leaves one whose member was waiting.
        team["dispatches"].append({**done, "id": "open", "to": third["id"], "toName": "Member 3", "status": "working"})
        third["dispatch"] = {"id": "open", "task": done["task"], "taskTitle": "Parser tests", "fromName": "Member 1"}

        def edit(request):
            specs = [{"id": m["id"], "choice": m["choice"], "effort": "", "responsibility": m["responsibility"], "rank": m["rank"],
                      "name": "Docs" if m["id"] == third["id"] else m["name"]} for m in parent.chat["team"]["members"]]
            parent.handle({"command": "configure_team", "id": parent.chat["id"], "enabled": True, "members": specs, "request": request})
            return self.notice(request)

        with unittest.mock.patch.object(parent, "save", side_effect=OSError("disk full")):
            self.assertIn("disk full", edit("refused"))
        self.assertEqual((parent.chat["team"]["dispatches"][-1]["status"], "dispatch" in parent.chat["team"]["members"][2]),
                         ("working", True), "a save that fails leaves the lane as it was")
        self.assertIsNone(edit("renamed"))
        team = parent.chat["team"]
        kept, closed = team["dispatches"]
        self.assertEqual(kept, done)
        self.assertEqual((closed["id"], closed["status"], "ended" in closed), ("open", "superseded", True))
        self.assertEqual(team["runUsage"], usage)
        self.assertEqual([row["id"] for row in chat_team.public(team)["dispatches"]], [done["id"], "open"])
        self.assertFalse(any("dispatch" in member for member in team["members"]))
        self.assertEqual(self.store.load(parent.chat["id"])["team"]["dispatches"], team["dispatches"])
        # The member whose lane was closed can be dispatched again.
        self.send(parent, "And the docs"); self.finish(parent)
        self.assertEqual([(row["toName"], row["status"]) for row in parent.chat["team"]["dispatches"]],
                         [("Member 2", "done"), ("Member 3", "superseded"), ("Docs", "done")])

    def test_ranks_one_boss_at_most_three_captains_and_kept_when_a_client_omits_them(self):
        parent = self.service([])
        members = self.configure(parent, ("member", "captain"))
        self.assertEqual([m["rank"] for m in members], ["boss", "captain"])
        self.configure(parent, ("boss", "boss"), request="two")
        self.assertIn("exactly one Boss", self.notice("two"))
        self.configure(parent, ("boss", "captain", "captain", "captain", "captain"), request="captains")
        self.assertIn("at most 3 Captains", self.notice("captains"))
        # An older client sends no ranks or structure: both are kept.
        specs = [{"id": m["id"], "choice": m["choice"], "name": m["name"], "effort": "", "responsibility": m["responsibility"]}
                 for m in parent.chat["team"]["members"]]
        parent.handle({"command": "configure_team", "id": parent.chat["id"], "enabled": True,
                       "execution": {"mode": "task", "contextTokens": 200000, "processes": 16}, "members": specs,
                       "request": "older"})
        self.assertIsNone(self.notice("older"))
        self.assertEqual([m["rank"] for m in parent.chat["team"]["members"]], ["boss", "captain"])
        self.assertTrue(chat_team.panel(parent.chat["team"]))

    def test_switching_between_team_and_panel_waits_for_the_run_to_stop(self):
        def switch(payload, cancel, delta):
            specs = [{"id": m["id"], "choice": m["choice"], "name": m["name"], "effort": "",
                      "responsibility": m["responsibility"]} for m in parent.chat["team"]["members"]]
            parent.handle({"command": "configure_team", "id": parent.chat["id"], "enabled": True,
                           "execution": {"mode": "contribution", "structure": "team"}, "members": specs, "request": "switch"})
            return response("Kept going")
        parent = self.service([[switch], []])
        self.configure(parent, ("boss", "member"))
        self.send(parent); self.finish(parent)
        self.assertIn("Stop the Team before switching between Team and Panel", self.notice("switch"))
        self.assertTrue(chat_team.panel(parent.chat["team"]))

    def test_a_team_is_unchanged_whatever_its_ranks(self):
        parent = self.service([[response("First")], [response("Second")]])
        self.configure(parent, ("boss", "member"), structure="team")
        self.send(parent); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [1, 1])
        request = next(e for e in parent.chat["entries"] if e["kind"] == "user")
        self.assertNotIn("panelTo", request)
        tools = self.tools(self.transports[0])
        self.assertEqual(tools["team_status"], chat_team.STATUS_TOOL)
        self.assertFalse(chat_team.PANEL_TOOLS & set(tools))
        self.assertNotIn(chat_team.PANEL_GUIDANCE, self.transports[0].requests[0]["system"])
        self.assertNotIn("dispatches", chat_team.public(parent.chat["team"]))


class PanelRuleTests(unittest.TestCase):
    """Rules checked directly against saved state."""

    def chat(self):
        return {"team": {"members": [{"id": "boss", "name": "Boss"}, {"id": "cap", "name": "Cap"}, {"id": "m", "name": "M"}]},
                "entries": [], "teamTasks": []}

    def test_only_the_boss_moves_a_task_another_lead_assigned(self):
        chat, boss, cap = self.chat(), {"id": "boss", "name": "Boss"}, {"id": "cap", "name": "Cap"}
        row = chat_todos.lead_assign(chat, actor=boss, boss=True, owner="m", title="Parser", start=True)
        self.assertEqual((row["owner"], row["status"]), ("m", "in_progress"))
        with self.assertRaisesRegex(ValueError, "Only the Boss"):
            chat_todos.lead_assign(chat, actor=cap, boss=False, owner="", task_id=row["id"])
        mine = chat_todos.lead_assign(chat, actor=cap, boss=False, owner="m", title="Docs")
        self.assertEqual(mine["status"], "pending")
        moved = chat_todos.lead_assign(chat, actor=cap, boss=False, owner="", task_id=mine["id"])
        self.assertEqual((moved["owner"], moved["status"]), ("", "pending"))
        taken = chat_todos.lead_assign(chat, actor=boss, boss=True, owner="cap", task_id=row["id"])
        self.assertEqual((taken["owner"], taken["history"][-1]["owner"]), ("cap", "m"))
        with self.assertRaisesRegex(ValueError, "already exists"):
            chat_todos.lead_assign(chat, actor=boss, boss=True, owner="m", title="parser")
        self.assertTrue(all(chat_todos._valid_task(item) for item in chat["teamTasks"]))
        self.assertFalse(chat_todos._valid_task({**row, "assignedBy": {"id": "boss"}}))

    def test_a_wait_on_several_members_settles_on_all_or_on_the_first(self):
        chat = {"team": {}, "entries": [
            {"id": "old", "kind": "assistant", "memberID": "a", "text": "An earlier answer", "time": 1.0},
            {"id": "new", "kind": "assistant", "memberID": "a", "text": "A finished", "time": 10.0}]}
        peers = {"a": {"id": "a", "name": "A", "status": "done"}, "b": {"id": "b", "name": "B", "status": "working"}}
        wait = {"kind": "members", "ids": ["a", "b"], "mode": "any", "since": {"a": 5.0, "b": 5.0}}
        text = chat_team._members_result(chat, peers, wait)
        self.assertIn("A finished", text)
        self.assertNotIn("An earlier answer", text)
        self.assertIn("Member B is still working", text)
        self.assertIsNone(chat_team._members_result(chat, peers, {**wait, "mode": "all"}))
        peers["b"]["status"] = "error"
        self.assertIn("Member B finished with status error", chat_team._members_result(chat, peers, {**wait, "mode": "all"}))

    def test_waits_on_several_members_still_refuse_cycles(self):
        peers = {"lead": {"status": "working"}, "a": {"status": "waiting", "waitFor": {"kind": "member", "id": "b"}},
                 "b": {"status": "waiting", "waitFor": {"kind": "members", "ids": ["c", "lead"]}}, "c": {"status": "working"}}
        self.assertTrue(chat_team._wait_cycle(peers, "lead", ["c", "a"]))
        self.assertFalse(chat_team._wait_cycle(peers, "lead", ["c"]))
        self.assertFalse(chat_team._wait_cycle(peers, "lead", ["a"], paused={"b"}))

    def test_an_untagged_panel_message_reads_as_context_for_members(self):
        row = {"kind": "user", "text": "Plan the release", "panelTo": [{"id": "boss", "name": "Boss"}, {"id": "cap", "name": "Cap"}]}
        self.assertEqual(chat_team.addressees(row), ["boss", "cap"])
        self.assertTrue(chat_team._tagged(row, {"id": "m"})["text"].startswith("[Addressed to the Panel's leads (Boss and Cap), not you."))
        self.assertTrue(chat_team._tagged(row, {"id": "cap"})["text"].startswith("[Addressed to you and Boss.]"))


if __name__ == "__main__":
    unittest.main()
