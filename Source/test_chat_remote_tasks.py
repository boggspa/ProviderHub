"""The Tasks board over the companion protocol (Tasks plan 15.7).

Projection of `tasks_board` into the global `tasks` panel and of `team_tasks`
into the chat-bound `teamTasks` panel (bounds, identity first, no Mac paths),
every global `chat.control` action's validation and the host command it runs,
`board_approve` against the panel, task uploads in their own scope, and one
pass through the real ChatHost and Tasks board.
"""
import base64
import hashlib
import json
import uuid
import unittest

from chat_remote import MacBridge, PhoneClient, exchange, project_event, project_entry
from chat_remote_controls import TASKS_BYTES, TEAM_TASKS_BYTES, ARCHIVE_BYTES, command, project_archive
from test_chat_remote import CHAT, OTHER, pair
from test_chat_attachments import PNG
from test_chat_tasks import Fixture

TEAM = "ef" * 16
TASK = "0a" * 16
APPROVAL = "12" * 16
ISO = "2026-01-01T00:00:00+00:00"
EPOCH = 1767225600


def board_event(**extra):
    return {"event": "tasks_board", "version": 1, "limit": 3, "ceiling": 16, "running": 1, "archived": 4,
            "inbox": [{"id": TASK, "title": "Fix the login", "detail": "d" * 5000, "workspace": "/work/app",
                       "references": [{"id": "1f" * 16, "kind": "image", "name": "shot.png", "path": "/private/chats/tasks/x/shot.png", "size": 12},
                                      {"id": "2f" * 16, "kind": "link", "name": "Issue", "url": "https://example.com/1"}],
                       "created": ISO, "updated": ISO}],
            "teams": [{"chat": TEAM, "title": "Crew", "updated": ISO, "workspace": "/work/app", "folders": ["/work/app", "/work/lib"],
                       "approvalMode": "manual", "mode": "task", "enabled": True, "state": "needsApproval", "waitReason": "",
                       "failure": "", "busy": True, "active": True,
                       "members": [{"id": "m1", "name": "Sol", "choice": "codex/sol|acct", "route": "codex/sol", "effort": "high",
                                    "status": "working", "nextStep": "next", "failure": "", "responsibility": "lead", "usage": 3, "context": 4}],
                       "approval": {"id": APPROVAL, "summary": "Run tests", "detail": "pytest", "member": "Sol"},
                       "held": 1, "counts": {"pending": 1, "in_progress": 0, "blocked": 0, "paused": 0, "completed": 0, "unassigned": 0},
                       "tasks": [{"id": "3f" * 16, "title": "Write docs", "detail": "x", "owner": "m1", "ownerName": "Sol", "status": "pending",
                                  "source": "user", "delivery": {"state": "held"}, "created": ISO, "updated": ISO,
                                  "references": [{"id": "4f" * 16, "kind": "file", "name": "a.txt", "path": "/private/chats/a.txt", "size": 1}]}]}],
            **extra}


TEAM_PANEL = {"event": "team", "chat": CHAT, "team": {"enabled": True, "members": [
    {"id": "m1", "name": "Sol", "choice": "codex/sol|acct", "route": "codex/sol", "status": "working"},
    {"id": "m2", "name": "Luna", "choice": "codex/luna|acct", "route": "codex/luna", "status": "ready"}]}}


def team_tasks_event(rows=None, chat=CHAT):
    return {"event": "team_tasks", "chat": chat, "tasks": rows if rows is not None else [
        {"id": "t1", "title": "Member task", "owner": "m2", "status": "in_progress", "source": "member", "updated": ISO,
         "pins": [{"id": "p1"}]},
        {"id": "3f" * 16, "title": "Board task", "owner": "", "status": "pending", "source": "user", "delivery": {"state": "held"},
         "detail": "long " * 400, "updated": ISO, "created": ISO,
         "references": [{"id": "4f" * 16, "kind": "file", "name": "a.txt", "path": "/private/chats/a.txt", "size": 1}]},
        {"id": "t3", "title": "Done", "owner": "m1", "status": "completed", "updated": ISO, "completedAt": ISO}]}


def size(value):
    return len(json.dumps(value, ensure_ascii=False).encode())


