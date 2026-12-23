#!/usr/bin/env bash
# fm-worker-liveness.sh - the tracked worker-liveness check: one line per worker
# whose agent process is really gone, silence for everyone else.
#
# Usage:
#   fm-worker-liveness.sh [--task <id>] [--explain]
#   fm-worker-liveness.sh --help
#
# This is the logic behind the "agent process gone" alarm. The local, gitignored
# state/worker-liveness.check.sh is only a shim that runs this script and prints
# its output, so the rules live here, reviewed and tested. As a custom check, any
# stdout line is a wake reason; silence means no worker was proven gone.
#
# For every recorded ship or scout task (a secondmate has its own liveness path
# and a remote task is probed through its host) the endpoint is classified by the
# owning backend (fm_backend_agent_state in bin/fm-backend.sh): alive, dead,
# missing, ambiguous, unreadable or unverified. Only dead and missing prove the
# agent is not running, so every other answer stays silent. A dead or missing
# endpoint is then weighed against the two ways a healthy worker looks dead:
#
#   sandboxed   A task recorded sandbox=sbx runs its agent inside a microVM, so
#               the host-side process check sees only the launch wrapper. The
#               worker is accounted for while its VM is listed and it is still
#               producing evidence: a file written in its clone
#               (<state>/<id>.sbx-clone), or a fresh status line, turn-end or busy
#               record, within FM_LIVENESS_ACTIVE_SECS (default 900). A VM that is
#               gone, or listed but silent past that bound, is raised; a clone
#               search cut short proves nothing, so it stays silent. `sbx ls`
#               runs at most once per sweep, and only when a sandboxed worker is
#               dead or missing; a list that cannot be read proves nothing, so
#               those workers stay silent. When `sbx ls` fails outright rather
#               than timing out, one fixed line says so in their place.
#   waiting     A worker whose backlog item is an open captain hold
#               (bin/fm-captain-hold.sh open) is shelved and accounted for,
#               however old the hold; one whose hold cannot be read is not
#               checked and stays silent. A worker parked on review
#               (<state>/<id>.review-park) is accounted for too, because
#               bin/fm-park.sh watches its pull request. In a home with
#               config/control-park-stale-bound, so is one that bin/fm-control.sh
#               exit stopped (<state>/<id>.control-parked) while its endpoint
#               reads dead, because the watcher rechecks that park on its long
#               cadence; a missing endpoint has no pane for the watcher to
#               recheck, so it is still raised. A worker that declared
#               a wait (a paused or captain-held status line) is parked on
#               purpose, and one whose no-mistakes run is still working
#               (bin/fm-crew-state.sh) is waiting on that run or its CI. Both
#               are accounted for, the declared wait only for
#               FM_LIVENESS_WAIT_MAX_SECS (default 3600), so a forgotten wait
#               still surfaces. The run read skips the forge fallback; one that
#               times out cannot prove the agent is gone, so that worker stays
#               silent. It is made only for a sandbox listed as running: it would
#               start a stopped VM, which cannot have a running pipeline. A VM
#               in any other listed state stays silent instead.
#
# Every read is bounded by FM_LIVENESS_READ_TIMEOUT (default 5) seconds, cut to a
# quarter of the budget below so that one worker's reads fit in it, and the
# sandbox list by twice that. Endpoints are probed, then dead workers judged, side
# by side, a few at a time, starting at a worker that moves with the clock so that
# a slow sweep does not always leave out the same ones. No new read starts once
# the sweep has used FM_LIVENESS_BUDGET (default 20) seconds, which is kept 5
# seconds under the watcher's FM_CHECK_TIMEOUT. A worker the budget did
# not reach is never raised; --explain says it was not checked.
#
# Anything left is raised as:
#   worker-liveness: <id> agent process gone (<state>; <what was checked>)
# and a failed sandbox list, at most once per sweep, as:
#   worker-liveness: the sandbox list could not be read, so dead sandboxed workers were not checked
#
# --explain prints one line per worker instead (id, verdict, reason), including
# the workers it accounted for and why, for diagnosing a false alarm. --task
# narrows either form to one task id. The check is read-only and always exits 0
# after a successful read; exit 2 is a usage error. FM_WORKER_LIVENESS_STATE_BIN
# replaces the backend probe with an executable taking <backend> <target>, and
# FM_LIVENESS_CAPTAIN_HOLD_BIN replaces bin/fm-captain-hold.sh, for tests.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
FM_LIVENESS_ACTIVE_SECS=${FM_LIVENESS_ACTIVE_SECS:-900}
FM_LIVENESS_WAIT_MAX_SECS=${FM_LIVENESS_WAIT_MAX_SECS:-3600}
FM_LIVENESS_READ_TIMEOUT=${FM_LIVENESS_READ_TIMEOUT:-5}
FM_LIVENESS_BUDGET=${FM_LIVENESS_BUDGET:-20}
CAPTAIN_HOLD_BIN=${FM_LIVENESS_CAPTAIN_HOLD_BIN:-$SCRIPT_DIR/fm-captain-hold.sh}
JOBS=8 # workers read side by side
SECONDS=0

