"""One Vibe session over Mistral's own app-server protocol.

``vibe-app-server`` ships beside ``vibe-acp`` and is what Mistral's desktop
app drives. ACP is a narrower view of the same runtime, and three things a
Provider Hub turn needs are missing from it: a way to steer a running turn,
the reason a turn failed (``vibe-acp`` 3.1.4 reports most of them as internal
errors), and a say in which of Vibe's own tools stay on. vibe_cli_agent uses
this connection when it is installed and falls back to ACP when it is not.

The wire is newline-delimited JSON-RPC 2.0 over stdio, checked against
vibe-app-server 3.1.4 and the 3.2.8 source on 23 Dec 2026. ``AppServer.updates``
turns its notifications into a few plain events, and ``read_leg`` turns those
into the adapter events of one leg.

**Holding the approval.** Vibe reaches host tools only from a
``run_typescript`` program, and a program has 60 s, hard-coded. The clock
counts a running tool call but not one waiting for approval, so a host call
keeps its approval open until the host has the result: a 77 s call survived
that way, where one approved at once is cancelled and the model told so.
Nothing is lost by it, because Vibe runs a program's calls one after another
(``Promise.all`` included, on either protocol).
"""
from __future__ import annotations

from datetime import datetime, timezone
import json
import re
import time

from cli_session import CliSessionError
from cli_tool_call import MAX_CALLS_PER_TURN

BINARY = "vibe-app-server"
SERVER_NAME = "host"
CLIENT = {"clientInfo": {"name": "provider-hub", "version": "1.0.0"},
          "capabilities": {"callbackKinds": ["approval"]}}
#: Vibe filters an MCP tool by ``<server>_<tool>``, a connector's by
#: ``connector_<name>_<tool>``. Naming what stays on also puts Vibe's own
#: file and shell tools out of reach by policy, where ACP replaces the
#: disabled list with its own and leaves them asking for permission.
HOST_TOOLS = f"{SERVER_NAME}_*"
SEARCH_TOOLS = "connector_web_search*"
NO_TOOLS = "provider_hub_no_tools"
_SEARCH_GROUP = "connector_web_search."
#: How long to look for another call behind the first: one waiting for approval, or one Vibe ran without asking.
_NEXT_SECONDS, _QUIET_SECONDS = 0.02, 0.25
#: How long an approved call may take to reach the host bridge.
_ARRIVE_SECONDS = 15
#: How long to wait for the tool servers to attach; Vibe itself gives one 30 s.
_ATTACH_SECONDS = 35
#: A repeated short text at the end of a reply means it has degenerated; see
#: vibe_cli_agent._runaway, which the leg is given.
_RUNAWAY_STEP = 256


class VibeError(RuntimeError):
    """Vibe could not serve the selected model with the selected account."""

    def __init__(self, message, *, code=None):
        super().__init__(message)
        self.code = code


class ToolsMissing(VibeError):
    """Vibe started without the host's tool server, so its model would report that it has no tools."""


class AppServerUnavailable(RuntimeError):
    """This Vibe has no app-server Provider Hub can use; ACP serves the turn instead.

    ``lasting`` when it speaks another protocol, and asking again would not help.
    """

    def __init__(self, message, *, lasting=True):
        super().__init__(message)
        self.lasting = lasting


# ---------------------------------------------------------------------------
# What went wrong, in Mistral's words
# ---------------------------------------------------------------------------

_SECRET = re.compile(r"(?=[A-Za-z0-9_]*\d)[A-Za-z0-9_]{24,}")
_BILLING_CODES = frozenset({"usage_limit", "model_billing_denied"})
_SIGN_IN_CODES = frozenset({"unauthorized", "invalid_api_key", "model_unauthorized", "credential_unavailable",
                            "model_credential_unavailable"})
_CONTEXT_CODES = frozenset({"context_too_long", "context_overflow"})
#: Refusals of the request's own shape: this Vibe speaks another version of the protocol.
_PROTOCOL_CODES = frozenset({"invalid_params", "invalid_request", "method_not_found"})
#: The wording of an allowance that comes back by itself. A failed payment or
#: an admin's spending cap is refused with the same status and does not.
_SPENT = re.compile(r"\bbudget (?:has been |is |was )?(?:exhausted|used up|reached)\b|\ballowance\b"
                    r"|\bincluded (?:[\w-]+ ){0,2}usage\b|\b(?:usage|weekly|monthly|daily) limit\b", re.I)


