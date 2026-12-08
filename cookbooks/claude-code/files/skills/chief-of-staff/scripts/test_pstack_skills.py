"""Tests for pstack_skills.py: the Pstack: line every CoS brief carries.

The fixture is a pstack root built from this checkout (cookbooks/pstack), so
no test depends on what is deployed on the host.
"""
import importlib.util
import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "pstack_skills.py"
REPO = HERE.parents[5]
PSTACK = REPO / "cookbooks" / "pstack" / "files"
SKILL_DIR = HERE.parent
spec = importlib.util.spec_from_file_location("pstack_skills", SCRIPT)
ps = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ps)

GATES = ("purpose-count", "cap", "one-line", "none-reason", "recompute", "task-kind")
PRIMARIES = ("review", "plan", "reframe", "recurring-mistake", "agent-instructions", "docs", "migration", "bug-fix",
             "refactor", "perf", "hillclimb", "eval", "formal-verification", "formal-verification-maintain",
             "verify-skill-create", "verify-skill-audit", "feature", "diagnosis-live", "diagnosis-artifact",
             "investigation", "explain", "other")
# The first file each primary purpose names (its anchor).
ANCHORS = {"review": "skills/blast-radius/SKILL.md", "plan": "skills/poteto-mode/playbooks/multi-phase-plan.md",
           "reframe": "skills/reframe/SKILL.md", "recurring-mistake": "skills/correct/SKILL.md",
           "agent-instructions": "skills/no-prose/SKILL.md", "docs": "skills/technical-writing/SKILL.md",
           "migration": "skills/figure-it-out/SKILL.md", "bug-fix": "skills/poteto-mode/playbooks/bug-fix.md",
           "refactor": "skills/poteto-mode/playbooks/refactoring.md",
           "perf": "skills/poteto-mode/playbooks/perf-issue.md",
           "hillclimb": "skills/poteto-mode/playbooks/hillclimb.md", "eval": "skills/poteto-mode/playbooks/eval.md",
           "formal-verification": "skills/create-formal-verification-skill/SKILL.md",
           "formal-verification-maintain": "skills/maintain-formal-verification-skill/SKILL.md",
           "verify-skill-create": "skills/create-verification-skill/SKILL.md",
           "verify-skill-audit": "skills/maintain-verification-skill/SKILL.md",
           "feature": "skills/poteto-mode/playbooks/feature.md",
           "diagnosis-live": "skills/poteto-mode/playbooks/runtime-forensics.md",
           "diagnosis-artifact": "skills/poteto-mode/playbooks/trace-forensics.md",
           "investigation": "skills/poteto-mode/playbooks/investigation.md", "explain": "skills/teach/SKILL.md"}


def vendor():
    text = (PSTACK / "VENDOR.md").read_text(encoding="utf-8")
    commit = re.search(r"^Commit: ([0-9a-f]{40})$", text, re.M).group(1)
    revision = re.search(r"^Adapter revision: (r[0-9]+)$", text, re.M).group(1)
    paths = re.findall(r"^100644 blob [0-9a-f]{40} +[0-9]+\tpstack/(\S+)$", text, re.M)
    return "%s-%s" % (commit[:12], revision), paths


def build_root(base):
    """<base>/pstack/<version>/{skills,cos} and CURRENT, copied from the checkout."""
    version, _ = vendor()
    root = Path(base) / "pstack"
    shutil.copytree(PSTACK / "upstream" / "skills", root / version / "skills")
    shutil.copytree(PSTACK / "cos", root / version / "cos")
    (root / "CURRENT").write_text(version + "\n", encoding="utf-8")
    return root, root / version


def run(*args):
    return subprocess.run([sys.executable, str(SCRIPT)] + list(args), capture_output=True, text=True)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="pstack-skills-")
        self.addCleanup(shutil.rmtree, self.tmp)
        self.root, self.version_dir = build_root(self.tmp)

    def edit_controller(self, change):
        path = self.version_dir / "cos" / "CONTROLLER.md"
        before = path.read_text(encoding="utf-8")
        after = change(before)
        self.assertNotEqual(before, after, "the fixture edit changed nothing")
        path.write_text(after, encoding="utf-8")

    def line(self, *purposes, module=ps):
        return module.build_line(list(purposes), self.root)

    def brief(self, body, kind=None, name="t1"):
        task_dir = Path(self.tmp) / name
        task_dir.mkdir(exist_ok=True)
        if kind is not None:
            (task_dir / "task.json").write_text(json.dumps({"id": name, "task_kind": kind}), encoding="utf-8")
        path = task_dir / "brief-1.md"
        path.write_text("You are the execution worker.\n" + body + "\nAcceptance criteria:\n- x\n", encoding="utf-8")
        return path

    def check(self, path, module=ps):
        return module.check_brief(path, self.root)


