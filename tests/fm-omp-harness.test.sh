#!/usr/bin/env bash
# tests/fm-omp-harness.test.sh - the portable regression for the omp (Oh My Pi)
# adapter: detection, session-lock identity, tmux liveness classification, the
# spawn launch line and worker posture overlay, pre-launch model validation, the
# per-task busy-state extension, the extension supervision model and ownership
# proof, and the two tracked primary extensions driven over a fake omp API.
#
# omp's identity, launch, and lifecycle checks are HARNESS-DEPENDENT: their
# verdicts come from what the vendor emits (a process name, a settings schema,
# an extension event). This suite pins the LOGIC with real processes, a fake
# omp binary, and a plain Node host, so CI enforces it with no omp installed;
# FM_OMP_LIVE_E2E=1 tests/fm-omp-primary-live-e2e.test.sh is the live guard that
# catches vendor drift against a real omp. Neither replaces the other.
#
# The load-bearing contracts:
#   1. omp publishes no marker; the anchored process name `omp` is the ancestry
#      evidence, and ompd/comp never identify.
#   2. FM_OMP_HARNESS=omp is a precedence override that needs a real omp
#      ancestor: it beats an inherited CLAUDECODE under omp and is inert when it
#      leaks into a worker whose ancestry holds no omp.
#   3. Every omp launch clears foreign markers, carries the tracked posture
#      overlay, --auto-approve, --cwd, and (for a crewmate) one -e pointing at
#      state/<id>.omp-ext.ts; a secondmate launch names that same busy -e and
#      nothing else, leaving its primary extensions to auto-discovery.
#   4. A <provider>/<id> model is validated only when `omp models --json` lists
#      that provider; an unlisted provider passes through with a notice.
#   5. Busy state: agent_start is busy, agent_end with willContinue stays busy,
#      a plain agent_end is idle, turn_end is a notification only.
#   6. The turn-end guard extension compels one continuation on exit 2 and
#      stands down when the payload already carries stop_hook_active.
#   7. The watch extension arms through fm_watch_arm_omp and delivers an
#      actionable close as one follow-up; an explicit repair revives a
#      generation a shutdown left stopped with no later session_start.
#   8. The watch extension treats a dead-but-unclosed arm child as an empty
#      slot, reclaims a provably stale session lock on session_start, delivers
#      a wake such a child stranded, and otherwise arms from its idle reconcile
#      only on a stale beacon with supervision needed.
#   9. The watch extension bounds repeated delivery: wakes for the same event
#      stop after FM_OMP_WAKE_FOLLOWUP_CEILING inside the rolling window, and a
#      rotation of distinct recurring events trips the global cap; each bound
#      sends one ceiling notice, and the global bound's rolling window lets
#      delivery resume without a captain turn. A replayed handoff batch arrives
#      as one summary wake, and every delivery is journaled for
#      bin/fm-handoff-latency.sh.
#      Suppressed rows stay durable in the wake queue.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$ROOT/bin/fm-composer-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$ROOT/bin/fm-session-lock-lib.sh"

HARNESS="$ROOT/bin/fm-harness.sh"
TMP_ROOT=$(fm_test_tmproot fm-omp-harness)
fm_git_identity fmtest fmtest@example.invalid
export NODE_NO_WARNINGS=1

# A process whose kernel-recorded identity is the bare name `omp`: a SYMLINK to
# the system shell, never a copy (a copied platform binary fails macOS code
# signing). macOS reports the symlink name through `ps -o comm=`, which is the
# exact signal under test. Every `-c` body below ends in a no-op so bash does
# not exec-optimize the single command away and replace the named process.
# The `claude` shell gives a no-omp case its own nearest harness ancestor, so
# the verdict never depends on the harness that runs this suite.
make_named_shells() {  # <dir> -> echoes <bindir>
  local dir=$1 name
  mkdir -p "$dir"
  for name in omp ompd comp claude; do
    ln -sf /bin/bash "$dir/$name"
  done
  printf '%s' "$dir"
}

# --- 1. Detection --------------------------------------------------------------

test_detection_anchored_name_and_marker_precedence() {
  local bin blind_bin out
  bin=$(make_named_shells "$TMP_ROOT/named")
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    "$bin/omp" -c '"$1"; :' _ "$HARNESS")
  [ "$out" = omp ] || fail "a process named omp must detect as omp, got '$out'"
  for decoy in ompd comp; do
    # shellcheck disable=SC2016 # the quoted body expands inside the named shell
    out=$(env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
      "$bin/$decoy" -c '"$1"; :' _ "$HARNESS")
    [ "$out" != omp ] || fail "'$decoy' merely contains omp and must not detect as omp"
  done
  # The marker beats an inherited CLAUDECODE only under a real omp ancestor.
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS CLAUDECODE=1 FM_OMP_HARNESS=omp \
    "$bin/omp" -c '"$1"; :' _ "$HARNESS")
  [ "$out" = omp ] || fail "FM_OMP_HARNESS under an omp ancestor must outrank an inherited CLAUDECODE, got '$out'"
  # ...and is inert when it leaks into a worker with no omp ancestor.
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS CLAUDECODE=1 FM_OMP_HARNESS=omp \
    "$bin/claude" -c '"$1"; :' _ "$HARNESS")
  [ "$out" = claude ] || fail "a leaked FM_OMP_HARNESS without an omp ancestor must not relabel a claude worker, got '$out'"
  # Hide ancestry so a named parent cannot mask an incorrectly trusted marker.
  # With no ancestry to outrank them, the gemini and rovo markers that
  # harness_marker checks before CLAUDECODE must be cleared too, so an
  # inherited one cannot decide this case.
  blind_bin=$(fm_fakebin "$TMP_ROOT/blind-ancestry")
  fm_fake_blind_ancestry "$blind_bin"
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    -u GEMINI_CLI -u ATLASSIAN_AGENT_TYPE -u ROVODEV_CLI \
    PATH="$blind_bin:$PATH" CLAUDECODE=1 FM_OMP_HARNESS=omp "$HARNESS")
  [ "$out" = claude ] || fail "a leaked FM_OMP_HARNESS with ancestry hidden must not override CLAUDECODE, got '$out'"
  pass "fm-harness: omp detects by its anchored name; the marker is a precedence override that needs real omp ancestry"
}

test_lock_identity_and_liveness_classification() {
  fm_harness_process_matches omp '' || fail "session-lock identity must accept the exact omp name"
  fm_harness_process_matches /usr/local/bin/omp 'omp --cwd /x' || fail "session-lock identity must accept an omp path"
  ! fm_harness_process_matches ompd '' || fail "session-lock identity must not accept ompd"
  ! fm_harness_process_matches comp '' || fail "session-lock identity must not accept comp"
  # shellcheck source=bin/fm-backend.sh
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_source tmux || fail "fm_backend_source tmux failed"
  [ "$(fm_agent_process_classify_name omp)" = agent ] || fail "tmux liveness must classify omp as an agent"
  [ "$(fm_agent_process_classify_name /opt/omp/bin/omp)" = agent ] || fail "tmux liveness must classify an omp path as an agent"
  [ "$(fm_agent_process_classify_name ompd)" != agent ] || fail "tmux liveness must not classify ompd as an agent"
  [ "$(fm_agent_process_classify_name comp)" != agent ] || fail "tmux liveness must not classify comp as an agent"
  pass "session lock and tmux liveness: omp is anchored, decoys stay out"
}

# The bun global package install: `~/.bun/bin/omp` is a `#!/usr/bin/env bun`
# script, so the process is named `bun` and only the argument right after bun
# says omp. Shells named `bun` run script files laid out like that install.
make_bun_shapes() {  # <dir> -> echoes <dir>
  local dir=$1 script
  mkdir -p "$dir/bin" "$dir/scripts/Agent Tools/bin"
  ln -sf /bin/bash "$dir/bin/bun"
  ln -sf /bin/bash "$dir/bin/claude"
  for script in omp ompd comp prompt.sh "Agent Tools/bin/omp" "Agent Tools/bin/ompd"; do
    # shellcheck disable=SC2016 # the body expands inside the script that runs it
    printf '%s\n' 'printf "%s\n" "$$" > "$1"; shift; "$@"; :' > "$dir/scripts/$script"
  done
  printf '%s' "$dir"
}

# Runs <claude shell> -> <bun shell running a script> -> probe, and records what
# the probe saw. The claude shell is the nearest other harness, so a shape that
# is not omp resolves there instead of walking into the harness running this suite.
run_bun_shape() {  # <dir> <name> <script>: the script path is $dir/scripts/<script>
  local dir=$1 name=$2 script=$3 home
  home="$dir/home-$name"
  mkdir -p "$home/state"
  git init -q "$home"
  git -C "$home" commit -q --allow-empty -m init
  : > "$home/AGENTS.md"
  cat > "$dir/probe-$name.sh" <<SH
printf '%s\n' "\$(env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \\
  '$HARNESS')" > '$home/harness.out'
env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID FM_HOME='$home' '$ROOT/bin/fm-lock.sh' > '$home/lock.out' 2>&1
printf '%s\n' "\$?" > '$home/lock.rc'
SH
  # shellcheck disable=SC2016 # the quoted body expands inside the claude shell
  env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    "$dir/bin/claude" -c 'printf "%s\n" "$$" > "$1"; shift; "$@"; :' _ "$home/claude.pid" \
    "$dir/bin/bun" "$dir/scripts/$script" "$home/shape.pid" bash "$dir/probe-$name.sh"
  printf '%s' "$home"
}

test_bun_package_omp_is_identified_and_owns_the_lock() {
  local dir home shape
  dir=$(make_bun_shapes "$TMP_ROOT/bun-shapes")
  for shape in omp "Agent Tools/bin/omp"; do
    home=$(run_bun_shape "$dir" "pos-${shape//[\/ ]/_}" "$shape")
    [ "$(cat "$home/harness.out")" = omp ] || fail "bun running $shape must detect as omp, got '$(cat "$home/harness.out")'"
    [ "$(cat "$home/lock.rc")" = 0 ] || fail "bun running $shape must let the session lock be acquired: $(cat "$home/lock.out")"
    [ "$(sed -n 1p "$home/state/.lock")" = "$(cat "$home/shape.pid")" ] \
      || fail "the lock for bun running $shape must name the bun-run omp process, got '$(sed -n 1p "$home/state/.lock")'"
  done
  for shape in ompd comp prompt.sh "Agent Tools/bin/ompd"; do
    home=$(run_bun_shape "$dir" "neg-${shape//[\/ ]/_}" "$shape")
    [ "$(cat "$home/harness.out")" = claude ] || fail "bun running $shape must not detect as omp, got '$(cat "$home/harness.out")'"
    [ "$(sed -n 1p "$home/state/.lock")" = "$(cat "$home/claude.pid")" ] \
      || fail "the lock for bun running $shape must not name the bun process"
  done
  pass "fm-harness and fm-lock: a bun-run omp script owns the session; ompd, comp, and other scripts do not"
}

test_bun_package_omp_identity_unit_shapes() {
  fm_omp_process_matches bun 'bun /home/u/.bun/bin/omp' || fail "bun omp launcher must match"
  fm_omp_process_matches /opt/homebrew/bin/bun '/opt/homebrew/bin/bun /x/omp --cwd /y' || fail "omp then arguments must match"
  ! fm_omp_process_matches bun 'bun /x/ompd' || fail "ompd must not match"
  ! fm_omp_process_matches bun 'bun /x/comp' || fail "comp must not match"
  ! fm_omp_process_matches bun 'bun /x/script.js omp' || fail "a later omp argument must not match"
  local spaced="$TMP_ROOT/spaced omp/bin"
  mkdir -p "$spaced"
  : > "$spaced/omp"
  : > "$spaced/ompd"
  fm_omp_process_matches bun "bun $spaced/omp" || fail "a script path with spaces must match"
  fm_omp_process_matches bun "bun $spaced/omp --cwd /y" || fail "a spaced path then arguments must match"
  ! fm_omp_process_matches bun "bun $spaced/ompd" || fail "a spaced ompd path must not match"
  : > "$TMP_ROOT/other.js"
  ! fm_omp_process_matches bun "bun $TMP_ROOT/other.js $spaced/omp" || fail "an existing script followed by a spaced omp argument must not match"
  ! fm_omp_process_matches bun 'bun' || fail "bare bun must not match"
  ! fm_omp_process_matches node 'node /x/omp' || fail "only bun may run the omp script"
  pass "fm_omp_process_matches: the bun shape is anchored on the argument right after bun"
}

# --- 2. Launch ---------------------------------------------------------------

