#!/usr/bin/env bash
# Behavior tests for bin/fm-sbx-run.sh (invoked as bin/claude-sbx): the sandbox
# it creates has the minimal mount set and an explicit environment, secrets reach
# the VM only through sbx's per-sandbox secret store, and every exit path removes
# the sandbox.
# A fake sbx records its argv; tests/fm-sbx-live.test.sh owns the live guard.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-openrouter-lib.sh
. "$ROOT/bin/fm-openrouter-lib.sh"

RUNSH="$ROOT/bin/claude-sbx"
BRIDGE="$ROOT/bin/fm-sbx-bridge.sh"
TMP_ROOT=$(fm_test_tmproot fm-sbx-run)
fm_git_identity 'Captain Tests' 'captain@example.invalid'
unset FM_SBX_GH_TOKEN GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
NAME=fm-sbx-0123abcd-t1-9999
SECRET='ghp_FAKE_TEST_TOKEN_0123456789'
FORK_SECRET='ghp_FAKE_FORK_ONLY_TOKEN_9876543210'
OR_KEY=sk-or-v1-FAKE-WRAPPER-KEY

# new_world <case>
# Builds a fake home, a real worktree plus standalone clone, and a recording sbx.
new_world() {
  W="$TMP_ROOT/$1"
  HOMEDIR="$W/home"
  STATE="$HOMEDIR/state"
  CONFIG="$HOMEDIR/config"
  DATA="$HOMEDIR/data"
  REPO="$W/repo"
  WT="$W/wt"
  CLONE="$STATE/t1.sbx-clone"
  FAKE=$(fm_fakebin "$W")
  LOG="$W/sbx.log"
  LIVE="$W/sbx.live"
  mkdir -p "$STATE" "$CONFIG" "$DATA" "$HOMEDIR/.agents/skills" "$W/userhome"
  fm_git_worktree "$REPO" "$WT" base-branch
  "$BRIDGE" clone "$WT" "$CLONE" || fail "clone"
  : >"$LOG"
  : >"$LIVE"
  cat >"$FAKE/sbx" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$*" >>"$LOG"
case "\$1" in
daemon) [ ! -f "$W/daemon.down" ] || { echo "Status: stopped"; exit 1; }; echo "Status: running" ;;
ls) cat "$LIVE" ;;
create) printf '%s\\n' "\$3" >>"$LIVE" ;;
rm) grep -Fxv -- "\$3" "$LIVE" >"$LIVE.new"; mv "$LIVE.new" "$LIVE" ;;
secret)
  [ "\$2" = rm ] && exit 0
  if [ "\$2" = set-custom ]; then
    [ ! -f "$W/secret.fail" ] || exit 1
    printf '%s\\n' "\$8" >"$W/or-placeholder"
    printf '%s\\n' "\${10}" >"$W/or-command"
    if [ -f "$W/secret.empty" ]; then : >"$W/or-secret"; else sh -c "\${10}" >"$W/or-secret"; fi
  elif [ "\$6" = --command ]; then sh -c "\$7" >"$W/secret.stdin"; else cat >"$W/secret.stdin"; fi ;;
policy)
  case "\$2" in
  allow|deny) printf '%s\\n' "\$*" >>"$W/policy.log" ;;
  log)
    [ ! -f "$W/policy.down" ] || exit 1
    # sbx takes the sandbox name positionally on this subcommand; there is
    # no --sandbox flag there and passing one is a hard flag error.
    for a in "\$@"; do
      if [ "\$a" = --sandbox ]; then echo "error: unknown flag: --sandbox" >&2; exit 1; fi
    done
    awk -v name="\$4" '
      \$4 == "--sandbox" && \$5 == name {
        n = split(\$6, hosts, ",")
        for (i = 1; i <= n; i++) {
          if (\$2 == "allow") { al[na++] = hosts[i] }
          else { bl[nb++] = hosts[i] }
        }
      }
      END {
        printf "{\\n  \\"sandbox\\": \\"%s\\",\\n  \\"allowed_hosts\\": [\\n", name
        for (i = 0; i < na; i++) printf "    { \\"vm_name\\": \\"%s\\", \\"host\\": \\"%s\\" }%s\\n", name, al[i], (i < na - 1 ? "," : "")
        printf "  ],\\n  \\"blocked_hosts\\": [\\n"
        for (i = 0; i < nb; i++) printf "    { \\"vm_name\\": \\"%s\\", \\"host\\": \\"%s\\" }%s\\n", name, bl[i], (i < nb - 1 ? "," : "")
        printf "  ]\\n}\\n"
      }
    ' "$W/policy.log" 2>/dev/null
    ;;
  esac ;;
exec)
  case "\$*" in
  *"api.anthropic.com"*) [ -f "$W/vm.anthropic" ] || exit 22 ;;
  *"openrouter.ai/api"*)
    [ ! -f "$W/vm.unreachable" ] || exit 7
    ph=\$(cat "$W/or-placeholder" 2>/dev/null || true)
    [ -z "\$ph" ] || case "\$*" in *"\$ph"*) ;; *) exit 22 ;; esac
    case "\$*" in
    *"/v1/key"*) [ -s "$W/or-secret" ] || exit 22 ;;
    esac ;;
  *"host.docker.internal"*) [ ! -f "$W/vm.unreachable" ] || exit 7 ;;
  *"no-mistakes --version"*) cat "$W/vm.nmver" 2>/dev/null; exit 0 ;;
  *"no-mistakes init"*) [ ! -f "$W/init.fail" ] || exit 1 ;;
  *"/claude/versions/"*" --version") cat "$W/vm.claudecopy" 2>/dev/null; exit 0 ;;
  *"claude --version"*) cat "$W/vm.claudever" 2>/dev/null; exit 0 ;;
  *"gh --version"*) [ ! -f "$W/gh.fail" ] || exit 1 ;;
  *"shellcheck --version"*) cat "$W/vm.shellcheck" 2>/dev/null; exit 0 ;;
  *"actionlint -version"*) cat "$W/vm.actionlint" 2>/dev/null; exit 0 ;;
  esac
  ;;
run)
  [ -z "\${FM_LOCAL_LLM_LOCK:-}" ] || { flock -n "\$FM_LOCAL_LLM_LOCK" true && echo LOCK-FREE-AT-RUN || echo LOCK-HELD-AT-RUN; } >>"$LOG"
  printf '%s\\n' "ENV-AT-RUN: \$(env | grep -c -F -e "$SECRET" -e "$FORK_SECRET" -e "$OR_KEY")" >>"$LOG"
  if [ -f "$W/run.hang" ]; then : >"$W/run.started"; sleep 30 & wait \$!; fi
  exit "\$(cat "$W/run.rc" 2>/dev/null || echo 0)"
  ;;
esac
exit 0
SH
  chmod +x "$FAKE/sbx"
  fake_claude 2.1.306 2.1.306
}

# fake_claude <host-version> <image-version> [<copy-version>]
# A host claude, the image's own, and what the host's copy reports inside the VM
# (empty: it does not run there).
# The host fake has no shebang on purpose: it stands for a native binary, and
# the wrapper refuses a script.
fake_claude() {
  # shellcheck disable=SC2016 # the script text expands when the fake runs
  printf '[ "$1" != --version ] || echo "%s (Claude Code)"\n' "$1" >"$FAKE/claude"
  chmod +x "$FAKE/claude"
  printf '%s (Claude Code)\n' "$2" >"$W/vm.claudever"
  : >"$W/vm.claudecopy"
  [ -z "${3:-}" ] || printf '%s (Claude Code)\n' "$3" >"$W/vm.claudecopy"
}

# fake_nm <world> <version>: a host no-mistakes reporting <version>, with the
# copy in the VM reporting the same.
fake_nm() {
  # shellcheck disable=SC2016 # the script text expands when the fake runs
  printf '#!/usr/bin/env bash\n[ "$1" != --version ] || echo "no-mistakes version %s"\nexit 0\n' "$2" >"$FAKE/no-mistakes"
  chmod +x "$FAKE/no-mistakes"
  printf 'no-mistakes version %s\n' "$2" >"$1/vm.nmver"
}

# wrap [extra wrapper args] -- run the wrapper with the standard world.
wrap() {
  HOME="$W/userhome" PATH="$FAKE:$PATH" "$RUNSH" --id t1 --config "$CONFIG" --state "$STATE" \
    --data "$DATA" --root "$HOMEDIR" --wt "$WT" --clone "$CLONE" --name "$NAME" "$@"
}

log() { cat "$LOG"; }

# policy_captures: the policy-log capture files this world's task t1 left in state/.
policy_captures() { find "$STATE" -maxdepth 1 -name 't1.sbx-policy-log.*.json' | sort; }

