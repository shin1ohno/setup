"""The SQLite ledger backend of a work-boundary host, behind ledger_store.open() (design 5898e407e00a4d22
sections 4.3-4.5 and 14, step M4w).

SqliteStoreContract runs the backend-neutral store contract (test_ledger_store_contract.LedgerStoreContract)
against the store a work client config selects. WorkBoundaryConfigTest is the C13 guard: a work-boundary
config never opens with a non-local backend or a personal AWS field. WorkProMigrationTest follows design 4.5
on a ledger built like tasks.py writes it: freeze, import, flip the client config, then C1-C10 on the store
the seam opened, with socket connections refused, plus the C13 doctor. ExportRoundTripTest writes through the
seam and checks that ledger_export --to files and a re-import keep every task (the rollback path).
"""

import contextlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))

import ledger_conservation as conservation  # noqa: E402
import ledger_import  # noqa: E402
import ledger_model as model  # noqa: E402
import ledger_store  # noqa: E402
import sqlite_store  # noqa: E402
import test_ledger_store_contract as contract  # noqa: E402
from test_ledger_import import OWNER, T1, T2, build_ledger  # noqa: E402

T3 = "3333333333333333"
ARN = "arn:aws:iam::123456789012:role/cos-ledger-controller"
FUNCTION_URL = "https://" + "a" * 32 + ".lambda-url.ap-northeast-1.on.aws/"


def write_config(config_path, root, db, **fields):
    config = {"schema": 1, "boundary": "work", "backend": "sqlite", "path": str(db), "ledger_root": str(root)}
    config.update(fields)
    config_path.write_text(json.dumps(config), encoding="utf-8")
    return config_path


@contextlib.contextmanager
def client_config(path):
    previous = os.environ.get(ledger_store.CLIENT_CONFIG_ENV)
    os.environ[ledger_store.CLIENT_CONFIG_ENV] = str(path)
    try:
        yield
    finally:
        if previous is None:
            os.environ.pop(ledger_store.CLIENT_CONFIG_ENV, None)
        else:
            os.environ[ledger_store.CLIENT_CONFIG_ENV] = previous


@contextlib.contextmanager
def no_network():
    real = socket.socket.connect

    def refuse(*_args, **_kwargs):
        raise AssertionError("the SQLite backend must not use the network")

    socket.socket.connect = refuse
    try:
        yield
    finally:
        socket.socket.connect = real


def new_task(task_id, **fields):
    task = {"id": task_id, "owner": OWNER, "topic": "made on work-pro", "cwd": "/tmp", "scope": "s",
            "acceptance": ["a"], "state": "queued", "max_attempts": 3, "attempts": [],
            "history": [{"at": "2026-12-11T00:00:00+00:00", "state": "queued", "note": "Task created", "evidence": []}],
            "fresh_worker": False, "contract": "envelope-v1", "created_at": "2026-12-11T00:00:00+00:00",
            "last_report": None, "report_pending": False, "updated_at": "2026-12-11T00:00:00+00:00"}
    task.update(fields)
    return task


