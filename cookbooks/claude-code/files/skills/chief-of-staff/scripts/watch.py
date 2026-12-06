#!/usr/bin/env python3
"""Standard Chief of Staff watcher: wake the controller when a live worker needs it.

`watch.py run --owner OWNER` watches every task of OWNER in state starting or
running whose latest attempt has no ended_at, all routes included. It polls and
exits 0 with one line naming the cause when one of these appears:

- envelope-<attempt>.json in the task directory;
- an inbox message of kind question, done, failed, blocked or wait whose file
  name is not listed in the task's seen-inbox.txt (step and note never wake);
- an hc-route terminal that `hc get --json` reports blocked, or confirms absent
  (exit 3 with error kind not_found, or a terminal no longer live);
- the time limit (heartbeat).

Agent-route attempts have no terminal: only their files are watched. An `hc get`
that fails any other way (an unreachable machine, a timeout) does not wake. A
terminal condition this owner's watcher already reported is kept in
<state>/watchers/<key>.seen.json and does not wake a re-armed watcher; it is
forgotten once the terminal is seen healthy again. An empty watch set exits at
once with "no live attempts".

While it runs, <state>/watchers/<key>.json (key: the first 16 hex digits of
sha256(owner)) holds {owner, pid, started_at, expires_at, tasks}, written
atomically and removed on every exit path, SIGTERM included.

`watch.py status [--owner OWNER]` is read-only. Without --owner it resolves this
terminal's owner with the Herdr skill's `caller-context.py resolve`. It prints
{owner, live, unguarded, armed}: live attempts, the non-agent ones among them
(the harness notifies the controller when an agent-route worker finishes), and
whether a watcher record for the owner names a live pid and an unexpired time.
"""

import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time


LIVE_STATES = ("starting", "running")
WAKE_KINDS = ("question", "done", "failed", "blocked", "wait")
HC_TIMEOUT = 10
CALLER_TIMEOUT = 4


def state_root():
    return Path(os.environ.get(
        "COS_STATE_DIR", "~/.local/state/chief-of-staff")).expanduser().resolve()


def caller_context():
    return Path(os.environ.get(
        "COS_CALLER_CONTEXT", "~/.agents/skills/herdr/caller-context.py")).expanduser()


def owner_key(owner):
    return hashlib.sha256(owner.encode("utf-8")).hexdigest()[:16]


def record_path(root, owner):
    return root / "watchers" / (owner_key(owner) + ".json")


def seen_path(root, owner):
    return root / "watchers" / (owner_key(owner) + ".seen.json")


def iso(moment):
    return moment.isoformat(timespec="seconds")


def live_attempts(root, owner):
    """Tasks of owner in a live state whose latest attempt has not ended."""
    found = []
    for path in sorted(root.glob("*/task.json")):
        try:
            task = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if not isinstance(task, dict) or task.get("owner") != owner:
            continue
        attempts = task.get("attempts")
        if task.get("state") not in LIVE_STATES or not isinstance(attempts, list) or not attempts:
            continue
        last = attempts[-1]
        if not isinstance(last, dict) or last.get("ended_at"):
            continue
        found.append({"task": task.get("id") or path.parent.name,
                      "attempt": last.get("number") or len(attempts),
                      "route": last.get("route") or "herdr",
                      "terminal": last.get("terminal_id") or last.get("pane")})
    return found


def public(item):
    return {key: item[key] for key in ("task", "attempt", "route")}


