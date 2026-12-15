"""Bounded local Git inspection and explicit, non-forcing workspace actions.

All returned paths are repository-relative except root/worktree paths. Counts
describe the combined HEAD-to-working-tree diff, not a sum of index changes.
"""
import difflib
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import selectors
import subprocess
import time

MAX_OUTPUT = 2_000_000
MAX_DIFF = 64_000
MAX_TOTAL = 512_000
MAX_FILES = 100

MAX_COMMITS = 20
MAX_COMMIT_FILES = 40
MAX_COMMIT_DIFF = 8_000
MAX_COMMIT_TOTAL = 96_000


def _git(workspace, *args, limit=MAX_OUTPUT, timeout=10, allow_failure=False):
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0", GIT_LITERAL_PATHSPECS="1", LC_ALL="C")
    command = ["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
               "-c", "core.untrackedCache=false", "-c", "color.ui=false", "-C", str(workspace), *args]
    process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, env=env)
    chunks = {process.stdout: bytearray(), process.stderr: bytearray()}
    total, truncated = 0, False
    deadline = time.monotonic() + timeout
    try:
        with selectors.DefaultSelector() as selector:
            for stream in chunks:
                selector.register(stream, selectors.EVENT_READ)
            while selector.get_map():
                if time.monotonic() >= deadline:
                    raise ValueError("Git operation timed out. Inspect the repository before retrying.")
                for key, _ in selector.select(min(0.1, max(0, deadline - time.monotonic()))):
                    data = os.read(key.fileobj.fileno(), 65536)
                    if not data:
                        selector.unregister(key.fileobj)
                        continue
                    remaining = max(0, limit - total)
                    chunks[key.fileobj].extend(data[:remaining])
                    total += len(data)
                    if total > limit:
                        truncated = True
                        process.kill()
                        break
                if truncated:
                    break
        process.wait(timeout=max(0.1, deadline - time.monotonic()))
    finally:
        if process.poll() is None:
            process.kill()
        process.wait()
        for stream in chunks:
            stream.close()
    stdout, stderr = bytes(chunks[process.stdout]), bytes(chunks[process.stderr])
    if process.returncode and not allow_failure and not truncated:
        raise ValueError(stderr.decode("utf-8", "replace").strip() or "Git operation failed.")
    return stdout, truncated, process.returncode


def _complete(workspace, *args):
    data, truncated, _ = _git(workspace, *args)
    if truncated:
        raise ValueError("Git output exceeded the inspection limit. Inspect the repository before retrying.")
    return data


def _text(data):
    return os.fsdecode(data)


def _preview_git(root, deadline, *args, limit=MAX_OUTPUT, timeout=10):
    """Optional preview reads can fail independently. Never use for mutations."""
    remaining = deadline - time.monotonic()
    if remaining > 0:
        try:
            return _git(root, *args, timeout=min(timeout, remaining), limit=limit, allow_failure=True)
        except (OSError, ValueError, subprocess.TimeoutExpired):
            pass
    return b"", True, -1


def _small_directories(root, directories, deadline):
    # Git can walk the entire tree before writing the first byte. Only ask
    # for recursive expansion after a bounded check, never following links.
    if len(directories) > MAX_FILES:
        return False
    pending = [os.path.join(root, path.rstrip('/')) for path in directories]
    remaining = MAX_FILES
    try:
        while pending:
            folder = pending.pop()
            if os.path.islink(folder) or time.monotonic() >= deadline:
                return False
            with os.scandir(folder) as entries:
                for entry in entries:
                    if not remaining:
                        return False
                    remaining -= 1
                    if entry.is_dir(follow_symlinks=False):
                        pending.append(entry.path)
    except OSError:
        return False
    return True


