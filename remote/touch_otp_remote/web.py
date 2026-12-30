"""FastAPI Tailscale HTTPS + WebAuthn Face ID Remote TOTP Relay server."""

from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import html
import json
import re
import secrets
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

import webauthn
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import HTMLResponse, PlainTextResponse
from webauthn.helpers.cose import COSEAlgorithmIdentifier
from webauthn.helpers.structs import (
    AuthenticatorAttachment,
    AuthenticatorSelectionCriteria,
    PublicKeyCredentialDescriptor,
    ResidentKeyRequirement,
    UserVerificationRequirement,
)

from .config import (
    RemoteConfig,
    ensure_config_dir,
    ensure_daemon_token,
    load_config,
    load_notifier_credentials,
)
from .notifiers import Notifier, NotifyError, build_notifier
from .store import (
    AuditLogger,
    CredentialStore,
    PasskeyCredential,
    RequestManager,
    b64u_encode,
)

SECURITY_HEADERS: dict[str, str] = {
    "Cache-Control": "no-store, no-cache, must-revalidate",
    "Pragma": "no-cache",
    "Referrer-Policy": "no-referrer",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Content-Security-Policy": (
        "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
        "img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
    ),
}

PROXY_HEADERS = (
    "tailscale-user-login",
    "tailscale-user-name",
    "x-forwarded-for",
    "x-forwarded-host",
    "x-real-ip",
    "forwarded",
)

OTP_RE = re.compile(r"^[0-9]{4,8}$")


def _safe_json_for_script(data: Any) -> str:
    return json.dumps(data, ensure_ascii=False).replace("</", "<\\/")


