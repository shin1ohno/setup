#!/usr/bin/env python3
"""Role credentials for the ledger clients, standard library only (design 5898e407e00a4d22 9.1, 9.2, 11.1).

base_credentials(profile) asks the AWS CLI for the profile's credentials
(`aws configure export-credentials --profile <p> --format process`), so static keys and `aws login`
sessions both work without botocore. assume_role() calls STS AssumeRole over the query API, signed by
sigv4.py, and parses the XML answer with xml.etree. RoleSession caches the role session in a 0600 file
under a 0700 directory and refreshes it five minutes before it expires.

Errors name the profile, the role and the AWS error code, never a secret. Split out of ledger_import.py
(M6); ledger_import.py re-exports these names lazily, so the Lambda bundle, which vendors ledger_import.py
but not this file, never imports it.
"""

from dataclasses import dataclass
from datetime import datetime
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

import sigv4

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


def base_credentials(profile, run=subprocess.run, *, timeout=60):
    """The profile's credentials as the AWS CLI resolves them; never echoes the CLI's output on error.
    timeout bounds the CLI call (the dual-write mirror passes what is left of its 2 s budget)."""
    try:
        done = run(["aws", "configure", "export-credentials", "--profile", profile, "--format", "process"],
                   capture_output=True, text=True, timeout=timeout)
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
                opener=urllib.request.urlopen, now=time.time, timeout=15):
    """STS AssumeRole signed with the base credentials. Returns a Session; raises CredentialError."""
    url = f"https://sts.{region}.amazonaws.com/"
    body = urllib.parse.urlencode({"Action": "AssumeRole", "Version": STS_VERSION, "RoleArn": role_arn,
                                   "RoleSessionName": session_name,
                                   "DurationSeconds": str(duration)}).encode("ascii")
    headers = sigv4.sign("POST", url, {"Content-Type": "application/x-www-form-urlencoded; charset=utf-8"},
                         body, region=region, service="sts", credentials=base)
    request = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with opener(request, timeout=timeout) as response:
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

    def credentials(self, timeout=None):
        """The role's credentials: this object's, else the cache's, else a new AssumeRole. timeout (seconds)
        bounds the CLI call and the STS request when a refresh is needed; None keeps their own defaults."""
        now = self._now()
        if self._session is None or not self._session.fresh(now):
            cached = self._load()
            if cached is not None and cached.fresh(now):
                self._session = cached
            else:
                bounded = {} if timeout is None else {"timeout": max(0.1, timeout)}
                self._refresh(bounded)
        return self._session.credentials

    def refresh(self, timeout=None):
        """A new role session whatever the cache holds (the base credentials, then AssumeRole), cached like
        any other. ledger_client doctor times it against the mirror's 2 s budget."""
        self._refresh({} if timeout is None else {"timeout": max(0.1, timeout)})
        return self._session.credentials

    def _refresh(self, bounded):
        base = self._base(self.profile, **bounded)
        self._session = self._assume(base, self.role_arn, self.session_name, region=self.region, **bounded)
        self._save(self._session)
