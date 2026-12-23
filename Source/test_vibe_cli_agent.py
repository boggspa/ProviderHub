import itertools
import json
import os
from pathlib import Path
import tempfile
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import vibe_cli_agent as vibe


def opened(active="mistral-large-4-0"):
    return {"sessionId": "vibe-session", "configOptions": [
        {"id": "model", "currentValue": active, "options": [
            {"value": "mistral-large-4-0", "description": "mistral-large-4-0", "name": "Mistral Large 4"},
            {"value": "mistral-medium-3.5", "description": "mistral-vibe-cli-latest", "name": "Mistral Medium 3.5"},
            {"value": "local", "name": "Local"}]},
        {"id": "thinking", "currentValue": "high", "options": [{"value": "off"}, {"value": "high"}]}]}


class FakeSession:
    script = None

    def __init__(self, argv, *, cwd, env, **_kwargs):
        self.argv = argv
        self.cwd = Path(cwd)
        self.env = env
        self.profile = Path(env["VIBE_HOME"])
        self.config = tomllib.loads((self.profile / "config.toml").read_text())
        self.agent = tomllib.loads((self.profile / "agents" / "provider-hub.toml").read_text())
        self.agent_prompt = (self.profile / "prompts" / "provider-hub.md").read_text()
        self.dotenv = (self.profile / ".env").read_text() if (self.profile / ".env").exists() else ""
        self._ids = itertools.count(1)
        self._eof = False
        self.requests = []
        self.sent = []
        self.closed = False

    def request(self, method, params):
        self.requests.append((method, params))
        if method == "session/new":
            return {"result": opened()}
        if method == "session/set_config_option":
            return {"result": opened(params["value"])}
        return {"result": {"protocolVersion": 1}}

    def send(self, data):
        self.sent.append(json.loads(data))

    def events(self, *, timeout):
        prompt = self.sent[0]
        if self.script is not None:
            for item in self.script(prompt["id"]):
                yield item
            return
        yield {"method": "session/request_permission", "id": 91}
        yield {"method": "session/update", "params": {"sessionId": "other-session", "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"text": "other"}}}}
        yield {"method": "session/update", "params": {"sessionId": "vibe-session", "update": {
            "sessionUpdate": "tool_call_update", "toolCallId": "compaction", "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": "Context compacted"}}]}}}
        yield {"method": "session/update", "params": {"sessionId": "vibe-session", "update": {
            "sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "thinking"}}}}
        yield {"method": "session/update", "params": {"sessionId": "vibe-session", "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"text": "hello"}}}}
        yield {"id": prompt["id"], "result": {"stopReason": "end_turn", "usage": {
            "inputTokens": 30, "outputTokens": 4, "cachedReadTokens": 12}}}

    def close(self):
        self.closed = True


def update(body):
    return {"method": "session/update", "params": {"sessionId": "vibe-session", "update": body}}


def native(name, raw):
    return update({"sessionUpdate": "tool_call", "toolCallId": "effect-1", "status": "in_progress",
                   "rawInput": raw, "_meta": {"tool_name": name, "effect_kind": "tool"}})


def chunk(text, message=None):
    return update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text},
                   **({"messageId": message} if message else {})})


def denial(tool_id="effect-1"):
    return update({"sessionUpdate": "tool_call_update", "toolCallId": tool_id, "status": "failed",
                   "content": [{"type": "content", "content": {
                       "type": "text", "text": "Tool execution denied by approval policy"}}]})


HOST_TOOLS = [
    {"name": "read_file", "input_schema": {"type": "object", "properties": {
        "path": {"type": "string"}, "offset": {"type": "integer"}, "limit": {"type": "integer"}}}},
    {"name": "run_shell", "input_schema": {"type": "object", "properties": {
        "command": {"type": "string"}, "timeout": {"type": "number"}}}},
]


class VibeCliTests(unittest.TestCase):
    def setUp(self):
        temporary = self.enterContext(tempfile.TemporaryDirectory())
        self.home = Path(temporary)
        self.enterContext(patch.dict(os.environ, {"VIBE_HOME": temporary,
                                                  "MISTRAL_API_KEY": "ambient-key",
                                                  "MISTRAL_TOKEN": "ambient-token",
                                                  "VIBE_MODELS": "ambient-models"}))
        self.enterContext(patch.object(vibe, "_binary", return_value="/fake/vibe-acp"))
        self.spawn = self.enterContext(patch.object(vibe, "StdioSession", side_effect=self.spawn_session))

    def spawn_session(self, *args, **kwargs):
        self.session = FakeSession(*args, **kwargs)
        return self.session

    def scripted_turn(self, items, tools=HOST_TOOLS):
        with patch.object(FakeSession, "script", staticmethod(lambda prompt_id: items(prompt_id))):
            return list(vibe.run_turn({"model": "mistral-large-4-0", "tools": tools,
                                       "messages": [{"role": "user", "content": "Compare the trees"}]}))

    def test_profile_replaces_vibe_persona_with_the_hub_transport_agent(self):
        vibe.catalogue()
        self.assertEqual(self.session.config["default_agent"], "provider-hub")
        self.assertEqual(self.session.agent["system_prompt_id"], "provider-hub")
        self.assertIn("mcp_host.read_file", self.session.agent_prompt)
        self.assertIn("search_tool_functions", self.session.agent_prompt)
        self.assertIn("same name as a host tool", self.session.agent_prompt)
        self.assertIn("never the host or the user's", self.session.agent_prompt)

    def test_host_tools_attach_as_the_host_mcp_server_with_vibes_own_tools_off(self):
        events = self.scripted_turn(lambda prompt_id: [{"id": prompt_id, "result": {"stopReason": "end_turn"}}])
        self.assertEqual(events[-1], {"type": "message_stop", "stop_reason": "end_turn"})
        self.assertEqual(self.session.requests[1][1]["mcpServers"], [])
        servers = self.session.config["mcp_servers"]
        self.assertEqual([(server["name"], server["transport"]) for server in servers], [("host", "stdio")])
        self.assertEqual(servers[0]["tool_timeout_sec"], vibe._HOST_CALL_TIMEOUT)
        self.assertGreater(vibe._HOST_CALL_TIMEOUT, vibe._POOL.pending_ttl)
        # A list, never a string Vibe would shell-split at a space in the interpreter path.
        self.assertIsInstance(servers[0]["command"], list)
        self.assertTrue(servers[0]["command"][-1].endswith("host-tools.json"))
        self.assertNotIn("args", servers[0])
        self.assertEqual(self.session.env["VIBE_ENABLE_MCP"], "true")
        self.assertNotEqual(self.session.env["VIBE_DISABLED_TOOLS"], '["*"]')
        text = self.session.sent[0]["params"]["prompt"][0]["text"]
        self.assertIn("`read_file` is `mcp_host.read_file`", text)
        self.assertNotIn("<<<tool_call>>>", text)
        self.assertEqual(text.count(vibe.HOST_EXECUTION_NOTE), 1)

    def test_disabled_patterns_spare_every_host_tool_short_name(self):
        # vibe-acp 3.1.4 matches disable patterns against an MCP tool's short
        # name too: "read_file" or ["*"] hid mcp_host.read_file (8 Dec 2026).
        import fnmatch
        import re

        def disabled(name):
            for pattern in json.loads(vibe._NATIVE_TOOLS_OFF):
                if pattern.startswith("re:"):
                    if re.fullmatch(pattern[3:], name):
                        return True
                elif fnmatch.fnmatch(name.lower(), pattern.lower()):
                    return True
            return False

        for native in ("file_system.read_file", "file_system.bash", "file_system.edit", "self.sleep", "skill",
                       "vibe.unified_harness_scratchpad", "process_start", "agents_spawn", "agents.spawn",
                       "connector_web_search_open_url", "connector_web_search.search"):
            self.assertTrue(disabled(native), native)
        for host in ("read_file", "run_shell", "apply_patch", "search_files", "list_files", "write_file",
                     "edit", "bash", "mcp_host.read_file", "mcp_host.run_shell", "read_history", "attach_image"):
            self.assertFalse(disabled(host), host)

    def test_a_host_call_ends_a_stateless_step(self):
        events = self.scripted_turn(lambda prompt_id: [
            chunk("I'll find the host tools."),
            native("search_tool_functions", {"mode": "best_match"}),
            native("mcp_host.read_file", {"path": "Source/vibe_cli_agent.py", "limit": 40}),
            {"id": prompt_id, "result": {"stopReason": "end_turn"}}])
        self.assertEqual([event["type"] for event in events], ["text_delta", "tool_call", "message_stop"])
        self.assertEqual((events[1]["id"], events[1]["name"], events[1]["input"]),
                         ("effect-1", "read_file", {"path": "Source/vibe_cli_agent.py", "limit": 40}))
        self.assertEqual(events[2]["stop_reason"], "tool_use")

    def test_a_denied_native_call_leaves_the_turn_to_continue(self):
        events = self.scripted_turn(lambda prompt_id: [
            native("bash", {"command": "ls"}), denial(), chunk("Using the host tools instead."),
            {"id": prompt_id, "result": {"stopReason": "end_turn"}}])
        self.assertEqual([event["type"] for event in events], ["text_delta", "message_stop"])

    def test_permission_is_granted_only_to_an_announced_host_call(self):
        allowed = vibe._answer_inbound
        sent = []
        session = SimpleNamespace(send=lambda data: sent.append(json.loads(data)), sent=sent)
        options = [{"optionId": "allow_once", "kind": "allow_once"},
                   {"optionId": "allow_always", "kind": "allow_always"},
                   {"optionId": "reject_once", "kind": "reject_once"}]
        for call_id, outcome in (("effect-1", "allow_once"), ("effect-2", "reject_once")):
            allowed(session, {"id": 7, "method": "session/request_permission",
                              "params": {"toolCall": {"toolCallId": call_id}, "options": options}}, {"effect-1": {}})
            self.assertEqual(session.sent[-1]["result"]["outcome"], {"outcome": "selected", "optionId": outcome})
        allowed(session, {"id": 8, "method": "fs/read_text_file", "params": {}}, {"effect-1": {}})
        self.assertEqual(session.sent[-1]["error"]["code"], -32601)

    def test_a_hyphenated_host_tool_maps_back_from_vibes_rewritten_name(self):
        toolset = vibe.HostToolset([{"name": "fetch-page", "input_schema": {"type": "object"}}],
                                   prefix=vibe._HOST_PREFIX, pattern=vibe._SERVED_NAME)
        names = vibe._vibe_names(toolset)
        (qualified, host), = names.items()
        self.assertEqual(host, "fetch-page")
        self.assertRegex(qualified, r"^mcp_host\.[A-Za-z0-9_]+$")
        update = {"sessionUpdate": "tool_call", "toolCallId": "t1", "rawInput": {"url": "x"},
                  "_meta": {"tool_name": qualified}}
        self.assertEqual(vibe._host_call(update, names)["name"], "fetch-page")

    def test_live_matching_ignores_reasoning_chat_never_stores(self):
        history = [{"role": "user", "content": "hi"},
                   {"role": "assistant", "content": [{"type": "thinking", "thinking": "hmm", "signature": "s"},
                                                     {"type": "text", "text": "Hello."}]},
                   {"role": "user", "content": "again"}]
        self.assertEqual(vibe.without_reasoning(history)[1]["content"], [{"type": "text", "text": "Hello."}])
        self.assertIs(vibe.without_reasoning(history)[0], history[0])
        self.assertEqual(len(history[1]["content"]), 2)

    def test_compaction_progress_is_not_a_host_call(self):
        events = self.scripted_turn(lambda prompt_id: [
            update({"sessionUpdate": "tool_call", "toolCallId": "compact-1", "title": "Compacting",
                    "kind": "other", "status": "in_progress"}),
            update({"sessionUpdate": "tool_call", "toolCallId": "checkpoint-1", "kind": "think",
                    "status": "completed", "_meta": {"checkpoint_kind": "turn"}}),
            chunk("done"), {"id": prompt_id, "result": {"stopReason": "end_turn"}}])
        self.assertEqual([event["type"] for event in events], ["text_delta", "message_stop"])

    def test_each_message_in_a_step_is_a_paragraph_and_so_is_one_started_again(self):
        events = self.scripted_turn(lambda prompt_id: [
            chunk("Let me check", "m1"), chunk(" the setup.", "m1"), chunk("Now the file.", "m2"), chunk("It says for", "m3"),
            {"method": "_session/retrying", "params": {"category": "connection"}}, chunk("It says", "m3"), chunk(" 42.", "m3"),
            {"id": prompt_id, "result": {"stopReason": "end_turn"}}])
        self.assertEqual("".join(event.get("text", "") for event in events),
                         "Let me check the setup.\n\nNow the file.\n\nIt says for\n\nIt says 42.")

    def test_text_is_passed_on_as_it_is_written(self):
        progress = []

        def leg():
            yield {"type": "text_delta", "text": "One. ", "message": "m1"}
            progress.append("went on")
            yield {"type": "text_delta", "text": "Two.", "message": "m1"}

        stream = vibe._as_written(leg())
        self.assertEqual((next(stream), progress), ({"type": "text_delta", "text": "One. "}, []))
        self.assertEqual(next(stream), {"type": "text_delta", "text": "Two."})

    def test_a_ruled_line_waits_for_its_end_and_is_shown_in_full(self):
        for after in ("", "\nAfter it."):
            with self.subTest(after=after):
                events = self.scripted_turn(lambda prompt_id: [
                    chunk("Before it.\n"), *(chunk("-" * 20) for _ in range(12)), *([chunk(after)] if after else []),
                    {"id": prompt_id, "result": {"stopReason": "end_turn"}}])
                self.assertEqual("".join(event.get("text", "") for event in events), "Before it.\n" + "-" * 240 + after)
                self.assertEqual(events[-1], {"type": "message_stop", "stop_reason": "end_turn"})

    def test_runaway_repetition_stops_the_reply_after_a_few_copies(self):
        events = self.scripted_turn(lambda prompt_id: [
            chunk("I'll start by reading the Provider Hub implementation.\n\n\n"),
            *(chunk("</br>\n") for _ in range(2000)),
            {"id": prompt_id, "result": {"stopReason": "end_turn"}}])
        self.assertEqual(events[-1]["code"], "vibe_runaway_output")
        self.assertIn('"</br>', events[-1]["message"])
        shown = "".join(event.get("text", "") for event in events)
        self.assertTrue(shown.startswith("I'll start by reading the Provider Hub implementation.\n\n\n</br>"))
        self.assertLess(shown.count("</br>"), 10)

    def test_ordinary_long_replies_are_not_runaway(self):
        prose = "".join(f"Line {index}: the ordering differs in segment {index * 7 % 13}.\n" for index in range(400))
        table = "| a | b |\n|---|---|\n" + "".join(f"| {index} | {index * index} |\n" for index in range(300))
        self.assertFalse(vibe._runaway(prose[-vibe._RUNAWAY_SPAN:]))
        self.assertFalse(vibe._runaway(table[-vibe._RUNAWAY_SPAN:]))
        self.assertTrue(vibe._runaway("</br>\n" * 400))
        self.assertTrue(vibe._runaway("\n" * 3000))

    def test_catalogue_uses_the_selected_profiles_native_models(self):
        (self.home / "config.toml").write_text('[[models]]\nname = "api-only"\nprovider = "mistral"\n')
        (self.home / ".env").write_text('MISTRAL_API_KEY="vibe-fixture"\nVIBE_MODELS="custom"\n')
        rows, warnings = vibe.catalogue()
        self.assertEqual(warnings, [])
        self.assertEqual([row["id"] for row in rows], ["mistral-large-4-0", "mistral-medium-3.5"])
        self.assertEqual(rows[1]["aliases"], ["mistral-vibe-cli-latest"])
        self.assertIn("clientInfo", self.session.requests[0][1])
        self.assertEqual(self.session.requests[1][1]["mcpServers"], [])
        self.assertEqual(self.session.dotenv, 'MISTRAL_API_KEY="vibe-fixture"\n')
        self.assertEqual([(row["name"], row["provider"]) for row in self.session.config["models"]], [
            ("mistral-5-flash", "mistral"), ("mistral-5-nano", "mistral"),
            ("zai-glm-5-3-flash", "mistral"), ("deepseek-v4-1-flash-1017", "mistral"),
        ])
        nano = self.session.config["models"][1]
        self.assertEqual((nano["thinking_levels"], nano["supports_images"], nano["max_context_length"]),
                         (["low", "high", "max"], True, 1048576))
        self.assertNotIn("thinking_levels", self.session.config["models"][2])
        self.assertEqual(self.session.env["VIBE_DISABLED_TOOLS"], '["*"]')
        for var in ("MISTRAL_API_KEY", "MISTRAL_TOKEN", "VIBE_MODELS"):
            self.assertNotIn(var, self.session.env)
        self.assertTrue(self.session.closed)
        self.assertFalse(self.session.profile.exists())

    def test_turn_verifies_model_and_streams_through_acp(self):
        events = list(vibe.run_turn({"model": "mistral-medium-3.5", "effort": "none",
                                     "messages": [{"role": "user", "content": "Hello"}]}))
        self.assertEqual(self.session.requests[2:], [
            ("session/set_config_option", {"sessionId": "vibe-session", "configId": "model", "value": "mistral-medium-3.5"}),
            ("session/set_config_option", {"sessionId": "vibe-session", "configId": "thinking", "value": "off"}),
        ])
        self.assertEqual(self.session.sent[0]["method"], "session/prompt")
        self.assertIn("Hello", self.session.sent[0]["params"]["prompt"][0]["text"])
        self.assertEqual(self.session.sent[1]["result"], {"outcome": {"outcome": "cancelled"}})
        self.assertEqual(events, [
            {"type": "thinking_delta", "text": "thinking"},
            {"type": "text_delta", "text": "hello"},
            {"type": "usage", "usage": {"input_tokens": 18, "output_tokens": 4, "cache_read_input_tokens": 12}},
            {"type": "message_stop", "stop_reason": "end_turn"},
        ])

    def test_acp_reports_what_each_step_used_from_vibes_running_totals(self):
        def counted(prompt, completion, cached, used):
            return update({"sessionUpdate": "usage_update", "used": used, "size": 1048576, "_meta": {
                "promptTokens": prompt, "completionTokens": completion, "cachedTokens": cached}})

        state = vibe._PromptState(None, session_id="vibe-session", prompt_id=100)
        plan = {"toolset": None, "chat": True}

        def step(*lines):
            fake = LiveFake()
            fake.lines.extend([*lines, {"id": 100, "result": {"stopReason": "end_turn"}}])
            events = vibe._read_prompt(fake, "vibe-session", 100, plan, vibe.time.monotonic() + 5, state=state)
            return next(event["usage"] for event in events if event["type"] == "usage")

        self.assertEqual(step(counted(1000, 30, 0, 1030), counted(2100, 50, 900, 1150)),
                         {"input_tokens": 1200, "output_tokens": 50, "cache_read_input_tokens": 900, "context_tokens": 1150})
        self.assertEqual(step(counted(3300, 60, 2000, 1210)),
                         {"input_tokens": 100, "output_tokens": 10, "cache_read_input_tokens": 1100, "context_tokens": 1210})
        self.assertEqual(step(), {"input_tokens": 0, "output_tokens": 0})

    def test_acp_failures_keep_mistrals_reason(self):
        budget = {"usagePercentage": 100, "resetAt": "2027-01-01T00:00:00Z"}
        reset = " \u00b7 resets Jan 1, 2027 at 12:00 AM (UTC)."
        for error, words, code in (
                ({"code": -32000, "message": "Missing API key"}, "requires sign-in", "authentication_error"),
                ({"code": -32603, "message": "Vibe budget exhausted."}, "Vibe budget exhausted" + reset, None),
                ({"code": -31001, "message": "You're out of Vibe allowance. It resets on January 1, 2027.",
                  "data": {"reason": "usage_limit", "resetAt": budget["resetAt"]}}, "You're out of Vibe allowance" + reset, None),
                ({"code": -32603, "message": "Please resolve your last payment failure to restore access."},
                 "this login was refused. Please resolve", "permission_error"),
                ({"code": -31001, "message": "Rate limit exceeded for mistral (model: x)."}, "Rate limit exceeded", None),
                ({"code": -31004, "message": "too long"}, "longer than this Mistral model", "context_length_exceeded"),
                ({"code": -32603, "message": "stream broke"}, "could not be finished: stream broke", None)):
            with self.subTest(words=words), self.assertRaises(vibe.VibeError) as caught:
                vibe._result({"error": error}, budget=lambda: budget)
            self.assertIn(words, str(caught.exception))
            self.assertEqual(caught.exception.code, code)

    def test_unavailable_model_stops_before_prompt(self):
        events = list(vibe.run_turn({"model": "api-only", "messages": []}))
        self.assertEqual(events[0]["type"], "error")
        self.assertIn("no longer offers", events[0]["message"])
        self.assertEqual(self.session.sent, [])


class LiveFake:
    """A vibe-acp child that replays queued lines, one leg at a time."""

    def __init__(self):
        self.lines = []
        self.held = []  # released when the host's results reach the waiting calls
        self.sent = []
        self._ids = itertools.count(100)
        self._eof = False
        self.returncode = None
        self.process = None

    def events(self, *, timeout):
        while self.lines:
            yield self.lines.pop(0)

    def send(self, data):
        self.sent.append(json.loads(data))

    def notify(self, method, params):
        pass

    def close(self):
        self.returncode = 0


class LiveTurnTests(unittest.TestCase):
    def test_host_result_and_follow_up_reuse_one_vibe_process(self):
        from cli_host_bridge import HostCallBridge
        from cli_routes import _messages_for_cli, relay_cli_turn, run_turn
        from host_tools_mcp import exchange
        from threading import Thread

        with tempfile.TemporaryDirectory(prefix="phv-test-", dir="/tmp") as workspace:
            fake = LiveFake()
            bridge = HostCallBridge(workspace, lambda served: served)
            self.addCleanup(bridge.close)
            state = vibe._PromptState(None, session_id="vibe-session", prompt_id=100)
            state.next_leg = lambda: (fake.lines.extend(fake.held), fake.held.clear())
            live = vibe.cli_live_session.LiveSession(fake, workspace, bridge, state, interrupt=lambda session: None)
            pool = vibe.SessionPool(vibe.cli_live_session.dispose, label="test Vibe")
            try:
                fake.lines.extend([
                    chunk("Reading it."),
                    native("mcp_host.read_file", {"path": "a.txt"}),
                    {"id": 0, "method": "session/request_permission", "params": {
                        "sessionId": "vibe-session", "toolCall": {"toolCallId": "effect-1"},
                        "options": [{"optionId": "allow_once", "kind": "allow_once"},
                                    {"optionId": "reject_once", "kind": "reject_once"}]}},
                ])
                replies = []
                forwarded = {"params": {"name": "read_file", "arguments": {"path": "a.txt"}}}
                worker = Thread(target=lambda: replies.append(exchange(forwarded, bridge.endpoint)), daemon=True)
                worker.start()
                history = [{"role": "user", "content": "Read a.txt"}]

                def round_trip():
                    messages, _ = _messages_for_cli(history, None)
                    request = {"model": "mistral-large-4-0", "tools": HOST_TOOLS, "messages": messages,
                               "history": history, "conversation": "chat:seat"}
                    output = []
                    turn = run_turn("mistral", request, parse_tool_calls=True, timeout=3)
                    return relay_cli_turn(turn, output.append, model="mistral-large-4-0"), output, turn.timing

                with patch.object(vibe, "_POOL", pool), patch.object(vibe, "_spawn_live", return_value=live) as spawn:
                    result, events, timing = round_trip()
                    self.assertEqual(result["stop_reason"], "tool_use")
                    self.assertTrue(timing.delivered)
                    self.assertEqual(fake.sent[0]["result"]["outcome"], {"outcome": "selected", "optionId": "allow_once"})
                    blocks = [e["content_block"] for e in events if e["type"] == "content_block_start"]
                    self.assertEqual((blocks[-1]["id"], blocks[-1]["name"]), ("effect-1", "read_file"))
                    self.assertFalse(replies)
                    history.extend([{"role": "assistant", "content": [{"type": "tool_use", "id": "effect-1",
                                     "name": "read_file", "input": {"path": "a.txt"}}]},
                                    {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "effect-1",
                                     "content": "alpha"}]}])
                    fake.sent.clear()
                    fake.held.extend([chunk("It says alpha."), {"id": 100, "result": {"stopReason": "end_turn"}}])
                    result, _, timing = round_trip()
                    worker.join(1)
                    self.assertEqual(replies, [{"content": [{"type": "text", "text": "alpha"}], "isError": False}])
                    self.assertEqual(result["stop_reason"], "end_turn")
                    self.assertEqual(timing.values["continuation_kind"], "tool_result")
                    self.assertFalse(fake.sent)
                    history.extend([{"role": "assistant", "content": "It says alpha."},
                                    {"role": "user", "content": "Say it again"}])
                    fake._ids = itertools.count(101)
                    fake.lines.extend([chunk("alpha"), {"id": 101, "result": {"stopReason": "end_turn"}}])
                    result, _, timing = round_trip()
                    self.assertEqual(result["stop_reason"], "end_turn")
                    self.assertEqual(timing.values["continuation_kind"], "native_session")
                    self.assertEqual(fake.sent[0]["params"], {
                        "sessionId": "vibe-session", "prompt": [{"type": "text", "text": "Say it again"}]})
                    spawn.assert_called_once()
            finally:
                pool.close()