def _untracked(root, deadline):
    """Return complete paths only. A trailing slash represents a grouped tree."""
    paths = []
    for options in (("--directory", "--no-empty-directory"), ()):
        raw, clipped, code = _preview_git(root, deadline, "ls-files", "--others", "--exclude-standard",
                                          "-z", *options, timeout=1)
        if code and (not clipped or not raw):
            return paths, True
        paths = [_text(p) for p in raw.split(b"\0")[:-1] if p]
        directories = [path for path in paths if path.endswith("/")]
        if clipped or not directories:
            return paths, clipped
        if not options or not _small_directories(root, directories, deadline):
            return paths, True


def _display_path(path):
    # Git paths remain lossless surrogateescaped strings until all Git/file
    # operations finish. Only presentation uses escaped byte spelling. Escape
    # literal backslashes too, keeping two different paths distinct in Swift.
    return "".join(f"\\x{ord(char) - 0xdc00:02x}" if 0xdc80 <= ord(char) <= 0xdcff
                   else "\\\\" if char == "\\" else char for char in path)


def _unicode_path(path):
    try: path.encode("utf-8"); return True
    except UnicodeError: return False


def decode_branch(value):
    if not isinstance(value, str) or not re.fullmatch(r"(?:[0-9a-fA-F]{2}){1,4096}", value):
        raise ValueError("Choose a branch from this repository.")
    return os.fsdecode(bytes.fromhex(value))


def _root(workspace):
    path = Path(workspace).expanduser().resolve(strict=True)
    if not path.is_dir():
        raise ValueError("Choose an accessible workspace directory.")
    # Git appends exactly one newline; retain newlines belonging to the path.
    return _text(_complete(path, "rev-parse", "--show-toplevel").removesuffix(b"\n"))


def turn_revision(workspace):
    """HEAD at a turn boundary: a sha, '' when unborn, None outside a repository."""
    try:
        root = _root(workspace)
    except (OSError, ValueError):
        return None
    data, truncated, code = _git(root, "rev-parse", "--verify", "--quiet", "HEAD", allow_failure=True)
    if truncated or code or not data.strip():
        return "" if not truncated else None
    text = data.strip().decode("ascii", "replace")
    return text if re.fullmatch(r"[0-9a-fA-F]{40}", text) else None


def _commit_range(root, since, head, deadline):
    if since is None:
        return None
    if since != "" and not re.fullmatch(r"[0-9a-fA-F]{40}", since):
        return None
    if not re.fullmatch(r"[0-9a-fA-F]{40}", head):
        return None
    if since and since.lower() == head.lower():
        return ""
    if since:
        _, anc_truncated, ancestor = _preview_git(root, deadline, "merge-base", "--is-ancestor", since, head)
        if anc_truncated or ancestor:
            return None
        return since + ".." + head
    return head


def _numstat_rows(data, limit):
    # Drop any unterminated pathname when the bounded reader stops mid-record.
    rows, tokens, index = [], data.split(b"\0", 3 * limit)[:-1], 0
    while index < len(tokens) and tokens[index] and len(rows) < limit:
        fields = tokens[index].split(b"\t", 2); index += 1
        if len(fields) != 3:
            continue
        added, deleted, path = fields
        old = None
        if not path:
            if index + 1 >= len(tokens):
                break
            old, path = tokens[index], tokens[index + 1]; index += 2
        rows.append((added, deleted, _text(path), _text(old) if old is not None else None))
    return rows


