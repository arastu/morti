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

print "\n11. a blanked service is only repaired right after a teardown"
# The vpnc-script disconnect hook resets DNS to "Empty" instead of to the
# previous value, but an empty service is otherwise a deliberate DHCP switch
rm -f "$_MORTI_DNS_BACKUP_FILE" "$_MORTI_VPN_DNS_FILE"
: > "$TUNDNS"
networksetup -setdnsservers "Wi-Fi" 1.1.1.1
_morti_snapshot_dns >/dev/null
networksetup -setdnsservers "Wi-Fi" Empty
_morti_restore_dns >/dev/null
check "user's switch to DHCP kept"  "Empty"   "$(svc_dns 'Wi-Fi')"
_morti_restore_dns --after-teardown >/dev/null
check "teardown blanking repaired"  "1.1.1.1" "$(svc_dns 'Wi-Fi')"

print "\n12. MORTI_RESTORE_DNS=0 disables the automatic restore"
networksetup -setdnsservers "Wi-Fi" 10.22.232.232
: > "$TESTDIR/calls.log"
MORTI_RESTORE_DNS=0 _morti_restore_dns >/dev/null
check "no networksetup writes" ""              "$(cat "$TESTDIR/calls.log")"
check "dns untouched"          "10.22.232.232" "$(svc_dns 'Wi-Fi')"

print "\n13. ... but an explicit --force request still restores"
printf '10.22.232.232\n' > "$_MORTI_VPN_DNS_FILE"
MORTI_RESTORE_DNS=0 _morti_restore_dns --force >/dev/null
check "restored on request" "1.1.1.1" "$(svc_dns 'Wi-Fi')"

print "\n14. with no recorded VPN DNS, nothing is treated as a leak"
# Without that evidence a difference is indistinguishable from a user's change
rm -f "$_MORTI_VPN_DNS_FILE"
networksetup -setdnsservers "Wi-Fi" 9.9.9.9
: > "$TESTDIR/calls.log"
_morti_restore_dns --after-teardown >/dev/null
check "user value kept"        "9.9.9.9" "$(svc_dns 'Wi-Fi')"
check "no networksetup writes" ""        "$(cat "$TESTDIR/calls.log")"

print "\n15. return codes distinguish restored / nothing-to-do / failed"
printf '10.22.232.232\n' > "$_MORTI_VPN_DNS_FILE"
networksetup -setdnsservers "Wi-Fi" 10.22.232.232
_morti_restore_dns >/dev/null; check "0 = restored" "0" "$?"
_morti_restore_dns >/dev/null; check "1 = nothing to restore" "1" "$?"

networksetup -setdnsservers "Wi-Fi" 10.22.232.232
functions -c networksetup _networksetup_orig
networksetup() {                       # every write attempt fails (e.g. no sudo)
    [[ "$1" == "-setdnsservers" ]] && return 1
    _networksetup_orig "$@"
}
_morti_restore_dns >/dev/null; check "2 = found but could not restore" "2" "$?"
functions -c _networksetup_orig networksetup
check "leak still reported" "1" "$(_morti_dns_leaks | grep -c 'Wi-Fi')"
_morti_restore_dns >/dev/null

print "\n16. a failed snapshot discards the stale baseline"
networksetup -setdnsservers "Wi-Fi" 1.1.1.1
_morti_snapshot_dns >/dev/null
check "baseline written" "1" "$([[ -f "$_MORTI_DNS_BACKUP_FILE" ]] && echo 1 || echo 0)"
mkdir "${_MORTI_DNS_BACKUP_FILE}.tmp"      # the scratch write now fails
_morti_snapshot_dns 2>/dev/null
check "snapshot failed"   "1" "$?"
check "stale one dropped" "0" "$([[ -f "$_MORTI_DNS_BACKUP_FILE" ]] && echo 1 || echo 0)"
rmdir "${_MORTI_DNS_BACKUP_FILE}.tmp"
networksetup -setdnsservers "Wi-Fi" 10.22.232.232
: > "$TESTDIR/calls.log"
_morti_restore_dns --after-teardown >/dev/null
check "restore is a no-op without a baseline" "" "$(cat "$TESTDIR/calls.log")"

print "\n17. VPN DNS is recorded only when it changes"
rm -f "$_MORTI_VPN_DNS_FILE"
: > "$TUNDNS"
_morti_record_vpn_dns; check "1 = no tunnel to read" "1" "$?"
printf '10.22.232.232\n' > "$TUNDNS"
: > "$MORTI_LOG_FILE"
_morti_record_vpn_dns; _morti_record_vpn_dns; _morti_record_vpn_dns
check "logged once, not per call" "1" "$(grep -c 'VPN pushed DNS servers' "$MORTI_LOG_FILE")"
printf '10.9.9.9\n' > "$TUNDNS"
_morti_record_vpn_dns
check "change picked up" "10.9.9.9" "$(cat "$_MORTI_VPN_DNS_FILE")"

print "\n18. a live tunnel is never stripped of its DNS before a connect attempt"
_morti_is_connected() { return 0; }
printf '10.22.232.232\n' > "$_MORTI_VPN_DNS_FILE"
networksetup -setdnsservers "Wi-Fi" 10.22.232.232
: > "$TESTDIR/calls.log"
_morti_prepare_dns_for_connect >/dev/null
check "no networksetup writes" ""              "$(cat "$TESTDIR/calls.log")"
check "tunnel keeps its DNS"   "10.22.232.232" "$(svc_dns 'Wi-Fi')"
_morti_is_connected() { return 1; }

print "\n19. invalid settings fall back instead of skipping cleanup"
# (plain assignments, not prefixes: a prefix binding would not outlive the call)
MORTI_STOP_TIMEOUT="5s"; _morti_sanitize_settings >/dev/null
check "non-numeric timeout" "10" "$MORTI_STOP_TIMEOUT"
MORTI_STOP_TIMEOUT=0;     _morti_sanitize_settings >/dev/null
check "zero timeout"        "10" "$MORTI_STOP_TIMEOUT"
MORTI_STOP_TIMEOUT=30;    _morti_sanitize_settings >/dev/null
check "valid timeout kept"  "30" "$MORTI_STOP_TIMEOUT"
MORTI_RESTORE_DNS="true";  _morti_sanitize_settings >/dev/null
check "true -> 1"  "1" "$MORTI_RESTORE_DNS"
MORTI_RESTORE_DNS="off";   _morti_sanitize_settings >/dev/null
check "off -> 0"   "0" "$MORTI_RESTORE_DNS"
MORTI_RESTORE_DNS="maybe"; _morti_sanitize_settings >/dev/null
check "garbage -> enabled" "1" "$MORTI_RESTORE_DNS"

print "\n───────────────────────────────\n  $pass passed, $fail failed\n"
(( fail == 0 ))
