"""Per-user admission controller for expensive, local development jobs.

Clients keep a Unix socket open for the lifetime of a reservation. Only the
submitter (or its detached supervisor) can launch or signal its child. We never
accept a command, environment or kill target from the service. A crashed
service closes every lease. A replacement reports interruptions without
replaying commands, including commands that may already have written files.
"""
from __future__ import annotations

import base64
import contextlib
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import select
import selectors
import signal
import socket
import stat
import struct
import subprocess
import sys
import threading
import time
import uuid


TERMINAL = frozenset(("succeeded", "failed", "cancelled", "timed_out", "interrupted"))
VERSION = 1
TAIL = 65536
HISTORY = 100
MAX_ACTIVE = 128
MAX_PACKET = 131072
MAX_REPLY = 4 << 20
SCRIPT = str(Path(__file__).resolve())


class ComputeError(RuntimeError):
    """A service, validation or communication failure, distinct from job exit."""


class ComputeUnavailable(ComputeError):
    """A connection could not be made. No job was accepted."""


def state_dir() -> Path:
    value = Path(os.environ.get("HUB_COMPUTE_HOME") or "~/.local/state/provider-hub/compute").expanduser()
    if not value.is_absolute():
        raise ComputeError("HUB_COMPUTE_HOME must be an absolute path")
    return value


def _private(path, create):
    if create:
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ComputeError(f"Expected a private directory owned by this user (0700): {path}")


def _endpoint(root, create):
    """Canonical private endpoint, including for paths beyond Darwin's sun_path limit."""
    _private(root, create)
    root = root.resolve()
    path = root / "compute.sock"
    if len(os.fsencode(path)) > 100:
        suffix = hashlib.sha256(os.fsencode(root)).hexdigest()[:24]
        private = Path("/tmp") / f"hub-compute-{os.getuid()}-{suffix}"
        _private(private, create)
        path = private / "compute.sock"
    return path


def _check_peer(conn):
    if hasattr(socket, "SO_PEERCRED"):
        uid = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
    elif sys.platform == "darwin":
        cred = conn.getsockopt(getattr(socket, "SOL_LOCAL", 0), getattr(socket, "LOCAL_PEERCRED", 1), 76)
        version, uid = struct.unpack_from("=II", cred)
        if version != 0:
            raise ComputeError("Unknown peer credential format")
    else:
        raise ComputeError("This platform cannot identify local compute clients")
    if uid != os.getuid():
        raise ComputeError("Only local clients of the same user may connect")


def _spawn(role, descriptor, **kwargs):
    proc = subprocess.Popen([sys.executable, "-I", "-B", SCRIPT, role, str(descriptor)],
                            pass_fds=(descriptor,), start_new_session=True,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **kwargs)
    threading.Thread(target=proc.wait, daemon=True).start()
    return proc


