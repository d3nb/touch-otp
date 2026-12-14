---
name: touch-otp
description: Obtain Touch ID gated 6-digit TOTP (2FA/MFA) verification codes on macOS via the local `touch-otp` CLI (backed by Apple Secure Enclave and tag-allowlist policy). Use whenever a web console, cloud portal, or CLI workflow (such as GitHub, AWS, Aliyun, GitLab, SSH/bastion, or browser handoff) requests a 6-digit MFA / OTP code.
---

# touch-otp (Touch ID Gated TOTP)

Use the local `touch-otp` CLI (`~/.local/bin/touch-otp`) to retrieve short-lived 6-digit OTP codes with hardware-enforced Touch ID approval from the user.

## Strict Security & Disambiguation Rules

1. **Never** run `age --decrypt` directly on `~/.config/touch-otp/vault.json.age`, never inspect raw TOTP seeds, and never ask the user to paste TOTP seeds into chat.
2. **Never** run `touch-otp add`, `touch-otp import`, `touch-otp sync`, or `touch-otp policy` to touch plaintext secrets or widen `agent_allowed_tags`; those are strictly user-operated terminal commands.
3. **Always pass `--agent`** on `list`, `suggest`, and `get` (enforces the user's `agent_allowed_tags` allowlist in `~/.config/touch-otp/policy.json`, keeping non-allowlisted tags such as `Personal` or `*-Org` invisible and blocked).
4. **Disambiguation Gate (Mandatory)**:
   - Run `touch-otp suggest --agent --context "<current URL, hostname, or service name>" --json` first (reads only the filtered secret-free index; does **not** trigger Touch ID).
   - **ONLY** invoke `touch-otp get --agent <alias> --wait` directly when `ambiguous` is `false` AND the recommended entry's `issuer`, `account`, and `note` clearly match the target login context.
   - Whenever `ambiguous` is `true` (multiple matching candidates, low confidence, or zero matches) OR the target account identity is uncertain, **STOP before triggering Touch ID**: present the candidate options (`alias`, `issuer`, `account`, `note`) to the user and ask them to pick the exact alias, or hand off the MFA prompt to the user if the target account is outside `agent_allowed_tags`.

## Workflow

1. Resolve the candidate alias from the current URL/hostname/service context (no Touch ID):

   ```zsh
   touch-otp suggest --agent --context "https://signin.example.com/login" --json
   ```

   (Or inspect all agent-permitted aliases with `touch-otp list --agent`.)

2. Only after confirming a single unambiguous alias (or receiving the user's explicit selection), briefly inform the user that Touch ID will pop up, then run:

   ```zsh
   touch-otp get --agent <alias> --wait
   ```

   - `--wait` automatically waits for the next 30-second window if fewer than 5 seconds remain.
   - `stdout` outputs **only** the 6-digit code; enter it immediately into the MFA prompt.
