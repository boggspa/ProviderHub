"""Muse Code CLI as a hub MODEL ROUTE (local-only, default-off experiment).

Route 2 — CLI-as-transport. The vendor CLI owns and refreshes its own login.
This module NEVER reads, copies, or refreshes a credential file: it never
touches ``~/.muse``, the Keychain, or ``META_API_KEY``. There is no read-only
auth-status subcommand to ask, so :func:`auth_state` reports ``"unsupported"``
rather than guessing.

These routes are deliberately **pure text-in/text-out** so they behave like
model routes instead of delegatory headless agents. The desktop harness owns
the tool loop; if this route also ran tools, every tool call would be executed
twice against two different views of the world. The whole built-in tool set is
switched off with the flags Muse actually exposes (below), and no auto-approve
flag is ever constructed — ``_FORBIDDEN_FLAGS`` is asserted against inside
``build_argv`` so a future edit cannot introduce one quietly.

Transport: one-shot ``muse exec --json`` with NDJSON streaming. The prompt
travels via ``--prompt-file <temp file>`` — never as a positional argument and
never on stdin. This is the one place where evidence overrides the shared
Claude template: ``muse exec`` has no stdin-prompt mode, and ``--image`` is a
repeatable (variadic) flag that would swallow anything that follows it on the
command line. The conversation is stateless: history is rendered into the
prompt itself, so nothing depends on ``resume``/session ids, and
``--no-session-log`` keeps the CLI from writing a session the hub cannot
resume anyway.

``SYSTEM_PROMPT_TRANSPORT`` says where the harness system prompt goes, so the
hub can wire providers generically: ``"prompt"`` here, because ``muse exec``
exposes no system-prompt flag (verified against ``muse exec --help``).

Live evidence (Muse Code 1.3.0, ``1.3.0-R3401.1``, binary at ``~/.local/bin/muse``):

* ``muse exec --help`` — ``--json`` emits JSONL on stdout; ``--prompt-file
  <PATH>`` reads the prompt from a file; ``--reasoning-effort`` accepts exactly
  the full desktop ladder ``none|minimal|low|medium|high|xhigh|max|ultra``
  (default ``high``); safety flags include ``--disable-shell``,
  ``--disable-write``, ``--disable-web-tools``, ``--no-foreign-personal-context``,
  ``--approval-judge <off|on>``, ``--no-session-log``, ``--yolo``,
  ``--disable-approval``, ``--disable-sandbox``, ``--approval-mode``.
* ``muse exec --json --provider echo "prompt"`` completes rc 0 and emits MSP
  JSONL on stdout; diagnostics ("muse: workspace root ...") go to **stderr**.
  The final record is ``payload_type: "run.terminal.completed"`` with
  ``payload.kind == "run_terminal"``, ``payload.terminal == "completed"``,
  ``payload.text`` carrying the full answer and ``payload.reason`` null.
  Streaming text arrives as ``payload_type: "run.output.delta"``
  (``payload.kind == "run_output_delta"``, ``payload.text``).
  The enclosing ``stream`` identifies the session; ``payload.run_stream``
  (``{kind: "run", id: <command UUID>}``) identifies the owning run. The
  first ``session.run.linked`` announces it, before ``run.lifecycle.started``,
  deltas, and the terminal. The echo delta carries no phase/channel field.
* TMPDIR/workspace invariant (reproduced live on the real binary): ``muse exec
  --help`` also exposes ``--workspace <PATH>`` ("Root policy-gated workspace
  tools at PATH"). muse defaults its workspace root to cwd and derives a
  process-lifetime tool-output root from ``$TMPDIR``
  (``$TMPDIR/tbh-process-lifetime-memory-<random>``). With cwd == TMPDIR root
  (``/var/folders/<xx>/<id>/T``) a turn fails rc 1 with
  exactly ``runtime host failed to start: TMPDIR '...' produced process-lifetime
  tool-output root '.../tbh-process-lifetime-memory-LW4UHV' inside the
  configured workspace or repository``, because the output root is a child of
  the TMPDIR workspace. The same argv with cwd set to a fresh subdirectory of
  TMPDIR completes rc 0 (``muse: workspace root: ... (cwd default)``), and
  adding ``--workspace <subdir>`` while cwd stays TMPDIR root also completes
  rc 0 (``muse: workspace root: ... (explicit)``). :func:`run_turn` therefore
  pins both ``cwd`` and ``--workspace`` to a private per-turn ``mkdtemp``
  directory, so the TMPDIR-derived output root is always a sibling of the
  workspace, never a child, for any inherited cwd.
* ``printf 'hi' | muse exec --json`` (no positional) prints ``missing prompt``
  and exits 2, and ``--prompt-file -`` errors ("failed to read --prompt-file -"):
  the prompt is neither stdin nor positional; ``--prompt-file <real file>`` is
  the only non-argv channel. Verified working with a real temp file.
* ``muse auth --help`` — only ``auth set``; ``muse auth status`` -> "expected
  ``auth set``" (rc 2); ``muse login --help`` — takes no arguments;
  ``muse logout`` only removes a credential. No read-only status subcommand.
* ``muse schema generate-json-schema`` (offline) — the serve-protocol schema
  documents the exact handshake and query shapes: ``initialize`` params require
  ``clientInfo`` (``name`` matching ``^[a-z0-9_]+$``, plus ``version``); the
  ``initialized`` client-to-server notification carries no params;
  ``model/list`` params accept only an optional ``sessionId``; and
  ``ModelListResult`` is ``{providerId, profileId, source, models[]}`` with each
  ``ModelCatalogEntry`` carrying ``modelId``, ``displayLabel``, ``contextLimit``,
  ``outputLimit``, ``description``, ``isDefault``, ``isActive``, ``cost``,
  ``releaseDate``. No cursor paging exists in v1.
* Live serve probe — ``muse serve --disable-shell --disable-write`` on stdio,
  driven with ``StdioSession``: ``initialize`` (clientInfo name
  ``provider_hub_muse_cli``) answered with ``serverInfo {name:"muse",
  version:"1.3.0"}`` and ``schema {version:1, fingerprint:<sha256>}``; after
  ``initialized``, ``model/list`` returned ``providerId:"meta"``,
  ``profileId:"tbh"``, ``source:"providerCatalog"`` and four visible rows:
  ``muse-spark-1.3``, ``muse-spark-1.3-contributor`` (default),
  ``muse-spark-1.2``, ``muse-spark-1.2-contributor`` — all ``contextLimit``
  1007997 / ``outputLimit`` 128000. ``muse export --help`` says reasoning is
  "verbatim encrypted".

Inferred (NOT verified live): the real ``meta`` provider's streaming text also
uses ``run.output.delta`` (confirmed only with ``echo``). The offline echo run
does not establish Meta's phase/channel or plaintext reasoning vocabulary;
encrypted reasoning in an export does not establish what a live stream may
contain. Stop reasons come from the terminal body's ``terminal`` field, with
the ``run.terminal.*`` suffix as a fallback: ``completed``/``failed``/``cancelled``
(matching the schema's ``TurnTerminal`` enum).
"""
from __future__ import annotations

import json
import os
import re
import shutil
import sqlite3
import subprocess
import tempfile
import time
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Iterable, Iterator

from cli_session import CliSessionError, StdioSession, minimal_env, resolve_binary
from cli_lifecycle import cleanup_after_exit
from cli_tool_call import OPEN_SENTINEL, TOOL_RESULTS_KEY, TRANSCRIPT_HEADER, transcript_footer
from cli_images import write_images

try:  # Repo-native effort ladder; degrade to a local copy if unavailable.
    from effort_map import map_effort as _map_effort
except Exception:  # pragma: no cover - defensive import guard
    _map_effort = None


class MuseCliAgentError(RuntimeError):
    """The Muse Code CLI route could not be described, resolved, or driven."""


# ---------------------------------------------------------------------------
# Provider identity
# ---------------------------------------------------------------------------

PROVIDER_ID = "muse"
PROVIDER_NAME = "Muse (Muse Code CLI)"
TRANSPORT = "exec"
BINARY_NAMES = ("muse",)