class LineTest(Base):
    def test_bug_fix_names_its_playbook_first(self):
        """T1: fails when the controller stops naming the bug-fix playbook, or reorders or drops a file"""
        v = self.version_dir
        expected = ("Pstack: purpose=bug-fix root=%s. Before you start, read %s/cos/WORKER.md, then in order: "
                    "%s/skills/poteto-mode/playbooks/bug-fix.md, %s/skills/tdd/SKILL.md, "
                    "%s/skills/principle-fix-root-causes/SKILL.md" % (v, v, v, v, v))
        result = run("line", "--purpose", "bug-fix", "--pstack-root", str(self.root))
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, expected + "\n", ""))

    def test_each_primary_names_its_anchor(self):
        """T2"""
        table = ps.read_table(self.version_dir)
        self.assertEqual(tuple(table["primary"]), PRIMARIES)
        for purpose, anchor in ANCHORS.items():
            with self.subTest(purpose=purpose):
                line = self.line(purpose)
                first = line.split(", then in order: ", 1)[1].split(", ")[0]
                self.assertEqual(first, str(self.version_dir / anchor))
                self.assertIn(" read %s/cos/WORKER.md, then" % self.version_dir, line)
        self.assertEqual(self.line("other"), "Pstack: none reason=other")

    def test_table_covers_every_vendored_skill_and_playbook(self):
        """T3: every vendored skill directory and playbook is named or never named, not both"""
        _, paths = vendor()
        dirs = {p.split("/")[1] for p in paths if p.startswith("skills/")}
        books = [p for p in paths if p.startswith("skills/poteto-mode/playbooks/")]
        self.assertEqual((len(dirs), len(books)), (54, 22))
        self.assertEqual(ps.coverage(self.version_dir, paths), ([], []))
        text = (self.version_dir / "cos" / "CONTROLLER.md").read_text(encoding="utf-8")
        for cells in ps.table_rows(text, "Never named"):
            with self.subTest(names=cells[0]):
                self.assertEqual(len(cells), 2)
                self.assertGreater(len(cells[1]), 10, "a Never named row needs its reason")
        self.edit_controller(lambda t: re.sub(r"^\| bug-fix \|.*\n", "", t, flags=re.M))
        self.assertEqual(ps.coverage(self.version_dir, paths), (["playbooks/bug-fix.md", "tdd"], []))

    def test_caps_and_purpose_counts(self):
        """T4"""
        table = ps.read_table(self.version_dir)
        self.assertEqual(table["cap"], (4, 32768))
        for purpose, files in table["primary"].items():
            self.assertLessEqual(len(files), 3, purpose)
        for purpose, files in table["condition"].items():
            self.assertEqual(len(files), 1, purpose)
        for primary in table["primary"]:
            for condition in [None] + list(table["condition"]):
                with self.subTest(primary=primary, condition=condition):
                    purposes = [primary] + ([condition] if condition else [])
                    if primary == "other" and condition:
                        with self.assertRaisesRegex(ps.Refusal, "takes no condition"):
                            self.line(*purposes)
                        continue
                    self.assertTrue(self.line(*purposes).startswith("Pstack: "))
        for purposes, reason in ((("bug-fix", "feature"), "exactly one primary"),
                                 (("bug-fix", "tests", "concurrency"), "at most one condition"),
                                 (("tests",), "exactly one primary"),
                                 (("bug-fix", "no-such-purpose"), "unknown purpose: no-such-purpose")):
            with self.subTest(purposes=purposes):
                with self.assertRaisesRegex(ps.Refusal, reason):
                    self.line(*purposes)
                result = run("line", *[a for p in purposes for a in ("--purpose", p)], "--pstack-root", str(self.root))
                self.assertEqual((result.returncode, result.stdout), (2, ""))
                self.assertEqual(len(result.stderr.strip().split("\n")), 1)
        self.edit_controller(lambda t: t.replace("Cap: 4 files, 32768 bytes.", "Cap: 2 files, 32768 bytes."))
        with self.assertRaisesRegex(ps.Refusal, "over the cap"):
            self.line("bug-fix")
        self.edit_controller(lambda t: t.replace("Cap: 2 files, 32768 bytes.", "Cap: 4 files, 1000 bytes."))
        with self.assertRaisesRegex(ps.Refusal, "over the cap"):
            self.line("bug-fix")

    def test_refusals_for_a_broken_root(self):
        (self.version_dir / "skills" / "tdd" / "SKILL.md").unlink()
        with self.assertRaisesRegex(ps.Refusal, "named file missing: .*tdd/SKILL.md"):
            self.line("bug-fix")
        self.edit_controller(lambda t: t.replace("## Conditions", "## Situations"))
        with self.assertRaisesRegex(ps.Refusal, "no '## Conditions' table"):
            self.line("feature")
        (self.root / "CURRENT").unlink()
        with self.assertRaisesRegex(ps.Refusal, "CURRENT is missing"):
            self.line("feature")

    def test_only_other_may_name_no_files(self):
        self.edit_controller(lambda t: t.replace("| explain | explain a body of work so the owner understands it | teach, how, why |",
                                                 "| explain | explain a body of work so the owner understands it | none |"))
        with self.assertRaisesRegex(ps.Refusal, "primary purpose explain names no files; only other may"):
            self.line("bug-fix")

    def test_line_is_deterministic_and_deduplicated(self):
        """T10"""
        first = run("line", "--purpose", "bug-fix", "--purpose", "tests", "--pstack-root", str(self.root))
        second = run("line", "--purpose", "tests", "--purpose", "bug-fix", "--pstack-root", str(self.root))
        self.assertEqual(first.returncode, 0)
        self.assertEqual(first.stdout, run("line", "--purpose", "bug-fix", "--purpose", "tests",
                                           "--pstack-root", str(self.root)).stdout)
        self.assertEqual(first.stdout, second.stdout, "the primary comes first whatever order was given")
        self.assertTrue(first.stdout.startswith("Pstack: purpose=bug-fix+tests root="))
        self.edit_controller(lambda t: t.replace("| bulk-edits |", "| dup | a fixture row | tdd |\n| bulk-edits |"))
        line = self.line("bug-fix", "dup")
        files = line.split(", then in order: ", 1)[1].split(", ")
        self.assertEqual(files, [str(self.version_dir / "skills/poteto-mode/playbooks/bug-fix.md"),
                                 str(self.version_dir / "skills/tdd/SKILL.md"),
                                 str(self.version_dir / "skills/principle-fix-root-causes/SKILL.md")])

    def test_list_prints_both_tables(self):
        result = run("list", "--pstack-root", str(self.root))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("  bug-fix: correct wrong behavior a reproduction or failing check shows -> "
                      "playbooks/bug-fix.md, tdd, principle-fix-root-causes\n", result.stdout)
        self.assertIn("  tests: writing or changing tests is a main part of the work -> "
                      "principle-test-behavior-not-implementation\n", result.stdout)
        self.assertIn("Cap: 4 files, 32768 bytes", result.stdout)


