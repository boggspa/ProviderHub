"""Native Responses routes for Codex. No Messages conversion or prompt logging."""
from __future__ import annotations

import copy
import hashlib
import hmac
import json
import os
import re
import select
import socket
import threading
import time
import uuid

import usage_ledger

from bridge_core import BridgeError, MAX_REQUEST_BODY, atomic_json, read_json
from hub_config import connection_signature, qualify, split_route
from protocol import mask_effort_rejection
from providers import PROVIDERS, ProviderError, _auth_headers, _chat_effort, validate_connection
from catalogue import image_input_blocked
from cli_lifecycle import is_context_overflow
from responses_tools import (flatten_tools, input_names, normalize_custom_calls, output_names, register,
                             restore_custom_call, split_hosted_search, strip_goal_budget,
                             strip_sealed_keyword)
from responses_bridge import (ENVELOPE_PREFIX, MessagePhases, MessagesResponsesAdapter, ReasoningEnvelope,
                              image_generation_message, tag_message_phases, to_messages)
from responses_compact import expand_items
from responses_visualize import VisualizeRewriter, wrap_message_item, wrap_output, wrap_text
from openrouter_provider import OpenRouterError, finalize as openrouter_finalize, app_headers as openrouter_app_headers
from effort_map import cap_high_end, map_effort, nearest_effort, ollama_effort_aliases
from spawn_depth import (SPAWN_NAMESPACE, SPAWN_TOOL, apply_subagent_model, filter_spawn_tools,
                         is_spawn_tool_reference)
from subagent_catalogue import advertise_subagent_models
from rate_limit import (MAX_UPSTREAM_ATTEMPTS, RETRYABLE_STATUSES, SLOT_RETRY_AFTER, SLOT_WAIT_TIMEOUT,
                        THROTTLE_CAP, parse_retry_after)


NATIVE_PROVIDERS = frozenset({"grok", "ollama", "openrouter"})

#: Ceiling for an Ollama Responses request that names no output limit. Codex
#: never sends max_output_tokens and the Ollama daemon's own default is to
#: generate until the context window is full, so one degenerate response can
#: overrun the window in a single step: the Pokémon race's gemma4:31b-cloud
#: seat (27 Sep 2026) repeated one sentence for 90,083 tokens, from 172K to
#: 262,134 of 262,144, and every later request was over the limit.
OLLAMA_DEFAULT_OUTPUT_CAP = 32768


def ollama_output_cap(spec):
    """The output limit for an Ollama request that carries none.

    Bounded by the headroom the Codex catalogue leaves above its automatic
    compaction threshold (codex_catalogue: 85% of the window), so a response
    started just below that threshold still ends inside the window and Codex
    compacts before the next request instead of sending an oversized one.
    """
    context = spec.get("runtime_context") or spec.get("context")
    if type(context) is not int or context <= 0:
        options = [value for value in (spec.get("context_options") or []) if type(value) is int and value > 0]
        context = max(options) if options else None
    cap = OLLAMA_DEFAULT_OUTPUT_CAP
    if type(context) is int:
        max_input = spec.get("max_input")
        window = min(context, max_input) if type(max_input) is int and max_input > 0 else context
        cap = min(cap, max(1, context - int(window * .85)))
    if type(spec.get("max_output")) is int and spec["max_output"] > 0:
        cap = min(cap, spec["max_output"])
    return cap


MAX_BODY = 32 * 1024 * 1024
# Leave room for compaction to receive the same history, plus JSON/base64
# expansion on the internal Messages hop. This is a wire-byte budget, not a
# model context window. Older 32 MiB ingress checks rejected valid images
# before the existing CLI image-history budget could run.
MAX_RESPONSES_BODY = 64 * 1024 * 1024
REQUEST_FIELDS = frozenset({
    "model", "input", "instructions", "tools", "tool_choice", "parallel_tool_calls",
    "stream", "stream_options", "store", "previous_response_id", "include", "reasoning",
    "text", "max_output_tokens", "temperature", "top_p", "top_logprobs", "metadata",
    "truncation", "service_tier", "prompt_cache_key", "safety_identifier", "user",
})
LOCAL_FIELDS = frozenset({"client_metadata"})
KEEPALIVE_INTERVAL = 5.0
TERMINAL_EVENTS = frozenset({"response.completed", "response.incomplete", "response.failed", "error"})

# Ultra is the Codex effort rank that opts a route into multi_agent_v2, and
# advertising the runtime was all that ever happened: the catalogue publishes
# `multi_agent_version`, the desktop hands over the collaboration tools, and
# nothing then told the model to reach for them. Selecting Ultra and getting
# an ordinary solo turn is the slider quietly doing nothing. Claude's side of
# the hub already says this out loud through protocol.ULTRACODE_NOTE; this is
# the same intent on the Codex side. It stays a note on `instructions` rather
# than a `multi_agent_mode` setting so a turn that does not warrant fan-out
# can still answer solo, which is the balance README.md describes.
#
# `{spawn}` is filled with the name the spawn tool actually travels under,
# never the name Codex declares it with. The two differ when another tool in
# the same request already claimed the bare leaf, and a note naming a tool
# the model was not handed is exactly the failure written up in
# responses_tools.tool_name: instructions pointing at an uncallable name
# produce no delegation at all, which is the bug this note exists to fix.
ULTRA_DELEGATION_NOTE = (
    "The user selected Ultra for this turn. Ultra is this route's delegation rank: it is the position that "
    "opts the turn into multi-agent orchestration, so read it as a request to orchestrate and not only to "
    "think harder. On a substantive task, call `{spawn}` to run investigation, implementation and "
    "verification as sub-agents, give each one a self-contained brief, and review and integrate what they "
    "return rather than redoing their work yourself. Answer solo when the turn is conversational, or small "
    "enough that splitting it would cost more than it saves."
)


def _spawn_tool_name(tool_map):
    """The wire name the collaboration spawn tool travels under, or None.

    Resolved through the flattening map rather than by reading names off the
    tool list, so both ends are exact: the identity is matched pre-flatten,
    where the tool is unambiguously (collaboration, spawn_agent), and the
    name returned is the post-flatten one the model can actually call.

    Absence is the whole safety interlock. filter_spawn_tools has already run
    as gateway middleware by the time a request arrives here, so a sub-agent
    that may not spawn again, and every route on a provider whose
    spawn_depth_limit is 0, reaches this point with no spawn tool in the map
    and is told nothing about delegating.

    An exact collaboration identity wins over a bare `spawn_agent` declared
    outside the namespace. Both satisfy is_spawn_tool_reference, and when a
    request carries both it is the namespaced one that drives multi_agent_v2;
    naming the other would point the note at an unrelated tool.
    """
    if not isinstance(tool_map, dict):
        return None
    bare = None
    for mapped, identity in tool_map.items():
        if not isinstance(identity, dict) or identity.get("custom"):
            continue
        namespace, name = identity.get("namespace"), identity.get("name")
        if namespace == SPAWN_NAMESPACE and name == SPAWN_TOOL:
            return mapped
        if bare is None and is_spawn_tool_reference(namespace, name):
            bare = mapped
    return bare


def ultra_delegation_note(body, tool_map):
    """The delegation note this request should carry, or None for no note.

    The effort is read as the desktop sent it. Every provider branch below
    rewrites `reasoning.effort` to a rank the route actually serves, so
    "ultra" survives only this far, and only here does the request still
    record which slider position the user chose.
    """
    reasoning = body.get("reasoning")
    if not isinstance(reasoning, dict) or reasoning.get("effort") != "ultra":
        return None
    spawn = _spawn_tool_name(tool_map)
    return None if spawn is None else ULTRA_DELEGATION_NOTE.format(spawn=spawn)


#: The opening of the prompt Codex Desktop's engine appends as the final user
#: message when it compacts a thread locally. The desktop sends it for every
#: hub route, so recognising it here serves every provider, not one CLI.
CODEX_COMPACTION_PROMPT = "You are performing a CONTEXT CHECKPOINT COMPACTION."

COMPACTION_NOTE = (
    "Provider Hub note: this request is a context compaction checkpoint, not a "
    "working turn. Write only the handoff summary the final user message asks "
    "for. Keep exact file paths, identifiers, commands, test results, "
    "decisions, and the remaining steps. Do not continue the task."
)

