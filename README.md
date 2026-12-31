# touch-otp

![TouchOTP](assets/icon.png)

[English](README.md) | [简体中文](README_CN.md)

**Apple Silicon Secure Enclave (Touch ID) gated TOTP CLI for both humans and AI Agents.**

`touch-otp` combines battle-tested open-source building blocks (`age`, `age-plugin-se`, `oathtool`, `fzf`, and a native Swift macOS floating palette) into a single-file local TOTP vault with three core guarantees:

1. **Hardware Touch ID on every code**: TOTP seeds are encrypted at rest with an Apple Silicon Secure Enclave key (`age-plugin-se`). Neither scripts nor AI Agents can silently read seeds in the background—every OTP retrieval requires your finger on Touch ID (or macOS passcode).
2. **One-hotkey search & safe auto-paste**: Press your global hotkey (e.g. `Cmd+Shift+F12`) from any browser or app for a native Spotlight-style palette with **space-separated multi-keyword search** (e.g. `git work`), current-tab URL auto-recommendation, and **optional safe auto-paste** that fills the 6-digit code directly when your cursor is already inside an empty single-line input box (re-verified before and after Touch ID, never pasting into multi-line editors or chat boxes).
3. **One local vault, strict human vs. Agent isolation**: Keep **all** your accounts (`Personal`, `Work`, `Work-Org`, etc.) in one local encrypted vault for instant human access (`otp` terminal fuzzy picker or global hotkey), while AI Agents are restricted by a **default-deny Tag allowlist** (`~/.config/touch-otp/policy.json`) enforced automatically on every non-TTY / `--agent` invocation.

---

## Why not macOS `login.keychain` or plaintext CLI tools?

| Approach | Hardware Touch ID on every read | AI Agent tag isolation | Zero plaintext seed in chat / `ps` | Instant human fuzzy search & hotkey |
| --- | :---: | :---: | :---: | :---: |
| `/usr/bin/security` (`login.keychain`) | No (silent background reads once unlocked) | No | Partial | Manual |
| Plaintext / env-var TOTP scripts | No | No | No | Manual |
| Phone-only authenticator apps | Manual phone unlock + re-type | N/A | Yes | Slow |
| **`touch-otp` (`age-plugin-se`)** | **Yes (Secure Enclave enforced)** | **Yes (default-deny allowlist)** | **Yes (stdin-only, `umask 077`)** | **Yes (native palette + safe auto-paste + `fzf`)** |

---

## Architecture

```mermaid
flowchart LR
    Ente["Authenticator Export<br/>(Ente Auth / otpauth://)"] -->|touch-otp import| Vault["~/.config/touch-otp/vault.json.age<br/>Encrypted via Apple Secure Enclave"]
    Vault -->|secret-free metadata| Index["~/.config/touch-otp/index.json<br/>aliases, domains, tags, notes"]
    Policy["~/.config/touch-otp/policy.json<br/>agent_allowed_tags (default: [])"] --> Gate{"Caller Check"}

    Human["Human (TTY / macOS Shortcut)"] --> Gate
    Agent["AI Agent (non-TTY / --agent)"] --> Gate

    Gate -->|"Human: full vault"| TouchID["Apple Secure Enclave<br/>Touch ID Prompt"]
    Gate -->|"Agent: allowlisted tags only"| Suggest["touch-otp suggest --agent --json<br/>Disambiguation Gate"]
    Suggest -->|"ambiguous=false"| TouchID
    Suggest -->|"ambiguous=true"| AskUser["Ask User to Pick / Handoff"]
    TouchID -->|"oathtool (stdin, no argv)"| Code["6-Digit OTP Code"]
```

---

## Quick Start (macOS / Apple Silicon)

### Option A — Ask Your AI Agent to Install It (Recommended)

Using Antigravity, Claude Code, Codex, or Cursor? Paste this single prompt into your Agent:

```text
Install touch-otp from https://github.com/d3nb/touch-otp into ~/Tools/touch-otp:
1. Clone the repo and run `./install.sh --with-deps --with-skill`.
2. Add `alias otp='touch-otp pick'` to `~/.zshrc` if not already present.
3. Ask me which global hotkey I prefer (e.g. `ctrl+opt+o` or `cmd+shift+f12`), then run `touch-otp hotkey install --key <chosen>` (and offer `touch-otp hotkey setup-auto-paste` if I want auto-paste into empty browser OTP inputs).
4. Run `touch-otp status` to verify dependencies, and guide me to run `touch-otp init` and import my Ente Auth export in my own terminal.
Security boundary: never read my plaintext TOTP export or raw seeds, and never modify `agent_allowed_tags` without my explicit confirmation.
```

> Because `touch-otp init` creates a hardware-bound Secure Enclave key and `import` handles your plaintext export, the Agent handles all tedious installation, dependency setup, Skill registration, and hotkey compilation, while you keep 100% control over your seeds and policy.

### Option B — Manual Installation

#### 1. Install

