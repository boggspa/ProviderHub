"""Chat's hot paths keep to a performance threshold.

 These are the moments a user waits on: the request leaving after Send on a
 long chat, a chat saving, and the rail reading its headers at launch. Each
 budget sits well above what the code needs on a fast machine, so a loaded
 one does not fail spuriously, and well below the cost of the quadratic or
 re-serialising behaviour each one replaces.

 Compaction is also checked for shape, not just speed: its cost must grow
 with the history rather than with its square, whatever the machine.
"""
import json
import os
from pathlib import Path
import statistics
import struct
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import zlib

import chat_history
import chat_team
from chat_runtime import ChatStore, ChatService
from chat_sessions import ChatHost
from protocol import compact_conversation, conversation_units, estimated_tokens
from test_chat_runtime import FakeTransport, model, response


def history(turns, tools_per_turn=3):
    """A conversation with the shape of a real long chat: a user turn, a
    reply, and tool calls with their results, repeated."""
    messages = []
    for turn in range(turns):
        messages.append({"role": "user", "content": "turn %d" % turn})
        messages.append({"role": "assistant", "content": "r" * 1400})
        for call in range(tools_per_turn):
            messages.append({"role": "assistant", "content": [
                {"type": "tool_call", "name": "shell", "arguments": json.dumps({"cmd": "x" * 80})}]})
            messages.append({"role": "tool", "content": "o" * 900})
    return messages


def median_ms(action, runs=5):
    samples = []
    for _ in range(runs):
        started = time.perf_counter()
        action()
        samples.append((time.perf_counter() - started) * 1000)
    return statistics.median(samples)


def chat(identifier, turns):
    messages = history(turns)
    entries = []
    for turn in range(turns):
        entries += [{"id": "u%d" % turn, "kind": "user", "text": "turn %d" % turn},
                    {"id": "a%d" % turn, "kind": "assistant", "text": "r" * 1400}]
        entries += [{"id": "t%d_%d" % (turn, call), "kind": "tool", "text": "o" * 900, "detail": "d" * 900}
                    for call in range(3)]
    return {"id": identifier * 32, "title": "Performance", "updated": turns,
            "route": "codex/x", "account": "a", "scope": "s", "effort": "", "status": "ready",
            "workspace": str(Path.cwd()), "entries": entries, "messages": messages, "archives": []}


class CompactionPerformanceTests(unittest.TestCase):
    """Compaction decides which history fits the context window. It runs on
    the main path of every send, before the request leaves."""

    def payload(self, turns):
        return {"system": "You are helpful.", "messages": history(turns)}

    def test_cost_grows_with_the_history_not_with_its_square(self):
        # Four times the history must not cost anything near sixteen times
        # more. The quadratic behaviour this guards against was about 15x.
        small = self.payload(100)
        large = self.payload(400)
        small_ms = median_ms(lambda: compact_conversation(small, int(estimated_tokens(small) * 0.4)))
        large_ms = median_ms(lambda: compact_conversation(large, int(estimated_tokens(large) * 0.4)))
        self.assertLess(large_ms, small_ms * 10,
                        f"quadrupling the history cost {large_ms / small_ms:.1f}x more ({small_ms:.1f} -> {large_ms:.1f} ms)")

    def test_a_long_chat_compacts_quickly(self):
        # 800 turns, about 5,600 messages. Measured 23 ms; re-encoding the
        # prefix for every trial took 2,200 ms.
        payload = self.payload(800)
        budget = int(estimated_tokens(payload) * 0.4)
        self.assertLess(median_ms(lambda: compact_conversation(payload, budget)), 400)

    def test_compaction_keeps_the_newest_history_within_budget(self):
        # The speed is worth nothing if the choice changed: the kept history
        # is the newest run that fits, and the result is still a real cut.
        payload = self.payload(200)
        full = estimated_tokens(payload)
        budget = int(full * 0.4)
        result = compact_conversation(payload, budget)
        self.assertLess(len(result["messages"]), len(payload["messages"]))
        self.assertLessEqual(estimated_tokens(result), budget)
        self.assertEqual(result["messages"][-1], payload["messages"][-1])
        self.assertEqual(result["system"], payload["system"])
        self.assertEqual(len(payload["messages"]), len(history(200)))

    def test_each_message_is_encoded_once_however_many_trials_include_it(self):
        # The estimator must not visit a message again for each prefix that
        # contains it, which is what made compaction quadratic.
        from protocol import _PrefixEstimator
        payload = self.payload(60)
        units = conversation_units(payload["messages"])
        estimator = _PrefixEstimator()
        encoded = 0
        real = estimator._encode
        def counting(value):
            nonlocal encoded
            encoded += 1
            return real(value)
        estimator._encode = counting
        kept = []
        for unit in reversed(units):
            trial = {"messages": unit + [m for u in kept for m in u], "system": payload["system"]}
            estimator(trial)
            kept.insert(0, unit)
        messages = len(payload["messages"])
        # Each message once, the system prompt once, and the two field names
        # once per trial. Re-encoding the prefix for every trial would be
        # about messages * units / 2, which is 38,000 here.
        self.assertLessEqual(encoded, messages + 1 + 2 * len(units),
                              f"encoded {encoded} times for {messages} messages in {len(units)} trials")


