"""CLI for `touch-otp remote` subcommands."""

from __future__ import annotations

import argparse
import getpass
import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

from .config import (
    RemoteConfig,
    detect_tailscale_dns_name,
    ensure_config_dir,
    ensure_daemon_token,
    load_config,
    load_notifier_credentials,
    lookup_touch_otp_metadata,
    save_config,
    save_notifier_credentials,
)
from .notifiers import NotifyError, build_notifier
from .store import CredentialStore

LAUNCHAGENT_LABEL = "com.touch-otp.remote"
LAUNCHAGENT_PLIST = Path.home() / "Library" / "LaunchAgents" / f"{LAUNCHAGENT_LABEL}.plist"
LOG_PATH = Path.home() / "Library" / "Logs" / "touch-otp-remote.log"


def _eprint(msg: str) -> None:
    print(msg, file=sys.stderr)


def _daemon_request(
    cfg: RemoteConfig,
    token: str,
    method: str,
    path: str,
    payload: dict[str, Any] | None = None,
    timeout: float = 40.0,
) -> dict[str, Any]:
    url = f"{cfg.local_api_url}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Authorization": f"Bearer {token}"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", errors="replace")
        try:
            detail = json.loads(raw).get("detail", raw)
        except Exception:
            detail = raw
        raise RuntimeError(f"HTTP {exc.code}: {detail}") from None
    except urllib.error.URLError as exc:
        raise RuntimeError(
            f"Cannot connect to local touch-otp remote daemon ({cfg.local_api_url}): {exc.reason}. "
            "Start it with 'touch-otp remote service install' or 'touch-otp remote serve'."
        ) from None


def cmd_serve(args: argparse.Namespace) -> int:
    import uvicorn

    from .web import create_app

    cfg_dir = ensure_config_dir(args.config_dir)
    cfg = load_config(cfg_dir)
    if args.port:
        cfg.bind_port = args.port
    app = create_app(
        config=cfg,
        config_dir=cfg_dir,
        allow_cross_platform_enroll=bool(args.allow_cross_platform),
    )
    uvicorn.run(
        app,
        host=cfg.bind_host,
        port=cfg.bind_port,
        log_level="info",
        access_log=False,
    )
    return 0


def cmd_setup_notifier(args: argparse.Namespace) -> int:
    if not sys.stdin.isatty() and not args.url:
        _eprint("ERR_TTY_REQUIRED: run 'touch-otp remote setup-notifier' in an interactive terminal.")
        return 2
    cfg_dir = ensure_config_dir(args.config_dir)
    cfg = load_config(cfg_dir)
    ntype = args.type.strip().lower()
    url = args.url or getpass.getpass(f"{ntype} Webhook/Topic URL (hidden): ").strip()
    secret = args.secret
    if not secret and sys.stdin.isatty() and ntype != "bark":
        prompt = (
            "DingTalk Signing Secret (SEC..., hidden): "
            if ntype == "dingtalk"
            else "Optional Secret / Bearer Token (hidden, Enter to skip): "
        )
        secret = getpass.getpass(prompt).strip()
    try:
        save_notifier_credentials(ntype, url, secret, service=cfg.notifier_keychain_service)
    except Exception as exc:
        _eprint(f"ERROR: {exc}")
        return 2
    cfg.notifier_type = ntype
    save_config(cfg, cfg_dir)
    _eprint(f"Saved {ntype} notifier credentials to macOS Keychain (service={cfg.notifier_keychain_service}).")
    if not args.no_test:
        n = build_notifier(ntype, url, secret or None)
        assert n is not None
        try:
            n.send_test(cfg.base_url)
            _eprint("Test push notification sent successfully!")
        except NotifyError as exc:
            _eprint(f"WARN: Saved to Keychain, but test push failed: {exc}")
            return 1
    return 0


