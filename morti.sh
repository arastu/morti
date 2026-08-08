#!/bin/zsh
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# morti.sh — OpenConnect VPN Manager (Fortinet) for macOS Apple Silicon
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
#
# Usage:
#   source ~/.morti.sh
#   morti connect  # Connect to VPN
#   morti debug      # Connect foreground with full verbose output
#   morti disconnect # Disconnect from VPN
#   morti status     # Check connection status
#   morti logs       # Tail the log file
#   morti dns-restore # Undo leftover VPN DNS servers
#
# Config: ~/.morti.conf (see example file)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# ── Customizable Defaults ────────────────────────────────────────────────────
MORTI_CONFIG_FILE="${MORTI_CONFIG_FILE:-$HOME/.morti.conf}"
MORTI_LOG_FILE="${MORTI_LOG_FILE:-$HOME/.morti.log}"
MORTI_MAX_RETRIES="${MORTI_MAX_RETRIES:-5}"
MORTI_RETRY_DELAY="${MORTI_RETRY_DELAY:-3}"
MORTI_MONITOR_INTERVAL="${MORTI_MONITOR_INTERVAL:-30}"
MORTI_OPENCONNECT_PATH="${MORTI_OPENCONNECT_PATH:-/opt/homebrew/bin/openconnect}"
MORTI_STOP_TIMEOUT="${MORTI_STOP_TIMEOUT:-10}"
MORTI_RESTORE_DNS="${MORTI_RESTORE_DNS:-1}"
_MORTI_DEBUG=0
_MORTI_MONITOR_PIDFILE="${HOME}/.morti.monitor.pid"
_MORTI_OPENCONNECT_PIDFILE="${HOME}/.morti.openconnect.pid"
_MORTI_DNS_BACKUP_FILE="${HOME}/.morti.dns.backup"
_MORTI_VPN_DNS_FILE="${HOME}/.morti.dns.vpn"

# ── Helper Functions ─────────────────────────────────────────────────────────

_morti_log() {
    local level="$1"; shift
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local message="[$timestamp] [$level] $*"
    echo "$message" >> "$MORTI_LOG_FILE"
    if [[ "$level" == "ERROR" ]]; then
        echo "\033[0;31m$message\033[0m"
    elif [[ "$level" == "WARN" ]]; then
        echo "\033[0;33m$message\033[0m"
    else
        echo "\033[0;32m$message\033[0m"
    fi
}

# Settings that come from the config file or the environment are used in
# arithmetic and to gate cleanup, so a typo must not silently change behaviour
# (MORTI_STOP_TIMEOUT="5s" evaluates to 0 in zsh arithmetic, which would send
# every OpenConnect process straight to SIGKILL and skip its cleanup hook).
_morti_sanitize_settings() {
    if [[ "$MORTI_STOP_TIMEOUT" != <-> ]] || (( MORTI_STOP_TIMEOUT < 2 )); then
        _morti_log "WARN" "MORTI_STOP_TIMEOUT='$MORTI_STOP_TIMEOUT' is not a usable timeout — using 10s so OpenConnect keeps its cleanup window"
        MORTI_STOP_TIMEOUT=10
    fi

    case "${MORTI_RESTORE_DNS:l}" in
        1|true|yes|on)  MORTI_RESTORE_DNS=1 ;;
        0|false|no|off) MORTI_RESTORE_DNS=0 ;;
        *)
            _morti_log "WARN" "MORTI_RESTORE_DNS='$MORTI_RESTORE_DNS' is not a boolean — keeping DNS restore enabled"
            MORTI_RESTORE_DNS=1
            ;;
    esac
}

_morti_notify() {
    local title="$1"
    local message="$2"
    terminal-notifier -title "$1" -message "$2" -appIcon "/System/Applications/Utilities/Terminal.app/Contents/Resources/Terminal.icns" 2>/dev/null
}

_morti_get_openconnect_pid() {
    local pid=""

    if [[ -f "$_MORTI_OPENCONNECT_PIDFILE" ]]; then
        pid="$(<"$_MORTI_OPENCONNECT_PIDFILE")"
    fi

    [[ "$pid" == <-> ]] || {
        rm -f "$_MORTI_OPENCONNECT_PIDFILE"
        return 1
    }

    if ! ps -p "$pid" -o comm= 2>/dev/null | grep -q 'openconnect'; then
        rm -f "$_MORTI_OPENCONNECT_PIDFILE"
        return 1
    fi

    echo "$pid"
}

_morti_list_managed_openconnect_pids() {
    ps -ax -o pid=,command= 2>/dev/null | awk -v pidfile="$_MORTI_OPENCONNECT_PIDFILE" -v binary="$MORTI_OPENCONNECT_PATH" '
        index($0, binary) && index($0, "--pid-file " pidfile) { print $1 }
    '
}

# ── DNS State Management ─────────────────────────────────────────────────────
#
# The stock vpnc-script does not only set tunnel-scoped DNS: on macOS it writes
# the VPN's DNS servers into the *active network service* with
#   networksetup -setdnsservers "<service>" <vpn dns ...>
# which is a persistent System Settings change. It is undone only when
# OpenConnect exits gracefully and re-runs the script with reason=disconnect.
# A force-kill, crash, sleep or reboot while connected therefore leaves the VPN
# DNS servers configured on Wi-Fi/Ethernet after the tunnel is long gone.
#
# morti snapshots DNS before connecting and puts it back after disconnecting —
# and on the next connect, so leftovers from a crashed session self-heal.