# A fake omp that answers `models --json` with a two-provider catalog and exits
# 0 for everything else (the launch itself is only recorded by the fake tmux).
make_fake_omp() {  # <fakebin>
  # A leading --profile <name> selects that profile's catalog, which also lists
  # one model of its own, so a catalog check read under the wrong profile shows.
  cat > "$1/omp" <<'SH'
#!/usr/bin/env bash
profile=
if [ "${1:-}" = --profile ]; then profile=$2; shift 2; fi
case "$1" in
  models)
    if [ -n "$profile" ]; then
      printf '%s\n' '{"models":[{"provider":"openai-codex","id":"gpt-6-astra","selector":"openai-codex/gpt-6-astra"},{"provider":"openai-codex","id":"gpt-6-'"$profile"'","selector":"openai-codex/gpt-6-'"$profile"'"}]}'
    else
      printf '%s\n' '{"models":[{"provider":"openai-codex","id":"gpt-6-astra","selector":"openai-codex/gpt-6-astra"},{"provider":"ollama","id":"qwen3:8b","selector":"ollama/qwen3:8b"}]}'
    fi
    ;;
esac
exit 0
SH
  chmod +x "$1/omp"
}

make_spawn_case() {  # <name> <harness> <id>
  local name=$1 harness=$2 id=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_spawn_fakebin "$case_dir/fake" claude)
  make_fake_omp "$fakebin"
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id"
  : > "$case_dir/launch.log"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$case_dir/launch.log"
}

read_case_record() {
  # shellcheck disable=SC2034 # CASE_DIR is part of the shared record shape
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

run_scout_spawn() {  # <home> <wt> <fakebin> <launch-log> <spawn-args...>
  local home=$1 wt=$2 fakebin=$3 launchlog=$4
  shift 4
  FM_FAKE_LAUNCH_LOG="$launchlog" fm_test_run_spawn "$home" "$wt" "$fakebin" "$@" --scout
}

test_spawn_launch_line_and_worker_wiring() {
  local rec id=omp-launch-q1 out status launch state
  rec=$(make_spawn_case launch omp "$id")
  read_case_record "$rec"
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp --model openai-codex/gpt-6-astra --effort medium)
  status=$?
  expect_code 0 "$status" "omp scout spawn should succeed: $out"
  assert_contains "$out" "spawned $id harness=omp" "spawn did not report the omp harness"
  state="$HOME_DIR/state"
  assert_grep "harness=omp" "$state/$id.meta" "meta missing harness=omp"
  assert_grep "model=openai-codex/gpt-6-astra" "$state/$id.meta" "meta missing the pinned model"
  assert_grep "effort=medium" "$state/$id.meta" "meta missing the pinned effort"
  assert_present "$state/$id.omp-ext.ts" "omp spawn did not write the per-task extension"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS -u GEMINI_CLI -u CURSOR_AGENT -u CURSOR_INVOKED_AS FM_OMP_HARNESS=omp OMP_SKIP_SETUP=1 '$FAKEBIN_DIR/omp'" \
    "omp launch did not clear foreign markers and establish its own at the launch boundary"
  assert_contains "$launch" "--config '$ROOT/.omp/fm-worker-overlay.yml' --auto-approve --cwd '$WT_DIR'" \
    "omp launch did not carry the tracked posture overlay, --auto-approve, and the pinned working directory"
  assert_contains "$launch" "--model 'openai-codex/gpt-6-astra' --thinking 'medium' -e '$state/$id.omp-ext.ts'" \
    "omp launch did not pass the model, thinking level, and the state-resident worker extension"
  assert_contains "$launch" "encode launch-brief < '$HOME_DIR/data/$id/launch-brief.md'" "omp launch lost the canonical typed launch-brief envelope"
  case "$launch" in
    *"-e '$state/$id.omp-ext.ts' \"\$("*) ;;
    *) fail "omp launch must keep exactly one positional brief after the extension flag: $launch" ;;
  esac
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "busy fm-spawn" ] \
    || fail "omp spawn must seed the busy-state contract"
  pass "fm-spawn: the omp launch line clears markers, pins posture, and wires the state-resident extension"
}

test_spawn_model_validation_scoped_to_listed_providers() {
  local rec id out status
  rec=$(make_spawn_case model-refused omp omp-model-refused-q2)
  read_case_record "$rec"
  id=omp-model-refused-q2
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp --model openai-codex/gpt-nope)
  status=$?
  expect_code 1 "$status" "a model absent from a listed provider must refuse"
  assert_contains "$out" "is not listed by 'omp models --json' although provider 'openai-codex' is" "refusal did not name the listing evidence"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn must publish no record"

  rec=$(make_spawn_case model-bridge omp omp-model-bridge-q3)
  read_case_record "$rec"
  id=omp-model-bridge-q3
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp --model claude-bridge/claude-opus-4-8)
  status=$?
  expect_code 0 "$status" "an extension-registered provider must pass through: $out"
  assert_contains "$out" "notice: omp provider 'claude-bridge' is not in 'omp models --json'" "pass-through did not state its reason"
  assert_contains "$(cat "$LAUNCH_LOG")" "--model 'claude-bridge/claude-opus-4-8'" "pass-through model did not reach the launch line"

  rec=$(make_spawn_case model-fuzzy omp omp-model-fuzzy-q4)
  read_case_record "$rec"
  id=omp-model-fuzzy-q4
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp --model astra)
  status=$?
  expect_code 0 "$status" "a bare fuzzy pattern is omp's own matcher's job: $out"
  pass "fm-spawn: omp model validation is scoped to providers the listing can prove"
}

test_secondmate_launch_relies_on_discovery() {
  # A seeded secondmate home, launched for real through fm-spawn on omp: the
  # launch must carry the posture overlay and pin --cwd to the home. Its only
  # -e is the state-resident busy extension: omp auto-discovers the home's
  # tracked .omp/extensions, and a file named both ways loads twice.
  local world home fakebin launchlog out status launch
  world="$TMP_ROOT/secondmate"
  home="$world/sm"
  mkdir -p "$world/home/state" "$world/home/data" "$world/home/config" "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'sm\n' > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$home/.gitignore"
  git -C "$home" init -q -b main
  fakebin=$(make_spawn_fakebin "$world/fake" claude)
  make_fake_omp "$fakebin"
  launchlog="$world/launch.log"
  : > "$launchlog"
  # FM_BACKEND=tmux pins the fake tmux even where the developer shell carries a
  # live Herdr environment; without it auto-detection would spawn a real pane.
  out=$(PATH="$fakebin:$PATH" TMUX='fake,1,0' FM_BACKEND=tmux CLAUDECODE=1 \
    FM_ROOT_OVERRIDE='' FM_HOME="$world/home" \
    FM_STATE_OVERRIDE="$world/home/state" FM_DATA_OVERRIDE="$world/home/data" \
    FM_PROJECTS_OVERRIDE="$world/home/projects" FM_CONFIG_OVERRIDE="$world/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_LAUNCH_LOG="$launchlog" \
    "$ROOT/bin/fm-spawn.sh" sm "$home" omp --secondmate 2>&1)
  status=$?
  expect_code 0 "$status" "omp secondmate spawn should succeed: $out"
  assert_grep "harness=omp" "$world/home/state/sm.meta" "secondmate meta missing harness=omp"
  launch=$(cat "$launchlog")
  [ "$(printf '%s\n' "$launch" | grep -o ' -e ' | wc -l | tr -d ' ')" = 1 ] \
    || fail "an omp secondmate launch must name exactly one -e: omp auto-discovers .omp/extensions and a file named both ways loads twice: $launch"
  assert_contains "$launch" "-e '$world/home/state/sm.omp-ext.ts'" "an omp secondmate launch must load the parent-home busy extension: $launch"
  assert_contains "$launch" "--config '$ROOT/.omp/fm-worker-overlay.yml' --auto-approve --cwd '$home'" "secondmate launch lost the posture overlay or the pinned home directory: $launch"
  assert_contains "$launch" "FM_OMP_HARNESS=omp OMP_SKIP_SETUP=1 '$fakebin/omp'" "secondmate launch lost the omp marker or executable"
  assert_contains "$launch" "FM_SUPERVISION_MODEL=extension" "an omp secondmate must run the extension supervision model"
  assert_present "$world/home/state/sm.omp-ext.ts" "a secondmate must receive the per-task busy extension"
  pass "fm-spawn: a real omp secondmate launch loads only the busy -e and auto-discovers its primary extensions"
}

test_secondmate_config_pinned_model_is_validated() {
  # The same seeded secondmate home, but the harness and model come from the
  # primary's config/secondmate-harness rather than the command line: the
  # durable pin lands on MODEL after the harness case arm, so an unlisted id
  # under a listed provider must still be refused before endpoint creation.
  local world home fakebin launchlog out status
  world="$TMP_ROOT/secondmate-config-model"
  home="$world/sm"
  mkdir -p "$world/home/state" "$world/home/data" "$world/home/config" "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'sm\n' > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$home/.gitignore"
  git -C "$home" init -q -b main
  printf 'omp openai-codex/gpt-nope\n' > "$world/home/config/secondmate-harness"
  fakebin=$(make_spawn_fakebin "$world/fake" claude)
  make_fake_omp "$fakebin"
  launchlog="$world/launch.log"
  : > "$launchlog"
  out=$(PATH="$fakebin:$PATH" TMUX='fake,1,0' FM_BACKEND=tmux CLAUDECODE=1 \
    FM_ROOT_OVERRIDE='' FM_HOME="$world/home" \
    FM_STATE_OVERRIDE="$world/home/state" FM_DATA_OVERRIDE="$world/home/data" \
    FM_PROJECTS_OVERRIDE="$world/home/projects" FM_CONFIG_OVERRIDE="$world/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_LAUNCH_LOG="$launchlog" \
    "$ROOT/bin/fm-spawn.sh" sm "$home" --secondmate 2>&1)
  status=$?
  expect_code 1 "$status" "a config-pinned unlisted omp model must refuse the secondmate spawn: $out"
  assert_contains "$out" "omp model 'openai-codex/gpt-nope' is not listed by 'omp models --json' although provider 'openai-codex' is" \
    "the refusal did not name the config-pinned model under its listed provider: $out"
  assert_absent "$world/home/state/sm.meta" "a refused secondmate spawn must publish no sm.meta"
  [ ! -s "$launchlog" ] || fail "a refused secondmate spawn must record no launch: $(cat "$launchlog")"
  pass "fm-spawn: the config/secondmate-harness model pin is validated against the omp catalog before launch"
}

make_omp_secondmate_world() {  # <name> -> echoes <world>; seeded home at <world>/sm, fakebin at <world>/fake/fakebin
  local world=$TMP_ROOT/$1 home fakebin
  home="$world/sm"
  mkdir -p "$world/home/state" "$world/home/data" "$world/home/config" "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'sm\n' > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$home/.gitignore"
  git -C "$home" init -q -b main
  fakebin=$(make_spawn_fakebin "$world/fake" claude)
  make_fake_omp "$fakebin"
  : > "$world/launch.log"
  printf '%s\n' "$world"
}

run_omp_secondmate_spawn() {  # <world> <spawn-args...>
  local world=$1
  shift
  # FM_BACKEND=tmux pins the fake tmux, as in the discovery case above.
  PATH="$world/fake/fakebin:$PATH" TMUX='fake,1,0' FM_BACKEND=tmux CLAUDECODE=1 \
    FM_ROOT_OVERRIDE='' FM_HOME="$world/home" \
    FM_STATE_OVERRIDE="$world/home/state" FM_DATA_OVERRIDE="$world/home/data" \
    FM_PROJECTS_OVERRIDE="$world/home/projects" FM_CONFIG_OVERRIDE="$world/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_LAUNCH_LOG="$world/launch.log" \
    "$ROOT/bin/fm-spawn.sh" sm "$world/sm" "$@" 2>&1
}

test_secondmate_omp_profile_pin() {
  # A pinned local omp secondmate launches under its own omp profile: the flag
  # follows the executable, the catalog check reads that profile (the model
  # below is listed only there), and the record and spawned line carry it.
  local world fakebin out status launch
  world=$(make_omp_secondmate_world secondmate-omp-profile)
  fakebin="$world/fake/fakebin"
  mkdir -p "$world/home/config/secondmate-accounts/sm"
  printf 'speak4\n' > "$world/home/config/secondmate-accounts/sm/omp-profile"
  out=$(run_omp_secondmate_spawn "$world" omp --secondmate --model openai-codex/gpt-6-speak4)
  status=$?
  expect_code 0 "$status" "a pinned omp secondmate spawn should succeed under its profile's catalog: $out"
  launch=$(cat "$world/launch.log")
  assert_contains "$launch" "OMP_SKIP_SETUP=1 '$fakebin/omp' --profile 'speak4' --config '$ROOT/.omp/fm-worker-overlay.yml' --auto-approve --cwd '$world/sm'" \
    "a pinned omp secondmate launch must carry --profile right after the executable: $launch"
  [ "$(printf '%s\n' "$launch" | grep -o -- '--profile' | wc -l | tr -d ' ')" = 1 ] \
    || fail "a pinned omp secondmate launch must name --profile exactly once: $launch"
  assert_grep 'omp_profile=speak4' "$world/home/state/sm.meta" "the task record must carry the omp profile pin"
  assert_contains "$out" " omp_profile=speak4" "the spawned line must report the omp profile pin: $out"
  pass "fm-spawn: a pinned local omp secondmate launches with --profile and validates its model under that profile"
}

test_secondmate_omp_profile_absent_or_foreign_adds_nothing() {
  # No pin for this mate - none at all, then only another mate's - adds no flag
  # and no record field, and the default catalog stays the one consulted.
  local world out status launch variant
  for variant in absent foreign; do
    world=$(make_omp_secondmate_world "secondmate-omp-profile-$variant")
    if [ "$variant" = foreign ]; then
      mkdir -p "$world/home/config/secondmate-accounts/other"
      printf 'speak4\n' > "$world/home/config/secondmate-accounts/other/omp-profile"
    fi
    out=$(run_omp_secondmate_spawn "$world" omp --secondmate)
    status=$?
    expect_code 0 "$status" "an unpinned ($variant) omp secondmate spawn should succeed: $out"
    launch=$(cat "$world/launch.log")
    [ -n "$launch" ] || fail "the $variant case recorded no launch, so its absence assertions would be vacuous"
    assert_not_contains "$launch" "--profile" "an unpinned ($variant) omp secondmate launch must carry no --profile: $launch"
    assert_contains "$launch" "OMP_SKIP_SETUP=1 '$world/fake/fakebin/omp' --config" "an unpinned ($variant) launch must keep the executable directly before --config: $launch"
    if grep -q '^omp_profile=' "$world/home/state/sm.meta"; then
      fail "an unpinned ($variant) omp secondmate must record no omp_profile: $(cat "$world/home/state/sm.meta")"
    fi
    assert_not_contains "$out" "omp_profile=" "an unpinned ($variant) spawned line must report no omp profile: $out"
  done
  pass "fm-spawn: an absent pin, or only another secondmate's pin, leaves the omp launch unchanged"
}

test_secondmate_omp_profile_malformed_refuses() {
  # A malformed pin, including a name omp rejects as a Windows reserved device
  # name, refuses before any record or launch, naming the file.
  local world out status pin n=0
  for pin in 'Speak4; rm -rf /' aux nul.x com7; do
    n=$((n + 1))
    world=$(make_omp_secondmate_world "secondmate-omp-profile-bad-$n")
    mkdir -p "$world/home/config/secondmate-accounts/sm"
    printf '%s\n' "$pin" > "$world/home/config/secondmate-accounts/sm/omp-profile"
    out=$(run_omp_secondmate_spawn "$world" omp --secondmate)
    status=$?
    expect_code 1 "$status" "a malformed omp profile pin ($pin) must refuse the spawn: $out"
    assert_contains "$out" "$world/home/config/secondmate-accounts/sm/omp-profile must hold one omp profile name" \
      "the refusal must name the malformed pin file ($pin): $out"
    assert_absent "$world/home/state/sm.meta" "a refused spawn ($pin) must publish no sm.meta"
    [ ! -s "$world/launch.log" ] || fail "a refused spawn ($pin) must record no launch: $(cat "$world/launch.log")"
  done
  pass "fm-spawn: a malformed or reserved omp profile pin refuses before any record or launch"
}

# --- 3. Busy state -------------------------------------------------------------

drive_omp_ext() {  # <ext-path> <mode>
  EXT_PATH="$1" MODE="$2" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.env.EXT_PATH).href);
const handlers = {};
mod.default({ on: (name, fn) => { handlers[name] = fn; } });
// ctx.isIdle() reads false at a natural TUI agent_end on omp; the extension
// must go idle on a plain agent_end regardless of it.
const ctx = { isIdle: () => false };
switch (process.env.MODE) {
  case "handlers": console.log(Object.keys(handlers).sort().join(" ")); break;
  case "agent-start": await handlers["agent_start"]({ type: "agent_start" }, ctx); break;
  case "end-continuing": await handlers["agent_end"]({ type: "agent_end", willContinue: true }, ctx); break;
  case "end-final": await handlers["agent_end"]({ type: "agent_end" }, ctx); break;
  case "turn-end": await handlers["turn_end"]({ type: "turn_end", turnIndex: 0 }, ctx); break;
  default: throw new Error("unknown mode " + process.env.MODE);
}
if (process.env.MODE === "turn-end") {
  await new Promise((resolve) => setTimeout(resolve, 200));
}
EOF
}

