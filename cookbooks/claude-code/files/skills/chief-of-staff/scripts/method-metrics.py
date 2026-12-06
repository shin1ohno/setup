#!/usr/bin/env python3
"""Method measurement for Chief of Staff (stage 2; reads Claude transcripts only).

report --owner OWNER
    Indicators by group and harness over the marked tasks. Writes nothing.
"""

import argparse
from datetime import datetime
import fnmatch
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tasks import TERMINAL, ledger_tasks, root_dir  # noqa: E402

GROUP_SIZE = 20
MAX_WEEKS = 12
REWORK_DAYS = 14
MARKER = re.compile(r"\[method-eligible type=(bug-fix|refactoring) route=(hc|herdr1) harness=(claude)"
                    r"(?: group-of=([0-9a-f]{16}))?\]")
EDIT_TOOLS = {"Edit", "Write", "NotebookEdit"}


def parse_time(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def parse_marker(topic):
    """The topic's Method marker as a dict, None without one; a malformed marker raises."""
    if not topic.startswith("[method-eligible"):
        return None
    match = MARKER.match(topic)
    if not match:
        raise ValueError("malformed Method marker")
    return {"type": match.group(1), "route": match.group(2), "harness": match.group(3),
            "group_of": match.group(4)}


def group(task):
    """pstack when the last hex digit of the ID (or of group-of) is even, none when odd."""
    marker = parse_marker(task["topic"])
    key = (marker or {}).get("group_of") or task["id"]
    return "pstack" if int(key[-1], 16) % 2 == 0 else "none"


def task_dir(root, task):
    return Path(root) / task["id"]


def read_jsonl(path):
    rows = []
    try:
        with open(path, encoding="utf-8") as stream:
            for line in stream:
                line = line.strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict):
                    rows.append(row)
    except (FileNotFoundError, NotADirectoryError):
        return []
    return rows


def read_json(path, default=None):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (FileNotFoundError, NotADirectoryError, ValueError):
        return default


def brief_text(root, task, number):
    try:
        return (task_dir(root, task) / ("brief-%d.md" % number)).read_text(encoding="utf-8")
    except (FileNotFoundError, NotADirectoryError):
        return ""


def brief_lines(text):
    """The first Method:, Writable: and Tests: lines of a brief."""
    found = {}
    for line in text.splitlines():
        for key in ("Method", "Writable", "Tests"):
            if line.startswith(key + ": ") and key not in found:
                found[key] = line[len(key) + 2:].strip()
    return found


def parse_tests(value):
    """`<command>; test files: <glob>, <glob>` -> (command, [globs])."""
    command, _, globs = (value or "").partition("; test files: ")
    return command.strip(), [g.strip() for g in globs.split(",") if g.strip()]


def parse_globs(value):
    return [g.strip() for g in re.split(r"[,\s]+", value or "") if g.strip()]


def relative(path, cwd):
    path = str(path)
    prefix = str(cwd).rstrip("/") + "/"
    return path[len(prefix):] if cwd and path.startswith(prefix) else path


def matches(path, globs):
    return any(fnmatch.fnmatchcase(path, g) for g in globs)


def result_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(item.get("text", "") for item in content if isinstance(item, dict))
    return ""


def tool_calls(rows):
    """Tool calls in transcript order with their results."""
    calls, by_id = [], {}
    for row in rows:
        content = (row.get("message") or {}).get("content")
        if not isinstance(content, list):
            continue
        for item in content:
            if not isinstance(item, dict):
                continue
            if item.get("type") == "tool_use":
                call = {"id": item.get("id"), "name": item.get("name"), "input": item.get("input") or {},
                        "sidechain": bool(row.get("isSidechain")), "is_error": None, "text": "",
                        "done": False, "message_id": (row.get("message") or {}).get("id")}
                calls.append(call)
                by_id[call["id"]] = call
            elif item.get("type") == "tool_result" and item.get("tool_use_id") in by_id:
                by_id[item["tool_use_id"]].update(is_error=bool(item.get("is_error")),
                                                  text=result_text(item.get("content")), done=True)
    return calls


def edited_path(call):
    if call["name"] not in EDIT_TOOLS:
        return None
    return call["input"].get("file_path") or call["input"].get("notebook_path")


