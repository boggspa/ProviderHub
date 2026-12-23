"""Coordination tools take the shapes models really send, and a refused call is not repeated for ever.

Some routes fill every optional property of a tool's schema with an empty value.
The shapes here are generated from the schemas the host offers, so a tool or
property added later is covered too. Scheduling is real ChatService with
scripted providers, as in test_chat_team and test_chat_panel.
"""
import copy
import json
import random
import re
import tempfile
import threading
import unittest
from pathlib import Path

import chat_memory
import chat_questions
import chat_team
import chat_todos
from chat_agents import plan_delegate, validate_delegate
from chat_runtime import COORDINATION_TOOLS, STUCK_NOT_STARTED, ChatService, ChatStore, entry, retryable_request
from chat_tools import REFUSALS_BEFORE_STOP, REFUSALS_BEFORE_WARNING, TOOL_DEFINITIONS, RefusalGuard, RepeatedRefusal, given
from test_chat_agents import call
from test_chat_runtime import FakeTransport, response
import test_chat_agents as agents
import test_chat_panel as panel
import test_chat_team as fixtures

EMPTY = {"string": ["", " ", "\n\t", None], "array": [[], None], "object": [{}, None]}


def shapes(tool, base, count=6, seed=29):
    """`base` with every other optional property present but empty: "" and [] where
    the type has an empty value, null where it has none."""
    schema = tool["input_schema"]
    optional = [key for key in schema["properties"] if key not in schema.get("required", ()) and key not in base]
    rng = random.Random(f"{seed}:{tool['name']}")
    first = {key: EMPTY.get(schema["properties"][key].get("type"), [None])[0] for key in optional}
    return [{**base, **first}] + [
        {**base, **{key: rng.choice(EMPTY.get(schema["properties"][key].get("type"), [None])) for key in optional}}
        for _ in range(count)]


def refused(state="waiting"):
    """A team_status call the host always refuses: a wait on nothing."""
    return call("team_status", {"state": state, "next_step": "Wait for the build"})


class Contracts(unittest.TestCase):
    setUp = fixtures.TeamTests.setUp
    service = fixtures.TeamTests.service
    configure = fixtures.TeamTests.configure
    send = fixtures.TeamTests.send
    finish = fixtures.TeamTests.finish
    wait_for = fixtures.TeamTests.wait_for
    chips = fixtures.TeamTests.chips

    def children(self, ranks=None, count=2):
        """Working members, each prepared as the scheduler prepares it."""
        parent = self.service([[] for _ in range(len(ranks) if ranks else count)])
        members = panel.PanelTests.configure(self, parent, ranks) if ranks else self.configure(parent, count)
        parent.chat["entries"].append(entry("user", "Inspect the project", panelTo=chat_team.panel_route(parent.chat)))
        chat_team.start_run(parent, new_input=True)
        started = [chat_team.contribution(parent, member, transport)
                   for member, transport in zip(members, self.transports) if member["status"] == "queued"]
        return parent, members, started

    def results(self, transport):
        """The tool results the model read, in order."""
        history = transport.requests[-1]["messages"]
        return [block for message in history for block in message["content"] if block["type"] == "tool_result"]


