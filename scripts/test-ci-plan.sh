#!/bin/sh
# Self-test of scripts/ci-plan.sh (the CI `plan` job, #477): which PRs stub
# which `test (<os>)` legs. Runs in `ci.sh lint`.
set -eu
cd "$(dirname "$0")/.."
fail() { echo "test-ci-plan: $*" >&2; exit 1; }
p=scripts/ci-plan.sh
$p --docs-only docs/sessions.md README.md RELEASING.md || fail "docs pages should be docs-only"
! $p --docs-only docs/cli.md || fail "generated reference page is not docs-only"
! $p --docs-only docs/index.md source/app.d || fail "a source change is not docs-only"
! $p --docs-only source/nano/x.md || fail "Markdown under source/ is string-importable"
! $p --docs-only .github/workflows/ci.yml || fail "workflow change is not docs-only"
! $p --docs-only || fail "an empty diff is not docs-only"
out=$(EVENT=push $p 2>/dev/null)
echo "$out" | grep -q '"macos-15":"macos-15"' || fail "push must run macOS for real: $out"
echo "$out" | grep -q false && fail "push must run every leg: $out"
head=$(git rev-parse HEAD)
out=$(EVENT=pull_request MACOS_LABEL=false BASE_SHA=$head HEAD_SHA=$head $p 2>/dev/null)
echo "$out" | grep -q '"macos-15-intel":"ubuntu-24.04"' || fail "unlabelled PR must stub macOS: $out"
echo "$out" | grep -q '"ubuntu-22.04-arm":true' || fail "unlabelled PR still runs ubuntu: $out"
echo "$out" | grep -q ':"macos-' && fail "unlabelled PR schedules a Mac runner: $out"
out=$(EVENT=pull_request MACOS_LABEL=true BASE_SHA=$head HEAD_SHA=$head $p 2>/dev/null)
echo "$out" | grep -q '"macos-15-intel":"macos-15-intel"' || fail "ci:macos PR must run macOS: $out"
# A rename out of source/ into docs/ removes a build input: with rename
# detection the diff would list only the docs/ destination (docs-only).
idx="${TMPDIR:-/tmp}/ci-plan-idx.$$"
trap 'rm -f "$idx"' EXIT
GIT_INDEX_FILE=$idx git read-tree HEAD
GIT_INDEX_FILE=$idx git update-index --add --cacheinfo "100644,$(git rev-parse HEAD:source/app.d),docs/moved-app.md"
GIT_INDEX_FILE=$idx git update-index --force-remove source/app.d
moved=$(echo rename-test | GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com git -c commit.gpgsign=false commit-tree "$(GIT_INDEX_FILE=$idx git write-tree)" -p "$head")
out=$(EVENT=pull_request MACOS_LABEL=false BASE_SHA=$head HEAD_SHA=$moved $p 2>/dev/null)
echo "$out" | grep -q '"ubuntu-22.04-arm":true' || fail "rename out of source/ must not be docs-only: $out"
echo "test-ci-plan: ok"
