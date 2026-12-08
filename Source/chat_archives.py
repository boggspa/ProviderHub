"""A chat's archived provider histories, kept on disk instead of in memory.

Archives are the provider histories a chat has set aside: an earlier model's
trace after a switch, a Team member's private state when it leaves, a side
chat's or a delegate's. No model is sent them again; they are a private
record. They are also most of a long chat's saved bytes (57 % of 9 GB in one
real store, 8 Dec 2026), so a chat never holds them in memory, and a save never
rewrites the ones already saved.

Layout. A chat's archives live in an append-only file beside its transcript,
``<id>.<generation>.archives``: one ``{"type": "archive", "value": ...}`` row
per line, the same row older transcripts carried inline. The transcript's
metadata line names that file and how many of its bytes and rows belong to the
chat (``archiveLog``). Bytes past that point were appended by a save that
stopped before it replaced the transcript. They belong to no transcript, and
the next save cuts them off before it appends.

A save that keeps every saved archive appends to the named file. A save that
drops saved archives (a rollback), moves an older transcript's inline rows
out, or writes a chat's first archives starts a new generation file instead.
Either way the transcript on disk names complete rows until it is replaced, so
a save interrupted at any point leaves the chat as it was last saved.
"""
from __future__ import annotations

import copy
import json
import os
import re
import stat
import weakref
from pathlib import Path

ROW_PREFIX = b'{"type": "archive", "value": '
SUFFIX = ".archives"
_NAME = re.compile(r"[0-9a-f]{32}\.[0-9a-f]{12}\.archives\Z")
_CHUNK = 1 << 20


def files(directory: Path, identifier: str) -> list[Path]:
    """Every archive file of one chat: its current one and any an interrupted save left."""
    return [path for path in Path(directory).glob(identifier + ".*" + SUFFIX)
            if _NAME.fullmatch(path.name) and path.name.startswith(identifier + ".")]


def fork(value):
    """An archive list for a new chat dict built from an old one: shares what is
    saved, copies what is not, so changing one never changes the other."""
    if isinstance(value, ArchiveList):
        return value.fork()
    return ArchiveList(pending=list(value or []))


def _write_all(fd, data):
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]


def _close_quietly(fd):
    try:
        os.close(fd)
    except OSError:
        pass


