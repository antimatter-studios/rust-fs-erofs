#!/usr/bin/env bash
# every-job-reports-its-resources.sh refuses a workflow step that runs one of
# this repository's scripts when that script is not in the tree (#418).
# release.yml's publish job ran `scripts/ci-install-chore.sh` after the file
# was deleted. A tag workflow never runs on a pull request, so the exit 127
# showed up only on a release.
#
# The guard is proven to refuse before it is trusted. It runs on a copy of the
# tree in which the publish job's "Install chore" step names a missing script,
# once for each way a workflow here spells a path, and it must go red each
# time. On the real tree it must stay green.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# QUIET, like every test in this directory: a passing check prints nothing.
fails=0 passes=0
ok()   { passes=$(( passes + 1 )); }
fail() { echo "not ok $*" >&2; fails=$(( fails + 1 )); }

mkdir -p "$REPO/tmp"
sandbox="$(mktemp -d "$REPO/tmp/guard-missing.XXXXXX")" || { echo "guard-finds-missing-scripts: no sandbox" >&2; exit 1; }
trap 'rm -rf "$sandbox"' EXIT

guard=tests/scripts/every-job-reports-its-resources.sh
anchor='uses: antimatter-studios/rust-fs-core/.github/actions/install-chore@'
grep -q "$anchor" "$REPO/.github/workflows/release.yml" ||
    fail "release.yml no longer has the install-chore step this test rewrites"

# The real tree: green.
if out="$(bash "$REPO/$guard" 2>&1)"; then ok; else fail "the guard is red on the real tree: $out"; fi

for spelling in 'scripts/ci-install-chore.sh' './scripts/ci-install-chore.sh' 'bash scripts/ci-install-chore.sh' \
                'bash ./scripts/ci-install-chore.sh'; do
    tree="$sandbox/tree"
    rm -rf "$tree"
    mkdir -p "$tree/tests/scripts"
    cp -R "$REPO/.github" "$REPO/scripts" "$tree/"
    cp "$REPO/$guard" "$tree/$guard"
    # The step keeps its name and loses the action: it runs the script instead.
    python3 - "$tree/.github/workflows/release.yml" "$anchor" "$spelling" <<'PY'
import re, sys
path, anchor, spelling = sys.argv[1:]
text = open(path).read()
new, n = re.subn(r'^(\s*)' + re.escape(anchor) + r'.*$', lambda m: m.group(1) + 'run: ' + spelling, text, count=1, flags=re.M)
assert n == 1, 'anchor not found'
open(path, 'w').write(new)
PY
    [ ! -e "$tree/scripts/ci-install-chore.sh" ] || fail "the tree has scripts/ci-install-chore.sh: the mutation proves nothing"
    if out="$(bash "$tree/$guard" 2>&1)"; then
        fail "the guard is green on a publish step that runs '$spelling', which is not in the tree"
    else
        case "$out" in
        *"job publish: runs scripts/ci-install-chore.sh, which is not in the tree"*) ok ;;
        *) fail "the guard is red on '$spelling' but does not name the missing script: $out" ;;
        esac
    fi
done

[ "$fails" -eq 0 ] || { echo "$fails failed" >&2; exit 1; }
echo "guard-finds-missing-scripts: $passes checks passed"
