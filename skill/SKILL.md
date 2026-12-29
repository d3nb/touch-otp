---
name: touch-otp
description: Obtain Touch ID gated TOTP (2FA/MFA, 4–8 digit) verification codes on macOS via the local `touch-otp` CLI (backed by Apple Secure Enclave and tag-allowlist policy), with optional locked-Mac fallback via `touch-otp remote` (private Tailscale HTTPS + push notification + phone Safari Face ID WebAuthn). Use whenever a web console, cloud portal, or CLI workflow requests an MFA / OTP code.
---

# touch-otp (Touch ID & Remote Face ID Gated TOTP)

Use the local `touch-otp` CLI (`~/.local/bin/touch-otp`) to retrieve short-lived TOTP codes (4–8 digits) with hardware-enforced approval from the user.

## Strict Security & Disambiguation Rules

1. **Never** run `age --decrypt` directly on `~/.config/touch-otp/vault.json.age`, never inspect raw TOTP seeds, and never ask the user to paste TOTP seeds or recovery codes into chat.
2. **Never** run `touch-otp add`, `touch-otp import`, `touch-otp sync`, `touch-otp policy`, `touch-otp remote setup-notifier`, `touch-otp remote enroll`, or `touch-otp remote passkeys revoke`; those are strictly interactive user-operated terminal commands.
3. **Always pass `--agent`** on `list`, `suggest`, and `get` (enforces the user's `agent_allowed_tags` allowlist in `~/.config/touch-otp/policy.json`, keeping non-allowlisted tags such as `Personal` or `*-Org` invisible and blocked).
4. **Disambiguation Gate (Mandatory)**:
   - Run `touch-otp suggest --agent --context "<current URL, hostname, or service name>" --json` first (reads only the filtered secret-free index; does **not** trigger Touch ID or push notifications).
   - **ONLY** invoke `touch-otp get --agent <alias> --wait --context "<URL>" --reason "<intent>"` directly when `ambiguous` is `false` AND the recommended entry's `issuer`, `account`, and `note` clearly match the target login context.
   - Whenever `ambiguous` is `true` (multiple matching candidates, low confidence, or zero matches) OR the target account identity is uncertain, **STOP before triggering Touch ID / push**: present the candidate options (`alias`, `issuer`, `account`, `note`) to the user and ask them to pick the exact alias, or hand off the MFA prompt to the user if the target account is outside `agent_allowed_tags`.
5. **Fail-Closed on Explicit User Rejection**:
   - Exit code `4` indicates explicit user cancellation (Touch ID `-128` or phone **Deny** button). **STOP immediately** — never retry, never re-push, and never ask the user to paste an OTP into chat.

## Workflow

1. Resolve the candidate alias from the current URL/hostname/service context (no Touch ID):

   ```zsh
   touch-otp suggest --agent --context "https://signin.example.com/login" --json
   ```

   (Or inspect all agent-permitted aliases with `touch-otp list --agent`.)

2. Only after confirming a single unambiguous alias (or receiving the user's explicit selection), briefly inform the user, then run:

   ```zsh
   touch-otp get --agent <alias> --wait --context "https://signin.example.com/login" --reason "Sign in to portal"
   ```

   - When the Mac is unlocked, Touch ID prompts locally and `--wait` avoids expiring codes.
   - When the Mac is locked (`OSStatus -25308`) and `touch-otp remote` is configured, `touch-otp get` automatically pushes a notification to the user's phone for **Safari Face ID (WebAuthn `UV=required`)** + manual OTP entry (4–8 digits) over private Tailscale HTTPS, keeping OTPs out of chat history.
   - `stdout` outputs **only** the OTP digits; enter immediately into the MFA prompt without echoing or logging them.
   - Exit code `4`: explicitly cancelled/denied by user — **STOP immediately**.
   - Exit code `3`: remote request expired — confirm with the user before retrying.