test_busy_extension_lifecycle() {
  local rec id=omp-busy-q5 out state ext
  rec=$(make_spawn_case busy omp "$id")
  read_case_record "$rec"
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp)
  expect_code 0 $? "omp spawn should succeed: $out"
  state="$HOME_DIR/state"
  ext="$state/$id.omp-ext.ts"
  assert_present "$ext" "omp spawn did not write the per-task extension"
  out=$(drive_omp_ext "$ext" handlers) || fail "handler listing failed: $out"
  case " $out " in
    *" agent_settled "*) fail "the omp extension must not listen for agent_settled (omp has no such event)" ;;
  esac
  for handler in agent_start agent_end turn_end; do
    case " $out " in
      *" $handler "*) ;;
      *) fail "the omp extension must register $handler, got '$out'" ;;
    esac
  done

  rm -f "$state/$id.turn-ended"
  out=$(drive_omp_ext "$ext" turn-end) || fail "turn_end drive failed: $out"
  [ -f "$state/$id.turn-ended" ] || fail "turn_end no longer touches the notification marker"
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "busy fm-spawn" ] || fail "turn_end must stay a notification, not a state edge"

  out=$(drive_omp_ext "$ext" agent-start) || fail "agent_start drive failed: $out"
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "busy omp-ext" ] || fail "agent_start must classify 'busy omp-ext'"

  out=$(drive_omp_ext "$ext" end-continuing) || fail "continuing agent_end drive failed: $out"
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "busy omp-ext" ] || fail "agent_end with willContinue must stay busy (a session_stop continuation is coming)"

  out=$(drive_omp_ext "$ext" end-final) || fail "final agent_end drive failed: $out"
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "idle omp-ext" ] || fail "a plain agent_end must classify 'idle omp-ext'"

  # A record from another harness's writer is never trusted for omp.
  fm_busy_source_trusted omp pi-ext && fail "omp must not trust the Pi extension's records"
  fm_busy_source_trusted omp omp-ext || fail "omp must trust its own extension's records"
  pass "omp extension: agent_start busy, willContinue stays busy, plain agent_end idle, turn_end a notification"
}

# --- 4. Control, composer, supervision model -----------------------------------

test_control_composer_and_model_tables() {
  [ "$(fm_control_exit_command omp)" = /quit ] || fail "omp exit command must be /quit"
  [ "$(fm_control_interrupt_key omp)" = Escape ] || fail "omp interrupt key must be Escape"
  [ "$(fm_control_interrupt_repeat omp)" = 1 ] || fail "omp interrupts on a single press"
  [ -z "$(fm_control_interrupt_clear_key omp)" ] || fail "omp leaves its composer empty and needs no clear key"
  [ "$(fm_control_harness_wiring_paths omp /wt /st id1)" = "/st/id1.omp-ext.ts" ] || fail "omp wiring path must be the state-resident extension"
  printf 'Working…\n' | fm_busy_lines_match omp || fail "omp busy regex must match the TUI ellipsis form"
  printf 'Working...\n' | fm_busy_lines_match omp && fail "omp busy regex must not match the three-dot form no supervised pane renders"
  printf ' ⠧ 11s  · gpt-6-astra\n' | fm_busy_lines_match omp || fail "omp busy regex must match the braille spinner plus elapsed cell"
  printf ' ⣾ 3s  · gpt-6-astra\n' | fm_busy_lines_match omp || fail "omp busy regex must match the status-set spinner frames, not only the activity set"
  printf ' 󰵗  · gpt-6-astra · 36.7%%/41K\n' | fm_busy_lines_match omp && fail "an idle omp status row must not read busy"
  printf 'esc to interrupt\n' | fm_busy_lines_match omp && fail "omp must not borrow Claude's footer"
  local bin out
  bin=$(make_named_shells "$TMP_ROOT/named-model")
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u FM_SUPERVISION_MODEL \
    "$bin/omp" -c '. "$1"; fm_supervision_model' _ "$ROOT/bin/fm-wake-lib.sh")
  [ "$out" = extension ] || fail "an omp primary must run the extension supervision model, got '$out'"
  pass "control, composer, and supervision-model tables carry omp's verified values"
}

# --- 5. Ownership proof --------------------------------------------------------

