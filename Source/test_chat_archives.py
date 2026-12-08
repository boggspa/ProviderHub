"""Archived provider histories stay on disk: written once, never held, never rewritten.

On 8 Dec 2026 archives were 57 % of one real 9 GB chat store, and every open
chat held its archive rows in memory only so a save could write them back.
"""
import json
from pathlib import Path
import tempfile
import tracemalloc
import unittest
from unittest.mock import patch

import chat_archives
from chat_runtime import ChatStore
from chat_sessions import ChatHost
from test_chat_runtime import FakeTransport, model

SOURCE = Path(__file__).resolve().parent


def chat(letter="a", archives=()):
    return {"id": letter * 32, "title": "Archives", "updated": "2026-12-08T10:00:00+00:00",
            "route": "ollama/test", "account": "", "scope": "s", "effort": "", "status": "ready",
            "approvalMode": "manual", "workspace": str(Path.cwd()),
            "entries": [{"id": "u1", "kind": "user", "text": "Hello"}],
            "messages": [{"role": "user", "content": "Hello"}], "archives": list(archives)}


def history(label, padding=0):
    return {"route": "ollama/" + label, "messages": [{"role": "user", "content": label + "x" * padding}]}


def routes(archives):
    return [archive["route"] for archive in archives]


class ArchiveStoreTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.store = ChatStore(Path(self.temporary.name), lock=False)

    def rows(self, identifier):
        with self.store.path(identifier).open(encoding="utf-8") as stream:
            return [json.loads(line) for line in stream if line.strip()]

    def write_rows(self, identifier, rows):
        lines = [row if isinstance(row, str) else json.dumps(row, ensure_ascii=False) for row in rows]
        self.store.path(identifier).write_text("".join(line + "\n" for line in lines), encoding="utf-8")
        return lines

    def files(self, identifier):
        return chat_archives.files(self.store.root, identifier)

    def older_transcript(self, letter="b"):
        """A transcript written before archives moved out: rows inline, one of
        them with its keys in another order, as an older writer could leave."""
        metadata = {key: value for key, value in chat(letter).items() if key not in {"entries", "messages", "archives"}}
        return self.write_rows(letter * 32, [
            {"type": "metadata", "value": metadata},
            {"type": "entry", "value": {"id": "u1", "kind": "user", "text": "Hello"}},
            {"type": "message", "value": {"role": "user", "content": "Hello"}},
            {"type": "archive", "value": history("one")},
            json.dumps({"value": history("two"), "type": "archive"}, ensure_ascii=False)])

    def test_archives_live_beside_the_transcript_and_read_back(self):
        record = chat(archives=[history("one"), history("two")])
        self.store.save(record)
        rows = self.rows(record["id"])
        self.assertNotIn("archive", {row["type"] for row in rows})
        [path] = self.files(record["id"])
        self.assertEqual(rows[0]["value"]["archiveLog"], {"file": path.name, "count": 2, "size": path.stat().st_size})
        loaded = self.store.load(record["id"])
        self.assertNotIn("archiveLog", loaded)
        self.assertEqual(loaded["archives"].held, 0)
        self.assertEqual(len(loaded["archives"]), 2)
        self.assertEqual(routes(loaded["archives"]), ["ollama/one", "ollama/two"])
        self.assertEqual(loaded["archives"][-1], history("two"))
        self.assertEqual(loaded["archives"], [history("one"), history("two")])
        # Saving swaps the saved rows out of the chat it was given, too.
        self.assertEqual(record["archives"].held, 0)

    def test_a_loaded_chat_holds_no_archive_in_memory(self):
        self.store.save(chat(archives=[history("big", 4 * 1024 * 1024)]))
        tracemalloc.start()
        try:
            before = tracemalloc.get_traced_memory()[0]
            loaded = self.store.load("a" * 32)
            grown = tracemalloc.get_traced_memory()[0] - before
        finally:
            tracemalloc.stop()
        self.assertEqual(len(loaded["archives"]), 1)
        self.assertLess(grown, 512 * 1024)

    def test_a_save_writes_only_new_archives(self):
        record = chat(archives=[history("one")])
        self.store.save(record)
        [path] = self.files(record["id"])
        first = path.read_bytes()
        loaded = self.store.load(record["id"])
        loaded["title"] = "Renamed"
        self.store.save(loaded)
        self.assertEqual(path.read_bytes(), first)
        loaded["archives"].append(history("two"))
        self.store.save(loaded)
        self.assertEqual(self.files(record["id"]), [path])
        self.assertTrue(path.read_bytes().startswith(first))
        self.assertEqual(loaded["archives"].held, 0)
        reloaded = self.store.load(record["id"])
        self.assertEqual(routes(reloaded["archives"]), ["ollama/one", "ollama/two"])
        self.assertEqual(reloaded["title"], "Renamed")

    def test_bytes_left_by_an_interrupted_save_are_not_archives(self):
        record = chat(archives=[history("one")])
        self.store.save(record)
        [path] = self.files(record["id"])
        with path.open("ab") as stream:
            # Appended, then the save stopped before replacing the transcript.
            stream.write(json.dumps({"type": "archive", "value": history("lost")}).encode() + b'\n{"type": "arch')
        loaded = self.store.load(record["id"])
        self.assertEqual(routes(loaded["archives"]), ["ollama/one"])
        loaded["archives"].append(history("two"))
        self.store.save(loaded)
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/one", "ollama/two"])
        self.assertEqual([json.loads(line)["value"]["route"] for line in path.read_bytes().splitlines()],
                         ["ollama/one", "ollama/two"])

    def test_a_failed_transcript_write_leaves_the_chat_as_last_saved(self):
        record = chat(archives=[history("one")])
        self.store.save(record)
        loaded = self.store.load(record["id"])
        loaded["archives"].append(history("two"))
        with patch("chat_runtime.os.replace", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                self.store.save(loaded)
        self.assertEqual(loaded["archives"].held, 1)
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/one"])
        self.store.save(loaded)
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/one", "ollama/two"])

    def test_cutting_back_below_saved_archives_writes_a_new_file(self):
        record = chat(archives=[history("one"), history("two"), history("three")])
        self.store.save(record)
        [old] = self.files(record["id"])
        loaded = self.store.load(record["id"])
        del loaded["archives"][1:]
        loaded["archives"].append(history("four"))
        self.store.save(loaded)
        [new] = self.files(record["id"])
        self.assertNotEqual(new, old)
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/one", "ollama/four"])

    def test_an_older_transcript_moves_its_inline_archives_out_on_its_next_save(self):
        lines = self.older_transcript()
        identifier = "b" * 32
        loaded = self.store.load(identifier)
        self.assertEqual(loaded["archives"].held, 0)
        self.assertEqual(routes(loaded["archives"]), ["ollama/one", "ollama/two"])
        loaded["title"] = "Moved"
        self.store.save(loaded)
        self.assertNotIn("archive", {row["type"] for row in self.rows(identifier)})
        [path] = self.files(identifier)
        # The rows move byte for byte, whatever their key order.
        self.assertEqual(path.read_bytes(), (lines[3] + "\n" + lines[4] + "\n").encode())
        reloaded = self.store.load(identifier)
        self.assertEqual(routes(reloaded["archives"]), ["ollama/one", "ollama/two"])
        self.assertEqual(reloaded["title"], "Moved")

    def test_inline_rows_stay_readable_after_another_save_replaces_their_transcript(self):
        self.older_transcript()
        identifier = "b" * 32
        first = self.store.load(identifier)
        second = self.store.load(identifier)
        self.store.save(first)
        self.assertEqual(routes(second["archives"]), ["ollama/one", "ollama/two"])

    def test_a_failed_move_leaves_the_older_transcript_and_no_new_file(self):
        lines = self.older_transcript()
        identifier = "b" * 32
        loaded = self.store.load(identifier)
        with patch("chat_runtime.os.replace", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                self.store.save(loaded)
        self.assertEqual(self.files(identifier), [])
        self.assertEqual(self.store.path(identifier).read_text(encoding="utf-8"), "".join(line + "\n" for line in lines))

    def test_a_transcript_from_an_older_app_after_a_newer_one_keeps_both(self):
        # An older app writes the newer archiveLog back as it found it and adds
        # its own archives inline after it.
        record = chat("c", archives=[history("one")])
        self.store.save(record)
        self.write_rows(record["id"], self.rows(record["id"]) + [{"type": "archive", "value": history("two")}])
        loaded = self.store.load(record["id"])
        self.assertEqual(routes(loaded["archives"]), ["ollama/one", "ollama/two"])
        self.store.save(loaded)
        self.assertEqual(len(self.files(record["id"])), 1)
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/one", "ollama/two"])

    def test_an_archive_file_cut_short_outside_the_app_keeps_its_complete_rows(self):
        record = chat("d", archives=[history("one"), history("two")])
        self.store.save(record)
        [path] = self.files(record["id"])
        path.write_bytes(path.read_bytes()[:-5])
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/one"])

    def test_a_missing_archive_file_still_opens_the_chat(self):
        record = chat("e", archives=[history("one")])
        self.store.save(record)
        self.files(record["id"])[0].unlink()
        loaded = self.store.load(record["id"])
        self.assertEqual(len(loaded["archives"]), 0)
        loaded["archives"].append(history("two"))
        self.store.save(loaded)
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/two"])

    def test_an_archive_file_removed_while_its_chat_is_open_does_not_block_saving(self):
        record = chat("7", archives=[history("one")])
        self.store.save(record)
        loaded = self.store.load(record["id"])
        self.files(record["id"])[0].unlink()
        loaded["archives"].append(history("two"))
        self.store.save(loaded)
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/two"])

    def test_a_damaged_archive_record_refuses_to_open_and_keeps_the_files(self):
        record = chat("f", archives=[history("one")])
        self.store.save(record)
        rows = self.rows(record["id"])
        rows[0]["value"]["archiveLog"] = {"file": "../elsewhere.archives", "count": 1, "size": 10}
        self.write_rows(record["id"], rows)
        with self.assertRaises(ValueError):
            self.store.load(record["id"])
        self.assertEqual(len(self.files(record["id"])), 1)

    def test_deleting_a_chat_removes_its_archive_files(self):
        record = chat("1", archives=[history("one")])
        self.store.save(record)
        (self.store.root / (record["id"] + ".0123456789ab.archives")).write_bytes(b"left by a stopped save")
        self.assertEqual(len(self.files(record["id"])), 2)
        self.store.delete(record["id"])
        self.assertEqual(self.files(record["id"]), [])

    def test_removing_every_archive_removes_the_file_after_the_save(self):
        record = chat("2", archives=[history("one")])
        self.store.save(record)
        loaded = self.store.load(record["id"])
        loaded["archives"] = []
        self.store.save(loaded)
        self.assertEqual(self.files(record["id"]), [])
        self.assertNotIn("archiveLog", self.rows(record["id"])[0]["value"])
        self.assertEqual(self.store.load(record["id"])["archives"], [])

    def test_a_forked_list_saves_through_a_plain_chat_and_leaves_the_original_alone(self):
        record = chat("3", archives=[history("one")])
        self.store.save(record)
        loaded = self.store.load(record["id"])
        loaded["messages"]
        candidate = {**loaded, "archives": chat_archives.fork(loaded["archives"])}
        candidate["archives"].append(history("two"))
        self.assertEqual(len(loaded["archives"]), 1)
        self.store.save(candidate)
        self.assertEqual(routes(self.store.load(record["id"])["archives"]), ["ollama/one", "ollama/two"])

    def test_the_list_refuses_edits_it_cannot_keep_on_disk(self):
        archives = chat_archives.ArchiveList(pending=[history("one"), history("two")])
        with self.assertRaises(TypeError):
            del archives[0]
        del archives[-1:]
        self.assertEqual(routes(archives), ["ollama/one"])
        self.assertEqual(archives[:1], [history("one")])

    def test_team_setup_never_reads_saved_archives(self):
        catalogue = [model("ollama/test", "")] + [model("ollama/member-%d" % index, "") for index in range(2)]
        host = ChatHost(self.store, FakeTransport([]), lambda event: None, child_factory=lambda: FakeTransport([]))
        self.addCleanup(host.shutdown)
        host.models = catalogue
        host.handle({"command": "create", "choice": catalogue[0]["id"], "workspace": self.temporary.name})
        identifier = host.view_id
        service = host.session(identifier)
        service.chat.setdefault("archives", []).append(history("solo"))
        service.chat["messages"] = [{"role": "user", "content": "Hello"}]
        self.store.save(service.chat)
        specs = [{"choice": catalogue[index + 1]["id"], "name": "Member %d" % (index + 1), "effort": "",
                  "responsibility": ""} for index in range(2)]
        with patch.object(chat_archives.SavedArchives, "rows", side_effect=AssertionError("read saved archives")):
            host.handle({"command": "configure_team", "id": identifier, "enabled": True, "members": specs})
        archives = self.store.load(identifier)["archives"]
        self.assertEqual(archives[0], history("solo"))
        self.assertEqual(len(archives), 2)

    def test_the_app_bundle_ships_the_module(self):
        self.assertIn(" chat_archives ", (SOURCE / "build.sh").read_text())


if __name__ == "__main__":
    unittest.main()
