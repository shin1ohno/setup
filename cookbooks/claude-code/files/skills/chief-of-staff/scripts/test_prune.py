"""Exercise prune.py against real git checkouts in a throwaway state directory."""

from datetime import datetime, timedelta, timezone
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


SCRIPT = Path(__file__).with_name("prune.py")
GIT_ENV = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
               GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
               GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid")


def git(cwd, *args):
    return subprocess.run(["git", "-c", "init.defaultBranch=main", *args], cwd=cwd,
                           env=GIT_ENV, check=True, capture_output=True, text=True).stdout


class PruneTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        self.root = self.tmp / "state"
        self.root.mkdir()
        self.origin = self.tmp / "origin.git"
        git(self.tmp, "init", "--bare", "-q", str(self.origin))
        seed = self.tmp / "seed"
        git(self.tmp, "clone", "-q", str(self.origin), str(seed))
        (seed / "a.txt").write_text("one\n")
        (seed / ".gitignore").write_text("build/\n")
        git(seed, "add", ".")
        git(seed, "commit", "-qm", "seed")
        git(seed, "push", "-q", "origin", "HEAD:main")
        # Never the host's own work root: prune walks it, which takes minutes on a busy host.
        self.env = dict(GIT_ENV, COS_STATE_DIR=str(self.root), COS_WORK_ROOT=str(self.tmp / "work"))

    def task(self, task_id, state="accepted", ended_days_ago=1):
        task_dir = self.root / task_id
        task_dir.mkdir()
        at = (datetime.now(timezone.utc) - timedelta(days=ended_days_ago or 0)).isoformat()
        history = [{"at": at, "state": "running"}]
        if state in ("accepted", "cancelled") and ended_days_ago is not None:
            history.append({"at": at, "state": state})
        (task_dir / "task.json").write_text(json.dumps({"id": task_id, "state": state,
                                                        "history": history}))
        (task_dir / "report-1.md").write_text("evidence\n")
        return task_dir

    def clone(self, task_dir, name="repo"):
        path = task_dir / "attempt-1" / name
        path.parent.mkdir(exist_ok=True)
        git(self.tmp, "clone", "-q", str(self.origin), str(path))
        return path

    def run_prune(self, *args, ok=True):
        result = subprocess.run([sys.executable, str(SCRIPT), *args], env=self.env,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0 if ok else 1, result.stderr + result.stdout)
        return json.loads(result.stdout)

    def test_clean_pushed_clone_is_removed_and_records_stay(self):
        task_dir = self.task("a" * 16)
        repo = self.clone(task_dir)
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["deleted"], 1)
        self.assertFalse(repo.exists())
        self.assertTrue((task_dir / "task.json").exists())
        self.assertTrue((task_dir / "report-1.md").exists())
        self.assertEqual(len(list(task_dir.glob("pruned-*.json"))), 1)

    def test_dry_run_changes_nothing(self):
        task_dir = self.task("a" * 16)
        repo = self.clone(task_dir)
        out = self.run_prune("--terminal")
        self.assertEqual((out["apply"], out["repos"], out["deleted"]), (False, 1, 0))
        self.assertTrue(repo.exists())
        self.assertEqual(list(task_dir.glob("pruned-*.json")), [])

    def test_non_terminal_task_is_untouched(self):
        task_dir = self.task("a" * 16, state="running")
        repo = self.clone(task_dir)
        out = self.run_prune("--terminal", "--apply")
        self.assertEqual(out["skipped"], {"not-terminal": 1})
        self.assertTrue(repo.exists())

    def unsaved_clone(self, task_dir):
        repo = self.clone(task_dir)
        (repo / "a.txt").write_text("one\nlocal commit\n")
        git(repo, "commit", "-qam", "unpushed work")
        (repo / "a.txt").write_text("one\nlocal commit\nuncommitted edit\n")
        (repo / "new.txt").write_text("untracked\n")
        return repo

    def test_unsaved_kinds_stay_while_recent(self):
        task_dir = self.task("a" * 16, ended_days_ago=6)
        kinds = {}
        for name in ("dirty", "untracked", "unpushed", "stash"):
            kinds[name] = self.clone(task_dir, name)
        (kinds["dirty"] / "a.txt").write_text("changed\n")
        (kinds["untracked"] / "b.txt").write_text("new\n")
        (kinds["unpushed"] / "a.txt").write_text("committed\n")
        git(kinds["unpushed"], "commit", "-qam", "local")
        (kinds["stash"] / "a.txt").write_text("stashed\n")
        git(kinds["stash"], "stash", "-q")
        unborn = task_dir / "attempt-1" / "unborn"
        git(self.tmp, "init", "-q", str(unborn))
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["kept"], {"unsaved-recent": 5})
        self.assertEqual(out["deleted"], 0)
        for path in [*kinds.values(), unborn]:
            self.assertTrue(path.exists(), path)

    def test_unknown_end_time_never_expires(self):
        task_dir = self.task("a" * 16, ended_days_ago=None)
        repo = self.unsaved_clone(task_dir)
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["kept"], {"unsaved-age-unknown": 1})
        self.assertTrue(repo.exists())

    def test_expired_unsaved_work_is_saved_restorable_then_removed(self):
        task_dir = self.task("a" * 16, ended_days_ago=8)
        repo = self.unsaved_clone(task_dir)
        (repo / "a.txt").write_text("one\nlocal commit\nuncommitted edit\n")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual((out["deleted"], out["errors"]), (1, 0), out)
        self.assertFalse(repo.exists())
        saved = task_dir / "pruned" / "attempt-1" / "repo"
        manifest = json.loads((saved / "manifest.json").read_text())
        self.assertEqual(sorted(manifest["files"]),
                         ["tracked.diff", "unpushed.bundle", "untracked.txt"])
        self.assertEqual((saved / "untracked.txt").read_text(), "new.txt\n")
        fresh = self.tmp / "fresh"
        git(self.tmp, "clone", "-q", str(self.origin), str(fresh))
        git(fresh, "fetch", "-q", str(saved / "unpushed.bundle"), "main:restored")
        git(fresh, "checkout", "-q", "restored")
        self.assertEqual(git(fresh, "log", "-1", "--format=%s").strip(), "unpushed work")
        git(fresh, "apply", str(saved / "tracked.diff"))
        self.assertEqual((fresh / "a.txt").read_text(), "one\nlocal commit\nuncommitted edit\n")

    def test_expired_stash_is_bundled(self):
        task_dir = self.task("a" * 16, ended_days_ago=8)
        repo = self.clone(task_dir)
        (repo / "a.txt").write_text("stashed\n")
        git(repo, "stash", "-q")
        self.run_prune("a" * 16, "--apply")
        self.assertFalse(repo.exists())
        bundle = task_dir / "pruned" / "attempt-1" / "repo" / "unpushed.bundle"
        heads = git(self.tmp, "bundle", "list-heads", str(bundle))
        self.assertIn("refs/stash", heads)

    def test_failed_save_keeps_the_checkout(self):
        task_dir = self.task("a" * 16, ended_days_ago=8)
        repo = self.unsaved_clone(task_dir)
        (task_dir / "pruned").write_text("not a directory\n")
        out = self.run_prune("a" * 16, "--apply", ok=False)
        self.assertEqual(out["kept"], {"save-failed": 1})
        self.assertTrue(repo.exists())
        self.assertEqual(git(repo, "log", "-1", "--format=%s").strip(), "unpushed work")

    def test_linked_worktrees_are_removed_and_unregistered(self):
        task_dir = self.task("a" * 16)
        main = self.clone(task_dir)
        inner = task_dir / "attempt-1" / "wt"
        git(main, "worktree", "add", "-q", "--detach", str(inner))
        external_main = self.tmp / "outside-main"
        git(self.tmp, "clone", "-q", str(self.origin), str(external_main))
        outer = task_dir / "attempt-1" / "wt-external"
        git(external_main, "worktree", "add", "-q", "--detach", str(outer))
        (outer / "build").mkdir()
        (outer / "build" / "out.o").write_text("ignored output\n")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual((out["deleted"], out["errors"]), (3, 0), out)
        self.assertFalse(main.exists() or inner.exists() or outer.exists())
        self.assertNotIn(str(outer), git(external_main, "worktree", "list"))

    def test_repository_with_a_worktree_outside_the_task_stays(self):
        task_dir = self.task("a" * 16)
        main = self.clone(task_dir)
        git(main, "worktree", "add", "-q", "--detach", str(self.tmp / "elsewhere"))
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["kept"], {"external-worktree": 1})
        self.assertTrue(main.exists())

    def test_tagged_caches_go_and_name_alone_is_not_a_cache(self):
        task_dir = self.task("a" * 16)
        target = task_dir / "attempt-1" / "target-mut"
        target.mkdir(parents=True)
        (target / "CACHEDIR.TAG").write_text("Signature: 8a477f597d28d172789f06886806bc55\n")
        modules = task_dir / "web" / "node_modules"
        modules.mkdir(parents=True)
        evidence = task_dir / "integration-invalid-cache"
        evidence.mkdir()
        (evidence / "result.json").write_text("{}\n")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["deleted"], 2)
        self.assertFalse(target.exists() or modules.exists())
        self.assertTrue((evidence / "result.json").exists())

    def test_symlinks_are_not_followed(self):
        task_dir = self.task("a" * 16)
        outside = self.tmp / "outside"
        outside.mkdir()
        (outside / "CACHEDIR.TAG").write_text("Signature: 8a477f597d28d172789f06886806bc55\n")
        (outside / "keep.txt").write_text("keep\n")
        (task_dir / "node_modules").symlink_to(outside)
        (task_dir / "cache-link").symlink_to(outside)
        self.run_prune("a" * 16, "--apply")
        self.assertTrue((outside / "keep.txt").exists())
        self.assertTrue((task_dir / "node_modules").is_symlink())
        self.assertTrue((task_dir / "cache-link").is_symlink())

    def test_alternates_source_stays_until_its_borrower_is_gone(self):
        task_dir = self.task("a" * 16)
        source = self.clone(task_dir, "checkout")
        borrower = task_dir / "attempt-1" / "mutation-clone"
        git(self.tmp, "clone", "-q", "--shared", str(source), str(borrower))
        (borrower / "probe.rs").write_text("untracked probe\n")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["kept"], {"alternates-source": 1, "unsaved-recent": 1})
        self.assertTrue(source.exists())
        git(borrower, "fsck", "--connectivity-only")

    def test_alternates_source_goes_once_the_borrower_is_removed(self):
        task_dir = self.task("a" * 16)
        source = self.clone(task_dir, "checkout")
        borrower = task_dir / "attempt-1" / "shared"
        git(self.tmp, "clone", "-q", "--shared", str(source), str(borrower))
        first = self.run_prune("a" * 16, "--apply")
        self.assertEqual((first["deleted"], first["kept"]), (1, {"alternates-source": 1}))
        second = self.run_prune("a" * 16, "--apply")
        self.assertEqual(second["deleted"], 1)
        self.assertFalse(source.exists() or borrower.exists())

    def test_local_promisor_source_stays_while_a_partial_clone_needs_it(self):
        task_dir = self.task("a" * 16)
        source = self.clone(task_dir, "checkout")
        (source / "a.txt").write_text("second version\n")
        git(source, "commit", "-qam", "second")
        git(source, "push", "-q", "origin", "HEAD:main")
        git(source, "config", "uploadpack.allowFilter", "true")
        partial = self.root / ("d" * 16) / "attempt-1" / "partial"
        self.task("d" * 16)
        git(self.tmp, "clone", "-q", "--filter=blob:none", f"file://{source}", str(partial))
        (partial / "probe.rs").write_text("untracked\n")
        missing = git(partial, "rev-list", "--objects", "--missing=print", "--all")
        self.assertIn("?", [line[:1] for line in missing.splitlines()], "fixture is not partial")
        out = self.run_prune("--terminal", "--apply")
        self.assertEqual(out["kept"], {"promisor-source": 1, "unsaved-recent": 1})
        self.assertTrue(source.exists())
        # The first version's blob was never fetched; reading it needs the source.
        self.assertEqual(git(partial, "show", "HEAD~1:a.txt"), "one\n")

    def test_submodule_stash_keeps_the_parent(self):
        task_dir = self.task("a" * 16)
        parent = self.clone(task_dir, "parent")
        git(parent, "-c", "protocol.file.allow=always", "submodule", "add", "-q",
            str(self.origin), "sub")
        git(parent, "commit", "-qm", "add submodule")
        git(parent, "push", "-q", "origin", "HEAD:main")
        sub = parent / "sub"
        (sub / "a.txt").write_text("stashed in the submodule\n")
        git(sub, "stash", "-q")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["kept"], {"unsaved-recent": 1, "shares-kept-repo": 1})
        self.assertIn("stash@{0}", git(sub, "stash", "list"))

    def test_refused_worktree_removal_keeps_its_repository(self):
        task_dir = self.task("a" * 16)
        main = self.clone(task_dir)
        linked = task_dir / "attempt-1" / "wt"
        git(main, "worktree", "add", "-q", "--detach", str(linked))
        git(main, "worktree", "lock", str(linked))
        out = self.run_prune("a" * 16, "--apply", ok=False)
        self.assertEqual(out["kept"], {"remove-failed": 2})
        self.assertTrue(main.exists() and linked.exists())
        self.assertIn(str(linked), git(main, "worktree", "list"))

    def test_unsigned_cachedir_tag_is_not_a_cache(self):
        task_dir = self.task("a" * 16)
        evidence = task_dir / "evidence"
        evidence.mkdir()
        (evidence / "CACHEDIR.TAG").write_text("not the signature\n")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["deleted"], 0)
        self.assertTrue(evidence.exists())

    def test_attempt_directory_is_never_a_cache(self):
        task_dir = self.task("a" * 16)
        attempt = task_dir / "attempt-1"
        attempt.mkdir()
        (attempt / "CACHEDIR.TAG").write_text("Signature: 8a477f597d28d172789f06886806bc55\n")
        (attempt / "brief.md").write_text("brief\n")
        self.run_prune("a" * 16, "--apply")
        self.assertTrue((attempt / "brief.md").exists())

    def test_task_in_use_is_skipped(self):
        task_dir = self.task("a" * 16)
        repo = self.clone(task_dir)
        holder = subprocess.Popen(["sleep", "30"], cwd=repo)
        self.addCleanup(holder.wait)
        self.addCleanup(holder.kill)
        out = self.run_prune("--terminal", "--apply")
        self.assertEqual(out["skipped"], {"busy": 1})
        self.assertTrue(repo.exists())

    def test_cancelled_counts_and_unreadable_record_does_not_stop_the_sweep(self):
        task_dir = self.task("a" * 16, state="cancelled")
        repo = self.clone(task_dir)
        broken = self.root / ("c" * 16)
        broken.mkdir()
        (broken / "task.json").write_text("{not json")
        out = self.run_prune("--terminal", "--apply", ok=False)
        self.assertEqual((out["skipped"], out["deleted"]), ({"unreadable": 1}, 1))
        self.assertFalse(repo.exists())

    def test_refused_nested_worktree_keeps_the_enclosing_checkout(self):
        task_dir = self.task("a" * 16)
        outer = self.clone(task_dir, "outer")
        with (outer / ".git" / "info" / "exclude").open("a") as exclude:
            exclude.write("nested/\n")
        nested = outer / "nested"
        git(self.tmp, "clone", "-q", str(self.origin), str(nested))
        linked = task_dir / "attempt-1" / "wt"
        git(nested, "worktree", "add", "-q", "--detach", str(linked))
        git(nested, "worktree", "lock", str(linked))
        self.run_prune("a" * 16, "--apply", ok=False)
        self.assertTrue(outer.exists() and nested.exists() and linked.exists())
        git(linked, "status")

    def test_cache_holding_borrowed_objects_stays(self):
        task_dir = self.task("a" * 16)
        cache = task_dir / "attempt-1" / "cargo-git"
        cache.mkdir(parents=True)
        (cache / "CACHEDIR.TAG").write_text("Signature: 8a477f597d28d172789f06886806bc55\n")
        source = cache / "checkout"
        git(self.tmp, "clone", "-q", str(self.origin), str(source))
        borrower = task_dir / "attempt-1" / "borrower"
        git(self.tmp, "clone", "-q", "--shared", str(source), str(borrower))
        (borrower / "probe.rs").write_text("untracked\n")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual((out["caches"], out["deleted"]), (0, 0))
        git(borrower, "fsck", "--connectivity-only")

    def test_dirty_submodule_alone_does_not_block_the_parent_save(self):
        task_dir = self.task("a" * 16, ended_days_ago=8)
        parent = self.clone(task_dir, "parent")
        git(parent, "-c", "protocol.file.allow=always", "submodule", "add", "-q",
            str(self.origin), "sub")
        git(parent, "commit", "-qm", "add submodule")
        git(parent, "push", "-q", "origin", "HEAD:main")
        (parent / "sub" / "a.txt").write_text("edited inside the submodule\n")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual((out["deleted"], out["errors"]), (1, 0), out)
        saved = task_dir / "pruned" / "attempt-1" / "parent" / "sub" / "tracked.diff"
        self.assertIn("+edited inside the submodule", saved.read_text())

    def test_change_after_save_keeps_the_checkout(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        task_dir = self.task("a" * 16, ended_days_ago=8)
        repo = self.clone(task_dir)
        (repo / "a.txt").write_text("first edit\n")
        original = prune.save

        def save_then_edit(*args):
            dest = original(*args)
            (repo / "a.txt").write_text("first edit\nsecond edit after the save\n")
            return dest

        prune.save = save_then_edit
        self.addCleanup(setattr, prune, "save", original)
        args = type("Args", (), {"apply": True, "unsaved_after_days": 7})()
        task = json.loads((task_dir / "task.json").read_text())
        result = prune.prune_task(task_dir, task, args, self.root,
                                  datetime.now(timezone.utc), {})
        self.assertTrue(repo.exists(), "the edit made after the save was deleted")
        self.assertIn("second edit", (repo / "a.txt").read_text())
        self.assertEqual([e["error"] for e in result["errors"]], ["changed since inspection"])

    def test_second_run_while_locked_does_nothing(self):
        task_dir = self.task("a" * 16)
        repo = self.clone(task_dir)
        with (self.root / ".prune.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            out = self.run_prune("--terminal", "--apply")
        self.assertEqual(out["status"], "busy")
        self.assertTrue(repo.exists())

    def test_missing_task_is_an_error(self):
        out = self.run_prune("b" * 16, ok=False)
        self.assertEqual(out["skipped"], {"missing": 1})


def age(path, days):
    """Set every mtime below path (and path itself) to days ago."""
    when = (datetime.now(timezone.utc) - timedelta(days=days)).timestamp()
    for current, dirs, files in os.walk(path, topdown=False):
        for name in files + dirs:
            os.utime(Path(current) / name, (when, when), follow_symlinks=False)
    os.utime(path, (when, when), follow_symlinks=False)


class WorkerTreeTest(PruneTest):
    """Worker trees of tasks terminal for seven days go, cited or not; records stay."""

    def setUp(self):
        super().setUp()
        self.work = self.tmp / "work"
        self.id = "e" * 16

    def write(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def settle_blocks(self):
        """Wait until what the test wrote has reached disk. On ZFS st_blocks of a new file
        stays at 1 until its transaction group commits, a few seconds later, and the tree
        fingerprint counts disk bytes, so a commit between prune's survey and its last look
        reads as "changed since inspection". os.sync() does not wait for that commit here
        (an LXC container on ZFS). A barrier does: an incompressible file written after the
        fixture shows its full block count only once a commit that covers the fixture is done.
        """
        barrier = self.tmp / ".settle-blocks"
        barrier.write_bytes(os.urandom(8192))
        deadline = time.monotonic() + 60
        while os.lstat(barrier).st_blocks * 512 < 8192 and time.monotonic() < deadline:
            time.sleep(0.1)
        barrier.unlink()

    def run_prune(self, *args, ok=True):
        if "--apply" in args:
            self.settle_blocks()
        return super().run_prune(*args, ok=ok)

    def module(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        return prune

    def prune_in_process(self, task_dir, now=None):
        prune = self.module()
        self.settle_blocks()
        task = json.loads((task_dir / "task.json").read_text())
        args = type("Args", (), {"apply": True, "unsaved_after_days": 7, "trees_after_days": 7})()
        return prune.guarded(task_dir, task, args, self.root, now or datetime.now(timezone.utc), {})

    def aged_task(self, task_id=None, **kwargs):
        return self.task(task_id or self.id, ended_days_ago=8, **kwargs)

    def scratch_task(self, task_id=None):
        """An aged task with one due tree, <task>/scratch."""
        task_dir = self.aged_task(task_id)
        self.write(task_dir / "scratch" / "sub" / "x.txt", "x\n")
        age(task_dir / "scratch", 9)
        return task_dir

    def fixture(self, ended_days_ago=8):
        """A task with trees in both areas whose files every kind of record names."""
        task_dir = self.task(self.id, ended_days_ago=ended_days_ago)
        work = self.work / self.id / "1"
        record = json.loads((task_dir / "task.json").read_text())
        data = self.write(task_dir / "tmp" / "data.csv", "a,b\n1,2\n")
        report = self.write(task_dir / "scratch" / "report.md", "a small report\n")
        artifact = self.write(work / "out" / "artifact.json", "{}\n")
        record["attempts"] = [{"number": 1, "execution_context": {"work_root": str(work)},
                               "checks": [{"id": "c1", "file": str(artifact)}]}]
        record["history"][-1]["evidence"] = [str(data)]
        (task_dir / "task.json").write_text(json.dumps(record))
        (task_dir / "envelope-1.json").write_text(json.dumps({"artifacts": [str(report), str(artifact)]}))
        (task_dir / "report-1.md").write_text(f"Numbers from `{data}:2-3`.\n")
        self.write(task_dir / "inbox" / "1-a.json", json.dumps({"text": f"see {report}"}))
        self.write(task_dir / "evidence" / "run.log", "evidence\n")
        self.write(task_dir / "kept" / "manifest.json", "{\"files\": {}}\n")
        self.write(task_dir / "kept" / "old" / "copy.txt", "kept by an earlier version\n")
        self.write(task_dir / "pruned" / "repo" / "tracked.diff", "saved by an earlier run\n")
        for tree in (task_dir / "scratch", task_dir / "tmp", work):
            age(tree, ended_days_ago + 1)
        return task_dir

    def snapshot(self):
        found = {}
        for base in (self.root, self.work):
            for current, dirs, files in os.walk(base):
                for name in dirs + files:
                    path = Path(current) / name
                    if name == ".prune.lock":
                        continue
                    st = os.lstat(path)
                    found[str(path)] = (st.st_size, st.st_mtime_ns)
        return found

    def records(self, task_dir):
        """Content of every file that must stay, the prune records aside."""
        return {str(p): p.read_bytes() for p in task_dir.rglob("*") if p.is_file()
                and p.relative_to(task_dir).parts[0] not in ("scratch", "tmp") and not p.name.startswith("pruned-")}

    def test_aged_trees_go_though_records_cite_them_and_nothing_is_copied(self):
        task_dir = self.fixture()
        running = self.task("f" * 16, state="running", ended_days_ago=30)
        self.write(running / "scratch" / "x.txt", f"see {task_dir / 'scratch' / 'report.md'}\n")
        age(running / "scratch", 30)
        records, other = self.records(task_dir), self.records(running)
        out = self.run_prune("--terminal", "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (3, 0), out)
        self.assertFalse((task_dir / "scratch").exists() or (task_dir / "tmp").exists())
        self.assertFalse((self.work / self.id).exists(), "the emptied work area stays")
        self.assertEqual(self.records(task_dir), records)
        self.assertEqual(self.records(running), other)
        self.assertTrue((running / "scratch" / "x.txt").exists())
        self.assertEqual(len(list(task_dir.glob("pruned-*.json"))), 1)

    def test_keep_small_bytes_is_accepted_and_has_no_effect(self):
        for n, option in enumerate(([], ["--keep-small-bytes", "0"], ["--keep-small-bytes", "1048576"])):
            with self.subTest(option):
                task_dir = self.scratch_task(f"{n:016x}")
                out = self.run_prune(task_dir.name, "--apply", *option)
                self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
                self.assertFalse((task_dir / "scratch").exists() or (task_dir / "kept").exists())

    def test_no_record_but_the_task_record_is_opened(self):
        task_dir = self.fixture()
        self.write(self.root / "design.md", f"see {task_dir / 'scratch' / 'report.md'}\n")
        self.settle_blocks()
        log = self.tmp / "opened.txt"
        code = ("import sys\nsys.path.insert(0, sys.argv[1])\nimport prune\nout = open(sys.argv[2], 'a')\n"
                "sys.addaudithook(lambda event, args: event == 'open' and print(args[0], file=out))\n"
                "sys.argv = ['prune.py', '--terminal', '--apply']\nsys.exit(prune.main())\n")
        result = subprocess.run([sys.executable, "-c", code, str(SCRIPT.parent), str(log)], env=self.env,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(json.loads(result.stdout)["trees_deleted"], 3, result.stderr)
        opened = set(log.read_text().splitlines())
        self.assertIn(str(task_dir / "task.json"), opened)
        named = [task_dir / "report-1.md", task_dir / "envelope-1.json", task_dir / "inbox" / "1-a.json",
                 task_dir / "evidence" / "run.log", self.root / "design.md", task_dir / "scratch" / "report.md"]
        self.assertEqual([p for p in map(str, named) if p in opened], [])

    def test_dry_run_reports_reclaimable_bytes_and_changes_nothing(self):
        self.fixture()
        before = self.snapshot()
        out = self.run_prune("--terminal")
        self.assertEqual((out["trees"], out["trees_deleted"]), (3, 0), out)
        self.assertGreater(out["tree_bytes"], 0)
        self.assertEqual(self.snapshot(), before)

    def test_dry_run_counts_a_tree_whose_checkout_would_go_first(self):
        task_dir = self.scratch_task()
        repo = task_dir / "scratch" / "repo"
        git(self.tmp, "clone", "-q", str(self.origin), str(repo))
        age(task_dir / "scratch", 9)
        git(repo, "status")  # writes the index for the new file times, so prune's own git does not
        age(repo / ".git", 9)
        dry = self.run_prune(self.id)
        self.assertEqual((dry["repos"], dry["trees"], dry["trees_kept"]), (1, 1, {}), dry)
        self.assertGreater(dry["tree_bytes_after_checkouts"], 0)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["errors"]), (1, 1, 0), out)

    def test_second_run_is_a_no_op(self):
        self.fixture()
        self.run_prune("--terminal", "--apply")
        before = self.snapshot()
        out = self.run_prune("--terminal", "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["errors"], out["trees"]),
                         (0, 0, 0, 0), out)
        self.assertEqual(self.snapshot(), before)

    def test_recent_live_and_non_terminal_tasks_keep_their_trees(self):
        recent = self.fixture(ended_days_ago=6)
        busy_id, running_id, active_id = "b" * 16, "c" * 16, "d" * 16
        busy = self.task(busy_id, ended_days_ago=8)
        busy_work = self.work / busy_id / "1"
        busy_work.mkdir(parents=True)
        record = json.loads((busy / "task.json").read_text())
        record["attempts"] = [{"number": 1, "execution_context": {"work_root": str(busy_work)}}]
        (busy / "task.json").write_text(json.dumps(record))
        holder = subprocess.Popen(["sleep", "30"], cwd=busy_work)
        self.addCleanup(holder.wait)
        self.addCleanup(holder.kill)
        running = self.task(running_id, state="running", ended_days_ago=30)
        active = self.task(active_id, ended_days_ago=10)
        record = json.loads((active / "task.json").read_text())
        record["history"].append({"at": datetime.now(timezone.utc).isoformat(), "state": "accepted",
                                  "note": "merged two days after acceptance"})
        (active / "task.json").write_text(json.dumps(record))
        trees = [self.write(d / "scratch" / "x.txt", "x\n").parent
                 for d in (busy, running, active)] + [recent / "scratch"]
        for tree in trees + [busy_work]:
            age(tree, 40)
        out = self.run_prune("--terminal", "--apply")
        self.assertEqual(out["skipped"], {"busy": 1, "not-terminal": 1})
        self.assertEqual((out["trees_deleted"], out["trees"]), (0, 0), out)
        for tree in trees + [busy_work]:
            self.assertTrue(tree.exists(), tree)

    def test_recently_written_tree_stays(self):
        task_dir = self.fixture()
        self.write(task_dir / "tmp" / "fresh.txt", "written today\n")
        out = self.run_prune(self.id, "--apply")
        self.assertEqual(out["trees_kept"], {"recent-change": 1})
        self.assertTrue((task_dir / "tmp" / "data.csv").exists())

    def test_record_directories_stay(self):
        task_dir = self.task(self.id, ended_days_ago=8)
        records = [self.write(task_dir / name / "r.json", "{}\n") for name in
                   ("inbox", "placement-1", "placement-retired-1", "plan-agent-1", "plan-3",
                    "transcripts", "controller-evidence", "pruned", "kept", "evidence", "macos-evidence-1", "evidence-2")]
        for record in records:
            age(record.parent, 20)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees"], out["trees_deleted"]), (0, 0), out)
        for record in records:
            self.assertTrue(record.exists(), record)

    def test_cited_checkout_goes(self):
        task_dir = self.task(self.id)
        repo = self.clone(task_dir)
        (task_dir / "envelope-1.json").write_text(json.dumps({"artifacts": [str(repo / "a.txt")]}))
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["errors"]), (1, 0), out)
        self.assertFalse(repo.exists() or (task_dir / "kept").exists())

    def test_work_root_checkout_and_scratch_are_reclaimed(self):
        self.fixture()
        work = self.work / self.id / "1"
        git(self.tmp, "clone", "-q", str(self.origin), str(work / "repo"))
        age(work, 9)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["errors"]), (1, 3, 0), out)
        self.assertFalse(work.exists())

    def test_unsaved_work_in_a_due_tree_is_saved_before_the_tree_goes(self):
        task_dir = self.scratch_task()
        repo = task_dir / "scratch" / "repo"
        git(self.tmp, "clone", "-q", str(self.origin), str(repo))
        (repo / "a.txt").write_text("changed\n")
        (repo / "new.txt").write_text("untracked\n")
        age(task_dir / "scratch", 9)
        stays = self.run_prune(self.id, "--apply", "--unsaved-after-days", "30")
        self.assertEqual((stays["trees_deleted"], stays["trees_kept"]), (0, {"holds-checkout": 1}), stays)
        self.assertEqual((repo / "a.txt").read_text(), "changed\n")
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["errors"]), (1, 1, 0), out)
        saved = task_dir / "pruned" / "scratch" / "repo"
        self.assertIn("+changed", (saved / "tracked.diff").read_text())
        self.assertEqual((saved / "untracked.txt").read_text(), "new.txt\n")

    def bare_with_worktree(self, bare, worktree):
        """A bare clone that knows what was pushed, and a worktree of it on branch fix/x."""
        git(self.tmp, "clone", "-q", "--bare", str(self.origin), str(bare))
        git(bare, "fetch", "-q", str(self.origin), "+refs/heads/*:refs/remotes/origin/*")
        worktree.parent.mkdir(parents=True, exist_ok=True)
        git(bare, "worktree", "add", "-q", "-b", "fix/x", str(worktree))

    def age_all(self, bare, worktree):
        for tree in (bare.parent, worktree):
            age(tree, 9)
        git(worktree, "status")  # writes the index, kept in the bare repository, for the new file times
        age(bare / "worktrees", 8)

    def commit(self, repo, name):
        (repo / name).write_text("only here\n")
        git(repo, "add", name)
        git(repo, "commit", "-qm", name)

    def restored(self, bundle, ref, name):
        """Content of name at ref, read from a fresh clone that fetched it from the bundle."""
        with tempfile.TemporaryDirectory(dir=self.tmp) as fresh:
            git(self.tmp, "clone", "-q", str(self.origin), fresh + "/c")
            git(fresh + "/c", "fetch", "-q", str(bundle), ref)
            return git(fresh + "/c", "show", "FETCH_HEAD:" + name)

    def test_work_only_a_bare_repository_holds_is_saved_with_its_worktree(self):
        # The bare repository is no checkout: it goes with its tree, so its worktree saves for it.
        def on_the_branch(worktree):
            self.commit(worktree, "new.txt")

        def on_another_branch(worktree):
            git(worktree, "switch", "-q", "-c", "other")
            self.commit(worktree, "new.txt")
            git(worktree, "switch", "-q", "fix/x")

        def stashed(worktree):
            (worktree / "a.txt").write_text("only here\n")
            git(worktree, "stash")

        def tagged(worktree):
            git(worktree, "switch", "-q", "--detach")
            self.commit(worktree, "new.txt")
            git(worktree, "tag", "keep-me")
            git(worktree, "switch", "-q", "fix/x")
        branch = (on_the_branch, "refs/heads/fix/x", "new.txt")
        for n, ((make, ref, name), where) in enumerate((
                (branch, "task"), ((on_another_branch, "refs/heads/other", "new.txt"), "task"),
                ((stashed, "refs/stash", "a.txt"), "task"), ((tagged, "refs/tags/keep-me", "new.txt"), "task"),
                (branch, "work area under an earlier base"), (branch, "other task"),
                (branch, "other task's work area"))):
            with self.subTest(make.__name__, bare_repository_in=where):
                task_dir, elsewhere = self.aged_task(f"{n:016x}"), where.startswith("other")
                holder = self.aged_task(f"f{n:015x}") if elsewhere else task_dir
                tree = holder / "scratch"
                if "work area" in where:
                    base = self.work if elsewhere else self.tmp / "earlier"
                    tree = base / holder.name / "1"
                    record = json.loads((holder / "task.json").read_text())
                    record["attempts"] = [{"number": 1, "execution_context": {"work_root": str(tree)}}]
                    (holder / "task.json").write_text(json.dumps(record))
                bare, worktree = tree / "repo.git", task_dir / "out" / "wt"
                bare.parent.mkdir(parents=True)
                self.bare_with_worktree(bare, worktree)
                make(worktree)
                self.age_all(bare, worktree)
                runs = [self.run_prune("--terminal", "--apply") for _ in range(1 + elsewhere)]
                # Another task may come first; its bare repository then waits for the worktree to go.
                self.assertEqual([sum(r[k] for r in runs) for k in ("deleted", "trees_deleted", "errors")],
                                 [1, 2, 0], runs)
                self.assertFalse(bare.exists() or worktree.exists())
                bundle = task_dir / "pruned" / "out" / "wt" / "unpushed.bundle"
                self.assertTrue(bundle.exists(), "unpushed work went without being saved")
                self.assertEqual(self.restored(bundle, ref, name), "only here\n")

    def test_worktree_of_a_bare_repository_with_nothing_unsaved_goes_unsaved(self):
        task_dir = self.aged_task()
        (task_dir / "scratch").mkdir()
        self.bare_with_worktree(task_dir / "scratch" / "repo.git", task_dir / "out" / "wt")
        self.age_all(task_dir / "scratch" / "repo.git", task_dir / "out" / "wt")
        dry = self.run_prune(self.id)
        self.assertEqual((dry["repos"], dry["save"], dry["trees"]), (1, 0, 2), dry)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["errors"]), (1, 2, 0), out)
        self.assertFalse((task_dir / "pruned").exists())

    def test_bare_repository_whose_worktree_is_already_gone_goes(self):
        task_dir = self.aged_task()
        (task_dir / "scratch").mkdir()
        bare, worktree = task_dir / "scratch" / "repo.git", self.tmp / "elsewhere"
        self.bare_with_worktree(bare, worktree)
        self.age_all(bare, worktree)
        worktree.rename(self.tmp / "renamed")  # git still lists it until `git worktree prune`
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["trees_kept"], out["errors"]), (1, {}, 0), out)

    def test_worktree_of_a_checkout_leaves_its_branches_to_the_checkout(self):
        task_dir = self.task(self.id)
        main = self.clone(task_dir)
        git(main, "worktree", "add", "-q", "--detach", str(task_dir / "attempt-1" / "wt"))
        self.commit(main, "new.txt")
        out = self.run_prune(self.id, "--apply")
        self.assertEqual(out["kept"], {"unsaved-recent": 1, "shares-kept-repo": 1}, out)

    def test_bare_repository_stays_while_a_worktree_of_it_does(self):
        for n, outside in enumerate((False, True)):
            with self.subTest(outside=outside):
                task_dir = self.aged_task(f"{n:016x}")
                bare = task_dir / "scratch" / "repo.git"
                worktree = self.tmp / "elsewhere" if outside else task_dir / "out" / "wt"
                bare.parent.mkdir()
                self.bare_with_worktree(bare, worktree)
                self.commit(worktree, "new.txt")
                git(bare, "worktree", "lock", str(worktree))  # git refuses to remove it
                self.age_all(bare, worktree)
                for option in ((), ("--apply",)):
                    out = self.run_prune(task_dir.name, *option, ok=outside or not option)
                    self.assertEqual(out["trees_kept"].get("has-worktrees"), 1 if outside or option else None, out)
                self.assertEqual(git(worktree, "show", "HEAD:new.txt"), "only here\n")

    def test_checkouts_and_caches_in_an_evidence_directory_stay(self):
        task_dir = self.aged_task()
        kept = []
        for name in ("evidence", "macos-evidence-1"):
            repo = task_dir / name / "repro"
            git(self.tmp, "clone", "-q", str(self.origin), str(repo))
            kept += [self.write(repo / "result.txt", "untracked evidence\n"),
                     self.write(task_dir / name / "node_modules" / "x.js", "x\n")]
            cache = self.write(task_dir / name / "cache" / "CACHEDIR.TAG", "")
            cache.write_bytes(self.module().CACHEDIR_SIGNATURE)
            kept.append(cache)
            age(task_dir / name, 9)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["kept"], out["errors"]), (0, 0, {}, 0), out)
        self.assertEqual([p for p in kept if not p.exists()], [])

    def test_frozen_inventory_dry_run(self):
        self.aged_task()
        inventory = self.tmp / "inventory"
        inventory.mkdir()
        (inventory / "source-root").write_text("/nonexistent-live-ledger\n")
        old = (datetime.now(timezone.utc) - timedelta(days=9)).timestamp()
        (inventory / (self.id + ".tsv")).write_text(
            f"d\t4096\t8\t{old}\tscratch\n"
            f"f\t5000\t16\t{old}\tscratch/r.md\n"
            f"f\t9\t8\t{old}\ttask.json\n"
            f"d\t4096\t8\t{old}\tclone\n"
            f"d\t4096\t8\t{old}\tclone/.git\n")
        out = self.run_prune("--terminal", "--inventory", str(inventory), "--verbose")
        self.assertEqual((out["trees"], out["tree_bytes"]), (1, 16 * 512), out)
        self.assertEqual(out["trees_kept"], {"holds-checkout": 1})
        self.assertEqual({t["path"] for t in out["results"][0]["trees"]},
                         {f"/nonexistent-live-ledger/{self.id}/{name}" for name in ("scratch", "clone")})
        refused = subprocess.run([sys.executable, str(SCRIPT), "--terminal", "--apply", "--inventory",
                                  str(inventory)], env=self.env, capture_output=True, text=True)
        self.assertEqual(refused.returncode, 2)

    def test_kept_files_are_not_walked_for_checkouts(self):
        if os.geteuid() == 0:
            self.skipTest("root opens every directory")
        task_dir = self.task(self.id)
        repo = self.clone(task_dir)
        beside = self.write(task_dir / "kept-out" / "node_modules" / "x.js", "x\n")
        closed = task_dir / "kept" / "closed"
        closed.mkdir(parents=True)
        closed.chmod(0o000)
        self.addCleanup(closed.chmod, 0o700)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["errors"]), (2, 0), out)
        self.assertFalse(repo.exists() or beside.exists())

    def test_a_borrower_under_either_root_protects_its_source(self):
        for home, away in ((self.root, self.work), (self.work, self.root)):
            with self.subTest(str(home)):
                self.id = ("a" if home == self.root else "b") * 16
                task_dir = self.task(self.id)
                source = self.clone(task_dir, "source")
                borrower = away / ("9" * 16) / "1" / f"borrower-{self.id[0]}"
                borrower.parent.mkdir(parents=True, exist_ok=True)
                git(self.tmp, "clone", "-q", "--shared", str(source), str(borrower))
                out = self.run_prune(self.id, "--apply")
                self.assertEqual(out["kept"], {"alternates-source": 1}, out)
                self.assertTrue(source.exists())
                if home == self.root:
                    borrower.rename(self.tmp / "away")  # gone: the same source may now go
                    self.assertEqual(self.run_prune(self.id, "--apply")["deleted"], 1)


