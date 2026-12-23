#!/usr/bin/env python3
from pathlib import Path
import importlib.util
import hashlib
import os
import re
import shutil
import subprocess
import unittest
root = Path(__file__).resolve().parents[3]
# The chief-of-staff skill comes from deskstack (setup plan-v2 S3): COS_SKILL_DIR names its tree, else the deployed skill.
cos_skill = Path(os.environ.get('COS_SKILL_DIR') or Path.home() / '.agents/skills/chief-of-staff')
spec = importlib.util.spec_from_file_location('compose', Path(__file__).with_name('compose-skill.py'))
compose = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compose)
# Measured from compose.compose(herdr 0.9.1 --skill, "") without YAML
# frontmatter. The installed-binary test below verifies the recorded size; the
# recipe version assertion forces remeasurement whenever the pin changes.
GENERATED_HERDR_BODY_CHARS = 15133
GENERATED_HERDR_VERSION = "0.9.1"
GENERATED_HERDR_COMPOSER_SHA256 = "df84558f057e0be88c9ff6f146acc2b3cfdc0551be7704cc3db319cd75a914d5"
# Pin content as well as version: replacing an asset under an existing version
# still requires measuring the generated text again.
GENERATED_HERDR_PINS = (
    "5fc7a7e7adfaca56fa80aa89dcb025693357268dab8285b9ce2d08a2313c89de",
    "053be0639935fe54ab5efbdb46651054e4f6a753a5b43153c88bd6912bce1e94",
    "f4ccf4de745f2cb9a39a983e9ba3703dad50ec2a58dea83026ceab721bbd8d9e",
    "2a02fed16beb651ef006e1d43f048f652ca4dc58ad053cd2d44450563d5c54b7",
)
REINJECTION_EXCEPTIONS = {
    "self-heal-resolve": "never compacted in 38 measured runs",
}

def injected_body(text):
    if text.startswith("---\n"):
        return text.split("---\n", 2)[2].lstrip("\n")
    return text

class PolicyTest(unittest.TestCase):
    def test_reinjection_body_limits(self):
        recipe = (root / 'cookbooks/herdr/default.rb').read_text()
        composer = Path(__file__).with_name('compose-skill.py').read_bytes()
        self.assertEqual(hashlib.sha256(composer).hexdigest(), GENERATED_HERDR_COMPOSER_SHA256,
                         'remeasure generated Herdr body after a composer change')
        self.assertIn(f'herdr_version = "{GENERATED_HERDR_VERSION}"', recipe,
                      'remeasure generated Herdr body after a pin change')
        for pin in GENERATED_HERDR_PINS:
            self.assertIn(pin, recipe, 'remeasure generated Herdr body after a pin change')
        bodies = {
            'chief-of-staff': len(injected_body((cos_skill / 'SKILL.md').read_text())),
            'herdr': GENERATED_HERDR_BODY_CHARS + len(Path(__file__).with_name('skill-local.md').read_text()),
            'self-heal-resolve': len(injected_body((root / 'cookbooks/claude-code/files/skills/self-heal-resolve/SKILL.md').read_text())),
        }
        for name, body_size in bodies.items():
            prefix = f'Base directory for this skill: /home/shin1ohno/.claude/skills/{name}\n\n'
            size = body_size + len(prefix)
            if name not in REINJECTION_EXCEPTIONS:
                self.assertLessEqual(size, 20000, f'{name} injected body is {size} characters (cap 20000)')

    def test_delegation_precedes_investigation_and_fresh_agent(self):
        skill = (cos_skill / 'SKILL.md').read_text()
        for text in ('Do not investigate the task repository,', 'or implement the task before a worker receives the brief.', 'start\na fresh agent', 'never reuse a previous worker', 'Controller review after delivery remains allowed'):
            self.assertIn(text, skill)
        ledger = ' '.join((cos_skill / 'references/ledger.md').read_text().split())
        fresh = 'When the user explicitly requests a new agent or separate pane, create the task with `new --fresh-worker`'
        reuse = 'for a correction to the same settled worker, pass `--reuse-agent`'
        self.assertIn(fresh, ledger)
        self.assertIn(reuse, ledger)
        self.assertLess(ledger.index(fresh), ledger.index(reuse), 'reuse is the case left after an explicit request')
        self.assertRegex(ledger, '(Otherwise|Unless the user requests a new agent or separate pane), ' + re.escape(reuse))

    def test_local_reference_is_deployed(self):
        recipe = (root / 'cookbooks/herdr/agent-skill.rb').read_text()
        self.assertIn('remote_file "#{skill_dir}/local-reference.md"', recipe)
        self.assertIn('source "files/skill-reference.md"', recipe)
        self.assertTrue(Path(__file__).with_name('skill-reference.md').is_file())
        self.assertIn('read `local-reference.md`', Path(__file__).with_name('skill-local.md').read_text())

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
        self.assertEqual(len(injected_body(compose.compose(upstream, ''))), GENERATED_HERDR_BODY_CHARS)
        local = Path(__file__).with_name('skill-local.md').read_text()
        rendered = compose.compose(upstream, local)
        self.assertEqual(rendered.count(compose.SIBLING_DEFAULT), 1)
        self.assertEqual(rendered.count('user-authorized Chief of Staff'), 1)
        self.assertTrue(rendered.endswith(local))
if __name__ == '__main__': unittest.main()