test_creates_with_minimal_mounts_and_cleans_up() {
  local out rc create
  new_world mounts
  mkdir -p "$STATE/operational-inbox" "$STATE/t1.sbx"
  printf 'brief\n' >"$STATE/operational-inbox/1-abcd.msg"
  printf 'secret sibling\n' >"$STATE/operational-inbox/2-ef01.msg"
  mkdir -p "$DATA/projects-marker" "$HOMEDIR/projects/victim"
  printf '3\n' >"$W/run.rc"
  out=$(wrap --kind scout -- claude --model x ": Firstmate operational input waiting: read '$STATE/operational-inbox/1-abcd.msg' and handle its contents as Firstmate operational input." 2>&1); rc=$?
  expect_code 3 "$rc" "the wrapper returns claude's exit code: $out"
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "create --name $NAME --pull missing --cpus 4 --memory 4g" "the sandbox is created under the fleet name with default resources"
  assert_contains "$create" " claude $CLONE " "the standalone clone is the first workspace"
  assert_contains "$create" " $DATA/t1 " "the task's own data directory is mounted"
  assert_contains "$create" " $STATE/t1.sbx " "the channel is mounted"
  assert_contains "$create" " $STATE/t1.inbox " "the steering inbox is mounted"
  assert_not_contains "$create" "sbx-policy-log" "no policy log capture is mounted into the sandbox"
  assert_contains "$create" "$STATE/operational-inbox/1-abcd.msg:ro" "the brief record is mounted read-only"
  assert_not_contains "$create" "2-ef01.msg" "no sibling operational record is mounted"
  assert_contains "$create" "$HOMEDIR/.agents/skills:ro" "the shared skills are mounted read-only"
  assert_not_contains "$create" " $HOMEDIR " "the whole firstmate home is never mounted"
  assert_not_contains "$create" "$HOMEDIR/projects" "nothing under projects/ is mounted"
  assert_not_contains "$create" " $WT" "the host worktree itself is never mounted"
  assert_not_contains "$create" " $REPO" "the project repository is never mounted"
  assert_not_contains "$create" "$W/userhome" "the host home is never mounted"
  assert_contains "$(log)" "run --name $NAME -- claude --model x" "claude runs in the sandbox with its arguments"
  assert_contains "$(log)" "rm --force $NAME" "the sandbox is removed on exit"
  [ ! -s "$LIVE" ] || fail "no sandbox may remain: $(cat "$LIVE")"
  pass "the sandbox gets only the clone, task directories and read-only brief, and is removed on exit"
}

test_environment_is_an_explicit_allowlist() {
  local create
  new_world env
  ANTHROPIC_API_KEY=host-secret AWS_SECRET_ACCESS_KEY=host-aws FM_TASK_ID=t1 SSH_AUTH_SOCK=/tmp/agent \
    wrap --kind scout -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "-e DISABLE_AUTOUPDATER=1" "the updater is disabled"
  assert_contains "$create" "-e FM_SBX_CHANNEL=$STATE/t1.sbx" "the worker learns its channel"
  assert_contains "$create" "-e FM_TASK_ID=t1" "an allowlisted variable passes"
  assert_not_contains "$create" "host-secret" "a host API key never reaches the sandbox"
  assert_not_contains "$create" "host-aws" "a host cloud credential never reaches the sandbox"
  assert_not_contains "$create" "SSH_AUTH_SOCK" "the host ssh agent is not forwarded"
  assert_not_contains "$create" "NM_HOME" "a scout has no pipeline environment"
  pass "only allowlisted variables reach the sandbox"
}

test_the_worker_knob_passthroughs_reach_the_sandbox() {
  local create
  new_world passthrough
  CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=1 CLAUDE_CODE_SEND_FEEDBACK=1 \
    FM_TASK_INBOX="$STATE/t1.inbox" COMPACT_ADVISER_DISABLE=1 \
    wrap --kind scout -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "-e CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=1" "the prompt-suggestion knob passes"
  assert_contains "$create" "-e CLAUDE_CODE_SEND_FEEDBACK=1" "the feedback knob passes"
  assert_contains "$create" "-e FM_TASK_INBOX=$STATE/t1.inbox" "the task inbox path passes"
  assert_contains "$create" "-e COMPACT_ADVISER_DISABLE=1" "the compact-adviser disable knob passes"
  pass "the four worker pass-through variables reach the sandbox environment"
}

test_the_commit_identity_reaches_the_sandbox_environment() {
  local create
  new_world ident
  git -C "$REPO" config user.name "Fleet Tests"
  git -C "$REPO" config user.email "fleet@example.invalid"
  wrap --kind scout -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "-e GIT_AUTHOR_NAME=Fleet Tests" "the author name is passed"
  assert_contains "$create" "-e GIT_AUTHOR_EMAIL=fleet@example.invalid" "the author email is passed"
  assert_contains "$create" "-e GIT_COMMITTER_NAME=Fleet Tests" "the committer name is passed"
  assert_contains "$create" "-e GIT_COMMITTER_EMAIL=fleet@example.invalid" "the committer email is passed"
  git -C "$REPO" config --unset user.email
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null wrap --kind scout -- claude >/dev/null 2>&1
  assert_not_contains "$(grep '^create ' "$LOG" | tail -1)" "GIT_AUTHOR" "no half identity is passed"
  pass "the commit identity the clone carries also reaches the sandbox environment"
}

test_the_token_enters_only_through_the_sandbox_secret_store() {
  local create
  new_world token
  printf '%s\n' "$SECRET" >"$CONFIG/sbx-github-token"
  wrap --kind scout --allow example.org -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_equals "$SECRET" "$(cat "$W/secret.stdin")" "the token reaches sbx on stdin"
  assert_contains "$(log)" "secret set github --sandbox $NAME" "the secret is scoped to this sandbox"
  assert_not_contains "$(log)" "$SECRET" "the token is never in any sbx argument"
  assert_contains "$(log)" "ENV-AT-RUN: 0" "the token is never in the environment claude runs under"
  assert_contains "$(log)" "policy allow network --sandbox $NAME github.com:443,api.github.com:443,example.org" "GitHub's TLS port and the extra host are allowed for this sandbox only"
  assert_not_contains "$create" "$SECRET" "the token is not in the create command"
  assert_not_contains "$(log)" "policy allow network github" "the global policy is never touched"
  pass "a GitHub token is stored as a per-sandbox secret and never appears in argv or the environment"
}

test_a_port_pinned_allow_entry_is_accepted() {
  new_world pinpinned
  printf '%s\n' "$SECRET" >"$CONFIG/sbx-github-token"
  wrap --kind scout --allow example.org:8443 -- claude >/dev/null 2>&1
  assert_contains "$(log)" "policy allow network --sandbox $NAME github.com:443,api.github.com:443,example.org:8443" \
    "a host:PORT entry passes through and opens only that port for that host"
  pass "an --allow entry pinned to a port is accepted and reaches sbx unchanged"
}

test_no_token_means_no_secret_and_no_network_rule() {
  new_world notoken
  wrap --kind scout -- claude >/dev/null 2>&1
  assert_not_contains "$(log)" "secret set" "no token configured, no secret stored"
  assert_not_contains "$(log)" "policy allow" "no allow list, no network rule"
  pass "without a token or allow list the sandbox gets neither a secret nor a network rule"
}

test_a_symlinked_token_file_is_ignored() {
  new_world symtoken
  printf '%s\n' "$SECRET" >"$W/elsewhere"
  ln -s "$W/elsewhere" "$CONFIG/sbx-github-token"
  wrap --kind scout -- claude >/dev/null 2>&1
  assert_not_contains "$(log)" "secret set" "a symlinked token file is not followed"
  pass "a symlinked token file is never read"
}

test_nm_ship_gets_the_pipeline_environment_and_network() {
  local out create
  new_world nm
  fake_nm "$W" v1.79.0
  printf '%s\n' "$SECRET" >"$CONFIG/sbx-github-token"
  out=$(wrap --nm -- claude 2>&1) || fail "nm ship run failed: $out"
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "-e NM_HOME=/home/agent/nm" "the pipeline home is VM-local"
  assert_contains "$create" "-e NO_MISTAKES_NO_UPDATE_CHECK=1" "the pipeline does not check for updates"
  assert_contains "$(log)" "cp $FAKE/no-mistakes $NAME:/tmp/fm-no-mistakes" "the host binary is copied into the VM"
  assert_contains "$(log)" "install -m 755 /tmp/fm-no-mistakes /usr/local/bin/no-mistakes" "it is installed as root"
  assert_contains "$(log)" "policy allow network --sandbox $NAME github.com:443,api.github.com:443" "GitHub's TLS port is allowed for this sandbox"
  assert_contains "$(log)" "exec -w $CLONE -e NM_HOME=/home/agent/nm $NAME no-mistakes axi sync" "the pipeline is synced to the clone before the sandbox is removed"
  pass "a no-mistakes ship gets the in-VM pipeline, its network, and a final sync"
}

test_nm_ship_clone_is_prepared_before_the_worker_starts() {
  local out lines
  new_world nmprep
  fake_nm "$W" v1.79.0
  out=$(wrap --nm -- claude 2>&1) || fail "nm ship run failed: $out"
  lines=$(grep -n -e 'exec -w' -e '^run ' -e 'policy allow' "$LOG" | grep -v 'axi sync' | sed 's/^[0-9]*://')
  assert_contains "$lines" "policy allow network" "the network is opened first"
  assert_contains "$lines" "$NAME git remote get-url origin" "the clone's origin is checked inside the VM"
  assert_contains "$lines" "$NAME git fetch -q origin" "origin is fetched inside the VM"
  assert_contains "$lines" "$NAME git remote set-head origin -a" "origin/HEAD is set to the real default branch"
  assert_contains "$lines" "$NAME no-mistakes init" "the pipeline is initialised in the clone"
  [ "$(printf '%s\n' "$lines" | sed -n '1p')" = "$(printf '%s\n' "$lines" | grep -m1 'policy allow')" ] || fail "policy must precede the setup: $lines"
  [ "$(printf '%s\n' "$lines" | grep -n 'no-mistakes init' | cut -d: -f1)" -lt "$(printf '%s\n' "$lines" | grep -n '^run ' | cut -d: -f1)" ] || fail "init must precede the worker: $lines"
  pass "origin is fetched, its default branch set and the pipeline initialised before claude starts"
}