# Stand up the durable evidence a live omp session leaves behind: both tracked
# extensions under the case root and one marker per extension recording that
# build plus the session pid in state/.lock.
record_omp_session() {  # <root> <home> <session-pid> [omit] [drift]
  local root=$1 home=$2 session_pid=$3 omit=${4:-} drift=${5:-} pair source marker version
  mkdir -p "$root/.omp/extensions" "$home/state"
  for pair in \
    "fm-primary-omp-watch.ts:.omp-watch-extension-loaded:watch" \
    "fm-primary-turnend-guard.ts:.omp-turnend-extension-loaded:turnend"; do
    source=${pair%%:*}
    marker=${pair#*:}; marker=${marker%%:*}
    printf '// %s\n' "${pair##*:}" > "$root/.omp/extensions/$source"
    [ "$omit" = "${pair##*:}" ] && continue
    if [ "$drift" = "${pair##*:}" ]; then
      version="sha256:0000000000000000000000000000000000000000000000000000000000000000"
    else
      version=$(bash -c '. "$1"; fm_pi_extension_version "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$root/.omp/extensions/$source") || return 1
    fi
    printf '%s\n%s\n' "$version" "$session_pid" > "$home/state/$marker"
  done
  printf '%s\n' "$session_pid" > "$home/state/.lock"
}

owns() {  # <root> <home>
  bash -c '. "$1"; fm_omp_extension_owns_supervision "$2" "$3"' _ "$ROOT/bin/fm-wake-lib.sh" "$2/state" "$1"
}

test_ownership_proof_is_omp_keyed() {
  local root home pid
  sleep 60 &
  pid=$!
  root="$TMP_ROOT/own/root"; home="$TMP_ROOT/own/home"
  record_omp_session "$root" "$home" "$pid" || fail "could not record the omp session"
  owns "$root" "$home" || fail "a live session that loaded both omp extensions must own supervision"
  bash -c '. "$1"; fm_pi_extension_owns_supervision "$2" "$3"' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$root" \
    && fail "omp markers must never satisfy the Pi proof"
  bash -c '. "$1"; fm_extension_owns_supervision "$2" "$3"' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$root" \
    || fail "the shared extension proof must accept the omp pair"

  root="$TMP_ROOT/own-drift/root"; home="$TMP_ROOT/own-drift/home"
  record_omp_session "$root" "$home" "$pid" "" watch || fail "could not record the drifted session"
  owns "$root" "$home" && fail "a session that loaded an older watch build must not own supervision"
  root="$TMP_ROOT/own-omit/root"; home="$TMP_ROOT/own-omit/home"
  record_omp_session "$root" "$home" "$pid" turnend || fail "could not record the partial session"
  owns "$root" "$home" && fail "a session missing the turn-end guard extension must not own supervision"
  root="$TMP_ROOT/own-dead/root"; home="$TMP_ROOT/own-dead/home"
  record_omp_session "$root" "$home" "$pid" || fail "could not record the dead session"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  owns "$root" "$home" && fail "a dead session must not own supervision"

  # The pull-guard verdict tolerates the extension's own hand-off only with the proof.
  sleep 60 &
  pid=$!
  root="$TMP_ROOT/own-verdict/root"; home="$TMP_ROOT/own-verdict/home"
  record_omp_session "$root" "$home" "$pid" || fail "could not record the verdict session"
  touch "$home/state/.last-watcher-beat"
  local verdict
  verdict=$(FM_SUPERVISION_MODEL=extension FM_HOME="$home" bash -c '
    . "$1"; fm_watcher_supervision_verdict "$2" "$3" 999 "$4" "$5"; printf "%s %s" "$FM_WATCHER_VERDICT_OK" "$FM_WATCHER_VERDICT_REASON"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$root/bin/fm-watch.sh" "$home" "$root")
  [ "${verdict%% *}" = true ] || fail "an unheld lock with a fresh beacon and the omp proof must be healthy, got '$verdict'"
  rm -f "$home/state/.omp-turnend-extension-loaded"
  verdict=$(FM_SUPERVISION_MODEL=extension FM_HOME="$home" bash -c '
    . "$1"; fm_watcher_supervision_verdict "$2" "$3" 999 "$4" "$5"; printf "%s %s" "$FM_WATCHER_VERDICT_OK" "$FM_WATCHER_VERDICT_REASON"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$root/bin/fm-watch.sh" "$home" "$root")
  [ "$verdict" = "false no-watcher" ] || fail "without the proof the same hand-off must alarm as no-watcher, got '$verdict'"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "fm-wake-lib: the omp ownership proof is keyed on its own extensions and gates the hand-off tolerance"
}

# --- 6. The tracked primary extensions over a fake omp API ----------------------

install_omp_extension_fixture() {  # <repo>
  local repo=$1
  mkdir -p "$repo/.omp/extensions" "$repo/.pi/extensions/lib" "$repo/bin" "$repo/node_modules/typebox"
  cp "$ROOT/.omp/extensions/fm-primary-turnend-guard.ts" "$ROOT/.omp/extensions/fm-primary-omp-watch.ts" "$repo/.omp/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$repo/.pi/extensions/lib/"
  cp "$ROOT/bin/fm-operational-input.sh" "$ROOT/bin/fm-supervision-engine-lib.sh" "$repo/bin/"
  cp "$ROOT/bin/fm-handoff-journal-lib.sh" "$ROOT/bin/fm-classify-lib.sh" "$repo/bin/"
  chmod +x "$repo/bin/fm-operational-input.sh"
  printf '{"name":"typebox","type":"module","exports":"./index.js"}\n' > "$repo/node_modules/typebox/package.json"
  printf 'export const Type = { Object(p) { return { type: "object", properties: p }; } };\n' > "$repo/node_modules/typebox/index.js"
}

test_turnend_guard_extension_compels_one_continuation() {
  local repo home out status
  repo="$TMP_ROOT/guard/repo"; home="$TMP_ROOT/guard/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
payload=$(cat); printf '%s\n' "$payload" >> "${FM_GUARD_LOG:?}"
case "$payload" in *'"stop_hook_active":true'*) exit 0 ;; esac
printf 'guard says: repair with fm_watch_arm_omp\n' >&2; exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
case "$*" in *fm-watch-arm.sh*'&'*) printf 'fm watcher-arm seatbelt: blocked\n' >&2; exit 2 ;; esac; exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-cd-pretool-check.sh"
  # shellcheck disable=SC2016 # $2 expands in the generated script
  printf '#!/usr/bin/env bash\nprintf "OMP DIGEST source=%%s\\n" "$2"\n' > "$repo/bin/fm-sessionstart-run.sh"
  chmod +x "$repo/bin/"*.sh
  out=$(FM_GUARD_LOG="$TMP_ROOT/guard/guard.log" FM_HOME="$home" EXT="$repo/.omp/extensions/fm-primary-turnend-guard.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { readFileSync, existsSync } from "node:fs";
const handlers = new Map();
const pi = { on(e, h) { handlers.set(e, h); }, sendMessage() {} };
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
for (const name of ["session_start", "before_agent_start", "session_compact", "session_shutdown", "tool_call", "session_stop"]) {
  if (!handlers.has(name)) throw new Error(`${name} handler was not registered`);
}
if (handlers.has("agent_settled")) throw new Error("omp guard must not listen for agent_settled");
const ctx = { sessionManager: { getSessionId: () => "s1" } };
handlers.get("session_start")({ type: "session_start" }, ctx);
const first = await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: "hi" }, ctx);
if (!first?.message?.content?.includes("FIRSTMATE_OP: v1 session-start: OMP DIGEST source=startup")) throw new Error(`first start did not deliver a startup digest: ${JSON.stringify(first)}`);
if (first.message.display !== false || first.message.customType !== "firstmate-sessionstart-nudge") throw new Error("digest message lost its persistent shape");
// A later in-process session_start is a replacement and maps to clear.
handlers.get("session_start")({ type: "session_start" }, ctx);
const second = await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: "hi" }, ctx);
if (!second?.message?.content?.includes("source=clear")) throw new Error(`in-process replacement did not map to clear: ${JSON.stringify(second)}`);
const allowed = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "ls" } }, {});
if (allowed.block) throw new Error("an ordinary command was blocked");
const blocked = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "bin/fm-watch-arm.sh &" } }, {});
if (blocked.block !== true || !blocked.reason.includes("seatbelt")) throw new Error(`backgrounded arm was not blocked: ${JSON.stringify(blocked)}`);
const r1 = await handlers.get("session_stop")({ type: "session_stop", stop_hook_active: false }, {});
if (r1?.continue !== true) throw new Error(`guard exit 2 did not compel a continuation: ${JSON.stringify(r1)}`);
if (!r1.additionalContext.startsWith("⁣FIRSTMATE_OP: v1 turn-end-guard: ")) throw new Error(`continuation context is not typed operational input: ${r1.additionalContext}`);
if (!r1.additionalContext.includes("TURN WOULD END BLIND") || !r1.additionalContext.includes("repair with fm_watch_arm_omp")) throw new Error("continuation dropped the guard text");
const r2 = await handlers.get("session_stop")({ type: "session_stop", stop_hook_active: true }, {});
if (r2 !== undefined) throw new Error(`the flagged second stop must stand down, got ${JSON.stringify(r2)}`);
const payloads = readFileSync(process.env.FM_GUARD_LOG, "utf8").trim().split("\n");
if (payloads.join("|") !== '{"stop_hook_active":false}|{"stop_hook_active":true}') throw new Error(`guard payloads were ${payloads.join("|")}`);
if (!existsSync(`${process.env.FM_HOME}/state/.omp-turnend-extension-loaded`)) throw new Error("loaded marker was not written");
await handlers.get("session_shutdown")({}, {});
EOF
)
  status=$?
  expect_code 0 "$status" "omp turn-end guard extension contract: $out"
  [ -z "$out" ] || fail "omp guard extension test printed output: $out"
  pass ".omp turn-end guard: digest delivery, seatbelt block, one compelled continuation, flagged stop stands down"
}

test_watch_extension_arms_and_delivers() {
  local repo home out status
  repo="$TMP_ROOT/watch/repo"; home="$TMP_ROOT/watch/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  # The first arm child closes with one actionable reason; every successor
  # stays up, so exactly one wake exists to consume.
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
if [ ! -e "${FM_HOME:?}/state/.e2e-fired" ]; then
  : > "$FM_HOME/state/.e2e-fired"
  sleep 1
  printf 'signal: omp-e2e done\n'
  exit 0
fi
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, existsSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; let command = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand(n, o) { if (n === "fm-watch-arm-omp") command = o.handler; },
  registerTool(t) { tool = t; },
  // omp sendUserMessage returns synchronously, not a promise.
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
if (!tool || tool.name !== "fm_watch_arm_omp") throw new Error("fm_watch_arm_omp was not registered");
if (!command) throw new Error("/fm-watch-arm-omp was not registered");
if (tool.parameters?.type !== "object") throw new Error("tool parameters must be an empty object schema");
const result = await tool.execute();
if (!/^watcher: started omp extension arm child 1;/.test(result.content[0].text)) throw new Error(`unexpected arm result: ${result.content[0].text}`);
const marker = readFileSync(`${process.env.FM_HOME}/state/.omp-watch-extension-loaded`, "utf8").split("\n");
if (marker[1] !== String(process.pid)) throw new Error("loaded marker must record the session pid");
const again = await tool.execute();
if (!/^watcher: unchanged - omp extension already owns an arm child/.test(again.content[0].text)) throw new Error(`redundant arm was not an ownership no-op: ${again.content[0].text}`);
await new Promise((r) => setTimeout(r, 2500));
if (sent.length !== 1) throw new Error(`expected one follow-up wake, saw ${sent.length}: ${JSON.stringify(sent)}`);
if (!sent[0].m.startsWith("⁣FIRSTMATE_OP: v1 watcher: FIRSTMATE WATCHER WAKE: signal: omp-e2e done")) throw new Error(`unexpected wake text: ${sent[0].m}`);
if (sent[0].o?.deliverAs !== "followUp") throw new Error("wake must be delivered as a follow-up");
// The wake is consumed when omp starts the next run with that exact prompt.
await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: sent[0].m }, {});
await handlers.get("session_shutdown")({}, {});
if (existsSync(`${process.env.FM_HOME}/state/extensions/omp-primary-watch/session-replacement-actionable.json`)) throw new Error("a consumed wake must not ride the replacement handoff");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension contract: $out"
  [ -z "$out" ] || fail "omp watch extension test printed output: $out"
  pass ".omp watch extension: fm_watch_arm_omp arms once, repeats as a no-op, and delivers an actionable close as one follow-up"
}

