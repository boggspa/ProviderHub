"""Small local Messages tools. The caller must approve patch/shell before execute.

File tools reject symlinks and anchor opens to directory descriptors. Shell is
ordinary local execution, NOT a sandbox; its exact command requires approval.
Background shells (chat_processes.py) keep running after the call returns.
"""
from __future__ import annotations

import base64
import contextlib
import fnmatch
import difflib
import hashlib
import json
import math
import os
from pathlib import Path
import re
import selectors
import shlex
import signal
import stat
import subprocess
import sys
import threading
import time
import uuid

MAX_OUTPUT = 40_000
MAX_FILE = 2_000_000
MAX_SCAN = 5_000
CROP_KEYS = ("x", "y", "width", "height")
_SHELL_EXTRA_ENV = threading.local()


@contextlib.contextmanager
def shell_env_overrides(overrides):
    """Apply thread-local environment overrides to foreground _shell calls."""
    previous = getattr(_SHELL_EXTRA_ENV, "overrides", None)
    _SHELL_EXTRA_ENV.overrides = {**(previous or {}), **overrides}
    try:
        yield
    finally:
        _SHELL_EXTRA_ENV.overrides = previous
MACOS_PACKAGE_BIN_DIRS = ("/opt/homebrew/bin", "/usr/local/bin")
PATCH_BEGIN = "*** Begin Patch"
PATCH_END = "*** End Patch"
PATCH_HEADERS = ("Add", "Update", "Delete")
# The format spelled out for models that were not trained on Codex's patch
# syntax; the same slips (unified-diff headers, missing '+' prefixes) kept
# costing seats several attempts each.
PATCH_FORMAT = (
    f"Format: '{PATCH_BEGIN}' ... '{PATCH_END}'. Headers: '*** Add File: path' (every content line prefixed '+', no @@), "
    "'*** Update File: path' (optional '*** Move to: new/path', then '@@' hunks with verbatim ' '/'+'/'-' lines matching once), "
    "'*** Delete File: path'. Relative to workspace or inside an attached folder. Not unified diff (never '--- a/', '+++ b/', '@@ -1,3 @@').")
# A bare '&', nohup or disown in a foreground command: the work it detaches
# stays in the call's process group and dies with it, which surprised several
# seats. setsid is the opposite case: it starts a new session, so what it
# launched escapes the group kill and keeps running where nothing tracks it.
_DETACH = re.compile(r"(?<![&>|])&(?![&>])|(?:^|[\s;&|(`])(?:nohup|disown)\b", re.M)
_SETSID = re.compile(r"(?:^|[\s;&|(`])setsid\b", re.M)
# A unified-diff hunk header for a new file ('@@ -0,0 +1,57 @@'), the one
# bare line an Add section tolerates; any other unprefixed line is an error.
_UNIFIED_HUNK = re.compile(r"@@ -\d+(?:,\d+)? \+\d+(?:,\d+)? @@")


def _tool(name, description, properties, required):
    return {"name": name, "description": description, "input_schema": {
        "type": "object", "properties": properties, "required": required,
        "additionalProperties": False}}


def blank(value):
    return value is None or value in ("", [], {}) or isinstance(value, str) and not value.strip()


def given(args, tool):
    """The arguments a call really gives: its optional ones left empty are dropped.

    Some routes fill every optional property of a schema ("" for text, [] for a
    list), and a tool that read a key's presence as intent would refuse the
    call. A required argument stays as sent, since there an empty value can
    mean something: todo_write's [] clears the list, panel_assign's "" unassigns."""
    required = tool["input_schema"].get("required", ())
    return {key: value for key, value in args.items() if key in required or not blank(value)}


# A model can answer a refusal by sending the same call again, and every
# repeat costs a model round that reads its whole context.
REFUSALS_BEFORE_WARNING, REFUSALS_BEFORE_STOP = 3, 8


class RepeatedRefusal(Exception):
    """An agent kept sending one refused call, so its turn ends. Asking again would only repeat it."""
    retryable = False


class RefusalGuard:
    """Counts identical refused calls in a row within one turn or contribution.

    Only a call the host refused (`refused` on its result) counts: an action
    that ran and failed may be a deliberate poll or a second try."""
    def __init__(self):
        self.last, self.count = None, 0

    def check(self, name, args, result):
        """Note one settled call. From the third identical refusal its result warns
        the model; the eighth returns the error that ends the turn."""
        if not result.get("refused"):
            self.last, self.count = None, 0
            return None
        text = "\n".join(part.get("text", "") for part in result["content"])
        same = json.dumps([name, args, text], sort_keys=True, default=str)
        self.last, self.count = same, self.count + 1 if same == self.last else 1
        if self.count < REFUSALS_BEFORE_WARNING: return None
        result["content"] = [*result["content"], {"type": "text", "text":
            f"This exact call has now been refused {self.count} times. Do not send it again: change the arguments as the "
            "message above says, or take a different action."}]
        if self.count < REFUSALS_BEFORE_STOP: return None
        stop = RepeatedRefusal(f"Stopped after sending the same refused call {self.count} times: {name}: {text}")
        stop.repeats, stop.refusal = self.count, f"{name}: {text}"
        return stop