COMPACTION_TOOLS_NOTE = (
    " Tools are deliberately not offered for this one step. The session's tools "
    "are intact and return on the next turn, so do not report them as missing, "
    "ask for them to be restored, or say you cannot continue."
)


def compaction_note(body, tools):
    """The note a Codex compaction request should carry, or None.

    Codex compacts with its whole tool-calling history and no tool
    definitions. Seen live on 25 Sep 2026: GPT-6 Astra read that as a broken
    session and returned "please restore the host workspace tools" as the
    summary, which Codex then handed to the next window as its only record of
    the work so far.
    """
    inputs = body.get("input")
    if not isinstance(inputs, list) or not inputs:
        return None
    last = inputs[-1]
    if not isinstance(last, dict) or last.get("type", "message") != "message" or last.get("role") != "user":
        return None
    content = last.get("content")
    if isinstance(content, list):
        content = "".join(part.get("text", "") for part in content
                          if isinstance(part, dict) and isinstance(part.get("text"), str))
    if not isinstance(content, str) or not content.lstrip().startswith(CODEX_COMPACTION_PROMPT):
        return None
    return COMPACTION_NOTE + ("" if tools else COMPACTION_TOOLS_NOTE)


def with_ultra_note(instructions, note):
    """Append the note to a request's `instructions`, keeping what is there.

    Anything that is not text is returned unchanged: the Responses field is
    documented as a string, an odd value is the provider's to reject, and
    replacing it here would lose whatever the harness meant to send.
    """
    if instructions is None or instructions == "":
        return note
    if isinstance(instructions, str):
        return instructions + "\n\n" + note
    return instructions


class ResponseOwnership:
    """Only ID/account ownership for explicitly stored xAI responses; no content."""

    def __init__(self, root):
        self.path = root / "response-ownership.json"
        self.lock = threading.Lock()
        self.records = read_json(self.path)

    def check(self, identifier, scope):
        with self.lock:
            if not isinstance(identifier, str) or self.records.get(identifier, {}).get("scope") != scope:
                raise BridgeError("This previous response is not stored by this gateway for the selected model and account. Resend the full history.")

    def remember(self, identifier, scope):
        if not isinstance(identifier, str) or not 1 <= len(identifier) <= 512:
            return
        with self.lock:
            self.records[identifier] = {"scope": scope, "created": int(time.time())}
            if len(self.records) > 10000:
                self.records = dict(sorted(self.records.items(), key=lambda item: item[1].get("created", 0))[-10000:])
            atomic_json(self.path, self.records)


_TASK_HEADER_PREFIXES = ("Message Type:", "Task name:", "Sender:", "Payload:")

# Codex multi_agent_v2 call arguments follow the Responses convention where
# arguments travel as a JSON string, so the wire envelope can arrive as a
# list, a dict, or a stringified list/dict. A previous turn's leak can also
# re-enter history as `subagent: [...]` prose once a weaker model echoes it.
_SUBAGENT_ECHO_PREFIX = "subagent:"
_MAX_WIRE_DEPTH = 5
_MAX_SCHEMA_DEPTH = 64
_VACUOUS_SCHEMA_KEYWORDS = ("anyOf", "oneOf", "type")
_SCHEMA_MAPS = ("properties", "patternProperties", "$defs", "definitions", "dependentSchemas")

# Codex typed envelopes (NEW_TASK/MESSAGE/FINAL_ANSWER) also carry a trailing
# end-of-message frame. Like the routing headers it is harness framing, not
# task content, and weaker models echo it back into history verbatim.
_WIRE_FOOTER = "[END_OF_MESSAGE]"

# Our own agent_message attribution. A previous turn's normalized output
# re-enters history once the model echoes it, possibly with a drifted agent
# name (different sibling, case/whitespace drift), so attribution must be
# stripped by shape rather than guarded by exact match.
_SUBAGENT_PREFIX_RE = re.compile(r"\[subagent_[^\[\]]+\]\s*:\s*", re.IGNORECASE)

# OpenAI's sealed form of a message argument the desktop marked "encrypted".
# Only OpenAI's servers can open it, and no route here hands it back to them,
# so a child given one as text has no task at all. Ingress no longer asks for
# the seal; this explains any that still arrive (children already running).
# The shape is a Fernet token's, which a real task could also be, so the text
# is kept after the explanation rather than replaced by it.
_OPENAI_SEALED_RE = re.compile(r"gAAAAA[A-Za-z0-9_-]{60,}={0,2}")


def _openai_sealed(text):
    return isinstance(text, str) and _OPENAI_SEALED_RE.fullmatch(text.strip()) is not None


def _sealed_notice(sender, text):
    return (f"[This message from {sender} has the form of a message sealed by OpenAI, which no route here "
            f"can open. Unless it is meant to be a token, ask {sender} to resend it as plain text.] "
            f"{text.strip()}")


def _strip_subagent_prefixes(text):
    """Strip stacked `[subagent_*]:` prefixes so attribution is idempotent.

    Removes every leading subagent prefix before the caller adds the
    current one, so echoed attributions collapse to a single prefix
    instead of compounding across turns.
    """
    cleaned = text.strip()
    while True:
        match = _SUBAGENT_PREFIX_RE.match(cleaned)
        if not match:
            return cleaned
        cleaned = cleaned[match.end():]


def _strip_task_header(text):
    """Strip Codex envelope headers and the end-of-message frame.

    Drops routing header lines plus a trailing [END_OF_MESSAGE] marker,
    whether it stands on its own line or trails the final content line
    (may return ""; caller falls back).
    """
    kept = []
    for line in text.splitlines():
        if line.strip().startswith(_TASK_HEADER_PREFIXES):
            continue
        stripped = line.strip()
        if stripped == _WIRE_FOOTER:
            continue
        if stripped.endswith(_WIRE_FOOTER):
            line = line[: line.rfind(_WIRE_FOOTER)].rstrip()
            if not line.strip():
                continue
        kept.append(line)
    return "\n".join(kept).strip()


def _looks_like_wire_json(text):
    stripped = text.lstrip()
    return stripped.startswith(("{", "["))


def _extract_wire_value(value, depth=0):
    """Extract plaintext from a parsed wire-envelope value, or None.

    Returns None for shapes that are not recognisably part of the Codex
    inter-assistant protocol, so callers keep their existing stringification
    fallback for genuinely opaque data.
    """
    if depth > _MAX_WIRE_DEPTH:
        return None
    if isinstance(value, list):
        parts = []
        matched = False
        for block in value:
            if isinstance(block, dict):
                kind = block.get("type")
                if kind == "input_text":
                    matched = True
                    text = block.get("text", "")
                    cleaned = _clean_wire_text(text, depth + 1) if isinstance(text, str) else str(text)
                    if cleaned:
                        parts.append(cleaned)
                elif kind == "encrypted_content":
                    matched = True
                    inner = block.get("encrypted_content", "")
                    parts.append(_clean_wire_text(inner, depth + 1) if isinstance(inner, str) else str(inner))
                else:
                    nested = _extract_wire_value(block, depth + 1)
                    if nested is not None:
                        matched = True
                        parts.append(nested)
                    elif block:
                        parts.append(json.dumps(block))
            elif isinstance(block, str):
                nested = _clean_wire_text(block, depth + 1)
                if nested != block:
                    matched = True
                parts.append(nested)
            elif block is not None:
                parts.append(str(block))
        if not matched:
            return None
        return "\n".join(part for part in parts if part).strip()
    if isinstance(value, dict):
        kind = value.get("type")
        if kind == "input_text" and isinstance(value.get("text"), str):
            return _clean_wire_text(value["text"], depth + 1)
        if kind == "encrypted_content":
            inner = value.get("encrypted_content", "")
            return _clean_wire_text(inner, depth + 1) if isinstance(inner, str) else str(inner)
        # Dict-form envelope: the encrypted_content/input_text keys are
        # protocol vocabulary, so their values are always unwrapped. A bare
        # "text" key is generic prose storage: only treat it as an envelope
        # when cleaning actually removes protocol markers, otherwise the
        # caller stringifies (preserving key names for opaque data).
        if isinstance(value.get("encrypted_content"), str):
            return _clean_wire_text(value["encrypted_content"], depth + 1)
        if isinstance(value.get("input_text"), str):
            return _clean_wire_text(value["input_text"], depth + 1)
        if isinstance(value.get("text"), str):
            cleaned = _clean_wire_text(value["text"], depth + 1)
            if cleaned != value["text"]:
                return cleaned
        for key in ("input", "arguments", "blocks", "content", "payload"):
            if key in value:
                nested = _extract_wire_value(value[key], depth + 1)
                if nested is not None:
                    return nested
        return None
    return None