class SteeredTurnTests(unittest.TestCase):
    """User text behind a waiting call's result redirects the same Vibe process."""

    HANDOFF = [{"role": "assistant", "content": [{"type": "text", "text": "Reading it."},
                                                 {"type": "tool_use", "id": "effect-1", "name": "read_file",
                                                  "input": {"path": "a.txt"}}]},
               {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "effect-1", "content": "alpha"}]}]

    def lease(self, history):
        blocks = vibe.history_blocks(history)
        return SimpleNamespace(pending={"calls": {"effect-1": {"type": "tool_call", "id": "effect-1",
                                                               "name": "read_file", "input": {"path": "a.txt"}}},
                                        "prefix": vibe.digest(blocks), "prefix_count": len(blocks)})

    def test_results_alone_still_resume_the_waiting_call(self):
        start = [{"role": "user", "content": "Read a.txt"}]
        delta = vibe._delta(self.lease(start), start + self.HANDOFF)
        self.assertEqual(delta, {"effect-1": {"content": [{"type": "text", "text": "alpha"}], "isError": False}})

    def test_user_text_after_the_results_becomes_a_redirect(self):
        start = [{"role": "user", "content": "Read a.txt"}]
        steer = {"role": "user", "content": [{"type": "text", "text": "[User instruction · source x]"},
                                             {"type": "text", "text": "Now read b.txt"}]}
        delta = vibe._delta(self.lease(start), start + self.HANDOFF + [steer])
        self.assertIsInstance(delta, list)
        self.assertEqual([m["content"][0]["type"] for m in delta], ["tool_result", "text", "text"])

    def test_changed_history_images_or_missing_results_still_replay(self):
        start = [{"role": "user", "content": "Read a.txt"}]
        lease = self.lease(start)
        text = {"role": "user", "content": "Now read b.txt"}
        image = {"role": "user", "content": [{"type": "image", "source": {
            "type": "base64", "media_type": "image/png", "data": "AAAA"}}]}
        for history in ([{"role": "user", "content": "Other"}, *self.HANDOFF, text],
                        [*start, self.HANDOFF[0], text],
                        [*start, *self.HANDOFF, image],
                        [*start, *self.HANDOFF]):
            with self.subTest(history=history[-1]["content"]):
                delta = vibe._steered(lease, history)
                self.assertIsNone(delta)

    def test_a_redirect_cancels_the_prompt_and_prompts_the_same_process(self):
        self.redirect(steer=True)

    def test_a_prompt_that_moved_on_takes_the_results_in_the_same_process(self):
        # vibe-acp cancels a run_typescript program after 60 s; a teammate's
        # long command ahead in the workspace's tool gate is enough.
        self.redirect(steer=False)

    def redirect(self, *, steer):
        from cli_host_bridge import HostCallBridge
        from cli_routes import _messages_for_cli, relay_cli_turn, run_turn
        from host_tools_mcp import exchange
        from threading import Thread

        with tempfile.TemporaryDirectory(prefix="phv-steer-", dir="/tmp") as workspace:
            fake = LiveFake()
            notified = []
            fake.notify = lambda method, params: (notified.append(method), fake.lines.append(
                {"id": 100, "result": {"stopReason": "cancelled"}}))
            bridge = HostCallBridge(workspace, lambda served: served)
            self.addCleanup(bridge.close)
            state = vibe._PromptState(None, session_id="vibe-session", prompt_id=100)
            live = vibe.cli_live_session.LiveSession(fake, workspace, bridge, state, interrupt=lambda session: None)
            pool = vibe.SessionPool(vibe.cli_live_session.dispose, label="test Vibe")
            try:
                fake.lines.extend([chunk("Reading it."), native("mcp_host.read_file", {"path": "a.txt"})])
                replies = []
                forwarded = {"params": {"name": "read_file", "arguments": {"path": "a.txt"}}}
                worker = Thread(target=lambda: replies.append(exchange(forwarded, bridge.endpoint)), daemon=True)
                worker.start()
                history = [{"role": "user", "content": "Read a.txt"}]

                def round_trip():
                    messages, _ = _messages_for_cli(history, None)
                    request = {"model": "mistral-large-4-0", "tools": HOST_TOOLS, "messages": messages,
                               "history": history, "conversation": "chat:seat"}
                    turn = run_turn("mistral", request, parse_tool_calls=True, timeout=5)
                    return relay_cli_turn(turn, [].append, model="mistral-large-4-0"), turn.timing

                with patch.object(vibe, "_POOL", pool), patch.object(vibe, "_spawn_live", return_value=live) as spawn:
                    result, _ = round_trip()
                    self.assertEqual(result["stop_reason"], "tool_use")
                    history.extend(self.HANDOFF)
                    if steer:
                        history.append({"role": "user", "content": [
                            {"type": "text", "text": "Begin your next Team contribution on the latest user request."}]})
                    else:
                        fake.lines.append(update({"sessionUpdate": "tool_call_update", "toolCallId": "effect-1",
                                                  "status": "failed", "rawOutput": {"error": {"code": "tool_timeout"}}}))
                    fake.sent.clear()
                    fake._ids = itertools.count(101)
                    fake.held.extend([chunk("On it."), {"id": 101, "result": {"stopReason": "end_turn"}}])
                    state.next_leg = lambda: None
                    original = fake.send

                    def send(data):
                        original(data)
                        if json.loads(data).get("method") == "session/prompt":
                            fake.lines.extend(fake.held)
                            fake.held.clear()
                    fake.send = send
                    result, timing = round_trip()
                    worker.join(1)
                    self.assertEqual(result["stop_reason"], "end_turn")
                    self.assertEqual(notified, ["session/cancel"])
                    self.assertEqual(timing.values["continuation_kind"], "steer")
                    self.assertEqual(timing.values.get("vibe_live_redirects"), None if steer else 1)
                    self.assertTrue(replies[0]["isError"])
                    prompt = fake.sent[-1]
                    self.assertEqual(prompt["method"], "session/prompt")
                    text = prompt["params"]["prompt"][0]["text"]
                    self.assertIn("alpha", text)
                    if steer:
                        self.assertLess(text.index("alpha"), text.index("Begin your next Team contribution"))
                    spawn.assert_called_once()
            finally:
                pool.close()


