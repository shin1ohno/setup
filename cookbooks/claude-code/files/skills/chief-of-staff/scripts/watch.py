#!/usr/bin/env python3
"""Standard Chief of Staff watcher: wake the controller when a live worker needs it.

`watch.py run --owner OWNER` watches every task of OWNER in state starting or
running whose latest attempt has no ended_at, all routes included. It polls and
exits 0 with one line naming the cause when one of these appears:

- envelope-<attempt>.json in the task directory;
- an unread inbox message of kind question, done, failed, blocked or wait that
  `tasks.py inbox` would list as a message: the same file name, attempt, nonce
  and field checks (step and note never wake; a rejected or ignored file never
  wakes; a message acknowledged with `tasks.py inbox-ack` has left inbox/);
- an hc-route terminal that `hc get --json` reports blocked, or confirms absent
  (exit 3 with error kind not_found, or a terminal no longer live);
- an event the PR window gate's guard (pr_gate.py) appended to
  <state>/watchers/<key>.pr-events.jsonl: a pull request it merged or closed.
  Each event wakes once; <key>.pr-seen.json counts the events already reported;
- the time limit (heartbeat).

After each wake (not after a signal) it runs `pr_gate.py sweep --owner OWNER`
once, the backstop that closes this owner's armed, open, overdue pull requests
when their guard died; there is no timer. Each sweep action adds one line
"sweep: <action> <url> (<reason>)" after the wake line; a sweep that does
nothing prints nothing, and one that fails prints "sweep: failed (...)".

Agent-route attempts have no terminal: only their files are watched. An `hc get`
that fails any other way (an unreachable machine, a timeout) does not wake. A
terminal condition this owner's watcher already reported is kept in
<state>/watchers/<key>.seen.json and does not wake a re-armed watcher; it is
forgotten once the terminal is seen healthy again. An empty watch set exits at
once with "no live attempts".

While it runs, <state>/watchers/<key>.json (key: the first 16 hex digits of
sha256(owner)) holds {owner, pid, started_at, expires_at, tasks}, written
atomically and removed on every exit path, SIGTERM included.

`watch.py status [--owner OWNER]` is read-only. It prints {owner, live,
unguarded, armed}: live attempts, the non-agent ones among them (the harness
notifies the controller when an agent-route worker finishes), and whether a
watcher record for the owner names a live pid and an unexpired time. Without
--owner it first checks whether any owner has a live non-agent attempt; only
then does it resolve this terminal's owner with the Herdr skill's
`caller-context.py resolve` (about 0.7 s). When none has, it prints owner, live
and armed as null and unguarded as [], so the Stop and post-compaction hooks
stay silent without paying for the resolution.

With an owner, `status` also prints `retirement`: what `tasks.py retirable`
(read-only and driven by hc; its prune check reads the owner of every task.json
in the root a worker's argv names, once per root) lists for an hc owner, as
{due, finished, outside, outside_open, orphan, blocked} address lists and
`retire`, the retire-now/retire-finished/retire-outside rows with the task
state and the exact command. It is null for a non-hc owner and on any error
(an unreachable hc included): the rest of `status` is unchanged.
`watch.py status --retirement-only [--owner OWNER]` prints only {owner,
retirement} and skips status's own scan for unguarded attempts; the retirement Stop hook
(hooks/warn-cos-retirement-due.rb) uses it.
"""

import json
import os
import sys


LIVE_STATES = ("starting", "running")
WAKE_KINDS = ("question", "done", "failed", "blocked", "wait")
HC_TIMEOUT = 10
CALLER_TIMEOUT = 4
# tasks.py writes task.json with json.dump(indent=2): the top-level keys, and only
# they, sit on lines that start with exactly two spaces and a quote.
LAYOUT = b'{\n  "'
STATE_LINE = b'\n  "state": "'
LIVE_VALUES = tuple(state.encode() for state in LIVE_STATES)
SWEEP_TIMEOUT = 120


def state_root():
    from pathlib import Path
    return Path(os.environ.get(
        "COS_STATE_DIR", "~/.local/state/chief-of-staff")).expanduser().resolve()


def caller_context():
    from pathlib import Path
    return Path(os.environ.get(
        "COS_CALLER_CONTEXT", "~/.agents/skills/herdr/caller-context.py")).expanduser()


def owner_key(owner):
    import hashlib
    return hashlib.sha256(owner.encode("utf-8")).hexdigest()[:16]


def record_path(root, owner):
    return root / "watchers" / (owner_key(owner) + ".json")


def seen_path(root, owner):
    return root / "watchers" / (owner_key(owner) + ".seen.json")


def pr_events_path(root, owner):
    return root / "watchers" / (owner_key(owner) + ".pr-events.jsonl")


def pr_seen_path(root, owner):
    return root / "watchers" / (owner_key(owner) + ".pr-seen.json")


def pr_gate_path():
    from pathlib import Path
    return Path(os.environ.get("COS_PR_GATE") or Path(__file__).resolve().with_name("pr_gate.py"))


def iso(moment):
    return moment.isoformat(timespec="seconds")