class ShapeTests(Contracts):
    def test_the_host_normalises_its_own_tools_and_nothing_else(self):
        parent, members, (lead,) = self.children(("boss", "member"))
        offered = {tool["name"]: tool for tool in lead.payload(lead.choice())["tools"]}
        workspace = {tool["name"] for tool in TOOL_DEFINITIONS}
        # A tool added to a member's list later must be placed on one side.
        self.assertEqual(set(offered) - workspace, set(COORDINATION_TOOLS))
        for name, tool in COORDINATION_TOOLS.items():
            self.assertEqual(offered[name]["input_schema"]["required"] if "required" in offered[name]["input_schema"] else [],
                             list(tool["input_schema"].get("required", [])), name)

    def test_empty_optional_properties_are_the_same_as_absent_ones(self):
        for tool in [*COORDINATION_TOOLS.values(), chat_team.LEAD_STATUS_TOOL, chat_team.MEMBER_STATUS_TOOL]:
            base = {key: f"value {key}" for key in tool["input_schema"].get("required", ())}
            for args in shapes(tool, base):
                with self.subTest(tool=tool["name"], args=args):
                    before = copy.deepcopy(args)
                    self.assertEqual(given(args, tool), base)
                    self.assertEqual(args, before)

    def test_a_required_empty_value_and_a_real_one_are_kept(self):
        self.assertEqual(given({"todos": [], "list": ""}, COORDINATION_TOOLS["todo_write"]), {"todos": []})
        self.assertEqual(given({"member": "", "task_id": "t", "task": ""}, COORDINATION_TOOLS["panel_assign"]),
                         {"member": "", "task_id": "t"})
        self.assertEqual(given({"query": "x", "offset": 0, "limit": None}, COORDINATION_TOOLS["search_history"]),
                         {"query": "x", "offset": 0})
        self.assertEqual(given({"member": "a", "request": "b", "reason": "review", "wait": False}, COORDINATION_TOOLS["team_call"])["wait"], False)

    def outcome(self, name, build, filled):
        """What the model and the transcript get for one call sent through the real tool loop."""
        root = tempfile.TemporaryDirectory(); self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.store = ChatStore(self.root, lock=False)
        (self.root / "notes.md").write_text("notes")
        parent = None
        def ask(payload, cancel, delta):
            base = build(parent)
            return call(name, filled(base), "under-test")
        parent = self.service([[ask, response("Lead finished")], [response("Done")], [response("Done")]])
        parent.chat["entries"].append(entry("assistant", "An earlier reply", recorded=True))
        panel.PanelTests.configure(self, parent, ("boss", "member"))
        self.send(parent); self.finish(parent)
        row = next(item for item in parent.chat["entries"] if item.get("tool") == name)
        detail = re.sub(r"[0-9a-f]{32}", "ID", row["detail"].replace(parent.chat["workspace"], "WORKSPACE"))
        detail = re.sub(r"\d{4}-\d\d-\d\dT[^\"\s]+", "TIME", detail)
        return row["isError"], row["summary"], detail

    def test_every_coordination_tool_accepts_its_filled_shape_in_the_tool_loop(self):
        def user(parent): return next(item["id"] for item in parent.chat["entries"] if item["kind"] == "user")
        def boss(parent): return parent.chat["team"]["members"][0]
        def task(parent): return chat_todos.task_update(parent.chat, member=boss(parent), title="Parser")["id"]
        def post(parent):
            import chat_blackboard
            chat_blackboard.post(parent.chat, {"id": boss(parent)["id"], "name": "Member 1"}, {"key": "risk", "body": "Slow"}, now="t")
            return "risk"
        def note(parent):
            chat_memory.execute(parent.chat, "record_decision", {"key": "plan", "text": "Ship", "source_ids": [user(parent)]})
            return "plan"
        def question(parent):
            registry = chat_questions.registry(parent.team_children[boss(parent)["id"]])
            asked = registry.ask(parent.team_children[boss(parent)["id"]], "request_user_input_async", {"questions": [{"id": "q", "question": "Ship?"}]})
            identifier = json.loads(asked["content"][0]["text"])["request_id"]
            registry._settle(registry.requests[identifier], "answered", {"q": ["Yes"]})
            return identifier
        base = {
            "search_history": lambda p: {"query": "earlier"},
            "read_history": lambda p: {"entry_id": user(p)},
            "record_decision": lambda p: {"key": "plan", "text": "Ship", "source_ids": [user(p)]},
            "forget_decision": lambda p: {"key": note(p)},
            "todo_write": lambda p: {"todos": [{"id": "a", "content": "Read", "status": "pending"}]},
            "todo_read": lambda p: {}, "team_tasks_read": lambda p: {},
            "team_task_update": lambda p: {"task_id": task(p), "status": "in_progress"},
            "blackboard_post": lambda p: {"key": "risk", "body": "Slow"},
            "blackboard_remove": lambda p: {"key": post(p)},
            "blackboard_attach": lambda p: {"paths": ["notes.md"]},
            "blackboard_read": lambda p: {},
            "react_to_message": lambda p: {"emoji": "\U0001f44d"},
            "request_user_input": None,  # No optional property of its own, and it blocks on the user.
            "request_user_input_async": lambda p: {"questions": [{"id": "q", "question": "Ship?"}]},
            "wait_for_user_input": lambda p: {"request_id": question(p)},
            "team_status": lambda p: {"state": "done"},
            "team_call": lambda p: {"member": "Member 2", "request": "Check", "reason": "review"},
            "panel_dispatch": lambda p: {"member": "Member 2", "brief": "Write it", "task": "Parser"},
            "panel_assign": lambda p: {"member": "Member 2", "task": "Parser"},
            "panel_await": lambda p: {},
            "delegate": lambda p: {"task": "Inspect"},
            "delegate_status": lambda p: {},
        }
        self.assertEqual(set(base), set(COORDINATION_TOOLS))
        for name, build in base.items():
            if build is None: continue
            tool = chat_team.LEAD_STATUS_TOOL if name == "team_status" else COORDINATION_TOOLS[name]
            with self.subTest(tool=name):
                plain = self.outcome(name, build, lambda args: args)
                filled = self.outcome(name, build, lambda args, tool=tool: shapes(tool, args)[0])
                self.assertEqual(filled, plain)
                # A lead cannot call an idle member; every other call is one the host accepts.
                if name != "team_call": self.assertFalse(plain[0], plain)


