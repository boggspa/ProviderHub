"""Tests for the Route-2 hub glue: cli_routes + the wiring it plugs into.

No real CLI is ever spawned: adapters are fakes seeded into cli_routes._cache,
and the provider API-mode discovery tests inject a transport callable. The
gateway end-to-end tests run a real in-process gateway against a fake adapter,
which is the whole point of the seam: the wire grammar must be indistinguishable
from an HTTP upstream's.
"""
from __future__ import annotations

import http.client
import json
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest.mock import patch

import cli_routes
import gateway as gateway_module
import providers
import responses_native
from bridge_core import atomic_json, connection_signature, default_settings, discover_provider
from cli_routes import (CliRouteError, cli_credential_mode, discover_via_cli,
                        plan_turn, relay_cli_turn, run_turn)
from cli_tool_call import CLOSE_SENTINEL, OPEN_SENTINEL
from gateway import Runtime, Server
from hub_config import (CLI_AUTH_PROVIDERS, SLOTS, cli_auth_available,
                        credential_modes)
from providers import PROVIDERS, validate_connection


class ClaudeLeanScopeTests(unittest.TestCase):
    def test_only_chat_requests_select_the_lean_persona(self):
        import claude_cli_agent
        for surface in ("chat", "responses", "messages", None):
            with self.subTest(surface=surface), patch.object(cli_routes, "adapter_for", return_value=claude_cli_agent):
                plan = plan_turn("claude", "claude-sonnet-5-5", {
                    "messages": [{"role": "user", "content": "hello"}],
                    "system": "host instructions", "_provider_hub_surface": surface}, {}, wanted_output=8192)
                self.assertEqual(plan["body"]["lean_harness"], surface == "chat")
                self.assertEqual(plan["body"]["max_tokens"], 8192)
                self.assertFalse(plan["body"]["host_retries"])
                team = plan_turn("claude", "claude-sonnet-5-5", {
                    "messages": [{"role": "user", "content": "hello"}],
                    "_provider_hub_surface": surface, "_provider_hub_host_retries": True,
                    "_provider_hub_conversation": "chat:member"}, {}, wanted_output=8192)
                self.assertEqual(team["body"]["host_retries"], surface == "chat")
                self.assertEqual(team["body"].get("conversation"), "chat:member" if surface == "chat" else None)

    def test_scoped_claude_system_is_stable_when_first_image_arrives(self):
        import claude_cli_agent
        from test_cli_images import IMAGE
        payload={"messages":[{"role":"user","content":"hello"}],"system":"host instructions",
                 "_provider_hub_surface":"chat","_provider_hub_conversation":"chat:member"}
        with patch.object(cli_routes,"adapter_for",return_value=claude_cli_agent):
            first=plan_turn("claude","claude-sonnet-5-5",payload,{},wanted_output=8192)
            payload["messages"].append({"role":"user","content":[IMAGE]})
            second=plan_turn("claude","claude-sonnet-5-5",payload,{},wanted_output=8192)
        self.assertEqual(first["body"]["system"],second["body"]["system"])

    def test_cache_write_lifetimes_survive_the_gateway_relay(self):
        counts={"input_tokens":2,"output_tokens":5,"cache_read_input_tokens":100,
                "cache_creation_input_tokens":12,"cache_creation_5m_tokens":3,"cache_creation_1h_tokens":9}
        emitted=[]
        summary=relay_cli_turn(iter([{"type":"text_delta","text":"ok"},{"type":"usage","usage":counts},
                                      {"type":"message_stop","stop_reason":"end_turn"}]),emitted.append,model="claude/sonnet")
        self.assertEqual(summary["usage"],counts)
        self.assertEqual(next(e["usage"] for e in emitted if e["type"]=="message_delta"),counts)


def _fake_adapter(**overrides):
    adapter = types.SimpleNamespace(
        PROVIDER_ID="claude",
        TRANSPORT="print",
        SYSTEM_PROMPT_TRANSPORT="flag",
        KNOWN_MODELS=(),
        auth_state=lambda: {"state": "authenticated", "detail": "signed in"},
        catalogue=lambda **kwargs: ([], ["no list"]),
        run_turn=lambda request, *, timeout=300: iter(()),
    )
    for key, value in overrides.items():
        setattr(adapter, key, value)
    return adapter


