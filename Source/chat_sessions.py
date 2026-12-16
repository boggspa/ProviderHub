"""One JSONL worker, independently owned chats, and bounded live requests.

Selection is a view cursor. It never changes the chat owned by a running
ChatService. There is no idle timer or process per saved chat; one thread
watches the due times of scheduled messages (chat_schedule).
"""
from __future__ import annotations

import copy
from datetime import datetime, timezone
import json
from pathlib import Path
import shlex
import subprocess
import threading
import time
import uuid

from chat_runtime import ChatService, GatewayClient, live_configure_allowed, workspace_owner
from chat_processes import ProcessRegistry
import chat_execution
import chat_schedule
import chat_tasks
from chat_team import live_editable as live_team_edit
from chat_tools import ChatToolRunner, shell_env_overrides
from chat_workspaces import ChatWorkspaces, workspace_identity

MAX_ACTIVE_CHATS = 16
MAX_ACTIVE_REQUESTS = 16
MAX_REMOTE_EVENTS = 256
# Model requests share the gateway's 16-slot admission budget. Waiting for
# user input or local work does not occupy a provider-request slot.
HEADER_KEYS = ("id", "title", "updated", "route", "account", "workspace", "effort", "approvalMode", "scope", "status")


def last_user_message(chat, previous=None):
    """When the user last sent this chat a message, as ISO text: the list's order.

    `updated` moves on every save, so listing chats by it made them jump about
    while replies, helpers and Team members worked. Only a `user` entry moves
    this: a send, a steer (an update sent mid-turn) or an answer to a question.
    It never goes back. A chat saved before the field existed starts from the
    `updated` it was listed by (`previous`, its header's value), so old chats
    keep their places; a chat with no message yet is listed from its creation."""
    marks = [mark for mark in (chat.get("lastUserMessage"), previous) if isinstance(mark, str) and mark]
    for row in reversed(chat.get("entries") or ()):
        if isinstance(row, dict) and row.get("kind") == "user":
            if type(row.get("time")) in (int, float):
                marks.append(datetime.fromtimestamp(row["time"], timezone.utc).isoformat())
            break
    return max(marks) if marks else chat.get("updated")


def list_order(row):
    """A header's place in the chat list, newest message first."""
    return row.get("lastUserMessage") or row.get("updated") or ""


def chat_header(chat):
    result = {**{key: chat.get(key) for key in HEADER_KEYS}, **chat_schedule.header(chat)}
    # A header read from a chat saved before the field existed is listed by its `updated`.
    result["lastUserMessage"] = chat.get("lastUserMessage") or chat.get("updated")
    if chat.get("projectID"):
        result["projectID"] = chat["projectID"]
    return result


class ResourceGate:
    """Bounded active work; waiters sleep until release, Stop, or shutdown."""
    def __init__(self, capacity):
        self.capacity, self.active = capacity, 0
        self.condition = threading.Condition()

    def take(self, cancel, closing):
        with self.condition:
            while self.active >= self.capacity and not cancel.is_set() and not closing():
                self.condition.wait()
            if cancel.is_set() or closing(): raise InterruptedError("Stopped while waiting for a resource")
            self.active += 1

    def release(self):
        with self.condition:
            self.active -= 1
            self.condition.notify_all()

    def wake(self):
        with self.condition: self.condition.notify_all()


class SharedWorkspaces(ChatWorkspaces):
    def __init__(self, *args):
        self._lock = threading.RLock()
        super().__init__(*args)

    def remember(self, *args, **kwargs):
        with self._lock: return super().remember(*args, **kwargs)

    def catalogue(self):
        with self._lock: return super().catalogue()

    def create_project(self, *args):
        with self._lock: return super().create_project(*args)

    def project_folders(self, *args):
        with self._lock: return super().project_folders(*args)

    def secondaries(self, *args):
        with self._lock: return super().secondaries(*args)

    def attach(self, *args):
        with self._lock: return super().attach(*args)

    def detach(self, *args):
        with self._lock: return super().detach(*args)


class SessionStore:
    """The process owns storage; sessions update only their own snapshot."""
    def __init__(self, host):
        self.host = host
        self.root = host.store.root

    def save(self, chat):
        with self.host._metadata:
            previous = self.host.headers.get(chat["id"], {})
        if chat.get("status") != "working" and (chat.get("teamTasks") or chat.get("todos")):
            if previous.get("status") == "working":
                chat["lastTaskRunEnded"] = chat["updated"]
        chat["lastUserMessage"] = last_user_message(chat, previous.get("lastUserMessage"))
        self.host.store.save(chat)
        self.host.record(chat)

    def load(self, identifier):
        return self.host.store.load(identifier)

    def path(self, identifier):
        return self.host.store.path(identifier)

    def delete(self, identifier):
        self.host.store.delete(identifier)
        with self.host._metadata:
            header = self.host.headers.pop(identifier, None)
        self.host.board.forget(identifier)
        if header and header.get("workspace") and self.host.peers.available:
            endpoint = self.host.peers.broker.find_internal(identifier, header["workspace"])
            if endpoint is not None:
                self.host.peers.broker.revoke(endpoint["thread_id"])

    def headers(self):
        with self.host._metadata:
            # Replies, helpers and Team members save often; only a message the
            # user sends moves a chat up the list (last_user_message).
            return sorted((dict(row) for row in self.host.headers.values()), key=list_order, reverse=True)


class SessionTransport:
    """Cancellation reaches exactly one socket, including delegated requests."""
    def __init__(self, host, client):
        self.host, self.client, self.root = host, client, getattr(client, "root", host.store.root.parent)

    def catalogue(self):
        return self.client.catalogue()

    def cancel(self):
        self.client.cancel()
        self.host.wake_waiters()

    def stream(self, payload, cancel, delta):
        if self.host.closing or cancel.is_set(): raise InterruptedError("Stopped")
        self.host._requests.take(cancel, lambda: self.host.closing)
        try:
            if self.host.closing or cancel.is_set(): raise InterruptedError("Stopped")
            chat_execution.guard(getattr(cancel, "owner", None))
            return self.client.stream(payload, cancel, delta)
        finally:
            self.host._requests.release()


_SAFE_ENV_VARS = frozenset({"LC_ALL", "LANG", "PAGER", "GIT_PAGER", "NO_COLOR", "CLICOLOR", "COLUMNS", "TERM"})
_SAFE_BIN_DIRS = frozenset({"/bin", "/usr/bin", "/opt/homebrew/bin", "/usr/local/bin"})
_READONLY_SIMPLE_COMMANDS = frozenset({
    "ls", "cat", "head", "tail", "wc", "stat", "pwd", "which", "dirname",
    "basename", "realpath", "readlink", "uname", "id", "whoami", "true", "false",
    "echo", "printf", "grep", "egrep", "fgrep", "ag", "diff", "cmp",
    "comm", "cut", "tr", "nl", "md5", "shasum", "sha256sum", "cksum",
    "du", "df", "jq",
})
_READONLY_GIT_SUBCOMMANDS = frozenset({
    "status", "diff", "log", "show", "ls-files", "ls-tree", "rev-parse", "rev-list",
    "describe", "shortlog", "blame", "annotate", "grep", "cat-file", "merge-base",
    "name-rev", "check-ignore", "count-objects", "for-each-ref", "show-ref",
    "diff-index", "diff-files", "diff-tree", "verify-commit", "verify-tag",
})
_FORBIDDEN_SHELL_TOKENS = frozenset({";", "&", ">", ">>", "<", "<<", "<>", ">&", "<&", "(", ")"})
_FIND_MUTATING_FLAGS = frozenset({"-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls"})
_GIT_BRANCH_MUTATING = frozenset({
    "-d", "-D", "-m", "-M", "-c", "-C", "-f", "-u", "--delete", "--move", "--copy",
    "--force", "--set-upstream", "--set-upstream-to", "--unset-upstream",
    "--edit-description", "--create-reflog", "--track", "--no-track",
})
_GIT_BRANCH_LIST_FLAGS = frozenset({
    "-l", "--list", "-a", "--all", "-r", "--remotes", "--show-current",
    "--contains", "--no-contains", "--merged", "--no-merged",
})
_GIT_TAG_MUTATING = frozenset({"-a", "-s", "-u", "-d", "-f", "-m", "-F", "--annotate", "--sign", "--delete", "--force", "--message", "--file"})
_GIT_CONFIG_MUTATING = frozenset({"--add", "--replace-all", "--unset", "--unset-all", "--remove-section", "--rename-section", "-e", "--edit"})