def cmd_enroll(args: argparse.Namespace) -> int:
    if not sys.stdin.isatty() and not args.allow_non_tty_test:
        _eprint("ERR_TTY_REQUIRED: 'touch-otp remote enroll' must be run interactively by the user.")
        return 2
    cfg_dir = ensure_config_dir(args.config_dir)
    cfg = load_config(cfg_dir)
    token = ensure_daemon_token(cfg_dir)
    try:
        created = _daemon_request(
            cfg,
            token,
            "POST",
            "/api/v1/enrollments",
            {
                "device_name": args.name,
                "ttl_seconds": args.ttl,
                "push_notify": not args.no_push,
            },
        )
    except RuntimeError as exc:
        _eprint(f"ERROR: {exc}")
        return 2

    enroll_url = created["enroll_url"]
    enroll_tok = created["token"]
    _eprint(f"Enrollment URL (open in phone Safari within {args.ttl}s):")
    print(enroll_url, flush=True)
    if created.get("pushed"):
        _eprint("Push notification sent — open on phone (tap '⋯ -> Open in Safari' if inside an app).")
    elif created.get("push_error"):
        _eprint(f"Note: push skipped/failed ({created['push_error']}); open the URL above directly in Safari.")

    if args.no_wait:
        return 0

    deadline = time.monotonic() + args.ttl + 5
    _eprint("Waiting for Face ID / Passkey registration...")
    while time.monotonic() < deadline:
        try:
            res = _daemon_request(cfg, token, "GET", f"/api/v1/enrollments/{enroll_tok}/wait?timeout=20", timeout=25)
        except RuntimeError as exc:
            _eprint(f"ERROR: {exc}")
            return 2
        st = res.get("status")
        if st == "COMPLETED":
            _eprint(f"SUCCESS: Passkey registered! credential_id={res.get('credential_id', '')[:16]}...")
            return 0
        if st == "EXPIRED":
            _eprint("ERR_EXPIRED: enrollment link expired before completion.")
            return 3
    _eprint("ERR_EXPIRED: timed out waiting for registration.")
    return 3


def cmd_passkeys(args: argparse.Namespace) -> int:
    cfg_dir = ensure_config_dir(args.config_dir)
    store = CredentialStore(cfg_dir)
    if args.action == "list":
        creds = store.list_all(active_only=not args.all)
        if not creds:
            print("No Passkeys registered. Run 'touch-otp remote enroll' to bind your phone.")
            return 0
        for c in creds:
            state = "REVOKED" if c.revoked else "ACTIVE"
            print(
                f"{c.credential_id_b64u[:16]}  {state:7s}  device={c.device_name!r}  "
                f"sign_count={c.sign_count}  registered={c.registered_at}"
            )
        return 0
    if args.action == "revoke":
        if not sys.stdin.isatty():
            _eprint("ERR_TTY_REQUIRED: revoking Passkeys requires an interactive terminal.")
            return 2
        if not args.id_prefix:
            _eprint("Usage: touch-otp remote passkeys revoke <credential_id_prefix>")
            return 2
        revoked = store.revoke(args.id_prefix)
        if revoked is None:
            _eprint("No unique active Passkey matched that prefix.")
            return 1
        print(f"Revoked Passkey {revoked.credential_id_b64u[:16]} ({revoked.device_name})")
        return 0
    return 2


