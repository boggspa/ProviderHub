"""Scheduled messages: banked sends delivered at their due time by the Host.

Due times come from an injected wall clock; nothing here sleeps until a message
falls due. Threads started by a delivery (the turn it begins) are awaited like
in the other Host tests.
"""
import base64
from datetime import datetime
import hashlib
import json
from pathlib import Path
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import chat_schedule
from chat_remote import MacBridge, PhoneClient, exchange, project_event
from chat_remote_controls import command as control
from chat_remote_files import CHUNK
from chat_runtime import ChatStore, CommandOwner
from chat_sessions import ChatHost
from test_chat_agents import call
from test_chat_attachments import PNG
from test_chat_runtime import FakeTransport, response


class Fixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.store = ChatStore(self.root, lock=False)
        self.events, self.clients, self.pending_children = [], [], []
        self.now = time.time()
        self.host = self.start()

    def start(self, **options):
        def client():
            transport = FakeTransport(self.pending_children.pop(0) if self.pending_children else [])
            transport.root = self.root
            self.clients.append(transport)
            return transport
        host = ChatHost(self.store, FakeTransport([]), lambda event: self.events.append(event), child_factory=client, **options)
        host.models = FakeTransport([]).catalogue()
        host.scheduler.clock = lambda: self.now
        self.addCleanup(host.shutdown)
        return host

    def create(self, folder="project", choice=0):
        workspace = self.root / folder
        workspace.mkdir(parents=True, exist_ok=True)
        self.host.handle({"command": "create", "choice": self.host.models[choice]["id"], "workspace": str(workspace)})
        return self.host.view_id

    def schedule(self, chat, text="Later", due=60, **fields):
        result = self.host.handle({"command": "schedule", "chat": chat, "id": chat, "text": text,
                                   "due": self.now + due, **fields})
        return result["scheduled"]

    def respond(self, chat, replies):
        self.host.session(chat).transport.client.responses = list(replies)
        return self.host.session(chat)

    def send(self, chat, replies, text="Work"):
        service = self.respond(chat, replies)
        self.host.handle({"command": "send", "chat": chat, "id": chat, "request": "request-" + chat, "text": text})
        return service

    def advance(self, seconds):
        self.now += seconds
        self.host.scheduler.deliver()

    def bank(self, chat):
        return self.host.session(chat).chat.get("scheduled", [])

    def published(self, chat):
        return next(event for event in reversed(self.events) if event["event"] == "scheduled" and event["chat"] == chat)

    def users(self, service):
        return [row for row in service.chat["entries"] if row["kind"] == "user"]

    def wait(self, predicate):
        deadline = time.monotonic() + 4
        while not predicate() and time.monotonic() < deadline: time.sleep(.005)
        self.assertTrue(predicate())

    def blocked(self, text="Partial"):
        started, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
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


