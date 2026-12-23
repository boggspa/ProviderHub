"""Mac-owned execution for remote compose/history/Blackboard affordances."""
import copy
import json
import socket
from pathlib import Path

from chat_remote_files import RemoteFiles
from chat_workspaces import NO_FOLDER
from chat_team import MAX_MEMBERS

GLOBAL = {"remote_options", "remote_models", "remote_create"}
# The Tasks board's companion controls (chat_remote_controls.task_command):
# staged uploads in their own scope, never a chat's.
TASKS = {"remote_task_upload_begin", "remote_task_upload_chunk", "remote_task_upload_finish", "remote_task_upload_drop",
         "remote_task_create", "remote_task_update", "remote_team_create", "remote_tasks_archive"}
ACTIONS = GLOBAL | TASKS | {"remote_workspace", "remote_history", "remote_upload_begin", "remote_upload_chunk", "remote_upload_finish",
                            "remote_upload_drop", "remote_send", "remote_schedule", "remote_board_attach", "remote_attachment_read",
                            "remote_attachment_thumbnail", "remote_team_task_user"}
# RemoteFiles' scope for task uploads. Never a chat ID (32 hex), so a chat's
# send cannot take a task's file and a task cannot take a chat's.
TASK_SCOPE = "tasks"


def activity(service):
    """The newest visible work for each current contribution, in roster order."""
    chat = service.chat or {}
    team = chat.get("team") or {}
    entries = chat.get("entries", [])
    if not service.busy: return []
    members = team.get("members", []) if team.get("enabled") else []
    def visible(entry):
        return not (entry.get("kind") == "tool" and entry.get("tool") == "react_to_message" and not entry.get("isError"))
    def row(identifier, name, route, status, latest=None, reason="", stopping=False):
        latest = latest or {}
        return {"id": identifier, "name": str(name)[:120], "route": str(route)[:160], "status": status,
                "entryID": str(latest.get("id") or "")[:128], "kind": str(latest.get("kind") or "")[:40],
                "tool": str(latest.get("tool") or "")[:100],
                "summary": str(latest.get("summary") or latest.get("text") or "")[:500] if latest.get("kind") == "tool" else "",
                "runningTool": latest.get("kind") == "tool" and latest.get("detail") == "Running…",
                "streaming": latest.get("kind") == "assistant" and latest.get("recorded") is False and bool(latest.get("text", "").strip()),
                "reason": str(reason)[:500], "stopping": stopping}
    if members:
        active = [m for m in members if m.get("status") in {"working", "continuing", "waiting"}]
        wanted = {(m["id"], m.get("contributionID")) for m in active}
        latest = {}
        for entry in reversed(entries):
            key = (entry.get("memberID"), entry.get("contributionID"))
            if key in wanted and key not in latest and visible(entry): latest[key] = entry
            if len(latest) == len(wanted): break
        return [row(m["id"], m["name"], m.get("route", ""), m["status"], latest.get((m["id"], m.get("contributionID"))),
                    m.get("waitReason") or m.get("nextStep", ""), m.get("memberStoppedByUser") is True) for m in active]
    latest = next((e for e in reversed(entries) if visible(e)), {})
    choice = next((r for r in service.models if r.get("route") == chat.get("route") and r.get("account") == chat.get("account")), {})
    return [row("solo-" + chat.get("route", ""), choice.get("label", "Assistant"), chat.get("route", ""), "working", latest)]


def turn_changes(entries):
    """Mirror ChatTurnChanges.collect over the full current turn, not its tail."""
    start = next((i for i in range(len(entries) - 1, -1, -1) if entries[i].get("kind") == "user"), -1)
    rows = {}
    def file(path, member):
        if path not in rows: rows[path] = {"path": path, "members": [], "added": 0, "removed": 0, "diff": ""}
        if member not in rows[path]["members"]: rows[path]["members"].append(member)
        return rows[path]
    for entry in entries[start + 1:]:
        if not entry.get("changedFiles"): continue
        member = entry.get("memberName") or "Chat"
        for path in entry["changedFiles"]:
            if isinstance(path, str) and path: file(path, member)
        if entry.get("tool") != "apply_patch": continue
        lines = (entry.get("detail") or entry.get("text") or "").split("\n")
        current = None; i = 0
        while i < len(lines):
            line = lines[i]
            if line.startswith("--- ") and i + 1 < len(lines) and lines[i + 1].startswith("+++ "):
                old, new = line[4:].split("\t")[0], lines[i + 1][4:].split("\t")[0]
                path = new[2:] if new.startswith("b/") else new
                if new == "/dev/null": path = old[2:] if old.startswith("a/") else old
                current = file(path, member)
                if len(current["diff"]) < 1000: current["diff"] += ("\n" if current["diff"] else "") + line + "\n" + lines[i + 1]
                i += 2; continue
            if current:
                if line.startswith("+"): current["added"] += 1
                elif line.startswith("-"): current["removed"] += 1
                if len(current["diff"]) < 1000: current["diff"] += "\n" + line
            i += 1
    # Identity/counts survive even when inline diff excerpts use their budget.
    output = []; budget = 32000
    for row in list(rows.values())[:256]:
        row["path"] = row["path"][:1024]
        row["members"] = [str(m)[:120] for m in row["members"][:MAX_MEMBERS]]
        if len(json.dumps(row, ensure_ascii=False).encode()) > budget: row["diff"] = ""
        size = len(json.dumps(row, ensure_ascii=False).encode())
        if size > budget: break
        output.append(row); budget -= size
    return {"files": output, "totalFiles": len(rows), "truncated": len(output) < len(rows),
            "turnID": entries[start].get("id", "initial") if start >= 0 else "initial",
            "entryIDs": [e.get("id") for e in entries[start + 1:] if e.get("changedFiles") and e.get("id")][-512:]}