class CheckTest(Base):
    def test_check_gates(self):
        """T5: the exact line passes; each bad brief fails with its gate named"""
        good = self.line("bug-fix", "tests")
        path = self.brief(good + "\n")
        self.assertEqual(self.check(path), [])
        result = run("check", "--brief", str(path), "--pstack-root", str(self.root))
        self.assertEqual(result.returncode, 0, result.stdout)
        for name, body, kind, gate in self.bad_briefs(good):
            with self.subTest(name=name):
                path = self.brief(body, kind, name=name)
                failures = self.check(path)
                self.assertEqual(len(failures), 1, failures)
                self.assertTrue(failures[0].startswith(gate + ": "), failures)
                result = run("check", "--brief", str(path), "--pstack-root", str(self.root))
                self.assertEqual((result.returncode, result.stdout.split(":")[0]), (1, gate))
        # Another version: CURRENT moved on after `line` ran.
        path = self.brief(good + "\n", name="moved")
        shutil.copytree(self.version_dir, self.root / "0123456789ab-r9")
        (self.root / "CURRENT").write_text("0123456789ab-r9\n", encoding="utf-8")
        self.assertEqual([f.split(":")[0] for f in self.check(path)], ["recompute"])
        # pstack-absent is accepted only while CURRENT is missing.
        path = self.brief(ps.NONE_ABSENT + "\n", name="absent")
        self.assertEqual([f.split(":")[0] for f in self.check(path)], ["none-reason"])
        (self.root / "CURRENT").unlink()
        self.assertEqual(self.check(path), [])

    def bad_briefs(self, good):
        """(name, brief body, task_kind, gate) for every gate check_brief has."""
        worker = str(self.version_dir / "cos/WORKER.md")
        return (
            ("no-line", "Method: none\n", None, "one-line"),
            ("two-lines", good + "\n" + good + "\n", None, "one-line"),
            ("indented-only", "  " + good + "\n", None, "one-line"),
            ("edited-path", good.replace("bug-fix.md", "feature.md") + "\n", None, "recompute"),
            ("dropped-file", good.rsplit(", ", 1)[0] + "\n", None, "recompute"),
            ("worker-not-first", good.replace(worker, worker + ".bak") + "\n", None, "recompute"),
            ("no-purpose", "Pstack: read the bug-fix playbook\n", None, "recompute"),
            ("unknown-purpose", good.replace("purpose=bug-fix+tests", "purpose=bug-fix+speed") + "\n", None,
             "recompute"),
            ("review-kind-bug-fix", good + "\n", "review", "task-kind"),
            ("plan-kind-feature", self.line("feature") + "\n", "plan", "task-kind"),
            ("build-kind-review", self.line("review") + "\n", "build", "task-kind"),
            ("review-kind-other", ps.NONE_OTHER + "\n", "review", "task-kind"),
            ("absent-with-root", ps.NONE_ABSENT + "\n", None, "none-reason"),
            ("unknown-none-reason", "Pstack: none reason=chore\n", None, "none-reason"),
        )

    def test_unreadable_brief_exits_2_with_one_line(self):
        path = self.brief("x", name="binary")
        path.write_bytes(b"\xff\xfePstack: none reason=other\n")
        result = run("check", "--brief", str(path), "--pstack-root", str(self.root))
        self.assertEqual((result.returncode, result.stdout), (2, ""))
        self.assertEqual(result.stderr.strip().count("\n"), 0)
        self.assertIn("is not readable UTF-8 (UnicodeDecodeError)", result.stderr)

    def test_task_kind_binds_only_when_set(self):
        for kind, purpose in ((None, "review"), (None, "feature"), ("review", "review"), ("plan", "plan"),
                              ("build", "feature"), ("ops", "other"), ("research", "investigation")):
            with self.subTest(kind=kind, purpose=purpose):
                self.assertEqual(self.check(self.brief(self.line(purpose) + "\n", kind, name="k-%s-%s" % (kind, purpose))),
                                 [])


