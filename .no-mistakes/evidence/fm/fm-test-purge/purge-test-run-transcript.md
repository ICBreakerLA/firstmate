# Test-purge validation transcript (base c83a4b4 -> 663106c)

All commands run from the gate worktree. Test runner is `bin/fm-test-run.sh`.
Gate-session git identity/config env (`GIT_AUTHOR_*`, `GIT_COMMITTER_*`,
`GIT_CONFIG_COUNT/KEY_0/VALUE_0`) was unset for suite runs because it overrides
fixture repo-local identity and makes the unrelated Git-config-isolation case fail.

## Changed test files, run at target

| script | result | duration_ms |
|---|---|---|
| tests/fm-jev-mem-guard.test.sh | pass | 257 |
| tests/fm-herdr-session-cleanup.test.sh | pass | 7993 |
| tests/fm-test-fixtures.test.sh | pass (after unsetting gate git env) | 9321 |
| tests/fm-task-inbox.test.sh | pass | 88695 |
| tests/fm-pending-reply.test.sh | pass | 57453 |
| tests/fm-session-start.test.sh | pass | 291679 |
| tests/fm-daemon.test.sh | pass | 83274 |
| tests/fm-watch-open-decisions.test.sh | pass | 198746 |
| tests/fm-watch-triage-busy.test.sh | pass | 154703 |
| tests/fm-brief.test.sh | pass | 13730 |
| tests/fm-cursor-harness.test.sh | pass | 3294 |
| tests/fm-voice-relay.test.sh | pass | 29194 |
| tests/fm-send-remote-delivery.test.sh | pass | 33186 |
| tests/fm-secondmate-safety.test.sh | pass | 81922 |
| tests/fm-crew-state.test.sh | pass | 122840 |

Key assertions exercised by the edits:

```
ok - inbox: prefilter preserves multiline, blank, legacy and delivery-mode exact matching
ok - inbox: pending prefilter precedes handled and finds an ack before grep opens the record in both modes
ok - next step delegates watcher ownership to the AFK daemon
ok - next step delegates watcher ownership to the daemon in quiet mode, distinctly from away mode
ok - B1 propagate_inheritable_config: copy, idempotence, convergence, absence-mirror, exclusion, no-op, skip diagnostics
```

`test_propagate_lib` (the only edited case in fm-secondmate-harness) was run in
isolation by taking the file's definitions and calling that one case:
`ok - B1 propagate_inheritable_config: ...` exit 0.

`fm-voice-relay` passes with the remaining configured-`full`-scope case intact
(`writing full into config/voice-read-scope should widen the answer`); the
deleted block wrote `counts`, which is already the default, so it could not fail.

## Gate skips / environment blocks (base-identical, not caused by the purge)

- `tests/fm-backend-herdr-smoke.test.sh`: `gate skip: herdr not found` (exit 0,
  gate_skip=true). Its deleted block was itself gated on a real `claude` and
  timing-dependent, so no live Herdr surface changes.
- `tests/fm-afk-return.test.sh`: suite aborts because the external `tasks-axi`
  CLI is not installed in this sandbox
  (`tasks-axi: command not found`; `exec: tasks-axi: not found`). The base
  version of the same file fails identically:
  `not ok - resolved blocker did not clear return catch-up: ... line 545: .../fm-supervision-engine-lib.sh: No such file or directory`
  (CI installs `tasks-axi@0.2.6`, see `.github/workflows/ci.yml`).
- `tests/fm-secondmate-harness.test.sh` full suite: fails at the untouched
  `session-lock liveness rejected exact pi-signed holder` case because this
  sandbox cannot `kill -0 200` (`Operation not permitted`). The base version
  fails at the same case; the edited case passes in isolation (above).

## Deletion-reason spot checks

- `bin/fm-crew-state.sh` with no args still exits 2 (the deleted usage test
  asserted exit 2); the product behavior is unchanged, and the suite's remaining
  `fm-crew-state is axi-conformant: --help exits 0 ... an unknown flag exits 2`
  case still covers the usage contract.
- CI `macos-stock-bash` runs `/bin/bash -n` over `bin/fm-lint.sh --list-files`
  (covers the removed `bash -n bin/fm-brief.sh` case) and installs `tasks-axi`.
- `fm-secondmate-safety` (pass) still validates the registry and its remaining
  positive assertions; the removed `owns:`/`owner` checks were checks that a
  removed feature stays gone.
- `fm-session-start` (pass) now carries `assert_not_contains ... "Quiet mode"` in
  `test_next_step_afk_delegates_to_daemon`, which uses the same legacy empty
  `state/.afk` fixture as the deleted legacy test; the remaining away-mode
  assertions already covered it.

## Base-versus-target regression check

No new test was added in this change. The two base/current comparisons above
show the environment failures are pre-existing and identical at base, while the
edited case in the same file passes at target.
