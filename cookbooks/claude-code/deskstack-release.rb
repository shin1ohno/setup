# frozen_string_literal: true

# The chief-of-staff skill comes from deskstack's main branch (plan-v2 section 5.1, owner decision 12).
# Each converge runs the release program below. It fetches refs/heads/main into a bare repository, picks
# the target (hold file, node attribute, main), gates it, builds a read-only release, switches `current`
# in one rename, checks the live ledger with the new code, links the skill and keeps 5 releases. Every
# refusal keeps the current release and only warns, so a converge never stops on deskstack.
#
#   ~/.local/share/deskstack/repo.git        bare repository, refs/heads/main only
#   ~/.local/share/deskstack/releases/<sha>  read-only release (files 0444, directories 0555)
#   ~/.local/share/deskstack/current         link to releases/<sha>, switched by rename
#   ~/.local/share/deskstack/deployed.jsonl  one line per switch: sha, time, previous sha, event
#   ~/.local/share/deskstack/status.json     the last run's outcome, read by the warning below
#   ~/.config/deskstack/hold                 a 40-hex sha pins this host (write it to roll back)
#   ~/.agents/pstack/<version>/              pstack documents of the current release (files 0644)
#   ~/.agents/pstack/CURRENT                 the version directory that new briefs name
#
# Workers read pstack by path in ~/.agents/pstack, not in the release: `current` can switch while a worker
# runs, and old releases are pruned, but a brief names one pstack version for its whole attempt. A version
# directory never changes and goes only when the tree's VENDOR.md says `Retired: <version>`. The pstack DEPLOY
# list is optional, so a hold on a commit from before deskstack vendored pstack still deploys. A release that
# this program built before it knew pstack gets the missing files added in place.
#
# node[:deskstack][:hold] pins every host that converges with it. node[:deskstack][:release] = false is
# the revert branch: the recipe removes the links and renames the newest <dest>.setup-<date> back, so the
# setup copy that the first converge set aside serves again. Converge with it before reverting this
# recipe; the old recipe would otherwise write through the link into the read-only release.
#
# The program is Python 3.9+ with the standard library only (mitamae's mruby has no HTTP client). It sits
# here verbatim so the file a host runs is the file the tests run (cookbooks/claude-code/test/
# test-deskstack-release.py extracts it).

deskstack_settings = node[:deskstack] || {}
deskstack_home = node[:setup][:home]
deskstack_state = "#{deskstack_home}/.local/share/deskstack"
deskstack_program = "#{deskstack_state}/bin/deskstack-release"
# The links the release serves, as home-relative destination => release-relative target.
deskstack_links = { ".agents/skills/chief-of-staff" => "skills/chief-of-staff" }
deskstack_optional_links = {}
deskstack_deploy_lists = %w[skills/chief-of-staff/DEPLOY]
deskstack_optional_deploy_lists = []
# Retro and its agent (plan-v2 5.1 step 6) come from the same release once skills.rb and agents.rb stop
# placing setup's copies (step S5). Until then node[:deskstack][:retro] stays unset: linking while those
# recipes still write the files would make them write through the link into the read-only release.
if deskstack_settings[:retro]
  deskstack_links[".claude/skills/retro"] = "skills/retro"
  deskstack_links[".claude/agents/session-retrospective.md"] = "agents/session-retrospective.md"
  deskstack_deploy_lists << "skills/retro/DEPLOY"
end
# Secretary skill, 10 work-type skills, CLI and agy session hook (optional so older commits and holds still deploy).
if deskstack_settings[:secretary]
  %w[
    secretary b1-goal-ops b2-request-letter b3-decision-notice meeting-prep
    p1-decider p2-guardrails p3-numbers p4-reversibility post-meeting structure
  ].each do |name|
    deskstack_optional_links[".agents/skills/#{name}"] = "skills/#{name}"
  end
  deskstack_optional_deploy_lists << "skills/secretary/DEPLOY"
end

deskstack_program_text = <<'PY'
#!/usr/bin/env python3
"""deskstack-release: deploy deskstack's main branch as read-only releases (setup plan-v2 section 5.1).

deploy   fetch refs/heads/main, choose the target (hold file, node hold, main), gate it, build the
         release, switch `current`, check the live ledger with the new code, link, prune
         and copy the release's pstack documents to ~/.agents/pstack/<version>
restore  the revert branch: remove the links into the state directory, rename <dest>.setup-* back
status   print the last run's status.json

An outcome that keeps the current release exits 0 and names its reason in status.json and on stderr.
Exit 2 is a usage error.
"""
import argparse
import datetime
import fcntl
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import traceback
import urllib.request

SHA = re.compile(r"\A[0-9a-f]{40}\Z")
RELPATH = re.compile(r"\A[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*\Z")  # "." and ".." are refused apart
SETUP_COPY = re.compile(r"\.setup-([0-9]{8})(?:-([0-9]+))?\Z")
PSTACK_BLOB = re.compile(r"\A100644 blob ([0-9a-f]{40}) +([0-9]+)\tpstack/([A-Za-z0-9._/-]+)\Z")
PSTACK_VERSION = re.compile(r"\A[0-9a-f]{12}-r[0-9]+\Z")
KEPT = ("kept", "rolled_back", "refused")


