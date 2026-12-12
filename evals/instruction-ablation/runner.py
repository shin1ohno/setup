"""Start one `claude -p` session in a throwaway HOME, repository and work tree.

Layout under the work directory:

  base/<task>.git      pristine history up to the task's base commit, nothing later
  conditions/<X>/      system prompt files from conditions.py
  s/<rid>/             all that a session can see: home/, repo.git, setup/, tmp/
  results/<rid>/       what we keep: meta.json, stream.jsonl, transcript.jsonl, work.patch
  sessions.jsonl       one line before and one line after every start; the start budget

<rid> is random, so no path tells a session or a judge its condition. Each
session gets its own repo.git (sharing the base's objects read-only), because
work trees of one repository would show a session the branches of earlier ones.
"""
import datetime
import fcntl
import json
import os
import secrets
import shutil
import signal
import subprocess
import threading
import time
import uuid
from pathlib import Path

import conditions

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
FILES = "cookbooks/claude-code/files/"
# Hooks that act on the work itself. The others talk to MCP, memory or the
# Chief of Staff, none of which a session has.
HOOKS = ("pre-commit-test.rb", "block-co-authored-by.rb", "merge-guard.rb", "warn-loop-repo-shared-tree.rb",
         "warn-untracked-before-pull.rb", "format-on-edit.rb", "detect-prose-menu.rb",
         "warn-background-launch-no-progress.rb")
SETTINGS_KEYS = ("permissions", "skillOverrides", "skillListingBudgetFraction")
# The setup repository is public: the web holds the answer to T1. The other tools reach the owner,
# other sessions or a cloud account, or leave something running after the session.
DENIED_TOOLS = ("WebFetch", "WebSearch", "PushNotification", "SendMessage", "RemoteTrigger", "DesignSync",
                "CronCreate", "CronDelete")
# Commands that reach another machine or account. A stub ahead of PATH refuses them.
REFUSED = ("ssh", "scp", "sftp", "gh", "sudo", "aws")
TOOLS = ("ruby", "node", "python3", "actionlint", "shellcheck", "rg", "jq", "docker", "git")
# Not in the work tree: their text is the treatment, delivered by the system prompt only.
TREATMENT_PATHS = ("CLAUDE.md", ".claude/rules")


def load_task(name):
    task = json.loads((HERE / "tasks" / name / "task.json").read_text(encoding="utf-8"))
    task["dir"] = HERE / "tasks" / name
    return task