TOOL_DEFINITIONS = [
    _tool("read_file", "Read UTF-8 file in workspace or attached folder (1-based offset, bounded limit). Non-UTF-8 files are refused; inspect those with run_shell.", {
        "path": {"type": "string"}, "offset": {"type": "integer", "minimum": 1},
        "limit": {"type": "integer", "minimum": 1, "maximum": 2000}}, ["path"]),
    _tool("view_image", "Inspect one PNG or JPEG per round from the workspace or an attached folder (≤8 MiB, 24 MP); an absolute path elsewhere, such as a /tmp render, asks the user first in Manual approval mode. Sends a preview to the model without attaching it to the reply. To crop before resizing, supply x, y, width and height together in upright source pixels from the top left. max_edge defaults to 1024.", {
        "path": {"type": "string"}, "max_edge": {"type": "integer", "minimum": 64, "maximum": 1536},
        **{key: {"type": "integer", "minimum": 0 if key in ("x", "y") else 1, "maximum": 16384} for key in CROP_KEYS}}, ["path"]),
    _tool("attach_image", "Show a workspace or attached PNG/JPEG/GIF/WebP image beneath your reply (once per image).", {
        "path": {"type": "string"}}, ["path"]),
    _tool("search_files", "Search literal text in UTF-8 workspace files, or filenames when names_only:true. Bounded scan; excludes symlinks and .git.", {
        "pattern": {"type": "string"}, "path": {"type": "string"},
        "glob": {"type": "string"}, "max_results": {"type": "integer", "minimum": 1, "maximum": 500},
        "names_only": {"type": "boolean"}}, ["pattern"]),
    _tool("apply_patch", "Apply a Codex patch inside workspace or attached folder (validated before writing, host-approved). " + PATCH_FORMAT, {
        "patch": {"type": "string"}}, ["patch"]),
    _tool("run_shell", "Run a /bin/sh command in workspace (unsandboxed, host-approved, bounded output). timeout: 0.1–300s. Set background:true for servers, watchers, or long jobs (returns an id for read_process/stop_process; stop when done). Foreground commands terminate their process group on return.", {
        "command": {"type": "string"}, "timeout": {"type": "number", "minimum": 0.1, "maximum": 600000},
        "background": {"type": "boolean"}}, ["command"]),
    _tool("read_process", "Read new output and status of a background process started by this chat (wait <=30s; returns early on exit).", {
        "id": {"type": "string"}, "wait": {"type": "number", "minimum": 0, "maximum": 30}}, ["id"]),
    _tool("stop_process", "Stop a background process started by this chat (SIGTERM, then SIGKILL).", {
        "id": {"type": "string"}}, ["id"]),
]
PROCESS_TOOLS = ("read_process", "stop_process")


def _within(path, root):
    try:
        path.relative_to(root)
        return True
    except ValueError:
        return False


def shell_timeout(value):
    if type(value) not in (int, float) or isinstance(value, float) and not math.isfinite(value):
        raise ValueError("Invalid timeout")
    if 1000 <= value <= 600000: return min(value / 1000, 300)
    if .1 <= value <= 300: return value
    raise ValueError("timeout must be 0.1–300 seconds, or 1000–600000 milliseconds")


def _bounded(text):
    if len(text) <= MAX_OUTPUT:
        return text
    suffix = "\n[output truncated]"
    return text[:MAX_OUTPUT - len(suffix)] + suffix


def _environment():
    # Retain operational PATH/HOME/locale, remove recognizable credentials.
    sensitive = ("KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH", "COOKIE")
    env = {key: value for key, value in os.environ.items()
           if not any(word in key.upper() for word in sensitive)}
    if sys.platform == "darwin":
        # Finder-launched workers often inherit only the system directories.
        # Keep the caller's lookup order and add the standard package paths.
        paths = env.get("PATH", os.defpath).split(os.pathsep)
        paths.extend(directory for directory in MACOS_PACKAGE_BIN_DIRS if directory not in paths)
        env["PATH"] = os.pathsep.join(paths)
    return env


