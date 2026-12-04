"""Scheduled messages: sends a chat holds until a time the user chose.

A banked message waits in its chat's saved file, apart from the transcript, the
composer and any running turn. At its due time the Host sends it exactly as the
composer would at that moment: a new turn when the chat is idle, an update to
the running turn when it is busy (a Team takes it at a member boundary). Only
the user (change, cancel, send now) or deleting the chat removes one. Other
sends, a stop, a retry, a model or Team change, a detaching client and a Host
restart leave it where it is. docs/chat-host.md is the contract.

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
HEADER = ("scheduledCount", "scheduledNext")
FIELDS = ("id", "text", "mentions", "due", "created", "state", "reason")


def header(chat):
    """How many messages a chat holds and when the next one is due.

A saved metadata row carries these fields; a live chat derives them. A failed
message counts, but has no due time until the user changes or sends it.
"""
    items = chat.get("scheduled")
    if items is None:
        # Read back from disk: a damaged value must not reach the scheduler.
        count, upcoming = chat.get("scheduledCount"), chat.get("scheduledNext")
        if type(count) is not int or count < 1: return {}
        return {"scheduledCount": count, "scheduledNext": upcoming if type(upcoming) in (int, float) else None}
    upcoming = [item["due"] for item in items if item["state"] != "failed"]
    return {"scheduledCount": len(items), "scheduledNext": min(upcoming, default=None)} if items else {}


def public(chat):
    """The banked list as clients see it, in delivery order."""
    return [{**{key: item[key] for key in FIELDS},
             "attachments": [{key: row[key] for key in ("id", "name", "path", "kind", "size")} for row in item["attachments"]]}
            for item in chat.get("scheduled", [])]


def publish(service, *, request=None, notice=None):
    """The chat's whole banked list: sent on every change and with every first picture."""
    with service._mutex:
        event = {"event": "scheduled", "chat": service.chat["id"], "scheduled": public(service.chat)}
        if request is not None: event["request"] = request
        if notice is not None: event["notice"] = notice
        service.emit(event)


def due(chat, now):
    """What should go now, oldest due first (ties by creation)."""
    return [item for item in chat.get("scheduled", []) if item["state"] != "failed" and item["due"] <= now]


def waiting(chat):
    return any(item["state"] == "waiting" for item in chat.get("scheduled", []))


def blocked(host, service):
    """Why Send would be refused right now for a reason that clears by itself."""
    if not host.models:
        # Before the gateway answers, every model looks missing; that is no
        # reason to give up on a message.
        return "Waiting for Chat's model list. Check that the gateway is running."
    if service._steering:
        return "Waiting for the previous update to finish interrupting the turn."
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
            when = _due_time(command.get("due"), now)
            identifier = uuid.uuid4().hex
            folder = _folder(service, identifier)
            try:
                # Send's own intake and checks, with the originals copied now:
                # the files they came from may be gone by the due time.
                accepted = service.prepare_update(command, root=folder)["entry"]
                item = {"id": identifier, "text": accepted["text"], "mentions": accepted.get("mentions", []),
                        "attachments": _bank(folder, accepted["attachments"], command.get("attachments") or []),
                        "due": when, "created": now, "state": "scheduled", "reason": ""}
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
                if not {"due", "text", "mentions"} & set(command):
                    raise ValueError("Change the time or the text.")
                # Any change is the user's answer to a failure: it is due again.
                changed = {**item, "state": "scheduled", "reason": ""}
                if "due" in command:
                    changed["due"] = _due_time(command["due"], now)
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
        self.pending = False
        self._wake = threading.Event()
        self._lock = threading.Lock()
        self._thread = None

    def start(self):
        if self.host.dispatch_event is None or self._thread is not None: return
        self._thread = threading.Thread(target=self._run, name="chat-schedule", daemon=True)
        self._thread.start()

    def stop(self):
        self._wake.set()
        if self._thread is not None and self._thread is not threading.current_thread():
            self._thread.join(1)

    def changed(self):
        """A banked list changed: look again for the next due time."""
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
            return min((max(moment, self.retry.get(identifier, moment)) for identifier, moment in moments), default=None)

    def _run(self):
        while not self.host.closing:
            self._wake.clear()
            delay = TICK
            try:
                if not self.pending:
                    moment = self.next_due()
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
            self.pending = False
            self._wake.set()

    def _notice(self, identifier, error):
        try:
            self.host.emit({"event": "notice", **({"chat": identifier} if identifier else {}),
                            "message": "Scheduled messages could not be checked: " + str(error)[:300]})
        except Exception:
            pass  # A closed client cannot stop the next pass.


def _order(item):
    return item["due"], item["created"]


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
