"""Exercise host tool handoffs through the actual CLI adapters and wire relay.

Vendor processes are scripted; the host really reads, edits, and rereads a
temporary file. No credentials or external services are used by this suite.
"""
from contextlib import ExitStack
from functools import partial
import io
import itertools
import json
from pathlib import Path
import tempfile
import threading
import unittest
import uuid
from unittest.mock import patch
from types import SimpleNamespace

import cli_routes
from cli_tool_call import CLOSE_SENTINEL, OPEN_SENTINEL


TOOLS = [
    {"name": "read_file", "description": "Read a host workspace file.",
     "input_schema": {"type": "object", "properties": {"path": {"type": "string"}},
                      "required": ["path"]}},
    {"name": "write_file", "description": "Write a host workspace file.",
     "input_schema": {"type": "object", "properties": {
         "path": {"type": "string"}, "text": {"type": "string"}},
         "required": ["path", "text"]}},
]
MODELS = {"codex": "gpt-6-astra", "grok": "grok-4.6", "muse": "muse-spark-1.3",
          "antigravity": "gemini-3.1-pro", "claude": "sonnet"}


def envelope(name="read_file", arguments=None):
    return OPEN_SENTINEL + json.dumps({"name": name, "input": arguments or {}}) + CLOSE_SENTINEL


class Session:
    def __init__(self, events, *, codex=False):
        self.script = events
        self.returncode = None if codex else 0
        self.process = None
        self.stdin = io.StringIO()
        self.requests = []
        self.closed = False
        self.cleaned = threading.Event()

    def request(self, method, params, **kwargs):
        self.requests.append((method, params))
        return {"result": {"thread": {"id": "thread"}, "turn": {"id": "turn"}}}

    def notify(self, *args):
        pass

    def send(self, payload):
        self.stdin.write(payload)

    def events(self, **kwargs):
        yield from self.script

    def close(self):
        self.closed = True
        self.cleaned.set()

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()


def vendor_events(provider, name, arguments):
    wire = envelope(name, arguments)
    if provider in {"muse", "grok", "antigravity"}:
        wire = json.dumps({"text": "", "tool_calls": [
            {"name": name, "arguments": json.dumps(arguments)}]})
    if provider == "codex":
        from codex_cli_agent import _tool_alias
        return [{"id": 9, "method": "item/tool/call", "params": {
            "threadId": "thread", "turnId": "turn", "callId": "host_call",
            "namespace": "host", "tool": _tool_alias(name), "arguments": arguments}}]
    if provider == "grok":
        # grok 1.0.41 dispatches host tools through its own use_tool function.
        identifier = "call-" + uuid.uuid4().hex[:12]
        return [{"type": "system", "subtype": "init", "tools": ["use_tool"]},
                {"type": "stream_event", "event": {"type": "content_block_start", "index": 0, "content_block": {
                    "type": "tool_use", "id": identifier, "name": "use_tool", "input": {}}}},
                {"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {
                    "type": "input_json_delta",
                    "partial_json": json.dumps({"tool_name": name, "tool_input": arguments})}}},
                {"type": "stream_event", "event": {"type": "content_block_stop", "index": 0}},
                {"type": "stream_event", "event": {"type": "message_delta", "delta": {"stop_reason": "tool_use"}}}]
    if provider == "muse":
        return [{"payload_type": "run.output.delta", "payload": {"text": wire}},
                {"payload_type": "run.terminal.completed", "payload": {"terminal": "completed"}}]
    if provider == "antigravity":
        return [{"event": "step_update", "step_update": {"step_type": "agent_response", "text_delta": wire}},
                {"event": "result", "result": {"status": "SUCCESS", "response": wire}}]
    return [{"type": "stream_event", "event": {"type": "content_block_delta",
             "delta": {"type": "text_delta", "text": wire}}},
            {"type": "result", "subtype": "success", "stop_reason": "end_turn"}]


