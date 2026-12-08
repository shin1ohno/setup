#!/usr/bin/env python3
"""Import a file ledger (a frozen copy of COS_STATE_DIR) into an ItemStore (design 5898e407e00a4d22 4.5, M3).

Each task becomes seq 1 `imported` (its task.json fields, history emptied, plus the file's sha256) and
one `imported-entry` event per history entry, so project(events) renders back to the same task.json bytes.
Inbox, checklist, hook state and events, digest and envelope files become W# items; check evidence files
inside the task directory become local blobs with a FILE# reference; lineage chains are copied line for
line into LIN#; linear-*.json become REC#linear; journal days become J# lines.

Every item key is derived from what it imports ((task, history index), (task, file name), (origin, line)),
every write is a conditional put-if-absent, and a task's HEAD is written last. A second run therefore adds
0 items, and a run that stopped anywhere is completed by the next one (C9).

Usage: ledger_import.py --from <state dir> --to sqlite:<path> [--blobs <dir>] [--receipt <file>]
The importer reads the source and never writes, locks or deletes anything in it.
"""

import argparse
import base64
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile

import ledger_model as model
from item_store import Absent, Cancelled, Put, SqliteItemStore

TASK_DIR = re.compile(r"[a-f0-9]{16}")
WORKER_FILES = {
    re.compile(r"checklist-([0-9]+)\.json"): "CHK",
    re.compile(r"state-([0-9]+)\.json"): "HOOK",
    re.compile(r"digest-([0-9]+)\.json"): "DIG",
    re.compile(r"envelope-([0-9]+)\.json"): "ENV",
    re.compile(r"events-([0-9]+)\.jsonl"): "HEF",
}
INBOX_ATTEMPT = re.compile(r"([0-9]+)-")
RECORDS = {"linear-parents.json": "parents", "linear-projects.json": "projects"}
IMPORT_ACTOR = "import"


def body_attrs(raw):
    """A file's bytes as item attributes: text when it is UTF-8, base64 otherwise, plus its sha256."""
    try:
        attrs = {"body": raw.decode("utf-8")}
    except UnicodeDecodeError:
        attrs = {"body": base64.b64encode(raw).decode("ascii"), "enc": "b64"}
    attrs["sha256"] = hashlib.sha256(raw).hexdigest()
    attrs["size"] = len(raw)
    return attrs


def body_bytes(item):
    if item.get("enc") == "b64":
        return base64.b64decode(item["body"])
    return item["body"].encode("utf-8")


def task_events(task, raw):
    """The imported event log of one task.json: seq 1 snapshot, then one event per history entry."""
    source_sha = hashlib.sha256(raw).hexdigest()
    at = task.get("created_at") or ""
    changes = [{"op": "set", "path": [key], "value": [] if key == "history" else value} for key, value in task.items()]
    events = [model.make_event("imported", task["id"], 1, request_id="import:" + source_sha[:32],
                               actor=IMPORT_ACTOR, at=at, changes=changes)]
    for index, entry in enumerate(task.get("history") or []):
        events.append(model.make_event("imported-entry", task["id"], index + 2, request_id=f"import:{source_sha[:32]}:{index}",
                                       actor=IMPORT_ACTOR, at=entry.get("at", at) if isinstance(entry, dict) else at,
                                       history=[entry]))
    return events, source_sha


def evidence_paths(task):
    """Check evidence files that live inside the task's own directory, as paths relative to it."""
    paths = set()
    marker = "/" + task["id"] + "/"
    for attempt in task.get("attempts") or []:
        for check in attempt.get("checks") or []:
            name = check.get("file") or ""
            if marker in name:
                paths.add(name.split(marker, 1)[1])
    return sorted(paths)


def write_blob(blob_dir, raw, sha):
    target = Path(blob_dir) / "sha256" / sha[:2] / sha
    if target.exists():
        return target
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".blob-", dir=target.parent)
    with os.fdopen(fd, "wb") as stream:
        stream.write(raw)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, target)
    return target