class ProjectionTests(unittest.TestCase):
    def test_chat_activity_keeps_identity_order_lane_progress_and_only_projected_fields(self):
        lane = {"owner": "m1", "name": "Sol", "title": "Fix the seam", "kind": "tasks", "status": "blocked",
                "done": 1, "total": 3, "updated": ISO, "detail": "private detail"}
        chat = {"chat": CHAT, "title": "Renderer", "active": True, "folders": ["", "/work/app"], "updated": ISO,
                "lanes": [lane, {**lane, "kind": "todos", "status": "completed", "done": 2, "total": 2}]}
        value = project_event(board_event(activity=[chat, {**chat, "chat": OTHER, "active": False}]))["value"]
        self.assertEqual([row["chat"] for row in value["activity"]], [CHAT, OTHER])
        first = value["activity"][0]
        self.assertEqual((first["title"], first["updated"], first["active"], first["folders"]),
                         ("Renderer", EPOCH, True, [{"path": "/work/app", "name": "app"}]))
        self.assertEqual(first["lanes"][0], {k: v for k, v in {**lane, "updated": EPOCH}.items() if k != "detail"})
        self.assertEqual([(l["kind"], l["done"], l["total"]) for l in first["lanes"]], [("tasks", 1, 3), ("todos", 2, 2)])
        self.assertFalse(value.get("truncated"))
        self.assertEqual(value["running"], 1)
        self.assertEqual(project_event(board_event())["value"]["activity"], [])

    def test_crowded_activity_frame_preserves_teams_inbox_and_leading_lanes(self):
        huge = '\x00\\"😀' * 80
        lane = {"kind": "todos", "owner": "main", "name": huge, "title": huge, "done": 3, "total": 4, "status": "in_progress"}
        chats = [{"chat": f"{i:032x}", "title": huge, "active": True, "folders": ["/" + huge], "lanes": [lane] * 20} for i in range(100)]
        frame = project_event(board_event(activity=chats, notice=huge * 2))
        self.assertLessEqual(size(frame), TASKS_BYTES)
        board = frame["value"]
        self.assertEqual(board["teams"][0]["approval"]["id"], APPROVAL)
        self.assertEqual(board["inbox"][0]["id"], TASK)
        self.assertTrue(board["truncated"])
        kept = board["activity"]
        self.assertGreater(len(kept), 1)
        self.assertLess(len(kept), len(chats))
        self.assertEqual([row["chat"] for row in kept], [row["chat"] for row in chats[:len(kept)]])
        self.assertTrue(all(row["lanes"] and row["truncated"] for row in kept))

    def test_tasks_board_projects_to_the_global_tasks_panel_without_paths(self):
        projected = project_event(board_event(request="req", created=TASK, notice="Nothing changed."))
        self.assertEqual((projected["event"], projected["chat"], projected["panel"]), ("control", None, "tasks"))
        self.assertEqual(projected["notice"], "Nothing changed.")
        value = projected["value"]
        self.assertEqual({key: value[key] for key in ("version", "limit", "ceiling", "running", "archived", "request", "created")},
                         {"version": 1, "limit": 3, "ceiling": 16, "running": 1, "archived": 4, "request": "req", "created": TASK})
        task = value["inbox"][0]
        self.assertEqual(task["workspace"], {"path": "/work/app", "name": "app"})
        self.assertEqual(task["updated"], EPOCH)
        self.assertEqual(len(task["detail"]), 1000)
        self.assertEqual(task["references"], [{"id": "1f" * 16, "kind": "image", "name": "shot.png", "size": 12},
                                              {"id": "2f" * 16, "kind": "link", "name": "Issue", "url": "https://example.com/1"}])
        team = value["teams"][0]
        self.assertEqual(team["folders"], [{"path": "/work/app", "name": "app"}, {"path": "/work/lib", "name": "lib"}])
        self.assertEqual(team["members"], [{"id": "m1", "name": "Sol", "choice": "codex/sol|acct", "route": "codex/sol", "status": "working", "failure": "",
                                            "responsibility": "lead"}])
        self.assertEqual(team["approval"], {"id": APPROVAL, "member": "Sol", "summary": "Run tests", "detail": "pytest"})
        self.assertEqual(team["tasks"], [{"id": "3f" * 16, "title": "Write docs", "owner": "m1", "ownerName": "Sol", "status": "pending",
                                          "source": "user", "delivery": "held"}])
        self.assertEqual((team["updated"], team["state"], team["held"], team["busy"]), (EPOCH, "needsApproval", 1, True))
        self.assertNotIn("/private", json.dumps(projected))
        self.assertNotIn("path\": \"/private", json.dumps(projected))

    def test_board_marks_a_teams_own_folders_and_clips_responsibility(self):
        event = board_event()
        team = event["teams"][0]
        team["own"] = ["/work/lib", "/elsewhere"]
        team["members"][0]["responsibility"] = "Review " + "every change " * 20
        value = project_event(event)["value"]["teams"][0]
        # Only folders the Team works in carry the mark; the primary never does.
        self.assertEqual(value["folders"], [{"path": "/work/app", "name": "app"}, {"path": "/work/lib", "name": "lib", "own": True}])
        responsibility = value["members"][0]["responsibility"]
        self.assertEqual(len(responsibility), 60)
        self.assertTrue(responsibility.startswith("Review every change"))

    def test_tasks_panel_fits_its_frame_and_keeps_every_team_identity_first(self):
        huge = '\x00\\"😀' * 3000
        teams = [{"chat": f"{index:032x}", "title": huge, "updated": ISO, "folders": ["/w/" + huge[:200]] * 8, "state": "working",
                  "approvalMode": "manual", "mode": "task", "enabled": True, "busy": True, "held": 0, "waitReason": huge, "failure": huge,
                  "members": [{"id": str(m), "name": huge, "choice": "x|y", "route": "x", "status": "working", "failure": huge} for m in range(12)],
                  "approval": {"id": APPROVAL, "summary": huge, "detail": huge, "member": huge},
                  "counts": {"pending": 100}, "tasks": [{"id": str(t), "title": huge, "owner": "", "status": "pending"} for t in range(100)]}
                 for index in range(16)]
        inbox = [{"id": f"{index:032x}", "title": huge, "detail": huge, "workspace": "/w", "references": [], "created": ISO, "updated": ISO}
                 for index in range(200)]
        projected = project_event({"event": "tasks_board", "teams": teams, "inbox": inbox, "notice": huge})
        self.assertLessEqual(size(projected), TASKS_BYTES)
        value = projected["value"]
        self.assertEqual([team["chat"] for team in value["teams"]], [team["chat"] for team in teams])
        self.assertTrue(all(team["approval"]["id"] == APPROVAL for team in value["teams"]))
        self.assertTrue(value["truncated"])
        self.assertGreater(len(value["inbox"]), 0)

    def test_a_small_board_is_sent_whole(self):
        value = project_event(board_event())["value"]
        self.assertNotIn("truncated", value)
        self.assertNotIn("truncated", value["teams"][0])

    def test_board_posted_entries_are_marked_from_tasks(self):
        self.assertTrue(project_entry({"id": "u", "kind": "user", "text": "From the Tasks board:", "tasks": [TASK]})["fromTasks"])
        self.assertNotIn("fromTasks", project_entry({"id": "u", "kind": "user", "text": "hi"}))
        self.assertNotIn("fromTasks", project_entry({"id": "u", "kind": "user", "text": "hi", "tasks": []}))

    def test_archive_is_epoch_seconds_and_bounded(self):
        rows = [{"id": f"{index:032x}", "chat": TEAM, "team": "Crew", "title": "t" * 200, "detail": "d" * 600, "owner": "m1",
                 "ownerName": "Sol", "source": "user", "completedAt": ISO, "path": "/private/x"} for index in range(500)]
        projected = project_archive(rows)
        self.assertLessEqual(size({"rows": projected}), ARCHIVE_BYTES)
        self.assertEqual(projected[0]["completedAt"], EPOCH)
        self.assertEqual(projected[0]["id"], rows[0]["id"])
        self.assertNotIn("path", projected[0])


