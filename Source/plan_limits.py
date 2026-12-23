"""What is left of each signed-in plan, as the vendor's own client reports it.

A reading is the question behind the client's own status screen
(``plan_limits`` in claude_cli_agent, codex_cli_agent and vibe_cli_agent): it
runs no prompt, spends nothing, and no credential passes through the hub.
Model Usage and the rings above Settings show the hub's own logins this way;
Limit Counter measures the services whose clients do not say.

The app asks while its window shows, and only the logins the user is shown. A
login is asked at most every ten minutes, or hourly while it has nothing to
say, and the answers wait in ``plan-limits.json`` beside the settings: plan
names, percentages, reset times and the account names chosen in the hub.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import math
from pathlib import Path
import time

from bridge_core import BridgeError, atomic_json, read_json
from hub_config import chat_sources

FILE = "plan-limits.json"
SCHEMA = 1
#: The providers whose client answers, and the credential source that uses its login.
SOURCES = {"claude": "cli", "codex": "cli", "mistral": "vibe"}
#: What a client's windows are of, where its plan has another allowance beside
#: them: Vibe says nothing of the API's, which the app takes from Limit Counter.
ALLOWANCES = {"mistral": "Vibe"}
FRESH_SECONDS, RETRY_SECONDS = 600, 3600
#: Each question starts a client, so only a few run at a time.
_ASK_SECONDS, _AT_ONCE = 20, 3


def window_label(minutes) -> str:
    """A window's name from its length: "5-hour", "Weekly", "Monthly"."""
    if minutes >= 28 * 1440:
        return "Monthly"
    if minutes % 1440 == 0:
        days = minutes // 1440
        return {1: "Daily", 7: "Weekly"}.get(days, f"{days}-day")
    return f"{minutes // 60}-hour" if minutes % 60 == 0 else f"{minutes}-minute"


def _moment(value):
    """A reset time as epoch seconds, from a client's epoch number or ISO text."""
    if isinstance(value, str):
        try:
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            return None
        return (parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)).timestamp()
    return float(value) if type(value) in {int, float} and math.isfinite(value) and value > 0 else None


def _windows(rows, provider=None) -> list[dict]:
    """A client's ``(minutes, used percent, reset, model)`` rows, without any it did not measure.

    ``model`` names the model a window is for; None for the whole plan's."""
    allowance = ALLOWANCES[provider] + " " if provider in ALLOWANCES else ""
    return [{"id": f"{minutes}m" + (f"/{model}" if model else ""), "label": model or allowance + window_label(minutes),
             "minutes": minutes, "model": model, "used": float(used), "resets_at": _moment(reset)}
            for minutes, used, reset, model in rows or ()
            if type(minutes) is int and minutes > 0 and type(used) in {int, float} and math.isfinite(used) and used >= 0]


def logins(settings) -> list[dict]:
    """The logins the hub runs these providers on."""
    found = []
    for provider, source in SOURCES.items():
        connection = (settings.get("providers") or {}).get(provider)
        if not connection or source not in chat_sources(connection, provider):
            continue
        active = connection.get("cli_account") or None
        rows = [{"id": None, "label": "Default", "config_dir": None}, *(connection.get("cli_accounts") or ())]
        found += [{"provider": provider, "account": row["id"] or "default", "label": row["label"],
                   "active": row["id"] == active, "config_dir": row.get("config_dir")} for row in rows]
    return found


def _ask(login) -> tuple[str | None, list[dict]] | None:
    """The login's plan and windows, or None when a busy Mac left its client no time to answer."""
    from cli_routes import adapter_for
    began = time.monotonic()
    try:
        plan, rows = adapter_for(login["provider"]).plan_limits(config_dir=login["config_dir"], timeout=_ASK_SECONDS)
        windows = _windows(rows, login["provider"])
    except Exception:  # noqa: BLE001 - signed out, not installed or an older client: no reading
        plan, windows = None, []
    return (plan, windows) if windows or time.monotonic() - began < _ASK_SECONDS else None


def _with_models(windows, last, now) -> list[dict]:
    """``windows`` with the models' own shares from the ``last`` reading when this one names none.

    Claude's answer leaves them out for a moment now and then (23 Dec 2026)."""
    if not windows or any(row["model"] for row in windows):
        return windows
    return windows + [row for row in last if row.get("model") and (row.get("resets_at") or 0) > now]


def refresh(root, settings, *, every=(), chosen=None, now=None) -> dict:
    """Ask the logins that are due, and save and return every login with its last reading.

    A provider's login in use is wanted and its others are not, unless
    ``chosen`` says otherwise ({"claude/work": True}) or the provider is in
    ``every``.
    """
    chosen = chosen or {}
    now = time.time() if now is None else now
    path = Path(root) / FILE
    try:
        saved = read_json(path)
    except BridgeError:
        saved = {}  # unreadable: these are only readings, so start over
    known = {(row.get("provider"), row.get("account")): row for row in saved.get("readings") or () if isinstance(row, dict)}

    def wanted(login):
        return login["provider"] in every or chosen.get(f"{login['provider']}/{login['account']}", login["active"])

    def due(login):
        last = known.get((login["provider"], login["account"])) or {}
        tried, read = last.get("tried_at") or 0, last.get("read_at") or 0
        return not 0 <= now - tried < (FRESH_SECONDS if read == tried else RETRY_SECONDS)

    present = logins(settings)
    asked = [login for login in present if wanted(login) and due(login)]

    def save() -> dict:
        nonlocal saved
        readings = []
        for login in present:
            last = known.get((login["provider"], login["account"])) or {}
            readings.append({**{field: login[field] for field in ("provider", "account", "label", "active")},
                             **{field: last.get(field) for field in ("plan", "tried_at", "read_at")}, "windows": last.get("windows") or []})
        result = {"schema": SCHEMA, "readings": readings}
        if result != saved:
            atomic_json(path, result)
            saved = result
        return result

    if asked:
        with ThreadPoolExecutor(max_workers=min(_AT_ONCE, len(asked))) as pool:
            questions = {pool.submit(_ask, login): login for login in asked}
            for question in as_completed(questions):
                if (answer := question.result()) is None:
                    continue  # still due, so it is asked again next time
                (plan, windows), login = answer, questions[question]
                key = (login["provider"], login["account"])
                kept = known.get(key) or {}
                if plan == kept.get("plan"):
                    windows = _with_models(windows, kept.get("windows") or [], now)
                known[key] = {"tried_at": now, "read_at": now if windows else kept.get("read_at"),
                              "plan": plan or kept.get("plan"), "windows": windows or kept.get("windows") or []}
                save()  # the app ends a worker that takes too long, and one slow login is no reason to lose the others
    return save()
