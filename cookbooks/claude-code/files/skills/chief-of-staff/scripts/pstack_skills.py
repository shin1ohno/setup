#!/usr/bin/env python3
"""Name the vendored pstack files that fit a task's purpose, one brief line.

The routing table is cos/CONTROLLER.md in the deployed pstack version that
CURRENT names (cookbooks/pstack). This helper only reads it:

  line --purpose <primary> [--purpose <condition>] [--pstack-root DIR]
      Print the one `Pstack:` line for a brief, or exit 2 with one reason.
  check --brief <task-dir>/brief-<n>.md [--pstack-root DIR]
      Exit 0 when the brief's Pstack: line is what `line` prints now;
      otherwise exit 1 with one line per failed gate.
  list [--pstack-root DIR]
      Print the purposes, conditions and cap for the controller to read.

Standard library only. Each gate is one `if` line marked `# gate: <name>`;
test_pstack_skills.py disables each in turn and expects a bad fixture to pass.
"""
import argparse
import json
import os
import re
import sys
from pathlib import Path

DEFAULT_ROOT = "~/.agents/pstack"
CAP_RE = re.compile(r"^Cap: ([0-9]+) files, ([0-9]+) bytes\.", re.M)
LINE_RE = re.compile(r"^Pstack: purpose=([a-z0-9-]+)(?:\+([a-z0-9-]+))? root=")
NONE_OTHER = "Pstack: none reason=other"
NONE_ABSENT = "Pstack: none reason=pstack-absent"
# Task kinds (tasks.py new --task-kind) that fix the primary purpose.
BOUND_KINDS = ("review", "plan")


class Refusal(Exception):
    """A request `line` will not turn into a Pstack: line."""


def root_dir(value):
    return Path(os.path.abspath(os.path.expanduser(value or DEFAULT_ROOT)))


def table_rows(text, heading):
    """Rows of the first Markdown table under `## <heading>`, as lists of cells."""
    match = re.search(r"^## " + re.escape(heading) + r"\n(.*?)(?=^## |\Z)", text, re.M | re.S)
    if not match:
        raise Refusal("cos/CONTROLLER.md has no '## %s' table" % heading)
    rows = []
    for raw in match.group(1).split("\n"):
        if not raw.startswith("|"):
            if rows:
                break
            continue
        cells = [cell.strip() for cell in raw.strip().strip("|").split("|")]
        if all(set(cell) <= set("-: ") for cell in cells):
            continue
        rows.append(cells)
    if len(rows) < 2:
        raise Refusal("cos/CONTROLLER.md '## %s' has no table rows" % heading)
    return rows[1:]


def names(cell):
    return [] if cell == "none" else [name.strip() for name in cell.split(",") if name.strip()]


def read_table(version_dir):
    """{"primary": {key: [names]}, "condition": {key: [names]}, "fits": {(kind, key): cell}, "never": [names],
    "cap": (files, bytes)}."""
    path = version_dir / "cos" / "CONTROLLER.md"
    if not path.is_file():
        raise Refusal("%s is missing" % path)
    text = path.read_text(encoding="utf-8")
    table = {"primary": {}, "condition": {}, "fits": {}, "never": []}
    for kind, heading in (("primary", "Primary purposes"), ("condition", "Conditions")):
        for cells in table_rows(text, heading):
            if len(cells) != 3 or not re.fullmatch(r"[a-z0-9-]+", cells[0]) or cells[0] in table[kind]:
                raise Refusal("cos/CONTROLLER.md '## %s' row is malformed: %s" % (heading, " | ".join(cells)))
            table[kind][cells[0]] = names(cells[2])
            table["fits"][(kind, cells[0])] = cells[1]
            # Only `other` names no files: `check` accepts no other `Pstack: none reason=`.
            if kind == "primary" and cells[0] != "other" and not table[kind][cells[0]]:
                raise Refusal("cos/CONTROLLER.md primary purpose %s names no files; only other may" % cells[0])
    for cells in table_rows(text, "Never named"):
        table["never"].extend(names(cells[0]))
    cap = CAP_RE.search(text)
    if not cap:
        raise Refusal("cos/CONTROLLER.md has no 'Cap: <n> files, <n> bytes.' line")
    table["cap"] = (int(cap.group(1)), int(cap.group(2)))
    return table


