"""Chat's execution boundary, private history, and Messages wire contract."""
import copy
import io
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

from chat_runtime import ChatService, ChatStore, GatewayClient, ModelRequestError, entry, needs_approval, retryable_request
from chat_runtime import MAX_CORRECTIONS
from chat_tools import ChatToolRunner


def model(route="ollama/test", account=""):
    return {"id": route + "|" + account, "route": route, "account": account, "scope": "scope-" + account,
            "label": route, "provider": "Ollama", "accountLabel": account or "Default",
            "supportsTools": True, "efforts": ["low", "high"], "context": 100000,
            "max_output": 4096}


def response(text="Done", call=None):
    content = [{"type": "text", "text": text}] if text else []
    if call:
        content.append({"type": "tool_use", "id": "call-1", "name": "apply_patch", "input": {"patch": call}})
    return {"role": "assistant", "content": content, "stop_reason": "tool_use" if call else "end_turn", "usage": {"input_tokens": 12}}


class FakeTransport:
    def __init__(self, responses):
        self.responses = list(responses); self.requests = []; self.rows = [model(), model("ollama/other", "work")]
    def catalogue(self): return copy.deepcopy(self.rows)
    def cancel(self): pass
    def stream(self, payload, cancel, delta):
        self.requests.append(copy.deepcopy(payload))
        item = self.responses.pop(0)
        if isinstance(item, Exception): raise item
        if callable(item): return item(payload, cancel, delta)
        for block in item["content"]:
            if block["type"] == "text": delta(block["text"])
        return copy.deepcopy(item)


