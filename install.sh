#!/usr/bin/env bash
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# morti — installer
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
set -e

REPO_URL="https://raw.githubusercontent.com/arastu/morti/main"
INSTALL_DIR="$HOME"
SCRIPT_FILE="$INSTALL_DIR/.morti.sh"
CONFIG_FILE="$INSTALL_DIR/.morti.conf"
ZSHRC="$HOME/.zshrc"
SOURCE_LINE='source ~/.morti.sh'

# ── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${GREEN}  ✓${RESET} $*"; }
warn()    { echo -e "${YELLOW}  !${RESET} $*"; }
error()   { echo -e "${RED}  ✗${RESET} $*" >&2; }
header()  { echo -e "\n${BOLD}$*${RESET}"; }
die()     { error "$*"; exit 1; }

# ── Helpers ───────────────────────────────────────────────────────────────────
command_exists() { command -v "$1" &>/dev/null; }

require_macos() {
  [[ "$(uname)" == "Darwin" ]] || die "morti requires macOS."
}

require_homebrew() {
  command_exists brew || die "Homebrew is required. Install it from https://brew.sh"
}

install_brew_package() {
  local pkg="$1"
  if command_exists "${2:-$1}"; then
    info "$pkg already installed"
  else
    echo "  → Installing $pkg..."
    brew install "$pkg"
    info "$pkg installed"
  fi
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
  echo ""
  echo -e "${BOLD}morti — OpenConnect VPN Manager${RESET}"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""

  require_macos
  require_homebrew

  # 1. Install dependencies
  header "1/4  Installing dependencies"
  install_brew_package "openconnect"
  install_brew_package "terminal-notifier"
  install_brew_package "oath-toolkit" "oathtool"

  # 2. Download and install script
  header "2/4  Installing morti"

  local script_source
  # If running from a cloned repo, copy local file; otherwise download
  if [[ -f "$(dirname "$0")/morti.sh" ]]; then
    script_source="$(dirname "$0")/morti.sh"
    cp "$script_source" "$SCRIPT_FILE"
    info "Copied morti.sh → $SCRIPT_FILE"
  else
    echo "  → Downloading morti.sh..."
    curl -fsSL "$REPO_URL/morti.sh" -o "$SCRIPT_FILE" || die "Download failed"
    info "Downloaded morti.sh → $SCRIPT_FILE"
  fi
  chmod 755 "$SCRIPT_FILE"

  # 3. Create config file
  header "3/4  Setting up config"

  if [[ -f "$CONFIG_FILE" ]]; then
    warn "Config already exists at $CONFIG_FILE — skipping"
  else
    local conf_source
    if [[ -f "$(dirname "$0")/morti.conf.example" ]]; then
      conf_source="$(dirname "$0")/morti.conf.example"
      cp "$conf_source" "$CONFIG_FILE"
    else
      curl -fsSL "$REPO_URL/morti.conf.example" -o "$CONFIG_FILE" || die "Download failed"
    fi
    chmod 600 "$CONFIG_FILE"
    info "Created $CONFIG_FILE"
    warn "Edit $CONFIG_FILE with your VPN credentials before connecting"
  fi

  # 4. Hook into .zshrc
  header "4/4  Configuring shell"

  if grep -qF "$SOURCE_LINE" "$ZSHRC" 2>/dev/null; then
    info "Shell already configured ($ZSHRC)"
  else
    echo "" >> "$ZSHRC"
    echo "# morti — OpenConnect VPN manager" >> "$ZSHRC"
    echo "$SOURCE_LINE" >> "$ZSHRC"
    info "Added source line to $ZSHRC"
  fi

  # Done
  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo -e "${GREEN}${BOLD}  morti installed successfully!${RESET}"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""
  echo "  Next steps:"
  echo ""
  echo -e "  ${BOLD}1.${RESET} Edit your config:"
  echo "       nano $CONFIG_FILE"
  echo ""
  echo -e "  ${BOLD}2.${RESET} Allow passwordless sudo for openconnect:"
  echo "       sudo visudo -f /etc/sudoers.d/openconnect"
  echo "     Then add (replace 'yourusername'):"
  echo "       yourusername ALL=(ALL) NOPASSWD: /opt/homebrew/bin/openconnect"
  echo "       yourusername ALL=(ALL) NOPASSWD: /bin/kill"
  echo ""
  echo -e "  ${BOLD}3.${RESET} Reload your shell and connect:"
  echo "       source ~/.zshrc"
  echo "       morti connect"
  echo ""
}

main "$@"