def resolve(version_dir, name):
    """A skill X is skills/X/SKILL.md; playbooks/<name>.md is under skills/poteto-mode/ (cos/WORKER.md)."""
    if name.startswith("playbooks/"):
        return version_dir / "skills" / "poteto-mode" / name
    return version_dir / "skills" / name / "SKILL.md"


def current_version(root):
    current = root / "CURRENT"
    if not current.is_file():
        raise Refusal("%s is missing; write `%s`" % (current, NONE_ABSENT))
    version = current.read_text(encoding="utf-8").strip()
    if not re.fullmatch(r"[0-9a-f]{12}-r[0-9]+", version):
        raise Refusal("%s does not hold a version directory name" % current)
    return root / version


def build_line(purposes, root):
    """The Pstack: line for these purposes under this root, or Refusal."""
    version_dir = current_version(root)
    table = read_table(version_dir)
    unknown = [p for p in purposes if p not in table["primary"] and p not in table["condition"]]
    if unknown:
        raise Refusal("unknown purpose: %s (see `list`)" % ", ".join(unknown))
    primaries = [p for p in purposes if p in table["primary"]]
    conditions = [p for p in purposes if p in table["condition"]]
    if len(primaries) != 1 or len(conditions) > 1:  # gate: purpose-count
        raise Refusal("give exactly one primary purpose and at most one condition, got primary %s, condition %s"
                      % (primaries or "none", conditions or "none"))
    ordered = primaries + conditions
    if not table["primary"][primaries[0]]:
        if conditions:
            raise Refusal("purpose %s names no files and takes no condition" % primaries[0])
        return "Pstack: none reason=%s" % primaries[0]
    files = []
    for purpose in ordered:
        kind = "primary" if purpose in table["primary"] else "condition"
        for name in table[kind][purpose]:
            if name not in files:
                files.append(name)
    paths = [resolve(version_dir, name) for name in files]
    worker = version_dir / "cos" / "WORKER.md"
    missing = [str(p) for p in [worker] + paths if not p.is_file()]
    if missing:
        raise Refusal("named file missing: %s" % ", ".join(missing))
    cap_files, cap_bytes = table["cap"]
    size = sum(p.stat().st_size for p in paths)
    if len(paths) > cap_files or size > cap_bytes:  # gate: cap
        raise Refusal("%d files, %d bytes is over the cap of %d files, %d bytes" % (len(paths), size, cap_files, cap_bytes))
    return "Pstack: purpose=%s root=%s. Before you start, read %s, then in order: %s" % (
        "+".join(ordered), version_dir, worker, ", ".join(str(p) for p in paths))


def task_kind(task_dir):
    path = task_dir / "task.json"
    if not path.is_file():
        return None
    try:
        return json.loads(path.read_text(encoding="utf-8")).get("task_kind")
    except (OSError, ValueError, AttributeError):
        return None


