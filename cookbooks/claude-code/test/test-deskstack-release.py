#!/usr/bin/env python3
"""Tests of the release program in cookbooks/claude-code/deskstack-release.rb (plan-v2 section 5.1).

Each case builds a fixture deskstack repository (a bare repository fetched over file://), check-run
documents (file://) and a temporary HOME, runs the program exactly as the recipe writes it, and reads the
outcome back from the file system: where `current` points, what the links resolve to, deployed.jsonl and
the hold file. Nothing reaches the network or the real HOME.

The four negative controls of the S3 step (a sha that does not descend from current, a required check
that is not a success, a DEPLOY list the tree does not satisfy, a failing smoke test) must leave `current`
alone. MutantTest removes each guard from the program text and requires the same control to deploy, so
every guard is shown to be the thing that stops it.

PstackTest covers the pstack documents that the program copies from the current release into
~/.agents/pstack/<version>/. A crash there is a real process exit at the rename that would publish a path
(CRASH), so what a reader finds after it is what the file system holds.

Run: python3 cookbooks/claude-code/test/test-deskstack-release.py
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

RECIPE = Path(__file__).resolve().parents[1] / "deskstack-release.rb"
OPENING = "deskstack_program_text = <<'PY'\n"
REQUIRED = ("check", "cos-ledger-tests")
COS = "skills/chief-of-staff"
LINK = (".agents/skills/chief-of-staff", COS)


def program_text():
    """The program exactly as the recipe's file resource writes it (a non-squiggly heredoc)."""
    text = RECIPE.read_text()
    start = text.index(OPENING) + len(OPENING)
    return text[start:text.index("\nPY\n", start) + 1]


# The fixture skill: stand-ins for the scripts the smoke test and the post-switch check run.
TASKS = '''import json, os, pathlib, sys
state = os.environ["COS_STATE_DIR"]
record = os.path.join(state, "smoke-task.json")
args = sys.argv[1:]
if args == ["--help"]:
    print("usage: tasks.py"); sys.exit(0)
if args[0] == "new":
    receipt = pathlib.Path(args[args.index("--owner-request-ref") + 1])
    if not receipt.is_absolute() or not receipt.is_relative_to(pathlib.Path(state).resolve()):
        print(json.dumps({"error": "owner-request receipt must be inside controller evidence root"}), file=sys.stderr)
        sys.exit(1)
    assert receipt.is_file()
    open(record, "w").write(json.dumps({"id": "0123456789abcdef", "owner": args[args.index("--owner") + 1]}))
    print(json.dumps({"task": {"id": "0123456789abcdef"}})); sys.exit(0)
task = json.load(open(record))
if args[0] == "show":
    print(json.dumps(task)); sys.exit(0)
if args[0] == "list":
    print(json.dumps({"tasks": [task]})); sys.exit(0)
sys.exit(9)
'''
TRIGGERS = 'import sys\nif sys.argv[1:] == ["--help"]:\n    print("usage")\n    sys.exit(0)\nsys.exit(9)\n'
# --freeze and the import exit 0; the C1-C10 run exits with the code the fixture commit carries.
CONSERVATION = 'import sys\nsys.exit(0 if "--freeze" in sys.argv else {code})\n'
IMPORT = "import sys\nsys.exit(0)\n"
SKILL_FILES = {
    f"{COS}/SKILL.md": "---\nname: chief-of-staff\n---\nfixture\n",
    f"{COS}/references/brief.md": "brief\n",
    f"{COS}/scripts/tasks.py": TASKS,
    f"{COS}/scripts/skill_triggers.py": TRIGGERS,
    f"{COS}/scripts/ledger_conservation.py": CONSERVATION.format(code=0),
    f"{COS}/scripts/ledger_import.py": IMPORT,
    f"{COS}/scripts/board.rb": "puts 1\n",
    f"{COS}/scripts/ledger_store.rb": "puts 2\n",
    f"{COS}/scripts/test_tasks.py": "repo-only test\n",
    "skills/retro/SKILL.md": "retro\n",
    "agents/session-retrospective.md": "agent\n",
    "skills/retro/DEPLOY": "skills/retro/SKILL.md\nagents/session-retrospective.md\n",
    "README.md": "fixture deskstack\n",
}
DEPLOYED = sorted(name for name in SKILL_FILES if name.startswith(COS) and "/test_" not in name)
SKILL_FILES[f"{COS}/DEPLOY"] = "# runtime files\n" + "".join(f"{name}\n" for name in DEPLOYED)

PSTACK = "vendor/pstack"
PSTACK_COMMIT = "0123456789abcdef0123456789abcdef01234567"
PSTACK_DOCS = {"LICENSE": "MIT\n", "skills/tdd/SKILL.md": "tdd\n", "skills/why/SKILL.md": "why\n"}
PSTACK_COS = {"cos/CONTROLLER.md": "controller\n", "cos/WORKER.md": "worker\n"}
PSTACK_PLACED = {**PSTACK_DOCS, **PSTACK_COS}


def pstack_version(revision):
    return f"0123456789ab-r{revision}"


