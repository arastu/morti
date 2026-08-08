#!/bin/zsh
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# tests/dns_test.zsh — DNS snapshot/restore tests
#
#   zsh tests/dns_test.zsh
#
# networksetup, scutil, ifconfig and sudo are stubbed, so the real system DNS
# is never touched and no VPN is needed.
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

MORTI_ROOT="${0:A:h:h}"
TESTDIR="$(mktemp -d "${TMPDIR:-/tmp}/morti-dns-test.XXXXXX")"
trap 'rm -rf "$TESTDIR"' EXIT

STATE="$TESTDIR/dns_state"   # fake System Settings: "service<TAB>dns servers"
TUNDNS="$TESTDIR/tun_dns"    # tunnel DNS servers; empty file == no tunnel

cat > "$STATE" <<'EOF'
Wi-Fi	Empty
Apple USB Ethernet Adapter	1.1.1.1 8.8.8.8
EOF
: > "$TUNDNS"

# ── stubs ────────────────────────────────────────────────────────────────────
networksetup() {
    case "$1" in
        -listallnetworkservices)
            echo "An asterisk (*) denotes that a network service is disabled."
            cut -f1 "$STATE"
            echo "*Disabled Service"
            ;;
        -getdnsservers)
            local svc="$2" dns
            dns="$(awk -F'\t' -v s="$svc" '$1 == s { print $2 }' "$STATE")"
            [[ -z "$dns" ]] && { echo "** Error: The parameters were not valid."; return 1; }
            if [[ "$dns" == "Empty" ]]; then
                echo "There aren't any DNS Servers set on $svc."
            else
                print -l ${=dns}
            fi
            ;;
        -setdnsservers)
            local svc="$2"; shift 2
            awk -F'\t' -v s="$svc" -v n="$*" 'BEGIN { OFS = "\t" } $1 == s { $2 = n } { print }' \
                "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
            echo "SET $svc -> $*" >> "$TESTDIR/calls.log"
            ;;
    esac
    return 0
}

scutil() {
    local input; input="$(cat)"
    case "$input" in
        list*DNS*) [[ -s "$TUNDNS" ]] && echo "  subKey [0] = State:/Network/Service/utun9/DNS" ;;
        show*)     [[ -s "$TUNDNS" ]] && cat "$TUNDNS" ;;
        *) : ;;
    esac
    return 0
}

ifconfig()          { return 1; }   # utun9 never exists — exercises the stale-state path
sudo()              { [[ "$1" == "-n" ]] && shift; "$@"; }
dscacheutil()       { return 0; }
killall()           { return 0; }
terminal-notifier() { return 0; }

# ── load morti against test-local state files ────────────────────────────────
MORTI_LOG_FILE="$TESTDIR/morti.log"
source "$MORTI_ROOT/morti.sh"
_MORTI_DNS_BACKUP_FILE="$TESTDIR/dns.backup"
_MORTI_VPN_DNS_FILE="$TESTDIR/dns.vpn"
MORTI_RESTORE_DNS=1

pass=0 fail=0
check() {
    if [[ "$2" == "$3" ]]; then
        print "  ✅ $1"; (( pass++ ))
    else
        print "  ❌ $1\n     expected: [$2]\n     actual:   [$3]"; (( fail++ ))
    fi
}
svc_dns() { awk -F'\t' -v s="$1" '$1 == s { print $2 }' "$STATE"; }

print "\n1. snapshot captures current DNS (disabled services skipped)"
_morti_snapshot_dns >/dev/null
check "backup contents" \
    $'Wi-Fi\tEmpty\nApple USB Ethernet Adapter\t1.1.1.1 8.8.8.8' \
    "$(cat "$_MORTI_DNS_BACKUP_FILE")"

print "\n2. VPN connects: tunnel DNS recorded, Wi-Fi overwritten by vpnc-script"
printf '10.22.232.232\n10.21.232.232\n' > "$TUNDNS"
networksetup -setdnsservers "Wi-Fi" 10.22.232.232 10.21.232.232
_morti_record_vpn_dns >/dev/null
check "recorded vpn dns" "10.21.232.232 10.22.232.232" "$(cat "$_MORTI_VPN_DNS_FILE")"
check "leak detected"    $'Wi-Fi\t10.22.232.232 10.21.232.232\tEmpty' "$(_morti_dns_leaks)"

print "\n3. force-killed tunnel (no vpnc-script cleanup) — restore puts Wi-Fi back"
: > "$TUNDNS"
_morti_restore_dns >/dev/null
check "wi-fi restored"       "Empty"           "$(svc_dns 'Wi-Fi')"
check "other service intact" "1.1.1.1 8.8.8.8" "$(svc_dns 'Apple USB Ethernet Adapter')"
check "no leaks remain"      ""                "$(_morti_dns_leaks)"

