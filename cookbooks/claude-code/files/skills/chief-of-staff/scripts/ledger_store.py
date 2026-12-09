#!/usr/bin/env python3
"""The ledger storage seam (design 5898e407e00a4d22 sections 4.1 and 13, step M2).

Every script reaches the ledger through the store that `open(root)` returns. M2 ships one backend,
`FileStore`, which keeps today's file layout and its exact bytes:

    <root>/.lock                       ledger lock: exclusive for commands, shared for read-only sweeps
    <root>/.prune.lock                 prune.py's own non-blocking lock
    <root>/config.json                 optional backend selection, {"backend": "files"}
    <root>/<task id>/task.json         one task record (indent 2, ensure_ascii off, trailing newline)
    <root>/<task id>/inbox/<n>-...     worker messages; inbox/read/ holds acknowledged ones
    <root>/<task id>/<artifact>        briefs, envelopes, check outputs and logs (paths, see task_dir)
    <root>/journal/<YYYY-MM-DD>.md     controller journal, one "- HH:MM text" line per entry
    <root>/<name>.json                 named records (linear-parents.json, linear-projects.json)
    <root>/watchers/<key>.*            watcher records and PR window events (watch.py, pr_gate.py)
    <root>/.quota-lineage/<sha>.jsonl  lineage execution index (tasks.py keeps its hash chain logic)

`open()` reads <root>/config.json. An absent file means `files`; any other backend, an unreadable
file or one that is not a JSON object is refused with ConfigError (a ValueError), so a host never
silently falls back to files once a later step has moved it elsewhere.

Standard library only; module-level imports stay cheap because watch.py's status runs inside hooks.
"""

import contextlib
import json
import os
from pathlib import Path
import re
import stat

DEFAULT_ROOT = "~/.local/state/chief-of-staff"
CONFIG_NAME = "config.json"
BACKENDS = ("files",)
TASK_ID = re.compile(r"[a-f0-9]{16}")


class ConfigError(ValueError):
    """config.json selects a backend this build cannot open, or cannot be read as a JSON object."""


def default_root():
    """The ledger root: $COS_STATE_DIR, else ~/.local/state/chief-of-staff, resolved."""
    return Path(os.environ.get("COS_STATE_DIR", DEFAULT_ROOT)).expanduser().resolve()


def read_config(root):
    """The backend selection for root; {"backend": "files"} when <root>/config.json is absent."""
    path = Path(root) / CONFIG_NAME
    try:
        raw = path.read_bytes()
    except (FileNotFoundError, NotADirectoryError):
        # No config (or no root yet): files, and the command meets the root exactly as before M2.
        return {"backend": "files"}
    except OSError as error:
        raise ConfigError("ledger config %s cannot be read: %s" % (path, type(error).__name__)) from None
    try:
        config = json.loads(raw)
    except ValueError:
        raise ConfigError("ledger config %s is not valid JSON" % path) from None
    if not isinstance(config, dict):
        raise ConfigError("ledger config %s must be a JSON object" % path)
    backend = config.get("backend")
    if backend not in BACKENDS:
        raise ConfigError('ledger backend %s in %s is not supported yet; only "files" is'
                          % (json.dumps(backend, ensure_ascii=False), path))
    return config


def open(root=None):  # noqa: A001 - the seam's documented entry point (design 4.4)
    """The store for root (default_root() when None), as <root>/config.json selects."""
    root = default_root() if root is None else Path(root)
    read_config(root)
    return FileStore(root)


def plain_directory(path, create=False):
    """path itself and every ancestor must be a plain directory; with create, missing ones are made 0700."""
    path = Path(path).absolute()
    for parent in [*reversed(path.parents), path]:
        try:
            info = parent.lstat()
        except FileNotFoundError:
            if not create:
                raise
            parent.mkdir(mode=0o700)
            info = parent.lstat()
        if not stat.S_ISDIR(info.st_mode):
            raise ValueError('directory is not a plain directory: ' + str(parent))
    return path


@contextlib.contextmanager
def directory_fd(path, create=False):
    """Open an absolute directory by descriptor traversal, refusing symlinks.

    With `create`, the last component is created (0700) when missing.
    Yields None when the directory does not exist and was not to be created.
    """
    descriptors = []
    try:
        directory = os.open(path.anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        descriptors.append(directory)
        parts = path.parts[1:]
        for index, part in enumerate(parts):
            if create and index == len(parts) - 1:
                try:
                    os.mkdir(part, mode=0o700, dir_fd=directory)
                except FileExistsError:
                    pass
            try:
                directory = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW |
                                    os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=directory)
            except FileNotFoundError:
                yield None
                return
            except OSError:
                raise ValueError(f"{path} must be a real directory, not a link or file") from None
            descriptors.append(directory)
        yield directory
    finally:
        for descriptor in reversed(descriptors):
            os.close(descriptor)