usage() {
  printf 'usage: fm-worker-liveness.sh [--task ID] [--explain]\n'
  printf 'Prints one line per worker whose agent process is really gone, and nothing when every worker is alive, sandboxed and active, held for the captain, parked on review, stopped on purpose with its endpoint still there in a home that bounds control parks, or in a declared wait.\n'
  printf 'example: bin/fm-worker-liveness.sh --explain\n'
}

TASK=
EXPLAIN=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --explain) EXPLAIN=1; shift ;;
    --task) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; TASK=$2; shift 2 ;;
    *) printf 'fm-worker-liveness: unknown argument "%s"\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done
for _v in FM_LIVENESS_ACTIVE_SECS FM_LIVENESS_WAIT_MAX_SECS FM_LIVENESS_READ_TIMEOUT FM_LIVENESS_BUDGET; do
  case "${!_v}" in
    ''|*[!0-9]*) printf 'fm-worker-liveness: %s must be a whole number of seconds, got "%s"\n' "$_v" "${!_v}" >&2; exit 2 ;;
  esac
done
# A zero bound would disable the deadline instead of tightening it.
for _v in FM_LIVENESS_READ_TIMEOUT FM_LIVENESS_BUDGET; do
  [ "$((10#${!_v}))" -gt 0 ] || { printf 'fm-worker-liveness: %s must be at least 1 second\n' "$_v" >&2; exit 2; }
