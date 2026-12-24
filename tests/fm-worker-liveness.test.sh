#!/usr/bin/env bash
# tests/fm-worker-liveness.test.sh - bin/fm-worker-liveness.sh and the sandbox
# clone leg of crew_worktree_written_since. The endpoint probe is a stand-in
# executable and `sbx` is a stub on PATH; everything else is real files.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

LIVE="$ROOT/bin/fm-worker-liveness.sh"
TMP_ROOT=$(fm_test_tmproot fm-worker-liveness-tests)

new_case() { # <name> -> dir with a probe stub (answers $FM_TEST_AGENT_STATE), an sbx stub and a crew-state stub
  local dir
  dir=$(make_case "$1")
  cat > "$dir/probe.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_TEST_AGENT_STATE:-dead}"
SH
  cat > "$dir/fakebin/sbx" <<'SH'
#!/usr/bin/env bash
# FM_TEST_SBX_LIST holds name[:status] words; the status defaults to running.
printf '%s\n' "$*" >> "$FM_HOME/sbx.log"
[ "$*" = ls ] || exit 0
sleep "${FM_TEST_SBX_DELAY:-0}"
printf 'SANDBOX   AGENT   STATUS   PORTS   WORKSPACE\n'
for e in ${FM_TEST_SBX_LIST:-}; do
  s=running; case "$e" in *:*) s=${e#*:} ;; esac
  printf '%s   claude   %s      /work/x\n' "${e%%:*}" "$s"
done
exit "${FM_TEST_SBX_RC:-0}"
SH
  cat > "$dir/fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/crew.log"
printf '%s\n' "${FM_TEST_CREW_STATE:-state: idle · source: pane}"
SH
  # Open captain holds are the words of FM_TEST_HELD; FM_TEST_HOLD_RC answers for the rest.
  cat > "$dir/fakebin/fm-captain-hold.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = open ] || exit 2
sleep "${FM_TEST_HOLD_DELAY:-0}"
case " ${FM_TEST_HELD:-} " in *" $2 "*) exit 0 ;; esac
exit "${FM_TEST_HOLD_RC:-1}"
SH
  # FM_TEST_NOW fixes the clock the sweep takes its starting worker from.
  cat > "$dir/fakebin/date" <<SH
#!/usr/bin/env bash
if [ "\$*" = +%s ] && [ -n "\${FM_TEST_NOW:-}" ]; then printf '%s\n' "\$FM_TEST_NOW"; exit 0; fi
exec "$(type -P date)" "\$@"
SH
  chmod +x "$dir/probe.sh" "$dir/fakebin/"*
  printf '%s\n' "$dir"
}

add_task() { # <dir> <id> [extra meta lines...]
  local dir=$1 id=$2; shift 2
  mkdir -p "$dir/wt-$id"
  { printf 'backend=tmux\nwindow=fm-%s\nworktree=%s\n' "$id" "$dir/wt-$id"; printf '%s\n' "$@"; } > "$dir/state/$id.meta"
}

live() { # <dir> [args...]
  local dir=$1; shift
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" \
    FM_WORKER_LIVENESS_STATE_BIN="$dir/probe.sh" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_LIVENESS_CAPTAIN_HOLD_BIN="$dir/fakebin/fm-captain-hold.sh" \
    bash "$LIVE" "$@"
}

# A time close to now at which a sweep over <count> workers starts at the one at <offset>.
now_at_offset() { # <count> <offset>
  local now; now=$(date +%s)
  printf '%s\n' "$((now - now % $1 + $2))"
}

age_file() { touch -d "@$(( $(date +%s) - $2 ))" "$1"; }

test_help_and_usage() {
  local dir out rc
  dir=$(new_case wl-help)
  out=$(live "$dir" --help) || fail "--help should exit 0"
  printf '%s\n' "$out" | grep -F 'usage:' >/dev/null || fail "no usage line"
  live "$dir" --bogus >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ] || fail "an unknown argument should exit 2, got $rc"
  FM_LIVENESS_ACTIVE_SECS=abc live "$dir" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ] || fail "a non-numeric bound should exit 2, got $rc"
  FM_LIVENESS_BUDGET=0 live "$dir" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ] || fail "a zero budget should exit 2, got $rc"
  pass "help, unknown argument and a bad bound are refused with usage"
}

