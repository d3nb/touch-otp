#!/usr/bin/env bash
# Comprehensive unit, security, and integration test suite for touch-otp.
# Uses an isolated temporary TOUCH_OTP_DIR with an ephemeral age-keygen keypair
# so it never touches ~/.config/touch-otp and runs headlessly without Touch ID.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="${REPO_DIR}/bin/touch-otp"

for cmd in age age-keygen oathtool jq python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    printf 'FAIL: missing required dependency: %s\n' "$cmd" >&2
    exit 1
  fi
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/touch-otp-test.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

export TOUCH_OTP_DIR="${TMP_DIR}/cfg"
mkdir -p "$TOUCH_OTP_DIR"
chmod 700 "$TOUCH_OTP_DIR"
age-keygen -o "${TOUCH_OTP_DIR}/se.key" >/dev/null 2>&1
chmod 600 "${TOUCH_OTP_DIR}/se.key"

PASS=0
FAIL=0

section() {
  printf '\n[%s]\n' "$1"
}

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf '  [PASS] %s\n' "$desc"
    PASS=$((PASS + 1))
  else
    printf '  [FAIL] %s (expected=%q actual=%q)\n' "$desc" "$expected" "$actual" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf '  [PASS] %s\n' "$desc"
    PASS=$((PASS + 1))
  else
    printf '  [FAIL] %s (expected substring %q in %q)\n' "$desc" "$needle" "$haystack" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf '  [PASS] %s\n' "$desc"
    PASS=$((PASS + 1))
  else
    printf '  [FAIL] %s (unexpected substring %q found)\n' "$desc" "$needle" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_fails() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    printf '  [FAIL] %s (expected non-zero exit, got 0)\n' "$desc" >&2
    FAIL=$((FAIL + 1))
  else
    printf '  [PASS] %s\n' "$desc"
    PASS=$((PASS + 1))
  fi
}

run_in_pty() {
  local extra_agent_mode="${TOUCH_OTP_TEST_PTY_AGENT_MODE:-}"
  python3 - "$CLI" "$extra_agent_mode" "$@" <<'PY'
import os, pty, subprocess, sys

cli = sys.argv[1]
agent_mode = sys.argv[2]
args = sys.argv[3:]
master, slave = pty.openpty()
env = {k: v for k, v in os.environ.items() if k != "TOUCH_OTP_AGENT_MODE"}
if agent_mode:
    env["TOUCH_OTP_AGENT_MODE"] = agent_mode
proc = subprocess.Popen(
    [cli] + args,
    stdin=slave,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    close_fds=True,
    env=env,
)
os.close(slave)
out, _err = proc.communicate()
os.close(master)
sys.stdout.buffer.write(out)
sys.exit(proc.returncode)
PY
}

printf 'Running touch-otp test suite (TOUCH_OTP_DIR=%s)\n' "$TOUCH_OTP_DIR"

# ---------------------------------------------------------------------------
section "1. CLI basics, version, help, status & permissions"
# ---------------------------------------------------------------------------
assert_eq "version output" "touch-otp 0.4.0" "$("$CLI" --version)"
assert_contains "help lists hotkey command" "hotkey [action]" "$("$CLI" --help)"
assert_contains "help lists remote command" "remote [action]" "$("$CLI" --help)"
assert_fails "unknown command exits non-zero" "$CLI" nonexistent-subcmd
assert_contains "status reports config dir" "$TOUCH_OTP_DIR" "$("$CLI" status)"

# ---------------------------------------------------------------------------
section "2. Import (dry-run, tag filters, trashed skipping, delete-source)"
# ---------------------------------------------------------------------------
EXPORT_FILE="${TMP_DIR}/ente-export.txt"
cat > "$EXPORT_FILE" <<'EOF'
otpauth://totp/GitHub:alice-work?secret=JBSWY3DPEHPK3PXP&issuer=GitHub&codeDisplay=%7B%22tags%22%3A%5B%22Work%22%5D%2C%22note%22%3A%22See+https%3A%2F%2Fdocs.example.com+for+GitHub%22%7D
otpauth://totp/AWS:work-prod-root?secret=JBSWY3DPEHPK3PXQ&issuer=AWS&codeDisplay=%7B%22tags%22%3A%5B%22Work-Org%22%5D%2C%22note%22%3A%22Shared+production+root%22%7D
otpauth://totp/Bitwarden:alice%40gmail.com?secret=JBSWY3DPEHPK3PXR&issuer=Bitwarden&codeDisplay=%7B%22tags%22%3A%5B%22Personal%22%5D%2C%22note%22%3A%22%E4%B8%AA%E4%BA%BA%E5%AF%86%E7%A0%81%E5%BA%93%22%7D
otpauth://totp/Trashed:old?secret=JBSWY3DPEHPK3PXS&issuer=Trashed&codeDisplay=%7B%22trashed%22%3Atrue%2C%22tags%22%3A%5B%22Work%22%5D%7D
EOF