done
READ_TIMEOUT=$((10#$FM_LIVENESS_READ_TIMEOUT))
BUDGET=$((10#$FM_LIVENESS_BUDGET))
CHECK_TIMEOUT=${FM_CHECK_TIMEOUT:-30}
case "$CHECK_TIMEOUT" in ''|*[!0-9]*|0) CHECK_TIMEOUT=30 ;; esac
[ "$BUDGET" -le "$((CHECK_TIMEOUT - 5))" ] || BUDGET=$((CHECK_TIMEOUT - 5))
[ "$BUDGET" -ge 1 ] || BUDGET=1
[ "$READ_TIMEOUT" -le "$((BUDGET / 4))" ] || READ_TIMEOUT=$((BUDGET / 4))
[ "$READ_TIMEOUT" -ge 1 ] || READ_TIMEOUT=1

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-sbx-lib.sh
. "$SCRIPT_DIR/fm-sbx-lib.sh"

NOW=$(date +%s)
NOT_CHECKED="not checked: the sweep's ${BUDGET}s time budget ran out"

# Sets BOUND to <seconds> cut down to what is left of the budget; 1 when none is.
bound_for() { # <seconds>
  BOUND=$((BUDGET - SECONDS))
  [ "$BOUND" -gt 0 ] || return 1
  [ "$BOUND" -le "$1" ] || BOUND=$1
}

# The newest of the evidence files that show a worker is still doing something:
# prints its age in seconds, or nothing when none exists.
freshest_age() { # <id>
  local id=$1 f m best=''
  for f in "$STATE/$id.status" "$STATE/$id.turn-ended" "$STATE/$id.busy-state"; do
    m=$(fm_path_mtime "$f") || continue
    if [ -z "$best" ] || [ "$m" -gt "$best" ]; then best=$m; fi
  done
  [ -n "$best" ] || return 0
  printf '%s\n' "$((NOW - best))"
}

# 0 when something was written in <id>'s worktree or sandbox clone within the
# active window, 2 when a walk hit its bound and so proves nothing, 1 otherwise.
# Each directory is walked on its own, as the worktree of a stand-in task, so its
# time is held against its own bound.
clone_active() { # <id>
  local id=$1 walk="$TMP/walk.$1" dir rc=1 start FM_WORKTREE_WRITE_TIMEOUT
  [ -d "$STATE/$id.sbx-clone" ] || return 1
  mkdir "$walk" || return 1
  : > "$walk/anchor"
  touch -d "@$((NOW - FM_LIVENESS_ACTIVE_SECS))" "$walk/anchor" 2>/dev/null \
    || touch -t "$(date -r "$((NOW - FM_LIVENESS_ACTIVE_SECS))" +%Y%m%d%H%M.%S 2>/dev/null)" "$walk/anchor" 2>/dev/null \
    || return 1
  for dir in "$(fm_meta_get "$STATE/$id.meta" worktree)" "$STATE/$id.sbx-clone"; do
    bound_for "$READ_TIMEOUT" || return 2
    FM_WORKTREE_WRITE_TIMEOUT=$BOUND
    printf 'worktree=%s\n' "$dir" > "$walk/dir.meta"
    start=$SECONDS
    if crew_worktree_written_since dir "$walk" "$walk/anchor"; then return 0; fi
    [ "$((SECONDS - start))" -lt "$BOUND" ] || rc=2
  done
  return "$rc"
}

# 0 when <id> holds a declared wait (paused or captain-held) younger than the bound.
declared_wait() { # <id> -> reason on stdout
  local id=$1 line m age
  line=$(status_declared_wait_line "$STATE/$id.status" 2>/dev/null || true)
  [ -n "$line" ] || return 1
  m=$(fm_path_mtime "$STATE/$id.status") || return 1
  age=$((NOW - m))
  [ "$age" -le "$FM_LIVENESS_WAIT_MAX_SECS" ] || return 1
  printf 'declared wait %s old: %s\n' "$(printf '%ss' "$age")" "$(printf '%s' "$line" | cut -c1-60)"
}

# 0 when a full-length read still fits the budget. A shortened one would time out
# or not depending on how fast the earlier reads happened to be.
full_read_fits() { [ "$((BUDGET - SECONDS))" -ge "$READ_TIMEOUT" ]; }

# 0 when <id>'s backlog item is an open captain hold, 1 when it is not, 2 when
# that could not be read.
captain_held() { # <id> -> reason on stdout
  full_read_fits || { printf '%s\n' "$NOT_CHECKED"; return 2; }
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" fm_run_timed "$READ_TIMEOUT" \
    "$CAPTAIN_HOLD_BIN" open "$1" >/dev/null 2>&1
  case $? in
    0) printf 'backlog item is under an open captain hold\n'; return 0 ;;
    1) return 1 ;;
  esac
  printf 'not checked: the captain hold could not be read\n'
  return 2
}

# Reads the sandbox list once into SBX_LIST; SBX_LISTED stays 0 when it cannot be
# read, and SBX_UNREAD then tells an outright failure from a timeout.
LIST_FAILED='not checked: sbx ls failed, so the sandbox list could not be read'
SBX_LIST='' SBX_LISTED=0 SBX_UNREAD=$NOT_CHECKED
read_sbx_list() {
  local rc
  command -v sbx >/dev/null 2>&1 || return 0
  bound_for "$((READ_TIMEOUT * 2))" || return 0
  SBX_LIST=$(fm_run_timed "$BOUND" sbx ls 2>/dev/null </dev/null)
  rc=$?
  if [ "$rc" -eq 0 ]; then SBX_LISTED=1
  elif fm_timed_out "$rc"; then SBX_UNREAD='not checked: reading the sandbox list timed out'
  else SBX_UNREAD=$LIST_FAILED
  fi
}

# Prints the STATUS column of <name> in SBX_LIST: "unlisted" when it has no row,
# "unknown" when the column cannot be found.
sbx_status() { # <name>
  printf '%s\n' "$SBX_LIST" | awk -v name="$1" '
    !col { for (i = 1; i <= NF; i++) if ($i == "STATUS") col = i; if (col) next }
    $1 == name { found = 1; status = col ? $col : ""; exit }
    END { print found ? (status == "" ? "unknown" : tolower(status)) : "unlisted" }'
}

# 0 when the task's no-mistakes run is still working (waiting on its steps or CI),
# 2 when the read timed out or no longer fits the budget, 1 otherwise.
run_active() { # <id> -> reason on stdout
  local id=$1 line rc
  full_read_fits || { printf '%s\n' "$NOT_CHECKED"; return 2; }
  line=$(FM_CREW_STATE_NO_FORGE=1 fm_run_timed "$READ_TIMEOUT" \
    "$FM_CREW_STATE_BIN" "$id" 2>/dev/null)
  rc=$?
  if fm_timed_out "$rc"; then
    printf 'pipeline run state read timed out after %ss, so the agent cannot be proven gone\n' "$READ_TIMEOUT"
    return 2
  fi
  [ "$rc" -eq 0 ] || return 1
  case "$line" in
    "state: working · source: run-step"*) printf 'pipeline run still working\n'; return 0 ;;
  esac
  return 1
}

