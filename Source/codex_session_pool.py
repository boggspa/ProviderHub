"""Exclusive, bounded CLI leases; suspended host calls retain their process.

The gateway bounds active work. This pool bounds retained idle processes and
retiring children; unrelated active tasks always have exclusive processes.
Written for the Codex app-server, and shared by the Claude CLI route, whose
live sessions wait inside their host tool calls the same way (``label`` names
the runtime in errors and logs).
"""
from __future__ import annotations

from dataclasses import dataclass, field
from collections import OrderedDict
import hashlib
import json
import logging
import threading
import time

from cli_lifecycle import check_cancelled


@dataclass(eq=False)
class Lease:
    key: object
    session: object = None
    workspace: object = None
    config: dict = field(default_factory=dict)
    thread_id: str | None = None
    turn_id: str | None = None
    pending: dict | None = None
    fragments: dict = field(default_factory=dict)
    state: str = "busy"
    used: float = 0
    request_key: str | None = None
    pending_deadline: float | None = None
    persistent_round: tuple | None = None
    retire_on_release: bool = False


def digest(value):
    """A stable fingerprint of JSON-shaped request state (pool keys, history prefixes).

    History fingerprints do not depend on whether an image still carries its
    pixels: ``history_blocks`` pairs, alone or directly inside a key tuple,
    are read with every image as its ``image_stub``. A waiting CLI therefore
    still matches its record after the host replaces a delivered image with
    that stub to keep later requests small.
    """
    return hashlib.sha256(json.dumps(_stable(value), sort_keys=True, separators=(",", ":"),
                                     ensure_ascii=False).encode()).hexdigest()


def image_stub(block):
    """The text block that stands for an image once its pixels leave the wire.

    It names the pixels by a short hash, so one image is never taken for
    another, and reads as an honest note where a cold start replays it. None
    when the block holds no embedded pixels to stand for.
    """
    source = block.get("source") if isinstance(block, dict) else None
    data = source.get("data") if isinstance(source, dict) else None
    if not isinstance(data, str) or not data:
        return None
    mark = hashlib.sha256((str(source.get("media_type")) + ":" + data).encode()).hexdigest()[:16]
    return {"type": "text", "text": f"[The image returned here is no longer attached (image {mark}). "
                                    "Inspect it again if its pixels are needed.]"}


def stable_block(block):
    """One history block as ``digest`` reads it: each embedded image as its stub."""
    if not isinstance(block, dict):
        return block
    kind = block.get("type")
    if kind == "image":
        return image_stub(block) or block
    if kind == "tool_result":
        content = block.get("content")
        if isinstance(content, list):
            parts = None
            for index, part in enumerate(content):
                stub = image_stub(part) if isinstance(part, dict) and part.get("type") == "image" else None
                if stub is not None:
                    if parts is None:
                        parts = list(content)
                    parts[index] = stub
            if parts is not None:
                return {**block, "content": parts}
    return block


def _block_pairs(value):
    return type(value) is list and bool(value) and type(value[0]) is tuple and len(value[0]) == 2


def _stable_pairs(pairs):
    result = None
    for index, pair in enumerate(pairs):
        if type(pair) is not tuple or len(pair) != 2:
            continue
        block = stable_block(pair[1])
        if block is not pair[1]:
            if result is None:
                result = list(pairs)
            result[index] = (pair[0], block)
    return pairs if result is None else result


def _stable(value):
    """Only the shapes history fingerprints take; anything else is hashed as given."""
    if _block_pairs(value):
        return _stable_pairs(value)
    if type(value) in (list, tuple) and any(_block_pairs(item) for item in value):
        return [_stable_pairs(item) if _block_pairs(item) else item for item in value]
    return value


def history_blocks(history):
    """Ignore message grouping, but retain every model-visible block in order."""
    blocks = []
    for message in history or []:
        content = message.get("content") or []
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        for block in content:
            blocks.append((message.get("role"), block))
    return blocks