_morti_dns_services() {
    # Skip the header line and disabled services (prefixed with '*')
    networksetup -listallnetworkservices 2>/dev/null | tail -n +2 | grep -v '^\*'
}

_morti_get_service_dns() {
    local svc="$1" out
    out="$(networksetup -getdnsservers "$svc" 2>/dev/null)" || return 1
    [[ -n "$out" ]] || return 1

    if [[ "$out" == *"aren't any DNS Servers"* ]]; then
        echo "Empty"
    else
        echo "${out//$'\n'/ }"
    fi
}

_morti_tunnel_dns_servers() {
    local keys key servers
    keys="$(scutil <<< 'list State:/Network/Service/utun[0-9]+/DNS' 2>/dev/null | sed -n 's/.*= *//p')"
    [[ -n "$keys" ]] || return 0

    servers="$(
        while IFS= read -r key; do
            [[ -n "$key" ]] || continue
            scutil <<< "show $key" 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}'
        done <<< "$keys" | sort -u | tr '\n' ' '
    )"

    echo "${servers% }"
}

_morti_dns_lists_intersect() {
    local a b
    for a in ${=1}; do
        for b in ${=2}; do
            [[ "$a" == "$b" ]] && return 0
        done
    done
    return 1
}

# A stale snapshot is worse than none: restoring from it would apply DNS
# recorded on another network or in another session.
_morti_discard_dns_backup() {
    [[ -f "$_MORTI_DNS_BACKUP_FILE" ]] || return 0
    rm -f "$_MORTI_DNS_BACKUP_FILE"
    _morti_log "WARN" "Discarded the previous DNS snapshot — restoring from it could apply settings from another session"
}

_morti_snapshot_dns() {
    (( MORTI_RESTORE_DNS )) || return 0

    # If a tunnel is already up, its DNS servers are the evidence that lets a
    # later restore tell VPN leftovers from DNS the user set themselves
    _morti_record_vpn_dns

    local tmp="${_MORTI_DNS_BACKUP_FILE}.tmp"
    : > "$tmp" 2>/dev/null || {
        _morti_log "WARN" "Cannot write DNS snapshot to $_MORTI_DNS_BACKUP_FILE"
        _morti_discard_dns_backup
        return 1
    }

    # Never record VPN-pushed servers as the baseline — that would make the
    # "restore" put the VPN DNS back. Happens when the tunnel is already up, or
    # when an earlier session leaked. Fall back to the previous snapshot value,
    # or to Empty (DHCP-provided DNS), which is what a clean disconnect sets.
    local vpn_dns previous
    vpn_dns="$( { [[ -f "$_MORTI_VPN_DNS_FILE" ]] && cat "$_MORTI_VPN_DNS_FILE"; _morti_tunnel_dns_servers; } | tr '\n' ' ')"

    local svc dns
    while IFS= read -r svc; do
        [[ -n "$svc" ]] || continue
        dns="$(_morti_get_service_dns "$svc")" || continue

        if [[ -n "${vpn_dns// /}" ]] && _morti_dns_lists_intersect "$dns" "$vpn_dns"; then
            previous=""
            [[ -f "$_MORTI_DNS_BACKUP_FILE" ]] && \
                previous="$(awk -F'\t' -v s="$svc" '$1 == s { print $2 }' "$_MORTI_DNS_BACKUP_FILE")"
            _morti_log "WARN" "'$svc' currently uses VPN DNS ($dns) — recording '${previous:-Empty}' as its baseline"
            dns="${previous:-Empty}"
        fi

        printf '%s\t%s\n' "$svc" "$dns" >> "$tmp"
    done < <(_morti_dns_services)

    if ! mv -f "$tmp" "$_MORTI_DNS_BACKUP_FILE" 2>/dev/null; then
        rm -f "$tmp"
        _morti_log "WARN" "Cannot write DNS snapshot to $_MORTI_DNS_BACKUP_FILE"
        _morti_discard_dns_backup
        return 1
    fi

    chmod 600 "$_MORTI_DNS_BACKUP_FILE" 2>/dev/null
    _morti_log "INFO" "Saved pre-connect DNS settings to $_MORTI_DNS_BACKUP_FILE"
}

# Records the DNS servers the live tunnel pushed. Safe to call repeatedly — it
# only writes (and logs) when the list actually changes, so the monitor and
# status can keep it fresh for sessions that never hit the connect success path
# (morti debug runs OpenConnect in the foreground).
_morti_record_vpn_dns() {
    (( MORTI_RESTORE_DNS )) || return 1

    local servers previous=""
    servers="$(_morti_tunnel_dns_servers)"
    [[ -n "$servers" ]] || return 1

    [[ -f "$_MORTI_VPN_DNS_FILE" ]] && previous="$(<"$_MORTI_VPN_DNS_FILE")"
    [[ "$servers" == "$previous" ]] && return 0

    echo "$servers" > "$_MORTI_VPN_DNS_FILE"
    _morti_log "INFO" "VPN pushed DNS servers: $servers"
}

