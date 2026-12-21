"""Idle eviction for the models Ollama keeps resident after a turn.

Ollama's scheduler holds a model in memory for five minutes after the
request that loaded it — ``keep_alive`` defaults to ``5m``, and the daemon
re-arms that lease at the end of every turn. Inside one conversation that
is exactly right: a steer, a queued message or an immediate follow-up
finds the weights already loaded. Once the conversation is finished it is
the opposite. An abandoned 30B model holds its memory for five more
minutes, and a session that moves between local models leaves each one
resident behind it until the daemon is restarted.

``keep_alive`` is a native-API field, and the two endpoints this hub
actually talks to are compatibility layers: Anthropic Messages at
``/v1/messages`` and OpenAI Responses at ``/v1/responses``. Neither maps
it — a ``/v1/messages`` request carrying ``keep_alive: "90s"`` still
leaves the runner at the daemon default (checked against Ollama 0.33.3).
The lease has to be set through a separate native call instead, once the
turn's own upstream connection is closed so the daemon cannot re-arm the
default behind it.

That is all this module does. After a turn on an Ollama route it asks the
daemon which models are resident and, when the turn's model is one of
them, POSTs ``/api/generate`` with no prompt and the configured
``keep_alive``. The daemon answers ``done_reason: "load"`` in a few
milliseconds without generating a token and re-arms that runner's expiry
to the hub's lease. Eviction itself stays the daemon's own job, which is
what makes the lease outlive the hub: a hub that is quit or crashes
between turns has already handed the runner its short expiry.

The residency check is not an optimisation. A no-prompt ``/api/generate``
against a model that is *not* loaded is a preload — it would pull the
weights into memory, the exact opposite of the point — so a model the
daemon does not report is left alone. Cloud-tagged models never appear
there, so they are skipped for free, and so is a model another client
already unloaded.

Nothing here is allowed to fail a turn. The client has been answered by
the time it runs, so a daemon that is slow, wedged or gone is reported as
"unreachable" and forgotten.
"""
from __future__ import annotations

import http.client
import ipaddress
import json
import os
import threading
import urllib.parse
from pathlib import Path

#: The lease handed to a model the hub has just used, in seconds, when the
#: connection does not name its own. It equals the daemon's native keep_alive
#: default (five minutes), so inside a conversation the hub is behavior-neutral:
#: any follow-up within five minutes of the last turn lands on warm weights
#: exactly as it would against a bare daemon, and an abandoned conversation
#: still gives its memory back on the daemon's own schedule instead of being
#: pinned. A shorter or longer lease stays the connection's choice
#: (``idle_unload_seconds``), not the module's.
DEFAULT_LEASE_SECONDS = 300

#: Ollama reads a negative keep_alive as "never expire". Kept as a named
#: value because it is the one setting that switches idle eviction off
#: without the hub having to stop managing the lease.
KEEP_RESIDENT = -1

#: A day. Not a daemon limit — a bound on what the settings file can ask
#: for, so a typo cannot pin a model for a month while still reading like
#: an ordinary duration.
MAX_LEASE_SECONDS = 86_400

#: Best effort, after the client already has its answer: a wedged daemon
#: costs one handler thread this long and nothing else.
TRANSPORT_TIMEOUT = 5

#: How long an inference request to the local daemon may stay silent.
#: Ollama sends no byte - not even response headers - until it has read the
#: whole prompt, and a cold read of a deep thread is slow on local hardware
#: (179K tokens at ~480 tokens/s on an M1 Max is over six minutes; the old
#: 120 s Chat read timeout cut it off at 57K, 21 Dec 2026). A model reloaded
#: by an idle lease, a Team member whose slot another member took, or a
#: switch into a bigger thread all start cold. Stop still cancels at once:
#: it closes the socket rather than waiting on this.
PREFILL_TIMEOUT_SECONDS = 1800

#: The Chat client's read timeout to the gateway on an Ollama route. Longer
#: than the gateway's own wait on the daemon, so a daemon that never answers
#: is reported by the gateway with a reason rather than as a bare timeout.
CLIENT_TIMEOUT_SECONDS = PREFILL_TIMEOUT_SECONDS + 60

#: The state file that remembers each model's loaded context window.
RUNTIME_CONTEXT_FILE = "ollama-runtime-context.json"