class Importer:
    def __init__(self, store, blob_dir=None):
        self.store, self.blob_dir = store, blob_dir
        self.added, self.existing = Counter(), Counter()
        self.conflicts, self.errors = [], []
        self.pending = []

    def put(self, key, attrs, kind):
        """Queue one item; flush() writes it only if absent. Nothing is ever overwritten."""
        self.pending.append(({"pk": key[0], "sk": key[1], **attrs}, kind))

    def _existing(self, item, kind, current):
        self.existing[kind] += 1
        if current != item and kind not in {"pane"}:
            self.conflicts.append({"kind": kind, "key": [item["pk"], item["sk"]],
                                   "held_by": current.get("task") if current else None,
                                   "wanted_by": item.get("task")})

    def flush(self):
        """Write the queued items that are absent, up to 100 per transaction, each under an Absent condition.

        A batch that is cancelled (another writer created one of its items meanwhile) falls back to one
        conditional put per item, so the result never depends on the batching."""
        queued, self.pending = self.pending, []
        first = {}
        for item, kind in queued:
            key = (item["pk"], item["sk"])
            if key in first:
                self._existing(item, kind, first[key][0])
            else:
                first[key] = (item, kind)
        absent = []
        for key, (item, kind) in first.items():
            current = self.store.get(*key)
            if current is None:
                absent.append((item, kind))
            else:
                self._existing(item, kind, current)
        for start in range(0, len(absent), 100):
            chunk = absent[start:start + 100]
            try:
                self.store.transact([Put(item, Absent()) for item, _kind in chunk])
                self.added.update(kind for _item, kind in chunk)
            except Cancelled:
                for item, kind in chunk:
                    if self.store.put_if_absent(item):
                        self.added[kind] += 1
                    else:
                        self._existing(item, kind, self.store.get(item["pk"], item["sk"]))

    def task(self, root, task_dir):
        raw = (task_dir / "task.json").read_bytes()
        task = json.loads(raw)
        if task.get("id") != task_dir.name:
            self.errors.append({"task": task_dir.name, "error": "task.json id differs from its directory"})
            return None
        events, source_sha = task_events(task, raw)
        if model.render_task(model.project(events)) != raw:
            self.errors.append({"task": task["id"], "error": "task.json is not in tasks.py's save format"})
        tid = task["id"]
        for event in events:
            self.put(model.event_key(tid, event["seq"]), {"doc": model.event_doc(event),
                     **({"source_sha256": source_sha} if event["seq"] == 1 else {})}, "event")
        seq = len(events)
        for key, attrs in model.owned_index(tid, task, seq).items():
            self.put(key, attrs, "linear-child" if key[0] == "U#LINEAR" else "index")
        for pane in sorted(model.bound_panes(task)):
            for owner in sorted(model.owners_of(task)):
                self.put(model.pane_key(owner, pane), {"task": tid, "attempt": 0}, "pane")
        for path in task_dir.rglob("*"):
            if path.is_file() and path.parent.name == "read" and path.parent.parent.name == "inbox":
                number = int(INBOX_ATTEMPT.match(path.name).group(1)) if INBOX_ATTEMPT.match(path.name) else 0
                self.put(model.ack_key(tid, number, path.name), {"at": "imported"}, "ack")
        partitions = set()
        for kind, number, name, raw_file in self.worker_files(task_dir):
            partitions.add(number)
            pk = model.worker_pk(tid, number)
            attrs = body_attrs(raw_file)
            if kind == "MSG":
                self.put((pk, "MSG#" + name), attrs, "message")
            elif kind == "HEF":
                lines = raw_file.decode("utf-8").splitlines(keepends=True)
                for index, line in enumerate(lines):
                    self.put((pk, f"HE#{index:06d}"), {"body": line}, "hook-event")
                self.put((pk, "HEF"), {"lines": len(lines), "sha256": attrs["sha256"], "size": attrs["size"]},
                         "hook-events-file")
            else:
                if kind in model_state_kinds():
                    attrs["ver"] = 1
                self.put((pk, kind), attrs, kind.lower())
        for number in sorted(partitions):
            self.put(("T#" + tid, f"WP#{number:04d}"), {"attempt": number}, "worker-partition")
        for rel in evidence_paths(task):
            source = task_dir / rel
            if not source.is_file():
                continue
            data = source.read_bytes()
            sha = hashlib.sha256(data).hexdigest()
            if self.blob_dir:
                write_blob(self.blob_dir, data, sha)
                self.put(model.blob_key(sha), {"size": len(data), "location": "local"}, "blob")
            self.put(("T#" + tid, "FILE#" + rel), {"sha256": sha, "size": len(data)}, "evidence")
        self.flush()
        self.put(model.head_key(tid), model.head_attrs(task, seq), "head")
        self.flush()
        return task

    def worker_files(self, task_dir):
        inbox = task_dir / "inbox"
        if inbox.is_dir():
            for folder in (inbox, inbox / "read"):
                if not folder.is_dir():
                    continue
                for path in sorted(folder.iterdir()):
                    if path.is_file() and not path.name.startswith("."):
                        match = INBOX_ATTEMPT.match(path.name)
                        yield "MSG", int(match.group(1)) if match else 0, path.name, path.read_bytes()
        for path in sorted(task_dir.iterdir()):
            for pattern, kind in WORKER_FILES.items():
                match = pattern.fullmatch(path.name)
                if match and path.is_file():
                    yield kind, int(match.group(1)), path.name, path.read_bytes()

    def lineage(self, root, tasks):
        folder = root / ".quota-lineage"
        if not folder.is_dir():
            return
        members_by_origin = {}
        for task in tasks:
            if task.get("origin"):
                members_by_origin.setdefault(model.lineage_origin_key(task["origin"]), set()).add(task["id"])
        by_id = {task["id"]: task for task in tasks}
        for path in sorted(folder.glob("*.jsonl")):
            origin_key = path.stem
            raw = path.read_bytes()
            lines = raw.decode("utf-8").splitlines(keepends=True)
            chain_head, entries = None, []
            try:
                entries, heads = model.verify_lineage_chain(lines)
                chain_head = heads[-1] if heads else None
            except (model.Rejected, ValueError, KeyError, TypeError) as error:
                self.errors.append({"lineage": origin_key, "error": str(error)})
            members = set(members_by_origin.get(origin_key, set()))
            for task_id in list(members):
                members.update((by_id[task_id].get("lineage") or {}).get("members") or [])
            attempts = {task_id: [a.get("number") for a in by_id[task_id].get("attempts") or []]
                        for task_id in members if task_id in by_id}
            for index, line in enumerate(lines, 1):
                self.put(model.lineage_entry_key(origin_key, index),
                         {"line": line, "sha256": hashlib.sha256(line.encode()).hexdigest()}, "lineage-entry")
            self.put(model.lineage_head_key(origin_key), {
                "origin_key": origin_key, "spent_keys": model.lineage_spent_keys(attempts, entries),
                "members": sorted(members), "chain_head": chain_head, "entries": len(lines), "ver": 1,
                "sha256": hashlib.sha256(raw).hexdigest()}, "lineage")
            self.put(model.index_key("LIN", origin_key), {"origin_key": origin_key}, "index")

    def linear_parents(self, tasks):
        parents = {}
        for task in tasks:
            link = task.get("linear") or {}
            if link.get("parent"):
                parents.setdefault(link["parent"], set()).add(task["id"])
        for parent, members in sorted(parents.items()):
            self.put(model.linear_parent_key(parent), {"tasks": sorted(members), "ver": 1}, "linear-parent")

    def records(self, root):
        for name, key in RECORDS.items():
            path = root / name
            if path.is_file():
                self.put(model.record_key(key), body_attrs(path.read_bytes()), "record")

    def journal(self, root):
        folder = root / "journal"
        if not folder.is_dir():
            return
        for path in sorted(folder.glob("*.md")):
            day = path.stem
            lines = path.read_bytes().decode("utf-8").splitlines(keepends=True)
            for index, line in enumerate(lines, 1):
                self.put((model.journal_pk(day), f"L#{index:06d}"), {"text": line}, "journal")
            self.put(model.index_key("JOURNAL", day), {"day": day}, "index")

    def run(self, root):
        root = Path(root)
        tasks = []
        for task_dir in sorted(path for path in root.iterdir() if TASK_DIR.fullmatch(path.name)):
            if (task_dir / "task.json").is_file():
                task = self.task(root, task_dir)
                if task:
                    tasks.append(task)
        self.linear_parents(tasks)
        self.lineage(root, tasks)
        self.records(root)
        self.journal(root)
        self.flush()
        return {"tasks": len(tasks), "added": sum(self.added.values()), "existing": sum(self.existing.values()),
                "added_by_kind": dict(sorted(self.added.items())),
                "existing_by_kind": dict(sorted(self.existing.items())),
                "conflicts": self.conflicts, "errors": self.errors}


