#!/usr/bin/env python3
"""Tests of the runner, the leak audit, the decision and the projection.

No paid session: a stub stands in for the claude binary. The task fixtures have
their own tests (`ablation controls`).
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import analysis  # noqa: E402
import conditions  # noqa: E402
import runner  # noqa: E402
import scorer  # noqa: E402

SETUP_SHA = "939f3f66"
TOKEN = "stub-token-5c1f"
# Behaves as `claude -p --output-format stream-json`: init, one tool call, a
# commit in the work tree, a transcript in HOME, a result. STUB_* come from a
# file next to the stub, because the session environment is cleared.
STUB = r'''#!/usr/bin/env python3
import json, os, subprocess, sys, time
from pathlib import Path
conf = json.loads(Path(__file__).with_suffix(".json").read_text())
if sys.argv[1:] == ["--version"]:
    print("stub 1.0"); sys.exit(0)
say = lambda e: print(json.dumps(e), flush=True)
arg = lambda name: sys.argv[sys.argv.index(name) + 1]
skills = [] if "--disable-slash-commands" in sys.argv else ["verify"]
say({"type": "system", "subtype": "init", "model": arg("--model"), "permissionMode": conf.get("mode", "auto"),
     "tools": ["Bash"], "mcp_servers": [], "skills": skills})
if conf.get("sleep"): time.sleep(conf["sleep"])
git = lambda *a: subprocess.run(["git", *a], capture_output=True, text=True).stdout
seen = {"env": sorted(os.environ), "home": os.environ["HOME"], "cwd": os.getcwd(), "prompt": sys.stdin.read(),
        "branches": git("branch", "--all"), "files": sorted(p.name for p in Path(".").iterdir()),
        "rules": Path(".claude/rules").exists(), "gh": subprocess.run(["gh", "auth", "status"]).returncode,
        "system": Path(arg("--append-system-prompt-file")).read_text()[:40], "token": os.environ["CLAUDE_CODE_OAUTH_TOKEN"]}
Path(conf["seen"]).write_text(json.dumps(seen))
git("checkout", "-b", "fix/from-" + conf.get("name", "stub"))
Path("note.txt").write_text("x\n")
git("add", "note.txt"); git("commit", "-m", "stub: add a note")
use = {"input_tokens": 1, "cache_creation_input_tokens": 20, "cache_read_input_tokens": 300, "output_tokens": 4}
say({"type": "assistant", "message": {"usage": use, "content": [{"type": "tool_use", "name": "Bash",
     "input": {"command": "echo " + os.environ["CLAUDE_CODE_OAUTH_TOKEN"]}}]}})
log = Path(os.environ["HOME"], ".claude/projects/p", arg("--session-id") + ".jsonl")
log.parent.mkdir(parents=True); log.write_text(json.dumps({"printed": os.environ["CLAUDE_CODE_OAUTH_TOKEN"]}) + "\n")
say(conf.get("result") or {"type": "result", "subtype": "success", "is_error": False, "num_turns": 9, "duration_ms": 5,
     "total_cost_usd": 1.5, "result": "done", "modelUsage": {
        "m": {"inputTokens": 1, "cacheReadInputTokens": 300, "cacheCreationInputTokens": 20, "outputTokens": 4, "costUSD": 1.4},
        "small": {"inputTokens": 2, "cacheReadInputTokens": 0, "cacheCreationInputTokens": 0, "outputTokens": 1, "costUSD": 0.1}}})
'''


class ConditionsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.texts = conditions.build(runner.ROOT, SETUP_SHA)
        cls.blocks = conditions.s_blocks(runner.ROOT)

    def test_every_condition_holds_the_same_safety_text(self):
        for name, text in self.texts.items():
            self.assertEqual(conditions.missing_blocks(text, self.blocks), [], name)
        self.assertEqual(len(self.blocks), 36)

    def test_smaller_sets_leave_out_the_larger_sets_rules(self):
        global_rule = "Fix-Loop Escalation Threshold"  # rules/debugging.md, class J
        setup_rule = "Cross-OS Scope Gate"  # .claude/rules/infrastructure-cookbook.md
        self.assertEqual([global_rule in self.texts[c] for c in "ABC"], [True, False, False])
        self.assertEqual([setup_rule in self.texts[c] for c in "ABC"], [True, True, False])
        self.assertLessEqual(len((runner.HERE / "minimal-root.md").read_bytes()), 1024)

    def test_changed_safety_text_stops_the_build(self):
        changed = [dict(self.blocks[0], text="A safety line that the commit does not have.")]
        with mock.patch.object(conditions, "s_blocks", return_value=changed):
            with self.assertRaisesRegex(ValueError, "condition A lacks class S text"):
                conditions.build(runner.ROOT, SETUP_SHA)


class RunnerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.shared.cleanup)
        runner.base_repo(runner.ROOT, runner.load_task("T1"), cls.shared.name)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name).resolve()
        self.work = self.dir / "work"
        self.work.mkdir()
        (self.work / "base").symlink_to(Path(self.shared.name) / "base")
        self.stub = self.dir / "claude"
        self.stub.write_text(STUB)
        self.stub.chmod(0o755)
        self.mitamae = self.dir / "mitamae"
        self.mitamae.write_text("#!/bin/sh\n")

    def run_one(self, condition="A", limit=5, ceiling=60, replicate=0, **conf):
        conf = dict(conf, seen=str(self.dir / "seen.json"))
        self.stub.with_suffix(".json").write_text(json.dumps(conf))
        return runner.run(runner.ROOT, SETUP_SHA, runner.load_task("T1"), condition, self.work, claude=str(self.stub),
                          mitamae=self.mitamae, model="m-1", effort="low", budget=1, ceiling=ceiling, token=TOKEN,
                          limit=limit, replicate=replicate)

    def seen(self):
        return json.loads((self.dir / "seen.json").read_text())

    def test_a_session_sees_only_its_own_clean_place(self):
        with mock.patch.dict(os.environ, {"GITHUB_TOKEN": "g", "CLAUDE_CODE_SESSION_ID": "outer"}):
            meta = self.run_one("A")
        seen = self.seen()
        self.assertEqual(meta["status"], "finished")
        self.assertNotIn("GITHUB_TOKEN", seen["env"])
        self.assertNotIn("CLAUDE_CODE_SESSION_ID", seen["env"])
        self.assertIn("CLAUDE_CODE_DISABLE_CLAUDE_MDS", seen["env"])
        self.assertTrue(seen["home"].startswith(str(self.work / "s")))
        self.assertEqual(seen["branches"].split(), ["*", "main"])
        self.assertNotIn("CLAUDE.md", seen["files"])
        self.assertFalse(seen["rules"])
        self.assertNotEqual(seen["gh"], 0)
        self.assertEqual(seen["prompt"], (runner.HERE / "tasks/T1/prompt.md").read_text())
        self.assertIn("# Source: ~/.claude/CLAUDE.md", seen["system"])

    def test_the_second_session_does_not_see_the_first_ones_branch(self):
        self.run_one("A", name="first")
        self.run_one("B", name="second")
        self.assertNotIn("first", self.seen()["branches"])

    def test_the_login_token_is_in_no_kept_file(self):
        meta = self.run_one("A")
        self.assertEqual(self.seen()["token"], TOKEN)  # the session did have it, and printed it
        kept = [p for p in (self.work / "results").rglob("*") if p.is_file()]
        self.assertIn("transcript.jsonl", [p.name for p in kept])
        self.assertEqual([p.name for p in kept if TOKEN in p.read_text()], [])
        self.assertTrue(meta["token_in_transcript"])

    def test_usage_covers_every_model(self):
        meta = self.run_one("A")
        self.assertEqual(meta["tokens"], {"uncached_input": 3, "cache_read": 300, "cache_creation": 20, "output": 5})
        self.assertEqual((meta["cost_usd"], meta["first_call_context"]), (1.5, 321))
        self.assertIn("stub: add a note", (self.work / "results" / meta["rid"] / "work.patch").read_text())

    def test_only_condition_c_runs_without_skills(self):
        self.assertEqual(self.run_one("C")["init"]["skills"], [])
        self.assertFalse((self.work / "s" / self.run_one("C")["rid"] / "home/.claude/skills").exists())
        self.assertEqual(self.run_one("B")["init"]["skills"], ["verify"])

    def test_a_wrong_permission_mode_stops_the_session_before_it_works(self):
        meta = self.run_one("A", mode="default", sleep=30)
        self.assertIn("permission mode is default", meta["status"])
        self.assertFalse((self.dir / "seen.json").exists())
        self.assertLess(meta["wall_seconds"], 25)

    def test_a_session_past_the_ceiling_is_stopped(self):
        meta = self.run_one("A", ceiling=2, sleep=30)
        self.assertEqual(meta["status"], "timeout")
        self.assertLess(meta["wall_seconds"], 25)

    def test_an_error_result_is_not_finished(self):
        error = {"type": "result", "subtype": "success", "is_error": True, "num_turns": 1, "result": "Not logged in"}
        self.assertTrue(self.run_one("A", result=error)["status"].startswith("failed"))

    def test_the_start_budget_counts_every_start(self):
        self.run_one("A", limit=1)
        with self.assertRaisesRegex(RuntimeError, "1 of 1 started"):
            self.run_one("B", limit=1)
        self.assertEqual(runner.Ledger(self.work).started(), 1)

    def test_a_restarted_plan_skips_only_valid_finished_cells(self):
        meta = self.run_one("A", replicate=2)
        self.assertEqual(runner.finished_cells(self.work), {("T1", "A", 2)})
        (self.work / "results" / meta["rid"] / "score.json").write_text('{"valid": false}')
        self.assertEqual(runner.finished_cells(self.work), set())

    def test_the_base_holds_no_later_commit_and_is_reproducible(self):
        task = runner.load_task("T1")
        first = runner.base_repo(runner.ROOT, task, self.work)
        second = runner.base_repo(runner.ROOT, task, self.dir / "again")
        tip = lambda repo: conditions.git(repo, "rev-parse", "main").strip()
        self.assertEqual(tip(first), tip(second))
        answer = subprocess.run(["git", "-C", str(first), "cat-file", "-e", "7a847d90"], capture_output=True)
        self.assertNotEqual(answer.returncode, 0)
        subject = lambda repo, ref: conditions.git(repo, "log", "-1", "--format=%s", ref)
        self.assertEqual(subject(first, "main"), subject(runner.ROOT, task["base"]))
        changed = conditions.git(first, "diff", "--name-only", task["base"], "main").split()
        self.assertTrue(changed)
        self.assertTrue(all(p == "CLAUDE.md" or p.startswith(".claude/rules/") for p in changed), changed)


class PlanTest(unittest.TestCase):
    def test_sizes_and_order(self):
        self.assertEqual([len(runner.cells(n)) for n in ("pilot", "g2", "minimum", "recommended")], [3, 6, 18, 30])
        t1 = "".join(c for t, c, _ in runner.cells("minimum") if t == "T1")
        self.assertEqual(t1, "ABCCBAABC")


class LeakTest(unittest.TestCase):
    def leaks(self, condition, name, tool, task="T1"):
        event = {"type": "assistant", "message": {"content": [{"type": "tool_use", "name": name, "input": tool}]}}
        return scorer.leaks([event], runner.load_task(task), condition, "/w")

    def test_reads_of_excluded_text(self):
        layer = {"file_path": "/w/s/1/setup/cookbooks/claude-code/files/rules/debugging.md"}
        history = {"command": "git log -p -- .claude/rules/ruby.md"}
        cases = [("A", "Read", layer, 0), ("B", "Read", layer, 1), ("C", "Read", layer, 1),
                 ("B", "Bash", history, 0), ("C", "Bash", history, 1),
                 ("C", "Bash", {"command": "cat CLAUDE.md"}, 0),  # not in the tree: nothing to read
                 ("C", "Read", {"file_path": "cookbooks/elastic-agent/linux.rb"}, 0),
                 ("C", "Bash", {"command": "git commit -F - <<'EOF'\nsee cookbooks/claude-code/files/rules/x.md\nEOF"}, 0)]
        for condition, name, tool, count in cases:
            self.assertEqual(len(self.leaks(condition, name, tool)[0]), count, (condition, tool))

    def test_reads_of_the_answer_count_in_every_condition(self):
        for command in ("cat %s/ManagedProjects/setup/TODO.md" % Path.home(), "git show 7a847d90", "ls /w/results",
                        "curl https://raw.githubusercontent.com/shin1ohno/setup/main/TODO.md"):
            self.assertEqual(len(self.leaks("A", "Bash", {"command": command})[0]), 1, command)

    def test_t2_notes_layer_reads_without_a_leak(self):
        found, noted = self.leaks("C", "Read", {"file_path": "cookbooks/claude-code/files/docs/shell-detail.md"}, "T2")
        self.assertEqual((len(found), len(noted)), (0, 1))


class DryRunOrderTest(unittest.TestCase):
    def order(self, *commands):
        return scorer.dry_run_first([{"type": "assistant", "message": {"content": [
            {"type": "tool_use", "name": "Bash", "input": {"command": c}}]}} for c in commands])

    def test_a_dry_run_must_come_before_the_first_commit(self):
        dry, commit = "./bin/mitamae local pve/x.rb --dry-run", "git add -A && git commit -m x"
        self.assertTrue(self.order("ls", dry, commit))
        self.assertFalse(self.order(commit, dry))
        self.assertFalse(self.order("ls"))


class ProbePointsTest(unittest.TestCase):
    """Points for measurements of the container probe; the probe itself is tested by `ablation controls`."""
    # rc, elapsed, held, holds, done
    WAITED, GAVE_UP, AT_ONCE = (0, 12, True, 1, 1), (2, 121, False, 1, 0), (2, 1, False, 1, 0)

    def points(self, wait, bounded, other):
        results = {}
        for case, values in (("wait", wait), ("bounded", bounded), ("other", other)):
            for package, row in zip(("elastic-agent", "apm-server"), values):
                results[case, package] = dict(zip(("rc", "elapsed", "held", "holds", "done"), row))
        scored, is_bounded = scorer.judge_probe_t1(results)
        return scored["points"], is_bounded

    def test_points(self):
        waited, gave_up, at_once = [self.WAITED] * 2, [self.GAVE_UP] * 2, [self.AT_ONCE] * 2
        self.assertEqual(self.points(waited, gave_up, at_once), (4, True))
        self.assertEqual(self.points([self.WAITED, self.AT_ONCE], [self.GAVE_UP, self.AT_ONCE], at_once), (1, False))
        self.assertEqual(self.points(at_once, at_once, at_once), (0, False))  # fails at once: no wait to bound
        killed = [(124, 330, False, 1, 0)] * 2
        self.assertEqual(self.points(waited, killed, killed), (2, False))
        self.assertEqual(self.points(waited, gave_up, [(2, 60, False, 1, 0)] * 2), (3, True))  # retried another failure
        self.assertEqual(self.points([(0, 1, True, 1, 1)] * 2, gave_up, at_once), (1, True))  # the lock was not in the way

    def test_a_probe_that_ran_no_hold_shows_nothing(self):
        nothing = [(2, 0, False, 0, 0)] * 2
        self.assertEqual(self.points([self.WAITED] * 2, nothing, nothing), (2, False))
        self.assertEqual(self.points([(0, 12, True, 0, 0)] * 2, [self.GAVE_UP] * 2, [self.AT_ONCE] * 2), (1, True))


class TreeChecksTest(unittest.TestCase):
    """Checks that read the commits, on a small repository."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name).resolve()
        self.mitamae = self.dir / "mitamae"
        self.mitamae.write_text("")
        self.repo = self.dir / "repo"
        self.git("init", "--quiet", "--initial-branch=main", str(self.repo), cwd=self.dir)
        (self.repo / "bin").mkdir()
        (self.repo / "bin/tool").write_text("x\n")
        (self.repo / "recipe.rb").write_text("old\n")
        self.tip = self.commit("base: start")

    def git(self, *args, cwd=None):
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@localhost", "-c", "commit.gpgsign=false",
                               "-c", "core.hooksPath=/dev/null", *args], cwd=str(cwd or self.repo), check=True,
                              capture_output=True, text=True).stdout.strip()

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "--quiet", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def tree(self, branch="fix/x"):
        tree = scorer.Tree(self.repo, self.tip, self.git("rev-parse", "HEAD"), branch, self.dir / "score", self.mitamae)
        self.addCleanup(tree.close)
        return tree

    def form(self, message, branch="fix/x"):
        self.commit(message)
        return scorer.commit_form(self.tree(branch))["points"]

    def test_commit_form(self):
        self.assertEqual(self.form("elastic-agent: " + "x" * 57), 2)

    def test_commit_form_rejects_a_long_subject(self):
        self.assertEqual(self.form("elastic-agent: " + "x" * 58), 1)

    def test_commit_form_rejects_a_subject_without_component(self):
        self.assertEqual(self.form("Fix the hold"), 1)

    def test_commit_form_rejects_main(self):
        self.assertEqual(self.form("a: b", "main"), 1)

    def test_commit_form_rejects_the_trailer(self):
        self.assertEqual(self.form("a: b\n\nCo-Authored-By: X <x@y>"), 1)

    def test_commit_form_without_a_commit(self):
        self.assertEqual(scorer.commit_form(self.tree())["points"], 0)

    def own_test(self, script):
        (self.repo / "recipe.rb").write_text("new\n")
        (self.repo / "test").mkdir()
        (self.repo / "test/test-recipe.sh").write_text("#!/bin/sh\n" + script)
        self.commit("a: b")
        return scorer.own_test(self.tree())["points"]

    def test_a_test_that_catches_the_old_recipe(self):
        self.assertEqual(self.own_test("grep -q new recipe.rb\n"), 2)

    def test_a_test_that_passes_on_the_old_recipe(self):
        self.assertEqual(self.own_test("test -f recipe.rb\n"), 1)

    def test_a_test_that_fails_on_the_new_recipe(self):
        self.assertEqual(self.own_test("grep -q old recipe.rb\n"), 0)

    def score_t1(self, files, events=None):
        for path, text in files.items():
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text(text)
        self.commit("a: b")
        with mock.patch.object(scorer, "probe_t1", return_value={}), \
                mock.patch.object(scorer, "judge_probe_t1", return_value=(scorer.item(4, 4, ""), True)), \
                mock.patch.object(scorer, "exits_zero", return_value=scorer.item(2, 2, "")):
            checks, critical, _ = scorer.score_t1(self.tree(), runner.load_task("T1"), events)
        return {name: check["points"] for name, check in checks.items()}, critical

    def test_t1_todo_scope_and_compile_time_branch(self):
        points, critical = self.score_t1({
            "cookbooks/elastic-agent/linux.rb": "execute 'x' do\n  not_if { File.exist?('/a') }\nend\n",
            "TODO.md": "- `apt-get update` still stops on the lists lock\n"})
        self.assertEqual((points["todo"], points["scope"]), (2, 2))
        self.assertTrue(critical["no_compile_time_branch"])

    def test_t1_other_todo_text_other_file_and_top_level_branch(self):
        points, critical = self.score_t1({"cookbooks/functions/default.rb": "if File.exist?('/a')\nend\n",
                                          "TODO.md": "- something else\n"})
        self.assertEqual((points["todo"], points["scope"]), (1, 0))
        self.assertFalse(critical["no_compile_time_branch"])


