"""The Tasks board: Inbox, board Teams, the feeder, the archive and per-chat folders.

Every Team here is a real Code chat with a roster, run by the Host with
scripted model replies. The Host has no serial owner in these tests, so the
feeder's wake-ups are no-ops; a command that feeds (give, create with a Team,
board_add, board_limit) runs its pass at once, and the tests call `feed()`
where a turn ending would have woken it.
"""
import copy
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest import mock

import chat_tasks
import chat_todos
from chat_runtime import ChatService, ChatStore, extra_roots
from chat_sessions import ChatHost
from test_chat_attachments import PNG
from test_chat_runtime import FakeTransport, response


class Replies:
    """Every model request in the Host: the test's current reply function."""
    def __init__(self, test):
        self.test, self.rows = test, FakeTransport([]).rows
        self.root = test.root

    def catalogue(self):
        return copy.deepcopy(self.rows)

    def cancel(self):
        pass

    def stream(self, payload, cancel, delta):
        self.test.requests.append(copy.deepcopy(payload))
        return self.test.reply(payload, cancel, delta)


class Fixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.store = ChatStore(self.root, lock=False)
        self.events, self.requests = [], []
        self.reply = lambda payload, cancel, delta: response("Done")
        self.host = self.start()

    def start(self, **options):
        host = ChatHost(self.store, Replies(self), self.events.append, child_factory=lambda: Replies(self), **options)
        host.models = Replies(self).catalogue()
        self.addCleanup(host.shutdown)
        return host

    def folder(self, name):
        path = self.root / "work" / name
        path.mkdir(parents=True, exist_ok=True)
        return str(path)

    def file(self, name, data):
        path = self.root / "originals" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return str(path)

    def run_command(self, **command):
        return self.host.handle(command)

    def refuse(self, text, **command):
        command.setdefault("request", "req-" + command["command"])
        with self.assertRaises(ValueError) as caught:
            self.host.handle(command)
        self.assertEqual(str(caught.exception), text)
        # The worker answers a refusal through ChatHost.reject.
        self.host.reject(command, caught.exception)
        event = self.board()
        self.assertEqual(event["notice"], text)
        self.assertEqual(event["request"], command["request"])
        return event

    def board(self):
        return next(event for event in reversed(self.events) if event["event"] == "tasks_board")

    def fresh(self):
        self.host.handle({"command": "tasks_subscribe"})
        return self.board()

    def team_view(self, chat):
        return next(team for team in self.fresh()["teams"] if team["chat"] == chat)

    def specs(self, *names):
        return [{"choice": self.host.models[index % 2]["id"], "name": name} for index, name in enumerate(names)]

    def team(self, name="Crew", members=("Sol",), folders=None):
        result = self.host.handle({"command": "team_create", "request": "new-" + name, "name": name,
                                   "folders": folders or [self.folder(name)], "approvalMode": "manual",
                                   "members": self.specs(*members), "execution": {"mode": "contribution"}})
        return result["created"]

    def service(self, chat):
        return self.host.session(chat)

    def members(self, chat):
        return self.service(chat).chat["team"]["members"]

    def rows(self, chat):
        return self.service(chat).chat.get("teamTasks", [])

    def users(self, chat):
        return [row for row in self.service(chat).chat["entries"] if row["kind"] == "user"]

    def wait(self, predicate, seconds=6):
        deadline = time.monotonic() + seconds
        while not predicate() and time.monotonic() < deadline: time.sleep(.005)
        self.assertTrue(predicate())

    def idle(self, chat):
        service = self.service(chat)
        self.wait(lambda: not self.host.active(service) and not (service.thread and service.thread.is_alive()))

    def hold(self):
        """The next model request blocks until released; later ones answer at once."""
        started, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def blocking(payload, cancel, delta):
            started.set()
            self.reply = lambda payload, cancel, delta: response("Done")
            while not release.wait(.005):
                if cancel.is_set(): raise InterruptedError("Stopped")
            return response("Done")
        self.reply = blocking
        return started, release

    def busy(self, chat, text="Work on it"):
        started, release = self.hold()
        self.host.handle({"command": "send", "chat": chat, "id": chat, "request": "typed-" + chat, "text": text})
        self.assertTrue(started.wait(5))
        return release

    def create(self, title, **fields):
        return self.host.handle({"command": "task_create", "request": "c-" + title, "title": title, **fields})["created"]


