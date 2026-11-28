#!/bin/sh
# Red/green tests for the ratchets in scripts/check-safe.sh, run on a scratch
# clone of this repository (scripts/ci.sh lint runs them):
#   - a change that adds a `@trusted` site fails;
#   - one that removes a site passes without touching scripts/;
#   - one that adds a site with a `Ratchet-Override` trailer passes and prints it;
#   - a squash commit `… (#N)` that is PR N's merge commit finds the
#     trailers of PR N's commits;
#   - a committed scripts/*-budget or *-floor file fails;
#   - two branches that both improve one ratchet merge without conflict.
set -eu
cd "$(dirname "$0")/.."
# shellcheck disable=SC2046 # one name per word
unset $(git rev-parse --local-env-vars)
# An explicit template: macOS mktemp ignores TMPDIR without one (#406).
tmp=$(mktemp -d "${TMPDIR:-/tmp}/nano-ratchets.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/repo"
# A fresh repository holding the working tree's files (a clone of a partial
# clone may not be able to fetch its objects).
git ls-files -co --exclude-standard | while read -r f; do [ -e "$f" ] && echo "$f"; done | tar cf - -T - | tar xf - -C "$tmp/repo"
cd "$tmp/repo"
git init -q
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
rm -f scripts/*-budget scripts/*-budget-* scripts/*-floor
git add -A && git commit -q -m base
git branch -q -f base
export NANO_RATCHET_BASE=base NANO_RATCHET_REQUIRE=1
fails=0
ok() { printf 'ok   %s\n' "$1"; }
no() { printf 'FAIL %s\n' "$1"; cat out; fails=$((fails + 1)); }
check() { ./scripts/check-safe.sh > out 2>&1; }

# A file in source/ with one commented @trusted function.
add_trusted() {
    cat > source/nano/ratchet_fixture_test.d <<'D'
module nano.ratchet_fixture;
@safe:
// Memory safe: does nothing.
void ratchetFixture() @trusted {}
D
    git add source/nano/ratchet_fixture_test.d
}

was=$(./scripts/ratchets.sh . | awk '$1 == "trusted-budget" { print $3 }')
git checkout -q -b add base
add_trusted
git commit -q -m 'add a @trusted site'
if check; then no "adding a @trusted site fails"; elif grep -q "Error: trusted-budget: $((was + 1)) " out; then ok "adding a @trusted site fails"; else no "adding a @trusted site fails (message)"; fi

git commit -q --allow-empty -m 'justify it' -m 'Ratchet-Override: trusted-budget the fixture needs it'
if check && grep -q 'Ratchet-Override: the fixture needs it' out; then ok "a Ratchet-Override trailer allows it and is printed"; else no "a Ratchet-Override trailer allows it and is printed"; fi

# A squash merge drops the PR's trailers: the override is found in the
# commits of the PR named by the squash subject `(#N)`.
git checkout -q -b squash base
add_trusted
git commit -q -m 'add a @trusted site (#7)' -m 'Signed-off-by: test <test@example.com>'
sha=$(git rev-parse HEAD)
mkdir -p "$tmp/prs/7" "$tmp/prs/8" "$tmp/prs/10"
printf 'add a @trusted site\n\nratchet-override: trusted-budget the PR needs it\n' > "$tmp/prs/7/msg1"
printf '%s\n' "$sha" > "$tmp/prs/7/merge_commit_sha"
printf 'unrelated\n\nRatchet-Override: trusted-budget wrong PR\n' > "$tmp/prs/8/msg1"
printf '%s\n' "$sha" > "$tmp/prs/8/merge_commit_sha"
printf 'docs\n\nUse a footer such as\nRatchet-Override: trusted-budget body text\nin the body.\n\nSigned-off-by: test <test@example.com>\n' > "$tmp/prs/10/msg1"
if NANO_RATCHET_PR_MESSAGES_DIR="$tmp/prs" check && grep -q 'Ratchet-Override: the PR needs it' out; then ok "a squash merge finds the override (any key case) in its PR's commits"; else no "a squash merge finds the override (any key case) in its PR's commits"; fi
printf '0000000000000000000000000000000000000000\n' > "$tmp/prs/7/merge_commit_sha"
if NANO_RATCHET_PR_MESSAGES_DIR="$tmp/prs" check; then no "a PR whose merge commit is another commit gives no override"; else ok "a PR whose merge commit is another commit gives no override"; fi
git commit -q --amend -m 'add a @trusted site (#8x)'
if NANO_RATCHET_PR_MESSAGES_DIR="$tmp/prs" check; then no "a squash without a PR override still fails"; else ok "a squash without a PR override still fails"; fi
git commit -q --amend -m 'add a @trusted site (#9)'
if NANO_RATCHET_PR_MESSAGES_DIR="$tmp/prs" check; then no "an unknown PR gives no override"; else ok "an unknown PR gives no override"; fi
git commit -q --amend -m 'add a @trusted site (#10)'
git rev-parse HEAD > "$tmp/prs/10/merge_commit_sha"
if NANO_RATCHET_PR_MESSAGES_DIR="$tmp/prs" check; then no "an override in body text, not a trailer, is ignored"; else ok "an override in body text, not a trailer, is ignored"; fi

# Remove one @trusted outside safeio.d: drop the attribute from its line.
remove_trusted() {
    f=$(grep -rlE '(^|[^/`[:alnum:]])@trusted\b' source --include='*.d' | grep -v safeio.d | head -n 1)
    line=$(grep -nE '(^|[^/`[:alnum:]])@trusted\b' "$f" | grep -vE ':[[:space:]]*//' | head -n 1 | cut -d: -f1)
    sed "${line}s/ *@trusted//" "$f" > "$f.new" && mv "$f.new" "$f"
    git add "$f"
}
git checkout -q -b remove base
remove_trusted
git commit -q -m 'remove a @trusted site'
if check && git diff --quiet base -- scripts; then ok "removing a site passes without editing scripts/"; else no "removing a site passes without editing scripts/"; fi