class DeliveryTests(Fixture):
    def test_due_message_starts_a_turn_in_an_idle_chat_nobody_is_watching(self):
        chat = self.create("a")
        identifier = self.schedule(chat, "Run the nightly check", due=60)
        service = self.host.session(chat)
        self.assertEqual(service.chat["entries"], [], "banking never touches the transcript")
        self.assertFalse(service.busy)
        self.create("b")
        self.host.prune()
        self.assertNotIn(chat, self.host.sessions, "the chat is neither loaded, selected nor subscribed")
        self.advance(59)
        self.assertNotIn(chat, self.host.sessions)
        self.pending_children.append([response("Checked")])
        self.advance(1)
        service = self.host.sessions[chat]
        self.wait(lambda: not service.busy)
        user = self.users(service)[0]
        self.assertEqual(user["text"], "Run the nightly check")
        self.assertEqual(user["scheduledFor"], self.now)
        self.assertEqual(user["clientRequest"], identifier)
        self.assertIsInstance(user["time"], float)
        self.assertEqual(service.chat["entries"][-1]["text"], "Checked")
        self.assertEqual(service.transport.client.requests[0]["messages"][-1]["content"][0]["text"], "Run the nightly check")
        self.assertNotIn("scheduled", service.chat)
        self.assertNotIn("scheduled", self.store.load(chat))
        self.assertEqual(self.published(chat)["scheduled"], [])
        self.assertNotIn("scheduledCount", self.host.headers[chat])
        self.assertIsNone(self.host.scheduler.next_due())

    def test_due_message_steers_a_running_turn_as_the_composer_update(self):
        chat = self.create()
        started, cancelled = threading.Event(), threading.Event()
        def first(payload, cancel, delta):
            delta("Partial"); started.set()
            if cancel.wait(3): cancelled.set()
            raise InterruptedError("Stopped")
        service = self.send(chat, [first, response("Updated")])
        self.assertTrue(started.wait(2))
        self.schedule(chat, "Switch to plan B", due=30)
        self.assertTrue(service.busy)
        self.assertFalse(cancelled.is_set(), "banking never touches the running turn")
        self.advance(30)
        self.assertTrue(cancelled.wait(2), "a solo turn is interrupted for the update")
        self.wait(lambda: not service.busy)
        update = self.users(service)[-1]
        self.assertEqual((update["text"], update["scheduledFor"]), ("Switch to plan B", self.now))
        last = service.transport.client.requests[-1]["messages"][-1]
        self.assertEqual(last["content"][0]["text"], "Switch to plan B")
        self.assertEqual(service.chat["entries"][-1]["text"], "Updated")

    def test_team_takes_a_due_message_at_a_member_boundary_without_cancelling(self):
        chat = self.create("team")
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True,
                          "members": [{"name": "Lead", "choice": self.host.models[0]["id"], "effort": "", "responsibility": "Inspect"}]})
        started, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def working(payload, cancel, delta):
            started.set(); release.wait(3)
            return call("read_file", {"path": "missing.txt"})
        self.pending_children.append([working, response("Took the new direction")])
        service = self.send(chat, [])
        self.assertTrue(started.wait(2))
        self.schedule(chat, "Scheduled direction", due=10)
        self.advance(10)
        self.assertTrue(service.busy)
        self.assertFalse(service.cancel.is_set(), "a Team is never cancelled for an update")
        self.assertEqual(self.users(service)[-1]["scheduledFor"], self.now)
        release.set()
        self.wait(lambda: not service.busy)
        self.assertIn("Scheduled direction", json.dumps(self.clients[-1].requests[-1]))
        self.assertEqual(service.chat["entries"][-1]["text"], "Took the new direction")

    def test_tagged_message_reaches_its_member_in_an_idle_team(self):
        chat = self.create("team")
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True, "members": [
            {"name": "Lead", "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""},
            {"name": "Peer", "choice": self.host.models[1]["id"], "effort": "", "responsibility": ""}]})
        members = self.host.session(chat).chat["team"]["members"]
        chips = [{"id": members[1]["id"], "name": "Peer", "route": members[1]["route"], "start": 0, "length": 5}]
        self.schedule(chat, "@Peer check the logs", due=5, mentions=chips)
        self.assertEqual(self.bank(chat)[0]["mentions"], chips)
        self.pending_children.append([response("Peer checked")])
        self.advance(5)
        service = self.host.sessions[chat]
        self.wait(lambda: not service.busy)
        self.assertEqual(self.users(service)[0]["mentions"], chips)
        self.assertEqual(len(self.clients[-1].requests), 1)
        self.assertEqual(service.chat["entries"][-1]["memberName"], "Peer")

    def test_banked_messages_survive_a_restart_and_overdue_ones_go_in_due_order(self):
        chat = self.create()
        self.schedule(chat, "Second " + "x" * 5000, due=120)
        self.schedule(chat, "First", due=60)
        with self.store.path(chat).open() as stream:
            first_line = json.loads(stream.readline())["value"]
        self.assertEqual((first_line["scheduledCount"], first_line["scheduledNext"]), (2, self.now + 60))
        self.assertNotIn("x" * 5000, json.dumps(first_line), "the metadata line keeps only the clock")
        self.host.shutdown()
        with patch.object(self.store, "load", side_effect=AssertionError("a transcript was read at start")):
            restarted = self.start()
            self.assertEqual(restarted.headers[chat]["scheduledCount"], 2)
            self.assertEqual(restarted.scheduler.next_due(), self.now + 60)
        self.host = restarted
        self.respond(chat, [response("One"), response("Two"), response("Three")])
        self.now += 3 * 3600  # The Mac slept through both, or no Host ran.
        restarted.scheduler.deliver()
        service = restarted.sessions[chat]
        self.wait(lambda: not service.busy and not service._steering)
        self.assertEqual([row["text"][:6] for row in self.users(service)], ["First", "Second"])
        self.assertTrue(all("scheduledFor" in row for row in self.users(service)))
        self.assertNotIn("scheduled", self.store.load(chat))

    def test_a_damaged_saved_clock_is_ignored_rather_than_stopping_the_scheduler(self):
        self.assertEqual(chat_schedule.header({"scheduledCount": 2, "scheduledNext": "soon"}), {"scheduledCount": 2, "scheduledNext": None})
        self.assertEqual(chat_schedule.header({"scheduledCount": "2", "scheduledNext": 5.0}), {})
        self.assertEqual(chat_schedule.header({"title": "Nothing banked"}), {})
        self.assertEqual(chat_schedule.header({"scheduled": []}), {})

    def test_equal_due_times_go_in_creation_order_and_across_chats_by_due_time(self):
        a, b = self.create("a"), self.create("b")
        moment = self.now + 60
        for chat, text in ((a, "A1"), (b, "B1"), (a, "A2")):
            self.host.handle({"command": "schedule", "chat": chat, "text": text, "due": moment})
            self.now += 1
        self.assertEqual([item["text"] for item in self.bank(a)], ["A1", "A2"])
        self.respond(a, [response()] * 3); self.respond(b, [response()])
        delivered = []
        handle = self.host.handle
        def record(command, **options):
            if options.get("scheduled") is not None: delivered.append(command["text"])
            return handle(command, **options)
        with patch.object(self.host, "handle", side_effect=record):
            self.advance(60)
        self.assertEqual(delivered, ["A1", "B1", "A2"])
        for chat in (a, b): self.wait(lambda: not self.host.sessions[chat].busy and not self.host.sessions[chat]._steering)

    def test_nothing_but_the_user_or_deleting_the_chat_removes_a_banked_message(self):
        chat = self.create()
        self.schedule(chat, "Keep me", due=3600)
        before = json.dumps(self.bank(chat))
        service = self.send(chat, [response("Answered"), response("Updated")], text="Ordinary send")
        self.wait(lambda: not service.busy)
        self.host.handle({"command": "steer", "chat": chat, "text": "Ordinary update"})
        self.wait(lambda: not service.busy)
        run, started, release = self.blocked()
        service.transport.client.responses = [run, response("Retried")]
        self.host.handle({"command": "send", "chat": chat, "text": "Long task"})
        self.assertTrue(started.wait(2))
        self.host.handle({"command": "stop", "chat": chat})
        self.wait(lambda: not service.busy)
        self.host.handle({"command": "retry", "chat": chat})
        self.wait(lambda: not service.busy)
        self.assertEqual([row["text"] for row in self.users(service)], ["Ordinary send", "Ordinary update", "Long task"])
        self.host.handle({"command": "configure", "chat": chat, "choice": self.host.models[1]["id"]})
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True,
                          "members": [{"name": "Lead", "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""}]})
        self.host.handle({"command": "subscribe", "client": "phone", "chats": [chat]})
        self.host.detach_client("phone")
        self.host.handle({"command": "rename", "chat": chat, "title": "Renamed"})
        self.assertEqual(json.dumps(self.bank(chat)), before)
        self.assertEqual(json.dumps(self.store.load(chat)["scheduled"]), before)

    def test_empty_chat_keeps_its_identity_and_bank_through_a_model_change(self):
        chat = self.create()
        self.schedule(chat, "Morning summary", due=600)
        self.host.handle({"command": "configure", "chat": chat, "choice": self.host.models[1]["id"]})
        self.assertIn(chat, self.host.headers)
        self.assertEqual(self.host.session(chat).chat["route"], self.host.models[1]["route"])
        self.assertEqual([item["text"] for item in self.bank(chat)], ["Morning summary"])

    def test_deleting_the_chat_removes_its_bank_and_copied_files(self):
        chat = self.create()
        source = self.root / "notes.txt"; source.write_text("Banked notes")
        self.schedule(chat, "With a file", due=60, attachments=[{"path": str(source)}])
        folder = self.store.root / chat / "scheduled"
        self.assertTrue(any(folder.rglob("notes.txt")))
        self.host.handle({"command": "delete", "chat": chat})
        self.assertFalse(folder.exists())
        self.assertNotIn(chat, self.host.headers)
        self.assertIsNone(self.host.scheduler.next_due())
        self.advance(120)  # A pass over a deleted chat finds nothing to do.
        self.assertFalse(any(event.get("message", "").startswith("Scheduled messages could not") for event in self.events))


class CommandTests(Fixture):
    def test_cancel_edit_and_send_now(self):
        chat = self.create()
        first = self.schedule(chat, "First", due=60)
        second = self.schedule(chat, "Second", due=120)
        self.host.handle({"command": "schedule_edit", "chat": chat, "scheduled": second, "due": self.now + 30,
                          "text": "Second, sooner", "request": "edit"})
        self.assertEqual([item["text"] for item in self.bank(chat)], ["Second, sooner", "First"])
        event = self.published(chat)
        self.assertEqual(event["request"], "edit")
        self.assertNotIn("notice", event)
        self.assertEqual(event["scheduled"][0]["due"], self.now + 30)
        self.host.handle({"command": "schedule_cancel", "chat": chat, "scheduled": second})
        self.assertEqual([item["id"] for item in self.bank(chat)], [first])
        service = self.respond(chat, [response("Sent early")])
        self.host.handle({"command": "schedule_send", "chat": chat, "scheduled": first})
        self.wait(lambda: not service.busy)
        sent = self.users(service)[0]
        self.assertEqual(sent["text"], "First")
        self.assertNotIn("scheduledFor", sent, "send now is an ordinary send")
        self.assertNotIn("scheduled", service.chat)
        self.advance(600)
        self.assertEqual(len(self.users(service)), 1, "a cancelled or sent message never goes again")

    def test_send_now_is_refused_like_send_and_leaves_the_message_banked(self):
        chat = self.create()
        identifier = self.schedule(chat, "Not yet", due=60)
        self.host.session(chat)._branch_working = True
        command = {"command": "schedule_send", "chat": chat, "scheduled": identifier, "request": "now"}
        with self.assertRaisesRegex(ValueError, "branch operation") as refused:
            self.host.handle(command)
        self.host.reject(command, refused.exception)
        event = self.events[-1]
        self.assertEqual((event["event"], event["request"]), ("scheduled", "now"))
        self.assertIn("branch operation", event["notice"])
        self.assertEqual([item["id"] for item in event["scheduled"]], [identifier])
        self.assertEqual(self.bank(chat)[0]["state"], "scheduled")
        self.assertEqual(self.store.load(chat)["entries"], [])

    def test_limits_and_validation_match_send(self):
        chat = self.create()
        for due in (0, -5, 367 * 24 * 3600):
            with self.assertRaisesRegex(ValueError, "in the future"): self.schedule(chat, due=due)
        for due in ("tomorrow", None, True, float("nan"), float("inf")):
            with self.assertRaisesRegex(ValueError, "in the future"):
                self.host.handle({"command": "schedule", "chat": chat, "text": "Later", "due": due})
        for text in ("", "   ", "x" * 100_001):
            with self.assertRaisesRegex(ValueError, "100,000"): self.schedule(chat, text)
        with self.assertRaisesRegex(ValueError, "submission identity"): self.schedule(chat, request="")
        self.schedule(chat, "x" * 100_000, due=366 * 24 * 3600)
        for index in range(chat_schedule.MAX_ITEMS - 1): self.schedule(chat, f"Message {index}", due=60 + index)
        with self.assertRaisesRegex(ValueError, "at most 20"): self.schedule(chat, "One too many")
        self.assertEqual(len(self.bank(chat)), 20)
        identifier = self.bank(chat)[0]["id"]
        with self.assertRaisesRegex(ValueError, "Change the time or the text"):
            self.host.handle({"command": "schedule_edit", "chat": chat, "scheduled": identifier})
        with self.assertRaisesRegex(ValueError, "in the future"):
            self.host.handle({"command": "schedule_edit", "chat": chat, "scheduled": identifier, "due": self.now})
        for action in ("schedule_edit", "schedule_cancel", "schedule_send"):
            with self.assertRaisesRegex(ValueError, "already sent or cancelled"):
                self.host.handle({"command": action, "chat": chat, "scheduled": "ab" * 16, "due": self.now + 5})
        command = {"command": "schedule", "chat": chat, "text": "Rejected", "due": self.now - 1, "request": "r1"}
        with self.assertRaises(ValueError) as refused: self.host.handle(command)
        self.host.reject(command, refused.exception)
        self.assertEqual((self.events[-1]["event"], self.events[-1]["request"]), ("scheduled", "r1"))
        self.assertEqual(len(self.events[-1]["scheduled"]), 20)
        self.assertEqual(self.store.load(chat)["entries"], [])

    def test_stale_tags_are_refused_at_schedule_and_fail_at_delivery(self):
        chat = self.create("team")
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True, "members": [
            {"name": "Lead", "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""},
            {"name": "Peer", "choice": self.host.models[1]["id"], "effort": "", "responsibility": ""}]})
        members = self.host.session(chat).chat["team"]["members"]
        stale = [{"id": "gone", "name": "Peer", "route": members[1]["route"], "start": 0, "length": 5}]
        with self.assertRaisesRegex(ValueError, "no longer match"): self.schedule(chat, "@Peer look", mentions=stale)
        chips = [{**stale[0], "id": members[1]["id"]}]
        self.schedule(chat, "@Peer look", due=30, mentions=chips)
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True, "members": [
            {"id": members[0]["id"], "name": "Lead", "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""}]})
        self.advance(30)
        item = self.bank(chat)[0]
        self.assertEqual(item["state"], "failed")
        self.assertIn("no longer match", item["reason"])
        self.assertEqual(self.users(self.host.session(chat)), [])

    def test_a_failed_save_banks_nothing(self):
        chat = self.create()
        source = self.root / "notes.txt"; source.write_text("Notes")
        with patch.object(self.host.session_store, "save", side_effect=OSError("disk full")), self.assertRaisesRegex(OSError, "disk full"):
            self.schedule(chat, attachments=[{"path": str(source)}])
        self.assertEqual(self.bank(chat), [])
        self.assertFalse((self.store.root / chat / "scheduled").exists() and any((self.store.root / chat / "scheduled").iterdir()))

    def test_a_client_cannot_forge_a_scheduled_delivery(self):
        chat = self.create()
        forged = {"command": "send", "chat": chat, "id": chat, "text": "Pretend I was scheduled", "_scheduled": self.now}
        with self.assertRaisesRegex(ValueError, "Only Chat's scheduler") as refused: self.host.handle(forged)
        self.host.reject(forged, refused.exception)
        self.assertEqual(self.events[-1]["event"], "rejected")
        for action in ("schedule", "steer", "subscribe"):
            with self.assertRaisesRegex(ValueError, "Only Chat's scheduler"):
                self.host.handle({"command": action, "chat": chat, "text": "x", "due": self.now + 9, "_scheduled": 1})
        service = self.respond(chat, [response()])
        self.host.handle({"command": "send", "chat": chat, "text": "Plain", "scheduledFor": self.now})
        self.wait(lambda: not service.busy)
        self.assertEqual(len(self.users(service)), 1)
        self.assertNotIn("scheduledFor", self.users(service)[0], "only the scheduler stamps a due time")
        for arguments in ({"text": "x", "_scheduled": 1}, {"text": "x", "scheduledFor": 1}):
            with self.assertRaisesRegex(ValueError, "Unexpected control fields"):
                control({"action": "remote_send", "chat": chat, "arguments": arguments}, "phone")


class WaitingTests(Fixture):
    def test_full_host_waits_then_delivers_when_a_turn_ends(self):
        self.host.max_active = 1
        idle, busy = self.create("idle"), self.create("busy")
        run, started, release = self.blocked()
        running = self.send(busy, [run])
        self.assertTrue(started.wait(2))
        self.schedule(idle, "When there is room", due=10)
        self.respond(idle, [response("Done")])
        self.advance(10)
        item = self.bank(idle)[0]
        self.assertEqual(item["state"], "waiting")
        self.assertEqual(item["reason"], "Waiting for one of the 1 running chats to finish.")
        self.assertEqual(self.store.load(idle)["scheduled"][0]["state"], "waiting")
        self.assertEqual(self.host.scheduler.next_due(), self.now + chat_schedule.POLL, "a refusal is retried later, never in a loop")
        self.host.scheduler.deliver()
        self.assertEqual(self.users(self.host.session(idle)), [])
        self.assertNotEqual(self.host.view_id, idle)
        self.host.prune()
        self.assertIn(idle, self.host.sessions, "a waiting chat stays loaded for its retry")
        release.set()
        self.wait(lambda: not running.busy)
        self.wait(lambda: not self.host.scheduler.retry)  # The turn's end woke the waiting message.
        self.host.scheduler.deliver()
        service = self.host.sessions[idle]
        self.wait(lambda: not service.busy)
        self.assertEqual(self.users(service)[0]["text"], "When there is room")

    def test_update_waits_for_the_previous_update_to_finish_interrupting(self):
        chat = self.create()
        started, settled = threading.Event(), threading.Event()
        self.addCleanup(settled.set)
        def first(payload, cancel, delta):
            started.set()
            cancel.wait(3)
            settled.wait(3)  # The old turn is still settling when the next message falls due.
            raise InterruptedError("Stopped")
        service = self.send(chat, [first, response("After one"), response("After two"), response("Spare")])
        self.assertTrue(started.wait(2))
        self.schedule(chat, "First update", due=10)
        self.schedule(chat, "Second update", due=11)
        self.advance(11)
        self.assertEqual([(item["text"], item["state"]) for item in self.bank(chat)], [("Second update", "waiting")])
        self.assertIn("previous update", self.bank(chat)[0]["reason"])
        settled.set()
        # The restarted turn's state wakes the waiting message.
        self.wait(lambda: not service._steering and not self.host.scheduler.retry)
        self.host.scheduler.deliver()
        self.wait(lambda: not service.busy and not service._steering)
        self.assertEqual([row["text"] for row in self.users(service)], ["Work", "First update", "Second update"])

    def test_branch_operation_and_missing_catalogue_make_messages_wait(self):
        chat = self.create()
        self.schedule(chat, "After the branch switch", due=10)
        service = self.host.session(chat)
        service._branch_working = True
        self.advance(10)
        self.assertIn("branch operation", self.bank(chat)[0]["reason"])
        self.assertEqual(self.store.load(chat)["entries"], [])
        service._branch_working = False
        service.emit({"event": "branch_state", "chat": chat, "busy": False})
        self.assertEqual(self.host.scheduler.retry, {}, "the branch operation's end woke it")
        models, self.host.models = self.host.models, []
        self.host.scheduler.deliver()
        self.assertEqual(self.bank(chat)[0]["state"], "waiting")
        self.assertIn("model list", self.bank(chat)[0]["reason"])
        self.host.catalogue_transport.rows = models
        self.host.handle({"command": "refresh"})
        self.assertEqual(self.host.scheduler.retry, {})
        self.respond(chat, [response("Switched")])
        self.host.scheduler.deliver()
        self.wait(lambda: not service.busy)
        self.assertEqual(self.users(service)[0]["text"], "After the branch switch")

    def test_missing_model_fails_until_the_user_changes_or_sends_it(self):
        chat = self.create()
        identifier = self.schedule(chat, "On the old model", due=10)
        removed = self.host.models.pop(0)
        self.advance(10)
        item = self.bank(chat)[0]
        self.assertEqual(item["state"], "failed")
        self.assertIn("no longer in the gateway catalogue", item["reason"])
        self.assertEqual(self.host.headers[chat]["scheduledCount"], 1)
        self.assertIsNone(self.host.headers[chat]["scheduledNext"])
        self.assertIsNone(self.host.scheduler.next_due(), "a failed message is not retried by itself")
        self.assertEqual(self.store.load(chat)["scheduled"][0]["state"], "failed")
        with self.assertRaisesRegex(ValueError, "no longer in the gateway catalogue"):
            self.host.handle({"command": "schedule_send", "chat": chat, "scheduled": identifier})
        self.host.models.insert(0, removed)
        self.host.handle({"command": "schedule_edit", "chat": chat, "scheduled": identifier, "text": "On the model again"})
        self.assertEqual((self.bank(chat)[0]["state"], self.bank(chat)[0]["reason"]), ("scheduled", ""))
        service = self.respond(chat, [response()])
        self.host.scheduler.deliver()
        self.wait(lambda: not service.busy)
        self.assertEqual(self.users(service)[0]["text"], "On the model again")

    def test_invalid_team_roster_fails_the_message(self):
        chat = self.create("team")
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True,
                          "members": [{"name": "Lead", "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""}]})
        self.schedule(chat, "For the Team", due=10)
        self.host.models[0]["scope"] = "changed"
        self.advance(10)
        self.assertEqual(self.bank(chat)[0]["state"], "failed")
        self.assertIn("connection changed", self.bank(chat)[0]["reason"])


class ConditionTests(Fixture):
    """Messages that wait on work, not a clock: the running turn, a Team member
    or a Team task. The scheduler thread is not running here, so each test runs
    the owner's pass itself after the change that should release a message."""

    def team(self, chat, *names):
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True,
                          "members": [{"name": name, "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""}
                                      for name in names]})
        return {member["name"]: member for member in self.host.session(chat).chat["team"]["members"]}

    def after(self, chat, text="Afterwards", **after):
        result = self.host.handle({"command": "schedule", "chat": chat, "id": chat, "text": text, "after": after})
        return result["scheduled"]

    def task(self, chat, title):
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "title": title})
        return next(row for row in self.host.session(chat).chat["teamTasks"] if row["title"] == title)

    def set_task(self, chat, row, status):
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "task": row["id"],
                          "owner": row.get("owner", ""), "expectedOwner": row.get("owner", ""), "status": status})

    def test_message_waits_for_the_running_turn_then_starts_the_next_one(self):
        chat = self.create()
        run, started, release = self.blocked("Long job")
        service = self.send(chat, [run, response("Next one done")])
        self.assertTrue(started.wait(2))
        identifier = self.after(chat, "Now the follow-up", kind="turn")
        item = self.published(chat)["scheduled"][0]
        self.assertEqual((item["state"], item["after"]["kind"], item["after"]["label"]),
                         ("scheduled", "turn", "When the current turn ends"))
        self.assertEqual(self.host.headers[chat]["scheduledAfter"], 1)
        self.assertIsNone(self.host.headers[chat]["scheduledNext"], "a condition has no due time")
        self.assertIsNone(self.host.scheduler.next_due())
        self.advance(3600)
        self.assertTrue(service.busy)
        self.assertEqual(len(self.users(service)), 1, "it never steers the turn it waits on")
        release.set()
        self.wait(lambda: not service.busy)
        self.now += 5
        self.host.scheduler.deliver()
        self.wait(lambda: not service.busy and len(self.users(service)) == 2)
        user = self.users(service)[-1]
        self.assertEqual((user["text"], user["clientRequest"], user["scheduledFor"]), ("Now the follow-up", identifier, self.now))
        self.assertEqual(service.chat["entries"][-1]["text"], "Next one done")
        self.assertNotIn("scheduled", service.chat)

    def test_a_turn_condition_needs_a_running_turn(self):
        chat = self.create()
        with self.assertRaisesRegex(ValueError, "Nothing is running"):
            self.after(chat, kind="turn")
        with self.assertRaisesRegex(ValueError, "Choose a time or what"):
            self.host.handle({"command": "schedule", "chat": chat, "id": chat, "text": "x", "due": self.now + 60, "after": {"kind": "turn"}})
        with self.assertRaisesRegex(ValueError, "Choose what this message waits for"):
            self.after(chat, kind="process", id="p1")
        self.assertNotIn("scheduled", self.host.session(chat).chat)

    def test_member_wait_goes_when_that_member_finishes_not_before(self):
        chat = self.create("team")
        lead = self.team(chat, "Lead")["Lead"]
        started, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def working(payload, cancel, delta):
            started.set(); release.wait(3)
            return response("Lead finished")
        self.pending_children.append([working, response("Took the follow-up")])
        service = self.send(chat, [])
        self.assertTrue(started.wait(2))
        self.after(chat, "Over to the review", kind="member", id=lead["id"], on=["done"])
        after = self.bank(chat)[0]["after"]
        self.assertTrue(after["armed"], "a member at work arms the wait at once")
        self.assertEqual(self.published(chat)["scheduled"][0]["after"]["label"], "When Lead finishes")
        self.assertEqual(self.published(chat)["scheduled"][0]["after"]["route"], lead["route"])
        self.host.scheduler.deliver()
        self.assertTrue(self.bank(chat), "still working: nothing goes")
        release.set()
        self.wait(lambda: not service.busy)
        self.host.scheduler.deliver()
        self.wait(lambda: not service.busy and any(row["text"] == "Over to the review" for row in self.users(service)))
        self.assertNotIn("scheduled", service.chat)

    def test_waiting_on_an_idle_member_means_its_next_piece_of_work(self):
        chat = self.create("team")
        lead = self.team(chat, "Lead")["Lead"]
        self.pending_children.append([response("First"), response("Second"), response("Third")])
        service = self.send(chat, [])
        self.wait(lambda: not service.busy)
        self.assertEqual(service.chat["team"]["members"][0]["status"], "done")
        self.after(chat, "After the next one", kind="member", id=lead["id"], on=["done", "failed", "limit", "input"])
        self.assertFalse(self.bank(chat)[0]["after"]["armed"])
        self.assertEqual(self.published(chat)["scheduled"][0]["after"]["label"], "When Lead stops for any reason")
        self.host.scheduler.watch(chat)
        self.host.scheduler.deliver()
        self.assertEqual(len(self.bank(chat)), 1, "an idle member's earlier finish does not count")
        self.host.handle({"command": "send", "chat": chat, "id": chat, "request": "again", "text": "Go again"})
        self.wait(lambda: not service.busy)
        self.host.scheduler.deliver()
        self.wait(lambda: not service.busy and any(row["text"] == "After the next one" for row in self.users(service)))

    def test_member_outcomes_filter_and_a_removed_member_fails_the_message(self):
        chat = self.create("team")
        members = self.team(chat, "Lead", "Peer")
        self.pending_children.extend([[response("Lead done")], [response("Peer done")]])
        service = self.send(chat, [])
        self.after(chat, "Only on a limit", kind="member", id=members["Lead"]["id"], on=["limit"])
        self.wait(lambda: not service.busy)
        self.host.scheduler.deliver()
        self.assertEqual(self.bank(chat)[0]["state"], "scheduled", "finishing is not hitting the limit")
        self.assertEqual(self.published(chat)["scheduled"][0]["after"]["label"], "When Lead hits its limit")
        self.after(chat, "When Peer fails", kind="member", id=members["Peer"]["id"], on=["failed", "limit"])
        self.assertEqual(self.published(chat)["scheduled"][1]["after"]["label"], "When Peer is stopped, fails or hits its limit")
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True,
                          "members": [{"id": members["Lead"]["id"], "name": "Lead", "choice": self.host.models[0]["id"], "effort": "", "responsibility": ""}]})
        self.host.scheduler.deliver()
        peer = next(item for item in self.bank(chat) if item["text"] == "When Peer fails")
        self.assertEqual(peer["state"], "failed")
        self.assertIn("Peer left the Team", peer["reason"])
        self.assertEqual(self.host.headers[chat]["scheduledAfter"], 1, "a failed message no longer waits")
        with self.assertRaisesRegex(ValueError, "no longer in this chat"):
            self.after(chat, kind="member", id=members["Peer"]["id"], on=["done"])
        with self.assertRaisesRegex(ValueError, "Choose when it goes"):
            self.after(chat, kind="member", id=members["Lead"]["id"], on=["sometime"])

    def test_task_wait_goes_when_the_task_reaches_a_chosen_status(self):
        chat = self.create("team")
        self.team(chat, "Lead")
        row = self.task(chat, "Fix the build")
        identifier = self.after(chat, "Ship it", kind="task", id=row["id"], on=["completed", "blocked"])
        self.assertEqual(self.published(chat)["scheduled"][0]["after"]["label"], "When \u201cFix the build\u201d is blocked or completed")
        self.set_task(chat, row, "in_progress")
        self.assertIn(chat, self.host.scheduler.watching, "a task change asks for a check")
        self.host.scheduler.deliver()
        self.assertEqual([item["id"] for item in self.bank(chat)], [identifier])
        self.pending_children.append([response("Shipping")])
        self.set_task(chat, row, "completed")
        self.host.scheduler.deliver()
        service = self.host.session(chat)
        self.wait(lambda: not service.busy and self.users(service))
        self.assertEqual(self.users(service)[-1]["text"], "Ship it")
        self.assertNotIn("scheduled", service.chat)
        with self.assertRaisesRegex(ValueError, "already completed"):
            self.after(chat, kind="task", id=row["id"], on=["completed"])

    def test_change_switches_between_a_time_and_a_condition_and_survives_restart(self):
        chat = self.create("team")
        self.team(chat, "Lead")
        row = self.task(chat, "Write docs")
        identifier = self.schedule(chat, "Timed", due=600)
        self.host.handle({"command": "schedule_edit", "chat": chat, "id": chat, "scheduled": identifier,
                          "after": {"kind": "task", "id": row["id"], "on": ["completed"]}})
        self.assertEqual(self.bank(chat)[0]["after"]["kind"], "task")
        self.assertIsNone(self.host.headers[chat]["scheduledNext"])
        with self.store.path(chat).open() as stream:
            first_line = json.loads(stream.readline())["value"]
        self.assertEqual((first_line["scheduledCount"], first_line["scheduledAfter"]), (1, 1))
        self.host.shutdown()
        self.host = self.start()
        self.assertEqual(self.host.headers[chat]["scheduledAfter"], 1)
        self.host.dispatch_event = lambda callback: True
        self.host.scheduler.start()
        self.assertEqual(self.host.scheduler.watching, {chat}, "a saved condition is checked at start")
        self.host.scheduler.stop()
        self.host.scheduler.deliver()
        self.assertEqual(self.bank(chat)[0]["state"], "scheduled")
        self.host.handle({"command": "schedule_edit", "chat": chat, "id": chat, "scheduled": identifier, "due": self.now + 60})
        self.assertNotIn("after", self.bank(chat)[0])
        self.assertEqual(self.host.headers[chat]["scheduledNext"], self.now + 60)
        self.assertNotIn("scheduledAfter", self.host.headers[chat])

    def test_phone_sees_what_a_message_waits_on(self):
        chat = self.create("team")
        self.team(chat, "Lead")
        row = self.task(chat, "Review")
        self.after(chat, "Then this", kind="task", id=row["id"], on=["completed"])
        projected = project_event(self.published(chat))
        self.assertEqual(projected["value"][0]["after"], {"kind": "task", "label": "When \u201cReview\u201d is completed"})