class MovedOnTests(unittest.TestCase):
    def live(self, lines):
        fake = LiveFake()
        fake.lines.extend(lines)
        return SimpleNamespace(session=fake, state=SimpleNamespace(session_id="vibe-session"))

    def test_quiet_updates_leave_the_waiting_prompt_resumable(self):
        quiet = [update({"sessionUpdate": "usage_update", "used": 1}),
                 {"method": "session/update", "params": {"sessionId": "other", "update": {
                     "sessionUpdate": "agent_message_chunk", "content": {"text": "x"}}}}]
        self.assertFalse(vibe._moved_on(self.live(quiet)))

    def test_a_program_timeout_or_new_output_means_replay(self):
        # vibe-acp 3.1.4 cancels a run_typescript program after 60 s and the
        # model carries on, while the host still runs the call.
        timed_out = update({"sessionUpdate": "tool_call_update", "toolCallId": "effect-1", "status": "failed",
                            "rawOutput": {"error": {"code": "tool_timeout"}}})
        for lines in ([timed_out], [chunk("The first attempt timed out; let me retry.")],
                      [native("mcp_host.read_file", {"path": "a.txt"})],
                      [{"id": 3, "result": {"stopReason": "end_turn"}}]):
            with self.subTest(first=lines[0]):
                self.assertTrue(vibe._moved_on(self.live(lines)))


