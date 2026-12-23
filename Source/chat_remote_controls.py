"""Versioned, bounded control surface for an already-paired phone.

Only presentation fields cross this boundary. Commands name an exact chat and
call the same host handlers as the desktop; credentials and native result
injection are never accepted from a remote client.
"""
from datetime import datetime
import json
import re
from pathlib import Path

from chat_team import MAX_MEMBERS

# 4: the host answers a remote `git_status` with the header's Git panel, and
# Team panels name the request they answer.
# 5: the Tasks board: the global `tasks` panel, the chat-bound `teamTasks`
# panel and their actions (PLAN.md section 15.7).
# 6: Panels (docs/chat-panel.md): Team members carry `rank`, and
# `configure_team` takes ranks and `execution.structure`.
VERSION = 6
TASKS_BYTES = 24000
TEAM_TASKS_BYTES = 16000
ARCHIVE_BYTES = 48000
COMPANION_DETAIL = 1000
TASK_STATUSES = ("pending", "in_progress", "blocked", "paused", "completed")
# A Panel's lanes a companion's cards can name: the newest, and every running one.
MAX_DISPATCHES = 24
FIELDS = {
    "team": ("enabled", "status", "activeMemberID", "activeMemberIDs", "execution", "runUsage", "limitReason", "members"),
    "member": ("id", "name", "label", "choice", "route", "effort", "speed", "responsibility", "status", "nextStep", "contributions", "contributionID", "usage", "context", "failureReason", "waitReason", "pendingChange", "memberStoppedByUser", "rank"),
    "model": ("id", "route", "label", "provider", "accountLabel", "source", "efforts", "speeds", "context", "supportsTools", "presentation", "connectionPresentation"),
    "side": ("id", "label", "route", "effort", "status", "busy", "notice", "entries", "truncated"),
    # A helper: who it works for and on what come before its rows, which are cut first.
    "agent": ("id", "label", "route", "effort", "status", "memberID", "task", "entries", "truncated"),
    "process": ("id", "pid", "command", "status", "code", "output", "started", "ended", "memberID", "route", "truncated"),
    "file": ("path", "oldPath", "status", "added", "deleted", "binary", "diff"),
    "commit": ("hash", "subject", "author", "time", "files", "truncated"),
}


def pick(value, fields):
    return {key: value[key] for key in fields if key in value} if isinstance(value, dict) else {}


def project_dispatches(ledger):
    """A Panel's dispatch ledger for the companion's lane cards: who each lane
    is, its task and how it stands. The lead's brief stays on the Mac."""
    rows = [row for row in ledger if isinstance(row, dict)] if isinstance(ledger, list) else []
    newest = {id(row) for row in rows[-MAX_DISPATCHES:]}
    kept = [row for row in rows if id(row) in newest or row.get("status") in ("queued", "working")]
    projected = []
    for row in kept[-MAX_DISPATCHES * 2:]:
        lane = {key: row[key][:limit] for key, limit in (("id", 128), ("from", 128), ("fromName", 120), ("to", 128), ("toName", 120),
                                                         ("task", 128), ("taskTitle", 160), ("status", 40))
                if isinstance(row.get(key), str)}
        lane.update({key: row[key] for key in ("time", "ended") if type(row.get(key)) in (int, float) and 0 <= row[key] < 10_000_000_000})
        if isinstance(row.get("evidence"), bool): lane["evidence"] = row["evidence"]
        if lane.get("id"): projected.append(lane)
    return projected


def project_run_state(event):
    state = {"busy": event.get("busy") is True, "interrupting": event.get("interrupting") is True,
             "status": str(event.get("status") or "")[:160]}
    started = event.get("turnStartedAt")
    if state["busy"] and type(started) in (int, float) and 0 <= started < 10_000_000_000:
        state["turnStartedAt"] = started
    return state


def presentation(value):
    result = pick(value, ("runtimeProvider", "displayProvider", "accent", "shortCode", "modelLabel"))
    logo = pick(value.get("logo"), ("light", "dark", "template", "tint", "scale", "leadingMarkAspectRatio", "trailingMarkAspectRatio")) if isinstance(value, dict) else {}
    # Remote branding references bundled assets only, never external paths.
    if logo and all(not isinstance(logo.get(k), str) or re.fullmatch(r"provider-logos/provider-logo-[a-z0-9-]+\.png", logo[k]) for k in ("light", "dark")):
        result["logo"] = logo
    return result