def _clean_wire_text(text, depth=0):
    """Reduce inter-assistant protocol text to the plaintext it carries.

    Plain prose passes through unchanged. Routing headers are stripped, and
    a remainder that is itself a stringified envelope (including a previous
    turn's `subagent: [...]` model echo) is unwrapped recursively so wire
    JSON never compounds across turns.
    """
    if not isinstance(text, str) or depth > _MAX_WIRE_DEPTH:
        return text
    stripped = _strip_task_header(text)
    if not stripped:
        # Pure routing headers (or blank): no payload to forward. Falling
        # back to the original here would re-emit the headers as the leak.
        return ""
    candidate = stripped
    lowered = candidate.lstrip().lower()
    if lowered.startswith(_SUBAGENT_ECHO_PREFIX):
        remainder = candidate.lstrip()[len(_SUBAGENT_ECHO_PREFIX):].strip()
        if _looks_like_wire_json(remainder):
            try:
                parsed = json.loads(remainder)
            except ValueError:
                parsed = None
            extracted = _extract_wire_value(parsed, depth + 1) if parsed is not None else None
            if extracted:
                return extracted
        elif remainder:
            return _clean_wire_text(remainder, depth + 1)
        return candidate
    if candidate != text.strip() and not _looks_like_wire_json(candidate):
        return candidate
    if _looks_like_wire_json(candidate):
        try:
            parsed = json.loads(candidate)
        except ValueError:
            return candidate
        extracted = _extract_wire_value(parsed, depth + 1)
        if extracted is not None:
            return extracted
    return candidate


def _extract_subagent_task(args):
    """Extract a human-readable instruction from a subagent call payload.

    Codex multi_agent_v2 wraps delegations in a wire envelope: a list of
    blocks where input_text blocks carry routing headers and an
    encrypted_content block carries the plaintext instruction. The envelope
    may also arrive stringified (Responses arguments are strings by
    convention) or in dict form. Unknown shapes fall back to readable
    stringification so content is never silently dropped.
    """
    if isinstance(args, str):
        if not args.strip():
            return str(args)
        return _clean_wire_text(args)
    if isinstance(args, (list, dict)):
        extracted = _extract_wire_value(args)
        if extracted:
            return extracted
        if isinstance(args, list):
            combined = "\n".join(
                json.dumps(block) if isinstance(block, dict) else str(block)
                for block in args if block is not None
            ).strip()
            if combined:
                return combined
        return json.dumps(args)
    return str(args)


def _normalize_multi_agent_items(input_list):
    """Normalize Codex multi_agent_v2 history items to standard message items at ingress.
    
    Maps:
    - multi_agent_call / subagent_call -> user message (extracted task instruction)
    - multi_agent_call_output / subagent_call_output -> user message (synthetic subagent result description)
    - agent_message -> user message (with agent prefix)
    
    All multi-agent items become standard message items with role and string content,
    ensuring they pass the Responses whitelist validation while preserving subagent
    context for the model. Subagent aliases use the subagent_* naming convention.
    """
    if not isinstance(input_list, list):
        return input_list
    
    normalized = []
    for index, item in enumerate(input_list):
        if not isinstance(item, dict):
            normalized.append(item)
            continue
        
        item_type = item.get("type", "message")
        
        # multi_agent_call / subagent_call -> user message with the extracted task.
        # The delegation is a prompt for the subagent to execute, not assistant
        # speech; a user-role tail also sidesteps the Mistral prefill trap.
        if item_type in ("multi_agent_call", "subagent_call"):
            agent_name = item.get("agent") or item.get("recipient") or "agent"
            args = item.get("arguments") or item.get("input") or {}
            call_id = item.get("id", item.get("call_id", ""))
            task = _extract_subagent_task(args)
            if _openai_sealed(task):
                task = _sealed_notice("the parent agent", task)
            content = f"[Task from parent agent for subagent_{agent_name} ({call_id})]: {task}"
            normalized.append({
                "type": "message",
                "role": "user",
                "content": content,
            })
        # multi_agent_call_output / subagent_call_output -> message describing the subagent result
        elif item_type in ("multi_agent_call_output", "subagent_call_output"):
            call_id = item.get("call_id") or item.get("id") or f"subagent_call_{index}"
            output = item.get("output") or item.get("result") or ""
            if isinstance(output, str):
                output_str = _clean_wire_text(output) if output.strip() else ""
            elif isinstance(output, (dict, list)):
                output_str = _extract_subagent_task(output)
            else:
                output_str = str(output)
            content = f"[subagent_{call_id} returned: {output_str}]"
            normalized.append({
                "type": "message",
                "role": "user",
                "content": content,
            })
        # agent_message -> user message with agent prefix.
        # Synthetic subagent speech is third-party content, not this turn's
        # assistant output: a user role keeps it out of the Mistral prefill
        # trap (see multi_agent_call above) so the model reads it as
        # received history instead of continuing it as its own prefill.
        elif item_type == "agent_message":
            # The desktop names the sender `author` (and the receiver
            # `recipient`); `agent` and `sender` are older shapes.
            agent_name = item.get("author") or item.get("agent") or item.get("sender") or "subagent"
            content = item.get("content") or ""
            if isinstance(content, str):
                # Break the echo chamber: a previous turn's leaked envelope
                # re-enters here as `subagent: [...]` prose once the model
                # repeats it. Unwrap it instead of amplifying it.
                content = _clean_wire_text(content) if content else ""
                content = _strip_subagent_prefixes(content)
                if _openai_sealed(content):
                    content = _sealed_notice(agent_name, content)
                prefix = f"[subagent_{agent_name}]"
                content = f"{prefix}: {content}" if content else prefix
            elif isinstance(content, (dict, list)):
                extracted = _extract_wire_value(content)
                if extracted:
                    extracted = _strip_subagent_prefixes(extracted)
                    if _openai_sealed(extracted):
                        extracted = _sealed_notice(agent_name, extracted)
                    content = f"[subagent_{agent_name}]: {extracted}"
                else:
                    # Stringify non-string content
                    content = f"{agent_name}: {json.dumps(content)}"
            else:
                content = f"{agent_name}: {str(content)}"
            normalized.append({
                "type": "message",
                "role": "user",
                "content": content,
            })
        else:
            normalized.append(item)

    return normalized


def _request_shape(payload):
    """Summarize a Responses request for last-responses-shape.json.

    Records the ordered input-type sequence plus multi-agent
    attribution (agent names, call ids) and pre-flattening tool names,
    so a later transcript can be correlated with what each
    parent/child request actually carried. All free text is truncated;
    no message content or credentials are recorded.
    """
    shape = {
        "fields": sorted(payload),
        "model": str(payload.get("model", ""))[:120],
    }
    inputs = payload.get("input", [])
    if isinstance(inputs, str):
        shape["input"] = "text"
    elif isinstance(inputs, list):
        items = []
        for item in inputs:
            if not isinstance(item, dict):
                items.append({"type": type(item).__name__[:20]})
                continue
            kind = str(item.get("type", "message"))[:50]
            entry = {"type": kind}
            if kind in ("multi_agent_call", "subagent_call"):
                entry["agent"] = str(item.get("agent") or item.get("recipient") or "")[:80]
                entry["call_id"] = str(item.get("id", item.get("call_id", "")))[:80]
            elif kind in ("multi_agent_call_output", "subagent_call_output"):
                entry["call_id"] = str(item.get("call_id") or item.get("id") or "")[:80]
            elif kind == "agent_message":
                entry["agent"] = str(item.get("author") or item.get("agent") or item.get("sender") or "")[:80]
                entry["role"] = str(item.get("role") or "")[:20]
            elif kind == "function_call":
                entry["name"] = str(item.get("name") or "")[:80]
            elif kind == "function_call_output":
                entry["call_id"] = str(item.get("call_id") or "")[:80]
            elif kind == "message":
                entry["role"] = str(item.get("role") or "")[:20]
            items.append(entry)
        shape["input_types"] = [entry["type"] for entry in items]
        shape["input_items"] = items
    else:
        shape["input"] = type(inputs).__name__[:20]
    tools = payload.get("tools", [])
    if isinstance(tools, list):
        names = []
        for tool in tools:
            if not isinstance(tool, dict):
                continue
            if tool.get("type") == "namespace":
                namespace = str(tool.get("name", ""))[:60]
                children = tool.get("tools")
                if isinstance(children, list):
                    for child in children:
                        if isinstance(child, dict):
                            names.append(f"{namespace}.{child.get('name', '')}"[:120])
                else:
                    names.append(namespace + ".*")
            else:
                names.append(str(tool.get("name", ""))[:120])
        shape["tool_names"] = sorted(set(names))
    shape["tool_choice"] = str(payload.get("tool_choice", ""))[:120]
    return shape