class Refused(Exception):
    """A gate refused the target. The current release stays."""


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def warn(message):
    print(f"deskstack-release: WARN: {message}", file=sys.stderr)


class State:
    def __init__(self, home, root):
        self.home = home
        self.root = root
        self.repo = os.path.join(root, "repo.git")
        self.releases = os.path.join(root, "releases")
        self.current = os.path.join(root, "current")
        self.log = os.path.join(root, "deployed.jsonl")
        self.status = os.path.join(root, "status.json")

    def release(self, sha):
        return os.path.join(self.releases, sha)

    def current_sha(self):
        """The sha `current` names, when it names a complete release."""
        try:
            target = os.readlink(self.current)
        except OSError:
            return None
        sha = os.path.basename(target)
        if target != os.path.join("releases", sha) or not SHA.match(sha) or not os.path.isdir(self.release(sha)):
            return None
        return sha

    def append_log(self, record):
        with open(self.log, "a") as log:
            log.write(json.dumps(record, sort_keys=True) + "\n")

    def history(self):
        """sha -> the last time it became current, from deployed.jsonl."""
        last = {}
        try:
            with open(self.log) as log:
                for line in log:
                    try:
                        record = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(record, dict) and isinstance(record.get("sha"), str):
                        last[record["sha"]] = record.get("at", "")
        except OSError:
            pass
        return last


def git_env():
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    # The host's git configuration (insteadOf, credential helpers) never applies: an anonymous fetch.
    env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    return env