class AttachmentTests(Fixture):
    def test_originals_are_copied_at_schedule_time_and_delivered_under_their_names(self):
        chat = self.create()
        notes, image, pdf = self.root / "notes.md", self.root / "photo.png", self.root / "paper.pdf"
        notes.write_text("Banked notes"); image.write_bytes(PNG); pdf.write_bytes(b"%PDF-1.7 binary")
        self.schedule(chat, "", due=60, attachments=[{"path": str(notes)}, {"path": str(image)},
                                                    {"path": str(pdf), "extractedText": "Paper text"}])
        item = self.bank(chat)[0]
        self.assertEqual([row["name"] for row in item["attachments"]], ["notes.md", "photo.png", "paper.pdf"])
        self.assertEqual(item["attachments"][2]["extractedText"], "Paper text")
        public = self.published(chat)["scheduled"][0]["attachments"]
        self.assertEqual(set(public[2]), {"id", "name", "path", "kind", "size"})
        for path in (notes, image, pdf): path.unlink()  # The originals may be gone by the due time.
        service = self.respond(chat, [response("Read them")])
        self.advance(60)
        self.wait(lambda: not service.busy)
        sent = self.users(service)[0]
        self.assertEqual([row["name"] for row in sent["attachments"]], ["notes.md", "photo.png", "paper.pdf"])
        self.assertTrue(all(Path(row["path"]).parent == self.store.root / chat / "attachments" for row in sent["attachments"]))
        content = json.dumps(service.transport.client.requests[0]["messages"][-1])
        for needle in ("Banked notes", "Paper text", "Attachment: photo.png", "Please review the attached files."):
            self.assertIn(needle, content)
        self.assertFalse((self.store.root / chat / "scheduled").exists() and any((self.store.root / chat / "scheduled").iterdir()))

    def test_text_only_model_refuses_an_image_like_send(self):
        chat = self.create()
        self.host.models[0]["vision"] = False
        image = self.root / "photo.png"; image.write_bytes(PNG)
        with self.assertRaisesRegex(ValueError, "does not accept images"):
            self.schedule(chat, "Look", attachments=[{"path": str(image)}])
        self.assertFalse(any((self.store.root / chat).rglob("photo.png")))