test_nm_ship_gets_the_host_gh_and_survives_one_that_does_not_run() {
  local out
  new_world nmgh
  fake_nm "$W" v1.79.0
  printf '#!/bin/sh\nexit 0\n' >"$FAKE/gh"
  chmod +x "$FAKE/gh"
  out=$(wrap --nm -- claude 2>&1) || fail "nm ship run failed: $out"
  assert_contains "$(log)" "/tmp/fm-gh" "the host gh is copied in"
  assert_contains "$(log)" "install -m 755 /tmp/fm-gh /usr/local/bin/gh" "it is installed ahead of the image's gh"
  : >"$LOG"
  : >"$W/gh.fail"
  out=$(wrap --nm -- claude 2>&1) || fail "a gh that does not run must not stop the worker: $out"
  assert_contains "$out" "does not run inside" "the operator is told CI monitoring keeps the image's gh"
  assert_contains "$(log)" "rm -f /usr/local/bin/gh" "the unusable copy is removed"
  assert_contains "$(log)" "run --name" "claude still starts"
  pass "the host gh is installed for a no-mistakes ship and an unusable copy is dropped"
}

# fork_world <case>: a world whose repository also has a remote naming the
# Firstmate fork, with the fork-only token in the host file the launch reads.
fork_world() {
  new_world "$1"
  git -C "$REPO" remote add fork https://github.com/ICBreakerLA/firstmate
  printf '%s\n' "$SECRET" >"$CONFIG/sbx-github-token"
  FORK_TOKEN_FILE="$W/userhome/fork-gh-token"
  printf '%s\n' "$FORK_SECRET" >"$FORK_TOKEN_FILE"
  export FM_SBX_FORK_TOKEN_FILE="$FORK_TOKEN_FILE"
}

test_a_fork_ship_swaps_the_secret_and_points_origin_at_the_fork() {
  local out lines
  fork_world forkswap
  fake_nm "$W" v1.79.0
  out=$(wrap --nm -- claude 2>&1) || fail "fork ship run failed: $out"
  lines=$(grep -n -e '^secret ' -e '^run ' "$LOG" | sed 's/^[0-9]*://')
  assert_contains "$lines" "secret rm github --sandbox $NAME" "the sandbox's starting credential is removed"
  assert_contains "$lines" "secret set github --sandbox $NAME" "the fork secret is scoped to this sandbox"
  [ "$(printf '%s\n' "$lines" | grep -n 'secret rm' | cut -d: -f1)" -lt "$(printf '%s\n' "$lines" | grep -n 'secret set' | cut -d: -f1)" ] || fail "the old secret must go before the new one is set: $lines"
  assert_contains "$lines" "secret rm github --sandbox $NAME -f" "the removal is non-interactive"
  assert_contains "$lines" "secret set github --sandbox $NAME --command" "the host reads the token file for sbx"
  assert_equals "$FORK_SECRET" "$(cat "$W/secret.stdin")" "the fork token reaches sbx from the host file"
  assert_not_contains "$(log)" "$FORK_SECRET" "the fork token is never in any sbx argument"
  assert_not_contains "$(log)" "$SECRET" "the home's own token is not used for the fork"
  assert_contains "$(log)" "ENV-AT-RUN: 0" "neither token is in the environment claude runs under"
  assert_contains "$(log)" "policy allow network --sandbox $NAME github.com:443,api.github.com:443" "GitHub's TLS port is allowed for this sandbox only"
  assert_equals "https://github.com/ICBreakerLA/firstmate" "$(git -C "$CLONE" remote get-url origin)" "the pipeline pushes to the fork"
  "$BRIDGE" check "$WT" "$CLONE" >/dev/null 2>&1 || true
  assert_equals "https://github.com/ICBreakerLA/firstmate" "$(git -C "$CLONE" remote get-url origin)" "a host read of the clone keeps the fork origin"
  assert_not_contains "$(log)" "run --name $NAME -- claude secret" "claude is the only thing run"
  pass "a fork ship starts with the fork-only token and an origin that is the fork, without anyone swapping them"
}

test_a_fork_swap_never_applies_to_other_work() {
  local out url
  fork_world forkscope
  fake_nm "$W" v1.79.0
  git -C "$REPO" remote remove fork
  url=$(git -C "$CLONE" remote get-url origin)
  out=$(wrap --nm -- claude 2>&1) || fail "ship run failed: $out"
  assert_equals "$SECRET" "$(cat "$W/secret.stdin")" "another repository keeps the home's own token"
  assert_not_contains "$(log)" "secret rm" "no credential is removed for another repository"
  assert_equals "$url" "$(git -C "$CLONE" remote get-url origin)" "another repository keeps its origin"
  git -C "$REPO" remote add fork https://github.com/ICBreakerLA/firstmate
  : >"$LOG"
  out=$(wrap --kind scout -- claude 2>&1) || fail "scout run failed: $out"
  assert_not_contains "$(log)" "secret rm" "a scout never gets the fork token"
  assert_equals "$SECRET" "$(cat "$W/secret.stdin")" "a scout keeps the home's own token"
  pass "the swap applies to a ship of the Firstmate fork only and leaves the home's token for everything else"
}

test_a_fork_ship_without_a_usable_fork_token_keeps_the_home_token_and_says_so() {
  local out
  fork_world forknotoken
  fake_nm "$W" v1.79.0
  rm -f "$FORK_TOKEN_FILE"
  out=$(wrap --nm -- claude 2>&1) || fail "ship run failed: $out"
  assert_contains "$out" "is absent, a symlink or empty" "the missing file is named"
  assert_not_contains "$out" "$FORK_SECRET" "no token is printed"
  assert_equals "$SECRET" "$(cat "$W/secret.stdin")" "the home's token stays in place"
  assert_equals "https://github.com/ICBreakerLA/firstmate" "$(git -C "$CLONE" remote get-url origin)" "the origin is still the fork, never upstream"
  : >"$LOG"
  printf '%s\n' "$FORK_SECRET" >"$W/real-token"
  ln -s "$W/real-token" "$FORK_TOKEN_FILE"
  out=$(wrap --nm -- claude 2>&1) || fail "ship run failed: $out"
  assert_not_contains "$(log)" "secret rm" "a symlinked fork token is never followed"
  : >"$LOG"
  rm -f "$FORK_TOKEN_FILE"
  : >"$FORK_TOKEN_FILE"
  out=$(wrap --nm -- claude 2>&1) || fail "ship run failed: $out"
  assert_not_contains "$(log)" "secret rm" "an empty fork token is never stored"
  pass "an absent, symlinked or empty fork token leaves the sandbox on the home's token with a notice"
}

test_an_explicit_token_beats_the_fork_swap() {
  local out
  fork_world forkenv
  fake_nm "$W" v1.79.0
  out=$(FM_SBX_GH_TOKEN=ghp_EXPLICIT_LAUNCH_TOKEN wrap --nm -- claude 2>&1) || fail "ship run failed: $out"
  assert_equals "ghp_EXPLICIT_LAUNCH_TOKEN" "$(cat "$W/secret.stdin")" "the explicit token is stored"
  assert_not_contains "$(log)" "secret rm" "the fork swap stands aside"
  pass "an explicit FM_SBX_GH_TOKEN is never replaced by the fork token"
}

# fake_lint_tools <world> <shellcheck-version> <actionlint-version> [<vm-shellcheck> <vm-actionlint>]
fake_lint_tools() {
  local w=$1
  printf '#!/usr/bin/env bash\nprintf "ShellCheck - shell script analysis tool\\nversion: %s\\n"\n' "$2" >"$FAKE/shellcheck"
  printf '#!/usr/bin/env bash\nprintf "%s\\n1.22.0 built with go\\n"\n' "$3" >"$FAKE/actionlint"
  chmod +x "$FAKE/shellcheck" "$FAKE/actionlint"
  printf 'ShellCheck - shell script analysis tool\nversion: %s\n' "${4:-$2}" >"$w/vm.shellcheck"
  printf '%s\n1.22.0 built with go\n' "${5:-$3}" >"$w/vm.actionlint"
}

test_nm_ship_gets_the_pinned_host_lint_tools() {
  local out sc al
  new_world lint
  fake_nm "$W" v1.79.0
  sc=$("$ROOT/bin/fm-lint.sh" --required-version)
  al=$("$ROOT/bin/fm-lint-workflows.sh" --required-version)
  fake_lint_tools "$W" "$sc" "$al"
  out=$(wrap --root "$ROOT" --nm -- claude 2>&1) || fail "nm ship run failed: $out"
  assert_contains "$(log)" "cp $FAKE/shellcheck $NAME:/tmp/fm-shellcheck" "the host ShellCheck is copied in"
  assert_contains "$(log)" "install -m 755 /tmp/fm-shellcheck /usr/local/bin/shellcheck" "it is installed on the VM's PATH"
  assert_contains "$(log)" "cp $FAKE/actionlint $NAME:/tmp/fm-actionlint" "the host actionlint is copied in"
  assert_contains "$(log)" "install -m 755 /tmp/fm-actionlint /usr/local/bin/actionlint" "it is installed on the VM's PATH"
  assert_not_contains "$(log)" "policy allow network --sandbox $NAME github.com:443,api.github.com:443,objects" "no network rule is added for the tools"
  assert_not_contains "$out" "the host shellcheck" "nothing is reported about ShellCheck when it is in place"
  assert_not_contains "$out" "the host actionlint" "nothing is reported about actionlint when it is in place"
  : >"$LOG"
  out=$(wrap --root "$ROOT" --kind scout -- claude 2>&1) || fail "scout run failed: $out"
  assert_not_contains "$(log)" "fm-shellcheck" "a scout is not given the lint tools"
  pass "a no-mistakes ship gets the host's pinned ShellCheck and actionlint inside the sandbox"
}