class HostCycleTests(unittest.TestCase):
    def test_read_edit_read_back_through_every_adapter(self):
        for provider, model in MODELS.items():
            with self.subTest(provider=provider), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "sample.txt"
                path.write_text("before")
                messages = [{"role": "user", "content": "Read sample.txt, replace before with after, and verify."}]
                operations = [("read_file", {"path": str(path)}),
                              ("write_file", {"path": str(path), "text": "after"}),
                              ("read_file", {"path": str(path)})]
                results = []
                for name, arguments in operations:
                    adapter = cli_routes.adapter_for(provider)
                    plan = cli_routes.plan_turn(provider, model, {"messages": messages,
                        "system": "Use host tools to perform the requested edit.",
                        "tools": TOOLS}, {}, wanted_output=128)
                    if results:
                        self.assertIn(results[-1], plan["body"]["messages"][-1]["content"])
                    session = Session(vendor_events(provider, name, arguments), codex=provider == "codex")
                    with ExitStack() as stack:
                        stack.enter_context(patch.object(adapter, "StdioSession", return_value=session))
                        if provider == "codex":
                            # This existing fixture scripts a new process per leg.
                            # Native continuation has its own persistent fixture.
                            stack.enter_context(patch.object(adapter, "run_turn",
                                partial(adapter.run_turn, spawner="one-shot-test")))
                        resolver = "runtime_binary" if provider == "codex" else "_resolve_binary"
                        stack.enter_context(patch.object(adapter, resolver, return_value="/fake/cli"))
                        wire = []
                        outcome = cli_routes.relay_cli_turn(cli_routes.run_turn(provider, plan["body"],
                            parse_tool_calls=True), wire.append, model=model)
                    self.assertIsNone(outcome["error"], outcome)
                    self.assertEqual(outcome["stop_reason"], "tool_use")
                    self.assertTrue(session.cleaned.wait(2), "CLI cleanup did not finish")
                    blocks = [event["content_block"] for event in wire if event["type"] == "content_block_start"]
                    call = next(block for block in blocks if block["type"] == "tool_use")
                    args = json.loads(next(event["delta"]["partial_json"] for event in wire
                        if event.get("delta", {}).get("type") == "input_json_delta"))
                    self.assertEqual((call["name"], args), (name, arguments))
                    # Only the host executes the operation, after receiving a
                    # successful tool handoff on the public wire.
                    if name == "write_file":
                        self.assertEqual(path.read_text(), "before")
                        path.write_text(args["text"])
                        result = "write completed"
                    else:
                        result = path.read_text()
                    results.append(result)
                    messages += [{"role": "assistant", "content": [{**call, "input": args}]},
                                 {"role": "user", "content": [{"type": "tool_result",
                                  "tool_use_id": call["id"], "content": result}]}]
                self.assertEqual(results, ["before", "write completed", "after"])
                self.assertEqual(path.read_text(), "after")

    def test_claude_native_mcp_call_reaches_the_host_instead_of_no_such_tool(self):
        # Codex + Sonnet 5, 24 Sep 2026: with the host tools only in prompt
        # text, the model called them natively and Claude Code answered "No
        # such tool available". Now they are attached over MCP, the model's
        # native call is handed to the host, and the CLI's refusal is cut off.
        import claude_cli_agent
        plan = cli_routes.plan_turn("claude", "sonnet", {
            "_provider_hub_surface": "responses", "tools": TOOLS,
            "_web_search": {"context_size": None, "allowed_domains": [], "live": True},
            "messages": [{"role": "user", "content": "Read sample.txt"}]}, {}, wanted_output=128)
        self.assertNotIn(OPEN_SENTINEL, plan["body"]["system"] or "")
        session = Session([
            {"type": "system", "subtype": "init", "tools": [
                "WebSearch", "mcp__host__read_file", "mcp__host__write_file"],
             "mcp_servers": [{"name": "host", "status": "connected"}]},
            {"type": "stream_event", "event": {"type": "content_block_start", "index": 0, "content_block": {
                "type": "tool_use", "id": "toolu_n1", "name": "mcp__host__read_file", "input": {}}}},
            {"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {
                "type": "input_json_delta", "partial_json": json.dumps({"path": "sample.txt"})}}},
            {"type": "stream_event", "event": {"type": "content_block_stop", "index": 0}},
            {"type": "stream_event", "event": {"type": "message_delta", "delta": {"stop_reason": "tool_use"}}},
            {"type": "user", "message": {"role": "user", "content": [{
                "type": "tool_result", "tool_use_id": "toolu_n1", "is_error": True,
                "content": "Permission for this tool use was denied."}]}},
            {"type": "stream_event", "event": {"type": "content_block_delta", "delta": {
                "type": "text_delta", "text": "I have no file access here."}}},
            {"type": "result", "subtype": "success", "stop_reason": "end_turn"}])
        spawned = []

        def spawn(argv, **kwargs):
            spawned.append(argv)
            return session

        with patch.object(claude_cli_agent, "StdioSession", side_effect=spawn), \
                patch.object(claude_cli_agent, "_resolve_binary", return_value="/fake/cli"):
            wire = []
            outcome = cli_routes.relay_cli_turn(cli_routes.run_turn("claude", plan["body"], parse_tool_calls=True),
                                                wire.append, model="sonnet")
        self.assertIsNone(outcome["error"], outcome)
        self.assertEqual(outcome["stop_reason"], "tool_use")
        self.assertTrue(session.cleaned.wait(2), "CLI cleanup did not finish")
        self.assertEqual(len(spawned), 1)
        self.assertIn("--mcp-config", spawned[0])
        # The route passes typed history, so the turn starts as a live session
        # (its host server pre-approved). This CLI answers the call itself
        # rather than waiting in the bridge, so the handoff falls back to the
        # stateless one: the child is stopped and nothing is kept waiting.
        self.assertEqual(spawned[0][-4:], ["--allowedTools", "WebSearch,mcp__host", "--tools", "WebSearch"])
        blocks = [event["content_block"] for event in wire if event["type"] == "content_block_start"]
        self.assertEqual([(block["type"], block.get("name")) for block in blocks], [("tool_use", "read_file")])
        arguments = [json.loads(event["delta"]["partial_json"]) for event in wire
                     if event.get("delta", {}).get("type") == "input_json_delta"]
        self.assertEqual(arguments, [{"path": "sample.txt"}])

    def test_antigravity_replays_complete_host_history_on_both_surfaces(self):
        arguments = {"path": "sample.txt", "text": "preserve this edit\n" * 100}
        for surface in ("messages", "responses"):
            with self.subTest(surface=surface):
                plan = cli_routes.plan_turn("antigravity", "gemini-3.1-pro", {
                    "_provider_hub_surface": surface, "tools": TOOLS,
                    "messages": [
                        {"role": "user", "content": "Edit sample.txt"},
                        {"role": "assistant", "content": [{"type": "tool_use",
                            "id": "edit_1", "name": "write_file", "input": arguments}]},
                        {"role": "user", "content": [{"type": "tool_result",
                            "tool_use_id": "edit_1", "is_error": True,
                            "content": "Write failed: the file changed."}]}]},
                    {}, wanted_output=128)
                request = plan["body"]
                self.assertIn("host_tool_schema", request)
                call = json.loads(request["messages"][1]["content"])
                self.assertEqual(call["input"], arguments)
                result = json.loads(request["messages"][2]["content"].split("\n\n<host_note>")[0])
                self.assertEqual(result["tool_use_id"], call["id"])
                self.assertTrue(result["is_error"])
                self.assertEqual(result["content"], "Write failed: the file changed.")

    def test_transcript_headers_allow_host_actions(self):
        for provider in MODELS:
            if provider == "codex":
                continue
            adapter = cli_routes.adapter_for(provider)
            text = adapter.render_prompt([{"role": "user", "content": "Edit the file"}], system="host tools")
            self.assertNotIn("You have no tools", text)
            self.assertNotIn("cannot take actions", text)
            self.assertIn("host application", text)


