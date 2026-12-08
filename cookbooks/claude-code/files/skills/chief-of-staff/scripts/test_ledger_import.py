"""Importer, exporter and conservation checks on a small file ledger built like tasks.py writes it."""

import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import ledger_conservation as conservation  # noqa: E402
import ledger_model as model  # noqa: E402
from ledger_core import Command, LocalLedger  # noqa: E402
from ledger_export import export_ledger  # noqa: E402
from ledger_import import import_ledger  # noqa: E402
from item_store import SqliteItemStore  # noqa: E402

OWNER = "/run/herdr.sock#w1:p1"
T1, T2 = "1111111111111111", "2222222222222222"
ORIGIN = {"request_key": "req-1", "action_id": "act-1", "source_sha256": "c" * 64, "receipt_sha256": "d" * 64,
          "predecessor": None}


def write(path, data, mode=0o600):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.write_bytes(data if isinstance(data, bytes) else data.encode())
    path.chmod(mode)


def build_ledger(root):
    root.chmod(0o700)
    check_body = b"all green\n"
    check = {"id": "abc123def456", "at": "2026-12-01T00:00:00+00:00", "file": f"/elsewhere/{T1}/check-1.txt",
             "sha256": hashlib.sha256(check_body).hexdigest(), "exit_status": 0, "passed": True, "note": "ok",
             "envelope_receipt": "r1"}
    lines, head = [], None
    entries = [{"kind": "member", "task_id": T1, "origin_receipt_sha256": "d" * 64},
               {"kind": "reserve", "task_id": T1, "attempt": 1, "nonce": "1" * 16},
               {"kind": "member", "task_id": T2, "origin_receipt_sha256": "d" * 64},
               {"kind": "reserve", "task_id": T1, "attempt": 2, "nonce": "2" * 16}]
    for number, entry in enumerate(entries, 1):
        line, head = model.lineage_row(number, head, {**entry, "request_key": "req-1", "action_id": "act-1"})
        lines.append(line)
    first = {"id": T1, "owner": OWNER, "topic": "first", "cwd": "/tmp", "scope": "s", "acceptance": ["a"],
             "state": "needs-user", "max_attempts": 3,
             "attempts": [{"number": 1, "nonce": "1" * 16, "pane": "w2:p1", "created_at": "t", "checks": [check]},
                          {"number": 2, "nonce": "2" * 16, "pane": "w2:p2", "created_at": "t"}],
             "history": [{"at": "2026-12-01T00:00:00+00:00", "state": "queued", "note": "Task created", "evidence": []},
                         {"at": "2026-12-01T00:01:00+00:00", "state": "starting", "note": "go", "evidence": []},
                         {"at": "2026-12-01T00:02:00+00:00", "state": "needs-user", "note": "ask", "evidence": [],
                          "rebind": {"from": "w2:p0", "to": "w2:p1"}}],
             "fresh_worker": True, "contract": "envelope-v1", "created_at": "2026-12-01T00:00:00+00:00",
             "last_report": None, "report_pending": True, "updated_at": "2026-12-01T00:02:00+00:00",
             "envelope": {"status": "done"}, "envelope_sha256": hashlib.sha256(b'{"status":"done"}\n').hexdigest(),
             "envelope_receipt": "r1", "linear": {"child": "sh1-10", "parent": "SH1-1", "state": None, "history": []},
             "origin": ORIGIN, "lineage": {"members": [T1, T2], "spent_attempts": 0, "history_complete": False,
                                           "index_head": head},
             "pr": [{"url": "https://github.com/o/r/pull/1", "repo": "o/r", "number": 1, "added_at": "t"}]}
    second = {"id": T2, "owner": OWNER, "topic": "second ünïcode", "cwd": "/tmp", "scope": "s", "acceptance": [],
              "state": "accepted", "max_attempts": 3, "attempts": [],
              "history": [{"at": "2026-11-01T00:00:00+00:00", "state": "queued", "note": "Task created", "evidence": []}],
              "fresh_worker": True, "contract": "envelope-v1", "created_at": "2026-11-01T00:00:00+00:00",
              "last_report": {"at": "2026-11-02T00:00:00+00:00", "note": "told"}, "report_pending": False,
              "updated_at": "2026-11-02T00:00:00+00:00", "origin": ORIGIN,
              "lineage": {"members": [T1, T2], "spent_attempts": 0, "history_complete": False, "index_head": head}}
    for task in (first, second):
        write(root / task["id"] / "task.json", model.render_task(task))
        (root / task["id"]).chmod(0o700)
    write(root / T1 / "check-1.txt", check_body, 0o664)
    write(root / T1 / "inbox" / "1-100-aa.json", '{"text":"unread"}')
    write(root / T1 / "inbox" / "read" / "1-50-bb.json", '{"text":"read"}')
    write(root / T1 / "checklist-1.json", '{"items":[]}\n')
    write(root / T1 / "state-1.json", '{"turn":3}')
    write(root / T1 / "digest-1.json", '{"d":1}')
    write(root / T1 / "events-1.jsonl", '{"e":1}\n{"e":2}\n')
    write(root / T1 / "events-2.jsonl", '')
    write(root / T1 / "envelope-2.json", '{"status":"done"}\n')
    write(root / ".quota-lineage" / (model.lineage_origin_key(ORIGIN) + ".jsonl"), "".join(lines))
    (root / ".quota-lineage").chmod(0o700)
    write(root / "linear-parents.json", json.dumps({"SH1-1": {"project": "p"}}, indent=2) + "\n")
    write(root / "linear-projects.json", "{}\n")
    write(root / "journal" / "2026-12-08.md", "- 01:00 one\n- 02:00 two\n")


class ImportExportTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        base = Path(self.directory.name)
        base.chmod(0o700)
        self.frozen = base / "frozen"
        self.frozen.mkdir(mode=0o700)
        build_ledger(self.frozen)
        self.work = base / "work"
        self.work.mkdir(mode=0o700)
        self.db = self.work / "ledger.sqlite3"
        self.blobs = self.work / "blobs"
        self.store = SqliteItemStore(self.db)
        self.addCleanup(self.store.close)
        self.receipt = import_ledger(self.frozen, self.store, self.blobs)

    def test_import_has_no_errors_and_a_second_run_adds_nothing(self):
        self.assertEqual(self.receipt["errors"], [])
        self.assertEqual(self.receipt["conflicts"], [])
        self.assertEqual(self.receipt["tasks"], 2)
        again = import_ledger(self.frozen, self.store, self.blobs)
        self.assertEqual(again["added"], 0)
        self.assertEqual(again["existing"], self.receipt["added"] + self.receipt["existing"])

    def test_export_reproduces_every_file_byte_for_byte(self):
        exported = self.work / "exported"
        export_ledger(self.store, exported, self.blobs)
        self.assertEqual(conservation.tree(exported), conservation.tree(self.frozen))

    def test_all_conservation_checks_pass(self):
        report = conservation.run_all(self.frozen, self.store, self.blobs, self.work / "runs")
        self.assertEqual({c["check"]: c["failures"] for c in report["checks"] if not c["pass"]}, {})
        counts = {c["check"]: c for c in report["checks"]}
        self.assertEqual(counts["C2 per-task counts"]["history"], 4)
        self.assertEqual(counts["C4 worker facts"]["messages"], 2)
        self.assertEqual(counts["C5 evidence"]["resolved"], 1)
        self.assertEqual(counts["C6 lineage"]["spent_compared"], 1)

    def test_checks_pass_on_a_read_only_frozen_copy(self):
        """The task directory's frozen copy is read-only (files 0400, directories 0500), as the M3 freeze made it."""
        paths = sorted(self.frozen.rglob("*"), key=lambda p: len(p.parts), reverse=True) + [self.frozen]
        modes = {path: path.stat().st_mode for path in paths}
        self.addCleanup(lambda: [path.chmod(mode) for path, mode in sorted(modes.items(), key=lambda kv: len(kv[0].parts))])
        for path in paths:
            path.chmod(0o500 if path.is_dir() else 0o400)
        report = conservation.run_all(self.frozen, self.store, self.blobs, self.work / "read-only")
        self.assertEqual({c["check"]: c["failures"] for c in report["checks"] if not c["pass"]}, {})
        self.assertEqual({c["check"]: c for c in report["checks"]}["C6 lineage"]["spent_compared"], 1)

    def test_each_negative_control_fails_its_check(self):
        outcomes = conservation.negative_controls(self.frozen, str(self.db), self.blobs, self.work / "neg")
        self.assertEqual(len(outcomes), 10)
        self.assertEqual([o["control"] for o in outcomes if not o["failed_as_required"]], [])

    def test_imported_tasks_accept_kernel_commands_and_keep_the_lineage_chain(self):
        ledger = LocalLedger(self.store)
        epoch = ledger.claim_lease(OWNER)
        head = self.store.get(*model.lineage_head_key(model.lineage_origin_key(ORIGIN)))
        self.assertEqual(head["spent_keys"], [f"{T1}:1", f"{T1}:2"])
        ledger.submit(Command("attempt", T1, "r-third", OWNER, epoch, None, {"reason": "third"}))
        with self.assertRaises(model.Rejected):
            ledger.submit(Command("update", T1, "r-x", OWNER, epoch, None, {"state": "retry", "note": "n",
                                                                           "evidence": ["e"]}))
            ledger.submit(Command("attempt", T1, "r-fourth", OWNER, epoch, None, {"reason": "fourth"}))
        exported = self.work / "after-attempt"
        export_ledger(self.store, exported, self.blobs)
        import tasks
        index = tasks.read_lineage_index(exported, ORIGIN)
        self.assertEqual(len(index["entries"]), 5)
        self.assertEqual(index["heads"][-1], ledger.task(T1)["lineage"]["index_head"])
        self.assertEqual(tasks.lineage_snapshot(exported, tasks.read_task(exported, T1))["spent"], 3)

    def test_the_source_is_never_written(self):
        before = {str(p): (p.stat().st_mtime_ns, p.stat().st_size) for p in self.frozen.rglob("*")}
        import_ledger(self.frozen, self.store, self.blobs)
        after = {str(p): (p.stat().st_mtime_ns, p.stat().st_size) for p in self.frozen.rglob("*")}
        self.assertEqual(before, after)


if __name__ == "__main__":
    unittest.main()
