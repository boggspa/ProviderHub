"""Stored OpenAI background responses for an opt-in Astra Chat turn."""
from __future__ import annotations

from datetime import datetime, timezone
import re
import threading
import time

from bridge_core import BridgeError, atomic_json, private_directory, read_json


EFFORT = "persistent"
TURN_SECONDS = 24 * 60 * 60
MAX_OUTPUT = 128_000
ACTIVE = {"queued", "in_progress"}
ROUND_ID = re.compile(r"[a-f0-9]{32}")
RESPONSE_ID = re.compile(r"resp_[A-Za-z0-9_-]{1,200}")
MODEL_ID = re.compile(r"gpt-6\.3-astra(?:-\d{4}-\d{2}-\d{2})?")
_journal_lock = threading.Lock()


class RetryablePollError(BridgeError):
    pass


def supported(model):
    return isinstance(model, str) and MODEL_ID.fullmatch(model) is not None


def requested(payload):
    output = payload.get("output_config")
    return isinstance(output, dict) and output.get("effort") == EFFORT


def _path(root, round_id):
    if not isinstance(round_id, str) or not ROUND_ID.fullmatch(round_id):
        raise BridgeError("Persistent reasoning requires a valid Chat round.")
    directory = root / "persistent-responses"
    private_directory(directory)
    return directory / (round_id + ".json")


def _check_owner(record, owner):
    if record.get("owner") != owner:
        raise BridgeError("This Persistent response belongs to a different chat or OpenAI account.")


def _response_id(record):
    value = record.get("response")
    if isinstance(value, str) and RESPONSE_ID.fullmatch(value):
        return value
    raise BridgeError("The Persistent request was interrupted before OpenAI returned a response ID. Send a new message to start a new run.")


def _continue(body, record):
    """Carry only new inputs after the last acknowledged native tool calls."""
    call_ids = record.get("calls") or []
    items = body["input"]
    if record.get("cancelled") or not call_ids:
        raise BridgeError("This Persistent response has no pending tool calls.")
    positions = [index for index, item in enumerate(items)
                 if item.get("type") == "function_call" and item.get("call_id") in call_ids]
    if [items[index]["call_id"] for index in positions] != call_ids:
        raise BridgeError("The Persistent tool history changed. Send a new message to start a new run.")
    fresh = items[positions[-1] + 1:]
    results = [item.get("call_id") for item in fresh if item.get("type") == "function_call_output"]
    if len(results) != len(call_ids) or set(results) != set(call_ids) or any(item.get("type") == "function_call" for item in fresh):
        raise BridgeError("Persistent reasoning requires each pending tool result exactly once.")
    body.update(previous_response_id=_response_id(record), input=fresh)


def _deadline(output):
    for item in reversed(output):
        if item.get("type") != "reasoning_deadline":
            continue
        value = item.get("deadline")
        try:
            if isinstance(value, str):
                return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc).timestamp()
            if type(value) in (int, float):
                return datetime.fromtimestamp(value, timezone.utc).timestamp()
        except (ValueError, OverflowError, OSError):
            pass
    return None


