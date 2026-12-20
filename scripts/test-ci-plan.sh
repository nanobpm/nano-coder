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
# PR diffs as real commits on top of HEAD, built in a private index so the
# work tree and branch are untouched. mkcommit <blob-src>:<dest>... [-<rm>...]
idx="${TMPDIR:-/tmp}/ci-plan-idx.$$"
trap 'rm -f "$idx"' EXIT
mkcommit() {
    GIT_INDEX_FILE=$idx git read-tree HEAD
    for a in "$@"; do
        case "$a" in
            -*) GIT_INDEX_FILE=$idx git update-index --force-remove "${a#-}" ;;
            *) GIT_INDEX_FILE=$idx git update-index --add --cacheinfo "100644,$(git rev-parse "HEAD:${a%%:*}"),${a#*:}" ;;
        esac
    done
    echo "$1" | GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com git -c commit.gpgsign=false commit-tree "$(GIT_INDEX_FILE=$idx git write-tree)" -p "$head"
}
plan_pr() { EVENT=pull_request MACOS_LABEL=$2 BASE_SHA=$head HEAD_SHA=$1 $p 2>/dev/null; }
oses=$(sed -n 's/^ *os: *\[\(.*\)\] *$/\1/p' .github/workflows/ci.yml | tr ',' ' ')
[ "$(echo "$oses" | wc -w)" -eq 5 ] || fail "expected five test legs: $oses"
# A docs-only PR stubs all five `test (<os>)` checks: every leg is a stub on
# ubuntu-24.04 (so no test leg is scheduled), even with ci:macos.
docs=$(mkcommit README.md:docs/plan-test.md README.md:NOTES.md)
for label in false true; do
    out=$(plan_pr "$docs" $label)
    for os in $oses; do
        echo "$out" | grep -q "\"$os\":\"ubuntu-24.04\"" || fail "docs-only PR must stub $os on ubuntu (ci:macos=$label): $out"
        echo "$out" | grep -q "\"$os\":false" || fail "docs-only PR must not run $os (ci:macos=$label): $out"
    done
    echo "$out" | grep -q ':true' && fail "docs-only PR schedules a test leg (ci:macos=$label): $out"
done
# A mixed diff (docs plus a source file) runs the real legs: every ubuntu leg
# always, and the macOS legs too with ci:macos.
mixed=$(mkcommit README.md:docs/plan-test.md README.md:source/plan-test.d)
out=$(plan_pr "$mixed" false)
for os in $oses; do
    case "$os" in
        macos-*) echo "$out" | grep -q "\"$os\":false" || fail "mixed unlabelled PR stubs $os: $out" ;;
        *) echo "$out" | grep -q "\"$os\":\"$os\"" && echo "$out" | grep -q "\"$os\":true" || fail "mixed PR must run $os: $out" ;;
    esac
done
out=$(plan_pr "$mixed" true)
for os in $oses; do
    echo "$out" | grep -q "\"$os\":\"$os\"" && echo "$out" | grep -q "\"$os\":true" || fail "mixed ci:macos PR must run $os: $out"
done
# A rename out of source/ into docs/ removes a build input: with rename
# detection the diff would list only the docs/ destination (docs-only).
moved=$(mkcommit source/app.d:docs/moved-app.md -source/app.d)
out=$(plan_pr "$moved" false)
echo "$out" | grep -q '"ubuntu-22.04-arm":true' || fail "rename out of source/ must not be docs-only: $out"
# A PR touching native process code runs the macOS legs without the label (#573).
$p --native source/nano/safeio.d || fail "safeio.d is native process code"
$p --native docs/x.md source/nano/bgproc.d || fail "bgproc.d is native process code"
! $p --native source/app.d docs/x.md || fail "app.d is not native process code"
native=$(mkcommit README.md:source/nano/procreap.d)
out=$(plan_pr "$native" false)
for os in $oses; do
    echo "$out" | grep -q "\"$os\":\"$os\"" && echo "$out" | grep -q "\"$os\":true" || fail "native-code PR must run $os: $out"
done
echo "test-ci-plan: ok"
