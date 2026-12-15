"""Bounded, read-only Git status for the Chat header. Never fetches a remote."""
from __future__ import annotations

import os
import re
import subprocess
import time

from chat_inspector import _git, _untracked


def _tracked_count(raw):
    records = iter(raw.split(b"\0"))
    count = 0
    for record in records:
        if not record:
            continue
        count += 1
        if b"R" in record[:2] or b"C" in record[:2]:
            next(records, None)
    return count


def git_status(workspace):
    # One budget for the whole poll. A slow optional read must not erase the
    # branch or the tracked diff, or keep the next poll queued behind it.
    deadline = time.monotonic() + 3

    def git(*args, unborn=False, timeout=3):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        try:
            raw, clipped, code = _git(workspace, *args, timeout=min(timeout, remaining), allow_failure=True)
            if unborn and code == 1 and not clipped:
                return b""
            return None if clipped or code else raw
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return None

    root = git("rev-parse", "--show-toplevel")
    if not root:
        return None
    workspace = os.fsdecode(root.removesuffix(b"\n"))
    branch = git("branch", "--show-current")
    if branch is None:
        return None
    result = {"branch": branch.decode("utf-8", "replace").strip() or "Detached HEAD",
              "files": 0, "added": 0, "deleted": 0, "ahead": 0, "behind": None, "upstream": None}
    # Git aggregates the same tracked totals as --numstat without emitting a
    # pathname per file. _git fixes LC_ALL=C. Only an unborn HEAD uses the index.
    head = git("rev-parse", "--verify", "--quiet", "HEAD", unborn=True)
    stat = None if head is None else git("diff", "--no-ext-diff", "--no-textconv", "--shortstat",
                                        "HEAD" if head else "--cached", "--", timeout=2)
    if stat is None:
        result["statsUnavailable"] = True
    else:
        for key, label in (("files", b"file"), ("added", b"insertion"), ("deleted", b"deletion")):
            match = re.search(rb"(\d+) " + label, stat)
            if match:
                result[key] = int(match[1])

    upstream = git("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}")
    if upstream:
        result["upstream"] = upstream.decode("utf-8", "replace").strip()
        counts = git("rev-list", "--left-right", "--count", "HEAD...@{upstream}")
        if counts:
            result["ahead"], result["behind"] = map(int, counts.split())
    else:
        result["ahead"] = int(git("rev-list", "--count", "HEAD") or 0)

    # Porcelain includes index-only changes that cancel out in the combined diff.
    tracked = git("status", "--porcelain=v1", "-z", "--untracked-files=no")
    if tracked is not None:
        result["files"] = _tracked_count(tracked)
    others, partial = _untracked(workspace, deadline)
    result["files"] += len(others)
    if tracked is None or partial:
        result["filesPartial"] = True
    return result