def may_be_live(raw):
    """False only when the raw task.json shows a top-level state outside LIVE_STATES.

    Decides from the bytes for files in the layout tasks.py writes; any other
    layout, an escaped state value or no state line means "parse it". It never
    answers False for a file whose parsed state is starting or running.
    """
    if not raw.startswith(LAYOUT):
        return True
    start = raw.find(STATE_LINE)
    if start < 0:
        return True
    while start >= 0:
        begin = start + len(STATE_LINE)
        end = raw.find(b'"', begin)
        value = raw[begin:end]
        if end < 0 or b"\\" in value or value in LIVE_VALUES:
            return True
        start = raw.find(STATE_LINE, end)
    return False


def scan(root):
    """Every task, of any owner, in a live state whose latest attempt has not ended."""
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return []
    found = []
    for name in names:
        path = os.path.join(root, name, "task.json")
        try:
            with open(path, "rb") as stream:
                raw = stream.read()
        except OSError:
            continue
        if not may_be_live(raw):
            continue
        try:
            task = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(task, dict):
            continue
        attempts = task.get("attempts")
        if task.get("state") not in LIVE_STATES or not isinstance(attempts, list) or not attempts:
            continue
        last = attempts[-1]
        if not isinstance(last, dict) or last.get("ended_at"):
            continue
        found.append({"task": task.get("id") or name,
                      "attempt": last.get("number") or len(attempts),
                      "route": last.get("route") or "herdr",
                      "terminal": last.get("terminal_id") or last.get("pane"),
                      "owner": task.get("owner"),
                      "count": len(attempts),
                      "nonce": last.get("nonce")})
    return found


def live_attempts(root, owner):
    """Tasks of owner in a live state whose latest attempt has not ended."""
    return [item for item in scan(root) if item["owner"] == owner]


def public(item):
    return {key: item[key] for key in ("task", "attempt", "route")}


def write_json(path, data):
    """Atomic private write."""
    import tempfile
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