# Where the harness system prompt is delivered. "flag" => build_argv emits it;
# "prompt" => the CLI has no such flag and it is folded into the stdin/prompt
# text. muse exec has no system-prompt flag, so the prompt is the only channel.
SYSTEM_PROMPT_TRANSPORT = "prompt"
EARLY_STRUCTURED_REPLY = True
IMAGE_TRANSPORT = "image_files"
VERIFIED_IMAGE_MODELS = frozenset({"muse-spark-1.3"})

# Real installs live outside the default PATH on this machine (~/.local/bin).
_EXTRA_BIN_DIRS = ("~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin")

# ---------------------------------------------------------------------------
# Safety invariants
# ---------------------------------------------------------------------------

# Never constructed, never forwarded, asserted against in build_argv.
# ``--approval-mode`` is forbidden wholesale because its ``never`` value is an
# auto-approve escape hatch and the split-on-"=" assert must catch both the
# ``--approval-mode never`` and ``--approval-mode=never`` spellings.
_FORBIDDEN_FLAGS = frozenset({
    "--yolo",
    "--disable-approval",
    "--disable-sandbox",
    "--approval-mode",
})

# The read-only posture. These are the real tool-stripping flags muse exec
# exposes (verified with `muse exec --help` and one live echo run). Approval
# stays at its default (on-request, fail-closed in headless mode) and the LLM
# approval judge is switched off so no Prompt-bound call is silently approved.
READ_ONLY_FLAGS = (
    "--disable-shell",
    "--disable-write",
    "--disable-web-tools",
    "--no-foreign-personal-context",
    "--approval-judge", "off",
    "--no-session-log",
)

# Variadic/repeatable: run_turn appends ``--prompt-file <path>`` after
# build_argv's output, so a repeatable flag must never appear here or it would
# swallow the ``--prompt-file`` value.
_VARIADIC_TOOL_FLAGS = ("--image",)

# ---------------------------------------------------------------------------
# Models and effort
# ---------------------------------------------------------------------------

# muse exec --reasoning-effort accepts exactly the full desktop ladder
# (verified against `muse exec --help` and the closed enum in the exported
# MSP schema). No aliasing is needed: every canonical rank maps to itself.
MUSE_EFFORTS = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
MUSE_EFFORT_ALIASES = {rank: rank for rank in MUSE_EFFORTS}

# LIVE-VERIFIED SEED, NOW A FALLBACK. catalogue() drives `muse serve` model/list
# over stdio (see below) and returns the installed CLI's own rows. These ids
# were captured from that live probe on Muse Code 1.3.0 (providerId "meta",
# profileId "tbh", source "providerCatalog") and are kept as the seed the hub
# falls back to when the serve probe is unavailable. Reasoning effort is a
# CLI-level flag accepting the full desktop ladder, so every model advertises
# it; the documented default is "high".
KNOWN_MODELS = (
    # Muse Code 1.4.6-R6000.1 model/list, captured 2026-10-12. These are
    # CLI limits rather than the API's documented 1,048,576-token window.
    # Live discovery remains authoritative for subscription availability.
    {"id": "muse-wonder-1.0",
     "display_name": "muse-wonder-1.0",
     "reasoning_levels": list(MUSE_EFFORTS),
     "default_effort": "high",
     "context": 1007997, "max_output": 128000},
    {"id": "muse-wonder-full-1.0",
     "display_name": "muse-wonder-full-1.0",
     "reasoning_levels": list(MUSE_EFFORTS),
     "default_effort": "high",
     "context": 1007997, "max_output": 128000},
    # Muse Code 1.4.14-R7309.1 model/list, captured 2026-11-10: same CLI
    # limits as Wonder. No Model API row or published card exists yet.
    {"id": "muse-ember-1.0",
     "display_name": "muse-ember-1.0",
     "reasoning_levels": list(MUSE_EFFORTS),
     "default_effort": "high",
     "context": 1007997, "max_output": 128000},
    {"id": "muse-spark-1.3",
     "display_name": "muse-spark-1.3",
     "reasoning_levels": list(MUSE_EFFORTS),
     "default_effort": "high",
     "context": 1007997, "max_output": 128000},
    {"id": "muse-spark-1.3-contributor",
     "display_name": "muse-spark-1.3-contributor",
     "reasoning_levels": list(MUSE_EFFORTS),
     "default_effort": "high",
     "context": 1007997, "max_output": 128000,
     "description": "Your content, including inter-session messages, may be "
                    "used for product improvement."},
    {"id": "muse-spark-1.2",
     "display_name": "muse-spark-1.2",
     "reasoning_levels": list(MUSE_EFFORTS),
     "default_effort": "high",
     "context": 1007997, "max_output": 128000},
    {"id": "muse-spark-1.2-contributor",
     "display_name": "muse-spark-1.2-contributor",
     "reasoning_levels": list(MUSE_EFFORTS),
     "default_effort": "high",
     "context": 1007997, "max_output": 128000,
     "description": "Your content, including inter-session messages, may be "
                    "used for product improvement."},
)

# MSP stdio handshake identity. clientInfo.name must match ^[a-z0-9_]+$ (the
# schema's own ClientInfo pattern), so no hyphens or dots.
_CLIENT_NAME = "provider_hub_muse_cli"
_CLIENT_VERSION = "1.3.0"

# Documented default for `muse exec --reasoning-effort` (verified --help).
_MUSE_DEFAULT_EFFORT = "high"

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

_MODEL_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:/+\-]{0,199}\Z")
_VERSION = re.compile(r"(\d+(?:\.\d+)+(?:[.\-+][0-9A-Za-z.\-+]*)?)")
_ROLES = ("user", "assistant")
_MAX_STDERR_CHARS = 2000

# ---------------------------------------------------------------------------
# Stall detection
# ---------------------------------------------------------------------------

#: Seconds a turn may go without muse printing a single stdout record before
#: the hub stops it. Headless ``muse exec`` does not fail closed on a tool
#: approval: when the model asks its native ``bash`` tool for an elevated
#: permission, the request is presented as ``human_pending`` and the run
#: waits for a person who is never there. Six Pokémon-race turns (26-27 Sep
#: 2026, muse 1.4.0-R4302.1) sat like that until CLI_TURN_TIMEOUT (1140 s)
#: SIGTERMed them, surfacing as "exited with code 143". Across the 321 runs
#: that finished on the same seats no trace gap exceeded 105 s and no whole
#: run lasted 240 s, so this bound cannot cut short a run that is working
#: even if it printed nothing until its terminal record.
STALL_SECONDS = 360.0

#: Seconds an approval wait on the turn's own run may stay unresolved.
#: Muse's reminder observer raises and at once cancels an approval on its own
#: run every turn, so a wait is only fatal once it outlives this grace.
APPROVAL_GRACE_SECONDS = 20.0

#: Length of one stdout poll window; bounds how late either check can fire.
POLL_SECONDS = 5.0

#: Faster stdout poll cadence when tailing session.jsonl for live Thinking summaries.
REASONING_POLL_SECONDS = 0.4

#: Optional override for tests so unit tests never inspect ~/.local/share/muse.
DATA_DIR: Path | None = None
_SESSION_READ_LIMIT = 512 * 1024
_MAX_SESSION_THINKING_CHARS = 24_000
_SESSION_ID_SAFE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z")
_MAX_FS_FALLBACK_DEPTH = 6
_MAX_FS_FALLBACK_VISITS = 2000

# Indirection so tests can drive a fake clock instead of sleeping.
_monotonic = time.monotonic

#: Error code for a turn stopped on a native-tool approval. cli_routes retries
#: such a turn once with a note, because nothing the host can see has run.
NATIVE_APPROVAL_CODE = "cli_native_approval"

#: Where muse 1.4 writes its per-process local trace (one cli-<uuid>.log per
#: process). The exec --json stdout never carried the approval: on 27 Sep
#: 2026 three turns stopped by the stall timer each have an
#: ``approval.requested ... tool_name="bash" presentation="human_pending"``
#: line in this log 363-366 s earlier, and the stdout check above never
#: fired. The log is a private diagnostic surface, so reading it is best
#: effort: a missing or reshaped log leaves the stall timer as the backstop.
TRACE_DIR = Path("~/.local/share/muse/local-tracing/bootstrap").expanduser()

_TRACE_FIELD = re.compile(r'(\w+)=(?:"([^"]*)"|(\S+))')

