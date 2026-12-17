"""Map desktop effort sliders onto provider-native reasoning ranks."""
from __future__ import annotations

import re

# Canonical desktop-to-provider rank order, low to high. Shared by the Claude
# effort control and the Codex effort slider; provider aliases map onto it.
EFFORT_ORDER = ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")


def display_effort_modes(spec: dict) -> list[str]:
    """Offer fallback ranks for a model whose only thinking depth is High.

    Keep native capability metadata intact for request translation. Off is
    offered only when the provider advertises it; reasoning-free and unknown
    models retain their existing controls.
    """
    modes = list(spec.get("effort_modes") or [])
    if spec.get("reasoning") is False:
        return []
    if "high" in modes and set(modes) <= {"none", "high"}:
        return [rank for rank in EFFORT_ORDER if rank != "none" or "none" in modes]
    return modes

# Vibe CLI thinking levels: Off, Low, Medium, High, Max. No xhigh or ultra.
# These are UI-level distinctions. On the wire, the Mistral API only accepts
# "none" and "high" for reasoning_effort — the Vibe CLI itself collapses all
# five thinking levels into those two values (see _THINKING_TO_REASONING_EFFORT
# in vibe/core/llm/backend/mistral.py).  The full list is kept here for the
# catalogue projection / UI picker; the alias table below controls the wire.
MISTRAL_REASONING_EFFORTS = ["none", "low", "medium", "high", "max"]
MISTRAL_EFFORT_ALIASES = {
    "none": "none",
    "minimal": "none",
    "low": "none",
    "medium": "high",
    "high": "high",
    "xhigh": "high",
    "max": "high",
    "ultra": "high",
}

# Mistral's API reasoning_effort field only accepts "none" and "high" on the
# wire — confirmed by the Vibe CLI SDK's _THINKING_TO_REASONING_EFFORT mapping
# which collapses all five UI thinking levels (Off/Low/Medium/High/Max) into
# those two values.  The Vibe CLI UI presents five picker positions as a UX
# abstraction, but the HTTP endpoint rejects anything other than none/high.
#
# The MISTRAL_EFFORT_ALIASES table above handles this collapse.  The ladder
# lists below are kept for the catalogue projection (UI picker) only; they do
# not widen what the wire accepts.
MISTRAL_NARROW_EFFORTS = ["none", "high"]

# Newer Mistral-hosted reasoning models accept native multi-level
# ``reasoning_effort`` values directly on the wire and cannot disable thinking:
# - Z.ai GLM 5.3 / 5.4 (Mistral Hosted): low | high | max (no "none")
# - Mistral Large 4: low | medium | high (no "none")
# - Mistral 5 Flash / Nano: low | high | max, default high (model cards, Dec 2026)
MISTRAL_GLM_EFFORTS = ["low", "high", "max"]
MISTRAL_LARGE_4_EFFORTS = ["low", "medium", "high"]
MISTRAL_5_EFFORTS = ["low", "high", "max"]

_MISTRAL_GLM_NATIVE_RE = re.compile(
    r"(?:^|-)glm-(?:5-(?:[3-9]|\d{2,}|latest)|[6-9]|latest)(?:-|$)"
)
_MISTRAL_GLM_FIVE_BARE_RE = re.compile(r"^(?:zai-)?glm-5$")
_MISTRAL_LARGE_4_RE = re.compile(r"(?:^|-)mistral-large-(?:[4-9]|latest)(?:-|$)")
_MISTRAL_5_RE = re.compile(r"(?:^|-)mistral-5(?:-|$)")


def _normalize_mistral_name(name: str) -> str:
    return (
        name.rsplit("/", 1)[-1]
        .casefold()
        .replace(" ", "-")
        .replace("_", "-")
        .replace(".", "-")
    )


def _mistral_glm_native_name(name: str) -> bool:
    """True for Mistral-hosted Z.ai GLM 5.3/5.4+ models and moving 5/latest aliases."""
    normalized = _normalize_mistral_name(name)
    return bool(
        _MISTRAL_GLM_NATIVE_RE.search(normalized)
        or _MISTRAL_GLM_FIVE_BARE_RE.fullmatch(normalized)
    )


def _mistral_large_4_name(name: str) -> bool:
    """True for Mistral Large 4 (and moving mistral-large-latest) models."""
    return bool(_MISTRAL_LARGE_4_RE.search(_normalize_mistral_name(name)))


def _mistral_5_name(name: str) -> bool:
    """True for Mistral 5 models (mistral-5-flash, mistral-5-0-nano, "Mistral 5 Nano")."""
    return bool(_MISTRAL_5_RE.search(_normalize_mistral_name(name)))