class SessionPool:
    def __init__(self, dispose, *, capacity=4, idle_ttl=120, pending_ttl=600,
                 clock=time.monotonic, label="Codex"):
        self.dispose = dispose
        self.label = label
        self.capacity = capacity
        self.idle_ttl, self.pending_ttl = idle_ttl, pending_ttl
        self.clock = clock
        self.condition = threading.Condition()
        self.leases = []
        self.closed = False
        self.reaper = None
        self.requests = {}
        self.completed = OrderedDict()

    def _start_reaper(self):
        if self.reaper is None:
            self.reaper = threading.Thread(target=self._reap, name=f"{self.label.lower()}-pool-reaper",
                                           daemon=True)
            self.reaper.start()

    def _expired(self, lease):
        expires = lease.pending_deadline if lease.pending else None
        if expires is None:
            expires = lease.used + (self.pending_ttl if lease.pending else self.idle_ttl)
        return (lease.session is not None and lease.session.returncode is not None or self.clock() >= expires)

    def acquire(self, key, *, match, timeout, request_key=None):
        """Return (lease, cold/warm/resumed); never share an active reader."""
        deadline = self.clock() + timeout
        with self.condition:
            self._start_reaper()
            while True:
                check_cancelled()
                if self.closed:
                    raise RuntimeError(f"The {self.label} session pool is closed.")
                for old_key, stamp in list(self.completed.items()):
                    if self.clock() - stamp >= self.pending_ttl:
                        self.completed.pop(old_key)
                if request_key and (request_key in self.requests or request_key in self.completed):
                    raise RuntimeError(f"This {self.label} tool continuation has already been consumed.")
                for lease in self.leases:
                    if lease.state == "idle" and self._expired(lease):
                        lease.state = "retiring"
                for lease in self.leases:
                    if lease.key == key and lease.pending and match(lease):
                        # A response may arrive while its previous generator is
                        # still closing. Wait for that owner to release it.
                        if lease.state == "idle":
                            lease.state = "busy"
                            lease.request_key = request_key
                            if request_key:
                                self.requests[request_key] = lease
                            return lease, "resumed"
                        if lease.state == "busy":
                            # Only this task's previous response is releasing
                            # ownership. Other tasks continue on their own PID.
                            break
                else:
                    for lease in self.leases:
                        if lease.key == key and lease.state == "idle" and not lease.pending:
                            lease.state = "busy"
                            lease.request_key = request_key
                            if request_key:
                                self.requests[request_key] = lease
                            return lease, "warm"
                    # Each active host task owns a process. The gateway bounds
                    # active work globally; this pool bounds retained processes,
                    # never serializes unrelated tasks by model/provider.
                    if len(self.leases) >= self.capacity + 32:
                        raise RuntimeError(f"{self.label} process cleanup is at capacity; retry shortly.")
                    lease = Lease(key=key, used=self.clock(), request_key=request_key)
                    self.leases.append(lease)
                    if request_key:
                        self.requests[request_key] = lease
                    return lease, "cold"
                remaining = deadline - self.clock()
                if remaining <= 0:
                    raise TimeoutError(f"Timed out waiting for a {self.label} session slot.")
                self.condition.notify_all()
                self.condition.wait(min(remaining, 0.25))

    def release(self, lease, *, healthy, consumed=None):
        """Return ``lease``; ``consumed`` (default: ``healthy``) retires its request key.

        A process kept only to take a correction is healthy, but its request
        was never answered, so the same request may still be sent again.
        """
        with self.condition:
            if lease not in self.leases:
                return
            lease.used = self.clock()
            if lease.request_key:
                self.requests.pop(lease.request_key, None)
                if healthy if consumed is None else consumed:
                    self.completed[lease.request_key] = self.clock()
                    while len(self.completed) > 1024:
                        self.completed.popitem(last=False)
                lease.request_key = None
            lease.state = "idle" if healthy and not self.closed and not lease.retire_on_release else "retiring"
            idle = sorted((entry for entry in self.leases if entry.state == "idle"),
                          key=lambda entry: (bool(entry.pending and entry.pending_deadline), entry.used))
            for entry in idle[:max(0, len(idle) - self.capacity)]:
                entry.state = "retiring"
            self.condition.notify_all()

    def retire_round(self, identity):
        with self.condition:
            for lease in self.leases:
                if lease.persistent_round == identity:
                    lease.retire_on_release = True
                    if lease.state == "idle":
                        lease.state = "retiring"
            self.condition.notify_all()

    def _reap(self):
        while True:
            with self.condition:
                for lease in self.leases:
                    if lease.state == "idle" and self._expired(lease):
                        lease.state = "retiring"
                doomed = next((entry for entry in self.leases if entry.state == "retiring"), None)
                if doomed is None:
                    if self.closed and not self.leases:
                        return
                    self.condition.wait(0.5)
                    continue
                doomed.state = "closing"
            try:
                self.dispose(doomed)
            except Exception:
                logging.getLogger(__name__).exception("%s session cleanup failed", self.label)
            finally:
                with self.condition:
                    self.leases.remove(doomed)
                    self.condition.notify_all()

    def close(self, *, timeout=12):
        with self.condition:
            self.closed = True
            for lease in self.leases:
                # Active owners may still be creating the process or reading
                # it. They retire their own lease in release() after observing
                # gateway cancellation; shutdown must not race their reader.
                if lease.state == "idle":
                    lease.state = "retiring"
            self.condition.notify_all()
        if self.reaper:
            self.reaper.join(timeout=timeout)