#: A bounded history of request shapes, one line per Responses request.
#: last-responses-shape.json keeps only the newest request, which is useless
#: for the question that matters when a tool goes missing mid-session: what
#: did the desktop send on *that* turn, and what did this gateway do with it?
#: The record is the same non-sensitive projection as the shape file (tool
#: names, item types, counts), plus the spawn-depth strip count, so a missing
#: collaboration tool is attributable to the desktop or to the middleware
#: without reading a transcript. Full tool names are written only when the
#: set changed since the previous line, so a long session costs a few hundred
#: bytes a turn.
SHAPE_LOG_NAME = "responses-shapes.jsonl"
SHAPE_LOG_LIMIT = 400
_shape_log_lock = threading.Lock()


def shape_log_record(shape, stripped=0, now=None):
    """One log line's content for a request shape; no content, no credentials."""
    names = [name for name in shape.get("tool_names") or [] if isinstance(name, str)]
    counts = {}
    for kind in shape.get("input_types") or []:
        counts[kind] = counts.get(kind, 0) + 1
    prefix = SPAWN_NAMESPACE + "."
    return {"time": time.strftime("%Y-%m-%dT%H:%M:%S%z", now) if now else time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "model": shape.get("model", ""),
            "tool_count": len(names),
            "tools_digest": hashlib.sha256(json.dumps(names, ensure_ascii=False).encode()).hexdigest()[:16],
            "collaboration": sorted(name[len(prefix):] for name in names if name.startswith(prefix)),
            "spawn_stripped": int(stripped or 0),
            "input_types": counts}


def append_shape_log(root, shape, stripped=0, limit=SHAPE_LOG_LIMIT):
    """Append a shape record to the bounded log; diagnostics never fail a turn."""
    if root is None:
        return None
    record = shape_log_record(shape, stripped)
    path = root / SHAPE_LOG_NAME
    with _shape_log_lock:
        try:
            lines = path.read_text(encoding="utf-8").splitlines() if path.exists() else []
        except OSError:
            lines = []
        previous = None
        if lines:
            try:
                previous = json.loads(lines[-1]).get("tools_digest")
            except (ValueError, AttributeError):
                previous = None
        if previous != record["tools_digest"]:
            record["tool_names"] = [name for name in shape.get("tool_names") or [] if isinstance(name, str)]
        lines.append(json.dumps(record, ensure_ascii=False))
        lines = lines[-limit:]
        try:
            temporary = path.with_name(path.name + ".tmp")
            descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
                stream.write("\n".join(lines) + "\n")
            os.replace(temporary, path)
        except OSError:
            return None
    return record


def prune_vacuous_schema(value, depth=0):
    """Drop the structured-output keywords Ollama's GGUF runner cannot compile.

    llama.cpp turns a json_schema format into a GBNF grammar, and an empty
    alternation compiles to a rule with no body - a literal `root ::= ` - which
    its own grammar parser then refuses. The request dies as "Failed to
    initialize samplers: failed to parse grammar", which names neither the
    schema nor the keyword, so the turn fails with nothing in it to act on.
    Measured against a local GGUF model, an empty anyOf, oneOf or type does it
    at any depth including through $defs; an empty allOf or enum converts
    cleanly and is left alone.

    Each of the three is vacuous in the first place. An empty anyOf or oneOf
    admits no value at all and an empty type permits no type, so a schema
    carrying one cannot be satisfied by any output the model could produce -
    there is no constraint here to preserve. Dropping the keyword leaves that
    position unconstrained, which is the one reading that yields a usable
    grammar, and it is already how the same request behaves on Ollama's MLX
    runner, which does not go through GBNF at all. GGUF was the odd one out,
    not the request.

    Tool schemas are deliberately untouched: the same empty anyOf in a tool's
    parameters is accepted, with a free, forced or required tool choice alike,
    because tool calls do not take this path. Repairing them too would be
    rewriting schemas that upstream had no quarrel with.
    """
    repairs = 0
    if depth > _MAX_SCHEMA_DEPTH:
        return value, repairs
    if isinstance(value, list):
        for item in value:
            repairs += prune_vacuous_schema(item, depth + 1)[1]
        return value, repairs
    if not isinstance(value, dict):
        return value, repairs
    for keyword in _VACUOUS_SCHEMA_KEYWORDS:
        if isinstance(value.get(keyword), list) and not value[keyword]:
            del value[keyword]
            repairs += 1
    for key, item in value.items():
        # Under properties and its siblings the keys are property names, not
        # keywords, so a field that happens to be called "type" is descended
        # into rather than read as one.
        children = item.values() if key in _SCHEMA_MAPS and isinstance(item, dict) else (item,)
        for child in children:
            repairs += prune_vacuous_schema(child, depth + 1)[1]
    return value, repairs