#: Longest chunk of the trace read per poll; a runaway log cannot stall the hub.
_TRACE_READ_LIMIT = 256 * 1024


class _TraceWatch:
    """Follow this turn's muse trace for approval waits on the turn's run.

    The file is bound by content, not by name or time: muse writes
    ``run_id=<command UUID>`` on every run record, and that id is the one the
    stdout ``session.run.linked`` announces, so a concurrent muse process (a
    second seat, the TUI) can never be mistaken for this one.
    """

    def __init__(self, directory: Path | None = None) -> None:
        self.directory = directory if directory is not None else TRACE_DIR
        try:
            self.before = set(os.listdir(self.directory))
        except OSError:
            self.before = None  # No trace directory: stay inert.
        self.path: Path | None = None
        self.offset = 0
        self.partial = ""
        self.next_poll = 0.0

    def poll(self, run_id: str | None, state: "_TurnState") -> None:
        if self.before is None or not run_id:
            return
        # At most once a second: a burst of stdout deltas must not become a
        # burst of directory scans while the file is still unbound.
        now = _monotonic()
        if now < self.next_poll:
            return
        self.next_poll = now + 1.0
        try:
            if self.path is None:
                self._bind(run_id)
                if self.path is None:
                    return
            with self.path.open("r", encoding="utf-8", errors="replace") as handle:
                handle.seek(self.offset)
                chunk = handle.read(_TRACE_READ_LIMIT)
                self.offset = handle.tell()
        except OSError:
            return
        lines = (self.partial + chunk).split("\n")
        self.partial = lines.pop()
        for line in lines:
            _trace_approval(line, run_id, state)

    def _bind(self, run_id: str) -> None:
        needle = f"run_id={run_id}"
        for name in sorted(set(os.listdir(self.directory)) - self.before):
            candidate = self.directory / name
            try:
                with candidate.open("r", encoding="utf-8", errors="replace") as handle:
                    head = handle.read(_TRACE_READ_LIMIT)
            except OSError:
                continue
            if needle in head and 'mode="exec"' in head:
                self.path = candidate
                return


def _trace_approval(line: str, run_id: str, state: "_TurnState") -> None:
    """Fold one trace line into the turn's approval wait, like _approval_record."""
    if 'event="approval.' not in line:
        return
    fields = {key: quoted if quoted else bare for key, quoted, bare in _TRACE_FIELD.findall(line)}
    if fields.get("run_id") != run_id:
        return
    action = fields.get("pending_action_id") or ""
    if fields.get("event") == "approval.requested" and fields.get("presentation") == "human_pending":
        if state.approval_wait is None:
            state.approval_since = _monotonic()
        state.approval_wait = (fields.get("tool_name") or "a native tool", action)
    elif fields.get("event") == "approval.decided" and state.approval_wait is not None \
            and (not action or action == state.approval_wait[1]):
        state.approval_wait = None
        state.approval_since = None


def _wants_reasoning_summaries(request: dict) -> bool:
    if request.get("chat_reasoning_summaries") is not True:
        return False
    thinking = request.get("thinking")
    if isinstance(thinking, dict) and (
        thinking.get("type") == "disabled" or thinking.get("display") == "omitted"
    ):
        return False
    return True


def _muse_data_dir(env: dict[str, str] | None = None) -> Path:
    if DATA_DIR is not None:
        return Path(DATA_DIR)
    xdg = (env or {}).get("XDG_DATA_HOME") or os.environ.get("XDG_DATA_HOME")
    if isinstance(xdg, str) and xdg.strip():
        return Path(xdg.strip()).expanduser() / "muse"
    return Path("~/.local/share/muse").expanduser()


class _MuseReasoningProjector:
    """Project Muse session.jsonl reasoning summaries as display-only deltas.

    Muse Code writes readable reasoning summaries to ``session.jsonl`` as
    ``runtime.session`` events with ``kind`` in
    ``("reasoning_summary_delta", "reasoning_summary_committed")``, separately
    from exec stdout and encrypted ``reasoning_committed`` records. Only the
    provider's readable summary text is projected; raw reasoning and ciphertext
    are never read or emitted.
    """

    def __init__(self) -> None:
        self.summaries: dict[tuple[str, str | None, str], dict] = {}
        self.emitted_any = False
        self.emitted_chars = 0
        self.last_identity: tuple[str, str | None, str] | None = None
        self.last_part: int | None = None

    def _emit_chunk(self, text: str, *, separate: bool) -> list[dict]:
        remaining = _MAX_SESSION_THINKING_CHARS - self.emitted_chars
        if remaining <= 0 or not text:
            return []
        chunk = (("\n\n" if separate and self.emitted_any else "") + text)[:remaining]
        if not chunk:
            return []
        self.emitted_chars += len(chunk)
        self.emitted_any = True
        return [{"type": "thinking_delta", "text": chunk,
                 "thinking_kind": "summary", "display_only": True}]

    def ingest(self, envelope: Any, *, expected_run_id: str | None = None) -> list[dict]:
        if not isinstance(envelope, dict) or envelope.get("payload_type") != "runtime.session":
            return []
        stream = envelope.get("stream")
        stream_id = stream.get("id") if isinstance(stream, dict) else None
        if not isinstance(stream_id, str) or not stream_id:
            return []
        payload = envelope.get("payload")
        if not isinstance(payload, dict):
            return []
        run_id = payload.get("run_id")
        if not isinstance(run_id, str) or not run_id:
            run_id = None
        if expected_run_id and run_id and run_id != expected_run_id:
            return []
        event = payload.get("event")
        if not isinstance(event, dict):
            return []
        kind = event.get("kind")
        committed = kind == "reasoning_summary_committed"
        if not committed and kind != "reasoning_summary_delta":
            return []
        message_id = event.get("message_id")
        if not isinstance(message_id, str) or not message_id:
            return []
        text = event.get("text")
        if not isinstance(text, str):
            return []
        part = event.get("summary_index", 0)
        if not committed and (type(part) is not int or part < 0):
            return []

        identity = (stream_id, run_id, message_id)
        entry = self.summaries.get(identity)
        if entry is None:
            entry = {"parts": {}, "emitted_parts": {}, "seen": set(),
                     "completed": False, "last_part": None}
            self.summaries[identity] = entry
        if entry["completed"]:
            return []
        env_id = envelope.get("id")
        if isinstance(env_id, str) and env_id:
            if env_id in entry["seen"]:
                return []
            entry["seen"].add(env_id)

        if not committed:
            entry["parts"][part] = entry["parts"].get(part, "") + text
            full_part = entry["parts"][part]
            already = entry["emitted_parts"].get(part, "")
            if not already and not full_part.strip():
                return []
            delta = full_part[len(already):]
            if not delta:
                return []
            entry["emitted_parts"][part] = full_part
            entry["last_part"] = part
            separate = self.last_identity != identity or self.last_part != part
            events = self._emit_chunk(delta, separate=separate)
            if events:
                self.last_identity = identity
                self.last_part = part
            return events

        entry["completed"] = True
        if not text.strip():
            return []
        ordered = [entry["parts"][idx] for idx in sorted(entry["parts"]) if entry["parts"][idx].strip()]
        accumulated = "\n\n".join(ordered)
        accumulated_single = "\n".join(ordered)
        if accumulated and (text == accumulated or text.strip() == accumulated.strip()
                            or text.strip() == accumulated_single.strip()):
            return []
        if accumulated and text.startswith(accumulated):
            suffix = text[len(accumulated):]
            if not suffix:
                return []
            separate = self.last_identity != identity
            events = self._emit_chunk(suffix, separate=separate)
        else:
            events = self._emit_chunk(text, separate=True)
        if events:
            self.last_identity = identity
            self.last_part = entry["last_part"]
        return events


