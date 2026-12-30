"""Credential store, zero-secret audit log, and RAM-only ephemeral OTP request state machine."""

from __future__ import annotations

import asyncio
import base64
import json
import os
import secrets
import uuid
from dataclasses import asdict, dataclass, field
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

from .config import _atomic_write_private, ensure_config_dir


def b64u_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64u_decode(data: str) -> bytes:
    pad = "=" * ((4 - (len(data) % 4)) % 4)
    return base64.urlsafe_b64decode((data + pad).encode("ascii"))


@dataclass
class PasskeyCredential:
    credential_id_b64u: str
    public_key_b64: str
    sign_count: int
    device_name: str
    registered_at: str
    transports: list[str] = field(default_factory=list)
    revoked: bool = False

    @property
    def credential_id_bytes(self) -> bytes:
        return b64u_decode(self.credential_id_b64u)

    @property
    def public_key_bytes(self) -> bytes:
        return base64.b64decode(self.public_key_b64.encode("ascii"))


class CredentialStore:
    """Stores WebAuthn public keys only (zero private keys, zero TOTP seeds)."""

    def __init__(self, config_dir: Path | None = None) -> None:
        self._dir = ensure_config_dir(config_dir)
        self._path = self._dir / "credentials.json"

    def list_all(self, *, active_only: bool = True) -> list[PasskeyCredential]:
        if not self._path.exists():
            return []
        raw = json.loads(self._path.read_text(encoding="utf-8"))
        items = [PasskeyCredential(**item) for item in raw.get("credentials", [])]
        if active_only:
            return [c for c in items if not c.revoked]
        return items

    def _save_all(self, items: list[PasskeyCredential]) -> None:
        payload = {"version": 1, "credentials": [asdict(c) for c in items]}
        _atomic_write_private(self._path, json.dumps(payload, indent=2, ensure_ascii=False) + "\n")

    def add(self, cred: PasskeyCredential) -> None:
        items = self.list_all(active_only=False)
        items = [c for c in items if c.credential_id_b64u != cred.credential_id_b64u]
        items.append(cred)
        self._save_all(items)

    def get(self, credential_id_b64u: str) -> PasskeyCredential | None:
        for c in self.list_all(active_only=True):
            if c.credential_id_b64u == credential_id_b64u:
                return c
        return None

    def update_sign_count(self, credential_id_b64u: str, new_sign_count: int) -> None:
        items = self.list_all(active_only=False)
        changed = False
        for c in items:
            if c.credential_id_b64u == credential_id_b64u:
                c.sign_count = int(new_sign_count)
                changed = True
                break
        if changed:
            self._save_all(items)

    def revoke(self, credential_id_prefix: str) -> PasskeyCredential | None:
        items = self.list_all(active_only=False)
        matches = [c for c in items if not c.revoked and c.credential_id_b64u.startswith(credential_id_prefix)]
        if len(matches) != 1:
            return None
        matches[0].revoked = True
        self._save_all(items)
        return matches[0]


