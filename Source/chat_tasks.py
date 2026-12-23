"""The Tasks board: the user's Inbox, the Teams on the board, and the feeder.

A Team is a Code chat with a roster; the board never runs a model. Its own
state is `chats/tasks.json` (the Inbox, board order, the optional run limit and
the archive of finished tasks). What it shows of each Team comes from the
chat's metadata line (`header`, written by ChatStore.save beside the schedule
header) and from running sessions, so neither a starting Host nor a refresh
reads a transcript.

A task given to a Team is a row of the chat's `teamTasks` (chat_todos) with
`source: "user"` and `delivery: {"state": "held"}`. The feeder posts every held
task of an idle Team as one user message, the user's own words, through
ChatHost.handle exactly as a typed send; the rows turn `sent` in the same save
as the message. Rows a member made, and rows Code's inspector added, have no
`delivery` and are never posted. The optional limit is checked here only:
ChatHost.handle never refuses a send the user typed because of the board.

Everything here runs on the serial command owner, except `record` (called on
every chat save, from whichever thread saves) and `publish` (also called from
ChatHost.publish_summaries). Lock order: a service's mutex, then the Host's
metadata lock, then `Board.lock`; nothing takes a service mutex while holding
`Board.lock`. docs/chat-tasks.md is the contract.
"""
from __future__ import annotations

import copy
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import threading
from types import SimpleNamespace
import uuid
from urllib.parse import urlsplit

import chat_execution
import chat_inspector
import chat_schedule
import chat_team
import chat_todos
from chat_attachments import MAX_FILE_BYTES, MAX_FILES, MAX_TOTAL_BYTES, prepare_attachments
from chat_workspaces import NO_FOLDER, workspace_identity

VERSION = 1
COMMANDS = {"tasks_subscribe", "task_create", "task_update", "task_give", "task_take_back", "task_delete",
            "task_send_now", "task_run_worktree", "team_create", "team_folders", "board_add", "board_remove", "board_order",
            "board_limit", "tasks_archive", "archive_clear"}
MAX_TITLE = chat_todos.MAX_CONTENT
MAX_DETAIL = chat_todos.MAX_DETAIL
MAX_INBOX = 200
MAX_LINKS = 8
MAX_REFERENCES = chat_todos.MAX_REFERENCES
MAX_NAME = 255
MAX_URL = 2000
MAX_ARCHIVE = 500
MAX_FOLDERS = 8
MAX_LIMIT = 16
MAX_TEAM_NAME = 120
BOARD_DETAIL = 600
SEAT_TEXT = 240
MAX_MESSAGE = 100_000
TASK_ID = re.compile(r"[0-9a-f]{32}\Z")

TITLE = "Give the task a title of at most 200 characters."
DETAIL = "Keep the description to 8,000 characters."
COUNT = "A task holds at most 8 files and 8 links."
SIZE = "Files may be up to 8 MiB each and 20 MiB in all."
LINK = "Links must start with http:// or https://."
LINK_NAME = "Keep a link's name to 255 characters."
FILE = "Choose an attachment file."
INBOX_FULL = "The Inbox holds at most 200 tasks."
TEAM = "Choose a Team on the board."
MEMBER = "Choose a current Team member."
CHANGED = "This task changed. Try again with the latest version."
SENT_EDIT = "This task was already sent to the Team. Send them a message to change it."
NOT_IN_INBOX = "This task is no longer in the Inbox."
EXISTS = "That task already exists on this Team."
FULL = "The Team task list is full."
TAKE_BACK = "Only a task the Team has not been sent can come back."
SENT_DELETE = "This task was already sent to the Team."
GONE = "This task no longer exists."
NOTHING = "Nothing is waiting for this Team."
NAME = "Name the Team (at most 120 characters)."
FOLDERS = "Choose folders that exist."
MODE = "Choose an approval mode."
STOP_FOLDERS = "Stop this Team before changing its folders."
ADD_FOLDERS = "Add folders to a Team in Provider Hub on your Mac."
STOP_ADD = "Stop this chat before putting it on the board."
CHAT = "Choose an existing chat."
LIMIT = "Choose no limit or 1 to 16."
REQUEST = "Invalid request ID."
APPROVAL_MODES = ("manual", "accept_edits", "yolo")


def _now():
    return datetime.now(timezone.utc).isoformat()


def _clip(value, limit):
    value = value if isinstance(value, str) else ""
    return value if len(value) <= limit else value[:limit - 1] + "…"


def _units(text):
    """Length in UTF-16 code units, as the composer's chips count."""
    return len(text.encode("utf-16-le", "surrogatepass")) // 2


# ----------------------------------------------------------------- projection


def folders(chat):
    """A chat's own folders beyond its primary (15.6): absolute paths, in order.

A damaged value counts as none; callers that compute roots treat a chat
without folders exactly as before this feature.
"""
    value = chat.get("folders") if isinstance(chat, dict) else None
    if not isinstance(value, list):
        return []
    primary, result = chat.get("workspace"), []
    for item in value[:MAX_FOLDERS]:
        if isinstance(item, str) and item and len(item) <= 4096 and os.path.isabs(item) and item != primary and item not in result:
            result.append(item)
    return result


class Projects:
    """Code's projects, for saying which one each thing on the board is in.

    The rules and the order are the Mac app's (ChatTasksProjects.swift and
    ChatWorkspaceGroup.rail): projects of several folders first, then the
    saved folders, then what Code does not list, and No Folder last.

    The board is worked out on every change, so `paths` keeps what each
    folder Code does not list resolved to; it outlives this object.
    """
    def __init__(self, workspaces, paths):
        saved = workspaces.catalogue()
        self.workspaces, self.paths = workspaces, paths
        self.named = {row["id"]: row for row in saved["namedProjects"]}
        self.folders = set(saved["folders"])
        self.primaries = {}
        for identifier, row in self.named.items(): self.primaries.setdefault(row["folders"][0], identifier)
        order = [*saved["folders"], *self.named]
        order.sort(key=lambda key: len(self.named[key]["folders"]) < 2 if key in self.named else not saved["projects"].get(key))
        self.rank = {key: index for index, key in enumerate(order)}
        self.used = {}

    def place(self, workspace, project=None, repository=None, *, task=False):
        """The project's id: a chat's named project, the repository its
        worktree was made from, or its folder. A task's folder that Code lists
        only as a named project's primary means that project."""
        if isinstance(project, str) and project in self.named:
            key = project
        else:
            path = repository or workspace
            if not isinstance(path, str) or not path: key = NO_FOLDER
            elif path in self.folders: key = path
            else: key = self._resolved(path)
            if task and key not in self.folders: key = self.primaries.get(key, key)
        self.used[key] = True
        return key

    def _resolved(self, path):
        key = self.paths.get(path)
        if key is None:
            key = self.workspaces.display_path(path)
            if key != NO_FOLDER:
                try: key = workspace_identity(key)
                except (OSError, ValueError, RuntimeError): pass
            if len(self.paths) >= 1000: self.paths.clear()
            self.paths[path] = key
        return key

    def _name(self, key):
        if key in self.named: return self.named[key]["name"]
        if key == NO_FOLDER: return "No Folder"
        return "Home" if key == os.path.expanduser("~") else os.path.basename(key.rstrip("/")) or key

    def listed(self):
        """Every project something was placed in, in Code's order."""
        keys = sorted(self.used, key=lambda key: (key == NO_FOLDER, self.rank.get(key, len(self.rank))))
        return [{"id": key, "name": self._name(key)} for key in keys]