class AgyNativeHandoffTests(unittest.TestCase):
    def test_hook_explicitly_allows_finish_and_only_scoped_images(self):
        import subprocess
        import sys
        import agy_cli_agent as adapter

        with tempfile.TemporaryDirectory() as directory:
            image = str((Path(directory) / "image.png").resolve())
            hook_root = adapter._install_host_hook(directory, [image])
            for index, (name, args, expected) in enumerate([
                ("finish", {"text": "Ready", "tool_calls": []}, "allow"),
                ("view_file", {"AbsolutePath": image}, "allow"),
                ("view_file", {"AbsolutePath": "/workspace/private.txt"}, "deny"),
                ("run_command", {"CommandLine": "pwd"}, "deny"),
            ]):
                with self.subTest(name=name, args=args):
                    payload = {"conversationId": "c1", "stepIdx": index,
                               "toolCall": {"name": name, "args": args}}
                    result = subprocess.run([sys.executable, str(hook_root / "host_handoff.py")],
                                            input=json.dumps(payload), text=True, capture_output=True, check=True)
                    self.assertEqual(json.loads(result.stdout)["decision"], expected)
                    self.assertEqual((hook_root / f"blocked-{index}.json").exists(), expected == "deny")

    def handoff(self, native_name, parameters, host_tools, *, receipt=True, terminal="ERROR",
                tool_choice=None, stale_receipt=False):
        import subprocess
        import sys
        import agy_cli_agent as adapter

        plan = cli_routes.plan_turn("antigravity", "gemini-3.1-pro", {
            "tools": host_tools, "tool_choice": tool_choice,
            "messages": [{"role": "user", "content": "Inspect the repository."}]}, {}, wanted_output=128)
        sessions = []
        directories = []
        def factory(argv, **kwargs):
            directory = Path(kwargs["cwd"])
            directories.append(directory)
            session = Session([])
            sessions.append(session)
            step = {"conversation_id": "native-c1", "step_index": 2, "step_type": "tool",
                    "state": "ACTIVE", "tool_info": {"name": native_name, "parameters": parameters}}
            def script():
                yield {"event": "step_update", "step_update": step}
                if receipt:
                    payload = {"conversationId": "other" if stale_receipt else "native-c1", "stepIdx": 2,
                               "toolCall": {"name": native_name, "args": parameters}}
                    result = subprocess.run([sys.executable, str(directory / ".agents/host_handoff.py")],
                                            input=json.dumps(payload), text=True, capture_output=True, check=True)
                    self.assertEqual(json.loads(result.stdout)["decision"], "deny")
                    # The receipt may exist while the hook is still running.
                    # No host call may escape until agy confirms the denial.
                    yield {"event": "step_update", "step_update": step}
                session.confirmation_sent = True
                yield {"event": "step_update", "step_update": {**step, "state": terminal,
                    "tool_info": {**step["tool_info"], "error": {
                        "message": "tool call denied by pre-tool hook: Provider Hub captured this request."}}}}
                self.fail("The adapter continued consuming the native loop after a handoff or failure")
            session.script = script()
            return session

        with patch.object(adapter, "StdioSession", side_effect=factory), \
                patch.object(adapter, "_resolve_binary", return_value="/fake/agy"):
            events = list(cli_routes._tool_turn(adapter, plan["body"], timeout=10))
        self.assertTrue(all(session.closed for session in sessions))
        self.assertTrue(all(not directory.exists() for directory in directories))
        return [event for event in events if event["type"] != "ping"], sessions

    def test_native_command_maps_to_each_desktop_tool(self):
        for name, expected in (("exec_command", {"cmd": "git status --short", "workdir": "/workspace"}),
                               ("Bash", {"command": "cd /workspace && git status --short"})):
            with self.subTest(host=name):
                events, sessions = self.handoff("run_command", {
                    "CommandLine": "git status --short", "Cwd": "/workspace", "toolAction": "Checking status"},
                    [{"name": name, "input_schema": {"type": "object"}}])
                self.assertEqual([event["type"] for event in events], ["tool_call", "message_stop"])
                self.assertEqual(events[0]["name"], name)
                self.assertEqual(events[0]["input"], expected)
                self.assertEqual(len(sessions), 1)
                self.assertTrue(sessions[0].confirmation_sent)

    def test_claude_send_message_wrapper_becomes_one_real_host_call(self):
        arguments = {"file_path": "/workspace/AGENTS.md"}
        message = json.dumps({"text": "Reading the repository guidance.", "tool_calls": [
            {"name": "Read", "arguments": json.dumps(arguments)}]})
        events, sessions = self.handoff("send_message", {"Recipient": "user", "Message": message},
                                      [{"name": "Read", "input_schema": {"type": "object"}}])
        self.assertEqual([event["type"] for event in events], ["text_delta", "tool_call", "message_stop"])
        self.assertEqual(events[1]["name"], "Read")
        self.assertEqual(events[1]["input"], arguments)
        self.assertEqual(len(sessions), 1)

    def test_completed_native_action_without_receipt_is_never_reissued(self):
        events, sessions = self.handoff("run_command", {"CommandLine": "touch completed"},
                                      [{"name": "Bash", "input_schema": {"type": "object"}}],
                                      receipt=False, terminal="DONE")
        self.assertEqual([event["type"] for event in events], ["error"])
        self.assertEqual(len(sessions), 1)

    def test_completed_native_action_with_receipt_is_never_reissued(self):
        events, sessions = self.handoff("run_command", {"CommandLine": "touch completed"},
                                      [{"name": "Bash", "input_schema": {"type": "object"}}],
                                      terminal="DONE")
        self.assertEqual([event["type"] for event in events], ["error"])
        self.assertIn("did not confirm", events[0]["message"])
        self.assertEqual(len(sessions), 1)

    def test_mismatched_capture_cannot_authorize_a_handoff(self):
        events, sessions = self.handoff("run_command", {"CommandLine": "pwd"},
                                      [{"name": "Bash", "input_schema": {"type": "object"}}], stale_receipt=True)
        self.assertEqual([event["type"] for event in events], ["error"])
        self.assertIn("receipt did not match", events[0]["message"])
        self.assertEqual(len(sessions), 1)

    def test_unmapped_captured_action_gets_only_one_correction(self):
        events, sessions = self.handoff("unknown_operation", {}, TOOLS)
        self.assertEqual([event["type"] for event in events], ["error"])
        self.assertEqual(len(sessions), 2)

    def test_captured_action_respects_required_host_tool(self):
        events, sessions = self.handoff("read_file", {"path": "README.md"}, TOOLS,
                                      tool_choice={"type": "tool", "name": "write_file"})
        self.assertEqual([event["type"] for event in events], ["error"])
        self.assertEqual(len(sessions), 2)

    def test_unknown_host_tool_rejection_is_translated_without_reexecution(self):
        import agy_cli_agent as adapter
        with tempfile.TemporaryDirectory() as directory:
            state = adapter._TurnState()
            state.structured = True
            state.hook_root = Path(directory)
            state.tools = [{"name": "exec_command", "input_schema": {"type": "object"}}]
            step = {"conversation_id": "c1", "step_index": 2, "state": "ERROR",
                    "tool_info": {"name": "exec_command", "parameters": {"cmd": "cat README.md"},
                                  "error": {"message": 'unknown tool: "exec_command" — check spelling'}}}
            adapter._capture_native_handoff(step, state)
            self.assertIsNone(state.failure)
            reply = json.loads(state.handoff_reply)
            self.assertEqual(reply["tool_calls"], [
                {"name": "exec_command", "arguments": json.dumps({"cmd": "cat README.md"})}])

    def test_native_file_range_preserves_host_read_semantics_and_shell_quoting(self):
        import agy_cli_agent as adapter
        import shlex
        parameters = {"AbsolutePath": "/workspace/it's a file.md", "StartLine": 3, "EndLine": 8}
        for name in ("Read", "exec_command"):
            reply = json.loads(adapter._host_reply_for_native("view_file", parameters,
                               [{"name": name, "input_schema": {"type": "object"}}]))
            call = reply["tool_calls"][0]
            self.assertEqual(call["name"], name)
            arguments = json.loads(call["arguments"])
            if name == "Read":
                self.assertEqual(arguments, {"file_path": parameters["AbsolutePath"], "offset": 3, "limit": 6})
            else:
                self.assertEqual(shlex.split(arguments["cmd"]), ["sed", "-n", "3,8p", parameters["AbsolutePath"]])