ERRNO_ENOSPC = 28


class TreeRemovalTest(WorkerTreeTest):
    """What remove_trees refuses, and what it leaves on disk when it is refused or killed."""

    ASIDE = ".pruning-20261220T000000Z-scratch"

    def decisions(self, result):
        return [t["decision"] for t in result["trees"]]

    def before_rename(self, action):
        """Patch: action(tree) runs after the tree's survey, just before it is renamed aside."""
        prune, original, done = self.module(), os.rename, []

        def rename(src, dst, **kwargs):
            if not done:
                done.append(src)
                action(Path(src))
            return original(src, dst, **kwargs)
        return mock.patch.object(prune.os, "rename", rename)

    def hold(self, directory):
        """A live process working in directory."""
        holder = subprocess.Popen(["sleep", "60"], cwd=directory)
        self.addCleanup(holder.wait)
        self.addCleanup(holder.kill)

    def test_n1_intent_is_on_disk_before_a_tree_goes(self):
        prune = self.module()
        task_dir = self.aged_task()
        self.write(task_dir / "scratch" / "x.txt", "x\n")
        age(task_dir / "scratch", 9)
        seen = []
        original = prune.shutil.rmtree

        def watched(path, *rest, **kwargs):
            seen.append([json.loads(p.read_text()) for p in task_dir.glob("pruned-*.json")])
            return original(path, *rest, **kwargs)

        prune.shutil.rmtree = watched
        self.addCleanup(setattr, prune.shutil, "rmtree", original)
        result = self.prune_in_process(task_dir)
        self.assertEqual(result["trees_deleted"], [str(task_dir / "scratch")], result)
        self.assertEqual(len(seen), 1)
        self.assertEqual(len(seen[0]), 1, "no prune record existed when the tree was removed")
        self.assertIn(str(task_dir / "scratch"), json.dumps(seen[0][0]))
        final = json.loads(next(task_dir.glob("pruned-*.json")).read_text())
        self.assertEqual(final["trees_deleted"], [str(task_dir / "scratch")])

    def test_n1_failed_final_record_still_reports_the_deletion(self):
        prune = self.module()
        task_dir = self.aged_task()
        self.write(task_dir / "scratch" / "x.txt", "x\n")
        age(task_dir / "scratch", 9)
        removed = []
        original_rmtree, original_write = prune.shutil.rmtree, Path.write_text

        def rmtree(path, *rest, **kwargs):
            removed.append(path)
            return original_rmtree(path, *rest, **kwargs)

        def write_text(path, *rest, **kwargs):
            if "pruned-" in path.name and removed:  # the disk fills after the tree went
                raise OSError(ERRNO_ENOSPC, "No space left on device")
            return original_write(path, *rest, **kwargs)

        prune.shutil.rmtree = rmtree
        Path.write_text = write_text
        self.addCleanup(setattr, prune.shutil, "rmtree", original_rmtree)
        self.addCleanup(setattr, Path, "write_text", original_write)
        result = self.prune_in_process(task_dir)
        Path.write_text = original_write
        self.assertFalse((task_dir / "scratch").exists())
        self.assertEqual(result["trees_deleted"], [str(task_dir / "scratch")], result)
        self.assertTrue(result["errors"], result)
        self.assertEqual(list(task_dir.glob(".*.tmp")), [])

    def test_n3_a_write_by_path_after_the_last_survey_is_not_removed(self):
        prune = self.module()
        task_dir = self.aged_task()
        self.write(task_dir / "scratch" / "x.txt", "x\n")
        age(task_dir / "scratch", 9)
        late = task_dir / "scratch" / "late.txt"
        original = prune.shutil.rmtree

        def writer_first(path, *rest, **kwargs):
            # Another process writes by path between the last survey and the removal.
            late.parent.mkdir(parents=True, exist_ok=True)
            late.write_text("written after the last survey\n")
            return original(path, *rest, **kwargs)

        prune.shutil.rmtree = writer_first
        self.addCleanup(setattr, prune.shutil, "rmtree", original)
        self.prune_in_process(task_dir)
        self.assertTrue(late.exists(), "a write by path went with the tree")
        self.assertEqual(late.read_text(), "written after the last survey\n")
        self.assertEqual(list(task_dir.glob(".pruning-*")), [])

    def test_tree_changed_since_its_survey_is_put_back(self):
        task_dir = self.scratch_task()
        with self.before_rename(lambda tree: (tree / "late.txt").write_text("new work\n")):
            result = self.prune_in_process(task_dir)
        self.assertEqual(self.decisions(result), ["changed-since-inspection"], result)
        self.assertTrue(result["errors"])
        self.assertTrue((task_dir / "scratch" / "late.txt").exists(), "not put back")
        self.assertEqual((task_dir / "scratch" / "late.txt").read_text(), "new work\n")
        self.assertTrue((task_dir / "scratch" / "sub" / "x.txt").exists())

    def test_tree_that_became_unreadable_or_a_link_is_put_back(self):
        if os.geteuid() == 0:
            self.skipTest("root opens every directory")
        away = self.tmp / "away"

        def unreadable(tree):
            (tree / "sub").chmod(0o000)
            self.addCleanup((tree / "sub").chmod, 0o700)

        def linked(tree):
            subprocess.run(["mv", str(tree), str(away)], check=True)
            tree.symlink_to(away)
        for n, change in enumerate((unreadable, linked)):
            with self.subTest(change.__name__):
                task_dir = self.scratch_task(f"{n:016x}")
                with self.before_rename(change):
                    result = self.prune_in_process(task_dir)
                self.assertEqual(self.decisions(result), ["changed-since-inspection"], result)
                self.assertTrue((task_dir / "scratch").exists())
        self.assertEqual((away / "sub" / "x.txt").read_text(), "x\n")

    def test_tree_a_process_works_in_stays(self):
        held = self.scratch_task()
        self.hold(held / "scratch" / "sub")
        self.assertEqual(self.decisions(self.prune_in_process(held)), ["in-use"])
        entered = self.scratch_task("a" * 16)
        with self.before_rename(lambda tree: self.hold(tree / "sub")):
            result = self.prune_in_process(entered)
        self.assertEqual(self.decisions(result), ["changed-since-inspection"], result)
        for task_dir in (held, entered):
            self.assertEqual((task_dir / "scratch" / "sub" / "x.txt").read_text(), "x\n")

    def test_checkouts_stay_when_a_process_works_there_or_the_list_is_unreadable(self):
        prune = self.module()
        held, unknown = self.aged_task(), self.aged_task("a" * 16)
        repos = [self.clone(held), self.clone(unknown)]
        self.hold(repos[0])  # it came after main() looked for busy tasks
        results = [self.prune_in_process(held)]
        with mock.patch.object(prune, "live_cwds", return_value=None):
            results.append(self.prune_in_process(unknown))
        for repo, result in zip(repos, results):
            self.assertEqual(result["deleted"], [])
            self.assertIn("in use at removal time", [e["error"] for e in result["errors"]])
            self.assertTrue((repo / "a.txt").exists())

    def test_a_tree_stays_when_its_checkout_could_not_be_removed(self):
        task_dir = self.scratch_task()
        repo = task_dir / "scratch" / "repo"
        git(self.tmp, "clone", "-q", str(self.origin), str(repo))
        age(task_dir / "scratch", 9)
        with mock.patch.object(self.module(), "remove", lambda *args: "refused"):
            result = self.prune_in_process(task_dir)
        self.assertEqual((result["deleted"], self.decisions(result)), ([], ["holds-checkout"]), result)
        self.assertTrue((repo / "a.txt").exists())

    def test_trees_stay_when_the_process_list_cannot_be_read(self):
        prune = self.module()
        for n, (answers, decision) in enumerate((([set(), None, None], "in-use"),
                                                 ([set(), set(), None], "changed-since-inspection"))):
            with self.subTest(decision):
                task_dir = self.scratch_task(f"{n:016x}")
                with mock.patch.object(prune, "live_cwds", side_effect=answers):
                    result = self.prune_in_process(task_dir)
                self.assertEqual(self.decisions(result), [decision], result)
                self.assertTrue((task_dir / "scratch" / "sub" / "x.txt").exists())

    def test_unreadable_tree_stays(self):
        if os.geteuid() == 0:
            self.skipTest("root opens every directory")
        prune = self.module()
        task_dir = self.scratch_task()
        closed = task_dir / "scratch" / "sub"
        closed.chmod(0o000)
        self.addCleanup(closed.chmod, 0o700)
        with mock.patch.object(prune, "scan", lambda *args: ([], [])):  # find fails on it first
            result = self.prune_in_process(task_dir)
        self.assertEqual(self.decisions(result), ["walk-error"], result)
        self.assertTrue(closed.exists())

    def test_a_tree_with_a_mount_below_is_refused_before_and_after_the_rename(self):
        prune = self.module()
        original = prune.Disk.entries
        for n, (when, decision) in enumerate((("scratch", "refused-by-path-guard"),
                                              (".pruning-", "changed-since-inspection"))):
            with self.subTest(when):
                task_dir = self.scratch_task(f"{n:016x}")

                def mounted(disk, tree, when=when):
                    device = os.lstat(tree).st_dev + (tree.name.startswith(when))
                    return [(*r[:5], device) if r[1] == "d" else r for r in original(disk, tree)]
                # The fingerprint must not be what notices: only the device gate may.
                real = prune.tree_survey
                with mock.patch.object(prune.Disk, "entries", mounted), mock.patch.object(
                        prune, "tree_survey", lambda *a: dict(real(*a), fingerprint="same")):
                    result = self.prune_in_process(task_dir)
                self.assertEqual(self.decisions(result), [decision], result)
                self.assertEqual((task_dir / "scratch" / "sub" / "x.txt").read_text(), "x\n")

    def test_a_tree_that_is_itself_a_mount_is_refused(self):
        prune = self.module()
        task_dir = self.scratch_task()
        entries, lstat = prune.Disk.entries, os.lstat

        def other_device(path, **kwargs):
            st = lstat(path, **kwargs)
            if str(path).endswith("scratch"):
                return os.stat_result((*st[:2], st.st_dev + 1, *st[3:]))
            return st
        with mock.patch.object(prune.os, "lstat", other_device), mock.patch.object(
                prune.Disk, "entries", lambda disk, tree: [(*r[:5], r[5] + 1) for r in entries(disk, tree)]):
            result = self.prune_in_process(task_dir)
        self.assertEqual(self.decisions(result), ["refused-by-path-guard"], result)
        self.assertTrue((task_dir / "scratch" / "sub" / "x.txt").exists())

    def killed(self, patch):
        """Run the CLI in a child that applies patch (source text) first; it must die by SIGKILL."""
        self.settle_blocks()
        code = ("import os, signal, sys\nsys.path.insert(0, sys.argv[1])\nimport prune\n"
                "def die():\n    os.kill(os.getpid(), signal.SIGKILL)\n" + patch +
                "\nsys.argv = ['prune.py', '--terminal', '--apply']\nsys.exit(prune.main())\n")
        result = subprocess.run([sys.executable, "-c", code, str(SCRIPT.parent)], env=self.env,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, -signal.SIGKILL, result.stderr + result.stdout)

    def test_a_killed_removal_is_finished_by_the_next_run(self):
        kills = {"renamed, nothing removed": "prune.shutil.rmtree = lambda *args, **kwargs: die()\n",
                 "partly removed": ("real, gone = os.unlink, []\n"
                                    "def unlink(path, *rest, **kwargs):\n"
                                    "    real(path, *rest, **kwargs)\n"
                                    "    gone.append(path)\n"
                                    "    if len(gone) == 3: die()\n"
                                    "os.unlink = unlink\n")}
        for n, (name, patch) in enumerate(kills.items()):
            with self.subTest(name):
                task_dir = self.aged_task(f"{n:016x}")
                for i in range(6):
                    self.write(task_dir / "scratch" / f"d{i}" / "note.txt", f"{i}\n")
                age(task_dir / "scratch", 9)
                records = self.records(task_dir)
                self.killed(patch)
                aside = list(task_dir.glob(".pruning-*-scratch"))
                self.assertEqual(len(aside), 1, "the kill came before the tree was renamed aside")
                self.assertEqual(len(list(aside[0].rglob("note.txt"))), 6 if n == 0 else 3)
                out = self.run_prune("--terminal", "--apply")
                self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
                self.assertEqual([p.name for p in task_dir.iterdir() if "scratch" in p.name], [])
                self.assertEqual(self.records(task_dir), records)
                before = self.snapshot()
                again = self.run_prune("--terminal", "--apply")
                self.assertEqual((again["trees"], again["trees_deleted"], again["errors"]), (0, 0, 0), again)
                self.assertEqual(self.snapshot(), before)

    def test_a_tree_left_aside_keeps_every_protection(self):
        def changed(tree):
            (tree / "late.txt").write_text("written through an open directory\n")

        def checkout(tree):
            git(self.tmp, "clone", "-q", str(self.origin), str(tree / "repo"))
            (tree / "repo" / "a.txt").write_text("unsaved\n")
            age(tree, 9)
        for n, (change, reason) in enumerate(((changed, "recent-change"), (checkout, "holds-checkout"))):
            with self.subTest(reason):
                task_dir = self.scratch_task(f"{n:016x}")
                aside = (task_dir / "scratch").rename(task_dir / self.ASIDE)
                change(aside)
                out = self.run_prune(task_dir.name, "--apply", "--unsaved-after-days", "30")
                self.assertEqual((out["trees_deleted"], out["trees_kept"]), (0, {reason: 1}), out)
                self.assertTrue((aside / "sub" / "x.txt").exists())
        held = self.scratch_task("a" * 16)
        aside = (held / "scratch").rename(held / self.ASIDE)
        self.hold(aside)
        self.assertEqual(self.run_prune("a" * 16, "--apply")["skipped"], {"busy": 1})
        self.assertTrue((aside / "sub" / "x.txt").exists())

    def test_a_tree_left_aside_stays_while_a_repository_borrows_from_it(self):
        other = self.task("f" * 16, state="running")
        cases = ((["--bare"], self.ASIDE, "before"), (["--bare"], self.ASIDE, "after"),
                 (["--bare"], ".pruning-20261221T000000Z-" + self.ASIDE, "before"), ([], self.ASIDE, "before"))
        for n, (kind, left_as, cloned) in enumerate(cases):
            with self.subTest(kind=kind, left_as=left_as, cloned=cloned):
                task_dir = self.scratch_task(f"{n:016x}")
                tree, aside = task_dir / "scratch", task_dir / left_as
                git(self.tmp, "clone", "-q", *kind, str(self.origin), str(tree / "lib"))
                age(tree, 9)
                if cloned == "after":
                    tree.rename(aside)
                borrower = other / "attempt-1" / f"borrower{n}"
                borrower.parent.mkdir(exist_ok=True)
                git(self.tmp, "clone", "-q", "--shared",
                    str((tree if cloned == "before" else aside) / "lib"), str(borrower))
                if cloned == "before":
                    tree.rename(aside)
                out = self.run_prune(task_dir.name, "--apply")
                self.assertEqual((out["deleted"], out["trees_deleted"]), (0, 0), out)
                self.assertEqual(out["trees_kept"], {"lends-objects": 1}, out)
                if cloned == "before":
                    aside.rename(tree)
                git(borrower, "fsck")  # raises when an object is missing