# An arm child that has exited but whose close event has not fired because a
# straggler still holds its stdio pipes must not keep the single-flight slot.
# Before this case the repair call answered "unchanged" and started nothing
# until that close finally fired, which is the stuck fm_watch_arm_omp symptom.
test_watch_extension_repairs_a_dead_but_unclosed_arm_child() {
  local repo home log out status
  repo="$TMP_ROOT/watch-dead-child/repo"; home="$TMP_ROOT/watch-dead-child/home"; log="$TMP_ROOT/watch-dead-child/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
if [ ! -e "${FM_HOME:?}/state/.dead-child-fired" ]; then
  : > "$FM_HOME/state/.dead-child-fired"
  printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-dead\n' "$$"
  # Keep stdout/stderr open after this arm exits, so no close event can free
  # the slot: only the liveness check can.
  sleep 20 &
  exit 0
fi
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-live\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, existsSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null;
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage() { return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const waitFor = async (cond, label) => {
  for (let i = 0; i < 100; i += 1) {
    if (cond()) return;
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error(label);
};
const armRows = () => existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n").filter(Boolean)
  : [];
const first = await tool.execute();
if (!/^watcher: started omp extension arm child 1;/.test(first.content[0].text)) throw new Error(`the first arm did not start: ${first.content[0].text}`);
await waitFor(() => armRows().length === 1, "the first arm child never launched");
// Let the first arm exit. Its straggler keeps the pipes open, so no close
// event fires and the slot still holds a child whose process is gone.
await new Promise((r) => setTimeout(r, 500));
const repaired = await tool.execute();
if (!/^watcher: started omp extension arm child 2;/.test(repaired.content[0].text)) {
  throw new Error(`a dead-but-unclosed arm child kept the slot: ${repaired.content[0].text}`);
}
await waitFor(() => armRows().length === 2, `the repair did not start a fresh arm: ${armRows().join(" | ")}`);
await new Promise((r) => setTimeout(r, 300));
if (armRows().length !== 2) throw new Error(`the abandoned child launched a stale retry: ${armRows().join(" | ")}`);
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension dead-child repair: $out"
  [ -z "$out" ] || fail "omp watch extension dead-child repair test printed output: $out"
  pass ".omp watch extension: a dead-but-unclosed arm child is an empty slot the repair call recovers"
}

# A resumed omp process starts under a .lock naming the previous, dead harness
# pid. session_start must reclaim only a lock the shared verdict proves stale,
# through bin/fm-lock.sh, and then arm without waiting for a model turn.
test_watch_extension_reclaims_a_stale_lock_on_session_start() {
  local repo home log out status
  repo="$TMP_ROOT/watch-lock/repo"; home="$TMP_ROOT/watch-lock/home"; log="$TMP_ROOT/watch-lock/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-session-lock-lib.sh" <<'SH'
#!/usr/bin/env bash
# Test double for the shared reclaim verdict's only observable here: a live
# foreign owner blocks, anything else is reclaimable.
fm_session_lock_pid_blocks_reclaim() {
  [ -n "${FM_TEST_LIVE_LOCK_PID:-}" ] && [ "$1" = "$FM_TEST_LIVE_LOCK_PID" ] && return 0
  return 1
}
SH
  cat > "$repo/bin/fm-lock.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_TEST_LOCK_PID:?}" > "${FM_STATE_OVERRIDE:?}/.lock"
SH
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-lock\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/"*.sh
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { spawn, spawnSync } from "node:child_process";
import { writeFileSync, existsSync, readFileSync } from "node:fs";
const lock = `${process.env.FM_HOME}/state/.lock`;
process.env.FM_TEST_LOCK_PID = String(process.pid);
const handlers = new Map();
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool() {},
  sendUserMessage() { return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const waitFor = async (cond, label) => {
  for (let i = 0; i < 100; i += 1) {
    if (cond()) return;
    await sleep(50);
  }
  throw new Error(label);
};
const armRows = () => existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n").filter(Boolean)
  : [];

// A live foreign owner holds the lock: never reclaim or arm over it.
const foreign = spawn("sleep", ["30"]);
writeFileSync(lock, `${foreign.pid}\n`);
process.env.FM_TEST_LIVE_LOCK_PID = String(foreign.pid);
await handlers.get("session_start")({ type: "session_start" }, {});
await sleep(500);
if (armRows().length !== 0) throw new Error(`a live foreign lock was armed over: ${armRows().join(" | ")}`);
if (readFileSync(lock, "utf8").trim() !== String(foreign.pid)) throw new Error("a live foreign lock was rewritten");
const foreignExited = new Promise((r) => foreign.once("exit", r));
foreign.kill("SIGKILL");
await foreignExited;

// The recorded holder is dead: reclaim it and arm with no model turn.
process.env.FM_TEST_LIVE_LOCK_PID = "";
writeFileSync(lock, `${foreign.pid}\n`);
await handlers.get("session_start")({ type: "session_start" }, {});
await waitFor(() => armRows().length === 1, "a provably stale lock was not reclaimed into an arm");
if (readFileSync(lock, "utf8").trim() !== String(process.pid)) throw new Error("the reclaimed lock does not name this session");
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension stale-lock reclaim: $out"
  [ -z "$out" ] || fail "omp watch extension stale-lock reclaim test printed output: $out"
  pass ".omp watch extension: session_start reclaims only a provably stale lock and arms"
}

# Idle self-healing: the reconcile tick arms on a stale beacon only when
# supervision is needed and no live child or retry already owns the slot, and
# a second tick never overlaps an owned arm.
test_watch_extension_reconciles_idle_supervision() {
  local repo home log beatlog out status
  repo="$TMP_ROOT/watch-reconcile/repo"; home="$TMP_ROOT/watch-reconcile/home"
  log="$TMP_ROOT/watch-reconcile/arm.log"; beatlog="$TMP_ROOT/watch-reconcile/beat.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-watcher-beat-check.sh" <<'SH'
#!/usr/bin/env bash
[ -e "${FM_HOME:?}/state/.need-watch" ] || exit 0
printf 'beat-check\n' >> "${FM_BEAT_LOG:?}"
exit 1
SH
  cat > "$repo/bin/fm-wake-lib.sh" <<'SH'
#!/usr/bin/env bash
fm_afk_daemon_owns_supervision() { [ -e "${FM_HOME:?}/state/.test-away-owns" ]; }
SH
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-reconcile\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/"*.sh
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_BEAT_LOG="$beatlog" FM_OMP_WATCH_RECONCILE_SECS=1 FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, existsSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const pi = { on() {}, registerCommand() {}, registerTool() {}, sendUserMessage() { return undefined; } };
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const waitFor = async (cond, label) => {
  for (let i = 0; i < 100; i += 1) {
    if (cond()) return;
    await sleep(50);
  }
  throw new Error(label);
};
const armRows = () => existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n").filter(Boolean)
  : [];
// Healthy or idle: the tick runs but starts nothing.
await sleep(1400);
if (armRows().length !== 0) throw new Error(`an idle tick armed supervision: ${armRows().join(" | ")}`);
// A stale beacon with supervision needed starts exactly one arm.
writeFileSync(`${process.env.FM_HOME}/state/.need-watch`, "");
await waitFor(() => armRows().length === 1, "the reconcile tick did not arm on a stale beacon");
// A second tick must not overlap the live arm child it just started.
await sleep(1400);
if (armRows().length !== 1) throw new Error(`the reconcile tick overlapped an owned arm: ${armRows().join(" | ")}`);
if (!existsSync(process.env.FM_BEAT_LOG)) throw new Error("the reconcile tick never ran the beacon check");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension idle reconcile: $out"
  [ -z "$out" ] || fail "omp watch extension idle reconcile test printed output: $out"
  pass ".omp watch extension: an idle reconcile arms one cycle on a stale beacon and never overlaps an owned arm"
}

# An arm child that prints an actionable line and exits behind a straggler that
# keeps its stdio pipes open never fires a close event, so the ordinary
# delivery path cannot run. The stranded wake must still reach main from the
# idle reconcile, which also restores and owns a verified successor.
test_watch_extension_reconciles_a_stranded_actionable() {
  local repo home log out status
  repo="$TMP_ROOT/watch-stranded/repo"; home="$TMP_ROOT/watch-stranded/home"; log="$TMP_ROOT/watch-stranded/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-watcher-beat-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$repo/bin/fm-wake-lib.sh" <<'SH'
#!/usr/bin/env bash
fm_afk_daemon_owns_supervision() { return 1; }
SH
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
if [ ! -e "${FM_HOME:?}/state/.stranded-fired" ]; then
  : > "$FM_HOME/state/.stranded-fired"
  printf 'signal: stranded wake\n'
  # Keep stdout/stderr open after this arm exits, so no close event can run
  # the delivery path: only the liveness check and idle reconcile can.
  sleep 20 &
  exit 0
fi
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-stranded\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/"*.sh
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_WATCH_RECONCILE_SECS=1 FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, existsSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const sent = []; let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const waitFor = async (cond, label) => {
  for (let i = 0; i < 120; i += 1) {
    if (cond()) return;
    await sleep(50);
  }
  throw new Error(label);
};
const armRows = () => existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n").filter(Boolean)
  : [];
const first = await tool.execute();
if (!/^watcher: started omp extension arm child 1;/.test(first.content[0].text)) throw new Error(`the first arm did not start: ${first.content[0].text}`);
await waitFor(() => armRows().length === 1, "the first arm child never launched");
// No close event ever fires for this arm; only the idle reconcile can deliver.
await waitFor(() => sent.length === 1, `the idle reconcile never delivered the stranded wake (arms: ${armRows().join(" | ")})`);
if (!sent[0].m.includes("signal: stranded wake")) throw new Error(`unexpected wake text: ${sent[0].m}`);
if (sent[0].o?.deliverAs !== "followUp") throw new Error("the stranded wake must be delivered as a follow-up");
await waitFor(() => armRows().length === 2, `the reconcile did not restore a successor arm: ${armRows().join(" | ")}`);
const again = await tool.execute();
if (!/^watcher: unchanged - omp extension already owns an arm child/.test(again.content[0].text)) {
  throw new Error(`the reconcile did not own a successor arm: ${again.content[0].text}`);
}
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension stranded actionable: $out"
  [ -z "$out" ] || fail "omp watch extension stranded actionable test printed output: $out"
  pass ".omp watch extension: the idle reconcile delivers a dead-but-unclosed arm's stranded wake and owns its successor"
}

# Away and quiet mode hand triage and arming to their daemon: while the shared
# fm_afk_daemon_owns_supervision test says it owns supervision, the idle
# reconcile must stand down even with a stale beacon.
test_watch_extension_reconcile_stands_down_for_the_away_owner() {
  local repo home log out status
  repo="$TMP_ROOT/watch-away-owner/repo"; home="$TMP_ROOT/watch-away-owner/home"; log="$TMP_ROOT/watch-away-owner/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  printf 'away\n' > "$home/state/.afk"
  : > "$home/state/.test-away-owns"
  : > "$home/state/.need-watch"
  cat > "$repo/bin/fm-watcher-beat-check.sh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  cat > "$repo/bin/fm-wake-lib.sh" <<'SH'
#!/usr/bin/env bash
fm_afk_daemon_owns_supervision() { [ -e "${FM_HOME:?}/state/.test-away-owns" ]; }
SH
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
sleep 30
SH
  chmod +x "$repo/bin/"*.sh
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_WATCH_RECONCILE_SECS=1 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, existsSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const pi = { on() {}, registerCommand() {}, registerTool() {}, sendUserMessage() { return undefined; } };
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await new Promise((r) => setTimeout(r, 1500));
if (existsSync(process.env.FM_ARM_LOG) && readFileSync(process.env.FM_ARM_LOG, "utf8").trim()) {
  throw new Error(`the reconcile armed over the away owner: ${readFileSync(process.env.FM_ARM_LOG, "utf8").trim()}`);
}
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension away-owner stand-down: $out"
  [ -z "$out" ] || fail "omp watch extension away-owner stand-down test printed output: $out"
  pass ".omp watch extension: the idle reconcile stands down while the away/quiet daemon owns supervision"
}

# omp emits session_shutdown for ordinary replacement and terminal quit alike. A
# shutdown with no later session_start in the same process leaves the bound
# generation stopped, and before this case the repair tool answered "omp session
# is shutting down" forever while the session was alive. The explicit tool and
# command must each revive a fresh generation and arm, the pending replacement
# handoff must replay into it, and a stopped generation must still never arm on
# its own.
test_watch_extension_recovers_from_a_shutdown_without_session_start() {
  local repo home log out status
  repo="$TMP_ROOT/watch-revive/repo"; home="$TMP_ROOT/watch-revive/home"; log="$TMP_ROOT/watch-revive/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  # The first cycle closes with one actionable reason; its successor stays up.
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
if [ ! -e "${FM_HOME:?}/state/.first-cycle-fired" ]; then
  : > "$FM_HOME/state/.first-cycle-fired"
  printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
  sleep 1
  printf 'signal: omp-e2e done\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-%s\n' "$$" "$$"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
const home = process.env.FM_HOME;
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const handoff = `${home}/state/extensions/omp-primary-watch/session-replacement-actionable.json`;
const handlers = new Map(); let tool = null; let command = null; const sent = []; const notices = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand(n, o) { if (n === "fm-watch-arm-omp") command = o.handler; },
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const ctx = { ui: { notify(m, t) { notices.push({ m, t }); } } };
const waitFor = async (cond, label) => {
  for (let i = 0; i < 100; i += 1) {
    if (cond()) return;
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error(label);
};
const armRows = () => existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n").filter(Boolean)
  : [];

const first = await tool.execute();
if (!/^watcher: started omp extension arm child [0-9]+;/.test(first.content[0].text)) throw new Error(`the first explicit arm did not start a watcher: ${first.content[0].text}`);
await waitFor(() => sent.length === 1, `the first cycle's actionable close was not delivered: ${JSON.stringify(sent)}`);
if (!sent[0].m.includes("signal: omp-e2e done")) throw new Error(`the first wake lost its reason: ${sent[0].m}`);

// A shutdown with no later session_start leaves the bound generation stopped.
await handlers.get("session_shutdown")({}, {});
if (!existsSync(handoff)) throw new Error("an unconsumed wake did not ride the replacement handoff");
const stoppedRows = armRows().length;
await new Promise((r) => setTimeout(r, 400));
if (armRows().length !== stoppedRows) throw new Error(`a stopped generation armed on its own: ${armRows().join(" | ")}`);

const revived = await tool.execute();
if (revived.content[0].text.includes("omp session is shutting down")) throw new Error(`the repair tool stayed wedged after shutdown-without-start: ${revived.content[0].text}`);
if (!/^watcher: started omp extension arm child [0-9]+;/.test(revived.content[0].text)) throw new Error(`the revived generation did not arm: ${revived.content[0].text}`);
await waitFor(() => sent.length === 2, `the revived generation did not replay the pending wake: ${JSON.stringify(sent)}`);
if (!sent[1].m.includes("signal: omp-e2e done")) throw new Error(`the replayed wake lost its reason: ${sent[1].m}`);

await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: sent[1].m }, {});
if (existsSync(handoff)) throw new Error("a consumed replay still rode the replacement handoff");

// The command is the other explicit repair path.
await handlers.get("session_shutdown")({}, {});
await command("", ctx);
if (notices.length !== 1 || notices[0].t !== "info" || notices[0].m.includes("omp session is shutting down") || !/^watcher: started omp extension arm child [0-9]+;/.test(notices[0].m)) {
  throw new Error(`the command did not revive the stopped generation: ${JSON.stringify(notices)}`);
}
const expectedRows = stoppedRows + 2;
await waitFor(() => armRows().length === expectedRows, `expected ${expectedRows} arm launches, saw ${armRows().join(" | ")}`);
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension shutdown revival: $out"
  [ -z "$out" ] || fail "omp watch extension shutdown revival test printed output: $out"
  pass ".omp watch extension: an explicit tool or command revives supervision after a shutdown with no session start"
}

# A recovery marker that advanced mid-restore supersedes the in-flight delivery:
# the arm layer answers the handling confirmation with status 3 (generation
# mismatch), so the wake must reach main once with no rejection appendix, the
# confirmation must not be retried, the pending record must finish when main
# consumes the wake, and the confirm result must land in the opt-in log.
test_watch_extension_superseded_delivery_has_no_rejection_appendix() {
  local repo home log out status extension_log
  repo="$TMP_ROOT/watch-superseded/repo"; home="$TMP_ROOT/watch-superseded/home"; log="$TMP_ROOT/watch-superseded/arm.log"
  extension_log="$home/state/.watch-extension.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then
  printf 'superseded generation=%s watcher=%s\n' "$2" "$4" >> "${FM_ARM_LOG:?}"
  exit 3
fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
if [ ! -e "${FM_HOME:?}/state/.first-cycle-fired" ]; then
  : > "$FM_HOME/state/.first-cycle-fired"
  printf 'watcher: started pid=%s (beacon 0s) recovery-generation=stale-generation\n' "$$"
  sleep 1
  printf 'check: rearm-resurface\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=successor-generation\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_WATCH_EXTENSION_LOG_KEEP_LINES=50 FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
const home = process.env.FM_HOME;
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const handoff = `${home}/state/extensions/omp-primary-watch/session-replacement-actionable.json`;
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 100 && sent.length < 1; i += 1) await new Promise((r) => setTimeout(r, 100));
if (sent.length !== 1) throw new Error(`expected one follow-up wake, saw ${sent.length}: ${JSON.stringify(sent)}`);
if (!sent[0].m.includes("check: rearm-resurface")) throw new Error(`the wake lost its reason: ${sent[0].m}`);
if (sent[0].m.includes("handling delivery confirmation was rejected")) {
  throw new Error(`a superseded delivery carried a rejection appendix: ${sent[0].m}`);
}
const rows = readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n");
const confirms = rows.filter((row) => row.startsWith("superseded "));
if (confirms.length !== 1) throw new Error(`a superseded confirmation must not be retried: ${rows.join(" | ")}`);
await new Promise((r) => setTimeout(r, 500));
if (sent.length !== 1) throw new Error(`the superseded wake was re-sent: ${JSON.stringify(sent)}`);
// Consuming the wake must finish the pending record for good.
await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: sent[0].m }, {});
await handlers.get("session_shutdown")({}, {});
if (existsSync(handoff)) throw new Error("a consumed superseded wake still rode the replacement handoff");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp must deliver a superseded wake with no rejection appendix: $out"
  [ -z "$out" ] || fail "omp superseded-delivery test printed output: $out"
  [ -f "$extension_log" ] || fail "omp extension recorded no bounded confirm log"
  grep -qF "result=superseded" "$extension_log" \
    || fail "extension log has no superseded confirm result: $(cat "$extension_log")"
  pass ".omp watch extension: a superseded handling confirmation delivers one plain wake, is not retried, and is logged"
}

