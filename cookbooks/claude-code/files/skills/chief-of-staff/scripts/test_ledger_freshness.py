"""How the store of an authoritative service proves that a list is current (M9 plan d6f96c738c684dad section 2).

F2, the live tasks of one owner: the owner's index rows name every task and its seq; a cached record is served only at
that seq. F3, every task: the change feed names what changed since the cached cursor; the first read takes the cursor
before it lists the ids. A display may fall back to the exports and then says so; nothing else does.
F1, the single record before a write, is in test_remote_store.py.

Three rules here have a negative control (plan T3), run by hand on a copy of remote_store.py with the rule removed:
the comparison of the seqs, the application of the feed, and the cursor before the ids.
"""

import shutil
import time
import unittest
from unittest import mock

import lambda_handler
import ledger_core
from test_remote_store import A, B, C, OTHER, OWNER, RemoteCase, Wire, lose, new_task, noted, notes

D = "d" * 16


def ids(tasks):
    return [task["id"] for task in tasks]


class FreshnessCase(RemoteCase):
    """Two hosts over one service. `two` reads; `one` writes, so `two` learns of a write only from the service."""

    def setUp(self):
        super().setUp()
        self.two = self.second_host()
        self.offset = 0.0   # what the service's clock is ahead
        handle = lambda_handler.handle
        patch = mock.patch.object(lambda_handler, "handle", lambda *args, **options: handle(
            *args, ledger_factory=lambda store: ledger_core.LocalLedger(store, clock=lambda: time.time() + self.offset),
            **options))
        patch.start()
        self.addCleanup(patch.stop)
        self.writer = self.saved(new_task(A), new_task(B), new_task(C, owner=OTHER))

    def write(self, task_id, note):
        self.writer.save_task(noted(self.writer.read_task(task_id), note))


class OwnerListTest(FreshnessCase):
    def test_an_owner_list_never_serves_an_older_seq(self):
        reader = self.two.open()
        self.assertEqual(ids(reader.live_tasks(OWNER)), [A, B])
        self.write(A, "newer")
        for store in (reader, self.two.open()):
            self.assertEqual([notes(task)[-1] for task in store.live_tasks(OWNER)], ["newer", "Task created"])

    def test_an_owner_list_fetches_only_what_changed(self):
        self.two.open().live_tasks(OWNER)
        self.write(A, "newer")
        reader = self.two.open()
        wire = Wire(reader)
        reader.live_tasks(OWNER)
        self.assertEqual([arguments.get("task_id") for _op, arguments in wire.sent], [None, A])

    def test_an_owner_list_leaves_out_finished_and_handed_over_tasks(self):
        task = self.writer.read_task(A)
        self.writer.save_task(noted(task, "stopped", state="cancelled"))
        self.assertEqual(ids(self.two.open().live_tasks(OWNER)), [B])
        self.assertEqual(ids(self.two.open().owner_tasks(OWNER)), [A, B])   # as FileStore: finished ones too

    def test_an_owner_list_fails_when_the_service_is_down(self):
        reader = self.two.open()
        reader.live_tasks(OWNER)
        self.two.down.write_text("503")
        with self.assertRaises(OSError):
            reader.live_tasks(OWNER)


