"""Ledger step M8 (design 5898e407e00a4d22 sections 9.4, 11.1, 12): worker facts through the work function.

inbox.py and cosl queue worker facts in the attempt outbox and drain them to the work function, signed with the
attempt's own credential file, through the in-process handler (remote-inproc: lambda_handler over a SQLite
store). The read function then shows them. Negative controls: a fact naming another attempt or task is refused
by the function (403) and parked; expired or missing attempt credentials and an offline service leave the facts
queued until renewal or recovery; files mode (the default) touches nothing but the task directory."""

import importlib.util
from importlib.machinery import SourceFileLoader
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
import uuid

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))

import aws_creds  # noqa: E402
import ledger_client as client  # noqa: E402
import ledger_model as model  # noqa: E402
import sigv4  # noqa: E402

COSL = SCRIPTS / "cosl"
INBOX = SCRIPTS / "inbox.py"
TASK = "a1b2c3d4e5f60718"
OTHER_TASK = "0f0e0d0c0b0a0908"
NONCE = "0123456789abcdef"
OWNER = "/run/herdr.sock#w1:p1"     # unqualified: owned by the legacy controller session pro-dev
REGION = "ap-northeast-1"
URLS = {name: "https://" + name[0] * 32 + f".lambda-url.{REGION}.on.aws/" for name in ("control", "read", "work")}
ROLES = {name: f"arn:aws:iam::123456789012:role/cos-ledger-{name}" for name in ("controller", "reader", "worker")}
SECRET_KEY = "worker-secret-for-tests-9f3c"


def load_cosl():
    loader = SourceFileLoader("cosl_under_test", str(COSL))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


cosl = load_cosl()


def fake_session(expires):
    """aws_creds callables that never reach AWS: the base profile, then an AssumeRole answer."""
    calls = []

    def base(profile, **_kwargs):
        calls.append(("base", profile))
        return sigv4.Credentials("AKIDBASEFORTESTS", "base-secret", None)

    def assume(_base, role, name, region, **_kwargs):
        calls.append(("assume", role, name, region))
        return aws_creds.Session(sigv4.Credentials("AKIDWORKERTEST01", SECRET_KEY, "worker-token"), expires)
    return base, assume, calls


