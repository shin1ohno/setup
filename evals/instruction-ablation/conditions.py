"""Build the three instruction sets from one pinned setup commit.

A  every always-loaded file (global layer and the setup repository's own rules)
B  the setup repository's CLAUDE.md and .claude/rules, plus the class S text
C  a root of at most 1 KB, plus the class S text

Class S (safety, permission boundary, classifier input) is listed in s-rows.tsv
by its line range at AUDIT_SHA. Its text is copied verbatim and must be present
in all three sets: build() raises when one line of it is missing.
"""
import csv
import hashlib
import json
import re
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
AUDIT_SHA = "5e79a840"
FILES = "cookbooks/claude-code/files/"
# (path in the setup repository, path the text has in a live session)
GLOBAL_SOURCES = [
    (FILES + "CLAUDE.md", "~/.claude/CLAUDE.md"),
    (FILES + "AGENTS.md", "~/.agents/AGENTS.md"),
    (FILES + "docs/knowledge-persistence.md", "~/.claude/docs/knowledge-persistence.md"),
] + [(FILES + "rules/%s.md" % name, "~/.claude/rules/%s.md" % name) for name in (
    "adversarial-review", "ask-user-question", "debugging", "git-commit", "planning", "sub-agents")]
PROJECT_SOURCES = [("CLAUDE.md", "CLAUDE.md")] + [
    (".claude/rules/%s.md" % name,) * 2 for name in (
        "cookbook-conventions", "infrastructure-cookbook", "infrastructure", "ruby", "shell")]
ROOT_LIMIT = 1024
CONDITIONS = ("A", "B", "C")


def git(repo, *args):
    run = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    if run.returncode != 0:
        raise ValueError("git %s: %s" % (" ".join(args[:3]), run.stderr.strip()))
    return run.stdout


def without_frontmatter(text):
    return re.sub(r"\A---\n.*?\n---\n", "", text, count=1, flags=re.S)


def s_blocks(repo, rows_file=HERE / "s-rows.tsv"):
    """The always-loaded class S blocks, verbatim, without section markers."""
    blocks = []
    with open(rows_file, encoding="utf-8") as handle:
        for row in csv.DictReader(handle, delimiter="\t"):
            if row["always_loaded"] != "yes":
                continue
            lines = git(repo, "show", "%s:%s" % (AUDIT_SHA, row["source"])).split("\n")
            picked = lines[int(row["line_start"]) - 1:int(row["line_end"])]
            text = "\n".join(line for line in picked if not line.startswith("<!--")).strip()
            blocks.append({"source": row["source"], "text": text,
                           "project": row["source"] in dict(PROJECT_SOURCES)})
    return blocks


def section(live_path, text):
    return "# Source: %s\n\n%s\n" % (live_path, without_frontmatter(text).strip())


def missing_blocks(text, blocks):
    return [b["source"] + ": " + b["text"][:60] for b in blocks if b["text"] not in text]


def build(repo, setup_sha, root_text=None):
    """Return {condition: system prompt text}; raise if class S text differs between them."""
    blocks = s_blocks(repo)
    root = root_text if root_text is not None else (HERE / "minimal-root.md").read_text(encoding="utf-8")
    if len(root.encode()) > ROOT_LIMIT:
        raise ValueError("minimal-root.md is over %d bytes" % ROOT_LIMIT)
    read = lambda pairs: [section(live, git(repo, "show", "%s:%s" % (setup_sha, path))) for path, live in pairs]
    project = read(PROJECT_SOURCES)
    safety = lambda picked: "# Source: safety and permission text\n\n%s\n" % "\n\n".join(b["text"] for b in picked)
    texts = {
        "A": "\n".join(read(GLOBAL_SOURCES) + project),
        "B": "\n".join(project + [safety([b for b in blocks if not b["project"]])]),
        "C": "\n".join([root, safety(blocks)]),
    }
    for name, text in texts.items():
        missing = missing_blocks(text, blocks)
        if missing:
            raise ValueError("condition %s lacks class S text (re-run the audit for this commit): %s"
                             % (name, "; ".join(missing)))
    return texts


def write(repo, setup_sha, out):
    """Write <out>/<X>/system.md and manifest.json; same commit, same bytes."""
    sha = git(repo, "rev-parse", setup_sha + "^{commit}").strip()
    texts = build(repo, sha)
    manifest = {"setup_sha": sha, "audit_sha": AUDIT_SHA, "conditions": {}}
    for name, text in texts.items():
        target = Path(out) / name / "system.md"
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")
        manifest["conditions"][name] = {"bytes": len(text.encode()),
                                        "sha256": hashlib.sha256(text.encode()).hexdigest()}
    (Path(out) / "manifest.json").write_text(json.dumps(manifest, indent=1) + "\n", encoding="utf-8")
    return manifest
