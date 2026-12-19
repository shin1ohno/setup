#!/usr/bin/env python3
"""The store of a ledger whose service is authoritative for the task record (M9 plan d6f96c738c684dad sections 2, 3).

ledger_store.open() returns a RemoteStore when the client config selects backend "remote", which only the in-process
test transport may do until the authority flip. The task record comes from the service and goes to it first; task.json
is the export of it that workers, hooks and brief.py read. Everything else of the ledger (locks, artifacts, inboxes,
journal, named records, watchers, lineage) stays with the files: RemoteStore inherits it from FileStore.

Which method answers from where:
- read_task, iter_tasks, owner_tasks and live_tasks answer from the service, proven current, or raise. They never turn
  to a file, so a decision may rest on them.
- view is for a display only. When the service cannot answer, it returns the exports and says so (stale, reason).
- The methods named after the file layout (task_path, task_names, task_dirs, has_task, read_task_bytes,
  read_task_text) are FileStore's and see the exports. watch.py reads them inside hooks, where nothing may wait for a
  network. They can be behind the service and must not decide anything.

How a record is proven current. Every task has a seq that each commit raises by one; the service reads are strongly
consistent.
- One record (read_task) is read from the service, never from the cache. Its seq travels with it (Record.base) and
  is the expected_seq of the save, so a write in between is a conflict.
- One owner's live tasks (live_tasks): the owner's index rows name every such task and its seq. A cached record is
  served only at the row's seq.
- Every task (iter_tasks): the change feed, which the service writes in the transaction of each commit, names every
  task committed since the cached cursor. A cached record is served only when its seq has reached the last one named.
  The first read, and one whose cursor is older than the feed keeps (2 days), takes the cursor first and lists the ids
  then: the other way round, a task created in between would be in neither. The feed re-reads an overlap of 60 s, so
  this holds while a commit takes less than that and the clocks of the functions agree within 50 s.
- A seq below one already seen means that the service lost writes (a restored table, or another one behind the same
  name). That is an error, "seq_regressed", and stays one: the cache is not overwritten. For a full read it shows only
  on the tasks the feed names.

The cache is <state>/record-cache/cache.jsonl, a ledger_client.CacheFile of {"seq", "sha256", "task"} entries; one
without a task is only known to have reached its seq. It is read before the service is asked and replaced whole
afterwards, without a lock: each file is consistent in itself, so the last writer wins and costs the others a fetch.

A save commits to the service and then exports. What a stop leaves behind:
- before the commit: nothing. After it, before the answer: the request is resent with its request_id and gets the
  first answer. After the process is gone, or before the export: the service is ahead of task.json, and the next
  command that reads the task under the ledger lock writes the export again.
- The lease a save needs is kept in <state>/leases/, per controller and holder. The claim is written down before it
  is sent, so the next process resends the same one. Only a lease that nobody ever held is claimed unasked;
  a superseded controller gets "lease_superseded" until somebody calls claim_lease.

Standard library only. ledger_client is imported here, so a files host never loads it through the seam.
"""

import collections
import contextlib
import hashlib
import json
import os
import time

import ledger_client as client
import ledger_model as model
import ledger_store

RECORD_SECONDS = 5.0    # the read before a write; 125 events took 520 ms
SAVE_SECONDS = 5.0      # a save or a claim with its resends
LIST_SECONDS = 10.0     # one owner's live tasks
FULL_SECONDS = 60.0     # every task; what was fetched is kept, so the next read goes on from there
VIEW_SECONDS = 2.0      # a display turns to the exports after this
TRIES = 3               # requests per question while the failure may pass
PAUSE = 0.1             # seconds between them
PASSING = frozenset({"network", "busy", "throttled"})
CACHE_DIR = "record-cache"
SOURCE = "ledger-store"  # a save's source when the caller names no tasks.py command

Held = collections.namedtuple("Held", "seq sha256 task")            # a record as the service holds it
View = collections.namedtuple("View", "tasks stale reason")         # what a display gets


class ServiceUnavailable(OSError):
    """The service gave no answer. kind is ledger_model.Unavailable's. Whether a save was committed is then unknown."""

    def __init__(self, kind, detail):
        super().__init__(f"ledger service unavailable: {detail}")
        self.kind = kind


class ServiceFailed(ValueError):
    """The service failed on this very request (HTTP 500), as on a task whose events it cannot replay."""

    kind = "internal"