#: vibe-acp 3.2.8 ends the sentence with a day and sends the moment beside it.
_RESET_DAY = re.compile(r"[.,;]?\s*(?:It )?resets on [^.]*$", re.I)


def plain(message, limit=300) -> str:
    """A vendor message fit to show: one line, bounded, long tokens masked.

    Vendor errors can echo configuration or credentials."""
    text = _SECRET.sub("…", " ".join(str(message or "").split()))
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


def moment(value):
    """A reset time Vibe sent, as epoch seconds, or None."""
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return (parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)).timestamp()


def reset_words(at) -> str:
    """A reset time as chat_runtime reads it back from a limit message."""
    stamp = datetime.fromtimestamp(at, timezone.utc)
    hour = stamp.hour % 12 or 12
    return f"resets {stamp:%b} {stamp.day}, {stamp.year} at {hour}:{stamp:%M} {'AM' if stamp.hour < 12 else 'PM'} (UTC)"


def spent_until(budget):
    """When the allowances that are used up have all come back, from an account's budget view."""
    if not isinstance(budget, dict):
        return None
    windows = [(budget.get("usagePercentage"), budget.get("resetAt"))]
    windows += [(row.get("usagePercentage"), row.get("resetsAt")) for row in budget.get("windows") or []
                if isinstance(row, dict)]
    spent = [moment(at) for used, at in windows if isinstance(used, (int, float)) and used >= 100]
    spent = [at for at in spent if at is not None]
    return max(spent) if spent else None


def failure(message, *, code=None, reason=None, status=None, reset_at=None, budget=None) -> VibeError:
    """The error a failed turn raises. ``budget`` (a callable) is asked only for a spent allowance."""
    words = plain(message)
    if status == 403 or reason == "http_forbidden":
        # Vibe files a 403 with the rejected keys, but it refuses the account
        # or the model, and Mistral's sentence says which.
        return VibeError(f"this login was refused. {words}", code="permission_error")
    if code in _SIGN_IN_CODES or status == 401:
        return VibeError("Vibe requires sign-in for this model. Open the selected Vibe profile and sign in.",
                         code="authentication_error")
    if code in _CONTEXT_CODES:
        return VibeError("The conversation is longer than this Mistral model's context window.",
                         code="context_length_exceeded")
    if code in _BILLING_CODES or reason == "usage_limit" or status == 402:
        if reason != "usage_limit" and not _SPENT.search(words):
            return VibeError(f"this login was refused. {words or 'Check its billing with Mistral.'}",
                             code="permission_error")
        words = words.rstrip(".") or "Vibe budget exhausted"
        at = moment(reset_at)
        if at is None and "reset" not in words.lower() and budget is not None:
            at = spent_until(budget())
        if at is not None:
            words = _RESET_DAY.sub("", words) + " · " + reset_words(at)
        if not re.search(r"budget|allowance|limit|included", words, re.I):
            words = "Vibe usage limit reached: " + words
        return VibeError(words + ".")
    if code == "rate_limit" or status == 429:
        return VibeError(words if "rate limit" in words.lower() else f"rate limit reached. {words}".strip())
    suffix = f" (HTTP {status})" if type(status) is int and str(status) not in words else ""
    return VibeError(f"the reply could not be finished: {words or 'no reason given'}{suffix}")


# ---------------------------------------------------------------------------
# The session
# ---------------------------------------------------------------------------


def _pointer(path):
    return [part.replace("~1", "/").replace("~0", "~") for part in str(path).split("/")[1:]]


def _patch(document, operation) -> None:
    """Apply one JSON-patch operation, or Vibe's string ``append``, to a kept entry."""
    parts = _pointer(operation.get("path"))
    if not parts:
        return
    target = document
    for part in parts[:-1]:
        if isinstance(target, list) and part.isdigit() and int(part) < len(target):
            target = target[int(part)]
        elif isinstance(target, dict):
            target = target.setdefault(part, {})
        else:
            return
    last, op, value = parts[-1], operation.get("op"), operation.get("value")
    if isinstance(target, dict):
        if op == "remove":
            target.pop(last, None)
        elif op == "append":
            target[last] = str(target.get(last) or "") + str(value or "")
        else:
            target[last] = value
    elif isinstance(target, list):
        index = len(target) if last == "-" else int(last) if last.isdigit() else -1
        if op == "remove" and 0 <= index < len(target):
            target.pop(index)
        elif op == "add" and 0 <= index <= len(target):
            target.insert(index, value)
        elif op == "replace" and 0 <= index < len(target):
            target[index] = value