# An opted-in home spawns the supervision host in the arm's place; its streamed
# status line drives readiness and the handling handoff, and a handed-back
# wake is delivered with every host line and the away note.
test_watch_extension_runs_the_supervision_host() {  # [away|quiet]
  local kind=${1:-away} repo home log out status f
  repo="$TMP_ROOT/watch-host-$kind/repo"; home="$TMP_ROOT/watch-host-$kind/home"; log="$TMP_ROOT/watch-host-$kind/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/supervision-host"
  if [ "$kind" = quiet ]; then
    # Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
    # QUIET): the extension asks the record owner, so the same handback carries
    # no away note.
    for f in fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh; do cp "$ROOT/bin/$f" "$repo/bin/$f"; done
    FM_HOME="$home" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
      || fail "fixture: could not record quiet mode"
  else
    : > "$home/state/.afk-contract"
  fi
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then
  printf 'confirmed generation=%s watcher=%s\n' "$2" "$4" >> "${FM_ARM_LOG:?}"
  exit 0
fi
printf 'plain-arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
exit 1
SH
  cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s args=%s primary=%s predecessor=%s\n' "$$" "$*" "${FM_SUPERVISION_HOST_PRIMARY:-}" \
  "${FM_WATCH_PREDECESSOR_ARM_PID:-none}" >> "${FM_ARM_LOG:?}"
if [ "$(grep -c '^host=' "$FM_ARM_LOG")" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  sleep 1
  printf 'signal: omp-host done\nsupervision-host: the away session could not take this wake: fixture; this wake is yours\nsupervision-host: outcome 1 for demo [captain]: fixture\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon fresh) recovery-generation=gen-2\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    RECORD_KIND="$kind" EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 60 && sent.length < 1; i += 1) await new Promise((r) => setTimeout(r, 100));
const rows = readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n");
if (rows.some((row) => row.startsWith("plain-arm="))) throw new Error(`an opted-in home ran the plain arm: ${rows.join(" | ")}`);
const hosts = rows.filter((row) => row.startsWith("host="));
if (hosts.length !== 2) throw new Error(`expected the host and one successor host, got: ${rows.join(" | ")}`);
if (!hosts.every((row) => / args=park --restart primary=omp /.test(row))) throw new Error(`the host must run as 'park --restart' with the omp pin: ${hosts.join(" | ")}`);
if (!/predecessor=[0-9]+$/.test(hosts[1])) throw new Error(`the successor host did not receive the closed host as its predecessor: ${hosts[1]}`);
if (!rows.includes(`confirmed generation=gen-2 watcher=${hosts[1].replace(/^host=([0-9]+).*/, "$1")}`)) {
  throw new Error(`the handling handoff was not confirmed against the successor host's cycle: ${rows.join(" | ")}`);
}
if (sent.length !== 1) throw new Error(`expected one follow-up wake, saw ${sent.length}: ${JSON.stringify(sent)}`);
for (const needle of [
  "signal: omp-host done",
  "supervision-host: the away session could not take this wake: fixture; this wake is yours",
  "supervision-host: outcome 1 for demo [captain]: fixture",
]) {
  if (!sent[0].m.includes(needle)) throw new Error(`the follow-up lacks '${needle}': ${sent[0].m}`);
}
const awayNote = sent[0].m.includes("not from the captain: it is not a return");
if (process.env.RECORD_KIND === "quiet" ? awayNote : !awayNote) {
  throw new Error(`the away note must appear exactly under an away record (${process.env.RECORD_KIND}): ${sent[0].m}`);
}
await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: sent[0].m }, {});
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension host mode ($kind record): $out"
  [ -z "$out" ] || fail "omp watch extension host test printed output: $out"
  pass ".omp watch extension: an opted-in home runs the supervision host and relays every host line ($kind record)"
}

# The omp owner stays file-gated: a home without config/supervision-host, or
# one opted out by config/supervision-host-off, spawns the plain arm and never the host.
test_watch_extension_keeps_the_arm_without_the_file_or_with_off() {
  local line label repo home log out status
  for line in - off; do
    label=${line#-}; label=${label:-absent}
    repo="$TMP_ROOT/watch-host-gate-$label/repo"; home="$TMP_ROOT/watch-host-gate-$label/home"; log="$TMP_ROOT/watch-host-gate-$label/arm.log"
    install_omp_extension_fixture "$repo"
    mkdir -p "$home/state" "$home/config"
    [ "$line" = - ] || : > "$home/config/supervision-host-off"
    cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
printf 'plain-arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
sleep 30
SH
    cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
sleep 30
SH
    chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
    out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" \
      EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { existsSync, writeFileSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null;
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage() { return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 60 && !existsSync(process.env.FM_ARM_LOG); i += 1) await new Promise((r) => setTimeout(r, 100));
const rows = existsSync(process.env.FM_ARM_LOG) ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n") : [];
if (rows.length === 0 || !rows.every((row) => row.startsWith("plain-arm="))) {
  throw new Error(`a home that does not run the host must spawn only the plain arm: ${rows.join(" | ")}`);
}
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
    status=$?
    expect_code 0 "$status" "omp watch extension gate ($label): $out"
    [ -z "$out" ] || fail "omp watch extension gate test printed output ($label): $out"
  done
  pass ".omp watch extension: a home without config/supervision-host or with an off file keeps the plain arm"
}

# A host cycle boundary can close with only a "supervision-host:" line; left
# unconsumed across a session replacement it rides the persisted handoff and
# the successor session loads and replays it.
test_watch_extension_replays_a_host_only_boundary_across_replacement() {
  local repo home log out status
  repo="$TMP_ROOT/watch-host-handoff/repo"; home="$TMP_ROOT/watch-host-handoff/home"; log="$TMP_ROOT/watch-host-handoff/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/supervision-host"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
exit 1
SH
  cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh) recovery-generation=gen-%s\n' "$$" "$$"
if [ "$(grep -c '^host=' "$FM_ARM_LOG")" -eq 1 ]; then
  sleep 1
  printf 'supervision-host: outcome 1 for demo [captain]: fixture boundary\n'
  exit 0
fi
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handoff = `${process.env.FM_HOME}/state/extensions/omp-primary-watch/session-replacement-actionable.json`;
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 60 && sent.length < 1; i += 1) await new Promise((r) => setTimeout(r, 100));
if (sent.length !== 1) throw new Error(`expected one boundary follow-up, saw ${sent.length}: ${JSON.stringify(sent)}`);
const boundary = "supervision-host: outcome 1 for demo [captain]: fixture boundary";
if (!sent[0].m.includes(boundary)) throw new Error(`the follow-up lacks the boundary line: ${sent[0].m}`);
// The session is replaced before omp consumes the boundary follow-up.
await handlers.get("session_shutdown")({}, {});
const stored = JSON.parse(readFileSync(handoff, "utf8"));
if (stored.pending.length !== 1 || !stored.pending[0].message.includes(boundary)) {
  throw new Error(`the unconsumed boundary did not ride the handoff: ${JSON.stringify(stored)}`);
}
await handlers.get("session_start")({ type: "session_start" }, {});
for (let i = 0; i < 60 && sent.length < 2; i += 1) await new Promise((r) => setTimeout(r, 100));
const replays = sent.slice(1);
if (replays.some((item) => item.m.includes("watcher: FAILED"))) throw new Error(`the successor failed to load the handoff: ${JSON.stringify(replays)}`);
if (replays.length !== 1 || !replays[0].m.includes(boundary)) throw new Error(`the successor did not replay the boundary: ${JSON.stringify(replays)}`);
await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: replays[0].m }, {});
await handlers.get("session_shutdown")({}, {});
if (existsSync(handoff)) throw new Error("a consumed replay must not ride the replacement handoff again");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension host-only handoff: $out"
  [ -z "$out" ] || fail "omp watch extension host-only handoff test printed output: $out"
  pass ".omp watch extension: a host-only boundary rides the replacement handoff and replays in the successor session"
}

# A host whose exit reaches the extension in separate stream chunks is
# delivered once at its close: a successor host whose status and signal lines
# land while the previous wake is still being delivered, with its outcome lines
# after a pause, reaches main as one follow-up carrying both.
test_watch_extension_delivers_a_split_host_close_whole() {
  local repo home log out status
  repo="$TMP_ROOT/watch-host-split/repo"; home="$TMP_ROOT/watch-host-split/home"; log="$TMP_ROOT/watch-host-split/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/supervision-host"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
exit 1
SH
  cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s\n' "$$" >> "${FM_ARM_LOG:?}"
started="watcher: started pid=$$ (beacon fresh) recovery-generation=gen-$$"
case "$(grep -c '^host=' "$FM_ARM_LOG")" in
  1)
    printf '%s\n' "$started"
    sleep 1
    printf 'signal: omp-host first\n'
    exit 0
    ;;
  2)
    printf '%s\nsignal: omp-host second\n' "$started"
    sleep 1
    printf 'supervision-host: outcome 2 for demo [captain]: fixture split\n'
    exit 0
    ;;
esac
printf '%s\n' "$started"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 80 && sent.length < 2; i += 1) await new Promise((r) => setTimeout(r, 100));
const second = sent.filter((item) => item.m.includes("signal: omp-host second"));
if (second.length !== 1) throw new Error(`expected one follow-up for the split close, saw ${second.length}: ${JSON.stringify(sent)}`);
if (!second[0].m.includes("supervision-host: outcome 2 for demo [captain]: fixture split")) {
  throw new Error(`the split close was delivered without its outcome line: ${second[0].m}`);
}
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension split host close: $out"
  [ -z "$out" ] || fail "omp watch extension split host close test printed output: $out"
  pass ".omp watch extension: a host close split across stream chunks reaches main as one whole follow-up"
}

# Drain <home>'s durable queue with the real drain, run the exact
# WAKE_ACK_REQUIRED command it prints, and prove the queue is empty after it.
ack_home_queue() {  # <home>
  local home=$1 ack_line seq gen
  ack_line=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" 2>&1 >"$home/drain.out" | grep '^WAKE_ACK_REQUIRED:' | head -n 1)
  [ -n "$ack_line" ] || fail "the drain printed no acknowledgement command: $(cat "$home/drain.out")"
  seq=$(printf '%s\n' "$ack_line" | sed -n 's/.*--ack-through \([0-9][0-9]*\).*/\1/p')
  gen=$(printf '%s\n' "$ack_line" | sed -n 's/.*--recovery-generation \([A-Za-z0-9._-]*\).*/\1/p')
  [ -n "$seq" ] && [ -n "$gen" ] || fail "the printed acknowledgement command is unreadable: $ack_line"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>&1 \
    || fail "the printed acknowledgement failed"
  [ ! -s "$home/state/.wake-queue" ] || fail "the acknowledgement left queue rows behind: $(cat "$home/state/.wake-queue")"
}

