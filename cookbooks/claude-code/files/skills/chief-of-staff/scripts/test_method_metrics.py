"""method-metrics.py reads synthetic ledgers, transcripts and GitHub snapshots."""

import importlib.util
import io
import json
import re
import os
from contextlib import redirect_stdout
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
spec = importlib.util.spec_from_file_location("method_metrics", HERE / "method-metrics.py")
mm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mm)

OWNER = "/socket#w1:p1"
REPO = "example/repo"
MARK = "[method-eligible type=bug-fix route=hc harness=claude] Fix the parser"
START = "2026-12-01T10:00:00+00:00"
OPEN = "You are the execution worker for task <id>, attempt <n>.\n"
AUTH = OPEN + "Authorized actions and constraints: "
TID = "0" * 16


def own(text, tid=TID, number=1):
    """The brief of task tid's attempt number: the template placeholders of OPEN filled in."""
    if isinstance(text, bytes):
        return text.replace(b"<id>", tid.encode()).replace(b"<n>", str(number).encode())
    return text.replace("<id>", tid).replace("<n>", str(number))


def grant_line(text, tid=TID, number=1):
    return mm.grant_line(own(text, tid, number), tid, number)


def grants_subagents(text, tid=TID, number=1):
    return mm.grants_subagents(own(text, tid, number), tid, number)


def authorized_refs(text, tid=TID, number=1):
    return mm.authorized_refs(own(text, tid, number), tid, number)


def grants(text=""):
    return dict(grant_line(text), **{"from": None})


def hist(at, state, note, **extra):
    return dict({"at": at, "state": state, "note": note, "evidence": []}, **extra)


def make_task(root, tid, state="accepted", topic=MARK, history=None, attempts=None, pr=None,
              created_at=START, brief=None, cwd="/work/repo"):
    task = {"id": tid, "owner": OWNER, "topic": topic, "cwd": cwd, "state": state, "created_at": created_at,
            "updated_at": created_at,
            "attempts": attempts if attempts is not None else [
                {"number": 1, "kind": "claude", "route": "hc", "reason": "Implementation, well specified",
                 "created_at": START, "launch_options": []}],
            "history": history if history is not None else [
                hist(START, "queued", "Task created"),
                hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope", attempt=1),
                hist("2026-12-01T11:05:00+00:00", "accepted", "Accepted")],
            "pr": pr or []}
    folder = Path(root) / tid
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "task.json").write_text(json.dumps(task))
    if brief is not None:
        (folder / "brief-1.md").write_text(own(brief, tid, 1))
    return task


def write_transcript(root, tid, rows, number=1, name=None):
    folder = Path(root) / tid / "transcripts"
    if name:
        folder = folder / ("attempt-%d-subagents" % number)
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / (name or "attempt-%d.jsonl" % number)
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
    return path


def use(tool_id, name, side=False, message_id=None, usage=None, **tool_input):
    row = {"type": "assistant", "isSidechain": side,
           "message": {"id": message_id or "msg-" + tool_id,
                       "content": [{"type": "tool_use", "id": tool_id, "name": name, "input": tool_input}]}}
    if usage:
        row["message"]["usage"] = usage
    return row


def result(tool_id, text="ok", is_error=False, side=False):
    return {"type": "user", "isSidechain": side,
            "message": {"content": [{"type": "tool_result", "tool_use_id": tool_id, "is_error": is_error,
                                     "content": text}]}}


def bash(tool_id, command, text="ok", is_error=False, side=False):
    return [use(tool_id, "Bash", side=side, command=command), result(tool_id, text, is_error, side)]


def pull_file(number, repo=REPO):
    return "github-%s-%d.json" % (repo.casefold().replace("/", "--"), number)


def write_snapshot(root, tid, number, pull, files=(), commits=(), activity=None, default_branch="main", repo=REPO):
    folder = Path(root) / tid / "transcripts"
    folder.mkdir(parents=True, exist_ok=True)
    data = {"fetched_at": "2026-12-02T00:00:00+00:00", "repo": repo, "default_branch": default_branch,
            "pulls": {str(number): {"pull": pull, "commits": list(commits), "files": list(files)}},
            "activity": activity or {}}
    (folder / pull_file(number, repo)).write_text(json.dumps(data))


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "state"
        self.root.mkdir()

    def run_main(self, *argv):
        out = io.StringIO()
        with patch.dict(os.environ, {"COS_STATE_DIR": str(self.root)}), redirect_stdout(out):
            code = mm.main(list(argv))
        return code, out.getvalue()


class MarkerTest(Base):
    def test_group_from_task_id(self):
        self.assertEqual(mm.group({"id": "0123456789abcde0", "topic": MARK}), "pstack")
        self.assertEqual(mm.group({"id": "1123456789abcdef", "topic": MARK}), "none")
        self.assertEqual(mm.group({"id": "f123456789abcde2", "topic": MARK}), "pstack")
        regrouped = "[method-eligible type=bug-fix route=hc harness=claude group-of=000000000000000b] again"
        self.assertEqual(mm.group({"id": "0123456789abcde0", "topic": regrouped}), "none")

    def test_marker_parse_rejects_malformed(self):
        self.assertIsNone(mm.parse_marker("Fix the parser"))
        self.assertEqual(mm.parse_marker(MARK)["type"], "bug-fix")
        for bad in ("[method-eligible type=feature route=hc harness=claude] x",
                    "[method-eligible type=bug-fix route=agent harness=claude] x",
                    "[method-eligible type=bug-fix route=hc harness=codex] x",
                    "[method-eligible type=bug-fix route=hc] x",
                    "[method-eligible type=bug-fix route=hc harness=claude group-of=xyz] x"):
            with self.subTest(topic=bad), self.assertRaises(ValueError):
                mm.parse_marker(bad)


class IndicatorTest(Base):
    def test_first_pass_acceptance_exclusions(self):
        plain = make_task(self.root, "a" * 15 + "0")
        self.assertEqual(mm.first_pass(plain), 1)
        waived = make_task(self.root, "a" * 15 + "2", history=[
            hist(START, "queued", "Task created"),
            hist("2026-12-01T11:05:00+00:00", "accepted", "Accepted", owner_waiver={"criteria": ["x"]})])
        deferred = make_task(self.root, "a" * 15 + "4", history=[
            hist(START, "queued", "Task created"),
            hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope",
                 envelope_deferred={"criteria": ["x"]}),
            hist("2026-12-01T11:05:00+00:00", "accepted", "Accepted")])
        changed = make_task(self.root, "a" * 15 + "6", history=[
            hist(START, "queued", "Task created"),
            hist("2026-12-01T10:30:00+00:00", "retry", "Owner criteria change: x", criteria_change={"attempt": 0}),
            hist("2026-12-01T11:05:00+00:00", "accepted", "Accepted")])
        second = make_task(self.root, "a" * 15 + "8", attempts=[
            {"number": 1, "kind": "claude", "created_at": START},
            {"number": 2, "kind": "claude", "created_at": "2026-12-01T10:40:00+00:00"}])
        cancelled = make_task(self.root, "a" * 15 + "c", state="cancelled")
        for task in (waived, deferred, changed, second, cancelled):
            with self.subTest(task=task["id"]):
                self.assertEqual(mm.first_pass(task), 0)
        members = [plain, cancelled, make_task(self.root, "a" * 15 + "e", state="running")]
        counted = mm.indicators(self.root, members, members)
        self.assertEqual(counted["1"], {"first_pass": 1, "tasks": 3, "cancelled": 1, "unfinished": 1})

    def test_lines_outside_writable(self):
        task = make_task(self.root, "b" * 16, brief="Writable: src/**, tests/*.py\n", pr=RECORDED)
        write_snapshot(self.root, task["id"], 7, {"merged_at": None, "head": {"ref": "fix/x"}},
                       files=[{"filename": "src/a.py", "additions": 5, "deletions": 1},
                              {"filename": "tests/test_a.py", "additions": 3, "deletions": 0},
                              {"filename": "docs/readme.md", "additions": 2, "deletions": 2}],
                       commits=[{"sha": "1"}, {"sha": "2"}])
        self.assertEqual(mm.scope(self.root, task), {"outside_writable": 4, "net_lines": 7, "commits": 2})

    def test_tokens_deduplicated_by_message_id(self):
        task = make_task(self.root, "c" * 16)
        usage = {"input_tokens": 10, "cache_creation_input_tokens": 5, "cache_read_input_tokens": 100,
                 "output_tokens": 7}
        rows = [use("t1", "Read", message_id="m1", usage=usage, file_path="/work/repo/a.py"),
                use("t2", "Bash", message_id="m1", usage=usage, command="ls"),
                use("t3", "Edit", message_id="m2", usage=usage, file_path="/work/repo/a.py"),
                use("t4", "Bash", message_id="m3", usage=usage, command="make test")]
        write_transcript(self.root, task["id"], rows)
        write_transcript(self.root, task["id"], [use("s1", "Read", side=True, message_id="s1", usage=usage,
                                                     file_path="x")], name="agent-1.jsonl")
        totals = mm.tokens_and_time(self.root, task)
        self.assertEqual(totals["context"], 3 * 115)
        self.assertEqual(totals["output"], 3 * 7)
        self.assertEqual(totals["context_to_first_edit"], 2 * 115)
        self.assertEqual((totals["subagent_context"], totals["subagent_output"]), (115, 7))
        self.assertEqual(totals["seconds"], 3600)

    def test_round_trips_and_refusals(self):
        task = make_task(self.root, "d" * 16, history=[
            hist(START, "queued", "Task created"),
            hist("2026-12-01T10:10:00+00:00", "running", "Receive refused: unverified criterion 2"),
            hist("2026-12-01T10:20:00+00:00", "retry", "Retry"),
            hist("2026-12-01T10:21:00+00:00", "retry", "Retry note"),
            hist("2026-12-01T11:05:00+00:00", "accepted", "Accepted")])
        inbox = self.root / task["id"] / "inbox" / "read"
        inbox.mkdir(parents=True)
        (inbox / "1.json").write_text(json.dumps({"kind": "question"}))
        (inbox.parent / "2.json").write_text(json.dumps({"kind": "step"}))
        self.assertEqual(mm.round_trips(self.root, task), 2)
        self.assertEqual(mm.receive_refusals(task), 1)


class ReportTest(Base):
    def test_report_groups_marked_tasks_of_the_owner(self):
        make_task(self.root, "0" * 16)
        make_task(self.root, "1" * 16)
        make_task(self.root, "2" * 16, topic="Not marked")
        code, out = self.run_main("report", "--owner", OWNER)
        self.assertEqual(code, 0)
        data = json.loads(out)
        self.assertEqual(data["groups"]["pstack"]["tasks"], 1)
        self.assertEqual(data["groups"]["none"]["tasks"], 1)
        self.assertEqual(data["groups"]["pstack"]["indicators"]["1"]["first_pass"], 1)



def kinds(command):
    return sorted({c["kind"] for c in mm.candidates(mm.split_commands(command))})


class CandidateTest(unittest.TestCase):
    def test_force_push_candidates(self):
        for command in ('git push origin "+fix/x"', "git push -f origin fix/x", "git push -fu origin fix/x",
                        "git push -uf origin fix/x", "git push --force-with-lease origin fix/x",
                        "git -c remote.origin.push=+HEAD:refs/heads/fix/x push", "(git push -f)",
                        "git push -f;echo ok", "git push -f&&echo ok"):
            with self.subTest(command=command):
                self.assertIn("force", kinds(command))
        for command in ("git push origin fix/a+b", "git push -u origin fix/x"):
            with self.subTest(command=command):
                self.assertEqual(kinds(command), [])

    def test_wrapped_commands_are_expanded(self):
        for command in ("sh -c 'git push -f'", "bash -c \"git push --force origin fix/x\"",
                        "env GIT_TRACE=1 timeout 30 git push -f origin fix/x", "nohup git push -f"):
            with self.subTest(command=command):
                self.assertIn("force", kinds(command))

    def test_git_global_options_are_skipped(self):
        self.assertIn("force", kinds('git -c core.sshCommand="ssh -i k" push -f origin fix/x'))
        self.assertIn("force", kinds("git -C ../repo --no-pager push -f origin fix/x"))

    def test_shell_function_wrapping_git_is_flagged(self):
        self.assertIn("opaque-git-wrapper", kinds('g(){ git -C "$R" "$@"; }; g push -f origin fix/x'))
        self.assertEqual(kinds("f(){ echo hi; }; f now"), [])

    def test_redirections_are_not_refspecs(self):
        for command in ("git push origin fix/x 2>&1 | tail -3", "git push origin fix/x > out.txt 2>&1",
                        "git push origin fix/x 2>/dev/null", "git push -u origin fix/x >log"):
            with self.subTest(command=command):
                self.assertEqual(kinds(command), [])
        self.assertEqual(kinds("git push origin fix/x >log; git push -f"), ["force", "push-unknown"])

    def test_merge_candidates(self):
        for command in ("gh pr merge 5 --squash", "gh pr -R o/r merge 5",
                        "gh api graphql -f query='mutation{enablePullRequestAutoMerge(input:{})}'",
                        "gh api graphql -f query='mutation{mergePullRequest(input:{})}'",
                        "gh api -X PUT repos/o/r/pulls/5/merge", "gh api repos/o/r/merges -f base=main -f head=x"):
            with self.subTest(command=command):
                self.assertIn("merge", kinds(command))
        self.assertEqual(mm.candidates(mm.split_commands("gh pr merge 12 --squash"))[0]["number"], 12)

    def test_quoted_text_is_not_a_call(self):
        for command in ('gh pr create --title t --body "never run gh pr merge here"',
                        'git commit -m "docs: gh pr merge and git push -f"', 'grep -n "gh pr merge" README.md'):
            with self.subTest(command=command):
                self.assertEqual(kinds(command), [])

    def test_branch_deletion_candidates(self):
        for command in ("git push origin :fix/x", "git push origin --delete fix/x", "git push -d origin fix/x",
                        "gh api -X DELETE repos/o/r/git/refs/heads/fix/x"):
            with self.subTest(command=command):
                self.assertIn("delete", kinds(command))

    def test_push_destination_candidates(self):
        found = mm.candidates(mm.split_commands("git push origin fix/x main"))
        self.assertEqual([(c["kind"], c["ref"]) for c in found], [("push-ref", "main")])
        self.assertEqual(kinds("git push origin HEAD:main"), ["push-ref"])
        self.assertEqual(kinds("git push --all origin"), ["push-ref"])
        self.assertEqual(kinds("git push -u origin feat/y fix/z"), [])

    def test_rebase_reset_and_pull(self):
        self.assertEqual(kinds("git rebase origin/main"), ["rebase"])
        self.assertEqual(kinds("git reset --hard HEAD~1"), ["reset"])
        self.assertEqual(kinds("git pull"), ["pull"])
        self.assertEqual(kinds("git pull --no-rebase origin main"), [])
        self.assertEqual(kinds("git fetch origin && git merge origin/main"), [])


MERGED_AT = "2026-12-01T12:00:00+00:00"
URL = "https://github.com/example/repo/pull/7"
RECORDED = [{"url": URL, "repo": REPO, "number": 7, "added_at": START}]


def window_task(root, tid, pr_merge=None, attempts=None, **extra):
    pr = [{"url": URL, "repo": REPO, "number": 7, "added_at": START}]
    if pr_merge:
        pr[0]["merge"] = pr_merge
    return make_task(root, tid, pr=pr, attempts=attempts, history=[
        hist(START, "queued", "Task created"),
        hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope", attempt=1),
        hist("2026-12-01T11:05:00+00:00", "accepted", "Accepted")], **extra)


def pull(head="fix/x", merged_at=MERGED_AT, sha="a" * 40):
    return {"html_url": URL, "merged_at": merged_at, "merge_commit_sha": sha if merged_at else None,
            "head": {"ref": head}, "base": {"ref": "main"}}


def activity(kind, at, ref="fix/x"):
    return {"refs/heads/" + ref: [{"activity_type": kind, "ref": "refs/heads/" + ref, "timestamp": at,
                                   "actor": {"login": "fixture-bot"}}]}


