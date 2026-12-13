#!/usr/bin/env python3
"""Headless Blender job builder, dynamic-thread launcher and safe script batcher.

Standard library only.  This file serves three roles without external packages:
1. Host library imported by tools, tests and the CLI to discover Blender, build
   validated ``hub_compute_daemon`` job payloads and plan compatible batches.
2. Dynamic-thread launcher (``--exec-blender``) that reads the admission-time
   ``HUB_COMPUTE_THREADS`` budget and ``os.execv``s Blender in place on the same
   PID so Policy downsizing applies to Blender's thread pool.
3. In-Blender batch runner (``--python hub_compute_blender.py -- --run-batch ...``)
   that executes compatible script tasks sequentially with scene resets, orphan
   purging, thread enforcement and live RSS worker recycling.
"""
from __future__ import annotations

import argparse
import ctypes
from dataclasses import dataclass, field
import gc
import json
import math
import os
from pathlib import Path
import re
import resource
import runpy
import shutil
import subprocess
import sys
import time
import traceback
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple
import uuid

KINDS = ("blender", "mesh", "heavy", "render", "verify", "texture", "build", "capture", "generic")
BATCHABLE_KINDS = frozenset(("blender", "mesh"))
EXIT_RECYCLED = 78
MAX_ARTIFACTS = 32
MAX_LABEL = 240
DEFAULT_MAX_TASKS_PER_WORKER = 8
DEFAULT_MAX_RSS_MB = 2048
SCRIPT = str(Path(__file__).resolve())

_MACOS_CANDIDATES = (
    "/Applications/Blender.app/Contents/MacOS/Blender",
    "~/Applications/Blender.app/Contents/MacOS/Blender",
)
_VERSION_RE = re.compile(r"Blender\s+(\d+)\.(\d+)(?:\.(\d+))?")
_TOKEN_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")


class BlenderError(RuntimeError):
    """Validation, discovery, or headless Blender orchestration failure."""


def _validate_text(value: Any, name: str, *, allow_empty: bool = False) -> str:
    if not isinstance(value, str) or "\0" in value:
        raise BlenderError(f"{name} must be a string without NUL bytes")
    if not allow_empty and not value.strip():
        raise BlenderError(f"{name} must be a nonempty string")
    return value


def _validate_int(value: Any, name: str, *, minimum: Optional[int] = None,
                  maximum: Optional[int] = None) -> int:
    if type(value) is not int:
        raise BlenderError(f"{name} must be an integer")
    if minimum is not None and value < minimum:
        raise BlenderError(f"{name} must be at least {minimum}")
    if maximum is not None and value > maximum:
        raise BlenderError(f"{name} must be at most {maximum}")
    return value


def _validate_timeout(value: Any) -> Optional[float]:
    if value is None:
        return None
    if type(value) not in (int, float) or not math.isfinite(value) or value <= 0 or value > 365 * 86400:
        raise BlenderError("timeout must be a positive finite number of seconds")
    return float(value)


def _validate_env(env: Optional[Dict[str, str]]) -> Dict[str, str]:
    if env is None:
        return {}
    if not isinstance(env, dict):
        raise BlenderError("env must be a dict of string keys and values")
    cleaned: Dict[str, str] = {}
    for key, val in env.items():
        if not isinstance(key, str) or not key or "=" in key or "\0" in key:
            raise BlenderError(f"invalid environment key: {key!r}")
        if not isinstance(val, str) or "\0" in val:
            raise BlenderError(f"invalid environment value for {key!r}")
        cleaned[key] = val
    return cleaned


def _abs_path(path: str, name: str, *, base: Optional[str] = None) -> str:
    text = _validate_text(path, name)
    expanded = os.path.expanduser(text)
    if not os.path.isabs(expanded):
        expanded = os.path.join(base or os.getcwd(), expanded)
    return os.path.abspath(expanded)


def _resolve_cwd(cwd: Optional[str]) -> str:
    path = _abs_path(cwd, "cwd") if cwd is not None else os.path.abspath(os.getcwd())
    if not os.path.isdir(path):
        raise BlenderError(f"cwd must be an existing directory: {path}")
    return path


def _clean_label(label: str) -> str:
    cleaned = " ".join(part for part in label.splitlines() if part.strip()).strip()
    cleaned = "".join(ch if ch.isprintable() else " " for ch in cleaned).strip()
    return (cleaned or "blender")[:MAX_LABEL]


def _normalize_artifacts(artifacts: Iterable[str], base: str) -> List[str]:
    seen: List[str] = []
    for item in artifacts:
        resolved = _abs_path(item, "artifact", base=base)
        if not resolved.isprintable():
            raise BlenderError(f"artifact path must be printable: {resolved!r}")
        if resolved not in seen:
            seen.append(resolved)
    if len(seen) > MAX_ARTIFACTS:
        raise BlenderError(f"at most {MAX_ARTIFACTS} artifact paths are allowed")
    return seen


def find_blender(explicit: Optional[str] = None) -> str:
    """Locate an executable headless Blender binary without running a shell."""
    if explicit is not None:
        candidate = _abs_path(explicit, "blender")
        if not os.path.isfile(candidate) or not os.access(candidate, os.X_OK):
            raise BlenderError(f"Blender executable not found or not executable: {candidate}")
        return candidate

    for env_key in ("HUB_COMPUTE_BLENDER", "VV_BLENDER"):
        env_val = os.environ.get(env_key)
        if env_val:
            candidate = _abs_path(env_val, env_key)
            if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                return candidate
            raise BlenderError(f"{env_key} does not point to an executable Blender binary: {candidate}")

    found = shutil.which("blender")
    if found and os.access(found, os.X_OK):
        return os.path.abspath(found)

    if sys.platform == "darwin":
        for raw in _MACOS_CANDIDATES:
            candidate = os.path.expanduser(raw)
            if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                return os.path.abspath(candidate)

    raise BlenderError("Blender executable not found; install Blender or set HUB_COMPUTE_BLENDER")


def probe_blender(explicit: Optional[str] = None, *, timeout: float = 10.0) -> Dict[str, Any]:
    """Return path and parsed version information for the discovered Blender binary."""
    path = find_blender(explicit)
    limit = _validate_timeout(timeout) or 10.0
    try:
        done = subprocess.run([path, "--version"], capture_output=True, text=True, timeout=limit)
    except (OSError, subprocess.SubprocessError) as exc:
        raise BlenderError(f"Failed to probe Blender at {path}: {exc}") from exc
    output = (done.stdout or "") + ("\n" + done.stderr if done.stderr else "")
    if done.returncode != 0:
        raise BlenderError(f"Blender --version exited {done.returncode}: {output.strip()[:240]}")
    first_line = next((line.strip() for line in output.splitlines() if line.strip()), "")
    match = _VERSION_RE.search(output)
    version = ".".join(p for p in match.groups() if p is not None) if match else ""
    version_tuple = [int(p) for p in match.groups() if p is not None] if match else []
    return {"path": path, "version": version, "version_tuple": version_tuple, "line": first_line}