class ChatRuntimeTests(unittest.TestCase):
    def test_first_approval_response_wins_before_worker_resumes(self):
        service, _ = self.service([])
        service.approval = {"id": "same-action", "summary": "Run action", "workspace": str(self.root)}
        service.approval_event.clear()
        service.handle({"command": "approve", "id": "same-action", "allow": True})
        with self.assertRaisesRegex(ValueError, "no longer pending"):
            service.handle({"command": "approve", "id": "same-action", "allow": False})
        self.assertTrue(service.approval_allowed)

    def test_entry_records_wall_clock_time(self):
        first, second = entry("assistant"), entry("tool")
        self.assertIsInstance(first["time"], float)
        self.assertIsInstance(second["time"], float)
        self.assertGreaterEqual(second["time"], first["time"])

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.store = ChatStore(self.root, lock=False); self.events = []

    def service(self, responses, *, route="ollama/test"):
        transport = FakeTransport(responses)
        transport.rows[0] = model(route)
        service = ChatService(self.store, transport, self.events.append)
        service.refresh(); service.create(transport.rows[0]["id"], str(self.root))
        return service, transport

    def send(self, service, text="Please work"):
        service.handle({"command": "send", "id": service.chat["id"], "text": text})

    def finish(self, service):
        service.thread.join(3)
        self.assertFalse(service.busy, "worker did not complete")

    def approval(self, service):
        deadline = time.monotonic() + 3
        while service.approval is None and time.monotonic() < deadline: time.sleep(.01)
        self.assertIsNotNone(service.approval)
        return service.approval["id"]

    def test_the_context_meter_shows_the_window_and_not_what_a_step_cost(self):
        import chat_execution
        (self.root / "a.txt").write_text("alpha")

        def read(identifier, usage):
            return {"role": "assistant", "stop_reason": "tool_use", "usage": usage, "content": [
                {"type": "tool_use", "id": identifier, "name": "read_file", "input": {"path": "a.txt"}}]}

        # One Vibe step can make several model requests, whose input adds up,
        # and the next can make none.
        service, _ = self.service([
            read("c1", {"input_tokens": 9000, "output_tokens": 10, "provider_hub_context_tokens": 4000}),
            read("c2", {"input_tokens": 0, "output_tokens": 0}),
            {**response(), "usage": {"input_tokens": 500, "cache_read_input_tokens": 4100, "output_tokens": 5}}])
        before = []
        with mock.patch.object(chat_execution, "record", side_effect=lambda chat, _: before.append(chat.chat.get("usage"))):
            self.send(service)
            self.finish(service)
        self.assertEqual((before, service.chat["usage"]), ([None, 4000, 4000], 4600))

    def test_claude_cli_output_budget_matches_the_cli_default(self):
        service, _ = self.service([])
        service.chat["messages"] = [{"role": "user", "content": [{"type": "text", "text": "Write the file"}]}]
        base = service.choice()
        for overrides, expected in (
                # No published ceiling: the CLI's own default, not the 4096 fallback.
                ({"source": "cli", "route": "claude/opus", "max_output": None, "context": 1000000}, 32000),
                ({"source": "cli", "route": "claude/opus", "max_output": 128000, "context": 1000000}, 32000),
                ({"source": "cli", "route": "claude/opus", "max_output": 1024, "context": 1000000}, 1024),
                ({"source": "cli", "route": "claude/opus", "max_output": None, "context": 16000}, 4000),
                # Other routes keep the general budget.
                ({"source": "keychain", "route": "claude/opus", "max_output": None, "context": 1000000}, 4096),
                ({"source": "cli", "route": "codex/gpt-6", "max_output": None, "context": 1000000}, 4096),
                # A published limit is honoured up to 32000; the old 8192 clamp
                # cut large tool calls off mid-JSON.
                ({"max_output": 64000, "context": 1000000}, 32000),
                ({"max_output": 12000, "context": 1000000}, 12000),
                ({"max_output": 64000, "context": 100000}, 25000),
                # Mistral publishes no max_output; its API bounds it by context.
                ({"route": "mistral/mistral-large-4", "max_output": None, "context": 1048576}, 16384)):
            with self.subTest(**overrides):
                self.assertEqual(service.payload({**base, **overrides})["max_tokens"], expected)

    def test_local_model_output_is_the_room_its_window_has_left(self):
        """An Ollama route publishes no output limit and bills nothing per token:
        a long thinking pass gets the window's remaining room, not 4096."""
        from protocol import compact_threshold, estimated_tokens
        service, _ = self.service([])
        service.chat["messages"] = [{"role": "user", "content": [{"type": "text", "text": "Think it through"}]}]
        base = {**service.choice(), "route": "ollama/qwen3:32b", "source": "keychain", "max_output": None}
        for context in (40960, 262144):
            with self.subTest(context=context):
                payload = service.payload({**base, "context": context})
                room = int(context * .98) - estimated_tokens(payload)
                self.assertEqual(payload["max_tokens"], min(131072, room))
                self.assertGreater(payload["max_tokens"], 30000)
                # The gateway reserves that output before it compacts: this request is not trimmed.
                self.assertGreater(compact_threshold(context, reserve_output=payload["max_tokens"]), estimated_tokens(payload))
        # Without a known window the ceiling goes as is; Ollama stops at the context it loaded.
        self.assertEqual(service.payload({**base, "context": None})["max_tokens"], 131072)
        # Never less than the share Chat's own compaction reserved.
        service.chat["messages"] = [{"role": "user", "content": [{"type": "text", "text": "x " * 60000}]}]
        self.assertEqual(service.payload({**base, "context": 40960})["max_tokens"], 40960 // 4)
        # A published limit still wins, and hosted routes keep their budgets.
        self.assertEqual(service.payload({**base, "context": 262144, "max_output": 8192})["max_tokens"], 8192)
        self.assertEqual(service.payload({**base, "route": "deepseek/chat", "context": 262144})["max_tokens"], 4096)

    def test_invalid_tool_arguments_are_retried_with_a_correction_then_stopped(self):
        def fail(payload, cancel, delta):
            raise ModelRequestError(
                "The provider returned invalid tool arguments (tool apply_patch, 3 argument characters, "
                "stop_reason tool_use, ending '{').", code="invalid_tool_arguments")

        service, transport = self.service([fail, fail, fail, fail, fail])
        self.send(service)
        self.finish(service)
        self.assertEqual(len(transport.requests), 1 + MAX_CORRECTIONS)
        self.assertNotIn("Host note", json.dumps(transport.requests[0]))
        self.assertIn("valid JSON", json.dumps(transport.requests[1]))
        stored = self.store.load(service.chat["id"])
        self.assertNotIn("Host note", json.dumps(stored["messages"]))
        self.assertIn("invalid tool arguments", json.dumps(stored["entries"]))

    def test_a_corrected_retry_can_finish_the_round(self):
        def fail_once(payload, cancel, delta):
            raise ModelRequestError("The model returned an empty response.", code="empty_response")

        service, transport = self.service([fail_once, response("Done")])
        self.send(service)
        self.finish(service)
        self.assertEqual(len(transport.requests), 2)
        self.assertIn("no text and no tool call", json.dumps(transport.requests[1]))
        stored = self.store.load(service.chat["id"])
        self.assertEqual(stored["entries"][-1]["text"], "Done")
        self.assertNotIn("Host note", json.dumps(stored["messages"]))

    def unfinished(self, stop_reason, command="printf ran > unfinished.txt"):
        """A complete tool call in a reply that did not stop to have it run."""
        return {"role": "assistant", "stop_reason": stop_reason, "usage": {"input_tokens": 5}, "content": [
            {"type": "text", "text": "Discarded words"},
            {"type": "tool_use", "id": "cut", "name": "run_shell", "input": {"command": command}}]}

    def test_an_unfinished_tool_reply_is_corrected_and_never_executed_or_saved(self):
        for stop_reason in ("max_tokens", "end_turn", None):
            with self.subTest(stop_reason=stop_reason):
                retry = {"content": [{"type": "tool_use", "id": "again", "name": "run_shell",
                                      "input": {"command": "printf ran > finished.txt"}}], "stop_reason": "tool_use"}
                service, transport = self.service([self.unfinished(stop_reason), retry, response("Done")])
                service.handle({"command": "configure", "approvalMode": "yolo"})
                self.send(service); self.finish(service)
                self.assertEqual(service.chat["status"], "ready")
                self.assertEqual(len(transport.requests), 3)
                self.assertNotIn("Host note", json.dumps(transport.requests[0]))
                note = json.dumps(transport.requests[1]["messages"][-1])
                self.assertIn("ended before its tool call was finished, so nothing was executed", note)
                self.assertIn(f"stop_reason {stop_reason or 'none'}", note)
                self.assertEqual("The model reached its output limit" in note, stop_reason == "max_tokens")
                # The note was for that one request, and only the retried call ran.
                self.assertNotIn("Host note", json.dumps(transport.requests[2]))
                self.assertFalse((self.root / "unfinished.txt").exists())
                self.assertEqual((self.root / "finished.txt").read_text(), "ran")
                (self.root / "finished.txt").unlink()
                stored = self.store.load(service.chat["id"])
                for discarded in ("Discarded words", "unfinished.txt", "Host note", '"cut"'):
                    self.assertNotIn(discarded, json.dumps([stored["messages"], stored["entries"]]))
                self.assertEqual([row["kind"] for row in stored["entries"]], ["user", "assistant", "tool", "assistant"])

    def test_an_unfinished_tool_reply_fails_once_its_corrections_are_used(self):
        service, transport = self.service([self.unfinished("max_tokens")] * (MAX_CORRECTIONS + 2))
        service.handle({"command": "configure", "approvalMode": "yolo"})
        self.send(service); self.finish(service)
        self.assertEqual(len(transport.requests), 1 + MAX_CORRECTIONS)
        stored = self.store.load(service.chat["id"])
        self.assertEqual(stored["status"], "error")
        self.assertEqual(stored["entries"][-1]["text"], "The model reached its output limit and did not finish its tool "
                         "response (stop_reason max_tokens). No action was executed.")
        self.assertFalse((self.root / "unfinished.txt").exists())
        self.assertEqual([m["role"] for m in stored["messages"]], ["user"])
        self.assertFalse(any(row["kind"] == "tool" for row in stored["entries"]))

    def test_streaming_reply_saved_with_opaque_reasoning(self):
        reply = response()
        reply["content"].insert(0, {"type": "thinking", "thinking": "private reasoning", "signature": "opaque-signature"})
        service, transport = self.service([reply]); self.send(service); self.finish(service)
        stored = self.store.load(service.chat["id"])
        self.assertEqual(stored["messages"][-1]["content"][0]["signature"], "opaque-signature")
        self.assertEqual(stored["entries"][-1]["text"], "Done")
        self.assertNotIn("private reasoning", json.dumps(stored["entries"]))
        self.assertEqual(transport.requests[0]["_provider_hub_surface"], "chat")
        self.assertEqual(transport.requests[0]["_provider_hub_connection"], "scope-")
        self.assertEqual(os.stat(self.store.path(stored["id"])).st_mode & 0o777, 0o600)

    def test_approval_denial_is_a_result_without_execution(self):
        patch = "*** Begin Patch\n*** Add File: denied.txt\n+no\n*** End Patch"
        service, transport = self.service([response("", patch), response("Denied")]); self.send(service)
        approval = self.approval(service)
        self.assertEqual(service.approval["detail"], patch)
        with self.assertRaises(ValueError): service.handle({"command": "approve", "id": "stale", "allow": True})
        self.assertFalse((self.root / "denied.txt").exists())
        service.handle({"command": "approve", "id": approval, "allow": False}); self.finish(service)
        self.assertFalse((self.root / "denied.txt").exists())
        result = transport.requests[1]["messages"][-1]["content"][0]
        self.assertTrue(result["is_error"]); self.assertIn("denied", result["content"][0]["text"])

    def test_solo_keeps_tools_and_web_search_after_former_round_budget(self):
        patch_text = "*** Begin Patch\n*** Add File: budget.txt\n+saved\n*** End Patch"
        service, transport = self.service([response("", patch_text), response("Change saved; tests are the next step.")])
        service.max_rounds = 1
        service.chat["approvalMode"] = "yolo"
        service.models[0]["supportsWebSearch"] = True
        self.send(service); self.finish(service)
        self.assertEqual((self.root / "budget.txt").read_text(), "saved\n")
        self.assertTrue(transport.requests[-1]["tools"])
        self.assertIn("_web_search", transport.requests[-1])
        self.assertEqual(service.chat["status"], "ready")
        self.assertTrue(any(e.get("text") == "Change saved; tests are the next step." for e in service.chat["entries"]))
        self.assertFalse(any(e["kind"] == "error" for e in service.chat["entries"]))

    def test_solo_executes_tools_beyond_former_round_budget_until_model_finishes(self):
        patch_text = "*** Begin Patch\n*** Add File: continued.txt\n+saved\n*** End Patch"
        second_patch = "*** Begin Patch\n*** Add File: continued-again.txt\n+saved again\n*** End Patch"
        service, transport = self.service([response("", patch_text), response("", second_patch), response("Finished")])
        service.max_rounds = 1
        service.chat["approvalMode"] = "yolo"
        self.send(service); self.finish(service)
        self.assertEqual(len(transport.requests), 3)
        self.assertEqual((self.root / "continued.txt").read_text(), "saved\n")
        self.assertEqual((self.root / "continued-again.txt").read_text(), "saved again\n")
        self.assertIsNone(service.approval)
        self.assertEqual(service.chat["status"], "ready")
        self.assertFalse(any("checkpoint reached" in e.get("text", "").lower() for e in service.chat["entries"]))

    def repeat_guidance(self, route):
        from cli_live_session import continuation
        from codex_session_pool import Lease, digest, history_blocks

        (self.root / "placement.json").write_text("Bay 3 is free\n")
        call = {"type": "tool_use", "id": "read", "name": "read_file", "input": {"path": "placement.json"}}
        probe = {**response(""), "content": [call], "stop_reason": "tool_use"}
        service, transport = self.service([probe, probe, probe, response("Moving on")])
        transport.rows = [{**model(route), "source": "cli"}]
        service.refresh()
        service.create(transport.rows[0]["id"], str(self.root))
        self.send(service)
        self.finish(service)

        self.assertEqual(service.chat["status"], "ready")
        first_results = transport.requests[2]["messages"]
        self.assertNotIn("progress check", json.dumps(first_results))
        blocks = history_blocks(first_results)
        lease = Lease(key="test", pending={"prefix": digest(blocks), "prefix_count": len(blocks),
                      "calls": {"read": {"name": "read_file", "arguments": call["input"]}}})
        delta = continuation(lease, transport.requests[3]["messages"], images=False)
        self.assertIsNotNone(delta)
        records = [row for row in service.chat["entries"] if row.get("tool") == "read_file"]
        if records[-1].get("grokLoopHint"):
            self.assertNotIn("progress check", records[-1]["detail"])
        return "progress check" in json.dumps(delta["read"]), [bool(row.get("grokLoopHint")) for row in records]

    def test_grok_gets_repeat_guidance_through_the_fresh_tool_result(self):
        self.assertEqual(self.repeat_guidance("grok/grok-4.7"), (True, [False, False, True]))

    def test_devin_gets_the_same_repeat_guidance(self):
        # Devin ran git status 10 times in one Team chat (Chat audit, 8 Dec 2026).
        self.assertEqual(self.repeat_guidance("devin-cli/swe-2"), (True, [False, False, True]))

    def test_vibe_gets_the_same_repeat_guidance(self):
        self.assertEqual(self.repeat_guidance("mistral/mistral-large-4-0"), (True, [False, False, True]))

    def test_other_cli_routes_get_no_repeat_guidance(self):
        self.assertEqual(self.repeat_guidance("claude/claude-opus-5-5"), (False, [False, False, False]))

    def test_web_search_default_toggle_and_unsupported_models(self):
        service, transport = self.service([response(), response(), response()])
        service.models[0]["supportsWebSearch"] = True
        self.send(service); self.finish(service)
        self.assertEqual(transport.requests[-1]["_web_search"], {"context_size": None, "allowed_domains": [], "live": True})
        self.assertNotIn("web_search", {tool["name"] for tool in transport.requests[-1]["tools"]})
        service.handle({"command": "preferences", "webSearch": False})
        self.send(service); self.finish(service)
        self.assertNotIn("_web_search", transport.requests[-1])
        self.assertIn("Web search is disabled", transport.requests[-1]["system"])
        service.handle({"command": "preferences", "webSearch": True})
        service.models[0]["supportsWebSearch"] = False
        self.send(service); self.finish(service)
        self.assertNotIn("_web_search", transport.requests[-1])
        self.assertIn("does not offer native web search", transport.requests[-1]["system"])
        for invalid in (None, "false", 0, 1):
            with self.assertRaises(ValueError):
                service.handle({"command": "preferences", "webSearch": invalid})

    def test_provider_search_results_are_visible_saved_and_never_executed_locally(self):
        reply = response("Verified result.")
        reply["content"][:0] = [
            {"type": "server_tool_use", "id": "native-1", "name": "web_search", "input": {"query": "release notes"}},
            {"type": "web_search_tool_result", "tool_use_id": "native-1", "content": [
                {"type": "web_search_result", "url": "https://example.com/releases", "title": "Releases", "encrypted_content": "opaque-search-data"},
                {"type": "web_search_result", "url": "file:///private/local", "title": "Local"}]}]
        reply["content"][-1]["citations"] = [{"type": "web_search_result_location", "url": "https://example.com/releases", "title": "Releases"}]
        service, transport = self.service([reply])
        service.models[0]["supportsWebSearch"] = True
        with mock.patch.object(ChatToolRunner, "execute", side_effect=AssertionError("Hosted searches are never local tools")):
            self.send(service); self.finish(service)
        saved = self.store.load(service.chat["id"])
        self.assertEqual(saved["status"], "ready")
        self.assertEqual(saved["messages"][-1]["content"], reply["content"])
        answer = next(item for item in saved["entries"] if item["kind"] == "assistant")
        self.assertEqual(answer["text"].count("https://example.com/releases"), 1)
        search = next(item for item in saved["entries"] if item.get("tool") == "web_search")
        self.assertEqual(search["summary"], "Web search: release notes")
        self.assertFalse(search["isError"])
        self.assertNotIn("opaque-search-data", json.dumps(saved["entries"]))
        self.assertNotIn("file:///private/local", json.dumps(saved["entries"]))

    def test_search_error_is_visible_without_failing_the_answer(self):
        reply = response("Search unavailable.")
        reply["content"][:0] = [
            {"type": "server_tool_use", "id": "native-1", "name": "web_search", "input": {}},
            {"type": "web_search_tool_result", "tool_use_id": "native-1", "content": {"type": "web_search_tool_result_error", "error_code": "unavailable"}}]
        service, _ = self.service([reply]); self.send(service); self.finish(service)
        search = next(item for item in service.chat["entries"] if item.get("tool") == "web_search")
        self.assertTrue(search["isError"])
        self.assertIn("unavailable", search["detail"])
        self.assertEqual(service.chat["status"], "ready")

    def test_codex_web_citations_are_linked_in_the_saved_transcript(self):
        from cli_routes import relay_cli_turn

        first = "\ue200cite\ue202turn7search0\ue201"
        group = "\ue200cite\ue202turn7search0\ue202turn7view0\ue201"
        missing = "\ue200cite\ue202turn7search1\ue201"
        text = (f"Combined. {group}\nAgain. {first}\nMissing. {missing}\n"
                f"Literal `{first}`.\n```text\n{first}\n```")
        first_url, second_url = "https://example.com/first", "https://example.com/second"
        events = [
            {"type": "web_search", "status": "completed", "id": "s1", "action": {"type": "search", "query": "sources"},
             "results": [{"url": first_url, "ref_id": "turn7search0", "title": "First"},
                         {"url": "https://user:pass@example.com/secret", "ref_id": "turn7search1"}]},
            {"type": "text_delta", "text": text},
            {"type": "web_citation", "citation": {"marker": group, "url": second_url, "title": "Second"}},
            {"type": "message_stop", "stop_reason": "end_turn"}]
        wire = []
        relay_cli_turn(iter(events), wire.append, model="codex/test")
        reply = MessagesStreamTests().stream(wire, payload={"model": "codex/test", "_provider_hub_surface": "chat"})
        self.assertEqual(reply["content"][-1]["text"], text)
        service, _ = self.service([reply], route="codex/test")
        self.send(service); self.finish(service)
        saved = self.store.load(service.chat["id"])
        self.assertEqual(saved["messages"][-1]["content"][-1]["text"], text)
        answer = next(item for item in saved["entries"] if item["kind"] == "assistant")
        self.assertEqual(answer["text"],
                         f"Combined. [\\[1\\]](<{first_url}>) [\\[2\\]](<{second_url}>)\n"
                         f"Again. [\\[1\\]](<{first_url}>)\nMissing. (source unavailable)\n"
                         f"Literal `{first}`.\n```text\n{first}\n```")

    def test_approved_action_is_persisted_and_not_replayed_on_retry(self):
        patch = "*** Begin Patch\n*** Add File: once.txt\n+once\n*** End Patch"
        service, transport = self.service([response("", patch), ValueError("Connection lost"), response("Recovered")])
        self.send(service); approval = self.approval(service)
        service.handle({"command": "approve", "id": approval, "allow": True}); self.finish(service)
        self.assertEqual((self.root / "once.txt").read_text(), "once\n")
        self.assertEqual(service.chat["status"], "error")
        results = [block for msg in service.chat["messages"] for block in msg["content"] if block["type"] == "tool_result"]
        self.assertEqual(len(results), 1); self.assertFalse(results[0]["is_error"])
        service.handle({"command": "retry", "id": service.chat["id"]}); self.finish(service)
        self.assertEqual(service.chat["status"], "ready")
        self.assertEqual(len(transport.requests), 3)
        self.assertEqual(transport.requests[-1]["messages"][-1]["content"][0]["tool_use_id"], "call-1")
        self.assertEqual(len([item for item in service.chat["entries"] if item["kind"] == "user"]), 1)

    def test_stop_waiting_for_approval_never_executes_and_completes_cycle(self):
        patch = "*** Begin Patch\n*** Add File: stop.txt\n+no\n*** End Patch"
        service, _ = self.service([response("", patch)]); self.send(service); self.approval(service)
        service.handle({"command": "stop"}); self.finish(service)
        self.assertFalse((self.root / "stop.txt").exists())
        self.assertEqual(service.chat["status"], "stopped")
        self.assertTrue(all(msg["content"] for msg in service.chat["messages"]))
        self.assertEqual(service.chat["messages"][-1]["content"][0]["tool_use_id"], "call-1")

    def test_partial_stream_stop_is_visible_but_not_validated_history(self):
        def streaming(payload, cancel, delta):
            delta("Partial output")
            cancel.wait(2)
            raise InterruptedError()
        service, _ = self.service([streaming]); self.send(service)
        deadline = time.monotonic() + 2
        while not any(item["text"] == "Partial output" for item in service.chat["entries"]) and time.monotonic() < deadline: time.sleep(.01)
        service.handle({"command": "stop"}); self.finish(service)
        stored = self.store.load(service.chat["id"])
        self.assertTrue(any(item["text"] == "Partial output" for item in stored["entries"]))
        self.assertEqual(len(stored["messages"]), 1)

    def test_model_switch_keeps_thread_and_archives_context_workspace_starts_new_chat(self):
        service, transport = self.service([response()]); self.send(service); self.finish(service)
        previous = service.chat["id"]
        service.handle({"command": "configure", "choice": transport.rows[1]["id"]})
        self.assertEqual(service.chat["id"], previous)
        self.assertTrue(service.chat["messages"])
        self.assertEqual(service.chat["account"], "work")
        self.assertEqual(len(self.store.load(previous)["archives"][0]["messages"]), 2)
        service.handle({"command": "select", "id": previous})
        folder = self.root / "other"; folder.mkdir()
        service.handle({"command": "configure", "workspace": str(folder)})
        self.assertNotEqual(service.chat["id"], previous)
        self.assertEqual(service.chat["workspace"], str(folder))

    def test_crash_recovery_marks_unanswered_actions_without_executing(self):
        service, transport = self.service([])
        service.chat["status"] = "working"
        service.chat["entries"] = [entry("tool", tool="run_shell", summary="Run touch never", detail="Running…")]
        service.chat["messages"] = [{"role": "assistant", "content": [{"type": "tool_use", "id": "crash", "name": "run_shell", "input": {"command": "touch never"}}]}]
        service.save()
        recovered = ChatService(self.store, transport, self.events.append); recovered.initialize()
        self.assertEqual(recovered.chat["status"], "interrupted")
        self.assertFalse((self.root / "never").exists())
        self.assertTrue(recovered.chat["messages"][-1]["content"][0]["is_error"])
        self.assertIn("Inspect", recovered.chat["messages"][-1]["content"][0]["content"][0]["text"])
        self.assertTrue(recovered.chat["entries"][0]["isError"])
        self.assertNotEqual(recovered.chat["entries"][0]["detail"], "Running…")

    def test_saved_chat_recovers_even_when_gateway_is_offline(self):
        service, transport = self.service([])
        service.chat["status"] = "working"; service.save()
        def offline(): raise ConnectionRefusedError("offline")
        transport.catalogue = offline
        recovered = ChatService(self.store, transport, self.events.append)
        recovered.initialize()
        self.assertEqual(recovered.chat["id"], service.chat["id"])
        self.assertEqual(recovered.chat["status"], "interrupted")
        self.assertTrue(any(e["event"] == "ready" for e in self.events))
        self.assertTrue(any("gateway is offline" in e.get("message", "") for e in self.events))

    def test_unknown_tool_and_duplicate_ids_do_not_execute(self):
        reply = response("", "invalid")
        reply["content"][-1]["name"] = "invented"
        service, transport = self.service([reply, response()]); self.send(service); self.finish(service)
        self.assertTrue(transport.requests[1]["messages"][-1]["content"][0]["is_error"])
        reply["content"] *= 2
        service, transport = self.service([reply]); self.send(service); self.finish(service)
        self.assertEqual(service.chat["status"], "error")
        self.assertEqual(len(service.chat["messages"]), 1)

    def test_storage_rejects_path_escape_symlinks_and_corruption(self):
        with self.assertRaises(ValueError): self.store.path("../outside")
        target = self.root / "outside"; target.write_text("preserved")
        identifier = "a" * 32; self.store.path(identifier).symlink_to(target)
        with self.assertRaises(ValueError): self.store.load(identifier)
        self.assertEqual(target.read_text(), "preserved")
        (self.store.root / ("b" * 32 + ".jsonl")).write_text("not json\n")
        self.assertEqual(self.store.all(), [])

    def test_only_one_worker_may_own_chat_storage(self):
        first = ChatStore(self.root)
        try:
            with self.assertRaises(ValueError): ChatStore(self.root)
        finally: first._lock.close()

    def test_context_trim_keeps_full_transcript_and_complete_tool_cycles(self):
        service, transport = self.service([])
        choice = transport.rows[0]; choice["context"] = 12000
        for _ in range(20):
            service.chat["messages"] += [{"role": "user", "content": [{"type": "text", "text": "old" * 2000}]},
                                         {"role": "assistant", "content": [{"type": "text", "text": "answer" * 2000}]}]
        service.chat["entries"] = [entry("user", "original transcript", choice["route"])]
        before = len(service.chat["messages"])
        payload = service.payload(choice)
        self.assertLess(len(payload["messages"]), before)
        self.assertEqual(service.chat["entries"][0]["text"], "original transcript")
        self.assertEqual(len(service.chat["entries"]), 1, "Routine trimming must not add transcript notices")

    def test_accept_edits_applies_repository_patch_without_approval(self):
        subprocess.run(["git", "init", "--quiet", str(self.root)], check=True)
        patch = "*** Begin Patch\n*** Add File: accepted.txt\n+allowed\n*** End Patch"
        service, transport = self.service([response("", patch), response("Done")])
        service.handle({"command": "configure", "approvalMode": "accept_edits"})
        self.send(service); self.finish(service)
        self.assertEqual((self.root / "accepted.txt").read_text(), "allowed\n")
        self.assertFalse(any(event["event"] == "approval" for event in self.events))
        self.assertEqual(self.store.load(service.chat["id"])["approvalMode"], "accept_edits")
        self.assertIn("Accept Edits", transport.requests[0]["system"])

    def test_accept_edits_still_asks_for_shell_nonrepo_and_git_metadata(self):
        patch = {"patch": "*** Begin Patch\n*** Add File: accepted.txt\n+allowed\n*** End Patch"}
        self.assertTrue(needs_approval("accept_edits", "apply_patch", patch, self.root))
        subprocess.run(["git", "init", "--quiet", str(self.root)], check=True)
        self.assertFalse(needs_approval("accept_edits", "apply_patch", patch, self.root))
        self.assertTrue(needs_approval("accept_edits", "run_shell", {"command": "printf hi > a"}, self.root))
        for path in ("../outside", ".git/config"):
            change = {"patch": f"*** Begin Patch\n*** Update File: {path}\n@@\n-old\n+new\n*** End Patch"}
            self.assertTrue(needs_approval("accept_edits", "apply_patch", change, self.root))
        service, _ = self.service([{"content": [{"type": "tool_use", "id": "shell", "name": "run_shell", "input": {"command": "echo hi"}}], "stop_reason": "tool_use"}, response()])
        service.handle({"command": "configure", "approvalMode": "accept_edits"})
        self.send(service); approval = self.approval(service)
        # Staying in accept_edits still requires an explicit decision for shell.
        self.assertEqual(service.chat["approvalMode"], "accept_edits")
        service.handle({"command": "approve", "id": approval, "allow": False}); self.finish(service)

    def test_yolo_runs_tools_without_prompt_and_validates_modes(self):
        first = {"content": [{"type": "tool_use", "id": "shell", "name": "run_shell", "input": {"command": "printf yolo > mode.txt"}}], "stop_reason": "tool_use"}
        service, _ = self.service([first, response()])
        service.handle({"command": "configure", "approvalMode": "yolo"})
        self.send(service); self.finish(service)
        self.assertEqual((self.root / "mode.txt").read_text(), "yolo")
        self.assertFalse(any(event["event"] == "approval" for event in self.events))
        self.assertEqual(service.chat["approvalMode"], "yolo")
        before = service.chat["id"]
        service.handle({"command": "configure", "approvalMode": "manual"})
        self.assertEqual(service.chat["id"], before)
        with self.assertRaises(ValueError): service.handle({"command": "configure", "approvalMode": "invented"})
        self.assertTrue(needs_approval("unknown", "run_shell", {}, self.root))
        self.assertFalse(needs_approval("yolo", "run_shell", {}, self.root))

    def test_old_chats_default_to_manual_and_sent_text_is_saved_before_ack(self):
        service, _ = self.service([response()])
        service.chat.pop("approvalMode"); service.save()
        self.assertEqual(self.store.load(service.chat["id"])["approvalMode"], "manual")
        self.assertTrue(needs_approval("manual", "apply_patch", {}, self.root))
        service.chat["approvalMode"] = "manual"
        accepted = []
        def observe(event):
            if event["event"] == "entry" and event["entry"]["kind"] == "user":
                saved = self.store.load(service.chat["id"])
                accepted.append(saved["messages"][-1]["content"][0]["text"])
        service.emit = observe
        self.send(service, "durable before acknowledgement"); self.finish(service)
        self.assertEqual(accepted, ["durable before acknowledgement"])

    def test_turn_start_head_lists_later_commits_and_resets_on_the_next_turn(self):
        repo = self.root / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-b", "main", str(repo)], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test"], check=True)
        (repo / "base.txt").write_text("base\n")
        subprocess.run(["git", "-C", str(repo), "add", "--all"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-m", "base"], check=True, capture_output=True)
        service, _ = self.service([response("Done"), response("Again")])
        service.chat["workspace"] = str(repo)
        self.send(service); self.finish(service)
        key = str(repo.resolve())
        baseline = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], check=True, capture_output=True).stdout.decode().strip()
        self.assertEqual(service.turn_heads.get(key), baseline)
        (repo / "during.txt").write_text("during\n")
        subprocess.run(["git", "-C", str(repo), "add", "--all"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-m", "during the turn"], check=True, capture_output=True)
        service.handle({"command": "inspect_git", "id": service.chat["id"], "request": "turn-commits"})
        event = self._inspector_event("turn-commits")
        self.assertEqual([row["subject"] for row in event["changes"]["commits"]], ["during the turn"])
        self.assertEqual(event["changes"]["commits"][0]["files"][0]["path"], "during.txt")
        self.assertEqual(service.turn_heads[key], baseline)
        self.send(service, "Next turn"); self.finish(service)
        moved = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], check=True, capture_output=True).stdout.decode().strip()
        self.assertEqual(service.turn_heads[key], moved)
        self.assertNotEqual(moved, baseline)
        service.handle({"command": "inspect_git", "id": service.chat["id"], "request": "next-turn"})
        nxt = self._inspector_event("next-turn")
        self.assertEqual(nxt["changes"]["commits"], [])

    def test_chat_host_and_team_keep_turn_commits(self):
        """Sessions and Team turns record HEAD even though Team skips the solo loop."""
        from chat_sessions import ChatHost
        repo = self.root / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-b", "main", str(repo)], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test"], check=True)
        (repo / "base.txt").write_text("base\n")
        subprocess.run(["git", "-C", str(repo), "add", "--", "base.txt"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-m", "base"], check=True, capture_output=True)
        children = []
        def client():
            return FakeTransport(children.pop(0) if children else [])
        host = ChatHost(self.store, FakeTransport([]), self.events.append, child_factory=client)
        self.addCleanup(host.shutdown)
        host.models = FakeTransport([]).catalogue()
        host.handle({"command": "create", "choice": host.models[0]["id"], "workspace": str(repo)})
        solo = host.view_id
        service = host.session(solo)
        service.transport.client.responses = [response("Solo done")]
        host.handle({"command": "send", "chat": solo, "id": solo, "text": "Solo"})
        service.thread.join(3)
        self.assertFalse(service.busy)
        key = str(repo.resolve())
        baseline = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], check=True, capture_output=True).stdout.decode().strip()
        self.assertEqual(service.turn_heads.get(key), baseline)
        (repo / "during.txt").write_text("during\n")
        subprocess.run(["git", "-C", str(repo), "add", "--", "during.txt"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-m", "during the hosted turn"], check=True, capture_output=True)
        host.handle({"command": "inspect_git", "chat": solo, "id": solo, "request": "hosted-commits"})
        hosted = self._inspector_event("hosted-commits")
        self.assertEqual([row["subject"] for row in hosted["changes"]["commits"]], ["during the hosted turn"])
        children.append([response("Member done")])
        host.handle({"command": "create", "choice": host.models[0]["id"], "workspace": str(repo)})
        team_id = host.view_id
        team = host.session(team_id)
        host.handle({"command": "configure_team", "chat": team_id, "id": team_id, "request": "roster", "enabled": True,
                     "members": [{"name": "Member", "choice": host.models[0]["id"], "effort": "", "responsibility": "Inspect"}]})
        moved = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], check=True, capture_output=True).stdout.decode().strip()
        host.handle({"command": "send", "chat": team_id, "id": team_id, "text": "Team"})
        team.thread.join(4)
        self.assertFalse(team.busy, self.events[-3:])
        self.assertEqual(team.turn_heads.get(key), moved)
        self.assertTrue(any(item.get("memberID") for item in team.chat["entries"]))
        (repo / "team.txt").write_text("team\n")
        subprocess.run(["git", "-C", str(repo), "add", "--", "team.txt"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-m", "during the team turn"], check=True, capture_output=True)
        host.handle({"command": "inspect_git", "chat": team_id, "id": team_id, "request": "team-commits"})
        team_event = self._inspector_event("team-commits")
        self.assertEqual([row["subject"] for row in team_event["changes"]["commits"]], ["during the team turn"])

    def _inspector_event(self, request):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            found = next((item for item in self.events if item.get("event") == "git_changes" and item.get("request") == request), None)
            if found: return found
            time.sleep(0.01)
        self.fail("inspect_git did not answer " + request)

    def test_system_prompt_guides_concise_outcome_first_communication(self):
        service, _ = self.service([])
        system = service.payload(service.choice())["system"]
        self.assertIn("lead with the result", system)
        self.assertIn("instead of narrating routine tool calls", system)
        self.assertIn("skip recapping steps already visible in the UI", system)
        self.assertIn("give full depth when asked", system)

    def test_presentation_role_marks_progress_and_answer_before_final_emit(self):
        (self.root / "note.txt").write_text("hello")
        read_call = {"role": "assistant", "stop_reason": "tool_use", "usage": {"input_tokens": 10}, "content": [
            {"type": "text", "text": "Checking note.txt."},
            {"type": "tool_use", "id": "read-1", "name": "read_file", "input": {"path": "note.txt"}},
        ]}
        service, _ = self.service([read_call, response("Found hello in note.txt.")])
        self.send(service, "Check note.txt")
        self.finish(service)

        assistants = [row for row in service.chat["entries"] if row["kind"] == "assistant"]
        self.assertEqual([(row["text"], row.get("presentationRole")) for row in assistants], [
            ("Checking note.txt.", "progress"),
            ("Found hello in note.txt.", "answer"),
        ])
        # Final recorded entry emits must already carry presentationRole.
        emitted = {ev["entry"]["id"]: ev["entry"] for ev in self.events
                   if ev.get("event") == "entry" and ev["entry"].get("kind") == "assistant" and ev["entry"].get("recorded") is True}
        self.assertEqual([emitted[row["id"]].get("presentationRole") for row in assistants], ["progress", "answer"])
        # Non-assistant entries stay unmarked, and reload preserves the field.
        for row in service.chat["entries"]:
            if row["kind"] != "assistant":
                self.assertNotIn("presentationRole", row)
        reloaded = [row for row in self.store.load(service.chat["id"])["entries"] if row["kind"] == "assistant"]
        self.assertEqual([row.get("presentationRole") for row in reloaded], ["progress", "answer"])

    def test_presentation_role_leaves_truncated_invalid_and_interrupted_replies_unmarked(self):
        # 1. Truncated non-tool reply (max_tokens).
        truncated = {"role": "assistant", "content": [{"type": "text", "text": "Half an answer"}],
                     "stop_reason": "max_tokens", "usage": {"input_tokens": 5}}
        service, _ = self.service([truncated])
        self.send(service, "Explain")
        self.finish(service)
        assistants = [row for row in service.chat["entries"] if row["kind"] == "assistant"]
        self.assertEqual(len(assistants), 1)
        self.assertNotIn("presentationRole", assistants[0])

        # 2. Invalid tool stop_reason (tool_use block with end_turn).
        bad_stop = {"role": "assistant", "stop_reason": "end_turn", "usage": {"input_tokens": 5}, "content": [
            {"type": "text", "text": "Trying tool"},
            {"type": "tool_use", "id": "call-1", "name": "read_file", "input": {"path": "note.txt"}},
        ]}
        service, _ = self.service([bad_stop])
        self.send(service, "Bad stop")
        self.finish(service)
        assistants = [row for row in service.chat["entries"] if row["kind"] == "assistant"]
        self.assertEqual(len(assistants), 1)
        self.assertNotIn("presentationRole", assistants[0])

        # 3. Invalid tool IDs (duplicate call IDs).
        dup_ids = {"role": "assistant", "stop_reason": "tool_use", "usage": {"input_tokens": 5}, "content": [
            {"type": "text", "text": "Duplicate calls"},
            {"type": "tool_use", "id": "dup", "name": "read_file", "input": {"path": "a"}},
            {"type": "tool_use", "id": "dup", "name": "read_file", "input": {"path": "b"}},
        ]}
        service, _ = self.service([dup_ids])
        self.send(service, "Dup ids")
        self.finish(service)
        assistants = [row for row in service.chat["entries"] if row["kind"] == "assistant"]
        self.assertEqual(len(assistants), 1)
        self.assertNotIn("presentationRole", assistants[0])

        # 4. Interrupted reply mid-stream.
        def interrupt(payload, cancel, delta):
            delta("Partial")
            cancel.set()
            raise InterruptedError("Stopped")
        service, _ = self.service([interrupt])
        self.send(service, "Stop me")
        self.finish(service)
        assistants = [row for row in service.chat["entries"] if row["kind"] == "assistant"]
        self.assertEqual(len(assistants), 1)
        self.assertNotIn("presentationRole", assistants[0])


class MessagesStreamTests(unittest.TestCase):
    def wire(self, events):
        return io.BytesIO(b"".join(("data: " + json.dumps(e) + "\n\n").encode() for e in events))

    def events(self):
        return [{"type": "message_start", "message": {"usage": {"input_tokens": 20}}},
                {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": "", "signature": ""}},
                {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "opaque"}},
                {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "sig"}},
                {"type": "content_block_stop", "index": 0},
                {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "c", "name": "read_file", "input": {}}},
                {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": '{"path":"a"}'}},
                {"type": "content_block_stop", "index": 1},
                {"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 5}},
                {"type": "message_stop"}]

    def stream(self, events, *, payload=None, delta=None):
        response = self.wire(events); response.status = 200; response.getheader = lambda key, default="": "text/event-stream"
        class Connection:
            def request(self, *args): pass
            def getresponse(self): return response
            def close(self): pass
        client = GatewayClient(Path("/unused")); client.connect = Connection; client.headers = lambda: {}
        return client.stream(payload or {}, threading.Event(), delta or (lambda text: None))

    def test_image_results_survive_the_chat_stream_with_separate_byte_limits(self):
        import base64
        from test_chat_attachments import PNG
        import zlib
        # Insert a valid ancillary PNG chunk so the SSE image frame exceeds the text limit.
        chunk = b"teSt" + bytes(800_000)
        raw = PNG[:-12] + (len(chunk) - 4).to_bytes(4, "big") + chunk + zlib.crc32(chunk).to_bytes(4, "big") + PNG[-12:]
        encoded = base64.b64encode(raw).decode()
        image = {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": encoded}}
        events = [
            {"type": "provider_hub_image_generation", "id": "drawing", "phase": "started"},
            {"type": "content_block_start", "index": 0, "content_block": image},
            {"type": "content_block_stop", "index": 0},
            {"type": "provider_hub_image_generation", "id": "drawing", "phase": "completed",
             "status": "completed", "result": encoded},
            {"type": "message_stop"}]
        reply = self.stream(events, payload={"_provider_hub_surface": "chat"})
        self.assertEqual(reply["content"], [image, image])
        with self.assertRaisesRegex(ValueError, "oversized"):
            self.stream([{"type": "ping", "padding": "x" * 1_000_001}])

    def test_native_thinking_signature_and_tool_arguments_preserved(self):
        result = self.stream(self.events())
        self.assertEqual(result["content"][0]["signature"], "sig")
        self.assertEqual(result["content"][1]["input"], {"path": "a"})
        self.assertEqual(result["usage"], {"input_tokens": 20, "output_tokens": 5})

    def test_provider_error_event_preserves_code_for_retry_classification(self):
        for code, retries in (("overloaded_error", True), ("authentication_error", False), ("invalid_request_error", False)):
            with self.subTest(code=code), self.assertRaises(ModelRequestError) as caught:
                self.stream([{"type": "error", "error": {"type": code, "message": "Provider message"}}])
            self.assertEqual(caught.exception.code, code)
            self.assertEqual(retryable_request(caught.exception), retries)

    def test_cli_output_limit_error_is_not_retried(self):
        # The same budget fails the same way on every attempt.
        message = ("Claude (Anthropic API) CLI route failed: claude reported success: API Error: Claude's response "
                   "exceeded the 4096 output token maximum. To configure this behavior, set the "
                   "CLAUDE_CODE_MAX_OUTPUT_TOKENS environment variable.")
        with self.assertRaises(ModelRequestError) as caught:
            self.stream([{"type": "error", "error": {"type": "api_error", "message": message}}])
        self.assertEqual(caught.exception.code, "api_error")
        self.assertFalse(retryable_request(caught.exception))

    def test_http_error_preserves_status_and_handles_non_json_body(self):
        for status, body in ((429, b'{"error":{"type":"rate_limit_error","message":"Slow down"}}'), (502, b"Upstream unavailable")):
            response = io.BytesIO(body); response.status = status
            class Connection:
                def request(self, *args): pass
                def getresponse(self): return response
                def close(self): pass
            client = GatewayClient(Path("/unused")); client.connect = Connection; client.headers = lambda: {}
            with self.subTest(status=status), self.assertRaises(ModelRequestError) as caught:
                client.stream({}, threading.Event(), lambda text: None)
            self.assertEqual(caught.exception.status, status)
            self.assertTrue(retryable_request(caught.exception))

    def test_non_object_tool_input_reaches_recoverable_tool_validation(self):
        events = self.events(); events[6]["delta"]["partial_json"] = "[]"
        self.assertEqual(self.stream(events)["content"][1]["input"], [])

    def test_native_search_and_streamed_citations_preserved(self):
        citation = {"type": "web_search_result_location", "url": "https://example.com", "title": "Source", "encrypted_index": "opaque"}
        events = [
            {"type": "content_block_start", "index": 0, "content_block": {"type": "server_tool_use", "id": "s1", "name": "web_search", "input": {}}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": '{"query":"news"}'}},
            {"type": "content_block_stop", "index": 0},
            {"type": "content_block_start", "index": 1, "content_block": {"type": "web_search_tool_result", "tool_use_id": "s1", "content": []}},
            {"type": "content_block_stop", "index": 1},
            {"type": "content_block_start", "index": 2, "content_block": {"type": "text", "text": "Answer"}},
            {"type": "content_block_delta", "index": 2, "delta": {"type": "citations_delta", "citation": citation}},
            {"type": "content_block_stop", "index": 2},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"}}, {"type": "message_stop"}]
        result = self.stream(events)
        self.assertEqual(result["content"][0]["input"], {"query": "news"})
        self.assertEqual(result["content"][2]["citations"], [citation])

    def test_truncated_or_invalid_tool_stream_fails_before_execution(self):
        with self.assertRaises(ValueError): self.stream(self.events()[:-1])
        events = self.events(); events[6]["delta"]["partial_json"] = "not json"
        with self.assertRaises(ModelRequestError) as caught:
            self.stream(events)
        self.assertEqual(caught.exception.code, "invalid_tool_arguments")
        self.assertIn("read_file", str(caught.exception))
        events = self.events(); events[6]["delta"]["partial_json"] = '{"path":'
        events[-2]["delta"]["stop_reason"] = "max_tokens"
        with self.assertRaises(ModelRequestError) as caught:
            self.stream(events)
        self.assertEqual(caught.exception.code, "output_truncated")

    def test_message_stop_cannot_execute_initial_input_of_an_unfinished_block(self):
        events = [{"type": "content_block_start", "index": 0, "content_block": {
            "type": "tool_use", "id": "bad", "name": "run_shell", "input": {"command": "touch unintended"}}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": '{"command":"unfinished'}},
            {"type": "message_delta", "delta": {"stop_reason": "tool_use"}}, {"type": "message_stop"}]
        with self.assertRaisesRegex(ValueError, "incomplete content"): self.stream(events)

    def test_unfinished_json_fragments_count_toward_total_response_limit(self):
        events = [{"type": "content_block_start", "index": 0, "content_block": {
            "type": "tool_use", "id": "bad", "name": "run_shell", "input": {}}}]
        events += [{"type": "content_block_delta", "index": 0, "delta": {
            "type": "input_json_delta", "partial_json": "x" * 900000}}] * 5
        with self.assertRaisesRegex(ValueError, "4 MB"): self.stream(events)

    def test_interleaved_blocks_keep_separate_buffers_and_live_text_deltas(self):
        events = [
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": "First"}},
            {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "name": "read_file", "id": "a"}},
            {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": '{"path":'}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": " second"}},
            {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": '"a"}'}},
            {"type": "content_block_stop", "index": 1},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": " third"}},
            {"type": "content_block_stop", "index": 0}, {"type": "message_stop"}]
        received = []
        result = self.stream(events, delta=received.append)
        self.assertEqual(received, ["First", " second", " third"])
        self.assertEqual(result["content"][0]["text"], "First second third")
        self.assertEqual(result["content"][1]["input"], {"path": "a"})

    def test_stream_encoding_work_is_bounded_by_incoming_data(self):
        chunk = 'a"\n🌙' * 8
        events = [{"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": "start"}}]
        events += [{"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": chunk}}] * 256
        events += [{"type": "content_block_stop", "index": 0}, {"type": "message_stop"}]
        wire_size = len(self.wire(events).getvalue())
        dumps = json.dumps
        encoded = 0

        def measure(value, *args, **kwargs):
            nonlocal encoded
            result = dumps(value, *args, **kwargs)
            encoded += len(result)
            return result

        with mock.patch("chat_runtime.json.dumps", measure):
            result = self.stream(events)
        self.assertEqual(result["content"][0]["text"], "start" + chunk * 256)
        self.assertLess(encoded, 3 * wire_size)

    def test_stream_limit_matches_escaped_blocks_and_tool_fragments_exactly(self):
        events = self.events()
        del events[1]["content_block"]["signature"]
        raw = events[6]["delta"]["partial_json"]
        citation = {"title": "café"}
        prefix = '🌙\n"\\'
        expected = [{"type": "thinking", "thinking": "opaque", "signature": "sig"},
                    {**events[5]["content_block"], "input": json.loads(raw)},
                    {"type": "text", "text": prefix, "citations": [citation, citation]}]
        remaining = 4_000_000 - sum(len(json.dumps(block)) for block in expected) - len(raw)
        body = events[:-2] + [{"type": "content_block_start", "index": 2, "content_block": {"type": "text"}},
                             {"type": "content_block_delta", "index": 2, "delta": {"type": "text_delta", "text": prefix}}]
        body += [{"type": "content_block_delta", "index": 2, "delta": {"type": "citations_delta", "citation": citation}}] * 2
        body += [{"type": "content_block_delta", "index": 2, "delta": {"type": "text_delta", "text": "x" * min(900_000, remaining - offset)}}
                 for offset in range(0, remaining, 900_000)]
        end = [{"type": "content_block_stop", "index": 2}, *events[-2:]]
        expected[-1]["text"] += "x" * remaining
        self.assertEqual(self.stream(body + end)["content"], expected)
        with self.assertRaisesRegex(ValueError, "4 MB"):
            self.stream(body + [{"type": "content_block_delta", "index": 2, "delta": {"type": "text_delta", "text": "!"}}])

    def test_split_sse_lines_and_unknown_blocks(self):
        wire = io.BytesIO(b': ping\n\ndata: {"type":\ndata: "ping"}\n\n')
        self.assertEqual(list(GatewayClient.events(wire)), [{"type": "ping"}])
        with self.assertRaises(ValueError): self.stream([{"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "bad"}}])


class ChatGatewayIntegrationTests(unittest.TestCase):
    def test_worker_gateway_and_native_tool_continuation_over_real_local_http(self):
        import test_gateway_hub as fixtures
        from bridge_core import atomic_json, load_settings
        harness = fixtures.GatewayHubHTTPTests(); harness.setUp()
        child = None
        try:
            route = harness.start_gateway("deepseek", "deepseek-flash", {"reasoning_history": "native"})
            settings = load_settings(harness.root); settings["port"] = harness.gateway.server_port
            atomic_json(harness.root / "settings.json", settings)
            (harness.root / "stream.txt").write_text("actual local file result\n")
            env = dict(os.environ, MISTRAL_BRIDGE_STATE_DIR=str(harness.root), PYTHONUNBUFFERED="1")
            child = subprocess.Popen([sys.executable, str(Path(__file__).with_name("chat_runtime.py"))],
                env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            inbox = queue.Queue(); collected = []
            def reader():
                for line in child.stdout:
                    inbox.put(json.loads(line))
            thread = threading.Thread(target=reader, daemon=True); thread.start()
            def until(predicate):
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    event = inbox.get(timeout=max(.01, deadline - time.monotonic()))
                    collected.append(event)
                    self.assertNotEqual(event["event"], "error", event)
                    if predicate(event): return event
                self.fail("worker did not produce expected event")
            def command(value):
                child.stdin.write(json.dumps(value) + "\n"); child.stdin.flush()
            until(lambda event: event["event"] == "ready")
            command({"command": "create", "choice": route + "|", "workspace": str(harness.root)})
            selected = until(lambda event: event["event"] == "selected")
            command({"command": "send", "id": selected["id"], "text": "Read stream.txt and finish."})
            until(lambda event: event["event"] == "state" and event["busy"] is False)
            entries = [event["entry"] for event in collected if event["event"] == "entry"]
            self.assertTrue(any("Native stream complete." in item["text"] for item in entries))
            self.assertTrue(any("actual local file result" in (item.get("detail") or "") for item in entries))
            store = ChatStore(harness.root, lock=False)
            saved = store.load(selected["id"])
            self.assertEqual(saved["messages"][1]["content"][0]["signature"], "native-provider-signature")
            self.assertIn("actual local file result", json.dumps(saved["messages"][2]))
            self.assertNotIn(fixtures.PROVIDER_KEY, json.dumps(collected))
            child.stdin.close(); child.wait(timeout=10)
            self.assertEqual(child.returncode, 0, child.stderr.read())
            thread.join(1)
        finally:
            if child:
                if child.poll() is None: child.kill(); child.wait()
                for pipe in (child.stdin, child.stdout, child.stderr):
                    if pipe and not pipe.closed: pipe.close()
            harness.tearDown()


class WorkspaceInstructionsTests(unittest.TestCase):
    def test_workspace_instructions_load_deduplicate_and_refuse_symlinks(self):
        from chat_runtime import workspace_instructions
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            # Empty repo adds zero prompt overhead.
            self.assertEqual(workspace_instructions(str(root)), "")
            (root / "AGENTS.md").write_text("Follow repo rules.\n")
            (root / "CLAUDE.md").write_text("Read and follow AGENTS.md.\n")
            text = workspace_instructions(str(root))
            self.assertIn("# Workspace AGENTS.md\nFollow repo rules.", text)
            self.assertNotIn("CLAUDE.md", text)
            # Distinct CLAUDE.md is included alongside AGENTS.md.
            (root / "CLAUDE.md").write_text("Prefer focused diffs.\n")
            both = workspace_instructions(str(root))
            self.assertIn("Follow repo rules.", both)
            self.assertIn("# Workspace CLAUDE.md\nPrefer focused diffs.", both)
            # Symlinked instruction files are refused.
            secret = Path(directory) / "outside.txt"
            secret.write_text("SECRET_OUTSIDE")
            (root / "CLAUDE.md").unlink()
            (root / "CLAUDE.md").symlink_to(secret)
            safe = workspace_instructions(str(root))
            self.assertNotIn("SECRET_OUTSIDE", safe)
            self.assertIn("Follow repo rules.", safe)

class TailFirstPagingTests(unittest.TestCase):
    @mock.patch.dict(os.environ, PROVIDER_HUB_PAGE_LIMIT="")
    def test_select_and_history_page_slice_tail_and_fetch_older_on_demand(self):
        from chat_sessions import ChatHost
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            store = ChatStore(root, lock=False)
            entries = [{"id": f"e{i}", "kind": "user" if i % 2 == 0 else "assistant",
                        "text": f"Row {i}", "route": "ollama/test", "isError": False, "changedFiles": []}
                       for i in range(600)]
            cid = "c" * 32
            store.save({"id": cid, "title": "Paged", "updated": "2026-12-06T12:00:00Z",
                        "route": "ollama/test", "account": "", "scope": "", "effort": "",
                        "approvalMode": "manual", "status": "ready", "workspace": str(root),
                        "entries": entries, "messages": [], "archives": []})
            events = []
            host = ChatHost(store, FakeTransport([]), events.append, child_factory=lambda: FakeTransport([]))
            host.headers = {h["id"]: h for h in store.headers()}

            # Unpaged select stays backward compatible (all 600 entries).
            host.handle({"command": "select", "id": cid})
            unpaged = [e for e in events if e.get("event") == "selected"][-1]
            self.assertEqual(len(unpaged["entries"]), 600)
            self.assertNotIn("hasEarlier", unpaged)

            # Paged select returns only the tail 100 entries with hasEarlier=True.
            events.clear()
            host.handle({"command": "select", "id": cid, "pageLimit": 100})
            paged = [e for e in events if e.get("event") == "selected"][-1]
            self.assertEqual(len(paged["entries"]), 100)
            self.assertEqual(paged["entries"][0]["id"], "e500")
            self.assertEqual(paged["entries"][-1]["id"], "e599")
            self.assertTrue(paged["hasEarlier"])
            self.assertEqual(paged["totalEntries"], 600)

            # history_page fetches the preceding 150 entries before e500.
            events.clear()
            host.handle({"command": "history_page", "id": cid, "before": "e500", "limit": 150})
            page = [e for e in events if e.get("event") == "history_page"][-1]
            self.assertEqual(len(page["entries"]), 150)
            self.assertEqual(page["entries"][0]["id"], "e350")
            self.assertEqual(page["entries"][-1]["id"], "e499")
            self.assertTrue(page["hasEarlier"])

            # history_page with target jumps back to include target + 25 context rows.
            events.clear()
            host.handle({"command": "history_page", "id": cid, "before": "e350", "target": "e100"})
            jumped = [e for e in events if e.get("event") == "history_page"][-1]
            self.assertEqual(jumped["target"], "e100")
            self.assertEqual(jumped["entries"][0]["id"], "e75")
            self.assertEqual(jumped["entries"][-1]["id"], "e349")
            self.assertTrue(jumped["hasEarlier"])

            # history_page with all=True loads down to index 0 with hasEarlier=False.
            events.clear()
            host.handle({"command": "history_page", "id": cid, "before": "e75", "all": True})
            rest = [e for e in events if e.get("event") == "history_page"][-1]
            self.assertEqual(len(rest["entries"]), 75)
            self.assertEqual(rest["entries"][0]["id"], "e0")
            self.assertFalse(rest["hasEarlier"])


if __name__ == "__main__": unittest.main()


class RoundNoticeTests(unittest.TestCase):
    """Route trouble inside a round shows as one notice row, not a silent "Thinking…" (9 Dec 2026)."""

    setUp = ChatRuntimeTests.setUp
    service = ChatRuntimeTests.service

    def team_round(self, responses, route="devin-cli/swe-2.1"):
        import chat_runtime
        service, transport = self.service(responses, route=route)
        service.role, service.team_member = "team", {"name": "Swe 2.1"}
        current = service.add(entry("assistant", route=route))
        payload = {"model": route, "messages": [{"role": "user", "content": "go"}]}
        with mock.patch.object(chat_runtime, "REQUEST_BACKOFF", (0, 0, 0, 0)), \
                mock.patch.object(chat_runtime.chat_execution, "guard", lambda service: None):
            try:
                return service.request_round(payload, current, lambda text, **kw: None), service, transport
            except ModelRequestError as exc:
                return exc, service, transport

    def notices(self, service):
        return [row["text"] for row in service.chat["entries"] if row["kind"] == "notice"]

    def test_a_cli_deadline_is_retried_once_not_four_times(self):
        deadline = ModelRequestError("Devin CLI CLI route failed: the devin CLI did not finish before its deadline; "
                                     "Provider Hub stopped it", code="api_error")
        result, service, transport = self.team_round([deadline] * 5)
        self.assertIsInstance(result, ModelRequestError)
        self.assertEqual(len(transport.requests), 2)
        self.assertEqual(len(self.notices(service)), 1)  # one row per round, updated in place
        self.assertIn("Swe 2.1 · request failed (Devin CLI CLI route failed", self.notices(service)[0])
        self.assertIn("(2/2)", self.notices(service)[0])
        transient = ModelRequestError("upstream hiccup", code="api_error")
        result, _, transport = self.team_round([transient] * 5)
        self.assertEqual(len(transport.requests), 5)

    def timed_round(self, script, route, source):
        """team_round on a clock where each scripted (seconds, reply) takes that long."""
        import chat_runtime
        clock = [0.0]

        def after(seconds, item):
            def run(payload, cancel, delta):
                clock[0] += seconds
                if isinstance(item, Exception): raise item
                return item
            return run
        row = {**model(route), "source": source}
        with mock.patch.object(chat_runtime.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(ChatService, "choice", lambda service, identifier=None: row):
            return self.team_round([after(*step) for step in script], route=route)

    def test_a_cli_turn_that_spent_its_whole_budget_is_retried_once_on_every_route(self):
        ended = " CLI route failed: the {} CLI stream ended before completing the turn"
        for route, message in (("claude/opus", "Claude" + ended.format("claude")), ("grok/grok-4.7", "Grok" + ended.format("grok")),
                               ("antigravity/gemini", "AntiGravity CLI route failed: the agy CLI did not finish after 1140s"),
                               ("muse/muse", "Muse CLI route failed: the muse CLI did not finish within 1140s; Provider Hub stopped it"),
                               ("codex/gpt-6", "Codex CLI route failed: The Codex turn did not complete within its time budget.")):
            with self.subTest(route=route):
                error = ModelRequestError(message, code="api_error")
                result, service, transport = self.timed_round([(1140.2, error)] * 5, route, "cli")
                self.assertIsInstance(result, ModelRequestError)
                self.assertEqual(len(transport.requests), 2)
                self.assertIn("(2/2)", self.notices(service)[0])

    def test_a_quick_cli_crash_or_a_long_api_stream_keeps_its_five_attempts(self):
        ended = ModelRequestError("Claude CLI route failed: the claude CLI stream ended before completing the turn", code="api_error")
        cut = ModelRequestError("The model stream ended before its response completed.", code="incomplete_stream", retryable=True)
        for seconds, error, source in ((3, ended, "cli"), (900, ended, "cli"), (1500, cut, "keychain")):
            with self.subTest(seconds=seconds, source=source):
                _, _, transport = self.timed_round([(seconds, error)] * 5, "claude/opus", source)
                self.assertEqual(len(transport.requests), 5)
        # One crash, then a hang: the hang still gets its one more try.
        _, service, transport = self.timed_round([(3, ended), *[(1140.2, ended)] * 4], "claude/opus", "cli")
        self.assertEqual(len(transport.requests), 3)
        self.assertIn("(3/3)", self.notices(service)[0])

    def test_a_member_is_not_parked_by_one_unfinished_tool_reply(self):
        cut = {**response("", "patch"), "stop_reason": "max_tokens"}
        result, service, transport = self.team_round([cut, cut, response("Done.")])
        self.assertEqual(result["stop_reason"], "end_turn")
        self.assertEqual(len(transport.requests), 1 + MAX_CORRECTIONS)
        self.assertEqual(self.notices(service), [])  # Like the other corrections: no failure row.
        # An ordinary failure keeps its own five attempts beside the corrections.
        hiccup = ModelRequestError("upstream hiccup", code="api_error")
        result, _, transport = self.team_round([cut, hiccup, cut, *[hiccup] * 5])
        self.assertEqual(len(transport.requests), 7)
        self.assertEqual([a.get("correction", False) for a in result.attempts], [True, False, True, False, False, False, False])

    def test_route_status_updates_share_one_notice(self):
        def retries(payload, cancel, delta):
            delta.status("Vibe is retrying, attempt 1.")
            delta.status("The Mistral API stream failed (IncompleteProviderStream); Vibe is retrying, attempt 2.")
            delta("Done.")
            return response("Done.")

        result, service, _ = self.team_round([retries], route="mistral/mistral-large-4-0")
        self.assertEqual(result["stop_reason"], "end_turn")
        notices = self.notices(service)
        self.assertEqual(len(notices), 1)
        self.assertEqual(notices[0], "Swe 2.1 · The Mistral API stream failed (IncompleteProviderStream); "
                                     "Vibe is retrying, attempt 2.")

    def test_gateway_ignores_pings_but_forwards_provider_status(self):
        seen = []

        def delta(text, **kw):
            pass
        delta.quiet = lambda seconds: seen.append(("quiet", seconds >= 0))
        delta.status = lambda text: seen.append(("status", text))
        events = [{"type": "ping"}, {"type": "provider_hub_status", "text": "Vibe is retrying, attempt 1."},
                  {"type": "message_start", "message": {"usage": {}}},
                  {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": "ok"}},
                  {"type": "content_block_stop", "index": 0},
                  {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 1}},
                  {"type": "message_stop"}]
        response = io.BytesIO(b"".join(("data: " + json.dumps(e) + "\n\n").encode() for e in events))
        response.status = 200
        response.getheader = lambda key, default="": "text/event-stream"

        class Connection:
            def request(self, *args): pass
            def getresponse(self): return response
            def close(self): pass
        client = GatewayClient(Path("/unused")); client.connect = Connection; client.headers = lambda: {}
        result = client.stream({}, threading.Event(), delta)
        self.assertEqual(seen, [("status", "Vibe is retrying, attempt 1.")])
        self.assertEqual(result["content"][0]["text"], "ok")
