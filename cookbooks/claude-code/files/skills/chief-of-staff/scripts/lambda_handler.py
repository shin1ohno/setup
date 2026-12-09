#!/usr/bin/env python3
"""The cos-ledger Lambda functions: control, work and read (design 5898e407e00a4d22 sections 3.3, 4.1, 9, 10).

One file, vendored with ledger_model.py, ledger_core.py, item_store.py, sigv4.py and ledger_import.py into
home-monitor lambda/cos-ledger/ and deployed as three functions from one zip. ROLE (control | work | read)
and TABLE come from the function's environment; the AWS runtime supplies AWS_REGION and the execution
role's credentials. Standard library only: no boto3 (design 11.2).

Each request is a function URL event (payload v2.0) behind AWS_IAM auth. The caller is
requestContext.authorizer.iam.userArn, set by Lambda after it checked the SigV4 signature, never anything
in the body. The handler enforces the role's table below on top of IAM (which already limits who may
invoke which function and what each execution role may write), then runs ledger_core.LocalLedger over
DynamoItemStore on TABLE.

Function  Callers (client role)        Operations
control   cos-ledger-controller        submit, lease, inbox_ack, journal, blob_commit, and the import route
work      cos-ledger-worker w.<t>.<n>  post, put_state, publish_envelope, hook_event, blob_commit; only for
                                       the attempt <t>/<n> its session name carries (design 9.4)
read      controller or reader         task, head, live, done, open_prs, facts, inbox, journal_lines, changes

Request body: a JSON object {"op": <operation>, "v": 1, ...arguments}; "v" may be omitted. The import route
keeps the contract of ledger_import.RemoteSink: {"type": "import", "items": [...], "guard": {...}} with no
"op", answered by ledger_import.function_url_event itself, so client and server cannot drift.

Responses: 200 with the operation's result; 403 caller or operation not allowed for this function, or a
worker naming another attempt; 405 not POST; 409 Conflict (stale expected_seq, superseded lease, fact key
reused with another body); 422 Rejected or SecretDetected (the field is named, never the value) or a
malformed request; 426 a request protocol version this function does not speak; 503 Unavailable, with
Retry-After for retryable kinds, and unconfigured when ROLE, TABLE or the runtime credentials are missing;
500 an unexpected error.

One JSON line per request goes to stdout (CloudWatch Logs): role, op, outcome, status, caller ARN, task id
and seq when known, latency. Never the body, the headers or an error message that could quote the body
(design 9.5).
"""

import base64
import json
import os
import re
import time

import ledger_model as model
from ledger_core import Command, Fact, LocalLedger
from item_store import Cancelled, DynamoItemStore

PROTOCOL = 1
FUNCTION_ROLES = ("control", "work", "read")
CALLER = re.compile(r"arn:aws:sts::[0-9]{12}:assumed-role/cos-ledger-(controller|worker|reader)/"
                    r"([A-Za-z0-9+=,.@_-]{2,64})")
WORKER_SESSION = re.compile(r"w\.([a-f0-9]{16})\.([1-9][0-9]{0,3})")   # design 9.4: w.<task16>.<n>
RETRY_AFTER = {"busy": "1", "throttled": "2", "network": "1"}
CONTROL_OPS = frozenset({"submit", "lease", "inbox_ack", "journal", "blob_commit", "import"})
WORK_OPS = frozenset({"post", "put_state", "publish_envelope", "hook_event", "blob_commit"})
READ_OPS = frozenset({"task", "head", "live", "done", "open_prs", "facts", "inbox", "journal_lines", "changes"})
AUTHZ = {
    "control": ({"controller"}, CONTROL_OPS),
    "work": ({"worker"}, WORK_OPS),
    "read": ({"controller", "reader"}, READ_OPS),
}
KNOWN_OPS = CONTROL_OPS | WORK_OPS | READ_OPS


class Denied(Exception):
    """HTTP 403. The detail is fixed text, never caller input."""


class Malformed(Exception):
    """HTTP 422 for a request whose shape is wrong. The detail is fixed text, never caller input."""


class Unsupported(Exception):
    """HTTP 426: the request names a protocol version this function does not speak."""


def response(status, payload, headers=None):
    return {"statusCode": status, "headers": {"content-type": "application/json", **(headers or {})},
            "body": json.dumps(payload, ensure_ascii=False)}


# ---------------------------------------------------------------------------------------------------------
# Arguments

def _arg(request, name, kinds, *, required=True, default=None):
    if name not in request or request[name] is None:
        if required:
            raise Malformed(f"{name} is required")
        return default
    value = request[name]
    if type(value) not in kinds:
        raise Malformed(f"{name} has the wrong type")
    return value


def _text(request, name, **kwargs):
    return _arg(request, name, (str,), **kwargs)


def _int(request, name, **kwargs):
    return _arg(request, name, (int,), **kwargs)   # type() excludes bool


def _task_id(request, name="task_id"):
    value = _text(request, name)
    if not model.TASK_ID.fullmatch(value):
        raise Malformed(f"{name} is not a task ID")
    return value