class BridgeTests(unittest.TestCase):
    def control(self, phone, mac, action, arguments=None, chat=None, request=None):
        request = request or uuid.uuid4().hex
        params = {"requestId": request, "action": action, "arguments": arguments if arguments is not None else {}}
        if chat: params["chat"] = chat
        phone._send("chat.control", params)
        exchange(mac, phone)
        return phone.acks[request]

    def test_tasks_panel_survives_selection_creation_and_snapshots(self):
        host, mac, phone = pair()
        mac.publish(board_event())
        phone.select(CHAT, "s1"); exchange(mac, phone)
        mac.publish({"event": "scheduled", "chat": CHAT, "scheduled": []})
        phone.select(OTHER, "s2"); exchange(mac, phone)
        self.assertNotIn("scheduled", mac.view["controls"])
        self.assertEqual(mac.view["controls"]["tasks"]["teams"][0]["chat"], TEAM)
        self.assertEqual(mac._snapshot()["controls"]["tasks"]["teams"][0]["chat"], TEAM)
        # A tasks_board carries no chat: a device with another chat selected still gets it.
        self.assertIsNotNone(mac.publish(board_event(running=2)))
        self.assertEqual(mac.view["controls"]["tasks"]["running"], 2)

    def test_team_tasks_take_the_selected_teams_roster_and_board_membership(self):
        host, mac, phone = pair()
        phone.select(CHAT, "s1"); exchange(mac, phone)
        mac.publish(TEAM_PANEL)
        mac.publish(team_tasks_event())
        value = mac.view["controls"]["teamTasks"]
        self.assertEqual((value["version"], value["enabled"], value["onBoard"], value["held"]), (1, True, False, 1))
        self.assertEqual([m["id"] for m in value["members"]], ["m1", "m2"])
        self.assertEqual(set(value["members"][0]), {"id", "name", "choice", "route", "status"})
        member, board, done = value["tasks"]
        self.assertEqual((member["ownerName"], member["pins"], member["source"], member["delivery"]), ("Luna", 1, "member", None))
        # Pin ids cross so a companion can unpin; labels are bounded.
        self.assertEqual(member["pinned"], [{"id": "p1", "kind": "", "label": ""}])
        self.assertEqual((board["delivery"], board["created"] if "created" in board else None), ("held", None))
        self.assertEqual(len(board["detail"]), 1000)
        self.assertEqual(board["references"], [{"id": "4f" * 16, "kind": "file", "name": "a.txt", "size": 1}])
        self.assertEqual((done["completedAt"], done["updated"], done["ownerName"]), (EPOCH, EPOCH, "Sol"))
        self.assertNotIn("/private", json.dumps(mac._snapshot()))
        self.assertEqual(value["counts"]["unassigned"], 1)
        # The board puts this chat on it: the panel follows without a new team_tasks.
        event = board_event(); event["teams"][0]["chat"] = CHAT
        mac.publish(event)
        self.assertTrue(mac.view["controls"]["teamTasks"]["onBoard"])
        # A renamed member renames the rows' owners.
        renamed = json.loads(json.dumps(TEAM_PANEL)); renamed["team"]["members"][1]["name"] = "Nova"
        mac.publish(renamed)
        self.assertEqual(mac.view["controls"]["teamTasks"]["tasks"][0]["ownerName"], "Nova")
        # Another chat selected: chat-bound, so it is cleared; tasks stays.
        phone.select(OTHER, "s2"); exchange(mac, phone)
        self.assertNotIn("teamTasks", mac.view["controls"])
        self.assertIsNone(mac.publish(team_tasks_event()))
        mac.publish({"event": "team", "chat": OTHER, "team": None})
        self.assertIsNone(mac.view["controls"]["teamTasks"])
        self.assertIn("tasks", mac.view["controls"])

    def test_team_tasks_fit_their_frame_with_every_row_identity(self):
        host, mac, phone = pair()
        phone.select(CHAT, "s1"); exchange(mac, phone)
        mac.publish(TEAM_PANEL)
        rows = [{"id": f"r{index}", "title": "t" * 200, "owner": "m1", "status": "pending", "source": "user", "delivery": {"state": "held"},
                 "detail": "😀" * 8000, "updated": ISO, "references": [{"id": f"f{n}", "kind": "file", "name": "n" * 255, "path": "/private/x", "size": 1} for n in range(8)]}
                for index in range(60)]
        projected = mac.publish(team_tasks_event(rows))
        self.assertLessEqual(size(projected), TEAM_TASKS_BYTES)
        self.assertEqual([row["id"] for row in projected["value"]["tasks"]], [row["id"] for row in rows])
        self.assertNotIn("/private", json.dumps(projected))

    def test_every_global_action_maps_to_its_host_command(self):
        host, mac, phone = pair()
        cases = [
            ("remote_tasks", {}, {"command": "tasks_subscribe"}),
            ("task_give", {"task": TASK, "team": TEAM, "owner": "m1"}, {"command": "task_give", "task": TASK, "team": TEAM, "owner": "m1"}),
            ("task_take_back", {"task": "t1", "team": TEAM}, {"command": "task_take_back", "task": "t1", "team": TEAM}),
            ("task_delete", {"task": TASK}, {"command": "task_delete", "task": TASK}),
            ("task_delete", {"task": "t1", "team": TEAM}, {"command": "task_delete", "task": "t1", "team": TEAM}),
            ("task_send_now", {"team": TEAM}, {"command": "task_send_now", "team": TEAM}),
            ("task_assign", {"team": TEAM, "task": "t1", "owner": "m2", "expectedOwner": "m1"},
             {"command": "remote_team_task_user", "chat": TEAM, "id": TEAM, "task": "t1", "owner": "m2", "expectedOwner": "m1"}),
            ("board_add", {"team": TEAM}, {"command": "board_add", "chat": TEAM}),
            ("board_remove", {"team": TEAM}, {"command": "board_remove", "chat": TEAM}),
            ("board_limit", {"limit": None}, {"command": "board_limit", "limit": None}),
            ("board_limit", {"limit": 4}, {"command": "board_limit", "limit": 4}),
            ("task_create", {"title": "T", "uploads": ["ab" * 16], "links": [{"url": "https://x.test"}], "team": TEAM, "owner": "m1"},
             {"command": "remote_task_create", "title": "T", "uploads": ["ab" * 16], "links": [{"url": "https://x.test"}], "team": TEAM, "owner": "m1"}),
            ("task_update", {"task": TASK, "expectedUpdated": EPOCH, "title": "New"},
             {"command": "remote_task_update", "task": TASK, "expectedUpdated": EPOCH, "title": "New"}),
            ("team_create", {"name": "Crew", "folders": ["/w"], "approvalMode": "manual", "members": [{"choice": "a|b"}]},
             {"command": "remote_team_create", "name": "Crew", "folders": ["/w"], "approvalMode": "manual", "members": [{"choice": "a|b"}]}),
            ("task_upload_drop", {"upload": "ab" * 16}, {"command": "remote_task_upload_drop", "upload": "ab" * 16}),
            ("remote_tasks_archive", {}, {"command": "remote_tasks_archive"}),
            ("archive_clear", {}, {"command": "archive_clear"}),
            ("team_folders", {"team": TEAM, "folders": ["/work/lib"]},
             {"command": "team_folders", "chat": TEAM, "folders": ["/work/lib"], "removeOnly": True}),
        ]
        for action, arguments, expected in cases:
            with self.subTest(action=action, arguments=arguments):
                request = uuid.uuid4().hex
                # Global: no chat is selected and none is named.
                ack = self.control(phone, mac, action, arguments, request=request)
                self.assertTrue(ack["ok"], ack)
                self.assertEqual(host.commands[-1], {**expected, "request": request})
        self.assertEqual(self.control(phone, mac, "remote_tasks")["result"], {"version": 1})

    def test_actions_refuse_bad_arguments_before_the_host(self):
        host, mac, phone = pair()
        refused = [
            ("task_give", {"task": TASK, "team": TEAM, "extra": 1}, "Unexpected control fields"),
            ("task_give", {"task": "t1", "team": TEAM}, "This task no longer exists."),
            ("task_give", {"task": TASK, "team": "nope"}, "Choose a Team on the board."),
            ("task_send_now", {}, "Choose a Team on the board."),
            ("board_limit", {}, "Choose no limit or 1 to 16."),
            ("board_limit", {"limit": 17}, "Choose no limit or 1 to 16."),
            ("board_limit", {"limit": True}, "Choose no limit or 1 to 16."),
            ("board_approve", {"team": TEAM, "approval": APPROVAL, "allow": 1}, "approval must be exactly true or false"),
            ("task_create", {"title": "T", "uploads": ["/etc/passwd"]}, "Invalid attachment handles"),
            ("task_create", {"title": "T", "links": [{"url": "https://x.test", "path": "/x"}]}, "Links must start with http:// or https://."),
            ("task_create", {"title": "T", "owner": "m1"}, "Choose a Team on the board."),
            ("task_create", {"title": "x" * 70000}, "Control request too large"),
            ("task_update", {"task": TASK, "expectedUpdated": ISO}, "This task changed. Try again with the latest version."),
            ("task_assign", {"team": TEAM, "task": "t1", "owner": "m2"}, "This task changed. Try again with the latest assignment."),
            ("team_create", {"name": "Crew", "folders": "/w", "approvalMode": "manual", "members": []}, "Choose folders that exist."),
            ("team_create", {"name": "Crew", "folders": ["/w"], "approvalMode": "admin", "members": []}, "Choose an approval mode."),
            ("team_create", {"name": "Crew", "folders": ["/w"], "approvalMode": "manual", "members": [{"x": "y" * 190000}]}, "Control request too large"),
            ("task_upload_begin", {"upload": "ab" * 16, "chat": CHAT}, "Unexpected control fields"),
        ]
        for action, arguments, error in refused:
            with self.subTest(action=action, arguments=arguments):
                ack = self.control(phone, mac, action, arguments)
                self.assertFalse(ack["ok"])
                self.assertEqual(ack["error"], error)
        self.assertEqual(host.commands, [])
        # A chat-bound inspector control still needs the selected chat.
        ack = self.control(phone, mac, "team_task_user", {"title": "Add"}, chat=CHAT)
        self.assertEqual(ack["error"], "Select this chat before using its controls")

    def test_team_task_user_is_the_selected_chats_inspector_control(self):
        host, mac, phone = pair()
        phone.select(CHAT, "s1"); exchange(mac, phone)
        request = uuid.uuid4().hex
        self.assertTrue(self.control(phone, mac, "team_task_user", {"task": "t1", "expectedOwner": "", "status": "completed"},
                                     chat=CHAT, request=request)["ok"])
        self.assertEqual(host.commands[-1], {"command": "remote_team_task_user", "id": CHAT, "chat": CHAT, "request": request,
                                             "task": "t1", "expectedOwner": "", "status": "completed"})

    def test_board_approve_checks_the_panels_pending_approval_and_answers_repeats(self):
        host, mac, phone = pair()
        arguments = {"team": TEAM, "approval": APPROVAL, "allow": True}
        self.assertEqual(self.control(phone, mac, "board_approve", arguments)["error"], "This approval is no longer pending.")
        mac.publish(board_event())
        self.assertEqual(self.control(phone, mac, "board_approve", {**arguments, "approval": "34" * 16})["error"],
                         "This approval is no longer pending.")
        ack = self.control(phone, mac, "board_approve", arguments)
        self.assertEqual(ack["result"], {"allow": True})
        self.assertEqual(host.commands, [{"command": "approve", "chat": TEAM, "id": APPROVAL, "allow": True}])
        again = self.control(phone, mac, "board_approve", {**arguments, "allow": False})
        self.assertEqual(again["result"], {"allow": True, "duplicate": True})
        self.assertEqual(len(host.commands), 1)

    def test_command_output_never_carries_a_chat_for_global_actions(self):
        self.assertNotIn("chat", command({"action": "task_send_now", "arguments": {"team": TEAM}, "chat": CHAT}, "r"))


