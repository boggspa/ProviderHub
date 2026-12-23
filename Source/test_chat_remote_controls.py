"""Control commands cross the authenticated channel without widening host authority."""
import json
import shutil
import subprocess
import unittest
import tempfile
import time
from pathlib import Path

from chat_remote import exchange, project_event
from chat_remote_controls import command, bounded
from test_chat_remote import pair, CHAT


class ControlTests(unittest.TestCase):
    def test_companion_brand_resources_match_desktop_verbatim(self):
        root = Path(__file__).resolve().parent.parent
        resources = root / "Packages/ProviderHubRemote/Sources/ProviderHubRemote/Resources"
        self.assertEqual((root / "Source/provider_branding.json").read_bytes(), (resources / "provider_branding.json").read_bytes(), "Sync the companion branding resource after changing desktop branding")
        expected = list((root / "Source/provider-logos").glob("*.png"))
        for asset in expected:
            self.assertEqual(asset.read_bytes(), (resources / "provider-logos" / asset.name).read_bytes(), asset.name)
        self.assertEqual({p.name for p in expected}, {p.name for p in (resources / "provider-logos").glob("*.png")})

    def test_private_state_is_omitted_from_models_team_and_processes(self):
        catalogue = project_event({"event": "catalogue", "models": [{"id": "route|opaque", "label": "Sol", "account": "secret", "scope": "secret", "apiKey": "secret"}]})
        self.assertEqual(catalogue["value"], [{"id": "route|opaque", "label": "Sol"}])
        team = project_event({"event": "team", "chat": CHAT, "team": {"enabled": True, "messages": ["secret"], "members": [
            {"id": "member", "name": "Sol", "choice": "route|opaque", "account": "secret", "messages": ["secret"], "pendingChange": {"name": "New", "apiKey": "secret"}}]}})
        self.assertNotIn("secret", json.dumps(team))
        processes = project_event({"event": "processes", "chat": CHAT, "processes": [{"id": "p", "command": "pytest", "output": "pass", "environment": {"TOKEN": "secret"}}]})
        self.assertNotIn("secret", json.dumps(processes))

    def test_panel_lanes_reach_the_companion_without_briefs(self):
        """docs/chat-panel.md: a lane's rows carry their dispatch and the team
        control a slim ledger, so the companion draws each lane as one card."""
        from chat_remote import project_entry
        row = project_entry({"id": "r1", "kind": "assistant", "text": "Reading", "memberID": "m2", "dispatchID": "d1"})
        self.assertEqual(row["dispatchID"], "d1")
        self.assertNotIn("dispatchID", project_entry({"id": "r2", "kind": "assistant", "text": "Lead", "memberID": "m1"}))
        ledger = [{"id": f"d{i}", "from": "m1", "fromName": "Opus", "to": "m2", "toName": "Sol", "task": "t", "taskTitle": "T" * 400,
                   "brief": "secret brief", "status": "done", "time": 1.0, "ended": 2.0, "evidence": True, "reported": ["m1"]} for i in range(40)]
        ledger[0]["status"] = "working"
        value = project_event({"event": "team", "chat": CHAT, "team": {"enabled": True, "members": [], "dispatches": ledger}})["value"]
        lanes = value["dispatches"]
        self.assertNotIn("secret brief", json.dumps(value))
        self.assertEqual(lanes[0]["id"], "d0", "a running lane stays however old")
        self.assertEqual([lane["id"] for lane in lanes[1:]], [f"d{i}" for i in range(16, 40)])
        self.assertEqual(set(lanes[1]), {"id", "from", "fromName", "to", "toName", "task", "taskTitle", "status", "time", "ended", "evidence"})
        self.assertEqual(len(lanes[1]["taskTitle"]), 160)
        self.assertNotIn("dispatches", project_event({"event": "team", "chat": CHAT, "team": {"enabled": True, "members": []}})["value"],
                         "a Team publishes no ledger")

    def test_all_twelve_members_survive_verbose_roster_projection(self):
        event = {"event": "team", "team": {"enabled": True, "members": [
            {"id": str(i), "name": "Member " + str(i), "choice": "codex/sol|", "responsibility": "😀" * 2000,
             "nextStep": "x" * 1000, "status": "working"} for i in range(12)]}}
        value = project_event(event)["value"]
        self.assertEqual([m["id"] for m in value["members"]], list(map(str, range(12))))
        self.assertEqual([m["responsibility"] for m in value["members"]], ["😀" * 2000] * 12)

    def test_all_twelve_member_activity_rows_survive_projection(self):
        rows = [{"id": str(i), "name": f"Member {i}", "status": "working"} for i in range(12)]
        value = project_event({"event": "remote_activity", "chat": CHAT, "rows": rows})["value"]
        self.assertEqual([row["id"] for row in value["rows"]], list(map(str, range(12))))

    def test_browser_tab_list_keeps_selected_identity_ahead_of_large_pages(self):
        tabs = [{"tab_id": f"tab-{i}", "title": "😀" * 1000, "url": "https://example.com/" + "x" * 4000}
                for i in range(70)]
        projected = project_event({"event": "remote_browser", "chat": CHAT, "tool": "browser_list", "request": "req",
                                   "details": {"pages": tabs, "tabs": tabs, "selected_tab_id": "tab-69"}})
        self.assertEqual(projected["panel"], "browser")
        self.assertEqual(projected["alsoPanel"], "browserTabs")
        value = projected["value"]
        self.assertEqual(value["request"], "req")
        self.assertEqual(value["details"]["selected_tab_id"], "tab-69")
        self.assertEqual(value["details"]["tabs"][0]["tab_id"], "tab-69")
        self.assertTrue(value["details"]["truncated"])
        self.assertLess(len(json.dumps(projected, ensure_ascii=False).encode()), 16000)

    def test_preview_retains_request_and_tab_without_breaking_legacy_preview(self):
        modern = project_event({"event": "remote_browser_preview", "chat": CHAT, "image": "YWJj", "request": "req",
                                "tab_id": "tab-1", "navigation_id": 3})
        self.assertEqual(modern["value"], {"image": "YWJj", "request": "req", "tab_id": "tab-1", "navigation_id": 3})
        legacy = project_event({"event": "remote_browser_preview", "chat": CHAT, "image": "YWJj"})
        self.assertEqual(legacy["value"], "YWJj")

    def test_authenticated_controls_are_deduplicated_and_bound_to_selection(self):
        host, mac, phone = pair()
        phone.select(CHAT, "select"); exchange(mac, phone)
        params = {"chat": CHAT, "action": "configure", "arguments": {"approvalMode": "accept_edits", "expectedWorkspace": "/work"}, "requestId": "config"}
        phone._send("chat.control", params); exchange(mac, phone)
        self.assertTrue(phone.acks["config"]["ok"])
        self.assertEqual(host.commands[-1], {"command": "configure", "chat": CHAT, "id": CHAT, "request": "config", "approvalMode": "accept_edits", "expectedWorkspace": "/work"})
        phone._send("chat.control", params); exchange(mac, phone)
        self.assertEqual(len(host.commands), 2)
        phone._send("chat.control", {**params, "chat": "cd" * 16, "requestId": "wrong"}); exchange(mac, phone)
        self.assertFalse(phone.acks["wrong"]["ok"])

    def test_control_fields_cannot_inject_global_or_native_commands(self):
        for action, args in [("shutdown", {}), ("native_result", {}), ("remote_revoke", {}),
                             ("configure", {"approvalMode": "yolo"}), ("configure", {"expectedWorkspace": "/work", "workspace": "/other"}),
                             ("side_send", {"text": "hello"}), ("remote_browser", {"tool": "run_shell", "arguments": {}})]:
            with self.subTest(action=action, args=args), self.assertRaises(ValueError):
                command({"action": action, "arguments": args, "chat": CHAT}, "request")

    def test_rail_menu_rename_and_delete_name_their_chat_and_nothing_else(self):
        # Extension 9: the rail's menu may rename or delete any chat, so the
        # command carries that chat's exact id and a checked title, no more.
        self.assertEqual(command({"action": "rename", "arguments": {"title": "Renamed"}, "chat": CHAT}, "r"),
                         {"command": "rename", "id": CHAT, "chat": CHAT, "request": "r", "title": "Renamed"})
        self.assertEqual(command({"action": "delete", "arguments": {}, "chat": CHAT}, "d"),
                         {"command": "delete", "id": CHAT, "chat": CHAT, "request": "d"})
        bad = [({"action": "rename", "arguments": {"title": "   "}, "chat": CHAT}),
               ({"action": "rename", "arguments": {"title": "x" * 121}, "chat": CHAT}),
               ({"action": "rename", "arguments": {"title": 7}, "chat": CHAT}),
               ({"action": "rename", "arguments": {}, "chat": CHAT}),
               ({"action": "rename", "arguments": {"title": "ok", "workspace": "/x"}, "chat": CHAT}),
               ({"action": "delete", "arguments": {"title": "ok"}, "chat": CHAT}),
               ({"action": "delete", "arguments": {}, "chat": "not-a-chat"})]
        for params in bad:
            with self.subTest(params=params), self.assertRaises(ValueError):
                command(params, "request")

    def test_rail_menu_renames_a_chat_that_is_not_selected(self):
        host, mac, phone = pair()
        other = "cd" * 16
        phone.select(CHAT, "select"); exchange(mac, phone)
        phone._send("chat.control", {"chat": other, "action": "rename", "arguments": {"title": "Renamed"}, "requestId": "rename-other"})
        exchange(mac, phone)
        self.assertTrue(phone.acks["rename-other"]["ok"])
        self.assertEqual(host.commands[-1], {"command": "rename", "id": other, "chat": other, "request": "rename-other", "title": "Renamed"})
        # Other controls still need the selected chat.
        phone._send("chat.control", {"chat": other, "action": "configure", "arguments": {"expectedWorkspace": "/work"}, "requestId": "config-other"})
        exchange(mac, phone)
        self.assertFalse(phone.acks["config-other"]["ok"])

    def test_snapshots_keep_controls_and_selection_clears_owned_panels(self):
        host, mac, phone = pair()
        phone.select(CHAT, "select"); exchange(mac, phone)
        mac.publish({"event": "team", "chat": CHAT, "team": {"enabled": True, "members": [{"id": "m", "name": "Sol"}]}})
        self.assertEqual(mac._snapshot()["controls"]["team"]["members"][0]["name"], "Sol")
        self.assertIsNone(mac.publish({"event": "team", "chat": "cd" * 16, "team": {"members": []}}))
        phone.select("cd" * 16, "second"); exchange(mac, phone)
        self.assertNotIn("team", mac._snapshot()["controls"])
        self.assertEqual(mac._snapshot()["controls"]["version"], 1)

    def test_adversarial_unicode_panels_fit_encrypted_snapshot(self):
        host, mac, phone = pair()
        huge = '\x00\\"😀' * 20000
        events = [
            {"event": "catalogue", "models": [{"id": str(i), "label": huge} for i in range(256)]},
            {"event": "team", "team": {"members": [{"id": str(i), "name": huge, "responsibility": huge} for i in range(12)]}},
            {"event": "side", "side": {"id": CHAT, "entries": [{"kind": "assistant", "text": huge} for _ in range(30)]}},
            {"event": "agents", "agents": [{"id": CHAT, "entries": [{"text": huge}]} for _ in range(8)]},
            {"event": "processes", "processes": [{"id": str(i), "output": huge} for i in range(32)]},
            {"event": "git_changes", "changes": {"files": [{"path": huge, "diff": huge} for _ in range(64)]}},
            {"event": "remote_browser", "text": huge, "details": {"nodes": [{"text": huge} for _ in range(256)]}},
        ]
        for event in events:
            projected = mac.publish(event)
            self.assertLess(len(json.dumps(projected, ensure_ascii=False).encode()), 180000 if event["event"] == "team" else 18000)
        snapshot = mac._snapshot()
        self.assertLess(len(json.dumps(snapshot, ensure_ascii=False).encode()), 120000)
        mac._emit("session.snapshot", snapshot)
        exchange(mac, phone)

    def test_every_helper_keeps_who_it_works_for_and_on_what(self):
        huge = "\\\"😀" * 4000
        agents = [{"id": f"{i:032x}", "label": "Sonnet", "route": "claude/sonnet", "status": "working", "memberID": f"m{i}", "task": "Look it up " + huge,
                   "account": "secret", "entries": [{"id": f"e{n}", "kind": "assistant", "text": huge} for n in range(12)]} for i in range(8)]
        event = project_event({"event": "agents", "chat": CHAT, "agents": agents})
        self.assertLess(len(json.dumps(event, ensure_ascii=False).encode()), 11000)
        self.assertEqual([(row["id"], row["status"], row["memberID"]) for row in event["value"]], [(a["id"], "working", a["memberID"]) for a in agents])
        self.assertTrue(all(row["task"].startswith("Look it up") and "account" not in row for row in event["value"]))
        solo = project_event({"event": "agents", "chat": CHAT, "agents": [{"id": CHAT, "label": "Sonnet", "status": "done", "memberID": None, "task": "Look it up", "entries": [{"id": "e", "text": "Found."}]}]})
        self.assertEqual((solo["value"][0]["task"], solo["value"][0]["entries"][0]["text"]), ("Look it up", "Found."))

    def test_a_verbose_member_keeps_its_rank_and_status(self):
        huge = "\\\"😀" * 4000
        members = [{"id": str(i), "name": "Sol", "responsibility": huge, "nextStep": huge, "waitReason": huge, "failureReason": huge,
                    "status": "needs_input", "rank": "boss" if i == 0 else "member"} for i in range(12)]
        team = project_event({"event": "team", "chat": CHAT, "team": {"enabled": True, "members": members}})["value"]
        self.assertEqual([(m["rank"], m["status"]) for m in team["members"]], [("boss", "needs_input")] + [("member", "needs_input")] * 11)

    def test_a_failed_turn_is_tried_again_in_the_selected_chat_only(self):
        host, mac, phone = pair()
        phone.select(CHAT, "select"); exchange(mac, phone)
        phone._send("chat.control", {"chat": CHAT, "action": "retry", "arguments": {}, "requestId": "retry"}); exchange(mac, phone)
        self.assertEqual(host.commands[-1], {"command": "retry", "id": CHAT, "chat": CHAT, "request": "retry"})
        for chat, arguments in (("cd" * 16, {}), (CHAT, {"text": "something else"})):
            phone._send("chat.control", {"chat": chat, "action": "retry", "arguments": arguments, "requestId": "no-" + chat[:2]}); exchange(mac, phone)
            self.assertFalse(phone.acks["no-" + chat[:2]]["ok"])

    def test_team_panels_name_the_request_they_answer(self):
        # A companion waits for the panel that answers its own change; every
        # other Team update arrives without a request, as before.
        team = {"enabled": True, "members": [{"id": "m", "name": "Sol"}]}
        answer = project_event({"event": "team", "chat": CHAT, "request": "team-1", "team": team, "notice": "Wait for the active work to stop."})
        self.assertEqual((answer["panel"], answer["request"], answer["notice"]), ("team", "team-1", "Wait for the active work to stop."))
        cleared = project_event({"event": "team", "chat": CHAT, "request": "team-2", "team": None, "notice": "Select the owning chat."})
        self.assertEqual((cleared["value"], cleared["request"]), (None, "team-2"))
        for request in (None, "", 7, "x" * 129):
            with self.subTest(request=request):
                self.assertNotIn("request", project_event({"event": "team", "chat": CHAT, "request": request, "team": team}))
        self.assertNotIn("request", project_event({"event": "processes", "chat": CHAT, "request": "p", "processes": []}))
        options = project_event({"event": "remote_options", "workspaces": [], "host": {}})
        self.assertEqual(options["value"]["version"], 6)

    def test_git_status_is_a_remote_command_and_the_header_panel(self):
        self.assertEqual(command({"action": "git_status", "arguments": {}, "chat": CHAT}, "git"),
                         {"command": "git_status", "id": CHAT, "chat": CHAT, "request": "git"})
        with self.assertRaises(ValueError):
            command({"action": "git_status", "arguments": {"workspace": "/elsewhere"}, "chat": CHAT}, "git")
        with self.assertRaises(ValueError):
            command({"action": "git_status", "arguments": {}}, "git")
        status = {"files": 14062, "added": 252, "deleted": 81, "ahead": 1057, "behind": None, "upstream": None,
                  "branch": "main", "root": "/private/path", "token": "secret"}
        projected = project_event({"event": "git_status", "chat": CHAT, "workspace": "/Users/x/BF2-Rework", "status": status})
        self.assertEqual((projected["event"], projected["chat"], projected["panel"]), ("control", CHAT, "git"))
        self.assertEqual(projected["value"], {"branch": "main", "files": 14062, "added": 252, "deleted": 81, "ahead": 1057,
                                              "behind": None, "upstream": None})
        odd = project_event({"event": "git_status", "chat": CHAT, "status": {"branch": "b" * 400, "files": -3, "added": "9",
                                                                           "ahead": True, "behind": 2, "upstream": "origin/" + "u" * 400}})["value"]
        self.assertEqual((len(odd["branch"]), odd["files"], odd["added"], odd["deleted"], odd["ahead"], odd["behind"], len(odd["upstream"])),
                         (160, 0, 0, 0, 0, 2, 160))
        self.assertIsNone(project_event({"event": "git_status", "chat": CHAT, "status": None})["value"])

    @unittest.skipUnless(shutil.which("git"), "git is not installed")
    def test_production_host_answers_a_remote_git_status_for_the_selected_chat(self):
        from chat_sessions import ChatHost
        from chat_runtime import ChatStore
        from chat_remote_controls import project
        from test_chat_runtime import FakeTransport
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            work = root / "work"
            work.mkdir()
            subprocess.run(["git", "init", "-q", str(work)], check=True)
            subprocess.run(["git", "-C", str(work), "symbolic-ref", "HEAD", "refs/heads/main"], check=True)
            (work / "notes.txt").write_text("water height\n")
            events = []
            host = ChatHost(ChatStore(root / "store", lock=False), FakeTransport([]), events.append,
                            child_factory=lambda: FakeTransport([]))
            host.models = FakeTransport([]).catalogue()
            host.handle({"command": "create", "choice": host.models[0]["id"], "workspace": str(work)})
            chat = host.view_id
            try:
                host.handle(command({"chat": chat, "action": "git_status", "arguments": {}}, "git"))
                deadline = time.monotonic() + 5
                while not any(e.get("event") == "git_status" for e in events) and time.monotonic() < deadline: time.sleep(.01)
                event = next(e for e in events if e.get("event") == "git_status")
                self.assertEqual(event["chat"], chat)
                panel = project(event, lambda entry: entry)
                self.assertEqual(panel["panel"], "git")
                self.assertEqual((panel["value"]["branch"], panel["value"]["files"], panel["value"]["upstream"]), ("main", 1, None))
            finally: host.shutdown()

    def test_bounded_values_remain_valid_json(self):
        value = bounded({"files": [{"diff": "\\" * 50000} for _ in range(64)]}, 10000)
        self.assertLess(len(json.dumps(value, ensure_ascii=False).encode()), 10000)

    def test_production_host_permissions_team_side_and_browser_share_exact_chat(self):
        from chat_sessions import ChatHost
        from chat_runtime import ChatStore
        from test_chat_runtime import FakeTransport, response
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            events = []
            host = ChatHost(ChatStore(root, lock=False), FakeTransport([]), events.append,
                            child_factory=lambda: FakeTransport([response("Side reply")]))
            host.models = FakeTransport([]).catalogue()
            host.handle({"command": "create", "choice": host.models[0]["id"], "workspace": str(root)})
            chat = host.view_id
            try:
                host.handle(command({"chat": chat, "action": "remote_inspect", "arguments": {}}, "inspect"))
                configuration = next(e for e in reversed(events) if e["event"] == "remote_configuration")
                self.assertEqual(configuration["choice"], host.models[0]["id"])
                # The context ring on the companions reads the last request's input tokens.
                self.assertIn("usage", configuration)
                host.sessions[chat].chat["usage"] = 172_900
                host.publish_remote_configuration(host.sessions[chat])
                configuration = next(e for e in reversed(events) if e["event"] == "remote_configuration")
                self.assertEqual(configuration["usage"], 172_900)
                from chat_remote_controls import project
                projected = project(configuration, lambda entry: entry)
                self.assertEqual(projected["value"]["usage"], 172_900)
                host.handle(command({"chat": chat, "action": "configure", "arguments": {"approvalMode": "accept_edits", "expectedWorkspace": configuration["workspace"]}}, "permissions"))
                self.assertEqual(host.sessions[chat].chat["approvalMode"], "accept_edits")
                members = [{"name": "Lead", "choice": host.models[0]["id"]}, {"name": "Peer", "choice": host.models[1]["id"]}]
                host.handle(command({"chat": chat, "action": "configure_team", "arguments": {"enabled": True, "members": members}}, "team"))
                team = next(e for e in reversed(events) if e["event"] == "team")["team"]
                self.assertEqual([m["name"] for m in team["members"]], ["Lead", "Peer"])
                host.handle(command({"chat": chat, "action": "open_side", "arguments": {"choice": host.models[1]["id"]}}, "open-side"))
                side = host.sessions[chat].side
                self.assertIsNotNone(side)
                host.handle(command({"chat": chat, "action": "side_send", "arguments": {"side": side.chat["id"], "text": "Hello"}}, "side-send"))
                side.thread.join(3)
                self.assertTrue(any(e.get("event") == "side" and any(r.get("text") == "Side reply" for r in (e.get("side") or {}).get("entries", [])) for e in events))
                host.capabilities.native.set_enabled(True)
                host.capabilities._browser_enabled = True
                calls = []
                def native(chat_id, tool, args, cancel, request_id=None, **kwargs):
                    calls.append((chat_id, tool, args))
                    blocks = [{"type": "text", "text": json.dumps({"title": "Shared Mac page", "url": "https://example.com",
                                                                         "tab_id": "tab-a", "navigation_id": 3,
                                                                         "snapshot_id": "snapshot", "nodes": []})}]
                    if tool == "browser_remote_preview": blocks.append({"type": "image", "source": {"data": "YWJj"}})
                    return {"is_error": False, "summary": "Observed", "content": blocks}
                host.capabilities.native.call = native
                host.handle(command({"chat": chat, "action": "remote_browser", "arguments": {"tool": "browser_observe", "arguments": {"depth": 3, "max_bytes": 10000}}}, "browser"))
                deadline = time.monotonic() + 2
                while not any(e.get("event") == "remote_browser" for e in events) and time.monotonic() < deadline: time.sleep(.01)
                browser = next(e for e in reversed(events) if e["event"] == "remote_browser")
                self.assertEqual(browser["details"]["title"], "Shared Mac page")
                self.assertEqual(browser["request"], "browser")
                self.assertEqual(calls, [(chat, "browser_observe", {"depth": 3, "max_bytes": 10000})])
                host.handle(command({"chat": chat, "action": "remote_browser", "arguments": {"tool": "browser_remote_preview", "arguments": {"tab_id": "tab-a"}}}, "preview"))
                deadline = time.monotonic() + 2
                while not any(e.get("event") == "remote_browser_preview" for e in events) and time.monotonic() < deadline: time.sleep(.01)
                preview = next(e for e in reversed(events) if e["event"] == "remote_browser_preview")
                self.assertEqual((preview["request"], preview["tab_id"], preview["navigation_id"]), ("preview", "tab-a", 3))
                host.handle(command({"chat": chat, "action": "remote_browser", "arguments": {"tool": "browser_open", "arguments": {"url": "https://example.com"}}}, "legacy"))
                deadline = time.monotonic() + 2
                while len(calls) < 3 and time.monotonic() < deadline: time.sleep(.01)
                self.assertEqual(calls[-1], (chat, "browser_open", {"url": "https://example.com", "new_tab": False}))
                self.assertEqual(host.view_id, chat)
            finally: host.shutdown()
