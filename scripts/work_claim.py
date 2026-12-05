#!/usr/bin/env python3
"""Write or remove a manual work marker, so the format never has to be prose.

  python3 scripts/work_claim.py claim --slug my-task --pid <session-host-pid> \
      --note "what I am doing" -- Source/thing.py Source/test_thing.py
  python3 scripts/work_claim.py claim --slug my-task --renew     # re-stamp both timestamps
  python3 scripts/work_claim.py release --slug my-task

The lease is always the ceiling (work_guard.MAX_LEASE_MS) and re-stamping
rewrites both `started` and `expires`. Identity is `--pid` (a long-lived
session host that is an ancestor of git) or `$TASKWRAITH_LOCK_OWNER_ID`,
read from the environment and never invented. Anything else is refused: a
marker with no identity cannot be recognised as yours.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import work_guard  # noqa: E402

SLUG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$")


def _root() -> Path:
    out = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    if out.returncode != 0:
        raise SystemExit("not inside a git checkout")
    return Path(out.stdout.strip())


def marker_name(slug: str) -> str:
    if not SLUG_RE.match(slug) or slug.startswith("taskwraith-"):
        raise SystemExit(f"bad slug {slug!r}: [A-Za-z0-9_-], and 'taskwraith-*' is reserved for the runtime")
    return f".WORK-IN-PROGRESS-{slug}.md"


def render(*, session: str, agent: str, pid: int | None, owner_id: str | None,
           now: datetime, paths: list[str], note: str) -> str:
    lease = timedelta(milliseconds=work_guard.MAX_LEASE_MS)
    fmt = "%Y-%m-%dT%H:%M:%SZ"
    lines = ["---", f"session: {session}", f"agent: {agent}"]
    if owner_id:
        lines.append(f"lockOwnerId: {owner_id}")
    if pid:
        lines.append(f"pid: {pid}")
    lines += [f"started: {now.strftime(fmt)}", f"expires: {(now + lease).strftime(fmt)}", "paths:"]
    lines += [f"  - {p}" for p in paths]
    lines += ["---", note.strip() or "work in progress"]
    return "\n".join(lines) + "\n"


def cmd_claim(args: argparse.Namespace) -> int:
    root = _root()
    name = marker_name(args.slug)
    target = root / name
    paths = list(args.paths)
    if args.renew:
        old = work_guard.parse_marker(str(root), name)
        if not old:
            raise SystemExit(f"{name} is missing or unreadable; nothing to renew")
        paths = paths or old["paths"]
        args.pid = args.pid or old["pid"]
        owner = old["lockOwnerId"]
        session = old["session"] or args.slug
    else:
        owner = os.environ.get("TASKWRAITH_LOCK_OWNER_ID") or None
        session = args.session or args.slug
        if target.exists():
            raise SystemExit(f"{name} already exists; use --renew or pick another slug")
    if not paths:
        raise SystemExit("name the paths you will edit (after --)")
    for p in paths:
        if p in (".", "./", "/", "") or p.startswith("/") or ".." in Path(p).parts:
            raise SystemExit(f"refusing broad or escaping claim path {p!r}")
    if not args.pid and not owner:
        raise SystemExit("no identity: pass --pid <session-host pid> or run where TASKWRAITH_LOCK_OWNER_ID is set")
    if args.pid and not work_guard.pid_alive(args.pid):
        raise SystemExit(f"pid {args.pid} is not alive; a dead pid decays the claim immediately")
    text = render(session=session, agent=args.agent, pid=args.pid, owner_id=owner,
                  now=datetime.now(timezone.utc), paths=paths, note=args.note)
    target.write_text(text, encoding="utf-8")
    print(f"{name}: {len(paths)} path(s), lease {work_guard.MAX_LEASE_MS // 60000} min")
    return 0


def cmd_release(args: argparse.Namespace) -> int:
    root = _root()
    name = marker_name(args.slug)
    try:
        (root / name).unlink()
    except FileNotFoundError:
        raise SystemExit(f"{name} not found")
    print(f"released {name}")
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("claim")
    c.add_argument("--slug", required=True)
    c.add_argument("--pid", type=int)
    c.add_argument("--agent", default="agent")
    c.add_argument("--session")
    c.add_argument("--note", default="")
    c.add_argument("--renew", action="store_true")
    c.add_argument("paths", nargs="*")
    r = sub.add_parser("release")
    r.add_argument("--slug", required=True)
    args = ap.parse_args(argv)
    return cmd_claim(args) if args.cmd == "claim" else cmd_release(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
