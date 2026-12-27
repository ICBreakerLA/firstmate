#!/usr/bin/env bash
# Behavior tests for how often the watcher repeats itself (bin/fm-watch.sh): a
# custom check's own declared minimum interval, and the backoff between
# repeated wedge escalations (R4 in bin/fm-wake-triage-lib.sh). Shared fixtures live in
# tests/watch-triage-helpers.sh.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-repeat-cadence-tests)

# A registered silent check that logs one line per run. <declaration> is the
# text placed in its opening comment block, or empty for none.
write_check() {  # <case-dir> <id> <declaration>
  local dir=$1 id=$2 declaration=$3 check="$1/state/$2.check.sh"
  {
    printf '#!/usr/bin/env bash\n# A silent probe.\n'
    [ -z "$declaration" ] || printf '%s\n' "$declaration"
    printf 'printf "run\\n" >> "%s"\n' "$dir/$id.runs"
  } > "$check"
  chmod 0700 "$check"
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null \
    || fail "could not register check $id"
}

runs() {  # <case-dir> <id>
  if [ -f "$1/$2.runs" ]; then grep -c . "$1/$2.runs"; else printf '0\n'; fi
}

# Run the watcher until the undeclared control check has run <count> more times,
# so every assertion about another check is made after that many real sweeps.
sweep() {  # <case-dir> <count>
  local dir=$1 target pid i=0
  target=$(( $(runs "$dir" control) + $2 ))
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  while [ "$(runs "$dir" control)" -lt "$target" ] && [ "$i" -lt 600 ]; do
    kill -0 "$pid" 2>/dev/null || fail "the watcher stopped mid-sweep: $(cat "$dir/watch.out" "$dir/watch.err")"
    sleep 0.1
    i=$((i + 1))
  done
  reap "$pid"
  [ "$(runs "$dir" control)" -ge "$target" ] || fail "the control check did not keep the sweep cadence"
}

test_check_declares_its_own_minimum_interval() {
  local dir marker
  dir=$(make_case check-interval); mkdir -p "$dir/config"
  # Checks run in name order, so "control" always runs before the "slow" ones.
  write_check "$dir" control ''
  write_check "$dir" slow '# fm-check-interval: 3600'
  write_check "$dir" slow-invalid '# fm-check-interval: 1h'
  marker="$dir/state/.check-last-run-slow"

  sweep "$dir" 4
  [ "$(runs "$dir" slow)" -eq 1 ] || fail "a declared 3600s check ran $(runs "$dir" slow) times across four sweeps"
  [ "$(runs "$dir" slow-invalid)" -ge 3 ] || fail "an invalid declaration did not fall back to the sweep cadence"
  [ ! -e "$dir/state/.check-last-run-control" ] || fail "an undeclared check was given a run marker"
  ! grep -q rejected "$dir/watch.out" || fail "a skipped check was reported as rejected: $(cat "$dir/watch.out")"

  set_mtime "$(( $(date +%s) - 3700 ))" "$dir/state/slow.check.sh"
  set_mtime "$(( $(date +%s) - 3601 ))" "$marker"
  sweep "$dir" 3
  [ "$(runs "$dir" slow)" -eq 2 ] || fail "an elapsed interval did not run the check exactly once more (got $(runs "$dir" slow))"

  set_mtime "$(( $(date +%s) - 60 ))" "$marker"
  write_check "$dir" slow '# fm-check-interval: 7200'
  sweep "$dir" 3
  [ "$(runs "$dir" slow)" -eq 3 ] || fail "an edited check was not due at once, then held (got $(runs "$dir" slow))"
  pass "a check's declared minimum interval skips early sweeps, elapses, resets on an edit, and is ignored when invalid"
}

# One watcher run over an idle, undeclared, provably-working pane whose wedge
# timer has expired. Prints "escalated" when it woke, "quiet" when it did not.
escalation_round() {  # <case-dir> [env...]
  local dir=$1 pid key
  shift
  key=$(watch_window_key test:fm-wedge)
  printf '%s\n' "$(( $(date +%s) - 500 ))" > "$dir/state/.stale-since-$key"
  env PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-wedge FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: working · source: run-step · ci running' \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_WATCH_HANDLING_SUCCESSOR=1 FM_GATE_PARK_SECS=0 \
    FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$@" "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  if wait_poll_cycle "$dir/state" "$pid"; then
    reap "$pid"
    [ ! -s "$dir/watch.out" ] || fail "a live watcher printed a wake: $(cat "$dir/watch.out")"
    printf 'quiet\n'
  else
    wait "$pid" 2>/dev/null || true
    grep -q 'possible wedge' "$dir/watch.out" \
      || fail "the watcher stopped without an escalation: $(cat "$dir/watch.out" "$dir/watch.err")"
    printf 'escalated\n'
  fi
}

# Make the standing backoff look elapsed without changing its interval.
expire_backoff() {  # <marker>
  local interval sig
  { read -r interval _; IFS= read -r sig; } < "$1"
  printf '%s %s\n%s\n' "$interval" "$(( $(date +%s) - 1 ))" "$sig" > "$1"
}