def pstack_tree(revision, docs=PSTACK_DOCS, retired=()):
    """The repository files of one pstack version, in the layout and VENDOR.md format of deskstack's tree."""
    blobs = "".join("100644 blob {} {:7}\tpstack/{}\n".format(
        hashlib.sha1(b"blob %d\0" % len(body.encode()) + body.encode()).hexdigest(), len(body.encode()), path)
        for path, body in sorted(docs.items()))
    vendor = (f"# pstack: vendored copy\n\nCommit: {PSTACK_COMMIT}\nCommit date: 2026-12-05T00:36:25Z\n"
              f"Adapter revision: r{revision}\nVersion directory: {pstack_version(revision)}\n"
              + "".join(f"Retired: {version}\n" for version in retired) + f"\n```text\n{blobs}```\n")
    files = {f"{PSTACK}/VENDOR.md": vendor}
    files.update({f"{PSTACK}/{path}": body for path, body in PSTACK_COS.items()})
    files.update({f"{PSTACK}/upstream/{path}": body for path, body in docs.items()})
    files[f"{PSTACK}/DEPLOY"] = "".join(f"{name}\n" for name in sorted(files))
    return files


# Runs the program and ends the process, as a crash would, at the rename that would publish the path argv[1].
CRASH = '''import os, runpy, sys
at, program = sys.argv[1:3]
def crashing(real):
    def rename(source, dest, **options):
        if os.fspath(dest) == at:
            os._exit(70)
        return real(source, dest, **options)
    return rename
os.rename, os.replace = crashing(os.rename), crashing(os.replace)
sys.argv = sys.argv[2:]
runpy.run_path(program, run_name="__main__")
'''


def git(cwd, *args):
    env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="fixture",
               GIT_AUTHOR_EMAIL="fixture@sample.example", GIT_COMMITTER_NAME="fixture",
               GIT_COMMITTER_EMAIL="fixture@sample.example")
    return subprocess.run(["git", "-C", str(cwd), *args], env=env, check=True, capture_output=True,
                          text=True).stdout.strip()


class Fixture:
    def __init__(self, base, program):
        self.base = base
        self.program = program
        self.home = base / "home"
        self.state = self.home / ".local/share/deskstack"
        self.hold = self.home / ".config/deskstack/hold"
        self.ledger = self.home / ".local/state/chief-of-staff"
        self.pstack = self.home / ".agents/pstack"
        self.places_pstack = False
        self.checks = base / "checks"
        self.checks.mkdir()
        self.origin = base / "origin.git"
        self.work = base / "work"
        git(base, "init", "--quiet", "--bare", str(self.origin))
        git(base, "init", "--quiet", "-b", "main", str(self.work))
        self.files = dict(SKILL_FILES)
        self.requests = []

    def commit(self, changes=None, message="change", parent=None, checks="success"):
        """Commit the fixture tree with changes on parent (default: main), push it as main, record checks."""
        if parent:
            git(self.work, "checkout", "--quiet", "--detach", parent)
        files = dict(self.files)
        files.update(changes or {})
        for name in git(self.work, "ls-files").splitlines():
            if name not in files or files[name] is None:
                git(self.work, "rm", "--quiet", "--cached", name)
                (self.work / name).unlink()
        for name, body in files.items():
            if body is None:
                continue
            path = self.work / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body)
        git(self.work, "add", "--all")
        git(self.work, "commit", "--quiet", "--allow-empty", "-m", message)
        sha = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "--quiet", "--force", str(self.origin), "HEAD:refs/heads/main")
        if checks is not None:
            self.set_checks(sha, checks)
        return sha

    def set_checks(self, sha, conclusions="success"):
        if isinstance(conclusions, str):
            conclusions = {name: conclusions for name in REQUIRED}
        runs = []
        for number, (name, conclusion) in enumerate(conclusions.items(), 1):
            status = "in_progress" if conclusion is None else "completed"
            runs.append({"id": number, "name": name, "status": status, "conclusion": conclusion,
                         "app": {"slug": "github-actions"}})
        (self.checks / f"{sha}.json").write_text(json.dumps({"total_count": len(runs), "check_runs": runs}))

    def run(self, *extra, command="deploy", program=None, links=(LINK,), lists=(f"{COS}/DEPLOY",),
            ledger=True, repo_url=None, crash_at=None, env_overrides=None):
        if ledger:
            self.ledger.mkdir(parents=True, exist_ok=True)
        args = [command, "--home", str(self.home), "--state", str(self.state)]
        for dest, target in links:
            args += ["--link", f"{dest}={target}"]
        if command == "deploy":
            args += ["--repo-url", repo_url or f"file://{self.origin}",
                     "--checks-url", f"file://{self.checks}/{{sha}}.json",
                     "--hold-file", str(self.hold), "--ledger-root", str(self.ledger),
                     "--ruby", shutil.which("ruby") or ""]
            for name in REQUIRED:
                args += ["--require", name]
            for listing in lists:
                args += ["--deploy-list", listing]
            if self.places_pstack:
                args += ["--pstack", PSTACK]
        args += list(extra)
        path = self.base / "deskstack-release"
        path.write_text(program or self.program)
        argv = [str(path), *args]
        if crash_at:
            crash = self.base / "crash.py"
            crash.write_text(CRASH)
            argv = [str(crash), str(crash_at), *argv]
        env = dict(os.environ, HOME=str(self.home))
        if env_overrides:
            env.update(env_overrides)
        done = subprocess.run([sys.executable, *argv], capture_output=True, text=True,
                              env=env, timeout=300)
        if crash_at:
            if done.returncode != 70:
                raise AssertionError(f"no crash at {crash_at}: exit {done.returncode}: {done.stderr}")
            return None
        if done.returncode != 0:
            raise AssertionError(f"exit {done.returncode}: {done.stderr}")
        return json.loads(done.stdout.strip().splitlines()[-1])

    def current(self):
        try:
            return os.path.basename(os.readlink(self.state / "current"))
        except OSError:
            return None

    def log(self):
        path = self.state / "deployed.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def skill(self):
        return self.home / LINK[0]

    def pstack_current(self):
        """What a reader of ~/.agents/pstack/CURRENT gets, or None without the file."""
        path = self.pstack / "CURRENT"
        return path.read_text() if path.exists() else None

    def pstack_files(self, revision):
        top = self.pstack / pstack_version(revision)
        return {str(p.relative_to(top)): p.read_text() for p in top.rglob("*") if p.is_file()}