def _strings(request, name):
    value = _arg(request, name, (list,), required=False, default=[])
    if not all(type(item) is str for item in value):
        raise Malformed(f"{name} is a list of strings")
    return value


# ---------------------------------------------------------------------------------------------------------
# Operations: (ledger, request, scope) -> result. scope is (task_id, attempt) for a worker session.

def _posted(posted):
    return {"key": list(posted.key), "existing": posted.existing, "applied": posted.applied}


def op_submit(ledger, request, _scope):
    command = _arg(request, "command", (dict,))
    cmd = Command(type=_text(command, "type"), task_id=_task_id(command), request_id=_text(command, "request_id"),
                  actor=_text(command, "actor"), lease_epoch=_int(command, "lease_epoch", required=False),
                  expected_seq=_int(command, "expected_seq", required=False),
                  payload=_arg(command, "payload", (dict,), required=False, default={}))
    committed = ledger.submit(cmd)
    return {"task_id": committed.task_id, "seq": committed.seq, "response": committed.response,
            "replayed": committed.replayed}


def op_lease(ledger, request, _scope):
    epoch = ledger.claim_lease(_text(request, "controller"), _text(request, "holder", required=False, default=""),
                               _int(request, "expected_epoch", required=False))
    return {"epoch": epoch}


def op_inbox_ack(ledger, request, _scope):
    return _posted(ledger.inbox_ack(_text(request, "controller"), _int(request, "lease_epoch"), _task_id(request),
                                    _int(request, "attempt"), _text(request, "message")))


def op_journal(ledger, request, _scope):
    return _posted(ledger.journal(_text(request, "day"), _text(request, "text")))


def op_blob_commit(ledger, request, _scope):
    return _posted(ledger.blob_commit(_text(request, "sha256"), _int(request, "size"),
                                      _text(request, "location", required=False, default="")))


def _scoped(request, scope):
    """The worker's (task, attempt) comes from its session name; a body that names another one is refused."""
    task_id, attempt = scope
    if request.get("task_id", task_id) != task_id or request.get("attempt", attempt) != attempt:
        raise Denied("a worker session may write only its own attempt's facts")
    return task_id, attempt


def _fact(request, scope, kinds):
    task_id, attempt = _scoped(request, scope)
    kind = _text(request, "kind")
    if kind not in kinds:
        raise Malformed("kind is not allowed for this operation")
    return Fact(task_id, attempt, _text(request, "nonce"), kind, _text(request, "key", required=False, default=""),
                _text(request, "body"), _int(request, "seq", required=False, default=0))


def op_post(ledger, request, scope):
    return _posted(ledger.post(_fact(request, scope, {"MSG"})))


def op_put_state(ledger, request, scope):
    return _posted(ledger.put_state(_fact(request, scope, {"CHK", "HOOK", "DIG"})))


def op_publish_envelope(ledger, request, scope):
    task_id, attempt = _scoped(request, scope)
    return _posted(ledger.publish_envelope(task_id, attempt, _text(request, "nonce"), _text(request, "body"),
                                           _strings(request, "artifacts")))


def op_hook_event(ledger, request, scope):
    task_id, attempt = _scoped(request, scope)
    key = _text(request, "key")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", key):
        raise Malformed("key must be a file-name-safe identifier")
    return _posted(ledger.hook_event(task_id, attempt, key, _text(request, "line")))


def op_task(ledger, request, _scope):
    return ledger.task(_task_id(request))


def op_head(ledger, request, _scope):
    return ledger.head(_task_id(request))


def op_live(ledger, request, _scope):
    return ledger.live(_text(request, "owner"))


def op_done(ledger, request, _scope):
    return ledger.done(_text(request, "month"), _text(request, "after", required=False))


def op_open_prs(ledger, request, _scope):
    return ledger.open_prs(_text(request, "repo", required=False))


def op_facts(ledger, request, _scope):
    return ledger.facts(_task_id(request), _int(request, "attempt"), _text(request, "kind", required=False, default=""),
                        _text(request, "after", required=False))


def op_inbox(ledger, request, _scope):
    return ledger.inbox(_task_id(request), _int(request, "attempt"))


def op_journal_lines(ledger, request, _scope):
    return ledger.journal_lines(_text(request, "day"))


def op_changes(ledger, request, _scope):
    found, cursor = ledger.changes(_arg(request, "cursor", (dict,), required=False))
    return {"changes": found, "cursor": cursor}


OPERATIONS = {name[3:]: value for name, value in globals().items() if name.startswith("op_")}
assert set(OPERATIONS) == KNOWN_OPS - {"import"}, "every operation in the authz table has a function"


# ---------------------------------------------------------------------------------------------------------
# Entry point

def runtime_store(environ):
    """DynamoItemStore on TABLE with the execution role's credentials, or None when unconfigured."""
    import sigv4
    table, region = environ.get("TABLE"), environ.get("AWS_REGION")
    access, secret = environ.get("AWS_ACCESS_KEY_ID"), environ.get("AWS_SECRET_ACCESS_KEY")
    if not (table and region and access and secret):
        return None
    credentials = sigv4.Credentials(access, secret, environ.get("AWS_SESSION_TOKEN"))
    return DynamoItemStore(table, endpoint=f"https://dynamodb.{region}.amazonaws.com", region=region,
                           credentials=credentials)