dry_out="$("$CLI" import "$EXPORT_FILE" --tag Work --dry-run 2>/dev/null)"
assert_eq "import --tag Work --dry-run previews 1 entry" "1" "$(printf '%s' "$dry_out" | jq 'length')"
assert_eq "dry-run does not create vault.json.age" "missing" "$([[ -e "${TOUCH_OTP_DIR}/vault.json.age" ]] && echo exists || echo missing)"
assert_fails "import refuses empty filter result without --allow-empty" "$CLI" import "$EXPORT_FILE" --tag NonExistent

"$CLI" import "$EXPORT_FILE" --delete-source >/dev/null 2>&1
assert_eq "source plaintext deleted after --delete-source" "missing" "$([[ -e "$EXPORT_FILE" ]] && echo exists || echo missing)"
assert_eq "3 active entries imported (trashed skipped)" "3" "$(jq 'length' "${TOUCH_OTP_DIR}/index.json")"

if [[ "$(uname -s)" == "Darwin" ]]; then
  assert_eq "vault.json.age has 600 perms" "600" "$(stat -f '%Lp' "${TOUCH_OTP_DIR}/vault.json.age")"
  assert_eq "index.json has 600 perms" "600" "$(stat -f '%Lp' "${TOUCH_OTP_DIR}/index.json")"
fi

# ---------------------------------------------------------------------------
section "3. Zero-secret leak invariants"
# ---------------------------------------------------------------------------
index_raw="$(cat "${TOUCH_OTP_DIR}/index.json")"
assert_not_contains "index.json never contains Base32 seed JBSWY3DPEHPK3PXP" "JBSWY3DPEHPK3PXP" "$index_raw"
assert_not_contains "index.json never contains Base32 seed JBSWY3DPEHPK3PXR" "JBSWY3DPEHPK3PXR" "$index_raw"
assert_eq "index.json has zero secret keys" "0" "$(jq '[.[] | select(has("secret"))] | length' "${TOUCH_OTP_DIR}/index.json")"

# ---------------------------------------------------------------------------
section "4. Default deny-all & non-TTY policy enforcement"
# ---------------------------------------------------------------------------
assert_eq "default policy hides all entries from --agent" "0" "$("$CLI" list --agent --json | jq 'length')"
assert_eq "non-TTY list auto-enforces deny-all" "0" "$("$CLI" list --json < /dev/null | jq 'length')"
assert_fails "default deny-all blocks get --agent" "$CLI" get --agent work-github-alice-work
assert_fails "non-TTY refuses list --human bypass" bash -c '"$1" list --human < /dev/null' _ "$CLI"
assert_fails "non-TTY refuses suggest --human bypass" bash -c '"$1" suggest --human --context github < /dev/null' _ "$CLI"
assert_fails "non-TTY refuses get --human bypass" bash -c '"$1" get --human personal-bitwarden-alice < /dev/null' _ "$CLI"

# ---------------------------------------------------------------------------
section "5. Human PTY full-vault access & TOUCH_OTP_AGENT_MODE override"
# ---------------------------------------------------------------------------
pty_list="$(run_in_pty list --json | tr -d '\r')"
assert_eq "human PTY sees all 3 entries" "3" "$(printf '%s' "$pty_list" | jq 'length')"
pty_personal_code="$(run_in_pty get personal-bitwarden-alice | tr -d '\r\n')"
assert_eq "human PTY generates valid 6-digit Personal code" "6" "${#pty_personal_code}"
ref_personal_code="$(printf 'JBSWY3DPEHPK3PXR\n' | oathtool --totp --base32 -)"
assert_eq "generated Personal code matches RFC 6238 oathtool" "$ref_personal_code" "$pty_personal_code"