# Bounded endpoint probe: prints the backend's agent state.
agent_state() { # <backend> <target>
  if [ -n "${FM_WORKER_LIVENESS_STATE_BIN:-}" ]; then
    fm_run_timed "$BOUND" "$FM_WORKER_LIVENESS_STATE_BIN" "$1" "$2" 2>/dev/null
  else
    # shellcheck disable=SC2016 # expanded by the child shell
    fm_run_timed "$BOUND" bash -c '. "$1/fm-backend.sh"; fm_backend_agent_state "$2" "$3"' \
      _ "$SCRIPT_DIR" "$1" "$2" 2>/dev/null
  fi
}

# probe <meta>: sets V_KIND (alive|silent|dead) and V_WHY (the endpoint state
# when dead). A dead worker still has to be judged.
probe() {
  local meta=$1 backend target state
  V_KIND=silent V_WHY=''
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || { V_WHY='remote task, probed through its host'; return 0; }
  case "$(fm_meta_get "$meta" kind)" in
    secondmate) V_WHY='secondmate, covered by its own liveness path'; return 0 ;;
  esac
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || { V_WHY='no recorded endpoint'; return 0; }
  bound_for "$READ_TIMEOUT" || { V_WHY=$NOT_CHECKED; return 0; }
  state=$(agent_state "$backend" "$target") || state=unreadable
  state=${state%%$'\n'*}
  case "$state" in
    alive) V_KIND=alive; V_WHY='agent process alive' ;;
    dead|missing) V_KIND=dead; V_WHY=$state ;;
    *) V_WHY="endpoint state is ${state:-unknown}; only dead or missing proves the agent is gone" ;;
  esac
}

# judge <id> <meta> <state>: sets V_KIND (silent|accounted|raise) and V_WHY for a
# worker whose endpoint is dead or missing.
judge() {
  local id=$1 meta=$2 state=$3 name age why why_wait status='' clone
  V_KIND=silent V_WHY=''
  if [ -f "$STATE/$id.review-park" ]; then
    V_KIND=accounted; V_WHY='parked on review: fm-park.sh watches its pull request'; return 0
  fi
  if [ "$state" = dead ] && [ -e "$CONFIG/control-park-stale-bound" ] && [ -f "$STATE/$id.control-parked" ]; then
    V_KIND=accounted; V_WHY='stopped by fm-control exit: the watcher rechecks its park'; return 0
  fi
  why_wait=$(captain_held "$id")
  case $? in
    0) V_KIND=accounted; V_WHY=$why_wait; return 0 ;;
    2) V_WHY=$why_wait; return 0 ;;
  esac

  if [ "$(fm_meta_get "$meta" sandbox)" = sbx ]; then
    name=$(fm_meta_get "$meta" sandbox_name)
    if ! command -v sbx >/dev/null 2>&1; then
      V_WHY='sandboxed task but sbx is not installed here, so the VM cannot be checked'; return 0
    fi
    if [ "$SBX_LISTED" -ne 1 ]; then
      V_WHY=$SBX_UNREAD; return 0
    fi
    status=unlisted
    [ -z "$name" ] || status=$(sbx_status "$name")
    if [ "$status" != unlisted ]; then
      age=$(freshest_age "$id")
      clone_active "$id"; clone=$?
      if [ "$clone" -eq 0 ]; then
        V_KIND=accounted; V_WHY="sandboxed: VM $name listed and its clone was written in the last ${FM_LIVENESS_ACTIVE_SECS}s"; return 0
      fi
      if [ -n "$age" ] && [ "$age" -le "$FM_LIVENESS_ACTIVE_SECS" ]; then
        V_KIND=accounted; V_WHY="sandboxed: VM $name listed and the worker reported ${age}s ago"; return 0
      fi
      if [ "$clone" -eq 2 ]; then
        V_WHY='not checked: the search for recent clone writes ran out of time'; return 0
      fi
      why="sandbox VM $name listed ($status) but no clone write or report within ${FM_LIVENESS_ACTIVE_SECS}s"
    else
      why="sandbox VM ${name:-unrecorded} is not listed"
    fi
  else
    why='host process check found no agent'
  fi

  if why_wait=$(declared_wait "$id"); then V_KIND=accounted; V_WHY=$why_wait; return 0; fi
  case "$status" in
    ''|running)
      why_wait=$(run_active "$id")
      case $? in
        0) V_KIND=accounted; V_WHY=$why_wait; return 0 ;;
        2) V_WHY=$why_wait; return 0 ;;
      esac
      ;;
    stopped|unlisted) ;;
    *) V_WHY="sandbox VM $name is $status, so its pipeline cannot be read without risking a start"; return 0 ;;
  esac
  V_KIND=raise
  V_WHY="$state; $why; no declared wait and no active pipeline run"
}

