# shellcheck shell=bash
# bin/fm-wake-triage-lib.sh - deterministic wake triage for bin/fm-watch.sh.
#
# Sourced by fm-watch.sh after the push-transition lib; it provides no standalone
# entry point. Every decision is bash: no model reads a wake and decides it.
#
# The always-on rules (Step 2) cut the benign majority of stale: rechecks the
# watcher currently re-alarms for a task that is finished, closed, paused, or
# waiting on the captain:
#   R1  never emit a stale: for a task with no state/<task>.meta (torn down).
#       The backbone is meta-backed (recorded_windows), so this guards the
#       teardown race - a meta removed between the window listing and the emit.
#   R2  a stale: for a task standing in a declared wait backs off
#       exponentially: the next allow is after double the previous gap, starting
#       at the current gap and capped at 2 hours (7200s). Standing in a wait is
#       the supervisor's declared-wait read for a pause (status_declared_wait_line,
#       so a resolved line answering an unrelated decision does not retract it),
#       or a status outcome that stands as the newest unretracted event (a
#       captain-held / done / needs-decision / blocked / failed line, even when a
#       later resolved line answered some other key). A new status line or a
#       changed endpoint (window key) resets the backoff. State:
#         state/.wake-backoff-<task>      "<interval> <next-allowed> <key>"
#         state/.wake-backoff-sig-<task>  the latest status line it was set for
#   R3  a repeated identical check: result for the same key adds no new wake.
#       State: state/.wake-check-seen-<sanitized-key> holds the last reason.
#   R4  a repeated "possible wedge" stale: for a worker that is NOT in a
#       declared wait backs off on R2's schedule: the first escalation of an
#       episode is never delayed, the second is allowed one gap later, and the
#       gap then doubles up to 2 hours. A new status line or the end of the
#       wedge episode resets it. A suppressed repeat does not advance the
#       escalation count, so FM_WEDGE_MAX_ESCALATIONS still counts wakes.
#       An escalation that carries new evidence (a guard note) is not a repeat
#       and is never held.
#       State: state/.wedge-backoff-<window-key>, "<interval> <next-allowed>"
#       then the latest status line it was set for.
#
# The opt-in batching (Step 3) is inert unless FM_WAKE_BATCH_SECS > 0 (env) or
# the file config/wake-batch-secs names a positive number; default 0 = off. It
# is a no-op on the emit path when off, so turning it off leaves behaviour
# unchanged. When on, a non-urgent wake (a stale: for a declared-wait task - the
# R2 class) is held in state/.wake-batch instead of emitted; an urgent wake
# flushes the held rows with it, and the watcher emits one batch wake when the
# window has elapsed since the first hold.
#
# Every suppression and hold is logged to state/wake-triage.log as one line
# "<time> <kind> <task> <rule> <action>" so a wrongly dropped wake is visible.
# The file is size-capped.

# Resolve the triage state paths and the batch window at watcher start. The
# paths are derived from $STATE on every call (not cached from a prior init) so a
# re-init against a different state dir - as the tests do per case - points at
# the right home rather than the last init's.
wake_triage_init() {
  WAKE_TRIAGE_LOG="$STATE/wake-triage.log"
  WAKE_TRIAGE_LOG_MAX_BYTES=${FM_WAKE_TRIAGE_LOG_MAX_BYTES:-262144}
  WAKE_BATCH_FILE="$STATE/.wake-batch"
  WAKE_BATCH_SINCE="$STATE/.wake-batch-since"
  WAKE_BATCH_SECS=0
  if [ -n "${FM_WAKE_BATCH_SECS:-}" ]; then
    case "$FM_WAKE_BATCH_SECS" in *[!0-9]*|'') : ;; *) WAKE_BATCH_SECS=$FM_WAKE_BATCH_SECS ;; esac
  elif [ -f "$CONFIG/wake-batch-secs" ]; then
    WAKE_BATCH_SECS=$(tr -cd '0-9' < "$CONFIG/wake-batch-secs" 2>/dev/null || true)
  fi
  case "${WAKE_BATCH_SECS:-0}" in *[!0-9]*|'') WAKE_BATCH_SECS=0 ;; esac
  # shellcheck disable=SC2034 # Read by wake() in fm-push-transition-lib.sh, analyzed file by file.
  if wake_triage_batch_on; then FM_WAKE_TRIAGE_BATCH_ON=1; else FM_WAKE_TRIAGE_BATCH_ON=0; fi
}