def prepare_native(runtime, payload, *, consume=False):
    """Normalize a Responses request, reusing nested values only for a disposable payload."""
    if not isinstance(payload, dict):
        raise BridgeError("The Responses request must be an object.")
    requested = payload.get("model")
    provider_id, model_id = split_route(requested)
    if provider_id not in PROVIDERS:
        raise BridgeError("Choose a provider-qualified model from the Codex catalogue.")
    route = qualify(provider_id, model_id)
    spec = runtime.settings["_model_specs"].get(route)
    if spec is None:
        raise BridgeError("This model is absent from the current provider catalogue. Refresh before launching Codex.")
    unknown = [key for key, value in payload.items() if key not in REQUEST_FIELDS | LOCAL_FIELDS and value not in (None, False, [], {}, "")]
    if unknown:
        raise BridgeError("This Responses route does not support request field " + str(unknown[0])[:80] + ".")
    body = {key: value for key, value in payload.items() if key in REQUEST_FIELDS}
    if not consume:
        body = copy.deepcopy(body)
    if not isinstance(body.get("input"), (str, list)):
        raise BridgeError("Responses input must be text or an array of input items.")
    for flag in ("stream", "store", "parallel_tool_calls"):
        if flag in body and type(body[flag]) is not bool:
            raise BridgeError(f"{flag} must be true or false.")
    # Codex uses full history and store:false. Preserve explicit xAI storage
    # requests, but do not opt an omitted store flag into cloud persistence.
    body.setdefault("store", False)
    body.setdefault("stream", False)
    body["model"] = model_id
    if isinstance(body["input"], list) and any(isinstance(item, dict) and item.get("type") == "compaction"
                                             for item in body["input"]):
        from responses_compact import scope_for
        _, scope = scope_for(runtime, route)
        body["input"] = expand_items(body["input"], ReasoningEnvelope(runtime.root), scope)
    if "max_output_tokens" in body:
        count = body["max_output_tokens"]
        if type(count) is not int or count <= 0:
            raise BridgeError("max_output_tokens must be a positive integer.")
        if type(spec.get("max_output")) is int:
            body["max_output_tokens"] = min(count, spec["max_output"])
    tools = body.get("tools", [])
    # The hosted search tool is OpenAI's, and nothing here serves OpenAI, so it
    # is lifted out before flattening and answered by the provider's own search
    # if the provider has one. Only a route whose catalogue entry carries
    # web_search has that translation written for it. Everywhere else the tool
    # is dropped rather than refused: Codex offers it on every route once any
    # route can search (codex_profile), so a refusal would fail every turn on
    # the rest. The model learns of search only from the tools array, so a
    # route without it is never told it can search and then left to answer
    # from memory as though it had.
    tools, search = split_hosted_search(tools)
    # Codex marks a goal's token budget optional and asks the model to omit
    # it. Taking the property away is the same instruction stated where a
    # weaker route cannot decline it, so goals start unlimited everywhere
    # rather than only where the description happened to land.
    if runtime.settings.get("codex_goal_budget") is not True:
        strip_goal_budget(tools)
    # The desktop asks for its delegated messages to be sealed, and only
    # OpenAI can open the seal. Children on every route need plaintext.
    strip_sealed_keyword(tools)
    advertise_subagent_models(tools, runtime.settings, getattr(runtime, "catalogue", None))
    body["tools"], tool_map = flatten_tools(tools)
    if tools and spec.get("tools") is False:
        raise BridgeError("The selected model does not support tool calls.")
    if search is not None and not spec.get("web_search"):
        search = None
    # Ultra means orchestrate, and this is the last point at which the request
    # still says so: the provider branches below rewrite reasoning.effort to a
    # rank the route can serve. Both exits read `instructions` after this line
    # - to_messages copies it into `system` for the bridged path and the native
    # path forwards it verbatim - so one edit here reaches every provider.
    note = ultra_delegation_note(body, tool_map)
    if note is not None:
        body["instructions"] = with_ultra_note(body.get("instructions"), note)
    note = compaction_note(body, tools)
    compacting = note is not None
    if note is not None:
        body["instructions"] = with_ultra_note(body.get("instructions"), note)
    if isinstance(body["input"], list):
        body["input"] = _normalize_multi_agent_items(body["input"])
        body["input"] = [image_generation_message(item, include_image=not image_input_blocked(provider_id, spec))
                         if isinstance(item, dict) and item.get("type") == "image_generation_call" else item
                         for item in body["input"]]
        # A search a provider ran on an earlier turn comes back as history.
        # It carries no results, and what it found is already in the assistant
        # text after it, so no route replays it - including a route switched to
        # mid-task that never searched at all.
        body["input"] = [item for item in body["input"]
                         if not (isinstance(item, dict) and item.get("type") == "web_search_call")]
        normalize_custom_calls(body["input"], tool_map)
        for item in body["input"]:
            if not isinstance(item, dict) or item.get("type", "message") not in {"message", "function_call", "function_call_output", "reasoning"}:
                offending_type = item.get("type", "unknown") if isinstance(item, dict) else type(item).__name__
                raise BridgeError(f"Unsupported Responses history item '{offending_type}'. Use the function-tool catalogue.")
            # Ollama's Responses endpoint accepts or rejects images itself.
            # Catalogue vision is picker metadata, not a request interceptor.
            # A tool result carries its parts in `output`, not `content`: a
            # Computer Use screenshot or a view_image call returns an
            # input_image there, so both fields have to be checked or the
            # provider rejects the turn instead of this gateway.
            if image_input_blocked(provider_id, spec):
                for field in ("content", "output"):
                    parts = item.get(field)
                    if isinstance(parts, list) and any(
                            isinstance(part, dict) and part.get("type") == "input_image" for part in parts):
                        # Qwen's Messages adapter keeps the paired tool result
                        # and replaces unsupported screenshot pixels with a
                        # clear note. A tool image in saved history must not
                        # prevent every later turn on a text-only model.
                        if (provider_id == "qwen-token-plan" and field == "output"
                                and item.get("type") == "function_call_output"):
                            continue
                        raise BridgeError("The selected model does not advertise image input.")
    input_names(body["input"], tool_map)
    choice = body.get("tool_choice")
    if isinstance(choice, dict) and choice.get("type") == "function":
        choice["name"] = register(tool_map, choice.pop("namespace", None), choice.get("name"))
    key = runtime.provider_key(provider_id)
    connection = validate_connection(provider_id, runtime.settings["providers"][provider_id])
    scope = hmac.new(runtime.replay_key.encode(), json.dumps([
        route, connection_signature(provider_id, runtime.settings["providers"][provider_id]), key,
    ]).encode(), hashlib.sha256).hexdigest()
    # A CLI-backed provider holds no key and serves no HTTP endpoint: its turn
    # runs through the local Messages bridge, whatever the native table says.
    cli_mode = (runtime.settings["providers"][provider_id] or {}).get("credential_mode") == "cli"
    headers = {} if cli_mode else _auth_headers(provider_id, key, content_type=True)
    if provider_id == "openrouter":
        headers.update(openrouter_app_headers())
    if cli_mode or provider_id not in NATIVE_PROVIDERS:
        # Bound stored thinking traces for verbose reasoning providers;
        # descriptors without the field keep full fidelity.
        envelope = ReasoningEnvelope(runtime.root, PROVIDERS[provider_id].get("reasoning_store_cap") or 0)
        translated = to_messages(body, route, spec, envelope, scope,
                                 assistant_continuation=provider_id == "claude" and not cli_mode)
        translated["_provider_hub_surface"] = "responses"
        if cli_mode:
            translated["_provider_hub_surface"] = "responses"
            if compacting:
                translated["tool_choice"] = {"type": "none"}
            if search is not None:
                # The CLI runs the hosted search itself (checked above: the
                # route's entry carries web_search).
                translated["_web_search"] = search
        published_summary = None
        if cli_mode and provider_id == "codex":
            published_summary = (body.get("reasoning") or {}).get("summary")
            if published_summary not in (None, "none", "auto", "concise", "detailed"):
                raise BridgeError("reasoning.summary must be auto, concise, detailed, none, or null for Codex CLI.")
            if published_summary in ("auto", "concise", "detailed"):
                # Internal Messages preference; only Codex's CLI understands
                # this as published summaries and excludes its raw reasoning.
                translated["reasoning_summary"] = published_summary
        expose_summaries = published_summary in ("auto", "concise", "detailed")
        return {"body": translated, "headers": {"Content-Type": "application/json", "Authorization": "Bearer " + runtime.token},
                "url": None, "route": route, "requested": requested, "provider_id": provider_id,
                "scope": scope, "tool_map": tool_map, "private_key": key,
                "subagent_route": runtime.settings.get("codex_subagent_route"),
                "provider_name": PROVIDERS[provider_id]["name"], "protocol": "messages_bridge",
                "adapter": MessagesResponsesAdapter(requested, envelope, scope, tool_map,
                                                    expose_reasoning_summaries=expose_summaries,
                                                    continuation=translated.get("_provider_hub_continuation"))}
    if isinstance(body["input"], list):
        # Reasoning the hub sealed for a translated route (the thread was
        # switched here from one) means nothing to a native provider. Drop
        # it rather than failing the turn; the messages and tool history
        # still carry the conversation.
        body["input"] = [item for item in body["input"] if not (
            isinstance(item, dict) and item.get("type") == "reasoning"
            and str(item.get("encrypted_content", "")).startswith(ENVELOPE_PREFIX))]
        # Codex echoes the phase the gateway put on each assistant message.
        # It is display metadata for the desktop, and providers outside
        # OpenAI's own API do not accept it in history.
        for item in body["input"]:
            if isinstance(item, dict) and item.get("type", "message") == "message":
                item.pop("phase", None)
    if provider_id == "openrouter":
        try:
            openrouter_finalize(body, spec, key, responses=True, search=search)
        except OpenRouterError as exc:
            raise BridgeError(str(exc)) from exc
        url = connection["base_url"] + "/v1/responses"
    elif provider_id == "ollama":
        if body.get("previous_response_id") or body.get("store"):
            raise BridgeError("Ollama Responses is stateless. Send the full input history with store:false.")
        if "max_output_tokens" not in body:
            body["max_output_tokens"] = ollama_output_cap(spec)
        text_format = body.get("text")
        text_format = text_format.get("format") if isinstance(text_format, dict) else None
        if isinstance(text_format, dict) and isinstance(text_format.get("schema"), dict):
            prune_vacuous_schema(text_format["schema"])
        # The daemon owns its cloud login. Never send the local gateway token.
        headers = {"Content-Type": "application/json", "Authorization": "Bearer ollama", "User-Agent": "ProviderHub/0.5"}
        tier = body.pop("service_tier", None)
        if tier not in (None, "auto", "default", "standard"):
            raise BridgeError("Ollama does not advertise a Responses Fast service tier.")
        reasoning = body.get("reasoning")
        if isinstance(reasoning, dict) and reasoning.get("effort") is not None:
            requested_effort = reasoning.get("effort")
            if not isinstance(requested_effort, str):
                raise BridgeError("reasoning.effort must be text.")
            supported = spec.get("effort_modes") or []
            aliases = ollama_effort_aliases(model_id)
            mapped = map_effort(requested_effort, supported, aliases)
            if mapped is None and supported:
                mapped = cap_high_end(aliases.get(requested_effort), supported)
            if mapped is None and supported:
                # The closest rank this model does serve, rather than a
                # refusal: Codex and Claude both read one refusal as the
                # model having no effort control at all.
                mapped = nearest_effort(requested_effort, supported)
            if mapped is not None:
                reasoning["effort"] = mapped
            elif supported:
                # nearest_effort answers every real rank but "none", so what
                # is left here asks to switch reasoning off on a model that
                # cannot, or is not a rank at all. Forwarding it verbatim
                # would hand the provider an unvalidated desktop string.
                raise BridgeError(
                    f"Ollama model does not support reasoning effort {requested_effort!r}.")
        url = connection["base_url"] + "/v1/responses"
    else:
        reasoning = body.get("reasoning")
        if reasoning is not None:
            if not isinstance(reasoning, dict):
                raise BridgeError("reasoning must be an object.")
            effort = _chat_effort("grok", {"output_config": {"effort": reasoning.get("effort")}}, spec)
            if effort is not None:
                reasoning["effort"] = effort
        tier = body.get("service_tier")
        if tier in {"fast", "priority"}:
            body["service_tier"] = "priority"
        elif tier in (None, "auto", "default", "standard"):
            body["service_tier"] = "default"
        else:
            raise BridgeError("Grok supports default or Priority processing.")
        if body.get("previous_response_id"):
            runtime.response_ownership.check(body["previous_response_id"], scope)
        url = connection["base_url"] + "/responses"
    if runtime.upstream_url is not None:
        url = runtime.upstream_url.rstrip("/") + "/v1/responses"
    return {"body": body, "headers": headers, "url": url, "route": route,
            "protocol": "responses",
            "requested": requested, "provider_id": provider_id, "scope": scope,
            "tool_map": tool_map,
            "subagent_route": runtime.settings.get("codex_subagent_route"),
            "private_key": key, "provider_name": PROVIDERS[provider_id]["name"]}


