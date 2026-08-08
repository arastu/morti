#!/usr/bin/env bash
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# morti — uninstaller
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
set -e

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; RESET='\033[0m'
info() { echo -e "${GREEN}  ✓${RESET} $*"; }
warn() { echo -e "${YELLOW}  !${RESET} $*"; }

echo ""
echo -e "${BOLD}morti — uninstaller${RESET}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# Stop VPN if this install is managing a session
if [[ -f "$HOME/.morti.sh" && ( -f "$HOME/.morti.openconnect.pid" || -f "$HOME/.morti.monitor.pid" ) ]]; then
  warn "VPN is currently connected — stopping..."
  # shellcheck disable=SC1090
  source "$HOME/.morti.sh" 2>/dev/null && morti stop 2>/dev/null || true
fi

# Remove script
if [[ -f "$HOME/.morti.sh" ]]; then
  rm "$HOME/.morti.sh"
  info "Removed ~/.morti.sh"
fi

# Remove monitor PID file
[[ -f "$HOME/.morti.monitor.pid" ]] && rm "$HOME/.morti.monitor.pid" && info "Removed ~/.morti.monitor.pid"
[[ -f "$HOME/.morti.openconnect.pid" ]] && rm "$HOME/.morti.openconnect.pid" && info "Removed ~/.morti.openconnect.pid"

# Remove DNS state files (morti stop above already restored the settings)
[[ -f "$HOME/.morti.dns.backup" ]] && rm "$HOME/.morti.dns.backup" && info "Removed ~/.morti.dns.backup"
[[ -f "$HOME/.morti.dns.vpn" ]] && rm "$HOME/.morti.dns.vpn" && info "Removed ~/.morti.dns.vpn"

# Optionally remove config
if [[ -f "$HOME/.morti.conf" ]]; then
  read -r -p "  Remove ~/.morti.conf (contains your credentials)? [y/N] " answer
  if [[ "$answer" =~ ^[Yy]$ ]]; then
    rm "$HOME/.morti.conf"
    info "Removed ~/.morti.conf"
  else
    warn "Kept ~/.morti.conf"
  fi
fi

# Optionally remove log
if [[ -f "$HOME/.morti.log" ]]; then
  read -r -p "  Remove ~/.morti.log? [y/N] " answer
  if [[ "$answer" =~ ^[Yy]$ ]]; then
    rm "$HOME/.morti.log"
    info "Removed ~/.morti.log"
  else
    warn "Kept ~/.morti.log"
  fi
fi

# Remove source line from .zshrc
ZSHRC="$HOME/.zshrc"
if grep -qF 'source ~/.morti.sh' "$ZSHRC" 2>/dev/null; then
  # Remove the comment line and the source line
  sed -i '' '/# morti — OpenConnect VPN manager/d' "$ZSHRC"
  sed -i '' '/source ~\/.morti\.sh/d' "$ZSHRC"
  info "Removed source line from ~/.zshrc"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "${GREEN}${BOLD}  morti uninstalled.${RESET}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  Reload your shell:  source ~/.zshrc"
echo ""