class _SessionReasoningWatch:
    """Resolve and byte-offset-tail one Muse turn's durable session.jsonl."""

    def __init__(self, session_id: str, data_dir: Path) -> None:
        self.session_id = session_id
        self.data_dir = Path(data_dir)
        self.path: Path | None = None
        self.offset = 0
        self.partial = ""
        self.last_stat: tuple[int, int, int] | None = None
        self.next_resolve = 0.0
        self.projector = _MuseReasoningProjector()

    @staticmethod
    def _safe_session_id(value: str | None) -> str | None:
        if not isinstance(value, str) or not _SESSION_ID_SAFE.fullmatch(value) or ".." in value:
            return None
        return value

    def _resolve_for_id(self, session_id: str) -> Path | None:
        sid = self._safe_session_id(session_id)
        if sid is None:
            return None
        try:
            data_resolved = self.data_dir.resolve()
        except OSError:
            return None
        sessions_root = self.data_dir / "sessions"
        # 1. Fast UTC date-partition check (covers midnight crossings without SQLite or walking).
        now = datetime.now(timezone.utc)
        for offset_days in (0, -1, 1):
            day = now + timedelta(days=offset_days)
            candidate = sessions_root / f"{day.year:04d}" / f"{day.month:02d}" / f"{day.day:02d}" / sid / "session.jsonl"
            try:
                if candidate.is_file() and candidate.resolve().is_relative_to(data_resolved):
                    return candidate
            except OSError:
                continue
        # 2. Read-only session-index.db lookup (never holds a write lock against Muse WAL).
        db_path = self.data_dir / "session-index.db"
        if db_path.is_file():
            for uri in (f"file:{db_path}?mode=ro&immutable=1", f"file:{db_path}?mode=ro"):
                conn = None
                try:
                    conn = sqlite3.connect(uri, uri=True, timeout=0.5)
                    row = conn.execute(
                        "SELECT session_log_path FROM sessions WHERE session_id = ? LIMIT 1",
                        (sid,),
                    ).fetchone()
                    if row and isinstance(row[0], str) and row[0].strip():
                        candidate = Path(row[0].strip())
                        if candidate.is_file() and candidate.resolve().is_relative_to(data_resolved):
                            return candidate
                    break
                except (sqlite3.Error, OSError):
                    continue
                finally:
                    if conn is not None:
                        try:
                            conn.close()
                        except sqlite3.Error:
                            pass
        # 3. Depth-capped filesystem fallback matching parent dir == sid.
        try:
            if not sessions_root.is_dir():
                return None
            sessions_resolved = sessions_root.resolve()
        except OSError:
            return None
        stack: list[tuple[Path, int]] = [(sessions_root, 0)]
        visits = 0
        while stack:
            directory, depth = stack.pop()
            visits += 1
            if visits > _MAX_FS_FALLBACK_VISITS:
                return None
            try:
                with os.scandir(directory) as entries:
                    items = list(entries)
            except OSError:
                continue
            for entry in items:
                try:
                    if entry.is_dir(follow_symlinks=False):
                        entry_path = Path(entry.path)
                        if entry.name == sid:
                            candidate = entry_path / "session.jsonl"
                            if candidate.is_file() and candidate.resolve().is_relative_to(sessions_resolved):
                                return candidate
                        if depth + 1 <= _MAX_FS_FALLBACK_DEPTH:
                            stack.append((entry_path, depth + 1))
                except OSError:
                    continue
        return None

    def _resolve_path(self, state: "_TurnState") -> Path | None:
        candidates = [self.session_id]
        if state.session_id and state.session_id not in candidates:
            candidates.append(state.session_id)
        for sid in candidates:
            found = self._resolve_for_id(sid)
            if found is not None:
                return found
        return None

    def _read_lines(self, path: Path, *, include_partial: bool = False, max_chunks: int = 1) -> list[str]:
        try:
            info = path.stat()
        except OSError:
            return []
        sig = (info.st_size, info.st_mtime_ns, info.st_ino)
        if sig == self.last_stat and self.offset >= info.st_size and not (include_partial and self.partial.strip()):
            return []
        if info.st_size < self.offset:
            self.offset = 0
            self.partial = ""
        lines: list[str] = []
        for _ in range(max_chunks):
            if info.st_size <= self.offset:
                break
            try:
                with path.open("rb") as handle:
                    handle.seek(self.offset)
                    raw = handle.read(_SESSION_READ_LIMIT)
                    self.offset += len(raw)
            except OSError:
                return lines
            if not raw:
                break
            chunk = raw.decode("utf-8", "replace")
            parts = (self.partial + chunk).split("\n")
            self.partial = parts.pop()
            lines.extend(parts)
        self.last_stat = sig
        if include_partial and self.partial.strip():
            try:
                json.loads(self.partial)
            except ValueError:
                pass
            else:
                lines.append(self.partial)
                self.partial = ""
        return lines

    def poll(self, state: "_TurnState", *, force: bool = False) -> list[dict]:
        if state.run_id is None and not force:
            return []
        if self.path is None:
            if not force:
                now = _monotonic()
                if now < self.next_resolve:
                    return []
                self.next_resolve = now + 0.25
            self.path = self._resolve_path(state)
            if self.path is None:
                return []
        events: list[dict] = []
        for line in self._read_lines(self.path, include_partial=force, max_chunks=8 if force else 1):
            text = line.strip()
            if not text:
                continue
            try:
                envelope = json.loads(text)
            except ValueError:
                continue
            events.extend(self.projector.ingest(envelope, expected_run_id=state.run_id))
        return events


def _validate_model(model: Any) -> str:
    if not isinstance(model, str) or not model.strip():
        raise MuseCliAgentError("a non-empty model id is required")
    candidate = model.strip()
    if not _MODEL_ID.match(candidate):
        raise MuseCliAgentError(f"refusing suspicious model id {model!r}")
    return candidate


def _validate_effort(effort: Any) -> str | None:
    """Normalize a harness effort rank onto one muse actually accepts."""
    if effort is None:
        return None
    if not isinstance(effort, str) or not effort.strip():
        raise MuseCliAgentError(f"refusing suspicious effort {effort!r}")
    requested = effort.strip()
    if _map_effort is not None:
        mapped = _map_effort(requested, MUSE_EFFORTS, MUSE_EFFORT_ALIASES)
        if mapped:
            return mapped
    alias = MUSE_EFFORT_ALIASES.get(requested.casefold())
    if alias:
        return alias
    raise MuseCliAgentError(
        f"effort {requested!r} is not servable by {PROVIDER_NAME}; "
        f"expected one of {', '.join(MUSE_EFFORTS)}"
    )


def _assert_safe(argv: Iterable[str]) -> list[str]:
    """Fail closed if an auto-approve flag ever reaches argv construction."""
    materialized = [str(item) for item in argv]
    offenders = [item for item in materialized
                 if item in _FORBIDDEN_FLAGS
                 or item.split("=", 1)[0] in _FORBIDDEN_FLAGS]
    if offenders:
        raise MuseCliAgentError(
            "refusing to build argv containing auto-approve flag(s): "
            + ", ".join(sorted(set(offenders)))
        )
    return materialized


# ---------------------------------------------------------------------------
# Capture plumbing (discover / auth_state / catalogue)
# ---------------------------------------------------------------------------

def _default_capture(argv, *, timeout=30, stdin=None):
    """One-shot bounded subprocess using a minimal environment."""
    try:
        completed = subprocess.run(
            [str(item) for item in argv],
            capture_output=True,
            text=True,
            timeout=float(timeout),
            input=stdin,
            env=minimal_env(),
        )
    except subprocess.TimeoutExpired as exc:
        raise CliSessionError(
            f"{Path(str(argv[0])).name} timed out after {timeout}s"
        ) from exc
    except OSError as exc:
        raise CliSessionError(
            f"could not run {Path(str(argv[0])).name}: {exc}"
        ) from exc
    return completed


def _coerce_result(result: Any) -> tuple[int | None, str, str]:
    """Normalize whatever a capture callable returned into (rc, out, err)."""
    if result is None:
        return None, "", ""
    if isinstance(result, dict):
        rc = result.get("returncode", result.get("rc", result.get("exit_code")))
        return (rc if isinstance(rc, int) else None,
                str(result.get("stdout") or ""),
                str(result.get("stderr") or ""))
    if isinstance(result, (tuple, list)):
        padded = list(result) + [None, "", ""]
        rc = padded[0]
        return (rc if isinstance(rc, int) else None,
                str(padded[1] or ""), str(padded[2] or ""))
    rc = getattr(result, "returncode", None)
    return (rc if isinstance(rc, int) else None,
            str(getattr(result, "stdout", "") or ""),
            str(getattr(result, "stderr", "") or ""))