def _body(event):
    raw = event.get("body") or ""
    if event.get("isBase64Encoded"):
        raw = base64.b64decode(raw).decode("utf-8")
    try:
        request = json.loads(raw)
    except ValueError:
        request = None
    if not isinstance(request, dict):
        raise Malformed("the body is a JSON object")
    return request


def _dispatch(event, role, caller, store, ledger_factory, note):
    """-> (status, payload, headers). Raises Denied, Malformed, Unsupported or a ledger error."""
    if (((event.get("requestContext") or {}).get("http") or {}).get("method")) != "POST":
        return 405, {"error": "method"}, None
    if role not in AUTHZ:
        return 503, {"error": "unavailable", "kind": "unconfigured"}, None
    match = CALLER.fullmatch(caller)
    callers, allowed = AUTHZ[role]
    if match is None or match.group(1) not in callers:
        raise Denied(f"the {role} function does not serve this caller")
    request = _body(event)
    if "v" in request and request["v"] != PROTOCOL:
        raise Unsupported()
    op = request.get("op")
    if op is None and request.get("type") == "import":
        op = "import"
    note["op"] = op if op in KNOWN_OPS else "unknown"
    if op not in KNOWN_OPS:
        raise Malformed("unknown op")
    if op not in allowed:
        raise Denied(f"the {role} function does not run {op}")
    if store is None:
        return 503, {"error": "unavailable", "kind": "unconfigured"}, None
    if op == "import":
        import ledger_import   # only the control function's import route needs it
        answer = ledger_import.function_url_event(store, event)
        return answer["statusCode"], json.loads(answer["body"]), None
    scope = None
    if role == "work":
        session = WORKER_SESSION.fullmatch(match.group(2))
        if session is None:
            raise Denied("a worker session name is w.<task>.<attempt>")
        scope = (session.group(1), int(session.group(2)))
    command = request.get("command")
    task_id = command.get("task_id") if isinstance(command, dict) else request.get("task_id")
    if isinstance(task_id, str) and model.TASK_ID.fullmatch(task_id):
        note["task_id"] = task_id
    elif scope:
        note["task_id"] = scope[0]
    result = OPERATIONS[op](ledger_factory(store), request, scope)
    if isinstance(result, dict) and type(result.get("seq")) is int:
        note["seq"] = result["seq"]
    return 200, {"result": result}, None


def handle(event, *, role, store, ledger_factory=LocalLedger, log=print, clock=time.monotonic):
    """One function URL event -> the function URL response. store is None when the runtime is unconfigured."""
    started = clock()
    context = event.get("requestContext") or {}
    caller = ((context.get("authorizer") or {}).get("iam") or {}).get("userArn") or ""
    note = {"op": None}
    headers = None
    try:
        status, payload, headers = _dispatch(event, role, caller, store, ledger_factory, note)
    except Denied as error:
        status, payload = 403, {"error": "forbidden", "detail": str(error)}
    except Malformed as error:
        status, payload = 422, {"error": "rejected", "detail": str(error)}
    except Unsupported:
        status, payload = 426, {"error": "upgrade", "supported": [PROTOCOL]}
    except model.SecretDetected as error:
        status, payload = 422, {"error": "secret", "field": error.field}
    except model.Rejected as error:
        status, payload = 422, {"error": "rejected", "detail": error.reason}
    except model.Conflict as error:
        status, payload = 409, {"error": "conflict", "reason": error.reason, "current_seq": error.current_seq}
    except Cancelled:
        status, payload = 409, {"error": "conflict", "reason": "cancelled", "current_seq": None}
    except model.Unavailable as error:
        status, payload = 503, {"error": "unavailable", "kind": error.kind}
        if error.kind in RETRY_AFTER:
            headers = {"retry-after": RETRY_AFTER[error.kind]}
    except Exception as error:   # noqa: BLE001 - the boundary: log the class, never the message
        status, payload = 500, {"error": "internal"}
        note["exception"] = type(error).__name__
    if status == 200:
        outcome = "ok"
    elif status == 503 and payload.get("kind"):
        outcome = "unavailable:" + payload["kind"]
    else:
        outcome = payload.get("error", "error")
    line = {"role": role, "op": note["op"], "outcome": outcome, "status": status, "caller": caller,
            "latency_ms": int((clock() - started) * 1000)}
    for key in ("task_id", "seq", "exception"):
        if key in note:
            line[key] = note[key]
    log(json.dumps(line, sort_keys=True))
    return response(status, payload, headers)


def lambda_handler(event, context, *, environ=None, store=None):
    """The AWS Lambda entry point (handler = lambda_handler.lambda_handler). Tests pass environ and store."""
    environ = os.environ if environ is None else environ
    role = environ.get("ROLE", "")
    if store is None:
        store = runtime_store(environ)
    return handle(event, role=role, store=store)
