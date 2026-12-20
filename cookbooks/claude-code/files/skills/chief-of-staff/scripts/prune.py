#!/usr/bin/env python3
"""Reclaim checkouts, caches and worker trees from terminal chief-of-staff tasks.

Removes git checkouts that hold no unsaved work, directories carrying a signed
CACHEDIR.TAG, and node_modules. A checkout with unsaved work stays until its
task has been terminal for --unsaved-after-days; then its tracked diff, its
untracked file list and a bundle of its unpushed refs are saved under
<task>/pruned/ and verified before it goes. Once a task has been quiet in a
terminal state for --trees-after-days, its worker trees (the task directory's
subdirectories other than its records, and its work root outside the ledger)
go too. Before anything is removed, every file an envelope, check, history
entry or report names inside it, and every regular file of --keep-small-bytes or
less outside .git, node_modules and target, is copied to <task>/kept/, its sha256
checked, and <task>/kept/manifest.json updated. Task records always stay. Anything
git cannot answer for is kept. Dry-run unless --apply.

--blobs (ledger step M10) sweeps the local blob store instead: a blob that no task
record names (ledger_store.task_blob_shas: check and envelope sha256s, receive blob
records, blob:sha256 references), and on an item-store (SQLite) ledger no FILE# or
BLOB# item names, and that is older than --blob-grace-days goes. It
stops before removing anything when a task record cannot be read. Blob references
are never read as paths, so a task's prune leaves blobs alone. Without the ledger
client config's "blobs" option, or with the s3 store (whose expiry belongs to the
bucket's lifecycle rules), --blobs changes nothing.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import contextlib
from datetime import datetime, timezone
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import threading

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ledger_store  # noqa: E402
from tasks import TERMINAL, root_dir, work_base  # noqa: E402

DAY = 86400
REMOVABLE = ("delete", "save")
CACHEDIR_SIGNATURE = b"Signature: 8a477f597d28d172789f06886806bc55"
DIFF = ["diff", "--binary", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty",
        "--src-prefix=a/", "--dst-prefix=b/"]
# Inherited repository-location variables would point every call at one repository.
GIT_ENV = {k: v for k, v in os.environ.items() if k not in {
    "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_CEILING_DIRECTORIES"}}
GIT_ENV["GIT_OPTIONAL_LOCKS"] = "0"
# Subdirectories of a task directory that hold its records, never worker trees.
RECORD_DIR = re.compile(r"inbox|pruned|kept|transcripts|placement-.*|plan.*|controller.*")
# Record directories whose files are this script's own output, not citers.
OWN_DIRS = {"kept", "pruned"}
# Version-control internals and build output: never citers, never kept by size.
SKIP_DIRS = {".git", "node_modules", "target"}
# Every record (task directory, inbox, record directory, state root) is read whatever
# its suffix, up to RECORD_LIMIT bytes; a file cited inside a tree, up to TEXT_LIMIT.
RECORD_LIMIT = 64 * 1024 * 1024
TEXT_LIMIT = 8 * 1024 * 1024
# First-run safeguard (review N10): every regular file this small in a tree that goes
# is kept too, whether or not anything names it; --keep-small-bytes 0 turns it off.
KEEP_SMALL = 1024 * 1024
# A relative token starts only at a word boundary: anywhere else, a long run of word
# characters is rescanned from every offset (quadratic on binary-like text).
PATH_TOKEN = re.compile(r"(?:~|\.{1,2})?/[^\s'\"`<>()\[\]{},;|*]+"
                        r"|(?<![A-Za-z0-9_.@+-])[A-Za-z0-9_.@+-]+/[^\s'\"`<>()\[\]{},;|*]+")
CITE_SUFFIX = re.compile(r"(?::\d+(?:[-:]\d+)*|#L\d+(?:-L?\d+)?)$")
PARTIAL = ".partial"  # <task>/kept/.partial: the copy in progress
ASIDE = re.compile(r"\.pruning-\d{8}T\d{6}Z-(.+)", re.DOTALL)  # a tree renamed for removal
SPACE_MARGIN = 2 * 1024 ** 3
TREES_AFTER_DAYS = 7  # owner decision Q7: worker trees go seven days after the task ends


def git(repo, *args, out=None):
    """Return stdout as text ("" when streamed to out), or None when git fails."""
    try:
        proc = subprocess.run(["git", "-c", "core.quotePath=false", "-C", str(repo), *args],
                              env=GIT_ENV, timeout=600,
                              stdout=out or subprocess.PIPE, stderr=subprocess.PIPE)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode:
        return None
    return "" if out else proc.stdout.decode("utf-8", "replace")


def inside(child, parent):
    child, parent = str(child), str(parent)
    return child == parent or child.startswith(parent.rstrip("/") + "/")


def live_cwds():
    """Working directories of this user's processes, or None when unreadable."""
    if Path("/proc").is_dir():
        cwds = set()
        for pid in os.listdir("/proc"):
            if pid.isdigit():
                try:
                    cwds.add(Path(os.readlink(f"/proc/{pid}/cwd").removesuffix(" (deleted)")))
                except OSError:
                    pass
        return cwds
    try:
        proc = subprocess.run(["lsof", "-w", "-d", "cwd", "-Fn"], capture_output=True,
                              text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        return None
    cwds = {Path(line[1:]) for line in proc.stdout.splitlines() if line.startswith("n/")}
    return cwds or None


def counts_subdirectories(root):
    """True when a directory's link count is 2 plus its subdirectories (ext4, xfs, tmpfs)."""
    try:
        with os.scandir(root) as entries:
            subdirs = sum(entry.is_dir(follow_symlinks=False) for entry in entries)
        return os.lstat(root).st_nlink == 2 + subdirs
    except OSError:
        return False


def borrowed_object_dirs(root):
    """Object directories other repositories under root depend on, with the reason.

    Two ways to depend on another repository's objects: objects/info/alternates
    (a `git clone --shared`), and a partial clone whose promisor remote is a local
    path, which fetches missing blobs from it on demand.

    The files that can say so are named */objects/info/alternates and *.git/config.
    A directory with no subdirectories (link count 2) can hold one only when it is
    named `info` or ends in `.git`, so every other leaf directory is pruned without
    being opened: the plain trees that fill the state root are never listed. The prune
    is used only where the link count means what it says (counts_subdirectories).
    """
    leaf = ["-o", "(", "-links", "2", "!", "-name", "info", "!", "-name", "*.git", ")"]
    for _ in range(2):  # a directory removed mid-walk fails find once
        proc = subprocess.run([
            "find", str(root),
            "(", "-name", "node_modules", "-o", "-path", "*/objects/pack",
            "-o", "-path", "*/objects/[0-9a-f][0-9a-f]",
            *(leaf if counts_subdirectories(root) else []), ")", "-type", "d", "-prune",
            "-o", "-type", "f", "(",
            "-path", "*/objects/info/alternates", "-o", "-path", "*.git/config",
            ")", "-print",
        ], capture_output=True, text=True)
        if proc.returncode == 0:
            break
    else:
        return None
    borrowed = {}
    for name in proc.stdout.splitlines():
        note_sharing(Path(name), borrowed)
    return borrowed


def note_sharing(path, borrowed):
    """Record what one config or alternates file lends from, into borrowed."""
    try:
        text = path.read_text(errors="replace")
    except (FileNotFoundError, NotADirectoryError):
        return
    if path.name == "alternates":
        for line in text.splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                borrowed[(path.parent.parent / line).resolve()] = "alternates-source"
    elif path.name == "config" and ("promisor" in text.lower() or "partialclone" in text.lower()):
        for source in local_promisors(path):
            for objects in (source / ".git" / "objects", source / "objects"):
                borrowed.setdefault(objects.resolve(), "promisor-source")


def local_promisors(config):
    """Local-path promisor remotes named in one repository's config file."""
    listing = git(config.parent, "config", "-f", str(config), "--get-regexp",
                  r"^(remote\..*\.(promisor|url)|extensions\.partialclone)$")
    remotes, urls = set(), {}
    for line in (listing or "").splitlines():
        key, _, value = line.partition(" ")
        if key == "extensions.partialclone":
            remotes.add(value)
        elif key.endswith(".promisor") and value.lower() in ("true", "yes", "on", "1"):
            remotes.add(key[len("remote."):-len(".promisor")])
        elif key.endswith(".url"):
            urls[key[len("remote."):-len(".url")]] = value
    # git resolves a relative local URL from the work tree, or the git dir of a bare repository.
    base = config.parent.parent if config.parent.name == ".git" else config.parent
    for remote in remotes:
        url = urls.get(remote, "")
        if url.startswith("file://"):
            url = url[len("file://"):]
        elif "://" in url or re.match(r"^[^/]+:", url):
            continue  # network remote: the objects live elsewhere
        if url:
            yield (base / url).resolve()


def stamp(entry):
    try:
        at = datetime.fromisoformat(entry["at"])
    except (KeyError, TypeError, ValueError):
        return None
    return at if at.tzinfo else at.replace(tzinfo=timezone.utc)


def terminal_at(task):
    """When the task first entered a terminal state, from its history."""
    for entry in task.get("history") or []:
        if entry.get("state") in TERMINAL:
            return stamp(entry)
    return None


def quiet_since(task):
    """Start of the worker-tree clock: the later of the last entry into a terminal
    state and the last history entry, or None when either cannot be read."""
    entered, previous, last = None, None, None
    for entry in task.get("history") or []:
        at = stamp(entry)
        if at is None:
            return None
        last = at
        state = entry.get("state")
        if state is None:
            continue
        if state in TERMINAL and previous not in TERMINAL:
            entered = at
        elif state not in TERMINAL:
            entered = None
        previous = state
    if entered is None or task.get("state") not in TERMINAL:
        return None
    return max(entered, last)


def protected(path, task_dir):
    """Paths that hold the task's own records and are never removed whole."""
    return (path == task_dir or inside(path, task_dir / "pruned") or inside(path, task_dir / "kept")
            or (path.parent == task_dir and path.name.startswith("attempt-")))


def signed_cache(directory):
    try:
        with (directory / "CACHEDIR.TAG").open("rb") as tag:
            signed = tag.read(len(CACHEDIR_SIGNATURE)) == CACHEDIR_SIGNATURE
    except OSError:
        return False
    return signed and not (directory / ".git").exists()


def task_areas(task_dir, task, root):
    """The task directory, then each recorded work area (<work base>/<task>) outside the ledger."""
    areas = [task_dir]
    for attempt in task.get("attempts") or []:
        value = (attempt.get("execution_context") or {}).get("work_root")
        if not isinstance(value, str):
            continue
        path = Path(value)
        if (not path.is_absolute() or path.name != str(attempt.get("number"))
                or path.parent.name != task_dir.name):
            continue
        area = path.parent
        # A work root inside the ledger (the COS_WORK_ROOT rollback) is a task subdirectory.
        if inside(area, root) or inside(root, area) or area in areas:
            continue
        if area.is_dir() and not area.is_symlink() and area.resolve() == area:
            areas.append(area)
    return areas


def scan(area, task_dir):
    """Repositories and caches in one area, or None when the walk was incomplete."""
    # Nothing under kept/ or pruned/ is ever a candidate, and kept/ can hold most of the files.
    own = ["(", "-path", str(task_dir / "kept"), "-o", "-path", str(task_dir / "pruned"), ")", "-prune", "-o"]
    proc = subprocess.run(["find", str(area), *own,
                           "-name", "node_modules", "-type", "d", "-prune", "-print",
                           "-o", "-name", ".git", "-print", "-prune",
                           "-o", "-name", "CACHEDIR.TAG", "-type", "f", "-print"],
                          capture_output=True, text=True)
    if proc.returncode:
        return None
    repos, caches = [], []
    for line in proc.stdout.splitlines():
        path = Path(line)
        if path.name == ".git":
            repos.append(path.parent)
        elif path.name == "node_modules":
            caches.append(path)
        elif signed_cache(path.parent):
            caches.append(path.parent)
    caches = [c for c in caches if c != area and not protected(c, task_dir)]
    caches = [c for c in caches if not any(o != c and inside(c, o) for o in caches)]
    # A tagged directory declares everything below it regenerable, including the
    # git checkouts Cargo keeps under its git cache.
    repos = [r for r in repos if not inside(r, task_dir / "pruned") and not inside(r, task_dir / "kept")
             and not any(inside(r, c) for c in caches)]
    return repos, caches


def fingerprint(repo):
    """Digest of everything removal would lose; it must not change before removal."""
    head = git(repo, "rev-parse", "--verify", "-q", "HEAD")
    diffs = [[*DIFF, "HEAD"]] if head else [[*DIFF, "--cached"], DIFF]
    parts = [git(repo, "status", "--porcelain", "--untracked-files=normal"), head or "unborn",
             git(repo, "for-each-ref", "--format=%(objectname) %(refname)"),
             *(git(repo, *d) for d in diffs),
             git(repo, "ls-files", "--others", "--exclude-standard")]
    if None in parts:
        return None
    digest = hashlib.sha256("\0".join(parts).encode())
    for name in parts[-1].splitlines():
        try:
            st = os.lstat(repo / name)
        except OSError:
            return None
        digest.update(f"{name}\0{st.st_size}\0{st.st_mtime_ns}\0".encode())
    return digest.hexdigest()


def inspect(repo, task_dir, borrowed, areas):
    info = {"linked": False, "common": None, "head": None, "blocker": None, "unsaved": [],
            "fingerprint": None}
    dirs = git(repo, "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir")
    if dirs is not None and len(dirs.splitlines()) == 2:
        git_dir, common = (str(Path(p).resolve()) for p in dirs.splitlines())
        info["common"] = common
        # A linked worktree has its own git dir under the common one; a submodule does not.
        info["linked"] = git_dir != common
    if protected(repo, task_dir) or repo in areas:
        info["blocker"] = "task-or-attempt-root"
        return info
    if repo.is_symlink() or repo.resolve() != repo:
        info["blocker"] = "symlink"
        return info
    if info["common"] is None:
        info["blocker"] = "git-error"
        return info
    lender = borrowed.get((Path(info["common"]) / "objects").resolve())
    if lender:
        info["blocker"] = lender
        return info
    status = git(repo, "status", "--porcelain", "--untracked-files=normal")
    if status is None:
        info["blocker"] = "git-error"
        return info
    lines = status.splitlines()
    if any(not line.startswith("??") for line in lines):
        info["unsaved"].append("dirty")
    if any(line.startswith("??") for line in lines):
        info["unsaved"].append("untracked")
    head = git(repo, "rev-parse", "--verify", "-q", "HEAD")
    if head:
        info["head"] = head.strip()
    else:
        branch = git(repo, "symbolic-ref", "-q", "HEAD")
        exists = branch and git(repo, "for-each-ref", "--count=1", branch.strip())
        if not branch or exists is None or exists.strip():
            info["blocker"] = "git-error"
            return info
        info["unsaved"].append("unborn-head")
    tip = ["HEAD"] if info["head"] else []
    if info["linked"]:
        # Branches and the stash live in the common repository, which this removal keeps.
        unpushed = git(repo, "rev-list", "-n1", *tip, "--not", "--remotes", "--branches")
    else:
        stash = git(repo, "for-each-ref", "--count=1", "refs/stash")
        worktrees = git(repo, "worktree", "list", "--porcelain")
        unpushed = git(repo, "rev-list", "-n1", "--branches", *tip, "--not", "--remotes")
        if stash is None or worktrees is None:
            info["blocker"] = "git-error"
            return info
        if stash.strip():
            info["unsaved"].append("stash")
        for line in worktrees.splitlines():
            if line.startswith("worktree "):
                other = Path(line[len("worktree "):])
                if other != repo and other.exists() and not any(inside(other, a) for a in areas):
                    info["blocker"] = "external-worktree"
                    return info
    if unpushed is None:
        info["blocker"] = "git-error"
        return info
    if unpushed.strip():
        info["unsaved"].append("unpushed")
    info["fingerprint"] = fingerprint(repo)
    if info["fingerprint"] is None:
        info["blocker"] = "git-error"
    return info


def settle(info, decision):
    """Keep a checkout when one nested in it, around it, or sharing its repository is kept."""
    changed = True
    while changed:
        changed = False
        kept = [r for r, d in decision.items() if d not in REMOVABLE]
        for repo, d in decision.items():
            if d in REMOVABLE and any(
                    k != repo and (inside(k, repo) or inside(repo, k) or info[k]["common"] is None
                                   or info[k]["common"] == info[repo]["common"])
                    for k in kept):
                decision[repo] = "shares-kept-repo"
                changed = True


def only_gitlinks(repo):
    """True when every tracked change is a submodule, which is inspected on its own."""
    status = git(repo, "status", "--porcelain", "--untracked-files=no")
    if not status:
        return False
    for line in status.splitlines():
        entry = git(repo, "ls-files", "-s", "--", line[3:].split(" -> ")[-1])
        if not entry or not entry.startswith("160000 "):
            return False
    return True


def save_dir(repo, task_dir, area):
    if area == task_dir:
        return task_dir / "pruned" / repo.relative_to(task_dir)
    return task_dir / "pruned" / "work-root" / repo.relative_to(area)


def save(repo, info, task_dir, now, area=None):
    """Save and verify what deleting this checkout would lose; return the folder or None."""
    dest = save_dir(repo, task_dir, area or task_dir)
    try:
        dest.mkdir(mode=0o700, parents=True, exist_ok=True)
        files = []
        if "dirty" in info["unsaved"]:
            if info["head"]:
                diffs = [("tracked.diff", [*DIFF, "HEAD"], [])]
            else:
                diffs = [("staged.diff", [*DIFF, "--cached"], ["--cached"]),
                         ("unstaged.diff", DIFF, [])]
            for name, command, check in diffs:
                path = dest / name
                with path.open("wb") as handle:
                    if git(repo, *command, out=handle) is None:
                        return None
                if path.stat().st_size == 0:
                    path.unlink()
                    continue
                # The tree must be exactly HEAD plus this diff: undoing it has to apply cleanly.
                if git(repo, "apply", "--check", "-R", *check, str(path)) is None:
                    return None
                files.append(name)
            if not files and not only_gitlinks(repo):
                return None
        if "untracked" in info["unsaved"]:
            with (dest / "untracked.txt").open("wb") as handle:
                if git(repo, "ls-files", "--others", "--exclude-standard", out=handle) is None:
                    return None
            files.append("untracked.txt")
        if {"unpushed", "stash"} & set(info["unsaved"]):
            tip = ["HEAD"] if info["head"] else []
            refs = tip if info["linked"] else ["--branches", "--tags", *tip] + (
                ["refs/stash"] if "stash" in info["unsaved"] else [])
            bundle = dest / "unpushed.bundle"
            if git(repo, "bundle", "create", str(bundle), *refs, "--not", "--remotes") is None:
                return None
            if git(repo, "bundle", "verify", str(bundle)) is None:
                return None
            files.append("unpushed.bundle")
        manifest = {"repo": str(repo), "saved_at": now.isoformat(timespec="seconds"),
                    "reasons": info["unsaved"], "head": info["head"],
                    "branch": (git(repo, "branch", "--show-current") or "").strip() or None,
                    "remotes": (git(repo, "remote", "-v") or "").splitlines(),
                    "files": files,
                    "not_kept": "untracked file contents; ignored files"}
        (dest / "manifest.json").write_text(json.dumps(manifest, indent=1) + "\n")
    except OSError:
        return None
    return dest


def removable(path, root, task_dir, area=None, tree=False):
    area = area or task_dir
    try:
        same_device = os.lstat(path).st_dev == os.lstat(area).st_dev
    except OSError:
        return False
    if tree:
        # A worker tree is a direct child of its area that holds no record.
        placed = path.parent == area and not (area == task_dir and RECORD_DIR.fullmatch(path.name))
    else:
        placed = not protected(path, task_dir) and (
            len(path.relative_to(root).parts) >= 2 if area == task_dir else path != area)
    # A worker tree's survey has already looked for a mount below it (one_device).
    return (same_device and not path.is_symlink() and path.resolve() == path
            and inside(path, area) and path != area and placed and (tree or one_filesystem(path)))


def one_filesystem(path):
    """rmtree would cross into anything mounted below path; refuse that."""
    device = os.lstat(path).st_dev
    for current, _dirs, _files in os.walk(path):
        try:
            if os.lstat(current).st_dev != device:
                return False
        except OSError:
            return False
    return True


def remove(path, info, root, task_dir, force, area=None):
    if not removable(path, root, task_dir, area):
        return "refused by path guard"
    if info and info["linked"]:
        # git refuses a locked or changed worktree; that refusal stands.
        proc = subprocess.run(["git", "--git-dir", info["common"], "worktree", "remove",
                               *(["--force"] if force else []), str(path)],
                              env=GIT_ENV, capture_output=True, text=True)
        return None if proc.returncode == 0 else (proc.stderr.strip() or "worktree remove failed")
    try:
        shutil.rmtree(path)
    except OSError as error:
        return str(error)
    return None


class Disk:
    """The filesystem as it is; Inventory stands in for it in a frozen-copy dry run."""
    frozen = False

    def entries(self, tree):
        """(relative path, kind, size, disk bytes, mtime_ns, device) for everything below tree, or None."""
        out, pending = [], [""]
        while pending:
            prefix = pending.pop()
            try:
                with os.scandir(os.path.join(tree, prefix)) as found:
                    for entry in found:
                        st, rel = entry.stat(follow_symlinks=False), prefix + entry.name
                        kind = ("d" if stat.S_ISDIR(st.st_mode) else "f" if stat.S_ISREG(st.st_mode)
                                else "l" if stat.S_ISLNK(st.st_mode) else "o")
                        out.append((rel, kind, st.st_size, st.st_blocks * 512, st.st_mtime_ns, st.st_dev))
                        if kind == "d":
                            pending.append(rel + "/")
            except OSError:
                return None
        return out

    def children(self, area):
        try:
            return sorted(p for p in area.iterdir() if p.is_dir() and not p.is_symlink())
        except OSError:
            return None

    def file(self, path):
        """Size of a regular file at path (not following a final symlink), or None."""
        try:
            st = os.lstat(path)
        except (OSError, ValueError):
            return None
        return st.st_size if stat.S_ISREG(st.st_mode) else None

    def text(self, path, limit=TEXT_LIMIT):
        """The first limit bytes of a file as text (NUL as a line break), or None if unreadable.

        Nothing is skipped for its suffix or for binary-looking bytes: a record that
        starts with a NUL can still name a file further on.
        """
        try:
            with open(path, "rb") as handle:
                data = handle.read(limit)
        except OSError:
            return None
        return data.replace(b"\0", b"\n").decode("utf-8", "replace")

    def live(self, path):
        return path


class Inventory(Disk):
    """A frozen copy: task records copied under root, tree listings in DIR/<task>.tsv[.gz].

    A listing line is `kind<TAB>size<TAB>disk bytes<TAB>mtime seconds<TAB>path relative
    to the task directory`, as `find <task> -mindepth 1 -printf '%y\\t%s\\t%b\\t%T@\\t%P\\n'`
    writes it with %b multiplied by 512. Paths the records cite under the live root
    (DIR/source-root) are read as the same paths under the frozen root.
    """
    frozen = True

    def __init__(self, directory, root):
        self.directory, self.root = directory, root
        self.source = Path((directory / "source-root").read_text().strip())
        self.cache = {}

    def listing(self, task_dir):
        if task_dir.name not in self.cache:
            rows = {}
            for name in (task_dir.name + ".tsv.gz", task_dir.name + ".tsv"):
                path = self.directory / name
                if path.is_file():
                    opener = gzip.open if name.endswith(".gz") else open
                    with opener(path, "rt", encoding="utf-8", errors="surrogateescape") as handle:
                        for line in handle:
                            kind, size, blocks, mtime, rel = line.rstrip("\n").split("\t", 4)
                            rows[rel] = (kind, int(size), int(blocks) * 512,
                                         int(float(mtime) * 1e9))
                    break
            else:
                rows = None
            self.cache = {task_dir.name: rows}  # one task at a time keeps memory bounded
        return self.cache[task_dir.name]

    def split(self, path):
        try:
            rel = path.relative_to(self.root)
        except ValueError:
            return None, None
        if not rel.parts:
            return None, None
        return self.root / rel.parts[0], Path(*rel.parts[1:]) if len(rel.parts) > 1 else Path()

    def entries(self, tree):
        task_dir, rel = self.split(tree)
        rows = self.listing(task_dir) if task_dir else None
        if rows is None:
            return None
        prefix = str(rel) + "/"
        return [(k[len(prefix):], *v) for k, v in rows.items() if k.startswith(prefix)]

    def children(self, area):
        rows = self.listing(area)
        if rows is None:
            return None
        return sorted(area / k for k, v in rows.items() if "/" not in k and v[0] == "d")

    def file(self, path):
        task_dir, rel = self.split(path)
        rows = self.listing(task_dir) if task_dir else None
        if rows is not None and str(rel) in rows:
            row = rows[str(rel)]
            return row[1] if row[0] == "f" else None
        return super().file(path)

    def live(self, path):
        try:
            return self.source / path.relative_to(self.root)
        except ValueError:
            return path


TRAILING = ".:,;!?'\"\\"
PATH_MAX = 4096  # no longer citation can name a file (Linux PATH_MAX)
CUTS = 16  # cut points tried per citation, from the left
PIECES = 32  # joined relative paths tried per token; joined `/` and `~/` paths have no cap
# Where a second path joined to a first starts: after non-ASCII punctuation
# (`a.log、b.log`, `a.log、/b.log`) or a JSON escape (`a.json\\n/b.json`,
# `a.log\\u3001b.log`); zero-width, so a long non-ASCII run is scanned once.
JOINED = re.compile(r"(?:(?<=[^\x00-\x7f])|(?<=\\.)|(?<=\\u[0-9a-fA-F]{4}))(?=[~/A-Za-z0-9_.@+-])")
# A file name without a slash, as an in-tree index or report names its neighbours
# (`ci-attempt.json`, `[log](cargo-clippy.log)`); it resolves next to that file.
BARE = re.compile(r"(?<![A-Za-z0-9_./~$@+-])[A-Za-z0-9_@+-][A-Za-z0-9_.@+-]*\.[A-Za-z0-9]{1,8}"
                  r"(?![A-Za-z0-9_/])")
# `T = /abs/dir` (also `:=`, `＝`, quoted, or `T=$HOME/dir`) defines T for the whole
# file it is in: `T/x` (an upper-case T), `$T/x` and `${T}/x` then name /abs/dir/x.
DEFINITION = re.compile(r"(?<![A-Za-z0-9_$])([A-Za-z_][A-Za-z0-9_]{0,31})`?[ \t]*(?::=|=|＝)[ \t]*"
                        r"[`'\"]?((?:~|\$\{?[A-Za-z_][A-Za-z0-9_]*\}?)?/[^\s`'\",;()<>|*]+)")
WORD = re.compile(r"[A-Za-z0-9_]")
CUT = re.compile(r"[:#\\]")
VARIABLE = re.compile(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?")
UPPER = re.compile(r"[A-Z][A-Z0-9_]*")
TASK_ID = re.compile(r"[0-9a-f]{16}")
# No PATH_TOKEN and no BARE name spans one of the characters PATH_TOKEN excludes.
DELIMITERS = re.compile(r"[\s'\"`<>()\[\]{},;|*]+")
SCAN_CHUNK = 4 * 1024 * 1024  # characters split at a time: bounds the memory of a large record
# Every DEFINITION holds this; its one fixed character makes it far cheaper to look for.
ASSIGNMENT = re.compile(r"[=＝][ \t]*[`'\"]?(?=[~/$])")


def runs(text, mark, seen):
    """Each distinct delimiter-free run of text that holds mark and is not in seen (updated),
    in order of first appearance. Scanning these finds the same names as scanning the whole
    text, and a log repeats most of its paths."""
    start = 0
    while start < len(text):
        end = text.find("\n", start + SCAN_CHUNK)
        end = len(text) if end < 0 else end
        for run in dict.fromkeys(DELIMITERS.split(text[start:end])):
            if mark in run and run not in seen:
                seen.add(run)
                yield run
        start = end


def definitions(text):
    """DEFINITION.finditer(text), tried only where an assignment to a path is."""
    end = 0
    for hit in ASSIGNMENT.finditer(text):
        at = hit.start()
        if at < end:
            continue
        if text[at - 1:at] == ":":
            at -= 1
        while text[at - 1:at] in (" ", "\t"):
            at -= 1
        if text[at - 1:at] == "`":
            at -= 1
        start = at
        while at - start <= 32 and WORD.match(text, start - 1 if start else len(text)):
            start -= 1
        match = DEFINITION.match(text, start)
        if match:
            end = match.end()
            yield match


def joined_starts(whole):
    """Offsets in whole where a joined path starts: every one before `/` or `~/`, and
    the first PIECES of the others (a Japanese sentence has one before each ASCII word)."""
    relative = 0
    for match in JOINED.finditer(whole):
        start = match.start()
        if whole.startswith(("/", "~/"), start):
            yield start
        elif relative < PIECES:
            relative += 1
            yield start


def tokens(text):
    for match in PATH_TOKEN.finditer(text):
        whole = match.group(0)
        pieces = [whole[:PATH_MAX]]
        if "\\" in whole or not whole.isascii():  # else nothing in it can match JOINED
            pieces += [whole[start:start + PATH_MAX] for start in joined_starts(whole)]
        for token in pieces:
            token = token.rstrip(TRAILING)
            tail = token[-64:]  # a citation suffix is short; bound the anchored search
            if ":" in tail or "#" in tail:
                token = (token[:-len(tail)] + CITE_SUFFIX.sub("", tail)).rstrip(TRAILING)
            if token:
                yield token


class Lookup:
    """disk.file for the many citations of files long gone: each missing directory is looked
    up once. Lives for one index build or one references() call, after the trees' survey, so
    a file that appears later is a change the last survey sees."""

    def __init__(self, disk):
        self.disk, self.directories, self.found = disk, {}, {}

    def directory(self, path):
        if path not in self.directories:
            self.directories[path] = os.path.isdir(path)
        return self.directories[path]

    def file(self, path):
        if self.disk.frozen:
            return self.disk.file(Path(path))
        if path.endswith("/") or "//" in path or "/." in path:
            path = str(Path(path))
        return self.disk.file(path) if self.directory(os.path.dirname(path)) else None

    def cited(self, raw):
        if raw not in self.found:
            self.found[raw] = None if self.dead(raw) else cited_file(self, raw)
        return self.found[raw]

    def dead(self, raw):
        """True when the directory of the shortest name cited_file would try is missing; every
        other name it tries is in or below that directory."""
        if self.disk.frozen or not raw.isascii():
            return False
        cut = CUT.search(raw)
        shortest = (raw[:cut.start()] if cut else raw).rstrip(TRAILING + "/")
        return not self.directory(os.path.dirname(shortest))


def cited_file(disk, raw):
    """The regular file a citation names: raw itself, else its longest prefix that ends
    before a `:`, `#` or backslash, or before the first non-ASCII character
    (`f.rb:212:in`, `f.json\\n`, `f.py）。`), or None. Only the first PATH_MAX characters
    and CUTS cut points count, so a long colon-laden line costs a bounded number of looks."""
    raw = raw[:PATH_MAX]
    for whole in dict.fromkeys([raw, raw.rstrip(TRAILING)]):
        if whole and disk.file(whole) is not None:
            return Path(whole)
    wide = len(raw) if raw.isascii() else next(i for i, c in enumerate(raw) if ord(c) > 127)
    cuts = [m.start() for m in CUT.finditer(raw, 0, wide)][:CUTS] + [wide] * (wide < len(raw))
    for cut in sorted(cuts, reverse=True):
        head = raw[:cut].rstrip(TRAILING)
        if head and disk.file(head) is not None:
            return Path(head)
    return None


def walk_files(directory):
    """Regular files below directory, not following symlinks, skipping SKIP_DIRS."""
    out = []
    for current, dirs, files in os.walk(directory):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS
                         and not os.path.islink(os.path.join(current, d)))
        for name in sorted(files):
            path = Path(current) / name
            try:
                if stat.S_ISREG(os.lstat(path).st_mode):
                    out.append(path)
            except OSError:
                pass
    return out


def record_files(task_dir):
    """A task's records: every regular file directly in its directory but task.json, and
    every regular file below its record directories (inbox, plan*, controller*,
    placement-*, transcripts), whatever the suffix; kept/ and pruned/ are this script's."""
    try:
        children = sorted(task_dir.iterdir())
        records = [p for p in children if p.name != "task.json" and not p.is_symlink() and p.is_file()]
        for sub in children:
            if (RECORD_DIR.fullmatch(sub.name) and sub.name not in OWN_DIRS
                    and not sub.is_symlink() and sub.is_dir()):
                records += walk_files(sub)
    except OSError:
        return []
    return records


def attempt_work_dirs(task):
    """Each attempt's work root, the value its worker had as COS_WORK_DIR."""
    dirs = []
    for attempt in (task.get("attempts") or []) if isinstance(task, dict) else []:
        value = (attempt.get("execution_context") or {}).get("work_root") if isinstance(attempt, dict) else None
        if isinstance(value, str) and value.startswith("/"):
            dirs.append(value.rstrip("/"))
    return dirs


class Names:
    """The paths a text names, under the one set of rules every citer is read with.

    references() and CrossCitations both use it, so a chain another task's index
    follows is the chain the task itself follows.
    """

    def __init__(self, root, disk):
        self.root = str(root)
        self.mapped = str(getattr(disk, "source", "") or "")
        self.live_root = str(disk.live(root))
        self.home = str(Path.home())
        self.work = str(work_base())
        self.root_prefix, self.work_prefix = self.root + "/", self.work + "/"
        under_home = [p[len(self.home):] + "/" for p in (self.live_root, self.work)
                      if p.startswith(self.home + "/")]
        variables = [f"{d}{n}" for n in ("COS_STATE_DIR", "COS_WORK_DIR", "COS_WORK_ROOT")
                     for d in ("$", "${")]
        # A record can name a file in a tree only through one of these (a definition's value
        # holds one too), or a path relative to its task directory (references' needles); a
        # record or state-root file without any is not tokenized.
        self.markers = tuple(dict.fromkeys([
            self.live_root + "/", self.work + "/", *variables,
            *(prefix + rest for rest in under_home for prefix in ("~", "$HOME", "${HOME}"))]))

    def inward(self, path):
        """A live ledger path as the same path under the frozen root (a frozen run)."""
        if self.mapped and (path + "/").startswith(self.mapped + "/"):
            return self.root + path[len(self.mapped):]
        return path

    def value(self, raw, known):
        raw = raw.rstrip(TRAILING).rstrip("/")
        if raw.startswith("~/"):
            raw = self.home + raw[1:]
        variable = VARIABLE.match(raw)
        if variable:
            values = known.get(variable.group(1))
            if not values:
                return None
            raw = values[-1] + raw[variable.end():]
        return raw if raw.startswith("/") else None

    def expansions(self, text, work_dirs):
        """Copies of text with $NAME/, ${NAME}/ and a defined upper-case NAME/ replaced by
        the value: HOME, COS_STATE_DIR, COS_WORK_ROOT, COS_WORK_DIR (one copy per
        attempt's work root) and names defined in text itself (DEFINITION)."""
        if "$" not in text and "=" not in text and "＝" not in text:
            return []
        known = {"HOME": [self.home], "COS_STATE_DIR": [self.live_root],
                 "COS_WORK_ROOT": [self.work], "COS_WORK_DIR": list(work_dirs)}
        defined = {}
        for match in definitions(text):
            value = self.value(match.group(2), known)
            if value:
                defined.setdefault(match.group(1), value)
        values = {k: v for k, v in known.items() if v}
        values.update({k: [v] for k, v in defined.items()})
        dollar = sorted(k for k in values if "$" + k in text or "${" + k + "}" in text)
        bare = sorted(k for k in defined if UPPER.fullmatch(k) and k + "/" in text)
        if not dollar and not bare:
            return []
        parts = []
        if dollar:
            names = "|".join(map(re.escape, dollar))
            parts += [r"\$\{(%s)\}(?=/)" % names, r"\$(%s)(?=/)" % names]
        if bare:
            parts.append(r"(?<![A-Za-z0-9_./~$@+-])(%s)(?=/)" % "|".join(map(re.escape, bare)))
        pattern = re.compile("|".join(parts))
        out = []
        for i in range(max(len(values[k]) for k in dollar + bare)):
            def replace(match):
                choices = values[next(g for g in match.groups() if g)]
                return choices[min(i, len(choices) - 1)]
            expanded = pattern.sub(replace, text)
            if expanded != text:
                out.append(expanded)
        return out

    def named(self, text, base, task_dir=None, work_dirs=(), sibling=False):
        """Normalized absolute path strings text names, mapped under the frozen root in a
        frozen run: absolute, `~/`, variable and defined forms; a relative path against
        base (the citing file's directory) and task_dir; with sibling (a file inside a
        tree), also a bare file name next to the citing file."""
        base = str(base)
        task_dir = str(task_dir) if task_dir is not None else None
        seen = set()
        for variant in [text, *self.expansions(text, work_dirs)]:
            for token in (token for run in runs(variant, "/", seen) for token in tokens(run)):
                if token.startswith("~/"):
                    token = self.home + token[1:]
                if token.startswith("/"):
                    yield self.inward(normal(token))
                    continue
                yield normal(base + "/" + token)
                if task_dir is not None and task_dir != base:
                    yield normal(task_dir + "/" + token)
        if sibling:
            for run in runs(text, ".", set()):
                for match in BARE.finditer(run):
                    yield base + "/" + match.group(0)

    def task_of(self, raw):
        """The task ID of a path inside a task directory or a task's work area, else None."""
        for prefix in (self.root_prefix, self.work_prefix):
            if raw.startswith(prefix):
                task = raw[len(prefix):len(prefix) + 16]
                if raw[len(prefix) + 16:len(prefix) + 17] == "/" and TASK_ID.fullmatch(task):
                    return task
        return None

    def in_tree(self, path, task):
        """True for a file inside a task's worker tree or work area (not a record)."""
        text = str(path)
        if text.startswith(self.work_prefix + task + "/"):
            return True
        rel = text[len(self.root_prefix) + 17:] if text.startswith(self.root_prefix + task + "/") else ""
        return "/" in rel and not RECORD_DIR.fullmatch(rel.split("/")[0])


def normal(raw):
    return os.path.normpath(raw) if "/." in raw or "//" in raw else raw


def identity(path):
    """What changes when a file's content does, or None when it cannot be read."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    return st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def mentions(text, needles):
    return any(needle in text for needle in needles)


class CrossCitations:
    """Files in one task's trees that anything outside that task names.

    Built once, on first use: every task's task.json and records, every file below
    the state root's own folders (SKIP_DIRS aside), and, transitively, every file those
    name inside any task's trees or work area, read with the same rules as
    references() (relative to the citing file and its task, bare names next to an
    in-tree citer, variables and definitions).
    """

    def __init__(self, root, disk):
        self.root, self.disk, self.lock, self.index, self.error = root, disk, threading.Lock(), None, None
        self.store = ledger_store.FileStore(root)
        # What build() read: each task's tree names, and by (path, in a tree) the file's
        # identity and the paths it names in its own task's trees and work area.
        self.trees_of, self.scans = {}, {}

    def trees(self, task):
        """Names of a task directory's subdirectories that are not records."""
        children = self.disk.children(self.root / task) or []
        return {c.name for c in children if not RECORD_DIR.fullmatch(c.name)}

    def build(self):
        names, lookup, trees_of = Names(self.root, self.disk), Lookup(self.disk), self.trees_of
        index, sources, work_dirs = {}, [], {}
        for child in sorted(self.root.iterdir()):
            if child.is_symlink():
                continue
            if child.is_file():
                sources.append((None, child, "root"))
            elif child.is_dir() and self.store.has_task(child.name):
                try:
                    work_dirs[child.name] = attempt_work_dirs(json.loads(self.store.read_task_text(child.name)))
                except (OSError, ValueError):
                    work_dirs[child.name] = []
                sources += [(child.name, child / "task.json", "record")]
                sources += [(child.name, r, "record") for r in record_files(child)]
            elif child.is_dir():
                sources += [(None, f, "root") for f in walk_files(child)]
        seen = {path for _owner, path, _kind in sources}
        while sources:  # breadth first; each level resolved in task order (Inventory caches one)
            named = {}
            for owner, path, kind in sources:
                if self.disk.file(path) is None:
                    continue
                before, own = identity(path), {}
                text = self.disk.text(path, TEXT_LIMIT if kind == "tree" else RECORD_LIMIT)
                if owner:
                    self.scans[str(path), kind == "tree"] = before, own
                if owner and owner not in trees_of:
                    trees_of[owner] = self.trees(owner)
                trees = trees_of[owner] if owner and kind == "record" else set()
                if not text or (kind != "tree" and not mentions(
                        text, names.markers + tuple(t + "/" for t in trees))):
                    continue
                citer = str(self.disk.live(path))
                task_dir = self.root / owner if owner else None
                for raw in names.named(text, path.parent, task_dir, work_dirs.get(owner, ()),
                                       kind == "tree"):
                    task = names.task_of(raw)
                    if task is None:
                        continue
                    if (kind == "record" and task == owner and raw.startswith(names.root_prefix)
                            and raw[len(names.root_prefix) + 17:].split("/")[0] not in trees):
                        continue  # a record's relative path that names no tree of its task
                    if task == owner:
                        own[raw] = None
                    named.setdefault((task, raw), (owner, citer))
            sources = []
            for (task, raw), (owner, citer) in sorted(named.items()):
                found = lookup.cited(raw)
                if found is None:
                    continue
                if task != owner:
                    index.setdefault(task, {}).setdefault(str(self.disk.live(found)), citer)
                if found not in seen and names.in_tree(found, task):
                    seen.add(found)
                    sources.append((task, found, "tree"))
        return index

    def into(self, task_id):
        """Raises (every task, built once) if the index cannot be built: no tree goes then."""
        with self.lock:
            if self.index is None and self.error is None:
                try:
                    self.index = self.build()
                except Exception as error:
                    self.error = error
            if self.error is not None:
                raise RuntimeError(f"cross-task citation index failed: {self.error!r}")
        return list(self.index.get(task_id, {}).items())

    def scanned(self, names, task_id, targets):
        """scans, when they hold every path this task's files name in targets; else {}. They
        leave out a target in a record directory, in a tree made after the index was built,
        and in a work area under another base than today's."""
        for target in map(str, targets):
            if names.task_of(target + "/") != task_id:
                return {}
            if (target.startswith(names.root_prefix)
                    and (target + "/")[len(names.root_prefix) + 17:].split("/")[0]
                    not in self.trees_of.get(task_id, ())):
                return {}
        return self.scans


def references(task_dir, task, disk, targets, root, external=()):
    """Regular files inside any target that the task's records cite, with the first citer.

    Citers: every string in task.json (history, checks, envelopes, PR and Linear
    entries), every record (record_files: the task directory's own files, inbox and
    record directories, any suffix), the paths other tasks and the state root name
    (external), and, transitively, every cited file, whose bare file names also
    count (Names). Directory citations are not expanded.
    """
    targets = sorted(set(targets))
    if not targets:
        return {}
    names = Names(root, disk)
    work_dirs = attempt_work_dirs(task)
    # String prefixes first: records hold far more path-like tokens than cited files.
    prefixes = tuple(str(t) + "/" for t in targets)
    # A record names a file in a target through a marker or a path relative to the task
    # directory, which then holds the target's first component.
    needles = names.markers + tuple(sorted({t.relative_to(task_dir).parts[0] + "/"
                                            for t in targets if t != task_dir and inside(t, task_dir)}))
    found, queue, seen, lookup = {}, [], set(), Lookup(disk)

    others = external.into(task_dir.name) if external else ()  # builds the index: scans follow
    scans = external.scanned(names, task_dir.name, targets) if external else {}

    def cite_file(path, sibling=False):
        before, own = scans.get((str(path), sibling), (None, ()))
        if before is None or before != identity(path):
            text = disk.text(path, TEXT_LIMIT if sibling else RECORD_LIMIT)
            if not text or not (sibling or mentions(text, needles)):
                return
            own = names.named(text, path.parent, task_dir, work_dirs, sibling)
        cite(own, str(disk.live(path)))

    def cite(raws, citer):
        for raw in raws:
            if not raw.startswith(prefixes):
                continue
            path = lookup.cited(raw)
            if path is None:
                path = Path(raw)
                if disk.frozen or not os.path.islink(path):
                    continue
                try:
                    path = path.resolve(strict=True)
                except OSError:
                    continue
                if not str(path).startswith(prefixes) or disk.file(path) is None:
                    continue
            elif not str(path).startswith(prefixes):
                continue
            if path not in found:
                found[path] = citer
                if path not in seen:
                    seen.add(path)
                    queue.append(path)

    def strings(value):
        if isinstance(value, str):
            yield value
        elif isinstance(value, dict):
            for item in value.values():
                yield from strings(item)
        elif isinstance(value, list):
            for item in value:
                yield from strings(item)

    cite(names.named("\n".join(strings(task)), task_dir, task_dir, work_dirs),
         str(disk.live(task_dir / "task.json")))
    for record in record_files(task_dir):
        cite_file(record)
    for token, citer in others:
        cite(names.named(token, task_dir, task_dir, work_dirs), citer)
    while queue:
        path = queue.pop()
        if disk.file(path) is not None:
            cite_file(path, sibling=True)
    return found


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb", buffering=0) as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def kept_path(task_dir, path):
    return Path("%s/kept%s" % (task_dir, path))  # path is absolute


def holds(dest, digest):
    """True when dest is a regular file with this sha256."""
    try:
        return stat.S_ISREG(os.lstat(dest).st_mode) and sha256(dest) == digest
    except FileNotFoundError:
        return False


def keep_copy(path, task_dir, made):
    """Copy one cited file into <task>/kept/ and verify it; return its manifest entry.
    made: the directories below kept/ known to exist, one set per keep_cited() call."""
    path = str(path)  # strings and one stat: this runs once for every small file of a tree
    before = os.lstat(path)
    digest = sha256(path)
    dest = "%s/kept%s" % (task_dir, path)
    if not holds(dest, digest):
        # One fixed name per task: what a killed run leaves there, the next one removes.
        temporary = "%s/kept/%s" % (task_dir, PARTIAL)
        directory = os.path.dirname(dest)
        try:
            if directory not in made:
                os.makedirs(directory, mode=0o700, exist_ok=True)
                made.add(directory)
            shutil.copyfile(path, temporary, follow_symlinks=False)
            shutil.copystat(path, temporary, follow_symlinks=False)
            if sha256(temporary) != digest:
                raise OSError("copy of %s does not match its sha256" % path)
            os.replace(temporary, dest)  # the bytes just verified, under their final name
        except BaseException:
            discard(temporary)  # a partial copy (ENOSPC) must not stay in kept/
            raise
    after = os.lstat(path)
    if (before.st_size, before.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
        raise OSError("%s changed while it was copied" % path)
    return {"kept": dest, "size": before.st_size, "sha256": digest}


def write_manifest(task_dir, entries, now):
    """Merge entries into <task>/kept/manifest.json, written by rename."""
    path = task_dir / "kept" / "manifest.json"
    manifest = {"schema": "cos-kept-v1", "files": {}}
    if path.is_file():
        manifest = json.loads(path.read_text())
    changed = False
    for source, entry in entries.items():
        if {k: v for k, v in (manifest["files"].get(source) or {}).items() if k != "copied_at"} != entry:
            manifest["files"][source] = dict(entry, copied_at=now.isoformat(timespec="seconds"))
            changed = True
    if changed:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        write_by_rename(path, json.dumps(manifest, indent=1, sort_keys=True) + "\n")
    return changed


def discard(path):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass


def recover(task_dir, areas, disk):
    """Undo what a run killed in this task left: partial files go, and a tree renamed aside
    gets its name back, so this run surveys it, keeps its files under the paths the records
    cite, and removes it like any other tree. Only the holder of the prune lock comes here."""
    for partial in [task_dir / "kept" / PARTIAL, *task_dir.glob(".pruned-*.json.*tmp"),
                    *task_dir.glob("kept/.manifest.json.*tmp")]:
        discard(partial)
    for area in areas:
        for tree in disk.children(area) or []:
            name = tree.name
            while len(name) < 255 and ASIDE.fullmatch(name):  # a name cut to 255 is not whole
                name = ASIDE.fullmatch(name).group(1)
            if name != tree.name and not os.path.lexists(area / name):
                os.rename(tree, area / name)


def write_by_rename(path, text):
    """Write text to path through a temporary file, removed again if the write fails."""
    temporary = path.with_name(".%s.%d.tmp" % (path.name, os.getpid()))
    try:
        temporary.write_text(text)
        os.replace(temporary, path)
    except BaseException:
        discard(temporary)
        raise


def keep_cited(targets, cited, task_dir, result, now):
    """Copy every cited file inside targets; return the targets whose copies failed."""
    entries, failed, made = {}, set(), set()
    within = {target: [] for target in targets}
    for path in cited:
        holding = [target for target in targets if inside(path, target)]
        if holding:
            within[max(holding, key=lambda target: len(str(target)))].append(path)
    for target in targets:
        files = sorted(within[target])
        try:
            free = shutil.disk_usage(task_dir).free
            need = sum(os.lstat(p).st_size for p in files)
            if need and free < need + SPACE_MARGIN:
                raise OSError("not enough free space to keep %d cited bytes" % need)
            for path in files:
                entries[str(path)] = dict(keep_copy(path, task_dir, made), cited_by=cited[path])
        except OSError as error:
            failed.add(target)
            result["errors"].append({"path": str(target), "error": "keeping cited files: %s" % error})
    if entries:
        if write_manifest(task_dir, entries, now):
            result["kept_files"] = len(entries)
    return failed


def tree_survey(disk, tree, keep_small=KEEP_SMALL):
    rows = disk.entries(tree)
    if rows is None:
        return None
    digest = hashlib.sha256()
    for row in sorted(rows):
        digest.update(("\0".join(map(str, row)) + "\n").encode("utf-8", "surrogateescape"))
    return {"bytes": sum(r[3] for r in rows), "files": sum(r[1] == "f" for r in rows),
            # Directory mtimes move when this run removes a nested checkout; files do not.
            "newest": max((r[4] for r in rows if r[1] != "d"), default=0),
            "git": sorted(os.path.dirname(r[0]) or "." for r in rows if os.path.basename(r[0]) == ".git"),
            # The safeguard: regular files of keep_small bytes or less, outside SKIP_DIRS.
            "small": {tree / r[0]: r[2] for r in rows if r[1] == "f" and r[2] <= keep_small
                      and SKIP_DIRS.isdisjoint(r[0].split("/")[:-1])
                      and os.path.basename(r[0]) != ".git"},
            # rmtree would cross into anything mounted below the tree.
            "one_device": disk.frozen or {r[5] for r in rows if r[1] == "d"} <= {os.lstat(tree).st_dev},
            "fingerprint": digest.hexdigest()}


def small_files(trees, chosen):
    """The safeguard's files in the chosen trees, each with the reason it is kept."""
    return {path: "small-file safeguard (%d bytes)" % size
            for tree in chosen for path, size in trees[tree].get("small", {}).items()}


def plan_trees(task_dir, areas, disk, borrowed, now, args, gone):
    """Worker trees of an aged task and what to do with each.

    gone: checkouts and caches this run removes first; a tree whose every
    checkout lies in one of them is reclaimable once they are gone.
    """
    window = getattr(args, "trees_after_days", TREES_AFTER_DAYS) * DAY * 1e9
    keep_small = getattr(args, "keep_small_bytes", KEEP_SMALL)
    trees = {}
    for area in areas:
        children = disk.children(area)
        if children is None:
            trees[area] = {"decision": "walk-error", "bytes": 0, "files": 0, "area": area}
            continue
        for tree in children:
            if area == task_dir and RECORD_DIR.fullmatch(tree.name):
                continue
            survey = tree_survey(disk, tree, keep_small)
            if survey is None:
                trees[tree] = {"decision": "walk-error", "bytes": 0, "files": 0, "area": area}
                continue
            survey["area"] = area
            if any(inside(disk.live(b), disk.live(tree)) for b in borrowed):
                survey["decision"] = "lends-objects"
            elif survey["git"] and (disk.frozen or not all(
                    any(inside(tree / rel, g) for g in gone) for rel in survey["git"])):
                survey["decision"] = "holds-checkout"
            elif now.timestamp() * 1e9 - survey["newest"] < window:
                survey["decision"] = "recent-change"
            else:
                survey["decision"] = "delete-after-checkouts" if survey["git"] else "delete"
            trees[tree] = survey
    return trees


def remove_trees(trees, cited, task_dir, root, disk, result, now, record=None):
    """Keep cited and small files, then remove each tree that has not changed since its
    survey: renamed aside first, so a writer that reaches it by path after the last
    survey writes to a new directory instead of into what is removed (review N3)."""
    chosen = [t for t, s in trees.items() if s["decision"] == "delete"]
    failed = keep_cited(chosen, {**small_files(trees, chosen), **cited}, task_dir, result, now)
    chosen = [t for t in chosen if t not in failed]
    for tree in failed:
        trees[tree]["decision"] = "keep-failed"
    if chosen and record:
        # The intent goes on disk before the first tree does (review N1).
        record("removing-trees", planned=[str(t) for t in chosen])
    cwds = live_cwds()
    for tree in chosen:
        survey = trees[tree]
        if cwds is None or any(inside(c, tree) for c in cwds):
            survey["decision"] = "in-use"
            result["errors"].append({"path": str(tree), "error": "in use at removal time"})
            continue
        if not survey["one_device"] or not removable(tree, root, task_dir, survey["area"], tree=True):
            survey["decision"] = "refused-by-path-guard"
            result["errors"].append({"path": str(tree), "error": "refused by path guard"})
            continue
        aside = tree.with_name((".pruning-%s-%s" % (now.strftime("%Y%m%dT%H%M%SZ"), tree.name))[:255])
        try:
            if os.path.lexists(aside):
                raise OSError("%s already exists" % aside)
            os.rename(tree, aside)
        except OSError as error:
            survey["decision"] = "remove-failed"
            result["errors"].append({"path": str(tree), "error": "rename aside: %s" % error})
            continue
        again = tree_survey(disk, aside)
        now_cwds = live_cwds()
        if (again is None or again["fingerprint"] != survey["fingerprint"]
                or not again["one_device"] or now_cwds is None
                or any(inside(c, aside) for c in now_cwds)
                or not removable(aside, root, task_dir, survey["area"], tree=True)):
            survey["decision"] = "changed-since-inspection"
            error = "changed since inspection"
            try:
                os.rename(aside, tree)  # put it back; refused if the path was made anew
            except OSError as rename_error:
                error += "; left at %s: %s" % (aside, rename_error)
            result["errors"].append({"path": str(tree), "error": error})
            continue
        try:
            shutil.rmtree(aside)
        except OSError as error:
            survey["decision"] = "remove-failed"
            result["errors"].append({"path": str(tree), "error": "%s (partly removed at %s)" % (error, aside)})
            continue
        result["trees_deleted"].append(str(tree))
        result["reclaimed_bytes"] += survey["bytes"]
    for area in {s["area"] for s in trees.values()} - {task_dir}:
        try:
            area.rmdir()  # only when empty
        except OSError:
            pass


def prune_task(task_dir, task, args, root, now, borrowed, disk=None, external=None):
    disk = disk or Disk()
    external = external or CrossCitations(root, disk)
    result = {"task": task_dir.name, "repos": [], "save": [], "caches": [], "kept": [],
              "deleted": [], "saved": {}, "errors": [], "trees": [], "trees_deleted": [],
              "reclaimable_bytes": 0,
              "reclaimed_bytes": 0, "cited": {}, "small": {}, "small_bytes": 0}
    areas = [task_dir] if disk.frozen else task_areas(task_dir, task, root)
    area_of = {}
    repos, caches = [], []
    if not disk.frozen:
        for area in areas:
            scanned = scan(area, task_dir)
            if scanned is None:
                result["errors"].append({"path": str(area), "error": "incomplete directory walk"})
                return result
            for path in scanned[0] + scanned[1]:
                area_of[path] = area
            repos += scanned[0]
            caches += scanned[1]
    # A cache holding objects another repository borrows stays with them.
    caches = [c for c in caches if not any(inside(b, c) for b in borrowed)]
    info = {r: inspect(r, task_dir, borrowed, areas) for r in repos}
    since = terminal_at(task)
    aged = since is not None and (now - since).total_seconds() >= args.unsaved_after_days * DAY
    quiet = quiet_since(task)
    after = getattr(args, "trees_after_days", TREES_AFTER_DAYS)
    trees_aged = quiet is not None and (now - quiet).total_seconds() >= after * DAY
    decision = {}
    for repo, i in info.items():
        if i["blocker"]:
            decision[repo] = i["blocker"]
        elif not i["unsaved"]:
            decision[repo] = "delete"
        elif aged:
            decision[repo] = "save"
        else:
            decision[repo] = "unsaved-age-unknown" if since is None else "unsaved-recent"
    settle(info, decision)
    top, drop_caches, trees, cited = [], [], {}, {}
    stamp_name = now.strftime("%Y%m%dT%H%M%SZ")

    def record(status, **extra):
        """<task>/pruned-<UTC>.json: what is about to go, then what went (review N1)."""
        result["status"] = status
        body = dict(summarize(result), **extra)
        write_by_rename(task_dir / f"pruned-{stamp_name}.json", json.dumps(body, indent=1) + "\n")

    try:
        if args.apply:
            for repo in sorted(r for r, d in decision.items() if d == "save"):
                dest = save(repo, info[repo], task_dir, now, area_of[repo])
                if dest is None:
                    decision[repo] = "save-failed"
                    result["errors"].append({"path": str(repo),
                                             "error": "save or verification failed"})
                else:
                    result["saved"][str(repo)] = str(dest)
            settle(info, decision)
        chosen = [r for r, d in decision.items() if d in REMOVABLE]
        top = [r for r in chosen if not any(o != r and inside(r, o) for o in chosen)]
        drop_caches = [c for c in caches if not any(inside(c, r) for r in top)]
        first = top + drop_caches
        if trees_aged:
            trees = plan_trees(task_dir, areas, disk, borrowed, now, args, first)
        going = [t for t, s in trees.items() if s["decision"].startswith("delete")]
        # Other tasks and the state root are read (the whole-ledger index, built once per
        # run) only when a tree goes: a closure-time run only drops checkouts and caches.
        cited = references(task_dir, task, disk, top + drop_caches + going, root,
                           external if going else ())
        result["cited"] = {str(disk.live(p)): c for p, c in sorted(cited.items())}
        if args.apply:
            failed = keep_cited(top + drop_caches, cited, task_dir, result, now)
            for repo in failed & set(decision):
                decision[repo] = "keep-failed"
            settle(info, decision)
            top = [r for r in top if decision[r] in REMOVABLE]
            drop_caches = [c for c in drop_caches if c not in failed]
            if top or drop_caches:
                fill(result, top, drop_caches, decision, info, trees, cited, disk)
                record("removing", planned=[str(p) for p in top + drop_caches])
            remove_all(task_dir, root, info, decision, top, drop_caches, result, area_of)
            if trees_aged:
                if first:
                    # Checkouts and caches removed above leave their trees git-free; survey again.
                    trees = plan_trees(task_dir, areas, disk, borrowed, now, args, [])
                    cited = references(task_dir, task, disk,
                                       [t for t, s in trees.items() if s["decision"] == "delete"],
                                       root, external)
                remove_trees(trees, cited, task_dir, root, disk, result, now,
                             lambda status, **extra: (fill(result, top, drop_caches, decision, info,
                                                           trees, cited, disk),
                                                      record(status, **extra)))
    except Exception as error:  # record what was already removed before giving up on the task
        result["errors"].append({"path": str(task_dir), "error": repr(error)})
    fill(result, top, drop_caches, decision, info, trees, cited, disk)
    if args.apply and (result["deleted"] or result["trees_deleted"] or result["saved"]
                       or result["errors"] or result.get("status")):
        try:
            record("done")
        except Exception as error:  # the deletions above stand; say the record is missing
            result["errors"].append({"path": str(task_dir / f"pruned-{stamp_name}.json"),
                                     "error": "writing the prune record: %r" % error})
    return result


def fill(result, top, drop_caches, decision, info, trees, cited, disk):
    result["repos"] = [str(r) for r in top]
    result["save"] = sorted(str(r) for r, d in decision.items() if d == "save")
    result["caches"] = [str(c) for c in drop_caches]
    result["kept"] = [{"path": str(r), "reason": d, "unsaved": info[r]["unsaved"]}
                      for r, d in sorted(decision.items()) if d not in REMOVABLE]
    going = [t for t, s in trees.items() if s["decision"].startswith("delete")]
    small = {p: size for t in going for p, size in trees[t].get("small", {}).items()}
    result["trees"] = [{"path": str(disk.live(t)), "decision": s["decision"], "bytes": s["bytes"],
                        "files": s["files"], "small": len(s.get("small", {})),
                        "cited": sum(inside(p, t) for p in cited)} for t, s in sorted(trees.items())]
    result["reclaimable_bytes"] = sum(trees[t]["bytes"] for t in going)
    # Kept by the safeguard and not already kept as cited: listed for the dry run's reader.
    result["small"] = dict(sorted((str(disk.live(p)), size) for p, size in small.items()
                                  if p not in cited))
    result["small_bytes"] = sum(result["small"].values())


def summarize(result):
    """The prune record: the result, with the safeguard's file list reduced to a count."""
    body = {k: v for k, v in result.items() if k != "small"}
    body["small_files"] = len(result.get("small") or {})
    return body


def remove_all(task_dir, root, info, decision, top, caches, result, area_of=None):
    area_of = area_of or {}
    errors = result["errors"]
    cwds = live_cwds()
    areas = {task_dir, *area_of.values()}
    if cwds is None or any(inside(c, a) for c in cwds for a in areas):
        errors.append({"path": str(task_dir), "error": "in use at removal time"})
        top[:], caches[:] = [], []
        return
    failed = set()
    # Linked worktrees first, so `git worktree remove` still finds their repository.
    for repo in sorted(top, key=lambda r: not info[r]["linked"]):
        held = [r for r in info if inside(r, repo)]  # this checkout and every one nested in it
        if any(not info[r]["linked"] and info[r]["common"] in failed for r in held):
            error = "a worktree of a repository here was not removed"
        elif any(fingerprint(r) != info[r]["fingerprint"] for r in held):
            error = "changed since inspection"
        else:
            error = remove(repo, info[repo], root, task_dir, decision[repo] == "save",
                           area_of.get(repo))
        if error:
            failed.add(info[repo]["common"])
            decision[repo] = "remove-failed"
            errors.append({"path": str(repo), "error": error})
        else:
            result["deleted"].append(str(repo))
    for cache in caches:
        if cache.exists():
            error = remove(cache, None, root, task_dir, False, area_of.get(cache))
            (errors.append({"path": str(cache), "error": error}) if error
             else result["deleted"].append(str(cache)))


def empty_result(task_dir, error):
    return {"task": task_dir.name, "repos": [], "save": [], "caches": [], "kept": [],
            "deleted": [], "saved": {}, "errors": [{"path": str(task_dir), "error": error}],
            "trees": [], "trees_deleted": [], "reclaimable_bytes": 0, "reclaimed_bytes": 0,
            "cited": {}, "small": {}, "small_bytes": 0}


def guarded(task_dir, *rest):
    try:
        return prune_task(task_dir, *rest)
    except Exception as error:  # one task's failure must not hide the others' results
        return empty_result(task_dir, repr(error))


BLOB_GRACE_DAYS = 7  # D0 7.5: an unreferenced blob is collected after seven days


def sweep_blobs(ledger, blobs, *, apply, grace_days, now):
    """Remove (with apply) or list the local blobs no task record names and older than grace_days."""
    referenced, unreadable, tasks = set(), [], 0
    for name in ledger.task_names():
        if not ledger_store.TASK_ID.fullmatch(name) or not ledger.has_task(name):
            continue
        try:
            task = json.loads(ledger.read_task_text(name, encoding="utf-8"))
        except (OSError, ValueError):
            unreadable.append(name)
            continue
        tasks += 1
        referenced |= ledger_store.task_blob_shas(task)
    if unreadable:
        return {"status": "error", "detail": "task records cannot be read; no blob was removed",
                "unreadable": unreadable}
    try:
        items = ledger_store.item_store_blob_shas(ledger)
    except Exception as error:  # noqa: BLE001 - an unreadable item store stops the sweep (fail closed)
        return {"status": "error", "detail": "the item store cannot be read; no blob was removed: %s"
                % type(error).__name__}
    if items is not None:
        referenced |= items   # FILE# and BLOB# items: imported evidence the C10 export restores (review B1)
    result = {"status": "ok", "apply": apply, "tasks": tasks, "blobs": 0, "referenced": 0, "young": 0,
              "removed": [], "would_remove": [], "removed_bytes": 0, "strays": [],
              "item_store_shas": None if items is None else len(items)}
    cutoff = now - grace_days * DAY
    for entry in blobs.entries():
        sha = entry["sha256"]
        if sha is None:
            result["strays"].append(entry["name"])
            continue
        result["blobs"] += 1
        if sha in referenced:
            result["referenced"] += 1
        elif entry["mtime"] > cutoff:
            result["young"] += 1
        elif not apply:
            result["would_remove"].append(sha)
        elif blobs.remove(sha):
            result["removed"].append(sha)
            result["removed_bytes"] += entry["size"]
    return result


def main_blobs(args):
    try:
        ledger = ledger_store.open(root_dir())
        config = ledger_store.read_client_config()
    except ledger_store.ConfigError as error:
        print(json.dumps({"status": "error", "detail": str(error)}))
        return 1
    settings = ledger_store.blob_settings(config) if config else None
    if settings is None or ledger_store.ledger_root_of(config) != Path(ledger.root).resolve():
        print(json.dumps({"status": "ok", "blobs": "not configured"}))
        return 0
    if settings["store"] != "local":
        # No client deletes from the bucket: expiry belongs to its lifecycle rules (design 10, a home-monitor change).
        print(json.dumps({"status": "ok", "blobs": "s3: not swept here; the bucket's lifecycle rules own expiry"}))
        return 0
    lock = ledger.try_prune_lock()  # held until exit
    if lock is None:
        print(json.dumps({"status": "busy", "detail": "another prune is running"}))
        return 0
    result = sweep_blobs(ledger, ledger_store.LocalBlobStore(settings["dir"], settings["limit"]), apply=args.apply,
                         grace_days=args.blob_grace_days, now=datetime.now(timezone.utc).timestamp())
    print(json.dumps(result, indent=1))
    return 0 if result["status"] == "ok" else 1


def parser():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("task_ids", nargs="*", metavar="task-id")
    cli.add_argument("--terminal", action="store_true", help="Every accepted or cancelled task")
    cli.add_argument("--apply", action="store_true", help="Delete; without it nothing changes")
    cli.add_argument("--unsaved-after-days", type=int, default=7, metavar="DAYS",
                     help="Save then delete unsaved work this long after the task ended")
    cli.add_argument("--trees-after-days", type=int, default=TREES_AFTER_DAYS, metavar="DAYS",
                     help="Remove worker trees this long after the task last changed while terminal")
    cli.add_argument("--keep-small-bytes", type=int, default=KEEP_SMALL, metavar="BYTES",
                     help="Also keep every regular file this small in a tree that goes "
                          "(outside .git, node_modules and target); 0 keeps only cited files")
    cli.add_argument("--inventory", type=Path, metavar="DIR",
                     help="Dry run against a frozen copy: tree listings in DIR (no --apply)")
    cli.add_argument("--verbose", action="store_true", help="Print every path, not only counts")
    cli.add_argument("--blobs", action="store_true",
                     help="Sweep the local blob store (ledger M10) instead of task trees")
    cli.add_argument("--blob-grace-days", type=int, default=BLOB_GRACE_DAYS, metavar="DAYS",
                     help="Keep an unreferenced blob this long after it was last stored")
    return cli


def main():
    cli = parser()
    args = cli.parse_args()
    if args.blobs:
        if args.task_ids or args.terminal or args.inventory:
            cli.error("--blobs sweeps the blob store; it takes no task IDs, --terminal or --inventory")
        if args.blob_grace_days < 0:
            cli.error("--blob-grace-days must be zero or more")
        return main_blobs(args)
    if bool(args.task_ids) == args.terminal:
        cli.error("give task IDs or --terminal, not both")
    if args.unsaved_after_days < 0 or args.trees_after_days < 0 or args.keep_small_bytes < 0:
        cli.error("--unsaved-after-days, --trees-after-days and --keep-small-bytes must be zero or more")
    if args.inventory and args.apply:
        cli.error("--inventory is a dry run; it cannot --apply")
    for task_id in args.task_ids:
        if not re.fullmatch(r"[a-f0-9]{16}", task_id):
            cli.error(f"invalid task ID: {task_id}")
    try:
        store = ledger_store.open(root_dir())
    except ledger_store.ConfigError as error:
        print(json.dumps({"status": "error", "detail": str(error)}))
        return 1
    root = store.root
    lock = store.try_prune_lock()  # held until exit
    if lock is None:
        print(json.dumps({"status": "busy", "detail": "another prune is running"}))
        return 0
    disk = Inventory(args.inventory.resolve(), root) if args.inventory else Disk()
    cwds = live_cwds()
    base, roots = work_base(), [root]
    if not disk.frozen and base.is_dir() and not inside(base, root):
        roots.insert(0, base)
    with ThreadPoolExecutor(max_workers=2) as pool:
        found = list(pool.map(borrowed_object_dirs, roots))
    borrowed = None if None in found else {k: v for lent in found for k, v in lent.items()}
    if cwds is None or borrowed is None:
        what = ("process working directories" if cwds is None
                else "object sharing under the state root")
        print(json.dumps({"status": "error", "detail": f"cannot read {what}"}))
        return 1
    if disk.frozen:
        borrowed = {(root / b.relative_to(disk.source)) if inside(b, disk.source) else b: v
                    for b, v in borrowed.items()}
    if args.terminal:
        dirs = store.task_dirs()
    else:
        dirs = [store.entry_dir(task_id) for task_id in args.task_ids]
    skipped = {"missing": [], "unreadable": [], "not-terminal": [], "busy": [], "symlink": []}
    work = []
    for task_dir in dirs:
        if task_dir.is_symlink() or (task_dir.exists() and task_dir.resolve() != task_dir):
            skipped["symlink"].append(task_dir.name)
            continue
        if not store.has_task(task_dir.name):
            skipped["missing"].append(task_dir.name)
            continue
        try:
            task = json.loads(store.read_task_text(task_dir.name))
            state = task.get("state")
        except (OSError, ValueError, AttributeError):
            skipped["unreadable"].append(task_dir.name)
            continue
        areas = [disk.live(task_dir)] if disk.frozen else task_areas(task_dir, task, root)
        if state not in TERMINAL:
            skipped["not-terminal"].append(task_dir.name)
        elif any(inside(c, a) for c in cwds for a in areas):
            skipped["busy"].append(task_dir.name)
        else:
            work.append((task_dir, task))
    if args.apply:
        # Every task first: the citation index, built once, must find files under their cited paths.
        for task_dir, task in work:
            with contextlib.suppress(OSError):  # what stays aside is pruned under that name
                recover(task_dir, task_areas(task_dir, task, root), disk)
    now = datetime.now(timezone.utc)
    workers = 1 if disk.frozen else 8  # the inventory reads one task's listing at a time
    external = CrossCitations(root, disk)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(lambda item: guarded(*item, args, root, now, borrowed, disk, external),
                                work))
    reasons, tree_reasons = {}, {}
    for result in results:
        for item in result["kept"]:
            reasons[item["reason"]] = reasons.get(item["reason"], 0) + 1
        for item in result["trees"]:
            if not item["decision"].startswith("delete"):
                tree_reasons[item["decision"]] = tree_reasons.get(item["decision"], 0) + 1
    summary = {
        "status": "ok", "apply": args.apply, "tasks": len(work),
        "skipped": {k: len(v) for k, v in skipped.items() if v},
        "repos": sum(len(r["repos"]) for r in results),
        "save": sum(len(r["save"]) for r in results),
        "caches": sum(len(r["caches"]) for r in results),
        "trees": sum(t["decision"].startswith("delete") for r in results for t in r["trees"]),
        "tree_bytes": sum(r["reclaimable_bytes"] for r in results),
        "tree_bytes_after_checkouts": sum(t["bytes"] for r in results for t in r["trees"]
                                          if t["decision"] == "delete-after-checkouts"),
        "cited_files": sum(len(r["cited"]) for r in results),
        "small_files": sum(len(r["small"]) for r in results),
        "small_bytes": sum(r["small_bytes"] for r in results),
        "deleted": sum(len(r["deleted"]) for r in results),
        "trees_deleted": sum(len(r["trees_deleted"]) for r in results),
        "reclaimed_bytes": sum(r["reclaimed_bytes"] for r in results),
        "kept": reasons,
        "trees_kept": tree_reasons,
        "errors": sum(len(r["errors"]) for r in results),
    }
    if args.verbose:
        summary["skipped_tasks"] = {k: v for k, v in skipped.items() if v}
        summary["results"] = [r for r in results if r["repos"] or r["caches"] or r["kept"]
                              or r["errors"] or r["trees"] or r["cited"] or r["small"]]
    print(json.dumps(summary, indent=1))
    return 1 if summary["errors"] or skipped["missing"] or skipped["unreadable"] else 0


if __name__ == "__main__":
    sys.exit(main())