def check_brief(brief, root):
    """Failed gates of one brief, as lines naming the gate; empty when it passes."""
    failures = []
    text = brief.read_text(encoding="utf-8")
    lines = [line.rstrip("\r") for line in text.split("\n") if line.startswith("Pstack:")]
    if len(lines) != 1:  # gate: one-line
        return ["one-line: the brief has %d column-0 Pstack: lines, not 1" % len(lines)]
    line = lines[0]
    kind = task_kind(brief.parent)
    if line.startswith("Pstack: none"):
        absent = not (root / "CURRENT").is_file()
        if not (line == NONE_OTHER or (line == NONE_ABSENT and absent)):  # gate: none-reason
            failures.append("none-reason: %r is not `%s`, or `%s` while %s/CURRENT is missing"
                            % (line, NONE_OTHER, NONE_ABSENT, root))
        primary = "other" if line == NONE_OTHER else None
    else:
        match = LINE_RE.match(line)
        purposes = [p for p in match.groups() if p] if match else []
        primary = purposes[0] if purposes else None
        try:
            expected = build_line(purposes, root) if purposes else None
            reason = "" if purposes else "it names no purpose= and root="
        except Refusal as exc:
            expected, reason = None, str(exc)
        if line != expected:  # gate: recompute
            failures.append("recompute: the line is not what `line` prints now%s"
                            % ((": " + reason) if reason else "; run `line` again and paste its output"))
    if primary and kind and (kind in BOUND_KINDS or primary in BOUND_KINDS) and kind != primary:  # gate: task-kind
        failures.append("task-kind: task_kind %s and primary purpose %s disagree; task kinds review and plan "
                        "take the purpose of the same name, and only they do" % (kind, primary))
    return failures


def coverage(version_dir, vendor_paths):
    """(uncovered, overlap) of skill directories and playbooks against the vendored paths."""
    table = read_table(version_dir)
    named = [n for rows in (table["primary"], table["condition"]) for files in rows.values() for n in files]
    dirs = {p.split("/")[1] for p in vendor_paths if p.startswith("skills/")}
    playbooks = {"playbooks/" + p.rsplit("/", 1)[1] for p in vendor_paths
                 if p.startswith("skills/poteto-mode/playbooks/") and p.endswith(".md")}
    def split(items):
        return ({n for n in items if not n.startswith("playbooks/")}, {n for n in items if n.startswith("playbooks/")})
    named_dirs, named_books = split(named)
    if named_books:
        named_dirs.add("poteto-mode")
    never_dirs, never_books = split(table["never"])
    if never_books:
        never_dirs.discard("poteto-mode")
    uncovered = sorted((dirs - named_dirs - never_dirs) | (playbooks - named_books - never_books))
    overlap = sorted((named_dirs & never_dirs) | (named_books & never_books))
    return uncovered, overlap


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    line_p = sub.add_parser("line")
    line_p.add_argument("--purpose", action="append", required=True)
    check_p = sub.add_parser("check")
    check_p.add_argument("--brief", required=True)
    list_p = sub.add_parser("list")
    for each in (line_p, check_p, list_p):
        each.add_argument("--pstack-root", default=DEFAULT_ROOT)
    args = parser.parse_args(argv)
    root = root_dir(args.pstack_root)
    try:
        if args.command == "line":
            print(build_line(args.purpose, root))
            return 0
        if args.command == "list":
            version_dir = current_version(root)
            table = read_table(version_dir)
            print("Root: %s" % version_dir)
            print("Cap: %d files, %d bytes besides cos/WORKER.md" % table["cap"])
            for kind, title in (("primary", "Primary purposes (pick exactly one, first fit)"),
                                ("condition", "Conditions (at most one, first fit)")):
                print(title + ":")
                for key, files in table[kind].items():
                    print("  %s: %s -> %s" % (key, table["fits"][(kind, key)], ", ".join(files) or "none"))
            return 0
    except Refusal as exc:
        print("pstack_skills: %s" % exc, file=sys.stderr)
        return 2
    brief = Path(os.path.abspath(args.brief))
    if not brief.is_file():
        print("pstack_skills: %s is not a file" % brief, file=sys.stderr)
        return 2
    try:
        failures = check_brief(brief, root)
    except (UnicodeDecodeError, OSError) as exc:
        print("pstack_skills: %s is not readable UTF-8 (%s)" % (brief, type(exc).__name__), file=sys.stderr)
        return 2
    for failure in failures:
        print(failure)
    if not failures:
        print("ok: %s" % brief)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
