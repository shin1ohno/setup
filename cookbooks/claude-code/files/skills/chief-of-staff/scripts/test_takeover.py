from test_quota import fixture_caller, legacy_new_args
"""Exercise takeover.py against a private ledger and a fake caller-context helper."""

import json
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import placement
import takeover
import tasks
import test_worker_placement


SCRIPTS = Path(__file__).parent
OLD = "/socket#w9:p1"
NEW = "/socket#w7:p1"
FAKE_CALLER = """import json, os, sys
if os.environ.get("FAKE_CALLER_FAIL"):
    sys.exit("caller probe failed")
print(os.environ["FAKE_CALLER"])
"""
INJECTOR = """import os, pathlib, sys, time
if sys.argv[1] == "handoff":
    counter = pathlib.Path(os.environ["INJECT_COUNTER"])
    count = int(counter.read_text()) + 1 if counter.exists() else 1
    counter.write_text(str(count))
    if count == int(os.environ["INJECT_AT"]):
        mode = os.environ["INJECT_MODE"]
        if mode == "refuse":
            sys.exit('{"error": "injected refusal"}')
        if mode == "sleep":
            time.sleep(8)
        if mode == "garbage":
            print("not json")
            sys.exit(0)
os.execv(sys.executable, [sys.executable, os.environ["REAL_TASKS"], *sys.argv[1:]])
"""


class HandoffSummaryTest(unittest.TestCase):
    def test_handoff_preserves_quota_and_policy_history_with_watches(self):
        episode = {'state': 'post_start_owner_pending', 'generation': 2,
                   'question': {'sha256': 'a'}, 'owner_grant': {'sha256': 'b'}}
        task = {'id': 'task', 'state': 'needs-user', 'attempts': [],
                'quota_episode': episode, 'policy_hold': {'generation': 3},
                'denied_operations': [{'operation_ref': 'op'}],
                'lineage': {'spent': 2}, 'workspace_receipt': {'sha256': 'c'}}
        result = takeover.summary(Path('/private'), task)
        for key in ('quota_episode', 'policy_hold', 'denied_operations', 'lineage', 'workspace_receipt'):
            self.assertEqual(result.get(key), task[key])
        self.assertNotIn('quota_selection', result)
        self.assertNotIn('origin', result)


class TakeoverTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        caller = Path(self.tmp.name) / "caller-context.py"
        caller.write_text(FAKE_CALLER, encoding="utf-8")
        self.state = Path(self.tmp.name) / "state"
        home = Path(self.tmp.name) / 'home'
        self.repo = home / 'ManagedProjects' / 'repo'
        self.repo.mkdir(parents=True)
        subprocess.run(['git', 'init', '-q', str(self.repo)], check=True)
        trust = '[projects.%s]\ntrust_level = "trusted"\n' % json.dumps(str(self.repo))
        for path in (home / '.codex/config.toml', home / '.agents/codex-homes/dev/config.toml'):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(trust)
        self.env = dict(os.environ, HOME=str(home), COS_STATE_DIR=str(self.state),
                        COS_CALLER_CONTEXT=str(caller),
                        FAKE_CALLER=json.dumps({"verified": True, "socket": "/socket",
                                                "pane_id": "w7:p1"}))
        self.open = self.new_task("Running work")
        self.ledger("attempt", self.open, "--profile", "dev", "--kind", "codex",
                    "--model", "default", "--reason", "Task fit")
        self.ledger("bind", self.open, "--pane", "w9:p2")
        self.ledger("update", self.open, "--state", "running", "--note", "Started",
                    "--evidence", "Worker observed working")
        self.waiting = self.new_task("Needs the owner")
        self.ledger("update", self.waiting, "--state", "needs-user", "--note", "Budget exhausted",
                    "--evidence", "Attempt limit reached")
        self.unreported = self.accepted_task("Accepted, not yet reported")
        self.reported = self.accepted_task("Accepted and reported")
        self.ledger("reported", self.reported, "--note", "Delivered")

    def ledger(self, *args, ok=True):
        if args[0] == "new":
            args += ("--contract", "legacy",
                     "--linear-waiver", "Owner waived Linear for synthetic fixture")
            args += tuple(legacy_new_args(self.state, args[args.index('--owner') + 1]))
        if args[0] == 'attempt' and '--route' not in args and args[args.index('--kind') + 1] == 'codex':
            args += ('--route', 'herdr1')
        # Reservation proves the old controller; takeover itself runs as the new one.
        env = dict(self.env, COS_CALLER_CONTEXT=fixture_caller(self.tmp.name, OLD)) if args[0] == 'attempt' else self.env
        result = subprocess.run([sys.executable, str(SCRIPTS / "tasks.py"), *args], env=env,
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0 if ok else 1, result.stderr)
        return json.loads(result.stdout if ok else result.stderr)

    def new_task(self, topic):
        return self.ledger("new", "--owner", OLD, "--topic", topic, "--cwd", str(self.repo),
                           "--scope", "Local edits only", "--acceptance", "Actual test passes")["task"]["id"]

    def accepted_task(self, topic):
        task = self.new_task(topic)
        self.ledger("attempt", task, "--profile", "dev", "--kind", "codex", "--model", "default",
                    "--reason", "Task fit")
        self.ledger("bind", task, "--pane", "w9:p3")
        for state in ("running", "reviewing", "accepted"):
            self.ledger("update", task, "--state", state, "--note", "Observed result",
                        "--evidence", "Actual test output")
        return task

    def takeover(self, *extra, ok=True, out=None):
        out = out or str(Path(self.tmp.name) / "out")
        result = subprocess.run([sys.executable, str(SCRIPTS / "takeover.py"), "--from", OLD,
                                 "--to", NEW, "--note", "Owner decision file decision.json",
                                 "--out", out, *extra],
                                env=self.env, text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0 if ok else 1, result.stderr)
        return json.loads(result.stdout if ok else result.stderr), Path(out)

    def owners(self):
        return {task: self.ledger("show", task)["task"]["owner"]
                for task in (self.open, self.waiting, self.unreported, self.reported)}

    def test_moves_only_unfinished_tasks_by_default(self):
        report, out = self.takeover()
        self.assertEqual((report["selected"], report["moved"]), (2, 2))
        self.assertEqual(report["states"], {"running": 1, "needs-user": 1})
        self.assertEqual(self.owners(), {self.open: NEW, self.waiting: NEW,
                                         self.unreported: OLD, self.reported: OLD})
        moved = json.loads(Path(report["moved_file"]).read_text())
        self.assertEqual(Path(report["moved_file"]).parent, out)
        running = next(item for item in moved if item["id"] == self.open)
        self.assertEqual((running["pane"], running["attempt"]), ("w9:p2", 1))
        self.assertEqual(running["envelope"], str(self.state.resolve() / self.open / "envelope-1.json"))
        receipts = json.loads(Path(report["receipts_file"]).read_text())
        self.assertEqual({item["id"] for item in receipts["moved"]}, {self.open, self.waiting})
        self.assertEqual((receipts["failure"], receipts["not_moved"]), (None, []))
        history = self.ledger("show", self.open)["task"]["history"][-1]
        self.assertEqual(history["handoff"], {"from": OLD, "to": NEW})
        self.assertIn("decision.json", history["note"])

    def test_report_pending_results_move_only_when_asked(self):
        report, _ = self.takeover("--include-report-pending")
        self.assertEqual(report["moved"], 3)
        self.assertEqual(self.owners()[self.unreported], NEW)
        self.assertEqual(self.owners()[self.reported], OLD)

    def test_dry_run_changes_nothing(self):
        before = self.owners()
        report, out = self.takeover("--dry-run")
        self.assertEqual((report["selected"], report["moved"]), (2, 0))
        self.assertEqual(self.owners(), before)
        self.assertTrue(Path(report["moved_file"]).name.startswith("moved-dry-run-"))
        self.assertIsNone(report["receipts_file"])
        self.assertEqual(list(out.glob("receipts-*.json")), [])

    def test_old_owner_cannot_mutate_after_takeover(self):
        self.takeover()
        refused = "mutation requires this task's verified controller owner"
        stale = self.ledger("update", self.open, "--owner", OLD, "--state", "reviewing",
                            "--note", "Stale controller", "--evidence", "Stale", ok=False)
        self.assertEqual(stale["error"], refused)
        back = self.ledger("handoff", self.open, "--owner", OLD, "--to", OLD,
                           "--note", "Stale controller", ok=False)
        self.assertEqual(back["error"], refused)
        self.ledger("update", self.open, "--owner", NEW, "--state", "reviewing",
                    "--note", "Envelope ready", "--evidence", "Worker wrote its envelope")

    def test_wrong_or_unverified_caller_moves_nothing(self):
        before = self.owners()
        self.env["FAKE_CALLER"] = json.dumps({"verified": True, "socket": "/socket", "pane_id": "w5:p1"})
        error, _ = self.takeover(ok=False)
        self.assertIn("is not --to", error["error"])
        self.env["FAKE_CALLER"] = json.dumps({"verified": False, "socket": "/socket", "pane_id": "w7:p1"})
        self.takeover(ok=False)
        self.env["FAKE_CALLER_FAIL"] = "1"
        self.takeover(ok=False)
        self.assertEqual(self.owners(), before)

    def test_hc_owner_from_caller_context(self):
        hc_owner = "hc:default#t7"
        # The hc helper answers with owner and terminal_id, without socket or pane_id.
        self.env["FAKE_CALLER"] = json.dumps({"verified": True, "owner": hc_owner,
                                              "terminal_id": "t7", "server": "default"})
        result = self.run_takeover("--from", OLD, "--to", hc_owner, "--note", "Owner decision",
                                   "--out", str(Path(self.tmp.name) / "hc"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["moved"], 2)
        self.assertEqual(self.owners()[self.open], hc_owner)
        self.assertEqual(self.owners()[self.waiting], hc_owner)
        wrong = self.run_takeover("--from", hc_owner, "--to", "hc:default#t9", "--note", "Owner decision")
        self.assertEqual(wrong.returncode, 1)
        self.assertIn("is not --to", json.loads(wrong.stderr)["error"])

    def run_takeover(self, *args):
        return subprocess.run([sys.executable, str(SCRIPTS / "takeover.py"), *args],
                              env=self.env, text=True, capture_output=True, timeout=60)

    def test_same_owner_only_as_dry_run(self):
        self.env["FAKE_CALLER"] = json.dumps({"verified": True, "owner": OLD})
        same = ("--from", OLD, "--to", OLD, "--note", "Inventory",
                "--out", str(Path(self.tmp.name) / "same"))
        self.assertEqual(self.run_takeover(*same).returncode, 1)
        dry = self.run_takeover(*same, "--dry-run")
        self.assertEqual(dry.returncode, 0, dry.stderr)
        self.assertEqual(json.loads(dry.stdout)["selected"], 2)

    def injected(self, mode):
        """Copy takeover.py beside a tasks.py wrapper that breaks the second handoff."""
        directory = Path(self.tmp.name) / f"inject-{mode}"
        directory.mkdir()
        (directory / "takeover.py").write_text((SCRIPTS / "takeover.py").read_text())
        (directory / "ledger_store.py").write_text((SCRIPTS / "ledger_store.py").read_text())
        (directory / "tasks.py").write_text(INJECTOR)
        self.env.update(REAL_TASKS=str(SCRIPTS / "tasks.py"), INJECT_MODE=mode, INJECT_AT="2",
                        INJECT_COUNTER=str(directory / "count"))
        return directory / "takeover.py"

    def check_partial(self, mode):
        script = self.injected(mode)
        out = Path(self.tmp.name) / f"out-{mode}"
        args = ("--from", OLD, "--to", NEW, "--note", "Owner decision", "--out", str(out),
                "--include-report-pending", "--timeout", "3")
        failed = subprocess.run([sys.executable, str(script), *args], env=self.env, text=True,
                                capture_output=True, timeout=60)
        self.assertEqual(failed.returncode, 1, failed.stderr)
        report = json.loads(json.loads(failed.stderr)["error"])
        order = [item["id"] for item in json.loads(Path(report["moved_file"]).read_text())]
        receipts = json.loads(Path(report["receipts_file"]).read_text())
        self.assertEqual([item["id"] for item in receipts["moved"]], order[:1])
        self.assertEqual(receipts["failure"]["id"], order[1])
        self.assertEqual(receipts["not_moved"], order[1:])
        owners = {task: self.ledger("show", task)["task"]["owner"] for task in order}
        self.assertEqual(owners, {order[0]: NEW, order[1]: OLD, order[2]: OLD})
        return out, receipts

    def test_refusal_mid_run_keeps_receipts_and_stops(self):
        self.check_partial("refuse")

    def test_timeout_mid_run_keeps_receipts_and_stops(self):
        _, receipts = self.check_partial("sleep")
        self.assertIn("timed out", receipts["failure"]["error"])

    def test_unreadable_answer_mid_run_keeps_receipts_and_stops(self):
        _, receipts = self.check_partial("garbage")
        self.assertIn("no JSON", receipts["failure"]["error"])

    def test_rerun_after_failure_moves_the_rest_and_keeps_old_files(self):
        out, first = self.check_partial("refuse")
        before = {path.name: path.read_text() for path in out.glob("receipts-*.json")}
        self.env["INJECT_AT"] = "0"
        rerun = subprocess.run([sys.executable, str(SCRIPTS / "takeover.py"), "--from", OLD, "--to", NEW,
                                "--note", "Owner decision", "--out", str(out),
                                "--include-report-pending"],
                               env=self.env, text=True, capture_output=True, timeout=60)
        self.assertEqual(rerun.returncode, 0, rerun.stderr)
        self.assertEqual(json.loads(rerun.stdout)["moved"], 2)
        after = {path.name: path.read_text() for path in out.glob("receipts-*.json")}
        self.assertEqual(len(after), 2)
        for name, text in before.items():
            self.assertEqual(after[name], text)
        self.assertEqual(self.owners()[self.unreported], NEW)
        self.assertIn(first["failure"]["id"], first["not_moved"])

    def test_blank_note_is_rejected(self):
        result = self.run_takeover("--from", OLD, "--to", NEW, "--note", "  ")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.owners()[self.open], OLD)

    def test_handoff_preserves_creator_receipts_and_lists_each_inherited_watch(self):
        import placement
        path = self.state/self.open/'task.json'
        task = json.loads(path.read_text())
        target = dict(route='herdr1', session='fixture', socket_or_core='/socket', machine_id=None)
        key = placement.group_key(OLD, target)
        members=[]
        for role, pane, allocation in [('worker','w9:p2','1'*32),('helper','w9:p4','2'*32)]:
            raw = self.state/self.open/'placement-1'/(allocation+'.json')
            raw.parent.mkdir(exist_ok=True)
            raw.write_text(json.dumps(dict(result=dict(tab=dict(tab_id='w9:t2'),
                root_pane=dict(pane_id=pane,workspace_id='w9',terminal_id='term-'+role)))))
            member = dict(role=role, task_id=self.open, attempt=1, group_key=key, generation=1,
                allocation_id=allocation, creator_owner=OLD, target=target, pane=pane,
                workspace_id='w9', tab_id='w9:t2', terminal_id='term-'+role,
                creation_receipt=str(raw), creation_sha256=hashlib.sha256(raw.read_bytes()).hexdigest())
            members.append(member)
        task['attempts'][0]['placement']=members[0]
        task['attempts'][0]['helpers']=[dict(pane='w9:p4',terminal_id='term-helper',kind='codex',
            agent='fixture-helper',placement=members[1])]
        path.write_text(json.dumps(task))
        placement.write_json(self.state/'worker-spaces.json',dict(version=1,groups={key:dict(
            key=key, creator_owner=OLD,supervisor_owner=OLD,target=target,generation=1,members=members)}))
        before={str(p):p.read_bytes() for p in self.state.glob('*/placement-1/*.json')}
        registry_before=(self.state/'worker-spaces.json').read_bytes()
        report,_=self.takeover('--dry-run')
        self.assertEqual((self.state/'worker-spaces.json').read_bytes(),registry_before)
        watches=[w for w in report['watches_to_arm'] if w['task_id']==self.open]
        self.assertEqual({w['pane'] for w in watches},{'w9:p2','w9:p4'})
        self.assertTrue(all(not w['armed'] and w['requires_identity_inventory'] for w in watches))
        self.assertTrue(all(w['creator_owner']==OLD and w['target']==target for w in watches))
        report,_=self.takeover()
        after=self.ledger('show',self.open)['task']
        self.assertEqual(after['attempts'],task['attempts'])
        group=placement.read_registry(self.state)['groups'][key]
        self.assertEqual(group['creator_owner'],OLD)
        self.assertEqual(group['supervisor_owner'],NEW)
        self.assertTrue(all(m['creator_owner']==OLD and m['supervisor_owner']==NEW for m in group['members']))
        self.assertEqual({str(p):p.read_bytes() for p in self.state.glob('*/placement-1/*.json')},before)
        moved=json.loads(Path(report['receipts_file']).read_text())['moved']
        own=next(item for item in moved if item['id']==self.open)
        self.assertEqual(own['placement'],members[0])
        self.assertEqual(len(own['watches']),2)


