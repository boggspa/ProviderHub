"""Desktop reasoning summaries cross the stream and reload without exposing replay data."""
import copy
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import cli_routes
from cerebras_replay import CerebrasStreamAdapter, validate_messages
from chat_remote import project_entry
from chat_runtime import ChatService, ChatStore, GatewayClient, MAX_REASONING_SUMMARY
from gemini_provider import GeminiStreamAdapter, validate_messages as validate_gemini_messages
from protocol import StreamTranslator
from provider_requests import prepare_request
from test_chat_runtime import model


def block(index, content, *deltas, published=False):
    start = {"type": "content_block_start", "index": index, "content_block": content}
    if published:
        start["provider_hub_reasoning_summary"] = True
    return [start, *({"type": "content_block_delta", "index": index, "delta": delta} for delta in deltas),
            {"type": "content_block_stop", "index": index}]


def wire_message(*blocks):
    """One provider message. A reply with a tool call stops for it, as real ones do:
    the runtime discards a tool call that arrives with any other stop reason."""
    events = [event for events in blocks for event in events]
    tool = any((event.get("content_block") or {}).get("type") == "tool_use" for event in events)
    return [{"type": "message_start"}, *events,
            {"type": "message_delta", "delta": {"stop_reason": "tool_use" if tool else "end_turn"}}, {"type": "message_stop"}]


def wire_thinking(index, text, *, published=False):
    return block(index, {"type": "thinking", "thinking": ""},
                 {"type": "thinking_delta", "thinking": text}, published=published)


def wire_answer(index):
    return block(index, {"type": "text", "text": ""}, {"type": "text_delta", "text": "Answer"})


def client(root, scripts, *, wait_for_answer=None):
    class Response(io.BytesIO):
        status = 200

        def getheader(self, name, default=None):
            return "text/event-stream"

        def readline(self, limit):
            line = super().readline(limit)
            if wait_for_answer and b'"type": "text_delta"' in line:
                wait_for_answer()
            return line

    class Connection:
        def request(self, method, path, body, headers):
            gateway.requests.append(json.loads(body))

        def getresponse(self):
            return Response(b"".join(b"data: " + json.dumps(event).encode() + b"\n\n" for event in next(scripts)))

        def close(self):
            pass

    scripts = iter(scripts)
    gateway = GatewayClient(root)
    gateway.requests = []
    gateway.connect = Connection
    gateway.headers = dict
    return gateway


class ReasoningSummaryTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.store = ChatStore(self.root, lock=False)
        self.events = []

    def service(self, gateway, route, *, source, child_factory=None):
        service = ChatService(self.store, gateway, lambda event: self.events.append(copy.deepcopy(event)),
                              child_factory=child_factory)
        service.models = [{**model(route), "source": source}]
        service.create(service.models[0]["id"], str(self.root))
        return service

    def send(self, service):
        service.handle({"command": "send", "id": service.chat["id"], "text": "Inspect the project"})

    def finish(self, service):
        service.thread.join(5)
        self.assertFalse(service.busy)

    def test_codex_relay_marks_only_published_parts_and_caps_the_ui_copy(self):
        long = "🧪" * (MAX_REASONING_SUMMARY + 1)
        adapter = SimpleNamespace(NONBLOCKING_CLOSE=True, run_turn=lambda request, **_: iter([
            {"type": "thinking_delta", "thinking_kind": "reasoning", "text": "private trace"},
            {"type": "thinking_delta", "thinking_kind": "summary", "part_index": 0, "text": "First <!--"},
            {"type": "thinking_delta", "thinking_kind": "summary", "part_index": 0, "text": " -->"},
            {"type": "thinking_delta", "thinking_kind": "summary", "part_index": 1, "text": long},
            {"type": "thinking_delta", "thinking_kind": "summary", "part_index": 2, "text": "Running tests"},
            {"type": "text_delta", "text": "Answer"}, {"type": "message_stop", "stop_reason": "end_turn"},
        ]))
        route = "codex/gpt-6"
        payload = {"model": route, "messages": [{"role": "user", "content": "Inspect"}], "stream": True}
        for surface in ("chat", "responses"):
            with self.subTest(surface=surface), patch.object(cli_routes, "adapter_for", return_value=adapter):
                request_payload = {**payload, "_provider_hub_surface": surface}
                plan = cli_routes.plan_turn("codex", "gpt-6", request_payload, {"reasoning": True}, wanted_output=4096)
                self.assertEqual(plan["body"].get("reasoning_summary"), "auto" if surface == "chat" else None)
                events, reasoning = [], []
                cli_routes.relay_cli_turn(cli_routes.run_turn("codex", plan["body"]), events.append, model=route)
                result = client(self.root, [events]).stream(request_payload, threading.Event(),
                    lambda text, *, reasoning_summary=None: reasoning.append(reasoning_summary) if reasoning_summary is not None else None)
                self.assertEqual(result["content"][:3], [
                    {"type": "thinking", "thinking": "private trace"},
                    {"type": "thinking", "thinking": "First <!-- -->"}, {"type": "thinking", "thinking": long}])
                if surface == "chat":
                    self.assertEqual(reasoning, ["First", long[:MAX_REASONING_SUMMARY] + "…", "Running tests"])
                else:
                    self.assertEqual(reasoning, [])

    def test_claude_cli_marks_visible_thinking_and_honors_omitted_display(self):
        adapter = SimpleNamespace(NONBLOCKING_CLOSE=True, run_turn=lambda request, **_: iter([
            {"type": "thinking_delta", "text": "Visible thinking"},
            {"type": "text_delta", "text": "Answer"}, {"type": "message_stop", "stop_reason": "end_turn"},
        ]))
        for model_id, display, expected in (("opus", {}, True), ("opus", {"display": "omitted"}, False),
                                           ("claude-3-7-sonnet-20250219", {}, False)):
            with self.subTest(model=model_id, display=display), patch.object(cli_routes, "adapter_for", return_value=adapter):
                payload = {"model": "claude/" + model_id, "messages": [{"role": "user", "content": "Inspect"}],
                           "stream": True, "_provider_hub_surface": "chat", "thinking": display}
                plan = cli_routes.plan_turn("claude", model_id, payload, {}, wanted_output=4096)
                events = []
                cli_routes.relay_cli_turn(cli_routes.run_turn("claude", plan["body"]), events.append, model=payload["model"])
                self.assertEqual(any(event.get("provider_hub_reasoning_summary") is True for event in events), expected)

    def test_native_claude_stream_and_reload_keep_signature_and_redaction_in_history(self):
        summary = block(0, {"type": "thinking", "thinking": "Inspect "},
                        {"type": "thinking_delta", "thinking": "the files."},
                        {"type": "signature_delta", "signature": "private-signature"})
        redacted = {"type": "redacted_thinking", "data": "opaque-envelope"}
        transport = client(self.root, [wire_message(summary, block(1, redacted), wire_answer(2))])
        service = self.service(transport, "claude/claude-opus-5-5", source="keychain")
        self.send(service)
        self.finish(service)
        self.assertEqual(transport.requests[0]["thinking"], {"type": "adaptive", "display": "summarized"})
        plan = prepare_request("claude", {}, "mock-key", transport.requests[0], "claude-opus-5-5", {"reasoning": True})
        self.assertEqual(plan["body"]["thinking"]["display"], "summarized")
        visible = [event["entry"] for event in self.events if event["event"] == "entry" and event["entry"]["kind"] == "assistant"]
        self.assertEqual([(item["text"], item.get("reasoningSummary"), item["recorded"]) for item in visible],
                         [("", None, False), ("", "Inspect", False), ("", "Inspect the files.", False),
                          ("", "Inspect the files.", False), ("Answer", "Inspect the files.", True)])
        self.assertNotIn("reasoningSeconds", visible[-3])
        self.assertGreaterEqual(visible[-2]["reasoningSeconds"], 0)
        self.assertEqual(visible[-2]["reasoningSeconds"], visible[-1]["reasoningSeconds"])
        saved = self.store.load(service.chat["id"])
        self.assertEqual(saved["entries"][-1], visible[-1])
        remote = project_entry(saved["entries"][-1])
        self.assertNotIn("reasoningSeconds", remote)
        self.assertNotIn("reasoningSummary", remote)
        self.assertNotIn("Inspect the files", json.dumps(remote))
        self.assertNotIn("reasoningSeconds", json.dumps(saved["messages"]))
        self.assertNotIn("reasoningSummary", json.dumps(saved["messages"]))
        self.assertEqual(saved["messages"][-1]["content"][:2], [
            {"type": "thinking", "thinking": "Inspect the files.", "signature": "private-signature"}, redacted])
        transcript = json.dumps(self.events)
        self.assertNotIn("private-signature", transcript)
        self.assertNotIn("opaque-envelope", transcript)

    def test_timing_excludes_wait_before_summary_and_answer_stream_after_it(self):
        clock = 0.0

        def stream(payload, cancel, delta):
            nonlocal clock
            clock = 25.0
            delta("", reasoning_summary="First")
            clock = 31.0
            delta("", reasoning_summary="First, second")
            clock = 37.5
            delta("Answer")
            clock = 80.0
            delta(".")
            return {"content": [{"type": "text", "text": "Answer."}]}

        transport = SimpleNamespace(stream=stream)
        service = self.service(transport, "claude/claude-opus-5-5", source="keychain")
        current = {"id": "round", "text": "", "kind": "assistant"}
        with patch("chat_runtime.time.monotonic", side_effect=lambda: clock):
            service.request_round({"model": "claude/claude-opus-5-5"}, current, lambda *args, **kwargs: None)
        self.assertEqual(current["reasoningSeconds"], 12.5)

    def test_tool_argument_stream_is_outside_thinking_duration(self):
        thought = block(0, {"type": "thinking", "thinking": "Check the file"}, published=True)
        tool = block(1, {"type": "tool_use", "id": "call", "name": "read_file", "input": {}},
                     {"type": "input_json_delta", "partial_json": '{"path":"test"}'})
        transport = client(self.root, [wire_message(thought, tool)])
        events = transport.events
        clock = 0.0

        def streamed(response):
            nonlocal clock
            for event in events(response):
                clock += 1
                if event.get("delta", {}).get("type") == "input_json_delta":
                    clock += 90
                yield event

        transport.events = streamed
        service = self.service(transport, "claude/claude-opus-5-5", source="keychain")
        current = {"id": "round"}
        payload = {"model": "claude/claude-opus-5-5", "_provider_hub_surface": "chat"}
        with patch("chat_runtime.time.monotonic", side_effect=lambda: clock):
            service.request_round(payload, current, lambda *args, **kwargs: None)
        self.assertEqual(current["reasoningSeconds"], 2.0)

    def test_parallel_team_streams_and_reload_keep_each_summary_with_its_own_member(self):
        ready = threading.Barrier(3)
        release = threading.Event()

        def pause():
            ready.wait(4)
            release.wait(4)

        summaries = ["One checks the implementation.", "Two checks the tests."]
        children = iter(client(self.root, [wire_message(wire_thinking(0, text, published=True),
                         wire_thinking(1, "private trace"), wire_answer(2))], wait_for_answer=pause) for text in summaries)
        service = self.service(client(self.root, []), "codex/gpt-6", source="cli", child_factory=lambda: next(children))
        service.handle({"command": "configure_team", "id": service.chat["id"], "enabled": True,
                        "members": [{"choice": service.models[0]["id"], "name": name, "effort": "", "responsibility": ""}
                                    for name in ("One", "Two")]})
        self.send(service)
        try:
            ready.wait(4)
            live = [item for item in service.chat["entries"] if item["kind"] == "assistant"]
            self.assertEqual({item["memberName"]: item["reasoningSummary"] for item in live}, dict(zip(("One", "Two"), summaries)))
            self.assertTrue(all(item["text"] == "" and not item["recorded"] for item in live))
            self.assertEqual(len({item["contributionID"] for item in live}), 2)
        finally:
            release.set()
            self.finish(service)
        saved = self.store.load(service.chat["id"])
        finished = [item for item in saved["entries"] if item["kind"] == "assistant"]
        self.assertEqual({item["id"]: item["reasoningSummary"] for item in finished},
                         {item["id"]: item["reasoningSummary"] for item in live})
        self.assertTrue(all(item["text"] == "Answer" and item["recorded"] for item in finished))
        self.assertNotIn("private trace", json.dumps(self.events))
        self.assertTrue(all(member["messages"][-1]["content"][1]["thinking"] == "private trace"
                            for member in saved["team"]["members"]))

    def test_chat_completion_reasoning_streams_and_reloads_separately_from_the_answer(self):
        cases = [
            ("mistral/large", {"content": [{"type": "thinking", "thinking": [{"type": "text", "text": "First"}]}]}),
            ("grok/grok", {"reasoning_content": "First"}),
            ("openrouter/model", {"reasoning": "First", "reasoning_details": [
                {"type": "reasoning.summary", "summary": "First", "signature": "opaque signature"},
                {"type": "reasoning.encrypted", "data": "opaque data"},
            ]}),
        ]
        for route, first in cases:
            with self.subTest(route=route):
                translator = StreamTranslator(route, {}, display_reasoning=True)
                events = translator.start() + translator.feed({"choices": [{"delta": first}]})
                self.assertEqual(translator.feed({"choices": [{"delta": {"reasoning_details": [
                    {"type": "reasoning.encrypted", "data": "opaque data"}
                ]}}]}), [])
                events += translator.feed({"choices": [{"delta": {"reasoning_details": [
                    {"type": "reasoning.text", "text": " step"}
                ], "content": "Answer"}, "finish_reason": "stop"}]})
                events += translator.end()
                service = self.service(client(self.root, [events]), route, source="keychain")
                self.send(service)
                self.finish(service)
                saved = self.store.load(service.chat["id"])
                self.assertEqual(saved["entries"][-1]["reasoningSummary"], "First step")
                self.assertEqual(saved["entries"][-1]["text"], "Answer")
                self.assertEqual(saved["messages"][-1]["content"], [{"type": "text", "text": "Answer"}])
                self.assertNotIn("opaque", json.dumps(events))
                plain = StreamTranslator(route, {})
                self.assertEqual(plain.feed({"choices": [{"delta": first}]}), [])

    def test_native_non_claude_thinking_is_displayable_with_the_local_flag(self):
        route = "deepseek/deepseek-reasoner"
        thinking = block(0, {"type": "thinking", "thinking": "Inspect the project"},
                         {"type": "signature_delta", "signature": "private signature"}, published=True)
        service = self.service(client(self.root, [wire_message(thinking, wire_answer(1))]), route, source="keychain")
        self.send(service)
        self.finish(service)
        saved = self.store.load(service.chat["id"])
        self.assertEqual(saved["entries"][-1]["reasoningSummary"], "Inspect the project")
        self.assertEqual(saved["messages"][-1]["content"][0]["signature"], "private signature")
        self.assertNotIn("private signature", json.dumps(self.events))

    def test_cerebras_publishes_before_buffered_answer_and_keeps_signed_replay(self):
        route = "cerebras/gpt-oss-120b"
        key = "test-token"
        translator = CerebrasStreamAdapter(route, {}, "gpt-oss-120b", "scope", key, display_reasoning=True)
        events = translator.start()
        streamed = translator.feed({"choices": [{"delta": {"reasoning": "Inspect first"}}]})
        self.assertEqual(streamed, [{"type": "provider_hub_reasoning_delta", "text": "Inspect first"}])
        events += streamed + translator.feed({"choices": [{"delta": {"content": "Answer"}, "finish_reason": "stop"}]})
        events += translator.end()
        service = self.service(client(self.root, [events]), route, source="keychain")
        self.send(service)
        self.finish(service)
        saved = self.store.load(service.chat["id"])
        self.assertEqual(saved["entries"][-1]["reasoningSummary"], "Inspect first")
        self.assertEqual(saved["entries"][-1]["text"], "Answer")
        self.assertEqual(validate_messages([saved["messages"][-1]], "gpt-oss-120b", "scope", key), {0: "Inspect first"})

    def test_gemini_structured_and_tagged_thoughts_reach_the_same_disclosure(self):
        upstream = "gemini-3-flash-preview"
        route = "gemini/" + upstream
        key = b"local-test-key" * 3
        for field in ({"reasoning_content": "Review first."}, {"content": "<thought>Review first.</thought>"}):
            with self.subTest(field=field):
                adapter = GeminiStreamAdapter(route, {}, upstream, "scope", key, display_reasoning=True)
                events = adapter.start() + adapter.feed({"choices": [{"delta": field}]})
                events += adapter.feed({"choices": [{"delta": {"content": "Answer", "extra_content": {
                    "google": {"thought_signature": "signed-history"}
                }}, "finish_reason": "stop"}]}) + adapter.end()
                service = self.service(client(self.root, [events]), route, source="keychain")
                self.send(service)
                self.finish(service)
                saved = self.store.load(service.chat["id"])
                self.assertEqual(saved["entries"][-1]["reasoningSummary"], "Review first.")
                self.assertEqual(saved["entries"][-1]["text"], "Answer")
                self.assertEqual(validate_gemini_messages([saved["messages"][-1]], upstream, "scope", key)[0]["message"],
                                 "signed-history")
                self.assertNotIn("signed-history", json.dumps(saved["entries"]))

    def test_unsupported_provider_stays_plain_and_corrected_attempt_clears_summary(self):
        thought = wire_thinking(0, "replay trace")
        gateway = client(self.root, [wire_message(thought, wire_answer(1))])
        service = self.service(gateway, "deepseek/deepseek-reasoner", source="keychain")
        self.send(service)
        self.finish(service)
        saved = self.store.load(service.chat["id"])
        self.assertNotIn("reasoningSummary", saved["entries"][-1])
        self.assertNotIn("reasoningSeconds", saved["entries"][-1])
        self.assertEqual(saved["messages"][-1]["content"][0]["thinking"], "replay trace")

        thought = wire_thinking(0, "Published but no answer", published=True)
        gateway = client(self.root, [wire_message(thought), wire_message(wire_answer(0))])
        service = self.service(gateway, "codex/gpt-6", source="cli")
        self.send(service)
        self.finish(service)
        self.assertEqual(len(gateway.requests), 2)
        saved = self.store.load(service.chat["id"])
        self.assertEqual(saved["entries"][-1]["text"], "Answer")
        self.assertNotIn("reasoningSummary", saved["entries"][-1])
        self.assertNotIn("reasoningSeconds", saved["entries"][-1])


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "requires Swift and SwiftUI")
class DesktopReasoningTests(unittest.TestCase):
    def test_desktop_decodes_summaries_invalidates_rows_and_keeps_final_summary_only_rounds(self):
        source = Path(__file__).parent
        model_source = (source / "ChatModel.swift").read_text()
        transcript = (source / "ChatTranscript.swift").read_text()

        def model_declaration(name):
            start = model_source.index(f"struct {name}:")
            end = model_source.index("\n}", start) + 2
            return model_source[start:end]

        models = "\n".join(model_declaration(name) for name in
                           ("ChatQuestionRecord", "ChatEntry", "ChatReaction", "ChatAttachment")) + "\n"
        disclosures = transcript[transcript.index("@MainActor\nfinal class ChatTranscriptDisclosures"):transcript.index("@MainActor\nstruct ChatTranscript: View")]
        row_key = transcript[transcript.index("private struct ChatTranscriptRowKey"):transcript.index("private struct ErrorRow")]
        cases = r'''
import SwiftUI
struct ChatMention: Decodable, Equatable {}
extension ChatEntry: ChatTranscriptItem {}
''' + models + row_key + disclosures + r'''
@main struct Cases {
    static func main() throws {
        let legacy = Data(#"{"id":"a","kind":"assistant","text":"","route":"claude/claude-opus-5-5","isError":false,"changedFiles":[],"memberID":"one","memberName":"One"}"#.utf8)
        let old = try JSONDecoder().decode(ChatEntry.self, from: legacy)
        precondition(old.reasoningSummary == nil)
        var event = try JSONSerialization.jsonObject(with: legacy) as! [String: Any]
        event["reasoningSummary"] = "Published summary"
        let entry = try JSONDecoder().decode(ChatEntry.self, from: JSONSerialization.data(withJSONObject: event))
        precondition(entry.reasoningSummary == "Published summary" && entry.text.isEmpty)
        precondition(!ChatTranscriptRowKey.same(old, entry))
        precondition(ChatTranscriptSegment.outline([old]) { _ in false }.isEmpty)
        var peer = entry
        peer.id = "b"; peer.memberID = "two"; peer.memberName = "Two"
        peer.reasoningSummary = nil
        precondition(ChatTranscriptSegment.outline([entry, peer]) { $0.id == "b" }.map(\.id) == ["speaker-a", "a", "speaker-b", "b"])
        precondition(ChatTranscriptSegment.outline([entry, peer]) { _ in false }.map(\.id) == ["speaker-a", "a"])
        var timed = entry
        timed.reasoningSeconds = 61
        precondition(timed.thoughtLabel == "Thought for 1m" && entry.thoughtLabel == "Thought")
        precondition(!ChatTranscriptRowKey.same(entry, timed))
        timed.reasoningSeconds = 8.2
        precondition(timed.thoughtLabel == "Thought for 8s")
        timed.reasoningSeconds = 0.1
        precondition(timed.thoughtLabel == "Thought for <1s")
        var tool = entry
        tool.id = "tool"; tool.kind = "tool"; tool.tool = "run_shell"; tool.reasoningSummary = nil
        var next = entry
        next.id = "next"
        let live = ChatTranscriptSegment.outline([timed, peer, tool, next]) { $0.id == "next" || $0.id == "b" }
        precondition(live.map(\.id) == ["speaker-a", "fold-a", "next", "speaker-b", "b"])
        let completed = ChatTranscriptSegment.outline([timed, peer, tool, next]) { $0.id == "b" }
        precondition(completed.map(\.id) == ["speaker-a", "fold-a", "speaker-b", "b"])
        guard case .fold(let steps) = completed[1].content else { fatalError() }
        precondition(steps.map(\.id) == ["a", "tool", "next"])
        let fold = ChatToolFoldSummary.collect([timed, tool])
        precondition(fold.glyphs == ["reasoning", "run_shell"] && fold.activity == "Thought for <1s, 1 command")
        var activity = timed
        activity.route = "codex/gpt-6"
        activity.reasoningSummary = "Checking requirements\nReading the config"
        let updatedFold = ChatToolFoldSummary.collect([activity, tool])
        precondition(updatedFold.activity == "1 update, 1 command")
        precondition(updatedFold.glyphs == ["team_status", "run_shell"])
        precondition(ChatToolFoldSummary.collect([activity]).latest == "Reading the config")
        let state = ChatTranscriptDisclosures()
        state.chats["one", default: .init()].expanded.insert("a")
        var choices = state.chats["one"]!
        precondition(choices.isOpen("fold-a", children: ["a", "tool"]))
        choices.setFold("fold-a", open: false, children: ["a", "tool"])
        precondition(!choices.isOpen("fold-a", children: ["a", "tool", "next"]))
        choices.expanded.insert("next")
        precondition(choices.isOpen("fold-a", children: ["a", "tool", "next"]))
        state.chats["one"] = choices
        precondition(state.chats["two", default: .init()].expanded.isEmpty)
        precondition(state.chats["one"]!.expanded == ["a", "next"])
        choices.setExpanded("next", open: false, inFold: "fold-a")
        precondition(choices.isOpen("fold-a", children: ["a", "tool", "next"]))
        precondition(!choices.expanded.contains("next"))
        var regrouped = ChatTranscriptDisclosures.Choices()
        regrouped.setFold("fold-tool", open: true, children: ["tool", "next"])
        precondition(regrouped.isOpen("fold-update", children: ["update", "tool", "next"]))
        regrouped.setFold("fold-update", open: false, children: ["update", "tool", "next"])
        precondition(!regrouped.isOpen("fold-update", children: ["update", "tool", "next"]))
        event["presentationRole"] = "progress"
        let progress = try JSONDecoder().decode(ChatEntry.self, from: JSONSerialization.data(withJSONObject: event))
        precondition(progress.presentationRole == "progress" && !ChatTranscriptRowKey.same(entry, progress))
        var solo = entry
        solo.memberID = nil; solo.memberName = nil
        precondition(ChatTranscriptSegment.outline([solo]) { _ in false }.map(\.id) == ["speaker-a", "a"])
    }
}
'''
        with tempfile.TemporaryDirectory() as directory:
            swift = Path(directory) / "Cases.swift"
            executable = swift.with_suffix("")
            swift.write_text(cases)
            subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(source / "ChatTranscriptLayout.swift"),
                            str(source / "ChatProviderActivity.swift"), str(swift), "-o", str(executable)], check=True, timeout=60)
            subprocess.run([str(executable)], check=True, timeout=10)