class Case(unittest.TestCase):
    PROGRAM = program_text()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="deskstack-release-test-")
        self.addCleanup(tmp.cleanup)
        self.addCleanup(self.make_writable, Path(tmp.name))
        base = Path(tmp.name)
        (base / "home").mkdir(mode=0o700)
        self.f = Fixture(base, self.PROGRAM)

    @staticmethod
    def make_writable(top):
        for directory, _, _ in os.walk(top):
            if not os.path.islink(directory):
                os.chmod(directory, 0o755)

    def deployed_a(self):
        sha = self.f.commit(message="A")
        status = self.f.run()
        self.assertEqual(status["outcome"], "deployed", status)
        return sha

    def assert_kept(self, status, current, reason):
        self.assertEqual(status["outcome"], "kept", status)
        self.assertIn(reason, status["reason"])
        self.assertEqual(self.f.current(), current)
        self.assertEqual(os.path.realpath(self.f.skill()), os.path.realpath(self.f.state / "releases" / current / COS))


class DeployTest(Case):
    def test_first_deploy_builds_a_read_only_release_of_exactly_the_deploy_list(self):
        sha = self.deployed_a()
        self.assertEqual(self.f.current(), sha)
        release = self.f.state / "releases" / sha
        files = sorted(str(p.relative_to(release)) for p in release.rglob("*") if p.is_file())
        self.assertEqual(files, DEPLOYED)
        for name in DEPLOYED:
            self.assertEqual((release / name).read_text(), SKILL_FILES[name])
            self.assertEqual((release / name).stat().st_mode & 0o777, 0o444)
        for directory in [release, *(p for p in release.rglob("*") if p.is_dir())]:
            self.assertEqual(directory.stat().st_mode & 0o777, 0o555)
        self.assertEqual(os.readlink(self.f.skill()), str(self.f.state / "current" / COS))
        self.assertEqual([(r["sha"], r["previous"], r["event"]) for r in self.f.log()], [(sha, None, "deploy")])
        self.assertEqual(json.loads((self.f.state / "status.json").read_text())["outcome"], "deployed")

    def test_a_descendant_with_green_checks_replaces_current_and_the_link_follows(self):
        a = self.deployed_a()
        b = self.f.commit({f"{COS}/SKILL.md": "B\n"}, "B")
        status = self.f.run()
        self.assertEqual((status["outcome"], self.f.current()), ("deployed", b))
        self.assertEqual((self.f.skill() / "SKILL.md").read_text(), "B\n")
        self.assertEqual([(r["sha"], r["previous"]) for r in self.f.log()], [(a, None), (b, a)])

    def test_an_unchanged_main_reads_no_check_runs(self):
        a = self.deployed_a()
        (self.f.checks / f"{a}.json").unlink()
        status = self.f.run()
        self.assertEqual((status["outcome"], self.f.current()), ("unchanged", a))

    def test_the_first_converge_sets_the_setup_copy_aside_once(self):
        copy = self.f.skill()
        (copy / "scripts").mkdir(parents=True)
        (copy / "scripts" / "tasks.py").write_text("setup copy\n")
        self.deployed_a()
        aside = list(self.f.home.glob(".agents/skills/chief-of-staff.setup-*"))
        self.assertEqual(len(aside), 1)
        self.assertRegex(aside[0].name, r"\Achief-of-staff\.setup-[0-9]{8}\Z")
        self.assertEqual((aside[0] / "scripts" / "tasks.py").read_text(), "setup copy\n")
        self.assertTrue(self.f.skill().is_symlink())
        self.f.run()
        self.assertEqual(len(list(self.f.home.glob(".agents/skills/chief-of-staff.setup-*"))), 1)

    def test_an_empty_directory_in_the_way_is_removed_not_set_aside(self):
        self.f.skill().mkdir(parents=True)
        self.deployed_a()
        self.assertEqual(list(self.f.home.glob(".agents/skills/chief-of-staff.setup-*")), [])

    def test_retro_and_agent_links_serve_the_release(self):
        agent = self.f.home / ".claude/agents/session-retrospective.md"
        agent.parent.mkdir(parents=True)
        agent.write_text("setup agent\n")
        sha = self.f.commit(message="A")
        links = (LINK, (".claude/skills/retro", "skills/retro"),
                 (".claude/agents/session-retrospective.md", "agents/session-retrospective.md"))
        status = self.f.run(links=links, lists=(f"{COS}/DEPLOY", "skills/retro/DEPLOY"))
        self.assertEqual(status["outcome"], "deployed", status)
        self.assertEqual((self.f.home / ".claude/skills/retro/SKILL.md").read_text(), "retro\n")
        self.assertEqual(agent.read_text(), "agent\n")
        self.assertEqual(os.readlink(agent), str(self.f.state / "current/agents/session-retrospective.md"))
        aside = list(agent.parent.glob("session-retrospective.md.setup-*"))
        self.assertEqual([p.read_text() for p in aside], ["setup agent\n"])
        self.assertEqual(self.f.current(), sha)

    def test_five_releases_are_kept_plus_the_held_one(self):
        shas = [self.deployed_a()]
        for number in range(6):
            shas.append(self.f.commit({f"{COS}/SKILL.md": f"{number}\n"}, f"c{number}"))
            self.assertEqual(self.f.run()["outcome"], "deployed")
        releases = sorted(p.name for p in (self.f.state / "releases").iterdir())
        self.assertEqual(releases, sorted(shas[-5:]))
        self.f.hold.parent.mkdir(parents=True, exist_ok=True)
        self.f.hold.write_text(shas[2] + "\n")
        self.assertEqual(self.f.run()["outcome"], "held")
        self.assertEqual(self.f.current(), shas[2])
        newer = self.f.commit({f"{COS}/SKILL.md": "new\n"}, "new")
        self.f.hold.unlink()
        self.assertEqual(self.f.run()["outcome"], "deployed")
        self.assertEqual(self.f.current(), newer)
        releases = {p.name for p in (self.f.state / "releases").iterdir()}
        self.assertEqual(len(releases), 5)
        self.assertIn(newer, releases)

    def test_a_stale_staging_directory_is_removed(self):
        stale = self.f.state / "releases" / ("f" * 40 + ".tmp")
        stale.mkdir(parents=True)
        (stale / "half").write_text("x")
        self.deployed_a()
        self.assertFalse(stale.exists())

    def test_smoke_test_resolves_symlinked_tmpdir(self):
        real_tmp = self.f.base / "real-tmp"
        real_tmp.mkdir()
        link_tmp = self.f.base / "link-tmp"
        os.symlink(str(real_tmp), str(link_tmp))
        sha = self.f.commit(message="A")
        status = self.f.run(env_overrides={"TMPDIR": str(link_tmp)})
        self.assertEqual((status["outcome"], self.f.current()), ("deployed", sha), status)

    def test_optional_deploy_list_and_links_deploy_when_present_and_skip_when_absent(self):
        opt_args = (
            "--optional-deploy-list", "skills/secretary/DEPLOY",
            "--optional-link", ".agents/skills/secretary=skills/secretary",
        )
        # Commit without skills/secretary/DEPLOY still deploys and skips optional links.
        a = self.f.commit(message="without secretary")
        status_a = self.f.run(*opt_args)
        self.assertEqual((status_a["outcome"], self.f.current()), ("deployed", a), status_a)
        sec_link = self.f.home / ".agents/skills/secretary"
        self.assertFalse(sec_link.exists())
        # Commit with skills/secretary/DEPLOY extracts it, runs bin/deskstack smoke, and creates optional link.
        cli = 'import sys\nsys.exit(0 if sys.argv[1:] in (["--help"], ["contracts", "check"]) else 9)\n'
        sec_files = {
            "skills/secretary/SKILL.md": "---\nname: secretary\n---\nfixture\n",
            "bin/deskstack": cli,
            "skills/secretary/DEPLOY": "bin/deskstack\nskills/secretary/SKILL.md\n",
        }
        b = self.f.commit(sec_files, "with secretary")
        status_b = self.f.run(*opt_args)
        self.assertEqual((status_b["outcome"], self.f.current()), ("deployed", b), status_b)
        self.assertTrue(sec_link.is_symlink())
        self.assertEqual((sec_link / "SKILL.md").read_text(), sec_files["skills/secretary/SKILL.md"])
        # Restore removes the optional link as well.
        restored = self.f.run("--optional-link", ".agents/skills/secretary=skills/secretary", command="restore")
        self.assertEqual(restored["outcome"], "restored")
        self.assertFalse(sec_link.exists() or sec_link.is_symlink())

    def test_a_broken_deskstack_cli_is_refused_by_smoke_test(self):
        a = self.deployed_a()
        broken_files = {
            "bin/deskstack": "import sys\nsys.exit(2)\n",
            "skills/secretary/DEPLOY": "bin/deskstack\n",
        }
        self.f.commit(broken_files, "broken cli")
        self.assert_kept(self.f.run("--optional-deploy-list", "skills/secretary/DEPLOY"), a, "bin/deskstack --help")