def publish_turn_changes(host, service, *, through=None):
    entries = service.chat["entries"][:through]
    # Include earlier turns visible in the phone's tail. Each summary travels
    # independently so combined history never exceeds the encrypted frame cap.
    ends = [len(entries)] + [i for i in range(len(entries) - 1, -1, -1) if entries[i].get("kind") == "user"][:4]
    for end in reversed(ends):
        summary = turn_changes(entries[:end])
        if summary["files"]: host.emit({"event": "remote_turn_changes", "chat": service.chat["id"], "changes": summary})


def workspaces(host):
    with host.workspaces._lock:
        rows = []
        for path in host.workspaces.folders[:64]:
            row = {"path": path, "name": Path(path).name or path}
            environment = host.workspaces.environment(path)
            if environment:
                row.update(environment=environment["name"], kind=environment["kind"])
            rows.append(row)
        return rows


def known_folders(host):
    """Folders a companion may name: the registered workspaces, plus every
    folder the board already shows (Teams' folders, Inbox workspaces)."""
    known = {row["path"] for row in workspaces(host)}
    board = host.board.snapshot()
    for team in board["teams"]: known.update(team["folders"])
    known.update(task["workspace"] for task in board["inbox"] if task.get("workspace"))
    return known


def _files(host):
    if not hasattr(host, "remote_files"): host.remote_files = RemoteFiles(host.store.root)
    return host.remote_files