pty_forced_agent="$(TOUCH_OTP_TEST_PTY_AGENT_MODE=1 run_in_pty list --json | tr -d '\r')"
assert_eq "TOUCH_OTP_AGENT_MODE=1 enforces deny-all even in PTY" "0" "$(printf '%s' "$pty_forced_agent" | jq 'length')"

# ---------------------------------------------------------------------------
section "6. Allowlist policy (case-insensitive & multi-tag) + get options"
# ---------------------------------------------------------------------------
"$CLI" policy set-agent-tags work >/dev/null 2>&1
assert_eq "case-insensitive Work allowlist exposes 1 entry" "1" "$("$CLI" list --agent --json | jq 'length')"
assert_eq "Work allowlist exposes work-github-alice-work" "work-github-alice-work" "$("$CLI" list --agent --json | jq -r 'keys[0]')"

work_meta="$("$CLI" get --agent work-github-alice-work --meta)"
assert_eq "get --meta returns 6-digit code" "6" "$(printf '%s' "$work_meta" | jq -r '.code | length')"
assert_eq "get --meta has period 30" "30" "$(printf '%s' "$work_meta" | jq -r '.period')"
assert_not_contains "get --meta never leaks secret" "JBSWY3DPEHPK3PXP" "$work_meta"
assert_fails "Agent blocked from Work-Org root entry" "$CLI" get --agent work-org-aws-work-prod-root
assert_fails "Agent blocked from Personal entry" "$CLI" get --agent personal-bitwarden-alice

MOCK_BIN="${TMP_DIR}/mockbin"
mkdir -p "$MOCK_BIN"
cat > "${MOCK_BIN}/pbcopy" <<'MOCK'
#!/usr/bin/env bash
cat > "${TOUCH_OTP_TEST_CLIP:?}"
MOCK
chmod 755 "${MOCK_BIN}/pbcopy"

quiet_out="$(TOUCH_OTP_TEST_CLIP="${TMP_DIR}/clip-get.txt" PATH="${MOCK_BIN}:${PATH}" "$CLI" get --agent work-github-alice-work --copy --quiet)"
assert_eq "get --copy --quiet suppresses stdout" "" "$quiet_out"
assert_eq "get --copy writes 6-digit code to pbcopy" "6" "$(tr -d '\r\n' < "${TMP_DIR}/clip-get.txt" | wc -c | tr -d ' ')"

# ---------------------------------------------------------------------------
section "7. Metadata updates, suggest disambiguation & stopword resistance"
# ---------------------------------------------------------------------------
"$CLI" meta work-github-alice-work --rename work-github --domains "github.com,gist.github.com" --note "Engineering GitHub (https://docs.example.com)" >/dev/null 2>&1
assert_fails "meta --rename refuses overwriting existing alias" "$CLI" meta work-github --rename personal-bitwarden-alice

suggest_hit="$("$CLI" suggest --agent --context "https://gist.github.com/login" --json)"
assert_eq "suggest uniquely matches subdomain to work-github" "work-github" "$(printf '%s' "$suggest_hit" | jq -r '.recommended')"
assert_eq "suggest sets ambiguous=false on unique hit" "false" "$(printf '%s' "$suggest_hit" | jq -r '.ambiguous')"

suggest_stopword="$("$CLI" suggest --agent --context "https://login.unknown-portal.net" --json)"
assert_eq "suggest ignores URL stopwords like https/login" "true" "$(printf '%s' "$suggest_stopword" | jq -r '.ambiguous')"
assert_eq "suggest returns null recommended on stopword-only context" "null" "$(printf '%s' "$suggest_stopword" | jq -r '.recommended')"

suggest_personal="$("$CLI" suggest --agent --context "https://vault.bitwarden.com" --json)"
assert_eq "suggest does not leak Personal entry to Agent" "true" "$(printf '%s' "$suggest_personal" | jq -r '.ambiguous')"
assert_eq "suggest returns null for out-of-policy context" "null" "$(printf '%s' "$suggest_personal" | jq -r '.recommended')"