# morti debug runs OpenConnect in the foreground, so nothing gets to record the
# pushed DNS afterwards. Watch for the tunnel in the background instead.
_morti_watch_vpn_dns() {
    (( MORTI_RESTORE_DNS )) || return 1

    local waited=0
    while (( waited < 60 )); do
        _morti_record_vpn_dns && return 0
        sleep 1
        (( waited += 1 ))
    done
    return 1
}

# Prints one "service<TAB>current<TAB>saved" line per service whose DNS differs
# from the snapshot *with evidence that the VPN caused it* — a service carrying
# one of the addresses the VPN actually pushed. Anything else is treated as the
# user's own change and left alone, including when no VPN DNS was ever recorded:
# without that evidence there is nothing to distinguish a leak from a choice.
#
# --after-teardown additionally reports services that are now empty but had DNS
# in the snapshot. The vpnc-script disconnect hook resets DNS to "Empty" rather
# than to the previous value, so a clean disconnect silently drops a manually
# configured resolver. That is only a safe inference right after a teardown —
# at any other time an empty service is just as likely to be a switch back to
# DHCP that the user made deliberately.
_morti_dns_leaks() {
    local after_teardown=0
    [[ "$1" == "--after-teardown" ]] && after_teardown=1

    [[ -f "$_MORTI_DNS_BACKUP_FILE" ]] || return 0

    local vpn_dns=""
    [[ -f "$_MORTI_VPN_DNS_FILE" ]] && vpn_dns="$(<"$_MORTI_VPN_DNS_FILE")"

    local svc saved current
    while IFS=$'\t' read -r svc saved; do
        [[ -n "$svc" ]] || continue
        current="$(_morti_get_service_dns "$svc")" || continue
        [[ "$current" == "$saved" ]] && continue

        if (( after_teardown )) && [[ "$current" == "Empty" && "$saved" != "Empty" ]]; then
            : # blanked by the disconnect hook — put the saved settings back
        elif [[ -z "$vpn_dns" ]]; then
            continue
        elif ! _morti_dns_lists_intersect "$current" "$vpn_dns"; then
            continue
        fi

        printf '%s\t%s\t%s\n' "$svc" "$current" "$saved"
    done < "$_MORTI_DNS_BACKUP_FILE"
}

# macOS normally drops State:/Network/Service/utunN/* when the interface goes
# away; a force-killed tunnel can leave them behind, so clear the orphans.
_morti_cleanup_stale_tunnel_dns() {
    local keys key dev
    keys="$(scutil <<< 'list State:/Network/Service/utun[0-9]+/(DNS|IPv4)' 2>/dev/null | sed -n 's/.*= *//p')"
    [[ -n "$keys" ]] || return 0

    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        dev="${key#State:/Network/Service/}"
        dev="${dev%%/*}"
        # Interface still exists — the state belongs to a live tunnel
        ifconfig "$dev" >/dev/null 2>&1 && continue

        if sudo -n scutil >/dev/null 2>&1 <<EOF
open
remove $key
close
EOF
        then
            _morti_log "INFO" "Removed stale network state: $key"
        fi
    done <<< "$keys"
}

_morti_flush_dns_cache() {
    dscacheutil -flushcache 2>/dev/null
    sudo -n killall -HUP mDNSResponder 2>/dev/null
    return 0
}

# Returns 0 when DNS was restored, 1 when there was nothing to restore, and 2
# when leftovers were found but could not be reset — callers must be able to
# tell "all good" from "still broken, and it needs a human".
#
#   --force           restore even with MORTI_RESTORE_DNS=0 (explicit request)
#   --after-teardown  also repair services the disconnect hook blanked
_morti_restore_dns() {
    local force=0
    local leak_args=()

    while (( $# )); do
        case "$1" in
            --force)          force=1 ;;
            --after-teardown) leak_args+=("$1") ;;
        esac
        shift
    done

    (( MORTI_RESTORE_DNS || force )) || return 1

    _morti_cleanup_stale_tunnel_dns

    local leaks
    leaks="$(_morti_dns_leaks "${leak_args[@]}")"
    [[ -n "$leaks" ]] || return 1

    local svc current saved restored=0 failed=0
    while IFS=$'\t' read -r svc current saved; do
        [[ -n "$svc" ]] || continue
        _morti_log "INFO" "Restoring DNS on '$svc': $current → $saved"
        if networksetup -setdnsservers "$svc" ${=saved} 2>/dev/null \
            || sudo -n networksetup -setdnsservers "$svc" ${=saved} 2>/dev/null; then
            restored=1
        else
            failed=1
            _morti_log "ERROR" "Could not reset DNS on '$svc' — set it to '$saved' in System Settings → Network → DNS, or run: sudo networksetup -setdnsservers '$svc' $saved"
        fi
    done <<< "$leaks"

    (( restored )) && _morti_flush_dns_cache
    (( failed )) && return 2

    _morti_log "INFO" "DNS settings restored"
    return 0
}

