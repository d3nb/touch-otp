"""Cryptographic WebAuthn, security negative, 4-8 digit, and notifier tests for touch-otp remote."""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import struct
import urllib.parse
from pathlib import Path
from typing import Any

import cbor2
import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from fastapi.testclient import TestClient

from touch_otp_remote.config import RemoteConfig, lookup_touch_otp_metadata
from touch_otp_remote.notifiers import (
    BarkNotifier,
    DingTalkWebhookNotifier,
    GenericWebhookNotifier,
    NtfyNotifier,
    build_notifier,
    sign_dingtalk_webhook,
)
from touch_otp_remote.store import b64u_encode
from touch_otp_remote.web import SECURITY_HEADERS, create_app


class FakeNotifier:
    def __init__(self) -> None:
        self.otp_calls: list[dict[str, Any]] = []
        self.enroll_calls: list[dict[str, Any]] = []

    def send_otp_request(self, **kwargs: Any) -> None:
        self.otp_calls.append(kwargs)

    def send_enrollment(self, **kwargs: Any) -> None:
        self.enroll_calls.append(kwargs)

    def send_test(self, host_url: str) -> None:
        pass


class SoftPasskeyAuthenticator:
    def __init__(self, rp_id: str, origin: str) -> None:
        self.rp_id = rp_id
        self.origin = origin
        self.private_key = ec.generate_private_key(ec.SECP256R1())
        self.cred_id = os.urandom(32)
        self.sign_count = 0

    def _cose_public_key(self) -> bytes:
        nums = self.private_key.public_key().public_numbers()
        return cbor2.dumps({1: 2, 3: -7, -1: 1, -2: nums.x.to_bytes(32, "big"), -3: nums.y.to_bytes(32, "big")})

    def make_registration(self, challenge_b64u: str, *, uv: bool = True) -> dict[str, Any]:
        rp_hash = hashlib.sha256(self.rp_id.encode("utf-8")).digest()
        flags = 0x01 | (0x04 if uv else 0x00) | 0x40
        auth_data = (
            rp_hash
            + bytes([flags])
            + struct.pack(">I", self.sign_count)
            + (b"\x00" * 16)
            + struct.pack(">H", len(self.cred_id))
            + self.cred_id
            + self._cose_public_key()
        )
        att_obj = cbor2.dumps({"fmt": "none", "attStmt": {}, "authData": auth_data})
        client_data = json.dumps(
            {"type": "webauthn.create", "challenge": challenge_b64u, "origin": self.origin, "crossOrigin": False}
        ).encode("utf-8")
        cred_id_b64u = b64u_encode(self.cred_id)
        return {
            "id": cred_id_b64u,
            "rawId": cred_id_b64u,
            "type": "public-key",
            "response": {
                "clientDataJSON": b64u_encode(client_data),
                "attestationObject": b64u_encode(att_obj),
                "transports": ["internal"],
            },
        }

    def make_assertion(
        self,
        challenge_b64u: str,
        *,
        uv: bool = True,
        origin_override: str | None = None,
    ) -> dict[str, Any]:
        self.sign_count += 1
        rp_hash = hashlib.sha256(self.rp_id.encode("utf-8")).digest()
        flags = 0x01 | (0x04 if uv else 0x00)
        auth_data = rp_hash + bytes([flags]) + struct.pack(">I", self.sign_count)
        client_data = json.dumps(
            {
                "type": "webauthn.get",
                "challenge": challenge_b64u,
                "origin": origin_override or self.origin,
                "crossOrigin": False,
            }
        ).encode("utf-8")
        sig = self.private_key.sign(auth_data + hashlib.sha256(client_data).digest(), ec.ECDSA(hashes.SHA256()))
        cred_id_b64u = b64u_encode(self.cred_id)
        return {
            "id": cred_id_b64u,
            "rawId": cred_id_b64u,
            "type": "public-key",
            "response": {
                "clientDataJSON": b64u_encode(client_data),
                "authenticatorData": b64u_encode(auth_data),
                "signature": b64u_encode(sig),
                "userHandle": None,
            },
        }


