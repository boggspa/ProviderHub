"""Offline tests for the over-window salvage path: stale tool-result trimming
and the recall-aware compaction note. Never uses real credentials."""
import copy
import http.client
import json
from http.server import ThreadingHTTPServer
from pathlib import Path
import tempfile
import threading
import time
import unittest

from gateway import Runtime, Server
from protocol import (TRIM_TOOL_RESULTS_HEAD, TRIM_TOOL_RESULTS_RECENT, compact_conversation,
                      trim_stale_tool_results)
from test_bridge import MockMistral, prompt, write_api_fixture


def tool_message(block_id, size, content=None):
    if content is None:
        content = "R" * size
    return {"role": "user", "content": [{"type": "tool_result", "tool_use_id": block_id, "content": content}]}


class TrimStaleToolResultsTests(unittest.TestCase):
    def test_collapses_all_but_the_newest(self):
        messages = [tool_message(f"toolu_t{i}", 5000) for i in range(8)]
        trimmed, stats = trim_stale_tool_results(messages)
        self.assertEqual(stats["trimmed"], 8 - TRIM_TOOL_RESULTS_RECENT)
        self.assertEqual(stats["kept"], 8)
        self.assertGreater(stats["characters_freed"], 0)
        # The newest keep_recent results are untouched, in order.
        self.assertEqual(trimmed[-TRIM_TOOL_RESULTS_RECENT:], messages[-TRIM_TOOL_RESULTS_RECENT:])
        # Every collapsed result keeps its opening head excerpt plus a counted stub.
        for message in trimmed[:len(trimmed) - TRIM_TOOL_RESULTS_RECENT]:
            content = message["content"][0]["content"]
            self.assertTrue(content.startswith("R" * TRIM_TOOL_RESULTS_HEAD))
            self.assertIn("trimmed 3,800 characters", content)
            self.assertTrue(content.endswith("rerun or narrow the tool to see it again.]"))

    def test_results_that_fit_the_excerpt_are_left_alone(self):
        messages = [tool_message(f"toolu_t{i}", TRIM_TOOL_RESULTS_HEAD - 100) for i in range(8)]
        trimmed, stats = trim_stale_tool_results(messages)
        self.assertEqual(stats["trimmed"], 0)
        self.assertEqual(trimmed, messages)

    def test_a_fewer_results_than_keep_recent_is_a_no_op(self):
        messages = [tool_message(f"toolu_t{i}", 5000) for i in range(3)]
        trimmed, stats = trim_stale_tool_results(messages)
        self.assertEqual(stats["trimmed"], 0)
        self.assertEqual(stats["kept"], 3)
        self.assertEqual(trimmed, messages)
        self.assertEqual(trim_stale_tool_results(None)[1], {"trimmed": 0, "characters_freed": 0, "kept": 0})

    def test_caller_history_is_not_mutated(self):
        messages = [tool_message(f"toolu_t{i}", 5000) for i in range(6)]
        snapshot = copy.deepcopy(messages)
        trim_stale_tool_results(messages)
        self.assertEqual(messages, snapshot)

    def test_tool_pairing_survives(self):
        calls = [{"type": "tool_use", "id": f"toolu_t{i}", "name": "read_file", "input": {}} for i in range(8)]
        messages = [{"role": "assistant", "content": calls}] + [tool_message(f"toolu_t{i}", 5000) for i in range(8)]
        trimmed, _ = trim_stale_tool_results(messages)
        called = {block["id"] for message in trimmed for block in (message["content"] if isinstance(message["content"], list) else [])
                  if isinstance(block, dict) and block.get("type") == "tool_use"}
        answered = {block["tool_use_id"] for message in trimmed for block in (message["content"] if isinstance(message["content"], list) else [])
                    if isinstance(block, dict) and block.get("type") == "tool_result"}
        self.assertEqual(called, answered)
        self.assertEqual(len(called), 8)

    def test_keep_recent_is_a_caller_choice(self):
        messages = [tool_message(f"toolu_t{i}", 5000) for i in range(6)]
        trimmed, stats = trim_stale_tool_results(messages, keep_recent=2)
        self.assertEqual(stats["trimmed"], 4)
        self.assertEqual(trimmed[-2:], messages[-2:])

    def test_list_content_collapses_to_its_text(self):
        content = [{"type": "text", "text": "R" * 5000}, {"type": "image", "source": {}}]
        messages = [tool_message(f"toolu_t{i}", 0, content=content) for i in range(6)]
        trimmed, stats = trim_stale_tool_results(messages)
        self.assertEqual(stats["trimmed"], 6 - TRIM_TOOL_RESULTS_RECENT)
        collapsed = trimmed[0]["content"][0]["content"]
        self.assertIsInstance(collapsed, str)
        self.assertTrue(collapsed.startswith("R" * TRIM_TOOL_RESULTS_HEAD))