class HandedOffAgyObserveTest(unittest.TestCase):
    """Take over a started agy worker in the fake native world, then observe it as the new owner."""

    def started(self, route):
        # Composition, not inheritance: PlacementTest's own tests must not run again here.
        fixture = test_worker_placement.PlacementTest()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        if route == 'hc':
            world, task, _, _, transcript, _ = fixture._hc_agy_started(prompt='fixture prompt')
            world.terminals['t2'] = world.terminal('t2', {}, status={'state': 'working'})
            owner, proof = 'hc:fixture#t2', dict(terminal_id='t2')
        else:
            world, task, _, _ = fixture.agy_started()
            created = tasks.read_task(fixture.root, task)['attempts'][-1]['created_at']
            session = '63203c83-4313-414d-a39a-981ab955448c'
            native = fixture.home / '.gemini/antigravity-cli'
            transcript = native / 'brain' / session / '.system_generated/logs/transcript.jsonl'
            transcript.parent.mkdir(parents=True)
            transcript.write_text(''.join(json.dumps(row) + '\n' for row in (
                {'source': 'USER_EXPLICIT', 'type': 'USER_INPUT', 'status': 'DONE', 'created_at': created,
                 'content': '<USER_REQUEST>\nfixture prompt\n</USER_REQUEST>'},
                {'source': 'MODEL', 'type': 'PLANNER_RESPONSE', 'status': 'DONE',
                 'created_at': '2099-01-01T00:00:00Z', 'model': 'gemini-4-hydrogen-medium'})))
            (native / 'cache').mkdir()
            (native / 'cache/conversation_metadata.json').write_text(json.dumps({'conversations': {
                session: {'summary': {'ID': session, 'WorkspaceURIs': None}}}}))
            # The controller pane stays first and the worker pane last, as the fixture expects.
            world.panes.insert(1, dict(world.panes[0], pane_id='w1:p2', terminal_id='successor'))
            world.geometry['w1:p2'] = (0, 0, 120, 40, False)
            owner, proof = '/fixture/socket#w1:p2', dict(pane_id='w1:p2', terminal_id='successor')
        return fixture, world, task, transcript, owner, proof

    def run_tasks(self, fixture, *argv):
        return tasks.run(tasks.parser().parse_args([str(arg) for arg in argv]), fixture.root)

    def take_over(self, fixture, world, owner, proof):
        source = fixture.owner
        args = takeover.parse(['--from', source, '--to', owner, '--note', 'Owner decision',
                               '--out', str(fixture.root / 'takeover')])
        with patch.object(takeover, 'caller_owner', return_value=owner), \
             patch.object(takeover, 'state_root', return_value=fixture.root), \
             patch.object(takeover, 'ledger', lambda timeout, *argv: self.run_tasks(fixture, *argv)):
            self.assertEqual(takeover.takeover(args)['moved'], 1)
        world.proof.update(proof, owner=owner)

    def handed_off(self, route):
        fixture, world, task, transcript, owner, proof = self.started(route)
        self.take_over(fixture, world, owner, proof)
        return fixture, world, task, transcript, owner

    def observe(self, fixture, task, owner, transcript):
        return self.run_tasks(fixture, 'observe', task, '--owner', owner, '--transcript', transcript,
                              '--launch-prompt', 'fixture prompt')

    def test_new_owner_observes_the_started_worker(self):
        for route in ('hc', 'herdr1'):
            with self.subTest(route=route):
                fixture, _, task, transcript, owner = self.handed_off(route)
                before = tasks.read_task(fixture.root, task)
                attempt = before['attempts'][-1]
                self.assertNotEqual(placement.owner_epoch(before), attempt['owner_epoch'])
                self.assertEqual(attempt['default_launch_plan']['owner_epoch'], attempt['owner_epoch'])
                self.assertNotIn('quota_selection', before)
                try:
                    result = self.observe(fixture, task, owner, transcript)
                except ValueError as error:
                    self.fail('handed-off agy observation was refused: ' + str(error))
                self.assertEqual(result['observed'], {'model': 'gemini-4-hydrogen-medium', 'effort': 'medium'})
                after = tasks.read_task(fixture.root, task)['attempts'][-1]
                self.assertEqual(after['observed_model'], 'gemini-4-hydrogen-medium')
                for key in ('owner_epoch', 'creator_owner', 'default_launch_plan'):
                    self.assertEqual(after[key], attempt[key])

    def test_second_handoff_still_proves_the_creator_epoch(self):
        fixture, world, task, transcript, owner = self.handed_off('hc')
        creator, fixture.owner = fixture.owner, owner
        # Returning to the creator is a new epoch, so the frozen one is still historical.
        self.take_over(fixture, world, creator, dict(terminal_id='t1'))
        saved = tasks.read_task(fixture.root, task)
        self.assertEqual(saved['owner'], saved['attempts'][-1]['creator_owner'])
        self.assertNotEqual(placement.owner_epoch(saved), saved['attempts'][-1]['owner_epoch'])
        try:
            self.assertIn('observed', self.observe(fixture, task, creator, transcript))
        except ValueError as error:
            self.fail('agy observation after a returned handoff was refused: ' + str(error))

    def test_handoff_does_not_relax_frozen_plan_or_creator(self):
        forged = 'f' * 64
        def forge_both(attempt, _):
            attempt['owner_epoch'] = attempt['default_launch_plan']['owner_epoch'] = forged
        cases = {
            'plan epoch': (lambda a, _: a['default_launch_plan'].update(owner_epoch=forged), 'frozen plan differs'),
            'plan rewritten to the new epoch': (
                lambda a, epoch: a['default_launch_plan'].update(owner_epoch=epoch), 'frozen plan differs'),
            'plan model': (lambda a, _: a['default_launch_plan'].update(model='gemini-4-hydrogen-high'),
                           'frozen plan differs'),
            'plan executable': (lambda a, _: a['default_launch_plan'].update(native_executable='/bin/false'),
                                'catalog or native executable changed'),
            'creator owner': (lambda a, _: a.update(creator_owner='/foreign#w1:p1'), 'not in the task handoff chain'),
        }
        # hc also binds attempt.owner_epoch in its intent receipt, so herdr1 isolates the chain check.
        cases['attempt and plan epoch'] = (forge_both, 'not in the task handoff chain')
        fixture, _, task, transcript, owner = self.handed_off('herdr1')
        pristine = json.dumps(tasks.read_task(fixture.root, task))
        for name, (change, reason) in cases.items():
            saved = json.loads(pristine)
            change(saved['attempts'][-1], placement.owner_epoch(saved))
            tasks.save_task(fixture.root, saved)
            with self.subTest(case=name), self.assertRaisesRegex(ValueError, reason):
                self.observe(fixture, task, owner, transcript)
            self.assertIsNone(tasks.read_task(fixture.root, task)['attempts'][-1]['observed_model'])

    def test_launch_and_dispatch_still_require_the_current_epoch(self):
        fixture, _, task, _, owner = self.handed_off('herdr1')
        saved = tasks.read_task(fixture.root, task)
        attempt = saved['attempts'][-1]
        # Handoff dropped the selection, so launch-command stops before it reaches the frozen plan.
        with self.assertRaisesRegex(ValueError, 'registered selection source is missing or foreign'):
            self.run_tasks(fixture, 'launch-command', task, '--owner', owner, '--prompt', 'fixture prompt')
        args = type('Args', (), {'hc_session': None, 'kind': None,
                                 'launch_file': attempt['placement']['launch_binding']['path']})()
        with self.assertRaisesRegex(ValueError, 'frozen plan differs'):
            placement.launch_recipe(fixture.root, saved, attempt, args)
        with self.assertRaisesRegex(ValueError, 'frozen plan differs'):
            placement.recheck_dispatch(fixture.root, saved, attempt, args)

    def test_handed_off_start_does_not_authorize_a_new_selection(self):
        fixture, world, task, _, owner, proof = self.started('herdr1')
        def execution():
            return tasks.lineage_zero_execution(fixture.root, tasks.read_task(fixture.root, task),
                                                allow_started_attempt=1)
        self.assertTrue(execution().get('authorized_only'))
        self.take_over(fixture, world, owner, proof)
        saved = tasks.read_task(fixture.root, task)
        self.assertTrue(placement.verify_started_attempt(fixture.root, saved, saved['attempts'][-1]))
        self.assertFalse(execution().get('authorized_only'))

    def test_missing_selection_without_handoff_is_still_refused(self):
        for route, reason in (('hc', 'hc native executable identity changed'),
                              ('herdr1', 'native foreground executable differs')):
            fixture, _, task, transcript, _, _ = self.started(route)
            saved = tasks.read_task(fixture.root, task)
            saved.pop('quota_selection')
            tasks.save_task(fixture.root, saved)
            with self.subTest(route=route), self.assertRaisesRegex(ValueError, reason):
                self.observe(fixture, task, fixture.owner, transcript)


if __name__ == "__main__":
    unittest.main()