class WorkerLedgerCase(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.base = Path(directory.name)
        self.base.chmod(0o700)
        self.state = self.base / "cos-ledger"
        self.tasks_root = self.base / "cos"
        self.fail = self.base / "inproc-fail"
        self.config_path = self.base / "config.json"
        self.config = {"schema": 1, "boundary": "personal", "backend": "dual", "region": REGION, "urls": URLS,
                       "roles": ROLES, "source_profile": "pve-bootstrap-ssm", "session_name": "pro-dev",
                       "transport": "inproc", "inproc_store": str(self.base / "ledger.sqlite3"),
                       "inproc_fail": str(self.fail)}
        self.config_path.write_text(json.dumps(self.config))
        self.env = {client.CONFIG_ENV: str(self.config_path), client.STATE_ENV: str(self.state),
                    "COS_STATE_DIR": str(self.tasks_root), "COS_LEDGER_MODE": "work"}
        patcher = mock.patch.dict(os.environ, self.env)
        patcher.start()
        self.addCleanup(patcher.stop)
        os.environ.pop(cosl.CREDS_ENV, None)
        self.controller = client.open_inproc(self.config)
        self.seed(TASK)
        self.issue(TASK, 1, time.time() + 3600)

    # Fixtures -------------------------------------------------------------------------------------------
    def command(self, kind, task_id, **payload):
        return {"type": kind, "task_id": task_id, "request_id": "req-" + uuid.uuid4().hex[:12], "actor": OWNER,
                "lease_epoch": self.epoch, "payload": payload}

    def seed(self, task_id, nonce=NONCE):
        """A live attempt 1 on the service (controller commands through the control function) and the task
        directory the worker's brief names."""
        self.epoch = self.controller.claim_lease(OWNER)
        self.controller.submit(self.command("new", task_id, topic="t", cwd="/tmp", scope="s", acceptance=["a"],
                                            fresh_worker=True))
        reserved = self.controller.submit(self.command("attempt", task_id, reason="go", nonce=nonce))
        self.assertEqual(reserved["response"]["nonce"], nonce)
        self.controller.submit(self.command("bind", task_id, pane="w2:p2"))
        task_dir = self.tasks_root / task_id
        task_dir.mkdir(parents=True, exist_ok=True)
        (task_dir / "task.json").write_text(json.dumps({"id": task_id, "attempts": [{"number": 1, "nonce": nonce}]}))

    def issue(self, task_id, attempt, expires):
        base, assume, calls = fake_session(expires)
        path, _ = aws_creds.issue_attempt_credentials(self.config, task_id, attempt, state=self.state, base=base,
                                                      assume=assume)
        self.assertEqual(calls[1][2], f"w.{task_id}.{attempt}")
        return path

    def facts(self, task_id=TASK, attempt=1, kind=""):
        return self.controller.call("read", "facts", task_id=task_id, attempt=attempt, kind=kind)

    def inbox(self, *args, env=None):
        return subprocess.run([sys.executable, str(INBOX), *args], env=env or dict(os.environ), text=True,
                              capture_output=True, timeout=30)

    def post_args(self, task_id=TASK, attempt="1", text="halfway"):
        return ["post", "--task-dir", str(self.tasks_root / task_id), "--task-id", task_id, "--attempt", attempt,
                "--nonce", NONCE, "--kind", "step", "--step", "1/2", "--text", text]

    def drain(self, task_id=TASK, attempt=1, **kwargs):
        return cosl.drain_attempt(task_id, attempt, state=self.state, **kwargs)


class FilesModeTests(WorkerLedgerCase):
    def test_files_mode_is_the_default_and_touches_only_the_task_directory(self):
        for value in (None, "files", "Work", "dual"):
            env = dict(os.environ)
            env.pop("COS_LEDGER_MODE")
            if value is not None:
                env["COS_LEDGER_MODE"] = value
            with self.subTest(mode=value):
                done = self.inbox(*self.post_args(), env=env)
                self.assertEqual(done.returncode, 0, done.stderr)
                result = json.loads(done.stdout)
                self.assertNotIn("ledger", result)
                self.assertTrue((self.tasks_root / TASK / "inbox" / result["posted"]).is_file())
                self.assertFalse((self.state / "worker").exists())
        self.assertEqual(self.facts(), [])

    def test_cosl_post_refuses_in_files_mode(self):
        env = dict(os.environ, COS_LEDGER_MODE="files")
        done = subprocess.run([sys.executable, "-I", "-B", str(COSL), "post", "--task-id", TASK, "--attempt", "1",
                               "--nonce", NONCE, "--kind", "note", "--text", "x"], env=env, text=True,
                              capture_output=True, timeout=30)
        self.assertEqual(done.returncode, 1)
        self.assertIn("COS_LEDGER_MODE is not work", done.stderr)
        self.assertFalse((self.state / "worker").exists())


class WorkModeTests(WorkerLedgerCase):
    def test_inbox_post_and_checklist_reach_the_work_function_and_the_read_function(self):
        done = self.inbox(*self.post_args())
        self.assertEqual(done.returncode, 0, done.stderr)
        posted = json.loads(done.stdout)
        self.assertEqual((posted["ledger"]["queued"], posted["ledger"]["sent"], posted["ledger"]["left"]),
                         (True, 1, 0), posted)
        file_body = (self.tasks_root / TASK / "inbox" / posted["posted"]).read_text().rstrip("\n")
        items = '[{"text": "Build", "state": "doing"}]'
        checked = self.inbox("tasks", "--task-dir", str(self.tasks_root / TASK), "--task-id", TASK, "--attempt", "1",
                             "--nonce", NONCE, "--items", items)
        self.assertEqual(checked.returncode, 0, checked.stderr)
        self.assertEqual(json.loads(checked.stdout)["ledger"]["sent"], 1)
        facts = {item["sk"]: item for item in self.facts()}
        key = "MSG#" + posted["posted"][:-len(".json")]
        self.assertEqual(facts[key]["body"], file_body)          # the same bytes as the inbox file
        self.assertEqual(json.loads(facts["CHK"]["body"])["items"], [{"text": "Build", "state": "doing"}])
        unread = self.controller.call("read", "inbox", task_id=TASK, attempt=1)
        self.assertEqual([item["sk"] for item in unread], [key])
        self.assertEqual(json.loads((self.state / "worker" / f"{TASK}.1" / "nonce").read_text()), {"nonce": NONCE})

    def test_hook_entries_without_a_nonce_take_it_from_the_task_record(self):
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        box.put("hook", "put_state", {"kind": "HOOK", "seq": 5, "body": '{"status": "working"}'})
        box.put("he", "hook_event", {"key": "100-ab", "line": '{"event": "PostToolUse"}'})
        summary = self.drain()
        self.assertEqual((summary["sent"], summary["left"]), (2, 0), summary)
        facts = {item["sk"]: item["body"] for item in self.facts()}
        self.assertEqual(facts["HOOK"], '{"status": "working"}')
        self.assertEqual(facts["HE#100-ab"], '{"event": "PostToolUse"}')

    def test_without_a_known_nonce_worker_state_waits_and_hook_events_still_go(self):
        (self.tasks_root / TASK / "task.json").write_text(json.dumps({"id": TASK, "attempts": []}))
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        box.put("hook", "put_state", {"kind": "HOOK", "seq": 5, "body": "{}"})
        box.put("he", "hook_event", {"key": "101-ab", "line": "{}"})
        summary = self.drain()
        self.assertEqual((summary["sent"], summary["waiting_nonce"], summary["left"]), (1, 1, 1), summary)
        box.write_nonce(NONCE)
        self.assertEqual(self.drain()["sent"], 1)
        self.assertEqual({item["sk"] for item in self.facts()}, {"HOOK", "HE#101-ab"})

    def test_a_newer_worker_state_supersedes_a_queued_one(self):
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        box.put("hook", "put_state", {"kind": "HOOK", "seq": 1, "body": "old"})
        first = box.names()
        box.put("hook", "put_state", {"kind": "HOOK", "seq": 2, "body": "new"})
        self.assertEqual(len(box.names()), 1)
        self.assertNotEqual(box.names(), first)
        self.drain()
        self.assertEqual([item["body"] for item in self.facts(kind="HOOK")], ["new"])

    def test_the_outbox_is_capped(self):
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        line = "x" * 4000
        queued = [box.put("he", "hook_event", {"key": f"k{i}", "line": line}) for i in range(80)]
        self.assertIn(None, queued)
        self.assertLessEqual(box.size(), cosl.OUTBOX_CAP)
        self.assertEqual(queued.index(None), len(box.names()))

    def test_a_secret_shaped_body_never_leaves_the_host(self):
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        box.put("he", "hook_event", {"key": "s1", "line": "token ghp_" + "A1b2C3d4" * 4 + "Zz9Y"})
        summary = self.drain()
        self.assertEqual((summary["sent"], summary["parked"]), (0, 1))
        self.assertIn("SecretDetected", json.loads((box.parked_dir / box.parked()[0]).read_text())["parked"])
        self.assertEqual(self.facts(), [])


class DeniedWriteTests(WorkerLedgerCase):
    """The function takes the attempt from the session name; the body cannot widen it."""

    def test_a_fact_for_another_attempt_or_task_is_refused_and_parked(self):
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        box.put("msg", "post", {"attempt": 2, "kind": "MSG", "key": "2-1-aa", "body": "{}", "nonce": NONCE})
        box.put("msg", "post", {"task_id": OTHER_TASK, "kind": "MSG", "key": "1-1-bb", "body": "{}", "nonce": NONCE})
        box.put("msg", "post", {"kind": "MSG", "key": "1-1-cc", "body": "{}", "nonce": NONCE})   # positive control
        summary = self.drain()
        self.assertEqual((summary["sent"], summary["parked"], summary["left"]), (1, 2, 0), summary)
        reasons = [json.loads((box.parked_dir / name).read_text())["parked"] for name in box.parked()]
        self.assertEqual(reasons, ["Forbidden: a worker session may write only its own attempt's facts"] * 2)
        self.assertEqual([item["sk"] for item in self.facts()], ["MSG#1-1-cc"])
        self.assertEqual(self.controller.store.query(model.worker_pk(TASK, 2)), [])
        self.assertEqual(self.controller.store.query(model.worker_pk(OTHER_TASK, 1)), [])

    def test_attempt_two_credentials_cannot_write_while_attempt_one_is_live(self):
        """An attempt 2 session (another attempt of the same task) cannot write: the service has no live
        attempt 2, so the kernel refuses it (422) and nothing lands."""
        self.issue(TASK, 2, time.time() + 3600)
        box = cosl.AttemptOutbox(TASK, 2, self.state)
        box.put("msg", "post", {"kind": "MSG", "key": "2-1-dd", "body": "{}", "nonce": NONCE})
        summary = self.drain(attempt=2)
        self.assertEqual((summary["sent"], summary["parked"]), (0, 1), summary)
        self.assertEqual(self.controller.store.query(model.worker_pk(TASK, 2)), [])

    def test_a_credential_file_of_another_attempt_is_not_used(self):
        other = self.issue(TASK, 2, time.time() + 3600)
        os.environ[cosl.CREDS_ENV] = str(other)          # attempt 2's file named for attempt 1's outbox
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        box.put("msg", "post", {"kind": "MSG", "key": "1-2-ee", "body": "{}", "nonce": NONCE})
        summary = self.drain()
        self.assertEqual((summary["sent"], summary["stopped"], summary["left"]), (0, "unavailable:unconfigured", 1))
        self.assertEqual(self.facts(), [])

    def test_a_wrong_nonce_is_refused_by_the_kernel(self):
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        box.put("msg", "post", {"kind": "MSG", "key": "1-3-ff", "body": "{}", "nonce": "f" * 16})
        summary = self.drain()
        self.assertEqual(summary["parked"], 1)
        self.assertIn("nonce", json.loads((box.parked_dir / box.parked()[0]).read_text())["parked"])
        self.assertEqual(self.facts(), [])


class QueueingTests(WorkerLedgerCase):
    def test_expired_credentials_queue_and_drain_after_renewal(self):
        self.issue(TASK, 1, time.time() - 10)
        done = self.inbox(*self.post_args(text="while expired"))
        self.assertEqual(done.returncode, 0, done.stderr)
        ledger = json.loads(done.stdout)["ledger"]
        self.assertEqual((ledger["queued"], ledger["sent"], ledger["stopped"], ledger["left"]),
                         (True, 0, "unavailable:credentials_expired", 1), ledger)
        self.assertEqual(self.facts(), [])
        status = json.loads((self.state / "worker" / f"{TASK}.1" / "status.json").read_text())
        self.assertEqual(status["last_error"]["kind"], "unavailable:credentials_expired")
        # The breaker holds a second automatic drain; renewal plus the explicit drain sends it.
        self.assertEqual(self.drain(blocking=False)["stopped"], "breaker")
        self.issue(TASK, 1, time.time() + 3600)
        renewed = self.drain(reset=True)
        self.assertEqual((renewed["sent"], renewed["left"]), (1, 0), renewed)
        self.assertEqual(len(self.facts(kind="MSG#")), 1)

    def test_missing_credentials_queue(self):
        aws_creds.remove_attempt_credentials(self.state, TASK, 1)
        box = cosl.AttemptOutbox(TASK, 1, self.state)
        box.put("he", "hook_event", {"key": "m1", "line": "{}"})
        self.assertEqual(self.drain()["stopped"], "unavailable:credentials_expired")
        self.issue(TASK, 1, time.time() + 3600)
        self.assertEqual(self.drain(reset=True)["sent"], 1)

    def test_offline_queues_and_drains_when_back(self):
        for word in ("refused", "503", "500"):
            with self.subTest(failure=word):
                self.fail.write_text(word)
                done = self.inbox(*self.post_args(text="offline " + word))
                ledger = json.loads(done.stdout)["ledger"]
                self.assertEqual((ledger["queued"], ledger["sent"]), (True, 0), ledger)
                self.assertTrue(ledger["stopped"].startswith("unavailable:"), ledger)
                self.fail.unlink()
                self.assertEqual(self.drain(reset=True)["left"], 0)
        self.assertEqual(len(self.facts(kind="MSG#")), 3)

    def test_the_cosl_cli_drains_and_observe_prints_no_key(self):
        self.issue(TASK, 1, time.time() - 10)
        env = dict(os.environ)
        posted = subprocess.run([sys.executable, "-I", "-B", str(COSL), "post", "--task-id", TASK, "--attempt", "1",
                                 "--nonce", NONCE, "--kind", "note", "--text", "remote note"], env=env, text=True,
                                capture_output=True, timeout=30)
        self.assertEqual(posted.returncode, 0, posted.stderr)
        observed = subprocess.run([sys.executable, "-I", "-B", str(COSL), "observe", "--task-id", TASK, "--attempt",
                                   "1"], env=env, text=True, capture_output=True, timeout=30)
        self.assertEqual(observed.returncode, 0, observed.stderr)
        self.assertEqual(len(json.loads(observed.stdout)["outbox"]), 1)
        self.assertNotIn(SECRET_KEY, observed.stdout + posted.stdout)
        self.issue(TASK, 1, time.time() + 3600)
        drained = subprocess.run([sys.executable, "-I", "-B", str(COSL), "drain", "--task-id", TASK, "--attempt", "1"],
                                 env=env, text=True, capture_output=True, timeout=30)
        self.assertEqual((drained.returncode, json.loads(drained.stdout)["sent"]), (0, 1), drained.stderr)
        self.assertEqual(len(self.facts(kind="MSG#")), 1)

    def test_cosl_publish_sends_the_envelope_once(self):
        envelope = self.base / "envelope-1.json"
        envelope.write_text(json.dumps({"status": "done"}))
        for _ in range(2):
            done = subprocess.run([sys.executable, "-I", "-B", str(COSL), "publish", "--task-id", TASK, "--attempt",
                                   "1", "--nonce", NONCE, "--envelope", str(envelope)], env=dict(os.environ),
                                  text=True, capture_output=True, timeout=30)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(json.loads(done.stdout)["sent"], 1)
        self.assertEqual([item["body"] for item in self.facts(kind="ENV")], [envelope.read_text()])


class CoslCommandTests(WorkerLedgerCase):
    def cosl(self, *args, env=None):
        return subprocess.run([sys.executable, "-I", "-B", str(COSL), *args], env=env or dict(os.environ), text=True,
                              capture_output=True, timeout=30)

    def test_creds_remove_deletes_the_attempt_file(self):
        path = self.state / "creds" / f"{TASK}.1.json"
        self.assertTrue(path.is_file())
        done = self.cosl("creds", "--remove", "--task-id", TASK, "--attempt", "1")
        self.assertEqual((done.returncode, json.loads(done.stdout)), (0, {"removed": True}), done.stderr)
        self.assertFalse(path.exists())

    def test_creds_refuses_a_work_boundary_before_any_aws_call(self):
        self.config_path.write_text(json.dumps({**self.config, "transport": None, "boundary": "work"}))
        env = dict(os.environ, PATH="/nonexistent")          # an aws CLI call would fail differently
        done = self.cosl("creds", "--task-id", TASK, "--attempt", "2", env=env)
        self.assertEqual(done.returncode, 1)
        self.assertRegex(done.stderr, 'boundary personal|boundary "work" runs only a local backend')
        self.assertFalse((self.state / "creds" / f"{TASK}.2.json").exists())

    def test_brief_prints_only_a_local_brief(self):
        missing = self.cosl("brief", "--task-id", TASK, "--attempt", "1")
        self.assertEqual(missing.returncode, 1)
        self.assertIn("no read function", missing.stderr)
        (self.tasks_root / TASK / "brief-1.md").write_text("the brief\n")
        self.assertEqual(self.cosl("brief", "--task-id", TASK, "--attempt", "1").stdout, "the brief\n")

    def test_identity_is_checked(self):
        for task_id, attempt in (("XYZ", "1"), (TASK, "0"), (TASK, "1000")):
            done = self.cosl("observe", "--task-id", task_id, "--attempt", attempt)
            self.assertEqual(done.returncode, 1, (task_id, attempt))
        self.assertFalse((self.state / "worker").exists())


class AttemptCredentialTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)
        self.config = {"source_profile": "p", "region": REGION, "roles": ROLES}

    def test_the_session_name_and_path_follow_design_9_4(self):
        self.assertEqual(aws_creds.attempt_session_name(TASK, 12), f"w.{TASK}.12")
        self.assertEqual(len(aws_creds.attempt_session_name(TASK, 9999)), 23)
        for task_id, attempt in (("A1B2C3D4E5F60718", 1), (TASK, 0), (TASK, "1"), ("../x", 1), (TASK, 10000)):
            with self.subTest(task_id=task_id, attempt=attempt):
                with self.assertRaises(aws_creds.CredentialError):
                    aws_creds.attempt_creds_path(self.state, task_id, attempt)
        self.assertEqual(aws_creds.attempt_creds_path(self.state, TASK, 3), self.state / "creds" / f"{TASK}.3.json")

    def test_issue_writes_a_private_file_the_worker_reads(self):
        base, assume, calls = fake_session(time.time() + 3600)
        path, expires = aws_creds.issue_attempt_credentials(self.config, TASK, 1, state=self.state, base=base,
                                                            assume=assume)
        self.assertEqual(calls, [("base", "p"), ("assume", ROLES["worker"], f"w.{TASK}.1", REGION)])
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
        reader = aws_creds.AttemptCredentials(path, TASK, 1)
        self.assertEqual(reader.credentials().secret_key, SECRET_KEY)
        self.assertEqual(reader.expires(), expires)
        self.assertTrue(aws_creds.remove_attempt_credentials(self.state, TASK, 1))
        self.assertFalse(aws_creds.remove_attempt_credentials(self.state, TASK, 1))

    def test_issue_needs_the_worker_role(self):
        for config in ({**self.config, "roles": {"worker": ROLES["controller"]}}, {**self.config, "region": ""}):
            with self.assertRaises(aws_creds.CredentialError) as raised:
                aws_creds.issue_attempt_credentials(config, TASK, 1, state=self.state,
                                                    base=lambda *_a, **_k: self.fail("no AWS call"))
            self.assertEqual(raised.exception.kind, "unconfigured")

    def test_the_reader_refuses_what_it_must_not_use(self):
        base, assume, _ = fake_session(time.time() + 3600)
        path, _ = aws_creds.issue_attempt_credentials(self.config, TASK, 1, state=self.state, base=base, assume=assume)
        cases = {"another session": (aws_creds.AttemptCredentials(path, TASK, 2), "unconfigured"),
                 "missing": (aws_creds.AttemptCredentials(self.state / "none.json", TASK, 1), "credentials_expired"),
                 "expired": (aws_creds.AttemptCredentials(path, TASK, 1, now=lambda: time.time() + 3590),
                             "credentials_expired")}
        for name, (reader, kind) in cases.items():
            with self.subTest(name):
                with self.assertRaises(aws_creds.CredentialError) as raised:
                    reader.credentials()
                self.assertEqual(raised.exception.kind, kind)
                self.assertNotIn(SECRET_KEY, str(raised.exception))
        path.chmod(0o640)
        with self.assertRaises(aws_creds.CredentialError) as raised:
            aws_creds.AttemptCredentials(path, TASK, 1).credentials()
        self.assertEqual(raised.exception.kind, "unconfigured")
        link = self.state / "link.json"
        path.chmod(0o600)
        link.symlink_to(path)
        with self.assertRaises(aws_creds.CredentialError):
            aws_creds.AttemptCredentials(link, TASK, 1).credentials()