def _asking(service):
    """What a chat waits on its user for: its pending approval, and whether a question is open."""
    if service is None: return None, False
    approval, question = getattr(service, "approval", None), False
    if service.chat:
        try:
            question = any(isinstance(row, dict) and (row.get("question") or {}).get("status") == "pending"
                           for row in list(service.chat["entries"][-200:]))
        except (TypeError, KeyError, AttributeError):
            question = False
    return approval, question


def _seat(member):
    usage, context = member.get("usage"), member.get("context")
    return {"id": member.get("id"), "name": member.get("name"), "choice": member.get("choice"),
            "route": member.get("route"), "effort": member.get("effort") or "", "status": member.get("status") or "ready",
            "nextStep": _clip(member.get("nextStep"), SEAT_TEXT), "failure": _clip(member.get("failureReason"), SEAT_TEXT),
            "responsibility": _clip(member.get("responsibility"), SEAT_TEXT),
            "usage": usage if type(usage) is int else None, "context": context if type(context) is int else None}


def header(chat):
    """The board's projection in a Team chat's metadata line: `{"board": …}`.

Small by design (at most 12 seats with bounded text); chats without a Team get
nothing, so their saved line is unchanged.
"""
    team = chat.get("team") if isinstance(chat, dict) else None
    if not isinstance(team, dict) or not isinstance(team.get("members"), list) or not team["members"]:
        return {}
    try:
        mode = chat_execution.policy(team)["mode"]
    except (ValueError, TypeError, KeyError):
        mode = "task"
    board = {"seats": [_seat(member) for member in team["members"][:chat_team.MAX_MEMBERS] if isinstance(member, dict)],
             "enabled": team.get("enabled") is True, "mode": mode, "status": str(team.get("status") or "ready")[:40]}
    if chat.get("status") == "error":
        failure = next((row.get("text") for row in reversed(chat.get("entries") or [])
                        if isinstance(row, dict) and row.get("kind") == "error" and isinstance(row.get("text"), str)), "")
        if failure: board["failure"] = _clip(" ".join(failure.split()), SEAT_TEXT)
    return {"board": board}


def _activity_lanes(chat, rows, board):
    """One representative item per assignment lane or checklist, with its own denominator."""
    seats = (board or {}).get("seats")
    names = {seat["id"]: seat["name"] for seat in seats if isinstance(seat, dict)
             and isinstance(seat.get("id"), str) and isinstance(seat.get("name"), str)} if isinstance(seats, list) else {}
    priorities = {"blocked": 0, "in_progress": 1, "paused": 2, "pending": 3, "completed": 4}
    lanes = []

    def append(owner, name, kind, items, updated, title_key):
        # Among equal states prefer the latest assignment; checklist order is the author's.
        first = min(items, key=lambda item: priorities[item["status"]])
        done, total = chat_todos.counts(items)
        lanes.append({"owner": owner, "name": name, "kind": kind, "title": first[title_key],
                      "status": first["status"], "done": done, "total": total, "updated": updated})

    assigned = {}
    for row in sorted(rows, key=lambda row: row.get("updated") or row.get("completedAt") or "", reverse=True):
        assigned.setdefault(row.get("owner", ""), []).append(row)
    for owner, items in assigned.items():
        append(owner, names.get(owner) or ("Former member" if owner else "Unassigned"), "tasks", items,
               items[0].get("updated") or items[0].get("completedAt") or "", "title")
    try:
        lists = chat_todos.lists(chat)
    except (ValueError, TypeError, KeyError):
        lists = {}
    for owner, saved in lists.items():
        if saved["items"]:
            name = {chat_todos.MAIN: "This chat", chat_todos.SHARED: "Shared"}.get(owner) or names.get(owner) or "Former member"
            append(owner, name, "todos", saved["items"], saved["updated"], "content")
    # Show the most actionable lane on the compact row, newest first for ties.
    lanes.sort(key=lambda lane: lane["updated"], reverse=True)
    lanes.sort(key=lambda lane: priorities[lane["status"]])
    return lanes


def _slim(chat, *, saved):
    """What the board keeps of one chat between saves; None when it has nothing."""
    try:
        rows = chat_todos.tasks(chat)
    except (ValueError, TypeError, KeyError):
        rows = []
    board = chat.get("board") if saved else header(chat).get("board")
    if not isinstance(board, dict):
        board = None
    own = folders(chat)
    lanes = _activity_lanes(chat, rows, board)
    if not lanes and board is None and not own:
        return None
    ended = chat.get("lastTaskRunEnded")
    updated = max([ended if isinstance(ended, str) else "", *(lane["updated"] for lane in lanes)])
    launch = chat.get("taskWorktree")
    keys = ("repository", "branch", "baseBranch", "baseCommit")
    worktree = ({key: launch[key] for key in keys} if isinstance(launch, dict) and launch.get("path") == chat.get("workspace")
                and all(isinstance(launch.get(key), str) for key in keys) else None)
    return {"teamTasks": rows if saved else copy.deepcopy(rows), "board": board, "folders": own,
            "activity": lanes, "activityUpdated": updated, "taskWorktree": worktree}


def _completed(slim):
    rows = (slim or {}).get("teamTasks") or []
    return {(row["id"], row.get("completedAt") or row.get("updated") or ""): row for row in rows if row["status"] == "completed"}


def held(row):
    delivery = row.get("delivery")
    return row.get("source") == "user" and isinstance(delivery, dict) and delivery.get("state") == "held"


def _created(row):
    return row.get("created") or row.get("updated") or ""


# ------------------------------------------------------------------- messages


def _attachment(reference):
    item = {"path": reference["path"]}
    sidecar = Path(reference["path"]).parent.parent / (reference["id"] + ".txt")
    try:
        item["extractedText"] = sidecar.read_text(encoding="utf-8")
    except OSError:
        pass
    return item


def compose(chat, rows, *, vision=True):
    """One message for `rows` (held, oldest first): (text, mentions, attachments, ids).

Every row goes unless the message's own limits (8 files, 20 MiB, 100,000
characters) would be passed; the rest wait for the next message. When every
task in it has an owner, the message carries the chips the composer draws for
`@Name`, so only those members take the turn.
"""
    team = chat.get("team") if chat_team.enabled(chat) else None
    members = {member["id"]: member for member in (team or {}).get("members", [])}
    batch, files, size, length = [], 0, 0, 0
    for row in rows:
        references = row.get("references") or []
        attach = [ref for ref in references if ref.get("kind") in {"image", "file"} and (vision or ref["kind"] != "image")]
        weight = len(row["title"]) + len(row.get("detail") or "") + sum(len(ref.get("name") or "") + len(ref.get("url") or "") for ref in references) + 160
        if batch and (files + len(attach) > MAX_FILES or size + sum(ref.get("size") or 0 for ref in attach) > MAX_TOTAL_BYTES
                      or length + weight > MAX_MESSAGE - 200):
            break
        batch.append((row, attach))
        files += len(attach); size += sum(ref.get("size") or 0 for ref in attach); length += weight
    assigned = all(members.get(row.get("owner") or "") for row, _ in batch)
    text, chips, attachments = "From the Tasks board:", [], []
    for index, (row, attach) in enumerate(batch, 1):
        member = members.get(row.get("owner") or "")
        text += f"\n\n{index}. {row['title']} ("
        if member:
            text += "for "
            if assigned:
                chips.append({"id": member["id"], "name": member["name"], "route": member["route"],
                              "start": _units(text), "length": _units("@" + member["name"])})
            text += "@" + member["name"] + ")"
        else:
            text += "unassigned: take it on the Team task board when you are free)"
        if row.get("detail"):
            text += "\n" + row["detail"]
        references = row.get("references") or []
        attached = [ref["name"] for ref in attach]
        unseen = [ref["name"] for ref in references if ref.get("kind") == "image" and ref not in attach]
        parts = [", ".join(attached) + " (attached)"] if attached else []
        if unseen: parts.append(", ".join(unseen) + " (images; this model cannot view them)")
        parts += [ref["url"] for ref in references if ref.get("kind") == "link"]
        if parts:
            text += "\nReferences: " + ", ".join(parts)
        attachments += [_attachment(ref) for ref in attach]
    return text, chips, attachments, [row["id"] for row, _ in batch]


