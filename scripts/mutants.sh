#!/usr/bin/env bash
# Mutation testing: cargo-mutants changes the code in small ways, such as
# flipping a comparison or emptying a function, and runs the crate's tests
# and their dependents for each change. A change no test notices is a missed mutant: code whose
# behavior nothing checks.
# Usage: scripts/mutants.sh diff BASE   mutants in the lines of crates/*/src changed since BASE
#        scripts/mutants.sh shard K/N   the Kth of N equal parts of every mutant
# Exits 2 when a mutant was missed and 3 when one timed out (cargo-mutants).
# Results land in build/mutants/mutants.out, or MUTANTS_OUTPUT.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
usage='Usage: scripts/mutants.sh diff BASE | shard K/N'
version=27.1.0
nextest=0.9.154
toolchain=$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)
if [[ $(cargo mutants --version 2>/dev/null) != "cargo-mutants $version" ]]; then
    # Unlocked, so it builds with crossbeam-epoch 0.9.20 or later: its lock
    # file pins 0.9.18 (RUSTSEC-2026-0204). CI installs a prebuilt binary.
    cargo "+$toolchain" install cargo-mutants --version "$version"
fi
if ! cargo nextest --version >/dev/null 2>&1; then
    cargo "+$toolchain" install cargo-nextest --locked --version "$nextest"
fi
output=${MUTANTS_OUTPUT:-build/mutants}
mkdir -p "$output"
# .config/nextest.toml
export NEXTEST_PROFILE=mutants
args=(--workspace --test-workspace true --no-shuffle --output "$output"
    --timeout "${MUTANTS_TIMEOUT:-300}"
    # Done below, for all packages.
    --baseline skip)
# A CI checkout is disposable: mutate it in place, so the restored build
# cache serves every mutant. Elsewhere cargo-mutants works on a copy.
if [[ -n ${CI:-} ]]; then args+=(--in-place); fi
case "${1:-}" in
    diff)
        base=${2:?$usage}
        diff="$output/changes.diff"
        git diff "$(git merge-base "$base" HEAD)" HEAD -- 'crates/*/src/*.rs' > "$diff"
        if [[ ! -s $diff ]]; then
            echo 'No source changes to mutate.'
            exit 0
        fi
        args+=(--in-diff "$diff")
        ;;
    shard)
        args+=(--shard "${2:?$usage}" --sharding round-robin)
        ;;
    *)
        echo "$usage" >&2
        exit 2
        ;;
esac
# A mutant can allocate forever. Without a limit it fills the runner's memory and
# GitHub shuts the runner down, which loses every mutant in the part. With one, the
# test aborts and the mutant counts as caught. Only test programs get the limit,
# not rustc. Each test is a program of its own, and one runs on each core: 8 GiB
# together, half of a hosted runner.
if command -v prlimit >/dev/null; then
    export "CARGO_TARGET_$(uname -m | tr '[:lower:]' '[:upper:]')_UNKNOWN_LINUX_GNU_RUNNER=prlimit --as=$((2 << 30))"
fi
# Each mutant runs the tests of all packages. One that fails without any change would count every
# mutant as caught, and cargo-mutants itself only checks the packages it mutates.
cargo nextest run --cargo-profile mutants --workspace --locked
cargo mutants "${args[@]}"
