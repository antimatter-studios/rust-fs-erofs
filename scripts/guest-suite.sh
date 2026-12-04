#!/usr/bin/env bash
#
# guest-suite.sh [cargo test args...] — THE WHOLE SUITE, INSIDE THE VM.
#
# The fs-linux-test-harness [test] guest_command: `chore test:vm` (and
# `chore test` on a host that is not Linux) boots the VM and runs this
# from /repo, where the harness mounts this repository.
#
# WHY IT EXISTS. We run the Linux tests on Linux. On a Linux host that is
# the host itself and this is not used. On a Mac there is no EROFS
# module, no loop mount and no erofs-utils worth trusting — so the suite
# runs in here, against the same sources, with the same pinned toolchain.
#
# The toolchain and the build directory live on the VM's own disk
# (/var/lib, /var/cache), which outlives `vm:down` and is thrown away by
# `vm:destroy`: the first run pays a full build, later runs are
# incremental. The repository itself is a 9p mount, so nothing is written
# back into it except what the tests write to tmp/.
set -euo pipefail

[ "${FLTH_GUEST:-}" = 1 ] ||
    { echo "guest-suite.sh runs INSIDE the harness VM ('chore test:vm')." >&2; exit 1; }

# ONE STREAM. Cargo writes each target's `Running` line to stderr and the
# tests write to stdout. The harness carries the two back separately and does
# not keep their order, so a header could land inside another target's tests,
# or in the middle of one test's line, and scripts/test-outcomes.py then fails
# a suite that passed. From here on both go down one pipe, in order.
exec 2>&1

# The sibling checkouts the guest needs, by directory name.
SIBLINGS="rust-fs-core"

RUST_ROOT=/var/lib/fs-erofs-rust
export RUSTUP_HOME="$RUST_ROOT/rustup"
export CARGO_HOME="$RUST_ROOT/cargo"
export CARGO_TARGET_DIR=/var/cache/fs-erofs-target
export PATH="$CARGO_HOME/bin:$PATH"

# THE SIBLING CHECKOUTS. The suite runs rust-fs-core's scripts in place from
# ../rust-fs-core, which on the host is a sibling checkout — and the
# guest is given this repository, not the directory that holds it. The
# harness mounts us at /repo, whose parent IS the guest's root, so
# `../rust-fs-core` resolves to /rust-fs-core: the task stages the
# sibling on the share (from its pinned, clean checkout) and this links
# it into place. `chore siblings` is what keeps it at the right ref.
# shellcheck disable=SC2043  # one sibling today; the list is the point
for sibling in $SIBLINGS; do
    staged="/share/siblings/$sibling"
    [ -d "$staged" ] || {
        echo "guest-suite.sh: $sibling is not staged on the share; 'chore test:vm' does that." >&2
        exit 1
    }
    [ -L "/$sibling" ] || ln -sfn "$staged" "/$sibling"
done

cd /repo
# The harness passes guest arguments explicitly. The RSS log travels back
# through the mounted repository beside the other tier logs.
if [[ "${1:-}" == --record-rss ]]; then
    export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUNNER="python3 scripts/test-rss.py run"
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_RUNNER="python3 scripts/test-rss.py run"
    shift
fi
# THE PINNED TOOLCHAIN, installed -- or repaired, when an earlier install
# was interrupted and left its wreckage on the VM's own disk. It is
# rust-fs-core's family script, the one copy every driver runs, reached
# through the sibling linked just above: this is the first point at which
# core is in the guest, which is why vm-setup.sh cannot do it. It reads
# rust-toolchain.toml and installs into RUSTUP_HOME and CARGO_HOME, and
# over a whole toolchain it costs one manifest check (rust-fs-core#190).
bash ../rust-fs-core/scripts/guest-rust-toolchain.sh
command -v cargo >/dev/null ||
    { echo "guest-suite.sh: no cargo in the guest after the toolchain install." >&2; exit 1; }

# THE SAME SELECTION THE NATIVE PATH USES, which means `all` and NOT
# "every test there is".
#
# `test-targets.sh all` deliberately leaves out the Android suite,
# because that one needs a real Android image which is not ours to
# redistribute, is gitignored, and is fetched for `chore test:android`.
# Running bare `cargo test` in here instead picks oracle_android up, and
# since tests never skip on a missing fixture it FAILS -- so the `suite in
# the guest` CI job could only ever be red, on a machine that by design
# does not have the fixture. Measured before this line existed, when the
# suite was the GSI one it replaced:
#
#   test open_and_walk_gsi ... FAILED
#   tests/fixtures/system.img is missing. Fetch it with
#   tests/fixtures/download-gsi.sh ... Tests never skip on a missing fixture.
#
# The guest is a way of running the Linux suite somewhere else, not a
# different suite, so it takes its targets from the same place.
echo "== in-guest suite: $(uname -srm), $(cargo --version)"
started=$(date +%s)
selection="$(scripts/test-targets.sh all)"
cargo_args=()
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    cargo_args+=("$1")
    shift
done
if [ "$#" -gt 0 ]; then shift; fi
# shellcheck disable=SC2086  # the selector emits one argument per line
scripts/test.sh --locked --profile test-opt "${cargo_args[@]}" $selection "$@"
echo "== in-guest suite: $(( $(date +%s) - started ))s"
