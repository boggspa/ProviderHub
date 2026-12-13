#!/usr/bin/env python3
"""``hub-compute``: command line for the shared Provider Hub compute daemon.

Query commands (status, jobs, get, log, pause, resume, cancel, wait, stop)
never start the daemon.  ``submit`` queues a job and returns its id; ``run``
is the synchronous, transparent form used by terminals and tools such as
visual-verify: it inherits cwd/env/stdio, returns the child's exit code and
leaves scheduling to the daemon (``hub_compute_daemon.run_foreground``).

Inside a compute job (``HUB_COMPUTE_ACTIVE=1``) ``run`` executes the command
directly, so a job can never wait on the queue it is holding a slot in.

Only the standard library is used.  The daemon module is imported lazily so
usage errors, ``install`` and the nested ``run`` never need it.
"""
from __future__ import annotations

import argparse
import importlib
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

try:
    import hub_compute_blender
except ImportError:  # pragma: no cover - packaged without optional blender helper
    hub_compute_blender = None  # type: ignore[assignment]
import hub_compute_verify

DEFAULT_KINDS = ("blender", "mesh", "heavy", "render", "verify",
                 "texture", "build", "capture", "generic")
DEFAULT_TERMINAL = frozenset(
    {"succeeded", "failed", "cancelled", "timed_out", "interrupted"})

EXIT_USAGE = 2
EXIT_NOT_RUNNING = 3
EXIT_UNAVAILABLE = 69      # EX_UNAVAILABLE: daemon unreachable / unusable
EXIT_TEMPFAIL = 75         # interrupted job
EXIT_TIMEOUT = 124         # job timed out / wait timed out (as timeout(1))
EXIT_CANNOT_EXEC = 126
EXIT_NOT_FOUND = 127
EXIT_CANCELLED = 130

_UNREACHABLE_HINTS = ("not running", "connection refused", "no such file",
                      "unreachable", "cannot connect", "could not connect",
                      "timed out connecting", "failed to start")

_daemon_override: Any = None


class CliError(Exception):
    def __init__(self, code: int, message: str, *, unreachable: bool = False):
        super().__init__(message)
        self.code = code
        self.message = message
        self.unreachable = unreachable


def set_daemon(module: Any) -> None:
    """Inject a daemon module (tests); ``None`` restores the real import."""
    global _daemon_override
    _daemon_override = module


def load_daemon() -> Any:
    if _daemon_override is not None:
        return _daemon_override
    try:
        return importlib.import_module("hub_compute_daemon")
    except ImportError as exc:
        raise CliError(EXIT_UNAVAILABLE,
                       "hub-compute: daemon module unavailable (%s)" % exc)


def terminal_states() -> frozenset:
    try:
        return frozenset(getattr(load_daemon(), "TERMINAL", DEFAULT_TERMINAL))
    except CliError:
        return DEFAULT_TERMINAL


def _is_unreachable(mod: Any, exc: BaseException) -> bool:
    cls = getattr(mod, "ComputeUnavailable", None)
    if cls is not None and isinstance(exc, cls):
        return True
    if isinstance(exc, (ConnectionError, FileNotFoundError)):
        return True
    text = str(exc).lower()
    return any(hint in text for hint in _UNREACHABLE_HINTS)


def daemon_call(payload: Dict[str, Any], *, autostart: bool,
                timeout: float = 5.0) -> Dict[str, Any]:
    mod = load_daemon()
    err_type = getattr(mod, "ComputeError", RuntimeError)
    try:
        reply = mod.request(payload, autostart=autostart, timeout=timeout)
    except (err_type, OSError) as exc:
        if _is_unreachable(mod, exc):
            code = EXIT_UNAVAILABLE if autostart else EXIT_NOT_RUNNING
            raise CliError(code, "hub-compute: daemon unavailable (%s)" % exc,
                           unreachable=True)
        raise CliError(1, "hub-compute: %s" % exc)
    if not isinstance(reply, dict):
        raise CliError(1, "hub-compute: unexpected daemon reply")
    return reply


# --------------------------------------------------------------------------
# helpers

def split_dashdash(argv: Sequence[str]) -> Tuple[List[str], Optional[List[str]]]:
    argv = list(argv)
    if "--" in argv:
        i = argv.index("--")
        return argv[:i], argv[i + 1:]
    return argv, None


