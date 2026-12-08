"""Chat Completions <-> Responses translation for the OpenAI API route.

Codex (OpenAI API) is built as a Chat Completions request. OpenAI rejects
function tools on Chat Completions for the GPT-6 reasoning models, so this
module sends the same request to /v1/responses and turns the answer back
into the Chat Completions shape the rest of the gateway already reads.

Everything here is stateless. Each request, reply and stream converts on its
own, and nothing is remembered between selections. Only prepare_request
calls these functions, for the OpenAI API provider. The Codex CLI route
never builds a request through this module.
"""
from __future__ import annotations

import json


class ResponsesTranslationError(ValueError):
    """A request or reply that this translator cannot carry across."""


# Chat fields with a Responses counterpart. Anything else is dropped on
# purpose: Chat-only knobs such as `stop` have no Responses equivalent, and
# forwarding an unknown key would turn into an HTTP 400.
_PASSTHROUGH = ("temperature", "top_p", "parallel_tool_calls", "service_tier", "prompt_cache_key")


def _text_part(role: str, text: str) -> dict:
    return {"type": "output_text" if role == "assistant" else "input_text", "text": text}


def _content_parts(role: str, content) -> list[dict]:
    if content is None:
        return []
    if isinstance(content, str):
        return [_text_part(role, content)] if content else []
    if not isinstance(content, list):
        raise ResponsesTranslationError("Message content must be text or a list of parts.")
    parts = []
    for part in content:
        if not isinstance(part, dict):
            raise ResponsesTranslationError("Message content parts must be objects.")
        kind = part.get("type")
        if kind == "text":
            parts.append(_text_part(role, str(part.get("text", ""))))
        elif kind == "image_url" and role != "assistant":
            image = part.get("image_url")
            url = image.get("url") if isinstance(image, dict) else image
            if not isinstance(url, str) or not url:
                raise ResponsesTranslationError("Image parts need a URL.")
            parts.append({"type": "input_image", "image_url": url, "detail": "auto"})
        else:
            raise ResponsesTranslationError(f"Content part {kind!r} is not supported on the OpenAI Responses route.")
    return parts


def _arguments(value) -> str:
    if isinstance(value, str):
        return value
    return json.dumps(value if value is not None else {}, ensure_ascii=False)


def _input_items(messages) -> list[dict]:
    if not isinstance(messages, list) or not messages:
        raise ResponsesTranslationError("At least one message is required.")
    items: list[dict] = []
    for message in messages:
        if not isinstance(message, dict):
            raise ResponsesTranslationError("Messages must be objects.")
        role = message.get("role")
        if role == "tool":
            call_id = message.get("tool_call_id")
            if not isinstance(call_id, str) or not call_id:
                raise ResponsesTranslationError("Tool results need a tool_call_id.")
            items.append({"type": "function_call_output", "call_id": call_id,
                          "output": _text_of(message.get("content"))})
        elif role == "assistant":
            parts = _content_parts("assistant", message.get("content"))
            if parts:
                items.append({"role": "assistant", "content": parts})
            for call in message.get("tool_calls") or []:
                fn = call.get("function") if isinstance(call, dict) else None
                if not isinstance(fn, dict) or not isinstance(fn.get("name"), str):
                    raise ResponsesTranslationError("Tool calls need a function name.")
                items.append({"type": "function_call", "call_id": call.get("id"), "name": fn["name"],
                              "arguments": _arguments(fn.get("arguments"))})
        elif role in {"system", "developer", "user"}:
            items.append({"role": role, "content": _content_parts(role, message.get("content"))})
        else:
            raise ResponsesTranslationError(f"Message role {role!r} is not supported on the OpenAI Responses route.")
    return items


def _text_of(content) -> str:
    if content is None:
        return ""
    if isinstance(content, str):
        return content
    return "".join(str(part.get("text", "")) for part in content if isinstance(part, dict) and part.get("type") == "text")


def _tool_choice(choice):
    if isinstance(choice, str):
        return choice
    if isinstance(choice, dict) and choice.get("type") == "function":
        fn = choice.get("function") or {}
        if not isinstance(fn.get("name"), str):
            raise ResponsesTranslationError("A forced tool choice needs a function name.")
        return {"type": "function", "name": fn["name"]}
    raise ResponsesTranslationError("Unsupported tool_choice for the OpenAI Responses route.")


def chat_body_to_responses(body: dict) -> dict:
    """Turn a Chat Completions request body into a Responses request body."""
    if not isinstance(body, dict) or not isinstance(body.get("model"), str):
        raise ResponsesTranslationError("A model is required.")
    out: dict = {"model": body["model"], "input": _input_items(body.get("messages")),
                 "stream": bool(body.get("stream")), "store": False}
    tools = []
    for tool in body.get("tools") or []:
        fn = tool.get("function") if isinstance(tool, dict) else None
        if not isinstance(fn, dict) or not isinstance(fn.get("name"), str):
            raise ResponsesTranslationError("Function tools need a name.")
        tools.append({"type": "function", "name": fn["name"], "description": fn.get("description", ""),
                      "parameters": fn.get("parameters") or {"type": "object", "properties": {}}})
    if tools:
        out["tools"] = tools
    if body.get("tool_choice") is not None:
        out["tool_choice"] = _tool_choice(body["tool_choice"])
    budget = body.get("max_completion_tokens", body.get("max_tokens"))
    if budget is not None:
        out["max_output_tokens"] = budget
    effort = body.get("reasoning_effort")
    if effort is not None:
        # Summaries are what the chat surface displays as thinking. Without
        # them the reasoning is spent and nothing is shown.
        out["reasoning"] = {"effort": effort, "summary": "auto"}
    for key in _PASSTHROUGH:
        if key in body:
            out[key] = body[key]
    return out


