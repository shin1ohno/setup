#!/usr/bin/env python3
from pathlib import Path
import importlib.util
import shutil
import subprocess
import unittest
root = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('compose', Path(__file__).with_name('compose-skill.py'))
compose = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compose)
class PolicyTest(unittest.TestCase):
    def test_delegation_precedes_investigation_and_fresh_agent(self):
        skill = (root / 'cookbooks/claude-code/files/skills/chief-of-staff/SKILL.md').read_text()
        for text in ('Do not investigate the task repository,', 'or implement the task before a worker receives the brief.', 'start\na fresh agent', 'never reuse a previous worker', 'Controller review after delivery remains allowed'):
            self.assertIn(text, skill)
        dispatch = (root / 'cookbooks/claude-code/files/skills/chief-of-staff/references/dispatch.md').read_text()
        self.assertIn('Unless the user requests a new agent or separate pane', dispatch)
    def test_composition_replaces_unsafe_gate(self):
        upstream = '''Requires HERDR_ENV=1.
Before issuing any control command, verify:
test "${HERDR_ENV:-}" = 1
## Learn the current CLI
Herdr injects the caller's context
Prefer --current
Creation responses expose IDs.
herdr pane split --current
Default to a sibling pane in the current tab and the current working directory. Do not create a workspace, tab, worktree, or different cwd unless the user explicitly requests that topology or location.
'''
        rendered = compose.compose(upstream, '')
        self.assertIn('caller-context.py resolve', rendered)
        self.assertIn('print that exact marker in an assistant commentary message', rendered)
        self.assertIn('Tool output alone is insufficient', rendered)
        self.assertNotIn('test "${HERDR_ENV:-}" = 1', rendered)
        self.assertNotIn('herdr pane split --current', rendered)
        self.assertIn('never infer caller identity from focus', rendered)
        self.assertEqual(rendered.count(compose.SIBLING_DEFAULT), 1)
        self.assertIn('user-authorized Chief of Staff', rendered)
        self.assertIn('one tab per allocation', rendered)
        self.assertIn('Never split the controller', rendered)
        for changed in [upstream.replace('Default to a sibling pane', 'Default to a nearby pane'),
                        upstream+compose.SIBLING_DEFAULT]:
            with self.assertRaises(ValueError):
                compose.compose(changed, '')
        with self.assertRaises(ValueError):
            compose.compose('upstream gate changed', '')

    @unittest.skipUnless(shutil.which('herdr'), 'installed pinned Herdr is unavailable in this test host')
    def test_installed_pinned_upstream_and_exact_local_output(self):
        upstream = subprocess.check_output(['herdr', '--skill'], text=True, timeout=10)
        self.assertEqual(upstream.count(compose.SIBLING_DEFAULT), 1)
        local = Path(__file__).with_name('skill-local.md').read_text()
        rendered = compose.compose(upstream, local)
        self.assertEqual(rendered.count(compose.SIBLING_DEFAULT), 1)
        self.assertEqual(rendered.count('user-authorized Chief of Staff'), 1)
        self.assertTrue(rendered.endswith(local))
if __name__ == '__main__': unittest.main()
