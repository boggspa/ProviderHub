"""Concurrent real chat loops with controlled transports and workspace tools."""
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from chat_runtime import ChatStore
from chat_sessions import MAX_ACTIVE_REQUESTS, ChatHost
from test_chat_agents import call
from test_chat_questions import ARGS
from test_chat_runtime import FakeTransport, response


class ConcurrentChatTests(unittest.TestCase):
    def test_user_task_reassignment_is_durable_and_rejects_stale_owner(self):
        identifier = self.create()
        self.host.handle({"command": "configure_team", "chat": identifier, "request": "roster", "enabled": True,
                          "members": [{"name": "A", "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""},
                                      {"name": "B", "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""}]})
        service = self.host.session(identifier)
        first, second = [member["id"] for member in service.chat["team"]["members"]]
        self.host.handle({"command": "team_task_user", "chat": identifier, "owner": first, "title": "Inspect"})
        task = service.chat["teamTasks"][0]["id"]
        self.host.handle({"command": "team_task_user", "chat": identifier, "task": task, "owner": second, "expectedOwner": first, "status": "blocked"})
        self.host.handle({"command": "team_task_user", "chat": identifier, "task": task, "owner": first, "expectedOwner": first})
        self.assertIn("changed", self.events[-1]["notice"])
        self.host.handle({"command": "team_task_user", "chat": identifier, "task": task, "owner": first, "expectedOwner": second})
        saved = self.store.load(identifier)["teamTasks"][0]
        self.assertEqual((saved["owner"], saved["status"]), (first, "blocked"))
        self.assertEqual([step["owner"] for step in saved["history"]], [first, second])
        self.assertEqual(saved["setBy"]["id"], "user")
        with patch.object(service, "save", side_effect=OSError("disk full")), self.assertRaisesRegex(OSError, "disk full"):
            self.host.handle({"command": "team_task_user", "chat": identifier, "task": task, "owner": second, "expectedOwner": first})
        self.assertEqual(service.chat["teamTasks"][0]["owner"], first)

    def test_searches_saved_and_live_transcripts_without_changing_selection(self):
        older, current = self.create("older"), self.create("current")
        service = self.send(older, [response("A unique needle in an earlier thread")])
        self.wait(lambda: not service.busy)
        self.host.prune()
        self.assertNotIn(older, self.host.sessions)
        service = self.send(current, [response("A second needle in the current thread")])
        self.wait(lambda: not service.busy)
        self.events.clear()
        self.host.handle({"command": "search_transcripts", "query": "NEEDLE", "request": "search-1"})
        self.wait(lambda: any(e.get("event") == "transcript_search" for e in self.events))
        result = next(e for e in self.events if e.get("event") == "transcript_search")
        self.assertEqual(result["request"], "search-1")
        self.assertEqual({row["chat"] for row in result["results"]}, {older, current})
        self.assertTrue(all(row["entry"] and "needle" in row["excerpt"] for row in result["results"]))
        self.assertEqual(self.host.view_id, current)

    def test_clearing_search_cancels_an_older_scan(self):
        older, current = self.create("older"), self.create("current")
        self.host.prune()
        self.assertNotIn(older, self.host.sessions)
        entered, release = threading.Event(), threading.Event()
        load = self.store.load
        def slow(identifier):
            if identifier == older:
                entered.set()
                release.wait(2)
            return load(identifier)
        with patch.object(self.store, "load", side_effect=slow):
            self.events.clear()
            self.host.handle({"command": "search_transcripts", "query": "needle", "request": "old"})
            self.assertTrue(entered.wait(2))
            worker = next(thread for thread in threading.enumerate() if thread.name == "transcript-search")
            self.host.handle({"command": "search_transcripts", "query": "", "request": "cancel"})
            release.set()
            worker.join(2)
            self.assertFalse(worker.is_alive())
        self.assertFalse(any(event.get("event") == "transcript_search" and event.get("request") == "old" for event in self.events))
        self.assertEqual(self.host.view_id, current)

    def test_search_limit_includes_title_matches(self):
        older, current = self.create("older"), self.create("current")
        old_service = self.host.session(older)
        with old_service._mutex:
            old_service.chat["title"] = "Needle archive"
            old_service.chat["entries"].append({"id": "old", "text": "needle in old entry"})
            old_service.save()
        current_service = self.host.session(current)
        with current_service._mutex:
            current_service.chat["entries"].extend({"id": f"entry-{i}", "text": "needle"} for i in range(199))
            current_service.save()
        self.events.clear()
        self.host.handle({"command": "search_transcripts", "query": "needle", "request": "limit"})
        self.wait(lambda: any(event.get("event") == "transcript_search" for event in self.events))
        result = next(event for event in self.events if event.get("event") == "transcript_search")
        self.assertEqual(len(result["results"]), 200)
        self.assertTrue(result["limited"])

    def test_browser_approval_revocation_and_native_roundtrip(self):
        from test_chat_agents import call
        identifier = self.create()
        self.host.handle({"command": "browser_enable", "enabled": True})
        service = self.send(identifier, [call("browser_open", {"url": "https://example.com/page"}), response("Finished")])
        self.wait(lambda: service.approval is not None)
        self.assertIn("https://example.com/page", service.approval["detail"])
        self.assertIn("browser_open", [tool["name"] for tool in service.transport.client.requests[0]["tools"]])
        self.host.handle({"command": "browser_enable", "enabled": False})
        self.host.handle({"command": "approve", "chat": identifier, "id": service.approval["id"], "allow": True})
        self.wait(lambda: not service.busy)
        self.assertFalse(any(e.get("event") == "native_action" for e in self.events))
        self.assertTrue([e for e in service.chat["entries"] if e["kind"] == "tool"][-1]["isError"])

        self.host.handle({"command": "browser_enable", "enabled": True})
        self.host.handle({"command": "configure", "chat": identifier, "approvalMode": "yolo"})
        service = self.send(identifier, [call("browser_open", {"url": "http://localhost:3000"}), response("Loaded")])
        self.wait(lambda: any(e.get("event") == "native_action" for e in self.events))
        action = next(e for e in self.events if e.get("event") == "native_action")
        self.assertEqual(action["arguments"], {"url": "http://localhost:3000"})
        result = {"content": [{"type": "text", "text": "Page loaded."}], "is_error": False,
                  "summary": "Open browser", "changed_files": []}
        self.host.handle({"command": "native_result", "id": action["id"], "chat": identifier, "result": result})
        self.wait(lambda: not service.busy)
        tool = [e for e in service.chat["entries"] if e["kind"] == "tool"][-1]
        self.assertFalse(tool["isError"])
        self.assertEqual(tool["detail"], "Page loaded.")

    def test_multiple_subscriptions_keep_streams_independent_of_selection(self):
        first, second = self.create("one"), self.create("two")
        self.host.handle({"command": "subscribe", "client": "desktop", "chats": [first, second]})
        self.assertEqual(self.host.view_id, second)
        self.assertTrue(any(e.get("event") == "snapshot" and e.get("chat") == first for e in self.events))
        self.events.clear()
        service = self.send(first, [response("Visible in another pane")])
        self.wait(lambda: not service.busy)
        self.assertEqual(self.host.view_id, second)
        self.assertTrue(any(e.get("event") == "entry" and e.get("chat") == first
                            and e.get("entry", {}).get("kind") == "assistant" for e in self.events))
        self.host.prune()
        self.assertIn(first, self.host.sessions)
        self.host.handle({"command": "subscribe", "client": "desktop", "chats": [second]})
        self.host.prune()
        self.assertNotIn(first, self.host.sessions)
        with self.assertRaises(ValueError):
            self.host.handle({"command": "subscribe", "client": "desktop", "chats": ["missing-chat"]})
        self.assertEqual(self.host.subscriptions["desktop"], {second})

    def test_startup_and_subscriptions_send_each_transcript_once(self):
        # A long transcript is one wire line that the window decodes in full,
        # so connecting and subscribing must not repeat it.
        older, team = self.create("older"), self.create("team")
        self.host.handle({"command": "configure_team", "chat": team, "request": "roster", "enabled": True,
                          "members": [{"name": "Member", "choice": self.host.models[0]["id"], "effort": "", "responsibility": "Inspect"}]})
        def transcripts(events):
            return sorted((event["event"], event["chat"]) for event in events if "entries" in event)
        # A restart releases process-owned resources, including the mailbox
        # broker's lifetime lock, before the replacement Host opens them.
        self.host.shutdown()
        events, client = [], FakeTransport([])
        client.root = self.root
        restarted = ChatHost(self.store, client, events.append, child_factory=lambda: client)
        restarted.initialize(); self.addCleanup(restarted.shutdown)
        ready = [event["event"] for event in events].index("ready")
        self.assertEqual(transcripts(events[:ready]), [("selected", team)])
        self.assertIn("team", [event["event"] for event in events[:ready]])
        events.clear()
        restarted.handle({"command": "subscribe", "client": "desktop", "chats": [older, team]})
        self.assertEqual(transcripts(events), sorted([("snapshot", older), ("snapshot", team)]))
        self.assertTrue(any(event["event"] == "team" and event["chat"] == team for event in events))

    def test_attached_folder_real_session_tools_and_detach(self):
        from test_chat_agents import call
        identifier = self.create()
        secondary = self.root / "secondary"; secondary.mkdir()
        file = secondary / "note.txt"; file.write_text("secondary content")
        self.host.handle({"command": "attach_workspace", "chat": identifier, "folder": str(secondary)})
        self.host.handle({"command": "select", "id": identifier})
        service = self.send(identifier, [call("read_file", {"path": str(file)}), response("Read")])
        self.wait(lambda: not service.busy)
        self.assertIn(str(secondary), service.transport.client.requests[0]["system"])
        tools = [item for item in service.chat["entries"] if item["kind"] == "tool"]
        self.assertFalse(tools[-1]["isError"])
        runner = service.runner_type(service.chat["workspace"], cancel_event=service.cancel,
                                     roots=[str(secondary)])
        patch_text = "*** Begin Patch\n*** Update File: " + str(file) + "\n@@\n-secondary content\n+edited\n*** End Patch"
        self.assertFalse(runner.execute("apply_patch", {"patch": patch_text})["is_error"])
        self.assertEqual(file.read_text(), "edited")
        self.host.handle({"command": "detach_workspace", "chat": identifier, "folder": str(secondary)})
        self.assertTrue(runner.execute("read_file", {"path": str(file)})["is_error"])
        self.assertTrue(runner.execute("apply_patch", {"patch": patch_text})["is_error"])

        self.host.handle({"command": "attach_workspace", "chat": identifier, "folder": str(secondary)})
        patch_text = patch_text.replace("-secondary content", "-edited").replace("+edited", "+approved")
        service = self.send(identifier, [response("", patch_text), response("Finished")])
        self.wait(lambda: service.approval is not None)
        self.assertEqual(file.read_text(), "edited")
        self.host.handle({"command": "detach_workspace", "chat": identifier, "folder": str(secondary)})
        self.host.handle({"command": "approve", "chat": identifier, "id": service.approval["id"], "allow": True})
        self.wait(lambda: not service.busy)
        self.assertEqual(file.read_text(), "edited")
        tools = [item for item in service.chat["entries"] if item["kind"] == "tool"]
        self.assertTrue(tools[-1]["isError"])

        self.host.handle({"command": "attach_workspace", "chat": identifier, "folder": str(secondary)})
        service = self.send(identifier, [response("", patch_text), response("Edited")])
        self.wait(lambda: service.approval is not None)
        self.host.handle({"command": "approve", "chat": identifier, "id": service.approval["id"], "allow": True})
        self.wait(lambda: not service.busy)
        self.assertEqual(file.read_text(), "approved")

    def test_side_and_helper_runners_share_live_attached_roots(self):
        from chat_agents import make_child
        identifier = self.create()
        parent = self.host.session(identifier)
        secondary = self.root / "secondary"; secondary.mkdir()
        file = secondary / "note.txt"; file.write_text("shared")
        self.host.workspaces.attach(parent.chat["workspace"], str(secondary))
        self.host.handle({"command": "open_side", "chat": identifier, "request": "side", "choice": self.host.models[0]["id"]})
        children = [self.host.sides[identifier], make_child(parent, self.host.models[0], "", "delegate", self.events.append)]
        runners = [child.runner_type(child.chat["workspace"], cancel_event=child.cancel, roots=[str(secondary)]) for child in children]
        for runner in runners: self.assertFalse(runner.execute("read_file", {"path": str(file)})["is_error"])
        self.host.workspaces.detach(parent.chat["workspace"], str(secondary))
        for runner in runners: self.assertTrue(runner.execute("read_file", {"path": str(file)})["is_error"])

    def test_secondary_checkout_blocks_branch_and_serializes_writers(self):
        first_id = self.create("primary")
        second_id = self.create("secondary")
        first = self.host.session(first_id); second = self.host.session(second_id)
        self.host.workspaces.attach(first.chat["workspace"], second.chat["workspace"])
        first._working = True
        self.assertTrue(self.host.workspace_busy(second.chat["workspace"], excluding=second_id))
        first._working = False
        first._branch_working = True
        self.assertTrue(self.host.workspace_busy(second.chat["workspace"], branch_only=True))
        first._branch_working = False
        a = self.host.runner(first.chat["workspace"], cancel_event=threading.Event())
        b = self.host.runner(second.chat["workspace"], cancel_event=threading.Event())
        entered, release, other = threading.Event(), threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def hold(*args):
            entered.set(); release.wait(3)
            return {"is_error": False}
        with patch.object(a.runner, "execute", side_effect=hold), patch.object(b.runner, "execute", side_effect=lambda *args: other.set()):
            t1 = threading.Thread(target=a.execute, args=("run_shell", {})); t1.start()
            self.assertTrue(entered.wait(2))
            t2 = threading.Thread(target=b.execute, args=("apply_patch", {})); t2.start()
            self.assertFalse(other.wait(.05))
            self.host.workspaces.detach(first.chat["workspace"], second.chat["workspace"])
            self.assertTrue(self.host.workspace_busy(second.chat["workspace"], excluding=second_id))
            release.set(); t1.join(2); t2.join(2)
            self.assertTrue(other.is_set())

    def test_nested_attached_roots_share_checkout_gates_without_git(self):
        primary_id = self.create("primary")
        nested_id = self.create("secondary/nested")
        primary = self.host.session(primary_id)
        self.host.workspaces.attach(primary.chat["workspace"], str(self.root / "secondary"))
        keys = self.host.workspace_keys(primary.chat["workspace"])
        self.assertTrue(keys & self.host.workspace_keys(str(self.root / "secondary/nested")))

    def test_project_catalogue_refresh_and_commands_without_selected_chat(self):
        primary = self.root / "primary"; primary.mkdir()
        secondary = self.root / "secondary"; secondary.mkdir()
        self.host.workspaces.remember(str(primary))
        self.host.handle({"command": "attach_workspace", "workspace": str(primary), "folder": str(secondary)})
        self.assertEqual(self.events[-1]["projects"][str(primary)], [str(secondary)])
        self.host.handle({"command": "refresh"})
        catalogues = [event for event in self.events if event["event"] == "catalogue"]
        self.assertEqual(catalogues[-1]["projects"][str(primary)], [str(secondary)])
        self.host.handle({"command": "detach_workspace", "workspace": str(primary), "folder": str(secondary)})
        self.assertEqual(self.events[-1]["projects"], {})


    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.store = ChatStore(self.root, lock=False)
        self.events, self.clients, self.pending_children = [], [], []

        def client():
            transport = FakeTransport(self.pending_children.pop(0) if self.pending_children else [])
            transport.root = self.root
            self.clients.append(transport)
            return transport
        self.host = ChatHost(self.store, FakeTransport([]), self.events.append, child_factory=client)
        self.host.models = FakeTransport([]).catalogue()
        self.addCleanup(self.host.shutdown)

    def create(self, folder="project", choice=0):
        workspace = self.root / folder
        workspace.mkdir(parents=True, exist_ok=True)
        self.host.handle({"command": "create", "choice": self.host.models[choice]["id"], "workspace": str(workspace)})
        return self.host.view_id

    def send(self, identifier, replies, text="Work"):
        service = self.host.session(identifier)
        service.transport.client.responses = list(replies)
        self.host.handle({"command": "send", "chat": identifier, "id": identifier, "request": "request-" + identifier, "text": text})
        return service

    def wait(self, predicate):
        deadline = time.monotonic() + 4
        while not predicate() and time.monotonic() < deadline: time.sleep(.005)
        self.assertTrue(predicate())

    def blocked(self, text="Partial"):
        started, release = threading.Event(), threading.Event()
        def run(payload, cancel, delta):
            delta(text)
            started.set()
            deadline = time.monotonic() + 5
            while not release.wait(.005):
                if cancel.is_set(): raise InterruptedError("Stopped")
                if time.monotonic() > deadline: raise RuntimeError("fixture timed out")
            if cancel.is_set(): raise InterruptedError("Stopped")
            return response(text)
        return run, started, release

    def test_models_projects_stream_and_stop_independently(self):
        a, b = self.create("a"), self.create("b", choice=1)
        run_a, started_a, release_a = self.blocked("A 🧑‍💻")
        run_b, started_b, release_b = self.blocked("B")
        first = self.send(a, [run_a]); second = self.send(b, [run_b])
        self.assertTrue(started_a.wait(2) and started_b.wait(2))
        self.assertIsNot(first.transport.client, second.transport.client)
        self.assertEqual(self.host.view_id, b)
        self.assertFalse(any(e.get("event") == "delta" and e.get("chat") == a for e in self.events))
        self.host.handle({"command": "select", "id": a})
        snapshot = [e for e in self.events if e["event"] == "selected"][-1]
        self.assertTrue(snapshot["busy"])
        self.assertEqual(snapshot["entries"][-1]["text"], "A 🧑‍💻")
        self.assertIs(self.host.sessions[a], first)
        self.host.handle({"command": "stop", "chat": a})
        self.wait(lambda: not first.busy)
        self.assertFalse(second.cancel.is_set()); self.assertTrue(second.busy)
        release_b.set(); self.wait(lambda: not second.busy)
        self.assertEqual(self.store.load(a)["status"], "stopped")
        self.assertEqual(self.store.load(b)["status"], "ready")
        self.assertEqual(second.transport.client.requests[0]["model"], "ollama/other")
        self.assertEqual(self.host.view_id, a)
        scoped = {"state", "approval", "entry", "delta", "notice", "error"}
        self.assertTrue(all(e.get("chat") for e in self.events if e["event"] in scoped))

    def test_navigation_creation_and_background_completion_do_not_steal_focus(self):
        a = self.create("a")
        run, started, release = self.blocked()
        service = self.send(a, [run]); self.assertTrue(started.wait(2))
        b = self.create("b")
        self.assertTrue(service.busy); self.assertEqual(self.host.view_id, b)
        release.set(); self.wait(lambda: not service.busy)
        self.assertEqual(self.host.view_id, b)
        self.assertEqual([e for e in self.events if e["event"] == "selected"][-1]["id"], b)
        self.host.handle({"command": "select", "id": a})
        snapshot = [e for e in self.events if e["event"] == "selected"][-1]
        self.assertFalse(snapshot["busy"]); self.assertIsNone(snapshot["approval"])
        self.assertEqual(snapshot["entries"][-1]["text"], "Partial")

    def test_a_question_reaches_the_user_from_a_chat_nobody_has_open(self):
        asking, front = self.create("asking"), self.create("front")
        self.events.clear()
        service = self.send(asking, [call("request_user_input", ARGS), response("Blue it is")])
        self.assertEqual(self.host.view_id, front)

        def rows():
            return [e["entry"] for e in self.events if e["event"] == "entry" and e["chat"] == asking]

        def listed(chat):
            return next(row for e in reversed(self.events) if e["event"] == "chats" for row in e["chats"] if row["id"] == chat)

        self.wait(lambda: listed(asking)["pendingQuestions"])
        question = rows()[-1]["question"]["id"]
        self.assertEqual((listed(asking)["pendingQuestions"], listed(front)["pendingQuestions"]), ([question], []))
        self.assertEqual([(row["kind"], row.get("question", {}).get("status")) for row in rows()], [("user", None), ("question", "pending")])
        # A window that attaches later learns of it too.
        self.events.clear(); self.host.welcome()
        self.assertEqual(listed(asking)["pendingQuestions"], [question])
        self.host.handle({"command": "answer_question", "chat": asking, "question_id": question, "answers": {"colour": ["Blue"]}})
        self.wait(lambda: not service.busy)
        self.assertEqual(listed(asking)["pendingQuestions"], [])
        self.assertEqual([row["question"]["status"] for row in rows() if row["kind"] == "question"], ["answered"])
        self.assertEqual({row["kind"] for row in rows()}, {"question"}, "its other rows stay unsent")

    def test_background_helper_keeps_idle_session_and_workspace_owned(self):
        identifier = self.create("helper-workspace")
        service = self.host.session(identifier)
        from chat_agents import background_registry
        helpers = background_registry(service)
        helpers["helper"] = {"status": "working"}
        self.create("other-workspace")
        self.host.prune()
        self.assertIn(identifier, self.host.sessions)
        self.assertTrue(self.host.workspace_busy(service.chat["workspace"]))
        helpers["helper"]["status"] = "ready"
        self.host.prune()
        self.assertNotIn(identifier, self.host.sessions)

    def test_approvals_are_owned_by_chat_and_waiting_does_not_lock_workspace(self):
        a, b = self.create("a"), self.create("b")
        patch_text = "*** Begin Patch\n*** Add File: result.txt\n+written\n*** End Patch"
        first = self.send(a, [response("", patch_text), response("A done")])
        second = self.send(b, [response("", patch_text), response("B denied")])
        self.wait(lambda: first.approval and second.approval)
        wrong = {"command": "approve", "chat": b, "id": first.approval["id"], "allow": True}
        with self.assertRaisesRegex(ValueError, "no longer pending"): self.host.handle(wrong)
        self.assertIsNotNone(first.approval); self.assertIsNotNone(second.approval)
        self.host.handle({"command": "approve", "chat": a, "id": first.approval["id"], "allow": True})
        self.wait(lambda: not first.busy)
        self.assertTrue(second.busy)
        self.assertEqual((self.root / "a/result.txt").read_text(), "written\n")
        self.host.handle({"command": "approve", "chat": b, "id": second.approval["id"], "allow": False})
        self.wait(lambda: not second.busy)
        self.assertFalse((self.root / "b/result.txt").exists())

    def test_configured_chat_limit_and_duplicate_send_are_rejected_before_recording(self):
        self.host.max_active = 4
        running = []
        for index in range(4):
            identifier = self.create(str(index))
            run, started, release = self.blocked()
            service = self.send(identifier, [run])
            self.assertTrue(started.wait(2)); running.append(service)
        fifth = self.create("fifth")
        command = {"command": "send", "chat": fifth, "text": "Keep in draft"}
        with self.assertRaisesRegex(ValueError, "4 chats") as rejected: self.host.handle(command)
        self.host.reject(command, rejected.exception)
        self.assertEqual(self.events[-1]["event"], "rejected")
        self.assertEqual(self.events[-1]["chat"], fifth)
        self.assertEqual(self.store.load(fifth)["entries"], [])
        count = len(running[0].chat["entries"])
        with self.assertRaisesRegex(ValueError, "already running"):
            self.host.handle({"command": "send", "chat": running[0].chat["id"], "text": "Second input"})
        self.assertEqual(len(running[0].chat["entries"]), count)

    def test_sixteen_active_chats_and_seventeenth_waits_for_capacity(self):
        release = threading.Event()
        entered, services = [], []
        def held(signal):
            def request(payload, cancel, delta):
                signal.set()
                while not release.wait(.01):
                    if cancel.is_set(): raise InterruptedError("Stopped")
                return response()
            return request
        try:
            for index in range(16):
                signal = threading.Event()
                identifier = self.create(f"parallel-{index}")
                services.append(self.send(identifier, [held(signal)]))
                entered.append(signal)
            self.assertTrue(all(signal.wait(3) for signal in entered))
            self.assertEqual(sum(service.busy for service in self.host.sessions.values()), 16)
            queued = self.create("seventeenth")
            with self.assertRaisesRegex(ValueError, "16 chats"):
                self.send(queued, [response()], text="Keep this draft")
            self.assertEqual(self.store.load(queued)["entries"], [])
            self.host.handle({"command": "stop", "chat": services[0].chat["id"]})
            self.wait(lambda: not services[0].busy)
            extra = self.send(queued, [response()], text="Now there is capacity")
            self.wait(lambda: not extra.busy)
            self.assertEqual([row["text"] for row in extra.chat["entries"] if row["kind"] == "user"], ["Now there is capacity"])
        finally:
            release.set()
            self.host.stop_all()
            for service in services:
                service.thread.join(3)
                self.assertFalse(service.thread.is_alive())

    def test_submission_identity_survives_reload_and_never_enters_provider_context(self):
        identifier = self.create()
        service = self.send(identifier, [response()], text="Continue")
        self.wait(lambda: not service.busy)
        saved = self.store.load(identifier)
        self.assertEqual(saved["entries"][0]["clientRequest"], "request-" + identifier)
        self.assertNotIn("clientRequest", json.dumps(service.transport.client.requests))
        self.host.handle({"command": "select", "id": identifier})
        self.assertEqual([e for e in self.events if e["event"] == "selected"][-1]["entries"][0]["clientRequest"], "request-" + identifier)

    def test_rename_delete_and_rekey_use_the_live_owner(self):
        a = self.create("a")
        self.host.handle({"command": "rename", "chat": a, "title": "Saved title"})
        original = self.host.sessions[a]
        original.save(); self.assertEqual(self.store.load(a)["title"], "Saved title")
        b = self.create("b")
        self.host.handle({"command": "configure", "chat": a, "choice": self.host.models[1]["id"]})
        changed = self.store.load(a)
        self.assertEqual(changed["route"], self.host.models[1]["route"])
        self.assertEqual(changed["title"], "Saved title")
        self.assertEqual(changed["entries"], [])
        self.assertEqual(self.host.view_id, b)
        service = self.send(a, [response("Done")])
        self.wait(lambda: not service.busy)
        other = self.root / "other"
        other.mkdir()
        self.host.handle({"command": "configure", "chat": a, "workspace": str(other)})
        replacement = next(row["id"] for row in self.host.session_store.headers() if row["workspace"] == str(other))
        self.assertNotEqual(replacement, a)
        self.assertNotIn(a, self.host.sessions)
        self.assertTrue(self.store.load(a)["entries"])
        self.assertEqual(self.host.view_id, b)
        run, started, release = self.blocked()
        service = self.send(replacement, [run]); self.assertTrue(started.wait(2))
        for action in ("delete", "rename", "configure"):
            with self.assertRaisesRegex(ValueError, "Stop this chat"):
                self.host.handle({"command": action, "chat": replacement, "title": "No"})
        self.host.handle({"command": "delete", "chat": b})
        self.assertTrue(service.busy); self.assertFalse(self.store.path(b).exists())

    def test_captured_approval_cannot_follow_a_workspace_change(self):
        identifier = self.create("a")
        with self.assertRaisesRegex(ValueError, "workspace changed"):
            self.host.handle({"command": "configure", "chat": identifier, "approvalMode": "yolo", "expectedWorkspace": str(self.root / "b")})
        self.assertEqual(self.store.load(identifier)["approvalMode"], "manual")

    def test_header_cache_and_idle_eviction_do_not_read_all_transcripts(self):
        a, b = self.create("a"), self.create("b")
        self.assertNotIn(a, self.host.sessions)
        with patch.object(self.store, "headers", side_effect=AssertionError("Repeated disk header scan")):
            self.host.publish_summaries()
            self.host.handle({"command": "select", "id": a})
        self.assertNotIn(b, self.host.sessions)
        self.assertEqual(self.host.sessions[a].chat["id"], a)

    def test_concurrent_summaries_share_catalogue_and_workspace_lookups_per_refresh(self):
        class Catalogue(list):
            scans = 0

            def __iter__(self):
                self.scans += 1
                return super().__iter__()

        chats = [self.create() for _ in range(4)]
        first = self.host.models[0]
        self.host.models = Catalogue([{**first, "account": "other", "label": "Wrong account"},
                                      {**first, "label": "First", "presentation": {"displayProvider": "Test", "accent": "gold"}},
                                      {**first, "label": "Duplicate"}])
        self.events.clear()
        with patch.object(self.host.workspaces, "display_path", wraps=self.host.workspaces.display_path) as display:
            self.host.publish_summaries()
            self.assertEqual(display.call_count, 1)
        self.assertEqual(self.host.models.scans, 1)
        rows = self.events[-1]["chats"]
        self.assertEqual({row["id"] for row in rows}, set(chats))
        self.assertEqual({(row["modelLabel"], row["providerLabel"], row["accent"]) for row in rows},
                         {("First", "Test", "gold")})
        self.host.publish_summaries()
        self.assertEqual(len(self.events), 1)
        self.host.models = []
        self.host.publish_summaries()
        self.assertTrue(all("modelLabel" not in row for row in self.events[-1]["chats"]))
        self.assertEqual(rows[0]["modelLabel"], "First")

    def test_read_only_turn_does_not_spawn_git_for_concurrency_bookkeeping(self):
        identifier = self.create()
        with patch("chat_sessions.subprocess.run", side_effect=AssertionError("Unexpected Git lookup")):
            service = self.send(identifier, [response("Read-only reply")])
            self.wait(lambda: not service.busy)
        self.assertEqual(service.chat["status"], "ready")

    def test_stop_wakes_checkout_waiter_without_executing_its_tool(self):
        workspace = self.root / "repo"; workspace.mkdir()
        entered, release, stopped = threading.Event(), threading.Event(), threading.Event()
        called = []
        self.addCleanup(release.set)
        class Runner:
            def __init__(self, workspace, cancel_event): pass
            def execute(self, name, args):
                called.append(args["id"])
                entered.set(); release.wait(3)
                return {"is_error": False}
        self.host.runner_type = Runner
        first = self.host.runner(str(workspace), cancel_event=threading.Event())
        cancel = threading.Event()
        second = self.host.runner(str(workspace), cancel_event=cancel)
        holder = threading.Thread(target=first.execute, args=("run_shell", {"id": "first"}))
        holder.start(); self.assertTrue(entered.wait(2))
        def wait_for_workspace():
            try: second.execute("apply_patch", {"id": "second"})
            except InterruptedError: stopped.set()
        waiting = threading.Thread(target=wait_for_workspace)
        waiting.start(); self.assertFalse(stopped.wait(.05))
        cancel.set(); self.host.wake_waiters()
        self.assertTrue(stopped.wait(2)); waiting.join(2)
        self.assertEqual(called, ["first"])
        release.set(); holder.join(2)

    def test_workspace_writers_serialize_checkout_aliases_but_other_projects_progress(self):
        repository = self.root / "repo"
        repository.mkdir(); (repository / "nested").mkdir()
        subprocess.run(["git", "init", "-q", str(repository)], check=True)
        other = self.root / "other"; other.mkdir()
        entered = [threading.Event() for _ in range(3)]
        release = threading.Event()
        self.addCleanup(release.set)
        class Runner:
            def __init__(self, workspace, cancel_event): self.workspace = Path(workspace)
            def execute(self, name, args):
                entered[args["index"]].set()
                if args["index"] == 0: release.wait(3)
                return {"is_error": False}
        self.host.runner_type = Runner
        runners = [self.host.runner(str(path), cancel_event=threading.Event()) for path in (repository, repository / "nested", other)]
        threads = [threading.Thread(target=runner.execute, args=("run_shell", {"index": index})) for index, runner in enumerate(runners)]
        threads[0].start(); self.assertTrue(entered[0].wait(2))
        threads[1].start(); threads[2].start()
        self.assertTrue(entered[2].wait(2)); self.assertFalse(entered[1].wait(.05))
        release.set()
        for thread in threads: thread.join(2); self.assertFalse(thread.is_alive())
        self.assertTrue(entered[1].is_set())

    def test_branch_guard_sees_active_peer_in_same_checkout(self):
        repository = self.root / "repo"
        repository.mkdir(); (repository / "nested").mkdir()
        subprocess.run(["git", "init", "-q", str(repository)], check=True)
        a, b = self.create("repo"), self.create("repo/nested")
        run, started, release = self.blocked()
        service = self.send(b, [run]); self.assertTrue(started.wait(2))
        with patch("chat_inspector.switch_branch") as switch:
            self.host.handle({"command": "branch_action", "chat": a, "request": "branch", "action": "switch", "branch": "next"})
            switch.assert_not_called()
        notice = next(e for e in reversed(self.events) if e["event"] == "branch_state")
        self.assertFalse(notice["busy"]); self.assertIn("other chats", notice["notice"])
        self.assertTrue(service.busy)
        self.host.session(a)._branch_working = True
        idle = self.create("repo/idle")
        with self.assertRaisesRegex(ValueError, "branch operation"):
            self.host.handle({"command": "send", "chat": idle, "text": "Wait"})
        self.host.session(a)._branch_working = False
        self.assertEqual(self.store.load(idle)["entries"], [])

    def test_team_and_solo_chat_progress_on_separate_transports(self):
        a, b = self.create("team"), self.create("solo", choice=1)
        self.host.handle({"command": "configure_team", "chat": a, "request": "roster", "enabled": True,
                          "members": [{"name": "Member", "choice": self.host.models[0]["id"], "effort": "", "responsibility": "Inspect"}]})
        team_run, team_started, team_release = self.blocked("Team result")
        solo_run, solo_started, solo_release = self.blocked("Solo result")
        self.pending_children.append([team_run])
        team = self.send(a, [])
        solo = self.send(b, [solo_run])
        self.assertTrue(team_started.wait(2) and solo_started.wait(2))
        self.assertTrue(team.busy and solo.busy)
        self.assertEqual(self.host.view_id, b)
        team_release.set(); self.wait(lambda: not team.busy)
        self.assertTrue(solo.busy)
        solo_release.set(); self.wait(lambda: not solo.busy)
        self.assertTrue(any(item.get("memberID") for item in self.store.load(a)["entries"]))
        self.assertEqual(self.store.load(b)["entries"][-1]["text"], "Solo result")

    def test_side_chat_cap_is_shared_across_all_parents(self):
        for index in range(9):
            identifier = self.create(str(index))
            self.host.handle({"command": "open_side", "chat": identifier, "request": str(index), "choice": self.host.models[0]["id"]})
        self.assertEqual(len(self.host.sides), 8)
        self.assertIn("Eight temporary", self.events[-1]["notice"])

    def configure_parallel_team(self, identifier):
        self.host.handle({"command": "configure_team", "chat": identifier, "request": "team-" + identifier,
                          "enabled": True, "members": [
                              {"name": "Member " + str(index), "choice": self.host.models[0]["id"],
                               "effort": "", "responsibility": "Inspect"} for index in (1, 2)]})
        return self.host.session(identifier)

    def test_parallel_teams_and_solo_chat_keep_updates_and_stop_scoped(self):
        from test_chat_agents import call
        a, b, solo_id = self.create("team-a"), self.create("team-b"), self.create("solo")
        together = threading.Barrier(5)
        release_a = threading.Event()
        self.addCleanup(release_a.set)
        def active_a(payload, cancel, delta):
            delta("A partial")
            together.wait(3); self.assertTrue(release_a.wait(3))
            self.assertFalse(cancel.is_set())
            return call("read_file", {"path": "missing"})
        def updated_a(payload, cancel, delta):
            self.assertEqual(json.dumps(payload).count("Update only Team A"), 1)
            return response("A updated")
        def active_b(payload, cancel, delta):
            delta("B partial")
            together.wait(3)
            self.assertTrue(cancel.wait(3))
            raise InterruptedError("Stopped")
        first = self.configure_parallel_team(a)
        self.pending_children.extend([[active_a, updated_a], [active_a, updated_a]])
        self.send(a, [])
        self.wait(lambda: len(first.team_children) == 2)
        second = self.configure_parallel_team(b)
        self.pending_children.extend([[active_b], [active_b]])
        self.send(b, [])
        self.wait(lambda: len(second.team_children) == 2)
        solo_run, solo_started, solo_release = self.blocked("Independent solo result")
        self.addCleanup(solo_release.set)
        solo = self.send(solo_id, [solo_run])
        try:
            together.wait(3); self.assertTrue(solo_started.wait(2))
            self.assertEqual(self.host._requests.active, 5)
            self.assertEqual(len(first.chat["team"]["activeMemberIDs"]), 2)
            self.assertEqual(len(second.chat["team"]["activeMemberIDs"]), 2)
            self.host.handle({"command": "steer", "chat": a, "text": "Update only Team A"})
            self.host.handle({"command": "stop", "chat": b})
            self.wait(lambda: not second.busy)
            self.assertTrue(first.busy and solo.busy)
            self.assertFalse(first.cancel.is_set() or solo.cancel.is_set())
            release_a.set(); solo_release.set()
            self.wait(lambda: not first.busy and not solo.busy)
            self.assertEqual(first.chat["team"]["status"], "done")
            self.assertEqual([m["status"] for m in second.chat["team"]["members"]], ["stopped", "stopped"])
            # default=list reads saved archives back from disk, so they are checked too.
            self.assertNotIn("Update only Team A", json.dumps(second.chat, default=list))
            self.assertNotIn("Update only Team A", json.dumps(solo.chat))
            self.assertEqual(self.host.view_id, solo_id)
        finally:
            release_a.set(); solo_release.set(); self.host.stop_all()

    def test_parallel_team_approvals_stay_with_their_chat_after_selection_changes(self):
        from test_chat_agents import call
        a, b = self.create("approve-a"), self.create("approve-b")
        patches = ["*** Begin Patch\n*** Add File: allowed-" + str(index) + ".txt\n+saved\n*** End Patch" for index in (1, 2)]
        first = self.configure_parallel_team(a)
        self.pending_children.extend([[call("apply_patch", {"patch": patches[0]}), response("A first settled")],
                                      [call("apply_patch", {"patch": patches[1]}), response("A second settled")]])
        self.send(a, [])
        self.wait(lambda: first.approval is not None)
        second = self.configure_parallel_team(b)
        self.pending_children.extend([[call("apply_patch", {"patch": patches[0]}), response("B first settled")],
                                      [call("apply_patch", {"patch": patches[1]}), response("B second settled")]])
        self.send(b, [])
        self.wait(lambda: second.approval is not None)
        a_id, b_id = first.approval["id"], second.approval["id"]
        self.assertNotEqual(a_id, b_id)
        self.host.handle({"command": "select", "id": b})
        with self.assertRaisesRegex(ValueError, "no longer pending"):
            self.host.handle({"command": "approve", "chat": a, "id": b_id, "allow": True})
        self.host.handle({"command": "approve", "chat": a, "id": a_id, "allow": False})
        self.wait(lambda: first.approval is not None and first.approval["id"] != a_id)
        self.assertEqual(second.approval["id"], b_id)
        self.assertIn(first.approval["memberID"], first.chat["team"]["activeMemberIDs"])
        self.host.handle({"command": "approve", "chat": a, "id": first.approval["id"], "allow": False})
        self.host.handle({"command": "approve", "chat": b, "id": b_id, "allow": True})
        self.wait(lambda: second.approval is not None and second.approval["id"] != b_id)
        self.host.handle({"command": "approve", "chat": b, "id": second.approval["id"], "allow": False})
        self.wait(lambda: not first.busy and not second.busy)
        self.assertEqual(list((self.root / "approve-a").glob("allowed-*.txt")), [])
        saved = list((self.root / "approve-b").glob("allowed-*.txt"))
        self.assertEqual(len(saved), 1)
        self.assertEqual(saved[0].read_text(), "saved\n")
        self.assertEqual(first.chat["team"]["status"], "done")
        self.assertEqual(second.chat["team"]["status"], "done")

    def test_host_shutdown_tracks_all_parallel_members_and_releases_request_slots(self):
        identifier = self.create("shutdown-team")
        together = threading.Barrier(3)
        def active(payload, cancel, delta):
            together.wait(3)
            self.assertTrue(cancel.wait(3))
            raise InterruptedError("Stopped")
        parent = self.configure_parallel_team(identifier)
        self.pending_children.extend([[active], [active]])
        self.send(identifier, [])
        together.wait(3)
        children = list(parent.team_children.values())
        self.assertEqual(len(children), 2)
        self.assertTrue(all(child in self.host.all_services() for child in children))
        self.host.shutdown(timeout=3)
        self.assertFalse(parent.busy or parent.thread.is_alive())
        self.assertTrue(all(child.closing and child.cancel.is_set() and not child.busy for child in children))
        self.assertEqual(self.host._requests.active, 0)
        self.assertEqual(parent.chat["team"]["activeMemberIDs"], [])

    def test_parallel_team_and_solo_writers_share_checkout_gate_across_subfolders(self):
        from chat_tools import ChatToolRunner
        from test_chat_agents import call
        a, b = self.create("shared-repo"), self.create("shared-repo/nested")
        subprocess.run(["git", "init", "-q", str(self.root / "shared-repo")], check=True)
        requested = threading.Barrier(4)
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        guard = threading.Lock()
        active = 0
        executed = []
        class Runner(ChatToolRunner):
            def execute(inner, name, args):
                nonlocal active
                with guard:
                    active += 1
                    self.assertEqual(active, 1, "Team and solo wrote the same checkout together")
                    executed.append(args["command"])
                entered.set()
                try:
                    self.assertTrue(release.wait(3))
                    return {"content": [{"type": "text", "text": "Saved"}], "is_error": False,
                            "summary": "Controlled write", "changed_files": []}
                finally:
                    with guard: active -= 1
        self.host.runner_type = Runner
        def write(command):
            def request(payload, cancel, delta):
                requested.wait(3)
                return call("run_shell", {"command": command})
            return request
        team = self.configure_parallel_team(a)
        self.host.handle({"command": "configure", "chat": a, "approvalMode": "yolo"})
        self.pending_children.extend([[write("Team first"), response("First done")],
                                      [write("Team second"), response("Second done")]])
        self.send(a, [])
        self.wait(lambda: len(team.team_children) == 2)
        self.host.handle({"command": "configure", "chat": b, "approvalMode": "yolo"})
        solo = self.send(b, [write("Solo"), response("Solo done")])
        try:
            requested.wait(3); self.assertTrue(entered.wait(2))
            with guard: self.assertEqual(len(executed), 1)
            release.set()
            self.wait(lambda: not team.busy and not solo.busy)
            self.assertEqual(set(executed), {"Team first", "Team second", "Solo"})
            self.assertEqual(active, 0)
            self.assertEqual(team.chat["team"]["status"], "done")
            self.assertEqual(solo.chat["status"], "ready")
        finally:
            release.set(); self.host.stop_all()

    def test_stream_budget_waits_without_opening_one_over_the_cap_socket_and_stop_releases_waiter(self):
        release = threading.Event(); entered = [threading.Event() for _ in range(MAX_ACTIVE_REQUESTS)]
        self.addCleanup(release.set)
        threads = []
        for index in range(MAX_ACTIVE_REQUESTS):
            transport = self.host.transport()
            def run(payload, cancel, delta, index=index):
                entered[index].set(); release.wait(3); return response()
            transport.client.responses = [run]
            thread = threading.Thread(target=transport.stream, args=({}, threading.Event(), lambda text: None))
            thread.start(); threads.append(thread)
        self.assertTrue(all(event.wait(2) for event in entered))
        overCap = self.host.transport()
        cancel = threading.Event(); stopped = threading.Event()
        def waiter():
            try: overCap.stream({}, cancel, lambda text: None)
            except InterruptedError: stopped.set()
        waiting = threading.Thread(target=waiter)
        waiting.start(); self.assertFalse(stopped.wait(.05))
        self.assertEqual(overCap.client.requests, [])
        cancel.set(); overCap.cancel(); self.assertTrue(stopped.wait(2)); waiting.join(2)
        release.set()
        for thread in threads: thread.join(2); self.assertFalse(thread.is_alive())

    def test_delete_damaged_unloaded_chat_does_not_decode_its_transcript(self):
        a, b = self.create("a"), self.create("b")
        endpoint = self.host.peers.enroll(self.store.load(a))
        with self.store.path(a).open("a") as stream: stream.write("invalid JSON\n")
        with patch.object(self.store, "load", side_effect=AssertionError("Delete loaded history")):
            self.host.handle({"command": "delete", "chat": a})
        self.assertFalse(self.store.path(a).exists())
        self.assertEqual(self.host.peers.broker.thread(endpoint["thread_id"])["status"], "revoked")
        self.assertEqual(self.host.view_id, b)

    def test_auxiliary_rejections_settle_the_matching_request(self):
        identifier = self.create()
        self.host.session(identifier)
        self.host.reject({"command": "configure_team", "chat": identifier, "request": "team-request"}, ValueError("Busy"))
        self.assertEqual(self.events[-1]["event"], "team")
        self.assertEqual(self.events[-1]["request"], "team-request")
        self.host.reject({"command": "open_side", "chat": identifier, "request": "side-request"}, ValueError("Branch operation"))
        self.assertEqual(self.events[-1]["event"], "side")
        self.assertEqual(self.events[-1]["request"], "side-request")
        self.assertIsNone(self.events[-1]["side"])

    def test_interrupted_chats_recover_when_opened_without_provider_replay(self):
        a, b = self.create("a"), self.create("b")
        self.host.shutdown()
        for identifier in (a, b):
            chat = self.store.load(identifier); chat["status"] = "working"; self.store.save(chat)
        client = FakeTransport([]); client.root = self.root
        recovered = ChatHost(self.store, client, self.events.append, child_factory=lambda: client)
        recovered.initialize(); self.addCleanup(recovered.shutdown)
        self.assertEqual(self.store.load(a)["status"], "working")
        self.assertEqual(self.store.load(b)["status"], "interrupted")
        recovered.handle({"command": "select", "id": a})
        self.assertEqual(self.store.load(a)["status"], "interrupted")
        self.assertEqual(client.requests, [])

    def test_shutdown_keeps_a_queued_update_without_running_it(self):
        identifier = self.create()
        started, canceled, cleanup = threading.Event(), threading.Event(), threading.Event()
        def run(payload, cancel, delta):
            started.set(); cancel.wait(3); canceled.set(); cleanup.wait(3)
            raise InterruptedError("Stopped")
        service = self.send(identifier, [run, response("Must not run")]); self.assertTrue(started.wait(2))
        self.host.handle({"command": "steer", "chat": identifier, "text": "New direction", "request": "update"})
        self.assertFalse(canceled.is_set(), "an update never cancels the request in flight")
        self.assertEqual(self.store.load(identifier)["pending_update"]["entry"]["clientRequest"], "update")
        shutdown = threading.Thread(target=self.host.shutdown)
        shutdown.start(); self.wait(lambda: self.host.closing)
        cleanup.set(); shutdown.join(3)
        self.assertFalse(shutdown.is_alive()); self.assertFalse(service.busy)
        self.assertEqual(len(service.transport.client.requests), 1)
        saved = self.store.load(identifier)
        self.assertNotIn("pending_update", saved)
        self.assertEqual(saved["entries"][-2]["clientRequest"], "update")
        self.assertEqual(saved["messages"][-1]["content"][0]["text"], "New direction")

    def test_select_known_transcript_and_subscribe_known_skip_duplicate_payloads(self):
        a, b = self.create("a"), self.create("b")
        sa = self.send(a, [response("Alpha reply")])
        self.wait(lambda: not sa.busy)
        sb = self.send(b, [response("Beta reply")])
        self.wait(lambda: not sb.busy)
        self.events.clear()
        self.host.handle({"command": "select", "id": a})
        first_select = next(e for e in self.events if e.get("event") == "selected")
        token_a = first_select["transcriptToken"]
        self.assertTrue(token_a and len(first_select["entries"]) >= 2)
        self.events.clear()
        self.host.handle({"command": "select", "id": b})
        token_b = next(e for e in self.events if e.get("event") == "selected")["transcriptToken"]
        # Split-pane subscribe with `known` skips re-sending `b`'s transcript.
        self.events.clear()
        self.host.handle({"command": "subscribe", "client": "desktop", "chats": [a, b], "known": [b]})
        snapshots = [e["chat"] for e in self.events if e.get("event") == "snapshot"]
        self.assertEqual(snapshots, [a])
        # Switching back to `a` with matching knownTranscript omits entries on desktop wire,
        # while still delivering full entries if a remote listener is active.
        remote_received = []
        class DummyRemote:
            listener = True
            selections = {}
            @staticmethod
            def publish(ev): remote_received.append(ev)
        self.host.dispatch_event = lambda cb: (cb(), True)[1]
        self.host.remote = DummyRemote()
        try:
            self.events.clear()
            self.host.handle({"command": "select", "id": a, "knownTranscript": token_a})
            cached_select = next(e for e in self.events if e.get("event") == "selected")
            self.assertTrue(cached_select.get("entriesUnchanged"))
            self.assertNotIn("entries", cached_select)
            remote_select = next(e for e in remote_received if e.get("event") == "selected")
            self.assertNotIn("entriesUnchanged", remote_select)
            self.assertTrue(len(remote_select.get("entries", [])) >= 2)
        finally:
            self.host.remote = None
            self.host.dispatch_event = None
        # After new activity in `b`, the old token_b no longer matches and full entries are sent.
        sb = self.send(b, [response("Second beta reply")])
        self.wait(lambda: not sb.busy)
        self.events.clear()
        self.host.handle({"command": "select", "id": b, "knownTranscript": token_b})
        refreshed_select = next(e for e in self.events if e.get("event") == "selected")
        self.assertFalse(refreshed_select.get("entriesUnchanged", False))
        self.assertTrue(any(e.get("text") == "Second beta reply" for e in refreshed_select["entries"]))


    def test_next_thread_opens_while_the_sent_one_runs_with_its_setup_and_team(self):
        first = self.create("a")
        run, started, release = self.blocked("Working")
        self.send(first, [run])
        self.assertTrue(started.wait(2))
        members = [{"choice": self.host.models[0]["id"], "name": "Reviewer", "effort": "", "responsibility": "Check"}]
        self.host.handle({"command": "create", "choice": self.host.models[0]["id"], "workspace": str(self.root / "a"),
                          "approvalMode": "yolo", "team": {"enabled": True, "members": members}})
        second = self.host.view_id
        self.assertNotEqual(second, first)
        self.assertTrue(self.host.session(first).busy)
        self.assertFalse(self.host.session(second).busy)
        chat = self.host.session(second).chat
        self.assertEqual(chat["approvalMode"], "yolo")
        self.assertTrue(chat["team"]["enabled"])
        self.assertEqual([member["name"] for member in chat["team"]["members"]], ["Reviewer"])
        release.set()
        self.wait(lambda: not self.host.session(first).busy)

    def test_readonly_shell_commands_bypass_writer_lock_while_mutating_commands_serialize(self):
        from chat_sessions import _is_readonly_shell_command
        # Classifier safety: read-only inspections pass; redirects, subshells, writes, and unknown commands fail.
        for safe in (
            "git status",
            "git --no-optional-locks status",
            "git diff --stat | head -n 40",
            "git log -n 5 --oneline && rg def Source/",
            "git branch --show-current",
            "git branch -a",
            "git tag --list",
            "git stash list",
            "git config --get user.name",
            "find Source -maxdepth 2 -name '*.py'",
            "LC_ALL=C ls -la Source | wc -l",
            "sort Source/chat_sessions.py | uniq -c",
            "uniq -i Source/chat_sessions.py",
            "uniq -",
            "tree -L 2 Source",
            "file Source/chat_sessions.py",
            "rg 'foo$'",
        ):
            self.assertTrue(_is_readonly_shell_command(safe), f"expected read-only: {safe}")
        for unsafe in (
            "", None, "pytest", "python3 -m unittest", "rm -f foo",
            "echo hi > out.txt", "echo hi 2>err.txt", "echo hi |& cat",
            "git status > status.txt",
            "git status; rm -rf .", "echo $(whoami)", "echo `id`",
            "uniq $ARGS", "tree $FLAGS", "echo \"$HOME\"",
            "uniq in.txt out.txt", "uniq -c in.txt out.txt",
            "uniq - out.txt", "uniq -- in.txt out.txt", "uniq -f 1 in.txt",
            "tree -o out.txt", "tree -ao out.txt", "tree --output=out.txt",
            "file -C", "file --compile",
            "git checkout -b new", "git branch new-branch", "git branch -D old",
            "git commit -m hi", "git -c core.fsmonitor=evil status",
            "git diff --output=patch.diff", "git grep -O foo",
            "git config --show-origin user.name evil",
            "find . -delete", "find . -exec rm {} +",
            "sort -o out.txt in.txt", "sort -uo out.txt in.txt",
            "fd -x rm", "fd -Hx rm", "rg --pre=evil foo",
            "./ls", "/tmp/ls", "sleep 1 &",
        ):
            self.assertFalse(_is_readonly_shell_command(unsafe), f"expected writer-locked: {unsafe!r}")

        workspace = self.root / "repo"
        workspace.mkdir()
        writer_entered = threading.Event()
        writer_release = threading.Event()
        reader_done = threading.Event()
        second_writer_entered = threading.Event()
        self.addCleanup(writer_release.set)

        class Runner:
            def __init__(self, ws, cancel_event): self.workspace = Path(ws)
            def execute(self, name, args):
                cmd = args.get("command", "")
                if cmd == "pytest":
                    writer_entered.set(); writer_release.wait(3)
                elif cmd == "git status && rg foo":
                    reader_done.set()
                elif name == "apply_patch":
                    second_writer_entered.set()
                return {"is_error": False}

        self.host.runner_type = Runner
        w1 = self.host.runner(str(workspace), cancel_event=threading.Event())
        r1 = self.host.runner(str(workspace), cancel_event=threading.Event())
        w2 = self.host.runner(str(workspace), cancel_event=threading.Event())

        t_write = threading.Thread(target=w1.execute, args=("run_shell", {"command": "pytest"}))
        t_write.start()
        self.assertTrue(writer_entered.wait(2))

        # Read-only shell inspection completes immediately without blocking on the active pytest writer.
        t_read = threading.Thread(target=r1.execute, args=("run_shell", {"command": "git status && rg foo"}))
        t_read.start()
        self.assertTrue(reader_done.wait(2))
        t_read.join(2)

        # Mutating apply_patch still blocks until the writer releases the checkout gate.
        t_write2 = threading.Thread(target=w2.execute, args=("apply_patch", {"patch": "..."}))
        t_write2.start()
        self.assertFalse(second_writer_entered.wait(.05))

        # Branch operations still block read-only shell commands.
        cid = self.create("repo")
        self.host.session(cid)._branch_working = True
        try:
            with self.assertRaisesRegex(ValueError, "branch operation"):
                r1.execute("run_shell", {"command": "git status"})
        finally:
            self.host.session(cid)._branch_working = False

        writer_release.set()
        t_write.join(2); t_write2.join(2)
        self.assertTrue(second_writer_entered.is_set())

    def test_session_runner_passes_tool_options_through(self):
        # attach_image's attachment budget and an approved outside view_image
        # reach the tool runner; dropping them failed every hub attach_image.
        import chat_tools
        workspace = self.root / "attach-pass"
        workspace.mkdir()
        self.host.runner_type = chat_tools.ChatToolRunner
        runner = self.host.runner(str(workspace), cancel_event=threading.Event())
        seen = []
        def execute(name, args, **options):
            seen.append(options)
            return {"content": [], "is_error": False, "summary": name, "changed_files": []}
        runner.runner.execute = execute
        runner.execute("attach_image", {"path": "a.png"}, attachment_root=self.root, remaining_bytes=5)
        runner.execute("view_image", {"path": "/tmp/a.png"}, outside_image="/private/tmp/a.png")
        self.assertEqual(seen, [{"attachment_root": self.root, "remaining_bytes": 5},
                                {"outside_image": "/private/tmp/a.png"}])

    def test_readonly_shell_bypass_sets_git_optional_locks_zero(self):
        import os
        from unittest import mock
        import chat_tools

        workspace = self.root / "gitrepo"
        workspace.mkdir()
        subprocess.run(["git", "init", "-q"], cwd=workspace, check=True)
        subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=workspace, check=True)
        subprocess.run(["git", "config", "user.name", "Test"], cwd=workspace, check=True)
        tracked = workspace / "a.txt"
        tracked.write_text("hello\n", encoding="utf-8")
        subprocess.run(["git", "add", "a.txt"], cwd=workspace, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=workspace, check=True)
        # Touch mtime so git status would normally try to refresh the index via .git/index.lock.
        os.utime(tracked, (time.time() + 5, time.time() + 5))
        index_lock = workspace / ".git" / "index.lock"
        index_lock.write_text("held by peer commit", encoding="utf-8")

        self.host.runner_type = chat_tools.ChatToolRunner
        runner = self.host.runner(str(workspace), cancel_event=threading.Event())
        seen_envs = []
        real_popen = chat_tools.subprocess.Popen

        def spy_popen(*args, **kwargs):
            if args and isinstance(args[0], list) and args[0][:2] == ["/bin/sh", "-c"]:
                seen_envs.append((args[0][2], dict(kwargs.get("env") or {})))
            return real_popen(*args, **kwargs)

        with mock.patch.object(chat_tools.subprocess, "Popen", side_effect=spy_popen):
            ro_result = runner.execute("run_shell", {"command": "git status --short"})
            rw_result = runner.execute("run_shell", {"command": "python3 -c 'print(1)'"})

        self.assertFalse(ro_result["is_error"], ro_result)
        self.assertFalse(rw_result["is_error"], rw_result)
        self.assertTrue(index_lock.exists(), "read-only git status must not disturb a peer index.lock")
        self.assertEqual(len(seen_envs), 2)
        self.assertEqual(seen_envs[0][1].get("GIT_OPTIONAL_LOCKS"), "0")
        self.assertNotEqual(seen_envs[1][1].get("GIT_OPTIONAL_LOCKS"), "0")


if __name__ == "__main__": unittest.main()