class FullReadTest(FreshnessCase):
    def test_a_full_read_sees_a_write_committed_before_it_started(self):
        reader = self.two.open()
        self.assertEqual(ids(reader.iter_tasks()), [A, B, C])
        self.write(B, "newer")
        self.writer.save_task(new_task(D))
        for store in (reader, self.two.open()):
            found = {task["id"]: notes(task)[-1] for task in store.iter_tasks()}
            self.assertEqual(found, {A: "Task created", B: "newer", C: "Task created", D: "Task created"})

    def test_a_full_read_costs_one_request_when_nothing_changed(self):
        list(self.two.open().iter_tasks())
        reader = self.two.open()
        wire = Wire(reader)
        self.assertEqual(ids(reader.iter_tasks()), [A, B, C])
        self.assertEqual(wire.ops(), ["changes"])

    def test_a_task_created_between_cursor_and_task_list_is_not_lost(self):
        """Whatever the first read asks for first, a task is created after that answer and a quiet ten minutes
        (longer than the feed's overlap) pass before the next request."""
        reader = self.two.open()
        created = []

        def create():
            if not created:
                created.append(D)
                self.writer.save_task(new_task(D))
                self.offset += 600
        Wire(reader, after={"changes": create, "task_list": create})
        list(reader.iter_tasks())
        self.assertEqual(created, [D])
        self.assertEqual(ids(self.two.open().iter_tasks()), [A, B, C, D])

    def test_a_write_during_a_full_read_is_seen_by_the_next_one(self):
        reader = self.two.open()
        Wire(reader, after={"record": lambda: self.offset or (setattr(self, "offset", 1), self.write(A, "meanwhile"))})
        list(reader.iter_tasks())
        self.assertEqual(notes(list(self.two.open().iter_tasks())[0])[-1], "meanwhile")

    def test_a_cursor_older_than_the_feed_starts_over(self):
        list(self.two.open().iter_tasks())
        self.write(A, "long ago")
        self.offset = 3 * 86400
        self.assertEqual(notes(list(self.two.open().iter_tasks())[0])[-1], "long ago")

    def test_a_first_read_that_stops_goes_on_where_it_was(self):
        reader = self.two.open()
        records = []
        fail = lose(99)
        Wire(reader, before={"record": lambda: records.append(1) or (len(records) > 2 and fail())})
        with self.assertRaises(OSError):
            list(reader.iter_tasks())
        self.write(A, "meanwhile")   # fetched before the stop, changed since
        again = self.two.open()
        wire = Wire(again)
        found = {task["id"]: notes(task)[-1] for task in again.iter_tasks()}
        self.assertEqual(found, {A: "meanwhile", B: "Task created", C: "Task created"})
        self.assertEqual([arguments["task_id"] for arguments in wire.arguments("record")], [A, C])

    def test_a_damaged_cache_is_filled_again(self):
        list(self.two.open().iter_tasks())
        files = [path for path in self.two.state.rglob("*") if path.is_file() and path.stat().st_size]
        self.assertTrue(files)
        for path in files:
            path.write_bytes(path.read_bytes()[:-9])
        self.assertEqual(ids(self.two.open().iter_tasks()), [A, B, C])

    def test_a_full_read_fails_when_the_service_is_down(self):
        reader = self.two.open()
        list(reader.iter_tasks())
        self.two.down.write_text("503")
        with self.assertRaises(OSError):
            list(reader.iter_tasks())


class RegressionTest(FreshnessCase):
    def test_seq_regression_is_an_error(self):
        """The service lost writes that a cache has seen: a restored table, or another one behind the same name."""
        old = self.base / "backup.sqlite3"
        self.writer.remote.store.connection.execute("VACUUM INTO ?", (str(old),))
        self.write(A, "lost by the restore")
        self.two.open().live_tasks(OWNER)
        list(self.two.open().iter_tasks())
        for path in self.one.service.parent.glob(self.one.service.name + "-*"):
            path.unlink()
        shutil.copyfile(old, self.one.service)
        for attempt in range(2):   # and it stays one: the cache is not overwritten with the older record
            with self.subTest(attempt), self.assertRaisesRegex(ValueError, "seq_regressed"):
                self.two.open().live_tasks(OWNER)
        with self.assertRaisesRegex(ValueError, "seq_regressed"):   # a display does not hide it either
            self.two.open().view(OWNER)
        self.offset = 3 * 86400   # the feed starts over, the seqs stay known
        with self.assertRaisesRegex(ValueError, "seq_regressed"):
            list(self.two.open().iter_tasks())


class ViewTest(FreshnessCase):
    def test_a_view_is_marked_stale_when_the_service_is_down(self):
        self.writer.save_task(noted(self.writer.read_task(B), "stopped", state="cancelled"))
        store = self.one.open()
        for owner, expected in ((OWNER, [A]), (None, [A, B, C])):
            with self.subTest(owner=owner):
                self.one.down.unlink(missing_ok=True)
                view = store.view(owner)
                self.assertEqual((ids(view.tasks), view.stale, view.reason), (expected, False, None))
                self.one.down.write_text("503")
                view = store.view(owner)
                self.assertEqual((ids(view.tasks), view.stale), (expected, True))
                self.assertTrue(view.reason)


if __name__ == "__main__":
    unittest.main()
