"""Scheduled messages: sends a chat holds until a time the user chose.

A banked message waits in its chat's saved file, apart from the transcript, the
composer and any running turn. At its due time the Host sends it exactly as the
composer would at that moment: a new turn when the chat is idle, an update to
the running turn when it is busy (a Team takes it at a member boundary). Only
the user (change, cancel, send now) or deleting the chat removes one. Other
sends, a stop, a retry, a model or Team change, a detaching client and a Host
restart leave it where it is. docs/chat-host.md is the contract.

A message can wait on work instead of a clock (`after`): the chat's running
turn ending, a Team member stopping in a chosen way, or a Team task reaching a
chosen status. It is checked on the serial owner whenever the chat's state, Team
or task list changes, and once its condition holds it is due at that moment and
goes like any other.

The same thread starts a Team again when a usage limit its members were parked
at has reset (`Scheduler._resume`, chat_team.resume_ended), for a Team whose run
has ended. A running Team resumes its own members.

Due times are wall clock. A monotonic wait stands still while the Mac sleeps, so
the thread never waits longer than TICK before comparing time.time() again, and
a message that fell due during sleep, or while no Host ran, goes at the first
chance after. The thread only decides when to look: every change to a chat,
delivery included, runs on the serial command owner.
"""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import threading
import time
import uuid

MAX_ITEMS = 20
MAX_AHEAD = 366 * 24 * 60 * 60
# The longest single wait, so a due time passed during system sleep is noticed
# within this many seconds of waking.
TICK = 30
# How often a waiting message is tried again when no state change wakes it first.
POLL = 30
COMMANDS = {"schedule", "schedule_edit", "schedule_cancel", "schedule_send"}
# The chat list's clock. A chat's saved metadata row carries it, so a starting
# Host learns every due time without loading a transcript.
HEADER = ("scheduledCount", "scheduledNext", "scheduledAfter")
FIELDS = ("id", "text", "mentions", "due", "created", "state", "reason")
# What a message can wait on instead of a time.
AFTER = ("turn", "member", "task")
# A member's outcomes, by the statuses that end its work (standing by, "ready",
# is finishing without failing).
MEMBER_OUTCOMES = {"done": ("done", "ready"), "failed": ("error", "stopped", "interrupted"),
                   "limit": ("limit_reached",), "input": ("needs_input",)}
MEMBER_WORDS = {"done": ("finishes",), "failed": ("is stopped", "fails"), "limit": ("hits its limit",), "input": ("needs input",)}
# A member that is doing (or about to do) work; seeing it so arms the wait.
MEMBER_ACTIVE = {"working", "queued", "continuing", "waiting"}
TASK_OUTCOMES = {"in_progress": "started", "blocked": "blocked", "paused": "paused", "completed": "completed"}


def header(chat):
    """How many messages a chat holds and when the next one is due.

A saved metadata row carries these fields; a live chat derives them. A failed
message counts, but has no due time until the user changes or sends it.
"""
    items = chat.get("scheduled")
    if items is None:
        # Read back from disk: a damaged value must not reach the scheduler.
        count, upcoming, after = chat.get("scheduledCount"), chat.get("scheduledNext"), chat.get("scheduledAfter")
        if type(count) is not int or count < 1: return {}
        return {"scheduledCount": count, "scheduledNext": upcoming if type(upcoming) in (int, float) else None,
                **({"scheduledAfter": after} if type(after) is int and 0 < after <= count else {})}
    if not items: return {}
    live = [item for item in items if item["state"] != "failed"]
    # A message waiting on work has no due time until its condition holds.
    after = sum(1 for item in live if pending(item))
    return {"scheduledCount": len(items), "scheduledNext": min((item["due"] for item in live if not pending(item)), default=None),
            **({"scheduledAfter": after} if after else {})}


def pending(item):
    """Whether a message still waits on work rather than a time."""
    return bool(item.get("after")) and not item["after"].get("met")


def public(chat):
    """The banked list as clients see it, in delivery order."""
    return [{**{key: item[key] for key in FIELDS},
             "attachments": [{key: row[key] for key in ("id", "name", "path", "kind", "size")} for row in item["attachments"]],
             **({"after": public_after(chat, item["after"])} if item.get("after") else {})}
            for item in chat.get("scheduled", [])]