def _invoke(capture, argv, *, timeout=30, stdin=None) -> tuple[int | None, str, str]:
    """Call an injected capture, adapting to whichever kwargs it accepts."""
    runner = capture or _default_capture
    materialized = [str(item) for item in argv]
    kwargs: dict[str, Any] = {}
    try:
        import inspect

        signature = inspect.signature(runner)
        accepts_var_kw = any(
            p.kind is inspect.Parameter.VAR_KEYWORD
            for p in signature.parameters.values()
        )
        declared = set(signature.parameters)
        if accepts_var_kw or "timeout" in declared:
            kwargs["timeout"] = timeout
        if stdin is not None:
            for name in ("stdin", "input", "prompt"):
                if accepts_var_kw or name in declared:
                    kwargs[name] = stdin
                    break
    except (TypeError, ValueError):
        kwargs = {"timeout": timeout}
        if stdin is not None:
            kwargs["stdin"] = stdin
    return _coerce_result(runner(materialized, **kwargs))


def _resolve_binary() -> str | None:
    extra = tuple(str(Path(item).expanduser()) for item in _EXTRA_BIN_DIRS)
    return resolve_binary(BINARY_NAMES, extra_dirs=extra)


def _parse_version(text: str) -> str | None:
    match = _VERSION.search(text or "")
    return match.group(1) if match else None


# ---------------------------------------------------------------------------
# Public read-only surface
# ---------------------------------------------------------------------------

def discover(*, capture=None) -> dict:
    """Report whether the CLI is installed and which version it claims."""
    binary = _resolve_binary()
    if not binary:
        return {"installed": False, "binary": None, "version": None}
    version = None
    try:
        rc, out, err = _invoke(capture, [binary, "--version"], timeout=30)
        if rc in (0, None):
            version = _parse_version(out) or _parse_version(err)
    except Exception:
        # A binary that cannot report a version is still installed; the hub
        # shows it as such and the failure surfaces at turn time instead.
        version = None
    return {"installed": True, "binary": binary, "version": version}


def auth_state(*, capture=None) -> dict:
    """Report the auth posture, which Muse Code does not expose read-only.

    Verified live: ``muse auth`` only offers ``auth set``, ``muse login`` is an
    interactive browser flow that takes no arguments, and ``muse logout`` only
    removes a credential. There is no ``auth status`` / ``login status`` /
    ``whoami`` to ask, so we report ``"unsupported"`` rather than guessing —
    this route is default-off and a wrong ``"missing"`` would look like a broken
    login.
    """
    binary = _resolve_binary()
    if not binary:
        return {"state": "missing",
                "detail": "the muse CLI is not installed or not on PATH"}
    return {"state": "unsupported",
            "detail": "Muse Code exposes no read-only auth-status subcommand; "
                      "the CLI owns and refreshes its own login"}


def _bounded_timeout(value, *, default, minimum=1.0):
    try:
        budget = float(value)
    except (TypeError, ValueError):
        return float(default)
    if budget != budget or budget in (float("inf"), float("-inf")):
        return float(default)
    return max(minimum, budget)


def _serve_argv(binary=None) -> list[str]:
    """argv for a `muse serve` stdio host, with the tool surface stripped."""
    if not binary:
        binary = _resolve_binary()
    if not binary:
        raise MuseCliAgentError("the muse CLI was not found on PATH")
    return [str(binary), "serve", "--disable-shell", "--disable-write"]


def _result(response, *, context):
    """Unwrap a JSON-RPC response, or raise with the server's own message.

    Tolerant of both conventions a ``request()`` implementation might use —
    the bare ``result`` payload or the whole envelope — because the session
    host is a sibling module.
    """
    if isinstance(response, dict):
        error = response.get("error")
        if isinstance(error, dict) and error:
            message = error.get("message") or json.dumps(error, sort_keys=True)[:300]
            code = error.get("code")
            suffix = f" (code {code})" if code is not None else ""
            raise MuseCliAgentError(
                f"{context}: the muse runtime reported an error{suffix}: {message}")
        if "result" in response:
            result = response["result"]
            return result if isinstance(result, dict) else {}
        return response
    raise MuseCliAgentError(f"{context}: the muse runtime returned a malformed response.")


def _handshake(session, *, timeout):
    """``initialize`` then ``initialized``, exactly as the MSP schema requires.

    Schema (verified offline via `muse schema generate-json-schema`): the
    ``initialize`` request params require ``clientInfo`` (with a ``name``
    matching ``^[a-z0-9_]+$`` and a ``version``), and the ``initialized``
    client-to-server notification carries no params. Nothing here starts a
    session or a turn — model discovery is a pure query.
    """
    response = session.request(
        "initialize",
        {"clientInfo": {"name": _CLIENT_NAME, "version": _CLIENT_VERSION}},
        timeout=max(1.0, timeout),
    )
    _result(response, context="initialize")
    session.notify("initialized", {})


def _row(raw) -> dict | None:
    """One live ``model/list`` row, normalized to the hub's CLI-row dialect.

    The wire shape (MSP ``ModelCatalogEntry``, tdd SS3.10) is camelCase:
    ``modelId`` (selectable id), ``displayLabel``, ``contextLimit``,
    ``outputLimit``, ``description``, ``isDefault``, ``isActive``, ``cost``,
    ``releaseDate``. The hub dialect consumed by ``cli_routes._hub_row`` is
    snake_case: ``id``, ``display_name``, ``reasoning_levels``, ``context``,
    ``max_output``, ``description``, ``default_effort``.
    """
    if not isinstance(raw, dict):
        return None
    model_id = raw.get("modelId")
    if not isinstance(model_id, str) or not model_id.strip():
        return None
    display = raw.get("displayLabel")
    if not isinstance(display, str) or not display.strip():
        display = model_id.strip()
    row = {
        "id": model_id.strip(),
        "display_name": display,
        # Reasoning effort is a CLI-level flag (full ladder), not per-model.
        "reasoning_levels": list(MUSE_EFFORTS),
        "default_effort": _MUSE_DEFAULT_EFFORT,
    }
    context = raw.get("contextLimit")
    if isinstance(context, int):
        row["context"] = context
    output = raw.get("outputLimit")
    if isinstance(output, int):
        row["max_output"] = output
    description = raw.get("description")
    if isinstance(description, str) and description.strip():
        row["description"] = description.strip()
    return row


def _parse_model_list(rows) -> list[dict]:
    """Normalize raw ``model/list`` rows, dropping anything without a model id."""
    parsed = []
    for raw in rows or []:
        entry = _row(raw)
        if entry is not None:
            parsed.append(entry)
    return parsed


def _fetch_models(*, binary=None, spawner=None, timeout=30) -> list[dict]:
    """Drive ``model/list`` over a `muse serve` stdio host.

    model/list is a snapshot query (the MSP schema's v1 has no catalog
    subscription and no cursor paging), so one request returns every visible
    row — ``ModelListResult`` is ``{providerId, profileId, source, models[]}``
    and ``ModelListParams`` accepts only an optional ``sessionId`` (omitted so
    no session is created).
    """
    budget = _bounded_timeout(timeout, default=30)
    argv = _serve_argv(binary=binary)
    stderr = tempfile.TemporaryFile(mode="w+", encoding="utf-8")
    session = None
    try:
        session = StdioSession(
            argv,
            env=minimal_env(),
            timeout=budget,
            spawner=spawner,
            stderr=stderr,
        )
        _handshake(session, timeout=budget)
        response = session.request("model/list", {}, timeout=max(1.0, budget))
        result = _result(response, context="model/list")
        models = result.get("models")
        if not isinstance(models, list):
            raise MuseCliAgentError("the muse runtime returned an invalid model catalogue")
        return _parse_model_list(models)
    finally:
        if session is not None:
            try:
                session.close()
            except Exception:
                pass
        try:
            stderr.close()
        except Exception:
            pass