def _extract_page_data(html_text: str) -> dict[str, Any]:
    m = re.search(r'<script id="page-data" type="application/json">(.*?)</script>', html_text, re.S)
    assert m is not None
    return json.loads(m.group(1).replace("<\\/", "</"))


@pytest.fixture()
def env(tmp_path: Path):
    cfg = RemoteConfig(
        rp_id="demo-mac.example.ts.net",
        rp_origin="https://demo-mac.example.ts.net",
        user_display_name="alice",
    )
    notifier = FakeNotifier()
    token = "b" * 64
    app = create_app(
        config=cfg,
        config_dir=tmp_path,
        daemon_token=token,
        csrf_secret="test-csrf",
        notifier=notifier,
    )
    return TestClient(app), cfg, notifier, SoftPasskeyAuthenticator(cfg.rp_id, cfg.rp_origin), {"Authorization": f"Bearer {token}"}, tmp_path


def _enroll(client: TestClient, auth: SoftPasskeyAuthenticator, headers: dict[str, str]) -> str:
    res = client.post("/api/v1/enrollments", json={"device_name": "Test Phone"}, headers=headers)
    assert res.status_code == 200
    tok = res.json()["token"]
    page = client.get(f"/enroll/{tok}")
    assert page.status_code == 200
    pdata = _extract_page_data(page.text)
    assert pdata["webauthn_options"]["pubKeyCredParams"][0]["alg"] == -7
    assert pdata["webauthn_options"]["authenticatorSelection"]["residentKey"] == "required"
    reg = auth.make_registration(pdata["webauthn_options"]["challenge"], uv=True)
    fin = client.post(
        f"/enroll/{tok}/finish",
        json={"credential": reg},
        headers={"X-CSRF-Token": pdata["csrf_token"]},
    )
    assert fin.status_code == 200, fin.text
    assert client.get(f"/enroll/{tok}").status_code == 410
    return fin.json()["credential_id"]


def test_local_only_api_guard(env):
    client, _cfg, _n, _a, headers, _tmp = env
    assert client.post("/api/v1/enrollments", json={"device_name": "x"}).status_code == 401
    assert (
        client.post(
            "/api/v1/enrollments",
            json={"device_name": "x"},
            headers={**headers, "Tailscale-User-Login": "peer@example.com"},
        ).status_code
        == 403
    )
    assert (
        client.post(
            "/api/v1/enrollments",
            json={"device_name": "x"},
            headers={**headers, "X-Forwarded-For": "100.64.0.2"},
        ).status_code
        == 403
    )


@pytest.mark.parametrize("raw_code,expected", [("4829", "4829"), ("654 321", "654321"), ("1234-5678", "12345678")])
def test_webauthn_relay_supports_4_to_8_digits_and_zero_disk_trace(env, raw_code: str, expected: str):
    client, _cfg, notifier, auth, headers, tmp_path = env
    _enroll(client, auth, headers)

    req = client.post(
        "/api/v1/requests",
        json={"alias": "work-example", "expected_digits": len(expected), "sensitive": False},
        headers=headers,
    )
    assert req.status_code == 200
    rid = req.json()["request_id"]
    assert req.json()["pushed"] is True

    page = client.get(f"/r/{rid}")
    assert page.status_code == 200
    for k, v in SECURITY_HEADERS.items():
        assert page.headers[k.lower()] == v
    pdata = _extract_page_data(page.text)

    # UV=False rejected
    assert (
        client.post(
            f"/r/{rid}/verify",
            json={"otp_code": raw_code, "credential": auth.make_assertion(pdata["webauthn_options"]["challenge"], uv=False)},
            headers={"X-CSRF-Token": pdata["csrf_token"]},
        ).status_code
        == 403
    )

    # UV=True accepted
    ok = client.post(
        f"/r/{rid}/verify",
        json={"otp_code": raw_code, "credential": auth.make_assertion(pdata["webauthn_options"]["challenge"], uv=True)},
        headers={"X-CSRF-Token": pdata["csrf_token"]},
    )
    assert ok.status_code == 200

    # Single-read pop
    w1 = client.get(f"/api/v1/requests/{rid}/wait?timeout=1", headers=headers)
    assert w1.json() == {"request_id": rid, "status": "APPROVED", "otp_code": expected}
    w2 = client.get(f"/api/v1/requests/{rid}/wait?timeout=1", headers=headers)
    assert w2.json()["status"] == "CONSUMED" and "otp_code" not in w2.json()

    # Zero OTP on disk
    assert expected not in (tmp_path / "audit.jsonl").read_text(encoding="utf-8")
    assert expected not in (tmp_path / "credentials.json").read_text(encoding="utf-8")