class ValidatorTests(Contracts):
    """Each validator reads the shapes on its own, without the tool loop's pass."""

    def test_a_wait_with_one_real_dependency_and_the_other_empty(self):
        parent, (first, second), (child, _) = self.children()
        for args in shapes(chat_team.STATUS_TOOL, {"state": "waiting", "next_step": "Verify", "member_id": second["id"]}):
            with self.subTest(args=args):
                self.assertFalse(chat_team.decide(child, args)["is_error"])
                self.assertEqual(child.chat["teamDecision"]["waitFor"], {"kind": "member", "id": second["id"]})
        parent.process_registry = type("Registry", (), {"inspect": lambda self, chat, identifier: {"id": identifier}})()
        chat_team.decide(child, {"state": "waiting", "next_step": "Read it", "process_id": "p1", "member_id": "", "findings": "",
                                 "objective": "", "owned_paths": []})
        self.assertEqual(child.chat["teamDecision"]["waitFor"], {"kind": "process", "id": "p1"})
        for args in ({"process_id": "p1", "member_id": second["id"]}, {"process_id": "", "member_id": ""}):
            with self.assertRaisesRegex(ValueError, "exactly one"):
                chat_team.decide(child, {"state": "waiting", "next_step": "Verify", **args})

    def test_done_with_empty_dependencies_keeps_what_was_saved(self):
        parent, (first, second), (child, _) = self.children()
        chat_team.decide(child, {"state": "continue", "next_step": "Go on", "findings": "Race in the loader",
                                 "objective": "Fix the loader", "owned_paths": ["loader.py"]})
        for args in shapes(chat_team.STATUS_TOOL, {"state": "done"}):
            chat_team.decide(child, args)
            self.assertEqual(child.chat["teamDecision"]["state"], "done")
            self.assertEqual([first["progress"][key] for key in ("findings", "objective", "owned_paths")],
                             ["Race in the loader", "Fix the loader", ["loader.py"]])
        with self.assertRaisesRegex(ValueError, "require waiting"):
            chat_team.decide(child, {"state": "done", "member_id": second["id"]})

    def test_too_many_or_over_long_owned_paths_are_cut_and_the_outcome_is_kept(self):
        parent, (first, second), (child, _) = self.children()
        paths = [f"src/file{index}.py" for index in range(20)]
        result = chat_team.decide(child, {"state": "continue", "next_step": "Go on", "owned_paths": [*paths[:3], "x" * 301, " ", *paths[3:]]})
        self.assertFalse(result["is_error"])
        self.assertEqual(child.chat["teamDecision"]["state"], "continue")
        self.assertEqual(first["progress"]["owned_paths"], paths[:16])
        self.assertIn("Too long, so clipped: owned paths over 300 characters (left out), owned paths to the first 16. "
                      "The rest was not saved.", result["content"][0]["text"])
        # Within the limits nothing is said, and the list is saved as given.
        result = chat_team.decide(child, {"state": "done", "owned_paths": ["loader.py", "x" * 300]})
        self.assertNotIn("clipped", result["content"][0]["text"])
        self.assertEqual(first["progress"]["owned_paths"], ["loader.py", "x" * 300])
        for wrong in ("loader.py", ["loader.py", 7], {"path": "loader.py"}):
            with self.subTest(wrong=wrong), self.assertRaisesRegex(ValueError, "list of path strings"):
                chat_team.decide(child, {"state": "done", "owned_paths": wrong})

    def test_a_leads_wait_for_without_members_changes_nothing(self):
        # An enum has no empty value, so a route that fills everything always sends one.
        parent, (boss, member), (child,) = self.children(("boss", "member"))
        chat_team.decide(child, {"state": "done", "process_id": "", "member_id": "", "member_ids": [], "wait_for": "all"})
        self.assertEqual(child.chat["teamDecision"]["state"], "done")
        member["status"] = "working"
        chat_team.decide(child, {"state": "waiting", "next_step": "Read it", "member_id": member["id"], "member_ids": [], "wait_for": "any"})
        self.assertEqual(child.chat["teamDecision"]["waitFor"], {"kind": "member", "id": member["id"]})

    def test_panel_tools_take_one_task_beside_an_empty_one(self):
        parent, (boss, second, third), (child,) = self.children(("boss", "member", "member"))
        text = chat_team._assign(child, {"member": "Member 2", "task_id": "", "task": "Docs", "detail": ""})["content"][0]["text"]
        self.assertIn('"Docs" is assigned to Member 2', text)
        docs = chat_todos.tasks(parent.chat)[0]
        chat_team._assign(child, {"member": "", "task_id": docs["id"], "task": "", "detail": ""})
        self.assertEqual(chat_todos.tasks(parent.chat)[0]["owner"], "")
        chat_team._dispatch(child, {"member": "Member 2", "brief": "Write the parser", "task_id": "", "task": "Parser", "wait": None})
        chat_team._dispatch(child, {"member": "Member 3", "brief": "Write the docs", "task_id": docs["id"], "task": ""})
        self.assertEqual([(row["to"], row["taskTitle"]) for row in parent.chat["team"]["dispatches"]],
                         [(second["id"], "Parser"), (third["id"], "Docs")])
        for args in ({"task_id": "", "task": " "}, {"task_id": docs["id"], "task": "Other"}):
            with self.assertRaisesRegex(ValueError, "exactly one task"):
                chat_team._assign(child, {"member": "Member 2", **args})

    def test_an_empty_watch_list_means_the_lanes_this_lead_dispatched(self):
        parent, (boss, second, third), (child,) = self.children(("boss", "member", "member"))
        self.assertIn("nothing to watch", chat_team._await(child, {"members": [], "seconds": 1})["content"][0]["text"])
        chat_team._dispatch(child, {"member": "Member 2", "brief": "Write it", "task": "Parser"})
        text = chat_team._await(child, {"members": [], "seconds": 1})["content"][0]["text"]
        self.assertIn("Member 2", text)
        self.assertNotIn("Member 3", text)

    def test_a_task_update_may_restate_its_title(self):
        parent, (first, second), (child, _) = self.children()
        task = chat_todos.task_update(parent.chat, member=first, title="Fix the Loader")
        for title in ("", "  ", None, "Fix the Loader", " fix the loader\n"):
            with self.subTest(title=title):
                args = {"task_id": task["id"], "title": title, "status": "in_progress", "pin": {}, "unpin": ""}
                self.assertFalse(chat_todos.execute(child, "team_task_update", args)["is_error"])
                chat_todos.task_update(parent.chat, member=first, task_id=task["id"], title=title)
        self.assertEqual((task["title"], task["owner"], task["status"]), ("Fix the Loader", first["id"], "in_progress"))
        with self.assertRaisesRegex(ValueError, 'cannot be changed.*"Fix the Loader"'):
            chat_todos.execute(child, "team_task_update", {"task_id": task["id"], "title": "Rewrite the loader"})
        self.assertEqual(task["title"], "Fix the Loader")

    def test_the_mutual_wait_is_refused_before_the_first_member_saves(self):
        parent, (first, second), (one, two) = self.children()
        chat_team.decide(one, {"state": "waiting", "member_id": second["id"], "next_step": "Use its parser"})
        with self.assertRaisesRegex(ValueError, "waiting cycle"):
            chat_team.decide(two, {"state": "waiting", "member_id": first["id"], "next_step": "Use its lexer"})
        # Changing its mind frees the peer at once, too.
        chat_team.decide(one, {"state": "done"})
        chat_team.decide(two, {"state": "waiting", "member_id": first["id"], "next_step": "Use its lexer"})

    def test_a_call_that_waits_is_a_wait_for_a_reply_and_closes_no_loop(self):
        # A wait for a reply ends once its loop would close, so the called member may
        # wait for its caller: a lead answering a member's question keeps its wait.
        parent, (first, second), (one, two) = self.children()
        chat_team.call(one, {"member": second["id"], "request": "Send the parser", "reason": "handoff", "wait": True})
        self.assertEqual(first["decision"]["waitFor"]["call"], "handoff", "the wait counts before the first member saves")
        chat_team.decide(two, {"state": "waiting", "member_id": first["id"], "next_step": "Use its lexer"})
        chat_team.call(two, {"member": first["id"], "request": "Send the lexer", "reason": "handoff", "wait": True})
        self.assertEqual({key: value for key, value in second["decision"]["waitFor"].items() if key != "since"},
                         {"kind": "member", "id": first["id"], "call": "handoff"})

    def test_a_dispatch_that_waits_counts_at_once(self):
        parent, (boss, member), (lead,) = self.children(("boss", "member"))
        chat_team._dispatch(lead, {"member": member["id"], "brief": "Write it", "task": "Parser", "wait": True})
        child = chat_team.contribution(parent, member, self.transports[1])
        with self.assertRaisesRegex(ValueError, "waiting cycle"):
            chat_team.decide(child, {"state": "waiting", "member_id": boss["id"], "next_step": "Ask for the format"})