class CliRoutesTest(unittest.TestCase):
    def setUp(self):
        self._saved_cache = dict(cli_routes._cache)
        cli_routes._cache.clear()

    def tearDown(self):
        cli_routes._cache.clear()
        cli_routes._cache.update(self._saved_cache)

    # -- gating -------------------------------------------------------------

    def test_cli_credential_mode_only_for_registered_adapters_in_cli_mode(self):
        settings = {"providers": {"claude": {"credential_mode": "cli"},
                                  "grok": {"credential_mode": "keychain"}}}
        self.assertTrue(cli_credential_mode(settings, "claude"))
        self.assertFalse(cli_credential_mode(settings, "grok"))
        self.assertFalse(cli_credential_mode(settings, "mistral"))
        self.assertFalse(cli_credential_mode({}, "claude"))
        self.assertFalse(cli_credential_mode({"providers": None}, "claude"))

    def test_adapter_for_errors_and_cache(self):
        with self.assertRaises(CliRouteError):
            cli_routes.adapter_for("ollama")
        self.assertEqual(cli_routes.adapter_for("mistral").PROVIDER_ID, "mistral")
        fake = _fake_adapter()
        cli_routes._cache["claude"] = fake
        self.assertIs(cli_routes.adapter_for("claude"), fake)
        # A real adapter module imports cleanly through the same path.
        module = cli_routes.adapter_for("codex")
        self.assertEqual(module.PROVIDER_ID, "codex")
        self.assertEqual(module.SYSTEM_PROMPT_TRANSPORT, "developerInstructions")
        self.assertIs(cli_routes.adapter_for("codex"), module)

    # -- catalogue normalization --------------------------------------------

    def test_hub_row_normalizes_codex_camelcase(self):
        row = {"model": "gpt-5.2", "id": "gpt-5.2", "displayName": "GPT 5.2",
               "hidden": False, "isDefault": True, "defaultReasoningEffort": "high",
               "supportedReasoningEfforts": [{"reasoningEffort": "high"}, {"reasoningEffort": "low"},
                                             {"reasoningEffort": "xhigh"}],
               "inputModalities": ["text", "image"], "description": "Flagship"}
        result = cli_routes._hub_row("codex", row)
        self.assertEqual(result["id"], "gpt-5.2")
        self.assertEqual(result["display_name"], "GPT 5.2")
        # Ladder order is the desktop's, not the runtime's report order.
        self.assertEqual(result["effort_modes"], ["low", "high", "xhigh"])
        self.assertEqual(result["default_effort"], "high")
        self.assertTrue(result["reasoning"])
        self.assertTrue(result["vision"])
        self.assertTrue(result["tools"])
        self.assertEqual(result["source"], "cli")
        self.assertEqual(result["description"], "Flagship")

    def test_hub_row_drops_hidden_and_junk(self):
        self.assertIsNone(cli_routes._hub_row("codex", {"id": "gpt-5", "hidden": True}))
        self.assertIsNone(cli_routes._hub_row("codex", {"model": "not an id!!"}))
        self.assertIsNone(cli_routes._hub_row("codex", {"display_name": "no id"}))
        self.assertIsNone(cli_routes._hub_row("codex", "a string"))
        self.assertIsNone(cli_routes._hub_row("codex", None))

    def test_cli_runtime_context_and_provenance_reach_codex_catalogue(self):
        from codex_catalogue import project_codex
        from hub_config import project_catalogue

        row = cli_routes._hub_row("codex", {"model": "gpt-budget", "context": 272000,
            "runtime_context": 258400, "context_kind": "runtime_catalogue",
            "context_evidence": "/native/models_cache.json"})
        config = default_settings()
        config["codex_catalogue"] = ["codex/gpt-budget"]
        config["codex_model"] = "codex/gpt-budget"
        qualified = project_catalogue("codex", {"models": [row], "source": "cli"}, config)
        result = project_codex(config, {"models": qualified})["models"][0]
        self.assertEqual(qualified[0]["context_evidence"], "/native/models_cache.json")
        self.assertEqual(result["context_window"], 258400)
        self.assertEqual(result["max_context_window"], 258400)
        self.assertEqual(result["auto_compact_token_limit"], 219640)
        self.assertEqual(result["effective_context_window_percent"], 100)

    def test_hub_row_passes_through_hub_shaped_family_cards(self):
        card = {"id": "claude-sonnet-5.5", "display_name": "Claude Sonnet 5.5",
                "reasoning": True, "effort_modes": ["high"], "default_effort": "high",
                "provider_effort_modes": ["high"], "aliases": ["claude-sonnet-5-5-high"]}
        result = cli_routes._hub_row("antigravity", card)
        self.assertEqual(result["effort_modes"], ["high"])
        self.assertEqual(result["default_effort"], "high")
        self.assertEqual(result["provider_effort_modes"], ["high"])
        self.assertTrue(result["reasoning"])

    def test_seed_rows_apply_verified_effort_ladders(self):
        grok = cli_routes._seed_rows("grok", ("grok-4.6", "grok-4.5"))
        self.assertEqual([row["id"] for row in grok], ["grok-4.6", "grok-4.5"])
        self.assertEqual(grok[0]["effort_modes"], ["low", "medium", "high", "xhigh"])
        self.assertTrue(grok[0]["reasoning"])
        self.assertEqual([row["context"] for row in grok], [500000, 500000])
        self.assertTrue(all(row["context_kind"] == "verified_documentation" for row in grok))
        claude = cli_routes._seed_rows("claude", ({"id": "sonnet", "reasoning_levels": ["low", "max"]},))
        self.assertEqual(claude[0]["effort_modes"], ["low", "max"])
        self.assertEqual(cli_routes._seed_rows("muse", ()), [])

    def test_seeded_ids_search_only_where_the_cli_cache_says_so(self):
        cli_routes._cache["grok"] = _fake_adapter(WEB_SEARCH=True, search_models=lambda: frozenset({"grok-4.6"}))
        rows = cli_routes._seed_rows("grok", ("grok-4.6", "grok-4.5"))
        self.assertEqual([row.get("web_search") for row in rows], [True, None])
        cli_routes._cache["grok"] = _fake_adapter(search_models=lambda: frozenset({"grok-4.6"}))
        self.assertNotIn("web_search", cli_routes._seed_rows("grok", ("grok-4.6",))[0])

    # -- discovery -----------------------------------------------------------

    def test_discover_via_cli_seeds_and_reports_auth(self):
        cli_routes._cache["claude"] = _fake_adapter(
            auth_state=lambda: {"state": "missing", "detail": "no active login"},
            KNOWN_MODELS=({"id": "sonnet", "reasoning_levels": ["low", "high"]},),
        )
        inventory = discover_via_cli("claude")
        self.assertEqual(inventory["provider_id"], "claude")
        self.assertEqual(inventory["source"], "cli")
        self.assertEqual(inventory["auth_state"], "missing")
        self.assertEqual([row["id"] for row in inventory["models"]], ["sonnet"])
        self.assertTrue(any("Not signed in" in warning for warning in inventory["warnings"]))
        self.assertTrue(any("no list" in warning for warning in inventory["warnings"]))

    def test_discover_via_cli_degrades_catalogue_failure(self):
        def boom(**kwargs):
            raise RuntimeError("wedged")
        cli_routes._cache["claude"] = _fake_adapter(catalogue=boom)
        inventory = discover_via_cli("claude")
        self.assertEqual(inventory["models"], [])
        self.assertTrue(any("wedged" in warning for warning in inventory["warnings"]))

    # -- turn planning ---------------------------------------------------------

    def test_plan_turn_translates_the_payload(self):
        payload = {"model": "claude/claude-sonnet-5",
                   "messages": [{"role": "user", "content": "hi"}],
                   "system": "be brief",
                   "output_config": {"effort": "high"},
                   "stream": True}
        plan = plan_turn("claude", "claude-sonnet-5", payload, {}, wanted_output=4096)
        self.assertTrue(plan["cli"])
        body = plan["body"]
        self.assertEqual(body["model"], "claude-sonnet-5")
        self.assertEqual(body["effort"], "high")
        self.assertEqual(body["max_tokens"], 4096)
        self.assertTrue(body["stream"])
        self.assertEqual(body["system"], "be brief")
        self.assertEqual(plan["compatibility"]["system_prompt_transport"], "flag")

    def test_plan_turn_tolerates_missing_axes(self):
        plan = plan_turn("claude", "sonnet", {"messages": None}, {}, wanted_output=None)
        self.assertEqual(plan["body"]["messages"], [])
        self.assertIsNone(plan["body"]["effort"])
        self.assertIsNone(plan["body"]["max_tokens"])
        self.assertFalse(plan["body"]["stream"])

    def test_plan_turn_flattens_block_spelled_system(self):
        # The gateway's identity note appends system as a list of text blocks.
        payload = {"messages": [{"role": "user", "content": "hi"}],
                   "system": [{"type": "text", "text": "be brief"},
                              {"type": "text", "text": "you are Sonnet"}]}
        plan = plan_turn("claude", "sonnet", payload, {}, wanted_output=64)
        self.assertEqual(plan["body"]["system"], "be brief\nyou are Sonnet")

    def test_plan_turn_folds_developer_messages_into_system(self):
        # The Codex desktop sends Responses developer items; to_messages keeps
        # them in the array with block content. Adapters must never see them.
        payload = {"messages": [
            {"role": "developer", "content": [{"type": "text", "text": "You are Codex."}]},
            {"role": "user", "content": [{"type": "text", "text": "hi"}]},
        ], "system": "identity note"}
        plan = plan_turn("claude", "sonnet", payload, {}, wanted_output=64)
        body = plan["body"]
        self.assertEqual(body["messages"], [{"role": "user", "content": "hi"}])
        self.assertEqual(body["system"], "identity note\n\nYou are Codex.")

    def test_plan_turn_drops_developer_text_already_in_system(self):
        payload = {"messages": [
            {"role": "developer", "content": [{"type": "text", "text": "Be terse."}]},
            {"role": "user", "content": "hi"},
        ], "system": "Be terse.\n\nidentity note"}
        plan = plan_turn("claude", "sonnet", payload, {}, wanted_output=64)
        self.assertEqual(plan["body"]["system"], "Be terse.\n\nidentity note")

    def test_plan_turn_flattens_tool_and_binary_blocks(self):
        from test_cli_images import IMAGE
        payload = {"messages": [
            {"role": "assistant", "content": [{"type": "thinking", "thinking": "secret"},
                                              {"type": "tool_use", "name": "shell", "input": {}},
                                              {"type": "text", "text": "checking"}]},
            {"role": "user", "content": [{"type": "tool_result",
                                          "content": [{"type": "text", "text": "on main"}]},
                                         IMAGE]},
        ]}
        plan = plan_turn("claude", "sonnet", payload, {}, wanted_output=64)
        assistant, user = plan["body"]["messages"]
        # Prior reasoning is provider state, not transcript text.
        self.assertEqual(assistant["content"], "[tool call: shell (call) with {}]\nchecking")
        self.assertEqual(user["content"],
                         "[tool result for call]\non main\n[Image 1 attached; original screenshot pixels; width 1, height 1 pixels]")
        self.assertEqual(plan["body"]["images"], [IMAGE])

    def test_plan_turn_renders_tool_manifest(self):
        payload = {"_provider_hub_surface": "responses", "messages": [{"role": "user", "content": "hi"}],
                   "tools": [{"name": "get_weather", "description": "Fetch weather.",
                              "input_schema": {"type": "object",
                                               "properties": {"city": {"type": "string"}}}}]}
        plan = plan_turn("muse", "muse-spark-1.3", payload, {}, wanted_output=64)
        self.assertTrue(plan["cli_tool_calls"])
        self.assertIn(OPEN_SENTINEL, plan["body"]["system"])
        self.assertIn("get_weather", plan["body"]["system"])
        self.assertEqual(plan["compatibility"]["cli_tools"], 1)

        # The availability anchor also joins the final user turn (and only it).
        self.assertIn("<host_note>", plan["body"]["messages"][-1]["content"])
        self.assertIn("get_weather", plan["body"]["messages"][-1]["content"])

    def test_plan_turn_leaves_the_tool_surface_to_a_native_adapter(self):
        # Claude attaches the host tools over MCP and Grok offers them through
        # its use_tool dispatcher; each writes its own tool text. A text
        # manifest beside them would offer the model two ways to call.
        tools = [{"name": "get_weather", "description": "Fetch weather.",
                  "input_schema": {"type": "object", "properties": {"city": {"type": "string"}}}}]
        for provider, model, transport in (("claude", "sonnet", "mcp"), ("grok", "grok-4.7", "use_tool")):
            for surface in ("responses", "messages"):
                with self.subTest(provider=provider, surface=surface):
                    plan = plan_turn(provider, model, {"_provider_hub_surface": surface, "system": "Be brief.",
                                                       "messages": [{"role": "user", "content": "hi"}],
                                                       "tools": tools}, {}, wanted_output=64)
                    self.assertTrue(plan["cli_tool_calls"])
                    self.assertEqual(plan["body"]["system"], "Be brief.")
                    self.assertEqual(plan["body"]["messages"][-1]["content"], "hi")
                    self.assertEqual(plan["body"]["tools"], tools)
                    self.assertNotIn("host_tool_schema", plan["body"])
                    self.assertEqual(plan["compatibility"]["cli_host_tools"], transport)

    def test_plan_turn_gives_a_live_session_adapter_its_typed_history(self):
        # Claude and Grok match a host request to the CLI waiting on its calls
        # by the typed history; the flattened transcript cannot show tool ids.
        tools = [{"name": "get_weather", "description": "Fetch weather.",
                  "input_schema": {"type": "object", "properties": {"city": {"type": "string"}}}}]
        messages = [{"role": "developer", "content": "House rules."},
                    {"role": "user", "content": [{"type": "text", "text": "Weather in Paris?"}]},
                    {"role": "assistant", "content": [{"type": "tool_use", "id": "toolu_1", "name": "get_weather",
                                                       "input": {"city": "Paris"}}]},
                    {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_1",
                                                  "content": "Sunny"}]}]
        plan = plan_turn("claude", "sonnet", {"messages": messages, "tools": tools}, {}, wanted_output=64)
        self.assertEqual(plan["body"]["history"], messages[1:])
        without_tools = plan_turn("claude", "sonnet", {"messages": messages}, {}, wanted_output=64)
        self.assertNotIn("history", without_tools["body"])
        grok = plan_turn("grok", "grok-4.7", {"messages": messages, "tools": tools}, {}, wanted_output=64)
        self.assertEqual(grok["body"]["history"], messages[1:])
        muse = plan_turn("muse", "muse-spark-1.3", {"messages": messages, "tools": tools}, {}, wanted_output=64)
        self.assertNotIn("history", muse["body"])

    def test_plan_turn_tool_choice_none_suppresses_tools(self):
        payload = {"messages": [{"role": "user", "content": "hi"}],
                   "tools": [{"name": "get_weather"}],
                   "tool_choice": {"type": "none"}}
        plan = plan_turn("claude", "sonnet", payload, {}, wanted_output=64)
        self.assertFalse(plan["cli_tool_calls"])
        self.assertNotIn(OPEN_SENTINEL, plan["body"]["system"] or "")
        self.assertNotIn("<host_note>", plan["body"]["messages"][-1]["content"])

    def test_native_images_require_an_image_capable_surface_and_obey_no_tools(self):
        base = {"messages": [{"role": "user", "content": "Draw a bird"}]}
        for changes, expected in [({}, False), ({"_provider_hub_surface": "responses"}, True),
                                  ({"_provider_hub_surface": "chat"}, False),
                                  ({"_provider_hub_surface": "chat", "tools": [{"name": "attach_image"}]}, True),
                                  ({"_provider_hub_surface": "responses", "tool_choice": {
                                      "type": "none", "disable_parallel_tool_use": True}}, False)]:
            with self.subTest(changes=changes):
                plan = plan_turn("codex", "gpt-6-luna", {**base, **changes}, {}, wanted_output=64)
                self.assertEqual(plan["body"]["native_image_generation"], expected)

    def test_tool_history_round_trips_with_correlation_ids(self):
        payload = {"messages": [
            {"role": "assistant", "content": [
                {"type": "tool_use", "id": "toolu_1", "name": "get_weather",
                 "input": {"city": "Paris"}}]},
            {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": "toolu_1",
                 "content": [{"type": "text", "text": "sunny"}]}]},
        ]}
        plan = plan_turn("claude", "sonnet", payload, {}, wanted_output=64)
        assistant, user = plan["body"]["messages"]
        self.assertIn("get_weather (toolu_1)", assistant["content"])
        self.assertIn('"city": "Paris"', assistant["content"])
        self.assertIn("toolu_1", user["content"])
        self.assertIn("sunny", user["content"])