class ChatToolRunner:
    def __init__(self, workspace: str, cancel_event: threading.Event | None = None, processes=None, roots=()):
        self.workspace = Path(workspace).resolve(strict=True)
        if not self.workspace.is_dir():
            raise ValueError("Workspace must be an existing directory")
        self.cancel_event = cancel_event if cancel_event is not None else threading.Event()
        # A chat_processes.ProcessRegistry; the Chat worker supplies one.
        self.processes = processes
        # Attached folders (secondary workspace roots) share the chat's file
        # tools under the same approvals. Relative paths stay anchored to the
        # primary workspace; absolute paths may target any root. A missing or
        # non-directory volume is skipped so one detached drive cannot stop
        # the primary workspace's tools.
        extra = []
        for root in roots:
            candidate = Path(root).expanduser().resolve()
            if candidate != self.workspace and candidate.is_dir() and candidate not in extra:
                extra.append(candidate)
        self.extra_roots = tuple(extra)
        self.roots = (self.workspace, *self.extra_roots)

    def _cancel(self):
        if self.cancel_event.is_set():
            raise ValueError("Tool execution cancelled")

    def _resolve(self, value, *, strict=False):
        """Resolve a tool path to (root, relative path) within the allowed roots."""
        if not isinstance(value, str) or not value or "\x00" in value:
            raise ValueError("Path must be a nonempty string")
        path = Path(value)
        if path.is_absolute():
            resolved = path if strict else path.expanduser().resolve()
            # Nested roots resolve to the most specific one.
            matches = [root for root in self.roots if _within(resolved, root)]
            if not matches:
                raise ValueError("Path is outside workspace") from None
            anchor = max(matches, key=lambda root: len(root.parts))
            path = resolved.relative_to(anchor)
        else:
            anchor = self.workspace
        if ".." in path.parts:
            raise ValueError("Parent traversal is not allowed")
        # Reject even internal symlinks, for predictable read/write semantics.
        current = anchor
        for part in path.parts:
            current /= part
            if current.is_symlink():
                raise ValueError("Symlink paths are not allowed")
        return anchor, path

    def _parent(self, anchor, path, create=False):
        """Return owned parent fd; O_NOFOLLOW protects against path swaps."""
        if not path.name:
            raise ValueError("Expected a file path")
        fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            for part in path.parts[:-1]:
                if create:
                    try:
                        os.mkdir(part, dir_fd=fd)
                    except FileExistsError:
                        pass
                child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                os.close(fd)
                fd = child
            return fd
        except BaseException:
            os.close(fd)
            raise

    def _read_bytes(self, anchor, path, limit):
        parent = self._parent(anchor, path)
        try:
            fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            with os.fdopen(fd, "rb") as stream:
                info = os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode):
                    raise ValueError("Only regular files are supported")
                data = stream.read(limit + 1)
                if len(data) > limit:
                    raise ValueError(f"File exceeds {limit} bytes")
                return data, stat.S_IMODE(info.st_mode)
        finally:
            os.close(parent)

    def _read(self, anchor, path):
        raw, mode = self._read_bytes(anchor, path, MAX_FILE)
        return raw.decode("utf-8"), mode

    def _read_text(self, anchor, path):
        """_read for read_file and patches: a decode failure names the byte instead of a traceback."""
        try:
            return self._read(anchor, path)
        except UnicodeDecodeError as exc:
            raise ValueError(
                f"{path} is not UTF-8 text (byte 0x{exc.object[exc.start]:02x} at offset {exc.start}). read_file and "
                "apply_patch handle UTF-8 text only; inspect binary or differently encoded files with run_shell, for "
                "example `file`, `xxd | head`, `od -c`, `strings`, or `iconv -f <encoding> -t utf-8`.") from None

    def _validate(self, name, args):
        schemas = {tool["name"]: tool["input_schema"] for tool in TOOL_DEFINITIONS}
        if not isinstance(name, str) or name not in schemas:
            raise ValueError("Unknown tool")
        schema = schemas[name]
        if not isinstance(args, dict) or any(key not in schema["properties"] for key in args):
            raise ValueError("Invalid or unexpected tool arguments")
        if any(key not in args for key in schema["required"]):
            raise ValueError("Missing required argument")
        for key, value in args.items():
            spec = schema["properties"][key]
            kind = spec["type"]
            if name == "run_shell" and key == "timeout":
                shell_timeout(value)
                continue
            if kind == "string":
                if not isinstance(value, str) or not value or "\x00" in value:
                    raise ValueError(f"{key} must be a nonempty string without NUL")
                if len(value) > (MAX_FILE if key == "patch" else MAX_OUTPUT):
                    raise ValueError(f"{key} is too long")
            elif kind == "boolean":
                if type(value) is not bool:
                    raise ValueError(f"{key} must be true or false")
            else:
                if type(value) not in ((int,) if kind == "integer" else (int, float)) or (type(value) is float and not math.isfinite(value)):
                    raise ValueError(f"Invalid {key}")
                if value < spec["minimum"] or value > spec.get("maximum", 10**9):
                    raise ValueError(f"{key} is out of range")
        if name in ("read_file", "search_files", "attach_image"):
            self._resolve(args.get("path", "."))
        if name == "view_image":
            if self.outside_image(args["path"]) is None:
                self._resolve(args["path"], strict=True)
            if any(key in args for key in CROP_KEYS) and not all(key in args for key in CROP_KEYS):
                raise ValueError("A crop requires x, y, width and height together in original pixels.")
        if name == "apply_patch":
            return self._plan_patch(args["patch"])
        return None

    def describe(self, name, args):
        plan = self._validate(name, args)
        if name == "run_shell" and args.get("background"):
            summary = f"Run in background in {self.workspace}:\n{args['command']}"
        elif name == "run_shell":
            summary = f"Run in {self.workspace}:\n{args['command']}"
        elif name == "read_process":
            summary = f"Read background process {args['id']}" + (f" (wait {args['wait']:g}s)" if args.get("wait") else "")
        elif name == "stop_process":
            summary = f"Stop background process {args['id']}"
        elif name == "apply_patch":
            operations = []
            for line in args["patch"].splitlines():
                for kind in ("Add", "Update", "Delete"):
                    if line.startswith(f"*** {kind} File: "):
                        operations.append(f"{kind}: {line.split(': ', 1)[1]}")
                if line.startswith("*** Move to: "):
                    operations[-1] += f" → Move to: {line[13:]}"
            summary = "Apply patch:\n" + "\n".join(operations)
        elif name == "attach_image":
            summary = f"Attach image {args['path']}"
        elif name == "view_image":
            outside = self.outside_image(args["path"])
            if outside is not None:
                # Outside the chat's folders: the approval names the file
                # actually read, after symlinks, and execute pins to it.
                return {"name": name, "summary": f"Inspect image outside the workspace: {outside}",
                        "requires_approval": True, "outside_image": str(outside)}
            summary = f"Inspect image {args['path']}"
        elif name == "read_file":
            summary = f"Read {args['path']} (line {args.get('offset', 1)}, limit {args.get('limit', 500)})"
        else:
            scope = "filenames in " if args.get("names_only") else ""
            summary = f"Search {scope}{args.get('path', '.')} for {args['pattern']!r} (glob {args.get('glob', '*')})"
        return {"name": name, "summary": summary, "requires_approval": name in ("apply_patch", "run_shell")}

    def execute(self, name, args, *, attachment_root=None, remaining_bytes=None, outside_image=None):
        start = time.monotonic()
        changed = []
        summary = f"{name} failed" if isinstance(name, str) else "Tool failed"
        error = False
        try:
            self._cancel()
            summary = self.describe(name, args)["summary"]
            if name == "view_image":
                content, inspected = self._view_image(args, outside_image)
                return {"content": content, "inspected": inspected, "is_error": False, "summary": summary,
                        "changed_files": [], "duration_ms": int((time.monotonic() - start) * 1000)}
            if name == "attach_image":
                from chat_attachments import MAX_FILE_BYTES, save_output_image
                if attachment_root is None:
                    raise ValueError("No chat is available for image attachments.")
                anchor, path = self._resolve(args["path"])
                limit = min(MAX_FILE_BYTES, remaining_bytes) if remaining_bytes is not None else MAX_FILE_BYTES
                raw, _ = self._read_bytes(anchor, path, limit)
                file = save_output_image(attachment_root, raw, path.name)
                return {"content": [{"type": "text", "text": f"Attached {path.name} to your reply."}],
                        "reply_attachment": file, "is_error": False, "summary": summary, "changed_files": [],
                        "duration_ms": int((time.monotonic() - start) * 1000)}
            if name == "read_file":
                content, _ = self._read_text(*self._resolve(args["path"]))
                lines = content.splitlines(keepends=True)
                offset = args.get("offset", 1) - 1
                selected = lines[offset:offset + args.get("limit", 500)]
                output = "".join(f"{i}: {line}" + ("" if line.endswith("\n") else "\n")
                                 for i, line in enumerate(selected, offset + 1))
                output += f"\n[lines {offset + 1 if selected else 0}-{offset + len(selected) if selected else 0} of {len(lines)}]"
            elif name == "search_files":
                output = self._search(args)
            elif name == "apply_patch":
                plan = self._plan_patch(args["patch"])
                self._cancel()
                self._apply(plan, changed)
                output = "Applied patch:\n" + "\n".join(changed) + "\n\n" + self._patch_diff(plan)
            elif name in PROCESS_TOOLS or args.get("background"):
                output, error = self._background(name, args)
            else:
                output, error = self._shell(args)
        except (ValueError, OSError, UnicodeError) as exc:
            error = True
            output = f"{type(exc).__name__}: {exc}"
            if changed:
                output += "\nPartial filesystem failure; changed files:\n" + "\n".join(changed)
        return {"content": [{"type": "text", "text": _bounded(output)}], "is_error": error,
                "summary": summary, "changed_files": changed,
                "duration_ms": int((time.monotonic() - start) * 1000)}

    def outside_image(self, value):
        """The resolved file an absolute view_image path names outside every
        allowed root, or None when it is relative, inside a root, or missing.

        Only view_image may leave the roots, and only after the runtime's
        approval policy (chat_runtime.needs_approval) lets it through."""
        if not isinstance(value, str) or not value or "\x00" in value:
            return None
        path = Path(value).expanduser() if value.startswith("~/") else Path(value)
        if not path.is_absolute() or any(_within(path, root) for root in self.roots):
            return None
        try:
            resolved = path.resolve(strict=True)
        except (OSError, RuntimeError):
            return None
        return None if any(_within(resolved, root) for root in self.roots) else resolved

    def _image_source(self, value, outside_image):
        if outside_image is None:
            return self._resolve(value, strict=True)
        resolved = self.outside_image(value)
        if resolved is None or str(resolved) != outside_image:
            raise ValueError("The image path changed after it was approved. Ask again.")
        return resolved.parent, Path(resolved.name)

    def _view_image(self, args, outside_image=None):
        """Return the model's (label, preview) and a pixel-free record of what was
        seen: the resolved source path, its size and full SHA-256, dimensions and
        crop. The record lets the inspector list the live file and flag later
        edits without the chat keeping any copy of its pixels."""
        from chat_attachments import MAX_FILE_BYTES, image_media
        from chat_blackboard import PDF_HELPER
        from cli_images import image_dimensions

        anchor, relative = self._image_source(args["path"], outside_image)
        raw, _ = self._read_bytes(anchor, relative, MAX_FILE_BYTES)
        media = image_media(raw)
        if not ((media == "image/png" and raw.endswith(b"IEND\xaeB`\x82")) or
                (media == "image/jpeg" and raw.endswith(b"\xff\xd9"))):
            raise ValueError("Choose a complete, single-frame PNG or JPEG.")
        edge = args.get("max_edge", 1024)
        crop = [str(args[key]) for key in CROP_KEYS if key in args]
        try:
            rendered = subprocess.run([str(PDF_HELPER), "--view-image", str(edge), *crop], input=raw,
                                      capture_output=True, timeout=8, check=True).stdout
        except subprocess.CalledProcessError as exc:
            raise ValueError({2: "Crop falls outside the upright image. Use original source pixels.",
                              3: "Source exceeds 24 megapixels or 16384 pixels per side."}.get(
                                  exc.returncode, "Could not decode a single-frame PNG or JPEG.")) from exc
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise ValueError("The image preview helper was unavailable or timed out.") from exc
        self._cancel()
        header, _, png = rendered.partition(b"\n")
        if not re.fullmatch(rb"[1-9][0-9]{0,4} [1-9][0-9]{0,4}", header) or len(png) > 1024 * 1024:
            raise ValueError("Invalid or oversized image preview.")
        width, height = map(int, header.split())
        image = {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                                             "data": base64.b64encode(png).decode("ascii")}}
        size = image_dimensions(image)
        if not size or min(size) < 1 or max(size) > edge:
            raise ValueError("Invalid image preview dimensions.")
        region = f" · crop x,y,w,h={','.join(crop)}" if crop else ""
        digest = hashlib.sha256(raw).hexdigest()
        label = (f"Source {width}×{height} px (SHA-256 {digest[:16]}…){region} · "
                 f"preview {size[0]}×{size[1]} px. Only text is saved in chat. Reopen if pixels are absent.")
        inspected = {"path": str(anchor / relative), "name": relative.name, "size": len(raw), "sha256": digest,
                     "width": width, "height": height, "preview": [size[0], size[1]],
                     "crop": [int(value) for value in crop] if crop else None}
        return [{"type": "text", "text": label}, image], inspected

    def _background(self, name, args):
        owner = getattr(self.cancel_event, "owner", None)
        if self.processes is None or owner is None:
            raise ValueError("Background processes are not available in this conversation; run the command in the foreground.")
        if name == "run_shell":
            return self.processes.start(owner, str(self.workspace), args["command"], _environment(), self.cancel_event)
        if name == "read_process":
            return self.processes.read(owner, args["id"], args.get("wait", 0), self.cancel_event)
        return self.processes.stop(owner, args["id"], self.cancel_event)

    def _search(self, args):
        anchor, root = self._resolve(args.get("path", "."))
        (anchor / root).stat()  # Missing search roots are errors.
        results, seen, skipped = [], 0, 0
        max_results = args.get("max_results", 100)
        # Iterative traversal, capped by visited entries as well as output size.
        pending = [root]
        while pending and seen < MAX_SCAN:
            self._cancel()
            path = pending.pop()
            seen += 1
            absolute = anchor / path
            if absolute.is_symlink():
                continue
            if absolute.is_dir():
                # Do not recurse via a concurrently swapped symlink.
                parent = self._parent(anchor, path / "placeholder")
                try:
                    with os.scandir(parent) as entries:
                        for entry in entries:
                            if entry.name == ".git" or entry.is_symlink():
                                continue
                            if len(pending) + seen >= MAX_SCAN:
                                skipped += 1
                                break
                            pending.append(path / entry.name)
                finally:
                    os.close(parent)
                continue
            if not fnmatch.fnmatch(str(path), args.get("glob", "*")):
                continue
            if args.get("names_only"):
                if absolute.is_file() and args["pattern"] in path.name:
                    results.append(str(path))
                    if len(results) >= max_results or sum(map(len, results)) >= MAX_OUTPUT:
                        return "\n".join(results) + "\n[search truncated]"
                continue
            try:
                content, _ = self._read(anchor, path)
            except (OSError, ValueError, UnicodeError):
                skipped += 1
                continue
            for number, line in enumerate(content.splitlines(), 1):
                if args["pattern"] in line:
                    results.append(f"{path}:{number}: {line}")
                    if len(results) >= max_results or sum(map(len, results)) >= MAX_OUTPUT:
                        return "\n".join(results) + "\n[search truncated]"
        return "\n".join(results) + f"\n[{len(results)} matches; {skipped} entries skipped" + ("; scan truncated" if pending else "") + "]"

    def _plan_patch(self, patch):
        lines = patch.splitlines()
        # Blank lines around the patch and trailing whitespace on marker lines
        # are slips, never content: content lines all carry a prefix.
        while lines and not lines[0].strip():
            lines.pop(0)
        while lines and not lines[-1].strip():
            lines.pop()
        lines = [line.rstrip() if line.startswith("*** ") else line for line in lines]
        if len(lines) < 3 or lines[0] != PATCH_BEGIN or lines[-1] != PATCH_END:
            first, last = (lines[0] if lines else ""), (lines[-1] if len(lines) > 1 else "")
            raise ValueError(f"The patch must start with the line {PATCH_BEGIN!r} and end with the line {PATCH_END!r}, "
                             f"each on its own line. This patch starts with {first!r} and ends with {last!r}.")
        plans = {}
        i = 1
        while i < len(lines) - 1:
            header = lines[i]
            if not header.strip():
                # A blank line between file sections.
                i += 1
                continue
            kinds = [kind for kind in PATCH_HEADERS if header.startswith(f"*** {kind} File: ")]
            if not kinds:
                if header.startswith("@@") or header[0] in "+- ":
                    hint = ("A hunk or content line needs a file header before it: '*** Update File: path' for an "
                            "existing file, or '*** Add File: path' followed by '+' lines (no @@ line) for a new one.")
                else:
                    hint = "Expected '*** Add File: path', '*** Update File: path' or '*** Delete File: path'."
                raise ValueError(f"Invalid patch header: {header!r}. {hint}")
            kind = kinds[0]
            base, path = self._resolve(header.split(": ", 1)[1])
            if path == Path(".") or (base, path) in plans:
                raise ValueError("Duplicate or invalid patch path")
            i += 1
            target = path
            target_base = base
            if kind == "Update" and i < len(lines) - 1 and lines[i].startswith("*** Move to: "):
                target_base, target = self._resolve(lines[i][13:])
                i += 1
                if (target_base, target) == (base, path) or target == Path(".") or (target_base, target) in plans:
                    raise ValueError("Invalid move destination")
            if kind == "Add":
                if os.path.lexists(base / path):
                    raise ValueError(f"Add destination already exists: {path}. Use '*** Update File: {path}' with @@ hunks to change it.")
                added = []
                while i < len(lines) - 1 and (lines[i].startswith("+") or _UNIFIED_HUNK.match(lines[i])):
                    # '@@ -0,0 +1,N @@' is a unified-diff slip; a new file has no hunks.
                    if lines[i].startswith("+"):
                        added.append(lines[i][1:])
                    i += 1
                plans[(base, path)] = (None, "\n".join(added) + ("\n" if added else ""), 0o644)
                continue
            try:
                original, mode = self._read_text(base, path)
            except FileNotFoundError:
                raise ValueError(f"{path} does not exist." + (f" Use '*** Add File: {path}' to create it." if kind == "Update" else "")) from None
            if kind == "Delete":
                plans[(base, path)] = (original, None, mode)
                continue
            source = original.splitlines()
            cursor, pieces, hunks = 0, [], 0
            while i < len(lines) - 1 and lines[i].startswith("@@"):
                header = lines[i]
                if header != "@@" and not header.startswith("@@ "):
                    raise ValueError("Invalid hunk header")
                anchor = header[3:] if header.startswith("@@ ") else ""
                i += 1
                old, new, eof = [], [], False
                while i < len(lines) - 1 and not lines[i].startswith(("@@", "*** ")):
                    line = lines[i]
                    if not line:
                        # Blank lines running up to the next header or the end marker
                        # separate sections; a blank context line is a single space.
                        following = i
                        while following < len(lines) - 1 and not lines[following]:
                            following += 1
                        if following >= len(lines) - 1 or lines[following].startswith("*** "):
                            i = following
                            break
                    if not line or line[0] not in " +-":
                        raise ValueError(f"Every hunk line needs a context/add/delete prefix (' ', '+' or '-'); a blank "
                                         f"context line is a single space. Line {i + 1} of the patch is {line!r}.")
                    if line[0] in " -":
                        old.append(line[1:])
                    if line[0] in " +":
                        new.append(line[1:])
                    i += 1
                if i < len(lines) - 1 and lines[i] == "*** End of File":
                    eof = True
                    i += 1
                if not old and not new:
                    raise ValueError("Empty hunk")
                search_start = cursor
                if anchor:
                    anchors = [n for n in range(cursor, len(source)) if source[n] == anchor]
                    if len(anchors) != 1:
                        raise ValueError("Missing or ambiguous hunk anchor")
                    search_start = anchors[0] + 1
                if old:
                    matches = [n for n in range(search_start, len(source) - len(old) + 1)
                               if source[n:n + len(old)] == old and (not eof or n + len(old) == len(source))]
                else:
                    # Context-free insertion is only unambiguous at EOF.
                    matches = [len(source)] if eof or not source else []
                if len(matches) != 1:
                    raise ValueError(f"Hunk {hunks + 1} in {path} matches the file {len(matches)} times, not once: its ' ' and '-' "
                                     "lines must copy existing lines verbatim, and the hunk must be unique (add an '@@ <existing line>' "
                                     "anchor or more context). Re-read the file before retrying.")
                position = matches[0]
                pieces.extend(source[cursor:position])
                pieces.extend(new)
                cursor = position + len(old)
                hunks += 1
            if not hunks:
                raise ValueError("Update requires at least one hunk")
            pieces.extend(source[cursor:])
            newline = "\r\n" if "\r\n" in original else "\n"
            updated = newline.join(pieces) + (newline if pieces and original.endswith("\n") else "")
            if (target_base, target) != (base, path):
                if os.path.lexists(target_base / target):
                    raise ValueError("Move destination already exists")
                plans[(target_base, target)] = (None, updated, mode)
                plans[(base, path)] = (original, None, mode)
            else:
                plans[(base, path)] = (original, updated, mode)
        if not plans:
            raise ValueError("Patch has no file operations")
        # File/ancestor conflicts would otherwise fail after earlier mutations.
        for key in plans:
            anchor, path = key
            siblings = [other for other in plans if other[0] == anchor]
            if any(parent in (item[1] for item in siblings) for parent in path.parents):
                raise ValueError("Conflicting file and directory patch paths")
            for parent in path.parents:
                full = anchor / parent
                if full.exists() and not full.is_dir():
                    raise ValueError("Patch parent is not a directory")
        return plans

    @staticmethod
    def _patch_diff(plans):
        chunks, length = [], 0
        for (_, path), (before, after, _) in plans.items():
            for line in difflib.unified_diff(
                    (before or "").splitlines(keepends=True),
                    (after or "").splitlines(keepends=True),
                    fromfile=f"a/{path}" if before is not None else "/dev/null",
                    tofile=f"b/{path}" if after is not None else "/dev/null"):
                # Keep unterminated source lines distinct in the displayed diff.
                if not line.endswith("\n"):
                    line += "\n\\ No newline at end of file\n"
                remaining = MAX_OUTPUT - length
                chunks.append(line[:remaining])
                length += len(line)
                if length >= MAX_OUTPUT:
                    return _bounded("".join(chunks) + "\n[diff truncated]")
        return "".join(chunks) or "[No textual content changes]"

    def _apply(self, plans, changed):
        # Validate every file again immediately before the first mutation.
        for (base, path), (before, _, _) in plans.items():
            self._resolve(str(base / path))
            if before is None:
                if os.path.lexists(base / path):
                    raise ValueError("Patch destination changed during validation")
            elif self._read(base, path)[0] != before:
                raise ValueError("File changed during patch validation")
        for (base, path), (_, after, mode) in plans.items():
            parent = self._parent(base, path, create=after is not None)
            temporary = ".chat-patch-" + uuid.uuid4().hex
            try:
                if after is None:
                    os.unlink(path.name, dir_fd=parent)
                else:
                    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode, dir_fd=parent)
                    with os.fdopen(fd, "wb") as stream:
                        stream.write(after.encode("utf-8"))
                        os.fchmod(stream.fileno(), mode)
                    os.replace(temporary, path.name, src_dir_fd=parent, dst_dir_fd=parent)
                changed.append(str(path))
            finally:
                try:
                    os.unlink(temporary, dir_fd=parent)
                except FileNotFoundError:
                    pass
                os.close(parent)

    def _shell(self, args):
        env = _environment()
        overrides = getattr(_SHELL_EXTRA_ENV, "overrides", None)
        if overrides:
            env.update(overrides)
        timeout = shell_timeout(args.get("timeout", 60))
        self._cancel()
        process = subprocess.Popen(["/bin/sh", "-c", args["command"]], cwd=self.workspace,
                                   env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        tail = bytearray()
        total = 0
        reason = None
        group_killed = False
        deadline = time.monotonic() + timeout
        selector = selectors.DefaultSelector()
        try:
            os.set_blocking(process.stdout.fileno(), False)
            selector.register(process.stdout, selectors.EVENT_READ)
            while selector.get_map() or process.poll() is None:
                if reason is None and (self.cancel_event.is_set() or time.monotonic() >= deadline):
                    reason = "cancelled" if self.cancel_event.is_set() else "timed out"
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    group_killed = True
                for key, _ in selector.select(0.05):
                    data = os.read(key.fd, 65536)
                    if not data:
                        selector.unregister(key.fileobj)
                    else:
                        total += len(data)
                        tail.extend(data)
                        del tail[:-MAX_OUTPUT * 4]
                # Escaped descendants may retain the pipe; never wait forever.
                if reason and time.monotonic() > deadline + 1:
                    break
                if reason == "cancelled":
                    deadline = min(deadline, time.monotonic())
            code = process.wait()
        finally:
            try:
                try:
                    if not group_killed:
                        os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    # Still reap the direct child if group signalling is denied.
                    if process.poll() is None:
                        process.kill()
                    raise
            finally:
                process.wait()
                selector.close()
                process.stdout.close()
        prefix = f"Exit code: {code}" + (f" ({reason})" if reason else "") + "\n"
        decoded = tail.decode("utf-8", errors="replace")
        if total > len(tail) or len(decoded) + len(prefix) > MAX_OUTPUT:
            prefix += "[earlier output truncated]\n"
        notes = ""
        if code == 127 and reason is None:
            notes += ("\n[Exit code 127: a command was not found on PATH. Use `command -v NAME` to check availability. "
                      "For searches, switch to grep or find, or use search_files for literal text in workspace files.]")
        if _SETSID.search(args["command"]):
            notes += ("\n[setsid started a new session outside this call's process group, so whatever it launched may still be "
                      "running where nothing tracks it and stop_process cannot reach it. Use run_shell with background: true "
                      "for servers and long jobs, and stop any stray process yourself.]")
        elif _DETACH.search(args["command"]):
            notes += ("\n[The call's whole process group ended when the shell exited, so work started with '&', nohup or "
                      "disown did not keep running. Use run_shell with background: true for servers and long jobs.]")
        body = decoded[-(MAX_OUTPUT - len(prefix) - len(notes)):] if MAX_OUTPUT - len(prefix) - len(notes) > 0 else ""
        return prefix + body + notes, reason is not None or code != 0


_SAFE_ENV_VARS = frozenset({"LC_ALL", "LANG", "PAGER", "GIT_PAGER", "NO_COLOR", "CLICOLOR", "COLUMNS", "TERM"})
_SAFE_BIN_DIRS = frozenset({"/bin", "/usr/bin", "/opt/homebrew/bin", "/usr/local/bin"})
_READONLY_SIMPLE_COMMANDS = frozenset({
    "ls", "cat", "head", "tail", "wc", "stat", "pwd", "which", "dirname",
    "basename", "realpath", "readlink", "uname", "id", "whoami", "true", "false",
    "echo", "printf", "grep", "egrep", "fgrep", "diff", "cmp",
    "comm", "cut", "tr", "nl", "md5", "shasum", "sha256sum", "cksum",
    "du", "df", "jq",
    # test and [ only compare, ps and pgrep only list processes (pkill signals them).
    "test", "[", "ps", "pgrep",
})
_READONLY_GIT_SUBCOMMANDS = frozenset({
    "status", "diff", "log", "show", "ls-files", "ls-tree", "rev-parse", "rev-list",
    "describe", "shortlog", "blame", "annotate", "grep", "cat-file", "merge-base",
    "name-rev", "check-ignore", "count-objects", "for-each-ref", "show-ref",
    "diff-index", "diff-files", "diff-tree", "verify-commit", "verify-tag",
})
_SHELL_SEPARATORS = frozenset({"|", "&&", "||", ";"})
# Redirections that cannot write a file: output to /dev/null, and one of the
# shell's own streams onto the other. A digit is the stream only at a word's start.
_HARMLESS_REDIRECT = re.compile(r"(?:(?<![^\s;|&])\d+)?(?:(?:&>|>>?)[ \t]*/dev/null|>&[12])(?=[\s;|&]|$)")
_SLEEP_TIME = re.compile(r"\d+(?:\.\d+)?[smhd]?")
# A sed script that can only print: [address[,address]] and p, = or q, joined
# by ';'. A slash inside a bracket expression is refused, because sed and this
# pattern could then disagree about where the regular expression ends.
_SED_ADDRESS = r"(?:\d+|\$|/(?:[^/\\\[\n]|\\.|\[\^?\]?[^\]/\n]*\])+/)"
_SED_PRINT = rf"(?:{_SED_ADDRESS}(?: *, *(?:\+\d+|{_SED_ADDRESS}))?)? *[p=q]"
_SED_PRINT_SCRIPT = re.compile(rf" *{_SED_PRINT}(?: *; *{_SED_PRINT})* *;? *")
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


# Characters /bin/sh acts on when they are not quoted, and the private-use
# stand-ins that mark a quoted one as plain text while the command is split.
_SHELL_ACTIVE = "();<>|&${ \t"
_INERT = {ord(ch): 0xE000 + ord(ch) for ch in _SHELL_ACTIVE}
_ACTIVE = {value: key for key, value in _INERT.items()}


def _mask_quoted(command: str) -> str:
    """Swap every quoted or escaped shell character for its stand-in.

    What is left unmasked is what the shell itself acts on, so `rg 'a|b'` stays
    one argument, `sort '|' true -o out` does not look like a pipeline, and a
    live '$' (outside single quotes) can be told from a regex anchor.
    """
    result = []
    quote = ""
    escaped = False
    for ch in command:
        inert = escaped or quote == "'" or quote == '"' and ch != "$"
        if escaped:
            escaped = False
        elif quote:
            if ch == quote:
                quote = ""
            elif quote == '"' and ch == "\\":
                escaped = True
        elif ch == "\\":
            escaped = True
        elif ch in "'\"":
            quote = ch
        result.append(ch.translate(_INERT) if inert else ch)
    return "".join(result)


def _has_forbidden_flag(args: list[str], *, short_chars: str = "", long_names: tuple[str, ...] = ()) -> bool:
    """Check flags before `--`, including clustered short options like `-ao`
    and shortened long ones: getopt and git both read `--outp=x` as `--output=x`."""
    for tok in args:
        if tok == "--":
            break
        if tok.startswith("--"):
            if any(name.startswith(tok.split("=", 1)[0]) for name in long_names):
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
    The macOS uniq takes everything after its input as the output, even `-i`,
    and a glob can expand to both names.
    """
    positional = 0
    after_double_dash = False
    for tok in args:
        if any(ch in tok for ch in "*?["):
            return False
        if after_double_dash or positional:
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
        if (any(tok in _GIT_BRANCH_MUTATING or tok.startswith("--set-upstream-to=") for tok in rest)
                or _has_forbidden_flag(rest, short_chars="dDmMcCfu")):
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
    if sub == "worktree":
        return rest[:1] == ["list"]
    if sub == "remote":
        # `git remote -v add x url` adds a remote: -v is safe only on its own.
        return not rest or rest in (["-v"], ["--verbose"]) or rest[0] in {"show", "get-url"}
    if sub == "config":
        if any(tok in _GIT_CONFIG_MUTATING for tok in rest):
            return False
        return any(tok in {"--get", "--get-all", "--get-regexp", "--list", "-l"} for tok in rest)
    return False


def _is_readonly_sed(args: list[str]) -> bool:
    """`sed -n` with print-only scripts. sed also reads flags after its files,
    so anything else that starts with '-' (such as -i) is refused anywhere."""
    quiet, scripts, words = False, [], []
    rest = iter(args)
    for tok in rest:
        if tok in {"-n", "-nE", "-En", "-nr", "-ne", "--quiet", "--silent"}:
            quiet = True
        elif tok.startswith("-") and tok not in {"-e", "-E", "-r"}:
            return False
        elif not tok.startswith("-"):
            words.append(tok)
        if tok in {"-e", "-ne"}:
            scripts.append(next(rest, ""))
    if not scripts:
        scripts = words[:1]
    return quiet and bool(scripts) and all(_SED_PRINT_SCRIPT.fullmatch(script) for script in scripts)


def _is_readonly_date(args: list[str]) -> bool:
    """`date` prints the time, but a bare number, -s or -f sets the clock.
    Allow only +FORMAT, -u, -R, -I and `-r FILE`; -j (macOS) never sets it."""
    if args[:1] == ["-j"]:
        return True
    rest = iter(args)
    return all(tok.startswith(("+", "-I")) or tok in {"-u", "-R"} or tok == "-r" and next(rest, None) for tok in rest)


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
    if cmd == "cd":
        # The other segments are read-only wherever they run.
        return len(args) == 1 and not args[0].startswith("-")
    if cmd == "sleep":
        return bool(args) and all(_SLEEP_TIME.fullmatch(tok) for tok in args)
    if cmd == "sed":
        return _is_readonly_sed(args)
    if cmd == "date":
        return _is_readonly_date(args)
    if cmd == "command":
        # -v only says where a command is; without it `command` runs one.
        return args[:1] == ["-v"]
    if cmd == "ag":
        return not _has_forbidden_flag(args, long_names=("--pager",))
    if cmd == "tree":
        # -R writes a 00Tree.html in every folder it reaches.
        return not _has_forbidden_flag(args, short_chars="oR", long_names=("--output",))
    if cmd == "file":
        return not _has_forbidden_flag(args, short_chars="C", long_names=("--compile",))
    if cmd == "sort":
        return not _has_forbidden_flag(args, short_chars="o", long_names=("--output", "--compress-program"))
    if cmd == "find":
        return not any(tok in _FIND_MUTATING_FLAGS for tok in args)
    if cmd == "rg":
        return not _has_forbidden_flag(args, long_names=("--pre", "--pre-glob", "--hostname-bin"))
    if cmd == "fd":
        return not _has_forbidden_flag(args, short_chars="xX", long_names=("--exec", "--exec-batch"))
    if cmd == "git":
        return _is_readonly_git(args)
    return False


def _is_readonly_shell_command(command) -> bool:
    """Return True only when a /bin/sh command is provably read-only.

    Such a command takes neither the Team's workspace gate nor the checkout's
    writer lock, so parallel agents can inspect git state and files while a
    build runs. Every segment of a `|`, `&&`, `||` or `;` chain must itself be
    read-only. Anything ambiguous, redirected to a file, variable-expanded,
    subshell-expanded, or unrecognized returns False and stays exclusive.
    """
    if not isinstance(command, str) or not command.strip():
        return False
    if any(needle in command for needle in ("\n", "\r", "`", "$(")):
        return False
    masked = _mask_quoted(command)
    # {a,b} and {1..3} become several words, any of which could be a flag.
    if "$" in masked or any("{" in word and ("," in word or ".." in word) for word in masked.split()):
        return False
    try:
        lexer = shlex.shlex(_HARMLESS_REDIRECT.sub(" ", masked), posix=True, punctuation_chars=True)
        lexer.whitespace_split = True
        # shlex would drop the rest of `ls a#b && rm c`; the shell runs it.
        lexer.commenters = ""
        tokens = list(lexer)
    except ValueError:
        return False
    segments: list[list[str]] = [[]]
    for tok in tokens:
        if tok in _SHELL_SEPARATORS:
            segments.append([])
        elif tok[:1] in tuple("();<>|&"):
            return False
        else:
            segments[-1].append(tok.translate(_ACTIVE))
    return all(_is_readonly_segment(seg) for seg in segments)


def readonly_shell(arguments) -> bool:
    """True for a foreground run_shell call that needs no exclusive access."""
    return (isinstance(arguments, dict) and not arguments.get("background")
            and _is_readonly_shell_command(arguments.get("command")))


# How long a foreground command keeps its folder to itself. After this it runs
# on beside its peers, as a background command does after launch. None: for its
# whole run.
GATE_LEASE_SECONDS = 10
# git, gh and scripts named for them (git_sync.sh, commit_paths.sh).
_GIT_COMMAND = re.compile(r"(?<![a-z])(?:git|gh)(?![a-z])|commit", re.I)


def shell_lease(arguments):
    """Seconds a foreground command stays exclusive, or None for its whole run.
    Commands that name git never share: two of them can corrupt each other's work."""
    command = arguments.get("command") if isinstance(arguments, dict) else None
    if not isinstance(command, str) or arguments.get("background") or _GIT_COMMAND.search(command): return None
    return GATE_LEASE_SECONDS
