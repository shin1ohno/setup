"""Native-shaped agy observation fixtures (no model CLI is invoked)."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import agy
import tasks

SESSION = '63203c83-4313-414d-a39a-981ab955448c'
SINCE = '2026-11-29T06:08:23+00:00'


class NativeEvidenceTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.cwd = self.root / 'repo'
        self.cwd.mkdir()
        self.transcript = self.root / 'brain' / SESSION / '.system_generated' / 'logs' / 'transcript.jsonl'
        self.transcript.parent.mkdir(parents=True)
        self.metadata = self.root / 'cache' / 'conversation_metadata.json'
        self.metadata.parent.mkdir()
        self.rows = [
            {'source': 'USER_EXPLICIT', 'type': 'USER_INPUT', 'status': 'DONE',
             'created_at': SINCE, 'content': '<USER_REQUEST>\nhello\n</USER_REQUEST>'},
            {'source': 'MODEL', 'type': 'PLANNER_RESPONSE', 'status': 'DONE',
             'created_at': '2026-11-29T06:08:24Z', 'model': 'gemini-4-hydrogen-high'},
        ]
        self.cache = {'conversations': {SESSION: {'summary': {'ID': SESSION, 'WorkspaceURIs': [self.cwd.as_uri()]}}}}
        self.write()

    def write(self):
        self.transcript.write_text(''.join(json.dumps(r) + '\n' for r in self.rows))
        self.metadata.write_text(json.dumps(self.cache))

    def identity(self):
        return agy.native_identity(self.transcript, self.metadata, self.cwd, 'hello', 'hello', SINCE)

    def test_native_launch_argument_order_and_resume(self):
        args = agy.launch_argv('agy', 'gemini-4-hydrogen-high', 'high', self.root / 'log', 'hello')
        self.assertEqual(args, ['agy', '--model', 'gemini-4-hydrogen-high', '--effort', 'high',
                                '--log-file', str(self.root / 'log'), '--prompt-interactive', 'hello'])
        self.assertEqual(agy.launch_argv('agy', 'gemini-4-hydrogen-high', 'high', self.root / 'log', 'hello', SESSION)[1:3], ['--conversation', SESSION])
        with self.assertRaises(ValueError):
            agy.launch_argv('agy', 'gemini-4-hydrogen-high', 'high', self.root / 'log', 'hello', 'invalid')

    def test_completed_model_and_effort(self):
        self.assertEqual(agy.completed(self.identity(), SINCE, 'gemini-4-hydrogen-high', 'high')['response_indexes'], [1])

    def test_wrong_session_and_request_refuse(self):
        self.cache['conversations'][SESSION]['summary']['ID'] = 'foreign'
        self.write()
        with self.assertRaises(ValueError):
            self.identity()
        self.cache['conversations'][SESSION]['summary']['ID'] = SESSION
        self.rows[0]['content'] = '<USER_REQUEST>\nwrong\n</USER_REQUEST>'
        self.write()
        with self.assertRaises(ValueError):
            self.identity()

    def test_no_generation_and_mixed_pairs_refuse(self):
        self.rows[1]['status'] = 'PENDING'
        self.write()
        with self.assertRaises(ValueError):
            agy.completed(self.identity(), SINCE, 'gemini-4-hydrogen-high', 'high')
        self.rows[1]['status'] = 'DONE'
        self.rows.append(dict(self.rows[1], model='gemini-4-neon-high'))
        self.write()
        with self.assertRaises(ValueError):
            agy.completed(self.identity(), SINCE, 'gemini-4-hydrogen-high', 'high')

    def test_nonlocal_workspace_and_symlink_refuse(self):
        self.cache['conversations'][SESSION]['summary']['WorkspaceURIs'] = ['file://remote' + str(self.cwd)]
        self.write()
        with self.assertRaises(ValueError):
            self.identity()
        self.transcript.unlink()
        self.transcript.symlink_to(self.metadata)
        with self.assertRaises(OSError):
            self.identity()

    def test_reuse_requires_a_new_turn_even_for_identical_prompt(self):
        with self.assertRaises(ValueError):
            agy.native_identity(self.transcript, self.metadata, self.cwd, 'hello', 'hello', SINCE, reuse=True)
        self.rows.append(dict(self.rows[0], created_at='2026-11-29T06:08:30Z'))
        self.rows.append(dict(self.rows[1], created_at='2026-11-29T06:08:31Z'))
        self.write()
        identity = agy.native_identity(self.transcript, self.metadata, self.cwd, 'hello', 'hello', SINCE, reuse=True)
        self.assertEqual(agy.completed(identity, SINCE, 'gemini-4-hydrogen-high', 'high')['response_indexes'], [3])

    def test_later_unrelated_turn_cannot_supply_completion(self):
        self.rows[1]['status'] = 'PENDING'
        self.rows.append(dict(self.rows[0], content='<USER_REQUEST>\nother\n</USER_REQUEST>'))
        self.rows.append(dict(self.rows[1], status='DONE'))
        self.write()
        with self.assertRaises(ValueError):
            agy.completed(self.identity(), SINCE, 'gemini-4-hydrogen-high', 'high')

    def test_parent_symlink_and_oversize_refuse(self):
        alias = self.root / 'alias'
        alias.symlink_to(self.transcript.parent, target_is_directory=True)
        with self.assertRaises(OSError):
            agy.read_regular(alias / self.transcript.name)
        with self.assertRaises(ValueError):
            agy.read_regular(self.transcript, limit=1)

    def test_task_adapter_freezes_request_and_clears_failed_observation(self):
        root = self.root / 'ledger'
        root.mkdir()
        task = {'id': '0011223344556677', 'owner': 'controller', 'state': 'running',
                'contract': 'envelope-v1', 'quota_policy': 'auto-v1', 'history': [],
                'attempts': [{'kind': 'agy', 'route': 'herdr1', 'created_at': SINCE,
                              'model': 'gemini-4-hydrogen-high', 'effort': 'high',
                              'original_launch_request': {'prompt': 'hello'},
                              'turn_launch_request': {'prompt': 'hello'},
                              'execution_context': {'execution_cwd': str(self.cwd)}}]}
        tasks.save_task(root, task)
        argv = ['observe', task['id'], '--owner', 'controller', '--transcript', str(self.transcript)]
        with patch.object(tasks.placement, 'verify_agy_started', return_value={'pid': 1}, create=True):
            self.assertEqual(tasks.run(tasks.parser().parse_args(argv), root)['observed'],
                             {'model': 'gemini-4-hydrogen-high', 'effort': 'high'})
            with self.assertRaisesRegex(ValueError, 'frozen turn'):
                tasks.run(tasks.parser().parse_args(argv + ['--launch-prompt', 'wrong']), root)
        current = tasks.read_task(root, task['id'])['attempts'][-1]
        self.assertIsNone(current['observed_model'])
        self.assertIsNone(current['observed_effort'])
        self.assertEqual(current['original_launch_request']['prompt'], 'hello')

    def test_unsupported_models_refuse(self):
        for name in ('gemini-4-hydrogen-xhigh', 'gemini-4-neon-low', 'gemini-pro-orchestrator'):
            with self.subTest(name=name), self.assertRaises(ValueError):
                agy.variant(name, 'high')


if __name__ == '__main__':
    unittest.main()