# Everything a connection attempt needs before the tunnel comes up: heal DNS a
# previous session leaked, then record the baseline this session restores to.
# Lives on the shared connect path so no entry point can skip it and later
# restore from a stale baseline.
_morti_prepare_dns_for_connect() {
    (( MORTI_RESTORE_DNS )) || return 0

    # Never strip DNS from a tunnel that is still up: the connect attempt may
    # still fail, leaving a live session without its resolvers
    if _morti_is_connected; then
        return 0
    fi

    _morti_restore_dns
    if ! _morti_snapshot_dns; then
        _morti_log "WARN" "No DNS snapshot for this session — 'morti dns-restore' will have nothing to restore"
        return 1
    fi
}

_morti_load_config() {
    if [[ ! -f "$MORTI_CONFIG_FILE" ]]; then
        _morti_log "ERROR" "Config file not found: $MORTI_CONFIG_FILE"
        _morti_log "INFO"  "Create one with: morti setup"
        return 1
    fi

    local perms
    perms="$(stat -f '%Lp' "$MORTI_CONFIG_FILE" 2>/dev/null)"
    if [[ "$perms" != "600" ]]; then
        _morti_log "WARN" "Config file permissions are $perms — fixing to 600"
        chmod 600 "$MORTI_CONFIG_FILE"
    fi

    # shellcheck disable=SC1090
    source "$MORTI_CONFIG_FILE"

    # Validate required fields
    local missing=()
    [[ -z "$MORTI_SERVER"    ]] && missing+=("MORTI_SERVER")
    [[ -z "$MORTI_USERNAME"  ]] && missing+=("MORTI_USERNAME")
    [[ -z "$MORTI_PASSWORD" && -z "$MORTI_PASSWORD_CMD" ]] && missing+=("MORTI_PASSWORD or MORTI_PASSWORD_CMD")
    [[ -z "$MORTI_TOTP_SECRET" && -z "$MORTI_TOTP_SECRET_CMD" && -z "$MORTI_TOTP_CMD" ]] && missing+=("MORTI_TOTP_SECRET or MORTI_TOTP_SECRET_CMD or MORTI_TOTP_CMD")

    if (( ${#missing[@]} > 0 )); then
        _morti_log "ERROR" "Missing config values: ${missing[*]}"
        return 1
    fi

    _morti_sanitize_settings

    return 0
}

_morti_run_secret_cmd() {
    local label="$1"
    local cmd="$2"
    local value=""

    value="$(eval "$cmd" 2>/dev/null)"
    value="${value%%$'\n'}"

    if [[ -z "$value" ]]; then
        _morti_log "ERROR" "Failed to retrieve $label"
        return 1
    fi

    echo "$value"
}

_morti_get_password() {
    if [[ -n "$MORTI_PASSWORD_CMD" ]]; then
        _morti_run_secret_cmd "password from MORTI_PASSWORD_CMD" "$MORTI_PASSWORD_CMD"
    elif [[ -n "$MORTI_PASSWORD" ]]; then
        echo "$MORTI_PASSWORD"
    else
        _morti_log "ERROR" "VPN password is not configured"
        return 1
    fi
}

_morti_generate_otp() {
    local otp=""

    # Method 1: Custom command defined in config (highest priority)
    if [[ -n "$MORTI_TOTP_CMD" ]]; then
        otp="$(_morti_run_secret_cmd "OTP from MORTI_TOTP_CMD" "$MORTI_TOTP_CMD")" || return 1
    elif [[ -n "$MORTI_TOTP_SECRET_CMD" ]]; then
        local resolved_totp_secret
        resolved_totp_secret="$(_morti_run_secret_cmd "TOTP secret from MORTI_TOTP_SECRET_CMD" "$MORTI_TOTP_SECRET_CMD")" || return 1
        otp="$(_morti_generate_otp_from_secret "$resolved_totp_secret")" || return 1
    # Method 2: oathtool (homebrew)
    elif [[ -n "$MORTI_TOTP_SECRET" ]]; then
        otp="$(_morti_generate_otp_from_secret "$MORTI_TOTP_SECRET")" || return 1
    # Method 4: totp-cli (homebrew)
    elif command -v totp-cli &>/dev/null && [[ -n "$MORTI_TOTP_NAMESPACE" && -n "$MORTI_TOTP_ACCOUNT" ]]; then
        otp="$(totp-cli generate "$MORTI_TOTP_NAMESPACE" "$MORTI_TOTP_ACCOUNT" 2>/dev/null)"
    # Method 5: no valid TOTP config
    else
        _morti_log "ERROR" "No valid TOTP configuration found"
        return 1
    fi

    if [[ -z "$otp" || ${#otp} -lt 6 ]]; then
        _morti_log "ERROR" "Failed to generate OTP"
        return 1
    fi

    echo "$otp"
}

_morti_generate_otp_from_secret() {
    local secret="$1"
    local otp=""

    if command -v oathtool &>/dev/null; then
        otp="$(oathtool --totp --base32 "$secret" 2>/dev/null)"
    else
        otp="$(python3 -c "
import hmac, hashlib, struct, time, base64
key = base64.b32decode('$secret', casefold=True)
msg = struct.pack('>Q', int(time.time()) // 30)
h = hmac.new(key, msg, hashlib.sha1).digest()
o = h[-1] & 0x0F
code = (struct.unpack('>I', h[o:o+4])[0] & 0x7FFFFFFF) % 1000000
print(f'{code:06d}')
" 2>/dev/null)"
    fi

    echo "$otp"
}

_morti_otp_remaining_seconds() {
    echo $((30 - ($(date +%s) % 30)))
}

_morti_kill_existing() {
    local pid
    local pids=()

    # `morti stop` reaches this without loading the config, so the shutdown
    # window has to be validated here too
    _morti_sanitize_settings

    while IFS= read -r pid; do
        [[ -n "$pid" ]] && pids+=("$pid")
    done < <(_morti_list_managed_openconnect_pids)

    if (( ${#pids[@]} == 0 )); then
        pid="$(_morti_get_openconnect_pid)" || return 0
        pids=("$pid")
    fi

    _morti_log "INFO" "Terminating managed OpenConnect processes: ${pids[*]}"

    for pid in "${pids[@]}"; do
        if ps -p "$pid" >/dev/null 2>&1 && ! sudo kill -SIGINT "$pid" 2>/dev/null; then
            _morti_log "ERROR" "Failed to signal OpenConnect process $pid"
            return 1
        fi
    done

    # SIGINT makes OpenConnect run the vpnc-script disconnect hook, which is
    # what puts DNS and routes back. SIGKILL skips it, so wait for a clean exit
    # (up to MORTI_STOP_TIMEOUT) before escalating.
    local waited=0 alive
    while (( waited < MORTI_STOP_TIMEOUT * 2 )); do
        alive=0
        for pid in "${pids[@]}"; do
            if ps -p "$pid" >/dev/null 2>&1; then
                alive=1
                break
            fi
        done
        (( alive )) || break
        sleep 0.5
        (( waited += 1 ))
    done

    for pid in "${pids[@]}"; do
        if ps -p "$pid" >/dev/null 2>&1; then
            _morti_log "WARN" "OpenConnect $pid did not exit within ${MORTI_STOP_TIMEOUT}s — force-killing (its DNS/route cleanup is skipped)"
            if ! sudo kill -9 "$pid" 2>/dev/null; then
                _morti_log "ERROR" "Failed to force-kill OpenConnect process $pid"
                return 1
            fi
        fi
    done

    sleep 1

    for pid in "${pids[@]}"; do
        if ps -p "$pid" >/dev/null 2>&1; then
            _morti_log "ERROR" "OpenConnect process $pid is still running"
            return 1
        fi
    done

    rm -f "$_MORTI_OPENCONNECT_PIDFILE"
    _morti_log "INFO" "Managed OpenConnect processes terminated"
}

_morti_is_connected() {
    local pid
    pid="$(_morti_get_openconnect_pid)" || return 1

    # Check 1: OpenConnect process is running
    if ! ps -p "$pid" >/dev/null 2>&1; then
        return 1
    fi
    # Check 2: utun interface exists (VPN tunnel on macOS)
    if ! ifconfig | grep -q "utun"; then
        return 1
    fi
    # Check 3: Can reach a host through the tunnel (optional)
    if [[ -n "$MORTI_PING_HOST" ]]; then
        if ! ping -c 1 -W 2 "$MORTI_PING_HOST" &>/dev/null; then
            return 1
        fi
    fi
    return 0
}

_morti_connect_once() {
    _morti_load_config || return 1

    if [[ ! -x "$MORTI_OPENCONNECT_PATH" ]]; then
        _morti_log "ERROR" "OpenConnect binary not found or not executable: $MORTI_OPENCONNECT_PATH"
        return 1
    fi

    local vpn_password
    vpn_password="$(_morti_get_password)" || return 1

    local otp
    otp="$(_morti_generate_otp)" || return 1
    local otp_remaining
    otp_remaining="$(_morti_otp_remaining_seconds)"

    if (( _MORTI_DEBUG )); then
        _morti_log "DEBUG" "Generated OTP: $otp (${otp_remaining}s remaining)"
    else
        _morti_log "INFO" "Generated OTP: ${otp:0:2}**** (${otp_remaining}s remaining)"
    fi

    _morti_kill_existing || return 1

    # After the kill, so a still-running tunnel can neither lose its DNS nor
    # poison the baseline this session will restore to
    _morti_prepare_dns_for_connect

    # Ensure the server URL has https:// prefix
    local server_url="$MORTI_SERVER"
    [[ "$server_url" != https://* ]] && server_url="https://$server_url"

    _morti_log "INFO" "Connecting to $server_url as $MORTI_USERNAME ..."

    # Build optional flags
    local extra_flags=()
    [[ -n "$MORTI_SERVERCERT" ]] && extra_flags+=(--servercert "$MORTI_SERVERCERT")
    [[ -n "$MORTI_REALM"      ]] && extra_flags+=(--authgroup "$MORTI_REALM")
    [[ -n "$MORTI_EXTRA_ARGS" ]] && extra_flags+=(${(z)MORTI_EXTRA_ARGS})

    # ── Debug mode: foreground + verbose + tee to terminal ────────────────
    if (( _MORTI_DEBUG )); then
        _morti_log "DEBUG" "Running in debug mode (foreground, verbose)"
        _morti_log "DEBUG" "Command: sudo $MORTI_OPENCONNECT_PATH --protocol=fortinet -u $MORTI_USERNAME --passwd-on-stdin -v -v -v ${extra_flags[*]} $server_url"

        # Here-doc keeps stdin open as a real fd for the entire process.
        # Brace-group lets us pipe the combined output through tee.
        {
            sudo "$MORTI_OPENCONNECT_PATH" \
                --protocol=fortinet \
                -u "$MORTI_USERNAME" \
                --passwd-on-stdin \
                --pid-file "$_MORTI_OPENCONNECT_PIDFILE" \
                -v -v -v \
                ${extra_flags[@]} \
                "$server_url" <<MORTI_CREDS
$vpn_password
$otp
MORTI_CREDS
        } 2>&1 | tee -a "$MORTI_LOG_FILE"

        local rc=${pipestatus[1]:-$?}

        if [[ $rc -ne 0 ]]; then
            _morti_kill_existing >/dev/null 2>&1 || true
            _morti_log "ERROR" "VPN connection failed (exit code: $rc)"
            _morti_notify "VPN Failed ❌" "Could not connect to $MORTI_SERVER"
            return 1
        fi
        return 0
    fi

    # ── Normal mode: background + quiet ───────────────────────────────────
    # Here-doc feeds password (line 1) and OTP (line 2) to stdin.
    # This matches the proven pattern from the working colleague script.
    sudo "$MORTI_OPENCONNECT_PATH" \
        --protocol=fortinet \
        -u "$MORTI_USERNAME" \
        --passwd-on-stdin \
        --pid-file "$_MORTI_OPENCONNECT_PIDFILE" \
        --background \
        ${extra_flags[@]} \
        "$server_url" \
        >> "$MORTI_LOG_FILE" 2>&1 <<MORTI_CREDS
$vpn_password
$otp
MORTI_CREDS

    local rc=$?

    # Give it a moment to establish the tunnel
    sleep 3

    if [[ $rc -eq 0 ]] && _morti_is_connected; then
        _morti_record_vpn_dns
        _morti_log "INFO" "VPN connected successfully"
        _morti_notify "VPN Connected ✅" "Connected to $MORTI_SERVER"
        return 0
    else
        _morti_kill_existing >/dev/null 2>&1 || true
        _morti_log "ERROR" "VPN connection failed (exit code: $rc)"
        _morti_notify "VPN Failed ❌" "Could not connect to $MORTI_SERVER"
        return 1
    fi
}

_morti_connect_with_retry() {
    local attempt=1

    while (( attempt <= MORTI_MAX_RETRIES )); do
        _morti_log "INFO" "Connection attempt $attempt of $MORTI_MAX_RETRIES"

        if _morti_connect_once; then
            return 0
        fi

        if (( attempt < MORTI_MAX_RETRIES )); then
            _morti_log "WARN" "Retrying in ${MORTI_RETRY_DELAY}s ..."
            sleep "$MORTI_RETRY_DELAY"
        fi

        (( attempt++ ))
    done

    _morti_log "ERROR" "All $MORTI_MAX_RETRIES connection attempts failed"
    _morti_notify "VPN Error ❌" "All retry attempts exhausted"
    return 1
}

_morti_monitor() {
    # $$ in a forked background function is the parent shell's PID, so grab
    # the real process PID for pidfile ownership checks. Global (not local)
    # because zsh runs the EXIT trap after function locals are gone; the
    # monitor always runs in its own forked process, so nothing leaks.
    typeset -g self_pid=""
    zmodload zsh/system 2>/dev/null && self_pid="${sysparams[pid]}"

    # Clean up PID file on exit — but only if we still own it, so a
    # superseded monitor can't delete the active monitor's pidfile
    trap '
        trap - INT TERM HUP EXIT
        if [[ -z "$self_pid" || "$(cat "$_MORTI_MONITOR_PIDFILE" 2>/dev/null)" == "$self_pid" ]]; then
            rm -f "$_MORTI_MONITOR_PIDFILE"
        fi
        _morti_log "INFO" "Monitor exiting"
        exit 0
    ' INT TERM HUP EXIT

    _morti_log "INFO" "Starting connection monitor (interval: ${MORTI_MONITOR_INTERVAL}s)"
    _morti_notify "VPN Monitor 🔄" "Monitoring connection to $MORTI_SERVER"

    while true; do
        sleep "$MORTI_MONITOR_INTERVAL"

        # A missing pidfile means the user disconnected; a different PID in it
        # means another monitor took over. Either way: exit, never reconnect.
        if [[ ! -f "$_MORTI_MONITOR_PIDFILE" ]]; then
            _morti_log "INFO" "Monitor PID file removed — stopping monitor"
            return 0
        fi
        if [[ -n "$self_pid" && "$(<"$_MORTI_MONITOR_PIDFILE")" != "$self_pid" ]]; then
            _morti_log "INFO" "Another monitor has taken over — stopping this one"
            return 0
        fi

        if _morti_is_connected; then
            # Keep the pushed DNS list current: it is the evidence that tells a
            # later restore apart from DNS the user changed themselves
            _morti_record_vpn_dns
        else
            _morti_log "WARN" "Connection dropped — attempting reconnect ..."
            _morti_notify "VPN Reconnecting 🔄" "Connection lost. Reconnecting ..."
            _morti_connect_with_retry || {
                _morti_log "ERROR" "Monitor: reconnection failed — stopping monitor"
                return 1
            }
        fi
    done
}

_morti_stop_monitor() {
    [[ -f "$_MORTI_MONITOR_PIDFILE" ]] || return 0

    local monitor_pid
    monitor_pid="$(cat "$_MORTI_MONITOR_PIDFILE" 2>/dev/null)"
    if [[ "$monitor_pid" == <-> && "$monitor_pid" -gt 1 ]]; then
        # TERM the monitor FIRST so the signal is already pending when its
        # current sleep is killed — it runs its exit trap instead of looping
        # once more and possibly reconnecting
        kill "$monitor_pid" 2>/dev/null
        # Kill child processes (e.g. sleep, openconnect spawned by retries)
        pkill -P "$monitor_pid" 2>/dev/null
        # Also try process group kill as a fallback
        kill -- -"$monitor_pid" 2>/dev/null
        # Wait briefly, then force-kill any survivors
        sleep 1
        kill -9 "$monitor_pid" 2>/dev/null
        pkill -9 -P "$monitor_pid" 2>/dev/null
        _morti_log "INFO" "Monitor process ($monitor_pid) stopped"
    elif [[ -n "$monitor_pid" ]]; then
        _morti_log "WARN" "Ignoring invalid monitor PID file contents: $monitor_pid"
    fi
    rm -f "$_MORTI_MONITOR_PIDFILE"
}

_morti_stop() {
    # Kill the monitor FIRST so it doesn't see the tunnel drop and reconnect
    _morti_stop_monitor

    # Now kill OpenConnect
    if ! _morti_kill_existing; then
        _morti_log "ERROR" "VPN disconnect failed"
        _morti_notify "VPN Disconnect Failed ❌" "Could not stop managed OpenConnect session"
        return 1
    fi

    # Undo any VPN DNS servers left on the network services, whether OpenConnect
    # skipped its own cleanup or cleaned up the wrong service. This is also the
    # one moment where a blanked service can be attributed to the teardown.
    _morti_restore_dns --after-teardown
    (( $? == 2 )) && _morti_notify "VPN DNS ⚠️" "Could not restore DNS — run: morti dns-restore"

    _morti_log "INFO" "VPN disconnected"
    _morti_notify "VPN Disconnected 🔌" "OpenConnect VPN has been stopped"
}

_morti_status() {
    local openconnect_pid=""
    local connected=0

    openconnect_pid="$(_morti_get_openconnect_pid)" || true

    if _morti_is_connected; then
        connected=1
        # Cheap opportunity to keep the pushed DNS list current, which matters
        # for sessions with no monitor (morti debug)
        _morti_record_vpn_dns
        echo "\033[0;32m● VPN is CONNECTED\033[0m"
        echo "  Server  : ${MORTI_SERVER:-unknown}"
        echo "  PID     : ${openconnect_pid:-n/a}"
        echo "  Uptime  : $(ps -o etime= -p "$openconnect_pid" 2>/dev/null | xargs)"
    else
        echo "\033[0;31m○ VPN is DISCONNECTED\033[0m"
    fi

    if [[ -f "$_MORTI_MONITOR_PIDFILE" ]]; then
        local mpid
        mpid="$(cat "$_MORTI_MONITOR_PIDFILE" 2>/dev/null)"
        if [[ -n "$mpid" ]] && kill -0 "$mpid" 2>/dev/null; then
            echo "\033[0;32m● Monitor is RUNNING\033[0m (PID $mpid)"
        else
            echo "\033[0;33m○ Monitor PID file stale\033[0m — cleaning up"
            rm -f "$_MORTI_MONITOR_PIDFILE"
        fi
    else
        echo "\033[0;31m○ Monitor is NOT RUNNING\033[0m"
    fi

    local dns_leaks=""
    (( MORTI_RESTORE_DNS )) && dns_leaks="$(_morti_dns_leaks)"
    if [[ -n "$dns_leaks" ]]; then
        local svc current saved
        while IFS=$'\t' read -r svc current saved; do
            [[ -n "$svc" ]] || continue
            if (( connected )); then
                echo "\033[0;32m● DNS on '$svc'\033[0m: $current (from VPN, was: $saved)"
            else
                echo "\033[0;33m⚠ DNS on '$svc' still set to $current\033[0m (should be: $saved)"
                echo "  Fix with: morti dns-restore"
            fi
        done <<< "$dns_leaks"
    fi
}

_morti_setup() {
    if [[ -f "$MORTI_CONFIG_FILE" ]]; then
        _morti_log "WARN" "Config already exists at $MORTI_CONFIG_FILE"
        read -rq "?Overwrite? (y/N) " && echo || { echo; return 0; }
    fi

    cat > "$MORTI_CONFIG_FILE" <<'CONF'
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# OpenConnect VPN Configuration
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# ── Required ──────────────────────────────
MORTI_SERVER="vpn.example.com:443"
MORTI_USERNAME="your.username"
MORTI_PASSWORD="your-password"

# ── OTP / TOTP ────────────────────────────
# Option A: Base32 secret (used with oathtool / python fallback)
MORTI_TOTP_SECRET="JBSWY3DPEHPK3PXP"

# Option B: Custom command (takes priority over secret)
# MORTI_TOTP_CMD="totp-cli generate my-namespace my-account"

# Option C: totp-cli namespace/account (if using totp-cli without custom cmd)
# MORTI_TOTP_NAMESPACE="my-namespace"
# MORTI_TOTP_ACCOUNT="my-account"

# ── Optional ──────────────────────────────
# MORTI_SERVERCERT="pin-sha256:XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX="
# MORTI_REALM="your-realm"
# MORTI_PING_HOST="10.0.0.1"
# MORTI_EXTRA_ARGS="--no-dtls"
CONF

    chmod 600 "$MORTI_CONFIG_FILE"
    _morti_log "INFO" "Config created at $MORTI_CONFIG_FILE — edit it with your credentials"
    echo "  → nano $MORTI_CONFIG_FILE"
}

# ── Main Entry Point ─────────────────────────────────────────────────────────

morti() {
    case "${1:-connect}" in
        connect|up)
            _MORTI_DEBUG=0
            _morti_load_config || return 1
            # Stop any existing monitor so repeated connects never leave an
            # orphaned monitor behind that would reconnect after disconnect
            _morti_stop_monitor
            if _morti_connect_with_retry; then
                _morti_monitor &!
                echo $! > "$_MORTI_MONITOR_PIDFILE"
                _morti_log "INFO" "Background monitor started (PID $!)"
            else
                return 1
            fi
            ;;
        debug)
            _MORTI_DEBUG=1
            _morti_log "DEBUG" "━━━ Debug session started ━━━"
            _morti_load_config || { _MORTI_DEBUG=0; return 1; }
            # OpenConnect runs in the foreground here, so nothing else gets to
            # record the DNS it pushes — watch for it from the background
            _morti_watch_vpn_dns &!
            # Single attempt, foreground, no monitor — Ctrl-C to stop
            _morti_connect_once
            local rc=$?
            _MORTI_DEBUG=0
            return $rc
            ;;
        stop|down|disconnect)
            _morti_stop
            ;;
        reconnect|restart)
            _morti_stop
            sleep 2
            _MORTI_DEBUG=0
            _morti_load_config || return 1
            if _morti_connect_with_retry; then
                _morti_monitor &!
                echo $! > "$_MORTI_MONITOR_PIDFILE"
                _morti_log "INFO" "Background monitor started (PID $!)"
            else
                return 1
            fi
            ;;
        status)
            _morti_load_config >/dev/null 2>&1
            _morti_status
            ;;
        dns-restore|dns)
            if [[ ! -f "$_MORTI_DNS_BACKUP_FILE" ]]; then
                _morti_log "WARN" "No DNS snapshot yet ($_MORTI_DNS_BACKUP_FILE) — nothing to restore"
                return 1
            fi
            if _morti_is_connected; then
                _morti_log "WARN" "VPN is still connected — disconnect first, or the VPN DNS will just come back"
                return 1
            fi
            # An explicit request overrides MORTI_RESTORE_DNS=0: opting out of
            # the automatic restore is exactly why someone runs this by hand
            (( MORTI_RESTORE_DNS )) || \
                _morti_log "WARN" "MORTI_RESTORE_DNS=0 — restoring anyway because you asked for it"

            _morti_restore_dns --force --after-teardown
            case $? in
                0) _morti_log "INFO" "DNS restore complete" ;;
                2) _morti_log "ERROR" "DNS could not be restored — see the errors above"; return 1 ;;
                *) _morti_log "INFO" "Nothing to restore — DNS already matches the saved settings" ;;
            esac
            ;;
        logs)
            tail -f "$MORTI_LOG_FILE"
            ;;
        setup)
            _morti_setup
            ;;
        help|--help|-h)
            cat <<EOF
┌─────────────────────────────────────────────┐
│  morti — OpenConnect VPN Manager (Fortinet)    │
├─────────────────────────────────────────────┤
│  morti connect      Connect + auto-monitor     │
│  morti debug        Connect foreground verbose │
│  morti disconnect   Disconnect from VPN        │
│  morti reconnect    Restart the connection     │
│  morti status       Show connection status     │
│  morti logs         Tail the log file          │
│  morti dns-restore  Undo leftover VPN DNS      │
│  morti setup        Create config file         │
│  morti help         Show this help             │
├─────────────────────────────────────────────┤
│  Config : ~/.morti.conf                        │
│  Log    : ~/.morti.log                         │
└─────────────────────────────────────────────┘

  Debug mode runs OpenConnect in the foreground
  with -v -v -v so you see the full handshake.
  Press Ctrl-C to stop. No auto-retry or monitor.

  morti saves your DNS settings before connecting
  and restores them on disconnect, so VPN DNS
  servers never stay behind in System Settings.
EOF
            ;;
        *)
            _morti_log "ERROR" "Unknown command: $1  (try: morti help)"
            return 1
            ;;
    esac
}