def _launch(root):
    """Pass the locked file description to the service without a bootstrap race."""
    fd = os.open(root / "daemon.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ComputeError("Invalid hub-compute lock file")
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return None
        env = {key: value for key, value in os.environ.items()
               if key.startswith("HUB_COMPUTE_") or key in {"HOME", "LANG", "TMPDIR"}}
        env.update(PATH=os.defpath, HUB_COMPUTE_HOME=str(root))
        return _spawn("serve", fd, cwd=root, env=env, stdin=subprocess.DEVNULL)
    finally:
        os.close(fd)


def _connect(autostart, timeout):
    root = state_dir()
    try:
        endpoint = _endpoint(root, autostart)
    except FileNotFoundError:
        raise ComputeUnavailable("hub-compute is not running") from None
    deadline = time.monotonic() + timeout
    starter = None
    delay = .01
    while True:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            conn.settimeout(timeout)
            conn.connect(str(endpoint))
            _check_peer(conn)
            return conn
        except (FileNotFoundError, ConnectionRefusedError):
            conn.close()
            if not autostart:
                raise ComputeUnavailable("hub-compute is not running") from None
            if starter is not None and starter.poll() is not None:
                raise ComputeUnavailable("hub-compute failed to start. Check the state directory and resource settings.")
            if time.monotonic() >= deadline:
                raise ComputeUnavailable("Timed out connecting to hub-compute")
            if starter is None:
                starter = _launch(root)
            time.sleep(delay)
            delay = min(delay * 2, .1)
        except BaseException:
            conn.close()
            raise


def _frame(message):
    return json.dumps(message, separators=(",", ":"), allow_nan=False).encode() + b"\n"


def _exchange(conn, message):
    raw = _frame(dict(message, version=VERSION))
    if len(raw) > MAX_PACKET:
        raise ComputeError("Compute request too large")
    conn.sendall(raw)
    with conn.makefile("rb") as reader:
        line = reader.readline(MAX_REPLY + 1)
    if not line.endswith(b"\n") or len(line) > MAX_REPLY:
        raise ComputeError("Missing or oversized reply from hub-compute")
    reply = json.loads(line)
    if not isinstance(reply, dict) or reply.get("version") != VERSION:
        raise ComputeError("Unexpected hub-compute protocol version")
    if "error" in reply:
        raise ComputeError(reply["error"])
    return reply


def _prepare(payload, foreground):
    if os.environ.get("HUB_COMPUTE_ACTIVE") == "1":
        raise ComputeError("Nested scheduling would wait on the parent job. Run the child directly.")
    argv = payload.get("argv")
    env = payload.get("env", {})
    if (not isinstance(argv, list) or not argv or not argv[0]
            or not all(isinstance(arg, str) and "\0" not in arg for arg in argv)):
        raise ComputeError("A nonempty argv list is required")
    if not isinstance(env, dict) or any(not isinstance(key, str) or not key or "=" in key
                                        or not isinstance(value, str) or "\0" in key + value
                                        for key, value in env.items()):
        raise ComputeError("Expected an environment of string keys and values")
    if not isinstance(payload.get("inherit_env", True), bool):
        raise ComputeError("inherit_env must be a boolean")
    cwd = payload.get("cwd") or os.getcwd()
    if not isinstance(cwd, str) or not os.path.isabs(cwd) or not os.path.isdir(cwd):
        raise ComputeError("cwd must be an existing absolute directory")
    spec = dict(argv=argv, env=env, inherit_env=payload.get("inherit_env", True))
    if len(_frame(spec)) > 1 << 20:
        raise ComputeError("Command and environment overrides exceed 1 MiB")
    meta = dict(op="lease", kind=payload.get("kind", "generic"), label=payload.get("label") or os.path.basename(argv[0]),
                cwd=cwd, timeout=payload.get("timeout"), threads=payload.get("threads"), foreground=foreground,
                artifacts=payload.get("artifacts") or [])
    return spec, meta


def request(payload: dict, *, autostart=True, timeout=5.0) -> dict:
    """Submit a detached job or make a bounded control request. No shell expansion."""
    try:
        if payload.get("op") == "submit":
            spec, meta = _prepare(payload, False)
            with _connect(autostart, timeout) as conn:
                reply = _exchange(conn, meta)
                proc = _spawn("worker", conn.fileno(), stdin=subprocess.PIPE)
                with proc.stdin:
                    proc.stdin.write(_frame([spec, reply["job"]]))
                return reply
        with _connect(autostart, timeout) as conn:
            return _exchange(conn, payload)
    except (OSError, ValueError, OverflowError) as exc:
        raise ComputeError(str(exc)) from exc


def run_foreground(payload: dict) -> int:
    """Preserve caller stdin/stdout/stderr. Never retry a command on loss of the service."""
    try:
        spec, meta = _prepare(payload, True)
        with _connect(True, 5) as conn:
            job = _exchange(conn, meta)["job"]
            return _supervise(conn, spec, job)
    except (OSError, ValueError, OverflowError) as exc:
        raise ComputeError(str(exc)) from exc


def _number(value, limit):
    if type(value) not in (int, float) or not 0 <= value <= limit or not math.isfinite(value):
        raise ComputeError(f"Expected a number between 0 and {limit}")
    return value


def _valid_text(value):
    return isinstance(value, str) and value and value.isprintable()


class _Queue:
    """All transitions, including the last budget check, hold one condition."""

    def __init__(self, root, policy):
        self.path = root / "jobs.json"
        self.policy = policy
        self.changed = threading.Condition()
        self.stopping = threading.Event()
        self.jobs = {}
        self.ready = set()
        self.logs = {}
        self.paused = False
        self.last_use = time.monotonic()
        try:
            fd = os.open(self.path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        except FileNotFoundError:
            return
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise ComputeError("Invalid job history file")
            saved = json.loads(stream.read(MAX_REPLY))
        if saved.get("version") != VERSION:
            raise ComputeError("Cannot read job history from another protocol version")
        self.paused = saved["paused"]
        for job in saved["jobs"]:
            if job["status"] not in TERMINAL:
                job.update(status="interrupted", exit_code=75, ended=time.time(), pid=None,
                           error="Scheduler stopped during this job", reason="")
            self.jobs[job["id"]] = job
        with self.changed:
            self._save()

    def _save(self):
        done = sorted((job for job in self.jobs.values() if job["status"] in TERMINAL), key=lambda job: -job["ended"])
        for old in done[HISTORY:]:
            self.jobs.pop(old["id"])
            self.logs.pop(old["id"], None)
        tmp = self.path.with_name(f".jobs-{uuid.uuid4().hex}")
        try:
            with tmp.open("xb") as file:
                file.write(_frame(dict(version=VERSION, paused=self.paused, jobs=list(self.jobs.values()))))
            tmp.replace(self.path)
        finally:
            tmp.unlink(missing_ok=True)
        self.changed.notify_all()

    def _new(self, msg):
        if self.stopping.is_set():
            raise ComputeError("Scheduler is stopping")
        if sum(job["status"] not in TERMINAL for job in self.jobs.values()) >= MAX_ACTIVE:
            raise ComputeError("Compute queue is full")
        kind = msg.get("kind")
        threads = self.policy.threads(kind, msg.get("threads"))
        label, cwd, artifacts = msg.get("label"), msg.get("cwd"), msg.get("artifacts")
        if not _valid_text(label) or len(label) > 240 or not _valid_text(cwd) or not os.path.isabs(cwd):
            raise ComputeError("Expected a short label and absolute working directory")
        if not isinstance(artifacts, list) or len(artifacts) > 32 or not all(
                _valid_text(path) and os.path.isabs(path) for path in artifacts):
            raise ComputeError("Expected up to 32 absolute artifact paths")
        if len(_frame([label, cwd, artifacts])) > 8192:
            raise ComputeError("Job metadata exceeds 8 KiB")
        timeout = msg.get("timeout")
        job = dict(id=uuid.uuid4().hex, kind=kind, label=label, cwd=cwd, artifacts=artifacts,
                   timeout=_number(timeout, 365 * 86400) if timeout is not None else 0,
                   foreground=msg.get("foreground") is True, threads=threads, submitted=time.time(),
                   status="queued", pid=None, started=None, ended=None, exit_code=None, error="", reason="")
        self.jobs[job["id"]] = job
        try:
            self._save()
        except OSError:
            del self.jobs[job["id"]]
            raise
        return job

    def _admit(self):
        """Run eligible jobs in order; drain competing work after 30 seconds of waiting."""
        if self.paused:
            return
        running = [job for job in self.jobs.values() if job["status"] in ("running", "cancelling")]
        for job in self.jobs.values():
            if job["id"] not in self.ready or job["status"] != "queued":
                continue
            threads, reason = self.policy.admit(job, running)
            if reason is not None:
                job["reason"] = reason
                if time.time() - job["submitted"] > 30 and running:
                    break
                continue
            job.update(status="running", started=time.time(), threads=threads, reason="")
            running.append(job)
            self._save()

    def _finish(self, job, status, code, error=""):
        self.ready.discard(job["id"])
        job.update(status=status, exit_code=code, error=error, ended=time.time(), pid=None, reason="")
        self._save()

    def _snapshot(self):
        counts = {key: 0 for key in ("queued", "running", "cancelling", *sorted(TERMINAL))}
        jobs = []
        for row in self.jobs.values():
            counts[row["status"]] += 1
            job = row.copy()
            if self.paused and job["status"] == "queued":
                job["reason"] = "Queue paused"
            jobs.append(job)
        jobs.sort(key=lambda job: (job["status"] in TERMINAL, -job["ended"] if job["ended"] else job["submitted"]))
        return dict(paused=self.paused, resources=self.policy.snapshot(), counts=counts, jobs=jobs,
                    daemon_pid=os.getpid())

    def control(self, msg):
        op = msg.get("op")
        if op == "shutdown":
            if any(job["status"] not in TERMINAL for job in self.jobs.values()):
                raise ComputeError("Cannot shut down with active or queued jobs")
            self.stopping.set()
            return {"stopped": True}
        if op in ("pause", "resume"):
            self.paused = op == "pause"
            self._save()
        if op in ("status", "jobs", "pause", "resume"):
            return self._snapshot()
        if op not in ("get", "log", "cancel", "wait"):
            raise ComputeError("Unknown compute operation")
        job = self.jobs.get(msg.get("id"))
        if job is None:
            raise ComputeError("Unknown job id")
        if op == "cancel":
            if job["status"] == "queued":
                self._finish(job, "cancelled", 130)
            elif job["status"] == "running":
                job.update(status="cancelling")
                self._save()
        if op == "wait":
            self.changed.wait_for(lambda: job["status"] in TERMINAL, _number(msg.get("seconds", 1), 30))
        if op == "log":
            limit = msg.get("limit", 4096)
            if type(limit) is not int or not 1 <= limit <= TAIL:
                raise ComputeError(f"Expected a log limit from 1 to {TAIL}")
            log, truncated = self.logs.get(job["id"], (b"", False))
            return dict(job=job.copy(), output=log[-limit:].decode(errors="replace"), truncated=truncated or len(log) > limit)
        return {"job": job.copy()}

    def update(self, job, msg):
        """A worker can only report on its own lease. No ID lookup or external signals."""
        op = msg["op"]
        if job["status"] in TERMINAL:
            return {"job": job.copy()}
        if op == "ready":
            self.ready.add(job["id"])
            self._admit()
            if job["status"] == "queued":
                self.changed.wait(.5)
        elif op in ("progress", "finish"):
            if msg.get("tail"):
                tail = base64.b64decode(msg["tail"], validate=True)
                old, truncated = self.logs.get(job["id"], (b"", False))
                self.logs[job["id"]] = ((old + tail)[-TAIL:], truncated or len(old) + len(tail) > TAIL or bool(msg.get("lost")))
            if op == "progress":
                if type(msg.get("pid")) is not int or msg["pid"] <= 0:
                    raise ComputeError("Invalid job process id")
                job["pid"] = msg["pid"]
            else:
                status, code, error = msg.get("status"), msg.get("code"), msg.get("error", "")
                if status not in TERMINAL or type(code) is not int or not isinstance(error, str):
                    raise ComputeError("Invalid completion report")
                if job["status"] == "cancelling":
                    status, code = "cancelled", 130
                self._finish(job, status, code, error[:512])
        else:
            raise ComputeError("Unexpected worker message")
        return {"job": job.copy()}

    def handle(self, sock):
        job = None
        try:
            _check_peer(sock)
            sock.settimeout(10)
            with sock.makefile("rb") as reader:
                while True:
                    line = reader.readline(MAX_PACKET + 1)
                    if not line:
                        break
                    if len(line) > MAX_PACKET or not line.endswith(b"\n"):
                        raise ComputeError("Malformed or oversized request")
                    msg = json.loads(line)
                    if not isinstance(msg, dict) or msg.get("version") != VERSION:
                        raise ComputeError("Unsupported protocol version")
                    with self.changed:
                        self.last_use = time.monotonic()
                        if self.stopping.is_set():
                            raise ComputeError("Scheduler is stopping")
                        if job is not None:
                            reply = self.update(job, msg)
                        elif msg.get("op") == "lease":
                            job = self._new(msg)
                            reply = {"job": job.copy()}
                        else:
                            reply = self.control(msg)
                            if self.stopping.is_set():
                                _endpoint(self.path.parent, False).unlink(missing_ok=True)
                                sock.sendall(_frame(dict(reply, version=VERSION)))
                                return
                    sock.sendall(_frame(dict(reply, version=VERSION)))
                    if job is None or reply["job"]["status"] in TERMINAL:
                        break
        except (OSError, ValueError, TypeError, KeyError, ComputeError, RecursionError, OverflowError) as exc:
            with contextlib.suppress(OSError):
                sock.sendall(_frame(dict(version=VERSION, error=str(exc)[:512])))
        finally:
            with self.changed:
                if job and job["status"] not in TERMINAL:
                    self._finish(job, "interrupted", 75, "Submitting process disconnected")


def _serve(lock):
    os.umask(0o077)
    root = state_dir()
    if not os.path.samestat(os.fstat(lock), (root / "daemon.lock").lstat()):
        raise ComputeError("Missing daemon lock")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    sys.path.insert(0, str(Path(SCRIPT).parent))
    from hub_compute_policy import Policy
    policy = Policy()
    queue = _Queue(root, policy)
    endpoint = _endpoint(root, True)
    if os.path.lexists(endpoint):
        if not stat.S_ISSOCK(endpoint.lstat().st_mode):
            raise ComputeError("Unexpected file at the compute socket path")
        endpoint.unlink()
    slots = threading.BoundedSemaphore(MAX_ACTIVE * 2 + 16)

    def handle(conn):
        try:
            with conn:
                queue.handle(conn)
        finally:
            slots.release()

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(str(endpoint))
        try:
            endpoint.chmod(0o600)
            listener.listen(128)
            listener.settimeout(.25)
            while not queue.stopping.is_set():
                try:
                    conn, _ = listener.accept()
                except socket.timeout:
                    with queue.changed:
                        if time.monotonic() - queue.last_use > 900 and not any(
                                job["status"] not in TERMINAL for job in queue.jobs.values()):
                            queue.stopping.set()
                            break
                    continue
                if slots.acquire(blocking=False):
                    threading.Thread(target=handle, args=(conn,), daemon=True).start()
                else:
                    conn.close()
        finally:
            with queue.changed:
                endpoint.unlink(missing_ok=True)


@contextlib.contextmanager
def _watch_exit(proc):
    """Leave the leader unreaped until signalling its process group is safe."""
    if hasattr(os, "waitid") and hasattr(os, "WNOWAIT"):
        def exited():
            result = os.waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
            return result is not None and result.si_pid != 0
        yield exited
    else:
        with contextlib.closing(select.kqueue()) as events:
            event = select.kevent(proc.pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD,
                                  fflags=select.KQ_NOTE_EXIT)
            try:
                events.control([event], 0, 0)
            except ProcessLookupError:
                yield lambda: True
            else:
                yield lambda: bool(events.control([], 1, 0))


def _signal_group(proc, number):
    if proc.returncode is None:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(proc.pid, number)


def _child_env(spec, job):
    env = os.environ.copy() if spec["inherit_env"] else {}
    env.update(spec["env"])
    threads = str(job["threads"])
    env.update(HUB_COMPUTE_JOB_ID=job["id"], HUB_COMPUTE_ACTIVE="1", HUB_COMPUTE_THREADS=threads,
               PWD=job["cwd"])
    for key in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "VECLIB_MAXIMUM_THREADS", "MKL_NUM_THREADS",
                "NUMEXPR_NUM_THREADS"):
        env[key] = threads
    return env


def _execute(conn, job, spec, stopped):
    """A worker can lose the lease while its child is busy, idle, or flooding stdout."""
    foreground = job["foreground"]
    pending = bytearray()
    lost = False

    def report(op, **extra):
        nonlocal lost
        message = dict(op=op, **extra)
        if pending:
            message.update(tail=base64.b64encode(pending).decode("ascii"), lost=lost)
            pending.clear()
            lost = False
        return _exchange(conn, message)["job"]

    def finish(status, code, error=""):
        return report("finish", status=status, code=code, error=error)["exit_code"]

    while job["status"] == "queued" and not stopped.is_set():
        job = report("ready")
    if job["status"] in TERMINAL:
        return job["exit_code"]
    if stopped.is_set() or job["status"] == "cancelling":
        return finish("cancelled", 130)
    env = _child_env(spec, job)
    try:
        proc = subprocess.Popen(spec["argv"], cwd=job["cwd"], env=env, start_new_session=True,
                                stdin=None if foreground else subprocess.DEVNULL,
                                stdout=None if foreground else subprocess.PIPE,
                                stderr=None if foreground else subprocess.STDOUT)
    except (OSError, ValueError) as exc:
        if foreground:
            print(f"hub-compute: {exc}", file=sys.stderr)
        return finish("failed", 127, str(exc))

    def drain(selector, delay):
        nonlocal lost
        for key, _ in selector.select(delay):
            chunk = os.read(key.fd, TAIL)
            if not chunk:
                selector.unregister(key.fd)
                return False
            pending.extend(chunk)
            if len(pending) > TAIL:
                del pending[:-TAIL]
                lost = True
            return True
        return False

    start = time.monotonic()
    next_pulse = 0
    result = None
    try:
        with _watch_exit(proc) as exited, selectors.DefaultSelector() as selector:
            if proc.stdout:
                selector.register(proc.stdout, selectors.EVENT_READ)
            while not exited():
                now = time.monotonic()
                if now >= next_pulse:
                    job = report("progress", pid=proc.pid)
                    next_pulse = now + .2
                if stopped.is_set() or job["status"] == "cancelling":
                    result = ("cancelled", 130)
                elif job["timeout"] and now - start >= job["timeout"]:
                    result = ("timed_out", 124)
                if result:
                    _signal_group(proc, signal.SIGTERM)
                    deadline = now + 1
                    while not exited() and time.monotonic() < deadline:
                        drain(selector, .02)
                    break
                drain(selector, .04)
            _signal_group(proc, signal.SIGKILL)
            if proc.stdout:
                deadline = time.monotonic() + .25
                while time.monotonic() < deadline and drain(selector, .02):
                    pass
            code = proc.wait()
    finally:
        if proc.returncode is None:
            _signal_group(proc, signal.SIGKILL)
            proc.wait()
        if proc.stdout:
            proc.stdout.close()
    if result:
        return finish(*result)
    return finish("succeeded" if code == 0 else "failed", code if code >= 0 else 128 - code)


def _supervise(conn, spec, job):
    stopped = threading.Event()
    previous = {}
    try:
        if threading.current_thread() is threading.main_thread():
            for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                previous[number] = signal.signal(number, lambda *_: stopped.set())
        conn.settimeout(5)
        return _execute(conn, job, spec, stopped)
    except (OSError, ValueError, ComputeError) as exc:
        if job["foreground"]:
            print(f"hub-compute: job interrupted: {exc}", file=sys.stderr)
        return 75
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("serve", "worker"):
        sys.exit("Use the hub-compute launcher")
    descriptor = int(sys.argv[2])
    if sys.argv[1] == "serve":
        _serve(descriptor)
    else:
        with socket.socket(fileno=descriptor) as channel:
            spec, job = json.load(sys.stdin)
            sys.exit(_supervise(channel, spec, job))