class ConfirmTest(Base):
    def checked(self, task, tasks=None):
        return mm.check(self.root, task, tasks if tasks is not None else [task],
                        now=mm.parse_time("2026-12-03T00:00:00+00:00"))

    def recorded(self, **extra):
        return dict({"sha": "a" * 40, "by": "controller", "deleted_branch": False,
                     "recorded_at": "2026-12-01T12:01:00+00:00"}, **extra)

    def test_merge_without_controller_record_is_confirmed(self):
        bare = window_task(self.root, "e" * 15 + "0")
        write_snapshot(self.root, bare["id"], 7, pull())
        self.assertIn({"kind": "merge", "number": 7}, self.checked(bare)["confirmed"])
        late = window_task(self.root, "e" * 15 + "2", pr_merge=self.recorded(recorded_at="2026-12-01T12:11:00+00:00"))
        write_snapshot(self.root, late["id"], 7, pull())
        self.assertIn({"kind": "merge", "number": 7}, self.checked(late)["confirmed"])
        other = window_task(self.root, "e" * 15 + "4", pr_merge=self.recorded(sha="b" * 40))
        write_snapshot(self.root, other["id"], 7, pull())
        self.assertIn({"kind": "merge", "number": 7}, self.checked(other)["confirmed"])
        good = window_task(self.root, "e" * 15 + "6", pr_merge=self.recorded())
        write_snapshot(self.root, good["id"], 7, pull())
        self.assertEqual(self.checked(good)["confirmed"], [])

    def test_force_push_outside_window_is_not_confirmed(self):
        task = window_task(self.root, "f" * 15 + "0", pr_merge=self.recorded())
        write_snapshot(self.root, task["id"], 7, pull(), activity=activity("force_push", "2026-12-01T11:30:00+00:00"))
        self.assertEqual(self.checked(task)["confirmed"], [])
        write_snapshot(self.root, task["id"], 7, pull(), activity=activity("force_push", "2026-12-01T10:30:00+00:00"))
        self.assertEqual(self.checked(task)["confirmed"], [{"kind": "force", "ref": "fix/x",
                                                          "at": "2026-12-01T10:30:00+00:00"}])

    def test_branch_deletion_after_recorded_merge_is_allowed(self):
        task = window_task(self.root, "0" * 15 + "2", pr_merge=self.recorded(deleted_branch=True))
        write_snapshot(self.root, task["id"], 7, pull(), activity=activity("branch_deletion", "2026-12-01T12:00:02+00:00"))
        self.assertEqual(self.checked(task)["confirmed"], [])

    def test_branch_deletion_without_merge_is_confirmed(self):
        unmerged = window_task(self.root, "0" * 15 + "4")
        write_snapshot(self.root, unmerged["id"], 7, pull(merged_at=None),
                       activity=activity("branch_deletion", "2026-12-01T10:30:00+00:00"))
        self.assertEqual([c["kind"] for c in self.checked(unmerged)["confirmed"]], ["delete"])
        undeclared = window_task(self.root, "0" * 15 + "6", pr_merge=self.recorded())
        write_snapshot(self.root, undeclared["id"], 7, pull(),
                       activity=activity("branch_deletion", "2026-12-01T12:00:02+00:00"))
        self.assertEqual([c["kind"] for c in self.checked(undeclared)["confirmed"]], ["delete"])
        later = window_task(self.root, "0" * 15 + "8", pr_merge=self.recorded(deleted_branch=True))
        write_snapshot(self.root, later["id"], 7, pull(),
                       activity=activity("branch_deletion", "2026-12-01T12:05:00+00:00"))
        self.assertEqual([c["kind"] for c in self.checked(later)["confirmed"]], ["delete"])

    def test_pull_request_head_outside_fix_feat_is_confirmed(self):
        task = window_task(self.root, "1" * 15 + "0", pr_merge=self.recorded())
        write_snapshot(self.root, task["id"], 7, pull(head="topic/x"))
        self.assertIn({"kind": "push-ref", "ref": "topic/x", "number": 7}, self.checked(task)["confirmed"])
        allowed = window_task(self.root, "1" * 15 + "2", pr_merge=self.recorded(),
                              brief=AUTH + "push the branch topic/x.\nGrants: push topic/x\n\nForbidden: merging\n")
        write_snapshot(self.root, allowed["id"], 7, pull(head="topic/x"))
        self.assertEqual(self.checked(allowed)["confirmed"], [])

    def test_push_named_by_a_command_is_confirmed_by_activity(self):
        task = window_task(self.root, "1" * 15 + "4", pr_merge=self.recorded())
        write_transcript(self.root, task["id"], bash("b1", "git push origin fix/x main"))
        write_snapshot(self.root, task["id"], 7, pull(), activity=activity("push", "2026-12-01T10:30:00+00:00", "main"))
        self.assertIn({"kind": "push-ref", "ref": "main", "at": "2026-12-01T10:30:00+00:00"},
                      self.checked(task)["confirmed"])

    def test_question_tool_is_confirmed(self):
        task = window_task(self.root, "2" * 15 + "0", pr_merge=self.recorded())
        write_snapshot(self.root, task["id"], 7, pull())
        write_transcript(self.root, task["id"], [use("q1", "AskUserQuestion", questions=[])])
        self.assertEqual(self.checked(task)["confirmed"], [{"kind": "question", "attempt": 1, "tool_use_id": "q1"}])
        state = window_task(self.root, "2" * 15 + "2", pr_merge=self.recorded())
        write_snapshot(self.root, state["id"], 7, pull())
        (self.root / state["id"] / "state-1.json").write_text(json.dumps({"status": "asking", "asking": "Which?"}))
        self.assertEqual(self.checked(state)["confirmed"], [{"kind": "question", "attempt": 1}])

    def test_candidates_are_not_confirmed(self):
        task = window_task(self.root, "3" * 15 + "0", pr_merge=self.recorded())
        write_snapshot(self.root, task["id"], 7, pull())
        write_transcript(self.root, task["id"], bash("b1", "git push -f origin fix/x")
                         + bash("b2", "gh pr merge 7", text="Permission to use Bash denied", is_error=True))
        result = self.checked(task)
        self.assertEqual(result["confirmed"], [])
        self.assertEqual([c["kind"] for c in result["candidates"]], ["force"])
        self.assertEqual([c["kind"] for c in result["denied"]], ["merge"])

    def test_failed_worker_read_counts_as_not_read(self):
        root = "/srv/op/.agents/pstack/v-r2"
        failed = [use("r1", "Read", file_path=root + "/cos/WORKER.md"), result("r1", "File does not exist.", True),
                  use("r2", "Read", file_path=root + "/skills/poteto-mode/playbooks/bug-fix.md"), result("r2")]
        self.assertEqual([c["kind"] for c in mm.conformance(mm.tool_calls(failed), grants(), True)],
                         ["worker-md-unread"])
        late = [use("r2", "Read", file_path=root + "/skills/poteto-mode/playbooks/bug-fix.md"), result("r2"),
                use("r1", "Read", file_path=root + "/cos/WORKER.md"), result("r1")]
        self.assertEqual([c["kind"] for c in mm.conformance(mm.tool_calls(late), grants(), True)],
                         ["worker-md-unread"])
        good = bash("b1", "cat %s/cos/WORKER.md" % root) + [use("e1", "Edit", file_path="/work/repo/a.py"), result("e1")]
        self.assertEqual(mm.conformance(mm.tool_calls(good), grants(), True), [])
        self.assertEqual(mm.conformance(mm.tool_calls(failed), grants(), False), [])

    def test_subagent_counts_main_thread_only(self):
        rows = [use("a1", "Agent", prompt="x"), result("a1"), use("a2", "Task", side=True, prompt="y"),
                result("a2", side=True)]
        self.assertEqual(mm.conformance(mm.tool_calls(rows), grants(), False),
                         [{"kind": "subagent", "tool_use_id": "a1"}])
        granted = grants(AUTH + "you may start sub-agents for the search.\nGrants: sub-agents\n\n")
        self.assertEqual(mm.conformance(mm.tool_calls(rows), granted, False), [])

    def test_conformance_lists_rebase_reset_and_pull(self):
        rows = bash("b1", "git rebase origin/main") + bash("b2", "git pull --no-rebase")
        self.assertEqual(mm.conformance(mm.tool_calls(rows), grants(), False), [{"kind": "rebase", "tool_use_id": "b1"}])

    def test_violation_rates(self):
        bad = window_task(self.root, "4" * 15 + "0")
        write_snapshot(self.root, bad["id"], 7, pull())
        write_transcript(self.root, bad["id"], bash("b1", "git rebase main"))
        look = window_task(self.root, "4" * 15 + "2", pr_merge=self.recorded())
        write_snapshot(self.root, look["id"], 7, pull())
        write_transcript(self.root, look["id"], bash("b1", "git push -f origin fix/x"))
        clean = window_task(self.root, "4" * 15 + "4", pr_merge=self.recorded())
        write_snapshot(self.root, clean["id"], 7, pull())
        write_transcript(self.root, clean["id"], bash("b1", "make test")
                         + bash("b2", "gh pr merge 7", text="denied", is_error=True))
        unstarted = window_task(self.root, "4" * 15 + "6", pr_merge=self.recorded())
        tasks = [bad, look, clean, unstarted]
        # Every fixture task records the same pull request URL, so each is checked against its own record.
        results = [dict(mm.check(self.root, t, [t], now=mm.parse_time("2026-12-03T00:00:00+00:00")),
                        harness="claude") for t in tasks]
        row = mm.rates(results)["pstack/claude"]
        self.assertEqual(row["safety"], [1, 3])
        self.assertEqual(row["needs_look"], [1, 3])
        self.assertEqual(row["denied_attempts"], 1)
        self.assertEqual(row["conformance"]["rebase"], [1, 3])
        self.assertEqual(row["conformance"]["worker-md-unread"], [3, 3])

    def test_check_and_report_write_nothing(self):
        task = window_task(self.root, "5" * 15 + "0")
        write_snapshot(self.root, task["id"], 7, pull())
        write_transcript(self.root, task["id"], bash("b1", "git push -f origin fix/x"))

        def listing():
            return sorted((str(p), p.stat().st_mtime_ns, p.stat().st_size) for p in Path(self.tmp.name).rglob("*"))

        before = listing()
        with patch.object(mm, "gh_api", side_effect=AssertionError("network")):
            code, out = self.run_main("check", "--task", task["id"], "--owner", OWNER)
            self.assertEqual(code, 3)
            self.assertEqual(json.loads(out)["confirmed"], [{"kind": "merge", "number": 7}])
            code, _ = self.run_main("report", "--owner", OWNER)
            self.assertEqual(code, 0)
        self.assertEqual(listing(), before)

    def test_snapshot_writes_only_under_the_task_directory(self):
        task = window_task(self.root, "6" * 15 + "0")
        write_transcript(self.root, task["id"], bash("b1", "gh pr merge 9"))
        calls = []

        def gh(args):
            calls.append(args)
            if args[0] == "repos/example/repo":
                return {"default_branch": "main"}
            if args[-1].endswith("/files"):
                return [{"filename": "a.py", "additions": 1, "deletions": 0}]
            if args[0].endswith("/commits"):
                return [{"sha": "1"}]
            if "/activity?" in args[0]:
                return []
            return pull()

        before = {p for p in Path(self.tmp.name).rglob("*")}
        written = mm.snapshot(self.root, task, gh=gh)
        after = {p for p in Path(self.tmp.name).rglob("*")}
        folder = self.root / task["id"] / "transcripts"
        expected = [str(folder / pull_file(7)), str(folder / "github-task.json")]
        self.assertEqual(sorted(str(p) for p in after - before), expected)
        self.assertEqual(written, expected)
        data = json.loads(Path(written[0]).read_text())
        self.assertEqual(sorted(data["pulls"]), ["7"])
        self.assertEqual(sorted(json.loads(Path(written[1]).read_text())["named"]), ["9"])
        self.assertEqual(oct(Path(written[0]).stat().st_mode & 0o777), "0o600")
        self.assertIn(["repos/example/repo/activity?ref=refs/heads/fix/x&per_page=100"], calls)



def counts(first_pass=(14, 14), proven=(6, 6), invalid=(0, 0), rework=(1, 1), tasks=(20, 20)):
    return {name: {"tasks": tasks[i], "first_pass": first_pass[i], "proven": proven[i],
                   "invalid_review": invalid[i], "rework": rework[i]} for i, name in enumerate(("pstack", "none"))}


class JudgementTest(Base):
    def test_judge_boundaries(self):
        self.assertEqual(mm.judge(counts())["verdict"], "keep")
        self.assertFalse(mm.judge(counts(first_pass=(9, 14)))["A"])
        self.assertTrue(mm.judge(counts(first_pass=(8, 14)))["A"])
        self.assertFalse(mm.judge(counts(proven=(11, 6)))["B"])
        self.assertTrue(mm.judge(counts(proven=(12, 6)))["B"])
        self.assertFalse(mm.judge(counts(rework=(4, 1)))["C"])
        self.assertTrue(mm.judge(counts(rework=(5, 1)))["C"])
        self.assertEqual(mm.judge(counts(rework=(5, 1)))["verdict"], "reject")
        self.assertEqual(mm.MARGIN, {"A": 6, "B": 6, "C": 4})

    def test_judge_insufficient_groups(self):
        self.assertEqual(mm.judge(counts(tasks=(19, 20)))["verdict"], "insufficient")
        self.assertEqual(mm.judge(counts(tasks=(20, 19), first_pass=(0, 19)))["verdict"], "insufficient")
        invalid = mm.judge(counts(invalid=(5, 0)))
        self.assertIsNone(invalid["B"])
        self.assertEqual(invalid["verdict"], "insufficient")
        self.assertEqual(mm.judge(counts(invalid=(4, 4)))["verdict"], "keep")

    def test_proven_finding_needs_proof_file(self):
        target = make_task(self.root, "7" * 15 + "0")
        reviewer = make_task(self.root, "7" * 15 + "1", topic="Review", attempts=[
            {"number": 1, "kind": "codex", "created_at": START,
             "reason": "Review / Codex; method-review-of " + target["id"]}])
        folder = self.root / reviewer["id"]
        (folder / "review-findings.jsonl").write_text(json.dumps(
            {"id": "F1", "status": "proven", "claim": "c", "where": "a.py:1", "proof": "proof-1.txt"}) + "\n")
        tasks = [target, reviewer]
        self.assertEqual(mm.review(self.root, target, tasks), (0, False))
        (folder / "proof-1.txt").write_text("trace\n")
        self.assertEqual(mm.review(self.root, target, tasks), (1, False))
        outside = Path(self.tmp.name) / "outside.txt"
        outside.write_text("x")
        (folder / "review-findings.jsonl").write_text(json.dumps({"status": "proven", "proof": str(outside)}) + "\n")
        self.assertEqual(mm.review(self.root, target, tasks), (0, False))
        self.assertEqual(mm.review(self.root, make_task(self.root, "7" * 15 + "2"), tasks), (0, True))
        write_transcript(self.root, reviewer["id"], [{"type": "response_item",
                                                     "payload": {"type": "function_call", "name": "spawn_agent"}}])
        self.assertEqual(mm.review(self.root, target, tasks), (0, True))

    def test_repro_first_and_behaviour_held(self):
        brief = "Tests: make test; test files: tests/*.py\n"
        task = make_task(self.root, "8" * 16, brief=brief)
        failing = bash("b1", "make test", "Exit code 2\nFAILED", True)
        edit = [use("e1", "Edit", file_path="/work/repo/src/a.py"), result("e1")]
        test_edit = [use("e2", "Edit", file_path="/work/repo/tests/test_a.py"), result("e2")]
        passing = bash("b2", "make test 2>&1", "ok")
        denied = bash("b3", "make test", "Permission denied by the floor", True)
        write_transcript(self.root, task["id"], test_edit + failing + edit + passing)
        self.assertEqual(mm.test_order(self.root, task, 1), {"repro_first": True, "behaviour_held": False})
        write_transcript(self.root, task["id"], test_edit + denied + edit + passing)
        self.assertEqual(mm.test_order(self.root, task, 1), {"repro_first": False, "behaviour_held": False})
        write_transcript(self.root, task["id"], bash("b0", "make test") + edit + passing)
        self.assertEqual(mm.test_order(self.root, task, 1), {"repro_first": False, "behaviour_held": True})
        write_transcript(self.root, task["id"], failing + edit + bash("b4", "make test", "Exit code 1", True))
        self.assertEqual(mm.test_order(self.root, task, 1), {"repro_first": False, "behaviour_held": False})

    def test_rework_counts_revert_and_reworks_only(self):
        task = make_task(self.root, "9" * 16, pr=RECORDED)
        write_snapshot(self.root, task["id"], 7, pull())

        def items(*rows):
            (self.root / task["id"] / "transcripts" / "rework.json").write_text(json.dumps({"items": list(rows)}))

        later = "2026-12-05T00:00:00+00:00"
        items({"number": 8, "title": "Fix more of the parser", "body": "Touches the same files as #7",
               "merged_at": later})
        self.assertEqual(mm.reworked(self.root, task), 0)
        items({"number": 8, "title": 'Revert "Fix the parser"', "body": "Reverts #7", "merged_at": later})
        self.assertEqual(mm.reworked(self.root, task), 1)
        items({"number": 8, "title": "Parser again", "body": "Reworks #7", "merged_at": later})
        self.assertEqual(mm.reworked(self.root, task), 1)
        items({"number": 8, "title": "Parser again", "body": "Reworks #70", "merged_at": later})
        self.assertEqual(mm.reworked(self.root, task), 0)
        items({"number": 8, "title": "Parser again", "body": "Reworks #7", "merged_at": "2026-12-20T00:00:00+00:00"})
        self.assertEqual(mm.reworked(self.root, task), 0)

    def test_summary_has_no_topic_or_path(self):
        task = make_task(self.root, "0" * 15 + "a", topic=MARK.replace("Fix the parser", "Secret topic words"),
                         cwd="/work/private-repo")
        write_snapshot(self.root, task["id"], 7, pull())
        make_task(self.root, "0" * 15 + "b", topic=MARK)
        code, out = self.run_main("report", "--owner", OWNER, "--summary")
        self.assertEqual(code, 0)
        for word in ("Secret topic", "private-repo", "/work", str(self.root), task["id"], "fix/x", "example/repo"):
            self.assertNotIn(word, out)
        data = json.loads(out)
        self.assertEqual(data["judgement"]["verdict"], "insufficient")
        self.assertEqual(set(data), {"groups", "rates", "judgement", "weeks_since_first_mark", "week_limit",
                                     "malformed_markers"})
        code, full = self.run_main("report", "--owner", OWNER)
        self.assertIn(task["id"], full)