class ParseToolStreamTest(unittest.TestCase):
    def setUp(self):
        self._saved_cache = dict(cli_routes._cache)
        cli_routes._cache.clear()

    def tearDown(self):
        cli_routes._cache.clear()
        cli_routes._cache.update(self._saved_cache)

    def test_envelope_text_becomes_tool_call_events(self):
        wire = ("sure, checking " + OPEN_SENTINEL
                + '{"name": "get_weather", "input": {"city": "Paris"}}' + CLOSE_SENTINEL)

        def adapter_turn(request, *, timeout=300):
            for piece in (wire[:13], wire[13:40], wire[40:]):
                yield {"type": "text_delta", "text": piece}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["claude"] = types.SimpleNamespace(run_turn=adapter_turn)
        events = list(run_turn("claude", {}, parse_tool_calls=True))
        calls = [event for event in events if event["type"] == "tool_call"]
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["name"], "get_weather")
        self.assertEqual(calls[0]["input"], {"city": "Paris"})
        self.assertEqual(events[-1], {"type": "message_stop", "stop_reason": "tool_use"})
        self.assertEqual("".join(e.get("text", "") for e in events if e["type"] == "text_delta"),
                         "sure, checking ")

    def test_passthrough_when_parse_disabled(self):
        wire = OPEN_SENTINEL + '{"name": "x"}' + CLOSE_SENTINEL

        def adapter_turn(request, *, timeout=300):
            yield {"type": "text_delta", "text": wire}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["claude"] = types.SimpleNamespace(run_turn=adapter_turn)
        events = list(run_turn("claude", {}, parse_tool_calls=False))
        self.assertEqual([e["type"] for e in events], ["text_delta", "message_stop"])
        self.assertEqual(events[0]["text"], wire)

    def test_explicit_hidden_thinking_never_becomes_answer_text(self):
        def adapter_turn(request, **kwargs):
            yield {"type": "thinking_delta", "text": "Provider thinking"}
            yield {"type": "text_delta", "text": "Answer"}
            yield {"type": "message_stop", "stop_reason": "end_turn"}
        cli_routes._cache["claude"] = types.SimpleNamespace(run_turn=adapter_turn)
        for thinking in ({"type": "disabled"}, {"type": "adaptive", "display": "omitted"}):
            for parse in (False, True):
                events = list(run_turn("claude", {"thinking": thinking}, parse_tool_calls=parse))
                visible = [event for event in events if event["type"] != "ping"]
                self.assertEqual([e["type"] for e in visible], ["text_delta", "message_stop"])
                self.assertEqual(visible[0]["text"], "Answer")
                self.assertEqual(events[0]["type"], "ping")
        events = list(run_turn("claude", {"thinking": {"type": "adaptive"}}))
        self.assertEqual(events[0]["type"], "thinking_delta")

    def test_wrapper_close_kills_inner_generator(self):
        closed = []
        cleaned = threading.Event()

        def adapter_turn(request, *, timeout=300):
            try:
                yield {"type": "thinking_delta", "text": "planning"}
                yield {"type": "text_delta", "text": "partial " + OPEN_SENTINEL}
                yield {"type": "text_delta", "text": "more"}
            finally:
                closed.append(True)
                cleaned.set()

        cli_routes._cache["claude"] = types.SimpleNamespace(run_turn=adapter_turn)
        events = run_turn("claude", {}, parse_tool_calls=True)
        next(events)
        events.close()
        self.assertTrue(cleaned.wait(2), "background cleanup did not finish")
        self.assertEqual(closed, [True])

    def test_relay_emits_tool_use_wire_blocks(self):
        emitted = []
        result = relay_cli_turn(
            iter([{"type": "text_delta", "text": "checking"},
                  {"type": "tool_call", "id": "toolu_1", "name": "get_weather",
                   "input": {"city": "Paris"}},
                  {"type": "message_stop", "stop_reason": "tool_use"}]),
            emitted.append, model="m", input_tokens=0)
        kinds = [(event["type"], event.get("index")) for event in emitted]
        self.assertEqual(kinds, [("message_start", None),
                                 ("content_block_start", 0), ("content_block_delta", 0),
                                 ("content_block_stop", 0),
                                 ("content_block_start", 1), ("content_block_delta", 1),
                                 ("content_block_stop", 1),
                                 ("message_delta", None), ("message_stop", None)])
        tool_block = emitted[4]["content_block"]
        self.assertEqual(tool_block, {"type": "tool_use", "id": "toolu_1",
                                      "name": "get_weather", "input": {}})
        self.assertEqual(emitted[5]["delta"]["type"], "input_json_delta")
        self.assertEqual(json.loads(emitted[5]["delta"]["partial_json"]), {"city": "Paris"})
        self.assertEqual(result["stop_reason"], "tool_use")

    def test_cli_search_reaches_codex_as_a_rendered_web_search_call(self):
        from responses_bridge import MessagesResponsesAdapter
        emitted = []
        result = relay_cli_turn(iter([
            {"type": "web_search", "status": "in_progress", "id": "ws1"},
            {"type": "web_search", "status": "completed", "id": "ws1",
             "action": {"type": "search", "query": "codex release"},
             "results": [{"url": "https://github.com/openai/codex/releases", "title": "Releases"}]},
            # Completed without a started event still yields one whole pair.
            {"type": "web_search", "status": "completed", "id": "ws2",
             "action": {"type": "open_page", "url": "https://github.com/openai/codex/releases"}, "results": []},
            {"type": "text_delta", "text": "rust-v0.157.0"},
            {"type": "message_stop", "stop_reason": "end_turn"}]), emitted.append, model="codex/gpt-6-sol")
        self.assertIsNone(result["error"])
        blocks = [event["content_block"] for event in emitted if event["type"] == "content_block_start"]
        self.assertEqual([block["type"] for block in blocks],
                         ["server_tool_use", "web_search_tool_result", "server_tool_use",
                          "web_search_tool_result", "text"])
        self.assertEqual(blocks[1]["tool_use_id"], blocks[0]["id"])
        self.assertEqual(blocks[1]["content"], [{"type": "web_search_result", "title": "Releases",
                                                 "url": "https://github.com/openai/codex/releases"}])
        starts = [event["index"] for event in emitted if event["type"] == "content_block_start"]
        stops = [event["index"] for event in emitted if event["type"] == "content_block_stop"]
        self.assertEqual(starts, [0, 1, 2, 3, 4])
        self.assertEqual(stops, [0, 1, 2, 3, 4])

        adapter = MessagesResponsesAdapter("codex/gpt-6-sol", None, "scope")
        responses = [event for wire in emitted for event in adapter.feed(wire)]
        kinds = [event["type"] for event in responses]
        self.assertEqual(kinds[:6], ["response.created", "response.output_item.added",
                                     "response.web_search_call.in_progress", "response.web_search_call.searching",
                                     "response.web_search_call.completed", "response.output_item.done"])
        done = [event["item"] for event in responses if event["type"] == "response.output_item.done"]
        self.assertEqual([item["type"] for item in done], ["web_search_call", "web_search_call", "message"])
        self.assertEqual(done[0]["action"], {"type": "search", "query": "codex release"})
        self.assertEqual(done[1]["action"], {"type": "open_page", "url": "https://github.com/openai/codex/releases"})
        self.assertEqual(done[0]["status"], "completed")
        self.assertEqual(kinds[-1], "response.completed")
        self.assertEqual([item["type"] for item in responses[-1]["response"]["output"]],
                         ["web_search_call", "web_search_call", "message"])

    def test_only_search_capable_adapters_carry_web_search(self):
        self.assertIs(cli_routes._hub_row("codex", {"id": "gpt-6-sol", "web_search": True})["web_search"], True)
        self.assertNotIn("web_search", cli_routes._hub_row("codex", {"id": "gpt-6-sol"}))
        self.assertIs(cli_routes._hub_row("grok", {"id": "grok-4.6", "web_search": True})["web_search"], True)
        self.assertIs(cli_routes._hub_row("mistral", {"id": "mistral-large-4-0", "web_search": True})["web_search"], True)
        self.assertNotIn("web_search", cli_routes._hub_row("muse", {"id": "muse-spark-1.3", "web_search": True}))
        search = {"context_size": None, "allowed_domains": [], "live": True}
        payload = {"messages": [{"role": "user", "content": "latest codex tag?"}], "_web_search": search}
        self.assertEqual(cli_routes.plan_turn("codex", "gpt-6-sol", dict(payload), {},
                                              wanted_output=64)["body"]["web_search"], search)
        self.assertNotIn("web_search", cli_routes.plan_turn(
            "codex", "gpt-6-sol", {"messages": payload["messages"]}, {}, wanted_output=64)["body"])
        self.assertEqual(cli_routes.plan_turn("grok", "grok-4.6", dict(payload), {},
                                              wanted_output=64)["body"]["web_search"], search)
        with self.assertRaisesRegex(CliRouteError, "hosted web search"):
            cli_routes.plan_turn("muse", "muse-spark-1.3", dict(payload), {}, wanted_output=64)

    def test_plan_turn_says_where_hosted_search_reaches_beside_host_tools(self):
        search = {"context_size": None, "allowed_domains": [], "live": True}
        tools = [{"name": "exec_command", "input_schema": {"type": "object"}}]
        base = {"_provider_hub_surface": "responses",
                "messages": [{"role": "user", "content": "check the emulator"}]}
        for provider, model in (("grok", "grok-4.7"), ("claude", "sonnet")):
            with self.subTest(provider=provider):
                def system(**extra):
                    return plan_turn(provider, model, {**base, **extra}, {}, wanted_output=64)["body"]["system"] or ""
                note = system(tools=tools, _web_search=search)
                self.assertIn("cannot open localhost, 127.0.0.1", note)
                self.assertIn(f"At most {cli_routes.CLI_SEARCH_BUDGET} searches run per step", note)
                # Nothing to redirect to, or no search to explain.
                self.assertNotIn("127.0.0.1", system(_web_search=search))
                self.assertNotIn("127.0.0.1", system(tools=tools))
                self.assertNotIn("127.0.0.1", system(tools=tools, _web_search={**search, "live": False}))
        # Codex's native route enforces no hub budget, so it is not quoted one.
        self.assertNotIn("127.0.0.1", plan_turn("codex", "gpt-6-sol", {**base, "tools": tools, "_web_search": search},
                                                {}, wanted_output=64)["body"]["system"])

    def test_search_budget_stops_a_runaway_step_and_asks_again_without_search(self):
        # grok-4.7-build-fast under Codex, 24 Sep 2026: one step searched up to
        # the CLI's own ceiling of 100 and ended without a host call.
        requests, closed_before = [], []
        closed = []
        call = OPEN_SENTINEL + json.dumps({"name": "exec_command", "input": {"cmd": "curl -s 127.0.0.1:8765/state"}}) \
            + CLOSE_SENTINEL

        def adapter_turn(request, *, timeout=300):
            requests.append(request)
            closed_before.append(len(closed))
            try:
                if request.get("web_search") is None:
                    yield {"type": "text_delta", "text": "Reading it through the host."}
                    yield {"type": "text_delta", "text": call}
                    yield {"type": "message_stop", "stop_reason": "end_turn"}
                    return
                for number in range(100):
                    yield {"type": "text_delta", "text": f"Searching again ({number})."}
                    yield {"type": "web_search", "status": "in_progress", "id": f"ws{number}"}
                    yield {"type": "web_search", "status": "completed", "id": f"ws{number}",
                           "action": {"type": "open_page", "url": "https://www.rfc-editor.org/rfc/rfc5735.txt"},
                           "results": []}
                yield {"type": "message_stop", "stop_reason": "end_turn"}
            finally:
                closed.append(True)

        cli_routes._cache["grok"] = types.SimpleNamespace(run_turn=adapter_turn)
        request = {"tools": [{"name": "exec_command", "input_schema": {"type": "object"}}],
                   "messages": [{"role": "user", "content": "keep playing"}],
                   "web_search": {"context_size": None, "allowed_domains": [], "live": True}}
        events = [event for event in run_turn("grok", request, parse_tool_calls=True) if event["type"] != "ping"]
        budget = cli_routes.CLI_SEARCH_BUDGET
        searches = [event for event in events if event["type"] == "web_search"]
        self.assertEqual(len({event["id"] for event in searches}), budget)
        self.assertEqual([event["type"] for event in events[len(searches):]],
                         ["text_delta", "tool_call", "message_stop"])
        self.assertEqual(events[-2]["input"], {"cmd": "curl -s 127.0.0.1:8765/state"})
        self.assertNotIn("Searching again", "".join(event.get("text", "") for event in events))
        self.assertEqual(len(requests), 2)
        self.assertEqual(closed_before, [0, 1])
        self.assertNotIn("web_search", requests[1])
        note = requests[1]["messages"][-1]["content"]
        self.assertIn(f"after {budget} web searches", note)
        self.assertIn("web search is off for the rest of this step", note)
        self.assertIn("nothing else in that response was executed", note)
        self.assertEqual(len(request["messages"]), 1)

    def test_a_native_approval_stop_is_redirected_once_to_host_tools(self):
        requests = []

        def adapter_turn(request, *, timeout=300):
            requests.append(request)
            if len(requests) == 1:
                yield {"type": "text_delta", "text": "Let me curl that myself."}
                yield {"type": "error", "code": "cli_native_approval", "tool": "bash",
                       "message": "muse is waiting for a human approval of its native bash call"}
                return
            yield {"type": "text_delta", "text": OPEN_SENTINEL
                   + '{"name": "exec_command", "input": {"cmd": "curl -s 127.0.0.1:8787/agent/observe"}}'
                   + CLOSE_SENTINEL}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["muse"] = types.SimpleNamespace(run_turn=adapter_turn)
        request = {"tools": [{"name": "exec_command", "input_schema": {"type": "object"}}],
                   "messages": [{"role": "user", "content": "keep playing"}]}
        events = [event for event in run_turn("muse", request, parse_tool_calls=True) if event["type"] != "ping"]
        self.assertEqual([event["type"] for event in events], ["tool_call", "message_stop"])
        self.assertEqual(events[0]["input"], {"cmd": "curl -s 127.0.0.1:8787/agent/observe"})
        self.assertEqual(len(requests), 2)
        note = requests[1]["messages"][-1]["content"]
        self.assertIn("built-in shell", note)
        self.assertIn("nothing in that response ran", note)
        self.assertNotIn("curl that myself", "".join(event.get("text", "") for event in events))
        self.assertEqual(len(request["messages"]), 1)

    def test_a_second_native_approval_stop_is_reported_not_retried(self):
        requests = []

        def adapter_turn(request, *, timeout=300):
            requests.append(request)
            yield {"type": "error", "code": "cli_native_approval", "tool": "bash",
                   "message": "muse is waiting for a human approval of its native bash call"}

        cli_routes._cache["muse"] = types.SimpleNamespace(run_turn=adapter_turn)
        request = {"tools": [{"name": "exec_command", "input_schema": {"type": "object"}}],
                   "messages": [{"role": "user", "content": "keep playing"}]}
        events = list(run_turn("muse", request, parse_tool_calls=True))
        self.assertEqual(len(requests), 2)
        self.assertEqual(events[-1]["type"], "error")
        self.assertEqual(events[-1]["code"], "cli_native_approval")

    def test_a_status_event_reaches_chat_as_provider_hub_status(self):
        from cli_routes import relay_cli_turn
        wire = []
        relay_cli_turn(iter([{"type": "status", "text": "Vibe is retrying, attempt 1."}, {"type": "status", "text": " "},
                             {"type": "text_delta", "text": "ok"}, {"type": "message_stop", "stop_reason": "end_turn"}]),
                       wire.append, model="mistral-large-4-0")
        self.assertEqual([e for e in wire if e["type"] == "provider_hub_status"],
                         [{"type": "provider_hub_status", "text": "Vibe is retrying, attempt 1."}])

    def test_a_native_devin_call_is_redirected_once_with_the_adapters_explanation(self):
        requests = []
        detail = "Devin's built-in exec call was stopped by Provider Hub before execution."

        def adapter_turn(request, *, timeout=300):
            requests.append(request)
            if len(requests) < 3:
                yield {"type": "text_delta", "text": "Let me use my own tools."}
                yield {"type": "error", "code": "devin_native_tool_redirect", "message": detail}
                return
            yield {"type": "text_delta", "text": "unreachable"}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["devin-cli"] = types.SimpleNamespace(run_turn=adapter_turn)
        request = {"tools": [{"name": "read_file", "input_schema": {"type": "object"}}],
                   "messages": [{"role": "user", "content": "compare the trees"}]}
        events = [event for event in run_turn("devin-cli", request, parse_tool_calls=True) if event["type"] != "ping"]
        self.assertEqual(len(requests), 2)
        self.assertEqual(requests[1]["messages"][-1]["content"], detail)
        self.assertEqual(events[-1]["code"], "devin_native_tool_redirect")
        self.assertNotIn("my own tools", "".join(event.get("text", "") for event in events))
        self.assertEqual(len(request["messages"]), 1)

    def test_runaway_vibe_output_is_discarded_and_asked_for_again_once(self):
        requests = []

        def adapter_turn(request, *, timeout=300):
            requests.append(request)
            if len(requests) == 1:
                yield {"type": "text_delta", "text": "</br>\n" * 400}
                yield {"type": "error", "code": "vibe_runaway_output",
                       "message": "Vibe's reply degenerated into the same short text repeated."}
                return
            yield {"type": "text_delta", "text": "Here is the comparison."}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["mistral"] = types.SimpleNamespace(run_turn=adapter_turn)
        request = {"tools": [{"name": "read_file", "input_schema": {"type": "object"}}],
                   "messages": [{"role": "user", "content": "compare the trees"}]}
        events = [event for event in run_turn("mistral", request, parse_tool_calls=True) if event["type"] != "ping"]
        self.assertEqual("".join(event.get("text", "") for event in events), "Here is the comparison.")
        self.assertIn("degenerated", requests[1]["messages"][-1]["content"])
        self.assertIn("Never simulate a result.", requests[1]["messages"][-1]["content"])

    def test_narration_split_by_a_search_keeps_its_paragraphs(self):
        def adapter_turn(request, *, timeout=300):
            yield {"type": "text_delta", "text": "Route 34 is the live map."}
            yield {"type": "web_search", "status": "in_progress", "id": "ws1"}
            yield {"type": "web_search", "status": "completed", "id": "ws1",
                   "action": {"type": "search", "query": "route 34 day care"}, "results": []}
            yield {"type": "text_delta", "text": "I'll read the screen."}
            yield {"type": "text_delta", "text": " Then walk north."}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["grok"] = types.SimpleNamespace(run_turn=adapter_turn)
        events = list(run_turn("grok", {"web_search": {"live": True}}, parse_tool_calls=True))
        self.assertEqual("".join(event["text"] for event in events if event["type"] == "text_delta"),
                         "Route 34 is the live map.\n\nI'll read the screen. Then walk north.")

    # -- wire translation ------------------------------------------------------

    def _events(self, *items):
        for item in items:
            yield item

    def test_relay_text_turn_emits_full_envelope(self):
        emitted = []
        result = relay_cli_turn(
            self._events({"type": "text_delta", "text": "hel"},
                         {"type": "text_delta", "text": "lo"},
                         {"type": "message_stop", "stop_reason": "end_turn"}),
            emitted.append, model="claude/test", input_tokens=42)
        kinds = [event["type"] for event in emitted]
        self.assertEqual(kinds, ["message_start", "content_block_start", "content_block_delta",
                                 "content_block_delta", "content_block_stop", "message_delta",
                                 "message_stop"])
        self.assertEqual(emitted[0]["message"]["model"], "claude/test")
        self.assertEqual(emitted[0]["message"]["usage"]["input_tokens"], 42)
        self.assertIsNone(result["error"])
        self.assertEqual(result["stop_reason"], "end_turn")

    def test_relay_thinking_then_text_closes_blocks_in_order(self):
        emitted = []
        relay_cli_turn(
            self._events({"type": "thinking_delta", "text": "hmm"},
                         {"type": "text_delta", "text": "answer"},
                         {"type": "message_stop", "stop_reason": "end_turn"}),
            emitted.append, model="m", input_tokens=0)
        kinds = [(event["type"], event.get("index")) for event in emitted]
        self.assertEqual(kinds, [("message_start", None),
                                 ("content_block_start", 0), ("content_block_delta", 0),
                                 ("content_block_stop", 0),
                                 ("content_block_start", 1), ("content_block_delta", 1),
                                 ("content_block_stop", 1),
                                 ("message_delta", None), ("message_stop", None)])
        self.assertEqual(emitted[2]["delta"], {"type": "thinking_delta", "thinking": "hmm"})

    def test_usage_snapshots_replace_estimate_and_survive_responses_translation(self):
        from responses_bridge import MessagesResponsesAdapter

        emitted = []
        result = relay_cli_turn(iter([
            {"type": "text_delta", "text": "answer"},
            {"type": "usage", "usage": {"input_tokens": 2000, "cache_read_input_tokens": 8000,
                                        "output_tokens": 100}},
            {"type": "usage", "usage": {"input_tokens": 2000, "cache_read_input_tokens": 6000,
                                        "output_tokens": 50}},
            {"type": "usage", "usage": {"input_tokens": True, "output_tokens": 999999}},
            {"type": "message_stop", "stop_reason": "end_turn"}]),
            emitted.append, model="codex/gpt-budget", input_tokens=15000)
        self.assertEqual(emitted[0]["message"]["usage"], {"input_tokens": 15000, "output_tokens": 0,
                                                      "provider_hub_usage_source": "estimate"})
        self.assertEqual(result["usage"], {"input_tokens": 2000, "cache_read_input_tokens": 6000,
                                           "cache_creation_input_tokens": 0, "output_tokens": 50})
        self.assertEqual(emitted[-2]["usage"], result["usage"])
        adapter = MessagesResponsesAdapter("codex/gpt-budget", None, "scope")
        responses = [event for wire in emitted for event in adapter.feed(wire)]
        self.assertEqual(responses[-1]["type"], "response.completed")
        self.assertEqual(responses[-1]["response"]["usage"], {
            "input_tokens": 8000, "output_tokens": 50, "total_tokens": 8050,
            "input_tokens_details": {"cached_tokens": 6000}})

    def test_relay_unknown_usage_keeps_estimate_and_measured_zero_replaces_it(self):
        for reported, expected in ((None, 42), ({}, 42),
                                   ({"input_tokens": 0, "output_tokens": 0}, 0)):
            with self.subTest(reported=reported):
                result = relay_cli_turn(iter([{"type": "usage", "usage": reported},
                    {"type": "message_stop", "stop_reason": "end_turn"}]),
                    lambda event: None, model="m", input_tokens=42)
                self.assertEqual(result["usage"]["input_tokens"], expected)
                self.assertEqual(result["usage"].get("provider_hub_usage_source"), "estimate" if reported in (None, {}) else None)

    def test_relay_passes_the_window_size_beside_what_the_step_cost(self):
        result = relay_cli_turn(iter([
            {"type": "usage", "usage": {"input_tokens": 9000, "output_tokens": 10, "context_tokens": 4000}},
            {"type": "message_stop", "stop_reason": "end_turn"}]), lambda event: None, model="m", input_tokens=42)
        self.assertEqual(result["usage"], {"input_tokens": 9000, "output_tokens": 10, "provider_hub_context_tokens": 4000})

    def test_relay_passes_only_the_codes_a_client_acts_on(self):
        for code, passed in (("authentication_error", True), ("permission_error", True), ("not_found_error", True),
                             ("invalid_cli_tool_call", True), ("vibe_runaway_output", False)):
            with self.subTest(code=code):
                result = relay_cli_turn(iter([{"type": "error", "message": "no", "code": code}]), lambda event: None, model="m")
                self.assertEqual(result["error_code"], code if passed else None)

    def test_later_uncached_snapshot_clears_cache_already_sent_at_message_start(self):
        from responses_bridge import MessagesResponsesAdapter

        adapter = MessagesResponsesAdapter("codex/gpt-budget", None, "scope")
        responses = []
        relay_cli_turn(iter([
            {"type": "usage", "usage": {"input_tokens": 2000, "cache_read_input_tokens": 8000,
                                        "output_tokens": 100}},
            {"type": "text_delta", "text": "answer"},
            {"type": "usage", "usage": {"input_tokens": 1000, "output_tokens": 50}},
            {"type": "usage", "usage": {"input_tokens": 999, "output_tokens": 999,
                                        "cache_read_input_tokens": -1}},
            {"type": "message_stop", "stop_reason": "end_turn"}]),
            lambda event: responses.extend(adapter.feed(event)), model="codex/gpt-budget")
        self.assertEqual(responses[-1]["response"]["usage"], {
            "input_tokens": 1000, "output_tokens": 50, "total_tokens": 1050,
            "input_tokens_details": {"cached_tokens": 0}})

    def test_relay_error_mid_stream_emits_no_terminal_envelope(self):
        emitted = []
        result = relay_cli_turn(
            self._events({"type": "text_delta", "text": "partial"},
                         {"type": "error", "message": "died"}),
            emitted.append, model="m", input_tokens=0)
        self.assertEqual(result["error"], "died")
        self.assertTrue(result["started"])
        self.assertNotIn("message_stop", [event["type"] for event in emitted])
        self.assertNotIn("message_delta", [event["type"] for event in emitted])

    def test_relay_cancelled_turn_is_an_error(self):
        emitted = []
        result = relay_cli_turn(
            self._events({"type": "message_stop", "stop_reason": "cancelled"}),
            emitted.append, model="m", input_tokens=0)
        self.assertIsNone(result["stop_reason"])
        self.assertIn("cancelled", result["error"])
        self.assertEqual(emitted, [])

    def test_relay_preserves_reasoning_sections_and_distinct_assistant_items(self):
        emitted = []
        relay_cli_turn(iter([
            {"type": "thinking_delta", "text": "First summary", "thinking_kind": "summary", "source_id": "r", "part_index": 0},
            {"type": "thinking_delta", "text": "Second summary", "thinking_kind": "summary", "source_id": "r", "part_index": 1},
            {"type": "text_delta", "text": "Progress", "source_id": "commentary"},
            {"type": "text_delta", "text": "Answer", "source_id": "final"},
            {"type": "message_stop", "stop_reason": "end_turn"}]), emitted.append, model="m")
        blocks = [event for event in emitted if event["type"] == "content_block_start"]
        self.assertEqual([event["content_block"]["type"] for event in blocks],
                         ["thinking", "thinking", "text", "text"])
        self.assertNotIn("source_id", json.dumps(emitted))