def _open_regular(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise ValueError("A saved chat's archive must be a regular file.")
    return fd


def _value(row):
    parsed = json.loads(row)
    if not isinstance(parsed, dict) or parsed.get("type") != "archive" or "value" not in parsed:
        raise ValueError("A saved chat's archive row is damaged.")
    return parsed["value"]


def _complete_rows(path, limit, rows=None):
    """(rows, bytes) of the complete rows within the first `limit` bytes, or of
    the first `rows` rows when given. Scans in chunks, never holding a row."""
    fd = _open_regular(path, os.O_RDONLY)
    try:
        count = end = offset = 0
        while offset < limit and (rows is None or count < rows):
            chunk = os.pread(fd, min(_CHUNK, limit - offset), offset)
            if not chunk:
                break
            start = 0
            while rows is None or count < rows:
                found = chunk.find(b"\n", start)
                if found < 0:
                    break
                count, end, start = count + 1, offset + found + 1, found + 1
            offset += len(chunk)
        return count, end
    finally:
        os.close(fd)


class TranscriptSource:
    """A saved transcript held open so parts of it can be read when needed: an
    older transcript's inline archive rows, a Team member's saved history. It
    stays readable after a save replaces the transcript, and closes once
    nothing refers to it."""
    __slots__ = ("fd", "__weakref__")

    def __init__(self, fd):
        self.fd = fd
        weakref.finalize(self, _close_quietly, fd)

    def read(self, offset, length):
        parts = []
        self.copy(offset, length, parts.append)
        return b"".join(parts)

    def copy(self, offset, length, write):
        """Pass `length` bytes from `offset` to `write`, a chunk at a time."""
        while length > 0:
            chunk = os.pread(self.fd, min(length, _CHUNK), offset)
            if not chunk:
                raise ValueError("A saved chat's transcript ends early.")
            write(chunk)
            offset, length = offset + len(chunk), length - len(chunk)


class SavedRange:
    """Bytes of a saved transcript that are read only when something needs them."""
    __slots__ = ("source", "offset", "length")

    def __init__(self, source, offset, length):
        self.source, self.offset, self.length = source, offset, length

    def read(self):
        return self.source.read(self.offset, self.length)

    def copy(self, write):
        self.source.copy(self.offset, self.length, write)


class SavedArchives:
    """What one saved transcript records about its archives. It never changes:
    a save that changes the archives makes a new one."""
    __slots__ = ("directory", "chat", "file", "count", "size", "inline", "source")

    def __init__(self, directory, chat, file=None, count=0, size=0, inline=(), source=None):
        self.directory, self.chat, self.file = Path(directory), chat, file
        self.count, self.size, self.inline, self.source = count, size, tuple(inline), source

    @property
    def total(self):
        return self.count + len(self.inline)

    @property
    def path(self):
        return self.directory / self.file if self.file else None

    def log(self):
        return {"file": self.file, "count": self.count, "size": self.size} if self.file else None

    def rows(self, limit):
        """The first `limit` rows, oldest first, as bytes: the archive file's,
        then any still inline in an older transcript."""
        produced = 0
        if self.file and self.count and limit > 0:
            fd = _open_regular(self.path, os.O_RDONLY)
            with os.fdopen(fd, "rb") as stream:
                offset = 0
                for line in stream:
                    if produced >= min(limit, self.count) or offset + len(line) > self.size:
                        break
                    offset += len(line)
                    produced += 1
                    yield line.rstrip(b"\r\n")
        for offset, length in self.inline:
            if produced >= limit:
                return
            produced += 1
            yield self.source.read(offset, length)

    def copy_rows(self, keep, out):
        """Write the first `keep` rows to `out`; return the bytes written."""
        written = 0
        from_file = min(keep, self.count)
        if from_file:
            end = self.size if from_file == self.count else _complete_rows(self.path, self.size, from_file)[1]
            fd = _open_regular(self.path, os.O_RDONLY)
            try:
                offset = 0
                while offset < end:
                    chunk = os.pread(fd, min(_CHUNK, end - offset), offset)
                    if not chunk:
                        raise ValueError("A saved chat's archive ends early.")
                    _write_all(out, chunk)
                    offset += len(chunk)
            finally:
                os.close(fd)
            written += end
        for offset, length in self.inline[:max(0, keep - self.count)]:
            self.source.copy(offset, length, lambda data: _write_all(out, data))
            _write_all(out, b"\n")
            written += length + 1
        return written


def from_transcript(directory, identifier, log, inline, source):
    """What a transcript just read records about its archives, or None when
    it has none.

    `log` is its ``archiveLog`` (or None), `inline` the (offset, length) of each
    archive row still inside it, and `source` that transcript held open (a
    `TranscriptSource`), which `inline` needs.
    """
    file, count, size = None, 0, 0
    if log is not None:
        name = log.get("file") if isinstance(log, dict) else None
        count, size = (log.get("count"), log.get("size")) if isinstance(log, dict) else (None, None)
        if not (isinstance(name, str) and _NAME.fullmatch(name) and name.startswith(identifier + ".")
                and type(count) is int and type(size) is int and count >= 0 and size >= 0):
            raise ValueError("This saved chat's archive record is damaged.")
        file = name
        try:
            info = os.lstat(Path(directory) / file)
        except FileNotFoundError:
            info = None
        if info is not None and not stat.S_ISREG(info.st_mode):
            raise ValueError("A saved chat's archive must be a regular file.")
        if info is None:
            # Removed outside Provider Hub: nothing of it is left to keep, and
            # the next archive starts a new file.
            file, count, size = None, 0, 0
        elif info.st_size < size:
            # Cut short outside Provider Hub: keep the complete rows that remain.
            count, size = _complete_rows(Path(directory) / file, info.st_size)
    if file is None and not inline:
        return None
    return SavedArchives(directory, identifier, file, count, size, inline, source if inline else None)


class ArchiveList:
    """A chat's archives. Saved ones stay on disk; only ones added since the
    last save are held in memory.

    It stands in for the list chats used to hold: append and extend, len,
    ``del archives[n:]`` to cut back to an earlier length, and reading, which
    loads saved rows from disk one at a time when something asks for them.
    """
    __slots__ = ("_saved", "_keep", "_pending")

    def __init__(self, saved=None, *, keep=None, pending=()):
        self._saved = saved
        total = saved.total if saved is not None else 0
        self._keep = total if keep is None else max(0, min(int(keep), total))
        self._pending = list(pending)

    @property
    def held(self):
        """How many archives are in memory: the ones added since the last save."""
        return len(self._pending)

    def __len__(self):
        return self._keep + len(self._pending)

    def __bool__(self):
        return len(self) > 0

    def append(self, item):
        self._pending.append(item)

    def extend(self, items):
        self._pending.extend(items)

    def __delitem__(self, index):
        if not (isinstance(index, slice) and index.stop is None and index.step in (None, 1)):
            raise TypeError("Archives can only be cut back to an earlier length.")
        start = index.start or 0
        if start < 0:
            start = max(0, len(self) + start)
        if start >= self._keep:
            del self._pending[start - self._keep:]
        else:
            self._keep = start
            self._pending.clear()

    def __getitem__(self, index):
        if isinstance(index, slice):
            return list(self)[index]
        if index < 0:
            index += len(self)
        if not 0 <= index < len(self):
            raise IndexError("archive index out of range")
        if index >= self._keep:
            return self._pending[index - self._keep]
        for position, row in enumerate(self._saved.rows(self._keep)):
            if position == index:
                return _value(row)
        raise IndexError("archive index out of range")

    def __iter__(self):
        if self._saved is not None and self._keep:
            for row in self._saved.rows(self._keep):
                yield _value(row)
        yield from self._pending

    def __eq__(self, other):
        if isinstance(other, (ArchiveList, list, tuple)):
            return list(self) == list(other)
        return NotImplemented

    __hash__ = None

    def __repr__(self):
        return "ArchiveList(%d saved, %d new)" % (self._keep, len(self._pending))

    def fork(self):
        return ArchiveList(self._saved, keep=self._keep, pending=self._pending)

    __copy__ = fork

    def __deepcopy__(self, memo):
        return ArchiveList(self._saved, keep=self._keep, pending=copy.deepcopy(self._pending, memo))

    def replaced(self, items):
        """The list after an assignment of `items`: those become all the archives."""
        return ArchiveList(self._saved, keep=0, pending=items)


class Written:
    """The archive half of one save, done before its transcript is replaced."""
    __slots__ = ("saved", "created", "obsolete", "_source", "_count")

    def __init__(self, saved, *, created=None, obsolete=(), source=None, count=0):
        self.saved, self.created, self.obsolete = saved, created, list(obsolete)
        self._source, self._count = source, count

    @property
    def log(self):
        return self.saved.log() if self.saved is not None else None

    def settle(self, chat):
        """The transcript naming these archives is on disk: the chat now holds
        them as saved rows, and files no transcript names are removed."""
        current = dict.get(chat, "archives")
        if current is self._source and isinstance(current, ArchiveList):
            current._saved = self.saved
            current._keep = self.saved.total if self.saved is not None else 0
            del current._pending[:self._count]
        elif current is self._source and isinstance(current, list) and current:
            dict.__setitem__(chat, "archives", ArchiveList(self.saved, pending=current[self._count:]))
        elif current is not self._source and current is not None:
            # Replaced while this save ran: that list may still name the files
            # this save would remove, so they stay until its own save.
            return
        for path in self.obsolete:
            try:
                path.unlink()
            except OSError:
                pass

    def abandon(self):
        """The transcript was not replaced, so nothing names what this save started."""
        if self.created is not None:
            try:
                self.created.unlink()
            except OSError:
                pass


def _write_rows(fd, items):
    size = 0
    for item in items:
        data = (json.dumps({"type": "archive", "value": item}, ensure_ascii=False) + "\n").encode("utf-8")
        _write_all(fd, data)
        size += len(data)
    return size


def write(archives, directory, identifier):
    """Put a chat's archives on disk ahead of replacing its transcript.

    Nothing here changes what the transcript currently on disk names: an append
    only adds bytes past its recorded size, and anything else goes to a new
    file. Call `settle` once the new transcript is in place, `abandon` if it
    is not.
    """
    directory = Path(directory)
    source = archives
    if not isinstance(archives, ArchiveList):
        archives = ArchiveList(pending=list(archives or []))
    saved, keep, pending = archives._saved, archives._keep, list(archives._pending)
    count = len(pending)
    if saved is not None and saved.file and not os.path.lexists(saved.path):
        # Removed outside Provider Hub while the chat was open: its rows are
        # gone, and refusing every later save would lose the rest as well.
        keep = max(0, keep - saved.count)
        saved = SavedArchives(saved.directory, saved.chat, None, 0, 0, saved.inline, saved.source)
    if keep + count == 0:
        return Written(None, obsolete=files(directory, identifier), source=source, count=0)
    same_chat = saved is not None and saved.directory == directory and saved.chat == identifier
    if same_chat and saved.file and not saved.inline and keep == saved.count:
        if not pending:
            return Written(saved, source=source, count=0)
        fd = _open_regular(saved.path, os.O_WRONLY)
        try:
            # Bytes past the recorded size belong to no transcript: an earlier
            # save stopped between appending and replacing.
            os.ftruncate(fd, saved.size)
            os.lseek(fd, saved.size, os.SEEK_SET)
            size = saved.size + _write_rows(fd, pending)
            os.fsync(fd)
        finally:
            os.close(fd)
        result = SavedArchives(directory, identifier, saved.file, saved.count + count, size)
        return Written(result, source=source, count=count)
    name = "%s.%s%s" % (identifier, os.urandom(6).hex(), SUFFIX)
    path = directory / name
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        size = saved.copy_rows(keep, fd) if saved is not None and keep else 0
        size += _write_rows(fd, pending)
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        path.unlink(missing_ok=True)
        raise
    os.close(fd)
    obsolete = [other for other in files(directory, identifier) if other.name != name]
    result = SavedArchives(directory, identifier, name, keep + count, size)
    return Written(result, created=path, obsolete=obsolete, source=source, count=count)
