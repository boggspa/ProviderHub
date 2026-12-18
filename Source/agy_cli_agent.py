"""AntiGravity (agy) CLI as a hub MODEL ROUTE (local-only, default-off).

Route 2 — CLI-as-transport. The agy CLI owns its Google OAuth login end to end.
This module NEVER reads, copies, or refreshes a credential file, and never
touches the Keychain. agy exposes no non-interactive auth-status verb, so
``auth_state()`` verifies access using the official ``agy models`` command.
A successful nonempty model list confirms access without reading credentials
or submitting a model turn; it does not attest to the account email.

The desktop harness owns the tool loop. Structured turns accept either agy's
schema response or a native request intercepted by a temporary PreToolUse
hook. The hook denies actions locally; after agy confirms that denial, the hub
translates the captured request into an offered desktop tool. The posture is
``--sandbox`` plus ``--mode plan`` plus ``--disable-slash-commands``, and no
auto-approve flag is ever constructed.

Worth recording, because it shaped the error handling: that posture does not
stop agy from *attempting* a tool call. Observed live on agy 1.2.7 with
``--effort high`` — the model called ``run_command``, headless mode had nobody
to prompt, the call was auto-denied, and the run still ended
``{"status":"SUCCESS","response":""}`` with ``denied_actions`` populated. So
``SUCCESS`` alone is not evidence of output. The denial is the safety property
working (fail closed, nothing executed), but a silently empty completion is not
an acceptable turn result, so run_turn converts that exact combination into an
error event. agy's own stderr suggests re-running with an auto-approve flag to
fix it; that flag is in ``_FORBIDDEN_FLAGS`` and is never forwarded.

Transport: one-shot print mode with NDJSON streaming. Two agy specifics that
differ from the other print-mode CLIs:

* ``-p``/``--print``/``--prompt`` are the SAME string flag and it takes the
  prompt as its value, so ``agy -p --output-format ...`` makes agy eat
  ``--output-format`` as the prompt and then fail. build_argv therefore passes
  no print flag at all and the prompt travels on stdin, which agy documents as
  a first-class prompt source ("Prompts are read only from -p/--print,
  -i/--prompt-interactive, or stdin"). Verified rc=0.
* Stream events are keyed ``"event"``, not ``"type"``, and reasoning is never
  streamed as text — only counted as ``thinking_tokens`` in usage.

``SYSTEM_PROMPT_TRANSPORT`` is ``"prompt"``: agy has no system-prompt flag, so
the harness system text is folded into the stdin prompt by ``render_prompt``.
"""
from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import atexit
from contextlib import nullcontext
from functools import lru_cache
from pathlib import Path
from typing import Any, Iterable, Iterator

from cli_session import CliSessionError, StdioSession, minimal_env, resolve_binary
from cli_lifecycle import cleanup_after_exit
from cli_tool_call import TOOL_RESULTS_KEY, TRANSCRIPT_HEADER, ToolCallError, transcript_footer
from cli_structured_reply import parse_reply, uses_inline_arguments
from cli_images import write_images
from agy_context import MAX_PROMPT_BYTES, ContextReads, package_prompt
from codex_session_pool import SessionPool, digest, history_blocks
from cli_conversation import Receipt, completed_delta, scope as conversation_scope
from agy_accounts import account_environment

try:  # Repo-native effort ladder; degrade to a local copy if unavailable.
    from effort_map import map_effort as _map_effort
except Exception:  # pragma: no cover - defensive import guard
    _map_effort = None


class AgyCliAgentError(RuntimeError):
    """The AntiGravity CLI route could not be described, resolved, or driven."""


# ---------------------------------------------------------------------------
# Provider identity
# ---------------------------------------------------------------------------

PROVIDER_ID = "antigravity"
PROVIDER_NAME = "AntiGravity (agy CLI)"
TRANSPORT = "print"
BINARY_NAMES = ("agy", "antigravity")

# agy exposes no system-prompt flag, so the harness system text is rendered
# into the stdin prompt instead of being passed on the command line.
SYSTEM_PROMPT_TRANSPORT = "prompt"
# Headless JSON accepts text only, but the native file reader can decode
# explicitly scoped image attachments. Keep that native operation limited to
# our own copies.
IMAGE_TRANSPORT = "scoped_image_files"
VERIFIED_IMAGE_MODELS = frozenset({"gemini-3.1-pro", "gemini-3.1-pro-low", "gemini-3.1-pro-high"})

_EXTRA_BIN_DIRS = ("~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin")

#: Optional override for tests so unit tests never inspect ~/.gemini.
BRAIN_ROOT: Path | None = None
#: Poll cadence while waiting on agy stdout so brain transcript thinking streams live.
BRAIN_POLL_SECONDS = 0.4
_MAX_BRAIN_READ_BYTES = 1024 * 1024
_MAX_BRAIN_THINKING_CHARS = 24_000
_SAFE_CONVERSATION_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z")
_monotonic = time.monotonic

# ---------------------------------------------------------------------------
# Safety invariants
# ---------------------------------------------------------------------------

_FORBIDDEN_FLAGS = frozenset({
    "--dangerously-skip-permissions",
    "--allow-dangerously-skip-permissions",
    "--always-approve",
    "--dangerously-bypass-approvals-and-sandbox",
    "--approve-for-me",
})

# The read-only posture: sandboxed, plan mode, no slash-command/skill
# expansion, and an unbounded CLI-side print timeout so OUR timeout is the only
# one that fires (a CLI-side timeout would report its own confusing failure).
READ_ONLY_FLAGS = (
    "--sandbox",
    "--mode", "plan",
    "--disable-slash-commands",
    "--input-format", "text",
    "--print-timeout", "0s",
)

# ---------------------------------------------------------------------------
# Models and effort
# ---------------------------------------------------------------------------

# Conservative fallback for unknown adjustable models. Known family rows
# override this with their own native rung, including Hydrogen's XHigh.
AGY_EFFORTS = ["low", "medium", "high"]
AGY_EFFORT_ALIASES = {
    "none": "low",
    "minimal": "low",
    "low": "low",
    "medium": "medium",
    "high": "high",
    "xhigh": "high",
    "max": "high",
    "ultra": "high",
}

# `agy models` emits ids whose trailing reasoning suffix is an EFFORT RUNG of
# one underlying model. Parse the ladder across its rows, then collapse known
# families for the picker. Real row IDs remain addressable on the wire.
_EFFORT_SUFFIXES = ("low", "medium", "high", "xhigh", "max")
_EFFORT_RANK = {rung: index for index, rung in enumerate(_EFFORT_SUFFIXES)}

# Resolve these families against this turn's account inventory. Carbon is
# intentionally absent from accounts whose CLI does not enumerate its rows.
_ACCOUNT_TIER_FAMILIES = {"gemini-4-hydrogen", "gemini-4-carbon", "gemini-4-neon", "gemini-helium"}

# ---------------------------------------------------------------------------
# Model family collapse
# ---------------------------------------------------------------------------

# agy row id -> (family_id, canonical_display_name, provider_effort_rung)
# The family_id is what the hub picker shows; the native row id is what we
# pass to --model on the wire. provider_effort_rung is the agy-native rung
# string (low/medium/high/xhigh).
_AGY_ROW_MAP: dict[str, tuple[str, str, str]] = {
    # agy 1.5.7: Hydrogen adds XHigh; Carbon exposes Low/Medium/High.
    "gemini-4-hydrogen-low":    ("gemini-4-hydrogen", "Gemini 4 Hydrogen", "low"),
    "gemini-4-hydrogen-medium": ("gemini-4-hydrogen", "Gemini 4 Hydrogen", "medium"),
    "gemini-4-hydrogen-high":   ("gemini-4-hydrogen", "Gemini 4 Hydrogen", "high"),
    "gemini-4-hydrogen-xhigh":  ("gemini-4-hydrogen", "Gemini 4 Hydrogen", "xhigh"),
    # agy 1.5.11: Neon ships as four reasoning rows (Low/Medium/High/XHigh).
    "gemini-4-neon-low":    ("gemini-4-neon", "Gemini 4 Neon", "low"),
    "gemini-4-neon-medium": ("gemini-4-neon", "Gemini 4 Neon", "medium"),
    "gemini-4-neon-high":   ("gemini-4-neon", "Gemini 4 Neon", "high"),
    "gemini-4-neon-xhigh":  ("gemini-4-neon", "Gemini 4 Neon", "xhigh"),
    # agy 1.6.0: Helium ships as four reasoning rows (Low/Medium/High/XHigh).
    "gemini-helium-low":    ("gemini-helium", "Gemini Helium", "low"),
    "gemini-helium-medium": ("gemini-helium", "Gemini Helium", "medium"),
    "gemini-helium-high":   ("gemini-helium", "Gemini Helium", "high"),
    "gemini-helium-xhigh":  ("gemini-helium", "Gemini Helium", "xhigh"),
    "gemini-4-carbon-low":    ("gemini-4-carbon", "Gemini 4 Carbon", "low"),
    "gemini-4-carbon-medium": ("gemini-4-carbon", "Gemini 4 Carbon", "medium"),
    "gemini-4-carbon-high":   ("gemini-4-carbon", "Gemini 4 Carbon", "high"),
    # Gemini 4 Argon: agy 1.3.6 exposes three native reasoning rows.
    "gemini-4-argon-low":    ("gemini-4-argon", "Gemini 4 Argon", "low"),
    "gemini-4-argon-medium": ("gemini-4-argon", "Gemini 4 Argon", "medium"),
    "gemini-4-argon-high":   ("gemini-4-argon", "Gemini 4 Argon", "high"),
    # Gemini 3.8 Flash: 3 rungs
    "gemini-3.8-flash-low":    ("gemini-3.8-flash", "Gemini 3.8 Flash", "low"),
    "gemini-3.8-flash-medium": ("gemini-3.8-flash", "Gemini 3.8 Flash", "medium"),
    "gemini-3.8-flash-high":   ("gemini-3.8-flash", "Gemini 3.8 Flash", "high"),
    # Gemini 3.7 Flash: 3 rungs
    "gemini-3.7-flash-low":    ("gemini-3.7-flash", "Gemini 3.7 Flash", "low"),
    "gemini-3.7-flash-medium": ("gemini-3.7-flash", "Gemini 3.7 Flash", "medium"),
    "gemini-3.7-flash-high":   ("gemini-3.7-flash", "Gemini 3.7 Flash", "high"),
    # Gemini 3.6 Flash: 3 rungs
    "gemini-3.6-flash-low":    ("gemini-3.6-flash", "Gemini 3.6 Flash", "low"),
    "gemini-3.6-flash-medium": ("gemini-3.6-flash", "Gemini 3.6 Flash", "medium"),
    "gemini-3.6-flash-high":   ("gemini-3.6-flash", "Gemini 3.6 Flash", "high"),
    # Gemini 3.1 Pro: 2 rungs (low, high) - note: no "medium" row exists
    "gemini-3.1-pro-low":  ("gemini-3.1-pro", "Gemini 3.1 Pro", "low"),
    "gemini-3.1-pro-high": ("gemini-3.1-pro", "Gemini 3.1 Pro", "high"),
    # Claude Opus 5.5: 3 rungs (agy 1.2.16 replaced the Opus 4.6 thinking row)
    "claude-opus-5-5-low":    ("claude-opus-5.5", "Claude Opus 5.5", "low"),
    "claude-opus-5-5-medium": ("claude-opus-5.5", "Claude Opus 5.5", "medium"),
    "claude-opus-5-5-high":   ("claude-opus-5.5", "Claude Opus 5.5", "high"),
    # Claude Sonnet 5.5: 3 rungs (replaced the Sonnet 4.6 thinking row)
    "claude-sonnet-5-5-low":    ("claude-sonnet-5.5", "Claude Sonnet 5.5", "low"),
    "claude-sonnet-5-5-medium": ("claude-sonnet-5.5", "Claude Sonnet 5.5", "medium"),
    "claude-sonnet-5-5-high":   ("claude-sonnet-5.5", "Claude Sonnet 5.5", "high"),
    # GPT-OSS: 1 rung (medium)
    "gpt-oss-120b-medium":   ("gpt-oss-120b", "GPT-OSS 120B", "medium"),
}