def tasks_action(host, command):
    """A Tasks board control that needs the host's state before its board command."""
    import chat_tasks
    from chat_remote_controls import ARCHIVE_BYTES, epoch, project_archive, project_list, size
    action, request = command["command"], command.get("request")
    files = _files(host)
    token = command.get("upload")
    if action == "remote_task_upload_begin": return files.begin(TASK_SCOPE, token, command.get("name"), command.get("size"), command.get("sha256"))
    if action == "remote_task_upload_chunk": return files.chunk(TASK_SCOPE, token, command.get("offset"), command.get("data"))
    if action == "remote_task_upload_finish": return files.finish(TASK_SCOPE, token)
    if action == "remote_task_upload_drop":
        files.drop(TASK_SCOPE, token)
        return {}
    if action == "remote_tasks_archive":
        rows, projects = host.board.finished()
        listed, indexes = project_list(projects, ARCHIVE_BYTES // 6)
        return {"rows": project_archive(rows, indexes, ARCHIVE_BYTES - size(listed) - 16), "projects": listed}
    if action == "remote_team_create":
        known = known_folders(host)
        if any(item not in known for item in command["folders"]): raise ValueError(chat_tasks.FOLDERS)
        payload = {"command": "team_create", "request": request,
                   **{key: command[key] for key in ("name", "folders", "approvalMode", "members", "execution") if key in command}}
        return {"chat": host.handle(payload)["created"]}
    workspace = command.get("workspace")
    if workspace is not None and (not isinstance(workspace, str) or workspace not in known_folders(host)):
        raise ValueError(chat_tasks.FOLDERS)
    if action == "remote_task_create":
        uploads = command.get("uploads", [])
        inputs = files.inputs(TASK_SCOPE, uploads)
        references = [*inputs, *({"url": link["url"], **({"name": link["name"]} if "name" in link else {})}
                                 for link in command.get("links", []))]
        payload = {"command": "task_create", "request": request, "title": command["title"],
                   "detail": command.get("detail") or "", "workspace": workspace, "references": references}
        if command.get("team") is not None: payload.update(team=command["team"], owner=command.get("owner", ""))
        created = host.handle(payload)["created"]
        # The board copied every original into the task's own folder.
        for token in uploads: files.drop(TASK_SCOPE, token)
        return {"task": created}
    if action == "remote_task_update":
        task, team = command["task"], command.get("team")
        if team is None:
            with host.board.lock:
                current = next((item for item in host.board.inbox if item["id"] == task), None)
            if current is None: raise ValueError(chat_tasks.GONE)
            stamp = current["updated"]
        else:
            if team not in host.headers: raise ValueError(chat_tasks.TEAM)
            service = host.session(team)
            import chat_todos
            with service._mutex:
                current = next((row for row in chat_todos.tasks(service.chat) if row["id"] == task), None)
            if current is None: raise ValueError(chat_tasks.GONE)
            stamp = current.get("updated")
        # Companions hold whole seconds; the host compares its own text.
        if epoch(stamp) != command["expectedUpdated"]: raise ValueError(chat_tasks.CHANGED)
        payload = {"command": "task_update", "request": request, "task": task, "expectedUpdated": stamp,
                   **{key: command[key] for key in ("title", "detail") if key in command}}
        if team is not None: payload["team"] = team
        elif "workspace" in command: payload["workspace"] = workspace
        host.handle(payload)
        return {}
    raise ValueError("Unsupported control action")


def team_task_user(host, command):
    """The inspector's team_task_user, checked first so a refusal answers the
    companion (the host itself reports it only as the panel's notice)."""
    import chat_todos
    chat = command.get("chat")
    if chat not in host.headers: raise ValueError("Choose an existing chat")
    service = host.session(chat)
    arguments = {key: command[key] for key in ("title", "detail", "task", "expectedOwner", "owner", "status", "pin", "unpin") if key in command}
    with service._mutex:
        probe = dict(service.chat)
        if "teamTasks" in probe: probe["teamTasks"] = copy.deepcopy(probe["teamTasks"])
        chat_todos.user_task(probe, arguments)
    host.handle({"command": "team_task_user", "chat": chat, "id": chat, "request": command.get("request"), **arguments})
    return {}


def handle(host, command):
    action = command.get("command")
    if action not in ACTIONS: return False, None
    if action in TASKS: return True, tasks_action(host, command)
    if action == "remote_team_task_user": return True, team_task_user(host, command)
    if action == "remote_options":
        host.publish_workspaces()
        try: application = json.loads((Path(__file__).parent.parent / "build-manifest.json").read_text())["application"]
        except (OSError, ValueError, KeyError): application = {"version": "development", "build": "source"}
        application["name"] = socket.gethostname().split(".")[0][:100]
        host.emit({"event": "remote_options", "workspaces": [*workspaces(host), {"path": NO_FOLDER, "name": "No Folder"}],
                   "workspaceSelection": True, "host": application})
        from chat_remote_controls import VERSION
        return True, {"version": VERSION}
    if action == "remote_models":
        from chat_remote_controls import FIELDS, pick, presentation
        offset = command.get("offset", 0)
        if type(offset) is not int or not 0 <= offset <= len(host.models): raise ValueError("Invalid model page")
        rows = []
        for row in host.models[offset:offset + 20]:
            safe = pick(row, FIELDS["model"])
            for key in ("presentation", "connectionPresentation"):
                if key in safe: safe[key] = presentation(safe[key])
            rows.append(safe)
        end = offset + len(rows)
        return True, {"models": rows, "nextOffset": end if end < len(host.models) else None}
    if action == "remote_create":
        # Remote creation must not invoke the desktop's select/create cursor.
        workspace = command.get("workspace")
        if workspace != NO_FOLDER and workspace not in {row["path"] for row in workspaces(host)}: raise ValueError("Choose a registered Mac workspace")
        if not any(row["id"] == command.get("choice") for row in host.models): raise ValueError("Choose an enabled model/account")
        host.prune()
        if len(host.sessions) >= 16 and all(host.active(s) for s in host.sessions.values()): raise ValueError("Stop an active chat before creating another")
        service = host.new_session()
        # Extension 10: Send and Start Fresh starts the next chat set up as the
        # sent one was (approval mode, speed and Team), as the Mac's Cmd+Return
        # does (chat_sessions "create"); a plain New Chat sends none of them.
        service.create(command["choice"], workspace, effort=command.get("effort", ""),
                       approval_mode=command.get("approvalMode", "manual"), speed=command.get("speed", ""))
        notice = ""
        team = command.get("team")
        if isinstance(team, dict) and team.get("enabled") is True:
            try:
                from chat_team import configure as configure_team
                configure_team(service, {"command": "configure_team", "enabled": True, "members": team["members"]})
            except ValueError as error:
                notice = "The new chat started without its Team: " + str(error)
        identifier = service.chat["id"]
        host.sessions[identifier] = service
        host.publish_summaries()
        return True, {"chat": identifier, **({"notice": notice} if notice else {})}
    chat = command.get("chat")
    if chat not in host.headers: raise ValueError("Choose an existing chat")
    service = host.session(chat)
    if action == "remote_workspace":
        workspace = command.get("workspace")
        if workspace != NO_FOLDER and workspace not in {row["path"] for row in workspaces(host)}:
            raise ValueError("Choose a registered host workspace.")
        current = host.workspaces.display_path(service.chat["workspace"])
        if command.get("expectedWorkspace") != current:
            raise ValueError("The workspace changed. Open the picker again.")
        if current == workspace:
            return True, {"chat": chat}
        if host.active(service):
            raise ValueError("Finish or stop this turn before changing workspace.")
        if (service.chat["entries"] or service.side or (service.chat.get("team") or {}).get("runID")
                or service.chat.get("scheduled")):
            return handle(host, {"command": "remote_create", "workspace": workspace,
                                 "choice": service.choice()["id"], "effort": service.chat.get("effort", "")})
        host.handle({"command": "configure", "chat": chat, "workspace": workspace, "expectedWorkspace": current})
        host.publish_remote_configuration(service)
        return True, {"chat": chat}
    if action in {"remote_attachment_read", "remote_attachment_thumbnail"}:
        from chat_remote_files import read_attachment
        return True, read_attachment(service.chat, host.store.root, command.get("attachment"), command.get("offset", 0),
                                     expected=command.get("revision"), thumbnail=action == "remote_attachment_thumbnail",
                                     lock=service._mutex)
    if action == "remote_history":
        from chat_remote import project_entry
        before = command.get("before")
        with service._mutex:
            entries = service.chat["entries"]
            index = next((i for i, entry in enumerate(entries) if entry.get("id") == before), None)
            if index is None: raise ValueError("History changed; reconnect to refresh this chat")
            page, size = [], 0
            for i in range(index - 1, max(-1, index - 31), -1):
                row = project_entry(entries[i], "history-" + str(i))
                length = len(json.dumps(row, ensure_ascii=False).encode())
                if page and size + length > 48000: break
                page.append(row); size += length
            page.reverse()
        host.emit({"event": "remote_history", "chat": chat, "before": before, "request": command.get("request"),
                   "entries": page, "hasMore": index > len(page)})
        publish_turn_changes(host, service, through=index)
        return True, {"count": len(page)}
    if not hasattr(host, "remote_files"): host.remote_files = RemoteFiles(host.store.root)
    files = host.remote_files
    token = command.get("upload")
    if action == "remote_upload_begin": return True, files.begin(chat, token, command.get("name"), command.get("size"), command.get("sha256"))
    if action == "remote_upload_chunk": return True, files.chunk(chat, token, command.get("offset"), command.get("data"))
    if action == "remote_upload_finish": return True, files.finish(chat, token)
    if action == "remote_upload_drop":
        files.drop(chat, token)
        return True, {}
    if action == "remote_send":
        # An update with files steers the running turn, as on the Mac.
        steer = command.get("steer") is True and service.busy
        if host.active(service) and not steer: raise ValueError("Wait for this chat and Side Chat to stop before sending")
        inputs = files.inputs(chat, command.get("uploads", []))
        text = command.get("text", "")
        if not isinstance(text, str) or (not text.strip() and not inputs) or len(text) > 100000: raise ValueError("Message or attachment required")
        payload = {"command": "steer" if steer else "send", "id": chat, "chat": chat, "text": text, "attachments": inputs, "request": command.get("request")}
        if "mentions" in command:
            from chat_remote import mention_chips
            payload["mentions"] = mention_chips(command.get("mentions"))
        host.handle(payload)
        # The normal prepare_update path has copied/validated every original.
        for token in command.get("uploads", []): files.drop(chat, token)
        return True, {}
    if action == "remote_schedule":
        # Banked like a send: the host checks it and copies every original now,
        # so the staged upload is not needed at the due time.
        payload = {"command": "schedule", "id": chat, "chat": chat, "text": command.get("text", ""),
                   "attachments": files.inputs(chat, command.get("uploads", [])), "due": command.get("due"),
                   "request": command.get("request")}
        if "mentions" in command:
            from chat_remote import mention_chips
            payload["mentions"] = mention_chips(command.get("mentions"))
        result = host.handle(payload)
        for token in command.get("uploads", []): files.drop(chat, token)
        return True, result
    if action == "remote_board_attach":
        tokens = command.get("uploads", [])
        inputs = files.inputs(chat, tokens)
        if not inputs: raise ValueError("Attach a file first")
        import chat_blackboard
        before = copy.deepcopy(service.chat.get("blackboard"))
        chat_blackboard.handle(service, {"command": "blackboard_attach", "id": chat,
            "paths": [item["path"] for item in inputs], "request": command.get("request"), "_remoteControl": True})
        if before == service.chat.get("blackboard"): raise ValueError("Blackboard attachment was not accepted; inspect the notice")
        for token in tokens: files.drop(chat, token)
        return True, {}
    return False, None
