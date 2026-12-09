"""Importer remote mode (design 5898e407e00a4d22 13, M5) against the remote-inproc fixture of design 4.6.

FunctionUrl stands in for the control function's URL in process: it verifies the request's SigV4 signature
with the secret of the access key it issued (as Lambda's AWS_IAM auth does), builds the function URL event
(payload v2.0) with the caller's role ARN, and runs ledger_import.function_url_event on an ItemStore. The
store is SQLite in a temp dir, and also DynamoDB Local when COS_LEDGER_DYNAMODB_ENDPOINT names one.
"""

from datetime import datetime, timezone
import io
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
import urllib.error
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))

import ledger_import  # noqa: E402
import ledger_model as model  # noqa: E402
import sigv4  # noqa: E402
from item_store import DynamoItemStore, SqliteItemStore  # noqa: E402
from ledger_import import (Forbidden, Importer, Manifest, RemoteSink, load_remote_config,  # noqa: E402
                           remote_import)
from test_ledger_import import T1, build_ledger, write  # noqa: E402

REGION = "ap-northeast-1"
URL = "https://control.example.lambda-url.ap-northeast-1.on.aws/"
ACCOUNT = "123456789012"
CONTROLLER = sigv4.Credentials("test-controller-key", "controller-secret", "token-c")
READER = sigv4.Credentials("test-reader-key", "reader-secret", "token-r")
WORKER = sigv4.Credentials("test-worker-key", "worker-secret", "token-w")
CALLERS = {
    CONTROLLER.access_key: (CONTROLLER, f"arn:aws:sts::{ACCOUNT}:assumed-role/cos-ledger-controller/pro-dev"),
    READER.access_key: (READER, f"arn:aws:sts::{ACCOUNT}:assumed-role/cos-ledger-reader/pro-dev"),
    WORKER.access_key: (WORKER, f"arn:aws:sts::{ACCOUNT}:assumed-role/cos-ledger-worker/w.1111111111111111.1"),
}
ENDPOINT = os.environ.get("COS_LEDGER_DYNAMODB_ENDPOINT", "")


class Static:
    def __init__(self, credentials):
        self._credentials = credentials

    def credentials(self):
        return self._credentials


class Response(io.BytesIO):
    def __init__(self, status, body):
        super().__init__(body)
        self.status = status

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.close()


def http_error(status, payload):
    return urllib.error.HTTPError(URL, status, "error", {}, io.BytesIO(json.dumps(payload).encode()))