def _usage(usage) -> dict:
    usage = usage if isinstance(usage, dict) else {}
    details = usage.get("input_tokens_details") if isinstance(usage.get("input_tokens_details"), dict) else {}
    return {"prompt_tokens": usage.get("input_tokens", 0) or 0,
            "completion_tokens": usage.get("output_tokens", 0) or 0,
            "prompt_tokens_details": {"cached_tokens": details.get("cached_tokens")}}


def _finish(response: dict, has_tool_calls: bool) -> str:
    if has_tool_calls:
        return "tool_calls"
    reason = (response.get("incomplete_details") or {}).get("reason")
    return "length" if reason == "max_output_tokens" else "stop"


def responses_to_chat(response: dict) -> dict:
    """Turn a complete Responses object into a Chat Completions object."""
    if not isinstance(response, dict):
        raise ResponsesTranslationError("The OpenAI Responses reply was not an object.")
    if response.get("status") == "failed" or response.get("error"):
        raise ResponsesTranslationError("OpenAI reported a failed response.")
    texts: list[str] = []
    summaries: list[str] = []
    calls: list[dict] = []
    for item in response.get("output") or []:
        kind = item.get("type")
        if kind == "message":
            texts.extend(part.get("text", "") for part in item.get("content") or []
                         if isinstance(part, dict) and part.get("type") == "output_text")
        elif kind == "reasoning":
            summaries.extend(part.get("text", "") for part in item.get("summary") or []
                             if isinstance(part, dict) and part.get("text"))
        elif kind == "function_call":
            calls.append({"id": item.get("call_id") or item.get("id"), "type": "function",
                          "function": {"name": item.get("name"), "arguments": _arguments(item.get("arguments"))}})
    message: dict = {"role": "assistant", "content": "".join(texts) or None}
    if calls:
        message["tool_calls"] = calls
    if summaries:
        message["reasoning_details"] = [{"type": "reasoning.summary", "summary": text} for text in summaries]
    return {"choices": [{"index": 0, "message": message, "finish_reason": _finish(response, bool(calls))}],
            "usage": _usage(response.get("usage"))}


class ResponsesStreamToChat:
    """Turn Responses stream events into Chat Completions chunks, one reply at a time."""

    def __init__(self):
        self.done = False
        self._tool_index: dict = {}
        self._next_tool = 0
        self._has_tool_calls = False

    @staticmethod
    def _chunk(delta: dict, finish=None, usage=None) -> dict:
        chunk: dict = {"choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
        if usage is not None:
            chunk["usage"] = usage
        return chunk

    def feed(self, event: dict) -> list[dict]:
        if not isinstance(event, dict):
            raise ResponsesTranslationError("The OpenAI stream sent a malformed event.")
        kind = event.get("type")
        if kind == "response.output_text.delta":
            return [self._chunk({"content": event.get("delta", "")})]
        if kind == "response.reasoning_summary_text.delta":
            # Summaries are the only reasoning the chat surface may show as
            # activity; each carries the index of its summary part.
            index = event.get("summary_index")
            part = {"type": "reasoning.summary", "summary": event.get("delta", ""),
                    "index": index if type(index) is int and index >= 0 else 0}
            return [self._chunk({"reasoning_details": [part]})]
        if kind == "response.reasoning_text.delta":
            return [self._chunk({"reasoning_details": [{"type": "reasoning.text", "text": event.get("delta", "")}]})]
        if kind == "response.output_item.added":
            item = event.get("item") or {}
            if item.get("type") != "function_call":
                return []
            index = self._next_tool
            self._next_tool += 1
            self._tool_index[event.get("output_index")] = index
            self._has_tool_calls = True
            return [self._chunk({"tool_calls": [{"index": index, "id": item.get("call_id") or item.get("id"),
                                                 "type": "function",
                                                 "function": {"name": item.get("name"), "arguments": ""}}]})]
        if kind == "response.function_call_arguments.delta":
            index = self._tool_index.get(event.get("output_index"))
            if index is None:
                raise ResponsesTranslationError("The OpenAI stream sent arguments before their call.")
            return [self._chunk({"tool_calls": [{"index": index, "function": {"arguments": event.get("delta", "")}}]})]
        if kind in {"response.completed", "response.incomplete"}:
            response = event.get("response") or {}
            self.done = True
            return [self._chunk({}, finish=_finish(response, self._has_tool_calls), usage=_usage(response.get("usage")))]
        if kind in {"response.failed", "error"}:
            raise ResponsesTranslationError("OpenAI reported an error during generation.")
        return []