test_alive_and_unproven_states_are_silent() {
  local dir out s
  dir=$(new_case wl-alive); add_task "$dir" t1
  for s in alive ambiguous unreadable unverified; do
    out=$(FM_TEST_AGENT_STATE=$s live "$dir") || fail "check failed for $s"
    [ -z "$out" ] || fail "state $s must stay silent, got: $out"
  done
  pass "only a dead or missing endpoint can raise; every other probe answer is silent"
}

test_dead_plain_worker_raises_once() {
  local dir out
  dir=$(new_case wl-dead); add_task "$dir" t1
  out=$(FM_TEST_AGENT_STATE=dead live "$dir") || fail "check failed"
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || fail "expected one alarm line: $out"
  printf '%s\n' "$out" | grep -F 'worker-liveness: t1 agent process gone' >/dev/null || fail "wrong alarm: $out"
  out=$(FM_TEST_AGENT_STATE=missing live "$dir" --task nope) || fail "check failed"
  [ -z "$out" ] || fail "--task for another id should be silent: $out"
  pass "a dead worker with no wait and no run raises one alarm line, and --task narrows it"
}

test_secondmate_and_remote_are_skipped() {
  local dir out
  dir=$(new_case wl-skip)
  add_task "$dir" mate kind=secondmate
  add_task "$dir" far remote_host=box
  out=$(FM_TEST_AGENT_STATE=dead live "$dir") || fail "check failed"
  [ -z "$out" ] || fail "a secondmate or remote task must not raise here: $out"
  pass "secondmates and remote tasks are left to their own liveness paths"
}

test_declared_wait_and_active_run_suppress_with_bound() {
  local dir out
  dir=$(new_case wl-wait); add_task "$dir" t1
  printf 'paused [at=1]: waiting on CI\n' > "$dir/state/t1.status"
  out=$(FM_TEST_AGENT_STATE=dead live "$dir") || fail "check failed"
  [ -z "$out" ] || fail "a fresh declared wait must suppress: $out"
  age_file "$dir/state/t1.status" 7200
  out=$(FM_TEST_AGENT_STATE=dead live "$dir") || fail "check failed"
  printf '%s\n' "$out" | grep -F 'worker-liveness: t1' >/dev/null || fail "a forgotten wait must resurface"
  : > "$dir/state/t1.status"
  out=$(FM_TEST_AGENT_STATE=dead FM_TEST_CREW_STATE='state: working · source: run-step · running ci' live "$dir") || fail "check failed"
  [ -z "$out" ] || fail "an active pipeline run must suppress: $out"
  out=$(FM_TEST_AGENT_STATE=dead FM_TEST_CREW_STATE='state: idle · source: pane' live "$dir" --explain) || fail "check failed"
  printf '%s\n' "$out" | grep -P '^t1\traise\t' >/dev/null || fail "explain should show the raise: $out"
  pass "a declared wait (bounded) or an active run keeps a pane-less worker from alarming"
}