def atomic_json(path, data, prefix, *, indent=None, encoding=None, fsync=False, make_parent=False):
    """Write data as JSON plus a newline to a temporary file beside path, then rename it over path."""
    import tempfile
    if make_parent:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=prefix, dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding=encoding) as stream:
            json.dump(data, stream, ensure_ascii=False, indent=indent)
            stream.write("\n")
            if fsync:
                stream.flush()
                os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


class Inbox:
    """One task's unread inbox, held open by descriptor for one listing (tasks.py inbox)."""

    def __init__(self, fd):
        self.fd = fd

    def names(self):
        return os.listdir(self.fd)

    def read(self, name, limit):
        """(bytes, None), or (None, reason) for an entry that is not a readable regular file of at most
        limit bytes. Raises FileNotFoundError when the entry left the inbox meanwhile."""
        info = os.stat(name, dir_fd=self.fd, follow_symlinks=False)
        if not stat.S_ISREG(info.st_mode):
            return None, "not a regular file"
        if info.st_size > limit:
            return None, "exceeds %d KiB" % (limit // 1024)
        try:
            descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC |
                                 os.O_NOCTTY, dir_fd=self.fd)
        except OSError:
            return None, "cannot be opened as a regular file"
        try:
            if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                return None, "not a regular file"
            data = os.read(descriptor, limit + 1)
        finally:
            os.close(descriptor)
        if len(data) > limit:
            return None, "exceeds %d KiB" % (limit // 1024)
        return data, None


class FileStore:
    """Today's file ledger under one root directory."""

    backend = "files"

    def __init__(self, root):
        self.root = Path(root)

    # --- locks -----------------------------------------------------------------

    @contextlib.contextmanager
    def lock(self):
        """Exclusive ledger lock for a command; creates the root (0700 parents) and .lock (0600)."""
        import fcntl
        plain_directory(self.root, create=True)
        fd = os.open(self.root / '.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as lock:
            if not stat.S_ISREG(os.fstat(lock.fileno()).st_mode):
                raise ValueError('ledger lock must be a regular file')
            os.chmod(lock.name, 0o600)
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    def lock_exists(self):
        return (self.root / ".lock").exists()

    @contextlib.contextmanager
    def shared_lock(self):
        """Shared lock for a read-only sweep; never creates or chmods .lock (absent: FileNotFoundError)."""
        import fcntl
        with (self.root / ".lock").open("r") as lock:
            fcntl.flock(lock, fcntl.LOCK_SH)
            yield

    def try_prune_lock(self):
        """prune.py's lock file object, held until it is closed or the process exits; None when busy."""
        import fcntl
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        lock = (self.root / ".prune.lock").open("a")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            lock.close()
            return None
        return lock

    # --- task records ----------------------------------------------------------

    def task_path(self, task_id):
        if not TASK_ID.fullmatch(task_id):
            raise ValueError("invalid task ID")
        return self.root / task_id / "task.json"

    def task_dir(self, task_id):
        """The task's directory: its record, inbox and artifact files (briefs, envelopes, checks, logs)."""
        return self.task_path(task_id).parent

    def entry_dir(self, name):
        """<root>/<name> for a name from task_names() or a stored task id; not validated."""
        return self.root / name

    def read_task(self, task_id):
        return json.loads(self.task_path(task_id).read_text(encoding="utf-8"))

    def save_task(self, task):
        path = self.task_path(task["id"])
        path.parent.mkdir(mode=0o700, exist_ok=True)
        atomic_json(path, task, ".task-", indent=2, encoding="utf-8", fsync=True)

    def iter_tasks(self, encoding=None, skip_unreadable=False, ordered=True):
        """Every parsed <root>/*/task.json, in path order unless ordered is False (directory order, for a
        search that stops at its first match)."""
        paths = self.root.glob("*/task.json")
        for path in sorted(paths) if ordered else paths:
            if not skip_unreadable:
                yield json.loads(path.read_text(encoding=encoding))
                continue
            try:
                task = json.loads(path.read_text(encoding=encoding))
            except (OSError, ValueError):
                continue
            yield task

    def task_dirs(self):
        """Every directory holding a task.json, in path order."""
        return sorted(p.parent for p in self.root.glob("*/task.json"))

    def task_names(self):
        """sorted(os.listdir(root)): every entry, task or not; raises OSError when root is unreadable."""
        return sorted(os.listdir(self.root))

    def has_task(self, name):
        return (self.root / name / "task.json").is_file()

    def read_task_bytes(self, name):
        """The raw bytes of <root>/<name>/task.json; raises OSError."""
        return (self.root / name / "task.json").read_bytes()

    def read_task_text(self, name, encoding=None):
        return (self.root / name / "task.json").read_text(encoding=encoding)

    def has_artifact(self, name, file_name):
        return (self.root / name / file_name).exists()

    def write_artifact_text(self, name, file_name, text):
        (self.root / name / file_name).write_text(text, encoding="utf-8")

    # --- named records -----------------------------------------------------------

    def read_records(self, name):
        path = self.root / name
        return json.loads(path.read_text()) if path.exists() else {}

    def save_records(self, name, records):
        atomic_json(self.root / name, records, ".linear-", indent=2, fsync=True)

    def root_path(self, name):
        """A file or directory directly under the root that is not a task (reports, takeover runs)."""
        return self.root / name

    def read_root_text(self, name, encoding="utf-8"):
        return (self.root / name).read_text(encoding=encoding)

    def replace_root_text(self, name, text):
        """Write <root>/<name>.tmp, then rename it over <root>/<name>."""
        path = self.root / name
        temporary = path.with_name(path.name + ".tmp")
        temporary.write_text(text)
        os.replace(temporary, path)
        return path

    # --- journal -----------------------------------------------------------------

    def append_journal(self, day, entry):
        """Append one entry to journal/<day> (0600, created on first use); returns the file's path."""
        with directory_fd(self.root / "journal", create=True) as journal_fd:
            descriptor = os.open(day, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW |
                                 os.O_CLOEXEC | os.O_NONBLOCK, 0o600, dir_fd=journal_fd)
            try:
                if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                    raise ValueError("the journal file must be a regular file")
                os.write(descriptor, entry.encode("utf-8"))
            finally:
                os.close(descriptor)
        return self.root / "journal" / day

    # --- inbox ---------------------------------------------------------------------

    @contextlib.contextmanager
    def inbox(self, name):
        """The task's unread inbox as an Inbox, or None when it has none (symlinks refused)."""
        with directory_fd(self.root / name / "inbox") as inbox_fd:
            yield None if inbox_fd is None else Inbox(inbox_fd)

    def ack_inbox(self, name, entry):
        """Move one unread inbox entry into inbox/read/ by rename; never opens or follows it."""
        with directory_fd(self.root / name / "inbox") as inbox_fd:
            if inbox_fd is None:
                raise ValueError("the task has no inbox")
            try:
                os.stat(entry, dir_fd=inbox_fd, follow_symlinks=False)
            except FileNotFoundError:
                raise ValueError("no such unread inbox entry") from None
            try:
                os.mkdir("read", mode=0o700, dir_fd=inbox_fd)
            except FileExistsError:
                pass
            try:
                read_fd = os.open("read", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                                  dir_fd=inbox_fd)
            except OSError:
                raise ValueError("inbox/read must be a real directory") from None
            try:
                try:
                    os.stat(entry, dir_fd=read_fd, follow_symlinks=False)
                    raise ValueError("inbox/read already holds an entry with this name")
                except FileNotFoundError:
                    pass
                os.rename(entry, entry, src_dir_fd=inbox_fd, dst_dir_fd=read_fd)
            finally:
                os.close(read_fd)

    def inbox_names(self, name):
        """sorted(os.listdir(<root>/<name>/inbox)) by path (watch.py's view); raises OSError."""
        return sorted(os.listdir(self.root / name / "inbox"))

    def read_inbox_file(self, name, entry, limit):
        """At most limit + 1 bytes of one inbox entry opened by path without following a final symlink;
        None when it cannot be opened or is not a regular file (watch.py's view)."""
        try:
            descriptor = os.open(self.root / name / "inbox" / entry, os.O_RDONLY | os.O_NOFOLLOW |
                                 os.O_NONBLOCK | os.O_CLOEXEC | os.O_NOCTTY)
        except OSError:
            return None
        try:
            if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                return None
            return os.read(descriptor, limit + 1)
        finally:
            os.close(descriptor)

    # --- watchers ------------------------------------------------------------------

    def watcher_path(self, name):
        return self.root / "watchers" / name

    def read_watcher(self, name, default):
        try:
            return json.loads(self.watcher_path(name).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return default

    def read_watcher_bytes(self, name):
        return self.watcher_path(name).read_bytes()

    def write_watcher(self, name, data):
        """Atomic private write (watchers/ is created 0700)."""
        path = self.watcher_path(name)
        atomic_json(path, data, "." + path.name + ".", encoding="utf-8", make_parent=True)

    def remove_watcher(self, name):
        try:
            self.watcher_path(name).unlink()
        except FileNotFoundError:
            pass

    def append_watcher(self, name, line):
        """Append one line (bytes) to watchers/<name>, created 0600 with its directory 0700."""
        directory = self.root / "watchers"
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        descriptor = os.open(directory / name, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW |
                             os.O_CLOEXEC, 0o600)
        try:
            os.write(descriptor, line)
        finally:
            os.close(descriptor)

    # --- lineage -----------------------------------------------------------------------

    def lineage_dir(self):
        """Directory of the lineage execution index; tasks.py owns its hash-chain reads and appends."""
        return self.root / ".quota-lineage"
