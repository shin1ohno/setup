"""One conformance suite for every ItemStore backend (design 5898e407e00a4d22 section 4.6).

The same cases run unchanged against LocalLedger(SqliteItemStore) and LocalLedger(DynamoItemStore) on
DynamoDB Local. The DynamoDB fixture runs when COS_LEDGER_DYNAMODB_ENDPOINT names a reachable endpoint
(CI job cos-ledger-conformance); otherwise it is skipped with the reason printed. The SQLite fixture runs
with socket connections disabled, so the whole suite also proves the SQLite backend uses no network.
WorkConfigSqliteConformance runs it once more on the item store of the SqliteStore that ledger_store.open()
selects from a work-boundary client config (step M4w), the way work-pro opens its ledger.
"""

import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
import unittest
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))

import ledger_model as model  # noqa: E402
import ledger_store  # noqa: E402
import sqlite_store  # noqa: E402
from ledger_core import Command, Fact, LocalLedger, plan_fact, context  # noqa: E402
from ledger_import import Importer  # noqa: E402
from ledger_model import Conflict, Rejected, SecretDetected, Unavailable  # noqa: E402
from item_store import (Absent, All, Cancelled, Check, Delete, DynamoItemStore, Eq, FaultyItemStore, In,  # noqa: E402
                        Present, Put, SqliteItemStore, TooLarge)

OWNER = "/run/herdr.sock#w1:p1"
OTHER = "/run/herdr.sock#w9:p1"
REMOTE = "hc:space-2#t7"
ENDPOINT = os.environ.get("COS_LEDGER_DYNAMODB_ENDPOINT", "")
SHA = "a" * 64


class Clock:
    def __init__(self):
        import time
        self.now = time.time()

    def __call__(self):
        return self.now


class RaceStore:
    """Runs a competing writer just before the first transact reaches the inner store."""

    def __init__(self, inner, competitor):
        self.inner, self.competitor, self.fired = inner, competitor, False

    def __getattr__(self, name):
        return getattr(self.inner, name)

    def transact(self, ops, token=""):
        if not self.fired:
            self.fired = True
            self.competitor()
        return self.inner.transact(ops, token)


def tid(number):
    return f"{number:016x}"


def base_task(task_id, state="queued", *, owner=OWNER, attempts=0, pane="w5:p5", contract="legacy", **extra):
    task = {"id": task_id, "owner": owner, "topic": "seeded", "cwd": "/tmp", "scope": "s", "acceptance": ["a"],
            "state": state, "max_attempts": 3,
            "attempts": [{"number": n, "nonce": f"{n:016x}", "pane": pane if n == attempts else f"old:{n}",
                          "created_at": "2026-12-01T00:00:00+00:00"} for n in range(1, attempts + 1)],
            "history": [{"at": "2026-12-01T00:00:00+00:00", "state": state, "note": "seeded", "evidence": []}],
            "fresh_worker": False, "contract": contract, "created_at": "2026-12-01T00:00:00+00:00",
            "last_report": None, "report_pending": False, "updated_at": "2026-12-01T00:00:00+00:00"}
    task.update(extra)
    return task


