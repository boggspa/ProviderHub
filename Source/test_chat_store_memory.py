"""Team members' saved histories stay in the transcript until something reads
them, and the load cache counts what it holds by bytes, not chats.

On 8 Dec 2026 member histories were 24 % of one real 9 GB chat store, and
opening a Team chat decoded every one of them. The cache kept eight chats
whatever their size. (Fixes 2 and 4 in .local-only/memprobe/REPORT.md.)
"""
import copy
from itertools import cycle
import json
from pathlib import Path
import pickle
import sys
import tempfile
import threading
import tracemalloc
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import chat_archives
import chat_team
from chat_runtime import ChatService, ChatStore, LazyMember
from test_chat_runtime import FakeTransport, response

MiB = 1024 * 1024


def history(label, padding=0):
    return [{"role": "user", "content": label},
            {"role": "assistant", "content": [{"type": "text", "text": label + "x" * padding}]}]


def team_chat(identifier="a" * 32, members=(("done", history("one")), ("done", history("two"))), padding=0):
    return {"id": identifier, "title": "Team", "updated": "2026-12-08T10:00:00+00:00",
            "route": "ollama/test", "account": "", "scope": "s", "effort": "", "status": "ready",
            "approvalMode": "manual", "workspace": str(Path.cwd()),
            "entries": [{"id": "u1", "kind": "user", "text": "Hello"}],
            "messages": [{"role": "user", "content": "Hello" + "y" * padding}],
            "team": {"enabled": True, "status": "done", "queue": [],
                     "members": [{"id": "m%d" % index, "name": "Member %d" % index, "status": status,
                                  "cursor": 0, "messages": messages}
                                 for index, (status, messages) in enumerate(members)]}}