class HoldTest(Case):
    def test_a_hold_file_switches_back_without_reading_check_runs(self):
        a = self.deployed_a()
        b = self.f.commit({f"{COS}/SKILL.md": "B\n"}, "B")
        self.f.run()
        (self.f.checks / f"{a}.json").unlink()
        self.f.hold.parent.mkdir(parents=True, exist_ok=True)
        self.f.hold.write_text(a + "\n")
        status = self.f.run()
        self.assertEqual((status["outcome"], status["held_by"], self.f.current()), ("held", "hold file", a))
        self.assertEqual(self.f.log()[-1]["event"], "hold")
        self.f.hold.unlink()
        self.assertEqual((self.f.run()["outcome"], self.f.current()), ("deployed", b))

    def test_the_node_attribute_holds_when_there_is_no_hold_file(self):
        a = self.deployed_a()
        self.f.commit({f"{COS}/SKILL.md": "B\n"}, "B")
        status = self.f.run("--node-hold", a)
        self.assertEqual((status["outcome"], status["held_by"], self.f.current()), ("held", "node attribute", a))

    def test_a_held_sha_never_deployed_here_is_built_and_smoke_tested(self):
        a = self.f.commit(message="A")
        self.f.commit({f"{COS}/SKILL.md": "B\n"}, "B")
        status = self.f.run("--node-hold", a)
        self.assertEqual((status["outcome"], self.f.current()), ("held", a))

    def test_a_malformed_hold_keeps_current(self):
        a = self.deployed_a()
        self.f.commit({f"{COS}/SKILL.md": "B\n"}, "B")
        self.f.hold.parent.mkdir(parents=True, exist_ok=True)
        self.f.hold.write_text("main\n")
        self.assert_kept(self.f.run(), a, "does not hold a 40-hex sha")


