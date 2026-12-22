"""The Code tab's helper models: which model a delegated helper runs on.

Settings › Providers holds up to eight Chat model choices in priority order,
each tagged with the jobs it is preferred for (hub_config.chat_subagents).
A helper that names a model (choice) starts on it; one that names a role
starts on the first slot tagged for that role; one that names neither takes
the role its form implies - parallel lanes explore, background helpers
background, a single helper work. When no slot carries the role, the list's
own order applies, or with "spread" a rotation through it, so consecutive
helpers and the lanes of one call get different models.

Every helper gets the rest of the list as fallbacks, and its parent's model
last. chat_agents moves a helper to the next one only when its model failed
before the helper ran any tool, so nothing it did can be repeated. With no
list, a helper runs on its parent's model, as it always has.

Accounts are the user's to choose. A helper's candidates hold one account per
provider, the first in the order tried, so a failure (a usage limit above
all) never carries it by itself to another account of the same provider.
"""
from hub_config import CHAT_SUBAGENT_ROLES as ROLES

#: Lanes are read-only (read_file and search_files), so a job that edits or
#: drives the browser cannot be one.
LANE_ROLES = frozenset({"explore", "review", "design", "background"})

ROLE_GUIDANCE = (
    "Set role on delegate (or on each lane) to get the user's model for a job: explore (read-only "
    "investigation), work (edits and commands), background (background helpers), review (checking finished "
    "work, on a model other than yours where one is listed), design (visual and stylistic consistency, "
    "keeping a long piece of work coherent), browser (web pages through the browser tools). Without role, "
    "lanes explore, a background helper uses background and a single helper uses work. Mix roles across "
    "lanes when several perspectives help. A helper whose model fails before it acts moves to the next "
    "model by itself, so do not re-delegate for that.")


def config(owner):
    """The saved helper model list, or None when the user has not set one.

    Read through the owning conversation's transport, which re-reads the
    settings file only when it changes, so an edit in Settings reaches the
    next helper without reopening the chat.
    """
    reader = getattr(getattr(owner, "transport", None), "subagent_settings", None)
    if not callable(reader):
        return None
    try:
        value = reader()
    except Exception:  # noqa: BLE001 - an unreadable file leaves helpers on the parent model
        return None
    return value if isinstance(value, dict) and value.get("slots") else None


def provider(row):
    """The provider a Chat model row runs on: its route's first segment."""
    return row["route"].partition("/")[0]


def one_account(pairs):
    """Keep one account per provider: the first in the order a helper tries.

    Which account does the work, and whose limits it draws on, is decided by
    the user: in the helper list, or by the model a chat or Team seat runs
    on. Moving down the list is automatic, so it must not change that.
    """
    accounts, kept = {}, []
    for row, level in pairs:
        if accounts.setdefault(provider(row), row["account"]) == row["account"]:
            kept.append((row, level))
    return kept


def implied_role(*, parallel, background):
    """The job a helper does when its call names none."""
    if parallel:
        return "explore"
    return "background" if background else "work"


def check_role(role, *, lane):
    """Validate a delegate call's role; None when the call names none."""
    if role is None:
        return None
    if role not in ROLES:
        raise ValueError("Choose a helper role from: " + ", ".join(ROLES) + ".")
    if lane and role not in LANE_ROLES:
        raise ValueError(f"Parallel lanes are read-only, so a {role} helper must be a single delegate call.")
    return role


def available(models, settings):
    """Slots whose model is offered now and can use tools, with its row."""
    rows = {row["id"]: row for row in models}
    return [(slot, rows[slot["model"]]) for slot in settings["slots"]
            if slot["model"] in rows and rows[slot["model"]].get("supportsTools")]


def in_list(models, settings, identifier):
    """True when a model choice holds a slot of the list."""
    return any(row["id"] == identifier for _, row in available(models, settings))


def candidates(models, settings, role, parent_choice, parent_effort, *, offset=0, effort=None, first=None):
    """The (row, effort) pairs one helper tries, in order.

    `first` is a model the call named itself and starts the list. `effort`
    is the call's own reasoning level, used wherever the model supports it;
    otherwise each slot's saved level, or the model's default. The parent's
    model closes the list, with the parent's level. A later model on another
    account of a provider already in the list is left out (one_account).
    """
    slots = available(models, settings)
    tagged = [pair for pair in slots if role in pair[0]["roles"]]
    rest = [pair for pair in slots if role not in pair[0]["roles"]]
    head, tail = (tagged, rest) if tagged else (rest, [])
    if settings.get("unassigned") == "spread" and head:
        turn = offset % len(head)
        head = head[turn:] + head[:turn]
    if role == "review":
        # A second opinion comes from another model than the one asking.
        same = parent_choice.get("route")
        head = [pair for pair in head if pair[1]["route"] != same] + [pair for pair in head if pair[1]["route"] == same]
    ordered = [row for _, row in head + tail]
    saved = {slot["model"]: slot["effort"] for slot, _ in slots}
    if first is not None:
        ordered = [first] + [row for row in ordered if row["id"] != first["id"]]
    pairs = []
    for row in ordered:
        level = effort if effort and effort in row["efforts"] else saved.get(row["id"], "")
        pairs.append((row, level if level in row["efforts"] else ""))
    if parent_choice.get("supportsTools") and all(row["id"] != parent_choice["id"] for row, _ in pairs):
        level = effort if effort and effort in parent_choice["efforts"] else parent_effort
        pairs.append((parent_choice, level if level in parent_choice["efforts"] else ""))
    return one_account(pairs)


def guidance(models, settings):
    """The system-prompt lines that tell a delegating model about the list.

    Empty when no slot's model is offered now. The text changes only when
    the list or the offered models do, so it never unsettles a cached prompt
    between those edits.
    """
    slots = available(models, settings)
    if not slots:
        return ""
    lines = ["Helper models the user chose for delegate, in priority order:"]
    for index, (slot, row) in enumerate(slots, 1):
        roles = ", ".join(slot["roles"]) or "any job"
        level = f"; effort {slot['effort']}" if slot["effort"] and slot["effort"] in row["efforts"] else ""
        lines.append(f"{index}. {row['label']} · {row.get('accountLabel') or 'Default'} (choice `{row['id']}`): {roles}{level}")
    lines.append(ROLE_GUIDANCE)
    if settings.get("strict"):
        lines.append("Helpers may only run on these models: a choice outside the list is refused.")
    else:
        lines.append("Use choice only to insist on one model.")
    return "\n".join(lines)