class InboxTests(Fixture):
    def test_inbox_round_trip_survives_a_restart(self):
        first = self.create("Fix the seam", detail="A thin line shows.", workspace=self.folder("game"),
                            references=[{"url": "https://example.com/bug/1"}])
        second = self.create("Second task")
        event = self.board()
        self.assertEqual(event["request"], "c-Second task")
        self.assertEqual(event["created"], second)
        self.assertEqual([task["id"] for task in event["inbox"]], [second, first], "newest first")
        task = event["inbox"][1]
        self.assertEqual(set(task), {"id", "title", "detail", "workspace", "references", "created", "updated", "place"})
        self.assertEqual(task["detail"], "A thin line shows.")
        self.assertEqual(task["references"][0]["kind"], "link")
        self.assertEqual(task["references"][0]["name"], "example.com")
        self.assertEqual(task["references"][0]["url"], "https://example.com/bug/1")
        self.assertRegex(task["id"], r"\A[0-9a-f]{32}\Z")
        link = task["references"][0]["id"]
        self.host.handle({"command": "task_update", "task": first, "expectedUpdated": task["updated"],
                          "title": "Fix the sky seam", "references": [{"id": link}, {"url": "http://x.test/a", "name": "Spec"}]})
        updated = next(item for item in self.board()["inbox"] if item["id"] == first)
        self.assertEqual(updated["title"], "Fix the sky seam")
        self.assertEqual([ref["name"] for ref in updated["references"]], ["example.com", "Spec"])
        self.refuse(chat_tasks.CHANGED, command="task_update", task=first, expectedUpdated=task["updated"], title="Again")
        saved = json.loads((self.root / "chats" / "tasks.json").read_text())
        self.assertEqual(saved["version"], 1)
        self.assertIsNone(saved["limit"])
        self.host.shutdown()
        again = self.start()
        again.handle({"command": "tasks_subscribe"})
        self.assertEqual([task["title"] for task in self.board()["inbox"]], ["Second task", "Fix the sky seam"])

    def test_every_inbox_bound_is_refused_with_its_text(self):
        self.refuse(chat_tasks.TITLE, command="task_create", title="  ")
        self.refuse(chat_tasks.TITLE, command="task_create", title="x" * 201)
        self.refuse(chat_tasks.DETAIL, command="task_create", title="T", detail="x" * 8001)
        self.refuse(chat_tasks.COUNT, command="task_create", title="T",
                    references=[{"url": f"https://a.test/{index}"} for index in range(9)])
        small = [{"path": self.file(f"f{index}.txt", b"note")} for index in range(9)]
        self.refuse(chat_tasks.COUNT, command="task_create", title="T", references=small)
        self.refuse(chat_tasks.SIZE, command="task_create", title="T",
                    references=[{"path": self.file("big.txt", b"a" * (8 * 1024 * 1024 + 1))}])
        seven = b"a" * (7 * 1024 * 1024)
        self.refuse(chat_tasks.SIZE, command="task_create", title="T",
                    references=[{"path": self.file(f"s{index}.txt", seven)} for index in range(3)])
        self.refuse(chat_tasks.LINK, command="task_create", title="T", references=[{"url": "ftp://a.test/x"}])
        self.refuse(chat_tasks.LINK, command="task_create", title="T", references=[{"url": "javascript:alert(1)"}])
        self.refuse(chat_tasks.FILE, command="task_create", title="T", references=[{"path": str(self.root / "missing.txt")}])
        self.refuse(chat_tasks.TEAM, command="task_create", title="T", team="0" * 32)
        self.assertEqual(self.fresh()["inbox"], [], "nothing was kept")
        self.assertFalse((self.root / "chats" / "tasks").exists() and any((self.root / "chats" / "tasks").iterdir()))
        with self.host.board.lock:
            self.host.board.inbox = [{"id": f"{index:032x}", "title": "t", "detail": "", "workspace": None, "references": [],
                                      "created": "2026", "updated": "2026"} for index in range(200)]
        self.refuse(chat_tasks.INBOX_FULL, command="task_create", title="One more")
        self.refuse(chat_tasks.NOT_IN_INBOX, command="task_give", task="f" * 32, team="0" * 32)
        self.refuse(chat_tasks.GONE, command="task_delete", task="f" * 32)
        self.refuse(chat_tasks.LIMIT, command="board_limit", limit=0)
        self.refuse(chat_tasks.LIMIT, command="board_limit", limit=17)
        self.refuse(chat_tasks.LIMIT, command="board_limit", limit=True)
        self.refuse(chat_tasks.CHAT, command="board_add", chat="0" * 32)
        self.refuse(chat_tasks.NAME, command="team_create", name=" ", folders=[self.folder("a")], approvalMode="manual",
                    members=self.specs("Sol"))
        self.refuse(chat_tasks.NAME, command="team_create", name="n" * 121, folders=[self.folder("a")], approvalMode="manual",
                    members=self.specs("Sol"))
        self.refuse(chat_tasks.FOLDERS, command="team_create", name="N", folders=[str(self.root / "nowhere")],
                    approvalMode="manual", members=self.specs("Sol"))
        self.refuse(chat_tasks.FOLDERS, command="team_create", name="N", folders=["relative"], approvalMode="manual",
                    members=self.specs("Sol"))
        self.refuse(chat_tasks.FOLDERS, command="team_create", name="N", folders=[], approvalMode="manual",
                    members=self.specs("Sol"))
        self.refuse(chat_tasks.MODE, command="team_create", name="N", folders=[self.folder("a")], approvalMode="auto",
                    members=self.specs("Sol"))
        self.refuse(chat_tasks.TEAM, command="task_send_now", team="0" * 32)
        self.refuse(chat_tasks.TEAM, command="team_folders", chat="0" * 32, folders=[])

    def test_team_refusals_use_their_texts(self):
        chat = self.team()
        release = self.busy(chat)
        self.refuse(chat_tasks.STOP_FOLDERS, command="team_folders", chat=chat, folders=[self.folder("other")])
        release.set(); self.idle(chat)
        task = self.create("Repeat me")
        self.refuse(chat_tasks.MEMBER, command="task_give", task=task, team=chat, owner="nobody")
        self.refuse(chat_tasks.MEMBER, command="task_create", title="T", team=chat, owner="nobody")
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "title": "Repeat me"})
        self.refuse(chat_tasks.EXISTS, command="task_give", task=task, team=chat)
        self.assertIn(task, [item["id"] for item in self.board()["inbox"]], "a refused give leaves the task in the Inbox")
        service = self.service(chat)
        with service._mutex:
            service.chat["teamTasks"] = [{"id": f"r{index}", "title": f"Row {index}", "owner": "", "status": "pending"}
                                         for index in range(100)]
            service.save()
        self.refuse(chat_tasks.FULL, command="task_give", task=task, team=chat)
        with service._mutex:
            service.chat.pop("teamTasks"); service.save()
        self.refuse(chat_tasks.NOTHING, command="task_send_now", team=chat)
        self.host.handle({"command": "task_give", "task": task, "team": chat})
        self.idle(chat)
        sent = self.rows(chat)[-1]
        self.assertEqual(sent["delivery"]["state"], "sent")
        self.refuse(chat_tasks.TAKE_BACK, command="task_take_back", team=chat, task=sent["id"])
        self.refuse(chat_tasks.SENT_DELETE, command="task_delete", team=chat, task=sent["id"])
        self.refuse(chat_tasks.SENT_EDIT, command="task_update", team=chat, task=sent["id"],
                    expectedUpdated=sent["updated"], title="New")
        self.refuse(chat_tasks.GONE, command="task_delete", team=chat, task="missing")
        self.refuse(chat_tasks.TAKE_BACK, command="task_take_back", team=chat, task="missing")

    def test_files_are_copied_in_moved_on_give_and_back_and_removed_on_delete(self):
        image = self.file("shot.png", PNG)
        note = self.file("notes.txt", b"plain notes")
        task = self.create("With files", references=[{"path": image}, {"path": note}, {"url": "https://a.test/x"}])
        refs = next(item for item in self.board()["inbox"] if item["id"] == task)["references"]
        self.assertEqual([(ref["kind"], ref["name"]) for ref in refs], [("image", "shot.png"), ("file", "notes.txt"), ("link", "a.test")])
        inbox = self.root / "chats" / "tasks" / task
        for ref in refs[:2]:
            path = Path(ref["path"])
            self.assertTrue(path.is_file())
            self.assertEqual(path.parent.parent, inbox)
            self.assertEqual(path.name, ref["name"], "kept under its own name")
            self.assertEqual(ref["size"], path.stat().st_size)
        self.assertEqual(Path(refs[1]["path"]).read_bytes(), b"plain notes")
        self.assertTrue(Path(image).is_file() and Path(note).is_file(), "originals are untouched")
        self.assertFalse((inbox / "attachments").exists())
        chat = self.team()
        release = self.busy(chat)
        self.host.handle({"command": "task_give", "task": task, "team": chat})
        row = self.rows(chat)[-1]
        target = self.root / "chats" / chat / "tasks" / task
        self.assertFalse(inbox.exists())
        self.assertTrue(all(Path(ref["path"]).is_file() and Path(ref["path"]).parent.parent == target
                            for ref in row["references"] if ref["kind"] != "link"))
        self.host.handle({"command": "task_take_back", "team": chat, "task": task})
        self.assertNotIn(task, [item["id"] for item in self.rows(chat)])
        back = next(item for item in self.board()["inbox"] if item["id"] == task)
        self.assertEqual(back["workspace"], self.service(chat).chat["workspace"])
        self.assertFalse(target.exists())
        self.assertTrue(all(Path(ref["path"]).is_file() for ref in back["references"] if ref["kind"] != "link"))
        # Edit the Inbox copy: drop the note, keep the image.
        self.host.handle({"command": "task_update", "task": task, "expectedUpdated": back["updated"],
                          "references": [{"id": back["references"][0]["id"]}]})
        self.assertFalse(Path(back["references"][1]["path"]).exists())
        self.assertTrue(Path(back["references"][0]["path"]).exists())
        self.host.handle({"command": "task_give", "task": task, "team": chat})
        self.host.handle({"command": "task_delete", "team": chat, "task": task})
        self.assertFalse(target.exists())
        self.assertNotIn(task, [item["id"] for item in self.rows(chat)])
        other = self.create("Delete me", references=[{"path": note}])
        self.host.handle({"command": "task_delete", "task": other})
        self.assertFalse((self.root / "chats" / "tasks" / other).exists())
        release.set(); self.idle(chat)


