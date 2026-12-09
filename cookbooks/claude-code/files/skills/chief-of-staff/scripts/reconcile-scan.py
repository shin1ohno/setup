#!/usr/bin/env python3
"""Read-only scan for chief-of-staff ledger tasks that disagree with the world.

Classes reported (a task never closes itself; a controller session asks the owner):
  merged-pr     non-terminal task whose recorded pull requests are all MERGED
  stale         needs-user task with no ledger update for --stale-hours
  linear-lag    `linear-audit` task mismatch (needs --owner), plus parents whose children are all closed
Writes <state>/reconcile-report.json atomically and prints one summary line.
Runs `tasks.py list` / `linear-audit` (offline) and `gh pr view`; changes nothing else.
"""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ledger_store  # noqa: E402
from tasks import TERMINAL, root_dir  # noqa: E402

TASKS = Path(__file__).with_name("tasks.py")


def parse_time(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def gh_pr_state(url):
    """MERGED / OPEN / CLOSED, or None when gh cannot answer."""
    proc = subprocess.run(["gh", "pr", "view", url, "--json", "state", "--jq", ".state"],
                          capture_output=True, text=True, timeout=30)
    return proc.stdout.strip() or None if proc.returncode == 0 else None


def scan(tasks, pr_state, now, stale_hours):
    findings = []
    for task in tasks:
        if task["state"] in TERMINAL:
            continue
        urls = [p["url"] for p in task.get("pr") or []]
        states = [pr_state(u) for u in urls]
        base = {"task": task["id"], "state": task["state"], "topic": task["topic"][:120]}
        if urls and all(s == "MERGED" for s in states):
            findings.append({**base, "class": "merged-pr", "prs": urls})
        age = (now - parse_time(task["updated_at"])).total_seconds() / 3600
        if task["state"] == "needs-user" and age >= stale_hours:
            findings.append({**base, "class": "stale", "age_hours": round(age)})
    return findings


def read_tasks(store):
    """Every task.json under the state directory, any owner; unreadable ones are skipped."""
    return list(store.iter_tasks(skip_unreadable=True))


def run_json(*args):
    proc = subprocess.run([sys.executable, str(TASKS), *args], capture_output=True, text=True, check=True)
    return json.loads(proc.stdout)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--owner", help="verified controller owner; adds the owner-scoped linear-audit")
    parser.add_argument("--stale-hours", type=float, default=72)
    args = parser.parse_args(argv)
    store = ledger_store.open(root_dir())
    tasks = read_tasks(store)
    findings = scan(tasks, gh_pr_state, datetime.now(timezone.utc), args.stale_hours)
    parents = []
    if args.owner:
        audit = run_json("linear-audit", "--owner", args.owner)
        findings += [{"class": "linear-lag", **item} for item in audit["tasks"]]
        parents = [p["parent"] for p in audit["parents"]]
    report = {"generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
              "owner": args.owner, "tasks_scanned": len(tasks), "findings": findings,
              "parents_to_review": parents}
    path = store.replace_root_text("reconcile-report.json", json.dumps(report, ensure_ascii=False, indent=1))
    counts = {}
    for f in findings:
        counts[f["class"]] = counts.get(f["class"], 0) + 1
    print(f"reconcile: {len(findings)} findings {counts or ''} ; {len(parents)} parents with closed children -> {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
