"""Agy dispatch contract regressions; S4 extends actual allocator adapters."""
import unittest
import agy
import tasks


class AgyDispatchTest(unittest.TestCase):
    def test_parser_accepts_herdr1_and_default_plan_fields(self):
        args = tasks.parser().parse_args(['attempt', '0011223344556677', '--owner', 'controller',
                                          '--kind', 'agy', '--model', 'gemini-4-hydrogen-medium',
                                          '--effort', 'medium', '--reason', 'test', '--route', 'herdr1',
                                          '--profile', 'dev', '--default-plan', '/tmp/plan'])
        self.assertEqual((args.kind, args.route, args.default_plan), ('agy', 'herdr1', '/tmp/plan'))

    def test_resume_argv_cannot_use_positional_or_alias_prompt(self):
        session = '63203c83-4313-414d-a39a-981ab955448c'
        argv = agy.launch_argv('agy', 'gemini-4-hydrogen-medium', 'medium', '/safe/log', 'hello', session)
        self.assertEqual(argv[1:3], ['--conversation', session])
        self.assertEqual(argv[-2:], ['--prompt-interactive', 'hello'])
        self.assertNotIn('--print', argv)
        self.assertNotIn('--continue', argv)


if __name__ == '__main__':
    unittest.main()