class AuditLogger:
    """Append-only metadata audit log. Strictly zero OTP digits or secrets."""

    def __init__(self, config_dir: Path | None = None) -> None:
        self._dir = ensure_config_dir(config_dir)
        self._path = self._dir / "audit.jsonl"

    def log(self, event: str, **details: Any) -> None:
        forbidden = {"otp", "otp_code", "code", "secret", "seed", "webhook_url", "token"}
        safe_details = {k: v for k, v in details.items() if k.lower() not in forbidden}
        record = {
            "ts": datetime.now(UTC).isoformat(),
            "event": event,
            **safe_details,
        }
        line = json.dumps(record, ensure_ascii=False) + "\n"
        fd = os.open(self._path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as fh:
            fh.write(line)
        os.chmod(self._path, 0o600)


@dataclass
class OTPRequest:
    request_id: str
    alias: str
    issuer: str
    account: str
    context_url: str
    reason: str
    sensitive: bool
    tags: list[str]
    expected_digits: int
    created_at: datetime
    expires_at: datetime
    challenge: bytes
    status: str = "PENDING"  # PENDING | APPROVED | DENIED | EXPIRED | CONSUMED
    approved_credential_id: str = ""
    _otp_code: str | None = field(default=None, repr=False)
    event: asyncio.Event = field(default_factory=asyncio.Event, repr=False)

    def is_expired(self, now: datetime | None = None) -> bool:
        return (now or datetime.now(UTC)) >= self.expires_at

    def remaining_seconds(self, now: datetime | None = None) -> int:
        delta = (self.expires_at - (now or datetime.now(UTC))).total_seconds()
        return max(0, int(delta))


@dataclass
class EnrollmentSession:
    token: str
    device_name: str
    challenge: bytes
    user_id: bytes
    created_at: datetime
    expires_at: datetime
    consumed: bool = False
    credential_id_b64u: str = ""
    event: asyncio.Event = field(default_factory=asyncio.Event, repr=False)

    def is_expired(self, now: datetime | None = None) -> bool:
        return (now or datetime.now(UTC)) >= self.expires_at


class RequestManager:
    """Ephemeral in-memory request & enrollment state machine (OTP never touches disk)."""

    def __init__(self) -> None:
        self._requests: dict[str, OTPRequest] = {}
        self._enrollments: dict[str, EnrollmentSession] = {}

    def _gc(self, now: datetime | None = None) -> None:
        ts = now or datetime.now(UTC)
        cutoff = ts - timedelta(minutes=15)
        for rid, req in list(self._requests.items()):
            if req.status == "PENDING" and ts >= req.expires_at:
                req.status = "EXPIRED"
                req._otp_code = None
                req.event.set()
            if req.status == "APPROVED" and ts >= req.expires_at + timedelta(seconds=60):
                req._otp_code = None
                req.status = "EXPIRED"
            if req.created_at < cutoff:
                req._otp_code = None
                self._requests.pop(rid, None)
        for tok, sess in list(self._enrollments.items()):
            if sess.created_at < cutoff:
                self._enrollments.pop(tok, None)

    def create_request(
        self,
        *,
        alias: str,
        issuer: str = "",
        account: str = "",
        context_url: str = "",
        reason: str = "",
        sensitive: bool = False,
        tags: list[str] | None = None,
        expected_digits: int = 6,
        ttl_seconds: int = 180,
    ) -> OTPRequest:
        self._gc()
        now = datetime.now(UTC)
        ttl = max(30, min(int(ttl_seconds), 600))
        req = OTPRequest(
            request_id=str(uuid.uuid4()),
            alias=alias.strip(),
            issuer=issuer.strip(),
            account=account.strip(),
            context_url=context_url.strip(),
            reason=reason.strip(),
            sensitive=bool(sensitive),
            tags=list(tags or []),
            expected_digits=max(4, min(int(expected_digits), 8)),
            created_at=now,
            expires_at=now + timedelta(seconds=ttl),
            challenge=secrets.token_bytes(32),
        )
        self._requests[req.request_id] = req
        return req

    def get_request(self, request_id: str) -> OTPRequest | None:
        self._gc()
        req = self._requests.get(request_id)
        if req and req.status == "PENDING" and req.is_expired():
            req.status = "EXPIRED"
            req._otp_code = None
            req.event.set()
        return req

    def approve_request(self, request_id: str, *, otp_code: str, credential_id_b64u: str) -> bool:
        req = self.get_request(request_id)
        if req is None or req.status != "PENDING" or req.is_expired():
            return False
        req.status = "APPROVED"
        req.approved_credential_id = credential_id_b64u
        req._otp_code = otp_code
        req.challenge = b""
        req.event.set()
        return True

    def active_pending_requests(self) -> list[OTPRequest]:
        self._gc()
        return [r for r in self._requests.values() if r.status == "PENDING" and not r.is_expired()]

    def cancel_request(self, request_id: str) -> bool:
        req = self.get_request(request_id)
        if req is None or req.status != "PENDING":
            return False
        req.status = "CANCELED"
        req._otp_code = None
        req.challenge = b""
        req.event.set()
        return True

    def deny_request(self, request_id: str) -> bool:
        req = self.get_request(request_id)
        if req is None or req.status != "PENDING":
            return False
        req.status = "DENIED"
        req._otp_code = None
        req.challenge = b""
        req.event.set()
        return True

    def pop_otp(self, request_id: str) -> tuple[str, str | None]:
        """Return (status, otp_code) and immediately wipe OTP from RAM on first read."""
        req = self.get_request(request_id)
        if req is None:
            return "NOT_FOUND", None
        if req.status == "APPROVED" and req._otp_code is not None:
            code = req._otp_code
            req._otp_code = None
            req.status = "CONSUMED"
            return "APPROVED", code
        return req.status, None

    def create_enrollment(self, *, device_name: str, ttl_seconds: int = 180) -> EnrollmentSession:
        self._gc()
        now = datetime.now(UTC)
        ttl = max(60, min(int(ttl_seconds), 600))
        sess = EnrollmentSession(
            token=secrets.token_urlsafe(32),
            device_name=device_name.strip() or "Phone",
            challenge=secrets.token_bytes(32),
            user_id=secrets.token_bytes(32),
            created_at=now,
            expires_at=now + timedelta(seconds=ttl),
        )
        self._enrollments[sess.token] = sess
        return sess

    def get_enrollment(self, token: str) -> EnrollmentSession | None:
        self._gc()
        return self._enrollments.get(token)

    def complete_enrollment(self, token: str, credential_id_b64u: str) -> bool:
        sess = self.get_enrollment(token)
        if sess is None or sess.consumed or sess.is_expired():
            return False
        sess.consumed = True
        sess.challenge = b""
        sess.credential_id_b64u = credential_id_b64u
        sess.event.set()
        return True