# Map native rung labels to canonical catalogue defaults.
_AGY_RUNG_TO_CANONICAL: dict[str, str] = {
    "low": "low",
    "medium": "medium",
    "high": "high",
}

# Reverse: canonical rank -> agy-native rung for each family.
# For families with fewer than 3 rungs, we map canonical ranks to the
# nearest available rung. This is used by build_argv to pick the native row.
_FAMILY_CANONICAL_TO_RUNG: dict[str, dict[str, str]] = {
    "gemini-4-hydrogen": {"none": "low", "minimal": "low", "low": "low",
                           "medium": "medium", "high": "high", "xhigh": "xhigh",
                           "max": "xhigh", "ultra": "xhigh"},
    "gemini-4-neon": {"none": "low", "minimal": "low", "low": "low",
                      "medium": "medium", "high": "high", "xhigh": "xhigh",
                      "max": "xhigh", "ultra": "xhigh"},
    "gemini-helium": {"none": "low", "minimal": "low", "low": "low",
                      "medium": "medium", "high": "high", "xhigh": "xhigh",
                      "max": "xhigh", "ultra": "xhigh"},
    "gemini-4-carbon": {"none": "low", "minimal": "low", "low": "low",
                         "medium": "medium", "high": "high", "xhigh": "high",
                         "max": "high", "ultra": "high"},
    "gemini-4-argon": {"none": "low", "minimal": "low", "low": "low",
                        "medium": "medium", "high": "high",
                        "xhigh": "high", "max": "high", "ultra": "high"},
    "gemini-3.8-flash": {"none": "low", "minimal": "low", "low": "low",
                         "medium": "medium", "high": "high",
                         "xhigh": "high", "max": "high", "ultra": "high"},
    "gemini-3.7-flash": {"none": "low", "minimal": "low", "low": "low",
                         "medium": "medium", "high": "high",
                         "xhigh": "high", "max": "high", "ultra": "high"},
    "gemini-3.6-flash": {"none": "low", "minimal": "low", "low": "low",
                         "medium": "medium", "high": "high",
                         "xhigh": "high", "max": "high", "ultra": "high"},
    # gemini-3.1-pro has only low and high (no medium)
    "gemini-3.1-pro": {"none": "low", "minimal": "low", "low": "low",
                        "medium": "high",  # medium -> high (nearest above)
                        "high": "high",
                        "xhigh": "high", "max": "high", "ultra": "high"},
    "claude-opus-5.5": {"none": "low", "minimal": "low", "low": "low",
                        "medium": "medium", "high": "high",
                        "xhigh": "high", "max": "high", "ultra": "high"},
    "claude-sonnet-5.5": {"none": "low", "minimal": "low", "low": "low",
                          "medium": "medium", "high": "high",
                          "xhigh": "high", "max": "high", "ultra": "high"},
    "gpt-oss-120b": {"none": "medium", "minimal": "medium", "low": "medium",
                      "medium": "medium", "high": "medium",
                      "xhigh": "medium", "max": "medium", "ultra": "medium"},
}

# Effort modes that each family advertises (canonical ranks).
_FAMILY_EFFORT_MODES: dict[str, list[str]] = {
    "gemini-4-hydrogen": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gemini-4-neon": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gemini-helium": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gemini-4-carbon": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gemini-4-argon": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gemini-3.8-flash": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gemini-3.7-flash": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gemini-3.6-flash": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gemini-3.1-pro": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "claude-opus-5.5": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "claude-sonnet-5.5": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
    "gpt-oss-120b": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
}

# Default effort for each family (canonical rank).
_FAMILY_DEFAULT_EFFORT: dict[str, str] = {
    "gemini-4-hydrogen": "medium",
    "gemini-4-neon": "medium",
    "gemini-helium": "medium",
    "gemini-4-carbon": "medium",
    "gemini-4-argon": "medium",
    "gemini-3.8-flash": "medium",
    "gemini-3.7-flash": "medium",
    "gemini-3.6-flash": "medium",
    "gemini-3.1-pro": "high",
    "claude-opus-5.5": "high",
    "claude-sonnet-5.5": "high",
    "gpt-oss-120b": "medium",
}

# Provider-native effort rungs exposed by each family (what agy accepts).
_FAMILY_PROVIDER_EFFORT_MODES: dict[str, list[str]] = {
    "gemini-4-hydrogen": ["low", "medium", "high", "xhigh"],
    "gemini-4-neon": ["low", "medium", "high", "xhigh"],
    "gemini-helium": ["low", "medium", "high", "xhigh"],
    "gemini-4-carbon": ["low", "medium", "high"],
    "gemini-4-argon": ["low", "medium", "high"],
    "gemini-3.8-flash": ["low", "medium", "high"],
    "gemini-3.7-flash": ["low", "medium", "high"],
    "gemini-3.6-flash": ["low", "medium", "high"],
    "gemini-3.1-pro": ["low", "high"],
    "claude-opus-5.5": ["low", "medium", "high"],
    "claude-sonnet-5.5": ["low", "medium", "high"],
    "gpt-oss-120b": ["medium"],
}

# A single native row already selects all the reasoning the provider exposes.
# GPT-OSS only has Medium on this AntiGravity route.
# Keep the full UI ladder but carry its preference in the prompt instead.
_FIXED_EFFORT_ROWS = frozenset(
    row_id for row_id, (family, _, _) in _AGY_ROW_MAP.items()
    if len(_FAMILY_PROVIDER_EFFORT_MODES[family]) == 1
)
_EFFORT_HINTS = {
    "none": "Answer directly with only the reasoning needed for correctness.",
    "minimal": "Use very brief reasoning and minimal checks.",
    "low": "Use light reasoning and essential checks.",
    "medium": "Use balanced reasoning and verify the main steps.",
    "high": "Reason carefully and check important edge cases.",
    "xhigh": "Use thorough reasoning, compare plausible approaches, and verify the result.",
    "max": "Work through the problem in depth and check assumptions and alternatives.",
    "ultra": "Use the deepest available reasoning and rigorous verification before answering.",
}


def _fixed_effort_hint(model: str, requested: str | None, thinking) -> str:
    """Preserve a validated desktop preference without claiming a native knob."""
    if _validate_model(model) not in _FIXED_EFFORT_ROWS:
        return ""
    thinking_type = thinking.get("type") if isinstance(thinking, dict) else None
    if requested is not None:
        requested = requested.strip().casefold()
    elif thinking_type == "disabled":
        requested = "none"
    if requested is not None:
        preference = f"Requested reasoning effort: {requested}. {_EFFORT_HINTS[requested]}"
    elif thinking_type in ("enabled", "adaptive"):
        preference = f"Requested thinking: {thinking_type}. Use the available reasoning as needed."
    else:
        return ""
    return ("Provider Hub reasoning preference. " + preference + " "
            "The provider's fixed thinking mode remains enabled; treat this as guidance "
            "within that mode. Keep the user's requested answer format and length.")


# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

_MODEL_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:/+\-]{0,199}\Z")
_VERSION = re.compile(r"(\d+(?:\.\d+)+(?:[.\-+][0-9A-Za-z.\-+]*)?)")
_ROLES = ("user", "assistant")
_MAX_STDERR_CHARS = 2000



def _resolve_native_row(family_id: str, effort: str | None) -> str:
    """Resolve (family_id, effort) to the native agy row id.
    
    family_id may be a family id or already a native row id.
    effort is a canonical rank. Returns the native row id to pass to --model.
    """
    # If it's already a native row id, just return it
    if family_id in _AGY_ROW_MAP:
        return family_id
    
    # It's a family id: look up the canonical->rung mapping
    rung_map = _FAMILY_CANONICAL_TO_RUNG.get(family_id, {})
    if effort and effort in rung_map:
        target_rung = rung_map[effort]
    else:
        # No effort specified or unknown: use default
        default_effort = _FAMILY_DEFAULT_EFFORT.get(family_id)
        if default_effort and default_effort in rung_map:
            target_rung = rung_map[default_effort]
        else:
            # Fall back to first available rung
            provider_modes = _FAMILY_PROVIDER_EFFORT_MODES.get(family_id, [])
            target_rung = provider_modes[0] if provider_modes else "high"
    
    # Find the native row id with this rung for this family
    for row_id, (fid, _, rung) in _AGY_ROW_MAP.items():
        if fid == family_id and rung == target_rung:
            return row_id
    
    # Fallback: return the first row for this family
    for row_id, (fid, _, _) in _AGY_ROW_MAP.items():
        if fid == family_id:
            return row_id
    
    # Last resort: return as-is
    return family_id


def _validate_model(model: Any, *, resolve_family=True) -> str:
    """Validate and resolve a model identifier.
    
    Accepts either a family id (e.g., "gemini-3.8-flash") or a native row id
    (e.g., "gemini-3.8-flash-high"). Family ids are resolved to their default
    native row for wire use.
    """
    if not isinstance(model, str) or not model.strip():
        raise AgyCliAgentError("a non-empty model id is required")
    candidate = model.strip()
    if not _MODEL_ID.match(candidate):
        raise AgyCliAgentError(f"refusing suspicious model id {model!r}")
    
    # If it's a known family id, resolve to its default native row
    if resolve_family and candidate in _FAMILY_DEFAULT_EFFORT:
        # Map family id to default native row
        default_rung = _FAMILY_CANONICAL_TO_RUNG.get(candidate, {}).get(
            _FAMILY_DEFAULT_EFFORT.get(candidate)
        )
        if default_rung:
            # Find the native row id that has this rung for this family
            for row_id, (family_id, _, rung) in _AGY_ROW_MAP.items():
                if family_id == candidate and rung == default_rung:
                    return row_id
    
    # If it's a known native row id, return it directly
    if candidate in _AGY_ROW_MAP:
        # Return the native row id as-is for wire use
        return candidate
    
    # Otherwise, accept it as-is (may be an unknown model)
    return candidate




