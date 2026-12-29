#!/usr/bin/env bash
# Behavior tests for bin/fm-ci-changes.sh.
#
# The classifier gates which CI lanes a pull request may skip, so its contract
# is one-sided: only a non-empty list whose every path is provably inert
# documentation may print docs_only=true. A code, test, workflow, tool, skill,
# asset, excluded document, unrecognized, traversing, or empty path must print
# docs_only=false and run every lane.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHANGES="$ROOT/bin/fm-ci-changes.sh"

classify_newline() {  # <path>...
  printf '%s\n' "$@" | "$CHANGES"
}

classify_null() {  # <path>...
  printf '%s\0' "$@" | "$CHANGES" --null
}

test_documentation_only_lists_are_recognized() {
  local out
  out=$(classify_newline README.md) || fail "classifying README.md failed"
  [ "$out" = docs_only=true ] || fail "README.md must be documentation-only, got $out"
  out=$(classify_newline CONTRIBUTING.md) || fail "classifying CONTRIBUTING.md failed"
  [ "$out" = docs_only=true ] || fail "CONTRIBUTING.md must be documentation-only, got $out"
  out=$(classify_newline docs/architecture.md docs/verification/runtime-backends.md) \
    || fail "classifying docs Markdown failed"
  [ "$out" = docs_only=true ] || fail "a list of docs Markdown pages must be documentation-only, got $out"
  out=$(classify_newline docs/new-page.md) || fail "classifying a new docs page failed"
  [ "$out" = docs_only=true ] || fail "a new docs Markdown page must be documentation-only, got $out"
  out=$(classify_null docs/architecture.md README.md) || fail "classifying a NUL list failed"
  [ "$out" = docs_only=true ] || fail "a NUL-separated docs list must be documentation-only, got $out"
  pass "tracked documentation prose is classified documentation-only"
}

test_code_and_test_paths_run_every_lane() {
  local path out
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    out=$(classify_newline "$path") || fail "classifying $path failed"
    [ "$out" = docs_only=false ] || fail "$path must run every lane, got $out"
  done <<'PATHS'
bin/fm-ci-changes.sh
tests/fm-ci-changes.test.sh
.github/workflows/ci.yml
.agents/skills/firstmate-coding-guidelines/SKILL.md
AGENTS.md
CLAUDE.md
.claude/skills
docs/documentation-audiences.json
docs/fm-test-portable-shards.md
docs/fm-test-isolation-proof.md
docs/supervision-protocols/supervision.md
docs/examples/crew-dispatch.json
docs/examples/README.md
docs/scripts.txt
Makefile
src/app.py
PATHS
  pass "code, test, workflow, skill, and unlisted paths run every lane"
}

test_mixed_and_empty_lists_run_every_lane() {
  local out
  out=$(classify_newline docs/architecture.md bin/fm-send.sh) \
    || fail "classifying a mixed list failed"
  [ "$out" = docs_only=false ] || fail "a docs plus code list must run every lane, got $out"
  out=$(classify_null docs/architecture.md tests/fm-ci-changes.test.sh) \
    || fail "classifying a mixed NUL list failed"
  [ "$out" = docs_only=false ] || fail "a docs plus test NUL list must run every lane, got $out"
  out=$(printf '' | "$CHANGES") || fail "classifying an empty list failed"
  [ "$out" = docs_only=false ] || fail "an empty diff must run every lane, got $out"
  out=$(printf '\n\n' | "$CHANGES") || fail "classifying blank lines failed"
  [ "$out" = docs_only=false ] || fail "blank-only input must run every lane, got $out"
  pass "mixed, empty, and blank-only path lists run every lane"
}

test_paths_that_escape_the_repository_run_every_lane() {
  local path out
  while IFS= read -r path; do
    out=$(classify_newline "$path") || fail "classifying $path failed"
    [ "$out" = docs_only=false ] || fail "$path must run every lane, got $out"
  done <<'PATHS'
/abs/docs/page.md
../docs/page.md
docs/../bin/fm-send.sh
docs/../docs/page.md
PATHS
  pass "absolute and traversing paths run every lane"
}

test_null_mode_keeps_awkward_paths_intact() {
  local out
  out=$(classify_null 'docs/a b.md') || fail "classifying a spaced path failed"
  [ "$out" = docs_only=true ] || fail "a spaced docs path must stay documentation-only, got $out"
  out=$(classify_null $'docs/a\nb.md') || fail "classifying a newline path failed"
  [ "$out" = docs_only=true ] || fail "a newline docs path must stay documentation-only in NUL mode, got $out"
  pass "NUL mode classifies paths containing spaces and newlines"
}

fm_test_run \
  test_documentation_only_lists_are_recognized \
  test_code_and_test_paths_run_every_lane \
  test_mixed_and_empty_lists_run_every_lane \
  test_paths_that_escape_the_repository_run_every_lane \
  test_null_mode_keeps_awkward_paths_intact
