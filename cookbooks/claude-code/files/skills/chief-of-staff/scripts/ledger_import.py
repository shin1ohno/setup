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
       ledger_import.py --from <state dir> --to remote:<config.json> [--manifest <file>] [--max-requests N]
                        [--ttl-seconds N] [--receipt <file>]
The importer reads the source and never writes, locks or deletes anything in it.

Remote mode (M5, design 13): the same items go to the control function's `import` command, at most 100 per
request, signed with SigV4 as the cos-ledger-controller role (RoleSession below). The function puts each
item only if it is absent (import_items, the same code the local mode runs), so the import stays idempotent on
the server. A local manifest remembers which items the server already holds, so a 5-minute loop sends only new
or changed items; --max-requests bounds one run, and the next run continues where it stopped.
"""

import argparse
import base64
from collections import Counter
from dataclasses import dataclass
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

import ledger_model as model
import sigv4
from item_store import Absent, Cancelled, MAX_OPERATIONS, Put, SqliteItemStore, item_size, validate_item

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
CONTROLLER_ROLE = "cos-ledger-controller"
CONTROLLER_CALLER = re.compile(r"arn:aws:sts::[0-9]{12}:assumed-role/" + CONTROLLER_ROLE + r"/[A-Za-z0-9+=,.@_-]{2,64}")
REQUEST_BYTES = 3 * 1024 * 1024     # below the function URL's 6 MB request limit and the 4 MB transaction limit
DENIED_HOSTS = frozenset({"dgyk09tw31", "sh1-dev-instance-1"})   # design 4.4: work hosts never reach AWS
RETRIES = 3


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


def existing_result(item, current):
    return {"status": "existing", "same": current == item, "held_by": current.get("task") if current else None}


def _chunks(items, limit=MAX_OPERATIONS, budget=REQUEST_BYTES):
    """Consecutive runs of at most `limit` items and about `budget` bytes of canonical JSON."""
    chunk, size = [], 0
    for item in items:
        weight = item_size(item) + 2
        if chunk and (len(chunk) >= limit or size + weight > budget):
            yield chunk
            chunk, size = [], 0
        chunk.append(item)
        size += weight
    if chunk:
        yield chunk


def import_items(store, items):
    """Put each item only if its key is absent; never overwrite. One result per item, in order:
    {"status": "added"} or {"status": "existing", "same": bool, "held_by": task}.

    Absent items go in transactions of at most 100 puts, each under an Absent condition. A cancelled
    transaction (another writer created one of its items meanwhile) falls back to one conditional put per
    item, so the result never depends on the batching. The local mode and the control function's `import`
    command both run this function, so they keep the same idempotency."""
    results = [None] * len(items)
    absent = []
    for index, item in enumerate(items):
        current = store.get(item["pk"], item["sk"])
        if current is None:
            absent.append(index)
        else:
            results[index] = existing_result(item, current)
    position = 0
    for chunk in _chunks([items[index] for index in absent]):
        indexes = absent[position:position + len(chunk)]
        position += len(chunk)
        try:
            store.transact([Put(item, Absent()) for item in chunk])
            for index in indexes:
                results[index] = {"status": "added"}
        except Cancelled:
            for index, item in zip(indexes, chunk):
                if store.put_if_absent(item):
                    results[index] = {"status": "added"}
                else:
                    results[index] = existing_result(item, store.get(item["pk"], item["sk"]))
    return results


class Importer:
    def __init__(self, store, blob_dir=None, *, sink=None, ttl=None):
        """store: an ItemStore for the local mode; sink: a callable items -> results (RemoteSink) for the
        remote mode. ttl (epoch seconds) is stamped on every item, for the smoke namespace (design 4.6)."""
        self.store, self.blob_dir, self.ttl = store, blob_dir, ttl
        self.sink = sink or (lambda items: import_items(self.store, items))
        self.added, self.existing = Counter(), Counter()
        self.conflicts, self.errors = [], []
        self.pending = []

    def put(self, key, attrs, kind):
        """Queue one item; flush() writes it only if absent. Nothing is ever overwritten."""
        item = {"pk": key[0], "sk": key[1], **attrs}
        if self.ttl is not None:
            item["ttl"] = self.ttl
        self.pending.append((item, kind))

    def _existing(self, item, kind, result):
        self.existing[kind] += 1
        if not result["same"] and kind not in {"pane"}:
            self.conflicts.append({"kind": kind, "key": [item["pk"], item["sk"]],
                                   "held_by": result.get("held_by"), "wanted_by": item.get("task")})

    def flush(self):
        """Send the queued items to the sink once each (a key queued twice counts as existing)."""
        queued, self.pending = self.pending, []
        first = {}
        for item, kind in queued:
            key = (item["pk"], item["sk"])
            if key in first:
                self._existing(item, kind, existing_result(item, first[key][0]))
            else:
                first[key] = (item, kind)
        entries = list(first.values())
        if not entries:
            return
        results = self.sink([item for item, _kind in entries])
        for (item, kind), result in zip(entries, results):
            if result["status"] == "added":
                self.added[kind] += 1
            elif result["status"] == "existing":
                self._existing(item, kind, result)
            else:
                self.errors.append({"key": [item["pk"], item["sk"]], "kind": kind,
                                    "error": result.get("reason", result["status"])})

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
        raise SystemExit("--to must be sqlite:<path> or remote:<config.json>")
    return SqliteItemStore(spec[len("sqlite:"):])


# ---------------------------------------------------------------------------------------------------------
# Role credentials (design 9.1, 9.2, 11.1: the aws_creds part, kept here until the deploy list gains a file)
#
# base_credentials(profile) asks the AWS CLI for the profile's credentials
# (`aws configure export-credentials --profile <p> --format process`), so static keys and `aws login`
# sessions both work without botocore. RoleSession assumes a ledger role (STS query API signed by sigv4.py,
# XML from STS over HTTPS parsed with xml.etree) and caches it in a 0600 file under a 0700 directory,
# refreshed five minutes before expiry. Errors name the profile, role and AWS error code, never a secret.

STS_VERSION = "2011-06-15"
REFRESH_MARGIN = 300
SESSION_SECONDS = 3600


class CredentialError(Exception):
    """kind is one of: unconfigured (the CLI or profile is missing), credentials_expired (the base
    credential was refused), denied (STS refused this role or session name), network."""

    def __init__(self, kind, detail=""):
        super().__init__(f"{kind}: {detail}" if detail else kind)
        self.kind = kind
        self.detail = detail


@dataclass(frozen=True)
class Session:
    credentials: sigv4.Credentials
    expires: float

    def fresh(self, now):
        return self.expires - REFRESH_MARGIN > now


def _epoch(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def base_credentials(profile, run=subprocess.run):
    """The profile's credentials as the AWS CLI resolves them; never echoes the CLI's output on error."""
    try:
        done = run(["aws", "configure", "export-credentials", "--profile", profile, "--format", "process"],
                   capture_output=True, text=True, timeout=60)
    except FileNotFoundError:
        raise CredentialError("unconfigured", "aws CLI not found") from None
    except subprocess.TimeoutExpired:
        raise CredentialError("network", f"export-credentials for profile {profile} timed out") from None
    if done.returncode != 0:
        stderr = done.stderr or ""
        kind = "credentials_expired" if ("expired" in stderr.lower() or "login" in stderr.lower()) else "unconfigured"
        raise CredentialError(kind, f"export-credentials failed for profile {profile} (exit {done.returncode})")
    try:
        data = json.loads(done.stdout)
        return sigv4.Credentials(data["AccessKeyId"], data["SecretAccessKey"], data.get("SessionToken"))
    except (ValueError, KeyError, TypeError):
        raise CredentialError("unconfigured", f"export-credentials for profile {profile} returned no keys") from None


def _sts_error_code(raw):
    try:
        node = ET.fromstring(raw).find(".//{*}Error/{*}Code")
        return node.text if node is not None else ""
    except ET.ParseError:
        return ""


def assume_role(base, role_arn, session_name, *, region, duration=SESSION_SECONDS,
                opener=urllib.request.urlopen, now=time.time):
    """STS AssumeRole signed with the base credentials. Returns a Session; raises CredentialError."""
    url = f"https://sts.{region}.amazonaws.com/"
    body = urllib.parse.urlencode({"Action": "AssumeRole", "Version": STS_VERSION, "RoleArn": role_arn,
                                   "RoleSessionName": session_name,
                                   "DurationSeconds": str(duration)}).encode("ascii")
    headers = sigv4.sign("POST", url, {"Content-Type": "application/x-www-form-urlencoded; charset=utf-8"},
                         body, region=region, service="sts", credentials=base)
    request = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with opener(request, timeout=15) as response:
            raw = response.read()
    except urllib.error.HTTPError as error:
        code = _sts_error_code(error.read() or b"")
        if code in {"ExpiredToken", "InvalidClientTokenId", "SignatureDoesNotMatch"}:
            raise CredentialError("credentials_expired", f"{code} assuming {role_arn}") from None
        raise CredentialError("denied", f"{code or error.code} assuming {role_arn} as {session_name}") from None
    except (urllib.error.URLError, OSError) as error:
        raise CredentialError("network", f"STS unreachable: {getattr(error, 'reason', error)}") from None
    root = ET.fromstring(raw)
    found = {name: root.find(f".//{{*}}Credentials/{{*}}{name}") for name in
             ("AccessKeyId", "SecretAccessKey", "SessionToken", "Expiration")}
    if any(node is None or not node.text for node in found.values()):
        raise CredentialError("denied", f"AssumeRole on {role_arn} returned no credentials")
    return Session(sigv4.Credentials(found["AccessKeyId"].text, found["SecretAccessKey"].text,
                                     found["SessionToken"].text), _epoch(found["Expiration"].text))


def _private_dir(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)


class RoleSession:
    """Role credentials for one (profile, role, session name), cached in cache_path (0600)."""

    def __init__(self, profile, role_arn, session_name, *, region, cache_path=None,
                 base=base_credentials, assume=assume_role, now=time.time):
        self.profile, self.role_arn, self.session_name, self.region = profile, role_arn, session_name, region
        self.cache_path = Path(cache_path) if cache_path else None
        self._base, self._assume, self._now = base, assume, now
        self._session = None

    def _load(self):
        if not self.cache_path or not self.cache_path.is_file():
            return None
        try:
            data = json.loads(self.cache_path.read_text(encoding="utf-8"))
            if data.get("role") != self.role_arn or data.get("session") != self.session_name:
                return None
            return Session(sigv4.Credentials(data["access_key"], data["secret_key"], data.get("session_token")),
                           float(data["expires"]))
        except (ValueError, KeyError, TypeError, OSError):
            return None

    def _save(self, session):
        if not self.cache_path:
            return
        _private_dir(self.cache_path.parent)
        record = {"role": self.role_arn, "session": self.session_name, "expires": session.expires,
                  "access_key": session.credentials.access_key, "secret_key": session.credentials.secret_key,
                  "session_token": session.credentials.session_token}
        fd, temporary = tempfile.mkstemp(prefix=".creds-", dir=self.cache_path.parent)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            os.fchmod(stream.fileno(), 0o600)
            json.dump(record, stream)
        os.replace(temporary, self.cache_path)

    def credentials(self):
        now = self._now()
        if self._session is None or not self._session.fresh(now):
            cached = self._load()
            if cached is not None and cached.fresh(now):
                self._session = cached
            else:
                self._session = self._assume(self._base(self.profile), self.role_arn, self.session_name,
                                             region=self.region)
                self._save(self._session)
        return self._session.credentials


# ---------------------------------------------------------------------------------------------------------
# Server side: the control function's `import` command (design 13, M5)

class Forbidden(Exception):
    """HTTP 403: the caller is not a cos-ledger-controller session."""


def handle_import(store, request, caller):
    """One `import` command: (status, body). Only a controller role session may import; every item is
    validated and scanned for secret shapes (design 9.5) before anything is written, and a rejected item
    is reported in its own result without stopping the others."""
    if not CONTROLLER_CALLER.fullmatch(caller or ""):
        return 403, {"error": "forbidden", "detail": "import needs a cos-ledger-controller session"}
    items = request.get("items") if isinstance(request, dict) else None
    if request.get("type") != "import" or not isinstance(items, list) or not 1 <= len(items) <= MAX_OPERATIONS:
        return 422, {"error": "rejected", "detail": f"an import carries 1 to {MAX_OPERATIONS} items"}
    results, accepted, positions = [None] * len(items), [], []
    for index, item in enumerate(items):
        try:
            if not isinstance(item, dict):
                raise model.Rejected("an item is an object")
            validate_item(item)
            model.scan_secrets(item, "item")
        except model.Rejected as error:
            results[index] = {"status": "rejected", "reason": str(error)}
            continue
        accepted.append(item)
        positions.append(index)
    try:
        for index, result in zip(positions, import_items(store, accepted) if accepted else []):
            results[index] = result
    except model.Unavailable as error:
        return 503, {"error": "unavailable", "kind": error.kind}
    return 200, {"results": results}


def function_url_event(store, event):
    """A Lambda function URL event (payload v2.0) for the control function's import route -> its response.
    The caller comes from requestContext.authorizer.iam (set by Lambda after SigV4), never from the body."""
    context = event.get("requestContext") or {}
    caller = ((context.get("authorizer") or {}).get("iam") or {}).get("userArn", "")
    method = (context.get("http") or {}).get("method", "")
    body = event.get("body") or ""
    if event.get("isBase64Encoded"):
        body = base64.b64decode(body).decode("utf-8")
    if method != "POST":
        status, payload = 405, {"error": "method"}
    else:
        try:
            request = json.loads(body)
        except ValueError:
            request = None
        if not isinstance(request, dict):
            status, payload = 422, {"error": "rejected", "detail": "the body is a JSON object"}
        else:
            status, payload = handle_import(store, request, caller)
    return {"statusCode": status, "headers": {"content-type": "application/json"},
            "body": json.dumps(payload, ensure_ascii=False)}


# ---------------------------------------------------------------------------------------------------------
# Client side: remote mode

class BudgetSpent(Exception):
    """This run reached --max-requests; the next run continues (keys are idempotent)."""


class Manifest:
    """Items the server is known to hold, by key and digest, so the loop resends only what changed.
    A key whose item differed on the server is remembered as a conflict with its digest, so it is
    reported every run without a request until the local item changes again."""

    def __init__(self, path, target):
        self.path, self.target = (Path(path) if path else None), target
        self.held, self.conflicts = {}, {}
        if self.path and self.path.is_file():
            try:
                data = json.loads(self.path.read_text(encoding="utf-8"))
                if data.get("target") == target:
                    self.held, self.conflicts = data.get("held", {}), data.get("conflicts", {})
            except (ValueError, OSError, AttributeError):
                self.held, self.conflicts = {}, {}

    @staticmethod
    def key(item):
        return item["pk"] + "\t" + item["sk"]

    @staticmethod
    def digest(item):
        return hashlib.sha256(model.canonical(item).encode("utf-8")).hexdigest()[:32]

    def known(self, item):
        key, digest = self.key(item), self.digest(item)
        if self.held.get(key) == digest:
            return {"status": "existing", "same": True, "held_by": None}
        conflict = self.conflicts.get(key)
        if conflict and conflict.get("digest") == digest:
            return {"status": "existing", "same": False, "held_by": conflict.get("held_by")}
        return None

    def record(self, item, result):
        key, digest = self.key(item), self.digest(item)
        if result["status"] == "added" or (result["status"] == "existing" and result["same"]):
            self.held[key] = digest
            self.conflicts.pop(key, None)
        elif result["status"] == "existing":
            self.conflicts[key] = {"digest": digest, "held_by": result.get("held_by")}

    def save(self):
        if not self.path:
            return
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd, temporary = tempfile.mkstemp(prefix=".manifest-", dir=self.path.parent)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump({"schema": 1, "target": self.target, "held": self.held, "conflicts": self.conflicts},
                      stream, separators=(",", ":"))
        os.replace(temporary, self.path)


class RemoteSink:
    """Sends items to the control function's `import` command, SigV4-signed with role credentials.

    credentials: an object with .credentials() -> sigv4.Credentials (RoleSession).
    Errors: Forbidden (403, the role may not import), model.Rejected (4xx), model.Unavailable after
    RETRIES retries of 429/5xx/network, BudgetSpent once max_requests requests were sent."""

    def __init__(self, url, credentials, *, region, manifest=None, max_requests=None, pace=0.0,
                 opener=urllib.request.urlopen, sleep=time.sleep):
        self.url, self.credentials, self.region = url, credentials, region
        self.manifest = manifest or Manifest(None, url)
        self.max_requests, self.pace, self.opener, self.sleep = max_requests, pace, opener, sleep
        self.requests, self.sent, self.cached, self.added, self.withheld = 0, 0, 0, 0, 0

    def _post(self, payload):
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        for attempt in range(RETRIES + 1):
            if self.max_requests is not None and self.requests >= self.max_requests:
                raise BudgetSpent(self.requests)
            if self.requests and self.pace:
                self.sleep(self.pace)
            headers = sigv4.sign("POST", self.url, {"Content-Type": "application/json"}, data,
                                 region=self.region, service="lambda", credentials=self.credentials.credentials())
            request = urllib.request.Request(self.url, data=data, headers=headers, method="POST")
            self.requests += 1
            try:
                with self.opener(request, timeout=30) as response:
                    return json.loads(response.read() or b"{}")
            except urllib.error.HTTPError as error:
                try:
                    body = json.loads(error.read() or b"{}")
                except ValueError:
                    body = {}
                if error.code == 403:
                    raise Forbidden(body.get("detail") or body.get("Message") or "forbidden") from None
                if error.code == 503 and body.get("error") == "not_deployed":
                    raise model.Unavailable("unconfigured", "the control function is not deployed") from None
                if error.code not in {429, 500, 502, 503, 504}:
                    raise model.Rejected(f"HTTP {error.code}: {body.get('detail') or body.get('error') or ''}") from None
                kind = "throttled" if error.code == 429 or body.get("kind") == "throttled" else "network"
            except (urllib.error.URLError, OSError, socket.timeout) as error:
                kind, _reason = "network", getattr(error, "reason", error)
            if attempt < RETRIES:
                self.sleep(min(8.0, 2 ** attempt) * (0.5 + random_fraction()))
        raise model.Unavailable(kind, f"control function after {RETRIES} retries")

    def __call__(self, items):
        results = [None] * len(items)
        outgoing = []
        for index, item in enumerate(items):
            known = self.manifest.known(item)
            if known is not None:
                results[index] = known
                self.cached += 1
                continue
            try:
                validate_item(item)
                model.scan_secrets(item, "item")   # a blocked value never leaves the host (design 9.5)
            except model.Rejected as error:
                results[index] = {"status": "rejected", "reason": str(error)}
                self.withheld += 1
                continue
            outgoing.append(index)
        position = 0
        for chunk in _chunks([items[index] for index in outgoing]):
            indexes = outgoing[position:position + len(chunk)]
            position += len(chunk)
            response = self._post({"type": "import", "items": chunk})
            answers = response.get("results")
            if not isinstance(answers, list) or len(answers) != len(chunk):
                raise model.Rejected("the import response does not answer every item")
            self.sent += len(chunk)
            for index, item, result in zip(indexes, chunk, answers):
                results[index] = result
                self.manifest.record(item, result)
                self.added += result.get("status") == "added"
        return results


def random_fraction():
    return int.from_bytes(os.urandom(2), "big") / 65535


def load_remote_config(path, hostname=None):
    """The cos-ledger-client config (design 4.4), checked to fail closed: a work boundary or a work host
    never reaches AWS."""
    try:
        config = json.loads(Path(path).expanduser().read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise model.Unavailable("unconfigured", f"{path}: {error.__class__.__name__}") from None
    if config.get("boundary") != "personal":
        raise model.Unavailable("unconfigured", "remote import needs boundary personal")
    host = (hostname if hostname is not None else socket.gethostname().split(".")[0]).lower()
    if host in DENIED_HOSTS:
        raise model.Unavailable("unconfigured", f"host {host} never reaches the personal ledger")
    for field in ("region", "source_profile", "session_name"):
        if not isinstance(config.get(field), str) or not config[field]:
            raise model.Unavailable("unconfigured", f"config has no {field}")
    if not (config.get("urls") or {}).get("control") or not (config.get("roles") or {}).get("controller"):
        raise model.Unavailable("unconfigured", "config has no control URL or controller role")
    return config


def remote_import(root, sink, *, ttl=None):
    """Run the importer through a RemoteSink. Returns the receipt; complete is False when the run stopped
    at its request budget (the next run continues)."""
    importer = Importer(None, None, sink=sink, ttl=ttl)
    complete = True
    try:
        receipt = importer.run(root)
    except BudgetSpent:
        complete = False
        receipt = {"tasks": None, "added": sum(importer.added.values()), "existing": sum(importer.existing.values()),
                   "added_by_kind": dict(sorted(importer.added.items())),
                   "existing_by_kind": dict(sorted(importer.existing.items())),
                   "conflicts": importer.conflicts, "errors": importer.errors}
    finally:
        sink.manifest.save()
    receipt.update({"complete": complete, "requests": sink.requests, "sent": sink.sent, "cached": sink.cached,
                    "withheld": sink.withheld, "server_added": sink.added})
    return receipt


def open_remote(spec, args):
    config = load_remote_config(spec[len("remote:"):])
    state = Path(os.environ.get("COS_LEDGER_STATE") or "~/.local/state/cos-ledger").expanduser()
    session = RoleSession(config["source_profile"], config["roles"]["controller"], config["session_name"],
                                    region=config["region"], cache_path=state / "creds" / "import.json")
    manifest = Manifest(args.manifest or state / "import-manifest.json", config["urls"]["control"])
    return RemoteSink(config["urls"]["control"], session, region=config["region"], manifest=manifest,
                      max_requests=args.max_requests, pace=args.pace)


def main(argv=None):
    cli = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    cli.add_argument("--from", dest="source", required=True)
    cli.add_argument("--to", required=True)
    cli.add_argument("--blobs")
    cli.add_argument("--receipt")
    cli.add_argument("--manifest", help="remote mode: items the server holds (default <state>/import-manifest.json)")
    cli.add_argument("--max-requests", type=int, default=None, help="remote mode: stop after this many requests")
    cli.add_argument("--pace", type=float, default=4.0,
                     help="remote mode: seconds between requests (100 items / 4 s = 25 writes/s, design 8.4)")
    cli.add_argument("--ttl-seconds", type=int, default=None,
                     help="stamp ttl = now + N on every item (smoke namespace, design 4.6)")
    args = cli.parse_args(argv)
    ttl = int(time.time()) + args.ttl_seconds if args.ttl_seconds else None
    if args.to.startswith("remote:"):
        try:
            sink = open_remote(args.to, args)
            receipt = remote_import(Path(args.source), sink, ttl=ttl)
        except (model.Unavailable, model.Rejected, Forbidden, CredentialError) as error:
            print(json.dumps({"error": error.__class__.__name__, "detail": str(error)}), file=sys.stderr)
            return 2
    else:
        store = open_store(args.to)
        blob_dir = args.blobs or str(Path(args.to[len("sqlite:"):]).expanduser().parent / "blobs")
        receipt = Importer(store, blob_dir, ttl=ttl).run(Path(args.source))
    text = json.dumps(receipt, indent=2, ensure_ascii=False)
    if args.receipt:
        Path(args.receipt).write_text(text + "\n", encoding="utf-8")
    summary = {key: receipt[key] for key in ("tasks", "added", "existing")}
    summary |= {"conflicts": len(receipt["conflicts"]), "errors": len(receipt["errors"])}
    summary |= {key: receipt[key] for key in ("complete", "requests", "sent", "cached", "server_added")
                if key in receipt}
    print(json.dumps(summary))
    return 0 if not receipt["errors"] else 1


if __name__ == "__main__":
    sys.exit(main())
