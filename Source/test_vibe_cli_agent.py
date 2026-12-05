import itertools
import json
import os
from pathlib import Path
import tempfile
import tomllib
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
    def __init__(self, argv, *, cwd, env, **_kwargs):
        self.argv = argv
        self.cwd = Path(cwd)
        self.env = env
        self.profile = Path(env["VIBE_HOME"])
        self.config = tomllib.loads((self.profile / "config.toml").read_text())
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
            ("zai-glm-5-3-flash", "mistral"), ("deepseek-v4-1-flash-1017", "mistral"),
        ])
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

    def test_unavailable_model_stops_before_prompt(self):
        events = list(vibe.run_turn({"model": "api-only", "messages": []}))
        self.assertEqual(events[0]["type"], "error")
        self.assertIn("no longer offers", events[0]["message"])
        self.assertEqual(self.session.sent, [])