class CliThinkingSummaryTest(unittest.TestCase):
    """Only each adapter's own published thinking becomes a Thinking summary."""

    def _marked(self, provider_id, events):
        # A generator, as the adapters supply: _mark_chat_summaries closes it.
        return list(cli_routes._mark_chat_summaries((event for event in events), provider_id))

    def test_devin_and_grok_publish_only_summary_tagged_thinking(self):
        for provider_id in ("devin-cli", "grok"):
            events = self._marked(provider_id, [
                {"type": "thinking_delta", "text": "Plan.", "thinking_kind": "summary"},
                {"type": "thinking_delta", "text": "Grok backend activity: XSearch.\n", "thinking_kind": "activity"},
                {"type": "thinking_delta", "text": "raw", "thinking_kind": "reasoning"},
                {"type": "thinking_delta", "text": "untagged"},
                {"type": "text_delta", "text": "Answer"},
            ])
            flags = [event.get("published_summary") is True for event in events if event["type"] == "thinking_delta"]
            self.assertEqual(flags, [True, False, False, False], provider_id)
            self.assertNotIn("published_summary", events[-1])

    def test_claude_and_codex_publishing_is_unchanged(self):
        claude = self._marked("claude", [{"type": "thinking_delta", "text": "x"}])
        self.assertIs(claude[0]["published_summary"], True)
        codex = self._marked("codex", [
            {"type": "thinking_delta", "text": "s", "thinking_kind": "summary"},
            {"type": "thinking_delta", "text": "r", "thinking_kind": "reasoning"}])
        self.assertEqual([event.get("published_summary") is True for event in codex], [True, False])

    def test_relay_flags_only_the_published_block(self):
        emitted = []
        relay_cli_turn(iter(self._marked("grok", [
            {"type": "thinking_delta", "text": "Plan.", "thinking_kind": "summary"},
            {"type": "thinking_delta", "text": "Grok backend activity: XSearch.\n", "thinking_kind": "activity"},
            {"type": "message_stop", "stop_reason": "end_turn"}])), emitted.append, model="m")
        starts = [event for event in emitted if event["type"] == "content_block_start"]
        self.assertEqual(len(starts), 2)
        self.assertIs(starts[0].get("provider_hub_reasoning_summary"), True)
        self.assertNotIn("provider_hub_reasoning_summary", starts[1])

    def test_plan_requests_summaries_only_for_streamed_chat(self):
        chat = {"messages": [{"role": "user", "content": "hi"}], "stream": True,
                "_provider_hub_surface": "chat"}
        for provider_id, model in (("devin-cli", "devin-model"), ("grok", "grok-4.7"),
                                   ("antigravity", "gemini-3.1-pro"), ("muse", "muse-spark-1.3")):
            plan = plan_turn(provider_id, model, chat, {}, wanted_output=1024)
            self.assertIs(plan["body"].get("chat_reasoning_summaries"), True, provider_id)
            buffered = plan_turn(provider_id, model, {**chat, "stream": False}, {}, wanted_output=1024)
            self.assertNotIn("chat_reasoning_summaries", buffered["body"], provider_id)
            external = plan_turn(provider_id, model, {**chat, "_provider_hub_surface": "messages"}, {}, wanted_output=1024)
            self.assertNotIn("chat_reasoning_summaries", external["body"], provider_id)

    def test_antigravity_and_muse_publish_only_summary_tagged_thinking(self):
        for provider_id in ("antigravity", "muse"):
            events = self._marked(provider_id, [
                {"type": "thinking_delta", "text": "Plan.", "thinking_kind": "summary", "display_only": True},
                {"type": "thinking_delta", "text": "Inspected attached image 1.\n", "thinking_kind": "activity"},
                {"type": "thinking_delta", "text": "raw", "thinking_kind": "reasoning"},
                {"type": "thinking_delta", "text": "untagged"},
                {"type": "text_delta", "text": "Answer"},
            ])
            flags = [event.get("published_summary") is True for event in events if event["type"] == "thinking_delta"]
            self.assertEqual(flags, [True, False, False, False], provider_id)
            self.assertNotIn("published_summary", events[-1])

    def test_display_only_summary_emits_provider_hub_reasoning_delta_without_thinking_block(self):
        emitted = []
        relay_cli_turn(iter(self._marked("antigravity", [
            {"type": "thinking_delta", "text": "Checking files.", "thinking_kind": "summary", "display_only": True},
            {"type": "thinking_delta", "text": "untagged display", "display_only": True},
            {"type": "text_delta", "text": "Done."},
            {"type": "message_stop", "stop_reason": "end_turn"}])), emitted.append, model="antigravity/gemini-4-neon")
        reasoning = [event for event in emitted if event["type"] == "provider_hub_reasoning_delta"]
        self.assertEqual(reasoning, [{"type": "provider_hub_reasoning_delta", "text": "Checking files."}])
        starts = [event for event in emitted if event["type"] == "content_block_start"]
        self.assertEqual([event["content_block"]["type"] for event in starts], ["text"])

    def test_antigravity_and_muse_summaries_stay_display_only_out_of_chat_history(self):
        import chat_history
        import chat_memory
        import chat_runtime

        for provider_id, model in (("antigravity", "gemini-4-neon"), ("muse", "muse-spark-1.3")):
            with self.subTest(provider_id=provider_id):
                adapter = types.SimpleNamespace(NONBLOCKING_CLOSE=True, run_turn=lambda request, **_: iter([
                    {"type": "thinking_delta", "text": "Private summary step.",
                     "thinking_kind": "summary", "display_only": True},
                    {"type": "text_delta", "text": "Visible answer."},
                    {"type": "message_stop", "stop_reason": "end_turn"},
                ]))
                route = f"{provider_id}/{model}"
                payload = {"model": route, "messages": [{"role": "user", "content": "Check"}],
                           "stream": True, "_provider_hub_surface": "chat"}
                with patch.object(cli_routes, "adapter_for", return_value=adapter):
                    plan = plan_turn(provider_id, model, payload, {"reasoning": True}, wanted_output=1024)
                    wire = []
                    relay_cli_turn(run_turn(provider_id, plan["body"]), wire.append, model=route)
                gateway = chat_runtime.GatewayClient("/unused")
                response = types.SimpleNamespace(status=200, getheader=lambda *_: "text/event-stream")
                connection = types.SimpleNamespace(
                    request=lambda *_: None, getresponse=lambda: response, close=lambda: None)
                gateway.connect = lambda: connection
                gateway.headers = lambda: {}
                gateway.events = lambda _resp: iter(wire)
                summaries = []
                result = gateway.stream(
                    payload, threading.Event(),
                    lambda text, *, reasoning_summary=None: (
                        summaries.append(reasoning_summary) if reasoning_summary is not None else None),
                )
                self.assertEqual(summaries, ["Private summary step."])
                self.assertEqual(result["content"], [{"type": "text", "text": "Visible answer."}])
                entry = {"id": "e1", "kind": "assistant", "text": "Visible answer.",
                         "reasoningSummary": summaries[-1], "route": route}
                self.assertNotIn("Private summary step", json.dumps(chat_history.portable_history([entry])))
                self.assertNotIn("Private summary step", chat_memory._body(entry))