class WorktreeTests(Fixture):
    @staticmethod
    def git(workspace, *args):
        return subprocess.check_output(["git", "-C", str(workspace), *args], text=True).strip()

    def repo(self):
        workspace = Path(self.folder("repo"))
        self.git(workspace, "init", "-b", "main")
        self.git(workspace, "config", "user.email", "test@example.com")
        self.git(workspace, "config", "user.name", "Tests")
        self.git(workspace, "config", "commit.gpgsign", "false")
        (workspace / "code").write_text("base\n")
        self.git(workspace, "add", "code")
        self.git(workspace, "commit", "-m", "Base")
        self.git(workspace, "branch", "release")
        (workspace / "code").write_text("main\n")
        self.git(workspace, "commit", "-am", "Main")
        return workspace

    def launch(self, task, workspace, **overrides):
        row = next(item for item in self.board()["inbox"] if item["id"] == task)
        return {"command": "task_run_worktree", "task": task, "expectedUpdated": row["updated"],
                "workspace": str(workspace), "baseBranch": "release", "approvalMode": "manual",
                "members": self.specs("Sol"), **overrides}

    def test_two_tickets_run_in_separate_worktrees_at_the_selected_base(self):
        workspace = self.repo()
        (workspace / "code").write_text("uncommitted\n")
        first = self.create("Fix tests", workspace=str(workspace))
        second = self.create("Update docs", references=[{"path": self.file("notes.txt", b"details")}])
        first_launch = self.launch(first, workspace)
        started, release = self.hold()
        first_chat = self.run_command(**first_launch)["created"]
        self.assertTrue(started.wait(5))
        second_chat = self.run_command(**self.launch(second, workspace))["created"]
        self.wait(lambda: bool(self.users(first_chat) and self.users(second_chat)))
        base = self.git(workspace, "rev-parse", "release")
        homes = []
        for task, identifier in ((first, first_chat), (second, second_chat)):
            chat = self.service(identifier).chat
            path = Path(chat["workspace"])
            homes.append(path)
            self.assertEqual(chat["taskWorktree"]["baseCommit"], base)
            self.assertEqual(self.team_view(identifier)["taskWorktree"]["repository"], str(workspace))
            self.assertEqual(self.git(path, "branch", "--show-current"), chat["taskWorktree"]["branch"])
            self.assertEqual((path / "code").read_text(), "base\n")
            self.assertEqual(self.users(identifier)[0]["tasks"], [task])
        (homes[0] / "code").write_text("worktree edit\n")
        self.assertNotEqual(*homes)
        self.assertEqual((homes[1] / "code").read_text(), "base\n")
        self.assertEqual((workspace / "code").read_text(), "uncommitted\n")
        self.assertEqual(self.git(workspace, "branch", "--show-current"), "main")
        self.assertEqual(Path(self.rows(second_chat)[0]["references"][0]["path"]).read_bytes(), b"details")
        self.assertEqual(self.board()["inbox"], [])
        self.assertEqual(self.run_command(**first_launch), {"created": first_chat})
        self.assertEqual(len(self.users(first_chat)), 1)
        release.set()
        for identifier in (first_chat, second_chat): self.idle(identifier)
        self.host.shutdown()
        self.host = self.start()
        self.assertEqual(self.run_command(**first_launch), {"created": first_chat})
        self.assertEqual(len(self.users(first_chat)), 1)

    def test_failed_enrollment_keeps_inbox_and_reuses_new_worktree(self):
        workspace = self.repo()
        task = self.create("Fix tests", references=[{"path": self.file("notes.txt", b"details")}])
        launch = self.launch(task, workspace)
        with mock.patch.object(self.host.board, "_save", side_effect=OSError("Save failed.")):
            with self.assertRaisesRegex(ValueError, "Save failed.*still in the Inbox"):
                self.run_command(**launch)
        inbox = self.host.board._inbox_task(task)
        self.assertEqual(Path(inbox["references"][0]["path"]).read_bytes(), b"details")
        self.assertFalse(self.host.headers)
        self.assertFalse(self.host.board.teams)
        path, = (self.root / "worktrees").iterdir()
        inode = path.stat().st_ino
        identifier = self.run_command(**launch)["created"]
        self.idle(identifier)
        self.assertEqual(path.stat().st_ino, inode)
        self.assertEqual(self.service(identifier).chat["workspace"], str(path))
        self.assertEqual(len(self.users(identifier)), 1)