# One persistent alert must not take a supervisor turn per watcher cycle. Past a
# bounded number of deliveries of the same event inside the rolling window the
# extension sends one plain ceiling notice instead, suppresses every later
# delivery of that event until the window rolls, and leaves every durable queue
# row to the supervisor's drain. The close-to-delivery wait is journaled for
# each delivered wake so a future flood is measurable.
test_watch_extension_bounds_repeated_wakes_and_journals_latency() {
  local repo home log out status
  repo="$TMP_ROOT/watch-ceiling/repo"; home="$TMP_ROOT/watch-ceiling/home"; log="$TMP_ROOT/watch-ceiling/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  # Every arm launch queues one durable row and closes with the same actionable
  # event, so the fixture reproduces the observed flood: one alert per cycle.
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
n=$(grep -c '^arm=' "$FM_ARM_LOG")
seq=$(( $(cat "${FM_HOME:?}/state/.queue-seq" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "$seq" > "$FM_HOME/state/.queue-seq"
printf '%s\t%s\tcheck\tceiling-gate:t1\trecurring\n' "$(date +%s)" "$seq" >> "$FM_HOME/state/.wake-queue"
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-%s\n' "$$" "$n"
if [ "$n" -le 8 ]; then
  sleep 0.2
  printf 'check: ceiling-gate t1 parked at awaiting_approval\n'
  exit 0
fi
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_WAKE_FOLLOWUP_CEILING=2 FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
const home = process.env.FM_HOME;
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const armRows = () => existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n").filter(Boolean)
  : [];
await tool.execute();
let consumed = 0;
const deadline = Date.now() + 20000;
while (Date.now() < deadline) {
  if (sent.length > consumed) {
    const item = sent[consumed];
    consumed += 1;
    // An idle main consumes at before_agent_start and then raises
    // message_start with the same text: both drive consumption, and the second
    // must not be read as a captain steer that clears the bound.
    await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: item.m }, {});
    await handlers.get("message_start")({ type: "message_start", message: { role: "user", content: item.m } }, {});
  } else {
    await sleep(50);
  }
  if (armRows().length >= 8 && sent.length === 3) {
    await sleep(1500);
    break;
  }
}
if (armRows().length < 8) throw new Error(`the fixture did not run its cycles: ${armRows().join(" | ")}`);
const events = sent.filter((item) => item.m.includes("WATCHER WAKE: check: ceiling-gate"));
const ceilings = sent.filter((item) => item.m.includes("FOLLOW-UP CEILING REACHED"));
if (events.length !== 2) throw new Error(`expected exactly 2 raw deliveries before the ceiling, saw ${events.length}: ${JSON.stringify(sent)}`);
if (ceilings.length !== 1) throw new Error(`expected exactly one ceiling notice, saw ${ceilings.length}: ${JSON.stringify(sent)}`);
if (sent.length !== 3) throw new Error(`deliveries continued past the ceiling: ${JSON.stringify(sent)}`);
if (!ceilings[0].m.includes("bin/fm-wake-drain.sh") || !ceilings[0].m.includes("WAKE_ACK_REQUIRED")) {
  throw new Error(`the ceiling notice dropped the durable drain obligation: ${ceilings[0].m}`);
}
// This run never has a captain turn, so suppression must survive every later
// identical close even though both consumption events fire for each wake.
await sleep(1500);
if (sent.length !== 3) throw new Error(`a suppressed event was delivered again: ${JSON.stringify(sent)}`);
let journal = "";
for (let i = 0; i < 60; i += 1) {
  const path = `${home}/state/.handoff-journal`;
  journal = existsSync(path) ? readFileSync(path, "utf8") : "";
  if (journal.split("\n").filter((row) => row.split("\t")[2] === "delivered").length >= 2) break;
  await sleep(50);
}
const delivered = journal.split("\n").filter((row) => row.split("\t")[2] === "delivered");
if (delivered.length < 2) throw new Error(`deliveries were not journaled: ${journal}`);
const fields = delivered[0].split("\t");
if (fields[0] !== "v1" || fields[5] !== "check" || fields[6] !== "ceiling-gate") {
  throw new Error(`the delivered journal row lost its wake identity: ${delivered[0]}`);
}
if (!/^[0-9]+$/.test(fields[7] ?? "")) throw new Error(`the delivered journal row lost its close epoch: ${delivered[0]}`);
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension follow-up ceiling: $out"
  [ -z "$out" ] || fail "omp watch extension ceiling test printed output: $out"
  [ "$(wc -l < "$home/state/.wake-queue")" -eq 9 ] || fail "the ceiling dropped durable queue rows: $(cat "$home/state/.wake-queue")"
  ack_home_queue "$home"
  pass ".omp watch extension: a repeated wake stops after the follow-up ceiling, keeps every queue row, and journals close-to-delivery latency"
}

# The bound is a rolling window, not a session latch: the fixture keeps closing
# on the same event after the global cap trips, and with no captain turn at all
# a delivery must go out again once the window rolls past the early deliveries.
test_watch_extension_global_ceiling_resumes_when_the_window_rolls() {
  local repo home log out status
  repo="$TMP_ROOT/watch-window/repo"; home="$TMP_ROOT/watch-window/home"; log="$TMP_ROOT/watch-window/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
seq=$(( $(cat "${FM_HOME:?}/state/.queue-seq" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "$seq" > "$FM_HOME/state/.queue-seq"
printf '%s\t%s\tcheck\twindow-gate:t1\trecurring\n' "$(date +%s)" "$seq" >> "$FM_HOME/state/.wake-queue"
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-%s\n' "$$" "$seq"
sleep 0.2
printf 'check: window-gate t1 parked at awaiting_approval\n'
exit 0
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_WAKE_FOLLOWUP_CEILING=50 FM_OMP_WAKE_GLOBAL_CEILING=2 FM_OMP_WAKE_GLOBAL_WINDOW_SECS=6 FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync } from "node:fs";
const home = process.env.FM_HOME;
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o, at: Date.now() }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
await tool.execute();
let consumed = 0;
const deadline = Date.now() + 40000;
while (Date.now() < deadline && sent.length < 4) {
  if (sent.length > consumed) {
    const item = sent[consumed];
    consumed += 1;
    await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: item.m }, {});
    await handlers.get("message_start")({ type: "message_start", message: { role: "user", content: item.m } }, {});
  } else {
    await sleep(50);
  }
}
const isCheck = (item) => /WATCHER WAKE: check: window-gate/.test(item.m);
const firstCeiling = sent.findIndex((item) => item.m.includes("FOLLOW-UP CEILING REACHED"));
if (firstCeiling !== 2) throw new Error(`expected 2 raw deliveries then the global notice, saw ${JSON.stringify(sent)}`);
if (!sent.slice(0, 2).every(isCheck)) throw new Error(`the pre-ceiling deliveries lost their event: ${JSON.stringify(sent)}`);
const resumed = sent.slice(firstCeiling + 1).find(isCheck);
if (!resumed) throw new Error(`no delivery resumed after the global window rolled: ${JSON.stringify(sent)}`);
if (sent.slice(firstCeiling + 1).some((item) => item.m.includes("FOLLOW-UP CEILING REACHED") && item.at < resumed.at)) {
  throw new Error(`a notice replaced the resumed delivery: ${JSON.stringify(sent)}`);
}
if (resumed.at - sent[0].at < 6000) {
  throw new Error(`delivery resumed inside the delivery window: ${JSON.stringify(sent)}`);
}
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension global window resumption: $out"
  [ -z "$out" ] || fail "omp watch extension global window resumption test printed output: $out"
  pass ".omp watch extension: the global delivery ceiling is a rolling window and lets delivery resume without a captain turn"
}

# The observed flood interleaved one stale wake, one gate-parked check, and one
# turn-ended signal. A per-event consecutive counter resets on every different
# event, so it never bounds that rotation; the per-event rolling window plus the
# global cap must. Three keys cycle with volatile stale detail, the bound trips
# exactly once, and every durable row remains for the drain.
test_watch_extension_bounds_interleaved_recurring_wakes() {
  local repo home log out status
  repo="$TMP_ROOT/watch-interleave/repo"; home="$TMP_ROOT/watch-interleave/home"; log="$TMP_ROOT/watch-interleave/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
n=$(grep -c '^arm=' "$FM_ARM_LOG")
seq=$(( $(cat "${FM_HOME:?}/state/.queue-seq" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "$seq" > "$FM_HOME/state/.queue-seq"
printf '%s\t%s\tcheck\tinterleave-%s\trecurring\n' "$(date +%s)" "$seq" "$$" >> "$FM_HOME/state/.wake-queue"
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-%s\n' "$$" "$n"
sleep 0.2
case $(( n % 3 )) in
  1) printf 'check: gate-parked: t1 parked at awaiting_approval\n' ;;
  2) printf 'stale: test:fm-t2 (idle %ss, possible wedge)\n' "$n" ;;
  0) printf 'signal: fm-t3.turn-ended\n' ;;
esac
exit 0
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_WAKE_FOLLOWUP_CEILING=2 FM_OMP_WAKE_GLOBAL_CEILING=4 FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
const home = process.env.FM_HOME;
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const armRows = () => existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n").filter(Boolean) : [];
await tool.execute();
let consumed = 0;
const deadline = Date.now() + 25000;
while (Date.now() < deadline) {
  if (sent.length > consumed) {
    const item = sent[consumed];
    consumed += 1;
    await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: item.m }, {});
    await handlers.get("message_start")({ type: "message_start", message: { role: "user", content: item.m } }, {});
  } else {
    await sleep(50);
  }
  if (armRows().length >= 9 && sent.length >= 5) {
    await sleep(1500);
    break;
  }
}
if (armRows().length < 9) throw new Error(`the fixture did not run its cycles: ${armRows().join(" | ")}`);
const raws = sent.filter((item) => /WATCHER WAKE: (check|stale|signal|heartbeat)/.test(item.m));
const ceilings = sent.filter((item) => item.m.includes("FOLLOW-UP CEILING REACHED"));
if (raws.length !== 4) throw new Error(`expected 4 raw deliveries before the bound, saw ${raws.length}: ${JSON.stringify(sent)}`);
if (ceilings.length !== 1) throw new Error(`the interleaved rotation did not trip exactly one notice, saw ${ceilings.length}: ${JSON.stringify(sent)}`);
if (sent.length !== 5) throw new Error(`deliveries continued past the bound: ${JSON.stringify(sent)}`);
if (!ceilings[0].m.includes("bin/fm-wake-drain.sh") || !ceilings[0].m.includes("WAKE_ACK_REQUIRED")) {
  throw new Error(`the ceiling notice dropped the durable drain obligation: ${ceilings[0].m}`);
}
await sleep(1500);
if (sent.length !== 5) throw new Error(`a suppressed interleaved wake was delivered again: ${JSON.stringify(sent)}`);
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension interleaved wake bound: $out"
  [ -z "$out" ] || fail "omp watch extension interleaved wake bound test printed output: $out"
  [ "$(wc -l < "$home/state/.wake-queue")" -eq "$(wc -l < "$log")" ] \
    || fail "the bound dropped durable queue rows: $(cat "$home/state/.wake-queue")"
  pass ".omp watch extension: an interleaved rotation of recurring wakes trips the bound once and keeps every queue row"
}

# A delivered wake must journal the identity the latency report needs for the
# two flood sources the intent names: a gate-parked check keeps its task and a
# colon-bearing gate key, and a volatile stale line resolves its window to the
# task with a stable key.
test_watch_extension_journals_flood_source_identity() {
  local repo home log out status
  repo="$TMP_ROOT/watch-journal-id/repo"; home="$TMP_ROOT/watch-journal-id/home"; log="$TMP_ROOT/watch-journal-id/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
n=$(grep -c '^arm=' "$FM_ARM_LOG")
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-%s\n' "$$" "$n"
sleep 0.2
case "$n" in
  1) printf 'check: gate-parked: t1 parked at awaiting_approval\n' ;;
  2) printf 'stale: test:fm-t2 (idle 130s, possible wedge)\n' ;;
esac
exit 0
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
const home = process.env.FM_HOME;
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
await tool.execute();
let consumed = 0;
const deadline = Date.now() + 20000;
while (Date.now() < deadline && sent.length < 2) {
  if (sent.length > consumed) {
    const item = sent[consumed];
    consumed += 1;
    await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: item.m }, {});
    await handlers.get("message_start")({ type: "message_start", message: { role: "user", content: item.m } }, {});
  } else {
    await sleep(50);
  }
}
let delivered = [];
for (let i = 0; i < 100; i += 1) {
  const path = `${home}/state/.handoff-journal`;
  const journal = existsSync(path) ? readFileSync(path, "utf8") : "";
  delivered = journal.split("\n").filter((row) => row.split("\t")[2] === "delivered");
  if (delivered.length >= 2) break;
  await sleep(50);
}
if (delivered.length < 2) throw new Error(`deliveries were not journaled: ${JSON.stringify(delivered)}`);
const gate = delivered.map((row) => row.split("\t")).find((fields) => fields[5] === "check");
const stale = delivered.map((row) => row.split("\t")).find((fields) => fields[5] === "stale");
if (!gate) throw new Error(`the gate-parked delivery was not journaled: ${JSON.stringify(delivered)}`);
if (gate[3] !== "t1" || gate[6] !== "gate-parked:t1") {
  throw new Error(`the gate-parked journal identity is wrong: ${gate.join(" | ")}`);
}
if (!/^[0-9]+$/.test(gate[7] ?? "")) throw new Error(`the gate delivery lost its close epoch: ${gate.join(" | ")}`);
if (!stale) throw new Error(`the stale delivery was not journaled: ${JSON.stringify(delivered)}`);
if (stale[3] !== "t2" || stale[6] !== "test:fm-t2") {
  throw new Error(`the stale journal identity is wrong: ${stale.join(" | ")}`);
}
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension flood-source journal identity: $out"
  [ -z "$out" ] || fail "omp watch extension flood-source journal identity test printed output: $out"
  pass ".omp watch extension: gate-parked and stale deliveries journal a stable key and their task"
}