class ClipTests(Contracts):
    def test_a_long_outcome_is_recorded_and_says_what_was_clipped(self):
        parent, (first, second), (child, _) = self.children()
        result = chat_team.decide(child, {"state": "waiting", "member_id": second["id"], "next_step": "n" * 1001,
                                          "findings": "  " + "f" * 2500, "objective": "o" * 1000})
        self.assertFalse(result["is_error"])
        text = result["content"][0]["text"]
        self.assertIn("Outcome recorded for this contribution: waiting", text)
        self.assertIn("clipped: Next step or question to 1000 characters, Findings to 2000 characters. The rest was not saved.", text)
        self.assertNotIn("Objective", text)
        self.assertEqual(child.chat["teamDecision"]["waitFor"], {"kind": "member", "id": second["id"]})
        self.assertEqual((first["progress"]["findings"], first["progress"]["next_step"]), ("f" * 2000, "n" * 1000))
        self.assertNotIn("clipped", chat_team.decide(child, {"state": "done", "findings": "f" * 2000})["content"][0]["text"])
        with self.assertRaisesRegex(ValueError, "Findings"): chat_team.decide(child, {"state": "done", "findings": 7})

    def test_a_long_outcome_survives_the_contribution(self):
        parent = self.service([[call("team_status", {"state": "continue", "next_step": "Verify", "findings": "f" * 3000}),
                                response("First half"), response("Second half")]])
        member, = self.configure(parent, 1)
        self.send(parent); self.finish(parent)
        self.assertEqual((member["contributions"], member["status"]), (2, "done"))
        self.assertEqual(member["progress"]["findings"], "f" * 2000)

    def chat(self):
        source = entry("user", "x" * 9000)
        return {"id": "chat", "workspace": "/w", "entries": [source, *[entry("user", f"needle {i}") for i in range(30)]]}, source

    def read(self, chat, name, **args):
        return json.loads(chat_memory.execute(chat, name, args)["content"][0]["text"])

    def test_history_limits_clamp(self):
        chat, source = self.chat()
        self.assertEqual(len(self.read(chat, "search_history", query="needle", limit=500)["matches"]), 20)
        # 0 or less is a route filling the number in, so it gets the default page.
        self.assertEqual(len(self.read(chat, "search_history", query="needle", limit=0)["matches"]), 10)
        page = self.read(chat, "read_history", entry_id=source["id"], limit=20000)
        self.assertEqual((len(page["text"]), page["next_offset"]), (8000, 8000))
        self.assertEqual(len(self.read(chat, "read_history", entry_id=source["id"], limit=-5)["text"]), 4000)
        for bad in ({"limit": "10"}, {"limit": True}, {"offset": -1}):
            with self.assertRaisesRegex(ValueError, "Invalid history"): self.read(chat, "search_history", query="needle", **bad)

    def test_a_long_note_is_clipped_at_a_character_and_says_so(self):
        chat, source = self.chat()
        result = self.read(chat, "record_decision", key="plan", text=" " * 900 + "aé" * 500, source_ids=[source["id"]])
        saved = chat["decisions"][0]["text"]
        self.assertEqual(result["status"], "saved")
        self.assertEqual(saved, "aé" * 266 + "a")
        self.assertIn("text was 2400 UTF-8 bytes; the limit is 800, so the note was clipped to its first 799", result["clipped"])
        self.assertNotIn("clipped", self.read(chat, "record_decision", key="other", text="é" * 400, source_ids=[source["id"]]))
        self.assertEqual(len(json.loads(chat_memory.notebook(chat))), 2)  # The notebook still validates.
        with self.assertRaisesRegex(ValueError, "nonempty"):
            self.read(chat, "record_decision", key="blank", text=" " * 900, source_ids=[source["id"]])

    def test_a_full_notebook_still_refuses(self):
        chat, source = self.chat()
        with self.assertRaisesRegex(ValueError, "notebook is full"):
            for index in range(20):
                self.read(chat, "record_decision", key=f"note-{index}", text="n" * 900, source_ids=[source["id"]])


