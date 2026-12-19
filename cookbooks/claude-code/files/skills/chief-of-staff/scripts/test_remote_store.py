"""The store of a ledger whose service is authoritative (remote_store.py; M9 plan d6f96c738c684dad sections 2, 3, T3).

Every case opens the store through ledger_store.open() with a client config whose transport is inproc: signed requests
answered in this process by lambda_handler over a SQLite store. No case reaches a real service. `Host` is one machine:
its own ledger root and client state, over a service that several hosts may share.

The cases check the selection (a live config is refused), the order of a save (commit, then export), what each stop
in between leaves behind, the compare-and-swap, the lease, and which FileStore methods stay with the files.
test_ledger_freshness.py checks the lists; RemoteStoreContract in test_ledger_store_contract.py the shared contract.
"""

import contextlib
import inspect
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest import mock

import ledger_client
import ledger_model as model
import ledger_store

A, B, C = "a" * 16, "b" * 16, "c" * 16
OWNER, OTHER = "hc:default#t1", "hc:default#t2"
URLS = {name: "https://" + name[0] * 32 + ".lambda-url.ap-northeast-1.on.aws/" for name in ("control", "read", "work")}
ROLES = {name: f"arn:aws:iam::123456789012:role/cos-ledger-{name}" for name in ("controller", "reader", "worker")}
LIVE = {"schema": 1, "boundary": "personal", "backend": "remote", "region": "ap-northeast-1", "urls": URLS,
        "roles": ROLES, "source_profile": "test", "session_name": "pro-dev"}


def new_task(task_id, owner=OWNER, **fields):
    return {"id": task_id, "owner": owner, "topic": "Topic é", "state": "queued", "attempts": [],
            "history": [{"at": "2026-12-20T00:00:00+00:00", "state": "queued", "note": "Task created", "evidence": []}],
            "report_pending": False, "created_at": "2026-12-20T00:00:00+00:00",
            "updated_at": "2026-12-20T00:00:00+00:00", **fields}


def noted(task, note, **fields):
    """task changed in place as a tasks.py command changes it: a history line and perhaps some fields."""
    task.update(fields)
    task["history"].append({"at": task["updated_at"], "state": task["state"], "note": note, "evidence": []})
    return task


def notes(task):
    return [line["note"] for line in task["history"]]


class Host:
    """One machine with a remote-inproc client config."""

    def __init__(self, base, name="one", service=None):
        self.base = Path(base) / name
        self.base.mkdir(mode=0o700)
        self.root, self.state = self.base / "state", self.base / "client-state"
        self.root.mkdir(mode=0o700)
        self.config, self.down = self.base / "client-config.json", self.base / "down"
        self.service = Path(service or self.base / "service.sqlite3")
        self.config.write_text(json.dumps({**LIVE, "transport": "inproc", "inproc_store": str(self.service),
                                           "inproc_fail": str(self.down), "ledger_root": str(self.root)}))
        self.opened = 0

    def env(self):
        return mock.patch.dict(os.environ, {"COS_LEDGER_CONFIG": str(self.config), "COS_LEDGER_STATE": str(self.state)})

    def open(self):
        """A store as a new process has it: nothing remembered but what is on disk."""
        self.opened += 1
        os.utime(self.config, ns=(self.opened, self.opened))   # ledger_store keeps one store per config version
        with self.env():
            store = ledger_store.open(self.root)
            getattr(store, "remote", None)   # the in-process service is opened under this environment
        return store

    def exported(self, task_id):
        return json.loads((self.root / task_id / "task.json").read_text(encoding="utf-8"))


class Wire:
    """store.remote with every request recorded, and `after`/`before` hooks {op: function} around them."""

    def __init__(self, store, before=None, after=None):
        self.inner, self.sent = store.remote, []
        self.before, self.after = dict(before or {}), dict(after or {})
        original = self.inner.call

        def call(function, op, *, deadline=None, **arguments):
            name = arguments["command"]["type"] if op == "submit" else op
            self.sent.append((name, arguments))
            for hooks, when in ((self.before, "before"), (self.after, "after")):
                if when == "after":
                    answer = original(function, op, deadline=deadline, **arguments)
                if name in hooks:
                    hooks[name]()
            return answer
        self.inner.call = call

    def ops(self):
        return [name for name, _arguments in self.sent]

    def arguments(self, name):
        return [arguments for op, arguments in self.sent if op == name]