# ---------------------------------------------------------------------------
section "8. Merge secret-deduplication & tie ambiguity"
# ---------------------------------------------------------------------------
REEXPORT_FILE="${TMP_DIR}/ente-reexport.txt"
cat > "$REEXPORT_FILE" <<'EOF'
otpauth://totp/GitHub:alice-work?secret=JBSWY3DPEHPK3PXP&issuer=GitHub&codeDisplay=%7B%22tags%22%3A%5B%22Work%22%5D%2C%22note%22%3A%22Original+note%22%7D
otpauth://totp/GitHub:alice-second?secret=JBSWY3DPEHPK3PXU&issuer=GitHub&codeDisplay=%7B%22tags%22%3A%5B%22Work%22%5D%2C%22note%22%3A%22Second+GitHub+account%22%7D
otpauth://totp/Cloudflare:alice%40example.com?secret=JBSWY3DPEHPK3PXT&issuer=Cloudflare&codeDisplay=%7B%22tags%22%3A%5B%22Personal%22%5D%7D
EOF
"$CLI" import "$REEXPORT_FILE" --merge --delete-source >/dev/null 2>&1
assert_eq "merge deduplicates renamed secret (total 5, not 6)" "5" "$(jq 'length' "${TOUCH_OTP_DIR}/index.json")"
assert_eq "merge preserves renamed alias work-github" "true" "$(jq 'has("work-github") and (has("work-github-alice-work") | not)' "${TOUCH_OTP_DIR}/index.json")"
assert_eq "merge preserves custom note on renamed alias" "Engineering GitHub (https://docs.example.com)" "$(jq -r '.["work-github"].note' "${TOUCH_OTP_DIR}/index.json")"

"$CLI" meta work-github-alice-second --domains "github.com" >/dev/null 2>&1
suggest_tie="$("$CLI" suggest --agent --context "https://github.com/login" --json)"
assert_eq "suggest flags ambiguous=true when 2 Work entries share github.com" "true" "$(printf '%s' "$suggest_tie" | jq -r '.ambiguous')"

# Ente Auth codeDisplay.pinned + CJK-punctuation-wrapped URL in note + --merge domain union
cat > "${TMP_DIR}/ente-meta-update.txt" <<'EOF'
otpauth://totp/GitHub:alice-work?secret=JBSWY3DPEHPK3PXP&issuer=GitHub&codeDisplay=%7B%22tags%22%3A%5B%22Work%22%5D%2C%22pinned%22%3Atrue%2C%22note%22%3A%22%E5%A0%A1%E5%9E%92%E6%9C%BA%EF%BC%88https%3A%2F%2Fops.example.internal%3A8443%2Fmfa%EF%BC%89%EF%BC%8C%E6%B5%8B%E8%AF%95%22%7D
EOF
"$CLI" import "${TMP_DIR}/ente-meta-update.txt" --merge >/dev/null 2>&1
assert_eq "merge parses codeDisplay.pinned=true" "true" "$(jq -r '.["work-github"].pinned' "${TOUCH_OTP_DIR}/index.json")"
assert_eq "merge preserves existing custom local note" "Engineering GitHub (https://docs.example.com)" "$(jq -r '.["work-github"].note' "${TOUCH_OTP_DIR}/index.json")"
assert_eq "merge unions CJK-bracketed URL host from Ente note into domains" "ops.example.internal" "$(jq -r '.["work-github"].domains | map(select(. == "ops.example.internal")) | .[0] // ""' "${TOUCH_OTP_DIR}/index.json")"
assert_eq "merge keeps original github.com domain alongside merged domain" "github.com" "$(jq -r '.["work-github"].domains | map(select(. == "github.com")) | .[0] // ""' "${TOUCH_OTP_DIR}/index.json")"
suggest_merged="$("$CLI" suggest --agent --context "https://ops.example.internal/core/auth/login/mfa/?_=middleware" --json)"
assert_eq "suggest uniquely matches newly merged note URL domain" "work-github" "$(printf '%s' "$suggest_merged" | jq -r '.recommended')"
assert_eq "suggest marks unique merged URL match non-ambiguous" "false" "$(printf '%s' "$suggest_merged" | jq -r '.ambiguous')"

# ---------------------------------------------------------------------------
section "9. remove & reindex"
# ---------------------------------------------------------------------------
"$CLI" remove work-github-alice-second >/dev/null 2>&1
assert_eq "remove deletes entry from index (total 4)" "4" "$(jq 'length' "${TOUCH_OTP_DIR}/index.json")"
rm -f "${TOUCH_OTP_DIR}/index.json"
"$CLI" reindex >/dev/null 2>&1
assert_eq "reindex rebuilds index.json from encrypted vault" "4" "$(jq 'length' "${TOUCH_OTP_DIR}/index.json")"