class HostTests(Fixture):
    """Through the real ChatHost and Tasks board."""

    def setUp(self):
        super().setUp()
        self.mac = MacBridge(self.host.handle, "tasks-remote", auto_accept=True)
        def emit(event):
            self.events.append(event)
            self.mac.publish(event)
        self.host._emit = emit
        self.phone = PhoneClient("tasks-remote")
        self.phone.start(); exchange(self.mac, self.phone)
        self.workspace = self.folder("app")
        self.host.workspaces.remember(self.workspace, require_available=False)

    def control(self, action, arguments=None, chat=None):
        request = uuid.uuid4().hex
        params = {"requestId": request, "action": action, "arguments": arguments or {}}
        if chat: params["chat"] = chat
        self.phone._send("chat.control", params)
        exchange(self.mac, self.phone)
        return self.phone.acks[request]

    def ok(self, action, arguments=None, chat=None):
        ack = self.control(action, arguments, chat)
        self.assertTrue(ack["ok"], ack)
        return ack.get("result")

    def upload(self, data, name="shot.png", action="task_upload", chat=None):
        token = uuid.uuid4().hex
        self.ok(action + "_begin", {"upload": token, "name": name, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}, chat)
        self.ok(action + "_chunk", {"upload": token, "offset": 0, "data": base64.b64encode(data).decode()}, chat)
        self.ok(action + "_finish", {"upload": token}, chat)
        return token

    def panel(self):
        return self.mac.view["controls"]["tasks"]

    def test_board_through_the_companion(self):
        self.assertEqual(self.ok("remote_tasks"), {"version": 1})
        self.assertEqual(self.panel()["inbox"], [])
        self.assertEqual(self.ok("remote_options")["version"], 5)
        # A task with a photo and a link; the staged upload goes once copied in.
        token = self.upload(PNG)
        created = self.ok("task_create", {"title": "Fix the login", "detail": "It fails", "workspace": self.workspace,
                                          "uploads": [token], "links": [{"url": "https://example.com/1", "name": "Issue"}]})["task"]
        self.assertEqual(self.panel()["created"], created)
        task = self.panel()["inbox"][0]
        self.assertEqual((task["id"], task["title"], task["workspace"]["path"]), (created, "Fix the login", self.workspace))
        self.assertEqual([ref["kind"] for ref in task["references"]], ["image", "link"])
        self.assertNotIn("path", task["references"][0])
        self.assertNotIn(str(self.root / "tasks"), json.dumps(self.mac._snapshot()))
        self.assertEqual(self.host.remote_files.rows, {})
        self.assertTrue(self.host.board.inbox[0]["references"][0]["path"].startswith(str(self.root)))
        # A folder the Mac never offered is refused.
        self.assertEqual(self.control("task_create", {"title": "Elsewhere", "workspace": str(self.root / "secret")})["error"],
                         "Choose folders that exist.")
        # Edits carry the panel's whole seconds; an old one is refused.
        self.assertEqual(self.control("task_update", {"task": created, "expectedUpdated": task["updated"] - 5, "title": "Old"})["error"],
                         "This task changed. Try again with the latest version.")
        self.assertEqual(self.ok("task_update", {"task": created, "expectedUpdated": task["updated"], "title": "Fix the sign-in"}), {})
        self.assertEqual(self.panel()["inbox"][0]["title"], "Fix the sign-in")
        # A Team from a workspace the Mac offered, then the task given to it.
        members = [{"choice": self.host.models[0]["id"], "name": "Sol"}, {"choice": self.host.models[1]["id"], "name": "Luna"}]
        self.assertEqual(self.control("team_create", {"name": "Crew", "folders": [str(self.root / "secret")], "approvalMode": "manual",
                                                      "members": members})["error"], "Choose folders that exist.")
        team = self.ok("team_create", {"name": "Crew", "folders": [self.workspace], "approvalMode": "manual", "members": members})["chat"]
        row = next(item for item in self.panel()["teams"] if item["chat"] == team)
        self.assertEqual((row["title"], [m["name"] for m in row["members"]]), ("Crew", ["Sol", "Luna"]))
        owner = row["members"][1]["id"]
        self.ok("board_limit", {"limit": 1})
        self.assertEqual(self.panel()["limit"], 1)
        self.ok("task_give", {"task": created, "team": team, "owner": owner})
        self.idle(team)
        self.assertEqual(self.panel()["inbox"], [])
        given = next(item for item in self.service(team).chat["teamTasks"] if item["id"] == created)
        self.assertEqual(given["delivery"]["state"], "sent")
        posted = next(entry for entry in self.users(team) if entry.get("tasks"))
        self.assertTrue(project_entry(posted)["fromTasks"])
        # Assign through the board; a stale expected owner answers the control.
        self.assertEqual(self.control("task_assign", {"team": team, "task": created, "owner": "", "expectedOwner": "nobody"})["error"],
                         "This task changed. Try again with the latest assignment.")
        self.ok("task_assign", {"team": team, "task": created, "owner": "", "expectedOwner": owner})
        self.assertEqual(next(item for item in self.rows(team) if item["id"] == created)["owner"], "")
        # The inspector's own board, on the selected Team chat.
        self.phone.select(team, "select-team"); exchange(self.mac, self.phone)
        self.ok("remote_inspect", chat=team)
        inspector = self.mac.view["controls"]["teamTasks"]
        self.assertTrue(inspector["enabled"] and inspector["onBoard"])
        self.assertEqual([m["name"] for m in inspector["members"]], ["Sol", "Luna"])
        self.assertIn(created, [item["id"] for item in inspector["tasks"]])
        self.assertIn("tasks", self.mac.view["controls"])
        self.ok("team_task_user", {"title": "Check the logs"}, chat=team)
        self.assertIn("Check the logs", [item["title"] for item in self.mac.view["controls"]["teamTasks"]["tasks"]])
        self.assertEqual(self.control("team_task_user", {"title": "Check the logs"}, chat=team)["error"],
                         "That task already exists. Open its chip to reassign it.")
        # Finishing it lands in the archive.
        self.ok("team_task_user", {"task": created, "expectedOwner": "", "status": "completed"}, chat=team)
        archive = self.ok("remote_tasks_archive")["rows"]
        self.assertEqual((archive[0]["id"], archive[0]["team"]), (created, "Crew"))
        self.assertIsInstance(archive[0]["completedAt"], int)

    def test_task_uploads_and_chat_uploads_never_cross(self):
        chat = self.team("Crew")
        self.phone.select(chat, "select"); exchange(self.mac, self.phone)
        task_token = self.upload(PNG)
        chat_token = self.upload(PNG, action="remote_upload", chat=chat)
        refused = self.control("remote_send", {"text": "look", "uploads": [task_token]}, chat=chat)
        self.assertEqual(refused["error"], "Upload expired or belongs to another chat. Attach the file again.")
        refused = self.control("task_create", {"title": "Mixed", "uploads": [chat_token]})
        self.assertEqual(refused["error"], "Upload expired or belongs to another chat. Attach the file again.")
        self.assertEqual(self.control("task_upload_drop", {"upload": chat_token})["error"], "Upload belongs to another chat")
        self.assertEqual(self.ok("task_upload_drop", {"upload": task_token}), {})
        self.assertEqual(set(self.host.remote_files.rows), {chat_token})

    def test_refusals_are_the_boards_own_text(self):
        self.ok("remote_tasks")
        self.assertEqual(self.control("task_give", {"task": TASK, "team": TEAM})["error"], "This task is no longer in the Inbox.")
        self.assertEqual(self.control("task_send_now", {"team": TEAM})["error"], "Choose a Team on the board.")
        self.assertEqual(self.control("task_create", {"title": "   "})["error"], "Give the task a title of at most 200 characters.")

    def test_a_companion_takes_a_teams_own_folders_away_and_clears_the_archive(self):
        self.ok("remote_tasks")
        library = self.folder("lib")
        self.host.workspaces.remember(library, require_available=False)
        members = [{"choice": self.host.models[0]["id"], "name": "Sol", "responsibility": "Review the changes"},
                   {"choice": self.host.models[1]["id"], "name": "Luna", "responsibility": "Write the code"}]
        team = self.ok("team_create", {"name": "Crew", "folders": [self.workspace, library], "approvalMode": "manual", "members": members})["chat"]
        row = next(item for item in self.panel()["teams"] if item["chat"] == team)
        # The primary is the Team's place, not its own folder; the second is.
        self.assertEqual([(item["path"], item.get("own", False)) for item in row["folders"]], [(self.workspace, False), (library, True)])
        self.assertEqual([member["responsibility"] for member in row["members"]], ["Review the changes", "Write the code"])
        # A companion may not add a folder, only take its own away.
        other = self.folder("other")
        self.assertEqual(self.control("team_folders", {"team": team, "folders": [library, other]})["error"],
                         "Add folders to a Team in Provider Hub on your Mac.")
        self.assertEqual(self.service(team).chat["folders"], [library])
        self.assertEqual(self.ok("team_folders", {"team": team, "folders": []}), {})
        self.assertNotIn("folders", self.service(team).chat)
        row = next(item for item in self.panel()["teams"] if item["chat"] == team)
        self.assertEqual([item["path"] for item in row["folders"]], [self.workspace])
        # The archive's Clear empties it; the Team keeps its own tasks.
        self.host.board.archive.append({"id": "done", "title": "Old", "team": "Crew", "completedAt": "2026-01-01T00:00:00+00:00"})
        self.assertEqual(len(self.ok("remote_tasks_archive")["rows"]), 1)
        self.assertEqual(self.ok("archive_clear"), {})
        self.assertEqual(self.ok("remote_tasks_archive")["rows"], [])
        self.assertEqual(self.panel()["archived"], 0)


if __name__ == "__main__":
    unittest.main()