class PublicationTests(Fixture):
    def test_sidebar_reads_and_updates_a_saved_chat_without_selecting_it(self):
        saved = self.create("saved")
        second = self.schedule(saved, "Second", due=120)
        first = self.schedule(saved, "First", due=60)
        foreground = self.create("foreground")
        self.assertNotIn(saved, self.host.sessions)
        self.events.clear()

        self.host.handle({"command": "schedule_list", "chat": saved, "request": "sidebar"})
        self.assertEqual([event["event"] for event in self.events], ["scheduled"])
        event = self.published(saved)
        self.assertEqual(event["request"], "sidebar")
        self.assertEqual([item["id"] for item in event["scheduled"]], [first, second])
        self.assertEqual(self.host.view_id, foreground)
        self.assertEqual(self.host.watched_chats(), set())

        self.host.handle({"command": "schedule_cancel", "chat": saved, "scheduled": first})
        self.assertEqual([item["id"] for item in self.published(saved)["scheduled"]], [second])
        self.assertEqual(self.host.view_id, foreground)

    def test_first_pictures_and_chat_rows_carry_the_bank(self):
        chat = self.create()
        self.events.clear()
        self.host.handle({"command": "subscribe", "client": "desktop", "chats": [chat]})
        self.assertEqual(self.published(chat)["scheduled"], [], "an empty list replaces any older one")
        due = self.now + 90
        self.schedule(chat, "Later", due=90)
        rows = next(event for event in reversed(self.events) if event["event"] == "chats")["chats"]
        row = next(row for row in rows if row["id"] == chat)
        self.assertEqual((row["scheduledCount"], row["scheduledNext"]), (1, due))
        for command in ({"command": "select", "id": chat}, {"command": "subscribe", "client": "desktop", "chats": [chat]},
                        {"command": "remote_inspect", "chat": chat}):
            self.events.clear()
            self.host.handle(command)
            self.assertEqual([item["text"] for item in self.published(chat)["scheduled"]], ["Later"])
        self.events.clear()
        self.host.welcome()
        self.assertEqual(len(self.published(chat)["scheduled"]), 1)
        item = self.published(chat)["scheduled"][0]
        self.assertEqual(set(item), {"id", "text", "attachments", "mentions", "due", "created", "state", "reason"})
        self.assertEqual((item["due"], item["created"], item["state"], item["reason"]), (due, self.now, "scheduled", ""))

    def test_scheduler_thread_hands_delivery_to_the_serial_owner(self):
        owner = CommandOwner()
        host = self.start(dispatch=owner.dispatch, dispatch_event=owner.dispatch_event)
        self.host = host
        chat = self.create()
        self.schedule(chat, "From the owner", due=60)
        delivered, threads = threading.Event(), {}
        emit = host._emit
        def watch(event):
            emit(event)
            if event.get("event") == "scheduled" and event["chat"] == chat and not event["scheduled"]:
                threads["delivery"] = threading.current_thread().name
                delivered.set()
        host._emit = watch
        self.respond(chat, [response()])
        serving = threading.Thread(target=owner.run, args=(host,), name="test-owner", daemon=True)
        serving.start()
        self.addCleanup(owner.stop)
        host.scheduler.start()
        self.assertFalse(delivered.wait(.05), "nothing is due yet")
        self.now += 60
        host.scheduler.changed()
        self.assertTrue(delivered.wait(3))
        self.assertEqual(threads["delivery"], "test-owner")
        service = host.sessions[chat]
        self.wait(lambda: not service.busy)
        self.assertEqual(self.users(service)[0]["scheduledFor"], self.now)