```bash
git clone https://github.com/d3nb/touch-otp.git
cd touch-otp
./install.sh --with-deps
```

> `./install.sh --with-deps` installs `age`, `age-plugin-se`, `oath-toolkit`, `jq`, and `fzf` via Homebrew and symlinks `~/.local/bin/touch-otp`. Pass `--with-skill` if you also want to install the AI Agent Skill into `~/.agents/skills/touch-otp/SKILL.md`.

#### 2. Initialize Secure Enclave Key & Policy

```bash
touch-otp init
```

This creates `~/.config/touch-otp/` (`0700`), generates a hardware-backed Secure Enclave key (`se.key`, `0600`), and initializes `policy.json` with `{"agent_allowed_tags": []}` (**Agent deny-all by default**).

#### 3. Add or Import Accounts

**Option A — Import from Ente Auth (or any `otpauth://` URI list):**

```bash
# Import your full vault (preserves Ente Auth tags & notes, deletes plaintext export afterwards)
touch-otp import ~/Downloads/ente-auth-codes-plaintext-*.txt --delete-source

# Or merge into an existing vault while keeping custom aliases/notes
touch-otp import ~/Downloads/ente-auth-codes-plaintext-*.txt --merge --delete-source
```

**Option B — Add a single account interactively:**

```bash
touch-otp add work-github
```

---

## Daily Workflows

### 1. Terminal One-Key Fuzzy Picker (`otp`)

Add an alias to `~/.zshrc`:

```zsh
alias otp='touch-otp pick'
```

Run `otp` (or `otp git work`). Both the TUI (`otp`) and the floating GUI palette support **space-separated multi-keyword exact filtering in any order** (e.g. `git work`, `org aws`, `bit 密码库`) across alias, tags, issuer, account, domains, and notes. `touch-otp` detects the active browser URL / current Git remote to rank the best match at the top with a `★` marker, prompts Touch ID once you press Enter, and copies the 6-digit code straight to your clipboard (`pbcopy`).

### 2. Native Global Hotkey & Floating Search Palette (`touch-otp hotkey`)

Trigger a Spotlight/Raycast-style frosted-glass floating search palette from **any** app (including Electron apps like VS Code, Cursor, Antigravity, Chrome, and Terminal) with zero third-party launcher apps and **zero** Accessibility / Input Monitoring permissions required for copy-only mode:

```bash
# Compiles a native Swift Carbon hotkey + floating search palette LaunchAgent
touch-otp hotkey install --key cmd+shift+f12   # or: --key ctrl+opt+o
touch-otp hotkey status

# Change hotkey or toggle auto-paste live (zero recompile, preserves Accessibility permission)
touch-otp hotkey set --key ctrl+opt+o
touch-otp hotkey set --no-auto-paste           # or: --auto-paste
```

When triggered, the floating palette inspects your frontmost browser tab URL (any Chromium / WebKit / Firefox browser via Accessibility when granted, with AppleScript fallback for Chrome / Arc / Safari / Brave / Edge / Chromium), pre-selects the top matching entry, lets you narrow with **space-separated multi-keyword search** (e.g. `git work`), prompts Touch ID, copies the 6-digit OTP to the clipboard, and shows a brief macOS notification with remaining seconds.

- **In-Palette GUI Preferences (`⚙` or `⌘,`)**: Click the gear icon in the bottom-right footer (or press `⌘,`) to record a new global hotkey live, toggle empty-input auto-paste, and check or open macOS Accessibility settings—saved immediately to `~/.config/touch-otp/hotkey.json` without restarting or losing Accessibility permissions.
- **Optional Auto-Paste into Empty Inputs**: Run `touch-otp hotkey setup-auto-paste` to open **System Settings → Privacy & Security → Accessibility** and reveal `~/.config/touch-otp/TouchOTP.app` in Finder, drag `TouchOTP.app` into the Accessibility list, then run `touch-otp hotkey restart`. Once granted, `touch-otp` detects whether your cursor was in an **empty editable text field** (such as a browser OTP input box—never multi-line editors or chat `AXTextArea`), re-verifies focus after Touch ID, and automatically pastes the 6-digit code via `Cmd+V` (while still keeping it in the clipboard). Without Accessibility permission—or when installed with `--no-auto-paste`—it cleanly falls back to copy-only with zero prompts. Note that recompiling `TouchOTP.app` on upgrade requires re-adding or re-toggling it in Accessibility.
- To remove the daemon anytime, run `touch-otp hotkey uninstall`.

> Prefer macOS Shortcuts instead? You can also create a Shortcut with a single **Run Shell Script** (`/bin/zsh`) action calling `"$HOME/.local/bin/touch-otp" gui-pick`.

### 3. AI Agent Integration (Safe Allowlist + Disambiguation)

By default, AI Agents see **zero** accounts. To grant Agent access **only** to specific low-blast-radius tags (for example, your day-to-day `Work` accounts, while keeping `Personal` and `Work-Org` root/admin accounts strictly isolated):

