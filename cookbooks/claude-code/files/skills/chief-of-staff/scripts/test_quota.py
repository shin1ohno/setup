"""Quota policy ingress regressions; S3 extends these native adapters."""
import unittest
import tempfile
from pathlib import Path
import tasks


class AgyContractTest(unittest.TestCase):
    def test_agy_requires_auto_v1_and_envelope_v1_at_every_ingress(self):
        tasks.require_agy_contract({'contract': 'envelope-v1', 'quota_policy': 'auto-v1'})
        for contract, policy in (('legacy', 'auto-v1'), ('envelope-v1', 'legacy'),
                                 ('envelope-v1', None)):
            with self.subTest(contract=contract, policy=policy), self.assertRaises(ValueError):
                tasks.require_agy_contract({'contract': contract, 'quota_policy': policy})

    def test_contract_is_checked_at_real_task_ingresses(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            task = {'id': '0011223344556677', 'owner': 'controller', 'contract': 'legacy',
                    'quota_policy': 'auto-v1', 'state': 'starting', 'fresh_worker': False, 'history': [],
                    'attempts': [{'kind': 'agy', 'pane': None, 'session': None, 'route': 'herdr1'}]}
            tasks.save_task(root, task)
            common = ['0011223344556677', '--owner', 'controller']
            calls = [
                ['launch-command', *common, '--prompt', 'x'],
                ['bind', *common, '--pane', 'pane'],
                ['observe', *common, '--transcript', '/safe/transcript'],
                ['receive', *common, '--file', '/safe/envelope'],
                ['settle', *common, '--evidence', 'x', '--note', 'x'],
                ['update', *common, '--state', 'accepted', '--note', 'x'],
            ]
            for call in calls:
                with self.subTest(command=call[0]), self.assertRaisesRegex(ValueError, 'requires envelope-v1 and auto-v1'):
                    tasks.run(tasks.parser().parse_args(call), root)

    def test_agy_reservation_without_quota_selection_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            task = {'id': '0011223344556677', 'owner': 'controller', 'contract': 'envelope-v1',
                    'quota_policy': 'auto-v1', 'state': 'queued', 'attempts': [], 'max_attempts': 3}
            tasks.save_task(root, task)
            args = tasks.parser().parse_args(['attempt', task['id'], '--owner', 'controller',
                                              '--kind', 'agy', '--model', 'gemini-4-hydrogen-high',
                                              '--effort', 'high', '--reason', 'fixture', '--profile', 'dev',
                                              '--route', 'herdr1', '--default-plan', '/safe/plan'])
            with self.assertRaisesRegex(ValueError, 'registered quota selection'):
                tasks.run(args, root)
            self.assertEqual(tasks.read_task(root, task['id'])['attempts'], [])


if __name__ == '__main__':
    unittest.main()