def _commit_files(root, sha, deadline, used):
    if time.monotonic() >= deadline:
        return [], True, used
    data, clipped, code = _preview_git(root, deadline, "diff-tree", "--root", "--no-commit-id", "--numstat", "-r", "-z",
        "--find-renames", "--no-ext-diff", "--no-textconv", sha)
    if code and not clipped:
        return [], True, used
    rows = _numstat_rows(data, MAX_COMMIT_FILES + 1)
    truncated = clipped or len(rows) > MAX_COMMIT_FILES
    files = []
    for added, deleted, path, old in rows[:MAX_COMMIT_FILES]:
        if time.monotonic() >= deadline or used >= MAX_COMMIT_TOTAL:
            truncated = True
            break
        binary = added == b"-" or deleted == b"-"
        add_n = 0 if binary or not added.isdigit() else int(added)
        del_n = 0 if binary or not deleted.isdigit() else int(deleted)
        diff, suffix = "", ""
        if not binary and used < MAX_COMMIT_TOTAL:
            cap = min(MAX_COMMIT_DIFF, MAX_COMMIT_TOTAL - used)
            blob, diff_clipped, code = _preview_git(root, deadline, "diff-tree", "--root", "--no-commit-id", "-p", "--unified=3",
                "--no-ext-diff", "--no-textconv", "--find-renames", sha, "--", path, limit=cap)
            suffix = "\n[Diff truncated]" if code or diff_clipped or len(blob) > cap else ""
            diff = blob[:max(0, cap - len(suffix.encode()))].decode("utf-8", "ignore") + suffix[:cap]
            used += len(diff.encode("utf-8"))
            truncated |= bool(suffix)
        row = {"path": _display_path(path), "added": add_n, "deleted": del_n, "binary": binary,
               "diff": diff, "status": "R" if old else "M"}
        if old:
            row["oldPath"] = _display_path(old)
        files.append(row)
    return files, truncated, used


def _commits_since(root, since, deadline, head=None):
    if time.monotonic() >= deadline:
        return [], True
    if head is None:
        return [], False
    revision = _commit_range(root, since, head, deadline)
    if revision is None:
        return [], False
    if revision == "":
        return [], False
    if time.monotonic() >= deadline:
        return [], True
    data, clipped, code = _preview_git(root, deadline, "log", "-n", str(MAX_COMMITS + 1), "-z",
        "--format=%H%x1f%an%x1f%aI%x1f%s", revision)
    records = [item for item in data.split(b"\0")[:-1] if item]
    if code and not records:
        return [], True
    truncated = clipped or len(records) > MAX_COMMITS
    commits, used = [], 0
    for record in records[:MAX_COMMITS]:
        if time.monotonic() >= deadline:
            truncated = True
            break
        parts = record.split(b"\x1f", 3)
        if len(parts) != 4:
            continue
        sha, author, when, subject = (part.decode("utf-8", "replace") for part in parts)
        subject = subject.strip("\n")
        if not re.fullmatch(r"[0-9a-fA-F]{40}", sha):
            continue
        files, file_truncated, used = _commit_files(root, sha, deadline, used)
        truncated |= file_truncated
        commits.append({"hash": sha, "subject": subject, "author": author, "time": when,
                        "files": files, "truncated": file_truncated})
    return commits, truncated


