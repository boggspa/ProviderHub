"""Persistent Responses through the live Chat gateway and a local OpenAI fixture."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch
import uuid

from bridge_core import BridgeError, atomic_json, default_settings
from chat_runtime import GatewayClient
from codex_cli_agent import has_persistent_effort
from gateway import Runtime, Server
from hub_config import connection_signature
from openai_persistent import BackgroundResponse


MODEL = "gpt-6.3-astra"
ROUTE = "codex/" + MODEL
CALL = {"type": "function_call", "call_id": "call_1", "name": "verify", "arguments": "{}"}
RESULT = {"type": "function_call_output", "call_id": "call_1", "output": "Passed"}


class OpenAI(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, body):
        raw = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        if self.path.endswith("/cancel"):
            self.server.requests.append(("cancel", self.path))
            self.reply({"id": "resp_tool", "status": "cancelled"})
            return
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append(("create", request))
        self.reply({"id": "resp_final" if request.get("previous_response_id") else "resp_tool", "status": "queued"})

    def do_GET(self):
        self.server.requests.append(("retrieve", self.path))
        if self.path.endswith("resp_tool"):
            self.reply({"id": "resp_tool", "status": "completed", "output": [
                {"type": "reasoning_deadline", "deadline": "2099-01-01T00:00:00Z"},
                {"type": "clock_call", "call_id": "clock_1"}, CALL]})
        else:
            self.reply({"id": "resp_final", "status": "completed", "output": [
                {"type": "message", "phase": "final_answer", "content": [{"type": "output_text", "text": "Verified."}]}]})


class PersistentTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def start(self, server):
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def test_gateway_creates_polls_reconnects_and_continues(self):
        upstream = self.start(ThreadingHTTPServer(("127.0.0.1", 0), OpenAI))
        upstream.requests = []
        settings = default_settings()
        connection = settings["providers"]["codex"]
        connection["credential_mode"] = "keychain"
        atomic_json(self.root / "catalogues" / "codex.json", {"provider_id": "codex",
                    "connection_signature": connection_signature("codex", connection), "models": [
                        {"id": MODEL, "context": 1_050_000, "reasoning": True, "tools": True,
                         "effort_modes": ["low", "medium", "high"], "source": "provider_api"}]})
        atomic_json(self.root / "settings.json", settings)
        runtime = Runtime(self.root, upstream_url=f"http://127.0.0.1:{upstream.server_port}", key="test-api-key")
        gateway = self.start(Server(runtime, 0))
        settings["port"] = gateway.server_port
        atomic_json(self.root / "settings.json", settings)
        client = GatewayClient(self.root)
        choice = next(row for row in client.catalogue() if row["route"] == ROUTE)
        self.assertIn("persistent", choice["efforts"])
        first_round = uuid.uuid4().hex
        payload = {"model": ROUTE, "max_tokens": 4096, "system": "Verify outcomes.",
                   "output_config": {"effort": "persistent"}, "_provider_hub_account": choice["account"],
                   "_provider_hub_connection": choice["scope"], "_provider_hub_surface": "chat",
                   "_provider_hub_conversation": "chat-test", "_provider_hub_persistent_round": first_round,
                   "messages": [{"role": "user", "content": "Check this."}],
                   "tools": [{"name": "verify", "input_schema": {"type": "object", "properties": {}}}]}
        run = BackgroundResponse.run
        with patch.object(BackgroundResponse, "run", lambda job, request, emit, gone: run(job, request, emit, gone, poll_interval=0)):
            first = client.stream(payload, threading.Event(), lambda *_args, **_kwargs: None)
            recovered = GatewayClient(self.root).stream(payload, threading.Event(), lambda *_args, **_kwargs: None)
            self.assertEqual(first["content"], recovered["content"])
            self.assertEqual(first["content"][0]["id"], "call_1")
            followup = {**payload, "_provider_hub_persistent_round": uuid.uuid4().hex,
                        "_provider_hub_persistent_previous": first_round, "messages": [*payload["messages"],
                        {"role": "assistant", "content": first["content"]},
                        {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "call_1", "content": "Passed"}]}]}
            reply = client.stream(followup, threading.Event(), lambda *_args, **_kwargs: None)
        self.assertEqual(reply["content"], [{"type": "text", "text": "Verified."}])
        self.assertEqual([method for method, _ in upstream.requests], ["create", "retrieve", "retrieve", "create", "retrieve"])
        initial, continued = [body for method, body in upstream.requests if method == "create"]
        self.assertEqual(continued["input"], [RESULT])
        self.assertEqual(continued["previous_response_id"], "resp_tool")
        for body in (initial, continued):
            self.assertTrue(body["store"] and body["background"])
            self.assertEqual(body["tools"][-1], {"type": "clock"})
            self.assertEqual(body["reasoning"]["experimental"]["persistent"], {"deadline": "24h"})
            self.assertNotIn("effort", body["reasoning"])
        self.assertEqual(initial["instructions"], continued["instructions"])
        self.assertEqual(runtime.completed, 2)

    def test_cancel_while_create_is_in_flight(self):
        job = BackgroundResponse(self.root, {"input": []}, uuid.uuid4().hex, None, [ROUTE, "scope", "chat"])
        requested = []

        def request(method, path, body=None):
            requested.append((method, path))
            if not path:
                job.cancel(request)
                return {"id": "resp_tool", "status": "queued"}
            return {"id": "resp_tool", "status": "cancelled"}

        with self.assertRaises(InterruptedError):
            job.run(request, self.fail, threading.Event())
        self.assertEqual(requested, [("POST", ""), ("POST", "/resp_tool/cancel")])
        with self.assertRaises(InterruptedError):
            job.run(self.fail, self.fail, threading.Event())

    def test_ambiguous_create_is_never_submitted_again(self):
        job = BackgroundResponse(self.root, {"input": []}, uuid.uuid4().hex, None, [ROUTE, "scope", "chat"])

        def disconnected_create(*_):
            raise ConnectionResetError()

        with self.assertRaises(ConnectionResetError):
            job.run(disconnected_create, self.fail, threading.Event())
        with self.assertRaisesRegex(BridgeError, "before OpenAI returned a response ID"):
            job.run(self.fail, self.fail, threading.Event())

    def test_codex_persistent_requires_the_selected_accounts_visible_card(self):
        enabled = self.root / "enabled"
        disabled = self.root / "disabled"
        card = {"slug": MODEL, "visibility": "list", "supported_reasoning_levels": [{"effort": "persistent"}]}
        atomic_json(enabled / "models_cache.json", {"models": [card]})
        atomic_json(disabled / "models_cache.json", {"models": [{**card, "visibility": "hide"}]})
        self.assertTrue(has_persistent_effort(MODEL, enabled))
        self.assertFalse(has_persistent_effort(MODEL, disabled))
        self.assertFalse(has_persistent_effort("gpt-6.2-astra", enabled))


if __name__ == "__main__":
    unittest.main()