def write_json(path, data):
    """Atomic private write."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix="." + path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(data, stream, ensure_ascii=False)
            stream.write("\n")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def read_json(path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def seed_seen(task_dir):
    try:
        return set(task_dir.joinpath("seen-inbox.txt").read_text(encoding="utf-8").split())
    except OSError:
        return set()


def inbox_wake(task_dir, seen):
    """Kind of the first unseen waking message, marking each message seen."""
    try:
        names = sorted(n for n in os.listdir(task_dir / "inbox")
                       if n.endswith(".json") and not n.startswith("."))
    except OSError:
        return None
    for name in names:
        if name in seen:
            continue
        seen.add(name)
        message = read_json(task_dir / "inbox" / name, {})
        kind = message.get("kind") if isinstance(message, dict) else None
        if kind in WAKE_KINDS:
            return kind
    return None


def terminal_condition(terminal):
    """'blocked', 'gone', 'ok', or None when hc cannot tell (no wake)."""
    try:
        result = subprocess.run(["hc", "get", "--json", terminal], capture_output=True, text=True,
                                stdin=subprocess.DEVNULL, timeout=HC_TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return None
    try:
        info = json.loads(result.stdout)
    except ValueError:
        return None
    if not isinstance(info, dict):
        return None
    if result.returncode:
        error = info.get("error")
        absent = result.returncode == 3 and isinstance(error, dict) and error.get("kind") == "not_found"
        return "gone" if absent else None
    state = info.get("state")
    if not isinstance(state, str):
        return None
    if state != "live":
        return "gone"
    status = info.get("status")
    return "blocked" if isinstance(status, dict) and status.get("state") == "blocked" else "ok"


def run(args):
    root = state_root()
    owner = args.owner
    items = live_attempts(root, owner)
    if not items:
        print("wake: no live attempts for " + owner)
        return 0
    record = record_path(root, owner)
    started = datetime.now(timezone.utc)
    pid = os.getpid()

    def remove_record():
        if read_json(record, {}).get("pid") == pid:
            try:
                record.unlink()
            except FileNotFoundError:
                pass

    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, terminate)
    deadline = time.monotonic() + args.max_seconds
    written = None
    seen_inbox = {}
    try:
        while True:
            items = live_attempts(root, owner)
            if not items:
                print("wake: no live attempts for " + owner)
                return 0
            tasks = [public(item) for item in items]
            if tasks != written:
                write_json(record, {"owner": owner, "pid": pid, "started_at": iso(started),
                                    "expires_at": iso(started + timedelta(seconds=args.max_seconds)),
                                    "tasks": tasks})
                written = tasks
            reported = read_json(seen_path(root, owner), [])
            reported = [r for r in reported if isinstance(r, dict)] if isinstance(reported, list) else []
            for item in items:
                task_dir = root / item["task"]
                label = "%s attempt %s" % (item["task"], item["attempt"])
                if (task_dir / ("envelope-%s.json" % item["attempt"])).exists():
                    print("wake: envelope " + label)
                    return 0
                if item["task"] not in seen_inbox:
                    seen_inbox[item["task"]] = seed_seen(task_dir)
                seen = seen_inbox[item["task"]]
                kind = inbox_wake(task_dir, seen)
                if kind:
                    print("wake: %s from %s" % (kind, label))
                    return 0
                if item["route"] != "hc" or not item["terminal"]:
                    continue
                condition = terminal_condition(item["terminal"])
                key = {"task": item["task"], "attempt": item["attempt"], "terminal": item["terminal"]}
                if condition == "ok":
                    kept = [r for r in reported if {k: r.get(k) for k in key} != key]
                    if kept != reported:
                        write_json(seen_path(root, owner), kept)
                        reported = kept
                elif condition in ("blocked", "gone"):
                    entry = dict(key, condition=condition)
                    if entry not in reported:
                        write_json(seen_path(root, owner), reported + [entry])
                        print("wake: terminal %s is %s (%s)" % (item["terminal"], condition, label))
                        return 0
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                print("wake: heartbeat after %d s" % args.max_seconds)
                return 0
            time.sleep(min(args.interval, remaining))
    finally:
        remove_record()


def resolve_owner():
    result = subprocess.run([sys.executable, str(caller_context()), "resolve"], capture_output=True,
                            text=True, stdin=subprocess.DEVNULL, timeout=CALLER_TIMEOUT)
    found = json.loads(result.stdout) if result.returncode == 0 else {}
    if isinstance(found, dict) and found.get("verified"):
        if found.get("owner"):
            return found["owner"]
        if found.get("socket") and found.get("pane_id"):
            return found["socket"] + "#" + found["pane_id"]
    raise ValueError("caller context is not verified")


def pid_alive(pid):
    if type(pid) is not int or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def armed(root, owner):
    record = read_json(record_path(root, owner), None)
    if not isinstance(record, dict) or record.get("owner") != owner:
        return False
    try:
        expires = datetime.fromisoformat(record["expires_at"])
    except (KeyError, TypeError, ValueError):
        return False
    if expires.tzinfo is None or expires <= datetime.now(timezone.utc):
        return False
    return pid_alive(record.get("pid"))


def status(args):
    root = state_root()
    owner = args.owner or resolve_owner()
    live = [public(item) for item in live_attempts(root, owner)] if root.is_dir() else []
    unguarded = [item for item in live if item["route"] != "agent"]
    print(json.dumps({"owner": owner, "live": live, "unguarded": unguarded,
                      "armed": armed(root, owner)}))
    return 0


def positive(value):
    number = float(value)
    if number <= 0:
        raise argparse.ArgumentTypeError("must be positive")
    return number


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    run_parser = sub.add_parser("run", help="Wait until a live worker needs the controller")
    run_parser.add_argument("--owner", required=True)
    run_parser.add_argument("--max-seconds", type=positive, default=3600)
    run_parser.add_argument("--interval", type=positive, default=30, help=argparse.SUPPRESS)
    status_parser = sub.add_parser("status", help="Read-only: live, unguarded and armed")
    status_parser.add_argument("--owner")
    args = parser.parse_args(argv)
    try:
        return run(args) if args.command == "run" else status(args)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(json.dumps({"error": str(error) if isinstance(error, ValueError) else type(error).__name__}),
              file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