class AppServer:
    """One ``vibe-app-server`` child and the single session it serves."""

    def __init__(self, session):
        self.session = session
        self.session_id = ""
        self.turn_id = ""
        #: The finished turn's record; None while a turn runs.
        self.ended = None
        #: Kept text of each reply and reasoning entry, as written fragments.
        self._texts = {}
        #: Each tool call Vibe announced, by entry id.
        self._effects = {}
        #: Open approvals: the entry id of the call, and the callback that asks for it.
        self.asks = {}
        #: Session totals (prompt, completion, cached) seen, and those already reported.
        self._totals = self._reported = (0, 0, 0)
        self._context = 0

    # -- requests -------------------------------------------------------

    def _ask(self, method, params, *, timeout=None):
        reply = self.session.request(method, params, **({} if timeout is None else {"timeout": timeout}))
        error = reply.get("error")
        return (None, error if isinstance(error, dict) else {}) if error is not None else (reply.get("result") or {}, None)

    def open(self, workspace, *, model, effort=None, tools=(NO_TOOLS,)) -> None:
        """Start the session with ``model`` and only the tools ``tools`` names."""
        result, error = self._ask("initialize", CLIENT)
        if error is not None or not isinstance(result.get("serverInfo"), dict):
            raise AppServerUnavailable("the app-server refused Provider Hub's handshake")
        self.session.notify("initialized", {})
        result, error = self._ask("session/start", {
            "agentConfig": {"cwd": str(workspace), "enabledTools": list(tools), "approvalPolicy": "ask"},
            "kind": "ephemeral", "model": model, "sessionOnly": True})
        if error is not None:
            message = str(error.get("message") or "")
            if message.startswith("Unknown model"):
                raise VibeError(f"The selected Vibe profile no longer offers {model}. Refresh Mistral's models.",
                                code="not_found_error")
            if error.get("code") in _SIGN_IN_CODES:
                raise failure(message, code=error["code"])
            raise AppServerUnavailable(plain(message) or "the app-server did not start a session",
                                       lasting=error.get("code") in _PROTOCOL_CODES)
        self.session_id = (((result.get("state") or {}).get("session") or {}).get("id")) or ""
        if not self.session_id:
            raise AppServerUnavailable("the app-server returned no session ID")
        if tuple(tools) != (NO_TOOLS,):
            # Without this a quick model answers before the tool server is
            # attached. A slow one is waited for again as the turn starts, and
            # one that never comes is a warning there (see ``updates``).
            try:
                self._ask("session/ready/wait", {"sessionId": self.session_id, "integrations": True},
                          timeout=_ATTACH_SECONDS)
            except CliSessionError:
                if self.session.returncode is not None:
                    raise
        if effort:
            # Only a level the model lists: Vibe sends any other word as written.
            result, error = self._ask("runtime/read", {"sessionId": self.session_id})
            runtime = {} if error is not None else result.get("runtime") or result
            chosen = (runtime.get("config") or {}).get("activeModel") or {}
            if effort != chosen.get("thinking") and effort in (chosen.get("thinkingLevels") or ()):
                self._ask("config/model/write", {"sessionId": self.session_id, "reasoningEffort": effort,
                                                 "sessionOnly": True})

    def prompt(self, content) -> None:
        """Start a turn."""
        self.ended = None
        result, error = self._ask("turn/start", {"sessionId": self.session_id, "message": blocks(content)})
        if error is not None:
            raise failure(error.get("message"), code=error.get("code"))
        self.turn_id = (result.get("turn") or {}).get("id") or ""
        if not self.turn_id:
            raise VibeError("Vibe did not start the turn.")

    def steer(self, content) -> bool:
        """Add the user's words to the running turn; the model reads them at its next step."""
        if self.ended is not None or not self.turn_id:
            return False
        _, error = self._ask("turn/steer", {"sessionId": self.session_id, "expectedTurnId": self.turn_id,
                                            "message": blocks(content)})
        return error is None

    def answer(self, identifier, allow) -> bool:
        """Settle the approval a call is waiting for."""
        callback = self.asks.pop(identifier, None)
        if callback is None:
            return False
        _, error = self._ask("callback/result", {"sessionId": self.session_id, "result": {
            "callbackId": callback,
            "output": {"type": "approval", "decision": {"type": "approve" if allow else "deny"}}}})
        return error is None

    def cancel(self) -> None:
        """Ask Vibe to stop without waiting: the process is torn down next."""
        self.session.send(json.dumps({"jsonrpc": "2.0", "id": next(self.session._ids), "method": "turn/interrupt",
                                      "params": {"sessionId": self.session_id, "expectedTurnId": self.turn_id}}))

    def interrupt(self, seconds) -> bool:
        """Stop the running turn; True once Vibe has settled it."""
        if self.ended is None:
            self._ask("turn/interrupt", {"sessionId": self.session_id, "expectedTurnId": self.turn_id})
        limit = time.monotonic() + seconds
        while self.ended is None and time.monotonic() < limit and not getattr(self.session, "_eof", False):
            for _ in self.updates(timeout=0.2):
                if self.ended is not None:
                    break
        return self.ended is not None

    def account(self) -> dict:
        """The signed-in account's plan and budget, or {}. The reply also previews the key: never log it."""
        try:
            result, error = self._ask("account/read", {"sessionId": self.session_id}, timeout=10)
        except CliSessionError:
            return {}
        return {} if error is not None else result.get("account") or {}

    # -- events ---------------------------------------------------------

    def updates(self, *, timeout):
        """This session's news as plain events, until ``timeout`` passes quietly.

        ``("text", s)`` and ``("thought", s)`` are the reply and the reasoning
        as written; ``("call", id, name, arguments)`` a tool call Vibe
        announced, ``("ask", id, name)`` its request for permission and
        ``("settled", id)`` its end; ``("search", id, action, results)`` Vibe's
        own web search, with None for results while it runs; ``("status", s)``
        a notice worth showing; ``("end",)`` the end of the turn.
        """
        for item in self.session.events(timeout=timeout):
            if not isinstance(item, dict) or "method" not in item:
                continue
            method, params = item["method"], item.get("params") or {}
            if method == "callback/call" and "id" in item:
                yield from self._asked(item["id"], params.get("callback") or {})
                continue
            if "id" in item:
                self.session.send(json.dumps({"jsonrpc": "2.0", "id": item["id"], "error": {
                    "code": "method_not_found", "message": "Method not available"}}))
                continue
            if params.get("sessionId") not in (None, self.session_id):
                continue
            if method == "history/entryAdded":
                yield from self._added(params.get("entry") or {})
            elif method == "history/entryUpdated":
                yield from self._updated(params.get("entryId"), params.get("patch") or [])
            elif method == "session/statsUpdated":
                self._counted(params.get("stats") or {})
            elif method == "turn/retrying":
                detail = plain(params.get("detail"), 80)
                yield "status", f"The Mistral API stream failed ({detail or params.get('category')}); Vibe is retrying."
            elif method == "warning":
                warning = params.get("warning") or {}
                if warning.get("code") == "integrations_unavailable" and f"'{SERVER_NAME}'" in str(warning.get("message")):
                    raise ToolsMissing("Connection failed between Vibe and the host's tools, so the request was stopped before it ran.")
            elif method == "turn/completed":
                turn = params.get("turn") or {}
                if turn.get("id") in (None, self.turn_id):
                    self.ended = turn
                    self.asks.clear()
                    yield ("end",)

    def _asked(self, request_id, callback):
        identifier, entry = callback.get("callbackId"), callback.get("relatedEntryId") or callback.get("callbackId")
        self.session.send(json.dumps({"jsonrpc": "2.0", "id": request_id,
                                      "result": {"callbackId": identifier, "accepted": True}}))
        effect = (callback.get("detail") or {}).get("effect") or {}
        name = effect.get("toolName")
        if not isinstance(identifier, str) or not isinstance(entry, str):
            return
        self.asks[entry] = identifier
        if entry not in self._effects:
            yield from self._announce(entry, effect)
        yield "ask", entry, name

    def _announce(self, identifier, detail):
        name, arguments = detail.get("toolName"), detail.get("input")
        self._effects[identifier] = {"detail": detail, "state": {}}
        if isinstance(name, str) and name.startswith(_SEARCH_GROUP):
            yield "search", identifier, _query(detail), None
        else:
            yield "call", identifier, name, dict(arguments) if isinstance(arguments, dict) else {}

    def _added(self, entry):
        identifier, kind = entry.get("id"), entry.get("type")
        if kind == "message" and entry.get("role") == "assistant" or kind == "reasoning":
            self._texts[identifier] = (kind, [])
            text = entry.get("text") if kind == "reasoning" else _joined(entry.get("content"))
            yield from self._wrote(identifier, text or "")
        elif kind == "effect" and identifier not in self._effects:
            yield from self._announce(identifier, entry.get("detail") or {})
            self._effects[identifier]["state"] = entry.get("state") or {}

    def _wrote(self, identifier, text):
        kind, written = self._texts[identifier]
        if text:
            written.append(text)
            yield ("thought" if kind == "reasoning" else "text"), text

    def _updated(self, identifier, patch):
        if identifier in self._texts:
            for operation in patch:
                yield from self._wrote(identifier, self._more(identifier, operation))
            return
        effect = self._effects.get(identifier)
        if effect is None:
            return
        before = (effect["state"] or {}).get("status")
        for operation in patch:
            _patch(effect, operation)
        after = (effect["state"] or {}).get("status")
        if after == before or after not in {"completed", "failed", "cancelled", "skipped"}:
            return
        self.asks.pop(identifier, None)
        if str((effect["detail"] or {}).get("toolName")).startswith(_SEARCH_GROUP):
            yield "search", identifier, _query(effect["detail"]), _sources(effect["detail"], effect["state"].get("output"))
        else:
            yield "settled", identifier

    def _more(self, identifier, operation) -> str:
        """The text one patch operation adds to an entry; a rewrite of written text adds nothing."""
        parts, value = _pointer(operation.get("path")), operation.get("value")
        if operation.get("op") == "append" and parts[-1:] == ["text"]:
            return str(value or "")
        if operation.get("op") not in {"add", "replace"}:
            return ""
        written = "".join(self._texts[identifier][1])
        if parts == ["content"]:
            whole = _joined(value)
        elif parts[-1:] == ["text"] and parts[:2] in (["text"], ["content", "0"]):
            whole = str(value or "")
        elif parts[:1] == ["content"] and len(parts) == 2 and isinstance(value, dict) and operation["op"] == "add":
            return ("\n\n" if written else "") + str(value.get("text") or "")
        else:
            return ""
        return whole[len(written):] if whole.startswith(written) else ""

    # -- tokens ---------------------------------------------------------

    def _counted(self, stats):
        totals = tuple(stats.get(key) for key in ("sessionPromptTokens", "sessionCompletionTokens", "sessionCachedTokens"))
        if all(type(value) is int and value >= 0 for value in totals):
            self._totals = totals
        if type(stats.get("contextTokens")) is int and stats["contextTokens"] > 0:
            self._context = stats["contextTokens"]

    def usage(self, *, context=False) -> dict:
        """What the model used since the last call of this, exactly; zeros for a leg that asked it nothing."""
        event = spent(self._totals, self._reported, self._context if context else 0)
        self._reported = self._totals
        return event


