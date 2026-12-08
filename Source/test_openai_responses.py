"""Chat Completions <-> Responses translation for the OpenAI API route."""
import json
import unittest
from pathlib import Path

from effort_map import openai_effort_modes
from openai_responses import (ResponsesStreamToChat, ResponsesTranslationError, chat_body_to_responses,
                              responses_to_chat)
from protocol import StreamTranslator
from providers import ProviderError, prepare_request

SOURCE = Path(__file__).resolve().parent


def chat_body(**changes):
    return {"model": "gpt-6.1-terra", "stream": False,
            "messages": [{"role": "system", "content": "Be brief."},
                         {"role": "user", "content": "Weather?"}], **changes}


class RequestTranslationTests(unittest.TestCase):
    def test_messages_become_input_items(self):
        body = chat_body(messages=[
            {"role": "system", "content": "Be brief."},
            {"role": "user", "content": [{"type": "text", "text": "Look"},
                                         {"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}}]},
            {"role": "assistant", "content": "Checking.", "tool_calls": [
                {"id": "call_1", "type": "function", "function": {"name": "weather", "arguments": "{\"city\":\"Oslo\"}"}}]},
            {"role": "tool", "tool_call_id": "call_1", "content": "Sunny"},
        ])
        out = chat_body_to_responses(body)
        self.assertEqual(out["input"][0], {"role": "system", "content": [{"type": "input_text", "text": "Be brief."}]})
        self.assertEqual(out["input"][1]["content"][1]["type"], "input_image")
        self.assertEqual(out["input"][2], {"role": "assistant", "content": [{"type": "output_text", "text": "Checking."}]})
        self.assertEqual(out["input"][3], {"type": "function_call", "call_id": "call_1", "name": "weather",
                                           "arguments": "{\"city\":\"Oslo\"}"})
        self.assertEqual(out["input"][4], {"type": "function_call_output", "call_id": "call_1", "output": "Sunny"})

    def test_tools_and_forced_choice_are_flattened(self):
        tool = {"type": "function", "function": {"name": "weather", "description": "Look up",
                                                 "parameters": {"type": "object", "properties": {}}}}
        out = chat_body_to_responses(chat_body(tools=[tool], tool_choice={"type": "function", "function": {"name": "weather"}},
                                               parallel_tool_calls=False))
        self.assertEqual(out["tools"], [{"type": "function", "name": "weather", "description": "Look up",
                                         "parameters": {"type": "object", "properties": {}}}])
        self.assertEqual(out["tool_choice"], {"type": "function", "name": "weather"})
        self.assertIs(out["parallel_tool_calls"], False)

    def test_budget_and_effort_map_to_responses_fields(self):
        out = chat_body_to_responses(chat_body(max_tokens=512, reasoning_effort="medium"))
        self.assertEqual(out["max_output_tokens"], 512)
        self.assertEqual(out["reasoning"], {"effort": "medium", "summary": "auto"})
        self.assertNotIn("reasoning_effort", out)

    def test_chat_only_fields_are_dropped_not_forwarded(self):
        out = chat_body_to_responses(chat_body(stop=["END"], max_tokens=10))
        self.assertNotIn("stop", out)
        self.assertNotIn("max_tokens", out)

    def test_unsupported_content_is_refused(self):
        with self.assertRaises(ResponsesTranslationError):
            chat_body_to_responses(chat_body(messages=[{"role": "user", "content": [{"type": "audio", "audio": {}}]}]))


class ReplyTranslationTests(unittest.TestCase):
    def test_text_and_usage_become_a_chat_completion(self):
        reply = responses_to_chat({"status": "completed", "output": [
            {"type": "message", "content": [{"type": "output_text", "text": "Hi "}, {"type": "output_text", "text": "there"}]}],
            "usage": {"input_tokens": 12, "output_tokens": 3, "input_tokens_details": {"cached_tokens": 4}}})
        choice = reply["choices"][0]
        self.assertEqual(choice["message"]["content"], "Hi there")
        self.assertEqual(choice["finish_reason"], "stop")
        self.assertEqual(reply["usage"]["prompt_tokens"], 12)
        self.assertEqual(reply["usage"]["prompt_tokens_details"]["cached_tokens"], 4)

    def test_function_calls_finish_as_tool_calls(self):
        reply = responses_to_chat({"status": "completed", "output": [
            {"type": "function_call", "call_id": "call_9", "name": "weather", "arguments": "{\"city\":\"Oslo\"}"}]})
        self.assertEqual(reply["choices"][0]["finish_reason"], "tool_calls")
        self.assertEqual(reply["choices"][0]["message"]["tool_calls"][0]["id"], "call_9")

    def test_token_limit_reports_length(self):
        reply = responses_to_chat({"status": "incomplete", "incomplete_details": {"reason": "max_output_tokens"},
                                   "output": [{"type": "message", "content": [{"type": "output_text", "text": "Partial"}]}]})
        self.assertEqual(reply["choices"][0]["finish_reason"], "length")

    def test_failed_reply_is_refused(self):
        with self.assertRaises(ResponsesTranslationError):
            responses_to_chat({"status": "failed", "error": {"message": "nope"}})


class StreamTranslationTests(unittest.TestCase):
    def test_text_stream_reaches_the_messages_translator(self):
        converter = ResponsesStreamToChat()
        translator = StreamTranslator("gpt-6.1-terra", {})
        events = [{"type": "response.output_text.delta", "delta": "Hel"},
                  {"type": "response.output_text.delta", "delta": "lo"},
                  {"type": "response.completed", "response": {"status": "completed",
                                                             "usage": {"input_tokens": 5, "output_tokens": 2}}}]
        out = []
        for event in events:
            for chunk in converter.feed(event):
                out.extend(translator.feed(chunk))
        out.extend(translator.end())
        text = "".join(e["delta"]["text"] for e in out if e.get("type") == "content_block_delta" and "text" in e.get("delta", {}))
        self.assertEqual(text, "Hello")
        self.assertTrue(converter.done)

    def test_function_call_arguments_stream_into_one_call(self):
        converter = ResponsesStreamToChat()
        chunks = []
        for event in [
            {"type": "response.output_item.added", "output_index": 1,
             "item": {"type": "function_call", "call_id": "call_7", "name": "weather", "arguments": ""}},
            {"type": "response.function_call_arguments.delta", "output_index": 1, "delta": "{\"city\":"},
            {"type": "response.function_call_arguments.delta", "output_index": 1, "delta": "\"Oslo\"}"},
            {"type": "response.completed", "response": {"status": "completed", "usage": {}}},
        ]:
            chunks.extend(converter.feed(event))
        calls = [c for chunk in chunks for c in chunk["choices"][0]["delta"].get("tool_calls", [])]
        self.assertEqual(calls[0]["id"], "call_7")
        self.assertEqual("".join(c["function"]["arguments"] for c in calls), "{\"city\":\"Oslo\"}")
        self.assertEqual(chunks[-1]["choices"][0]["finish_reason"], "tool_calls")

    def test_arguments_before_their_call_are_refused(self):
        with self.assertRaises(ResponsesTranslationError):
            ResponsesStreamToChat().feed({"type": "response.function_call_arguments.delta", "output_index": 3, "delta": "{}"})

    def test_stream_error_is_refused(self):
        with self.assertRaises(ResponsesTranslationError):
            ResponsesStreamToChat().feed({"type": "response.failed", "response": {}})


class EffortLadderTests(unittest.TestCase):
    def test_reasoning_models_publish_a_ladder(self):
        self.assertEqual(openai_effort_modes("gpt-6-sol"), ["none", "low", "medium", "high"])
        self.assertEqual(openai_effort_modes("gpt-6.1-terra"), ["low", "medium", "high"])
        self.assertEqual(openai_effort_modes("o3"), ["low", "medium", "high"])

    def test_non_reasoning_models_publish_nothing(self):
        self.assertEqual(openai_effort_modes("gpt-4o"), [])
        self.assertEqual(openai_effort_modes("chatgpt-4o-latest"), [])

    def test_effort_reaches_the_responses_body_on_its_own_ladder(self):
        spec = {"reasoning": True, "effort_modes": ["low", "medium", "high"], "fast_mode": False}
        request = prepare_request("codex", None, "key",
                                  {"model": "x", "max_tokens": 50, "messages": [{"role": "user", "content": "Hi"}],
                                   "output_config": {"effort": "high"}},
                                  "gpt-6.1-terra", spec)
        self.assertEqual(request["body"]["reasoning"]["effort"], "high")

    def test_none_is_not_sent_where_the_ladder_lacks_it(self):
        spec = {"reasoning": True, "effort_modes": ["low", "medium", "high"], "fast_mode": False}
        request = prepare_request("codex", None, "key",
                                  {"model": "x", "max_tokens": 50, "messages": [{"role": "user", "content": "Hi"}],
                                   "thinking": {"type": "disabled"}},
                                  "gpt-6.1-terra", spec)
        self.assertNotIn("reasoning", request["body"])


class IsolationTests(unittest.TestCase):
    def test_cli_route_modules_never_import_the_translator(self):
        for name in ("codex_cli_agent.py", "cli_routes.py", "codex_profile.py", "codex_cli_agent.py"):
            text = (SOURCE / name).read_text(encoding="utf-8")
            self.assertNotIn("openai_responses", text, name)

    def test_adjacent_api_selections_do_not_share_effort_or_route(self):
        high = {"reasoning": True, "effort_modes": ["low", "medium", "high"], "fast_mode": False}
        low_body = {"model": "x", "max_tokens": 50, "messages": [{"role": "user", "content": "Hi"}],
                    "output_config": {"effort": "low"}}
        first = prepare_request("codex", None, "key", low_body, "gpt-6.1-terra", high)
        second = prepare_request("codex", None, "key",
                                 {"model": "x", "max_tokens": 50, "messages": [{"role": "user", "content": "Hi"}]},
                                 "gpt-6.1-terra", high)
        self.assertEqual(first["body"]["reasoning"]["effort"], "low")
        self.assertNotIn("reasoning", second["body"])

    def test_other_providers_keep_the_chat_route(self):
        spec = {"reasoning": False, "fast_mode": False}
        request = prepare_request("mistral", None, "key",
                                  {"model": "x", "max_tokens": 50, "messages": [{"role": "user", "content": "Hi"}]},
                                  "mistral-large-latest", spec)
        self.assertTrue(request["url"].endswith("/chat/completions"))
        self.assertNotIn("upstream_api", request.get("compatibility", {}))
        self.assertEqual(request.get("upstream_api"), "chat_completions")


if __name__ == "__main__":
    unittest.main()