class SqliteStoreContract(contract.LedgerStoreContract, unittest.TestCase):
    """The store contract on the sqlite backend, selected by a work client config outside the root."""

    def make_store(self, root):
        outside = Path(self.tmp.name) / "client"
        outside.mkdir(mode=0o700)
        config = write_config(outside / "config.json", root, outside / "state" / "ledger.sqlite3")
        with client_config(config):
            store = ledger_store.open(root)
        self.assertIsInstance(store, sqlite_store.SqliteStore)
        self.addCleanup(store.close)
        return store

    def second_holder_refused(self):
        import fcntl
        with (self.root / ".lock").open("r") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
            return False

    def post_inbox(self, store, task_id, name, data):
        """A worker message in the layout ledger_import writes (W#<task>#<attempt>/MSG#<name>); False when the
        name is taken (fact keys are create-only)."""
        match = ledger_import.INBOX_ATTEMPT.match(name)
        number = int(match.group(1)) if match else 0
        store.items.put_if_absent({"pk": "T#" + task_id, "sk": f"WP#{number:04d}", "attempt": number})
        return store.items.put_if_absent({"pk": model.worker_pk(task_id, number), "sk": "MSG#" + name,
                                          **ledger_import.body_attrs(data)})

    def corrupt_task(self, task_id):
        index, event = model.index_key("TASK", task_id), model.event_key(task_id, 1)
        self.store.items.put_if_absent({"pk": index[0], "sk": index[1], "task": task_id})
        self.store.items.put_if_absent({"pk": event[0], "sk": event[1], "doc": '{"id": "%s", ' % task_id})

    def assert_reposted_name_refused(self, task_id, name):
        self.assertFalse(self.post_inbox(self.store, task_id, name, b"{}"))
        with self.assertRaisesRegex(ValueError, "^no such unread inbox entry$"):
            self.store.ack_inbox(task_id, name)