def git_changes(workspace, since=None):
    deadline = time.monotonic() + 30
    root = _root(workspace)
    head, clipped, code = _git(root, "rev-parse", "--verify", "--quiet", "HEAD", allow_failure=True)
    if clipped or code not in (0, 1):
        raise ValueError("Could not read the current Git revision.")
    base = head.strip().decode("ascii") if not code else None
    # --cached against an unborn HEAD represents the empty-tree baseline.
    args = ["diff", "--no-ext-diff", "--no-textconv", "--find-renames", "--no-color"]
    raw, truncated, _ = _git(root, *args, "--raw", "-z", base or "--cached", "--",
                              timeout=min(10, max(0, deadline - time.monotonic())))
    # Clipping can split a filename or leave half a rename. Never use an
    # incomplete path to request a diff, even when it happens to exist.
    tokens = raw.split(b"\0", 3 * MAX_FILES + 1)[:-1]
    records, i = [], 0
    while i + 1 < len(tokens) and tokens[i] and len(records) < MAX_FILES:
        status = tokens[i].split()[-1].decode("ascii")
        path = _text(tokens[i + 1]); i += 2
        row = {"path": path, "status": status[0]}
        if status[0] in {"R", "C"}:
            if i >= len(tokens):
                truncated = True
                break
            row["oldPath"] = path
            row["path"] = _text(tokens[i]); i += 1
        records.append(row)
    truncated |= i < len(tokens)
    # Request counts once for the visible paths. A full patch budget must not
    # remove later tracked rows or cause another repository-wide diff per file.
    stats = {}
    if base and records:
        paths = [row[key] for row in records for key in ("oldPath", "path") if key in row]
        data, clipped, code = _preview_git(root, deadline, *args, "--numstat", "-z", base, "--", *paths)
        truncated |= clipped or bool(code)
        for added, deleted, path, _ in _numstat_rows(data, MAX_FILES):
            binary = added == b"-" or deleted == b"-"
            stats[path] = (0 if binary else int(added), 0 if binary else int(deleted), binary)
    if not truncated or len(records) < MAX_FILES:
        known = {row["path"] for row in records}
        untracked, partial = _untracked(root, deadline)
        truncated |= partial or len(records) + len(untracked) > MAX_FILES
        records.extend({"path": path, "status": "?"} for path in untracked[:MAX_FILES] if path not in known)
    files, used = [], 0
    for row in records[:MAX_FILES]:
        tracked = base and row["status"] != "?"
        if not tracked and (used >= MAX_TOTAL or time.monotonic() >= deadline):
            truncated = True
            break
        cap = min(MAX_DIFF, MAX_TOTAL - used)
        if row["status"] == "?" and row["path"].endswith("/"):
            row.update(added=0, deleted=0, binary=False)
            patch, clipped = "Untracked folder. Contents omitted.", False
        elif row["status"] == "?" or not base:
            try:
                path = Path(root) / row["path"]
                if not path.exists() and not path.is_symlink():
                    continue
                if path.is_symlink():
                    content = os.fsencode(os.readlink(path)); clipped = len(content) > cap
                    content = content[:cap]
                elif path.is_file():
                    with path.open("rb") as stream:
                        content = stream.read(cap + 1)
                    clipped = len(content) > cap; content = content[:cap]
                else:
                    content, clipped = b"", False
                binary = b"\0" in content
                lines = content.decode("utf-8", "replace").splitlines(keepends=True)
                patch = "Binary file" if binary else "".join(difflib.unified_diff([], lines, fromfile="/dev/null", tofile=row["path"], n=3))
                row.update(added=0 if binary else len(lines), deleted=0, binary=binary)
                if clipped and path.is_file() and not path.is_symlink():
                    counts, count_clipped, count_code = _preview_git(root, deadline, "diff", "--no-index", "--no-ext-diff",
                        "--no-textconv", "--numstat", "-z", "--", "/dev/null", str(path), timeout=3)
                    if count_clipped or count_code not in {0, 1}:
                        truncated = True
                        continue
                    fields = counts.split(b"\t", 2)
                    if len(fields) == 3:
                        binary = fields[0] == b"-"
                        row.update(added=0 if binary else int(fields[0]), deleted=0, binary=binary)
            except (OSError, ValueError, subprocess.TimeoutExpired):
                truncated = True
                continue
        else:
            counts = stats.get(row["path"])
            if counts is None:
                truncated = True
                continue
            row.update(added=counts[0], deleted=counts[1], binary=counts[2])
            patch, clipped = "", False
            if not row["binary"]:
                paths = [row[key] for key in ("oldPath", "path") if key in row]
                if cap > 0:
                    data, clipped, code = _preview_git(root, deadline, *args, "--unified=3", base, "--", *paths, limit=cap)
                    clipped |= bool(code)
                    patch = data.decode("utf-8", "replace")
                else:
                    clipped = True
        encoded = patch.encode("utf-8", "replace")
        clipped = clipped or len(encoded) > cap
        suffix = "\n[Diff truncated]" if clipped else ""
        row["diff"] = encoded[:max(0, cap - len(suffix))].decode("utf-8", "ignore") + suffix[:cap]
        row["path"] = _display_path(row["path"])
        if "oldPath" in row: row["oldPath"] = _display_path(row["oldPath"])
        used += len(row["diff"].encode("utf-8")); truncated |= clipped
        files.append(row)
    commits, commit_truncated = _commits_since(root, since, deadline, base)
    return {"files": files, "truncated": truncated or commit_truncated, "commits": commits}