# ---------------------------------------------------------------------------
section "10. TUI (fzf --exact) multi-keyword search pipeline regression"
# ---------------------------------------------------------------------------
if command -v fzf >/dev/null 2>&1; then
  "$CLI" meta work-org-aws-work-prod-root --tags "Work-Org,Prod" >/dev/null 2>&1
  fzf_rows="$(python3 - "${TOUCH_OTP_DIR}/index.json" <<'PY'
import json, sys
idx = json.load(open(sys.argv[1]))
for alias, m in sorted(idx.items()):
    tags = m.get("tags") or []
    tag_s = f"[{tags[0]}]" if tags else ""
    extra_tags = " ".join(f"[{t}]" for t in tags[1:]) if len(tags) > 1 else ""
    parts = [p for p in [extra_tags, m.get("note",""), m.get("account",""), " ".join(m.get("domains") or [])] if p]
    display = f"  {alias:26} {tag_s:11} {m.get('issuer',''):18} {' · '.join(parts)}"
    print(f"{alias}\t{display}")
PY
)"
  org_hits="$(printf '%s\n' "$fzf_rows" | fzf --ansi --exact --tiebreak=begin,length,index --delimiter=$'\t' --with-nth=2 --filter="org" | cut -f1)"
  assert_eq "fzf --exact 'org' matches only Work-Org entry" "work-org-aws-work-prod-root" "$org_hits"
  rev_hits="$(printf '%s\n' "$fzf_rows" | fzf --ansi --exact --tiebreak=begin,length,index --delimiter=$'\t' --with-nth=2 --filter="git work" | cut -f1)"
  assert_eq "fzf --exact reversed multi-keyword 'git work' matches work-github" "work-github" "$rev_hits"
  fwd_hits="$(printf '%s\n' "$fzf_rows" | fzf --ansi --exact --tiebreak=begin,length,index --delimiter=$'\t' --with-nth=2 --filter="work git" | cut -f1)"
  assert_eq "fzf --exact forward multi-keyword 'work git' matches work-github" "work-github" "$fwd_hits"
  tag2_hits="$(printf '%s\n' "$fzf_rows" | fzf --ansi --exact --tiebreak=begin,length,index --delimiter=$'\t' --with-nth=2 --filter="prod aws" | cut -f1)"
  assert_eq "fzf --exact secondary tag + issuer 'prod aws' matches Work-Org AWS" "work-org-aws-work-prod-root" "$tag2_hits"
  dom_hits="$(printf '%s\n' "$fzf_rows" | fzf --ansi --exact --tiebreak=begin,length,index --delimiter=$'\t' --with-nth=2 --filter="github.com work" | cut -f1)"
  assert_eq "fzf --exact domain + tag 'github.com work' matches work-github" "work-github" "$dom_hits"
  zero_hits="$(printf '%s\n' "$fzf_rows" | fzf --ansi --exact --tiebreak=begin,length,index --delimiter=$'\t' --with-nth=2 --filter="git aws" | cut -f1 || true)"
  assert_eq "fzf --exact mutually exclusive 'git aws' returns 0 hits" "" "$zero_hits"
  cjk_hits="$(printf '%s\n' "$fzf_rows" | fzf --ansi --exact --tiebreak=begin,length,index --delimiter=$'\t' --with-nth=2 --filter="bit 密码库" | cut -f1)"
  assert_eq "fzf --exact multi-keyword + CJK note 'bit 密码库' matches Personal entry" "personal-bitwarden-alice" "$cjk_hits"
fi

# ---------------------------------------------------------------------------
section "11. GUI picker AppleScript fallback (including non-recommended leading spaces)"
# ---------------------------------------------------------------------------
cat > "${MOCK_BIN}/osascript" <<'MOCK'
#!/usr/bin/env bash
script="${2:-}"
if [[ "$script" == *"choose from list"* ]]; then
  python3 - "$script" <<'PY'
import re, sys
s = sys.argv[1]
m = re.search(r'set itemList to \{"((?:\\.|[^"\\])*)"', s)
if m:
    print(m.group(1).replace('\\"', '"').replace('\\\\', '\\'))
PY
fi
MOCK
chmod 755 "${MOCK_BIN}/osascript"
TOUCH_OTP_FORCE_APPLESCRIPT=1 TOUCH_OTP_TEST_CLIP="${TMP_DIR}/clip-gui.txt" PATH="${MOCK_BIN}:${PATH}" "$CLI" gui-pick >/dev/null 2>&1
assert_eq "gui-pick AppleScript fallback copies valid 6-digit OTP" "6" "$(tr -d '\r\n' < "${TMP_DIR}/clip-gui.txt" | wc -c | tr -d ' ')"

