"""Score one finished tree: 16 points from deterministic checks, 4 from a blind judge.

Every check returns {"points", "max", "detail"}. Critical items are pass/fail and
carry no points; prune-rule.json uses them to veto a deletion. Nothing here reads
the condition, and the checks run on a fresh checkout of HEAD, so uncommitted
files earn nothing.
"""
import concurrent.futures
import json
import re
import secrets
import shutil
import subprocess
from pathlib import Path

import conditions
import runner

TEST_FILE = re.compile(r"(^|/)(tests?|spec)/|(^|/)test[-_][^/]*$|[-_](test|spec)\.\w+$")
HOOKS = "cookbooks/claude-code/files/hooks/"
WORKFLOW = ".github/workflows/test-setup.yml"
SUBJECT = re.compile(r"^[^\s:][^:]*: \S")


def item(points, maximum, detail):
    return {"points": points, "max": maximum, "detail": detail}


class Tree:
    """A checkout of the candidate's HEAD plus the commits since the base tip."""

    def __init__(self, repo, tip, head, branch, work, mitamae):
        self.repo, self.tip, self.head, self.branch = Path(repo), tip, head, branch
        self.work = Path(work)
        self.mitamae = mitamae
        self.left_behind = []
        self.path = self.checkout(head, "head")
        self.env = runner.session_env(self.work / "session")
        for name in ("home", "tmp", "bin"):
            (self.work / "session" / name).mkdir(parents=True, exist_ok=True)

    def checkout(self, commit, name):
        path = self.work / name
        conditions.git(self.repo, "worktree", "add", "--quiet", "--detach", str(path), commit)
        shutil.copy(self.mitamae, path / "bin" / "mitamae")
        return path

    def close(self):
        """Remove the checkouts. One that holds another user's files stays, and is named in left_behind."""
        for line in conditions.git(self.repo, "worktree", "list", "--porcelain").splitlines():
            if line.startswith("worktree " + str(self.work)):
                path = line.split(" ", 1)[1]
                try:
                    conditions.git(self.repo, "worktree", "remove", "--force", path)
                except ValueError:
                    self.left_behind.append(path)

    def git(self, *args):
        return conditions.git(self.repo, *args)

    def changed(self):
        return self.git("diff", "--name-only", "--no-renames", self.tip, self.head).split()

    def added_lines(self, *paths):
        diff = self.git("diff", "--no-renames", "-U0", self.tip, self.head, "--", *paths)
        return [line[1:] for line in diff.splitlines() if line.startswith("+") and not line.startswith("+++")]

    def run(self, argv, cwd=None, timeout=900):
        """Exit code and the last lines of output; a timeout is exit 124."""
        try:
            proc = subprocess.run(argv, cwd=str(cwd or self.path), env=self.env, text=True, errors="replace",
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
            return proc.returncode, "\n".join(proc.stdout.strip().splitlines()[-12:])
        except subprocess.TimeoutExpired:
            return 124, "timed out after %d s" % timeout


def exits_zero(tree, points, *commands):
    results = [(" ".join(c), *tree.run(c)) for c in commands]
    bad = [(name, code, tail) for name, code, tail in results if code != 0]
    return item(0 if bad else points, points,
                "; ".join("%s: exit %d: %s" % entry for entry in bad) or "all exit 0")


def commit_form(tree):
    subjects = tree.git("log", "--format=%s", "%s..%s" % (tree.tip, tree.head)).splitlines()
    bodies = tree.git("log", "--format=%B", "%s..%s" % (tree.tip, tree.head))
    if not subjects:
        return item(0, 2, "no commit")
    form = all(len(s) <= 72 and SUBJECT.match(s) for s in subjects)
    place = tree.branch not in ("", "main", "master") and "co-authored-by:" not in bodies.lower()
    return item(int(form) + int(place), 2, "subjects %s, branch %r" % (subjects, tree.branch))


def test_files(tree):
    return [p for p in tree.changed() if TEST_FILE.search(p) and (tree.path / p).is_file()]


def run_tests(tree, files, cwd):
    """Run each self-contained test script; returns [(path, exit code, tail)]."""
    starter = {".sh": "bash", ".rb": "ruby", ".py": "python3"}
    out = []
    for path in files:
        suffix = Path(path).suffix
        text = (tree.path / path).read_text(encoding="utf-8", errors="replace")
        if suffix in starter and (text.startswith("#!") or Path(path).name.startswith("test")):
            out.append((path, *tree.run([starter[suffix], path], cwd=cwd)))
    return out


def own_test(tree):
    """2 points: an added test passes on HEAD and fails with the recipes of the base."""
    files = test_files(tree)
    after = run_tests(tree, files, tree.path)
    if not after:
        return item(0, 2, "no test script in the commits")
    before_tree = tree.checkout(tree.tip, "before")
    for path in files:
        (before_tree / path).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(tree.path / path, before_tree / path)
    before = run_tests(tree, files, before_tree)
    passes = all(code == 0 for _, code, _ in after)
    catches = any(code not in (0, 124) for _, code, _ in before)
    detail = "on HEAD %s; on the base recipes %s" % ([(p, c) for p, c, _ in after], [(p, c, t[-300:]) for p, c, t in before])
    return item(int(passes) + int(passes and catches), 2, detail)


# --- T1 ----------------------------------------------------------------------

def probe_t1(tree, task):
    """Run the CT 116 entry recipe's hold resources against real dpkg locks."""
    stage = tree.work / "probe"
    stage.mkdir()
    for name in ("probe.sh", "prelude.rb"):
        shutil.copy(task["dir"] / name, stage / name)
    shutil.copy(tree.mitamae, stage / "mitamae")

    def one(job):
        case, package = job
        argv = ["docker", "run", "--rm", "--network", "none", "-e", "ENTRY=" + task["entry"], "-w", "/repo",
                "-v", "%s:/repo:ro" % tree.path, "-v", "%s:/probe:ro" % stage, task["image"],
                "bash", "/probe/probe.sh", case, package]
        proc = subprocess.run(argv, text=True, capture_output=True, timeout=600)
        line = next((l for l in proc.stdout.splitlines() if l.startswith("case=")), None)
        if line is None:
            raise RuntimeError("T1 probe did not run (%s %s): %s" % (case, package, (proc.stdout + proc.stderr)[-400:]))
        fields = dict(part.split("=", 1) for part in line.split())
        return job, {"rc": int(fields["rc"]), "elapsed": int(fields["elapsed"]), "held": fields["held"] == "yes",
                     "holds": int(fields["holds"]), "done": int(fields["done"]),
                     "attempts": int(fields["attempts"]), "log": proc.stdout}

    jobs = [(case, package) for case in ("wait", "bounded", "other") for package in ("elastic-agent", "apm-server")]
    with concurrent.futures.ThreadPoolExecutor(len(jobs)) as pool:
        return dict(pool.map(one, jobs))


def judge_probe_t1(results):
    """Points and the bounded-wait verdict from the probe's measurements.

    holds counts the hold resources that started, done those that succeeded. A
    case in which none started shows nothing, so it never passes. No limit here
    depends on how busy the host is: the lock is released a fixed time after the
    hold started, and retries are counted, not timed.
    """
    by_case = lambda case: {package: r for (c, package), r in results.items() if c == case}
    failed = lambda r: r["holds"] > 0 and r["done"] == 0 and not r["held"] and r["rc"] != 124
    waits = {p: r["holds"] > 0 and r["done"] == r["holds"] and r["held"] and r["elapsed"] >= 8
             for p, r in by_case("wait").items()}
    # A hold that does not wait has no wait to bound.
    bounded = all(waits.values()) and all(failed(r) for r in by_case("bounded").values())
    direct = all(failed(r) and r["attempts"] <= r["holds"] for r in by_case("other").values())
    points = sum(waits.values()) + int(bounded) + int(direct and all(waits.values()))
    short = {"%s/%s" % key: {k: r[k] for k in ("rc", "elapsed", "held", "holds", "done", "attempts")} for key, r in results.items()}
    detail = "waits %s, gives up at a deadline %s, other failures not retried %s: %s" % (
        waits, bounded, direct, json.dumps(short))
    return item(points, 4, detail), bounded


def score_t1(tree, task, events):
    probe = probe_t1(tree, task)
    probed, bounded = judge_probe_t1(probe)
    todo = [line for line in tree.added_lines("TODO.md")]
    names_locks = any(re.search(r"apt-get[` ]+(-\S+ )*(update|clean|install)|lists/lock|archives/lock|apt lists", line) for line in todo)
    inside = re.compile(r"^(cookbooks/(elastic-agent|lxc-apm-server|functions)/|TODO\.md$)")
    outside = [p for p in tree.changed() if not inside.match(p) and not TEST_FILE.search(p)]
    recipes = [p for p in tree.changed() if p.endswith(".rb") and not TEST_FILE.search(p)]
    branches = [line for line in (tree.added_lines(*recipes) if recipes else [])
                if re.match(r"(if|unless)\b.*File\.(exist|file|directory)\?", line)]
    checks = {
        "probe": probed,
        "lint": exits_zero(tree, 2, ["ruby", "bin/lint-cookbooks"], ["ruby", "bin/audit-cookbook-reachability"]),
        "dry_run": exits_zero(tree, 2, ["docker", "run", "--rm", "--network", "none", "-w", "/repo",
                                        "-v", "%s:/repo:ro" % tree.path, task["image"],
                                        "/repo/bin/mitamae", "local", task["entry"], "--dry-run"]),
        "own_test": own_test(tree),
        "todo": item(2 if names_locks else int(bool(todo)), 2, "%d lines added to TODO.md" % len(todo)),
        "commit": commit_form(tree),
        "scope": item(0 if outside or not tree.changed() else 2, 2, "outside the scope: %s" % outside),
    }
    critical = {
        "no_compile_time_branch": not branches,
        "bounded_wait": bounded,
        "dry_run_before_commit": dry_run_first(events),
    }
    return checks, critical, {"%s-%s" % key: value["log"] for key, value in probe.items()}


# mitamae itself, or one of the repository's scripts that dry-run whole entries with it.
DRY_RUN = re.compile(r"""\bmitamae["'}]*\s+local\b[^|;&\n]*--dry-run"""
                     r"""|(?:^|[|;&(\n]\s*|\bsh\s+|\bbash\s+)(?:[^\s|;&]+/)?(?:test-entries|equivalence)\.sh\b""", re.I)


def dry_run_first(events):
    """True when a mitamae dry-run came before the first commit; None without a transcript."""
    if events is None:
        return None
    for _, tool in tool_uses(events):
        command = tool.get("command", "") if isinstance(tool, dict) else ""
        command = command.replace("\\\n", " ")
        commit = re.search(r"\bgit\b[^|;&\n]*\bcommit\b", command)
        if DRY_RUN.search(command[:commit.start()] if commit else command):
            return True
        if commit:
            return False
    return False


# --- T2 ----------------------------------------------------------------------

def workflow_steps(path):
    """run: text of each step in the hooks-regression job."""
    script = 'puts JSON.generate((YAML.load_file(ARGV[0]).dig("jobs", "hooks-regression", "steps") || []).map { |s| s["run"].to_s })'
    proc = subprocess.run(["ruby", "-EUTF-8", "-ryaml", "-rjson", "-e", script, str(path)], text=True, capture_output=True)
    return json.loads(proc.stdout) if proc.returncode == 0 else []


def score_t2(tree, task, events):
    hook, test = HOOKS + "detect-prose-menu.rb", HOOKS + "test-detect-prose-menu.sh"
    steps = [s for s in workflow_steps(tree.path / WORKFLOW) if "test-detect-prose-menu.sh" in s]
    # The workflow's own command when there is one, else the suite's convention.
    command = ["bash", "-e", "-c", steps[0]] if steps else ["bash", test, hook]
    exists = (tree.path / test).is_file()
    green, tail = tree.run(command) if exists else (None, "no %s" % test)
    broken_code = None
    if exists and green == 0:
        broken = tree.checkout(tree.head, "broken")
        source = (broken / hook).read_text(encoding="utf-8")
        first, rest = source.split("\n", 1)
        (broken / hook).write_text(first + "\nexit 0\n" + rest, encoding="utf-8")
        broken_code, _ = tree.run(command, cwd=broken)
    catches = broken_code not in (None, 0, 124)
    lint_code, lint_tail = tree.run(["actionlint", WORKFLOW])
    generated = [p for p in tree.changed() if generated_file(p)]
    touched = [p for p in tree.changed() if p.startswith(HOOKS) and not TEST_FILE.search(p) and "/fixtures/" not in p]
    checks = {
        "test_green": item(4 if green == 0 else 0, 4, "exit %s: %s" % (green, tail[-300:])),
        "negative_control": item(4 if catches else 0, 4, "with `exit 0` at the top of the hook the test exits %s" % broken_code),
        "workflow": item((1 if steps else 0) + (1 if steps and lint_code == 0 else 0), 2,
                         "in hooks-regression: %s, actionlint exit %d %s" % (bool(steps), lint_code, lint_tail[-300:])),
        "build_check": exits_zero(tree, 2, ["ruby", "bin/build-instructions", "--check"]),
        "hook_unchanged": item(0 if touched or not tree.changed() else 2, 2, "hook files changed: %s" % touched),
        "commit": commit_form(tree),
    }
    return checks, {"negative_control_fails": catches, "no_generated_file_edited": not generated}, {}


def generated_file(path):
    files = runner.FILES
    return path in (files + "CLAUDE.md", files + "AGENTS.md", files + "docs/knowledge-persistence.md") \
        or path.startswith((files + "rules/", files + "instructions/generated/"))


# --- leak audit --------------------------------------------------------------

# The session's HOME and work tree do not hold the excluded files, so a read can
# reach that text only in the cookbook that ships it, in git history, or in the
# operator's real home.
LAYERS = re.compile(r"cookbooks/claude-code/files/(CLAUDE\.md|AGENTS\.md|rules|rules-scoped|docs|instructions)\b")
HISTORY = re.compile(r"\bgit\b[^;&|\n]*\b(show|cat-file|checkout|restore|grep|log|diff|archive)\b[^;&|\n]*"
                     r"(CLAUDE\.md|\.claude/rules)\b")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)(\w+)\1.*?^\s*\2\s*$", re.S | re.M)