# A replacement handoff can hold one record per watcher close that fired while
# main was away. They must arrive as one summary wake, never one turn per row,
# and the summary must name the queue's sequence so ack-through still clears
# every row it coalesced.
test_watch_extension_coalesces_a_session_start_batch() {
  local repo home log out status
  repo="$TMP_ROOT/watch-coalesce/repo"; home="$TMP_ROOT/watch-coalesce/home"; log="$TMP_ROOT/watch-coalesce/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state/extensions/omp-primary-watch"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  cat > "$home/state/extensions/omp-primary-watch/session-replacement-actionable.json" <<'JSON'
{"version":2,"pending":[
{"version":1,"token":"1-1-1","message":"check: gate-parked: t1 parked at awaiting_approval","predecessorArmPid":""},
{"version":1,"token":"1-1-2","message":"stale: test:fm-t2 idle","predecessorArmPid":""},
{"version":1,"token":"1-1-3","message":"signal: t3 done","predecessorArmPid":""}]}
JSON
  {
    printf '1\t1\tcheck\tgate-parked:t1:run-7\tpayload\n'
    printf '2\t2\tstale\ttest:fm-t2\tpayload\n'
    printf '3\t3\tsignal\tt3\tpayload\n'
  } >> "$home/state/.wake-queue"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
const home = process.env.FM_HOME;
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const handoff = `${home}/state/extensions/omp-primary-watch/session-replacement-actionable.json`;
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 100 && sent.length < 1; i += 1) await new Promise((r) => setTimeout(r, 50));
await new Promise((r) => setTimeout(r, 1500));
if (sent.length !== 1) throw new Error(`expected one summary wake for the replayed batch, saw ${sent.length}: ${JSON.stringify(sent)}`);
const summary = sent[0].m;
if (!summary.includes("SESSION-START WAKE SUMMARY: 3 watcher wakes")) throw new Error(`no coalesced summary: ${summary}`);
for (const needle of ["check: gate-parked: t1 parked at awaiting_approval", "stale: test:fm-t2 idle", "signal: t3 done"]) {
  if (!summary.includes(needle)) throw new Error(`the summary omitted '${needle}': ${summary}`);
}
if (!summary.includes("highest unacknowledged sequence is 3")) throw new Error(`the summary did not name the acknowledgement sequence: ${summary}`);
// The coalesced record replaced the batch in the handoff, so a later shutdown
// replays the summary rather than every original row.
const stored = JSON.parse(readFileSync(handoff, "utf8"));
if (stored.pending.length !== 1 || !stored.pending[0].message.includes("SESSION-START WAKE SUMMARY")) {
  throw new Error(`the original batch was not replaced by its summary: ${JSON.stringify(stored)}`);
}
await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: sent[0].m }, {});
await handlers.get("session_shutdown")({}, {});
if (existsSync(handoff)) throw new Error("a consumed summary must not ride the replacement handoff");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension session-start coalescing: $out"
  [ -z "$out" ] || fail "omp watch extension session-start coalescing test printed output: $out"
  ack_home_queue "$home"
  pass ".omp watch extension: a replayed batch arrives as one summary wake and its sequence still clears the queue"
}

# omp merges queued follow-ups into one prompt or one text part joined by a
# blank line. Wakes it consumed that way must each leave the handoff; text that
# does not carry a wake's full content must leave it untouched. The wakes come
# from live watcher closes, because a replayed handoff batch is coalesced into
# one summary wake (test_watch_extension_coalesces_a_session_start_batch).
test_watch_extension_consumes_wakes_merged_into_one_message() {
  local scenario repo home out status wakes
  for scenario in merged-prompt merged-part single partial identical-once identical-both duplicate-events no-match; do
    repo="$TMP_ROOT/watch-merged-$scenario/repo"; home="$TMP_ROOT/watch-merged-$scenario/home"
    install_omp_extension_fixture "$repo"
    mkdir -p "$home/state"
    cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
printf 'arm\n' >> "${FM_ARM_LOG:?}"
n=$(grep -c '^arm$' "$FM_ARM_LOG")
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-%s\n' "$$" "$n"
read -r -a wakes <<< "${WAKES:?}"
if [ "$n" -le "${#wakes[@]}" ]; then
  sleep 0.2
  printf 'signal: omp-merge-%s\n' "${wakes[n - 1]}"
  exit 0
fi
sleep 30
SH
    chmod +x "$repo/bin/fm-watch-arm.sh"
    case "$scenario" in
      identical-*) wakes='a a' ;;
      duplicate-events|no-match) wakes='a b' ;;
      *) wakes='a b c' ;;
    esac
    out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_OMP_ARM_READY_TIMEOUT_MS=3000 SCENARIO="$scenario" \
      WAKES="$wakes" FM_ARM_LOG="$home/arm.log" \
      EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handoff = `${process.env.FM_HOME}/state/extensions/omp-primary-watch/session-replacement-actionable.json`;
// Each scenario: the events omp raises after accepting the wakes (text built
// from those follow-ups), and the wakes that must still ride the replacement
// handoff afterwards.
const wakes = process.env.WAKES.split(" ");
const all = (r) => r.map((x) => x.m).join("\n\n");
const scenarios = {
  "merged-prompt": { events: [["before_agent_start", all]], left: [] },
  "merged-part": { events: [["message_start", all]], left: [] },
  single: { events: [["before_agent_start", (r) => r[1].m]], left: ["a", "c"] },
  partial: { events: [["message_start", (r) => `${r[2].m}\n\n${r[0].m}`]], left: ["b"] },
  "identical-once": { events: [["before_agent_start", (r) => r[0].m]], left: ["a"] },
  "identical-both": { events: [["before_agent_start", all]], left: [] },
  "duplicate-events": { events: [["before_agent_start", all], ["message_start", all]], left: [] },
  "no-match": {
    events: [
      ["before_agent_start", () => "hi"],
      ["message_start", (r) => r[0].m.slice(1)],
      ["message_start", () => "signal: omp-merge-a"],
      ["before_agent_start", (r) => r[0].m.slice(0, -1)],
    ],
    left: ["a", "b"],
  },
};
const scenario = scenarios[process.env.SCENARIO];
const handlers = new Map(); const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool() {},
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await handlers.get("session_start")({ type: "session_start" }, {});
for (let i = 0; i < 60 && sent.length < wakes.length; i += 1) await new Promise((r) => setTimeout(r, 100));
if (sent.length !== wakes.length) throw new Error(`expected ${wakes.length} wakes, saw ${sent.length}: ${JSON.stringify(sent)}`);
for (const [event, build] of scenario.events) {
  const text = build(sent);
  const payload = event === "before_agent_start"
    ? { type: event, prompt: text }
    : { type: event, message: { role: "user", content: [{ type: "text", text }] } };
  await handlers.get(event)(payload, {});
}
await handlers.get("session_shutdown")({}, {});
if (sent.length !== wakes.length) throw new Error(`consumption must not send more follow-ups: ${JSON.stringify(sent.slice(wakes.length))}`);
const left = existsSync(handoff) ? JSON.parse(readFileSync(handoff, "utf8")).pending.map((p) => p.message.replace("signal: omp-merge-", "")) : [];
if (left.join(",") !== scenario.left.join(",")) throw new Error(`${process.env.SCENARIO}: handoff kept [${left}], expected [${scenario.left}]`);
process.exit(0);
EOF
)
    status=$?
    expect_code 0 "$status" "omp watch extension merged wakes ($scenario): $out"
    [ -z "$out" ] || fail "omp watch extension merged wakes test printed output ($scenario): $out"
  done
  pass ".omp watch extension: every wake omp merged into one message is consumed, and a message without a wake's full text consumes nothing"
}

# A captain message omp merged with queued wakes is still a captain turn, so it
# lifts a reached delivery ceiling. Text made only of wakes does not, and
# neither does the second event omp raises for a message it already consumed.
# The fixture arm closes only on request, so each step sees one new wake.
test_watch_extension_captain_text_merged_with_a_wake_lifts_the_ceiling() {
  local event repo home out status
  for event in before_agent_start message_start; do
    repo="$TMP_ROOT/watch-merged-captain-$event/repo"; home="$TMP_ROOT/watch-merged-captain-$event/home"
    install_omp_extension_fixture "$repo"
    mkdir -p "$home/state"
    cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
printf 'arm\n' >> "${FM_ARM_LOG:?}"
n=$(grep -c '^arm$' "$FM_ARM_LOG")
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-%s\n' "$$" "$n"
i=0
while [ ! -e "${FM_HOME:?}/close-$n" ]; do
  i=$((i + 1)); [ "$i" -lt 600 ] || exit 0
  sleep 0.05
done
printf 'signal: omp-captain-%s\n' "$n"
SH
    chmod +x "$repo/bin/fm-watch-arm.sh"
    out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$home/arm.log" CAPTAIN_EVENT="$event" \
      FM_OMP_WAKE_FOLLOWUP_CEILING=50 FM_OMP_WAKE_GLOBAL_CEILING=2 FM_OMP_ARM_READY_TIMEOUT_MS=3000 \
      EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
const home = process.env.FM_HOME;
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool() {},
  sendUserMessage(m) { sent.push(m); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const arms = () => existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n").length : 0;
const waitForArm = async (n) => {
  for (let i = 0; i < 100 && arms() < n; i += 1) await sleep(50);
  if (arms() < n) throw new Error(`arm ${n} never started`);
};
let closes = 0;
const closeAndExpect = async (label, kind) => {
  const before = sent.length;
  closes += 1;
  writeFileSync(`${home}/close-${closes}`, "");
  await waitForArm(closes + 1);
  if (kind === "suppressed") await sleep(700);
  else for (let i = 0; i < 100 && sent.length === before; i += 1) await sleep(50);
  const got = sent.slice(before);
  const ok = kind === "suppressed" ? got.length === 0
    : got.length === 1 && got[0].includes(kind === "notice" ? "FOLLOW-UP CEILING REACHED" : `signal: omp-captain-${closes}`);
  if (!ok) throw new Error(`${label}: expected ${kind}, saw ${JSON.stringify(got)}`);
};
const raise = (event, text) => handlers.get(event)(event === "before_agent_start"
  ? { type: event, prompt: text }
  : { type: event, message: { role: "user", content: [{ type: "text", text }] } }, {});

await handlers.get("session_start")({ type: "session_start" }, {});
await waitForArm(1);
await closeAndExpect("first wake", "raw");
await closeAndExpect("second wake", "raw");
await closeAndExpect("ceiling", "notice");

const wakesOnly = `${sent[0]}\n\n${sent[1]}`;
await raise("before_agent_start", wakesOnly);
await raise("message_start", wakesOnly);
await closeAndExpect("after a message made only of wakes", "suppressed");

const captain = `${sent[2]}\n\nplease carry on`;
await raise(process.env.CAPTAIN_EVENT, captain);
await closeAndExpect("after a captain message merged with a wake", "raw");
await closeAndExpect("second wake after the captain", "raw");
await closeAndExpect("ceiling after the captain", "notice");

await raise("message_start", sent[sent.length - 1]);
await raise("message_start", captain);
await closeAndExpect("after the repeated event for the captain message", "suppressed");
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
    status=$?
    expect_code 0 "$status" "omp watch extension captain text merged with a wake ($event): $out"
    [ -z "$out" ] || fail "omp watch extension captain merge test printed output ($event): $out"
  done
  pass ".omp watch extension: a captain message merged with a wake lifts the delivery ceiling; wakes alone and a repeated event do not"
}

test_detection_anchored_name_and_marker_precedence
test_lock_identity_and_liveness_classification
test_bun_package_omp_identity_unit_shapes
test_bun_package_omp_is_identified_and_owns_the_lock
test_spawn_launch_line_and_worker_wiring
test_spawn_model_validation_scoped_to_listed_providers
test_secondmate_launch_relies_on_discovery
test_secondmate_config_pinned_model_is_validated
test_secondmate_omp_profile_pin
test_secondmate_omp_profile_absent_or_foreign_adds_nothing
test_secondmate_omp_profile_malformed_refuses
test_busy_extension_lifecycle
test_control_composer_and_model_tables
test_ownership_proof_is_omp_keyed
test_turnend_guard_extension_compels_one_continuation
test_watch_extension_arms_and_delivers
test_watch_extension_repairs_a_dead_but_unclosed_arm_child
test_watch_extension_reclaims_a_stale_lock_on_session_start
test_watch_extension_reconciles_idle_supervision
test_watch_extension_reconciles_a_stranded_actionable
test_watch_extension_reconcile_stands_down_for_the_away_owner
test_watch_extension_recovers_from_a_shutdown_without_session_start
test_watch_extension_superseded_delivery_has_no_rejection_appendix
test_watch_extension_runs_the_supervision_host
test_watch_extension_runs_the_supervision_host quiet
test_watch_extension_keeps_the_arm_without_the_file_or_with_off
test_watch_extension_replays_a_host_only_boundary_across_replacement
test_watch_extension_delivers_a_split_host_close_whole
test_watch_extension_bounds_repeated_wakes_and_journals_latency
test_watch_extension_global_ceiling_resumes_when_the_window_rolls
test_watch_extension_bounds_interleaved_recurring_wakes
test_watch_extension_journals_flood_source_identity
test_watch_extension_coalesces_a_session_start_batch
test_watch_extension_consumes_wakes_merged_into_one_message
test_watch_extension_captain_text_merged_with_a_wake_lifts_the_ceiling