def bounded(value, limit=10000):
    """Bound serialized UTF-8, including escapes; retain valid JSON throughout."""
    remaining = [limit]
    def take(item, depth=0):
        if remaining[0] < 64 or depth > 10: return None
        if isinstance(item, dict):
            result = {}
            for key, val in list(item.items())[:64]:
                if remaining[0] < 128: break
                remaining[0] -= len(json.dumps(str(key)).encode()) + 4
                result[str(key)] = take(val, depth + 1)
            return result
        if isinstance(item, list):
            result = []
            for val in item[:256]:
                if remaining[0] < 128: break
                result.append(take(val, depth + 1)); remaining[0] -= 2
            return result
        if isinstance(item, str):
            item = item[:4000]
            while len(json.dumps(item, ensure_ascii=False).encode()) > remaining[0] // 2:
                item = item[:len(item) // 2]
        elif item is not None and type(item) not in (bool, int, float): item = None
        remaining[0] -= len(json.dumps(item, ensure_ascii=False).encode()) + 2
        return item
    return take(value)


# ------------------------------------------------------------- Tasks board (15.7)


def size(value):
    """Serialized UTF-8 bytes, as the frame checks count them."""
    return len(json.dumps(value, ensure_ascii=False).encode())


def epoch(value):
    """ISO 8601 text to whole epoch seconds; None when it does not parse."""
    if type(value) in (int, float) and 0 <= value < 10_000_000_000: return int(value)
    try: return int(datetime.fromisoformat(value).timestamp())
    except (TypeError, ValueError): return None


def clip(value, limit):
    value = value if isinstance(value, str) else ""
    return value if len(value) <= limit else value[:limit - 1] + "…"


def folder(path):
    """A Mac folder as remote_options sends it: {path, name}."""
    return {"path": path, "name": Path(path).name or path} if isinstance(path, str) and path else None


def references(rows):
    """A task's references without their Mac paths."""
    result = []
    for ref in (rows or [])[:16]:
        if not isinstance(ref, dict) or not isinstance(ref.get("id"), str): continue
        item = {"id": ref["id"][:64], "kind": ref.get("kind") if ref.get("kind") in ("image", "file", "link") else "file",
                "name": clip(ref.get("name"), 255)}
        if type(ref.get("size")) is int: item["size"] = ref["size"]
        if isinstance(ref.get("url"), str) and item["kind"] == "link": item["url"] = ref["url"][:2000]
        result.append(item)
    return result


def delivery(row):
    state = (row.get("delivery") or {}).get("state") if isinstance(row.get("delivery"), dict) else None
    return state if state in ("held", "sent") else None


def held(row):
    return row.get("source") == "user" and delivery(row) == "held"


def task_row(row, names=None):
    """A Team task's identity, as the tasks and teamTasks panels share it."""
    owner = row.get("owner") if isinstance(row.get("owner"), str) else ""
    name = row.get("ownerName") if isinstance(row.get("ownerName"), str) else (names or {}).get(owner, "")
    return {"id": str(row.get("id") or "")[:64], "title": clip(row.get("title"), 200), "owner": owner[:128],
            "ownerName": clip(name if owner else "", 120), "status": row.get("status") if row.get("status") in TASK_STATUSES else "pending",
            "source": row.get("source") if row.get("source") in ("user", "member") else None, "delivery": delivery(row)}


def counts(rows):
    result = {status: 0 for status in TASK_STATUSES}
    for row in rows:
        if row.get("status") in result: result[row["status"]] += 1
    result["unassigned"] = sum(1 for row in rows if row.get("status") != "completed" and not row.get("owner"))
    return result


def _fill(row, extras, budget):
    """Add `extras` (key, value) to `row` in order while `row` stays within
    `budget` bytes: lists item by item, text cut to fit. Returns whether all fit."""
    complete = True
    for key, value in extras:
        if isinstance(value, list):
            row[key] = []
            for item in value:
                if size(row) + size(item) + 2 > budget: complete = False; break
                row[key].append(item)
        elif isinstance(value, str):
            row[key] = ""
            room = budget - size(row)
            if room <= 0: complete = False; continue
            text = value
            while text and size(text) > room: text = text[:len(text) // 2]
            if text != value: complete = False
            row[key] = text
        else:
            row[key] = None
            if size(row) - 4 + size(value) <= budget: row[key] = value
            else: complete = False
    return complete


def project_list(rows, budget):
    """The board's projects, in order, as far as `budget` bytes go, and each
    one's index: an item names its project by index, so the paths go once."""
    listed, indexes, used = [], {}, 2
    for row in rows or []:
        if not isinstance(row, dict) or not isinstance(row.get("id"), str) or row["id"] in indexes: continue
        item = {"id": row["id"][:512], "name": clip(row.get("name"), 100)}
        if used + size(item) + 2 > budget: break
        indexes[row["id"]] = len(listed)
        listed.append(item); used += size(item) + 2
    return listed, indexes


def _placed(item, indexes):
    index = (indexes or {}).get(item.get("place")) if isinstance(item.get("place"), str) else None
    return {} if index is None else {"place": index}


def _activity_rows(chats, budget, indexes=None):
    """Keep each chat's leading lane before spending space on its other lanes."""
    def lane_row(lane):
        return {"owner": clip(lane.get("owner"), 128), "name": clip(lane.get("name"), 120), "kind": lane["kind"],
                "title": clip(lane.get("title"), 200), "status": lane.get("status") if lane.get("status") in TASK_STATUSES else "pending",
                "done": lane["done"] if type(lane.get("done")) is int else 0,
                "total": lane["total"] if type(lane.get("total")) is int else 0, "updated": epoch(lane.get("updated"))}

    kept, used, truncated = [], 2, False
    for chat in chats:
        if not isinstance(chat, dict) or not isinstance(chat.get("chat"), str) or not chat["chat"]: continue
        lanes = [lane for lane in chat.get("lanes") or [] if isinstance(lane, dict) and lane.get("kind") in ("tasks", "todos")]
        if not lanes: continue
        row = {"chat": chat["chat"], "title": clip(chat.get("title"), 120), "active": chat.get("active") is True,
               "updated": epoch(chat.get("updated")), "folders": [], "lanes": [lane_row(lanes[0])], "truncated": False,
               **_placed(chat, indexes), **({"asks": chat["asks"]} if chat.get("asks") in ("approval", "question") else {})}
        cost = size(row) + 2
        if used + cost > budget:
            truncated = True
            break
        used += cost
        kept.append((row, chat, lanes))
    for row, chat, lanes in kept:
        for key, items in (("folders", (folder(path) for path in chat.get("folders") or [])),
                           ("lanes", (lane_row(lane) for lane in lanes[1:]))):
            for item in items:
                if item is None: continue
                cost = size(item) + 2
                if used + cost > budget:
                    row["truncated"] = truncated = True
                    break
                row[key].append(item)
                used += cost
    return [row for row, _, _ in kept], truncated


def project_tasks_board(event, budget=TASKS_BYTES - 700):
    """`tasks_board` → the global `tasks` panel: at most 24,000 bytes, every
    Team's identity and every Inbox title before descriptions, members and task
    lists, epoch-second times, and no reference paths."""
    teams = [team for team in (event.get("teams") or []) if isinstance(team, dict) and isinstance(team.get("chat"), str)]
    inbox = [task for task in (event.get("inbox") or [])[:200] if isinstance(task, dict) and isinstance(task.get("id"), str)]
    limit = event.get("limit")
    value = {"version": 1, "limit": limit if type(limit) is int else None,
             "ceiling": event.get("ceiling") if type(event.get("ceiling")) is int else 16,
             "running": event.get("running") if type(event.get("running")) is int else 0,
             "archived": event.get("archived") if type(event.get("archived")) is int else 0,
             "inbox": [], "teams": [], "activity": []}
    for key in ("request", "created"):
        if isinstance(event.get(key), str): value[key] = event[key][:128]
    # Each item's project, by its place in this list; a Host without them sends none.
    projects, indexes = project_list(event.get("projects"), budget // 6)
    if projects: value["projects"] = projects
    budget -= 100  # Room for the truncation marks.
    cores, fulls = [], []
    for team in teams:
        names = {seat.get("id"): seat.get("name") or "" for seat in team.get("members") or [] if isinstance(seat, dict)}
        approval = team.get("approval") if isinstance(team.get("approval"), dict) else None
        rows = [row for row in (team.get("tasks") or [])[:100] if isinstance(row, dict)]
        core = {"chat": team["chat"][:64], "title": clip(team.get("title"), 120), "state": str(team.get("state") or "idle")[:20],
                "approvalMode": str(team.get("approvalMode") or "manual")[:20], "mode": str(team.get("mode") or "task")[:20],
                "enabled": team.get("enabled") is True, "busy": team.get("busy") is True,
                "held": team.get("held") if type(team.get("held")) is int else 0,
                "counts": {key: number for key, number in (team.get("counts") or {}).items() if type(number) is int} or counts(rows),
                "updated": epoch(team.get("updated")),
                "approval": {"id": str(approval.get("id") or "")[:128], "member": clip(approval.get("member"), 120),
                             "summary": "", "detail": ""} if approval else None,
                "waitReason": "", "failure": "", "folders": [], "members": [], "tasks": [], **_placed(team, indexes)}
        # Extension 10: the start of each seat's responsibility, enough for the
        # card's writers and reviewers (ChatTasksRoles reads its first word),
        # and which folders are the Team's own, the ones a companion may take away.
        own = {path for path in (team.get("own") or []) if isinstance(path, str)}
        extras = [("waitReason", clip(team.get("waitReason"), 240)), ("failure", clip(team.get("failure"), 240)),
                  ("members", [{"id": str(seat.get("id") or "")[:128], "name": clip(seat.get("name"), 120),
                                "choice": str(seat.get("choice") or "")[:512], "route": str(seat.get("route") or "")[:160],
                                "status": str(seat.get("status") or "")[:40], "failure": clip(seat.get("failure"), 240),
                                "responsibility": clip(seat.get("responsibility"), 60)}
                               for seat in (team.get("members") or [])[:MAX_MEMBERS] if isinstance(seat, dict)]),
                  ("folders", [{**item, **({"own": True} if item["path"] in own else {})}
                               for item in (folder(path) for path in (team.get("folders") or [])[:16]) if item]),
                  ("tasks", [task_row(row, names) for row in rows])]
        cores.append(core)
        fulls.append((approval, extras))
    # Identity first: every Team, then every Inbox task's title and workspace.
    used = size(value)
    for core in cores:
        cost = size(core) + 2 + 20  # Also reserve this Team's optional truncation flag.
        if used + cost > budget: value["truncated"] = True; break
        value["teams"].append(core); used += cost
    inbox_cores = []
    # Reserve room for activity after Team identities. Small boards spend only
    # what their activity actually costs, and can reclaim unused room below.
    activity = event.get("activity") or []
    activity_budget = (budget - used) // (3 if teams or inbox else 1)
    value["activity"], shortened = _activity_rows(activity, activity_budget, indexes)
    used += size(value["activity"]) - 2
    # A long Inbox may take at most half of what the Teams' identities left.
    ceiling = used + (budget - used) // 2 if value["teams"] else budget
    for task in inbox:
        core = {"id": task["id"][:64], "title": clip(task.get("title"), 200), "workspace": folder(task.get("workspace")),
                "updated": epoch(task.get("updated")), "references": [], "detail": "", **_placed(task, indexes)}
        if used + size(core) + 2 > ceiling: value["truncated"] = True; break
        inbox_cores.append((core, task)); used += size(core) + 2
    value["inbox"] = [core for core, _ in inbox_cores]
    # Then each Team's own share of what is left, approvals first, so one long
    # Team cannot hide the Teams after it; the Inbox's descriptions get the rest.
    kept = value["teams"]
    share = max(0, budget - used) * (2 if inbox_cores else 3) // 3 // max(1, len(kept))
    for core, (approval, extras) in zip(kept, fulls):
        start = size(core)
        if approval:
            # What the user is asked to allow comes before the rest of the card.
            pending = core["approval"]
            pending.update(summary=clip(approval.get("summary"), 500), detail=clip(approval.get("detail"), 2000))
            while size(core) - start > share and (pending["detail"] or pending["summary"]):
                field = "detail" if pending["detail"] else "summary"
                pending[field] = pending[field][:len(pending[field]) // 2]
        if not _fill(core, extras, start + share): core["truncated"] = True
        used += size(core) - start - 20
    for core, task in inbox_cores:
        room = budget - used
        if room <= 64: value["truncated"] = True; break
        start = size(core)
        if not _fill(core, [("references", references(task.get("references"))),
                            ("detail", clip(task.get("detail"), COMPANION_DETAIL))], start + min(room, 2400)):
            value["truncated"] = True
        used += size(core) - start
    if shortened:
        room = budget - size(value) + size(value["activity"])
        value["activity"], shortened = _activity_rows(activity, room, indexes)
        if shortened: value["truncated"] = True
    return value


def project_team_tasks(event, team=None, board=None, budget=TEAM_TASKS_BYTES - 700):
    """`team_tasks` → the chat-bound `teamTasks` panel (16,000 bytes, every row's
    identity first). `team` is the chat's projected Team panel and `board` the
    `tasks` panel, for the roster, names and board membership the host event
    does not carry; None (no Team) answers None."""
    chat = event.get("chat")
    if not isinstance(team, dict) or not team.get("members"):
        return None
    members = [{"id": str(seat.get("id") or "")[:128], "name": clip(seat.get("name"), 120), "choice": str(seat.get("choice") or "")[:512],
                "route": str(seat.get("route") or "")[:160], "status": str(seat.get("status") or "")[:40]}
               for seat in team.get("members", [])[:MAX_MEMBERS] if isinstance(seat, dict)]
    names = {seat["id"]: seat["name"] for seat in members}
    rows = [row for row in (event.get("tasks") or [])[:100] if isinstance(row, dict) and isinstance(row.get("id"), str)]
    on_board = any(isinstance(item, dict) and item.get("chat") == chat for item in ((board or {}).get("teams") or [])) if isinstance(board, dict) else False
    value = {"version": 1, "enabled": team.get("enabled") is True, "onBoard": on_board,
             "held": sum(1 for row in rows if held(row)), "counts": counts(rows), "members": members, "tasks": []}
    budget -= 100
    full = []
    for row in rows:
        core = task_row(row, names)
        core.update(pins=len(row.get("pins") or []) if isinstance(row.get("pins"), list) else 0,
                    updated=epoch(row.get("updated")), completedAt=epoch(row.get("completedAt")), references=[], detail="")
        full.append(core)
    def fits(items): return size(value) + sum(size(item) + 2 for item in items) <= budget
    if not fits(full):
        # A long list keeps every row: keys at their defaults go first (a
        # reader takes a missing key as its default), then titles are cut.
        full = [{key: item for key, item in core.items() if key in ("id", "title", "owner", "status") or item not in (None, "", 0, [])}
                for core in full]
        allowance = 200
        while not fits(full) and allowance > 24:
            allowance //= 2
            for core in full: core["title"] = clip(core["title"], allowance)
            value["truncated"] = True
    cores = []
    for core, row in zip(full, rows):
        if size(value) + size(core) + 2 > budget: value["truncated"] = True; break
        value["tasks"].append(core); cores.append((core, row))
    for core, row in cores:
        room = budget - size(value)
        if room <= 64: value["truncated"] = True; break
        start = size(core)
        # Pin ids let a companion unpin (team_task_user `unpin`); labels are cut short.
        pinned = [{"id": str(pin.get("id") or "")[:64], "kind": str(pin.get("kind") or "")[:16], "label": clip(pin.get("label"), 80)}
                  for pin in (row.get("pins") or [])[:12] if isinstance(pin, dict) and isinstance(pin.get("id"), str)] if isinstance(row.get("pins"), list) else []
        if not _fill(core, [("pinned", pinned), ("references", references(row.get("references"))),
                            ("detail", clip(row.get("detail"), COMPANION_DETAIL))], start + min(room, 2400)):
            value["truncated"] = True
    return value


def team_tasks_panel(event, team=None, board=None):
    """The whole `teamTasks` control event, its notice inside the 16,000 bytes."""
    projected = {"event": "control", "chat": event.get("chat"), "panel": "teamTasks", "value": None,
                 "notice": str(event.get("notice") or "")[:500]}
    projected["value"] = project_team_tasks(event, team, board, TEAM_TASKS_BYTES - size(projected))
    return projected


def project_archive(rows, indexes=None, budget=ARCHIVE_BYTES):
    """The archive for `remote_tasks_archive`: newest first, epoch seconds, at most 48,000 bytes."""
    result, used = [], 32
    for row in rows or []:
        if not isinstance(row, dict) or not isinstance(row.get("id"), str): continue
        item = {"id": row["id"][:64], "chat": str(row.get("chat") or "")[:64], "team": clip(row.get("team"), 120),
                "title": clip(row.get("title"), 200), "detail": clip(row.get("detail"), 600),
                "owner": str(row.get("owner") or "")[:128], "ownerName": clip(row.get("ownerName"), 120),
                "source": row.get("source") if row.get("source") in ("user", "member") else None,
                "completedAt": epoch(row.get("completedAt")), **_placed(row, indexes)}
        if used + size(item) + 2 > budget: break
        result.append(item); used += size(item) + 2
    return result


def project(event, entry_projector):
    kind, value = event.get("event"), None
    panel = kind
    if kind == "tasks_board":
        projected = {"event": "control", "chat": None, "panel": "tasks", "value": None, "notice": str(event.get("notice") or "")[:500]}
        projected["value"] = project_tasks_board(event, TASKS_BYTES - size(projected))
        return projected
    if kind == "team_tasks":
        # MacBridge adds the roster and board membership; alone it has neither.
        return team_tasks_panel(event)
    if kind == "catalogue":
        panel = "models"
        value = [pick(row, FIELDS["model"]) for row in event.get("models", []) if isinstance(row, dict)]
        for row in value:
            if "presentation" in row: row["presentation"] = presentation(row["presentation"])
            if "connectionPresentation" in row: row["connectionPresentation"] = presentation(row["connectionPresentation"])
    elif kind == "remote_options":
        return {"event": "control", "chat": None, "panel": "options", "value": {"version": VERSION, "workspaces": event.get("workspaces", []), "host": event.get("host", {}),
                       **({"workspaceSelection": True} if event.get("workspaceSelection") is True else {})}, "notice": ""}
    elif kind == "blackboard":
        board = event.get("blackboard") or {}
        panel = "blackboard"
        # The board's post text already has a 24 KB cap. Preserve every post
        # rather than truncating its identity or full edit body.
        value = {"posts": [pick(row, ("id", "author", "authorName", "route", "key", "body", "category", "created", "updated", "quote")) for row in board.get("posts", [])[:48]],
                 "attachments": [pick(row, ("id", "name", "kind", "url", "size", "authorName", "source")) for row in board.get("attachments", [])[:64]],
                 "limits": pick(board.get("limits"), ("posts", "bodyBytes", "boardBytes", "usedBytes", "attachments"))}
        return {"event": "control", "chat": event.get("chat"), "panel": panel, "value": value, "notice": str(event.get("notice") or "")[:500]}
    elif kind == "todos":
        todos = event.get("todos")
        value = None
        if isinstance(todos, dict):
            lanes = [row for row in todos.get("lanes", [])[:MAX_MEMBERS] if isinstance(row, dict)]
            shared = todos.get("shared") if isinstance(todos.get("shared"), dict) else None
            # Each list gets its own share of the frame, so one long list cannot
            # hide the lanes after it. Progress counts come from the host.
            share = 20000 // max(1, len(lanes) + (1 if shared else 0))
            def listed(row, keys):
                result = pick(row, keys)
                result["items"] = [pick(item, ("id", "content", "status", "ownerName"))
                                   for item in row.get("items", [])[:24] if isinstance(item, dict)]
                return bounded(result, share)
            value = {"team": todos.get("team") is True,
                     "lanes": [listed(row, ("id", "name", "route", "choice", "done", "total", "updated")) for row in lanes],
                     "shared": listed(shared, ("id", "name", "done", "total", "updated", "revision")) if shared else None}
        return {"event": "control", "chat": event.get("chat"), "panel": "todos", "value": value,
                "notice": str(event.get("notice") or "")[:500]}
    elif kind == "scheduled":
        # Every banked message keeps its identity, time and state in its own
        # share of the frame. Text is cut last and marked, so a phone never
        # saves a shortened copy over the original; Mac paths never cross.
        rows = [row for row in (event.get("scheduled") or [])[:20] if isinstance(row, dict)]
        share, value = 16000 // max(1, len(rows)), []
        for row in rows:
            text = row.get("text") if isinstance(row.get("text"), str) else ""
            item = bounded({**pick(row, ("id", "due", "created", "state", "reason")),
                            "attachments": [pick(file, ("id", "name", "kind", "size")) for file in (row.get("attachments") or [])[:8] if isinstance(file, dict)],
                            "text": text,
                            "mentions": [pick(chip, ("id", "name", "route", "start", "length")) for chip in (row.get("mentions") or [])[:72] if isinstance(chip, dict)]},
                           share)
            item["truncated"] = item.get("text") != text
            # What it waits on, as the label the Mac shows; never a Mac path.
            if isinstance(row.get("after"), dict):
                item["after"] = {key: row["after"][key] for key in ("kind", "label", "route", "met")
                                 if isinstance(row["after"].get(key), (str, int, float)) and not isinstance(row["after"].get(key), bool)}
                if isinstance(item["after"].get("label"), str): item["after"]["label"] = item["after"]["label"][:300]
            value.append(item)
        return {"event": "control", "chat": event.get("chat"), "panel": "scheduled", "value": value,
                "notice": str(event.get("notice") or "")[:500]}
    elif kind == "remote_history":
        return {"event": "history", "chat": event.get("chat"), "before": event.get("before"), "request": event.get("request"),
                "entries": event.get("entries", []), "hasMore": event.get("hasMore", False)}
    elif kind == "remote_turn_changes":
        return {"event": "control", "chat": event.get("chat"), "panel": "turnChanges", "value": event.get("changes", {}), "notice": ""}
    elif kind == "remote_activity":
        # Each record is already built from the owning service's live state.
        # No provider history, input arguments or process environment are used.
        return {"event": "control", "chat": event.get("chat"), "panel": "activity",
                "value": {**project_run_state(event),
                          "rows": [bounded(pick(row, ("id", "name", "route", "status", "entryID", "kind", "tool", "summary", "runningTool", "streaming", "reason", "stopping")), 2400)
                                   for row in event.get("rows", [])[:MAX_MEMBERS] if isinstance(row, dict)]}, "notice": ""}
    elif kind == "team":
        team = event.get("team")
        if isinstance(team, dict):
            value = pick(team, FIELDS["team"])
            value["members"] = [pick(row, FIELDS["member"]) for row in team.get("members", [])[:MAX_MEMBERS]]
            # Only a Panel publishes a ledger (chat_team.public).
            if "dispatches" in team: value["dispatches"] = project_dispatches(team["dispatches"])
            # Pending edits contain configuration, never provider context.
            for member in value["members"]:
                if isinstance(member.get("pendingChange"), dict):
                    member["pendingChange"] = pick(member["pendingChange"], ("remove", "name", "label", "choice", "effort", "speed", "responsibility"))
                for key in ("nextStep", "failureReason", "waitReason"):
                    if isinstance(member.get(key), str): member[key] = member[key][:240]
            # Reserve room for every roster identity before verbose member
            # text, so long responsibilities cannot hide later members.
            # Editable configuration must round-trip losslessly.
            for member in value["members"]:
                limits = {"id": 128, "name": 120, "choice": 512, "effort": 40, "speed": 40, "responsibility": 2000, "status": 40, "rank": 20}
                exact = {key: str(member[key])[:limit] for key, limit in limits.items() if key in member and member[key] is not None}
                display = bounded(member, 1400)
                member.clear(); member.update(display); member.update(exact)
            return {"event": "control", "chat": event.get("chat"), "panel": "team", "value": value,
                    "notice": str(event.get("notice") or "")[:500], **answered(event)}
    elif kind in {"side", "agents"}:
        def discussion(row, fields="side"):
            result = pick(row, FIELDS[fields])
            result["entries"] = [entry_projector(e) for e in row.get("entries", [])[-12:] if isinstance(e, dict)]
            return result
        value = discussion(event["side"]) if kind == "side" and isinstance(event.get("side"), dict) else None
        if kind == "agents":
            value = [discussion(row, "agent") for row in event.get("agents", [])[-8:]]
            for row in value:
                if isinstance(row.get("task"), str): row["task"] = row["task"][:200]
                row.update(bounded({key: item for key, item in row.items() if key != "entries"}, 1100))
                # Every helper has its share, so a long one cannot hide the newest.
                row["entries"] = bounded(row["entries"], max(256, 9000 // len(value) - size({**row, "entries": []})))
    elif kind == "processes":
        value = [pick(row, FIELDS["process"]) for row in event.get("processes", [])[:32]]
    elif kind == "git_status":
        # The header's Git line: the branch and the working tree's counts,
        # null when the folder is not a repository (chat_git.git_status).
        status, panel = event.get("status"), "git"
        if isinstance(status, dict):
            def count(key):
                number = status.get(key)
                return number if type(number) is int and number >= 0 else None
            def text(key):
                return str(status[key])[:160] if isinstance(status.get(key), str) else None
            value = {"branch": text("branch") or "", "files": count("files") or 0, "added": count("added") or 0,
                     "deleted": count("deleted") or 0, "ahead": count("ahead") or 0, "behind": count("behind"),
                     "upstream": text("upstream")}
    elif kind == "git_changes":
        changes = event.get("changes") or {}
        panel = "changes"
        value = {"files": [pick(row, FIELDS["file"]) for row in changes.get("files", [])[:64]],
                 "commits": [{**pick(row, FIELDS["commit"]), "files": [pick(f, FIELDS["file"]) for f in row.get("files", [])[:8]]} for row in changes.get("commits", [])[:8]],
                 "truncated": changes.get("truncated", False)}
    elif kind == "plugins":
        panel, value = "browserEnabled", event.get("browserUse") is True
    elif kind == "remote_configuration":
        panel, value = "configuration", pick(event, ("choice", "effort", "speed", "approvalMode", "workspace", "busy", "runBusy", "interrupting", "status", "usage"))
    elif kind == "side_delta":
        return {"event": "side_delta", "chat": event.get("chat"), "side": event.get("side"),
                "id": event.get("id"), "text": str(event.get("text") or "")[:4000],
                "offset": max(0, event.get("offset", 0)) if type(event.get("offset", 0)) is int else 0}
    elif kind == "remote_browser":
        if event.get("tool") == "browser_list" and not event.get("isError"):
            details = event.get("details") if isinstance(event.get("details"), dict) else {}
            selected = str(details.get("selected_tab_id") or "")[:64]
            tabs = details.get("tabs") if isinstance(details.get("tabs"), list) else []
            # Preserve selected identity first and do not serialize the legacy
            # duplicate `pages` array ahead of the tab list.
            rows = [row for row in tabs if isinstance(row, dict) and row.get("tab_id") == selected]
            rows += [row for row in tabs if isinstance(row, dict) and row.get("tab_id") != selected]
            kept, used = [], 0
            for row in rows:
                item = {key: str(row.get(key) or "")[:limit] for key, limit in
                        (("tab_id", 64), ("title", 160), ("url", 256))}
                item["navigation_id"] = row.get("navigation_id") if type(row.get("navigation_id")) is int else 0
                length = len(json.dumps(item, ensure_ascii=False).encode()) + 2
                if used + length > 12000: break
                kept.append(item); used += length
            value = {"request": str(event.get("request") or "")[:128], "tool": "browser_list",
                     "details": {"selected_tab_id": selected, "tabs": kept,
                                 "total_tabs": len(tabs), "truncated": len(kept) < len(tabs)}}
            # Keep the established `browser` panel for older companions; the
            # companion mirrors it into `browserTabs` for tab-aware clients.
            return {"event": "control", "chat": event.get("chat"), "panel": "browser", "alsoPanel": "browserTabs",
                    "value": value, "notice": ""}
        panel, value = "browser", pick(event, ("summary", "text", "details", "isError", "tool", "request"))
    elif kind == "remote_browser_preview":
        image = event.get("image")
        if not isinstance(image, str) or len(image) > 44000 or not re.fullmatch(r"[A-Za-z0-9+/]*={0,2}", image): return None
        value = {"image": image, "request": str(event.get("request") or "")[:128],
                 "tab_id": str(event.get("tab_id") or "")[:64], "navigation_id": event.get("navigation_id")}
        # Older companions request a preview without a tab identifier and
        # continue receiving the original plain image string.
        if not event.get("tab_id"): value = image
        return {"event": "control", "chat": event.get("chat"), "panel": "browserPreview", "value": value, "notice": ""}
    else: return None
    budget = 16000 if panel in {"models", "browser", "team"} else 10000
    return {"event": "control", "chat": event.get("chat"), "panel": panel,
            "value": bounded(value, budget), "notice": str(event.get("notice") or "")[:500],
            **(answered(event) if panel == "team" else {})}


def answered(event):
    """The request a Team panel answers, so a companion can tell its own
    change's outcome from any other update; absent when there is none."""
    request = event.get("request")
    return {"request": request} if isinstance(request, str) and 0 < len(request) <= 128 else {}


COMMANDS = {
    "remote_workspace": ("workspace", "expectedWorkspace"),
    # Extension 10: Send and Start Fresh carries the sent chat's setup.
    "remote_options": (), "remote_models": ("offset",),
    "remote_create": ("choice", "workspace", "effort", "approvalMode", "speed", "team"),
    "remote_history": ("before",), "remote_upload_begin": ("upload", "name", "size", "sha256"),
    "remote_attachment_read": ("attachment", "offset", "revision"),
    "remote_attachment_thumbnail": ("attachment",),
    "remote_upload_chunk": ("upload", "offset", "data"), "remote_upload_finish": ("upload",), "remote_upload_drop": ("upload",),
    "remote_send": ("text", "uploads", "mentions", "steer"), "remote_board_attach": ("uploads",),
    "remote_schedule": ("text", "uploads", "mentions", "due"), "schedule_edit": ("scheduled", "due", "text", "mentions"),
    "schedule_cancel": ("scheduled",), "schedule_send": ("scheduled",),
    "blackboard": (), "blackboard_post": ("key", "body", "category", "quote"),
    "blackboard_remove": ("post",), "blackboard_attach": ("url", "title"), "blackboard_detach": ("attachment",),
    "remote_inspect": (), "inspect_git": (), "git_status": (), "processes": (), "clear_processes": (),
    "configure": ("choice", "effort", "speed", "approvalMode", "expectedWorkspace"),
    "configure_team": ("enabled", "members", "execution"),
    "team_resume": ("member",), "team_member_start": ("member",), "team_member_stop": ("member",),
    "stop_process": ("process",), "open_side": ("choice", "effort"),
    "side_send": ("side", "text"), "side_model": ("side", "choice", "effort"),
    "side_stop": ("side",), "close_side": ("side",),
    "remote_browser": ("tool", "arguments"),
    # The selected chat's Team task board (the inspector's), as the Mac inspector sends it.
    "team_task_user": ("title", "detail", "task", "expectedOwner", "owner", "status", "pin", "unpin"),
    # Extension 9: the rail's menu renames or deletes any chat, not only the selected one.
    "rename": ("title",), "delete": (),
    # Extension 11: a solo chat's failed turn, tried again as the Mac's button does.
    "retry": (),
}
CHAT_LIST_ACTIONS = frozenset({"rename", "delete"})

# Extension 7: the Tasks board. Global: no chat; a Team is the `team` argument.
TASK_COMMANDS = {
    "remote_tasks": (), "remote_tasks_archive": (),
    "task_upload_begin": ("upload", "name", "size", "sha256"), "task_upload_chunk": ("upload", "offset", "data"),
    "task_upload_finish": ("upload",), "task_upload_drop": ("upload",),
    "task_create": ("title", "detail", "workspace", "uploads", "links", "team", "owner"),
    "task_update": ("task", "team", "expectedUpdated", "title", "detail", "workspace"),
    "task_give": ("task", "team", "owner"), "task_take_back": ("task", "team"), "task_delete": ("task", "team"),
    "task_send_now": ("team",), "task_assign": ("team", "task", "owner", "expectedOwner"),
    "team_create": ("name", "folders", "approvalMode", "members", "execution"),
    "board_add": ("team",), "board_remove": ("team",), "board_limit": ("limit",),
    "board_approve": ("team", "approval", "allow"),
    # Extension 10: the archive's Clear, and a Team's own folders taken away.
    "archive_clear": (), "team_folders": ("team", "folders"),
}
GLOBAL_ACTIONS = frozenset({"remote_options", "remote_models", "remote_create", *TASK_COMMANDS})
HEX = re.compile(r"[0-9a-f]{32}\Z")
ROW_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\Z")  # chat_todos.ID


def _team(args, required=True):
    team = args.get("team")
    if team is None and not required: return None
    if not isinstance(team, str) or not HEX.fullmatch(team): raise ValueError("Choose a Team on the board.")
    return team


def _task(args, *, inbox):
    task = args.get("task")
    if not isinstance(task, str) or not (HEX if inbox else ROW_ID).fullmatch(task): raise ValueError("This task no longer exists.")
    return task


def _member(args, key):
    value = args.get(key, "")
    if value is None: value = ""
    if not isinstance(value, str) or len(value) > 128: raise ValueError("Choose a current Team member.")
    return value


FRESH_MEMBER_KEYS = ("choice", "name", "effort", "speed", "responsibility")


def _fresh_team(team):
    """The Team a Send and Start Fresh chat starts with: the sent chat's
    roster, each member's settings only, as the Mac's Cmd+Return sends it.
    chat_team checks the choices themselves when the chat is made."""
    if not isinstance(team, dict) or set(team) - {"enabled", "members"} or team.get("enabled") is not True:
        raise ValueError("Invalid Team for the new chat.")
    members = team.get("members")
    if not isinstance(members, list) or not 1 <= len(members) <= MAX_MEMBERS:
        raise ValueError(f"A Team has one to {MAX_MEMBERS} members total, including the current chat model.")
    out = []
    for member in members:
        if not isinstance(member, dict) or set(member) - set(FRESH_MEMBER_KEYS) or not isinstance(member.get("choice"), str):
            raise ValueError("Invalid Team member settings.")
        if any(not isinstance(member[key], str) for key in member): raise ValueError("Invalid Team member settings.")
        out.append({key: member[key] for key in FRESH_MEMBER_KEYS if key in member})
    return {"enabled": True, "members": out}


def task_command(action, args, request_id):
    """A Tasks board control as the host command it runs (15.7)."""
    if not isinstance(args, dict) or set(args) - set(TASK_COMMANDS[action]): raise ValueError("Unexpected control fields")
    limit = 180000 if action == "team_create" else 64000 if action in {"task_create", "task_update"} else 32000
    if size(args) > limit: raise ValueError("Control request too large")
    request = {"request": request_id}
    if action == "remote_tasks": return {"command": "tasks_subscribe", **request}
    if action in {"remote_tasks_archive", "task_upload_begin", "task_upload_chunk", "task_upload_finish", "task_upload_drop"}:
        return {"command": "remote_" + action if action.startswith("task_") else action, **args, **request}
    if action == "task_create":
        if not isinstance(args.get("title"), str): raise ValueError("Give the task a title of at most 200 characters.")
        uploads, links = args.get("uploads", []), args.get("links", [])
        if (not isinstance(uploads, list) or len(uploads) > 8 or len(set(map(str, uploads))) != len(uploads)
                or any(not isinstance(u, str) or not HEX.fullmatch(u) for u in uploads)):
            raise ValueError("Invalid attachment handles")
        if not isinstance(links, list) or len(links) > 8: raise ValueError("A task holds at most 8 files and 8 links.")
        for link in links:
            if not isinstance(link, dict) or not isinstance(link.get("url"), str) or set(link) - {"url", "name"}:
                raise ValueError("Links must start with http:// or https://.")
        team = _team(args, required=False)
        if team is None and args.get("owner"): raise ValueError("Choose a Team on the board.")
        return {"command": "remote_task_create", **args, **({"owner": _member(args, "owner")} if team else {}), **request}
    if action == "task_update":
        team = _team(args, required=False)
        expected = args.get("expectedUpdated")
        if type(expected) is float and expected.is_integer(): expected = int(expected)
        if type(expected) is not int or expected < 0: raise ValueError("This task changed. Try again with the latest version.")
        return {"command": "remote_task_update", **args, "task": _task(args, inbox=team is None), "expectedUpdated": expected, **request}
    if action == "task_give":
        return {"command": "task_give", "task": _task(args, inbox=True), "team": _team(args), "owner": _member(args, "owner"), **request}
    if action == "task_take_back":
        return {"command": "task_take_back", "task": _task(args, inbox=False), "team": _team(args), **request}
    if action == "task_delete":
        team = _team(args, required=False)
        return {"command": "task_delete", "task": _task(args, inbox=team is None), **({"team": team} if team else {}), **request}
    if action == "task_send_now": return {"command": "task_send_now", "team": _team(args), **request}
    if action == "task_assign":
        if not isinstance(args.get("expectedOwner"), str): raise ValueError("This task changed. Try again with the latest assignment.")
        team = _team(args)
        return {"command": "remote_team_task_user", "chat": team, "id": team, "task": _task(args, inbox=False),
                "owner": _member(args, "owner"), "expectedOwner": _member(args, "expectedOwner"), **request}
    if action == "team_create":
        if not isinstance(args.get("folders"), list) or any(not isinstance(item, str) for item in args["folders"]):
            raise ValueError("Choose folders that exist.")
        if not isinstance(args.get("members"), list): raise ValueError(f"A Team has one to {MAX_MEMBERS} members total, including the current chat model.")
        if args.get("approvalMode") not in ("manual", "accept_edits", "yolo"): raise ValueError("Choose an approval mode.")
        if "execution" in args and args["execution"] is not None and not isinstance(args["execution"], dict): raise ValueError("Invalid Team run settings.")
        return {"command": "remote_team_create", **args, **request}
    if action in {"board_add", "board_remove"}: return {"command": action, "chat": _team(args), **request}
    if action == "archive_clear": return {"command": "archive_clear", **request}
    if action == "team_folders":
        # A companion only takes folders away: the Mac checks what is left is
        # some of the Team's own folders (chat_tasks._team_folders).
        folders = args.get("folders")
        if not isinstance(folders, list) or len(folders) > 8 or any(not isinstance(item, str) or not item or len(item) > 4096 for item in folders):
            raise ValueError("Choose folders that exist.")
        return {"command": "team_folders", "chat": _team(args), "folders": folders, "removeOnly": True, **request}
    if action == "board_limit":
        value = args.get("limit")
        if "limit" not in args or not (value is None or type(value) is int and 1 <= value <= 16): raise ValueError("Choose no limit or 1 to 16.")
        return {"command": "board_limit", "limit": value, **request}
    if action == "board_approve":
        approval, allow = args.get("approval"), args.get("allow")
        if not isinstance(approval, str) or not re.fullmatch(r"[0-9a-f]{16,64}", approval): raise ValueError("approval id required")
        if allow is not True and allow is not False: raise ValueError("approval must be exactly true or false")
        team = _team(args)
        return {"command": "approve", "chat": team, "id": approval, "allow": allow}
    raise ValueError("Unsupported control action")


def command(params, request_id):
    action, args, chat = params.get("action"), params.get("arguments", {}), params.get("chat")
    if isinstance(action, str) and action in TASK_COMMANDS: return task_command(action, args, request_id)
    if not isinstance(action, str) or action not in COMMANDS: raise ValueError("Unsupported control action")
    if action not in {"remote_options", "remote_models", "remote_create"} and (not isinstance(chat, str) or not re.fullmatch(r"[0-9a-f]{32}", chat)): raise ValueError("Exact chat required")
    if not isinstance(args, dict) or set(args) - set(COMMANDS[action]): raise ValueError("Unexpected control fields")
    byte_limit = 180000 if action in {"configure_team", "remote_send", "remote_schedule", "schedule_edit"} else 32000
    if len(json.dumps(args, ensure_ascii=False).encode()) > byte_limit: raise ValueError("Control request too large")
    if action == "remote_workspace" and not all(isinstance(args.get(k), str) and 0 < len(args[k]) <= 4096 for k in ("workspace", "expectedWorkspace")):
        raise ValueError("Choose a workspace for the selected chat.")
    if action == "remote_create" and (not isinstance(args.get("choice"), str) or not isinstance(args.get("workspace"), str)): raise ValueError("Choose a model and Mac workspace")
    if action == "remote_create":
        if "approvalMode" in args and args["approvalMode"] not in ("manual", "accept_edits", "yolo"): raise ValueError("Invalid approval mode")
        if "speed" in args and (not isinstance(args["speed"], str) or len(args["speed"]) > 40): raise ValueError("Invalid speed")
        if "team" in args: args = {**args, "team": _fresh_team(args["team"])}
    if action == "remote_history" and (not isinstance(args.get("before"), str) or len(args["before"]) > 128): raise ValueError("History cursor required")
    if action in {"schedule_edit", "schedule_cancel", "schedule_send"} and (not isinstance(args.get("scheduled"), str) or not re.fullmatch(r"[0-9a-f]{32}", args["scheduled"])): raise ValueError("Exact scheduled message required")
    if action == "schedule_edit" and "mentions" in args:
        # The same chip checks as a phone send, before the host sees them.
        from chat_remote import mention_chips
        args = {**args, "mentions": mention_chips(args["mentions"])}
    if action in {"remote_send", "remote_board_attach", "remote_schedule"}:
        uploads = args.get("uploads", [])
        if not isinstance(uploads, list) or len(uploads) > 8 or any(not isinstance(u, str) or not re.fullmatch(r"[0-9a-f]{32}", u) for u in uploads): raise ValueError("Invalid attachment handles")
        if "steer" in args and not isinstance(args["steer"], bool): raise ValueError("Steer must be true or false")
    if action == "configure":
        if not args or not isinstance(args.get("expectedWorkspace"), str): raise ValueError("Refresh this chat before changing its configuration")
        if "approvalMode" in args and args["approvalMode"] not in ("manual", "accept_edits", "yolo"): raise ValueError("Invalid approval mode")
    if action in {"side_send", "side_model", "side_stop", "close_side"}:
        if not isinstance(args.get("side"), str) or not re.fullmatch(r"[0-9a-f]{32}", args["side"]): raise ValueError("Exact Side Chat required")
    if action in {"team_member_start", "team_member_stop"} and not isinstance(args.get("member"), str): raise ValueError("Exact member required")
    if action == "stop_process" and not isinstance(args.get("process"), str): raise ValueError("Exact process required")
    if action == "rename" and (not isinstance(args.get("title"), str) or not args["title"].strip() or len(args["title"]) > 120):
        raise ValueError("Use a chat title of at most 120 characters.")
    if action == "side_send" and (not isinstance(args.get("text"), str) or not args["text"].strip()): raise ValueError("Message required")
    if action == "remote_browser":
        if args.get("tool") not in {"browser_new", "browser_open", "browser_navigate", "browser_list", "browser_select", "browser_observe", "browser_act", "browser_close", "browser_remote_preview"}: raise ValueError("Unsupported browser action")
        if not isinstance(args.get("arguments", {}), dict): raise ValueError("Invalid browser arguments")
    if action == "team_task_user":
        if "task" in args:
            _task(args, inbox=False)
            if not isinstance(args.get("expectedOwner"), str): raise ValueError("This task changed. Try again with the latest assignment.")
        elif not isinstance(args.get("title"), str): raise ValueError("A task's title must be text.")
        # Checked on the host before it runs, so a refusal answers the control.
        action = "remote_team_task_user"
    return {"command": action, "id": chat, "chat": chat, "request": request_id, **args,
            **({"_remoteControl": True} if action.startswith("blackboard") or action == "configure_team" else {})}