# 0 when batching is enabled (a positive window is configured).
wake_triage_batch_on() {
  [ "${WAKE_BATCH_SECS:-0}" -gt 0 ] 2>/dev/null
}

# Log one triage decision. <kind> <task> <rule> <action>; a missing/blank task
# is recorded as "?". Never fails the caller.
wake_triage_log() {
  local kind=${1:-?} task=${2:-?} rule=${3:-?} action=${4:-?}
  printf '[%s] %s %s %s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$kind" "$task" "$rule" "$action" \
    >> "$WAKE_TRIAGE_LOG" 2>/dev/null || return 0
  local size
  size=$(wc -c < "$WAKE_TRIAGE_LOG" 2>/dev/null || echo 0)
  case "$size" in ''|*[!0-9]*) size=0 ;; esac
  if [ "$size" -gt "$WAKE_TRIAGE_LOG_MAX_BYTES" ]; then
    local keep tmp
    keep=$(( WAKE_TRIAGE_LOG_MAX_BYTES / 2 ))
    tmp="${WAKE_TRIAGE_LOG}.cap"
    if tail -c "$keep" "$WAKE_TRIAGE_LOG" > "$tmp" 2>/dev/null; then
      mv -f "$tmp" "$WAKE_TRIAGE_LOG" 2>/dev/null || rm -f "$tmp"
    else
      rm -f "$tmp"
    fi
  fi
  return 0
}

# R2 predicate: 0 iff <status-file> is a declared wait, read in two parts.
# First the shared declared-wait reader the supervisor routes on
# (status_declared_wait_line: a pause kept across a resolved line for another
# phase key, or a captain-held line while it is the latest event). Then a
# status outcome
# (captain-held / done / needs-decision / blocked / failed, or a legacy captain
# token) that is still the newest unretracted event - read past a trailing
# resolved line that answered an unrelated, older decision, because firstmate's
# answer to a different key is not the worker's state. The outcome check also
# covers a captain-held line: the shared reader retracts it behind any later
# event, so an answer for another key must not hide the hold. A blank or absent
# log is not a declared wait.
wake_triage_declared_wait() {
  local f=$1 last
  last=$(status_declared_wait_line "$f" 2>/dev/null || true)
  [ -n "$last" ] && return 0
  last=$(last_status_line "$f" 2>/dev/null || true)
  [ -n "$last" ] || return 1
  status_is_captain_relevant "$last" && return 0
  last=$(status_latest_unretracted_event_line "$f" 2>/dev/null || true)
  [ -n "$last" ] || return 1
  status_is_captain_relevant "$last" || status_is_captain_held "$last"
}

# R2 backoff: 0 = allow (and advance the per-task marker), 1 = within backoff.
# <task> <key> <current-gap>. The key is the sanitized window, so an endpoint
# change resets the backoff; a new latest status line does the same.
wake_triage_backoff_allow() {
  local task=$1 key=$2 gap=$3 f sf now sig interval next
  local cur_interval='' cur_next='' cur_key='' cur_sig=''
  case "$gap" in ''|*[!0-9]*) gap=${STALE_ESCALATE_SECS:-240} ;; esac
  [ "$gap" -gt 0 ] || gap=240
  key=$(printf '%s' "$key" | tr -c 'A-Za-z0-9' '_')
  f="$STATE/.wake-backoff-$task"
  sf="$STATE/.wake-backoff-sig-$task"
  now=$(date +%s)
  sig=$(last_status_line "$STATE/$task.status" 2>/dev/null || true)
  if [ -e "$f" ]; then
    read -r cur_interval cur_next cur_key < "$f" 2>/dev/null || true
    cur_sig=$(cat "$sf" 2>/dev/null || true)
  fi
  # A new status line or a changed endpoint re-arms: allow once, start the gap.
  if [ ! -e "$f" ] || [ "${cur_sig:-}" != "$sig" ] || [ "${cur_key:-}" != "$key" ]; then
    interval=$gap
    next=$(( now + interval ))
    printf '%s %s %s' "$interval" "$next" "$key" > "$f" 2>/dev/null || true
    printf '%s' "$sig" > "$sf" 2>/dev/null || true
    return 0
  fi
  # Same status and endpoint: allow only once the previous gap has elapsed,
  # then double it (capped at 2 hours) for the next interval.
  case "${cur_next:-0}" in ''|*[!0-9]*) cur_next=0 ;; esac
  if [ "$now" -ge "$cur_next" ]; then
    interval=$(( ${cur_interval:-$gap} * 2 ))
    [ "$interval" -gt 7200 ] && interval=7200
    next=$(( now + interval ))
    printf '%s %s %s' "$interval" "$next" "$cur_key" > "$f" 2>/dev/null || true
    return 0
  fi
  return 1
}