test_repeat_wedge_escalations_back_off() {
  local dir marker key r
  dir=$(wedge_threshold_fixture wedge-backoff 'working: still compiling' 0 500)
  key=$(watch_window_key test:fm-wedge); marker="$dir/state/.wedge-backoff-$key"

  r=$(escalation_round "$dir"); [ "$r" = escalated ] || fail "the first escalation was delayed"
  [ "$(awk 'NR == 1 { print $1 }' "$marker" 2>/dev/null)" = 240 ] || fail "the live escalation wrote no backoff marker"
  r=$(escalation_round "$dir"); [ "$r" = quiet ] || fail "a repeat inside the gap escalated: $(cat "$dir/watch.out")"
  [ "$(cat "$dir/state/.wedge-escalations-$key")" = 1 ] || fail "a suppressed repeat advanced the escalation count"
  grep -q 'stale wedge R4 suppress' "$dir/state/wake-triage.log" || fail "the suppressed repeat was not logged"

  expire_backoff "$marker"
  r=$(escalation_round "$dir"); [ "$r" = escalated ] || fail "an elapsed gap did not escalate again"
  grep -q 'escalation 2' "$dir/watch.out" || fail "the repeat was not escalation 2: $(cat "$dir/watch.out")"
  [ "$(awk 'NR == 1 { print $1 }' "$marker")" = 480 ] || fail "the gap did not double"

  printf 'working: a new step\n' >> "$dir/state/wedge.status"
  printf '%s' "$(seen_sig "$dir/state/wedge.status")" > "$dir/state/.seen-wedge_status"
  r=$(escalation_round "$dir"); [ "$r" = escalated ] || fail "a new status line did not reset the backoff"
  [ "$(awk 'NR == 1 { print $1 }' "$marker")" = 240 ] || fail "the reset did not restore the base gap"
  pass "a wedge escalation writes its backoff marker on the live path, suppresses and doubles repeats, and resets on new status"
}

test_guard_noted_escalation_is_not_held_as_a_repeat() {
  local dir marker guard
  dir=$(wedge_threshold_fixture wedge-backoff-guard 'working: still compiling' 0 500)
  marker="$dir/state/.wedge-backoff-$(watch_window_key test:fm-wedge)"
  [ "$(escalation_round "$dir")" = escalated ] || fail "the first escalation did not fire"
  [ -e "$marker" ] || fail "fixture: no backoff stands, so a bypass would prove nothing"
  guard="$dir/ticket"
  printf '#!/bin/sh\nprintf "%%s\\n" %s\n' "'{\"name\":\"ticket\",\"status\":\"CRITICAL\",\"recommendation\":\"held by a live job\"}'" > "$guard"
  chmod 0755 "$guard"
  printf '%s\n' "$guard" > "$dir/config/wedge-evidence-guards"
  chmod 0600 "$dir/config/wedge-evidence-guards"
  [ "$(escalation_round "$dir" FM_WEDGE_GUARD_DEFER_MAX=0)" = escalated ] \
    || fail "an escalation naming a CRITICAL guard was held inside the backoff gap"
  grep -q 'guard ticket still reports CRITICAL' "$dir/watch.out" || fail "the escalation did not name the guard: $(cat "$dir/watch.out")"
  pass "an escalation carrying a guard note bypasses the repeat backoff"
}

test_wedge_backoff_keeps_the_escalation_cap() {
  local dir key
  dir=$(wedge_threshold_fixture wedge-backoff-cap 'working: still compiling' 0 500)
  key=$(watch_window_key test:fm-wedge)
  [ "$(escalation_round "$dir" FM_WEDGE_MAX_ESCALATIONS=2)" = escalated ] || fail "the first escalation did not fire"
  [ "$(escalation_round "$dir" FM_WEDGE_MAX_ESCALATIONS=2)" = quiet ] || fail "a repeat inside the gap reached the cap early"
  expire_backoff "$dir/state/.wedge-backoff-$key"
  [ "$(escalation_round "$dir" FM_WEDGE_MAX_ESCALATIONS=2)" = escalated ] || fail "the capped escalation did not fire"
  grep -q PERMANENTLY-WEDGED "$dir/watch.out" || fail "the second delivered escalation was not the terminal one: $(cat "$dir/watch.out")"
  [ -e "$dir/state/.wedge-permanent-$key" ] || fail "the cap left no marker"
  [ ! -e "$dir/state/.wedge-backoff-$key" ] || fail "the ended episode kept its backoff"
  [ "$(escalation_round "$dir" FM_WEDGE_MAX_ESCALATIONS=2)" = quiet ] || fail "a capped window escalated again"
  pass "FM_WEDGE_MAX_ESCALATIONS still fires at its count of delivered escalations and then stays silent"
}

fm_test_run \
  test_check_declares_its_own_minimum_interval \
  test_repeat_wedge_escalations_back_off \
  test_guard_noted_escalation_is_not_held_as_a_repeat \
  test_wedge_backoff_keeps_the_escalation_cap