def public_after(chat, after):
    """What a message waits on, with a label ready to show ("When Lead finishes")
    under the names the chat uses now, and a member's route for its mark."""
    import chat_team
    kind, result = after["kind"], {"kind": after["kind"]}
    if kind == "turn":
        result["label"] = "When the Team's run ends" if chat_team.enabled(chat) else "When the current turn ends"
    elif kind == "member":
        member = next((row for row in (chat.get("team") or {}).get("members", []) if row.get("id") == after["id"]), None)
        name = member["name"] if member else after["name"]
        words = ("stops for any reason" if set(after["on"]) == set(MEMBER_OUTCOMES)
                 else _either(word for key in after["on"] for word in MEMBER_WORDS[key]))
        result.update(id=after["id"], on=list(after["on"]), name=name, label=f"When {name} {words}")
        if member and member.get("route"): result["route"] = member["route"]
    else:
        row = next((row for row in chat.get("teamTasks", []) if isinstance(row, dict) and row.get("id") == after["id"]), None)
        title = row["title"] if row else after["name"]
        result.update(id=after["id"], on=list(after["on"]), name=title,
                      label=f"When \u201c{title}\u201d is " + _either(TASK_OUTCOMES[key] for key in after["on"]))
    if after.get("met"): result["met"] = after["met"]
    return result


def _either(words):
    words = list(words)
    return words[0] if len(words) == 1 else ", ".join(words[:-1]) + " or " + words[-1]


def publish(service, *, request=None, notice=None):
    """The chat's whole banked list: sent on every change and with every first picture."""
    with service._mutex:
        event = {"event": "scheduled", "chat": service.chat["id"], "scheduled": public(service.chat)}
        if request is not None: event["request"] = request
        if notice is not None: event["notice"] = notice
        service.emit(event)


def due(chat, now):
    """What should go now, oldest due first (ties by creation)."""
    return [item for item in chat.get("scheduled", []) if item["state"] != "failed" and not pending(item) and item["due"] <= now]


def conditional(chat):
    """Whether any message still waits on work in this chat."""
    return any(pending(item) and item["state"] != "failed" for item in (chat or {}).get("scheduled", []))


def condition(service, value):
    """Check what a message is to wait on, against the chat as it is now.

A member wait is armed once the member is seen at work (or has started another
contribution since), so waiting on an idle member means its next piece of work.
A task wait holds when the task reaches one of the statuses, so a task already
there is refused. A turn wait needs a running turn.
"""
    import chat_team, chat_todos
    chat = service.chat
    if not isinstance(value, dict) or value.get("kind") not in AFTER:
        raise ValueError("Choose what this message waits for: the running turn, a Team member or a task.")
    kind = value["kind"]
    if set(value) - {"kind", "id", "on"} or (kind == "turn") != ("id" not in value and "on" not in value):
        raise ValueError("Choose what this message waits for: the running turn, a Team member or a task.")
    if kind == "turn":
        if not service.busy:
            raise ValueError("Nothing is running in this chat. Send the message now instead.")
        return {"kind": "turn"}
    choices = MEMBER_OUTCOMES if kind == "member" else TASK_OUTCOMES
    on = value.get("on")
    if not isinstance(on, list) or not on or any(key not in choices for key in on):
        raise ValueError("Choose when it goes: " + ", ".join(choices) + ".")
    on = [key for key in choices if key in on]
    if kind == "member":
        members = chat["team"]["members"] if chat_team.enabled(chat) else []
        member = next((row for row in members if row["id"] == value.get("id")), None)
        if member is None:
            raise ValueError("That Team member is no longer in this chat.")
        return {"kind": "member", "id": member["id"], "name": member["name"], "on": on,
                "baseline": member.get("contributionID"), "armed": member.get("status") in MEMBER_ACTIVE}
    row = next((row for row in chat_todos.tasks(chat) if row["id"] == value.get("id")), None)
    if row is None:
        raise ValueError("That task is no longer on this chat's list.")
    if row["status"] in on:
        raise ValueError(f"\u201c{row['title']}\u201d is already {TASK_OUTCOMES[row['status']]}. Send the message now instead.")
    return {"kind": "task", "id": row["id"], "name": row["title"], "on": on}