# ---------------------------------------------------------------------- board


class Board:
    def __init__(self, host, rows):
        self.host = host
        self.root = Path(host.store.root)
        self.path = self.root / "tasks.json"
        self.lock = threading.RLock()
        self.limit, self.teams, self.inbox, self.archive = None, [], [], []
        # What folders outside Code's list resolved to (Projects).
        self.paths = {}
        # Chat id -> the slim projection of its last save; replaced whole, never edited.
        self.cache = {}
        # Chat id -> completions already seen, so the archive takes each once.
        self.completed = {}
        # Chat id -> why its last delivery was refused; cleared by its own next state change.
        self.refused = {}
        self.subscribed = False
        self.last = None
        self._wake_lock = threading.Lock()
        self._pending = False
        for row in rows:
            slim = _slim(row, saved=True)
            if slim is not None: self.cache[row["id"]] = slim
            self.completed[row["id"]] = set(_completed(slim))
        self._load()
        known = {row["id"] for row in rows}
        self.teams = [identifier for identifier in self.teams if identifier in known]

    # Storage ---------------------------------------------------------------

    def _load(self):
        try:
            if self.path.is_symlink(): raise ValueError("symbolic link")
            with self.path.open(encoding="utf-8") as stream:
                data = json.load(stream)
        except FileNotFoundError:
            return
        except (OSError, ValueError):
            # Keep a damaged file for recovery rather than overwrite it.
            try: os.replace(self.path, self.path.with_name("tasks.json.damaged-" + uuid.uuid4().hex[:8]))
            except OSError: pass
            return
        if not isinstance(data, dict): return
        limit = data.get("limit")
        self.limit = limit if type(limit) is int and 1 <= limit <= MAX_LIMIT else None
        teams = data.get("teams")
        if isinstance(teams, list):
            self.teams = list(dict.fromkeys(item for item in teams if isinstance(item, str) and TASK_ID.fullmatch(item)))
        inbox = data.get("inbox")
        if isinstance(inbox, list):
            self.inbox = [task for task in inbox if _valid_inbox(task)][:MAX_INBOX]
        archive = data.get("archive")
        if isinstance(archive, list):
            self.archive = [row for row in archive if isinstance(row, dict) and isinstance(row.get("id"), str)][:MAX_ARCHIVE]

    def _save(self):
        data = {"version": VERSION, "limit": self.limit, "teams": self.teams, "inbox": self.inbox, "archive": self.archive}
        temp = self.root / ("." + uuid.uuid4().hex + ".tmp")
        try:
            fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                json.dump(data, stream, ensure_ascii=False)
                stream.flush(); os.fsync(stream.fileno())
            os.replace(temp, self.path)
        finally:
            temp.unlink(missing_ok=True)

    def _commit(self, change):
        """Apply `change()` to the board's own state and save it, or leave both as they were."""
        with self.lock:
            before = copy.deepcopy((self.limit, self.teams, self.inbox, self.archive))
            try:
                result = change()
                self._save()
                return result
            except BaseException:
                self.limit, self.teams, self.inbox, self.archive = before
                raise

    def inbox_folder(self, task):
        return self.root / "tasks" / task

    def chat_folder(self, chat, task):
        return self.root / chat / "tasks" / task

    # Saves -------------------------------------------------------------------

    def record(self, chat):
        """Every chat save and Team task change: refresh this chat's projection and archive new completions."""
        slim = _slim(chat, saved=False)
        done = _completed(slim)
        identifier = chat["id"]
        with self.lock:
            if slim is None: self.cache.pop(identifier, None)
            else: self.cache[identifier] = slim
            before = self.completed.get(identifier)
            self.completed[identifier] = set(done)
            if before is None or identifier not in self.teams: return
            fresh = sorted((row for key, row in done.items() if key not in before), key=lambda row: row.get("completedAt") or "")
            if not fresh: return
            names = {member.get("id"): member.get("name") for member in (chat.get("team") or {}).get("members", []) if isinstance(member, dict)}
            for row in fresh:
                self.archive.insert(0, {"id": row["id"], "chat": identifier, "team": chat.get("title") or "",
                                        "title": row["title"], "detail": _clip(row.get("detail"), BOARD_DETAIL),
                                        "owner": row.get("owner", ""), "ownerName": names.get(row.get("owner"), "") or "",
                                        "source": row.get("source"), "completedAt": row.get("completedAt") or row.get("updated") or "",
                                        # Where it was done, kept because the chat may be deleted.
                                        "workspace": ((slim or {}).get("taskWorktree") or {}).get("repository") or chat.get("workspace"),
                                        **({"project": chat["projectID"]} if isinstance(chat.get("projectID"), str) else {})})
            del self.archive[MAX_ARCHIVE:]
            try: self._save()
            except OSError: pass  # The next save writes the archive again.

    def forget(self, chat):
        with self.lock:
            self.cache.pop(chat, None)
            self.completed.pop(chat, None)
            self.refused.pop(chat, None)
            if chat in self.teams:
                self.teams = [item for item in self.teams if item != chat]
                try: self._save()
                except OSError: pass

    # Snapshot ------------------------------------------------------------------

    def _views(self):
        host = self.host
        with host._metadata:
            headers = dict(host.headers)
        with self.lock:
            teams = [identifier for identifier in self.teams if identifier in headers]
            cache = {identifier: self.cache.get(identifier) for identifier in teams}
            refused = dict(self.refused)
            limit = self.limit
        views = [self._view(identifier, headers[identifier], cache[identifier] or {}) for identifier in teams]
        running = sum(view["active"] for view in views)
        waiting = sorted((view for view in views if view["held"] and not view["active"] and not view["failed"]),
                         key=lambda view: view["oldest"])
        ready = []
        for view in waiting:
            reason = refused.get(view["chat"]) or self._blocked(view)
            if reason is None and limit is not None and running >= limit:
                reason = f"The board starts up to {limit} Team{'s' if limit != 1 else ''} at once."
            if reason is None:
                ready.append(view)
                running += 1
            view["waitReason"] = reason or ""
            view["queued"] = True
        return views, ready, limit

    def _view(self, identifier, header_row, slim):
        host = self.host
        service = host.sessions.get(identifier)
        busy = bool(service and service.busy)
        active = bool(service and host.active(service))
        approval, question = _asking(service)
        board = slim.get("board") or {}
        seats = board.get("seats") if isinstance(board.get("seats"), list) else []
        if service is not None and service.chat:
            # A running Team's member states change between saves; read them live.
            try:
                live = header({"team": service.chat.get("team")}).get("board")
                if live: seats, board = live["seats"], {**board, **{k: v for k, v in live.items() if k != "failure"}}
            except Exception:
                pass
        rows = slim.get("teamTasks") or []
        waiting = [row for row in rows if held(row)]
        workspace = header_row.get("workspace") or ""
        own = slim.get("folders") or []
        attached = host.workspaces.secondaries(workspace) if workspace else []
        names = {seat.get("id"): seat.get("name") or "" for seat in seats if isinstance(seat, dict)}
        failed = not active and (header_row.get("status") == "error"
                                 or any(isinstance(seat, dict) and seat.get("status") == "error" for seat in seats))
        failure = ""
        if failed:
            failure = next((seat.get("failure") for seat in seats if isinstance(seat, dict) and seat.get("status") == "error"
                            and seat.get("failure")), "") or board.get("failure") or "The last run failed. Open it in Code."
        counts = {status: 0 for status in chat_todos.TASK_STATUSES}
        for row in rows: counts[row["status"]] += 1
        counts["unassigned"] = sum(1 for row in rows if row["status"] != "completed" and not row.get("owner"))
        if approval:
            member = names.get(approval.get("memberID")) or approval.get("memberName") or ""
            approval = {"id": approval.get("id"), "summary": _clip(approval.get("summary"), 500),
                        "detail": _clip(approval.get("detail"), 2000), "member": member}
        return {"chat": identifier, "service": service, "title": header_row.get("title") or "",
                "updated": header_row.get("updated") or "", "workspace": workspace,
                "taskWorktree": slim.get("taskWorktree"), "project": header_row.get("projectID"),
                "folders": list(dict.fromkeys([workspace, *own, *attached])),
                # The Team's own folders past its primary, as the Mac's board
                # lets them be taken away: not the primary's attached project folders.
                "own": [path for path in dict.fromkeys(own) if path != workspace and path not in attached],
                "approvalMode": header_row.get("approvalMode") or "manual", "mode": board.get("mode") or "task",
                "enabled": board.get("enabled") is True, "busy": busy, "active": active, "failed": failed,
                "failure": failure, "approval": approval or None, "question": question,
                "members": [seat for seat in seats if isinstance(seat, dict)], "held": waiting,
                "oldest": min((_created(row) for row in waiting), default=""), "counts": counts, "rows": rows,
                "names": names, "waitReason": "", "queued": False}

    def _blocked(self, view):
        service = view["service"] or SimpleNamespace(_branch_working=False, busy=False,
                                                     chat={"workspace": view["workspace"]})
        try:
            return chat_schedule.blocked(self.host, service)
        except Exception as exc:
            return str(exc)[:240] or "Waiting for Chat."

    def task_event(self, chat, kind):
        # A checklist or a Team task can change between full saves: a running Team
        # checkpoints both. Update the projection immediately.
        if kind == "team_tasks":
            # Each such event follows its own durable write, a checkpoint or a
            # save, so completions are archived here. Left to the next full
            # save, one was lost whenever later completions pruned it first.
            self.record(chat)
        elif kind == "todos":
            slim = _slim(chat, saved=False)
            with self.lock:
                if slim is None: self.cache.pop(chat["id"], None)
                else: self.cache[chat["id"]] = slim
        self.publish()

    def _chat_activity(self, pinned, projects):
        with self.host._metadata:
            headers = dict(self.host.headers)
        with self.lock:
            candidates = [(chat, slim) for chat, slim in self.cache.items()
                          if chat not in pinned and chat in headers and slim.get("activity")]
        cutoff = datetime.now(timezone.utc) - timedelta(days=7)
        result = []
        for chat, slim in candidates:
            service = self.host.sessions.get(chat)
            active = bool(service and self.host.active(service))
            updated = slim["activityUpdated"]
            try:
                recent = datetime.fromisoformat(updated) >= cutoff
            except (ValueError, TypeError):
                recent = False
            if not active and not recent: continue
            row = headers[chat]
            workspace = row.get("workspace") or ""
            attached = self.host.workspaces.secondaries(workspace) if workspace else []
            result.append({"chat": chat, "title": row.get("title") or "Untitled chat", "active": active,
                           "updated": updated, "folders": list(dict.fromkeys([workspace, *slim["folders"], *attached])),
                           "place": projects.place(workspace, row.get("projectID"), (slim.get("taskWorktree") or {}).get("repository")),
                           "lanes": slim["activity"]})
            approval, question = _asking(service)
            if approval or question: result[-1]["asks"] = "approval" if approval else "question"
        return sorted(result, key=lambda row: (row["active"], row["updated"], row["chat"]), reverse=True)

    def snapshot(self):
        views, _, limit = self._views()
        with self.lock:
            inbox = copy.deepcopy(self.inbox)
            archived = len(self.archive)
        projects = Projects(self.host.workspaces, self.paths)
        teams = []
        for view in views:
            state = ("needsApproval" if view["approval"] or view["question"] else "failed" if view["failed"]
                     else "working" if view["active"] else "queued" if view["queued"] else "idle")
            names = view["names"]
            teams.append({"chat": view["chat"], "title": view["title"], "updated": view["updated"],
                          "place": projects.place(view["workspace"], view["project"], (view["taskWorktree"] or {}).get("repository")),
                          "workspace": view["workspace"], "folders": view["folders"], "own": view["own"],
                          "approvalMode": view["approvalMode"],
                          "mode": view["mode"], "enabled": view["enabled"], "state": state,
                          "waitReason": view["waitReason"] if state == "queued" else "",
                          "failure": view["failure"] if state == "failed" else "",
                          "busy": view["busy"], "active": view["active"], "members": copy.deepcopy(view["members"]),
                          "approval": view["approval"], "held": len(view["held"]), "counts": view["counts"],
                          "tasks": [_task_out(row, names) for row in view["rows"]]})
            if view["taskWorktree"]:
                teams[-1]["taskWorktree"] = view["taskWorktree"]
        waiting = [{**_inbox_out(task), "place": projects.place(task.get("workspace"), task.get("project"), task=True)} for task in inbox]
        activity = self._chat_activity({view["chat"] for view in views}, projects)
        return {"event": "tasks_board", "version": VERSION, "limit": limit, "ceiling": self.host.max_active,
                "running": sum(view["active"] for view in views), "archived": archived,
                "inbox": waiting, "teams": teams, "activity": activity, "projects": projects.listed()}

    def finished(self):
        """The archive's rows, each with its project, and those projects. A row
        from before rows kept their folder goes by its chat's, while there is one."""
        with self.lock:
            rows = copy.deepcopy(self.archive)
            trees = {chat: (slim.get("taskWorktree") or {}).get("repository") for chat, slim in self.cache.items()}
        with self.host._metadata: headers = dict(self.host.headers)
        projects = Projects(self.host.workspaces, self.paths)
        for row in rows:
            source = row if "workspace" in row else {}
            header_row = headers.get(row.get("chat")) or {}
            row["place"] = projects.place(source.get("workspace") or trees.get(row.get("chat")) or header_row.get("workspace"),
                                          row.get("project") if source else header_row.get("projectID"))
        return rows, projects.listed()

    def publish(self, *, request=None, created=None, notice=None, force=False):
        """Send `tasks_board` when it changed, or always as a command's answer."""
        answer = request is not None or notice is not None or force
        if not self.subscribed and not answer: return
        event = self.snapshot()
        with self.host._output:
            if not answer and event == self.last: return
            self.last = event
            event = dict(event)
            if request is not None: event["request"] = request
            if created is not None: event["created"] = created
            if notice is not None: event["notice"] = notice
            self.host.emit(event)

    def reset(self):
        with self.host._output: self.last = None

    # Feeder --------------------------------------------------------------------

    def wake(self, service=None, kind=None):
        """A state change may let a held task go: queue one feed pass on the owner."""
        identifier = (service.chat or {}).get("id") if service is not None and getattr(service, "chat", None) else None
        with self.lock:
            if kind == "catalogue": self.refused.clear()
            elif identifier is not None: self.refused.pop(identifier, None)
        if self.host.dispatch_event is None or self.host.closing or not self._any_held(): return
        with self._wake_lock:
            if self._pending: return
            self._pending = True
        if not self.host.dispatch_event(self._feed_callback):
            with self._wake_lock: self._pending = False

    def _any_held(self):
        with self.lock:
            return any(held(row) for identifier in self.teams for row in (self.cache.get(identifier) or {}).get("teamTasks") or [])

    def _feed_callback(self):
        with self._wake_lock: self._pending = False
        try:
            self.feed()
        except Exception as exc:
            try: self.host.emit({"event": "notice", "message": "The Tasks board could not post its tasks: " + str(exc)[:300]})
            except Exception: pass

    def feed(self):
        """One pass on the serial owner: post held tasks to every Team that may start."""
        if self.host.closing: return
        _, ready, _ = self._views()
        for view in ready:
            try:
                self.deliver(view["chat"])
            except Exception as exc:
                with self.lock: self.refused[view["chat"]] = " ".join(str(exc).split())[:500] or "The Team refused the message."
        self.publish()

    def deliver(self, chat, *, now=False):
        """Post every held task of `chat` that fits one message; returns their ids.

`now` is Send now: an update to a running Team instead of waiting. The rows are
marked sent before the send so its own save records both; if the send is refused
before its entry exists, the marks are put back.
"""
        host = self.host
        service = host.session(chat)
        with service._mutex:
            rows = chat_todos.tasks(service.chat)
            waiting = sorted((row for row in rows if held(row)), key=_created)
            if not waiting: raise ValueError(NOTHING)
            try: vision = service.choice().get("vision") is not False
            except ValueError: vision = True
            text, mentions, attachments, ids = compose(service.chat, waiting, vision=vision)
            request = uuid.uuid4().hex
            previous = {row["id"]: copy.deepcopy(row["delivery"]) for row in rows if row["id"] in ids}
            for row in rows:
                if row["id"] in ids: row["delivery"] = {"state": "sent", "request": request}
            command = {"command": "steer" if now and service.busy else "send", "id": chat, "chat": chat,
                       "request": request, "text": text, "mentions": mentions, "attachments": attachments}
        try:
            host.handle(command, tasks=list(ids))
        except BaseException:
            with service._mutex:
                if not any(row.get("clientRequest") == request for row in service.chat["entries"]):
                    for row in service.chat.get("teamTasks", []):
                        if row["id"] in previous and (row.get("delivery") or {}).get("request") == request:
                            row["delivery"] = previous[row["id"]]
                    raise
        with service._mutex:
            entry = next((row for row in reversed(service.chat["entries"]) if row.get("clientRequest") == request), None)
            at = _now()
            for row in service.chat.get("teamTasks", []):
                delivery = row.get("delivery") or {}
                if row["id"] in previous and delivery.get("request") == request:
                    delivery.update(at=at, **({"entry": entry["id"]} if entry else {}))
            try: service.save()
            except Exception: pass  # The send's own save already recorded `sent`.
        chat_todos.publish_tasks(service)
        return ids

    # Commands ------------------------------------------------------------------

    def handle(self, command):
        action = command.get("command")
        request = command.get("request")
        if request is not None and (not isinstance(request, str) or not 1 <= len(request) <= 128):
            raise ValueError(REQUEST)
        created = getattr(self, "_" + action)(command)
        if action == "tasks_archive": return {}
        self.publish(request=request, created=created, force=True)
        if created is None: return {}
        return {"created": created}

    def _tasks_subscribe(self, command):
        self.subscribed = True

    def _tasks_archive(self, command):
        rows, projects = self.finished()
        event = {"event": "tasks_archive", "rows": rows, "projects": projects}
        if command.get("request") is not None: event["request"] = command["request"]
        with self.host._output: self.host.emit(event)

    def _archive_clear(self, command):
        self._commit(lambda: self.archive.clear())

    def _board_limit(self, command):
        limit = command.get("limit")
        if "limit" not in command or not (limit is None or type(limit) is int and 1 <= limit <= MAX_LIMIT):
            raise ValueError(LIMIT)
        self._commit(lambda: setattr(self, "limit", limit))
        self.feed()

    def _board_order(self, command):
        order = command.get("teams")
        if not isinstance(order, list): order = []
        def change():
            current = list(self.teams)
            first = [item for item in dict.fromkeys(item for item in order if isinstance(item, str)) if item in current]
            self.teams = first + [item for item in current if item not in first]
        self._commit(change)

    def _board_remove(self, command):
        chat = command.get("chat")
        self._commit(lambda: setattr(self, "teams", [item for item in self.teams if item != chat]))

    def _board_add(self, command):
        chat = command.get("chat")
        host = self.host
        if not isinstance(chat, str) or chat not in host.headers: raise ValueError(CHAT)
        service = host.session(chat)
        if not chat_team.enabled(service.chat):
            if host.active(service) or service._branch_working: raise ValueError(STOP_ADD)
            team = service.chat.get("team") or {}
            if team.get("members"):
                # A Team turned off in Code comes back with its own roster.
                specs = [{key: member[key] for key in ("id", "choice", "name", "effort", "speed", "responsibility") if key in member}
                         for member in team["members"]]
            else:
                choice = service.choice()
                specs = [{"choice": choice["id"], "name": _clip(" ".join(str(choice.get("label") or "").split()), 60) or "Member 1",
                          "effort": service.chat.get("effort") or "", "speed": service.chat.get("speed") or ""}]
            with service._mutex:
                chat_team.configure(service, {"enabled": True, "members": specs})
            host.publish_summaries()
        with self.lock:
            self.completed.setdefault(chat, set(_completed(self.cache.get(chat))))
        if chat not in self.teams:
            self._commit(lambda: self.teams.append(chat))
        self.feed()

    def _team_folders(self, command):
        chat = command.get("chat")
        if chat not in self.teams or chat not in self.host.headers: raise ValueError(TEAM)
        service = self.host.session(chat)
        chosen = _folders(command.get("folders"), 0, exclude=service.chat["workspace"])
        # A companion's change (chat_remote_controls) only takes folders away.
        if command.get("removeOnly") is True and not set(chosen) <= set(service.chat.get("folders") or []):
            raise ValueError(ADD_FOLDERS)
        if self.host.active(service): raise ValueError(STOP_FOLDERS)
        with service._mutex:
            previous = service.chat.get("folders")
            if chosen: service.chat["folders"] = chosen
            else: service.chat.pop("folders", None)
            try: service.save()
            except BaseException:
                if previous is None: service.chat.pop("folders", None)
                else: service.chat["folders"] = previous
                raise
        self.host.publish_summaries()

    def _team_create(self, command):
        host = self.host
        name = command.get("name")
        if not isinstance(name, str) or not name.strip() or len(name.strip()) > MAX_TEAM_NAME: raise ValueError(NAME)
        chosen = _folders(command.get("folders"), 1)
        mode = command.get("approvalMode")
        if mode not in APPROVAL_MODES: raise ValueError(MODE)
        members = command.get("members")
        if not isinstance(members, list) or not 1 <= len(members) <= chat_team.MAX_MEMBERS:
            raise ValueError(f"A Team has one to {chat_team.MAX_MEMBERS} members total, including the current chat model.")
        first = members[0]
        if not isinstance(first, dict) or not isinstance(first.get("choice"), str):
            raise ValueError("Invalid Team member settings.")
        # As remote_create: a new session that Code's selection never follows.
        service = host.new_session()
        service.create(first["choice"], chosen[0], approval_mode=mode)
        identifier = service.chat["id"]
        host.sessions[identifier] = service
        try:
            with service._mutex:
                extra = [folder for folder in chosen[1:]]
                if extra: service.chat["folders"] = extra
                service.chat["title"] = name.strip()
                team = {"enabled": True, "members": members}
                if command.get("execution") is not None: team["execution"] = command["execution"]
                chat_team.configure(service, team)
            with self.lock:
                self.completed[identifier] = set()
            self._commit(lambda: self.teams.append(identifier))
        except BaseException:
            host.sessions.pop(identifier, None)
            try: host.session_store.delete(identifier)
            except (OSError, ValueError): pass
            host.publish_summaries()
            raise
        host.publish_summaries()
        return identifier

    def _team(self, chat):
        """A board Team's loaded session, or the refusal."""
        if not isinstance(chat, str) or chat not in self.teams or chat not in self.host.headers: raise ValueError(TEAM)
        service = self.host.session(chat)
        if not chat_team.enabled(service.chat): raise ValueError(TEAM)
        return service

    def _task_send_now(self, command):
        service = self._team(command.get("team"))
        with self.lock: self.refused.pop(service.chat["id"], None)
        self.deliver(service.chat["id"], now=True)

    def _task_run_worktree(self, command):
        task_id = command.get("task")
        stamp = command.get("expectedUpdated")
        if not isinstance(task_id, str) or not TASK_ID.fullmatch(task_id):
            raise ValueError(NOT_IN_INBOX)
        if not isinstance(stamp, str) or not 1 <= len(stamp) <= 128:
            raise ValueError(CHANGED)
        identifier = hashlib.sha256((task_id + "\n" + stamp).encode()).hexdigest()[:32]
        host = self.host
        task = self._inbox_task(task_id)
        existing = host.session(identifier) if identifier in host.headers else None
        previous = (existing.chat.get("taskWorktree") or {}) if existing else {}
        if task is None:
            if previous.get("inboxUpdated") == stamp and previous.get("task") == task_id and identifier in self.teams:
                return identifier
            raise ValueError(NOT_IN_INBOX)
        if task["updated"] != stamp:
            raise ValueError(CHANGED)
        workspace, = _folders([command.get("workspace")], 1)
        mode = command.get("approvalMode")
        if mode not in APPROVAL_MODES:
            raise ValueError(MODE)
        members = command.get("members")
        execution = chat_execution.settings(command.get("execution"))
        service = host.new_session({"workspace": workspace})
        chat_team.validate_members(service, members)
        if existing and (previous.get("task") != task_id or previous.get("inboxUpdated") != stamp
                         or existing.chat["entries"] or host.active(existing)):
            raise ValueError("A chat already uses this task's worktree. Open that chat to continue.")
        launch = chat_inspector.task_worktree(workspace, command.get("baseBranch", ""), identifier,
                                              self.root.parent / "worktrees")
        launch.update(task=task_id, chat=identifier, inboxUpdated=stamp)
        if existing and (previous != launch or existing.chat["workspace"] != launch["path"]):
            raise ValueError("Use the repository and base from this task's previous launch.")
        try:
            if existing:
                service = existing
            else:
                service.create(members[0]["choice"], launch["path"], approval_mode=mode, task_worktree=launch)
                host.sessions[identifier] = service
            with service._mutex:
                service.chat["title"] = _clip(task["title"], MAX_TEAM_NAME)
                service.chat["approvalMode"] = mode
                chat_team.configure(service, {"enabled": True, "members": members, "execution": execution})
            if not any(row["id"] == task_id for row in chat_todos.tasks(service.chat)):
                source, target = self.inbox_folder(task_id), self.chat_folder(identifier, task_id)
                references = copy.deepcopy(task["references"])
                if source.is_dir():
                    shutil.copytree(source, target, dirs_exist_ok=True)
                    for ref in references:
                        if ref.get("path"):
                            ref["path"] = str(target / ref["id"] / Path(ref["path"]).name)
                self._add_row(service, {**task, "references": references}, "", _now())

            def enroll():
                self.teams.append(identifier)
                self.inbox = [item for item in self.inbox if item["id"] != task_id]

            self._commit(enroll)
        except Exception as exc:
            # The Inbox and its files are still authoritative. Keep the new Git
            # worktree so a retry can reuse it and a failed save never drops files.
            if service.chat and service.chat.get("taskWorktree") == launch:
                host.sessions.pop(identifier, None)
                try:
                    host.session_store.delete(identifier)
                except OSError:
                    pass
            host.publish_summaries()
            raise ValueError(f"{exc} The task is still in the Inbox. Retry to reuse the worktree at {launch['path']}.") from exc
        shutil.rmtree(self.inbox_folder(task_id), ignore_errors=True)
        self.feed()
        return identifier

    def _task_create(self, command):
        title = _title(command.get("title"))
        detail = _detail(command.get("detail", ""))
        place = self._place(command)
        team = command.get("team")
        identifier = uuid.uuid4().hex
        if team is not None:
            service = self._team(team)
            owner = _owner(service.chat, command.get("owner", ""))
            folder = self.chat_folder(service.chat["id"], identifier)
        else:
            with self.lock:
                if len(self.inbox) >= MAX_INBOX: raise ValueError(INBOX_FULL)
            folder = self.inbox_folder(identifier)
        references, made = _references(command.get("references"), [], folder)
        try:
            now = _now()
            if team is not None:
                row = {"id": identifier, "title": title, "detail": detail, "references": references}
                self._add_row(service, row, owner, now)
            else:
                task = {"id": identifier, "title": title, "detail": detail, **place,
                        "references": references, "created": now, "updated": now}
                def change():
                    if len(self.inbox) >= MAX_INBOX: raise ValueError(INBOX_FULL)
                    self.inbox.insert(0, task)
                self._commit(change)
        except BaseException:
            shutil.rmtree(folder, ignore_errors=True)
            raise
        if team is not None: self.feed()
        return identifier

    def _place(self, command):
        """Where an Inbox task belongs: a named project and its primary folder, or a folder alone.

        A named project can share its folder with a plain one, so the folder does not say which was meant.
        """
        project = command.get("project")
        if project is None: return {"workspace": _workspace(command.get("workspace"))}
        folders = self.host.workspaces.project_folders(project if isinstance(project, str) else "")
        return {"workspace": folders[0], "project": project}

    def _add_row(self, service, task, owner, now):
        """Append a held user row to a Team's task list and save the chat."""
        with service._mutex:
            chat = service.chat
            if not chat_team.enabled(chat): raise ValueError(TEAM)
            owner = _owner(chat, owner)
            rows = chat_todos.tasks(chat)
            if any(row["id"] == task["id"] or row["status"] != "completed" and row["title"].casefold() == task["title"].casefold()
                   for row in rows):
                raise ValueError(EXISTS)
            kept = chat_todos._retained_tasks(rows)
            if len(kept) >= 100: raise ValueError(FULL)
            row = {"id": task["id"], "title": task["title"], "owner": owner, "status": "pending",
                   "setBy": dict(chat_todos.USER), "updated": now, "created": now, "source": "user",
                   "delivery": {"state": "held"}}
            if task.get("detail"): row["detail"] = task["detail"]
            if task.get("references"): row["references"] = copy.deepcopy(task["references"])
            previous = chat.get("teamTasks")
            chat["teamTasks"] = [*kept, row]
            try:
                service.save()
            except BaseException:
                if previous is None: chat.pop("teamTasks", None)
                else: chat["teamTasks"] = previous
                raise
        # A new task is worth another try after an earlier refusal.
        with self.lock: self.refused.pop(chat["id"], None)
        chat_todos.publish_tasks(service)
        return row

    def _inbox_task(self, task):
        with self.lock:
            found = next((item for item in self.inbox if item["id"] == task), None)
            return copy.deepcopy(found) if found else None

    def _task_give(self, command):
        task = self._inbox_task(command.get("task"))
        if task is None: raise ValueError(NOT_IN_INBOX)
        service = self._team(command.get("team"))
        chat = service.chat["id"]
        owner = _owner(service.chat, command.get("owner", ""))
        source, target = self.inbox_folder(task["id"]), self.chat_folder(chat, task["id"])
        references = _move(task["references"], source, target)
        try:
            self._add_row(service, {**task, "references": references}, owner, _now())
        except BaseException:
            _move(references, target, source)
            raise
        self._commit(lambda: setattr(self, "inbox", [item for item in self.inbox if item["id"] != task["id"]]))
        self.feed()

    def _team_row(self, command, refusal=GONE):
        chat = command.get("team")
        if not isinstance(chat, str) or chat not in self.host.headers: raise ValueError(TEAM)
        service = self.host.session(chat)
        with service._mutex:
            row = next((row for row in chat_todos.tasks(service.chat) if row["id"] == command.get("task")), None)
            if row is None: raise ValueError(refusal)
            return service, copy.deepcopy(row)

    def _task_take_back(self, command):
        service, row = self._team_row(command, TAKE_BACK)
        if not held(row) or row["status"] != "pending": raise ValueError(TAKE_BACK)
        with self.lock:
            if len(self.inbox) >= MAX_INBOX: raise ValueError(INBOX_FULL)
        chat = service.chat["id"]
        source, target = self.chat_folder(chat, row["id"]), self.inbox_folder(row["id"])
        with service._mutex:
            current = next((item for item in service.chat.get("teamTasks", []) if item["id"] == row["id"]), None)
            if current is None or not held(current) or current["status"] != "pending": raise ValueError(TAKE_BACK)
            previous = service.chat["teamTasks"]
            references = _move(row.get("references") or [], source, target)
            service.chat["teamTasks"] = [item for item in previous if item is not current]
            if not service.chat["teamTasks"]: service.chat.pop("teamTasks")
            try:
                service.save()
            except BaseException:
                service.chat["teamTasks"] = previous
                _move(references, target, source)
                raise
        chat_todos.publish_tasks(service)
        now = _now()
        task = {"id": row["id"], "title": row["title"], "detail": row.get("detail") or "",
                "workspace": service.chat["workspace"], "references": references, "created": now, "updated": now}
        if service.chat.get("projectID"): task["project"] = service.chat["projectID"]
        self._commit(lambda: self.inbox.insert(0, task))

    def _task_delete(self, command):
        if command.get("team") is None:
            task = self._inbox_task(command.get("task"))
            if task is None: raise ValueError(GONE)
            self._commit(lambda: setattr(self, "inbox", [item for item in self.inbox if item["id"] != task["id"]]))
            shutil.rmtree(self.inbox_folder(task["id"]), ignore_errors=True)
            return
        service, row = self._team_row(command)
        if not held(row): raise ValueError(SENT_DELETE)
        with service._mutex:
            previous = service.chat["teamTasks"]
            current = next((item for item in previous if item["id"] == row["id"]), None)
            if current is None: raise ValueError(GONE)
            if not held(current): raise ValueError(SENT_DELETE)
            service.chat["teamTasks"] = [item for item in previous if item is not current]
            if not service.chat["teamTasks"]: service.chat.pop("teamTasks")
            try:
                service.save()
            except BaseException:
                service.chat["teamTasks"] = previous
                raise
        shutil.rmtree(self.chat_folder(service.chat["id"], row["id"]), ignore_errors=True)
        chat_todos.publish_tasks(service)

    def _task_update(self, command):
        expected = command.get("expectedUpdated")
        fields = {}
        if "title" in command: fields["title"] = _title(command["title"])
        if "detail" in command: fields["detail"] = _detail(command["detail"])
        if command.get("team") is None:
            task = self._inbox_task(command.get("task"))
            if task is None: raise ValueError(GONE)
            if expected != task["updated"]: raise ValueError(CHANGED)
            # An edit that names the folder it already has moves nothing, so a
            # client that does not know of projects keeps the task's.
            place = self._place(command) if "workspace" in command or "project" in command else None
            moves = place is not None and ("project" in command or place["workspace"] != task.get("workspace"))
            folder = self.inbox_folder(task["id"])
            references, made = (_references(command["references"], task["references"], folder)
                                if "references" in command else (task["references"], []))
            def change():
                current = next((item for item in self.inbox if item["id"] == task["id"]), None)
                if current is None: raise ValueError(GONE)
                if current["updated"] != expected: raise ValueError(CHANGED)
                if moves:
                    current.pop("project", None)
                    current.update(place)
                current.update(fields, references=references, updated=_now())
            try:
                self._commit(change)
            except BaseException:
                _discard(made)
                raise
            _discard_removed(task["references"], references)
            return
        service, row = self._team_row(command)
        if not held(row): raise ValueError(SENT_EDIT)
        if expected != row.get("updated"): raise ValueError(CHANGED)
        folder = self.chat_folder(service.chat["id"], row["id"])
        old = row.get("references") or []
        references, made = _references(command["references"], old, folder) if "references" in command else (old, [])
        try:
            with service._mutex:
                current = next((item for item in service.chat.get("teamTasks", []) if item["id"] == row["id"]), None)
                if current is None: raise ValueError(GONE)
                if not held(current): raise ValueError(SENT_EDIT)
                if current.get("updated") != expected: raise ValueError(CHANGED)
                previous = copy.deepcopy(current)
                if "title" in fields: current["title"] = fields["title"]
                if "detail" in fields:
                    if fields["detail"]: current["detail"] = fields["detail"]
                    else: current.pop("detail", None)
                if references: current["references"] = references
                else: current.pop("references", None)
                current["updated"] = _now()
                try:
                    service.save()
                except BaseException:
                    current.clear(); current.update(previous)
                    raise
        except BaseException:
            _discard(made)
            raise
        _discard_removed(old, references)
        chat_todos.publish_tasks(service)


