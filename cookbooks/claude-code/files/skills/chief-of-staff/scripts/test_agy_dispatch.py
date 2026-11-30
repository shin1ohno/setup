"""Agy dispatch contract regressions; S4 extends actual allocator adapters."""
import unittest
import tempfile
from pathlib import Path
import agy
import placement
import tasks


class AgyDispatchTest(unittest.TestCase):
    def test_parser_accepts_herdr1_and_default_plan_fields(self):
        args = tasks.parser().parse_args(['attempt', '0011223344556677', '--owner', 'controller',
                                          '--kind', 'agy', '--model', 'gemini-4-hydrogen-medium',
                                          '--effort', 'medium', '--reason', 'test', '--route', 'herdr1',
                                          '--profile', 'dev', '--default-plan', '/tmp/plan'])
        self.assertEqual((args.kind, args.route, args.default_plan), ('agy', 'herdr1', '/tmp/plan'))

    def test_launch_freezes_original_and_turn_prompt(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            task = {'id': '0011223344556677', 'owner': 'controller', 'state': 'starting',
                    'contract': 'envelope-v1', 'quota_policy': 'auto-v1', 'cwd': directory,
                    'attempts': [{'number': 1, 'agent': 'worker', 'kind': 'agy', 'route': 'herdr1', 'model': 'gemini-4-hydrogen-medium',
                                  'effort': 'medium', 'execution_context': {'execution_cwd': directory},
                                  'default_launch_plan': {'harness': 'agy', 'argv': ['agy'],
                                                          'env_set': {}, 'env_unset': []}}]}
            tasks.save_task(root, task)
            def call(prompt):
                return tasks.run(tasks.parser().parse_args(['launch-command', task['id'], '--owner',
                                                             'controller', '--prompt', prompt]), root)
            self.assertEqual(call('hello')['argv'][-2:], ['--prompt-interactive', 'hello'])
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
            with self.assertRaisesRegex(ValueError, 'verified managed native start'):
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


if __name__ == '__main__':
    unittest.main()