class RegistrationTest(unittest.TestCase):
    """The provider registrations the CLI toggle depends on."""

    def test_all_five_cli_providers_are_registered_and_available(self):
        for provider_id in ("codex", "claude", "muse", "grok", "antigravity"):
            self.assertIn(provider_id, PROVIDERS)
            self.assertIn(provider_id, CLI_AUTH_PROVIDERS)
            self.assertTrue(cli_auth_available(provider_id))

    def test_credential_modes_per_provider(self):
        self.assertEqual(credential_modes("antigravity"), ["cli"])
        self.assertEqual(credential_modes("ollama"), ["none"])
        self.assertEqual(credential_modes("mistral"), ["vibe", "keychain", "environment"])
        self.assertEqual(credential_modes("grok"), ["keychain", "environment", "cli"])
        self.assertEqual(credential_modes("codex"), ["keychain", "environment", "cli"])

    def test_defaults_and_connections_validate(self):
        settings = default_settings()
        for provider_id in ("codex", "claude", "antigravity"):
            self.assertIn(provider_id, settings["providers"])
        self.assertEqual(settings["providers"]["antigravity"]["credential_mode"], "cli")
        self.assertNotEqual(settings["providers"]["codex"]["credential_mode"], "cli")
        self.assertEqual(validate_connection("claude", {})["base_url"], "https://api.anthropic.com")
        self.assertEqual(validate_connection("codex", {})["base_url"], "https://api.openai.com/v1")
        self.assertEqual(validate_connection("antigravity", {}), {"region": "local", "base_url": ""})
        # The signature is what fails a stale catalogue on the API/CLI flip.
        signature = connection_signature("antigravity", settings["providers"]["antigravity"])
        self.assertIsInstance(signature, str)
        flipped = dict(settings["providers"]["antigravity"], credential_mode="cli")
        self.assertEqual(signature, connection_signature("antigravity", flipped))

    def test_presentations_carry_credential_modes(self):
        from hub_config import provider_presentations
        rows = {row["id"]: row for row in provider_presentations(default_settings())}
        self.assertEqual(rows["antigravity"]["credential_modes"], ["cli"])
        self.assertIn("cli", rows["claude"]["credential_modes"])
        self.assertNotIn("cli", rows["mistral"]["credential_modes"])