class StorePerformanceTests(unittest.TestCase):
    """Saving, loading and listing chats, on the sizes people reach."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.store = ChatStore(self.root, lock=False)

    def test_saving_a_long_chat_is_quick(self):
        # 4,000 entries and about 9.6 MB. Measured 60 ms.
        record = chat("a", 800)
        self.store.save(record)
        self.assertGreater(self.store.path(record["id"]).stat().st_size, 4 * 1024 * 1024)
        self.assertLess(median_ms(lambda: self.store.save(record)), 600)

    def test_a_chat_of_ordinary_length_saves_and_loads_quickly(self):
        # 100 turns: about 500 entries and 1.2 MB. Measured 8 ms to save, 3 ms
        # to load cold and 0.1 ms warm.
        record = chat("b", 100)
        self.store.save(record)
        identifier = record["id"]
        self.assertLess(median_ms(lambda: self.store.save(record)), 100)
        def cold():
            with self.store._cache_lock:
                self.store._cache.pop(identifier, None)
            self.store.load(identifier)
        self.assertLess(median_ms(cold), 100)
        self.store.load(identifier)
        self.assertLess(median_ms(lambda: self.store.load(identifier)), 5)

    def test_the_rail_reads_its_headers_quickly(self):
        # 300 saved chats. Measured 10 ms; the first line of each is all it
        # reads, never the transcripts.
        for index in range(300):
            record = chat("a", 30)
            record["id"] = ("%03x" % index).ljust(32, "0")
            record["updated"] = index
            self.store.save(record)
        self.assertEqual(len(self.store.headers()), 300)
        self.assertLess(median_ms(self.store.headers, runs=3), 300)


class SendPerformanceTests(unittest.TestCase):
    """From Send to the provider request leaving, with no network."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.store = ChatStore(self.root, lock=False)

    def service(self, turns):
        class Timed(FakeTransport):
            left_at = None
            def stream(self, payload, cancel, delta):
                self.left_at = time.perf_counter()
                self.requests.append(payload)
                return response("Done")
        transport = Timed([])
        transport.rows = [model("ollama/test", "")]
        service = ChatService(self.store, transport, lambda event: None)
        service.refresh()
        service.create(transport.rows[0]["id"], str(self.root))
        service.chat["messages"] = history(turns)
        service.chat["entries"] = [{"id": "e%d" % index, "kind": "assistant", "text": "x" * 900}
                                   for index in range(turns * 5)]
        return service, transport

    def test_a_prompt_on_a_long_chat_leaves_quickly(self):
        # 300 prior turns. Before compaction was linear this waited on about
        # 330 ms of re-encoding before the request could leave.
        service, transport = self.service(300)
        started = time.perf_counter()
        service.handle({"command": "send", "id": service.chat["id"], "text": "Go"})
        accepted = (time.perf_counter() - started) * 1000
        service.thread.join(20)
        self.assertIsNotNone(transport.left_at, "the provider request never left")
        left = (transport.left_at - started) * 1000
        self.assertLess(accepted, 300, f"Send took {accepted:.0f} ms to be accepted")
        self.assertLess(left, 1500, f"the provider request left after {left:.0f} ms")

    def test_a_first_prompt_is_not_held_by_an_empty_history(self):
        service, transport = self.service(0)
        started = time.perf_counter()
        service.handle({"command": "send", "id": service.chat["id"], "text": "Go"})
        service.thread.join(20)
        self.assertLess((transport.left_at - started) * 1000, 500)


