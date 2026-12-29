# Test-purge validation, round 2 (target 663106c, base c83a4b4)

All commands run from the gate worktree. Changed test files were executed under
`bash` and their full logs are the sibling `*.log` files in this directory.

## Changed suites run at target

| script | result | note |
|---|---|---|
| tests/fm-jev-mem-guard.test.sh | pass | shellcheck step removed; python compile guard still runs |
| tests/fm-cursor-harness.test.sh | pass | |
| tests/fm-brief.test.sh | pass | removed duplicate `bash -n` static gate |
| tests/fm-test-fixtures.test.sh | pass (gate git env unset) | removed framework/stub self-tests |
| tests/fm-herdr-session-cleanup.test.sh | pass | duplicate fixture line removed |
| tests/fm-task-inbox.test.sh | pass | prefilter fixture 1000 -> 20 records, case passes |
| tests/fm-pending-reply.test.sh | pass | settled-store fixture 300 -> 20 copies (42 checksums), case passes |
| tests/fm-watch-open-decisions.test.sh | pass | poll bound 120 -> 50 ticks, both cadence cases pass |
| tests/fm-watch-triage-busy.test.sh | pass | 5 -> 2 silent re-arms, one-wake assertion still holds |
| tests/fm-daemon.test.sh | pass | unused sleep removed |
| tests/fm-crew-state.test.sh | pass | no-arg usage case removed |
| tests/fm-secondmate-safety.test.sh | pass | removed owns:/owner removed-feature checks |
| tests/fm-send-remote-delivery.test.sh | pass | removed exit-3 remap gone check |
| tests/fm-voice-relay.test.sh | pass | removed default-scope duplicate; widening case still passes |
| tests/fm-session-start.test.sh | pass | legacy .afk case removed; edited AFK-daemon case passes |
| tests/fm-remote-secondmate-lifecycle-e2e.test.sh | edited region pass | `ok - marked send and routed reply complete ...`; full file is ~993s and was cut at 420s in this sandbox, but the edited ambiguous-send block completed and passed |

## Edited case in isolation

`tests/fm-secondmate-harness.test.sh` full suite stops at the untouched case
`session-lock liveness rejected exact pi-signed holder` — this sandbox cannot
read another pid's identity (/proc/pid owned by another uid), so the verdict is
`unreadable`. The edited case was run alone (file definitions up to the call
list + `test_propagate_lib`) and passed:

```
ok - B1 propagate_inheritable_config: copy, idempotence, convergence, absence-mirror, exclusion, no-op, skip diagnostics
```

The `sleep 1` -> `touch -t 202001010000` change still proves idempotence: any
churn would move the 2020 mtime, so the assertion is strictly stronger.

## Environment blocks (base-identical, not caused by the purge)

- `tests/fm-afk-return.test.sh`: aborts on the missing external `tasks-axi`
  CLI. The base version of the file fails with the identical message:
  `not ok - resolved blocker did not clear return catch-up: ... fm-afk-return.sh: line 545: .../fm-supervision-engine-lib.sh: No such file or directory`
  (CI installs `tasks-axi@0.2.6`). The deleted assertions are in a later case
  that never runs here.
- `tests/fm-backend-herdr-smoke.test.sh`: `skip: herdr not found`. The deleted
  block was itself gated on `FM_HERDR_SMOKE_REAL_CLAUDE=1` plus a real `claude`.

## Deleted-case behavior spot checks (product unchanged)

- `bin/fm-crew-state.sh` with no args: exit 2 (the removed case asserted exactly
  this; the remaining axi-conformance case still covers `--help`/unknown flag).
- `bin/fm-home-seed.sh owner alpha` under a fresh home: exit 1 (the removed
  feature is still gone); `validate` on the same home: exit 0.