def rewrite_stream_event(event, tool_map, custom_items, subagent_route=None, spawn_items=None):
    """Restore provider tool names on one relayed Responses stream event.

    Returns False when the event is a JSON argument delta for a mapped
    apply_patch call. Codex core builds custom calls from
    output_item.done, so forwarding the JSON bytes would corrupt the
    patch input buffer; the full converted call still arrives via the
    output_item events.

    A spawn_agent call with no model of its own is given the configured
    sub-agent route. Its arguments are then spelled two ways in the same
    stream, so the id is remembered at output_item.added - the one event
    that carries the name while the arguments are still empty - and the
    rewrite is applied to every later spelling of that call. The deltas
    are dropped rather than rewritten: they are fragments of the original
    JSON and cannot be edited a piece at a time.
    """
    spawn_items = spawn_items if spawn_items is not None else set()
    if isinstance(event.get("item"), dict):
        if restore_custom_call(event["item"], tool_map):
            if isinstance(event["item"].get("id"), str):
                custom_items.add(event["item"]["id"])
        else:
            output_names(event["item"], tool_map)
            item = event["item"]
            if subagent_route and _is_spawn_call_item(item):
                if isinstance(item.get("id"), str):
                    spawn_items.add(item["id"])
                apply_subagent_model(item, subagent_route)
    kind = event.get("type")
    if kind in {"response.function_call_arguments.delta", "response.function_call_arguments.done"}:
        if event.get("item_id") in custom_items:
            return False
        if event.get("item_id") in spawn_items:
            if kind.endswith(".delta"):
                return False
            rewritten = {"type": "function_call", "namespace": SPAWN_NAMESPACE,
                         "name": SPAWN_TOOL, "arguments": event.get("arguments")}
            if apply_subagent_model(rewritten, subagent_route):
                event["arguments"] = rewritten["arguments"]
    return True


def _is_spawn_call_item(item):
    return (item.get("type") == "function_call"
            and is_spawn_tool_reference(item.get("namespace"), item.get("name")))


def rewrite_visualize_events(event, rewriters):
    """Wrap bare visualize references in one relayed native Responses event.

    Returns the events to forward in place of ``event``: nothing while a
    text delta is held back, the released text ahead of its done event, or
    the event itself. Text deltas are rewritten line by line (``rewriters``
    keeps one VisualizeRewriter per text part) so a reference never shows
    as raw text while streaming; every completed shape is wrapped whole,
    since the desktop renders the finished item's text.
    """
    if not isinstance(event, dict):
        return [event]
    kind = event.get("type")
    key = (event.get("item_id"), event.get("content_index", 0))

    def state_for(part_key):
        return rewriters.setdefault(part_key, {"writer": VisualizeRewriter(),
                                              "output_index": event.get("output_index", 0)})

    def opening(part, part_key):
        if not (isinstance(part, dict) and part.get("type") == "output_text"
                and isinstance(part.get("text"), str)):
            return
        state = state_for(part_key)
        # output_item.added and content_part.added can repeat the opening
        # snapshot. Seed it once, preserving fence state for later deltas.
        source = state.get("source_opening", "")
        if not state.get("delta_seen") and part["text"].startswith(source):
            visible = state["writer"].feed(part["text"][len(source):])
            state["opening"] = state.get("opening", "") + visible
            state["source_opening"] = part["text"]
        part["text"] = state.get("opening", "")

    def release(keys):
        events = []
        for part_key in keys:
            state = rewriters.pop(part_key, None)
            tail = state["writer"].flush() if state is not None else ""
            if tail:
                events.append({"type": "response.output_text.delta", "delta": tail,
                               "item_id": part_key[0], "content_index": part_key[1],
                               "output_index": state["output_index"], "logprobs": []})
        return events

    if kind == "response.output_text.delta" and isinstance(event.get("delta"), str):
        state = state_for(key)
        state["delta_seen"] = True
        event["delta"] = state["writer"].feed(event["delta"])
        return [event] if event["delta"] else []
    events = []
    if kind == "response.output_text.done":
        events = release([key])
        if isinstance(event.get("text"), str):
            event["text"] = wrap_text(event["text"])
    elif kind == "response.content_part.added":
        opening(event.get("part"), key)
    elif kind == "response.content_part.done":
        events = release([key])
        part = event.get("part")
        if isinstance(part, dict) and part.get("type") == "output_text" and isinstance(part.get("text"), str):
            part["text"] = wrap_text(part["text"])
    elif kind == "response.output_item.added":
        item = event.get("item") or {}
        if (isinstance(item, dict) and item.get("type") == "message"
                and item.get("role", "assistant") == "assistant"):
            for index, part in enumerate(item.get("content") or []):
                opening(part, (item.get("id"), index))
    elif kind == "response.output_item.done":
        item = event.get("item") or {}
        if isinstance(item, dict):
            events = release([part_key for part_key in rewriters if part_key[0] == item.get("id")])
        wrap_message_item(item)
    elif isinstance(event.get("response"), dict):
        if kind in TERMINAL_EVENTS:
            events = release(list(rewriters))
        wrap_output(event["response"].get("output"))
    return events + [event]


def _client_gone(handler):
    """True when the local client disconnected (socket peek only, like the monitors)."""
    try:
        ready, _, _ = select.select([handler.connection], [], [], 0)
        return bool(ready and handler.connection.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b"")
    except (OSError, ValueError):
        return True


def usage_metadata(value):
    usage = value if isinstance(value, dict) else {}
    return {key: usage[key] if type(usage.get(key)) is int and usage[key] >= 0 else 0
            for key in ("input_tokens", "output_tokens")}


def _respond_context_overflow(handler, model, stream, message):
    """Use the client's compaction signal instead of its reconnect loop."""
    error = {"code": "context_length_exceeded", "message": message}
    if not stream:
        handler.json_response(400, {"type": "error", "error": {"type": "invalid_request_error", **error}})
        return
    event = {"type": "response.failed", "sequence_number": 0, "response": {
        "id": "resp_" + uuid.uuid4().hex, "object": "response", "created_at": int(time.time()),
        "status": "failed", "model": model, "output": [], "error": error,
        "incomplete_details": None, "usage": None}}
    raw = ("event: response.failed\ndata: " + json.dumps(event) + "\n\n").encode()
    handler.send_response(200)
    handler.send_header("Content-Type", "text/event-stream")
    handler.send_header("Cache-Control", "no-store")
    handler.send_header("Content-Length", str(len(raw)))
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.wfile.write(raw)
    handler.wfile.flush()
    handler.close_connection = True