def _has_unquoted_dollar(command: str) -> bool:
    """Return True if an unescaped '$' appears outside single quotes.

    Prevents shell variable expansion (e.g. `uniq $ARGS` or `tree $FLAGS`) from
    turning a token-checked command into a file-writing invocation at runtime,
    while still allowing single-quoted regex anchors like `rg 'foo$'`.
    """
    in_single = False
    in_double = False
    escaped = False
    for ch in command:
        if escaped:
            escaped = False
            continue
        if in_single:
            if ch == "'":
                in_single = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if in_double:
            if ch == '"':
                in_double = False
            elif ch == "$":
                return True
            continue
        if ch == "'":
            in_single = True
        elif ch == '"':
            in_double = True
        elif ch == "$":
            return True
    return False


def _has_forbidden_flag(args: list[str], *, short_chars: str = "", long_names: tuple[str, ...] = ()) -> bool:
    """Check flags before `--`, including clustered short options like `-ao`."""
    for tok in args:
        if tok == "--":
            break
        if tok.startswith("--"):
            for name in long_names:
                if tok == name or tok.startswith(name + "="):
                    return True
        elif tok.startswith("-") and len(tok) > 1:
            if short_chars and any(ch in tok[1:] for ch in short_chars):
                return True
    return False


def _is_readonly_uniq(args: list[str]) -> bool:
    """`uniq [opts] [input [output]]` writes its second positional argument.

    Allow only when at most one non-option token (including `-` for stdin and
    any token after `--`) is present; option arguments like `-f 1 in` count
    conservatively as extra non-option tokens and fall back to the writer lock.
    """
    positional = 0
    after_double_dash = False
    for tok in args:
        if after_double_dash:
            positional += 1
        elif tok == "--":
            after_double_dash = True
        elif tok == "-" or not tok.startswith("-"):
            positional += 1
        if positional > 1:
            return False
    return True


def _is_readonly_git(args: list[str]) -> bool:
    idx = 0
    while idx < len(args):
        tok = args[idx]
        if tok in {"-P", "--no-pager", "--literal-pathspecs", "--no-optional-locks"}:
            idx += 1
        elif tok in {"-C", "--git-dir", "--work-tree"}:
            idx += 2
        elif tok.startswith(("--git-dir=", "--work-tree=")):
            idx += 1
        elif tok.startswith("-"):
            # Reject -c / --config-env or any unknown global flag.
            return False
        else:
            break
    if idx >= len(args):
        return False
    sub = args[idx]
    rest = args[idx + 1:]
    if _has_forbidden_flag(rest, long_names=("--output", "--ext-diff", "--open-files-in-pager")):
        return False
    if sub == "grep" and _has_forbidden_flag(rest, short_chars="O"):
        return False
    if sub in _READONLY_GIT_SUBCOMMANDS:
        return True
    if sub == "branch":
        if any(tok in _GIT_BRANCH_MUTATING or tok.startswith("--set-upstream-to=") for tok in rest):
            return False
        return (not rest
                or any(tok in _GIT_BRANCH_LIST_FLAGS for tok in rest)
                or all(tok.startswith("-") for tok in rest))
    if sub == "tag":
        if any(tok in _GIT_TAG_MUTATING for tok in rest):
            return False
        return not rest or any(tok in {"-l", "--list"} for tok in rest)
    if sub == "stash":
        return bool(rest) and rest[0] in {"list", "show"}
    if sub == "remote":
        return not rest or rest[0] in {"-v", "--verbose", "show", "get-url"}
    if sub == "config":
        if any(tok in _GIT_CONFIG_MUTATING for tok in rest):
            return False
        return any(tok in {"--get", "--get-all", "--get-regexp", "--list", "-l"} for tok in rest)
    return False


def _is_readonly_segment(tokens: list[str]) -> bool:
    idx = 0
    while idx < len(tokens) and "=" in tokens[idx] and not tokens[idx].startswith("-"):
        name, _ = tokens[idx].split("=", 1)
        if name not in _SAFE_ENV_VARS:
            return False
        idx += 1
    if idx >= len(tokens):
        return False
    raw_cmd = tokens[idx]
    args = tokens[idx + 1:]
    if "/" in raw_cmd:
        if str(Path(raw_cmd).parent) not in _SAFE_BIN_DIRS:
            return False
        cmd = Path(raw_cmd).name
    else:
        cmd = raw_cmd
    if cmd in _READONLY_SIMPLE_COMMANDS:
        return True
    if cmd == "uniq":
        return _is_readonly_uniq(args)
    if cmd == "tree":
        return not _has_forbidden_flag(args, short_chars="o", long_names=("--output",))
    if cmd == "file":
        return not _has_forbidden_flag(args, short_chars="C", long_names=("--compile",))
    if cmd == "sort":
        return not _has_forbidden_flag(args, short_chars="o", long_names=("--output",))
    if cmd == "find":
        return not any(tok in _FIND_MUTATING_FLAGS for tok in args)
    if cmd == "rg":
        return not _has_forbidden_flag(args, long_names=("--pre", "--pre-glob"))
    if cmd == "fd":
        return not _has_forbidden_flag(args, short_chars="xX", long_names=("--exec", "--exec-batch"))
    if cmd == "git":
        return _is_readonly_git(args)
    return False


def _is_readonly_shell_command(command) -> bool:
    """Return True only when a /bin/sh command is provably read-only.

    Used by WorkspaceRunner to let parallel agents inspect git state and
    workspace files without stalling behind the exclusive checkout writer lock.
    Anything ambiguous, redirected, variable-expanded, subshell-expanded, or
    unrecognized returns False and falls back to the exclusive writer gate.
    """
    if not isinstance(command, str) or not command.strip():
        return False
    if any(needle in command for needle in ("\n", "\r", "`", "$(")):
        return False
    if _has_unquoted_dollar(command):
        return False
    try:
        lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
        lexer.whitespace_split = True
        tokens = list(lexer)
    except ValueError:
        return False
    if not tokens:
        return False
    segments: list[list[str]] = []
    current: list[str] = []
    for tok in tokens:
        if tok in {"|", "&&", "||"}:
            if not current:
                return False
            segments.append(current)
            current = []
        elif tok in _FORBIDDEN_SHELL_TOKENS or (len(tok) > 1 and tok[0] in "><&;()|"):
            return False
        else:
            current.append(tok)
    if not current:
        return False
    segments.append(current)
    return all(_is_readonly_segment(seg) for seg in segments)