class FailedHandoffTests(unittest.TestCase):
    def parse(self, events, **kwargs):
        return list(cli_routes._parse_tool_stream(iter(events), tools=TOOLS, **kwargs))

    def test_malformed_truncated_and_unoffered_calls_never_reach_host(self):
        bad = [OPEN_SENTINEL + '{"name": "read_file", "input": {broken}}' + CLOSE_SENTINEL,
               OPEN_SENTINEL + '{"name": "read_file"', envelope("unoffered")]
        for wire in bad:
            with self.subTest(wire=wire):
                events = self.parse([{"type": "text_delta", "text": envelope() + wire},
                                     {"type": "message_stop", "stop_reason": "end_turn"}])
                self.assertEqual([e["type"] for e in events], ["error"])
                self.assertNotIn("broken", events[0]["message"])
                self.assertNotIn(OPEN_SENTINEL, events[0]["message"])

    def test_cancelled_or_truncated_stream_discards_pending_calls(self):
        for terminal in [[], [{"type": "error", "message": "cancelled"}],
                         [{"type": "message_stop", "stop_reason": "cancelled"}],
                         [{"type": "message_stop", "stop_reason": "unknown"}]]:
            events = self.parse([{"type": "text_delta", "text": envelope()}] + terminal)
            self.assertEqual([e["type"] for e in events], ["error"])

    def test_required_tool_cannot_finish_with_a_promise(self):
        events = self.parse([{"type": "text_delta", "text": "I will edit that now."},
                             {"type": "message_stop", "stop_reason": "end_turn"}],
                            tool_choice={"type": "any"})
        self.assertEqual(events[-1]["type"], "error")

    def test_relay_closes_producer_on_terminal_and_error(self):
        for terminal in ({"type": "message_stop", "stop_reason": "end_turn"},
                         {"type": "error", "message": "failed"}):
            closed = []
            def source():
                try:
                    yield terminal
                    self.fail("Relay consumed events after terminal")
                finally:
                    closed.append(True)
            cli_routes.relay_cli_turn(source(), lambda _: None, model="test")
            self.assertEqual(closed, [True])

    def test_native_history_preserves_call_result_identity_and_long_arguments(self):
        import codex_cli_agent
        text = "data " * 100
        items = codex_cli_agent._history_items([
            {"role": "assistant", "content": [{"type": "tool_use", "id": "c1",
             "name": "write_file", "input": {"text": text}}]},
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "c1",
             "is_error": True, "content": "Permission denied by host"}]}])
        self.assertEqual(items[0]["namespace"], "host")
        self.assertEqual(json.loads(items[0]["arguments"])["text"], text)
        self.assertEqual(items[0]["call_id"], items[1]["call_id"])
        self.assertEqual(items[1]["type"], "function_call_output")
        self.assertIn("Host tool error", items[1]["output"])

    def test_invalid_call_gets_one_correction_without_executing_failed_batch(self):
        requests = []
        closed = []
        def run(request, **kwargs):
            requests.append(request)
            try:
                yield {"type": "text_delta", "text": "I'll list the files first.\n"}
                wire = envelope() + OPEN_SENTINEL + "{broken}" + CLOSE_SENTINEL if len(requests) == 1 else envelope()
                yield {"type": "text_delta", "text": wire}
                yield {"type": "message_stop", "stop_reason": "end_turn"}
            finally:
                closed.append(True)
        request = {"tools": TOOLS, "messages": [{"role": "user", "content": "Read file"}]}
        events = list(cli_routes._tool_turn(SimpleNamespace(run_turn=run), request, timeout=10))
        self.assertEqual([event["type"] for event in events if event["type"] != "ping"],
                         ["text_delta", "tool_call", "message_stop"])
        self.assertEqual([event["text"] for event in events if event["type"] == "text_delta"],
                         ["I'll list the files first.\n"])
        self.assertEqual(len(requests), 2)
        self.assertEqual(len(closed), 2)
        self.assertEqual(len(request["messages"]), 1)
        correction = requests[1]["messages"][-1]["content"]
        self.assertIn("nothing in it was executed", correction)
        self.assertIn("do not perform that work again", correction)
        self.assertIn("tool-call delimiters", correction)

    def test_envelope_history_spells_past_calls_in_the_envelope_it_must_write(self):
        # 7 Dec 2026: Mistral through Vibe copied "[tool call: ...]" history
        # lines into its replies, so no call reached the host. Vibe now calls
        # host tools natively; Muse on the Responses surface still writes the
        # envelope.
        from cli_tool_call import HISTORY_ARGUMENT_CHARS, ToolCallParser
        long_text = "x" * (HISTORY_ARGUMENT_CHARS + 50)
        payload = {"tools": TOOLS, "messages": [
            {"role": "user", "content": "Write it"},
            {"role": "assistant", "content": [{"type": "text", "text": "Writing."},
                                              {"type": "tool_use", "id": "c1", "name": "write_file",
                                               "input": {"path": "a.txt", "text": long_text}}]},
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "c1", "content": "ok"}]}]}
        plan = cli_routes.plan_turn("muse", "muse-spark", {**payload, "_provider_hub_surface": "responses"}, {},
                                    wanted_output=64)
        assistant = plan["body"]["messages"][1]["content"]
        self.assertNotIn("[tool call:", assistant)
        parser = ToolCallParser()
        events = parser.feed(assistant) + parser.finish()
        call = next(payload for kind, payload in events if kind == "call")
        self.assertEqual(call["name"], "write_file")
        self.assertEqual(call["input"]["path"], "a.txt")
        self.assertTrue(call["input"]["text"].endswith("…[50 more characters]"))
        self.assertIn('"id": "c1"', assistant)
        self.assertIn("[tool result for c1]", plan["body"]["messages"][2]["content"])
        # A native-tool route keeps the bracket spelling; its calls never come from text.
        for provider, model in (("claude", "sonnet"), ("mistral", "mistral-large-4-0")):
            with self.subTest(provider=provider):
                native = cli_routes.plan_turn(provider, model, payload, {}, wanted_output=64)
                self.assertIn("[tool call: write_file (c1)", native["body"]["messages"][1]["content"])
                self.assertNotIn("<<<tool_call>>>", native["body"]["system"] or "")

    def test_a_call_written_as_bracket_text_gets_one_correction_then_stands(self):
        bracket = '[tool call: read_file (vibe_1) with {"path": "a.txt"}]'
        for second, live in itertools.product((envelope(), bracket), (False, True)):
            with self.subTest(second=second[:12], live=live):
                requests = []
                def run(request, **kwargs):
                    requests.append(request)
                    yield {"type": "text_delta", "text": "Checking.\n" + (bracket if len(requests) == 1 else second)}
                    yield {"type": "message_stop", "stop_reason": "end_turn"}
                request = {"tools": TOOLS, "messages": [{"role": "user", "content": "Read file"}]}
                events = [event for event in cli_routes._tool_turn(SimpleNamespace(run_turn=run, LIVE_NARRATION=live),
                                                                   request, timeout=10) if event["type"] != "ping"]
                self.assertEqual(len(requests), 2)
                # Shown as it is written or not, the rejected call never reaches the client.
                self.assertEqual("".join(event.get("text", "") for event in events),
                                 ("Checking.\n\n\n" if live else "") + "Checking.\n" + (bracket if second == bracket else ""))
                correction = requests[1]["messages"][-1]["content"]
                self.assertIn("read_file call was written as bracketed transcript text", correction)
                self.assertIn("tool-call delimiters", correction)
                if second == bracket:
                    # Out of corrections: the reply stands rather than failing the turn.
                    self.assertEqual(events[-1], {"type": "message_stop", "stop_reason": "end_turn"})
                else:
                    self.assertEqual([event["type"] for event in events][-2:], ["tool_call", "message_stop"])
        # Prose naming a tool the host did not offer is left alone.
        def unoffered(request, **kwargs):
            yield {"type": "text_delta", "text": '[tool call: delete_all (x) with {}]'}
            yield {"type": "message_stop", "stop_reason": "end_turn"}
        events = list(cli_routes._tool_turn(SimpleNamespace(run_turn=unoffered),
                                            {"tools": TOOLS, "messages": []}, timeout=10))
        self.assertEqual(events[-1], {"type": "message_stop", "stop_reason": "end_turn"})

    def test_live_narration_reaches_the_client_before_the_step_ends(self):
        progress = []
        def run(request, **kwargs):
            yield {"type": "text_delta", "text": "I'll list the files first.\n"}
            progress.append("narrated")
            yield {"type": "text_delta", "text": envelope()}
            yield {"type": "message_stop", "stop_reason": "end_turn"}
        request = {"tools": TOOLS, "messages": [{"role": "user", "content": "Read file"}]}
        for live in (True, False):
            with self.subTest(live=live):
                progress.clear()
                stream = cli_routes._tool_turn(SimpleNamespace(run_turn=run, LIVE_NARRATION=live), request, timeout=10)
                first = next(event for event in stream if event["type"] != "ping")
                self.assertEqual(first, {"type": "text_delta", "text": "I'll list the files first.\n"})
                # Held narration waits for the call; live narration does not.
                self.assertEqual(progress, [] if live else ["narrated"])
                self.assertEqual([event["type"] for event in stream if event["type"] != "ping"],
                                 ["tool_call", "message_stop"])

    def test_a_retry_after_live_narration_holds_its_text_and_is_told_what_was_shown(self):
        requests = []
        def run(request, **kwargs):
            requests.append(request)
            if len(requests) == 1:
                yield {"type": "text_delta", "text": "I'll list the files first.\n"}
                yield {"type": "text_delta", "text": OPEN_SENTINEL + "{broken}" + CLOSE_SENTINEL}
            else:
                yield {"type": "text_delta", "text": "Listing now.\n"}
                yield {"type": "text_delta", "text": envelope()}
            yield {"type": "message_stop", "stop_reason": "end_turn"}
        request = {"tools": TOOLS, "messages": [{"role": "user", "content": "Read file"}]}
        events = [event for event in cli_routes._tool_turn(SimpleNamespace(run_turn=run, LIVE_NARRATION=True),
                                                          request, timeout=10) if event["type"] != "ping"]
        self.assertEqual([(event["type"], event.get("text")) for event in events],
                         [("text_delta", "I'll list the files first.\n"), ("text_delta", "\n\nListing now.\n"),
                          ("tool_call", None), ("message_stop", None)])
        self.assertEqual(len(requests), 2)
        correction = requests[1]["messages"][-1]["content"]
        self.assertIn("nothing in it was executed", correction)
        self.assertIn("already been shown to the user; do not repeat it", correction)

    def test_routes_with_native_host_calls_stream_their_narration(self):
        import claude_cli_agent
        import vibe_cli_agent
        self.assertIs(claude_cli_agent.LIVE_NARRATION, True)
        self.assertIs(vibe_cli_agent.LIVE_NARRATION, True)

    def test_repeated_invalid_calls_stop_after_one_retry_and_cancellation_never_retries(self):
        for cancelled in (False, True):
            requests = []
            def run(request, **kwargs):
                requests.append(request)
                yield {"type": "text_delta", "text": OPEN_SENTINEL + "{broken}" + CLOSE_SENTINEL}
                yield {"type": "message_stop", "stop_reason": "end_turn"}
            def cancel(request, **kwargs):
                requests.append(request)
                yield {"type": "message_stop", "stop_reason": "cancelled"}
            events = list(cli_routes._tool_turn(SimpleNamespace(run_turn=cancel if cancelled else run),
                                                {"tools": TOOLS}, timeout=10))
            self.assertEqual(len(requests), 1 if cancelled else 2)
            self.assertEqual([event["type"] for event in events], ["error"])


if __name__ == "__main__":
    unittest.main()