def settle(service, now):
    """Make every message whose condition now holds due at `now`; fail one whose
    condition can no longer hold. Returns whether the bank changed."""
    import chat_team
    chat, changed = service.chat, False
    for item in chat.get("scheduled", []):
        if not pending(item) or item["state"] == "failed": continue
        after = item["after"]
        try:
            if after["kind"] == "turn":
                holds = not service.busy
            elif after["kind"] == "member":
                members = chat["team"]["members"] if chat_team.enabled(chat) else None
                if members is None:
                    raise ValueError(f"This chat no longer has a Team, so {after['name']} will not finish this. Change it or send it now.")
                member = next((row for row in members if row["id"] == after["id"]), None)
                if member is None:
                    raise ValueError(f"{after['name']} left the Team, so this will not happen. Change it or send it now.")
                if not after["armed"] and (member.get("status") in MEMBER_ACTIVE or member.get("contributionID") != after["baseline"]):
                    after["armed"] = changed = True
                holds = after["armed"] and any(member.get("status") in MEMBER_OUTCOMES[key] for key in after["on"])
            else:
                row = next((row for row in chat.get("teamTasks", []) if isinstance(row, dict) and row.get("id") == after["id"]), None)
                if row is None:
                    raise ValueError(f"\u201c{after['name']}\u201d was removed from the task list. Change it or send it now.")
                holds = row.get("status") in after["on"]
        except ValueError as exc:
            changed |= _mark(item, "failed", str(exc))
            continue
        if holds:
            after["met"] = item["due"] = now
            changed = True
    if changed:
        _assign(chat, sorted(chat.get("scheduled", []), key=_order))
    return changed


def waiting(chat):
    return any(item["state"] == "waiting" for item in chat.get("scheduled", []))


def blocked(host, service):
    """Why Send would be refused right now for a reason that clears by itself."""
    if not host.models:
        # Before the gateway answers, every model looks missing; that is no
        # reason to give up on a message.
        return "Waiting for Chat's model list. Check that the gateway is running."
    if service._branch_working or host.workspace_busy(service.chat["workspace"], branch_only=True, project=service.chat.get("projectID")):
        return "Waiting for this checkout's branch operation to finish."
    if not service.busy and sum(other.busy for other in list(host.sessions.values())) >= host.max_active:
        return f"Waiting for one of the {host.max_active} running chats to finish."
    return None


def handle(host, service, command):
    """Bank, change, cancel or send now. Only send now reaches the turn, and as
    an ordinary send; the rest never touch the turn, the draft or the transcript."""
    action = command["command"]
    now = host.scheduler.clock()
    result = {}
    with service._mutex:
        items = service.chat.get("scheduled", [])
        if action == "schedule":
            if len(items) >= MAX_ITEMS:
                raise ValueError(f"A chat holds at most {MAX_ITEMS} scheduled messages. Send or cancel one first.")
            if ("due" in command) == ("after" in command):
                raise ValueError("Choose a time or what the message waits for.")
            # A message waiting on work keeps its creation time as `due` until
            # the condition holds, so every client can still read a number.
            after = condition(service, command["after"]) if "after" in command else None
            when = now if after else _due_time(command.get("due"), now)
            identifier = uuid.uuid4().hex
            folder = _folder(service, identifier)
            try:
                # Send's own intake and checks, with the originals copied now:
                # the files they came from may be gone by the due time.
                accepted = service.prepare_update(command, root=folder)["entry"]
                item = {"id": identifier, "text": accepted["text"], "mentions": accepted.get("mentions", []),
                        "attachments": _bank(folder, accepted["attachments"], command.get("attachments") or []),
                        "due": when, "created": now, "state": "scheduled", "reason": ""}
                if after: item["after"] = after
                _store(service, sorted([*items, item], key=_order), items)
            except BaseException:
                shutil.rmtree(folder, ignore_errors=True)
                raise
            result = {"scheduled": identifier}
        else:
            item = next((row for row in items if row["id"] == command.get("scheduled")), None)
            if item is None:
                raise ValueError("This scheduled message was already sent or cancelled.")
            if action == "schedule_edit":
                if not {"due", "after", "text", "mentions"} & set(command):
                    raise ValueError("Change the time or the text.")
                if {"due", "after"} <= set(command):
                    raise ValueError("Choose a time or what the message waits for.")
                # Any change is the user's answer to a failure: it is due again.
                changed = {**item, "state": "scheduled", "reason": ""}
                if "due" in command:
                    changed["due"] = _due_time(command["due"], now)
                    changed.pop("after", None)
                elif "after" in command:
                    changed.update(due=now, after=condition(service, command["after"]))
                if "text" in command or "mentions" in command:
                    text = command.get("text", item["text"])
                    changed["mentions"] = service.check_text(text, command.get("mentions"), item["attachments"])
                    changed["text"] = text
                _store(service, sorted([changed if row is item else row for row in items], key=_order), items)
            elif action == "schedule_cancel":
                _store(service, [row for row in items if row is not item], items)
                _discard(service, item)
    if action == "schedule_send":
        send(host, service, item, due=None)
    publish(service, request=command.get("request"))
    host.publish_summaries()
    host.scheduler.changed()
    if conditional(service.chat): host.scheduler.watch(service.chat["id"])
    return result