git checkout -q -b reintroduce base
echo 16 > scripts/trusted-budget
git add scripts/trusted-budget && git commit -q -m 'bring back a count file'
if check; then no "a committed count file fails"; elif grep -q 'scripts/trusted-budget: ratchets' out; then ok "a committed count file fails"; else no "a committed count file fails (message)"; fi

# Two parallel PRs that improve the same ratchet (pure-throw-budget and
# trusted-budget differently) both merge cleanly into base, one after the other.
git checkout -q -b pr1 base
remove_trusted
git commit -q -m 'pr1 improves trusted-budget'
git checkout -q -b pr2 base
f=$(grep -rlE '(^|[^/`[:alnum:]])@trusted\b' source --include='*.d' | grep -v safeio.d | tail -n 1)
line=$(grep -nE '(^|[^/`[:alnum:]])@trusted\b' "$f" | grep -vE ':[[:space:]]*//' | tail -n 1 | cut -d: -f1)
sed "${line}s/ *@trusted//" "$f" > "$f.new" && mv "$f.new" "$f"
git add "$f" && git commit -q -m 'pr2 improves trusted-budget'
git checkout -q -b main2 base
if git merge -q --no-edit pr1 && git merge -q --no-edit pr2 && check; then ok "two PRs improving one ratchet both merge cleanly"; else no "two PRs improving one ratchet both merge cleanly"; fi

# A corrupt (truncated) cached base measurement fails instead of skipping.
git checkout -q add
check || true
for c in "$(git rev-parse --git-common-dir)"/nano-ratchets/*; do head -n 2 "$c" > "$c.t" && mv "$c.t" "$c"; done
if check; then no "a truncated cached measurement fails"; elif grep -q 'corrupt ratchet cache' out; then ok "a truncated cached measurement fails"; else no "a truncated cached measurement fails (message)"; fi
rm -rf "$(git rev-parse --git-common-dir)"/nano-ratchets

# A cached measurement with the right row count but a duplicated name fails.
check || true
for c in "$(git rev-parse --git-common-dir)"/nano-ratchets/*; do
    { sed -n 1p "$c"; sed 1d "$c" | sed '$d'; sed -n 1p "$c"; } > "$c.t" && mv "$c.t" "$c"
done
if check; then no "a cached measurement with a duplicate row fails"; elif grep -q 'corrupt ratchet cache' out; then ok "a cached measurement with a duplicate row fails"; else no "a cached measurement with a duplicate row fails (message)"; fi
rm -rf "$(git rev-parse --git-common-dir)"/nano-ratchets

# A missing helper script fails the measurement instead of counting 0.
for h in cast class-null; do
    mv "scripts/$h.awk" "scripts/$h.awk.off"
    if ./scripts/ratchets.sh . >/dev/null 2>&1; then no "a missing $h.awk fails"; else ok "a missing $h.awk fails"; fi
    mv "scripts/$h.awk.off" "scripts/$h.awk"
done

[ "$fails" = 0 ] || { echo "$fails ratchet test(s) failed" >&2; exit 1; }