# --------------------------------------------------------------------- values


def _valid_inbox(task):
    return (isinstance(task, dict) and isinstance(task.get("id"), str) and TASK_ID.fullmatch(task["id"])
            and isinstance(task.get("title"), str) and isinstance(task.get("detail", ""), str)
            and isinstance(task.get("references", []), list) and isinstance(task.get("created"), str)
            and isinstance(task.get("updated"), str))


def _inbox_out(task):
    return {"id": task["id"], "title": task["title"], "detail": task.get("detail") or "",
            "workspace": task.get("workspace"), "references": copy.deepcopy(task.get("references") or []),
            **({"project": task["project"]} if isinstance(task.get("project"), str) else {}),
            "created": task["created"], "updated": task["updated"]}


def _task_out(row, names):
    out = {"id": row["id"], "title": row["title"], "detail": _clip(row.get("detail"), BOARD_DETAIL),
           "references": copy.deepcopy(row.get("references") or []), "owner": row.get("owner", ""),
           "ownerName": names.get(row.get("owner"), "") if row.get("owner") else "", "status": row["status"],
           "source": row.get("source"), "delivery": copy.deepcopy(row.get("delivery")),
           "created": _created(row), "updated": row.get("updated") or ""}
    if row.get("completedAt"): out["completedAt"] = row["completedAt"]
    return out