def git_branches(workspace):
    root = _root(workspace)
    data, _, code = _git(root, "symbolic-ref", "--quiet", "--short", "HEAD", allow_failure=True)
    current = None if code else _text(data.removesuffix(b"\n"))
    worktrees, row = [], {}
    for field in _complete(root, "worktree", "list", "--porcelain", "-z").split(b"\0"):
        if not field:
            if row:
                row["current"] = row["path"] == root
                worktrees.append(row); row = {}
            continue
        key, _, value = field.partition(b" ")
        if key == b"worktree": row["path"] = _text(value)
        elif key == b"branch": row["branch"] = _text(value).removeprefix("refs/heads/")
        elif key in {b"locked", b"prunable"}: row[key.decode()] = True
    branches = []
    for ref in _complete(root, "for-each-ref", "--format=%(refname)", "refs/heads/").split(b"\n"):
        if not ref: continue
        name = _text(ref.removeprefix(b"refs/heads/"))
        branch = {"name": name if _unicode_path(name) else _display_path(name),
                  "nameBytes": os.fsencode(name).hex(), "current": name == current}
        tree = next((tree for tree in worktrees if tree.get("branch") == name), None)
        if tree: branch["worktree"] = tree["path"] if _unicode_path(tree["path"]) else _display_path(tree["path"])
        branches.append(branch)
    for tree in worktrees:
        tree["pathBytes"] = os.fsencode(tree["path"]).hex()
        tree["selectable"] = _unicode_path(tree["path"])
        if not tree["selectable"]: tree["path"] = _display_path(tree["path"])
        if tree.get("branch") and not _unicode_path(tree["branch"]): tree["branch"] = _display_path(tree["branch"])
    return {"root": root if _unicode_path(root) else _display_path(root),
            "current": current if current is None or _unicode_path(current) else _display_path(current),
            "branches": branches, "worktrees": worktrees}