class BackgroundResponse:
    def __init__(self, root, body, round_id, previous, owner):
        self.root = root
        self.path = _path(root, round_id)
        self.round_id = round_id
        self.previous = previous
        self.owner = owner
        self.body = dict(body)

    def _request_body(self, prior):
        body = {**self.body, "background": True, "store": True, "stream": False,
                "reasoning": {"summary": "auto", "experimental": {"persistent": {"deadline": "24h"}}},
                "tools": [*(self.body.get("tools") or []), {"type": "clock"}]}
        # With previous_response_id, OpenAI requires instructions on every leg.
        items = body["input"]
        if items and items[0].get("role") == "system":
            body["instructions"] = "\n".join(part["text"] for part in items[0]["content"])
            body["input"] = items[1:]
        if prior:
            _continue(body, prior)
        return body

    def _save(self, record, **fields):
        record.update(fields)
        atomic_json(self.path, record)

    def cancel(self, request):
        with _journal_lock:
            record = read_json(self.path, {"owner": self.owner})
            _check_owner(record, self.owner)
            self._save(record, cancelled=True)
        if record.get("response") and not record.get("terminal"):
            request("POST", "/" + _response_id(record) + "/cancel")

    def record_usage(self, record_usage):
        with _journal_lock:
            record = read_json(self.path)
            if not record.get("usage_recorded"):
                record_usage()
                self._save(record, usage_recorded=True)

    def run(self, request, emit, disconnected, *, poll_interval=10):
        # The journal is claimed before creating paid work. If a process dies
        # before receiving the ID, reconnecting cannot submit a second job.
        with _journal_lock:
            record = read_json(self.path)
            if record:
                _check_owner(record, self.owner)
                if record.get("cancelled"):
                    raise InterruptedError("Stopped")
                response_id = _response_id(record)
            else:
                if disconnected.is_set():
                    raise BrokenPipeError()
                prior = read_json(_path(self.root, self.previous)) if self.previous else None
                if prior is not None:
                    _check_owner(prior, self.owner)
                body = self._request_body(prior)
                record = {"owner": self.owner, "deadline": (prior or {}).get("deadline") or time.time() + TURN_SECONDS}
                self._save(record)
                response_id = None

        def retrieve():
            for attempt in range(6):
                try:
                    return request("GET", "/" + response_id)
                except RetryablePollError:
                    if attempt == 5:
                        raise
                    if disconnected.wait(min(2 ** attempt, 15)):
                        raise BrokenPipeError() from None

        if response_id:
            response = retrieve()
        else:
            response = request("POST", "", body)
            response_id = _response_id({"response": response.get("id")})
            with _journal_lock:
                record = read_json(self.path)
                self._save(record, response=response_id)
                cancelled = record.get("cancelled")
            if cancelled:
                request("POST", "/" + response_id + "/cancel")
                raise InterruptedError("Stopped")

        shown_deadline = None
        while True:
            if response.get("id") != response_id:
                raise BridgeError("OpenAI returned an unexpected Persistent response ID.")
            output = response.get("output") or []
            cutoff = _deadline(output)
            if cutoff and cutoff != shown_deadline:
                with _journal_lock:
                    record = read_json(self.path)
                    self._save(record, deadline=cutoff)
                stamp = datetime.fromtimestamp(cutoff, timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
                emit({"type": "provider_hub_status", "text": f"Astra’s Persistent reasoning deadline is {stamp}."})
                shown_deadline = cutoff
            status = response.get("status")
            if status not in ACTIVE:
                break
            if disconnected.wait(poll_interval):
                raise BrokenPipeError()
            if time.time() > record["deadline"] + 900:
                self.cancel(request)
                raise BridgeError("OpenAI did not return a final Persistent response after the deadline.")
            response = retrieve()

        if status == "cancelled":
            raise InterruptedError("Stopped")
        calls = [item.get("call_id") for item in output if item.get("type") == "function_call"]
        if any(not isinstance(call_id, str) or not call_id for call_id in calls) or len(set(calls)) != len(calls):
            raise BridgeError("OpenAI returned invalid Persistent tool call IDs.")
        with _journal_lock:
            record = read_json(self.path)
            if record.get("cancelled"):
                raise InterruptedError("Stopped")
            self._save(record, terminal=True, calls=calls if status == "completed" else [])
        reason = (response.get("incomplete_details") or {}).get("reason")
        if reason == "reasoning_deadline_exceeded":
            raise BridgeError("Astra reached its Persistent reasoning deadline. Send a new message to start a fresh window.")
        if status != "completed" and (status != "incomplete" or calls):
            raise BridgeError("OpenAI did not complete the Persistent response. No pending tool was executed.")
        return response
