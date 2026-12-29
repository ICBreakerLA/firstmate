# CI dispatch-order reorder: validation evidence
- Base: `c83a4b42fda1cb4b71c5552412359821d6a86e34`
- Target: `56849de6015b3df00bf816b70084ff1bf2f1f0b8`
- File: `.github/workflows/ci.yml` (only file changed; +135/-128)

## Job definition order (the contract this change moves)
| # | base order | target order |
|---|---|---|
| 0 | lint | tests-portable-serial |
| 1 | test-coverage | tests-portable-parallel-1 |
| 2 | tests-portable-parallel-1 | tests-portable-parallel-2 |
| 3 | tests-portable-parallel-2 | tests-herdr |
| 4 | tests-portable-serial | tests-hc |
| 5 | tests-herdr | lint |
| 6 | tests-hc | test-coverage |
| 7 | tests-timing-aggregate | tests-timing-aggregate |
| 8 | macos-stock-bash | macos-stock-bash |
| 9 | invariants | invariants |
| 10 | full-suite | full-suite |

Both files define the same 11 job ids exactly once (no duplicate or lost definition). A structural comparison of each job's body (YAML block after its id line, trailing comments excluded) found **zero semantic differences**: the move changes only definition order and the explanatory comments. The pre-`jobs:` non-comment content (triggers, concurrency, permissions) is byte-identical.

## Deterministic checks (real local consumers of the workflow)
```
$ bin/fm-test-run.sh --check-coverage
FM_TEST_COVERAGE ok total=385 parallel=27 parallel_max_ms=1686419 parallel_imbalance_ms=504 parallel_unhinted=0 serial=342 serial_shards=19 serial_unhinted=6 serial_max_ms=993232 serial_budget_ms=900000 herdr=16

$ bin/fm-test-run.sh --list-lanes | grep -c "^portable-serial-[0-9]*of[0-9]*$"
19

$ bash tests/fm-lint-workflows.test.sh
ok - fm-lint-workflows.sh pins an explicit actionlint version (1.7.12)
ok - current .github/workflows YAML files parse
ok - column-0 heredoc workflow fails validation with a clear error
ok - valid fixture workflow passes
ok - empty workflows directory fails closed
ok - explicit malformed workflow path fails validation
ok - non-mapping workflow YAML root fails
ok - missing actionlint fails closed
ok - fm-lint-workflows.sh refuses to lint under a non-pinned actionlint version
ok - actionlint installer retries a transient download failure
ok - actionlint installer selects the official archive, URL, and checksum per OS/arch
ok - actionlint installer rejects a wrong checksum
ok - actionlint installer falls back to shasum -a 256 when sha256sum is absent
ok - actionlint installer prefers sha256sum when both hashers are present
ok - actionlint installer rejects an unsupported OS or architecture
ok - fm-lint.sh default path catches a self-broken ci.yml
```

`tests/fm-lint-workflows.test.sh` drives `bin/fm-lint-workflows.sh` (pinned actionlint 1.7.12), the same workflow lint gate CI and the pre-push gate use: all 16 checks pass, including "current .github/workflows YAML files parse" and "fm-lint.sh default path catches a self-broken ci.yml".

`bin/fm-test-run.sh --check-coverage` is the executable owner of the serial lane inventory: it reports `serial_shards=19`, matching the `tests-portable-serial` matrix `shard: [1..19]` and the 8-partition `lint` matrix. `--list-lanes` enumerates 19 `portable-serial-<n>of19` lanes, so the CI matrix still partitions the runner's serial lane exactly once.

## Live GitHub baseline: what the old order actually did (read-only, existing run)

From `gh api repos/ICBreakerLA/firstmate/actions/runs/52008091567` (completed success, 31.4 min wall, head `d45aa6fe`, i.e. the base ordering), job start delay after run start and job duration:

| job | start delay | duration |
|---|---|---|
| Repo invariants | +0.0 min | 0.1 min |
| Lint 8 | +0.0 min | 6.2 min |
| Behavior portable parallel 2 | +0.0 min | 14.3 min |
| Behavior portable serial 3 | +0.0 min | 15.6 min |
| Behavior timing aggregate | +0.0 min | 0.2 min |
| Test coverage guard | +0.0 min | 0.2 min |
| Behavior tests (herdr-core) | +0.0 min | 0.9 min |
| Lint 3 | +0.0 min | 7.4 min |
| Lint 2 | +0.0 min | 8.2 min |
| Behavior portable parallel 1 | +0.0 min | 8.4 min |
| Behavior tests (Herdr) | +0.0 min | 8.8 min |
| Lint 4 | +0.0 min | 9.2 min |
| Lint 1 | +0.0 min | 9.8 min |
| Lint 7 | +0.0 min | 10.4 min |
| Lint 5 | +0.0 min | 11.3 min |
| Behavior portable serial 14 | +0.0 min | 14.9 min |
| Behavior portable serial 7 | +0.0 min | 15.7 min |
| Behavior portable serial 5 | +0.0 min | 17.3 min |
| Behavior portable serial 1 | +0.0 min | 25.5 min |
| Full suite | +0.1 min | 0.1 min |
| Lint 6 | +0.1 min | 9.2 min |
| Behavior portable serial 2 | +0.1 min | 17.9 min |
| Behavior portable serial 4 | +0.2 min | 14.8 min |
| Behavior portable serial 10 | +0.9 min | 18.8 min |
| Behavior portable serial 19 | +5.0 min | 18.2 min |
| Behavior portable serial 9 | +6.2 min | 19.1 min |
| Behavior portable serial 11 | +7.5 min | 15.0 min |
| Behavior portable serial 8 | +8.2 min | 15.3 min |
| Behavior portable serial 15 | +8.8 min | 14.3 min |
| Behavior portable serial 6 | +9.2 min | 13.4 min |
| Behavior portable serial 16 | +9.3 min | 14.9 min |
| Behavior portable serial 18 | +9.9 min | 12.3 min |
| Behavior portable serial 17 | +10.5 min | 15.2 min |
| Behavior portable serial 13 | +11.3 min | 13.5 min |
| Behavior portable serial 12 | +13.5 min | 17.7 min |
| Stock macOS Bash snapshot compatibility | +14.6 min | 5.2 min |

This run shows the problem the reorder targets: the eight `Lint` partitions (defined first) took the early slots (all started within 0.1 min), while 11 of 19 `Behavior portable serial` shards did not start until +0.9 to +13.5 min. The last-starting shard (`Behavior portable serial 12`, +13.5 min, 17.7 min long) set the 31.4 min wall time, and the post-lane gates (`Behavior timing aggregate`, `Full suite`) ran at +31.2 min. Read-only API inspection; no GitHub Actions run was started.

## Definition-order queue model under the 20-slot free-plan cap

Target order, matrix-expanded (19 serial shards, 8 lint partitions, the rest single): the first 20 runner slots go to `tests-portable-serial` shards 1-19 plus `tests-portable-parallel-1`; `tests-portable-parallel-2`, `tests-herdr`, `tests-hc` and then `Lint` 1-8 follow as shards finish. Under the base order the first 20 slots went to `Lint` 1-8, `test-coverage`, both portable-parallel lanes and only ~7 serial shards, which is the starvation seen in the run above.

## Limitation

The live product surface is GitHub Actions' hosted-runner dispatch, which cannot be driven from this worktree without starting an extra workflow run; the owner's intent explicitly forbids extra or repeated GitHub Actions runs beyond the run each PR gets anyway. The actual dispatch order and wall-time reduction therefore have to be read from this PR's own CI run. The Ruby-based `tests/fm-ci-workflow.test.sh` contract test could not run here because `ruby` is not installed in this sandbox; its relevant assertions (job set, matrices, conditions, timeouts) are covered by the structural comparison above, which shows the job bodies are unchanged, and by actionlint's expression/context validation.
