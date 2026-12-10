#!/usr/bin/env python3
"""Export an ItemStore back to today's file ledger layout (design 5898e407e00a4d22 4.5 rollback, C10).

The exporter enumerates tasks, lineages and journal days through the IDX# partitions and writes
<task>/task.json (render_task of the replayed events), inbox/ and inbox/read/ messages, checklist-,
state-, digest-, events- and envelope- files, check evidence from local blobs, .quota-lineage chains,
linear-*.json and journal/*.md. Files are written 0600 in 0700 directories through a temporary file and
a rename. The destination must be empty or absent: export never merges into a live ledger.

Usage: ledger_export.py --from sqlite:<path> --to files:<dir> [--blobs <dir>]
"""

import argparse
import json
import os
from pathlib import Path
import sys
import tempfile

import ledger_model as model
from ledger_import import RECORDS, body_bytes
from item_store import SqliteItemStore

WORKER_NAMES = {"CHK": "checklist-{n}.json", "HOOK": "state-{n}.json", "DIG": "digest-{n}.json",
                "ENV": "envelope-{n}.json", "HEF": "events-{n}.jsonl"}


def write_file(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".export-", dir=path.parent)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


def task_ids(store):
    return [item["task"] for item in store.query("IDX#TASK")]


def export_task(store, task_id, dest, blob_dir):
    items = store.query("T#" + task_id)
    events = [json.loads(item["doc"]) for item in items if item["sk"].startswith("EV#")]
    projection = model.project(events)
    directory = dest / task_id
    write_file(directory / "task.json", model.render_task(projection))
    written = 1
    acked = {item["sk"].split("#", 2)[2] for item in items if item["sk"].startswith("ACK#")}
    partitions = {item["attempt"] for item in items if item["sk"].startswith("WP#")}
    partitions.update(range(1, len(projection.get("attempts") or []) + 1))
    for number in sorted(partitions):
        worker = store.query(model.worker_pk(task_id, number))
        lines = [item for item in worker if item["sk"].startswith("HE#")]
        for item in worker:
            sk = item["sk"]
            if sk.startswith("MSG#"):
                name = sk[4:]
                write_file(directory / "inbox" / ("read" if name in acked else "") / name, body_bytes(item))
            elif sk == "HEF":
                write_file(directory / WORKER_NAMES["HEF"].format(n=number),
                           "".join(line["body"] for line in lines).encode("utf-8"))
            elif sk in WORKER_NAMES:
                write_file(directory / WORKER_NAMES[sk].format(n=number), body_bytes(item))
            else:
                continue
            written += 1
    for item in items:
        if item["sk"].startswith("FILE#") and blob_dir:
            source = Path(blob_dir) / "sha256" / item["sha256"][:2] / item["sha256"]
            if source.is_file():
                write_file(directory / item["sk"][5:], source.read_bytes())
                written += 1
    return written


def export_ledger(store, dest, blob_dir=None):
    dest = Path(dest)
    if dest.exists() and any(dest.iterdir()):
        raise SystemExit(f"export destination {dest} is not empty")
    dest.mkdir(mode=0o700, parents=True, exist_ok=True)
    files = tasks = 0
    for task_id in task_ids(store):
        files += export_task(store, task_id, dest, blob_dir)
        tasks += 1
    for index in store.query("IDX#LIN"):
        origin_key = index["origin_key"]
        lines = store.query("LIN#" + origin_key, prefix="E#")
        write_file(dest / ".quota-lineage" / (origin_key + ".jsonl"), "".join(item["line"] for item in lines).encode())
        files += 1
    if (dest / ".quota-lineage").exists():
        os.chmod(dest / ".quota-lineage", 0o700)
    for name, key in RECORDS.items():
        item = store.get(*model.record_key(key))
        if item:
            write_file(dest / name, body_bytes(item))
            files += 1
    for index in store.query("IDX#JOURNAL"):
        day = index["day"]
        lines = store.query(model.journal_pk(day))
        write_file(dest / "journal" / (day + ".md"), "".join(item["text"] for item in lines).encode("utf-8"))
        files += 1
    return {"tasks": tasks, "files": files}


def main(argv=None):
    cli = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    cli.add_argument("--from", dest="source", required=True)
    cli.add_argument("--to", required=True)
    cli.add_argument("--blobs")
    args = cli.parse_args(argv)
    if not args.source.startswith("sqlite:") or not args.to.startswith("files:"):
        raise SystemExit("usage: --from sqlite:<path> --to files:<dir>")
    path = args.source[len("sqlite:"):]
    store = SqliteItemStore(path)
    blob_dir = args.blobs or str(Path(path).expanduser().parent / "blobs")
    print(json.dumps(export_ledger(store, args.to[len("files:"):], blob_dir)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
