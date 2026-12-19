#!/usr/bin/env bash
#
# test-targets.sh unit|images|oracle|kernel|android|all|rest — print the
# `cargo test` target and libtest arguments for one tier of the suite.
#
#   unit    the library, the binaries, and every test module that reaches
#           neither a fixture nor the VM: no tool, no kernel, no harness
#   images  the tests that read a fixture but need no VM — everything a
#           host without KVM (GitHub's arm64 runners) can still run
#   oracle  every test module that runs an erofs-utils tool (in the VM)
#   kernel  every test module that mounts one of our images with the real
#           kernel (in the VM)
#   all     every test the four tiers above cover, in one selection:
#           what the in-guest suite runs. NOT `cargo test` with no
#           arguments, which would also pick up `android` and fail on a
#           fixture that machine cannot have
#   rest    what the tiers before it did not run. With
#           TEST_REST_AFTER_TIERS unset that is the unit suites in the
#           test-opt profile and the fixture readers -- what a caller with
#           no earlier tiers in its own run wants. Set, it is the fixture
#           readers alone: `chore test:native` runs the unit, oracle and
#           kernel tiers before its release pass, so everything else has
#           already run in that invocation
#   android the real Android EROFS image suite, whose fixture is Google's
#           to distribute and so is downloaded, never committed. ITS OWN
#           TIER AND IN NO OTHER: `chore test` does not run it; the
#           nightly android.yml workflow does. Inside it a missing
#           fixture fails (#54); what it must never be again is a test
#           that reports ok having opened nothing.
#
# DERIVED FROM THE TESTS THEMSELVES, not from a list someone has to keep:
# a test names a fixture by its test-disks/ path or through
# `fs_erofs_test_support::fixture(env!(...))`, reaches a tool only
# through `oracle` / `assert_fsck_clean` / `mkfs_from_guest_tree` (and
# the `common` wrappers over them), and the kernel only through
# `guest_kernel_*` — the helpers that fail, never skip, when the VM or
# the tool is missing. tests/test_contract.rs fails if a test reaches
# either any other way, so the classification cannot drift.
#
# THE TIERS ARE DISJOINT, so the tasks together run each file once. A
# file that reaches more than one oracle is placed at the most specific:
# the kernel first, then the tools. A kernel test that also builds its
# image with `mkfs.erofs` has the kernel's verdict.
#
# Library tests that need a fixture or the VM would live in modules named
# `needs_host`; `unit` excludes them with cargo's name filter. There are
# none today — src/ is pure parsing and writing — and the filter is what
# keeps that true by construction rather than by inspection.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
HOST='test-disks|fixture\(env!|oracle\(|assert_fsck_clean\(|mkfs_from_guest_tree\(|guest_kernel_|_mkfs_erofs\('
VM='oracle\(|assert_fsck_clean\(|mkfs_from_guest_tree\(|guest_kernel_|_mkfs_erofs\('
TOOL='oracle\(|assert_fsck_clean\(|mkfs_from_guest_tree\(|_mkfs_erofs\('
KERNEL='guest_kernel_'
ANDROID=oracle_android

tier="${1:-}"
case "$tier" in
    unit|images|oracle|kernel|android|all|rest) ;;
    *) echo "usage: test-targets.sh unit|images|oracle|kernel|android|all|rest" >&2; exit 2 ;;
esac

cargo_args=(--test integration)
filters=()
case "$tier" in
    unit) cargo_args+=(--lib --bins); filters+=(--skip needs_host::) ;;
    all) cargo_args+=(--lib --bins) ;;
    # --lib AND --bins ARE THE UNIT TIER'S (#403, #723). The release pass
    # runs after that tier, so with TEST_REST_AFTER_TIERS=1 it names test
    # modules only and the library and binary tests are left to `unit`.
    rest)
        if [ -z "${TEST_REST_AFTER_TIERS:-}" ]; then
            cargo_args+=(--lib --bins)
            filters+=(--skip needs_host::)
        fi
        ;;
esac

for f in "$REPO"/tests/*.rs; do
    name="${f##*/}"
    name="${name%.rs}"
    case "$name" in
        main) continue ;;
        lookup_allocations|streaming_memory|superblock_fields)
            case "$tier" in unit|all) cargo_args+=(--test "$name") ;; esac
            continue
            ;;
    esac
    if ! grep -Fxq "mod $name;" "$REPO/tests/main.rs"; then
        echo "test-targets.sh: declare tests/$name.rs in tests/main.rs" >&2
        exit 1
    fi

    if [ "$name" = "$ANDROID" ]; then
        file_tier=android
    elif grep -qE "$KERNEL" "$f"; then
        file_tier=kernel
    elif grep -qE "$TOOL" "$f"; then
        file_tier=oracle
    elif grep -qE "$HOST" "$f" && ! grep -qE "$VM" "$f"; then
        file_tier=images
    else
        file_tier=unit
    fi

    # Positive filters would also remove the library and binary unit tests.
    # Exclude the other modules when those targets are part of the tier.
    #
    # `rest` NAMES WHAT THE TIERS BEFORE IT DID NOT RUN (#723). Unset, that
    # is the unit suites: everything the oracle and kernel tiers leave out.
    # Set, the unit, oracle and kernel tiers have already run, so what is
    # left is the fixture readers -- the `images` tier -- and every other
    # module is skipped here rather than trusted to have run elsewhere.
    case "$tier" in
        unit) [ "$file_tier" = unit ] || filters+=(--skip "$name::") ;;
        rest)
            if [ -n "${TEST_REST_AFTER_TIERS:-}" ]; then
                [ "$file_tier" != images ] || filters+=("$name::")
            else
                [ "$file_tier" = unit ] || filters+=(--skip "$name::")
            fi
            ;;
        all) [ "$file_tier" != android ] || filters+=(--skip "$name::") ;;
        *) [ "$file_tier" != "$tier" ] || filters+=("$name::") ;;
    esac
done

if [ "${#filters[@]}" -eq 0 ]; then
    echo "test-targets.sh: no filters for $tier" >&2
    exit 1
fi
printf '%s\n' "${cargo_args[@]}" -- "${filters[@]}"