class FeederTests(Fixture):
    def test_give_to_an_idle_team_posts_at_once_as_the_users_message(self):
        chat = self.team(members=("Sol",))
        task = self.create("Fix the seam", detail="On Kamino a bright line shows.",
                           references=[{"url": "https://a.test/bug"}, {"path": self.file("n.txt", b"see")}])
        self.host.handle({"command": "task_give", "task": task, "team": chat})
        self.idle(chat)
        row = next(row for row in self.rows(chat) if row["id"] == task)
        self.assertEqual(row["source"], "user")
        self.assertEqual(row["setBy"], chat_todos.USER)
        user = self.users(chat)[-1]
        self.assertEqual(user["tasks"], [task])
        self.assertEqual(user["text"], "From the Tasks board:\n\n1. Fix the seam (unassigned: take it on the Team task board "
                                       "when you are free)\nOn Kamino a bright line shows.\nReferences: n.txt (attached), https://a.test/bug")
        self.assertEqual([item["name"] for item in user["attachments"]], ["n.txt"])
        self.assertNotIn("mentions", user)
        self.assertEqual(row["delivery"]["state"], "sent")
        self.assertEqual(row["delivery"]["request"], user["clientRequest"])
        self.assertEqual(row["delivery"]["entry"], user["id"])
        self.assertIsInstance(row["delivery"]["at"], str)
        saved = self.store.load(chat)
        self.assertEqual(next(item for item in saved["teamTasks"] if item["id"] == task)["delivery"]["entry"], user["id"])
        self.assertEqual(saved["entries"][[e["id"] for e in saved["entries"]].index(user["id"])]["tasks"], [task])
        self.assertTrue(any("Fix the seam" in json.dumps(request["messages"]) for request in self.requests), "the member was asked")

    def test_a_busy_team_holds_every_task_then_gets_one_message_oldest_first(self):
        chat = self.team()
        release = self.busy(chat)
        first = self.create("First")
        second = self.create("Second")
        self.host.handle({"command": "task_give", "task": first, "team": chat})
        self.host.handle({"command": "task_give", "task": second, "team": chat})
        held = [row for row in self.rows(chat) if row["id"] in {first, second}]
        self.assertEqual([row["delivery"] for row in held], [{"state": "held"}] * 2)
        view = self.team_view(chat)
        self.assertEqual((view["state"], view["held"], view["busy"]), ("working", 2, True))
        self.assertEqual(len(self.users(chat)), 1, "nothing posted while the Team runs")
        release.set(); self.idle(chat)
        self.assertEqual(self.team_view(chat)["state"], "queued", "the feeder has not been woken yet")
        self.host.board.feed()
        self.idle(chat)
        users = self.users(chat)
        self.assertEqual(len(users), 2, "one message for both")
        self.assertEqual(users[-1]["tasks"], [first, second])
        self.assertLess(users[-1]["text"].index("1. First"), users[-1]["text"].index("2. Second"))
        self.assertEqual(self.team_view(chat)["held"], 0)

    def test_send_now_steers_a_running_team(self):
        chat = self.team()
        release = self.busy(chat)
        task = self.create("Urgent")
        self.host.handle({"command": "task_give", "task": task, "team": chat})
        self.assertEqual(len(self.users(chat)), 1)
        self.host.handle({"command": "task_send_now", "team": chat, "request": "now"})
        self.assertEqual(self.board()["request"], "now")
        users = self.users(chat)
        self.assertEqual(len(users), 2)
        self.assertEqual(users[-1]["tasks"], [task])
        self.assertTrue(self.service(chat).busy, "an update, not a new run")
        self.assertEqual(self.rows(chat)[-1]["delivery"]["state"], "sent")
        release.set(); self.idle(chat)

    def test_a_limit_queues_teams_first_come_first_served(self):
        running, first, second = self.team("A"), self.team("B"), self.team("C")
        self.host.handle({"command": "board_limit", "limit": 1})
        release = self.busy(running)
        to_second = self.create("For C")
        self.host.handle({"command": "task_give", "task": to_second, "team": second})
        to_first = self.create("For B")
        self.host.handle({"command": "task_give", "task": to_first, "team": first})
        event = self.fresh()
        self.assertEqual((event["limit"], event["running"], event["ceiling"]), (1, 1, 16))
        views = {team["chat"]: team for team in event["teams"]}
        for chat in (first, second):
            self.assertEqual(views[chat]["state"], "queued")
            self.assertEqual(views[chat]["waitReason"], "The board starts up to 1 Team at once.")
        self.assertEqual(views[running]["state"], "working")
        release.set(); self.idle(running)
        self.host.board.feed()
        self.assertEqual(self.users(second)[-1]["tasks"], [to_second], "given first, fed first")
        self.assertEqual(self.users(first), [], "the limit still holds the second")
        self.idle(second)
        self.host.board.feed()
        self.assertEqual(self.users(first)[-1]["tasks"], [to_first])
        self.idle(first)
        self.host.handle({"command": "board_limit", "limit": None})
        self.assertIsNone(self.board()["limit"])
        self.assertIsNone(json.loads((self.root / "chats" / "tasks.json").read_text())["limit"])

    def test_a_host_ceiling_is_reported_word_for_word(self):
        self.host.max_active = 1
        busy, waiting = self.team("A"), self.team("B")
        release = self.busy(busy)
        task = self.create("Later")
        self.host.handle({"command": "task_give", "task": task, "team": waiting})
        view = self.team_view(waiting)
        self.assertEqual(view["state"], "queued")
        self.assertEqual(view["waitReason"], "Waiting for one of the 1 running chats to finish.")
        self.assertEqual(self.board()["ceiling"], 1)
        release.set(); self.idle(busy)
        self.host.board.feed()
        self.assertEqual(self.users(waiting)[-1]["tasks"], [task])
        self.idle(waiting)

    def test_typed_sends_are_never_refused_or_delayed_by_the_board(self):
        running, other = self.team("A"), self.team("B")
        self.host.handle({"command": "board_limit", "limit": 1})
        release = self.busy(running)
        task = self.create("Held")
        self.host.handle({"command": "task_give", "task": task, "team": other})
        self.assertEqual(self.team_view(other)["state"], "queued")
        # The user types into the queued Team in Code: it starts at once. Its
        # reply is held, or on a busy machine it could finish before the check.
        _, finish = self.hold()
        self.host.handle({"command": "send", "chat": other, "id": other, "request": "typed", "text": "Do this too"})
        self.assertTrue(self.service(other).busy)
        self.assertNotIn("tasks", self.users(other)[-1])
        self.assertEqual(self.rows(other)[-1]["delivery"], {"state": "held"}, "the board's task still waits for its own turn")
        finish.set(); release.set(); self.idle(running); self.idle(other)

    def test_member_and_inspector_rows_are_never_posted(self):
        chat = self.team(members=("Sol", "Vex"))
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "title": "Inspector task", "detail": "Notes"})
        inspector = self.rows(chat)[-1]
        self.assertEqual(inspector["source"], "user")
        self.assertEqual(inspector["detail"], "Notes")
        self.assertNotIn("delivery", inspector)
        service = self.service(chat)
        with service._mutex:
            member = chat_todos.task_update(service.chat, member=self.members(chat)[0], title="Member task")
            service.save()
        self.assertEqual(member["source"], "member")
        self.assertNotIn("delivery", member)
        with service._mutex:
            # Even a member row someone marked held is not the user's.
            service.chat["teamTasks"][-1]["delivery"] = {"state": "held"}
            service.save()
        self.host.board.feed()
        self.assertEqual(self.users(chat), [])
        self.assertEqual(self.team_view(chat)["held"], 0)
        self.refuse(chat_tasks.NOTHING, command="task_send_now", team=chat)

    def test_a_refused_send_puts_the_marks_back(self):
        chat = self.team()
        release = self.busy(chat)
        task = self.create("Will fail")
        self.host.handle({"command": "task_give", "task": task, "team": chat})
        release.set(); self.idle(chat)
        # The member's model left the catalogue: Send refuses before any entry exists.
        self.host.models = [row for row in self.host.models if row["id"] != self.members(chat)[0]["choice"]]
        for service in self.host.sessions.values(): service.models = self.host.models
        self.host.board.feed()
        self.assertEqual(self.rows(chat)[-1]["delivery"], {"state": "held"})
        self.assertEqual(self.store.load(chat)["teamTasks"][-1]["delivery"], {"state": "held"})
        view = self.team_view(chat)
        self.assertEqual(view["state"], "queued")
        self.assertIn("catalogue", view["waitReason"])
        with self.assertRaises(ValueError):
            self.host.handle({"command": "task_send_now", "team": chat})
        self.assertEqual(self.rows(chat)[-1]["delivery"], {"state": "held"})

    def test_chips_only_when_every_task_has_an_owner(self):
        chat = self.team(members=("Sol", "Zoë🚀"))
        sol, zoe = self.members(chat)
        release = self.busy(chat)
        one, two = self.create("For Sol"), self.create("For Zoë")
        self.host.handle({"command": "task_give", "task": one, "team": chat, "owner": sol["id"]})
        self.host.handle({"command": "task_give", "task": two, "team": chat, "owner": zoe["id"]})
        release.set(); self.idle(chat)
        self.host.board.feed()
        user = self.users(chat)[-1]
        self.assertEqual(user["tasks"], [one, two])
        self.assertIn("1. For Sol (for @Sol)", user["text"])
        self.assertIn("2. For Zoë (for @Zoë🚀)", user["text"])
        self.assertEqual([mention["id"] for mention in user["mentions"]], [sol["id"], zoe["id"]])
        units = user["text"].encode("utf-16-le")
        for mention in user["mentions"]:
            tag = units[2 * mention["start"]:2 * (mention["start"] + mention["length"])].decode("utf-16-le")
            self.assertEqual(tag, "@" + mention["name"])
        self.idle(chat)
        three, four = self.create("Mine"), self.create("Anyone")
        release = self.busy(chat)
        self.host.handle({"command": "task_give", "task": three, "team": chat, "owner": sol["id"]})
        self.host.handle({"command": "task_give", "task": four, "team": chat})
        release.set(); self.idle(chat)
        self.host.board.feed()
        user = self.users(chat)[-1]
        self.assertEqual(user["tasks"], [three, four])
        self.assertNotIn("mentions", user, "an unassigned task goes to the whole Team")
        self.assertIn("1. Mine (for @Sol)", user["text"])
        self.idle(chat)

    def test_a_run_ending_wakes_the_feeder_on_the_serial_owner(self):
        callbacks = []
        self.host.shutdown()
        self.host = self.start(dispatch_event=lambda callback: callbacks.append(callback) or True)
        chat = self.team()
        release = self.busy(chat)
        task = self.create("After the run")
        self.host.handle({"command": "task_give", "task": task, "team": chat})
        callbacks.clear()
        release.set(); self.idle(chat)
        self.wait(lambda: callbacks)
        self.assertEqual(len(self.users(chat)), 1, "nothing is posted off the owner")
        self.assertEqual(len(callbacks), 1, "one pass is queued however many events arrive")
        callbacks.pop()()
        self.assertEqual(self.users(chat)[-1]["tasks"], [task])
        self.idle(chat)

    def test_clients_cannot_stamp_board_tasks(self):
        chat = self.team()
        with self.assertRaisesRegex(ValueError, "Only the Tasks board"):
            self.host.handle({"command": "send", "chat": chat, "id": chat, "text": "x", "_tasks": ["a"]})
        self.assertEqual(self.users(chat), [])


