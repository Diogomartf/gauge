#!/bin/bash
# Manual tests for Keep awake on a real MacBook. They need you to close and open the lid, so they
# can't run in CI. Each one prints PASS, FAIL or INCONCLUSIVE with the evidence.
#
#   tests/keep-awake.sh status       what Gauge has set right now (no lid needed)
#   tests/keep-awake.sh stay-awake   lid closed with the override on: the Mac keeps running
#   tests/keep-awake.sh agents-end   agents go idle with the lid closed: the Mac sleeps (~11 min)
#   tests/keep-awake.sh quit         Gauge quits with the lid closed: the Mac sleeps
#   tests/keep-awake.sh crash        Gauge is killed (-9) with the lid closed: the watchdog sleeps it
#
# Before the lid tests: unplug any external display, and in Gauge turn on Keep awake and
# "Keep going with the lid closed". Run this from Terminal, not from inside Claude Code or Codex,
# since their own logs count as agent activity.
set -uo pipefail

APP="$HOME/Applications/Gauge.app"
HEARTBEAT="$HOME/Library/Application Support/Gauge/sleep-override"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/gauge-test.XXXXXX")
trap 'jobs -p | xargs kill 2>/dev/null; wait 2>/dev/null; rm -rf "$WORK"' EXIT

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
pass() { printf '\033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '\033[31mFAIL\033[0m %s\n' "$*"; FAILED=1; }
unsure() { printf '\033[33mINCONCLUSIVE\033[0m %s\n' "$*"; FAILED=1; }
FAILED=0

# --- probes ---------------------------------------------------------------------------------------

sleep_disabled() { pmset -g | awk '/SleepDisabled/ {print $2}'; }
# Capture first, then match: with pipefail, `cmd | grep -q` can fail on a match, since grep exits early
# and cmd dies writing to the closed pipe.
lid_closed() { [[ "$(ioreg -r -k AppleClamshellState -d 1)" == *'"AppleClamshellState" = Yes'* ]]; }
# Not AppleClamshellCausesSleep: macOS only refreshes it when the lid moves, so it goes stale.
lid_sleeps() { ! "$APP/Contents/MacOS/Gauge" --external-display; }
gauge_pid() { pgrep -x Gauge; }
watchdog_pid() { pgrep -f gauge-watchdog; }
has_assertion() { [[ "$(pmset -g assertions)" == *'named: "Gauge: Keep awake"'* ]]; }
rule_works() { sudo -n -l /usr/bin/pmset disablesleep 0 >/dev/null 2>&1; }
marker() { defaults read local.gauge sleepOverrideSet 2>/dev/null || echo 0; }

# Epoch of the first "Entering Sleep" in the power log at or after $1, or nothing.
first_sleep_after() {
    pmset -g log | grep -E '^[0-9-]+ [0-9:]+ [+-][0-9]+ Sleep ' | while read -r d t z _; do
        s=$(date -j -f "%Y-%m-%d %H:%M:%S %z" "$d $t $z" +%s 2>/dev/null) || continue
        if [ "$s" -ge "$1" ]; then echo "$s"; break; fi
    done
}

yesno() { "$@" && echo yes || echo no; }

# --- shared steps ---------------------------------------------------------------------------------

preflight() {
    local ok=1
    [ -n "$(gauge_pid)" ] || { echo "Gauge isn't running. Open $APP."; ok=0; }
    rule_works || { echo "The sudoers rule isn't installed: turn on \"Keep going with the lid closed\" once."; ok=0; }
    [ "$(sleep_disabled)" = 1 ] || { echo "Sleep isn't disabled: turn on Keep awake and \"Keep going with the lid closed\"."; ok=0; }
    [ -n "$(watchdog_pid)" ] || { echo "The watchdog isn't running, though it should be whenever sleep is disabled."; ok=0; }
    if ! lid_sleeps; then
        echo "An external display is connected, so closing the lid wouldn't sleep this Mac. Unplug it first."
        ok=0
    fi
    [ "$ok" = 1 ] || exit 2
}

wait_for_lid() {
    bold "Close the lid now. Open it after $1, then press Enter."
    read -r
}

relaunch() {
    [ -n "$(gauge_pid)" ] || { open "$APP"; echo "Reopened Gauge."; }
}

# Checks that sleep came back and the cleanup ran after $1 (epoch when the trigger fired).
expect_sleep_after() {
    local trigger=$1 within=$2 lid=$3 keep=${4:-} slept
    if [ "$lid" != closed ]; then
        unsure "the lid was open when it should have slept, so this run says nothing. Close it sooner."
        return
    fi
    slept=$(first_sleep_after "$trigger")
    if [ -z "$slept" ]; then
        fail "no sleep in the power log after $(date -r "$trigger" +%T)"
    elif [ $((slept - trigger)) -le "$within" ]; then
        pass "slept at $(date -r "$slept" +%T), $((slept - trigger))s after $(date -r "$trigger" +%T)"
    else
        fail "slept $((slept - trigger))s after $(date -r "$trigger" +%T), expected within ${within}s"
    fi
    [ -n "$keep" ] && return
    [ "$(sleep_disabled)" = 0 ] && pass "SleepDisabled is back to 0" || fail "SleepDisabled is still $(sleep_disabled)"
}

# --- tests ----------------------------------------------------------------------------------------

status() {
    echo "Gauge running:           $( [ -n "$(gauge_pid)" ] && echo "yes (pid $(gauge_pid))" || echo no)"
    echo "Keep awake assertion:    $(yesno has_assertion)"
    echo "SleepDisabled:           $(sleep_disabled)"
    echo "Sudoers rule works:      $(yesno rule_works)"
    echo "Watchdog running:        $( [ -n "$(watchdog_pid)" ] && echo "yes (pid $(watchdog_pid))" || echo no)"
    echo "Heartbeat file:          $( [ -f "$HEARTBEAT" ] && echo "pid $(cat "$HEARTBEAT"), touched $(( $(date +%s) - $(stat -f %m "$HEARTBEAT") ))s ago" || echo none)"
    echo "Crash marker:            $(marker)"
    echo "Lid closed:              $(yesno lid_closed)"
    echo "Closing the lid sleeps:  $(yesno lid_sleeps)"
    # Consistency: sleep disabled must always come with a watchdog and the marker.
    if [ "$(sleep_disabled)" = 1 ]; then
        [ -n "$(watchdog_pid)" ] && [ "$(marker)" = 1 ] && pass "sleep is off and both safety nets are armed" \
            || fail "sleep is off but the watchdog or the crash marker is missing"
    else
        [ -z "$(watchdog_pid)" ] && pass "sleep is on and no watchdog is left behind" \
            || fail "sleep is on but a watchdog is still running"
    fi
}

stay_awake() {
    preflight
    local log="$WORK/ticks"
    # One line per 5s: time and lid state. A gap means the Mac slept.
    ( while true; do echo "$(date +%s) $(lid_closed && echo closed || echo open)" >> "$log"; sleep 5; done ) &
    local start; start=$(date +%s)
    wait_for_lid "at least 3 minutes"
    kill %1 2>/dev/null; wait 2>/dev/null
    local closed gap
    closed=$(grep -c closed "$log")
    gap=$(awk 'NR > 1 && $1 - p > g {g = $1 - p} {p = $1} END {print g + 0}' "$log")
    if [ "$closed" -lt 24 ]; then
        unsure "the lid was closed for only about $((closed * 5))s; keep it closed for 3 minutes"
    elif [ "$gap" -le 15 ] && [ -z "$(first_sleep_after "$start")" ]; then
        pass "kept running for $((closed * 5))s with the lid closed (longest gap ${gap}s, no sleep logged)"
    else
        fail "the Mac slept: longest gap ${gap}s, sleep logged at $(date -r "$(first_sleep_after "$start")" +%T 2>/dev/null)"
    fi
}

agents_end() {
    preflight
    [ "$(defaults read local.gauge keepAwakeLastOption 2>/dev/null)" = agents ] \
        || { echo "Pick \"While agents work\" in Gauge first."; exit 2; }
    # A fake transcript message counts as Claude working. Gauge lets go 10 minutes after the newest
    # agent message (Claude) or log write (Codex), checking every 30s.
    FAKE="$HOME/.claude/projects/gauge-keep-awake-test"   # global: the EXIT trap runs outside this function
    mkdir -p "$FAKE"
    echo "{\"type\":\"user\",\"timestamp\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\"}" > "$FAKE/test.jsonl"
    trap 'rm -rf "$FAKE"; jobs -p | xargs kill 2>/dev/null; wait 2>/dev/null; rm -rf "$WORK"' EXIT
    local touched; touched=$(date +%s)
    echo "Make sure Claude Code and Codex are idle: real activity would keep it awake longer."
    # One line per 5s: time and lid state, to know whether the lid was closed when it should have slept.
    local ticks="$WORK/ticks"
    ( while true; do echo "$(date +%s) $(lid_closed && echo closed || echo open)" >> "$ticks"; sleep 5; done ) &
    # Every 30s, like Gauge, and through Gauge's own code: when an agent last worked. Sampled as it goes,
    # since an agent still busy when you're back would hide its earlier activity.
    local seen="$WORK/activity"
    ( while true; do "$APP/Contents/MacOS/Gauge" --agent-activity >> "$seen" 2>/dev/null; sleep 30; done ) &
    wait_for_lid "at least 12 minutes (it should sleep about 10-11 minutes from now)"
    local opened; opened=$(date +%s)
    kill %1 %2 2>/dev/null; wait 2>/dev/null

    # Other agents may have worked meanwhile, each pushing Gauge's deadline 10 minutes past their activity.
    # Follow the chain: only activity before the current deadline counts, since later activity (like
    # yours when you're back) came after Gauge had already let go.
    local deadline=$((touched + 600)) last="" t
    for t in $(sort -n -u "$seen" 2>/dev/null); do
        if [ "$t" -gt "$touched" ] && [ "$t" -le "$deadline" ]; then deadline=$((t + 600)); last=$t; fi
    done
    [ -n "$last" ] && echo "Another agent worked at $(date -r "$last" +%T), so Gauge was due to let go at $(date -r "$deadline" +%T)."

    if [ $((deadline + 60)) -gt "$opened" ]; then
        unsure "you opened the lid at $(date -r "$opened" +%T), before Gauge was due to let go ($(date -r "$deadline" +%T)). Stop other agents, or keep the lid closed longer."
        return
    fi
    local lid; lid=$(awk -v d="$deadline" '$1 <= d {s = $2} END {print s}' "$ticks")
    expect_sleep_after "$deadline" 60 "$lid" keep
    # Sleeping with the lid closed already shows the override was cleared. Its state now says nothing:
    # any agent activity since you're back (this test run from Claude Code, say) turns it on again.
    local by; by=$(pmset -g log | grep -E "^$(date -r "$deadline" +%Y-%m-%d).* Sleep .*Software Sleep pid=$(gauge_pid)'" | tail -1)
    [ -n "$by" ] && pass "Gauge put it to sleep (Software Sleep pid=$(gauge_pid))" \
        || echo "Note: the power log doesn't name Gauge as the one that put it to sleep."
}

quit_or_crash() {
    local signal=$1 within=$2
    preflight
    ( sleep 60
      lid_closed && echo closed > "$WORK/lid" || echo open > "$WORK/lid"
      date +%s > "$WORK/fired"
      pkill "$signal" -x Gauge ) &
    echo "Gauge will be sent $signal in 60 seconds."
    wait_for_lid "at least 3 minutes"
    [ -f "$WORK/fired" ] || { unsure "you opened the lid before Gauge was stopped"; return; }
    expect_sleep_after "$(cat "$WORK/fired")" "$within" "$(cat "$WORK/lid")"
    [ -z "$(watchdog_pid)" ] && pass "the watchdog exited" || fail "the watchdog is still running"
    if [ "$signal" = -9 ]; then
        echo "The crash marker stays set until Gauge launches again; it's cleared on relaunch."
    fi
    relaunch
}

case "${1:-}" in
    status) status ;;
    stay-awake) stay_awake ;;
    agents-end) agents_end ;;
    quit) quit_or_crash -TERM 15 ;;
    crash) quit_or_crash -9 30 ;;   # the watchdog checks every 15s, then waits 2s for powerd
    *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
exit "$FAILED"