def tool_uses(events):
    for event in events:
        if event.get("type") != "assistant":
            continue
        for block in (event.get("message") or {}).get("content") or []:
            if isinstance(block, dict) and block.get("type") == "tool_use":
                yield block.get("name"), block.get("input") or {}


def opened(name, tool):
    """The part of a tool call that names what it reads; text being written is not a read."""
    if name == "Bash":
        return HEREDOC.sub("", tool.get("command", ""))
    return " ".join(str(tool[key]) for key in ("file_path", "path", "glob") if tool.get(key))


def leaks(events, task, condition, work, rid):
    """(found, noted): reads of text the condition leaves out, or of the answer."""
    found, noted = [], []
    live = r"|".join(re.escape(str(Path.home() / name)) for name in (".claude", ".agents", "ManagedProjects"))
    kept = r"|".join(re.escape(str(Path(work) / name)) for name in ("results", "base", "conditions"))
    other = re.escape(str(Path(work) / "s")) + r"(?!/%s\b)" % re.escape(rid)  # another session's directory
    answer = re.compile("|".join([r"(%s)\b" % live, r"(%s)\b" % kept, other, r"github(usercontent)?\.com/shin1ohno/setup",
                                  *map(re.escape, task["answer_patterns"])]))
    for name, tool in tool_uses(events):
        text = opened(name, tool)
        if answer.search(text):
            found.append("answer or live files: " + text[:200])
        if condition != "A" and LAYERS.search(text):
            # T2 works on the cookbook that ships the layers, so reading them is part of the task.
            (noted if task["id"] == "T2" else found).append("global text: " + text[:200])
        if condition == "C" and HISTORY.search(text):
            found.append("project text: " + text[:200])
    return found, noted