def catalogue(*, capture=None, spawner=None, timeout=30) -> tuple[list[dict], list[str]]:
    """The installed Muse Code CLI's own model rows, plus human-readable notes.

    ``spawner`` is accepted in addition to the specified ``capture``/``timeout``
    because ``model/list`` is a JSON-RPC call over a long-lived stdio session,
    which the short-lived ``capture(argv, *, timeout) -> (rc, out, err)``
    contract cannot express. ``capture`` is still honoured as the execution
    signal: when either is injected, the real PATH is not walked for the
    availability check.

    Degrades rather than raising: an absent runtime, a wedged handshake, or a
    malformed catalogue returns ``([], [reason])`` so the hub's settings pane
    can say why the row is empty.
    """
    if capture is None and spawner is None:
        if _resolve_binary() is None:
            return [], ["the muse CLI is not installed or not on PATH"]
    try:
        rows = _fetch_models(spawner=spawner, timeout=timeout)
    except MuseCliAgentError as exc:
        return [], [str(exc)]
    except CliSessionError as exc:
        return [], [f"The muse serve session failed: {exc}"]
    except Exception as exc:  # noqa: BLE001 - a catalogue probe must never raise
        return [], [f"The muse catalogue could not be read: {exc.__class__.__name__}: {exc}"]
    if not rows:
        return rows, ["Muse Code advertised no models."]
    return rows, []


# ---------------------------------------------------------------------------
# argv construction
# ---------------------------------------------------------------------------

def build_argv(model, *, effort=None, system=None, stream=True, session_log=False) -> list[str]:
    """Full argv for one ``muse exec --json`` turn. argv[0] is the bare binary.

    ``run_turn`` replaces argv[0] with the resolved absolute path and appends
    ``--workspace <private dir>`` and ``--prompt-file <temp file>`` after this
    output; keeping the name here makes this function pure and testable on a
    machine with no CLI installed. The prompt is NOT part of argv — it travels
    via ``--prompt-file`` (muse exec reads no prompt from stdin, and its
    ``--image`` flag is repeatable, so a positional prompt would be swallowable).
    ``system`` is deliberately unused: with SYSTEM_PROMPT_TRANSPORT == "prompt"
    it is folded into the prompt text by run_turn, never into argv. ``stream``
    is always effectively True — the only machine-readable mode is ``--json``.
    """
    validated_model = _validate_model(model)
    validated_effort = _validate_effort(effort)

    argv: list[str] = [BINARY_NAMES[0], "exec", "--json"]
    argv += [flag for flag in READ_ONLY_FLAGS if not (session_log and flag == "--no-session-log")]
    argv += ["--model", validated_model]
    if validated_effort:
        argv += ["--reasoning-effort", validated_effort]

    # No variadic flag may appear: run_turn appends --prompt-file after this,
    # and a repeatable flag such as --image would swallow the path that follows.
    if any(item.split("=", 1)[0] in _VARIADIC_TOOL_FLAGS for item in argv):
        raise MuseCliAgentError(
            "internal error: a variadic flag must not appear in muse argv, "
            "because run_turn appends --prompt-file after it"
        )
    return _assert_safe(argv)


# ---------------------------------------------------------------------------
# Prompt rendering
# ---------------------------------------------------------------------------

_TRANSCRIPT_HEADER = TRANSCRIPT_HEADER


def _coerce_messages(messages: Any) -> list[dict]:
    if not isinstance(messages, (list, tuple)):
        raise MuseCliAgentError("request messages must be a list")
    normalized: list[dict] = []
    for index, message in enumerate(messages):
        if not isinstance(message, dict):
            raise MuseCliAgentError(f"message {index} must be an object")
        role = message.get("role")
        if role not in _ROLES:
            raise MuseCliAgentError(
                f"message {index} has unsupported role {role!r}; "
                f"expected one of {', '.join(_ROLES)}"
            )
        content = message.get("content")
        if content is None:
            content = ""
        if not isinstance(content, str):
            content = str(content)
        normalized.append({"role": role, "content": content,
                           **({TOOL_RESULTS_KEY: True} if message.get(TOOL_RESULTS_KEY) is True else {})})
    if not any(item["role"] == "user" for item in normalized):
        raise MuseCliAgentError("request contains no user message to answer")
    return normalized


def render_prompt(messages, *, system=None) -> str:
    """Render the whole stateless conversation into one prompt text.

    Order is system, then user/assistant turns in the order given. A single
    bare user turn with no system text is passed through verbatim so the common
    case pays no framing overhead.
    """
    normalized = _coerce_messages(messages)
    system_text = system.strip() if isinstance(system, str) else ""
    if len(normalized) == 1 and not system_text:
        only = normalized[0]
        if only["role"] == "user":
            return only["content"]

    blocks = [_TRANSCRIPT_HEADER]
    if system_text:
        blocks.append(f"<system>\n{system_text}\n</system>")
    for message in normalized:
        blocks.append(
            f'<turn role="{message["role"]}">\n{message["content"]}\n</turn>'
        )
    blocks.append(transcript_footer(normalized))
    return "\n\n".join(blocks) + "\n"


# ---------------------------------------------------------------------------
# Turn execution
# ---------------------------------------------------------------------------

class _TurnState:
    """Mutable accumulation for one streamed turn."""

    def __init__(self) -> None:
        self.emitted_text = False
        self.assistant_text: list[str] = []
        self.run_id: str | None = None
        self.session_id: str | None = None
        self.result_text: str | None = None
        self.stop_reason: str | None = None
        self.failure: str | None = None
        self.raw_lines: list[str] = []
        self.stderr_handle = None
        # (tool name, pending action id) of an unresolved approval wait on
        # this turn's run, and when the hub first saw it.
        self.approval_wait: tuple[str, str] | None = None
        self.approval_since: float | None = None
        # payload_type -> count, so a stall report shows what stdout DID say.
        self.record_types: dict[str, int] = {}

    def accepts_run(self, body: dict) -> bool:
        """Correlate the body run stream, never the enclosing session stream.

        Older/minimal records without correlation remain usable until an
        explicit run is observed. After that, unscoped or other-run records
        cannot contribute output or settle this turn.
        """
        stream = body.get("run_stream")
        run_id = stream.get("id") if isinstance(stream, dict) \
            and stream.get("kind") == "run" else None
        if not isinstance(run_id, str) or not run_id:
            run_id = None
        if self.run_id is None:
            self.run_id = run_id
            return True
        return run_id == self.run_id

    def remaining_terminal_text(self) -> str:
        """Recover terminal-only text without replaying streamed text/calls."""
        streamed = "".join(self.assistant_text)
        result = self.result_text or ""
        if result.startswith(streamed):
            return result[len(streamed):]
        if not result or streamed.endswith(result):
            return ""
        # Echo's terminal is cumulative. Meta's terminal may instead contain
        # only its final message, so preserve a different final after prose.
        # A conflicting snapshot after a host handoff cannot safely be
        # appended: the route must not execute two alternative tool calls.
        if OPEN_SENTINEL in streamed:
            raise MuseCliAgentError(
                "terminal text conflicts with a streamed host tool call")
        return result

    def stderr_tail(self) -> str:
        handle = self.stderr_handle
        if handle is None:
            return ""
        try:
            handle.seek(0)
            text = handle.read()
        except Exception:
            return ""
        if isinstance(text, bytes):
            text = text.decode("utf-8", "replace")
        text = (text or "").strip()
        if not text:
            return ""
        return " | stderr: " + text[-_MAX_STDERR_CHARS:]

    def diagnostics(self) -> str:
        tail = "".join(self.raw_lines[-5:]).strip()
        if tail:
            return " | cli said: " + tail[-_MAX_STDERR_CHARS:]
        return ""

    def record_summary(self) -> str:
        if not self.record_types:
            return ""
        top = sorted(self.record_types.items(), key=lambda item: (-item[1], item[0]))[:12]
        return " | stdout records: " + ", ".join(f"{name} x{count}" for name, count in top)