def spent(totals, reported, context=0) -> dict:
    """A usage event for the growth between two readings of a session's (prompt, completion, cached) totals.

    ``context`` is the size of the last request's conversation. The sum over
    a leg's requests is what it cost, not how full the window is."""
    prompt, completion, cached = (max(0, now - before) for now, before in zip(totals, reported))
    cached = min(cached, prompt)
    counts = {"input_tokens": prompt - cached, "output_tokens": completion}
    if cached:
        counts["cache_read_input_tokens"] = cached
    if context:
        counts["context_tokens"] = context
    return {"type": "usage", "usage": counts}


def _joined(content) -> str:
    return "\n\n".join(block.get("text") or "" for block in content or []
                       if isinstance(block, dict) and block.get("type") == "text")


def _query(detail) -> dict:
    """What a search looks for, as the action the hub relays: a query, or a page opened."""
    values = (detail or {}).get("input")
    values = values if isinstance(values, dict) else {}
    if isinstance(values.get("url"), str) and not values.get("query"):
        return {"type": "open_page", "url": values["url"][:2000]}
    return {"type": "search", "query": str(values.get("query") or "")[:500]}


def _sources(detail, output) -> list[dict]:
    """The pages a finished search found, from Vibe's own reading of it or the connector's cards."""
    if (action := _query(detail))["type"] == "open_page":
        return [{"url": action["url"], "title": ""}] if action["url"].startswith(("https://", "http://")) else []
    output = output if isinstance(output, dict) else {}
    rows = output.get("sources")
    if not isinstance(rows, list):
        cards = output.get("structuredContent") or output.get("structured_content")
        rows = list(cards.values()) if isinstance(cards, dict) else []
    found = []
    for row in rows:
        url = row.get("url") if isinstance(row, dict) else None
        if isinstance(url, str) and url.startswith(("https://", "http://")):
            found.append({"url": url, "title": str(row.get("title") or "")[:300]})
    return found[:20]