test_sandboxed_worker() {
  local dir out
  dir=$(new_case wl-sbx)
  add_task "$dir" t1 sandbox=sbx sandbox_name=fm-t1-vm
  mkdir -p "$dir/state/t1.sbx-clone"
  # VM gone: raised.
  out=$(FM_TEST_AGENT_STATE=dead FM_TEST_SBX_LIST='' live "$dir") || fail "check failed"
  printf '%s\n' "$out" | grep -F 'is not listed' >/dev/null || fail "an unlisted VM must raise: $out"
  # VM listed, clone written now: accounted.
  : > "$dir/state/t1.sbx-clone/work.txt"
  out=$(FM_TEST_AGENT_STATE=dead FM_TEST_SBX_LIST='fm-t1-vm' live "$dir") || fail "check failed"
  [ -z "$out" ] || fail "a listed VM with a fresh clone write must stay silent: $out"
  out=$(FM_TEST_AGENT_STATE=dead FM_TEST_SBX_LIST='fm-t1-vm' live "$dir" --explain)
  printf '%s\n' "$out" | grep -P '^t1\taccounted\tsandboxed' >/dev/null || fail "explain should account for it: $out"
  # VM listed, everything old, no report: raised.
  age_file "$dir/state/t1.sbx-clone/work.txt" 7200; age_file "$dir/state/t1.sbx-clone" 7200
  out=$(FM_TEST_AGENT_STATE=dead FM_TEST_SBX_LIST='fm-t1-vm' live "$dir") || fail "check failed"
  printf '%s\n' "$out" | grep -F 'no clone write or report' >/dev/null || fail "a silent listed VM must raise: $out"
  # VM listed, clone quiet but a fresh status line: accounted.
  printf 'working [at=1]: x\n' > "$dir/state/t1.status"
  out=$(FM_TEST_AGENT_STATE=dead FM_TEST_SBX_LIST='fm-t1-vm' live "$dir") || fail "check failed"
  [ -z "$out" ] || fail "a recent status report must account for a listed VM: $out"
  pass "a sandboxed worker is accounted for only while its VM is listed and still active"
}

test_write_probe_sees_the_sbx_clone() {
  local case_dir anchor
  case_dir=$(new_case wl-probe); add_task "$case_dir" t1 sandbox=sbx sandbox_name=fm-t1-vm
  mkdir -p "$case_dir/state/t1.sbx-clone"
  anchor="$case_dir/anchor"; : > "$anchor"; age_file "$anchor" 60
  ( . "$ROOT/bin/fm-wake-lib.sh"; . "$ROOT/bin/fm-classify-lib.sh"
    crew_worktree_written_since t1 "$case_dir/state" "$anchor" ) \
    && fail "a quiet host worktree and quiet clone must read as no write"
  : > "$case_dir/state/t1.sbx-clone/edit.txt"
  ( . "$ROOT/bin/fm-wake-lib.sh"; . "$ROOT/bin/fm-classify-lib.sh"
    crew_worktree_written_since t1 "$case_dir/state" "$anchor" ) \
    || fail "a write inside the sandbox clone must count as write evidence"
  # A task that is not sandboxed ignores a stray clone directory.
  add_task "$case_dir" t2; mkdir -p "$case_dir/state/t2.sbx-clone"; : > "$case_dir/state/t2.sbx-clone/x"
  ( . "$ROOT/bin/fm-wake-lib.sh"; . "$ROOT/bin/fm-classify-lib.sh"
    crew_worktree_written_since t2 "$case_dir/state" "$anchor" ) \
    && fail "a non-sandboxed task must not read a stray clone directory"
  pass "the write probe counts the sandbox clone for sandboxed tasks only"
}

test_slow_run_read_does_not_suppress_other_alarms() {
  local dir out start
  dir=$(new_case wl-slow); add_task "$dir" slow; add_task "$dir" fast
  cat > "$dir/fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = slow ] && exec sleep 20
printf 'state: idle · source: pane\n'
SH
  start=$(date +%s)
  out=$(FM_TEST_AGENT_STATE=dead FM_LIVENESS_READ_TIMEOUT=1 live "$dir") || fail "check failed"
  [ $(( $(date +%s) - start )) -lt 10 ] || fail "the slow run read was not bounded"
  printf '%s\n' "$out" | grep -F 'worker-liveness: fast agent process gone' >/dev/null || fail "the other worker's alarm was lost: $out"
  if printf '%s\n' "$out" | grep -F 'worker-liveness: slow' >/dev/null; then fail "a timed-out read must not raise: $out"; fi
  out=$(FM_TEST_AGENT_STATE=dead FM_LIVENESS_READ_TIMEOUT=1 live "$dir" --task slow --explain) || fail "check failed"
  printf '%s\n' "$out" | grep -P '^slow\tsilent\t.*timed out' >/dev/null || fail "explain should show the timed-out read: $out"
  pass "a run read that times out stays silent for that worker and keeps the other workers' alarms"
}