def _mistral_full_ladder_name(name: str) -> bool:
    """True when one model name identifies a legacy 5-position Mistral model.

    Covers hyphenated API IDs (mistral-medium-2604, mistral-medium-3-5,
    mistral-small-2603, mistral-medium-latest, glm-5-2, ...), spaced display
    names (Mistral Medium 3.5), and legacy Mistral-hosted GLM 5.2 builds.
    """
    normalized = name.replace(" ", "-").replace("_", "-")
    return ("glm" in normalized or "mistral-medium" in normalized
            or "mistral-small" in normalized)


def mistral_effort_modes(identifier: str, reasoning: bool | None) -> list[str]:
    if reasoning is not True:
        return []
    if _mistral_glm_native_name(identifier):
        return list(MISTRAL_GLM_EFFORTS)
    if _mistral_large_4_name(identifier):
        return list(MISTRAL_LARGE_4_EFFORTS)
    if _mistral_5_name(identifier):
        return list(MISTRAL_5_EFFORTS)
    name = identifier.rsplit("/", 1)[-1].casefold()
    if _mistral_full_ladder_name(name):
        return list(MISTRAL_REASONING_EFFORTS)
    return list(MISTRAL_NARROW_EFFORTS)


def mistral_ladder_for_model(identifier: str, reasoning: bool | None,
                             extra_names=()) -> list[str]:
    """Authoritative ladder for one Mistral catalogue model.

    Discovery snapshots are trusted verbatim downstream, so snapshot bytes
    written before the per-model ladders would otherwise keep overriding the
    corrected ladder. This re-derives the ladder from model identity across
    every name the card carries (raw id, canonical id, billing id, advertised
    name), so a stale snapshot can neither narrow a verified full ladder nor
    widen a narrow one. Specific native ladders (GLM 5.3/5.4, Large 4) take
    priority over the legacy 5-position and narrow ladders.
    """
    if reasoning is not True:
        return []
    candidates = [
        candidate for candidate in (identifier, *extra_names)
        if isinstance(candidate, str) and candidate
    ]
    if any(_mistral_glm_native_name(candidate) for candidate in candidates):
        return list(MISTRAL_GLM_EFFORTS)
    if any(_mistral_large_4_name(candidate) for candidate in candidates):
        return list(MISTRAL_LARGE_4_EFFORTS)
    if any(_mistral_5_name(candidate) for candidate in candidates):
        return list(MISTRAL_5_EFFORTS)
    if any(_mistral_full_ladder_name(candidate.rsplit("/", 1)[-1].casefold())
           for candidate in candidates):
        return list(MISTRAL_REASONING_EFFORTS)
    return list(MISTRAL_NARROW_EFFORTS)


def mistral_wire_effort(requested: str | None, supported, *,
                        disabled: bool = False) -> str | None:
    """Translate a requested desktop effort into Mistral's wire reasoning_effort.

    Mistral models fall into three wire regimes:
    - On/off switch models (``["none", "high"]`` / ``["high"]``): preserve
      ``"none"`` only when supported and map every positive rank to ``"high"``.
    - Legacy 5-position Vibe UI models (``MISTRAL_REASONING_EFFORTS``:
      Mistral Medium 3.5, Mistral Small 4, GLM 5.2): collapse through
      ``MISTRAL_EFFORT_ALIASES`` onto the wire ``"none"``/``"high"`` values.
    - Native multi-level models (GLM 5.3/5.4 ``["low", "high", "max"]``,
      Mistral Large 4 ``["low", "medium", "high"]``, etc.): map to the nearest
      supported native rank via ``nearest_effort``; return ``None`` for
      ``"none"`` when thinking cannot be disabled.
    """
    levels = list(supported or [])
    if disabled:
        requested = "none"
    if requested is None:
        return "high" if "high" in levels else (levels[-1] if levels else None)
    if requested not in EFFORT_ORDER:
        return None
    if "high" in levels and set(levels) <= {"none", "high"}:
        return nearest_effort(requested, levels)
    if levels == MISTRAL_REASONING_EFFORTS:
        normalized = map_effort(requested, levels, MISTRAL_EFFORT_ALIASES)
        if normalized is None:
            normalized = cap_high_end(MISTRAL_EFFORT_ALIASES.get(requested), levels)
        return normalized
    return nearest_effort(requested, levels)

# DeepSeek thinking-mode docs: Claude/ChatGPT ranks onto none/low/high/max.
DEEPSEEK_EFFORT_ALIASES = {
    "none": "none",
    "minimal": "low",
    "low": "low",
    "medium": "high",
    "high": "high",
    "xhigh": "high",
    "max": "max",
    "ultra": "max",
}