def blocks(content) -> list[dict]:
    """Prompt content (text, or the ACP blocks cli_images builds) as app-server blocks."""
    if isinstance(content, str):
        return [{"type": "text", "text": content}]
    result = []
    for index, block in enumerate(content, 1):
        if block.get("type") == "image":
            media = block["mimeType"]
            result.append({"type": "image", "attachment": {
                "alias": f"image-{index}.{media.rsplit('/', 1)[-1]}", "mimeType": media,
                "source": {"kind": "inline", "data": block["data"]}}})
        else:
            result.append({"type": "text", "text": block["text"]})
    return result


# ---------------------------------------------------------------------------
# One leg
# ---------------------------------------------------------------------------


def _note(server, event, names, calls, *, search=False) -> None:
    """Record a host call Vibe announced, and settle a permission it asks for.

    A host call keeps its approval open, which stops its program's clock,
    until :func:`deliver` has the host's result. What is not a host call is
    refused, except Vibe's web search when the request allows it.
    """
    kind, identifier, name = event[:3]
    if kind == "call":
        host = names.get(name)
        if host is not None:  # else Vibe's own tool: denied by policy, or its search and programs
            calls[identifier] = {"type": "tool_call", "id": identifier, "name": host, "input": event[3]}
    elif identifier not in calls:
        server.answer(identifier, search and str(name).startswith(_SEARCH_GROUP))