test_many_slow_dead_workers_stay_inside_the_budget() {
  local dir out start took i
  dir=$(new_case wl-budget)
  add_task "$dir" a-fast
  for i in 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29; do
    add_task "$dir" "slow$i" sandbox=sbx "sandbox_name=vm$i"
  done
  cat > "$dir/fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in slow*) exec sleep 20 ;; esac
printf 'state: idle · source: pane\n'
SH
  start=$(date +%s)
  out=$(FM_TEST_SBX_LIST="$(printf 'vm%s ' 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29)" \
    FM_TEST_NOW=$(now_at_offset 21 0) FM_TEST_SBX_DELAY=3 FM_LIVENESS_READ_TIMEOUT=2 FM_LIVENESS_BUDGET=8 live "$dir" --explain) || fail "check failed"
  took=$(( $(date +%s) - start ))
  [ "$took" -le 11 ] || fail "20 slow dead workers took ${took}s against an 8s budget"
  printf '%s\n' "$out" | grep -P '^a-fast\traise\t' >/dev/null || fail "the judged worker was lost: $out"
  printf '%s\n' "$out" | grep -P '^slow10\tsilent\t.*timed out' >/dev/null || fail "the first slow read should time out: $out"
  printf '%s\n' "$out" | grep -P '^slow29\tsilent\tnot checked: .*budget' >/dev/null || fail "explain must say what was not checked: $out"
  [ "$(printf '%s\n' "$out" | grep -c -P '\traise\t')" -eq 1 ] || fail "an unchecked worker was reported dead: $out"
  [ "$(grep -cx ls "$dir/sbx.log")" -eq 1 ] || fail "the sandbox list must be read once: $(cat "$dir/sbx.log")"
  pass "slow dead workers share one budget and one sandbox list, and the unchecked are never raised"
}

test_sandbox_list_is_read_only_when_needed() {
  local dir out unread='worker-liveness: the sandbox list could not be read, so dead sandboxed workers were not checked'
  dir=$(new_case wl-list); add_task "$dir" plain; add_task "$dir" boxed sandbox=sbx sandbox_name=vm1
  FM_TEST_AGENT_STATE=alive live "$dir" >/dev/null || fail "check failed"
  live "$dir" --task plain >/dev/null || fail "check failed"
  [ ! -e "$dir/sbx.log" ] || fail "no dead sandboxed worker, yet sbx ran: $(cat "$dir/sbx.log")"
  out=$(FM_TEST_SBX_RC=1 live "$dir" --task boxed) || fail "check failed"
  [ "$out" = "$unread" ] || fail "a failed sandbox list should print only the fixed line: $out"
  out=$(FM_TEST_SBX_RC=1 FM_TEST_HELD=boxed live "$dir" --task boxed) || fail "check failed"
  [ -z "$out" ] || fail "a failed list says nothing about shelved work: $out"
  out=$(FM_TEST_SBX_DELAY=10 FM_LIVENESS_READ_TIMEOUT=1 live "$dir" --task boxed) || fail "check failed"
  [ -z "$out" ] || fail "a sandbox list that times out must stay silent: $out"
  out=$(FM_TEST_SBX_DELAY=10 FM_LIVENESS_READ_TIMEOUT=1 live "$dir" --explain) || fail "check failed"
  printf '%s\n' "$out" | grep -P '^boxed\tsilent\tnot checked' >/dev/null || fail "a hung list should read as not checked: $out"
  printf '%s\n' "$out" | grep -P '^plain\traise\t' >/dev/null || fail "a hung list must not hide the others: $out"
  pass "sbx ls runs only for a dead sandboxed worker, and only an outright failure prints the fixed line"
}