def _validate_effort(effort: Any) -> str | None:
    """Normalize a harness effort rank onto one agy actually accepts."""
    if effort is None:
        return None
    if not isinstance(effort, str) or not effort.strip():
        raise AgyCliAgentError(f"refusing suspicious effort {effort!r}")
    requested = effort.strip()
    if _map_effort is not None:
        mapped = _map_effort(requested, AGY_EFFORTS, AGY_EFFORT_ALIASES)
        if mapped:
            return mapped
    alias = AGY_EFFORT_ALIASES.get(requested.casefold())
    if alias:
        return alias
    raise AgyCliAgentError(
        f"effort {requested!r} is not servable by {PROVIDER_NAME}; "
        f"expected one of {', '.join(AGY_EFFORTS)}"
    )


def _assert_safe(argv: Iterable[str]) -> list[str]:
    """Fail closed if an auto-approve flag ever reaches argv construction."""
    materialized = [str(item) for item in argv]
    offenders = [item for item in materialized
                 if item in _FORBIDDEN_FLAGS
                 or item.split("=", 1)[0] in _FORBIDDEN_FLAGS]
    if offenders:
        raise AgyCliAgentError(
            "refusing to build argv containing auto-approve flag(s): "
            + ", ".join(sorted(set(offenders)))
        )
    return materialized


# ---------------------------------------------------------------------------
# Capture plumbing (discover / catalogue)
# ---------------------------------------------------------------------------