def cmd_request(args: argparse.Namespace) -> int:
    cfg_dir = ensure_config_dir(args.config_dir)
    cfg = load_config(cfg_dir)
    token = ensure_daemon_token(cfg_dir)

    meta = lookup_touch_otp_metadata(args.alias)
    issuer = args.issuer or meta.get("issuer", "")
    account = args.account or meta.get("account", "")
    tags = meta.get("tags", [])
    expected_digits = int(args.digits or meta.get("digits", 6))
    sensitive = True if args.sensitive else bool(meta.get("sensitive", True))

    try:
        created = _daemon_request(
            cfg,
            token,
            "POST",
            "/api/v1/requests",
            {
                "alias": args.alias,
                "issuer": issuer,
                "account": account,
                "context_url": args.context or "",
                "reason": args.reason or "",
                "sensitive": sensitive,
                "tags": tags,
                "expected_digits": expected_digits,
                "ttl_seconds": args.timeout,
                "push_notify": not args.no_push,
            },
        )
    except RuntimeError as exc:
        _eprint(f"ERROR: {exc}")
        return 2

    rid = created["request_id"]
    if created.get("pushed"):
        _eprint(f"[touch-otp remote] Push sent for '{args.alias}' (req={rid[:8]}). Waiting for phone Face ID + OTP...")
    else:
        _eprint(
            f"[touch-otp remote] Push unavailable ({created.get('push_error') or 'disabled'}). "
            f"Open in phone Safari: {created['approve_url']}"
        )

    def _cancel_active() -> None:
        try:
            _daemon_request(cfg, token, "POST", f"/api/v1/requests/{rid}/cancel", {}, timeout=5.0)
        except Exception:
            pass

    interrupted = False

    def _on_signal(_signum: int, _frame: Any) -> None:
        nonlocal interrupted
        interrupted = True
        _cancel_active()
        raise KeyboardInterrupt

    prev_int = signal.signal(signal.SIGINT, _on_signal)
    prev_term = signal.signal(signal.SIGTERM, _on_signal)
    deadline = time.monotonic() + args.timeout + 5
    try:
        while time.monotonic() < deadline:
            try:
                res = _daemon_request(cfg, token, "GET", f"/api/v1/requests/{rid}/wait?timeout=25", timeout=30)
            except RuntimeError as exc:
                _cancel_active()
                _eprint(f"ERROR: {exc}")
                return 2
            st = res.get("status")
            if st == "APPROVED" and res.get("otp_code"):
                print(res["otp_code"], flush=True)
                return 0
            if st == "DENIED":
                _eprint("ERR_USER_DENIED: user explicitly rejected the remote OTP request on phone.")
                return 4
            if st == "CANCELED":
                _eprint("ERR_CANCELED: remote OTP request was canceled.")
                return 4
            if st in ("EXPIRED", "NOT_FOUND", "CONSUMED"):
                _eprint(f"ERR_EXPIRED: request ended with status {st}.")
                return 3
        _cancel_active()
        _eprint("ERR_EXPIRED: timed out waiting for remote OTP (notification withdrawn).")
        return 3
    except KeyboardInterrupt:
        if not interrupted:
            _cancel_active()
        _eprint("ERR_CANCELED: remote OTP request canceled and withdrawn.")
        return 130
    finally:
        signal.signal(signal.SIGINT, prev_int)
        signal.signal(signal.SIGTERM, prev_term)


def cmd_cancel(args: argparse.Namespace) -> int:
    cfg_dir = ensure_config_dir(args.config_dir)
    cfg = load_config(cfg_dir)
    token = ensure_daemon_token(cfg_dir)
    try:
        res = _daemon_request(cfg, token, "POST", f"/api/v1/requests/{args.request_id}/cancel", {}, timeout=10.0)
    except RuntimeError as exc:
        _eprint(f"ERROR: {exc}")
        return 2
    print(f"cancel request={args.request_id}: {'canceled' if res.get('canceled') else 'not pending'}")
    return 0


def _check_tailscale_serve() -> str:
    try:
        proc = subprocess.run(["tailscale", "serve", "status"], capture_output=True, text=True, timeout=3, check=False)
        out = (proc.stdout or proc.stderr or "").strip()
        return out or "No serve config"
    except Exception as exc:
        return f"error: {exc}"


def cmd_status(args: argparse.Namespace) -> int:
    cfg_dir = ensure_config_dir(args.config_dir)
    cfg = load_config(cfg_dir)
    store = CredentialStore(cfg_dir)
    creds = store.list_all(active_only=True)
    n_url, n_sec = load_notifier_credentials(cfg.notifier_keychain_service)
    dns = detect_tailscale_dns_name()

    daemon_state = "DOWN"
    try:
        with urllib.request.urlopen(f"{cfg.local_api_url}/healthz", timeout=2) as resp:
            if resp.status == 200:
                daemon_state = "UP"
    except Exception:
        pass

    print(f"Config dir     : {cfg_dir}")
    print(f"Tailscale DNS  : {dns or '(not detected)'}")
    print(f"RP ID / Origin : {cfg.rp_id} / {cfg.rp_origin}")
    print(f"Local daemon   : {daemon_state} ({cfg.local_api_url})")
    print(f"Passkeys       : {len(creds)} active")
    print(f"Notifier       : {cfg.notifier_type} ({'CONFIGURED' if n_url else 'NOT CONFIGURED'}, secret={'yes' if n_sec else 'no'})")
    print(f"LaunchAgent    : {'installed' if LAUNCHAGENT_PLIST.exists() else 'not installed'} ({LAUNCHAGENT_LABEL})")
    print("Tailscale serve:")
    for line in _check_tailscale_serve().splitlines():
        print(f"  {line}")
    return 0