class BorrowScanTest(PruneTest):
    """The borrowed-object scan finds what the old whole-root find found, without listing plain trees."""

    OLD_FIND = ["find", "{root}", "(", "-name", "node_modules", "-o", "-path", "*/objects/pack",
                "-o", "-path", "*/objects/[0-9a-f][0-9a-f]", ")", "-type", "d", "-prune", "-o",
                "-type", "f", "(", "-path", "*/objects/info/alternates", "-o", "-path", "*.git/config",
                ")", "-print"]

    def borrowed(self, **kwargs):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        return prune.borrowed_object_dirs(self.root, **kwargs)

    def old_files(self):
        argv = [a.format(root=self.root) for a in self.OLD_FIND]
        return set(subprocess.run(argv, capture_output=True, text=True, check=True).stdout.split())

    def new_files(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        seen = []
        real_run = subprocess.run

        def spy(argv, *args, **kwargs):
            if argv[0] == "find":
                seen.append(argv)
            return real_run(argv, *args, **kwargs)

        with mock.patch.object(prune.subprocess, "run", spy):
            prune.borrowed_object_dirs(self.root)
        self.assertEqual(len(seen), 1, seen)
        return set(real_run(seen[0], capture_output=True, text=True, check=True).stdout.split())

    def bulk(self, directory, dirs=30, files=10):
        """A large subtree that holds no repository: leaf directories full of files."""
        for n in range(dirs):
            leaf = directory / f"d{n % 5}" / f"leaf{n}"
            leaf.mkdir(parents=True, exist_ok=True)
            for f in range(files):
                (leaf / f"f{f}.txt").write_text("x\n")

    def lend(self, task_dir, where, source=None):
        source = source or self.clone(task_dir, "checkout")
        borrower = task_dir / "attempt-1" / where
        borrower.parent.mkdir(parents=True, exist_ok=True)
        git(self.tmp, "clone", "-q", "--shared", str(source), str(borrower))
        return source, borrower

    def objects(self, source):
        return (source / ".git" / "objects").resolve()

    def test_large_plain_subtree_is_not_listed(self):
        if os.geteuid() == 0:
            self.skipTest("root opens every directory")
        task_dir = self.task("a" * 16)
        source, _ = self.lend(task_dir, "shared")
        plain = self.task("b" * 16, state="running") / "attempt-1" / "plain-copy"
        self.bulk(plain)
        leaves = [d for d in plain.glob("*/leaf*")]
        for leaf in leaves:
            leaf.chmod(0o000)  # opening one fails; the old find stopped on it
        self.addCleanup(lambda: [leaf.chmod(0o700) for leaf in leaves])
        self.assertEqual(self.borrowed(), {self.objects(source): "alternates-source"})
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["kept"].get("alternates-source"), 1, out)

    def test_same_files_as_the_old_find_on_a_mixed_root(self):
        task_dir = self.task("a" * 16)
        source, _ = self.lend(task_dir, "shared")
        self.lend(task_dir, "a/b/c/d/e/f/g/h/deep", source)  # (a) no depth limit
        nested_parent = self.clone(task_dir, "outer")
        git(self.tmp, "clone", "-q", "--shared", str(source), str(nested_parent / "inner"))  # (b)
        bare = task_dir / "attempt-1" / "mirror.git"
        git(self.tmp, "clone", "-q", "--shared", "--bare", str(source), str(bare))
        parent = task_dir / "attempt-1" / "parent"
        git(self.tmp, "init", "-q", str(parent))
        git(self.tmp, "clone", "-q", "--shared", "--bare", str(source), str(parent / ".git" / "modules" / "sub"))
        self.bulk(task_dir / "attempt-1" / "plain-copy")
        old = self.old_files()
        self.assertGreaterEqual(len(old), 5, old)
        self.assertEqual(self.new_files(), old)
        self.assertEqual(self.borrowed(), {self.objects(source): "alternates-source"})

    def test_clone_far_below_the_root_still_protects_its_source(self):
        task_dir = self.task("a" * 16)
        source, _ = self.lend(task_dir, "a/b/c/d/e/f/g/h/i/deep")
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["kept"].get("alternates-source"), 1, out)
        self.assertTrue(source.exists())

    def test_clone_nested_in_another_work_tree_still_protects_its_source(self):
        task_dir = self.task("a" * 16)
        source = self.clone(task_dir, "checkout")
        outer = self.clone(task_dir, "outer")
        (outer / "vendor").mkdir()
        git(self.tmp, "clone", "-q", "--shared", str(source), str(outer / "vendor" / "inner"))
        self.assertEqual(self.borrowed(), {self.objects(source): "alternates-source"})
        out = self.run_prune("a" * 16, "--apply")
        self.assertEqual(out["kept"].get("alternates-source"), 1, out)
        self.assertTrue(source.exists())

    def test_unreadable_directory_that_may_hold_a_clone_refuses_the_prune(self):
        if os.geteuid() == 0:
            self.skipTest("root opens every directory")
        task_dir = self.task("a" * 16)
        source, _ = self.lend(task_dir, "shared")
        other = self.task("b" * 16, state="running") / "attempt-1" / "closed"
        (other / "sub").mkdir(parents=True)  # has a subdirectory, so it is listed
        other.chmod(0o000)
        self.addCleanup(other.chmod, 0o700)
        self.assertIsNone(self.borrowed())
        out = self.run_prune("a" * 16, "--apply", ok=False)
        self.assertEqual(out["status"], "error", out)
        self.assertTrue(source.exists())

    def test_prune_is_not_used_where_link_counts_do_not_count_subdirectories(self):
        if os.geteuid() == 0:
            self.skipTest("root opens every directory")
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        task_dir = self.task("a" * 16)
        self.lend(task_dir, "shared")
        leaf = task_dir / "attempt-1" / "plain" / "leaf"
        leaf.mkdir(parents=True)
        leaf.chmod(0o000)
        self.addCleanup(leaf.chmod, 0o700)
        with mock.patch.object(prune, "counts_subdirectories", lambda root: False):
            self.assertIsNone(prune.borrowed_object_dirs(self.root))
        self.assertIsNotNone(prune.borrowed_object_dirs(self.root))
        self.assertTrue(prune.counts_subdirectories(self.root))

    def test_submodule_alternates_source_stays(self):
        task_dir = self.task("a" * 16)
        source = self.clone(task_dir, "checkout")
        parent = task_dir / "attempt-1" / "parent"
        git(self.tmp, "init", "-q", str(parent))
        git(self.tmp, "clone", "-q", "--shared", "--bare", str(source), str(parent / ".git" / "modules" / "sub"))
        self.assertEqual(self.borrowed(), {self.objects(source): "alternates-source"})

    def test_bare_repository_without_a_git_suffix_is_found(self):
        task_dir = self.task("a" * 16)
        source = self.clone(task_dir, "checkout")
        git(self.tmp, "clone", "-q", "--shared", "--bare", str(source), str(task_dir / "attempt-1" / "mirror"))
        self.assertEqual(self.borrowed(), {self.objects(source): "alternates-source"})

    def test_bare_promisor_borrower_is_found(self):
        task_dir = self.task("a" * 16)
        source = self.clone(task_dir, "checkout")
        git(source, "config", "uploadpack.allowFilter", "true")
        partial = self.root / ("d" * 16) / "attempt-1" / "partial.git"
        self.task("d" * 16)
        git(self.tmp, "clone", "-q", "--bare", "--filter=blob:none", f"file://{source}", str(partial))
        self.assertEqual(self.borrowed().get(self.objects(source)), "promisor-source")


for _name in dir(PruneTest):
    if _name.startswith("test_") and _name not in BorrowScanTest.__dict__:
        setattr(BorrowScanTest, _name, None)


# TreeRemovalTest reuses WorkerTreeTest's fixtures, not its tests.
for _name in dir(WorkerTreeTest):
    if _name.startswith("test_") and _name not in TreeRemovalTest.__dict__:
        setattr(TreeRemovalTest, _name, None)


if __name__ == "__main__":
    unittest.main()