test_stopped_sandbox_is_never_read() {
  local dir out
  dir=$(new_case wl-stopped); add_task "$dir" t1 sandbox=sbx sandbox_name=vm1
  out=$(FM_TEST_SBX_LIST='vm1:stopped' live "$dir") || fail "check failed"
  printf '%s\n' "$out" | grep -F 'worker-liveness: t1 agent process gone (dead; sandbox VM vm1 listed (stopped)' >/dev/null || fail "a stopped sandbox must raise: $out"
  [ ! -e "$dir/crew.log" ] || fail "a stopped sandbox must get no crew-state read"
  [ "$(cat "$dir/sbx.log")" = ls ] || fail "only the list may be read: $(cat "$dir/sbx.log")"
  out=$(FM_TEST_SBX_LIST='vm1:starting' live "$dir") || fail "check failed"
  [ -z "$out" ] || fail "an undecided VM status proves nothing: $out"
  [ ! -e "$dir/crew.log" ] || fail "only a running sandbox may be read"
  # The same worker in a running sandbox is read, so the absence above is real.
  out=$(FM_TEST_SBX_LIST='vm1' FM_TEST_CREW_STATE='state: working · source: run-step · running ci' live "$dir") || fail "check failed"
  [ -z "$out" ] || fail "an active run in a running sandbox must suppress: $out"
  [ "$(cat "$dir/crew.log")" = t1 ] || fail "a running sandbox should be read once"
  pass "a stopped sandbox is raised without a crew-state read that could start it"
}

test_captain_hold_suppresses_at_any_age() {
  local dir out unread=$'t1\tsilent\tnot checked: the captain hold could not be read'
  dir=$(new_case wl-hold); add_task "$dir" t1; add_task "$dir" t2
  printf 'paused [at=1]: shelved\n' > "$dir/state/t1.status"; age_file "$dir/state/t1.status" 864000
  out=$(FM_TEST_HELD=t1 live "$dir") || fail "check failed"
  [ "$(printf '%s\n' "$out" | cut -d' ' -f2)" = t2 ] || fail "only the worker that is not held may raise: $out"
  out=$(FM_TEST_HELD=t1 live "$dir" --task t1 --explain) || fail "check failed"
  printf '%s\n' "$out" | grep -P '^t1\taccounted\t.*captain hold' >/dev/null || fail "explain should name the hold: $out"
  out=$(FM_TEST_HOLD_RC=2 live "$dir") || fail "check failed"
  [ -z "$out" ] || fail "an unreadable hold must stay silent: $out"
  out=$(FM_TEST_HOLD_RC=2 live "$dir" --task t1 --explain) || fail "check failed"
  [ "$out" = "$unread" ] || fail "explain should say the hold could not be read: $out"
  out=$(FM_TEST_HELD=t1 FM_TEST_HOLD_DELAY=10 FM_LIVENESS_READ_TIMEOUT=1 live "$dir" --task t1 --explain) || fail "check failed"
  [ "$out" = "$unread" ] || fail "a hung hold read must stay silent: $out"
  pass "an open captain hold accounts for a worker at any age, and an unreadable one stays silent"
}

test_hold_read_is_never_cut_short() {
  local dir out i
  dir=$(new_case wl-hold-late); add_task "$dir" t1 sandbox=sbx sandbox_name=vm1
  # Two rounds of hung probes and a slow list leave less than one full read.
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do add_task "$dir" "hung$i"; done
  cat > "$dir/probe.sh" <<'SH'
#!/usr/bin/env bash
case "$2" in *hung*) exec sleep 20 ;; esac
printf 'dead\n'
SH
  out=$(FM_TEST_HELD=t1 FM_TEST_HOLD_DELAY=1.5 FM_TEST_SBX_LIST='vm1:stopped' FM_TEST_SBX_DELAY=3.2 \
    FM_LIVENESS_READ_TIMEOUT=2 FM_LIVENESS_BUDGET=8 live "$dir" --explain) || fail "check failed"
  printf '%s\n' "$out" | grep -P '^t1\tsilent\tnot checked: .*budget' >/dev/null || fail "a hold read that no longer fits must leave the worker unchecked: $out"
  pass "a shelved worker is not raised because the budget had no room for its hold read"
}

test_review_parked_worker_is_accounted_for() {
  local dir out
  dir=$(new_case wl-park); add_task "$dir" t1; add_task "$dir" t2
  printf 'paused [at=1]: parked on review\n' > "$dir/state/t1.status"; age_file "$dir/state/t1.status" 864000
  : > "$dir/state/t1.review-park"
  out=$(live "$dir") || fail "check failed"
  [ "$(printf '%s\n' "$out" | cut -d' ' -f2)" = t2 ] || fail "only the worker that is not parked may raise: $out"
  out=$(live "$dir" --task t1 --explain) || fail "check failed"
  printf '%s\n' "$out" | grep -P '^t1\taccounted\t.*fm-park.sh' >/dev/null || fail "explain should name the park: $out"
  pass "a worker parked on review is accounted for at any age"
}