class ServiceConflict(ValueError):
    """Somebody else was first. reason: conflict or save_diverged (the task), lease_superseded (the lease);
    current_seq is the seq, or the epoch, that the service is at."""

    def __init__(self, reason, current_seq):
        super().__init__(f"{reason}: the ledger service is at {current_seq}")
        self.reason, self.current_seq = reason, current_seq


class SeqRegressed(ValueError):
    """The service is behind a record it has served before."""

    def __init__(self, task_id, seq, known, cache):
        super().__init__(f"seq_regressed: the ledger service has task {task_id} at seq {seq}, but served seq {known} "
                         f"before. Was its table restored or replaced? Remove {cache} once that is settled")


class Record(dict):
    """A task record that remembers what it was read as: base is the Held it was copied from."""

    base = None


@contextlib.contextmanager
def service_errors():
    """The client's closed error set as what FileStore's callers handle: ValueError for a refusal, else OSError."""
    try:
        yield
    except model.Conflict as error:
        raise ServiceConflict(error.reason, error.current_seq) from None
    except (model.Rejected, client.Forbidden) as error:
        raise ValueError(str(error)) from None
    except client.InternalError as error:
        raise ServiceFailed(str(error)) from None
    except model.Unavailable as error:
        raise ServiceUnavailable(error.kind, str(error)) from None


def plain(task):
    """A copy of task as JSON reads it back."""
    return json.loads(json.dumps(task, ensure_ascii=False))


def handed_out(held):
    record = Record(plain(held.task))
    record.base = held
    return record


def is_live(task):
    """Whether the owner's index has a row for the task (ledger_model.owned_index)."""
    return task.get("state") not in model.TERMINAL or bool(task.get("report_pending", True))