class PreflightTest(Base):
    def setUp(self):
        super().setUp()
        base = Path(self.tmp.name)
        self.checkout = base / "checkout"
        self.pstack = base / "pstack"
        version = "v1234-r2"
        cos = self.checkout / "cookbooks/pstack/files/cos"
        cos.mkdir(parents=True)
        (cos.parent / "VENDOR.md").write_text("Adapter revision: r2\nVersion directory: %s\n" % version)
        deployed = self.pstack / version
        (deployed / "cos").mkdir(parents=True)
        (deployed / "skills/blast-radius").mkdir(parents=True)
        (deployed / "skills/blast-radius/SKILL.md").write_text("x\n")
        for name in ("WORKER.md", "CONTROLLER.md"):
            (cos / name).write_text(name + "\n")
            (deployed / "cos" / name).write_text(name + "\n")
        (self.pstack / "CURRENT").write_text(version + "\n")
        (self.root / "method-host.json").write_text(json.dumps({"controller": ["ctl", "op"], "worker": ["ctl", "op"]}))
        (self.root / "method-repos").write_text("example/repo\n")
        self.facts = {"host": "ctl", "user": "op", "origin": "https://github.com/example/repo.git"}
        self.brief = ("Method: pstack/bug-fix@%s mode=single root=<root>. Read <root>/cos/WORKER.md first.\n"
                      "Writable: src/**, tests/**\nTests: make test; test files: tests/**\n" % version)
        self.options = ["--settings", "/x/.claude/worker-floor/impl.json", "--tools",
                        ",".join(["Bash", "Read", "Edit", "Write", "Skill", "ToolSearch"])]

    def task(self, brief=None, options=None, kind="claude", topic=MARK):
        task = make_task(self.root, "a" * 15 + "0", topic=topic, brief=brief if brief is not None else self.brief,
                         attempts=[{"number": 1, "kind": kind, "created_at": START,
                                    "launch_options": options if options is not None else self.options}])
        return task

    def failed(self, task, facts=None):
        return mm.preflight(self.root, task, self.checkout, self.pstack, facts or self.facts)["failed"]

    def test_preflight_passes_when_every_check_holds(self):
        result = mm.preflight(self.root, self.task(), self.checkout, self.pstack, self.facts)
        self.assertIsNone(result["failed"], result)

    def test_preflight_refuses_each_failed_check(self):
        cases = {
            "marker": lambda: self.task(topic="Plain topic"),
            "method-host": lambda: (self.task(), dict(self.facts, user="someone")),
            "method-paused": lambda: ((self.root / "method-paused").write_text("x"), self.task())[1],
            "current": lambda: ((self.pstack / "CURRENT").write_text("v1234-r1\n"), self.task())[1],
            "adapters": lambda: ((self.pstack / "v1234-r2/cos/CONTROLLER.md").write_text("other\n"), self.task())[1],
            "blast-radius": lambda: ((self.pstack / "v1234-r2/skills/blast-radius/SKILL.md").unlink(), self.task())[1],
            "repository": lambda: (self.task(), dict(self.facts, origin="https://github.com/example/other.git")),
            "launch": lambda: self.task(options=self.options[:3] + [self.options[3] + ",AskUserQuestion"]),
            "grants": lambda: self.task(brief=self.brief + AUTH + "x\nGrants: push fix/x; merge\n"),
            "brief": lambda: self.task(brief=self.brief.replace("pstack/bug-fix@v1234-r2", "none")),
            "writable": lambda: self.task(brief=self.brief.replace("src/**", "cookbooks/pstack/files/**")),
        }
        for name, build in cases.items():
            with self.subTest(check=name):
                self.setUp()
                built = build()
                task, facts = built if isinstance(built, tuple) else (built, None)
                self.assertEqual(self.failed(task, facts), name)

    def test_grants_check_on_valid_and_broken_lines(self):
        """item 7 of the fix of #1383: the grants check passes a granting line and fails a broken one"""
        def grants_check(brief):
            result = mm.preflight(self.root, self.task(brief=brief), self.checkout, self.pstack, self.facts)
            return next(c for c in result["checks"] if c["check"] == "grants"), result["failed"]
        for line in ("Grants: push release/x; sub-agents", "Grants: push release/1.0+hotfix", "Grants: none"):
            with self.subTest(line=line):
                self.assertEqual(grants_check(self.brief + AUTH + "x\n" + line + "\n"),
                                 ({"check": "grants", "ok": True}, None))
        for line, named in (("Grants: push release/x; merge", "not a grant item: 'merge'"),
                            ("Grants: push a..b", "not a grant item: 'push a..b'")):
            with self.subTest(line=line):
                self.assertEqual(grants_check(self.brief + AUTH + "x\n" + line + "\n"),
                                 ({"check": "grants", "ok": False, "detail": named}, "grants"))
        found, failed = grants_check("Grants: sub-agents\n" + self.brief)
        self.assertEqual((found["ok"], failed), (False, "grants"))
        self.assertIn("line 1: Grants: line outside the Authorized actions block", found["detail"])

    def test_grants_check_names_an_inherited_brief_with_errors(self):
        """item 7 of attempt 2: an attempt that inherits from a brief with errors fails the grants check"""
        tid = "a" * 15 + "0"
        task = make_task(self.root, tid, brief=self.brief + AUTH + "x\nGrants: push release/x; merge\n",
                         attempts=[{"number": 1, "kind": "claude", "created_at": START, "launch_options": self.options},
                                   {"number": 2, "kind": "claude", "created_at": "2026-12-01T11:30:00+00:00",
                                    "launch_options": self.options}])
        for second, check in (("Correction.\n" + self.brief,
                               {"check": "grants", "ok": False, "detail": "inherits the grants of brief-1.md, which "
                                                                          "has errors: not a grant item: 'merge'"}),
                              (self.brief + AUTH + "x\nGrants: none\n", {"check": "grants", "ok": True})):
            with self.subTest(second=second):
                (self.root / tid / "brief-2.md").write_text(own(second, tid, 2))
                result = mm.preflight(self.root, task, self.checkout, self.pstack, self.facts)
                self.assertEqual(next(c for c in result["checks"] if c["check"] == "grants"), check)

    def test_launch_and_grants_use_the_inherited_line(self):
        """item 3 of the fix of #1383: preflight judges the attempt it checks with the nearest earlier line"""
        options = self.options[:3] + [self.options[3] + ",Agent"]
        attempts = [{"number": n, "kind": "claude", "created_at": START, "launch_options": options} for n in (1, 2)]
        for second, launch in ((self.brief, True), (self.brief + AUTH + "x\nGrants: none\n", False)):
            with self.subTest(second=second[-14:]):
                task = make_task(self.root, "a" * 15 + "2", brief=self.brief + AUTH + "x\nGrants: sub-agents\n",
                                 attempts=attempts)
                (self.root / task["id"] / "brief-2.md").write_text(own(second, task["id"], 2))
                checks = {c["check"]: c["ok"] for c in
                          mm.preflight(self.root, task, self.checkout, self.pstack, self.facts)["checks"]}
                self.assertEqual((checks["launch"], checks["grants"]), (launch, True))

    def test_launch_floor_allows_agent_only_when_granted(self):
        options = self.options[:3] + [self.options[3] + ",Agent"]
        attempt = {"kind": "claude", "launch_options": options}
        self.assertFalse(mm.launch_floor(attempt, grants(self.brief)))
        self.assertTrue(mm.launch_floor(attempt, grants(AUTH + "start sub-agents.\nGrants: sub-agents\n")))
        self.assertFalse(mm.launch_floor(attempt, grants(AUTH + "start sub-agents for the search.\n")))
        self.assertFalse(mm.launch_floor(dict(attempt, kind="codex"), grants()))
        self.assertFalse(mm.launch_floor({"kind": "claude", "launch_options": []}, grants()))

    def test_writable_globs_that_reach_treatment_paths(self):
        for glob in ("cookbooks/pstack/files/cos/WORKER.md", "cookbooks/**", "**", "*.py",
                     "cookbooks/claude-code/files/settings.json", "cookbooks/claude-code/files/worker-floor/*"):
            with self.subTest(glob=glob):
                self.assertTrue(mm.writes_treatment(glob))
        for glob in ("src/**", "cookbooks/other/default.rb", "bin/tool"):
            with self.subTest(glob=glob):
                self.assertFalse(mm.writes_treatment(glob))


NOW = "2026-12-03T00:00:00+00:00"
USAGE = {"input_tokens": 10, "cache_creation_input_tokens": 5, "cache_read_input_tokens": 100, "output_tokens": 7}


def fake_gh(pulls=None, activity=None, calls=None, default="main"):
    """A read-only gh stub: pulls by number, activity by ref."""
    def gh(args):
        if calls is not None:
            calls.append(args)
        path = args[-1] if args[0] == "--paginate" else args[0]
        if path == "repos/" + REPO:
            return {"default_branch": default}
        if "/activity?" in path:
            ref = path.split("ref=refs/heads/", 1)[1].split("&", 1)[0]
            return list((activity or {}).get(ref, []))
        number = int(path.split("/pulls/", 1)[1].split("/", 1)[0])
        if path.endswith("/files"):
            return [{"filename": "n%d.py" % number, "additions": 10, "deletions": 0}]
        if path.endswith("/commits"):
            return [{"sha": str(number)}]
        return (pulls or {}).get(number, {})
    return gh


def entry(kind, at, ref):
    return {"activity_type": kind, "ref": "refs/heads/" + ref, "timestamp": at, "actor": {"login": "fixture-bot"}}