def handle_responses(handler):
    """Relay complete native Responses JSON/SSE with shared lifecycle control."""
    runtime = handler.runtime
    try:
        if handler.headers.get("Transfer-Encoding"):
            raise BridgeError("Use a Content-Length request body.")
        size = int(handler.headers.get("Content-Length", "0"))
        if size <= 0:
            handler.error(400, "Responses request is empty.")
            return
        if size > MAX_REQUEST_BODY:
            handler.error(413, "Responses request exceeds the 128 MiB transport limit; compact the conversation or reduce attachments.")
            return
        raw = handler.rfile.read(size)
        if len(raw) != size:
            raise BridgeError("The request body was interrupted.")
        payload = json.loads(raw)
        del raw
        if not isinstance(payload, dict):
            raise BridgeError("The Responses request must be a JSON object.")
        # Older custom-provider runtimes compact through this same endpoint
        # with a checkpoint prompt rather than /responses/compact. Give that
        # recovery request the larger ingress budget too, or it would hit the
        # exact same soft limit and never shrink the conversation.
        if size > MAX_RESPONSES_BODY and compaction_note(payload, payload.get("tools") or []) is None:
            _respond_context_overflow(handler, payload.get("model"), payload.get("stream") is True,
                                      "Provider Hub's conversation payload budget was reached. "
                                      "Compact the conversation before continuing.")
            return
        payload, stripped = filter_spawn_tools(runtime, payload, size)
        shape = _request_shape(payload)
        plan = prepare_native(runtime, payload, consume=True)
        del payload
        atomic_json(runtime.root / "last-responses-shape.json", shape)
        append_shape_log(runtime.root, shape, stripped)
        del shape
    except (ValueError, TypeError, KeyError, BridgeError, ProviderError) as exc:
        handler.error(400, str(exc))
        return
    delegated = plan["protocol"] == "messages_bridge"
    stream = plan["body"]["stream"]
    store = plan["body"].get("store")
    if delegated:
        plan["url"] = f"http://127.0.0.1:{handler.server.server_port}/v1/messages"
    else:
        # A delegated turn is planned and ledgered again by /v1/messages; a
        # native one is ledgered here, under the key account it was sent with.
        plan["request_id"] = usage_ledger.new_request_id()
        plan["usage_account"] = runtime.usage_account(plan["provider_id"])
    closed = threading.Event()
    disconnected = threading.Event()
    write_lock = threading.Lock()
    connection = response = upstream_socket = None
    streaming = False
    terminal = None
    final = None
    custom_items = set()
    spawn_items = set()
    visualizers = {}
    wire_sequence = 0
    service_tier = None
    usage = {}
    slot_held = False
    active_counted = False

    def redact(value):
        text = str(value)
        for secret in (plan["private_key"], runtime.token):
            if secret:
                text = text.replace(secret, "[redacted]")
        return text[:700]

    def emit(event):
        # Rewriting can hold or insert text events. Number the actual wire
        # stream, under the same lock as keepalive writes, instead of
        # duplicating an upstream done event's number.
        nonlocal wire_sequence
        with write_lock:
            if event["type"].startswith("response."):
                event["sequence_number"] = wire_sequence
                wire_sequence += 1
            data = ("event: " + event["type"] + "\ndata: " + json.dumps(event, ensure_ascii=False) + "\n\n").encode()
            handler.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
            handler.wfile.flush()

    def clean_error(value):
        if isinstance(value, str):
            return redact(value)
        if isinstance(value, dict):
            return {key: clean_error(item) for key, item in value.items()}
        if isinstance(value, list):
            return [clean_error(item) for item in value]
        return value

    def finish_response(value):
        if (not isinstance(value, dict) or not isinstance(value.get("id"), str)
                or not isinstance(value.get("output"), list)
                or value.get("status") not in {"completed", "incomplete", "failed"}):
            raise BridgeError("The provider returned an invalid terminal Responses object.")
        value["model"] = plan["requested"]
        if not delegated:
            # The Messages adapter wraps its own items; native text arrives as sent.
            wrap_output(value["output"])
        for item in value["output"]:
            if not restore_custom_call(item, plan["tool_map"]):
                output_names(item, plan["tool_map"])
                apply_subagent_model(item, plan.get("subagent_route"))
        tag_message_phases(value["output"])
        if value.get("error"):
            value["error"] = clean_error(value["error"])
        if plan["provider_id"] == "grok" and store and value["status"] != "failed":
            # Commit the ID before exposing it to a client that can immediately
            # send a continuation on another connection.
            runtime.response_ownership.remember(value["id"], plan["scope"])

    def cancel_monitor():
        while not closed.wait(.25):
            if runtime.stopping.is_set():
                disconnected.set()
            else:
                try:
                    ready, _, _ = select.select([handler.connection], [], [], 0)
                    if ready and handler.connection.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b"":
                        disconnected.set()
                except (OSError, ValueError):
                    disconnected.set()
            if disconnected.is_set():
                try:
                    # Retry backoff leaves no live connection between attempts.
                    live = connection if connection is not None else None
                    sock = (live.sock if live is not None else None) or upstream_socket
                    if sock:
                        sock.shutdown(socket.SHUT_RDWR)
                    if live is not None:
                        live.close()
                except OSError:
                    pass
                return

    def ping():
        # A real event, not an SSE comment: Codex's idle timer resets only on
        # a parsed event with data, and it ignores an unknown type. Comments
        # left a silent CLI turn to time out and be re-sent from scratch.
        while not closed.wait(KEEPALIVE_INTERVAL):
            try:
                emit({"type": "ping"})
            except OSError:
                disconnected.set()
                return

    try:
        def admit_slot():
            nonlocal slot_held, active_counted
            if not runtime.admission.acquire(plan["provider_id"], cancel=lambda: _client_gone(handler),
                                             timeout=SLOT_WAIT_TIMEOUT):
                if _client_gone(handler):
                    runtime.record("cancelled", plan["route"])
                else:
                    runtime.record("slot_timeout", plan["route"], 429)
                    handler.error(429, "Gateway admission timed out waiting for a request slot.",
                                  headers={"Retry-After": str(SLOT_RETRY_AFTER),
                                           "X-Provider-Hub-Origin": "gateway"})
                return False
            slot_held = True
            if not active_counted:
                with runtime.lock:
                    # An idle stop closes admission under this same lock.
                    stopping = runtime.stopping.is_set()
                    if not stopping: runtime.active += 1
                if stopping:
                    handler.error(503, "The gateway is stopping. Retry once it is running again.",
                                  headers={"Retry-After": "1", "X-Provider-Hub-Origin": "gateway"})
                    return False
                active_counted = True
            return True

        threading.Thread(target=cancel_monitor, daemon=True).start()
        headers = {**plan["headers"], "Accept": "text/event-stream" if stream else "application/json"}
        attempts = 0
        while True:
            # Serialize on the shared provider gate: a sibling's 429 parks
            # this route, so bursts pause here instead of firing requests a
            # depleted quota is certain to reject. Delegated requests rely on
            # the inner Messages handler's own gate and retry budget.
            if not delegated and not runtime.throttle.wait(plan["provider_id"],
                                                           cancel=lambda: _client_gone(handler)):
                runtime.record("cancelled", plan["route"])
                return
            if not delegated:
                if not admit_slot():
                    return
                if runtime.throttle.remaining(plan["provider_id"]) > 0:
                    runtime.admission.release(plan["provider_id"])
                    slot_held = False
                    continue
                started_at = time.monotonic()
            connection, endpoint = runtime.inference_upstream(plan)
            with runtime.lock:
                runtime.connections.add(connection)
            connection.request("POST", endpoint, json.dumps(plan["body"]).encode(), headers)
            response = connection.getresponse()
            upstream_socket = connection.sock or getattr(getattr(response.fp, "raw", None), "_sock", None)
            if response.status == 200:
                del plan["body"]
                if not delegated:
                    if runtime.throttle.note_success(plan["provider_id"], started_at=started_at):
                        runtime.admission.note_success(plan["provider_id"])
                break
            data = response.read(65536)
            context_failure = False
            try:
                error = json.loads(data).get("error", {})
                context_failure = is_context_overflow(error)
                detail = error.get("message", "") if isinstance(error, dict) else ""
            except (ValueError, AttributeError):
                detail = ""
            detail = redact(detail)
            retry_after = parse_retry_after(response.getheader("Retry-After")) if response.status in RETRYABLE_STATUSES else None
            if (not delegated and response.status in RETRYABLE_STATUSES
                    and attempts + 1 < MAX_UPSTREAM_ATTEMPTS
                    and (retry_after is None or retry_after <= THROTTLE_CAP)):
                # Transient provider pressure: absorb it in-bridge with
                # backoff instead of burning one of the client's retries.
                # Absorbed attempts are logged, never counted as failures.
                attempts += 1
                runtime.throttle.note_limit(plan["provider_id"], retry_after, attempts - 1)
                runtime.admission.note_limit(plan["provider_id"])
                runtime.record("throttled", plan["route"], response.status)
                response.close()
                connection.close()
                with runtime.lock:
                    runtime.connections.discard(connection)
                connection = None
                response = None
                upstream_socket = None
                runtime.admission.release(plan["provider_id"])
                slot_held = False
                continue
            if not delegated and response.status in RETRYABLE_STATUSES:
                runtime.throttle.note_limit(plan["provider_id"], retry_after, attempts)
                runtime.admission.note_limit(plan["provider_id"])
            status = response.status if response.status in {400, 401, 402, 403, 404, 413, 429, 500, 502, 503, 504} else 502
            if not delegated:
                runtime.record("error", plan["route"], status)
            terminal_headers = None
            if response.status in RETRYABLE_STATUSES:
                hint = retry_after if retry_after is not None else SLOT_RETRY_AFTER
                terminal_headers = {"Retry-After": str(max(1, int(hint)))}
            if delegated and response.getheader("X-Provider-Hub-Origin") == "gateway":
                # The inner Messages handler rejected the request itself
                # (context window, capability mismatch); it never reached
                # the provider, so do not present it as a provider reply.
                message = detail or "Provider Hub rejected this request."
            elif detail.startswith(plan["provider_name"] + " returned HTTP"):
                message = detail
            else:
                message = plan["provider_name"] + f" returned HTTP {response.status}. " + detail
            if status == 400:
                # Same reasoning as the Messages relay: a 400 that reads as
                # the provider refusing the effort parameter costs the client
                # its effort control for the whole session, so the trigger
                # words are renamed. Which endpoint a request arrived on is
                # no reason for it to be protected or not.
                message = mask_effort_rejection(message)
            if status == 400 and (context_failure or is_context_overflow(message)):
                # Codex treats an HTTP 400 as a fatal invalid request. Only a
                # response.failed carrying context_length_exceeded makes it
                # mark the window full, so the next turn compacts first (and
                # compaction trims the oldest items until it fits). Relayed
                # as a plain 400, the race's Gemma thread could never take
                # another turn: every retry re-sent the same oversized input.
                error = {"code": "context_length_exceeded", "message": message}
                if not stream:
                    handler.json_response(400, {"type": "error", "error": {
                        "type": "invalid_request_error", **error}})
                    return
                handler.send_response(200)
                handler.send_header("Content-Type", "text/event-stream")
                handler.send_header("Cache-Control", "no-store")
                handler.send_header("Transfer-Encoding", "chunked")
                handler.send_header("Connection", "close")
                handler.end_headers()
                streaming = True
                emit({"type": "response.failed", "sequence_number": 0, "response": {
                    "id": "resp_" + uuid.uuid4().hex, "object": "response", "created_at": int(time.time()),
                    "status": "failed", "model": plan["requested"], "output": [], "error": error,
                    "incomplete_details": None, "usage": None}})
                terminal = "response.failed"
                closed.set()
                with write_lock:
                    handler.wfile.write(b"0\r\n\r\n")
                    handler.wfile.flush()
                handler.close_connection = True
                return
            handler.error(status, message, headers=terminal_headers)
            return
        if not stream:
            raw = response.read(MAX_BODY + 1)
            if len(raw) > MAX_BODY:
                raise BridgeError("The Responses result exceeded the response limit.")
            final = json.loads(raw)
            del raw
            if delegated:
                final = plan["adapter"].from_message(final)
            finish_response(final)
            terminal = "response.failed" if final.get("status") == "failed" else "response.completed"
            handler.json_response(200, final)
        else:
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.send_header("Cache-Control", "no-store")
            handler.send_header("Transfer-Encoding", "chunked")
            handler.send_header("Connection", "close")
            handler.end_headers()
            streaming = True
            threading.Thread(target=ping, daemon=True).start()
            lines = []
            count = 0
            phases = MessagePhases()
            while True:
                line = response.readline(MAX_BODY + 1)
                if not line:
                    break
                count += len(line)
                if count > MAX_BODY:
                    raise BridgeError("The provider sent an oversized Responses event.")
                if line in (b"\n", b"\r\n"):
                    data = b"\n".join(lines)
                    lines.clear()
                    count = 0
                    if not data or data == b"[DONE]":
                        continue
                    decoded = json.loads(data)
                    events = (plan["adapter"].feed(decoded) if delegated
                              else rewrite_visualize_events(decoded, visualizers))
                    for event in events:
                        kind = event.get("type") if isinstance(event, dict) else None
                        if not isinstance(kind, str) or not (kind.startswith("response.") or kind == "error"):
                            raise BridgeError("The provider returned an unsupported Responses event.")
                        if isinstance(event.get("response"), dict):
                            event["response"]["model"] = plan["requested"]
                            if event["response"].get("error"):
                                event["response"]["error"] = clean_error(event["response"]["error"])
                        if not rewrite_stream_event(event, plan["tool_map"], custom_items,
                                                    plan.get("subagent_route"), spawn_items):
                            continue
                        if kind == "error":
                            event = {"type": "error", "code": "provider_error", "message": redact(event.get("message", "Provider stream error.")), "param": None}
                        # A message's done event can wait here until the
                        # next item shows whether it was commentary.
                        outgoing = phases.feed(event)
                        if kind in TERMINAL_EVENTS and kind != "error":
                            finish_response(event.get("response"))
                        for value in outgoing:
                            emit(value)
                        if kind in TERMINAL_EVENTS:
                            terminal = kind
                            final = event.get("response")
                            break
                    if terminal is not None:
                        break
                elif line.startswith(b"data:"):
                    lines.append(line[5:].strip())
            if disconnected.is_set():
                raise BrokenPipeError()
            if terminal is None:
                raise BridgeError("The Responses stream ended without a terminal event. Retry the turn.")
            closed.set()
            with write_lock:
                handler.wfile.write(b"0\r\n\r\n")
                handler.wfile.flush()
            handler.close_connection = True
        if isinstance(final, dict):
            usage = usage_metadata(final.get("usage"))
            tier = final.get("service_tier")
            if tier in ("default", "priority"):
                service_tier = tier
        if not delegated:
            runtime.record("error" if terminal in {"error", "response.failed"} else "completed",
                           plan["route"], 502 if terminal in {"error", "response.failed"} else 200,
                           usage, service_tier=service_tier,
                           request_id=plan.get("request_id"), account=plan.get("usage_account"))
    except Exception as exc:
        if disconnected.is_set() or isinstance(exc, (BrokenPipeError, ConnectionResetError)):
            if not delegated:
                runtime.record("cancelled", plan["route"])
        else:
            if not delegated:
                runtime.record("error", plan["route"], 502)
            message = redact(exc) if isinstance(exc, BridgeError) else "The provider connection could not complete this Responses request."
            if streaming:
                try:
                    closed.set()
                    emit({"type": "error", "code": "provider_error", "message": message, "param": None})
                    with write_lock:
                        handler.wfile.write(b"0\r\n\r\n")
                        handler.wfile.flush()
                except OSError:
                    pass
            else:
                handler.error(502, message)
    finally:
        closed.set()
        if response is not None:
            response.close()
        if connection is not None:
            connection.close()
        with runtime.lock:
            runtime.connections.discard(connection)
            if active_counted:
                runtime.active -= 1
        if slot_held:
            runtime.admission.release(plan["provider_id"])
        handler.close_connection = True
        runtime.release_local_model(plan)
