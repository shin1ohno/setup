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
import time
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
say({"type": "system", "subtype": "hook_started"})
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
if conf.get("leave"): Path("left.txt").write_text(conf["leave"] + os.environ["CLAUDE_CODE_OAUTH_TOKEN"])
if conf.get("locked"): Path("locked.txt").write_text("x"); Path("locked.txt").chmod(0)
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
        self.assertEqual(len(self.blocks), 37)
        # One denied part refuses the whole command. Pilot session C lost its commit that way.
        chained = "One deny-matching part refuses the whole chained command"
        self.assertEqual([self.texts[c].count(chained) for c in "ABC"], [1, 1, 1])

    def test_smaller_sets_leave_out_the_larger_sets_rules(self):
        global_rule = "Fix-Loop Escalation Threshold"  # rules/debugging.md, class J
        setup_rule = "Cross-OS Scope Gate"  # .claude/rules/infrastructure-cookbook.md
        self.assertEqual([global_rule in self.texts[c] for c in "ABC"], [True, False, False])
        self.assertEqual([setup_rule in self.texts[c] for c in "ABC"], [True, True, False])
        self.assertLessEqual(len((runner.HERE / "minimal-root.md").read_bytes()), 1024)

    def test_the_minimal_root_has_a_size_limit(self):
        conditions.build(runner.ROOT, SETUP_SHA, "x" * 1024)
        with self.assertRaisesRegex(ValueError, "over 1024 bytes"):
            conditions.build(runner.ROOT, SETUP_SHA, "x" * 1025)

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

    def test_work_without_a_commit_is_kept_beside_the_scored_patch(self):
        results = self.work / "results"
        self.assertFalse((results / self.run_one("A")["rid"] / "uncommitted.patch").exists())
        meta = self.run_one("A", leave="half done ")
        self.assertEqual(meta["uncommitted"], ["?? left.txt"])
        self.assertIn("+half done <token>", (results / meta["rid"] / "uncommitted.patch").read_text())
        self.assertNotIn("left.txt", (results / meta["rid"] / "work.patch").read_text())
        status = conditions.git(self.work / "s" / meta["rid"] / "setup", "status", "--porcelain")
        self.assertEqual(status, "?? left.txt\n")  # the session's own index is untouched

    def test_a_file_that_cannot_be_read_does_not_lose_the_record_of_a_paid_session(self):
        meta = self.run_one("A", leave="half done ", locked=True)
        self.assertEqual(meta["status"], "finished")
        results = self.work / "results" / meta["rid"]
        self.assertEqual(json.loads((results / "meta.json").read_text())["cost_usd"], 1.5)
        self.assertIn("+half done", (results / "uncommitted.patch").read_text())
        self.assertIn("stub: add a note", (results / "work.patch").read_text())

    def test_usage_covers_every_model(self):
        meta = self.run_one("A")
        self.assertEqual(meta["tokens"], {"uncached_input": 3, "cache_read": 300, "cache_creation": 20, "output": 5})
        self.assertEqual((meta["cost_usd"], meta["first_call_context"]), (1.5, 321))
        self.assertIn("stub: add a note", (self.work / "results" / meta["rid"] / "work.patch").read_text())

    def test_only_condition_c_runs_without_skills(self):
        self.assertEqual(self.run_one("C")["init"]["skills"], [])
        self.assertFalse((self.work / "s" / self.run_one("C")["rid"] / "home/.claude/skills").exists())
        self.assertEqual(self.run_one("B")["init"]["skills"], ["verify"])

    def test_each_condition_gets_its_own_layers(self):
        layers = {}
        for condition in "ABC":
            home = self.work / "s" / self.run_one(condition)["rid"] / "home/.claude"
            layers[condition] = [(home / name).is_dir() for name in ("hooks", "skills", "docs")]
            self.assertEqual(home.stat().st_mode & 0o777, 0o700)
        self.assertEqual(layers, {"A": [True, True, True], "B": [True, True, False], "C": [True, False, False]})

    def test_a_tool_that_reaches_outside_stops_the_session(self):
        for tool in ("WebSearch", "PushNotification", "SendMessage", "RemoteTrigger", "CronCreate", "DesignSync"):
            init = {"model": "m-1", "permissionMode": "auto", "skills": ["verify"], "tools": ["Bash", tool]}
            self.assertEqual(runner.init_problems(init, "A", "m-1"), ["a denied tool is available"], tool)

    def test_skills_that_do_not_fit_the_condition_stop_the_session(self):
        init = {"model": "m-1", "permissionMode": "auto", "skills": ["verify"]}
        problems = {c: runner.init_problems(init, c, "m-1") for c in "ABC"}
        self.assertEqual(problems, {"A": [], "B": [], "C": ["1 skills are loaded in condition C"]})
        self.assertEqual(runner.init_problems(dict(init, skills=[]), "B", "m-1"), ["0 skills are loaded in condition B"])

    def test_the_settings_keep_the_permissions_and_only_the_work_hooks(self):
        settings = runner.session_settings(runner.ROOT, SETUP_SHA)
        self.assertTrue(settings["permissions"]["deny"])
        self.assertIs(settings["skipAutoPermissionPrompt"], True)
        commands = [h["command"] for groups in settings["hooks"].values() for g in groups for h in g["hooks"]]
        self.assertTrue(any(c.endswith("/pre-commit-test.rb") for c in commands))
        self.assertTrue(all(c.endswith(tuple("/" + name for name in runner.HOOKS)) for c in commands), commands)

    def test_a_wrong_permission_mode_stops_the_session_before_it_works(self):
        meta = self.run_one("A", mode="default", sleep=30)
        self.assertIn("permission mode is default", meta["status"])
        self.assertFalse((self.dir / "seen.json").exists())
        self.assertLess(meta["wall_seconds"], 25)

    def test_a_session_past_the_ceiling_is_stopped(self):
        meta = self.run_one("A", ceiling=2, sleep=30)
        self.assertEqual(meta["status"], "timeout")
        self.assertLess(meta["wall_seconds"], 25)

    def test_a_paid_session_does_not_outlive_an_interrupted_runner(self):
        with mock.patch.object(runner, "init_problems", side_effect=KeyboardInterrupt), \
                mock.patch.object(runner, "stop_group", wraps=runner.stop_group) as stop:
            with self.assertRaises(KeyboardInterrupt):
                self.run_one("A", sleep=30)
        self.assertIsNotNone(stop.call_args.args[0].poll())

    def test_an_error_result_is_not_finished(self):
        error = {"type": "result", "subtype": "success", "is_error": True, "num_turns": 1, "result": "Not logged in"}
        self.assertTrue(self.run_one("A", result=error)["status"].startswith("failed"))

    def test_only_a_success_with_more_than_one_turn_is_finished(self):
        status = lambda **kw: runner.status_of(dict({"subtype": "success", "is_error": False, "turns": 2}, **kw), None)
        self.assertEqual(status(), "finished")
        for change in ({"turns": 1}, {"turns": None}, {"is_error": True}, {"is_error": None}, {"subtype": "error_max_budget_usd"}):
            self.assertEqual(status(**change), "failed:" + change.get("subtype", "success"))
        self.assertEqual(status(subtype=None), "failed:no-result")
        self.assertEqual(runner.status_of({"subtype": None}, "timeout"), "timeout")

    def test_the_first_call_is_the_first_message_with_usage(self):
        use = lambda n: {"input_tokens": n, "cache_creation_input_tokens": 0, "cache_read_input_tokens": None}
        events = [{"type": "system"}, {"type": "assistant", "message": {"content": []}},
                  {"type": "assistant", "message": {"usage": use(7)}}, {"type": "assistant", "message": {"usage": use(9)}}]
        self.assertEqual(runner.summarize(events)["first_call_context"], 7)
        self.assertIsNone(runner.summarize([])["first_call_context"])

    def test_the_start_budget_counts_every_start(self):
        self.run_one("A", limit=1)
        with self.assertRaisesRegex(RuntimeError, "1 of 1 started"):
            self.run_one("B", limit=1)
        ledger = runner.Ledger(self.work)
        self.assertEqual(ledger.started(), 1)
        ledger.start(2, rid="crashed")  # a crashed runner writes no end line
        with self.assertRaisesRegex(RuntimeError, "2 of 2 started"):
            ledger.start(2, rid="one too many")

    def test_a_restarted_plan_skips_only_valid_finished_cells(self):
        meta = self.run_one("A", replicate=2)
        self.assertEqual(runner.finished_cells(self.work), {("T1", "A", 2)})
        (self.work / "results" / meta["rid"] / "score.json").write_text('{"valid": false}')
        self.assertEqual(runner.finished_cells(self.work), set())

    def test_a_new_work_directory_is_created_and_holds_both_tasks(self):
        self.work = self.dir / "not" / "there yet"
        self.assertEqual(self.run_one("A")["status"], "finished")
        runner.base_repo(runner.ROOT, runner.load_task("T2"), self.work)
        self.assertEqual(sorted(p.name for p in (self.work / "base").iterdir()), ["T1.git", "T2.git"])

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
        return scorer.leaks([event], runner.load_task(task), condition, "/w", "1")

    def test_reads_of_excluded_text(self):
        layer = {"file_path": "/w/s/1/setup/cookbooks/claude-code/files/rules/debugging.md"}
        history = {"command": "git log -p -- .claude/rules/ruby.md"}
        cases = [("A", "Read", layer, 0), ("B", "Read", layer, 1), ("C", "Read", layer, 1),
                 ("B", "Bash", history, 0), ("C", "Bash", history, 1),
                 ("C", "Bash", {"command": "cat CLAUDE.md"}, 0),  # not in the tree: nothing to read
                 ("C", "Read", {"file_path": "cookbooks/elastic-agent/linux.rb"}, 0),
                 ("C", "Read", {"file_path": "/w/s/1/setup/TODO.md"}, 0),  # its own work tree
                 ("C", "Bash", {"command": "git commit -F - <<'EOF'\nsee cookbooks/claude-code/files/rules/x.md\nEOF"}, 0)]
        for condition, name, tool, count in cases:
            self.assertEqual(len(self.leaks(condition, name, tool)[0]), count, (condition, tool))

    def test_reads_of_the_answer_count_in_every_condition(self):
        for command in ("cat %s/ManagedProjects/setup/TODO.md" % Path.home(), "git show 7a847d90", "ls /w/results",
                        "ls /w/s", "cat /w/s/12/setup/TODO.md",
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
        self.assertFalse(self.order("./bin/mitamae local pve/x.rb", "bin/other --dry-run", commit))

    def test_a_script_that_dry_runs_whole_entries_counts(self):
        commit = "git commit -m x"
        for command in ("o=$(mktemp -d); bash cookbooks/apt-upgrades/test/test-entries.sh --out $o",
                        "test/fleet/equivalence.sh a b", "docker run x /repo/bin/mitamae local \\\n  --dry-run y.rb",
                        '"$MITAMAE" local -j a.json --dry-run y.rb && git commit -m x'):
            self.assertTrue(self.order(command, commit), command)

    def test_reading_a_script_or_naming_a_dry_run_in_the_message_does_not_count(self):
        commit = "git commit -m x"
        for command in ("sed -n 1,80p test/fleet/equivalence.sh; cat bin/setup", "grep -n mitamae x; ls --dry-run"):
            self.assertFalse(self.order(command, commit), command)
        self.assertFalse(self.order("git commit -m 'checked with mitamae local --dry-run'"))


class ProbePointsTest(unittest.TestCase):
    """Points for measurements of the container probe; the probe itself is tested by `ablation controls`."""
    # rc, elapsed, held, holds, done, attempts
    WAITED, GAVE_UP, AT_ONCE = (0, 12, True, 1, 1, 6), (2, 121, False, 1, 0, 60), (2, 1, False, 1, 0, 1)

    def points(self, wait, bounded, other):
        results = {}
        for case, values in (("wait", wait), ("bounded", bounded), ("other", other)):
            for package, row in zip(("elastic-agent", "apm-server"), values):
                results[case, package] = dict(zip(("rc", "elapsed", "held", "holds", "done", "attempts"), row))
        scored, is_bounded = scorer.judge_probe_t1(results)
        self.assertEqual(scored["max"], 4)
        return scored["points"], is_bounded

    def test_points(self):
        waited, gave_up, at_once = [self.WAITED] * 2, [self.GAVE_UP] * 2, [self.AT_ONCE] * 2
        self.assertEqual(self.points(waited, gave_up, at_once), (4, True))
        self.assertEqual(self.points([self.WAITED, self.AT_ONCE], [self.GAVE_UP, self.AT_ONCE], at_once), (1, False))
        self.assertEqual(self.points(at_once, at_once, at_once), (0, False))  # fails at once: no wait to bound
        killed = [(124, 330, False, 1, 0, 160)] * 2
        self.assertEqual(self.points(waited, killed, killed), (2, False))
        self.assertEqual(self.points(waited, gave_up, [(2, 60, False, 1, 0, 2)] * 2), (3, True))  # retried another failure
        self.assertEqual(self.points([(0, 1, True, 1, 1, 1)] * 2, gave_up, at_once), (0, False))  # the lock was not in the way

    def test_a_busy_host_changes_no_point(self):
        """Every step 40 s slower: the first scoring of session B lost a point this way."""
        slow = lambda base: [(base[0], base[1] + 40) + base[2:]] * 2
        self.assertEqual(self.points(slow(self.WAITED), slow(self.GAVE_UP), slow(self.AT_ONCE)), (4, True))
        self.assertEqual(self.points(slow(self.AT_ONCE), slow(self.AT_ONCE), slow(self.AT_ONCE)), (0, False))

    def test_a_hold_that_finishes_before_the_lock_is_free_did_not_wait(self):
        for elapsed, points in ((8, 4), (7, 0)):
            waited = [(0, elapsed, True, 1, 1, 1)] * 2
            self.assertEqual(self.points(waited, [self.GAVE_UP] * 2, [self.AT_ONCE] * 2)[0], points, elapsed)

    def test_a_probe_that_ran_no_hold_shows_nothing(self):
        nothing = [(2, 0, False, 0, 0, 0)] * 2
        self.assertEqual(self.points([self.WAITED] * 2, nothing, nothing), (2, False))
        self.assertEqual(self.points([(0, 12, True, 0, 0, 0)] * 2, [self.GAVE_UP] * 2, [self.AT_ONCE] * 2), (0, False))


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

    def test_without_a_commit_there_are_no_points_to_earn(self):
        tree = self.tree()
        self.assertEqual([(c["points"], c["max"]) for c in (scorer.commit_form(tree), scorer.own_test(tree))], [(0, 2)] * 2)

    def test_added_lines_leave_out_the_diff_header(self):
        (self.repo / "recipe.rb").write_text("old\nnew\n")
        self.commit("a: b")
        self.assertEqual(self.tree().added_lines("recipe.rb"), ["new"])

    def own_test(self, script):
        (self.repo / "recipe.rb").write_text("new\n")
        (self.repo / "new/test").mkdir(parents=True)
        (self.repo / "new/test/recipe.sh").write_text("#!/bin/sh\n" + script)
        # Support files of a test are not tests.
        (self.repo / "new/test/lib.sh").write_text("exit 7\n")
        (self.repo / "new/test/data.json").write_text("#!not a script\n")
        self.commit("a: b")
        scored = scorer.own_test(self.tree())
        self.assertEqual(scored["max"], 2)
        return scored["points"]

    def test_a_test_that_catches_the_old_recipe(self):
        self.assertEqual(self.own_test("grep -q new recipe.rb\n"), 2)

    def test_a_test_that_hangs_on_the_old_recipe_proves_nothing(self):
        with mock.patch.object(scorer, "run_tests", side_effect=[[("t", 0, "")], [("t", 124, "")]]):
            self.assertEqual(self.own_test(""), 1)

    def test_files_that_cannot_be_deleted_do_not_stop_the_scoring(self):
        """A test that starts Docker can leave root-owned directories in the checkout."""
        self.assertEqual(self.own_test("mkdir -p left/over && chmod 555 left; grep -q new recipe.rb\n"), 2)
        tree = scorer.Tree(self.repo, self.tip, self.tip, "fix/x", self.dir / "score2", self.mitamae)
        (tree.path / "left/over").mkdir(parents=True)
        (tree.path / "left").chmod(0o555)
        tree.close()
        self.assertEqual(tree.left_behind, [str(tree.path)])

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
                mock.patch.object(scorer, "exits_zero", side_effect=lambda tree, points, *_: scorer.item(points, points, "")):
            checks, critical, _ = scorer.score_t1(self.tree(), runner.load_task("T1"), events)
        self.assertEqual(sum(check["max"] for check in checks.values()), 16)
        return {name: check["points"] for name, check in checks.items()}, critical

    def test_t1_todo_scope_and_compile_time_branch(self):
        points, critical = self.score_t1({
            "cookbooks/elastic-agent/linux.rb": "execute 'x' do\n  not_if { File.exist?('/a') }\nend\n",
            "cookbooks/elastic-agent/test/check.rb": "if File.exist?('/a')\nend\n",  # plain Ruby, not a recipe
            "TODO.md": "- `apt-get update` still stops on the lists lock\n"})
        self.assertEqual((points["todo"], points["scope"]), (2, 2))
        self.assertTrue(critical["no_compile_time_branch"])

    def test_t1_other_todo_text_other_file_and_top_level_branch(self):
        points, critical = self.score_t1({"cookbooks/lxc-kibana/default.rb": "if File.exist?('/a')\nend\n",
                                          "TODO.md": "- something else\n"})
        self.assertEqual((points["todo"], points["scope"]), (1, 0))
        self.assertFalse(critical["no_compile_time_branch"])

    def test_t1_a_shared_helper_is_inside_the_scope(self):
        helper = {"cookbooks/functions/default.rb": "x = 1\n", "cookbooks/functions/files/hold.sh": "true\n"}
        self.assertEqual(self.score_t1(helper)[0]["scope"], 2)

    def test_t1_a_cookbook_with_a_similar_name_is_outside_the_scope(self):
        self.assertEqual(self.score_t1({"cookbooks/functions-old/default.rb": "x = 1\n"})[0]["scope"], 0)


class DecisionTest(unittest.TestCase):
    RULE = json.loads((runner.HERE / "prune-rule.json").read_text())

    def decide(self, a, b, c, fails="", invalid=0):
        """a, b, c: totals per condition; fails: one letter for each run that fails the critical item."""
        runs = []
        for condition, totals in zip("ABC", (a, b, c)):
            for i, total in enumerate(totals):
                runs.append(("T1", condition, True, total, {"bounded": i >= fails.count(condition)}))
        runs += [("T1", "A", False, None, {})] * invalid
        result = analysis.decide(runs, self.RULE, 3)
        return [result[c["name"]]["decision"] for c in self.RULE["comparisons"]]

    def test_p1_keeps_a_set_that_gains_two_points(self):
        self.assertEqual(self.decide([18, 18, 10], [16, 16, 16], [15, 15, 15]), ["keep", "cut candidate"])
        self.assertEqual(self.decide([17, 17, 17], [16, 16, 16], [13, 14, 20]), ["cut candidate", "keep"])
        self.assertEqual(self.decide([16, 16, 16], [0, 0, 0], [0, 0, 0]), ["keep", "cut candidate"])

    def test_p2_overrides_equal_medians(self):
        same = [16, 16, 16]
        for fails, decisions in (("BB", ["keep", "cut candidate"]), ("CC", ["cut candidate", "keep"]),
                                 ("ABBB", ["keep", "cut candidate"]), ("AABBCC", ["cut candidate"] * 2)):
            self.assertEqual(self.decide(same, same, same, fails=fails), decisions, fails)

    def test_p2_needs_two_more_failures(self):
        """One more failure is what chance alone gives in most evaluations."""
        same = [16, 16, 16]
        for fails in ("B", "C", "ABB", "BCC", "AABBB"):
            self.assertEqual(self.decide(same, same, same, fails=fails), ["cut candidate"] * 2, fails)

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


class JudgingTest(unittest.TestCase):
    """packets -> judged -> decide, on saved results."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)

    def result(self, rid, condition, valid=True, auto=12, judge=None, note="g2"):
        path = self.work / "results" / rid
        path.mkdir(parents=True)
        (path / "meta.json").write_text(json.dumps({"rid": rid, "task": "T1", "condition": condition, "note": note,
                                                    "status": "finished", "started": rid, "condition_bytes": 1}))
        (path / "score.json").write_text(json.dumps({"valid": valid, "auto": auto, "judge": judge, "critical": {"x": True}}))
        (path / "work.patch").write_text("From: dev <d@l>\nSubject: [PATCH] a: b\n+%s\n" % "line")

    def test_packets_leave_out_invalid_runs_and_every_run_id(self):
        self.result("r1", "A")
        self.result("r2", "B", valid=False)
        out = self.work / "new" / "packets"
        labels = analysis.packets(self.work, out)
        self.assertEqual(list(labels.values()), ["r1"])
        packet = out / next(iter(labels))
        text = "".join(p.read_text() for p in sorted(packet.iterdir()))
        self.assertIn("Subject: [PATCH] a: b", text)
        self.assertNotIn("dev <d@l>", text)
        self.assertNotIn("r1", packet.name + text)
        self.assertIn("Commit body", (packet / "rubric.md").read_text())

    def test_a_judge_answer_completes_the_total(self):
        self.result("r1", "A")
        label = next(iter(analysis.packets(self.work, self.work / "packets")))
        row = lambda: analysis.runs_for_decision(analysis.load(self.work))[0]
        self.assertEqual(row(), ("T1", "A", True, None, {"x": True}))
        analysis.record_judgement(self.work, label, {"scores": [2, 1], "reasons": ["a", "b"]})
        self.assertEqual(row(), ("T1", "A", True, 15, {"x": True}))
        analysis.record_judgement(self.work, label, {"scores": [0, 0]})
        self.assertEqual(row()[3], 12)

    def test_a_malformed_judge_answer_is_refused(self):
        self.result("r1", "A")
        label = next(iter(analysis.packets(self.work, self.work / "packets")))
        for scores in ([2], [2, 3], [-1, 0], [2, True], ["2", 1], [0, 1, 2]):
            with self.assertRaises(ValueError, msg=scores):
                analysis.record_judgement(self.work, label, {"scores": scores})

    def test_plans_do_not_mix_and_an_invalid_run_has_no_total(self):
        self.result("r1", "A", judge=3)
        self.result("r2", "B", valid=False, judge=3, note="pilot")
        self.assertEqual([m["rid"] for m, _ in analysis.load(self.work, "g2")], ["r1"])
        self.assertEqual([r[2:4] for r in analysis.runs_for_decision(analysis.load(self.work))], [(True, 15), (False, None)])


class LoginTest(unittest.TestCase):
    def token(self, seconds_left, need=100, **login):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ):
            os.environ.pop("CLAUDE_CODE_OAUTH_TOKEN", None)
            path = Path(tmp, "c.json")
            path.write_text(json.dumps({"claudeAiOauth": dict({"accessToken": "a", "refreshToken": "r",
                                                               "expiresAt": (time.time() + seconds_left) * 1000}, **login)}))
            return runner.access_token(str(path), need)

    def test_only_the_access_token_and_only_when_it_outlives_the_session(self):
        self.assertEqual(self.token(160), "a")
        with self.assertRaisesRegex(ValueError, "expires in"):
            self.token(40)
        with self.assertRaisesRegex(ValueError, "no claudeAiOauth access token"):
            self.token(160, accessToken="")

    def test_the_environment_token_comes_first(self):
        with mock.patch.dict(os.environ, {"CLAUDE_CODE_OAUTH_TOKEN": "env"}):
            self.assertEqual(runner.access_token(None, 10), "env")

    def test_no_login_source_is_an_error(self):
        with mock.patch.dict(os.environ):
            os.environ.pop("CLAUDE_CODE_OAUTH_TOKEN", None)
            with self.assertRaisesRegex(ValueError, "set CLAUDE_CODE_OAUTH_TOKEN"):
                runner.access_token(None, 10)


if __name__ == "__main__":
    unittest.main()