class WorkerAdapterTest(unittest.TestCase):
    def test_worker_adapter_contract(self):
        """T9"""
        text = (PSTACK / "cos" / "WORKER.md").read_text(encoding="utf-8")
        flat = " ".join(text.split())
        self.assertIn("`Pstack:` line", flat)
        self.assertIn("then every file the line names, in order, before you start work", flat)
        self.assertIn("`pstack-report.md`", flat)
        self.assertNotIn("method-report.md", flat)
        self.assertIn("Never open a PR.", flat)
        self.assertIn("**principle-prove-it-works**: always, before you report a task as done", flat)
        self.assertNotIn("Method", text)
        self.assertNotIn("Writable", text)


class MutationTest(Base):
    """Each `# gate:` line is load-bearing: disabling it lets its bad fixture pass."""

    def mutant(self, gate):
        source = SCRIPT.read_text(encoding="utf-8")
        marked = [line for line in source.split("\n") if line.endswith("# gate: " + gate)]
        self.assertEqual(len(marked), 1, "gate %s must mark exactly one line" % gate)
        match = re.fullmatch(r"( *)if .+:  # gate: " + re.escape(gate), marked[0])
        self.assertIsNotNone(match, "gate %s must mark one `if ...:` line" % gate)
        path = Path(self.tmp) / ("mutant_%s.py" % gate.replace("-", "_"))
        path.write_text(source.replace(marked[0], "%sif False:  # gate: %s" % (match.group(1), gate)), encoding="utf-8")
        mutant_spec = importlib.util.spec_from_file_location(path.stem, path)
        module = importlib.util.module_from_spec(mutant_spec)
        mutant_spec.loader.exec_module(module)
        return module

    def test_markers_are_the_known_gates(self):
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertEqual(sorted(set(re.findall(r"# gate: ([a-z-]+)$", source, re.M))), sorted(GATES))

    def test_every_gate_is_load_bearing(self):
        good = self.line("bug-fix", "tests")
        fixtures = {
            "one-line": lambda m: self.check(self.brief(good + "\n" + good + "\n", name="m1"), m),
            "none-reason": lambda m: self.check(self.brief(ps.NONE_ABSENT + "\n", name="m2"), m),
            "recompute": lambda m: self.check(self.brief(good.replace("bug-fix.md", "feature.md") + "\n",
                                                         name="m3"), m),
            "task-kind": lambda m: self.check(self.brief(good + "\n", "review", name="m4"), m),
            "purpose-count": lambda m: self.line("reframe", "verify-skill-create", module=m),
            "cap": lambda m: self.line("bug-fix", module=m),
        }
        self.assertEqual(sorted(fixtures), sorted(GATES))
        cap_line = "Cap: 4 files, 32768 bytes."
        for gate in GATES:
            with self.subTest(gate=gate):
                if gate == "cap":
                    self.edit_controller(lambda t: t.replace(cap_line, "Cap: 1 files, 32768 bytes."))
                try:
                    try:
                        original = fixtures[gate](ps)
                    except ps.Refusal as exc:
                        original = exc
                    self.assertTrue(original, "the fixture for %s must fail with the gate in place" % gate)
                    mutated = fixtures[gate](self.mutant(gate))
                    self.assertFalse(isinstance(mutated, list) and mutated,
                                     "with gate %s disabled its fixture still failed: %s" % (gate, mutated))
                finally:
                    if gate == "cap":
                        self.edit_controller(lambda t: t.replace("Cap: 1 files, 32768 bytes.", cap_line))