class ConformanceCases:
    """Mixed into one TestCase per backend; make_store() is the only difference."""

    def setUp(self):
        self.clock = Clock()
        self.store = self.make_store()
        self.ledger = self.make_ledger(self.store)
        self.epoch = self.ledger.claim_lease(OWNER)
        self.requests = 0

    def make_ledger(self, store):
        return LocalLedger(store, clock=self.clock, sleep=lambda seconds: None)

    def cmd(self, kind, task_id, expected=None, *, actor=OWNER, epoch=None, request=None, **payload):
        self.requests += 1
        return Command(kind, task_id, request or f"req-{uuid.uuid4().hex[:12]}", actor,
                       self.epoch if epoch is None else epoch, expected, payload)

    def submit(self, kind, task_id, expected=None, **kwargs):
        return self.ledger.submit(self.cmd(kind, task_id, expected, **kwargs))

    def new(self, task_id, **payload):
        payload = {"topic": "t", "cwd": "/tmp", "scope": "s", "acceptance": ["a"], **payload}
        return self.submit("new", task_id, None, **payload)

    def seed(self, task):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root) / task["id"]
            directory.mkdir()
            (directory / "task.json").write_bytes(model.render_task(task))
            receipt = Importer(self.store).run(root)
            self.assertEqual(receipt["errors"], [])

    def started(self, task_id, pane="w2:p2", *, actor=OWNER, fresh=True, **payload):
        if actor != OWNER:
            epoch = self.ledger.claim_lease(actor)
        else:
            epoch = self.epoch
        self.ledger.submit(self.cmd("new", task_id, None, actor=actor, epoch=epoch, topic="t", cwd="/tmp",
                                    scope="s", fresh_worker=fresh, **payload))
        reserved = self.ledger.submit(self.cmd("attempt", task_id, None, actor=actor, epoch=epoch, reason="go"))
        if pane:
            self.ledger.submit(self.cmd("bind", task_id, None, actor=actor, epoch=epoch, pane=pane))
        return reserved.response["nonce"]

    def seq(self, task_id):
        return self.ledger.head(task_id)["seq"]

    # ---------------------------------------------------------------------------------------------------
    # State machine and per-task CAS

    def test_every_transition_pair_is_allowed_or_rejected_with_todays_text(self):
        states = list(model.TRANSITIONS)
        number = 0x100
        for old in states:
            for new in states:
                number += 1
                task_id = tid(number)
                self.seed(base_task(task_id, old, attempts=1))
                kind = "accepted" if new == "accepted" else "update"
                with self.subTest(old=old, new=new):
                    if new in model.TRANSITIONS[old]:
                        self.submit(kind, task_id, 2, state=new, evidence=["observed"], note="n")
                        self.assertEqual(self.ledger.task(task_id)["state"], new)
                    else:
                        with self.assertRaises(Rejected) as caught:
                            self.submit(kind, task_id, 2, state=new, evidence=["observed"], note="n")
                        self.assertEqual(caught.exception.reason, f"invalid transition: {old} -> {new}")
                        self.assertEqual(self.ledger.task(task_id)["state"], old)

    def test_attempt_reservation_only_from_reserve_states(self):
        task_id = tid(1)
        self.started(task_id)
        with self.assertRaises(Rejected) as caught:
            self.submit("attempt", task_id, None, reason="again")
        self.assertEqual(caught.exception.reason, "reconcile the existing attempt before reserving another")

    def test_stale_expected_seq_is_conflict_with_current_seq(self):
        task_id = tid(2)
        self.new(task_id)
        self.submit("update", task_id, 1, state="needs-user", note="n")
        with self.assertRaises(Conflict) as caught:
            self.submit("update", task_id, 1, state="cancelled", note="late")
        self.assertEqual(caught.exception.current_seq, 2)

    def test_two_racing_submitters_exactly_one_wins_and_loser_rereads(self):
        task_id = tid(3)
        self.new(task_id)
        rival = self.make_ledger(self.store)
        outcomes = []

        def competitor():
            outcomes.append(rival.submit(self.cmd("update", task_id, 1, state="needs-user", note="rival")))

        racer = self.make_ledger(RaceStore(self.store, competitor))
        with self.assertRaises(Conflict) as caught:
            racer.submit(self.cmd("update", task_id, 1, state="cancelled", note="loser"))
        self.assertEqual(len(outcomes), 1)
        self.assertEqual(caught.exception.current_seq, 2)
        events = self.store.query("T#" + task_id, prefix="EV#")
        self.assertEqual(len(events), 2)
        self.assertEqual(self.ledger.task(task_id)["history"][-1]["note"], "rival")
        retried = self.submit("update", task_id, self.seq(task_id), state="cancelled", note="loser again")
        self.assertEqual(retried.seq, 3)

    def test_event_types_cannot_change_fields_outside_their_registry(self):
        task_id = tid(4)
        self.new(task_id)
        with self.assertRaises(Rejected):
            self.submit("observe", task_id, 1, changes=[{"op": "set", "path": ["owner"], "value": OTHER}])
        with self.assertRaises(Rejected) as caught:
            self.submit("observe", task_id, 1, changes=[{"op": "set", "path": ["state"], "value": "running"}])
        self.assertEqual(caught.exception.reason, "observe may not change state")
        self.assertEqual((self.ledger.task(task_id)["owner"], self.ledger.task(task_id)["state"]), (OWNER, "queued"))
        with self.assertRaises(Rejected):
            self.submit("observe", task_id, 1, changes=[{"op": "set", "path": ["history"], "value": []}])

    # ---------------------------------------------------------------------------------------------------
    # Idempotency

    def test_replayed_request_id_returns_stored_response_and_one_event(self):
        task_id = tid(5)
        self.new(task_id)
        command = self.cmd("update", task_id, 1, request="same-request", state="needs-user", note="n")
        first = self.ledger.submit(command)
        second = self.ledger.submit(command)
        self.assertFalse(first.replayed)
        self.assertTrue(second.replayed)
        self.assertEqual(first.response, second.response)
        self.assertEqual(len(self.store.query("T#" + task_id, prefix="EV#")), 2)

    def test_request_id_reused_for_a_different_command_is_rejected(self):
        task_id = tid(6)
        self.new(task_id)
        self.ledger.submit(self.cmd("update", task_id, 1, request="r", state="needs-user", note="n"))
        with self.assertRaises(Rejected):
            self.ledger.submit(self.cmd("update", task_id, 2, request="r", state="cancelled", note="n"))

    def test_fact_key_is_create_only(self):
        task_id = tid(7)
        nonce = self.started(task_id)
        first = self.ledger.post(Fact(task_id, 1, nonce, "MSG", "1-1-a.json", '{"text":"hi"}'))
        again = self.ledger.post(Fact(task_id, 1, nonce, "MSG", "1-1-a.json", '{"text":"hi"}'))
        self.assertTrue(first.applied)
        self.assertTrue(again.existing)
        with self.assertRaises(Conflict):
            self.ledger.post(Fact(task_id, 1, nonce, "MSG", "1-1-a.json", '{"text":"changed"}'))
        self.assertEqual([m["body"] for m in self.ledger.facts(task_id, 1, "MSG#")], ['{"text":"hi"}'])

    def test_worker_state_is_last_writer_wins_by_seq(self):
        task_id = tid(8)
        nonce = self.started(task_id)
        self.ledger.put_state(Fact(task_id, 1, nonce, "CHK", "", "v2", seq=2))
        stale = self.ledger.put_state(Fact(task_id, 1, nonce, "CHK", "", "v1", seq=1))
        self.assertFalse(stale.applied)
        self.ledger.put_state(Fact(task_id, 1, nonce, "CHK", "", "v3", seq=3))
        self.assertEqual(self.ledger.facts(task_id, 1, "CHK")[0]["body"], "v3")

    # ---------------------------------------------------------------------------------------------------
    # Cross-task invariants

    def test_linear_child_is_unique_across_tasks(self):
        self.new(tid(10))
        self.new(tid(11))
        self.submit("linear-attach", tid(10), None, child="sh1-500", parent="SH1-1", note="n")
        with self.assertRaises(Rejected) as caught:
            self.submit("linear-attach", tid(11), None, child="SH1-500", parent="SH1-2", note="n")
        self.assertEqual(caught.exception.reason, "Linear child already belongs to a task")
        self.assertEqual(self.ledger.task(tid(10))["linear"]["child"], "SH1-500")
        self.assertNotIn("linear", self.ledger.task(tid(11)))

    def test_linear_child_race_exactly_one_wins(self):
        self.new(tid(12))
        self.new(tid(13))
        rival = self.make_ledger(self.store)

        def competitor():
            rival.submit(self.cmd("linear-attach", tid(12), None, child="SH1-600", parent="SH1-1", note="r"))

        racer = self.make_ledger(RaceStore(self.store, competitor))
        with self.assertRaises(Rejected) as caught:
            racer.submit(self.cmd("linear-attach", tid(13), None, child="SH1-600", parent="SH1-3", note="l"))
        self.assertEqual(caught.exception.reason, "Linear child already belongs to a task")
        self.assertNotIn("linear", self.ledger.task(tid(13)))

    def test_linear_parent_and_child_roles_never_overlap(self):
        for number in (14, 15, 16):
            self.new(tid(number))
        self.submit("linear-attach", tid(14), None, child="SH1-700", parent="SH1-701", note="n")
        with self.assertRaises(Rejected) as caught:
            self.submit("linear-attach", tid(15), None, child="SH1-701", parent="SH1-9", note="n")
        self.assertEqual(caught.exception.reason, "Linear parent and child roles must not overlap")
        with self.assertRaises(Rejected) as caught:
            self.submit("linear-attach", tid(16), None, child="SH1-9", parent="SH1-700", note="n")
        self.assertEqual(caught.exception.reason, "Linear parent and child roles must not overlap")
        self.submit("linear-attach", tid(15), None, child="SH1-702", parent="SH1-701", note="shared parent")
        parent = self.store.get(*model.linear_parent_key("SH1-701"))
        self.assertEqual(parent["tasks"], [tid(14), tid(15)])

    def test_linear_roles_race_exactly_one_wins(self):
        self.new(tid(17))
        self.new(tid(18))
        rival = self.make_ledger(self.store)

        def competitor():
            rival.submit(self.cmd("linear-attach", tid(17), None, child="SH1-801", parent="SH1-800", note="r"))

        racer = self.make_ledger(RaceStore(self.store, competitor))
        with self.assertRaises(Rejected) as caught:
            racer.submit(self.cmd("linear-attach", tid(18), None, child="SH1-800", parent="SH1-5", note="l"))
        self.assertEqual(caught.exception.reason, "Linear parent and child roles must not overlap")

    def test_lineage_budget_three_members_race_for_the_last_attempt(self):
        origin = {"request_key": "req", "action_id": "act", "source_sha256": SHA, "receipt_sha256": SHA}
        members = [tid(20), tid(21), tid(22)]
        for task_id in members:
            self.new(task_id, origin=origin, max_attempts=3)
        self.submit("attempt", members[0], None, reason="one")
        self.submit("update", members[0], None, state="needs-user", note="n")
        self.submit("attempt", members[0], None, reason="two")
        # Budget 3, spent 2: members 1 and 2 race for the last attempt while member 0 also takes it.
        rivals = []

        def competitor():
            rival = self.make_ledger(self.store)
            rivals.append(rival.submit(self.cmd("attempt", members[1], None, reason="rival")))

        racer = self.make_ledger(RaceStore(self.store, competitor))
        with self.assertRaises(Rejected) as caught:
            racer.submit(self.cmd("attempt", members[2], None, reason="loser"))
        self.assertEqual(caught.exception.reason,
                         "attempt budget exhausted over request lineage; explicit user extension required")
        head = self.store.get(*model.lineage_head_key(model.lineage_origin_key(origin)))
        self.assertEqual(len(head["spent_keys"]), 3)
        self.assertEqual(head["members"], sorted(members))
        lines = [item["line"] for item in self.store.query("LIN#" + head["origin_key"], prefix="E#")]
        entries, heads = model.verify_lineage_chain(lines, origin)
        self.assertEqual(heads[-1], head["chain_head"])
        self.assertEqual([e["kind"] for e in entries].count("reserve"), 3)
        self.assertEqual(self.ledger.task(members[1])["lineage"]["index_head"], head["chain_head"])

    def test_fresh_worker_pane_is_never_reused(self):
        self.started(tid(30), pane="w3:p1")
        with self.assertRaises(Rejected) as caught:
            self.started(tid(31), pane=None)
            self.submit("bind", tid(31), None, pane="w3:p1")
        self.assertEqual(caught.exception.reason, "fresh worker cannot use a previously bound pane")
        with self.assertRaises(Rejected) as caught:
            self.submit("bind", tid(31), None, pane="w1:p1")
        self.assertEqual(caught.exception.reason, "fresh worker cannot use the controller pane")
        self.submit("bind", tid(31), None, pane="w3:p2")

    def test_fresh_worker_pane_is_never_reused_after_handoff(self):
        self.started(tid(32), pane="w4:p1")
        self.ledger.claim_lease(REMOTE)
        self.submit("handoff", tid(32), None, to=REMOTE, evidence=["owner said"])
        epoch = self.ledger.claim_lease(REMOTE, expected_epoch=1)
        self.ledger.submit(self.cmd("new", tid(33), None, actor=REMOTE, epoch=epoch, topic="t", cwd="/tmp",
                                    scope="s"))
        self.ledger.submit(self.cmd("attempt", tid(33), None, actor=REMOTE, epoch=epoch, reason="go"))
        with self.assertRaises(Rejected) as caught:
            self.ledger.submit(self.cmd("bind", tid(33), None, actor=REMOTE, epoch=epoch, pane="w4:p1"))
        self.assertEqual(caught.exception.reason, "fresh worker cannot use a previously bound pane")

    def test_fresh_worker_pane_race_exactly_one_wins(self):
        self.started(tid(34), pane=None)
        self.started(tid(35), pane=None)
        rival = self.make_ledger(self.store)

        def competitor():
            rival.submit(self.cmd("bind", tid(34), None, pane="w6:p6"))

        racer = self.make_ledger(RaceStore(self.store, competitor))
        with self.assertRaises(Rejected) as caught:
            racer.submit(self.cmd("bind", tid(35), None, pane="w6:p6"))
        self.assertEqual(caught.exception.reason, "fresh worker cannot use a previously bound pane")

    def test_pr_merge_is_recorded_exactly_once(self):
        task_id = tid(40)
        url = "https://github.com/shin1ohno/setup/pull/1"
        self.new(task_id)
        self.submit("pr", task_id, None, url=url)
        self.assertEqual([i["url"] for i in self.ledger.open_prs("shin1ohno/setup")], [url])
        rival = self.make_ledger(self.store)

        def competitor():
            rival.submit(self.cmd("merged", task_id, None, url=url, sha="b" * 40))

        racer = self.make_ledger(RaceStore(self.store, competitor))
        again = racer.submit(self.cmd("merged", task_id, None, url=url, sha="b" * 40))
        self.assertEqual(again.response["added"], False)
        task = self.ledger.task(task_id)
        self.assertEqual(sum(1 for entry in task["history"] if "merge" in entry), 1)
        self.assertEqual(self.ledger.open_prs("shin1ohno/setup"), [])
        with self.assertRaises(Rejected):
            self.submit("merged", task_id, None, url=url, sha="c" * 40)

    def test_envelope_is_create_only_and_only_the_live_attempt_publishes(self):
        task_id = tid(41)
        nonce = self.started(task_id)
        posted = self.ledger.publish_envelope(task_id, 1, nonce, '{"status":"done"}')
        self.assertTrue(posted.applied)
        self.assertTrue(self.ledger.publish_envelope(task_id, 1, nonce, '{"status":"done"}').existing)
        with self.assertRaises(Conflict):
            self.ledger.publish_envelope(task_id, 1, nonce, '{"status":"failed"}')
        with self.assertRaises(Rejected):
            self.ledger.publish_envelope(task_id, 1, "0" * 16, '{"status":"x"}')
        self.submit("update", task_id, None, state="needs-user", note="n")
        new_nonce = self.submit("attempt", task_id, None, reason="second").response["nonce"]
        with self.assertRaises(Rejected):
            self.ledger.publish_envelope(task_id, 1, nonce, '{"status":"stale"}')
        with self.assertRaises(Rejected):
            self.ledger.publish_envelope(task_id, 2, new_nonce, '{"status":"done"}', artifacts=[SHA])
        self.ledger.blob_commit(SHA, 10)
        self.assertTrue(self.ledger.publish_envelope(task_id, 2, new_nonce, '{"status":"done"}', artifacts=[SHA]).applied)

    def test_receive_binds_the_published_sha(self):
        task_id = tid(42)
        nonce = self.started(task_id)
        body = json.dumps({"status": "done", "criteria": []})
        self.ledger.publish_envelope(task_id, 1, nonce, body)
        with self.assertRaises(Rejected):
            self.submit("receive", task_id, None, sha256="0" * 64)
        sha = model.sha256_text(body)
        received = self.submit("receive", task_id, None, sha256=sha)
        task = self.ledger.task(task_id)
        self.assertEqual(task["envelope_sha256"], sha)
        self.assertEqual(task["envelope"], json.loads(body))
        self.assertEqual(task["envelope_receipt"], received.response["receipt"])

    def test_accepted_needs_the_latest_passing_check_after_the_receipt(self):
        task_id = tid(43)
        nonce = self.started(task_id, contract="envelope-v1")
        body = json.dumps({"status": "done", "criteria": [{"criterion": "c", "status": "pass"}]})
        self.ledger.publish_envelope(task_id, 1, nonce, body)
        self.submit("update", task_id, None, state="running", evidence=["e"], note="n")
        self.submit("update", task_id, None, state="reviewing", evidence=["e"], note="n")
        early = self.submit("check", task_id, None, sha256=SHA, exit_status=0, file="/x").response["check"]
        self.submit("receive", task_id, None, sha256=model.sha256_text(body))
        with self.assertRaises(Rejected) as caught:
            self.submit("accepted", task_id, None, check=early, evidence=["e"])
        self.assertEqual(caught.exception.reason, "record a check after receiving the current envelope")
        failing = self.submit("check", task_id, None, sha256=SHA, exit_status=1, file="/x").response["check"]
        with self.assertRaises(Rejected) as caught:
            self.submit("accepted", task_id, None, check=failing, evidence=["e"])
        self.assertIn("the latest recorded check failed", caught.exception.reason)
        passing = self.submit("check", task_id, None, sha256=SHA, exit_status=0, file="/x").response["check"]
        with self.assertRaises(Rejected):
            self.submit("accepted", task_id, None, check=failing, evidence=["e"])
        self.submit("accepted", task_id, None, check=passing, evidence=["e"])
        self.assertEqual(self.ledger.task(task_id)["state"], "accepted")

    def test_superseded_lease_is_rejected(self):
        task_id = tid(44)
        self.new(task_id)
        old = self.epoch
        self.epoch = self.ledger.claim_lease(OWNER, expected_epoch=old)
        with self.assertRaises(Conflict) as caught:
            self.submit("update", task_id, None, epoch=old, state="needs-user", note="n")
        self.assertEqual(caught.exception.reason, "lease_superseded")
        with self.assertRaises(Conflict):
            self.ledger.claim_lease(OWNER, expected_epoch=old)

    def test_lease_superseded_between_plan_and_commit_is_rejected(self):
        task_id = tid(45)
        self.new(task_id)

        def competitor():
            self.ledger.claim_lease(OWNER, expected_epoch=self.epoch)

        racer = self.make_ledger(RaceStore(self.store, competitor))
        with self.assertRaises(Conflict) as caught:
            racer.submit(self.cmd("update", task_id, None, state="needs-user", note="n"))
        self.assertEqual(caught.exception.reason, "lease_superseded")
        self.assertEqual(self.ledger.task(task_id)["state"], "queued")

    def test_handoff_target_lease_released_between_plan_and_commit_is_rejected(self):
        task_id = tid(49)
        self.new(task_id)
        self.ledger.claim_lease(REMOTE)

        def competitor():
            self.store.transact([Delete(model.lease_key(REMOTE), Present())])

        racer = self.make_ledger(RaceStore(self.store, competitor))
        with self.assertRaises(Rejected) as caught:
            racer.submit(self.cmd("handoff", task_id, None, to=REMOTE, evidence=["owner said"]))
        self.assertEqual(caught.exception.reason, "the target controller holds no lease")
        self.assertEqual(self.ledger.task(task_id)["owner"], OWNER)

    def test_only_the_owner_mutates(self):
        task_id = tid(46)
        self.new(task_id)
        epoch = self.ledger.claim_lease(OTHER)
        with self.assertRaises(Rejected) as caught:
            self.ledger.submit(self.cmd("update", task_id, None, actor=OTHER, epoch=epoch, state="cancelled", note="n"))
        self.assertEqual(caught.exception.reason, "mutation requires this task's verified controller owner")

    def test_worker_plans_write_only_worker_items(self):
        ctx = context(self.clock)
        for fact in (Fact(tid(1), 1, "n", "MSG", "k", "b"), Fact(tid(1), 1, "n", "CHK", "", "b", 1),
                     Fact(tid(1), 1, "n", "ENV", "", "b")):
            writes = [op for op in plan_fact(fact, ctx).ops if not isinstance(op, Check)]
            self.assertTrue(all(op.key[0].startswith(("W#", "FEED#")) for op in writes), fact.kind)

    def test_secret_shaped_values_are_refused_without_echo(self):
        task_id = tid(47)
        nonce = self.started(task_id)
        token = "ghp_" + "A" * 36
        with self.assertRaises(SecretDetected) as caught:
            self.ledger.post(Fact(task_id, 1, nonce, "MSG", "m", "leak " + token))
        self.assertNotIn(token, str(caught.exception))
        with self.assertRaises(SecretDetected):
            self.submit("update", task_id, None, state="needs-user", note="key AKIA" + "B" * 16)

    # ---------------------------------------------------------------------------------------------------
    # Read-after-write (design 7.1)

    def test_every_command_is_visible_to_the_next_read(self):
        task_id = tid(50)
        url = "https://github.com/shin1ohno/setup/pull/9"
        self.new(task_id)
        self.assertEqual([i["task"] for i in self.ledger.live(OWNER)], [task_id])
        reserved = self.submit("attempt", task_id, None, reason="go")
        self.assertEqual(len(self.ledger.task(task_id)["attempts"]), 1)
        self.submit("bind", task_id, None, pane="w8:p8")
        self.assertEqual(self.ledger.task(task_id)["attempts"][0]["pane"], "w8:p8")
        self.ledger.post(Fact(task_id, 1, reserved.response["nonce"], "MSG", "1-2-x.json", "{}"))
        self.assertEqual([m["sk"] for m in self.ledger.inbox(task_id, 1)], ["MSG#1-2-x.json"])
        self.ledger.inbox_ack(OWNER, self.epoch, task_id, 1, "1-2-x.json")
        self.assertEqual(self.ledger.inbox(task_id, 1), [])
        self.submit("pr", task_id, None, url=url)
        self.assertEqual(len(self.ledger.open_prs()), 1)
        self.submit("pr-closed", task_id, None, url=url, reason="red", head="d" * 40)
        self.assertEqual(self.ledger.open_prs(), [])
        self.submit("linear-attach", task_id, None, child="SH1-90", parent="SH1-91", note="n")
        self.assertEqual(self.store.get(*model.linear_child_key("SH1-90"))["task"], task_id)
        self.ledger.claim_lease(REMOTE)
        self.submit("handoff", task_id, None, to=REMOTE, evidence=["e"])
        self.assertEqual(self.ledger.live(OWNER), [])
        self.assertEqual([i["task"] for i in self.ledger.live(REMOTE)], [task_id])
        epoch = self.ledger.claim_lease(REMOTE, expected_epoch=1)
        self.ledger.submit(self.cmd("update", task_id, None, actor=REMOTE, epoch=epoch, state="cancelled", note="c"))
        self.assertTrue(self.ledger.live(REMOTE)[0]["report_pending"])
        self.ledger.submit(self.cmd("reported", task_id, None, actor=REMOTE, epoch=epoch, note="told"))
        self.assertEqual(self.ledger.live(REMOTE), [])
        month = self.ledger.task(task_id)["last_report"]["at"][:7]
        self.assertEqual([i["sk"] for i in self.ledger.done(month)], [task_id])
        self.ledger.journal("2026-12-09", "a line")
        self.assertEqual([i["text"] for i in self.ledger.journal_lines("2026-12-09")], ["a line\n"])

    # ---------------------------------------------------------------------------------------------------
    # Feed

    def test_feed_delivers_every_change_at_least_once_including_late_keys(self):
        task_id = tid(51)
        changes, cursor = self.ledger.changes()
        self.new(task_id)
        self.clock.now += 1
        self.submit("update", task_id, None, state="needs-user", note="n")
        changes, cursor = self.ledger.changes(cursor)
        self.assertEqual([c["kind"] for c in changes], ["created", "update"])
        late_ms = cursor["ms"] - 30 * 1000
        key = model.feed_key(late_ms, "late")
        self.store.put_if_absent({"pk": key[0], "sk": key[1], "kind": "late", "task": task_id})
        changes, cursor = self.ledger.changes(cursor)
        self.assertEqual([c["kind"] for c in changes], ["late"])
        changes, cursor = self.ledger.changes(cursor)
        self.assertEqual(changes, [])

    # ---------------------------------------------------------------------------------------------------
    # Limits

    def test_a_101_operation_writeset_is_refused_before_the_store(self):
        ops = [Put({"pk": "X", "sk": f"{n:03d}"}, Absent()) for n in range(101)]
        with self.assertRaises(TooLarge):
            self.store.transact(ops)
        self.assertEqual(self.store.query("X"), [])

    def test_an_item_over_400_kb_is_refused(self):
        with self.assertRaises(TooLarge):
            self.store.transact([Put({"pk": "X", "sk": "big", "body": "x" * (401 * 1024)}, Absent())])
        self.assertIsNone(self.store.get("X", "big"))

    def test_an_item_whose_ttl_passed_is_invisible_and_absent(self):
        past = int(self.clock.now) - 5
        self.store.transact([Put({"pk": "X", "sk": "old", "ttl": past}, Absent())])
        self.assertIsNone(self.store.get("X", "old"))
        self.assertEqual(self.store.query("X"), [])
        self.store.transact([Put({"pk": "X", "sk": "old", "ttl": past + 3600}, Absent())])
        self.assertEqual(self.store.get("X", "old")["ttl"], past + 3600)

    def test_conditions_are_all_or_nothing(self):
        self.store.transact([Put({"pk": "X", "sk": "a"}, Absent())])
        with self.assertRaises(Cancelled) as caught:
            self.store.transact([Put({"pk": "X", "sk": "b"}, Absent()), Put({"pk": "X", "sk": "a"}, Absent())])
        self.assertEqual(caught.exception.reasons, [None, "ConditionalCheckFailed"])
        self.assertIsNone(self.store.get("X", "b"))

    def test_condition_edge_cases_behave_the_same(self):
        self.store.transact([Put({"pk": "X", "sk": "c", "state": "a"}, Absent())])
        with self.assertRaises(Cancelled):
            self.store.transact([Check(("X", "c"), In("state", ()))])
        self.store.transact([Check(("X", "c"), All((Eq("state", "a"),)))])
        self.store.transact([Check(("X", "c"), All(()))])
        with self.assertRaises(Cancelled):
            self.store.transact([Check(("X", "c"), All((All((Eq("state", "b"),)),)))])

    def test_a_fact_or_envelope_without_the_attempt_nonce_is_rejected(self):
        # Design 6.2 "Worker facts" and "Envelope create-only": Check A#<n> All(Eq(nonce, n), Absent(ended)).
        task_id = tid(48)
        nonce = self.started(task_id)
        for missing in (None, ""):
            with self.assertRaises(Rejected):
                self.ledger.post(Fact(task_id, 1, missing, "MSG", "1-9-n.json", "{}"))
            with self.assertRaises(Rejected):
                self.ledger.put_state(Fact(task_id, 1, missing, "CHK", "", "v1", seq=1))
            with self.assertRaises(Rejected):
                self.ledger.publish_envelope(task_id, 1, missing, '{"status":"done"}')
        with self.assertRaises(Rejected):
            self.ledger.post(Fact(task_id, 1, "f" * 16, "MSG", "1-9-n.json", "{}"))
        with self.assertRaises(Rejected):
            self.ledger.publish_envelope(task_id, 1, "f" * 16, '{"status":"done"}')
        self.assertEqual(self.ledger.inbox(task_id, 1), [])
        self.assertIsNone(self.store.get(model.worker_pk(task_id, 1), "ENV"))
        self.assertIsNone(self.store.get(model.worker_pk(task_id, 1), "CHK"))
        self.assertTrue(self.ledger.post(Fact(task_id, 1, nonce, "MSG", "1-9-n.json", "{}")).applied)
        self.assertTrue(self.ledger.publish_envelope(task_id, 1, nonce, '{"status":"done"}').applied)

    def test_a_former_owner_cannot_ack_after_a_handoff_commits_before_its_ack(self):
        # Design 6.1 step 2 and 6.2 "Ownership": the owner read in inbox_ack must hold at commit.
        task_id = tid(53)
        nonce = self.started(task_id)
        self.ledger.post(Fact(task_id, 1, nonce, "MSG", "1-3-h.json", "{}"))
        self.ledger.claim_lease(REMOTE)

        def competitor():
            self.submit("handoff", task_id, None, to=REMOTE, evidence=["owner said"])

        racer = self.make_ledger(RaceStore(self.store, competitor))
        with self.assertRaises(Rejected) as caught:
            racer.inbox_ack(OWNER, self.epoch, task_id, 1, "1-3-h.json")
        self.assertEqual(caught.exception.reason, "mutation requires this task's verified controller owner")
        self.assertEqual(self.ledger.task(task_id)["owner"], REMOTE)
        self.assertEqual([m["sk"] for m in self.ledger.inbox(task_id, 1)], ["MSG#1-3-h.json"])
        remote_epoch = self.store.get(*model.lease_key(REMOTE))["epoch"]
        self.assertTrue(self.ledger.inbox_ack(REMOTE, remote_epoch, task_id, 1, "1-3-h.json").applied)
        self.assertEqual(self.ledger.inbox(task_id, 1), [])

    # ---------------------------------------------------------------------------------------------------
    # Faults

    def test_transient_faults_are_retried_at_most_three_times(self):
        task_id = tid(60)
        self.new(task_id)
        busy = [Unavailable("busy"), Unavailable("throttled"), Cancelled(["TransactionConflict"])]
        flaky = self.make_ledger(FaultyItemStore(self.store, busy))
        flaky.submit(self.cmd("update", task_id, None, state="needs-user", note="n"))
        self.assertEqual(self.ledger.task(task_id)["state"], "needs-user")
        stuck = self.make_ledger(FaultyItemStore(self.store, [Unavailable("busy")] * 4))
        with self.assertRaises(Unavailable):
            stuck.submit(self.cmd("update", task_id, None, state="cancelled", note="n"))
        self.assertEqual(self.ledger.task(task_id)["state"], "needs-user")

    def test_crash_between_transact_and_response_is_resolved_by_the_request_item(self):
        task_id = tid(61)
        self.new(task_id)
        crashing = self.make_ledger(FaultyItemStore(self.store, [("after", Unavailable("network"))]))
        result = crashing.submit(self.cmd("update", task_id, None, request="crash", state="needs-user", note="n"))
        self.assertTrue(result.replayed)
        self.assertEqual(result.seq, 2)
        self.assertEqual(len(self.store.query("T#" + task_id, prefix="EV#")), 2)