def read_leg(server, names, deadline, *, runaway, bridge=None, hold=None, state=None, search=False, chat=False):
    """Stream one leg of the running turn as adapter events.

    ``names`` maps the qualified names Vibe uses to host tools. Without
    ``bridge`` the first host call ends the step and the next step replays the
    conversation. With one the leg ends when Vibe waits for the host: on a
    call's approval, or on the bridge for a call Vibe made without asking.
    One announced but not yet waiting stays on ``state.queued`` for the next leg.
    """
    calls = dict(state.queued) if bridge is not None else {}
    last_call = time.monotonic()
    tail, unchecked = "", 0
    while (remaining := deadline - time.monotonic()) > 0 and not getattr(server.session, "_eof", False):
        for event in server.updates(timeout=min(1 if bridge is None else _NEXT_SECONDS if calls else 0.2, remaining)):
            kind = event[0]
            if kind == "text":
                tail = (tail + event[1])[-2048:]
                unchecked += len(event[1])
                if unchecked >= _RUNAWAY_STEP:
                    unchecked = 0
                    if message := runaway(tail):
                        yield {"type": "error", "code": "vibe_runaway_output", "message": message}
                        return
                yield {"type": "text_delta", "text": event[1]}
            elif kind == "thought":
                yield {"type": "thinking_delta", "text": event[1]}
            elif kind == "status":
                yield {"type": "status", "text": event[1]}
            elif kind == "search":
                _, identifier, action, results = event
                yield {"type": "web_search", "id": identifier, **(
                    {"status": "in_progress"} if results is None else
                    {"status": "completed", "action": action, "results": results})}
            elif kind in {"call", "ask"}:
                _note(server, event, names, calls, search=search)
                if bridge is None:
                    if calls:
                        yield server.usage(context=chat)
                        yield from calls.values()
                        yield {"type": "message_stop", "stop_reason": "tool_use"}
                        return
                elif len(calls) > MAX_CALLS_PER_TURN:
                    yield {"type": "error", "message": "Vibe sent an invalid host tool batch."}
                    return
                elif event[1] in calls:
                    last_call = time.monotonic()
                    if event[1] in server.asks:
                        break  # Vibe says little more until this is answered
            elif kind == "settled":
                calls.pop(event[1], None)  # ended inside Vibe without reaching the host
            elif kind == "end":
                yield server.usage(context=chat)
                turn = server.ended or {}
                if turn.get("status") == "failed":
                    error = turn.get("error") or {}
                    details = error.get("details") if isinstance(error.get("details"), dict) else {}
                    raise failure(error.get("message"), code=error.get("code"), status=details.get("httpStatus"),
                                  reason=details.get("reason"), budget=lambda: server.account().get("budget"))
                if turn.get("status") == "interrupted":
                    raise VibeError("Vibe cancelled the request.")
                if calls:
                    yield {"type": "error", "message": "Vibe finished before Provider Hub could confirm its waiting host call."}
                    return
                if state is not None:
                    state.queued = {}
                yield {"type": "message_stop", "stop_reason": "max_tokens" if turn.get("stopReason") == "length" else "end_turn"}
                return
        held = {identifier for identifier in calls if identifier in server.asks}
        quiet = time.monotonic() - last_call
        if not calls or not held and quiet < _QUIET_SECONDS or getattr(server.session, "returncode", None) is not None:
            continue
        approved = {identifier: call for identifier, call in calls.items() if identifier not in held}
        arrived = frozenset()
        if approved:
            status, arrived = bridge.bind_arrived(approved, list(approved))
            if status == "conflict":
                yield {"type": "error", "message": "Vibe's MCP call did not match its announcement."}
                return
            if len(arrived) < len(approved) and (quiet < 1 or not arrived and not held):
                bridge.wait(0.02)
                continue
        handed = {identifier: call for identifier, call in calls.items() if identifier in arrived or identifier in held}
        state.queued = {identifier: call for identifier, call in calls.items() if identifier not in handed}
        hold(handed)
        yield server.usage(context=chat)
        yield from handed.values()
        yield {"type": "message_stop", "stop_reason": "tool_use"}
        return
    if deadline - time.monotonic() <= 0:
        try:
            server.cancel()
        except Exception:  # noqa: BLE001 - the child is torn down next anyway
            pass
    raise VibeError("Vibe closed the session or did not finish before the request deadline.")