class DelegateTests(unittest.TestCase):
    setUp = agents.AgentTests.setUp
    service = agents.AgentTests.service
    send = agents.AgentTests.send
    finish = agents.AgentTests.finish

    def test_lanes_ignore_empty_serial_arguments_and_inherit_real_ones(self):
        parent = self.service([], [])
        lanes = [{"task": "One"}, {"task": "Two"}]
        plain = validate_delegate(parent, {"tasks": lanes})
        for args in shapes(COORDINATION_TOOLS["delegate"], {"tasks": lanes}):
            with self.subTest(args=args): self.assertEqual(validate_delegate(parent, args), plain)
        other = parent.models[1]["id"]
        filled = [{"task": "One", "choice": "", "role": None, "effort": ""}, {"task": "Two", "choice": parent.models[0]["id"], "effort": "high"}]
        args = {"tasks": filled, "task": "", "choice": other, "effort": "low"}
        before = copy.deepcopy(args)
        self.assertEqual([(choice["id"], effort) for choice, effort in validate_delegate(parent, args)],
                         [(other, "low"), (parent.models[0]["id"], "high")])
        self.assertEqual(args, before)

    def test_a_real_task_beside_lanes_is_refused_by_name(self):
        parent = self.service([], [])
        lanes = [{"task": "One"}, {"task": "Two"}]
        for extra, message in (({"task": "Three"}, "combined with task[.]"),
                               ({"task": "Three", "agent_id": "a", "choice": ""}, "combined with agent_id, task[.]")):
            with self.assertRaisesRegex(ValueError, message): validate_delegate(parent, {"tasks": lanes, **extra})
        with self.assertRaisesRegex(ValueError, "two or three"): validate_delegate(parent, {"tasks": lanes[:1]})

    def test_a_serial_helper_ignores_empty_lanes_and_options(self):
        parent = self.service([], [])
        self.assertEqual(plan_delegate(parent, {"task": "One", "tasks": [], "agent_id": "", "choice": "", "role": "", "effort": ""}),
                         plan_delegate(parent, {"task": "One"}))

    def test_filled_lanes_launch_in_the_tool_loop(self):
        args = {"tasks": [{"task": "One", "choice": "", "effort": ""}, {"task": "Two"}], "task": "", "choice": "", "effort": "", "agent_id": ""}
        parent = self.service([call("delegate", args), response()], [[response("first")], [response("second")]])
        self.send(parent); self.finish(parent)
        row = next(row for row in parent.chat["entries"] if row["kind"] == "tool")
        self.assertFalse(row["isError"], row["detail"])
        self.assertEqual((row["summary"], len(row["agentIDs"])), ("Delegate: 2 parallel read-only tasks", 2))