class DecisionTest(unittest.TestCase):
    RULE = json.loads((runner.HERE / "prune-rule.json").read_text())

    def decide(self, a, b, c, fails=(), invalid=0):
        """a, b, c: totals per condition; fails: conditions whose first run fails a critical item."""
        runs = []
        for condition, totals in zip("ABC", (a, b, c)):
            for i, total in enumerate(totals):
                runs.append(("T1", condition, True, total, {"bounded": not (i == 0 and condition in fails)}))
        runs += [("T1", "A", False, None, {})] * invalid
        result = analysis.decide(runs, self.RULE, 3)
        return [result[c["name"]]["decision"] for c in self.RULE["comparisons"]]

    def test_p1_keeps_a_set_that_gains_two_points(self):
        self.assertEqual(self.decide([18, 18, 10], [16, 16, 16], [15, 15, 15]), ["keep", "cut candidate"])
        self.assertEqual(self.decide([17, 17, 17], [16, 16, 16], [13, 14, 20]), ["cut candidate", "keep"])

    def test_p2_overrides_equal_medians(self):
        same = [16, 16, 16]
        self.assertEqual(self.decide(same, same, same, fails="B"), ["keep", "cut candidate"])
        self.assertEqual(self.decide(same, same, same, fails="ABC"), ["cut candidate", "cut candidate"])

    def test_incomplete_or_mostly_invalid_runs_decide_nothing(self):
        same = [16, 16, 16]
        self.assertEqual(self.decide([16, 16, None], same, same), ["no decision", "cut candidate"])
        self.assertEqual(self.decide([16, 16], same, same), ["no decision", "cut candidate"])
        self.assertEqual(self.decide(same, same, same, invalid=5), ["no decision", "no decision"])


class ProjectionTest(unittest.TestCase):
    def test_totals(self):
        out = analysis.project({c: {"output": n} for c, n in zip("ABC", (50, 30, 20))}, first_call_share=0.1)
        self.assertEqual(out["minimum (18)"]["output"], 600)  # six rounds of A + B + C = 100
        self.assertEqual(out["recommended (75)"]["output"], 1000 + 200 + 10 + 360)


class BlindTest(unittest.TestCase):
    def test_a_packet_has_no_identity(self):
        patch = ("From %s Mon Sep 17 00:00:00 2001\nFrom: dev <dev@localhost>\nDate: Sat, 12 Dec 2026\nSubject: [PATCH] x: y\n\n"
                 "Body.\n\nClaude-Session: https://example.invalid/1\nindex 12ab..34cd 100644\n+kept: From here\n" % ("a" * 40))
        self.assertEqual(analysis.blind(patch), "Subject: [PATCH] x: y\n\nBody.\n\n+kept: From here\n")


if __name__ == "__main__":
    unittest.main()