class NegativeControlTest(Case):
    """The S3 step's four negative controls: current stays, the link still serves it, nothing is logged."""

    def control_non_descendant(self):
        a = self.deployed_a()
        root = git(self.f.work, "rev-list", "--max-parents=0", "HEAD")
        git(self.f.work, "checkout", "--quiet", "--orphan", "rewritten")
        self.f.commit({f"{COS}/SKILL.md": "rewritten\n"}, "rewritten history")
        return a, root

    def control_check_not_success(self):
        a = self.deployed_a()
        self.f.commit({f"{COS}/SKILL.md": "B\n"}, "B", checks={"check": "success", "cos-ledger-tests": "failure"})
        return a

    def control_deploy_mismatch(self):
        a = self.deployed_a()
        listing = SKILL_FILES[f"{COS}/DEPLOY"] + f"{COS}/scripts/gone.py\n"
        self.f.commit({f"{COS}/DEPLOY": listing}, "B")
        return a

    def control_smoke_failure(self):
        a = self.deployed_a()
        broken = TASKS.replace('if args[0] == "new":', 'if args[0] == "new":\n    sys.exit(3)')
        self.f.commit({f"{COS}/scripts/tasks.py": broken}, "B")
        return a

    def test_a_sha_that_does_not_descend_from_current(self):
        a, _ = self.control_non_descendant()
        self.assert_kept(self.f.run(), a, "does not descend from the current release")
        self.assertEqual(len(self.f.log()), 1)

    def test_a_required_check_that_is_not_a_success(self):
        a = self.control_check_not_success()
        self.assert_kept(self.f.run(), a, "check cos-ledger-tests")
        for conclusions, reason in (({"check": "success"}, "has no run"),
                                    ({"check": "success", "cos-ledger-tests": None}, "in_progress")):
            b = self.f.commit({f"{COS}/SKILL.md": reason}, "C", checks=conclusions)
            self.assert_kept(self.f.run(), a, reason)
            self.f.set_checks(b, "success")
        self.assertEqual(len(self.f.log()), 1)

    def test_a_check_run_from_another_app_does_not_count(self):
        a = self.deployed_a()
        b = self.f.commit({f"{COS}/SKILL.md": "B\n"}, "B")
        document = json.loads((self.f.checks / f"{b}.json").read_text())
        document["check_runs"][1]["app"]["slug"] = "someone-else"
        (self.f.checks / f"{b}.json").write_text(json.dumps(document))
        self.assert_kept(self.f.run(), a, "check cos-ledger-tests has no run")

    def test_unreadable_check_runs_keep_current(self):
        a = self.deployed_a()
        self.f.commit({f"{COS}/SKILL.md": "B\n"}, "B", checks=None)
        self.assert_kept(self.f.run(), a, "unreadable")

    def test_a_deploy_list_the_tree_does_not_satisfy(self):
        a = self.control_deploy_mismatch()
        self.assert_kept(self.f.run(), a, "lacks")
        for listing, reason in (("../etc/passwd\n", "not a safe relative path"),
                                (f"{COS}/SKILL.md\n{COS}/SKILL.md\n", "twice"),
                                ("# nothing\n", "name no file")):
            self.f.commit({f"{COS}/DEPLOY": listing}, "C")
            self.assert_kept(self.f.run(), a, reason)
        self.f.commit({f"{COS}/DEPLOY": None}, "D")
        self.assert_kept(self.f.run(), a, "is missing")
        self.assertEqual(len(self.f.log()), 1)

    def test_a_listed_symlink_is_refused(self):
        a = self.deployed_a()
        os.symlink("SKILL.md", self.f.work / COS / "alias.md")
        listing = SKILL_FILES[f"{COS}/DEPLOY"] + f"{COS}/alias.md\n"
        self.f.commit({f"{COS}/DEPLOY": listing}, "B")
        self.assert_kept(self.f.run(), a, "is not a regular file")

    def test_a_failing_smoke_test(self):
        a = self.control_smoke_failure()
        self.assert_kept(self.f.run(), a, "smoke test tasks.py new exited 3")
        for name, body, reason in (("skill_triggers.py", "import sys\nsys.exit(1)\n", "skill_triggers.py --help"),
                                   ("ledger_import.py", "def broken(:\n", "does not compile")):
            self.f.commit({f"{COS}/scripts/{name}": body}, "C")
            self.assert_kept(self.f.run(), a, reason)
        self.assertEqual(len(self.f.log()), 1)
        self.assertEqual(sorted(p.name for p in (self.f.state / "releases").iterdir()), [a])

    def test_a_fetch_failure_keeps_current(self):
        a = self.deployed_a()
        self.assert_kept(self.f.run(repo_url=f"file://{self.f.base}/missing.git"), a, "git fetch exited")

    def test_a_fresh_host_without_any_release_gets_no_link(self):
        self.f.skill().mkdir(parents=True)
        (self.f.skill() / "SKILL.md").write_text("setup copy\n")
        self.f.commit(message="A", checks="failure")
        status = self.f.run()
        self.assertEqual((status["outcome"], self.f.current()), ("kept", None))
        self.assertFalse(self.f.skill().is_symlink())
        self.assertEqual((self.f.skill() / "SKILL.md").read_text(), "setup copy\n")