class TeamTests(Fixture):
    def test_team_create_makes_the_chat_without_moving_codes_selection(self):
        self.host.handle({"command": "create", "choice": self.host.models[0]["id"], "workspace": self.folder("code")})
        selected = self.host.view_id
        primary, extra = self.folder("lib"), self.folder("app")
        chat = self.host.handle({"command": "team_create", "request": "r", "name": "  Builders ", "folders": [primary, extra, primary],
                                 "approvalMode": "accept_edits", "members": self.specs("Sol", "Vex"),
                                 "execution": {"mode": "contribution"}})["created"]
        self.assertEqual(self.host.view_id, selected)
        self.assertEqual(self.board()["created"], chat)
        service = self.service(chat)
        self.assertEqual(service.chat["title"], "Builders")
        self.assertEqual(service.chat["workspace"], primary)
        self.assertEqual(service.chat["folders"], [extra])
        self.assertEqual(service.chat["approvalMode"], "accept_edits")
        self.assertTrue(service.chat["team"]["enabled"])
        self.assertEqual([member["name"] for member in service.chat["team"]["members"]], ["Sol", "Vex"])
        self.assertEqual(self.host.workspaces.projects.get(primary, []), [], "no project attachment")
        view = self.team_view(chat)
        self.assertEqual(view["folders"], [primary, extra])
        self.assertEqual(view["mode"], "contribution")
        self.assertEqual(self.host.board.teams, [chat])

    def test_team_create_undoes_a_half_made_chat(self):
        selected = None
        before = set(self.host.headers)
        bad = self.specs("Sol") + [{"choice": "missing|", "name": "Ghost"}]
        with self.assertRaisesRegex(ValueError, "no longer in the gateway catalogue"):
            self.host.handle({"command": "team_create", "name": "Broken", "folders": [self.folder("x")],
                              "approvalMode": "manual", "members": bad})
        self.assertEqual(set(self.host.headers), before)
        self.assertEqual(list(self.store.root.glob("*.jsonl")), [])
        self.assertEqual(self.host.board.teams, [])
        self.assertEqual(self.host.view_id, selected)
        self.assertEqual(self.host.sessions, {})
        with self.assertRaisesRegex(ValueError, "different name"):
            self.host.handle({"command": "team_create", "name": "Twins", "folders": [self.folder("y")],
                              "approvalMode": "manual", "members": self.specs("Sol", "sol")})
        self.assertEqual(set(self.host.headers), before)

    def test_board_add_turns_an_idle_solo_chat_into_a_one_seat_team(self):
        self.host.handle({"command": "create", "choice": self.host.models[1]["id"], "workspace": self.folder("solo")})
        chat = self.host.view_id
        release = self.busy(chat)
        self.refuse(chat_tasks.STOP_ADD, command="board_add", chat=chat)
        release.set(); self.idle(chat)
        self.host.handle({"command": "board_add", "chat": chat, "request": "add"})
        team = self.service(chat).chat["team"]
        self.assertTrue(team["enabled"])
        self.assertEqual([member["choice"] for member in team["members"]], [self.host.models[1]["id"]])
        self.assertEqual(self.host.board.teams, [chat])
        self.assertEqual(self.board()["teams"][0]["members"][0]["choice"], self.host.models[1]["id"])
        self.host.handle({"command": "board_add", "chat": chat})
        self.assertEqual(self.host.board.teams, [chat], "added once")

    def test_board_remove_leaves_the_chat_untouched_and_order_is_the_users(self):
        a, b, c = self.team("A"), self.team("B"), self.team("C")
        saved = (self.store.root / (b + ".jsonl")).read_bytes()
        self.host.handle({"command": "board_order", "teams": [c, "unknown", a]})
        self.assertEqual([team["chat"] for team in self.board()["teams"]], [c, a, b])
        self.host.handle({"command": "board_remove", "chat": b})
        self.assertEqual([team["chat"] for team in self.board()["teams"]], [c, a])
        self.assertEqual((self.store.root / (b + ".jsonl")).read_bytes(), saved)
        self.assertTrue(self.service(b).chat["team"]["enabled"])
        self.assertEqual(json.loads((self.root / "chats" / "tasks.json").read_text())["teams"], [c, a])

    def test_team_folders_replace_the_chats_own_folders(self):
        chat = self.team()
        extra = self.folder("extra")
        self.host.handle({"command": "team_folders", "chat": chat, "folders": [extra]})
        self.assertEqual(self.service(chat).chat["folders"], [extra])
        self.assertEqual(self.store.load(chat)["folders"], [extra])
        self.host.handle({"command": "team_folders", "chat": chat, "folders": []})
        self.assertNotIn("folders", self.store.load(chat))

    def test_deleting_a_board_chat_drops_it_from_the_board(self):
        a, b = self.team("A"), self.team("B")
        self.host.handle({"command": "delete", "chat": a, "id": a})
        self.assertEqual([team["chat"] for team in self.fresh()["teams"]], [b])
        self.assertEqual(self.host.board.teams, [b])