def lease_seconds(connection) -> int:
    """The keep_alive this connection hands its models, in seconds."""
    value = (connection or {}).get("idle_unload_seconds")
    return DEFAULT_LEASE_SECONDS if value is None else int(value)


def canonical_model(model: str) -> str:
    """``gemma3`` -> ``gemma3:latest``; an explicit tag is left alone.

    The daemon reports resident models by their canonical ``name:tag``.
    A route may carry either form, and a namespace (``hf.co/user/model``)
    may contain slashes but never a tag, so only the last segment decides.
    """
    if not isinstance(model, str) or not model.strip():
        return ""
    model = model.strip()
    return model if ":" in model.rpartition("/")[2] else model + ":latest"


def daemon_url(base_url: str, path: str) -> str:
    """Join a validated loopback daemon base with a native API path.

    Settings validation already constrains the Ollama base to loopback
    HTTP, but this module builds its own requests rather than inheriting a
    planned one, so it repeats the check instead of trusting its caller.
    """
    parsed = urllib.parse.urlsplit(base_url or "")
    if parsed.scheme != "http" or not parsed.hostname:
        raise ValueError("The Ollama daemon is addressed over loopback HTTP.")
    if not ipaddress.ip_address(parsed.hostname).is_loopback:
        raise ValueError("The Ollama daemon must be a loopback address.")
    return f"{parsed.scheme}://{parsed.netloc}{path}"


def resident_models(base_url: str, *, transport) -> set[str]:
    """Canonical names of the models the daemon currently holds in memory."""
    return _resident_names(_running(base_url, transport=transport))


def _running(base_url: str, *, transport):
    return transport({"method": "GET", "url": daemon_url(base_url, "/api/ps"),
                      "headers": {"Accept": "application/json"}, "body": None})


def _resident_names(raw) -> set[str]:
    resident = set()
    for entry in (raw or {}).get("models", []) or []:
        if not isinstance(entry, dict):
            continue
        # name and model are the same string in practice; both are read so
        # a daemon that fills only one still matches.
        for field in ("name", "model"):
            named = canonical_model(entry.get(field) or "")
            if named:
                resident.add(named)
    return resident


def resident_contexts(raw) -> dict[str, int]:
    """The context window each resident model was loaded with.

    ``/api/ps`` reports ``context_length`` per runner (Ollama 0.40.25). It
    is the window the daemon actually allocated - the app's context slider,
    ``OLLAMA_CONTEXT_LENGTH`` or a Modelfile ``num_ctx`` - and it is often far
    below the model's declared maximum that ``/api/show`` reports. Past it the
    daemon trims the prompt silently instead of refusing it.
    """
    contexts = {}
    entries = raw.get("models") if isinstance(raw, dict) else None
    for entry in entries if isinstance(entries, list) else []:
        if not isinstance(entry, dict):
            continue
        value = entry.get("context_length")
        if type(value) is not int or value <= 0:
            continue
        for field in ("name", "model"):
            named = canonical_model(entry.get(field) or "")
            if named:
                contexts[named] = value
    return contexts


def running_contexts(base_url: str, *, transport) -> dict[str, int]:
    """The loaded context of every model the daemon currently holds."""
    return resident_contexts(_running(base_url, transport=transport))


def serving_context(base_url: str, model: str, *, transport) -> int | None:
    """The context ``/api/show`` says the daemon will serve for ``model``.

    Ollama 0.40 reports ``serving_context_length`` even while the model is
    not resident, which is the window a cold load will use. Older daemons
    omit it, and cloud routes are not the daemon's to size.
    """
    wanted = canonical_model(model)
    if not wanted or cloud_model(wanted):
        return None
    raw = transport({"method": "POST", "url": daemon_url(base_url, "/api/show"),
                     "headers": {"Content-Type": "application/json", "Accept": "application/json"},
                     "body": {"model": wanted}})
    value = raw.get("serving_context_length") if isinstance(raw, dict) else None
    return value if type(value) is int and value > 0 else None


def cloud_model(model: str) -> bool:
    """Whether an Ollama tag names a cloud model rather than local weights."""
    tag = canonical_model(model).rpartition(":")[2]
    return tag == "cloud" or tag.endswith("-cloud")