def test_deny_fail_closed(env):
    client, _cfg, _n, auth, headers, _tmp = env
    _enroll(client, auth, headers)
    rid = client.post("/api/v1/requests", json={"alias": "work-demo"}, headers=headers).json()["request_id"]
    pdata = _extract_page_data(client.get(f"/r/{rid}").text)
    assert client.post(f"/r/{rid}/deny", headers={"X-CSRF-Token": pdata["csrf_token"]}).status_code == 200
    assert client.get(f"/api/v1/requests/{rid}/wait?timeout=1", headers=headers).json()["status"] == "DENIED"


def test_single_flight_and_cancel_withdrawal(env):
    client, _cfg, notifier, auth, headers, _tmp = env
    _enroll(client, auth, headers)
    r1 = client.post("/api/v1/requests", json={"alias": "work-demo"}, headers=headers)
    assert r1.status_code == 200
    rid = r1.json()["request_id"]
    # Second concurrent request while first is pending must be rejected (409 single-flight)
    r2 = client.post("/api/v1/requests", json={"alias": "work-demo"}, headers=headers)
    assert r2.status_code == 409
    # Cancel withdraws request cleanly
    c = client.post(f"/api/v1/requests/{rid}/cancel", json={}, headers=headers)
    assert c.status_code == 200 and c.json()["canceled"] is True
    assert client.get(f"/api/v1/requests/{rid}/wait?timeout=1", headers=headers).json()["status"] == "CANCELED"
    # After cancel, a new request is allowed again
    r3 = client.post("/api/v1/requests", json={"alias": "work-demo"}, headers=headers)
    assert r3.status_code == 200


def test_notifiers_factory_and_dingtalk_signing():
    assert isinstance(build_notifier("bark", "https://api.day.app/MOCKKEY123", None), BarkNotifier)
    assert isinstance(build_notifier("dingtalk", "https://oapi.dingtalk.com/robot/send?access_token=x", "SEC1"), DingTalkWebhookNotifier)
    assert isinstance(build_notifier("ntfy", "https://ntfy.sh/demo-topic", None), NtfyNotifier)
    assert isinstance(build_notifier("webhook", "https://example.com/hook", "sec"), GenericWebhookNotifier)
    assert build_notifier("none", "https://example.com", None) is None

    signed = sign_dingtalk_webhook("https://oapi.dingtalk.com/robot/send?access_token=abc", "SECdemo", timestamp_ms=1700000000000)
    qs = urllib.parse.parse_qs(urllib.parse.urlparse(signed).query)
    assert len(base64.b64decode(qs["sign"][0])) == 32


def test_touch_otp_metadata_enrichment(tmp_path: Path):
    (tmp_path / "policy.json").write_text(json.dumps({"agent_allowed_tags": ["Work"]}), encoding="utf-8")
    (tmp_path / "index.json").write_text(
        json.dumps(
            {
                "work-gh": {"issuer": "GitHub", "account": "alice", "tags": ["Work"], "digits": 6},
                "personal-pin": {"issuer": "Bank", "account": "alice", "tags": ["Personal"], "digits": 4},
            }
        ),
        encoding="utf-8",
    )
    assert lookup_touch_otp_metadata("work-gh", touch_otp_dir=tmp_path)["sensitive"] is False
    m_pin = lookup_touch_otp_metadata("personal-pin", touch_otp_dir=tmp_path)
    assert m_pin["sensitive"] is True and m_pin["digits"] == 4