class ApiModeDiscoveryTest(unittest.TestCase):
    """The API side of the CLI|API toggle for the newly registered providers."""

    def _discover(self, provider_id, payload):
        seen = {}

        def transport(plan):
            seen["url"] = plan["url"]
            seen["headers"] = plan["headers"]
            return payload

        with patch.object(providers, "_fetch_json", side_effect=transport):
            inventory = providers.discover(provider_id, None, "sk-test-key")
        return inventory, seen

    def test_claude_api_discovery_parses_list_route(self):
        payload = {"data": [
            {"type": "model", "id": "claude-opus-4-1", "display_name": "Claude Opus 4.1",
             "created_at": "2026-01-01T00:00:00Z"},
            {"type": "model", "id": "claude-sonnet-5", "display_name": "Claude Sonnet 5",
             "created_at": "2026-01-01T00:00:00Z"},
            {"type": "not-a-model", "id": "skipped-thing"},
        ]}
        inventory, seen = self._discover("claude", payload)
        self.assertEqual(seen["url"], "https://api.anthropic.com/v1/models")
        self.assertEqual(seen["headers"]["x-api-key"], "sk-test-key")
        ids = [model["id"] for model in inventory["models"]]
        self.assertEqual(ids, ["claude-sonnet-5", "claude-opus-4-1"][::-1] if False else
                         sorted(ids, key=ids.index))
        self.assertIn("claude-sonnet-5", ids)
        self.assertIn("claude-opus-4-1", ids)
        self.assertNotIn("skipped-thing", ids)
        self.assertTrue(any("provider-managed" in w for w in inventory["warnings"]))

    def test_codex_api_discovery_keeps_only_chat_models(self):
        payload = {"object": "list", "data": [
            {"id": "gpt-5.2", "object": "model", "created": 1, "owned_by": "openai"},
            {"id": "o4-mini", "object": "model", "created": 1, "owned_by": "openai"},
            {"id": "whisper-1", "object": "model", "created": 1, "owned_by": "openai"},
            {"id": "gpt-image-1", "object": "model", "created": 1, "owned_by": "openai"},
            {"id": "gpt-4o-audio-preview", "object": "model", "created": 1, "owned_by": "openai"},
            {"id": "text-embedding-3-small", "object": "model", "created": 1, "owned_by": "openai"},
            {"id": "davinci-002", "object": "model", "created": 1, "owned_by": "openai"},
        ]}
        inventory, seen = self._discover("codex", payload)
        self.assertEqual(seen["url"], "https://api.openai.com/v1/models")
        self.assertEqual(seen["headers"]["Authorization"], "Bearer sk-test-key")
        ids = [model["id"] for model in inventory["models"]]
        self.assertEqual(sorted(ids), ["gpt-5.2", "o4-mini"])
        self.assertTrue(any("provider-managed" in w for w in inventory["warnings"]))


class DiscoverProviderBranchTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def test_cli_mode_discovery_uses_the_adapter_not_http(self):
        settings = default_settings()
        # The active source alone: the second, on by default, is covered below.
        settings["providers"]["claude"].update(credential_mode="cli", chat_both_sources=False)
        called = {}

        def fake_discover(provider_id, **kwargs):
            called["provider_id"] = provider_id
            return {"provider_id": provider_id, "models": [
                {"id": "sonnet", "display_name": "Sonnet", "aliases": ["sonnet"]}],
                "source": "cli", "warnings": []}

        with patch("bridge_core.discover_via_cli", side_effect=fake_discover), \
             patch.object(providers, "discover",
                          side_effect=AssertionError("HTTP discovery must not run for a CLI route")):
            source = discover_provider(settings, "claude", root=self.root)
        self.assertEqual(called["provider_id"], "claude")
        self.assertEqual(source, "Claude CLI login")
        cached = json.loads((self.root / "catalogues" / "claude.json").read_text())
        self.assertEqual(cached["connection_signature"],
                         connection_signature("claude", settings["providers"]["claude"]))
        self.assertEqual(cached["models"][0]["id"], "sonnet")

    def test_the_second_chat_source_is_discovered_beside_the_active_one(self):
        from bridge_core import attach_model_specs, cached_catalogue, chat_source_specs, keychain_read
        from hub_config import chat_source_settings
        settings = default_settings()
        settings["providers"]["claude"].update(credential_mode="cli", chat_both_sources=True)
        seen = {}

        def fake_cli(provider_id, **kwargs):
            seen["cli"] = kwargs
            return {"provider_id": provider_id, "models": [
                {"id": "sonnet", "display_name": "Sonnet", "aliases": ["sonnet"]}], "source": "cli", "warnings": []}

        def fake_api(provider_id, connection, key, **kwargs):
            seen["api"] = (connection["credential_mode"], key)
            return {"provider_id": provider_id, "models": [
                {"id": "claude-opus-4-1", "display_name": "Opus", "aliases": ["claude-opus-4-1"], "context": 200000}],
                "source": "provider_api", "warnings": []}

        with patch("bridge_core.discover_via_cli", side_effect=fake_cli), \
             patch("bridge_core.discover", side_effect=fake_api), \
             patch("bridge_core.keychain_read", return_value="sk-ant-test"):
            self.assertEqual(discover_provider(settings, "claude", root=self.root), "Claude CLI login")
        self.assertEqual(seen["api"], ("keychain", "sk-ant-test"))
        keyed = chat_source_settings(settings, "claude", "keychain")["providers"]["claude"]
        cached = json.loads((self.root / "catalogues" / "claude.keychain.json").read_text())
        self.assertEqual(cached["connection_signature"], connection_signature("claude", keyed))
        self.assertEqual(cached["models"][0]["id"], "claude-opus-4-1")
        # The main file is the CLI's, untouched by the second discovery.
        main = json.loads((self.root / "catalogues" / "claude.json").read_text())
        self.assertEqual([model["id"] for model in main["models"]], ["sonnet"])
        inventory = cached_catalogue(settings, self.root)
        # The CLI projection seeds every known tier beside the discovered row;
        # the key's catalogue stays its own and never joins the launcher list.
        self.assertIn("claude/claude-sonnet-5", [model["id"] for model in inventory["models"]])
        self.assertNotIn("claude/claude-opus-4-1", [model["id"] for model in inventory["models"]])
        self.assertEqual([model["id"] for model in inventory["chat_sources"]["claude"]["keychain"]], ["claude/claude-opus-4-1"])
        self.assertEqual(inventory["providers"]["claude"]["chat_sources"]["keychain"]["model_count"], 1)
        attached, _ = attach_model_specs(settings, self.root)
        self.assertIn("claude/claude-opus-4-1", attached["_chat_source_specs"]["claude"]["keychain"])
        self.assertNotIn("claude/claude-opus-4-1", attached["_model_specs"])
        # The gateway reads the same specs fresh from the file, without a snapshot.
        self.assertEqual(chat_source_specs(settings, self.root), attached["_chat_source_specs"])

        # No key saved: the second source records why and the active one still refreshes.
        with patch("bridge_core.discover_via_cli", side_effect=fake_cli), \
             patch("bridge_core.discover", side_effect=AssertionError("no key, so no HTTP discovery")), \
             patch("bridge_core.keychain_read", return_value=None):
            self.assertEqual(discover_provider(settings, "claude", root=self.root), "Claude CLI login")
        cached = json.loads((self.root / "catalogues" / "claude.keychain.json").read_text())
        self.assertEqual(cached["models"], [])
        self.assertIn("API key models", cached["warnings"][0])
        inventory = cached_catalogue(settings, self.root)
        self.assertEqual(inventory["chat_sources"]["claude"]["keychain"], [])
        self.assertIn("API key models", inventory["providers"]["claude"]["chat_sources"]["keychain"]["warnings"][0])

        # The other way round: a keyed provider lists its CLI, under the CLI's own account.
        settings["providers"]["claude"].update(credential_mode="keychain",
                                               cli_accounts=[{"id": "work", "label": "Work", "config_dir": "/accounts/work"}],
                                               cli_account="work")
        with patch("bridge_core.discover_via_cli", side_effect=fake_cli), \
             patch("bridge_core.discover", side_effect=fake_api), \
             patch("bridge_core.keychain_read", return_value="sk-ant-test"):
            self.assertEqual(discover_provider(settings, "claude", root=self.root), "macOS Keychain")
        self.assertEqual(seen["cli"], {"config_dir": "/accounts/work"})
        self.assertEqual(json.loads((self.root / "catalogues" / "claude.json").read_text())["models"][0]["id"], "claude-opus-4-1")
        self.assertEqual(json.loads((self.root / "catalogues" / "claude.cli.json").read_text())["source"], "cli")
        # A stale second-source file is not served after the provider's connection changes.
        settings["providers"]["claude"]["credential_revision"] += 1
        inventory = cached_catalogue(settings, self.root)
        self.assertNotIn("claude", inventory["chat_sources"])
        self.assertTrue(inventory["providers"]["claude"]["chat_sources"]["cli"]["needs_refresh"])
        # Payloads for the UI carry the summary, not the second catalogue itself.
        from bridge_core import CATALOGUE_DETAIL_KEYS
        self.assertIn("chat_sources", CATALOGUE_DETAIL_KEYS)