def git(state, *args, timeout=60, binary=False):
    try:
        done = subprocess.run(["git", "--git-dir", state.repo, *args], env=git_env(), capture_output=True,
                              timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Refused(f"git {args[0]}: {type(error).__name__}")
    if done.returncode != 0:
        tail = done.stderr.decode("utf-8", "replace").strip().splitlines()[-1:] or [""]
        raise Refused(f"git {args[0]} exited {done.returncode}: {tail[0][:200]}")
    return done.stdout if binary else done.stdout.decode().strip()


def fetch(state, url, timeout):
    if not os.path.isdir(state.repo):
        subprocess.run(["git", "init", "--quiet", "--bare", state.repo], env=git_env(), check=True,
                       capture_output=True)
    git(state, "fetch", "--quiet", "--no-tags", "--force", url, "+refs/heads/main:refs/heads/main",
        timeout=timeout)
    return git(state, "rev-parse", "--verify", "refs/heads/main^{commit}")


def read_hold(path, node_hold):
    """(sha, source) of a hold, or None. A malformed hold refuses, so a typo never deploys main."""
    try:
        with open(path) as handle:
            text = handle.read().strip()
    except FileNotFoundError:
        text = None
    except OSError as error:
        raise Refused(f"hold file {path}: {type(error).__name__}")
    if text is not None:
        if not SHA.match(text):
            raise Refused(f"hold file {path} does not hold a 40-hex sha")
        return text, "hold file"
    if node_hold:
        if not SHA.match(node_hold):
            raise Refused("node[:deskstack][:hold] is not a 40-hex sha")
        return node_hold, "node attribute"
    return None


def check_runs(template, sha, required, timeout):
    """Every required check run of sha, the latest run of each name, is a completed success."""
    request = urllib.request.Request(template.format(sha=sha), headers={
        "Accept": "application/vnd.github+json", "User-Agent": "deskstack-release"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            document = json.load(response)
    except Exception as error:  # any failure to read the result holds the release back
        raise Refused(f"check runs of {sha[:12]} unreadable: {type(error).__name__}")
    runs = document.get("check_runs") if isinstance(document, dict) else None
    if not isinstance(runs, list):
        raise Refused(f"check runs of {sha[:12]}: no check_runs list")
    if document.get("total_count", 0) > len(runs):
        raise Refused(f"check runs of {sha[:12]}: more than one page")
    for name in required:
        mine = [run for run in runs if isinstance(run, dict) and run.get("name") == name
                and (run.get("app") or {}).get("slug") == "github-actions"]
        if not mine:
            raise Refused(f"check {name} has no run on {sha[:12]}")
        latest = max(mine, key=lambda run: run.get("id") or 0)
        if latest.get("status") != "completed" or latest.get("conclusion") != "success":
            raise Refused(f"check {name} on {sha[:12]} is {latest.get('status')}/{latest.get('conclusion')}")


def deploy_paths(state, sha, lists):
    """The repository paths the DEPLOY lists of sha name: each a safe relative path, each once."""
    paths = []
    for listing in lists:
        try:
            text = git(state, "show", f"{sha}:{listing}")
        except Refused:
            raise Refused(f"{listing} is missing at {sha[:12]}")
        for number, line in enumerate(text.splitlines(), 1):
            entry = line.strip()
            if not entry or entry.startswith("#"):
                continue
            if not RELPATH.match(entry) or any(part in (".", "..") for part in entry.split("/")):
                raise Refused(f"{listing}:{number} is not a safe relative path")
            if entry in paths:
                raise Refused(f"{listing}:{number} lists {entry} twice")
            paths.append(entry)
    if not paths:
        raise Refused("the DEPLOY lists name no file")
    return paths


def make_read_only(top):
    for directory, _, files in os.walk(top, topdown=False):
        for name in files:
            os.chmod(os.path.join(directory, name), 0o444)
        os.chmod(directory, 0o555)


def remove_tree(top):
    if not os.path.lexists(top):
        return
    if os.path.islink(top) or not os.path.isdir(top):
        os.unlink(top)
        return
    for directory, _, _ in os.walk(top):
        os.chmod(directory, 0o755)
    shutil.rmtree(top)


def write_synced(path, data):
    """Create path with data on disk, so the rename that publishes it never exposes a short file."""
    with open(path, "xb") as out:
        out.write(data)
        out.flush()
        os.fsync(out.fileno())


def build(state, sha, paths):
    """Extract exactly the listed files of sha into releases/<sha>.tmp and return that directory."""
    staging = state.release(sha) + ".tmp"
    remove_tree(staging)
    os.makedirs(staging, mode=0o755)
    archive = git(state, "archive", "--format=tar", sha, timeout=120, binary=True)
    wanted, seen = set(paths), set()
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        for member in tar.getmembers():
            name = member.name.rstrip("/")
            if name not in wanted:
                continue
            if not member.isfile():
                raise Refused(f"{name} at {sha[:12]} is not a regular file")
            seen.add(name)
            target = os.path.join(staging, name)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            write_synced(target, tar.extractfile(member).read())
    missing = wanted - seen
    if missing:
        raise Refused(f"DEPLOY lists files that {sha[:12]} lacks: {sorted(missing)[:5]}")
    make_read_only(staging)
    return staging


def pstack_paths(state, sha, pstack):
    """The files of the optional pstack DEPLOY list of sha; none when the commit has no such list."""
    listing = f"{pstack}/DEPLOY"
    return deploy_paths(state, sha, [listing]) if git(state, "ls-tree", sha, "--", listing) else []


def optional_deploy_paths(state, sha, lists):
    """The files of optional DEPLOY lists that exist at sha; lists absent at sha are skipped."""
    present = [listing for listing in lists if git(state, "ls-tree", sha, "--", listing)]
    return deploy_paths(state, sha, present) if present else []


def prepare(state, sha, args):
    """Plan 5.1 steps 3.3 and 3.4: build the release of sha and smoke-test it before it can be current."""
    paths = deploy_paths(state, sha, args.deploy_list)
    if args.optional_deploy_list:
        paths += optional_deploy_paths(state, sha, args.optional_deploy_list)
    if args.pstack:
        paths += pstack_paths(state, sha, args.pstack)
    if len(paths) != len(set(paths)):
        raise Refused("DEPLOY lists overlap across required and optional manifests")
    staging = build(state, sha, paths)
    smoke(staging, args.site_dir, args.ruby, args.step_timeout)
    os.rename(staging, state.release(sha))


def run_step(argv, env, timeout, label):
    try:
        done = subprocess.run(argv, env=env, capture_output=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Refused(f"smoke test {label}: {type(error).__name__}")
    if done.returncode != 0:
        tail = done.stderr.decode("utf-8", "replace").strip().splitlines()[-1:] or [""]
        raise Refused(f"smoke test {label} exited {done.returncode}: {tail[0][:200]}")
    return done.stdout.decode("utf-8", "replace")


def resolve_ruby(ruby):
    """The ruby binary behind a shim (rbenv, mise), resolved in this environment; None without ruby."""
    candidate = ruby or shutil.which("ruby")
    if not candidate:
        return None
    try:
        done = subprocess.run([candidate, "-e", "print RbConfig.ruby"], capture_output=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return None
    path = done.stdout.decode().strip()
    return path if done.returncode == 0 and os.path.isabs(path) else None


def smoke(release, site_dir, ruby, timeout):
    """Plan 5.1 step 3.4 on a read-only release; nothing is written into it. Without ruby, no ruby -c."""
    skill = os.path.join(release, "skills", "chief-of-staff")
    scripts = os.path.join(skill, "scripts")
    if not os.path.isdir(scripts):
        return
    for directory, _, files in os.walk(release):
        for name in sorted(files):
            if name.endswith(".py"):
                path = os.path.join(directory, name)
                try:
                    with open(path, "rb") as source:
                        compile(source.read(), path, "exec")
                except (SyntaxError, ValueError) as error:
                    raise Refused(f"smoke test: {os.path.relpath(path, release)} does not compile: {error}")
    # Resolve symlinks (macOS /var -> /private/var) so receipt paths match tasks.py's resolved COS_STATE_DIR.
    scratch = os.path.realpath(tempfile.mkdtemp(prefix="deskstack-smoke-"))
    try:
        home = os.path.join(scratch, "home")
        state_dir = os.path.join(home, ".local", "state", "chief-of-staff")
        evidence = os.path.join(state_dir, "controller-evidence")
        os.makedirs(evidence, mode=0o700)
        for directory in (home, os.path.join(home, ".local"), os.path.join(home, ".local", "state"), state_dir):
            os.chmod(directory, 0o700)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home, "COS_STATE_DIR": state_dir,
               "PYTHONDONTWRITEBYTECODE": "1", "LC_ALL": "C.UTF-8", "TMPDIR": scratch}
        if site_dir:
            env["DESKSTACK_SITE_DIR"] = site_dir
        ruby = resolve_ruby(ruby)
        if ruby:
            for name in ("board.rb", "ledger_store.rb"):
                run_step([ruby, "-c", os.path.join(scripts, name)], env, timeout, f"ruby -c {name}")
        python = [sys.executable, "-B"]
        run_step(python + [os.path.join(scripts, "tasks.py"), "--help"], env, timeout, "tasks.py --help")
        run_step(python + [os.path.join(scripts, "skill_triggers.py"), "--help"], env, timeout,
                 "skill_triggers.py --help")
        owner = "release-smoke:0"
        brief = os.path.join(evidence, "brief.md")
        with open(brief, "w") as handle:
            handle.write("deskstack release smoke test\n")
        with open(brief, "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()
        receipt = os.path.join(evidence, "owner-request.json")
        with open(receipt, "w") as handle:
            json.dump({"schema": "owner-request-v1", "controller_owner": owner, "action_id": "smoke-1",
                       "request_key": "release-smoke", "source_path": brief, "source_sha256": digest,
                       "source_kind": "controller-brief", "source_locator": "whole-file"}, handle)
        tasks = python + [os.path.join(scripts, "tasks.py")]
        created = run_step(tasks + [
            "new", "--owner", owner, "--topic", "release smoke", "--cwd", scratch, "--scope", "smoke",
            "--acceptance", "the release runs", "--quota-policy", "legacy", "--legacy-reason", "smoke test",
            "--owner-request-ref", receipt, "--action-id", "smoke-1", "--workspace-mode", "no_repository",
            "--linear-waiver", "smoke test"], env, timeout, "tasks.py new")
        try:
            task_id = json.loads(created)["task"]["id"]  # tasks.py new prints {"task": {"id": ...}, ...}
        except (ValueError, KeyError, TypeError):
            raise Refused("smoke test tasks.py new printed no task id")
        if not isinstance(task_id, str) or not task_id:
            raise Refused("smoke test tasks.py new printed no task id")
        shown = run_step(tasks + ["show", task_id, "--owner", owner], env, timeout, "tasks.py show")
        listed = run_step(tasks + ["list", "--owner", owner], env, timeout, "tasks.py list")
        if task_id not in shown or task_id not in listed:
            raise Refused("smoke test: show or list does not name the new task")
        cli = os.path.join(release, "bin", "deskstack")
        if os.path.isfile(cli):
            cli_env = {**env, "DESKSTACK_HOME": os.path.join(home, ".local", "state", "deskstack")}
            run_step(python + [cli, "--help"], cli_env, timeout, "bin/deskstack --help")
            run_step(python + [cli, "contracts", "check"], cli_env, timeout, "bin/deskstack contracts check")
    finally:
        remove_tree(scratch)


def post_check(release, ledger_root, timeout):
    """The new code freezes the live ledger, imports the copy and runs C1-C10 on it. Reads only."""
    scripts = os.path.join(release, "skills", "chief-of-staff", "scripts")
    if not os.path.isdir(ledger_root) or not os.path.isfile(os.path.join(scripts, "ledger_conservation.py")):
        return "skipped"
    scratch = os.path.realpath(tempfile.mkdtemp(prefix="deskstack-check-"))
    try:
        home = os.path.join(scratch, "home")
        os.mkdir(home, 0o700)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home, "PYTHONDONTWRITEBYTECODE": "1",
               "LC_ALL": "C.UTF-8", "TMPDIR": scratch}
        frozen, work = os.path.join(scratch, "frozen"), os.path.join(scratch, "work")
        store, blobs = "sqlite:" + os.path.join(scratch, "ledger.sqlite3"), os.path.join(scratch, "blobs")
        python = [sys.executable, "-B"]
        run_step(python + [os.path.join(scripts, "ledger_conservation.py"), "--freeze", ledger_root,
                           "--to", "files:" + frozen], env, timeout, "conservation freeze")
        run_step(python + [os.path.join(scripts, "ledger_import.py"), "--from", frozen, "--to", store,
                           "--blobs", blobs], env, timeout, "conservation import")
        run_step(python + [os.path.join(scripts, "ledger_conservation.py"), "--frozen", frozen, "--store", store,
                           "--blobs", blobs, "--work", work], env, timeout, "conservation C1-C10")
        return "passed"
    finally:
        remove_tree(scratch)


def switch(state, sha):
    temporary = state.current + ".tmp"
    if os.path.lexists(temporary):
        os.unlink(temporary)
    os.symlink(os.path.join("releases", sha), temporary)
    os.replace(temporary, state.current)


def set_aside(dest, today):
    """Rename a real directory or file at dest to <dest>.setup-<date>[-n]; an empty directory goes."""
    if os.path.isdir(dest) and not os.path.islink(dest) and not os.listdir(dest):
        os.rmdir(dest)
        return None
    candidate, number = f"{dest}.setup-{today}", 1
    while os.path.lexists(candidate):
        number += 1
        candidate = f"{dest}.setup-{today}-{number}"
    os.rename(dest, candidate)
    return candidate


def link(state, links, today, notes, optional_links=()):
    pairs = [(dest_rel, target_rel, True) for dest_rel, target_rel in links]
    pairs += [(dest_rel, target_rel, False) for dest_rel, target_rel in optional_links]
    for dest_rel, target_rel, required in pairs:
        dest = os.path.join(state.home, dest_rel)
        target = os.path.join(state.current, target_rel)
        if not os.path.exists(target):
            if required:
                raise Refused(f"the release has no {target_rel}; {dest_rel} is left as it is")
            continue
        if os.path.islink(dest):
            if os.readlink(dest) == target:
                continue
        elif os.path.lexists(dest):
            moved = set_aside(dest, today)
            notes.append(f"{dest_rel} set aside as {os.path.basename(moved)}" if moved else
                         f"{dest_rel} was an empty directory and is gone")
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        temporary = dest + ".deskstack-tmp"
        if os.path.lexists(temporary):
            os.unlink(temporary)
        os.symlink(target, temporary)
        os.replace(temporary, dest)


def read_files(top):
    """relative path -> bytes of every file under top. A link or a special file refuses."""
    files = {}
    for directory, directories, names in os.walk(top):
        for name in directories + names:
            path = os.path.join(directory, name)
            if os.path.islink(path) or not (os.path.isdir(path) or os.path.isfile(path)):
                raise Refused(f"{path} is not a regular file or directory")
        for name in names:
            path = os.path.join(directory, name)
            with open(path, "rb") as handle:
                files[os.path.relpath(path, top)] = handle.read()
    return files


def pstack_documents(source):
    """(version, retired versions, path -> bytes to place) of a vendored tree that matches its VENDOR.md."""
    tree = read_files(source)
    vendor = tree.get("VENDOR.md", b"").decode("utf-8", "replace")
    commits = re.findall(r"^Commit: ([0-9a-f]{40})$", vendor, re.MULTILINE)
    revisions = re.findall(r"^Adapter revision: (r[0-9]+)$", vendor, re.MULTILINE)
    if len(commits) != 1 or len(revisions) != 1:
        raise Refused("VENDOR.md does not name one Commit and one Adapter revision")
    version = f"{commits[0][:12]}-{revisions[0]}"
    retired, blobs = [], {}
    for line in vendor.split("\n"):
        if line.startswith("Retired:"):
            name = line[len("Retired: "):]
            if not PSTACK_VERSION.match(name) or name == version:
                raise Refused(f"VENDOR.md cannot retire {name!r}")
            retired.append(name)
        elif line.startswith("100644 blob "):
            blob = PSTACK_BLOB.match(line)
            if not blob:
                raise Refused(f"VENDOR.md has a malformed blob line: {line!r}")
            blobs[blob.group(3)] = (blob.group(1), int(blob.group(2)))
    upstream = {path[len("upstream/"):]: data for path, data in tree.items() if path.startswith("upstream/")}
    found = {path: (hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest(), len(data))
             for path, data in upstream.items()}
    if not blobs or found != blobs:
        wrong = sorted(path for path in found.keys() | blobs.keys() if found.get(path) != blobs.get(path))
        raise Refused(f"the files of {version} differ from VENDOR.md: {wrong[:5]}")
    adapter = {path: data for path, data in tree.items() if path.startswith("cos/")}
    if not {"cos/CONTROLLER.md", "cos/WORKER.md"} <= adapter.keys():
        raise Refused(f"{version} lacks cos/CONTROLLER.md or cos/WORKER.md")
    return version, retired, {**upstream, **adapter}


def place_pstack(home, source):
    """Copy the documents to ~/.agents/pstack/<version>, then name the version in CURRENT.

    Each path appears by rename, so a reader never sees half a version and a crash leaves CURRENT on a
    complete one. A version already there with other content refuses before anything changes.
    """
    version, retired, documents = pstack_documents(source)
    root = os.path.join(home, ".agents", "pstack")
    target, current = os.path.join(root, version), os.path.join(root, "CURRENT")
    os.makedirs(root, exist_ok=True)
    if os.path.lexists(target):
        if os.path.islink(target) or not os.path.isdir(target) or read_files(target) != documents:
            raise Refused(f"{target} exists with other content; it and CURRENT stay. To recover, move that "
                          "directory out of ~/.agents/pstack and converge again")
    else:
        staging = target + ".tmp"
        remove_tree(staging)
        for path, data in documents.items():
            copy = os.path.join(staging, path)
            os.makedirs(os.path.dirname(copy), exist_ok=True)
            write_synced(copy, data)
        if read_files(staging) != documents:
            raise Refused(f"the copy of {version} differs from the release")
        os.rename(staging, target)
    try:
        with open(current, "rb") as handle:
            serving = handle.read()
    except FileNotFoundError:
        serving = None
    if serving != f"{version}\n".encode():
        remove_tree(current + ".tmp")
        write_synced(current + ".tmp", f"{version}\n".encode())
        os.replace(current + ".tmp", current)
    for name in os.listdir(root):
        if name in retired or (name.endswith(".tmp") and PSTACK_VERSION.match(name[:-len(".tmp")])):
            remove_tree(os.path.join(root, name))
    return version


def complete_release(state, sha, pstack):
    """Whether the release of sha holds pstack. Files that its commit lists and it lacks are added first.

    The release may be live, so its other files are never touched: the tree is built beside it and appears
    in it by one rename. A run that died around the rename leaves directories writable; they are closed here.
    """
    release = state.release(sha)
    source = os.path.join(release, pstack)
    if not os.path.isdir(source):
        paths = pstack_paths(state, sha, pstack)
        if not paths:
            return False
        staging = build(state, sha, paths)
        built = os.path.join(staging, pstack)
        os.chmod(release, 0o755)
        os.makedirs(os.path.dirname(source), exist_ok=True)
        for directory in (os.path.dirname(source), os.path.dirname(built), built):
            os.chmod(directory, 0o755)  # a rename to another parent writes to both parents and the directory
        os.rename(built, source)
        remove_tree(staging)
    for directory in (source, os.path.dirname(source), release):
        if os.stat(directory).st_mode & 0o222:
            os.chmod(directory, 0o555)
    return True


def serve_pstack(state, sha, pstack, status):
    """Place the pstack of the current release. A refusal keeps the placed version and warns."""
    problems = []
    try:
        if complete_release(state, sha, pstack):
            status["pstack"] = place_pstack(state.home, os.path.join(state.release(sha), pstack))
        else:
            status["pstack"] = f"commit {sha[:12]} has none; the placed version stays"
    except (Refused, OSError) as error:
        status["pstack"] = "refused"
        problems.append(f"pstack: {error}")
    current = os.path.join(state.home, ".agents", "pstack", "CURRENT")
    if not os.path.isfile(current):
        problems.append(f"{current} is missing, so workers on this host have no pstack")
    if problems:
        status["reason"] = "; ".join(([status["reason"]] if status.get("reason") else []) + problems)
        if status["outcome"] not in KEPT:
            status["outcome"] = "kept"


def prune(state, keep, protect):
    if not os.path.isdir(state.releases):
        return []
    history = state.history()
    releases = [name for name in os.listdir(state.releases) if SHA.match(name)]
    releases.sort(key=lambda sha: (history.get(sha, ""), os.lstat(state.release(sha)).st_mtime), reverse=True)
    kept = set(releases[:keep]) | {sha for sha in protect if sha}
    removed = []
    for name in os.listdir(state.releases):
        if name.endswith(".tmp") or (SHA.match(name) and name not in kept):
            remove_tree(os.path.join(state.releases, name))
            removed.append(name)
    return sorted(removed)


def write_hold(path, sha):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    temporary = path + ".tmp"
    with open(temporary, "w") as handle:
        handle.write(sha + "\n")
    os.replace(temporary, path)


def deploy(args, state, status):
    previous = state.current_sha()
    status["previous"] = previous
    hold = read_hold(args.hold_file, args.node_hold)
    if hold:
        target, source = hold
        status.update(target=target, held_by=source)
        if not os.path.isdir(state.release(target)):
            fetch(state, args.repo_url, args.fetch_timeout)
            git(state, "cat-file", "-e", f"{target}^{{commit}}")
            prepare(state, target, args)
        if target != previous:
            switch(state, target)
            state.append_log({"at": utc_now(), "sha": target, "previous": previous, "event": "hold"})
        return "held"
    target = fetch(state, args.repo_url, args.fetch_timeout)
    status["target"] = target
    if target == previous:
        return "unchanged"
    if previous:
        try:
            git(state, "merge-base", "--is-ancestor", previous, target)
        except Refused:
            raise Refused(f"main {target[:12]} does not descend from the current release {previous[:12]}")
    check_runs(args.checks_url, target, args.require, args.api_timeout)
    if not os.path.isdir(state.release(target)):
        prepare(state, target, args)
    switch(state, target)
    state.append_log({"at": utc_now(), "sha": target, "previous": previous, "event": "deploy"})
    try:
        status["post_check"] = post_check(state.release(target), args.ledger_root, args.check_timeout)
    except Refused as error:
        status["post_check"] = f"failed: {error}"
        if previous:
            switch(state, previous)
            write_hold(args.hold_file, previous)
            state.append_log({"at": utc_now(), "sha": previous, "previous": target, "event": "rollback",
                              "reason": str(error)})
            status["reason"] = f"post-switch check failed on {target[:12]}; back on {previous[:12]}, held: {error}"
            return "rolled_back"
        os.unlink(state.current)
        state.append_log({"at": utc_now(), "sha": None, "previous": target, "event": "rollback",
                          "reason": str(error)})
        status["reason"] = f"post-switch check failed on {target[:12]}; no release is current: {error}"
        return "refused"
    return "deployed"


def run_deploy(args):
    state = State(args.home, args.state)
    os.makedirs(state.releases, exist_ok=True)
    status = {"at": utc_now(), "command": "deploy"}
    with open(os.path.join(state.root, ".lock"), "w") as lock:
        deadline = time.monotonic() + args.lock_timeout
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() > deadline:
                    status.update(outcome="kept", reason="another deskstack-release run holds the lock")
                    return finish(state, status)
                time.sleep(1)
        notes = []
        try:
            status["outcome"] = deploy(args, state, status)
        except Refused as error:
            status.update(outcome="kept", reason=str(error))
        except Exception as error:  # a bug in this program keeps the current release too
            traceback.print_exc()
            status.update(outcome="kept", reason=f"internal error: {type(error).__name__}: {error}")
        for name in os.listdir(state.releases):
            if name.endswith(".tmp"):
                remove_tree(os.path.join(state.releases, name))
        current = state.current_sha()
        status["current"] = current
        if current:
            try:
                link(state, args.link, datetime.date.today().strftime("%Y%m%d"), notes, args.optional_link)
            except Refused as error:
                status.update(outcome="kept", reason=str(error))
            if args.pstack:
                serve_pstack(state, current, args.pstack, status)
            held = read_hold_quietly(args.hold_file, args.node_hold)
            status["pruned"] = prune(state, args.keep, {current, held})
        status["notes"] = notes
        return finish(state, status)


def read_hold_quietly(path, node_hold):
    try:
        hold = read_hold(path, node_hold)
    except Refused:
        return None
    return hold[0] if hold else None


def run_restore(args):
    state = State(args.home, args.state)
    restored = []
    for dest_rel, _ in list(args.link) + list(args.optional_link):
        dest = os.path.join(state.home, dest_rel)
        if os.path.islink(dest) and os.readlink(dest).startswith(state.root + os.sep):
            os.unlink(dest)
        if os.path.lexists(dest):
            continue
        parent, base = os.path.split(dest)
        copies = []
        if os.path.isdir(parent):
            for name in os.listdir(parent):
                match = SETUP_COPY.search(name)
                if name.startswith(base + ".setup-") and match and name == base + match.group(0):
                    copies.append((match.group(1), int(match.group(2) or 1), name))
        if copies:
            newest = max(copies)[2]
            os.rename(os.path.join(parent, newest), dest)
            restored.append(f"{dest_rel} <- {newest}")
        else:
            warn(f"no {base}.setup-* copy to restore; {dest_rel} stays absent")
    status = {"at": utc_now(), "command": "restore", "outcome": "restored", "restored": restored}
    if os.path.isdir(state.root):
        return finish(state, status)
    print(json.dumps(status, sort_keys=True))
    return 0


def finish(state, status):
    if status.get("outcome") in KEPT:
        warn(f"{status['outcome']}: {status.get('reason')}")
    temporary = state.status + ".tmp"
    with open(temporary, "w") as handle:
        json.dump(status, handle, sort_keys=True)
        handle.write("\n")
    os.replace(temporary, state.status)
    print(json.dumps(status, sort_keys=True))
    return 0


def link_pair(text):
    dest, sep, target = text.partition("=")
    for part in (dest, target):
        if not sep or not RELPATH.match(part) or any(p in (".", "..") for p in part.split("/")):
            raise argparse.ArgumentTypeError(f"--link wants <home-relative dest>=<release-relative target>: {text}")
    return dest, target


def main(argv=None):
    cli = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = cli.add_subparsers(dest="command", required=True)
    for name in ("deploy", "restore", "status"):
        command = sub.add_parser(name)
        command.add_argument("--home", required=True)
        command.add_argument("--state", required=True)
        if name == "status":
            continue
        command.add_argument("--link", type=link_pair, action="append", required=True)
        command.add_argument("--optional-link", type=link_pair, action="append", default=[])
        if name == "restore":
            continue
        command.add_argument("--repo-url", required=True)
        command.add_argument("--checks-url", required=True, help="a URL template with {sha}")
        command.add_argument("--require", action="append", required=True, help="a required check run name")
        command.add_argument("--deploy-list", action="append", required=True)
        command.add_argument("--optional-deploy-list", action="append", default=[])
        command.add_argument("--pstack", default="",
                             help="the pstack directory of the tree; its DEPLOY list is optional")
        command.add_argument("--hold-file", required=True)
        command.add_argument("--node-hold", default="")
        command.add_argument("--ledger-root", required=True)
        command.add_argument("--site-dir", default="")
        command.add_argument("--ruby", default="")
        command.add_argument("--keep", type=int, default=5)
        command.add_argument("--fetch-timeout", type=float, default=120)
        command.add_argument("--api-timeout", type=float, default=20)
        command.add_argument("--step-timeout", type=float, default=120)
        command.add_argument("--check-timeout", type=float, default=900)
        command.add_argument("--lock-timeout", type=float, default=600)
    args = cli.parse_args(argv)
    os.umask(0o022)
    if args.command == "status":
        try:
            with open(os.path.join(args.state, "status.json")) as handle:
                print(handle.read().strip())
        except OSError:
            print("{}")
        return 0
    if args.command == "restore":
        return run_restore(args)
    if args.keep < 1:
        cli.error("--keep must be at least 1")
    return run_deploy(args)


if __name__ == "__main__":
    sys.exit(main())
PY

directory "#{deskstack_home}/.local" do
  owner node[:setup][:user]
  group node[:setup][:group]
end

directory "#{deskstack_home}/.local/share" do
  owner node[:setup][:user]
  group node[:setup][:group]
end

[deskstack_state, "#{deskstack_state}/bin"].each do |dir|
  directory dir do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
  end
end

file deskstack_program do
  content deskstack_program_text
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
end

# Homebrew's python3 first on a Mac (the skill needs 3.10+; /usr/bin/python3 there is 3.9).
deskstack_python = 'py=$(command -v /opt/homebrew/bin/python3 || command -v python3) && exec "$py"'
deskstack_link_args = (
  deskstack_links.map { |dest, target| "--link #{dest}=#{target}" } +
  deskstack_optional_links.map { |dest, target| "--optional-link #{dest}=#{target}" }
).join(" ")

if deskstack_settings[:secretary]
  directory "#{deskstack_home}/.local/bin" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
  end

  file "#{deskstack_home}/.local/bin/deskstack" do
    content <<~'SH'
      #!/bin/sh
      set -eu
      target="$HOME/.local/share/deskstack/current/bin/deskstack"
      if [ ! -f "$target" ]; then
        echo "deskstack: no deployed release with bin/deskstack at $target" >&2
        exit 1
      fi
      py=$(command -v /opt/homebrew/bin/python3 || command -v python3)
      exec "$py" -B "$target" "$@"
    SH
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
  end
end

if deskstack_settings[:release] == false
  execute "deskstack release: restore the setup copies (revert branch)" do
    command "#{deskstack_python} #{deskstack_program} restore --home #{deskstack_home} " \
            "--state #{deskstack_state} #{deskstack_link_args}"
    user node[:setup][:user]
  end
else
  deskstack_ruby = node[:rbenv] && node[:rbenv][:root] ? "#{node[:rbenv][:root]}/shims/ruby" : ""
  deskstack_args = [
    "deploy", "--home", deskstack_home, "--state", deskstack_state,
    "--repo-url", "https://github.com/shin1ohno/deskstack",
    "--checks-url", "https://api.github.com/repos/shin1ohno/deskstack/commits/{sha}/check-runs?per_page=100",
    # Workflow ci runs job check; workflow cos runs the three jobs below.
    "--require", "check", "--require", "cos-ledger-tests", "--require", "cos-ledger-conformance",
    "--require", "cos-placement-mutations",
    "--hold-file", "#{deskstack_home}/.config/deskstack/hold",
    "--node-hold", deskstack_settings[:hold].to_s,
    "--ledger-root", "#{deskstack_home}/.local/state/chief-of-staff",
    "--site-dir", "#{deskstack_home}/.config/deskstack",
    "--ruby", deskstack_ruby,
    "--pstack", "vendor/pstack",
  ] + deskstack_deploy_lists.flat_map { |list| ["--deploy-list", list] } \
    + deskstack_optional_deploy_lists.flat_map { |list| ["--optional-deploy-list", list] }
  execute "deskstack release" do
    command "#{deskstack_python} #{deskstack_program} #{deskstack_args.map { |arg| arg.empty? ? "''" : arg.shellescape }.join(' ')} " \
            "#{deskstack_link_args}"
    user node[:setup][:user]
  end
end

# A refusal exits 0 (the converge goes on), so the outcome is read back here and logged as a warning.
local_ruby_block "deskstack release: warn when the current release was kept" do
  block do
    status_path = "#{deskstack_state}/status.json"
    status = begin
      JSON.parse(File.read(status_path))
    rescue StandardError
      { "outcome" => "kept", "reason" => "#{status_path} is missing or unreadable" }
    end
    if %w[kept rolled_back refused].include?(status["outcome"])
      MItamae.logger.warn("deskstack release #{status["outcome"]}: #{status["reason"]}")
    end
  end
end