def _title(value):
    if not isinstance(value, str): raise ValueError(TITLE)
    value = " ".join(value.split())
    if not value or len(value) > MAX_TITLE: raise ValueError(TITLE)
    return value


def _detail(value):
    if value is None: return ""
    if not isinstance(value, str) or len(value) > MAX_DETAIL: raise ValueError(DETAIL)
    return value


def _workspace(value):
    if value is None: return None
    if not isinstance(value, str) or len(value) > 4096 or not os.path.isabs(value): raise ValueError(FOLDERS)
    return value


def _owner(chat, owner):
    members = {member["id"] for member in (chat.get("team") or {}).get("members", [])}
    if owner is None: owner = ""
    if not isinstance(owner, str) or owner and owner not in members: raise ValueError(MEMBER)
    return owner


def _folders(value, minimum, *, exclude=None):
    if not isinstance(value, list) or not minimum <= len(value) <= MAX_FOLDERS: raise ValueError(FOLDERS)
    result = []
    for item in value:
        if not isinstance(item, str) or len(item) > 4096 or not os.path.isabs(item) or not os.path.isdir(item):
            raise ValueError(FOLDERS)
        if item != exclude and item not in result: result.append(item)
    if minimum and not result: raise ValueError(FOLDERS)
    return result


def _references(value, existing, folder):
    """A task's whole reference list from the client's, copying new files into `folder`.

Returns (references, paths of the folders it made). Kept references arrive as
{"id"}; new files as {"path"} (with "extractedText" for a PDF); links as
{"url", "name"?}.
"""
    if value is None: value = []
    if not isinstance(value, list) or len(value) > MAX_REFERENCES: raise ValueError(COUNT)
    known = {ref["id"]: ref for ref in existing}
    plan, inputs, links = [], [], 0
    for item in value:
        if not isinstance(item, dict): raise ValueError(FILE)
        if set(item) == {"id"}:
            ref = known.get(item["id"])
            if ref is None: raise ValueError(CHANGED)
            plan.append(copy.deepcopy(ref))
            if ref["kind"] == "link": links += 1
        elif "url" in item:
            if set(item) - {"url", "name"}: raise ValueError(LINK)
            url = item["url"]
            parts = urlsplit(url) if isinstance(url, str) else None
            if (not isinstance(url, str) or len(url) > MAX_URL or parts.scheme.lower() not in {"http", "https"}
                    or not parts.netloc or not url.lower().startswith(("http://", "https://"))):
                raise ValueError(LINK)
            name = item.get("name")
            if name is None or isinstance(name, str) and not name.strip(): name = parts.hostname or parts.netloc
            if not isinstance(name, str) or len(name) > MAX_NAME: raise ValueError(LINK_NAME)
            plan.append({"id": uuid.uuid4().hex, "kind": "link", "name": " ".join(name.split())[:MAX_NAME], "url": url})
            links += 1
        elif isinstance(item.get("path"), str) and not set(item) - {"path", "extractedText", "name"}:
            inputs.append({key: item[key] for key in ("path", "extractedText") if key in item})
            plan.append(None)
        else:
            raise ValueError(FILE)
    kept = [ref for ref in plan if ref and ref["kind"] != "link"]
    if len(kept) + len(inputs) > MAX_FILES or links > MAX_LINKS: raise ValueError(COUNT)
    sizes = [ref.get("size") or 0 for ref in kept]
    for item in inputs:
        try:
            sizes.append(Path(item["path"]).expanduser().resolve(strict=True).stat().st_size)
        except (OSError, RuntimeError):
            raise ValueError(FILE) from None
    if any(size > MAX_FILE_BYTES for size in sizes) or sum(sizes) > MAX_TOTAL_BYTES: raise ValueError(SIZE)
    copied, made = _copy_in(inputs, folder) if inputs else ([], [])
    copied = iter(copied)
    return [ref if ref is not None else next(copied) for ref in plan], made