# Load a window's R4 marker into R4_INTERVAL and R4_NEXT. 1 when there is no
# usable marker for the task's current status line, so the caller starts afresh.
wake_triage_wedge_backoff_read() {  # <task> <window>
  local f sig='' cur
  R4_INTERVAL='' R4_NEXT=''
  f="$STATE/.wedge-backoff-$(window_key "$2")"
  [ -e "$f" ] || return 1
  { read -r R4_INTERVAL R4_NEXT; IFS= read -r sig; } < "$f" 2>/dev/null || true
  case "$R4_INTERVAL" in ''|*[!0-9]*) return 1 ;; esac
  case "$R4_NEXT" in ''|*[!0-9]*) return 1 ;; esac
  cur=$(last_status_line "$STATE/$1.status" 2>/dev/null || true)
  [ "$sig" = "$cur" ]
}

# R4 check: 0 = this escalation may fire, 1 = it is a repeat inside the gap.
wake_triage_wedge_backoff_due() {  # <task> <window>
  wake_triage_wedge_backoff_read "$1" "$2" || return 0
  [ "$(date +%s)" -ge "$R4_NEXT" ]
}

# Record one delivered escalation and set when the next may fire. Called after
# the wake is durably queued. A declared wait is R2's, and is left to it.
wake_triage_wedge_backoff_arm() {  # <task> <window> <gap>
  local task=$1 win=$2 gap=$3 interval sig
  ! wake_triage_declared_wait "$STATE/$task.status" || return 0
  if wake_triage_wedge_backoff_read "$task" "$win"; then
    interval=$(( R4_INTERVAL * 2 ))
    [ "$interval" -le 7200 ] || interval=7200
  else
    interval=$gap
  fi
  sig=$(last_status_line "$STATE/$task.status" 2>/dev/null || true)
  printf '%s %s\n%s\n' "$interval" "$(( $(date +%s) + interval ))" "$sig" \
    2>/dev/null > "$STATE/.wedge-backoff-$(window_key "$win")" || true
}

# R3 check dedup: 0 = a new check result (record it and allow the wake),
# 1 = the same reason for the same key since the last emit (add no new wake).
wake_triage_check_repeat() {
  local key=$1 reason=$2 f
  f="$STATE/.wake-check-seen-$(printf '%s' "$key" | tr -c 'A-Za-z0-9' '_')"
  [ "$(cat "$f" 2>/dev/null || true)" = "$reason" ] && return 1
  printf '%s' "$reason" > "$f" 2>/dev/null || true
  return 0
}

# R1 guard: 0 = suppress this stale (the task is torn down - no meta), having
# logged the decision and dropped its leaked backoff marker; 1 = proceed. This
# is the single owner of the R1 contract, shared by the gate and the stale sites
# that apply R1 alone.
wake_triage_r1_guard() {
  local task=$1
  [ -n "$task" ] || return 1
  [ -e "$STATE/$task.meta" ] && return 1
  wake_triage_log stale "$task" R1 suppress
  rm -f "$STATE/.wake-backoff-$task" "$STATE/.wake-backoff-sig-$task" 2>/dev/null
  return 0
}