test_control_parked_worker_is_accounted_for_only_with_the_flag() {
  local dir out s want
  dir=$(new_case wl-control-park); add_task "$dir" t1; add_task "$dir" t2
  mkdir -p "$dir/config"
  printf 'parked_at=1 outcome=stopped\n' > "$dir/state/t1.control-parked"
  for s in dead missing; do
    rm -f "$dir/config/control-park-stale-bound"
    out=$(FM_TEST_AGENT_STATE=$s live "$dir") || fail "check failed"
    [ "$(printf '%s\n' "$out" | cut -d' ' -f2 | tr '\n' ' ')" = 't1 t2 ' ] || fail "without the flag a $s parked worker must still raise: $out"
    : > "$dir/config/control-park-stale-bound"
    out=$(FM_TEST_AGENT_STATE=$s live "$dir") || fail "check failed"
    want='t2 '; [ "$s" = dead ] || want='t1 t2 '
    [ "$(printf '%s\n' "$out" | cut -d' ' -f2 | tr '\n' ' ')" = "$want" ] || fail "with the flag, $s workers should raise for '$want' only: $out"
  done
  pass "a worker stopped by fm-control exit is accounted for only in a home with the flag and while its endpoint is still there"
}

test_slow_probes_do_not_use_up_the_budget() {
  local dir out i
  dir=$(new_case wl-probes); add_task "$dir" z-dead
  for i in 1 2 3 4 5 6; do add_task "$dir" "hung$i"; done
  cat > "$dir/probe.sh" <<'SH'
#!/usr/bin/env bash
case "$2" in *hung*) exec sleep 20 ;; esac
printf 'dead\n'
SH
  out=$(FM_TEST_NOW=$(now_at_offset 7 0) FM_LIVENESS_READ_TIMEOUT=2 FM_LIVENESS_BUDGET=8 live "$dir") || fail "check failed"
  [ "$(printf '%s\n' "$out" | cut -d' ' -f2)" = z-dead ] || fail "hung endpoints hid a dead worker: $out"
  pass "endpoints that hang do not keep a dead worker from being judged"
}

test_starting_worker_moves_between_sweeps() {
  local dir i first second
  dir=$(new_case wl-rotate)
  for i in 1 2 3 4 5 6 7 8 9; do add_task "$dir" "w$i"; done
  cat > "$dir/probe.sh" <<'SH'
#!/usr/bin/env bash
sleep 2.2
printf 'dead\n'
SH
  cat > "$dir/fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
sleep 2.2
printf 'state: idle · source: pane\n'
SH
  first=$(FM_TEST_NOW=$(now_at_offset 9 0) FM_TEST_HOLD_DELAY=2.2 FM_LIVENESS_READ_TIMEOUT=3 FM_LIVENESS_BUDGET=12 live "$dir") || fail "check failed"
  second=$(FM_TEST_NOW=$(now_at_offset 9 1) FM_TEST_HOLD_DELAY=2.2 FM_LIVENESS_READ_TIMEOUT=3 FM_LIVENESS_BUDGET=12 live "$dir") || fail "check failed"
  [ "$(printf '%s\n' "$first" | cut -d' ' -f2 | tr '\n' ' ')" = 'w1 w2 w3 w4 w5 w6 w7 w8 ' ] || fail "the first sweep should leave out w9 only: $first"
  [ "$(printf '%s\n' "$second" | cut -d' ' -f2 | tr '\n' ' ')" = 'w2 w3 w4 w5 w6 w7 w8 w9 ' ] || fail "the next sweep should leave out w1 only: $second"
  pass "a sweep that runs out of budget leaves out a different worker each time, in the same printed order"
}