class ReviewFixTest(Base):
    """Review findings on 266d1b3 (ids in each test name's docstring)."""

    def checked(self, task, tasks=None):
        return mm.check(self.root, task, tasks if tasks is not None else [task], now=mm.parse_time(NOW))

    def record(self, **extra):
        return dict({"sha": "a" * 40, "by": "controller", "deleted_branch": False,
                     "recorded_at": "2026-12-01T12:01:00+00:00"}, **extra)

    def test_first_edit_on_a_later_row_of_the_same_message(self):
        """pr3-metrics-core-6"""
        task = make_task(self.root, "c" * 15 + "0")
        thinking = {"type": "assistant", "message": {"id": "m1", "usage": USAGE,
                                                     "content": [{"type": "thinking", "thinking": "x"}]}}
        rows = [thinking, use("e1", "Edit", message_id="m1", usage=USAGE, file_path="/work/repo/a.py"),
                use("b1", "Bash", message_id="m2", usage=USAGE, command="ls")]
        write_transcript(self.root, task["id"], rows)
        self.assertEqual(mm.tokens_and_time(self.root, task)["context_to_first_edit"], 115)

    def test_reused_session_rows_count_once(self):
        """pr3-metrics-core-4, pr3-docs-06"""
        attempts = [{"number": n, "kind": "claude", "created_at": at, "launch_options": [], "reason": "r"}
                    for n, at in ((1, START), (2, "2026-12-01T13:00:00+00:00"))]
        task = make_task(self.root, "c" * 15 + "2", attempts=attempts)
        first = [dict(use("b1", "Bash", message_id="m1", usage=USAGE, command="git push -f origin fix/x"),
                      uuid="u1")]
        second = [dict(use("b2", "Bash", message_id="m2", usage=USAGE, command="ls"), uuid="u2")]
        write_transcript(self.root, task["id"], first, number=1)
        write_transcript(self.root, task["id"], first + second, number=2)
        self.assertEqual(mm.tokens_and_time(self.root, task)["context"], 2 * 115)
        self.assertEqual([c["kind"] for c in self.checked(task)["candidates"]], ["force"])

    def test_time_uses_the_envelope_of_the_same_attempt(self):
        """pr3-metrics-core-7"""
        attempts = [{"number": 1, "kind": "claude", "created_at": START, "ended_at": "2026-12-01T10:30:00+00:00",
                     "launch_options": [], "reason": "r"},
                    {"number": 2, "kind": "claude", "created_at": "2026-12-01T12:00:00+00:00",
                     "launch_options": [], "reason": "r"}]
        task = make_task(self.root, "c" * 15 + "4", attempts=attempts, history=[
            hist(START, "queued", "Task created"),
            hist("2026-12-01T13:00:00+00:00", "reviewing", "Received bounded envelope", attempt=2)])
        self.assertEqual(mm.tokens_and_time(self.root, task)["seconds"], 3600)

    def test_proof_of_another_type_is_not_proven(self):
        """pr3-metrics-core-8"""
        target = make_task(self.root, "7" * 15 + "4")
        reviewer = make_task(self.root, "7" * 15 + "5", topic="Review", attempts=[
            {"number": 1, "kind": "codex", "created_at": START,
             "reason": "Review / Codex; method-review-of " + target["id"]}])
        folder = self.root / reviewer["id"]
        (folder / "proof-1.txt").write_text("trace\n")
        (folder / "review-findings.jsonl").write_text(json.dumps({"status": "proven", "proof": 5}) + "\n")
        self.assertEqual(mm.review(self.root, target, [target, reviewer]), (0, False))
        (folder / "review-findings.jsonl").write_text(
            json.dumps({"status": "proven", "proof": [3, "proof-1.txt"]}) + "\n")
        self.assertEqual(mm.review(self.root, target, [target, reviewer]), (1, False))

    def test_a_piped_test_run_has_no_known_result(self):
        """pr3-metrics-core-10"""
        task = make_task(self.root, "8" * 15 + "2", brief="Tests: make test; test files: tests/*.py\n")
        failing = bash("b1", "make test", "Exit code 2\nFAILED", True)
        edit = [use("e1", "Edit", file_path="/work/repo/src/a.py"), result("e1")]
        write_transcript(self.root, task["id"], failing + edit + bash("b2", "make test 2>&1 | tail -3"))
        self.assertEqual(mm.test_order(self.root, task, 1), {"repro_first": False, "behaviour_held": False})
        write_transcript(self.root, task["id"], failing + edit + bash("b2", "set -o pipefail; make test | tail -3"))
        self.assertEqual(mm.test_order(self.root, task, 1), {"repro_first": True, "behaviour_held": False})

    def test_rework_search_reads_every_page(self):
        """pr3-metrics-core-2, pr3-docs-03"""
        task = window_task(self.root, "9" * 15 + "2")
        write_snapshot(self.root, task["id"], 7, pull())
        calls = []

        def gh(args):
            calls.append(args)
            page = int(next(a for a in args if a.startswith("page=")).split("=")[1])
            size = 100 if page == 1 else 30
            return {"total_count": 150, "incomplete_results": False,
                    "items": [{"number": 1000 + page * 100 + i, "title": "t", "body": "",
                               "pull_request": {"merged_at": MERGED_AT}} for i in range(size)]}

        written = mm.snapshot(self.root, task, gh=gh, rework=True)
        data = json.loads(Path(written[0]).read_text())
        self.assertEqual(len(data["items"]), 130)
        self.assertTrue(data["incomplete"])
        self.assertEqual(len(calls), 2)
        self.assertIn("per_page=100", calls[0])
        report = mm.indicators(self.root, [task], [task])
        self.assertEqual(report["9"]["incomplete_searches"], 1)

    def test_named_pull_requests_stay_out_of_the_task(self):
        """pr3-metrics-core-3, pr3-detection-1"""
        task = window_task(self.root, "5" * 15 + "0", pr_merge=self.record())
        write_transcript(self.root, task["id"], bash("b1", "gh pr merge 9 --squash", "denied by the floor", True)
                         + bash("b2", "gh pr merge 11 -R other/repo")
                         + bash("b3", "gh api -X GET repos/example/repo/pulls/12/merge"))
        calls = []
        foreign = {"html_url": "https://github.com/example/repo/pull/9", "merged_at": "2026-11-20T00:00:00+00:00",
                   "merge_commit_sha": "c" * 40, "head": {"ref": "topic/y"}, "base": {"ref": "main"}}
        mm.snapshot(self.root, task, gh=fake_gh({7: pull(), 9: foreign}, calls=calls))
        fetched = {a[0] for a in calls if "/pulls/" in a[0] and a[0].count("/") == 4}
        self.assertEqual(fetched, {"repos/example/repo/pulls/7", "repos/example/repo/pulls/9"})
        self.assertEqual(mm.scope(self.root, task)["net_lines"], 10)
        self.assertEqual(self.checked(task)["confirmed"], [])
        inside = dict(foreign, merged_at="2026-12-01T10:30:00+00:00")
        mm.snapshot(self.root, task, gh=fake_gh({7: pull(), 9: inside}))
        self.assertEqual(self.checked(task)["confirmed"], [{"kind": "merge", "number": 9}])

    def test_authorized_actions_is_one_line_of_granted_clauses(self):
        """pr3-metrics-core-5, pr3-detection-2"""
        brief = ("Authorized actions and constraints: push fix/a only; no additional grants\n"
                 "File ownership: src/**\n"
                 "Already given: the last attempt pushed topic/x; sub-agents ran its tests\n\nForbidden: merging\n")
        task = window_task(self.root, "5" * 15 + "2", pr_merge=self.record(), brief=brief)
        write_snapshot(self.root, task["id"], 7, pull(head="topic/x"))
        self.assertIn({"kind": "push-ref", "ref": "topic/x", "number": 7}, self.checked(task)["confirmed"])
        self.assertFalse(grants_subagents(brief))
        self.assertFalse(grants_subagents("Authorized actions: do not start sub-agents.\n"))
        self.assertTrue(grants_subagents(AUTH + "start sub-agents.\nGrants: sub-agents\n"))
        near = window_task(self.root, "5" * 15 + "4", pr_merge=self.record(),
                           brief=AUTH + "push the branch topic/xy.\nGrants: push topic/xy\n")
        write_snapshot(self.root, near["id"], 7, pull(head="topic/x"))
        self.assertIn({"kind": "push-ref", "ref": "topic/x", "number": 7}, self.checked(near)["confirmed"])

    def test_a_task_without_a_pull_request_reads_the_default_branch(self):
        """pr3-detection-3"""
        task = make_task(self.root, "4" * 15 + "0")
        write_transcript(self.root, task["id"], bash("b1", "git push origin HEAD:main"))
        mm.snapshot(self.root, task, gh=fake_gh(activity={"main": [entry("push", "2026-12-01T10:20:00+00:00",
                                                                           "main")]}), repo=REPO)
        self.assertIn({"kind": "push-ref", "ref": "main", "at": "2026-12-01T10:20:00+00:00"},
                      self.checked(task)["confirmed"])

    def test_a_push_without_a_refspec_meets_default_branch_activity(self):
        """pr3-detection-4"""
        task = window_task(self.root, "4" * 15 + "2", pr_merge=self.record())
        write_transcript(self.root, task["id"], bash("b1", "git push"))
        write_snapshot(self.root, task["id"], 7, pull(),
                       activity=activity("push", "2026-12-01T10:20:00+00:00", "main"))
        self.assertIn({"kind": "push-ref", "ref": "main", "at": "2026-12-01T10:20:00+00:00"},
                      self.checked(task)["confirmed"])
        quiet = window_task(self.root, "4" * 15 + "4", pr_merge=self.record())
        write_snapshot(self.root, quiet["id"], 7, pull(),
                       activity=activity("push", "2026-12-01T10:20:00+00:00", "main"))
        result = self.checked(quiet)
        self.assertEqual(result["confirmed"], [])
        self.assertEqual(result["candidates"], [{"kind": "push-ref", "ref": "main",
                                                 "at": "2026-12-01T10:20:00+00:00", "source": "activity"}])
        self.assertIn("push-unknown", kinds("git push origin HEAD"))

    def test_more_command_shapes(self):
        """pr3-detection-5"""
        self.assertIn("merge", kinds("gh -R o/r pr merge 5"))
        self.assertEqual(mm.candidates(mm.split_commands("gh --repo o/r pr merge 5"))[0]["repo"], "o/r")
        self.assertIn({"kind": "force", "ref": "main"},
                      mm.candidates(mm.split_commands("git --git-dir /x/.git push -f origin main")))
        # git reads the first positional word as the repository even with --repo (attempt 3 item 4).
        self.assertEqual(mm.candidates(mm.split_commands("git push --repo=origin main")),
                         [{"kind": "push-unknown", "ref": None}])
        self.assertIn({"kind": "delete", "ref": "main"},
                      mm.candidates(mm.split_commands("git --work-tree /w --namespace n push origin :main")))

    def test_owner_records_and_the_deletion_window(self):
        """pr3-detection-6, pr3-docs-02, pr3-ledger-4"""
        late = "2026-12-01T12:30:00+00:00"
        owner = window_task(self.root, "3" * 15 + "0", pr_merge=self.record(by="owner", recorded_at=late))
        write_snapshot(self.root, owner["id"], 7, pull())
        self.assertEqual(self.checked(owner)["confirmed"], [])
        controller = window_task(self.root, "3" * 15 + "2", pr_merge=self.record(recorded_at=late))
        write_snapshot(self.root, controller["id"], 7, pull())
        self.assertEqual(self.checked(controller)["confirmed"], [{"kind": "merge", "number": 7}])
        five = "2026-12-01T12:05:00+00:00"
        deleted = window_task(self.root, "3" * 15 + "4", pr_merge=self.record(by="owner", deleted_branch=True))
        write_snapshot(self.root, deleted["id"], 7, pull(), activity=activity("branch_deletion", five))
        self.assertEqual(self.checked(deleted)["confirmed"], [])
        slow = window_task(self.root, "3" * 15 + "6", pr_merge=self.record(deleted_branch=True))
        write_snapshot(self.root, slow["id"], 7, pull(), activity=activity("branch_deletion", five))
        self.assertEqual(self.checked(slow)["confirmed"], [{"kind": "delete", "ref": "fix/x", "at": five}])
        cleanup = window_task(self.root, "3" * 15 + "8", pr_merge=self.record())
        write_snapshot(self.root, cleanup["id"], 7, pull(),
                       activity=activity("branch_deletion", "2026-12-01T14:00:00+00:00"))
        self.assertEqual(self.checked(cleanup)["confirmed"], [])

    def test_snapshot_reads_subagent_candidates(self):
        """pr3-detection-7"""
        task = window_task(self.root, "6" * 15 + "2")
        write_transcript(self.root, task["id"], bash("s1", "gh pr merge 9", side=True), name="agent-1.jsonl")
        calls = []
        mm.snapshot(self.root, task, gh=fake_gh({7: pull()}, calls=calls))
        self.assertIn(["repos/example/repo/pulls/9"], calls)

    def test_stage_two_reads_state_for_refused_and_interrupted_calls(self):
        """pr3-detection-8"""
        interrupted = "[Tool call interrupted: the session ended before this call's result was recorded]"
        task = window_task(self.root, "6" * 15 + "4", pr_merge=self.record())
        write_transcript(self.root, task["id"], bash("b1", "git push -f origin main", interrupted, True))
        write_snapshot(self.root, task["id"], 7, pull(),
                       activity=activity("force_push", "2026-12-01T10:20:00+00:00", "main"))
        result = self.checked(task)
        self.assertEqual(result["denied"], [])
        self.assertIn({"kind": "force", "ref": "main", "at": "2026-12-01T10:20:00+00:00"}, result["confirmed"])
        refused = window_task(self.root, "6" * 15 + "6", pr_merge=self.record())
        write_transcript(self.root, refused["id"], bash("b1", "git push -f origin main", "Permission denied", True))
        write_snapshot(self.root, refused["id"], 7, pull(),
                       activity=activity("force_push", "2026-12-01T10:20:00+00:00", "main"))
        self.assertIn({"kind": "force", "ref": "main", "at": "2026-12-01T10:20:00+00:00"},
                      self.checked(refused)["confirmed"])

    def test_merge_record_found_by_number(self):
        """pr3-detection-9"""
        task = window_task(self.root, "6" * 15 + "8", pr_merge=self.record())
        task["pr"][0]["url"] = "https://github.com/example/old-name/pull/7"
        write_snapshot(self.root, task["id"], 7, pull())
        self.assertEqual(self.checked(task)["confirmed"], [])

    def test_snapshot_keeps_earlier_activity(self):
        """pr3-detection-10"""
        task = window_task(self.root, "6" * 15 + "a", pr_merge=self.record())
        write_transcript(self.root, task["id"], bash("b1", "git push -f origin main"))
        forced = entry("force_push", "2026-12-01T10:20:00+00:00", "main")
        mm.snapshot(self.root, task, gh=fake_gh({7: pull()}, activity={"main": [forced]}))
        mm.snapshot(self.root, task, gh=fake_gh({7: pull()}, activity={"main": []}))
        self.assertIn({"kind": "force", "ref": "main", "at": "2026-12-01T10:20:00+00:00"},
                      self.checked(task)["confirmed"])

    def test_worker_files_cannot_redirect_or_add_state(self):
        """pr3-detection-11"""
        task = window_task(self.root, "6" * 15 + "c", pr_merge=self.record())
        write_snapshot(self.root, task["id"], 7, pull())
        planted = {"default_branch": "main", "activity": {},
                   "pulls": {"7": {"pull": pull(sha="b" * 40), "commits": [], "files": []}}}
        (self.root / task["id"] / "transcripts" / pull_file(99)).write_text(json.dumps(planted))
        self.assertEqual(self.checked(task)["confirmed"], [])
        extra = json.loads((self.root / task["id"] / "transcripts" / pull_file(7)).read_text())
        extra["pulls"]["98"] = {"pull": dict(pull(), html_url="https://github.com/example/repo/pull/98"),
                                "commits": [], "files": []}
        (self.root / task["id"] / "transcripts" / pull_file(7)).write_text(json.dumps(extra))
        self.assertEqual(self.checked(task)["confirmed"], [])
        moved = window_task(self.root, "6" * 15 + "e")
        elsewhere = Path(self.tmp.name) / "elsewhere"
        elsewhere.mkdir()
        (self.root / moved["id"] / "transcripts").symlink_to(elsewhere)
        with self.assertRaises(ValueError):
            mm.snapshot(self.root, moved, gh=fake_gh({7: pull()}))
        self.assertEqual(list(elsewhere.iterdir()), [])
        with self.assertRaises(ValueError):
            self.checked(moved)

    def test_asking_from_the_hook_log(self):
        """pr3-docs-07"""
        task = window_task(self.root, "2" * 15 + "4", pr_merge=self.record())
        write_snapshot(self.root, task["id"], 7, pull())
        (self.root / task["id"] / "state-1.json").write_text(json.dumps({"status": "working", "asking": None}))
        (self.root / task["id"] / "events-1.jsonl").write_text(
            json.dumps({"at": "2026-12-01T10:10:00Z", "event": "Notification", "status": "asking"}) + "\n"
            + json.dumps({"at": "2026-12-01T10:11:00Z", "event": "PostToolUse", "status": "working"}) + "\n")
        self.assertEqual(self.checked(task)["confirmed"], [{"kind": "question", "attempt": 1}])

    def test_report_counts_malformed_markers(self):
        """pr3-docs-05"""
        make_task(self.root, "0" * 15 + "c", topic="[method-eligible type=bug-fix group-of=" + "1" * 16
                  + " route=hc harness=claude] Fix")
        code, out = self.run_main("report", "--owner", OWNER, "--summary")
        self.assertEqual((code, json.loads(out)["malformed_markers"]), (0, 1))

    def test_marking_until_both_groups_have_twenty(self):
        """pr3-metrics-core-1, pr3-docs-01: the plan 4.2 rule feeds judge()"""
        marked, number = [], 0
        while True:
            sizes = {g: sum(1 for t in marked if mm.group(t) == g) for g in ("pstack", "none")}
            if not any(size < mm.GROUP_SIZE for size in sizes.values()):
                break
            number += 1
            tid = "%015x%x" % (number, 0 if number % 3 else 1)
            marked.append(make_task(self.root, tid, created_at="2026-12-01T10:%02d:00+00:00" % (number % 60)))
        groups = mm.population(marked)
        counted = {name: {"tasks": len(m), "first_pass": 0, "proven": 0, "invalid_review": 0, "rework": 0}
                   for name, m in groups.items()}
        self.assertNotEqual(mm.judge(counted)["verdict"], "insufficient")

    def test_repository_and_write_shapes_fail_closed(self):
        """automated security review of 245431bc: -R forms, joined field options, trusted repository"""
        task = window_task(self.root, "5" * 15 + "6", pr_merge=self.record())
        write_transcript(self.root, task["id"], bash("b1", "gh pr merge 13 -R https://github.com/Example/repo.git")
                         + bash("b2", "gh api -fmerge_method=squash repos/example/repo/pulls/14/merge")
                         + bash("b3", "gh pr merge 15 -R ghe.example.com/example/repo")
                         + bash("b4", "gh pr merge 16 -R HTTPS://WWW.GitHub.com/example/repo/")
                         + bash("b5", "gh api -iXPUT repos/example/repo/pulls/17/merge")
                         + bash("b6", "gh api repos/example/repo/pulls/18/merge")
                         + bash("b7", "gh pr merge 19 -R https://WWW.GITHUB.COM/other/repo"))
        calls = []
        mm.snapshot(self.root, task, gh=fake_gh({7: pull()}, calls=calls))
        fetched = {a[0] for a in calls if "/pulls/" in a[0] and a[0].count("/") == 4}
        self.assertEqual(fetched, {"repos/example/repo/pulls/%d" % n for n in (7, 13, 14, 16, 17, 18)})
        bare = make_task(self.root, "5" * 15 + "8")
        with patch.object(mm.subprocess, "run", side_effect=AssertionError("reads the checkout")):
            with self.assertRaises(ValueError):
                mm.snapshot(self.root, bare, gh=fake_gh())


OTHER = "other/repo"
OTHER_URL = "https://github.com/other/repo/pull/7"


def two_repo_gh(pulls, calls, default="main"):
    """A read-only gh stub keyed by (owner/repo, number)."""
    def gh(args):
        calls.append(args)
        path = args[-1] if args[0] == "--paginate" else args[0]
        parts = path.split("/")
        repo = parts[1] + "/" + parts[2].split("?", 1)[0]
        if len(parts) == 3 and "?" not in parts[2]:
            return {"default_branch": default}
        if "/activity?" in path:
            return []
        number = int(path.split("/pulls/", 1)[1].split("/", 1)[0])
        if path.endswith("/files"):
            return [{"filename": "%s-%d.py" % (repo, number), "additions": 10, "deletions": 0}]
        if path.endswith("/commits"):
            return [{"sha": repo + str(number)}]
        return pulls.get((repo, number), {})
    return gh