# Ollama OpenAI/Responses: none/low/medium/high/max. GPT-OSS cannot disable.
OLLAMA_THINK_EFFORTS = ["none", "low", "medium", "high", "max"]
OLLAMA_EFFORT_ALIASES = {
    "none": "none",
    "minimal": "low",
    "low": "low",
    "medium": "medium",
    "high": "high",
    "xhigh": "high",
    "max": "max",
    "ultra": "max",
}


# Cerebras reasoning ladders top out at xhigh or high depending on the model.
# Aliases stay exact; above-range requests cap to the advertised top rank.
CEREBRAS_EFFORT_ALIASES = {
    "minimal": "low",
    "low": "low",
    "medium": "medium",
    "high": "high",
    "xhigh": "xhigh",
    "max": "max",
    "ultra": "ultra",
}


def map_effort(requested: str | None, supported, aliases: dict[str, str]) -> str | None:
    if requested is None:
        return None
    normalized = aliases.get(requested)
    allowed = set(supported or [])
    if normalized is None or normalized not in allowed:
        return None
    return normalized


def cap_high_end(normalized: str | None, supported) -> str | None:
    """Cap an above-range native rank to the top advertised rank.

    Only requests at or above the model's own top rank are capped, so an
    explicit rank the model could have served differently (or a request to
    disable reasoning) still fails closed in the caller. Unknown ranks and
    models with no known ranks also return None.
    """
    if normalized is None or normalized not in EFFORT_ORDER:
        return None
    allowed = set(supported or [])
    if normalized in allowed:
        return normalized
    known = [rank for rank in allowed if rank in EFFORT_ORDER]
    if not known:
        return None
    top = max(known, key=EFFORT_ORDER.index)
    if EFFORT_ORDER.index(normalized) >= EFFORT_ORDER.index(top):
        return top
    return None


def nearest_effort(requested: str | None, supported) -> str | None:
    """The closest rank this model actually serves, for a rank it does not.

    cap_high_end deliberately only catches requests at or above the model's
    top rank, leaving an in-range rank the model happens to skip to fail
    closed. That refusal is expensive in a way it was not when it was
    written: Claude Desktop now shows the same five-rung slider on every
    route whatever its provider can do, and one refused effort makes Claude
    Code stop offering effort on that model for the rest of the session. A
    rung that lands between two the model has should pick one, not end the
    conversation.

    Ties round up, which matches what the provider alias tables already do
    (xhigh -> max on a low/high/max ladder). "none" is excluded from the
    candidates and never substituted for: it asks for thinking to be off
    rather than for less of it, and on some routes it selects a different
    model entirely. A caller asking for "none" on a model that cannot
    disable thinking gets None back and decides for itself.
    """
    if requested is None or requested not in EFFORT_ORDER:
        return None
    allowed = [rank for rank in (supported or [])
               if rank in EFFORT_ORDER and rank != "none"]
    if not allowed:
        return None
    if requested == "none":
        return "none" if "none" in (supported or []) else None
    target = EFFORT_ORDER.index(requested)
    return min(allowed, key=lambda rank: (abs(EFFORT_ORDER.index(rank) - target),
                                          -EFFORT_ORDER.index(rank)))


def ollama_effort_modes(identifier: str, reasoning: bool | None) -> list[str]:
    if reasoning is not True:
        return []
    name = identifier.casefold()
    if "deepseek" in name:
        return ["none", "low", "high", "max"]
    if "gpt-oss" in name:
        return ["low", "medium", "high"]
    return list(OLLAMA_THINK_EFFORTS)


def ollama_effort_aliases(identifier: str) -> dict[str, str]:
    return DEEPSEEK_EFFORT_ALIASES if "deepseek" in identifier.casefold() else OLLAMA_EFFORT_ALIASES


_OPENAI_REASONING_MODEL = re.compile(r"(?:gpt-[56]|o[1-9])[\w.-]*")
_OPENAI_NONE_TIER = re.compile(r"gpt-6(?:\.\d+)?-(?:sol|luna)")


def openai_effort_modes(identifier: str) -> list[str]:
    """Reasoning ladder for an OpenAI API chat model; [] when it does not reason.

    Deliberately conservative: the classic low/medium/high set, plus ``none``
    only for the GPT-6 Sol and Luna tiers, where OpenAI documents it as the way
    to keep function tools on Chat Completions. Confirm against live requests.
    A value the API refuses is reported as an error by the translator, never
    silently rounded to another rank.
    """
    name = identifier.casefold()
    if not _OPENAI_REASONING_MODEL.fullmatch(name):
        return []
    if _OPENAI_NONE_TIER.fullmatch(name):
        return ["none", "low", "medium", "high"]
    return ["low", "medium", "high"]
