#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_SRC="${REPO_DIR}/bin/touch-otp"
BIN_DST_DIR="${HOME}/.local/bin"
BIN_DST="${BIN_DST_DIR}/touch-otp"

INSTALL_DEPS=0
INSTALL_SKILL=0

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

Options:
  --with-deps      Install missing Homebrew dependencies (age, age-plugin-se, oath-toolkit, jq, fzf)
  --with-skill     Install AI Agent Skill into ~/.agents/skills/touch-otp/SKILL.md
  -h, --help       Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-deps) INSTALL_DEPS=1; shift ;;
    --with-skill) INSTALL_SKILL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'install.sh: unknown option: %s\n' "$1" >&2; exit 1 ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'touch-otp: warning: Secure Enclave Touch ID requires macOS on Apple Silicon.\n' >&2
fi

if [[ "$INSTALL_DEPS" -eq 1 ]]; then
  if ! command -v brew >/dev/null 2>&1; then
    printf 'install.sh: error: Homebrew not found. Install Homebrew first: https://brew.sh\n' >&2
    exit 1
  fi
  brew install age age-plugin-se oath-toolkit jq fzf
fi

mkdir -p "$BIN_DST_DIR"
chmod 755 "$BIN_SRC"
ln -sf "$BIN_SRC" "$BIN_DST"
printf 'Installed symlink: %s -> %s\n' "$BIN_DST" "$BIN_SRC"

if [[ "$INSTALL_SKILL" -eq 1 ]]; then
  SKILL_DIR="${HOME}/.agents/skills/touch-otp"
  mkdir -p "$SKILL_DIR"
  cp "${REPO_DIR}/skill/SKILL.md" "${SKILL_DIR}/SKILL.md"
  printf 'Installed Agent Skill: %s/SKILL.md\n' "$SKILL_DIR"
fi

if [[ ":${PATH}:" != *":${BIN_DST_DIR}:"* ]]; then
  printf '\nNote: %s is not in your PATH. Add this to ~/.zshrc:\n' "$BIN_DST_DIR"
  printf '  export PATH="$HOME/.local/bin:$PATH"\n'
fi

printf '\nNext steps:\n'
printf '  1. Check dependencies : touch-otp status\n'
printf '  2. Initialize enclave : touch-otp init\n'
printf '  3. Optional shell alias (add to ~/.zshrc): alias otp="touch-otp pick"\n'