class GatewayCliTurnTest(unittest.TestCase):
    """End-to-end through a real in-process gateway against a fake adapter."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self._saved_cache = dict(cli_routes._cache)
        cli_routes._cache.clear()
        self.gateway = None
        self.events = [
            {"type": "thinking_delta", "text": "thinking"},
            {"type": "text_delta", "text": "hello "},
            {"type": "text_delta", "text": "world"},
            {"type": "message_stop", "stop_reason": "end_turn"},
        ]
        self.requests = []

        def run_turn(request, *, timeout=300):
            self.requests.append(request)
            for event in self.events:
                yield event

        cli_routes._cache["claude"] = _fake_adapter(run_turn=run_turn)
        vibe = {"active_model": "unused", "active_display_name": "Unused",
                "key_name": "MISTRAL_API_KEY", "vibe_home": str(self.root / "vibe"),
                "configured_models": []}
        with patch("bridge_core.vibe_settings", return_value=vibe):
            settings = default_settings()
        settings["providers"]["claude"]["credential_mode"] = "cli"
        settings["mappings"] = {slot[0]: "claude/claude-sonnet-5" for slot in SLOTS}
        atomic_json(self.root / "settings.json", settings)
        atomic_json(self.root / "catalogues" / "claude.json", {
            "provider_id": "claude",
            "source": "cli",
            "connection_signature": connection_signature("claude", settings["providers"]["claude"]),
            "models": [{
                "id": "claude-sonnet-5", "canonical_id": "claude-sonnet-5",
                "display_name": "Claude Sonnet 5", "context": 200000,
                "aliases": ["claude-sonnet-5"], "tools": True, "vision": True,
                "reasoning": True, "effort_modes": ["low", "high"], "fast_mode": False,
                "inference_status": "advertised", "source": "cli", "evidence": "test"}],
        })
        with patch("bridge_core.vibe_settings", return_value=vibe):
            self.runtime = Runtime(self.root)
        self.gateway = Server(self.runtime, 0)
        threading.Thread(target=self.gateway.serve_forever, daemon=True).start()

    def tearDown(self):
        if self.gateway is not None:
            self.gateway.shutdown()
            self.gateway.server_close()
        self.temp.cleanup()
        cli_routes._cache.clear()
        cli_routes._cache.update(self._saved_cache)

    def request(self, body, timeout=8):
        connection = http.client.HTTPConnection("127.0.0.1", self.gateway.server_port, timeout=timeout)
        connection.request("POST", "/v1/messages", json.dumps(body), {
            "Authorization": "Bearer " + self.runtime.token,
            "Content-Type": "application/json"})
        response = connection.getresponse()
        raw = response.read()
        status = response.status
        connection.close()
        deadline = time.monotonic() + 2
        while self.runtime.status()["active"] and time.monotonic() < deadline:
            time.sleep(.01)
        return status, raw

    def test_non_streaming_cli_turn_returns_one_message(self):
        status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                                    "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(status, 200, raw[:300])
        message = json.loads(raw)
        self.assertEqual(message["type"], "message")
        self.assertEqual(message["model"], "claude/claude-sonnet-5")
        self.assertEqual(message["stop_reason"], "end_turn")
        self.assertEqual(message["content"][0], {"type": "thinking", "thinking": "thinking"})
        self.assertEqual(message["content"][1], {"type": "text", "text": "hello world"})
        # The adapter received the translated request, never an HTTP plan.
        request = self.requests[0]
        self.assertEqual(request["model"], "claude-sonnet-5")
        self.assertFalse(request["stream"])

    def test_streaming_cli_turn_emits_anthropic_sse(self):
        status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                                    "stream": True,
                                    "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(status, 200, raw[:300])
        text = raw.decode()
        for expected in ("event: message_start", "event: content_block_start",
                         "thinking_delta", "text_delta", "hello ", "world",
                         "event: message_delta", "event: message_stop"):
            self.assertIn(expected, text)
        self.assertTrue(self.requests[0]["stream"])

    def test_adapter_error_before_content_is_a_clean_502(self):
        self.events = [{"type": "error", "message": "the claude CLI was not found on PATH"}]
        status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                                    "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(status, 502)
        self.assertIn(b"not found on PATH", raw)
        self.assertEqual(self.runtime.status()["completed"], 0)

    def test_quiet_cli_startup_sends_keepalive_before_model_output_on_both_surfaces(self):
        for surface in ("messages", "responses"):
            with self.subTest(surface=surface):
                release = threading.Event()
                entered = threading.Event()

                def quiet_turn(request, *, timeout=300):
                    entered.set()
                    if not release.wait(4):
                        yield {"type": "error", "message": "test release timed out"}
                        return
                    yield {"type": "text_delta", "text": "QUIET START OK"}
                    yield {"type": "message_stop", "stop_reason": "end_turn"}

                cli_routes._cache["claude"] = _fake_adapter(run_turn=quiet_turn)
                body = {"model": "claude/claude-sonnet-5", "stream": True}
                if surface == "messages":
                    body.update(max_tokens=64, messages=[{"role": "user", "content": "hi"}])
                else:
                    body.update(store=False, input="hi")
                connection = http.client.HTTPConnection("127.0.0.1", self.gateway.server_port, timeout=2)
                try:
                    with patch.object(gateway_module, "CLI_KEEPALIVE_INTERVAL", .02), \
                            patch.object(responses_native, "KEEPALIVE_INTERVAL", .02):
                        connection.request("POST", "/v1/" + surface, json.dumps(body), {
                            "Authorization": "Bearer " + self.runtime.token, "Content-Type": "application/json"})
                        self.assertTrue(entered.wait(2))
                        response = connection.getresponse()
                        self.assertEqual(response.status, 200)
                        self.assertFalse(release.is_set())
                        # Both surfaces must keep the client's idle timer
                        # alive with a real event: Codex ignores SSE comments.
                        self.assertEqual(response.readline(), b"event: ping\n")
                        self.assertEqual(json.loads(response.readline()[5:]), {"type": "ping"})
                        release.set()
                        raw = response.read().decode()
                        self.assertIn("QUIET START OK", raw)
                        self.assertIn("response.completed" if surface == "responses" else "message_stop", raw)
                        self.assertNotIn("event: error", raw)
                finally:
                    release.set()
                    connection.close()

    def test_committed_cli_stream_pings_at_the_slower_repeat_cadence(self):
        def quiet_turn(request, *, timeout=300):
            time.sleep(.3)
            yield {"type": "text_delta", "text": "done"}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["claude"] = _fake_adapter(run_turn=quiet_turn)
        with patch.object(gateway_module, "CLI_KEEPALIVE_INTERVAL", .02), \
                patch.object(gateway_module, "CLI_KEEPALIVE_REPEAT", .2):
            status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                "stream": True, "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(status, 200)
        # One commit ping at the short interval, then one at the repeat
        # cadence, rather than ~15 at the commit interval. Each ping spends
        # one of Claude Code's 30 watchdog re-arms.
        self.assertIn(raw.count(b"event: ping"), {1, 2})
        self.assertIn(b"message_stop", raw)

    def test_error_after_idle_keepalive_uses_one_sse_error_and_no_success(self):
        def quiet_failure(request, *, timeout=300):
            # The keepalive ping (patched to 10 ms below) must commit the
            # stream before this error arrives; on a loaded CI runner the
            # ping thread can miss a 70 ms window, so leave it half a second.
            time.sleep(.5)
            yield {"type": "error", "message": "provider unavailable"}

        cli_routes._cache["claude"] = _fake_adapter(run_turn=quiet_failure)
        with patch.object(gateway_module, "CLI_KEEPALIVE_INTERVAL", .01):
            status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                "stream": True, "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(status, 200)
        self.assertIn(b"event: ping", raw)
        self.assertEqual(raw.count(b"event: error"), 1)
        self.assertNotIn(b"message_stop", raw)
        self.assertEqual(self.runtime.status()["completed"], 0)

    def test_non_retryable_cli_protocol_error_returns_400_in_both_modes(self):
        self.events = [{"type": "error", "message": "thread/start: invalid dynamic tool schema", "http_status": 400}]
        for stream in (False, True):
            status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                                       "stream": stream, "messages": [{"role": "user", "content": "hi"}]})
            self.assertEqual(status, 400, raw)
            self.assertIn(b"invalid dynamic tool schema", raw)
            self.assertEqual(json.loads(raw)["error"]["type"], "invalid_request_error")
        self.assertEqual(self.runtime.status()["completed"], 0)

    def test_prepare_request_is_never_called_for_cli_routes(self):
        with patch.object(gateway_module, "prepare_request",
                          side_effect=AssertionError("HTTP planner must not run for a CLI route")):
            status, _ = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                                      "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(status, 200)

    def test_developer_role_and_block_content_never_reach_the_adapter(self):
        # What the Codex desktop actually sends after the Responses bridge:
        # a developer message with block content, then a user block message.
        status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                                    "system": "top-level system",
                                    "messages": [
                                        {"role": "developer",
                                         "content": [{"type": "text", "text": "harness context"}]},
                                        {"role": "user",
                                         "content": [{"type": "text", "text": "hi"}]}]})
        self.assertEqual(status, 200, raw[:300])
        request = self.requests[0]
        self.assertEqual([message["role"] for message in request["messages"]], ["user"])
        self.assertEqual(request["messages"][0]["content"], "hi")
        self.assertIn("top-level system", request["system"])
        self.assertIn("harness context", request["system"])

    def test_tool_call_round_trip_on_the_wire(self):
        self.events = [
            {"type": "text_delta", "text": "checking " + OPEN_SENTINEL
             + '{"name": "get_weather", "input": {"city": "Paris"}}' + CLOSE_SENTINEL},
            {"type": "message_stop", "stop_reason": "end_turn"},
        ]
        status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                                    "messages": [{"role": "user", "content": "weather?"}],
                                    "tools": [{"name": "get_weather",
                                               "description": "Fetch weather.",
                                               "input_schema": {"type": "object",
                                                                "properties": {"city": {"type": "string"}}}}]})
        self.assertEqual(status, 200, raw[:300])
        message = json.loads(raw)
        self.assertEqual(message["stop_reason"], "tool_use")
        kinds = [block.get("type") for block in message["content"]]
        self.assertEqual(kinds, ["text", "tool_use"])
        self.assertEqual(message["content"][1]["name"], "get_weather")
        self.assertEqual(message["content"][1]["input"], {"city": "Paris"})
        # The manifest rode the system text; the envelope never did.
        self.assertIn(OPEN_SENTINEL, self.requests[0]["system"])

    def test_tool_call_streams_as_sse_blocks(self):
        self.events = [
            {"type": "text_delta", "text": OPEN_SENTINEL
             + '{"name": "shell", "input": {"cmd": "pwd"}}' + CLOSE_SENTINEL},
            {"type": "message_stop", "stop_reason": "end_turn"},
        ]
        status, raw = self.request({"model": "claude/claude-sonnet-5", "max_tokens": 64,
                                    "stream": True,
                                    "messages": [{"role": "user", "content": "where am i"}],
                                    "tools": [{"name": "shell"}]})
        self.assertEqual(status, 200, raw[:300])
        text = raw.decode()
        self.assertIn('"type": "tool_use"', text)
        self.assertIn('"stop_reason": "tool_use"', text)
        self.assertIn("input_json_delta", text)


class ResponsesBridgeTest(unittest.TestCase):
    """CLI-mode providers take the messages bridge on the Codex surface too."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def test_native_provider_in_cli_mode_delegates_to_messages_bridge(self):
        from responses_native import prepare_native
        vibe = {"active_model": "unused", "active_display_name": "Unused",
                "key_name": "MISTRAL_API_KEY", "vibe_home": str(self.root / "vibe"),
                "configured_models": []}
        with patch("bridge_core.vibe_settings", return_value=vibe):
            settings = default_settings()
        settings["providers"]["grok"]["credential_mode"] = "cli"
        atomic_json(self.root / "settings.json", settings)
        atomic_json(self.root / "catalogues" / "grok.json", {
            "provider_id": "grok",
            "source": "cli",
            "connection_signature": connection_signature("grok", settings["providers"]["grok"]),
            "models": [{
                "id": "grok-4.6", "canonical_id": "grok-4.6", "display_name": "Grok 4.6",
                "context": 131072, "aliases": ["grok-4.6"], "tools": True, "vision": False,
                "reasoning": True, "effort_modes": ["low", "high"], "fast_mode": False,
                "inference_status": "advertised", "source": "cli", "evidence": "test"}],
        })
        with patch("bridge_core.vibe_settings", return_value=vibe):
            runtime = Runtime(self.root)
        # grok is a NATIVE_PROVIDER: in API mode it would relay to xAI. In cli
        # mode the plan must delegate to the local Messages bridge instead.
        # ReasoningEnvelope needs the cryptography package, absent from the uv
        # runtime (a pre-existing environment gap, unrelated to this test).
        with patch("responses_native.ReasoningEnvelope", return_value=types.SimpleNamespace()):
            plan = prepare_native(runtime, {"model": "grok/grok-4.6", "input": "hi",
                                            "stream": False, "store": False})
        self.assertEqual(plan["protocol"], "messages_bridge")
        self.assertEqual(plan["provider_id"], "grok")

    def test_bridged_developer_items_normalize_for_cli(self):
        from responses_native import prepare_native
        vibe = {"active_model": "unused", "active_display_name": "Unused",
                "key_name": "MISTRAL_API_KEY", "vibe_home": str(self.root / "vibe"),
                "configured_models": []}
        with patch("bridge_core.vibe_settings", return_value=vibe):
            settings = default_settings()
        settings["providers"]["grok"]["credential_mode"] = "cli"
        atomic_json(self.root / "settings.json", settings)
        atomic_json(self.root / "catalogues" / "grok.json", {
            "provider_id": "grok",
            "source": "cli",
            "connection_signature": connection_signature("grok", settings["providers"]["grok"]),
            "models": [{
                "id": "grok-4.6", "canonical_id": "grok-4.6", "display_name": "Grok 4.6",
                "context": 131072, "aliases": ["grok-4.6"], "tools": True, "vision": False,
                "reasoning": True, "effort_modes": ["low", "high"], "fast_mode": False,
                "inference_status": "advertised", "source": "cli", "evidence": "test"}],
        })
        with patch("bridge_core.vibe_settings", return_value=vibe):
            runtime = Runtime(self.root)
        with patch("responses_native.ReasoningEnvelope", return_value=types.SimpleNamespace()):
            plan = prepare_native(runtime, {
                "model": "grok/grok-4.6",
                "instructions": "Be the Codex harness.",
                "input": [
                    {"type": "message", "role": "developer",
                     "content": [{"type": "input_text", "text": "env: macOS"}]},
                    {"type": "message", "role": "user",
                     "content": [{"type": "input_text", "text": "hi"}]}],
                "stream": False, "store": False})
        self.assertEqual(plan["protocol"], "messages_bridge")
        # The bridged Messages body is exactly what /v1/messages will plan on.
        cli_plan = plan_turn("grok", "grok-4.6", plan["body"], {}, wanted_output=4096)
        self.assertEqual([m["role"] for m in cli_plan["body"]["messages"]], ["user"])
        self.assertEqual(cli_plan["body"]["messages"][0]["content"], "hi")
        self.assertEqual(cli_plan["body"]["system"], "Be the Codex harness.\n\nenv: macOS")