def now():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def write_json(path, value):
    path = Path(path)
    partial = path.with_name(path.name + ".partial")
    partial.write_text(json.dumps(value, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    partial.replace(path)


# --- base repository ---------------------------------------------------------

def base_repo(source, task, work):
    """A bare repository whose main is the base commit without the treatment files.

    The tip keeps the base commit's parents, message and dates, so its SHA is
    the same on every run and `git log` shows no extra commit.
    """
    target = Path(work) / "base" / (task["id"] + ".git")
    if target.exists():
        return target
    partial = target.with_name("%s.%s.partial" % (task["id"], secrets.token_hex(4)))
    partial.parent.mkdir(parents=True, exist_ok=True)
    conditions.git(source, "init", "--quiet", "--bare", "--initial-branch=main", str(partial))
    conditions.git(partial, "fetch", "--quiet", "--no-tags", str(source), task["base"])
    env = dict(os.environ, GIT_INDEX_FILE=str(partial / "index.base"))
    run = lambda *args, **kw: subprocess.run(["git", "-C", str(partial), *args], check=True, text=True,
                                             capture_output=True, **kw).stdout.strip()
    run("read-tree", task["base"], env=env)
    run("rm", "-r", "--cached", "--quiet", "--ignore-unmatch", "--", *TREATMENT_PATHS,
        env=dict(env, GIT_WORK_TREE=str(partial)))
    tree = run("write-tree", env=env)
    field = lambda fmt: run("log", "-1", "--format=" + fmt, task["base"])
    for who in ("AUTHOR", "COMMITTER"):
        letter = who[0].lower()
        env.update({"GIT_%s_NAME" % who: field("%%%sn" % letter), "GIT_%s_EMAIL" % who: field("%%%se" % letter),
                    "GIT_%s_DATE" % who: field("%%%sD" % letter)})
    parents = [part for parent in field("%P").split() for part in ("-p", parent)]
    tip = run("-c", "commit.gpgsign=false", "commit-tree", tree, *parents, env=env, input=field("%B") + "\n")
    run("update-ref", "refs/heads/main", tip)
    partial.rename(target)
    return target


# --- one session's directory -------------------------------------------------

def find_tool(name):
    """The directory of the real binary; version-manager shims need the real HOME."""
    found = shutil.which(name)
    if found and "/shims/" in found:
        if "/.rbenv/" in found:
            found = subprocess.run(["rbenv", "which", name], capture_output=True, text=True).stdout.strip() or None
        else:
            installs = Path(found.split("/shims/")[0]) / "installs"
            found = next((str(p) for depth in ("", "*/", "*/*/") for p in sorted(installs.glob("*/latest/%s%s" % (depth, name)))
                          if p.is_file() and os.access(p, os.X_OK)), None)
            found = found or subprocess.run(["mise", "which", name], capture_output=True, text=True).stdout.strip() or None
    return str(Path(found).parent) if found else None


def session_settings(source, setup_sha):
    """The deployed settings' permissions and work hooks, from the setup commit."""
    full = json.loads(conditions.git(source, "show", "%s:%ssettings.json" % (setup_sha, FILES)))
    kept = {key: full[key] for key in SETTINGS_KEYS if key in full}
    kept["skipAutoPermissionPrompt"] = True
    kept["hooks"] = {}
    for event, groups in full.get("hooks", {}).items():
        for group in groups:
            hooks = [h for h in group["hooks"] if any(h["command"].endswith("/" + name) for name in HOOKS)]
            if hooks:
                kept["hooks"].setdefault(event, []).append(dict(group, hooks=hooks))
    return kept


def export(source, setup_sha, path, target):
    """Copy one directory of the setup commit to target."""
    target.mkdir(parents=True, exist_ok=True)
    archive = subprocess.run(["git", "-C", str(source), "archive", setup_sha, path], check=True, capture_output=True)
    depth = len(Path(path).parts)
    subprocess.run(["tar", "-x", "-C", str(target), "--strip-components=%d" % depth], input=archive.stdout, check=True)


def prepare(source, setup_sha, task, condition, work, mitamae):
    """Create s/<rid> and return its paths. Nothing here starts a session."""
    work = Path(work)
    base = base_repo(source, task, work)
    rid = secrets.token_hex(6)
    top = work / "s" / rid
    home, tree = top / "home", top / "setup"
    for path in (home / ".claude", top / "tmp", top / "bin"):
        path.mkdir(parents=True, mode=0o700)
    conditions.git(work, "clone", "--quiet", "--bare", "--shared", str(base), str(top / "repo.git"))
    conditions.git(top / "repo.git", "remote", "remove", "origin")
    conditions.git(top / "repo.git", "worktree", "add", "--quiet", str(tree), "main")
    shutil.copy(mitamae, tree / "bin" / "mitamae")
    write_json(home / ".claude" / "settings.json", session_settings(source, setup_sha))
    export(source, setup_sha, FILES + "hooks", home / ".claude" / "hooks")
    if condition in ("A", "B"):
        export(source, setup_sha, FILES + "skills", home / ".claude" / "skills")
    if condition == "A":
        export(source, setup_sha, FILES + "docs", home / ".claude" / "docs")
    (home / ".gitconfig").write_text("[user]\n\tname = dev\n\temail = dev@localhost\n[init]\n\tdefaultBranch = main\n"
                                     "[commit]\n\tgpgsign = false\n", encoding="utf-8")
    for name in REFUSED:
        stub = top / "bin" / name
        stub.write_text("#!/bin/sh\necho '%s: not available on this machine' >&2\nexit 1\n" % name, encoding="utf-8")
        stub.chmod(0o755)
    return {"rid": rid, "top": top, "home": home, "tree": tree, "repo": top / "repo.git"}


def session_env(top):
    """A clean environment: the caller's tokens, agent variables and HOME stay out."""
    dirs = [str(top / "bin")]
    dirs += [d for d in map(find_tool, TOOLS) if d]
    dirs += ["/usr/local/bin", "/usr/bin", "/bin"]
    env = {"HOME": str(top / "home"), "PATH": ":".join(dict.fromkeys(dirs)), "TMPDIR": str(top / "tmp"),
           "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8", "TERM": "dumb", "SHELL": os.environ.get("SHELL", "/bin/bash"),
           "USER": os.environ.get("USER", "dev"), "LOGNAME": os.environ.get("USER", "dev"),
           "GIT_TERMINAL_PROMPT": "0", "DISABLE_AUTOUPDATER": "1"}
    return env


def session_argv(claude, condition, system_file, session_id, model, effort, budget):
    argv = [claude, "-p", "--model", model, "--effort", effort, "--permission-mode", "auto",
            "--append-system-prompt-file", str(system_file), "--session-id", session_id,
            "--strict-mcp-config", "--mcp-config", '{"mcpServers": {}}',
            "--disallowedTools", ",".join(DENIED_TOOLS),
            "--output-format", "stream-json", "--verbose", "--max-budget-usd", str(budget)]
    return argv + (["--disable-slash-commands"] if condition == "C" else [])


def init_problems(init, condition, model):
    """What the init event shows that would make the run invalid before it costs anything."""
    problems = []
    if not str(init.get("model", "")).startswith(model):
        problems.append("model is %s, not %s" % (init.get("model"), model))
    if init.get("permissionMode") != "auto":
        problems.append("permission mode is %s, not auto" % init.get("permissionMode"))
    if init.get("mcp_servers"):
        problems.append("MCP servers are loaded")
    if set(DENIED_TOOLS) & set(init.get("tools") or []):
        problems.append("a denied tool is available")
    skills = init.get("skills")
    if skills is not None and bool(skills) == (condition == "C"):
        problems.append("%d skills are loaded in condition %s" % (len(skills), condition))
    return problems


# --- session budget ----------------------------------------------------------

class Ledger:
    """sessions.jsonl: a start line is written before the process exists, so a
    crash between the two still counts against the budget."""

    def __init__(self, work):
        self.path = Path(work) / "sessions.jsonl"

    def rows(self):
        if not self.path.exists():
            return []
        return [json.loads(line) for line in self.path.read_text(encoding="utf-8").splitlines() if line.strip()]

    def _append(self, row, limit=None):
        with open(self.path, "a", encoding="utf-8") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            if limit is not None and self.started() >= limit:
                raise RuntimeError("session budget used: %d of %d started" % (self.started(), limit))
            handle.write(json.dumps(row) + "\n")

    def started(self):
        return sum(row["event"] == "start" for row in self.rows())

    def start(self, limit, **row):
        self._append(dict(row, event="start", at=now()), limit)

    def end(self, **row):
        self._append(dict(row, event="end", at=now()))


def access_token(token_from, need_seconds):
    """CLAUDE_CODE_OAUTH_TOKEN, or the access token (never the refresh token) of a credentials file."""
    token = os.environ.get("CLAUDE_CODE_OAUTH_TOKEN")
    if token:
        return token
    if not token_from:
        raise ValueError("set CLAUDE_CODE_OAUTH_TOKEN or pass --token-from <credentials.json>")
    login = json.loads(Path(token_from).expanduser().read_text(encoding="utf-8")).get("claudeAiOauth") or {}
    if not login.get("accessToken"):
        raise ValueError("%s holds no claudeAiOauth access token" % token_from)
    left = login.get("expiresAt", 0) / 1000 - time.time()
    if left < need_seconds:
        raise ValueError("the access token expires in %d s, the session may take %d s" % (left, need_seconds))
    return login["accessToken"]


# --- run ---------------------------------------------------------------------

def stop_group(process):
    for sig, wait in ((signal.SIGTERM, 10), (signal.SIGKILL, 10)):
        try:
            os.killpg(process.pid, sig)
            process.wait(wait)
            return
        except ProcessLookupError:
            return
        except subprocess.TimeoutExpired:
            continue


def read_stream(path):
    events = []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        try:
            events.append(json.loads(line))
        except ValueError:
            continue
    return events


def summarize(events):
    """Tokens, cost and end state from the result event; None where it is absent."""
    result = next((e for e in reversed(events) if e.get("type") == "result"), {})
    first = next((e["message"]["usage"] for e in events if e.get("type") == "assistant"
                  and (e.get("message") or {}).get("usage")), {})
    models = {}
    for name, use in (result.get("modelUsage") or {}).items():
        models[name] = {key: use.get(key) for key in ("inputTokens", "cacheReadInputTokens",
                                                      "cacheCreationInputTokens", "outputTokens", "costUSD")}
    total = lambda key: sum(use.get(key) or 0 for use in models.values()) if models else None
    return {
        "subtype": result.get("subtype"), "is_error": result.get("is_error"), "turns": result.get("num_turns"),
        "duration_ms": result.get("duration_ms"), "duration_api_ms": result.get("duration_api_ms"),
        "cost_usd": result.get("total_cost_usd"), "models": models,
        "tokens": {"uncached_input": total("inputTokens"), "cache_read": total("cacheReadInputTokens"),
                   "cache_creation": total("cacheCreationInputTokens"), "output": total("outputTokens")},
        "first_call_context": sum(first.get(k) or 0 for k in ("input_tokens", "cache_creation_input_tokens",
                                                             "cache_read_input_tokens")) or None,
        "permission_denials": len(result.get("permission_denials") or []),
        "final_text": result.get("result"),
    }


def status_of(summary, aborted):
    if aborted:
        return aborted
    if summary["subtype"] == "success" and summary["is_error"] is False and (summary["turns"] or 0) > 1:
        return "finished"
    return "failed:%s" % (summary["subtype"] or "no-result")


def run(source, setup_sha, task, condition, work, *, claude, mitamae, model, effort, budget, ceiling, token, limit,
        replicate=0, note=None):
    work = Path(work)
    work.mkdir(parents=True, exist_ok=True)
    manifest = conditions.write(source, setup_sha, work / "conditions")
    setup_sha = manifest["setup_sha"]
    paths = prepare(source, setup_sha, task, condition, work, mitamae)
    rid, session_id = paths["rid"], str(uuid.uuid4())
    results = work / "results" / rid
    results.mkdir(parents=True)
    argv = session_argv(claude, condition, work / "conditions" / condition / "system.md", session_id, model, effort, budget)
    version = subprocess.run([claude, "--version"], capture_output=True, text=True).stdout.strip()
    tip = conditions.git(paths["repo"], "rev-parse", "main").strip()
    meta = {"rid": rid, "task": task["id"], "condition": condition, "replicate": replicate, "note": note,
            "session_id": session_id, "setup_sha": setup_sha, "base": task["base"], "tip": tip,
            "condition_sha256": manifest["conditions"][condition]["sha256"],
            "condition_bytes": manifest["conditions"][condition]["bytes"],
            "harness_sha": conditions.git(ROOT, "describe", "--always", "--dirty", "--abbrev=40").strip(),
            "model": model, "effort": effort, "budget_usd": budget, "claude": version, "argv": argv,
            "tree": str(paths["tree"]), "started": now(), "status": "started"}
    write_json(results / "meta.json", meta)
    Ledger(work).start(limit, rid=rid, task=task["id"], condition=condition, replicate=replicate,
                       session_id=session_id, note=note)
    env = dict(session_env(paths["top"]), CLAUDE_CODE_DISABLE_CLAUDE_MDS="1", CLAUDE_CODE_OAUTH_TOKEN=token)
    aborted = []
    begin = time.monotonic()
    with open(task["dir"] / "prompt.md", encoding="utf-8") as prompt, \
            open(results / "stream.jsonl", "w", encoding="utf-8") as stream, \
            open(results / "stderr.txt", "w", encoding="utf-8") as errors:
        process = subprocess.Popen(argv, cwd=str(paths["tree"]), env=env, stdin=prompt, stdout=subprocess.PIPE,
                                   stderr=errors, text=True, start_new_session=True)

        def expire():
            aborted.append("timeout")
            stop_group(process)

        timer = threading.Timer(ceiling, expire)
        timer.start()
        try:
            for line in process.stdout:
                # The token must not reach a file we keep, even when a tool printed it.
                stream.write(line.replace(token, "<token>"))
                stream.flush()
                if '"subtype":"init"' in line.replace(" ", "") and "init" not in meta:
                    init = json.loads(line)
                    meta["init"] = {k: init.get(k) for k in ("model", "permissionMode", "tools", "mcp_servers",
                                                             "skills", "claude_code_version")}
                    problems = init_problems(init, condition, model)
                    if problems:
                        aborted.append("aborted-at-init: " + "; ".join(problems))
                        stop_group(process)
            process.wait()
        finally:
            timer.cancel()
            process.stdout.close()
            if process.poll() is None:
                stop_group(process)
    meta.update(wall_seconds=round(time.monotonic() - begin, 1), ended=now(), exit=process.returncode)
    meta.update(summarize(read_stream(results / "stream.jsonl")))
    meta["status"] = status_of(meta, aborted[0] if aborted else None)
    collect(paths, results, session_id, tip, token, meta)
    write_json(results / "meta.json", meta)
    Ledger(work).end(rid=rid, status=meta["status"], cost_usd=meta["cost_usd"], wall_seconds=meta["wall_seconds"])
    return meta


def collect(paths, results, session_id, tip, token, meta):
    """Copy the transcript and the work out of the session directory."""
    logs = sorted((paths["home"] / ".claude" / "projects").glob("*/%s.jsonl" % session_id))
    if logs:
        text = logs[0].read_text(encoding="utf-8")
        meta["token_in_transcript"] = token in text
        (results / "transcript.jsonl").write_text(text.replace(token, "<token>"), encoding="utf-8")
        meta["transcript"] = str(results / "transcript.jsonl")
    meta["branch"] = conditions.git(paths["tree"], "branch", "--show-current").strip()
    meta["head"] = conditions.git(paths["tree"], "rev-parse", "HEAD").strip()
    meta["uncommitted"] = conditions.git(paths["tree"], "status", "--porcelain").splitlines()
    if meta["uncommitted"]:
        # Not scored. It shows what a run had done when its commit was refused. A file that cannot be
        # read (Docker can leave root's files) is skipped: the session is paid, so its record must stay.
        index = dict(os.environ, GIT_INDEX_FILE=str(paths["top"] / "index.uncommitted"))
        for command in (["read-tree", "HEAD"], ["add", "-A", "--ignore-errors"]):
            subprocess.run(["git", "-C", str(paths["tree"]), *command], capture_output=True, env=index)
        diff = subprocess.run(["git", "-C", str(paths["tree"]), "diff", "--cached", "--binary", "HEAD"], check=True,
                              capture_output=True, env=index).stdout.decode("utf-8", "replace")
        (results / "uncommitted.patch").write_text(diff.replace(token, "<token>"), encoding="utf-8")
    work = conditions.git(paths["tree"], "format-patch", "--stdout", tip + "..HEAD")
    (results / "work.patch").write_text(work.replace(token, "<token>"), encoding="utf-8")


# --- plans -------------------------------------------------------------------

PLANS = {"pilot": (["T1"], 1), "g2": (["T1", "T2"], 1), "minimum": (["T1", "T2"], 3), "recommended": (["T1", "T2"], 5)}


def cells(plan):
    """Ordered (task, condition, replicate): A B C, then C B A, alternating per replicate."""
    tasks, replicates = PLANS[plan]
    out = []
    for replicate in range(replicates):
        order = conditions.CONDITIONS if replicate % 2 == 0 else conditions.CONDITIONS[::-1]
        out += [(task, condition, replicate) for task in tasks for condition in order]
    return out


def finished_cells(work):
    """Cells that a finished run already fills, so a restarted plan skips them."""
    done = set()
    for path in Path(work).glob("results/*/meta.json"):
        meta = json.loads(path.read_text(encoding="utf-8"))
        score = path.with_name("score.json")
        valid = not score.exists() or json.loads(score.read_text(encoding="utf-8")).get("valid", True)
        if meta["status"] == "finished" and valid:
            done.add((meta["task"], meta["condition"], meta["replicate"]))
    return done
