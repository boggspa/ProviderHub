"""``hub-compute submit|run verify --asset ... --out ...``: the vv command.

The job runs ``vv check ASSET --out OUT`` with absolute paths resolved from the
caller's working directory, so the daemon can start it from anywhere.  OUT is
also recorded as an artifact, which is how ``get``, ``jobs`` and the Compute
inspector show where the report went.  Standard library only.
"""
from __future__ import annotations

import os
from typing import List, Optional, Sequence, Tuple

DEFAULT_VV = "~/.agents/skills/visual-verify/scripts/vv"


class VerifyError(ValueError):
    """Bad --asset, --out, --vv or extra vv arguments (a usage error)."""


def find_vv(explicit: Optional[str] = None) -> str:
    """Absolute path of the visual-verify launcher, checked at submit time."""
    path = os.path.abspath(os.path.expanduser(explicit or DEFAULT_VV))
    if not os.path.isfile(path) or not os.access(path, os.X_OK):
        raise VerifyError("visual-verify launcher not found or not executable: "
                          "%s (use --vv PATH)" % path)
    return path


def verify_job(asset: str, out: str, *, cwd: str, vv: Optional[str] = None,
               extra: Sequence[str] = ()) -> Tuple[List[str], List[str]]:
    """Return ``(argv, artifacts)``.  Every path is absolute and relative to ``cwd``."""
    if not asset or not out:
        raise VerifyError("verify needs a non-empty --asset and --out")
    if any(arg == "--out" or arg.startswith("--out=") for arg in extra):
        raise VerifyError("give the report folder with --out before '--', not after it")
    source = os.path.abspath(os.path.join(cwd, os.path.expanduser(asset)))
    if not os.path.exists(source):
        raise VerifyError("no such asset: %s" % asset)
    target = os.path.abspath(os.path.join(cwd, os.path.expanduser(out)))
    argv = [find_vv(vv), "check", source, "--out", target, *extra]
    return argv, [target]