class MultiCallStepTests(unittest.TestCase):
    def test_a_step_hands_over_the_calls_that_arrived_and_queues_the_rest(self):
        # Same rule as the Devin route: a CLI that runs a step's calls one at a
        # time never sends the second before the first is answered.
        from cli_host_bridge import HostCallBridge
        from host_tools_mcp import exchange
        from threading import Thread

        with tempfile.TemporaryDirectory(prefix="phv-multi-", dir="/tmp") as workspace:
            bridge = HostCallBridge(workspace, lambda served: served)
            self.addCleanup(bridge.close)
            fake = LiveFake()
            first = update({"sessionUpdate": "tool_call", "toolCallId": "A", "rawInput": {"path": "a.txt"},
                            "_meta": {"tool_name": "mcp_host.read_file"}})
            second = update({"sessionUpdate": "tool_call", "toolCallId": "B", "rawInput": {"path": "b.txt"},
                             "_meta": {"tool_name": "mcp_host.read_file"}})
            fake.lines.extend([first, second])
            forwarded = {"params": {"name": "read_file", "arguments": {"path": "a.txt"}}}
            Thread(target=lambda: exchange(forwarded, bridge.endpoint), daemon=True).start()
            toolset = vibe.HostToolset(HOST_TOOLS, prefix=vibe._HOST_PREFIX, pattern=vibe._SERVED_NAME)
            state = vibe._PromptState(None, session_id="vibe-session", prompt_id=100)
            held = []
            events = list(vibe._read_prompt(fake, "vibe-session", 100, {"toolset": toolset}, vibe.time.monotonic() + 5,
                                            bridge=bridge, hold=held.append, state=state))
            self.assertEqual([(e["type"], e.get("id")) for e in events], [("tool_call", "A"), ("message_stop", None)])
            self.assertEqual(list(held[0]), ["A"])
            self.assertEqual(list(state.queued), ["B"])
            bridge.deliver("A", {"content": [], "isError": False})