def current_rss_mb() -> Optional[float]:
    """Best-effort live resident set size (MiB) for worker memory recycling."""
    if sys.platform == "darwin":
        try:
            lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
            lib.mach_task_self.restype = ctypes.c_uint32

            class _MachTaskBasicInfo(ctypes.Structure):
                _fields_ = [
                    ("virtual_size", ctypes.c_uint64),
                    ("resident_size", ctypes.c_uint64),
                    ("resident_size_max", ctypes.c_uint64),
                    ("user_time", ctypes.c_uint32 * 2),
                    ("system_time", ctypes.c_uint32 * 2),
                    ("policy", ctypes.c_int32),
                    ("suspend_count", ctypes.c_int32),
                ]

            info = _MachTaskBasicInfo()
            count = ctypes.c_uint32(ctypes.sizeof(info) // 4)
            # MACH_TASK_BASIC_INFO = 20
            if lib.task_info(lib.mach_task_self(), 20, ctypes.byref(info), ctypes.byref(count)) == 0:
                return round(info.resident_size / float(1 << 20), 2)
        except (OSError, AttributeError, ValueError):
            pass
    elif sys.platform.startswith("linux"):
        try:
            with open("/proc/self/statm", encoding="ascii") as handle:
                parts = handle.read().split()
            if len(parts) >= 2:
                pages = int(parts[1])
                return round(pages * os.sysconf("SC_PAGE_SIZE") / float(1 << 20), 2)
        except (OSError, ValueError, AttributeError):
            pass
    try:
        raw = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        if raw > 0:
            divisor = float(1 << 20) if sys.platform == "darwin" else 1024.0
            return round(raw / divisor, 2)
    except (OSError, ValueError):
        pass
    return None


def build_blender_argv(
    script: Optional[str] = None,
    *,
    blend: Optional[str] = None,
    python_expr: Optional[str] = None,
    script_args: Sequence[str] = (),
    threads: Optional[int] = None,
    factory_startup: bool = True,
    allow_autoexec: bool = False,
    render_frame: Optional[int] = None,
    render_anim: bool = False,
    render_start: Optional[int] = None,
    render_end: Optional[int] = None,
    render_scene: Optional[str] = None,
    render_engine: Optional[str] = None,
    render_output: Optional[str] = None,
    render_format: Optional[str] = None,
    python_exit_code: Optional[int] = 1,
    blender: Optional[str] = None,
    extra_args: Sequence[str] = (),
    base_dir: Optional[str] = None,
    check_exists: bool = False,
) -> List[str]:
    """Build a strictly ordered headless Blender argv list (no shell parsing)."""
    if render_frame is not None and render_anim:
        raise BlenderError("render_frame and render_anim are mutually exclusive")
    if render_frame is not None:
        render_frame = _validate_int(render_frame, "render_frame")
    if render_start is not None:
        render_start = _validate_int(render_start, "render_start")
    if render_end is not None:
        render_end = _validate_int(render_end, "render_end")
    if render_start is not None and render_end is not None and render_start > render_end:
        raise BlenderError("render_start must be <= render_end")
    if threads is not None:
        threads = _validate_int(threads, "threads", minimum=1, maximum=1024)
    if python_exit_code is not None:
        python_exit_code = _validate_int(python_exit_code, "python_exit_code", minimum=0, maximum=255)
    if not any((script is not None, python_expr is not None, render_frame is not None,
                render_anim, bool(extra_args))):
        raise BlenderError("Specify at least one action: script, python_expr, render_frame, render_anim or extra_args")

    extra = [_validate_text(arg, "extra_args[]", allow_empty=True) for arg in extra_args]
    if "--" in extra:
        raise BlenderError("extra_args must not contain '--'; pass script arguments via script_args")
    s_args = [_validate_text(arg, "script_args[]", allow_empty=True) for arg in script_args]

    argv: List[str] = [find_blender(blender), "--background"]
    if factory_startup:
        argv.append("--factory-startup")
    argv.append("--enable-autoexec" if allow_autoexec else "--disable-autoexec")
    if threads is not None:
        argv.extend(["--threads", str(threads)])
    if python_exit_code is not None and (script is not None or python_expr is not None or python_exit_code > 0):
        argv.extend(["--python-exit-code", str(python_exit_code)])
    if blend is not None:
        blend_abs = _abs_path(blend, "blend", base=base_dir)
        if check_exists and not os.path.isfile(blend_abs):
            raise BlenderError(f"Blend file not found: {blend}")
        argv.append(blend_abs)
    if render_scene is not None:
        scene_name = _validate_text(render_scene, "render_scene")
        if scene_name.startswith("-"):
            raise BlenderError("render_scene must not start with '-'")
        argv.extend(["-S", scene_name])
    if render_engine is not None:
        engine = _validate_text(render_engine, "render_engine")
        if not _TOKEN_RE.match(engine):
            raise BlenderError(f"invalid render_engine: {engine!r}")
        argv.extend(["-E", engine])
    if render_output is not None:
        out_path = _validate_text(render_output, "render_output")
        if not out_path.startswith("//"):
            out_path = _abs_path(out_path, "render_output", base=base_dir)
        argv.extend(["-o", out_path])
    if render_format is not None:
        fmt = _validate_text(render_format, "render_format")
        if not _TOKEN_RE.match(fmt):
            raise BlenderError(f"invalid render_format: {fmt!r}")
        argv.extend(["-F", fmt])
    if render_start is not None:
        argv.extend(["-s", str(render_start)])
    if render_end is not None:
        argv.extend(["-e", str(render_end)])
    if script is not None:
        script_abs = _abs_path(script, "script", base=base_dir)
        if check_exists and not os.path.isfile(script_abs):
            raise BlenderError(f"Blender script not found: {script}")
        argv.extend(["--python", script_abs])
    if python_expr is not None:
        argv.extend(["--python-expr", _validate_text(python_expr, "python_expr")])
    argv.extend(extra)
    if render_frame is not None:
        argv.extend(["-f", str(render_frame)])
    elif render_anim:
        argv.append("-a")
    if s_args:
        argv.append("--")
        argv.extend(s_args)
    return argv


def _strip_threads_arg(blender_argv: Sequence[str]) -> List[str]:
    """Remove any existing -t/--threads flag before '--' so dynamic injection never duplicates it."""
    out: List[str] = []
    i = 0
    after_sep = False
    args = list(blender_argv)
    while i < len(args):
        tok = args[i]
        if after_sep:
            out.append(tok)
            i += 1
            continue
        if tok == "--":
            after_sep = True
            out.append(tok)
            i += 1
            continue
        if i > 0 and tok in ("-t", "--threads"):
            i += 2
            continue
        if i > 0 and tok.startswith("--threads="):
            i += 1
            continue
        out.append(tok)
        i += 1
    return out


def _inject_threads_arg(blender_argv: Sequence[str], threads: Optional[int]) -> List[str]:
    cleaned = _strip_threads_arg(blender_argv)
    if threads is None or not cleaned:
        return cleaned
    insert_at = 2 if len(cleaned) >= 2 and cleaned[1] in ("-b", "--background") else 1
    return cleaned[:insert_at] + ["--threads", str(threads)] + cleaned[insert_at:]


def build_exec_argv(
    blender_argv: Sequence[str],
    *,
    default_threads: Optional[int] = None,
    python: Optional[str] = None,
) -> List[str]:
    """Wrap a Blender argv in the in-place ``--exec-blender`` shim to honor HUB_COMPUTE_THREADS."""
    args = [_validate_text(item, "blender_argv[]", allow_empty=True) for item in blender_argv]
    if not args or not args[0]:
        raise BlenderError("blender_argv must start with a Blender executable path")
    if default_threads is not None:
        default_threads = _validate_int(default_threads, "default_threads", minimum=1, maximum=1024)
    py = _abs_path(python, "python") if python else sys.executable
    shim = [py, "-I", "-B", SCRIPT, "--exec-blender"]
    if default_threads is not None:
        shim.extend(["--default-threads", str(default_threads)])
    shim.append("--")
    shim.extend(_strip_threads_arg(args))
    return shim


def build_job(
    kind: Optional[str] = None,
    *,
    script: Optional[str] = None,
    blend: Optional[str] = None,
    python_expr: Optional[str] = None,
    script_args: Sequence[str] = (),
    cwd: Optional[str] = None,
    label: Optional[str] = None,
    threads: Optional[int] = None,
    timeout: Optional[float] = None,
    env: Optional[Dict[str, str]] = None,
    inherit_env: bool = True,
    artifacts: Iterable[str] = (),
    dynamic_threads: bool = True,
    python: Optional[str] = None,
    factory_startup: bool = True,
    allow_autoexec: bool = False,
    render_frame: Optional[int] = None,
    render_anim: bool = False,
    render_start: Optional[int] = None,
    render_end: Optional[int] = None,
    render_scene: Optional[str] = None,
    render_engine: Optional[str] = None,
    render_output: Optional[str] = None,
    render_format: Optional[str] = None,
    python_exit_code: Optional[int] = 1,
    blender: Optional[str] = None,
    extra_args: Sequence[str] = (),
    check_exists: bool = False,
) -> Dict[str, Any]:
    """Build a ``hub_compute_daemon`` payload for a single headless Blender run."""
    resolved_kind = kind if kind is not None else ("render" if (render_frame is not None or render_anim) else "blender")
    if resolved_kind not in KINDS:
        raise BlenderError(f"Unknown compute job kind: {resolved_kind!r}")
    if threads is not None:
        threads = _validate_int(threads, "threads", minimum=1, maximum=1024)
    resolved_timeout = _validate_timeout(timeout)
    resolved_cwd = _resolve_cwd(cwd)
    resolved_env = _validate_env(env)
    resolved_env.setdefault("PYTHONDONTWRITEBYTECODE", "1")
    resolved_artifacts = _normalize_artifacts(artifacts, resolved_cwd)

    blender_argv = build_blender_argv(
        script=script,
        blend=blend,
        python_expr=python_expr,
        script_args=script_args,
        threads=None if dynamic_threads else threads,
        factory_startup=factory_startup,
        allow_autoexec=allow_autoexec,
        render_frame=render_frame,
        render_anim=render_anim,
        render_start=render_start,
        render_end=render_end,
        render_scene=render_scene,
        render_engine=render_engine,
        render_output=render_output,
        render_format=render_format,
        python_exit_code=python_exit_code,
        blender=blender,
        extra_args=extra_args,
        base_dir=resolved_cwd,
        check_exists=check_exists,
    )
    argv = build_exec_argv(blender_argv, default_threads=threads, python=python) if dynamic_threads else blender_argv

    if label is not None:
        job_label = _clean_label(_validate_text(label, "label"))
    elif script is not None:
        job_label = _clean_label(f"{resolved_kind}:{os.path.basename(script)}")
    elif blend is not None:
        job_label = _clean_label(f"{resolved_kind}:{os.path.basename(blend)}")
    else:
        job_label = _clean_label(f"{resolved_kind}:blender")

    payload: Dict[str, Any] = {
        "op": "submit",
        "kind": resolved_kind,
        "argv": argv,
        "cwd": resolved_cwd,
        "env": resolved_env,
        "inherit_env": bool(inherit_env),
        "label": job_label,
        "artifacts": resolved_artifacts,
    }
    if resolved_timeout is not None:
        payload["timeout"] = resolved_timeout
    if threads is not None:
        payload["threads"] = threads
    return payload


BLENDER_SHORTCUT_KINDS = frozenset(("blender", "mesh", "heavy", "render"))
_ISOLATING_ENV_PREFIXES = (
    "BLENDER_",
    "DYLD_",
    "LD_",
    "OMP_",
    "OPENBLAS_",
    "MKL_",
    "VECLIB_",
    "NUMEXPR_",
)
_ISOLATING_ENV_KEYS = frozenset(("OCIO", "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "PATH"))
_MAX_ARTIFACT_METADATA_BYTES = 6000


@dataclass
class BatchTask:
    """Single Blender Python task eligible for safe batching or isolated execution."""

    script: str
    blend: Optional[str] = None
    script_args: Sequence[str] = ()
    cwd: Optional[str] = None
    env: Dict[str, str] = field(default_factory=dict)
    label: Optional[str] = None
    kind: str = "blender"
    artifacts: Sequence[str] = ()
    reuse_blend: bool = False
    isolate: bool = False
    allow_autoexec: bool = False
    factory_startup: bool = True
    task_id: Optional[str] = None

    @classmethod
    def from_dict(
        cls,
        data: Dict[str, Any],
        *,
        base_dir: Optional[str] = None,
        default_kind: str = "blender",
    ) -> "BatchTask":
        if not isinstance(data, dict):
            raise BlenderError("Batch task entry must be a JSON object")
        if "script" not in data:
            raise BlenderError("Batch task entry requires a 'script' field")
        blend = data.get("blend")
        scene = data.get("scene")
        if blend is not None and scene is not None and blend != scene:
            raise BlenderError("Batch task cannot specify conflicting 'blend' and 'scene' paths")
        resolved_blend = blend if blend is not None else scene
        raw_args = data.get("script_args")
        if raw_args is None:
            raw_args = data.get("args", ())
        if isinstance(raw_args, (str, bytes)) or not isinstance(raw_args, (list, tuple)):
            raise BlenderError("Batch task 'script_args' must be a list of strings")
        raw_artifacts = data.get("artifacts", ())
        if isinstance(raw_artifacts, (str, bytes)) or not isinstance(raw_artifacts, (list, tuple)):
            raise BlenderError("Batch task 'artifacts' must be a list of paths")
        raw_cwd = data.get("cwd")
        if raw_cwd is None and base_dir is not None:
            raw_cwd = base_dir
        return cls(
            script=data["script"],
            blend=resolved_blend,
            script_args=tuple(raw_args),
            cwd=raw_cwd,
            env=dict(data.get("env") or {}),
            label=data.get("label"),
            kind=data.get("kind", default_kind),
            artifacts=tuple(raw_artifacts),
            reuse_blend=bool(data.get("reuse_blend", False)),
            isolate=bool(data.get("isolate", False)),
            allow_autoexec=bool(data.get("allow_autoexec", False)),
            factory_startup=bool(data.get("factory_startup", True)),
            task_id=data.get("task_id"),
        )

    def to_dict(self) -> Dict[str, Any]:
        return {
            "task_id": self.task_id,
            "label": self.label,
            "kind": self.kind,
            "script": self.script,
            "blend": self.blend,
            "script_args": list(self.script_args),
            "cwd": self.cwd,
            "env": dict(self.env),
            "artifacts": list(self.artifacts),
            "reuse_blend": bool(self.reuse_blend),
            "isolate": bool(self.isolate),
            "allow_autoexec": bool(self.allow_autoexec),
            "factory_startup": bool(self.factory_startup),
        }


@dataclass
class BatchPlan:
    """Validated execution plan representing one headless Blender worker invocation."""

    plan_id: str
    kind: str
    isolated: bool
    tasks: List[BatchTask]
    max_rss_mb: Optional[int] = DEFAULT_MAX_RSS_MB
    fail_fast: bool = False
    blender: Optional[str] = None
    reason: str = "compatible_batch"


def _normalize_task(
    raw: Any,
    index: int,
    *,
    base_cwd: str,
    check_exists: bool = False,
) -> BatchTask:
    if isinstance(raw, BatchTask):
        task = raw
    elif isinstance(raw, dict):
        task = BatchTask.from_dict(raw, base_dir=base_cwd)
    elif isinstance(raw, str):
        task = BatchTask(script=raw, cwd=base_cwd)
    else:
        raise BlenderError(f"tasks[{index}] must be a BatchTask, dict, or script path")

    kind = _validate_text(task.kind, f"tasks[{index}].kind")
    if kind not in KINDS:
        raise BlenderError(f"tasks[{index}].kind is unknown: {kind!r}")
    task_cwd = _resolve_cwd(task.cwd) if task.cwd is not None else base_cwd
    script = _abs_path(task.script, f"tasks[{index}].script", base=task_cwd)
    if check_exists and not os.path.isfile(script):
        raise BlenderError(f"Blender script not found: {task.script}")
    blend = _abs_path(task.blend, f"tasks[{index}].blend", base=task_cwd) if task.blend is not None else None
    if check_exists and blend is not None and not os.path.isfile(blend):
        raise BlenderError(f"Blend file not found: {task.blend}")
    if isinstance(task.script_args, (str, bytes)):
        raise BlenderError(f"tasks[{index}].script_args must be a sequence of strings")
    s_args = tuple(_validate_text(arg, f"tasks[{index}].script_args[]", allow_empty=True) for arg in task.script_args)
    env = _validate_env(task.env)
    if isinstance(task.artifacts, (str, bytes)):
        raise BlenderError(f"tasks[{index}].artifacts must be a sequence of paths")
    artifacts = tuple(_normalize_artifacts(task.artifacts, task_cwd))
    if task.task_id is not None:
        tid = _validate_text(task.task_id, f"tasks[{index}].task_id")
        if not _TOKEN_RE.match(tid):
            raise BlenderError(f"tasks[{index}].task_id must match [A-Za-z0-9][A-Za-z0-9_.-]{{0,63}}: {tid!r}")
    else:
        tid = f"task-{index + 1:03d}"
    if task.label is not None:
        label = _clean_label(_validate_text(task.label, f"tasks[{index}].label"))
    else:
        label = _clean_label(f"{kind}:{os.path.basename(script)}")
    return BatchTask(
        script=script,
        blend=blend,
        script_args=s_args,
        cwd=task_cwd,
        env=env,
        label=label,
        kind=kind,
        artifacts=artifacts,
        reuse_blend=bool(task.reuse_blend),
        isolate=bool(task.isolate),
        allow_autoexec=bool(task.allow_autoexec),
        factory_startup=bool(task.factory_startup),
        task_id=tid,
    )


def _isolation_reason(task: BatchTask) -> Optional[str]:
    if task.isolate:
        return "explicit_isolate"
    if task.kind not in BATCHABLE_KINDS:
        return f"kind_{task.kind}_isolated"
    if task.allow_autoexec:
        return "autoexec_isolated"
    if not task.factory_startup:
        return "user_startup_isolated"
    for key in task.env:
        if key in _ISOLATING_ENV_KEYS or key.startswith(_ISOLATING_ENV_PREFIXES):
            return "process_env_isolated"
    return None


def plan_batches(
    tasks: Sequence[Any],
    *,
    max_tasks_per_worker: int = DEFAULT_MAX_TASKS_PER_WORKER,
    max_rss_mb: Optional[int] = DEFAULT_MAX_RSS_MB,
    fail_fast: bool = False,
    blender: Optional[str] = None,
    cwd: Optional[str] = None,
    check_exists: bool = False,
) -> List[BatchPlan]:
    """Partition tasks into safe compatible worker batches and isolated single-task plans."""
    if isinstance(tasks, (str, bytes)) or not isinstance(tasks, Sequence) or not tasks:
        raise BlenderError("tasks must be a nonempty sequence")
    limit = _validate_int(max_tasks_per_worker, "max_tasks_per_worker", minimum=1, maximum=1000)
    rss_limit = None if max_rss_mb is None else _validate_int(max_rss_mb, "max_rss_mb", minimum=1, maximum=1024 * 1024)
    base_cwd = _resolve_cwd(cwd)

    normalized: List[BatchTask] = []
    seen_ids = set()
    for idx, raw in enumerate(tasks):
        item = _normalize_task(raw, idx, base_cwd=base_cwd, check_exists=check_exists)
        if item.task_id in seen_ids:
            raise BlenderError(f"Duplicate batch task_id: {item.task_id!r}")
        seen_ids.add(item.task_id)
        normalized.append(item)

    plans: List[BatchPlan] = []
    chunk: List[BatchTask] = []

    def next_plan_id() -> str:
        return f"batch-{len(plans) + 1:03d}-{uuid.uuid4().hex[:8]}"

    def flush_chunk() -> None:
        if not chunk:
            return
        plan_kind = "mesh" if all(t.kind == "mesh" for t in chunk) else "blender"
        reason = "single_task" if len(chunk) == 1 else "compatible_batch"
        plans.append(
            BatchPlan(
                plan_id=next_plan_id(),
                kind=plan_kind,
                isolated=False,
                tasks=list(chunk),
                max_rss_mb=rss_limit,
                fail_fast=bool(fail_fast),
                blender=blender,
                reason=reason,
            )
        )
        chunk.clear()

    total = len(normalized)
    for idx, task in enumerate(normalized):
        iso = _isolation_reason(task)
        if iso is not None:
            flush_chunk()
            plans.append(
                BatchPlan(
                    plan_id=next_plan_id(),
                    kind=task.kind,
                    isolated=True,
                    tasks=[task],
                    max_rss_mb=rss_limit,
                    fail_fast=bool(fail_fast),
                    blender=blender,
                    reason=iso,
                )
            )
            continue

        # Keep an adjacent reuse_blend run together in one worker when flushing preserves it.
        if chunk and task.reuse_blend and task.blend is not None:
            prev = chunk[-1]
            if not (prev.reuse_blend and prev.blend == task.blend):
                run_len = 1
                while idx + run_len < total and run_len < limit:
                    nxt = normalized[idx + run_len]
                    if _isolation_reason(nxt) is None and nxt.reuse_blend and nxt.blend == task.blend:
                        run_len += 1
                    else:
                        break
                if run_len >= 2 and len(chunk) + run_len > limit:
                    flush_chunk()

        chunk.append(task)
        if len(chunk) >= limit:
            flush_chunk()

    flush_chunk()
    return plans


def default_batch_dir() -> Path:
    """Default private directory for generated batch manifests and JSONL results."""
    home = Path(os.environ.get("HUB_COMPUTE_HOME") or "~/.local/state/provider-hub/compute").expanduser()
    return home / "batches"


def batch_paths(plan: BatchPlan, work_dir: str | Path) -> Tuple[Path, Path]:
    """Return deterministic (manifest_path, results_path) for a BatchPlan inside work_dir."""
    pid = _validate_text(plan.plan_id, "plan.plan_id")
    if not _TOKEN_RE.match(pid):
        raise BlenderError(f"invalid plan_id: {pid!r}")
    root = Path(_abs_path(str(work_dir), "work_dir"))
    return root / f"manifest_{pid}.json", root / f"results_{pid}.jsonl"


def write_batch_manifest(plan: BatchPlan, work_dir: str | Path) -> Tuple[Path, Path]:
    """Atomically persist a BatchPlan manifest with private 0700/0600 permissions."""
    if not plan.tasks:
        raise BlenderError("BatchPlan must contain at least one task")
    manifest_path, results_path = batch_paths(plan, work_dir)
    os.makedirs(manifest_path.parent, mode=0o700, exist_ok=True)
    try:
        os.chmod(manifest_path.parent, 0o700)
    except OSError:
        pass
    payload = {
        "version": 1,
        "plan_id": plan.plan_id,
        "kind": plan.kind,
        "isolated": bool(plan.isolated),
        "reason": plan.reason,
        "max_rss_mb": plan.max_rss_mb,
        "fail_fast": bool(plan.fail_fast),
        "tasks": [task.to_dict() for task in plan.tasks],
    }
    tmp_path = manifest_path.with_name(f".{manifest_path.name}.{os.getpid()}.tmp")
    fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_path, manifest_path)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    return manifest_path, results_path


def _collect_batch_artifacts(
    results_path: Path,
    explicit: Iterable[str],
    plan: BatchPlan,
    base_cwd: str,
) -> List[str]:
    chosen = [str(results_path)]
    for path in _normalize_artifacts(explicit, base_cwd):
        if path not in chosen:
            chosen.append(path)
    if len(chosen) > MAX_ARTIFACTS:
        raise BlenderError(f"at most {MAX_ARTIFACTS} artifact paths are allowed")
    used_bytes = len(json.dumps(chosen).encode("utf-8"))
    for task in plan.tasks:
        for item in task.artifacts:
            if len(chosen) >= MAX_ARTIFACTS:
                return chosen
            resolved = _abs_path(item, "artifact", base=task.cwd or base_cwd)
            if resolved in chosen:
                continue
            candidate_bytes = used_bytes + len(json.dumps(resolved).encode("utf-8")) + 2
            if candidate_bytes > _MAX_ARTIFACT_METADATA_BYTES:
                return chosen
            chosen.append(resolved)
            used_bytes = candidate_bytes
    return chosen


def prepare_batch_job(
    plan: BatchPlan,
    *,
    work_dir: str | Path,
    cwd: Optional[str] = None,
    threads: Optional[int] = None,
    timeout: Optional[float] = None,
    env: Optional[Dict[str, str]] = None,
    inherit_env: bool = True,
    label: Optional[str] = None,
    artifacts: Iterable[str] = (),
    dynamic_threads: bool = True,
    python: Optional[str] = None,
    blender: Optional[str] = None,
) -> Tuple[Dict[str, Any], Path, Path]:
    """Write manifest for ``plan`` and return ``(daemon_payload, manifest_path, results_path)``."""
    if not plan.tasks:
        raise BlenderError("BatchPlan must contain at least one task")
    resolved_cwd = _resolve_cwd(cwd) if cwd is not None else _resolve_cwd(plan.tasks[0].cwd)
    manifest_path, results_path = write_batch_manifest(plan, work_dir)
    single_isolated = bool(plan.isolated and len(plan.tasks) == 1)
    first = plan.tasks[0]

    merged_env = _validate_env(env)
    if single_isolated and first.env:
        combined = dict(first.env)
        combined.update(merged_env)
        merged_env = combined
    merged_env.setdefault("PYTHONDONTWRITEBYTECODE", "1")

    job_artifacts = _collect_batch_artifacts(results_path, artifacts, plan, resolved_cwd)
    if label is not None:
        job_label = _clean_label(_validate_text(label, "label"))
    elif len(plan.tasks) == 1:
        job_label = _clean_label(first.label or f"{plan.kind}:{os.path.basename(first.script)}")
    else:
        job_label = _clean_label(f"{plan.kind}:batch({len(plan.tasks)})")

    payload = build_job(
        plan.kind,
        script=SCRIPT,
        script_args=["--run-batch", str(manifest_path), "--results", str(results_path)],
        cwd=resolved_cwd,
        label=job_label,
        threads=threads,
        timeout=timeout,
        env=merged_env,
        inherit_env=inherit_env,
        artifacts=job_artifacts,
        dynamic_threads=dynamic_threads,
        python=python,
        factory_startup=first.factory_startup if single_isolated else True,
        allow_autoexec=first.allow_autoexec if single_isolated else False,
        python_exit_code=1,
        blender=blender or plan.blender,
    )
    return payload, manifest_path, results_path


def build_batch_job(
    plan: BatchPlan,
    *,
    work_dir: str | Path,
    cwd: Optional[str] = None,
    threads: Optional[int] = None,
    timeout: Optional[float] = None,
    env: Optional[Dict[str, str]] = None,
    inherit_env: bool = True,
    label: Optional[str] = None,
    artifacts: Iterable[str] = (),
    dynamic_threads: bool = True,
    python: Optional[str] = None,
    blender: Optional[str] = None,
) -> Dict[str, Any]:
    """Write manifest for ``plan`` and return the ``hub_compute_daemon`` job payload."""
    payload, _, _ = prepare_batch_job(
        plan,
        work_dir=work_dir,
        cwd=cwd,
        threads=threads,
        timeout=timeout,
        env=env,
        inherit_env=inherit_env,
        label=label,
        artifacts=artifacts,
        dynamic_threads=dynamic_threads,
        python=python,
        blender=blender,
    )
    return payload


def load_batch_tasks(
    source: str | Path,
    *,
    cwd: Optional[str] = None,
    default_kind: str = "blender",
    check_exists: bool = False,
) -> List[BatchTask]:
    """Load a list of BatchTask objects from a JSON manifest file."""
    path = Path(_abs_path(str(source), "batch", base=cwd))
    if not path.is_file():
        raise BlenderError(f"Batch manifest file not found: {path}")
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise BlenderError(f"Failed to read batch manifest {path}: {exc}") from exc
    if isinstance(raw, dict):
        entries = raw.get("tasks")
    else:
        entries = raw
    if not isinstance(entries, list) or not entries:
        raise BlenderError(f"Batch manifest {path} must contain a nonempty list of tasks")
    base_dir = _resolve_cwd(cwd) if cwd is not None else str(path.parent)
    tasks: List[BatchTask] = []
    for idx, entry in enumerate(entries):
        if isinstance(entry, str):
            task = BatchTask(script=entry, cwd=base_dir, kind=default_kind)
        elif isinstance(entry, dict):
            task = BatchTask.from_dict(entry, base_dir=base_dir, default_kind=default_kind)
        else:
            raise BlenderError(f"Batch manifest entry {idx} must be an object or script path")
        tasks.append(_normalize_task(task, idx, base_cwd=base_dir, check_exists=check_exists))
    return tasks


def load_batch_results(results_path: str | Path) -> List[Dict[str, Any]]:
    """Read per-task JSONL records produced by the in-Blender batch runner."""
    path = Path(results_path)
    if not path.is_file():
        raise BlenderError(f"Batch results file not found: {path}")
    records: List[Dict[str, Any]] = []
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        text = line.strip()
        if not text:
            continue
        try:
            obj = json.loads(text)
        except json.JSONDecodeError as exc:
            raise BlenderError(f"Malformed JSON on line {lineno} of {path}: {exc}") from exc
        if not isinstance(obj, dict):
            raise BlenderError(f"Expected JSON object on line {lineno} of {path}")
        records.append(obj)
    return records


def summarize_batch(results: Sequence[Dict[str, Any]]) -> Dict[str, Any]:
    """Aggregate per-task batch results into counts, remaining IDs, RSS and elapsed time."""
    counts = {"succeeded": 0, "failed": 0, "recycled": 0, "skipped": 0}
    remaining: List[str] = []
    failed_ids: List[str] = []
    rss_values: List[float] = []
    elapsed = 0.0
    for rec in results:
        status = str(rec.get("status") or "failed")
        if status in counts:
            counts[status] += 1
        else:
            counts["failed"] += 1
        tid = str(rec.get("task_id") or "")
        if status in ("recycled", "skipped") and tid:
            remaining.append(tid)
        if status == "failed" and tid:
            failed_ids.append(tid)
        rss = rec.get("rss_mb")
        if isinstance(rss, (int, float)) and math.isfinite(rss):
            rss_values.append(float(rss))
        dur = rec.get("elapsed_s")
        if isinstance(dur, (int, float)) and math.isfinite(dur):
            elapsed += float(dur)
    return {
        "total": len(results),
        "succeeded": counts["succeeded"],
        "failed": counts["failed"],
        "recycled": counts["recycled"],
        "skipped": counts["skipped"],
        "remaining_task_ids": remaining,
        "failed_task_ids": failed_ids,
        "peak_rss_mb": max(rss_values) if rss_values else None,
        "last_rss_mb": rss_values[-1] if rss_values else None,
        "elapsed_s": round(elapsed, 4),
    }


def remaining_plan(
    plan: BatchPlan,
    results: Sequence[Dict[str, Any]],
) -> Optional[BatchPlan]:
    """Return a follow-up BatchPlan for recycled or unrecorded tasks, or None if complete."""
    completed = {
        str(rec.get("task_id"))
        for rec in results
        if rec.get("task_id") and rec.get("status") in ("succeeded", "failed", "skipped")
    }
    pending = [task for task in plan.tasks if task.task_id not in completed]
    if not pending:
        return None
    return BatchPlan(
        plan_id=f"recycle-{uuid.uuid4().hex[:8]}",
        kind=plan.kind,
        isolated=plan.isolated,
        tasks=pending,
        max_rss_mb=plan.max_rss_mb,
        fail_fast=plan.fail_fast,
        blender=plan.blender,
        reason="recycled_continuation",
    )


# --------------------------------------------------------------------------
# CLI shortcut integration for Source/hub_compute.py

def _int_arg(text: str) -> int:
    try:
        return int(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"expected an integer, got {text!r}")


def _pos_int_arg(text: str) -> int:
    value = _int_arg(text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return value


def _nonneg_int_arg(text: str) -> int:
    value = _int_arg(text)
    if value < 0:
        raise argparse.ArgumentTypeError("must be 0 or greater")
    return value


def add_cli_arguments(parser: argparse.ArgumentParser) -> None:
    """Register headless Blender, render and script-batching flags on submit/run."""
    group = parser.add_argument_group("blender and render shortcuts")
    group.add_argument("--script", action="append", default=[], metavar="PATH",
                       help="blender: Python script to run (repeat to batch compatible scripts)")
    group.add_argument("--blend", metavar="PATH",
                       help="blender/render: .blend scene file to open")
    group.add_argument("--scene", metavar="PATH",
                       help="render/blender: alias for --blend (.blend file path)")
    group.add_argument("--scene-name", metavar="NAME",
                       help="blender/render: active Blender scene datablock (-S)")
    group.add_argument("--python-expr", metavar="EXPR",
                       help="blender: inline Python expression to execute headlessly")
    group.add_argument("--blender", metavar="PATH",
                       help="blender/render: explicit Blender executable path")
    group.add_argument("--frame", type=_int_arg, metavar="N",
                       help="render: render a single frame (-f N)")
    group.add_argument("--anim", action="store_true",
                       help="render: render the animation frame range (-a)")
    group.add_argument("--frame-start", type=_int_arg, metavar="N",
                       help="render: start frame (-s N)")
    group.add_argument("--frame-end", type=_int_arg, metavar="N",
                       help="render: end frame (-e N)")
    group.add_argument("--engine", metavar="NAME",
                       help="render: Blender render engine (-E, e.g. CYCLES)")
    group.add_argument("--render-output", metavar="PATH",
                       help="render: output path or // blend-relative pattern (-o)")
    group.add_argument("--render-format", metavar="FMT",
                       help="render: output format (-F, e.g. PNG, OPEN_EXR)")
    group.add_argument("--allow-autoexec", action="store_true",
                       help="blender: allow .blend auto-executed scripts (disables batching)")
    group.add_argument("--no-factory-startup", action="store_true",
                       help="blender: keep user Blender startup prefs (disables batching)")
    group.add_argument("--batch", metavar="JSON",
                       help="blender: JSON manifest of script tasks to batch safely")
    group.add_argument("--batch-dir", metavar="DIR",
                       help="blender: folder for generated batch manifests and JSONL results")
    group.add_argument("--max-tasks", type=_pos_int_arg, metavar="N",
                       help="blender batch: max compatible tasks per worker (default: %d)" % DEFAULT_MAX_TASKS_PER_WORKER)
    group.add_argument("--max-rss-mb", type=_nonneg_int_arg, metavar="MB",
                       help="blender batch: recycle worker at live RSS MiB (default: %d; 0 disables)" % DEFAULT_MAX_RSS_MB)
    group.add_argument("--fail-fast", action="store_true",
                       help="blender batch: stop remaining tasks in a batch after first failure")
    group.add_argument("--reuse-blend", action="store_true",
                       help="blender batch: reuse loaded .blend across adjacent tasks on same file")
    group.add_argument("--isolate", action="store_true",
                       help="blender batch: isolate each script in its own Blender process")


def has_cli_shortcut(args: argparse.Namespace) -> bool:
    """True when any Blender, render or batch shortcut flag was supplied."""
    if getattr(args, "script", None):
        return True
    for key in (
        "blend", "scene", "scene_name", "python_expr", "blender",
        "frame", "frame_start", "frame_end", "engine", "render_output",
        "render_format", "batch", "batch_dir", "max_tasks", "max_rss_mb",
    ):
        if getattr(args, key, None) is not None:
            return True
    for flag in ("anim", "allow_autoexec", "no_factory_startup", "fail_fast", "reuse_blend", "isolate"):
        if getattr(args, flag, False):
            return True
    return False


def expand_cli_shortcut(
    args: argparse.Namespace,
    trailing: Optional[Sequence[str]],
    *,
    cwd: str,
    env: Dict[str, str],
    inherit_env: bool = True,
) -> List[Tuple[Dict[str, Any], Optional[Dict[str, Any]]]]:
    """Expand Blender/render/batch CLI flags into one or more ``(daemon_payload, batch_meta)`` pairs."""
    if args.kind not in BLENDER_SHORTCUT_KINDS:
        raise BlenderError("Blender/render flags apply only to KIND blender, mesh, heavy or render")

    blend_arg = getattr(args, "blend", None)
    scene_arg = getattr(args, "scene", None)
    if blend_arg is not None and scene_arg is not None:
        if _abs_path(blend_arg, "blend", base=cwd) != _abs_path(scene_arg, "scene", base=cwd):
            raise BlenderError("--blend and --scene cannot specify different files")
    blend_path = blend_arg if blend_arg is not None else scene_arg

    scripts = list(getattr(args, "script", None) or [])
    trailing_args = list(trailing or ())
    batch_flags = any((
        getattr(args, "batch", None) is not None,
        getattr(args, "batch_dir", None) is not None,
        getattr(args, "max_tasks", None) is not None,
        getattr(args, "max_rss_mb", None) is not None,
        bool(getattr(args, "fail_fast", False)),
        bool(getattr(args, "reuse_blend", False)),
        bool(getattr(args, "isolate", False)),
    ))
    render_flags = any((
        getattr(args, "frame", None) is not None,
        bool(getattr(args, "anim", False)),
        getattr(args, "frame_start", None) is not None,
        getattr(args, "frame_end", None) is not None,
        getattr(args, "scene_name", None) is not None,
        getattr(args, "engine", None) is not None,
        getattr(args, "render_output", None) is not None,
        getattr(args, "render_format", None) is not None,
    ))
    is_batch = (getattr(args, "batch", None) is not None) or (len(scripts) > 1) or (len(scripts) == 1 and batch_flags)

    if is_batch:
        if getattr(args, "batch", None) is not None and (
            scripts or getattr(args, "python_expr", None) is not None or blend_path is not None
            or render_flags or trailing_args
        ):
            raise BlenderError(
                "--batch cannot be combined with --script, --blend/--scene, --python-expr, render flags, or '--' args"
            )
        if len(scripts) > 1 and (getattr(args, "python_expr", None) is not None or render_flags):
            raise BlenderError("multiple --script values (batch mode) cannot be combined with --python-expr or render flags")

        if getattr(args, "batch", None) is not None:
            tasks = load_batch_tasks(args.batch, cwd=cwd, default_kind=args.kind, check_exists=True)
            if getattr(args, "isolate", False):
                for task in tasks:
                    task.isolate = True
            if getattr(args, "reuse_blend", False):
                for task in tasks:
                    task.reuse_blend = True
            if getattr(args, "allow_autoexec", False):
                for task in tasks:
                    task.allow_autoexec = True
            if getattr(args, "no_factory_startup", False):
                for task in tasks:
                    task.factory_startup = False
        else:
            tasks = [
                BatchTask(
                    script=script_path,
                    blend=blend_path,
                    script_args=tuple(trailing_args),
                    cwd=cwd,
                    env=dict(env),
                    kind=args.kind,
                    reuse_blend=bool(getattr(args, "reuse_blend", False)),
                    isolate=bool(getattr(args, "isolate", False)),
                    allow_autoexec=bool(getattr(args, "allow_autoexec", False)),
                    factory_startup=not bool(getattr(args, "no_factory_startup", False)),
                )
                for script_path in scripts
            ]

        max_tasks = args.max_tasks if getattr(args, "max_tasks", None) is not None else DEFAULT_MAX_TASKS_PER_WORKER
        raw_rss = getattr(args, "max_rss_mb", None)
        max_rss_mb = None if raw_rss == 0 else (raw_rss if raw_rss is not None else DEFAULT_MAX_RSS_MB)
        plans = plan_batches(
            tasks,
            max_tasks_per_worker=max_tasks,
            max_rss_mb=max_rss_mb,
            fail_fast=bool(getattr(args, "fail_fast", False)),
            blender=getattr(args, "blender", None),
            cwd=cwd,
            check_exists=True,
        )
        batch_dir = (
            Path(_abs_path(args.batch_dir, "batch_dir", base=cwd))
            if getattr(args, "batch_dir", None) is not None
            else default_batch_dir()
        )
        expanded: List[Tuple[Dict[str, Any], Optional[Dict[str, Any]]]] = []
        for idx, plan in enumerate(plans, start=1):
            plan_label = (
                f"{args.label} [{idx}/{len(plans)}]"
                if (getattr(args, "label", None) and len(plans) > 1)
                else getattr(args, "label", None)
            )
            payload, manifest_path, results_path = prepare_batch_job(
                plan,
                work_dir=batch_dir,
                cwd=cwd,
                threads=getattr(args, "threads", None),
                timeout=getattr(args, "timeout", None),
                env=env,
                inherit_env=inherit_env,
                label=plan_label,
                artifacts=getattr(args, "artifact", None) or (),
                blender=getattr(args, "blender", None),
            )
            meta = {
                "plan_id": plan.plan_id,
                "manifest": str(manifest_path),
                "results": str(results_path),
                "tasks": len(plan.tasks),
                "isolated": plan.isolated,
                "reason": plan.reason,
            }
            expanded.append((payload, meta))
        return expanded

    if batch_flags:
        raise BlenderError("batch flags require --batch MANIFEST or --script PATH")

    script = scripts[0] if scripts else None
    python_expr = getattr(args, "python_expr", None)
    render_frame = getattr(args, "frame", None)
    render_anim = bool(getattr(args, "anim", False))
    frame_start = getattr(args, "frame_start", None)
    frame_end = getattr(args, "frame_end", None)

    if script is None and python_expr is None and render_frame is None and not render_anim:
        if args.kind == "render" or render_flags:
            if blend_path is None:
                raise BlenderError("render requires --scene/--blend, --script, or --python-expr")
            if frame_start is not None or frame_end is not None:
                render_anim = True
            else:
                render_frame = 1
        else:
            raise BlenderError("specify --script, --python-expr, --batch, or render flags (--frame/--anim)")

    artifacts = list(getattr(args, "artifact", None) or [])
    render_output = getattr(args, "render_output", None)
    if render_output is not None and not render_output.startswith("//"):
        resolved_out = _abs_path(render_output, "render_output", base=cwd)
        artifact_path = os.path.dirname(resolved_out) if "#" in os.path.basename(resolved_out) else resolved_out
        if artifact_path and artifact_path not in artifacts:
            artifacts.append(artifact_path)

    payload = build_job(
        args.kind,
        script=script,
        blend=blend_path,
        python_expr=python_expr,
        script_args=trailing_args,
        cwd=cwd,
        label=getattr(args, "label", None),
        threads=getattr(args, "threads", None),
        timeout=getattr(args, "timeout", None),
        env=env,
        inherit_env=inherit_env,
        artifacts=artifacts,
        factory_startup=not bool(getattr(args, "no_factory_startup", False)),
        allow_autoexec=bool(getattr(args, "allow_autoexec", False)),
        render_frame=render_frame,
        render_anim=render_anim,
        render_start=frame_start,
        render_end=frame_end,
        render_scene=getattr(args, "scene_name", None),
        render_engine=getattr(args, "engine", None),
        render_output=render_output,
        render_format=getattr(args, "render_format", None),
        blender=getattr(args, "blender", None),
        check_exists=True,
    )
    return [(payload, None)]


# --------------------------------------------------------------------------
# Runtime modes: --exec-blender, --run-batch (in Blender), --probe

def _parse_env_threads() -> Optional[int]:
    raw = os.environ.get("HUB_COMPUTE_THREADS")
    if not raw:
        return None
    try:
        value = int(raw.strip())
    except ValueError:
        return None
    return value if 1 <= value <= 1024 else None


def _exec_blender(args: Sequence[str]) -> int:
    """Replace this process in place with Blender using the admission-time thread budget."""
    if "--" not in args:
        print("hub_compute_blender --exec-blender requires '-- <blender argv...>'", file=sys.stderr)
        return 2
    sep = args.index("--")
    opts = list(args[:sep])
    blender_argv = list(args[sep + 1 :])
    default_threads: Optional[int] = None
    i = 0
    while i < len(opts):
        tok = opts[i]
        if tok == "--default-threads":
            if i + 1 >= len(opts):
                print("hub_compute_blender: --default-threads requires an integer", file=sys.stderr)
                return 2
            try:
                default_threads = _validate_int(int(opts[i + 1]), "default_threads", minimum=1, maximum=1024)
            except (ValueError, BlenderError) as exc:
                print(f"hub_compute_blender: {exc}", file=sys.stderr)
                return 2
            i += 2
        else:
            print(f"hub_compute_blender: unknown --exec-blender option: {tok}", file=sys.stderr)
            return 2
    if not blender_argv or not blender_argv[0]:
        print("hub_compute_blender: empty Blender command after '--'", file=sys.stderr)
        return 2
    threads = _parse_env_threads()
    if threads is None:
        threads = default_threads
    final_argv = _inject_threads_arg(blender_argv, threads)
    sys.stdout.flush()
    sys.stderr.flush()
    try:
        os.execv(final_argv[0], final_argv)
    except OSError as exc:
        print(f"hub_compute_blender: failed to exec {final_argv[0]}: {exc}", file=sys.stderr)
        return 127
    return 127  # unreachable


def _apply_blender_threads(bpy_mod: Any, threads: Optional[int]) -> None:
    if threads is None:
        return
    for scene in getattr(bpy_mod.data, "scenes", ()):
        try:
            scene.render.threads_mode = "FIXED"
            scene.render.threads = threads
        except Exception:
            pass


def _purge_blender_orphans(bpy_mod: Any) -> None:
    gc.collect()
    purge = getattr(bpy_mod.data, "orphans_purge", None)
    if callable(purge):
        try:
            purge(do_local_ids=True, do_linked_ids=True, do_recursive=True)
        except TypeError:
            try:
                purge(do_recursive=True)
            except TypeError:
                purge()
    gc.collect()


def _reset_blender_scene(bpy_mod: Any, threads: Optional[int]) -> None:
    bpy_mod.ops.wm.read_factory_settings(use_empty=True)
    _purge_blender_orphans(bpy_mod)
    _apply_blender_threads(bpy_mod, threads)


def _run_batch(manifest_path: str, results_path: str) -> int:
    """Execute a BatchPlan manifest inside headless Blender with cleanup & RSS recycling."""
    sys.dont_write_bytecode = True
    try:
        import bpy  # type: ignore[import-not-found]
    except Exception as exc:
        print(f"hub_compute_blender: --run-batch must execute inside Blender ({exc})", file=sys.stderr)
        return 2

    manifest = json.loads(Path(manifest_path).read_text(encoding="utf-8"))
    plan_id = str(manifest.get("plan_id") or "")
    tasks = list(manifest.get("tasks") or [])
    max_rss_mb = manifest.get("max_rss_mb")
    fail_fast = bool(manifest.get("fail_fast", False))
    budget_threads = _parse_env_threads()

    results_file = Path(results_path)
    os.makedirs(results_file.parent, mode=0o700, exist_ok=True)

    loaded_blend: Optional[str] = None
    previous_clean = False
    had_failure = False
    first_error_code = 0
    recycled = False
    stop_remaining = False

    fd = os.open(str(results_file), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as out:
        def emit(record: Dict[str, Any]) -> None:
            out.write(json.dumps(record, sort_keys=True) + "\n")
            out.flush()

        for idx, task in enumerate(tasks):
            task_id = str(task.get("task_id") or f"task-{idx + 1:03d}")
            label = str(task.get("label") or task_id)
            script_path = str(task["script"])
            target_blend = task.get("blend")

            if stop_remaining:
                emit({
                    "task_id": task_id,
                    "label": label,
                    "script": script_path,
                    "blend": target_blend,
                    "status": "recycled" if recycled else "skipped",
                    "exit_code": EXIT_RECYCLED if recycled else None,
                    "elapsed_s": 0.0,
                    "rss_mb": current_rss_mb(),
                    "reused_blend": False,
                    "error": "worker_recycled_rss" if recycled else "fail_fast",
                })
                continue

            started = time.monotonic()
            status = "succeeded"
            exit_code = 0
            error = ""
            reused_blend = False
            want_reuse = bool(
                task.get("reuse_blend")
                and target_blend
                and loaded_blend == target_blend
                and previous_clean
            )

            saved_argv = list(sys.argv)
            saved_cwd = os.getcwd()
            saved_path = list(sys.path)
            saved_env = dict(os.environ)
            try:
                if want_reuse:
                    reused_blend = True
                    _apply_blender_threads(bpy, budget_threads)
                else:
                    if task.get("factory_startup", True) or idx > 0:
                        _reset_blender_scene(bpy, budget_threads)
                    loaded_blend = None
                    if target_blend:
                        bpy.ops.wm.open_mainfile(
                            filepath=target_blend,
                            load_ui=False,
                            use_scripts=bool(task.get("allow_autoexec", False)),
                        )
                        loaded_blend = target_blend
                        _apply_blender_threads(bpy, budget_threads)

                task_cwd = task.get("cwd")
                if task_cwd and os.path.isdir(task_cwd):
                    os.chdir(task_cwd)
                script_dir = os.path.dirname(script_path)
                if script_dir and script_dir not in sys.path:
                    sys.path.insert(0, script_dir)
                for key, val in (task.get("env") or {}).items():
                    os.environ[str(key)] = str(val)
                os.environ["HUB_COMPUTE_BATCH_TASK_ID"] = task_id
                if plan_id:
                    os.environ["HUB_COMPUTE_BATCH_PLAN_ID"] = plan_id
                blender_bin = getattr(bpy.app, "binary_path", "") or saved_argv[0]
                sys.argv = [
                    blender_bin,
                    "--background",
                    "--python",
                    script_path,
                    "--",
                    *[str(arg) for arg in (task.get("script_args") or ())],
                ]
                runpy.run_path(script_path, run_name="__main__")
            except SystemExit as exc:
                code = exc.code
                if code is None or code == 0:
                    status = "succeeded"
                    exit_code = 0
                elif isinstance(code, int):
                    status = "failed"
                    exit_code = code
                    error = f"SystemExit({code})"
                else:
                    status = "failed"
                    exit_code = 1
                    error = str(code)[:500]
            except Exception as exc:
                status = "failed"
                exit_code = 1
                error = f"{type(exc).__name__}: {exc}"[:500]
                traceback.print_exc(file=sys.stderr)
            finally:
                sys.argv = saved_argv
                try:
                    os.chdir(saved_cwd)
                except OSError:
                    pass
                sys.path[:] = saved_path
                for key in list(os.environ):
                    if key not in saved_env:
                        del os.environ[key]
                for key, val in saved_env.items():
                    os.environ[key] = val

            task_rss_mb = current_rss_mb()
            has_next = idx + 1 < len(tasks)
            next_reuses = bool(
                has_next
                and status == "succeeded"
                and loaded_blend
                and tasks[idx + 1].get("reuse_blend")
                and tasks[idx + 1].get("blend") == loaded_blend
            )
            if status != "succeeded":
                had_failure = True
                previous_clean = False
                loaded_blend = None
                if first_error_code == 0:
                    first_error_code = exit_code if 1 <= exit_code <= 255 else 1
                if has_next and not fail_fast:
                    _reset_blender_scene(bpy, budget_threads)
                else:
                    _purge_blender_orphans(bpy)
            else:
                previous_clean = True
                if next_reuses:
                    gc.collect()
                elif has_next:
                    _reset_blender_scene(bpy, budget_threads)
                    loaded_blend = None
                else:
                    _purge_blender_orphans(bpy)

            rss_mb = current_rss_mb()
            elapsed_s = round(time.monotonic() - started, 4)
            emit({
                "task_id": task_id,
                "label": label,
                "script": script_path,
                "blend": target_blend,
                "status": status,
                "exit_code": exit_code,
                "elapsed_s": elapsed_s,
                "task_rss_mb": task_rss_mb,
                "rss_mb": rss_mb,
                "reused_blend": reused_blend,
                "error": error,
            })

            if has_next:
                if status != "succeeded" and fail_fast:
                    stop_remaining = True
                elif max_rss_mb is not None and rss_mb is not None and rss_mb >= max_rss_mb:
                    recycled = True
                    stop_remaining = True

    if had_failure:
        return first_error_code if 1 <= first_error_code <= 255 else 1
    if recycled:
        return EXIT_RECYCLED
    return 0


def main(argv: Optional[Sequence[str]] = None) -> int:
    """Entry point for ``--exec-blender``, ``--run-batch`` (inside Blender) and ``--probe``."""
    sys.dont_write_bytecode = True
    if argv is None:
        raw = sys.argv[1:]
        if raw and raw[0] == "--exec-blender":
            args = list(raw)
        elif "--" in raw:
            tail = raw[raw.index("--") + 1 :]
            args = list(tail) if tail and tail[0] in ("--run-batch", "--probe") else list(raw)
        else:
            args = list(raw)
    else:
        args = list(argv)

    if not args:
        print(
            "Usage: hub_compute_blender.py "
            "[--probe [--blender PATH] [--json] | --exec-blender ... | --run-batch MANIFEST --results JSONL]",
            file=sys.stderr,
        )
        return 2

    mode = args[0]
    if mode == "--exec-blender":
        return _exec_blender(args[1:])
    if mode == "--run-batch":
        manifest_path: Optional[str] = None
        results_path: Optional[str] = None
        i = 1
        while i < len(args):
            tok = args[i]
            if tok == "--results":
                if i + 1 >= len(args):
                    print("hub_compute_blender: --results requires a path", file=sys.stderr)
                    return 2
                results_path = args[i + 1]
                i += 2
            elif manifest_path is None and not tok.startswith("-"):
                manifest_path = tok
                i += 1
            else:
                print(f"hub_compute_blender: unexpected --run-batch argument: {tok}", file=sys.stderr)
                return 2
        if not manifest_path or not results_path:
            print("hub_compute_blender: --run-batch requires MANIFEST and --results JSONL", file=sys.stderr)
            return 2
        return _run_batch(manifest_path, results_path)
    if mode == "--probe":
        blender_path: Optional[str] = None
        as_json = False
        i = 1
        while i < len(args):
            tok = args[i]
            if tok == "--blender" and i + 1 < len(args):
                blender_path = args[i + 1]
                i += 2
            elif tok == "--json":
                as_json = True
                i += 1
            else:
                print(f"hub_compute_blender: unexpected --probe argument: {tok}", file=sys.stderr)
                return 2
        try:
            info = probe_blender(blender_path)
        except BlenderError as exc:
            if as_json:
                print(json.dumps({"ok": False, "error": str(exc)}))
            else:
                print(f"hub_compute_blender: {exc}", file=sys.stderr)
            return 1
        if as_json:
            print(json.dumps({"ok": True, **info}, sort_keys=True))
        else:
            print(f"{info['path']} ({info['version'] or info['line']})")
        return 0

    print(f"hub_compute_blender: unknown mode: {mode}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    _rc = main()
    if _rc != 0 or "bpy" not in sys.modules:
        sys.exit(_rc)