class SqliteStoreBehaviourTest(unittest.TestCase):
    """What the sqlite backend adds to the contract: kernel indices, refused file paths, secrets."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        self.root = base / "state"
        self.root.mkdir(mode=0o700)
        self.config = write_config(base / "config.json", self.root, base / "db" / "ledger.sqlite3")
        self.store = ledger_store.open(self.root, client_config=self.config)
        self.addCleanup(self.store.close)

    def test_a_saved_task_moves_through_the_kernel_indices(self):
        self.store.save_task(new_task(T3, state="running"))
        self.assertEqual([item["task"] for item in self.store.ledger.live(OWNER)], [T3])
        task = self.store.read_task(T3)
        task.update(state="cancelled", updated_at="2026-12-11T01:00:00+00:00")
        task["history"].append({"at": "2026-12-11T01:00:00+00:00", "state": "cancelled", "note": "stop", "evidence": []})
        self.store.save_task(task)
        self.assertEqual(self.store.ledger.live(OWNER), [])
        self.assertEqual([item["task"] for item in self.store.ledger.done("2026-12")], [T3])
        self.assertEqual(self.store.read_task(T3), task)
        self.assertEqual(self.store.ledger.head(T3)["seq"], 3)   # imported snapshot, its history, one change

    def test_saving_the_same_task_twice_adds_no_event(self):
        self.store.save_task(new_task(T3))
        seq = self.store.ledger.head(T3)["seq"]
        self.store.save_task(new_task(T3))
        self.assertEqual(self.store.ledger.head(T3)["seq"], seq)

    def test_a_secret_shaped_value_never_lands_in_the_store(self):
        self.store.save_task(new_task(T3))
        task = self.store.read_task(T3)
        task["scope"] = "token ghp_" + "A" * 36
        with self.assertRaises(ValueError):
            self.store.save_task(task)
        self.assertEqual(self.store.read_task(T3)["scope"], "s")

    def test_file_path_calls_are_refused_and_write_nothing(self):
        for name in sqlite_store.FILE_PATH_METHODS:
            with self.subTest(name=name):
                with self.assertRaises(sqlite_store.Unsupported):
                    getattr(self.store, name)(T3)
        self.assertTrue(issubclass(sqlite_store.Unsupported, ValueError))
        self.assertEqual(list(self.root.iterdir()), [])

    def test_journal_lines_append_in_order(self):
        self.store.append_journal("2026-12-11.md", "- 09:00 one\n")
        self.store.append_journal("2026-12-11.md", "- 09:01 two\n")
        lines = [item["text"] for item in self.store.ledger.journal_lines("2026-12-11")]
        self.assertEqual(lines, ["- 09:00 one\n", "- 09:01 two\n"])

    def test_only_the_two_linear_records_are_kept(self):
        self.store.save_records("linear-parents.json", {"SH1-1": {"note": "é"}})
        self.assertEqual(self.store.read_records("linear-parents.json"), {"SH1-1": {"note": "é"}})
        with self.assertRaises(sqlite_store.Unsupported):
            self.store.save_records("other.json", {})

    def test_shared_layout_constants_match_the_importer(self):
        self.assertEqual(sqlite_store.RECORDS, ledger_import.RECORDS)
        self.assertEqual(sqlite_store.INBOX_ATTEMPT.pattern, ledger_import.INBOX_ATTEMPT.pattern)
        for raw in ("é text\n".encode(), b"\xff\xfe binary"):
            self.assertEqual(sqlite_store.body_attrs(raw), ledger_import.body_attrs(raw))
            self.assertEqual(sqlite_store.body_bytes(sqlite_store.body_attrs(raw)), raw)


class WorkBoundaryConfigTest(unittest.TestCase):
    """C13 guard: a work-boundary config opens only a local backend and carries nothing of personal AWS."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.root = self.base / "state"
        self.root.mkdir(mode=0o700)
        self.db = self.base / "db" / "ledger.sqlite3"
        self.path = self.base / "config.json"

    def open_with(self, **fields):
        write_config(self.path, self.root, self.db, **fields)
        store = ledger_store.open(self.root, client_config=self.path)
        if isinstance(store, sqlite_store.SqliteStore):
            self.addCleanup(store.close)
        return store

    def assert_refused(self, **fields):
        with self.assertRaises(ledger_store.ConfigError):
            self.open_with(**fields)
        self.assertFalse(self.db.exists())
        self.assertEqual(list(self.root.iterdir()), [])

    def test_any_personal_aws_field_is_refused_on_the_work_boundary(self):
        cases = {
            "urls": {"urls": {"control": FUNCTION_URL, "read": FUNCTION_URL}},
            "roles": {"roles": {"controller": ARN}},
            "region": {"region": "ap-northeast-1"},
            "source_profile": {"source_profile": "default"},
            "session_name": {"session_name": "work-pro"},
            "role ARN under any key": {"notes": {"controller": ARN}},
            "function URL under any key": {"mirror": [FUNCTION_URL]},
            "AWS endpoint": {"endpoint": "https://dynamodb.ap-northeast-1.amazonaws.com"},
        }
        for name, fields in cases.items():
            for backend in ("sqlite", "files"):
                with self.subTest(case=name, backend=backend):
                    self.assert_refused(backend=backend, **fields)

    def test_a_non_local_backend_is_refused_on_the_work_boundary(self):
        for backend in ("dynamodb", "dual", "remote", None):
            with self.subTest(backend=backend):
                self.assert_refused(backend=backend)

    def test_the_same_fields_open_on_the_personal_boundary(self):
        store = self.open_with(boundary="personal", backend="files", urls={"control": FUNCTION_URL},
                               roles={"controller": ARN}, region="ap-northeast-1")
        self.assertIsInstance(store, ledger_store.FileStore)

    def test_files_is_the_work_rollback_and_sqlite_opens_the_store(self):
        self.assertIsInstance(self.open_with(backend="files"), ledger_store.FileStore)
        self.assertFalse(self.db.exists())
        store = self.open_with()
        self.assertIsInstance(store, sqlite_store.SqliteStore)
        self.assertEqual(store.path, self.db)
        self.assertTrue(self.db.exists())

    def test_sqlite_needs_the_work_boundary_and_an_absolute_path(self):
        for fields in ({"boundary": "personal"}, {"boundary": None}, {"boundary": "Work"}, {"path": "ledger.sqlite3"},
                       {"path": None}, {"path": 7}):
            with self.subTest(fields=fields):
                self.assert_refused(**fields)

    def test_a_config_for_another_ledger_root_leaves_this_root_on_files(self):
        store = self.open_with(ledger_root=str(self.base / "elsewhere"))
        self.assertIsInstance(store, ledger_store.FileStore)
        self.assertFalse(self.db.exists())

    def test_root_config_that_disagrees_with_the_client_is_refused(self):
        (self.root / "config.json").write_text('{"backend": "files"}')
        with self.assertRaises(ledger_store.ConfigError):
            self.open_with()

    def test_root_config_may_select_sqlite_under_the_same_guard(self):
        (self.root / "config.json").write_text(json.dumps(
            {"boundary": "work", "backend": "sqlite", "path": str(self.db)}))
        store = ledger_store.open(self.root, client_config=self.base / "absent.json")
        self.addCleanup(store.close)
        self.assertIsInstance(store, sqlite_store.SqliteStore)
        (self.root / "config.json").write_text(json.dumps(
            {"boundary": "work", "backend": "sqlite", "path": str(self.db), "roles": {"controller": ARN}}))
        with self.assertRaises(ledger_store.ConfigError):
            ledger_store.open(self.root, client_config=self.base / "absent.json")

    def test_an_unreadable_client_config_is_refused(self):
        for raw in ("{", "[1]"):
            self.path.write_text(raw)
            with self.subTest(raw=raw), self.assertRaises(ledger_store.ConfigError):
                ledger_store.open(self.root, client_config=self.path)

    def test_the_cookbook_work_config_passes_the_guard(self):
        """The literal config cos-ledger-client renders for work-pro (cookbook default.rb, work_config)."""
        self.path.write_text(json.dumps({"schema": 1, "boundary": "work", "backend": "sqlite",
                                         "path": "~/.local/state/cos-ledger/ledger.sqlite3"}))
        config = ledger_store.read_client_config(self.path)
        self.assertEqual(ledger_store.aws_fields(config), [])
        self.assertEqual(ledger_store.ledger_root_of(config), Path(ledger_store.DEFAULT_ROOT).expanduser().resolve())