def _endpoint_reason():
    if not ENDPOINT:
        return "COS_LEDGER_DYNAMODB_ENDPOINT is not set"
    from urllib.parse import urlsplit
    parts = urlsplit(ENDPOINT)
    try:
        socket.create_connection((parts.hostname, parts.port or 80), timeout=2).close()
    except OSError as error:
        return f"DynamoDB Local at {ENDPOINT} is unreachable: {error}"
    return None


class SqliteConformance(ConformanceCases, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.real_connect = socket.socket.connect

        def refuse(*_args, **_kwargs):
            raise AssertionError("the SQLite backend must not use the network")

        socket.socket.connect = refuse

    @classmethod
    def tearDownClass(cls):
        socket.socket.connect = cls.real_connect

    def make_store(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        store = SqliteItemStore(Path(self.directory.name) / "ledger.sqlite3", clock=self.clock)
        self.addCleanup(store.close)
        return store


class WorkConfigSqliteConformance(SqliteConformance):
    """The suite on the store a work-boundary client config selects through ledger_store.open() (M4w)."""

    def make_store(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        base = Path(self.directory.name)
        root = base / "chief-of-staff"
        config = base / "config.json"
        config.write_text(json.dumps({"schema": 1, "boundary": "work", "backend": "sqlite",
                                      "path": str(base / "cos-ledger" / "ledger.sqlite3"), "ledger_root": str(root)}))
        SqliteItemStore(base / "cos-ledger" / "ledger.sqlite3").close()   # open() never creates it (SH1-678 N2)
        store = ledger_store.open(root, client_config=config)
        self.assertIsInstance(store, sqlite_store.SqliteStore)
        self.addCleanup(store.close)
        store.items.clock = self.clock   # the suite moves time through its own clock (ttl, feed windows)
        return store.items


REASON = _endpoint_reason()
if REASON:
    print(f"test_ledger_conformance: dynamodb-local fixture skipped: {REASON}", file=sys.stderr)


@unittest.skipIf(REASON, REASON or "")
class DynamoLocalConformance(ConformanceCases, unittest.TestCase):
    def make_store(self):
        store = DynamoItemStore("conformance-" + uuid.uuid4().hex[:12], endpoint=ENDPOINT, clock=self.clock)
        store.create_table()
        self.addCleanup(store.delete_table)
        return store


if __name__ == "__main__":
    unittest.main()