def lose(times=1):
    """A hook that loses the answer of a request (or, as a before hook, the request) `times` times."""
    left = [times]

    def hook():
        if left[0]:
            left[0] -= 1
            raise model.Unavailable("network", "lost in the test")
    return hook


class RemoteCase(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.base = Path(directory.name)
        self.one = Host(self.base, "one")

    def second_host(self):
        return Host(self.base, "two", service=self.one.service)

    def saved(self, *tasks):
        store = self.one.open()
        for task in tasks:
            store.save_task(task)
        return store


class SelectionTest(RemoteCase):
    def test_a_live_config_with_backend_remote_is_refused(self):
        """Only the test transport may select the backend: the authority flip is a change of its own."""
        with self.one.env():
            self.assertEqual(ledger_store.open(self.one.root).backend, "remote")
            inproc = json.loads(self.one.config.read_text())
            for name, config in {"no transport": LIVE, "another transport": {**inproc, "transport": "https"},
                                 "boundary work": {**inproc, "boundary": "work"}}.items():
                self.one.config.write_text(json.dumps({**config, "ledger_root": str(self.one.root)}))
                with self.subTest(name), self.assertRaises(ledger_store.ConfigError):
                    ledger_store.open(self.one.root)
        self.assertEqual(list(self.one.root.iterdir()), [])

    def test_the_default_config_path_never_selects_the_backend(self):
        """The path every host's real config has is refused also with the test transport."""
        home = self.base / "home"
        path = home / ".config" / "cos-ledger" / "config.json"
        path.parent.mkdir(parents=True)
        path.write_text(self.one.config.read_text())
        for named in ("", str(path)):
            with self.subTest(named), mock.patch.dict(os.environ, {"HOME": str(home), "COS_LEDGER_CONFIG": named}):
                with self.assertRaises(ledger_store.ConfigError):
                    ledger_store.open(self.one.root)

    def test_another_root_stays_on_its_files(self):
        other = self.base / "other"
        other.mkdir()
        with self.one.env():
            self.assertIs(type(ledger_store.open(other)), ledger_store.FileStore)

    def test_a_root_that_names_files_itself_is_refused(self):
        (self.one.root / "config.json").write_text('{"backend": "files"}')
        with self.one.env(), self.assertRaises(ledger_store.ConfigError):
            ledger_store.open(self.one.root)

    def test_every_filestore_method_is_assigned_to_the_service_or_the_files(self):
        """A method added to FileStore must be placed here: inherited, it would read an export as if it decided."""
        store = self.one.open()
        files = {"lock_exists", "shared_lock", "try_prune_lock", "task_path", "task_dir", "entry_dir", "repair_index",
                 "task_dirs", "task_names", "has_task", "read_task_bytes", "read_task_text", "has_artifact",
                 "write_artifact_text", "read_records", "save_records", "root_path", "read_root_text",
                 "replace_root_text", "append_journal", "inbox", "ack_inbox", "inbox_names", "read_inbox_file",
                 "watcher_path", "read_watcher", "read_watcher_bytes", "write_watcher", "remove_watcher",
                 "append_watcher", "lineage_dir"}
        public = {name for name, _ in inspect.getmembers(ledger_store.FileStore, inspect.isfunction)
                  if not name.startswith("_")}
        own = {name for name in public if getattr(type(store), name) is not getattr(ledger_store.FileStore, name)}
        self.assertEqual(own, {"lock", "read_task", "save_task", "iter_tasks", "owner_tasks"})
        self.assertEqual(public - own, files)


class SaveTest(RemoteCase):
    def test_a_save_commits_then_exports_the_bytes_filestore_writes(self):
        store = self.one.open()
        unexported = []
        Wire(store, after={"save": lambda: unexported.append(not (self.one.root / A).exists())})
        store.save_task(new_task(A))
        task = noted(store.read_task(A), "asked", state="needs-user")
        store.save_task(task)
        self.assertEqual(unexported[0], True)
        self.assertEqual((self.one.root / A / "task.json").read_bytes(), model.render_task(task))
        self.assertEqual(self.second_host().open().read_task(A), task)

    def test_a_write_fails_closed_when_the_service_is_down(self):
        store = self.saved(new_task(A))
        task = noted(store.read_task(A), "asked", state="needs-user")
        before = (self.one.root / A / "task.json").read_bytes()
        self.one.down.write_text("503")
        with self.assertRaises(OSError):
            store.save_task(task)
        with self.assertRaises(OSError):
            store.save_task(new_task(B))
        with self.assertRaises(OSError) as caught:   # nor does the read before a write turn to the file
            store.read_task(A)
        self.assertNotIsInstance(caught.exception, FileNotFoundError)
        self.assertEqual((self.one.root / A / "task.json").read_bytes(), before)
        self.assertFalse((self.one.root / B).exists())
        self.one.down.unlink()
        store.save_task(task)   # nothing was committed meanwhile, so the same save still applies
        self.assertEqual(self.one.exported(A)["state"], "needs-user")

    def test_a_write_in_between_is_a_conflict_and_leaves_the_export(self):
        self.saved(new_task(A))
        first, second = self.one.open(), self.one.open()
        mine, theirs = first.read_task(A), second.read_task(A)
        second.save_task(noted(theirs, "theirs"))
        with self.assertRaises(ValueError) as caught:
            first.save_task(noted(mine, "mine"))
        self.assertEqual(caught.exception.reason, "conflict")
        self.assertEqual(notes(self.one.exported(A)), ["Task created", "theirs"])
        first.save_task(noted(first.read_task(A), "mine"))
        self.assertEqual(notes(self.one.exported(A)), ["Task created", "theirs", "mine"])

    def test_a_record_read_before_a_newer_read_keeps_its_own_seq(self):
        """Reading again must not make an older record in hand saveable over what was written in between."""
        self.saved(new_task(A))
        store = self.one.open()
        old = store.read_task(A)
        other = self.one.open()
        other.save_task(noted(other.read_task(A), "theirs"))
        store.read_task(A)
        for name, record in {"the record": old, "a plain copy": json.loads(json.dumps(old))}.items():
            with self.subTest(name), self.assertRaises(ValueError):
                store.save_task(noted(record, "mine"))
        self.assertEqual(notes(self.one.open().read_task(A)), ["Task created", "theirs"])

    def test_a_task_that_exists_is_not_created_again(self):
        self.saved(new_task(A))
        with self.assertRaises(ValueError):
            self.one.open().save_task(new_task(A, topic="another"))
        self.assertEqual(self.one.exported(A)["topic"], "Topic é")

    def test_one_record_can_be_saved_repeatedly(self):
        store = self.saved(new_task(A))
        task = store.read_task(A)
        for index in range(3):
            store.save_task(noted(task, f"step {index}"))
        self.assertEqual(notes(self.one.open().read_task(A)), ["Task created", "step 0", "step 1", "step 2"])

    def test_a_lost_answer_is_asked_for_again_with_the_same_request(self):
        store = self.saved(new_task(A))
        wire = Wire(store, after={"save": lose()})
        store.save_task(noted(store.read_task(A), "once"))
        sent = [arguments["command"] for arguments in wire.arguments("save")]
        self.assertEqual(len(sent), 2)
        self.assertEqual(sent[0], sent[1])
        self.assertEqual(notes(self.one.open().read_task(A)), ["Task created", "once"])
        self.assertEqual(notes(self.one.exported(A)), ["Task created", "once"])

    def test_the_next_command_repairs_an_export_that_a_stop_left_behind(self):
        """Committed, but the process ended before the answer or before the export."""
        store = self.saved(new_task(A))
        Wire(store, after={"save": lose(99)})
        with self.assertRaises(OSError):
            store.save_task(noted(store.read_task(A), "committed"))
        self.assertEqual(notes(self.one.exported(A)), ["Task created"])
        later = self.one.open()
        self.assertEqual(notes(later.read_task(A)), ["Task created", "committed"])
        self.assertEqual(notes(self.one.exported(A)), ["Task created"])   # a reader without the lock writes nothing
        with later.lock():
            task = later.read_task(A)
        self.assertEqual((self.one.root / A / "task.json").read_bytes(), model.render_task(task))

    def test_a_secret_is_refused_before_anything_is_written(self):
        store = self.one.open()
        with self.assertRaises(ValueError):
            store.save_task(new_task(A, topic="AKIA" + "ABCDEFGHIJKLMNOP"))
        self.assertFalse((self.one.root / A).exists())

    def test_a_record_that_does_not_match_its_digest_is_not_used(self):
        store = self.saved(new_task(A))
        record = store.remote.record
        store.remote.record = lambda *args, **kwargs: {**record(*args, **kwargs), "sha256": "0" * 64}
        with self.assertRaises(OSError):
            store.read_task(A)

    def test_one_record_of_125_events_is_read_within_the_limit(self):
        """Plan T3: the read before a write may take 5 s; the longest history on pro-dev has 124 lines."""
        store = self.saved(new_task(A))
        task = store.read_task(A)
        for index in range(124):
            store.save_task(noted(task, f"line {index} " + "x" * 400))
        fresh = self.one.open()
        self.assertGreaterEqual(fresh.remote.record(A)["seq"], 125)
        started = time.monotonic()
        read = fresh.read_task(A)
        seconds = time.monotonic() - started
        print(f"read_task of {len(read['history'])} history lines: {seconds * 1000:.0f} ms")
        self.assertEqual(len(read["history"]), 125)
        self.assertLess(seconds, 5.0)


class LeaseTest(RemoteCase):
    def test_the_first_save_claims_a_lease_that_nobody_held(self):
        store = self.one.open()
        wire = Wire(store)
        store.save_task(new_task(A))
        store.save_task(new_task(B))
        claim, = wire.arguments("lease")
        self.assertEqual((claim["controller"], claim["expected_epoch"]), (OWNER, 0))
        self.assertRegex(claim["request_id"], r"^[A-Za-z0-9_-]{8,64}$")
        again = self.one.open()   # the next process holds the same lease
        wire = Wire(again)
        again.save_task(new_task(C))
        self.assertEqual(wire.ops(), ["save"])

    def test_a_claim_whose_answer_was_lost_is_resent_by_the_next_process(self):
        store = self.one.open()
        first = Wire(store, after={"lease": lose(99)})
        with self.assertRaises(OSError):
            store.save_task(new_task(A))
        again = self.one.open()
        second = Wire(again)
        again.save_task(new_task(A))
        self.assertEqual(first.arguments("lease")[0], second.arguments("lease")[0])
        self.assertEqual(second.arguments("save")[0]["command"]["lease_epoch"], 1)

    def test_a_superseded_controller_cannot_save_and_does_not_take_the_lease_back(self):
        self.saved(new_task(A))
        other = self.second_host().open()
        self.assertEqual(other.claim_lease(OWNER, 1), 2)
        store = self.one.open()
        wire = Wire(store)
        task = noted(store.read_task(A), "late")
        before = self.one.exported(A)
        for _ in range(2):
            with self.assertRaises(ValueError) as caught:
                store.save_task(task)
            self.assertEqual((caught.exception.reason, caught.exception.current_seq), ("lease_superseded", 2))
        self.assertEqual(wire.arguments("lease"), [])
        self.assertEqual(self.one.exported(A), before)
        other.save_task(noted(other.read_task(A), "by the new holder"))
        self.assertEqual(store.claim_lease(OWNER, 2), 3)   # only an explicit claim takes it
        store.save_task(noted(store.read_task(A), "back"))

    def test_a_host_without_a_record_of_the_lease_does_not_take_a_held_one(self):
        self.saved(new_task(A))
        other = self.second_host().open()
        with self.assertRaises(ValueError) as caught:
            other.save_task(noted(other.read_task(A), "stolen"))
        self.assertEqual(caught.exception.reason, "lease_superseded")
        self.assertEqual(notes(self.one.open().read_task(A)), ["Task created"])

    def test_a_lease_taken_for_another_controller_stays_with_its_holder(self):
        """On one host: a takeover by OTHER must fence OWNER's own commands, which share the client state."""
        self.saved(new_task(A))
        taker = self.one.open()
        taker.claim_lease(OWNER, 1, holder=OTHER)
        taker.save_task(noted(taker.read_task(A), "taken over"), holder=OTHER)
        store = self.one.open()
        with self.assertRaises(ValueError) as caught:
            store.save_task(noted(store.read_task(A), "late"))
        self.assertEqual(caught.exception.reason, "lease_superseded")


if __name__ == "__main__":
    unittest.main()
