"""Agy dispatch contract regressions; S4 extends actual allocator adapters."""
import unittest
import tempfile
import hashlib
import json
import os
import sys
import subprocess
from types import SimpleNamespace
from unittest.mock import patch
from pathlib import Path
import agy
import placement
import tasks


class AgyDispatchTest(unittest.TestCase):
    def test_eval_builder_uses_explicit_legacy_contract_without_live_starts(self):
        skill = Path(__file__).resolve().parent.parent
        builder = skill / 'evals' / 'build-fixtures.sh'
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home, temp, stub, output = [root / name for name in ('home', 'tmp', 'stub', 'output')]
            for path in (home, temp, stub):
                path.mkdir(mode=0o700)
            ruby = subprocess.check_output(['ruby', '-e', 'print RbConfig.ruby'], text=True)
            (stub / 'ruby').symlink_to(ruby)
            (stub / 'python3').symlink_to(Path(sys.executable).resolve())
            calls = root / 'forbidden-calls'
            for name in ('agy', 'codex', 'claude', 'herdr', 'hc', 'gh', 'curl', 'wget'):
                script = stub / name
                script.write_text('#!/bin/sh\nprintf "%s\\n" "$0" >> "$FORBIDDEN_CALLS"\nexit 99\n')
                script.chmod(0o700)
            env = dict(os.environ, HOME=str(home), TMPDIR=str(temp), PYTHONDONTWRITEBYTECODE='1',
                       FORBIDDEN_CALLS=str(calls), PATH=str(stub) + os.pathsep + '/usr/bin:/bin')
            result = subprocess.run(['bash', str(builder), '--output-root', str(output)], env=env,
                                    capture_output=True, text=True, timeout=90)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(calls.exists())
            task_files = list(output.glob('*/files/state/*/task.json'))
            self.assertEqual(len(task_files), 10)
            cases = {path.parents[3].name for path in task_files}
            self.assertEqual(len(cases), 8)
            harnesses = set()
            for path in task_files:
                task = json.loads(path.read_text())
                self.assertEqual(task['quota_policy'], 'legacy')
                self.assertEqual(task['workspace_mode'], 'no_repository')
                self.assertTrue(task['origin']['receipt_sha256'])
                attempt = task['attempts'][0]
                harnesses.add(attempt['kind'])
                self.assertEqual(attempt['execution_context']['source'], 'synthetic historical fixture')
                self.assertEqual(len(attempt['nonce']), 16)
                self.assertNotIn('native_start', attempt)
            self.assertEqual(harnesses, {'claude', 'codex'})
            missing = subprocess.run(['bash', str(builder)], env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(missing.returncode, 2)
            escape = root / 'escape'
            escape.mkdir(mode=0o700)
            other = root / 'other'
            other.mkdir(mode=0o700)
            (escape / 'blocked-on-dialog').symlink_to(other, target_is_directory=True)
            escaped = subprocess.run(['bash', str(builder), '--output-root', str(escape), 'blocked-on-dialog'],
                                     env=env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(escaped.returncode, 0)
            self.assertIn('symlink', escaped.stderr)
            self.assertEqual(list(other.iterdir()), [])
            self.assertFalse(calls.exists())

    def test_unused_shell_binds_live_pid_start_and_sole_foreground(self):
        shell = subprocess.Popen(['/bin/sh', '-c', 'read value'], stdin=subprocess.PIPE,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(shell.stdin.close)
        self.addCleanup(shell.wait)
        self.addCleanup(shell.terminate)
        info = {'shell_pid': shell.pid, 'foreground_processes': [
            {'pid': shell.pid, 'argv': ['/bin/sh', '-c', 'read value']}]}
        proof = placement.attest_unused_shell(info)
        self.assertEqual(proof['pid'], shell.pid)
        self.assertTrue(proof['start_identity'])
        member = {'native_pane': 'w2:p2', 'terminal_id': 'terminal-2', 'allocation_id': 'allocation-2'}
        class Backend:
            def __init__(self):
                self.calls = 0
                self.changed = False
            def call(self, *args):
                self.calls += 1
                self_args = ('pane', 'process-info', '--pane', member['native_pane'])
                if args != self_args:
                    raise AssertionError(args)
                value = dict(info)
                if self.changed and self.calls == 2:
                    value['shell_pid'] = shell.pid + 1
                return {'result': {'process_info': value}}
        backend = Backend()
        saved = placement.capture_unused_shell(backend, member)
        self.assertEqual(saved['allocation_id'], member['allocation_id'])
        self.assertEqual(saved['start_identity'], proof['start_identity'])
        backend = Backend()
        backend.changed = True
        with self.assertRaisesRegex(ValueError, 'changed during'):
            placement.capture_unused_shell(backend, member)
        with self.assertRaisesRegex(ValueError, 'sole foreground'):
            placement.attest_unused_shell({**info, 'foreground_processes': info['foreground_processes'] * 2})
        with self.assertRaisesRegex(ValueError, 'executable differs'):
            placement.attest_unused_shell({**info, 'foreground_processes': [
                {'pid': shell.pid, 'argv': ['/bin/bash']}]})

    def test_live_process_proof_brackets_exact_native_argv(self):
        executable = str(Path(sys.executable).resolve(strict=True))
        digest = agy.executable_digest(executable)
        argv = [item.decode() for item in Path('/proc/self/cmdline').read_bytes().split(b'\0') if item]
        native = {'pid': os.getpid(), 'argv': argv}
        proof = placement.attest_live_process(executable, digest, argv, lambda: dict(native))
        self.assertEqual(proof['pid'], os.getpid())
        self.assertTrue(proof['start_identity'])
        self.assertEqual(proof['process_group'], os.getpgrp())
        self.assertEqual(proof['session'], os.getsid(0))
        with self.assertRaisesRegex(ValueError, 'argv differs'):
            placement.attest_live_process(executable, digest, argv + ['--extra'], lambda: dict(native))
        with self.assertRaisesRegex(ValueError, 'executable differs'):
            placement.attest_live_process(executable, digest, ['/bin/sh', *argv[1:]], lambda: dict(native))
        snapshots = iter([dict(native), {**native, 'pid': native['pid'] + 1}])
        with self.assertRaisesRegex(ValueError, 'changed during'):
            placement.attest_live_process(executable, digest, argv, lambda: next(snapshots))
        with self.assertRaisesRegex(ValueError, 'digest changed'):
            placement.attest_live_process(executable, '0' * 64, argv, lambda: dict(native))
        with tempfile.TemporaryDirectory() as temporary:
            launcher = Path(temporary) / 'codex'
            launcher.write_text('# inert launcher fixture\n')
            launcher.chmod(0o700)
            expected = ['codex', *argv[1:]]
            with patch.dict(os.environ, {'PATH': temporary + os.pathsep + os.environ['PATH']}):
                with self.assertRaisesRegex(ValueError, 'executable differs'):
                    placement.attest_live_process(executable, digest, expected, lambda: dict(native))
                self.assertEqual(placement.attest_live_process(executable, digest, expected, lambda: dict(native),
                                                               launcher=str(launcher))['pid'], os.getpid())
                with self.assertRaisesRegex(ValueError, 'executable differs'):
                    placement.attest_live_process(executable, digest, expected, lambda: dict(native),
                                                  launcher='/foreign/codex')
                (Path(temporary) / 'claude').symlink_to(launcher)
                with self.assertRaisesRegex(ValueError, 'executable differs'):
                    placement.attest_live_process(executable, digest, ['claude', *argv[1:]],
                                                  lambda: dict(native), launcher=str(launcher))

    def test_parser_accepts_herdr1_and_default_plan_fields(self):
        args = tasks.parser().parse_args(['attempt', '0011223344556677', '--owner', 'controller',
                                          '--kind', 'agy', '--model', 'gemini-4-hydrogen-medium',
                                          '--effort', 'medium', '--reason', 'test', '--route', 'herdr1',
                                          '--profile', 'dev', '--default-plan', '/tmp/plan'])
        self.assertEqual((args.kind, args.route, args.default_plan), ('agy', 'herdr1', '/tmp/plan'))
        for command, suffix in [('helper-open', ['--herdr-session', 'fixture']),
                                ('helper-delegate', ['--herdr-session', 'fixture', '--attempt', '1', '--nonce', 'x']),
                                ('helper', ['--pane', 'p1', '--terminal-id', 't1'])]:
            helper = tasks.parser().parse_args([command, '0011223344556677', '--owner', 'controller',
                                                '--kind', 'agy', *suffix])
            self.assertEqual(helper.kind, 'agy')

    def test_launch_freezes_original_and_turn_prompt(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            task = {'id': '0011223344556677', 'owner': 'controller', 'state': 'starting',
                    'contract': 'envelope-v1', 'quota_policy': 'auto-v1', 'cwd': directory,
                    'origin': {'receipt_sha256': 'a' * 64},
                    'attempts': [{'number': 1, 'nonce': '1234567890abcdef', 'agent': 'worker', 'kind': 'agy', 'route': 'herdr1', 'model': 'gemini-4-hydrogen-medium',
                                  'effort': 'medium', 'profile': 'dev', 'execution_context': {'execution_cwd': directory}}]}
            task_dir = root / task['id']
            task_dir.mkdir()
            executable = task_dir / 'native-agy'
            executable.write_bytes(b'inert native fixture')
            executable.chmod(0o700)
            native_hash = hashlib.sha256(executable.read_bytes()).hexdigest()
            catalog = task_dir / 'catalog.json'
            catalog.write_text(json.dumps({'schema': 'agy-catalog-v1', 'executable': str(executable),
                                           'executable_sha256': native_hash, 'models': [
                                               {'id': 'gemini-4-hydrogen-medium', 'label': 'Gemini 4 Hydrogen (Medium)'}]}))
            attempt = task['attempts'][0]
            attempt['default_launch_plan'] = {'harness': 'agy', 'route': 'herdr1', 'cwd': directory,
                'profile': 'dev', 'model': attempt['model'], 'effort': 'medium', 'reason': 'fixture',
                'task_id': task['id'], 'owner_epoch': placement.owner_epoch(task),
                'origin_receipt_sha256': 'a' * 64, 'profile_isolated': False,
                'launch_ready': False, 'native_route_supported': True, 'profile_file': None,
                'instruction_bytes': None, 'instruction_sha256': None,
                'argv': ['agy', '--model', attempt['model'], '--effort', 'medium'],
                'env_set': {'AGY_CLI_DISABLE_AUTO_UPDATE': 'true'},
                'env_unset': ['CLAUDE_CODE_EFFORT_LEVEL'], 'catalog_path': str(catalog),
                'catalog_sha256': hashlib.sha256(catalog.read_bytes()).hexdigest(),
                'native_executable': str(executable), 'native_executable_sha256': native_hash}
            plan_file = task_dir / 'plan.json'
            plan_file.write_text(json.dumps(attempt['default_launch_plan']))
            reservation = SimpleNamespace(plan=None, default_plan=str(plan_file), reuse_agent=False,
                                          route='herdr1', profile='dev', model=attempt['model'], effort='medium')
            frozen_path, frozen_plan = tasks.freeze_agy_plan(root, task, reservation, None)
            self.assertEqual(frozen_plan, attempt['default_launch_plan'])
            plan_file.write_text('{"harness":"foreign"}')
            reservation.reuse_agent = True
            try:
                reused = tasks.freeze_agy_plan(root, task, reservation,
                    {'default_plan': frozen_path, 'default_launch_plan': frozen_plan})[1]
            except ValueError as error:
                self.fail('reuse did not retain the frozen snapshot: ' + str(error))
            self.assertEqual(reused, frozen_plan)
            reservation.default_plan = str(task_dir / 'other.json')
            with self.assertRaisesRegex(ValueError, 'cannot change'):
                tasks.freeze_agy_plan(root, task, reservation,
                    {'default_plan': frozen_path, 'default_launch_plan': frozen_plan})
            tasks.save_task(root, task)
            unchecked = tasks.parser().parse_args(['launch-command', task['id'], '--owner', 'controller',
                                                   '--prompt', 'hello'])
            with self.assertRaisesRegex(ValueError, 'registered selection source is missing or foreign'):
                tasks.run(unchecked, root)
            self.assertNotIn('turn_launch_request', tasks.read_task(root, task['id'])['attempts'][0])
            with patch.object(placement, 'verify_auto_dispatch', return_value=True, create=True):
                self.assertTrue(placement.recheck_dispatch(root, task, attempt, SimpleNamespace(kind=None)))
                executable.write_bytes(b'replaced native fixture')
                with self.assertRaisesRegex(ValueError, 'executable digest changed'):
                    placement.recheck_dispatch(root, task, attempt, SimpleNamespace(kind=None))
                executable.write_bytes(b'inert native fixture')
            def call(prompt):
                with patch.object(placement, 'verify_auto_dispatch', return_value=True, create=True):
                    return tasks.run(tasks.parser().parse_args(['launch-command', task['id'], '--owner',
                                                                 'controller', '--prompt', prompt]), root)
            launch = call('hello')
            self.assertEqual(launch['argv'][-2:], ['--prompt-interactive', 'hello'])
            launch_file = task_dir / 'launch.json'
            launch_file.write_text(json.dumps(launch))
            launch_args = SimpleNamespace(hc_session=None, launch_file=str(launch_file))
            current = tasks.read_task(root, task['id'])
            self.assertEqual(placement.launch_recipe(root, current, current['attempts'][0], launch_args)['argv'], launch['argv'])
            changed = dict(launch, argv=launch['argv'] + ['--print'])
            launch_file.write_text(json.dumps(changed))
            with self.assertRaisesRegex(ValueError, 'differs from frozen'):
                placement.launch_recipe(root, current, current['attempts'][0], launch_args)
            changed = dict(launch, env_set={})
            launch_file.write_text(json.dumps(changed))
            with self.assertRaisesRegex(ValueError, 'differs from frozen'):
                placement.launch_recipe(root, current, current['attempts'][0], launch_args)
            changed = dict(launch, env_unset=[])
            launch_file.write_text(json.dumps(changed))
            with self.assertRaisesRegex(ValueError, 'differs from frozen'):
                placement.launch_recipe(root, current, current['attempts'][0], launch_args)
            with self.assertRaisesRegex(ValueError, 'requires its task-contained launch file'):
                placement.launch_recipe(root, current, current['attempts'][0], SimpleNamespace(hc_session=None, launch_file=None))
            executable.write_bytes(b'replaced native fixture')
            with self.assertRaisesRegex(ValueError, 'executable digest changed'):
                call('hello')
            executable.write_bytes(b'inert native fixture')
            altered = tasks.read_task(root, task['id'])
            altered['attempts'][0]['default_launch_plan']['task_id'] = 'ffffffffffffffff'
            tasks.save_task(root, altered)
            with self.assertRaisesRegex(ValueError, 'differs from task'):
                call('hello')
            altered['attempts'][0]['default_launch_plan']['task_id'] = task['id']
            altered['attempts'][0]['default_launch_plan']['profile_isolated'] = 0
            tasks.save_task(root, altered)
            with self.assertRaisesRegex(ValueError, 'differs from task'):
                call('hello')
            altered['attempts'][0]['default_launch_plan']['profile_isolated'] = False
            tasks.save_task(root, altered)
            original_catalog = catalog.read_text()
            catalog.write_text(original_catalog + '\n')
            with self.assertRaisesRegex(ValueError, 'catalog or native executable changed'):
                call('hello')
            catalog.write_text(original_catalog)
            with self.assertRaisesRegex(ValueError, 'frozen'):
                call('changed')
            saved = tasks.read_task(root, task['id'])['attempts'][0]
            self.assertEqual(saved['original_launch_request']['prompt'], 'hello')
            self.assertEqual(saved['turn_launch_request']['prompt'], 'hello')
            saved_task = tasks.read_task(root, task['id'])
            second = dict(saved, number=2, reuse=True, resume_session='63203c83-4313-414d-a39a-981ab955448c')
            second.pop('turn_launch_request')
            second.pop('original_launch_request')
            saved_task['attempts'].append(second)
            tasks.save_task(root, saved_task)
            self.assertEqual(call('follow up')['argv'][-1], 'follow up')
            with self.assertRaisesRegex(ValueError, 'frozen'):
                call('changed follow up')

    def test_resume_argv_cannot_use_positional_or_alias_prompt(self):
        session = '63203c83-4313-414d-a39a-981ab955448c'
        argv = agy.launch_argv('agy', 'gemini-4-hydrogen-medium', 'medium', '/safe/log', 'hello', session)
        self.assertEqual(argv[1:3], ['--conversation', session])
        self.assertEqual(argv[-2:], ['--prompt-interactive', 'hello'])
        self.assertNotIn('--print', argv)
        self.assertNotIn('--continue', argv)
        self.assertEqual(placement.process_facts(argv)['native_session'], session)
        self.assertIsNone(placement.process_facts(['agy', '--conversation', '-' * 36])['native_session'])

    def test_bind_requires_local_route_and_managed_native_start(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            task = {'id': '0011223344556677', 'owner': 'controller', 'state': 'starting',
                    'contract': 'envelope-v1', 'quota_policy': 'auto-v1', 'history': [],
                    'attempts': [{'number': 1, 'kind': 'agy', 'route': 'hc', 'pane': None}]}
            tasks.save_task(root, task)
            args = tasks.parser().parse_args(['bind', task['id'], '--owner', 'controller', '--pane', 'w1:p1'])
            with self.assertRaisesRegex(ValueError, 'local herdr1'):
                tasks.run(args, root)
            task['attempts'][0]['route'] = 'herdr1'
            tasks.save_task(root, task)
            with patch.object(placement, 'verify_auto_dispatch', return_value=True, create=True):
                with self.assertRaisesRegex(ValueError, 'receipted allocation'):
                    tasks.run(args, root)
            self.assertIsNone(tasks.read_task(root, task['id'])['attempts'][0]['pane'])

    def test_remote_routes_refuse_before_any_dispatch_or_allocation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            task = {'id': '0011223344556677', 'owner': 'controller', 'state': 'starting',
                    'contract': 'envelope-v1', 'quota_policy': 'auto-v1', 'history': [],
                    'attempts': [{'number': 1, 'kind': 'agy', 'route': 'hc', 'pane': None}]}
            tasks.save_task(root, task)
            cases = [('launch-command', ['--prompt', 'hello']),
                     ('bind', ['--pane', 'w1:p1']),
                     ('worker-open', ['--hc-session', 'fixture']),
                     ('helper-open', ['--hc-session', 'fixture']),
                     ('helper', ['--pane', 'w1:p2', '--terminal-id', 't2', '--kind', 'shell'])]
            for command, options in cases:
                args = tasks.parser().parse_args([command, task['id'], '--owner', 'controller', *options])
                with self.subTest(command=command), self.assertRaisesRegex(ValueError, 'local herdr1'):
                    tasks.run(args, root)
            self.assertEqual(tasks.read_task(root, task['id']), task)


class MutationRunnerTest(unittest.TestCase):
    """B09/T7: the focused runner must reject survivors, import errors, zero-test and missing targets."""
    ANCHOR = "if len(matches) != 1:\n        raise ValueError('Codex rollout discovery did not find exactly one match')"
    TARGET = 'test_quota.CodexFrozenSessionTest.test_unique_rollout_and_double_match'

    def test_runner_rejects_surviving_import_zero_test_and_missing_target(self):
        import test_mutate_quota_agy as runner
        self.assertFalse(runner.killed(0, 3, 'OK'))
        self.assertFalse(runner.killed(1, 0, 'FAIL: x'))
        self.assertFalse(runner.killed(1, 2, 'FAIL: x\nERROR: y'))
        self.assertTrue(runner.killed(1, 1, 'FAIL: x'))
        rows = [('meta_kill', 'quota.py', self.ANCHOR,
                 "if not matches:\n        raise ValueError('Codex rollout discovery did not find exactly one match')", self.TARGET),
                ('meta_survive', 'quota.py', self.ANCHOR,
                 "if len(matches) != 1:  # inert\n        raise ValueError('Codex rollout discovery did not find exactly one match')", self.TARGET),
                ('meta_import_error', 'quota.py', self.ANCHOR, 'if (:', self.TARGET),
                ('meta_zero_tests', 'quota.py', self.ANCHOR,
                 "if not matches:\n        raise ValueError('Codex rollout discovery did not find exactly one match')", 'agy')]
        with tempfile.TemporaryDirectory() as directory:
            summary = runner.run(Path(directory) / 'out', rows, 2)
            results = {row['name']: row for row in json.loads((Path(directory) / 'out/results.json').read_text())}
        self.assertEqual(summary['killed'], 1)
        self.assertEqual(sorted(summary['survivors']), ['meta_import_error', 'meta_survive', 'meta_zero_tests'])
        self.assertTrue(results['meta_kill']['killed'])
        self.assertEqual(results['meta_zero_tests']['tests_run'], 0)
        self.assertNotEqual(results['meta_import_error']['exit_status'], 0)
        self.assertFalse(results['meta_import_error']['killed'])
        with tempfile.TemporaryDirectory() as directory, self.assertRaisesRegex(ValueError, 'baseline failed'):
            runner.run(Path(directory) / 'out', [('meta_missing', 'quota.py', self.ANCHOR, 'if True:',
                                                 'test_quota.CodexFrozenSessionTest.test_no_such_target')], 1)
        with tempfile.TemporaryDirectory() as directory, self.assertRaisesRegex(ValueError, 'anchor not unique'):
            runner.run(Path(directory) / 'out', [('meta_anchor', 'quota.py', 'return', 'return', self.TARGET)], 1)
        with tempfile.TemporaryDirectory() as directory, self.assertRaisesRegex(ValueError, 'must be unique'):
            runner.run(Path(directory) / 'out', [rows[0], rows[0]], 1)


if __name__ == '__main__':
    unittest.main()