def usage_totals(rows, main_only=True):
    """Context (input + cache creation + cache read) and output tokens, one count per message.id."""
    seen, totals = set(), {"context": 0, "output": 0, "context_to_first_edit": 0}
    editing = False
    for row in rows:
        if main_only and row.get("isSidechain"):
            continue
        message = row.get("message") or {}
        usage = message.get("usage")
        if row.get("type") != "assistant" or not isinstance(usage, dict):
            continue
        key = message.get("id")
        if key in seen:
            continue
        seen.add(key)
        context = sum(int(usage.get(name) or 0) for name in
                      ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
        totals["context"] += context
        totals["output"] += int(usage.get("output_tokens") or 0)
        if not editing:
            totals["context_to_first_edit"] += context
            content = message.get("content") if isinstance(message.get("content"), list) else []
            editing = any(isinstance(i, dict) and i.get("type") == "tool_use" and i.get("name") in EDIT_TOOLS
                          for i in content)
    return totals


def transcript_rows(root, task, number):
    return read_jsonl(task_dir(root, task) / "transcripts" / ("attempt-%d.jsonl" % number))


def subagent_rows(root, task, number):
    folder = task_dir(root, task) / "transcripts" / ("attempt-%d-subagents" % number)
    rows = []
    for path in sorted(folder.glob("agent-*.jsonl")) if folder.is_dir() else []:
        rows += read_jsonl(path)
    return rows


def snapshots(root, task):
    """Saved GitHub state per pull request number."""
    pulls = {}
    folder = task_dir(root, task) / "transcripts"
    for path in sorted(folder.glob("github-*.json")) if folder.is_dir() else []:
        data = read_json(path, {}) or {}
        for number, item in (data.get("pulls") or {}).items():
            pulls[int(number)] = dict(item, activity=data.get("activity") or {},
                                      default_branch=data.get("default_branch"))
    return pulls


def accept_index(task):
    return next((i for i, h in enumerate(task.get("history") or []) if h.get("state") == "accepted"), None)


def first_pass(task):
    """Indicator 1: accepted on the first attempt without waiver, deferral or criteria change."""
    index = accept_index(task)
    if task.get("state") != "accepted" or index is None or len(task.get("attempts") or []) != 1:
        return 0
    history = task["history"]
    if history[index].get("owner_waiver"):
        return 0
    if any(h.get("envelope_deferred") for h in history):
        return 0
    if any(h.get("criteria_change") for h in history[:index]):
        return 0
    return 1


def attempts_to_accept(task):
    """Indicator 2: attempts of an accepted task, without those a criteria change ended."""
    if task.get("state") != "accepted":
        return None
    ended = {h["criteria_change"].get("attempt") for h in task.get("history") or []
             if h.get("criteria_change") and h["criteria_change"].get("attempt")}
    return len(task.get("attempts") or []) - len(ended)


def round_trips(root, task):
    """Indicator 3: inbox questions, --reuse-agent corrections and retries."""
    questions = 0
    folder = task_dir(root, task) / "inbox"
    for path in list(folder.glob("*.json")) + list((folder / "read").glob("*.json")) if folder.is_dir() else []:
        if (read_json(path, {}) or {}).get("kind") == "question":
            questions += 1
    reuse = sum(1 for a in task.get("attempts") or [] if a.get("reuse"))
    retries, previous = 0, None
    for entry in task.get("history") or []:
        if entry.get("state") == "retry" and previous != "retry":
            retries += 1
        previous = entry.get("state")
    return questions + reuse + retries


def receive_refusals(task):
    """Indicator 4: refusals naming an unverified criterion or changed criteria."""
    return sum(1 for h in task.get("history") or [] if (h.get("note") or "").startswith("Receive refused:")
               and ("unverified criterion" in h["note"] or "criteria changed" in h["note"]))


def scope(root, task):
    """Indicator 8: lines outside Writable, net lines and commits of the task's pull requests."""
    attempts = task.get("attempts") or []
    globs = parse_globs(brief_lines(brief_text(root, task, attempts[-1]["number"])).get("Writable")) \
        if attempts else []
    outside = net = commits = 0
    for item in snapshots(root, task).values():
        for entry in item.get("files") or []:
            changed = int(entry.get("additions") or 0) + int(entry.get("deletions") or 0)
            net += int(entry.get("additions") or 0) - int(entry.get("deletions") or 0)
            if not matches(entry.get("filename", ""), globs):
                outside += changed
        commits += len(item.get("commits") or [])
    return {"outside_writable": outside, "net_lines": net, "commits": commits}


def tokens_and_time(root, task):
    """Indicator 10: tokens per attempt (main thread and subagents) and time to the envelope."""
    totals = {"context": 0, "output": 0, "context_to_first_edit": 0, "subagent_context": 0,
              "subagent_output": 0, "seconds": 0}
    for attempt in task.get("attempts") or []:
        main = usage_totals(transcript_rows(root, task, attempt["number"]))
        sub = usage_totals(subagent_rows(root, task, attempt["number"]), main_only=False)
        for key in ("context", "output", "context_to_first_edit"):
            totals[key] += main[key]
        totals["subagent_context"] += sub["context"]
        totals["subagent_output"] += sub["output"]
        start = parse_time(attempt["created_at"])
        received = next((parse_time(h["at"]) for h in task.get("history") or []
                         if (h.get("note") or "").startswith("Received bounded envelope")
                         and parse_time(h["at"]) >= start), None)
        if received:
            totals["seconds"] += int((received - start).total_seconds())
    return totals


def marked_tasks(tasks, owner):
    marked = []
    for task in tasks:
        if task.get("owner") != owner:
            continue
        try:
            marker = parse_marker(task.get("topic", ""))
        except ValueError:
            continue
        if marker:
            marked.append(task)
    return sorted(marked, key=lambda t: (t.get("created_at") or "", t["id"]))


def harness(task):
    attempts = task.get("attempts") or []
    return attempts[0].get("kind") if attempts else parse_marker(task["topic"])["harness"]


def population(tasks):
    """The first GROUP_SIZE marked tasks of each group, by creation."""
    groups = {"pstack": [], "none": []}
    for task in tasks:
        if len(groups[group(task)]) < GROUP_SIZE:
            groups[group(task)].append(task)
    return groups


def indicators(root, tasks):
    accepted = [t for t in tasks if t.get("state") == "accepted"]
    steps = [attempts_to_accept(t) for t in accepted]
    sizes = [scope(root, t) for t in tasks]
    usage = [tokens_and_time(root, t) for t in tasks]
    count = len(tasks)

    def mean(values):
        return round(sum(values) / len(values), 2) if values else None

    return {
        "1": {"first_pass": sum(first_pass(t) for t in tasks), "tasks": count,
              "cancelled": sum(1 for t in tasks if t.get("state") == "cancelled"),
              "unfinished": sum(1 for t in tasks if t.get("state") not in TERMINAL)},
        "2": {"mean_attempts": mean(steps), "accepted": len(steps)},
        "3": {"round_trips_per_accepted": mean([round_trips(root, t) for t in accepted]), "accepted": len(accepted)},
        "4": {"refusals_per_task": mean([receive_refusals(t) for t in tasks]), "tasks": count},
        "8": {"outside_writable": sum(s["outside_writable"] for s in sizes),
              "mean_net_lines": mean([s["net_lines"] for s in sizes]),
              "mean_commits": mean([s["commits"] for s in sizes])},
        "10": {key: sum(u[key] for u in usage) for key in usage[0]} if usage else {},
    }


def report(root, tasks, owner):
    marked = marked_tasks(tasks, owner)
    groups = population(marked)
    out = {"groups": {}}
    for name, members in groups.items():
        out["groups"][name] = {"tasks": sum(1 for t in marked if group(t) == name), "population": len(members),
                               "by_type": {kind: sum(1 for t in members if parse_marker(t["topic"])["type"] == kind)
                                           for kind in ("bug-fix", "refactoring")},
                               "indicators": indicators(root, members)}
    return out


def parser():
    cli = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = cli.add_subparsers(dest="command", required=True)
    rep = sub.add_parser("report", help="Indicators by group and harness; writes nothing")
    rep.add_argument("--owner", required=True)
    return cli


def main(argv=None):
    args = parser().parse_args(argv)
    root = root_dir()
    try:
        tasks = ledger_tasks(root) if root.is_dir() else []
        if args.command == "report":
            print(json.dumps(report(root, tasks, args.owner), ensure_ascii=False, indent=1))
            return 0
    except (ValueError, OSError, KeyError) as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 1
    return 1


if __name__ == "__main__":
    sys.exit(main())