def model_state_kinds():
    return {"CHK", "HOOK", "DIG"}


def import_ledger(root, store, blob_dir=None):
    return Importer(store, blob_dir).run(root)


def open_store(spec):
    if not spec.startswith("sqlite:"):
        raise SystemExit("--to must be sqlite:<path> (the DynamoDB import runs through the control function, M5)")
    return SqliteItemStore(spec[len("sqlite:"):])


def main(argv=None):
    cli = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    cli.add_argument("--from", dest="source", required=True)
    cli.add_argument("--to", required=True)
    cli.add_argument("--blobs")
    cli.add_argument("--receipt")
    args = cli.parse_args(argv)
    store = open_store(args.to)
    blob_dir = args.blobs or str(Path(args.to[len("sqlite:"):]).expanduser().parent / "blobs")
    receipt = import_ledger(Path(args.source), store, blob_dir)
    text = json.dumps(receipt, indent=2, ensure_ascii=False)
    if args.receipt:
        Path(args.receipt).write_text(text + "\n", encoding="utf-8")
    print(json.dumps({key: receipt[key] for key in ("tasks", "added", "existing")} |
                     {"conflicts": len(receipt["conflicts"]), "errors": len(receipt["errors"])}))
    return 0 if not receipt["errors"] else 1


if __name__ == "__main__":
    sys.exit(main())