# The gate. <kind> <task> <key> <reason> [current-gap] [new-evidence]. Sets WAKE_TRIAGE_ACTION to
# emit (proceed exactly as the caller already would), suppress (R2/R4: do not emit),
# or hold (batching: the row is held for the window). Only stale: wakes are gated;
# signal:, check: and heartbeat are urgent and emit as-is (check dedup is applied
# at its own site). The gate owns the R2 declared-wait backoff and R4, called from
# the fast repeat path (wedge_timer_check) where the pane re-escalates on a fixed
# gap; the slower declared-wait resurface and the one-shot first-sight sites call
# wake_triage_r1_guard alone so their own cadence is left intact.
# R1 is NOT decided here: wedge_timer_check is a leaf reached only through the
# meta-backed backbone in the real watcher (a torn-down task is never listed), and
# its direct-drive tests exercise no-meta lanes that must still escalate. The R1
# guard therefore lives at the other stale sites, where it owns the teardown race.
wake_triage_gate() {
  local kind=$1 task=$2 key=$3 reason=$4 gap=${5:-${STALE_ESCALATE_SECS:-240}} evidence=${6-}
  WAKE_TRIAGE_ACTION=emit
  [ "$kind" = stale ] || return 0
  if [ -n "$task" ] && wake_triage_declared_wait "$STATE/$task.status"; then
    if ! wake_triage_backoff_allow "$task" "$key" "$gap"; then
      WAKE_TRIAGE_ACTION=suppress
      wake_triage_log "$kind" "$task" R2 suppress
      return 0
    fi
    # R2 allowed the recheck. With batching on, hold it for the window instead of
    # re-arming now; it flushes with the next urgent wake or the window wake.
    if wake_triage_batch_on; then
      wake_triage_hold "$kind" "$key" "$reason"
      # shellcheck disable=SC2034 # Result variable, read by the caller (fm-watch.sh) after the gate returns.
      WAKE_TRIAGE_ACTION=hold
      wake_triage_log "$kind" "$task" batch hold
      return 0
    fi
  elif [ -z "$evidence" ] && ! wake_triage_wedge_backoff_due "$task" "$key"; then
    # shellcheck disable=SC2034 # Result variable, read by the caller (fm-watch.sh) after the gate returns.
    WAKE_TRIAGE_ACTION=suppress
    wake_triage_log "$kind" "$task" R4 suppress
  fi
  return 0
}

# --- opt-in batching (Step 3) -----------------------------------------------
# Inert unless a positive window is configured (FM_WAKE_BATCH_SECS or the file
# config/wake-batch-secs). When on, the R2-allowed declared-wait recheck is held
# in a durable file instead of re-arming the supervisor now; an urgent wake
# flushes the held rows with it, and the watcher raises one batch wake when the
# window elapses since the first hold.

# Hold one non-urgent wake as a durable row <kind>\t<key>\t<reason> (tabs in the
# reason flattened to spaces). An identical already-held row is not duplicated.
# The since marker records the first hold so the window is measured from there,
# not re-based on every hold.
wake_triage_hold() {
  local kind=$1 key=$2 reason=$3 row
  reason=${reason//$'\t'/ }
  row=$(printf '%s\t%s\t%s' "$kind" "$key" "$reason")
  if [ -f "$WAKE_BATCH_FILE" ] && grep -F -x -q -- "$row" "$WAKE_BATCH_FILE" 2>/dev/null; then
    return 0
  fi
  [ -e "$WAKE_BATCH_SINCE" ] || date +%s > "$WAKE_BATCH_SINCE" 2>/dev/null || true
  printf '%s\n' "$row" >> "$WAKE_BATCH_FILE" 2>/dev/null || true
}

# Flush the held rows into the live queue via fm_wake_append (so the drain
# delivers them in the same turn), then clear the batch file and since marker.
# Sets WAKE_TRIAGE_FLUSHED_COUNT to the number of rows flushed.
wake_triage_flush_held() {
  WAKE_TRIAGE_FLUSHED_COUNT=0
  [ -f "$WAKE_BATCH_FILE" ] || return 0
  local kind key reason
  while IFS=$'\t' read -r kind key reason; do
    [ -n "$kind" ] || continue
    fm_wake_append "$kind" "$key" "$reason" 2>/dev/null || true
    WAKE_TRIAGE_FLUSHED_COUNT=$(( WAKE_TRIAGE_FLUSHED_COUNT + 1 ))
  done < "$WAKE_BATCH_FILE"
  rm -f "$WAKE_BATCH_FILE" "$WAKE_BATCH_SINCE" 2>/dev/null
  return 0
}

# Raise one batch wake when the window has elapsed since the first held row. The
# held rows are flushed into the live queue (drained with this wake), so the
# supervisor is re-armed once for the whole batch rather than per row. The since
# marker holds an epoch (not an mtime), so its age is now minus that epoch.
wake_triage_maybe_flush_batch_window() {
  wake_triage_batch_on || return 0
  [ -f "$WAKE_BATCH_FILE" ] || return 0
  local since now age n
  since=$(cat "$WAKE_BATCH_SINCE" 2>/dev/null || true)
  case "$since" in ''|*[!0-9]*) return 0 ;; esac
  now=$(date +%s); age=$(( now - since ))
  [ "$age" -ge "$WAKE_BATCH_SECS" ] || return 0
  wake_triage_flush_held
  n=${WAKE_TRIAGE_FLUSHED_COUNT:-0}
  wake "stale: wake-batch: flushed $n held non-urgent wake(s)"
}