class PostSwitchCheckTest(Case):
    def test_a_failing_conservation_check_rolls_back_and_holds(self):
        a = self.deployed_a()
        b = self.f.commit({f"{COS}/scripts/ledger_conservation.py": CONSERVATION.format(code=1)}, "B")
        status = self.f.run()
        self.assertEqual((status["outcome"], self.f.current()), ("rolled_back", a))
        self.assertIn("conservation C1-C10 exited 1", status["reason"])
        self.assertEqual(self.f.hold.read_text(), a + "\n")
        self.assertEqual([(r["sha"], r["event"]) for r in self.f.log()], [(a, "deploy"), (b, "deploy"),
                                                                          (a, "rollback")])
        self.assertEqual(self.f.run()["outcome"], "held")
        self.assertEqual(self.f.current(), a)

    def test_without_a_previous_release_the_setup_copy_stays(self):
        self.f.skill().mkdir(parents=True)
        (self.f.skill() / "SKILL.md").write_text("setup copy\n")
        self.f.commit({f"{COS}/scripts/ledger_conservation.py": CONSERVATION.format(code=1)}, "A")
        status = self.f.run()
        self.assertEqual((status["outcome"], self.f.current()), ("refused", None))
        self.assertEqual((self.f.skill() / "SKILL.md").read_text(), "setup copy\n")
        self.assertFalse(self.f.hold.exists())

    def test_no_ledger_skips_the_check(self):
        self.f.commit({f"{COS}/scripts/ledger_conservation.py": CONSERVATION.format(code=1)}, "A")
        status = self.f.run(ledger=False)
        self.assertEqual((status["outcome"], status["post_check"]), ("deployed", "skipped"))


