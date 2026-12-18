#!/usr/bin/env python3
"""Start-up of tasks.py: the thin entry over tasks_impl.py, for every way the scripts load it.

Each case runs in a fresh interpreter on a private copy of the scripts without __pycache__, as after a deploy."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent
OWNER = "fixture#controller"
TASK = "0123456789abcdef"

# How each script gets hold of tasks.py. Every snippet leaves `found`: the TASK_ID pattern, or the module.
MODULE_LOADERS = {
    "inbox.py": "import inbox; found = inbox.task_id_pattern()",
    "watch.py": "import watch; found = watch.ledger_module()",
    "pr_gate.py": "import pr_gate; found = pr_gate.tasks_module()",
    "ledger_conservation.py": "import ledger_conservation; found = ledger_conservation.load_tasks_module()",
    "placement.py": """
import placement, tasks
class Seen(Exception): pass
def seen(*args, **options): raise Seen
tasks.verify_current_selection = seen      # placement's own `import tasks` must reach this module
try: placement.verify_auto_dispatch(None, {}, {}, None)
except Seen: found = tasks
""",
}
# These two run tasks.py as a command.
COMMAND_LOADERS = {
    "reconcile-scan.py": """
import importlib.util
spec = importlib.util.spec_from_file_location("reconcile_scan", "reconcile-scan.py")
module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
answer = module.run_json("prs", "--owner", "fixture#controller")
""",
    "takeover.py": "import takeover; answer = takeover.ledger(60, 'prs', '--owner', 'fixture#controller')",
}


class Scripts(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name).resolve()
        self.scripts, self.root = self.base / "scripts", self.base / "state"
        self.scripts.mkdir()
        self.root.mkdir(mode=0o700)
        for path in SCRIPTS.iterdir():
            if path.is_file() and not path.name.startswith("test_"):
                shutil.copy2(path, self.scripts / path.name)
        self.env = {key: value for key, value in os.environ.items() if not key.startswith(("COS_", "PYTHON"))}
        self.env.update(COS_STATE_DIR=str(self.root), COS_LEDGER_CONFIG=str(self.base / "no-config.json"),
                        COS_LEDGER_STATE=str(self.base / "client-state"))

    def python(self, *argv, **options):
        return subprocess.run([sys.executable, *argv], cwd=self.scripts, env=self.env, capture_output=True, text=True,
                              timeout=60, **options)

    def snippet(self, text):
        done = self.python("-c", text)
        self.assertEqual(done.returncode, 0, done.stderr)
        return json.loads(done.stdout)

    def bytecode(self):
        return sorted((self.scripts / "__pycache__").glob("tasks_impl.*.pyc"))


class EntryTest(Scripts):
    def test_module_loaders_get_the_program_and_cache_its_bytecode(self):
        report = """
import json, re
pattern = found if isinstance(found, re.Pattern) else found.TASK_ID
print(json.dumps({"pattern": pattern.pattern,
                  "program": None if found is pattern else found.run.__code__.co_filename.rsplit("/", 1)[1]}))
"""
        for script, load in MODULE_LOADERS.items():
            with self.subTest(script=script):
                shutil.rmtree(self.scripts / "__pycache__", ignore_errors=True)
                answer = self.snippet(load + report)
                self.assertEqual(answer["pattern"], "[a-f0-9]{16}")
                self.assertIn(answer["program"], (None, "tasks_impl.py"))
                self.assertEqual(len(self.bytecode()), 1, "the program's bytecode was not cached")

    def test_command_loaders_run_the_program_and_cache_its_bytecode(self):
        for script, load in COMMAND_LOADERS.items():
            with self.subTest(script=script):
                shutil.rmtree(self.scripts / "__pycache__", ignore_errors=True)
                self.assertEqual(self.snippet(load + "\nimport json; print(json.dumps(answer))"), {"prs": []})
                self.assertEqual(len(self.bytecode()), 1, "the program's bytecode was not cached")

    def test_a_second_command_reuses_the_bytecode_and_an_edit_replaces_it(self):
        command = ("tasks.py", "prs", "--owner", OWNER)
        self.assertEqual(json.loads(self.python(*command).stdout), {"prs": []})
        first = self.bytecode()[0].stat()
        self.assertEqual(json.loads(self.python(*command).stdout), {"prs": []})
        self.assertEqual(self.bytecode()[0].stat().st_ino, first.st_ino, "the program was compiled again")
        program = self.scripts / "tasks_impl.py"
        text = program.read_text()
        self.assertEqual(text.count('return {"prs": '), 1)
        program.write_text(text.replace('return {"prs": ', 'return {"edited": '))
        self.assertEqual(json.loads(self.python(*command).stdout), {"edited": []})

    def test_the_entry_owns_the_programs_names_and_every_load_is_its_own_instance(self):
        answer = self.snippet("""
import importlib.util, json, sys
import tasks
def load(name):
    spec = importlib.util.spec_from_file_location(name, "tasks.py")
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module
one, two = load("one"), load("two")
one.now = lambda: "patched"
record = lambda: {"state": "queued", "history": []}
a, b = record(), record()
one.event(a, "x"); two.event(b, "x")
print(json.dumps({"patched": a["updated_at"], "other": b["updated_at"] == "patched", "name": tasks.run.__module__,
                  "file": one.__file__.rsplit("/", 1)[1], "apart": one.COMMAND is not two.COMMAND,
                  "impl_imported": "tasks_impl" in sys.modules, "program": one.run.__code__.co_filename.rsplit("/", 1)[1]}))
""")
        self.assertEqual(answer, {"patched": "patched", "other": False, "name": "tasks", "file": "tasks.py",
                                  "apart": True, "impl_imported": False, "program": "tasks_impl.py"})

    def test_a_directory_that_cannot_hold_bytecode_still_runs(self):
        (self.scripts / "__pycache__").write_text("not a directory")
        done = self.python("tasks.py", "prs", "--owner", OWNER)
        self.assertEqual((done.returncode, json.loads(done.stdout)), (0, {"prs": []}), done.stderr)
        self.assertEqual(done.stderr, "")
        self.assertTrue((self.scripts / "tasks_impl.py").is_file())


if __name__ == "__main__":
    unittest.main()
