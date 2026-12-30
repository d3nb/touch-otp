"""Configuration, macOS Keychain secret storage, and read-only touch-otp metadata lookup."""

from __future__ import annotations

import getpass
import json
import os
import secrets
import subprocess
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

DEFAULT_KEYCHAIN_SERVICE = "com.touch-otp.remote.notifier"


def default_touch_otp_dir() -> Path:
    return Path(os.environ.get("TOUCH_OTP_DIR") or (Path.home() / ".config" / "touch-otp")).expanduser()


def default_remote_dir() -> Path:
    override = os.environ.get("TOUCH_OTP_REMOTE_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return default_touch_otp_dir() / "remote"


@dataclass
class RemoteConfig:
    rp_id: str = "localhost"
    rp_origin: str = "https://localhost"
    rp_name: str = "touch-otp Remote"
    bind_host: str = "127.0.0.1"
    bind_port: int = 18443
    default_ttl_seconds: int = 180
    notifier_type: str = "dingtalk"  # dingtalk | ntfy | webhook | none
    notifier_keychain_service: str = DEFAULT_KEYCHAIN_SERVICE
    user_display_name: str = ""

    def __post_init__(self) -> None:
        if not self.user_display_name:
            try:
                self.user_display_name = getpass.getuser() or "user"
            except Exception:
                self.user_display_name = "user"

    @property
    def base_url(self) -> str:
        return self.rp_origin.rstrip("/")

    @property
    def local_api_url(self) -> str:
        return f"http://{self.bind_host}:{self.bind_port}"


def ensure_config_dir(config_dir: Path | None = None) -> Path:
    d = Path(config_dir or default_remote_dir()).expanduser()
    d.mkdir(parents=True, exist_ok=True)
    os.chmod(d, 0o700)
    return d


def _atomic_write_private(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.replace(tmp, path)
        os.chmod(path, 0o600)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def detect_tailscale_dns_name() -> str | None:
    try:
        proc = subprocess.run(
            ["tailscale", "status", "--json"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        if proc.returncode != 0:
            return None
        data = json.loads(proc.stdout)
        dns = str(data.get("Self", {}).get("DNSName") or "").strip().rstrip(".")
        return dns or None
    except Exception:
        return None


def load_config(config_dir: Path | None = None) -> RemoteConfig:
    d = ensure_config_dir(config_dir)
    cfg_path = d / "config.json"
    if cfg_path.exists():
        raw = json.loads(cfg_path.read_text(encoding="utf-8"))
        return RemoteConfig(
            rp_id=str(raw.get("rp_id") or "localhost"),
            rp_origin=str(raw.get("rp_origin") or "https://localhost"),
            rp_name=str(raw.get("rp_name") or "touch-otp Remote"),
            bind_host=str(raw.get("bind_host") or "127.0.0.1"),
            bind_port=int(raw.get("bind_port") or 18443),
            default_ttl_seconds=int(raw.get("default_ttl_seconds") or 180),
            notifier_type=str(raw.get("notifier_type") or "dingtalk"),
            notifier_keychain_service=str(raw.get("notifier_keychain_service") or DEFAULT_KEYCHAIN_SERVICE),
            user_display_name=str(raw.get("user_display_name") or ""),
        )

    dns = detect_tailscale_dns_name() or "localhost"
    cfg = RemoteConfig(
        rp_id=dns,
        rp_origin=f"https://{dns}",
    )
    save_config(cfg, d)
    return cfg


def save_config(cfg: RemoteConfig, config_dir: Path | None = None) -> Path:
    d = ensure_config_dir(config_dir)
    cfg_path = d / "config.json"
    _atomic_write_private(cfg_path, json.dumps(asdict(cfg), indent=2, ensure_ascii=False) + "\n")
    return cfg_path


def ensure_daemon_token(config_dir: Path | None = None) -> str:
    d = ensure_config_dir(config_dir)
    tok_path = d / "daemon.token"
    if tok_path.exists():
        tok = tok_path.read_text(encoding="utf-8").strip()
        if len(tok) >= 32:
            return tok
    tok = secrets.token_hex(32)
    _atomic_write_private(tok_path, tok + "\n")
    return tok


def _keychain_get(service: str, account: str) -> str | None:
    proc = subprocess.run(
        ["/usr/bin/security", "find-generic-password", "-s", service, "-a", account, "-w"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    val = proc.stdout.strip()
    return val or None


def _keychain_set(service: str, account: str, secret_value: str) -> None:
    proc = subprocess.run(
        [
            "/usr/bin/security",
            "add-generic-password",
            "-U",
            "-s",
            service,
            "-a",
            account,
            "-w",
            secret_value,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"Failed to store Keychain item {service}/{account}: {proc.stderr.strip()}")


def _keychain_delete(service: str, account: str) -> None:
    subprocess.run(
        ["/usr/bin/security", "delete-generic-password", "-s", service, "-a", account],
        capture_output=True,
        text=True,
        check=False,
    )


def save_notifier_credentials(
    notifier_type: str,
    url: str,
    secret: str = "",
    service: str = DEFAULT_KEYCHAIN_SERVICE,
) -> None:
    ntype = notifier_type.strip().lower()
    clean_url = url.strip().rstrip("/")
    clean_sec = secret.strip()
    if ntype not in ("bark", "dingtalk", "ntfy", "webhook"):
        raise ValueError(f"Unsupported notifier type: {ntype}")
    if not clean_url.startswith("https://"):
        raise ValueError("Notifier URL must use https://")
    if ntype == "bark":
        from urllib.parse import urlsplit

        parsed = urlsplit(clean_url)
        if not parsed.netloc or not parsed.path.strip("/"):
            raise ValueError("Bark URL must include device key (e.g. https://api.day.app/<device_key>)")
    if ntype == "dingtalk":
        if not clean_url.startswith("https://oapi.dingtalk.com/robot/send"):
            raise ValueError("DingTalk Webhook URL must start with https://oapi.dingtalk.com/robot/send")
        if not clean_sec:
            raise ValueError("DingTalk Webhook requires a signing secret (SEC...)")
    _keychain_set(service, "notifier_url", clean_url)
    if clean_sec:
        _keychain_set(service, "notifier_secret", clean_sec)
    else:
        _keychain_delete(service, "notifier_secret")


def load_notifier_credentials(service: str = DEFAULT_KEYCHAIN_SERVICE) -> tuple[str | None, str | None]:
    env_url = os.environ.get("TOUCH_OTP_REMOTE_NOTIFIER_URL", "").strip()
    env_sec = os.environ.get("TOUCH_OTP_REMOTE_NOTIFIER_SECRET", "").strip()
    if env_url:
        return env_url, env_sec or None
    return _keychain_get(service, "notifier_url"), _keychain_get(service, "notifier_secret")


def lookup_touch_otp_metadata(
    alias: str,
    touch_otp_dir: Path | None = None,
) -> dict[str, Any]:
    """Read-only lookup of secret-free touch-otp index.json and policy.json.

    Never touches vault.json.age or se.key.
    """
    base = Path(touch_otp_dir or default_touch_otp_dir()).expanduser()
    index_path = base / "index.json"
    policy_path = base / "policy.json"

    allowed_tags: set[str] = set()
    if policy_path.exists():
        try:
            pol = json.loads(policy_path.read_text(encoding="utf-8"))
            allowed_tags = {str(t).strip().lower() for t in (pol.get("agent_allowed_tags") or []) if str(t).strip()}
        except Exception:
            allowed_tags = set()

    if not index_path.exists():
        return {"found": False, "sensitive": True, "tags": []}

    try:
        idx = json.loads(index_path.read_text(encoding="utf-8"))
    except Exception:
        return {"found": False, "sensitive": True, "tags": []}

    entry = idx.get(alias)
    if not isinstance(entry, dict):
        return {"found": False, "sensitive": True, "tags": []}

    tags = [str(t).strip() for t in (entry.get("tags") or []) if str(t).strip()]
    tags_lower = {t.lower() for t in tags}
    in_allowlist = bool(tags_lower & allowed_tags) if allowed_tags else False
    return {
        "found": True,
        "alias": alias,
        "issuer": str(entry.get("issuer") or ""),
        "account": str(entry.get("account") or ""),
        "note": str(entry.get("note") or ""),
        "domains": list(entry.get("domains") or []),
        "tags": tags,
        "digits": int(entry.get("digits") or 6),
        "period": int(entry.get("period") or 30),
        "sensitive": not in_allowlist,
    }