class GuardTests(Contracts):
    WARNING = "This exact call has now been refused 3 times. Do not send it again"

    def test_a_repeated_refusal_warns_then_parks_only_that_member(self):
        last = refused()
        last["content"].append({"type": "tool_use", "id": "after", "name": "team_tasks_read", "input": {}})
        release = threading.Event()
        def peer(payload, cancel, delta):
            self.assertTrue(release.wait(3))
            return response("Peer finished")
        parent = self.service([[refused() for _ in range(REFUSALS_BEFORE_STOP - 1)] + [last, response("Never asked for")], [peer]])
        stuck, other = self.configure(parent)
        try:
            self.send(parent)
            self.wait_for(lambda: stuck["status"] == "error")
            self.assertEqual(other["status"], "working")
        finally:
            release.set(); self.finish(parent)
        self.assertEqual(other["status"], "done")
        self.assertEqual(len(self.transports[0].requests), REFUSALS_BEFORE_STOP)
        self.assertTrue(stuck["failureReason"].startswith("Stopped after sending the same refused call 8 times: team_status: Waiting needs exactly one"),
                        stuck["failureReason"])
        rows = [item for item in parent.chat["entries"] if item.get("tool") == "team_status"]
        self.assertEqual(len(rows), REFUSALS_BEFORE_STOP)
        self.assertEqual([self.WARNING in row["detail"] for row in rows[:3]], [False, False, True])
        self.assertIn(self.WARNING, self.results(self.transports[0])[2]["content"][-1]["text"])
        failure = next(item for item in parent.chat["entries"] if item.get("noticeKind") == "team_failure")
        self.assertTrue(failure["text"].startswith("Team member stopped after 8 identical refused calls \u00b7 team_status: Waiting needs exactly one"),
                        failure["text"])
        self.assertEqual(failure["memberID"], stuck["id"])
        # Every call in the saved history is answered, the one after the last refusal included.
        history = [block for message in stuck["messages"] for block in message["content"]]
        uses = [block["id"] for block in history if block["type"] == "tool_use"]
        answers = [block for block in history if block["type"] == "tool_result"]
        self.assertEqual([block["tool_use_id"] for block in answers], uses)
        self.assertEqual(answers[-1]["content"][0]["text"], STUCK_NOT_STARTED)
        self.assertFalse(any(item.get("tool") == "team_tasks_read" for item in parent.chat["entries"]))
        self.assertFalse(any(item.get("detail") == "Running…" for item in parent.chat["entries"]))

    def test_a_parked_member_resumes_with_a_fresh_count(self):
        parent = self.service([[refused() for _ in range(REFUSALS_BEFORE_STOP)], [refused(), response("Recovered")]])
        member, = self.configure(parent, 1)
        self.send(parent); self.finish(parent)
        self.assertEqual(member["status"], "error")
        parent.handle({"command": "team_resume", "id": parent.chat["id"]}); self.finish(parent)
        member, = parent.chat["team"]["members"]
        self.assertEqual(member["status"], "done")
        self.assertNotIn("failureReason", {key for key, value in member.items() if value})

    def test_a_success_or_another_call_starts_the_count_again(self):
        for between in (call("team_tasks_read", {}), call("team_status", {"state": "waiting", "next_step": "Another step"})):
            with self.subTest(between=between["content"][0]):
                script = ([refused() for _ in range(2)] + [between]) * 5 + [refused(), response("Finished")]
                parent = self.service([script])
                member, = self.configure(parent, 1)
                self.send(parent); self.finish(parent)
                self.assertEqual(member["status"], "done", member.get("failureReason"))
                self.assertNotIn("has now been refused", json.dumps(parent.chat["entries"]))

    def test_calls_that_differ_only_in_empty_arguments_are_the_same_call(self):
        variants = shapes(chat_team.STATUS_TOOL, {"state": "waiting", "next_step": "Wait"}, count=REFUSALS_BEFORE_STOP - 1)
        parent = self.service([[call("team_status", args) for args in variants]])
        member, = self.configure(parent, 1)
        self.send(parent); self.finish(parent)
        self.assertEqual(member["status"], "error")

    def test_a_solo_turn_ends_with_the_same_message(self):
        transport = FakeTransport([call("read_history", {"entry_id": "gone"}) for _ in range(REFUSALS_BEFORE_STOP)])
        service = ChatService(self.store, transport, self.events.append)
        service.refresh(); service.create(service.models[0]["id"], str(self.root))
        self.send(service); self.finish(service)
        self.assertEqual(service.chat["status"], "error")
        error = service.chat["entries"][-1]
        self.assertEqual((error["kind"], error["text"]), ("error", "Stopped after sending the same refused call 8 times: read_history: "
                                                          "No visible source with that ID in this chat."))
        uses = [b["id"] for m in service.chat["messages"] for b in m["content"] if b["type"] == "tool_use"]
        answers = [b["tool_use_id"] for m in service.chat["messages"] for b in m["content"] if b["type"] == "tool_result"]
        self.assertEqual(answers, uses)
        # The next message starts a new turn with a new count.
        transport.responses = [call("read_history", {"entry_id": "gone"}), response("Moved on")]
        self.send(service, "Carry on"); self.finish(service)
        self.assertEqual(service.chat["status"], "ready")

    def test_a_helper_ends_with_the_same_message_and_its_parent_goes_on(self):
        parent = agents.AgentTests.service(self, [call("delegate", {"task": "Inspect"}), response("Carried on")],
                                           [[call("read_file", {"path": "../outside"}) for _ in range(REFUSALS_BEFORE_STOP)]])
        self.send(parent); self.finish(parent)
        helper = parent.chat["agents"][0]
        self.assertEqual(helper["status"], "error")
        self.assertIn("the same refused call 8 times: read_file", helper["entries"][-1]["text"])
        self.assertEqual(parent.chat["entries"][-1]["text"], "Carried on")

    def test_a_command_that_fails_the_same_way_is_not_a_refusal(self):
        polls = REFUSALS_BEFORE_STOP + 2
        transport = FakeTransport([*[call("run_shell", {"command": "echo not yet; exit 1"})] * polls, *[call("read_file", {"path": "missing"})] * polls,
                                   response("Gave up")])
        service = ChatService(self.store, transport, self.events.append)
        service.refresh(); service.create(service.models[0]["id"], str(self.root))
        service.chat["approvalMode"] = "yolo"
        self.send(service); service.thread.join(10)
        self.assertEqual(service.chat["status"], "ready")
        rows = [item for item in service.chat["entries"] if item["kind"] == "tool"]
        self.assertEqual((len(rows), {row["isError"] for row in rows}), (polls * 2, {True}))
        self.assertNotIn("has now been refused", json.dumps(rows))

    def test_the_guard_counts_only_identical_refusals_and_is_never_retried(self):
        self.assertLess(REFUSALS_BEFORE_WARNING, REFUSALS_BEFORE_STOP)
        guard = RefusalGuard()
        def send(text="No", **args):
            result = {"content": [{"type": "text", "text": text}], "is_error": True, "refused": True}
            return guard.check("team_status", args, result), result
        for _ in range(REFUSALS_BEFORE_STOP - 1): self.assertIsNone(send(a=1, b=2)[0])
        self.assertIsNone(send("Another reason", a=1, b=2)[0])
        for _ in range(REFUSALS_BEFORE_STOP - 1): self.assertIsNone(send(b=2, a=1)[0])
        stop, result = send(a=1, b=2)
        self.assertIsInstance(stop, RepeatedRefusal)
        self.assertEqual(result["content"][0]["text"], "No")
        self.assertFalse(retryable_request(stop))
        self.assertFalse(retryable_request(RepeatedRefusal("Stopped: http 429 timed out")))


if __name__ == "__main__":
    unittest.main()
