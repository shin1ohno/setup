"""Exercise prune.py against real git checkouts in a throwaway state directory."""

from datetime import datetime, timedelta, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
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
        self.env = dict(GIT_ENV, COS_STATE_DIR=str(self.root))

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
    """Worker trees of tasks terminal for seven days, and the files their records cite."""

    def setUp(self):
        super().setUp()
        self.work = self.tmp / "work"
        self.env["COS_WORK_ROOT"] = str(self.work)
        self.id = "e" * 16

    def write(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def cited_fixture(self, ended_days_ago=8):
        """A task whose records cite files in its worker trees in every supported form."""
        task_dir = self.task(self.id, ended_days_ago=ended_days_ago)
        work = self.work / self.id / "1"
        record = json.loads((task_dir / "task.json").read_text())
        record["attempts"] = [{"number": 1, "execution_context": {"work_root": str(work)}}]
        evidence = self.write(task_dir / "evidence" / "out.txt", "history evidence\n")
        check = self.write(work / "checks" / "check.log", "check output\n")
        record["history"][-1]["evidence"] = [str(evidence)]
        record["attempts"][0]["checks"] = [{"id": "c1", "file": str(check)}]
        (task_dir / "task.json").write_text(json.dumps(record))
        report = self.write(task_dir / "scratch" / "report.md",
                            "Ran it; see notes/run.log:12 and the table.\n")
        log = self.write(task_dir / "scratch" / "notes" / "run.log", "transitively cited\n")
        data = self.write(task_dir / "tmp" / "data.csv", "a,b\n1,2\n")
        answer = self.write(task_dir / "probe" / "answer.txt", "inbox cited\n")
        artifact = self.write(work / "out" / "artifact.json", "{\"ok\": true}\n")
        self.write(task_dir / "scratch" / "junk.bin", "uncited\n" * 100)
        self.write(work / "scratch" / "junk.txt", "uncited\n")
        (task_dir / "envelope-1.json").write_text(json.dumps(
            {"artifacts": [str(report), str(artifact)], "criteria": [{"evidence": str(artifact)}]}))
        (task_dir / "report-1.md").write_text(f"Numbers from `{data}:2-3`.\n")
        self.write(task_dir / "inbox" / "1-a.json", json.dumps({"text": f"answer in {answer}"}))
        for tree in (task_dir / "scratch", task_dir / "tmp", task_dir / "probe",
                     task_dir / "evidence", work):
            age(tree, ended_days_ago + 1)
        cited = {p: p.read_bytes() for p in (evidence, check, report, log, data, answer, artifact)}
        return task_dir, cited

    def assert_cited_survive(self, task_dir, cited):
        """Every cited file is still in place, or kept with its size and sha256 in the manifest."""
        manifest = task_dir / "kept" / "manifest.json"
        files = json.loads(manifest.read_text())["files"] if manifest.exists() else {}
        for path, content in cited.items():
            if path.exists():
                self.assertEqual(path.read_bytes(), content, path)
                continue
            entry = files.get(str(path))
            self.assertIsNotNone(entry, f"cited file lost: {path}")
            self.assertEqual(Path(entry["kept"]).read_bytes(), content, path)
            self.assertTrue(Path(entry["kept"]).is_relative_to(task_dir / "kept"), entry)
            self.assertEqual((entry["size"], entry["sha256"]),
                             (len(content), hashlib.sha256(content).hexdigest()), path)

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

    def test_aged_trees_go_after_every_cited_file_is_kept(self):
        task_dir, cited = self.cited_fixture()
        # Without the small-file safeguard, so the kept set is exactly what records cite.
        out = self.run_prune(self.id, "--apply", "--keep-small-bytes", "0")
        self.assertEqual((out["trees_deleted"], out["errors"]), (5, 0), out)
        for gone in ("scratch", "tmp", "probe", "evidence"):
            self.assertFalse((task_dir / gone).exists(), gone)
        self.assertFalse((self.work / self.id).exists(), "the emptied work area stays")
        self.assert_cited_survive(task_dir, cited)
        kept = json.loads((task_dir / "kept" / "manifest.json").read_text())["files"]
        self.assertEqual(sorted(kept), sorted(str(p) for p in cited))
        self.assertFalse(any("junk" in path for path in kept))
        for record in ("task.json", "report-1.md", "envelope-1.json", "inbox/1-a.json"):
            self.assertTrue((task_dir / record).is_file(), record)
        self.assertEqual(len(list(task_dir.glob("pruned-*.json"))), 1)

    def test_file_another_task_or_the_root_cites_is_kept(self):
        task_dir = self.task(self.id, ended_days_ago=8)
        by_review = self.write(task_dir / "build" / "result.txt", "cited by a review task\n")
        by_root = self.write(task_dir / "build" / "measure.json", "{}\n")
        nested = self.write(task_dir / "build" / "nested.txt", "cited from a root folder\n")
        age(task_dir / "build", 9)
        review = self.task("f" * 16, state="running")
        (review / "review-1.md").write_text(f"The build printed `{by_review}:1`.\n")
        # The same citation from a root file and a task record (owners None and a task ID).
        (self.root / "design.md").write_text(f"Sizes from {by_root}; see `{by_review}:1`.\n")
        self.write(self.root / "controller-notes" / "n.md", f"see {nested}\n")
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assert_cited_survive(task_dir, {by_review: b"cited by a review task\n",
                                             by_root: b"{}\n", nested: b"cited from a root folder\n"})

    def test_citations_with_trailing_text_and_through_another_tasks_tree_are_kept(self):
        task_dir = self.task(self.id, ended_days_ago=8)
        backtrace = self.write(task_dir / "build" / "recipe.rb", "raise\n")
        wide = self.write(task_dir / "build" / "count.py", "print(1)\n")
        deep = self.write(task_dir / "build" / "deep.txt", "named only by another task's tree\n")
        joined = self.write(task_dir / "build" / "smoke.log", "smoke\n")
        escaped = self.write(task_dir / "build" / "receipts.json", "{}\n")
        age(task_dir / "build", 9)
        (task_dir / "report-1.md").write_text(
            f"Errno::ENOENT location={backtrace}:212:in `block'\n数え方: `count.py`（{wide}）。\n"
            f"ログ: {backtrace}、{joined}、\n")
        (task_dir / "probes.json").write_text(json.dumps({"out": json.dumps({"file": str(escaped)})}))
        review = self.task("f" * 16, state="running")
        self.write(review / "evidence" / "index.md", f"input: {deep}\n")
        second = self.write(task_dir / "build" / "second.log", "named second in a joined list\n")
        age(task_dir / "build", 9)
        (review / "review-1.md").write_text(f"See {review / 'evidence' / 'index.md'}.\n"
                                            f"ログ: {backtrace}、{second}、\n")
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assert_cited_survive(task_dir, {backtrace: b"raise\n", wide: b"print(1)\n",
                                             joined: b"smoke\n", escaped: b"{}\n",
                                             second: b"named second in a joined list\n",
                                             deep: b"named only by another task's tree\n"})

    def test_long_word_runs_and_binary_records_stay_fast(self):
        task_dir = self.task(self.id, ended_days_ago=8)
        cited = self.write(task_dir / "build" / "out.txt", "kept\n")
        age(task_dir / "build", 9)
        (task_dir / "dump.log").write_text("A" * 150000 + f" {cited}" + "あ" * 50000 + "x\n"
                                           + f"{cited}" + ":9" * 200000 + "\n")
        (task_dir / "blob.txt").write_bytes(b"\0" + b"B" * 150000)
        started = time.monotonic()
        out = self.run_prune(self.id, "--apply")
        self.assertLess(time.monotonic() - started, 30)
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assert_cited_survive(task_dir, {cited: b"kept\n"})

    def test_failed_citation_index_keeps_every_tree_and_is_built_once(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        dirs = [self.task(t, ended_days_ago=8) for t in ("c" * 16, "d" * 16)]
        for task_dir in dirs:
            self.write(task_dir / "scratch" / "x.txt", "x\n")
            age(task_dir / "scratch", 9)
        calls = []

        def broken(index):
            calls.append(1)
            raise ValueError("unreadable root")
        original = prune.CrossCitations.build
        prune.CrossCitations.build = broken
        self.addCleanup(setattr, prune.CrossCitations, "build", original)
        args = type("Args", (), {"apply": True, "unsaved_after_days": 7, "trees_after_days": 7})()
        external = prune.CrossCitations(self.root, prune.Disk())
        for task_dir in dirs:
            task = json.loads((task_dir / "task.json").read_text())
            result = prune.guarded(task_dir, task, args, self.root, datetime.now(timezone.utc), {},
                                   prune.Disk(), external)
            self.assertTrue(result["errors"], result)
            self.assertTrue((task_dir / "scratch" / "x.txt").exists())
        self.assertEqual(len(calls), 1)

    def test_conservation_check_fails_when_a_cited_file_is_lost(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        task_dir, cited = self.cited_fixture()
        original = prune.keep_cited
        prune.keep_cited = lambda *args: set()  # a prune that forgets to keep cited files
        self.addCleanup(setattr, prune, "keep_cited", original)
        args = type("Args", (), {"apply": True, "unsaved_after_days": 7, "trees_after_days": 7})()
        task = json.loads((task_dir / "task.json").read_text())
        prune.prune_task(task_dir, task, args, self.root, datetime.now(timezone.utc), {})
        self.assertFalse((task_dir / "scratch").exists(), "the negative control removed nothing")
        with self.assertRaisesRegex(AssertionError, "cited file lost"):
            self.assert_cited_survive(task_dir, cited)

    def test_dry_run_reports_reclaimable_bytes_and_changes_nothing(self):
        task_dir, cited = self.cited_fixture()
        before = self.snapshot()
        out = self.run_prune("--terminal")
        self.assertEqual((out["trees"], out["cited_files"], out["trees_deleted"]), (5, 7, 0))
        self.assertGreater(out["tree_bytes"], 0)
        self.assertEqual(self.snapshot(), before)

    def test_second_run_is_a_no_op(self):
        task_dir, cited = self.cited_fixture()
        self.run_prune("--terminal", "--apply")
        before = self.snapshot()
        out = self.run_prune("--terminal", "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["errors"], out["trees"]),
                         (0, 0, 0, 0), out)
        self.assertEqual(self.snapshot(), before)
        self.assert_cited_survive(task_dir, cited)

    def test_tree_changed_since_inspection_is_kept(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        task_dir, cited = self.cited_fixture()
        original = prune.keep_cited
        late = task_dir / "scratch" / "written-after-inspection.txt"

        def keep_then_write(targets, *rest):
            failed = original(targets, *rest)
            if task_dir / "scratch" in targets:  # after the trees' survey, before removal
                late.write_text("new work\n")
            return failed

        prune.keep_cited = keep_then_write
        self.addCleanup(setattr, prune, "keep_cited", original)
        args = type("Args", (), {"apply": True, "unsaved_after_days": 7, "trees_after_days": 7})()
        task = json.loads((task_dir / "task.json").read_text())
        result = prune.prune_task(task_dir, task, args, self.root, datetime.now(timezone.utc), {})
        self.assertEqual(late.read_text(), "new work\n")
        self.assertTrue((task_dir / "scratch" / "junk.bin").exists())
        self.assertIn({"path": str(task_dir / "scratch"), "error": "changed since inspection"},
                      result["errors"])
        self.assert_cited_survive(task_dir, cited)

    def test_copy_that_does_not_match_its_sha256_keeps_the_tree(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        task_dir, cited = self.cited_fixture()
        original = prune.shutil.copyfile

        def corrupt(src, dst, **kwargs):
            result = original(src, dst, **kwargs)
            if Path(src).name == "report.md":
                Path(dst).write_text("bytes lost in the copy\n")
            return result

        prune.shutil.copyfile = corrupt
        self.addCleanup(setattr, prune.shutil, "copyfile", original)
        args = type("Args", (), {"apply": True, "unsaved_after_days": 7, "trees_after_days": 7})()
        task = json.loads((task_dir / "task.json").read_text())
        result = prune.prune_task(task_dir, task, args, self.root, datetime.now(timezone.utc), {})
        report = task_dir / "scratch" / "report.md"
        self.assertEqual(report.read_bytes(), cited[report])
        self.assertTrue((task_dir / "scratch" / "junk.bin").exists())
        self.assertTrue(any(e["path"] == str(task_dir / "scratch")
                            and e["error"].startswith("keeping cited files") for e in result["errors"]))
        self.assert_cited_survive(task_dir, cited)

    def test_recent_live_and_non_terminal_tasks_keep_their_trees(self):
        recent, _ = self.cited_fixture(ended_days_ago=6)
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
        task_dir, _ = self.cited_fixture()
        self.write(task_dir / "tmp" / "fresh.txt", "written today\n")
        out = self.run_prune(self.id, "--apply")
        self.assertEqual(out["trees_kept"], {"recent-change": 1})
        self.assertTrue((task_dir / "tmp" / "data.csv").exists())

    def test_record_directories_stay(self):
        task_dir = self.task(self.id, ended_days_ago=8)
        records = [self.write(task_dir / name / "r.json", "{}\n") for name in
                   ("inbox", "placement-1", "placement-retired-1", "plan-agent-1", "plan-3",
                    "transcripts", "controller-evidence", "pruned", "kept")]
        for record in records:
            age(record.parent, 20)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees"], out["trees_deleted"]), (0, 0), out)
        for record in records:
            self.assertTrue(record.exists(), record)

    def test_clean_checkout_goes_and_keeps_its_cited_file(self):
        task_dir = self.task(self.id)
        repo = self.clone(task_dir)
        (task_dir / "envelope-1.json").write_text(json.dumps({"artifacts": [str(repo / "a.txt")]}))
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["errors"]), (1, 0), out)
        self.assertFalse(repo.exists())
        self.assert_cited_survive(task_dir, {repo / "a.txt": b"one\n"})

    def test_work_root_checkout_and_scratch_are_reclaimed(self):
        task_dir, cited = self.cited_fixture()
        work = self.work / self.id / "1"
        clone = work / "repo"
        git(self.tmp, "clone", "-q", str(self.origin), str(clone))
        age(work, 9)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["errors"]), (1, 5, 0), out)
        self.assertFalse(work.exists())
        self.assert_cited_survive(task_dir, cited)

    def test_frozen_inventory_dry_run(self):
        live = Path("/nonexistent-live-ledger")
        task_dir = self.task(self.id, ended_days_ago=8)
        (task_dir / "envelope-1.json").write_text(json.dumps(
            {"artifacts": [str(live / self.id / "scratch" / "r.md")]}))
        inventory = self.tmp / "inventory"
        inventory.mkdir()
        (inventory / "source-root").write_text(str(live) + "\n")
        old = (datetime.now(timezone.utc) - timedelta(days=9)).timestamp()
        (inventory / (self.id + ".tsv")).write_text(
            f"d\t4096\t8\t{old}\tscratch\n"
            f"f\t5000\t16\t{old}\tscratch/r.md\n"
            f"f\t9\t8\t{old}\ttask.json\n"
            f"d\t4096\t8\t{old}\tclone\n"
            f"d\t4096\t8\t{old}\tclone/.git\n")
        out = self.run_prune("--terminal", "--inventory", str(inventory), "--verbose")
        self.assertEqual((out["trees"], out["tree_bytes"], out["cited_files"]), (1, 16 * 512, 1), out)
        self.assertEqual(out["trees_kept"], {"holds-checkout": 1})
        self.assertEqual(list(out["results"][0]["cited"]), [str(live / self.id / "scratch" / "r.md")])
        refused = subprocess.run([sys.executable, str(SCRIPT), "--terminal", "--apply", "--inventory",
                                  str(inventory)], env=self.env, capture_output=True, text=True)
        self.assertEqual(refused.returncode, 2)


ERRNO_ENOSPC = 28
BIG = 1024 * 1024 + 1  # one byte over the safeguard, so only a citation can keep the file


class ReviewFindingsTest(WorkerTreeTest):
    """Citation forms and failure paths from the review of PR #1435 (B1-B5, N1-N3).

    Each cited file is over 1 MiB, so the small-file safeguard cannot keep it: it
    survives only if prune reads the citation. Run with the default options.
    """

    def run_prune(self, *args, ok=True):
        self.settle_blocks()
        return super().run_prune(*args, ok=ok)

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

    def big(self, path, tag):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(tag.encode() + b"\n" + b"x" * BIG)
        return path

    def aged_task(self, task_id=None, **kwargs):
        return self.task(task_id or self.id, ended_days_ago=8, **kwargs)

    def survive(self, task_dir, *paths):
        self.assert_cited_survive(task_dir, {p: p.read_bytes() for p in paths})

    def module(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import prune
        return prune

    def args(self):
        return type("Args", (), {"apply": True, "unsaved_after_days": 7, "trees_after_days": 7})()

    def test_b1_relative_paths_joined_by_full_width_punctuation(self):
        task_dir = self.aged_task()
        first = self.big(task_dir / "evidence" / "hub_hit.txt", "first")
        second = self.big(task_dir / "evidence" / "docs_features.txt", "second")
        third = self.big(task_dir / "logs" / "clippy.log", "third")
        age(task_dir / "evidence", 9)
        age(task_dir / "logs", 9)
        (task_dir / "plan-1.md").write_text(
            "根拠（evidence/hub_hit.txt、evidence/docs_features.txt の 1 行目）。"
            "ログは logs/clippy.log。\n")
        cited = {p: p.read_bytes() for p in (first, second, third)}
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (2, 0), out)
        self.assert_cited_survive(task_dir, cited)

    def test_b1_paths_joined_by_a_json_unicode_escape(self):
        task_dir = self.aged_task()
        first = self.big(task_dir / "build" / "a.json", "a")
        second = self.big(task_dir / "build" / "b.json", "b")
        third = self.big(task_dir / "build" / "c.txt", "c")
        age(task_dir / "build", 9)
        # json.dumps escapes the full-width comma as \u3001 (ensure_ascii is the default).
        (task_dir / "envelope-1.json").write_text(json.dumps(
            {"summary": f"結果は {first}、{second} です", "notes": "build/a.json、build/c.txt"}))
        self.assertIn("\\u3001/", (task_dir / "envelope-1.json").read_text())
        cited = {p: p.read_bytes() for p in (first, second, third)}
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assert_cited_survive(task_dir, cited)

    def test_b2_bare_names_in_a_cited_in_tree_file_resolve_next_to_it(self):
        task_dir = self.aged_task()
        index = self.write(task_dir / "evidence" / "attempt-2" / "index.md",
                           "実行番号と試行は `ci-attempt.json` にあります。\n"
                           "- [ログ](cargo-clippy.log)\n- rereview.md と sdk-pr-13.json\n")
        names = [self.big(index.parent / n, n) for n in
                 ("ci-attempt.json", "cargo-clippy.log", "rereview.md", "sdk-pr-13.json")]
        age(task_dir / "evidence", 9)
        (task_dir / "report-1.md").write_text(f"Evidence index: {index}\n")
        cited = {p: p.read_bytes() for p in [index, *names]}
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assert_cited_survive(task_dir, cited)

    def test_b3_definitions_and_variables_name_files(self):
        task_dir = self.aged_task()
        work = self.work / self.id / "1"
        record = json.loads((task_dir / "task.json").read_text())
        record["attempts"] = [{"number": 1, "execution_context": {"work_root": str(work)}}]
        (task_dir / "task.json").write_text(json.dumps(record))
        abbreviated = self.big(task_dir / "checks" / "test_prune.txt", "T/")
        braced = self.big(task_dir / "checks" / "braced.txt", "${T}/")
        state = self.big(task_dir / "checks" / "state.txt", "$COS_STATE_DIR/")
        home = self.big(task_dir / "checks" / "home.txt", "$HOME/")
        worker = self.big(work / "out" / "x4.txt", "$COS_WORK_DIR/")
        age(task_dir / "checks", 9)
        age(work, 9)
        home_form = "$HOME/" + str(home.relative_to(self.tmp))
        (task_dir / "report.md").write_text(
            f"Paths are relative to T unless absolute. T = {task_dir}.\n"
            "- tests: T/checks/test_prune.txt\n- ${T}/checks/braced.txt\n"
            f"- $COS_STATE_DIR/{self.id}/checks/state.txt\n- {home_form}\n")
        (task_dir / "envelope-1.json").write_text(json.dumps({"summary": "and $COS_WORK_DIR/out/x4.txt"}))
        self.env["HOME"] = str(self.tmp)  # only prune's own process; $HOME/... then names home
        cited = {p: p.read_bytes() for p in (abbreviated, braced, state, home, worker)}
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (2, 0), out)
        self.assert_cited_survive(task_dir, cited)

    def test_b4_other_tasks_name_work_root_files_and_relative_chains(self):
        task_dir = self.aged_task()
        work = self.work / self.id / "1"
        record = json.loads((task_dir / "task.json").read_text())
        record["attempts"] = [{"number": 1, "execution_context": {"work_root": str(work)}}]
        (task_dir / "task.json").write_text(json.dumps(record))
        by_brief = self.big(work / "out" / "x1.txt", "x1")
        by_root = self.big(work / "out" / "x3.txt", "x3")
        by_chain = self.big(task_dir / "checks" / "lxc-housekeeping.txt", "chain")
        age(work, 9)
        age(task_dir / "checks", 9)
        later = self.task("b" * 16, state="running")
        (later / "brief-1.md").write_text(f"Existing work / previous attempt: {by_brief}\n")
        (self.root / "overnight-notes.md").write_text(f"see {by_root}\n")
        attribution = self.task("c" * 16, state="running")
        self.write(attribution / "attrib" / "transcript-evidence.txt", f"ran {by_chain}\n")
        (attribution / "attribution-report.md").write_text("Evidence: attrib/transcript-evidence.txt\n")
        cited = {p: p.read_bytes() for p in (by_brief, by_root, by_chain)}
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (2, 0), out)
        self.assert_cited_survive(task_dir, cited)

    def test_b5_records_read_whatever_their_suffix_size_or_directory(self):
        task_dir = self.aged_task()
        files = {name: self.big(task_dir / "scratch" / f"{name}.txt", name) for name in
                 ("plan_dir", "controller_dir", "jsonl", "large_log", "nul", "markdown",
                  "root_nested", "root_worktree")}
        age(task_dir / "scratch", 9)
        self.write(task_dir / "plan-agent-1" / "review-envelope.json",
                   json.dumps({"artifacts": [str(files["plan_dir"])]}))
        self.write(task_dir / "controller-checks" / "check-1.txt", f"evidence {files['controller_dir']}\n")
        (task_dir / "events.jsonl").write_text(json.dumps({"artifact": str(files["jsonl"])}) + "\n")
        (task_dir / "big.log").write_text("filler line\n" * 800000 + f"final {files['large_log']}\n")
        self.assertGreater((task_dir / "big.log").stat().st_size, 8 * 1024 * 1024)
        (task_dir / "notes.txt").write_bytes(b"\0header\n" + f"see {files['nul']}\n".encode())
        (task_dir / "report.markdown").write_text(f"see {files['markdown']}\n")
        self.write(self.root / "designs" / "x" / "design.md", f"evidence {files['root_nested']}\n")
        self.write(self.root / "worktrees" / ("b" * 16) / "REPORT.md", f"evidence {files['root_worktree']}\n")
        cited = {p: p.read_bytes() for p in files.values()}
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assert_cited_survive(task_dir, cited)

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
        task = json.loads((task_dir / "task.json").read_text())
        result = prune.guarded(task_dir, task, self.args(), self.root, datetime.now(timezone.utc), {})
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
        task = json.loads((task_dir / "task.json").read_text())
        result = prune.guarded(task_dir, task, self.args(), self.root, datetime.now(timezone.utc), {})
        Path.write_text = original_write
        self.assertFalse((task_dir / "scratch").exists())
        self.assertEqual(result["trees_deleted"], [str(task_dir / "scratch")], result)
        self.assertTrue(result["errors"], result)
        self.assertEqual(list(task_dir.glob(".*.tmp")), [])

    def test_n2_failed_copy_leaves_no_partial_file(self):
        prune = self.module()
        task_dir = self.aged_task()
        cited = self.write(task_dir / "scratch" / "bad.txt", "copy fails\n")
        (task_dir / "envelope-1.json").write_text(json.dumps({"artifacts": [str(cited)]}))
        age(task_dir / "scratch", 9)
        original = prune.shutil.copyfile

        def full_disk(src, dst, *rest, **kwargs):
            with open(dst, "wb") as handle:
                handle.write(b"co")
            raise OSError(ERRNO_ENOSPC, "No space left on device")

        prune.shutil.copyfile = full_disk
        self.addCleanup(setattr, prune.shutil, "copyfile", original)
        task = json.loads((task_dir / "task.json").read_text())
        prune.guarded(task_dir, task, self.args(), self.root, datetime.now(timezone.utc), {})
        self.assertEqual(cited.read_text(), "copy fails\n")
        self.assertEqual([p for p in (task_dir / "kept").rglob("*") if p.name.endswith(".tmp")], [])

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
        task = json.loads((task_dir / "task.json").read_text())
        prune.guarded(task_dir, task, self.args(), self.root, datetime.now(timezone.utc), {})
        self.assertEqual(late.read_text(), "written after the last survey\n")
        self.assertEqual(list(task_dir.glob(".pruning-*")), [])

    def test_small_files_in_a_tree_are_kept_without_a_citation(self):
        task_dir = self.aged_task()
        small = self.write(task_dir / "scratch" / "deep" / "notes.md", "uncited but small\n")
        edge = task_dir / "scratch" / "edge.bin"
        edge.write_bytes(b"e" * (1024 * 1024))
        large = self.big(task_dir / "scratch" / "large.bin", "uncited and large")
        # (A tree holding .git is a checkout and stays; node_modules goes first as a cache.)
        internals = [self.write(task_dir / "scratch" / d / "f.txt", "regenerable\n")
                     for d in ("node_modules", "target", "sub/target")]
        age(task_dir / "scratch", 9)
        dry = self.run_prune(self.id)
        self.assertEqual((dry["small_files"], dry["small_bytes"]),
                         (2, len(small.read_bytes()) + 1024 * 1024), dry)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assert_cited_survive(task_dir, {small: b"uncited but small\n", edge: b"e" * (1024 * 1024)})
        kept = json.loads((task_dir / "kept" / "manifest.json").read_text())["files"]
        self.assertNotIn(str(large), kept)
        for path in internals:
            self.assertNotIn(str(path), kept)
        self.assertTrue(kept[str(small)]["cited_by"].startswith("small-file safeguard"))

    def test_small_file_safeguard_can_be_turned_off(self):
        task_dir = self.aged_task()
        small = self.write(task_dir / "scratch" / "notes.md", "uncited\n")
        age(task_dir / "scratch", 9)
        out = self.run_prune(self.id, "--apply", "--keep-small-bytes", "0")
        self.assertEqual((out["trees_deleted"], out["small_files"]), (1, 0), out)
        self.assertFalse(small.exists())
        self.assertFalse((task_dir / "kept" / "manifest.json").exists())

    def test_absolute_path_after_many_joins_in_one_token_is_kept(self):
        # Re-review B1: a relative path in a Japanese sentence runs to the next space as one
        # token, and every `あa` adds a split point before an ASCII word. The cap on those
        # split points must not drop the absolute path that follows them.
        task_dir = self.aged_task()
        cited = {}
        for joins in (10, 40):
            big = self.big(task_dir / "scratch" / f"big-{joins}.bin", f"after {joins} joins")
            (task_dir / f"report-{joins}.md").write_text(
                "see evidence/a.txt" + "あa" * joins + "は" + str(big) + " です\n")
            cited[big] = big.read_bytes()
        age(task_dir / "scratch", 9)
        out = self.run_prune(self.id, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assert_cited_survive(task_dir, cited)

    def run_logging_reads(self, *args):
        """prune.py's CLI in a child process that logs each file Disk.text reads."""
        self.settle_blocks()
        log = self.tmp / f"reads-{time.monotonic_ns()}.txt"
        code = ("import sys\nsys.path.insert(0, sys.argv[1])\nimport prune\n"
                "text, log = prune.Disk.text, sys.argv[2]\n"
                "def logged(self, path, *rest):\n"
                "    with open(log, 'a') as out:\n"
                "        out.write(str(path) + '\\n')\n"
                "    return text(self, path, *rest)\n"
                "prune.Disk.text = logged\n"
                "sys.argv = ['prune.py'] + sys.argv[3:]\n"
                "sys.exit(prune.main())\n")
        result = subprocess.run([sys.executable, "-c", code, str(SCRIPT.parent), str(log), *args],
                                env=self.env, text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        reads = log.read_text().splitlines() if log.exists() else []
        return json.loads(result.stdout), reads

    def test_closure_prune_without_a_due_tree_reads_no_other_task(self):
        # Re-review N3: `prune.py <task-id> --apply` at closure drops checkouts and caches; it
        # must not read the whole ledger (other tasks' records and trees, the state root).
        task_dir = self.task(self.id)
        modules = self.write(task_dir / "web" / "node_modules" / "x.js", "x\n")
        self.write(task_dir / "scratch" / "notes.md", "a tree, not due yet\n")
        for i in range(5):
            other = self.task(f"{i:016x}")
            self.write(other / "out" / "note.txt", "another task's tree\n")
            (other / "report-1.md").write_text(f"see {other / 'out' / 'note.txt'}\n")
        self.write(self.root / "designs" / "x" / "design.md", "a state-root design\n")
        out, reads = self.run_logging_reads(self.id, "--apply")
        self.assertEqual((out["deleted"], out["trees_deleted"], out["errors"]), (1, 0, 0), out)
        self.assertFalse(modules.parent.exists())
        self.assertTrue((task_dir / "scratch" / "notes.md").exists())
        self.assertTrue(reads, "the task's own records are read")
        self.assertEqual([r for r in reads if not Path(r).is_relative_to(task_dir)], [])

        # A task whose tree is due still reads the other tasks: their citation keeps the file.
        aged = self.aged_task("c" * 16)
        cited = self.big(aged / "scratch" / "result.bin", "cited by another task")
        content = cited.read_bytes()
        junk = self.big(aged / "scratch" / "junk.bin", "uncited")
        age(aged / "scratch", 9)
        (self.root / ("0" * 16) / "review-1.md").write_text(f"The result is in `{cited}`.\n")
        out, reads = self.run_logging_reads("c" * 16, "--apply")
        self.assertEqual((out["trees_deleted"], out["errors"]), (1, 0), out)
        self.assertFalse(junk.exists())
        self.assertTrue(any(r.startswith(str(self.root / ("0" * 16))) for r in reads), reads)
        self.assert_cited_survive(aged, {cited: content})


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


# ReviewFindingsTest reuses WorkerTreeTest's fixtures, not its tests.
for _name in dir(WorkerTreeTest):
    if _name.startswith("test_") and _name not in ReviewFindingsTest.__dict__:
        setattr(ReviewFindingsTest, _name, None)


if __name__ == "__main__":
    unittest.main()