def inbox_contract():
    """The worker-side inbox.py beside this file, as tasks.py loads it."""
    import importlib.util
    from pathlib import Path
    path = Path(__file__).resolve().with_name("inbox.py")
    spec = importlib.util.spec_from_file_location("cos_inbox", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def inbox_kind(inbox, name, item, box):
    """The kind of a message `tasks.py inbox` would list (its inbox_item checks), else None."""
    import stat
    if not box.NAME.fullmatch(name) or int(name.split("-", 1)[0]) != item["count"]:
        return None
    try:
        descriptor = os.open(inbox / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK |
                             os.O_CLOEXEC | os.O_NOCTTY)
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            return None
        data = os.read(descriptor, box.FILE_LIMIT + 1)
    finally:
        os.close(descriptor)
    if len(data) > box.FILE_LIMIT:
        return None
    try:
        body = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    if not isinstance(body, dict) or set(body) != box.KEYS or body["kind"] not in box.KINDS:
        return None
    if type(body["attempt"]) is not int or not all(
            isinstance(body[key], str) for key in ("task_id", "nonce", "kind", "text", "at")):
        return None
    if any(body[key] is not None and not isinstance(body[key], str) for key in ("on", "step")):
        return None
    if body["task_id"] != item["task"] or body["attempt"] != item["count"]:
        return None
    if not item["nonce"] or body["nonce"] != item["nonce"]:
        return None
    if body["step"] is not None and not box.STEP.fullmatch(body["step"]):
        return None
    if not box.clean(body["text"], box.TEXT_LIMIT):
        return None
    return body["kind"]


def inbox_wake(task_dir, item, seen, box):
    """Kind of the first unseen waking message, marking each message seen."""
    inbox = task_dir / "inbox"
    try:
        names = sorted(os.listdir(inbox))
    except OSError:
        return None
    for name in names:
        if name in seen:
            continue
        seen.add(name)
        kind = inbox_kind(inbox, name, item, box)
        if kind in WAKE_KINDS:
            return kind
    return None


def terminal_condition(terminal):
    """'blocked', 'gone', 'ok', or None when hc cannot tell (no wake)."""
    import subprocess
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


def pr_event(root, owner):
    """The first PR window event not yet reported, as wake text, marking it reported; else None."""
    try:
        lines = pr_events_path(root, owner).read_bytes().splitlines()
    except OSError:
        return None
    seen = read_json(pr_seen_path(root, owner), 0)
    if type(seen) is not int or not 0 <= seen <= len(lines):
        seen = 0
    if seen >= len(lines):
        return None
    write_json(pr_seen_path(root, owner), seen + 1)
    try:
        event = json.loads(lines[seen])
    except ValueError:
        event = None
    if not isinstance(event, dict):
        event = {}
    detail = event.get("reason") or str(event.get("sha") or "")[:12] or "?"
    return "pull request %s %s (%s; task %s)" % (event.get("action") or "event", event.get("url") or "?", detail,
                                                 event.get("task") or "?")


def sweep_once(owner):
    """Run the PR window sweep once for this wake; the lines to print (none when it did nothing)."""
    import subprocess
    try:
        result = subprocess.run([sys.executable, str(pr_gate_path()), "sweep", "--owner", owner],
                                capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=SWEEP_TIMEOUT)
    except (OSError, subprocess.SubprocessError) as error:
        return ["sweep: failed (%s)" % type(error).__name__]
    try:
        actions = json.loads(result.stdout)["actions"]
        lines = ["sweep: %s %s (%s)" % (action["action"], action["url"], action.get("reason") or
                                         str(action.get("sha") or "")[:12] or action.get("task"))
                 for action in actions]
    except (ValueError, KeyError, TypeError):
        return ["sweep: failed (exit %d)" % result.returncode]
    return lines


def run(args):
    code = wait(args)
    for line in sweep_once(args.owner):
        print(line)
    return code


def wait(args):
    from datetime import datetime, timedelta, timezone
    import signal
    import time
    root = state_root()
    owner = args.owner
    items = live_attempts(root, owner)
    if not items:
        print("wake: no live attempts for " + owner)
        return 0
    box = inbox_contract()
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
            event = pr_event(root, owner)
            if event:
                print("wake: " + event)
                return 0
            reported = read_json(seen_path(root, owner), [])
            reported = [r for r in reported if isinstance(r, dict)] if isinstance(reported, list) else []
            for item in items:
                task_dir = root / item["task"]
                label = "%s attempt %s" % (item["task"], item["attempt"])
                if (task_dir / ("envelope-%s.json" % item["attempt"])).exists():
                    print("wake: envelope " + label)
                    return 0
                kind = inbox_wake(task_dir, item, seen_inbox.setdefault(item["task"], set()), box)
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
    import subprocess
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
    from datetime import datetime, timezone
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


def ledger_module():
    """tasks.py beside this file (its siblings placement.py, agy.py and quota.py importable)."""
    import importlib.util
    from pathlib import Path
    path = Path(__file__).resolve().with_name("tasks.py")
    if str(path.parent) not in sys.path:
        sys.path.insert(0, str(path.parent))
    loaded = sys.modules.get("tasks")
    if loaded is not None and Path(getattr(loaded, "__file__", "")).resolve() == path:
        return loaded
    spec = importlib.util.spec_from_file_location("cos_watch_tasks", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def retirement(owner):
    """The `retirement` part of status for an hc owner, or None (non-hc owner or any error)."""
    try:
        tasks = ledger_module()
        parts = tasks.hc_owner(owner)
        if not parts:
            return None
        report = tasks.retirable(owner, parts[0])
    except Exception as error:  # noqa: BLE001 - status still reports the watch; the hook fails open
        print("retirement: %s: %s" % (type(error).__name__, str(error)[:200]), file=sys.stderr)
        return None
    rows = report["terminals"]

    def addresses(test):
        return [row["address"] for row in rows if test(row["class"])]

    return {"due": addresses(lambda kind: kind == "retire-now"),
            "finished": addresses(lambda kind: kind == "retire-finished"),
            "outside": addresses(lambda kind: kind == "retire-outside"),
            "outside_open": addresses(lambda kind: kind == "outside-open"),
            "orphan": addresses(lambda kind: kind == "orphan"),
            "blocked": addresses(lambda kind: kind.startswith("gate-blocked:")),
            "retire": [{"address": row["address"], "class": row["class"], "task_id": row["task_id"],
                        "task_state": row["task_state"], "command": row["next"]} for row in report["retire"]]}


def status(args):
    if args.retirement_only:
        owner = args.owner or resolve_owner()
        print(json.dumps({"owner": owner, "retirement": retirement(owner)}))
        return 0
    root = state_root()
    items = scan(root) if root.is_dir() else []
    if not args.owner and all(item["route"] == "agent" for item in items):
        # Nothing of any owner could need guarding: skip the owner resolution.
        print(json.dumps({"owner": None, "live": None, "unguarded": [], "armed": None}))
        return 0
    owner = args.owner or resolve_owner()
    live = [public(item) for item in items if item["owner"] == owner]
    unguarded = [item for item in live if item["route"] != "agent"]
    print(json.dumps({"owner": owner, "live": live, "unguarded": unguarded,
                      "armed": armed(root, owner), "retirement": retirement(owner)}))
    return 0


def positive(value):
    import argparse
    number = float(value)
    if number <= 0:
        raise argparse.ArgumentTypeError("must be positive")
    return number


def main(argv=None):
    import argparse
    import subprocess
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    run_parser = sub.add_parser("run", help="Wait until a live worker needs the controller")
    run_parser.add_argument("--owner", required=True)
    run_parser.add_argument("--max-seconds", type=positive, default=3600)
    run_parser.add_argument("--interval", type=positive, default=30, help=argparse.SUPPRESS)
    status_parser = sub.add_parser("status", help="Read-only: live, unguarded and armed")
    status_parser.add_argument("--owner")
    status_parser.add_argument("--retirement-only", action="store_true",
                               help="Print only {owner, retirement}; skip the unguarded-attempt scan")
    args = parser.parse_args(argv)
    try:
        return run(args) if args.command == "run" else status(args)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(json.dumps({"error": str(error) if isinstance(error, ValueError) else type(error).__name__}),
              file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