class MigratedLedger:
    """Design 4.5 on a small ledger built like tasks.py writes it: the host's file ledger, its frozen copy,
    ledger_import.py into the SQLite file, then the client config flipped to sqlite and the seam opened."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.base.chmod(0o700)
        self.root = self.base / "chief-of-staff"           # the host's file ledger
        self.root.mkdir(mode=0o700)
        build_ledger(self.root)
        self.frozen = self.base / "chief-of-staff.pre-sqlite"   # step 2: the frozen copy
        shutil.copytree(self.root, self.frozen, symlinks=True)
        self.client = self.base / "cos-ledger"              # ~/.local/state/cos-ledger
        self.client.mkdir(mode=0o700)
        self.db = self.client / "ledger.sqlite3"
        self.blobs = self.client / "blobs"
        result = subprocess.run([sys.executable, str(SCRIPTS / "ledger_import.py"), "--from", str(self.frozen),
                                 "--to", "sqlite:" + str(self.db), "--blobs", str(self.blobs)],
                                capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr)   # step 3
        self.config = write_config(self.base / "config.json", self.root, self.db)   # step 5: the flip
        with client_config(self.config):
            self.store = ledger_store.open(self.root)
        self.addCleanup(self.store.close)
        self.work = self.base / "checks"
        self.work.mkdir(mode=0o700)


class WorkProMigrationTest(MigratedLedger, unittest.TestCase):
    """C1-C10 and C13 on the store the seam opened after the migration."""

    def test_the_seam_opens_the_imported_store(self):
        self.assertIsInstance(self.store, sqlite_store.SqliteStore)
        self.assertEqual(self.store.task_names(), [T1, T2])
        for task_id in (T1, T2):
            self.assertEqual(self.store.read_task_bytes(task_id), (self.frozen / task_id / "task.json").read_bytes())
        self.assertEqual(self.store.inbox_names(T1), ["1-100-aa.json"])

    def test_c1_to_c10_pass_on_the_sqlite_backend_without_network(self):
        with no_network():
            report = conservation.run_all(self.frozen, self.store.items, self.blobs, self.work / "runs")
        checks = {check["check"]: check for check in report["checks"]}
        self.assertEqual([name.split()[0] for name in checks], [f"C{n}" for n in range(1, 11)])
        self.assertEqual({name: c["failures"] for name, c in checks.items() if not c["pass"]}, {})
        self.assertEqual(checks["C1 census"]["with_head"], 2)
        self.assertEqual(checks["C4 worker facts"]["messages"], 2)
        self.assertEqual(checks["C9 idempotency"]["second_run_added"], 0)

    def test_each_negative_control_fails_its_check(self):
        with no_network():
            outcomes = conservation.negative_controls(self.frozen, str(self.db), self.blobs, self.work / "neg")
        self.assertEqual([o["control"].split()[0] for o in outcomes], [f"C{n}" for n in range(1, 11)])
        self.assertEqual([o["control"] for o in outcomes if not o["failed_as_required"]], [])

    def doctor(self, *extra):
        state = self.base / "client-state"
        state.mkdir(mode=0o700, exist_ok=True)
        result = subprocess.run([sys.executable, str(SCRIPTS / "sqlite_store.py"), "doctor", "--config",
                                 str(self.config), "--root", str(self.root), "--state", str(state), *extra],
                                capture_output=True, text=True, timeout=60, env={"PATH": os.environ.get("PATH", ""),
                                                                                 "HOME": str(self.base)})
        return result.returncode, json.loads(result.stdout)

    def test_c13_doctor_reports_a_local_work_ledger(self):
        status, report = self.doctor()
        self.assertEqual(status, 0, report)
        self.assertEqual((report["backend"], report["boundary"], report["store"]), ("sqlite", "work", "SqliteStore"))
        self.assertEqual((report["aws_fields"], report["creds_dir"], report["network_modules"]), ([], False, []))
        self.assertEqual((report["integrity"], report["tasks"]), ("ok", 2))

    def test_c13_doctor_fails_on_a_creds_directory_or_an_aws_field(self):
        (self.base / "client-state" / "creds").mkdir(parents=True)
        status, report = self.doctor()
        self.assertEqual((status, report["ok"], report["creds_dir"]), (1, False, True))
        write_config(self.config, self.root, self.db, region="ap-northeast-1")
        status, report = self.doctor()
        self.assertEqual((status, report["ok"], report["aws_fields"]), (1, False, ["region"]))
        self.assertNotIn("store", report)

    def test_c13_the_network_probe_sees_a_module_that_does_load_one(self):
        """Positive control for network_modules(): importing the personal client loads socket."""
        program = ("import sys; sys.path.insert(0, sys.argv[1]); import sqlite_store, ledger_client; "
                   "print(sqlite_store.network_modules())")
        result = subprocess.run([sys.executable, "-c", program, str(SCRIPTS)], capture_output=True, text=True,
                                timeout=60)
        self.assertIn("socket", result.stdout)


def run_script(*argv):
    return subprocess.run([sys.executable, *map(str, argv)], capture_output=True, text=True, timeout=120)


class ExportRoundTripTest(MigratedLedger, unittest.TestCase):
    """Rollback (design 4.5, C10): writes made through the seam survive sqlite -> files -> sqlite."""

    def write_through_the_seam(self):
        task = self.store.read_task(T1)
        task["history"].append({"at": "2026-12-11T00:05:00+00:00", "state": "needs-user", "note": "asked on work-pro",
                                "evidence": []})
        task.update(report_pending=False, updated_at="2026-12-11T00:05:00+00:00")
        self.store.save_task(task)
        self.store.save_task(new_task(T3))
        self.store.ack_inbox(T1, "1-100-aa.json")
        self.store.append_journal("2026-12-08.md", "- 03:00 three\n")
        self.store.append_journal("2026-12-11.md", "- 09:00 on sqlite\n")
        self.store.save_records("linear-projects.json", {"P-1": {"name": "ledger"}})

    def test_every_task_survives_export_and_reimport(self):
        self.write_through_the_seam()
        exported = self.base / "exported"
        result = run_script(SCRIPTS / "ledger_export.py", "--from", "sqlite:" + str(self.db), "--to",
                            "files:" + str(exported), "--blobs", self.blobs)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["tasks"], 3)
        # The files a rollback hands back (COS_STATE_DIR=<exported>) hold the seam's writes.
        self.assertEqual(json.loads((exported / T3 / "task.json").read_text())["topic"], "made on work-pro")
        self.assertEqual(json.loads((exported / T1 / "task.json").read_text())["history"][-1]["note"], "asked on work-pro")
        self.assertTrue((exported / T1 / "inbox" / "read" / "1-100-aa.json").is_file())
        self.assertFalse((exported / T1 / "inbox" / "1-100-aa.json").exists())
        self.assertEqual((exported / "journal" / "2026-12-08.md").read_text(), "- 01:00 one\n- 02:00 two\n- 03:00 three\n")
        self.assertEqual((exported / "journal" / "2026-12-11.md").read_text(), "- 09:00 on sqlite\n")
        self.assertEqual(json.loads((exported / "linear-projects.json").read_text()), {"P-1": {"name": "ledger"}})
        # ... and back into a fresh SQLite file, opened through the seam for another root.
        again = self.base / "again"
        again.mkdir(mode=0o700)
        result = run_script(SCRIPTS / "ledger_import.py", "--from", exported, "--to",
                            "sqlite:" + str(again / "ledger.sqlite3"), "--blobs", again / "blobs")
        self.assertEqual(result.returncode, 0, result.stderr)
        root = self.base / "root-again"
        root.mkdir(mode=0o700)
        config = write_config(self.base / "again.json", root, again / "ledger.sqlite3")
        second = ledger_store.open(root, client_config=config)
        self.addCleanup(second.close)
        self.assertEqual(second.task_names(), [T1, T2, T3])
        for task_id in (T1, T2, T3):
            with self.subTest(task=task_id):
                self.assertEqual(second.read_task_bytes(task_id), self.store.read_task_bytes(task_id))
        self.assertEqual(second.inbox_names(T1), [])
        self.assertEqual(second.read_records("linear-projects.json"), {"P-1": {"name": "ledger"}})
        # A second export of the re-imported store is the same file tree, byte for byte.
        twice = self.base / "exported-twice"
        result = run_script(SCRIPTS / "ledger_export.py", "--from", "sqlite:" + str(again / "ledger.sqlite3"),
                            "--to", "files:" + str(twice), "--blobs", again / "blobs")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(conservation.tree(twice), conservation.tree(exported))

    def test_the_exported_files_are_a_files_ledger_again(self):
        """Rollback by config: the client config back on files leaves the root on FileStore, and tasks.py
        reads the exported directory as its ledger."""
        self.write_through_the_seam()
        exported = self.base / "exported"
        self.assertEqual(run_script(SCRIPTS / "ledger_export.py", "--from", "sqlite:" + str(self.db), "--to",
                                    "files:" + str(exported), "--blobs", self.blobs).returncode, 0)
        write_config(self.config, self.root, self.db, backend="files")
        self.assertIsInstance(ledger_store.open(self.root, client_config=self.config), ledger_store.FileStore)
        files = ledger_store.open(exported, client_config=self.config)
        self.assertIsInstance(files, ledger_store.FileStore)
        self.assertEqual([t["id"] for t in files.iter_tasks()], [T1, T2, T3])
        self.assertEqual(files.read_task(T3), self.store.read_task(T3))
        env = dict(os.environ, COS_STATE_DIR=str(exported), COS_LEDGER_CONFIG=str(self.base / "absent.json"),
                   PYTHONDONTWRITEBYTECODE="1")
        shown = subprocess.run([sys.executable, str(SCRIPTS / "tasks.py"), "show", T3], env=env, capture_output=True,
                               text=True, timeout=60)
        self.assertEqual(shown.returncode, 0, shown.stderr)
        self.assertEqual(json.loads(shown.stdout)["task"]["topic"], "made on work-pro")


if __name__ == "__main__":
    unittest.main()