def with_runtime_context(spec: dict, observed) -> dict:
    """Bound an Ollama route's window by the context its runner was loaded with.

    ``context`` becomes the smaller of the declared and loaded windows, so
    compaction and the request limit both work to what the daemon will keep;
    ``runtime_context`` records the same value, as for the CLI routes.
    """
    if not isinstance(spec, dict) or type(observed) is not int or observed <= 0:
        return spec
    declared = spec.get("context")
    effective = min(declared, observed) if type(declared) is int and declared > 0 else observed
    if spec.get("context") == effective and spec.get("runtime_context") == effective:
        return spec
    return {**spec, "context": effective, "runtime_context": effective}


class RuntimeContexts:
    """The loaded context of each Ollama model, as last seen after a turn.

    Persisted so a fresh gateway (or a model that has since been evicted)
    still compacts to the window the daemon will load it with next time,
    instead of the model's far larger declared maximum. Every post-turn
    ``/api/ps`` refreshes it, so a changed daemon setting is followed on the
    next turn in either direction.
    """

    def __init__(self, root):
        self.path = Path(root) / RUNTIME_CONTEXT_FILE
        self.lock = threading.Lock()
        self.values = {}
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            raw = {}
        if isinstance(raw, dict):
            self.values = {canonical_model(key): value for key, value in raw.items()
                           if canonical_model(key) and type(value) is int and value > 0}

    def get(self, model: str):
        with self.lock:
            return self.values.get(canonical_model(model))

    def snapshot(self) -> dict[str, int]:
        with self.lock:
            return dict(self.values)

    def observe(self, contexts: dict[str, int]) -> None:
        # Serialize the memory update and the file write together: two
        # observations must not persist in reverse order and restore a stale
        # window after a restart.
        with self.lock:
            changed = {key: value for key, value in contexts.items() if self.values.get(key) != value}
            if not changed:
                return
            self.values.update(changed)
            values = dict(self.values)
            try:
                if self.path.is_symlink():
                    return
                self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                temporary = self.path.with_name(self.path.name + f".{os.getpid()}.{threading.get_ident()}.tmp")
                fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "w", encoding="utf-8") as stream:
                    json.dump(values, stream, sort_keys=True)
                os.replace(temporary, self.path)
            except OSError:
                pass


def release(base_url: str, model: str, seconds: int, *, transport, observe=None) -> str:
    """Re-lease one resident model, and report what was done to it.

    ``absent`` means the daemon is not holding the model — a cloud route,
    an already-evicted runner, or a turn that never reached the weights.
    Those are left untouched precisely because the same call would load
    them. ``unreachable`` is the daemon failing to answer, which is not
    this hub's emergency: the runner keeps whatever expiry it had.

    ``observe`` receives each resident model's loaded context window from
    the same ``/api/ps`` answer; see ``RuntimeContexts``.
    """
    wanted = canonical_model(model)
    if not wanted:
        return "absent"
    try:
        running = _running(base_url, transport=transport)
        if observe is not None:
            observe(resident_contexts(running))
        if wanted not in _resident_names(running):
            return "absent"
        transport({"method": "POST", "url": daemon_url(base_url, "/api/generate"),
                   "headers": {"Content-Type": "application/json", "Accept": "application/json"},
                   "body": {"model": wanted, "keep_alive": int(seconds)}})
    except (OSError, ValueError, TypeError, KeyError):
        return "unreachable"
    if seconds < 0:
        return "pinned"
    return "unloaded" if seconds == 0 else "leased"


def http_transport(timeout: int = TRANSPORT_TIMEOUT):
    """The daemon transport used in production: loopback, short, closed.

    Kept behind the same injectable contract the rest of the module takes
    so tests never open a socket, and deliberately not the gateway's
    pooled upstream path: an inference connection's minutes-long timeout
    is the wrong budget for a housekeeping call the client is no longer
    waiting on.
    """
    def transport(plan):
        parsed = urllib.parse.urlsplit(plan["url"])
        connection = http.client.HTTPConnection(parsed.hostname, parsed.port or 11434, timeout=timeout)
        try:
            body = plan.get("body")
            encoded = json.dumps(body).encode() if body is not None else None
            connection.request(plan.get("method", "GET"), parsed.path, encoded, plan.get("headers", {}))
            response = connection.getresponse()
            # A 404 is an ordinary answer here (the model was removed
            # between the turn and this call), so the status is read
            # rather than raised on, and only a body worth parsing is.
            raw = response.read(65536)
            if response.status != 200 or not raw:
                return {}
            return json.loads(raw)
        finally:
            connection.close()
    return transport