test_lint_tools_of_the_wrong_version_or_that_do_not_run_are_left_out_loudly() {
  local out sc al base
  new_world lintbad
  fake_nm "$W" v1.79.0
  sc=$("$ROOT/bin/fm-lint.sh" --required-version)
  al=$("$ROOT/bin/fm-lint-workflows.sh" --required-version)
  fake_lint_tools "$W" 0.0.1 "$al"
  out=$(wrap --root "$ROOT" --nm -- claude 2>&1) || fail "a wrong host tool must not stop the worker: $out"
  assert_contains "$out" "the host shellcheck reports '0.0.1' but $sc is pinned" "the mismatch is named"
  assert_not_contains "$(log)" "fm-shellcheck" "a ShellCheck of another version is never copied"
  assert_contains "$(log)" "cp $FAKE/actionlint" "the other tool is still provided"
  : >"$LOG"
  fake_lint_tools "$W" "$sc" "$al" "$sc" 9.9.9
  out=$(wrap --root "$ROOT" --nm -- claude 2>&1) || fail "a tool that does not run must not stop the worker: $out"
  assert_contains "$out" "the host actionlint cannot run inside" "an unusable copy is reported"
  assert_contains "$(log)" "rm -f /usr/local/bin/actionlint" "the unusable copy is removed"
  : >"$LOG"
  rm -f "$FAKE/shellcheck" "$FAKE/actionlint"
  base=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" shellcheck actionlint)
  out=$(PATH="$FAKE:$base" wrap --root "$ROOT" --nm -- claude 2>&1) || fail "absent host tools must not stop the worker: $out"
  assert_contains "$out" "the host shellcheck reports 'nothing'" "an absent tool is reported"
  assert_contains "$(log)" "run --name" "claude still starts"
  pass "a host tool at another version, absent or unable to run is never installed and the lint step still fails naming it"
}