def deliver(server, bridge, calls, results, deadline, *, queued=None) -> bool:
    """Give the waiting program the host's ``results``; False when it can no longer take them.

    Each call is approved now, and must reach the bridge with the arguments
    the host has already run: anything else is refused.
    """
    for identifier in [identifier for identifier in results if identifier in server.asks]:
        if not server.answer(identifier, True):
            return False
    known = {identifier: call for identifier, call in {**(queued or {}), **calls}.items() if identifier not in server.asks}
    limit = min(deadline, time.monotonic() + _ARRIVE_SECONDS)
    while True:
        status, arrived = bridge.bind_arrived(known, list(known))
        if status == "conflict":
            return False
        if arrived >= set(results):
            return all(bridge.deliver(identifier, result) for identifier, result in results.items())
        if time.monotonic() >= limit or getattr(server.session, "returncode", None) is not None:
            return False
        bridge.wait(0.05)


def moved_on(server, names, calls, state, *, search=False) -> bool:
    """Whether the turn went on without the host's results.

    A call held at its approval cannot be passed by. One Vibe ran without
    asking is cancelled when its program's time is up. A call announced since
    the handoff belongs to the same program and joins ``state.queued``.
    """
    if server.ended is not None:
        return True
    if all(identifier in server.asks for identifier in calls):
        return False
    for event in server.updates(timeout=0.02):
        if event[0] in {"call", "ask"}:
            _note(server, event, names, state.queued, search=search)
        elif event[0] != "status":
            return True
    return False