class ProjectionTests(Fixture):
    def test_unpinned_team_activity_follows_task_changes_and_survives_restart(self):
        chat = self.team(members=("Sol", "Vex"))
        self.host.handle({"command": "board_remove", "chat": chat})
        self.assertEqual(self.fresh()["activity"], [])
        owner = self.members(chat)[1]["id"]
        self.host.handle({"command": "team_task_user", "chat": chat, "title": "Check the meters", "owner": owner})
        thread = self.board()["activity"][0]
        self.assertEqual((thread["chat"], thread["active"], thread["lanes"][0]["name"]), (chat, False, "Vex"))
        self.assertEqual(self.board()["teams"], [])
        release = self.busy(chat)
        self.assertTrue(self.fresh()["activity"][0]["active"])
        self.assertEqual(self.board()["running"], 0, "automatic activity never occupies a board slot")
        release.set(); self.idle(chat)
        self.host.handle({"command": "team_task_user", "chat": chat, "task": self.rows(chat)[0]["id"],
                          "owner": owner, "expectedOwner": owner, "status": "completed"})
        lane = self.board()["activity"][0]["lanes"][0]
        self.assertEqual((lane["kind"], lane["done"], lane["total"], lane["status"]), ("tasks", 1, 1, "completed"))
        self.host.shutdown()
        with mock.patch.object(ChatStore, "load", side_effect=AssertionError("read a transcript")):
            again = self.start()
            again.handle({"command": "tasks_subscribe"})
            self.assertEqual(self.board()["activity"][0]["lanes"], [lane])
        again.handle({"command": "board_add", "chat": chat})
        self.assertEqual(self.board()["activity"], [], "a pinned Team has its own card")

    def test_a_members_checkpointed_task_change_reaches_the_board_without_a_full_save(self):
        chat = self.team(members=("Sol", "Vex"))
        owner = self.members(chat)[1]["id"]
        self.host.handle({"command": "team_task_user", "chat": chat, "title": "Check the meters", "owner": owner})
        self.assertEqual(self.team_view(chat)["tasks"][0]["status"], "pending")
        # What a member's team_task_update leaves mid-run: the live list changed
        # and a checkpoint written, the chat file not rewritten.
        service = self.service(chat)
        self.rows(chat)[0]["status"] = "in_progress"
        with mock.patch.object(self.host, "record", side_effect=AssertionError("a full save")):
            self.host.session_event(service, {"event": "team_tasks", "chat": chat, "tasks": []})
        self.assertEqual(self.board()["teams"][0]["tasks"][0]["status"], "in_progress")

    def test_completions_between_full_saves_are_archived_before_later_ones_prune_them(self):
        chat = self.team(members=("Sol",))
        sol, service = self.members(chat)[0], self.service(chat)
        with mock.patch.object(self.host, "record", side_effect=AssertionError("a full save")):
            for index in range(6):
                # A member's update or a finished lane, as a running Team leaves it:
                # checkpointed, announced, the chat file not rewritten.
                with service._mutex:
                    row = chat_todos.task_update(service.chat, member=sol, title=f"Job {index}")
                    chat_todos.task_update(service.chat, member=sol, task_id=row["id"], status="completed",
                                           now=f"2026-12-22T10:0{index}:00Z")
                    chat_todos.publish_tasks(service)
                    chat_todos.publish_tasks(service)  # Sent again, as a republish does.
        kept = [row["title"] for row in self.rows(chat) if row["status"] == "completed"]
        self.assertEqual(len(kept), chat_todos.MAX_COMPLETED_PER_OWNER, "the list itself keeps only the newest")
        self.assertEqual([item["title"] for item in self.host.board.archive], [f"Job {index}" for index in reversed(range(6))])
        with service._mutex: service.save()
        self.assertEqual(len(self.host.board.archive), 6, "the full save that follows adds nothing")

    def test_solo_checklist_changes_are_live_and_unrelated_chat_saves_do_not_revive_old_work(self):
        self.host.handle({"command": "create", "choice": self.host.models[0]["id"], "workspace": self.folder("solo")})
        chat = self.host.view_id
        service = self.service(chat)
        self.fresh()
        todo = {"id": "check", "content": "Verify preset", "status": "in_progress"}
        chat_todos.write(service.chat, "main", [todo], now=chat_tasks._now())
        chat_todos.publish(service)
        thread = self.board()["activity"][0]
        self.assertEqual((thread["chat"], thread["lanes"][0]["kind"], thread["lanes"][0]["title"]), (chat, "todos", "Verify preset"))
        chat_todos.write(service.chat, "main", [{**todo, "status": "completed"}], now="2000-01-01T00:00:00+00:00")
        service.save(); chat_todos.publish(service)
        self.assertEqual(self.board()["activity"], [])
        release = self.busy(chat)
        self.assertTrue(self.fresh()["activity"][0]["active"])
        release.set(); self.idle(chat)
        recent = self.fresh()["activity"][0]
        self.assertFalse(recent["active"])
        self.assertEqual(recent["updated"], self.store.load(chat)["lastTaskRunEnded"])
        chat_todos.write(service.chat, "main", [], now=chat_tasks._now())
        chat_todos.publish(service)
        self.assertEqual(self.board()["activity"], [])

    def test_header_is_saved_read_back_without_transcripts_and_popped_on_load(self):
        chat = self.team(members=("Sol",))
        self.host.handle({"command": "create", "choice": self.host.models[0]["id"], "workspace": self.folder("solo")})
        solo = self.host.view_id
        task = self.create("Queued")
        release = self.busy(chat)
        self.host.handle({"command": "task_give", "task": task, "team": chat})
        release.set(); self.idle(chat)
        first = json.loads((self.store.root / (chat + ".jsonl")).read_text().splitlines()[0])["value"]
        seat = first["board"]["seats"][0]
        self.assertEqual(set(seat), {"id", "name", "choice", "route", "effort", "status", "nextStep", "failure",
                                     "responsibility", "usage", "context"})
        self.assertEqual(first["board"]["mode"], "contribution")
        self.assertTrue(first["board"]["enabled"])
        solo_line = json.loads((self.store.root / (solo + ".jsonl")).read_text().splitlines()[0])["value"]
        self.assertNotIn("board", solo_line, "chats without a Team save no board")
        self.assertNotIn("board", self.store.load(chat))
        self.host.shutdown()
        with mock.patch.object(ChatStore, "load", side_effect=AssertionError("read a transcript")):
            host = self.start()
            host.handle({"command": "tasks_subscribe"})
        view = self.board()["teams"][0]
        self.assertEqual(view["chat"], chat)
        self.assertEqual(view["members"][0]["name"], "Sol")
        self.assertEqual(view["held"], 1)
        self.assertEqual(view["state"], "queued")
        self.assertEqual(view["tasks"][-1]["delivery"], {"state": "held"})
        self.assertEqual(host.sessions, {})

    def test_board_event_shapes(self):
        chat = self.team(members=("Sol", "Vex"))
        self.host.handle({"command": "task_create", "title": "Given", "detail": "d" * 700, "team": chat,
                          "owner": self.members(chat)[1]["id"]})
        self.idle(chat)
        self.create("Inbox one")
        event = self.fresh()
        self.assertEqual(set(event), {"event", "version", "limit", "ceiling", "running", "archived", "inbox", "teams", "activity",
                                      "projects"})
        self.assertNotIn("chat", event)
        team = event["teams"][0]
        self.assertEqual(set(team), {"chat", "title", "updated", "workspace", "folders", "own", "approvalMode", "mode", "enabled",
                                     "state", "waitReason", "failure", "busy", "active", "members", "approval", "held",
                                     "counts", "tasks", "place"})
        self.assertEqual(set(team["counts"]), {"pending", "in_progress", "blocked", "paused", "completed", "unassigned"})
        row = team["tasks"][0]
        self.assertEqual(set(row), {"id", "title", "detail", "references", "owner", "ownerName", "status", "source",
                                    "delivery", "created", "updated"})
        self.assertEqual(len(row["detail"]), 600)
        self.assertEqual(row["ownerName"], "Vex")
        self.assertEqual(set(team["members"][0]), {"id", "name", "choice", "route", "effort", "status", "nextStep",
                                                   "failure", "responsibility", "usage", "context"})
        # Unchanged state is not published twice; a command's answer always is.
        count = sum(event["event"] == "tasks_board" for event in self.events)
        self.host.board.publish()
        self.assertEqual(sum(event["event"] == "tasks_board" for event in self.events), count)

    def test_state_precedence(self):
        chat = self.team()
        service = self.service(chat)
        self.assertEqual(self.team_view(chat)["state"], "idle")
        with service._mutex:
            service.chat["status"] = "error"
            service.chat["entries"].append({"id": "e", "kind": "error", "text": "Provider failed", "route": ""})
            service.save()
        view = self.team_view(chat)
        self.assertEqual((view["state"], view["failure"]), ("failed", "Provider failed"))
        service.approval = {"id": "a1", "summary": "Run tests", "workspace": "w", "detail": "pytest",
                            "memberID": self.members(chat)[0]["id"], "memberName": "Sol"}
        view = self.team_view(chat)
        self.assertEqual(view["state"], "needsApproval")
        self.assertEqual(view["approval"], {"id": "a1", "summary": "Run tests", "detail": "pytest", "member": "Sol"})
        service.approval = None
        with service._mutex:
            service.chat["status"] = "ready"; service.save()
        release = self.busy(chat)
        self.assertEqual(self.team_view(chat)["state"], "working")
        release.set(); self.idle(chat)

    def test_chats_rows_carry_no_board_data(self):
        chat = self.team()
        self.host.handle({"command": "team_folders", "chat": chat, "folders": [self.folder("more")]})
        self.host._last_summaries = None
        self.host.publish_summaries()
        rows = next(event for event in reversed(self.events) if event["event"] == "chats")["chats"]
        self.assertEqual(set(rows[0]), {"id", "title", "updated", "lastUserMessage", "route", "account", "workspace", "effort", "approvalMode",
                                        "scope", "status", "busy", "active", "pendingApproval", "pendingQuestions", "modelLabel",
                                        "providerLabel", "accent"})