```bash
touch-otp policy set-agent-tags Work
touch-otp list --agent   # Verify exactly what Agents can see
```

Install the companion skill [skill/SKILL.md](skill/SKILL.md) into your Agent's skill directory (`~/.agents/skills/touch-otp/SKILL.md` or your editor's skills path). The Agent will follow a strict two-step protocol:

1. Call `touch-otp suggest --agent --context "<URL or service>" --json` (reads only the filtered secret-free index; **no Touch ID**).
2. If `ambiguous` is `false` and the match is clear, inform you and run `touch-otp get --agent <alias> --wait` (triggers **Touch ID** for your explicit physical approval). If `ambiguous` is `true`, stop and ask you to pick.

---

## Enriching Aliases & Context Matching

Make both `otp` and AI Agent auto-matching razor sharp by giving entries clean aliases, domains, and notes:

```bash
touch-otp meta github-alice \
  --rename work-github \
  --domains "github.com,gist.github.com" \
  --note "Engineering GitHub account" \
  --tags "Work"
```

---

## Command Reference

| Command | Touch ID | Scope | Description |
| --- | :---: | --- | --- |
| `touch-otp status` | No | Local | Check dependencies, permissions, Secure Enclave key, and active policy |
| `touch-otp init [--strict-biometry]` | No | Local | Create `~/.config/touch-otp`, Secure Enclave key, and deny-all policy |
| `touch-otp policy show` | No | Policy | Show current `agent_allowed_tags` allowlist |
| `touch-otp policy set-agent-tags <t1,t2>` | No | Policy | Restrict Agent visibility & access strictly to listed tags |
| `touch-otp policy clear-agent-tags` | No | Policy | Reset to Agent deny-all (`[]`) |
| `touch-otp list [--json] [--tag <t>] [--agent]` | No | Index | List available aliases from secret-free `index.json` |
| `touch-otp suggest [--context <c>] [--auto-context] [--agent] [--json]` | No | Index | Rank candidates and emit `ambiguous` flag |
| `touch-otp pick [query]` | Yes | Full vault | Interactive `fzf` picker + Touch ID + clipboard copy |
| `touch-otp gui-pick` | Yes | Full vault | macOS native dialog picker |
| `touch-otp hotkey [install\|status\|uninstall]` | No | Local | Manage native macOS global hotkey LaunchAgent (`--key cmd+shift+f12`) |
| `touch-otp remote [install\|setup-notifier\|enroll\|service\|request\|cancel\|status]` | Phone Face ID | Optional | Locked-Mac remote OTP relay via Tailscale HTTPS + Push (`bark`/`dingtalk`/`ntfy`/`webhook`, with `delete=1` withdrawal) + Phone Safari WebAuthn (`UV=required`, 4–8 digits, single-flight, zero cloud seeds) |
| `touch-otp get <alias> [-w] [-c] [--meta] [--agent] [--remote]` | Yes | Policy-checked | Decrypt via Touch ID (auto-falls back to `remote` only when locked `-25308` + `CGSSessionScreenIsLocked=True`; fail-closed exit `4` on `-128` cancel) |
| `touch-otp meta <alias> [--rename] [--note] [--domains] [--tags]` | Yes | Vault | Edit alias and recommendation metadata |
| `touch-otp add <alias>` | Yes | Vault | Interactively add/update a Base32 seed or `otpauth://` URI |
| `touch-otp remove <alias>` | Yes | Vault | Delete an entry |
| `touch-otp import <file\|-> [--tag] [--exclude-tag] [--merge] [--dry-run] [--delete-source]` | If `--merge` | Vault | Import `otpauth://` URIs (with native Ente Auth metadata support) |
| `touch-otp reindex` | Yes | Vault | Rebuild `index.json` from `vault.json.age` |

---

## Security Model

- **Hardware-enforced decryption**: `se.key` is bound to Apple Silicon Secure Enclave (`age-plugin-se`). Copying `vault.json.age` or `se.key` to another machine cannot decrypt the vault.
- **No plaintext secrets on disk or in `argv`**: `umask 077`, `0700` config dir, `0600` vault/key/policy files. TOTP seeds are piped via stdin/file-descriptor to `oathtool` and never passed on the command line (invisible to `ps`).
- **Non-TTY policy enforcement**: Whenever stdin is not a TTY (e.g., AI Agent tool execution or background scripts) or `TOUCH_OTP_AGENT_MODE=1` is set, Agent allowlist policy is enforced automatically and `--human` overrides are rejected.
- **No silent secret exfiltration**: `index.json` contains only non-sensitive routing metadata (`issuer`, `account`, `domains`, `tags`, `note`) so `list` and `suggest` work instantaneously without unlocking the vault.

---

## Running Tests

The automated test suite uses an isolated temporary `TOUCH_OTP_DIR` with an ephemeral `age-keygen` keypair (never touches `~/.config/touch-otp`):

```bash
./tests/test_touch_otp.sh
```

---

## License

[MIT](LICENSE)