def send(host, service, item, *, due):
    """Send a banked message as the composer would now: an update if the chat runs.

The send's own save also drops it from the bank, in one write, so a crash can
neither lose it nor send it twice. `due` stamps a scheduled delivery; send now
passes None and is an ordinary send.
"""
    chat, identifier = service.chat, service.chat["id"]
    with service._mutex:
        previous = chat.get("scheduled", [])
        _assign(chat, [row for row in previous if row is not item])
        command = {"command": "steer" if service.busy else "send", "id": identifier, "chat": identifier,
                   "request": item["id"], "text": item["text"], "mentions": item["mentions"],
                   "attachments": [{"path": row["path"], **({"extractedText": row["extractedText"]} if "extractedText" in row else {})}
                                   for row in item["attachments"]]}
    try:
        host.handle(command, scheduled=due)
    except BaseException:
        with service._mutex:
            # A failure after the message was accepted must not bank it again.
            if not any(row.get("clientRequest") == item["id"] for row in chat["entries"]):
                _assign(chat, previous)
                raise
    _discard(service, item)


class Scheduler:
    """Decides when to look; the serial owner delivers.

The thread holds no chat state. It reads due times from the Host's header
cache and hands one delivery pass at a time to the owner with dispatch_event,
the way other internal work reaches it. There is no command a client could
send to deliver.
"""
    def __init__(self, host):
        self.host = host
        self.clock = time.time
        # Chat -> wall time before which it is not tried again: a waiting chat
        # waits for a wake-up or the next poll, never a loop.
        self.retry = {}
        # Chats whose conditional messages are to be checked on the next pass.
        self.watching = set()
        # Team limit resumes. Chat -> wall time before which it is not looked
        # at again, and chat -> the due time already acted on: a Team that
        # could not start then waits for the user, never for the next poll.
        self.resume_retry, self.resume_settled = {}, {}
        self.pending = False
        self._wake = threading.Event()
        self._lock = threading.Lock()
        self._thread = None

    def start(self):
        if self.host.dispatch_event is None or self._thread is not None: return
        # A message saved waiting on work is checked once at start: recovery
        # can have ended the member or turn it waited on.
        with self.host._metadata:
            saved = {identifier for identifier, row in self.host.headers.items() if row.get("scheduledAfter")}
        with self._lock: self.watching |= saved
        self._thread = threading.Thread(target=self._run, name="chat-schedule", daemon=True)
        self._thread.start()

    def stop(self):
        self._wake.set()
        if self._thread is not None and self._thread is not threading.current_thread():
            self._thread.join(1)

    def changed(self):
        """A banked list changed: look again for the next due time."""
        self._wake.set()

    def watch(self, identifier):
        """The chat's state, Team or tasks changed while a message waits on them."""
        with self._lock: self.watching.add(identifier)
        self._wake.set()

    def wake(self):
        """A state change may have cleared a refusal: try waiting messages now."""
        with self._lock:
            if not self.retry: return
            self.retry.clear()
        self._wake.set()

    def next_due(self):
        """Wall-clock time of the next pass, or None when nothing is banked."""
        with self.host._metadata:
            moments = [(identifier, row["scheduledNext"]) for identifier, row in self.host.headers.items()
                       if row.get("scheduledNext") is not None]
        with self._lock:
            due = [max(moment, self.retry.get(identifier, moment)) for identifier, moment in moments]
        return min(due + [when for _, _, when in self._resumes(self.clock())], default=None)

    def _resumes(self, now):
        """(chat, due time, when to look) for each ended Team with members parked
        at a usage limit, from the header cache. One that fell due longer ago
        than chat_team.RESUME_WINDOW is left for the user."""
        import chat_team
        with self.host._metadata:
            rows = {identifier: row[chat_team.RESUME_HEADER] for identifier, row in self.host.headers.items()
                    if row.get(chat_team.RESUME_HEADER) is not None}
        with self._lock:
            for kept in (self.resume_retry, self.resume_settled):
                for identifier in set(kept) - set(rows): del kept[identifier]
            return [(identifier, moment, max(moment, self.resume_retry.get(identifier, moment))) for identifier, moment in rows.items()
                    if now - moment < chat_team.RESUME_WINDOW and self.resume_settled.get(identifier) != moment]

    def _run(self):
        while not self.host.closing:
            self._wake.clear()
            delay = TICK
            try:
                if not self.pending:
                    moment = self.next_due()
                    with self._lock:
                        if self.watching: moment = self.clock()
                    if moment is not None:
                        delay = moment - self.clock()
                        if delay <= 0:
                            self.pending = True
                            if self.host.dispatch_event(self.deliver): delay = TICK
                            else: self.pending, delay = False, 1  # The owner's queue is full: look again shortly.
            except Exception:
                # One thread serves every chat: an error waits for the next look, it never ends scheduling.
                self.pending, delay = False, TICK
            self._wake.wait(min(delay, TICK))

    def deliver(self):
        """One pass on the serial owner: every due message in every chat, oldest
        due first (ties by creation). It runs as an owner callback, so nothing
        may escape it."""
        try:
            if self.host.closing: return
            now = self.clock()
            with self._lock: watched, self.watching = self.watching, set()
            settled = False
            for identifier in watched:
                try:
                    service = self.host.session(identifier)
                    with service._mutex:
                        if not settle(service, now): continue
                        service.store.save(service.chat)
                    publish(service)
                    settled = True
                    # A condition that now holds is due at once, not at the next poll.
                    with self._lock: self.retry.pop(identifier, None)
                except Exception as exc:
                    self._notice(identifier, exc)
            if settled: self.host.publish_summaries()
            with self.host._metadata:
                ready = [identifier for identifier, row in self.host.headers.items()
                         if row.get("scheduledNext") is not None and row["scheduledNext"] <= now]
            services, queue = {}, []
            for identifier in ready:
                with self._lock:
                    if self.retry.get(identifier, now) > now: continue
                    # Tried again only later unless this pass empties it, so even a
                    # chat that cannot be read is never retried in a loop.
                    self.retry[identifier] = now + POLL
                try:
                    services[identifier] = self.host.session(identifier)
                except Exception as exc:
                    self._notice(identifier, exc)
                    continue
                queue += [(item, identifier) for item in due(services[identifier].chat, now)]
            reasons, marked, changed = {}, set(), set()
            for item, identifier in sorted(queue, key=lambda pair: _order(pair[0])):
                service = services[identifier]
                # A chat that cannot take one message keeps every later one in place.
                reason = reasons.get(identifier) or blocked(self.host, service)
                if reason is None:
                    try:
                        send(self.host, service, item, due=item["due"])
                        changed.add(identifier)
                        continue
                    except Exception as exc:
                        # A refusal that will not clear by itself waits for the user.
                        state, reason = "failed", str(exc)
                else:
                    reasons[identifier], state = reason, "waiting"
                with service._mutex:
                    if _mark(item, state, reason): marked.add(identifier); changed.add(identifier)
            for identifier, service in services.items():
                if not due(service.chat, now):
                    with self._lock: self.retry.pop(identifier, None)
                try:
                    if identifier in marked:
                        with service._mutex: service.store.save(service.chat)
                    if identifier in changed: publish(service)
                except Exception as exc:
                    self._notice(identifier, exc)
            if changed: self.host.publish_summaries()
        except Exception as exc:
            self._notice(None, exc)
        finally:
            # Its own attempt: a pass that failed above must still mark each
            # due resume as looked at, or the thread would ask again at once.
            try:
                if not self.host.closing: self._resume(self.clock())
            except Exception as exc:
                self._notice(None, exc, "Usage-limit resumes could not be checked: ")
            self.pending = False
            self._wake.set()

    def _resume(self, now):
        """Start again the ended Teams whose usage limits have reset.

        What clears by itself (another run of the chat, the sixteen-chat ceiling,
        a branch operation, a model list still loading) is checked from the
        header, so a transcript is loaded only for a Team that can start."""
        import chat_team
        started = False
        for identifier, moment, when in self._resumes(now):
            if when > now: continue
            with self._lock: self.resume_retry[identifier] = now + POLL
            try:
                with self.host._metadata: row = self.host.headers.get(identifier)
                live = self.host.sessions.get(identifier)
                if row is None or live is not None and live.busy: continue  # A running Team resumes its own members.
                if (not self.host.models or sum(other.busy for other in list(self.host.sessions.values())) >= self.host.max_active
                        or self.host.workspace_busy(row["workspace"], branch_only=True, project=row.get("projectID"))): continue
                service = self.host.session(identifier)
                service.workspaces.ensure_mounted(service.chat["workspace"])
                started |= bool(chat_team.resume_ended(service, now))
            except Exception as exc:
                self._notice(identifier, exc, "A Team could not resume after its usage limit reset: ")
            with self._lock:
                self.resume_settled[identifier] = moment
                self.resume_retry.pop(identifier, None)
        if started: self.host.publish_summaries()

    def _notice(self, identifier, error, what="Scheduled messages could not be checked: "):
        try:
            self.host.emit({"event": "notice", **({"chat": identifier} if identifier else {}), "message": what + str(error)[:300]})
        except Exception:
            pass  # A closed client cannot stop the next pass.