class TeamLaunchPerformanceTests(unittest.TestCase):
    """Launching a large Team wave must batch durability and fanout events."""

    @staticmethod
    def _make_png(width=32, height=32):
        def chunk(kind, data):
            return struct.pack("!I", len(data)) + kind + data + struct.pack("!I", zlib.crc32(kind + data) & 0xFFFFFFFF)
        raw = b"".join(b"\x00" + (b"\x10\x20\x30" * width) for _ in range(height))
        ihdr = struct.pack("!IIBBBBB", width, height, 8, 2, 0, 0, 0)
        return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")

    def test_large_team_wave_launch_batches_journal_and_events(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            store = ChatStore(root, lock=False)
            catalogue = [model(f"ollama/model-{i}", "") for i in range(12)]
            prompt = "Analyze this specification.\n" + ("x" * 95 + "\n") * 980
            events = []
            barrier = threading.Barrier(13)
            release = threading.Event()
            self.addCleanup(release.set)

            def make_transport():
                class Gated(FakeTransport):
                    def stream(self, payload, cancel, delta):
                        barrier.wait(15)
                        release.wait(15)
                        return response("Done")
                transport = Gated([])
                transport.rows = catalogue
                return transport

            host = ChatHost(store, make_transport(), events.append, child_factory=make_transport)
            self.addCleanup(host.shutdown)
            host.models = catalogue
            host.handle({"command": "create", "choice": catalogue[0]["id"], "workspace": str(root)})
            cid = host.view_id
            specs = [{"choice": catalogue[i]["id"], "name": f"Member {i + 1}", "effort": "", "responsibility": ""}
                     for i in range(12)]
            host.handle({"command": "configure_team", "id": cid, "enabled": True, "members": specs})
            events.clear()

            fsyncs = 0
            real_fsync = os.fsync
            def counting_fsync(fd):
                nonlocal fsyncs
                fsyncs += 1
                return real_fsync(fd)

            with patch("os.fsync", side_effect=counting_fsync):
                host.handle({"command": "send", "id": cid, "text": prompt})
                barrier.wait(15)
                launch_fsyncs = fsyncs
                launch_events = list(events)
                recovered = ChatStore(root, lock=False).load(cid)

            release.set()
            host.sessions[cid].thread.join(15)

            # One fsync for send's snapshot + one for the batched wave checkpoint.
            self.assertLessEqual(launch_fsyncs, 3, f"launch performed {launch_fsyncs} fsyncs")
            team_events = sum(1 for e in launch_events if e.get("event") == "team")
            state_events = sum(1 for e in launch_events if e.get("event") == "state")
            self.assertLessEqual(team_events, 3, f"launch emitted {team_events} team events")
            self.assertLessEqual(state_events, 2, f"launch emitted {state_events} state events")
            # Mid-flight journal recovery restores every member's private prompt context.
            self.assertEqual(len(recovered["team"]["members"]), 12)
            for member in recovered["team"]["members"]:
                self.assertIn("Analyze this specification.", json.dumps(member["messages"]))

    def test_large_attachment_wave_caches_attachments_and_folds_without_double_write(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            img = root / "diagram.png"
            img.write_bytes(self._make_png())
            store = ChatStore(root, lock=False)
            catalogue = [model(f"ollama/model-{i}", "") for i in range(4)]
            barrier = threading.Barrier(5)
            release = threading.Event()
            self.addCleanup(release.set)

            def make_transport():
                class Gated(FakeTransport):
                    def stream(self, payload, cancel, delta):
                        barrier.wait(15)
                        release.wait(15)
                        return response("Done")
                transport = Gated([])
                transport.rows = catalogue
                return transport

            host = ChatHost(store, make_transport(), lambda event: None, child_factory=make_transport)
            self.addCleanup(host.shutdown)
            host.models = catalogue
            host.handle({"command": "create", "choice": catalogue[0]["id"], "workspace": str(root)})
            cid = host.view_id
            specs = [{"choice": catalogue[i]["id"], "name": f"Member {i + 1}", "effort": "", "responsibility": ""}
                     for i in range(4)]
            host.handle({"command": "configure_team", "id": cid, "enabled": True, "members": specs})

            with patch("chat_history.attachment_content", wraps=chat_history.attachment_content) as attach_spy, \
                 patch.object(chat_team, "JOURNAL_CHECKPOINT_BYTES", 1024):
                host.handle({"command": "send", "id": cid, "text": "Inspect image", "attachments": [{"path": str(img)}]})
                barrier.wait(15)
                journal_exists = chat_team.journal_path(store, cid).exists()
                recovered = ChatStore(root, lock=False).load(cid)
                attach_calls = attach_spy.call_count

            release.set()
            host.sessions[cid].thread.join(15)

            self.assertEqual(attach_calls, 1)
            self.assertFalse(journal_exists)
            for member in recovered["team"]["members"]:
                self.assertIn("image", json.dumps(member["messages"]))


if __name__ == "__main__":
    unittest.main()