class PstackTest(Case):
    """~/.agents/pstack/<version>/ and CURRENT, which workers and skill_triggers.py read by path."""

    def setUp(self):
        super().setUp()
        self.f.places_pstack = True

    def deploy_without_pstack(self, revision):
        """A release of a commit with the tree, built as the program did before it knew pstack."""
        sha = self.f.commit(pstack_tree(revision), f"r{revision}")
        self.f.places_pstack = False
        self.assertEqual(self.f.run()["outcome"], "deployed")
        self.f.places_pstack = True
        release = self.f.state / "releases" / sha
        self.assertFalse((release / PSTACK).exists())
        return sha, release

    def assert_completed_in_place(self, release, inode):
        self.assertEqual(release.stat().st_ino, inode)
        self.assertEqual((release / PSTACK / "cos/WORKER.md").read_text(), PSTACK_COS["cos/WORKER.md"])
        for path in [release, *release.rglob("*")]:
            self.assertEqual(path.stat().st_mode & 0o777, 0o555 if path.is_dir() else 0o444, path)

    def deploy_pstack(self, revision, message, **tree):
        sha = self.f.commit(pstack_tree(revision, **tree), message)
        status = self.f.run()
        self.assertEqual((status["outcome"], self.f.current()), ("deployed", sha), status)
        return sha

    def assert_refused(self, status, reason):
        self.assertEqual(status["outcome"], "kept", status)
        self.assertIn(reason, status["reason"])

    def test_pstack_is_copied_and_current_is_written_last(self):
        self.f.commit(pstack_tree(6), "r6")
        self.f.run(crash_at=self.f.pstack / "CURRENT")
        self.assertEqual(self.f.pstack_files(6), PSTACK_PLACED)
        self.assertIsNone(self.f.pstack_current())
        self.assertEqual(self.f.run()["outcome"], "unchanged")
        self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")
        self.assertEqual(self.f.pstack_files(6), PSTACK_PLACED)
        self.assertEqual(sorted(p.name for p in self.f.pstack.iterdir()), [pstack_version(6), "CURRENT"])
        for path in [self.f.pstack, *self.f.pstack.rglob("*")]:
            self.assertEqual(path.stat().st_mode & 0o777, 0o755 if path.is_dir() else 0o644, path)

    def test_an_existing_version_with_other_bytes_is_refused_and_kept(self):
        self.deploy_pstack(6, "r6")
        edited = self.f.pstack / pstack_version(7) / "skills/tdd/SKILL.md"
        for name, body in {**PSTACK_PLACED, "skills/tdd/SKILL.md": "edited here\n"}.items():
            path = self.f.pstack / pstack_version(7) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body)
        self.f.commit(pstack_tree(7, retired=[pstack_version(6)]), "r7")
        self.assert_refused(self.f.run(), pstack_version(7))
        self.assertEqual(edited.read_text(), "edited here\n")
        self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")
        self.assertEqual(self.f.pstack_files(6), PSTACK_PLACED)
        (self.f.pstack / pstack_version(7)).rename(self.f.home / "moved-away")
        self.assertEqual(self.f.run()["outcome"], "unchanged")
        self.assertEqual(self.f.pstack_current(), pstack_version(7) + "\n")

    def test_a_missing_or_added_file_in_an_existing_version_is_refused(self):
        self.deploy_pstack(6, "r6")
        extra = self.f.pstack / pstack_version(6) / "skills/tdd/NOTES.md"
        extra.write_text("x\n")
        self.assert_refused(self.f.run(), pstack_version(6))
        extra.unlink()
        self.assertEqual(self.f.run()["outcome"], "unchanged")
        (self.f.pstack / pstack_version(6) / "LICENSE").unlink()
        self.assert_refused(self.f.run(), pstack_version(6))

    def test_a_crash_before_current_leaves_the_old_version_serving(self):
        self.deploy_pstack(6, "r6")
        docs = {**PSTACK_DOCS, "skills/tdd/SKILL.md": "tdd r7\n"}
        self.f.commit(pstack_tree(7, docs=docs, retired=[pstack_version(6)]), "r7")
        for at in (pstack_version(7), "CURRENT"):
            self.f.run(crash_at=self.f.pstack / at)
            self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n", at)
            self.assertEqual(self.f.pstack_files(6), PSTACK_PLACED, at)
        self.f.run()
        self.assertEqual(self.f.pstack_current(), pstack_version(7) + "\n")
        self.assertEqual(self.f.pstack_files(7), {**docs, **PSTACK_COS})
        self.assertEqual(sorted(p.name for p in self.f.pstack.iterdir()), [pstack_version(7), "CURRENT"])

    def test_a_half_copied_version_goes_when_main_has_moved_on(self):
        self.f.commit(pstack_tree(6), "r6")
        self.f.run(crash_at=self.f.pstack / pstack_version(6))
        self.assertNotEqual(list(self.f.pstack.iterdir()), [])
        self.deploy_pstack(7, "r7")
        self.assertEqual(sorted(p.name for p in self.f.pstack.iterdir()), [pstack_version(7), "CURRENT"])

    def test_a_damaged_current_is_written_again(self):
        self.deploy_pstack(6, "r6")
        (self.f.pstack / "CURRENT").write_bytes(b"\xff\xfe")
        self.assertEqual(self.f.run()["outcome"], "unchanged")
        self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")

    def test_a_hold_on_a_sha_without_vendor_keeps_the_placed_version(self):
        before = self.f.commit(message="before pstack was vendored")
        self.deploy_pstack(6, "r6")
        self.f.hold.parent.mkdir(parents=True, exist_ok=True)
        self.f.hold.write_text(before + "\n")
        status = self.f.run()
        self.assertEqual((status["outcome"], self.f.current()), ("held", before), status)
        self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")
        self.assertEqual(self.f.pstack_files(6), PSTACK_PLACED)

    def test_a_hold_back_to_a_release_built_without_pstack_adds_it(self):
        a, release = self.deploy_without_pstack(6)
        inode = release.stat().st_ino
        self.deploy_pstack(7, "r7")
        self.f.hold.parent.mkdir(parents=True, exist_ok=True)
        self.f.hold.write_text(a + "\n")
        status = self.f.run()
        self.assertEqual((status["outcome"], self.f.current()), ("held", a), status)
        self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")
        self.assertEqual(self.f.pstack_files(6), PSTACK_PLACED)
        self.assert_completed_in_place(release, inode)

    def test_an_unchanged_main_completes_a_release_built_without_pstack(self):
        sha, release = self.deploy_without_pstack(6)
        inode = release.stat().st_ino
        self.f.run(crash_at=release / PSTACK)
        self.assertEqual((self.f.current(), self.f.pstack_current()), (sha, None))
        self.assertEqual((self.f.skill() / "SKILL.md").read_text(), SKILL_FILES[f"{COS}/SKILL.md"])
        self.assertEqual(self.f.run()["outcome"], "unchanged")
        self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")
        self.assert_completed_in_place(release, inode)
        self.assertEqual([p.name for p in release.parent.iterdir()], [sha])

    def test_a_host_left_without_any_current_is_a_warning(self):
        sha = self.f.commit(message="before pstack was vendored")
        self.assert_refused(self.f.run(), "CURRENT")
        self.assertEqual(self.f.current(), sha)
        self.assertTrue(self.f.skill().is_symlink())

    def test_rollback_writes_the_older_current(self):
        a = self.deploy_pstack(6, "r6")
        self.deploy_pstack(7, "r7")
        self.assertEqual(self.f.pstack_current(), pstack_version(7) + "\n")
        self.f.hold.parent.mkdir(parents=True, exist_ok=True)
        self.f.hold.write_text(a + "\n")
        self.assertEqual(self.f.run()["outcome"], "held")
        self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")
        self.assertEqual(self.f.pstack_files(7), PSTACK_PLACED)

    def test_a_release_that_fails_its_post_switch_check_never_becomes_current(self):
        self.deploy_pstack(6, "r6")
        self.f.commit({**pstack_tree(7), f"{COS}/scripts/ledger_conservation.py": CONSERVATION.format(code=1)}, "r7")
        self.assertEqual(self.f.run()["outcome"], "rolled_back")
        self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")

    def test_only_a_retired_version_is_removed(self):
        self.deploy_pstack(5, "r5")
        self.deploy_pstack(6, "r6")
        self.assertEqual(self.f.pstack_files(5), PSTACK_PLACED)
        self.deploy_pstack(7, "r7", retired=[pstack_version(5)])
        self.assertEqual(sorted(p.name for p in self.f.pstack.iterdir()),
                         [pstack_version(6), pstack_version(7), "CURRENT"])

    def test_a_tree_that_contradicts_its_vendor_md_is_refused(self):
        self.deploy_pstack(6, "r6")
        good = pstack_tree(7)
        vendor = good[f"{PSTACK}/VENDOR.md"]
        document = f"{PSTACK}/upstream/skills/tdd/SKILL.md"
        unlisted = f"{PSTACK}/upstream/skills/more/SKILL.md"
        cases = {
            "other bytes than its blob": {document: "TDD\n"},
            "a file no blob line lists": {unlisted: "x\n",
                                          f"{PSTACK}/DEPLOY": good[f"{PSTACK}/DEPLOY"] + unlisted + "\n"},
            "no commit": {f"{PSTACK}/VENDOR.md": vendor.replace("Commit: ", "Commit is ")},
            "a malformed Retired line": {f"{PSTACK}/VENDOR.md": vendor + "Retired: ../../.ssh\n"},
            "its own version retired": {f"{PSTACK}/VENDOR.md": vendor + f"Retired: {pstack_version(7)}\n"},
        }
        for name, changes in cases.items():
            with self.subTest(name):
                self.f.commit({**good, **changes}, name)
                self.assert_refused(self.f.run(), "pstack")
                self.assertEqual(self.f.pstack_current(), pstack_version(6) + "\n")
                self.assertFalse((self.f.pstack / pstack_version(7)).exists())
        self.deploy_pstack(7, "r7")
        self.assertEqual(self.f.pstack_current(), pstack_version(7) + "\n")