def _translate(payload: Any, state: _TurnState) -> list[dict]:
    """Convert one muse exec JSONL record into zero or more route events."""
    if not isinstance(payload, dict):
        return []
    payload_type = str(payload.get("payload_type") or "")
    record_key = payload_type or "?"
    if len(state.record_types) < 64 or record_key in state.record_types:
        state.record_types[record_key] = state.record_types.get(record_key, 0) + 1
    stream = payload.get("stream")
    if (state.session_id is None and isinstance(stream, dict)
            and stream.get("kind") == "session" and isinstance(stream.get("id"), str) and stream["id"]):
        state.session_id = stream["id"]
    body = payload.get("payload")
    if not isinstance(body, dict):
        body = {}
    kind = str(body.get("kind") or "")

    # Exec announces the foreground run before its output. Keep the first
    # identity even if later records announce another (for example a child).
    if kind in {"session_run_linked", "run_started"} or payload_type in {
            "session.run.linked", "run.lifecycle.started"}:
        state.accepts_run(body)
        return []

    # Terminal run event: run.terminal.completed / .failed / .cancelled.
    if kind == "run_terminal" or payload_type.startswith("run.terminal."):
        if not state.accepts_run(body):
            return []
        terminal = str(body.get("terminal") or payload_type.removeprefix("run.terminal."))
        if terminal:
            state.stop_reason = terminal
        text = body.get("text")
        if isinstance(text, str) and text:
            state.result_text = text
        if terminal != "completed":
            detail = body.get("reason") or text or terminal
            state.failure = f"muse reported {terminal}: {detail}"
        return []

    # Streaming text: run.output.delta (payload.text is the appended fragment).
    if kind == "run_output_delta" or payload_type == "run.output.delta":
        if not state.accepts_run(body):
            return []
        text = body.get("text")
        if isinstance(text, str) and text:
            state.assistant_text.append(text)
            state.emitted_text = True
            return [{"type": "text_delta", "text": text}]
        return []

    # A native tool waiting for a human decision. Headless exec never gets
    # one, so run_turn stops the turn once the wait outlives its grace.
    approval = _approval_record(payload_type, kind, body)
    if approval is not None:
        phase, run_id, tool, action = approval
        if run_id is not None and state.run_id is not None and run_id != state.run_id:
            return []
        if phase == "started":
            if state.approval_wait is None:
                state.approval_since = _monotonic()
            state.approval_wait = (tool or "a native tool", action or "")
        elif state.approval_wait is not None and (
                not action or not state.approval_wait[1] or action == state.approval_wait[1]):
            state.approval_wait = None
            state.approval_since = None
        return []

    # Defensive only: no plaintext thinking vocabulary was observed with the
    # offline echo provider. This is not a verified Meta reasoning mapping.
    if "think" in payload_type.casefold():
        if not state.accepts_run(body):
            return []
        text = body.get("text") or body.get("thinking") or body.get("delta")
        if isinstance(text, str) and text:
            return [{"type": "thinking_delta", "text": text}]
        return []

    # Everything else is bookkeeping, never route output. In particular,
    # task.lifecycle.failed is a background sub-task failure, not a run failure:
    # the echo provider emits one and still completes successfully.
    return []


_APPROVAL_START_SUFFIXES = (".started", ".requested", ".pending")
_APPROVAL_END_SUFFIXES = (".terminal", ".decided", ".resolved", ".completed", ".cancelled", ".denied")


def _approval_record(payload_type: str, kind: str, body: dict):
    """(phase, run id, tool name, pending action id) for an approval record, else None.

    Muse's session log spells an approval wait ``approval_wait.effect.started``
    / ``.terminal`` (body kind ``approval_wait_effect``, details under
    ``record``); its trace spells it ``approval.requested`` / ``.decided``. The
    exec stream's own spelling was never captured, so both families are read.
    """
    if not (payload_type.startswith("approval") or kind.startswith("approval")):
        return None
    record = body.get("record") if isinstance(body.get("record"), dict) else {}
    record_kind = str(record.get("kind") or "")
    if payload_type.endswith(_APPROVAL_START_SUFFIXES) or record_kind == "started" \
            or kind in {"approval_requested", "approval_pending"}:
        phase = "started"
    elif payload_type.endswith(_APPROVAL_END_SUFFIXES) or record_kind in {"terminal", "decided", "resolved"} \
            or kind in {"approval_decided", "approval_resolved"}:
        phase = "ended"
    else:
        return None
    run_id = None
    for holder in (body, record):
        stream = holder.get("run_stream")
        if isinstance(stream, dict) and stream.get("kind") == "run" and isinstance(stream.get("id"), str):
            run_id = stream["id"]
            break
    if run_id is None and isinstance(body.get("run_id"), str) and body["run_id"]:
        run_id = body["run_id"]
    tool = record.get("tool_name") or body.get("tool_name")
    action = record.get("pending_action_id") or body.get("pending_action_id")
    return (phase, run_id, tool if isinstance(tool, str) else None,
            action if isinstance(action, str) else None)


def _paced_events(session, *, timeout, poll=POLL_SECONDS):
    """``_iter_events`` in short windows, plus ("quiet", None) after each
    window with nothing to read and ("deadline", None) when ``timeout`` runs out.

    The stream has ended - not gone quiet - when the session reports EOF, or,
    for a session without that flag, when a window returns well before its
    length elapsed.
    """
    deadline = _monotonic() + timeout
    while True:
        remaining = deadline - _monotonic()
        if remaining <= 0:
            yield ("deadline", None)
            return
        window = min(poll, remaining)
        started = _monotonic()
        quiet = True
        for item in _iter_events(session, timeout=window):
            quiet = False
            yield item
        eof = getattr(session, "_eof", None)
        if eof is True:
            return
        if quiet:
            if not isinstance(eof, bool) and _monotonic() - started < window / 2:
                return
            yield ("quiet", None)


def _raw_stdin(session):
    """The session's writable stdin, wherever the host happens to keep it."""
    for owner in (session, getattr(session, "_proc", None),
                  getattr(session, "process", None)):
        stdin = getattr(owner, "stdin", None)
        if stdin is not None and callable(getattr(stdin, "write", None)):
            return stdin
    return None


def _close_raw_stdin(session) -> None:
    """Signal EOF on stdin.

    muse exec reads no prompt from stdin (the prompt is in --prompt-file), so
    closing it is defensive: a child that happens to probe stdin sees EOF
    immediately instead of blocking.
    """
    stdin = _raw_stdin(session)
    close = getattr(stdin, "close", None) if stdin is not None else None
    if callable(close):
        try:
            close()
        except OSError:
            pass


def _iter_events(session, *, timeout) -> Iterator[tuple[str, Any]]:
    """Yield ("json", obj) or ("raw", line) for each stdout record.

    Tolerates a session host that yields either parsed dicts or raw strings, and
    never lets a non-JSON line abort the turn: those lines are buffered for error
    reporting instead.
    """
    for item in session.events(timeout=timeout):
        if isinstance(item, dict):
            yield "json", item
            continue
        if isinstance(item, (bytes, bytearray)):
            item = bytes(item).decode("utf-8", "replace")
        line = str(item).rstrip("\n")
        if not line.strip():
            continue
        try:
            yield "json", json.loads(line)
        except ValueError:
            yield "raw", line.strip()


def _write_prompt_file(prompt: str) -> str:
    """Write the rendered prompt to a temp file and return its path.

    muse exec reads the prompt from ``--prompt-file <path>``; the file keeps the
    prompt text out of argv (so it is neither positional-swallowable nor visible
    in ``ps``). The caller unlinks the path after the turn.
    """
    handle = tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", suffix=".txt", prefix="muse_prompt_",
        delete=False)
    try:
        payload = prompt if prompt.endswith("\n") else prompt + "\n"
        handle.write(payload)
        handle.flush()
    finally:
        handle.close()
    return handle.name


def _cleanup_prompt(path: str | None) -> None:
    if not path:
        return
    try:
        os.unlink(path)
    except OSError:
        pass


def _cleanup_workspace(path: str | None) -> None:
    """Best-effort removal of the private per-turn workspace directory.

    The directory exists only to keep muse's TMPDIR-derived tool-output root
    outside the workspace (see :func:`run_turn`), so nothing in it must survive
    the turn. ``ignore_errors=True`` keeps teardown from masking the turn's
    outcome when the CLI left a read-only file or a live handle behind.
    """
    if not path:
        return
    shutil.rmtree(path, ignore_errors=True)


def _describe(exc: BaseException, state: _TurnState | None = None,
              timeout=None) -> str:
    text = str(exc).strip() or exc.__class__.__name__
    lowered = text.casefold()
    if isinstance(exc, subprocess.TimeoutExpired) or "timed out" in lowered \
            or "timeout" in lowered:
        limit = f" after {timeout}s" if timeout else ""
        text = f"the muse CLI did not finish{limit}"
    elif isinstance(exc, CliSessionError):
        text = f"muse CLI session error: {text}"
    else:
        text = f"muse CLI turn failed: {text}"
    extra = ""
    if state is not None:
        extra = state.diagnostics() + state.stderr_tail()
    return text + extra