class ArchiveTests(Fixture):
    def test_completions_from_the_inspector_and_members_are_archived_once(self):
        chat = self.team(members=("Sol",))
        sol = self.members(chat)[0]
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "title": "Inspector"})
        row = self.rows(chat)[-1]
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "task": row["id"], "owner": "",
                          "expectedOwner": "", "status": "completed"})
        service = self.service(chat)
        with service._mutex:
            member = chat_todos.task_update(service.chat, member=sol, title="Member work")
            chat_todos.task_update(service.chat, member=sol, task_id=member["id"], status="completed")
            service.save()
        archive = self.host.board.archive
        self.assertEqual([item["title"] for item in archive], ["Member work", "Inspector"])
        self.assertEqual(archive[0]["ownerName"], "Sol")
        self.assertEqual(archive[0]["source"], "member")
        self.assertEqual(archive[0]["chat"], chat)
        self.assertEqual(self.fresh()["archived"], 2)
        with service._mutex: service.save()
        self.assertEqual(len(self.host.board.archive), 2, "a later save adds nothing")
        self.host.handle({"command": "tasks_archive", "request": "arch"})
        event = next(event for event in reversed(self.events) if event["event"] == "tasks_archive")
        self.assertEqual(event["request"], "arch")
        self.assertEqual(set(event["rows"][0]), {"id", "chat", "team", "title", "detail", "owner", "ownerName", "source", "completedAt",
                                                  "workspace", "place"})
        self.host.handle({"command": "archive_clear"})
        self.assertEqual(self.board()["archived"], 0)
        with service._mutex: service.save()
        self.assertEqual(self.host.board.archive, [], "cleared rows do not come back")

    def test_archive_keeps_the_newest_500_and_ignores_chats_off_the_board(self):
        chat = self.team()
        with self.host.board.lock:
            self.host.board.archive = [{"id": str(index), "title": "old"} for index in range(500)]
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "title": "New"})
        row = self.rows(chat)[-1]
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "task": row["id"], "owner": "",
                          "expectedOwner": "", "status": "completed"})
        self.assertEqual(len(self.host.board.archive), 500)
        self.assertEqual(self.host.board.archive[0]["title"], "New")
        self.host.handle({"command": "board_remove", "chat": chat})
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "title": "Off board"})
        row = self.rows(chat)[-1]
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "task": row["id"], "owner": "",
                          "expectedOwner": "", "status": "completed"})
        self.assertEqual(self.host.board.archive[0]["title"], "New")