def _claims_in_root(marker_root, root):
    """Inspect claim data only; never execute a workspace's guard script.

    Leases mirror the shared lifecycle: manual/contribution leases expire and
    cap at twenty minutes; durable runtime projections always require recovery.
    A clean status cannot establish that another session is about to be idle.
    """
    now = time.time()
    try:
        path = Path(marker_root) / ".work-guard/heartbeat.json"
        with path.open("rb") as stream: sidecar = json.loads(stream.read(1_000_001))
        heartbeats = sidecar.get("markers", {}) if sidecar.get("schemaVersion") == 2 else sidecar
    except (OSError, ValueError, AttributeError): heartbeats = {}
    def timestamp(value):
        try:
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
            return parsed.replace(tzinfo=timezone.utc).timestamp() if parsed.tzinfo is None else parsed.timestamp()
        except (ValueError, AttributeError, OverflowError): return None
    for path in Path(marker_root).iterdir():
        if not path.name.startswith((".WORK-IN-PROGRESS", "SHIP-HOLD", "SESSION-IN-PROGRESS")): continue
        if path.is_symlink() or not path.is_file():
            raise ValueError("Cannot verify work claim " + _display_path(path.name) + ". Resolve it before changing branches.")
        with path.open("rb") as stream: content = stream.read(65_537)
        if len(content) > 65_536: raise ValueError("Work claim is too large to inspect: " + _display_path(path.name))
        lines = content.decode("utf-8", "replace").splitlines()
        fields = {}
        if lines and lines[0].strip() == "---":
            for line in lines[1:]:
                if line.strip() == "---": break
                match = re.match(r"^(\w+):[ \t]*(.*)$", line)
                if match:
                    key, value = match.groups()
                    value = value.strip()
                    if value.startswith('"'):
                        try: value = str(json.loads(value))
                        except ValueError: value = value.strip('"')
                    else: value = value.strip("'")
                    fields[key] = value
        target = fields.get("worktree")
        claimed_root = Path(marker_root) / target if target else Path(marker_root)
        if claimed_root.resolve() != Path(root).resolve(): continue
        contribution = path.name.startswith(".WORK-IN-PROGRESS-taskwraith-contribution-") or fields.get("agent") == "taskwraith-contribution"
        runtime = not contribution and (path.name.startswith(".WORK-IN-PROGRESS-taskwraith-runtime-")
                    or fields.get("derived", "").lower() == "true" or fields.get("agent") == "taskwraith-runtime")
        expires, started = timestamp(fields.get("expires")), timestamp(fields.get("started"))
        expiry = min(expires, started + 1200) if expires is not None and started is not None else expires
        if started is None and expiry is not None and expiry > now + 1200: expiry = None
        alive = False
        pid = fields.get("pid", "")
        if pid.isdigit() and int(pid) > 1:
            try: os.kill(int(pid), 0); alive = True
            except ProcessLookupError: pass
            except PermissionError: alive = True
            except (OSError, OverflowError): pass
        heartbeat = heartbeats.get(path.name, {}) if isinstance(heartbeats, dict) else {}
        seen = heartbeat.get("lastSeen") if isinstance(heartbeat, dict) else None
        fresh = isinstance(seen, (int, float)) and 0 <= now - seen / 1000 < 1200
        held = bool(fields.get("lockOwnerId")) if contribution else alive or bool(fields.get("lockOwnerId")) or fresh
        if runtime or (expiry is not None and now <= expiry and held):
            raise ValueError("Active work claim " + _display_path(path.name) + ". Wait for its owner to finish before changing branches or creating a worktree.")


def _claim_guard(root):
    _claims_in_root(root, root)
    # Git lists its main checkout first, including for linked worktrees and
    # repositories using a separate Git directory. Main-root claims can name
    # this linked checkout explicitly; unrelated main-root claims stay scoped.
    fields = _complete(root, "worktree", "list", "--porcelain", "-z").split(b"\0")
    primary = next((_text(field.removeprefix(b"worktree ")) for field in fields if field.startswith(b"worktree ")), None)
    if primary and Path(primary).resolve() != Path(root).resolve():
        _claims_in_root(primary, root)


def repository_root(workspace):
    return _root(workspace)


