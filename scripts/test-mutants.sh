#!/usr/bin/env bash
# Checks scripts/mutants.sh and scripts/mutants-comment.sh with a fake cargo
# and a fake gh, so no build or network is involved.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL $*" >&2; exit 1; }
expect_code() {
    local expected=$1 status=0
    shift
    "$@" >"$work/output" 2>&1 || status=$?
    [[ $status == "$expected" ]] || { cat "$work/output" >&2; fail "exit $status, wanted $expected: $*"; }
}

# A repository shaped like this one, with a fake cargo that records its arguments.
repo="$work/repo"
mkdir -p "$repo/scripts" "$repo/crates/oracle/src/nested" "$repo/crates/oracle/tests" "$repo/crates/common/src" "$work/bin"
cp scripts/mutants.sh "$repo/scripts/"
printf '[toolchain]\nchannel = "1.0.0"\n' >"$repo/rust-toolchain.toml"
printf 'fn a() {}\n' >"$repo/crates/oracle/src/a.rs"
printf 'fn n() {}\n' >"$repo/crates/oracle/src/nested/n.rs"
printf 'fn c() {}\n' >"$repo/crates/common/src/c.rs"
printf 'fn t() {}\n' >"$repo/crates/oracle/tests/t.rs"
printf 'notes\n' >"$repo/crates/oracle/src/notes.md"
cat >"$work/bin/cargo" <<'CARGO'
#!/bin/bash
if [[ $1 == mutants && $2 == --version ]]; then echo "cargo-mutants ${FAKE_VERSION:-27.1.0}"; exit 0; fi
if [[ $1 == nextest && $2 == --version ]]; then exit "${FAKE_NEXTEST:-0}"; fi
printf '%s\n' "$*" >>"$CARGO_CALLS"
env | grep '_RUNNER=' >"$CARGO_CALLS.$1.runner"
echo "${NEXTEST_PROFILE:-}" >"$CARGO_CALLS.$1.profile"
[[ $1 == nextest ]] && exit "${FAKE_BASELINE:-0}"
[[ $1 == mutants ]] && exit "${FAKE_STATUS:-0}"
exit 0
CARGO
chmod +x "$work/bin/cargo"
git -C "$repo" init -q -b main
git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m "test: base"
git -C "$repo" checkout -q -b change
mutants() {
    : >"$work/calls"
    (cd "$repo" && env -u CI PATH="$work/bin:$PATH" CARGO_CALLS="$work/calls" "$@")
}

# Nothing changed in crates/*/src: nothing to mutate.
printf 'fn t() { 1; }\n' >"$repo/crates/oracle/tests/t.rs"
printf 'more notes\n' >>"$repo/crates/oracle/src/notes.md"
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -am "test: other"
expect_code 0 mutants scripts/mutants.sh diff main
grep -q 'No source changes to mutate' "$work/output" || fail 'no message for an empty diff'
[[ ! -s $work/calls ]] || fail 'cargo ran with nothing to mutate'

# Only changed Rust files under crates/*/src go to cargo-mutants, nested ones
# and other crates included.
printf 'fn a() { 1; }\n' >"$repo/crates/oracle/src/a.rs"
printf 'fn n() { 2; }\n' >"$repo/crates/oracle/src/nested/n.rs"
printf 'fn c() { 3; }\n' >"$repo/crates/common/src/c.rs"
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -am "test: core"
expect_code 0 mutants scripts/mutants.sh diff main
grep -Fq 'mutants --workspace --test-workspace true' "$work/calls" || fail 'dependent tests not included'
grep -Fq -- '--in-diff build/mutants/changes.diff' "$work/calls" || fail 'no --in-diff'
# The unchanged code runs first, with the tests, settings and limits of each mutant.
[[ $(head -1 "$work/calls") == 'nextest run --cargo-profile mutants --workspace --locked' ]] || fail 'the unchanged code is not tested first'
for file in runner profile; do
    cmp -s "$work/calls.nextest.$file" "$work/calls.mutants.$file" || fail "the unchanged code has another $file"
done
grep -Fq -- '--in-place' "$work/calls" && fail 'in-place outside CI'
grep -Fqx "[profile.$(<"$work/calls.mutants.profile")]" .config/nextest.toml || fail 'the nextest profile does not exist'
grep -Fqx '[profile.mutants]' Cargo.toml || fail 'the build profile does not exist'
diff="$repo/build/mutants/changes.diff"
grep -q 'a/crates/oracle/src/a.rs' "$diff" || fail 'a.rs missing from the diff'
grep -q 'a/crates/oracle/src/nested/n.rs' "$diff" || fail 'nested file missing from the diff'
grep -q 'a/crates/common/src/c.rs' "$diff" || fail 'other crate missing from the diff'
grep -q 'tests/t.rs' "$diff" && fail 'a test file in the diff'
grep -q 'notes.md' "$diff" && fail 'markdown in the diff'

# CI mutates in place; the output directory can move.
expect_code 0 mutants env CI=true MUTANTS_OUTPUT=build/other scripts/mutants.sh diff main
grep -Fq -- '--in-place' "$work/calls" || fail 'no --in-place in CI'
grep -Fq -- '--output build/other' "$work/calls" || fail 'output directory ignored'

