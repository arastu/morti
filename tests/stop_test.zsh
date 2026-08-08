#!/bin/zsh
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# tests/stop_test.zsh — shutdown tests for _morti_kill_existing
#
#   zsh tests/stop_test.zsh
#
# ps, sudo and kill are stubbed around a fake OpenConnect process, so no real
# process is ever signalled. Verifies that SIGINT gets a grace period (that is
# what lets OpenConnect restore DNS and routes) and that SIGKILL only follows
# once MORTI_STOP_TIMEOUT has passed.
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

MORTI_ROOT="${0:A:h:h}"
TESTDIR="$(mktemp -d "${TMPDIR:-/tmp}/morti-stop-test.XXXXXX")"
trap 'rm -rf "$TESTDIR"' EXIT

FAKE_PID=4242
ALIVE="$TESTDIR/alive"     # holds the number of ps checks the fake process survives
SIGNALS="$TESTDIR/signals"

ps() {
    # only the "-p <pid>" liveness probe matters here
    if [[ "$1" == "-p" ]]; then
        local remaining; remaining="$(cat "$ALIVE" 2>/dev/null || echo 0)"
        (( remaining <= 0 )) && return 1
        echo $(( remaining - 1 )) > "$ALIVE"
        echo "  $2 openconnect"
        return 0
    fi
    return 1
}

sudo() { "$@"; }
kill() { echo "$1 $2" >> "$SIGNALS"; return 0; }

MORTI_LOG_FILE="$TESTDIR/morti.log"
source "$MORTI_ROOT/morti.sh"
_MORTI_OPENCONNECT_PIDFILE="$TESTDIR/openconnect.pid"
_morti_list_managed_openconnect_pids() { echo "$FAKE_PID"; }
_morti_notify() { return 0; }

pass=0 fail=0
check() {
    if [[ "$2" == "$3" ]]; then
        print "  ✅ $1"; (( pass++ ))
    else
        print "  ❌ $1\n     expected: [$2]\n     actual:   [$3]"; (( fail++ ))
    fi
}

print "\n1. process that exits on SIGINT is never force-killed"
echo 2 > "$ALIVE"          # survives two probes, then exits — well inside the window
: > "$SIGNALS"; : > "$MORTI_LOG_FILE"
echo "$FAKE_PID" > "$_MORTI_OPENCONNECT_PIDFILE"
MORTI_STOP_TIMEOUT=5 _morti_kill_existing >/dev/null
check "SIGINT sent"        "1" "$(grep -c -- '-SIGINT 4242' "$SIGNALS")"
check "no SIGKILL"         "0" "$(grep -c -- '-9 4242' "$SIGNALS")"
check "no force-kill warn" "0" "$(grep -c 'force-killing' "$MORTI_LOG_FILE")"
check "pidfile removed"    "0" "$([[ -f "$_MORTI_OPENCONNECT_PIDFILE" ]] && echo 1 || echo 0)"

print "\n2. a hung process is force-killed only after the timeout"
echo 9999 > "$ALIVE"       # never exits on its own
: > "$SIGNALS"; : > "$MORTI_LOG_FILE"
echo "$FAKE_PID" > "$_MORTI_OPENCONNECT_PIDFILE"
start=$SECONDS
MORTI_STOP_TIMEOUT=1 _morti_kill_existing >/dev/null
elapsed=$(( SECONDS - start ))
check "SIGINT first"        "1" "$(grep -c -- '-SIGINT 4242' "$SIGNALS")"
check "SIGKILL after wait"  "1" "$(grep -c -- '-9 4242' "$SIGNALS")"
check "warned about skipped cleanup" "1" "$(grep -c 'force-killing' "$MORTI_LOG_FILE")"
check "waited the full timeout" "1" "$(( elapsed >= 1 ))"

print "\n3. the grace period is not spent when there is nothing to kill"
_morti_list_managed_openconnect_pids() { : }
rm -f "$_MORTI_OPENCONNECT_PIDFILE"
: > "$SIGNALS"
MORTI_STOP_TIMEOUT=30 _morti_kill_existing >/dev/null
check "no signals sent" "" "$(cat "$SIGNALS")"

print "\n───────────────────────────────\n  $pass passed, $fail failed\n"
(( fail == 0 ))