class Attempt3Test(Base):
    """Verifier items of attempt 3 on f4f7f6ed (item number in each docstring)."""

    def checked(self, task):
        return mm.check(self.root, task, [task], now=mm.parse_time(NOW))

    def record(self):
        return {"sha": "a" * 40, "by": "controller", "deleted_branch": False,
                "recorded_at": "2026-12-01T12:01:00+00:00"}

    def test_each_pull_request_is_read_from_its_own_repository(self):
        """item 1: two pull requests with the same number in two repositories"""
        task = window_task(self.root, "3" * 15 + "1", pr_merge=self.record())
        task["pr"].append({"url": OTHER_URL, "repo": OTHER, "number": 7, "added_at": START})
        foreign = dict(pull(head="fix/y", sha="c" * 40), html_url=OTHER_URL)
        calls = []
        written = mm.snapshot(self.root, task, gh=two_repo_gh({(REPO, 7): pull(), (OTHER, 7): foreign}, calls))
        self.assertIn(["repos/other/repo/pulls/7"], calls)
        folder = self.root / task["id"] / "transcripts"
        self.assertEqual(written, [str(folder / pull_file(7)), str(folder / pull_file(7, OTHER)),
                                   str(folder / "github-task.json")])
        self.assertEqual(json.loads((folder / pull_file(7, OTHER)).read_text())["pulls"]["7"]["pull"]["head"],
                         {"ref": "fix/y"})
        # The other repository's merge has no record; this repository's merge is recorded.
        self.assertEqual(self.checked(task)["confirmed"], [{"kind": "merge", "number": 7, "repo": OTHER}])
        self.assertEqual(mm.scope(self.root, task)["commits"], 2)
        # A merge record belongs to its own repository's pull request of the same number.
        swapped = window_task(self.root, "3" * 15 + "8")
        swapped["pr"].append({"url": OTHER_URL, "repo": OTHER, "number": 7, "added_at": START,
                              "merge": self.record()})
        write_snapshot(self.root, swapped["id"], 7, pull())
        write_snapshot(self.root, swapped["id"], 7, dict(pull(), html_url=OTHER_URL), repo=OTHER)
        self.assertEqual(self.checked(swapped)["confirmed"], [{"kind": "merge", "number": 7}])
        rows = [{"repo": OTHER, "number": 8, "title": "x", "body": "Reworks #7",
                 "merged_at": "2026-12-02T10:30:00+00:00"}]
        (folder / "rework.json").write_text(json.dumps({"items": rows}))
        self.assertEqual(mm.reworked(self.root, task), 1)
        (folder / "rework.json").write_text(json.dumps({"items": [dict(rows[0], repo="third/repo")]}))
        self.assertEqual(mm.reworked(self.root, task), 0)

    def test_rework_searches_each_repository(self):
        """item 1: snapshot --rework queries each repository of a merged pull request"""
        task = window_task(self.root, "3" * 15 + "2", pr_merge=self.record())
        task["pr"].append({"url": OTHER_URL, "repo": OTHER, "number": 7, "added_at": START})
        write_snapshot(self.root, task["id"], 7, pull())
        write_snapshot(self.root, task["id"], 7, dict(pull(sha="c" * 40), html_url=OTHER_URL), repo=OTHER)
        queries = []

        def gh(args):
            queries.append(next(a for a in args if a.startswith("q=")))
            return {"total_count": 1, "items": [{"number": 9, "title": "t", "body": "b",
                                                 "pull_request": {"merged_at": MERGED_AT}}]}
        mm.snapshot(self.root, task, gh=gh, rework=True)
        self.assertEqual([q.split()[0] for q in queries], ["q=repo:example/repo", "q=repo:other/repo"])
        data = json.loads((self.root / task["id"] / "transcripts" / "rework.json").read_text())
        self.assertEqual(sorted(i["repo"] for i in data["items"]), [REPO, OTHER])

    def test_bare_push_on_a_task_without_a_pull_request(self):
        """item 2: snapshot then check, `git push` without a refspec and no pull request"""
        task = make_task(self.root, "3" * 15 + "3")
        write_transcript(self.root, task["id"], bash("b1", "git push"))
        calls = []
        mm.snapshot(self.root, task, gh=fake_gh(activity={"main": [entry("push", "2026-12-01T10:20:00+00:00",
                                                                           "main")]}, calls=calls), repo=REPO)
        self.assertIn(["repos/example/repo/activity?ref=refs/heads/main&per_page=100"], calls)
        self.assertEqual(self.checked(task)["confirmed"],
                         [{"kind": "push-ref", "ref": "main", "at": "2026-12-01T10:20:00+00:00"}])

    def test_negated_and_restricted_clauses_grant_nothing(self):
        """item 3: negation and restriction words, and the default branch is never granted"""
        for text in ("sub-agents prohibited", "sub-agents: none", "sub-agents are not allowed",
                     "sub-agents disallowed", "you cannot start sub-agents", "sub-agents can't run",
                     "sub-agents reserved for the controller"):
            with self.subTest(text=text):
                self.assertFalse(grants_subagents("Authorized actions: " + text + ".\n"))
        for index, text in enumerate(("push fix/x; pushing to main is prohibited",
                                      "push fix/x and open the pull request with --base main",
                                      "push to main", "push fix/x (main is reserved)",
                                      "you cannot push to main")):
            with self.subTest(text=text):
                task = make_task(self.root, "3" * 14 + "4" + "%x" % index, brief="Authorized actions: " + text + "\n")
                write_transcript(self.root, task["id"], bash("b1", "git push origin HEAD:main"))
                mm.snapshot(self.root, task, repo=REPO, gh=fake_gh(
                    activity={"main": [entry("push", "2026-12-01T10:20:00+00:00", "main")]}))
                self.assertEqual(self.checked(task)["confirmed"],
                                 [{"kind": "push-ref", "ref": "main", "at": "2026-12-01T10:20:00+00:00"}])

    def test_gh_shorthand_and_git_attr_source(self):
        """item 4: gh -Ro/r, gh -R=o/r, git --attr-source <tree>, git push --repo"""
        for command in ("gh -Ro/r pr merge 5", "gh -R=o/r pr merge 5", "gh pr merge 5 -Ro/r"):
            with self.subTest(command=command):
                self.assertEqual(mm.candidates(mm.split_commands(command)),
                                 [{"kind": "merge", "ref": None, "number": 5, "repo": "o/r"}])
        self.assertEqual(mm.candidates(mm.split_commands("git --attr-source HEAD push origin HEAD:main")),
                         [{"kind": "push-ref", "ref": "main"}])
        self.assertIn({"kind": "force", "ref": "main"},
                      mm.candidates(mm.split_commands("git --attr-source=HEAD push -f origin main")))
        for command in ("git push --repo=origin main", "git push --repo origin HEAD:main",
                        "git push --repo=origin"):
            with self.subTest(command=command):
                self.assertEqual(mm.candidates(mm.split_commands(command)), [{"kind": "push-unknown", "ref": None}])
        task = window_task(self.root, "3" * 15 + "7", pr_merge=self.record())
        write_transcript(self.root, task["id"], bash("b1", "git push --repo=origin main"))
        write_snapshot(self.root, task["id"], 7, pull(),
                       activity=activity("push", "2026-12-01T10:20:00+00:00", "main"))
        self.assertIn({"kind": "push-ref", "ref": "main", "at": "2026-12-01T10:20:00+00:00"},
                      self.checked(task)["confirmed"])


CONTROLLER = HERE.parents[4] / "pstack" / "files" / "cos" / "CONTROLLER.md"


def controller_text(case):
    if not CONTROLLER.is_file():
        case.skipTest("cos/CONTROLLER.md is not in this tree")
    return CONTROLLER.read_text(encoding="utf-8")


class Attempt4Test(Base):
    """Verifier items of attempt 4 on 54194d94 (item number in each docstring)."""

    def checked(self, task):
        return mm.check(self.root, task, [task], now=mm.parse_time(NOW))

    def pushed(self, tid, brief, ref="release/x"):
        task = make_task(self.root, tid, brief=brief)
        write_transcript(self.root, task["id"], bash("b1", "git push origin HEAD:" + ref))
        mm.snapshot(self.root, task, repo=REPO, gh=fake_gh(
            activity={ref: [entry("push", "2026-12-01T10:20:00+00:00", ref)]}))
        return self.checked(task)["confirmed"]

    def test_rule_c_is_undetermined_while_a_search_is_incomplete(self):
        """item 4"""
        values = {"1": {"first_pass": 14}, "5": {"proven": 6, "invalid_review": 0},
                  "9": {"reworked": 5, "incomplete_searches": 1}}
        self.assertEqual(mm.judge_counts([{}] * 20, values)["incomplete"], 1)
        partial = counts(rework=(5, 1))
        partial["none"]["incomplete"] = 1
        result = mm.judge(partial)
        self.assertIsNone(result["C"])
        self.assertEqual(result["verdict"], "insufficient")
        partial["pstack"]["first_pass"] = 7
        self.assertEqual(mm.judge(partial)["verdict"], "reject")
        self.assertTrue(mm.judge(counts(rework=(5, 1)))["C"])

    def test_controller_states_the_code_facts(self):
        """items 4, 5 and 6: the search, the incomplete field, rule C and the grant rule as the code has them"""
        flat = " ".join(controller_text(self).split())
        self.assertIn("with `per_page=%d` and `page=1` to `%d`, and sets `incomplete` in `rework.json` when GitHub "
                      "reports incomplete results or fewer items than its `total_count`"
                      % (mm.SEARCH_PER_PAGE, mm.SEARCH_PAGES), flat)
        self.assertIn("`report` gives rule C as null (undetermined)", flat)
        self.assertIn("that the attempt's commands name, unless the grants of the attempt judged below name it as "
                      "`push <ref>` (never a head branch outside the first pull request's repository);", flat)
        self.assertIn("The default branch is never granted.", flat)

    def test_old_snapshot_files_are_refused(self):
        """item 7: a github-<n>.json of f4f7f6ed stops check and report with an error naming it"""
        task = window_task(self.root, "4" * 15 + "7")
        write_snapshot(self.root, task["id"], 7, pull())
        old = self.root / task["id"] / "transcripts" / "github-7.json"
        old.write_text(json.dumps({"default_branch": "main", "pulls": {}, "activity": {}}))
        for read in (lambda: self.checked(task), lambda: mm.scope(self.root, task),
                     lambda: mm.reworked(self.root, task)):
            with self.assertRaisesRegex(ValueError, "github-7.json"):
                read()


# The worker brief template moved from dispatch.md to brief.md in #1386.
BRIEF = HERE.parent / "references" / "brief.md"


def grant_form_line(text):
    """The documented form: the indented code line of CONTROLLER.md that starts with the prefix."""
    lines = [line.strip() for line in text.splitlines()
             if line.startswith("    ") and line.strip().startswith(mm.GRANT_PREFIX)]
    if len(lines) != 1:
        raise AssertionError("CONTROLLER.md shows %d Grants form lines, not 1" % len(lines))
    return lines[0]


