#!/usr/bin/env bash
# fm-ci-changes.sh - classify a pull request's changed paths for CI lane skipping.
#
# Usage:
#   git diff --name-only -z --no-renames <base>...<head> | bin/fm-ci-changes.sh --null
#   printf '%s\n' README.md docs/architecture.md | bin/fm-ci-changes.sh
#
# Prints exactly one line, docs_only=true or docs_only=false, ready to append to
# a workflow's $GITHUB_OUTPUT. The CI changes job feeds it the pull request's
# whole changed-path list and lets the lanes that documentation cannot affect
# skip, while every skipped lane still reports a check so the required Full
# suite aggregate keeps its verdict (see .github/workflows/ci.yml).
#
# The classifier is fail-open by construction: docs_only=true requires a
# non-empty list in which EVERY path is tracked documentation prose -
# README.md, CONTRIBUTING.md, or a Markdown page under docs/ that no test
# reads. Any code, test, workflow, tool, skill, asset, or unrecognized path,
# and an empty or unreadable list, prints docs_only=false, which runs every
# lane. Never add a path here unless a test cannot read it: an unlisted path
# must run everything, and a listed path must be provably inert.
#
# Deliberately excluded documentation:
#   - docs/supervision-protocols/* - copied and read by supervision tests
#   - docs/examples/* - read by dispatch and extension tests
#   - docs/fm-test-portable-shards.md and docs/fm-test-isolation-proof.md -
#     rewritten by tests/fm-test-run.test.sh
# The changes job runs bin/fm-doc-audience-check.sh whenever docs_only=true, so
# skipping the shell test lanes never skips the repository-wide documentation
# audience and local-link validation those lanes would have run.
set -eu

NULL=0
case "${1:-}" in
  '') ;;
  --null) NULL=1 ;;
  -h|--help)
    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *)
    printf 'usage: %s [--null]\n' "${0##*/}" >&2
    exit 2
    ;;
esac

# Return 0 only for a path that is tracked documentation prose and cannot reach
# code or tests. Anything unrecognized, absolute, or escaping the repository is
# not documentation.
is_docs_path() {
  local path=$1
  case "$path" in
    ''|/*|../*|*/../*|*/..)
      return 1
      ;;
    README.md|CONTRIBUTING.md)
      return 0
      ;;
  esac
  case "$path" in
    docs/*.md) ;;
    *) return 1 ;;
  esac
  case "$path" in
    docs/supervision-protocols/*|docs/examples/*)
      return 1
      ;;
    docs/fm-test-portable-shards.md|docs/fm-test-isolation-proof.md)
      return 1
      ;;
  esac
  return 0
}

paths=()
if [ "$NULL" -eq 1 ]; then
  while IFS= read -r -d '' path; do
    paths+=("$path")
  done || true
else
  while IFS= read -r path || [ -n "$path" ]; do
    [ -n "$path" ] || continue
    paths+=("$path")
  done
fi

docs_only=true
if [ "${#paths[@]}" -eq 0 ]; then
  docs_only=false
else
  for path in "${paths[@]}"; do
    if ! is_docs_path "$path"; then
      docs_only=false
      break
    fi
  done
fi

printf 'docs_only=%s\n' "$docs_only"