print "\n4. restore is a no-op when nothing leaked"
: > "$TESTDIR/calls.log"
_morti_restore_dns >/dev/null
check "no networksetup writes" "" "$(cat "$TESTDIR/calls.log")"

print "\n5. DNS the user changed themselves is not reverted"
networksetup -setdnsservers "Wi-Fi" 9.9.9.9
: > "$TESTDIR/calls.log"
_morti_restore_dns >/dev/null
check "user value kept"        "9.9.9.9" "$(svc_dns 'Wi-Fi')"
check "no networksetup writes" ""        "$(cat "$TESTDIR/calls.log")"

print "\n6. leftover VPN DNS mixed with user DNS is still cleaned"
networksetup -setdnsservers "Wi-Fi" 10.22.232.232 9.9.9.9
_morti_restore_dns >/dev/null
check "wi-fi back to snapshot" "Empty" "$(svc_dns 'Wi-Fi')"

print "\n7. a non-Empty baseline is restored verbatim"
networksetup -setdnsservers "Apple USB Ethernet Adapter" 10.21.232.232
_morti_restore_dns >/dev/null
check "list restored" "1.1.1.1 8.8.8.8" "$(svc_dns 'Apple USB Ethernet Adapter')"

print "\n8. stale utun state is removed once the interface is gone"
printf '10.22.232.232\n' > "$TUNDNS"
_morti_cleanup_stale_tunnel_dns >/dev/null
check "logged removal" "1" "$(grep -c 'Removed stale network state' "$MORTI_LOG_FILE")"

print "\n9. first snapshot taken while the tunnel is already up ignores VPN DNS"
rm -f "$_MORTI_DNS_BACKUP_FILE" "$_MORTI_VPN_DNS_FILE"
printf '10.22.232.232\n10.21.232.232\n' > "$TUNDNS"
networksetup -setdnsservers "Wi-Fi" 10.22.232.232 10.21.232.232
_morti_snapshot_dns >/dev/null
check "wi-fi baseline is Empty, not VPN DNS" \
    "Empty" "$(awk -F'\t' '$1 == "Wi-Fi" { print $2 }' "$_MORTI_DNS_BACKUP_FILE")"
: > "$TUNDNS"
_morti_restore_dns >/dev/null
check "disconnect clears VPN DNS" "Empty" "$(svc_dns 'Wi-Fi')"

print "\n10. re-snapshotting while leaked keeps the earlier baseline"
networksetup -setdnsservers "Wi-Fi" 192.168.1.1     # the user's real setting
_morti_snapshot_dns >/dev/null
printf '10.22.232.232\n' > "$TUNDNS"
_morti_record_vpn_dns >/dev/null
networksetup -setdnsservers "Wi-Fi" 10.22.232.232   # vpnc-script overwrites it
: > "$TUNDNS"                                       # tunnel force-killed, DNS left behind
_morti_snapshot_dns >/dev/null                      # the next `morti connect` re-snapshots
check "baseline preserved" "192.168.1.1" "$(awk -F'\t' '$1 == "Wi-Fi" { print $2 }' "$_MORTI_DNS_BACKUP_FILE")"
_morti_restore_dns >/dev/null
check "user DNS restored"  "192.168.1.1" "$(svc_dns 'Wi-Fi')"

print "\n11. a clean disconnect that blanked custom DNS is repaired"
# vpnc-script's disconnect hook always resets to "Empty", never to what was there
rm -f "$_MORTI_DNS_BACKUP_FILE" "$_MORTI_VPN_DNS_FILE"
: > "$TUNDNS"
networksetup -setdnsservers "Wi-Fi" 1.1.1.1
_morti_snapshot_dns >/dev/null
networksetup -setdnsservers "Wi-Fi" Empty
_morti_restore_dns >/dev/null
check "custom DNS put back" "1.1.1.1" "$(svc_dns 'Wi-Fi')"

print "\n12. MORTI_RESTORE_DNS=0 disables snapshot and restore"
networksetup -setdnsservers "Wi-Fi" 10.22.232.232
: > "$TESTDIR/calls.log"
MORTI_RESTORE_DNS=0 _morti_restore_dns >/dev/null
check "no networksetup writes" ""              "$(cat "$TESTDIR/calls.log")"
check "dns untouched"          "10.22.232.232" "$(svc_dns 'Wi-Fi')"

print "\n───────────────────────────────\n  $pass passed, $fail failed\n"
(( fail == 0 ))