# Runs <step> (probe or judge) for the workers at <index>..., JOBS at a time from
# an offset taken from the clock, and stores each verdict in kinds and whys.
side_by_side() { # <step> <index>...
  local step=$1 i n running=0; shift
  local order=("$@")
  for ((n = 0; n < $#; n++)); do
    i=${order[$(((NOW + n) % $#))]}
    ( trap - EXIT HUP INT TERM
      case "$step" in
        probe) probe "${metas[$i]}" ;;
        judge) judge "${ids[$i]}" "${metas[$i]}" "${whys[$i]}" ;;
      esac
      printf '%s\t%s\n' "$V_KIND" "$V_WHY" > "$TMP/$step.$i" ) &
    running=$((running + 1))
    if [ "$running" -ge "$JOBS" ]; then wait; running=0; fi
  done
  wait
  for i in "$@"; do
    V_KIND=silent V_WHY="not checked: its $step did not finish"
    [ ! -s "$TMP/$step.$i" ] || IFS=$'\t' read -r V_KIND V_WHY < "$TMP/$step.$i"
    kinds[i]=$V_KIND whys[i]=$V_WHY
  done
}

ids=() metas=() kinds=() whys=() dead=() need_list=0 list_failed=0
for meta in "$STATE"/*.meta; do
  [ -e "$meta" ] || continue
  id=${meta##*/}; id=${id%.meta}
  [ -z "$TASK" ] || [ "$id" = "$TASK" ] || continue
  ids+=("$id"); metas+=("$meta")
done
if [ "${#ids[@]}" -eq 0 ]; then
  [ "$EXPLAIN" -eq 0 ] || printf 'no recorded workers%s\n' "${TASK:+ named $TASK}"
  exit 0
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-liveness.XXXXXX") || { printf 'fm-worker-liveness: cannot create a temporary directory\n' >&2; exit 1; }
trap 'rm -rf -- "$TMP"' EXIT
trap 'exit 1' HUP INT TERM
side_by_side probe "${!ids[@]}"
for i in "${!ids[@]}"; do
  [ "${kinds[$i]}" = dead ] || continue
  dead+=("$i")
  [ "$(fm_meta_get "${metas[$i]}" sandbox)" != sbx ] || need_list=1
done
[ "$need_list" -eq 0 ] || read_sbx_list
[ "${#dead[@]}" -eq 0 ] || side_by_side judge "${dead[@]}"

for i in "${!ids[@]}"; do
  V_KIND=${kinds[$i]} V_WHY=${whys[$i]}
  [ "$V_WHY" != "$LIST_FAILED" ] || list_failed=1
  if [ "$EXPLAIN" -eq 1 ]; then
    printf '%s\t%s\t%s\n' "${ids[$i]}" "$V_KIND" "$V_WHY"
  elif [ "$V_KIND" = raise ]; then
    printf 'worker-liveness: %s agent process gone (%s)\n' "${ids[$i]}" "$V_WHY"
  fi
done
if [ "$EXPLAIN" -eq 0 ] && [ "$list_failed" -eq 1 ]; then
  printf 'worker-liveness: the sandbox list could not be read, so dead sandboxed workers were not checked\n'
fi
exit 0
