"""The chat list's order: the user's last message, never a reply's or a helper's save."""
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import tempfile
import threading
import time
import unittest

from chat_remote import project_event
from chat_runtime import ChatStore, entry
from chat_sessions import ChatHost, last_user_message
from test_chat_runtime import FakeTransport, response


class ChatListOrderTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.store = ChatStore(self.root, lock=False)
        self.events = []
        self.host = self.start()

    def start(self):
        def client():
            transport = FakeTransport([])
            transport.root = self.root
            return transport
        host = ChatHost(self.store, FakeTransport([]), self.events.append, child_factory=client)
        host.models = FakeTransport([]).catalogue()
        self.addCleanup(host.shutdown)
        return host

    def create(self, folder):
        workspace = self.root / folder
        workspace.mkdir(parents=True, exist_ok=True)
        self.host.handle({"command": "create", "choice": self.host.models[0]["id"], "workspace": str(workspace)})
        time.sleep(.002)
        return self.host.view_id

    def send(self, identifier, replies, text="Work"):
        service = self.host.session(identifier)
        service.transport.client.responses = list(replies)
        self.host.handle({"command": "send", "chat": identifier, "id": identifier, "request": "request-" + uuid(), "text": text})
        return service

    def wait(self, predicate):
        deadline = time.monotonic() + 4
        while not predicate() and time.monotonic() < deadline: time.sleep(.005)
        self.assertTrue(predicate())

    def blocked(self):
        started, release = threading.Event(), threading.Event()
        def run(payload, cancel, delta):
            started.set()
            deadline = time.monotonic() + 5
            while not release.wait(.005):
                if cancel.is_set(): raise InterruptedError("Stopped")
                if time.monotonic() > deadline: raise RuntimeError("fixture timed out")
            return response("Late reply")
        return run, started, release

    def order(self):
        return [row["id"] for row in self.host.session_store.headers()]

    def header(self, identifier):
        return next(row for row in self.host.session_store.headers() if row["id"] == identifier)

    def finished(self, identifier, replies, text="Work"):
        service = self.send(identifier, replies, text)
        self.wait(lambda: not service.busy)
        time.sleep(.002)
        return service

    def test_a_reply_that_lands_later_does_not_move_its_chat(self):
        first, second = self.create("a"), self.create("b")
        run, started, release = self.blocked()
        service = self.send(first, [run])
        self.assertTrue(started.wait(2))
        time.sleep(.002)
        self.finished(second, [response("Quick")])
        self.assertEqual(self.order(), [second, first])
        release.set()
        self.wait(lambda: not service.busy)
        # The old key, `updated`, now puts the first chat on top.
        self.assertGreater(self.header(first)["updated"], self.header(second)["updated"])
        self.assertEqual(self.order(), [second, first])
        self.host.publish_summaries()
        listed = [event for event in self.events if event.get("event") == "chats"][-1]["chats"]
        self.assertEqual([row["id"] for row in listed], [second, first])

    def test_helper_and_team_member_events_do_not_move_a_chat(self):
        first, second = self.create("a"), self.create("b")
        self.finished(first, [response("One")])
        self.finished(second, [response("Two")])
        before = self.header(first)["lastUserMessage"]
        service = self.host.session(first)
        for row in (entry("assistant", "Member reply", "openai", memberID="m1", memberName="Sol", contributionID="c1"),
                    entry("tool", "", "openai", tool="read_file", summary="Read", agentID="helper-1"),
                    entry("assistant", "Helper finished", "openai", agentID="helper-1"),
                    entry("notice", "Team member stopped")):
            service.add(row)
            with service._mutex: service.save()
            time.sleep(.002)
        self.assertGreater(self.header(first)["updated"], self.header(second)["updated"])
        self.assertEqual(self.header(first)["lastUserMessage"], before)
        self.assertEqual(self.order(), [second, first])
        self.assertEqual(self.store.load(first)["lastUserMessage"], before)

    def test_a_new_message_moves_its_chat_to_the_top(self):
        first, second = self.create("a"), self.create("b")
        self.finished(first, [response("One")])
        self.finished(second, [response("Two")])
        self.assertEqual(self.order(), [second, first])
        self.finished(first, [response("Again")], text="Another question")
        self.assertEqual(self.order(), [first, second])

    def test_a_steer_mid_turn_moves_its_chat_to_the_top(self):
        first, second = self.create("a"), self.create("b")
        run, started, release = self.blocked()
        service = self.send(first, [run, response("Steered")])
        self.assertTrue(started.wait(2))
        time.sleep(.002)
        self.finished(second, [response("Two")])
        self.assertEqual(self.order(), [second, first])
        self.host.handle({"command": "steer", "chat": first, "id": first, "request": "steer-" + uuid(), "text": "Also check the tests"})
        self.assertTrue(service.busy)
        self.assertEqual(self.order(), [first, second])
        release.set()
        self.wait(lambda: not service.busy)
        self.assertEqual(self.order(), [first, second])

    def test_chats_saved_before_the_field_keep_their_places(self):
        oldest, middle, newest = self.create("a"), self.create("b"), self.create("c")
        for identifier in (oldest, middle, newest):
            self.finished(identifier, [response("Reply")])
        self.host.shutdown()
        # As an earlier build saved them: no lastUserMessage, and `updated`
        # later than the user's last message (a reply came after it).
        now = datetime.now(timezone.utc)
        stamps = {oldest: now - timedelta(hours=3), middle: now - timedelta(hours=2), newest: now - timedelta(hours=1)}
        for identifier, stamp in stamps.items():
            path = self.store.path(identifier)
            rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
            rows[0]["value"].pop("lastUserMessage")
            rows[0]["value"]["updated"] = stamp.isoformat()
            for row in rows:
                if row["type"] == "entry":
                    row["value"]["time"] = (stamp - timedelta(minutes=10)).timestamp()
            path.write_text("".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows), encoding="utf-8")
        self.host = self.start()
        self.assertEqual(self.order(), [newest, middle, oldest])
        self.assertEqual(self.header(oldest)["lastUserMessage"], stamps[oldest].isoformat())
        # Opening an old chat, and a save from its reply or helper, keep its place:
        # it is not dropped to its last user entry (ten minutes earlier) nor raised by the save.
        self.host.handle({"command": "select", "id": oldest})
        service = self.host.session(oldest)
        service.add(entry("assistant", "Background helper finished", "openai", agentID="helper-1"))
        with service._mutex: service.save()
        self.assertEqual(self.order(), [newest, middle, oldest])
        self.assertEqual(self.store.load(oldest)["lastUserMessage"], stamps[oldest].isoformat())
        # Its next message moves it up like any other chat's.
        self.finished(oldest, [response("Back again")])
        self.assertEqual(self.order(), [oldest, newest, middle])

    def test_last_user_message_follows_only_user_entries_and_never_goes_back(self):
        user = entry("user", "Hello")
        later = {**entry("assistant", "Reply"), "time": user["time"] + 60}
        chat = {"updated": "2020-01-01T00:00:00+00:00", "entries": [user, later]}
        mark = datetime.fromtimestamp(user["time"], timezone.utc).isoformat()
        self.assertEqual(last_user_message(chat), mark)
        self.assertEqual(last_user_message({**chat, "lastUserMessage": "2999-01-01T00:00:00+00:00"}), "2999-01-01T00:00:00+00:00")
        self.assertEqual(last_user_message(chat, previous="2999-01-01T00:00:00+00:00"), "2999-01-01T00:00:00+00:00")
        self.assertEqual(last_user_message({"updated": "2020-01-01T00:00:00+00:00", "entries": [later]}), "2020-01-01T00:00:00+00:00")

    def test_the_remote_list_carries_the_order_key(self):
        stamp = datetime(2026, 12, 16, 9, 30, tzinfo=timezone.utc)
        rows = project_event({"event": "chats", "chats": [
            {"id": "a", "title": "A", "updated": (stamp + timedelta(minutes=5)).isoformat(), "lastUserMessage": stamp.isoformat()},
            {"id": "b", "title": "B", "updated": stamp.isoformat()}]})["chats"]
        self.assertEqual(rows[0]["lastUserMessage"], int(stamp.timestamp()))
        self.assertEqual(rows[0]["updated"], int(stamp.timestamp()) + 300)
        self.assertNotIn("lastUserMessage", rows[1])


def uuid():
    import uuid as module
    return module.uuid4().hex


if __name__ == "__main__":
    unittest.main()