REFERENCES = SKILL_DIR / "references"
# The Method experiment's names; none may come back (pstack purpose routing retired it).
RETIRED = ("method-eligible", "method-arm", "method-review-of", "method-metrics", "method-host.json", "method-repos",
           "method-paused", "Review method")


class ReferenceTest(unittest.TestCase):
    def test_brief_template_has_one_pstack_line(self):
        """T6"""
        text = (REFERENCES / "brief.md").read_text(encoding="utf-8")
        worker = text[text.index("You are the execution worker for task <id>"):text.index("## Reviewer brief")]
        reviewer = text[text.index("## Reviewer brief"):]
        for name, block in (("worker", worker), ("reviewer", reviewer)):
            with self.subTest(block=name):
                self.assertEqual(len(re.findall(r"^Pstack: ", block, re.M)), 1)
        self.assertIn("Pstack: <the exact output of scripts/pstack_skills.py line for this task's purposes", worker)
        self.assertIn("Pstack: <the exact output of scripts/pstack_skills.py line --purpose review>", reviewer)
        self.assertIn("task skills and the files the Pstack line names;", " ".join(worker.split()))
        for label in ("Method", "Writable", "Tests", "Review method"):
            with self.subTest(label=label):
                self.assertNotRegex(text, r"(?m)^%s: " % label)
        grants = re.findall(r"(?m)^Grants: .*$", text)
        self.assertEqual(len(grants), 1)
        self.assertNotIn("method", grants[0].lower())
        self.assertIn('"push <exact branch name>" and "sub-agents"', grants[0])

    def test_dispatch_and_procedures_use_the_helper(self):
        """T7"""
        dispatch = (REFERENCES / "dispatch.md").read_text(encoding="utf-8")
        section = dispatch[dispatch.index("### Pstack skills in briefs\n"):]
        section = " ".join(section[:section.index("\n### ", 5)].split())
        self.assertIn("pstack_skills.py line --purpose <p> [--purpose <c>]", section)
        self.assertIn("pstack_skills.py check --brief <brief file>", section)
        self.assertIn("cos/CONTROLLER.md", section)
        self.assertNotIn("Method routing", dispatch)
        procedures = " ".join((REFERENCES / "procedures.md").read_text(encoding="utf-8").split())
        self.assertIn('(dispatch.md, "Pstack skills in briefs")', procedures)
        self.assertIn("`pstack_skills.py check --brief` passes before launch", procedures)

    def test_experiment_tokens_are_gone(self):
        """T8: scans the CoS sources and pstack cos/; positive control finds today's names"""
        files = [SKILL_DIR / "SKILL.md", REPO / "cookbooks/claude-code/chief-of-staff-skill.rb", PSTACK / "VENDOR.md"]
        files += sorted(REFERENCES.glob("*.md")) + sorted((PSTACK / "cos").glob("*.md"))
        files += [p for p in sorted(HERE.glob("*.py")) if p.name != Path(__file__).name]
        self.assertGreater(len(files), 30)
        found = {}
        for path in files:
            text = path.read_text(encoding="utf-8")
            for token in RETIRED:
                if token in text:
                    found.setdefault(str(path.relative_to(REPO)), []).append(token)
        self.assertEqual(found, {})
        # Positive control: the same scan sees the names that replaced them.
        brief = (REFERENCES / "brief.md").read_text(encoding="utf-8")
        dispatch = (REFERENCES / "dispatch.md").read_text(encoding="utf-8")
        self.assertIn("Pstack:", brief)
        self.assertIn("pstack_skills.py", dispatch)


if __name__ == "__main__":
    unittest.main()