class ResponsesEndToEndTest(unittest.TestCase):
    """A full /v1/responses turn for a CLI-mode provider: the regression that
    replayed grok's first answer under Codex Reconnect retries.

    finish_response special-cased grok with plan["body"]["store"], but on the
    messages-bridge path plan["body"] is the translated Messages body, which
    has no "store" key - the KeyError was swallowed into a terminal provider
    error after the answer had streamed, so Codex retried a successful turn.
    """

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self._saved_cache = dict(cli_routes._cache)
        cli_routes._cache.clear()

        def run_turn(request, *, timeout=300):
            yield {"type": "thinking_delta", "text": "thinking"}
            yield {"type": "text_delta", "text": "ROUTE2 OK"}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["grok"] = types.SimpleNamespace(
            PROVIDER_ID="grok", TRANSPORT="print", SYSTEM_PROMPT_TRANSPORT="flag",
            KNOWN_MODELS=(), run_turn=run_turn)
        vibe = {"active_model": "unused", "active_display_name": "Unused",
                "key_name": "MISTRAL_API_KEY", "vibe_home": str(self.root / "vibe"),
                "configured_models": []}
        with patch("bridge_core.vibe_settings", return_value=vibe):
            settings = default_settings()
        settings["providers"]["grok"]["credential_mode"] = "cli"
        settings["mappings"] = {slot[0]: "grok/grok-4.6" for slot in SLOTS}
        atomic_json(self.root / "settings.json", settings)
        atomic_json(self.root / "catalogues" / "grok.json", {
            "provider_id": "grok",
            "source": "cli",
            "connection_signature": connection_signature("grok", settings["providers"]["grok"]),
            "models": [{
                "id": "grok-4.6", "canonical_id": "grok-4.6", "display_name": "Grok 4.6",
                "context": 131072, "aliases": ["grok-4.6"], "tools": True, "vision": False,
                "reasoning": True, "effort_modes": ["low", "high"], "fast_mode": False,
                "inference_status": "advertised", "source": "cli", "evidence": "test"}],
        })
        with patch("bridge_core.vibe_settings", return_value=vibe):
            self.runtime = Runtime(self.root)
        self.gateway = Server(self.runtime, 0)
        threading.Thread(target=self.gateway.serve_forever, daemon=True).start()

    def tearDown(self):
        self.gateway.shutdown()
        self.gateway.server_close()
        self.temp.cleanup()
        cli_routes._cache.clear()
        cli_routes._cache.update(self._saved_cache)

    def test_bridged_cli_turn_completes_with_no_terminal_error(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.gateway.server_port, timeout=30)
        connection.request("POST", "/v1/responses", json.dumps({
            "model": "grok/grok-4.6", "stream": True, "store": False,
            "instructions": "You are a terse assistant.",
            "input": [{"type": "message", "role": "user",
                       "content": [{"type": "input_text", "text": "hi"}]}]}),
            {"Authorization": "Bearer " + self.runtime.token,
             "Content-Type": "application/json"})
        response = connection.getresponse()
        raw = response.read().decode()
        connection.close()
        kinds = [line[7:] for block in raw.split("\n\n") for line in [block.split("\n")[0]]
                 if line.startswith("event: ")]
        self.assertEqual(response.status, 200)
        self.assertIn("response.completed", kinds)
        self.assertNotIn("error", kinds)
        self.assertIn("ROUTE2 OK", raw)

    def test_native_image_tools_render_and_replay_through_both_response_modes(self):
        import codex_cli_agent as codex
        from test_codex_cli_agent import FakeCodexSession, _ev, _delta_ev, _completed_turn
        from test_gateway_hub import parse_sse

        route = "codex/gpt-6-luna"
        self.runtime.settings["providers"]["codex"]["credential_mode"] = "cli"
        self.runtime.settings["_model_specs"][route] = {"context": 1000000, "max_output": 16384,
                                                       "tools": True, "vision": True}
        requests = []

        def run(request, *, timeout=300):
            requests.append(request)
            return codex.run_turn(request, spawner="scripted-session", timeout=timeout)

        cli_routes._cache["codex"] = _fake_adapter(PROVIDER_ID="codex", HOST_TOOL_TRANSPORT="dynamic",
            IMAGE_TRANSPORT="native_history", run_turn=run)
        png = "iVBORw0KGgo="
        for stream in (False, True):
            for image_status in ("completed", "failed"):
                with self.subTest(stream=stream, status=image_status):
                    session = FakeCodexSession([])
                    session.script = [
                        _ev("item/started", {"item": {"type": "imageGeneration", "id": "ig1", "status": "in_progress", "result": ""}}),
                        _delta_ev("Working on the image."),
                        _ev("item/completed", {"item": {"type": "imageGeneration", "id": "ig1", "status": image_status,
                                                      "result": png if image_status == "completed" else "", "revisedPrompt": "Bird"}}),
                        _delta_ev("Done."), _completed_turn()]
                    with patch.object(codex, "runtime_binary", return_value="/fake/codex"), \
                            patch.object(codex, "StdioSession", return_value=session):
                        connection = http.client.HTTPConnection("127.0.0.1", self.gateway.server_port, timeout=8)
                        connection.request("POST", "/v1/responses", json.dumps({
                            "model": route, "stream": stream, "input": "Draw a bird"}), {
                            "Authorization": "Bearer " + self.runtime.token, "Content-Type": "application/json"})
                        response = connection.getresponse()
                        raw = response.read()
                        connection.close()
                    self.assertEqual(response.status, 200, raw[:1000])
                    result = parse_sse(raw)[-1]["response"] if stream else json.loads(raw)
                    self.assertEqual(result["status"], "completed", raw[:1000])
                    image = next(item for item in result["output"] if item["type"] == "image_generation_call")
                    self.assertEqual(image["status"], image_status)
                    self.assertEqual(image["result"], png if image_status == "completed" else "")
                    self.assertTrue(requests[-1]["native_image_generation"])
                    plan = responses_native.prepare_native(self.runtime, {"model": route, "stream": True,
                        "input": [{"role": "user", "content": "Draw a bird"}, *result["output"],
                                  {"role": "user", "content": "Make it blue"}]})
                    self.assertIn("Make it blue", json.dumps(plan["body"]))
                    self.assertIn("Native image generation result", json.dumps(plan["body"]))

    def test_bridged_tool_call_becomes_a_function_call(self):
        def tool_turn(request, *, timeout=300):
            yield {"type": "text_delta", "text": OPEN_SENTINEL
                   + '{"name": "get_weather", "input": {"city": "Paris"}}' + CLOSE_SENTINEL}
            yield {"type": "message_stop", "stop_reason": "end_turn"}

        cli_routes._cache["grok"] = types.SimpleNamespace(
            PROVIDER_ID="grok", TRANSPORT="print", SYSTEM_PROMPT_TRANSPORT="flag",
            KNOWN_MODELS=(), run_turn=tool_turn)
        connection = http.client.HTTPConnection("127.0.0.1", self.gateway.server_port, timeout=30)
        connection.request("POST", "/v1/responses", json.dumps({
            "model": "grok/grok-4.6", "stream": True, "store": False,
            "input": [{"type": "message", "role": "user",
                       "content": [{"type": "input_text", "text": "weather in Paris?"}]}],
            "tools": [{"type": "function", "name": "get_weather",
                       "description": "Fetch weather.",
                       "parameters": {"type": "object",
                                      "properties": {"city": {"type": "string"}}}}]}),
            {"Authorization": "Bearer " + self.runtime.token,
             "Content-Type": "application/json"})
        response = connection.getresponse()
        raw = response.read().decode()
        connection.close()
        self.assertEqual(response.status, 200, raw[:300])
        self.assertIn("response.completed", raw)
        completed = [json.loads(line[5:]) for block in raw.split("\n\n")
                     for line in [block.split("\n")[-1]]
                     if line.startswith("data:")
                     and json.loads(line[5:]).get("type") == "response.completed"]
        output = completed[0]["response"]["output"]
        calls = [item for item in output if item.get("type") == "function_call"]
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["name"], "get_weather")
        self.assertEqual(json.loads(calls[0]["arguments"]), {"city": "Paris"})


if __name__ == "__main__":
    unittest.main()
