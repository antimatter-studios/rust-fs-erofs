#!/usr/bin/env bash
# test-outcomes.sh -- scripts/test-outcomes.py names every test a cargo log ran,
# with its outcome, and refuses a log that does not account for every test it
# says it ran. Checked against a synthetic log, so it needs no build.
#
# One line when every check passes, for test:scripts' output budget; each
# failing check prints its own `not ok` line.
#
#   bash tests/scripts/test-outcomes.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOOL="$REPO/scripts/test-outcomes.py"
fails=0
passed=0
ok()   { passed=$(( passed + 1 )); }
fail() { echo "not ok $*" >&2; fails=$(( fails + 1 )); }

work="$(mktemp -d "${TMPDIR:-/tmp}/test-outcomes.XXXXXX")"
trap 'rm -rf "$work"' EXIT

esc=$'\x1b'
cat > "$work/a.log" <<LOG
${esc}[1m${esc}[92m     Running${esc}[0m unittests src/lib.rs (target/debug/deps/rust_fs-6f5551945c596528)

running 2 tests
test tree::tests::reads ... ok
test shared_name ... ok

test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s

${esc}[1m${esc}[92m     Running${esc}[0m tests/readback.rs (target/debug/deps/readback-0123456789abcdef)

running 3 tests
test shared_name ... ok
test slow_one ... ignored, needs the VM
test broken ... FAILED

test result: FAILED. 1 passed; 1 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.01s

   Doc-tests rust_fs

running 1 test
test src/lib.rs - open (line 12) ... ok
LOG

want=$(printf '%s\n' \
    $'Doc-tests rust_fs::src/lib.rs - open (line 12)\tok' \
    $'tests/readback.rs::broken\tFAILED' \
    $'tests/readback.rs::shared_name\tok' \
    $'tests/readback.rs::slow_one\tignored' \
    $'unittests src/lib.rs::shared_name\tok' \
    $'unittests src/lib.rs::tree::tests::reads\tok')
if got=$(python3 -I "$TOOL" list "$work/a.log") && [ "$got" = "$want" ]; then
    ok "list names every test by its target, with its outcome"
else
    fail "list names every test by its target, with its outcome"
fi

python3 -I "$TOOL" list "$work/a.log" "$work/a.tsv"
if python3 -I "$TOOL" compare "$work/a.tsv" "$work/a.tsv" >/dev/null; then
    ok "a list matches itself"
else
    fail "a list matches itself"
fi

sed 's/^test slow_one .*/test slow_one ... ok/' "$work/a.log" > "$work/changed.log"
python3 -I "$TOOL" list "$work/changed.log" "$work/changed.tsv"
if out=$(python3 -I "$TOOL" compare "$work/a.tsv" "$work/changed.tsv"); then
    fail "an outcome that changed is a difference"
elif grep -qxF $'changed\ttests/readback.rs::slow_one\tignored -> ok' <<< "$out"; then
    ok "an outcome that changed is a difference, and names the test"
else
    fail "an outcome that changed names the test"
fi

sed 's/^test broken .*/test renamed ... FAILED/' "$work/a.log" > "$work/renamed.log"
python3 -I "$TOOL" list "$work/renamed.log" "$work/renamed.tsv"
out=$(python3 -I "$TOOL" compare "$work/a.tsv" "$work/renamed.tsv")
status=$?
if [ "$status" -ne 0 ] && grep -qxF $'added\ttests/readback.rs::renamed\tFAILED' <<< "$out" &&
   grep -qxF $'removed\ttests/readback.rs::broken\tFAILED' <<< "$out"; then
    ok "a renamed test is one removed and one added"
else
    fail "a renamed test is one removed and one added"
fi

grep -v '^test slow_one ' "$work/a.log" > "$work/short.log"
if python3 -I "$TOOL" list "$work/short.log" "$work/short.tsv" 2>/dev/null; then
    fail "a target with fewer outcomes than it ran is refused"
elif [ -e "$work/short.tsv" ]; then
    fail "a refused log writes no list"
else
    ok "a target with fewer outcomes than it ran is refused, and writes no list"
fi

: > "$work/empty.log"
if python3 -I "$TOOL" list "$work/empty.log" >/dev/null 2>&1; then
    fail "a log with no tests is refused"
else
    ok "a log with no tests is refused"
fi

# The harness guest's log: cargo's `Running` lines (stderr) and libtest's
# tests (stdout) reach it through separate buffers, so the next target's
# header can land inside the block of the one before it.
cat > "$work/interleaved.log" <<LOG
     Running tests/first.rs (target/test-opt/deps/first-0123456789abcdef)

running 1 test
test only_one ... ok

test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s


running 2 tests
test a_second ... ok
     Running tests/second.rs (target/test-opt/deps/second-0123456789abcdef)
test b_second ... ok

test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s

LOG
want=$(printf '%s\n' \
    $'tests/first.rs::only_one\tok' \
    $'tests/second.rs::a_second\tok' \
    $'tests/second.rs::b_second\tok')
if got=$(python3 -I "$TOOL" list "$work/interleaved.log") && [ "$got" = "$want" ]; then
    ok "a header that lands inside the block before it still names its own block"
else
    fail "a header that lands inside the block before it still names its own block"
fi

grep -v 'Running tests/second.rs' "$work/interleaved.log" > "$work/headless.log"
if python3 -I "$TOOL" list "$work/headless.log" >/dev/null 2>&1; then
    fail "a block with no target to name it is refused"
else
    ok "a block with no target to name it is refused"
fi

# The harness guest returns stdout and stderr as two streams, and nothing keeps
# their order on the way back: a `Running` line (stderr) can land even in the
# middle of a test's line (stdout), which no parser of the log can undo. So the
# guest suite sends both down one pipe before it runs the tests.
merged=$(grep -n -m1 '^exec 2>&1$' "$REPO/scripts/guest-suite.sh" | cut -d: -f1)
ran=$(grep -n -m1 '^scripts/test\.sh ' "$REPO/scripts/guest-suite.sh" | cut -d: -f1)
if [ -n "$merged" ] && [ -n "$ran" ] && [ "$merged" -lt "$ran" ]; then
    ok "the guest suite sends cargo's headers and the tests down one stream"
else
    fail "the guest suite sends cargo's headers and the tests down one stream"
fi

[ "$fails" -eq 0 ] && echo "test-outcomes: all $passed checks passed"
