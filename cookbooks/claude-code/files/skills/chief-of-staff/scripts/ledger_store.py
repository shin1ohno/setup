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

Step M4w adds `SqliteStore` (sqlite_store.py) for a work-boundary host (design 4.3-4.5). The client config
that the cos-ledger-client cookbook renders, ~/.config/cos-ledger/config.json ($COS_LEDGER_CONFIG in tests),
selects it for the ledger root it names ("ledger_root", default ~/.local/state/chief-of-staff):

    {"schema": 1, "boundary": "work", "backend": "sqlite", "path": "~/.local/state/cos-ledger/ledger.sqlite3"}

Any other client backend ("files", or "dual", which tasks.py's mirror handles) leaves the root on files, and
a root that is not the config's ledger root (a test ledger) always stays on its own config.json. Every
config read here passes the work boundary guard, which fails closed (ConfigError): boundary "work" runs only
a local backend ("files" or "sqlite") and carries no personal AWS field (function URLs, role ARNs, region,
profile or session name, or any value that names an AWS ARN or endpoint); backend "sqlite" needs boundary
"work" and an absolute path. Rollback (design 4.5): set the client config's backend to "files", or export
the store with `ledger_export.py --from sqlite:<path> --to files:<dir>` and point COS_STATE_DIR at <dir>.

Step M7 adds remote reads: when the client config (backend "dual") also sets "reads": "remote" for this
root, read_tasks() and read_open_pr_tasks() take task records from the read function through
ledger_client.RemoteReads, and the files answer whenever it cannot (ledger_client's "Remote reads" section).
The files stay authoritative and every write still goes to them; rollback is to drop "reads".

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
BACKENDS = ("files", "sqlite")
TASK_ID = re.compile(r"[a-f0-9]{16}")
CLIENT_CONFIG_ENV = "COS_LEDGER_CONFIG"
DEFAULT_CLIENT_CONFIG = "~/.config/cos-ledger/config.json"
WORK_BOUNDARY = "work"
BOUNDARIES = (None, "personal", WORK_BOUNDARY)
LOCAL_BACKENDS = ("files", "sqlite")   # what a work-boundary host may run: nothing leaves the host
# Client config keys that only the personal AWS backend reads (ledger_client.remote_config, design 4.4).
AWS_KEYS = ("urls", "roles", "region", "source_profile", "session_name", "profile", "aws_profile")
# A value naming an AWS ARN or endpoint: IAM role ARNs, Lambda function URLs, any amazonaws.com host.
AWS_VALUE = re.compile(r"arn:aws[a-z-]*:|lambda-url\.|\.on\.aws\b|amazonaws\.com", re.IGNORECASE)


class ConfigError(ValueError):
    """config.json selects a backend this build cannot open, or cannot be read as a JSON object."""


def default_root():
    """The ledger root: $COS_STATE_DIR, else ~/.local/state/chief-of-staff, resolved."""
    return Path(os.environ.get("COS_STATE_DIR", DEFAULT_ROOT)).expanduser().resolve()


def aws_fields(config):
    """Where a config carries something of the personal AWS backend: AWS_KEYS at the top level and every
    value (at any depth, keys included) that names an AWS ARN or endpoint; dotted paths, sorted."""
    found = {key for key in AWS_KEYS if key in config}

    def walk(value, where):
        if isinstance(value, dict):
            for key, inner in value.items():
                if AWS_VALUE.search(str(key)):
                    found.add(where + str(key))
                walk(inner, where + str(key) + ".")
        elif isinstance(value, list):
            for index, inner in enumerate(value):
                walk(inner, where + str(index) + ".")
        elif isinstance(value, str) and AWS_VALUE.search(value):
            found.add(where.rstrip("."))

    walk(config, "")
    return sorted(found)


def check_boundary(config, path):
    """Refuse (ConfigError) a config that could route work data off the host (design 4.4, 9.7, C13)."""
    boundary, backend = config.get("boundary"), config.get("backend", "files")
    if boundary not in BOUNDARIES:
        raise ConfigError("ledger config %s: boundary %s is neither \"personal\" nor \"work\""
                          % (path, json.dumps(boundary, ensure_ascii=False)))
    if boundary == WORK_BOUNDARY:
        if backend not in LOCAL_BACKENDS:
            raise ConfigError("ledger config %s: boundary \"work\" runs only a local backend (\"files\" or "
                              "\"sqlite\"), not %s" % (path, json.dumps(backend, ensure_ascii=False)))
        found = aws_fields(config)
        if found:
            raise ConfigError("ledger config %s: boundary \"work\" carries no personal AWS field; found %s"
                              % (path, ", ".join(found)))
    if backend == "sqlite":
        if boundary != WORK_BOUNDARY:
            raise ConfigError("ledger config %s: backend \"sqlite\" is for boundary \"work\"" % path)
        location = config.get("path")
        if not isinstance(location, str) or not Path(location).expanduser().is_absolute():
            raise ConfigError("ledger config %s: backend \"sqlite\" needs an absolute \"path\" (~ allowed)" % path)
    return config


def _read_object(path, what):
    """The JSON object at path; None when the file (or its directory) is absent; ConfigError otherwise."""
    try:
        raw = path.read_bytes()
    except (FileNotFoundError, NotADirectoryError):
        return None
    except OSError as error:
        raise ConfigError("%s %s cannot be read: %s" % (what, path, type(error).__name__)) from None
    try:
        config = json.loads(raw)
    except ValueError:
        raise ConfigError("%s %s is not valid JSON" % (what, path)) from None
    if not isinstance(config, dict):
        raise ConfigError("%s %s must be a JSON object" % (what, path))
    return config


def read_config(root):
    """The backend selection in <root>/config.json; {"backend": "files"} when the file is absent."""
    path = Path(root) / CONFIG_NAME
    config = _read_object(path, "ledger config")
    if config is None:
        # No config (or no root yet): files, and the command meets the root exactly as before M2.
        return {"backend": "files"}
    backend = config.get("backend")
    if backend not in BACKENDS:
        raise ConfigError('ledger backend %s in %s is not supported yet; only "files" is'
                          % (json.dumps(backend, ensure_ascii=False), path))
    return check_boundary(config, path)


def client_config_path():
    return Path(os.environ.get(CLIENT_CONFIG_ENV) or DEFAULT_CLIENT_CONFIG).expanduser()


def read_client_config(path=None):
    """The client config (the cos-ledger-client cookbook's file) after the boundary guard; None when absent."""
    path = Path(path) if path is not None else client_config_path()
    config = _read_object(path, "ledger client config")
    return None if config is None else check_boundary(config, path)


def ledger_root_of(config):
    return Path(config.get("ledger_root") or DEFAULT_ROOT).expanduser().resolve()


def open(root=None, *, client_config=None):  # noqa: A001 - the seam's documented entry point (design 4.4)
    """The store for root (default_root() when None): SqliteStore when the client config selects sqlite for
    this root, else what <root>/config.json selects. The two must agree when both name the backend."""
    root = default_root() if root is None else Path(root)
    config = read_config(root)
    client = read_client_config(client_config)
    if client is not None and client.get("backend") == "sqlite" and ledger_root_of(client) == root.resolve():
        if (root / CONFIG_NAME).exists() and config.get("backend") != "sqlite":
            raise ConfigError("ledger config %s selects %s but the client config selects \"sqlite\" for this root"
                              % (root / CONFIG_NAME, json.dumps(config.get("backend"), ensure_ascii=False)))
        config = client
    if config.get("backend") == "sqlite":
        return open_sqlite(root, config)
    return FileStore(root)


def open_sqlite(root, config):
    """SqliteStore over config["path"]; its locks and watcher records stay under root. Imported on demand,
    so a files host never loads sqlite3 or the kernel."""
    import sys
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    import sqlite_store
    path = Path(config["path"]).expanduser()
    try:
        return sqlite_store.SqliteStore(path, FileStore(root))
    except OSError as error:
        raise ConfigError("ledger sqlite store %s cannot be opened: %s" % (path, error)) from None


_READS = {}


def _sibling(name):
    """A module beside this file, importable under -I too (watch.py and the hooks run it that way)."""
    import sys
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    return __import__(name)


def remote_reads(root, client_config=None):
    """ledger_client.RemoteReads when the client config selects "reads": "remote" for this ledger root (design
    13, M7), else None. Cached per config file version and root, so one process keeps one connection and cache
    handle. A config that sets reads but cannot run them (another backend, an unknown value) is refused with
    ConfigError (fail closed); an absent config or reads "files" costs one stat and one small read."""
    path = Path(client_config) if client_config is not None else client_config_path()
    try:
        info = path.stat()
    except (FileNotFoundError, NotADirectoryError):
        return None
    key = (str(path), info.st_mtime_ns, info.st_size, str(Path(root).resolve()))
    if key not in _READS:
        config = read_client_config(path)
        reads = None
        if config is not None and config.get("reads", "files") != "files":
            client = _sibling("ledger_client")
            try:
                reads = client.open_reads(path, root)
            except client.ConfigError as error:
                raise ConfigError(str(error)) from None
        _READS[key] = reads
    return _READS[key]


def read_tasks(store, command=None, **options):
    """Every task of the ledger in path order (FileStore.iter_tasks's order and options): from the read function
    when remote reads are selected for the store's root and it answers, else from the store's files."""
    reads = remote_reads(store.root) if type(store) is FileStore else None
    if reads is not None:
        ids = [path.name for path in store.task_dirs()]
        try:
            found = reads.tasks(ids, command=command)
        except reads.Fallback:
            pass
        else:
            return [task for task in (found[task_id] if task_id in found else task_file(store, task_id, **options)
                                      for task_id in ids) if task is not None]
    return list(store.iter_tasks(**options))


def task_file(store, task_id, encoding=None, skip_unreadable=False, ordered=True):
    """One task read from its file as iter_tasks reads it: for a task the service does not know."""
    try:
        return json.loads((store.root / task_id / "task.json").read_text(encoding=encoding))
    except (OSError, ValueError):
        if skip_unreadable:
            return None
        raise


def read_open_pr_tasks(store, command=None):
    """The tasks with a pull request lacking a merge or close record, in id order, from the read function
    (PR#OPEN); None when remote reads are not selected or the service cannot answer (read the files)."""
    reads = remote_reads(store.root) if type(store) is FileStore else None
    if reads is None:
        return None
    try:
        found = reads.open_pr_tasks(command=command)
    except reads.Fallback:
        return None
    if reads.missing:   # PR#OPEN names a task the service cannot read: let the files answer
        return None
    return [found[task_id] for task_id in sorted(found)]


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