class WorkConfigTests(unittest.TestCase):
    CONFIG = {"schema": 1, "boundary": "personal", "backend": "dual", "region": REGION, "urls": URLS,
              "roles": ROLES, "source_profile": "pve-bootstrap-ssm", "session_name": "pro-dev"}

    def test_the_deployed_shape_passes(self):
        self.assertIs(cosl.work_config(self.CONFIG, host="pro-dev"), self.CONFIG)

    def test_refusals_before_any_credential_is_read(self):
        cases = {"work boundary": ({**self.CONFIG, "boundary": "work"}, "pro-dev"),
                 "work host": (self.CONFIG, "dgyk09tw31"),
                 "no work URL": ({**self.CONFIG, "urls": {k: v for k, v in URLS.items() if k != "work"}}, "pro-dev"),
                 "foreign URL": ({**self.CONFIG, "urls": {**URLS, "work": "https://example.com/"}}, "pro-dev"),
                 "controller as worker": ({**self.CONFIG, "roles": {**ROLES, "worker": ROLES["controller"]}},
                                          "pro-dev")}
        for name, (config, host) in cases.items():
            with self.subTest(name):
                with self.assertRaises(model.Unavailable) as raised:
                    cosl.work_config(config, host=host)
                self.assertEqual(raised.exception.kind, "unconfigured")

    def test_inproc_needs_the_test_config_variable(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop(client.CONFIG_ENV, None)
            with self.assertRaises(model.Unavailable):
                cosl.work_config({"transport": "inproc"})


def fixture_cli(argv):
    """The hook shell tests' fixture (no unittest run):
      --fixture <base> <task> 1 <task-root>: inproc config <base>/config.json over <base>/ledger.sqlite3,
          a live attempt 1 of <task> with nonce NONCE, its credential file under <base>/state, and
          <task-root>/<task>/task.json naming the nonce. Prints the config path.
      --facts <config> <task> <attempt>: the facts the read function returns, as JSON."""
    if argv[0] == "--facts":
        os.environ[client.CONFIG_ENV] = argv[1]
        remote = client.open_inproc(json.loads(Path(argv[1]).read_text()))
        print(json.dumps(remote.call("read", "facts", task_id=argv[2], attempt=int(argv[3])), sort_keys=True))
        return 0
    base, task_id, attempt, task_root = Path(argv[1]), argv[2], int(argv[3]), Path(argv[4])
    if attempt != 1:
        raise SystemExit("the fixture opens attempt 1 only")
    config = {"schema": 1, "boundary": "personal", "backend": "dual", "region": REGION, "urls": URLS, "roles": ROLES,
              "source_profile": "test", "session_name": "pro-dev", "transport": "inproc",
              "inproc_store": str(base / "ledger.sqlite3")}
    path = base / "config.json"
    path.write_text(json.dumps(config))
    os.environ[client.CONFIG_ENV] = str(path)
    remote = client.open_inproc(config)
    epoch = remote.claim_lease(OWNER)

    def submit(kind, **payload):
        return remote.submit({"type": kind, "task_id": task_id, "request_id": "req-" + uuid.uuid4().hex[:12],
                              "actor": OWNER, "lease_epoch": epoch, "payload": payload})
    submit("new", topic="t", cwd="/tmp", scope="s", acceptance=["a"], fresh_worker=True)
    submit("attempt", reason="go", nonce=NONCE)
    submit("bind", pane="w2:p2")
    attempts = [{"number": 1, "nonce": NONCE}]
    (task_root / task_id).mkdir(parents=True, exist_ok=True)
    (task_root / task_id / "task.json").write_text(json.dumps({"id": task_id, "attempts": attempts}))
    base_fn, assume, _ = fake_session(time.time() + 3600)
    aws_creds.issue_attempt_credentials(config, task_id, attempt, state=base / "state", base=base_fn, assume=assume)
    print(path)
    return 0


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] in ("--fixture", "--facts"):
        sys.exit(fixture_cli(sys.argv[1:]))
    unittest.main()