def _order(item):
    # A message still waiting on work has no place in time yet: it follows the timed ones.
    return pending(item), item["due"], item["created"]


def _due_time(value, now):
    # A plain comparison also refuses NaN and infinity.
    if type(value) not in (int, float) or not now < value <= now + MAX_AHEAD:
        raise ValueError("Choose a time in the future, at most 366 days ahead.")
    return float(value)


def _mark(item, state, reason):
    reason = " ".join(str(reason).split())[:500]
    if (item["state"], item["reason"]) == (state, reason): return False
    item.update(state=state, reason=reason)
    return True


def _assign(chat, items):
    if items: chat["scheduled"] = items
    else: chat.pop("scheduled", None)


def _store(service, items, previous):
    _assign(service.chat, items)
    try:
        service.store.save(service.chat)
    except BaseException:
        _assign(service.chat, previous)
        raise


def _folder(service, identifier):
    """Banked originals live beside the chat's attachments; deleting the chat removes them."""
    return Path(service.store.root) / service.chat["id"] / "scheduled" / identifier


def _bank(folder, rows, inputs):
    """Keep each copy under its original name: delivery reads it back through
    send's intake, so the message shows the names it would have shown today."""
    kept = []
    for row, source in zip(rows, inputs):
        directory = folder / row["id"]
        directory.mkdir(mode=0o700)
        target = directory / row["name"]
        os.replace(row["path"], target)
        item = {key: row[key] for key in ("id", "name", "kind", "size")}
        item["path"] = str(target)
        with target.open("rb") as stream:
            # A PDF's text came from the Mac's reader; nothing here can extract it again.
            if stream.read(5) == b"%PDF-": item["extractedText"] = source["extractedText"]
        kept.append(item)
    if rows: (folder / "attachments").rmdir()
    return kept


def _discard(service, item):
    shutil.rmtree(_folder(service, item["id"]), ignore_errors=True)
