"""reconcile-scan.py classifies drifted ledger tasks without touching the ledger."""

from datetime import datetime, timedelta, timezone
import importlib.util
from pathlib import Path
import sys
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
spec = importlib.util.spec_from_file_location("reconcile_scan", HERE / "reconcile-scan.py")
rs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rs)

NOW = datetime(2026, 12, 6, tzinfo=timezone.utc)


def task(tid, state, prs=(), age_hours=1):
    return {"id": tid, "state": state, "topic": f"topic {tid}",
            "pr": [{"url": u} for u in prs],
            "updated_at": (NOW - timedelta(hours=age_hours)).isoformat()}


class ScanTest(unittest.TestCase):
    def classes(self, tasks, states):
        found = rs.scan(tasks, lambda u: states[u], NOW, 72)
        return sorted((f["task"], f["class"]) for f in found)

    def test_merged_pr_on_needs_user_is_reported(self):
        self.assertEqual(self.classes([task("a", "needs-user", ["u1", "u2"])],
                                      {"u1": "MERGED", "u2": "MERGED"}), [("a", "merged-pr")])

    def test_one_open_pr_keeps_task_quiet(self):
        self.assertEqual(self.classes([task("a", "reviewing", ["u1", "u2"])],
                                      {"u1": "MERGED", "u2": "OPEN"}), [])

    def test_unknown_pr_state_is_not_merged(self):
        self.assertEqual(self.classes([task("a", "needs-user", ["u1"])], {"u1": None}), [])

    def test_task_without_pr_is_not_merged_pr(self):
        self.assertEqual(self.classes([task("a", "needs-user")], {}), [])

    def test_stale_needs_user_only_past_threshold(self):
        tasks = [task("old", "needs-user", age_hours=73), task("new", "needs-user", age_hours=71),
                 task("running", "running", age_hours=500)]
        self.assertEqual(self.classes(tasks, {}), [("old", "stale")])

    def test_terminal_tasks_are_skipped(self):
        self.assertEqual(self.classes([task("a", "accepted", ["u1"], 900),
                                       task("b", "cancelled", ["u1"], 900)], {"u1": "MERGED"}), [])


if __name__ == "__main__":
    unittest.main()