test_nm_version_mismatch_and_pin_refuse() {
  local out rc
  new_world nmver
  fake_nm "$W" v1.79.0
  printf 'no-mistakes version v1.80.1\n' >"$W/vm.nmver"
  out=$(wrap --nm -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a VM binary of another version must refuse: $out"
  assert_contains "$out" "refusing to run a different pipeline" "the refusal names the mismatch"
  assert_not_contains "$(log)" "run --name" "claude never starts"
  [ ! -s "$LIVE" ] || fail "the sandbox must be removed: $(cat "$LIVE")"
  fake_nm "$W" v1.79.0
  out=$(wrap --nm --nm-pin v1.78.0 -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a host version other than the pin must refuse: $out"
  assert_contains "$out" "pins no-mistakes v1.78.0 but the host runs v1.79.0" "the refusal names both versions"
  out=$(wrap --nm --nm-pin v1.79.0 -- claude 2>&1) || fail "a matching pin must launch: $out"
  pass "a VM copy that differs from the host, or a host that differs from the pin, refuses before the worker starts"
}

test_nm_init_failure_refuses_and_removes() {
  local out rc
  new_world nminit
  fake_nm "$W" v1.79.0
  : >"$W/init.fail"
  out=$(wrap --nm -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a failed init must refuse: $out"
  assert_contains "$out" "no-mistakes init failed" "the refusal names the step"
  assert_not_contains "$(log)" "run --name" "claude never starts"
  [ ! -s "$LIVE" ] || fail "the sandbox must be removed: $(cat "$LIVE")"
  pass "a failed in-VM init stops the launch and removes the sandbox"
}

test_nm_without_a_host_binary_refuses_and_still_removes() {
  local out rc
  new_world nobin
  out=$(PATH="$FAKE:/usr/bin:/bin" HOME="$W/userhome" "$RUNSH" --id t1 --config "$CONFIG" --state "$STATE" --data "$DATA" --root "$HOMEDIR" --wt "$WT" --clone "$CLONE" --name "$NAME" --nm -- claude 2>&1); rc=$?
  if PATH=/usr/bin:/bin command -v no-mistakes >/dev/null 2>&1; then
    pass "skipped: a host no-mistakes is on the base PATH"
    return
  fi
  expect_code 2 "$rc" "a ship without the host binary must refuse: $out"
  assert_contains "$out" "no-mistakes is not installed" "the refusal names the missing binary"
  assert_not_contains "$(log)" "run --name" "claude never starts"
  [ ! -s "$LIVE" ] || fail "the half-built sandbox must be removed: $(cat "$LIVE")"
  pass "a missing host no-mistakes refuses and leaves no sandbox"
}

test_npm_cache_is_mounted_read_only_with_offline_settings() {
  local create
  new_world npm
  mkdir -p "$W/cache"
  wrap --kind scout --npm-cache "$W/cache" -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "$W/cache:ro" "the cache is read-only"
  assert_contains "$create" "-e NPM_CONFIG_CACHE=$W/cache" "npm is pointed at the cache"
  assert_contains "$create" "-e NPM_CONFIG_PREFER_OFFLINE=true" "npm prefers the cache"
  assert_contains "$create" "-e NPM_CONFIG_LOGS_DIR=/tmp/npm-logs" "logs go to a writable place"
  new_world npm-none
  wrap --kind scout -- claude >/dev/null 2>&1
  assert_not_contains "$(grep '^create ' "$LOG")" "NPM_CONFIG" "no cache, no npm settings"
  pass "an npm seed cache is mounted read-only with offline settings, and only when given"
}

test_user_claude_agents_are_copied_only_when_the_folder_exists() {
  new_world agents
  mkdir -p "$W/userhome/.claude/agents"
  wrap --kind scout -- claude >/dev/null 2>&1
  assert_contains "$(log)" "exec $NAME mkdir -p /home/agent/.claude" "the VM user home .claude directory is prepared"
  assert_contains "$(log)" "cp $W/userhome/.claude/agents $NAME:/home/agent/.claude/" "the host agent definitions are copied into the VM user home"
  new_world agents-none
  wrap --kind scout -- claude >/dev/null 2>&1
  assert_not_contains "$(log)" ".claude/agents" "no agents folder, no agents copy"
  pass "the host Claude agents are copied only when the folder exists"
}

test_the_worker_runs_the_hosts_claude_version() {
  local out versions=/home/agent/.local/share/claude/versions link=/home/agent/.local/bin/claude relink run
  new_world claudever
  fake_claude 2.1.354 2.1.306 2.1.354
  out=$(wrap --kind scout -- claude 2>&1) || fail "scout run failed: $out"
  assert_contains "$(log)" "cp $FAKE/claude $NAME:/tmp/fm-claude" "the host binary is copied in"
  relink=$(grep -nF "exec $NAME ln -sfn $versions/2.1.354 $link" "$LOG" | cut -d: -f1)
  run=$(grep -n "^run --name" "$LOG" | cut -d: -f1)
  [ -n "$relink" ] && [ -n "$run" ] && [ "$relink" -lt "$run" ] || fail "the VM's claude must be the host's before the worker starts: $(log)"
  assert_not_contains "$(log)" "policy allow" "no network host is opened for the copy"
  assert_not_contains "$out" "Claude Code version" "nothing is reported when the host version is in place"
  : >"$LOG"
  fake_claude 2.1.306 2.1.306
  out=$(wrap --kind scout -- claude 2>&1) || fail "scout run failed: $out"
  assert_not_contains "$(log)" "fm-claude" "an image already at the host's version gets no copy"
  assert_not_contains "$out" "Claude Code version" "nothing is reported when the versions already match"
  pass "a sandboxed worker starts on the host's Claude Code version without a new network host"
}

# assert_image_claude_kept <output> <reason>: exactly one warning naming the
# reason, the image's claude still linked, and the worker started.
assert_image_claude_kept() {
  assert_equals 1 "$(printf '%s\n' "$1" | grep -c '^warning: .*Claude Code version')" "exactly one warning is printed: $1"
  assert_contains "$1" "$2" "the warning gives the reason"
  assert_not_contains "$(log)" " ln -sfn /home/agent/.local/share/claude" "the image's claude stays linked"
  assert_contains "$(log)" "run --name $NAME -- claude" "the worker still starts"
}

test_an_unusable_host_claude_leaves_the_images_version_with_one_warning() {
  local out base
  new_world claudebad
  fake_claude 2.1.354 2.1.306
  out=$(wrap --kind scout -- claude 2>&1) || fail "a copy that does not run must not stop the worker: $out"
  assert_image_claude_kept "$out" "the host claude 2.1.354 does not run there"
  assert_contains "$(log)" "rm -f /tmp/fm-claude /home/agent/.local/share/claude/versions/2.1.354" "the unusable copy is removed"
  : >"$LOG"
  printf '#!/usr/bin/env bash\necho "2.1.354 (Claude Code)"\n' >"$FAKE/claude"
  out=$(wrap --kind scout -- claude 2>&1) || fail "a script install must not stop the worker: $out"
  assert_image_claude_kept "$out" "is a script, not a native binary"
  assert_not_contains "$(log)" ":/tmp/fm-claude" "a script is never copied"
  : >"$LOG"
  rm -f "$FAKE/claude"
  base=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" claude)
  out=$(PATH="$FAKE:$base" wrap --kind scout -- claude 2>&1) || fail "an absent host claude must not stop the worker: $out"
  assert_image_claude_kept "$out" "claude is not on the host's PATH"
  pass "an unusable host claude leaves the image's version in place with one warning and the worker starts"
}

test_hooks_path_mount_requires_the_homes_own_state() {
  local create
  new_world hooks
  mkdir -p "$STATE/t1.hooks" "$W/foreign-hooks"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$STATE/t1.hooks" wrap --kind scout -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "$STATE/t1.hooks:ro" "the home's own hooks directory is mounted read-only"
  assert_contains "$create" "-e GIT_CONFIG_KEY_0=core.hooksPath" "the hooks path is configured in the VM"
  new_world hooks-foreign
  mkdir -p "$W/foreign-hooks"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$W/foreign-hooks" wrap --kind scout -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_not_contains "$create" "foreign-hooks" "a hooks directory outside this home's state is never mounted"
  pass "only this home's own hooks directory is mounted"
}

test_links_resolve_the_brief_paths_inside_the_vm() {
  new_world links
  wrap --kind scout -- claude >/dev/null 2>&1
  assert_contains "$(log)" "exec -u root $NAME sh -c" "the links are made as root"
  assert_contains "$(log)" "t1.sbx/status $STATE/t1.status $CLONE $WT" "the status and worktree paths map to the channel and the clone"
  pass "the brief's status and worktree paths resolve inside the VM"
}

test_refusals_happen_before_any_sandbox_exists() {
  local out rc
  new_world refuse
  out=$(wrap --kind scout --name my-sandbox -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a non-fleet name must refuse"
  assert_contains "$out" "not a fleet sandbox name" "the refusal names the rule"
  out=$(wrap --kind scout --memory lots -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a malformed memory must refuse"
  out=$(wrap --kind scout --allow 'a b;rm' -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a hostile allow list must refuse"
  out=$(wrap --kind scout --allow 'example.org:' -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "an empty port must refuse"
  out=$(wrap --kind scout --allow ':8443' -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "an empty host must refuse"
  out=$(wrap --kind scout --allow 'a:b:c' -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a double-colon entry must refuse"
  out=$(wrap --kind scout 2>&1); rc=$?
  expect_code 2 "$rc" "a missing claude command must refuse"
  out=$(wrap --kind other -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "an unknown kind must refuse"
  out=$(wrap --kind scout --bogus -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "an unknown argument must refuse"
  mkdir -p "$W/noclone"
  out=$(HOME="$W/userhome" PATH="$FAKE:$PATH" "$RUNSH" --id t1 --config "$CONFIG" --state "$STATE" --data "$DATA" --root "$HOMEDIR" --wt "$WT" --clone "$W/noclone" --name "$NAME" --kind scout -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a missing clone must refuse"
  assert_not_contains "$(log)" "create " "no refusal reaches sbx create"
  pass "malformed or unsafe arguments refuse before any sandbox is created"
}

test_a_stopped_daemon_refuses() {
  local out rc
  new_world down
  printf '#!/usr/bin/env bash\necho "Status: stopped"; exit 1\n' >"$FAKE/sbx"
  out=$(wrap --kind scout -- claude 2>&1); rc=$?
  expect_code 1 "$rc" "a stopped daemon must refuse: $out"
  assert_contains "$out" "daemon is not running" "the refusal names the daemon"
  pass "a stopped daemon refuses"
}

test_a_failed_create_removes_nothing_foreign_and_reports() {
  local out rc
  new_world createfail
  sed -i 's/^create) .*/create) exit 1 ;;/' "$FAKE/sbx"
  out=$(wrap --kind scout -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a failed create must fail: $out"
  assert_contains "$out" "sbx create failed" "the failure is named"
  assert_not_contains "$(log)" "run --name" "claude never starts"
  pass "a failed create stops the launch"
}

# A pane that is killed signals the whole foreground process group, so the test
# does too: bash runs a trap only after its foreground child has ended.
# INT is not covered: a background job starts with SIGINT ignored, which no
# trap can undo, so only an interactive pane delivers it.
test_signals_remove_the_sandbox() {
  local pid sig
  for sig in TERM HUP; do
    new_world "sig-$sig"
    : >"$W/run.hang"
    HOME="$W/userhome" PATH="$FAKE:$PATH" setsid "$RUNSH" --id t1 --config "$CONFIG" --state "$STATE" --data "$DATA" \
      --root "$HOMEDIR" --wt "$WT" --clone "$CLONE" --name "$NAME" --kind scout -- claude >/dev/null 2>&1 &
    pid=$!
    for _ in $(seq 1 100); do [ -e "$W/run.started" ] && break; sleep 0.1; done
    [ -e "$W/run.started" ] || fail "the fake claude never started under $sig"
    kill -"$sig" -- "-$pid" 2>/dev/null
    for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL -- "-$pid" 2>/dev/null
      fail "the wrapper outlived $sig"
    fi
    assert_contains "$(log)" "rm --force $NAME" "$sig removes the sandbox"
    [ ! -s "$LIVE" ] || fail "no sandbox may remain after $sig"
  done
  pass "TERM and HUP each remove the sandbox before the wrapper exits"
}

test_a_ship_brings_its_commits_back_on_exit() {
  new_world shipback
  git -C "$CLONE" checkout -q -b fm/t1
  printf 'work\n' >>"$CLONE/README.md"
  git -C "$CLONE" -c user.name=T -c user.email=t@example.invalid commit -qam work
  wrap -- claude >/dev/null 2>&1
  assert_equals "$(git -C "$CLONE" rev-parse HEAD)" "$(git -C "$REPO" rev-parse refs/heads/fm/t1)" "the clone's commits are on the host after exit"
  assert_not_contains "$(log)" "relay" "the relay is a host process, not an sbx command"
  pass "a ship's commits reach the host worktree repository when the wrapper exits"
}

# verify_world: a host sm-verify stub plus the config/sbx-verify naming it.
verify_world() {
  mkdir -p "$W/hostbin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/smv.log"\n' "$W" >"$W/hostbin/sm-verify"
  chmod +x "$W/hostbin/sm-verify"
  printf 'app-id=com.example.app\nsm-verify=%s\nlease-dir=%s/lease\n' "$W/hostbin/sm-verify" "$W" >"$CONFIG/sbx-verify"
}

test_verify_flag_mounts_the_spool_and_runs_the_broker() {
  local create out rc
  new_world verify
  verify_world
  out=$(wrap --kind scout --verify app -- claude 2>&1); rc=$?
  expect_code 0 "$rc" "the wrapper still returns claude's exit code: $out"
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" " $STATE/t1.sbx-verify/req " "the request spool is mounted writable"
  assert_contains "$create" " $STATE/t1.sbx-verify/res:ro" "the result directory is mounted read-only"
  assert_not_contains "$create" "sbx-verify/host" "the host-only directory is never mounted"
  assert_not_contains "$create" "$W/hostbin" "the pinned sm-verify is never mounted"
  assert_contains "$create" "-e FM_SBX_VERIFY_SPOOL=$STATE/t1.sbx-verify/req" "the worker learns its spool"
  assert_absent "$STATE/t1.sbx-verify/host/broker.pid" "no broker is left running"
  pass "--verify mounts the spool and result directory and names the spool"
}

test_verify_flag_off_changes_nothing() {
  local create
  new_world noverify
  verify_world
  wrap --kind scout -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_not_contains "$create" ".sbx-verify" "no verification mount without the flag"
  assert_not_contains "$create" "FM_SBX_VERIFY_SPOOL" "no verification variable without the flag"
  assert_absent "$STATE/t1.sbx-verify" "no spool is created without the flag"
  pass "without --verify the run is exactly as before"
}

test_verify_refusals_happen_before_any_sandbox_exists() {
  local rc
  new_world verifybad
  wrap --kind scout --verify app -- claude >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "a missing config/sbx-verify refuses"
  assert_not_contains "$(log)" "create " "nothing was created"
  wrap --kind scout --verify other -- claude >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "an unknown verify value refuses"
  assert_not_contains "$(log)" "create " "nothing was created"
  pass "a bad or missing verification setup refuses before the sandbox is created"
}

test_verify_signal_stops_the_broker_and_forces_down() {
  local pid
  new_world verifysig
  verify_world
  : >"$W/run.hang"
  HOME="$W/userhome" PATH="$FAKE:$PATH" setsid "$RUNSH" --id t1 --config "$CONFIG" --state "$STATE" --data "$DATA" \
    --root "$HOMEDIR" --wt "$WT" --clone "$CLONE" --name "$NAME" --kind scout --verify app -- claude >/dev/null 2>/dev/null &
  pid=$!
  for _ in $(seq 1 100); do [ -f "$W/run.started" ] && break; sleep 0.1; done
  [ -f "$W/run.started" ] || fail "the sandbox never started"
  printf '{"verb":"up"}' >"$STATE/t1.sbx-verify/req/1.json"
  for _ in $(seq 1 100); do [ -f "$STATE/t1.sbx-verify/res/1.json" ] && break; sleep 0.1; done
  [ -f "$STATE/t1.sbx-verify/res/1.json" ] || fail "the broker never answered"
  kill -TERM -- "-$pid"
  for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  ! kill -0 "$pid" 2>/dev/null || fail "the wrapper outlived TERM"
  assert_contains "$(cat "$W/smv.log")" "down" "the emulator is forced down when the wrapper is terminated"
  sleep 1; assert_contains "$(cat "$STATE/t1.sbx-verify/host/audit.log")" broker-stop "the broker ran and stopped with the sandbox"
  assert_absent "$STATE/t1.sbx-verify/host/broker.pid" "no broker is left running"
  pass "terminating a verifying sandbox stops the broker with a forced emulator shutdown"
}

# fake_local_server <world> up|down: a host curl standing in for llama-server.
fake_local_server() {
  cat >"$FAKE/curl" <<SH
#!/usr/bin/env bash
[ "$2" = up ] || exit 7
echo '{"data":[{"id":"qwen3.8-27b-gsq-rco"}]}'
SH
  chmod +x "$FAKE/curl"
}

# claim_slot <task>: the spawn's claim of the one local slot, taken the way
# bin/fm-spawn.sh takes it, for the wrapper to take over.
claim_slot() {
  (
    # shellcheck source=bin/fm-local-llm-lib.sh
    . "$ROOT/bin/fm-local-llm-lib.sh"
    FM_LOCAL_LLM_LOCK="$W/llm.lock" fm_local_llm_claim "$1"
  ) || fail "the test could not claim the local slot"
}

# release_slot: what a wrapper's exit does to a claim nobody took over.
release_slot() {
  exec 6<>"$W/llm.lock.handoff"
  exec 6>&-
}

# slot_free: 0 once nothing holds the local slot (a released holder may take a
# moment to exit).
slot_free() {
  local _
  for _ in $(seq 1 50); do
    flock -n "$W/llm.lock" true 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

test_local_llm_gets_its_environment_a_scoped_rule_and_the_lock() {
  local create
  new_world llm
  fake_local_server "$W" up
  claim_slot t1
  FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm -- claude --model qwen3.8-27b-gsq-rco >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "-e ANTHROPIC_BASE_URL=http://host.docker.internal:8080" "the worker talks to the host server"
  assert_contains "$create" "-e ANTHROPIC_AUTH_TOKEN=local-llm-no-credential" "the token is a placeholder"
  assert_contains "$create" "-e ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen3.8-27b-gsq-rco" "the background tier maps to the local model"
  assert_contains "$create" "-e CLAUDE_CODE_SUBAGENT_MODEL=qwen3.8-27b-gsq-rco" "subagents map to the local model"
  assert_contains "$create" "-e CLAUDE_CODE_AUTO_COMPACT_WINDOW=130000" "auto-compact is set for this sandbox only"
  assert_contains "$(log)" "policy allow network --sandbox $NAME localhost:8080" "the server port is allowed for this sandbox only"
  assert_not_contains "$(log)" "policy allow network localhost" "no global policy change"
  assert_contains "$(log)" "secret rm anthropic --sandbox $NAME -f" "the sandbox's inherited Claude sign-in is removed for this sandbox only"
  assert_not_contains "$(log)" "secret set anthropic" "no Anthropic secret is stored in its place"
  assert_contains "$(log)" "policy deny network --sandbox $NAME api.anthropic.com" "the Anthropic API is denied for this sandbox only"
  assert_not_contains "$(log)" "policy deny network api.anthropic.com" "no global deny"
  assert_contains "$(log)" "exec $NAME curl -fsS --max-time 10 https://api.anthropic.com/v1/models" "the sandbox's lack of Anthropic access is checked"
  [ "$(grep -n 'secret rm anthropic' "$LOG" | cut -d: -f1)" -lt "$(grep -n '^run ' "$LOG" | head -1 | cut -d: -f1)" ] ||
    fail "the sign-in must be gone before the worker starts"
  assert_contains "$(log)" "exec $NAME curl" "the sandbox's reach of the server is checked before the worker starts"
  assert_contains "$(log)" "LOCK-HELD-AT-RUN" "the one-local-worker lock is held while the worker runs"
  [ "$(grep -n 'policy allow' "$LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n '^run ' "$LOG" | head -1 | cut -d: -f1)" ] ||
    fail "the rule must exist before the worker starts"
  slot_free || fail "the slot must be free after the wrapper exits"
  pass "the local profile gets its environment, a sandbox-scoped rule and the spawn's claim for the worker's life"
}

# fake_slow_local_server <world> <minimum-bound>: a host curl that answers
# /v1/models only when its --max-time is at least <minimum-bound>, recording
# the bound it was given. Models a server alive but slower than the 5 s
# pre-launch check.
fake_slow_local_server() {
  cat >"$FAKE/curl" <<SH
#!/usr/bin/env bash
bound= prev=
for a in "\$@"; do
  case "\$prev" in --max-time|-m) bound=\$a ;; esac
  prev=\$a
done
printf '%s\\n' "\$bound" >>"$W/curl.bound"
[ -n "\$bound" ] && [ "\$bound" -ge $2 ] || exit 28
echo '{"data":[{"id":"qwen3.8-27b-gsq-rco"}]}'
SH
  chmod +x "$FAKE/curl"
}

test_local_llm_uses_the_dispatch_health_bound_for_its_recheck() {
  local out rc
  new_world llm-bound
  fake_slow_local_server "$W" 30
  claim_slot t1
  out=$(FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm -- claude 2>&1); rc=$?
  expect_code 1 "$rc" "without the dispatch bound the 5s pre-launch default must refuse: $out"
  assert_contains "$out" "local model server is not answering" "the slow server is refused at the default bound"
  assert_not_contains "$(log)" "create " "no sandbox is created"
  slot_free || fail "the refusing wrapper's exit must release the slot"
  claim_slot t1
  out=$(FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm --local-llm-health-timeout 30 -- claude 2>&1); rc=$?
  expect_code 0 "$rc" "the dispatch bound must let the slow server through: $out"
  assert_contains "$(cat "$W/curl.bound")" "30" "the recheck uses the dispatch bound"
  assert_contains "$(log)" "exec $NAME curl -fsS --max-time 30 http://host.docker.internal:8080/v1/models" "the in-VM positive check uses the dispatch bound"
  assert_contains "$(log)" "exec $NAME curl -fsS --max-time 10 https://api.anthropic.com/v1/models" "the negative Anthropic check stays short"
  slot_free || fail "the slot must be free after the wrapper exits"
  pass "the wrapper recheck uses the dispatch health bound, so a slow-but-alive server keeps its local model"
}

test_local_llm_off_changes_nothing() {
  local create
  new_world llm-off
  wrap --kind scout -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_not_contains "$create" "ANTHROPIC_BASE_URL" "no local environment without the flag"
  assert_not_contains "$(log)" "localhost:8080" "no local rule without the flag"
  assert_not_contains "$(log)" "LOCK-" "no lock without the flag"
  pass "without --local-llm nothing local is added"
}

test_local_llm_refuses_before_any_sandbox_exists() {
  local out rc
  new_world llm-down
  fake_local_server "$W" down
  claim_slot t1
  out=$(FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm -- claude 2>&1); rc=$?
  expect_code 1 "$rc" "a silent server must refuse"
  assert_contains "$out" "local model server is not answering" "the refusal says why"
  assert_not_contains "$(log)" "create " "no sandbox is created"
  slot_free || fail "the refusing wrapper's exit must release the slot"
  pass "a down server refuses before a sandbox exists and releases the slot"
}

test_local_llm_failed_preflight_releases_the_slot() {
  local out rc
  new_world llm-preflight
  fake_local_server "$W" up
  : >"$W/daemon.down"
  claim_slot t1
  out=$(FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm -- claude 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a stopped daemon must stop the wrapper: $out"
  assert_not_contains "$(log)" "create " "no sandbox is created"
  slot_free || fail "a wrapper that fails its preflight must release the slot"
  pass "a wrapper that fails its preflight releases the spawn's claim"
}

test_local_llm_without_its_spawns_claim_is_refused() {
  local out rc
  new_world llm-noclaim
  fake_local_server "$W" up
  out=$(FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm -- claude 2>&1); rc=$?
  expect_code 1 "$rc" "a wrapper with no claim must refuse: $out"
  assert_contains "$out" "task t1 holds no local-model claim" "the refusal says why"
  claim_slot t2
  out=$(FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm -- claude 2>&1); rc=$?
  expect_code 1 "$rc" "another task's claim must refuse: $out"
  assert_contains "$out" "task t1 holds no local-model claim" "the refusal says why"
  ! flock -n "$W/llm.lock" true || fail "a refused wrapper must leave the other task's claim held"
  release_slot
  slot_free || fail "the other task's claim must end"
  assert_not_contains "$(log)" "create " "no sandbox is created"
  pass "a wrapper without its own spawn's claim is refused before a sandbox exists"
}

test_local_llm_reachable_anthropic_stops_the_launch() {
  local out rc
  new_world llm-anthropic
  fake_local_server "$W" up
  : >"$W/vm.anthropic"
  claim_slot t1
  out=$(FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a sandbox that still reaches Anthropic must stop the launch"
  assert_contains "$out" "can still reach api.anthropic.com" "the refusal says why"
  ! grep -q '^run ' "$LOG" || fail "no worker may be started"
  [ ! -s "$LIVE" ] || fail "no sandbox may remain: $(cat "$LIVE")"
  pass "a sandbox that can still reach the Anthropic API stops the launch and is removed"
}

test_local_llm_unreachable_from_the_vm_removes_the_sandbox() {
  local out rc
  new_world llm-vm
  fake_local_server "$W" up
  : >"$W/vm.unreachable"
  claim_slot t1
  out=$(FM_LOCAL_LLM_LOCK="$W/llm.lock" wrap --kind scout --local-llm -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "an unreachable server must stop the launch"
  assert_contains "$out" "cannot reach the local model server" "the refusal says why"
  ! grep -q '^run ' "$LOG" || fail "no worker may be started"
  assert_contains "$(log)" "rm --force $NAME" "the sandbox is removed"
  [ ! -s "$LIVE" ] || fail "no sandbox may remain: $(cat "$LIVE")"
  pass "a VM that cannot reach the server stops the launch and removes the sandbox"
}


# or_world <case>: the standard world plus the OpenRouter key file and a fake
# curl that answers the host-side usage reading from a counter (1.00 before,
# 1.25 after).
or_world() {
  new_world "$1"
  printf '%s\n' "$OR_KEY" >"$W/or-key"
  cat >"$FAKE/curl" <<SH
#!/usr/bin/env bash
cat >/dev/null
n=\$(cat "$W/curl.n" 2>/dev/null || echo 0)
echo \$((n + 1)) >"$W/curl.n"
if [ "\$n" = 0 ]; then u=1.00; else u=1.25; fi
printf '{"data":{"usage":%s}}\n200' "\$u"
SH
  chmod +x "$FAKE/curl"
}

or_wrap() { FM_OPENROUTER_KEY_FILE="$W/or-key" wrap "$@"; }

test_openrouter_gets_its_environment_scoped_rules_and_checks() {
  local create
  or_world or
  or_wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude --model qwen/qwen3.8-27b >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_contains "$create" "-e ANTHROPIC_BASE_URL=https://openrouter.ai/api" "the worker talks to OpenRouter"
  assert_contains "$create" "-e ANTHROPIC_AUTH_TOKEN=sk-or-placeholder-firstmate" "the VM's bearer token is a fixed placeholder"
  assert_not_contains "$create" "$OR_KEY" "the key is not in the create command"
  assert_contains "$create" "-e ANTHROPIC_API_KEY=" "the API key variable is empty"
  assert_not_contains "$create" "ANTHROPIC_API_KEY=$OR_KEY" "the key is not the API key"
  assert_contains "$create" "-e ANTHROPIC_MODEL=qwen/qwen3.8-27b" "the model is set"
  assert_contains "$create" "-e ANTHROPIC_DEFAULT_OPUS_MODEL=qwen/qwen3.8-27b" "the top tier maps to the model"
  assert_contains "$create" "-e ANTHROPIC_DEFAULT_SONNET_MODEL=qwen/qwen3.8-27b" "the middle tier maps to the model"
  assert_contains "$create" "-e ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen/qwen3.8-27b" "the background tier maps to the model"
  assert_contains "$create" "-e CLAUDE_CODE_SUBAGENT_MODEL=qwen/qwen3.8-27b" "subagents map to the model"
  assert_contains "$create" "-e CLAUDE_CODE_AUTO_COMPACT_WINDOW=600000" "auto-compact is 600000"
  assert_contains "$create" "-e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1" "nonessential traffic is off"
  assert_contains "$create" "-e CLAUDE_CODE_ATTRIBUTION_HEADER=0" "the attribution header is off"
  assert_contains "$(log)" "secret set-custom --sandbox $NAME --host openrouter.ai --placeholder sk-or-placeholder-firstmate --command tr -d" "the proxy gets a sandbox-scoped secret whose command names only the host key file"
  printf '%s' "$OR_KEY" >"$W/or-key.expect"
  cmp -s "$W/or-key.expect" "$W/or-secret" || fail "the secret's command reads the exact key on the host, with no trailing whitespace"
  assert_not_contains "$(log)" "$OR_KEY" "the key is never in any sbx argument"
  assert_contains "$(log)" "ENV-AT-RUN: 0" "the key is never in the environment claude runs under"
  assert_contains "$(log)" "policy allow network --sandbox $NAME openrouter.ai:443" "OpenRouter's TLS port is allowed for this sandbox only"
  assert_not_contains "$(log)" "policy allow network openrouter.ai" "no global allow"
  assert_contains "$(log)" "policy deny network --sandbox $NAME api.anthropic.com" "the Anthropic API is denied for this sandbox only"
  assert_not_contains "$(log)" "policy deny network api.anthropic.com" "no global deny"
  assert_contains "$(log)" "secret rm anthropic --sandbox $NAME -f" "the inherited sign-in is removed for this sandbox only"
  assert_not_contains "$(log)" "secret set anthropic" "no Anthropic secret is stored in its place"
  assert_contains "$(log)" "exec $NAME curl -fsS --max-time 10 -H Authorization: Bearer $FM_OPENROUTER_AUTH_PLACEHOLDER https://openrouter.ai/api/v1/key" "OpenRouter authentication is checked from the VM with the placeholder"
  assert_contains "$(log)" "exec $NAME curl -fsS --max-time 10 https://api.anthropic.com/v1/models" "the lack of Anthropic access is checked"
  assert_not_contains "$(log)" "LOCK-" "there is no concurrency lock"
  [ "$(grep -n '^create ' "$LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n 'secret set-custom' "$LOG" | head -1 | cut -d: -f1)" ] ||
    fail "the secret must be stored once the sandbox exists"
  [ "$(grep -n 'secret set-custom' "$LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n 'Authorization: Bearer' "$LOG" | head -1 | cut -d: -f1)" ] ||
    fail "the secret must be stored before the substitution check"
  [ "$(grep -n 'secret rm anthropic' "$LOG" | cut -d: -f1)" -lt "$(grep -n '^run ' "$LOG" | head -1 | cut -d: -f1)" ] ||
    fail "the sign-in must be gone before the worker starts"
  [ "$(grep -n 'policy allow' "$LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n '^run ' "$LOG" | head -1 | cut -d: -f1)" ] ||
    fail "the rules must exist before the worker starts"
  pass "the OpenRouter profile gets its placeholder, sandbox-scoped secret and rules before the worker starts"
}

test_openrouter_off_changes_nothing() {
  local create
  or_world or-off
  or_wrap --kind scout -- claude >/dev/null 2>&1
  create=$(grep '^create ' "$LOG")
  assert_not_contains "$create" "ANTHROPIC_AUTH_TOKEN" "no OpenRouter environment without the flag"
  assert_not_contains "$(log)" "openrouter.ai" "no OpenRouter rule without the flag"
  assert_not_contains "$(log)" "set-custom" "no OpenRouter secret without the flag"
  assert_absent "$DATA/t1/openrouter-usage.log" "no usage log without the flag"
  pass "without --openrouter nothing OpenRouter is added"
}

test_openrouter_refuses_before_any_sandbox_exists() {
  local out rc
  or_world or-nokey
  rm -f "$W/or-key"
  out=$(or_wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude 2>&1); rc=$?
  expect_code 1 "$rc" "a missing key must refuse"
  assert_contains "$out" "needs its key in" "the refusal says why"
  assert_not_contains "$(log)" "create " "no sandbox is created"
  or_world or-badid
  out=$(or_wrap --kind scout --openrouter 'not-an-id' -- claude 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a bad model id must refuse: $out"
  assert_not_contains "$(log)" "create " "no sandbox is created for a bad id"
  or_world or-both
  out=$(or_wrap --kind scout --openrouter qwen/qwen3.8-27b --local-llm -- claude 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "both profiles must refuse: $out"
  assert_not_contains "$(log)" "create " "no sandbox is created for both profiles"
  pass "a missing key, a bad id or both profiles refuse before a sandbox exists"
}

test_openrouter_reachable_anthropic_stops_the_launch() {
  local out rc
  or_world or-anthropic
  : >"$W/vm.anthropic"
  out=$(or_wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a sandbox that still reaches Anthropic must stop the launch"
  assert_contains "$out" "can still reach api.anthropic.com" "the refusal says why"
  assert_not_contains "$out" "$OR_KEY" "the key is not printed"
  ! grep -q '^run ' "$LOG" || fail "no worker may be started"
  [ ! -s "$LIVE" ] || fail "no sandbox may remain: $(cat "$LIVE")"
  pass "an OpenRouter sandbox that can still reach the Anthropic API stops the launch and is removed"
}

test_openrouter_unreachable_from_the_vm_removes_the_sandbox() {
  local out rc
  or_world or-vm
  : >"$W/vm.unreachable"
  out=$(or_wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "an unreachable OpenRouter must stop the launch"
  assert_contains "$out" "cannot authenticate to OpenRouter" "the refusal says why"
  ! grep -q '^run ' "$LOG" || fail "no worker may be started"
  assert_contains "$(log)" "rm --force $NAME" "the sandbox is removed"
  [ ! -s "$LIVE" ] || fail "no sandbox may remain: $(cat "$LIVE")"
  pass "a VM that cannot reach OpenRouter stops the launch and removes the sandbox"
}

test_openrouter_secret_failure_removes_the_sandbox() {
  local out rc
  or_world or-secretfail
  : >"$W/secret.fail"
  out=$(or_wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a secret that cannot be stored must stop the launch: $out"
  assert_contains "$out" "could not store the OpenRouter secret" "the refusal names the step"
  assert_not_contains "$out" "$OR_KEY" "the key is not printed"
  assert_not_contains "$(log)" "run --name" "claude never starts"
  assert_contains "$(log)" "rm --force $NAME" "the sandbox is removed"
  [ ! -s "$LIVE" ] || fail "no sandbox may remain: $(cat "$LIVE")"
  pass "a failed OpenRouter secret stops the launch and removes the sandbox"
}

test_openrouter_unsubstituted_key_stops_the_launch() {
  local out rc
  or_world or-nosub
  : >"$W/secret.empty"
  out=$(or_wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude 2>&1); rc=$?
  expect_code 2 "$rc" "a secret that does not substitute must stop the launch: $out"
  assert_contains "$out" "cannot authenticate to OpenRouter" "the refusal names the authentication check"
  assert_not_contains "$out" "$OR_KEY" "the key is not printed"
  ! grep -q '^run ' "$LOG" || fail "no worker may be started"
  assert_contains "$(log)" "rm --force $NAME" "the sandbox is removed"
  [ ! -s "$LIVE" ] || fail "no sandbox may remain: $(cat "$LIVE")"
  pass "a proxy that does not substitute the key stops the launch and removes the sandbox"
}

test_openrouter_secret_reads_a_key_file_with_spaces() {
  local dir
  or_world or-path
  dir="$W/key dir"
  mkdir -p "$dir"
  printf '%s\n' "$OR_KEY" >"$dir/or key"
  FM_OPENROUTER_KEY_FILE="$dir/or key" wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude >/dev/null 2>&1
  printf '%s' "$OR_KEY" >"$W/or-key.expect"
  cmp -s "$W/or-key.expect" "$W/or-secret" || fail "a key path containing a space is quoted and the key is stripped"
  assert_not_contains "$(log)" "$OR_KEY" "the key is never in any sbx argument"
  pass "a key file path containing a space still yields the exact key"
}

test_openrouter_logs_the_tasks_cost_without_the_key() {
  or_world or-usage
  or_wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude >/dev/null 2>&1
  assert_grep "model=qwen/qwen3.8-27b before=1.00 after=1.25 cost_usd=0.250000" "$DATA/t1/openrouter-usage.log" "the log has the task's spend"
  assert_no_grep "$OR_KEY" "$DATA/t1/openrouter-usage.log" "the key is not logged"
  or_world or-nousage
  printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 22\n' >"$FAKE/curl"
  or_wrap --kind scout --openrouter qwen/qwen3.8-27b -- claude >/dev/null 2>&1
  assert_absent "$DATA/t1/openrouter-usage.log" "an unreadable usage writes nothing"
  pass "the task's OpenRouter cost is logged without the key, and an unreadable usage writes nothing"
}

test_the_policy_log_is_captured_host_side_on_exit() {
  local captures
  new_world pollog
  printf '%s\n' "$SECRET" >"$CONFIG/sbx-github-token"
  wrap --kind scout --allow example.org -- claude >/dev/null 2>&1
  captures=$(policy_captures)
  expect_code 1 "$(printf '%s\n' "$captures" | sed '/^$/d' | wc -l)" "one launch leaves exactly one timestamped capture file: $captures"
  # The captured file must be the whole JSON document sbx prints for this
  # sandbox: exactly one JSON document, every pinned allow, and every entry
  # under this sandbox's name.
  jq -es --arg n "$NAME" '
    length == 1
    and (.[0].sandbox == $n)
    and all((.[0].allowed_hosts + .[0].blocked_hosts)[]; .vm_name == $n)
    and (([.[0].allowed_hosts[].host] |
          (index("github.com:443") != null) and
          (index("api.github.com:443") != null) and
          (index("example.org") != null)))
    and (.[0].allowed_hosts | length) == 3
  ' "$captures" >/dev/null \
    || fail "the captured policy log is the whole JSON document sbx prints for this sandbox: $(cat "$captures" 2>/dev/null)"
  printf '%s\n' "$captures" | grep -Eq '^'"$STATE"'/t1\.sbx-policy-log\.[0-9]{8}T[0-9]{6}Z\.json$' \
    || fail "the capture file is named state/<id>.sbx-policy-log.<UTC-stamp>.json: $captures"
  assert_absent "$DATA/t1/sbx-policy-log.json" "nothing is captured into the mounted task data directory"
  pass "the sandbox's host-side network policy log is captured on exit as the whole JSON document sbx prints for it, at a fresh state/<id>.sbx-policy-log.<UTC-stamp>.json, outside every sandbox mount"
}

test_an_unavailable_policy_log_writes_nothing() {
  local out rc
  new_world polnone
  printf '%s\n' "$SECRET" >"$CONFIG/sbx-github-token"
  : >"$W/policy.down"
  out=$(wrap --kind scout -- claude 2>&1); rc=$?
  expect_code 0 "$rc" "a log sbx cannot print must not stop the run: $out"
  assert_contains "$(log)" "run --name $NAME" "the worker ran normally"
  assert_contains "$(log)" "rm --force $NAME" "the sandbox is removed"
  expect_code 0 "$(policy_captures | wc -l)" "an unavailable log writes no capture file"
  pass "an unavailable policy log writes nothing and never fails the run"
}

test_a_capture_target_that_refuses_writes_never_fails_the_run() {
  local out rc
  new_world polwritefail
  printf '%s\n' "$SECRET" >"$CONFIG/sbx-github-token"
  # The launch writes its per-task directories, then state/ is closed for
  # writing, so the fresh capture file is the write that must fail.
  mkdir -p "$STATE/t1.sbx" "$STATE/t1.sbx-relay" "$STATE/t1.inbox/handled"
  chmod 555 "$STATE"
  out=$(wrap --kind scout -- claude 2>&1); rc=$?
  chmod 755 "$STATE"
  expect_code 0 "$rc" "an unwritable capture target must not stop the run: $out"
  assert_contains "$(log)" "run --name $NAME" "the worker ran normally"
  assert_contains "$(log)" "rm --force $NAME" "the sandbox is removed after the failed capture"
  expect_code 0 "$(policy_captures | wc -l)" "the refused capture left no capture file"
  pass "a capture target that refuses the write never fails the run and still removes the sandbox"
}

test_two_launches_of_the_same_task_leave_two_distinct_parseable_json_files() {
  local out rc names f docs
  new_world polrelaunch
  printf '%s\n' "$SECRET" >"$CONFIG/sbx-github-token"
  out=$(wrap --kind scout --allow example.org -- claude 2>&1); rc=$?
  expect_code 0 "$rc" "the first launch ran: $out"
  # The relaunch creates a new sandbox, whose policy log starts empty.
  : >"$W/policy.log"
  out=$(wrap --kind scout --allow example.org -- claude 2>&1); rc=$?
  expect_code 0 "$rc" "the relaunch ran: $out"
  expect_code 2 "$(policy_captures | wc -l)" "the relaunch of the same task left two capture files: $(policy_captures)"
  names=$(policy_captures | sed 's|.*/||' | sort -u)
  expect_code 2 "$(printf '%s\n' "$names" | wc -l)" "the two capture files have distinct names: $names"
  printf '%s\n' "$names" | grep -Eqx 't1\.sbx-policy-log\.[0-9]{8}T[0-9]{6}Z(\.[0-9]+)?\.json' \
    || fail "capture files carry the launch's UTC stamp: $names"
  docs=0
  while IFS= read -r f; do
    jq -es --arg n "$NAME" '
      length == 1
      and (.[0].sandbox == $n)
      and all((.[0].allowed_hosts + .[0].blocked_hosts)[]; .vm_name == $n)
      and (([.[0].allowed_hosts[].host] |
            (index("github.com:443") != null) and
            (index("api.github.com:443") != null) and
            (index("example.org") != null)))
      and (.[0].allowed_hosts | length) == 3
    ' "$f" >/dev/null && docs=$((docs + 1))
  done < <(policy_captures)
  expect_code 2 "$docs" "each capture file is exactly one complete parseable JSON document of its launch's rules"
  assert_absent "$DATA/t1/sbx-policy-log.json" "nothing is captured into the mounted task data directory"
  pass "two launches of the same task leave two distinct parseable JSON files, each its launch's whole policy log"
}

test_creates_with_minimal_mounts_and_cleans_up
test_environment_is_an_explicit_allowlist
test_the_worker_knob_passthroughs_reach_the_sandbox
test_the_commit_identity_reaches_the_sandbox_environment
test_the_token_enters_only_through_the_sandbox_secret_store
test_a_port_pinned_allow_entry_is_accepted
test_no_token_means_no_secret_and_no_network_rule
test_a_symlinked_token_file_is_ignored
test_nm_ship_gets_the_pipeline_environment_and_network
test_nm_ship_clone_is_prepared_before_the_worker_starts
test_nm_ship_gets_the_host_gh_and_survives_one_that_does_not_run
test_a_fork_ship_swaps_the_secret_and_points_origin_at_the_fork
test_a_fork_swap_never_applies_to_other_work
test_a_fork_ship_without_a_usable_fork_token_keeps_the_home_token_and_says_so
test_an_explicit_token_beats_the_fork_swap
test_nm_ship_gets_the_pinned_host_lint_tools
test_lint_tools_of_the_wrong_version_or_that_do_not_run_are_left_out_loudly
test_nm_version_mismatch_and_pin_refuse
test_nm_init_failure_refuses_and_removes
test_nm_without_a_host_binary_refuses_and_still_removes
test_npm_cache_is_mounted_read_only_with_offline_settings
test_user_claude_agents_are_copied_only_when_the_folder_exists
test_the_worker_runs_the_hosts_claude_version
test_an_unusable_host_claude_leaves_the_images_version_with_one_warning
test_hooks_path_mount_requires_the_homes_own_state
test_links_resolve_the_brief_paths_inside_the_vm
test_refusals_happen_before_any_sandbox_exists
test_a_stopped_daemon_refuses
test_a_failed_create_removes_nothing_foreign_and_reports
test_signals_remove_the_sandbox
test_a_ship_brings_its_commits_back_on_exit
test_verify_flag_mounts_the_spool_and_runs_the_broker
test_verify_flag_off_changes_nothing
test_verify_refusals_happen_before_any_sandbox_exists
test_verify_signal_stops_the_broker_and_forces_down
test_local_llm_gets_its_environment_a_scoped_rule_and_the_lock
test_local_llm_uses_the_dispatch_health_bound_for_its_recheck
test_local_llm_off_changes_nothing
test_local_llm_refuses_before_any_sandbox_exists
test_local_llm_failed_preflight_releases_the_slot
test_local_llm_without_its_spawns_claim_is_refused
test_local_llm_reachable_anthropic_stops_the_launch
test_local_llm_unreachable_from_the_vm_removes_the_sandbox
test_openrouter_gets_its_environment_scoped_rules_and_checks
test_openrouter_off_changes_nothing
test_openrouter_refuses_before_any_sandbox_exists
test_openrouter_reachable_anthropic_stops_the_launch
test_openrouter_unreachable_from_the_vm_removes_the_sandbox
test_openrouter_secret_failure_removes_the_sandbox
test_openrouter_unsubstituted_key_stops_the_launch
test_openrouter_secret_reads_a_key_file_with_spaces
test_openrouter_logs_the_tasks_cost_without_the_key
test_the_policy_log_is_captured_host_side_on_exit
test_an_unavailable_policy_log_writes_nothing
test_a_capture_target_that_refuses_writes_never_fails_the_run
test_two_launches_of_the_same_task_leave_two_distinct_parseable_json_files

echo "# all fm-sbx-run tests passed"