def _default_capture(argv, *, timeout=30, stdin=None, env=None):
    """One-shot bounded subprocess using a minimal environment."""
    try:
        completed = subprocess.run(
            [str(item) for item in argv],
            capture_output=True,
            text=True,
            timeout=float(timeout),
            input=stdin,
            env=minimal_env(env),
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


def _invoke(capture, argv, *, timeout=30, stdin=None, env=None) -> tuple[int | None, str, str]:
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
        if env is not None and (accepts_var_kw or "env" in declared):
            kwargs["env"] = env
        if stdin is not None:
            for name in ("stdin", "input", "prompt"):
                if accepts_var_kw or name in declared:
                    kwargs[name] = stdin
                    break
    except (TypeError, ValueError):
        kwargs = {"timeout": timeout}
        if env is not None:
            kwargs["env"] = env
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
# Model list parsing
# ---------------------------------------------------------------------------

GEMINI_CONTEXT = 1_000_000
_GEMINI_4_CONTEXT_EVIDENCE = {
    "gemini-4-argon": "https://deepmind.google/models/model-cards/gemini-4-argon/",
    "gemini-4-carbon": "https://storage.googleapis.com/deepmind-media/Model-Cards/Gemini-4-Carbon-Model-Card.pdf",
    "gemini-4-hydrogen": "https://deepmind.google/models/model-cards/gemini-4-hydrogen/",
    "gemini-4-neon": "https://ai.google.dev/gemini-api/docs/models/gemini-4-neon",
    "gemini-helium": "https://deepmind.google/models/model-cards/gemini-helium/",
}


def _collapse_models(raw_models: list[dict]) -> list[dict]:
    """Collapse native agy reasoning rows into model families for the picker.

    Each family card carries:
    - id: the family id (e.g., "gemini-3.8-flash")
    - display_name: canonical display name
    - effort_modes: full canonical EFFORT_ORDER ladder
    - default_effort: family default in canonical rank
    - provider_effort_modes: the underlying native rungs this family exposes
    - aliases: list of all native row ids that belong to this family
    - reasoning: True (all agy models support thinking)
    """
    # Build a mapping from family_id to all its row entries
    family_rows: dict[str, list[tuple[str, str]]] = {}  # family_id -> [(row_id, display)]
    for entry in raw_models:
        row_id = entry["id"]
        if row_id in _AGY_ROW_MAP:
            family_id, display_name, rung = _AGY_ROW_MAP[row_id]
            family_rows.setdefault(family_id, []).append((row_id, display_name))
        else:
            # Unknown row: pass through as its own family
            family_rows.setdefault(row_id, []).append((row_id, entry.get("display_name", row_id)))

    collapsed: list[dict] = []
    for family_id in sorted(family_rows.keys()):
        row_entries = family_rows[family_id]
        # Use the canonical display name from the first known row
        display_name = row_entries[0][1]
        # Collect all native row ids as aliases
        aliases = [row_id for row_id, _ in row_entries]
        provider_modes = list(_FAMILY_PROVIDER_EFFORT_MODES.get(family_id, []))
        default_effort = _FAMILY_DEFAULT_EFFORT.get(family_id)
        if family_id in _ACCOUNT_TIER_FAMILIES:
            provider_modes = sorted({_AGY_ROW_MAP[row][2] for row in aliases},
                                    key=_EFFORT_RANK.__getitem__)
            default_effort = min(provider_modes, key=lambda rung:
                (abs(_EFFORT_RANK[rung] - _EFFORT_RANK[default_effort]), -_EFFORT_RANK[rung]))

        collapsed.append({
            "id": family_id,
            "display_name": display_name,
            "effort_modes": list(_FAMILY_EFFORT_MODES.get(family_id, [])),
            "default_effort": default_effort,
            "provider_effort_modes": provider_modes,
            "aliases": aliases,
            "reasoning": True,
            # agy models reports names and effort only. These are model
            # capacities; the CLI may manage its own checkpointing separately.
            **({"context": GEMINI_CONTEXT, "context_kind": "verified_documentation",
                "context_evidence": "https://ai.google.dev/gemini-api/docs/gemini-3"}
               if family_id.startswith("gemini-3") else
               {"context": GEMINI_CONTEXT, "context_kind": "model_capacity",
                "context_evidence": _GEMINI_4_CONTEXT_EVIDENCE[family_id]}
               if family_id in _GEMINI_4_CONTEXT_EVIDENCE else {}),
        })

    return collapsed




def _split_effort(model_id: str) -> tuple[str, str | None]:
    base, separator, tail = model_id.rpartition("-")
    if not separator or not base:
        return model_id, None
    rung = tail.casefold()
    return (base, rung) if rung in _EFFORT_SUFFIXES else (model_id, None)


def _parse_models(text: str) -> list[dict]:
    """Parse `agy models` TSV output into catalogue entries.

    Real output is a ``Fetching available models...`` banner (no tab), then
    ``id\\tDisplay Name`` rows, then a trailing blank line. Anything without a
    tab is skipped, which drops the banner, blank lines, and any plain-text
    diagnostic the CLI mixes in.
    """
    rows: list[tuple[str, str]] = []
    seen: set[str] = set()
    ladders: dict[str, set] = {}

    for line in (text or "").splitlines():
        if "\t" not in line:
            continue
        model_id, _, display = line.partition("\t")
        model_id = model_id.strip()
        if not model_id or model_id in seen:
            continue
        seen.add(model_id)
        rows.append((model_id, display.strip()))
        base, rung = _split_effort(model_id)
        if rung:
            ladders.setdefault(base, set()).add(rung)

    models: list[dict] = []
    for model_id, display in rows:
        base, rung = _split_effort(model_id)
        levels: list[str] = []
        if rung:
            levels = sorted(ladders.get(base) or {rung},
                            key=lambda item: _EFFORT_RANK.get(item, 99))
        models.append({
            "id": model_id,
            "display_name": display or model_id,
            "reasoning_levels": levels,
        })
    return models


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
        version = None
    return {"installed": True, "binary": binary, "version": version}


def auth_state(*, capture=None, config_dir=None) -> dict:
    """Verify model access through agy itself without requesting inference.

    Only a successful, parseable catalogue is positive evidence. Network and
    protocol failures remain unknown; an explicit sign-in request is missing.
    The provider owns tokens and the CLI remains the place to verify email.
    """
    env = account_environment(config_dir)
    binary = _resolve_binary()
    if not binary:
        return {"state": "missing",
                "detail": "the agy CLI is not installed or not on PATH"}
    try:
        rc, out, err = _invoke(capture, [binary, "models"], timeout=30, env=env or None)
    except Exception:
        return {"state": "unknown", "detail": "Model access could not be checked. Retry, or verify sign-in in the agy CLI."}
    rows = _parse_models(out) if rc == 0 else []
    if rows:
        return {"state": "authenticated",
                "detail": "Model access verified by agy models. Verify the account email in the CLI."}
    diagnostic = (out + "\n" + err).lower()
    if rc != 0 and any(text in diagnostic for text in (
            "please sign in to view available models", "you are not logged into antigravity",
            "launch the cli without arguments to sign in")):
        return {"state": "missing", "detail": "Sign in through the agy CLI for this account folder."}
    return {"state": "unknown", "detail": "No model access was verified. Retry, or check this account in the agy CLI."}


def catalogue(*, capture=None, timeout=30, config_dir=None) -> tuple[list[dict], list[str]]:
    """Discover models from `agy models`, folding effort rungs into ladders."""
    env = account_environment(config_dir)
    binary = _resolve_binary()
    if not binary:
        return [], [f"{PROVIDER_NAME} is not installed; no models could be "
                    f"listed."]
    try:
        rc, out, err = _invoke(capture, [binary, "models"], timeout=timeout, env=env or None)
    except Exception as exc:
        return [], [f"agy models failed: {exc}"]
    if rc not in (0, None):
        detail = (err or out).strip().splitlines()
        return [], ["agy models exited "
                    f"{rc}" + (f": {detail[-1]}" if detail else "")]
    models = _parse_models(out)
    raw_models = _parse_models(out)
    warnings: list[str] = []
    if not raw_models:
        warnings.append(
            "agy models produced no tab-separated rows; the CLI may be signed "
            "out or its output format may have changed."
        )
        return [], warnings
    collapsed = _collapse_models(raw_models)
    return collapsed, warnings

# ---------------------------------------------------------------------------
# argv construction
# ---------------------------------------------------------------------------

def build_argv(model, *, effort=None, system=None, stream=True, available_rows=None) -> list[str]:
    """Full argv for one print-mode turn. argv[0] is the bare binary name.

    No ``-p``/``--print``/``--prompt`` flag is emitted: on agy that flag takes
    the prompt as its VALUE, so emitting it would make agy swallow the next
    flag as the prompt. Omitting it puts agy in print mode reading the prompt
    from stdin, which is where run_turn always writes it.

    ``system`` is accepted for API symmetry and intentionally emits nothing —
    agy has no system-prompt flag. Callers must fold the system text into the
    prompt via ``render_prompt(messages, system=...)``; run_turn does.
    """
    validated_effort = _validate_effort(effort)
    effort = effort.strip().casefold() if effort is not None else None
    # Resolve the model to a native row id, using effort if provided
    native_row = _resolve_native_row(model, effort)
    if model in _ACCOUNT_TIER_FAMILIES and available_rows is not None:
        available = [row for row in set(available_rows)
                     if row in _AGY_ROW_MAP and _AGY_ROW_MAP[row][0] == model]
        if not available:
            raise AgyCliAgentError(f"{model} is not available in this account's agy model inventory")
        target = _EFFORT_RANK[_AGY_ROW_MAP[native_row][2]]
        native_row = min(available, key=lambda row:
            (abs(_EFFORT_RANK[_AGY_ROW_MAP[row][2]] - target),
             -_EFFORT_RANK[_AGY_ROW_MAP[row][2]]))
    if model == "gemini-4-argon":
        # The older CLI advertised the bare ID. Only select a suffixed row
        # when this turn's inventory actually advertises it; never cache
        # account-dependent availability across requests.
        available = set(available_rows or ())
        if native_row not in available:
            candidates = [row for row in available if row.startswith("gemini-4-argon-")
                          and row in _AGY_ROW_MAP]
            target = _EFFORT_RANK[AGY_EFFORT_ALIASES.get(effort, "medium")]
            native_row = (min(candidates, key=lambda row:
                (abs(_EFFORT_RANK[_AGY_ROW_MAP[row][2]] - target), row))
                if candidates and model not in available else model)
    validated_model = _validate_model(native_row, resolve_family=False)
    if system is not None and not isinstance(system, str):
        raise AgyCliAgentError(
            "system must be a string or None; note that agy has no "
            "system-prompt flag, so it is rendered into the stdin prompt"
        )

    argv: list[str] = [BINARY_NAMES[0]]
    argv += ["--output-format", "stream-json" if stream else "text"]
    argv += list(READ_ONLY_FLAGS)
    argv += ["--model", validated_model]
    if validated_effort and validated_model not in _FIXED_EFFORT_ROWS:
        # Known rows encode their effort. For example Gemini Pro's medium
        # request maps to its high row, so --effort must agree with that row.
        native_effort = _AGY_ROW_MAP.get(validated_model, (None, None, None))[2]
        argv += ["--effort", native_effort if native_effort in _EFFORT_SUFFIXES
                 else validated_effort]
    return _assert_safe(argv)


# ---------------------------------------------------------------------------
# Prompt rendering
# ---------------------------------------------------------------------------

_TRANSCRIPT_HEADER = TRANSCRIPT_HEADER


def _coerce_messages(messages: Any) -> list[dict]:
    if not isinstance(messages, (list, tuple)):
        raise AgyCliAgentError("request messages must be a list")
    normalized: list[dict] = []
    for index, message in enumerate(messages):
        if not isinstance(message, dict):
            raise AgyCliAgentError(f"message {index} must be an object")
        role = message.get("role")
        if role not in _ROLES:
            raise AgyCliAgentError(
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
        raise AgyCliAgentError("request contains no user message to answer")
    return normalized


def render_prompt(messages, *, system=None) -> str:
    """Render the whole stateless conversation into one stdin prompt.

    Order is system, then user/assistant turns in the order given. A single
    bare user turn with no system text is passed through verbatim so the common
    case pays no framing overhead. agy needs the system text here because it has
    no system-prompt flag (SYSTEM_PROMPT_TRANSPORT == "prompt").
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

# This hook only captures and denies actions; it never runs a host tool. agy
# discovers it in a private per-turn workspace, without changing user config.
# A receipt plus agy's denial event proves execution was stopped before a
# native request is translated.
_HOST_HOOK = '''import json, sys
from pathlib import Path

root = Path(__file__).resolve().parent

def receipt(prefix, payload):
    index = payload["stepIdx"]
    if type(index) is not int or index < 0:
        raise ValueError("invalid step index")
    target = root / (prefix + str(index) + ".json")
    staging = target.with_suffix(".tmp")
    staging.write_text(json.dumps(payload, allow_nan=False))
    staging.replace(target)

try:
    payload = json.loads(sys.stdin.buffer.read(1024 * 1024 + 1))
    call = payload["toolCall"]
    name, args = call["name"], call.get("args", {})
    images = json.loads((root / "images.json").read_text())
    context = json.loads((root / "context.json").read_text())
    # agy has spelled the reader's path both ways; every spelling present
    # must name the same private file.
    paths = [args[key] for key in ("AbsolutePath", "Path") if key in args] if isinstance(args, dict) else []
    private_read = (name in ("view_file", "read_file") and bool(paths) and paths.count(paths[0]) == len(paths)
                    and isinstance(paths[0], str) and str(Path(paths[0]).resolve()) in images + context)
    pending = {}
    if context and not private_read:
        checkpoint = root / "context-pending.json"
        pending = json.loads(checkpoint.read_text()) if checkpoint.exists() else dict.fromkeys(context)
    if pending:
        receipt("context-wait-", payload)
        print(json.dumps({"decision": "deny", "reason":
            "Provider Hub is still loading context. Read these private files with your native file reader "
            "(read_file, or view_file if that is what you have) "
            "before finish or any host request (omit StartLine/EndLine to read the entire part): "
            + json.dumps(pending) + ". Then continue from the real host results; no host action has run."}))
    elif name == "finish" or private_read:
        print(json.dumps({"decision": "allow"}))
    else:
        receipt("blocked-", payload)
        print(json.dumps({"decision": "deny", "reason":
            "Provider Hub captured this request for the desktop host. Do not execute it here; return the structured host reply."}))
except Exception:
    print(json.dumps({"decision": "deny", "reason": "Provider Hub could not capture this native request."}))
'''


def _install_host_hook(workspace, image_paths, context_paths=()):
    root = Path(workspace) / ".agents"
    root.mkdir()
    script = root / "host_handoff.py"
    script.write_text(_HOST_HOOK, encoding="utf-8")
    (root / "images.json").write_text(json.dumps(image_paths), encoding="utf-8")
    (root / "context.json").write_text(json.dumps(list(context_paths)), encoding="utf-8")
    # agy runs this command in the environment the hub gives it (minimal_env),
    # which drops PYTHONPYCACHEPREFIX, and in the installed app sys.executable
    # is the interpreter inside the signed bundle. Without -B every hook call
    # wrote stdlib bytecode beside the stdlib sources and broke the app's
    # resource seal (24 Sep 2026: six __pycache__ directories). The flags
    # travel with the command, so they hold however agy launches it; -I also
    # keeps agy's environment out of the hook, as codex_profile's token helper.
    command = shlex.join([sys.executable, "-I", "-B", str(script)])
    (root / "hooks.json").write_text(json.dumps({"provider-hub-handoff": {
        "PreToolUse": [{"matcher": ".*", "hooks": [
            {"type": "command", "command": command, "timeout": 5}]}]}}), encoding="utf-8")
    return root


# agy's native file reader. Until 19 Oct 2026 it was view_file with
# AbsolutePath/StartLine/EndLine. From 20 Oct the same agy 1.4.2 binary offered
# read_file with Path/StartLine/EndLine/ByteOffset instead, so the tool set is
# served remotely and either spelling can arrive; view_file is then unknown.
_NATIVE_READERS = frozenset({"view_file", "read_file"})
_NATIVE_PATH_KEYS = ("AbsolutePath", "Path")
# agy answers an unknown tool itself and its loop carries on, so that many
# refusals per CLI turn are left to the model before the route's correction.
_UNKNOWN_TOOL_REPLIES = 2


def _native_parameters(value):
    """A native call's arguments as an object; ToolCallError when unusable.

    A missing value is never read as "no arguments". On 20 Oct 2026 agy
    streamed an unknown view_file call without the Path it carried.
    """
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except (ValueError, RecursionError):
            raise ToolCallError("native tool arguments are not valid JSON") from None
    if value is None:
        raise ToolCallError("agy did not report the native tool's arguments")
    if not isinstance(value, dict):
        raise ToolCallError("native tool parameters must be an object")
    return value


def _native_read_path(name, parameters):
    """The one file a native read names, or None."""
    if name not in _NATIVE_READERS or not isinstance(parameters, dict):
        return None
    paths = [parameters[key] for key in _NATIVE_PATH_KEYS if key in parameters]
    if not paths or not isinstance(paths[0], str) or not paths[0] or paths.count(paths[0]) != len(paths):
        return None
    return paths[0]


def _host_reply_for_native(name, parameters, tools, tool_choice=None):
    """Translate a captured request using only the tools this host offered.

    Unmapped operations get the route's one format-correction attempt. Never
    guess an external tool name, or treat an already-executed event as a call.
    """
    parameters = dict(_native_parameters(parameters))
    offered = {tool["name"]: tool for tool in tools}
    properties = (offered.get(name, {}).get("input_schema") or {}).get("properties", {})
    for key in ("toolAction", "toolSummary"):
        if key not in properties:
            parameters.pop(key, None)
    read_path = _native_read_path(name, parameters)
    if name == "send_message" and parameters.get("Recipient") == "user":
        # agy sometimes sends the entire host envelope as a message to its
        # nonexistent local 'user' agent. This is output, never a host message.
        reply = parameters.get("Message")
        if not isinstance(reply, str):
            raise ToolCallError("native message did not contain a host reply")
    else:
        target, arguments = name, parameters
        # agy's read_file shares its name with Lean Chat's read_file but not its
        # schema; a Path the host never declared marks agy's own reader.
        if name not in offered or read_path is not None and not any(key in properties for key in _NATIVE_PATH_KEYS):
            # An unmapped native read must not fall back to that same-named host tool.
            target = command = cwd = None
            if name == "run_command" and isinstance(parameters.get("CommandLine"), str):
                command = parameters["CommandLine"]
                cwd = parameters.get("Cwd")
            elif read_path is not None:
                path = read_path
                start, end = parameters.get("StartLine"), parameters.get("EndLine")
                offset = parameters.get("ByteOffset", 0)
                if start is not None and (type(start) is not int or start < 1) \
                        or end is not None and (type(end) is not int or end < (start or 1)) \
                        or type(offset) is not int or offset < 0:
                    raise ToolCallError("native file range is invalid")
                if "Read" in offered:
                    target, arguments = "Read", {"file_path": path}
                    if start is not None or end is not None:
                        arguments["offset"] = start or 1
                    if end is not None:
                        arguments["limit"] = end - (start or 1) + 1
                elif "read_file" in offered and (start is None and end is None or
                        {"offset", "limit"} <= set((offered["read_file"].get("input_schema") or {}).get("properties", {}))):
                    target, arguments = "read_file", {"path": path}
                    if start is not None or end is not None:
                        arguments["offset"] = start or 1
                    if end is not None:
                        arguments["limit"] = end - (start or 1) + 1
                else:
                    command = ("sed -n " + shlex.quote(f"{start or 1},{end if end is not None else '$'}p")
                               + " " + shlex.quote(path) if start is not None or end is not None
                               else "cat -- " + shlex.quote(path))
            elif name in {"list_dir", "list_directory"} and isinstance(parameters.get("DirectoryPath"), str):
                if "list_directory" in offered:
                    target, arguments = "list_directory", {"path": parameters["DirectoryPath"]}
                else:
                    command = "ls -la -- " + shlex.quote(parameters["DirectoryPath"])
            if command is not None:
                if "exec_command" in offered:
                    target, arguments = "exec_command", {"cmd": command}
                    if isinstance(cwd, str) and cwd:
                        arguments["workdir"] = cwd
                elif "Bash" in offered:
                    target, arguments = "Bash", {"command":
                        "cd " + shlex.quote(cwd) + " && " + command if isinstance(cwd, str) and cwd else command}
                elif "run_shell_command" in offered:
                    target, arguments = "run_shell_command", {"command":
                        "cd " + shlex.quote(cwd) + " && " + command if isinstance(cwd, str) and cwd else command}
                elif "run_shell" in offered:
                    # Lean Chat owns execution and approvals, just like the
                    # desktop tool hosts above. Native SafeToAutoRun is not
                    # authority to bypass the selected host policy.
                    target, arguments = "run_shell", {"command":
                        "cd " + shlex.quote(cwd) + " && " + command if isinstance(cwd, str) and cwd else command}
            if target not in offered:
                raise ToolCallError(f"native tool {str(name)[:100]!r} has no supported host tool mapping")
        reply = json.dumps({"text": "", "tool_calls": [
            {"name": target, "arguments": json.dumps(arguments, allow_nan=False)}]}, allow_nan=False)
    # Preserve tool-choice constraints, offered names, batch and argument limits.
    parse_reply(reply, tools, tool_choice)
    return reply


def _unknown_tool(step, name):
    """agy refused a tool it does not have, before dispatching it."""
    info = step.get("tool_info") or {}
    error = info.get("error") or {}
    detail = error.get("message", "") if isinstance(error, dict) else ""
    return isinstance(name, str) and str(step.get("state") or "").upper() in {"ERROR", "INVALID"} \
        and isinstance(detail, str) and detail.startswith(f'unknown tool: "{name}"')


def _leave_to_agy(step, state, name, reason):
    """Let agy's own answer to an unknown tool stand; nothing ran.

    agy tells the model the tool does not exist and asks for its next step in
    the same process. Ending the turn there instead stopped Team members ten
    times on 20 Oct 2026, when models fell back to the renamed view_file. A
    model that keeps calling missing tools still gets the route's correction.
    """
    state.unknown_replies += 1
    state.pending_native.discard(step.get("step_index"))
    if state.structured:
        state.saw_tool_step = bool(state.pending_native)
    if state.unknown_replies > _UNKNOWN_TOOL_REPLIES:
        state.failure = (f"agy kept requesting native tools it does not have (last: {name[:100]!r}, {reason}); "
                         "each was refused before execution and no host action was dispatched.")
        state.failure_status = 400
        state.failure_code = "invalid_cli_tool_call"


def _capture_native_handoff(step, state):
    """Require a pre-execution receipt (or an unknown-tool rejection)."""
    state.saw_tool_step = True
    info = step.get("tool_info") or {}
    name = info.get("name") or step.get("tool_name")
    phase = str(step.get("state") or "").upper()
    index = step.get("step_index")
    error = info.get("error") or {}
    detail = error.get("message", "") if isinstance(error, dict) else ""
    receipt = None
    if state.hook_root is not None and type(index) is int and index >= 0:
        path = state.hook_root / f"blocked-{index}.json"
        if path.is_file():
            receipt = json.loads(path.read_text(encoding="utf-8"))
    if receipt is not None:
        call = receipt.get("toolCall") or {}
        if receipt.get("conversationId") != step.get("conversation_id") \
                or receipt.get("stepIdx") != index or call.get("name") != name:
            raise AgyCliAgentError("agy native handoff receipt did not match the streamed request")
        if phase in {"ACTIVE", "PENDING", "RUNNING"}:
            state.pending_native.add(index)
            return
        if phase != "ERROR" or not isinstance(detail, str) \
                or not detail.startswith("tool call denied by pre-tool hook: Provider Hub captured this request"):
            state.failure = "agy did not confirm the captured native action was blocked; no host action was dispatched."
            state.failure_status = 400
            return
        parameters = call.get("args")
    else:
        # Host tool names used as agy calls are rejected before dispatch. This
        # exact failure is safe to translate even when no hook could be called.
        if not _unknown_tool(step, name):
            if state.hook_root is not None and phase in {"ACTIVE", "PENDING", "RUNNING"} \
                    and isinstance(name, str) and name and type(index) is int and index >= 0 \
                    and isinstance(step.get("conversation_id"), str) and step["conversation_id"]:
                state.pending_native.add(index)
                return
            state.failure = "agy attempted a native tool without a captured host handoff; no host action was dispatched."
            state.failure_status = 400
            return
        try:
            state.handoff_reply = _host_reply_for_native(name, info.get("parameters"), state.tools, state.tool_choice)
        except (ToolCallError, ValueError, TypeError) as exc:
            _leave_to_agy(step, state, name, exc)
        return
    try:
        state.handoff_reply = _host_reply_for_native(name, parameters, state.tools, state.tool_choice)
    except (ToolCallError, ValueError, TypeError) as exc:
        state.failure = f"agy native request was stopped before execution but needs a structured host reply: {exc}."
        state.failure_status = 400
        state.failure_code = "invalid_cli_tool_call"


def _context_wait(step, state):
    """Recognize our own pre-execution context deferral, never a host call."""
    index = step.get("step_index")
    if state.hook_root is None or type(index) is not int or index < 0:
        return False
    path = state.hook_root / f"context-wait-{index}.json"
    if not path.is_file():
        return False
    receipt = json.loads(path.read_text(encoding="utf-8"))
    info = step.get("tool_info") or {}
    name = info.get("name") or step.get("tool_name")
    if receipt.get("conversationId") != step.get("conversation_id") \
            or receipt.get("stepIdx") != index or (receipt.get("toolCall") or {}).get("name") != name:
        raise AgyCliAgentError("agy context deferral receipt did not match the streamed request")
    phase = str(step.get("state") or "").upper()
    # agy can stream a step's ACTIVE row before the hook has written this
    # receipt, so that row was held as a pending native request. The deferral
    # resolves it: nothing ran and no host action is owed. Left pending, the
    # turn's later finish failed as an unresolved native request (8 Nov 2026,
    # Team turns that tried run_command before reading their context).
    state.pending_native.discard(index)
    if state.structured:
        state.saw_tool_step = bool(state.pending_native)
    if phase in {"ACTIVE", "PENDING", "RUNNING"}:
        return True
    detail = (info.get("error") or {}).get("message", "")
    if phase != "ERROR" or not isinstance(detail, str) or not detail.startswith(
            "tool call denied by pre-tool hook: Provider Hub is still loading context."):
        state.failure = "agy did not confirm the premature action was blocked; no host action was dispatched."
        state.failure_status = 400
    return True


class _TurnState:
    """Mutable accumulation for one streamed turn."""

    def __init__(self) -> None:
        self.emitted_text = False
        self.text_parts: list[str] = []
        self.result_text: str | None = None
        self.terminal = False
        self.stop_reason: str | None = None
        self.failure: str | None = None
        self.saw_tool_step = False
        self.tool_error: str | None = None
        self.denied_actions: list = []
        self.raw_lines: list[str] = []
        self.stderr_handle = None
        self.image_paths: list[str] = []
        self.context_reads = ContextReads([])
        self.rejected_finish_text = None
        self.structured = False
        self.failure_status = None
        self.failure_code = None
        self.hook_root = None
        self.handoff_reply = None
        self.tools = []
        self.tool_choice = None
        self.pending_native = set()
        self.unknown_replies = 0
        self.live_conversation_id: str | None = None
        self.display_reasoning = False
        self.emitted_thinking = False
        self.streamed_thinking: list[str] = []

    def fallback_text(self) -> str:
        return self.result_text or ""

    def result_suffix(self) -> str:
        text = self.result_text or ""
        previous = "".join(self.text_parts)
        if not text or previous.startswith(text):
            return ""
        if not text.startswith(previous):
            raise AgyCliAgentError("agy result did not match its streamed response")
        return text[len(previous):]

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

    def denial_detail(self) -> str:
        names = sorted({
            str((action or {}).get("display_name")
                or (action or {}).get("action") or "action")
            for action in self.denied_actions
            if isinstance(action, dict)
        })
        label = ", ".join(names) if names else "a tool call"
        detail = f"agy produced no output because {label} was denied under the "
        detail += ("read-only posture (--sandbox --mode plan). This route "
                   "strips tools by design and never auto-approves; rephrase "
                   "the request as plain text.")
        if self.tool_error:
            detail += " | cli: " + self.tool_error[:_MAX_STDERR_CHARS]
        return detail


def _wants_reasoning_summaries(request: dict) -> bool:
    if request.get("chat_reasoning_summaries") is not True:
        return False
    thinking = request.get("thinking")
    if isinstance(thinking, dict) and (
        thinking.get("type") == "disabled" or thinking.get("display") == "omitted"
    ):
        return False
    return True


def _brain_root(env: dict[str, str] | None = None) -> Path:
    if BRAIN_ROOT is not None:
        return Path(BRAIN_ROOT)
    source = env or {}
    configured_home = source.get("GEMINI_CLI_HOME")
    if isinstance(configured_home, str) and configured_home.strip():
        gemini_root = Path(configured_home.strip()).expanduser() / ".gemini"
    else:
        configured_root = source.get("GEMINI_HOME")
        if isinstance(configured_root, str) and configured_root.strip():
            gemini_root = Path(configured_root.strip()).expanduser()
        else:
            home = source.get("HOME")
            base = Path(home).expanduser() if isinstance(home, str) and home.strip() else Path.home()
            gemini_root = base / ".gemini"
    return gemini_root / "antigravity-cli" / "brain"


class _BrainTranscriptWatch:
    """Live, display-only projection of agy's brain transcript.jsonl.

    agy's print-mode stream omits planner reasoning on stdout, but writes each
    PLANNER_RESPONSE step's ``thinking`` field to its per-conversation brain
    transcript. Read-only and fail-safe: I/O errors never affect a turn.
    """

    def __init__(self, brain_root: Path) -> None:
        self.brain_root = Path(brain_root)
        self.conversation_id: str | None = None
        self.max_step_index = -1
        self.offset = 0
        self.partial = ""
        self.last_stat: tuple[int, int, int] | None = None
        self.seen_thinking: set[str] = set()
        self.emitted_chars = 0
        self.next_poll = 0.0

    def begin_turn(self, conversation_id: str | None = None) -> None:
        self.seen_thinking.clear()
        self.emitted_chars = 0
        self.next_poll = 0.0
        if conversation_id:
            self.mark_baseline(conversation_id)

    def _transcript_path(self, conversation_id: str | None) -> Path | None:
        if not isinstance(conversation_id, str) or not _SAFE_CONVERSATION_ID.fullmatch(conversation_id):
            return None
        if ".." in conversation_id:
            return None
        path = self.brain_root / conversation_id / ".system_generated" / "logs" / "transcript.jsonl"
        try:
            root_resolved = self.brain_root.resolve()
            path_resolved = path.resolve()
            if not path_resolved.is_relative_to(root_resolved):
                return None
        except OSError:
            return None
        return path

    def _bind(self, conversation_id: str) -> None:
        if self.conversation_id != conversation_id:
            self.conversation_id = conversation_id
            self.max_step_index = -1
            self.offset = 0
            self.partial = ""
            self.last_stat = None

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
                    raw = handle.read(_MAX_BRAIN_READ_BYTES)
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

    def mark_baseline(self, conversation_id: str | None) -> None:
        if not isinstance(conversation_id, str) or not conversation_id:
            return
        self._bind(conversation_id)
        path = self._transcript_path(conversation_id)
        if path is None:
            return
        for line in self._read_lines(path, include_partial=True, max_chunks=16):
            step = _parse_brain_step(line)
            if step is not None:
                self.max_step_index = max(self.max_step_index, step["step_index"])

    def poll(self, conversation_id: str | None, state: _TurnState, *, force: bool = False) -> list[dict]:
        if not isinstance(conversation_id, str) or not conversation_id:
            return []
        if not force:
            now = _monotonic()
            if now < self.next_poll:
                return []
            self.next_poll = now + BRAIN_POLL_SECONDS
        self._bind(conversation_id)
        path = self._transcript_path(conversation_id)
        if path is None:
            return []
        events: list[dict] = []
        stdout_thinking = "".join(state.streamed_thinking).strip()
        for line in self._read_lines(path, include_partial=force, max_chunks=8 if force else 1):
            step = _parse_brain_step(line)
            if step is None or step["step_index"] <= self.max_step_index:
                continue
            self.max_step_index = step["step_index"]
            if step["source"] != "MODEL" or step["type"] != "PLANNER_RESPONSE":
                continue
            raw_thinking = step.get("thinking")
            if not isinstance(raw_thinking, str):
                continue
            thinking = raw_thinking.strip()[:_MAX_BRAIN_THINKING_CHARS]
            if not thinking or thinking in self.seen_thinking:
                continue
            if stdout_thinking and (thinking == stdout_thinking or thinking in stdout_thinking):
                self.seen_thinking.add(thinking)
                continue
            self.seen_thinking.add(thinking)
            remaining = _MAX_BRAIN_THINKING_CHARS - self.emitted_chars
            if remaining <= 0:
                continue
            prefix = "\n\n" if state.emitted_thinking else ""
            chunk = (prefix + thinking)[:remaining]
            if not chunk.strip():
                continue
            self.emitted_chars += len(chunk)
            state.emitted_thinking = True
            events.append({"type": "thinking_delta", "text": chunk,
                           "thinking_kind": "summary", "display_only": True})
        return events


def _parse_brain_step(line: str) -> dict | None:
    text = line.strip()
    if not text:
        return None
    try:
        step = json.loads(text)
    except ValueError:
        return None
    if not isinstance(step, dict):
        return None
    if type(step.get("step_index")) is not int:
        return None
    if not isinstance(step.get("source"), str) or not isinstance(step.get("type"), str):
        return None
    return step


def _translate(payload: Any, state: _TurnState) -> list[dict]:
    """Convert one NDJSON object from agy into zero or more route events."""
    if not isinstance(payload, dict):
        return []
    kind = payload.get("event")

    if kind == "init":
        init_body = payload.get("init") if isinstance(payload.get("init"), dict) else {}
        cid = (init_body.get("conversation_id") or init_body.get("session_id")
               or payload.get("conversation_id") or payload.get("session_id"))
        if isinstance(cid, str) and cid:
            state.live_conversation_id = cid
        return []

    if kind == "step_update":
        step = payload.get("step_update")
        if not isinstance(step, dict):
            return []
        cid = step.get("conversation_id")
        if isinstance(cid, str) and cid:
            state.live_conversation_id = cid
        step_type = step.get("step_type")
        if step_type == "tool":
            info = step.get("tool_info") or {}
            name = info.get("name") or step.get("tool_name")
            if _context_wait(step, state):
                return []
            if state.structured and name == "finish":
                # --json-schema is implemented by agy's own finish tool.
                # Wait for SUCCESS and consume result.structured_output.
                parameters = info.get("parameters") or {}
                if (str(step.get("state") or "").upper() == "ERROR"
                        and isinstance(parameters, dict) and "tool_calls" not in parameters
                        and isinstance(parameters.get("text"), str)):
                    state.rejected_finish_text = parameters["text"]
                return []
            try:
                parameters = _native_parameters(info.get("parameters"))
            except ToolCallError:
                parameters = {}
            path = _native_read_path(name, parameters)
            try:
                resolved = str(Path(path).resolve()) if path is not None else None
            except (OSError, ValueError):
                resolved = None
            if resolved in state.context_reads.lines:
                status = str(step.get("state") or "").upper()
                if _unknown_tool(step, name):
                    _leave_to_agy(step, state, name, "a private context read")
                elif status == "ERROR":
                    state.failure = "agy could not read its private context part."
                    state.failure_code = "incomplete_cli_context"
                elif status == "DONE":
                    state.context_reads.record(resolved, parameters)
                return []
            image_read = resolved is not None and resolved in state.image_paths
            if state.structured and state.hook_root is not None and not image_read:
                _capture_native_handoff(step, state)
                return []
            if state.image_paths:
                if _unknown_tool(step, name):
                    _leave_to_agy(step, state, name, "an image read")
                    return []
                if not image_read:
                    state.failure = "agy attempted a native action outside the supplied image attachments; use host tools."
                    state.failure_status = 400
                    return []
                if str(step.get("state") or "").upper() == "ERROR":
                    state.failure = "agy could not read the scoped image attachment."
                    return []
                if str(step.get("state") or "").upper() == "DONE":
                    index = state.image_paths.index(resolved) + 1
                    return [{"type": "thinking_delta", "text": f"Inspected attached image {index}.\n",
                             "thinking_kind": "activity"}]
                return []
            if state.structured:
                state.failure = "agy attempted a native tool instead of returning a host tool request."
                state.failure_status = 400
                return []
            # Tools are stripped by policy, so tool steps never become route
            # text. They are recorded because a denied tool call that leaves
            # the turn empty must be reported as a failure, not a blank reply.
            state.saw_tool_step = True
            if str(step.get("state") or "").upper() == "ERROR":
                info = step.get("tool_info")
                error = info.get("error") if isinstance(info, dict) else None
                message = error.get("message") if isinstance(error, dict) else None
                if isinstance(message, str) and message:
                    state.tool_error = message
            return []
        if step_type != "agent_response":
            return []
        events: list[dict] = []
        # Deltas arrive on both ACTIVE and DONE step_update rows, so state is
        # not filtered on; concatenating every text_delta reproduces
        # result.response exactly (verified live).
        text = step.get("text_delta")
        # agy enforces --json-schema only on result.response; intermediate
        # agent responses may be prose rather than the structured answer.
        if isinstance(text, str) and text and not state.structured and state.context_reads.complete():
            state.emitted_text = True
            state.text_parts.append(text)
            events.append({"type": "text_delta", "text": text})
        thinking = step.get("thinking_delta")
        if isinstance(thinking, str) and thinking:
            state.streamed_thinking.append(thinking)
            state.emitted_thinking = True
            item = {"type": "thinking_delta", "text": thinking, "thinking_kind": "summary"}
            if state.display_reasoning:
                item["display_only"] = True
            events.append(item)
        return events

    if kind == "result":
        result = payload.get("result")
        if not isinstance(result, dict):
            return []
        state.conversation_id = result.get("conversation_id")
        if isinstance(state.conversation_id, str) and state.conversation_id:
            state.live_conversation_id = state.conversation_id
        state.usage = result.get("usage")
        if state.structured and state.saw_tool_step:
            state.failure = "agy ended with an unresolved native tool request; no host action was dispatched."
            state.failure_status = 400
            return []
        status = str(result.get("status") or "").upper()
        response = result.get("response")
        if state.structured and "structured_output" in result:
            # response contains agy's toolAction/toolSummary metadata on 1.2.7;
            # structured_output is the actual schema-shaped host response.
            reply = result["structured_output"]
            # Only repair a witnessed native schema-error/repair sequence.
            # A final answer may legitimately be JSON, even this exact shape;
            # blindly unwrapping it could turn a quoted example into an action.
            if (isinstance(reply, dict) and set(reply) == {"text", "tool_calls"}
                    and reply["tool_calls"] == [] and state.rejected_finish_text is not None
                    and reply["text"] == state.rejected_finish_text):
                try:
                    inner = json.loads(reply["text"])
                except (ValueError, TypeError):
                    inner = None
                if isinstance(inner, dict) and set(inner) == {"text", "tool_calls"}:
                    try:
                        # Includes offered-tool/JSON, tool-choice, batch and
                        # argument limits; no prose or partial call may escape.
                        parse_reply(reply["text"], state.tools, state.tool_choice)
                    except ToolCallError as exc:
                        state.failure = f"agy returned an invalid nested host reply: {exc}"
                        state.failure_code = "invalid_cli_tool_call"
                        return []
                    reply = inner
            response = json.dumps(reply, ensure_ascii=False, allow_nan=False)
        if isinstance(response, str) and response:
            state.result_text = response
        denied = result.get("denied_actions")
        if isinstance(denied, list) and denied:
            state.denied_actions = denied
            if state.structured:
                state.failure = "agy attempted a denied native action instead of returning a host tool request."
                state.failure_status = 400
                return []
        error = result.get("error")
        if status == "ERROR" or (isinstance(error, str) and error):
            state.failure = ("agy reported "
                             f"{status or 'an error'}: "
                             f"{error or response or 'no detail'}")
        elif status == "SUCCESS":
            if not state.context_reads.complete():
                state.failure = "agy finished before reading all supplied context parts; no answer or host action was released."
                state.failure_code = "incomplete_cli_context"
                return []
            state.terminal = True
            state.stop_reason = "end_turn"
        else:
            state.failure = f"agy reported an unsuccessful terminal status: {status or 'missing'}"
        return []

    # "init" and anything unrecognized: informational, never route output.
    return []


def _failure_event(state):
    return {"type": "error", "message": state.failure,
            **({"http_status": state.failure_status} if state.failure_status else {}),
            **({"code": state.failure_code} if state.failure_code else {})}


def _write_prompt(session, prompt: str) -> None:
    """Write RAW prompt text, then signal EOF.

    agy reads a plain-text prompt from stdin under --input-format text and ends
    the turn at EOF, so both the write and the close are load-bearing. A
    JSON-oriented .send() is the wrong shape here and is used only as a last
    resort for a session host that exposes no raw writer.
    """
    payload = prompt if prompt.endswith("\n") else prompt + "\n"
    for name in ("send_text", "write_text", "write"):
        writer = getattr(session, name, None)
        if callable(writer):
            writer(payload)
            break
    else:
        session.send(prompt)
    for name in ("close_stdin", "end_input", "close_write"):
        closer = getattr(session, name, None)
        if callable(closer):
            closer()
            return
    stdin = getattr(session, "stdin", None)
    close = getattr(stdin, "close", None)
    if callable(close):
        try:
            close()
        except OSError:
            pass


def _iter_events(session, *, timeout) -> Iterator[tuple[str, Any]]:
    """Yield ("json", obj) or ("raw", line) for each stdout line.

    Tolerates a session host that yields either parsed dicts or raw strings, and
    never lets a non-JSON line abort the turn: agy does print plain diagnostics
    (for example its tool-denial explanation), which are buffered for error
    reporting instead of being mistaken for events.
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


def _paced_events(session, *, timeout, poll: float | None = None) -> Iterator[tuple[str, Any]]:
    """Poll stdout in short windows when a real session supports quiet timeouts."""
    if poll is None or not isinstance(getattr(session, "_eof", None), bool):
        yield from _iter_events(session, timeout=timeout)
        return
    deadline = _monotonic() + float(timeout)
    while True:
        remaining = deadline - _monotonic()
        if remaining <= 0:
            raise TimeoutError(f"timed out after {timeout}s")
        window = min(poll, remaining)
        quiet = True
        for item in _iter_events(session, timeout=window):
            quiet = False
            yield item
        if session._eof is True:
            return
        if quiet:
            yield ("quiet", None)


def _describe(exc: BaseException, state: _TurnState | None = None,
              timeout=None) -> str:
    text = str(exc).strip() or exc.__class__.__name__
    lowered = text.casefold()
    if isinstance(exc, subprocess.TimeoutExpired) or "timed out" in lowered \
            or "timeout" in lowered:
        limit = f" after {timeout}s" if timeout else ""
        text = f"the agy CLI did not finish{limit}"
    elif isinstance(exc, CliSessionError):
        text = f"agy CLI session error: {text}"
    else:
        text = f"agy CLI turn failed: {text}"
    extra = ""
    if state is not None:
        extra = state.diagnostics() + state.stderr_tail()
    return text + extra


def _single_turn(request, *, spawner=None, timeout=300, retained=None) -> Iterator[dict]:
    """Stream one stateless turn as text_delta / thinking_delta / message_stop.

    Always terminates with exactly one message_stop or error event, and never
    raises: every failure mode (missing binary, bad request, ERROR result, a
    denied tool call that left the turn empty, non-zero exit, timeout,
    unparsable stream) degrades to an error event.
    """
    state = _TurnState()
    workspace_path = None
    try:
        if not isinstance(request, dict):
            raise AgyCliAgentError("request must be an object")
        account_env = account_environment(request.get("config_dir"))
        # Validate without prematurely resolving a family to its default
        # effort row; build_argv resolves the family and effort together.
        model = request.get("model")
        _validate_model(model)
        model = model.strip()
        messages = _coerce_messages(request.get("messages"))
        requested_effort = request.get("effort")
        _validate_effort(requested_effort)
        # Validate first, but retain the canonical rank until family routing:
        # the legacy three-rung normalizer would erase Hydrogen's XHigh.
        effort = requested_effort.strip().casefold() if requested_effort is not None else None
        system = request.get("system")
        if system is not None and not isinstance(system, str):
            raise AgyCliAgentError("system must be a string or None")
        effort_hint = _fixed_effort_hint(model, requested_effort, request.get("thinking"))
        if effort_hint:
            system = (system + "\n\n" if system else "") + effort_hint
        max_tokens = request.get("max_tokens")
        if max_tokens is not None and not isinstance(max_tokens, int):
            raise AgyCliAgentError("max_tokens must be an integer or None")
        if isinstance(max_tokens, int) and max_tokens <= 0:
            raise AgyCliAgentError("max_tokens must be positive")

        # agy has no system-prompt flag, so the system text is folded into the
        # prompt here and deliberately NOT passed to build_argv.
        prompt = render_prompt(messages, system=system)
        available_rows = None
        if model == "gemini-4-argon" or model in _ACCOUNT_TIER_FAMILIES:
            inventory, _ = catalogue(**({"config_dir": request["config_dir"]} if request.get("config_dir") else {}))
            available_rows = [alias for row in inventory
                              if row["id"] == model for alias in row.get("aliases", [])]
        argv = build_argv(model, effort=effort, system=None, stream=True,
                          available_rows=available_rows)

        binary = _resolve_binary()
        if not binary:
            raise AgyCliAgentError(
                "the agy CLI was not found on PATH; install AntiGravity or "
                "switch this route to API-key credentials"
            )
        argv[0] = binary
        if retained is not None:
            argv[argv.index("--input-format") + 1] = "stream-json"
        if request.get("host_tool_schema"):
            state.structured = True
            state.tools = request.get("tools") or []
            state.tool_choice = request.get("tool_choice")
            argv += ["--json-schema", json.dumps(request["host_tool_schema"], ensure_ascii=False)]
        if retained is not None or state.structured or request.get("images") or len(prompt.encode("utf-8")) > MAX_PROMPT_BYTES:
            workspace_path = str(Path(tempfile.mkdtemp(prefix="agy_host_")).resolve())
            argv += ["--add-dir", workspace_path]
        suffix = ""
        if request.get("images"):
            state.image_paths = write_images(request["images"], workspace_path)
            # --add-dir establishes a scoped workspace read grant. No global
            # settings or approval-bypass flags are changed. All host actions
            # still use the host tool protocol.
            suffix += "\n\nImage attachment transport: use your native file reader (read_file, or " \
                      "view_file if that is what you have) only to decode " \
                      "the exact image copies listed below. Together with any listed private " \
                      "context parts, these are the only native file-read exceptions. " \
                      "Use the host tool protocol for every computer or workspace action.\n"
            suffix += "\n".join(f"Image {index}: {path}" for index, path in enumerate(state.image_paths, 1))
        if state.structured:
            arguments_note = (
                "Pass each tool call's arguments directly as a JSON object matching that tool's input schema "
                "(not a JSON-encoded string). "
                if uses_inline_arguments(request.get("host_tool_schema")) else
                "Only each tool call's arguments field is a JSON-encoded object. "
            )
            suffix += ("\n\nCall native finish with its fields populated directly: text is the "
                       "answer or brief commentary, and tool_calls is the array of actual host requests "
                       "(or [] for a final answer). Do not JSON-encode the entire response object "
                       "inside text. " + arguments_note +
                       "Do not send it with send_message: the desktop user is not an agy agent. "
                       "Native action requests are captured for the desktop; host results arrive "
                       "in the next turn. Never invent their results.\n")
        prompt, context_paths = package_prompt(messages, system=system, suffix=suffix,
                                              directory=workspace_path, render=render_prompt)
        state.context_reads = ContextReads(context_paths)
        if state.structured or context_paths:
            state.hook_root = _install_host_hook(workspace_path, state.image_paths, context_paths)
            state.context_reads.checkpoint(state.hook_root / "context-pending.json")

        # stderr goes to a temp file, not a pipe: a pipe nobody drains can fill
        # and deadlock the child, and agy's diagnostics there are worth keeping.
        state.stderr_handle = tempfile.TemporaryFile(mode="w+", encoding="utf-8")
        child_env = minimal_env(account_env)
        state.display_reasoning = _wants_reasoning_summaries(request)
        watch = _BrainTranscriptWatch(_brain_root(child_env)) if state.display_reasoning else None
        session = StdioSession(
            argv,
            env=child_env,
            cwd=workspace_path,
            timeout=float(timeout),
            spawner=spawner,
            stderr=state.stderr_handle,
        )
        if retained is not None:
            retained.session, retained.workspace, retained.state = session, workspace_path, state
            retained.env, retained.transcript_watch = child_env, watch
    except Exception as exc:
        message = _describe(exc, state, timeout)
        if workspace_path:
            shutil.rmtree(workspace_path, ignore_errors=True)
        if state.stderr_handle is not None:
            state.stderr_handle.close()
        yield {"type": "error", "message": message}
        return

    stop_reason = state.stop_reason or "end_turn"
    try:
        with nullcontext(session) if retained is not None else session:
            if retained is not None: _write_frame(session, prompt)
            else: _write_prompt(session, prompt)
            poll = BRAIN_POLL_SECONDS if watch is not None else None
            for kind, payload in _paced_events(session, timeout=timeout, poll=poll):
                if kind == "quiet":
                    if watch is not None:
                        yield from watch.poll(state.live_conversation_id, state)
                    continue
                if kind == "raw":
                    state.raw_lines.append(payload)
                    continue
                translated = _translate(payload, state)
                if watch is not None:
                    force_poll = (state.terminal or state.handoff_reply is not None
                                  or any(e.get("type") == "text_delta" for e in translated))
                    yield from watch.poll(state.live_conversation_id, state, force=force_poll)
                for event in translated:
                    yield event
                if state.handoff_reply is not None:
                    if not state.context_reads.complete():
                        yield {"type": "error", "code": "incomplete_cli_context", "message":
                               "agy requested a host action before reading all supplied context parts."}
                        return
                    # The denial receipt proves this call never executed. The
                    # hook remains installed until the child has been reaped.
                    yield {"type": "text_delta", "text": state.handoff_reply}
                    yield {"type": "message_stop", "stop_reason": "end_turn"}
                    return
                if state.failure:
                    yield _failure_event(state)
                    return
                if state.terminal:
                    returncode = getattr(session, "returncode", None)
                    if isinstance(returncode, int) and returncode != 0:
                        yield {"type": "error", "message": f"the agy CLI exited with code {returncode}"}
                        return
                    if not state.emitted_text and not state.fallback_text():
                        denied = state.denied_actions or state.tool_error or state.saw_tool_step
                        yield {"type": "error", "message": state.denial_detail() if denied else
                               "the agy CLI produced no output",
                               **({"http_status": 400} if denied and state.structured else {})}
                        return
                    fallback = state.result_suffix()
                    if fallback:
                        state.emitted_text = True
                        yield {"type": "text_delta", "text": fallback}
                    if retained is not None: retained.completed = True
                    yield {"type": "message_stop", "stop_reason": state.stop_reason or "end_turn"}
                    return

        if state.handoff_reply is not None:
            if watch is not None:
                yield from watch.poll(state.live_conversation_id, state, force=True)
            yield {"type": "text_delta", "text": state.handoff_reply}
            yield {"type": "message_stop", "stop_reason": "end_turn"}
            return
        returncode = getattr(session, "returncode", None)
        if state.failure:
            yield _failure_event(state)
            return
        if isinstance(returncode, int) and returncode != 0:
            detail = f"the agy CLI exited with code {returncode}"
            yield {"type": "error", "message": detail + state.diagnostics() + state.stderr_tail()}
            return
        if not state.emitted_text and not state.fallback_text():
            # Empty stream with clean exit and no tool activity -> no output
            if not state.denied_actions and not state.tool_error and not state.saw_tool_step:
                yield {"type": "error", "message": "the agy CLI produced no output"}
                return
            # SUCCESS with an empty response is what agy reports after a
            # headless tool call is auto-denied. Nothing executed, which is the
            # posture working, but an empty turn is not a usable completion.
            if state.denied_actions or state.tool_error or state.saw_tool_step:
                yield {"type": "error", "message": state.denial_detail(),
                       **({"http_status": 400} if state.structured else {})}
                return
        if not state.terminal:
            yield {"type": "error", "message": "the agy CLI stream ended before completing the turn"}
            return
        fallback = state.result_suffix()
        if fallback:
            state.emitted_text = True
            yield {"type": "text_delta", "text": fallback}
        stop_reason = state.stop_reason or "end_turn"
    except Exception as exc:
        yield {"type": "error", "message": _describe(exc, state, timeout)}
        return
    finally:
        def release_files():
            if workspace_path:
                shutil.rmtree(workspace_path, ignore_errors=True)
            if state.stderr_handle is not None:
                state.stderr_handle.close()
        if retained is None: cleanup_after_exit(session, release_files)

    yield {"type": "message_stop", "stop_reason": stop_reason}


class _RetainedAgy:
    session = None
    workspace = None
    state = None
    env = None
    transcript_watch = None
    completed = False
    usage = None
    usage_seen = False

    @property
    def returncode(self):
        return self.session.returncode if self.session is not None else None

    def close(self):
        if self.session is not None:
            self.session.close()
            def release():
                if self.state.stderr_handle is not None: self.state.stderr_handle.close()
                if self.workspace: shutil.rmtree(self.workspace, ignore_errors=True)
            cleanup_after_exit(self.session, release)


_CONVERSATIONS = SessionPool(lambda lease: lease.session.close() if lease.session else None,
                             capacity=16, idle_ttl=0, pending_ttl=900, label="AntiGravity")
atexit.register(_CONVERSATIONS.close)


@lru_cache(maxsize=8)
def _streaming_supported(binary, modified, size):
    # Capability discovery is read-only, keyed by the installed binary. No
    # model call or credential probe is used to guess protocol availability.
    try:
        result = subprocess.run([binary, "--help"], capture_output=True, text=True,
                                env=minimal_env(), timeout=5)
        return result.returncode == 0 and "stream-json reads one NDJSON message" in result.stdout + result.stderr
    except (OSError, subprocess.TimeoutExpired): return False


def _write_frame(session, prompt):
    # Slash commands are CLI control messages, not host-approved model input.
    if prompt.lstrip().startswith("/"):
        prompt = "[User message supplied by Provider Hub]\n" + prompt
    value = json.dumps({"event": "user", "message": {"content": prompt}}, ensure_ascii=False) + "\n"
    session.stdin.write(value)
    session.stdin.flush()


def _followup(request, live, messages, *, timeout):
    from cli_routes import _messages_for_cli
    flattened, _ = _messages_for_cli(messages, None)
    prompt = render_prompt(flattened)
    if len(prompt.encode()) > MAX_PROMPT_BYTES:
        raise AgyCliAgentError("AntiGravity continuation exceeds the inline input limit")
    old = live.state
    state = live.state = _TurnState()
    state.structured, state.tools, state.tool_choice = old.structured, old.tools, old.tool_choice
    state.hook_root, state.stderr_handle, state.image_paths = old.hook_root, old.stderr_handle, old.image_paths
    state.context_reads = old.context_reads
    state.live_conversation_id = getattr(old, "conversation_id", None)
    state.display_reasoning = _wants_reasoning_summaries(request)
    watch = live.transcript_watch
    if state.display_reasoning:
        if watch is None:
            watch = live.transcript_watch = _BrainTranscriptWatch(_brain_root(live.env))
        watch.begin_turn(state.live_conversation_id)
    else:
        watch = None
    live.completed = False
    _write_frame(live.session, prompt)
    poll = BRAIN_POLL_SECONDS if watch is not None else None
    for kind, payload in _paced_events(live.session, timeout=timeout, poll=poll):
        if kind == "quiet":
            if watch is not None:
                yield from watch.poll(state.live_conversation_id, state)
            continue
        if kind == "raw": state.raw_lines.append(payload); continue
        translated = _translate(payload, state)
        if watch is not None:
            force_poll = (state.terminal or state.handoff_reply is not None
                          or any(e.get("type") == "text_delta" for e in translated))
            yield from watch.poll(state.live_conversation_id, state, force=force_poll)
        for event in translated: yield event
        if state.handoff_reply is not None:
            yield {"type": "text_delta", "text": state.handoff_reply}
            yield {"type": "message_stop", "stop_reason": "end_turn"}
            return
        if state.failure:
            # Same status and code as a cold turn, so a resumed turn gets the
            # same correction and retry decisions.
            yield _failure_event(state)
            return
        if state.terminal:
            if getattr(state, "conversation_id", None) != getattr(old, "conversation_id", None):
                raise AgyCliAgentError("AntiGravity returned a different conversation")
            fallback = state.result_suffix()
            if fallback:
                state.emitted_text = True
                yield {"type": "text_delta", "text": fallback}
            if not state.emitted_text: raise AgyCliAgentError("AntiGravity continuation produced no output")
            live.completed = True
            yield {"type": "message_stop", "stop_reason": "end_turn"}
            return
    raise AgyCliAgentError("AntiGravity continuation ended without a result")


def _rejected_delta(lease, history):
    """The correction turn owed to a live process whose last reply the host rejected.

    The process has already seen its own rejected reply, so the follow-up is
    only the host's correction text appended after the history it answered.
    Re-reading every context part in a fresh process cost about a minute per
    retry and, at the end of a long turn, the whole remaining budget
    (14 Dec 2026).
    """
    pending = lease.pending
    if not isinstance(pending, dict) or not pending.get("rejected") or not isinstance(history, list):
        return None
    blocks = history_blocks(history)
    count = pending["prefix_count"]
    if len(blocks) <= count or digest(blocks[:count]) != pending["prefix"]: return None
    suffix = blocks[count:]
    if any(role != "user" or not isinstance(block, dict) or block.get("type") != "text"
           or not isinstance(block.get("text"), str) for role, block in suffix):
        return None
    return [{"role": "user", "content": [dict(block)]} for _, block in suffix]


def _pending_delta(lease, history):
    messages = completed_delta(lease, history)
    return messages if messages is not None else _rejected_delta(lease, history)


def _matching_delta(entry, history):
    from cli_routes import _messages_for_cli
    messages = _pending_delta(entry, history)
    if messages is None: return None
    flattened, _ = _messages_for_cli(messages, None)
    # Oversized follow-ups must use the existing lossless context-file path
    # before any stdin is written, rather than failing after acquiring a lease.
    return messages if len(render_prompt(flattened).encode()) <= MAX_PROMPT_BYTES else None


def _usage_delta(live):
    value = getattr(live.state, "usage", None)
    previous = live.usage
    first = not live.usage_seen
    live.usage_seen = True
    live.usage = value
    fields = ("input_tokens", "output_tokens", "cache_read_tokens")
    if not isinstance(value, dict) or any(type(value.get(k)) is not int or value[k] < 0 for k in fields): return None
    if not first and (not isinstance(previous, dict) or any(
            type(previous.get(k)) is not int or previous[k] < 0 or value[k] < previous[k] for k in fields)): return None
    totals = {k: value[k] - (previous or {}).get(k, 0) for k in fields}
    return {"input_tokens": totals["input_tokens"], "output_tokens": totals["output_tokens"],
            "cache_read_input_tokens": totals["cache_read_tokens"]}


def run_turn(request, *, spawner=None, timeout=300, pool=None):
    try:
        account_env = account_environment(request.get("config_dir")) if isinstance(request, dict) else {}
    except ValueError as exc:
        yield {"type": "error", "message": str(exc)}
        return
    scope = conversation_scope(request) if isinstance(request, dict) else None
    if not scope or not isinstance(request.get("history"), list) or (spawner is not None and pool is None):
        yield from _single_turn(request, spawner=spawner, timeout=timeout)
        return
    binary = _resolve_binary()
    try:
        info = Path(binary).stat()
        supported = _streaming_supported(binary, info.st_mtime_ns, info.st_size)
    except (OSError, TypeError): supported = False
    if not supported:
        yield from _single_turn(request, spawner=spawner, timeout=timeout)
        return
    owner = pool or _CONVERSATIONS
    key = digest({"binary": (binary, info.st_mtime_ns, info.st_size), "account": account_env, "request": {
        k: request.get(k) for k in ("conversation", "connection", "model", "effort", "thinking", "system", "tools",
                                   "tool_choice", "host_tool_schema", "max_tokens")}})
    history = request["history"]
    timing = request.get("_cli_timing")
    try:
        lease, reuse = owner.acquire(key, match=lambda entry: _matching_delta(entry, history) is not None,
                                     timeout=timeout, request_key=digest((key, history_blocks(history))))
    except Exception as exc:
        yield {"type": "error", "message": _describe(exc, None, timeout)}
        return
    live = lease.session
    try:
        if reuse == "resumed":
            messages = _pending_delta(lease, history)
            lease.pending = None
            events = _followup(request, live, messages, timeout=timeout)
        else:
            live = lease.session = _RetainedAgy()
            events = _single_turn(request, spawner=spawner, timeout=timeout, retained=live)
        if timing: timing.label(reuse="resumed" if reuse == "resumed" else "cold")
        receipt = Receipt()
        raw = []
        try:
            for event in events:
                if request.get("host_tool_schema") and event.get("type") == "text_delta": raw.append(event.get("text", ""))
                elif not event.get("display_only"): receipt.observe(event)
                if event.get("type") == "message_stop" and live.completed and getattr(live.state, "conversation_id", None):
                    if request.get("host_tool_schema"):
                        text, calls = parse_reply("".join(raw), request.get("tools"), request.get("tool_choice"))
                        receipt.observe({"type": "text_delta", "text": text})
                        for call in calls: receipt.observe({"type": "tool_call", **call})
                    lease.pending = receipt.completed(history, generated_ids=bool(request.get("host_tool_schema")))
                    usage = _usage_delta(live)
                    if usage: yield {"type": "usage", "usage": usage}
                yield event
        finally: events.close()
    except ToolCallError as exc:
        lease.pending = None
        if getattr(live, "completed", False) and getattr(live.state, "conversation_id", None):
            # The reply finished cleanly and only failed host validation, so
            # this process can take the host's correction as its next turn.
            prefix = history_blocks(history)
            lease.pending = {"rejected": True, "prefix": digest(prefix), "prefix_count": len(prefix)}
        yield {"type": "error", "code": "invalid_cli_tool_call",
               "message": f"Invalid CLI host tool call: {exc}."}
    except Exception as exc:
        lease.pending = None
        yield {"type": "error", "message": _describe(exc, None, timeout)}
    finally:
        # A rejected reply delivers nothing, yet its process is still wanted
        # for the correction; the request itself stays unanswered.
        rejected = isinstance(lease.pending, dict) and bool(lease.pending.get("rejected"))
        healthy = bool(lease.pending) and (rejected or timing is None or timing.delivered)
        owner.release(lease, healthy=healthy, consumed=healthy and not rejected)