def cmd_service(args: argparse.Namespace) -> int:
    uid = os.getuid()
    bin_path = shutil.which("touch-otp") or str(Path.home() / ".local" / "bin" / "touch-otp")
    cfg_dir = ensure_config_dir(args.config_dir)
    cfg = load_config(cfg_dir)

    if args.action == "install":
        plist_data = {
            "Label": LAUNCHAGENT_LABEL,
            "ProgramArguments": [bin_path, "remote", "serve"],
            "RunAtLoad": True,
            "KeepAlive": True,
            "StandardOutPath": str(LOG_PATH),
            "StandardErrorPath": str(LOG_PATH),
            "EnvironmentVariables": {
                "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            },
        }
        LAUNCHAGENT_PLIST.parent.mkdir(parents=True, exist_ok=True)
        with open(LAUNCHAGENT_PLIST, "wb") as fh:
            plistlib.dump(plist_data, fh)
        subprocess.run(["launchctl", "bootout", f"gui/{uid}", str(LAUNCHAGENT_PLIST)], capture_output=True, check=False)
        res = subprocess.run(["launchctl", "bootstrap", f"gui/{uid}", str(LAUNCHAGENT_PLIST)], capture_output=True, text=True, check=False)
        if res.returncode != 0:
            _eprint(f"launchctl bootstrap failed: {res.stderr.strip()}")
            return 1
        print(f"Installed and started LaunchAgent {LAUNCHAGENT_LABEL} -> {cfg.local_api_url}")
        print(f"Logs: {LOG_PATH}")
        return 0

    if args.action == "restart":
        res = subprocess.run(["launchctl", "kickstart", "-k", f"gui/{uid}/{LAUNCHAGENT_LABEL}"], capture_output=True, text=True, check=False)
        if res.returncode != 0:
            _eprint(f"restart failed: {res.stderr.strip()}")
            return 1
        print(f"Restarted {LAUNCHAGENT_LABEL}")
        return 0

    if args.action == "uninstall":
        subprocess.run(["launchctl", "bootout", f"gui/{uid}", str(LAUNCHAGENT_PLIST)], capture_output=True, check=False)
        LAUNCHAGENT_PLIST.unlink(missing_ok=True)
        print(f"Uninstalled {LAUNCHAGENT_LABEL}")
        return 0

    if args.action == "status":
        res = subprocess.run(["launchctl", "print", f"gui/{uid}/{LAUNCHAGENT_LABEL}"], capture_output=True, text=True, check=False)
        if res.returncode != 0:
            print(f"{LAUNCHAGENT_LABEL}: not loaded")
            return 1
        for line in res.stdout.splitlines():
            if any(k in line for k in ("state =", "pid =", "last exit code")):
                print(line.strip())
        return 0
    return 2


def cmd_config_set(args: argparse.Namespace) -> int:
    cfg_dir = ensure_config_dir(args.config_dir)
    cfg = load_config(cfg_dir)
    if args.rp_id:
        cfg.rp_id = args.rp_id.strip()
    if args.rp_origin:
        cfg.rp_origin = args.rp_origin.strip().rstrip("/")
    if args.port:
        cfg.bind_port = int(args.port)
    if args.notifier:
        cfg.notifier_type = args.notifier.strip().lower()
    if args.user:
        cfg.user_display_name = args.user.strip()
    save_config(cfg, cfg_dir)
    print(
        f"Updated config: rp_id={cfg.rp_id}, rp_origin={cfg.rp_origin}, "
        f"bind={cfg.bind_host}:{cfg.bind_port}, notifier={cfg.notifier_type}"
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="touch-otp remote",
        description="Optional Tailscale HTTPS + Push Notifier + WebAuthn Face ID Remote TOTP Relay",
    )
    p.add_argument("--config-dir", type=Path, default=None, help="Override ~/.config/touch-otp/remote")
    sub = p.add_subparsers(dest="command", required=True)

    sp_serve = sub.add_parser("serve", help="Run the local HTTPS relay daemon on 127.0.0.1")
    sp_serve.add_argument("--port", type=int, default=0)
    sp_serve.add_argument("--allow-cross-platform", action="store_true")
    sp_serve.set_defaults(func=cmd_serve)

    sp_not = sub.add_parser("setup-notifier", help="Configure push notifier (bark|dingtalk|ntfy|webhook) in macOS Keychain")
    sp_not.add_argument("--type", choices=["bark", "dingtalk", "ntfy", "webhook"], default="bark")
    sp_not.add_argument("--url", default="")
    sp_not.add_argument("--secret", default="")
    sp_not.add_argument("--no-test", action="store_true")
    sp_not.set_defaults(func=cmd_setup_notifier)

    sp_enroll = sub.add_parser("enroll", help="Register phone Face ID / Touch ID Passkey (interactive TTY only)")
    sp_enroll.add_argument("--name", default="Phone", help="Friendly device label")
    sp_enroll.add_argument("--ttl", type=int, default=180)
    sp_enroll.add_argument("--no-push", action="store_true")
    sp_enroll.add_argument("--no-wait", action="store_true")
    sp_enroll.add_argument("--allow-non-tty-test", action="store_true", help=argparse.SUPPRESS)
    sp_enroll.set_defaults(func=cmd_enroll)

    sp_pk = sub.add_parser("passkeys", help="List or revoke registered Passkeys")
    sp_pk.add_argument("action", choices=["list", "revoke"])
    sp_pk.add_argument("id_prefix", nargs="?", default="")
    sp_pk.add_argument("--all", action="store_true")
    sp_pk.set_defaults(func=cmd_passkeys)

    sp_req = sub.add_parser("request", help="Request a 4–8 digit OTP via Push + Phone Face ID")
    sp_req.add_argument("--alias", required=True)
    sp_req.add_argument("--issuer", default="")
    sp_req.add_argument("--account", default="")
    sp_req.add_argument("--context", default="")
    sp_req.add_argument("--reason", default="")
    sp_req.add_argument("--digits", type=int, default=0)
    sp_req.add_argument("--sensitive", action="store_true")
    sp_req.add_argument("--timeout", type=int, default=180)
    sp_req.add_argument("--no-push", action="store_true")
    sp_req.set_defaults(func=cmd_request)

    sp_cancel = sub.add_parser("cancel", help="Cancel an active pending OTP request and withdraw its push notification")
    sp_cancel.add_argument("request_id", help="Pending request UUID to cancel")
    sp_cancel.set_defaults(func=cmd_cancel)

    sp_status = sub.add_parser("status", help="Show daemon, Tailscale Serve, Passkeys, and Notifier status")
    sp_status.set_defaults(func=cmd_status)

    sp_svc = sub.add_parser("service", help="Manage macOS LaunchAgent (com.touch-otp.remote)")
    sp_svc.add_argument("action", choices=["install", "status", "restart", "uninstall"])
    sp_svc.set_defaults(func=cmd_service)

    sp_cfg = sub.add_parser("config", help="Update rp_id / rp_origin / bind_port / notifier")
    sp_cfg.add_argument("--rp-id", default="")
    sp_cfg.add_argument("--rp-origin", default="")
    sp_cfg.add_argument("--port", type=int, default=0)
    sp_cfg.add_argument("--notifier", choices=["bark", "dingtalk", "ntfy", "webhook", "none"], default="")
    sp_cfg.add_argument("--user", default="")
    sp_cfg.set_defaults(func=cmd_config_set)

    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