def _make_csrf(secret: str, scope: str, ident: str) -> str:
    return hmac.new(
        secret.encode("utf-8"),
        f"touch-otp-remote:{scope}:{ident}".encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()


def _verify_csrf(secret: str, scope: str, ident: str, presented: str) -> bool:
    expected = _make_csrf(secret, scope, ident)
    return hmac.compare_digest(expected, (presented or "").strip())


COMMON_CSS = """
:root {
  color-scheme: light dark;
  --bg: #f5f5f7;
  --card: #ffffff;
  --text: #1d1d1f;
  --muted: #6e6e73;
  --border: #d2d2d7;
  --accent: #0071e3;
  --danger: #d93025;
  --ok: #137333;
  --warn-bg: #fff3cd;
  --warn-border: #f5c26b;
  --warn-text: #7a4f01;
  --danger-bg: #fde8e8;
  --danger-border: #f8b4b4;
  --danger-text: #9b1c1c;
  --ok-bg: #e6f4ea;
  --ok-border: #a8dab5;
  --ok-text: #137333;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #000000;
    --card: #1c1c1e;
    --text: #f5f5f7;
    --muted: #98989d;
    --border: #38383a;
    --accent: #0a84ff;
    --danger: #ff453a;
    --ok: #30d158;
    --warn-bg: #332701;
    --warn-border: #7a5901;
    --warn-text: #ffd666;
    --danger-bg: #3b1212;
    --danger-border: #7f1d1d;
    --danger-text: #fca5a5;
    --ok-bg: #0f2e1a;
    --ok-border: #1e5631;
    --ok-text: #86efac;
  }
}
* { box-sizing: border-box; }
body {
  margin: 0;
  padding: 16px;
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
  background: var(--bg);
  color: var(--text);
  line-height: 1.45;
  -webkit-font-smoothing: antialiased;
}
.wrap { max-width: 480px; margin: 0 auto; }
.card {
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: 18px;
  padding: 20px;
  box-shadow: 0 4px 20px rgba(0, 0, 0, 0.06);
}
h1 { font-size: 20px; margin: 0 0 12px 0; display: flex; align-items: center; gap: 8px; }
.banner {
  border-radius: 12px;
  padding: 12px 14px;
  margin-bottom: 14px;
  font-size: 14px;
  border: 1px solid transparent;
}
.banner-warn { background: var(--warn-bg); border-color: var(--warn-border); color: var(--warn-text); }
.banner-danger { background: var(--danger-bg); border-color: var(--danger-border); color: var(--danger-text); font-weight: 600; }
.banner-ok { background: var(--ok-bg); border-color: var(--ok-border); color: var(--ok-text); font-weight: 600; }
.hidden { display: none !important; }
.meta {
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 12px 14px;
  margin-bottom: 16px;
  font-size: 14px;
}
.row {
  display: flex;
  justify-content: space-between;
  gap: 12px;
  padding: 5px 0;
  border-bottom: 1px solid var(--border);
}
.row:last-child { border-bottom: none; }
.label { color: var(--muted); flex-shrink: 0; }
.val { text-align: right; word-break: break-all; font-weight: 500; }
.otp-box { margin: 16px 0; }
.otp-label-row {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-bottom: 8px;
}
.otp-input {
  width: 100%;
  font-size: 32px;
  font-weight: 700;
  letter-spacing: 0.35em;
  text-align: center;
  padding: 14px 12px;
  border-radius: 14px;
  border: 2px solid var(--border);
  background: var(--bg);
  color: var(--text);
  outline: none;
  font-variant-numeric: tabular-nums;
}
.otp-input:focus { border-color: var(--accent); }
.btn {
  width: 100%;
  border: none;
  border-radius: 14px;
  padding: 15px 16px;
  font-size: 16px;
  font-weight: 600;
  cursor: pointer;
  margin-top: 10px;
}
.btn:disabled { opacity: 0.5; cursor: not-allowed; }
.btn-primary { background: var(--accent); color: #fff; }
.btn-danger { background: transparent; color: var(--danger); border: 1.5px solid var(--danger); }
.btn-mini {
  background: var(--bg);
  color: var(--accent);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 6px 12px;
  font-size: 13px;
  font-weight: 600;
  cursor: pointer;
}
.status { margin-top: 14px; font-size: 14px; min-height: 22px; text-align: center; font-weight: 500; }
.status-ok { color: var(--ok); }
.status-err { color: var(--danger); }
.foot { margin-top: 12px; font-size: 12px; color: var(--muted); text-align: center; }
"""

CLIENT_JS = r"""'use strict';
(function () {
  const dataEl = document.getElementById('page-data');
  if (!dataEl) return;
  const page = JSON.parse(dataEl.textContent);

  function b64uToBuf(s) {
    const pad = '='.repeat((4 - (s.length % 4)) % 4);
    const bin = atob((s + pad).replace(/-/g, '+').replace(/_/g, '/'));
    return Uint8Array.from(bin, (c) => c.charCodeAt(0));
  }
  function bufToB64u(buf) {
    const bytes = new Uint8Array(buf);
    let bin = '';
    for (const x of bytes) bin += String.fromCharCode(x);
    return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
  }

  const dtBanner = document.getElementById('dt-banner');
  const ua = navigator.userAgent || '';
  if (dtBanner && /DingTalk|AliApp|MicroMessenger/i.test(ua)) {
    dtBanner.classList.remove('hidden');
  }
  const copyUrlBtn = document.getElementById('btn-copy-url');
  if (copyUrlBtn) {
    copyUrlBtn.addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText(window.location.href);
        copyUrlBtn.textContent = 'Copied! Open in Safari';
      } catch (_) {
        copyUrlBtn.textContent = 'Tap ⋯ -> Open in Safari';
      }
    });
  }

  const countdownEl = document.getElementById('countdown');
  if (countdownEl && typeof page.remaining_seconds === 'number') {
    let left = page.remaining_seconds;
    const renderLeft = () => {
      countdownEl.textContent = left > 0 ? `${left}s` : 'Expired';
    };
    renderLeft();
    const timer = setInterval(() => {
      left = Math.max(0, left - 1);
      renderLeft();
      if (left === 0) {
        clearInterval(timer);
        const btn = document.getElementById('btn-approve') || document.getElementById('btn-enroll');
        if (btn) btn.disabled = true;
      }
    }, 1000);
  }

  const statusEl = document.getElementById('status-msg');
  function setStatus(text, kind) {
    if (!statusEl) return;
    statusEl.textContent = text;
    statusEl.className = 'status' + (kind === 'ok' ? ' status-ok' : kind === 'err' ? ' status-err' : '');
  }

  if (page.mode === 'approve') {
    const otpInput = document.getElementById('otp-input');
    const pasteBtn = document.getElementById('btn-paste');
    const approveBtn = document.getElementById('btn-approve');
    const denyBtn = document.getElementById('btn-deny');

    function sanitizeOtp(v) {
      return (v || '').replace(/[^0-9]/g, '').slice(0, 8);
    }

    if (otpInput) {
      otpInput.addEventListener('input', () => {
        const clean = sanitizeOtp(otpInput.value);
        if (otpInput.value !== clean) otpInput.value = clean;
      });
    }

    if (pasteBtn && otpInput) {
      pasteBtn.addEventListener('click', async () => {
        try {
          const text = await navigator.clipboard.readText();
          const digits = sanitizeOtp(text);
          if (!digits) {
            setStatus('No numeric OTP found in clipboard', 'err');
            return;
          }
          otpInput.value = digits;
          setStatus(`Pasted ${digits.length}-digit code — tap Face ID to submit`, 'ok');
        } catch (_) {
          otpInput.focus();
          setStatus('Long-press the input box to paste', '');
        }
      });
    }

    if (approveBtn) {
      approveBtn.addEventListener('click', async () => {
        const code = sanitizeOtp(otpInput ? otpInput.value : '');
        if (code.length < 4 || code.length > 8) {
          setStatus('Enter or paste a 4–8 digit OTP code first', 'err');
          if (otpInput) otpInput.focus();
          return;
        }
        if (!window.PublicKeyCredential || !navigator.credentials) {
          setStatus('WebAuthn unsupported here — tap ⋯ -> Open in Safari', 'err');
          return;
        }
        approveBtn.disabled = true;
        setStatus('Prompting Face ID / Passkey...', '');
        try {
          const opts = JSON.parse(JSON.stringify(page.webauthn_options));
          opts.challenge = b64uToBuf(opts.challenge);
          if (Array.isArray(opts.allowCredentials)) {
            opts.allowCredentials = opts.allowCredentials.map((c) => ({
              ...c,
              id: b64uToBuf(c.id),
            }));
          }
          const cred = await navigator.credentials.get({ publicKey: opts });
          const payload = {
            otp_code: code,
            credential: {
              id: cred.id,
              rawId: bufToB64u(cred.rawId),
              type: cred.type,
              response: {
                clientDataJSON: bufToB64u(cred.response.clientDataJSON),
                authenticatorData: bufToB64u(cred.response.authenticatorData),
                signature: bufToB64u(cred.response.signature),
                userHandle: cred.response.userHandle ? bufToB64u(cred.response.userHandle) : null,
              },
            },
          };
          setStatus('Verified — relaying securely to Mac...', '');
          const res = await fetch('/r/' + encodeURIComponent(page.request_id) + '/verify', {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'X-CSRF-Token': page.csrf_token,
            },
            body: JSON.stringify(payload),
          });
          const data = await res.json().catch(() => ({}));
          if (res.ok) {
            if (otpInput) otpInput.value = '';
            if (denyBtn) denyBtn.disabled = true;
            setStatus('✅ Face ID verified — OTP delivered to Mac (safe to close)', 'ok');
          } else {
            approveBtn.disabled = false;
            setStatus('❌ Failed: ' + (data.detail || ('HTTP ' + res.status)), 'err');
          }
        } catch (err) {
          approveBtn.disabled = false;
          setStatus('Verification cancelled: ' + (err && err.message ? err.message : String(err)), 'err');
        }
      });
    }

    if (denyBtn) {
      denyBtn.addEventListener('click', async () => {
        denyBtn.disabled = true;
        if (approveBtn) approveBtn.disabled = true;
        const res = await fetch('/r/' + encodeURIComponent(page.request_id) + '/deny', {
          method: 'POST',
          headers: { 'X-CSRF-Token': page.csrf_token },
        });
        if (res.ok) {
          setStatus('⛔ Denied — Mac task aborted (fail-closed)', 'err');
        } else {
          setStatus('Deny returned HTTP ' + res.status, 'err');
        }
      });
    }
  }

  if (page.mode === 'enroll') {
    const enrollBtn = document.getElementById('btn-enroll');
    if (enrollBtn) {
      enrollBtn.addEventListener('click', async () => {
        if (!window.PublicKeyCredential || !navigator.credentials) {
          setStatus('WebAuthn unsupported here — tap ⋯ -> Open in Safari', 'err');
          return;
        }
        enrollBtn.disabled = true;
        setStatus('Prompting Face ID to create Passkey...', '');
        try {
          const opts = JSON.parse(JSON.stringify(page.webauthn_options));
          opts.challenge = b64uToBuf(opts.challenge);
          opts.user.id = b64uToBuf(opts.user.id);
          if (Array.isArray(opts.excludeCredentials)) {
            opts.excludeCredentials = opts.excludeCredentials.map((c) => ({
              ...c,
              id: b64uToBuf(c.id),
            }));
          }
          const cred = await navigator.credentials.create({ publicKey: opts });
          const transports = typeof cred.response.getTransports === 'function'
            ? cred.response.getTransports()
            : [];
          const payload = {
            credential: {
              id: cred.id,
              rawId: bufToB64u(cred.rawId),
              type: cred.type,
              response: {
                clientDataJSON: bufToB64u(cred.response.clientDataJSON),
                attestationObject: bufToB64u(cred.response.attestationObject),
                transports,
              },
            },
          };
          const res = await fetch('/enroll/' + encodeURIComponent(page.token) + '/finish', {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'X-CSRF-Token': page.csrf_token,
            },
            body: JSON.stringify(payload),
          });
          const data = await res.json().catch(() => ({}));
          if (res.ok) {
            setStatus('✅ Passkey registered! You can close this tab.', 'ok');
          } else {
            enrollBtn.disabled = false;
            setStatus('❌ Registration failed: ' + (data.detail || ('HTTP ' + res.status)), 'err');
          }
        } catch (err) {
          enrollBtn.disabled = false;
          setStatus('Registration incomplete: ' + (err && err.message ? err.message : String(err)), 'err');
        }
      });
    }
  }
})();
"""


def _render_approval_html(
    *,
    request_id: str,
    alias: str,
    issuer: str,
    account: str,
    context_url: str,
    reason: str,
    sensitive: bool,
    tags: list[str],
    expected_digits: int,
    remaining_seconds: int,
    webauthn_options: dict[str, Any],
    csrf_token: str,
) -> str:
    tier_banner = (
        '<div class="banner banner-danger">⚠️ 敏感 / 受限账号 (Sensitive)：请务必核对目标站点与操作意图后再刷 Face ID 提交</div>'
        if sensitive
        else '<div class="banner banner-ok">✅ 工作白名单账号 (Allowlisted)：请确认本次操作符合预期</div>'
    )
    rows: list[str] = [
        f'<div class="row"><span class="label">条目别名</span><span class="val"><code>{html.escape(alias)}</code></span></div>'
    ]
    if issuer:
        rows.append(f'<div class="row"><span class="label">服务提供方</span><span class="val">{html.escape(issuer)}</span></div>')
    if account:
        rows.append(f'<div class="row"><span class="label">账号</span><span class="val"><code>{html.escape(account)}</code></span></div>')
    if tags:
        rows.append(f'<div class="row"><span class="label">标签</span><span class="val">{html.escape(", ".join(tags))}</span></div>')
    if context_url:
        rows.append(f'<div class="row"><span class="label">目标站点</span><span class="val">{html.escape(context_url)}</span></div>')
    if reason:
        rows.append(f'<div class="row"><span class="label">操作意图</span><span class="val">{html.escape(reason)}</span></div>')
    rows.append(
        f'<div class="row"><span class="label">剩余有效期</span><span class="val" id="countdown">{remaining_seconds}s</span></div>'
    )

    page_data = _safe_json_for_script(
        {
            "mode": "approve",
            "request_id": request_id,
            "remaining_seconds": remaining_seconds,
            "csrf_token": csrf_token,
            "webauthn_options": webauthn_options,
        }
    )

    return f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover" />
<title>touch-otp · Remote Face ID</title>
<style>{COMMON_CSS}</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <h1>🔐 touch-otp 远程确认</h1>
    <div id="dt-banner" class="banner banner-warn hidden">
      检测到内置浏览器：Face ID 需要在 <strong>Safari</strong> 中执行。请点右上角 <strong>⋯ → 在 Safari 中打开</strong>。
      <div style="margin-top:8px"><button id="btn-copy-url" class="btn-mini" type="button">复制本页链接</button></div>
    </div>
    {tier_banner}
    <div class="meta">{"".join(rows)}</div>
    <div class="otp-box">
      <div class="otp-label-row">
        <label for="otp-input" style="font-size:14px;font-weight:600">动态码（支持 4–8 位，参考 {expected_digits} 位）</label>
        <button id="btn-paste" class="btn-mini" type="button">📋 粘贴剪贴板</button>
      </div>
      <input
        id="otp-input"
        class="otp-input"
        type="text"
        inputmode="numeric"
        pattern="[0-9]*"
        autocomplete="one-time-code"
        maxlength="8"
        placeholder="输入动态码"
      />
    </div>
    <button id="btn-approve" class="btn btn-primary" type="button">Face ID 确认并提交</button>
    <button id="btn-deny" class="btn btn-danger" type="button">拒绝并中止 (Deny)</button>
    <div id="status-msg" class="status"></div>
    <div class="foot">Private HTTPS Relay · Zero Cloud Seed · Zero Chat Log · Req {html.escape(request_id[:8])}</div>
  </div>
</div>
<script id="page-data" type="application/json">{page_data}</script>
<script src="/static/app.js" defer></script>
</body>
</html>
"""


def _render_enroll_html(
    *,
    token: str,
    device_name: str,
    rp_id: str,
    remaining_seconds: int,
    webauthn_options: dict[str, Any],
    csrf_token: str,
) -> str:
    page_data = _safe_json_for_script(
        {
            "mode": "enroll",
            "token": token,
            "remaining_seconds": remaining_seconds,
            "csrf_token": csrf_token,
            "webauthn_options": webauthn_options,
        }
    )
    return f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover" />
<title>touch-otp · 绑定 Passkey</title>
<style>{COMMON_CSS}</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <h1>🔑 绑定 Face ID Passkey</h1>
    <div id="dt-banner" class="banner banner-warn hidden">
      检测到内置浏览器：请点右上角 <strong>⋯ → 在 Safari 中打开</strong> 完成 Passkey 绑定。
      <div style="margin-top:8px"><button id="btn-copy-url" class="btn-mini" type="button">复制本页链接</button></div>
    </div>
    <div class="meta">
      <div class="row"><span class="label">设备名称</span><span class="val">{html.escape(device_name)}</span></div>
      <div class="row"><span class="label">域名 (RP ID)</span><span class="val"><code>{html.escape(rp_id)}</code></span></div>
      <div class="row"><span class="label">剩余有效期</span><span class="val" id="countdown">{remaining_seconds}s</span></div>
    </div>
    <button id="btn-enroll" class="btn btn-primary" type="button">使用 Face ID 绑定此设备</button>
    <div id="status-msg" class="status"></div>
    <div class="foot">Public key stored locally on Mac · Private key stays on your device</div>
  </div>
</div>
<script id="page-data" type="application/json">{page_data}</script>
<script src="/static/app.js" defer></script>
</body>
</html>
"""


def _render_terminal_page(title: str, message: str) -> str:
    return f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>{html.escape(title)}</title>
<style>{COMMON_CSS}</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <h1>{html.escape(title)}</h1>
    <p>{html.escape(message)}</p>
  </div>
</div>
</body>
</html>
"""


def create_app(
    *,
    config: RemoteConfig | None = None,
    config_dir: Path | None = None,
    daemon_token: str | None = None,
    csrf_secret: str | None = None,
    notifier: Notifier | None = None,
    allow_cross_platform_enroll: bool = False,
) -> FastAPI:
    cfg_dir = ensure_config_dir(config_dir)
    cfg = config or load_config(cfg_dir)
    tok = daemon_token or ensure_daemon_token(cfg_dir)
    csrf_key = csrf_secret or secrets.token_hex(32)
    cred_store = CredentialStore(cfg_dir)
    audit = AuditLogger(cfg_dir)
    manager = RequestManager()

    app = FastAPI(title="touch-otp Remote Relay", docs_url=None, redoc_url=None, openapi_url=None)
    app.state.config = cfg
    app.state.cred_store = cred_store
    app.state.audit = audit
    app.state.manager = manager

    def _get_notifier() -> Notifier | None:
        if notifier is not None:
            return notifier
        live_cfg = load_config(cfg_dir)
        url, sec = load_notifier_credentials(live_cfg.notifier_keychain_service)
        return build_notifier(live_cfg.notifier_type, url, sec)

    def _require_local_cli(request: Request, authorization: str | None) -> None:
        for hdr in PROXY_HEADERS:
            if hdr in request.headers:
                raise HTTPException(status_code=403, detail="ERR_LOCAL_ONLY_API")
        client_host = request.client.host if request.client else ""
        if client_host not in ("127.0.0.1", "::1", "testclient"):
            raise HTTPException(status_code=403, detail="ERR_LOCAL_ONLY_API")
        presented = ""
        if authorization and authorization.lower().startswith("bearer "):
            presented = authorization[7:].strip()
        if not hmac.compare_digest(tok, presented):
            raise HTTPException(status_code=401, detail="ERR_INVALID_DAEMON_TOKEN")

    @app.get("/healthz")
    def healthz() -> dict[str, Any]:
        return {
            "status": "ok",
            "rp_id": cfg.rp_id,
            "passkey_count": len(cred_store.list_all(active_only=True)),
        }

    @app.get("/static/app.js")
    def static_app_js() -> PlainTextResponse:
        return PlainTextResponse(
            CLIENT_JS,
            media_type="application/javascript; charset=utf-8",
            headers=SECURITY_HEADERS,
        )

    @app.post("/api/v1/requests")
    async def api_create_request(
        request: Request,
        authorization: str | None = Header(default=None),
    ) -> dict[str, Any]:
        _require_local_cli(request, authorization)
        active_creds = cred_store.list_all(active_only=True)
        if not active_creds:
            raise HTTPException(
                status_code=412,
                detail="ERR_NO_PASSKEY_REGISTERED: run 'touch-otp remote enroll' in a terminal first",
            )
        pending = manager.active_pending_requests()
        if pending:
            raise HTTPException(
                status_code=409,
                detail=f"ERR_PENDING_REQUEST_EXISTS: active request {pending[0].request_id} is still pending; cancel or wait for it first",
            )
        body = await request.json()
        alias = str(body.get("alias") or "").strip()
        if not alias:
            raise HTTPException(status_code=400, detail="ERR_MISSING_ALIAS")
        ttl = int(body.get("ttl_seconds") or cfg.default_ttl_seconds)
        req = manager.create_request(
            alias=alias,
            issuer=str(body.get("issuer") or ""),
            account=str(body.get("account") or ""),
            context_url=str(body.get("context_url") or ""),
            reason=str(body.get("reason") or ""),
            sensitive=bool(body.get("sensitive", False)),
            tags=list(body.get("tags") or []),
            expected_digits=int(body.get("expected_digits") or 6),
            ttl_seconds=ttl,
        )
        approve_url = f"{cfg.base_url}/r/{req.request_id}"
        audit.log(
            "request_created",
            request_id=req.request_id,
            alias=req.alias,
            issuer=req.issuer,
            sensitive=req.sensitive,
            ttl_seconds=ttl,
        )
        pushed = False
        push_error = ""
        if bool(body.get("push_notify", True)):
            n = _get_notifier()
            if n is not None:
                try:
                    await asyncio.to_thread(
                        n.send_otp_request,
                        request_id=req.request_id,
                        approve_url=approve_url,
                        alias=req.alias,
                        issuer=req.issuer,
                        account=req.account,
                        context_url=req.context_url,
                        reason=req.reason,
                        sensitive=req.sensitive,
                        ttl_seconds=req.remaining_seconds(),
                    )
                    pushed = True
                    audit.log("notifier_pushed", request_id=req.request_id, alias=req.alias)
                except NotifyError as exc:
                    push_error = str(exc)
                    audit.log("notifier_push_failed", request_id=req.request_id, error=push_error)
            else:
                push_error = "ERR_NOTIFIER_NOT_CONFIGURED"
        return {
            "request_id": req.request_id,
            "approve_url": approve_url,
            "expires_at": req.expires_at.isoformat(),
            "pushed": pushed,
            "push_error": push_error,
        }

    @app.get("/api/v1/requests/{request_id}/wait")
    async def api_wait_request(
        request_id: str,
        request: Request,
        timeout: int = 30,
        authorization: str | None = Header(default=None),
    ) -> dict[str, Any]:
        _require_local_cli(request, authorization)
        req = manager.get_request(request_id)
        if req is None:
            raise HTTPException(status_code=404, detail="ERR_REQUEST_NOT_FOUND")
        wait_s = max(1, min(int(timeout), 60))
        if req.status == "PENDING" and not req.is_expired():
            rem = min(wait_s, max(1, req.remaining_seconds()))
            try:
                await asyncio.wait_for(req.event.wait(), timeout=rem)
            except TimeoutError:
                pass
        status, otp_code = manager.pop_otp(request_id)
        if status == "APPROVED" and otp_code is not None:
            audit.log("otp_delivered_to_cli", request_id=request_id, alias=req.alias)
            return {"request_id": request_id, "status": "APPROVED", "otp_code": otp_code}
        if status == "EXPIRED":
            n = _get_notifier()
            if n is not None and hasattr(n, "cancel_notification"):
                await asyncio.to_thread(n.cancel_notification, request_id)
        return {"request_id": request_id, "status": status}

    @app.post("/api/v1/requests/{request_id}/cancel")
    async def api_cancel_request(
        request_id: str,
        request: Request,
        authorization: str | None = Header(default=None),
    ) -> dict[str, Any]:
        _require_local_cli(request, authorization)
        canceled = manager.cancel_request(request_id)
        if canceled:
            audit.log("request_canceled", request_id=request_id)
            n = _get_notifier()
            if n is not None and hasattr(n, "cancel_notification"):
                await asyncio.to_thread(n.cancel_notification, request_id)
        return {"request_id": request_id, "canceled": canceled}

    @app.post("/api/v1/enrollments")
    async def api_create_enrollment(
        request: Request,
        authorization: str | None = Header(default=None),
    ) -> dict[str, Any]:
        _require_local_cli(request, authorization)
        body = await request.json()
        device_name = str(body.get("device_name") or "Phone").strip()
        ttl = int(body.get("ttl_seconds") or 180)
        sess = manager.create_enrollment(device_name=device_name, ttl_seconds=ttl)
        enroll_url = f"{cfg.base_url}/enroll/{sess.token}"
        audit.log("enrollment_created", device_name=sess.device_name, ttl_seconds=ttl)
        pushed = False
        push_error = ""
        if bool(body.get("push_notify", True)):
            n = _get_notifier()
            if n is not None:
                try:
                    await asyncio.to_thread(
                        n.send_enrollment,
                        device_name=sess.device_name,
                        enroll_url=enroll_url,
                        ttl_seconds=ttl,
                    )
                    pushed = True
                except NotifyError as exc:
                    push_error = str(exc)
            else:
                push_error = "ERR_NOTIFIER_NOT_CONFIGURED"
        return {
            "token": sess.token,
            "enroll_url": enroll_url,
            "expires_at": sess.expires_at.isoformat(),
            "pushed": pushed,
            "push_error": push_error,
        }

    @app.get("/api/v1/enrollments/{token}/wait")
    async def api_wait_enrollment(
        token: str,
        request: Request,
        timeout: int = 30,
        authorization: str | None = Header(default=None),
    ) -> dict[str, Any]:
        _require_local_cli(request, authorization)
        sess = manager.get_enrollment(token)
        if sess is None:
            raise HTTPException(status_code=404, detail="ERR_ENROLLMENT_NOT_FOUND")
        if not sess.consumed and not sess.is_expired():
            try:
                await asyncio.wait_for(sess.event.wait(), timeout=max(1, min(int(timeout), 60)))
            except TimeoutError:
                pass
        if sess.consumed:
            return {"status": "COMPLETED", "credential_id": sess.credential_id_b64u}
        if sess.is_expired():
            return {"status": "EXPIRED"}
        return {"status": "PENDING"}

    @app.get("/r/{request_id}")
    def get_approval_page(request_id: str) -> HTMLResponse:
        req = manager.get_request(request_id)
        if req is None:
            return HTMLResponse(
                _render_terminal_page("请求不存在", "该远程确认请求不存在或已被清理。"),
                status_code=404,
                headers=SECURITY_HEADERS,
            )
        if req.status != "PENDING":
            return HTMLResponse(
                _render_terminal_page(
                    f"请求已结束 ({req.status})",
                    "该一次性请求已处理、已拒绝或已过期，无法重复提交。",
                ),
                status_code=410,
                headers=SECURITY_HEADERS,
            )
        creds = cred_store.list_all(active_only=True)
        if not creds:
            return HTMLResponse(
                _render_terminal_page("尚未绑定 Passkey", "请先在 Mac 终端运行 touch-otp remote enroll 绑定手机 Passkey。"),
                status_code=412,
                headers=SECURITY_HEADERS,
            )
        allow_list = [PublicKeyCredentialDescriptor(id=c.credential_id_bytes) for c in creds]
        auth_opts = webauthn.generate_authentication_options(
            rp_id=cfg.rp_id,
            challenge=req.challenge,
            timeout=60000,
            allow_credentials=allow_list,
            user_verification=UserVerificationRequirement.REQUIRED,
        )
        csrf = _make_csrf(csrf_key, "approve", req.request_id)
        html_body = _render_approval_html(
            request_id=req.request_id,
            alias=req.alias,
            issuer=req.issuer,
            account=req.account,
            context_url=req.context_url,
            reason=req.reason,
            sensitive=req.sensitive,
            tags=req.tags,
            expected_digits=req.expected_digits,
            remaining_seconds=req.remaining_seconds(),
            webauthn_options=json.loads(webauthn.options_to_json(auth_opts)),
            csrf_token=csrf,
        )
        return HTMLResponse(html_body, headers=SECURITY_HEADERS)

    @app.post("/r/{request_id}/verify")
    async def post_approval_verify(
        request_id: str,
        request: Request,
        x_csrf_token: str | None = Header(default=None),
    ) -> dict[str, Any]:
        if not _verify_csrf(csrf_key, "approve", request_id, x_csrf_token or ""):
            raise HTTPException(status_code=403, detail="ERR_INVALID_CSRF_TOKEN")

        req = manager.get_request(request_id)
        if req is None:
            raise HTTPException(status_code=404, detail="ERR_REQUEST_NOT_FOUND")
        if req.status != "PENDING" or req.is_expired():
            raise HTTPException(status_code=409, detail=f"ERR_REQUEST_NOT_PENDING:{req.status}")

        body = await request.json()
        raw_otp = re.sub(r"[\s-]+", "", str(body.get("otp_code") or ""))
        if not OTP_RE.match(raw_otp):
            raise HTTPException(status_code=400, detail="ERR_INVALID_OTP_FORMAT")

        cred_payload = body.get("credential")
        if not isinstance(cred_payload, dict) or not cred_payload.get("id"):
            raise HTTPException(status_code=400, detail="ERR_MISSING_WEBAUTHN_CREDENTIAL")

        cred_id = str(cred_payload["id"])
        stored = cred_store.get(cred_id)
        if stored is None:
            audit.log("webauthn_unknown_credential", request_id=request_id, credential_id=cred_id[:16])
            raise HTTPException(status_code=403, detail="ERR_UNKNOWN_OR_REVOKED_PASSKEY")

        expected_challenge = req.challenge
        if not expected_challenge:
            raise HTTPException(status_code=409, detail="ERR_CHALLENGE_ALREADY_CONSUMED")

        try:
            verified = webauthn.verify_authentication_response(
                credential=cred_payload,
                expected_challenge=expected_challenge,
                expected_rp_id=cfg.rp_id,
                expected_origin=cfg.rp_origin,
                credential_public_key=stored.public_key_bytes,
                credential_current_sign_count=stored.sign_count,
                require_user_verification=True,
            )
        except Exception as exc:
            audit.log("webauthn_verify_failed", request_id=request_id, error=type(exc).__name__)
            raise HTTPException(status_code=403, detail=f"ERR_WEBAUTHN_VERIFY_FAILED:{type(exc).__name__}") from None

        cred_store.update_sign_count(stored.credential_id_b64u, verified.new_sign_count)
        ok = manager.approve_request(
            request_id,
            otp_code=raw_otp,
            credential_id_b64u=stored.credential_id_b64u,
        )
        if not ok:
            raise HTTPException(status_code=409, detail="ERR_CONCURRENT_STATE_CHANGE")

        audit.log(
            "request_approved",
            request_id=request_id,
            alias=req.alias,
            sensitive=req.sensitive,
            device_name=stored.device_name,
            credential_id=stored.credential_id_b64u[:16],
        )
        return {"request_id": request_id, "status": "APPROVED"}

    @app.post("/r/{request_id}/deny")
    def post_approval_deny(
        request_id: str,
        x_csrf_token: str | None = Header(default=None),
    ) -> dict[str, Any]:
        if not _verify_csrf(csrf_key, "approve", request_id, x_csrf_token or ""):
            raise HTTPException(status_code=403, detail="ERR_INVALID_CSRF_TOKEN")
        req = manager.get_request(request_id)
        if req is None:
            raise HTTPException(status_code=404, detail="ERR_REQUEST_NOT_FOUND")
        denied = manager.deny_request(request_id)
        if denied:
            audit.log("request_denied", request_id=request_id, alias=req.alias)
        return {"request_id": request_id, "status": "DENIED" if denied else req.status}

    @app.get("/enroll/{token}")
    def get_enroll_page(token: str) -> HTMLResponse:
        sess = manager.get_enrollment(token)
        if sess is None or sess.consumed or sess.is_expired():
            return HTMLResponse(
                _render_terminal_page("绑定链接已失效", "该一次性 Passkey 绑定链接已使用或已过期，请在 Mac 终端重新执行 touch-otp remote enroll。"),
                status_code=410,
                headers=SECURITY_HEADERS,
            )
        existing = [
            PublicKeyCredentialDescriptor(id=c.credential_id_bytes)
            for c in cred_store.list_all(active_only=True)
        ]
        sel = AuthenticatorSelectionCriteria(
            authenticator_attachment=(None if allow_cross_platform_enroll else AuthenticatorAttachment.PLATFORM),
            resident_key=ResidentKeyRequirement.REQUIRED,
            user_verification=UserVerificationRequirement.REQUIRED,
        )
        reg_opts = webauthn.generate_registration_options(
            rp_id=cfg.rp_id,
            rp_name=cfg.rp_name,
            user_id=sess.user_id,
            user_name=f"{cfg.user_display_name}@{cfg.rp_id}",
            user_display_name=f"{cfg.user_display_name} ({sess.device_name})",
            challenge=sess.challenge,
            timeout=60000,
            authenticator_selection=sel,
            exclude_credentials=existing,
            supported_pub_key_algs=[
                COSEAlgorithmIdentifier.ECDSA_SHA_256,
                COSEAlgorithmIdentifier.RSASSA_PKCS1_v1_5_SHA_256,
            ],
        )
        csrf = _make_csrf(csrf_key, "enroll", sess.token)
        remaining = max(0, int((sess.expires_at - datetime.now(UTC)).total_seconds()))
        html_body = _render_enroll_html(
            token=sess.token,
            device_name=sess.device_name,
            rp_id=cfg.rp_id,
            remaining_seconds=remaining,
            webauthn_options=json.loads(webauthn.options_to_json(reg_opts)),
            csrf_token=csrf,
        )
        return HTMLResponse(html_body, headers=SECURITY_HEADERS)

    @app.post("/enroll/{token}/finish")
    async def post_enroll_finish(
        token: str,
        request: Request,
        x_csrf_token: str | None = Header(default=None),
    ) -> dict[str, Any]:
        if not _verify_csrf(csrf_key, "enroll", token, x_csrf_token or ""):
            raise HTTPException(status_code=403, detail="ERR_INVALID_CSRF_TOKEN")
        sess = manager.get_enrollment(token)
        if sess is None or sess.consumed or sess.is_expired():
            raise HTTPException(status_code=410, detail="ERR_ENROLLMENT_EXPIRED_OR_USED")

        body = await request.json()
        cred_payload = body.get("credential")
        if not isinstance(cred_payload, dict):
            raise HTTPException(status_code=400, detail="ERR_MISSING_CREDENTIAL")

        try:
            verified = webauthn.verify_registration_response(
                credential=cred_payload,
                expected_challenge=sess.challenge,
                expected_rp_id=cfg.rp_id,
                expected_origin=cfg.rp_origin,
                require_user_verification=True,
            )
        except Exception as exc:
            audit.log("passkey_enroll_failed", device_name=sess.device_name, error=type(exc).__name__)
            raise HTTPException(status_code=403, detail=f"ERR_REGISTRATION_VERIFY_FAILED:{type(exc).__name__}") from None

        cred_id_b64u = b64u_encode(verified.credential_id)
        transports = list((cred_payload.get("response") or {}).get("transports") or [])
        cred = PasskeyCredential(
            credential_id_b64u=cred_id_b64u,
            public_key_b64=base64.b64encode(verified.credential_public_key).decode("ascii"),
            sign_count=int(verified.sign_count),
            device_name=sess.device_name,
            registered_at=datetime.now(UTC).isoformat(),
            transports=transports,
        )
        cred_store.add(cred)
        manager.complete_enrollment(token, cred_id_b64u)
        audit.log(
            "passkey_registered",
            device_name=sess.device_name,
            credential_id=cred_id_b64u[:16],
        )
        return {"status": "REGISTERED", "credential_id": cred_id_b64u, "device_name": sess.device_name}

    return app