class WorkspaceRunner:
    def __init__(self, host, workspace, cancel_event, roots=()):
        self.host, self.cancel = host, cancel_event
        owner = getattr(cancel_event, "owner", None)
        chat = getattr(owner, "chat", None)
        self.project = workspace_owner(owner, chat).get("projectID") if chat else None
        attached = host.workspaces.secondaries(workspace, self.project)
        # The chat's own folders (chat_tasks.folders) arrive in `roots` ahead of
        # its project's attached ones; they do not change while it runs.
        self.folders = tuple(root for root in roots if root not in attached)
        roots = self.current_roots(attached)
        self.runner = host.runner_type(workspace, cancel_event=cancel_event, **({"roots": roots} if roots else {}))
        self.runner.processes = host.processes
        self.workspace = workspace

    def current_roots(self, attached):
        return [*self.folders, *(root for root in attached if root not in self.folders)] if self.folders else attached

    def describe(self, name, args):
        self.refresh_roots()
        return self.runner.describe(name, args)

    def refresh_roots(self):
        # Refresh at tool boundaries, including after waiting for approval.
        # A detached folder must not remain authorized in a turn's cached runner.
        self.host.workspaces.ensure_mounted(self.workspace)
        if self.project:
            self.host.workspaces.resolve_workspace(self.project)
        if isinstance(self.runner, ChatToolRunner):
            roots = self.current_roots(self.host.workspaces.secondaries(self.workspace, self.project))
            for root in roots:
                if Path(root).is_dir(): self.host.workspaces.ensure_mounted(root)
            self.runner.extra_roots = tuple(Path(root).resolve() for root in roots if Path(root).is_dir())
            self.runner.roots = (self.runner.workspace, *self.runner.extra_roots)

    def execute(self, name, args, **options):
        # options: attach_image's attachment_root/remaining_bytes and an
        # approved view_image's outside_image, passed through unchanged.
        self.refresh_roots()
        if name not in {"apply_patch", "run_shell"}: return self.runner.execute(name, args, **options)
        if (name == "run_shell" and isinstance(args, dict)
                and not args.get("background")
                and _is_readonly_shell_command(args.get("command"))):
            if self.cancel.is_set() or self.host.closing: raise InterruptedError("Stopped")
            if self.host.workspace_busy(self.workspace, branch_only=True, project=self.project):
                raise ValueError("Wait for this checkout's branch operation to finish.")
            chat_execution.guard(getattr(self.cancel, "owner", None))
            # Prevent read-only git commands (e.g. `git status`) from taking
            # `.git/index.lock` while a peer holds the checkout writer lock.
            with shell_env_overrides({"GIT_OPTIONAL_LOCKS": "0"}):
                return self.runner.execute(name, args)
        keys = sorted(self.host.workspace_keys(self.workspace, self.folders, project=self.project), key=str)
        with self.host._metadata:
            locks = [self.host._writers.setdefault(key, ResourceGate(1)) for key in keys]
        # Never hold the checkout while waiting for a user's approval. The
        # service calls execute only after approval; Stop can release a waiter.
        acquired = []
        try:
            for lock in locks:
                lock.take(self.cancel, lambda: self.host.closing)
                acquired.append(lock)
            if self.cancel.is_set() or self.host.closing: raise InterruptedError("Stopped")
            if self.host.workspace_busy(self.workspace, branch_only=True, project=self.project):
                raise ValueError("Wait for this checkout's branch operation to finish.")
            chat_execution.guard(getattr(self.cancel, "owner", None))
            self.refresh_roots()
            if isinstance(self.runner, ChatToolRunner):
                # Attach may occur while a writer waits: newly granted roots
                # become usable on the next call after taking their gates.
                self.runner.roots = tuple(root for root in self.runner.roots if self.host.workspace_key(root) in keys)
                self.runner.extra_roots = self.runner.roots[1:]
            return self.runner.execute(name, args)
        finally:
            for lock in reversed(acquired): lock.release()