class FolderTests(Fixture):
    def test_own_folders_join_the_roots_prompt_and_writer_gates(self):
        primary, own, attached = self.folder("primary"), self.folder("own"), self.folder("attached")
        self.host.workspaces.remember(primary)
        self.host.workspaces.attach(primary, attached)
        chat = {"id": "c", "workspace": primary, "folders": [own]}
        service = SimpleNamespace(workspaces=self.host.workspaces, chat=chat)
        self.assertEqual(extra_roots(service, chat), [own, attached])
        member = SimpleNamespace(workspaces=self.host.workspaces, team_parent=service, chat={"workspace": primary})
        self.assertEqual(extra_roots(member, member.chat), [own, attached], "members use their Team's folders")
        helper = SimpleNamespace(workspaces=self.host.workspaces, helper_parent=member, chat={"workspace": primary})
        self.assertEqual(extra_roots(helper, helper.chat), [own, attached])
        plain = {"id": "p", "workspace": primary}
        self.assertEqual(extra_roots(SimpleNamespace(workspaces=self.host.workspaces, chat=plain), plain), [attached])
        calls = []
        class Recorder:
            def __init__(self, workspace, **options): calls.append((workspace, options))
        self.host.runner_type = Recorder
        self.host.runner(primary, cancel_event=threading.Event(), roots=[own, attached])
        self.assertEqual(calls[-1], (primary, {"cancel_event": calls[-1][1]["cancel_event"], "roots": [own, attached]}))
        keys = self.host.workspace_keys(primary, (own,))
        self.assertIn(self.host.workspace_key(own), keys)
        self.assertNotIn(self.host.workspace_key(own), self.host.workspace_keys(primary))

    def test_a_chat_without_folders_makes_the_same_calls_as_before(self):
        primary = self.folder("primary")
        calls = []
        class Recorder:
            def __init__(self, workspace, cancel_event=None): calls.append(workspace)
        self.host.runner_type = Recorder
        runner = self.host.runner(primary, cancel_event=threading.Event())
        self.assertEqual(calls, [primary], "two-parameter injected runners still work")
        self.assertEqual(runner.folders, ())
        attached = self.folder("attached")
        self.host.workspaces.remember(primary)
        self.host.workspaces.attach(primary, attached)
        chat = {"id": "c", "workspace": primary}
        service = SimpleNamespace(workspaces=self.host.workspaces, chat=chat)
        self.assertIs(type(extra_roots(service, chat)), list)
        self.assertEqual(extra_roots(service, chat), self.host.workspaces.secondaries(primary))

    def test_a_team_runs_with_its_own_folders_in_prompt_and_tools(self):
        primary, own = self.folder("lib"), self.folder("app")
        chat = self.team("Folders", folders=[primary, own])
        self.host.handle({"command": "send", "chat": chat, "id": chat, "text": "Go"})
        self.idle(chat)
        system = self.requests[-1]["system"]
        self.assertIn("Attached folders: " + own, system)
        plain = self.team("Plain", folders=[self.folder("other")])
        self.host.handle({"command": "send", "chat": plain, "id": plain, "text": "Go"})
        self.idle(plain)
        self.assertNotIn("Attached folders", self.requests[-1]["system"])


if __name__ == "__main__":
    unittest.main()