# ---------------------------------------------------------------------------
section "12. Optional bws sync token-isolation guard"
# ---------------------------------------------------------------------------
assert_fails "sync refuses reusing daily BWS_ACCESS_TOKEN" env BWS_ACCESS_TOKEN="daily-token-123" TOUCH_OTP_ARCHIVE_BWS_TOKEN="daily-token-123" "$CLI" sync --dry-run

# ---------------------------------------------------------------------------
section "13. Swift native global hotkey, auto-paste & search palette unit tests"
# ---------------------------------------------------------------------------
if [[ "$(uname -s)" == "Darwin" ]] && command -v swiftc >/dev/null 2>&1; then
  HOTKEY_TEST_BIN="${TMP_DIR}/touch-otp-hotkey"
  swiftc -O -framework AppKit -framework ApplicationServices -framework Carbon "${REPO_DIR}/hotkey/touch-otp-hotkey.swift" -o "$HOTKEY_TEST_BIN"
  assert_eq "hotkey --check validates cmd+shift+f12" "OK cmd+shift+f12 keyCode=111 modifiers=768" "$("$HOTKEY_TEST_BIN" --key cmd+shift+f12 --check)"
  assert_fails "hotkey --check rejects invalid combo" "$HOTKEY_TEST_BIN" --key invalidkey --check
  ax_state="$("$HOTKEY_TEST_BIN" --check-accessibility)"
  assert_eq "hotkey --check-accessibility outputs GRANTED or NOT_GRANTED" "1" "$([[ "$ax_state" == "GRANTED" || "$ax_state" == "NOT_GRANTED" ]] && echo 1 || echo 0)"
  swift_res="$("$HOTKEY_TEST_BIN" --self-test)"
  assert_contains "Swift --self-test passes all 39 parser/ranking/search/auto-paste/formatter assertions" "SWIFT_SELF_TEST_OK" "$swift_res"
  assert_eq "macOS AppIcon.icns asset is present" "1" "$([[ -f "${REPO_DIR}/assets/AppIcon.icns" ]] && echo 1 || echo 0)"
  assert_eq "README icon.png asset is present" "1" "$([[ -f "${REPO_DIR}/assets/icon.png" ]] && echo 1 || echo 0)"
fi

# Isolated hotkey.json config & hotkey set tests (isolated HOME + mocked launchctl so live LaunchAgent is never touched)
mkdir -p "${TMP_DIR}/fake-home"
cat > "${MOCK_BIN}/launchctl" <<'MOCK'
#!/usr/bin/env bash
exit 1
MOCK
chmod 755 "${MOCK_BIN}/launchctl"
HOME="${TMP_DIR}/fake-home" PATH="${MOCK_BIN}:${PATH}" "$CLI" hotkey set --key "ctrl+opt+k" --no-auto-paste >/dev/null 2>&1
assert_eq "hotkey set writes hotkey.json with 600 perms" "600" "$(stat -f '%Lp' "${TOUCH_OTP_DIR}/hotkey.json" 2>/dev/null || stat -c '%a' "${TOUCH_OTP_DIR}/hotkey.json")"
assert_eq "hotkey set persists chosen key in hotkey.json" "ctrl+opt+k" "$(jq -r '.key' "${TOUCH_OTP_DIR}/hotkey.json")"
assert_eq "hotkey set persists auto_paste=false in hotkey.json" "false" "$(jq -r '.auto_paste' "${TOUCH_OTP_DIR}/hotkey.json")"
HOME="${TMP_DIR}/fake-home" PATH="${MOCK_BIN}:${PATH}" "$CLI" hotkey set --auto-paste >/dev/null 2>&1
assert_eq "hotkey set --auto-paste keeps existing key while enabling auto_paste" "ctrl+opt+k" "$(jq -r '.key' "${TOUCH_OTP_DIR}/hotkey.json")"
assert_eq "hotkey set --auto-paste flips auto_paste=true" "true" "$(jq -r '.auto_paste' "${TOUCH_OTP_DIR}/hotkey.json")"
assert_fails "hotkey set rejects invalid hotkey combo" env HOME="${TMP_DIR}/fake-home" PATH="${MOCK_BIN}:${PATH}" "$CLI" hotkey set --key "invalidkey"
hk_status_out="$(HOME="${TMP_DIR}/fake-home" PATH="${MOCK_BIN}:${PATH}" "$CLI" hotkey status)"
assert_contains "hotkey status reads key from hotkey.json" "Key combo    : ctrl+opt+k" "$hk_status_out"