class CompanionTests(Fixture):
    def setUp(self):
        super().setUp()
        self.chat = self.create()
        self.mac = MacBridge(self.host.handle, "schedule", auto_accept=True)
        def emit(event):
            self.events.append(event)
            self.mac.publish(event)
        self.host._emit = emit
        self.phone = PhoneClient("schedule")
        self.phone.start(); exchange(self.mac, self.phone)
        self.phone.select(self.chat, "select"); exchange(self.mac, self.phone)

    def control(self, action, arguments, request):
        self.phone._send("chat.control", {"requestId": request, "chat": self.chat, "action": action, "arguments": arguments})
        exchange(self.mac, self.phone)
        return self.phone.acks[request]

    def upload(self, data, name="notes.txt", token="ab" * 16):
        args = {"upload": token, "name": name, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
        self.assertTrue(self.control("remote_upload_begin", args, "begin")["ok"])
        for offset in range(0, len(data), CHUNK):
            chunk = base64.b64encode(data[offset:offset + CHUNK]).decode()
            self.assertTrue(self.control("remote_upload_chunk", {"upload": token, "offset": offset, "data": chunk}, f"chunk-{offset}")["ok"])
        self.assertTrue(self.control("remote_upload_finish", {"upload": token}, "finish")["ok"])
        return token

    def test_phone_schedules_changes_sends_and_cancels_through_the_panel(self):
        self.assertGreaterEqual(self.mac.view["controls"]["extensionVersion"], 6)
        self.assertEqual(self.mac.view["controls"]["scheduled"], [], "the panel exists, empty, once a chat is selected")
        token = self.upload(b"Phone notes")
        ack = self.control("remote_schedule", {"text": "From the phone", "uploads": [token], "due": self.now + 300}, "bank")
        self.assertTrue(ack["ok"], ack)
        identifier = ack["result"]["scheduled"]
        self.assertFalse(self.host.remote_files.rows, "the staged upload was copied and dropped")
        panel = self.mac.view["controls"]["scheduled"]
        self.assertEqual([(item["id"], item["text"], item["truncated"]) for item in panel], [(identifier, "From the phone", False)])
        self.assertEqual(panel[0]["attachments"][0]["name"], "notes.txt")
        self.assertNotIn("path", panel[0]["attachments"][0])
        self.assertNotIn(str(self.root), json.dumps(panel))
        row = next(row for row in self.mac.view["chats"] if row["id"] == self.chat)
        self.assertEqual((row["scheduledCount"], row["scheduledNext"]), (1, self.now + 300))
        header = self.host.headers[self.chat]["updated"]
        self.assertEqual(row["updated"], int(datetime.fromisoformat(header).timestamp()), "last activity, in seconds")
        self.assertTrue(self.control("schedule_edit", {"scheduled": identifier, "due": self.now + 600}, "edit")["ok"])
        self.assertEqual(self.mac.view["controls"]["scheduled"][0]["due"], self.now + 600)
        self.assertFalse(self.control("schedule_edit", {"scheduled": identifier, "due": self.now - 1}, "past")["ok"])
        service = self.respond(self.chat, [response("Sent from the phone")])
        self.assertTrue(self.control("schedule_send", {"scheduled": identifier}, "now")["ok"])
        self.wait(lambda: not service.busy)
        self.assertEqual(self.mac.view["controls"]["scheduled"], [])
        sent = self.users(service)[0]
        self.assertEqual(sent["attachments"][0]["name"], "notes.txt")
        self.assertEqual(Path(sent["attachments"][0]["path"]).read_bytes(), b"Phone notes")
        other = self.control("remote_schedule", {"text": "Cancel me", "due": self.now + 60}, "bank-2")["result"]["scheduled"]
        self.assertTrue(self.control("schedule_cancel", {"scheduled": other}, "cancel")["ok"])
        self.assertEqual(self.mac.view["controls"]["scheduled"], [])
        self.assertNotIn("scheduledCount", next(row for row in self.mac.view["chats"] if row["id"] == self.chat))

    def test_controls_check_shapes_before_the_host(self):
        for action, arguments in (("schedule_cancel", {"scheduled": "../x"}), ("schedule_send", {}),
                                  ("schedule_edit", {"scheduled": "ab" * 16, "mentions": [{"id": "x"}]}),
                                  ("remote_schedule", {"text": "x", "due": 1, "steer": True}),
                                  ("remote_schedule", {"text": "x", "due": 1, "uploads": ["nope"]})):
            with self.subTest(action=action), self.assertRaises(ValueError):
                control({"action": action, "chat": self.chat, "arguments": arguments}, "request")
        chips = [{"id": "s", "name": "Sol", "route": "codex/x", "start": 0.0, "length": 4}]
        edited = control({"action": "schedule_edit", "chat": self.chat, "arguments": {"scheduled": "ab" * 16, "text": "@Sol", "mentions": chips}}, "r")
        self.assertIs(type(edited["mentions"][0]["start"]), int)

    def test_panel_keeps_every_message_within_its_frame_and_marks_cut_text(self):
        long = "😀" * 100_000
        items = [{"id": f"{i:032x}", "text": long, "due": 1.0 + i, "created": 1.0, "state": "scheduled", "reason": "",
                  "mentions": [], "attachments": [{"id": "f", "name": "n" * 240, "path": "/private/x", "kind": "file", "size": 1}] * 8}
                 for i in range(20)]
        projected = project_event({"event": "scheduled", "chat": self.chat, "scheduled": items})
        self.assertEqual(projected["panel"], "scheduled")
        self.assertEqual([item["id"] for item in projected["value"]], [item["id"] for item in items])
        self.assertTrue(all(item["truncated"] and item["state"] == "scheduled" for item in projected["value"]))
        self.assertLess(len(json.dumps(projected, ensure_ascii=False).encode()), 18000)
        self.assertNotIn("/private/x", json.dumps(projected))

    def test_older_wire_shapes_are_unchanged_without_a_bank(self):
        row = {"id": self.chat, "title": "Chat", "busy": False, "updated": "2026-12-01T18:00:00.250000+00:00"}
        projected = project_event({"event": "chats", "chats": [row, {**row, "updated": "not a time"}]})["chats"]
        self.assertNotIn("scheduledCount", projected[0])
        self.assertEqual(projected[0]["updated"], 1796148000)
        self.assertNotIn("updated", projected[1])
        plain = project_event({"event": "entry", "chat": self.chat, "entry": {"id": "e", "kind": "user", "text": "Hi"}})
        self.assertNotIn("scheduledFor", plain["entry"])
        stamped = project_event({"event": "entry", "chat": self.chat, "entry": {"id": "e", "kind": "user", "text": "Hi",
                                                                               "time": 200.5, "scheduledFor": 180.0}})
        self.assertEqual((stamped["entry"]["time"], stamped["entry"]["scheduledFor"]), (200.5, 180.0))


if __name__ == "__main__":
    unittest.main()