class FunctionUrl:
    """The control function URL, in process. `script` can answer the next requests with a status instead."""

    def __init__(self, store, script=()):
        self.store, self.script, self.bodies = store, list(script), []

    def _verify(self, request):
        headers = {name.title(): value for name, value in request.header_items()}
        authorization = headers.get("Authorization", "")
        try:
            access_key = authorization.split("Credential=", 1)[1].split("/", 1)[0]
            credentials, caller = CALLERS[access_key]
        except (IndexError, KeyError):
            return None
        moment = datetime.strptime(headers["X-Amz-Date"], "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)
        resigned = sigv4.sign(request.get_method(), request.full_url, {"Content-Type": headers["Content-Type"]},
                              request.data, region=REGION, service="lambda", credentials=credentials, now=moment)
        return caller if resigned["Authorization"] == authorization else None

    def __call__(self, request, timeout=None):
        self.bodies.append(request.data)
        if self.script:
            status, payload = self.script.pop(0)
            raise http_error(status, payload)
        caller = self._verify(request)
        if caller is None:
            raise http_error(403, {"Message": "Forbidden"})
        event = {"version": "2.0", "rawPath": "/", "body": request.data.decode("utf-8"), "isBase64Encoded": False,
                 "requestContext": {"http": {"method": request.get_method()},
                                    "authorizer": {"iam": {"userArn": caller, "accountId": ACCOUNT}}}}
        response = ledger_import.function_url_event(self.store, event)
        if response["statusCode"] != 200:
            raise http_error(response["statusCode"], json.loads(response["body"]))
        return Response(200, response["body"].encode("utf-8"))


def all_items(path):
    with sqlite3.connect(path) as connection:
        return sorted(connection.execute("SELECT pk, sk, body FROM items").fetchall())


class RemoteImportCases:
    """Shared cases; make_store() gives the store behind the function URL."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.base = Path(self.directory.name)
        self.base.chmod(0o700)
        self.ledger = self.base / "ledger"
        self.ledger.mkdir(mode=0o700)
        build_ledger(self.ledger)
        self.store = self.make_store()
        self.url = FunctionUrl(self.store)
        self.sleeps = []

    def sink(self, credentials=CONTROLLER, manifest=None, **kwargs):
        return RemoteSink(URL, Static(credentials), region=REGION, manifest=manifest or Manifest(None, URL),
                          opener=kwargs.pop("opener", self.url), sleep=self.sleeps.append, **kwargs)

    def local_reference(self):
        """The same ledger imported in local mode (once): what the remote store must end up holding."""
        path = self.base / "reference.sqlite3"
        if not hasattr(self, "_reference"):
            self._reference = SqliteItemStore(path)
            self.addCleanup(self._reference.close)
            Importer(self._reference, None).run(self.ledger)
        return self._reference

    def items_of(self, store):
        """Every item of store under the partitions the local import writes (DynamoDB has no table scan here)."""
        self.local_reference()
        found = []
        for pk in sorted({pk for pk, _sk, _body in all_items(self.base / "reference.sqlite3")}):
            found.extend(store.query(pk))
        return sorted(found, key=lambda item: (item["pk"], item["sk"]))

    def test_a_second_run_adds_no_item(self):
        first = remote_import(self.ledger, self.sink())
        self.assertEqual(first["errors"], [])
        self.assertEqual(first["conflicts"], [])
        self.assertTrue(first["complete"])
        self.assertGreater(first["added"], 0)
        self.assertEqual(first["server_added"], first["added"])
        reference = self.local_reference()
        before = self.items_of(self.store)
        second = remote_import(self.ledger, self.sink())
        self.assertEqual(second["added"], 0)
        self.assertEqual(second["server_added"], 0)
        self.assertEqual(second["existing"], first["added"] + first["existing"])
        self.assertEqual(self.items_of(self.store), before)
        self.assertEqual(before, self.items_of(reference))

    def test_the_manifest_lets_an_unchanged_ledger_send_nothing(self):
        manifest_path = self.base / "state" / "manifest.json"
        first = remote_import(self.ledger, self.sink(manifest=Manifest(manifest_path, URL)))
        self.assertGreater(first["requests"], 0)
        requests_before = len(self.url.bodies)
        second = remote_import(self.ledger, self.sink(manifest=Manifest(manifest_path, URL)))
        self.assertEqual(len(self.url.bodies), requests_before)
        self.assertEqual((second["requests"], second["added"], second["cached"]),
                         (0, 0, first["added"] + first["existing"] - first["cached"]))
        write(self.ledger / T1 / "inbox" / "1-200-cc.json", '{"text":"new"}')
        third = remote_import(self.ledger, self.sink(manifest=Manifest(manifest_path, URL)))
        self.assertEqual((third["requests"], third["sent"], third["added_by_kind"]), (1, 1, {"message": 1}))
        self.assertEqual(self.store.get(model.worker_pk(T1, 1), "MSG#1-200-cc.json")["body"], '{"text":"new"}')

    def test_a_manifest_for_another_url_is_ignored(self):
        manifest_path = self.base / "manifest.json"
        remote_import(self.ledger, self.sink(manifest=Manifest(manifest_path, "https://other.example/")))
        again = remote_import(self.ledger, self.sink(manifest=Manifest(manifest_path, URL)))
        self.assertEqual(again["cached"], 0)
        self.assertGreater(again["requests"], 0)

    def test_reader_and_worker_sessions_cannot_import(self):
        for credentials in (READER, WORKER):
            with self.subTest(credentials.access_key), self.assertRaises(Forbidden):
                remote_import(self.ledger, self.sink(credentials))
        self.assertEqual(self.store.query(model.head_key(T1)[0]), [])

    def test_a_wrong_signature_is_refused_before_the_handler(self):
        forged = sigv4.Credentials(CONTROLLER.access_key, "not-the-secret", CONTROLLER.session_token)
        with self.assertRaises(Forbidden):
            remote_import(self.ledger, self.sink(forged))
        self.assertEqual(self.store.query(model.head_key(T1)[0]), [])

    def test_a_secret_shaped_value_never_leaves_the_host(self):
        secret = "ghp_" + "A1b2C3d4" * 4 + "Zz9Y"
        write(self.ledger / T1 / "inbox" / "1-300-dd.json", json.dumps({"text": "token " + secret}))
        receipt = remote_import(self.ledger, self.sink())
        self.assertFalse(any(secret.encode() in body for body in self.url.bodies))
        self.assertEqual([(error["kind"], error["key"][1]) for error in receipt["errors"]],
                         [("message", "MSG#1-300-dd.json")])
        self.assertEqual(receipt["withheld"], 1)
        self.assertIsNone(self.store.get(model.worker_pk(T1, 1), "MSG#1-300-dd.json"))

    def test_the_server_rejects_a_secret_shaped_item_sent_by_another_client(self):
        item = {"pk": "T#" + T1, "sk": "MSG#x", "body": "AK" + "IA" + "ABCDEFGHIJKLMNOP"}
        status, body = ledger_import.handle_import(self.store, {"type": "import", "items": [item]},
                                                   CALLERS[CONTROLLER.access_key][1])
        self.assertEqual((status, body["results"][0]["status"]), (200, "rejected"))
        self.assertNotIn("ABCDEFGHIJKLMNOP", json.dumps(body))
        self.assertIsNone(self.store.get("T#" + T1, "MSG#x"))

    def test_a_request_budget_stops_the_run_and_the_next_run_finishes_it(self):
        manifest_path = self.base / "manifest.json"
        partial = remote_import(self.ledger, self.sink(manifest=Manifest(manifest_path, URL), max_requests=1))
        self.assertFalse(partial["complete"])
        self.assertEqual(partial["requests"], 1)
        self.assertIsNone(self.store.get(*model.head_key(T1)))   # a task's HEAD goes in its last request
        rest = remote_import(self.ledger, self.sink(manifest=Manifest(manifest_path, URL)))
        self.assertTrue(rest["complete"])
        self.assertEqual(rest["errors"], [])
        self.assertEqual(self.items_of(self.store), self.items_of(self.local_reference()))

    def test_throttling_is_retried_and_then_reported_unavailable(self):
        url = FunctionUrl(self.store, [(503, {"error": "unavailable", "kind": "throttled"})] * 2)
        receipt = remote_import(self.ledger, self.sink(opener=url))
        self.assertTrue(receipt["complete"])
        self.assertEqual(len(self.sleeps), 2)
        failing = FunctionUrl(self.store, [(429, {})] * 4)
        with self.assertRaises(model.Unavailable) as caught:
            remote_import(self.ledger, self.sink(opener=failing))
        self.assertEqual(caught.exception.kind, "throttled")
        self.assertEqual(len(failing.bodies), 4)

    def test_an_undeployed_function_is_unconfigured_without_retries(self):
        stub = FunctionUrl(self.store, [(503, {"error": "not_deployed", "role": "control"})] * 4)
        with self.assertRaises(model.Unavailable) as caught:
            remote_import(self.ledger, self.sink(opener=stub))
        self.assertEqual((caught.exception.kind, len(stub.bodies)), ("unconfigured", 1))

    def test_a_smoke_ttl_is_stamped_on_every_item(self):
        receipt = remote_import(self.ledger, self.sink(), ttl=4_000_000_000)
        self.assertEqual(receipt["errors"], [])
        items = self.items_of(self.store)
        self.assertTrue(items)
        self.assertEqual({item.get("ttl") for item in items}, {4_000_000_000})


class SqliteRemoteImport(RemoteImportCases, unittest.TestCase):
    def make_store(self):
        store = SqliteItemStore(self.base / "server.sqlite3")
        self.addCleanup(store.close)
        return store


def _endpoint_reason():
    if not ENDPOINT:
        return "COS_LEDGER_DYNAMODB_ENDPOINT is not set"
    import socket
    from urllib.parse import urlsplit
    parts = urlsplit(ENDPOINT)
    try:
        socket.create_connection((parts.hostname, parts.port or 80), timeout=2).close()
    except OSError as error:
        return f"DynamoDB Local at {ENDPOINT} is unreachable: {error}"
    return None


REASON = _endpoint_reason()
if REASON:
    print(f"test_ledger_import_remote: dynamodb-local fixture skipped: {REASON}", file=sys.stderr)


@unittest.skipIf(REASON, REASON or "")
class DynamoRemoteImport(RemoteImportCases, unittest.TestCase):
    def make_store(self):
        store = DynamoItemStore("remote-import-" + uuid.uuid4().hex[:12], endpoint=ENDPOINT)
        store.create_table()
        self.addCleanup(store.delete_table)
        return store


class RemoteConfigTests(unittest.TestCase):
    def config(self, **changes):
        data = {"schema": 1, "boundary": "personal", "backend": "files", "region": REGION,
                "urls": {"control": URL}, "roles": {"controller": "arn:aws:iam::1:role/cos-ledger-controller"},
                "source_profile": "pve-bootstrap-ssm", "session_name": "pro-dev"} | changes
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "config.json"
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def test_a_personal_config_on_a_personal_host_loads(self):
        self.assertEqual(load_remote_config(self.config(), hostname="pro-dev")["session_name"], "pro-dev")

    def test_the_work_boundary_and_work_hosts_fail_closed(self):
        for path, host in ((self.config(boundary="work"), "pro-dev"), (self.config(), "DGYK09TW31"),
                           (self.config(), "sh1-dev-instance-1"), (self.config(session_name=""), "pro-dev"),
                           (Path("/nonexistent/cos-ledger.json"), "pro-dev")):
            with self.subTest(str(path), host=host), self.assertRaises(model.Unavailable) as caught:
                load_remote_config(path, hostname=host)
            self.assertEqual(caught.exception.kind, "unconfigured")


if __name__ == "__main__":
    unittest.main()
