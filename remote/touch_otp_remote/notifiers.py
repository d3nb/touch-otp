"""Pluggable push notification backends (DingTalk Webhook, ntfy, Generic Webhook)."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Protocol


class NotifyError(RuntimeError):
    pass


def sign_dingtalk_webhook(webhook_url: str, secret: str, timestamp_ms: int | None = None) -> str:
    """Append DingTalk standard HMAC-SHA256 timestamp and sign parameters."""
    ts = int(timestamp_ms if timestamp_ms is not None else time.time() * 1000)
    string_to_sign = f"{ts}\n{secret}".encode("utf-8")
    digest = hmac.new(secret.encode("utf-8"), string_to_sign, digestmod=hashlib.sha256).digest()
    sign = urllib.parse.quote_plus(base64.b64encode(digest).decode("ascii"))
    sep = "&" if "?" in webhook_url else "?"
    return f"{webhook_url}{sep}timestamp={ts}&sign={sign}"


class Notifier(Protocol):
    def send_otp_request(
        self,
        *,
        request_id: str,
        approve_url: str,
        alias: str,
        issuer: str,
        account: str,
        context_url: str,
        reason: str,
        sensitive: bool,
        ttl_seconds: int,
    ) -> None: ...

    def send_enrollment(
        self,
        *,
        device_name: str,
        enroll_url: str,
        ttl_seconds: int,
    ) -> None: ...

    def send_test(self, host_url: str) -> None: ...

    def cancel_notification(self, request_id: str) -> None: ...


@dataclass
class DingTalkWebhookNotifier:
    webhook_url: str
    signing_secret: str | None = None
    timeout_seconds: float = 10.0

    def _post_payload(self, payload: dict) -> dict:
        target = (
            sign_dingtalk_webhook(self.webhook_url, self.signing_secret)
            if self.signing_secret
            else self.webhook_url
        )
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            target,
            data=body,
            headers={"Content-Type": "application/json; charset=utf-8"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_seconds) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
        except Exception as exc:
            raise NotifyError(f"DingTalk webhook HTTP error: {type(exc).__name__}") from None

        try:
            data = json.loads(raw)
        except Exception:
            raise NotifyError("DingTalk webhook returned non-JSON response") from None

        if int(data.get("errcode", -1)) != 0:
            errmsg = str(data.get("errmsg") or "unknown")
            raise NotifyError(f"DingTalk API error {data.get('errcode')}: {errmsg}")
        return data

    def send_otp_request(
        self,
        *,
        request_id: str,
        approve_url: str,
        alias: str,
        issuer: str,
        account: str,
        context_url: str,
        reason: str,
        sensitive: bool,
        ttl_seconds: int,
    ) -> None:
        tier_line = "🔴 **敏感/受限账号**（请务必核对站点与意图）" if sensitive else "🟢 **工作白名单账号**"
        title = f"[touch-otp] {'⚠️敏感 ' if sensitive else ''}{alias} 请求远程动态码"
        lines = [
            "### 🔐 远程 TOTP 确认请求",
            f"- **安全级别**：{tier_line}",
            f"- **条目别名**：`{alias}`",
        ]
        if issuer:
            lines.append(f"- **服务提供方**：{issuer}")
        if account:
            lines.append(f"- **目标账号**：`{account}`")
        if context_url:
            lines.append(f"- **目标上下文**：{context_url}")
        if reason:
            lines.append(f"- **操作说明**：{reason}")
        lines.extend(
            [
                f"- **有效期**：{ttl_seconds} 秒（Request `{request_id[:8]}`）",
                "",
                "点击下方按钮打开确认页；如在钉钉内置浏览器打开，请点右上角 **⋯ → 在 Safari 中打开** 后刷 **Face ID** 并输入动态码。",
            ]
        )
        self._post_payload(
            {
                "msgtype": "actionCard",
                "actionCard": {
                    "title": title,
                    "text": "\n\n".join(lines),
                    "btnOrientation": "0",
                    "singleTitle": "打开确认页（Safari + Face ID）",
                    "singleURL": approve_url,
                },
            }
        )

    def send_enrollment(self, *, device_name: str, enroll_url: str, ttl_seconds: int) -> None:
        self._post_payload(
            {
                "msgtype": "actionCard",
                "actionCard": {
                    "title": f"[touch-otp] 绑定 Face ID Passkey ({device_name})",
                    "text": "\n\n".join(
                        [
                            "### 🔑 绑定手机 Face ID Passkey",
                            f"- **设备名称**：{device_name}",
                            f"- **有效期**：{ttl_seconds} 秒（一次性链接）",
                            "",
                            "点击下方按钮打开页面，并点右上角 **⋯ → 在 Safari 中打开** 完成 Face ID 绑定。",
                        ]
                    ),
                    "btnOrientation": "0",
                    "singleTitle": "在 Safari 中绑定 Face ID",
                    "singleURL": enroll_url,
                },
            }
        )

    def send_test(self, host_url: str) -> None:
        self._post_payload(
            {
                "msgtype": "markdown",
                "markdown": {
                    "title": "[touch-otp] 钉钉推送通道连通测试",
                    "text": (
                        "### ✅ touch-otp Remote 钉钉推送已连通\n\n"
                        f"- **本机 Tailscale 入口**：`{host_url}`\n"
                        "- 后续 Mac 锁屏时请求 TOTP，将通过此群实时推送确认卡片到你的手机。"
                    ),
                },
            }
        )

    def cancel_notification(self, request_id: str) -> None:
        return


@dataclass
class BarkNotifier:
    device_url: str
    timeout_seconds: float = 10.0

    def _endpoint_and_key(self) -> tuple[str, str]:
        cleaned = self.device_url.strip().rstrip("/")
        parsed = urllib.parse.urlsplit(cleaned)
        device_key = parsed.path.strip("/").split("/")[0] if parsed.path.strip("/") else ""
        if parsed.scheme != "https" or not parsed.netloc or not device_key:
            raise NotifyError("Invalid Bark device URL (expected https://<host>/<device_key>)")
        return f"{parsed.scheme}://{parsed.netloc}/push", device_key

    def _post(self, payload: dict) -> dict:
        endpoint, device_key = self._endpoint_and_key()
        body = json.dumps({"device_key": device_key, **payload}, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            endpoint,
            data=body,
            headers={"Content-Type": "application/json; charset=utf-8"},
            method="POST",
        )
        raw = ""
        try:
            # Direct-first avoids stale local HTTP_PROXY/HTTPS_PROXY breaking Bark APNs relay.
            try:
                opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                with opener.open(req, timeout=self.timeout_seconds) as resp:
                    raw = resp.read().decode("utf-8", errors="replace")
            except Exception:
                with urllib.request.urlopen(req, timeout=self.timeout_seconds) as resp:
                    raw = resp.read().decode("utf-8", errors="replace")
        except Exception as exc:
            raise NotifyError(f"Bark HTTP error: {type(exc).__name__}") from None
        try:
            data = json.loads(raw)
        except Exception:
            raise NotifyError("Bark returned non-JSON response") from None
        if int(data.get("code", -1)) != 200:
            raise NotifyError(f"Bark API error {data.get('code')}: {data.get('message') or 'unknown'}")
        return data

    def send_otp_request(
        self,
        *,
        request_id: str,
        approve_url: str,
        alias: str,
        issuer: str,
        account: str,
        context_url: str,
        reason: str,
        sensitive: bool,
        ttl_seconds: int,
    ) -> None:
        # Zero-secret notification: carry only neutral identifier + private Tailscale URL.
        prefix = "⚠️ " if sensitive else ""
        label = issuer or alias
        self._post(
            {
                "id": request_id,
                "title": f"{prefix}TOTP 远程确认 · {alias}",
                "body": f"{label} · 点击直开 Safari 刷 Face ID（{ttl_seconds}s 有效）",
                "url": approve_url,
                "group": "touch-otp",
                "level": "timeSensitive",
                "isArchive": "1",
            }
        )

    def send_enrollment(self, *, device_name: str, enroll_url: str, ttl_seconds: int) -> None:
        self._post(
            {
                "title": f"touch-otp 绑定 Face ID ({device_name})",
                "body": f"点击直开 Safari 完成 Passkey 绑定（{ttl_seconds}s 有效）",
                "url": enroll_url,
                "group": "touch-otp",
                "level": "timeSensitive",
                "isArchive": "1",
            }
        )

    def send_test(self, host_url: str) -> None:
        self._post(
            {
                "title": "touch-otp Bark 推送已连通",
                "body": "后续锁屏 TOTP 请求将直接推送并一键跳转 Safari（零敏感信息）",
                "url": host_url,
                "group": "touch-otp",
                "level": "timeSensitive",
                "isArchive": "1",
            }
        )

    def cancel_notification(self, request_id: str) -> None:
        try:
            self._post({"id": request_id, "delete": "1"})
        except NotifyError:
            pass


@dataclass
class NtfyNotifier:
    topic_url: str
    bearer_token: str | None = None
    timeout_seconds: float = 10.0

    def _send(self, *, title: str, message: str, click_url: str, priority: str = "high") -> None:
        headers = {
            "Title": title,
            "Priority": priority,
            "Click": click_url,
            "Tags": "lock",
        }
        if self.bearer_token:
            headers["Authorization"] = f"Bearer {self.bearer_token}"
        req = urllib.request.Request(
            self.topic_url,
            data=message.encode("utf-8"),
            headers=headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_seconds):
                pass
        except Exception as exc:
            raise NotifyError(f"ntfy push error: {type(exc).__name__}") from None

    def send_otp_request(
        self,
        *,
        request_id: str,
        approve_url: str,
        alias: str,
        issuer: str,
        account: str,
        context_url: str,
        reason: str,
        sensitive: bool,
        ttl_seconds: int,
    ) -> None:
        prefix = "[SENSITIVE] " if sensitive else ""
        parts = [f"Alias: {alias}"]
        if issuer:
            parts.append(f"Issuer: {issuer}")
        if account:
            parts.append(f"Account: {account}")
        if context_url:
            parts.append(f"Target: {context_url}")
        if reason:
            parts.append(f"Reason: {reason}")
        parts.append(f"TTL: {ttl_seconds}s ({request_id[:8]})")
        self._send(
            title=f"touch-otp {prefix}OTP Request: {alias}",
            message="\n".join(parts),
            click_url=approve_url,
            priority="urgent" if sensitive else "high",
        )

    def send_enrollment(self, *, device_name: str, enroll_url: str, ttl_seconds: int) -> None:
        self._send(
            title=f"touch-otp Passkey Enrollment ({device_name})",
            message=f"Open in Safari within {ttl_seconds}s to register your Face ID / Touch ID Passkey.",
            click_url=enroll_url,
        )

    def send_test(self, host_url: str) -> None:
        self._send(
            title="touch-otp Remote Connected",
            message=f"Push notifications configured for {host_url}",
            click_url=host_url,
            priority="default",
        )

    def cancel_notification(self, request_id: str) -> None:
        return


@dataclass
class GenericWebhookNotifier:
    webhook_url: str
    signing_secret: str | None = None
    timeout_seconds: float = 10.0

    def _post(self, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers = {"Content-Type": "application/json; charset=utf-8"}
        if self.signing_secret:
            sig = hmac.new(self.signing_secret.encode("utf-8"), body, hashlib.sha256).hexdigest()
            headers["X-TouchOTP-Signature"] = f"sha256={sig}"
        req = urllib.request.Request(self.webhook_url, data=body, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_seconds):
                pass
        except Exception as exc:
            raise NotifyError(f"Webhook HTTP error: {type(exc).__name__}") from None

    def send_otp_request(
        self,
        *,
        request_id: str,
        approve_url: str,
        alias: str,
        issuer: str,
        account: str,
        context_url: str,
        reason: str,
        sensitive: bool,
        ttl_seconds: int,
    ) -> None:
        self._post(
            {
                "event": "otp_request",
                "request_id": request_id,
                "approve_url": approve_url,
                "alias": alias,
                "issuer": issuer,
                "account": account,
                "context_url": context_url,
                "reason": reason,
                "sensitive": sensitive,
                "ttl_seconds": ttl_seconds,
            }
        )

    def send_enrollment(self, *, device_name: str, enroll_url: str, ttl_seconds: int) -> None:
        self._post(
            {
                "event": "passkey_enrollment",
                "device_name": device_name,
                "enroll_url": enroll_url,
                "ttl_seconds": ttl_seconds,
            }
        )

    def send_test(self, host_url: str) -> None:
        self._post({"event": "test", "host_url": host_url})

    def cancel_notification(self, request_id: str) -> None:
        return


def build_notifier(notifier_type: str, url: str | None, secret: str | None) -> Notifier | None:
    ntype = (notifier_type or "none").strip().lower()
    if ntype == "none" or not url:
        return None
    if ntype == "bark":
        return BarkNotifier(device_url=url)
    if ntype == "dingtalk":
        return DingTalkWebhookNotifier(webhook_url=url, signing_secret=secret)
    if ntype == "ntfy":
        return NtfyNotifier(topic_url=url, bearer_token=secret)
    if ntype == "webhook":
        return GenericWebhookNotifier(webhook_url=url, signing_secret=secret)
    raise ValueError(f"Unsupported notifier type: {ntype}")