class RecallNoteTests(unittest.TestCase):
    def history(self, rounds=6, size=3000):
        messages = [{"role": "user", "content": "opening task"}]
        for index in range(rounds):
            messages += [{"role": "assistant", "content": f"reply {index} " + "R" * size},
                         {"role": "user", "content": f"turn {index} " + "U" * size}]
        return messages

    def test_note_names_recall_tools_when_declared(self):
        body = prompt(messages=self.history(),
                      tools=[{"name": "search_history", "input_schema": {}}, {"name": "read_history", "input_schema": {}}])
        compacted = compact_conversation(body, 2500)
        content = compacted["messages"][0]["content"]
        self.assertIn("Provider Hub removed", content)
        self.assertIn("read_history and search_history can recall them.", content)

    def test_note_keeps_its_plain_form_without_recall_tools(self):
        compacted = compact_conversation(prompt(messages=self.history()), 2500)
        content = compacted["messages"][0]["content"]
        self.assertIn("so it fits the model's context window.]", content)
        self.assertNotIn("recall", content)

    def test_repeated_compaction_keeps_one_recall_aware_note(self):
        tools = [{"name": "search_history", "input_schema": {}}, {"name": "read_history", "input_schema": {}}]
        messages = self.history()
        for _ in range(6):
            messages = compact_conversation(prompt(messages=messages, tools=tools), 2500)["messages"]
        rendered = json.dumps(messages)
        self.assertEqual(rendered.count("Provider Hub removed"), 1)
        self.assertIn("can recall them.", rendered)


class GatewaySalvageTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        write_api_fixture(self.root)
        MockMistral.mode = "normal"; MockMistral.requests = []
        self.upstream = ThreadingHTTPServer(("127.0.0.1", 0), MockMistral)
        self.upstream.daemon_threads = True
        threading.Thread(target=self.upstream.serve_forever, daemon=True).start()
        self.runtime = Runtime(self.root, f"http://127.0.0.1:{self.upstream.server_port}/v1", key="TEST-SECRET-NEVER-LOG")
        self.server = Server(self.runtime, 0)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self):
        self.server.shutdown(); self.server.server_close(); self.upstream.shutdown(); self.upstream.server_close(); self.tmp.cleanup()

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=4)
        hs = {"Authorization": "Bearer " + self.runtime.token, "Content-Type": "application/json"}
        hs.update(headers or {})
        connection.request(method, path, json.dumps(body) if body is not None else None, hs)
        response = connection.getresponse(); data = response.read(); status = response.status; connection.close()
        deadline = time.monotonic() + 1
        while self.runtime.status()["active"] and time.monotonic() < deadline: time.sleep(.01)
        return status, data

    def events(self):
        path = self.root / "activity.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def test_oversized_tool_results_are_trimmed_before_the_refusal(self):
        # Eight 100K-character tool results in one unit: ~267K tokens, above
        # the test model's 240,000 window. Without trimming this is the
        # "Provider Hub did not send this request" refusal; with it, the four
        # oldest collapse and the request goes out.
        calls = [{"type": "tool_use", "id": f"toolu_t{i}", "name": "read_file", "input": {"path": f"/f{i}"}}
                 for i in range(8)]
        results = [{"type": "tool_result", "tool_use_id": f"toolu_t{i}", "content": "R" * 100000} for i in range(8)]
        status, data = self.request("POST", "/v1/messages",
                                    prompt(messages=[{"role": "assistant", "content": calls},
                                                    {"role": "user", "content": results}]))
        self.assertEqual(status, 200, data)
        trimmed = [event for event in self.events() if event.get("event") == "tool_results_trimmed"]
        self.assertEqual(len(trimmed), 1)
        self.assertEqual(trimmed[0]["usage"]["trimmed"], 4)
        self.assertEqual(trimmed[0]["usage"]["kept"], 8)
        # The upstream saw the collapse: eight tool messages, four of them stubs.
        upstream_tools = [message for message in MockMistral.requests[0]["messages"] if message.get("role") == "tool"]
        self.assertEqual(len(upstream_tools), 8)
        stubs = [message for message in upstream_tools if "trimmed 98,800 characters" in (message.get("content") or "")]
        self.assertEqual(len(stubs), 4)

    def test_no_trimming_when_the_conversation_fits(self):
        status, data = self.request("POST", "/v1/messages", prompt())
        self.assertEqual(status, 200, data)
        self.assertFalse([event for event in self.events() if event.get("event") == "tool_results_trimmed"])


if __name__ == "__main__":
    unittest.main()