test_read_timeout_is_cut_to_fit_the_budget() {
  local dir out
  dir=$(new_case wl-cap); add_task "$dir" t1
  out=$(FM_CHECK_TIMEOUT=9 live "$dir") || fail "check failed"
  printf '%s\n' "$out" | grep -F 'worker-liveness: t1 agent process gone' >/dev/null || fail "a small check timeout silenced a dead worker: $out"
  out=$(FM_LIVENESS_READ_TIMEOUT=60 live "$dir") || fail "check failed"
  printf '%s\n' "$out" | grep -F 'worker-liveness: t1 agent process gone' >/dev/null || fail "a read timeout above the budget silenced a dead worker: $out"
  pass "a read timeout too long for the budget is cut, so a dead worker still raises"
}

test_each_clone_walk_has_its_own_bound() {
  local dir out walk
  dir=$(new_case wl-walks); add_task "$dir" t1 sandbox=sbx sandbox_name=vm1
  mkdir -p "$dir/state/t1.sbx-clone"
  cat > "$dir/fakebin/find" <<'SH'
#!/usr/bin/env bash
case "$1" in *"${FM_TEST_HUNG_WALK:-/none}") exec sleep 20 ;; esac
sleep "${FM_TEST_WALK_DELAY:-0}"
SH
  chmod +x "$dir/fakebin/find"
  out=$(FM_TEST_SBX_LIST=vm1 FM_TEST_WALK_DELAY=2.3 FM_LIVENESS_READ_TIMEOUT=4 FM_LIVENESS_BUDGET=16 live "$dir") || fail "check failed"
  printf '%s\n' "$out" | grep -F 'no clone write or report' >/dev/null || fail "two finished walks read as cut short: $out"
  for walk in wt-t1 t1.sbx-clone; do
    out=$(FM_TEST_SBX_LIST=vm1 FM_TEST_HUNG_WALK=$walk FM_LIVENESS_READ_TIMEOUT=2 live "$dir" --explain) || fail "check failed"
    printf '%s\n' "$out" | grep -P '^t1\tsilent\t.*ran out of time' >/dev/null || fail "a walk of $walk that was cut short proves nothing: $out"
  done
  pass "two walks that both finish prove no write, and either one cut short proves nothing"
}

test_unchanged_workers_print_the_same_lines() {
  local dir first second list='vm1:stopped vm2'
  dir=$(new_case wl-same)
  add_task "$dir" t1 sandbox=sbx sandbox_name=vm1
  add_task "$dir" t2 sandbox=sbx sandbox_name=vm2
  add_task "$dir" t3; add_task "$dir" t4
  # Reads finish out of order and at a different speed on the second run.
  cat > "$dir/fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
[ "$1" != "${FM_TEST_SLOW:-}" ] || sleep 1
printf 'state: idle · source: pane\n'
SH
  first=$(FM_TEST_SLOW=t2 FM_TEST_SBX_LIST=$list live "$dir") || fail "check failed"
  second=$(FM_TEST_SLOW=t3 FM_TEST_SBX_DELAY=1 FM_TEST_SBX_LIST=$list live "$dir") || fail "check failed"
  [ "$(printf '%s\n' "$first" | cut -d' ' -f2 | tr '\n' ' ')" = 't1 t2 t3 t4 ' ] || fail "expected all four in order: $first"
  [ "$first" = "$second" ] || fail "unchanged workers printed different lines: $first / $second"
  pass "two runs over unchanged workers print the same lines in the same order"
}

test_help_and_usage
test_alive_and_unproven_states_are_silent
test_dead_plain_worker_raises_once
test_secondmate_and_remote_are_skipped
test_declared_wait_and_active_run_suppress_with_bound
test_sandboxed_worker
test_write_probe_sees_the_sbx_clone
test_slow_run_read_does_not_suppress_other_alarms
test_many_slow_dead_workers_stay_inside_the_budget
test_sandbox_list_is_read_only_when_needed
test_stopped_sandbox_is_never_read
test_captain_hold_suppresses_at_any_age
test_hold_read_is_never_cut_short
test_review_parked_worker_is_accounted_for
test_control_parked_worker_is_accounted_for_only_with_the_flag
test_slow_probes_do_not_use_up_the_budget
test_starting_worker_moves_between_sweeps
test_read_timeout_is_cut_to_fit_the_budget
test_each_clone_walk_has_its_own_bound
test_unchanged_workers_print_the_same_lines