class StoreCase(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.store = ChatStore(self.root, lock=False)

    def rows(self, identifier):
        with self.store.path(identifier).open(encoding="utf-8") as stream:
            return [json.loads(line) for line in stream if line.strip()]

    def members(self, identifier):
        return self.store.load(identifier)["team"]["members"]


class LazyMessageTests(StoreCase):
    def test_large_history_load_is_bounded_and_rename_keeps_unread_messages(self):
        record = team_chat()
        record["messages"] = history("🌙", 4 * MiB)
        self.store.save(record)
        tracemalloc.start()
        try:
            loaded = self.store.load(record["id"])
            warm = self.store.load(record["id"])
            load_peak = tracemalloc.get_traced_memory()[1]
            loaded["title"] = "Renamed"
            self.store.save(loaded)
            save_peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
        self.assertLess(load_peak, MiB)
        # TranscriptSource.copy can hold two consecutive 1 MiB chunks.
        self.assertLess(save_peak, 3 * MiB)
        self.assertEqual(loaded["entries"], record["entries"])
        self.assertEqual(loaded["messages"], record["messages"])
        loaded["messages"][0]["content"] = "Edited"
        self.assertEqual(warm["messages"], record["messages"])
        reopened = self.store.load(record["id"])
        self.assertEqual(reopened["title"], "Renamed")
        self.assertEqual(reopened["messages"], record["messages"])
        self.assertEqual(reopened["team"]["members"][0]["messages"], history("one"))

    def test_mixed_row_formats_and_split_utf8_survive_a_save(self):
        record = team_chat()
        self.store._DISK_HISTORY_THRESHOLD = 0
        self.store._READ_CHUNK = len(self.store._MESSAGE_PREFIX) + 2
        path = self.store.path(record["id"])
        header = json.dumps({"type": "metadata", "value": {"id": record["id"]}}).encode()
        path.write_bytes(b"\r\n" + header + b"\r\n" + self.store._MESSAGE_PREFIX + '"🌙"}  \r\n'.encode()
                         + b'{"type":"message","value":"legacy"}\n' + self.store._MESSAGE_PREFIX + b'"last"}')
        loaded = self.store.load(record["id"])
        self.store.save(loaded)
        self.assertEqual(self.store.load(record["id"])["messages"], ["🌙", "legacy", "last"])

    def test_invalid_utf8_and_truncated_messages_fail_before_rename(self):
        record = team_chat()
        self.store._DISK_HISTORY_THRESHOLD = 0
        path = self.store.path(record["id"])
        self.store.save(record)
        initial = path.read_bytes()
        for suffix in (b'"\xff"}\n', b'"unfinished'):
            with self.subTest(suffix=suffix):
                path.write_bytes(initial + self.store._MESSAGE_PREFIX + suffix)
                with self.assertRaises(ValueError):
                    self.store.load(record["id"])


class LazyMemberTests(StoreCase):
    def test_a_member_row_puts_its_history_last_and_older_loaders_read_it_whole(self):
        record = team_chat()
        self.store.save(record)
        lines = [line for line in self.store.path(record["id"]).read_bytes().splitlines() if b'"team_member"' in line]
        self.assertEqual(len(lines), 2)
        for line, member in zip(lines, record["team"]["members"]):
            row = json.loads(line)
            self.assertEqual(row["value"], member)
            self.assertEqual(list(row["value"])[-1], "messages")
            saved = json.dumps(member["messages"], ensure_ascii=False).encode("utf-8")
            self.assertEqual(row["historyBytes"], len(saved))
            self.assertTrue(line.endswith(saved + b"}}"))

    def test_opening_a_team_chat_leaves_member_histories_on_disk(self):
        record = team_chat(members=[("done", history("one", 2 * MiB)), ("done", history("two", 2 * MiB))])
        self.store.save(record)
        tracemalloc.start()
        try:
            before = tracemalloc.get_traced_memory()[0]
            loaded = self.store.load(record["id"])
            grown = tracemalloc.get_traced_memory()[0] - before
        finally:
            tracemalloc.stop()
        self.assertLess(grown, 512 * 1024)
        members = loaded["team"]["members"]
        self.assertTrue(all(isinstance(member, LazyMember) and member.unread_history for member in members))
        self.assertEqual([member["messages"] for member in members],
                         [member["messages"] for member in record["team"]["members"]])
        self.assertTrue(all(member.unread_history is None for member in members))

    def test_copies_and_comparisons_see_the_history_and_copies_keep_it_unread(self):
        record = team_chat()
        self.store.save(record)
        expected = record["team"]["members"][0]
        member = self.members(record["id"])[0]
        self.assertIn("messages", member)
        self.assertEqual(len(member), len(expected))
        self.assertEqual(list(member), list(expected))
        self.assertEqual(set(member.keys()), set(expected))
        self.assertEqual(list(reversed(member)), list(reversed(list(expected))))
        twin, deep = member.copy(), copy.deepcopy(member)
        self.assertIs(twin.unread_history, member.unread_history)
        self.assertIs(deep.unread_history, member.unread_history)
        # The same saved bytes compare equal without being read.
        self.assertTrue(twin == deep)
        self.assertIsNotNone(twin.unread_history)
        for copied in ({**member}, dict(member), dict(member.items()), json.loads(json.dumps(member)),
                       pickle.loads(pickle.dumps(member)), member | {}, {} | member):
            self.assertEqual(copied, expected)
        self.assertTrue(member == expected and expected == member and not member != expected)
        self.assertIsNone(member.unread_history)
        self.assertIsNotNone(twin.unread_history)
        self.assertEqual(twin["messages"], expected["messages"])
        self.assertEqual(deep, expected)
        self.assertIn("unread history of", repr(self.members(record["id"])[1]))

    def test_putting_a_member_back_from_a_copy_keeps_its_history_unread(self):
        record = team_chat()
        self.store.save(record)
        member, other = self.members(record["id"])
        saved = member.copy()
        member.update(status="working", messages=[{"role": "user", "content": "changed"}])
        self.assertIsNone(member.unread_history)
        # chat_team's rollback.
        member.clear(); member.update(saved)
        self.assertIs(member.unread_history, saved.unread_history)
        self.assertEqual(member["status"], "done")
        self.assertEqual(member["messages"], history("one"))
        # chat_runtime's rollback.
        snapshot = other.copy()
        other["extra"] = True
        for key in set(other) - set(snapshot): del other[key]
        other.update(snapshot)
        self.assertNotIn("extra", other)
        self.assertIsNotNone(other.unread_history)
        del other["messages"]
        self.assertNotIn("messages", other)
        self.assertIsNone(other.unread_history)
        self.assertEqual(other.get("messages", "none"), "none")

    def test_a_save_copies_unread_histories_without_reading_them(self):
        record = team_chat(members=[("done", history("one", MiB)), ("working", history("two", MiB))])
        self.store.save(record)
        loaded = self.store.load(record["id"])
        members = loaded["team"]["members"]
        before = [member.unread_history for member in members]
        with patch.object(LazyMember, "_loaded", side_effect=AssertionError("read a member's history")):
            self.store.save(loaded)
        after = [member.unread_history for member in members]
        # Each now names the new transcript's bytes.
        self.assertTrue(all(new is not None and new.source is not old.source for old, new in zip(before, after)))
        expected = [history("one", MiB), history("two", MiB)]
        self.assertEqual([member["messages"] for member in members], expected)
        self.assertEqual([member["messages"] for member in self.members(record["id"])], expected)

    def test_a_save_puts_an_idle_members_history_back_on_disk(self):
        record = team_chat(members=[("done", history("one")), ("working", history("two"))])
        self.store.save(record)
        loaded = self.store.load(record["id"])
        idle, working = loaded["team"]["members"]
        self.assertEqual((idle["messages"], working["messages"]), (history("one"), history("two")))
        self.store.save(loaded)
        self.assertIsNotNone(idle.unread_history)
        self.assertIsNone(working.unread_history)
        self.assertEqual(idle["messages"], history("one"))
        idle["messages"] = history("three")
        self.store.save(loaded)
        self.assertIsNotNone(idle.unread_history)
        self.assertEqual(idle["messages"], history("three"))
        self.assertEqual([member["messages"] for member in self.members(record["id"])], [history("three"), history("two")])

    def test_a_history_changed_after_it_was_written_stays_in_memory(self):
        record = team_chat()
        self.store.save(record)
        member, other = self.members(record["id"])
        elsewhere = chat_archives.SavedRange(other.unread_history.source, 0, 1)
        written = (member["messages"], len(member["messages"]))
        member["messages"] = history("newer")
        member.keep_on_disk(elsewhere, written, release=True)
        self.assertIsNone(member.unread_history)
        self.assertEqual(member["messages"], history("newer"))
        # Added to in place, against the rule: still not put back.
        written = (member["messages"], len(member["messages"]))
        member["messages"].append({"role": "user", "content": "late"})
        member.keep_on_disk(elsewhere, written, release=True)
        self.assertIsNone(member.unread_history)
        self.assertEqual(member["messages"][-1]["content"], "late")
        # An unread history replaced by another: the save's bytes are not it.
        unread = other.unread_history
        other.keep_on_disk(elsewhere, member.copy(), release=True)
        self.assertIs(other.unread_history, unread)

    def test_reading_while_a_save_puts_a_history_back_never_finds_it_missing(self):
        record = team_chat()
        self.store.save(record)
        member = self.members(record["id"])[0]
        saved = member.unread_history
        stop, failures = threading.Event(), []

        def read():
            while not stop.is_set():
                if member.get("messages") != history("one") or member["messages"] != history("one") \
                        or "messages" not in member or list(member)[-1:] != ["messages"]:
                    failures.append(dict(member.items()))

        reader = threading.Thread(target=read)
        interval = sys.getswitchinterval()
        sys.setswitchinterval(1e-6)
        try:
            reader.start()
            for _ in range(2000):
                messages = member["messages"]
                member.keep_on_disk(saved, (messages, len(messages)), release=True)
        finally:
            stop.set(); reader.join()
            sys.setswitchinterval(interval)
        self.assertEqual(failures, [])

    def test_an_older_member_row_loads_and_moves_on_at_its_next_save(self):
        record = team_chat()
        self.store.save(record)
        rows = []
        for row in self.rows(record["id"]):
            if row["type"] == "team_member":
                value = dict(row["value"])
                row = {"type": "team_member", "value": {"messages": value.pop("messages"), **value}}
            rows.append(json.dumps(row, ensure_ascii=False))
        self.store.path(record["id"]).write_text("".join(line + "\n" for line in rows), encoding="utf-8")
        loaded = self.store.load(record["id"])
        members = loaded["team"]["members"]
        self.assertTrue(all(isinstance(member, LazyMember) and member.unread_history is None for member in members))
        self.assertEqual(members, record["team"]["members"])
        self.store.save(loaded)
        self.assertTrue(all("historyBytes" in row for row in self.rows(record["id"]) if row["type"] == "team_member"))
        self.assertTrue(all(member.unread_history for member in self.members(record["id"])))

    def test_a_member_row_that_does_not_line_up_is_read_whole(self):
        record = team_chat(members=[("done", history("one")), ("done", history("second"))])
        self.store.save(record)
        text = self.store.path(record["id"]).read_text(encoding="utf-8")
        length = json.loads(text.splitlines()[-1])["historyBytes"]
        text = text.replace('"historyBytes": %d,' % length, '"historyBytes": %d,' % (length + 1))
        self.store.path(record["id"]).write_text(text, encoding="utf-8")
        members = self.members(record["id"])
        self.assertIsNone(members[1].unread_history)
        self.assertIsNotNone(members[0].unread_history)
        self.assertEqual(members, record["team"]["members"])

    def test_the_team_log_carries_saved_histories_over_unread(self):
        record = team_chat(members=[("working", history("one")), ("done", history("two", MiB))])
        self.store.save(record)
        loaded = self.store.load(record["id"])
        first, second = loaded["team"]["members"]
        first["messages"] = history("one more")
        parent = SimpleNamespace(_mutex=threading.RLock(), chat=loaded, store=self.store,
                                 team_saved_entries=len(loaded["entries"]), save=lambda: self.store.save(loaded))
        chat_team.checkpoint(parent, first, {})
        self.assertIsNotNone(second.unread_history)
        self.assertTrue(chat_team.journal_path(self.store, record["id"]).exists())
        first, second = self.members(record["id"])
        self.assertIsInstance(first, LazyMember)
        self.assertIsNotNone(second.unread_history)
        self.assertEqual(first["messages"], history("one more"))
        self.assertEqual(second["messages"], history("two", MiB))


class TeamRunTests(StoreCase):
    def setUp(self):
        super().setUp()
        self.events = []

    def service(self, scripts):
        self.transports = [FakeTransport(script) for script in scripts]
        # Each run asks for new connections: members take theirs in turn.
        available = cycle(self.transports)
        parent = ChatService(self.store, FakeTransport([]), self.events.append, child_factory=lambda: next(available))
        parent.refresh(); parent.create(parent.models[0]["id"], str(self.root))
        specs = [{"choice": parent.models[index % 2]["id"], "name": "Member %d" % (index + 1), "effort": "",
                  "responsibility": ""} for index in range(len(scripts))]
        parent.handle({"command": "configure_team", "id": parent.chat["id"], "enabled": True,
                       "execution": {"mode": "contribution"}, "members": specs})
        self.assertTrue(parent.chat.get("team"), self.events[-1])
        return parent

    def run_team(self, parent, text):
        parent.handle({"command": "send", "id": parent.chat["id"], "text": text})
        parent.thread.join(4)
        self.assertFalse(parent.busy, "Team did not settle")

    def test_new_members_are_lazy_and_their_finished_histories_go_back_to_disk(self):
        parent = self.service([[response("First result")], [response("Second result")]])
        self.assertTrue(all(isinstance(member, LazyMember) for member in parent.chat["team"]["members"]))
        self.run_team(parent, "Inspect the project")
        members = parent.chat["team"]["members"]
        self.assertEqual([member["status"] for member in members], ["done", "done"])
        self.assertTrue(all(member.unread_history for member in members))
        reopened = self.members(parent.chat["id"])
        self.assertEqual([member["messages"] for member in reopened], [member["messages"] for member in members])
        self.assertIn("First result", json.dumps(reopened[0]["messages"]))

    def test_the_next_run_sends_each_member_its_saved_history(self):
        parent = self.service([[response("First result"), response("Again A")],
                               [response("Second result"), response("Again B")]])
        self.run_team(parent, "Inspect the project")
        self.assertTrue(all(member.unread_history for member in parent.chat["team"]["members"]))
        self.run_team(parent, "Keep going")
        self.assertIn("First result", json.dumps(self.transports[0].requests[1]))
        self.assertIn("Second result", json.dumps(self.transports[1].requests[1]))
        self.assertIn("Again A", json.dumps(self.members(parent.chat["id"])[0]["messages"]))

    def test_renaming_a_member_reads_no_history(self):
        parent = self.service([[response("First result")], [response("Second result")]])
        self.run_team(parent, "Inspect the project")
        members = parent.chat["team"]["members"]
        specs = [{"id": member["id"], "choice": member["choice"], "name": "Renamed %d" % index, "effort": "",
                  "responsibility": ""} for index, member in enumerate(members)]
        with patch.object(LazyMember, "_loaded", side_effect=AssertionError("read a member's history")):
            parent.handle({"command": "configure_team", "id": parent.chat["id"], "enabled": True,
                           "execution": {"mode": "contribution"}, "members": specs})
        self.assertEqual([member["name"] for member in self.members(parent.chat["id"])], ["Renamed 0", "Renamed 1"])
        self.assertIn("Second result", json.dumps(self.members(parent.chat["id"])[1]["messages"]))


class CacheBudgetTests(StoreCase):
    def chat(self, index, padding=0, members=()):
        record = team_chat("%032x" % index, members=members or (("done", history("one")),), padding=padding)
        self.store.save(record)
        return record["id"]

    def test_the_cache_keeps_recent_chats_within_its_byte_budget(self):
        self.store._CACHE_TOTAL_BYTES = 700 * 1024
        identifiers = [self.chat(index, padding=300 * 1024) for index in range(3)]
        for identifier in identifiers:
            self.store.load(identifier)
        self.assertEqual(self.store._cache_order, identifiers[1:])
        self.assertEqual(set(self.store._cache), set(identifiers[1:]))
        self.assertLessEqual(sum(self.store._cache_held.values()), 700 * 1024)

    def test_a_chat_over_the_per_chat_cap_is_never_cached(self):
        self.store._CACHE_MAX_BYTES = 100 * 1024
        large = self.chat(1, padding=300 * 1024)
        self.store.load(large)
        self.assertNotIn(large, self.store._cache)

    def test_member_histories_do_not_count_against_the_cache(self):
        self.store._CACHE_MAX_BYTES = 100 * 1024
        team = self.chat(2, members=(("done", history("big", 2 * MiB)),))
        self.store.load(team)
        self.assertIn(team, self.store._cache)
        self.assertLess(self.store._cache_held[team], 100 * 1024)

    def test_the_cache_still_keeps_at_most_eight_chats(self):
        identifiers = [self.chat(index) for index in range(10)]
        for identifier in identifiers:
            self.store.load(identifier)
        self.assertEqual(self.store._cache_order, identifiers[2:])
        self.assertEqual(set(self.store._cache_held), set(identifiers[2:]))

    def test_saving_or_deleting_a_chat_drops_its_cached_copy(self):
        first, second = self.chat(1), self.chat(2)
        record = self.store.load(first)
        self.store.load(second)
        self.store.save(record)
        self.store.delete(second)
        self.assertEqual((self.store._cache, self.store._cache_order, self.store._cache_held), ({}, [], {}))

    def test_a_cached_team_chat_gives_each_load_its_own_members(self):
        identifier = self.chat(3, members=(("done", history("one")),))
        first = self.store.load(identifier)["team"]["members"][0]
        second = self.store.load(identifier)["team"]["members"][0]
        self.assertIsNot(first, second)
        self.assertIs(first.unread_history, second.unread_history)
        first["status"] = "changed"
        first["messages"].append({"role": "user", "content": "more"})
        self.assertEqual(second["status"], "done")
        self.assertEqual(second["messages"], history("one"))


if __name__ == "__main__":
    unittest.main()
