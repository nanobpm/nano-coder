#!/bin/sh
# Plans the CI test matrix (.github/workflows/ci.yml, job `plan`, #477).
# Prints two GitHub step outputs as JSON objects keyed by os:
#   runners=  the runner each `test (<os>)` job runs on
#   real=     true when the leg runs its tests, false for an ubuntu stub
# Inputs (env): EVENT (github.event_name), MACOS_LABEL (true when the PR has
# the ci:macos label), BASE_SHA/HEAD_SHA (the PR's base and head commits).
# On a push every leg is real. On a PR the macOS legs are stubs unless
# labelled or the diff touches native process code (is_native below, #573),
# and a docs-only diff stubs every leg.
# `scripts/ci-plan.sh --docs-only <file>...` only classifies the given paths
# (exit 0 when docs-only); scripts/ci.sh lint uses it as a self-test.
set -eu

# A path that cannot affect the build or the tests: docs/ and Markdown
# outside the trees the build or tests read, except the reference pages
# that ci.sh test regenerates and compares (scripts/gen-reference.sh).
is_doc() {
    case "$1" in
        docs/cli.md|docs/commands.md|docs/tools.md|docs/configuration.md) return 1 ;;
        source/*|testdata/*|eval/*|parity/*|tla/*|npm/*|dev/*) return 1 ;;
        docs/*|*.md) return 0 ;;
        *) return 1 ;;
    esac
}

# Native process code whose platform branches (proc_pidinfo on macOS, /proc
# on Linux: zombie detection, process start times, reaping) only the real
# macOS legs test (#573). A PR touching one runs them without the label.
is_native() {
    case "$1" in
        source/nano/safeio.d|source/nano/bgproc.d|source/nano/bgproc_test.d|source/nano/procreap.d) return 0 ;;
        *) return 1 ;;
    esac
}

touches_native() {
    for f in "$@"; do is_native "$f" && return 0; done
    return 1
}

docs_only() {
    [ $# -gt 0 ] || return 1
    for f in "$@"; do is_doc "$f" || return 1; done
}

if [ "${1:-}" = "--docs-only" ]; then
    shift
    docs_only "$@"
    exit
fi
if [ "${1:-}" = "--native" ]; then
    shift
    touches_native "$@"
    exit
fi

cd "$(dirname "$0")/.."
# The os list of the test matrix, parsed as scripts/check-platforms.sh does.
oses=$(sed -n 's/^ *os: *\[\(.*\)\] *$/\1/p' .github/workflows/ci.yml | tr ',' ' ')
[ -n "$oses" ] || { echo "ci-plan: no os list found in ci.yml test matrix" >&2; exit 1; }
docs=false
native=false
if [ "${EVENT:-push}" = pull_request ]; then
    base=$(git merge-base "$BASE_SHA" "$HEAD_SHA")
    files=$(git diff --no-renames --name-only "$base" "$HEAD_SHA")
    # shellcheck disable=SC2086 # one path per line, no spaces in repo paths
    if docs_only $files; then docs=true; fi
    # shellcheck disable=SC2086
    if touches_native $files; then native=true; fi
fi

runners="{"; real="{"; sep=""
for os in $oses; do
    r=true
    if [ "${EVENT:-push}" = pull_request ]; then
        if [ "$docs" = true ]; then r=false
        else case "$os" in macos-*) [ "${MACOS_LABEL:-false}" = true ] || [ "$native" = true ] || r=false ;; esac
        fi
    fi
    if [ "$r" = true ]; then runner=$os; else runner=ubuntu-24.04; fi
    runners="$runners$sep\"$os\":\"$runner\""
    real="$real$sep\"$os\":$r"
    sep=","
done
echo "runners=$runners}"
echo "real=$real}"
echo "plan: docs-only=$docs ci:macos=${MACOS_LABEL:-false} native=$native" >&2