# A part of everything.
expect_code 0 mutants scripts/mutants.sh shard 3/64
grep -Fq -- '--shard 3/64 --sharding round-robin' "$work/calls" || fail 'shard arguments wrong'

# cargo-mutants' exit status (2 missed, 3 timeout) passes through; the workflow decides.
expect_code 2 mutants env FAKE_STATUS=2 scripts/mutants.sh shard 0/64
expect_code 3 mutants env FAKE_STATUS=3 scripts/mutants.sh shard 0/64
# Tests that fail without a change would catch every mutant.
expect_code 100 mutants env FAKE_BASELINE=100 scripts/mutants.sh shard 0/64
grep -q '^mutants' "$work/calls" && fail 'mutated code whose tests fail'

# Bad arguments; missing tools and a wrong cargo-mutants version are installed first.
expect_code 2 mutants scripts/mutants.sh
expect_code 1 mutants scripts/mutants.sh shard
expect_code 0 mutants env FAKE_VERSION=26.0.0 scripts/mutants.sh shard 0/64
grep -Fq '+1.0.0 install cargo-mutants --version 27.1.0' "$work/calls" || fail 'old cargo-mutants kept'
grep -Fq 'install cargo-nextest' "$work/calls" && fail 'cargo-nextest installed again'
expect_code 0 mutants env FAKE_NEXTEST=101 scripts/mutants.sh shard 0/64
grep -Fq '+1.0.0 install cargo-nextest --locked --version 0.9.154' "$work/calls" || fail 'cargo-nextest not installed'
grep -Fq 'mutants --workspace' "$work/calls" || fail 'no mutants after the installation'

# Mutation results keep one comment on the pull request, gone once every
# mutant is caught, through a synthetic GitHub API.
cat >"$work/bin/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$*" >>"$GH_CALLS"
[[ $* == *--paginate* ]] && cat "$GH_OLD"
exit 0
GH
chmod +x "$work/bin/gh"
results="$work/mutants"
mkdir -p "$results"
printf 'a.rs:1:1: replace f with g\n' >"$results/missed.txt"
printf 'a.rs:2:1: one\na.rs:3:1: two\n' >"$results/caught.txt"
comment() {
    : >"$work/calls"
    printf '%s' "$1" >"$work/old"
    env PATH="$work/bin:$PATH" GH_CALLS="$work/calls" GH_OLD="$work/old" GITHUB_REPOSITORY=o/r PR=7 RUN=https://run \
        FORK="${2:-false}" GITHUB_STEP_SUMMARY="$work/summary" "$root/scripts/mutants-comment.sh" "$results"
}
comment ''
grep -q '^api repos/o/r/issues/7/comments -f body=<!-- mutants -->' "$work/calls" || fail 'no new comment'
grep -q '2 of 3 changes caught by a test' "$work/calls" || fail 'wrong tally'
grep -q 'a.rs:1:1: replace f with g' "$work/calls" || fail 'lived mutant not listed'
comment 99
grep -q '^api -X PATCH repos/o/r/issues/comments/99 -f body=' "$work/calls" || fail 'comment not edited'
comment '' true
[[ ! -s $work/calls ]] || fail 'a fork commented'
grep -q 'a.rs:1:1: replace f with g' "$work/summary" || fail 'no run summary'
# Long comments fit GitHub's byte limit, end between rows and balance fences.
for i in $(seq 1 3000); do printf 'a.rs:%s:1: replace a long expression with another expression, repeated for a realistic report row\n' "$i"; done >"$results/missed.txt"
comment ''
[[ $(wc -c <"$work/calls") -lt 60000 ]] || fail 'comment exceeds byte limit'
[[ $(( $(grep -c '^```' "$work/calls") % 2 )) == 0 ]] || fail 'comment fence unbalanced'
grep -q 'Full report artifact.*https://run#artifacts' "$work/calls" || fail 'no artifact link'
grep -Eq '^a.rs:[0-9]+:1: replace.*row$' "$work/calls" || fail 'first complete row lost'
rm "$results/missed.txt"
comment 99
grep -q '^api -X DELETE repos/o/r/issues/comments/99$' "$work/calls" || fail 'comment kept after all caught'
# Only a missed mutant and no caught list: zero caught, not a blank.
printf 'a.rs:1:1: replace f with g\n' >"$results/missed.txt"
rm "$results/caught.txt"
comment ''
grep -q '0 of 1 changes caught by a test' "$work/calls" || fail 'no caught list is not zero'
# Nothing to mutate leaves no results at all, which is the same as all caught.
rm -r "$results"
comment 99
grep -q '^api -X DELETE repos/o/r/issues/comments/99$' "$work/calls" || fail 'comment kept with no results'
# A test that allocates forever must abort, not take the runner down with it.
if command -v prlimit >/dev/null; then
    expect_code 0 mutants scripts/mutants.sh shard 0/64
    grep -q 'prlimit --as=2147483648$' "$work/calls.mutants.runner" || fail 'tests run without a memory limit'
fi
# CI installs the versions the script expects.
versions=$(sed -n 's/^version=//p; s/^nextest=//p' scripts/mutants.sh | paste -sd ' ')
read -r mutants_version nextest_version <<<"$versions"
grep -Fq "cargo-mutants@$mutants_version,cargo-nextest@$nextest_version" .github/workflows/mutants.yml || fail 'CI installs other versions'
echo 'PASS mutation helper scripts'