def exit_code_for_job(job: Dict[str, Any]) -> int:
    status = job.get("status")
    code = job.get("exit_code")
    if status == "succeeded":
        return 0
    if status == "failed":
        if isinstance(code, int) and code != 0:
            return code if code > 0 else 128 - code
        return 1
    if status == "cancelled":
        return EXIT_CANCELLED
    if status == "timed_out":
        return EXIT_TIMEOUT
    if status == "interrupted":
        return EXIT_TEMPFAIL
    return 1


def _duration(job: Dict[str, Any], now: float) -> str:
    started = job.get("started") or job.get("submitted")
    if not started:
        return "-"
    end = job.get("ended") or now
    secs = max(0.0, float(end) - float(started))
    if secs < 60:
        return "%.1fs" % secs
    if secs < 3600:
        return "%dm%02ds" % (secs // 60, secs % 60)
    return "%dh%02dm" % (secs // 3600, (secs % 3600) // 60)


def format_job_line(job: Dict[str, Any], now: float) -> str:
    return "%s  %-11s %-8s %8s  %s" % (
        job.get("id", "?"), job.get("status", "?"), job.get("kind", "?"),
        _duration(job, now), job.get("label") or " ".join(
            str(a) for a in (job.get("argv") or [])[:3]) or "")


def format_job_detail(job: Dict[str, Any]) -> str:
    lines = []
    for key in ("id", "kind", "label", "status", "exit_code", "threads", "pid",
                "cwd", "error"):
        value = job.get(key)
        if value not in (None, ""):
            lines.append("%-10s %s" % (key, value))
    for key in ("submitted", "started", "ended"):
        value = job.get(key)
        if value:
            lines.append("%-10s %s" % (key, time.strftime(
                "%Y-%m-%d %H:%M:%S", time.localtime(float(value)))))
    for path in job.get("artifacts") or []:
        lines.append("%-10s %s" % ("artifact", path))
    return "\n".join(lines)


def format_resources(res: Dict[str, Any]) -> str:
    parts = []
    if res.get("cpu_percent") is not None:
        parts.append("cpu %.0f%%" % res["cpu_percent"])
    if res.get("load_1m") is not None:
        parts.append("load %.2f/%s" % (res["load_1m"], res.get("cpu_count", "?")))
    if res.get("memory_available_mb") is not None:
        parts.append("mem %s/%s MB free" % (
            res["memory_available_mb"], res.get("memory_total_mb", "?")))
    if res.get("memory_pressure"):
        parts.append("pressure %s" % res["memory_pressure"])
    if res.get("thermal"):
        parts.append("thermal %s" % res["thermal"])
    return ", ".join(parts)


def _emit_json(out: Any, value: Any) -> None:
    out.write(json.dumps(value, sort_keys=True) + "\n")


def _positive_float(text: str) -> float:
    try:
        value = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError("expected a number, got %r" % text)
    if not value > 0:
        raise argparse.ArgumentTypeError("must be greater than 0")
    return value


def _positive_int(text: str) -> int:
    try:
        value = int(text)
    except ValueError:
        raise argparse.ArgumentTypeError("expected an integer, got %r" % text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return value


def _env_pair(text: str) -> Tuple[str, str]:
    key, sep, value = text.partition("=")
    if not sep or not key:
        raise argparse.ArgumentTypeError("expected KEY=VALUE, got %r" % text)
    return key, value


def _resolve_command(command: List[str], cwd: str,
                     env: Dict[str, str]) -> Tuple[Optional[str], int, str]:
    """Find argv[0] with the caller's PATH/cwd.  -> (path, code, message)."""
    name = command[0]
    if os.sep in name:
        path = name if os.path.isabs(name) else os.path.join(cwd, name)
        path = os.path.abspath(path)
        if not os.path.exists(path):
            return None, EXIT_NOT_FOUND, "no such file: %s" % name
        if os.path.isdir(path) or not os.access(path, os.X_OK):
            return None, EXIT_CANNOT_EXEC, "not executable: %s" % name
        return path, 0, ""
    found = shutil.which(name, path=env.get("PATH", os.defpath))
    if not found:
        return None, EXIT_NOT_FOUND, "command not found: %s" % name
    return os.path.abspath(found), 0, ""


def _job_context(args: argparse.Namespace) -> Tuple[str, Dict[str, str]]:
    cwd = os.path.abspath(os.path.expanduser(args.cwd)) if args.cwd else os.getcwd()
    return cwd, dict(args.env)


def _search_env(args: argparse.Namespace, extra: Dict[str, str]) -> Dict[str, str]:
    """Environment used only to locate argv[0]; the daemon module applies the real one."""
    base: Dict[str, str] = {} if args.no_inherit_env else dict(os.environ)
    base.update(extra)
    return base


def build_payload(args: argparse.Namespace, command: List[str],
                  *, resolved: Optional[str]) -> Dict[str, Any]:
    cwd, env = _job_context(args)
    argv = list(command)
    if resolved:
        argv[0] = resolved
    payload: Dict[str, Any] = {
        "op": "submit", "kind": args.kind, "argv": argv, "cwd": cwd, "env": env}
    if args.no_inherit_env:
        payload["inherit_env"] = False
    if args.label:
        payload["label"] = args.label
    if args.timeout:
        payload["timeout"] = args.timeout
    if args.threads:
        payload["threads"] = args.threads
    if args.artifact:
        payload["artifacts"] = [
            os.path.abspath(os.path.expanduser(p)) for p in args.artifact]
    return payload


def _verify_requested(args: argparse.Namespace) -> bool:
    """True when --asset, --out or --vv asks for the visual-verify shortcut."""
    return any(getattr(args, key, None) is not None for key in ("asset", "out", "vv"))


def _expand_verify(args: argparse.Namespace,
                   command: Optional[List[str]]) -> List[str]:
    """``verify --asset ... --out ...`` becomes ``vv check``; OUT is recorded as an artifact.

    Text after ``--`` is passed to ``vv check`` unchanged.
    """
    if args.kind != "verify":
        raise CliError(EXIT_USAGE, "hub-compute: --asset, --out and --vv apply only to KIND verify")
    if not args.asset or not args.out:
        raise CliError(EXIT_USAGE, "hub-compute: verify needs both --asset and --out")
    cwd, _ = _job_context(args)
    try:
        argv, artifacts = hub_compute_verify.verify_job(
            args.asset, args.out, cwd=cwd, vv=args.vv, extra=command or [])
    except hub_compute_verify.VerifyError as exc:
        raise CliError(EXIT_USAGE, "hub-compute: %s" % exc)
    args.label = args.label or "verify " + os.path.basename(os.path.normpath(args.asset))
    args.artifact = list(args.artifact) + artifacts
    return argv


def _blender_requested(args: argparse.Namespace) -> bool:
    """True when any Blender, render or script-batch shortcut flag was supplied."""
    return hub_compute_blender is not None and hub_compute_blender.has_cli_shortcut(args)


def _expand_blender(args: argparse.Namespace,
                    command: Optional[List[str]]
                    ) -> List[Tuple[Dict[str, Any], Optional[Dict[str, Any]]]]:
    """Expand Blender/render/batch shortcut flags into daemon submit payloads."""
    assert hub_compute_blender is not None
    cwd, extra = _job_context(args)
    try:
        return hub_compute_blender.expand_cli_shortcut(
            args, command, cwd=cwd, env=extra,
            inherit_env=not args.no_inherit_env)
    except hub_compute_blender.BlenderError as exc:
        raise CliError(EXIT_USAGE, "hub-compute: %s" % exc)


# --------------------------------------------------------------------------
# commands

def _query(op: str, *, autostart: bool = False, **extra: Any) -> Dict[str, Any]:
    payload = {"op": op}
    payload.update(extra)
    return daemon_call(payload, autostart=autostart)


def cmd_status(args, out, err) -> int:
    reply = _query("status", autostart=bool(getattr(args, "autostart", False)))
    if args.json:
        _emit_json(out, reply)
        return 0
    counts = reply.get("counts") or {}
    out.write("hub-compute: %s\n" % ("paused" if reply.get("paused") else "running"))
    out.write("jobs: %s\n" % (", ".join(
        "%s %s" % (n, s) for s, n in sorted(counts.items()) if n) or "none"))
    res = format_resources(reply.get("resources") or {})
    if res:
        out.write("machine: %s\n" % res)
    return 0


def cmd_jobs(args, out, err) -> int:
    reply = _query("jobs")
    jobs = list(reply.get("jobs") or [])
    if args.active:
        done = terminal_states()
        jobs = [j for j in jobs if j.get("status") not in done]
        reply = dict(reply, jobs=jobs)
    if args.json:
        _emit_json(out, reply)
        return 0
    now = time.time()
    for job in jobs:
        out.write(format_job_line(job, now) + "\n")
    if not jobs:
        out.write("no jobs\n")
    return 0


def cmd_get(args, out, err) -> int:
    reply = _query("get", id=args.id)
    if args.json:
        _emit_json(out, reply)
    else:
        out.write(format_job_detail(reply.get("job") or {}) + "\n")
    return 0


def cmd_log(args, out, err) -> int:
    extra: Dict[str, Any] = {"id": args.id}
    if args.limit:
        extra["limit"] = args.limit
    reply = _query("log", **extra)
    if args.json:
        _emit_json(out, reply)
        return 0
    out.write(reply.get("output") or "")
    if reply.get("truncated"):
        err.write("hub-compute: log truncated; raise --limit for more\n")
    return 0


def cmd_cancel(args, out, err) -> int:
    reply = _query("cancel", id=args.id)
    if args.json:
        _emit_json(out, reply)
    else:
        job = reply.get("job") or {}
        out.write("%s: %s\n" % (job.get("id", args.id), job.get("status", "?")))
    return 0


def _toggle(op: str, word: str):
    def run(args, out, err) -> int:
        reply = _query(op, autostart=True)
        if args.json:
            _emit_json(out, reply)
        else:
            out.write("%s\n" % word)
        return 0
    return run


def cmd_stop(args, out, err) -> int:
    reply = _query("shutdown")
    if args.json:
        _emit_json(out, reply)
    else:
        out.write("stopped\n")
    return 0


def wait_for_job(job_id: str, *, timeout: Optional[float] = None,
                 poll: float = 0.25, autostart: bool = False
                 ) -> Optional[Dict[str, Any]]:
    """Poll until the job is terminal.  ``None`` if ``timeout`` elapsed."""
    done = terminal_states()
    deadline = time.monotonic() + timeout if timeout else None
    delay = min(0.05, poll)
    while True:
        reply = daemon_call({"op": "get", "id": job_id}, autostart=autostart)
        job = reply.get("job") or {}
        if job.get("status") in done:
            return job
        if deadline is not None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            time.sleep(min(delay, remaining))
        else:
            time.sleep(delay)
        delay = min(poll, delay * 2)


def _finish_wait(args, job: Optional[Dict[str, Any]], out, err) -> int:
    if job is None:
        err.write("hub-compute: still running after %gs\n" % args.timeout)
        return EXIT_TIMEOUT
    if args.json:
        _emit_json(out, {"job": job})
    else:
        out.write(format_job_line(job, time.time()) + "\n")
    return exit_code_for_job(job)


def cmd_wait(args, out, err) -> int:
    job = wait_for_job(args.id, timeout=args.timeout, poll=args.poll)
    return _finish_wait(args, job, out, err)


def cmd_submit(args, out, err, command: List[str]) -> int:
    if _verify_requested(args):
        command = _expand_verify(args, command)
    elif _blender_requested(args):
        expanded = _expand_blender(args, command)
        if len(expanded) == 1:
            payload, _ = expanded[0]
            reply = daemon_call(payload, autostart=True)
            job = reply.get("job") or {}
            if args.wait:
                job_id = job.get("id")
                if not job_id:
                    raise CliError(1, "hub-compute: daemon returned no job id")
                args.timeout = None
                final = wait_for_job(job_id, poll=args.poll_interval)
                return _finish_wait(args, final, out, err)
            if args.json:
                _emit_json(out, reply)
            else:
                out.write("%s\n" % job.get("id", ""))
            return 0
        submitted: List[Dict[str, Any]] = []
        batches: List[Dict[str, Any]] = []
        for payload, meta in expanded:
            reply = daemon_call(payload, autostart=True)
            job = reply.get("job") or {}
            submitted.append(job)
            if meta is not None:
                batches.append(dict(meta, job_id=job.get("id")))
        if args.wait:
            finals: List[Dict[str, Any]] = []
            first_code = 0
            for job in submitted:
                job_id = job.get("id")
                if not job_id:
                    raise CliError(1, "hub-compute: daemon returned no job id")
                final = wait_for_job(job_id, poll=args.poll_interval)
                if final is None:
                    first_code = first_code or EXIT_TIMEOUT
                    continue
                finals.append(final)
                code = exit_code_for_job(final)
                if code != 0 and first_code == 0:
                    first_code = code
            if args.json:
                _emit_json(out, {"jobs": finals, "batches": batches})
            else:
                now = time.time()
                for final in finals:
                    out.write(format_job_line(final, now) + "\n")
            return first_code
        if args.json:
            _emit_json(out, {"jobs": submitted, "batches": batches})
        else:
            for job in submitted:
                out.write("%s\n" % job.get("id", ""))
        return 0
    cwd, extra = _job_context(args)
    resolved, _, _ = _resolve_command(command, cwd, _search_env(args, extra))
    payload = build_payload(args, command, resolved=resolved)
    reply = daemon_call(payload, autostart=True)
    job = reply.get("job") or {}
    if args.wait:
        job_id = job.get("id")
        if not job_id:
            raise CliError(1, "hub-compute: daemon returned no job id")
        args.timeout = None
        final = wait_for_job(job_id, poll=args.poll_interval)
        return _finish_wait(args, final, out, err)
    if args.json:
        _emit_json(out, reply)
    else:
        out.write("%s\n" % job.get("id", ""))
    return 0


def _run_direct(args, command: List[str], out, err) -> int:
    cwd, extra = _job_context(args)
    env = dict(os.environ, **extra)     # nested: keep HUB_COMPUTE_*
    path, code, message = _resolve_command(command, cwd, env)
    if path is None:
        err.write("hub-compute: %s\n" % message)
        return code
    out.flush()
    err.flush()
    try:
        os.chdir(cwd)
        os.execve(path, command, env)
    except OSError as exc:
        err.write("hub-compute: %s: %s\n" % (command[0], exc))
        return EXIT_CANNOT_EXEC
    return 0  # pragma: no cover - execve does not return


def _run_direct_payload(payload: Dict[str, Any], out, err, *, exec_in_place: bool) -> int:
    command = list(payload["argv"])
    cwd = payload["cwd"]
    env = dict(os.environ) if payload.get("inherit_env", True) else {}
    env.update(payload.get("env") or {})
    for key in ("HUB_COMPUTE_ACTIVE", "HUB_COMPUTE_JOB_ID", "HUB_COMPUTE_THREADS"):
        if key in os.environ and key not in env:
            env[key] = os.environ[key]
    path, code, message = _resolve_command(command, cwd, env)
    if path is None:
        err.write("hub-compute: %s\n" % message)
        return code
    out.flush()
    err.flush()
    try:
        if exec_in_place:
            os.chdir(cwd)
            os.execve(path, command, env)
        done = subprocess.run([path] + command[1:], cwd=cwd, env=env)
        return done.returncode if done.returncode >= 0 else 128 - done.returncode
    except OSError as exc:
        err.write("hub-compute: %s: %s\n" % (command[0], exc))
        return EXIT_CANNOT_EXEC


def cmd_run(args, out, err, command: List[str]) -> int:
    if _verify_requested(args):
        command = _expand_verify(args, command)
    elif _blender_requested(args):
        expanded = _expand_blender(args, command)
        if os.environ.get("HUB_COMPUTE_ACTIVE") == "1":
            if len(expanded) == 1:
                return _run_direct_payload(expanded[0][0], out, err, exec_in_place=True)
            first_code = 0
            for payload, _ in expanded:
                rc = _run_direct_payload(payload, out, err, exec_in_place=False)
                if rc != 0 and first_code == 0:
                    first_code = rc
                if rc in (EXIT_CANCELLED, EXIT_TIMEOUT) or (rc != 0 and getattr(args, "fail_fast", False)):
                    break
            return first_code
        mod = load_daemon()
        err_type = getattr(mod, "ComputeError", RuntimeError)
        first_code = 0
        for payload, _ in expanded:
            out.flush()
            err.flush()
            try:
                rc = int(mod.run_foreground(payload))
            except KeyboardInterrupt:
                return EXIT_CANCELLED
            except (err_type, OSError) as exc:
                err.write("hub-compute: %s\n" % exc)
                return EXIT_UNAVAILABLE if _is_unreachable(mod, exc) else 1
            if rc != 0 and first_code == 0:
                first_code = rc
            if rc in (EXIT_CANCELLED, EXIT_TIMEOUT) or (rc != 0 and getattr(args, "fail_fast", False)):
                break
        return first_code
    if os.environ.get("HUB_COMPUTE_ACTIVE") == "1":
        return _run_direct(args, command, out, err)
    cwd, extra = _job_context(args)
    path, code, message = _resolve_command(command, cwd, _search_env(args, extra))
    if path is None:
        err.write("hub-compute: %s\n" % message)
        return code
    payload = build_payload(args, command, resolved=path)
    mod = load_daemon()
    err_type = getattr(mod, "ComputeError", RuntimeError)
    out.flush()
    err.flush()
    try:
        return int(mod.run_foreground(payload))
    except KeyboardInterrupt:
        return EXIT_CANCELLED
    except (err_type, OSError) as exc:
        err.write("hub-compute: %s\n" % exc)
        return EXIT_UNAVAILABLE if _is_unreachable(mod, exc) else 1


# --------------------------------------------------------------------------
# install

def default_launcher() -> Path:
    override = os.environ.get("HUB_COMPUTE_LAUNCHER")
    if override:
        return Path(override).expanduser().resolve()
    here = Path(__file__).resolve().parent
    for candidate in (here.parent / "scripts" / "hub-compute", here / "hub-compute"):
        if candidate.is_file():
            return candidate.resolve()
    raise CliError(1, "hub-compute: launcher script not found next to the module")


def cmd_install(args, out, err) -> int:
    launcher = default_launcher()
    directory = Path(args.dir).expanduser()
    directory.mkdir(parents=True, exist_ok=True)
    link = directory / "hub-compute"
    if link.is_symlink() or link.exists():
        if link.is_symlink() and link.resolve() == launcher:
            out.write("already installed: %s\n" % link)
            return 0
        if not args.force:
            raise CliError(1, "hub-compute: %s exists; use --force to replace" % link)
        link.unlink()
    link.symlink_to(launcher)
    out.write("installed %s -> %s\n" % (link, launcher))
    on_path = [os.path.realpath(p) for p in os.environ.get("PATH", "").split(os.pathsep) if p]
    if os.path.realpath(str(directory)) not in on_path:
        err.write("note: %s is not on PATH\n" % directory)
    return 0


def cmd_uninstall(args, out, err) -> int:
    link = Path(args.dir).expanduser() / "hub-compute"
    if not (link.is_symlink() or link.exists()):
        out.write("not installed: %s\n" % link)
        return 0
    ours = link.is_symlink() and link.resolve() == default_launcher()
    if not ours and not args.force:
        raise CliError(1, "hub-compute: %s is not our symlink; use --force" % link)
    link.unlink()
    out.write("removed %s\n" % link)
    return 0


# --------------------------------------------------------------------------
# parser

def _job_options() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(add_help=False)
    p.add_argument("--label", help="short human label shown in listings")
    p.add_argument("--timeout", type=_positive_float, metavar="SECONDS",
                   help="kill the job after this long (default: no limit)")
    p.add_argument("--threads", type=_positive_int, metavar="N",
                   help="requested threads; the policy may lower it")
    p.add_argument("--cwd", help="working directory (default: current)")
    p.add_argument("--env", action="append", default=[], type=_env_pair,
                   metavar="KEY=VALUE", help="extra environment (repeatable)")
    p.add_argument("--artifact", action="append", default=[], metavar="PATH",
                   help="output file the job produces (repeatable)")
    p.add_argument("--no-inherit-env", action="store_true",
                   help="send only --env, not this shell's environment")
    p.add_argument("--asset", metavar="PATH",
                   help="verify: model or bundle to check (builds vv check)")
    p.add_argument("--out", metavar="DIR",
                   help="verify: report folder, also recorded as an artifact")
    p.add_argument("--vv", metavar="PATH",
                   help="verify: visual-verify launcher (default: the installed skill)")
    if hub_compute_blender is not None:
        hub_compute_blender.add_cli_arguments(p)
    return p


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="hub-compute",
        description="Queue and run heavy local jobs through the shared "
                    "Provider Hub compute daemon.",
        epilog="submit and run take the command after '--': "
               "hub-compute run verify -- vv check model.blend. "
               "Shortcuts: hub-compute submit verify --asset model.glb --out DIR; "
               "hub-compute submit blender --script build.py; "
               "hub-compute submit render --scene interior.blend")
    parser.add_argument("--json", action="store_true", default=False,
                        help="print the daemon reply as JSON")
    sub = parser.add_subparsers(dest="command", metavar="COMMAND")
    sub.required = True

    def common() -> argparse.ArgumentParser:
        c = argparse.ArgumentParser(add_help=False)
        c.add_argument("--json", action="store_true", default=argparse.SUPPRESS,
                       help="print the daemon reply as JSON")
        return c

    sub.add_parser("status", parents=[common()], help="daemon and machine state")
    p = sub.add_parser("start", parents=[common()],
                       help="start the daemon if needed, then show status")
    p.set_defaults(autostart=True)
    p = sub.add_parser("jobs", parents=[common()], help="list jobs")
    p.add_argument("--active", action="store_true", help="queued and running only")
    p = sub.add_parser("get", parents=[common()], help="show one job")
    p.add_argument("id")
    p = sub.add_parser("log", parents=[common()], help="print a job's output")
    p.add_argument("id")
    p.add_argument("--limit", type=_positive_int, metavar="N",
                   help="maximum log size to return")
    p = sub.add_parser("cancel", parents=[common()], help="cancel a job")
    p.add_argument("id")
    sub.add_parser("pause", parents=[common()], help="stop starting new jobs")
    sub.add_parser("resume", parents=[common()], help="start jobs again")
    sub.add_parser("shutdown", aliases=["stop"], parents=[common()],
                   help="stop an idle daemon")
    p = sub.add_parser("wait", parents=[common()], help="wait for a job to finish")
    p.add_argument("id")
    p.add_argument("--timeout", type=_positive_float, metavar="SECONDS")
    p.add_argument("--poll", type=_positive_float, default=0.25, metavar="SECONDS")

    p = sub.add_parser("submit", parents=[common(), _job_options()],
                       help="queue a job and print its id")
    p.add_argument("kind", choices=DEFAULT_KINDS, metavar="KIND")
    p.add_argument("--wait", action="store_true", help="wait and use the job's exit code")
    p.add_argument("--poll-interval", type=_positive_float, default=0.25,
                   metavar="SECONDS", help=argparse.SUPPRESS)
    p = sub.add_parser("run", parents=[common(), _job_options()],
                       help="run a command through the queue, synchronously")
    p.add_argument("kind", choices=DEFAULT_KINDS, metavar="KIND")

    p = sub.add_parser("install", parents=[common()],
                       help="symlink the launcher into a bin directory")
    p.add_argument("--dir", default="~/.local/bin")
    p.add_argument("--force", action="store_true")
    p = sub.add_parser("uninstall", parents=[common()], help="remove that symlink")
    p.add_argument("--dir", default="~/.local/bin")
    p.add_argument("--force", action="store_true")
    return parser


_SIMPLE = {
    "status": cmd_status, "start": cmd_status, "jobs": cmd_jobs,
    "get": cmd_get, "log": cmd_log, "shutdown": cmd_stop,
    "cancel": cmd_cancel, "pause": _toggle("pause", "paused"),
    "resume": _toggle("resume", "resumed"), "stop": cmd_stop,
    "wait": cmd_wait, "install": cmd_install, "uninstall": cmd_uninstall,
}


def main(argv: Optional[Sequence[str]] = None, *, out: Any = None,
         err: Any = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    out = out if out is not None else sys.stdout
    err = err if err is not None else sys.stderr
    head, command = split_dashdash(argv)
    try:
        args = build_parser().parse_args(head)
    except SystemExit as exc:
        return int(exc.code or 0)
    wants_command = args.command in ("submit", "run")
    if wants_command and _verify_requested(args) and _blender_requested(args):
        err.write("hub-compute: verify flags cannot be combined with Blender/render flags\n")
        return EXIT_USAGE
    if wants_command and not command and not _verify_requested(args) and not _blender_requested(args):
        err.write("hub-compute: %s needs a command after '--'\n" % args.command)
        return EXIT_USAGE
    if command is not None and not wants_command:
        err.write("hub-compute: '--' is only valid with submit and run\n")
        return EXIT_USAGE
    try:
        if args.command == "submit":
            return cmd_submit(args, out, err, command)
        if args.command == "run":
            return cmd_run(args, out, err, command)
        return _SIMPLE[args.command](args, out, err)
    except CliError as exc:
        if args.json and exc.code == EXIT_NOT_RUNNING:
            _emit_json(out, {"running": False, "error": exc.message})
        else:
            err.write(exc.message + "\n")
        return exc.code
    except BrokenPipeError:
        return 141
    except KeyboardInterrupt:
        return EXIT_CANCELLED


if __name__ == "__main__":
    sys.exit(main())