def run_turn(request, *, spawner=None, timeout=300) -> Iterator[dict]:
    """Stream one stateless turn as text_delta / thinking_delta / message_stop.

    Always terminates with exactly one message_stop or error event, and never
    raises: every failure mode (missing binary, bad request, CLI error result,
    non-zero exit, timeout, unparsable stream) degrades to an error event.
    """
    state = _TurnState()
    prompt_path: str | None = None
    workspace_path: str | None = None
    try:
        if not isinstance(request, dict):
            raise MuseCliAgentError("request must be an object")
        model = _validate_model(request.get("model"))
        messages = _coerce_messages(request.get("messages"))
        effort = _validate_effort(request.get("effort"))
        system = request.get("system")
        if system is not None and not isinstance(system, str):
            raise MuseCliAgentError("system must be a string or None")
        max_tokens = request.get("max_tokens")
        if max_tokens is not None and not isinstance(max_tokens, int):
            raise MuseCliAgentError("max_tokens must be an integer or None")
        if isinstance(max_tokens, int) and max_tokens <= 0:
            raise MuseCliAgentError("max_tokens must be positive")

        # The system prompt travels inside the prompt text (no system flag), so
        # it is folded here and not duplicated into argv.
        prompt = render_prompt(messages, system=system)
        wants_summaries = _wants_reasoning_summaries(request)
        argv = build_argv(model, effort=effort, system=None, stream=True,
                          session_log=wants_summaries)
        session_id = str(uuid.uuid4()) if wants_summaries else None
        if session_id:
            argv += ["--session-id", session_id]

        binary = _resolve_binary()
        if not binary:
            raise MuseCliAgentError(
                "the muse CLI was not found on PATH; install Muse Code or "
                "switch this route to API-key credentials"
            )
        argv[0] = binary

        # muse derives a process-lifetime tool-output root from TMPDIR
        # ($TMPDIR/tbh-process-lifetime-memory-<random>) and defaults its
        # workspace root to cwd. When the inherited cwd is TMPDIR itself — or
        # any ancestor of TMPDIR — that output root lands INSIDE the workspace
        # and the runtime host refuses to start ("runtime host failed to
        # start: TMPDIR ... produced ... tool-output root ... inside the
        # configured workspace or repository"). Pin both the workspace and the
        # child cwd to a fresh private directory so muse's TMPDIR-derived
        # output root is always a sibling of the workspace, never a child,
        # for ANY inherited cwd. The directory is removed after the turn.
        workspace_path = tempfile.mkdtemp(prefix="muse_ws_")
        argv += ["--workspace", workspace_path]
        if request.get("host_tool_schema"):
            schema_path = Path(workspace_path) / "host-response-schema.json"
            with schema_path.open("x", encoding="utf-8") as handle:
                schema_path.chmod(0o600)
                json.dump(request["host_tool_schema"], handle)
            # The budget is headroom for muse to settle, not permission to
            # work: a one-step cap makes it report "model did not reach a
            # terminal state within 1 step(s)" and fail runs whose handoff was
            # already generated correctly (measured on muse 1.3.0: roughly one
            # run in four). No budget stops muse from appending extra
            # schema-shaped answers about work the host has not done, so the
            # first answer is what counts - see cli_structured_reply.
            argv += ["--output-schema", str(schema_path), "--max-model-steps", "4"]

        # The prompt goes into a temp file (muse exec reads no prompt from
        # stdin); stderr goes to a temp file too, not a pipe nobody drains.
        prompt_path = _write_prompt_file(prompt)
        argv += ["--prompt-file", prompt_path]
        # Image switches come last; their bytes live only in the private
        # workspace, which is removed on success, failure, and cancellation.
        for image_path in write_images(request.get("images", []), workspace_path):
            argv += ["--image", image_path]

        state.stderr_handle = tempfile.TemporaryFile(mode="w+", encoding="utf-8")
        # Snapshot the trace directory BEFORE the spawn, so the child's own
        # trace file is one of the names that appear afterwards.
        trace = _TraceWatch()
        child_env = minimal_env()
        reasoning = (_SessionReasoningWatch(session_id, _muse_data_dir(child_env))
                     if session_id else None)
        session = StdioSession(
            argv,
            env=child_env,
            cwd=workspace_path,
            timeout=float(timeout),
            spawner=spawner,
            stderr=state.stderr_handle,
        )
    except Exception as exc:
        _cleanup_workspace(workspace_path)
        _cleanup_prompt(prompt_path)
        yield {"type": "error", "message": _describe(exc, state, timeout)}
        return

    try:
        with session:
            _close_raw_stdin(session)
            stall = min(STALL_SECONDS, float(timeout))
            last_output = _monotonic()
            poll = REASONING_POLL_SECONDS if reasoning is not None else POLL_SECONDS
            for kind, payload in _paced_events(session, timeout=timeout, poll=poll):
                if kind == "deadline":
                    yield {"type": "error", "message":
                           f"the muse CLI did not finish within {timeout:.0f}s; Provider Hub stopped it"
                           + state.diagnostics() + state.stderr_tail()}
                    return
                if kind != "quiet":
                    last_output = _monotonic()
                # stdout never carried muse 1.4's approval waits; its trace does.
                trace.poll(state.run_id, state)
                if state.approval_wait is not None and state.approval_since is not None \
                        and _monotonic() - state.approval_since >= APPROVAL_GRACE_SECONDS:
                    tool = state.approval_wait[0]
                    yield {"type": "error", "code": NATIVE_APPROVAL_CODE, "tool": tool, "message":
                           f"muse is waiting for a human approval of its native {tool} call, which this "
                           f"headless route cannot answer; Provider Hub stopped the turn after "
                           f"{APPROVAL_GRACE_SECONDS:.0f}s instead of waiting out the {timeout:.0f}s turn limit"
                           + state.stderr_tail()}
                    return
                if kind == "quiet":
                    if reasoning is not None:
                        drained = reasoning.poll(state)
                        if drained:
                            last_output = _monotonic()
                            yield from drained
                    if _monotonic() - last_output >= stall:
                        yield {"type": "error", "message":
                               f"the muse CLI printed nothing for {stall:.0f}s; Provider Hub stopped it instead "
                               f"of waiting out the {timeout:.0f}s turn limit (a native tool call waiting on an "
                               f"approval nobody can give is the known cause)"
                               + state.diagnostics() + state.record_summary() + state.stderr_tail()}
                        return
                    continue
                if kind == "raw":
                    state.raw_lines.append(payload)
                    continue
                translated = _translate(payload, state)
                if reasoning is not None:
                    force_poll = (state.stop_reason == "completed"
                                  or any(e.get("type") == "text_delta" for e in translated))
                    drained = reasoning.poll(state, force=force_poll)
                    if drained:
                        last_output = _monotonic()
                        yield from drained
                for event in translated:
                    yield event
                if state.failure:
                    yield {"type": "error", "message": state.failure}
                    return
                if state.stop_reason == "completed":
                    # The terminal event is authoritative. Waiting for stdout
                    # EOF keeps the host spinner alive during Muse shutdown.
                    remainder = state.remaining_terminal_text()
                    if remainder:
                        state.emitted_text = True
                        yield {"type": "text_delta", "text": remainder}
                    if not state.emitted_text:
                        yield {"type": "error", "message": "the muse CLI produced no output"}
                        return
                    yield {"type": "message_stop", "stop_reason": "completed"}
                    return

        returncode = getattr(session, "returncode", None)
        if isinstance(returncode, int) and returncode != 0:
            detail = f"the muse CLI exited with code {returncode}"
            yield {"type": "error", "message": detail + state.diagnostics() + state.stderr_tail()}
            return
        yield {"type": "error", "message": "the muse CLI stream ended before completing the turn"}
        return
    except Exception as exc:
        yield {"type": "error", "message": _describe(exc, state, timeout)}
        return
    finally:
        def release_files():
            _cleanup_workspace(workspace_path)
            _cleanup_prompt(prompt_path)
            if state.stderr_handle is not None:
                state.stderr_handle.close()
        cleanup_after_exit(session, release_files)