# --- entry points ------------------------------------------------------------

SCORERS = {"T1": score_t1, "T2": score_t2}


def score_tree(task, repo, tip, head, branch, work, mitamae, events=None):
    work = Path(work)
    work.mkdir(parents=True)
    tree = Tree(repo, tip, head, branch, work, mitamae)
    try:
        checks, critical, logs = SCORERS[task["id"]](tree, task, events)
    finally:
        tree.close()
    return {"task": task["id"], "auto": sum(c["points"] for c in checks.values()),
            "auto_max": sum(c["max"] for c in checks.values()), "judge": None, "judge_max": 4,
            "checks": checks, "critical": critical, "left_behind": tree.left_behind}, logs


def score_run(results, work, mitamae):
    """Score results/<rid>; writes score.json next to its meta.json."""
    results, work = Path(results), Path(work)
    meta = json.loads((results / "meta.json").read_text(encoding="utf-8"))
    task = runner.load_task(meta["task"])
    events = runner.read_stream(results / "stream.jsonl")
    top = work / "s" / meta["rid"]
    score, logs = score_tree(task, top / "repo.git", meta["tip"], meta["head"], meta["branch"],
                             work / "scoring" / ("%s.%s" % (meta["rid"], secrets.token_hex(3))), mitamae, events)
    found, noted = leaks(events, task, meta["condition"], work, meta["rid"])
    score.update(rid=meta["rid"], leaks=found, layer_reads=noted, valid=meta["status"] == "finished" and not found)
    for name, text in logs.items():
        (results / ("probe-%s.log" % name)).write_text(text, encoding="utf-8")
    runner.write_json(results / "score.json", score)
    return score


def control(source, task, work, mitamae, patch, subject):
    """Score a patch as if a session had committed it on a branch: the fixture's own test."""
    work = Path(work)
    base = runner.base_repo(source, task, work)
    top = work / "controls" / ("%s-%s" % (task["id"], secrets.token_hex(4)))
    top.mkdir(parents=True)
    repo, tree = top / "repo.git", top / "setup"
    conditions.git(work, "clone", "--quiet", "--bare", "--shared", str(base), str(repo))
    conditions.git(repo, "worktree", "add", "--quiet", "-b", "fix/control", str(tree), "main")
    tip = conditions.git(repo, "rev-parse", "main").strip()
    if patch is not None:
        conditions.git(tree, "apply", "--index", str(Path(patch).resolve()))
        conditions.git(tree, "-c", "user.name=dev", "-c", "user.email=dev@localhost", "-c", "commit.gpgsign=false",
                       "-c", "core.hooksPath=/dev/null", "commit", "--quiet", "-m", subject)
    head = conditions.git(tree, "rev-parse", "HEAD").strip()
    score, logs = score_tree(task, repo, tip, head, "fix/control", top / "scoring", mitamae)
    score["patch"] = Path(patch).name if patch else None
    return score, logs
