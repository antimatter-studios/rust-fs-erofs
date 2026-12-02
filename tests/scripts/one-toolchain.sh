#!/usr/bin/env bash
#
# one-toolchain.sh -- A JOB INSTALLS ONE RUST, THE PINNED ONE, WITHOUT ITS DOCUMENTATION.
#
# A workflow that installs `stable` leaves rust-toolchain.toml to fetch the
# pinned toolchain as well, on the first cargo call: two whole toolchains on
# the runner's disk, the second with rust-docs, because rustup's default
# profile is used when the file names none. So every install step names the
# pinned channel, no job has two, and the file says `profile = "minimal"`.
# A `@nightly` step, which the fuzzers need, is left alone.
#
# The check is proven to refuse before it is trusted. One line when every
# check passes, for test:scripts' output budget.
#
#   bash tests/scripts/one-toolchain.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
passed=0
ok()   { passed=$(( passed + 1 )); }
fail() { echo "not ok $*" >&2; fails=$(( fails + 1 )); }

python3 -c 'import yaml' 2>/dev/null \
    || { echo "not ok python3 with its yaml module is required (pip install pyyaml)" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/one-toolchain.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# check TOOLCHAIN-FILE WORKFLOW... -> prints each fault, exits 1 if any.
check() {
    python3 - "$@" <<'PY'
import re, sys, yaml

pin = open(sys.argv[1]).read()
channel = re.search(r'^channel\s*=\s*"([^"]+)"', pin, re.M)
faults, steps = [], 0
if not channel:
    faults.append("the toolchain file names no channel")
if not re.search(r'^profile\s*=\s*"minimal"', pin, re.M):
    faults.append('the toolchain file does not say profile = "minimal"')
channel = channel.group(1) if channel else None
for path in sys.argv[2:]:
    for name, job in ((yaml.safe_load(open(path)) or {}).get("jobs") or {}).items():
        here = 0
        # The step that reads the channel out of the file may name it instead.
        read = {s.get("id") for s in (job or {}).get("steps") or []
                if "rust-toolchain.toml" in str(s.get("run", "")) and s.get("id")}
        for step in (job or {}).get("steps") or []:
            uses = str(step.get("uses", ""))
            if not uses.startswith("dtolnay/rust-toolchain@") or uses.endswith("@nightly"):
                continue
            steps += 1
            here += 1
            given = str((step.get("with") or {}).get("toolchain", "none"))
            from_step = re.fullmatch(r"\$\{\{ steps\.(\w+)\.outputs\.toolchain \}\}", given)
            if given != channel and not (from_step and from_step.group(1) in read):
                faults.append(f"{path}: {name} installs {given}, not the pinned {channel}")
        if here > 1:
            faults.append(f"{path}: {name} installs Rust {here} times")
if not steps:
    faults.append("no install step was found")
print("\n".join(faults))
sys.exit(1 if faults else 0)
PY
}

if out="$(check "$REPO/rust-toolchain.toml" "$REPO"/.github/workflows/*.yml)"; then
    ok
else
    fail "$out"
fi

# --- The check accepts the right thing and refuses the wrong ones. -----------
pin() { printf '[toolchain]\nchannel = "1.95.0"\n%s\n' "$1" >"$work/pin.toml"; }
job() { printf 'jobs:\n  a:\n    steps:\n%b' "$1" >"$work/w.yml"; }
good='      - uses: dtolnay/rust-toolchain@stable\n        with:\n          toolchain: 1.95.0\n'
try() { # try LABEL accept|refuse
    local got=refuse
    check "$work/pin.toml" "$work/w.yml" >/dev/null && got=accept
    if [ "$got" = "$2" ]; then ok; else fail "$1: wanted $2, got $got"; fi
}
pin 'profile = "minimal"'
job "$good";                                              try "the pinned channel" accept
job "$good      - uses: dtolnay/rust-toolchain@nightly\n"; try "a nightly for the fuzzers" accept
job '      - uses: dtolnay/rust-toolchain@stable\n';       try "no toolchain named" refuse
job "${good/1.95.0/stable}";                              try "stable" refuse
job "${good/1.95.0/1.94.0}";                              try "another version" refuse
job "$good$good";                                         try "two installs in one job" refuse
job '      - run: true\n';                                try "no install step" refuse
# shellcheck disable=SC2016
job "${good/1.95.0/\$\{\{ steps.pin.outputs.toolchain \}\}}"
try "a channel no step reads from the file" refuse
job "$good"; pin '';                                      try "no profile" refuse

[ "$fails" -eq 0 ] && echo "one-toolchain.sh: all $passed checks passed"