def _copy_in(inputs, folder):
    """Copy files in with message attachments' own checks, each under its own name."""
    existed = folder.exists()
    made = []
    try:
        try:
            rows, _ = prepare_attachments(inputs, folder, vision=True)
        except OSError:
            raise ValueError(FILE) from None
        references = []
        for row, source in zip(rows, inputs):
            directory = folder / row["id"]
            directory.mkdir(mode=0o700)
            made.append(directory)
            target = directory / row["name"]
            os.replace(row["path"], target)
            if source.get("extractedText") and target.read_bytes()[:5] == b"%PDF-":
                sidecar = folder / (row["id"] + ".txt")
                made.append(sidecar)
                fd = os.open(sidecar, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
                with os.fdopen(fd, "w", encoding="utf-8") as stream: stream.write(source["extractedText"])
            references.append({"id": row["id"], "kind": row["kind"], "name": row["name"][:MAX_NAME],
                               "path": str(target), "size": row["size"]})
        (folder / "attachments").rmdir()
        return references, made
    except BaseException:
        if not existed: shutil.rmtree(folder, ignore_errors=True)
        else:
            _discard(made)
            shutil.rmtree(folder / "attachments", ignore_errors=True)
        raise


def _discard(made):
    for path in made:
        if Path(path).is_dir(): shutil.rmtree(path, ignore_errors=True)
        else: Path(path).unlink(missing_ok=True)


def _discard_removed(before, after):
    keep = {ref["id"] for ref in after}
    for ref in before:
        if ref["id"] not in keep and ref.get("path"):
            directory = Path(ref["path"]).parent
            shutil.rmtree(directory, ignore_errors=True)
            (directory.parent / (ref["id"] + ".txt")).unlink(missing_ok=True)


def _move(references, source, target):
    """Move a task's files folder; returns the references with their new paths."""
    moved = copy.deepcopy(references)
    if not source.is_dir():
        return moved
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.replace(source, target)
    for ref in moved:
        if ref.get("path"):
            ref["path"] = str(target / ref["id"] / Path(ref["path"]).name)
    return moved