# ---------------------------------------------------------------------------
section "14. Locked-Mac remote fallback & Touch ID cancel fail-closed"
# ---------------------------------------------------------------------------
FAKE_AGE_DIR="${TMP_DIR}/fake-age"
mkdir -p "$FAKE_AGE_DIR" "${TOUCH_OTP_DIR}/remote-venv/bin" "${TOUCH_OTP_DIR}/remote"
printf '{"version":1,"credentials":[{"credential_id_b64u":"demo"}]}\n' > "${TOUCH_OTP_DIR}/remote/credentials.json"
cat > "${TOUCH_OTP_DIR}/remote-venv/bin/python" <<'MOCKPY'
#!/usr/bin/env bash
printf '4829\n'
MOCKPY
chmod 755 "${TOUCH_OTP_DIR}/remote-venv/bin/python"

# Case A: Touch ID cancelled (-128) MUST fail-closed (exit 4) and NEVER invoke remote fallback
cat > "${FAKE_AGE_DIR}/age" <<'MOCKAGE'
#!/usr/bin/env bash
printf 'Error: User canceled (-128)\n' >&2
exit 1
MOCKAGE
chmod 755 "${FAKE_AGE_DIR}/age"
set +e
cancel_out="$(PATH="${FAKE_AGE_DIR}:${PATH}" "$CLI" get --agent work-github 2>/dev/null)"
cancel_rc=$?
set -e
assert_eq "Touch ID cancel (-128) exits 4 (fail-closed)" "4" "$cancel_rc"
assert_eq "Touch ID cancel (-128) never invokes remote fallback" "" "$cancel_out"

# Case B1: Mac unlocked (-25308 without locked console) MUST refuse automatic phone push
cat > "${FAKE_AGE_DIR}/age" <<'MOCKAGE'
#!/usr/bin/env bash
printf 'age: error: OSStatus -25308 (errSecInteractionNotAllowed)\n' >&2
exit 1
MOCKAGE
chmod 755 "${FAKE_AGE_DIR}/age"
cat > "${FAKE_AGE_DIR}/ioreg" <<'MOCKIOREG'
#!/usr/bin/env python3
import os, plistlib, sys
sys.stdout.buffer.write(plistlib.dumps({"IOConsoleUsers": [{"kCGSSessionOnConsoleKey": True, "kCGSSessionUserIDKey": os.getuid(), "CGSSessionScreenIsLocked": False}]}))
MOCKIOREG
chmod 755 "${FAKE_AGE_DIR}/ioreg"
assert_fails "Unlocked Mac (-25308) refuses automatic phone push" env PATH="${FAKE_AGE_DIR}:${PATH}" "$CLI" get --agent work-github --context "https://github.com"

# Case B2: Mac confirmed locked (-25308 + CGSSessionScreenIsLocked=True) automatically falls back to remote relay
cat > "${FAKE_AGE_DIR}/ioreg" <<'MOCKIOREG'
#!/usr/bin/env python3
import os, plistlib, sys
sys.stdout.buffer.write(plistlib.dumps({"IOConsoleUsers": [{"kCGSSessionOnConsoleKey": True, "kCGSSessionUserIDKey": os.getuid(), "CGSSessionScreenIsLocked": True}]}))
MOCKIOREG
chmod 755 "${FAKE_AGE_DIR}/ioreg"
locked_out="$(PATH="${FAKE_AGE_DIR}:${PATH}" "$CLI" get --agent work-github --context "https://github.com" 2>/dev/null)"
assert_eq "Locked Mac (-25308) auto-falls back to remote relay (4-digit OTP)" "4829" "$locked_out"

# Case C: --no-remote-fallback disables automatic fallback on -25308
assert_fails "--no-remote-fallback refuses fallback on -25308" env PATH="${FAKE_AGE_DIR}:${PATH}" "$CLI" get --agent work-github --no-remote-fallback

# ---------------------------------------------------------------------------
section "15. Policy reset"
# ---------------------------------------------------------------------------
"$CLI" policy clear-agent-tags >/dev/null 2>&1
assert_eq "clear-agent-tags restores deny-all" "0" "$("$CLI" list --agent --json | jq 'length')"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