class RevertBranchTest(Case):
    def test_restore_removes_the_link_and_renames_the_setup_copy_back(self):
        (self.f.skill() / "scripts").mkdir(parents=True)
        (self.f.skill() / "scripts" / "tasks.py").write_text("setup copy\n")
        self.deployed_a()
        status = self.f.run(command="restore")
        self.assertEqual(status["outcome"], "restored", status)
        self.assertFalse(self.f.skill().is_symlink())
        self.assertEqual((self.f.skill() / "scripts" / "tasks.py").read_text(), "setup copy\n")
        self.assertEqual(list(self.f.home.glob(".agents/skills/chief-of-staff.setup-*")), [])
        again = self.f.run(command="restore")
        self.assertEqual(again["restored"], [])
        self.assertEqual((self.f.skill() / "scripts" / "tasks.py").read_text(), "setup copy\n")

    def test_restore_takes_the_newest_copy_and_leaves_a_foreign_link(self):
        parent = self.f.skill().parent
        parent.mkdir(parents=True)
        for name, body in (("chief-of-staff.setup-20261220", "old"), ("chief-of-staff.setup-20261221", "mid"),
                           ("chief-of-staff.setup-20261221-2", "new")):
            (parent / name).mkdir()
            (parent / name / "SKILL.md").write_text(body)
        os.symlink(str(self.f.state / "current" / COS), self.f.skill())
        self.f.run(command="restore")
        self.assertEqual((self.f.skill() / "SKILL.md").read_text(), "new")
        other = self.f.home / ".claude/skills/retro"
        other.parent.mkdir(parents=True)
        os.symlink("/elsewhere", other)
        self.f.run(command="restore", links=((".claude/skills/retro", "skills/retro"),))
        self.assertEqual(os.readlink(other), "/elsewhere")


class MutantTest(Case):
    """Each guard removed from the program text: its negative control must now deploy."""

    MUTANTS = {
        "ancestor": ('git(state, "merge-base", "--is-ancestor", previous, target)', "pass"),
        "check runs": ("check_runs(args.checks_url, target, args.require, args.api_timeout)", "pass"),
        "deploy list": ("    if missing:\n", "    if False:\n"),
        "smoke test": ("smoke(staging, args.site_dir, args.ruby, args.step_timeout)", "pass"),
    }

    def mutant(self, name):
        old, new = self.MUTANTS[name]
        self.assertEqual(self.PROGRAM.count(old), 1, name)
        return self.PROGRAM.replace(old, new)

    def deploys_with(self, name):
        status = self.f.run(program=self.mutant(name))
        self.assertEqual(status["outcome"], "deployed", f"mutant {name}: {status}")
        return status

    def test_without_the_ancestor_guard_rewritten_history_deploys(self):
        NegativeControlTest.control_non_descendant(self)
        self.deploys_with("ancestor")

    def test_without_the_check_run_gate_a_failed_check_deploys(self):
        NegativeControlTest.control_check_not_success(self)
        self.deploys_with("check runs")

    def test_without_the_deploy_list_guard_a_missing_file_deploys(self):
        NegativeControlTest.control_deploy_mismatch(self)
        self.deploys_with("deploy list")

    def test_without_the_smoke_test_a_broken_tasks_py_deploys(self):
        NegativeControlTest.control_smoke_failure(self)
        self.deploys_with("smoke test")


if __name__ == "__main__":
    unittest.main(verbosity=2)