class RemoteStore(ledger_store.FileStore):
    """FileStore with the service's task records."""

    backend = "remote"

    def __init__(self, root, config, *, state=None, remote_factory=None, clock=time.monotonic, sleep=time.sleep):
        super().__init__(root)
        self.config = config
        self.identity = client.service_identity(config)
        self.state = state if state is not None else client.state_dir()
        self.cache_file = self.state / CACHE_DIR / client.CACHE_FILE
        self.clock, self.sleep = clock, sleep
        self._remote_factory = remote_factory or (lambda: client.open_remote(config))
        self._remote = None
        self._locked = False
        # task id -> the Held of its first read since its last save here: what a plain dict is saved on. The first, not
        # the last: a dict in hand from an earlier read then conflicts instead of undoing what was written in between.
        self._bases = {}

    @property
    def remote(self):
        if self._remote is None:
            with service_errors():
                self._remote = self._remote_factory()
        return self._remote

    def _ask(self, request, deadline, patience=None):
        """request(deadline of this try), sent again after a failure that may pass. Every request made here may be
        repeated: it reads, or its request_id makes a resend the same request. patience: seconds one try may take."""
        for left in reversed(range(TRIES)):
            ends = deadline if patience is None else min(deadline, self.clock() + patience)
            try:
                return request(ends)
            except client.InternalError:
                raise
            except model.Unavailable as error:
                if not left or error.kind not in PASSING or self.clock() + PAUSE >= deadline:
                    raise
            self.sleep(PAUSE)

    # --- one record --------------------------------------------------------------------

    @contextlib.contextmanager
    def lock(self):
        with super().lock():
            self._locked = True
            try:
                yield
            finally:
                self._locked = False

    def _fetch(self, task_id, deadline):
        """The Held record of task_id; None when the service does not know the task."""
        try:
            answer = self._ask(lambda ends: self.remote.record(task_id, deadline=ends), deadline)
        except model.Rejected as error:
            if "unknown task" in str(error):
                return None
            raise
        held = Held(answer["seq"], answer["sha256"], answer["task"])
        if held.task.get("id") != task_id or model.task_digest(held.task) != held.sha256:
            raise model.Unavailable("network", f"the record of {task_id} does not match its digest")
        return held

    def read_task(self, task_id):
        """The task as the service holds it now. Under the ledger lock, an export that differs is written again."""
        self.task_path(task_id)   # refuses what is no task ID
        with service_errors():
            held = self._fetch(task_id, self.clock() + RECORD_SECONDS)
        if held is None:
            raise FileNotFoundError(f"the ledger service has no task {task_id}")
        known = self._bases.setdefault(task_id, held)
        if held.seq < known.seq:
            raise SeqRegressed(task_id, held.seq, known.seq, self.cache_file)
        if self._locked:
            self._repair(held.task)
        return handed_out(held)

    def _repair(self, task):
        try:
            current = self.read_task_bytes(task["id"])
        except OSError:
            current = None
        if current != model.render_task(task):
            super().save_task(task)

    def save_task(self, task, command=None, holder=None):
        """Commit task on the state it was read at, then export it. A record from read_task carries that state; a plain
        dict is saved on this process's first read of the task since its last save, or as a new task.

        command: the tasks.py command, for the event log. holder: who holds the lease of the task's owner; by default
        the owner."""
        task_id = task["id"]
        self.task_path(task_id)
        after = plain(task)
        base = getattr(task, "base", None) or self._bases.get(task_id)
        before = base.task if base is not None else {}
        sha256 = model.task_digest(after)
        if base is not None and sha256 == base.sha256:
            super().save_task(before)   # nothing to commit; its key order is the service's
            return
        actor = (before or after).get("owner") or ""
        deadline = self.clock() + SAVE_SECONDS
        with service_errors():
            payload, _whole = client.files_write(before, after, command or SOURCE)
            epoch = self._lease(actor, holder or actor, deadline)
            request_id = client.new_request_id("m9")
            answer = self._ask(lambda ends: self.remote.save(
                task_id, request_id=request_id, actor=actor, lease_epoch=epoch,
                expected_seq=base.seq if base is not None else 0, payload=payload, deadline=ends),
                deadline, client.TIMEOUT)
        held = self._bases[task_id] = Held(answer["seq"], sha256, after)
        if isinstance(task, Record):
            task.base = held
        super().save_task(after)

    # --- the lease ---------------------------------------------------------------------

    def claim_lease(self, controller, expected_epoch, holder=None):
        """Take controller's lease, which is at expected_epoch, for holder (the controller itself); the new epoch."""
        with service_errors():
            return self._lease(controller, holder or controller, self.clock() + SAVE_SECONDS, expected_epoch)

    def _lease(self, controller, holder, deadline, expected_epoch=None):
        """The epoch that holder has controller's lease at. Without expected_epoch: the one on file, else the claim on
        file whose answer was lost, else a claim of a lease nobody ever held."""
        directory = self.state / "leases"
        name = hashlib.sha256(json.dumps([self.identity, controller, holder]).encode()).hexdigest()[:32] + ".json"
        client.private_dir(self.state)
        with client.directory_lock(directory, blocking=True):
            record = client.read_json(directory / name) or {}
            if expected_epoch is None:
                if record.get("epoch"):
                    return record["epoch"]
                expected_epoch = record.get("expected_epoch", 0)
            if record.get("epoch") or record.get("expected_epoch") != expected_epoch:
                record = {"controller": controller, "holder": holder, "expected_epoch": expected_epoch, "epoch": None,
                          "request_id": client.new_request_id("lease")}
                client.write_private(directory / name, record)
            epoch = self._ask(lambda ends: self.remote.claim_lease(
                controller, holder, expected_epoch, ends, record["request_id"]), deadline, client.TIMEOUT)
            client.write_private(directory / name, {**record, "epoch": epoch})
            return epoch

    # --- lists -------------------------------------------------------------------------

    def live_tasks(self, owner, seconds=LIST_SECONDS):
        """owner's unfinished or unreported tasks, in id order."""
        deadline = self.clock() + seconds
        with service_errors(), self._cache() as cache:
            rows = self._ask(lambda ends: self.remote.live(owner, deadline=ends), deadline)
            found = []
            for task_id, seq in sorted((row["task"], row["seq"]) for row in rows):
                known = cache.entry(task_id).get("seq", 0)
                if seq < known:
                    raise SeqRegressed(task_id, seq, known, self.cache_file)
                self._reached(cache, task_id, seq)
                held = self._current(cache, task_id, deadline)
                if held is not None and held.task.get("owner") == owner:   # else handed over since the rows were read
                    found.append(handed_out(held))
            return found

    def iter_tasks(self, encoding=None, skip_unreadable=False, ordered=True):
        """Every task the service holds, in id order; with skip_unreadable, without those it cannot replay."""
        yield from self._every_task(FULL_SECONDS, skip_unreadable)

    def owner_tasks(self, owner):
        return [task for task in self.iter_tasks() if task.get("owner") == owner]

    def view(self, owner=None, seconds=VIEW_SECONDS):
        """For a display only: the live tasks of owner, or every task. stale: these are the exports, for reason."""
        try:
            return View(self._every_task(seconds, True) if owner is None else self.live_tasks(owner, seconds),
                        False, None)
        except (ServiceUnavailable, ServiceFailed) as error:
            exports = [task for task in super().iter_tasks(encoding="utf-8", skip_unreadable=True)
                       if isinstance(task, dict)
                       and (owner is None or task.get("owner") == owner and is_live(task))]
            return View(exports, True, str(error))

    def _every_task(self, seconds, skip_unreadable):
        deadline = self.clock() + seconds
        found = []
        with service_errors(), self._cache() as cache:
            self._follow_feed(cache, deadline)
            for task_id in sorted(cache.raw):
                try:
                    held = self._current(cache, task_id, deadline)
                except client.InternalError:
                    if not skip_unreadable:
                        raise
                    continue
                if held is not None:
                    found.append(handed_out(held))
        return found

    # --- the cache -----------------------------------------------------------------------

    @contextlib.contextmanager
    def _cache(self):
        """The cache as a CacheFile; what the read changed in it is written back, also when the read failed. Loaded
        before the service is asked, so that no seq in it can be newer than the answer."""
        found = client.read_plain(self.cache_file, client.CACHE_FILE_LIMIT)
        try:
            cache = client.CacheFile.load(found[0]) if found is not None else client.CacheFile()
        except client.CacheCorrupt:
            cache = client.CacheFile()
        if cache.head.get("identity") != self.identity:
            cache = client.CacheFile()
        head, raw = dict(cache.head), dict(cache.raw)
        try:
            yield cache
        finally:
            if (cache.head, cache.raw) != (head, raw):
                cache.head.update(version=client.CACHE_VERSION, identity=self.identity)
                with contextlib.suppress(OSError, client.ReadFallback):   # the next read fetches again
                    client.private_dir(self.state)
                    client.plain_private_dir(self.cache_file.parent)
                    client._write_bytes(self.cache_file, cache.dump())

    @staticmethod
    def _reached(cache, task_id, seq):
        """The service has the task at seq at least: forget a record that is older."""
        if seq > cache.entry(task_id).get("seq", 0):
            cache.put(task_id, {"seq": seq})

    def _current(self, cache, task_id, deadline):
        """The Held record at the seq the cache knows the task has reached, or a later one; None for a task the
        service does not have."""
        entry = cache.entry(task_id)
        if entry.get("task") is not None:
            return Held(entry["seq"], entry["sha256"], entry["task"])
        held = self._fetch(task_id, deadline)
        if held is None:
            cache.drop(task_id)
            return None
        if held.seq < entry.get("seq", 0):
            raise SeqRegressed(task_id, held.seq, entry["seq"], self.cache_file)
        cache.put(task_id, held._asdict())
        return held

    def _follow_feed(self, cache, deadline):
        """Bring the cache's ids and seqs up to the feed, and its cursor after them."""
        cursor = cache.head.get("cursor") or self._start(cache, deadline)
        while True:
            answer = self._ask(lambda ends: self.remote.changes(cursor, deadline=ends), deadline)
            if answer["cursor"].get("refresh"):   # the feed no longer reaches back to the cursor
                cursor = self._start(cache, deadline)
                continue
            for item in answer["changes"]:
                if type(item.get("seq")) is int:   # a commit; a worker's fact has none
                    self._reached(cache, item["task"], item["seq"])
            cursor = cache.head["cursor"] = {key: value for key, value in answer["cursor"].items() if key != "more"}
            if not answer["cursor"].get("more"):
                return

    def _start(self, cache, deadline):
        """A new cursor, and every id the service holds. No cached record is proven then; how far each had come
        stays known."""
        cursor = self._ask(lambda ends: self.remote.changes(deadline=ends), deadline)["cursor"]
        ids, after = [], None
        while True:
            page = self._ask(lambda ends: self.remote.task_list(after, deadline=ends), deadline)
            ids += page["tasks"]
            after = page["next"]
            if after is None:
                break
        known = {task_id: cache.entry(task_id).get("seq", 1) for task_id in ids}
        for task_id in list(cache.raw):
            cache.drop(task_id)
        for task_id, seq in known.items():
            cache.put(task_id, {"seq": seq})
        cache.head["cursor"] = cursor
        return cursor
