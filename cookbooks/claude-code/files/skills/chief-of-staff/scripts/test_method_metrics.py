"""method-metrics.py reads synthetic ledgers, transcripts and GitHub snapshots."""

import importlib.util
import io
import json
import os
from contextlib import redirect_stdout
from pathlib import Path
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
                hist("2026-12-01T11:00:00+00:00", "reviewing", "Received bounded envelope"),
                hist("2026-12-01T11:05:00+00:00", "accepted", "Accepted")],
            "pr": pr or []}
    folder = Path(root) / tid
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "task.json").write_text(json.dumps(task))
    if brief is not None:
        (folder / "brief-1.md").write_text(brief)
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


def write_snapshot(root, tid, number, pull, files=(), commits=(), activity=None, default_branch="main"):
    folder = Path(root) / tid / "transcripts"
    folder.mkdir(parents=True, exist_ok=True)
    data = {"fetched_at": "2026-12-02T00:00:00+00:00", "default_branch": default_branch,
            "pulls": {str(number): {"pull": pull, "commits": list(commits), "files": list(files)}},
            "activity": activity or {}}
    (folder / ("github-%d.json" % number)).write_text(json.dumps(data))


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
        counted = mm.indicators(self.root, [plain, cancelled, make_task(self.root, "a" * 15 + "e", state="running")])
        self.assertEqual(counted["1"], {"first_pass": 1, "tasks": 3, "cancelled": 1, "unfinished": 1})

    def test_lines_outside_writable(self):
        task = make_task(self.root, "b" * 16, brief="Writable: src/**, tests/*.py\n")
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


if __name__ == "__main__":
    unittest.main()
