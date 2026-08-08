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

# morti.sh is zsh — this uninstaller is bash, so it cannot source it directly
morti_run() {
  command -v zsh >/dev/null 2>&1 || return 1
  [[ -f "$HOME/.morti.sh" ]] || return 1
  zsh -c "source \"\$HOME/.morti.sh\" && morti $1" >/dev/null 2>&1
}

# Stop VPN if this install is managing a session
if [[ -f "$HOME/.morti.sh" && ( -f "$HOME/.morti.openconnect.pid" || -f "$HOME/.morti.monitor.pid" ) ]]; then
  warn "VPN is currently connected — stopping..."
  if morti_run stop; then
    info "VPN stopped"
  else
    warn "Could not stop the VPN — check 'morti status' before removing anything else"
  fi
fi

# Put DNS back BEFORE deleting the backup: that file is the only record of the
# pre-VPN settings, so removing it while the VPN's DNS is still configured
# would leave name resolution broken with no way back
dns_state_is_safe_to_remove=1
if [[ -f "$HOME/.morti.dns.backup" ]]; then
  if morti_run dns-restore; then
    info "DNS settings restored"
  else
    dns_state_is_safe_to_remove=0
    warn "Could not restore DNS — keeping ~/.morti.dns.backup so you can compare against"
    warn "System Settings → Network → DNS (it holds your pre-VPN servers per service)"
  fi
fi

# Remove script
if [[ -f "$HOME/.morti.sh" ]]; then
  rm "$HOME/.morti.sh"
  info "Removed ~/.morti.sh"
fi

# Remove monitor PID file
[[ -f "$HOME/.morti.monitor.pid" ]] && rm "$HOME/.morti.monitor.pid" && info "Removed ~/.morti.monitor.pid"
[[ -f "$HOME/.morti.openconnect.pid" ]] && rm "$HOME/.morti.openconnect.pid" && info "Removed ~/.morti.openconnect.pid"

# Remove DNS state files
if (( dns_state_is_safe_to_remove )); then
  [[ -f "$HOME/.morti.dns.backup" ]] && rm "$HOME/.morti.dns.backup" && info "Removed ~/.morti.dns.backup"
  [[ -f "$HOME/.morti.dns.vpn" ]] && rm "$HOME/.morti.dns.vpn" && info "Removed ~/.morti.dns.vpn"
fi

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