def _clean(workspace):
    root = _root(workspace)
    if _complete(root, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"):
        raise ValueError("Workspace has uncommitted changes. Commit or resolve them before changing branches.")
    _claim_guard(root)
    return root


def _branch(root, branch, *, new):
    if not isinstance(branch, str) or not branch or branch.startswith("-"):
        raise ValueError("Enter a valid local branch name.")
    _complete(root, "check-ref-format", "refs/heads/" + branch)
    existing = {decode_branch(item["nameBytes"]) for item in git_branches(root)["branches"]}
    if (branch in existing) == new:
        raise ValueError("Choose a new branch name." if new else "Choose an existing local branch.")


def _require_branch_directory(workspace, root, branch):
    relative = Path(workspace).resolve().relative_to(Path(root).resolve())
    if not relative.parts: return
    tree, truncated, code = _git(root, "cat-file", "-t", "refs/heads/" + branch + ":" + relative.as_posix(), allow_failure=True)
    if code or truncated or tree.strip() != b"tree":
        raise ValueError("The target branch has no workspace directory " + _display_path(str(relative)) +
                         ". Choose the worktree root or close Side Chats using this directory before switching.")


def require_branch_workspace(workspace, branch):
    root = _root(workspace)
    _branch(root, branch, new=False)
    _require_branch_directory(workspace, root, branch)


def switch_branch(workspace, branch):
    root = _clean(workspace); _branch(root, branch, new=False)
    _require_branch_directory(workspace, root, branch)
    _clean(root)
    _complete(root, "switch", "--no-guess", "--", branch)
    return git_branches(root)


def create_branch(workspace, branch):
    root = _clean(workspace); _branch(root, branch, new=True)
    _clean(root)
    _complete(root, "switch", "--no-guess", "-c", branch)
    return git_branches(root)


def create_worktree(workspace, branch, path):
    root = _clean(workspace); _branch(root, branch, new=True)
    destination = Path(path).expanduser().absolute()
    if destination.exists() or destination.is_symlink():
        raise ValueError("Choose a destination that does not exist.")
    if not destination.parent.is_dir():
        raise ValueError("The destination's parent folder must already exist.")
    _clean(root)
    _complete(root, "worktree", "add", "-b", branch, "--", str(destination), "HEAD")
    return git_branches(root)


def task_worktree(workspace, base_branch, identifier, directory):
    """Create an independent checkout at a pinned commit without switching the source."""
    root = Path(_root(workspace)).resolve()
    if not isinstance(base_branch, str) or len(base_branch) > 1024 or base_branch.startswith("-"):
        raise ValueError("Choose a local base branch or leave it blank for the current HEAD.")
    base_ref = "refs/heads/" + base_branch if base_branch else "HEAD"
    if base_branch:
        _complete(root, "check-ref-format", base_ref)
    data, truncated, code = _git(root, "rev-parse", "--verify", "--quiet", base_ref + "^{commit}", allow_failure=True)
    commit = data.strip().decode("ascii", "replace")
    if code or truncated or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", commit):
        raise ValueError("The base needs an existing commit. Choose a local branch with a commit.")

    branch = "ph/task-" + identifier
    if directory.is_symlink():
        raise ValueError("The worktrees directory must not be a symbolic link.")
    destination = directory.resolve() / identifier
    trees = git_branches(root)["worktrees"]
    paths = {Path(os.fsdecode(bytes.fromhex(tree["pathBytes"]))).resolve(): tree for tree in trees}
    if any(path in destination.parents for path in paths):
        raise ValueError("Provider Hub's worktrees directory is inside this repository.")
    if destination.is_symlink():
        raise ValueError("The task's worktree path is already in use.")
    if destination in paths or destination.exists():
        tree = paths.get(destination, {})
        if (not destination.is_dir() or tree.get("branch") != branch or tree.get("prunable")
                or _complete(destination, "rev-parse", "HEAD").strip() != commit.encode("ascii")
                or _complete(destination, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none")):
            raise ValueError(f"The previous worktree at {destination} no longer matches this launch. Review it before retrying.")
    else:
        from bridge_core import private_directory
        private_directory(directory)
        _complete(root, "worktree", "add", "-b", branch, "--", str(destination), commit)
    return {"repository": str(root), "path": str(destination), "branch": branch,
            "baseBranch": base_branch, "baseCommit": commit}


def switch_worktree(workspace, path):
    destination = Path(path).expanduser().resolve(strict=True)
    trees = git_branches(workspace)["worktrees"]
    if not any(tree.get("selectable", True) and Path(os.fsdecode(bytes.fromhex(tree["pathBytes"]))).resolve() == destination for tree in trees):
        raise ValueError("Choose a worktree belonging to this repository.")
    if not _unicode_path(str(destination)):
        raise ValueError("This worktree path cannot be represented by macOS. Relocate it with Git before selecting it.")
    if not destination.is_dir() or not os.access(destination, os.R_OK | os.X_OK):
        raise ValueError("This worktree is unavailable or inaccessible.")
    return str(destination)