class RetryWatchTests(unittest.TestCase):
    def test_vibe_log_retries_become_status_events_once_each(self):
        with tempfile.TemporaryDirectory() as root:
            logs = Path(root) / ".vibe" / "logs"
            logs.mkdir(parents=True)
            log = logs / "vibe.log"
            watch = vibe._RetryWatch(root)
            self.assertEqual(watch.poll(), [])
            line = ("2026-12-09T01:19:26.067710+00:00 40073 17683 WARNING Retrying model completion (attempt {n}, "
                    "delay 1.42s): IncompleteProviderStream('Model stream ended with the error finish reason.')\n")
            log.write_text("INFO unrelated\n" + line.format(n=1) + line.format(n=2)[:40])
            self.assertEqual(watch.poll(), ["The Mistral API stream failed (IncompleteProviderStream); "
                                            "Vibe is retrying, attempt 1."])
            with log.open("a") as stream:
                stream.write(line.format(n=2)[40:])
            self.assertEqual(watch.poll(), ["The Mistral API stream failed (IncompleteProviderStream); "
                                            "Vibe is retrying, attempt 2."])
            self.assertEqual(watch.poll(), [])

    def test_only_chat_requests_get_a_watch(self):
        fake = LiveFake()
        fake.lines.append({"id": 100, "result": {"stopReason": "end_turn"}})

        class Watch:
            def poll(self):
                return ["The Mistral API stream failed (X); Vibe is retrying, attempt 1."]
        events = list(vibe._read_prompt(fake, "vibe-session", 100, {"toolset": None}, vibe.time.monotonic() + 2,
                                        watch=Watch()))
        self.assertEqual(events[-1], {"type": "message_stop", "stop_reason": "end_turn"})