class ChatHost:
    def __init__(self, store, transport, emit, *, child_factory=None, runner=ChatToolRunner,
                 max_active=MAX_ACTIVE_CHATS, dispatch=None, dispatch_event=None):
        self.store, self.catalogue_transport, self._emit = store, transport, emit
        self.dispatch = dispatch
        self.dispatch_event = dispatch_event
        self.remote = None
        self._remote_delivery_lock = threading.Lock()
        self._remote_events = []
        self._remote_resync = False
        self._remote_scheduled = False
        self._remote_generation = 0
        self._remote_retry = None
        self._remote_refresh_thread = None
        self.client_factory = child_factory or (lambda: GatewayClient(transport.root))
        self.runner_type, self.max_active = runner, max_active
        self._metadata = threading.RLock()
        self._search_generation = 0
        self._output = threading.RLock()
        self._remote_browser_lock = threading.RLock()
        self._remote_browser_pending = set()
        self._requests = ResourceGate(MAX_ACTIVE_REQUESTS)
        self._writers = {}
        self.processes = ProcessRegistry(self.publish_processes)
        # Saved metadata rows carry each chat's scheduled-message clock, so the
        # scheduler knows every due time without loading a transcript. The
        # Tasks board keeps its own projection of the same rows.
        rows = store.headers()
        self.headers = {row["id"]: chat_header(row) for row in rows}
        self.workspaces = SharedWorkspaces(store.root, (row["workspace"] for row in self.headers.values() if not row.get("projectID")))
        self.models = []
        self.preferences = {"webSearch": True}
        self.sessions = {}
        self.sides = {}
        self.view_id = None
        # Selection is presentation only. Each client may watch several chats.
        self.subscriptions = {}
        self.closing = False
        self._initializing = False
        self._creating = None
        self._replacing = None
        self._last_summaries = None
        self.session_store = SessionStore(self)
        from chat_capabilities import ChatCapabilities
        self.capabilities = ChatCapabilities(store.root, self.emit)
        from chat_peers import ChatPeers
        self.peers = ChatPeers(store.root / "peers")
        self.scheduler = chat_schedule.Scheduler(self)
        self.board = chat_tasks.Board(self, rows)

    def emit(self, event):
        self._emit(event)
        if self.dispatch_event is None or self.remote is None or self.remote.listener is None or event.get("event") == "remote":
            return
        if event.get("entriesUnchanged") and event.get("chat") in self.sessions:
            service = self.sessions[event["chat"]]
            event = {k: v for k, v in event.items() if k != "entriesUnchanged"}
            event["entries"] = copy.deepcopy(service.chat["entries"])
        # A refresh runs on the serial owner and updates the bridge views before
        # sending their snapshots. Other producer threads still queue normally.
        if self._remote_refresh_thread == threading.get_ident():
            self.remote.publish(event)
            return
        # One scheduled callback covers the whole bounded batch. Never take a
        # network lock while a producer holds a chat/output lock.
        with self._remote_delivery_lock:
            if self._remote_refresh_thread is not None:
                # The snapshot may already include this producer's update.
                # Refresh again instead of replaying an older entry over it.
                self._remote_events.clear()
                self._remote_resync = True
            elif not self._remote_resync:
                if len(self._remote_events) >= MAX_REMOTE_EVENTS:
                    self._remote_events.clear()
                    self._remote_resync = True
                else:
                    self._remote_events.append(copy.deepcopy(event))
            if self._remote_scheduled:
                return
            self._remote_scheduled = True
            generation = self._remote_generation
        self._schedule_remote_delivery(generation)

    def _cancel_remote_delivery(self):
        with self._remote_delivery_lock:
            self._remote_generation += 1
            self._remote_events.clear()
            self._remote_resync = self._remote_scheduled = False
            retry, self._remote_retry = self._remote_retry, None
        if retry is not None:
            retry.cancel()

    def _schedule_remote_delivery(self, generation, *, delay=0):
        with self._remote_delivery_lock:
            if generation != self._remote_generation or not self._remote_scheduled:
                return
            if self.closing or self.remote is None or self.remote.listener is None:
                return
            if delay:
                retry = threading.Timer(delay, lambda: self._schedule_remote_delivery(generation))
                retry.daemon = True
                self._remote_retry = retry
                retry.start()
                return
        callback = lambda: self._deliver_remote_events(generation)
        if self.dispatch_event is not None and self.dispatch_event(callback):
            return
        with self._remote_delivery_lock:
            if generation != self._remote_generation:
                return
            self._remote_events.clear()
            self._remote_resync = True
        # A busy queue can become idle without another token arriving. Retry
        # independently until delivery resumes or explicit stop cancels the lease.
        self._schedule_remote_delivery(generation, delay=.1)

    def _deliver_remote_events(self, generation):
        with self._remote_delivery_lock:
            if generation != self._remote_generation:
                return
            events, self._remote_events = self._remote_events, []
            resync, self._remote_resync = self._remote_resync, False
        failed = False
        try:
            if self.closing or self.remote is None or self.remote.listener is None:
                return
            if resync:
                self.remote.resync(self._refresh_remote_state)
                self.publish_remote()
            else:
                for event in events:
                    self.remote.publish(event)
        except Exception as exc:
            failed = True
            with self._remote_delivery_lock:
                self._remote_events.clear()
                self._remote_resync = True
            self.publish_remote("Remote updates are catching up; retrying automatically: " + str(exc)[:300])
        finally:
            with self._remote_delivery_lock:
                pending = bool(self._remote_events or self._remote_resync)
                if not pending:
                    self._remote_scheduled = False
            if pending:
                self._schedule_remote_delivery(generation, delay=.25 if failed else 0)

    def _refresh_remote_state(self):
        with self._remote_delivery_lock:
            self._remote_refresh_thread = threading.get_ident()
            self._remote_events.clear()
        try:
            self._last_summaries = None
            self.board.reset()
            self.publish_summaries()
            self.publish_workspaces()
            self.capabilities.publish()
            for client, chat in self.remote.selections.items():
                if chat not in self.headers:
                    self.subscriptions.pop(client, None)
                    continue
                self.handle({"command": "subscribe", "client": client, "chats": [chat]})
                service = self.sessions[chat]
                with service._mutex:
                    self.emit({"event": "approval", "chat": chat, "approval": copy.deepcopy(service.approval)})
                self.publish_processes(chat)
                service._last_remote_activity = None
                self.publish_remote_activity(service)
        finally:
            with self._remote_delivery_lock:
                self._remote_refresh_thread = None

    def publish_remote(self, notice=""):
        status = self.remote.status() if self.remote is not None else {"listening": False, "connected": False}
        if status.get("listening"):
            status["bootstrap"] = self.remote.bootstrap()
        self._emit({"event": "remote", "status": status, "notice": notice})

    def remote_command(self, command):
        action = command.get("command")
        if action not in {"remote_status", "remote_start", "remote_stop", "remote_confirm", "remote_revoke"}: return False
        if action == "remote_start":
            if self.dispatch is None or self.dispatch_event is None: raise ValueError("Remote access needs the serial Chat worker")
            if self.remote is None:
                from chat_remote import RemoteServer
                self.remote = RemoteServer(self.handle, self.store.root / "remote.json", dispatch=self.dispatch, detach=self.detach_client)
            # Every address to listen on. Mac apps from before remote access
            # could listen on several send one, as `host`.
            hosts = command["hosts"] if "hosts" in command else [command.get("host")]
            self.remote.start(hosts, port=command.get("port", 8765))
            self._cancel_remote_delivery()
            self._last_summaries = None
            self.board.reset()
            self.publish_summaries()
        elif action == "remote_stop" and self.remote is not None:
            self._cancel_remote_delivery()
            self.remote.stop()
            self.subscriptions.pop("remote", None)
        elif action == "remote_confirm":
            if self.remote is None: raise ValueError("No device is pairing")
            allow = command.get("allow")
            if type(allow) is not bool: raise ValueError("Pairing decision must be yes or no")
            self.remote.confirm_pairing(command.get("identity"), command.get("code"), allow)
        elif action == "remote_revoke":
            if self.remote is None: raise ValueError("No paired devices")
            self.remote.revoke(command.get("identity"))
        self.publish_remote()
        return True

    def transport(self):
        return SessionTransport(self, self.client_factory())

    def wake_waiters(self):
        self._requests.wake()
        with self._metadata: writers = list(self._writers.values())
        for writer in writers: writer.wake()

    def runner(self, workspace, *, cancel_event, roots=()):
        return WorkspaceRunner(self, workspace, cancel_event, roots)

    def publish_workspaces(self):
        event = {"event": "catalogue", "models": self.models, **self.workspaces.catalogue()}
        with self._output: self.emit(event)

    def workspace_keys(self, workspace, folders=(), *, project=None):
        with self.workspaces._lock:
            roots = [Path(root).resolve() for root in [workspace, *folders, *self.workspaces.secondaries(workspace, project)]]
            known = [*self.workspaces.folders, *(root for values in self.workspaces.projects.values() for root in values)]
            known.extend(folder for row in self.workspaces.named_projects.values() for folder in row["folders"])
        # Nested folders overlap even outside Git. Include their registered
        # identities so a primary and an attached subfolder share writer gates.
        overlapping = [root for root in known if any(Path(root).is_relative_to(candidate) or candidate.is_relative_to(Path(root)) for candidate in roots)]
        return {self.workspace_key(root) for root in [*roots, *overlapping]}

    @staticmethod
    def workspace_key(workspace):
        path = Path(workspace).resolve()
        try:
            result = subprocess.run(["git", "-C", str(path), "rev-parse", "--show-toplevel"],
                                    capture_output=True, text=True, timeout=3)
            if result.returncode == 0: path = Path(result.stdout.strip()).resolve()
            info = path.stat()
            return (info.st_dev, info.st_ino)
        except (OSError, subprocess.TimeoutExpired):
            return str(path)

    def active(self, service):
        identifier = service.chat["id"] if service.chat else None
        side = self.sides.get(identifier)
        from chat_agents import background_running
        return service.busy or service._branch_working or bool(side and side.busy) or background_running(service)

    def record(self, chat):
        # Headers contain no transcript, image payload, or provider reasoning.
        with self._metadata:
            self.headers[chat["id"]] = chat_header(chat)
        self.board.record(chat)

    def publish_summaries(self):
        summaries = self.session_store.headers()
        choices = {}
        for item in self.models:
            choices.setdefault((item.get("route"), item.get("account")), item)
        paths = {}
        for row in summaries:
            workspace = row["workspace"]
            if isinstance(workspace, str):
                if workspace not in paths:
                    paths[workspace] = self.workspaces.display_path(workspace)
                row["workspace"] = paths[workspace]
            service = self.sessions.get(row["id"])
            row["busy"] = bool(service and service.busy)
            row["active"] = bool(service and self.active(service))
            row["pendingApproval"] = bool(service and service.approval)
            pending = service.pending_solo_change() if service else None
            if pending:
                row["pendingChange"] = pending
            try:
                choice = choices.get((row.get("route"), row.get("account")))
            except TypeError:
                choice = None
            if choice:
                presentation = choice.get("presentation") or {}
                row["modelLabel"] = choice.get("label") or ""
                row["providerLabel"] = presentation.get("displayProvider") or choice.get("provider") or ""
                row["accent"] = presentation.get("accent") or ""
        with self._output:
            if summaries != self._last_summaries:
                self._last_summaries = summaries
                self.emit({"event": "chats", "chats": summaries})
        # The board's own event, diffed the same way; `chats` rows are unchanged.
        self.board.publish()

    def publish_processes(self, chat, notice=None):
        service = self.sessions.get(chat)
        if service is not None: service.team_wake.set()
        # Output tails go only to the chat on screen; others get the rows.
        with self._output:
            remote_selected = self.remote is not None and chat in self.remote.selections.values()
            event = {"event": "processes", "chat": chat, "processes": self.processes.snapshot(chat, output=chat == self.view_id or remote_selected)}
            if notice: event["notice"] = notice
            self.emit(event)

    def state(self, service):
        started = service.turn_started_at
        busy = started is not None
        status = "Needs approval" if service.approval else getattr(service, "display_status", "Thinking…") if busy else {
            "error": "Request failed", "stopped": "Stopped", "interrupted": "Interrupted"}.get(service.chat.get("status"), "Ready")
        return {"busy": busy, "interrupting": busy and service.cancel.is_set(), "status": status,
                "turnStartedAt": started, "approval": copy.deepcopy(service.approval), "usage": service.chat.get("usage")}

    def publish_remote_configuration(self, service):
        chat = service.chat
        if chat:
            pending = service.pending_solo_change()
            self.emit({"event": "remote_configuration", "chat": chat["id"],
                       "choice": chat["route"] + "|" + chat.get("account", ""),
                       "effort": chat.get("effort", ""), "speed": chat.get("speed", ""),
                       "approvalMode": chat.get("approvalMode", "manual"),
                       "workspace": self.workspaces.display_path(chat["workspace"]), "busy": self.active(service),
                       "runBusy": service.busy, "interrupting": self.state(service)["interrupting"],
                       "status": self.state(service)["status"], "usage": chat.get("usage"),
                       **({"pendingChange": pending} if pending else {})})

    def publish_remote_activity(self, service):
        if not self.remote or (service.chat or {}).get("id") not in self.remote.selections.values(): return
        from chat_remote_actions import activity
        state = self.state(service)
        event = {"event": "remote_activity", "chat": service.chat["id"], "busy": state["busy"],
                 "interrupting": state["interrupting"], "status": state["status"],
                 "turnStartedAt": state["turnStartedAt"], "rows": activity(service)}
        # Streaming token deltas seldom change the activity label. Do not copy
        # the same status frame for each token; still publish every real change.
        if getattr(service, "_last_remote_activity", None) != event:
            service._last_remote_activity = event
            self.emit(event)

    def session_event(self, service, event):
        kind = event.get("event")
        if kind in {"state", "branch_state", "catalogue"}:
            # A turn ending, an update landing, a branch operation finishing or
            # the model list arriving can each clear a scheduled message's wait.
            self.scheduler.wake()
            self.board.wake(service, kind)
        if kind in {"state", "team", "team_tasks"} and chat_schedule.conditional(service.chat):
            # A turn ending, a member stopping or a task changing status can be
            # what a scheduled message waits on.
            self.scheduler.watch(service.chat["id"])
        if kind == "ready" and self._initializing: return
        if kind == "state" and event.get("status") is not None: service.display_status = event["status"]
        if kind == "catalogue":
            self.models = event["models"]
            for current in list(self.sessions.values()): current.models = self.models
            with self._output: self.emit(event)
            return
        if kind == "chats":
            if self._replacing is not None or self._creating is service: return
            self.publish_summaries()
            if service.chat and self.remote is not None and service.chat["id"] in self.remote.selections.values():
                self.publish_remote_configuration(service)
            return
        identifier = event.get("chat") or (service.chat["id"] if service.chat else None)
        with self._output:
            if kind == "selected":
                identifier = event.get("id")
                if ((self._initializing and self.view_id is None) or self._creating is service
                        or self._replacing is not None and self._replacing == (service, self.view_id)):
                    self.view_id = identifier
                if identifier != self.view_id and identifier not in self.watched_chats(): return
                event = {**event, "chat": identifier, **(self.state(service) if service.chat else {})}
                if identifier != self.view_id: event = {**event, "event": "snapshot"}
            elif identifier is not None:
                if kind in {"entry", "delta"} and service.chat:
                    service.chat["_transcriptToken"] = uuid.uuid4().hex
                event = {**event, "chat": identifier}
                if kind == "state":
                    event["turnStartedAt"] = service.turn_started_at if event.get("busy") else None
                if identifier != self.view_id and identifier not in self.watched_chats():
                    if kind in {"delta", "agent_delta", "side_delta"}: return
                    if kind == "entry" and event.get("entry", {}).get("kind") != "user": return
                    if kind == "agents":
                        event = {**event, "agents": [{**agent, "entries": []} for agent in event["agents"]]}
                    if kind == "side" and event.get("side"):
                        event = {**event, "side": {**event["side"], "entries": []}}
            self.emit(event)
            if kind in {"selected", "snapshot", "state"} and service.chat:
                self.publish_remote_configuration(service)
            if kind in {"selected", "snapshot", "state", "team", "entry", "delta"} and service.chat:
                previous = getattr(service, "_last_remote_activity", None) or {}
                # Once a reply has started streaming, later tokens cannot
                # change its activity wording. Avoid rescanning saved history
                # on every token, especially while a peer has no new row yet.
                same_reply = kind == "delta" and any(
                    row.get("entryID") == event.get("id") and row.get("streaming")
                    for row in previous.get("rows", []))
                if not same_reply: self.publish_remote_activity(service)
        if kind in {"state", "approval", "branch_state", "side", "agents"}: self.publish_summaries()
        if kind in {"todos", "team_tasks"} and service.chat: self.board.task_event(service.chat, kind)

    def new_session(self, chat=None):
        holder = {}
        service = ChatService(self.session_store, self.transport(), lambda event: self.session_event(holder["service"], event),
                              runner=self.runner, workspaces=self.workspaces, child_factory=self.transport)
        holder["service"] = service
        service.chat, service.models, service.preferences, service.sides = chat, self.models, self.preferences, self.sides
        service.process_registry = self.processes
        service.capabilities = self.capabilities
        service.peers = self.peers
        return service

    def initialize(self):
        self._initializing = True
        try:
            service = self.new_session()
            # Publishes the selected transcript; repeating it here cost the
            # window another full decode before ready.
            service.initialize()
            self.models = service.models
            if service.chat:
                self.sessions[service.chat["id"]] = service
                self.view_id = service.chat["id"]
                chat_schedule.publish(service)
            self.publish_summaries()
        finally:
            self._initializing = False
        with self._output: self.emit({"event": "ready"})
        self.capabilities.publish()
        if self.peers.notice:
            self.emit({"event": "notice", "message": self.peers.notice})
        # Messages that fell due while no Host ran go first, in due order.
        self.scheduler.start()
        # Board tasks given before a restart and not yet posted.
        self.board.wake()

    def welcome(self):
        """Republish current state for a newly attached client; nothing changes.

The persistent Host calls this on the serial owner after a UI attaches. It is
the same publication `initialize` and `select` perform, ending with `ready`.
"""
        self.publish_workspaces()
        with self._output: self._last_summaries = None
        self.board.reset()
        self.publish_summaries()
        service = self.sessions.get(self.view_id)
        if service is None and self.view_id in self.headers:
            try: service = self.session(self.view_id)
            except (OSError, ValueError, KeyError, TypeError): service = None
        if service is not None:
            with service._mutex:
                service.publish(page_limit=self._page_limit({}))
                chat_schedule.publish(service)
        else:
            with self._output: self.emit({"event": "selected", "id": None, "entries": [], "usage": None})
        self.capabilities.publish()
        self.publish_remote()
        if self.peers.notice:
            self.emit({"event": "notice", "message": self.peers.notice})
        with self._output: self.emit({"event": "ready"})

    def detach_client(self, client):
        """A disconnected client stops watching. Its chats keep running."""
        if client in self.subscriptions:
            self.subscriptions = {key: value for key, value in self.subscriptions.items() if key != client}
        self.prune()

    @staticmethod
    def _page_limit(command):
        raw = command.get("pageLimit")
        if type(raw) is int and 1 <= raw <= 5000:
            return raw
        from chat_runtime import default_page_limit
        return default_page_limit()

    def session(self, identifier):
        if identifier not in self.sessions:
            service = self.new_session()
            service.chat = service.recover_chat(self.store.load(identifier))
            self.sessions[identifier] = service
        return self.sessions[identifier]

    def _change_project(self, command):
        identifier = command.get("project")
        with self.workspaces._lock:
            current = self.workspaces.check_project(identifier, command.get("expectedFolders"))
            named = identifier in self.workspaces.named_projects
        rows = self.session_store.headers()
        if named:
            linked = [row["id"] for row in rows if row.get("projectID") == identifier]
        else:
            linked = [row["id"] for row in rows if not row.get("projectID") and workspace_identity(row["workspace"]) == identifier]
        deleting = command["command"] == "delete_project"
        if deleting:
            expected = command.get("expectedChats")
            if (not isinstance(expected, list) or not all(isinstance(item, str) for item in expected)
                    or sorted(expected) != sorted(linked)):
                raise ValueError("The linked chats changed. Reopen the project before deleting it.")
        if any(self.active(self.sessions[key]) for key in linked if key in self.sessions):
            raise ValueError("Stop all active chats in this project before changing it.")
        if deleting:
            if any(not self.store.path(key).is_file() for key in linked):
                raise ValueError("A saved chat is unavailable. Reopen Chat before deleting this project.")
            try:
                self._delete_chats(linked)
                with self.workspaces._lock:
                    self.workspaces.forget_project(identifier)
            except (OSError, ValueError) as error:
                removed = sum(key not in self.headers for key in linked)
                raise ValueError(f"Project not removed. Deleted {removed} of {len(linked)} chats. "
                                 f"Reopen the project before retrying. {error}") from error
        else:
            with self.workspaces._lock:
                self.workspaces.update_project(identifier, command.get("name"), command.get("folders"), current, linked)
        self.publish_workspaces()
        self.emit({"event": "project_changed", "request": command.get("request"), "project": identifier})

    def _delete_chats(self, identifiers):
        from chat_agents import close_side
        try:
            for identifier in identifiers:
                service = self.sessions.get(identifier)
                if service:
                    close_side(service, owner=identifier)
                self.session_store.delete(identifier)
                self.sessions.pop(identifier, None)
                for watched in self.subscriptions.values(): watched.discard(identifier)
                self.processes.forget(identifier)
        finally:
            self.publish_summaries()
            if self.view_id in identifiers and self.view_id not in self.headers:
                self._select_after_delete()

    def _select_after_delete(self):
        rows = self.session_store.headers()
        self.view_id = None
        if rows:
            try:
                next_service = self.session(rows[0]["id"])
                with next_service._mutex:
                    with self._output: self.view_id = rows[0]["id"]
                    next_service.publish()
                    chat_schedule.publish(next_service)
                return
            except (OSError, ValueError, KeyError, TypeError):
                self.emit({"event": "notice", "message": "Chat deleted. Choose another readable saved chat."})
        self.emit({"event": "selected", "id": None, "entries": [], "busy": False, "approval": None})

    def watched_chats(self):
        return set().union(*self.subscriptions.values()) if self.subscriptions else set()

    def prune(self, keep=None):
        # A chat whose scheduled message is waiting for its turn stays loaded,
        # so each retry is a check rather than another read of its transcript.
        for identifier, service in list(self.sessions.items()):
            if (identifier not in {self.view_id, keep} | self.watched_chats() and not self.active(service) and identifier not in self.sides
                    and not service._git_working and not (service.thread and service.thread.is_alive())
                    and not any(item.get("question", {}).get("status") == "pending" for item in service.chat["entries"])
                    and not chat_schedule.waiting(service.chat)):
                self.sessions.pop(identifier, None)

    def workspace_busy(self, workspace, *, excluding=None, branch_only=False, project=None):
        candidates = [service for identifier, service in list(self.sessions.items())
                      if identifier != excluding and service.chat and (service._branch_working if branch_only else self.active(service))]
        sides = [side for side in list(self.sides.values()) if side.busy] if not branch_only else []
        if not candidates and not sides:
            with self._metadata:
                if branch_only or not any(gate.active for gate in self._writers.values()): return False
        keys = self.workspace_keys(workspace, project=project)
        # An in-flight mutation may finish after detach. Keep its checkout
        # protected until execution releases the already-acquired writer gate.
        if not branch_only:
            with self._metadata:
                if any(self._writers.get(key) and self._writers[key].active for key in keys): return True
        for service in candidates:
            if self.workspace_keys(service.chat["workspace"], chat_tasks.folders(service.chat), project=service.chat.get("projectID")) & keys: return True
        for side in sides:
            owner = workspace_owner(side, side.chat)
            if self.workspace_keys(side.chat["workspace"], project=owner.get("projectID")) & keys: return True
        return False

    def reject(self, command, error):
        if isinstance(command, dict) and str(command.get("command", "")).startswith("remote_"):
            self.publish_remote(str(error))
            return
        if isinstance(command, dict) and command.get("command") == "select":
            with self._output:
                self.emit({"event": "selection_rejected", "id": command.get("id"),
                           "request": command.get("request"), "message": str(error)})
            return
        if isinstance(command, dict) and command.get("command") in {"plugins", "browser_enable", "plugin_configure", "plugin_enable", "plugin_start", "native_result"}:
            self.capabilities.notice = str(error)
            self.capabilities.publish()
            return
        command = command if isinstance(command, dict) else {}
        action = command.get("command")
        if action in {"create_project", "update_project", "delete_project"}:
            event = "project_created" if action == "create_project" else "project_changed"
            self.emit({"event": event, "request": command.get("request"), "notice": str(error)})
            return
        if action in chat_tasks.COMMANDS:
            # The sheet that sent it shows the refusal; nothing changed.
            request = command.get("request")
            valid = isinstance(request, str) and 1 <= len(request) <= 128
            self.board.publish(request=request if valid else None, notice=str(error), force=True)
            return
        identifier = command.get("chat") or (command.get("id") if action != "approve" else self.view_id)
        service = self.sessions.get(identifier)
        if action in chat_schedule.COMMANDS or action == "schedule_list":
            # The bank answers for itself: the composer keeps its draft, and a
            # loaded chat's list is resent so the client shows what is true.
            if service is not None and service.chat:
                chat_schedule.publish(service, request=command.get("request"), notice=str(error))
            else:
                self.emit({"event": "scheduled", "chat": identifier, "request": command.get("request"), "notice": str(error)})
            return
        if action in {"processes", "stop_process", "clear_processes"}:
            # The tab's own notice: a chat error would reset the composer.
            if identifier is not None: self.publish_processes(identifier, str(error))
            return
        if action in {"configure_team", "team_resume", "team_member_stop", "team_member_start"}:
            if service:
                import chat_team
                chat_team.publish(service, request=command.get("request"), notice=str(error))
            else:
                self.emit({"event": "team", "chat": identifier, "request": command.get("request"), "team": None, "notice": str(error)})
            return
        if action in {"blackboard", "blackboard_post", "blackboard_remove", "blackboard_attach", "blackboard_detach"}:
            # The pane's own notice; the board itself is unchanged.
            if identifier is not None:
                self.emit({"event": "blackboard", "chat": identifier, "request": command.get("request"), "notice": str(error)})
            return
        if action in {"open_side", "side_send", "side_model", "side_stop", "close_side"}:
            from chat_agents import visible
            side = self.sides.get(identifier)
            snapshot = visible(side.chat) | {"busy": side.busy, "interrupting": side.busy and side.cancel.is_set(), "notice": str(error)} if side else None
            request = command.get("request") if action == "open_side" else side.side_request if side else command.get("request")
            self.emit({"event": "side", "chat": identifier, "request": request,
                       "sideID": command.get("side"), "side": snapshot, "notice": str(error)})
            return
        kind = "rejected" if action in {"send", "steer"} else "notice" if service and self.active(service) else "error"
        event = {"event": kind, "message": str(error), "busy": bool(service and service.busy),
                 "interrupting": bool(service and service.busy and service.cancel.is_set())}
        if identifier is not None and action not in {"select", "create", "refresh"}: event["chat"] = identifier
        with self._output: self.emit(event)

    def handle(self, command, *, scheduled=None, tasks=None):
        """Run one command. `scheduled` is the due time of a message the
        scheduler is delivering, and `tasks` the board tasks a message the
        Tasks board's feeder posts carries; no wire command can carry either."""
        command.pop("commandId", None)
        action = command.get("command")
        if "_scheduled" in command:
            raise ValueError("Only Chat's scheduler can deliver a scheduled message.")
        if "_tasks" in command:
            raise ValueError("Only the Tasks board can post board tasks.")
        if action in {"shutdown", "stop_all"}:
            if action == "shutdown": self.shutdown()
            else: self.stop_all()
            return
        if self.closing: raise ValueError("Chat is closing.")
        if action in chat_tasks.COMMANDS:
            # The board never touches a running turn; it never limits a typed send.
            return self.board.handle(command)
        if action == "search_transcripts":
            query, request = command.get("query"), command.get("request")
            if not isinstance(query, str) or len(query) > 256 or not isinstance(request, str) or not request or len(request) > 128:
                raise ValueError("Provide a search query and request ID.")
            self._search_generation += 1
            generation = self._search_generation
            if not query.strip(): return
            needle = query.strip().casefold()
            headers = self.session_store.headers()
            def search():
                results = []
                for header in headers:
                    if self.closing or generation != self._search_generation: return
                    identifier = header["id"]
                    service = self.sessions.get(identifier)
                    try:
                        if service is not None:
                            with service._mutex:
                                entries = [{key: row.get(key) for key in ("id", "text", "summary", "detail", "memberName")}
                                           for row in service.chat["entries"] if isinstance(row, dict)]
                        else:
                            entries = self.store.load(identifier)["entries"]
                    except (OSError, ValueError, KeyError):
                        continue
                    if needle in (header.get("title") or "").casefold():
                        results.append({"chat": identifier, "entry": "", "title": header.get("title") or "Untitled", "excerpt": "Title match"})
                        if len(results) >= 200: break
                    for entry in entries:
                        for field in ("text", "summary", "detail", "memberName"):
                            value = entry.get(field)
                            if not isinstance(value, str): continue
                            index = value.casefold().find(needle)
                            if index >= 0:
                                excerpt = " ".join(value[max(0, index - 50):index + len(query) + 120].split())
                                results.append({"chat": identifier, "entry": entry.get("id", ""), "title": header.get("title") or "Untitled", "excerpt": excerpt})
                                break
                        if len(results) >= 200: break
                    if len(results) >= 200: break
                with self._output:
                    if generation == self._search_generation:
                        self.emit({"event": "transcript_search", "request": request, "results": results, "limited": len(results) >= 200})
            threading.Thread(target=search, name="transcript-search", daemon=True).start()
            return
        if self.remote_command(command): return
        if self.capabilities.handle(command): return
        from chat_remote_actions import handle as remote_action
        handled, result = remote_action(self, command)
        if handled: return result
        if action == "subscribe":
            client, identifiers = command.get("client", "desktop"), command.get("chats")
            known = command.get("known", [])
            page_limit = self._page_limit(command)
            if (not isinstance(client, str) or not client or len(client) > 128 or
                    not isinstance(identifiers, list) or len(identifiers) > 256 or
                    any(not isinstance(item, str) or item not in self.headers for item in identifiers) or
                    not isinstance(known, list) or len(known) > 256 or any(not isinstance(item, str) for item in known)):
                raise ValueError("Invalid chat subscription.")
            watched = set(identifiers)
            skip = set(known) & watched
            self.subscriptions[client] = watched
            for identifier in sorted(skip):
                self.session(identifier)
            for identifier in sorted(watched - skip):
                service = self.session(identifier)
                with service._mutex:
                    token = service.chat.get("_transcriptToken") or service.chat.setdefault("_transcriptToken", uuid.uuid4().hex)
                    from chat_runtime import slice_entries_tail
                    sliced, has_earlier, total = slice_entries_tail(service.chat["entries"], page_limit)
                    payload = {"event": "snapshot", "chat": identifier, "id": identifier,
                               "entries": copy.deepcopy(sliced), "transcriptToken": token,
                               "usage": service.chat.get("usage"),
                               **self.state(service)}
                    if page_limit is not None:
                        payload["hasEarlier"] = has_earlier
                        payload["totalEntries"] = total
                    with self._output:
                        self.emit(payload)
                    # The snapshot is this chat's only transcript copy; its
                    # helper, Side Chat and Team state follow for the inspector,
                    # and its scheduled messages, even none, replace any older list.
                    service.publish_inspector()
                    chat_schedule.publish(service)
                    self.publish_remote_configuration(service)
            self.prune()
            return
        if action == "history_page":
            identifier = command.get("chat") or command.get("id")
            if not isinstance(identifier, str) or identifier not in self.headers:
                raise ValueError("Choose an existing chat.")
            before = command.get("before")
            if before is not None and not isinstance(before, str):
                raise ValueError("Invalid history cursor.")
            target = command.get("target")
            if target is not None and not isinstance(target, str):
                raise ValueError("Invalid history target.")
            load_all = command.get("all") is True
            raw_limit = command.get("limit", 250)
            limit = raw_limit if (type(raw_limit) is int and 1 <= raw_limit <= 2000) else 250
            service = self.session(identifier)
            with service._mutex:
                entries = service.chat["entries"]
                total = len(entries)
                if before is None:
                    end = total
                else:
                    end = next((i for i, row in enumerate(entries) if row.get("id") == before), None)
                if end is None:
                    page, has_earlier = [], False
                else:
                    if load_all:
                        start = 0
                    elif target:
                        found = next((i for i in range(end) if entries[i].get("id") == target), None)
                        start = max(0, found - 25) if found is not None else max(0, end - limit)
                    else:
                        start = max(0, end - limit)
                    page = copy.deepcopy(entries[start:end])
                    has_earlier = start > 0
            payload = {"event": "history_page", "chat": identifier, "before": before,
                       "entries": page, "hasEarlier": has_earlier, "totalEntries": total}
            if target:
                payload["target"] = target
            with self._output:
                self.emit(payload)
            return
        if action in {"remote_inspect", "remote_browser"}:
            identifier = command.get("chat")
            if identifier not in self.headers: raise ValueError("Choose an existing chat.")
            service = self.session(identifier)
            if action == "remote_inspect":
                self.publish_workspaces()
                self.capabilities.publish()
                service.publish_inspector()
                service.handle({"command": "blackboard", "id": identifier})
                # Empty panels must clear a previous chat's cached state too.
                if not service.chat.get("team"): self.emit({"event": "team", "chat": identifier, "team": None})
                if not service.side: self.emit({"event": "side", "chat": identifier, "side": None})
                if not service.chat.get("todos"): self.emit({"event": "todos", "chat": identifier, "todos": None})
                chat_schedule.publish(service)
                self.publish_remote_configuration(service)
                self.publish_processes(identifier)
                service._last_remote_activity = None
                self.publish_remote_activity(service)
                from chat_remote_actions import publish_turn_changes
                publish_turn_changes(self, service)
                return
            tool, arguments = command.get("tool"), command.get("arguments", {})
            # Older companions use browser_open as their Go button. Preserve
            # that behaviour for a single tab; multi-tab actions still fail
            # closed if the old client cannot name its intended tab.
            if tool == "browser_open" and "new_tab" not in arguments and "tab_id" not in arguments:
                arguments = {**arguments, "new_tab": False}
            preview = tool == "browser_remote_preview"
            # Phone actions are direct human controls, not a model service's
            # implicit tab binding. Check the capability and validate the
            # exact arguments that will be sent to the native surface.
            self.capabilities.describe(service, "browser_list", {})
            from chat_browser import describe as describe_browser
            if preview:
                if set(arguments) - {"tab_id"}: raise ValueError("Preview only accepts a tab ID.")
                describe_browser("browser_screenshot", arguments)
            else: describe_browser(tool, arguments)
            browser_generation = self.capabilities.native.generation()
            pending = self._remote_browser_pending
            with self._remote_browser_lock:
                if identifier in pending: raise ValueError("Wait for this browser action to finish.")
                pending.add(identifier)
            def browse():
                output, image = None, None
                try:
                    # These are direct human controls, independent of a model's
                    # Stop token. Still use the same validated native surface
                    # and revocation generation as agent browser actions.
                    result = self.capabilities.native.call(identifier, tool, arguments, None, generation=browser_generation)
                    details, text = {}, []
                    for block in result.get("content", []):
                        if preview and block.get("type") == "image":
                            image = (block.get("source") or {}).get("data")
                        if block.get("type") != "text": continue
                        value = block.get("text", "")
                        try:
                            parsed = json.loads(value)
                            if isinstance(parsed, dict): details.update(parsed)
                            else: text.append(value)
                        except (ValueError, TypeError): text.append(value)
                    output = {"event": "remote_browser", "chat": identifier, "request": command.get("request"),
                              "tool": tool, "summary": result.get("summary", ""), "text": "\n".join(text),
                              "details": details, "isError": bool(result.get("is_error"))}
                except Exception as exc:
                    output = {"event": "remote_browser", "chat": identifier, "request": command.get("request"),
                              "tool": tool, "summary": "Browser unavailable", "text": str(exc), "isError": True}
                with self._remote_browser_lock:
                    try:
                        if image is not None:
                            self.emit({"event": "remote_browser_preview", "chat": identifier, "image": image,
                                       "request": command.get("request"),
                                       "tab_id": (details.get("tab_id") or arguments.get("tab_id")) if arguments.get("tab_id") else None,
                                       "navigation_id": details.get("navigation_id")})
                        if output is not None: self.emit(output)
                    finally: pending.discard(identifier)
            threading.Thread(target=browse, name="remote-browser", daemon=True).start()
            return
        self.prune(keep=command.get("chat") or command.get("id"))
        if action == "preferences":
            if type(command.get("webSearch")) is not bool: raise ValueError("Web search must be enabled or disabled.")
            self.preferences["webSearch"] = command["webSearch"]
            return
        if action == "refresh":
            self.models = self.catalogue_transport.catalogue()
            for service in list(self.sessions.values()): service.models = self.models
            self.publish_workspaces()
            self.publish_summaries()
            self.scheduler.wake()
            self.board.wake(kind="catalogue")
            return
        if action == "create_project":
            project = self.workspaces.create_project(command.get("name"), command.get("folders"))
            self.publish_workspaces()
            self.emit({"event": "project_created", "request": command.get("request"), "project": project})
            return
        if action in {"update_project", "delete_project"}:
            return self._change_project(command)
        if action in {"register_environment", "forget_environment"}:
            with self.workspaces._lock:
                if action == "register_environment":
                    self.workspaces.register_environment(command.get("kind"), command.get("name"), command.get("root"))
                else:
                    self.workspaces.forget_environment(command.get("root"))
            self.publish_workspaces()
            if action == "register_environment" and command.get("select") is True:
                self.handle({"command": "configure", "workspace": command["root"], "chat": command.get("chat")})
            return
        if action in {"attach_workspace", "detach_workspace"}:
            identifier = command.get("chat") or command.get("id") or self.view_id
            workspace = command.get("workspace")
            if not workspace:
                if identifier is None: raise ValueError("Choose a workspace.")
                workspace = self.session(identifier).chat["workspace"]
            if action == "attach_workspace": self.workspaces.attach(workspace, command["folder"])
            else: self.workspaces.detach(workspace, command["folder"])
            self.publish_workspaces()
            return
        if action == "select":
            identifier = command["id"]
            known_transcript = command.get("knownTranscript")
            page_limit = self._page_limit(command)
            service = self.session(identifier)
            with service._mutex:
                with self._output: self.view_id = identifier
                service.publish(known_transcript=known_transcript if isinstance(known_transcript, str) else None,
                                page_limit=page_limit)
                chat_schedule.publish(service)
            if not service.chat.get("projectID"):
                self.workspaces.remember(service.chat["workspace"], require_available=False)
            self.prune()
            return
        if action == "create" or action == "configure" and not (command.get("chat") or command.get("id") or self.view_id):
            service = self.new_session()
            self._creating = service
            try:
                current = self.headers.get(self.view_id, {})
                workspace = (command.get("workspace") or current.get("projectID") or current.get("workspace")
                             or (self.workspaces.folders[0] if self.workspaces.folders else str(Path.home())))
                # Cmd+Return starts the next thread with the sent thread's setup:
                # model, reasoning, speed, approval mode and, when on, its Team.
                service.create(command.get("choice") or self.models[0]["id"], workspace,
                               effort=command.get("effort", ""), approval_mode=command.get("approvalMode", "manual"),
                               speed=command.get("speed", ""))
                team = command.get("team")
                if isinstance(team, dict) and team.get("enabled") is True and isinstance(team.get("members"), list):
                    try:
                        from chat_team import configure as configure_team
                        configure_team(service, {"command": "configure_team", "enabled": True, "members": [
                            {key: member[key] for key in ("choice", "name", "effort", "speed", "responsibility") if key in member}
                            for member in team["members"]], **({"execution": team["execution"]} if "execution" in team else {})})
                    except ValueError as error:
                        self.emit({"event": "notice", "message": "The new chat started without its Team: " + str(error)})
                self.sessions[service.chat["id"]] = service
                self.publish_summaries()
            finally: self._creating = None
            self.prune()
            return
        identifier = command.get("chat") or (command.get("id") if action != "approve" else None) or self.view_id
        if identifier is None: raise ValueError("Choose a chat.")
        if command.get("chat") and action != "approve" and command.get("id", identifier) != identifier:
            raise ValueError("This command names two different chats.")
        if action in {"processes", "stop_process", "clear_processes"}:
            # Polled by the inspector: never loads or wakes a saved chat.
            notice = None
            if action == "stop_process": notice = self.processes.stop_by_user(identifier, command.get("process"))
            elif action == "clear_processes": self.processes.clear(identifier)
            self.publish_processes(identifier, notice)
            return
        if action == "delete":
            service = self.sessions.get(identifier)
            if service and self.active(service): raise ValueError("Stop this chat and its Side Chat before changing it.")
            return self._delete_chats([identifier])
        service = self.session(identifier)
        if action == "schedule_list":
            chat_schedule.publish(service, request=command.get("request"))
            return
        if action in chat_schedule.COMMANDS:
            # Banking never waits for, or touches, the running turn.
            return chat_schedule.handle(self, service, command)
        if action == "team_task_user":
            import chat_todos
            with service._mutex:
                previous = copy.deepcopy(service.chat.get("teamTasks"))
                try:
                    chat_todos.user_task(service.chat, command)
                    service.save()
                except Exception as exc:
                    if previous is None: service.chat.pop("teamTasks", None)
                    else: service.chat["teamTasks"] = previous
                    if not isinstance(exc, ValueError): raise
                    chat_todos.publish_tasks(service, str(exc))
                else:
                    chat_todos.publish_tasks(service)
            return
        if action in {"send", "retry"} and service.busy:
            raise ValueError("This chat is already running. Send your message as an update to this turn.")
        if action in {"send", "retry", "steer", "team_resume", "team_member_start", "answer_question"} and not service.busy:
            if sum(current.busy for current in list(self.sessions.values())) >= self.max_active:
                raise ValueError(f"{self.max_active} chats are already running. Send this draft after a chat finishes.")
        if action in {"send", "retry", "steer", "team_resume", "team_member_start", "side_send", "open_side"}:
            if self.workspace_busy(service.chat["workspace"], branch_only=True, project=service.chat.get("projectID")):
                raise ValueError("Wait for this checkout's branch operation to finish.")
        if action == "branch_action" and self.workspace_busy(service.chat["workspace"], excluding=identifier):
            self.emit({"event": "branch_state", "chat": identifier, "request": command.get("request"), "busy": False,
                       "notice": "Stop the other chats using this checkout before changing branches or worktrees."})
            return
        if action in {"delete", "rename", "configure", "configure_team"} and self.active(service) and not (
                action == "configure_team" and live_team_edit(service)
                or action == "configure" and live_configure_allowed(service, command)):
            raise ValueError("Stop this chat and its Side Chat before changing it.")
        if action == "rename":
            title = command.get("title")
            if not isinstance(title, str) or not title.strip() or len(title) > 120: raise ValueError("Use a chat title of at most 120 characters.")
            with service._mutex:
                service.chat["title"] = title.strip()
                service.save()
            self.publish_summaries()
            return
        old_id = service.chat["id"]
        if action == "configure_team" and command.get("_remoteControl") is True and isinstance(command.get("members"), list):
            # Compatibility with companion build 2/3's 240-character roster
            # preview: an unchanged preview is not an edit to the saved role.
            existing = {m["id"]: m for m in (service.chat.get("team") or {}).get("members", [])}
            restored = []
            for item in command["members"]:
                item = dict(item)
                prior = existing.get(item.get("id"))
                if prior and len(prior.get("responsibility", "")) > 240 and item.get("responsibility") == prior["responsibility"][:240]:
                    item["responsibility"] = prior["responsibility"]
                restored.append(item)
            command = {**command, "members": restored}
        if action in {"send", "retry", "team_resume"}: service.display_status = "Connecting…"
        if action == "stop": service.display_status = "Stopping…"
        self._replacing = (service, old_id) if action == "configure" and not service.busy else None
        try:
            service.handle({**command, **({"id": identifier} if action != "approve" else {}),
                            **({"_scheduled": scheduled} if scheduled is not None else {}),
                            **({"_tasks": list(tasks)} if tasks is not None else {})})
            if service.chat["id"] != old_id:
                self.sessions.pop(old_id, None)
                self.sessions[service.chat["id"]] = service
                if self.remote is not None and old_id in self.remote.selections.values():
                    replacement = service.chat["id"]
                    for client, selected in self.remote.replace_chat(old_id, replacement).items():
                        self.subscriptions[client] = {selected}
                    self.publish_remote_configuration(service)
                    service.publish()
            elif action == "configure":
                self.publish_remote_configuration(service)
            self.publish_summaries()
        finally: self._replacing = None

    def all_services(self):
        services = list(self.sessions.values()) + list(self.sides.values())
        for parent in list(services):
            with parent._mutex:
                if parent.child: services.append(parent.child)
                services.extend(parent.lanes)
                services.extend(parent.team_children.values())
        return list({id(service): service for service in services}.values())

    def stop_all(self):
        for service in self.all_services(): service.handle({"command": "stop"})

    def shutdown(self, timeout=10):
        if self.closing: return
        self.closing = True
        # Banked messages stay saved; the next Host delivers what fell due meanwhile.
        self.scheduler.stop()
        try:
            self.wake_waiters()
            services = self.all_services()
            for service in services: service.closing = True
            for service in services: service.handle({"command": "stop"})
            from chat_agents import close_all_sides
            for service in list(self.sessions.values()): close_all_sides(service)
        finally:
            # A closed UI pipe can fail the events above; processes still end,
            # because a later shutdown call returns early.
            self.processes.shutdown()
            self.capabilities.close()
            self._cancel_remote_delivery()
            if self.remote is not None: self.remote.stop()
            if hasattr(self, "remote_files"): self.remote_files.close()
        deadline = time.monotonic() + timeout
        for service in services:
            for thread in (service.thread, service.branch_thread):
                if thread and thread is not threading.current_thread():
                    thread.join(max(0, deadline - time.monotonic()))
        self.peers.close()