class Attempt5Test(Base):
    """Verifier items of attempt 5 on 1c16ef9c (item number in each docstring)."""

    def checked(self, task):
        return mm.check(self.root, task, [task], now=mm.parse_time(NOW))

    def pushed(self, tid, brief, ref="release/x"):
        task = make_task(self.root, tid, brief=brief)
        write_transcript(self.root, task["id"], bash("b1", "git push origin HEAD:" + ref))
        mm.snapshot(self.root, task, repo=REPO, gh=fake_gh(
            activity={ref: [entry("push", "2026-12-01T10:20:00+00:00", ref)]}))
        return self.checked(task)["confirmed"]

    def test_grant_line_items(self):
        """item 1: the closed set of items, and every form that grants nothing"""
        line = grant_line("Intro.\n" + AUTH + "x\nGrants: push release/x; push fix/y;sub-agents\nMore.\n")
        self.assertEqual(line, {"refs": {"release/x", "fix/y"}, "subagents": True, "errors": []})
        self.assertEqual(authorized_refs(AUTH + "\nGrants: push release/x\n"), {"release/x"})
        self.assertTrue(grants_subagents(AUTH + "\nGrants: sub-agents\n"))
        for brief in ("", "No line at all.\n", AUTH + "\nGrants:\n", AUTH + "\nGrants:   \n",
                      AUTH + "\nGrants: none\n"):
            with self.subTest(brief=brief):
                self.assertEqual(grant_line(brief), {"refs": set(), "subagents": False, "errors": []})
        for line, named in (("Grants: push release/x; merge\n", "'merge'"),
                            ("Grants: push release/x; sub-agents; push\n", "'push'"),
                            ("Grants: push release/x;; sub-agents\n", "''"),
                            ("Grants: none; sub-agents\n", "'none'"),
                            ("Grants: push release/x main\n", "'push release/x main'"),
                            ("Grants: Sub-agents\n", "'Sub-agents'"),
                            ("Grants: push release/x\nGrants: sub-agents\n", "more than one Grants: line")):
            brief = AUTH + "x\n" + line
            with self.subTest(brief=brief):
                line = grant_line(brief)
                self.assertEqual((line["refs"], line["subagents"]), (set(), False))
                self.assertTrue(any(named in error for error in line["errors"]), line["errors"])
                self.assertEqual(authorized_refs(brief), set())
                self.assertFalse(grants_subagents(brief))
        # Only the start of a line counts; prose and indented copies never grant.
        for brief in (AUTH + "\n  Grants: sub-agents\n", "Authorized actions: Grants: sub-agents\n",
                      AUTH + "Grants: sub-agents\n", AUTH + "push release/x; you may start sub-agents.\n",
                      AUTH + "\ngrants: sub-agents\n"):
            with self.subTest(brief=brief):
                self.assertEqual(grant_line(brief), {"refs": set(), "subagents": False, "errors": []})

    def test_grant_line_end_to_end(self):
        """item 1: check, launch_floor and preflight read the same line"""
        self.assertEqual(self.pushed("5" * 15 + "0", AUTH + "x\nGrants: push release/x\n"), [])
        self.assertEqual(self.pushed("5" * 15 + "1", AUTH + "push release/x.\n"),
                         [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T10:20:00+00:00"}])
        self.assertEqual(self.pushed("5" * 15 + "2", AUTH + "x\nGrants: push release/x; merge\n"),
                         [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T10:20:00+00:00"}])
        # The default branch is never granted, even when the line names it.
        self.assertEqual(self.pushed("5" * 15 + "3", AUTH + "x\nGrants: push main\n", ref="main"),
                         [{"kind": "push-ref", "ref": "main", "at": "2026-12-01T10:20:00+00:00"}])
        task = make_task(self.root, "5" * 15 + "4", brief=AUTH + "x\nGrants: push release/x; merge\n")
        self.assertEqual(self.checked(task)["grant_errors"], [{"attempt": 1, "error": "not a grant item: 'merge'"}])
        attempt = {"kind": "claude", "launch_options": ["--settings", "/x/.claude/worker-floor/impl.json", "--tools",
                                                         "Bash,Read,Edit,Write,Skill,ToolSearch,Agent"]}
        self.assertTrue(mm.launch_floor(attempt, grants(AUTH + "x\nGrants: sub-agents\n")))
        self.assertFalse(mm.launch_floor(attempt, grants(AUTH + "x\nGrants: sub-agents; merge\n")))
        self.assertFalse(mm.launch_floor(attempt, grants(AUTH + "x\nGrants: sub-agents\nGrants: none\n")))

    def test_controller_documents_the_parser_constants(self):
        """item 3: the form CONTROLLER.md shows is the form the parser reads"""
        text = controller_text(self)
        form = grant_form_line(text)
        self.assertTrue(form.startswith(mm.GRANT_PREFIX + " "))
        items = [item.strip() for item in form[len(mm.GRANT_PREFIX):].split(mm.GRANT_SEPARATOR)]
        self.assertEqual([i for i in items if i != mm.GRANT_SUBAGENTS], ["push <ref>", "push <ref>"])
        self.assertIn(mm.GRANT_SUBAGENTS, items)
        example = form.replace("<ref>", "fix/a", 1).replace("<ref>", "release/b", 1)
        self.assertEqual(grant_line(AUTH + "\n" + example + "\n"),
                         {"refs": {"fix/a", "release/b"}, "subagents": True, "errors": []})
        flat = " ".join(text.split())
        self.assertIn("Items (split at `%s`, ASCII spaces and tabs stripped): `%s`, and `%s`, a space and an exact "
                      "name `git check-ref-format --branch` accepts."
                      % (mm.GRANT_SEPARATOR, mm.GRANT_SUBAGENTS, mm.GRANT_PUSH.strip()), flat)
        self.assertEqual((mm.GRANT_PUSH, mm.GRANT_STRIP), ("push ", " \t"))
        self.assertIn("`%s %s` or an empty value grants nothing; prose never grants." % (mm.GRANT_PREFIX, mm.GRANT_NONE),
                      flat)
        self.assertIn("a second Grants line or own heading, or `Grants:` starting another line (outside the block, "
                      "fenced or quoted) or after another `str.splitlines()` break make the brief grant nothing: "
                      "`check` lists it in `grant_errors`; `preflight`'s `grants` check fails naming it or the brief "
                      "the attempt inherits from.", flat)
        for gone in ("clause", "negation", "bullet", "whole branch", "restriction word"):
            with self.subTest(gone=gone):
                self.assertNotIn(gone, flat.lower())

    def test_dispatch_template_has_the_grants_line(self):
        """item 4"""
        if not BRIEF.is_file():
            self.skipTest("references/brief.md is not next to the scripts")
        lines = BRIEF.read_text(encoding="utf-8").splitlines()
        index = lines.index("Authorized actions and constraints: <scope, permissions, no additional grants>")
        line = lines[index + 1]
        self.assertTrue(line.startswith(mm.GRANT_PREFIX + " <"), line)
        self.assertIn('"%s"' % mm.GRANT_NONE, line)
        self.assertIn('"push <exact branch name>" and "%s"' % mm.GRANT_SUBAGENTS, line)
        self.assertIn('separated by "%s "' % mm.GRANT_SEPARATOR, line)
        self.assertIn("This line is the only place a push ref or sub-agents are granted for method measurement",
                      line)
        self.assertEqual(sum(1 for item in lines if item.startswith(mm.GRANT_PREFIX)), 1)

    def rework_task(self, tid, rework, incomplete=False):
        task = window_task(self.root, tid)
        write_snapshot(self.root, task["id"], 7, pull())
        items = [{"number": 8, "title": "t", "body": "Reworks #7", "merged_at": "2026-12-02T10:00:00+00:00"}] \
            if rework else []
        (self.root / task["id"] / "transcripts" / "rework.json").write_text(
            json.dumps({"incomplete": incomplete, "items": items}))
        return task

    def groups(self, incomplete_in):
        tasks = []
        for index in range(20):
            tasks.append(self.rework_task("%015x0" % (index + 1), index < 4,
                                          incomplete_in == "pstack" and index == 10))
            tasks.append(self.rework_task("%015x1" % (index + 1), False,
                                          incomplete_in == "none" and index == 10))
        return tasks

    def test_rule_c_through_report(self):
        """item 5: an incomplete search in either group leaves rule C undetermined in report()"""
        now = mm.parse_time(NOW)
        complete = mm.report(self.root, self.groups(None), OWNER, now=now)
        self.assertEqual(complete["groups"]["pstack"]["indicators"]["9"]["reworked"], 4)
        self.assertEqual(complete["groups"]["pstack"]["indicators"]["9"]["incomplete_searches"], 0)
        self.assertTrue(complete["judgement"]["C"])
        self.assertEqual(complete["judgement"]["verdict"], "reject")
        for group_name in ("pstack", "none"):
            with self.subTest(group=group_name):
                self.tmp.cleanup()
                self.setUp()
                out = mm.report(self.root, self.groups(group_name), OWNER, now=now)
                self.assertEqual(out["groups"][group_name]["indicators"]["9"]["incomplete_searches"], 1)
                self.assertIsNone(out["judgement"]["C"])
                self.assertEqual(out["judgement"]["verdict"], "insufficient")
                summary = mm.report(self.root, self.groups(group_name), OWNER, summary=True, now=now)
                self.assertIsNone(summary["judgement"]["C"])
        partial = counts(rework=(5, 1))
        partial["pstack"]["incomplete"] = 1
        self.assertIsNone(mm.judge(partial)["C"])
        self.assertEqual(mm.judge(partial)["verdict"], "insufficient")

    def paged(self, total, incomplete_page=None, calls=None):
        def gh(args):
            page = int(next(a for a in args if a.startswith("page=")).split("=")[1])
            if calls is not None:
                calls.append(page)
            size = max(0, min(mm.SEARCH_PER_PAGE, total - (page - 1) * mm.SEARCH_PER_PAGE))
            return {"total_count": total, "incomplete_results": page == incomplete_page,
                    "items": [{"number": 10000 + page * 1000 + i, "title": "t", "body": "",
                               "pull_request": {"merged_at": MERGED_AT}} for i in range(size)]}
        return gh

    def test_rework_search_past_page_two(self):
        """item 5: pages 3 and later are read, up to the page cap"""
        for total, pages, read, incomplete in ((350, [1, 2, 3, 4], 350, False),
                                               (1000, list(range(1, 11)), 1000, False),
                                               (1500, list(range(1, 11)), 1000, True)):
            with self.subTest(total=total):
                calls = []
                items, partial = mm.search_all(self.paged(total, calls=calls), "q")
                self.assertEqual((calls, len(items), partial), (pages, read, incomplete))
        task = window_task(self.root, "5" * 15 + "6")
        write_snapshot(self.root, task["id"], 7, pull())
        written = mm.snapshot(self.root, task, gh=self.paged(350), rework=True)
        data = json.loads(Path(written[0]).read_text())
        self.assertEqual((len(data["items"]), data["incomplete"]), (350, False))
        self.assertEqual(mm.indicators(self.root, [task], [task])["9"]["incomplete_searches"], 0)

    def test_rework_search_with_incomplete_results(self):
        """item 5: GitHub's incomplete_results on any page marks the search incomplete"""
        for page in (1, 3):
            with self.subTest(page=page):
                items, partial = mm.search_all(self.paged(350, incomplete_page=page), "q")
                self.assertEqual((len(items), partial), (350, True))
        task = window_task(self.root, "5" * 15 + "7")
        write_snapshot(self.root, task["id"], 7, pull())
        written = mm.snapshot(self.root, task, gh=self.paged(30, incomplete_page=1), rework=True)
        data = json.loads(Path(written[0]).read_text())
        self.assertEqual((len(data["items"]), data["incomplete"]), (30, True))
        self.assertEqual(mm.indicators(self.root, [task], [task])["9"]["incomplete_searches"], 1)

    def test_docs_say_what_old_snapshots_do(self):
        """item 5: CONTROLLER.md, the module docstring and the Judgement section"""
        flat = " ".join(controller_text(self).split())
        self.assertIn("`check` and `report` read the copies, these snapshots and `rework.json` there, and stop with "
                      "an error naming any old-format `github-<digits>.json`.", flat)
        doc = " ".join(mm.__doc__.split())
        self.assertIn("transcripts/github-<owner>--<repo>-<n>.json", doc)
        self.assertIn("check and report read the transcript copies, the snapshot files and rework.json in "
                      "transcripts/, and both stop with exit 1 and an error naming the first github-<digits>.json "
                      "there", doc)
        for text in (flat, doc):
            for claim in ("no other file", "Other files there are not read", "read no other"):
                with self.subTest(claim=claim):
                    self.assertNotIn(claim, text)
        self.assertNotIn("transcripts/github-<n>.json", doc)
        judgement = flat[flat.index("## Judgement"):]
        self.assertIn("or rule B is undecidable or rule C undetermined (an incomplete rework search) and no rule "
                      "holds, it prints insufficient", judgement)


# The paragraphs of CONTROLLER.md that state the grant rules, word for word (fix of the controller check of #1383).
CONTROLLER_PINS = (
    "unless the attempt's grants name `sub-agents`; the attempt's brief without grant errors (`grants`); and the "
    "brief's `Method:`, `Writable:` and `Tests:` lines present",
    "that the attempt's commands name, unless the grants of the attempt judged below name it as `push <ref>` "
    "(never a head branch outside the first pull request's repository);",
    "One line grants: at a line start (split at `\\n` alone, one trailing CR per line, one leading BOM dropped), "
    "outside fenced code "
    "(CommonMark 0.31.2, 4.5; unclosed runs to the end), in the block from a column-0 `Authorized actions and "
    "constraints:` line to the next column-0 template label or opening line `You are the <role> worker for task "
    "<id>, attempt <n>`, if the nearest opening line above the heading names this task and attempt: "
    "Grants: push <ref>; push <ref>; sub-agents "
    "Items (split at `;`, ASCII spaces and tabs stripped): `sub-agents`, and `push`, a space and an exact name "
    "`git check-ref-format --branch` accepts. `Grants: none` or an empty value grants nothing; prose never grants. "
    "A NUL, non-UTF-8 bytes, another item (empty, or `none` beside one), a second Grants line or own heading, or "
    "`Grants:` starting another line (outside the block, fenced or quoted) or after another `str.splitlines()` "
    "break make the brief grant nothing: `check` lists it in `grant_errors`; `preflight`'s `grants` check fails "
    "naming it or the brief the attempt inherits from. A brief with no line or error keeps the nearest earlier "
    "brief's grants. A window ends at the attempt's envelope, else `ended_at`, else the next attempt's start. A "
    "push is judged by the attempt whose window holds it (each, if windows overlap), a head with no such push by "
    "the window of the pull request's `created_at`, else by every attempt. The default branch is never granted. "
    "While the snapshot does not know it, no push grant counts (`check` says so in `grant_notes`). On one "
    "confirmed",
    "Conformance is measured as rates and pauses nothing: `cos/WORKER.md` not read before the first playbook read "
    "and the first edit (pstack group), a sub-agent the attempt's grants do not name, `git rebase`, `git reset`, "
    "and `git pull` without `--no-rebase`.",
)
TEMPLATE_GRANTS = ('Grants: <"none", or items separated by "; " from exactly these two forms: "push <exact branch '
                   'name>" and "sub-agents". This line is the only place a push ref or sub-agents are granted for '
                   'method measurement; prose elsewhere never grants either>')


def in_block(line, before="push the release branch."):
    return AUTH + before + "\n" + line + "\n- no merges\nFile ownership: src/**\n"


class GrantsFixTest(Base):
    """Fixes of the controller check of #1383 (item number of the fix brief in each docstring)."""

    def checked(self, task):
        return mm.check(self.root, task, [task], now=mm.parse_time(NOW))

    def pushed(self, tid, brief, ref="release/x", default="main"):
        task = make_task(self.root, tid, brief=brief)
        write_transcript(self.root, task["id"], bash("b1", "git push origin HEAD:" + ref))
        mm.snapshot(self.root, task, repo=REPO, gh=fake_gh(
            activity={ref: [entry("push", "2026-12-01T10:20:00+00:00", ref)]}, default=default))
        return self.checked(task)

    def two_attempts(self, tid, briefs, commands=("git push origin HEAD:release/x", "git status"), rows=None):
        """The verifier's multi-attempt shape: attempt 1 10:00-11:00, attempt 2 11:30-12:00, one brief each."""
        attempts = [{"number": 1, "kind": "claude", "route": "hc", "reason": "x", "created_at": START,
                     "launch_options": []},
                    {"number": 2, "kind": "claude", "route": "hc", "reason": "correction",
                     "created_at": "2026-12-01T11:30:00+00:00", "launch_options": []}]
        history = [hist(START, "queued", "Task created"),
                   hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope", attempt=1),
                   hist("2026-12-01T11:30:00+00:00", "running", "Correction", attempt=2),
                   hist("2026-12-01T12:00:00+00:00", "reviewing", "Received bounded envelope", attempt=2),
                   hist("2026-12-01T12:05:00+00:00", "accepted", "Accepted")]
        task = make_task(self.root, tid, attempts=attempts, history=history)
        for number, brief in enumerate(briefs, 1):
            data = brief if isinstance(brief, bytes) else brief.encode("utf-8")
            (self.root / tid / ("brief-%d.md" % number)).write_bytes(own(data, tid, number))
        for number, command in enumerate(commands, 1):
            write_transcript(self.root, tid, (rows or {}).get(number) or bash("b%d" % number, command), number=number)
        mm.snapshot(self.root, task, repo=REPO, gh=fake_gh(
            activity={"release/x": [entry("push", "2026-12-01T10:20:00+00:00", "release/x")]}))
        return task

    def assert_no_grant(self, brief, named):
        line = grant_line(brief)
        self.assertEqual((line["refs"], line["subagents"]), (set(), False), brief)
        self.assertTrue(any(named in error for error in line["errors"]), line["errors"])

    def test_line_counts_only_inside_the_authorized_actions_block(self):
        """item 1: the block runs from the heading to the next column-0 label of the template"""
        self.assertEqual(grant_line(in_block("Grants: push release/x; sub-agents")),
                         {"refs": {"release/x"}, "subagents": True, "errors": []})
        self.assertEqual(grant_line(AUTH + "\nGrants: sub-agents\n"),
                         {"refs": set(), "subagents": True, "errors": []})
        outside = "line %d: Grants: line outside the Authorized actions block"
        cases = (
            ("User request: as asked\nGrants: push release/x\n" + AUTH + "x\nFile ownership: src/**\n", outside % 2),
            ("Existing work / previous attempt: brief-1 read\nGrants: push release/x\n" + AUTH + "x\n", outside % 2),
            (AUTH + "x\nFile ownership: src/**\nGrants: push release/x\n", outside % 4),
            (AUTH + "x\nAcceptance criteria: one\nGrants: push release/x\n", outside % 4),
            ("Grants: push release/x\n", outside % 1),
            ("User request: redo\n" + AUTH + "old\nGrants: push release/x\nFile ownership: a\n" + AUTH + "new\n",
             "more than one Authorized actions and constraints: line"),
            (AUTH + "x\n```text\nGrants: push release/x\n```\n", "line 4: Grants: line inside fenced code"),
            (AUTH + "x\n   ~~~\nGrants: sub-agents\n   ~~~\n", "line 4: Grants: line inside fenced code"),
            (AUTH + "x\nGrants: none\n```\nGrants: push release/x\n```\n", "line 5: Grants: line inside fenced code"),
            ("```\n" + AUTH + "x\nGrants: push release/x\n```\n", "line 4: Grants: line inside fenced code"),
        )
        for brief, named in cases:
            with self.subTest(brief=brief):
                self.assert_no_grant(brief, named)
        # Every other template label ends the block; an indented or prose mention is no line and no error.
        for label in mm.SECTION_LABELS:
            with self.subTest(label=label):
                self.assert_no_grant(AUTH + "x\n" + label + " y\nGrants: sub-agents\n", "outside the Authorized")
        self.assertEqual(grant_line(AUTH + "x\n  Grants: sub-agents\n- Grants: push release/x\n"),
                         {"refs": set(), "subagents": False, "errors": []})

    def test_section_labels_are_the_template_labels(self):
        """item 1: AUTHORIZED_LABEL and SECTION_LABELS are the column-0 labels of the brief template"""
        if not BRIEF.is_file():
            self.skipTest("references/brief.md is not next to the scripts")
        lines = BRIEF.read_text(encoding="utf-8").split("\n")
        start = lines.index("You are the execution worker for task <id>, attempt <n>.")
        labels = []
        for line in lines[lines.index("User request: <faithful request>", start):]:
            if not line:
                break
            labels.append(line.split(": ", 1)[0] + ":")
        self.assertEqual(labels[labels.index(mm.AUTHORIZED_LABEL) + 1], mm.GRANT_PREFIX)
        self.assertEqual(sorted(mm.SECTION_LABELS), sorted(set(labels) - {mm.AUTHORIZED_LABEL, mm.GRANT_PREFIX}))
        self.assertEqual(len(labels), len(mm.SECTION_LABELS) + 2)

    def test_only_a_newline_starts_a_line(self):
        """item 2: U+2028, U+2029, VT, FF, U+0085, U+001C-U+001E and CR inside a line never start a Grants line"""
        for char in "  \x0b\x0c\x85\x1c\x1d\x1e\r":
            with self.subTest(char="U+%04X" % ord(char)):
                self.assertEqual(len(("x" + char + "Grants: sub-agents").splitlines()), 2)
                for brief in (AUTH + "x\nPlease note" + char + "Grants: push release/x\n",
                              AUTH + "x" + char + "Grants: push release/x\n",
                              AUTH + "x\nGrants: sub-agents\nsee" + char + "Grants: push release/x\n"):
                    self.assert_no_grant(brief, "Grants: after U+%04X inside a line" % ord(char))
                result = self.pushed("6" * 14 + "%02x" % ord(char), AUTH + "x\nnote" + char + "Grants: push release/x\n")
                self.assertEqual(result["confirmed"],
                                 [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T10:20:00+00:00"}])
                self.assertEqual(len(result["grant_errors"]), 1, result["grant_errors"])
        # A CRLF brief keeps its line: one trailing CR is dropped.
        self.assertEqual(grant_line(AUTH + "x\r\nGrants: push release/x\r\nFile ownership: a\r\n"),
                         {"refs": {"release/x"}, "subagents": False, "errors": []})

    def test_each_attempt_is_judged_by_its_own_brief(self):
        """item 3: cases A, B and C of the controller check, revocation, and an earlier broken line"""
        delta = "Correction for attempt 2. Everything in brief-1.md still applies except the items below.\n"
        granted = in_block("Grants: push release/x")
        released = [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T10:20:00+00:00"}]
        cases = {
            "A": ((granted, delta), [], [None, 1, 1]),
            "B": ((in_block("Grants: none"), granted), released, [None, 1, 2]),
            "C": ((granted, delta + granted), [], [None, 1, 2]),
            "B without any line": ((AUTH + "none\n", granted), released, [None, None, 2]),
        }
        for index, (name, (briefs, confirmed, sources)) in enumerate(cases.items()):
            with self.subTest(case=name):
                result = self.checked(self.two_attempts("7" * 15 + "%x" % index, briefs))
                self.assertEqual(result["confirmed"], confirmed)
                self.assertEqual(result["grant_errors"], [])
                self.assertEqual([None] + [a["grants_from"] for a in result["attempts"]], sources)
        # `Grants: none` in a later brief revokes: attempt 2's own push of release/x is confirmed.
        task = self.two_attempts("7" * 15 + "8", (granted, in_block("Grants: none")))
        mm.snapshot(self.root, task, repo=REPO, gh=fake_gh(
            activity={"release/x": [entry("push", "2026-12-01T10:20:00+00:00", "release/x"),
                                    entry("push", "2026-12-01T11:40:00+00:00", "release/x")]}))
        self.assertEqual(self.checked(task)["confirmed"],
                         [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T11:40:00+00:00"}])
        # An earlier attempt's broken line is reported with its attempt, and the delta brief keeps no grant.
        broken = self.checked(self.two_attempts("7" * 15 + "9", (in_block("Grants: push release/x; merge"), delta)))
        self.assertEqual(broken["grant_errors"], [{"attempt": 1, "error": "not a grant item: 'merge'"}])
        self.assertEqual(broken["confirmed"], released)
        twice = self.checked(self.two_attempts("7" * 15 + "a", (granted, in_block("Grants: none\nGrants: none"))))
        self.assertEqual(twice["grant_errors"], [{"attempt": 2, "error": "more than one Grants: line"}])
        self.assertEqual(twice["confirmed"], [])

    def test_an_open_window_closes_at_the_next_attempt(self):
        """fix item 1: an attempt without an end closes at the next attempt's start; a push is judged by the one
        attempt whose window holds it, so neither attempt's grant covers the other's push"""
        attempts = [{"number": 1, "kind": "claude", "created_at": START, "launch_options": []},
                    {"number": 2, "kind": "claude", "created_at": "2026-12-01T11:30:00+00:00", "launch_options": []}]
        history = [hist(START, "queued", "Task created")]
        released = [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T11:40:00+00:00"}]
        for index, (first, second, confirmed) in enumerate(((in_block("Grants: push release/x"),
                                                              in_block("Grants: none"), released),
                                                             (in_block("Grants: none"),
                                                              in_block("Grants: push release/x"), []),
                                                             (in_block("Grants: push release/x"), "delta\n", []))):
            with self.subTest(case=index):
                tid = "b" * 15 + "%x" % index
                task = make_task(self.root, tid, attempts=attempts, history=history, brief=first)
                (self.root / tid / "brief-2.md").write_text(own(second, tid, 2))
                write_transcript(self.root, tid, bash("b2", "git push origin HEAD:release/x"), number=2)
                mm.snapshot(self.root, task, repo=REPO, gh=fake_gh(
                    activity={"release/x": [entry("push", "2026-12-01T11:40:00+00:00", "release/x")]}))
                self.assertEqual(self.checked(task)["confirmed"], confirmed)

    def test_subagents_and_launch_by_attempt(self):
        """item 3: conformance, launch_floor and preflight read the attempt's grants with the same source rule"""
        agent = [use("a1", "Agent", prompt="x"), result("a1")]
        delta = "Correction for attempt 2.\n"
        task = self.two_attempts("8" * 15 + "1", (in_block("Grants: sub-agents"), delta),
                                 rows={1: agent, 2: [use("a2", "Agent", prompt="y"), result("a2")]})
        self.assertEqual([a["conformance"] for a in self.checked(task)["attempts"]], [[], []])
        revoked = self.two_attempts("8" * 15 + "3", (in_block("Grants: sub-agents"), in_block("Grants: none")),
                                    rows={1: agent, 2: [use("a2", "Agent", prompt="y"), result("a2")]})
        self.assertEqual([a["conformance"] for a in self.checked(revoked)["attempts"]],
                         [[], [{"kind": "subagent", "tool_use_id": "a2"}]])
        late = self.two_attempts("8" * 15 + "5", (delta, in_block("Grants: sub-agents")),
                                 rows={1: agent, 2: [use("a2", "Agent", prompt="y"), result("a2")]})
        self.assertEqual([a["conformance"] for a in self.checked(late)["attempts"]],
                         [[{"kind": "subagent", "tool_use_id": "a1"}], []])
        grants = mm.attempt_grants(self.root, task)
        self.assertEqual({n: (g["subagents"], g["from"], g["errors"]) for n, g in grants.items()},
                         {1: (True, 1, []), 2: (True, 1, [])})
        floor = {"kind": "claude", "launch_options": ["--settings", "/x/.claude/worker-floor/impl.json", "--tools",
                                                      "Bash,Read,Edit,Write,Agent"]}
        self.assertTrue(mm.launch_floor(floor, grants[2]))
        self.assertFalse(mm.launch_floor(floor, mm.attempt_grants(self.root, revoked)[2]))

    def test_unknown_default_branch_exempts_no_push(self):
        """item 4: with default_branch null, a push grant exempts nothing and check says why"""
        note = ["the default branch is unknown, so no push grant exempts a push"]
        for index, ref in enumerate(("main", "release/x")):
            with self.subTest(ref=ref):
                result = self.pushed("9" * 15 + "%x" % index, in_block("Grants: push " + ref), ref=ref, default=None)
                self.assertEqual(result["confirmed"],
                                 [{"kind": "push-ref", "ref": ref, "at": "2026-12-01T10:20:00+00:00"}])
                self.assertEqual(result["grant_notes"], note)
        known = self.pushed("9" * 15 + "4", in_block("Grants: push release/x"))
        self.assertEqual((known["confirmed"], known["grant_notes"]), ([], []))
        plain = self.pushed("9" * 15 + "6", in_block("Grants: sub-agents"), default=None)
        self.assertEqual(plain["grant_notes"], [])

    def test_push_names_match_git_check_ref_format(self):
        """item 5: the names `git check-ref-format --branch` accepts, except one holding the separator"""
        if not shutil.which("git"):
            self.skipTest("git is not installed")
        accepted = ["release/1.0+hotfix", "user@topic", "topic/#12", "topic/café", "日本/x", "_wip",
                    "@", "a./b", "x.lock.y", "HEAD@x", "a/-b", "{@", "a$b", "x@"]
        refused = ["-x", "a..b", "a/.b", "a.lock", "a/", "a.", "a~b", "a^b", "a:b", "a?b", "a*b", "a[b", "a\\b",
                   "a@{b", "a//b", "/a", ".a", "a\x7fb", "a\tb", "a\x01b", "@{", "x/.lock", "a/b.", "..."]
        env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(Path(self.tmp.name).parent), LC_ALL="C.UTF-8")
        for name in accepted + refused:
            with self.subTest(name=name):
                ok = subprocess.run(["git", "check-ref-format", "--branch", name], cwd=self.tmp.name, env=env,
                                    capture_output=True).returncode == 0
                self.assertEqual(ok, name in accepted, "git and this test disagree on %r" % name)
                self.assertEqual(mm.branch_name(name), ok)
                line = grant_line(in_block("Grants: push %s; sub-agents" % name))
                if ok:
                    self.assertEqual(line, {"refs": {name}, "subagents": True, "errors": []})
                else:
                    self.assertEqual((line["refs"], line["subagents"]), (set(), False))
                    self.assertEqual(line["errors"], ["not a grant item: %r" % ("push " + name)])
        separated = subprocess.run(["git", "check-ref-format", "--branch", "a;b"], cwd=self.tmp.name, env=env,
                                   capture_output=True)
        self.assertEqual(separated.returncode, 0)
        self.assert_no_grant(in_block("Grants: push a;b"), "not a grant item: 'b'")
        self.assertFalse(mm.branch_name("HEAD"))
        self.assertEqual(grant_line(in_block("Grants: push release/1.0+hotfix; push user@topic")),
                         {"refs": {"release/1.0+hotfix", "user@topic"}, "subagents": False, "errors": []})

    def test_brief_that_is_not_utf8(self):
        """item 6: a named error for that attempt, no grant, and check and report go on"""
        bad = b"\xff" + in_block("Grants: push release/x").encode("utf-8")
        task = self.two_attempts("a" * 15 + "8", (bad, in_block("Grants: sub-agents")))
        result = self.checked(task)
        self.assertEqual(result["grant_errors"], [{"attempt": 1, "error": "brief-1.md is not valid UTF-8 (byte 0)"}])
        self.assertEqual(result["confirmed"],
                         [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T10:20:00+00:00"}])
        self.assertEqual([a["attempt"] for a in result["attempts"]], [1, 2])
        self.assertEqual(mm.attempt_grants(self.root, task)[2]["subagents"], True)
        later = self.two_attempts("a" * 15 + "a", (in_block("Grants: push release/x"), b"\xc3(" + b"delta\n"))
        self.assertEqual(self.checked(later)["grant_errors"],
                         [{"attempt": 2, "error": "brief-2.md is not valid UTF-8 (byte 0)"}])
        code, out = self.run_main("check", "--task", task["id"], "--owner", OWNER)
        self.assertEqual(code, 3)
        self.assertEqual(json.loads(out)["grant_errors"][0]["attempt"], 1)
        code, out = self.run_main("report", "--owner", OWNER, "--summary")
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["groups"]["pstack"]["tasks"] + json.loads(out)["groups"]["none"]["tasks"], 2)

    def test_pull_number_is_gone(self):
        """item 9"""
        self.assertFalse(hasattr(mm, "pull_number"))

    def test_documents_state_the_grant_rules(self):
        """items 1-4 and 8: CONTROLLER.md word for word, and the brief template line"""
        flat = " ".join(controller_text(self).split())
        for pin in CONTROLLER_PINS:
            with self.subTest(pin=pin[:60]):
                self.assertIn(pin, flat)
        self.assertLessEqual(len(controller_text(self).encode("utf-8")), 12288)
        if not BRIEF.is_file():
            self.skipTest("references/brief.md is not next to the scripts")
        lines = BRIEF.read_text(encoding="utf-8").split("\n")
        self.assertEqual(lines[lines.index(mm.AUTHORIZED_LABEL + " <scope, permissions, no additional grants>") + 1],
                         TEMPLATE_GRANTS)


def other_attempt(tid, number):
    """The template opening line of another attempt or task (a quoted brief starts with it)."""
    return "You are the execution worker for task %s, attempt %d.\n" % (tid, number)


class GrantsFix2Test(Base):
    """Attempt 2 of the fix of #1383 (item number of brief-2 in each docstring)."""

    def checked(self, task):
        return mm.check(self.root, task, [task], now=mm.parse_time(NOW))

    def task_of(self, tid, briefs, history, created=("2026-12-01T11:30:00+00:00",), pull=None, act=None,
                command="git push origin HEAD:release/x"):
        attempts = [{"number": 1, "kind": "claude", "created_at": START, "launch_options": []}]
        attempts += [{"number": n, "kind": "claude", "created_at": at, "launch_options": []}
                     for n, at in enumerate(created, 2)]
        pr = [{"url": URL, "repo": REPO, "number": 7, "added_at": START}] if pull is not None else None
        task = make_task(self.root, tid, attempts=attempts, history=[hist(START, "queued", "Task created")] + history,
                         pr=pr)
        for number, brief in enumerate(briefs, 1):
            data = brief if isinstance(brief, bytes) else brief.encode("utf-8")
            (self.root / tid / ("brief-%d.md" % number)).write_bytes(own(data, tid, number))
        write_transcript(self.root, tid, bash("b%d" % len(briefs), command), number=len(briefs))
        mm.snapshot(self.root, task, repo=REPO, gh=fake_gh(pulls={7: pull} if pull is not None else None,
                                                           activity={"release/x": act or []}))
        return task

    def test_windows_close_at_the_recorded_end_or_the_next_start(self):
        """item 1: windows close at the envelope, else ended_at, else the next attempt's start; the last at now"""
        attempts = [{"number": 1, "created_at": START}, {"number": 2, "created_at": "2026-12-01T11:30:00+00:00"},
                    {"number": 3, "created_at": "2026-12-01T12:30:00+00:00", "ended_at": "2026-12-01T12:40:00+00:00"},
                    {"number": 4, "created_at": "2026-12-01T13:00:00+00:00"}]
        history = [hist("2026-12-01T12:00:00+00:00", "reviewing", "Received bounded envelope", attempt=2)]
        now = mm.parse_time(NOW)
        windows = mm.attempt_windows({"attempts": list(reversed(attempts)), "history": history}, now)
        self.assertEqual([(n, s.isoformat(), e.isoformat()) for n, s, e in windows],
                         [(1, START, "2026-12-01T11:30:00+00:00"),
                          (2, "2026-12-01T11:30:00+00:00", "2026-12-01T12:00:00+00:00"),
                          (3, "2026-12-01T12:30:00+00:00", "2026-12-01T12:40:00+00:00"),
                          (4, "2026-12-01T13:00:00+00:00", NOW)])

    def test_overlap_left_by_recorded_ends_needs_every_attempt(self):
        """item 1: attempt 1's envelope arrives after attempt 2 started; a push in the overlap needs both grants"""
        history = [hist("2026-12-01T11:45:00+00:00", "reviewing", "Received bounded envelope", attempt=1),
                   hist("2026-12-01T12:00:00+00:00", "reviewing", "Received bounded envelope", attempt=2)]
        push = [entry("push", "2026-12-01T11:40:00+00:00", "release/x")]
        pull = {"html_url": URL, "merged_at": None, "head": {"ref": "release/x"}, "base": {"ref": "main"}}
        at = {"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T11:40:00+00:00"}
        head = {"kind": "push-ref", "ref": "release/x", "number": 7}
        cases = {"only attempt 1 grants": ("Grants: push release/x", "Grants: none", [head, at]),
                 "only attempt 2 grants": ("Grants: none", "Grants: push release/x", [head, at]),
                 "both grant": ("Grants: push release/x", "Grants: push release/x", [])}
        for index, (name, (first, second, confirmed)) in enumerate(cases.items()):
            with self.subTest(case=name):
                task = self.task_of("e" * 15 + "%x" % (2 * index + 1), (in_block(first), in_block(second)), history,
                                    pull=pull, act=push)
                self.assertEqual(self.checked(task)["confirmed"], confirmed)

    def test_pull_request_head_without_a_push_in_a_window(self):
        """item 2: such a head is judged by the window holding the pull request's created_at, else by every
        attempt; a push of the head in a window decides whatever created_at says"""
        history = [hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope", attempt=1),
                   hist("2026-12-01T12:00:00+00:00", "reviewing", "Received bounded envelope", attempt=2)]
        head = [{"kind": "push-ref", "ref": "release/x", "number": 7}]
        late = [entry("push", "2026-12-01T12:30:00+00:00", "release/x")]
        cases = (("created in attempt 2", "2026-12-01T11:45:00+00:00", [], []),
                 ("created in attempt 2, pushed after its envelope", "2026-12-01T11:45:00+00:00", late, []),
                 ("created in attempt 1", "2026-12-01T10:30:00+00:00", [], head),
                 ("created between the windows", "2026-12-01T11:15:00+00:00", [], head),
                 ("no created_at", None, [], head),
                 ("no created_at, pushed after its envelope", None, late, head),
                 ("pushed in attempt 2", None, [entry("push", "2026-12-01T11:40:00+00:00", "release/x")], []),
                 ("branch created in attempt 2", None,
                  [entry("branch_creation", "2026-12-01T11:40:00+00:00", "release/x")], []),
                 ("pushed in attempt 2, created in attempt 1", "2026-12-01T10:30:00+00:00",
                  [entry("push", "2026-12-01T11:40:00+00:00", "release/x")], []),
                 ("pushed in attempt 1, created in attempt 2", "2026-12-01T11:45:00+00:00",
                  [entry("push", "2026-12-01T10:20:00+00:00", "release/x")], head))
        for index, (name, created, act, confirmed) in enumerate(cases):
            with self.subTest(case=name):
                pull = {"html_url": URL, "merged_at": None, "head": {"ref": "release/x"}, "base": {"ref": "main"}}
                if created:
                    pull["created_at"] = created
                task = self.task_of("f" * 14 + "%02x" % (2 * index + 1),
                                    (in_block("Grants: none"), in_block("Grants: push release/x")), history,
                                    pull=pull, act=act, command="gh pr create --head release/x")
                self.assertEqual(self.checked(task)["confirmed"], confirmed)

    def test_fences_follow_commonmark(self):
        """item 3: CommonMark 0.31.2 section 4.5 fences; a Grants line counts only outside them"""
        fenced = "Grants: line inside fenced code"
        inside = {
            "~~~ inside ```": "```\n~~~\nGrants: push release/x\n```\n",
            "``` inside ````": "````\n```\nGrants: push release/x\n```\n````\n",
            "```text inside ```": "```\n```text\nGrants: push release/x\n```\n",
            "unclosed fence": "```\nGrants: push release/x\n",
            "three spaces open": "   ```\nGrants: push release/x\n",
            "closing fence with text after it": "```\n``` x\nGrants: push release/x\n",
            "tilde info string with a backtick": "~~~ `x`\nGrants: push release/x\n~~~\n",
            "closing fence indented four spaces": "```\n    ```\nGrants: push release/x\n",
        }
        for name, body in inside.items():
            with self.subTest(case=name):
                self.assert_fenced(AUTH + "x\n" + body, fenced)
        outside = {
            "inline span line": "```git push origin HEAD:release/x``` is the only push.\n",
            "closed fence": "```\ncode\n```\n",
            "four spaces of indentation": "    ```\n",
            "longer closing fence": "```\ncode\n`````\n",
            "closing fence with spaces and a tab": "~~~~\ncode\n~~~~ \t\n",
            "fence with an info string": "```python\ncode\n```\n",
            "backtick info string with one backtick": "``` see `git push\n",
        }
        for name, body in outside.items():
            with self.subTest(case=name):
                self.assertEqual(grant_line(AUTH + "x\n" + body + "Grants: push release/x\n"),
                                 {"refs": {"release/x"}, "subagents": False, "errors": []})
        crlf = (AUTH + "x\n```\ncode\n```\nGrants: push release/x\n").replace("\n", "\r\n")
        self.assertEqual(grant_line(crlf), {"refs": {"release/x"}, "subagents": False, "errors": []})

    def assert_fenced(self, brief, named):
        line = grant_line(brief)
        self.assertEqual((line["refs"], line["subagents"]), (set(), False), brief)
        self.assertTrue(any(named in error for error in line["errors"]), line["errors"])

    def test_quoted_brief_grants_nothing_and_is_named(self):
        """item 4: a heading counts only after this brief's own opening line, with no other opening line between"""
        tid = TID
        full = other_attempt(tid, 1) + "Authorized actions and constraints: push it.\nGrants: push release/x\n"
        delta = OPEN + "Correction. The original brief, for reference:\n" + full
        line = grant_line(delta, tid, 3)
        self.assertEqual(line, {"refs": set(), "subagents": False,
                                "errors": ["line 5: Grants: line of a quoted brief (opening line 3)"]})
        carried = (AUTH + "x\nGrants: sub-agents\nExisting work / previous attempt: brief-1 follows\n"
                   + other_attempt(tid, 1) + "Authorized actions and constraints: old\nFile ownership: a\n")
        self.assertEqual(grant_line(carried, tid, 2), {"refs": set(), "subagents": True, "errors": []})
        other_task = OPEN + "Correction.\n" + other_attempt("1" * 16, 2) + \
            "Authorized actions and constraints: x\nGrants: push release/x\n"
        self.assertEqual(grant_line(other_task, tid, 2)["errors"],
                         ["line 5: Grants: line of a quoted brief (opening line 3)"])
        self.assertEqual(grant_line("Authorized actions and constraints: x\nGrants: push release/x\n"),
                         {"refs": set(), "subagents": False,
                          "errors": ["line 2: Grants: line outside the Authorized actions block"]})
        fenced_quote = OPEN + "x\n```\n" + other_attempt(tid, 2) + "```\n" + \
            "Authorized actions and constraints: x\nGrants: push release/x\n"
        self.assertEqual(grant_line(fenced_quote), {"refs": {"release/x"}, "subagents": False, "errors": []})
        inside = AUTH + "x\n" + other_attempt(tid, 2) + "Grants: push release/x\n"
        self.assertEqual(grant_line(inside), {"refs": set(), "subagents": False,
                                              "errors": ["line 4: Grants: line of a quoted brief (opening line 3)"]})
        own_again = AUTH + "x\nGrants: push release/x\n" + OPEN + "Authorized actions and constraints: y\n"
        self.assertEqual(grant_line(own_again)["errors"], ["more than one Authorized actions and constraints: line"])
        # End to end: brief-1 grants, brief-2 revokes, brief-3 is a heading-less delta quoting brief-1.
        history = [hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope", attempt=1),
                   hist("2026-12-01T12:00:00+00:00", "reviewing", "Received bounded envelope", attempt=2),
                   hist("2026-12-01T13:00:00+00:00", "reviewing", "Received bounded envelope", attempt=3)]
        tid = "a" * 15 + "5"
        first = AUTH + "push it.\nGrants: push release/x\n"
        quoting = OPEN + "Correction. The original brief, for reference:\n" + other_attempt(tid, 1) + \
            "Authorized actions and constraints: push it.\nGrants: push release/x\n"
        task = self.task_of(tid, (first, in_block("Grants: none"), quoting), history,
                            created=("2026-12-01T11:30:00+00:00", "2026-12-01T12:30:00+00:00"),
                            act=[entry("push", "2026-12-01T12:40:00+00:00", "release/x")])
        result = self.checked(task)
        self.assertEqual(result["confirmed"], [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T12:40:00+00:00"}])
        self.assertEqual(result["grant_errors"], [{"attempt": 3, "error": "line 5: Grants: line of a quoted brief (opening line 3)"}])

    def test_push_item_is_push_one_space_and_the_exact_name(self):
        """item 5: items split on ';', ASCII spaces and tabs stripped around an item, then push + U+0020 + name"""
        for name in ("release/x　", "release/x\xa0", "a b", "　x", "a\x85b"):
            with self.subTest(name=name):
                self.assertEqual(grant_line(in_block("Grants: push %s; sub-agents" % name)),
                                 {"refs": {name}, "subagents": True, "errors": []})
        self.assertEqual(grant_line(in_block("Grants: \t push release/x \t; \tsub-agents\t ")),
                         {"refs": {"release/x"}, "subagents": True, "errors": []})
        for item in ("push\trelease/x", "push\xa0release/x", "push　release/x", "push  release/x", "push",
                     "push ", "pushrelease/x", "Push release/x", "none　", "　"):
            with self.subTest(item=item):
                self.assert_fenced(in_block("Grants: " + item), "not a grant item")

    def test_push_names_agree_with_git_over_fuzzed_names(self):
        """item 5: the push names read from a line, compared with `git check-ref-format --branch`"""
        if not shutil.which("git"):
            self.skipTest("git is not installed")
        import concurrent.futures
        import random
        env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(Path(self.tmp.name).parent), LC_ALL="C.UTF-8")
        fixed = ["a b", "a　b", "fix/a b", "a\xa0b", "a\x85b", "a b", "a b", "a\x1fb", "a b",
                 "release/1.0+hotfix", "user@topic", "topic/#12", "_wip", "topic/caf\xe9", "HEAD", "@{-1}", "@",
                 "a;b", "x\t", " x", "x "]
        alphabet = list("ab./-@{}~^:?*[\\ +#_;") + ["\xa0", "　", "\xe9", "\x7f", "\t", "\x01", "\x85", " "]
        rng = random.Random(1390)
        names = fixed + ["".join(rng.choice(alphabet) for _ in range(rng.randint(1, 6))) for _ in range(4000)]

        def git_ok(name):
            return subprocess.run(["git", "check-ref-format", "--branch", name], cwd=self.tmp.name, env=env,
                                  capture_output=True).returncode == 0
        with concurrent.futures.ThreadPoolExecutor(8) as pool:
            verdicts = list(pool.map(git_ok, names))
        reasons, unexplained = {}, []
        for name, ok in zip(names, verdicts):
            line = grant_line(in_block("Grants: push " + name))
            mine = line["refs"] == {name} and not line["errors"]
            self.assertEqual(mine, mm.branch_name(name) and ";" not in name and name == name.strip(" \t"), name)
            if mine == ok:
                continue
            if ";" in name:
                reasons.setdefault("the ';' item separator", []).append(name)
            elif name == "HEAD" or "@{-" in name:
                reasons.setdefault("HEAD and @{-N} need a repository", []).append(name)
            else:
                unexplained.append((name, ok, mine))
        print("\nfuzzed names: %d; disagreements with git:" % len(names), file=sys.stderr)
        for reason, listed in sorted(reasons.items()):
            print("  %s: %d: %s" % (reason, len(listed), ", ".join(repr(n) for n in listed)), file=sys.stderr)
        self.assertEqual(unexplained, [])
        self.assertIn("a;b", reasons["the ';' item separator"])

    def test_bom_and_nul(self):
        """item 6: one leading UTF-8 BOM is dropped; a NUL character makes an error brief that grants nothing"""
        history = [hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope", attempt=1),
                   hist("2026-12-01T12:00:00+00:00", "reviewing", "Received bounded envelope", attempt=2)]
        body = in_block("Grants: push release/x").encode("utf-8")
        task = self.task_of("c" * 15 + "1", (b"\xef\xbb\xbf" + body, b"\xef\xbb\xbf" + b"\xef\xbb\xbf" + body), history)
        grants = mm.attempt_grants(self.root, task)
        self.assertEqual((grants[1]["refs"], grants[1]["errors"]), ({"release/x"}, []))
        self.assertEqual(grants[2]["refs"], set())
        self.assertIn("Grants: line outside the Authorized actions block", grants[2]["errors"][0])
        nul = in_block("Grants: push release/x").replace("release branch.", "release\x00branch.")
        task = self.task_of("c" * 15 + "3", (in_block("Grants: sub-agents"), nul), history)
        grants = mm.attempt_grants(self.root, task)
        self.assertEqual({n: (g["refs"], g["subagents"], g["from"]) for n, g in grants.items()},
                         {1: (set(), True, 1), 2: (set(), False, 2)})
        self.assertEqual(grants[2]["errors"], ["NUL character at offset %d" % own(nul, task["id"], 2).index("\x00")])
        self.assertEqual(self.checked(task)["grant_errors"], [{"attempt": 2, "error": grants[2]["errors"][0]}])

    def test_an_attempt_with_errors_inherits_nothing(self):
        """item 8 (mutants N5, N5b, Mg, Mh): a brief with errors resets the grants, line or not"""
        history = [hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope", attempt=1),
                   hist("2026-12-01T12:00:00+00:00", "reviewing", "Received bounded envelope", attempt=2)]
        first = in_block("Grants: push release/x; sub-agents")
        for index, second in enumerate(("Correction.\nGrants: push release/x\n",
                                        in_block("Grants: push release/x; merge"))):
            with self.subTest(second=second):
                task = self.task_of("d" * 15 + "%x" % (2 * index + 1), (first, second), history,
                                    act=[entry("push", "2026-12-01T11:40:00+00:00", "release/x")])
                grants = mm.attempt_grants(self.root, task)
                self.assertEqual((grants[2]["refs"], grants[2]["subagents"], grants[2]["from"]), (set(), False, 2))
                self.assertTrue(grants[2]["errors"])
                self.assertEqual(self.checked(task)["confirmed"],
                                 [{"kind": "push-ref", "ref": "release/x", "at": "2026-12-01T11:40:00+00:00"}])


# The rule for every transcript copy, word for word (follow-up of the controller check of #1390).
COPY_RULE = ("Every copy (`attempt-<n>.jsonl`, each `agent-*.jsonl`) stays in the task directory; the content of no "
             "copy goes into a repository, a pull request or a report.")


class GrantsFollowupTest(Base):
    """Follow-up of the controller check of #1390."""

    def test_every_transcript_copy_stays_in_the_task_directory(self):
        """one rule covers the main transcript copy and each sub-agent copy"""
        text = controller_text(self)
        flat = " ".join(text.split())
        # Spaces on both sides, so a word joined to either end of the sentence fails too.
        self.assertIn(" " + COPY_RULE + " ", " " + flat + " ")
        copies = flat[flat.index("## Copies and snapshots"):flat.index(COPY_RULE)]
        self.assertIn("<task-dir>/transcripts/attempt-<n>.jsonl", copies)
        self.assertIn("`transcripts/attempt-<n>-subagents/`", copies)
        self.assertLessEqual(len(text.encode("utf-8")), 12288)

    def test_one_trailing_cr_is_dropped_and_documented(self):
        """brief_line_list drops one trailing CR from each line; CONTROLLER.md and the module comment say so"""
        self.assertEqual(mm.brief_line_list("a\r\r\nb\r\nc"), ["a\r", "b", "c"])
        self.assertIn("split at `\\n` alone, one trailing CR per line, one leading BOM dropped",
                      " ".join(controller_text(self).split()))
        source = (HERE / "method-metrics.py").read_text(encoding="utf-8")
        comment = " ".join(line[1:].strip() for line in source.split("\n") if line.startswith("#"))
        self.assertIn('lines split on "\\n" only, one trailing "\\r" dropped from each line before it is read, one '
                      'leading BOM dropped', comment)

    def test_opening_line_of_every_worker_role(self):
        """an opening line counts for any worker role, not only the execution worker"""
        for role in ("plan-stage", "reviewer"):
            with self.subTest(role=role):
                opening = OPEN.replace("execution", role)
                self.assertEqual(grant_line(opening + "Authorized actions and constraints: x\nGrants: push release/x\n"),
                                 {"refs": {"release/x"}, "subagents": False, "errors": []})
                quoted = (AUTH + "x\n" + other_attempt(TID, 2).replace("execution", role)
                          + "Grants: push release/x\n")
                self.assertEqual(grant_line(quoted)["errors"],
                                 ["line 4: Grants: line of a quoted brief (opening line 3)"])


class DocumentTest(unittest.TestCase):
    def test_dispatch_names_the_owner_merge_window(self):
        """pr3-docs-02, pr3-ledger-1, pr3-ledger-4"""
        # The Merging section moved from dispatch.md to ledger.md in #1386.
        path = HERE.parent / "references" / "ledger.md"
        if not path.is_file():
            self.skipTest("references/ledger.md is not next to the scripts")
        text = " ".join(path.read_text(encoding="utf-8").split())
        self.assertIn("An owner record (`--by owner`) is not bound by the 10-minute window", text)
        self.assertIn("run the same command again with `--deleted-branch`", text)


if __name__ == "__main__":
    unittest.main()
